#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    FLEET_BIN="${REPO_ROOT}/src/bin/restic-fleet"
    HOOKS_LIB="${REPO_ROOT}/src/lib/extensions/hooks.sh"
    MQTT_LIB="${REPO_ROOT}/src/lib/extensions/mqtt.sh"
    NM_ONLINE_LIB="${REPO_ROOT}/src/lib/extensions/nm-online.sh"
}

_make_hook_mocks() {
    local _bin_dir="$1"
    local _log_file="$2"
    mock_write_stub --bin "${_bin_dir}" --name nm-online --log "${_log_file}" --tag NM_ONLINE \
        --exit-var MOCK_NM_EXIT
    mock_write_stub --bin "${_bin_dir}" --name mosquitto_sub --log "${_log_file}" --tag MOSQUITTO_SUB \
        --out-var MOCK_MQTT_PAYLOAD --exit-var MOCK_MQTT_EXIT --pre-log-stdin <<'EOF'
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

_run_lib_fn() {
    local _lib="$1"
    local _fn="$2"
    shift 2
    run --separate-stderr env \
        -u BACKUP_PREFLIGHT_NM_ONLINE -u BACKUP_PREFLIGHT_NM_ONLINE_ARGS \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC \
        -u BACKUP_PREFLIGHT_MQTT_CMD -u BACKUP_PREFLIGHT_MQTT_TIMEOUT \
        -u BACKUP_PREFLIGHT_CMD -u BACKUP_POST_VERIFY_CMD \
        -u MQTT_ENV_FILE -u MQTT_ENABLED \
        "$@" \
        "${BASH}" -euo pipefail -c 'source "$1"; "$2"' _ "${_lib}" "${_fn}"
}

_run_lib_slot() {
    local _lib="$1"
    local _slot="$2"
    shift 2
    run --separate-stderr env \
        -u BACKUP_PREFLIGHT_NM_ONLINE -u BACKUP_PREFLIGHT_NM_ONLINE_ARGS \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC \
        -u BACKUP_PREFLIGHT_MQTT_CMD -u BACKUP_PREFLIGHT_MQTT_TIMEOUT \
        -u BACKUP_PREFLIGHT_CMD -u BACKUP_POST_VERIFY_CMD \
        -u MQTT_ENV_FILE -u MQTT_ENABLED \
        "$@" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::hook::run "$2"' _ "${_lib}" "${_slot}"
}

@test "hooks: Verify extensions/hooks.sh owns strictly gate::custom and phase::verify and defaults to no-ops" {
    local _empty_bin="${BATS_TEST_TMPDIR}/empty-bin"
    mkdir -p "${_empty_bin}"

    run --separate-stderr env \
        PATH="${_empty_bin}" \
        "${BASH}" -euo pipefail -c '
            unset REPO_PREFLIGHT_NM_ONLINE REPO_PREFLIGHT_NM_ONLINE_ARGS \
                REPO_PREFLIGHT_MQTT MQTT_PREFLIGHT_TOPIC MQTT_PREFLIGHT_CMD \
                MQTT_PREFLIGHT_TIMEOUT REPO_PREFLIGHT_CMD REPO_POST_VERIFY_CMD
            source "$1"
            source "$1"
            declare -F restic-fleet::common::err >/dev/null
            declare -F restic-fleet::hooks::inspect >/dev/null
            declare -F _hooks::preflight_cmd >/dev/null
            declare -F _hooks::post_verify >/dev/null
            ! declare -F _hooks::preflight_nm_online >/dev/null
            ! declare -F _hooks::preflight_mqtt >/dev/null
            ! declare -F restic-fleet::hooks::run_preflight >/dev/null
            ! declare -F restic-fleet::hooks::run_post_verify >/dev/null
            restic-fleet::hook::has gate::custom
            restic-fleet::hook::has phase::verify
            ! restic-fleet::hook::has phase::prereq
            ! restic-fleet::hook::has phase::setup
            ! restic-fleet::hook::has gate::host
            ! restic-fleet::hook::has gate::online
            ! restic-fleet::hook::has on::event
            ! restic-fleet::hook::has on::alert
            [[ -z "${REPO_PREFLIGHT_NM_ONLINE+x}" ]]
            [[ -z "${REPO_PREFLIGHT_MQTT+x}" ]]
            printf "DEFAULTS=%s|%s\n" "${REPO_PREFLIGHT_CMD}" "${REPO_POST_VERIFY_CMD}"
            restic-fleet::hook::run gate::custom
            restic-fleet::hook::run phase::verify
            printf "ALL_NOOP_OK\n"
        ' _ "${HOOKS_LIB}"

    assert_success
    assert_output $'DEFAULTS=|\nALL_NOOP_OK'
    refute_stderr
}

@test "hooks: Verify nm-online pre-flight passes, splits optional args, propagates failures, and fails when missing" {
    local _mock_bin="${BATS_TEST_TMPDIR}/nm-bin"
    local _log="${BATS_TEST_TMPDIR}/nm.log"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    _run_lib_fn "${NM_ONLINE_LIB}" _nm_online::run \
        PATH="${_mock_bin}:${PATH}" REPO_PREFLIGHT_NM_ONLINE="true"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" "NM_ONLINE:[-q]"

    : >"${_log}"
    _run_lib_fn "${NM_ONLINE_LIB}" _nm_online::run \
        PATH="${_mock_bin}:${PATH}" REPO_PREFLIGHT_NM_ONLINE="true" REPO_PREFLIGHT_NM_ONLINE_ARGS=""
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" "NM_ONLINE:"

    : >"${_log}"
    _run_lib_fn "${NM_ONLINE_LIB}" _nm_online::run \
        PATH="${_mock_bin}:${PATH}" REPO_PREFLIGHT_NM_ONLINE="true" REPO_PREFLIGHT_NM_ONLINE_ARGS="-q -t 30"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" "NM_ONLINE:[-q][-t][30]"

    : >"${_log}"
    _run_lib_fn "${NM_ONLINE_LIB}" _nm_online::run \
        PATH="${_mock_bin}:${PATH}" REPO_PREFLIGHT_NM_ONLINE="true" MOCK_NM_EXIT="2"
    assert_failure 2
    assert_stderr --partial "ERROR:"

    local _empty_bin="${BATS_TEST_TMPDIR}/no-nm-bin"
    mkdir -p "${_empty_bin}"
    _run_lib_fn "${NM_ONLINE_LIB}" _nm_online::run \
        PATH="${_empty_bin}" REPO_PREFLIGHT_NM_ONLINE="true"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "hooks: Verify MQTT pre-flight check evaluates generic commands on free-form and JSON payloads" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mqtt-bin"
    local _log="${BATS_TEST_TMPDIR}/mqtt.log"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    # JSON payload inspected via jq -e (command stdout is discarded so agent stdout stays clean)
    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/network/primary" \
        MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'" \
        MQTT_HOST="mqtt.example.com" \
        MQTT_PORT="8883" \
        MOCK_MQTT_PAYLOAD='{"wire_connected":true}'
    assert_success
    assert_output ""
    assert_stderr --partial "Warning:"
    assert_equal "$(cat "${_log}")" \
        "MOSQUITTO_SUB:[-h][mqtt.example.com][-p][8883][-N][-t][status/network/primary][-C][1][-W][5]"

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/network/primary" \
        MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'" \
        MQTT_PREFLIGHT_TIMEOUT="12" \
        MOCK_MQTT_PAYLOAD='{"wire_connected":false}'
    assert_failure 1
    assert_output ""
    assert_stderr --partial "ERROR:"
    run cat "${_log}"
    assert_output --partial "[-W][12]"

    # Free-form non-JSON plain-text and multi-line payloads (propagating exact non-zero exit code)
    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan/mode" \
        MQTT_PREFLIGHT_CMD="grep -Fx 'wired'" \
        MOCK_MQTT_PAYLOAD="wired"
    assert_success
    assert_output ""
    refute_stderr

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan/mode" \
        MQTT_PREFLIGHT_CMD='grep -Fx "metered=0" || exit 19' \
        MOCK_MQTT_PAYLOAD=$'link=lte\nmetered=1'
    assert_failure 19
    assert_output ""
    assert_stderr --partial "Pre-flight MQTT check failed for topic 'status/wan/mode' (exit 19)."

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/network/primary" \
        MQTT_PREFLIGHT_CMD="true" \
        MOCK_MQTT_PAYLOAD=""
    assert_failure
    assert_stderr --partial "ERROR:"

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/network/primary" \
        MQTT_PREFLIGHT_CMD="true" \
        MOCK_MQTT_EXIT="27" \
        MOCK_MQTT_PAYLOAD="online"
    assert_failure 27
    assert_stderr --partial "ERROR:"

    # Triggered via REPO_PREFLIGHT_MQTT=true when topic and cmd are configured
    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan/state" \
        MQTT_PREFLIGHT_CMD='jq -e '\''.link == "wired"'\''' \
        MOCK_MQTT_PAYLOAD='{"link":"wired"}'
    assert_success
    refute_stderr
    run cat "${_log}"
    assert_output --partial "[-t][status/wan/state]"

    # Fails closed when REPO_PREFLIGHT_MQTT=true lacks topic+cmd
    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="" \
        MQTT_PREFLIGHT_CMD=""
    assert_failure
    assert_stderr --partial "MQTT_PREFLIGHT_TOPIC"
    assert_stderr --partial "MQTT_PREFLIGHT_CMD"
    assert_equal "$(cat "${_log}")" ""

    # Config errors: missing topic, missing cmd, invalid timeout
    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="" \
        MQTT_PREFLIGHT_CMD="jq -e '.online == true'"
    assert_failure
    assert_stderr --partial "MQTT_PREFLIGHT_TOPIC"
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan/state" \
        MQTT_PREFLIGHT_CMD=""
    assert_failure
    assert_stderr --partial "MQTT_PREFLIGHT_CMD"
    assert_equal "$(cat "${_log}")" ""

    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.online == true'" \
        MQTT_PREFLIGHT_TIMEOUT="0"
    assert_failure
    assert_stderr --partial "MQTT_PREFLIGHT_TIMEOUT"
}

@test "hooks: Verify MQTT pre-flight resolves structured MQTT_* fields, ignores MQTT_PUB_ARGS, and checks binaries" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mqtt-ca-bin"
    local _log="${BATS_TEST_TMPDIR}/mqtt-ca.log"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_HOST="mqtt.example.com" \
        MQTT_PORT="8883" \
        MQTT_CAFILE="/etc/ssl/ca bundle.pem" \
        MOCK_MQTT_PAYLOAD='{"ok":true}'
    assert_success
    refute_stderr
    local _exp="MOSQUITTO_SUB:[-h][mqtt.example.com][-p][8883][--cafile][/etc/ssl/ca bundle.pem]"
    _exp+="[-N][-t][status/wan][-C][1][-W][5]"
    assert_equal "$(cat "${_log}")" "${_exp}"

    # Structured auth, client ID, and --insecure flags without hooks.sh
    local _xdg_report="${BATS_TEST_TMPDIR}/mqtt-ca.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/mqtt-ca.body"
    : >"${_log}"
    : >"${_xdg_report}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_HOST="broker.example.org" \
        MQTT_USERNAME="alice" \
        MQTT_PASSWORD="my secret" \
        MQTT_CLIENT_ID="gate-myhost" \
        MQTT_INSECURE="true" \
        MOCK_MQTT_PAYLOAD='{"ok":true}' \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}"
    assert_success
    assert_stderr --partial "Warning:"
    _exp="MOSQUITTO_SUB:[-h][broker.example.org][-u][alice][-i][gate-myhost][--insecure]"
    _exp+="[-N][-t][status/wan][-C][1][-W][5]"
    assert_equal "$(cat "${_log}")" "${_exp}"
    run cat "${_xdg_report}"
    assert_output --partial "|DIR0700=1|FILE0600=1"
    assert_equal "$(cat "${_xdg_body}"; printf 'X')" $'-P my secret\nX'

    # Ignores removed MQTT_PUB_ARGS (including embedded --cafile flags)
    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_PUB_ARGS="-h ignored.example.org -p 1883 --cafile /etc/ssl/existing.pem" \
        MQTT_HOST="mqtt.example.com" \
        MQTT_CAFILE="/etc/ssl/other.pem" \
        MOCK_MQTT_PAYLOAD='{"ok":true}'
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" \
        "MOSQUITTO_SUB:[-h][mqtt.example.com][--cafile][/etc/ssl/other.pem][-N][-t][status/wan][-C][1][-W][5]"

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        -u MQTT_HOST -u MQTT_PORT -u MQTT_CAFILE \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_PUB_ARGS="-h ignored.example.org --cafile=/etc/ssl/existing.pem" \
        MOCK_MQTT_PAYLOAD='{"ok":true}'
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" \
        "MOSQUITTO_SUB:[-N][-t][status/wan][-C][1][-W][5]"

    # Propagates REPO_MQTT_ENV_FILE load errors without running mosquitto_sub
    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        REPO_MQTT_ENV_FILE="${BATS_TEST_TMPDIR}/missing-preflight.env" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_equal "$(cat "${_log}")" ""

    local _jq_only_bin="${BATS_TEST_TMPDIR}/jq-only-bin"
    mkdir -p "${_jq_only_bin}"
    ln -s "$(command -v jq)" "${_jq_only_bin}/jq"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_jq_only_bin}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'"
    assert_failure
    assert_stderr --partial "ERROR:"

    # Free-form command works with only mosquitto_sub on PATH (no jq binary required)
    local _sub_only_bin="${BATS_TEST_TMPDIR}/sub-only-bin"
    _make_hook_mocks "${_sub_only_bin}" "${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        -u MQTT_PASSWORD \
        PATH="${_sub_only_bin}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD='read -r state && [[ "${state}" == "online" ]]' \
        MOCK_MQTT_PAYLOAD="online"
    assert_success
    refute_stderr

    # Command invoking missing jq fails closed and propagates exit 127
    run -127 --separate-stderr env \
        -u MQTT_PASSWORD -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        PATH="${_sub_only_bin}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MOCK_MQTT_PAYLOAD='{"ok":true}' \
        "${BASH}" -euo pipefail -c 'source "$1"; "$2"' _ "${MQTT_LIB}" _mqtt::preflight
    assert_failure 127
    assert_stderr --partial "ERROR:"
}

