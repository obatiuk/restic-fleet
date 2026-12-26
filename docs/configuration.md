# Configuration Reference

Read when: authoring `.env.restic.<env>`, `.env.mqtt.<env>`, `.conf.backup.<conf>`, or `.conf.restic-fleet` files, using
built-in `restic-fleet::backup::*` and preloaded helpers, configuring pre-flight or post-upload hooks, enabling
notification backends, or integrating `Home Assistant` `MQTT` autodiscovery.

## Variable Namespace Overview & Load Order

`restic-fleet` partitions every variable by prefix so you can tell at a glance which file owns a setting, whether it is
exported to child processes, and whether it belongs to an upstream tool:

| Prefix Namespace                           | Home File / Owner                        | Exported | Purpose                                                                                |
| :----------------------------------------- | :--------------------------------------- | :------- | :------------------------------------------------------------------------------------- |
| `RESTIC_*`, `RCLONE_*`, `AWS_*`, `B2_*`    | `.env.restic.<env>` / unit env           | Yes      | Native upstream `restic`, `rclone`, and cloud SDK variables (`RESTIC_CACHE_DIR`, etc.) |
| `XDG_*`, `PATH`, `NO_COLOR`                | Unit env / OS session                    | Yes      | Standard freedesktop and POSIX environment variables                                   |
| `REPO_*` (`26` variables)                  | `.env.restic.<env>`                      | Yes*     | Per-repository locking, `restic` command/args, extensions, hooks, alerts, and `MQTT`   |
| `MQTT_*` (`11` variables)                  | `.env.mqtt.<env>` (`REPO_MQTT_ENV_FILE`) | Yes*     | Shared `MQTT` broker connection, origin override, and uplink pre-flight check          |
| `BACKUP_*` (`9` variables)                 | `.conf.backup.<conf>`                    | No       | Per-backup-set `Bash` argument arrays, retention mode, OS/extra tags, and temp paths   |
| `SCHED_*`, `SYSTEMD_*`, `LAUNCHD_*` (`41`) | `.conf.restic-fleet`                     | No       | Cross-platform and dialect-specific scheduler unit generator directives                |
| `RESTIC_FLEET_*` (`15` variables)          | Agents & rendered scheduler units        | Mixed    | Read-only runtime context globals and unit-injected internal runtime settings          |

*\*`REPO_ARGS_*` are `Bash` indexed arrays (unexported in subshells), and `MQTT_PASSWORD` is immediately un-exported
with `export -n` after sourcing `.env.restic.<env>` and `REPO_MQTT_ENV_FILE` so broker passwords stay in-process only.*

Agents load configuration in five deterministic stages:

1. **Unit environment** (optional, injected before agent startup): `RESTIC_CACHE_DIR`, `XDG_CACHE_HOME`,
   `RESTIC_FLEET_LOG_DIR`, `RESTIC_FLEET_LOG_MAX_BYTES`, `RESTIC_FLEET_LOG_MAX_GENERATIONS`, `RESTIC_FLEET_BIN_PATH`,
   `RESTIC_FLEET_COPY_FROM_ENV_FILE` (`systemd` `restic-copy@` drop-ins), and `PATH`, rendered by
   `restic-fleet units` (`src/lib/commands/units/manage.sh`) from `.conf.restic-fleet`.
2. **Repository environment** (`.env.restic.<env>` or `--env-file <path>`, required): sourced with `set +a` so top-level
   `local` variables stay private even from child commands inside the file; newly assigned or modified non-local scalar
   variables are then exported for `restic` and backend tools (`MQTT_PASSWORD` is un-exported via `export -n`).
3. **Shared `MQTT` environment** (`REPO_MQTT_ENV_FILE`, optional, such as `.env.mqtt.<env>`): sourced once with the same
   isolated loader (un-exporting `MQTT_PASSWORD`) whenever `REPO_MQTT_ENABLED="true"`, `REPO_NOTIFY_BACKENDS` includes
   `mqtt`, or `REPO_PREFLIGHT_MQTT="true"`.
4. **Backup set configuration** (`.conf.backup.<conf>` or `--conf-file <path>`, `restic-fleet backup` only): sourced
   in-process without `set -a` so local helper variables and `BACKUP_ARGS_*` `Bash` arrays stay unexported.
5. **Copy source repository** (`--from-env-file <path>`, `restic-fleet copy` only): a plain `.env.restic.<from_env>`
   repository file loaded inside an isolated NUL-framed subshell. `restic-fleet copy` maps its `RESTIC_REPOSITORY`,
   `RESTIC_PASSWORD`, `RESTIC_PASSWORD_FILE`, `RESTIC_PASSWORD_COMMAND`, and `RESTIC_KEY_HINT` to `restic`'s
   `RESTIC_FROM_*` variables in memory without overwriting target `RESTIC_*` settings; any `RESTIC_FROM_*` variables
   defined inside the source file are ignored.

### Invocation Flags and Instance Resolution

- `restic-fleet check` and `restic-fleet prune` take `--env-file <path>`; `restic-fleet copy` requires
  `--env-file <target>` and `--from-env-file <source>`.
- `restic-fleet backup` and `restic-fleet stats` accept either explicit file flags (`--env-file`, plus `--conf-file`
  for `backup` or optional `--backup-conf-name <name>` for `stats`) or `--config-dir <dir> --instance <conf>-<env>` for
  `systemd` `@.service` template units and `launchd` plists. When `--instance` is used without `--config-dir`,
  `restic-fleet` falls back to `RESTIC_FLEET_CONFIG_DIR`, `${XDG_CONFIG_HOME}/restic-fleet` (or
  `${HOME}/.config/restic-fleet` when `XDG_CONFIG_HOME` is unset), then `/etc/restic-fleet`.
- `restic-fleet doctor [--config <path>]` runs read-only checks on `Bash`, self-contained core runtime, optional
  extension installation status (`hooks`, `mqtt`, `nm-online`, `notify`, `scheduler`), required and optional tools, and
  optional manifest/secret permissions without sourcing `.env.*` / `.conf.backup.*` files or printing values. When
  installed, `doctor` invokes each extension's read-only `restic-fleet::<ext>::inspect` callback to verify required
  runtime binaries for enabled features without executing user configs. When `--config` is omitted, both `doctor` and
  `units` fall back to `RESTIC_FLEET_CONFIG`, `${XDG_CONFIG_HOME}/restic-fleet/.conf.restic-fleet` (or
  `${HOME}/.config/restic-fleet/.conf.restic-fleet` when `XDG_CONFIG_HOME` is unset), then
  `/etc/restic-fleet/.conf.restic-fleet` (`doctor` stays green if none exist, while `units` errors). Absent optional
  extensions print `Info:` only; `doctor` fails only when required tools are missing or decrypted `.env.*` /
  `.conf.backup.*` files enable an extension that is not installed (comments and `*.example` files are skipped).
- **Longest-prefix `--instance` matching**: `src/bin/restic-fleet` (folded config API) lists all `.conf.backup.*` files
  in `<dir>` sorted by descending short-name length (lexicographic tie-breaker) and picks the first `<conf>` where
  `<instance>` starts with `<conf>-` and `<dir>/.env.restic.<rest>` exists on disk. Both `<conf>` and `<env>` may
  contain hyphens (for example, `srv-primary-infra` resolves `conf=srv` and `env=primary-infra`, while `app-db-primary`
  resolves `conf=app-db` and `env=primary`). Keep short names path-safe (letters, digits, hyphens, underscores, or dots;
  no slashes or spaces).
