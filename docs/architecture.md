# Architecture

Read when: modifying runtime libraries under `src/lib/` or agents under `src/bin/`, tracing configuration prefix
namespaces and secret boundaries, changing locking or exit-code state transitions, or extending the scheduler unit
generator in `scripts/`.

## 1. System Overview & Module Map

`restic-fleet` separates build-time scheduler unit rendering (`scripts/`) from runtime repository agents (`src/`). Both
halves share `src/lib/common.sh` for portable logging, `git-crypt` ciphertext and permission checks, and `PATH`
bootstrapping, while keeping optional integrations (`hooks.sh`, `mqtt.sh`, `notify.sh`, `scheduler.sh`,
`backup-helpers.sh`) lazy-loaded so minimal deployments require only `Bash 4.1+`, `restic`, `flock`, and POSIX core
utilities.

```text
  .conf.restic-fleet (SCHED_*, SYSTEMD_*, LAUNCHD_*, restic-fleet::job::*)
          │
          └─→ scripts/manage-units.sh ──→ scripts/units/{dsl,systemd,launchd}.sh
                    │                     + scripts/render-template.awk + scripts/templates/*
                    └─→ OS Scheduler (systemd-system | systemd-user | systemd-219 | launchd-* | DSM 6 cron)
                              │   injects RESTIC_CACHE_DIR, XDG_CACHE_HOME, RESTIC_FLEET_LOG_*,
                              │           RESTIC_FLEET_BIN_PATH, RESTIC_FLEET_COPY_FROM_ENV_FILE, PATH
                              └─→ src/bin/restic-{backup,check,prune,copy,stats}
                                    ├── Always loaded ──→ src/lib/common.sh ←── src/lib/config.sh
                                    │                     src/lib/lock.sh (except --no-lock restic-stats)
                                    ├── User-sourced ───→ .env.restic.<env> (RESTIC_*, RCLONE_*, REPO_*)
                                    │                     .conf.backup.<conf> (BACKUP_*, src/lib/backup-helpers.sh)
                                    └── Lazy-loaded ────→ src/lib/hooks.sh ──────→ nm-online / mosquitto_sub / bash -c
                                        (opt-in only)     src/lib/mqtt.sh ───────→ mosquitto_pub / mosquitto_sub / jq
                                                          src/lib/notify.sh ─────→ notify-send / synology / mqtt / exec
                                                          src/lib/scheduler.sh ──→ systemctl [--user] list-timers
```

| Module                                   | Role & Lazy-Load Trigger                                                                        |
| :--------------------------------------- | :---------------------------------------------------------------------------------------------- |
| `src/bin/restic-backup`                  | Locked snapshot creation, `< 2` guarded diff, `forget`/`prune`, post-verify, and snapshot stats |
| `src/bin/restic-check`                   | Locked `restic check --json`, `last_checked` summary enrichment, and `check_state` reporting    |
| `src/bin/restic-prune`                   | Locked standalone `restic prune`, post-verify hook, and optional `--with-stats` refresh         |
| `src/bin/restic-copy`                    | Locked cross-repo `restic copy` with NUL-framed subshell mapping of source `RESTIC_FROM_*`      |
| `src/bin/restic-stats`                   | Lockless (`--no-lock`) `raw-data` repository stats collector and `next_start` timer publisher   |
| `src/lib/common.sh`                      | `PATH`/`Bash 4.1+` bootstrap, logging, ciphertext/permission checks, log rotation, orchestration |
| `src/lib/config.sh`                      | CLI parsing, `--instance` longest-prefix matching, layered sourcing, and temp-file registry     |
| `src/lib/lock.sh`                        | Safe lock path resolution, `flock` FD management, parent signal deferral, and bounded `unlock`  |
| `src/lib/backup-helpers.sh`              | Sourced on demand by `.conf.backup.*`: OS tag detection, exclude-file preview, standard args    |
| `src/lib/hooks.sh`                       | Loaded by `load_optional_libs` when `REPO_PREFLIGHT_*` or `REPO_POST_VERIFY_CMD` is active      |
| `src/lib/mqtt.sh`                        | Env loading, off-`argv` client runner, publishing, and `Home Assistant` discovery builders      |
| `src/lib/notify.sh`                      | Loaded when `REPO_NOTIFY_BACKENDS` is non-empty and not `none`; fault-isolates each backend     |
| `src/lib/scheduler.sh`                   | Loaded by `restic-stats` only when `RESTIC_FLEET_CONF_NAME` is set (`next_start` introspection) |
| `scripts/manage-units.sh` + `units/*.sh` | Manifest DSL parser, dialect validator, template renderer, diff-installer, and orphan pruner    |
| `scripts/render-template.awk`            | `POSIX` `awk` `__TOKEN__` template engine (`prefix` and `omit_empty_lines`; zero `envsubst`)    |

