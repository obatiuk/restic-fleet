# Architecture

Read when: modifying `src/bin/restic-fleet`, optional extensions under `src/lib/extensions/`, or the optional `units`
command under `src/lib/commands/units/`, tracing configuration prefix namespaces and secret boundaries, or changing
locking or exit-code state transitions.

## 1. System Overview & Module Map

`restic-fleet` ships a standalone executable core, `src/bin/restic-fleet`, with the `common`, `backup`,
`config`, and `lock` APIs folded directly inside guarded blocks (`_RESTIC_FLEET_{COMMON,BACKUP,CONFIG,LOCK}_LOADED`).
Core commands (`backup`, `check`, `copy`, `prune`, `stats`, `doctor`, `exec`) run with zero `lib/` directory on disk and
require only `Bash 4.1+`, `restic`, `flock`, `jq`, `readlink -f`, and POSIX core utilities (plus `gzip` when
`RESTIC_FLEET_LOG_DIR` is set). Optional runtime extensions live under `src/lib/extensions/` (installed to
`<prefix>/lib/restic-fleet/extensions/`), optional CLI subcommands live under `src/lib/commands/` (installed to
`<prefix>/lib/restic-fleet/commands/`), and optional shell completions live under `src/share/` (installed to
`<datadir>/`, default `<prefix>/share/`):

- `_cli::resolve_exec_dirs` resolves `SHARE_DIR` independently of `LIB_DIR` across `RESTIC_FLEET_SHARE_DIR` (if
  non-empty and a directory) and `${SCRIPT_DIR}/../share` (leaving `SHARE_DIR` `""` when absent). It resolves
  `LIB_DIR` non-fatally across `RESTIC_FLEET_LIB_DIR` (if non-empty and a directory),
  `${SCRIPT_DIR}/../lib/restic-fleet` (installed), and `${SCRIPT_DIR}/../lib` (in-tree, when `extensions/` or
  `commands/` exists), deriving `EXT_DIR="${LIB_DIR}/extensions"` and `CMD_DIR="${LIB_DIR}/commands"` (leaving all
  three `""` when absent).
- `_common::load_optional_libs` receives `EXT_DIR`, loads `REPO_EXTENSIONS` when explicitly set (otherwise auto-selects
  enabled extensions in canonical `nm-online`, `mqtt`, `hooks`, `notify` order), skips any CLI-only
  `--disable-extension <name|all>` filters before disk checks, validates each name against `^[a-z0-9][a-z0-9_-]*$`
  under `LC_ALL=C`, and fails explicitly (`Extension '<name>' is not installed (expected ...).`, exit `1`) when an
  enabled extension is absent.
- CLI-only `--restic-verbose <1|2>` (no short flag or config/env variable) forwards `--verbose=<1|2>` to `restic` on
  `backup`, `check`, `prune`, and `copy`, streaming `verbose_status` (`backup`) or non-`summary` lines (`check`) to
  `stderr` only (suppressed under `-q`, leaving `stdout`, `JSON`, and `MQTT` unchanged).
- Core exposes an 8-slot FIFO deduplicated lifecycle-hook registry (`restic-fleet::hook::{register,has,run,clear}`):
  `phase::prereq`, `phase::setup`, `gate::host`, `gate::online`, `gate::custom`, `phase::verify`, `on::event`, and
  `on::alert`. `--dry-run` skips every slot except `phase::prereq`; `gate::*` redirects callback `stdout` to `stderr`
  (or `/dev/null` under `RESTIC_FLEET_QUIET=1`); `on::alert` isolates failures and returns `0`.
- Read-only `restic-fleet::<ext>::inspect` callbacks are invoked solely by `restic-fleet doctor` to inspect config
  files without sourcing or executing them; backup agents never invoke `inspect`. `_doctor::completion_path` also checks
  readable `bash`, `zsh`, and `fish` completion files under `SHARE_DIR` (independent of `LIB_DIR`), printing `OK:` or
  `Info:` without warnings when omitted.
- Optional `restic-fleet::<ext>::help` callbacks are invoked inside an isolated subshell solely by
  `restic-fleet help <ext>`. Top-level `restic-fleet help` lists installed extensions by reading optional `# Summary:`
  header comments without sourcing any extension file.
- `_stats::cmd` skips `next_start` cleanly when `${EXT_DIR}/scheduler.sh` is absent (warning only when an `on::event`
  handler is registered on `Linux`).
