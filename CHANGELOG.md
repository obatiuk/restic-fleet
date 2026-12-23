# Changelog

Finished work, newest first. Open work lives in [docs/TODO.md](docs/TODO.md).

## dev

- Overhaul the README onboarding flow with platform setup sections, plain-English exit codes, simulated outputs, and
  remote OpenWrt wording
- Default stats and check output to human-readable summaries and add an output format option for compact JSON
- Add preloaded command check, keyring lookup, and environment name helpers plus preview home overrides and repeatable
  exclude-file options
- Refresh starter examples and recipes with dot-free environment names, aligned macOS user paths, split PostgreSQL and
  cloud variants, execution-mode notes, and a privileged system backup recipe
- Unify backup, check, copy, prune, stats, and unit commands into a standalone core executable with no extra source
  lines required in backup configs
- Split optional runtime hooks, notifications, MQTT telemetry, and scheduler discovery into extensions and unit
  management into an optional command module
- Simplify Make install and uninstall targets to core-only, selective extensions, and optional commands without unit
  lifecycle wrappers
- Add a read-only doctor command validating core files, optional extensions and commands, tools, and config permissions
- Initialize the public MIT repository layout with Make install and verification targets, portable template rendering,
  PII scanning, and cross-platform CI
- Add core shell libraries with platform bootstrapping, permission checks, indexed argument arrays, private staging
  directories, and lock-safe signal traps
- Add backup, statistics, integrity check, prune, and snapshot copy agents with constant-memory JSON summary filtering
  and isolated credential handling
- Add opt-in pre-flight checks, post-upload verification hooks, desktop and Synology notifications, and Home Assistant
  MQTT autodiscovery and telemetry
- Add cross-platform systemd and launchd unit templates, scheduler helpers, and a manifest-driven unit manager with
  validation and safe drop-in pruning
- Support Linux, Synology DSM 7, untested Synology DSM 6 task-scheduler guidance, and macOS with automatic Bash 4.1+
  re-execution
- Enforce strict path, label, variable, and Jinja2 escaping validation alongside safe staging paths across tooling and
  examples
- Add isolated mock-based Bats unit test suites with checksum-verified local toolchain bootstrapping
- Add overview, architecture, configuration, and scheduler guides, starter configurations, and database and router
  backup recipes
