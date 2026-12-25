# Changelog

Finished work, newest first. Open work lives in [docs/TODO.md](docs/TODO.md).

## dev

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
