# restic-fleet

[![CI](https://github.com/obatiuk/restic-fleet/actions/workflows/release.yml/badge.svg)](https://github.com/obatiuk/restic-fleet/actions/workflows/release.yml)
[![Release](https://img.shields.io/github/v/tag/obatiuk/restic-fleet?label=release)](https://github.com/obatiuk/restic-fleet/releases)
[![Bash 4.1+](https://img.shields.io/badge/bash-4.1%2B-blue.svg)](https://www.gnu.org/software/bash/)
[![Platforms](https://img.shields.io/badge/platforms-Linux%20%7C%20Synology%20DSM%20%7C%20macOS-lightgrey.svg)](#supported-platforms-and-prerequisites)
[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

> [!WARNING]
> **Disclaimer:** The original idea and scripts were designed and written by hand, then heavily rewritten, expanded,
> and improved with AI under human supervision, testing, and validation for personal home-lab use. It is shared as-is
> without warranty; review your backup configuration, test restores regularly, and use it at your own risk.
>
> The project is under active development, so expect breaking changes until the first minor release, `v0.1.0`. After
> that, I'll do my best to keep changes backward compatible.

Backing up one machine with [Restic](https://restic.net/) is easy. The friction starts once you protect a laptop, a
home server, a Synology NAS, and a Mac at the same time. Each host slowly grows its own ad-hoc shell scripts and
hand-edited timers, overlapping runs collide on shared repository locks, and silent failures stay hidden until the day
you actually need to restore a file.

`restic-fleet` gives every host in your home lab or workstation setup one consistent `Bash` workflow. You keep
repository passwords, folder lists, shared broker credentials, and schedules in separate small files, install the
shared commands once, verify a manual backup, and let `restic-fleet` generate native background schedules for your
platform.

In everyday use, `restic-fleet` quietly takes care of the sharp edges:

- **One workflow everywhere:** The same `restic-fleet` commands run on Linux desktops and servers, Synology DSM 7 and
  DSM 6 NAS units, and macOS hosts.
- **Safe shared-storage locking:** Local `flock` files keep runs on the same host from stepping on each other,
  `--retry-lock` waits patiently for busy remote repositories, and external lock contention on `exit 11` never runs an
  unsafe `restic unlock`.
- **Fast daily runs and calm maintenance:** Daily jobs mark expired snapshots quickly, partial backups with unreadable
  files on `exit 3` still finish retention and reporting, and heavier space reclamation or integrity checks run weekly
  or monthly.
- **Built-in safety checks:** Every file is checked for `git-crypt` ciphertext and unsafe permissions before `Bash`
  loads it, paths with spaces pass to `restic` as intact indexed arrays, and temporary database or router dumps are
  cleaned up automatically on exit or signal.
- **Opt-in integrations only:** Desktop notifications, Synology alerts, network and uplink checks, post-upload
  verification, and [Home Assistant](https://www.home-assistant.io/) `MQTT` autodiscovery all stay off until you turn
  them on.

## Table of Contents

Read straight through from top to bottom for a first-time setup, or jump directly to any topic:

- [Supported Platforms](#supported-platforms)
- [How It Fits Together](#how-it-fits-together)
- [Quick Start](#quick-start)
- [Growing Your Setup](#growing-your-setup)
- [Examples](#examples)
- [Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites)
- [Command, Exit Code, and Makefile Reference](#command-exit-code-and-makefile-reference)
- [Reference Guides](#reference-guides)
- [Related Repositories](#related-repositories)
- [License](#license)

## Supported Platforms

The same backup commands run across `Linux`, `Synology DSM`, and `macOS`, using each platform's own scheduler so
nothing custom has to stay running in the background:

- **`Linux`:** Uses `systemd`. Desktops run unprivileged user timers, and servers run system-wide timers.
- **`Synology DSM`:** DSM 7 uses `systemd` timers. DSM 6 has no `systemd`, so its untested setup runs the commands
  directly from DSM Task Scheduler.
- **`macOS`:** Uses `launchd`. Daemons run system-wide for always-on hosts, and agents run under your own account
  without `sudo`.

Every platform needs `restic`, `bash` 4.1+, `make` 4+, `jq`, and `flock`. Full scheduler details, tool lists, and
optional integrations sit at the end under
[Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites).
Whichever platform you use, the configuration folder looks the same - so let us start there.

## How It Fits Together

Instead of mixing passwords, folder paths, and cron schedules inside one giant script, `restic-fleet` gives each job
its own small file inside a single configuration folder, such as `~/.config/restic-fleet` on a Linux workstation:

```text
~/.config/restic-fleet/             # Configuration folder, or /srv/app/restic on a server or NAS
├── .env.restic.primary             # Where one repository lives and its password, chmod 600
├── .conf.backup.home               # Folders to back up, excludes, and snapshot retention
├── lst.exclude.home                # Optional list of files and folders to skip
├── .conf.restic-fleet              # Optional schedule for automated background jobs
└── .env.mqtt.default               # Optional shared MQTT broker credentials, chmod 600
```

Here is what each file is for in plain English:

- **`.env.restic.<env>`:** One backup repository - its URL, password, locking rules, optional hooks, notification
  choices, and whether `MQTT` reporting is turned on. Copy jobs reuse any file here as their source too.
- **`.conf.backup.<conf>`:** One backup set - which folders to protect, what to skip, and how long to keep snapshots.
- **`lst.exclude.<conf>`:** Optional plain-text list of patterns to leave out of that backup set.
- **`.conf.restic-fleet`:** Your schedule - which platform scheduler to target, where these config files live, and when
  each job should run.
- **`.env.mqtt.<env>`:** Optional shared `MQTT` broker address, credentials, and uplink check definition. The `<env>`
  suffix is not significant, is ignored by `restic-fleet`, and is kept only for consistency with `.env.restic.<env>`;
  `REPO_MQTT_ENV_FILE` accepts any path such as `.env.mqtt.default` or plain `.env.mqtt`. Keeping it `chmod 600` means
  broker secrets live in one private file even when several repositories share the broker.

Those filename suffixes also save you from typing full file paths inside your schedule:

```text
.conf.backup.home     ──► backup short name: home     ┐
                                                      ├──► --instance home-primary
.env.restic.primary   ──► repo short name:   primary  ┘
```

Maintenance jobs work on one repository at a time, so they only ask for `--env primary`. Backup jobs pair a backup set
with a repository using `--instance home-primary`. Hyphenated names still work cleanly because `restic-fleet` matches
the longest `.conf.backup.<conf>` prefix first; see
[Invocation Flags and Instance Resolution](docs/configuration.md#invocation-flags-and-instance-resolution) if you use
hyphens in both names.

Now let us walk through a real, complete setup from zero to a daily scheduled backup.

## Quick Start

This walkthrough installs `restic-fleet` on a Linux workstation, backs up `$HOME` once by hand, schedules it to run
daily, and checks repository statistics. Follow the main steps directly on Linux, and watch for the labeled side notes
where another platform differs.

> **Linux server:** Follow the exact same steps using `PREFIX=/usr/local` and `SCHED_CONFIG_DIR=/srv/app/restic`. A
> complete starter lives under [`docs/examples/fedora-server/`](docs/examples/fedora-server/).

> **Synology DSM and macOS:** Follow the same flow with the side notes below, or start directly from
> [`docs/examples/synology-dsm/`](docs/examples/synology-dsm/) or [`docs/examples/macos/`](docs/examples/macos/).

### 1. Install the shared commands

Make sure `restic`, `bash` 4.1+, `make` 4+, `jq`, and `flock` are installed first. You can check platform-specific
package notes anytime under [Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites).

Clone the repository and install the standalone `restic-fleet` binary, optional extensions, and optional `units` command
under `~/.local`. Make sure `$HOME/.local/bin` is on your `PATH` so `restic-fleet` works from any shell:

```bash
git clone https://github.com/obatiuk/restic-fleet.git
cd restic-fleet
make install PREFIX="$HOME/.local"
```

On a Linux server, install system-wide into `/usr/local` instead:

```bash
sudo make install PREFIX=/usr/local
```

For minimal deployments that need only core backups, checks, pruning, copies, stats, and diagnostics without hooks,
notifications, `MQTT`, or unit management, install only the standalone binary:

```bash
make install-core PREFIX="$HOME/.local"
```

To add a subset of optional runtime extensions under `lib/restic-fleet/extensions/`, pass a space-separated
`EXTENSIONS` list choosing from `hooks`, `mqtt`, `notify`, and `scheduler`:

```bash
make install-extensions EXTENSIONS="notify mqtt" PREFIX="$HOME/.local"
```

To add the optional `units` CLI subcommand under `lib/restic-fleet/commands/units/`, run:

```bash
make install-commands COMMANDS="units" PREFIX="$HOME/.local"
```

> **macOS:** Run `gmake` instead of `make` when the built-in `make` is older than version 4.

> **Synology DSM:** Install system-wide into `/usr/local`, and run `/opt/bin/make` when the built-in `make` is older
> than version 4.

### 2. Create one repository file and lock it down

Create your configuration folder and add `~/.config/restic-fleet/.env.restic.primary`. You can also copy and edit
[`docs/examples/fedora-desktop/.env.restic.primary`](docs/examples/fedora-desktop/.env.restic.primary):

```bash
mkdir -p ~/.config/restic-fleet
```

```bash
RESTIC_REPOSITORY="/mnt/backup-drive/restic-primary"
RESTIC_PASSWORD="REPLACE_WITH_STRONG_PASSWORD"
```

Lock down permissions right away so other local accounts cannot read your repository password. Every `restic-fleet`
command checks file and parent-folder permissions before loading a config; it refuses world-writable paths and warns
when a secret file is readable by others:

```bash
chmod 600 ~/.config/restic-fleet/.env.restic.primary
```

If this repository does not exist yet, initialize it once. Restic's
[Preparing a new repository](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html) guide covers URL
formats for SFTP, S3, Backblaze B2, REST servers, and `rclone` remotes:

```bash
set -a
source ~/.config/restic-fleet/.env.restic.primary
set +a
restic init
```

### 3. Choose what to back up

Start with a small exclude list at `~/.config/restic-fleet/lst.exclude.home`, modeled on
[`docs/examples/fedora-desktop/lst.exclude.home`](docs/examples/fedora-desktop/lst.exclude.home). Restic's
[Excluding files](https://restic.readthedocs.io/en/stable/040_backup.html#excluding-files) guide documents the full
pattern syntax:

```text
$XDG_CACHE_HOME
$HOME/.local/share/Trash
$HOME/Downloads
node_modules
.venv
__pycache__
*.tmp
```

Next, create `~/.config/restic-fleet/.conf.backup.home`, following
[`docs/examples/fedora-desktop/.conf.backup.home`](docs/examples/fedora-desktop/.conf.backup.home):

```bash
# Reclaim space right after each backup on a single-host repository.
# Switch to "forget" once multiple hosts share this repository.
BACKUP_PRUNE_MODE="forget-prune"
_exclude_file="${RESTIC_FLEET_CONFIG_DIR}/lst.exclude.home"

restic-fleet::backup::detect_os_tags
restic-fleet::backup::preview "${HOME}" "${_exclude_file}"
restic-fleet::backup::build_standard_args \
    --conf-name home \
    --exclude-file "${_exclude_file}" \
    "${HOME}"

unset _exclude_file
```

Those three built-in `restic-fleet::backup::*` calls do the repetitive work for you with no extra `source` line: they
tag snapshots with your operating system, print a sorted `[+]` and `[-]` preview of which top-level folders are
included or skipped, and fill in the `BACKUP_ARGS_*` `Bash` indexed arrays. Using indexed arrays keeps paths
containing spaces intact and sets up standard daily, weekly, monthly, and yearly snapshot retention automatically.

If you ever want complete manual control, skip those helper calls and assign `BACKUP_ARGS_BACKUP`,
`BACKUP_ARGS_COMPARE`, `BACKUP_ARGS_FORGET`, and `BACKUP_ARGS_STATS` directly; both styles are shown in the
[Configuration Reference](docs/configuration.md#built-in-backup-helpers).

### 4. Run your first backup by hand

Before turning on a timer, run `restic-fleet backup` once in your terminal so you can see the folder preview and
confirm everything connects cleanly:

```bash
restic-fleet backup \
    --env-file ~/.config/restic-fleet/.env.restic.primary \
    --conf-file ~/.config/restic-fleet/.conf.backup.home
```

Once that finishes with `exit 0`, your data is safely backed up and you are ready to automate it.

### 5. Put it on a schedule

Create `~/.config/restic-fleet/.conf.restic-fleet` to run the backup daily and verify repository integrity once a month.
You can also start from a full platform manifest under [`docs/examples/`](docs/examples/):

```bash
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="${HOME}/.config/restic-fleet"

# Catch up after sleep or power-off, and stagger runs to avoid spikes.
SYSTEMD_TIMER_PERSISTENT="true"
SYSTEMD_TIMER_ON_BOOT_SEC="15min"
SYSTEMD_RANDOMIZED_DELAY="30m"

restic-fleet::job::backup \
    --schedule daily \
    --instance home-primary \
    --calendar daily

restic-fleet::job::check \
    --schedule monthly \
    --env primary \
    --calendar monthly \
    --randomized-delay 1h
```

Now render the native scheduler files with `restic-fleet units`, enable them, and show when they will run next. If you
would rather inspect the generated files first without touching live services, add `--destdir /tmp/restic-preview` to
`install`:

```bash
restic-fleet units install \
    --config ~/.config/restic-fleet/.conf.restic-fleet \
    --workdir ~/.config/restic-fleet \
    --prefix "$HOME/.local"
restic-fleet units enable \
    --config ~/.config/restic-fleet/.conf.restic-fleet \
    --workdir ~/.config/restic-fleet \
    --prefix "$HOME/.local"
restic-fleet units status \
    --config ~/.config/restic-fleet/.conf.restic-fleet \
    --workdir ~/.config/restic-fleet \
    --prefix "$HOME/.local"
```

> **Synology DSM 6:** Support is untested on live DSM 6 hosts. Skip `.conf.restic-fleet` and run `restic-fleet backup`
> directly from DSM Control Panel Task Scheduler using `--config-dir` and `--instance`.

### 6. Check repository stats and the next scheduled run

Finally, run `restic-fleet stats` against `home-primary` to confirm raw-data repository statistics print cleanly as
`JSON`:

```bash
restic-fleet stats --config-dir ~/.config/restic-fleet --instance home-primary
```

When you pass `--instance` or `--backup-conf-name`, `restic-fleet stats` also checks active `systemd` system and user
timers matching your backup job so it can publish the earliest upcoming `next_start` timestamp over `MQTT`. If no
matching timer exists, it publishes `null` without error.

> **Synology DSM 6 and macOS:** Hosts without `systemctl` skip timer lookup and publish `null` for `next_start`.

You can stop right here if one daily backup covers what you need. Whenever you are ready to protect more hosts, copy
snapshots offsite, gate cloud uploads on metered internet, or monitor backups in Home Assistant, read on.

## Growing Your Setup

Every feature below is optional and builds directly on the same files you just created. Turn on only the pieces that
make sense for your network.

### Add a Second Destination or Copy Between Repositories

There are two easy ways to keep a second offsite copy:

- **Back up straight to a second repository:** Drop a second file such as `.env.restic.cloud` into
  `SCHED_CONFIG_DIR` and add another `restic-fleet::job::backup` line using `--instance home-cloud`.
- **Mirror snapshots from a fast local repo:** Keep local backups fast, then copy snapshots from `primary` to `cloud`
  with `restic-fleet::job::copy`. Because `--from` reads the exact same `.env.restic.primary` file you already use,
  there is no duplicate source configuration to maintain.

```bash
restic-fleet::job::backup \
    --schedule daily \
    --instance home-cloud \
    --calendar daily

restic-fleet::job::copy \
    --schedule daily \
    --target cloud \
    --from primary \
    --calendar '*-*-* 05:00:00' \
    --with-stats
```

### Share One Repository Across Multiple Hosts

When a laptop, a server, and a NAS all write to the same repository, letting every host run `prune` wastes time and
creates unnecessary lock contention. Switch each host's `.conf.backup.*` to `BACKUP_PRUNE_MODE="forget"` so daily
backups stay fast, serialize overlapping jobs on each host with `SCHED_FLOCK_FILE`, and schedule
`restic-fleet::job::prune` weekly on a single always-on server. Staggering start windows across hosts keeps remote
storage calm; see
[Multi-Host Staggered Scheduling Guidance](docs/schedulers.md#multi-host-staggered-scheduling-guidance).

If you manage several machines from an infrastructure Git repository, add `restic-fleet` as a read-only submodule so
every host runs the exact same pinned version:

```bash
make -C vendor/restic-fleet install PREFIX=/usr/local
restic-fleet units install --config /srv/app/restic/.conf.restic-fleet --workdir /srv/app/restic --prefix /usr/local
restic-fleet units enable --config /srv/app/restic/.conf.restic-fleet --workdir /srv/app/restic --prefix /usr/local
```

### Notifications, Uplink Checks, and Post-Upload Verification

All alerts and safety hooks live right inside `.env.restic.<env>` so each repository controls its own rules. For
example, a laptop can use desktop popups and wait for NetworkManager, while an offsite cloud repository pauses uploads
during metered cellular failover and verifies uploaded data afterward:

- **Notifications:** Set `REPO_NOTIFY_BACKENDS` to any space-separated mix of `notify-send`, `synology`, `mqtt`, or
  `exec`. If a notification tool is missing or temporarily fails, `restic-fleet` logs a warning without breaking your
  backup.
- **Network and custom pre-flight checks:** Enable `REPO_PREFLIGHT_NM_ONLINE="true"` on desktops, or point
  `REPO_PREFLIGHT_CMD` at your own mount or reachability check.
- **Pause cloud uploads on metered failover:** Define `MQTT_PREFLIGHT_TOPIC` and `MQTT_PREFLIGHT_CMD` once in
  `.env.mqtt.<env>`, then set `REPO_PREFLIGHT_MQTT="true"` only inside cloud `.env.restic.<env>` files. `restic-fleet`
  reads one retained message from the broker and passes its free-form body to `MQTT_PREFLIGHT_CMD` on `stdin`; if the
  check exits non-zero, cloud uploads skip cleanly while local LAN backups keep running.
- **Post-upload verification:** Set `REPO_POST_VERIFY_CMD` to verify remote storage after `backup`, `prune`, or `copy`
  before the job reports success.

Here is how those options look together inside a cloud repository file such as `.env.restic.cloud`:

```bash
REPO_NOTIFY_BACKENDS="notify-send mqtt"
REPO_PREFLIGHT_NM_ONLINE="true"
REPO_PREFLIGHT_MQTT="true"
REPO_MQTT_ENV_FILE="${RESTIC_FLEET_CONFIG_DIR:-${HOME}/.config/restic-fleet}/.env.mqtt.default"
REPO_POST_VERIFY_CMD="rclone hashsum sha256 cloud-remote:restic/cloud/data >/dev/null"
```

See [Pre-Flight & Post-Upload Hooks](docs/configuration.md#pre-flight--post-upload-hooks) for exact execution order,
exit codes, and secret scoping rules.

### Optional Home Assistant Monitoring over `MQTT`

If you already run [Home Assistant](https://www.home-assistant.io/) and an `MQTT` broker, adding two lines to
`.env.restic.<env>` turns on retained autodiscovery with zero manual YAML:

```bash
REPO_MQTT_ENABLED="true"
REPO_MQTT_ENV_FILE="${RESTIC_FLEET_CONFIG_DIR:-${HOME}/.config/restic-fleet}/.env.mqtt.default"
```

Your broker password in `.env.mqtt.<env>` stays unexported in memory and passes through a short-lived `0600` client
config file so it never shows up in process listings. Each run creates or updates:

- One `Restic Backup: <conf>/<env>@<host>` device per backup job on each host, reporting state, size, compression,
  errors, and `next_start`.
- One shared `Restic Repository: <env>` device linked via `via_device`, reporting repository-wide stats plus `check`,
  `stats`, and `prune` states.

`restic backup --json` is stream-filtered line by line in constant memory, and `restic-fleet stats` buffers its `JSON`
output before publishing so slow cloud scans never drop the broker connection. Full topic names and payloads live in the
[Telemetry & Discovery Contract](docs/configuration.md#opt-in-home-assistant-mqtt-autodiscovery--next-run-discovery).

## Examples

Complete, ready-to-adapt starter setups and focused task recipes live under [`docs/examples/`](docs/examples/). Every
platform starter folder includes matching `.env.restic.*`, `.env.mqtt.default`, `.conf.backup.*`,
`lst.exclude.*`, and `.conf.restic-fleet` files, and server, NAS, and macOS starters also include an optional
`.env.restic.cloud-infra` for off-site `rclone` cloud remotes.

### Platform Starters

- [`docs/examples/fedora-desktop/`](docs/examples/fedora-desktop/) - `systemd-user` workstation backups with
  `nm-online` checks, `notify-send` alerts, GNOME suspend inhibition, and idle I/O priority.
- [`docs/examples/fedora-server/`](docs/examples/fedora-server/) - `systemd-system` server backups with
  `/run/restic-fleet.flock` serialization, mount guards, weekly `prune`, a monthly cold-backup custom job, and `rclone`
  post-upload verification.
- [`docs/examples/synology-dsm/`](docs/examples/synology-dsm/) - `systemd-219` schedules for DSM 7, untested DSM 6 Task
  Scheduler notes, DSM Log Center alerts, `[#]recycle` exclude handling, and live `synoconfbkp` `.dss` exports.
- [`docs/examples/macos/`](docs/examples/macos/) - `launchd-daemon` plists under `~/.config/restic-fleet` with
  `~/Library/Caches` lock serialization, `$HOME` backups, Homebrew `PATH` setup, `~/Library/Logs` rotation limits, and
  a monthly Homebrew bundle custom job.

### Standalone Task Recipes

All task recipes sit under [`docs/examples/recipes/`](docs/examples/recipes/) so you can mix them into any platform
starter. Each `.conf.backup.*` and `.env.restic.*` file declares its execution mode at the top; see
[Execution Modes & `sudo` Pitfalls](docs/configuration.md#execution-modes--sudo-pitfalls) for which examples need
`root`, an unlocked desktop keyring, or manual `NOPASSWD` `sudo`:

- [`docs/examples/recipes/.env.restic.keyring`](docs/examples/recipes/.env.restic.keyring) - Reads repository URLs and
  passwords from the Linux desktop Secret Service keyring via `secret-tool` under `systemd-user`, deriving the lookup
  name automatically from the `.env.restic.<env>` filename suffix via preloaded `restic-fleet::*` helpers. For
  interactive shell use, run `source "$(command -v restic-fleet)"` first.
- Host PostgreSQL backups: [`docs/examples/recipes/.conf.backup.postgres`](docs/examples/recipes/.conf.backup.postgres)
  for a staged full-cluster `pg_dumpall` dump,
  [`docs/examples/recipes/.conf.backup.postgres-per-db`](docs/examples/recipes/.conf.backup.postgres-per-db) for staged
  `globals.sql` plus per-database `pg_dump` files, and
  [`docs/examples/recipes/.conf.backup.postgres-stream`](docs/examples/recipes/.conf.backup.postgres-stream) for
  zero-disk Restic 0.17+ `--stdin-from-command` streaming as described in Restic's
  [Reading data from stdin](https://restic.readthedocs.io/en/stable/040_backup.html#reading-data-from-stdin) guide.
- Containerized PostgreSQL backups under Podman or Docker:
  [`.conf.backup.postgres-podman`](docs/examples/recipes/.conf.backup.postgres-podman) for staged explicit databases,
  [`.conf.backup.postgres-podman-auto`](docs/examples/recipes/.conf.backup.postgres-podman-auto) for staged dynamic
  database discovery via `psql`, and
  [`.conf.backup.postgres-podman-stream`](docs/examples/recipes/.conf.backup.postgres-podman-stream) for zero-disk
  Restic 0.17+ `--stdin-from-command` streaming.
- [`docs/examples/recipes/.conf.backup.openwrt`](docs/examples/recipes/.conf.backup.openwrt) and
  [`docs/examples/recipes/.conf.backup.openwrt-luci`](docs/examples/recipes/.conf.backup.openwrt-luci) - Agentless
  OpenWrt router backups pulled either over `SSH` via `sysupgrade -b -` or streamed over `HTTPS` LuCI with
  `secret-tool` credentials.
- [`docs/examples/recipes/.conf.backup.system`](docs/examples/recipes/.conf.backup.system) - Manual privileged backups
  of `/root`, `/opt`, and `/etc` invoked as a regular user with scoped `sudo --preserve-env=...`, documenting
  environment preservation, `$HOME` scoping, and cache ownership pitfalls.

## Supported Platforms and Prerequisites

Every platform runs the exact same `restic-fleet` binary and hands scheduling off to its native service manager or task
scheduler:

| Platform         | Scheduler Mode                 | Where Schedules Live                             | Key Differences                                                         |
| :--------------- | :----------------------------- | :----------------------------------------------- | :---------------------------------------------------------------------- |
| `Linux` desktop  | `SCHED_BACKEND=systemd-user`   | `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user` | Unprivileged, catches up after sleep, optional suspend inhibition       |
| `Linux` server   | `SCHED_BACKEND=systemd-system` | `/etc/systemd/system`                            | `systemd` 245+ timers, randomized delays, mount guards, SELinux relabel |
| `Synology DSM 7` | `SCHED_BACKEND=systemd-219`    | `/etc/systemd/system`                            | `systemd` 219 with `shuf` jitter; DSM paths stay ahead of `/opt/bin`    |
| `Synology DSM 6` | DSM Task Scheduler             | DSM Control Panel                                | Untested; CLI only on `Bash` 4.3, no `restic-fleet units`               |
| `macOS` server   | `SCHED_BACKEND=launchd-daemon` | `/Library/LaunchDaemons`                         | Runs logged out, Homebrew `Bash` 4.1+, rotates logs with `gzip`           |
| `macOS` desktop  | `SCHED_BACKEND=launchd-agent`  | `~/Library/LaunchAgents`                         | Runs as your user without `sudo`, uses Homebrew `Bash` 4.1+, rotates logs |

### Required Tools

- **Core tools:** [`restic`](https://restic.net/), [`bash`](https://www.gnu.org/software/bash/) 4.1+,
  [`make`](https://www.gnu.org/software/make/) 4+, [`jq`](https://jqlang.org/), and
  [`flock`](https://man7.org/linux/man-pages/man1/flock.1.html).
- **Built-in OS tools:** `awk`, `date`, `find`, `readlink`, and `sort`, plus `systemctl` on `Linux` and
  `Synology DSM 7`, or `plutil` and `launchctl` on `macOS`.

> **Synology DSM:** Install `restic`, `jq`, `flock`, and Entware `make` 4+ when installing directly on the NAS. `Bash`
> 4.4 is built in on DSM 7 and `Bash` 4.3 on DSM 6; DSM 6 has no `systemctl`.

> **macOS:** Install `restic`, `bash` 4.1+, `make` 4+, `flock`, and `jq` via [Homebrew](https://brew.sh/).

### Optional Tools

- **MQTT telemetry, alerts, and uplink checks:** [`mosquitto_pub`](https://mosquitto.org/man/mosquitto_pub-1.html) and
  [`mosquitto_sub`](https://mosquitto.org/man/mosquitto_sub-1.html) from [Eclipse Mosquitto](https://mosquitto.org/).
- **Cloud remotes and post-upload checks:** [`rclone`](https://rclone.org/).
- **Bounded unlock timeouts:** `timeout` on `Linux` and `Synology DSM`, or Homebrew `coreutils` for `gdate` and
  `timeout` on `macOS`.
- **Linux desktop sessions:** [`notify-send`](https://gitlab.gnome.org/GNOME/libnotify) for alerts,
  [`nm-online`](https://networkmanager.dev/docs/api/latest/nm-online.html) for network checks,
  [`gnome-session-inhibit`](https://gitlab.gnome.org/GNOME/gnome-session) to prevent sleep during backups, and
  [`secret-tool`](https://gitlab.gnome.org/GNOME/libsecret) for keyring lookups.
- **Synology alerts:** built-in `synologset1` and `synonotify`.
- **macOS logs and plist checks:** [`gzip`](https://www.gnu.org/software/gzip/) for log rotation, and
  [`xmllint`](https://gitlab.gnome.org/GNOME/libxml2) when validating `launchd` plists on `Linux`.

## Command, Exit Code, and Makefile Reference

### `restic-fleet` Subcommands

You can call any subcommand directly from your terminal for ad-hoc backups, diagnostics, scheduler management, or
Synology DSM 6 Task Scheduler entries:

| Command               | What It Does                                                   | Primary Flags                                                                             |
| :-------------------- | :------------------------------------------------------------- | :---------------------------------------------------------------------------------------- |
| `restic-fleet backup` | Runs backup, snapshot diff, retention, and optional post-check | `--env-file`, `--conf-file`, `--config-dir`, `--instance`, `--prune-mode`, `--with-stats` |
| `restic-fleet stats`  | Collects buffered raw-data stats and discovers next timer run  | `--env-file`, `--backup-conf-name`, `--config-dir`, `--instance`                          |
| `restic-fleet check`  | Verifies repository integrity and samples stored data          | `--env-file`, `--subset <size\|none>`                                                     |
| `restic-fleet prune`  | Reclaims space from forgotten snapshots                        | `--env-file`, `--with-stats`                                                              |
| `restic-fleet copy`   | Copies snapshots from a source repo env file to a target repo  | `--env-file`, `--from-env-file`, `--tag`, `--host`, `--with-stats`                        |
| `restic-fleet doctor` | Checks self-contained core, extensions, `units`, tools, and config | `--config <path>`                                                                         |
| `restic-fleet units`  | Renders, validates, installs, and manages scheduler units      | `render`, `install`, `uninstall`, `enable`, `disable`, `status`, `check`, `--config`      |

To browse snapshots or restore files interactively, source `.env.restic.<env>` and follow Restic's
[Restoring from backup](https://restic.readthedocs.io/en/stable/050_restore.html) guide.

### Exit Codes

Every command returns consistent exit codes so schedulers, wrapper scripts, and alerting tools know what happened:

| Exit Code      | What Happened                                                                                                              |
| :------------- | :------------------------------------------------------------------------------------------------------------------------- |
| `0`            | Command and all enabled follow-up steps succeeded, publishing `Idle`                                                       |
| `1`            | Invalid CLI flag, permission or ciphertext error, missing prerequisite, JSON failure, or non-zero `check` error count      |
| `3`            | `backup` saved a snapshot with unreadable source files, completed retention and stats, published `Partial`, and warned     |
| `11`           | External repository lock held after `--retry-lock`; `restic unlock` is skipped; `backup`/`copy` fail, `check`/`prune` skip |
| `143`          | Graceful `SIGTERM` stop; cleans temp files, reverts active `Running` state to `Idle`, and warns                            |
| Other non-zero | Exact exit code propagated from `restic`, a pre-flight or post-verify hook, `MQTT` publish, or `stats` refresh             |

### Common `Makefile` Targets

Use `make` from your `restic-fleet` checkout to install or remove files and run checks:

| `Makefile` Target    | Action                                                                                        |
| :------------------- | :-------------------------------------------------------------------------------------------- |
| `install`            | Install core, selected `EXTENSIONS`, and selected `COMMANDS`, all by default                  |
| `install-core`       | Install only the standalone `restic-fleet` binary into `PREFIX/bin`                           |
| `install-extensions` | Install selected `EXTENSIONS` into `PREFIX/lib/restic-fleet/extensions`                       |
| `install-commands`   | Install selected `COMMANDS` such as `units` into `PREFIX/lib/restic-fleet/commands`           |
| `uninstall`          | Remove installed `restic-fleet` binary, extensions, commands, and empty directories           |
| `check`              | Run `shellcheck`, `shfmt -d`, `build/check-pii.sh`, and the isolated Bats unit test suite     |
| `help`               | Print a grouped summary of available `Makefile` targets                                       |

`Makefile` manages only file installation and checks; scheduler lifecycle actions run through `restic-fleet units`.
When removing an installation that manages live schedules, run `restic-fleet units uninstall` with your manifest
options before running `make uninstall` so managed units are disabled and removed first. `restic-fleet doctor` reports
the core runtime as self-contained and lists optional extensions and the `units` command as installed or absent without
failing when unused; it exits `1` only when required tools are missing or `--config` points to a configuration that
enables a missing extension. When `units` runs, `commands/units/manage.sh` is sourced in-process inside a subshell to
reuse loaded core helpers directly.

## Reference Guides

When you are ready to dig deeper into internals or look up every variable, these guides cover the details:

- [Architecture](docs/architecture.md) - module boundaries, variable prefix namespaces, two-tier locking and exit-code
  handling, secret isolation boundaries, unit rendering pipeline, and `Home Assistant` `MQTT` telemetry flow.
- [Configuration Reference](docs/configuration.md) - full variable tables for `.env.restic.<env>`, `.env.mqtt.<env>`,
  `.conf.backup.<conf>`, `.conf.restic-fleet`, and `RESTIC_FLEET_*` runtime context, plus built-in backup
  helpers, permission checks, hooks, notifications, and the `Home Assistant` `MQTT` discovery contract.
- [Scheduler & Manifest Guide](docs/schedulers.md) - `.conf.restic-fleet` directives, `restic-fleet::job::*` flags,
  cache isolation, hardening and priority presets, dialect notes, `DESTDIR` staging, and staggered multi-host layouts.
- [Official Restic Documentation](https://restic.readthedocs.io/en/stable/) - upstream guides for repository backends,
  exclude rules, retention policies in
  [Removing backup snapshots](https://restic.readthedocs.io/en/stable/060_forget.html), integrity checks and copies in
  [Working with repositories](https://restic.readthedocs.io/en/stable/045_working_with_repos.html), and restores.
- [Backlog](docs/TODO.md) and [Changelog](CHANGELOG.md).

## Related Repositories

If your home network uses an LTE modem for internet failover,
[`netgear-lte2mqtt`](https://github.com/obatiuk/netgear-lte2mqtt) publishes live uplink status to an `MQTT` broker.
Pair it with `MQTT_PREFLIGHT_TOPIC` and `MQTT_PREFLIGHT_CMD` in `.env.mqtt.<env>` plus `REPO_PREFLIGHT_MQTT="true"` in
cloud repository files, and offsite cloud uploads pause automatically on metered cellular data while local LAN backups
carry on uninterrupted.

## License

[MIT](LICENSE)
