# Development Guide

Read when: running repository lint, formatting, PII, or unit-test checks, bootstrapping pinned local development tools,
inspecting or refactoring shell code with AST tools, or reviewing the CI pipeline.

Runtime installation and day-to-day usage live in [README.md](../README.md). Module boundaries, locking, secret
isolation, and the scheduler pipeline live in [Architecture](architecture.md).

## Development Prerequisites

These tools are used only for repository development, testing, and CI; end users do not need them to run backups:

| Tool                                                               | Purpose                                                                 |
| :----------------------------------------------------------------- | :---------------------------------------------------------------------- |
| [`ShellCheck`](https://www.shellcheck.net/)                        | Static analysis for shell scripts and example configs (`make lint`)     |
| [`shfmt`](https://github.com/mvdan/sh)                             | Formatting check (`make fmt-check`) and AST JSON export for shell tools |
| [Bats](https://github.com/bats-core/bats-core)                     | Isolated unit-test runner under `tests/test_*.bats` (`make test`)       |
| [`ast-grep`](https://ast-grep.github.io/)                          | Structural search and rewrite tool using `sgconfig.yml`                 |
| [`jq`](https://jqlang.org/)                                        | JSON parsing inside `build/shell-ast.sh` and unit tests                 |
| [GNU `parallel`](https://www.gnu.org/software/parallel/) or `rush` | Optional parallel execution for `make test` when `flock`/`shlock` exist |
| [`xmllint`](https://gitlab.gnome.org/GNOME/libxml2)                | `launchd` plist validation on `Linux` CI runners (`libxml2-utils`)      |

`bash` 4.1+, `GNU Make` 4+, `flock`, and `jq` are also needed when running tests (`restic` is stubbed via `PATH` mocks).

## Bootstrapping Pinned Local Tools

The repository pins exact versions of Bats and `ast-grep` with SHA-256 verification and installs them under `.tools/`
(outside system paths):

```bash
# Install bats-core v1.14.0, bats-support v0.3.0, and bats-assert v2.2.4 into .tools/
make bootstrap-bats

# Install ast-grep 0.51.4 into .tools/bin/ast-grep
make bootstrap-ast-grep
```

Pass `TOOLS_DIR=/path/to/tools` to override `.tools/`. Both scripts also support `--prefix <dir>` and `--force` when
invoked directly.

## Verification `Makefile` Targets

Run these targets from the repository root. Usage-only install and uninstall targets are listed in
[README.md](../README.md#common-makefile-targets).

| Target               | Action                                                                                           |
| :------------------- | :----------------------------------------------------------------------------------------------- |
| `check`              | Run `lint`, `fmt-check`, `check-pii`, and `test` without modifying repository files              |
| `lint`               | Run `shellcheck -x` across `src/`, `build/`, `tests/helpers/`, and `docs/examples/` shell files  |
| `fmt-check`          | Run `shfmt -d` across the same `SHELL_FILES` list                                                |
| `check-pii`          | Run `build/check-pii.sh` for PII, private IPs, internal domains, secrets, and binary blobs       |
| `test`               | Run `tests/test_*.bats` via `.tools/bin/bats` (or `bats` on `PATH`)                              |
| `bootstrap-bats`     | Download and SHA-256-verify pinned `bats-core`, `bats-support`, and `bats-assert` into `.tools/` |
| `bootstrap-ast-grep` | Download and SHA-256-verify pinned `ast-grep` into `.tools/bin/`                                 |
| `print-vars`         | Print effective `Makefile` variables (`PREFIX`, `EXTENSIONS`, `COMMANDS`, `SHELL_FILES`, etc.)   |

Tune test runs with `Makefile` variables:

```bash
# Run only matching test cases
make test TEST_FILTER="backup-agent"

# Override worker count (positive integer; 1 disables parallel execution)
make test BATS_JOBS=4
```

After editing `Makefile`, also verify target parsing and dry-run expansion:

```bash
make -pq >/dev/null
make -nB check
```

## Repository Tooling & AST Workflow

Helper scripts under `build/` stay outside installed runtime paths (see [Architecture](architecture.md) for the full
module map):

- `build/shell-ast.sh`: Wraps `shfmt --to-json` and `jq` for `symbols`, `calls`, `summary`, `diff`, and raw `json`
  output. Use `diff <before> <after>` to confirm zero declaration or call-count drift on pure refactors.
- `.tools/bin/ast-grep`: Uses `sgconfig.yml`, which maps extensionless `restic-fleet`, `.env.*`, and `.conf.*` files
  to the `bash` parser.
- `build/check-pii.sh`: Scans working-tree files (or `--staged` index content) for personal home paths, non-RFC-2606
  emails, internal domains, private IPs, secret tokens, and binary or locked `git-crypt` files.
- `build/bootstrap-bats.sh` and `build/bootstrap-ast-grep.sh`: SHA-256-verified atomic installers backing the
  `bootstrap-*` targets.

> [!WARNING]
> Always invoke `.tools/bin/ast-grep`, never bare `sg` (on `Linux`, `/usr/bin/sg` is the `newgrp` setgid helper), and
> pass `--lang bash --no-ignore hidden` when scanning hidden `.env.*` or `.conf.*` files.

Keep temporary AST snapshots outside `tests/` so test discovery stays clean.

```bash
# List public or internal function declarations
build/shell-ast.sh symbols src/bin/restic-fleet

# Search hidden starter configs structurally with ast-grep
.tools/bin/ast-grep run --lang bash --no-ignore hidden --pattern 'BACKUP_PRUNE_MODE=$VAL' docs/examples/
```

## Standalone Config Linting

`restic-fleet` sources `.env.*` and `.conf.backup.*` files inside `_common::source_file`, a function scope with zero
named `local` variables. When linting those files directly with `ShellCheck`, include this pragma on line 1 so
top-level `local` declarations and variables read by the caller are accepted:

```bash
# shellcheck shell=bash disable=SC2034,SC2168
```

No `# shellcheck source=` directive is required.

## CI & Release Verification

`.github/workflows/release.yml` runs on pushes to `main`, `v*` tags, pull requests, and manual dispatches:

- **Check matrix (`ubuntu-latest` and `macos-latest`)**: Installs `jq`, `shellcheck`, and `shfmt` (plus `libxml2-utils`
  on `Linux`, and `bash`, `coreutils`, `flock`, `make`, and GNU `parallel` via Homebrew on `macOS`), creates
  `~/.parallel/will-cite`, bootstraps pinned Bats, and runs `make check`.
- **Release job (`v*` tags only)**: Validates the tag format and `HEAD` commit, builds the tarball and `SHA256SUMS`,
  smoke-tests `install-core`, selective `install-extensions`, selective `install-commands`, and full `install` with
  `DESTDIR`, runs `build/check-pii.sh`, checks version matching, attests build provenance, and publishes the GitHub
  release.

## Related Documents

- [Architecture](architecture.md) - module boundaries, namespaces, locking, secret isolation, and unit pipeline.
- [Configuration Reference](configuration.md) - variable layers, built-in helpers, hooks, and `MQTT` discovery.
- [JSON Output Schemas](json-schemas.md) - discovery, telemetry, event, alert, and `--output json` payload contracts.
- [Backlog](TODO.md) and [Changelog](../CHANGELOG.md).