- **Explicit file short-name derivation**: When invoked via `--env-file` or `--conf-file`, short names strip
  `.env.restic.`, `.env.`, trailing `.env`, `.conf.backup.`, `.conf.`, trailing `.conf`, or a leading `.`
  (`--backup-conf-name <name>` overrides the derived backup config name).

### Binary-File Guard & File Permissions

Before sourcing any `.env.restic.*`, `--from-env-file`, `REPO_MQTT_ENV_FILE`, `.conf.backup.*`, or `.conf.restic-fleet`
file, `src/bin/restic-fleet` scans the full file for NUL bytes using POSIX `tr` and `wc` and aborts if the file appears
binary (including locked `git-crypt` blobs). It then checks both the file and its parent directory with POSIX `find -L`
and `-perm` (`-L` follows symlinks to target modes so dotfile symlink managers work cleanly):

| Condition                                                       | Secret Files (`.env.restic.*`, `--from-env-file`, `REPO_MQTT_ENV_FILE`) | Code Files (`.conf.backup.*`, `.conf.restic-fleet`) |
| :-------------------------------------------------------------- | :---------------------------------------------------------------------- | :-------------------------------------------------- |
| World-writable file or parent directory (`-perm -0002`)         | Error (`exit 1`) before sourcing                                        | Error (`exit 1`) before sourcing                    |
| Group-writable file or parent directory (`-perm -0020`)         | `Warning:` on `stderr`, continues                                       | `Warning:` on `stderr`, continues                   |
| Group- or world-readable file (`-perm -0040` or `-perm -0004`)  | `Warning:` on `stderr`, continues                                       | Allowed silently (`0644` / `0640`)                  |
| Owner-only secret (`0600`) in `0700` or `0755` parent directory | Allowed silently                                                        | Allowed silently                                    |

Keep your configuration directory `0700` or `0755` and restrict secret environment files with `chmod 600`. Unlocked
`git-crypt` checkouts (`0644`) and user-private-group directories (`0775` under `umask 0002`) warn without failing.

## 1. Repository Environment (`.env.restic.<env>`)

Store upstream `restic` / `rclone` credentials and all `26` per-repository `REPO_*` settings in `.env.restic.<env>`:

| Variable                        | Default                                                         | Description                                                                                             |
| :------------------------------ | :-------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------ |
| `RESTIC_REPOSITORY`             | required                                                        | Target `restic` repository URL or path (mapped to `RESTIC_FROM_REPOSITORY` via `--from-env-file`)       |
| `RESTIC_PASSWORD`               | empty                                                           | Repository password (mapped to `RESTIC_FROM_PASSWORD` via `--from-env-file`)                            |
| `RESTIC_PASSWORD_FILE`          | empty                                                           | File containing the repository password (mapped to `RESTIC_FROM_PASSWORD_FILE` via `--from-env-file`)   |
| `RESTIC_PASSWORD_COMMAND`       | empty                                                           | Command printing the repository password (mapped to `RESTIC_FROM_PASSWORD_COMMAND` on copy source)      |
| `RESTIC_KEY_HINT`               | empty                                                           | Preferred repository key ID (mapped to `RESTIC_FROM_KEY_HINT` via `--from-env-file`)                    |
| `RESTIC_PROGRESS_FPS`           | empty (suppressed)                                              | Positive FPS prints live `backup` progress to `stderr` (for example `0.016666` for 1/min; `-q` hides)   |
| `RCLONE_CONFIG`                 | empty                                                           | Optional `rclone` config path; standard backend vars (`AWS_*`, `B2_*`, `RESTIC_REST_*`) also export     |
| `REPO_EXTENSIONS`               | auto-selected (`nm-online mqtt hooks notify`)                   | Explicit whitespace-delimited extension names loaded in order (`^[a-z0-9][a-z0-9_-]*$`)                 |
| `REPO_RESTIC_CMD`               | `restic`                                                        | Executable or multi-word wrapper command (such as `sudo ... restic`), split on whitespace into an array |
| `REPO_RETRY_LOCK`               | `30m`                                                           | Duration passed to `restic --retry-lock` by `backup`, `check`, `prune`, and `copy`                      |
| `REPO_LOCK_FILE`                | `$XDG_RUNTIME_DIR`, `$RUNTIME_DIRECTORY`, `/run*`, or cache     | Explicit per-repository local `flock` path (defaults to `<dir>/restic-fleet-<env>.lock`)                |
| `REPO_LOCK_NONBLOCK`            | `false`                                                         | Set `true` (or `1`) to pass `flock -n` and fail immediately on local lock contention                    |
| `REPO_LOCK_WAIT`                | empty (wait indefinitely)                                       | Optional non-negative timeout in seconds passed to `flock -w`                                           |
| `REPO_UNLOCK_ON_EXIT`           | `true`                                                          | Run bounded `restic unlock` in signal or crash trap while armed (never run on `exit 11`)                |
| `REPO_UNLOCK_TIMEOUT`           | `15`                                                            | Duration passed to `timeout <dur> restic unlock` when `timeout` is installed                            |
| `REPO_CHECK_SUBSET`             | `1G`                                                            | Data sample passed to `restic check --read-data-subset` (`none` or empty omits the flag)                |
| `REPO_ARGS_CHECK`               | empty `()`                                                      | `Bash` indexed array of extra flags appended to `restic check`                                          |
| `REPO_ARGS_PRUNE`               | empty `()`                                                      | `Bash` indexed array of extra flags appended to `restic prune`                                          |
| `REPO_ARGS_COPY`                | empty `()`                                                      | `Bash` indexed array of extra flags appended to `restic copy`                                           |
| `REPO_PREFLIGHT_MQTT`           | `false`                                                         | Set `true` on metered/cloud repos to require the `MQTT` uplink check defined in `REPO_MQTT_ENV_FILE`    |
| `REPO_PREFLIGHT_NM_ONLINE`      | `false`                                                         | Set `true` to run NetworkManager `nm-online` before locking                                             |
| `REPO_PREFLIGHT_NM_ONLINE_ARGS` | `-q` (when unset)                                               | Optional whitespace-delimited arguments passed to `nm-online` (set `""` to omit `-q`)                   |
| `REPO_PREFLIGHT_CMD`            | empty                                                           | Custom pre-flight command executed via `bash -c` before locking; non-zero aborts                        |
| `REPO_POST_VERIFY_CMD`          | empty                                                           | Custom post-upload verification command executed via `bash -c` after `backup`, `prune`, or `copy`       |
| `REPO_HOST_NAME`                | short `hostname` (`%%.*`)                                       | Override host label in snapshot tags and `Home Assistant` devices (keep consistent across all repos)    |
| `REPO_MQTT_ENABLED`             | `false`                                                         | Set `true` to publish `Home Assistant` `MQTT` discovery, state, stats, and `mqtt` alerts for this repo  |
| `REPO_MQTT_ENV_FILE`            | empty                                                           | Path to the shared `0600` `MQTT` broker and uplink-check file (such as `.env.mqtt.default`)             |
| `REPO_NOTIFY_BACKENDS`          | `none`                                                          | Whitespace-delimited notification backends (`none`, `notify-send`, `synology`, `mqtt`, `exec`)          |
| `REPO_NOTIFY_SEND_APP`          | `restic backup`                                                 | Application name passed to `notify-send -a`                                                             |
| `REPO_NOTIFY_SEND_ID`           | empty                                                           | Optional numeric desktop notification replacement ID passed to `notify-send -r`                         |
| `REPO_NOTIFY_CMD`               | empty                                                           | Whitespace-delimited command prefix invoked as `<cmd> <severity> <title> <message>` by `exec`           |
| `REPO_NOTIFY_MQTT_TOPIC`        | empty                                                           | Topic receiving `{"title","message"}` alerts (needs `REPO_MQTT_ENABLED="true"` and `mqtt` backend)      |
| `REPO_NOTIFY_MQTT_SEVERITIES`   | `err`                                                           | Whitespace-delimited severities (`info`, `warn`, `err`) forwarded by the `mqtt` notification backend    |

