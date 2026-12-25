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

### Configuration & Defaults

- [ ] **Review runtime and starter configuration defaults**:
  - Audit default values across core, extensions, and `docs/examples/` (including retention policy `BACKUP_PRUNE_MODE`,
    lock wait/retry timings, progress rate, log rotation limits, and opt-in integration defaults) to confirm every
    default is safe, consistent, and clearly documented.
  - **Entry criteria**: Trigger before promoting defaults beyond `v0.0.1` or when gathering feedback from real-host
    deployments.

### CLI & Shell Ergonomics

- [ ] **Add shell completions (`bash` first, optional `zsh`/`fish`)**:
  - Provide tab-completion scripts (and `Makefile` install support) covering subcommands, flags, installed extensions
    for `restic-fleet help <extension>`, and discovered config/env names without executing untrusted config files.
  - **Entry criteria**: Trigger after the `v0.0.1` CLI flags and extension layout stabilize.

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
- [ ] **Pass `curl -q` in the OpenWrt LuCI recipe**:
  - Add `-q` as the first argument on the four `curl` calls in `docs/examples/recipes/.conf.backup.openwrt-luci`
    (lines `54`, `73`, `86`, and `121`) so user `~/.curlrc` settings cannot alter TLS, proxy, or request behavior.
  - **Entry criteria**: Trigger during the next examples/recipe hardening pass.
