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
        assert_output --partial "  exec"
        assert_output --partial "  prune"
        assert_output --partial "  stats"
        assert_output --partial "  units"
        refute_stderr
    done

    run --separate-stderr "${FLEET_BIN}" help backup
    assert_success
    assert_output --partial "Usage: restic-fleet backup"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" help exec
    assert_success
    assert_output --partial "Usage: restic-fleet exec"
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
            restic-fleet::backup::build-standard-args \
            _config::init \
            restic-fleet::config::register-temp-file \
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
    local _prefix
    _prefix="$(cd -P -- "${BATS_TEST_TMPDIR}" && pwd -P)/units-prefix"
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
restic-fleet::backup::build-standard-args --conf-name srv /srv/app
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

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_solo}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
    assert_failure 1
    assert_stderr --partial "Extension 'nm-online' is not installed"

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        REPO_POST_VERIFY_CMD="true" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_solo}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
    assert_failure 1
    assert_stderr --partial "Extension 'hooks' is not installed"

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        REPO_PREFLIGHT_MQTT="true" \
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
        REPO_NOTIFY_BACKENDS="mqtt" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_solo}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
    assert_failure 1
    assert_stderr --partial "Extension 'mqtt' is not installed"
}

@test "cli-dispatch: Verify matrix when each extension is missing one by one while the other 4 stay active" {
    local _cfg="${BATS_TEST_TMPDIR}/ext-matrix-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/ext-matrix-mocks"
    local _os_rel="${BATS_TEST_TMPDIR}/ext-matrix-os-release"
    local _lock="${BATS_TEST_TMPDIR}/ext-matrix.lock"
    local _no_dsm="${BATS_TEST_TMPDIR}/no-dsm"
    local _all_exts="nm-online mqtt hooks notify scheduler"
    local _missing="" _ext="" _prefix="" _ext_dir="" _pre_mark="" _post_mark=""
    mkdir -p "${_cfg}"
    printf 'ID=fedora\nVERSION_ID=44\n' >"${_os_rel}"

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
    chmod 0644 "${_cfg}/.conf.backup.srv"

    for _missing in ${_all_exts}; do
        _prefix="${BATS_TEST_TMPDIR}/matrix-no-${_missing}"
        _ext_dir="${_prefix}/lib/restic-fleet/extensions"
        mkdir -p "${_prefix}/bin" "${_ext_dir}"
        cp "${FLEET_BIN}" "${_prefix}/bin/restic-fleet"
        chmod 0755 "${_prefix}/bin/restic-fleet"
        for _ext in ${_all_exts}; do
            [[ "${_ext}" == "${_missing}" ]] && continue
            cp "${REPO_ROOT}/src/lib/extensions/${_ext}.sh" "${_ext_dir}/${_ext}.sh"
        done
        mock_reset_logs
        _pre_mark="${BATS_TEST_TMPDIR}/matrix-pre-${_missing}"
        _post_mark="${BATS_TEST_TMPDIR}/matrix-post-${_missing}"
        rm -f "${_pre_mark}" "${_post_mark}"

        # 1. Doctor stays green and reports only the omitted extension as Info
        run --separate-stderr env \
            -u RESTIC_FLEET_LIB_DIR -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
            HOME="${BATS_TEST_TMPDIR}/empty-home-${_missing}" \
            PATH="${MOCK_BIN}:${PATH}" \
            MOCK_UNAME_S="Linux" \
            RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
            "${_prefix}/bin/restic-fleet" doctor
        assert_success
        assert_output --partial "Info: extension not installed: ${_missing}"
        for _ext in ${_all_exts}; do
            [[ "${_ext}" == "${_missing}" ]] && continue
            assert_output --partial "OK: extension installed: ${_ext}"
        done

        # 2. The other 4 extensions run together cleanly without the missing one
        local -a _feat_env=()
        [[ "${_missing}" != "nm-online" ]] && _feat_env+=(REPO_PREFLIGHT_NM_ONLINE="true")
        if [[ "${_missing}" != "mqtt" ]]; then
            _feat_env+=(
                REPO_MQTT_ENABLED="true"
                MQTT_HOST="broker.example.com"
                REPO_NOTIFY_MQTT_TOPIC="alerts/backups"
            )
            if [[ "${_missing}" != "notify" ]]; then
                _feat_env+=(REPO_NOTIFY_BACKENDS="notify-send mqtt")
            else
                _feat_env+=(REPO_NOTIFY_BACKENDS="mqtt")
            fi
        elif [[ "${_missing}" != "notify" ]]; then
            _feat_env+=(REPO_NOTIFY_BACKENDS="notify-send")
        fi
        if [[ "${_missing}" != "hooks" ]]; then
            _feat_env+=(
                REPO_PREFLIGHT_CMD="printf 'pre\n' >'${_pre_mark}'"
                REPO_POST_VERIFY_CMD="printf 'post\n' >'${_post_mark}'"
            )
        fi

        run --separate-stderr env \
            -u RESTIC_FLEET_LIB_DIR \
            PATH="${MOCK_BIN}:${PATH}" \
            RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
            MOCK_UNAME_S="Linux" \
            REPO_LOCK_FILE="${_lock}" \
            RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
            RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
            "${_feat_env[@]}" \
            "${_prefix}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
        assert_success
        [[ "${_missing}" == "hooks" ]] || {
            assert [ -f "${_pre_mark}" ]
            assert [ -f "${_post_mark}" ]
        }
        if [[ "${_missing}" != "nm-online" ]]; then
            run cat "${MOCK_LOG}"
            assert_output --partial "NM_ONLINE:"
        fi
        if [[ "${_missing}" != "notify" ]]; then
            run cat "${MOCK_LOG}"
            assert_output --partial "NOTIFY_SEND:"
        fi
        if [[ "${_missing}" != "mqtt" ]]; then
            assert [ "$(mock_mqtt_count)" -gt 0 ]
        else
            assert_equal "$(mock_mqtt_count)" "0"
        fi

        # 3. Stats works cleanly across all 5 single-missing cases (scheduler warns once when MQTT active)
        mock_reset_logs
        local -a _stats_env=()
        [[ "${_missing}" != "mqtt" ]] && _stats_env+=(REPO_MQTT_ENABLED="true" MQTT_HOST="broker.example.com")
        run --separate-stderr env \
            -u RESTIC_FLEET_LIB_DIR \
            PATH="${MOCK_BIN}:${PATH}" \
            RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
            MOCK_UNAME_S="Linux" \
            RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
            ${_stats_env[@]+"${_stats_env[@]}"} \
            "${_prefix}/bin/restic-fleet" stats --config-dir "${_cfg}" --instance srv-primary
        assert_success
        if [[ "${_missing}" == "scheduler" ]]; then
            assert_stderr --partial "scheduler"
            run mock_mqtt_topics
            refute_output --partial "next_start"
        elif [[ "${_missing}" != "mqtt" ]]; then
            run mock_mqtt_topics
            assert_output --partial "next_start"
        fi

        # 4. Enabling the missing extension fails loudly naming it (scheduler degrades gracefully)
        local -a _fail_env=()
        case "${_missing}" in
            nm-online) _fail_env=(REPO_PREFLIGHT_NM_ONLINE="true") ;;
            mqtt) _fail_env=(REPO_MQTT_ENABLED="true") ;;
            hooks) _fail_env=(REPO_PREFLIGHT_CMD="true") ;;
            notify) _fail_env=(REPO_NOTIFY_BACKENDS="notify-send") ;;
            scheduler) continue ;;
        esac
        run --separate-stderr env \
            -u RESTIC_FLEET_LIB_DIR \
            PATH="${MOCK_BIN}:${PATH}" \
            RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
            MOCK_UNAME_S="Linux" \
            REPO_LOCK_FILE="${_lock}" \
            RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
            RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
            "${_fail_env[@]}" \
            "${_prefix}/bin/restic-fleet" backup --config-dir "${_cfg}" --instance srv-primary
        assert_failure 1
        assert_stderr --partial "Extension '${_missing}' is not installed"
    done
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
    run mock_mqtt_topics
    refute_output --partial "next_start"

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

