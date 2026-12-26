#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    MQTT_LIB="${REPO_ROOT}/src/lib/extensions/mqtt.sh"
    NOTIFY_LIB="${REPO_ROOT}/src/lib/extensions/notify.sh"
    HOOKS_LIB="${REPO_ROOT}/src/lib/extensions/hooks.sh"
    UNSET_MQTT=(
        -u REPO_MQTT_ENV_FILE -u MQTT_ENV_FILE -u MQTT_PORT -u MQTT_USERNAME
        -u MQTT_PASSWORD -u MQTT_CAFILE -u MQTT_CLIENT_ID -u MQTT_INSECURE
        -u NOTIFY_BACKENDS -u NOTIFY_SEND_APP -u NOTIFY_SEND_ID
        -u NOTIFY_MQTT_TOPIC -u NOTIFY_MQTT_SEVERITIES -u NOTIFY_CMD
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC
        -u BACKUP_PREFLIGHT_MQTT_CMD -u BACKUP_PREFLIGHT_MQTT_TIMEOUT
    )
}

_make_mqtt_mocks() {
    local _bin_dir="$1"
    local _log_file="$2"
    local _stdin_file="$3"
    mock_write_stub --bin "${_bin_dir}" --name mosquitto_pub --log "${_log_file}" --tag MOSQUITTO_PUB \
        --stdin-file "${_stdin_file}" --exit-var MOCK_PUB_EXIT --pre-log-stdin <<'EOF'
if [[ -n "${MOCK_XDG_REPORT_FILE:-}" ]]; then
    _xdg="${XDG_CONFIG_HOME:-}"
    _dir_ok=0
    _file_ok=0
    if [[ -n "${_xdg}" && -d "${_xdg}" && ! -L "${_xdg}" ]]; then
        if [[ -n "$(find "${_xdg}" -prune -perm 0700 -print 2>/dev/null)" ]]; then
            _dir_ok=1
        fi
        if [[ -f "${_xdg}/mosquitto_pub" && ! -L "${_xdg}/mosquitto_pub" ]]; then
            if [[ -n "$(find "${_xdg}/mosquitto_pub" -prune -perm 0600 -print 2>/dev/null)" ]]; then
                _file_ok=1
            fi
            if [[ -n "${MOCK_XDG_BODY_FILE:-}" ]]; then
                cp "${_xdg}/mosquitto_pub" "${MOCK_XDG_BODY_FILE}"
            fi
        fi
    fi
    printf 'XDG=%s|DIR0700=%d|FILE0600=%d\n' "${_xdg}" "${_dir_ok}" "${_file_ok}" >>"${MOCK_XDG_REPORT_FILE}"
fi
EOF
    mock_write_stub --bin "${_bin_dir}" --name mosquitto_sub --log "${_log_file}" --tag MOSQUITTO_SUB \
        --out-var MOCK_SUB_PAYLOAD --exit-var MOCK_SUB_EXIT --pre-log-stdin <<'EOF'
if [[ -n "${MOCK_XDG_REPORT_FILE:-}" ]]; then
    _xdg="${XDG_CONFIG_HOME:-}"
    _dir_ok=0
    _file_ok=0
    if [[ -n "${_xdg}" && -d "${_xdg}" && ! -L "${_xdg}" ]]; then
        if [[ -n "$(find "${_xdg}" -prune -perm 0700 -print 2>/dev/null)" ]]; then
            _dir_ok=1
        fi
        if [[ -f "${_xdg}/mosquitto_sub" && ! -L "${_xdg}/mosquitto_sub" ]]; then
            if [[ -n "$(find "${_xdg}/mosquitto_sub" -prune -perm 0600 -print 2>/dev/null)" ]]; then
                _file_ok=1
            fi
            if [[ -n "${MOCK_XDG_BODY_FILE:-}" ]]; then
                cp "${_xdg}/mosquitto_sub" "${MOCK_XDG_BODY_FILE}"
            fi
        fi
    fi
    printf 'XDG=%s|DIR0700=%d|FILE0600=%d\n' "${_xdg}" "${_dir_ok}" "${_file_ok}" >>"${MOCK_XDG_REPORT_FILE}"
fi
EOF
}

_make_notify_mocks() {
    local _bin_dir="$1"
    local _log_file="$2"
    mock_write_stub --bin "${_bin_dir}" --name notify-send --log "${_log_file}" --tag NOTIFY_SEND \
        --exit-var MOCK_NOTIFY_SEND_EXIT --extra-stdin <<'EOF'
if [[ -n "${MOCK_NOTIFY_SEND_OUT+x}" ]]; then
    printf '%s\n' "${MOCK_NOTIFY_SEND_OUT}"
fi
EOF
    mock_write_stub --bin "${_bin_dir}" --name synologset1 --log "${_log_file}" --tag SYNOLOGSET1 \
        --exit-var MOCK_SYNOLOGSET_EXIT
    mock_write_stub --bin "${_bin_dir}" --name synonotify --log "${_log_file}" --tag SYNONOTIFY \
        --exit-var MOCK_SYNONOTIFY_EXIT
}

@test "notify-mqtt: Verify extensions/mqtt.sh auto-sources restic-fleet, is idempotent, and disabled mode is a no-op" {
    local _empty_bin="${BATS_TEST_TMPDIR}/empty-bin"
    mkdir -p "${_empty_bin}"

    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_MQTT_ENABLED -u MQTT_ENABLED -u MQTT_HOST \
        PATH="${_empty_bin}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$1"
            declare -F restic-fleet::common::err >/dev/null
            ! declare -F restic-fleet::common::load_mqtt_env >/dev/null
            ! declare -F restic-fleet::common::resolve_mqtt_args >/dev/null
            ! declare -F restic-fleet::common::run_mosquitto_client >/dev/null
            declare -F _mqtt::load_env >/dev/null
            declare -F restic-fleet::mqtt::resolve-args >/dev/null
            declare -F restic-fleet::mqtt::run-client >/dev/null
            declare -F restic-fleet::mqtt::init >/dev/null
            declare -F restic-fleet::mqtt::publish >/dev/null
            declare -F restic-fleet::mqtt::build-repo-discovery >/dev/null
            declare -F restic-fleet::mqtt::build-backup-discovery >/dev/null
            declare -F restic-fleet::common::host-name >/dev/null
            declare -F restic-fleet::common::origin-name >/dev/null
            printf "DEFAULT=%s\n" "${REPO_MQTT_ENABLED}"
            REPO_MQTT_ENV_FILE="/nonexistent/missing.env"
            restic-fleet::mqtt::init
            _mqtt::load_env
            restic-fleet::mqtt::publish --retain "test/topic" "{\"ok\":true}"
            printf "NOOP_OK\n"
        ' _ "${MQTT_LIB}"

    assert_success
    assert_output $'DEFAULT=false\nNOOP_OK'
    refute_stderr

    # Explicit REPO_MQTT_ENABLED=false takes precedence over legacy MQTT_ENABLED=true
    run --separate-stderr env "${UNSET_MQTT[@]}" \
        REPO_MQTT_ENABLED="false" MQTT_ENABLED="true" REPO_MQTT_ENV_FILE="/nonexistent/missing.env" \
        PATH="${_empty_bin}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::init
            restic-fleet::mqtt::publish --retain "test/topic" "{\"ok\":true}"
            printf "PRECEDENCE_NOOP=%s\n" "${REPO_MQTT_ENABLED}"
        ' _ "${MQTT_LIB}"
    assert_success
    assert_output "PRECEDENCE_NOOP=false"
    refute_stderr
}

