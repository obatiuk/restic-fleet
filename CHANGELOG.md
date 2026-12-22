# Changelog

Finished work, newest first. Open work lives in [docs/TODO.md](docs/TODO.md).

## dev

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