@test "hooks: Verify pre-flight gate order is nm-online -> mqtt -> hooks even when REPO_EXTENSIONS is reversed" {
    local _mock_bin="${BATS_TEST_TMPDIR}/orch-bin"
    local _log="${BATS_TEST_TMPDIR}/orch.log"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    run --separate-stderr env \
        -u BACKUP_PREFLIGHT_NM_ONLINE -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_CMD \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_ENV_NAME="primary-infra" \
        REPO_EXTENSIONS="hooks mqtt nm-online" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MOCK_MQTT_PAYLOAD='{"ok":true}' \
        REPO_PREFLIGHT_CMD="printf 'CUSTOM_CMD:%s\n' \"\${RESTIC_FLEET_ENV_NAME}\" >>\"${_log}\"" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            _common::run_preflight "Restic Backup: srv/primary-infra@myhost"
        ' _ "${FLEET_BIN}" "${REPO_ROOT}/src/lib/extensions"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" \
        $'NM_ONLINE:[-q]\nMOSQUITTO_SUB:[-N][-t][status/wan][-C][1][-W][5]\nCUSTOM_CMD:primary-infra'

    : >"${_log}"
    run --separate-stderr env \
        -u BACKUP_PREFLIGHT_NM_ONLINE -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_CMD \
        PATH="${_mock_bin}:${PATH}" \
        REPO_EXTENSIONS="hooks mqtt nm-online" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        MOCK_NM_EXIT="1" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MOCK_MQTT_PAYLOAD='{"ok":true}' \
        REPO_PREFLIGHT_CMD="printf 'CUSTOM_CMD\n' >>\"${_log}\"" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            _common::run_preflight "Restic Backup: srv/primary-infra@myhost"
        ' _ "${FLEET_BIN}" "${REPO_ROOT}/src/lib/extensions"
    assert_failure
    assert_stderr --partial "ERROR:"
    run cat "${_log}"
    refute_output --partial "MOSQUITTO_SUB"
    refute_output --partial "CUSTOM_CMD"

    _run_lib_fn "${HOOKS_LIB}" _hooks::preflight_cmd REPO_PREFLIGHT_CMD="exit 42"
    assert_failure 42
    assert_stderr --partial "ERROR:"
}