- `_cli::cmd_units` sources `${CMD_DIR}/units/manage.sh` inside a subshell, reusing in-memory core helpers with no
  `exec` or second `bootstrap-platform`, checks `declare -F restic-fleet::units::main`, and names
  `make install-commands COMMANDS="units"` when missing.
- Every extension and `commands/units/manage.sh` auto-sources `bin/restic-fleet` only when `_RESTIC_FLEET_COMMON_LOADED`
  is unset, checking `RESTIC_FLEET_BIN`, `../../bin/restic-fleet` (`../../../bin/restic-fleet` in `commands/units/`),
  and the installed parent depth (`../../../` or `../../../../`).

```text
  .conf.restic-fleet (SCHED_*, SYSTEMD_*, LAUNCHD_*, restic-fleet::job::*)
          │
          └─► src/lib/commands/units/manage.sh ──► systemd.sh / launchd.sh
                    │                              + render-template.awk + templates/*
                    └─► OS Scheduler (systemd-system | systemd-user | systemd-219 | launchd-* | DSM 6 cron)
                              │   injects RESTIC_CACHE_DIR, XDG_CACHE_HOME, RESTIC_FLEET_LOG_*,
                              │           RESTIC_FLEET_BIN_PATH, RESTIC_FLEET_COPY_FROM_ENV_FILE, PATH
                              └─► src/bin/restic-fleet (standalone core: common + backup + config + lock)
                                    ├── Commands ────────► backup | check | copy | exec | prune | stats | doctor | units
                                    ├── User-sourced ────► .env.restic.<env> (RESTIC_*, RCLONE_*, REPO_*)
                                    │                      .conf.backup.<conf> (BACKUP_*, built-in helpers)
                                    ├── Extensions ──────► nm-online.sh ────► nm-online (phase::prereq, gate::host)
                                    │   (extensions/)      mqtt.sh ─────────► mosquitto_{pub,sub} / jq (5 slots)
                                    │                      hooks.sh ────────► bash -c (gate::custom, phase::verify)
                                    │                      notify.sh ───────► notify-send / synology / exec (on::alert)
                                    │                      scheduler.sh ────► systemctl [--user] list-timers
                                    └── CLI commands ────► units/manage.sh ─► systemd / launchd units (in-process)
                                        (commands/)
```