@test "cli-dispatch: Verify restic-fleet exec resolves env name or path, keeps MQTT_PASSWORD unexported, cleans temp files, and preserves exit code" {
    local _home="${BATS_TEST_TMPDIR}/exec-home"
    local _cfg="${_home}/.config/restic-fleet"
    local _other_cfg="${BATS_TEST_TMPDIR}/exec-other"
    local _tmp_marker="${BATS_TEST_TMPDIR}/exec-temp-marker"
    mkdir -p "${_cfg}" "${_other_cfg}"

    cat >"${_cfg}/.env.restic.primary" <<EOF
local -a _parts=("alice" "primary")
local _secret_local="should-not-persist"
RESTIC_REPOSITORY="sftp:\${_parts[0]}@backup.example.com:/srv/\${_parts[1]}"
RESTIC_PASSWORD="synthetic-password"
MQTT_PASSWORD="synthetic-broker-password"
printf 'temp\n' >"${_tmp_marker}"
restic-fleet::config::register-temp-file "${_tmp_marker}"
EOF
    chmod 0600 "${_cfg}/.env.restic.primary"

    cat >"${_other_cfg}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@other.example.com:/srv/primary"
RESTIC_PASSWORD="other-password"
EOF
    chmod 0600 "${_other_cfg}/.env.restic.primary"

    # 1. Default config dir + bare env name; -- passes flags verbatim; temp file removed on exit
    run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${_home}" \
        "${FLEET_BIN}" exec primary -- "${BASH}" -c \
        'printf "repo=%s\npwd=%s\nmqtt=%s\nenv_name=%s\narg1=%s\narg2=%s\n" \
            "${RESTIC_REPOSITORY:-}" "${RESTIC_PASSWORD:-}" "${MQTT_PASSWORD:-UNSET}" \
            "${RESTIC_FLEET_ENV_NAME:-}" "$1" "$2"' \
        _ --help --no-lock
    assert_success
    assert_line "repo=sftp:alice@backup.example.com:/srv/primary"
    assert_line "pwd=synthetic-password"
    assert_line "mqtt=UNSET"
    assert_line "env_name=primary"
    assert_line "arg1=--help"
    assert_line "arg2=--no-lock"
    refute_stderr
    assert [ ! -e "${_tmp_marker}" ]

    # 2. Explicit --config-dir with --env name overrides default config dir
    run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${_home}" \
        "${FLEET_BIN}" exec --config-dir "${_other_cfg}" --env primary -- \
        "${BASH}" -c 'printf "%s\n" "${RESTIC_REPOSITORY}"'
    assert_success
    assert_output "sftp:alice@other.example.com:/srv/primary"
    refute_stderr

    # 3. Direct positional path, --env <path>, and --env-file <path> all work without HOME config dir
    local _form
    for _form in "pos" "env" "env-file"; do
        case "${_form}" in
            pos)
                run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${BATS_TEST_TMPDIR}" \
                    "${FLEET_BIN}" exec "${_other_cfg}/.env.restic.primary" -- \
                    "${BASH}" -c 'printf "%s\n" "${RESTIC_REPOSITORY}"'
                ;;
            env)
                run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${BATS_TEST_TMPDIR}" \
                    "${FLEET_BIN}" exec --env "${_other_cfg}/.env.restic.primary" -- \
                    "${BASH}" -c 'printf "%s\n" "${RESTIC_REPOSITORY}"'
                ;;
            env-file)
                run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${BATS_TEST_TMPDIR}" \
                    "${FLEET_BIN}" exec --env-file "${_other_cfg}/.env.restic.primary" -- \
                    "${BASH}" -c 'printf "%s\n" "${RESTIC_REPOSITORY}"'
                ;;
        esac
        assert_success
        assert_output "sftp:alice@other.example.com:/srv/primary"
        refute_stderr
    done

    # 4. Bare existing filename in CWD resolves directly as a path
    run --separate-stderr "${BASH}" -c '
        cd "$1"
        exec env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="$2" \
            "$3" exec .env.restic.primary -- "$4" -c "printf \"%s\n\" \"\${RESTIC_REPOSITORY}\""
    ' _ "${_other_cfg}" "${BATS_TEST_TMPDIR}" "${FLEET_BIN}" "${BASH}"
    assert_success
    assert_output "sftp:alice@other.example.com:/srv/primary"
    refute_stderr

    # 5. Child command exit code is preserved verbatim
    run --separate-stderr "${FLEET_BIN}" exec "${_other_cfg}/.env.restic.primary" -- \
        "${BASH}" -c 'exit 42'
    assert_failure 42
    refute_stderr

    # 6. Verbose mode logs scope without printing secret values
    run --separate-stderr "${FLEET_BIN}" exec -v "${_other_cfg}/.env.restic.primary" -- true
    assert_success
    assert_stderr --partial "[core]"
    refute_stderr --partial "other-password"
}

