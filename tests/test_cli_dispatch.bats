#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    FLEET_BIN="${REPO_ROOT}/src/bin/restic-fleet"
}

@test "cli-dispatch: Verify restic-fleet --help, -h, and help print unified command list" {
    local _flag
    for _flag in --help -h help; do
        run --separate-stderr "${FLEET_BIN}" "${_flag}"
        assert_success
        assert_output --partial "Usage: restic-fleet <command> [options]"
        assert_output --partial "  backup"
        assert_output --partial "  check"
        assert_output --partial "  copy"
        assert_output --partial "  doctor"
        assert_output --partial "  prune"
        assert_output --partial "  stats"
        assert_output --partial "  units"
        refute_stderr
    done

    run --separate-stderr "${FLEET_BIN}" help backup
    assert_success
    assert_output --partial "Usage: restic-fleet backup"
    refute_stderr
}

@test "cli-dispatch: Verify restic-fleet rejects missing command and unknown subcommand" {
    run --separate-stderr "${FLEET_BIN}"
    assert_failure 1
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${FLEET_BIN}" unknown-cmd
    assert_failure 1
    assert_stderr --partial "ERROR: Unknown command: unknown-cmd"

    run --separate-stderr "${FLEET_BIN}" help unknown-cmd
    assert_failure 1
    assert_stderr --partial "ERROR: Unknown command: unknown-cmd"
}

@test "cli-dispatch: Verify sourcing restic-fleet loads config and lock APIs without running main or enabling errexit" {
    run --separate-stderr "${BASH}" -c '
        source "$1"
        source "$1"
        case "$-" in
            *e*) printf "ERREXT_LEAKED=1\n" >&2; exit 1 ;;
        esac
        [[ "${_RESTIC_FLEET_COMMON_LOADED:-}" == "1" ]]
        [[ "${_RESTIC_FLEET_BACKUP_LOADED:-}" == "1" ]]
        [[ "${_RESTIC_FLEET_CONFIG_LOADED:-}" == "1" ]]
        [[ "${_RESTIC_FLEET_LOCK_LOADED:-}" == "1" ]]
        for _fn in \
            restic-fleet::common::err \
            restic-fleet::backup::build_standard_args \
            _config::init \
            restic-fleet::config::register_temp_file \
            _lock::acquire \
            _lock::release \
            _lock::run_with_lock; do
            declare -F "${_fn}" >/dev/null
        done
        printf "SOURCED_OK\n"
    ' _ "${FLEET_BIN}"
    assert_success
    assert_output "SOURCED_OK"
    refute_stderr
}

@test "cli-dispatch: Verify restic-fleet units sources CMD_DIR/units/manage.sh in-process with no legacy fallback" {
    # 1. In-tree invocation sources src/lib/commands/units/manage.sh
    assert [ -f "${REPO_ROOT}/src/lib/commands/units/manage.sh" ]
    run --separate-stderr "${FLEET_BIN}" units --help
    assert_success
    assert_output --partial "Usage: restic-fleet units <command> [options]"
    refute_stderr

    # 2. Installed prefix layout sources ${CMD_DIR}/units/manage.sh reusing in-memory core and LIB_DIR root
    local _prefix="${BATS_TEST_TMPDIR}/units-prefix"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"
    write_exec "${_prefix}/lib/restic-fleet/commands/units/manage.sh" <<'EOF'
#!/usr/bin/env bash
restic-fleet::units::main() {
    printf 'SOURCED_UNITS:core=%s:lib=%s:' "${_RESTIC_FLEET_COMMON_LOADED:-0}" "${RESTIC_FLEET_LIB_DIR:-}"
    local _a
    for _a in "$@"; do
        printf '[%s]' "${_a}"
    done
    printf '\n'
    exit 7
}
EOF
    run --separate-stderr "${_prefix}/bin/restic-fleet" units status --config /tmp/example.conf
    assert_failure 7
    assert_output \
        "SOURCED_UNITS:core=1:lib=${_prefix}/lib/restic-fleet:[status][--config][/tmp/example.conf]"
    refute_stderr

    # 3. Legacy extensions/units/manage.sh and lib/units/manage.sh are ignored when commands/units/manage.sh is absent
    local _legacy="${BATS_TEST_TMPDIR}/units-legacy"
    setup_prefix_layout "${_legacy}" "${FLEET_BIN}"
    write_exec "${_legacy}/lib/restic-fleet/extensions/units/manage.sh" <<'EOF'
#!/usr/bin/env bash
printf 'LEGACY_EXT_UNITS_USED\n'
exit 0
EOF
    write_exec "${_legacy}/lib/units/manage.sh" <<'EOF'
#!/usr/bin/env bash
printf 'LEGACY_UNITS_USED\n'
exit 0
EOF
    run --separate-stderr "${_legacy}/bin/restic-fleet" units --help
    assert_failure 1
    refute_output --partial "LEGACY_EXT_UNITS_USED"
    refute_output --partial "LEGACY_UNITS_USED"
    assert_stderr --partial "Unable to locate unit manager"
    assert_stderr --partial 'make install-commands COMMANDS="units"'

    # 4. Broken commands/units/manage.sh without restic-fleet::units::main fails clearly
    local _broken="${BATS_TEST_TMPDIR}/units-broken"
    setup_prefix_layout "${_broken}" "${FLEET_BIN}"
    write_exec "${_broken}/lib/restic-fleet/commands/units/manage.sh" <<'EOF'
#!/usr/bin/env bash
# Missing restic-fleet::units::main intentionally
EOF
    run --separate-stderr "${_broken}/bin/restic-fleet" units --help
    assert_failure 1
    assert_stderr --partial "restic-fleet::units::main"
}