| Module                                                  | Role & Lazy-Load Trigger                                                                                                                      |
| :------------------------------------------------------ | :-------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/bin/restic-fleet`                                  | Standalone CLI + core APIs + 8-slot lifecycle-hook registry + `help <ext>` dispatch (`restic-fleet::hook::*`)                                 |
| `src/lib/extensions/nm-online.sh`                       | `REPO_PREFLIGHT_NM_ONLINE{,_ARGS}` (`phase::prereq`, `gate::host`, `nm-online::{help,inspect}`)                                               |
| `src/lib/extensions/mqtt.sh`                            | Telemetry, `REPO_PREFLIGHT_MQTT`, `REPO_NOTIFY_MQTT_*` (`phase::{prereq,setup}`, `gate::online`, `on::{event,alert}`, `mqtt::{help,inspect}`) |
| `src/lib/extensions/hooks.sh`                           | Strictly `REPO_PREFLIGHT_CMD` / `REPO_POST_VERIFY_CMD` (`gate::custom`, `phase::verify`, `hooks::{help,inspect}`)                             |
| `src/lib/extensions/notify.sh`                          | `notify-send`, `synology`, and `exec` alerts (`on::alert`, `notify::{help,inspect}`; ignores `mqtt`)                                          |
| `src/lib/extensions/scheduler.sh`                       | Optional `stats` helper when `RESTIC_FLEET_CONF_NAME` is set (`next_start` introspection, `scheduler::help`)                                  |
| `src/lib/commands/units/manage.sh`                      | Merged manifest DSL + unit manager (`restic-fleet::units::main`), sourced in-process by `units`                                               |
| `src/lib/commands/units/systemd.sh`                     | `systemd-system`, `systemd-user`, and `systemd-219` validation, rendering, and `systemctl`                                                    |
| `src/lib/commands/units/launchd.sh`                     | `launchd-daemon` and `launchd-agent` plist generation, validation, and `launchctl`                                                            |
| `src/lib/commands/units/render-template.awk`            | `POSIX` `awk` `__TOKEN__` template engine (`prefix` and `omit_empty_lines`; zero `envsubst`)                                                  |
| `src/share/bash-completion/completions/restic-fleet`    | Optional `Bash 4.1+` completion script (`COMPLETIONS` includes `bash`; never executes configs)                                                |
| `src/share/zsh/site-functions/_restic-fleet`            | Optional `Zsh` completion script (`COMPLETIONS` includes `zsh`; never executes configs)                                                       |
| `src/share/fish/vendor_completions.d/restic-fleet.fish` | Optional `Fish` completion script (`COMPLETIONS` includes `fish`; never executes configs)                                                     |
| `packaging/rpm/restic-fleet.spec`                       | `noarch` `RPM` spec installing core, libs, and completions via `PREFIX=%{_prefix} DATADIR=%{_datadir}`                                        |

Repository verification and local AST analysis/refactoring helpers live outside installed runtime paths; see
[Repository Tooling & AST Workflow](development.md#repository-tooling--ast-workflow) in
[Development Guide](development.md) for the helper inventory, usage, and verification targets.

## 2. Configuration Layering & Prefix Namespace Design

Every variable prefix maps `1:1` to its owning file and export boundary, eliminating namespace collisions with upstream
`restic` environment variables (`RESTIC_REPOSITORY`, `RESTIC_PASSWORD*`, `RESTIC_KEY_HINT`, `RESTIC_FROM_*`,
`RESTIC_CACHE_DIR`):

```text
  Stage 1: Scheduler Unit Env  ──►  RESTIC_CACHE_DIR, XDG_CACHE_HOME, PATH (upstream)
          │                         RESTIC_FLEET_LOG_*, RESTIC_FLEET_BIN_PATH, RESTIC_FLEET_COPY_FROM_ENV_FILE
          ├─► Stage 2: .env.restic.<env>        sourced with `set +a`, exports changed globals, un-exports MQTT_PASSWORD
          │                                     Exports RESTIC_*, RCLONE_*, AWS_*, B2_* + REPO_* scalars
          │                                     Keeps REPO_ARGS_{CHECK,PRUNE,COPY} as Bash indexed arrays
          ├─► Stage 3: REPO_MQTT_ENV_FILE       sourced once via `_mqtt::load_env` (`set +a`, diff export + `export -n`)
          │            (.env.mqtt.<env>)        Populates MQTT_{HOST,PORT,USERNAME,PASSWORD,CAFILE,CLIENT_ID,INSECURE,
          │                                     ORIGIN_NAME} + MQTT_PREFLIGHT_{TOPIC,CMD,TIMEOUT}
          ├─► Stage 4: .conf.backup.<conf>      sourced WITHOUT `set -a` (`restic-fleet backup` only)
          │                                     Keeps BACKUP_ARGS_{BACKUP,COMPARE,FORGET,STATS}, BACKUP_PRUNE_MODE,
          │                                     BACKUP_EXTRA_TAGS, BACKUP_TAG_OS_*, and local helpers unexported
          └─► Stage 5: --from-env-file          evaluated in an isolated child subshell (`restic-fleet copy` only)
                       (.env.restic.<from>)     Emits NUL-delimited RESTIC_* fields mapped to RESTIC_FROM_* in parent
