# Scheduler & Manifest Guide

Read when: writing or updating a `.conf.restic-fleet` manifest, choosing a `systemd` or `launchd` scheduler dialect,
previewing rendered units with `DESTDIR`, or planning staggered multi-host fleet schedules.

## Manifest Structure (`.conf.restic-fleet`)

`restic-fleet units` sources `src/lib/commands/units/manage.sh` in-process inside a subshell, reads a declarative
`Bash` manifest (`.conf.restic-fleet`), validates every directive against the selected `SCHED_BACKEND`, renders
`__TOKEN__` templates via `src/lib/commands/units/render-template.awk` (`POSIX` `awk`), validates rendered units,
diff-installs changes, prunes orphaned units, and reloads the scheduler.

Relative paths in `SCHED_CONFIG_DIR`, `SCHED_UNIT_DIR`, `SCHED_MANIFEST_FILE`, `SCHED_WORKING_DIR`, `SCHED_CACHE_DIR`,
`SCHED_XDG_CACHE_HOME`, `LAUNCHD_LOG_DIR`, and per-job `--working-dir` and `--cache-dir` options are resolved relative
to `--workdir`.

### Global Manifest Variables (`41` Directives)

| Variable                           | Default                                                             | Dialects                         | Description                                                                                     |
| :--------------------------------- | :------------------------------------------------------------------ | :------------------------------- | :---------------------------------------------------------------------------------------------- |
| `SCHED_BACKEND`                    | required                                                            | All                              | `systemd-219`, `systemd-system`, `systemd-user`, `launchd-daemon`, `launchd-agent`              |
| `SCHED_CONFIG_DIR`                 | required                                                            | All                              | Directory holding `.env.restic.*` and `.conf.backup.*` files                                    |
| `SCHED_UNIT_DIR`                   | dialect default                                                     | All                              | Override destination unit or plist directory                                                    |
| `SCHED_MANIFEST_FILE`              | `<SCHED_UNIT_DIR>/.restic-fleet.manifest`                           | All                              | Override managed-unit tracking manifest path                                                    |
| `SCHED_WORKING_DIR`                | empty                                                               | All                              | `WorkingDirectory=` (`systemd`) or `<key>WorkingDirectory</key>` (`launchd`)                    |
| `SCHED_ENVIRONMENT`                | empty                                                               | All                              | Newline-separated `KEY=VALUE` entries for unit environment (such as `RESTIC_FLEET_BIN_PATH`)    |
| `SCHED_FLOCK_BIN`                  | `/usr/bin/flock` (`systemd`), `/opt/homebrew/bin/flock` (`launchd`) | All                              | `flock` binary used when `SCHED_FLOCK_FILE` is set                                              |
| `SCHED_FLOCK_FILE`                 | empty                                                               | All                              | Shared host-wide lock file wrapping job execution (disable per job via `--no-flock`)            |
| `SCHED_EXEC_WRAPPER`               | empty                                                               | All                              | Command prepended before `flock` and binary (for example `gnome-session-inhibit`)               |
| `SCHED_STATS_ENABLED`              | `true`                                                              | All                              | `systemd`: renders/enables `restic-stats@.service`; `launchd`: adds `--with-stats`              |
| `SCHED_CACHE_DIR`                  | empty                                                               | All                              | Opt-in base directory for isolated `RESTIC_CACHE_DIR` (resolved against `--workdir`)            |
| `SCHED_CACHE_ISOLATION`            | `user-env` (when `SCHED_CACHE_DIR` is set)                          | All                              | Sub-path isolation under `SCHED_CACHE_DIR`: `user-env`, `env`, `user`, or `none`                |
| `SCHED_CACHE_USER`                 | derived per backend                                                 | All                              | Override user segment for `user` / `user-env` cache isolation (username or UID token)           |
| `SCHED_XDG_CACHE_HOME`             | empty                                                               | All                              | Opt-in `XDG_CACHE_HOME` injected into rendered service environments (resolved via `--workdir`)  |
| `SYSTEMD_UNIT_AFTER`               | `network-online.target` (system), empty (`user`)                    | `systemd-*`                      | `[Unit]` `After=` targets (set `SYSTEMD_UNIT_AFTER=""` to omit)                                 |
| `SYSTEMD_UNIT_EXTRA`               | empty                                                               | `systemd-*`                      | Extra `[Unit]` lines appended to service units                                                  |
| `SYSTEMD_TIMEOUT`                  | empty                                                               | `systemd-*`                      | Service timeout (`TimeoutSec=` on `systemd-219`, `TimeoutStartSec=` on `245+`)                  |
| `SYSTEMD_SERVICE_EXTRA`            | empty                                                               | `systemd-*`                      | Extra `[Service]` lines (for example `IOSchedulingClass=idle`)                                  |
| `SYSTEMD_SERVICE_INSTALL`          | empty                                                               | `systemd-*`                      | Optional `[Install]` block appended to service templates                                        |
| `SYSTEMD_START_LIMIT_BURST`        | empty                                                               | `systemd-*`                      | Opt-in `StartLimitBurst=` integer (`[Unit]` on `245+`, `[Service]` on `systemd-219`)            |
| `SYSTEMD_START_LIMIT_INTERVAL_SEC` | empty                                                               | `systemd-*`                      | Opt-in `StartLimitIntervalSec=` (`[Unit]`, `245+`) / `StartLimitInterval=` (`[Service]`, `219`) |
| `SYSTEMD_TIMER_UNIT_EXTRA`         | empty                                                               | `systemd-*`                      | Extra `[Unit]` lines appended to timer units                                                    |
| `SYSTEMD_TIMER_PERSISTENT`         | empty                                                               | `systemd-*`                      | Default `Persistent=true\|false` for timers                                                     |
| `SYSTEMD_TIMER_ON_BOOT_SEC`        | empty                                                               | `systemd-*`                      | Default `OnBootSec=` for timers                                                                 |
| `SYSTEMD_TIMER_ACCURACY_SEC`       | empty                                                               | `systemd-*`                      | Default `AccuracySec=` for timers                                                               |
| `SYSTEMD_TIMER_WANTED_BY`          | `timers.target`                                                     | `systemd-*`                      | `[Install]` `WantedBy=` target for timers                                                       |
| `SYSTEMD_STATS_WANTED_BY`          | `restic-backup@%i.service`                                          | `systemd-*`                      | `[Install]` `WantedBy=` target for `restic-stats@.service`                                      |
| `SYSTEMD_RANDOMIZED_DELAY`         | empty                                                               | `systemd-system`, `systemd-user` | Default `RandomizedDelaySec=` for timers (forbidden on `systemd-219`)                           |
| `SYSTEMD_RESTART`                  | empty                                                               | `systemd-system`, `systemd-user` | Opt-in `[Service]` `Restart=` (`no`, `on-failure`, `on-abnormal`, `on-abort`, `on-watchdog`)    |
| `SYSTEMD_RESTART_SEC`              | empty                                                               | `systemd-system`, `systemd-user` | Opt-in `[Service]` `RestartSec=` finite duration (requires active `SYSTEMD_RESTART`)            |
| `SYSTEMD_USER_CONDITION_USER`      | `true`                                                              | `systemd-user`                   | Emits `ConditionUser=!root` unless `ConditionUser=` is already set                              |
| `SYSTEMD_219_JITTER_MIN`           | empty                                                               | `systemd-219`                    | Minimum integer seconds for `ExecStartPre` `shuf` sleep jitter (requires `JITTER_MAX`)          |
| `SYSTEMD_219_JITTER_MAX`           | empty                                                               | `systemd-219`                    | Maximum integer seconds for `ExecStartPre` `shuf` sleep jitter (`>= SYSTEMD_219_JITTER_MIN`)    |
| `LAUNCHD_LABEL_PREFIX`             | `local.restic`                                                      | `launchd-*`                      | Prefix for generated plist labels (`<prefix>-<type>-<schedule>.<id>`)                           |
| `LAUNCHD_DAEMON_USER`              | empty                                                               | `launchd-daemon`                 | `<key>UserName</key>` account for system `LaunchDaemons` (and default daemon cache user)        |
| `LAUNCHD_AGENT_UID`                | `id -u`                                                             | `launchd-agent`                  | Optional GUI domain UID override (`gui/<uid>`) for live `launchctl` operations                  |
| `LAUNCHD_LOG_DIR`                  | empty                                                               | `launchd-*`                      | Sets `StandardOutPath`/`StandardErrorPath` (`<dir>/<label>.log`) and `RESTIC_FLEET_LOG_DIR`     |
| `LAUNCHD_LOG_MAX_BYTES`            | empty (agent default `10485760`)                                    | `launchd-*`                      | Non-negative integer injected as `RESTIC_FLEET_LOG_MAX_BYTES` in plist `EnvironmentVariables`   |
| `LAUNCHD_LOG_MAX_GENERATIONS`      | empty (agent default `5`)                                           | `launchd-*`                      | Non-negative integer injected as `RESTIC_FLEET_LOG_MAX_GENERATIONS` in `EnvironmentVariables`   |
| `LAUNCHD_PATH`                     | empty                                                               | `launchd-*`                      | Sets `PATH` in `EnvironmentVariables` unless defined in `SCHED_ENVIRONMENT`                     |
| `LAUNCHD_EXTRA_XML`                | empty                                                               | `launchd-*`                      | Additional plist XML key/value elements inserted into the root `<dict>`                         |