@test "cli-dispatch: Verify restic-fleet units fails cleanly when CMD_DIR/units/manage.sh is absent" {
    local _prefix="${BATS_TEST_TMPDIR}/units-missing"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"
    run --separate-stderr "${_prefix}/bin/restic-fleet" units --help
    assert_failure 1
    assert_stderr --partial "ERROR: Unable to locate unit manager"
    assert_stderr --partial 'make install-commands COMMANDS="units"'
}

@test "cli-dispatch: Verify standalone restic-fleet runs core commands with zero lib directory and fails loudly on missing extensions" {
    local _solo="${BATS_TEST_TMPDIR}/solo"
    local _cfg="${BATS_TEST_TMPDIR}/solo-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/solo-mocks"
    local _os_rel="${BATS_TEST_TMPDIR}/solo-os-release"
    local _lock="${BATS_TEST_TMPDIR}/solo.lock"
    mkdir -p "${_solo}/bin" "${_cfg}"
    cp "${FLEET_BIN}" "${_solo}/bin/restic-fleet"
    chmod 0755 "${_solo}/bin/restic-fleet"
    printf 'ID=fedora\nVERSION_ID=44\n' >"${_os_rel}"

    mock_init "${_mock_dir}"
    mock_install_all

    cat >"${_cfg}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary"
RESTIC_PASSWORD="synthetic-test-password"
EOF
    chmod 0600 "${_cfg}/.env.restic.primary"

    cat >"${_cfg}/.conf.backup.srv" <<'EOF'
restic-fleet::backup::build_standard_args --conf-name srv /srv/app
EOF
    chmod 0644 "${_cfg}/.conf.backup.srv"

    # Zero lib/ directory: backup, check, prune, stats, and doctor all succeed
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_solo}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
    assert_success

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_solo}/bin/restic-fleet" check --env-file "${_cfg}/.env.restic.primary"
    assert_success

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_solo}/bin/restic-fleet" prune --env-file "${_cfg}/.env.restic.primary"
    assert_success

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_solo}/bin/restic-fleet" stats --config-dir "${_cfg}" --instance srv-primary
    assert_success
    refute_stderr

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_solo}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: core runtime (self-contained)"

    # Enabling optional extensions without installing them fails loudly with extension name
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        REPO_MQTT_ENABLED="true" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_solo}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
    assert_failure 1
    assert_stderr --partial "Extension 'mqtt' is not installed"

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_solo}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
    assert_failure 1
    assert_stderr --partial "Extension 'notify' is not installed"

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        REPO_PREFLIGHT_CMD="true" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_solo}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
    assert_failure 1
    assert_stderr --partial "Extension 'hooks' is not installed"
}

@test "cli-dispatch: Verify stats skips next_start cleanly when scheduler extension is absent" {
    local _prefix="${BATS_TEST_TMPDIR}/no-sched"
    local _cfg="${BATS_TEST_TMPDIR}/no-sched-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/no-sched-mocks"
    mkdir -p "${_prefix}/bin" "${_prefix}/lib/restic-fleet/extensions" "${_cfg}"
    cp "${FLEET_BIN}" "${_prefix}/bin/restic-fleet"
    chmod 0755 "${_prefix}/bin/restic-fleet"
    cp "${REPO_ROOT}/src/lib/extensions/mqtt.sh" "${_prefix}/lib/restic-fleet/extensions/mqtt.sh"

    mock_init "${_mock_dir}"
    mock_install_all

    cat >"${_cfg}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary"
RESTIC_PASSWORD="synthetic-test-password"
EOF
    chmod 0600 "${_cfg}/.env.restic.primary"
    cat >"${_cfg}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv /srv/app)
EOF

    # On Linux with MQTT enabled and scheduler.sh absent: succeeds, warns once, omits next_start
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        MOCK_UNAME_S="Linux" \
        REPO_MQTT_ENABLED="true" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_prefix}/bin/restic-fleet" stats --config-dir "${_cfg}" --instance srv-primary
    assert_success
    assert_stderr --partial "scheduler"
    run grep 'next_start' "${MOCK_MQTT_LOG}"
    assert_failure

    # With MQTT disabled and scheduler.sh absent: succeeds silently
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        MOCK_UNAME_S="Linux" \
        REPO_MQTT_ENABLED="false" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_prefix}/bin/restic-fleet" stats --config-dir "${_cfg}" --instance srv-primary
    assert_success
    refute_stderr
}

@test "cli-dispatch: Verify --version and -V print the release version and --help advertises them" {
    local _flag
    for _flag in --version -V; do
        run --separate-stderr "${FLEET_BIN}" "${_flag}"
        assert_success
        assert_output "restic-fleet v0.0.1"
        refute_stderr
    done

    run --separate-stderr "${FLEET_BIN}" --help
    assert_success
    assert_output --partial "restic-fleet v0.0.1"
    assert_output --partial "-q, --quiet"
    assert_output --partial "-v, --verbose"
    assert_output --partial "-V, --version"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" -v
    assert_failure 1
    assert_stderr --partial "ERROR: Missing command."

    run --separate-stderr "${FLEET_BIN}" -q
    assert_failure 1
    assert_stderr --partial "ERROR: Missing command."
}