## 2. Configuration Layering & Prefix Namespace Design

Every variable prefix maps `1:1` to its owning file and export boundary, eliminating namespace collisions with upstream
`restic` environment variables (`RESTIC_REPOSITORY`, `RESTIC_PASSWORD*`, `RESTIC_KEY_HINT`, `RESTIC_FROM_*`,
`RESTIC_CACHE_DIR`):

```text
  Stage 1: Scheduler Unit Env  ──→  RESTIC_CACHE_DIR, XDG_CACHE_HOME, PATH (upstream)
          │                         RESTIC_FLEET_LOG_*, RESTIC_FLEET_BIN_PATH, RESTIC_FLEET_COPY_FROM_ENV_FILE
          ├─→ Stage 2: .env.restic.<env>        sourced with `set -a`, then `export -n MQTT_PASSWORD`
          │                                     Exports RESTIC_*, RCLONE_*, AWS_*, B2_* + REPO_* scalars
          │                                     Keeps REPO_ARGS_{CHECK,PRUNE,COPY} as Bash indexed arrays
          ├─→ Stage 3: REPO_MQTT_ENV_FILE       sourced once via `mqtt::load_env` (`set -a` + `export -n`)
          │            (.env.mqtt)              Populates MQTT_{HOST,PORT,USERNAME,PASSWORD,CAFILE,CLIENT_ID,INSECURE,
          │                                     ORIGIN_NAME} + MQTT_PREFLIGHT_{TOPIC,CMD,TIMEOUT}
          ├─→ Stage 4: .conf.backup.<conf>      sourced WITHOUT `set -a` (`restic-backup` only)
          │                                     Keeps BACKUP_ARGS_{BACKUP,COMPARE,FORGET,STATS}, BACKUP_PRUNE_MODE,
          │                                     BACKUP_EXTRA_TAGS, BACKUP_TAG_OS_*, and local helpers unexported
          └─→ Stage 5: --from-env-file          evaluated in an isolated child subshell (`restic-copy` only)
                       (.env.restic.<from>)     Emits NUL-delimited RESTIC_* fields mapped to RESTIC_FROM_* in parent
```

- **Longest-prefix `--instance <conf>-<env>` resolution**: `config::resolve_instance` enumerates `.conf.backup.*` in
  `--config-dir`, sorts candidate `<conf>` names by descending character length (lexicographic tie-breaker), and selects
  the first candidate where `<instance>` begins with `<conf>-` and `.env.restic.<rest>` exists. Hyphenated names in both
  halves (`srv-db` + `primary-infra` -> `srv-db-primary-infra`) resolve deterministically without separator ambiguity.
- **`eval`-free command and argument arrays**: `common::parse_restic_command` splits `REPO_RESTIC_CMD` on whitespace via
  `read -r -d '' -a RESTIC_CMD` so multi-word wrappers (`sudo --preserve-env=... restic`) run without `eval` or glob
  expansion. `common::require_array` inspects `declare -p` to enforce that `BACKUP_ARGS_*` and `REPO_ARGS_*` are `Bash`
  indexed arrays (normalizing empty scalars `""` to unset and rejecting non-empty strings or associative arrays).