@test "cli-dispatch: Verify restic-fleet exec rejects invalid flags, missing files, unsafe perms, and missing commands" {
    local _cfg="${BATS_TEST_TMPDIR}/exec-errors"
    local _empty_home="${BATS_TEST_TMPDIR}/exec-empty-home"
    mkdir -p "${_cfg}" "${_empty_home}"

    cat >"${_cfg}/.env.restic.good" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/good"
EOF
    chmod 0600 "${_cfg}/.env.restic.good"

    cat >"${_cfg}/.env.restic.world" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/world"
EOF
    chmod 0666 "${_cfg}/.env.restic.world"

    run --separate-stderr "${FLEET_BIN}" exec -- true
    assert_failure 1
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${FLEET_BIN}" exec "${_cfg}/.env.restic.good" true
    assert_failure 1
    assert_stderr --partial "-- <command>"

    run --separate-stderr "${FLEET_BIN}" exec "${_cfg}/.env.restic.good" --
    assert_failure 1
    assert_stderr --partial "-- <command>"

    run --separate-stderr "${FLEET_BIN}" exec "${_cfg}/.env.restic.missing" -- true
    assert_failure 1
    assert_stderr --partial "Environment file not found"

    run --separate-stderr "${FLEET_BIN}" exec --env-file "${_cfg}/.env.restic.good" --config-dir "${_cfg}" -- true
    assert_failure 1
    assert_stderr --partial "--config-dir"

    run --separate-stderr "${FLEET_BIN}" exec --env-file "${_cfg}/.env.restic.good" --env good -- true
    assert_failure 1
    assert_stderr --partial "Cannot combine"

    run --separate-stderr "${FLEET_BIN}" exec --config-dir "${_cfg}" "${_cfg}/.env.restic.good" -- true
    assert_failure 1
    assert_stderr --partial "--config-dir"

    run --separate-stderr "${FLEET_BIN}" exec "${_cfg}/.env.restic.world" -- true
    assert_failure 1
    assert_stderr --partial "ERROR:"

    run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${_empty_home}" \
        "${FLEET_BIN}" exec good -- true
    assert_failure 1
    assert_stderr --partial "--config-dir"

    # Missing command still exits 127 after sourcing env file
    run -127 --separate-stderr "${FLEET_BIN}" exec "${_cfg}/.env.restic.good" -- nonexistent_restic_fleet_cmd_xyz
    assert_stderr --partial "Command not found: nonexistent_restic_fleet_cmd_xyz"
}