@test "notify-mqtt: Verify mqtt load_env and init handle exports, idempotency, switching, and ciphertext" {
    local _env1="${BATS_TEST_TMPDIR}/mqtt1.env"
    local _env2="${BATS_TEST_TMPDIR}/mqtt2.env"
    local _crypt="${BATS_TEST_TMPDIR}/mqtt-crypt.env"

    cat >"${_env1}" <<'EOF'
MQTT_HOST="broker.example.com"
MQTT_PORT="8883"
MQTT_USERNAME="alice"
EOF
    cat >"${_env2}" <<'EOF'
MQTT_HOST="broker2.example.net"
MQTT_PORT="1883"
EOF
    write_git_crypt_file "${_crypt}"

    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u MQTT_HOST \
        "${BASH}" -euo pipefail -c '
            REPO_MQTT_ENABLED=true
            REPO_MQTT_ENV_FILE="$2"
            source "$1"
            restic-fleet::mqtt::init
            case "$-" in
                *a*) printf "ALLEXPORT_LEAKED\n" ;;
                *) printf "ALLEXPORT_CLEAN\n" ;;
            esac
            printf "EXPORTED=%s\n" "$(bash -c "printf %s \"\${MQTT_HOST}\"")"
            printf "MQTT_HOST=\"changed.example.org\"\n" >"$2"
            _mqtt::load_env
            printf "IDEMPOTENT=%s\n" "${MQTT_HOST}"
            REPO_MQTT_ENV_FILE="$3"
            _mqtt::load_env
            printf "SWITCHED=%s:%s\n" "${MQTT_HOST}" "${MQTT_PORT}"
        ' _ "${MQTT_LIB}" "${_env1}" "${_env2}"

    assert_success
    assert_output - <<'EOF'
ALLEXPORT_CLEAN
EXPORTED=broker.example.com
IDEMPOTENT=broker.example.com
SWITCHED=broker2.example.net:1883
EOF
    assert_stderr --partial "Warning:"

    run --separate-stderr env -u MQTT_ENABLED -u MQTT_ENV_FILE "${BASH}" -euo pipefail -c \
        'REPO_MQTT_ENABLED=true; REPO_MQTT_ENV_FILE="$2"; source "$1"; restic-fleet::mqtt::init' \
        _ "${MQTT_LIB}" "${_crypt}"
    assert_failure
    assert_stderr --partial "binary"

    run --separate-stderr env -u MQTT_ENABLED -u MQTT_ENV_FILE "${BASH}" -euo pipefail -c \
        'REPO_MQTT_ENABLED=true; REPO_MQTT_ENV_FILE="$2"; source "$1"; restic-fleet::mqtt::init' \
        _ "${MQTT_LIB}" "${BATS_TEST_TMPDIR}/does-not-exist.env"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "notify-mqtt: Verify mqtt::resolve_args and mqtt::init build MQTT_ARGS" {
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" MQTT_PORT="8883" MQTT_USERNAME="alice" \
        MQTT_PASSWORD="secret-value" MQTT_CAFILE="/etc/ssl/certs/ca.pem" \
        MQTT_CLIENT_ID="restic-myhost" MQTT_INSECURE="true" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::init
            for _a in "${MQTT_ARGS[@]}"; do printf "[%s]" "${_a}"; done
            printf "\n"
        ' _ "${MQTT_LIB}"
    assert_success
    local _exp="[-h][mqtt.example.com][-p][8883][-u][alice]"
    _exp+="[--cafile][/etc/ssl/certs/ca.pem][-i][restic-myhost][--insecure]"
    assert_output "${_exp}"
    assert_stderr --partial "Warning:"

    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" MQTT_PORT="1883" MQTT_INSECURE="false" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::init
            for _a in "${MQTT_ARGS[@]}"; do printf "[%s]" "${_a}"; done
            printf "\n"
        ' _ "${MQTT_LIB}"
    assert_success
    assert_output "[-h][mqtt.example.com][-p][1883]"
    refute_stderr
}

@test "notify-mqtt: Verify mqtt publish passes flags, buffers stdin safely, handles empty payloads, and checks errors" {
    local _mock_bin="${BATS_TEST_TMPDIR}/pub-bin"
    local _log="${BATS_TEST_TMPDIR}/pub.log"
    local _stdin="${BATS_TEST_TMPDIR}/pub.stdin"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    : >"${_log}"
    : >"${_stdin}"
    local _payload='{"state":"Running","note":"line1\n-leading-dash"}'
    local _pub_cmd='source "$1"; restic-fleet::mqtt::publish --retain '
    _pub_cmd+='"homeassistant/device/restic-backup-myhost/state" "$2"'
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" MQTT_PORT="8883" \
        "${BASH}" -euo pipefail -c "${_pub_cmd}" \
        _ "${MQTT_LIB}" "${_payload}"
    assert_success
    assert_stderr --partial "Warning:"
    local _exp="MOSQUITTO_PUB:[-h][broker.example.com][-p][8883][-r]"
    _exp+="[-t][homeassistant/device/restic-backup-myhost/state][-s]"
    assert_equal "$(cat "${_log}")" "${_exp}"
    assert_equal "$(cat "${_stdin}")" "${_payload}"

    # Leading dash payload and topic after -- are passed safely
    : >"${_log}"
    : >"${_stdin}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish -r -- "-dash/topic" "-not-a-flag"' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" "MOSQUITTO_PUB:[-h][broker.example.com][-r][-t][-dash/topic][-s]"
    assert_equal "$(cat "${_stdin}")" "-not-a-flag"

    # Empty payload uses -n (null message) instead of -s
    : >"${_log}"
    : >"${_stdin}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish --retain "test/clear" ""' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" "MOSQUITTO_PUB:[-h][broker.example.com][-r][-t][test/clear][-n]"

    # Unknown option fails closed
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish --unknown "test/topic" "hi"' _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    # Missing mosquitto_pub fails loudly
    local _empty_bin="${BATS_TEST_TMPDIR}/empty-pub-bin"
    mkdir -p "${_empty_bin}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_empty_bin}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish "test/topic" "hi"' _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "mosquitto_pub"

    # Non-zero mosquitto_pub exit status propagates
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" MOCK_PUB_EXIT=7 \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish "test/topic" "hi"' _ "${MQTT_LIB}"
    assert_failure 7
    assert_stderr --partial "ERROR:"
}

@test "notify-mqtt: Verify mqtt load_env and init reject arguments" {
    local _arg
    for _arg in "-f" "--force" "extra" ""; do
        run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED REPO_MQTT_ENABLED=true \
            "${BASH}" -euo pipefail -c 'source "$1"; _mqtt::load_env "$2"' _ "${MQTT_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"

        run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED REPO_MQTT_ENABLED=false \
            "${BASH}" -euo pipefail -c 'source "$1"; _mqtt::load_env "$2"' _ "${MQTT_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"

        run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED REPO_MQTT_ENABLED=true \
            "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::mqtt::init "$2"' _ "${MQTT_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"

        run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED REPO_MQTT_ENABLED=false \
            "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::mqtt::init "$2"' _ "${MQTT_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done
}

@test "notify-mqtt: Verify common host_name and origin_name metadata helpers across platforms and overrides" {
    local _meta_bin="${BATS_TEST_TMPDIR}/meta-mock-bin"
    local _dsm_ver="${BATS_TEST_TMPDIR}/dsm-VERSION"
    mock_install_hostname "${_meta_bin}"
    mock_install_uname "${_meta_bin}"
    printf 'majorversion="7"\n' >"${_dsm_ver}"

    run --separate-stderr env -u BACKUP_HOST_NAME PATH="${_meta_bin}:${PATH}" "${BASH}" -euo pipefail -c '
        source "$1"
        printf "FQDN=%s\n" "$(
            REPO_HOST_NAME="" MOCK_HOSTNAME="myhost.example.com" \
                restic-fleet::common::host-name
        )"
        printf "SHORT=%s\n" "$(
            REPO_HOST_NAME="" MOCK_HOSTNAME="workstation" \
                restic-fleet::common::host-name
        )"
        printf "OVERRIDE=%s\n" "$(
            REPO_HOST_NAME="custom-host" MOCK_HOSTNAME="ignored.example.com" \
                restic-fleet::common::host-name
        )"
        printf "DARWIN=%s\n" "$(
            MQTT_ORIGIN_NAME="" MOCK_UNAME_S="Darwin" \
                restic-fleet::common::origin-name
        )"
        printf "LINUX=%s\n" "$(
            MQTT_ORIGIN_NAME="" MOCK_UNAME_S="Linux" \
                RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
                restic-fleet::common::origin-name
        )"
        printf "SYNOLOGY=%s\n" "$(
            MQTT_ORIGIN_NAME="" MOCK_UNAME_S="Linux" \
                RESTIC_FLEET_DSM_VERSION_FILE="$2" \
                restic-fleet::common::origin-name
        )"
        printf "ORIGIN_OVR=%s\n" "$(
            MQTT_ORIGIN_NAME="custom-sched" MOCK_UNAME_S="Darwin" \
                restic-fleet::common::origin-name
        )"
    ' _ "${MQTT_LIB}" "${_dsm_ver}"

    assert_success
    assert_output - <<'EOF'
