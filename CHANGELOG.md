# Changelog

Finished work, newest first. Open work lives in [docs/TODO.md](docs/TODO.md).

## v0.0.1

- Add a Copr source RPM Makefile, optional RPM and Copr packaging targets and variables, and GNU Make and Bash
  portability guidance in the development guide
- Normalize macOS platform paths and Bash 4.1+ re-execution before resolving script paths in both the main CLI and
  standalone unit manager
- Check Synology DSM notification binaries accurately in read-only doctor output
- Clarify repository check warnings and errors when summary JSON is absent so they reflect skipped summary publishing
  instead of state publishing
- Document that snapshot copy omits MQTT failure state on exit 11 while still sending error alerts, including
  follow-up failures
- Add Bash, Zsh, and Fish shell completions with safe extension and configuration discovery that skips example files
  and never executes configuration files
- Report installed or absent shell completions in read-only doctor output without warnings when omitted
- Add Make targets and configuration variables for optional shell completion installation and removal
- Add an RPM packaging spec and release workflow smoke checks covering selective and full shell completion installs
- Add synthetic JSON output example files for discovery payloads, lifecycle events, telemetry, and unit commands,
  linked from the schema reference with aligned escaped-pipe tables
- Add a development guide covering verification targets, pinned local tooling, AST workflows, standalone config
  linting, and CI checks, while keeping the README focused on usage, single-run debugging flags, streaming check
  behavior, generalized secrets storage, and unlinked runtime tools
- Install GNU parallel on macOS CI runners, pre-create its citation notice file, and log its detected version during
  toolchain verification
- Add a CLI-only disable-extension flag to skip named or all optional extensions for a single run without modifying
  repository configuration
- Add a CLI-only restic-verbose flag at level 1 or 2 with live stderr streaming for backup and check commands while
  keeping stdout summaries and MQTT payloads unchanged
- Stream repository check JSON output line-by-line instead of buffering the full stream, retaining only the final
  summary object and forwarding non-summary lines to stderr only in verbose mode
- Escape carriage returns and newlines in verbose backup status fields so multiline filenames and actions stay on a
  single stderr line and cannot forge summary or progress lines
- Preserve child stderr when closing inherited lock file descriptors in subprocesses and internal stats refreshes
- Enforce C-locale matching during optional extension name validation and scope pipeline failure propagation inside
  the non-progress backup pipeline
- Document exact JSON output schemas for MQTT discovery, telemetry payloads, internal events, alerts, unit manager
  commands, and upstream inputs
- Remove unused scheduler stats helpers and stage OpenWrt LuCI session cookies in private exit-cleaned files instead
  of exporting them
- Standardize all public shell helper and extension function names to kebab-case segments (matching hyphenated
  extension filenames) and allow kebab-case callback names in the hook registry
- Add project-local AST search and shell inspection tooling with checksum-verified bootstrapping, extensionless file
  mapping, and refactor drift checks
- List installed extensions in top-level help from header summaries without sourcing them and display per-extension
  variable references (including required notification backend settings) through help callbacks in isolated subshells
- Add an 8-slot lifecycle-hook registry with explicit extension ordering, path-traversal rejection, and read-only
  doctor inspection callbacks that filter out ignored backends and avoid pathname globbing
- Split NetworkManager readiness checks into a dedicated opt-in extension and keep custom command hooks isolated from
  MQTT uplink gating and broker alerts
- Route MQTT telemetry and alert delivery through lifecycle events and alert hooks while streaming event JSON payloads
  over stdin to avoid argument-length limits and keeping stats pre-flight skips scoped to repository state
- Log each verified unit name on stderr when running unit checks in verbose mode
- Initialize the public MIT repository with Make install and uninstall targets for standalone core, selective
  extensions, optional commands, and non-mutating verification checks
- Unify backup, check, copy, prune, stats, exec, doctor, and unit management into a single standalone CLI with
  automatic default config and manifest path resolution and release version reporting
- Support Linux, Synology DSM 7, untested Synology DSM 6 task-scheduler guidance, and macOS with automatic Bash 4.1+
  re-execution and portable POSIX template rendering
- Add backup, integrity check, prune, snapshot copy, and stats workflows with constant-memory JSON filtering,
  stdin-merged stats payloads, isolated copy source credential loading, and safe lock-descriptor cleanup
- Default backup retention to disabled so pruning requires explicit opt-in, and stream optional backup progress lines
  to stderr when a positive progress rate is configured
- Default stats, check, and unit manager output to human-readable summaries with compact JSON mode, rounded ratios,
  opt-in dry-run previews, and last-flag-wins quiet and verbose flags with scoped stderr logs
- Evaluate configs and environment files in a zero-local function scope so top-level local variables stay private,
  provide an exec subcommand for ad-hoc commands, and supply helper routines for tags, excludes, and previews
- Enforce full-file binary scanning, current-user or root ownership checks, and parent-directory permission checks
  before sourcing configs, preferring systemd runtime directories without a shared temporary lock fallback
- Isolate MQTT broker passwords off command arguments, warn on inconsistent MQTT TLS settings, terminate option parsing
  on notification and SSH arguments, and default OpenWrt LuCI recipes to strict TLS with stdin credentials
- Provide cross-platform systemd and launchd templates and a manifest-driven unit manager with validation, drift
  checks, safe drop-in pruning, newline rejection, literal percent escaping, and system runtime directories
- Add a read-only doctor command validating core files, optional extensions and commands, required tools, and config
  permissions alongside release-tag verification in the workflow
- Harden the PII scanner with signal traps, full-file binary detection, environment-passed variables, and expanded
  token, home-path, domain, and reserved IP rules
- Pin build provenance attestation with least-privilege permissions and refuse overwriting existing GitHub release
  assets before publishing tarballs and checksums
- Add isolated mock-based Bats unit test suites with checksum-verified local toolchain bootstrapping and cross-platform
  Linux and macOS CI
- Add onboarding, built-in extensions, snapshot-recovery, architecture, configuration, and scheduler guides plus
  starter configs and database, system, keyring, and OpenWrt backup recipes