@test "hooks: Verify post-upload verification hook handles empty, passing, and failing commands" {
    _run_lib_slot "${HOOKS_LIB}" phase::verify REPO_POST_VERIFY_CMD=""
    assert_success
    refute_stderr

    local _verify_marker="${BATS_TEST_TMPDIR}/post-verify.out"
    local _verify_cmd="printf '%s|%s\n' \"\${RESTIC_FLEET_ENV_NAME}\""
    _verify_cmd+=" \"\${RESTIC_REPOSITORY}\" >\"${_verify_marker}\""
    _run_lib_slot "${HOOKS_LIB}" phase::verify \
        RESTIC_REPOSITORY="s3:https://example.com/bucket" \
        RESTIC_FLEET_ENV_NAME="cloud-infra" \
        REPO_POST_VERIFY_CMD="${_verify_cmd}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_verify_marker}")" "cloud-infra|s3:https://example.com/bucket"

    _run_lib_slot "${HOOKS_LIB}" phase::verify REPO_POST_VERIFY_CMD="exit 7"
    assert_failure 7
    assert_stderr --partial "ERROR:"
}

@test "hooks: Verify preflight_cmd and post_verify reject positional arguments" {
    local _marker="${BATS_TEST_TMPDIR}/unexpected-hook.ran"

    local _arg
    for _arg in "printf 'ARG\n' >\"${_marker}\"" ""; do
        run --separate-stderr env -u BACKUP_PREFLIGHT_CMD REPO_PREFLIGHT_CMD="printf 'ENV\n' >\"${_marker}\"" \
            "${BASH}" -euo pipefail -c 'source "$1"; _hooks::preflight_cmd "$2"' \
            _ "${HOOKS_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"
        [[ ! -e "${_marker}" ]]

        run --separate-stderr env -u BACKUP_POST_VERIFY_CMD REPO_POST_VERIFY_CMD="printf 'ENV\n' >\"${_marker}\"" \
            "${BASH}" -euo pipefail -c 'source "$1"; _hooks::post_verify "$2"' \
            _ "${HOOKS_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"
        [[ ! -e "${_marker}" ]]
    done
}