FQDN=myhost
SHORT=workstation
OVERRIDE=custom-host
DARWIN=launchd
LINUX=systemd
SYNOLOGY=systemd
ORIGIN_OVR=custom-sched
EOF
    refute_stderr
}

@test "notify-mqtt: Verify mqtt.sh preflight shares mqtt::resolve_args without loading hooks.sh" {
    local _mock_bin="${BATS_TEST_TMPDIR}/hooks-mqtt-bin"
    local _log="${BATS_TEST_TMPDIR}/hooks-mqtt.log"
    local _stdin="${BATS_TEST_TMPDIR}/hooks-mqtt.stdin"
    local _env_file="${BATS_TEST_TMPDIR}/hooks-mqtt.env"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    cat >"${_env_file}" <<'EOF'
MQTT_HOST="broker.example.com"
MQTT_PORT="8883"
MQTT_USERNAME="alice"
MQTT_PASSWORD="secret"
MQTT_CAFILE="/etc/ssl/ca.pem"
EOF

    local _xdg_report="${BATS_TEST_TMPDIR}/hooks-mqtt.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/hooks-mqtt.body"
    : >"${_log}"
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u MQTT_HOST \
        PATH="${_mock_bin}:${PATH}" \
        REPO_MQTT_ENABLED=true \
        REPO_MQTT_ENV_FILE="${_env_file}" \
        REPO_PREFLIGHT_MQTT=true \
        MQTT_PREFLIGHT_TOPIC="network/wan/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.connected == true'" \
        MOCK_SUB_PAYLOAD='{"connected":true}' \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; [[ -z "${_RESTIC_FLEET_HOOKS_LOADED:-}" ]]; _mqtt::preflight' _ "${MQTT_LIB}"

    assert_success
    refute_stderr
    local _exp="MOSQUITTO_SUB:[-h][broker.example.com][-p][8883][-u][alice]"
    _exp+="[--cafile][/etc/ssl/ca.pem][-N][-t][network/wan/state][-C][1][-W][5]"
    assert_equal "$(cat "${_log}")" "${_exp}"
    run cat "${_xdg_report}"
    assert_output --partial "|DIR0700=1|FILE0600=1"
    assert_equal "$(cat "${_xdg_body}"; printf 'X')" $'-P secret\nX'
}

@test "notify-mqtt: Verify extensions/notify.sh auto-sources restic-fleet, is idempotent, ignores mqtt silently, and defaults to none" {
    local _empty_bin="${BATS_TEST_TMPDIR}/empty-notify-bin"
    local _mock_bin="${BATS_TEST_TMPDIR}/lazy-mqtt-bin"
    local _log="${BATS_TEST_TMPDIR}/lazy-mqtt.log"
    local _stdin="${BATS_TEST_TMPDIR}/lazy-mqtt.stdin"
    mkdir -p "${_empty_bin}"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    run --separate-stderr env \
        -u REPO_NOTIFY_BACKENDS -u REPO_NOTIFY_SEND_ID -u REPO_NOTIFY_MQTT_TOPIC \
        -u REPO_NOTIFY_MQTT_SEVERITIES -u REPO_NOTIFY_CMD \
        -u NOTIFY_BACKENDS -u NOTIFY_SEND_ID -u NOTIFY_MQTT_TOPIC \
        -u NOTIFY_MQTT_SEVERITIES -u NOTIFY_CMD -u REPO_MQTT_ENABLED -u MQTT_ENABLED \
        PATH="${_empty_bin}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$1"
            declare -F restic-fleet::common::err >/dev/null
            declare -F restic-fleet::notify::send >/dev/null
            declare -F restic-fleet::notify::inspect >/dev/null
            ! declare -F restic-fleet::mqtt::publish >/dev/null
            printf "DEFAULT=%s\n" "${REPO_NOTIFY_BACKENDS}"
            restic-fleet::notify::send info "Backup" "Started"
            restic-fleet::notify::send warn "Backup" "Warning"
            restic-fleet::notify::send err "Backup" "Failed"
            ! declare -F restic-fleet::mqtt::publish >/dev/null
            printf "NONE_OK\n"
        ' _ "${NOTIFY_LIB}"

    assert_success
    assert_output $'DEFAULT=none\nNONE_OK'
    refute_stderr

    # notify.sh ignores "mqtt" silently (no warning, does not load mqtt.sh) while running other backends
    : >"${_log}"
    : >"${_stdin}"
    local _exec_script="${BATS_TEST_TMPDIR}/notify-ignore-mqtt.sh"
    write_exec "${_exec_script}" <<EOF
#!${BASH}
printf 'EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${_log}"
EOF
    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_NOTIFY_MQTT_SEVERITIES -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        REPO_NOTIFY_BACKENDS="mqtt exec" REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        REPO_NOTIFY_CMD="${_exec_script}" \
        "${BASH}" -euo pipefail -c '
            cd "$2"
            source "$1"
            ! declare -F restic-fleet::mqtt::publish >/dev/null
            restic-fleet::notify::send err "Backup" "Failed"
            ! declare -F restic-fleet::mqtt::publish >/dev/null
            printf "IGNORED_OK\n"
        ' _ "${NOTIFY_LIB}" "${BATS_TEST_TMPDIR}"

    assert_success
    assert_output "IGNORED_OK"
    refute_stderr
    assert_equal "$(cat "${_log}")" "EXEC:[err][Backup][Failed]"
}

@test "notify-mqtt: Verify notify-send backend maps severities, tracks numeric IDs, and replaces prior notifications" {
    local _mock_bin="${BATS_TEST_TMPDIR}/ns-bin"
    local _log="${BATS_TEST_TMPDIR}/ns.log"
    _make_notify_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    run --separate-stderr env -u REPO_NOTIFY_SEND_ID -u REPO_NOTIFY_SEND_APP \
        -u NOTIFY_BACKENDS -u NOTIFY_SEND_ID -u NOTIFY_SEND_APP \
        PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            REPO_NOTIFY_BACKENDS="notify-send"
            source "$1"
            MOCK_NOTIFY_SEND_OUT="42" restic-fleet::notify::send info "Restic Backup" "Starting backup"
            printf "ID1=%s\n" "${REPO_NOTIFY_SEND_ID}"
            MOCK_NOTIFY_SEND_OUT="not-a-number" restic-fleet::notify::send warn "Restic Backup" "Slow upload"
            printf "ID2=%s\n" "${REPO_NOTIFY_SEND_ID}"
            MOCK_NOTIFY_SEND_OUT="99" restic-fleet::notify::send err "Restic Backup" "Backup failed"
            printf "ID3=%s\n" "${REPO_NOTIFY_SEND_ID}"
        ' _ "${NOTIFY_LIB}"

    assert_success
    assert_output $'ID1=42\nID2=42\nID3=99'
    refute_stderr

    local _exp=$'NOTIFY_SEND:[-u][normal][-a][restic backup][-p][--][Restic Backup][Starting backup]\n'
    _exp+=$'NOTIFY_SEND:[-u][normal][-a][restic backup][-p][-r][42][--][Restic Backup][Slow upload]\n'
    _exp+='NOTIFY_SEND:[-u][critical][-a][restic backup][-p][-r][42][--][Restic Backup][Backup failed]'
    assert_equal "$(cat "${_log}")" "${_exp}"

    # Leading-hyphen title and message are separated from notify-send flags by --
    : >"${_log}"
    run --separate-stderr env -u REPO_NOTIFY_SEND_ID -u REPO_NOTIFY_SEND_APP \
        -u NOTIFY_BACKENDS -u NOTIFY_SEND_ID -u NOTIFY_SEND_APP \
        PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            REPO_NOTIFY_BACKENDS="notify-send"
            source "$1"
            restic-fleet::notify::send info "-leading-title" "-leading-body"
        ' _ "${NOTIFY_LIB}"
    assert_success
    assert_equal "$(cat "${_log}")" \
        "NOTIFY_SEND:[-u][normal][-a][restic backup][-p][--][-leading-title][-leading-body]"
}