## 3. Agent Execution Lifecycle, Two-Tier Locking & Exit-Code State Machine

```text
  bootstrap_platform (PATH + macOS Bash 4.1+ re-exec)
    └─→ config::install_temp_cleanup_trap ──→ config::init (assert_decrypted + check_file_perms + source)
          └─→ common::check_prereqs ──→ common::rotate_logs (gzip copytruncate) ──→ common::load_optional_libs
                └─→ mqtt::init + mqtt::build_{repo,backup}_discovery (when REPO_MQTT_ENABLED=true)
                      └─→ common::run_preflight (nm-online ──→ preflight_mqtt ──→ preflight_cmd)
                            ├── non-zero ──→ publish retained {"state":"Skipped"} on repo state topic, notify, exit
                            └─→ lock::run_with_lock --disarmed (defers parent INT/TERM/HUP; acquires flock FD)
                                  ├── publish discovery + retained {"state":"Running"}
                                  ├── lock::arm_unlock ──→ mutating restic (--retry-lock) ──→ lock::disarm_unlock
                                  ├── stream-filter / buffer JSON + follow-up steps (diff, forget, verify, stats)
                                  ├── publish stats + retained {"state":"Idle"} (or {"state":"Partial"} on exit 3)
                                  └── lock::on_exit trap: bounded `restic unlock`, report_job_exit, temp/flock cleanup
```

### Two-Tier Locking & Safe Lock Directory Precedence

1. **Host-wide scheduler serialization (`SCHED_FLOCK_FILE`, optional)**: Rendered into `ExecStart=` /
   `ProgramArguments` ahead of the agent binary so `systemd` or `launchd` serializes concurrent jobs on the same host
   before `Bash` starts (per-job `--no-flock` opts out).
2. **Per-repository local lock (`REPO_LOCK_FILE`, always on locking agents)**: When unset, `lock::resolve_file` picks
   `<dir>/restic-fleet-<env>.lock` from the first directory passing `-d`, `-w`, owner check (`-O` on user dirs), and
   `find -L <dir> -prune ! -perm -0002` (rejecting world-writable `1777` directories until last resort):
   `$XDG_RUNTIME_DIR` -> `/run/lock` -> `/run` -> `/var/run` -> `${XDG_CACHE_HOME:-$HOME/.cache}/restic-fleet` (`0700`)
   -> `/tmp`. `lock::acquire` refuses symlinks, non-regular files, and foreign-owned files both **before** and **after**
   opening in append mode (`exec {RESTIC_LOCK_FD}>>`), preventing symlink-swap and truncation races.
3. **Remote repository lock (`restic --retry-lock`)**: Waits up to `REPO_RETRY_LOCK` (`30m` default) for locks held by
   other hosts; `restic-stats` always passes `--no-lock`.

### Exit-Code & Signal State Machine

`lock::run_with_lock` defers parent `INT`/`TERM`/`HUP` traps with `trap ':'` (never `trap ''`, which child processes
would inherit as `SIG_IGN`) while the locked subshell runs `lock::on_exit` once:

| Condition / Signal                       | `restic unlock` (if armed) | `MQTT` State Published                     | Alert  | Exit Code   |
| :--------------------------------------- | :------------------------- | :----------------------------------------- | :----- | :---------- |
| Success                                  | Never (disarmed)           | `Idle`                                     | None   | `0`         |
| `restic backup` partial read             | Never (disarmed)           | `Partial` (after retention/verify/stats)   | `warn` | `3`         |
| Pre-flight gate non-zero                 | Never (before lock)        | `Skipped` on `check`/`prune`/`stats`       | `err`* | Gate code   |
| `restic` exit `11` (`backup`, `copy`)    | **Never** (remote lock)    | `Failure`                                  | `err`  | `11`        |
| `restic` exit `11` (`check`, `prune`)    | **Never** (remote lock)    | `Skipped` (`repo/state` summary untouched) | `warn` | `11`        |
| Follow-up step exit `11` (`--reason`)    | Never (already disarmed)   | `Failure` (overrides `exit 11` skip rule)  | `err`  | `11`        |
| Graceful stop (`SIGTERM` / `143`)        | Bounded `timeout` unlock   | Reverts active `Running` back to `Idle`    | `warn` | `143`       |
| Interrupt (`SIGINT` `130` / `HUP` `129`) | Bounded `timeout` unlock   | `Failure` (when lock was acquired)         | `err`  | `130`/`129` |
| Other `restic` / hook / `MQTT` error     | Bounded `timeout` unlock   | `Failure` (when lock was acquired)         | `err`  | Exact code  |

*\*`SIGTERM` during `restic-backup` pre-flight (`--graceful-stop`) downgrades the alert to `warn` and exits `143`.*

## 4. Security & Secret Isolation Boundaries

- **Pre-source ciphertext and mode gate**: `common::assert_decrypted` reads the first `9` bytes with `head -c 9 | od`
  (prefixing bare names with `./` so leading-hyphen filenames never parse as options) and rejects `git-crypt` magic
  `004749544352595054`. `common::check_file_perms` uses `find -L -prune` to reject world-writable (`-0002`) files or
  parent directories before any shell code is sourced, and warns on group-writable or world/group-readable secrets.
- **Off-`argv` `MQTT_PASSWORD` delivery**: `common::source_env_file` runs `export -n MQTT_PASSWORD` immediately after
  sourcing so child processes (`restic`, `rclone`, hooks) never inherit broker credentials. When `MQTT_PASSWORD` is
  set (validated free of CR/LF), `mqtt::run_client` creates an ephemeral `0700` directory in
  `$XDG_RUNTIME_DIR` or `$TMPDIR`, writes `-P <password>` to a `0600` `<dir>/mosquitto_{pub,sub}` file, registers the
  directory for trap cleanup, runs the client with `XDG_CONFIG_HOME=<dir>`, and deletes `<dir>` immediately.
- **Isolated `restic-copy` source credentials**: `restic-copy` never sources `--from-env-file` in the target shell. A
  child subshell clears `RESTIC_*`, sets `RESTIC_FLEET_ENV_{NAME,FILE}` to the source repository, sources
  `--from-env-file`, and writes NUL-framed `RESTIC_{REPOSITORY,PASSWORD,PASSWORD_FILE,PASSWORD_COMMAND,KEY_HINT}` values
  mapped into `RESTIC_FROM_*` in the parent process.
- **Child hook & notification scrubbing**: `hooks.sh` (`_hooks_exec_scoped_cmd`) and `notify.sh` (`_notify_exec`) run
  external commands in a subshell that explicitly unsets `MQTT_PASSWORD` and `RESTIC_FROM_{PASSWORD,PASSWORD_FILE,
  PASSWORD_COMMAND,KEY_HINT}` while keeping target `RESTIC_*` variables available for repository verification.
- **Safe temporary path cleanup**: `config::cleanup_temp_files` strips trailing slashes and refuses `""`, `"/"`, `"."`,
  and `".."` before removing registered `BACKUP_TEMP_FILES` on `EXIT` or fatal signals.

## 5. Cross-Platform Scheduler Unit Pipeline