@test "hooks: Verify REPO_PREFLIGHT_MQTT without topic or cmd fails with a clear message" {
    local _mock_bin="${BATS_TEST_TMPDIR}/missing-vars-bin"
    local _log="${BATS_TEST_TMPDIR}/missing-vars.log"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="" \
        BACKUP_PREFLIGHT_MQTT_TOPIC="status/legacy/ignored" \
        MQTT_PREFLIGHT_CMD="jq -e '.online == true'"
    assert_failure
    assert_stderr --partial "MQTT_PREFLIGHT_TOPIC"
    refute_stderr --partial "MQTT_PREFLIGHT_CMD"
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan/state" \
        MQTT_PREFLIGHT_CMD="" \
        BACKUP_PREFLIGHT_MQTT_CMD="true"
    assert_failure
    assert_stderr --partial "MQTT_PREFLIGHT_CMD"
    refute_stderr --partial "MQTT_PREFLIGHT_TOPIC"
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    run --separate-stderr env \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="" \
        MQTT_PREFLIGHT_CMD="" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            _common::run_preflight "Restic Backup: srv/cloud@myhost"
        ' _ "${FLEET_BIN}" "${REPO_ROOT}/src/lib/extensions"
    assert_failure
    assert_stderr --partial "MQTT_PREFLIGHT_TOPIC"
    assert_stderr --partial "MQTT_PREFLIGHT_CMD"
    assert_equal "$(cat "${_log}")" ""
}

@test "hooks: Verify topic and cmd alone never gate" {
    local _mock_bin="${BATS_TEST_TMPDIR}/passive-bin"
    local _min_bin="${BATS_TEST_TMPDIR}/passive-min-bin"
    local _log="${BATS_TEST_TMPDIR}/passive.log"
    local _cmd=""
    _make_hook_mocks "${_mock_bin}" "${_log}"
    mkdir -p "${_min_bin}"
    for _cmd in restic date; do
        write_exec "${_min_bin}/${_cmd}" <<EOF
#!${BASH}
exit 0
EOF
    done

    : >"${_log}"
    _run_lib_slot "${MQTT_LIB}" gate::online \
        -u REPO_PREFLIGHT_MQTT \
        PATH="${_mock_bin}:${PATH}" \
        MQTT_PREFLIGHT_TOPIC="status/wan/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.online == true'" \
        MOCK_MQTT_PAYLOAD='{"online":false}'
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" ""

    run --separate-stderr env \
        -u REPO_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT \
        PATH="${_min_bin}" \
        MQTT_PREFLIGHT_TOPIC="status/wan/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.online == true'" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::check_prereqs
            _common::load_optional_libs "$2"
            [[ -z "${_RESTIC_FLEET_HOOKS_LOADED:-}" ]]
            [[ -z "${_RESTIC_FLEET_NM_ONLINE_LOADED:-}" ]]
            [[ -z "${_RESTIC_FLEET_MQTT_LOADED:-}" ]]
        ' _ "${FLEET_BIN}" "${REPO_ROOT}/src/lib/extensions"
    assert_success
    refute_stderr
}

@test "hooks: Verify the pre-flight gate reads broker settings and topic from REPO_MQTT_ENV_FILE" {
    local _mock_bin="${BATS_TEST_TMPDIR}/shared-env-bin"
    local _log="${BATS_TEST_TMPDIR}/shared-env.log"
    local _env_file="${BATS_TEST_TMPDIR}/shared-mqtt.env"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    cat >"${_env_file}" <<'EOF'
MQTT_HOST="mqtt.example.com"
MQTT_PORT="8883"
MQTT_USERNAME="alice"
MQTT_PASSWORD="my secret"
MQTT_CAFILE="/etc/ssl/ca.pem"
MQTT_PREFLIGHT_TOPIC="status/wan/state"
MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'"
MQTT_PREFLIGHT_TIMEOUT="9"
EOF

    # Standalone mqtt.sh (without hooks.sh) loads REPO_MQTT_ENV_FILE before reading topic/cmd/timeout
    local _xdg_report="${BATS_TEST_TMPDIR}/shared-env.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/shared-env.body"
    : >"${_log}"
    : >"${_xdg_report}"
    run --separate-stderr env \
        -u MQTT_HOST -u MQTT_PORT -u MQTT_USERNAME -u MQTT_PASSWORD -u MQTT_CAFILE \
        -u MQTT_PREFLIGHT_TOPIC -u MQTT_PREFLIGHT_CMD -u MQTT_PREFLIGHT_TIMEOUT \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        -u BACKUP_PREFLIGHT_MQTT_TIMEOUT -u MQTT_ENABLED -u MQTT_ENV_FILE \
        PATH="${_mock_bin}:${PATH}" \
        REPO_MQTT_ENABLED="false" \
        REPO_MQTT_ENV_FILE="${_env_file}" \
        REPO_PREFLIGHT_MQTT="true" \
        MOCK_MQTT_PAYLOAD='{"wire_connected":true}' \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            [[ -z "${_RESTIC_FLEET_HOOKS_LOADED:-}" ]]
            _mqtt::preflight
        ' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    local _exp="MOSQUITTO_SUB:[-h][mqtt.example.com][-p][8883][-u][alice]"
    _exp+="[--cafile][/etc/ssl/ca.pem][-N][-t][status/wan/state][-C][1][-W][9]"
    assert_equal "$(cat "${_log}")" "${_exp}"
    run cat "${_xdg_report}"
    assert_output --partial "|DIR0700=1|FILE0600=1"
    assert_equal "$(cat "${_xdg_body}"; printf 'X')" $'-P my secret\nX'

    # common::load_optional_libs + common::run_preflight with REPO_MQTT_ENABLED=false gates on false payload
    : >"${_log}"
    run --separate-stderr env \
        -u MQTT_HOST -u MQTT_PORT -u MQTT_USERNAME -u MQTT_PASSWORD -u MQTT_CAFILE \
        -u MQTT_PREFLIGHT_TOPIC -u MQTT_PREFLIGHT_CMD -u MQTT_PREFLIGHT_TIMEOUT \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        -u BACKUP_PREFLIGHT_MQTT_TIMEOUT -u MQTT_ENABLED -u MQTT_ENV_FILE \
        PATH="${_mock_bin}:${PATH}" \
        REPO_MQTT_ENABLED="false" \
        REPO_MQTT_ENV_FILE="${_env_file}" \
        REPO_PREFLIGHT_MQTT="true" \
        MOCK_MQTT_PAYLOAD='{"wire_connected":false}' \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            [[ -z "${_RESTIC_FLEET_HOOKS_LOADED:-}" ]]
            _common::run_preflight "Restic Backup: srv/cloud@myhost"
        ' _ "${FLEET_BIN}" "${REPO_ROOT}/src/lib/extensions"
    assert_failure
    assert_stderr --partial "Pre-flight MQTT check failed for topic 'status/wan/state'"
    assert_equal "$(cat "${_log}")" "${_exp}"
}