@test "notify-mqtt: Verify synology backend invokes synologset1 on all severities and synonotify JSON on err" {
    local _mock_bin="${BATS_TEST_TMPDIR}/syno-bin"
    local _log="${BATS_TEST_TMPDIR}/syno.log"
    _make_notify_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS \
        PATH="${_mock_bin}:${PATH}" \
        REPO_NOTIFY_BACKENDS="synology" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::notify::send info "Backup" "Completed"
            restic-fleet::notify::send warn "Backup" "Retrying lock"
            restic-fleet::notify::send err "Backup \"Daily\"" "Failed at C:\data"
        ' _ "${NOTIFY_LIB}"
    assert_success
    refute_stderr

    run cat "${_log}"
    assert_output --partial 'SYNOLOGSET1:[sys][info][0x11100000][Backup: Completed]'
    assert_output --partial 'SYNOLOGSET1:[sys][warn][0x11100000][Backup: Retrying lock]'
    assert_output --partial 'SYNOLOGSET1:[sys][err][0x11100000][Backup "Daily": Failed at C:\data]'

    assert_equal "$(grep -c '^SYNONOTIFY:' "${_log}")" "1"

    local _synonotify_line
    _synonotify_line="$(grep '^SYNONOTIFY:' "${_log}")"
    run printf '%s\n' "${_synonotify_line}"
    assert_output --partial 'SYNONOTIFY:[DSMSupportFormCustomFailure]['

    local _json_payload="${_synonotify_line#'SYNONOTIFY:[DSMSupportFormCustomFailure]['}"
    _json_payload="${_json_payload%]}"
    assert_equal "$(jq -r '.["%SUBJECT%"]' <<<"${_json_payload}")" 'Backup "Daily"'
    assert_equal "$(jq -r '.["%CONTENT%"]' <<<"${_json_payload}")" 'Failed at C:\data'

    # PATH fallback when default /usr/syno/bin/* does not exist
    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS \
        PATH="${_mock_bin}:${PATH}" REPO_NOTIFY_BACKENDS="synology" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::notify::send err "PathTitle" "PathMsg"' _ "${NOTIFY_LIB}"
    assert_success
    refute_stderr

    run cat "${_log}"
    assert_output --partial 'SYNOLOGSET1:[sys][err][0x11100000][PathTitle: PathMsg]'
    assert_output --partial 'SYNONOTIFY:[DSMSupportFormCustomFailure]'
}

@test "notify-mqtt: Verify mqtt on::alert severity filter, jq JSON escaping, missing jq error, opt-in guards" {
    local _mock_bin="${BATS_TEST_TMPDIR}/nmqtt-bin"
    local _log="${BATS_TEST_TMPDIR}/nmqtt.log"
    local _stdin="${BATS_TEST_TMPDIR}/nmqtt.stdin"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    # Default REPO_NOTIFY_MQTT_SEVERITIES=err skips info/warn and publishes JSON on err
    : >"${_log}"
    : >"${_stdin}"
    local _multiline_msg=$'Failed with "quotes" and \\slash\nline2\ttab'
    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_NOTIFY_MQTT_SEVERITIES -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        REPO_NOTIFY_BACKENDS="mqtt" REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::hook::run on::alert info "InfoTitle" "InfoMsg"
            restic-fleet::hook::run on::alert warn "WarnTitle" "WarnMsg"
            restic-fleet::hook::run on::alert err "Err \"Title\"" "$2"
        ' _ "${MQTT_LIB}" "${_multiline_msg}"
    assert_success
    refute_stderr

    assert_equal "$(wc -l <"${_log}" | tr -d ' ')" "1"
    assert_equal "$(cat "${_log}")" "MOSQUITTO_PUB:[-h][broker.example.com][-t][alerts/restic][-s]"
    local _published
    _published="$(cat "${_stdin}")"
    assert_equal "$(jq -r '.title' <<<"${_published}")" 'Err "Title"'
    assert_equal "$(jq -r '.message' <<<"${_published}")" "${_multiline_msg}"

    # Custom REPO_NOTIFY_MQTT_SEVERITIES="warn err" publishes warn too
    : >"${_log}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        REPO_NOTIFY_BACKENDS="mqtt" REPO_NOTIFY_MQTT_TOPIC="alerts/restic" REPO_NOTIFY_MQTT_SEVERITIES="warn err" \
        "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::hook::run on::alert warn "WarnTitle" "WarnMsg"' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(wc -l <"${_log}" | tr -d ' ')" "1"

    # Missing jq emits an error and skips publishing
    local _no_jq_bin="${BATS_TEST_TMPDIR}/no-jq-bin"
    _make_mqtt_mocks "${_no_jq_bin}" "${_log}" "${_stdin}"
    ln -sf "$(command -v cat)" "${_no_jq_bin}/cat"
    : >"${_log}"
    : >"${_stdin}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_NOTIFY_MQTT_SEVERITIES -u MQTT_ENABLED \
        PATH="${_no_jq_bin}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        REPO_NOTIFY_BACKENDS="mqtt" REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::hook::run on::alert err "Fallback \"Title\" & \\" "$2"' \
        _ "${MQTT_LIB}" "${_multiline_msg}"
    assert_success
    assert_stderr --partial "jq executable not found in PATH."
    assert_equal "$(wc -l <"${_log}" | tr -d ' ')" "0"

    # No-op when REPO_MQTT_ENABLED=false or REPO_NOTIFY_MQTT_TOPIC is empty
    : >"${_log}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_NOTIFY_MQTT_SEVERITIES \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=false MQTT_ENABLED=true \
        REPO_NOTIFY_BACKENDS="mqtt" REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::hook::run on::alert err "T" "M"' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_NOTIFY_MQTT_SEVERITIES -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        REPO_NOTIFY_BACKENDS="mqtt" REPO_NOTIFY_MQTT_TOPIC="" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::hook::run on::alert err "T" "M"' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" ""
}

@test "notify-mqtt: Verify exec notification backend splits REPO_NOTIFY_CMD and treats empty REPO_NOTIFY_CMD as no-op" {
    local _exec_script="${BATS_TEST_TMPDIR}/custom-notify.sh"
    local _log="${BATS_TEST_TMPDIR}/exec.log"

    write_exec "${_exec_script}" <<EOF
#!${BASH}
printf 'EXEC:' >>"${_log}"
for _a in "\$@"; do
    printf '[%s]' "\${_a}" >>"${_log}"
done
printf '\n' >>"${_log}"
EOF

    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        REPO_NOTIFY_BACKENDS="exec" REPO_NOTIFY_CMD="${_exec_script} --tag fleet" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::notify::send warn "Backup Warning" "Disk space low on myhost"' _ "${NOTIFY_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" "EXEC:[--tag][fleet][warn][Backup Warning][Disk space low on myhost]"

    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS \
        REPO_NOTIFY_BACKENDS="exec" REPO_NOTIFY_CMD="" NOTIFY_CMD="${_exec_script}" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::notify::send info "T" "M"' _ "${NOTIFY_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" ""
}