```text
  .conf.restic-fleet ──→ dsl::reset + source (records <file>:<line> per restic-fleet::job::*)
    └─→ <backend>::apply_defaults + validate_jobs (dialect guards, cache paths, cross-schedule instance parity)
          └─→ <backend>::render into mktemp stage via scripts/render-template.awk (-v omit_empty_lines=1)
                ├── systemd-* ──→ restic-<type>@.service + restic-<type>-<sched>@.timer + minimal *.d/ drop-ins
                ├── launchd-* ──→ concrete <label>.plist per job (StartCalendarInterval + EnvironmentVariables XML)
                └─→ <backend>::validate_staged (systemd-219 scan + systemd-analyze verify | plutil -lint / xmllint)
                      └─→ cmp -s diff-install (0644) + prune .restic-fleet.manifest orphans + restorecon / reload
```

| Dialect          | Target OS & Manager               | Key Dialect Adaptations                                                                  |
| :--------------- | :-------------------------------- | :--------------------------------------------------------------------------------------- |
| `systemd-system` | `Linux` system (`systemd 245+`)   | `@dummy.` template verification, `[Unit]` `StartLimit*`, `[Service]` `Restart*`, SELinux |
| `systemd-user`   | `Linux` `--user` (`systemd 245+`) | `ConditionUser=!root`, `%u` cache isolation, `SCHED_EXEC_WRAPPER`, headless D-Bus skip   |
| `systemd-219`    | `Synology DSM 7` (`systemd 219`)  | Bans `RandomizedDelaySec=`/`Restart=`/`CacheDirectory=`; `TimeoutSec=`; `shuf` jitter    |
| `launchd-daemon` | `macOS` `/Library/LaunchDaemons`  | `system` domain, `LAUNCHD_DAEMON_USER`, inline `--with-stats`, `RESTIC_FLEET_LOG_*`      |
| `launchd-agent`  | `macOS` `~/Library/LaunchAgents`  | `gui/<LAUNCHD_AGENT_UID>` domain, omits `UserName`, `$USER` cache isolation              |
| Direct CLI       | `Synology DSM 6` (Task Scheduler) | Untested; runs `restic-*` directly (`bootstrap_platform` keeps DSM paths first)          |

## 6. Home Assistant MQTT Telemetry Contract

When `REPO_MQTT_ENABLED="true"`, `mqtt::build_repo_discovery` and `mqtt::build_backup_discovery` emit retained
single-message device discovery payloads under `homeassistant/device/`:

```text
  Restic Repository: <env>  (device id: restic-repo-<env>)
    ├── .../config                            retained discovery payload
    ├── .../stats                             raw-data size, uncompressed size, compression ratio, snapshot count
    ├── .../state                             restic-check summary JSON + UTC `last_checked`
    └── .../{check_state,stats_state,prune_state}   Running | Idle | Failure | Skipped

  Restic Backup: <conf>/<env>@<host>  (device id: restic-backup-<host>-<conf>-<env>, via_device ──→ restic-repo-<env>)
    ├── .../config                            retained discovery payload (host-scoped to prevent fleet collisions)
    ├── .../state                             Running | Idle | Failure | Partial
    ├── .../stats                             11-field merged backup summary + latest snapshot stats JSON
    └── .../next_start                        UTC ISO-8601 timestamp from `scheduler::next_run`, or literal `null`
```

- **Constant-memory vs buffered JSON pipelines**: `restic-backup` pipes `restic backup --json` through a line-oriented
  `jq` filter so multi-hour verbose progress streams consume constant memory while preserving `restic`'s pipeline exit
  status, then merges the final `summary` record with `restic --no-lock stats latest --json`. `restic-stats` and
  `restic-check` buffer and validate single-object JSON in memory before opening a `mosquitto_pub` connection so slow
  remote scans never time out mid-publish.
- **Cross-manager `next_start` discovery**: `scheduler::next_run` queries both system and `--user` `systemd` managers
  for `restic-backup-*@<conf>-<env>.timer` (using `--output=json` on modern `Linux` with text fallback, and text
  `list-timers` on `Synology DSM`), returning the earliest upcoming UTC timestamp or empty output (published as JSON
  `null` on `macOS`, `DSM 6`, or unscheduled instances to clear stale retained timestamps).