@test "hooks: Regression: mosquitto_sub argv never contains the MQTT password" {
    local _mock_bin="${BATS_TEST_TMPDIR}/pw-sub-bin"
    local _log="${BATS_TEST_TMPDIR}/pw-sub.log"
    local _xdg_report="${BATS_TEST_TMPDIR}/pw-sub.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/pw-sub.body"
    local _caller_xdg="${BATS_TEST_TMPDIR}/caller-sub-xdg"
    mkdir -p "${_caller_xdg}"
    chmod 0755 "${_caller_xdg}"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    local _pw='-gate # '\''quote'\'' "dbl" \slash %s trail '
    : >"${_log}"
    : >"${_xdg_report}"
    rm -f "${_xdg_body}"

    run --separate-stderr env \
        -u REPO_MQTT_ENV_FILE -u MQTT_ENV_FILE -u MQTT_PORT -u MQTT_CAFILE -u MQTT_CLIENT_ID -u MQTT_INSECURE \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        PATH="${_mock_bin}:${PATH}" \
        XDG_CONFIG_HOME="${_caller_xdg}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_HOST="broker.example.org" \
        MQTT_USERNAME="alice" \
        MQTT_PASSWORD="${_pw}" \
        MOCK_MQTT_PAYLOAD='{"ok":true}' \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            [[ -z "${_RESTIC_FLEET_HOOKS_LOADED:-}" ]]
            _mqtt::preflight
            printf "CALLER_XDG=%s\n" "${XDG_CONFIG_HOME}"
        ' _ "${MQTT_LIB}"
    assert_success
    assert_output "CALLER_XDG=${_caller_xdg}"
    assert_stderr --partial "Warning:"

    assert_equal "$(cat "${_log}")" \
        "MOSQUITTO_SUB:[-h][broker.example.org][-u][alice][-N][-t][status/wan][-C][1][-W][5]"
    run cat "${_log}"
    refute_output --partial "[-P]"
    refute_output --partial "quote"
    assert_equal "$(cat "${_xdg_body}"; printf 'X')" "-P ${_pw}"$'\nX'

    # Empty MQTT_PASSWORD leaves caller XDG_CONFIG_HOME intact for mosquitto_sub
    : >"${_log}"
    : >"${_xdg_report}"
    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        -u REPO_MQTT_ENV_FILE -u MQTT_USERNAME -u MQTT_PORT -u MQTT_CAFILE -u MQTT_CLIENT_ID -u MQTT_INSECURE \
        PATH="${_mock_bin}:${PATH}" \
        XDG_CONFIG_HOME="${_caller_xdg}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_HOST="broker.example.org" \
        MQTT_PASSWORD="" \
        MOCK_MQTT_PAYLOAD='{"ok":true}' \
        MOCK_XDG_REPORT_FILE="${_xdg_report}"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_xdg_report}")" "XDG=${_caller_xdg}|DIR0700=0|FILE0600=0"

    # Embedded newline or carriage return in MQTT_PASSWORD fails closed without leaking the secret
    : >"${_log}"
    local _bad_pw
    for _bad_pw in $'gate-secret-token\n-h evil.example.com' $'gate-secret-token\r-h evil.example.com'; do
        _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
            -u REPO_MQTT_ENV_FILE \
            PATH="${_mock_bin}:${PATH}" \
            REPO_PREFLIGHT_MQTT="true" \
            MQTT_PREFLIGHT_TOPIC="status/wan" \
            MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
            MQTT_HOST="broker.example.org" \
            MQTT_PASSWORD="${_bad_pw}" \
            MOCK_MQTT_PAYLOAD='{"ok":true}'
        assert_failure
        assert_stderr --partial "ERROR:"
        refute_stderr --partial "gate-secret-token"
    done
    assert_equal "$(cat "${_log}")" ""
}