@test "cli-dispatch: Regression: restic-fleet exec honors PATH updated by env file before command lookup" {
    local _cfg="${BATS_TEST_TMPDIR}/exec-path-cfg"
    local _tool_bin="${BATS_TEST_TMPDIR}/exec-custom-bin"
    mkdir -p "${_cfg}" "${_tool_bin}"

    write_exec "${_tool_bin}/rf_custom_tool" <<'EOF'
#!/usr/bin/env bash
printf 'CUSTOM_TOOL_OK:%s\n' "${RESTIC_REPOSITORY:-}"
EOF
    cat >"${_cfg}/.env.restic.custompath" <<EOF
PATH="${_tool_bin}:\${PATH}"
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/custom"
EOF
    chmod 0600 "${_cfg}/.env.restic.custompath"

    run --separate-stderr "${FLEET_BIN}" exec "${_cfg}/.env.restic.custompath" -- rf_custom_tool
    assert_success
    assert_output "CUSTOM_TOOL_OK:sftp:alice@backup.example.com:/srv/custom"
    refute_stderr
}

@test "cli-dispatch: Verify restic-fleet help lists installed extensions without sourcing them and omits empty section" {
    local _flag
    for _flag in --help -h help; do
        run --separate-stderr "${FLEET_BIN}" "${_flag}"
        assert_success
        assert_output --partial "Extensions:"
        assert_output --partial "  hooks"
        assert_output --partial "  mqtt"
        assert_output --partial "  nm-online"
        assert_output --partial "  notify"
        assert_output --partial "  scheduler"
        assert_output --partial "restic-fleet help <extension>"
        refute_stderr
    done

    # Empty prefix (no lib/extensions) omits the Extensions: section cleanly
    local _solo="${BATS_TEST_TMPDIR}/help-solo"
    mkdir -p "${_solo}/bin"
    cp "${FLEET_BIN}" "${_solo}/bin/restic-fleet"
    chmod 0755 "${_solo}/bin/restic-fleet"
    run --separate-stderr env -u RESTIC_FLEET_LIB_DIR "${_solo}/bin/restic-fleet" help
    assert_success
    refute_output --partial "Extensions:"
    assert_output --partial "Run 'restic-fleet <command> --help' for command-specific options."
    refute_stderr

    # Custom extension summary is read from header comment without sourcing the file
    local _prefix="${BATS_TEST_TMPDIR}/help-custom-list"
    local _sentinel="${BATS_TEST_TMPDIR}/sourced-sentinel"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"
    mkdir -p "${_prefix}/lib/restic-fleet/extensions"
    cat >"${_prefix}/lib/restic-fleet/extensions/my-ext.sh" <<EOF
# shellcheck shell=bash
# Summary: Custom synthetic test extension
touch "${_sentinel}"
EOF
    cat >"${_prefix}/lib/restic-fleet/extensions/no-summary.sh" <<EOF
# shellcheck shell=bash
touch "${_sentinel}"
EOF
    chmod 0644 "${_prefix}/lib/restic-fleet/extensions/my-ext.sh" "${_prefix}/lib/restic-fleet/extensions/no-summary.sh"

    run --separate-stderr env -u RESTIC_FLEET_LIB_DIR "${_prefix}/bin/restic-fleet" help
    assert_success
    assert_output --partial "Extensions:"
    assert_output --partial "  my-ext"
    assert_output --partial "Custom synthetic test extension"
    assert_output --partial "  no-summary"
    refute [ -e "${_sentinel}" ]
    refute_stderr
}

@test "cli-dispatch: Verify restic-fleet help <ext> prints configuration help for all built-in extensions" {
    run --separate-stderr "${FLEET_BIN}" help nm-online
    assert_success
    assert_output --partial "Extension: nm-online"
    assert_output --partial "REPO_PREFLIGHT_NM_ONLINE"
    assert_output --partial "REPO_PREFLIGHT_NM_ONLINE_ARGS"
    assert_output --partial "phase::prereq"
    assert_output --partial "gate::host"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" help hooks
    assert_success
    assert_output --partial "Extension: hooks"
    assert_output --partial "REPO_PREFLIGHT_CMD"
    assert_output --partial "REPO_POST_VERIFY_CMD"
    assert_output --partial "gate::custom"
    assert_output --partial "phase::verify"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" help mqtt
    assert_success
    assert_output --partial "Extension: mqtt"
    assert_output --partial "REPO_MQTT_ENABLED"
    assert_output --partial "REPO_MQTT_ENV_FILE"
    assert_output --partial "REPO_PREFLIGHT_MQTT"
    assert_output --partial "MQTT_PREFLIGHT_TOPIC"
    assert_output --partial "MQTT_PREFLIGHT_CMD"
    assert_output --partial "MQTT_PREFLIGHT_TIMEOUT"
    assert_output --partial "REPO_NOTIFY_BACKENDS"
    assert_output --partial "REPO_NOTIFY_MQTT_TOPIC"
    assert_output --partial "REPO_NOTIFY_MQTT_SEVERITIES"
    assert_output --partial "MQTT_HOST"
    assert_output --partial "MQTT_PASSWORD"
    assert_output --partial "MQTT_INSECURE"
    assert_output --partial "gate::online"
    assert_output --partial "on::event"
    assert_output --partial "on::alert"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" help notify
    assert_success
    assert_output --partial "Extension: notify"
    assert_output --partial "REPO_NOTIFY_BACKENDS"
    assert_output --partial "REPO_NOTIFY_SEND_APP"
    assert_output --partial "REPO_NOTIFY_CMD"
    assert_output --partial "on::alert"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" help scheduler
    assert_success
    assert_output --partial "Extension: scheduler"
    assert_output --partial "restic-fleet stats"
    assert_output --partial "darwin"
    assert_output --partial "synology"
    assert_output --partial "linux"
    refute_stderr
}