@test "notify-mqtt: Verify composable notification backends run in order with fault isolation on failures" {
    local _mock_bin="${BATS_TEST_TMPDIR}/comp-bin"
    local _log="${BATS_TEST_TMPDIR}/comp.log"
    local _stdin="${BATS_TEST_TMPDIR}/comp.stdin"
    local _exec_script="${BATS_TEST_TMPDIR}/comp-exec.sh"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"
    _make_notify_mocks "${_mock_bin}" "${_log}"
    rm -f "${_mock_bin}/synologset1"

    write_exec "${_exec_script}" <<EOF
#!${BASH}
printf 'EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${_log}"
EOF

    : >"${_log}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_NOTIFY_MQTT_SEVERITIES -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        REPO_NOTIFY_BACKENDS="notify-send unknown-backend synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        REPO_NOTIFY_CMD="${_exec_script}" \
        MOCK_NOTIFY_SEND_EXIT=1 \
        "${BASH}" -euo pipefail -c \
        'source "$1"; source "$2"; restic-fleet::hook::run on::alert err "MultiAlert" "Something broke"' \
        _ "${MQTT_LIB}" "${NOTIFY_LIB}"
    assert_success

    assert_stderr --partial "Warning:"
    assert_stderr --partial "unknown-backend"
    assert_stderr --partial "synologset1"

    run cat "${_log}"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
    assert_output --partial "MOSQUITTO_PUB:[-h][broker.example.com][-t][alerts/restic][-s]"
    assert_output --partial "EXEC:[err][MultiAlert][Something broke]"
}

@test "notify-mqtt: Verify synology backend uses PATH lookup and ignores SYNOLOGY_LOGSET_BIN and SYNOLOGY_NOTIFY_BIN" {
    local _mock_bin="${BATS_TEST_TMPDIR}/syno-ignore-bin"
    local _log="${BATS_TEST_TMPDIR}/syno-ignore.log"
    local _wrong_bin="${BATS_TEST_TMPDIR}/syno-wrong-bin"
    local _empty_bin="${BATS_TEST_TMPDIR}/syno-empty-bin"
    mkdir -p "${_empty_bin}"
    _make_notify_mocks "${_mock_bin}" "${_log}"
    mock_write_stub --bin "${_wrong_bin}" --name synologset1 --log "${_log}" --tag WRONG_LOGSET
    mock_write_stub --bin "${_wrong_bin}" --name synonotify --log "${_log}" --tag WRONG_NOTIFY

    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS \
        PATH="${_mock_bin}:${PATH}" \
        REPO_NOTIFY_BACKENDS="synology" \
        SYNOLOGY_LOGSET_BIN="${_wrong_bin}/synologset1" \
        SYNOLOGY_NOTIFY_BIN="/nonexistent/synonotify" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::notify::send err "DiskAlert" "Pool degraded"' _ "${NOTIFY_LIB}"
    assert_success
    refute_stderr

    run cat "${_log}"
    assert_output --partial "SYNOLOGSET1:[sys][err][0x11100000][DiskAlert: Pool degraded]"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
    refute_output --partial "WRONG_LOGSET"
    refute_output --partial "WRONG_NOTIFY"

    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS \
        PATH="${_empty_bin}" \
        REPO_NOTIFY_BACKENDS="synology" \
        SYNOLOGY_LOGSET_BIN="${_mock_bin}/synologset1" \
        SYNOLOGY_NOTIFY_BIN="${_mock_bin}/synonotify" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::notify::send err "MissingBins" "Should warn"' _ "${NOTIFY_LIB}"
    assert_success
    assert_stderr --partial \
        "synology backend enabled, but synologset1 executable was not found: /usr/syno/bin/synologset1"
    assert_stderr --partial \
        "synology backend enabled, but synonotify executable was not found: /usr/syno/bin/synonotify"
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS \
        PATH="${_mock_bin}:${PATH}" \
        REPO_NOTIFY_BACKENDS="synology" \
        MOCK_SYNOLOGSET_EXIT=2 \
        MOCK_SYNONOTIFY_EXIT=3 \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::notify::send err "FailExit" "Non-zero tools"' _ "${NOTIFY_LIB}"
    assert_success
    assert_stderr --partial "synologset1 failed (exit 2)."
    assert_stderr --partial "synonotify failed (exit 3)."
}

@test "notify-mqtt: Verify REPO_MQTT_ENV_FILE is sourced once per run" {
    local _mock_bin="${BATS_TEST_TMPDIR}/once-bin"
    local _log="${BATS_TEST_TMPDIR}/once.log"
    local _stdin="${BATS_TEST_TMPDIR}/once.stdin"
    local _count_file="${BATS_TEST_TMPDIR}/source-count.log"
    local _env_file="${BATS_TEST_TMPDIR}/once-mqtt.env"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    cat >"${_env_file}" <<EOF
printf 'SOURCED\n' >>"${_count_file}"
MQTT_HOST="broker.example.com"
MQTT_PORT="8883"
MQTT_PREFLIGHT_TOPIC="network/wan/state"
MQTT_PREFLIGHT_CMD="jq -e '.connected == true'"
EOF

    # 1. Full run across mqtt::init, _mqtt::preflight, mqtt::publish, and on::alert sources once
    : >"${_count_file}"
    : >"${_log}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u MQTT_HOST \
        PATH="${_mock_bin}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        REPO_MQTT_ENV_FILE="${_env_file}" \
        REPO_PREFLIGHT_MQTT="true" \
        REPO_NOTIFY_BACKENDS="mqtt" \
        REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        MOCK_SUB_PAYLOAD='{"connected":true}' \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            restic-fleet::mqtt::init
            _mqtt::preflight
            restic-fleet::mqtt::publish --retain "test/state" "{\"state\":\"Running\"}"
            restic-fleet::hook::run on::alert err "Backup" "Failed"
        ' _ "${REPO_ROOT}/src/bin/restic-fleet" "${REPO_ROOT}/src/lib/extensions"
    assert_success
    assert_stderr --partial "Warning:"
    assert_equal "$(wc -l <"${_count_file}" | tr -d ' \t\n')" "1"

    # 2. Pre-flight only (REPO_MQTT_ENABLED=false) across repeated calls sources once
    : >"${_count_file}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u MQTT_HOST \
        PATH="${_mock_bin}:${PATH}" \
        REPO_MQTT_ENABLED="false" \
        REPO_MQTT_ENV_FILE="${_env_file}" \
        REPO_PREFLIGHT_MQTT="true" \
        MOCK_SUB_PAYLOAD='{"connected":true}' \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            _mqtt::preflight
            _mqtt::preflight
            restic-fleet::mqtt::resolve-args
            _mqtt::load_env
        ' _ "${REPO_ROOT}/src/bin/restic-fleet" "${REPO_ROOT}/src/lib/extensions"
    assert_success
    assert_stderr --partial "Warning:"
    assert_equal "$(wc -l <"${_count_file}" | tr -d ' \t\n')" "1"

    # 3. mqtt notification backend active (REPO_MQTT_ENABLED=false) sources once on resolver calls
    : >"${_count_file}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u MQTT_HOST \
        REPO_MQTT_ENABLED="false" \
        REPO_PREFLIGHT_MQTT="false" \
        REPO_NOTIFY_BACKENDS="notify-send mqtt" \
        REPO_MQTT_ENV_FILE="${_env_file}" \
        "${BASH}" -euo pipefail -c '
            source "$1/mqtt.sh"
            _mqtt::load_env
            restic-fleet::mqtt::resolve-args
            restic-fleet::mqtt::resolve-args
        ' _ "${REPO_ROOT}/src/lib/extensions"
    assert_success
    assert_stderr --partial "Warning:"
    assert_equal "$(wc -l <"${_count_file}" | tr -d ' \t\n')" "1"

    # 4. All MQTT features disabled never sources REPO_MQTT_ENV_FILE
    : >"${_count_file}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u MQTT_HOST \
        REPO_MQTT_ENABLED="false" \
        REPO_PREFLIGHT_MQTT="false" \
        REPO_NOTIFY_BACKENDS="none" \
        REPO_MQTT_ENV_FILE="${_env_file}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _mqtt::load_env
            restic-fleet::mqtt::resolve-args
            restic-fleet::mqtt::init
            _mqtt::preflight
        ' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(wc -l <"${_count_file}" | tr -d ' \t\n')" "0"
}

