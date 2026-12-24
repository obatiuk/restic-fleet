# TODO

## Open

### Scheduler & Manifest Modularity

- [ ] **Split `src/lib/commands/units/systemd.sh` and `src/lib/commands/units/manage.sh` by responsibility**:
  - Separate `src/lib/commands/units/systemd.sh` into pure unit/drop-in template rendering versus live `systemctl`,
    `systemd-analyze`, and `restorecon` host operations, and separate `src/lib/commands/units/manage.sh` into path,
    environment, and cache normalization/validation versus declarative `restic-fleet::job::*` flag parsing and
    registration.
  - **Entry criteria**: Trigger before adding a new scheduler dialect, a new `restic-fleet::job::*` type, or any
    non-trivial unit-rendering or manifest-validation feature that expands either module beyond its current scope.

### Runtime Hardening (Deferred Post-`v0.0.1`)

- [ ] **Harden log rotation temp files, signal traps, and symlink handling**:
  - Replace predictable `.tmp.$$` archive temp naming in log rotation with `mktemp`, add `INT`/`TERM` cleanup traps for
    in-flight temp files, and refuse symlinked log files or archive targets before compressing or truncating.
  - **Entry criteria**: Trigger during the next runtime hardening pass or before deploying log rotation onto shared
    multi-user hosts.
- [ ] **Add optional timeout wrapper for pre-flight and post-verify hooks**:
  - Wrap configured pre-flight and post-verify commands with a configurable bounded timeout (falling back cleanly when
    `timeout` is absent) so hung hooks cannot hold the repository lock indefinitely.
  - **Entry criteria**: Trigger when adding unattended hook supervision controls or before exposing hook timeouts in
    configuration docs.