@test "cli-dispatch: Verify restic-fleet help <ext> dispatches custom callbacks and rejects invalid or incomplete extensions" {
    local _prefix="${BATS_TEST_TMPDIR}/help-custom-ext"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"
    mkdir -p "${_prefix}/lib/restic-fleet/extensions"

    cat >"${_prefix}/lib/restic-fleet/extensions/custom-ext.sh" <<'EOF'
# shellcheck shell=bash
# Summary: Custom test extension
restic-fleet::custom-ext::help() {
    printf 'Extension: custom-ext\n  Custom callback invoked.\n'
}
EOF
    cat >"${_prefix}/lib/restic-fleet/extensions/bare-ext.sh" <<'EOF'
# shellcheck shell=bash
# Missing ::help callback intentionally
EOF
    chmod 0644 "${_prefix}/lib/restic-fleet/extensions/custom-ext.sh" "${_prefix}/lib/restic-fleet/extensions/bare-ext.sh"

    run --separate-stderr env -u RESTIC_FLEET_LIB_DIR "${_prefix}/bin/restic-fleet" help custom-ext
    assert_success
    assert_output --partial "Extension: custom-ext"
    assert_output --partial "Custom callback invoked."
    refute_stderr

    run --separate-stderr env -u RESTIC_FLEET_LIB_DIR "${_prefix}/bin/restic-fleet" help bare-ext
    assert_failure 1
    assert_stderr --partial "does not provide help"
    assert_stderr --partial "restic-fleet::bare-ext::help"

    run --separate-stderr env -u RESTIC_FLEET_LIB_DIR "${_prefix}/bin/restic-fleet" help ../escape
    assert_failure 1
    assert_stderr --partial "ERROR: Unknown command: ../escape"

    run --separate-stderr env -u RESTIC_FLEET_LIB_DIR "${_prefix}/bin/restic-fleet" help -bad
    assert_failure 1
    assert_stderr --partial "ERROR: Unknown command: -bad"
}

_setup_disable_ext_case() {
    local _prefix="$1"
    local _cfg="$2"
    local _mock_dir="$3"
    local _hook_log="$4"
    local _os_rel="$5"

    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"
    mkdir -p "${_cfg}"
    printf 'ID=fedora\nVERSION_ID=44\n' >"${_os_rel}"

    mock_init "${_mock_dir}"
    mock_install_all

    cat >"${_cfg}/.env.restic.primary" <<EOF
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary"
RESTIC_PASSWORD="synthetic-test-password"
REPO_PREFLIGHT_NM_ONLINE="true"
REPO_MQTT_ENABLED="true"
MQTT_HOST="broker.example.com"
REPO_NOTIFY_BACKENDS="notify-send"
REPO_PREFLIGHT_CMD="printf 'PREFLIGHT_HOOK\\n' >>'${_hook_log}'"
REPO_POST_VERIFY_CMD="printf 'VERIFY_HOOK\\n' >>'${_hook_log}'"
EOF
    chmod 0600 "${_cfg}/.env.restic.primary"

    cat >"${_cfg}/.env.restic.source" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/source"
RESTIC_PASSWORD="synthetic-source-password"
EOF
    chmod 0600 "${_cfg}/.env.restic.source"

    cat >"${_cfg}/.conf.backup.srv" <<'EOF'
restic-fleet::backup::build-standard-args --conf-name srv /srv/app
EOF
    chmod 0644 "${_cfg}/.conf.backup.srv"
}

@test "cli-dispatch: Verify --disable-extension validates values across all agent commands and prints usage" {
    local _cmd=""
    for _cmd in backup check copy prune stats; do
        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --help
        assert_success
        assert_output --partial "--disable-extension <name>"
        refute_stderr

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --disable-extension
        assert_failure 1
        assert_stderr --partial "ERROR: --disable-extension requires"

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --disable-extension=
        assert_failure 1
        assert_stderr --partial "ERROR: --disable-extension requires"

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --disable-extension ../foo
        assert_failure 1
        assert_stderr --partial "ERROR: Invalid extension name for --disable-extension"

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --disable-extension=MQTT
        assert_failure 1
        assert_stderr --partial "ERROR: Invalid extension name for --disable-extension"

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --disable-extension -bad
        assert_failure 1
        assert_stderr --partial "ERROR: Invalid extension name for --disable-extension"

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --disable-extension all --disable-extension ../bad
        assert_failure 1
        assert_stderr --partial "ERROR: Invalid extension name for --disable-extension"
    done
}