Example `.env.restic.cloud-infra`:

```bash
RESTIC_REPOSITORY="rclone:cloud-remote:restic/cloud-infra"
RESTIC_PASSWORD="REPLACE_WITH_STRONG_PASSWORD"
RCLONE_CONFIG="${RESTIC_FLEET_CONFIG_DIR:-/srv/app/restic}/rclone.conf"

REPO_RETRY_LOCK="30m"
REPO_CHECK_SUBSET="1G"
REPO_ARGS_CHECK=(--with-cache)

REPO_PREFLIGHT_MQTT="true"
REPO_POST_VERIFY_CMD="rclone hashsum sha256 cloud-remote:restic/cloud-infra/data >/dev/null"

REPO_NOTIFY_BACKENDS="mqtt"
REPO_NOTIFY_MQTT_TOPIC="alerts/backups"
REPO_NOTIFY_MQTT_SEVERITIES="err"

REPO_MQTT_ENABLED="true"
REPO_MQTT_ENV_FILE="${RESTIC_FLEET_CONFIG_DIR:-/srv/app/restic}/.env.mqtt.default"
```

To run `restic` under `sudo` from an unprivileged user session for a repository, set a multi-word `REPO_RESTIC_CMD` in
`.env.restic.<env>` (preserving `RESTIC_CACHE_DIR` so elevated runs reuse unit-managed cache directories):

```bash
REPO_RESTIC_CMD="sudo --preserve-env=RESTIC_REPOSITORY,RESTIC_PASSWORD,RESTIC_CACHE_DIR restic"
```

> [!TIP]
> For interactive `restic snapshots` or `restic restore` commands, prefer `restic-fleet exec` over manually running
> `source` in your shell: pass an env name (for example `restic-fleet exec primary -- restic snapshots`) or a direct
> file path (for example `restic-fleet exec ~/.config/restic-fleet/.env.restic.primary -- restic snapshots`).
> `restic-fleet exec` preloads `restic-fleet::*` helpers, isolates top-level `local` variables, enforces binary-file
> and permission checks, and keeps `MQTT_PASSWORD` unexported. If you still `source` a plain-variable file directly,
> provide a default path fallback such as `"${RESTIC_FLEET_CONFIG_DIR:-/srv/app/restic}/rclone.conf"`; files using
> top-level `local` or `restic-fleet::*` helpers (such as `docs/examples/recipes/.env.restic.keyring`) must run
> through `restic-fleet`.

## 2. Shared `MQTT` Environment (`.env.mqtt.<env>` / `REPO_MQTT_ENV_FILE`)

Place shared broker credentials and the retained-topic uplink check definition in one `0600` file (such as
`<config-dir>/.env.mqtt.default`) referenced via `REPO_MQTT_ENV_FILE` from each `.env.restic.<env>`. The `<env>` suffix
is not significant, is ignored by `restic-fleet`, and is kept only for consistency with `.env.restic.<env>`
(`REPO_MQTT_ENV_FILE` accepts any path, including plain `.env.mqtt`).
`src/lib/extensions/mqtt.sh` loads `REPO_MQTT_ENV_FILE` at most once per run whenever `REPO_MQTT_ENABLED="true"`,
`REPO_NOTIFY_BACKENDS` includes `mqtt`, or `REPO_PREFLIGHT_MQTT="true"`:

| Variable                 | Default                                 | Description                                                                                       |
| :----------------------- | :-------------------------------------- | :------------------------------------------------------------------------------------------------ |
| `MQTT_HOST`              | empty (`mosquitto` default)             | Broker hostname or IP address (`-h`)                                                              |
| `MQTT_PORT`              | empty (`mosquitto` default)             | Broker TCP port (`-p`)                                                                            |
| `MQTT_USERNAME`          | empty                                   | Broker username (`-u`)                                                                            |
| `MQTT_PASSWORD`          | empty                                   | Broker password passed via a temporary `0600` client config file (never `-P` on `argv`; no CR/LF) |
| `MQTT_CAFILE`            | empty                                   | TLS CA certificate bundle path (`--cafile`)                                                       |
| `MQTT_CLIENT_ID`         | empty                                   | Optional `MQTT` client identifier (`-i`)                                                          |
| `MQTT_INSECURE`          | `false`                                 | Set `true` to append `--insecure` and skip TLS hostname verification                              |
| `MQTT_ORIGIN_NAME`       | `launchd`, `systemd`, or `restic-fleet` | Override `origin.name` in `Home Assistant` discovery payloads                                     |
| `MQTT_PREFLIGHT_TOPIC`   | empty                                   | Retained `MQTT` topic queried via `mosquitto_sub -N -t <topic> -C 1 -W <timeout>`                 |
| `MQTT_PREFLIGHT_CMD`     | empty                                   | Shell command checking payload on `stdin` via `bash -c` (defining topic/cmd alone never gates)    |
| `MQTT_PREFLIGHT_TIMEOUT` | `5`                                     | Positive integer timeout in seconds passed to `mosquitto_sub -W`                                  |

**Password isolation & TLS consistency checks**: Sourcing `.env.restic.<env>` or `REPO_MQTT_ENV_FILE` un-exports
`MQTT_PASSWORD` (`export -n`) so broker passwords remain in-process only. When `MQTT_PASSWORD` is non-empty,
`src/lib/extensions/mqtt.sh` creates a per-invocation `0700` directory under `$XDG_RUNTIME_DIR`, then
`$RUNTIME_DIRECTORY` (first `:`-delimited entry, when writable, user-owned, and non-world-writable),
and finally `$TMPDIR` (`/tmp`), writes `-P <password>` to a `0600` `mosquitto_pub` or `mosquitto_sub` config file, runs
the client with `XDG_CONFIG_HOME` set to that directory for that call only, and removes the directory immediately
afterward (with `EXIT`/`INT`/`TERM` trap protection) so passwords never appear in `ps` or `/proc/*/cmdline`. When
`MQTT_PASSWORD` is non-empty, any user `~/.config/mosquitto_{pub,sub}` file is bypassed for those calls.

`restic-fleet::mqtt::resolve-args` keeps TLS settings configurable with simple defaults and emits non-fatal warnings
when `MQTT_PORT="8883"` is set without `MQTT_CAFILE`, when `MQTT_PASSWORD` is set without TLS (`MQTT_CAFILE` or
`MQTT_PORT="8883"`), or when `MQTT_INSECURE="true"` is combined with `MQTT_CAFILE`.

## 3. Backup Set Configuration (`.conf.backup.<conf>`) & Built-In Helpers

`restic-fleet backup` sources `.conf.backup.<conf>` in-process without `set -a`. Every `BACKUP_ARGS_*` variable is
validated with `restic-fleet::common::require-array` and must be a `Bash` indexed array (non-empty strings fail
immediately with an array-syntax example):

