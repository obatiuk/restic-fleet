# restic-fleet

[![CI](https://github.com/obatiuk/restic-fleet/actions/workflows/release.yml/badge.svg)](https://github.com/obatiuk/restic-fleet/actions/workflows/release.yml)
[![Release](https://img.shields.io/github/v/tag/obatiuk/restic-fleet?label=release)](https://github.com/obatiuk/restic-fleet/releases)
[![Bash 4.1+](https://img.shields.io/badge/bash-4.1%2B-blue.svg)](https://www.gnu.org/software/bash/)
[![Platforms](https://img.shields.io/badge/platforms-Linux%20%7C%20Synology%20DSM%20%7C%20macOS-lightgrey.svg)](#supported-platforms-and-prerequisites)
[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

> [!NOTE]
> The original idea and scripts were designed and written by hand, then heavily rewritten, expanded, and improved with
> AI under human supervision, testing, and validation for personal home-lab use.

Backing up one machine with [Restic](https://restic.net/) is easy. The friction starts once you protect a laptop, a
home server, a Synology NAS, and a Mac at the same time. Each host slowly grows its own ad-hoc shell scripts and
hand-edited timers, overlapping runs collide on shared repository locks, and silent failures stay hidden until the day
you actually need to restore a file.

> [!WARNING]
> This project is shared as-is without warranty; review your backup configuration, test restores regularly, and use it
> at your own risk. It is under active development, so expect breaking changes until the first minor release,
> `v0.1.0`. After that, I'll do my best to keep changes backward compatible.

`restic-fleet` gives every host in your home lab or workstation setup one consistent
[Bash](https://www.gnu.org/software/bash/) workflow. You keep repository passwords, folder lists, shared broker
credentials, and schedules in separate small files, install the shared commands once, verify a manual backup, and let
`restic-fleet` generate native background schedules for your platform.

In everyday use, `restic-fleet` quietly takes care of the sharp edges:

- **One workflow everywhere:** The same `restic-fleet` commands run on [Linux](https://www.kernel.org/) desktops and
  servers, [Synology DSM](https://www.synology.com/dsm) 7 and DSM 6 NAS units, and
  [macOS](https://support.apple.com/macos) hosts.
- **Safe shared-storage locking:** Local lock files keep runs on the same host from stepping on each other,
  `restic --retry-lock` waits patiently when a remote repository is busy, and when another host still holds the
  repository lock, `restic-fleet` never runs an unsafe `restic unlock`. See [Exit Codes](#exit-codes).
- **Fast daily runs and calm maintenance:** Daily jobs only mark expired snapshots for removal instead of rebuilding
  the repository every night. If some source files cannot be read, for example because of permissions or files
  vanishing mid-backup, `restic` still saves a partial snapshot with a warning exit code rather than aborting;
  `restic-fleet` finishes snapshot cleanup and reporting and marks the run as `Partial`. Heavier disk-space cleanup
  and integrity checks run weekly or monthly. See [Exit Codes](#exit-codes).
- **Built-in safety checks:** Every config file is checked for binary content, including locked
  [`git-crypt`](https://github.com/AGWA/git-crypt) files, and unsafe permissions before `Bash` loads it, paths with
  spaces pass straight to `restic` without breaking apart, and temporary database or router dumps are cleaned up
  automatically when a job finishes or is stopped.
- **Opt-in integrations only:** Desktop notifications, Synology alerts, network and metered-connection checks,
  post-upload verification, and automatic [Home Assistant](https://www.home-assistant.io/) monitoring over
  [`MQTT`](https://mqtt.org/) all stay off until you turn them on.

## Table of Contents

Read straight through from top to bottom for a first-time setup, or jump directly to any topic:

- [Supported Platforms](#supported-platforms)
- [How It Fits Together](#how-it-fits-together)
- [Quick Start](#quick-start)
- [Reviewing Snapshots and Restoring Files with exec](#reviewing-snapshots-and-restoring-files-with-exec)
- [Growing Your Setup](#growing-your-setup)
- [Built-In Extensions](#built-in-extensions)
- [Examples](#examples)
- [Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites)
- [Command, Exit Code, and Makefile Reference](#command-exit-code-and-makefile-reference)
- [How Config and Env Files Are Sourced](#how-config-and-env-files-are-sourced)
- [Reference Guides](#reference-guides)
- [Related Repositories](#related-repositories)
- [Additional Runtime Tools](#additional-runtime-tools)
- [License](#license)

## Supported Platforms

The same backup commands run across `Linux`, `Synology DSM`, and `macOS`, using each platform's own scheduler so
nothing custom has to stay running in the background:

- **`Linux` desktop:** Uses [`systemd`](https://systemd.io/) user timers under your own account without
  [`sudo`](https://www.sudo.ws/).
- **`Linux` server:** Uses `systemd` system-wide timers for always-on hosts.
- **`Synology DSM`:** DSM 7 uses `systemd` timers. DSM 6 has no `systemd`, so its untested setup runs the commands
  directly from DSM Task Scheduler.
- **`macOS`:** Uses
  [`launchd`](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Introduction/Introduction.html).
  Daemons run system-wide for always-on hosts, and agents run under your own account without `sudo`.

Every platform needs `restic`, `bash` 4.1+, [`make`](https://www.gnu.org/software/make/) 4+ to install locally,
[`jq`](https://jqlang.org/), and [`flock`](https://man7.org/linux/man-pages/man1/flock.1.html). Full scheduler details,
tool lists, and optional integrations sit at the end under
[Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites).
Whichever platform you use, the configuration folder looks the same - so let us start there.

## How It Fits Together

Instead of mixing passwords, folder paths, and cron schedules inside one giant script, `restic-fleet` gives each job
its own small file inside a single configuration folder, such as `~/.config/restic-fleet` on a Linux workstation:

```text
~/.config/restic-fleet/             # Configuration folder, or /srv/app/restic on a server or NAS
├── .env.restic.primary             # Where one repository lives and its password, owner-only chmod 600
├── .conf.backup.home               # Folders to back up, excludes, and snapshot retention
├── lst.exclude.home                # Optional list of files and folders to skip
├── .conf.restic-fleet              # Optional schedule for automated background jobs
└── .env.mqtt.default               # Optional shared MQTT broker credentials, owner-only chmod 600
```

Here is what each file is for in plain English:

- **`.env.restic.<env>`:** One backup repository - its URL, password, locking rules, optional hooks, notification
  choices, and whether `MQTT` reporting is turned on. Copy jobs reuse any file here as their source too.
- **`.conf.backup.<conf>`:** One backup set - which folders to protect, what to skip, and how long to keep snapshots.
- **`lst.exclude.<conf>`:** Optional plain-text list of patterns to leave out of that backup set.
- **`.conf.restic-fleet`:** Your schedule - which platform scheduler to target, where these config files live, and when
  each job should run.
- **`.env.mqtt.<env>`:** Optional shared `MQTT` broker address, credentials, and metered-connection check settings. The
  `<env>` suffix is not significant, is ignored by `restic-fleet`, and is kept only for consistency with
  `.env.restic.<env>`; `REPO_MQTT_ENV_FILE` accepts any path such as `.env.mqtt.default` or plain `.env.mqtt`. Keeping
  it `chmod 600` means broker secrets live in one private file even when several repositories share the broker.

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

These six steps install `restic-fleet` on a `Linux` workstation, back up `$HOME` once, schedule it daily, and check
repository stats. On `Linux` servers, `Synology DSM`, or `macOS`, follow the matching prep under
[Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites) first or copy a starter from
[`docs/examples/`](docs/examples/).

### 1. Install `restic-fleet`

Make sure `restic`, `bash` 4.1+, `make` 4+, `jq`, and `flock` are installed and `$HOME/.local/bin` is on `PATH`:

```bash
git clone https://github.com/obatiuk/restic-fleet.git
cd restic-fleet
make install PREFIX="$HOME/.local"
```

Platform variations, system-wide `/usr/local` installs, and selective bundles live under
[Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites) and
[Minimal or Selective Installs](#minimal-or-selective-installs).

### 2. Create and initialize a repository

Create the configuration directory:

```bash
mkdir -p ~/.config/restic-fleet
```

Save your repository path and password in `~/.config/restic-fleet/.env.restic.primary`:

```bash
RESTIC_REPOSITORY="/mnt/backup-drive/restic-primary"
RESTIC_PASSWORD="REPLACE_WITH_STRONG_PASSWORD"
```

Restrict permissions and initialize the repository once:

```bash
chmod 600 ~/.config/restic-fleet/.env.restic.primary
restic -r /mnt/backup-drive/restic-primary init
```

### 3. Choose what to back up

Save an exclude list at `~/.config/restic-fleet/lst.exclude.home`:

```text
$XDG_CACHE_HOME
$HOME/.local/share/Trash
$HOME/Downloads
node_modules
.venv
__pycache__
*.tmp
```

Save the backup config at `~/.config/restic-fleet/.conf.backup.home`:

```bash
# shellcheck shell=bash disable=SC2034,SC2168
BACKUP_PRUNE_MODE="none"

local _exclude_file="${RESTIC_FLEET_CONFIG_DIR}/lst.exclude.home"

restic-fleet::backup::detect-os-tags || return 1
restic-fleet::backup::preview "${HOME}" "${_exclude_file}" || return 1
restic-fleet::backup::build-standard-args \
    --conf-name home \
    --exclude-file "${_exclude_file}" \
    "${HOME}" || return 1
```

See [Repository Files, Backup Helpers, and Manual Control](#repository-files-backup-helpers-and-manual-control) for
starter copies, permission checks, helper details, and manual `BACKUP_ARGS_*` control.

### 4. Preview and run your first backup

> [!WARNING]
> Run `--dry-run` first. Retention defaults to `none`, and once `BACKUP_PRUNE_MODE` is set to `forget` or
> `forget-prune`, live runs apply it immediately with no deletion cap.

```bash
restic-fleet backup --instance home-primary --dry-run
```

Once the preview looks right, run the live backup:

```bash
restic-fleet backup --instance home-primary
```

Simulated example output with placeholder paths:

```text
Top-level backup scope for '/home/alice':
  [-] /home/alice/.cache       (excluded)
  [+] /home/alice/.config
  [+] /home/alice/.local
  [+] /home/alice/Documents
  [-] /home/alice/Downloads    (excluded)
  [+] /home/alice/Pictures
Skipping snapshot diff: fewer than 2 snapshots found (1).
```

### 5. Put it on a schedule

Save `~/.config/restic-fleet/.conf.restic-fleet`:

```bash
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="${HOME}/.config/restic-fleet"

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

> [!WARNING]
> `units install` and `enable` modify live scheduler files immediately with no `--dry-run` flag. Render and inspect
> first, and test every job with `--dry-run` before enabling timers.

```bash
restic-fleet units render --prefix "$HOME/.local" --output-dir /tmp/restic-preview
```

Once the rendered files look right, install, enable, and check the timers:

```bash
restic-fleet units install --prefix "$HOME/.local"
restic-fleet units enable --prefix "$HOME/.local"
restic-fleet units status --prefix "$HOME/.local"
```

Simulated example output from `restic-fleet units status`:

```text
NEXT                 LEFT   LAST PASSED UNIT                                   ACTIVATES
2026-12-24 00:14 UTC 11h    -    -      restic-backup-daily@home-primary.timer restic-backup@home-primary.service
2027-01-01 00:37 UTC 8 days -    -      restic-check-monthly@primary.timer     restic-check@primary.service

2 timers listed.
```

### 6. Check repository stats

```bash
restic-fleet stats --instance home-primary
```

Simulated example output:

```text
Repository size:   10.00 GiB (10737418240 bytes)
Uncompressed size: 14.00 GiB (15032385536 bytes)
Compression:       1.4x (28.57% saved, 100% processed)
Blobs:             4567
Snapshots:         12
Next run:          2026-12-24T00:14:00Z
```

Your daily backup is running and verified. Walk through
[Reviewing Snapshots and Restoring Files with exec](#reviewing-snapshots-and-restoring-files-with-exec) to test
recovery, or continue downward for multi-host scaling, extensions, platform preparation, flag defaults, and internals.
See [Quick Start Defaults and Alternative Flags](#quick-start-defaults-and-alternative-flags) for explicit file paths,
`--output=json`, and timer lookup details.

## Reviewing Snapshots and Restoring Files with exec

A backup only helps if you can find your files and get them back when you need them. Normally, running `restic` by hand
means remembering where your repository lives, loading the right password without exposing it to other programs, and
keeping helper functions available for dynamic configs. `restic-fleet exec` handles all of that for you: it loads an
environment file safely inside the same isolated scope used by scheduled jobs, keeps `MQTT_PASSWORD` unexported, and
then runs any regular `restic` command you place after `--`.

You can pick the repository in three ways depending on what is easiest to type:

- Pass a short environment name such as `primary` to load `.env.restic.primary` from your default configuration
  folder. Without `--config-dir`, a bare name that matches a regular file in the current working directory is loaded
  first before searching `RESTIC_FLEET_CONFIG_DIR` or the default config directories.
- Add `--config-dir /srv/app/restic` before the name when your files live in a different folder, such as on a server.
- Pass a file path directly, such as `~/.config/restic-fleet/.env.restic.primary`, from any working directory.

Keep in mind that `restic-fleet exec` hands your command to the shell as your current user, without taking
`restic-fleet`'s local lock file or wrapping `REPO_RESTIC_CMD`. For read-only commands, add `--no-lock` so you can
browse your backups even while a scheduled backup job is running in the background. For the technical details on why
`exec` replaces direct `source`, see [How Config and Env Files Are Sourced](#how-config-and-env-files-are-sourced).
For every upstream recovery flag, see Restic's
[Restoring from backup](https://restic.readthedocs.io/en/stable/050_restore.html) guide.

If you are not sure which `restic` subcommand fits the moment, start here:

| When you want to                                   | Subcommand                        |
| :------------------------------------------------- | :-------------------------------- |
| See which backup points exist and when they ran    | `restic snapshots`                |
| Peek inside a folder in one backup point           | `restic ls`                       |
| Hunt across history when you forgot the exact date | `restic find`                     |
| Check what changed between two backup points       | `restic diff`                     |
| Browse backups like a normal read-only disk folder | `restic mount`                    |
| Pull out one file or zip up one small folder fast  | `restic dump`                     |
| Restore a folder or full snapshot into a directory | `restic restore`                  |
| Preview cleanup rules or clear a stale lock        | `restic forget` / `restic unlock` |

### List and Filter Snapshots

Every restore starts by finding the right snapshot ID, which is the short label `restic` assigns to each saved backup
point. Start by listing what is in the repository. If several hosts or backup sets share the same repository, filter
with `--host` and `--tag` so you only see the job you care about, and add `--latest 5` to keep the list short:

```bash
# List every snapshot using a short environment name from your default config folder.
restic-fleet exec primary -- restic snapshots --no-lock

# Narrow the list to one host and tag, showing only the five newest snapshots in a compact view.
restic-fleet exec primary -- restic snapshots --no-lock --host myhost --tag home --latest 5 --compact

# Point at a different config folder, such as a server layout under /srv/app/restic.
restic-fleet exec --config-dir /srv/app/restic primary -- restic snapshots --no-lock

# Or pass the environment file path directly from anywhere on the machine.
restic-fleet exec ~/.config/restic-fleet/.env.restic.primary -- restic snapshots --no-lock
```

### Search Files and Compare Snapshots

Once you can see your snapshots, you can look inside them without downloading or extracting everything. Use
`restic ls` when you already know which folder to inspect, `restic find` when you remember a file name but not when
you deleted or moved it, and `restic diff` when you want to see which files were added, changed, or removed between
two runs.

The keyword `latest` always means the newest matching snapshot. If more than one backup job writes to the same
repository, pair `latest` with `--host` and `--tag` so `restic` picks the newest snapshot from the job you meant, not
just whichever host backed up most recently:

```bash
# List top-level entries in the newest snapshot with file sizes and permissions.
restic-fleet exec primary -- restic ls --no-lock --long latest

# Filter "latest" to one host and tag before listing a specific folder inside it.
restic-fleet exec primary -- restic ls --no-lock --host myhost --tag home latest /home/alice/Documents

# Search every snapshot in history for files ending in .pdf.
restic-fleet exec primary -- restic find --no-lock --long "*.pdf"

# Limit a search to one snapshot ID once you know which backup point to check.
restic-fleet exec primary -- restic find --no-lock --snapshot abc12345 "notes.md"

# Compare two snapshots, including permission and timestamp changes.
restic-fleet exec primary -- restic diff --no-lock --metadata abc12345 def67890
```

### Browse a Repository Read-Only with Mount

When you are not sure which version of a file you want, browsing in a regular file manager or with normal `ls` and
`cp` commands is often the calmest option. `restic mount` exposes your snapshots as a read-only folder organized by
date, host, tag, and snapshot ID. Nothing inside the mount point can be modified or deleted by accident.

`restic mount` requires [`FUSE`](https://github.com/libfuse/libfuse) support on `Linux` or `macOS` and stays active in
your terminal while you browse. Leave that terminal open, explore or copy files from your file manager or a second
terminal, and then press `Ctrl+C` or run the matching unmount command below when you are done:

Create an empty folder and mount every snapshot read-only; this command stays running in the foreground until you stop
it:

```bash
mkdir -p /tmp/restic-mount
restic-fleet exec primary -- restic mount --no-lock /tmp/restic-mount
```

When finished, unmount from a second terminal on `Linux`:

```bash
fusermount -u /tmp/restic-mount
```

Or unmount from a second terminal on `macOS`:

```bash
umount /tmp/restic-mount
```

### Extract a Single File or Folder with Dump

If you only need one file or a small folder, `restic dump` is faster and simpler than setting up `FUSE` or running a
full restore. It writes a single file straight to `stdout`, or packages a folder as a `tar` or `zip` archive, so
redirecting `>` saves the recovered content directly to whatever local path you choose. Adding a colon between the
snapshot ID and the folder path keeps the archive root clean at that folder instead of recreating every parent folder:

```bash
# Save one file from the newest snapshot directly to /tmp/notes.md.
restic-fleet exec primary -- restic dump --no-lock latest /home/alice/Documents/notes.md > /tmp/notes.md

# Export one folder as a zip archive rooted directly inside Documents.
restic-fleet exec primary -- restic dump --no-lock --archive zip latest:/home/alice/Documents > /tmp/documents.zip
```

### Preview and Restore Files

When you need to bring back a whole directory tree, a filtered set of files, or an entire snapshot with original
permissions and timestamps preserved, use `restic restore`. Restoring into a temporary scratch folder such as
`/tmp/restore-test` lets you inspect the recovered files side by side with your live files before deciding what to
replace.

> [!WARNING]
> Live `restic restore` writes files immediately and overwrites matching files at the target path by default. Always
> preview with `--dry-run` first and restore into a scratch folder such as `/tmp/restore-test` before moving recovered
> files back into place.

```bash
# Preview what would be extracted into /tmp/restore-test without writing any files.
restic-fleet exec primary -- restic restore latest --target /tmp/restore-test --dry-run
```

Once the preview looks right, restore into the scratch folder:

```bash
# Restore the full newest snapshot into a scratch folder and verify the extracted file data.
restic-fleet exec primary -- restic restore latest --target /tmp/restore-test --verify

# Restore only .conf files from one specific snapshot ID.
restic-fleet exec primary -- restic restore abc12345 --target /tmp/restore-test --include "*.conf"

# Restore one subfolder directly using snapshotID:subfolder syntax.
restic-fleet exec primary -- restic restore abc12345:/home/alice/Documents --target /tmp/restore-test
```

### Preview Retention and Check Repository Health

For day-to-day checks and cleanup, stick with the managed `restic-fleet stats`, `restic-fleet check`, and
`restic-fleet prune` commands so locking, notifications, and `MQTT` reporting behave normally. Reach for
`restic-fleet exec` when you want to test an ad-hoc cleanup rule safely, inspect raw `restic` output, confirm which
repository URL an environment file resolves to, or clear a stale lock left behind after a crashed run.

When you only want to check the configured repository address, use `printenv RESTIC_REPOSITORY` rather than plain
`env`, so passwords and API tokens are never printed to your terminal. For background on retention rules and lock
maintenance, see Restic's [Removing backup snapshots](https://restic.readthedocs.io/en/stable/060_forget.html) and
[Working with repositories](https://restic.readthedocs.io/en/stable/045_working_with_repos.html) guides.

> [!WARNING]
> Always run `restic forget` with `--dry-run` first so you can review every snapshot marked for removal before
> running it for real. Never run `restic unlock` when another host might still be backing up or pruning, because it
> has no `--dry-run` flag; an `exit 11` lock error usually means another host is still active.

```bash
# Test a retention rule without removing any snapshots.
restic-fleet exec primary -- restic forget --dry-run --group-by host --host myhost --tag home --keep-last 10

# Inspect raw repository statistics without taking a lock.
restic-fleet exec primary -- restic stats --no-lock

# Print only the resolved repository URL without revealing passwords or tokens.
restic-fleet exec primary -- printenv RESTIC_REPOSITORY
```

Only run `restic unlock` after confirming no other host is currently backing up or pruning:

```bash
restic-fleet exec primary -- restic unlock
```

With daily backups running and a tested way to inspect and recover files, you already have a complete setup for one
machine. When you are ready to protect more hosts, keep a second offsite copy, pause cloud uploads on metered
internet, or monitor backups in Home Assistant, continue to [Growing Your Setup](#growing-your-setup).

## Growing Your Setup

Every feature below is optional and builds on the same files from [Quick Start](#quick-start). Turn on only the
pieces that make sense for your network.

### Add a Second Destination or Copy Between Repositories

There are two easy ways to keep a second offsite copy:

- **Back up straight to a second repository:** Drop a second file such as `.env.restic.cloud` into
  `SCHED_CONFIG_DIR` and add another `restic-fleet::job::backup` line using `--instance home-cloud`.
- **Mirror snapshots from a fast local repo:** Keep local backups fast, then copy snapshots from `primary` to `cloud`
  with `restic-fleet::job::copy`. Because `--from` reads the exact same `.env.restic.primary` file you already use,
  there is no duplicate source configuration to maintain.

> [!WARNING]
> Test new backup configurations with `restic-fleet backup --dry-run` before scheduling them. `restic-fleet copy`
> has no `--dry-run` flag because upstream `restic copy` does not support it, so verify your `--tag` and `--host`
> filters before enabling a copy job.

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

When a laptop, a server, and a NAS all write to the same repository, letting every host reclaim disk space with `prune`
wastes time and causes hosts to wait on each other's locks. Switch each host's `.conf.backup.*` to
`BACKUP_PRUNE_MODE="forget"` so daily backups only mark expired snapshots, set `SCHED_FLOCK_FILE` so jobs on the same
host wait their turn on one lock file, and schedule `restic-fleet::job::prune` weekly on a single always-on server.
Staggering start windows across hosts keeps remote storage calm; see
[Multi-Host Staggered Scheduling Guidance](docs/schedulers.md#multi-host-staggered-scheduling-guidance).

If you manage several machines from an infrastructure [Git](https://git-scm.com/) repository, add `restic-fleet` as a
read-only submodule so every host runs the exact same pinned version:

> [!WARNING]
> See the `units install` and `enable` warning in [5. Put it on a schedule](#5-put-it-on-a-schedule): preview with
> `restic-fleet units render --output-dir <dir>` and test jobs with `--dry-run` before enabling timers on shared
> repositories.

```bash
make -C vendor/restic-fleet install PREFIX=/usr/local
restic-fleet units render --config /srv/app/restic/.conf.restic-fleet --output-dir /tmp/restic-preview
```

Once the rendered files look right, install and enable the timers:

```bash
restic-fleet units install --config /srv/app/restic/.conf.restic-fleet
restic-fleet units enable --config /srv/app/restic/.conf.restic-fleet
```

### Notifications, Uplink Checks, and Post-Upload Verification

All alerts and safety hooks live right inside `.env.restic.<env>` so each repository controls its own rules. For
example, a laptop can use desktop popups and wait for [NetworkManager](https://networkmanager.dev/), while an offsite
cloud repository pauses uploads during metered cellular failover and verifies uploaded data afterward:

- **Notifications:** Set `REPO_NOTIFY_BACKENDS` to any space-separated mix of
  [`notify-send`](https://gitlab.gnome.org/GNOME/libnotify) for Linux desktop popups, `synology` for DSM alerts, `mqtt`
  for broker messages, or `exec` for your own custom command. If a notification tool is missing or temporarily fails,
  `restic-fleet` logs a warning without breaking your backup.
- **Network and custom pre-flight checks:** Enable `REPO_PREFLIGHT_NM_ONLINE="true"` on desktops to wait for
  NetworkManager to report online, or point `REPO_PREFLIGHT_CMD` at your own mount or reachability check.
- **Pause cloud uploads on metered failover:** Define `MQTT_PREFLIGHT_TOPIC` and `MQTT_PREFLIGHT_CMD` once in
  `.env.mqtt.<env>`, then set `REPO_PREFLIGHT_MQTT="true"` only inside cloud `.env.restic.<env>` files. `restic-fleet`
  reads the broker's last saved retained message on that topic and passes its body to `MQTT_PREFLIGHT_CMD` on `stdin`.
  On a non-zero status, `backup` and `copy` abort before locking, exit non-zero, and send an `err` alert, or `warn` on
  `SIGTERM` exit `143` for `backup`, without emitting `MQTT` `Skipped`, whereas `check`, `prune`, and `stats` emit
  `MQTT` `Skipped`, leaving local LAN backups unaffected.
- **Post-upload verification:** Set `REPO_POST_VERIFY_CMD` to verify remote storage after `backup`, `prune`, or `copy`
  before the job reports success.

Here is how those options look together inside a cloud repository file such as `.env.restic.cloud`, activating the
`notify`, `nm-online`, `mqtt`, and `hooks` extensions documented in [Built-In Extensions](#built-in-extensions):

```bash
REPO_MQTT_ENABLED="true"
REPO_NOTIFY_BACKENDS="notify-send mqtt"
REPO_NOTIFY_MQTT_TOPIC="alerts/backups"
REPO_PREFLIGHT_NM_ONLINE="true"
REPO_PREFLIGHT_MQTT="true"
REPO_MQTT_ENV_FILE="${RESTIC_FLEET_CONFIG_DIR:-${HOME}/.config/restic-fleet}/.env.mqtt.default"
REPO_POST_VERIFY_CMD="rclone hashsum sha256 cloud-remote:restic/cloud/data >/dev/null"
```

Run `restic-fleet help notify`, `restic-fleet help nm-online`, `restic-fleet help mqtt`, or `restic-fleet help hooks`
for variable names and defaults, or see
[Pre-Flight & Post-Upload Hooks](docs/configuration.md#pre-flight--post-upload-hooks) for exact execution order,
exit codes, and secret scoping rules.

### Optional Home Assistant Monitoring over `MQTT`

If you already run [Home Assistant](https://www.home-assistant.io/) and an `MQTT` broker, adding two lines to
`.env.restic.<env>` activates the `mqtt` extension and turns on automatic device setup using retained `MQTT` messages,
with zero manual YAML. See [Built-In Extensions](#built-in-extensions) or run `restic-fleet help mqtt` for broker and
identity variables:

```bash
REPO_MQTT_ENABLED="true"
REPO_MQTT_ENV_FILE="${RESTIC_FLEET_CONFIG_DIR:-${HOME}/.config/restic-fleet}/.env.mqtt.default"
```

Your broker password in `.env.mqtt.<env>` stays unexported in memory and passes through a short-lived `0600` client
config file so it never shows up in process listings. Depending on the subcommand, each run creates or updates:

- One `Restic Backup: <conf>/<env>@<host>` device per backup job on each host: `backup` reports state, timestamps, file
  and directory counts, and size, while linked `stats` refreshes backup discovery on `Running` and publishes
  `next_start` when `scheduler` is installed and not disabled, without publishing backup `state` or `stats`.
- One shared `Restic Repository: <env>` device linked as each backup device's parent via `via_device`, published by
  `check`, `prune`, and `stats`, reporting repository-wide stats including `compression_ratio`, `compression_progress`,
  `compression_space_saving`, and `num_errors` plus `check`, `stats`, and `prune` states.
- Nothing from `copy`, which publishes no `MQTT` discovery or state unless `--with-stats` invokes repository-only
  `stats` and publishes `Restic Repository: <env>` when `REPO_MQTT_ENABLED="true"`.

`restic backup --json` is filtered one line at a time so large backups stay light on memory, `restic-fleet check`
streams `restic check --json` line by line while retaining only the final `summary` record and forwarding non-summary
lines to `stderr` only under `--restic-verbose` when `-q` is off, and `restic-fleet stats`
publishes `Running` and, when linked to a backup config name with `scheduler` installed and not disabled via
`--disable-extension scheduler`, `.../next_start` via short-lived `mosquitto_pub` calls first, then buffers and
validates the full `restic stats` `JSON` response before publishing `.../stats` and `Idle`, so slow cloud scans never
hold a broker connection open mid-scan. Full topic names and payloads live in the
[Telemetry & Discovery Contract](docs/configuration.md#opt-in-home-assistant-mqtt-autodiscovery--next-run-discovery)
and [JSON Output Schemas](docs/json-schemas.md).

### Minimal or Selective Installs

Run these targets from your `restic-fleet` checkout when you do not want the full `make install` bundle. On `macOS`,
substitute `gmake` for `make`; on `Synology DSM`, use `/opt/bin/make` for Entware; and for a system-wide `Linux`
server install, pass `PREFIX=/usr/local` with `sudo` when required. See
[Supported Platforms and Prerequisites](#supported-platforms-and-prerequisites) for full platform details.

- **Step 1:** Install only the standalone `restic-fleet` binary for minimal deployments that need core backups, checks,
  pruning, copies, stats, and diagnostics without hooks, notifications, `MQTT`, or unit management.
- **Step 2:** Optionally add runtime extensions under `lib/restic-fleet/extensions/`. Pass a space-separated
  `EXTENSIONS` list choosing from `nm-online`, `hooks`, `mqtt`, `notify`, or `scheduler`. See
  [Built-In Extensions](#built-in-extensions) for what each extension does and how to enable or inspect it.
- **Step 3:** Optionally add the `units` CLI subcommand under `lib/restic-fleet/commands/units/` to generate and
  manage native background schedules.
- **Step 4:** Optionally add shell completions under `DATADIR`, which defaults to `PREFIX/share`. Pass a
  space-separated `COMPLETIONS` list choosing from `bash`, `zsh`, or `fish`; all three install by default with
  `make install` or `make install-completions`.

```bash
# Run from your restic-fleet checkout. Use gmake on macOS, /opt/bin/make on Synology DSM with Entware,
# or prefix with sudo and set PREFIX=/usr/local for a system-wide Linux server install.

# Step 1: Install only the standalone core binary.
make install-core PREFIX="$HOME/.local"

# Step 2: Optional - add selected runtime extensions: nm-online, hooks, mqtt, notify, or scheduler.
make install-extensions EXTENSIONS="notify mqtt" PREFIX="$HOME/.local"

# Step 3: Optional - add the units CLI subcommand for scheduler management.
make install-commands COMMANDS="units" PREFIX="$HOME/.local"

# Step 4: Optional - add selected shell completions: bash, zsh, or fish.
make install-completions COMPLETIONS="bash" PREFIX="$HOME/.local"
```

#### Shell Completions

Completion files install under `DATADIR` at `bash-completion/completions/restic-fleet`,
`zsh/site-functions/_restic-fleet`, and `fish/vendor_completions.d/restic-fleet.fish`. They complete subcommands,
flags, installed extensions, and discovered config or environment names while skipping example files and never
executing configuration files.

- System installs under `/usr/share` auto-load in `bash`, `zsh`, and `fish` on `Fedora` and RPM installs.
- User installs under `~/.local/share` auto-load in `bash-completion` and `fish`, while `zsh` needs
  `~/.local/share/zsh/site-functions` added to `fpath` before running `compinit`.
- `restic-fleet doctor` prints `OK:` or `Info:` for each shell completion and raises zero warnings when completions
  are omitted.

## Built-In Extensions

Core `restic-fleet` handles backups, integrity checks, pruning, snapshot copies, repository statistics, diagnostics,
and ad-hoc commands on its own without any extension files installed. Optional built-in extensions add extra features
such as network readiness checks, custom shell commands, notifications, `MQTT` monitoring, and next-run timer lookup.
Every extension stays disabled by default even when installed on disk, except `scheduler`, which runs automatically
during `restic-fleet stats` when the file is installed and linked to a backup configuration.

| Extension   | Purpose                                                                                                                  | What Turns It On                                                                                             | External Tools                                                                                 |
| :---------- | :----------------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------- |
| `nm-online` | Waits for NetworkManager to report the host online before locking a repository                                           | `REPO_PREFLIGHT_NM_ONLINE="true"`                                                                            | `nm-online`                                                                                    |
| `hooks`     | Runs your own shell command before locking a repository or after uploads finish                                          | `REPO_PREFLIGHT_CMD` or `REPO_POST_VERIFY_CMD`                                                               | `bash`                                                                                         |
| `mqtt`      | Checks an uplink status topic, publishes Home Assistant discovery and run stats, and sends alerts                        | `REPO_MQTT_ENABLED="true"`, `REPO_PREFLIGHT_MQTT="true"`, or `mqtt` in `REPO_NOTIFY_BACKENDS`                | `mosquitto_pub`, `jq`, and `mosquitto_sub` when checking an uplink topic                       |
| `notify`    | Sends run alerts through Linux desktop popups, Synology DSM alerts, or a custom command                                  | `REPO_NOTIFY_BACKENDS` including `notify-send`, `synology`, or `exec`                                        | `notify-send`, `synologset1`, `synonotify` with `jq`, or your custom command                   |
| `scheduler` | Queries loaded `systemd` timers with an upcoming run to report the next scheduled backup run during `restic-fleet stats` | Installed on disk and linked via `--instance` or `--backup-conf-name`; no configuration variable is required | `systemctl`, optional `jq` on `Linux` for JSON parsing, and `date` or `gdate` for text parsing |

> [!IMPORTANT]
> Broker alerts belong to the `mqtt` extension rather than `notify`. To forward alert messages to an `MQTT` topic, set
> `REPO_MQTT_ENABLED="true"`, include `mqtt` in `REPO_NOTIFY_BACKENDS`, and set `REPO_NOTIFY_MQTT_TOPIC` in
> `.env.restic.<env>`. The `notify` extension silently ignores `mqtt` and handles only `notify-send`, `synology`, and
> `exec`.

### How to Enable Extensions

`make install` installs all five built-in extensions automatically. If you chose a minimal install, add only the
extensions you want with `make install-extensions EXTENSIONS="notify mqtt"`.

In normal use, you do not need to list extension names inside your config file. Setting an extension's activation
variable from the table above in `.env.restic.<env>` tells `restic-fleet` to load it automatically in fixed order,
starting with `nm-online`, then `mqtt`, `hooks`, and `notify`. That way, an offline host fails fast before waiting on
an `MQTT` broker check. If a config enables an extension that is not installed on disk, `restic-fleet` stops with an
error naming the missing file instead of silently skipping it. The one exception is `scheduler` during linked `stats`:
if `scheduler.sh` is absent, `stats` skips `next_start` instead of failing, and warns only on `Linux` when an
`on::event` listener is active.

When you want to override automatic selection and load a specific set of extensions in your own order, set
`REPO_EXTENSIONS` in `.env.restic.<env>` to a space-separated list such as `REPO_EXTENSIONS="nm-online hooks"`. To
check which extensions are installed without changing files or running a backup, run `restic-fleet doctor`, or pass
`--config <path>` for a manifest outside the default directories. When a manifest with a resolvable `SCHED_CONFIG_DIR`
exists, `doctor` checks individual extension toggle variables and runs installed extension inspection hooks against
those config files; it does not parse or validate `REPO_EXTENSIONS`.

When `restic-fleet stats` receives `--instance` or `--backup-conf-name`, the `scheduler` extension checks loaded
`systemd` system and user timers with an upcoming run matching that backup job so it can publish the earliest
`next_start` timestamp over `MQTT`. On `Linux`, it queries `--output=json` with `jq` first and falls back to text
`list-timers` parsing using `date` or `gdate` when `jq` is absent or both `--output=json` calls fail; on `Synology`
hosts with `systemctl`, it parses text `list-timers` directly. If no matching timer exists, it prints `none` locally
when `scheduler` is installed and publishes `null` over `MQTT` without error. On `macOS`, `launchd` exposes no next-run
CLI, so `scheduler` returns empty immediately on `darwin`; on `Synology DSM 6`, `systemctl` is absent so timer lookup
is skipped. In both cases, linked `stats` publishes `null` for `next_start` when `scheduler` is installed and not
disabled.

### How to Inspect Extension Details

`restic-fleet` can explain every installed extension directly from the command line. Running `restic-fleet help` lists
the built-in commands plus `units` alongside every extension installed on the host by reading a short summary comment
from each file without running it; `units` appears even on core-only installs, while `help` itself is omitted. Running
`restic-fleet help <extension>` prints that extension's plain-text reference in an isolated subshell, showing what it
does, which lifecycle hooks it attaches to, required external tools, and, when applicable, environment variables with
default values and a short example; `scheduler` takes no variables and prints platform behavior instead:

```bash
# List all commands and installed extensions.
restic-fleet help

# Show variables, defaults, requirements, and an example for one extension.
restic-fleet help nm-online
restic-fleet help hooks
restic-fleet help mqtt
restic-fleet help notify
restic-fleet help scheduler
```

For full behavior details, execution ordering, secret-isolation rules, and the Home Assistant topic layout, see the
[Configuration Reference](docs/configuration.md).

## Examples

Complete, ready-to-adapt starter setups and focused task recipes live under [`docs/examples/`](docs/examples/). Every
platform starter folder includes matching `.env.restic.*`, `.env.mqtt.default`, `.conf.backup.*`,
`lst.exclude.*`, and `.conf.restic-fleet` files, and server, NAS, and macOS starters also include an optional
`.env.restic.cloud-infra` for off-site [`rclone`](https://rclone.org/) cloud remotes.

### Platform Starters

See [Built-In Extensions](#built-in-extensions) for extension variables used in these starter folders:

- [`docs/examples/fedora-desktop/`](docs/examples/fedora-desktop/) - `systemd-user` workstation backups using the
  `nm-online` and `notify` extensions with [`nm-online`](https://networkmanager.dev/docs/api/latest/nm-online.html)
  checks, `notify-send` alerts, [GNOME session](https://gitlab.gnome.org/GNOME/gnome-session) suspend inhibition, and
  idle I/O priority; its `.conf.restic-fleet` includes optional `cloud` job blocks requiring a user-supplied
  `.env.restic.cloud`.
- [`docs/examples/fedora-server/`](docs/examples/fedora-server/) - `systemd-system` server backups with
  `/run/restic-fleet.flock` serialization, checks that backup disks are mounted first, weekly `prune`, a monthly custom
  job that stops apps for a full backup, and the `hooks` and `mqtt` extensions for `rclone` post-upload verification
  and cloud uplink checks.
- [`docs/examples/synology-dsm/`](docs/examples/synology-dsm/) - `systemd-219` schedules for DSM 7, untested DSM 6 Task
  Scheduler notes, the `notify` and `mqtt` extensions for DSM Log Center alerts and cloud uplink checks, `[#]recycle`
  exclude handling, and live Synology `.dss` configuration exports via `synoconfbkp`.
- [`docs/examples/macos/`](docs/examples/macos/) - `launchd-daemon` plists installed under `/Library/LaunchDaemons`
  that read configs from `~/.config/restic-fleet`, with a lock file in `~/Library/Caches` to prevent overlapping jobs,
  `$HOME` backups, Homebrew `PATH` setup, `~/Library/Logs` rotation limits, a monthly Homebrew bundle custom job, and
  the `mqtt` extension for cloud uplink checks.

### Standalone Task Recipes

All task recipes sit under [`docs/examples/recipes/`](docs/examples/recipes/) so you can mix them into any platform
starter. Each `.conf.backup.*` and `.env.restic.*` file declares its execution mode at the top; see
[Execution Modes & `sudo` Pitfalls](docs/configuration.md#execution-modes--sudo-pitfalls) for which examples need
`root`, an unlocked desktop keyring, or manual `NOPASSWD` `sudo`.

#### Desktop Keyring Credentials

Use this repository file when you would rather keep repository URLs and passwords inside an unlocked `Linux` desktop
Secret Service keyring instead of a plain-text `.env.restic.<env>` file. Because headless `systemd-system` and `root`
services cannot reach a user keyring session, stick to `SCHED_BACKEND="systemd-user"` or an interactive desktop
terminal; on headless servers, use `chmod 600` files, an encrypted secrets store such as
[`sops`](https://github.com/getsops/sops) or `git-crypt`, or service-manager credentials such as `systemd`
`LoadCredential` referenced via `RESTIC_PASSWORD_FILE` instead.

- [`.env.restic.keyring`](docs/examples/recipes/.env.restic.keyring) - Reads repository URLs and passwords via
  [`secret-tool`](https://gitlab.gnome.org/GNOME/libsecret), deriving the lookup name automatically from the
  `.env.restic.<env>` filename suffix using preloaded `restic-fleet::*` helpers. For ad-hoc interactive commands, run
  them through `restic-fleet exec`, for example `restic-fleet exec primary -- restic snapshots` or by passing the env
  file path directly.

#### Live Host PostgreSQL Backups

> [!CAUTION]
> Never back up live [PostgreSQL](https://www.postgresql.org/) data directories such as `/var/lib/postgresql` while the
> server is running, because copying active files in place can leave an unrecoverable cluster.

These host recipes run logical dumps using `sudo -u postgres` for local socket peer authentication, either
interactively with `sudo` or unattended under `root` services without `NoNewPrivileges=yes`. To drop `sudo`
entirely, run the service as `User=postgres` or use `PGHOST`, `PGUSER`, and `PGPASSFILE`.

- [`.conf.backup.postgres`](docs/examples/recipes/.conf.backup.postgres) - Writes a staged full-cluster `pg_dumpall`
  dump to a private temporary folder; works on any Restic version.
- [`.conf.backup.postgres-per-db`](docs/examples/recipes/.conf.backup.postgres-per-db) - Stages `globals.sql` from
  `pg_dumpall --globals-only` plus one plain SQL dump per database for selective restores and better Restic block
  deduplication across snapshots.
- [`.conf.backup.postgres-stream`](docs/examples/recipes/.conf.backup.postgres-stream) - Streams the cluster dump
  directly into Restic 0.17+ with zero local staging disk via `--stdin-from-command`, as described in Restic's
  [Reading data from stdin](https://restic.readthedocs.io/en/stable/040_backup.html#reading-data-from-stdin) guide.

#### Live Containerized PostgreSQL Backups

When [PostgreSQL](https://www.postgresql.org/) runs inside [Podman](https://podman.io/) or
[Docker](https://www.docker.com/), these recipes run dumps from outside the container as the container owner with no
`sudo`. Use `systemd-user` with lingering enabled for rootless `Podman`, or `root` and `systemd-system` for rootful
`Podman` or `Docker`.

- [`.conf.backup.postgres-podman`](docs/examples/recipes/.conf.backup.postgres-podman) - Stages `globals.sql` plus
  plain SQL dumps for an explicit list of databases so you control exactly what is backed up.
- [`.conf.backup.postgres-podman-auto`](docs/examples/recipes/.conf.backup.postgres-podman-auto) - Queries `psql`
  dynamically to discover and stage every non-template database without updating the list as databases come and go.
- [`.conf.backup.postgres-podman-stream`](docs/examples/recipes/.conf.backup.postgres-podman-stream) - Streams the
  cluster dump straight into Restic 0.17+ via `--stdin-from-command` with zero local staging disk.

#### Remote OpenWrt Router Backups

Routers rarely have enough storage or CPU to host a backup client directly. These recipes pull configuration archives
from [OpenWrt](https://openwrt.org/) routers remotely from a `Linux`, `macOS`, or NAS backup host, so nothing extra
needs to run `restic` on the router itself.

- [`.conf.backup.openwrt`](docs/examples/recipes/.conf.backup.openwrt) - Pulls an archive over
  [`SSH`](https://www.openssh.com/) via `sysupgrade -b -` along with OpenWrt release metadata and installed package
  lists for rebuilding after a fresh firmware flash. Runs unattended anywhere a passwordless `SSH` key is configured.
- [`.conf.backup.openwrt-luci`](docs/examples/recipes/.conf.backup.openwrt-luci) - Streams backups over `HTTPS`
  through OpenWrt's [LuCI](https://openwrt.org/docs/guide-user/luci/start) web interface using Restic 0.17+
  `--stdin-from-command` without temporary archive files, using only a private, exit-cleaned session cookie file.
  Reads credentials from the desktop keyring via `secret-tool` under `systemd-user` or an interactive desktop terminal,
  and optionally queries `luci-mod-rpc` for firmware version tags.

#### Privileged System Directory Backups

System folders such as `/root`, `/opt`, and `/etc` require elevated read permissions, yet running `sudo restic-fleet`
directly shifts `HOME` to `/root`, drops desktop keyring sessions, runs config shell code as `root`, and leaves
root-owned logs and locks behind. This manual recipe keeps the wrapper unprivileged and elevates only the `restic`
command.

- [`.conf.backup.system`](docs/examples/recipes/.conf.backup.system) - Runs from a regular user account using scoped
  `sudo --preserve-env=...`, and documents `env_reset` variable preservation, `$HOME` scoping for
  `restic-fleet::backup::preview --sudo --home /root`, and separate cache ownership pitfalls.

## Supported Platforms and Prerequisites

Every platform runs the exact same `restic-fleet` binary and hands scheduling off to its native service manager or task
scheduler:

| Platform         | Scheduler Mode                 | Where Schedules Live                             | Key Differences                                                                                                |
| :--------------- | :----------------------------- | :----------------------------------------------- | :------------------------------------------------------------------------------------------------------------- |
| `Linux` desktop  | `SCHED_BACKEND=systemd-user`   | `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user` | Unprivileged, catches up after sleep, optional suspend inhibition                                              |
| `Linux` server   | `SCHED_BACKEND=systemd-system` | `/etc/systemd/system`                            | `systemd` 245+ timers, randomized delays, mount checks, automatic `SELinux` relabeling                         |
| `Synology DSM 7` | `SCHED_BACKEND=systemd-219`    | `/etc/systemd/system`                            | `systemd` 219 with random `shuf` delays; DSM paths stay ahead of `/opt/bin`                                    |
| `Synology DSM 6` | DSM Task Scheduler             | DSM Control Panel                                | Untested; CLI only on `Bash` 4.3, no `restic-fleet units`; DSM paths stay ahead of `/opt/bin`                  |
| `macOS` server   | `SCHED_BACKEND=launchd-daemon` | `/Library/LaunchDaemons`                         | Runs logged out, Homebrew `Bash` 4.1+, optional [`gzip`](https://www.gnu.org/software/gzip/) log rotation      |
| `macOS` desktop  | `SCHED_BACKEND=launchd-agent`  | `~/Library/LaunchAgents`                         | Runs as your user without `sudo`, uses Homebrew `Bash` 4.1+, optional log rotation                             |

### Required Tools

- **Core tools:** [`restic`](https://restic.net/) for backups, [`bash`](https://www.gnu.org/software/bash/) 4.1+ to run
  the scripts, [`make`](https://www.gnu.org/software/make/) 4+ to install files, [`jq`](https://jqlang.org/) to process
  `JSON` output, and [`flock`](https://man7.org/linux/man-pages/man1/flock.1.html) for local lock files; see
  [Optional Tools](#optional-tools) for conditional `gzip` log rotation.
- **Built-in OS tools:** `awk`, `date`, `find`, `id`, `mktemp`, `readlink`, `sort`, `tr`, and `wc`, plus `systemctl`
  on `Linux` and `Synology DSM 7`, `shuf` for `systemd-219` jitter, or `plutil` and `launchctl` on `macOS`.

> **Linux server:** Install `restic`, `bash` 4.1+, `make` 4+, `jq`, and `flock` with your distribution package manager.
> `systemd` 245+ is standard on current server distributions. On enforcing [SELinux](https://selinuxproject.github.io/)
> hosts, file labels are restored automatically during `make install` when `DESTDIR` is empty, so no manual step is
> needed.

> **Synology DSM:** Install `restic-go`, `jq`, `flock`, and `make` via [Entware](https://github.com/Entware/Entware),
> optionally using [SynoCommunity](https://synocommunity.com/) for `Restic` and `GNU Make` 4+, or stage the installation
> from another machine with `DESTDIR`. `Bash` 4.4 is built in on DSM 7 and `Bash` 4.3 on DSM 6; DSM 6 has no
> `systemctl`. See [Preparing Synology DSM](#preparing-synology-dsm).

> **macOS:** Install `restic`, `bash` 4.1+, `make` 4+, `flock`, and `jq` via [Homebrew](https://brew.sh/). See
> [Preparing macOS](#preparing-macos).

### Preparing Linux Servers

Install system-wide into `/usr/local` instead of `~/.local`, using `sudo` when your account cannot write to
`/usr/local`, and set `SCHED_CONFIG_DIR=/srv/app/restic` in `.conf.restic-fleet`. A complete starter lives under
[`docs/examples/fedora-server/`](docs/examples/fedora-server/):

```bash
sudo make install PREFIX=/usr/local
```

### Preparing macOS

Apple ships older versions of `Bash` and `GNU Make` and omits `restic`, `jq`, and `flock`. Install `restic`, `bash`,
`make`, `jq`, and `flock` with [Homebrew](https://brew.sh/). To avoid replacing Apple's built-in `make`, Homebrew
installs GNU Make 4+ under the name `gmake`, so run `gmake` instead of `make` during installation:

```bash
gmake install PREFIX="$HOME/.local"
```

Releases of `macOS` older than 12.3 also need [GNU Coreutils](https://www.gnu.org/software/coreutils/) for
`readlink -f`. For optional tools such as `gdate` and `timeout`, see [Optional Tools](#optional-tools); for a complete
starter configuration, see [`docs/examples/macos/`](docs/examples/macos/).

### Preparing Synology DSM

`Synology DSM` is designed as a lean storage system, so it omits `restic`, `jq`, `flock`, and a current `GNU Make` 4+.
DSM 7 already ships `Bash` 4.4 and DSM 6 ships `Bash` 4.3, so `Bash` is ready to use. To supply the missing tools -
especially `GNU Make` 4+ if you want to run `make install` directly on the NAS - pick one of these options:

- **[Entware](https://github.com/Entware/Entware):** A community package manager that installs Unix command-line tools
  under `/opt`, keeping them separate from Synology's system files. Follow the
  [Entware Synology installation guide](https://github.com/Entware/Entware/wiki/Install-on-Synology-NAS), then install
  `make`, `restic-go`, `jq`, and `flock` with `opkg`. Entware places GNU Make 4+ at `/opt/bin/make`, so run
  `/opt/bin/make install PREFIX=/usr/local`. On DSM 7, Synology's `Container Manager` may also use `/opt/containerd`,
  so follow the guide carefully before modifying `/opt`. When backups run, `restic-fleet` keeps native DSM paths ahead
  of `/opt/bin` so Entware utilities never override built-in DSM commands.
- **[SynoCommunity](https://synocommunity.com/):** Adds third-party packages straight into DSM Package Center, including
  [Restic](https://synocommunity.com/package/restic) and
  [SynoCli Development Tools](https://synocommunity.com/package/synocli-dev), which bundles `GNU Make` 4+. Because
  SynoCommunity does not provide standalone `jq` or `flock` packages, pair it with Entware for those two tools.
- **Stage files from another machine:** Because `restic-fleet` is pure shell scripts with nothing to compile, you do not
  need `make` on the NAS at all. On any `Linux` or `macOS` host with `GNU Make` 4+, run
  `make install PREFIX=/usr/local DESTDIR=/tmp/restic-stage` and copy the staged `/usr/local` files onto the NAS. You
  still need `restic`, `jq`, and `flock` installed on the NAS itself to run backups.

On DSM 6, support is untested on live hosts: skip `.conf.restic-fleet` and run `restic-fleet backup` with
`--config-dir` and `--instance`, plus maintenance commands such as `check`, `prune`, `copy`, and `stats` with
`--env-file` and `--from-env-file` for `copy`, directly from DSM Control Panel Task Scheduler. For a complete starter
configuration, see [`docs/examples/synology-dsm/`](docs/examples/synology-dsm/).

### Optional Tools

- **MQTT telemetry, alerts, and metered-connection checks:**
  [`mosquitto_pub`](https://mosquitto.org/man/mosquitto_pub-1.html) and
  [`mosquitto_sub`](https://mosquitto.org/man/mosquitto_sub-1.html) from [Eclipse Mosquitto](https://mosquitto.org/).
- **Cloud remotes and post-upload checks:** [`rclone`](https://rclone.org/).
- **Timeouts for `restic unlock` and non-GNU `date` parsing:** `timeout` wraps automatic `restic unlock` on `Linux` and
  `Synology DSM`, and is available via Homebrew [GNU Coreutils](https://www.gnu.org/software/coreutils/) on `macOS`.
  `gdate` from GNU Coreutils is a `date` fallback for `scheduler` text-mode parsing on non-GNU `date` environments;
  `doctor` checks `gdate` only on `macOS`, even though `scheduler` returns empty immediately on `darwin`.
- **Linux desktop sessions:** [`notify-send`](https://gitlab.gnome.org/GNOME/libnotify) for alerts,
  [`nm-online`](https://networkmanager.dev/docs/api/latest/nm-online.html) for network checks,
  [`gnome-session-inhibit`](https://gitlab.gnome.org/GNOME/gnome-session) to prevent sleep during backups, and
  [`secret-tool`](https://gitlab.gnome.org/GNOME/libsecret) for keyring lookups.
- **Synology alerts:** built-in `synologset1` and `synonotify`.
- **Log rotation and plist checks:** [`gzip`](https://www.gnu.org/software/gzip/) whenever `RESTIC_FLEET_LOG_DIR` is set
  on any platform, and [`xmllint`](https://gitlab.gnome.org/GNOME/libxml2) when validating `launchd` plists on hosts
  without `plutil`, such as `Linux`.

## Command, Exit Code, and Makefile Reference

### `restic-fleet` Subcommands

You can call any subcommand directly from your terminal for ad-hoc backups, diagnostics, scheduler management, or
Synology DSM 6 Task Scheduler entries:

| Command               | What It Does                                                                                                                                        | Primary Flags                                                                                                                                                                                                    |
| :-------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `restic-fleet backup` | Runs backup, diff, retention, post-upload verification via `REPO_POST_VERIFY_CMD`, and optional `--with-stats`                                      | `--env-file`, `--conf-file`, `--config-dir`, `--instance`, `--backup-conf-name`, `--prune-mode <forget\|forget-prune\|none>`, `--with-stats`, `-n`/`--dry-run`, `--disable-extension`, `--restic-verbose <1\|2>` |
| `restic-fleet stats`  | Collects repository size stats and discovers the next timer run                                                                                     | `--env-file`, `--backup-conf-name`, `--config-dir`, `--instance`, `--output <human\|json>`, `--disable-extension`                                                                                                |
| `restic-fleet check`  | Verifies repository integrity and samples stored data                                                                                               | `--env-file`, `--subset <size\|%\|none>`, `--output <human\|json>`, `--disable-extension`, `--restic-verbose <1\|2>`                                                                                             |
| `restic-fleet prune`  | Reclaims space from forgotten snapshots, with optional post-upload verification via `REPO_POST_VERIFY_CMD` and `--with-stats`                       | `--env-file`, `--with-stats`, `-n`/`--dry-run`, `--disable-extension`, `--restic-verbose <1\|2>`                                                                                                                 |
| `restic-fleet copy`   | Copies snapshots from a source repo env file to a target repo, with optional post-upload verification via `REPO_POST_VERIFY_CMD` and `--with-stats` | `--env-file`, `--from-env-file`, `--tag`, `--host`, `--with-stats`, `--disable-extension`, `--restic-verbose <1\|2>`                                                                                             |
| `restic-fleet exec`   | Sources an env file with helpers loaded and runs a command                                                                                          | `--env-file`, `--env <name\|path>`, `<env\|path>`, `--config-dir`, `-- <cmd> [args...]`                                                                                                                          |
| `restic-fleet doctor` | Checks self-contained core, extensions, `units`, tools, and config                                                                                  | `--config <path>`                                                                                                                                                                                                |
| `restic-fleet units`  | Renders, validates, installs, and manages scheduler units                                                                                           | `render`, `install`, `uninstall`, `enable`, `disable`, `status`, `check`, `--config`, `--workdir`, `--prefix`, `--destdir`, `--output-dir`, `--output <human\|json>`                                             |
| `restic-fleet help`   | Lists commands and installed extensions, or prints command usage and extension vars                                                                 | `<command>`, `<extension>`                                                                                                                                                                                       |

Common flags across `backup`, `stats`, `check`, `prune`, `copy`, `exec`, and `units` are `-q`/`--quiet`,
`-v`/`--verbose`, and `-h`/`--help`; top-level `restic-fleet` also accepts `-V`/`--version`. After the `doctor`
subcommand, only `--config` and `-h`/`--help` are accepted; `-q`/`--quiet` before `doctor` hides `Warning:` lines and
omits file and directory permission warnings from `Doctor summary:` while still counting optional-tool and dynamic
`SCHED_CONFIG_DIR` warnings, and `-v`/`--verbose` produces no extra output.

> [!TIP]
> Because `restic-fleet exec` runs any arbitrary command after loading the environment, include `restic` itself after
> `--`, for example `restic-fleet exec primary -- restic snapshots --no-lock` rather than `-- --no-lock snapshots`.

`restic-fleet exec` enforces permission, binary, and locked `git-crypt` checks, keeps `MQTT_PASSWORD` unexported,
preloads `restic-fleet::*` helpers, and scopes top-level `local` variables. For dynamic `.env.*` files, start with a
`declare -F` guard like [`.env.restic.keyring`](docs/examples/recipes/.env.restic.keyring). See
[Reviewing Snapshots and Restoring Files with exec](#reviewing-snapshots-and-restoring-files-with-exec) and
[How Config and Env Files Are Sourced](#how-config-and-env-files-are-sourced).

#### Quick Start Defaults and Alternative Flags

When you omit directory or manifest flags, `restic-fleet` checks `RESTIC_FLEET_CONFIG_DIR` for `backup` and `stats`
with `--instance` or `exec` with bare env names, and checks `RESTIC_FLEET_CONFIG` for `doctor` and `units`, before
falling back to `${XDG_CONFIG_HOME:-$HOME/.config}/restic-fleet` and then `/etc/restic-fleet` - or to
`.conf.restic-fleet` inside those two directories for `doctor` and `units`:

- **`--instance` on `backup` and `stats`:** Resolves the default configuration folder automatically. Use
  `--config-dir <dir> --instance <conf>-<env>` when configs live elsewhere. In explicit mode, `backup` takes
  `--env-file` plus `--conf-file`, whereas `stats` takes `--env-file` with optional `--backup-conf-name <name>` and
  rejects `--conf-file`.
- **`check`, `prune`, and `copy`:** Require `--env-file`, plus `--from-env-file` on `copy` for the source repository,
  and reject `--config-dir` and `--instance`.
- **`exec`:** Accepts `--env-file`, `--env <name|path>`, or a positional `<env|path>`. `--config-dir` is allowed only
  for bare env names and is rejected with `--env-file` or a path containing `/`. Without `--config-dir`, a bare
  `<target>` matching a regular file in the current directory is used before searching `RESTIC_FLEET_CONFIG_DIR` or
  default config directories.
- **`units` flag defaults:** `--config` checks the default `.conf.restic-fleet` path automatically, `--workdir`
  defaults to the current directory and is only needed for relative manifest paths, and `--prefix` defaults to
  `/usr/local`, which is why user installs under `$HOME/.local` pass `--prefix "$HOME/.local"`.
- **`backup` output and `--dry-run`:** The `[+]` and `[-]` preview dims excluded lines with ANSI styling on
  interactive terminals unless `NO_COLOR` is set, and prefixes them with `<7>` under `journald`. Snapshot comparison
  is skipped until at least two snapshots exist, and `forget --dry-run` only previews against existing snapshots
  because no new snapshot is created. Exit code `0` means every enabled step succeeded.
- **Machine-readable output:** Pass `--output=json` to `restic-fleet stats` for compact verbatim upstream `restic`
  `JSON`, to `restic-fleet check` for the compact upstream `summary` object enriched with `last_checked`, or to
  `restic-fleet units` for a compact `restic-fleet` `JSON` envelope rather than upstream `restic` `JSON`. `MQTT`
  telemetry, state, and alert payloads stay compact `JSON`, while `Home Assistant` `.../config` discovery payloads are
  pretty-printed `jq -n` `JSON`.

```bash
# Explicit paths when files live outside the default configuration folder: preview first.
restic-fleet backup \
    --env-file ~/.config/restic-fleet/.env.restic.primary \
    --conf-file ~/.config/restic-fleet/.conf.backup.home \
    --dry-run
```

Once the preview looks right, run the live backup:

```bash
restic-fleet backup \
    --env-file ~/.config/restic-fleet/.env.restic.primary \
    --conf-file ~/.config/restic-fleet/.conf.backup.home
```

#### Debugging a Single Run

Two CLI-only flags help troubleshoot one command without editing configuration files. Neither flag has a short alias,
config key, or environment variable:

- **`--disable-extension <name|all>`** on `backup`, `stats`, `check`, `prune`, and `copy`: Repeatable flag that skips
  one named extension or `all` extensions for core-only execution. Prints a warning on `stderr` unless `-q` is set when
  `all` is specified or the named extension was enabled. On linked `stats` runs with `RESTIC_FLEET_CONF_NAME`
  non-empty, `--disable-extension scheduler` also warns on `stderr` unless `-q` is set even if `scheduler.sh` is not
  installed on disk. Inactive extension names otherwise log only under `--verbose`.
- **`--restic-verbose <1|2>`** or **`--restic-verbose=<1|2>`** on `backup`, `check`, `prune`, and `copy`: Passes
  `--verbose=<1|2>` to `restic`; live `backup` forwards it only to `restic backup --json`, while `backup --dry-run`
  also forwards it to opted-in `forget --dry-run` and `forget --prune --dry-run` previews. `backup` streams formatted
  `verbose_status` lines to `stderr` with CR and LF escaped as `\r` and `\n`, and `check` streams non-`summary` lines
  to `stderr`, while `stdout`, `JSON` output, and `MQTT` payloads stay unchanged. Under `-q`, `stderr` streaming is
  suppressed on live `backup` and `check`, while `backup --dry-run`, `prune`, and `copy` redirect `stdout` only.

Preview dry-run backups with verbose output or disabled extensions:

```bash
restic-fleet backup --instance home-primary -n -v --restic-verbose 2
restic-fleet backup --instance home-primary -n -v --disable-extension nm-online
restic-fleet backup --instance home-primary -n -v --disable-extension all --restic-verbose=2
```

Run a live repository check with extensions disabled and verbose JSON output:

```bash
restic-fleet check \
    --env-file ~/.config/restic-fleet/.env.restic.primary \
    --disable-extension all \
    --restic-verbose 2 \
    --output json
```

> [!TIP]
> See [Logging & Verbosity](docs/configuration.md#logging--verbosity) for why healthy `restic check --json` runs print
> no extra verbose lines, and [JSON Output Schemas](docs/json-schemas.md) for why `stats` and `check` pass upstream
> `restic` `JSON` through directly without a wrapper envelope.

### Exit Codes

Every command returns consistent exit codes so schedulers, wrapper scripts, and alerting tools know what happened.
Codes `3` and `11` come straight from `restic`; see Restic's official
[Exit codes](https://restic.readthedocs.io/en/stable/075_scripting.html#exit-codes) guide for the full upstream list.
State labels such as `Idle`, `Partial`, `Skipped`, and `Running` apply when `Home Assistant` `MQTT` monitoring is turned
on:

| Exit Code      | Meaning                             | What `restic-fleet` Does                                                                                                                                                                                                                                                                                                                                                              |
| :------------- | :---------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `0`            | Success                             | Command and enabled follow-up steps succeeded; sets `Idle` on `backup`, `check`, `prune`, and `stats` since `copy` emits no `MQTT` state                                                                                                                                                                                                                                              |
| `1`            | Setup, validation, or check error   | Fails on bad flags, unsafe permissions, binary or locked `git-crypt` files, missing tools, bad `JSON`, or check errors                                                                                                                                                                                                                                                                |
| `3`            | Partial backup from `restic backup` | Some files were unreadable; live runs finish cleanup and stats, set `Partial`, and warn; `--dry-run` runs opted-in `forget --dry-run` or `forget --prune --dry-run` and exits `3` without emitting `Partial`; fatal on follow-up steps                                                                                                                                                |
| `11`           | Repository locked by another host   | Waited through `--retry-lock` and skips `restic unlock`; `backup` fails including `forget` and `forget --prune` via its `fail` policy; `copy` sends an `err` alert without `MQTT` `Failure` state; `check` and `prune` skip; `post-verify` and `--with-stats` follow-ups pass `--reason` to report `Failure` on `backup` and `prune` and send a reason-specific `err` alert on `copy` |
| `143`          | Stop request via `SIGTERM`          | Sent by `systemctl stop` or shutdown; unlocks if active on locking agents since `stats` runs with `--no-lock`, cleans temp files, reverts `Running` to `Idle` only when `Running` was emitted, excluding `copy`, and warns; pre-flight `SIGTERM` warns on `backup` and alerts `err` on `check`, `prune`, `stats`, and `copy`                                                          |
| Other non-zero | Any other upstream or hook failure  | Passes through the exact code from `restic`, a pre-flight or post-verify hook, `MQTT` publish, or `stats` refresh; also `127` for missing `exec` commands, `130` for `SIGINT`, and `129` for `SIGHUP`                                                                                                                                                                                 |

### Common `Makefile` Targets

Use `make` from your `restic-fleet` checkout to install or remove files:

| `Makefile` Target     | Action                                                                                          |
| :-------------------- | :---------------------------------------------------------------------------------------------- |
| `install`             | Install core, selected `EXTENSIONS`, selected `COMMANDS`, and `COMPLETIONS`, all by default     |
| `install-core`        | Install only the standalone `restic-fleet` binary into `PREFIX/bin`                             |
| `install-extensions`  | Install selected `EXTENSIONS` into `PREFIX/lib/restic-fleet/extensions`                         |
| `install-commands`    | Install selected `COMMANDS` such as `units` into `PREFIX/lib/restic-fleet/commands`             |
| `install-completions` | Install selected `COMPLETIONS`, default `bash zsh fish`, into `DATADIR`, default `PREFIX/share` |
| `uninstall`           | Remove binary, all shipped extensions, commands, completions, and empty dirs                    |
| `help`                | Print a grouped summary of available `Makefile` targets                                         |

Defaults are `PREFIX ?= /usr/local`, `DATADIR ?= $(PREFIX)/share`,
`EXTENSIONS ?= hooks mqtt nm-online notify scheduler`, `COMMANDS ?= units`, and `COMPLETIONS ?= bash zsh fish`.
Unlike the `install-*` targets, `make uninstall` removes all shipped extensions, commands, and completions rather than
filtering by `EXTENSIONS`, `COMMANDS`, or `COMPLETIONS`. For development, testing, linting, and PII-check targets,
see the [Development Guide](docs/development.md).

`Makefile` manages file installation and removal; scheduler lifecycle actions run through `restic-fleet units`.
`restic-fleet doctor` reports the core runtime as self-contained and lists optional extensions, the `units` command,
and shell completions as installed or absent without failing when unused; it checks `restic`, `jq`, `flock`, `awk`, and
`date`, not `make`, `readlink`, or `gzip`. It exits `1` when `Bash` is older than `4.1`, required tools are missing, or
`--config` and `.env.*` files inside `SCHED_CONFIG_DIR` fail binary-file, readability, ownership, or world-writable
checks; it skips `*.example` files and also scans `.conf.backup.*` alongside `.env.*` for missing enabled extensions
and extension-inspection failures. When `units` runs, it loads `commands/units/manage.sh` in a subshell so it can reuse
loaded core helpers directly while isolating traps, globals, and exit codes.

> [!WARNING]
> When removing an installation that manages live schedules, run `restic-fleet units uninstall` with your manifest
> options before running `make uninstall` so managed units are disabled and removed first.

## How Config and Env Files Are Sourced

Configuration files in `restic-fleet` are executable `Bash` fragments rather than static `KEY=VALUE` text. That lets
you fetch secrets from a desktop keyring, query a router API, or build `BACKUP_ARGS_*` arrays dynamically without extra
scripts. At the same time, sourcing shell files carelessly leaks temporary credentials, breaks error paths, and fails
when users try `source` in a terminal. The two topics below explain how `restic-fleet` avoids manual cleanup internally
and why ad-hoc commands should always go through `restic-fleet exec`.

### Repository Files, Backup Helpers, and Manual Control

If you prefer copying the complete `Fedora` desktop starter instead of creating each Quick Start file by hand, copy
[`docs/examples/fedora-desktop/.env.restic.primary`](docs/examples/fedora-desktop/.env.restic.primary),
[`docs/examples/fedora-desktop/lst.exclude.home`](docs/examples/fedora-desktop/lst.exclude.home), and
[`docs/examples/fedora-desktop/.conf.backup.home`](docs/examples/fedora-desktop/.conf.backup.home) into
`~/.config/restic-fleet/` and edit the repository URL and password in place.

- **Permission checks:** Every `restic-fleet` command that loads a config file, which excludes `help`, checks ownership
  and permissions before sourcing it; it refuses files and parent or resolved directories not owned by the current user
  or `root`, refuses world-writable files or directories, warns on group-writable files or directories, and warns when
  a secret file is readable by group or others.
- **Repository initialization:** Passing `-r` to `restic init` prompts for the password interactively without
  exporting credentials via `set -a`; see
  [Why You Cannot `source` Env Files Directly](#why-you-cannot-source-env-files-directly). Restic's
  [Preparing a new repository](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html) guide covers URL
  formats for SFTP, S3, Backblaze B2, REST servers, and [`rclone`](https://rclone.org/) remotes, and
  [Excluding files](https://restic.readthedocs.io/en/stable/040_backup.html#excluding-files) documents the full exclude
  pattern syntax.
- **Built-in backup helpers:** The three `restic-fleet::backup::*` calls in `.conf.backup.home` run with no extra
  `source` line. They tag snapshots with your operating system, print a sorted `[+]` and `[-]` preview of top-level
  folders, and populate the `BACKUP_ARGS_*` `Bash` indexed arrays so paths containing spaces stay intact with default
  `--keep-tag keep`, `--keep-last 10`, `7` daily, `4` weekly, `12` monthly, and `5` yearly retention rules.
- **Opt-in retention:** `BACKUP_PRUNE_MODE` defaults to `none` so backups never delete snapshots unexpectedly. Opt in
  to `forget` on shared repositories, or `forget-prune` only on dedicated single-host repositories.
- **Optional lint pragma and manual control:** Line 1's `# shellcheck` pragma supports standalone config linting; see
  the [Development Guide](docs/development.md). To take full manual control, skip the helper calls and assign
  `BACKUP_ARGS_BACKUP`, `BACKUP_ARGS_COMPARE`, `BACKUP_ARGS_FORGET`, and `BACKUP_ARGS_STATS` directly; both styles are
  shown in the [Configuration Reference](docs/configuration.md#built-in-backup-helpers).

### How Function-Scoped Sourcing Avoids Manual Cleanup

You do not need to wrap `.env.restic.<env>` or `.conf.backup.<conf>` files in a helper function. Internally, both
`restic-fleet::common::source-env-file` and `_config::source_conf_file` in `src/bin/restic-fleet` delegate to
`_common::source_file`, a one-line function that declares zero named `local` variables of its own and runs
`source "$1"`.

That single design choice solves three shell scripting problems at once:

- **Automatic cleanup on every exit path:** Every top-level `local` variable in your config belongs to the
  `_common::source_file` call frame. When the file finishes normally or exits early with `return 1`, `Bash` discards
  that frame and frees temporary tokens, plaintext passwords, and scratch arrays automatically.
- **No shadowing of loader state:** Because `_common::source_file` declares zero named locals, even common variable
  names such as `local file` or `local _file` inside your config cannot overwrite variables inside the loader functions
  that called it.
- **Clean separation between scratch values and output settings:** Variables assigned without `local` stay visible to
  `restic-fleet` after sourcing. For `.conf.backup.*`, `set -a` remains off so shell-only values like
  `BACKUP_ARGS_BACKUP` never export to child processes. For `.env.restic.*` and `REPO_MQTT_ENV_FILE`, `set -a` stays off
  while the file runs so top-level `local` variables stay private even from helper commands inside that file; once
  sourcing finishes, newly assigned or modified non-local scalar variables are exported for `restic`, while
  `MQTT_PASSWORD` remains unexported with `export -n`. `copy` sources `--from-env-file` in its own zero-local subshell
  that runs `assert-not-binary` and `check-file-perms`, unsets `MQTT_PASSWORD`, and returns only the five `RESTIC_*`
  fields over NUL-framed IPC without forcing `set +a`.

For a full runnable example using top-level `local` variables across multiple keyring lookups and HTTP calls, see
[`docs/examples/recipes/.conf.backup.openwrt-luci`](docs/examples/recipes/.conf.backup.openwrt-luci) and
[`docs/examples/recipes/.env.restic.keyring`](docs/examples/recipes/.env.restic.keyring).

Keep two rules in mind when writing top-level `local` variables:

- Never mark settings that `restic-fleet` reads after sourcing, such as `RESTIC_REPOSITORY`, `REPO_*`, or
  `BACKUP_ARGS_*`, as `local`, because they disappear as soon as `_common::source_file` returns.
- Remember that `Bash` uses dynamic scoping, so a `local` declared in a config remains readable by helper functions
  called from that config until the file returns.

If you lint config files standalone, see [Standalone Config Linting](docs/development.md#standalone-config-linting).

### Why You Cannot `source` Env Files Directly

Do not run `source ~/.config/restic-fleet/.env.restic.primary` directly in an interactive terminal or a standalone
script. Even when you only want to run `restic snapshots` by hand, sourcing an environment file directly bypasses the
runtime contract that `restic-fleet` provides:

- **Top-level `local` fails outside a function:** Interactive shells execute at file top level, not inside
  `_common::source_file`, so `Bash` aborts immediately with `local: can only be used in a function`.
- **Preloaded helpers are missing:** Functions such as `restic-fleet::common::require-cmd` and
  `restic-fleet::config::derive-env-name` exist only when `restic-fleet` loads the file, so direct sourcing fails with
  `command not found`.
- **Safety checks and secret isolation are skipped:** Even on a plain-variable file with zero `local` declarations or
  helper calls, direct `source` skips binary-file detection, file-permission checks, and `export -n` on
  `MQTT_PASSWORD`. Wrapping `source` in `set -a` and `set +a` leaks every sourced variable to later commands in your
  terminal session, because `set +a` does not un-export variables that were already exported.

Always run ad-hoc commands through `restic-fleet exec`, which resolves either an environment name or an explicit file
path, enforces binary-file and permission checks, preloads `restic-fleet::*` helpers, sources the file inside
`_common::source_file`, and keeps `MQTT_PASSWORD` unexported:

```bash
# Wrong: fails on top-level local or preloaded helpers, and skips safety checks.
source ~/.config/restic-fleet/.env.restic.primary
restic snapshots

# Right: load by environment name inside your default config directory.
restic-fleet exec primary -- restic snapshots

# Right: load by explicit file path from any directory.
restic-fleet exec ~/.config/restic-fleet/.env.restic.primary -- restic snapshots --no-lock
```

To fail fast with a clear message if someone accidentally runs `source` on a dynamic `.env.restic.*` file, place this
`declare -F` guard near the top of the file, right after any header comments, as used in
[`docs/examples/recipes/.env.restic.keyring`](docs/examples/recipes/.env.restic.keyring):

```bash
if ! declare -F restic-fleet::config::derive-env-name >/dev/null 2>&1; then
    printf 'ERROR: Run via restic-fleet (for example: restic-fleet exec %s -- restic snapshots).\n' \
        "${BASH_SOURCE[0]}" >&2
    return 1
fi
```

For everyday examples of listing snapshots, mounting a repository read-only, and restoring files with
`restic-fleet exec`, see
[Reviewing Snapshots and Restoring Files with exec](#reviewing-snapshots-and-restoring-files-with-exec).

## Reference Guides

When you are ready to dig deeper into internals or look up every variable, these guides cover the details:

- [Architecture](docs/architecture.md) - module boundaries, variable prefix namespaces, two-tier locking and exit-code
  handling, secret isolation boundaries, unit rendering pipeline, and `Home Assistant` `MQTT` telemetry flow.
- [Configuration Reference](docs/configuration.md) - full variable tables for `.env.restic.<env>`, `.env.mqtt.<env>`,
  `.conf.backup.<conf>`, `.conf.restic-fleet`, and `RESTIC_FLEET_*` runtime context, plus built-in backup
  helpers, permission checks, hooks, notifications, and the `Home Assistant` `MQTT` discovery contract.
- [JSON Output Schemas](docs/json-schemas.md) - exact payload schemas for `Home Assistant` `MQTT` discovery and
  telemetry, internal lifecycle events, `synonotify` alerts, `--output json` output, and live backup stream filtering.
- [Scheduler & Manifest Guide](docs/schedulers.md) - `.conf.restic-fleet` directives, `restic-fleet::job::*` flags,
  cache isolation, hardening and priority presets, dialect notes, `DESTDIR` staging, and staggered multi-host layouts.
- [Development Guide](docs/development.md) - verification `Makefile` targets, pinned local test and AST tools,
  standalone config linting, and CI checks.
- [Official Restic Documentation](https://restic.readthedocs.io/en/stable/) - upstream guides for repository backends,
  exclude rules, retention policies in
  [Removing backup snapshots](https://restic.readthedocs.io/en/stable/060_forget.html), integrity checks and copies in
  [Working with repositories](https://restic.readthedocs.io/en/stable/045_working_with_repos.html), and restores.
- [Backlog](docs/TODO.md) and [Changelog](CHANGELOG.md).

## Related Repositories

If your home network uses an LTE modem for internet failover,
[`netgear-lte2mqtt`](https://github.com/obatiuk/netgear-lte2mqtt) publishes live uplink status to an `MQTT` broker.
Pair it with the `mqtt` extension by setting `MQTT_PREFLIGHT_TOPIC` and `MQTT_PREFLIGHT_CMD` in `.env.mqtt.<env>` plus
`REPO_PREFLIGHT_MQTT="true"` in cloud repository files, and offsite cloud uploads pause automatically on metered
cellular data while local LAN backups carry on uninterrupted. See [Built-In Extensions](#built-in-extensions) or run
`restic-fleet help mqtt` for all uplink-check variables.

## Additional Runtime Tools

Standard built-in utilities such as `awk`, `chmod`, `cp`, `date`, `find`, `mkdir`, `printenv`, `readlink`, `sort`,
`umount`, `systemctl`, `launchctl`, `plutil`, `synoconfbkp`, `synologset1`, and `synonotify` ship with the operating
systems or suites already linked earlier in this guide.

## License

[MIT](LICENSE)
