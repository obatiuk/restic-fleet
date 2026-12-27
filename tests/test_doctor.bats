#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    FLEET_BIN="${REPO_ROOT}/src/bin/restic-fleet"
    CASE_DIR="$(cd -P -- "${BATS_TEST_TMPDIR}" && pwd -P)/doctor"
    REQ_BIN="${CASE_DIR}/req-bin"
    mkdir -p "${CASE_DIR}" "${REQ_BIN}"
    _install_required_tools "${REQ_BIN}"
}

_install_required_tools() {
    local _dir="$1"
    local _cmd _resolved
    # Keep only core POSIX/Bash tools needed by restic-fleet plus stubbed required tools.
    for _cmd in bash readlink dirname basename cd pwd cat date awk flock jq find head od tr wc; do
        if _resolved="$(command -v "${_cmd}" 2>/dev/null)" && [[ -n "${_resolved}" ]]; then
            ln -sf "${_resolved}" "${_dir}/${_cmd}"
        fi
    done
    write_exec "${_dir}/restic" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    mock_install_uname "${_dir}"
}

_stage_full_prefix() {
    local _prefix="$1"
    mkdir -p \
        "${_prefix}/bin" \
        "${_prefix}/lib/restic-fleet/extensions" \
        "${_prefix}/lib/restic-fleet/commands/units/templates/systemd" \
        "${_prefix}/lib/restic-fleet/commands/units/templates/launchd"
    cp "${FLEET_BIN}" "${_prefix}/bin/restic-fleet"
    chmod 0755 "${_prefix}/bin/restic-fleet"
    cp "${REPO_ROOT}"/src/lib/extensions/*.sh "${_prefix}/lib/restic-fleet/extensions/"
    cp "${REPO_ROOT}"/src/lib/commands/units/*.sh "${_prefix}/lib/restic-fleet/commands/units/"
    chmod 0755 "${_prefix}/lib/restic-fleet/commands/units/manage.sh"
    cp "${REPO_ROOT}/src/lib/commands/units/render-template.awk" "${_prefix}/lib/restic-fleet/commands/units/"
    cp "${REPO_ROOT}"/src/lib/commands/units/templates/systemd/*.tmpl \
        "${_prefix}/lib/restic-fleet/commands/units/templates/systemd/"
    cp "${REPO_ROOT}"/src/lib/commands/units/templates/launchd/*.tmpl \
        "${_prefix}/lib/restic-fleet/commands/units/templates/launchd/"
}

@test "doctor: Verify restic-fleet doctor --help and -h document options and reject unknown flags" {
    run --separate-stderr "${FLEET_BIN}" doctor --help
    assert_success
    assert_output --partial "Usage: restic-fleet doctor"
    assert_output --partial -- "--config <path>"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" doctor -h
    assert_success
    assert_output --partial "Usage: restic-fleet doctor"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" help doctor
    assert_success
    assert_output --partial "Usage: restic-fleet doctor"
    refute_stderr

    run --separate-stderr "${FLEET_BIN}" doctor --bogus-flag
    assert_failure 1
    assert_stderr --partial "ERROR: Unknown option: --bogus-flag"

    run --separate-stderr "${FLEET_BIN}" doctor --config
    assert_failure 1
    assert_stderr --partial "ERROR: --config requires"
}

@test "doctor: Verify required checks pass with exit 0 and warn cleanly when optional tools are absent" {
    local _prefix="${CASE_DIR}/prefix-ok"
    _stage_full_prefix "${_prefix}"

    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: bash "
    assert_output --partial "OK: core runtime (self-contained)"
    assert_output --partial "OK: extension installed: hooks"
    assert_output --partial "OK: extension installed: mqtt"
    assert_output --partial "OK: extension installed: nm-online"
    assert_output --partial "OK: extension installed: notify"
    assert_output --partial "OK: extension installed: scheduler"
    assert_output --partial "OK: command installed: units"
    assert_output --partial "OK: restic "
    assert_output --partial "OK: jq "
    assert_output --partial "OK: flock "
    assert_output --partial "OK: awk "
    assert_output --partial "OK: date "
    assert_output --partial "Doctor summary: 0 error(s),"
    assert_stderr --partial "Warning: Optional tool not found: mosquitto_pub"
    assert_stderr --partial "Warning: Optional tool not found: timeout"
    assert_stderr --partial "Warning: Optional tool not found: systemctl"
    refute_stderr --partial "ERROR:"
}

@test "doctor: Verify missing required tools fail non-zero and name each missing tool" {
    local _prefix="${CASE_DIR}/prefix-tools"
    local _slim_bin="${CASE_DIR}/slim-bin"
    _stage_full_prefix "${_prefix}"
    mkdir -p "${_slim_bin}"
    cp -P "${REQ_BIN}"/* "${_slim_bin}/"
    rm -f "${_slim_bin}/restic" "${_slim_bin}/jq"

    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${_slim_bin}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_failure 1
    assert_stderr --partial "ERROR: Missing required tool: restic"
    assert_stderr --partial "ERROR: Missing required tool: jq"
    assert_output --partial "Doctor summary: 2 error(s),"
}

@test "doctor: Verify absent optional extensions report Info without failing when unused" {
    local _prefix="${CASE_DIR}/prefix-missing-ext"
    _stage_full_prefix "${_prefix}"
    rm -f "${_prefix}/lib/restic-fleet/extensions/mqtt.sh" \
        "${_prefix}/lib/restic-fleet/commands/units/manage.sh"

    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: core runtime (self-contained)"
    assert_output --partial "Info: extension not installed: mqtt"
    assert_output --partial "Info: command not installed: units"
    refute_stderr --partial "ERROR:"
}

@test "doctor: Verify --config validates manifest and secret env perms without printing secrets" {
    local _prefix="${CASE_DIR}/prefix-cfg"
    local _cfg_dir="${CASE_DIR}/cfg"
    _stage_full_prefix "${_prefix}"
    mkdir -m 0700 -p "${_cfg_dir}"

    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary"
RESTIC_PASSWORD="ultra-secret-doctor-canary"
EOF
    chmod 0600 "${_cfg_dir}/.env.restic.primary"

    cat >"${_cfg_dir}/.conf.restic-fleet" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="${_cfg_dir}"
EOF
    chmod 0644 "${_cfg_dir}/.conf.restic-fleet"

    # 1. Valid manifest and 0600 secret env file succeed without printing secrets
    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    assert_success
    assert_output --partial "OK: config manifest checked"
    refute_output --partial "ultra-secret-doctor-canary"
    refute_stderr --partial "ultra-secret-doctor-canary"

    # 2. World-writable secret env file fails closed without printing secrets
    chmod 0666 "${_cfg_dir}/.env.restic.primary"
    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    assert_failure 1
    assert_stderr --partial "world-writable"
    refute_output --partial "ultra-secret-doctor-canary"
    refute_stderr --partial "ultra-secret-doctor-canary"
    chmod 0600 "${_cfg_dir}/.env.restic.primary"

    # 3. Missing manifest fails cleanly
    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_cfg_dir}/missing.conf"
    assert_failure 1
    assert_stderr --partial "ERROR: File does not exist or is not readable:"
}

@test "doctor: Regression: --config expands HOME, warns on unresolvable vars, and counts secret perm warnings" {
    local _prefix="${CASE_DIR}/prefix-dyn"
    local _fake_home="${CASE_DIR}/fake-home"
    local _home_cfg="${_fake_home}/.config/restic-fleet"
    _stage_full_prefix "${_prefix}"
    mkdir -m 0700 -p "${_home_cfg}"

    cat >"${_home_cfg}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary"
RESTIC_PASSWORD="ultra-secret-home-canary"
EOF
    chmod 0666 "${_home_cfg}/.env.restic.primary"

    cat >"${_home_cfg}/.conf.restic-fleet" <<'EOF'
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="${HOME}/.config/restic-fleet"
EOF
    chmod 0644 "${_home_cfg}/.conf.restic-fleet"

    # 1. ${HOME} expands safely and detects world-writable secret env file (no silent skip)
    run --separate-stderr env \
        HOME="${_fake_home}" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_home_cfg}/.conf.restic-fleet"
    assert_failure 1
    assert_stderr --partial "world-writable"
    refute_output --partial "ultra-secret-home-canary"
    refute_stderr --partial "ultra-secret-home-canary"

    # 2. 0644 secret env file warns and increments doctor warning count (6 absent optional tools + 1 perm warning = 7)
    chmod 0644 "${_home_cfg}/.env.restic.primary"
    run --separate-stderr env \
        HOME="${_fake_home}" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_home_cfg}/.conf.restic-fleet"
    assert_success
    assert_stderr --partial "Warning: Secret configuration file is readable by group or others"
    assert_output --partial "Doctor summary: 0 error(s), 7 warning(s)."
    refute_output --partial "ultra-secret-home-canary"
    refute_stderr --partial "ultra-secret-home-canary"

    # 3. Unresolvable dynamic SCHED_CONFIG_DIR warns and increments warning count (6 absent optional + 1 unexpanded = 7)
    local _dyn_manifest="${CASE_DIR}/dyn-other.conf"
    cat >"${_dyn_manifest}" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="${OTHER_VAR}/cfg"
EOF
    chmod 0644 "${_dyn_manifest}"
    run --separate-stderr env \
        HOME="${_fake_home}" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_dyn_manifest}"
    assert_success
    assert_stderr --partial "Warning:"
    assert_stderr --partial "OTHER_VAR"
    refute_output --partial "OK: config manifest checked"
    assert_output --partial "Doctor summary: 0 error(s), 7 warning(s)."
}

@test "doctor: Verify standalone core reports Info for absent extensions and errors when config enables missing ones" {
    local _solo="${CASE_DIR}/solo-prefix"
    local _cfg_dir="${CASE_DIR}/solo-cfg"
    mkdir -p "${_solo}/bin"
    mkdir -m 0700 -p "${_cfg_dir}"
    cp "${FLEET_BIN}" "${_solo}/bin/restic-fleet"
    chmod 0755 "${_solo}/bin/restic-fleet"

    # 1. Zero extensions installed: exit 0, core OK, absent extensions reported as Info
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_solo}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: core runtime (self-contained)"
    assert_output --partial "Info: extension not installed: hooks"
    assert_output --partial "Info: extension not installed: mqtt"
    assert_output --partial "Info: extension not installed: nm-online"
    assert_output --partial "Info: extension not installed: notify"
    assert_output --partial "Info: extension not installed: scheduler"
    assert_output --partial "Info: command not installed: units"
    refute_stderr --partial "ERROR:"

    # 2. Commented lines and *.example files do not trigger missing-extension errors
    cat >"${_cfg_dir}/.conf.restic-fleet" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="${_cfg_dir}"
EOF
    chmod 0644 "${_cfg_dir}/.conf.restic-fleet"
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
# REPO_MQTT_ENABLED=true
# REPO_NOTIFY_BACKENDS="notify-send"
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary"
EOF
    chmod 0600 "${_cfg_dir}/.env.restic.primary"
    cat >"${_cfg_dir}/.env.restic.example" <<'EOF'
REPO_MQTT_ENABLED=true
EOF
    chmod 0644 "${_cfg_dir}/.env.restic.example"
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_solo}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    assert_success
    assert_output --partial "OK: config manifest checked"
    refute_stderr --partial "ERROR:"

    # 3. Decrypted configs enabling missing mqtt, hooks, or notify fail closed without printing values
    cat >>"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_MQTT_ENABLED="true"
EOF
    cat >"${_cfg_dir}/.conf.backup.srv" <<'EOF'
REPO_PREFLIGHT_CMD="secret-probe-canary"
EOF
    chmod 0644 "${_cfg_dir}/.conf.backup.srv"
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_solo}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    assert_failure 1
    assert_stderr --partial "mqtt"
    assert_stderr --partial "hooks"
    refute_output --partial "secret-probe-canary"
    refute_stderr --partial "secret-probe-canary"

    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_NOTIFY_BACKENDS="notify-send"
EOF
    rm -f "${_cfg_dir}/.conf.backup.srv"
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_solo}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    assert_failure 1
    assert_stderr --partial "notify"
}

@test "doctor: Regression: --config handles quoted inline comments and per-file last-write-wins overrides" {
    local _solo="${CASE_DIR}/solo-parse"
    local _cfg_dir="${CASE_DIR}/solo-parse-cfg"
    mkdir -p "${_solo}/bin"
    mkdir -m 0700 -p "${_cfg_dir}"
    cp "${FLEET_BIN}" "${_solo}/bin/restic-fleet"
    chmod 0755 "${_solo}/bin/restic-fleet"

    cat >"${_cfg_dir}/.conf.restic-fleet" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="${_cfg_dir}"
EOF
    chmod 0644 "${_cfg_dir}/.conf.restic-fleet"

    _run_solo_doctor() {
        run --separate-stderr env \
            -u RESTIC_FLEET_LIB_DIR \
            PATH="${REQ_BIN}" \
            MOCK_UNAME_S="Linux" \
            RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
            "${_solo}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    }

    # 1. Double-quoted value with inline comment enables missing mqtt
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_MQTT_ENABLED="true" # enable telemetry
EOF
    chmod 0600 "${_cfg_dir}/.env.restic.primary"
    _run_solo_doctor
    assert_failure 1
    assert_stderr --partial "missing extension 'mqtt'"

    # 2. Single-quoted value with inline comment enables missing nm-online
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_PREFLIGHT_NM_ONLINE='true' # check net
EOF
    _run_solo_doctor
    assert_failure 1
    assert_stderr --partial "missing extension 'nm-online'"

    # 3. Quoted disabled/empty values with inline comments and unquoted leading '#' do NOT fail
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_NOTIFY_BACKENDS="none" # disabled
REPO_PREFLIGHT_CMD="" # disabled
REPO_POST_VERIFY_CMD="" # disabled
REPO_PREFLIGHT_CMD= # none
EOF
    _run_solo_doctor
    assert_success
    refute_stderr --partial "ERROR:"

    # 4. Quoted mqtt backend with inline comment reports only mqtt missing (not notify)
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_NOTIFY_BACKENDS="mqtt" # alerts
EOF
    _run_solo_doctor
    assert_failure 1
    assert_stderr --partial "missing extension 'mqtt'"
    refute_stderr --partial "missing extension 'notify'"

    # 5. Hash inside double quotes stays intact while trailing inline comment is ignored
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_POST_VERIFY_CMD="echo #ok" # keep hash inside quotes
EOF
    _run_solo_doctor
    assert_failure 1
    assert_stderr --partial "missing extension 'hooks'"

    # 6. Same-file override: REPO_MQTT_ENABLED=true followed by false does NOT fail
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_MQTT_ENABLED=true
REPO_MQTT_ENABLED=false
EOF
    _run_solo_doctor
    assert_success
    refute_stderr --partial "ERROR:"

    # 7. Same-file override: clearing REPO_PREFLIGHT_CMD leaves REPO_PREFLIGHT_NM_ONLINE=true requiring nm-online
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_PREFLIGHT_NM_ONLINE=true
REPO_PREFLIGHT_CMD=""
EOF
    _run_solo_doctor
    assert_failure 1
    assert_stderr --partial "missing extension 'nm-online'"
    refute_stderr --partial "missing extension 'hooks'"

    # 8. Same-file override: REPO_NOTIFY_BACKENDS="mqtt" then "notify-send" requires only notify (not mqtt)
    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_NOTIFY_BACKENDS="mqtt"
REPO_NOTIFY_BACKENDS="notify-send"
EOF
    _run_solo_doctor
    assert_failure 1
    assert_stderr --partial "missing extension 'notify'"
    refute_stderr --partial "missing extension 'mqtt'"
}

@test "doctor: Verify default manifest auto-discovery follows --config > RESTIC_FLEET_CONFIG > XDG_CONFIG_HOME > HOME/.config" {
    local _prefix="${CASE_DIR}/prefix-defaults"
    local _empty_home="${CASE_DIR}/empty-home"
    local _fake_home="${CASE_DIR}/def-home"
    local _home_cfg="${_fake_home}/.config/restic-fleet"
    local _xdg_base="${CASE_DIR}/def-xdg"
    local _xdg_cfg="${_xdg_base}/restic-fleet"
    local _env_cfg="${CASE_DIR}/def-env"
    local _cli_cfg="${CASE_DIR}/def-cli"
    _stage_full_prefix "${_prefix}"
    mkdir -p "${_empty_home}"
    mkdir -m 0700 -p "${_home_cfg}" "${_xdg_cfg}" "${_env_cfg}" "${_cli_cfg}"

    local _d
    for _d in "${_home_cfg}" "${_xdg_cfg}" "${_env_cfg}" "${_cli_cfg}"; do
        cat >"${_d}/.conf.restic-fleet" <<EOF
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="${_d}"
EOF
        chmod 0644 "${_d}/.conf.restic-fleet"
    done

    # 1. No manifest present stays green without checking a manifest
    run --separate-stderr env -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${_empty_home}" PATH="${REQ_BIN}" MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    refute_output --partial "OK: config manifest checked"

    # 2. HOME/.config/restic-fleet/.conf.restic-fleet auto-discovered
    run --separate-stderr env -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${_fake_home}" PATH="${REQ_BIN}" MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: config manifest checked (${_home_cfg}/.conf.restic-fleet)"

    # 3. XDG_CONFIG_HOME overrides HOME/.config
    run --separate-stderr env -u RESTIC_FLEET_CONFIG \
        HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" PATH="${REQ_BIN}" MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: config manifest checked (${_xdg_cfg}/.conf.restic-fleet)"

    # 4. RESTIC_FLEET_CONFIG overrides XDG_CONFIG_HOME and fails closed if missing
    run --separate-stderr env \
        HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        RESTIC_FLEET_CONFIG="${_env_cfg}/.conf.restic-fleet" \
        PATH="${REQ_BIN}" MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: config manifest checked (${_env_cfg}/.conf.restic-fleet)"

    run --separate-stderr env \
        HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        RESTIC_FLEET_CONFIG="${_env_cfg}/does-not-exist.conf" \
        PATH="${REQ_BIN}" MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_failure 1
    assert_stderr --partial "ERROR:"

    # 5. Explicit --config overrides RESTIC_FLEET_CONFIG
    run --separate-stderr env \
        HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        RESTIC_FLEET_CONFIG="${_env_cfg}/does-not-exist.conf" \
        PATH="${REQ_BIN}" MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_cli_cfg}/.conf.restic-fleet"
    assert_success
    assert_output --partial "OK: config manifest checked (${_cli_cfg}/.conf.restic-fleet)"
}

@test "doctor: Verify doctor output reports restic-fleet version and binary path" {
    local _prefix="${CASE_DIR}/prefix-ver"
    _stage_full_prefix "${_prefix}"

    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: restic-fleet v0.0.1 (${_prefix}/bin/restic-fleet)"
}

@test "doctor: Verify doctor runs read-only inspect callbacks without executing env files" {
    local _prefix="${CASE_DIR}/prefix-inspect"
    local _cfg_dir="${CASE_DIR}/inspect-cfg"
    local _marker="${CASE_DIR}/inspect-must-not-run"
    _stage_full_prefix "${_prefix}"
    mkdir -m 0700 -p "${_cfg_dir}"

    cat >"${_cfg_dir}/.conf.restic-fleet" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="${_cfg_dir}"
EOF
    chmod 0644 "${_cfg_dir}/.conf.restic-fleet"

    cat >"${_cfg_dir}/.env.restic.primary" <<EOF
REPO_PREFLIGHT_NM_ONLINE="true"
REPO_MQTT_ENABLED="true"
REPO_PREFLIGHT_CMD="echo ok"
REPO_NOTIFY_BACKENDS="notify-send"
touch "${_marker}"
EOF
    chmod 0600 "${_cfg_dir}/.env.restic.primary"

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    assert_failure 1
    assert_stderr --partial "nm-online executable was not found in PATH."
    assert_stderr --partial "mosquitto_pub was not found in PATH."
    assert_output --partial "OK: hooks: .env.restic.primary (preflight_cmd set, post_verify_cmd unset)"
    assert_output --partial "OK: notify: .env.restic.primary (backends=notify-send)"
    assert [ ! -e "${_marker}" ]
}

@test "doctor: Regression: REPO_NOTIFY_BACKENDS does not pathname-glob when inspecting configs" {
    local _prefix="${CASE_DIR}/prefix-glob"
    local _cfg_dir="${CASE_DIR}/glob-cfg"
    local _cwd="${CASE_DIR}/glob-cwd"
    mkdir -p "${_prefix}/bin" "${_cwd}"
    install -m 0755 "${REPO_ROOT}/src/bin/restic-fleet" "${_prefix}/bin/restic-fleet"
    mkdir -m 0700 -p "${_cfg_dir}"
    : >"${_cwd}/mqtt"

    cat >"${_cfg_dir}/.conf.restic-fleet" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="${_cfg_dir}"
EOF
    chmod 0644 "${_cfg_dir}/.conf.restic-fleet"

    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
REPO_NOTIFY_BACKENDS="*"
EOF
    chmod 0600 "${_cfg_dir}/.env.restic.primary"

    run --separate-stderr bash -c '
        cd "$1"
        shift
        exec "$@"
    ' _ "${_cwd}" env \
        -u RESTIC_FLEET_LIB_DIR -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor --config "${_cfg_dir}/.conf.restic-fleet"
    assert_failure 1
    assert_stderr --partial "enables missing extension 'notify'"
    refute_stderr --partial "enables missing extension 'mqtt'"
}

@test "doctor: Verify installed and missing shell completions report OK or Info without warnings or errors" {
    local _prefix="${CASE_DIR}/prefix-comp"
    local _solo="${CASE_DIR}/solo-comp"
    local _custom_share="${CASE_DIR}/custom-share"
    _stage_full_prefix "${_prefix}"

    # 1. Full prefix without share/: all three report Info with zero errors or completion warnings
    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u RESTIC_FLEET_SHARE_DIR -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "Info: completion not installed: bash"
    assert_output --partial "Info: completion not installed: zsh"
    assert_output --partial "Info: completion not installed: fish"
    assert_output --partial "Doctor summary: 0 error(s), 6 warning(s)."
    refute_stderr --partial "completion"
    refute_stderr --partial "ERROR:"

    # 2. Core-only prefix (no lib/) with bash and fish completions installed under ../share
    mkdir -p \
        "${_solo}/bin" \
        "${_solo}/share/bash-completion/completions" \
        "${_solo}/share/fish/vendor_completions.d"
    cp "${FLEET_BIN}" "${_solo}/bin/restic-fleet"
    chmod 0755 "${_solo}/bin/restic-fleet"
    printf '# bash completion stub\n' >"${_solo}/share/bash-completion/completions/restic-fleet"
    printf '# fish completion stub\n' >"${_solo}/share/fish/vendor_completions.d/restic-fleet.fish"
    chmod 0644 \
        "${_solo}/share/bash-completion/completions/restic-fleet" \
        "${_solo}/share/fish/vendor_completions.d/restic-fleet.fish"

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR -u RESTIC_FLEET_SHARE_DIR -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_solo}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: completion installed: bash (${_solo}/share/bash-completion/completions/restic-fleet)"
    assert_output --partial "Info: completion not installed: zsh"
    assert_output --partial \
        "OK: completion installed: fish (${_solo}/share/fish/vendor_completions.d/restic-fleet.fish)"
    assert_output --partial "Info: extension not installed: hooks"
    assert_output --partial "Info: command not installed: units"
    assert_output --partial "Doctor summary: 0 error(s), 6 warning(s)."
    refute_stderr --partial "ERROR:"

    # 3. RESTIC_FLEET_SHARE_DIR overrides ../share when set to an existing directory
    mkdir -p \
        "${_custom_share}/bash-completion/completions" \
        "${_custom_share}/zsh/site-functions" \
        "${_custom_share}/fish/vendor_completions.d"
    printf '# bash\n' >"${_custom_share}/bash-completion/completions/restic-fleet"
    printf '# zsh\n' >"${_custom_share}/zsh/site-functions/_restic-fleet"
    printf '# fish\n' >"${_custom_share}/fish/vendor_completions.d/restic-fleet.fish"
    chmod 0644 \
        "${_custom_share}/bash-completion/completions/restic-fleet" \
        "${_custom_share}/zsh/site-functions/_restic-fleet" \
        "${_custom_share}/fish/vendor_completions.d/restic-fleet.fish"

    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        RESTIC_FLEET_SHARE_DIR="${_custom_share}" \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_solo}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial \
        "OK: completion installed: bash (${_custom_share}/bash-completion/completions/restic-fleet)"
    assert_output --partial \
        "OK: completion installed: zsh (${_custom_share}/zsh/site-functions/_restic-fleet)"
    assert_output --partial \
        "OK: completion installed: fish (${_custom_share}/fish/vendor_completions.d/restic-fleet.fish)"
    assert_output --partial "Doctor summary: 0 error(s), 6 warning(s)."

    # 4. Nonexistent RESTIC_FLEET_SHARE_DIR falls back to ../share when present
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        RESTIC_FLEET_SHARE_DIR="${CASE_DIR}/does-not-exist" \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${_solo}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: completion installed: bash (${_solo}/share/bash-completion/completions/restic-fleet)"
    assert_output --partial "Info: completion not installed: zsh"
    assert_output --partial \
        "OK: completion installed: fish (${_solo}/share/fish/vendor_completions.d/restic-fleet.fish)"
}

@test "doctor: Regression: synology checks synologset1 and synonotify instead of synodsmnotify" {
    local _prefix="${CASE_DIR}/prefix-syno"
    local _dsm_version="${CASE_DIR}/dsm-VERSION"
    local _syno_bin="${CASE_DIR}/syno-bin"
    _stage_full_prefix "${_prefix}"
    : >"${_dsm_version}"

    # 1. Absent optional tools warn for synologset1 and synonotify, never synodsmnotify
    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${REQ_BIN}" \
        RESTIC_FLEET_BIN_PATH="${REQ_BIN}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_version}" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_stderr --partial "Warning: Optional tool not found: synologset1"
    assert_stderr --partial "Warning: Optional tool not found: synonotify"
    refute_output --partial "synodsmnotify"
    refute_stderr --partial "synodsmnotify"
    assert_output --partial "Doctor summary: 0 error(s),"

    # 2. Installed synologset1 and synonotify report OK with their paths (RESTIC_FLEET_BIN_PATH precedes DSM native)
    mkdir -p "${_syno_bin}"
    cp -P "${REQ_BIN}"/* "${_syno_bin}/"
    write_exec "${_syno_bin}/synologset1" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    write_exec "${_syno_bin}/synonotify" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${_syno_bin}" \
        RESTIC_FLEET_BIN_PATH="${_syno_bin}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_version}" \
        "${_prefix}/bin/restic-fleet" doctor
    assert_success
    assert_output --partial "OK: synologset1 (${_syno_bin}/synologset1)"
    assert_output --partial "OK: synonotify (${_syno_bin}/synonotify)"
    refute_output --partial "synodsmnotify"
    refute_stderr --partial "synodsmnotify"
    assert_output --partial "Doctor summary: 0 error(s),"
}