## Job Declarations (`restic-fleet::job::*`)

Declare scheduled jobs in `.conf.restic-fleet` by calling the namespaced `restic-fleet::job::*` functions provided by
`src/lib/commands/units/manage.sh` during manifest loading. Every option accepts both `--flag value` and
`--flag=value`, and validation errors report the exact `<file>:<line>` location in `.conf.restic-fleet`.

| Function                    | Required Flags                                               | Rendered `systemd` Units                                       | Rendered `launchd` Plist                        |
| :-------------------------- | :----------------------------------------------------------- | :------------------------------------------------------------- | :---------------------------------------------- |
| `restic-fleet::job::backup` | `--schedule`, `--instance <conf>-<env>`, `--calendar`        | `restic-backup@.service`, `restic-backup-<schedule>@.timer`    | `<prefix>-backup-<schedule>.<conf>-<env>.plist` |
| `restic-fleet::job::check`  | `--schedule`, `--env <env>`, `--calendar`                    | `restic-check@.service`, `restic-check-<schedule>@.timer`      | `<prefix>-check-<schedule>.<env>.plist`         |
| `restic-fleet::job::prune`  | `--schedule`, `--env <env>`, `--calendar`                    | `restic-prune@.service`, `restic-prune-<schedule>@.timer`      | `<prefix>-prune-<schedule>.<env>.plist`         |
| `restic-fleet::job::copy`   | `--schedule`, `--target <env>`, `--from <env>`, `--calendar` | `restic-copy@.service`, `<unit>.d/10-restic-fleet.conf`, timer | `<prefix>-copy-<schedule>.<target_env>.plist`   |
| `restic-fleet::job::custom` | `--name <unit_name>`, `--calendar`, `--command <cmd>`        | `<unit_name>.service`, `<unit_name>.timer`                     | `<prefix>.<unit_name>.plist`                    |

