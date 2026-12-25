# `restic-fleet` Agent Rules

Visibility: public

## Pre-Change & Pre-Commit Verification Gate

Before finishing any change or committing, run these read-only checks from the repository root:

- `make check` (`shellcheck`, `shfmt -d`, `build/check-pii.sh`, and `tests/test_*.bats`)
- `make -pq >/dev/null` and `make -nB check` after any `Makefile` edit
- `wc -c AGENTS.md` after any `AGENTS.md` edit (keep strictly under `8 KB`)

## Project-Wide Rules

- **Strict Public Zero-PII**: This repository is public under `MIT`. Never commit personal home directory paths, real
  usernames, real emails, private domains (`*.lan`, `*.home.arpa`, `*.internal`), `RFC 1918` `IP`s, internal hostnames,
  private `CA` paths, or real/partially-redacted secrets. Use `~/` / `$HOME/`, `RFC 2606` domains (`example.com`,
  `example.org`, `example.net`), and synthetic fixtures (`alice`, `myhost`) only.
- **Opt-In Integrations Only**: `MQTT` / `Home Assistant` discovery, desktop notifications, `Synology` notifications,
  session inhibition, network online checks, and post-upload verification hooks must stay disabled or generic by
  default and activate solely through user configuration.
- **Opt-In Retention Only**: `BACKUP_PRUNE_MODE` defaults to `none` across runtime, shipped examples, and Quick Start
  docs; `restic-fleet backup` must never run `forget` or `prune` unless explicitly opted in.
- **Cross-Platform Portability**: Support `Linux` (`systemd` system and `--user`), `Synology DSM 7` (`systemd 219`) and
  `DSM 6` (`Bash 4.1+` agents via Task Scheduler, native OS paths ahead of `/opt/bin`), and `macOS` (`launchd` with
  `Bash 4.1+` re-exec). Avoid `envsubst` and GNU-only `sed`/`awk` extensions; render `__TOKEN__` templates through
  `src/lib/commands/units/render-template.awk` (`POSIX` `awk`).
- **Safe Command & Lock Handling**: Keep `BACKUP_ARGS_*` and `REPO_ARGS_*` as `Bash` indexed arrays and split
  `REPO_RESTIC_CMD` into an array before invoking `restic`. Never run `restic unlock` on `exit 11` (lock held by
  another host), and stream-filter or buffer `restic` JSON output before publishing to `MQTT`.
- **Backward-Compatible Telemetry Contract**: Preserve `Home Assistant` `MQTT` topic paths
  (`homeassistant/device/restic-backup-*/{config,state,stats,next_start}` and
  `homeassistant/device/restic-repo-*/{stats,state}`) and `device.name` format (`Restic Backup: <conf>/<env>@<host>`).
- **Isolated Tests & Small Slices**: Keep unit tests under `tests/test_*.bats` strictly isolated with stubbed `PATH`
  mocks (zero `root`, network, wall-clock sleeps, or host configs). Never write meta-tests for `Makefile` or docs.
  Checkpoint verified slices of `<= 3` production files.
- **Install Outside Git Trees**: Install binaries and libraries into `$(PREFIX)` (`/usr/local` or `~/.local`) with
  `DESTDIR` support; never write generated artifacts into consumer Git working trees.
- **AST-First Search & Refactoring**: Use `build/shell-ast.sh` (`symbols`, `calls`, `summary`, `diff`, `json`) and
  `.tools/bin/ast-grep` (`sgconfig.yml`, `--lang bash`) for shell symbol lookup, call-site searches, and pure-refactor
  drift checks; reserve `rg`/`grep` for prose, comments, and config keys. Pair touched scripts with `bash -n`,
  `shellcheck -x -f json` (or `make lint`), and `make fmt-check`. Keep temp AST drift scripts outside `tests/`.

## Documentation Map

| File                                           | Read when                                                                                                                  |
| :--------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------- |
| [README.md](README.md)                         | Reviewing public overview, Quick Start, platform matrix, CLI summary, or `Makefile` targets.                               |
| [docs/architecture.md](docs/architecture.md)   | Understanding module boundaries, config prefix namespaces, locking/exit state machine, secret isolation, or unit pipeline. |
| [docs/configuration.md](docs/configuration.md) | Editing `.env.restic.<env>`, `.env.mqtt`, or `.conf.backup.<conf>` layering, built-in helpers, hooks, or `MQTT`.           |
| [docs/schedulers.md](docs/schedulers.md)       | Editing `.conf.restic-fleet` manifests, `restic-fleet::job::*` DSL, templates, or scheduler dialects.                      |
| [docs/examples/](docs/examples/)               | Updating runnable Zero-PII starter configs and recipes for `fedora-server`, `fedora-desktop`, `synology-dsm`, or `macos`.  |
| [Makefile](Makefile)                           | Modifying install, scheduler-unit, or verification targets (`# makefile-profile: app`, `GNU Make 4+`).                     |
| [CHANGELOG.md](CHANGELOG.md)                   | Recording completed user-visible changes under `## dev` before a commit checkpoint.                                        |
| [docs/TODO.md](docs/TODO.md)                   | Checking deferred post-`v0.0.1` backlog items or retiring completed tasks.                                                 |
| [LICENSE](LICENSE)                             | Checking open-source licensing terms (`MIT`).                                                                              |

## Knowledge Routing

| Kind of knowledge                    | Destination                                          |
| :----------------------------------- | :--------------------------------------------------- |
| Mechanical lint, format, or PII rule | `.editorconfig`, `Makefile`, or `build/check-pii.sh` |
| Repo-wide invariant (`<= 2` lines)   | `AGENTS.md`                                          |
| Deferred post-`v0.0.1` backlog       | `docs/TODO.md`                                       |
| User-visible completed work          | `CHANGELOG.md` (`## dev`)                            |
| Architecture and migration specs     | Per-project brain (`~/.agents/brain/restic-fleet/`)  |