```

- **Longest-prefix `--instance <conf>-<env>` resolution**: `_config::resolve_instance` enumerates `.conf.backup.*` in
  `--config-dir`, sorts candidate `<conf>` names by descending character length (lexicographic tie-breaker), and selects
  the first candidate where `<instance>` begins with `<conf>-` and `.env.restic.<rest>` exists. Hyphenated names in both
  halves (`srv-db` + `primary-infra` -> `srv-db-primary-infra`) resolve deterministically without separator ambiguity.
- **`eval`-free command and argument arrays**: `_common::parse_restic_command` splits `REPO_RESTIC_CMD` on whitespace
  via `read -r -d '' -a RESTIC_CMD` so multi-word wrappers (`sudo --preserve-env=... restic`) run without `eval` or glob
  expansion. `common::require-array` inspects `declare -p` to enforce that `BACKUP_ARGS_*` and `REPO_ARGS_*` are `Bash`
  indexed arrays (normalizing empty scalars `""` to unset and rejecting non-empty strings or associative arrays).

## 3. Agent Execution Lifecycle, Two-Tier Locking & Exit-Code State Machine

```text
  bootstrap-platform (PATH + macOS Bash 4.1+ re-exec)
    └─► _config::install_temp_cleanup_trap ──► _config::init (assert-not-binary + check-file-perms + source)
          └─► _common::check_prereqs ──► _common::rotate_logs (gzip copytruncate) ──► _common::load_optional_libs
                └─► phase::prereq (runs on normal & --dry-run) ──► phase::setup (skipped on --dry-run)
                      └─► _common::run_preflight (gate::host → gate::online → gate::custom)
                            ├── non-zero ──► emit state=Skipped (check/prune/stats), on::alert, exit
                            └─► _lock::run_with_lock --disarmed (defers parent INT/TERM/HUP; acquires flock FD)
                                  ├── emit state=Running (on::event → discovery + retained Running)
                                  ├── _lock::arm_unlock ──► mutating restic (--retry-lock) ──► _lock::disarm_unlock
                                  ├── stream-filter / buffer JSON + follow-up steps (diff, forget, phase::verify, stats)
                                  ├── emit stats event + state=Idle (or state=Partial on exit 3)
                                  └── _lock::on_exit trap: bounded `restic unlock`, report_job_exit, temp/flock cleanup