Example manifest snippet:

```bash
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_FLOCK_FILE="/run/restic-fleet.flock"
SCHED_ENVIRONMENT="RESTIC_FLEET_BIN_PATH=/usr/local/bin"

restic-fleet::job::backup \
    --schedule daily \
    --instance srv-primary-infra \
    --calendar '*-*-* 02:30:00'

restic-fleet::job::copy \
    --schedule daily \
    --target offsite \
    --from primary-infra \
    --calendar '*-*-* 05:00:00' \
    --tag srv --tag db \
    --with-stats

restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/usr/bin/make -C /srv backup-apps-and-restart' \
    --description 'Monthly full application backup'
```

On `systemd`, `restic-copy@.service` expands `--from-env-file ${RESTIC_FLEET_COPY_FROM_ENV_FILE}` while each target
instance drop-in (`restic-copy@<target>.service.d/10-restic-fleet.conf`) binds the source environment file:

```ini
[Service]
Environment="RESTIC_FLEET_COPY_FROM_ENV_FILE=/srv/app/restic/.env.restic.primary-infra"
```

### Supported Optional Job Flags

Boolean options use standard GNU `--flag` (`true`) and `--no-flag` (`false`) syntax:

| Flag                               | Valid Job Types                         | Effect                                                                                         |
| :--------------------------------- | :-------------------------------------- | :--------------------------------------------------------------------------------------------- |
| `--randomized-delay <dur>`         | All (`systemd-*`, except `systemd-219`) | Per-job `RandomizedDelaySec=` override (ignored by `launchd-*`)                                |
| `--persistent` / `--no-persistent` | All (`systemd-*`)                       | Per-job `Persistent=true\|false` override (ignored by `launchd-*`)                             |
| `--on-boot-sec <dur>`              | All (`systemd-*`)                       | Per-job `OnBootSec=` override (ignored by `launchd-*`)                                         |
| `--accuracy-sec <dur>`             | All (`systemd-*`)                       | Per-job `AccuracySec=` override (ignored by `launchd-*`)                                       |
| `--timeout <dur>`                  | All (`systemd-*`)                       | Per-job `TimeoutSec=` / `TimeoutStartSec=` override (ignored by `launchd-*`)                   |
| `--working-dir <dir>`              | All                                     | Per-job `WorkingDirectory` override (resolved against `--workdir`)                             |
| `--cache-dir <dir>`                | All                                     | Per-job literal `RESTIC_CACHE_DIR` override (resolved via `--workdir`)                         |
| `--flock` / `--no-flock`           | All                                     | Enables or disables `SCHED_FLOCK_FILE` wrapping for this job                                   |
| `--label <label>`                  | All (`launchd-*`)                       | Overrides the generated `launchd` plist `<key>Label</key>` and filename                        |
| `--description <text>`             | `custom` (`systemd-*`)                  | Custom `[Unit]` `Description=` for custom jobs (ignored by `launchd-*`)                        |
| `--with-stats` / `--no-with-stats` | `backup`, `prune`, `copy`               | Appends `--with-stats` (`--no-with-stats` suppresses `launchd` default)                        |
| `--tag <tag>`                      | `copy`                                  | Repeatable; passes `--tag <tag>` to `restic-fleet copy`                                        |
| `--host <host>`                    | `copy`                                  | Repeatable; passes `--host <host>` to `restic-fleet copy`                                      |
| `-- <arg>...`                      | `backup`, `check`, `prune`, `copy`      | Literal extra flags appended to the command (for example `-- --prune-mode forget-prune`)       |

On `systemd`, whenever jobs in the same template group differ in calendar, timer options, or service options (or set
per-job overrides such as `--cache-dir`), `restic-fleet units` emits a minimal `<unit>.d/10-restic-fleet.conf` drop-in.
Conflicting service options (including `--cache-dir`) or `--from` values for the same instance across schedules fail
validation immediately.