@test "notify-mqtt: Regression: mosquitto_pub argv never contains the MQTT password" {
    local _mock_bin="${BATS_TEST_TMPDIR}/pw-pub-bin"
    local _log="${BATS_TEST_TMPDIR}/pw-pub.log"
    local _stdin="${BATS_TEST_TMPDIR}/pw-pub.stdin"
    local _xdg_report="${BATS_TEST_TMPDIR}/pw-pub.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/pw-pub.body"
    local _caller_xdg="${BATS_TEST_TMPDIR}/caller-xdg"
    mkdir -p "${_caller_xdg}"
    chmod 0755 "${_caller_xdg}"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    local _pw='-lead # '\''quote'\'' "dbl" \slash %s trail '
    : >"${_log}"
    : >"${_stdin}"
    : >"${_xdg_report}"
    rm -f "${_xdg_body}"

    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        XDG_CONFIG_HOME="${_caller_xdg}" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="8883" \
        MQTT_USERNAME="alice" \
        MQTT_PASSWORD="${_pw}" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::publish --retain "test/state" "{\"state\":\"Idle\"}"
            printf "CALLER_XDG=%s\n" "${XDG_CONFIG_HOME}"
        ' _ "${MQTT_LIB}"
    assert_success
    assert_output "CALLER_XDG=${_caller_xdg}"
    assert_stderr --partial "Warning:"

    assert_equal "$(cat "${_log}")" \
        "MOSQUITTO_PUB:[-h][broker.example.com][-p][8883][-u][alice][-r][-t][test/state][-s]"
    run cat "${_log}"
    refute_output --partial "[-P]"
    refute_output --partial "quote"
    assert_equal "$(cat "${_xdg_body}"; printf 'X')" "-P ${_pw}"$'\nX'

    # Empty MQTT_PASSWORD leaves caller XDG_CONFIG_HOME intact for mosquitto_pub
    : >"${_log}"
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        XDG_CONFIG_HOME="${_caller_xdg}" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PASSWORD="" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish "test/plain" "ok"' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_xdg_report}")" "XDG=${_caller_xdg}|DIR0700=0|FILE0600=0"

    # Embedded newline or carriage return in MQTT_PASSWORD fails closed without leaking the secret
    : >"${_log}"
    local _bad_pw
    for _bad_pw in $'top-secret-token\n-h evil.example.com' $'top-secret-token\r-h evil.example.com'; do
        run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
            PATH="${_mock_bin}:${PATH}" \
            REPO_MQTT_ENABLED="true" \
            MQTT_HOST="broker.example.com" \
            MQTT_PASSWORD="${_bad_pw}" \
            "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::mqtt::publish "test/state" "hi"' _ "${MQTT_LIB}"
        assert_failure
        assert_stderr --partial "ERROR:"
        refute_stderr --partial "top-secret-token"
    done
    assert_equal "$(cat "${_log}")" ""
}

@test "notify-mqtt: Verify mosquitto client config file is 0600 and removed after publish" {
    local _mock_bin="${BATS_TEST_TMPDIR}/perm-pub-bin"
    local _log="${BATS_TEST_TMPDIR}/perm-pub.log"
    local _stdin="${BATS_TEST_TMPDIR}/perm-pub.stdin"
    local _xdg_report="${BATS_TEST_TMPDIR}/perm-pub.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/perm-pub.body"
    local _xdg_rt="${BATS_TEST_TMPDIR}/xdg-runtime"
    local _xdg_ww="${BATS_TEST_TMPDIR}/xdg-world-writable"
    local _tmp_dir="${BATS_TEST_TMPDIR}/custom-tmp"
    mkdir -p "${_xdg_rt}" "${_xdg_ww}" "${_tmp_dir}"
    chmod 0700 "${_xdg_rt}" "${_tmp_dir}"
    chmod 0777 "${_xdg_ww}"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    # 1. Under permissive umask 0000, prefers safe XDG_RUNTIME_DIR, enforces 0700/0600, and removes dir
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        XDG_RUNTIME_DIR="${_xdg_rt}/" \
        TMPDIR="${_tmp_dir}" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PASSWORD="secret-perm-check" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c '
            umask 0000
            source "$1"
            source "$2"
            restic-fleet::mqtt::publish "test/topic" "payload"
            printf "REGISTERED=%d\n" "${#BACKUP_TEMP_FILES[@]}"
        ' _ "${REPO_ROOT}/src/bin/restic-fleet" "${REPO_ROOT}/src/lib/extensions/mqtt.sh"
    assert_success
    assert_output "REGISTERED=1"
    assert_stderr --partial "Warning:"

    local _report_line _used_dir
    _report_line="$(cat "${_xdg_report}")"
    _used_dir="${_report_line#XDG=}"
    _used_dir="${_used_dir%%|*}"
    assert_equal "${_used_dir#"${_xdg_rt}/restic-fleet-mqtt."}" "${_used_dir##*/restic-fleet-mqtt.}"
    [[ "${_used_dir}" == "${_xdg_rt}"/restic-fleet-mqtt.* ]]
    assert_equal "${_report_line#*|"${_used_dir}"}" "${_report_line}"
    run printf '%s\n' "${_report_line}"
    assert_output --partial "|DIR0700=1|FILE0600=1"
    assert_path_absent "${_used_dir}"

    # 2. World-writable XDG_RUNTIME_DIR falls back to TMPDIR and cleans up even when mosquitto_pub fails
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        XDG_RUNTIME_DIR="${_xdg_ww}" \
        TMPDIR="${_tmp_dir}/" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PASSWORD="secret-fail-cleanup" \
        MOCK_PUB_EXIT="5" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        "${BASH}" -euo pipefail -c '
            umask 0000
            source "$1"
            restic-fleet::mqtt::publish "test/topic" ""
        ' _ "${MQTT_LIB}"
    assert_failure 5
    assert_stderr --partial "ERROR:"

    _report_line="$(cat "${_xdg_report}")"
    _used_dir="${_report_line#XDG=}"
    _used_dir="${_used_dir%%|*}"
    [[ "${_used_dir}" == "${_tmp_dir}"/restic-fleet-mqtt.* ]]
    run printf '%s\n' "${_report_line}"
    assert_output --partial "|DIR0700=1|FILE0600=1"
    assert_path_absent "${_used_dir}"
}

@test "notify-mqtt: Verify publish works when called again after a locked subshell exited" {
    local _mock_bin="${BATS_TEST_TMPDIR}/subshell-pub-bin"
    local _log="${BATS_TEST_TMPDIR}/subshell-pub.log"
    local _stdin="${BATS_TEST_TMPDIR}/subshell-pub.stdin"
    local _xdg_report="${BATS_TEST_TMPDIR}/subshell-pub.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/subshell-pub.body"
    local _xdg_rt="${BATS_TEST_TMPDIR}/subshell-runtime"
    local _lock_file="${BATS_TEST_TMPDIR}/subshell.lock"
    mkdir -p "${_xdg_rt}"
    chmod 0700 "${_xdg_rt}"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    : >"${_log}"
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        XDG_RUNTIME_DIR="${_xdg_rt}" \
        REPO_LOCK_FILE="${_lock_file}" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_USERNAME="alice" \
        MQTT_PASSWORD="subshell-surviving-secret" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c '
            source "$2"
            source "$1/mqtt.sh"
            _config::install_temp_cleanup_trap
            restic-fleet::mqtt::init

            restic-fleet::mqtt::publish -r "test/state" "{\"seq\":1}"

            _ok_locked() {
                restic-fleet::mqtt::publish -r "test/state" "{\"seq\":2}"
            }
            _lock::run_with_lock --disarmed _ok_locked

            _fail_locked() {
                restic-fleet::mqtt::publish -r "test/state" "{\"seq\":3}"
                return 9
            }
            _sub_rc=0
            _lock::run_with_lock --disarmed _fail_locked || _sub_rc=$?
            [[ "${_sub_rc}" -eq 9 ]]

            restic-fleet::mqtt::publish -r "test/state" "{\"seq\":4}"
            printf "AFTER_SUBSHELL_OK\n"
        ' _ "${REPO_ROOT}/src/lib/extensions" "${REPO_ROOT}/src/bin/restic-fleet"
    assert_success
    assert_output "AFTER_SUBSHELL_OK"
    assert_stderr --partial "Warning:"

    assert_equal "$(wc -l <"${_xdg_report}" | tr -d ' \t\n')" "4"
    assert_equal "$(grep -c '|DIR0700=1|FILE0600=1$' "${_xdg_report}")" "4"
    assert_equal "$(cat "${_xdg_body}"; printf 'X')" $'-P subshell-surviving-secret\nX'
    run cat "${_log}"
    refute_output --partial "[-P]"
    refute_output --partial "subshell-surviving-secret"
    assert_equal "$(find "${_xdg_rt}" -mindepth 1 -maxdepth 1 -name 'restic-fleet-mqtt.*' | wc -l | tr -d ' \t\n')" "0"
}

