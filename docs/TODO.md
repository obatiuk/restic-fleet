# TODO

## Open

### Scheduler & Manifest Modularity

- [ ] **Split `scripts/units/systemd.sh` and `scripts/units/dsl.sh` by responsibility**:
  - Separate `scripts/units/systemd.sh` into pure unit/drop-in template rendering versus live `systemctl`,
    `systemd-analyze`, and `restorecon` host operations, and separate `scripts/units/dsl.sh` into path, environment,
    and cache normalization/validation versus declarative `restic-fleet::job::*` flag parsing and registration.
  - **Entry criteria**: Trigger before adding a new scheduler dialect, a new `restic-fleet::job::*` type, or any
    non-trivial unit-rendering or manifest-validation feature that expands either module beyond its current scope.