| Variable                | Default                          | Description                                                                                                 |
| :---------------------- | :------------------------------- | :---------------------------------------------------------------------------------------------------------- |
| `BACKUP_ARGS_BACKUP`    | required `Bash` indexed array    | Options and target paths passed verbatim to `restic backup --json` without word splitting                   |
| `BACKUP_ARGS_COMPARE`   | `(--host <host> --tag <conf>)`   | `Bash` indexed array passed to `restic --no-lock snapshots --json` for the guarded `< 2` snapshot diff      |
| `BACKUP_ARGS_FORGET`    | empty `()`                       | `Bash` indexed array of retention flags passed to `restic forget` (`--prune` tokens are stripped)           |
| `BACKUP_ARGS_STATS`     | `"${BACKUP_ARGS_COMPARE[@]}"`    | `Bash` indexed array passed to `restic --no-lock stats latest --json`                                       |
| `BACKUP_PRUNE_MODE`     | `none`                           | Post-backup retention step: `none`, `forget`, or `forget-prune` (overridable via CLI `--prune-mode`)        |
| `BACKUP_EXTRA_TAGS`     | empty                            | Comma-separated extra tags appended to `BACKUP_ARGS_BACKUP` only by `build-standard-args`                   |
| `BACKUP_TAG_OS_NAME`    | auto-detected (`detect-os-tags`) | OS name tag (`macos`, `dsm`, or lowercased `/etc/os-release` `ID`)                                          |
| `BACKUP_TAG_OS_VERSION` | auto-detected (`detect-os-tags`) | OS version tag formatted as `<os_name>:<version>`                                                           |
| `BACKUP_TEMP_FILES`     | empty `()`                       | `Bash` indexed array of temporary paths removed on exit (prefer `restic-fleet::config::register-temp-file`) |

### Built-In Backup Helpers

`restic-fleet::backup::*` functions are built directly into `src/bin/restic-fleet`, so `.conf.backup.<conf>` files call
them without any `source` line. When linting `.conf.backup.*` standalone with `shellcheck`, add
`# shellcheck shell=bash disable=SC2034,SC2168` at the top of the file when using top-level `local` variables (no
`# shellcheck source=` directive is needed; configs are sourced inside a function scope, so top-level `local` variables
stay private and are freed automatically).

1. **`restic-fleet::backup::detect-os-tags`**:
   Detects the host OS without sourcing host files and exports `BACKUP_TAG_OS_NAME` and `BACKUP_TAG_OS_VERSION`.
2. **`restic-fleet::backup::preview [options] <folder> [exclude-file|-] [extra-files...]`**:
   Supports `--follow-root` (`find -H` for symlinked roots such as `macOS` `/etc/synthetic.conf` `/srv`), `--sudo`,
   `--home <dir>` (also `--home=<dir>`; overrides `$HOME` and unset `XDG_*_HOME` defaults when expanding exclude-file
   entries without mutating caller `HOME` or overriding explicitly exported `XDG_*_HOME` variables), and
   `--style auto|ansi|journald|plain`. Prints a sorted top-level `[+]` / `[-]` preview of `<folder>` against
   `<exclude-file>` (pass `-` when no exclude file is used), expanding `$HOME`, `$XDG_CONFIG_HOME`, `$XDG_DATA_HOME`,
   `$XDG_STATE_HOME`, and `$XDG_CACHE_HOME` in pure `Bash`, unescaping `[#]` and `\#` patterns (such as Synology DSM
   `[#]recycle`), and failing fast on unsupported `$` variable syntax. Style `auto` selects dim `ANSI` on a TTY
   (unless `NO_COLOR` is non-empty), `<7>` when `stdout` matches `JOURNAL_STREAM`, or `plain` otherwise.
3. **`restic-fleet::backup::build-standard-args [options] [--] [targets...]`**:
   Unsets and populates `BACKUP_ARGS_BACKUP` (`--exclude-caches --cleanup-cache ...`), `BACKUP_ARGS_COMPARE`,
   `BACKUP_ARGS_FORGET`, and `BACKUP_ARGS_STATS` as `Bash` indexed arrays in the current shell. Options:
   `--conf-name`, `--host`, `--tag-prefix`, repeatable `--exclude-file` (preserves order, skips empty values, and shares
   `--exclude-flag`), `--exclude-flag` (default `--iexclude-file`),
   `--group-by` (default `host`), `--keep-tag` (default `keep`; pass `""` to omit), `--keep-last` (`10`),
   `--keep-daily` (`7`), `--keep-weekly` (`4`), `--keep-monthly` (`12`), and `--keep-yearly` (`5`). Append extra
   `restic backup` flags afterward with `BACKUP_ARGS_BACKUP+=(--one-file-system)`.
   - **Default tags and `--group-by host`**: `BACKUP_ARGS_BACKUP` writes
     `--tag <prefix>,<os_name>,<os_version>[,<extra_tags>]`, whereas `BACKUP_ARGS_COMPARE`, `BACKUP_ARGS_FORGET`, and
     `BACKUP_ARGS_STATS` query `--host <host> --tag <prefix>,<os_name>` with `--group-by host`. Because the `--host`
     and `--tag` filter already isolates the backup set, `--group-by host` keeps OS version upgrades,
     `BACKUP_EXTRA_TAGS` edits, and ephemeral temporary dump directories in one continuous retention stream while
     protecting snapshots tagged `keep`.
   - **Overriding or omitting OS tags**: `build-standard-args` calls `detect-os-tags` automatically whenever either
     `BACKUP_TAG_OS_NAME` or `BACKUP_TAG_OS_VERSION` is empty. Set both variables to non-empty strings before calling
     `build-standard-args` to override them, or skip the helpers and assign the four `BACKUP_ARGS_*`
     arrays directly (if you omit `--tag` completely, set `BACKUP_ARGS_COMPARE=(--host "<host>")` explicitly so
     comparisons do not fall back to `--tag <conf>`).
4. **`restic-fleet::backup::replace-tag <backup|compare|forget|stats> <tag>...`**:
   Joins one or more non-empty tag arguments with commas and replaces the single `--tag` value in
   `BACKUP_ARGS_BACKUP`, `BACKUP_ARGS_COMPARE`, `BACKUP_ARGS_FORGET`, or `BACKUP_ARGS_STATS` after
   `build-standard-args` without modifying `build-standard-args` defaults. Stops scanning at `--`, preserves
   `--tag <val>` versus `--tag=<val>` form, accepts either separate args/array expansions (`"${_tags[@]}"`) or a
   comma-separated string, allows spaces and commas, and fails closed without modifying the target array if the target
   is not a mutable indexed array, any tag value is empty, a `--tag` value is missing, or `--tag` does not appear
   exactly once (useful for version-scoped `compare`/`stats` or appliance/DB `forget`).
5. **`restic-fleet::backup::create-stage-dir <name>`**:
   Creates and validates a private `0700` staging directory `<base>/restic-fleet-stage/<name>` under the first
   existing, writable, non-world-writable directory in `XDG_RUNTIME_DIR`, `/run`, or `XDG_CACHE_HOME` (default
   `$HOME/.cache`), rejects invalid names, symlinks, non-directories, and paths not owned by the current user, registers
   the `<name>` leaf directory with `restic-fleet::config::register-temp-file` when the `restic-fleet` config API is
   loaded, and sets `BACKUP_STAGE_DIR`. Call `restic-fleet::config::register-temp-file` directly for any custom
   temporary paths.

Example `.conf.backup.srv` using built-in `restic-fleet::backup::*` helpers:

```bash
# shellcheck shell=bash disable=SC2034,SC2168
# Automatic retention defaults to "none"; set "forget" or "forget-prune" to opt in.
BACKUP_PRUNE_MODE="none"
_exclude_file="${RESTIC_FLEET_CONFIG_DIR}/lst.exclude.srv"

restic-fleet::backup::detect-os-tags
restic-fleet::backup::preview /srv "${_exclude_file}"
restic-fleet::backup::build-standard-args \
    --conf-name srv \
    --exclude-file "${_exclude_file}" \
    /srv
BACKUP_ARGS_BACKUP+=(--one-file-system)

unset _exclude_file || return 1
```

Example hand-written `.conf.backup.home` without helper calls (preserving paths containing spaces):

```bash
# Automatic retention defaults to "none"; set "forget" or "forget-prune" to opt in.
BACKUP_PRUNE_MODE="none"
BACKUP_ARGS_BACKUP=(
    --exclude-caches
    --host myhost
    --tag home
    --iexclude-file "${RESTIC_FLEET_CONFIG_DIR}/My Excludes.txt"
    "$HOME/My Documents"
)
BACKUP_ARGS_COMPARE=(--host myhost --tag home)
BACKUP_ARGS_FORGET=(--keep-last 10 --keep-daily 7 --group-by host --host myhost --tag home)
BACKUP_ARGS_STATS=("${BACKUP_ARGS_COMPARE[@]}")
```

## 4. Schedule Manifest Variables (`.conf.restic-fleet`)

`.conf.restic-fleet` configures `restic-fleet units` (`src/lib/commands/units/manage.sh`) using `14` cross-platform
`SCHED_*` directives, `19` `SYSTEMD_*` directives, and `8` `LAUNCHD_*` directives (`41` total), followed by
`restic-fleet::job::*` declarations.
See [docs/schedulers.md](schedulers.md) for the full `restic-fleet::job::*` DSL, cache isolation rules, hardening
presets, and scheduler lifecycle commands:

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

## 5. Read-Only Runtime Context & Unit-Injected Environment (`RESTIC_FLEET_*`)

Users never assign `RESTIC_FLEET_*` inside `.env.restic.<env>`, `.env.mqtt.<env>`, or `.conf.backup.<conf>`
(except dynamic interactive-shell wrappers such as `${RESTIC_FLEET_ENV_NAME:-}` fallback checks when sourcing an env
file outside an agent). Ten variables are populated at agent startup as read-only context for sourced configs, and
five are injected by rendered scheduler units (alongside upstream `RESTIC_CACHE_DIR`, `XDG_CACHE_HOME`, and `PATH`):