All rendered `ExecStart=` lines and `launchd` `<key>ProgramArguments</key>` entries invoke `<BIN_DIR>/restic-fleet`
followed by the subcommand (`backup`, `check`, `copy`, `prune`, or `stats`).

## Opt-In Cache Directory Isolation

All cache isolation directives (`SCHED_CACHE_DIR`, `SCHED_CACHE_ISOLATION`, `SCHED_CACHE_USER`, `SCHED_XDG_CACHE_HOME`,
and per-job `--cache-dir`) are disabled by default. When none are configured (and `SCHED_ENVIRONMENT` does not define
them), rendered units omit both `RESTIC_CACHE_DIR` and `XDG_CACHE_HOME`, leaving cache placement to `restic`'s standard
OS cache directory.

### Isolation Modes (`SCHED_CACHE_ISOLATION`)

When `SCHED_CACHE_DIR` is set, `restic-fleet units` injects `RESTIC_CACHE_DIR` into rendered `systemd` service templates
(including `restic-stats@.service`), `systemd` custom services, and `launchd` plists according to
`SCHED_CACHE_ISOLATION` (defaulting to `user-env`):

| Mode       | Derived `RESTIC_CACHE_DIR` Path | Notes                                                                                 |
| :--------- | :------------------------------ | :------------------------------------------------------------------------------------ |
| `user-env` | `<base>/<user>/<id>`            | Default when `SCHED_CACHE_DIR` is set (`%i` on `systemd` templates, job ID elsewhere) |
| `env`      | `<base>/<id>`                   | Isolates by instance, env, target, or custom job name (`%i` on `systemd` templates)   |
| `user`     | `<base>/<user>`                 | Isolates by service user only                                                         |
| `none`     | `<base>`                        | Uses `SCHED_CACHE_DIR` verbatim with no appended segments                             |

Setting `SCHED_CACHE_ISOLATION` without `SCHED_CACHE_DIR`, or setting `SCHED_CACHE_USER` without `SCHED_CACHE_DIR` or
when isolation is `env` or `none`, fails validation.

### User Derivation per Backend

For `user` and `user-env` isolation, `<user>` defaults per `SCHED_BACKEND` unless overridden with `SCHED_CACHE_USER`
(must be a username or numeric UID token matching `^[A-Za-z0-9_][A-Za-z0-9._-]*$`):

| Backend          | Default `<user>` Segment                                   | Override & Validation Notes                                                |
| :--------------- | :--------------------------------------------------------- | :------------------------------------------------------------------------- |
| `systemd-system` | Last `User=` in `SYSTEMD_SERVICE_EXTRA`, else `root`       | Derived `User=` is validated as a safe username/UID token                  |
| `systemd-219`    | Last `User=` in `SYSTEMD_SERVICE_EXTRA`, else `root`       | Same as `systemd-system`; `CacheDirectory=` / `CacheDirectoryMode=` banned |
| `systemd-user`   | `%u` (`systemd` user specifier expanded at runtime)        | Set `SCHED_CACHE_USER` to emit a literal segment instead of `%u`           |
| `launchd-daemon` | `LAUNCHD_DAEMON_USER`, else `root`                         | Derived `LAUNCHD_DAEMON_USER` is validated as a safe username/UID token    |
| `launchd-agent`  | `$USER` (fallback `id -un`; ignores `LAUNCHD_DAEMON_USER`) | Fails if empty; set `SCHED_CACHE_USER` explicitly when needed              |

### Path Resolution, Precedence, Triggered Stats & Guards

- **Relative `--workdir` resolution & validation**: `SCHED_CACHE_DIR`, `SCHED_XDG_CACHE_HOME`, and per-job `--cache-dir`
  resolve relative paths against `--workdir` (`WORKDIR` in `Makefile`), stripping leading `./` and trailing slashes.
  Values must be non-empty, have no leading/trailing whitespace or control characters, must not start with unexpanded
  `~` (use an absolute path, `"${HOME}/..."`, or a `--workdir`-relative path), and must not resolve to `/` or contain
  `//`, `.`, or `..` segments. Under `env` and `user-env`, every job ID (`--instance`, `--env`, `--target`, or
  `--name`) is validated as a safe single path segment.
- **Safe literal escaping**: On `systemd`, literal path segments escape `\`, `"`, and `%` (`%%`) in `Environment=`
  lines while preserving derived `%u` and template `%i` specifiers. On `launchd`, plist values are XML-escaped.