@test "hooks: Verify mosquitto client config file is 0600 and removed after preflight" {
    local _mock_bin="${BATS_TEST_TMPDIR}/perm-sub-bin"
    local _log="${BATS_TEST_TMPDIR}/perm-sub.log"
    local _xdg_report="${BATS_TEST_TMPDIR}/perm-sub.xdg"
    local _xdg_body="${BATS_TEST_TMPDIR}/perm-sub.body"
    local _xdg_rt="${BATS_TEST_TMPDIR}/sub-xdg-runtime"
    local _xdg_ww="${BATS_TEST_TMPDIR}/sub-xdg-ww"
    local _tmp_dir="${BATS_TEST_TMPDIR}/sub-custom-tmp"
    mkdir -p "${_xdg_rt}" "${_xdg_ww}" "${_tmp_dir}"
    chmod 0700 "${_xdg_rt}" "${_tmp_dir}"
    chmod 0777 "${_xdg_ww}"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    # 1. Under umask 0000, prefers safe XDG_RUNTIME_DIR, enforces 0700/0600, and removes dir after pass
    : >"${_xdg_report}"
    run --separate-stderr env \
        -u REPO_MQTT_ENV_FILE -u MQTT_ENV_FILE \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        PATH="${_mock_bin}:${PATH}" \
        XDG_RUNTIME_DIR="${_xdg_rt}/" \
        TMPDIR="${_tmp_dir}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_HOST="broker.example.org" \
        MQTT_PASSWORD="preflight-perm-secret" \
        MOCK_MQTT_PAYLOAD='{"ok":true}' \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        MOCK_XDG_BODY_FILE="${_xdg_body}" \
        "${BASH}" -euo pipefail -c '
            umask 0000
            source "$1"
            _mqtt::preflight
        ' _ "${MQTT_LIB}"
    assert_success
    assert_stderr --partial "Warning:"

    local _report_line _used_dir
    _report_line="$(cat "${_xdg_report}")"
    _used_dir="${_report_line#XDG=}"
    _used_dir="${_used_dir%%|*}"
    [[ "${_used_dir}" == "${_xdg_rt}"/restic-fleet-mqtt.* ]]
    run printf '%s\n' "${_report_line}"
    assert_output --partial "|DIR0700=1|FILE0600=1"
    assert_path_absent "${_used_dir}"

    # 2. World-writable XDG_RUNTIME_DIR falls back to TMPDIR and removes dir even when mosquitto_sub fails
    : >"${_xdg_report}"
    run --separate-stderr env \
        -u REPO_MQTT_ENV_FILE -u MQTT_ENV_FILE \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        PATH="${_mock_bin}:${PATH}" \
        XDG_RUNTIME_DIR="${_xdg_ww}" \
        TMPDIR="${_tmp_dir}/" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        MQTT_HOST="broker.example.org" \
        MQTT_PASSWORD="preflight-fail-secret" \
        MOCK_MQTT_EXIT="5" \
        MOCK_XDG_REPORT_FILE="${_xdg_report}" \
        "${BASH}" -euo pipefail -c '
            umask 0000
            source "$1"
            _mqtt::preflight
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

@test "hooks: Verify pre-flight and post-verify hooks do not see MQTT_PASSWORD" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/hook-secrets-cfg"
    local _report="${BATS_TEST_TMPDIR}/hook-secrets.out"
    mkdir -p "${_cfg_dir}"
    chmod 0700 "${_cfg_dir}"

    cat >"${_cfg_dir}/.env.mqtt" <<'EOF'
MQTT_HOST="broker.example.org"
MQTT_PASSWORD="shared-mqtt-secret"
EOF
    cat >"${_cfg_dir}/.env.restic.primary" <<EOF
RESTIC_REPOSITORY="s3:https://example.com/primary"
RESTIC_PASSWORD="target-repo-password"
REPO_MQTT_ENABLED="true"
REPO_MQTT_ENV_FILE="${_cfg_dir}/.env.mqtt"
MQTT_PASSWORD="repo-mqtt-secret"
EOF
    chmod 0600 "${_cfg_dir}/.env.mqtt" "${_cfg_dir}/.env.restic.primary"

    local _probe_cmd="printf '%s|%s|%s|%s|%s\n' "
    _probe_cmd+="\"\${MQTT_PASSWORD+set}\" \"\${RESTIC_FROM_PASSWORD+set}\" "
    _probe_cmd+="\"\${RESTIC_FROM_PASSWORD_FILE+set}\" \"\${RESTIC_FROM_PASSWORD_COMMAND+set}\" "
    _probe_cmd+="\"\${RESTIC_FROM_KEY_HINT+set}\" >>\"${_report}\""

    # 1. Env files sourced via source_env_file and _mqtt::load_env keep MQTT_PASSWORD out of hooks
    : >"${_report}"
    run --separate-stderr env -u MQTT_PASSWORD -u MQTT_ENABLED -u MQTT_ENV_FILE \
        -u BACKUP_PREFLIGHT_CMD -u BACKUP_POST_VERIFY_CMD \
        REPO_PREFLIGHT_CMD="${_probe_cmd}" \
        REPO_POST_VERIFY_CMD="${_probe_cmd}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$2"
            restic-fleet::common::source_env_file "$3/.env.restic.primary"
            _mqtt::load_env
            _hooks::preflight_cmd
            _hooks::post_verify
            printf "IN_PROC=%s\n" "${MQTT_PASSWORD}"
        ' _ "${HOOKS_LIB}" "${MQTT_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "IN_PROC=shared-mqtt-secret"
    refute_stderr
    assert_equal "$(cat "${_report}")" $'||||\n||||'

    # 2. Pre-exported caller MQTT_PASSWORD and RESTIC_FROM_* secrets are unset for hooks only
    : >"${_report}"
    run --separate-stderr env -u BACKUP_PREFLIGHT_CMD -u BACKUP_POST_VERIFY_CMD \
        MQTT_PASSWORD="caller-exported-mqtt-secret" \
        RESTIC_FROM_PASSWORD="caller-from-secret" \
        RESTIC_FROM_PASSWORD_FILE="/tmp/caller-from-file" \
        RESTIC_FROM_PASSWORD_COMMAND="echo caller-from-cmd" \
        RESTIC_FROM_KEY_HINT="caller-from-hint" \
        REPO_PREFLIGHT_CMD="${_probe_cmd}" \
        REPO_POST_VERIFY_CMD="${_probe_cmd}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::hook::run gate::custom
            restic-fleet::hook::run phase::verify
            printf "%s|%s|%s|%s|%s\n" \
                "${MQTT_PASSWORD}" "${RESTIC_FROM_PASSWORD}" "${RESTIC_FROM_PASSWORD_FILE}" \
                "${RESTIC_FROM_PASSWORD_COMMAND}" "${RESTIC_FROM_KEY_HINT}"
        ' _ "${HOOKS_LIB}"
    assert_success
    assert_output \
        "caller-exported-mqtt-secret|caller-from-secret|/tmp/caller-from-file|echo caller-from-cmd|caller-from-hint"
    refute_stderr
    assert_equal "$(cat "${_report}")" $'||||\n||||'

    # 3. MQTT_PREFLIGHT_CMD receives MQTT payload on stdin while MQTT_PASSWORD and RESTIC_FROM_* are unset
    local _mqtt_sec_bin="${BATS_TEST_TMPDIR}/hook-secrets-mqtt-bin"
    local _mqtt_sec_log="${BATS_TEST_TMPDIR}/hook-secrets-mqtt.log"
    _make_hook_mocks "${_mqtt_sec_bin}" "${_mqtt_sec_log}"
    : >"${_report}"
    local _mqtt_probe="read -r body && printf '%s|%s|' \"\${body}\" \"\${RESTIC_REPOSITORY}\" >>\"${_report}\""
    _mqtt_probe+=" && ${_probe_cmd}"
    run --separate-stderr env \
        -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
        PATH="${_mqtt_sec_bin}:${PATH}" \
        RESTIC_REPOSITORY="s3:https://example.com/primary" \
        MQTT_PASSWORD="caller-exported-mqtt-secret" \
        RESTIC_FROM_PASSWORD="caller-from-secret" \
        RESTIC_FROM_PASSWORD_FILE="/tmp/caller-from-file" \
        RESTIC_FROM_PASSWORD_COMMAND="echo caller-from-cmd" \
        RESTIC_FROM_KEY_HINT="caller-from-hint" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="${_mqtt_probe}" \
        MOCK_MQTT_PAYLOAD="uplink=wired" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _mqtt::preflight
        ' _ "${MQTT_LIB}"
    assert_success
    assert_output ""
    assert_stderr --partial "Warning:"
    assert_equal "$(cat "${_report}")" "uplink=wired|s3:https://example.com/primary|||||"
}