```

### Two-Tier Locking & Safe Lock Directory Precedence

1. **Host-wide scheduler serialization (`SCHED_FLOCK_FILE`, optional)**: Rendered into `ExecStart=` /
   `ProgramArguments` ahead of the agent binary so `systemd` or `launchd` serializes concurrent jobs on the same host
   before `Bash` starts (per-job `--no-flock` opts out).
2. **Per-repository local lock (`REPO_LOCK_FILE`, always on locking agents)**: When unset, `_lock::resolve_file` picks
   `<dir>/restic-fleet-<env>.lock` from the first directory passing `-d`, `-w`, owner check (`-O` on user dirs), and
   `find -L <dir> -prune ! -perm -0002` (rejecting world-writable `1777` directories until last resort):
   `$XDG_RUNTIME_DIR` -> `$RUNTIME_DIRECTORY` (first `:`-delimited entry) -> `/run/lock` -> `/run` -> `/var/run` ->
   `${XDG_CACHE_HOME:-$HOME/.cache}/restic-fleet` (`0700`); fails with an error if none are usable (no `/tmp` fallback).
   `_lock::acquire` refuses symlinks, non-regular files, and foreign-owned files both **before** and
   **after** opening in append mode (`exec {RESTIC_LOCK_FD}>>`), preventing symlink-swap and truncation races.
3. **Remote repository lock (`restic --retry-lock`)**: Waits up to `REPO_RETRY_LOCK` (`30m` default) for locks held by
   other hosts; `stats` always passes `--no-lock`. Inline `--with-stats` runs `_runner::run_internal_stats` in a
   subshell that resets traps, closes any inherited lock FD copy without `flock -u`, clears optional-lib sentinels and
   runner flags, unsets `RESTIC_FROM_*` on `copy --with-stats`, and invokes `exec "${BASH:-bash}" "${_self_bin}" stats`
   (forwarding `--disable-extension` flags) as a clean child process.

### Exit-Code & Signal State Machine

> [!IMPORTANT]
> `_lock::run_with_lock` defers parent `INT`/`TERM`/`HUP` traps with `trap ':'` (never `trap ''`, which child
> processes would inherit as `SIG_IGN`) while the locked subshell runs `_lock::on_exit` once.

| Condition / Signal                       | `restic unlock` (if armed) | `MQTT` State Published                     | Alert  | Exit Code   |
| :--------------------------------------- | :------------------------- | :----------------------------------------- | :----- | :---------- |
| Success                                  | Never (disarmed)           | `Idle`                                     | None   | `0`         |
| `restic backup` partial read             | Never (disarmed)           | `Partial` (after retention/verify/stats)   | `warn` | `3`         |
| Pre-flight gate non-zero                 | Never (before lock)        | `Skipped` on `check`/`prune`/`stats`       | `err`* | Gate code   |
| `restic` exit `11` (`backup`)            | **Never** (remote lock)    | `Failure`                                  | `err`  | `11`        |
| `restic` exit `11` (`copy`)              | **Never** (remote lock)    | None                                       | `err`  | `11`        |
| `restic` exit `11` (`check`, `prune`)    | **Never** (remote lock)    | `Skipped` (`repo/state` summary untouched) | `warn` | `11`        |
| Follow-up step exit `11` (`--reason`)    | Never (already disarmed)   | `Failure` (except `copy` itself: None)     | `err`  | `11`        |
| Graceful stop (`SIGTERM` / `143`)        | Bounded `timeout` unlock   | Reverts active `Running` back to `Idle`    | `warn` | `143`       |
| Interrupt (`SIGINT` `130` / `HUP` `129`) | Bounded `timeout` unlock   | `Failure` (when lock was acquired)         | `err`  | `130`/`129` |
| Other `restic` / hook / `MQTT` error     | Bounded `timeout` unlock   | `Failure` (when lock was acquired)         | `err`  | Exact code  |

*\*`SIGTERM` during `backup` pre-flight (`--graceful-stop`) downgrades the alert to `warn` and exits `143`.*

## 4. Security & Secret Isolation Boundaries

- **Pre-source binary and mode gate**: `common::assert-not-binary` scans the full file for NUL bytes via POSIX `tr`
  and `wc` (prefixing bare names with `./` so leading-hyphen filenames never parse as options) and rejects binary files,
  including locked `git-crypt` blobs. `common::check-file-perms` uses `find -prune` and `find -L -prune` to reject
  files, symlink targets, or parent/resolved directories owned by neither the current UID nor `0`, rejects
  world-writable (`-0002`) files or directories before any shell code is sourced, and warns on group-writable or
  world/group-readable secrets.
- **Off-`argv` `MQTT_PASSWORD` delivery**: `common::source-env-file` runs `export -n MQTT_PASSWORD` immediately after
  sourcing so child processes (`restic`, `rclone`, hooks) never inherit broker credentials. When `MQTT_PASSWORD` is
  set (validated free of CR/LF), `mqtt::run-client` creates an ephemeral `0700` directory in
  `$XDG_RUNTIME_DIR`, then `$RUNTIME_DIRECTORY` (first `:`-delimited entry, when writable, user-owned, and
  non-world-writable), and finally `$TMPDIR` (`/tmp`), writes `-P <password>` to a `0600` `<dir>/mosquitto_{pub,sub}`
  file, registers the directory for trap cleanup, runs the client with `XDG_CONFIG_HOME=<dir>`, and deletes `<dir>`
  immediately.
- **Isolated `copy` source credentials**: `restic-fleet copy` never sources `--from-env-file` in the target shell. A
  child subshell clears `RESTIC_*`, sets `RESTIC_FLEET_ENV_{NAME,FILE}` to the source repository, sources
  `--from-env-file`, and writes NUL-framed `RESTIC_{REPOSITORY,PASSWORD,PASSWORD_FILE,PASSWORD_COMMAND,KEY_HINT}` values
  mapped into `RESTIC_FROM_*` in the parent process.
- **Child hook & notification scrubbing**: `hooks.sh` (`_hooks::exec_scoped_cmd`), `mqtt.sh` (`_mqtt::preflight`), and
  `notify.sh` (`_notify::exec`) delegate to `restic-fleet::common::run-with-scrubbed-env`, which closes any inherited
  lock FD and explicitly unsets `MQTT_PASSWORD` and `RESTIC_FROM_{PASSWORD,PASSWORD_FILE,PASSWORD_COMMAND,KEY_HINT}`
  while keeping target `RESTIC_*` variables available for repository verification.
- **Safe temporary path cleanup**: `_config::cleanup_temp_files` strips trailing slashes and refuses `""`, `"/"`, `"."`,
  and `".."` before removing registered `BACKUP_TEMP_FILES` on `EXIT` or fatal signals.

## 5. Cross-Platform Scheduler Unit Pipeline

```text
  .conf.restic-fleet ──► manage.sh DSL reset + source (records <file>:<line> per restic-fleet::job::*)
    └─► <backend>::apply-defaults + validate-jobs (dialect guards, cache paths, cross-schedule instance parity)
          └─► <backend>::render into mktemp stage via src/lib/commands/units/render-template.awk
                ├── systemd-* ──► restic-<type>@.service + restic-<type>-<sched>@.timer + minimal *.d/ drop-ins
                ├── launchd-* ──► concrete <label>.plist per job (StartCalendarInterval + EnvironmentVariables XML)
                └─► <backend>::validate-staged (systemd-219 scan + systemd-analyze verify | plutil -lint / xmllint)
                      └─► cmp -s diff-install (0644) + prune .restic-fleet.manifest orphans + restorecon / reload