- **Override precedence (highest to lowest in rendered units)**:
  1. **Per-job `--cache-dir <dir>`**: Sets a literal `RESTIC_CACHE_DIR` for that job (without appending `<user>` or
     `<id>` segments), overriding both `SCHED_CACHE_DIR` and any `RESTIC_CACHE_DIR` entry in `SCHED_ENVIRONMENT`. It
     works either alongside `SCHED_CACHE_DIR` or standalone. On `systemd` templates it emits a per-instance
     `restic-<type>@<id>.service.d/10-restic-fleet.conf` drop-in; on `systemd` custom jobs and `launchd` plists it
     replaces the unit's `RESTIC_CACHE_DIR` entry directly with strictly one definition.
  2. **Explicit `SCHED_ENVIRONMENT` entries**: Defining `RESTIC_CACHE_DIR=...` or `XDG_CACHE_HOME=...` in
     `SCHED_ENVIRONMENT` independently overrides `SCHED_CACHE_DIR` or `SCHED_XDG_CACHE_HOME` on base units without
     emitting duplicate keys (overriding only `XDG_CACHE_HOME` leaves derived `RESTIC_CACHE_DIR` intact).
  3. **`SCHED_CACHE_DIR` and `SCHED_XDG_CACHE_HOME`**: Populate base templates and plists when no higher-precedence
     override is present. See
     [Unit-Injected Environment](configuration.md#5-read-only-runtime-context--unit-injected-environment-restic_fleet_)
     in [docs/configuration.md](configuration.md) for runtime environment details.
- **Triggered `restic-stats@` units & drop-ins**: On `systemd`, `restic-stats@.service` inherits the template
  `XDG_CACHE_HOME` and isolated `RESTIC_CACHE_DIR` (`%i` matches `restic-backup@%i.service`). When a `backup` job sets
  `--cache-dir <dir>` and `SCHED_STATS_ENABLED="true"`, `restic-fleet units` emits matching
  `Environment="RESTIC_CACHE_DIR=..."` drop-ins for both `restic-backup@<instance>.service.d/10-restic-fleet.conf` and
  `restic-stats@<instance>.service.d/10-restic-fleet.conf`. On `launchd`, inline `--with-stats` inherits the backup
  plist's `EnvironmentVariables`.
- **Duplicate & `systemd-219` guards**:
  - On `systemd-*`, raw `Environment=` lines setting `RESTIC_CACHE_DIR` or `XDG_CACHE_HOME` in `SYSTEMD_SERVICE_EXTRA`
    fail validation when `SCHED_CACHE_DIR`, `--cache-dir`, or `SCHED_XDG_CACHE_HOME` is active (use `SCHED_ENVIRONMENT`
    instead).
  - On `systemd-219`, `CacheDirectory=` and `CacheDirectoryMode=` (introduced in `systemd 235`) are rejected in
    `SYSTEMD_SERVICE_EXTRA` and across all rendered unit files; use `SCHED_CACHE_DIR` instead.
  - On `launchd-*`, `<key>EnvironmentVariables</key>` in `LAUNCHD_EXTRA_XML` fails validation when `SCHED_CACHE_DIR`,
    `SCHED_XDG_CACHE_HOME`, `SCHED_ENVIRONMENT`, `LAUNCHD_PATH`, `LAUNCHD_LOG_DIR`, `LAUNCHD_LOG_MAX_*`, or any job
    `--cache-dir` is set.

Example manifest snippet:

```bash
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_ISOLATION="user-env"
# Optional explicit user override or shared XDG cache base:
# SCHED_CACHE_USER="alice"
# SCHED_XDG_CACHE_HOME="/var/cache/restic-fleet/xdg"
```

## Opt-In Hardening & Priority Presets

Hardening and resource-priority directives stay disabled by default so `sudo` wrappers, `setcap` binaries, and
default root caches work out of the box. Opt in through `SYSTEMD_SERVICE_EXTRA` on `systemd-*` or `LAUNCHD_EXTRA_XML`
on `launchd-*` after reviewing the constraints below.

Commented `systemd` preset (`systemd-system` and `systemd-219`):

```bash
# SYSTEMD_SERVICE_EXTRA="PrivateTmp=yes
# ProtectSystem=full
# NoNewPrivileges=yes
# Nice=10
# IOSchedulingClass=idle"
```

Commented `launchd` priority equivalent (`launchd-daemon` and `launchd-agent`):

```bash
# LAUNCHD_EXTRA_XML="    <key>LowPriorityIO</key>
#     <true/>
#     <key>Nice</key>
#     <integer>10</integer>"
```

> [!WARNING]
> - **`NoNewPrivileges=yes` breaks `sudo` and `setcap`**: Blocks privilege acquisition across `execve(2)`, which breaks
>   `sudo` in `REPO_RESTIC_CMD`, `sudo` inside hook or notification commands, and `restic` binaries granted capabilities
>   with `setcap` (for example `cap_dac_read_search+ep`). Omit `NoNewPrivileges=yes` whenever any step uses `sudo` or
>   file capabilities. See [Execution Modes & `sudo` Pitfalls](configuration.md#execution-modes--sudo-pitfalls) for
>   `NOPASSWD`, `env_reset`, cache-ownership, and no-TTY notes.
> - **`ProtectHome=` breaks `/root/.cache` and home backups**: `ProtectHome=yes` and `ProtectHome=read-only` block
>   writes to `/root/.cache/restic` (the default cache path when running as `root`) and hide or freeze `/home` and
>   `/root`. Leave `ProtectHome=` unset when backing up `/home` or `/root`, and set `SCHED_CACHE_DIR` (plus
>   `SCHED_XDG_CACHE_HOME` if needed) outside `/root` before enabling `ProtectHome=` on non-home server jobs.
> - **`PrivateTmp=yes` isolates `/tmp` per unit run**: Shared `SCHED_FLOCK_FILE` and `REPO_LOCK_FILE` paths must reside
>   under `/run` (or `/var/run` on `macOS`) or a cache directory, never `/tmp`, or cross-job locking will not see other
>   units' locks.

Compatibility notes by scheduler dialect:

- **`systemd-219` (`Synology DSM 7`)**: Supports `Nice=`, `IOSchedulingClass=`, `NoNewPrivileges=` (`systemd 187+`),
  `PrivateTmp=`, `ProtectSystem=yes|full` (`systemd 214+`), and `ProtectHome=yes|read-only` (`systemd 214+`). Newer
  sandboxing directives introduced in `systemd 231+` / `232+` - including `ProtectSystem=strict`, `ProtectHome=tmpfs`,
  `ReadWritePaths=` (`ReadWriteDirectories=` in `219`), `ProtectKernelTunables=`, `ProtectKernelModules=`,
  `ProtectControlGroups=`, `RestrictSUIDSGID=`, `LockPersonality=`, and `CacheDirectory=` - are unsupported on
  `systemd-219`. Verify mount-namespace directives (`PrivateTmp=yes`, `ProtectSystem=full`) on one DSM unit first
  because custom NAS kernels may restrict mount namespaces.
- **`systemd-user` (`Linux` Desktops)**: `Nice=10` and `IOSchedulingClass=idle` (plus `NoNewPrivileges=yes` when no
  `sudo` or `setcap` binary is used) work directly in unprivileged user units. Never set `ProtectHome=` on desktop user
  backups, and note that `PrivateTmp=yes` and `ProtectSystem=full` under `systemd --user` require unprivileged user
  namespaces.
- **`launchd-daemon` & `launchd-agent` (`macOS`)**: `launchd.plist(5)` does not offer `systemd`-style mount sandboxing
  keys; use `<key>LowPriorityIO</key><true/>` and `<key>Nice</key><integer>10</integer>` in `LAUNCHD_EXTRA_XML` as the
  macOS equivalents of `IOSchedulingClass=idle` and `Nice=10`.

## Platform Dialect Guides

### `systemd-219` (`Synology DSM 7`) & `Synology DSM 6` Note

- **Synology DSM 6 (`Bash 4.3`, Upstart; untested on live DSM 6 hosts)**: DSM 6 does not include `systemd`, so
  `restic-fleet units` is not used on DSM 6. Install only the standalone core with `make install-core` (plus any
  opted-in runtime extensions via `make install-extensions EXTENSIONS="hooks mqtt notify"`) and invoke
  `restic-fleet backup`, `restic-fleet check`, `restic-fleet prune`, `restic-fleet copy`, and `restic-fleet stats`
  directly from DSM Task Scheduler against your `.env.restic.*` and `.conf.backup.*` files (`restic-fleet stats` cleanly
  publishes `next_start: null` when `systemctl` is absent or omits it when `scheduler.sh` is not installed).
- **`systemd 219` guards (`Synology DSM 7`)**: `systemd 219` does not support `RandomizedDelaySec=`, `ExecCondition=`,
  `StartLimitIntervalSec=`, active `Restart=` policies on `Type=oneshot` services (introduced in `systemd 244+`), or
  `CacheDirectory=` / `CacheDirectoryMode=` (introduced in `systemd 235+`); `restic-fleet units` rejects all of them in
  manifest variables, `--randomized-delay`, `SYSTEMD_SERVICE_EXTRA`/`SYSTEMD_UNIT_EXTRA`, and rendered unit validation.
  Use `SCHED_CACHE_DIR` for explicit cache isolation on `systemd-219`.
- `SYSTEMD_START_LIMIT_BURST` and `SYSTEMD_START_LIMIT_INTERVAL_SEC` (finite durations or `0`) remain supported on
  `systemd-219` and automatically render into `[Service]` as `StartLimitBurst=` and `StartLimitInterval=` (timers are
  unaffected).
- Configure `SYSTEMD_219_JITTER_MIN` and `SYSTEMD_219_JITTER_MAX` (for example `30` and `60`) to emit an
  `ExecStartPre` `shuf` sleep jitter instead, and use `/run/restic-fleet.flock` for `SCHED_FLOCK_FILE`.
- `SYSTEMD_TIMEOUT` renders as `TimeoutSec=`.
- Mount and shutdown guards (for example `Requires=volume1.mount`, `Conflicts=safe-shutdown.target`,
  `Before=safe-shutdown.target`) belong in `SYSTEMD_UNIT_EXTRA`.
- Validation checks directive guards across all rendered files and runs `systemd-analyze verify` on non-template custom
  units (`systemd 219` cannot verify uninstantiated `@` templates).

### `systemd-system` (`Linux` Servers)

- Installs into `/etc/systemd/system` by default and validates template units by symlinking `@.` templates to
  `@dummy.` inside a temporary staging directory before calling `systemd-analyze verify`.
- Supports `RandomizedDelaySec=`, `TimeoutStartSec=`, and `RequiresMountsFor=` in `SYSTEMD_UNIT_EXTRA`, emits
  `RuntimeDirectory=restic-fleet` on rendered service units, and uses `SCHED_FLOCK_FILE="/run/restic-fleet.flock"` for
  host-wide serialization.
- Supports opt-in transient-failure retries across rendered `Type=oneshot` service units (never `.timer` units) via
  `SYSTEMD_RESTART="on-failure"`, `SYSTEMD_RESTART_SEC="3"`, `SYSTEMD_START_LIMIT_BURST="2"`, and
  `SYSTEMD_START_LIMIT_INTERVAL_SEC="10"` (all disabled by default). `Restart=` and `RestartSec=` render in `[Service]`
  while `StartLimitIntervalSec=` and `StartLimitBurst=` render in `[Unit]`. Size `SYSTEMD_START_LIMIT_INTERVAL_SEC`
  above `SYSTEMD_RESTART_SEC * SYSTEMD_START_LIMIT_BURST` so rapid failure loops trip the burst cap. `Restart=always`
  and `Restart=on-success` are rejected because `systemd` forbids them on `Type=oneshot` services.
- When `DESTDIR` is empty and `SELinux` is enforcing (`selinuxenabled`), `install-core`, `install-extensions`,
  `install-commands`, `install`, and `restic-fleet units install` automatically run `restorecon -RF` on installed files.

### `systemd-user` (`Linux` Desktops)

- Installs non-`root` units into `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user` and automatically injects
  `ConditionUser=!root` (`SYSTEMD_USER_CONDITION_USER="true"`).
- Supports `SCHED_EXEC_WRAPPER` for session inhibition:
  `SCHED_EXEC_WRAPPER='/usr/bin/gnome-session-inhibit --inhibit suspend --reason "Restic backup"'`.
- Supports the same opt-in `SYSTEMD_RESTART`, `SYSTEMD_RESTART_SEC`, `SYSTEMD_START_LIMIT_BURST`, and
  `SYSTEMD_START_LIMIT_INTERVAL_SEC` retry directives as `systemd-system` (`StartLimit*` in `[Unit]`, `Restart*` in
  `[Service]`).
- Pair `SYSTEMD_TIMER_PERSISTENT="true"` and `SYSTEMD_TIMER_ON_BOOT_SEC="15min"` with
  `SYSTEMD_SERVICE_EXTRA="IOSchedulingClass=idle"` for workstations that sleep overnight.
- Runs `systemd-analyze --user verify` (skipping cleanly with a warning in headless environments without a user D-Bus
  session) and `systemctl --user daemon-reload`.

### `launchd-daemon` & `launchd-agent` (`macOS`)

- Renders one concrete `.plist` per job (`launchd-daemon` -> `/Library/LaunchDaemons` with optional
  `LAUNCHD_DAEMON_USER` and `SCHED_FLOCK_FILE="/var/run/restic-fleet.flock"`, `launchd-agent` ->
  `~/Library/LaunchAgents` under `gui/<uid>` without `sudo`).
- Validates every plist via `plutil -lint` on `macOS` (falling back to `xmllint --nonet --noout` on `Linux`).
- Converts `<calendar>` into `<key>StartCalendarInterval</key>`:
  - Explicit key/value syntax: `Hour=4,Minute=0` or `Day=1,Hour=5,Minute=30` (keys: `Month`, `Day`, `Weekday`,
    `Hour`, `Minute`).
  - `systemd` shorthands and `OnCalendar` expressions: `daily`, `weekly`, `monthly`, `*-*-* 04:00`,
    `Sun *-*-* 05:15`, `*-*-01 05:30`, `*-01-15 06:00`.
  - Multiple schedules separated by `;` (for example `Hour=4,Minute=0;Hour=16,Minute=0`) render as an `<array>` of
    `<dict>` entries.
- When `SCHED_STATS_ENABLED="true"` (default), `restic-fleet::job::backup` entries automatically pass `--with-stats`
  inline unless overridden with `--no-with-stats`.
- `restic-fleet units enable` runs `launchctl bootout` (ignoring unloaded errors), `launchctl bootstrap`, and
  `launchctl enable`
  against `system` (`launchd-daemon`) or `gui/<uid>` (`launchd-agent`; override with `LAUNCHD_AGENT_UID` if needed).
- Setting `LAUNCHD_LOG_DIR` populates `StandardOutPath`, `StandardErrorPath`, and `RESTIC_FLEET_LOG_DIR` (activating
  automatic `gzip` `copytruncate` rotation inside every agent), while optional `LAUNCHD_LOG_MAX_BYTES` and
  `LAUNCHD_LOG_MAX_GENERATIONS` inject `RESTIC_FLEET_LOG_MAX_BYTES` and `RESTIC_FLEET_LOG_MAX_GENERATIONS` into plist
  `EnvironmentVariables` (overridable via `SCHED_ENVIRONMENT` without emitting duplicate XML keys):

```xml
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>RESTIC_FLEET_LOG_DIR</key>
        <string>/opt/homebrew/var/log/restic</string>
        <key>RESTIC_FLEET_LOG_MAX_BYTES</key>
        <string>10485760</string>
        <key>RESTIC_FLEET_LOG_MAX_GENERATIONS</key>
        <string>5</string>
    </dict>
```

- Use `LAUNCHD_EXTRA_XML` with `<key>LowPriorityIO</key><true/>` and `<key>Nice</key><integer>10</integer>` for
  background disk I/O and CPU scheduling priority.

## Lifecycle, Orphan Pruning & `DESTDIR` Staging

- **Manifest tracking & orphan cleanup**: Every `restic-fleet units install` run writes a sorted list of managed
  relative paths to `.restic-fleet.manifest` (or `SCHED_MANIFEST_FILE`). When you rename or remove a job from
  `.conf.restic-fleet`, the next `restic-fleet units install` run stops/disables the obsolete unit (on live installs),
  deletes the orphaned unit or drop-in file, removes empty `.d` directories, and reloads `systemd` only when files
  changed.
- **Drift verification**: `restic-fleet units check --config ... --workdir ... --prefix ...` checks that `restic-fleet`
  exists and is executable, every installed unit matches rendered output byte-for-byte, and `.restic-fleet.manifest`
  contains no missing or orphaned entries.
- **Dry-run rendering & `DESTDIR` staging**:
  - Use `render` to inspect generated units in a scratch directory without installing:

```bash
./src/bin/restic-fleet units render \
    --config docs/examples/fedora-server/.conf.restic-fleet \
    --workdir docs/examples/fedora-server \
    --prefix /usr/local \
    --output-dir /tmp/rendered-units
```

  - Or combine `DESTDIR` with `Makefile` file-install targets (`install`, `install-core`, `install-extensions`,
    `install-commands`) and `restic-fleet units <action> --destdir /tmp/restic-stage` to test a full or selective
    installation layout without touching system paths or invoking live `systemctl`, `launchctl`, or `restorecon`:

```bash
make install PREFIX=/usr/local DESTDIR=/tmp/restic-stage
/tmp/restic-stage/usr/local/bin/restic-fleet units install \
    --config docs/examples/fedora-server/.conf.restic-fleet \
    --workdir docs/examples/fedora-server \
    --prefix /usr/local \
    --destdir /tmp/restic-stage
/tmp/restic-stage/usr/local/bin/restic-fleet units check \
    --config docs/examples/fedora-server/.conf.restic-fleet \
    --workdir docs/examples/fedora-server \
    --prefix /usr/local \
    --destdir /tmp/restic-stage
```

## Multi-Host Staggered Scheduling Guidance

When multiple hosts share the same remote repositories (for example `primary-infra`, `secondary-infra`, and
`cloud-infra`), follow three rules to prevent lock contention and repository churn:

1. **Stagger daily backups by host**: Give each host its own start window separated by `60-90` minutes and apply small
   jitter (`30-60s`).
2. **Decouple `forget` from `prune`**: Set `BACKUP_PRUNE_MODE="forget"` in `.conf.backup.*` on every host and schedule
   weekly `restic-fleet::job::prune` (`restic-fleet prune`) on **one** dedicated server host in an isolated off-peak
   window.
3. **Isolate `check` and cold-backup custom jobs**: Schedule monthly `restic-fleet::job::check` (`restic-fleet check`)
   and monthly application-stop `restic-fleet::job::custom` jobs on distinct days/hours, and share a host-local
   `SCHED_FLOCK_FILE` across all jobs on the same machine.

Example conflict-free `4`-host fleet layout (all times local):

| Synthetic Host   | Dialect          | Daily Backups                                                                           | Weekly / Monthly Maintenance                                                    |
| :--------------- | :--------------- | :-------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------ |
| `nas-01`         | `systemd-219`    | `srv:{primary,secondary,cloud}-infra` at `01:00` (`30-60s` `shuf`, `forget`)            | `check`: `02` of month at `06:00`; monthly full job: `15` of month at `06:00`   |
| `app-01`         | `systemd-system` | `{srv,db}:{primary,secondary,cloud}-infra` at `02:30` (`60s` delay, `forget`)           | `prune`: `Sun 05:15` (`60s` delay); monthly full job: `16` of month at `06:00`  |
| `mac-01`         | `launchd-daemon` | `srv` staggered: `04:00`, `04:15`, `04:30` (`--with-stats`, `forget`)                   | Monthly full job: `01` of month at `05:30`                                      |
| `workstation-01` | `systemd-user`   | `home:{primary,cloud}` daily (`15m` boot, `30m` delay, `forget-prune` on private repos) | `check`: monthly (`1h` delay)                                                   |