@test "hooks: Verify hooks still see RESTIC_REPOSITORY" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/hook-restic-cfg"
    local _pre_out="${BATS_TEST_TMPDIR}/hook-pre.out"
    local _post_out="${BATS_TEST_TMPDIR}/hook-post.out"
    mkdir -p "${_cfg_dir}"
    chmod 0700 "${_cfg_dir}"

    cat >"${_cfg_dir}/.env.restic.cloud" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/cloud"
RESTIC_PASSWORD="target-repo-password"
RESTIC_PASSWORD_FILE="/tmp/target-pass-file"
RESTIC_PASSWORD_COMMAND="echo target-pass-cmd"
RESTIC_KEY_HINT="target-key-hint"
RCLONE_CONFIG="/srv/rclone.conf"
MQTT_PASSWORD="repo-mqtt-secret"
EOF
    chmod 0600 "${_cfg_dir}/.env.restic.cloud"

    local _fmt='%s|%s|%s|%s|%s|%s||%s|%s|%s|%s|%s\n'
    local _vars='"${RESTIC_REPOSITORY:-}" "${RESTIC_PASSWORD:-}" "${RESTIC_PASSWORD_FILE:-}" '
    _vars+='"${RESTIC_PASSWORD_COMMAND:-}" "${RESTIC_KEY_HINT:-}" "${RCLONE_CONFIG:-}" '
    _vars+='"${MQTT_PASSWORD+set}" "${RESTIC_FROM_PASSWORD+set}" "${RESTIC_FROM_PASSWORD_FILE+set}" '
    _vars+='"${RESTIC_FROM_PASSWORD_COMMAND+set}" "${RESTIC_FROM_KEY_HINT+set}"'

    run --separate-stderr env -u BACKUP_PREFLIGHT_CMD -u BACKUP_POST_VERIFY_CMD \
        RESTIC_FROM_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/source" \
        RESTIC_FROM_PASSWORD="source-repo-password" \
        RESTIC_FROM_PASSWORD_FILE="/tmp/source-pass-file" \
        RESTIC_FROM_PASSWORD_COMMAND="echo source-pass-cmd" \
        RESTIC_FROM_KEY_HINT="source-key-hint" \
        REPO_PREFLIGHT_CMD="printf '${_fmt}' ${_vars} >\"${_pre_out}\"" \
        REPO_POST_VERIFY_CMD="printf '${_fmt}' ${_vars} >\"${_post_out}\"" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::source_env_file "$2/.env.restic.cloud"
            _hooks::preflight_cmd
            _hooks::post_verify
        ' _ "${HOOKS_LIB}" "${_cfg_dir}"
    assert_success
    refute_stderr

    local _exp="s3:https://example.com/cloud|target-repo-password|/tmp/target-pass-file"
    _exp+="|echo target-pass-cmd|target-key-hint|/srv/rclone.conf||||||"
    assert_equal "$(cat "${_pre_out}")" "${_exp}"
    assert_equal "$(cat "${_post_out}")" "${_exp}"
}

_run_with_default_signals() {
    if env --default-signal=HUP --default-signal=INT --default-signal=TERM true 2>/dev/null; then
        env --default-signal=HUP --default-signal=INT --default-signal=TERM "$@"
    else
        "$@"
    fi
}