@test "cli-dispatch: Verify --disable-extension skips missing files, deduplicates repeats, warns, and logs verbose" {
    local _prefix="${BATS_TEST_TMPDIR}/dis-ext-prefix"
    local _cfg="${BATS_TEST_TMPDIR}/dis-ext-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/dis-ext-mocks"
    local _hook_log="${BATS_TEST_TMPDIR}/dis-ext-hooks.log"
    local _os_rel="${BATS_TEST_TMPDIR}/dis-ext-os-release"
    local _lock="${BATS_TEST_TMPDIR}/dis-ext.lock"

    _setup_disable_ext_case "${_prefix}" "${_cfg}" "${_mock_dir}" "${_hook_log}" "${_os_rel}"
    rm -f "${_prefix}/lib/restic-fleet/extensions/nm-online.sh"

    # Single disable skips nm-online even though nm-online.sh is absent on disk; other extensions stay active.
    : >"${_hook_log}"
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        MOCK_NM_ONLINE_EXIT="9" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_prefix}/bin/restic-fleet" backup \
        --config-dir "${_cfg}" --instance srv-primary \
        --disable-extension nm-online -v
    assert_success
    assert_stderr --partial "Warning: Extension 'nm-online' is disabled for this run."
    assert_stderr --partial "[core] extensions loaded: mqtt, hooks, notify (disabled: nm-online)"
    assert [ "$(mock_mqtt_count)" -gt 0 ]
    run grep -c '^PREFLIGHT_HOOK$' "${_hook_log}"
    assert_success
    assert_output "1"
    run grep -c '^VERIFY_HOOK$' "${_hook_log}"
    assert_success
    assert_output "1"
    run grep '^NOTIFY_SEND:' "${MOCK_LOG}"
    assert_success
    run grep '^NM_ONLINE:' "${MOCK_LOG}"
    assert_failure 1

    # Repeatable flags (both space and = forms) deduplicate while keeping hooks and notify active.
    : >"${_hook_log}"
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_prefix}/bin/restic-fleet" backup \
        --config-dir "${_cfg}" --instance srv-primary \
        --disable-extension nm-online \
        --disable-extension nm-online \
        --disable-extension=mqtt \
        -v
    assert_success
    assert_stderr --partial "Warning: Extensions disabled for this run: nm-online, mqtt."
    assert_stderr --partial "[core] extensions loaded: hooks, notify (disabled: nm-online, mqtt)"
    assert_equal "$(mock_mqtt_count)" "0"
    run grep -c '^PREFLIGHT_HOOK$' "${_hook_log}"
    assert_success
    assert_output "1"
    run grep -c '^VERIFY_HOOK$' "${_hook_log}"
    assert_success
    assert_output "1"
    run grep '^NOTIFY_SEND:' "${MOCK_LOG}"
    assert_success
    run grep -E '^(NM_ONLINE|MOSQUITTO_PUB):' "${MOCK_LOG}"
    assert_failure 1
}

@test "cli-dispatch: Verify --disable-extension all gives core-only isolation across all 5 agent commands" {
    local _prefix="${BATS_TEST_TMPDIR}/dis-all-prefix"
    local _cfg="${BATS_TEST_TMPDIR}/dis-all-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/dis-all-mocks"
    local _hook_log="${BATS_TEST_TMPDIR}/dis-all-hooks.log"
    local _os_rel="${BATS_TEST_TMPDIR}/dis-all-os-release"
    local _lock="${BATS_TEST_TMPDIR}/dis-all.lock"
    local _cmd=""

    _setup_disable_ext_case "${_prefix}" "${_cfg}" "${_mock_dir}" "${_hook_log}" "${_os_rel}"

    for _cmd in backup check prune copy stats; do
        : >"${_hook_log}"
        mock_reset_logs
        local -a _args=()
        case "${_cmd}" in
            backup) _args=(backup --config-dir "${_cfg}" --instance srv-primary) ;;
            check) _args=(check --env-file "${_cfg}/.env.restic.primary") ;;
            prune) _args=(prune --env-file "${_cfg}/.env.restic.primary") ;;
            copy) _args=(copy --env-file "${_cfg}/.env.restic.primary" --from-env-file "${_cfg}/.env.restic.source") ;;
            stats) _args=(stats --env-file "${_cfg}/.env.restic.primary" --backup-conf-name srv) ;;
        esac

        run --separate-stderr env \
            -u RESTIC_FLEET_LIB_DIR \
            PATH="${MOCK_BIN}:${PATH}" \
            RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
            REPO_LOCK_FILE="${_lock}" \
            MOCK_UNAME_S="Linux" \
            RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
            RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
            "${_prefix}/bin/restic-fleet" "${_args[@]}" --disable-extension all -v
        assert_success
        assert_stderr --partial "Warning: All extensions are disabled for this run (--disable-extension all)."
        assert_stderr --partial "[core] extensions loaded: none (disabled: all)"
        refute_stderr --partial "extension loaded: scheduler"
        refute_stderr --partial "Extension 'scheduler' is not installed"
        if [[ "${_cmd}" == "stats" ]]; then
            assert_stderr --partial "extension skipped: scheduler (disabled)"
        fi
        assert_equal "$(mock_mqtt_count)" "0"
        assert [ ! -s "${_hook_log}" ]
        run grep -E '^(NM_ONLINE|MOSQUITTO_PUB|NOTIFY_SEND|SYSTEMCTL):' "${MOCK_LOG}"
        assert_failure 1
    done
}