@test "notify-mqtt: Verify REPO_NOTIFY_CMD does not see RESTIC_FROM_PASSWORD" {
    local _mock_bin="${BATS_TEST_TMPDIR}/notify-sec-bin"
    local _mqtt_log="${BATS_TEST_TMPDIR}/notify-sec-mqtt.log"
    local _mqtt_stdin="${BATS_TEST_TMPDIR}/notify-sec-mqtt.stdin"
    local _xdg_report="${BATS_TEST_TMPDIR}/notify-sec.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/notify-sec.body"
    local _exec_script="${BATS_TEST_TMPDIR}/notify-sec-cmd.sh"
    local _exec_report="${BATS_TEST_TMPDIR}/notify-sec-exec.out"
    _make_mqtt_mocks "${_mock_bin}" "${_mqtt_log}" "${_mqtt_stdin}"

    write_exec "${_exec_script}" <<EOF
#!${BASH}
printf 'ARGS=%s|%s|%s\n' "\$1" "\$2" "\$3" >"${_exec_report}"
printf 'SECRETS=%s|%s|%s|%s|%s\n' \
    "\${MQTT_PASSWORD+set}" \
    "\${RESTIC_FROM_PASSWORD+set}" \
    "\${RESTIC_FROM_PASSWORD_FILE+set}" \
    "\${RESTIC_FROM_PASSWORD_COMMAND+set}" \
    "\${RESTIC_FROM_KEY_HINT+set}" >>"${_exec_report}"
printf 'REPO=%s\n' "\${RESTIC_REPOSITORY:-}" >>"${_exec_report}"
exit "\${MOCK_EXEC_EXIT:-0}"
EOF

    : >"${_mqtt_log}"
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        REPO_NOTIFY_BACKENDS="exec mqtt" \
        REPO_NOTIFY_CMD="${_exec_script}" \
        REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PASSWORD="notify-mqtt-secret" \
        RESTIC_REPOSITORY="rclone:cloud:/restic/cloud" \
        RESTIC_FROM_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/source" \
        RESTIC_FROM_PASSWORD="notify-from-secret" \
        RESTIC_FROM_PASSWORD_FILE="/tmp/notify-from-file" \
        RESTIC_FROM_PASSWORD_COMMAND="echo notify-from-cmd" \
        RESTIC_FROM_KEY_HINT="notify-from-hint" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$2"
            restic-fleet::hook::run on::alert err "Copy Alert" "Replication failed"
            printf "PARENT=%s|%s|%s|%s|%s\n" \
                "${MQTT_PASSWORD}" "${RESTIC_FROM_PASSWORD}" "${RESTIC_FROM_PASSWORD_FILE}" \
                "${RESTIC_FROM_PASSWORD_COMMAND}" "${RESTIC_FROM_KEY_HINT}"
        ' _ "${MQTT_LIB}" "${NOTIFY_LIB}"
    assert_success
    assert_output \
        "PARENT=notify-mqtt-secret|notify-from-secret|/tmp/notify-from-file|echo notify-from-cmd|notify-from-hint"
    assert_stderr --partial "Warning:"

    assert_equal "$(cat "${_exec_report}")" \
        $'ARGS=err|Copy Alert|Replication failed\nSECRETS=||||\nREPO=rclone:cloud:/restic/cloud'
    assert_equal "$(cat "${_mqtt_log}")" "MOSQUITTO_PUB:[-h][broker.example.com][-t][alerts/restic][-s]"
    run cat "${_xdg_report}"
    assert_output --partial "|DIR0700=1|FILE0600=1"
    assert_equal "$(cat "${_xdg_body}"; printf 'X')" $'-P notify-mqtt-secret\nX'

    # Non-zero REPO_NOTIFY_CMD exit still warns and preserves fault isolation
    run --separate-stderr env -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_exec_script}" \
        MOCK_EXEC_EXIT="13" \
        MQTT_PASSWORD="notify-mqtt-secret" \
        RESTIC_FROM_PASSWORD="notify-from-secret" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::notify::send warn "WarnTitle" "WarnMsg"' _ "${NOTIFY_LIB}"
    assert_success
    assert_stderr --partial "Notification command failed (exit 13)."
}

@test "notify-mqtt: Verify verbose publish logs [mqtt] topic, retain flag, state or byte length without leaking payload" {
    local _mock_bin="${BATS_TEST_TMPDIR}/verbose-pub-bin"
    local _log="${BATS_TEST_TMPDIR}/verbose-pub.log"
    local _stdin="${BATS_TEST_TMPDIR}/verbose-pub.stdin"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    # 1. Retained arbitrary payload logs byte length only (never payload text)
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_VERBOSE="1" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::publish -r "homeassistant/device/test/stats" "sensitive-body"
            restic-fleet::mqtt::publish -r "homeassistant/device/test/state" '\''{"state":"Running"}'\''
            restic-fleet::mqtt::publish "homeassistant/device/test/clear" ""
        ' _ "${MQTT_LIB}"
    assert_success
    refute_output
    assert_stderr --partial "[mqtt] published homeassistant/device/test/stats (retained, 14B)"
    assert_stderr --partial "[mqtt] published homeassistant/device/test/state (retained, Running)"
    assert_stderr --partial "[mqtt] published homeassistant/device/test/clear (not retained, empty)"
    refute_stderr --partial "sensitive-body"

    # 2. Quiet mode suppresses verbose publish logs
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_VERBOSE="1" \
        RESTIC_FLEET_QUIET="1" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::publish -r "homeassistant/device/test/state" '\''{"state":"Idle"}'\''
        ' _ "${MQTT_LIB}"
    assert_success
    refute_output
    refute_stderr
}