```

| Dialect          | Target OS & Manager               | Key Dialect Adaptations                                                                        |
| :--------------- | :-------------------------------- | :--------------------------------------------------------------------------------------------- |
| `systemd-system` | `Linux` system (`systemd 245+`)   | `@dummy.` verify, `RuntimeDirectory=restic-fleet`, `[Unit]` `StartLimit*`, `Restart*`, SELinux |
| `systemd-user`   | `Linux` `--user` (`systemd 245+`) | `ConditionUser=!root`, `%u` cache isolation, `SCHED_EXEC_WRAPPER`, headless D-Bus skip         |
| `systemd-219`    | `Synology DSM 7` (`systemd 219`)  | Bans `RandomizedDelaySec=`/`Restart=`/`CacheDirectory=`; `TimeoutSec=`; `shuf` jitter          |
| `launchd-daemon` | `macOS` `/Library/LaunchDaemons`  | `system` domain, `LAUNCHD_DAEMON_USER`, inline `--with-stats`, `RESTIC_FLEET_LOG_*`            |
| `launchd-agent`  | `macOS` `~/Library/LaunchAgents`  | `gui/<LAUNCHD_AGENT_UID>` domain, omits `UserName`, `$USER` cache isolation                    |
| Direct CLI       | `Synology DSM 6` (Task Scheduler) | Untested; runs `restic-fleet <cmd>` (`bootstrap-platform` keeps DSM paths first)               |

## 6. Home Assistant MQTT Telemetry Contract

When `REPO_MQTT_ENABLED="true"`, `mqtt::build-repo-discovery` and `mqtt::build-backup-discovery` emit retained
single-message device discovery payloads under `homeassistant/device/` (exact payload contracts live in
[JSON Output Schemas](json-schemas.md)):

```text
  Restic Repository: <env>  (device id: restic-repo-<env>)
    ├── .../config                            retained discovery payload
    ├── .../stats                             raw-data size, uncompressed size, compression ratio, snapshot count
    ├── .../state                             `restic-fleet check` summary JSON + UTC `last_checked`
    └── .../{check_state,stats_state,prune_state}   Running | Idle | Failure | Skipped

  Restic Backup: <conf>/<env>@<host>  (device id: restic-backup-<host>-<conf>-<env>, via_device ──► restic-repo-<env>)
    ├── .../config                            retained discovery payload (host-scoped to prevent fleet collisions)
    ├── .../state                             Running | Idle | Failure | Partial
    ├── .../stats                             merged backup summary + latest snapshot stats JSON (all upstream keys)
    └── .../next_start                        UTC ISO-8601 timestamp from `scheduler::next-run`, or literal `null`
```

- **Constant-memory vs buffered JSON pipelines**: `restic-fleet backup` pipes `restic backup --json` through a
  line-oriented `jq` filter so multi-hour verbose progress streams consume constant memory while preserving `restic`'s
  pipeline exit status, then merges the final `summary` record with `restic --no-lock stats latest --json`.
  `_common::emit_event` feeds event `data` payloads over `stdin` (`< <(printf '%s' ...)`) so payloads larger than
  `ARG_MAX` never fail `execve`. `restic-fleet stats` publishes `Running` and, when linked to a backup config name with
  `scheduler` installed and not disabled, `.../next_start` via short-lived `mosquitto_pub` calls first, then buffers and
  validates the full single-object JSON response in memory before publishing `.../stats` and `Idle` so slow remote scans
  never hold a broker connection open mid-scan, while `restic-fleet check` streams `restic check --json` line-by-line
  via `_check::run_stream` (retaining only the last `summary` object and forwarding non-`summary` lines to `stderr`
  only under `--restic-verbose`).
- **Cross-manager `next_start` discovery**: `scheduler::next-run` queries both system and `--user` `systemd` managers
  for `restic-backup-*@<conf>-<env>.timer` (using `--output=json` on modern `Linux` with text fallback, and text
  `list-timers` on `Synology DSM`), returning the earliest upcoming UTC timestamp or empty output (published as JSON
  `null` on `macOS`, `DSM 6`, or unscheduled instances to clear stale retained timestamps).