@test "cli-dispatch: Verify --disable-extension allows unenabled names and warns on dry-run" {
    local _prefix="${BATS_TEST_TMPDIR}/dis-misc-prefix"
    local _cfg="${BATS_TEST_TMPDIR}/dis-misc-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/dis-misc-mocks"
    local _hook_log="${BATS_TEST_TMPDIR}/dis-misc-hooks.log"
    local _os_rel="${BATS_TEST_TMPDIR}/dis-misc-os-release"
    local _lock="${BATS_TEST_TMPDIR}/dis-misc.lock"

    _setup_disable_ext_case "${_prefix}" "${_cfg}" "${_mock_dir}" "${_hook_log}" "${_os_rel}"

    # Valid but unenabled extension succeeds with verbose note and no warning for that name.
    : >"${_hook_log}"
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_prefix}/bin/restic-fleet" backup \
        --config-dir "${_cfg}" --instance srv-primary \
        --disable-extension unused-ext -v
    assert_success
    refute_stderr --partial "Warning:"
    assert_stderr --partial "disabled extension 'unused-ext' was not enabled for this run"
    assert_stderr --partial "[core] extensions loaded: nm-online, mqtt, hooks, notify (disabled: unused-ext)"

    # --dry-run still emits disable warnings (unless -q).
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_prefix}/bin/restic-fleet" backup \
        --config-dir "${_cfg}" --instance srv-primary \
        --dry-run --disable-extension nm-online
    assert_success
    assert_stderr --partial "Warning: Extension 'nm-online' is disabled for this run."
    run grep '^NM_ONLINE:' "${MOCK_LOG}"
    assert_failure 1

    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_prefix}/bin/restic-fleet" prune \
        --env-file "${_cfg}/.env.restic.primary" \
        --dry-run --disable-extension all
    assert_success
    assert_stderr --partial "Warning: All extensions are disabled for this run (--disable-extension all)."
}

@test "cli-dispatch: Verify --with-stats honors forwarded --disable-extension including scheduler and all" {
    local _prefix="${BATS_TEST_TMPDIR}/dis-ws-prefix"
    local _cfg="${BATS_TEST_TMPDIR}/dis-ws-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/dis-ws-mocks"
    local _hook_log="${BATS_TEST_TMPDIR}/dis-ws-hooks.log"
    local _os_rel="${BATS_TEST_TMPDIR}/dis-ws-os-release"
    local _lock="${BATS_TEST_TMPDIR}/dis-ws.lock"

    _setup_disable_ext_case "${_prefix}" "${_cfg}" "${_mock_dir}" "${_hook_log}" "${_os_rel}"

    # backup --with-stats --disable-extension scheduler skips scheduler.sh in child stats.
    : >"${_hook_log}"
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_prefix}/bin/restic-fleet" backup \
        --config-dir "${_cfg}" --instance srv-primary \
        --with-stats --disable-extension scheduler -v
    assert_success
    assert_stderr --partial "Warning: Extension 'scheduler' is disabled for this run."
    assert_stderr --partial "extension skipped: scheduler (disabled)"
    assert_stderr --partial "disabled extension 'scheduler' was not enabled for this run"
    refute_stderr --partial "extension loaded: scheduler"
    assert [ "$(mock_mqtt_count)" -gt 0 ]
    run grep '^SYSTEMCTL:' "${MOCK_LOG}"
    assert_failure 1

    # backup, prune, and copy with --with-stats --disable-extension all run core-only in both parent and child stats.
    local _cmd=""
    for _cmd in backup prune copy; do
        : >"${_hook_log}"
        mock_reset_logs
        local -a _args=()
        case "${_cmd}" in
            backup) _args=(backup --config-dir "${_cfg}" --instance srv-primary --with-stats) ;;
            prune) _args=(prune --env-file "${_cfg}/.env.restic.primary" --with-stats) ;;
            copy)
                _args=(
                    copy
                    --env-file "${_cfg}/.env.restic.primary"
                    --from-env-file "${_cfg}/.env.restic.source"
                    --with-stats
                )
                ;;
        esac
        run --separate-stderr env \
            -u RESTIC_FLEET_LIB_DIR \
            PATH="${MOCK_BIN}:${PATH}" \
            RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
            REPO_LOCK_FILE="${_lock}" \
            MOCK_UNAME_S="Linux" \
            RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
            RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
            "${_prefix}/bin/restic-fleet" "${_args[@]}" --disable-extension all
        assert_success
        assert_stderr --partial "Warning: All extensions are disabled for this run (--disable-extension all)."
        assert_equal "$(mock_mqtt_count)" "0"
        assert [ ! -s "${_hook_log}" ]
        run grep -E '^(NM_ONLINE|MOSQUITTO_PUB|NOTIFY_SEND|SYSTEMCTL):' "${MOCK_LOG}"
        assert_failure 1
    done
}

