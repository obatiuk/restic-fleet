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

| Target               | Action                                                                                                                                                               |
| :------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `check`              | Run `lint`, `fmt-check`, `check-pii`, and `test` without modifying repository files                                                                                  |
| `lint`               | Run `shellcheck -x` across `src/`, `build/`, `tests/helpers/`, and `docs/examples/` shell files                                                                      |
| `fmt-check`          | Run `shfmt -d` across the same `SHELL_FILES` list                                                                                                                    |
| `check-pii`          | Run `build/check-pii.sh` for PII, private IPs, internal domains, secrets, and binary blobs                                                                           |
| `test`               | Run `tests/test_*.bats` via `.tools/bin/bats` (or `bats` on `PATH`)                                                                                                  |
| `bootstrap-bats`     | Download and SHA-256-verify pinned `bats-core`, `bats-support`, and `bats-assert` into `.tools/`                                                                     |
| `bootstrap-ast-grep` | Download and SHA-256-verify pinned `ast-grep` into `.tools/bin/`                                                                                                     |
| `print-vars`         | Print effective `Makefile` variables (`PREFIX`, `DATADIR`, `COMPLETIONS`, `BASHCOMPDIR`, `ZSHCOMPDIR`, `FISHCOMPDIR`, `EXTENSIONS`, `COMMANDS`, `SHELL_FILES`, etc.) |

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

### `Makefile` Portability

`Makefile` and `.copr/Makefile` require `GNU Make` 4+ (`gmake` on `macOS`, not `/usr/bin/make` 3.81). Because
`SHELL := /bin/bash` invokes `Bash` 3.2 on `macOS`, `Makefile` recipes must stay `Bash` 3.2-safe (no `mapfile`,
associative arrays, or `Bash` 4+ parameter expansions).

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
  smoke-tests `install-core` (verifying both `lib/restic-fleet` and `share/` are omitted), selective
  `install-extensions`, selective `install-commands`, selective `install-completions` (`COMPLETIONS="bash"`), and full
  `install` with `DESTDIR` (verifying all three shell completions and `doctor` output for `bash`, `zsh`, and `fish`),
  runs `build/check-pii.sh`, checks version matching, attests build provenance, and publishes the GitHub release.

## Packaging (`RPM` / `Fedora Copr`)

`packaging/rpm/restic-fleet.spec` builds a `noarch` `RPM` package using
`%make_install PREFIX=%{_prefix} DATADIR=%{_datadir}` so shell completions land under standard `/usr/share` paths.
Keep `Version:` aligned with `v*` release tags without the leading `v` prefix (for example, `0.0.1` for tag `v0.0.1`).

`.copr/Makefile` provides the `Fedora Copr` SCM `make_srpm` entrypoint. It archives `HEAD` with the
`restic-fleet-v<version>/` prefix matching `.github/workflows/release.yml` and `%autosetup -n %{name}-v%{version}`,
then invokes `rpmbuild -bs` to write the `.src.rpm` into `outdir`.

All packaging targets are optional and excluded from `make check`. Outputs default to `.tmp/rpm` (ignored by Git).

| Target       | Action                                                                           |
| :----------- | :------------------------------------------------------------------------------- |
| `srpm`       | Build a `.src.rpm` under `RPM_OUT_DIR/SRPMS` via `.copr/Makefile`                |
| `rpm-build`  | Build source and binary RPMs under `RPM_OUT_DIR` via `rpmbuild -ba`              |
| `rpm-lint`   | Run `rpmlint` on `SPEC_FILE` and any built `.src.rpm` or `.rpm` artifacts        |
| `rpm-review` | Run `fedora-review` on the generated `.src.rpm` under `RPM_OUT_DIR/review`       |
| `copr-build` | Submit the generated `.src.rpm` to `Fedora Copr` (requires `COPR_PROJECT`)       |

Optional `?=` variables override tool binaries, paths, and `Copr` settings without editing `Makefile`:

| Variable        | Default                           | Purpose                                                       |
| :-------------- | :-------------------------------- | :------------------------------------------------------------ |
| `RPMBUILD`      | `rpmbuild`                        | `rpmbuild` binary name or path                                |
| `RPMLINT`       | `rpmlint`                         | `rpmlint` binary name or path                                 |
| `FEDORA_REVIEW` | `fedora-review`                   | `fedora-review` binary name or path                           |
| `COPR_CLI`      | `copr-cli`                        | `copr-cli` binary name or path                                |
| `COPR_CONFIG`   | empty                             | Optional path passed as `--config` to `copr-cli`              |
| `COPR_PROJECT`  | empty                             | Target `Copr` project (`<user>/restic-fleet`)                 |
| `SPEC_FILE`     | `packaging/rpm/restic-fleet.spec` | Path to the `RPM` spec file                                   |
| `RPM_OUT_DIR`   | `$(CURDIR)/.tmp/rpm`              | Scratch directory for generated RPM artifacts and review data |

```bash
# Build a source RPM directly with the Copr entrypoint
make -f .copr/Makefile srpm outdir=.tmp/rpm/SRPMS

# Build, lint, and review locally
make srpm
make rpm-build
make rpm-lint
make rpm-review

# Submit to Fedora Copr (credentials stay outside the repository)
make copr-build COPR_PROJECT=<user>/restic-fleet
make copr-build COPR_PROJECT=<user>/restic-fleet COPR_CONFIG=/path/to/copr
```

- **Prerequisites (`rpm-review`)**: `fedora-review` requires `mock` installed and membership in the `mock` group.
- **Copr credentials**: Keep API tokens outside the repository in `~/.config/copr` or pass `COPR_CONFIG=/path/to/copr`.
- **Maintainer email in `%changelog`**: `build/check-pii.sh` grants a narrow `email-address` exemption strictly for
  `RPM` `%changelog` header lines in `packaging/rpm/restic-fleet.spec`; all other lines, sections, and rules stay
  enforced.
- **Fedora AI-Assisted Contributions Policy**: Maintain human review, testing, and accountability, preserve the
  `MIT` license, and disclose AI assistance in `Fedora Copr` project descriptions.

### Pre-Tag Release Checklist

Before tagging `vX.Y.Z`, align all three version locations and confirm `make check` passes:

1. `RESTIC_FLEET_VERSION="vX.Y.Z"` in `src/bin/restic-fleet`.
2. `Version: X.Y.Z` (without the leading `v`) in `packaging/rpm/restic-fleet.spec`.
3. Top heading `## vX.Y.Z` (renamed from `## dev`) in `CHANGELOG.md`, with non-empty release-note bullets.

## Related Documents

- [Architecture](architecture.md) - module boundaries, namespaces, locking, secret isolation, and unit pipeline.
- [Configuration Reference](configuration.md) - variable layers, built-in helpers, hooks, and `MQTT` discovery.
- [JSON Output Schemas](json-schemas.md) - discovery, telemetry, event, alert, and `--output json` payload contracts.
- [Backlog](TODO.md) and [Changelog](../CHANGELOG.md).