@test "hooks: Regression: interrupting preflight_mqtt with SIGTERM or SIGINT removes temporary credential files" {
    local _entry _mode _sig _expected_rc
    for _entry in "config:TERM:143" "config:INT:130" "standalone:TERM:143"; do
        _mode="${_entry%%:*}"
        _sig="${_entry#*:}"
        _expected_rc="${_sig#*:}"
        _sig="${_sig%%:*}"

        local _case_dir="${BATS_TEST_TMPDIR}/sig-${_mode}-${_sig}"
        local _mock_bin="${_case_dir}/bin"
        local _xdg_rt="${_case_dir}/xdg-rt"
        local _tmp_dir="${_case_dir}/tmp"
        local _staged_body="${_case_dir}/staged.body"
        local _ready_fifo="${_case_dir}/ready.fifo"
        local _block_fifo="${_case_dir}/block.fifo"
        mkdir -p "${_mock_bin}" "${_xdg_rt}" "${_tmp_dir}"
        chmod 0700 "${_xdg_rt}" "${_tmp_dir}"
        mkfifo "${_ready_fifo}" "${_block_fifo}"

        ln -sf "$(command -v cat)" "${_mock_bin}/cat"
        write_exec "${_mock_bin}/mosquitto_sub" <<EOF
#!${BASH}
set -uo pipefail
if [[ -n "\${XDG_CONFIG_HOME:-}" && -f "\${XDG_CONFIG_HOME}/mosquitto_sub" ]]; then
    cp "\${XDG_CONFIG_HOME}/mosquitto_sub" "${_staged_body}"
fi
exec 9<>"${_block_fifo}"
printf '%s:%s:%s\n' "\${MOCK_OUTER_PID:-}" "\${PPID}" "\${BASHPID}" >"${_ready_fifo}"
exec cat <&9 >/dev/null
EOF

        (
            read -r _pids_line <"${_ready_fifo}"
            _outer_pid="${_pids_line%%:*}"
            _rest="${_pids_line#*:}"
            _ppid="${_rest%%:*}"
            _sub_pid="${_rest#*:}"
            _kill_pids=("${_sub_pid}")
            if [[ -n "${_ppid}" && "${_ppid}" != "${_sub_pid}" ]]; then
                _kill_pids+=("${_ppid}")
            fi
            if [[ -n "${_outer_pid}" && "${_outer_pid}" != "${_ppid}" && "${_outer_pid}" != "${_sub_pid}" ]]; then
                _kill_pids+=("${_outer_pid}")
            fi
            kill "-${_sig}" "${_kill_pids[@]}" 2>/dev/null || true
        ) 3>&- &
        local _signaller_pid=$!

        run --separate-stderr _run_with_default_signals env \
            -u REPO_MQTT_ENV_FILE -u MQTT_ENV_FILE \
            -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_MQTT_TOPIC -u BACKUP_PREFLIGHT_MQTT_CMD \
            PATH="${_mock_bin}:${PATH}" \
            XDG_RUNTIME_DIR="${_xdg_rt}" \
            TMPDIR="${_tmp_dir}" \
            REPO_PREFLIGHT_MQTT="true" \
            MQTT_PREFLIGHT_TOPIC="status/wan" \
            MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
            MQTT_HOST="broker.example.org" \
            MQTT_USERNAME="alice" \
            MQTT_PASSWORD="ephemeral-signal-secret-${_mode}-${_sig}" \
            "${BASH}" -euo pipefail -c '
                export MOCK_OUTER_PID="${BASHPID}"
                if [[ "$3" == "config" ]]; then
                    source "$1"
                    _config::install_temp_cleanup_trap
                fi
                source "$2"
                _mqtt::preflight
            ' _ "${FLEET_BIN}" "${MQTT_LIB}" "${_mode}"

        if [[ ! -f "${_staged_body}" ]]; then
            kill "${_signaller_pid}" 2>/dev/null || true
        fi
        wait "${_signaller_pid}" || true

        assert_failure "${_expected_rc}"
        assert_equal "$(cat "${_staged_body}"; printf 'X')" $'-P ephemeral-signal-secret-'"${_mode}-${_sig}"$'\nX'
        assert_equal "$(find "${_xdg_rt}" -mindepth 1 | wc -l | tr -d ' \t\n')" "0"
        assert_equal "$(find "${_tmp_dir}" -mindepth 1 | wc -l | tr -d ' \t\n')" "0"
    done
}

@test "hooks: Regression: preflight_mqtt normalizes leading-zero MQTT_PREFLIGHT_TIMEOUT in base 10" {
    local _mock_bin="${BATS_TEST_TMPDIR}/octal-timeout-bin"
    local _log="${BATS_TEST_TMPDIR}/mqtt.log"
    _make_hook_mocks "${_mock_bin}" "${_log}"
    : >"${_log}"

    _run_lib_fn "${MQTT_LIB}" _mqtt::preflight \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/uplink" \
        MQTT_PREFLIGHT_CMD="grep -Fx online" \
        MQTT_PREFLIGHT_TIMEOUT="08" \
        MOCK_MQTT_PAYLOAD="online"
    assert_success
    refute_stderr
    assert_equal "$(cat "${_log}")" \
        "MOSQUITTO_SUB:[-N][-t][status/uplink][-C][1][-W][8]"
}

@test "hooks: Regression: preflight_nm_online redirects nm-online stdout to stderr" {
    local _mock_bin="${BATS_TEST_TMPDIR}/nm-stdout-bin"
    mkdir -p "${_mock_bin}"
    write_exec "${_mock_bin}/nm-online" <<'EOF'
#!/usr/bin/env bash
printf 'Connecting...............   30s [online]\n'
exit 0
EOF

    _run_lib_fn "${NM_ONLINE_LIB}" _nm_online::run \
        PATH="${_mock_bin}:${PATH}" \
        REPO_PREFLIGHT_NM_ONLINE="true"
    assert_success
    refute_output
    assert_stderr --partial "Connecting...............   30s [online]"
}

@test "hooks: Verify verbose mode emits slot scopes and ok durations without leaking MQTT payload" {
    local _mock_bin="${BATS_TEST_TMPDIR}/verbose-hooks-bin"
    local _log="${BATS_TEST_TMPDIR}/verbose-hooks.log"
    _make_hook_mocks "${_mock_bin}" "${_log}"

    run --separate-stderr env \
        -u BACKUP_PREFLIGHT_NM_ONLINE -u BACKUP_PREFLIGHT_MQTT -u BACKUP_PREFLIGHT_CMD \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_VERBOSE="1" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="status/uplink" \
        MQTT_PREFLIGHT_CMD="cat >/dev/null" \
        MOCK_MQTT_PAYLOAD="secret-payload-value" \
        REPO_PREFLIGHT_CMD="true" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            _common::run_preflight "Restic Backup: srv/primary@myhost"
        ' _ "${FLEET_BIN}" "${REPO_ROOT}/src/lib/extensions"
    assert_success
    assert_stderr --partial "[gate::host] nm-online: checking (-q)..."
    assert_stderr --partial "[gate::host] nm-online: online ("
    assert_stderr --partial "[gate::online] mqtt: checking pre-flight topic..."
    assert_stderr --partial "[gate::online] mqtt: broker reachable ("
    assert_stderr --partial "[gate::custom] hooks: running pre-flight command..."
    assert_stderr --partial "[gate::custom] hooks: exit 0 ("
    refute_stderr --partial "secret-payload-value"

    _run_lib_slot "${HOOKS_LIB}" phase::verify \
        RESTIC_FLEET_VERBOSE="1" \
        REPO_POST_VERIFY_CMD="true"
    assert_success
    assert_stderr --partial "[phase::verify] hooks: running post-verify command..."
    assert_stderr --partial "[phase::verify] hooks: post-verify exit 0 ("
}