@test "notify-mqtt: Verify run_client uses RUNTIME_DIRECTORY between XDG_RUNTIME_DIR and TMPDIR" {
    local _mock_bin="${BATS_TEST_TMPDIR}/rt-mqtt-bin"
    local _log="${BATS_TEST_TMPDIR}/rt-mqtt.log"
    local _stdin="${BATS_TEST_TMPDIR}/rt-mqtt.stdin"
    local _xdg_report="${BATS_TEST_TMPDIR}/rt-mqtt.report"
    local _rt_xdg="${BATS_TEST_TMPDIR}/rt-xdg"
    local _rt_sys="${BATS_TEST_TMPDIR}/rt-systemd"
    local _rt_ww="${BATS_TEST_TMPDIR}/rt-ww"
    local _rt_tmp="${BATS_TEST_TMPDIR}/rt-tmp"
    mkdir -p "${_rt_xdg}" "${_rt_sys}" "${_rt_ww}" "${_rt_tmp}"
    chmod 0700 "${_rt_xdg}" "${_rt_sys}" "${_rt_tmp}"
    chmod 0777 "${_rt_ww}"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"

    # 1. RUNTIME_DIRECTORY used when XDG_RUNTIME_DIR is unset (first entry of colon-separated list)
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u XDG_RUNTIME_DIR \
        PATH="${_mock_bin}:${PATH}" \
        RUNTIME_DIRECTORY="${_rt_sys}:${_rt_tmp}" \
        TMPDIR="${_rt_tmp}" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="8883" \
        MQTT_CAFILE="/etc/ssl/certs/ca.pem" \
        MQTT_PASSWORD="rt-secret" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish "test/state" "ok"' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    run cat "${_xdg_report}"
    assert_output --partial "XDG=${_rt_sys}/restic-fleet-mqtt."
    assert_output --partial "DIR0700=1|FILE0600=1"

    # 2. XDG_RUNTIME_DIR takes precedence over RUNTIME_DIRECTORY
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" \
        XDG_RUNTIME_DIR="${_rt_xdg}" \
        RUNTIME_DIRECTORY="${_rt_sys}" \
        TMPDIR="${_rt_tmp}" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="8883" \
        MQTT_CAFILE="/etc/ssl/certs/ca.pem" \
        MQTT_PASSWORD="rt-secret" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish "test/state" "ok"' _ "${MQTT_LIB}"
    assert_success
    run cat "${_xdg_report}"
    assert_output --partial "XDG=${_rt_xdg}/restic-fleet-mqtt."

    # 3. World-writable RUNTIME_DIRECTORY falls back to TMPDIR
    : >"${_xdg_report}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED -u XDG_RUNTIME_DIR \
        PATH="${_mock_bin}:${PATH}" \
        RUNTIME_DIRECTORY="${_rt_ww}" \
        TMPDIR="${_rt_tmp}" \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="8883" \
        MQTT_CAFILE="/etc/ssl/certs/ca.pem" \
        MQTT_PASSWORD="rt-secret" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::mqtt::publish "test/state" "ok"' _ "${MQTT_LIB}"
    assert_success
    run cat "${_xdg_report}"
    assert_output --partial "XDG=${_rt_tmp}/restic-fleet-mqtt."
}

@test "notify-mqtt: Verify resolve_args warns without failing on inconsistent MQTT TLS settings" {
    # 1. Port 8883 without MQTT_CAFILE warns and succeeds
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="8883" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::mqtt::init' _ "${MQTT_LIB}"
    assert_success
    assert_stderr --partial "8883"
    assert_stderr --partial "MQTT_CAFILE"

    # 2. MQTT_PASSWORD without TLS warns and succeeds
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="1883" \
        MQTT_PASSWORD="plaintext-secret" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::mqtt::init' _ "${MQTT_LIB}"
    assert_success
    assert_stderr --partial "MQTT_PASSWORD"
    assert_stderr --partial "TLS"

    # 3. MQTT_INSECURE=true together with MQTT_CAFILE warns and succeeds
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="8883" \
        MQTT_CAFILE="/etc/ssl/certs/ca.pem" \
        MQTT_INSECURE="true" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::mqtt::init' _ "${MQTT_LIB}"
    assert_success
    assert_stderr --partial "MQTT_INSECURE"
    assert_stderr --partial "MQTT_CAFILE"

    # 4. Consistent TLS config (8883 + CAFILE + password + INSECURE=false) emits no warnings
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="broker.example.com" \
        MQTT_PORT="8883" \
        MQTT_CAFILE="/etc/ssl/certs/ca.pem" \
        MQTT_PASSWORD="tls-secret" \
        MQTT_INSECURE="false" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::mqtt::init' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
}

@test "notify: Regression: inspect filters out mqtt and none without pathname globbing" {
    local _work="${BATS_TEST_TMPDIR}/inspect-work"
    mkdir -p "${_work}"
    : >"${_work}/decoy-file"

    cat >"${_work}/mqtt-only.env" <<'EOF'
REPO_NOTIFY_BACKENDS="mqtt"
EOF
    cat >"${_work}/mixed.env" <<'EOF'
REPO_NOTIFY_BACKENDS="none mqtt notify-send exec"
EOF
    cat >"${_work}/glob.env" <<'EOF'
REPO_NOTIFY_BACKENDS="*"
EOF

    run --separate-stderr "${BASH}" -euo pipefail -c '
        cd "$2"
        source "$1"
        restic-fleet::notify::inspect "$2/mqtt-only.env"
    ' _ "${NOTIFY_LIB}" "${_work}"
    assert_success
    assert_output ""
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c '
        cd "$2"
        source "$1"
        restic-fleet::notify::inspect "$2/mixed.env"
    ' _ "${NOTIFY_LIB}" "${_work}"
    assert_success
    assert_output "OK: notify: mixed.env (backends=notify-send exec)"
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c '
        cd "$2"
        source "$1"
        restic-fleet::notify::inspect "$2/glob.env"
    ' _ "${NOTIFY_LIB}" "${_work}"
    assert_success
    assert_output "OK: notify: glob.env (backends=*)"
    refute_stderr
}

@test "notify-mqtt: Verify exact literal JSON schemas for MQTT alert, synonotify, and on_event filtering" {
    local _mock_bin="${BATS_TEST_TMPDIR}/schema-bin"
    local _log="${BATS_TEST_TMPDIR}/schema.log"
    local _stdin="${BATS_TEST_TMPDIR}/schema.stdin"
    _make_mqtt_mocks "${_mock_bin}" "${_log}" "${_stdin}"
    _make_notify_mocks "${_mock_bin}" "${_log}"

    # 1. MQTT alert payload has exact keys {"title","message"} (no severity key)
    : >"${_log}"
    : >"${_stdin}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u REPO_NOTIFY_MQTT_SEVERITIES -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        REPO_NOTIFY_BACKENDS="mqtt" REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::hook::run on::alert err "Alert \"1\"" "Line 1\nLine 2"' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_stdin}")" '{"title":"Alert \"1\"","message":"Line 1\\nLine 2"}'

    # 2. Synology synonotify payload has exact keys {"%SUBJECT%","%CONTENT%"}
    : >"${_log}"
    run --separate-stderr env -u NOTIFY_BACKENDS \
        PATH="${_mock_bin}:${PATH}" REPO_NOTIFY_BACKENDS="synology" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::notify::send err "Backup \"1\"" "Path C:\\data"' _ "${NOTIFY_LIB}"
    assert_success
    refute_stderr
    local _syno_line
    _syno_line="$(grep '^SYNONOTIFY:' "${_log}")"
    assert_equal "${_syno_line}" \
        'SYNONOTIFY:[DSMSupportFormCustomFailure][{"%SUBJECT%":"Backup \"1\"","%CONTENT%":"Path C:\\data"}]'

    # 3. _mqtt::on_event ignores invalid states and unknown scopes, and emits unquoted next_start null
    : >"${_log}"
    : >"${_stdin}"
    run --separate-stderr env "${UNSET_MQTT[@]}" -u MQTT_ENABLED \
        PATH="${_mock_bin}:${PATH}" REPO_MQTT_ENABLED=true MQTT_HOST="broker.example.com" \
        HASS_BACKUP_STATE_TOPIC="homeassistant/device/restic-backup-myhost-srv-primary/state" \
        HASS_BACKUP_NEXT_START_TOPIC="homeassistant/device/restic-backup-myhost-srv-primary/next_start" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _mqtt::on_event "{\"type\":\"state\",\"data\":{\"scope\":\"backup\",\"phase\":\"job\",\"state\":\"Bogus\"}}"
            _mqtt::on_event "{\"type\":\"state\",\"data\":{\"scope\":\"unknown\",\"phase\":\"job\",\"state\":\"Idle\"}}"
            _mqtt::on_event "{\"type\":\"next_run\",\"data\":{\"next_run\":null}}"
        ' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(wc -l <"${_log}" | tr -d ' ')" "1"
    assert_equal "$(cat "${_log}")" \
        "MOSQUITTO_PUB:[-h][broker.example.com][-r][-t][homeassistant/device/restic-backup-myhost-srv-primary/next_start][-s]"
    assert_equal "$(cat "${_stdin}")" "null"
}