| Variable                           | Populated / Injected By                                  | Default / Value                         | Description                                                                                      |
| :--------------------------------- | :------------------------------------------------------- | :-------------------------------------- | :----------------------------------------------------------------------------------------------- |
| `RESTIC_FLEET_LIB_DIR`             | Agent startup (exported)                                 | `<prefix>/lib/restic-fleet`             | Library root (`extensions/` and `commands/`); empty when absent                                  |
| `RESTIC_FLEET_PLATFORM`            | Agent `bootstrap-platform`                               | `linux`, `synology`, `darwin`           | Detected host OS token (`unknown` on unrecognized `uname -s`)                                    |
| `RESTIC_FLEET_CONFIG_DIR`          | Agent `_config::parse_args`                              | `dirname` of active env file            | Active configuration directory (use for sibling paths such as `lst.exclude.*` or `rclone.conf`)  |
| `RESTIC_FLEET_ENV_NAME`            | Agent `_config::parse_args` (or `copy` source subshell)  | Derived `<env>` short name              | Active target repository name (or source `<from_env>` inside `copy`'s source subshell)           |
| `RESTIC_FLEET_ENV_FILE`            | Agent `_config::parse_args` (or `copy` source subshell)  | Resolved `.env.restic.<env>`            | Active target repository env file path (or `--from-env-file` inside `copy`'s source subshell)    |
| `RESTIC_FLEET_CONF_NAME`           | Agent `_config::parse_args` (`backup`, linked `stats`)   | Derived `<conf>` short name             | Active backup set name (empty in repo-only `check`, `prune`, `copy`, and unlinked `stats` runs)  |
| `RESTIC_FLEET_CONF_FILE`           | Agent `_config::parse_args` (`backup`, unit `stats`)     | Resolved `.conf.backup.<conf>`          | Active backup set config file path                                                               |
| `RESTIC_FLEET_INSTANCE`            | Agent `_config::parse_args`                              | `<conf>-<env>` or `<env>`               | Combined instance identifier in `backup`/linked `stats` mode, or `<env>` in repo-only modes      |
| `RESTIC_FLEET_FROM_ENV_NAME`       | Agent `_config::parse_args` (`copy` only)                | Derived `<from_env>` short name         | Source repository short name in `restic-fleet copy`                                              |
| `RESTIC_FLEET_FROM_ENV_FILE`       | Agent `_config::parse_args` (`copy` only)                | Resolved `--from-env-file` path         | Source repository env file path in `restic-fleet copy`                                           |
| `RESTIC_FLEET_LOG_DIR`             | Unit env (`LAUNCHD_LOG_DIR` or `SCHED_ENVIRONMENT`)      | empty (disabled)                        | Directory of top-level `*.log` files rotated with `gzip` `copytruncate` before each agent run    |
| `RESTIC_FLEET_LOG_MAX_BYTES`       | Unit env (`LAUNCHD_LOG_MAX_BYTES` / `SCHED_ENVIRONMENT`) | `10485760` (`10 MiB`)                   | Byte threshold above which `*.log` files in `RESTIC_FLEET_LOG_DIR` are rotated                   |
| `RESTIC_FLEET_LOG_MAX_GENERATIONS` | Unit env (`LAUNCHD_LOG_MAX_GENERATIONS` / env)           | `5`                                     | Number of `.1.gz`..`.N.gz` archives retained per log (`0` truncates without keeping `.gz` files) |
| `RESTIC_FLEET_BIN_PATH`            | Unit env (`SCHED_ENVIRONMENT`)                           | empty                                   | Extra `:`-separated directories prepended ahead of platform `PATH` defaults at startup           |
| `RESTIC_FLEET_COPY_FROM_ENV_FILE`  | Unit env (`systemd` `restic-copy@<id>.service.d`)        | `<SCHED_CONFIG_DIR>/.env.restic.<from>` | Per-instance `--from-env-file` injected into `systemd` `restic-copy@.service` drop-ins           |

### Preloaded Helpers & Platform `PATH` Bootstrap

Because the folded `common`, `backup`, and `config` APIs in `src/bin/restic-fleet` load before configuration files run,
these helpers are available inside `.env.restic.<env>` and `.conf.backup.<conf>` without an extra `source` line:

- `restic-fleet::common::require-cmd <cmd>...`: verifies one or more required executables exist in `PATH` (returning
  `1` with an actionable error if any command is missing or no arguments are passed).
- `restic-fleet::config::derive-env-name <path>`: derives `<env>` by stripping `.env.restic.`, `.env.`, or trailing
  `.env` while preserving dotted names (such as `.env.restic.s3.prod` -> `s3.prod`).
- `restic-fleet::config::register-temp-file <path>...`: registers temporary files or directories (such as database
  dumps or router archives) for automatic `rm -rf` cleanup on exit, error, `SIGINT`, or `SIGTERM` (refusing `/`, `.`,
  and `..`).
- `restic-fleet::common::info`, `restic-fleet::common::warn`, and `restic-fleet::common::err`: write status lines to
  `stdout` and `Warning:` / `ERROR:` lines to `stderr`.
- `restic-fleet::common::detect-platform`, `restic-fleet::common::assert-not-binary <path>`, and
  `restic-fleet::common::resolve-path <path>`.
- `restic-fleet::common::notify <info|warn|err> <title> [message]`: dispatches notifications once
  `src/lib/extensions/notify.sh` is loaded. Agents load `notify.sh` after `_config::init` completes, so to send a custom
  notification during `.conf.backup.<conf>` evaluation, explicitly run
  `source "${RESTIC_FLEET_LIB_DIR}/extensions/notify.sh"`
  inside `.conf.backup.<conf>` first (never inside `.env.*`, whose non-local variables are exported after sourcing).

`restic-fleet::common::bootstrap-platform` normalizes `PATH` at startup before loading any config file:

- **`macOS` (`Darwin`)**: prepends `RESTIC_FLEET_BIN_PATH` (if set) and
  `/opt/homebrew/opt/coreutils/libexec/gnubin:/opt/homebrew/bin:/usr/local/bin`, then re-execs under
  `/opt/homebrew/bin/bash` (or `/usr/local/bin/bash`) whenever the running `Bash` major version is `< 4`.
- **`Synology DSM`** (`/etc/VERSION` present, covering `DSM 7` and `DSM 6`): places `RESTIC_FLEET_BIN_PATH` (if set)
  and native DSM paths (`/usr/sbin:/usr/bin:/sbin:/bin:/usr/syno/sbin:/usr/syno/bin:/usr/local/sbin:/usr/local/bin`)
  ahead of `/opt/bin:/opt/sbin` so `Entware` applets never shadow native DSM binaries while remaining fallbacks.
- **Standard `Linux`**: prepends `RESTIC_FLEET_BIN_PATH` ahead of the inherited `PATH` when set.

## Locking, Exit Codes, Retention & Log Rotation

- **Safe local lock resolution and open mode**: When `REPO_LOCK_FILE` is unset, the lock API in `src/bin/restic-fleet`
  resolves `restic-fleet-<env>.lock` in the first safe directory across: writable user-owned non-world-writable
  `$XDG_RUNTIME_DIR`, writable user-owned non-world-writable `$RUNTIME_DIRECTORY` (first `:`-delimited entry), the
  first writable non-world-writable system runtime directory in `/run/lock`, `/run`, `/var/run` (skipping `1777` sticky
  directories), and `${XDG_CACHE_HOME:-$HOME/.cache}/restic-fleet` (created `0700` when creatable). If none are usable,
  it fails with an error instead of falling back to `/tmp`. Locks open in append mode (`>>`) without truncating existing
  files and refuse symlinks, non-regular files, and files owned by another user both before and after opening.
- **External lock contention (`exit 11`)**: Every locking command passes `--retry-lock "${REPO_RETRY_LOCK:-30m}"` and
  never runs `restic unlock` on `exit 11`. When `restic` itself exits `11`, `backup` and `copy` report `Failure` with an
  `err` notification, whereas `check` and `prune` report `Skipped` with a `warn` notification (leaving
  `HASS_REPO_STATE_TOPIC` untouched). If a follow-up step (`REPO_POST_VERIFY_CMD` or `--with-stats`) fails with exit
  `11` after `prune` or `copy` succeeded, it reports `Failure` and `err` with that follow-up failure reason.
- **Graceful `SIGTERM` stops (`exit 143`)**: Stopping a running unit via `SIGTERM` (`systemctl stop`) runs bounded
  `restic unlock` if a mutating `restic` step was armed, cleans `BACKUP_TEMP_FILES`, releases the local `flock`,
  reverts an active `Running` `MQTT` state to `Idle`, sends a `warn` notification instead of `err`, and exits `143`.
- **Partial backup reads (`exit 3`)**: When `restic backup` exits `3` (snapshot saved, some source files unreadable),
  `restic-fleet backup` disarms unlock, logs a warning, completes snapshot diff, `forget`/`prune` retention,
  `REPO_POST_VERIFY_CMD`, snapshot stats, and optional `--with-stats`, publishes `Backup State` `Partial`, sends a
  `warn` notification, and exits `3`. An exit code `3` from any follow-up step reports `Failure` and `err`.
- **Retention modes (`BACKUP_PRUNE_MODE`)**: `none` (default when unset) skips retention so pruning stays opt-in,
  `forget` marks expired snapshots fast without pruning (pair with a weekly `restic-fleet prune` job on one host when
  sharing a repository across machines), and `forget-prune` runs `restic forget --prune` inline (suited for single-host
  repositories).

| Exit Code      | Meaning & Lifecycle Behavior                                                                                            |
| :------------- | :---------------------------------------------------------------------------------------------------------------------- |
| `0`            | Primary operation and all enabled follow-up steps succeeded (`Idle`)                                                    |
| `1`            | CLI, config, permission, prerequisite, or JSON validation failure (`check` also exits `1` when `num_errors > 0`)        |
| `3`            | `backup` saved a partial snapshot (`Partial` + `warn`); `3` from follow-up steps or other commands is `Failure`         |
| `11`           | External repository lock contention (`Failure` + `err` on `backup`/`copy`; `Skipped` + `warn` on `check`/`prune`)       |
| `143`          | Graceful `SIGTERM` stop (`Idle` when `Running` was published + `warn`)                                                  |
| Other non-zero | Exact exit code propagated from `restic`, a pre-flight or post-verify hook, `MQTT` publish, or `stats` refresh          |

### Logging & Verbosity

- **`-v` / `--verbose` (`RESTIC_FLEET_VERBOSE=1`)**: Prints timestamped `[scope]` progress lines from `restic-fleet` to
  `stderr`. It is not forwarded to `restic`.
- **`-q` / `--quiet` (`RESTIC_FLEET_QUIET=1`)**: Suppresses informational messages, warnings, and non-error `stdout`
  while keeping errors and structured `JSON` output.
- **`RESTIC_PROGRESS_FPS`**: When set to a positive number in `.env.restic.<env>`, live `restic-fleet backup` runs
  stream formatted `Progress: ...` lines to `stderr` (suppressed under `-q`).
- **Passing verbosity to `restic`**: Pass the CLI-only flag `--restic-verbose <1|2>` (or `--restic-verbose=<1|2>`; no
  short flag or env/config variable) to `backup`, `check`, `prune`, or `copy` (rejected on `stats`, `exec`, `doctor`,
  and `units`).
  - Live `backup` forwards `--verbose=<1|2>` only to `restic backup --json` (not `snapshots`, `diff`, `forget`, or
    `stats latest`) and streams formatted `verbose_status` lines to `stderr` even when `RESTIC_PROGRESS_FPS` is unset
    (suppressed under `-q`; `JSON` and `MQTT` payloads stay unchanged). `--dry-run` forwards `--verbose=<1|2>` to
    `backup --dry-run` and opted-in `forget --dry-run` / `forget --prune --dry-run`.
  - `check` forwards `--verbose=<1|2>` to `restic check --json` and streams non-`summary` lines to `stderr` only when
    set and not `-q` (`restic 0.19.1` `check --json` emits no extra lines on healthy repos; `JSON` and `MQTT` stay
    unchanged). `prune` and `copy` forward `--verbose=<1|2>` directly (output suppressed under `-q`).
  - Persistent config alternative: upstream `restic backup` accepts `-v`, `-vv`, or `--verbose=2` in
    `BACKUP_ARGS_BACKUP` (for example `BACKUP_ARGS_BACKUP+=(-vv)` after `restic-fleet::backup::build-standard-args`),
    or run `restic` directly through `restic-fleet exec <env> -- restic backup --dry-run --no-lock -vv ...`. Without
    `--restic-verbose`, live `restic-fleet backup` drops `verbose_status` records, and per-file listings appear only
    during `--dry-run`. Remove `-vv` after debugging if you want concise `--dry-run` output.

## Pre-Flight & Post-Upload Hooks

All lifecycle extensions stay opt-in and disabled by default even when installed on disk. Extensions register callbacks
in core's 8-slot FIFO deduplicated hook registry (`phase::prereq`, `phase::setup`, `gate::host`, `gate::online`,
`gate::custom`, `phase::verify`, `on::event`, `on::alert`); `REPO_EXTENSIONS` overrides auto-selection order while gate
slots always run in fixed `gate::host` -> `gate::online` -> `gate::custom` order (`--dry-run` skips every slot except
`phase::prereq`).

To isolate a single run without editing config files, pass repeatable CLI-only `--disable-extension <name>` (or
`--disable-extension=<name>`) on `backup`, `check`, `prune`, `copy`, or `stats` (no config or environment variable
exists for disabling extensions). Pass an extension name (matching `^[a-z0-9][a-z0-9_-]*$`, including `scheduler` on
linked `stats` runs) or `all` for core-only execution. Disabled extensions are skipped before checking whether
`<ext>.sh` exists on disk, forwarded via CLI flags to `--with-stats`, and warned on `stderr` for both live and
`--dry-run` runs unless `-q` is set; valid names not enabled for a run succeed with a verbose note under `-v`.

Extension ownership is cleanly partitioned:

- `src/lib/extensions/nm-online.sh` owns `REPO_PREFLIGHT_NM_ONLINE` and `REPO_PREFLIGHT_NM_ONLINE_ARGS`
  (`phase::prereq`, `gate::host`, and `restic-fleet::nm-online::{help,inspect}`).
- `src/lib/extensions/mqtt.sh` owns `REPO_MQTT_ENABLED`, `REPO_PREFLIGHT_MQTT`, `MQTT_PREFLIGHT_*`, and
  `REPO_NOTIFY_MQTT_*` (`phase::{prereq,setup}`, `gate::online`, `on::{event,alert}`, and
  `restic-fleet::mqtt::{help,inspect}`).
- `src/lib/extensions/hooks.sh` owns strictly custom shell commands: `REPO_PREFLIGHT_CMD` (`gate::custom`),
  `REPO_POST_VERIFY_CMD` (`phase::verify`), and `restic-fleet::hooks::{help,inspect}`.
- `src/lib/extensions/notify.sh` owns `notify-send`, `synology`, and `exec` alerts (`on::alert` and
  `restic-fleet::notify::{help,inspect}`), ignoring `mqtt` silently because `mqtt.sh` handles broker alerts directly.
- Run `restic-fleet help` to list installed extensions and `restic-fleet help <extension>` to print each extension's
  concise variable reference and example snippet directly from its `::help` callback.

All shell hook commands run in a secret-scoped subshell that keeps target `RESTIC_*` and backend credentials exported
(so mount checks and `rclone` post-upload checks can inspect the target repository) while unsetting `MQTT_PASSWORD`,
`RESTIC_FROM_PASSWORD`, `RESTIC_FROM_PASSWORD_FILE`, `RESTIC_FROM_PASSWORD_COMMAND`, and `RESTIC_FROM_KEY_HINT`:

1. **Pre-flight sequence** (before local `flock` acquisition and before emitting `Running`):
   `gate::host` (`REPO_PREFLIGHT_NM_ONLINE`) -> `gate::online` (`REPO_PREFLIGHT_MQTT`) -> `gate::custom`
   (`REPO_PREFLIGHT_CMD`). On failure, repository agents emit `state=Skipped` (`phase=preflight`) to their
   `check_state`, `stats_state`, or `prune_state` topic when an `on::event` listener such as `mqtt.sh` is active,
   dispatch `on::alert`, and exit with the failing gate's code.
2. **Fail-closed `MQTT` uplink gate**: `MQTT_PREFLIGHT_TOPIC`, `MQTT_PREFLIGHT_CMD`, and `MQTT_PREFLIGHT_TIMEOUT` in
   `REPO_MQTT_ENV_FILE` define the check once without gating anything on their own. Setting
   `REPO_PREFLIGHT_MQTT="true"` in a cloud repository's `.env.restic.<env>` activates `mqtt.sh` on `gate::online` for
   all agents using that file and fails closed with a clear error if either `MQTT_PREFLIGHT_TOPIC` or
   `MQTT_PREFLIGHT_CMD` is missing. `mosquitto_sub` captures one non-empty retained message within the timeout and feeds
   the free-form payload body (plain text, multi-line `key=value`, or `JSON`) on `stdin` to `MQTT_PREFLIGHT_CMD` in a
   secret-scoped `bash -c` subshell (`MQTT_PASSWORD` and `RESTIC_FROM_*` unset), discarding `stdout`, treating exit `0`
   as pass, and aborting on non-zero with that exact exit code. `jq` is only required when `MQTT_PREFLIGHT_CMD` itself
   invokes `jq` (for example `jq -e '.wire_connected == true'` for `JSON` payloads or `grep -Fx 'online'` for plain
   text).
3. **Post-upload verification**: `REPO_POST_VERIFY_CMD` runs via `bash -c` on `phase::verify` after `forget`/`prune` in
   `restic-fleet backup` (and after `restic prune` or `restic copy`) strictly before emitting `Idle` or `Partial`.

## Composable Notification Backends

Each backend listed in `REPO_NOTIFY_BACKENDS` runs in isolation so a missing tool or transport error logs a warning on
`stderr` without aborting or masking the job exit code:

| Backend       | Severities Handled            | Behavior                                                                                                          |
| :------------ | :---------------------------- | :---------------------------------------------------------------------------------------------------------------- |
| `none`        | None                          | No-op (default)                                                                                                   |
| `notify-send` | `info`, `warn`, `err`         | Maps `err` to `critical` (`normal` otherwise); passes `-a "$REPO_NOTIFY_SEND_APP" -p [-r "$REPO_NOTIFY_SEND_ID"]` |
| `synology`    | `info`, `warn`, `err`         | Logs via `/usr/syno/bin/synologset1` (or `PATH`), plus `/usr/syno/bin/synonotify` (or `PATH`) on `err`            |
| `mqtt`        | `REPO_NOTIFY_MQTT_SEVERITIES` | Publishes `{"title":"...","message":"..."}` to `REPO_NOTIFY_MQTT_TOPIC` when `REPO_MQTT_ENABLED="true"`           |
| `exec`        | `info`, `warn`, `err`         | Invokes `<REPO_NOTIFY_CMD words...> <severity> <title> <message>` with `MQTT_PASSWORD`/`RESTIC_FROM_*` unset      |

## Opt-In `Home Assistant` `MQTT` Autodiscovery & Next-Run Discovery

When `REPO_MQTT_ENABLED="true"` is set in `.env.restic.<env>`, `restic-fleet::mqtt::build-backup-discovery` and
`restic-fleet::mqtt::build-repo-discovery` in `src/lib/extensions/mqtt.sh` publish retained `Home Assistant` discovery
preserving downstream `Home Assistant` and `Telegraf` topic contracts:

| Device     | `device.name` Format                 | Retained Topics                                                                                  |
| :--------- | :----------------------------------- | :----------------------------------------------------------------------------------------------- |
| Backup     | `Restic Backup: <conf>/<env>@<host>` | `homeassistant/device/restic-backup-<id>/{config,state,stats,next_start}`                        |
| Repository | `Restic Repository: <env>`           | `homeassistant/device/restic-repo-<id>/{config,stats,state,check_state,stats_state,prune_state}` |

See [JSON Output Schemas](json-schemas.md) for exact payload schemas, field types, `on::event` envelopes, alert
payloads, and CLI `--output json` contracts.

- **Host separation & shared repository linking**: Device IDs normalize `_` to `-`
  (`restic-backup-<host>-<conf>-<env>`, `restic-repo-<env>`) and component IDs normalize `-` to `_`. Including `<host>`
  in every backup device ID lets multiple machines reuse identical `.conf.backup.srv` and `.env.restic.primary` names
  without topic collisions, while linking every host's backup device via `via_device` to the shared
  `Restic Repository: <env>` device.
- **Automatic `next_start` timer discovery**: When `restic-fleet stats` runs linked to a backup configuration
  (`--instance` or `--backup-conf-name`), `src/lib/extensions/scheduler.sh` (when installed) queries both the system
  `systemd` manager and `systemctl --user` for active timers matching `restic-backup-*@<conf>-<env>.timer` (using JSON
  output on `Linux` with text fallback, and text `list-timers` on `Synology DSM 7`), publishing the earliest upcoming
  UTC ISO-8601 timestamp to `.../next_start`. If `scheduler.sh` is not installed, `stats` skips `next_start` cleanly
  (warning on `Linux` when an `on::event` listener is active, silent otherwise). When no matching timer exists,
  when `systemctl` is absent (such as on `Synology DSM 6`), or on `macOS` (`launchd` exposes no next-run CLI),
  `restic-fleet stats` publishes literal `null` without error. Repository-only `stats` runs (such as from
  `prune --with-stats` or `copy --with-stats`) skip timer lookup.
- **Lifecycle states & constant-memory / buffered JSON**:
  - `Backup State` (`.../state`) declares `["Running", "Idle", "Failure", "Partial"]`; `restic-fleet backup`
    stream-filters `restic backup --json` line-by-line with `jq` in constant memory and merges the final `summary` with
    `restic --no-lock stats latest --json` before publishing `.../stats`.
  - `Check State` (`.../check_state`), `Stats State` (`.../stats_state`), and `Prune State` (`.../prune_state`) each
    declare `["Running", "Idle", "Failure", "Skipped"]`.
  - `restic-fleet stats` buffers `restic --no-lock stats --mode raw-data --json` in memory before publishing `.../stats`
    so slow cloud scans never drop broker connections, and prints a human-readable summary to `stdout` by default (or
    the validated compact JSON object with `--output=json`).
  - `restic-fleet check` streams `restic check --json` line-by-line via `_check::run_stream`, retaining only the last
    `summary` line and forwarding non-`summary` lines to `stderr` only under `--restic-verbose` (when `-q` is off),
    enriches the `summary` object with `last_checked` (UTC ISO-8601), publishes `.../state` only when a valid
    `summary` is present and the exit code is not `11`, and prints a human-readable summary to `stdout` by default
    (or compact JSON with `--output=json`).

## Execution Modes & `sudo` Pitfalls

Every `.conf.backup.*` and `.env.restic.*` file under `docs/examples/` declares its `# Execution mode:` at the top so
you can pick the right user, scheduler dialect, and privilege model before enabling a timer:

| Example File(s)                                                                                    | Execution Mode                                       | Uses `sudo` |
| :------------------------------------------------------------------------------------------------- | :--------------------------------------------------- | :---------- |
| `fedora-desktop/{.conf.backup.home,.env.restic.primary}`                                           | Unattended (`systemd-user`, regular user)            | No default  |
| `fedora-server/{.conf.backup.srv,.env.restic.{primary,cloud}-infra}`                               | Unattended (`systemd-system`, `root` service)        | No          |
| `synology-dsm/{.conf.backup.srv,.env.restic.{primary,cloud}-infra}`                                | Unattended (`systemd-219` / Task Scheduler, `root`)  | No          |
| `macos/{.conf.backup.home,.env.restic.{primary,cloud}-infra}`                                      | Unattended (`launchd-daemon` or `launchd-agent`)     | No          |
| `recipes/.conf.backup.openwrt`                                                                     | Unattended (any scheduler, passwordless `SSH` key)   | No          |
| `recipes/{.env.restic.keyring,.conf.backup.openwrt-luci}`                                          | Unattended (`systemd-user`, unlocked keyring) or TTY | No          |
| `recipes/.conf.backup.postgres-podman{,-auto,-stream}`                                             | Unattended as container owner (`podman` / `docker`)  | No          |
| `recipes/.conf.backup.postgres{,-per-db}`                                                          | Manual interactive or `root` service (`sudo -u`)     | Yes         |
| `recipes/.conf.backup.postgres-stream`                                                             | Manual interactive or `root` service (no TTY child)  | Yes         |
| `recipes/.conf.backup.system`                                                                      | Manual interactive regular user (or `root` unit)     | Yes         |

Keep these `sudo` and privilege boundaries in mind:

- **`NoNewPrivileges=yes` breaks `sudo` and `setcap`**: Blocks privilege gain across `execve(2)`. Omit it whenever
  `REPO_RESTIC_CMD`, a hook, or a recipe invokes `sudo` (or when `restic` relies on `setcap` file capabilities).
- **No-TTY failure and `NOPASSWD`**: Unattended non-`root` runs hang or fail at a password prompt without a scoped
  `NOPASSWD` sudoers rule. Under `restic --stdin-from-command` (`.conf.backup.postgres-stream`), `sudo` has no TTY and
  fails immediately.
- **`sudo` `env_reset` vs. blanket `sudo -E`**: Use `sudo --preserve-env=<allowlist>` in `REPO_RESTIC_CMD` (no spaces
  or quotes) so `RESTIC_REPOSITORY`, `RESTIC_PASSWORD*`, `RESTIC_REST_*`, `RCLONE_*`, `RESTIC_CACHE_DIR`, and
  `RESTIC_PROGRESS_FPS` pass through without leaking unrelated caller secrets.
- **`$HOME` mismatch in previews**: `restic` under `sudo` expands `$HOME` as `/root`, so pass
  `restic-fleet::backup::preview --sudo --home /root` for `/root` (explicitly exported `XDG_*_HOME` remains inherited).
- **Root-owned `RESTIC_CACHE_DIR` mixing**: Running `sudo` `backup` and unprivileged `check`/`prune`/`stats` against
  the same cache creates root-owned files that unprivileged runs cannot update or clean. Use dedicated cache dirs or
  run all jobs touching that cache with the same user.
- **D-Bus keyring loss under `sudo restic-fleet`**: Never run `sudo restic-fleet backup` as a shortcut; it shifts
  `HOME` to `/root`, drops desktop D-Bus sessions (`secret-tool`, `notify-send`), runs config shell code as `root`, and
  leaves root-owned logs, locks, and staging directories.
- **Avoiding `sudo` cleanly**: Run host `PostgreSQL` jobs as `User=postgres` or via `PGHOST`/`PGUSER`/`PGPASSFILE`;
  run system backups as a `root` `systemd-system` unit with plain `REPO_RESTIC_CMD="restic"`; and run rootless `podman`
  under `systemd-user` with lingering enabled (remember the `docker` group grants root-equivalent access).