@test "cli-dispatch: Verify caller-exported _RF_DISABLED_EXTS and _RF_DISABLE_ALL_EXTS cannot disable extensions" {
    local _prefix="${BATS_TEST_TMPDIR}/dis-env-prefix"
    local _cfg="${BATS_TEST_TMPDIR}/dis-env-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/dis-env-mocks"
    local _hook_log="${BATS_TEST_TMPDIR}/dis-env-hooks.log"
    local _os_rel="${BATS_TEST_TMPDIR}/dis-env-os-release"
    local _lock="${BATS_TEST_TMPDIR}/dis-env.lock"

    _setup_disable_ext_case "${_prefix}" "${_cfg}" "${_mock_dir}" "${_hook_log}" "${_os_rel}"

    # backup ignores inherited _RF_DISABLED_EXTS and _RF_DISABLE_ALL_EXTS.
    : >"${_hook_log}"
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        _RF_DISABLED_EXTS="mqtt" \
        _RF_DISABLE_ALL_EXTS="1" \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${_prefix}/bin/restic-fleet" backup \
        --config-dir "${_cfg}" --instance srv-primary
    assert_success
    refute_stderr --partial "disabled for this run"
    assert [ "$(mock_mqtt_count)" -gt 0 ]
    run grep '^NM_ONLINE:' "${MOCK_LOG}"
    assert_success

    # stats ignores inherited _RF_DISABLED_EXTS=scheduler and _RF_DISABLE_ALL_EXTS=1.
    mock_reset_logs
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        _RF_DISABLED_EXTS="scheduler" \
        _RF_DISABLE_ALL_EXTS="1" \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${_prefix}/bin/restic-fleet" stats \
        --env-file "${_cfg}/.env.restic.primary" --backup-conf-name srv
    assert_success
    refute_stderr --partial "disabled for this run"
    assert [ "$(mock_mqtt_count)" -gt 0 ]
    run grep '^SYSTEMCTL:' "${MOCK_LOG}"
    assert_success

    # Direct sourcing also resets caller-exported disable variables.
    run --separate-stderr env \
        _RF_DISABLED_EXTS="mqtt" \
        _RF_DISABLE_ALL_EXTS="1" \
        REPO_MQTT_ENABLED="true" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            restic-fleet::hook::has on::event
        ' _ "${FLEET_BIN}" "${REPO_ROOT}/src/lib/extensions"
    assert_success
    refute_stderr
}

@test "cli-dispatch: Verify --restic-verbose validates values, prints usage, and rejects unsupported subcommands" {
    local _cmd="" _bad=""
    for _cmd in backup check prune copy; do
        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --help
        assert_success
        assert_output --partial "--restic-verbose <1|2>"
        refute_stderr

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --restic-verbose
        assert_failure 1
        assert_stderr --partial "ERROR: --restic-verbose requires"

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --restic-verbose=
        assert_failure 1
        assert_stderr --partial "ERROR: --restic-verbose requires"

        for _bad in 0 3 -1 1.5 true foo --dry-run; do
            run --separate-stderr "${FLEET_BIN}" "${_cmd}" --restic-verbose "${_bad}"
            assert_failure 1
            assert_stderr --partial "ERROR: Invalid --restic-verbose level"
        done

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --restic-verbose=0
        assert_failure 1
        assert_stderr --partial "ERROR: Invalid --restic-verbose level"

        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --restic-verbose=3
        assert_failure 1
        assert_stderr --partial "ERROR: Invalid --restic-verbose level"
    done

    for _cmd in stats exec doctor; do
        run --separate-stderr "${FLEET_BIN}" "${_cmd}" --restic-verbose 1
        assert_failure 1
        assert_stderr --partial "ERROR: Unknown option: --restic-verbose"
    done

    run --separate-stderr "${FLEET_BIN}" units --restic-verbose 1
    assert_failure 1
    assert_stderr --partial "ERROR: Unknown subcommand: --restic-verbose"

    run --separate-stderr "${FLEET_BIN}" units status --restic-verbose 1
    assert_failure 1
    assert_stderr --partial "ERROR: Unknown option: --restic-verbose"
}

@test "cli-dispatch: Verify caller-exported _RF_RESTIC_VERBOSE cannot enable restic verbosity" {
    local _cfg="${BATS_TEST_TMPDIR}/rv-env-cfg"
    local _mock_dir="${BATS_TEST_TMPDIR}/rv-env-mocks"
    local _lock="${BATS_TEST_TMPDIR}/rv-env.lock"
    mkdir -p "${_cfg}"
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
    chmod 0644 "${_cfg}/.conf.backup.srv"

    run --separate-stderr env \
        _RF_RESTIC_VERBOSE="2" \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${FLEET_BIN}" backup --config-dir "${_cfg}" --instance srv-primary
    assert_success
    run grep -- '--verbose' "${MOCK_LOG}"
    assert_failure 1

    mock_reset_logs
    run --separate-stderr env \
        _RF_RESTIC_VERBOSE="2" \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${_lock}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        "${FLEET_BIN}" check --env-file "${_cfg}/.env.restic.primary"
    assert_success
    run grep -- '--verbose' "${MOCK_LOG}"
    assert_failure 1

    run --separate-stderr env \
        _RF_RESTIC_VERBOSE="2" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            [[ -z "${_RF_RESTIC_VERBOSE}" ]]
        ' _ "${FLEET_BIN}"
    assert_success
    refute_stderr
}
