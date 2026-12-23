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
