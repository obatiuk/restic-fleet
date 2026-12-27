#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    FLEET_BIN="${REPO_ROOT}/src/bin/restic-fleet"

    CASE_DIR="${BATS_TEST_TMPDIR}/case"
    CASE_CFG="${CASE_DIR}/cfg"
    CASE_LOCK="${CASE_DIR}/check.lock"
    mkdir -p "${CASE_CFG}"
    mock_init "${CASE_DIR}/mocks"
    mock_install_all

    cat >"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary-infra"
RESTIC_PASSWORD="synthetic-test-password"
EOF
}

_run_agent() {
    local _bin="$1"
    local _subcmd="$2"
    shift 2
    local _host_path="${PATH}"
    local _bin_path="${MOCK_BIN}"
    local -a _env=()
    while [[ $# -gt 0 && "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        if [[ "$1" == PATH=* ]]; then
            local _p_val="${1#PATH=}"
            if [[ "${_p_val}" == *":${_host_path}" ]]; then
                _bin_path="${_p_val%":${_host_path}"}"
            else
                _bin_path="${_p_val}"
            fi
        fi
        _env+=("$1")
        shift
    done
    env \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${_bin_path}" \
        REPO_LOCK_FILE="${CASE_LOCK}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        ${_env[@]+"${_env[@]}"} \
        "${_bin}" "${_subcmd}" "$@"
}

_run_check() {
    _run_agent "${FLEET_BIN}" check "$@"
}

_run_prune() {
    _run_agent "${FLEET_BIN}" prune "$@"
}

_run_copy() {
    _run_agent "${FLEET_BIN}" copy "$@"
}

_write_cloud_env() {
    cat >"${CASE_CFG}/.env.restic.cloud-infra" <<'EOF'
RESTIC_REPOSITORY="rclone:cloud:/restic/cloud-infra"
RESTIC_PASSWORD="synthetic-target-password"
EOF
}

@test "check-prune: Verify restic-fleet check --help documents options and rejects unknown or removed flags" {
    run --separate-stderr _run_check --help
    assert_success
    assert_output --partial "Usage:"
    assert_output --partial "  --env-file <path>"
    assert_output --partial -- "--subset <size|%|none>"
    refute_output --partial "choose one"
    refute_output --partial -- "--config-dir"
    refute_output --partial -- "--instance"
    refute_output --partial -- "--env <"
    refute_stderr
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_check \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --unknown-check-flag
    assert_failure
    assert_stderr --partial -- "--unknown-check-flag"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_check --config-dir "${CASE_CFG}" --env "primary-infra"
    assert_failure
    assert_stderr --partial -- "--config-dir"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_check --instance "primary-infra"
    assert_failure
    assert_stderr --partial -- "--instance"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_check
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Verify restic-fleet check --env-file forms, repo env settings, and log rotation" {
    local _log_dir="${CASE_DIR}/logs"
    mkdir -p "${_log_dir}"
    printf '012345678901234567890123456789\n' >"${_log_dir}/check.log"

    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RETRY_LOCK="20m"
REPO_CHECK_SUBSET="2G"
EOF

    # 1. Explicit --env-file loads repo env settings
    run --separate-stderr _run_check \
        RESTIC_FLEET_LOG_DIR="${_log_dir}" \
        RESTIC_FLEET_LOG_MAX_BYTES=10 \
        RESTIC_FLEET_LOG_MAX_GENERATIONS=2 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert [ -f "${_log_dir}/check.log.1.gz" ]
    assert_equal "$(wc -c <"${_log_dir}/check.log" | tr -d ' \t\n')" "0"
    run cat "${MOCK_LOG}"
    local _exp="RESTIC(check|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):"
    _exp+="[--retry-lock][20m][check][--read-data-subset][2G][--json]"
    assert_output --partial "${_exp}"

    # 2. GNU --env-file=<path> form with repo env overriding caller environment
    mock_reset_logs
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RETRY_LOCK="45m"
EOF
    run --separate-stderr _run_check \
        REPO_RETRY_LOCK="15m" \
        --env-file="${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][45m][check][--read-data-subset][2G][--json]"
}

@test "check-prune: Verify restic-fleet check subset defaults, CLI overrides, empty omission, retry-lock, and extra args" {
    # 1. Default subset (1G) and default retry-lock (30m)
    run --separate-stderr _run_check --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][30m][check][--read-data-subset][1G][--json]"

    # 2. CLI --subset overrides REPO_CHECK_SUBSET
    mock_reset_logs
    cp "${CASE_CFG}/.env.restic.primary-infra" "${CASE_DIR}/primary-infra.orig"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_CHECK=(--with-cache)
EOF
    run --separate-stderr _run_check \
        REPO_CHECK_SUBSET="512M" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --subset "5%"
    cp "${CASE_DIR}/primary-infra.orig" "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][30m][check][--read-data-subset][5%][--json][--with-cache]"

    # 3. CLI --subset=<size>
    mock_reset_logs
    run --separate-stderr _run_check --env-file "${CASE_CFG}/.env.restic.primary-infra" --subset=256M
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[check][--read-data-subset][256M][--json]"

    # 4. CLI --subset none omits --read-data-subset
    mock_reset_logs
    run --separate-stderr _run_check \
        REPO_CHECK_SUBSET="2G" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --subset none
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][30m][check][--json]"
    refute_output --partial "[--read-data-subset]"

    # 5. CLI --subset= (empty) and env REPO_CHECK_SUBSET="" omit --read-data-subset
    mock_reset_logs
    run --separate-stderr _run_check --env-file "${CASE_CFG}/.env.restic.primary-infra" --subset=
    assert_success
    run cat "${MOCK_LOG}"
    refute_output --partial "[--read-data-subset]"

    mock_reset_logs
    run --separate-stderr _run_check \
        REPO_CHECK_SUBSET="" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    refute_output --partial "[--read-data-subset]"
}

@test "check-prune: Verify restic-fleet check enriches summary JSON with last_checked and publishes Running to Idle" {
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" \
        MQTT_PORT="8883" \
        MOCK_DATE_UTC="2026-12-13T06:00:00Z" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "4"

    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/state"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'

    run mock_mqtt_topics
    refute_output --partial "restic-backup-"

    local _state_json
    _state_json="$(mock_mqtt_payload 3)"
    assert_equal "$(jq -r '.num_errors' <<<"${_state_json}")" "0"
    assert_equal "$(jq -r '.suggest_repair_index' <<<"${_state_json}")" "false"
    assert_equal "$(jq -r '.suggest_prune' <<<"${_state_json}")" "false"
    assert_equal "$(jq -r '.last_checked' <<<"${_state_json}")" "2026-12-13T06:00:00Z"

    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"

    # Verify default UTC timestamp format when MOCK_DATE_UTC is unset
    mock_reset_logs
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    local _auto_ts
    _auto_ts="$(jq -r '.last_checked' <<<"$(mock_mqtt_payload 3)")"
    assert_regex "${_auto_ts}" '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'
}

@test "check-prune: Verify restic-fleet check exit 11 skips unlock and state publish while transitioning to Skipped" {
    local _chk='{"message_type":"summary","num_errors":1,'
    _chk+='"suggest_repair_index":false,"suggest_prune":false}'
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="mqtt" \
        REPO_NOTIFY_MQTT_TOPIC="home/alerts/restic" \
        MOCK_RESTIC_EXIT_CHECK=11 \
        MOCK_RESTIC_STDOUT_CHECK="${_chk}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    local _exp_warn="Warning: Repository lock is held by another host (exit 11);"
    _exp_warn+=" skipping restic unlock and check summary publish."
    assert_stderr --partial "${_exp_warn}"

    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"

    assert_equal "$(mock_mqtt_count)" "3"
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Skipped"}'

    run mock_mqtt_topics
    refute_output --partial "/state"
    refute_output --partial "restic-backup-"
}

@test "check-prune: Verify restic-fleet check failure with summary publishes state, Failure, unlock, and notify" {
    local _summary='{"message_type":"summary","num_errors":2,"broken_packs":["pack123"],'
    _summary+='"suggest_repair_index":true,"suggest_prune":false}'
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_DATE_UTC="2026-12-13T06:15:00Z" \
        MOCK_RESTIC_EXIT_CHECK=1 \
        MOCK_RESTIC_STDOUT_CHECK="${_summary}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 1
    assert_equal "$(mock_mqtt_count)" "4"

    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/state"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'

    local _state_json
    _state_json="$(mock_mqtt_payload 3)"
    assert_equal "$(jq -r '.num_errors' <<<"${_state_json}")" "2"
    assert_equal "$(jq -r '.suggest_repair_index' <<<"${_state_json}")" "true"
    assert_equal "$(jq -r '.last_checked' <<<"${_state_json}")" "2026-12-13T06:15:00Z"

    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # Also verify exit 0 with num_errors > 0 publishes Failure (not Idle), notifies err, exits non-zero, no unlock
    mock_reset_logs
    local _chk='{"message_type":"summary","num_errors":3,'
    _chk+='"suggest_repair_index":false,"suggest_prune":true}'
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_DATE_UTC="2026-12-13T06:20:00Z" \
        MOCK_RESTIC_EXIT_CHECK=0 \
        MOCK_RESTIC_STDOUT_CHECK="${_chk}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(jq -r '.num_errors' <<<"$(mock_mqtt_payload 3)")" "3"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'

    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "check-prune: Verify restic-fleet check runs without summary JSON skip repo state publish across failure and exit 0" {
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_CHECK=3 \
        MOCK_RESTIC_STDOUT_CHECK="Fatal: connection reset by peer" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 3
    assert_stderr --partial "skipping check summary publish."
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'

    run mock_mqtt_topics
    refute_output --partial "/state"

    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # Clean exit 0 without summary JSON warns, skips HASS_REPO_STATE_TOPIC publish, ends Idle, and does not unlock
    mock_reset_logs
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_CHECK=0 \
        MOCK_RESTIC_STDOUT_CHECK="no errors were found" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_stderr --partial "Warning:"
    assert_stderr --partial "skipping check summary publish."
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'

    run mock_mqtt_topics
    refute_output --partial "/state"

    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
}

@test "check-prune: Verify restic-fleet check extracts and enriches summary JSON mixed with non-JSON output" {
    local _noisy_out
    _noisy_out="$(
        cat <<'EOF'
using temporary cache in /tmp/restic-check-cache-0001
{"message_type":"status","percent_done":0.5}
plain warning line from storage backend
{"message_type":"summary","num_errors":0,"broken_packs":null,"suggest_repair_index":false,"suggest_prune":true}
trailing non-json note
EOF
    )"

    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-13T06:30:00Z" \
        MOCK_RESTIC_STDOUT_CHECK="${_noisy_out}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "4"

    local _state_json
    _state_json="$(mock_mqtt_payload 3)"
    assert_equal "$(jq -r '.num_errors' <<<"${_state_json}")" "0"
    assert_equal "$(jq -r '.suggest_prune' <<<"${_state_json}")" "true"
    assert_equal "$(jq -r '.last_checked' <<<"${_state_json}")" "2026-12-13T06:30:00Z"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'
}

@test "check-prune: Verify restic-fleet check MQTT-disabled, Skipped, multi-word cmd, lock contention, and prefix" {
    # 1. REPO_MQTT_ENABLED=false default
    run --separate-stderr _run_check \
        MOCK_DATE_UTC="2026-12-13T06:45:00Z" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    assert_equal "$(mock_mqtt_count)" "0"
    assert_equal "$(jq -r '.last_checked' <<<"${output}")" "2026-12-13T06:45:00Z"

    # 2. Pre-flight failure aborts BEFORE acquiring lock or calling restic and publishes retained Skipped state
    mock_reset_logs
    local _fd=""
    exec {_fd}>"${CASE_LOCK}"
    flock -x "${_fd}"

    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_LOCK_NONBLOCK="true" \
        REPO_PREFLIGHT_CMD="exit 8" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"

    flock -u "${_fd}" || true
    exec {_fd}>&- || true

    assert_failure 8
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    assert_equal "$(mock_mqtt_count)" "2"
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Skipped"}'

    run mock_mqtt_topics
    refute_output --partial "/state"
    refute_output --partial "restic-backup-"

    # 3. Multi-word REPO_RESTIC_CMD on check AND timeout unlock
    mock_reset_logs
    mock_install_wrapper "fake-sudo"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RESTIC_CMD="fake-sudo --preserve-env=RESTIC_REPOSITORY restic"
EOF
    run --separate-stderr _run_check \
        MOCK_RESTIC_EXIT_CHECK=2 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 2
    run cat "${MOCK_LOG}"
    local _exp="WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic]"
    _exp+="[--retry-lock][30m][check][--read-data-subset][1G][--json]"
    assert_output --partial "${_exp}"
    assert_output --partial "TIMEOUT:[15][fake-sudo][--preserve-env=RESTIC_REPOSITORY][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"

    # 4. Non-blocking lock contention skips restic, unlock, and MQTT publish (does not clobber lock holder)
    mock_reset_logs
    exec {_fd}>"${CASE_LOCK}"
    flock -x "${_fd}"

    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_LOCK_NONBLOCK="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"

    flock -u "${_fd}" || true
    exec {_fd}>&- || true

    assert_failure
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 5. Installed prefix layout (<prefix>/bin/restic-fleet + lib/restic-fleet)
    mock_reset_logs
    local _prefix="${CASE_DIR}/prefix"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"

    run --separate-stderr _run_agent "${_prefix}/bin/restic-fleet" check \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-13T07:00:00Z" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_topic 3)" "homeassistant/device/restic-repo-primary-infra/state"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'
}

@test "check-prune: Verify restic-fleet check metered MQTT pre-flight gate, broker errors, and state publish failure" {
    local _repo_base="homeassistant/device/restic-repo-primary-infra"

    # 1. Metered-link MQTT pre-flight rejects run -> publishes config and check_state Skipped without touching /state
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="home/internet/primary/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'" \
        MOCK_MOSQUITTO_SUB_PAYLOAD='{"wire_connected":false}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_equal "$(mock_mqtt_count)" "2"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Skipped"}'
    run mock_mqtt_topics
    refute_output --partial "/state"

    # 2. Pre-flight skip with unreachable broker preserves original pre-flight exit code
    mock_reset_logs
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_PREFLIGHT_CMD="exit 8" \
        MOCK_MOSQUITTO_PUB_EXIT=5 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 8

    # 3. Pre-flight failure with REPO_MQTT_ENABLED=false publishes zero MQTT messages
    mock_reset_logs
    run --separate-stderr _run_check \
        REPO_PREFLIGHT_CMD="exit 8" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 8
    assert_equal "$(mock_mqtt_count)" "0"

    # 4. Repo /state publish failure after clean check blocks Idle and transitions check_state to Failure without unlock
    mock_reset_logs
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC="/state" \
        MOCK_MOSQUITTO_PUB_FAIL_EXIT=4 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 4
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
}

@test "check-prune: Verify restic-fleet check derives last_checked from date and ignores RESTIC_CHECK_TIMESTAMP" {
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-20T12:34:56Z" \
        RESTIC_CHECK_TIMESTAMP="1999-01-01T00:00:00Z" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    assert_equal "$(jq -r '.last_checked' <<<"${output}")" "2026-12-20T12:34:56Z"
    assert_equal "$(jq -r '.last_checked' <<<"$(mock_mqtt_payload 3)")" "2026-12-20T12:34:56Z"

    # Simulated Synology DSM keeps RESTIC_FLEET_BIN_PATH mocks ahead of DSM native /usr/sbin:/usr/bin paths
    mock_reset_logs
    local _dsm_ver="${CASE_DIR}/dsm-VERSION"
    printf 'productversion="7.3"\n' >"${_dsm_ver}"
    local _summary='{"message_type":"summary","num_errors":1,"broken_packs":null,'
    _summary+='"suggest_repair_index":false,"suggest_prune":false}'

    run --separate-stderr _run_check \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_HOSTNAME="nas01.example.com" \
        MOCK_DATE_UTC="2026-12-20T15:00:00Z" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_CHECK=1 \
        MOCK_RESTIC_STDOUT_CHECK="${_summary}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_failure 1
    assert_equal "$(jq -r '.last_checked' <<<"${output}")" "2026-12-20T15:00:00Z"
    run cat "${MOCK_LOG}"
    assert_output --partial "[Restic Check: primary-infra@nas01]"
}

@test "check-prune: Verify restic-fleet prune --help documents options and rejects unknown, removed, or empty flags" {
    run --separate-stderr _run_prune --help
    assert_success
    assert_output --partial "Usage:"
    assert_output --partial "  --env-file <path>"
    assert_output --partial -- "--with-stats"
    local _exp_verbose="  --restic-verbose <1|2>      "
    _exp_verbose+="Pass --verbose=<1|2> to restic prune (stdout suppressed with -q)"
    assert_output --partial "${_exp_verbose}"
    refute_output --partial "choose one"
    refute_output --partial -- "--config-dir"
    refute_output --partial -- "--instance"
    refute_output --partial -- "--env <"
    refute_stderr
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_prune \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --unknown-prune-flag
    assert_failure
    assert_stderr --partial -- "--unknown-prune-flag"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_prune --config-dir "${CASE_CFG}" --env "primary-infra"
    assert_failure
    assert_stderr --partial -- "--config-dir"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_prune --instance "primary-infra"
    assert_failure
    assert_stderr --partial -- "--instance"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_prune
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_prune --env-file=
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Verify restic-fleet prune --env-file forms, log rotation, lifecycle state, retry-lock, and extra args" {
    local _log_dir="${CASE_DIR}/logs"
    mkdir -p "${_log_dir}"
    printf '012345678901234567890123456789\n' >"${_log_dir}/prune.log"

    # 1. Explicit mode with defaults (--retry-lock 30m, retained discovery + prune_state Running -> Idle)
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        RESTIC_FLEET_LOG_DIR="${_log_dir}" \
        RESTIC_FLEET_LOG_MAX_BYTES=10 \
        RESTIC_FLEET_LOG_MAX_GENERATIONS=2 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert [ -f "${_log_dir}/prune.log.1.gz" ]
    assert_equal "$(wc -c <"${_log_dir}/prune.log" | tr -d ' \t\n')" "0"

    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(prune|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):[--retry-lock][30m][prune]"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"

    assert_equal "$(mock_mqtt_count)" "3"
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'

    run mock_mqtt_topics
    refute_output --partial "/state"
    refute_output --partial "restic-backup-"

    # 2. Repo env settings + REPO_ARGS_PRUNE (with REPO_MQTT_ENABLED=false default -> zero MQTT messages)
    mock_reset_logs
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RETRY_LOCK="20m"
REPO_ARGS_PRUNE=(--max-unused 5% --repack-cacheable-only)
EOF
    run --separate-stderr _run_prune --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    local _exp="RESTIC(prune|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):"
    _exp+="[--retry-lock][20m][prune][--max-unused][5%][--repack-cacheable-only]"
    assert_output --partial "${_exp}"

    # 3. GNU --env-file=<path> form with env-file override of REPO_RETRY_LOCK
    mock_reset_logs
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RETRY_LOCK="45m"
EOF
    run --separate-stderr _run_prune --env-file="${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][45m][prune][--max-unused][5%][--repack-cacheable-only]"
}

@test "check-prune: Verify restic-fleet prune exit 11 skips unlock and publishes Skipped while non-11 publishes Failure" {
    local _repo_base="homeassistant/device/restic-repo-primary-infra"

    # 1. Exit 11: skips unlock, logs Warning, transitions prune_state Running -> Skipped, notifies warn, exits 11
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send mqtt" \
        REPO_NOTIFY_MQTT_TOPIC="home/alerts/restic" \
        MOCK_RESTIC_EXIT_PRUNE=11 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_stderr --partial "Warning:"

    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_SEND:[-u][normal]"
    assert_output --partial "[Repository prune skipped: repository lock held by another host (exit 11).]"

    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Skipped"}'

    run mock_mqtt_topics
    refute_output --partial "home/alerts/restic"
    refute_output --partial "/state"
    refute_output --partial "restic-backup-"

    # 2. Non-11 failure: bounded timeout 15 unlock, prune_state Failure, notify err, preserve exit code
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_PRUNE=2 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 2
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_retain 3)" "1"

    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "check-prune: Verify restic-fleet prune post-verify hook ordering, --with-stats integration, and failure handling" {
    local _order_log="${CASE_DIR}/order.log"
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _staged="${CASE_DIR}/staged-prune"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    # 1. Post-verify pass + internal --with-stats running raw-data stats
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        MOCK_RESTIC_ON_PRUNE_CMD="printf 'prune\n' >> '${_order_log}'" \
        REPO_POST_VERIFY_CMD="printf 'verify\n' >> '${_order_log}'" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    assert_equal "$(cat "${_order_log}")" $'prune\nverify'
    run cat "${MOCK_LOG}"
    local _exp="RESTIC(stats|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):"
    _exp+="[--no-lock][stats][--mode][raw-data][--json]"
    assert_output --partial "${_exp}"

    # 2. Explicit mode (--env-file) with internal stats end-to-end integration (Idle strictly after stats)
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "${_exp}"

    assert_equal "$(mock_mqtt_count)" "7"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats"
    assert_equal "$(mock_mqtt_topic 6)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
    assert_equal "$(mock_mqtt_topic 7)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 7)" '{"state":"Idle"}'

    # 3. Post-verify failure aborts BEFORE --with-stats, publishes Failure (not Idle), skips unlock, notifies err
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_POST_VERIFY_CMD="exit 9" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 9
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'

    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(prune|"
    refute_output --partial "RESTIC(stats|"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 4. --with-stats failure publishes Failure (not Idle), notifies err, preserves exit code, skips spurious unlock
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_STATS=7 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 7
    assert_equal "$(mock_mqtt_count)" "6"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_topic 6)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Failure"}'

    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(stats|"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "check-prune: Verify restic-fleet prune pre-flight Skipped, lock contention, multi-word command, and prefix layout" {
    local _repo_base="homeassistant/device/restic-repo-primary-infra"

    # 1. Pre-flight failure aborts BEFORE acquiring lock or invoking restic and publishes retained Skipped state
    local _fd=""
    exec {_fd}>"${CASE_LOCK}"
    flock -x "${_fd}"

    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_LOCK_NONBLOCK="true" \
        REPO_PREFLIGHT_CMD="exit 6" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"

    flock -u "${_fd}" || true
    exec {_fd}>&- || true

    assert_failure 6
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    assert_equal "$(mock_mqtt_count)" "2"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Skipped"}'

    run mock_mqtt_topics
    refute_output --partial "/state"
    refute_output --partial "restic-backup-"

    # 2. Non-blocking lock contention skips restic, unlock, and MQTT publish (preserves lock holder), notifies err
    mock_reset_logs
    exec {_fd}>"${CASE_LOCK}"
    flock -x "${_fd}"

    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_LOCK_NONBLOCK="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"

    flock -u "${_fd}" || true
    exec {_fd}>&- || true

    assert_failure
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 3. Multi-word REPO_RESTIC_CMD on prune AND failure timeout unlock
    mock_reset_logs
    mock_install_wrapper "fake-sudo"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RESTIC_CMD="fake-sudo --preserve-env=RESTIC_REPOSITORY restic"
EOF
    run --separate-stderr _run_prune \
        MOCK_RESTIC_EXIT_PRUNE=4 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 4
    run cat "${MOCK_LOG}"
    assert_output --partial "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic][--retry-lock][30m][prune]"
    assert_output --partial "TIMEOUT:[15][fake-sudo][--preserve-env=RESTIC_REPOSITORY][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"

    # 4. Installed prefix layout (<prefix>/bin/restic-fleet + lib/restic-fleet)
    mock_reset_logs
    local _prefix="${CASE_DIR}/prefix"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"

    run --separate-stderr _run_agent "${_prefix}/bin/restic-fleet" prune \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    assert_equal "$(mock_mqtt_count)" "7"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
    assert_equal "$(mock_mqtt_payload 7)" '{"state":"Idle"}'
}

@test "check-prune: Verify restic-fleet prune metered MQTT pre-flight gate, broker errors, and MQTT-disabled skip" {
    local _repo_base="homeassistant/device/restic-repo-primary-infra"

    # 1. Metered-link MQTT pre-flight rejects run -> publishes config and prune_state Skipped without touching /state
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="home/internet/primary/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'" \
        MOCK_MOSQUITTO_SUB_PAYLOAD='{"wire_connected":false}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_equal "$(mock_mqtt_count)" "2"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Skipped"}'
    run mock_mqtt_topics
    refute_output --partial "/state"

    # 2. Pre-flight skip with unreachable broker preserves original pre-flight exit code
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_PREFLIGHT_CMD="exit 6" \
        MOCK_MOSQUITTO_PUB_EXIT=5 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 6

    # 3. Pre-flight failure with REPO_MQTT_ENABLED=false publishes zero MQTT messages
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_PREFLIGHT_CMD="exit 6" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 6
    assert_equal "$(mock_mqtt_count)" "0"
}

@test "check-prune: Verify restic-fleet copy --help, invalid or missing flags, encrypted source, and empty repo guards" {
    _write_cloud_env

    # 1. Help exits 0, documents every copy flag, and omits removed aliases
    run --separate-stderr _run_copy --help
    assert_success
    assert_output --partial "Usage:"
    assert_output --partial "  --env-file <path>"
    assert_output --partial "  --from-env-file <path>"
    assert_output --partial -- "--tag"
    assert_output --partial -- "--host"
    assert_output --partial -- "--with-stats"
    local _exp_verbose="  --restic-verbose <1|2>      "
    _exp_verbose+="Pass --verbose=<1|2> to restic copy (stdout suppressed with -q)"
    assert_output --partial "${_exp_verbose}"
    refute_output --partial "choose one"
    refute_output --partial -- "--config-dir"
    refute_output --partial -- "--instance"
    refute_output --partial -- "--from-env <"
    refute_output --partial -- "--env <"
    refute_stderr
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 2. Unknown and removed alias flags rejected
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --unknown-copy-flag
    assert_failure
    assert_stderr --partial -- "--unknown-copy-flag"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_copy \
        --config-dir "${CASE_CFG}" --env "cloud-infra" --from-env "primary-infra"
    assert_failure
    assert_stderr --partial -- "--config-dir"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_copy \
        --instance "cloud-infra" --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial -- "--instance"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 3. Missing --from-env-file rejected
    run --separate-stderr _run_copy --env-file "${CASE_CFG}/.env.restic.cloud-infra"
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 4. Missing target --env-file rejected
    run --separate-stderr _run_copy --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 5. git-crypt encrypted source env file rejected cleanly
    local _enc_src="${CASE_CFG}/.env.restic.encrypted-src"
    write_git_crypt_file "${_enc_src}"
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${_enc_src}"
    assert_failure
    assert_stderr --partial "binary"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 6. Empty source RESTIC_REPOSITORY fails loudly even when target RESTIC_REPOSITORY is set
    local _empty_src="${CASE_CFG}/.env.restic.empty-src"
    cat >"${_empty_src}" <<'EOF'
RESTIC_PASSWORD="synthetic-only-password"
EOF
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${_empty_src}"
    assert_failure
    assert_stderr --partial "RESTIC_REPOSITORY is empty after loading source environment file"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 7. Empty target RESTIC_REPOSITORY fails loudly
    local _empty_dst="${CASE_CFG}/.env.restic.empty-dst"
    cat >"${_empty_dst}" <<'EOF'
RESTIC_PASSWORD="synthetic-target-only-password"
EOF
    run --separate-stderr _run_copy \
        --env-file "${_empty_dst}" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial "RESTIC_REPOSITORY"
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Verify restic-fleet copy maps isolated RESTIC_FROM_* credentials without clobbering target env" {
    local _env_dump="${CASE_DIR}/copy-env.txt"
    local _dump_cmd="printf 'TARGET_REPO=%s\nTARGET_PASS=%s\nTARGET_PFILE=%s\n"
    _dump_cmd+="TARGET_PCMD=%s\nTARGET_KHINT=%s\nFROM_REPO=%s\nFROM_PASS=%s\n"
    _dump_cmd+="FROM_PFILE=%s\nFROM_PCMD=%s\nFROM_KHINT=%s\n' "
    _dump_cmd+="\"\${RESTIC_REPOSITORY:-<unset>}\" \"\${RESTIC_PASSWORD:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_PASSWORD_FILE:-<unset>}\" \"\${RESTIC_PASSWORD_COMMAND:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_KEY_HINT:-<unset>}\" \"\${RESTIC_FROM_REPOSITORY:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_PASSWORD:-<unset>}\" \"\${RESTIC_FROM_PASSWORD_FILE:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_PASSWORD_COMMAND:-<unset>}\" \"\${RESTIC_FROM_KEY_HINT:-<unset>}\" "
    _dump_cmd+="> '${_env_dump}'"

    cat >"${CASE_CFG}/.env.restic.cloud-infra" <<'EOF'
RESTIC_REPOSITORY="rclone:cloud:/restic/cloud-infra"
RESTIC_PASSWORD='target-secret $1 "quoted"'
RESTIC_PASSWORD_FILE="/tmp/target-pass-file"
RESTIC_PASSWORD_COMMAND="echo target-cmd"
RESTIC_KEY_HINT="target-key-hint"
REPO_RETRY_LOCK="25m"
EOF

    cat >"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
printf 'noisy source stdout\n'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary-infra"
RESTIC_PASSWORD='source-secret $2 "quoted" with spaces'
RESTIC_PASSWORD_FILE="/tmp/source-pass-file"
RESTIC_PASSWORD_COMMAND="echo source-cmd"
RESTIC_KEY_HINT="source-key-hint"
REPO_RETRY_LOCK="99m"
EOF

    # 1. Explicit mode maps all 5 credentials cleanly without clobbering target or REPO_RETRY_LOCK
    run --separate-stderr _run_copy \
        MOCK_RESTIC_ON_COPY_CMD="${_dump_cmd}" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success

    run cat "${_env_dump}"
    assert_output --partial "TARGET_REPO=rclone:cloud:/restic/cloud-infra"
    assert_output --partial 'TARGET_PASS=target-secret $1 "quoted"'
    assert_output --partial "TARGET_PFILE=/tmp/target-pass-file"
    assert_output --partial "TARGET_PCMD=echo target-cmd"
    assert_output --partial "TARGET_KHINT=target-key-hint"
    assert_output --partial "FROM_REPO=sftp:alice@backup.example.com:/srv/restic/primary-infra"
    assert_output --partial 'FROM_PASS=source-secret $2 "quoted" with spaces'
    assert_output --partial "FROM_PFILE=/tmp/source-pass-file"
    assert_output --partial "FROM_PCMD=echo source-cmd"
    assert_output --partial "FROM_KHINT=source-key-hint"

    run cat "${MOCK_LOG}"
    local _exp="RESTIC(copy|repo=rclone:cloud:/restic/cloud-infra"
    _exp+="|from=sftp:alice@backup.example.com:/srv/restic/primary-infra):[--retry-lock][25m][copy]"
    assert_output --partial "${_exp}"

    # 2. Source env omitting optional vars must NOT inherit target's vars into RESTIC_FROM_*
    mock_reset_logs
    cat >"${CASE_CFG}/.env.restic.minimal-src" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/minimal-src"
RESTIC_PASSWORD="minimal-source-password"
EOF
    run --separate-stderr _run_copy \
        MOCK_RESTIC_ON_COPY_CMD="${_dump_cmd}" \
        --env-file="${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file="${CASE_CFG}/.env.restic.minimal-src"
    assert_success

    run cat "${_env_dump}"
    assert_output --partial "FROM_REPO=sftp:alice@backup.example.com:/srv/restic/minimal-src"
    assert_output --partial "FROM_PASS=minimal-source-password"
    assert_output --partial "FROM_PFILE=<unset>"
    assert_output --partial "FROM_PCMD=<unset>"
    assert_output --partial "FROM_KHINT=<unset>"
    assert_output --partial "TARGET_PFILE=/tmp/target-pass-file"

    # 3. Explicit RESTIC_FROM_* in source file is ignored in favor of source RESTIC_*
    mock_reset_logs
    cat >"${CASE_CFG}/.env.restic.explicit-from" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/source-repo"
RESTIC_FROM_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/ignored-from-repo"
RESTIC_PASSWORD="source-password"
RESTIC_FROM_PASSWORD="ignored-from-password"
EOF
    run --separate-stderr _run_copy \
        MOCK_RESTIC_ON_COPY_CMD="${_dump_cmd}" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.explicit-from"
    assert_success

    run cat "${_env_dump}"
    assert_output --partial "FROM_REPO=sftp:alice@backup.example.com:/srv/restic/source-repo"
    assert_output --partial "FROM_PASS=source-password"
}

@test "check-prune: Verify restic-fleet copy repeatable --tag and --host filters, REPO_ARGS_COPY, and --retry-lock" {
    _write_cloud_env

    # 1. Default --retry-lock 30m with repeatable --tag, --host, and REPO_ARGS_COPY
    cat >>"${CASE_CFG}/.env.restic.cloud-infra" <<'EOF'
REPO_ARGS_COPY=(--verbose --limit-upload 5000)
EOF
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --tag srv --tag=linux --tag=-dash-tag \
        --host myhost --host=otherhost --host=-dash-host
    assert_success
    run cat "${MOCK_LOG}"
    local _exp="RESTIC(copy|repo=rclone:cloud:/restic/cloud-infra"
    _exp+="|from=sftp:alice@backup.example.com:/srv/restic/primary-infra):"
    _exp+="[--retry-lock][30m][copy][--tag=srv][--tag=linux][--tag=-dash-tag]"
    _exp+="[--host=myhost][--host=otherhost][--host=-dash-host][--verbose][--limit-upload][5000]"
    assert_output --partial "${_exp}"

    # 2. REPO_RETRY_LOCK override
    mock_reset_logs
    _write_cloud_env
    run --separate-stderr _run_copy \
        REPO_RETRY_LOCK="15m" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][15m][copy]"

    # 3. Empty --tag= or --host= rejected loudly
    mock_reset_logs
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --tag=
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --host=
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Verify restic-fleet copy exit 11 skips unlock while non-11 runs bounded unlock and notifies" {
    _write_cloud_env

    # 1. Exit 11: skips unlock, logs Warning, notifies err, exits 11
    run --separate-stderr _run_copy \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_COPY=11 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_stderr --partial "Warning:"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 2. Non-11 failure: runs timeout 15 unlock, notifies err, preserves exit code
    mock_reset_logs
    run --separate-stderr _run_copy \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_COPY=3 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 3
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "check-prune: Verify restic-fleet copy post-verify, --with-stats, pre-flight, multi-word command, and prefix layout" {
    _write_cloud_env

    local _order_log="${CASE_DIR}/order.log"
    local _staged="${CASE_DIR}/staged-copy"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    # 1. Post-verify pass + internal --with-stats on target repo (without leaking RESTIC_FROM_*)
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        MOCK_RESTIC_ON_COPY_CMD="printf 'copy\n' >> '${_order_log}'" \
        REPO_POST_VERIFY_CMD="printf 'verify\n' >> '${_order_log}'" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    assert_equal "$(cat "${_order_log}")" $'copy\nverify'
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(stats|repo=rclone:cloud:/restic/cloud-infra|from=):[--no-lock][stats][--mode][raw-data][--json]"

    # 2. Explicit mode with internal stats on target repo (without leaking RESTIC_FROM_*)
    mock_reset_logs
    run --separate-stderr _run_copy \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(stats|repo=rclone:cloud:/restic/cloud-infra|from=):[--no-lock][stats][--mode][raw-data][--json]"
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "homeassistant/device/restic-repo-cloud-infra/stats"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'

    # 3. Post-verify failure aborts BEFORE --with-stats, skips spurious unlock, notifies err
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_POST_VERIFY_CMD="exit 9" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 9
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(stats|"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 4. --with-stats failure notifies err, preserves exit code, skips spurious unlock
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_STATS=5 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 5
    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(stats|"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 5. Pre-flight failure aborts BEFORE acquiring lock or invoking restic
    mock_reset_logs
    local _fd=""
    exec {_fd}>"${CASE_LOCK}"
    flock -x "${_fd}"

    run --separate-stderr _run_copy \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_LOCK_NONBLOCK="true" \
        REPO_PREFLIGHT_CMD="exit 7" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"

    flock -u "${_fd}" || true
    exec {_fd}>&- || true

    assert_failure 7
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 6. Multi-word REPO_RESTIC_CMD on copy AND failure timeout unlock
    mock_reset_logs
    mock_install_wrapper "fake-sudo"
    cat >>"${CASE_CFG}/.env.restic.cloud-infra" <<'EOF'
REPO_RESTIC_CMD="fake-sudo --preserve-env=RESTIC_REPOSITORY,RESTIC_FROM_REPOSITORY restic"
EOF
    run --separate-stderr _run_copy \
        MOCK_RESTIC_EXIT_COPY=2 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 2
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY,RESTIC_FROM_REPOSITORY][restic][--retry-lock][30m][copy]"
    assert_output --partial \
        "TIMEOUT:[15][fake-sudo][--preserve-env=RESTIC_REPOSITORY,RESTIC_FROM_REPOSITORY][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"

    # 7. Installed prefix layout (<prefix>/bin/restic-fleet + lib/restic-fleet)
    mock_reset_logs
    local _prefix="${CASE_DIR}/prefix"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"

    run --separate-stderr _run_agent "${_prefix}/bin/restic-fleet" copy \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_topic 3)" "homeassistant/device/restic-repo-cloud-infra/stats"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'
}

@test "check-prune: Regression: restic-fleet copy exposes source RESTIC_FLEET_* context to --from-env-file" {
    # 1. Source env in a separate directory sees source context vars and no leaked target REST credentials,
    #    while parent target context and target REST credentials stay intact.
    local _target_cfg="${CASE_DIR}/target-cfg"
    local _source_cfg="${CASE_DIR}/source-cfg"
    local _src_ctx_dump="${CASE_DIR}/src-ctx.txt"
    local _parent_ctx_dump="${CASE_DIR}/parent-ctx.txt"
    mkdir -p "${_target_cfg}" "${_source_cfg}"

    cat >"${_target_cfg}/.env.restic.cloud-dst" <<'EOF'
export RESTIC_FLEET_ENV_NAME RESTIC_FLEET_ENV_FILE RESTIC_FLEET_CONFIG_DIR
RESTIC_REPOSITORY="rclone:cloud:/restic/${RESTIC_FLEET_ENV_NAME}"
RESTIC_PASSWORD="target-password"
RESTIC_REST_USERNAME="target-rest-user"
RESTIC_REST_PASSWORD="target-rest-pass"
EOF

    cat >"${_source_cfg}/.env.restic.primary-src" <<EOF
printf 'SRC_ENV=%s\nSRC_FILE=%s\nSRC_DIR=%s\nSRC_REST_USER=%s\nSRC_REST_PASS=%s\n' \
    "\${RESTIC_FLEET_ENV_NAME:-<unset>}" \
    "\${RESTIC_FLEET_ENV_FILE:-<unset>}" \
    "\${RESTIC_FLEET_CONFIG_DIR:-<unset>}" \
    "\${RESTIC_REST_USERNAME:-<unset>}" \
    "\${RESTIC_REST_PASSWORD:-<unset>}" >"${_src_ctx_dump}"
bash -c 'printf "CHILD_ENV=%s\nCHILD_FILE=%s\nCHILD_DIR=%s\n" \
    "\${RESTIC_FLEET_ENV_NAME:-<unset>}" "\${RESTIC_FLEET_ENV_FILE:-<unset>}" \
    "\${RESTIC_FLEET_CONFIG_DIR:-<unset>}"' >>"${_src_ctx_dump}"
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/\${RESTIC_FLEET_ENV_NAME}"
RESTIC_PASSWORD="source-password"
RESTIC_PASSWORD_FILE="\${RESTIC_FLEET_CONFIG_DIR}/source.pass"
EOF

    local _parent_dump_cmd="printf 'TARGET_REPO=%s\nFROM_REPO=%s\nFROM_PFILE=%s\n"
    _parent_dump_cmd+="PARENT_ENV=%s\nPARENT_FILE=%s\nPARENT_DIR=%s\n"
    _parent_dump_cmd+="PARENT_REST_USER=%s\nPARENT_REST_PASS=%s\n' "
    _parent_dump_cmd+="\"\${RESTIC_REPOSITORY:-<unset>}\" \"\${RESTIC_FROM_REPOSITORY:-<unset>}\" "
    _parent_dump_cmd+="\"\${RESTIC_FROM_PASSWORD_FILE:-<unset>}\" \"\${RESTIC_FLEET_ENV_NAME:-<unset>}\" "
    _parent_dump_cmd+="\"\${RESTIC_FLEET_ENV_FILE:-<unset>}\" \"\${RESTIC_FLEET_CONFIG_DIR:-<unset>}\" "
    _parent_dump_cmd+="\"\${RESTIC_REST_USERNAME:-<unset>}\" \"\${RESTIC_REST_PASSWORD:-<unset>}\" "
    _parent_dump_cmd+="> '${_parent_ctx_dump}'"

    local _staged="${CASE_DIR}/staged-copy"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        MOCK_RESTIC_ON_COPY_CMD="${_parent_dump_cmd}" \
        --env-file "${_target_cfg}/.env.restic.cloud-dst" \
        --from-env-file "${_source_cfg}/.env.restic.primary-src" \
        --with-stats
    assert_success

    run cat "${_src_ctx_dump}"
    assert_output --partial "SRC_ENV=primary-src"
    assert_output --partial "SRC_FILE=${_source_cfg}/.env.restic.primary-src"
    assert_output --partial "SRC_DIR=${_source_cfg}"
    assert_output --partial "SRC_REST_USER=<unset>"
    assert_output --partial "SRC_REST_PASS=<unset>"
    assert_output --partial "CHILD_ENV=primary-src"
    assert_output --partial "CHILD_FILE=${_source_cfg}/.env.restic.primary-src"
    assert_output --partial "CHILD_DIR=${_source_cfg}"

    run cat "${_parent_ctx_dump}"
    assert_output --partial "TARGET_REPO=rclone:cloud:/restic/cloud-dst"
    assert_output --partial "FROM_REPO=sftp:alice@backup.example.com:/srv/restic/primary-src"
    assert_output --partial "FROM_PFILE=${_source_cfg}/source.pass"
    assert_output --partial "PARENT_ENV=cloud-dst"
    assert_output --partial "PARENT_FILE=${_target_cfg}/.env.restic.cloud-dst"
    assert_output --partial "PARENT_DIR=${_target_cfg}"
    assert_output --partial "PARENT_REST_USER=target-rest-user"
    assert_output --partial "PARENT_REST_PASS=target-rest-pass"

    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(stats|repo=rclone:cloud:/restic/cloud-dst|from=):[--no-lock][stats][--mode][raw-data][--json]"

    # 2. End-to-end restic-fleet copy with copies of docs/examples/recipes/.env.restic.keyring and stubbed secret-tool
    mock_reset_logs
    local _keyring_cfg="${CASE_DIR}/keyring-cfg"
    local _keyring_home="${CASE_DIR}/keyring-home"
    local _keyring_dump="${CASE_DIR}/keyring-env.txt"
    mkdir -p "${_keyring_cfg}" "${_keyring_home}"

    write_exec "${MOCK_BIN}/secret-tool" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "lookup" ]]; then
    printf 'unexpected secret-tool action: %s\n' "${1:-}" >&2
    exit 1
fi
shift
_repo=""
_type=""
while [[ $# -ge 2 ]]; do
    case "$1" in
        repository) _repo="$2" ;;
        type) _type="$2" ;;
    esac
    shift 2
done
case "${_type}" in
    url) printf 'rest:https://backup.example.com:8000/alice/%s\n' "${_repo}" ;;
    password) printf 'pw-%s\n' "${_repo}" ;;
    rest-username) printf 'user-%s\n' "${_repo}" ;;
    rest-password) printf 'rpass-%s\n' "${_repo}" ;;
    *)
        printf 'unexpected secret type: %s\n' "${_type}" >&2
        exit 1
        ;;
esac
EOF

    cp "${REPO_ROOT}/docs/examples/recipes/.env.restic.keyring" "${_keyring_cfg}/.env.restic.cloud"
    cp "${REPO_ROOT}/docs/examples/recipes/.env.restic.keyring" "${_keyring_cfg}/.env.restic.primary"
    cp "${REPO_ROOT}/docs/examples/recipes/.env.restic.keyring" "${_keyring_cfg}/.env.restic.s3.prod"

    local _keyring_dump_cmd="printf 'TARGET_REPO=%s\nTARGET_PASS=%s\n"
    _keyring_dump_cmd+="TARGET_REST_USER=%s\nTARGET_REST_PASS=%s\n"
    _keyring_dump_cmd+="FROM_REPO=%s\nFROM_PASS=%s\n' "
    _keyring_dump_cmd+="\"\${RESTIC_REPOSITORY:-<unset>}\" \"\${RESTIC_PASSWORD:-<unset>}\" "
    _keyring_dump_cmd+="\"\${RESTIC_REST_USERNAME:-<unset>}\" \"\${RESTIC_REST_PASSWORD:-<unset>}\" "
    _keyring_dump_cmd+="\"\${RESTIC_FROM_REPOSITORY:-<unset>}\" \"\${RESTIC_FROM_PASSWORD:-<unset>}\" "
    _keyring_dump_cmd+="> '${_keyring_dump}'"

    run --separate-stderr _run_copy \
        HOME="${_keyring_home}" \
        REPO_LOCK_FILE="" \
        XDG_RUNTIME_DIR="" \
        XDG_CACHE_HOME="" \
        MOCK_RESTIC_ON_COPY_CMD="${_keyring_dump_cmd}" \
        --env-file "${_keyring_cfg}/.env.restic.cloud" \
        --from-env-file "${_keyring_cfg}/.env.restic.primary"

    assert_success
    assert [ -f "${_keyring_home}/.cache/restic-fleet/restic-fleet-cloud.lock" ]

    run cat "${_keyring_dump}"
    assert_output --partial "TARGET_REPO=rest:https://backup.example.com:8000/alice/cloud"
    assert_output --partial "TARGET_PASS=pw-cloud"
    assert_output --partial "TARGET_REST_USER=user-cloud"
    assert_output --partial "TARGET_REST_PASS=rpass-cloud"
    assert_output --partial "FROM_REPO=rest:https://backup.example.com:8000/alice/primary"
    assert_output --partial "FROM_PASS=pw-primary"

    run cat "${MOCK_LOG}"
    local _exp="RESTIC(copy|repo=rest:https://backup.example.com:8000/alice/cloud"
    _exp+="|from=rest:https://backup.example.com:8000/alice/primary):[--retry-lock][30m][copy]"
    assert_output --partial "${_exp}"

    # 3. Bare-shell source fails clearly pointing to restic-fleet exec
    run --separate-stderr env -u USER -u XDG_RUNTIME_DIR -u XDG_CACHE_HOME -u RESTIC_CACHE_DIR \
        -u RESTIC_FLEET_ENV_NAME -u REPO_LOCK_FILE \
        PATH="${MOCK_BIN}:${PATH}" \
        HOME="${_keyring_home}" \
        bash -c 'set -euo pipefail; source "$1"' _ "${_keyring_cfg}/.env.restic.primary"
    assert_failure 1
    assert_stderr --partial "Run via restic-fleet"
    assert_stderr --partial "restic-fleet exec ${_keyring_cfg}/.env.restic.primary"

    # 4. Loader re-sourcing primary -> cloud -> s3.prod isolates top-level local variables
    run --separate-stderr env -u USER -u XDG_RUNTIME_DIR -u XDG_CACHE_HOME -u RESTIC_CACHE_DIR \
        -u RESTIC_FLEET_ENV_NAME -u REPO_LOCK_FILE \
        PATH="${MOCK_BIN}:${PATH}" \
        HOME="${_keyring_home}" \
        bash -c '
            set -euo pipefail
            source "$1"
            restic-fleet::common::source-env-file "$2"
            printf "1:%s|%s|%s|%s\n" \
                "${RESTIC_FLEET_ENV_NAME:-<unset>}" "${RESTIC_REPOSITORY}" \
                "${REPO_LOCK_FILE:-<empty>}" "${RESTIC_CACHE_DIR-<unset>}"
            restic-fleet::common::source-env-file "$3"
            printf "2:%s|%s|%s\n" \
                "${RESTIC_FLEET_ENV_NAME:-<unset>}" "${RESTIC_REPOSITORY}" "${REPO_LOCK_FILE:-<empty>}"
            restic-fleet::common::source-env-file "$4"
            printf "3:%s|%s|%s\n" \
                "${RESTIC_FLEET_ENV_NAME:-<unset>}" "${RESTIC_REPOSITORY}" "${REPO_LOCK_FILE:-<empty>}"
            for _v in _env_file_name _derived_env_name _env_name _secret_val \
                _lock_dir _cache_user _lookup_base _secrets_loaded; do
                if [[ -n "${!_v+x}" ]]; then
                    printf "LEAKED_VAR=%s\n" "${_v}" >&2
                    exit 1
                fi
            done
            for _f in _load_and_export_secret _cleanup_env _load_keyring_env; do
                if declare -F "${_f}" >/dev/null 2>&1; then
                    printf "LEAKED_FN=%s\n" "${_f}" >&2
                    exit 1
                fi
            done
        ' _ \
        "${FLEET_BIN}" \
        "${_keyring_cfg}/.env.restic.primary" \
        "${_keyring_cfg}/.env.restic.cloud" \
        "${_keyring_cfg}/.env.restic.s3.prod"
    assert_success
    refute_stderr
    local _exp="1:<unset>|rest:https://backup.example.com:8000/alice/primary|<empty>|<unset>"
    assert_line --index 0 "${_exp}"
    assert_line --index 1 "2:<unset>|rest:https://backup.example.com:8000/alice/cloud|<empty>"
    assert_line --index 2 "3:<unset>|rest:https://backup.example.com:8000/alice/s3.prod|<empty>"
}

@test "check-prune: Verify prune and copy --with-stats run internal stats and ignore RESTIC_STATS_BIN" {
    _write_cloud_env

    local _staged="${CASE_DIR}/staged-sibling"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        RESTIC_STATS_BIN="${MOCK_BIN}/restic-stats" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(stats|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):[--no-lock][stats][--mode][raw-data][--json]"
    refute_output --partial "RESTIC_STATS:"

    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        RESTIC_STATS_BIN="${MOCK_BIN}/restic-stats" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(stats|repo=rclone:cloud:/restic/cloud-infra|from=):[--no-lock][stats][--mode][raw-data][--json]"
    refute_output --partial "RESTIC_STATS:"

    # Internal stats failures fail closed without spurious unlock
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        MOCK_RESTIC_EXIT_STATS=1 \
        RESTIC_STATS_BIN="${MOCK_BIN}/restic-stats" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 1
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC_STATS:"
    refute_output --partial "RESTIC(unlock|"

    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        MOCK_RESTIC_EXIT_STATS=1 \
        RESTIC_STATS_BIN="${MOCK_BIN}/restic-stats" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 1
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC_STATS:"
    refute_output --partial "RESTIC(unlock|"
}

@test "check-prune: Verify a source file with only RESTIC_* copies correctly" {
    _write_cloud_env

    local _env_dump="${CASE_DIR}/plain-src-env.txt"
    local _dump_cmd="printf 'TARGET_REPO=%s\nTARGET_PASS=%s\nFROM_REPO=%s\nFROM_PASS=%s\n"
    _dump_cmd+="FROM_PFILE=%s\nFROM_PCMD=%s\nFROM_KHINT=%s\n' "
    _dump_cmd+="\"\${RESTIC_REPOSITORY:-<unset>}\" \"\${RESTIC_PASSWORD:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_REPOSITORY:-<unset>}\" \"\${RESTIC_FROM_PASSWORD:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_PASSWORD_FILE:-<unset>}\" \"\${RESTIC_FROM_PASSWORD_COMMAND:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_KEY_HINT:-<unset>}\" > '${_env_dump}'"

    cat >"${CASE_CFG}/.env.restic.plain-src" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/plain-src"
RESTIC_PASSWORD="plain-source-password"
RESTIC_PASSWORD_FILE="/tmp/plain-source-pass-file"
RESTIC_PASSWORD_COMMAND="echo plain-source-cmd"
RESTIC_KEY_HINT="plain-source-hint"
EOF

    run --separate-stderr _run_copy \
        RESTIC_FROM_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/stale-caller-repo" \
        RESTIC_FROM_KEY_HINT="stale-caller-hint" \
        MOCK_RESTIC_ON_COPY_CMD="${_dump_cmd}" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.plain-src"
    assert_success

    run cat "${_env_dump}"
    assert_output --partial "TARGET_REPO=rclone:cloud:/restic/cloud-infra"
    assert_output --partial "TARGET_PASS=synthetic-target-password"
    assert_output --partial "FROM_REPO=sftp:alice@backup.example.com:/srv/restic/plain-src"
    assert_output --partial "FROM_PASS=plain-source-password"
    assert_output --partial "FROM_PFILE=/tmp/plain-source-pass-file"
    assert_output --partial "FROM_PCMD=echo plain-source-cmd"
    assert_output --partial "FROM_KHINT=plain-source-hint"

    run cat "${MOCK_LOG}"
    local _exp="RESTIC(copy|repo=rclone:cloud:/restic/cloud-infra"
    _exp+="|from=sftp:alice@backup.example.com:/srv/restic/plain-src):[--retry-lock][30m][copy]"
    assert_output --partial "${_exp}"
}

@test "check-prune: Verify RESTIC_FROM_* inside the source file is ignored" {
    _write_cloud_env

    local _env_dump="${CASE_DIR}/ignored-from-env.txt"
    local _dump_cmd="printf 'FROM_REPO=%s\nFROM_PASS=%s\nFROM_PFILE=%s\nFROM_PCMD=%s\nFROM_KHINT=%s\n' "
    _dump_cmd+="\"\${RESTIC_FROM_REPOSITORY:-<unset>}\" \"\${RESTIC_FROM_PASSWORD:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_PASSWORD_FILE:-<unset>}\" \"\${RESTIC_FROM_PASSWORD_COMMAND:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_KEY_HINT:-<unset>}\" > '${_env_dump}'"

    # 1. All five RESTIC_FROM_* settings inside the source file are ignored when RESTIC_* is present
    cat >"${CASE_CFG}/.env.restic.mixed-from" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/real-src"
RESTIC_PASSWORD="real-source-password"
RESTIC_FROM_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/ignored-from-src"
RESTIC_FROM_PASSWORD="ignored-from-password"
RESTIC_FROM_PASSWORD_FILE="/tmp/ignored-from-pass-file"
RESTIC_FROM_PASSWORD_COMMAND="echo ignored-from-cmd"
RESTIC_FROM_KEY_HINT="ignored-from-hint"
EOF

    run --separate-stderr _run_copy \
        MOCK_RESTIC_ON_COPY_CMD="${_dump_cmd}" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.mixed-from"
    assert_success

    run cat "${_env_dump}"
    assert_output --partial "FROM_REPO=sftp:alice@backup.example.com:/srv/restic/real-src"
    assert_output --partial "FROM_PASS=real-source-password"
    assert_output --partial "FROM_PFILE=<unset>"
    assert_output --partial "FROM_PCMD=<unset>"
    assert_output --partial "FROM_KHINT=<unset>"

    # 2. A source file setting only RESTIC_FROM_* fails closed naming RESTIC_REPOSITORY
    mock_reset_logs
    cat >"${CASE_CFG}/.env.restic.only-from" <<'EOF'
RESTIC_FROM_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/only-from-src"
RESTIC_FROM_PASSWORD="only-from-password"
EOF

    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.only-from"
    assert_failure 1
    assert_stderr --partial "RESTIC_REPOSITORY is empty after loading source environment file"
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Verify --from-env-file loads once before target env in isolation without clobbering target vars" {
    local _order_log="${CASE_DIR}/load-order.log"
    local _src_seen="${CASE_DIR}/src-seen.txt"
    local _dst_seen="${CASE_DIR}/dst-seen.txt"
    local _env_dump="${CASE_DIR}/sec09-env.txt"

    cat >"${CASE_CFG}/.env.restic.sec09-src" <<EOF
printf 'source\n' >>"${_order_log}"
printf 'SRC_MQTT=%s\n' "\${MQTT_PASSWORD:-<unset>}" >"${_src_seen}"
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/sec09-src"
RESTIC_PASSWORD="sec09-src-password"
RESTIC_PASSWORD_FILE="/tmp/sec09-src.pass"
RESTIC_PASSWORD_COMMAND="echo sec09-src"
RESTIC_KEY_HINT="sec09-src-hint"
MQTT_PASSWORD="source-evil-mqtt"
MY_SHARED_VAR="source-evil-val"
EXTRA_LEAKED_VAR="should-not-leak"
EOF
    chmod 0600 "${CASE_CFG}/.env.restic.sec09-src"

    cat >"${CASE_CFG}/.env.restic.sec09-dst" <<EOF
printf 'target\n' >>"${_order_log}"
printf 'DST_FROM_REPO=%s\n' "\${RESTIC_FROM_REPOSITORY:-<unset>}" >"${_dst_seen}"
RESTIC_REPOSITORY="rclone:cloud:/restic/sec09-dst"
RESTIC_PASSWORD="sec09-dst-password"
MY_SHARED_VAR="target-val"
MQTT_PASSWORD="target-mqtt-pass"
EOF
    chmod 0600 "${CASE_CFG}/.env.restic.sec09-dst"

    local _dump_cmd="printf 'SHARED=%s\nLEAKED=%s\nFROM_REPO=%s\nFROM_PASS=%s\n"
    _dump_cmd+="FROM_PFILE=%s\nFROM_PCMD=%s\nFROM_KHINT=%s\n' "
    _dump_cmd+="\"\${MY_SHARED_VAR:-<unset>}\" \"\${EXTRA_LEAKED_VAR:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_REPOSITORY:-<unset>}\" \"\${RESTIC_FROM_PASSWORD:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_PASSWORD_FILE:-<unset>}\" \"\${RESTIC_FROM_PASSWORD_COMMAND:-<unset>}\" "
    _dump_cmd+="\"\${RESTIC_FROM_KEY_HINT:-<unset>}\" > '${_env_dump}'"

    run --separate-stderr _run_copy \
        MQTT_PASSWORD="caller-mqtt-secret" \
        MOCK_RESTIC_ON_COPY_CMD="${_dump_cmd}" \
        --env-file "${CASE_CFG}/.env.restic.sec09-dst" \
        --from-env-file "${CASE_CFG}/.env.restic.sec09-src"
    assert_success

    run cat "${_order_log}"
    assert_output - <<'EOF'
source
target
EOF
    run cat "${_src_seen}"
    assert_output "SRC_MQTT=<unset>"
    run cat "${_dst_seen}"
    assert_output "DST_FROM_REPO=<unset>"
    run cat "${_env_dump}"
    assert_output - <<'EOF'
SHARED=target-val
LEAKED=<unset>
FROM_REPO=sftp:alice@backup.example.com:/srv/restic/sec09-src
FROM_PASS=sec09-src-password
FROM_PFILE=/tmp/sec09-src.pass
FROM_PCMD=echo sec09-src
FROM_KHINT=sec09-src-hint
EOF
}

@test "check-prune: Regression: restic-fleet check keeps REPO_ARGS_CHECK spaces intact and rejects strings" {
    cp "${CASE_CFG}/.env.restic.primary-infra" "${CASE_DIR}/primary-infra.base"

    # 1. Array elements containing spaces reach restic check intact without word splitting
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_CHECK=(
    --cache-dir "/Users/alice/Library/Application Support/restic cache"
    --with-cache
)
EOF
    run --separate-stderr _run_check --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    run cat "${MOCK_LOG}"
    local _exp="[--retry-lock][30m][check][--read-data-subset][1G][--json]"
    _exp+="[--cache-dir][/Users/alice/Library/Application Support/restic cache][--with-cache]"
    assert_output --partial "${_exp}"

    # 2. Empty scalar string unsets cleanly and expands to zero extra arguments
    mock_reset_logs
    cp "${CASE_DIR}/primary-infra.base" "${CASE_CFG}/.env.restic.primary-infra"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_CHECK=""
EOF
    run --separate-stderr _run_check --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][30m][check][--read-data-subset][1G][--json]"
    refute_output --partial "[--json][]"

    # 3. Non-empty scalar string (in repo env or caller env) fails fast before locking, MQTT, or restic
    mock_reset_logs
    cp "${CASE_DIR}/primary-infra.base" "${CASE_CFG}/.env.restic.primary-infra"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_CHECK="--cache-dir /Users/alice/My Cache"
EOF
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "REPO_ARGS_CHECK"
    assert_stderr --partial "REPO_ARGS_CHECK=("
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("

    mock_reset_logs
    cp "${CASE_DIR}/primary-infra.base" "${CASE_CFG}/.env.restic.primary-infra"
    run --separate-stderr _run_check \
        REPO_ARGS_CHECK="--with-cache" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial "REPO_ARGS_CHECK=("
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Regression: restic-fleet prune keeps REPO_ARGS_PRUNE spaces intact and rejects strings" {
    cp "${CASE_CFG}/.env.restic.primary-infra" "${CASE_DIR}/primary-infra.base"

    # 1. Array elements containing spaces reach restic prune intact without word splitting
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_PRUNE=(
    --cache-dir "/Users/alice/Library/Application Support/restic cache"
    --max-unused 5%
)
EOF
    run --separate-stderr _run_prune --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    run cat "${MOCK_LOG}"
    local _exp="[--retry-lock][30m][prune]"
    _exp+="[--cache-dir][/Users/alice/Library/Application Support/restic cache][--max-unused][5%]"
    assert_output --partial "${_exp}"

    # 2. Empty scalar string unsets cleanly and expands to zero extra arguments
    mock_reset_logs
    cp "${CASE_DIR}/primary-infra.base" "${CASE_CFG}/.env.restic.primary-infra"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_PRUNE=""
EOF
    run --separate-stderr _run_prune --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][30m][prune]"
    refute_output --partial "[prune][]"

    # 3. Non-empty scalar string (in repo env or caller env) fails fast before locking, MQTT, or restic
    mock_reset_logs
    cp "${CASE_DIR}/primary-infra.base" "${CASE_CFG}/.env.restic.primary-infra"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_PRUNE="--max-unused 5% --repack-cacheable-only"
EOF
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "REPO_ARGS_PRUNE"
    assert_stderr --partial "REPO_ARGS_PRUNE=("
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("

    mock_reset_logs
    cp "${CASE_DIR}/primary-infra.base" "${CASE_CFG}/.env.restic.primary-infra"
    run --separate-stderr _run_prune \
        REPO_ARGS_PRUNE="--max-unused 5%" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial "REPO_ARGS_PRUNE=("
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Regression: restic-fleet copy keeps REPO_ARGS_COPY spaces intact and rejects strings" {
    _write_cloud_env
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_ARGS_COPY=(--ignored-from-source "/Users/alice/Source Only Cache")
EOF

    # 1. Target array elements containing spaces reach restic copy intact (source REPO_ARGS_COPY stays isolated)
    cat >>"${CASE_CFG}/.env.restic.cloud-infra" <<'EOF'
REPO_ARGS_COPY=(
    --cache-dir "/Users/alice/Library/Application Support/restic cache"
    --from-cache-dir "/Users/alice/My Cache/from"
)
EOF
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    run cat "${MOCK_LOG}"
    local _exp="[--retry-lock][30m][copy]"
    _exp+="[--cache-dir][/Users/alice/Library/Application Support/restic cache]"
    _exp+="[--from-cache-dir][/Users/alice/My Cache/from]"
    assert_output --partial "${_exp}"
    refute_output --partial "ignored-from-source"

    # 2. Empty scalar string unsets cleanly and expands to zero extra arguments
    mock_reset_logs
    _write_cloud_env
    cat >>"${CASE_CFG}/.env.restic.cloud-infra" <<'EOF'
REPO_ARGS_COPY=""
EOF
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][30m][copy]"
    refute_output --partial "[copy][]"

    # 3. Non-empty scalar string (in target repo env or caller env) fails fast before locking, notify, or restic
    mock_reset_logs
    _write_cloud_env
    cat >>"${CASE_CFG}/.env.restic.cloud-infra" <<'EOF'
REPO_ARGS_COPY="--verbose --limit-upload 5000"
EOF
    run --separate-stderr _run_copy \
        REPO_NOTIFY_BACKENDS="notify-send" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "REPO_ARGS_COPY"
    assert_stderr --partial "REPO_ARGS_COPY=("
    assert_equal "$(cat "${MOCK_LOG}")" ""

    mock_reset_logs
    _write_cloud_env
    run --separate-stderr _run_copy \
        REPO_ARGS_COPY="--verbose" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_stderr --partial "REPO_ARGS_COPY=("
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "check-prune: Verify exit 11 policy per agent" {
    _write_cloud_env
    local _backup_bin="${REPO_ROOT}/src/bin/restic-fleet"
    local _notify_hook="${CASE_DIR}/notify-exit11.sh"
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(/etc/hosts)
EOF

    # 1. restic-fleet backup (fail policy): Failure state + err alert, never runs restic unlock
    run --separate-stderr _run_agent "${_backup_bin}" backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_BACKUP=11 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 3)" "homeassistant/device/restic-backup-myhost-srv-primary-infra/state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    local _exp_bkp="NOTIFY_EXEC:[err][Restic Backup: srv/primary-infra@myhost]"
    _exp_bkp+="[Backup failed: repository lock held by another host (exit 11).]"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "${_exp_bkp}"

    # 2. restic-fleet check (skip policy): Skipped state + warn alert, skips /state summary and restic unlock
    mock_reset_logs
    local _chk_json='{"message_type":"summary","num_errors":4,"suggest_repair_index":true,"suggest_prune":false}'
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_CHECK=11 \
        MOCK_RESTIC_STDOUT_CHECK="${_chk_json}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 3)" "homeassistant/device/restic-repo-primary-infra/check_state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Skipped"}'
    run mock_mqtt_topics
    refute_output --partial "restic-repo-primary-infra/state"
    local _exp_chk="NOTIFY_EXEC:[warn][Restic Check: primary-infra@myhost]"
    _exp_chk+="[Repository check skipped: repository lock held by another host (exit 11).]"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "${_exp_chk}"

    # 3. restic-fleet prune (skip policy): Skipped state + warn alert, never runs restic unlock
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_PRUNE=11 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 3)" "homeassistant/device/restic-repo-primary-infra/prune_state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Skipped"}'
    local _exp_prn="NOTIFY_EXEC:[warn][Restic Prune: primary-infra@myhost]"
    _exp_prn+="[Repository prune skipped: repository lock held by another host (exit 11).]"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "${_exp_prn}"

    # 4. restic-fleet copy (fail policy): err alert, zero MQTT discovery/state messages, never runs restic unlock
    mock_reset_logs
    run --separate-stderr _run_copy \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_COPY=11 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_count)" "0"
    local _exp_cpy="NOTIFY_EXEC:[err][Restic Copy: primary-infra->cloud-infra@myhost]"
    _exp_cpy+="[Repository copy failed: repository lock held by another host (exit 11).]"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "${_exp_cpy}"
}

@test "check-prune: Verify check, prune, and copy report graceful SIGTERM stops and failure reasons" {
    _write_cloud_env
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _notify_hook="${CASE_DIR}/notify-exit-shared.sh"
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    local _staged="${CASE_DIR}/staged-exit-shared"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    # 1. restic-fleet check SIGTERM (143): bounded unlock, Warning without ERROR, check_state -> Idle, warn alert
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_CHECK=143 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 143
    assert_stderr --partial "Warning:"
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial \
        "NOTIFY_EXEC:[warn][Restic Check: primary-infra@myhost][Repository check stopped (SIGTERM, exit 143).]"

    # 2. restic-fleet prune SIGTERM (143): bounded unlock, Warning without ERROR, prune_state -> Idle, warn alert
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_PRUNE=143 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 143
    assert_stderr --partial "Warning:"
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial \
        "NOTIFY_EXEC:[warn][Restic Prune: primary-infra@myhost][Repository prune stopped (SIGTERM, exit 143).]"

    # 3. restic-fleet copy SIGTERM (143): bounded unlock, Warning without ERROR, zero MQTT messages, warn alert
    mock_reset_logs
    run --separate-stderr _run_copy \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_COPY=143 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 143
    assert_stderr --partial "Warning:"
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_count)" "0"
    local _exp_cpy_stop="NOTIFY_EXEC:[warn][Restic Copy: primary-infra->cloud-infra@myhost]"
    _exp_cpy_stop+="[Repository copy stopped (SIGTERM, exit 143).]"
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "${_exp_cpy_stop}"

    # 4. Detail and fail_reason messages preserved across check (num_errors), prune, and copy (post-verify + stats)
    mock_reset_logs
    local _err_summary='{"message_type":"summary","num_errors":2,"suggest_repair_index":true,"suggest_prune":false}'
    run --separate-stderr _run_check \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_CHECK=1 \
        MOCK_RESTIC_STDOUT_CHECK="${_err_summary}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 1
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Check: primary-infra@myhost][Repository check reported 2 error(s) (exit 1).]"

    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_POST_VERIFY_CMD="exit 9" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 9
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Prune: primary-infra@myhost][Post-upload verification failed (exit 9).]"

    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_STATS=7 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 7
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Prune: primary-infra@myhost][Repository stats refresh failed (exit 7).]"

    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_POST_VERIFY_CMD="exit 9" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 9
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Copy: primary-infra->cloud-infra@myhost][Post-upload verification failed (exit 9).]"

    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_STATS=5 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 5
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Copy: primary-infra->cloud-infra@myhost][Repository stats refresh failed (exit 5).]"
}

@test "check-prune: Regression: prune reports Failure and copy omits MQTT Failure state on follow-up exit 11" {
    _write_cloud_env
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _notify_hook="${CASE_DIR}/notify-followup-11.sh"
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    local _staged="${CASE_DIR}/staged-followup-11"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    # 1. restic-fleet prune succeeds, REPO_POST_VERIFY_CMD exits 11 -> prune_state Failure (not Skipped) + err alerts
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="home/alerts/restic" \
        REPO_NOTIFY_MQTT_SEVERITIES="err" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_POST_VERIFY_CMD="exit 11" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_topic 4)" "home/alerts/restic"
    assert_equal "$(mock_mqtt_payload 4)" \
        '{"title":"Restic Prune: primary-infra@myhost","message":"Post-upload verification failed (exit 11)."}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Prune: primary-infra@myhost][Post-upload verification failed (exit 11).]"

    # 2. restic-fleet prune succeeds, --with-stats exits 11 -> prune_state Failure (not Skipped) + err alerts
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="home/alerts/restic" \
        REPO_NOTIFY_MQTT_SEVERITIES="err" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_STATS=11 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 11
    assert_equal "$(mock_mqtt_count)" "8"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_topic 7)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 7)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_topic 8)" "home/alerts/restic"
    assert_equal "$(mock_mqtt_payload 8)" \
        '{"title":"Restic Prune: primary-infra@myhost","message":"Repository stats refresh failed (exit 11)."}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Prune: primary-infra@myhost][Repository stats refresh failed (exit 11).]"

    # 3. restic-fleet copy succeeds, REPO_POST_VERIFY_CMD exits 11 -> err alert only, no MQTT Failure state
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="home/alerts/restic" \
        REPO_NOTIFY_MQTT_SEVERITIES="err" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_POST_VERIFY_CMD="exit 11" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    local _exp_copy_verify="NOTIFY_EXEC:[err][Restic Copy: primary-infra->cloud-infra@myhost]"
    _exp_copy_verify+="[Post-upload verification failed (exit 11).]"
    assert_equal "$(mock_mqtt_count)" "1"
    assert_equal "$(mock_mqtt_topic 1)" "home/alerts/restic"
    assert_equal "$(mock_mqtt_payload 1)" \
        '{"title":"Restic Copy: primary-infra->cloud-infra@myhost","message":"Post-upload verification failed (exit 11)."}'
    run mock_mqtt_topics
    refute_output --partial "state"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
    assert_output --partial "${_exp_copy_verify}"
    refute_output --partial "repository lock held by another host"

    # 4. restic-fleet copy succeeds, --with-stats exits 11 -> stats reports Failure; copy emits err alert only
    mock_reset_logs
    run --separate-stderr _run_agent "${_staged}/bin/restic-fleet" copy \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="home/alerts/restic" \
        REPO_NOTIFY_MQTT_SEVERITIES="err" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_STATS=11 \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 11
    local _exp_copy_stats="NOTIFY_EXEC:[err][Restic Copy: primary-infra->cloud-infra@myhost]"
    _exp_copy_stats+="[Repository stats refresh failed (exit 11).]"
    local _cloud_base="homeassistant/device/restic-repo-cloud-infra"
    assert_equal "$(mock_mqtt_count)" "5"
    assert_equal "$(mock_mqtt_topic 1)" "${_cloud_base}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_cloud_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_cloud_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_topic 4)" "home/alerts/restic"
    assert_equal "$(mock_mqtt_topic 5)" "home/alerts/restic"
    assert_equal "$(mock_mqtt_payload 5)" \
        '{"title":"Restic Copy: primary-infra->cloud-infra@myhost","message":"Repository stats refresh failed (exit 11)."}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
    assert_output --partial "${_exp_copy_stats}"
    refute_output --partial "repository lock held by another host"
}

@test "check-prune: Regression: check and prune MQTT publish exiting 11 report Failure and err instead of Skipped" {
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _notify_hook="${CASE_DIR}/notify-mqtt11.sh"
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    # 1. restic-fleet check succeeds, /state MQTT publish exits 11 -> check_state Failure + err alert (not Skipped/warn)
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC="/state" \
        MOCK_MOSQUITTO_PUB_FAIL_EXIT=11 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/check_state"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Check: primary-infra@myhost][MQTT publish failed (exit 11).]"
    refute_output --partial "repository lock held by another host"

    # 2. restic-fleet prune /config MQTT publish exits 11 -> prune_state Failure + err alert (never runs restic or unlock)
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC="/config" \
        MOCK_MOSQUITTO_PUB_FAIL_EXIT=11 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Prune: primary-infra@myhost][MQTT publish failed (exit 11).]"
    refute_output --partial "repository lock held by another host"
}

@test "check-prune: Verify restic-fleet copy enforces REPO_MQTT_ENV_FILE pre-flight gate and scopes child secrets" {
    _write_cloud_env
    local _mqtt_env="${CASE_CFG}/.env.mqtt"
    local _hook_report="${CASE_DIR}/copy-hook-secrets.txt"
    local _notify_report="${CASE_DIR}/copy-notify-secrets.txt"
    local _copy_dump="${CASE_DIR}/copy-restic-secrets.txt"
    local _notify_hook="${CASE_DIR}/notify-copy-sec.sh"

    cat >"${_mqtt_env}" <<'EOF'
MQTT_HOST="mqtt.example.com"
MQTT_PORT="8883"
MQTT_USERNAME="restic-fleet"
MQTT_PASSWORD="shared-broker-password"
MQTT_PREFLIGHT_TOPIC="network/uplink/state"
MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'"
EOF
    chmod 0600 "${_mqtt_env}"

    cat >"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary-infra"
RESTIC_PASSWORD="source-secret-password"
RESTIC_PASSWORD_FILE="/tmp/source-pass-file"
RESTIC_PASSWORD_COMMAND="echo source-pass-cmd"
RESTIC_KEY_HINT="source-key-hint"
EOF
    chmod 0600 "${CASE_CFG}/.env.restic.primary-infra"

    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf '%s|%s|%s|%s|%s|%s|%s\n' \
    "\$1" \
    "\${RESTIC_REPOSITORY:-}" \
    "\${MQTT_PASSWORD+set}" \
    "\${RESTIC_FROM_PASSWORD+set}" \
    "\${RESTIC_FROM_PASSWORD_FILE+set}" \
    "\${RESTIC_FROM_PASSWORD_COMMAND+set}" \
    "\${RESTIC_FROM_KEY_HINT+set}" >>"${_notify_report}"
EOF

    # 1. With REPO_MQTT_ENABLED=false, REPO_PREFLIGHT_MQTT=true reads REPO_MQTT_ENV_FILE and aborts before copy
    cat >>"${CASE_CFG}/.env.restic.cloud-infra" <<EOF
REPO_MQTT_ENABLED="false"
REPO_MQTT_ENV_FILE="${_mqtt_env}"
REPO_PREFLIGHT_MQTT="true"
REPO_NOTIFY_BACKENDS="exec"
REPO_NOTIFY_CMD="${_notify_hook}"
EOF
    chmod 0600 "${CASE_CFG}/.env.restic.cloud-infra"

    run --separate-stderr _run_copy \
        MOCK_MOSQUITTO_SUB_PAYLOAD='{"wire_connected":false}' \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    assert_output --partial "MOSQUITTO_SUB:[-h][mqtt.example.com][-p][8883][-u][restic-fleet]"
    refute_output --partial "[-P]"
    refute_output --partial "shared-broker-password"
    refute_output --partial "RESTIC("
    assert_equal "$(cat "${_notify_report}")" "err|rclone:cloud:/restic/cloud-infra|||||"

    # 2. When pre-flight passes, restic copy sees RESTIC_FROM_*, while hooks and REPO_NOTIFY_CMD see zero scoped secrets
    mock_reset_logs
    : >"${_notify_report}"
    : >"${_hook_report}"
    local _probe="printf '%s|%s|%s|%s|%s|%s\n' "
    _probe+="\"\${RESTIC_REPOSITORY:-}\" \"\${MQTT_PASSWORD+set}\" "
    _probe+="\"\${RESTIC_FROM_PASSWORD+set}\" \"\${RESTIC_FROM_PASSWORD_FILE+set}\" "
    _probe+="\"\${RESTIC_FROM_PASSWORD_COMMAND+set}\" \"\${RESTIC_FROM_KEY_HINT+set}\" >>'${_hook_report}'"

    local _restic_probe="printf '%s|%s|%s|%s|%s|%s\n' "
    _restic_probe+="\"\${RESTIC_FROM_REPOSITORY:-}\" \"\${RESTIC_FROM_PASSWORD:-}\" "
    _restic_probe+="\"\${RESTIC_FROM_PASSWORD_FILE:-}\" \"\${RESTIC_FROM_PASSWORD_COMMAND:-}\" "
    _restic_probe+="\"\${RESTIC_FROM_KEY_HINT:-}\" \"\${MQTT_PASSWORD+set}\" >'${_copy_dump}'"

    run --separate-stderr _run_copy \
        MOCK_MOSQUITTO_SUB_PAYLOAD='{"wire_connected":true}' \
        MOCK_RESTIC_ON_COPY_CMD="${_restic_probe}" \
        REPO_PREFLIGHT_CMD="${_probe}" \
        REPO_POST_VERIFY_CMD="${_probe}; exit 6" \
        --env-file "${CASE_CFG}/.env.restic.cloud-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 6

    local _exp_restic="sftp:alice@backup.example.com:/srv/restic/primary-infra|source-secret-password"
    _exp_restic+="|/tmp/source-pass-file|echo source-pass-cmd|source-key-hint|"
    assert_equal "$(cat "${_copy_dump}")" "${_exp_restic}"
    assert_equal "$(cat "${_hook_report}")" \
        $'rclone:cloud:/restic/cloud-infra|||||\nrclone:cloud:/restic/cloud-infra|||||'
    assert_equal "$(cat "${_notify_report}")" "err|rclone:cloud:/restic/cloud-infra|||||"
}

@test "check-prune: Regression: restic-fleet check enriches summaries larger than 128 KiB without ARG_MAX failure" {
    local _big_pad _summary_file _big_bin
    _big_pad="$(printf '%*s' 180000 '' | tr ' ' 'x')"
    _summary_file="${CASE_DIR}/big-check-summary.json"
    printf '{"message_type":"summary","num_errors":0,"pad":"%s"}\n' "${_big_pad}" >"${_summary_file}"

    _big_bin="${CASE_DIR}/big-restic-bin"
    mkdir -p "${_big_bin}"
    write_exec "${_big_bin}/restic" <<EOF
#!${BASH}
cat "${_summary_file}"
EOF

    run --separate-stderr _run_check \
        PATH="${_big_bin}:${MOCK_BIN}:${PATH}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    refute_stderr
    run jq -e '.num_errors == 0 and (.last_checked | length > 0)' <<<"${output}"
    assert_success
}

@test "check-prune: Verify restic-fleet check defaults to human summary and supports --output=json" {
    local _check_bin="${CASE_DIR}/check-output-bin"
    mkdir -p "${_check_bin}"
    write_exec "${_check_bin}/restic" <<EOF
#!${BASH}
printf '%s\n' "\${MOCK_CHECK_PAYLOAD}"
EOF

    # 1. --help documents --output <mode>; invalid or missing value fails with zero mock calls
    run --separate-stderr _run_check --help
    assert_success
    assert_output --partial "  --output <mode>"
    refute_stderr
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_check \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=yaml
    assert_failure 1
    assert_stderr --partial "Invalid --output mode"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_check \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output
    assert_failure 1
    assert_stderr --partial "--output requires a value"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 2. Default human summary for clean check keeps MQTT payload compact JSON
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-13T06:00:00Z" \
        PATH="${_check_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_CHECK_PAYLOAD='{"message_type":"summary","num_errors":0,"broken_packs":null,"suggest_repair_index":false,"suggest_prune":false}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    assert_output --partial "Repository check:  OK (0 errors)"
    assert_output --partial "Checked at:        2026-12-13T06:00:00Z"
    refute_output --partial "Broken packs:"
    refute_output --partial "Suggested actions:"
    refute_output --partial '"message_type":'
    assert_equal "$(jq -r '.num_errors' <<<"$(mock_mqtt_payload 3)")" "0"

    # 3. Error summary prints FAILED, broken packs, and suggested actions (plural + singular)
    run --separate-stderr _run_check \
        PATH="${_check_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_CHECK_PAYLOAD='{"message_type":"summary","num_errors":2,"broken_packs":["pack123","pack456"],"suggest_repair_index":true,"suggest_prune":true}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 1
    assert_output --partial "Repository check:  FAILED (2 errors)"
    assert_output --partial "Broken packs:      pack123, pack456"
    assert_output --partial "Suggested actions: repair-index, prune"

    run --separate-stderr _run_check \
        PATH="${_check_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_CHECK_PAYLOAD='{"message_type":"summary","num_errors":1,"broken_packs":null,"suggest_repair_index":false,"suggest_prune":false}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 1
    assert_output --partial "Repository check:  FAILED (1 error)"

    # 4. --output json (space form) emits pure compact JSON
    run --separate-stderr _run_check \
        MOCK_DATE_UTC="2026-12-13T06:00:00Z" \
        PATH="${_check_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_CHECK_PAYLOAD='{"message_type":"summary","num_errors":0,"broken_packs":null,"suggest_repair_index":false,"suggest_prune":false}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output json
    assert_success
    refute_stderr
    assert_equal "$(jq -r '.num_errors' <<<"${output}")" "0"
    assert_equal "$(jq -r '.last_checked' <<<"${output}")" "2026-12-13T06:00:00Z"
}

@test "check-prune: Regression: restic-fleet copy accepts relative leading-hyphen --from-env-file directories" {
    _write_cloud_env
    local _rel_dir="${CASE_DIR}/-from-dir"
    mkdir -p "${_rel_dir}"
    cp "${CASE_CFG}/.env.restic.primary-infra" "${_rel_dir}/.env.restic.src"
    chmod 0600 "${_rel_dir}/.env.restic.src"

    # Run from CASE_DIR so -from-dir is a relative leading-hyphen path
    run --separate-stderr bash -euo pipefail -c '
        cd "$1"
        exec env PATH="$2" MOCK_LOG="$3" "$4" copy --env-file "$5" --from-env-file "-from-dir/.env.restic.src"
    ' _ "${CASE_DIR}" "${MOCK_BIN}:${PATH}" "${MOCK_LOG}" "${FLEET_BIN}" "${CASE_CFG}/.env.restic.cloud-infra"
    assert_success
    refute_stderr --partial "dirname: invalid option"
}

@test "check-prune: Regression: restic-fleet check and copy fail fast when readlink -f is unavailable" {
    local _no_readlink="${CASE_DIR}/no-readlink-bin"
    mkdir -p "${_no_readlink}"
    cat >"${_no_readlink}/readlink" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    chmod 0755 "${_no_readlink}/readlink"
    mock_install_uname "${_no_readlink}"

    run --separate-stderr env \
        -u RESTIC_FLEET_BIN_PATH \
        PATH="${_no_readlink}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${BASH}" "${FLEET_BIN}" check --help
    assert_failure
    assert_stderr --partial "readlink -f"

    run --separate-stderr env \
        -u RESTIC_FLEET_BIN_PATH \
        PATH="${_no_readlink}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${BASH}" "${FLEET_BIN}" copy --help
    assert_failure
    assert_stderr --partial "readlink -f"

    run --separate-stderr env \
        -u RESTIC_FLEET_BIN_PATH \
        PATH="${_no_readlink}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${BASH}" "${FLEET_BIN}" prune --help
    assert_failure
    assert_stderr --partial "readlink -f"
}

@test "check-prune: Verify prune --dry-run and -n use --no-lock and skip unlock, hooks, MQTT, notify, and stats" {
    run --separate-stderr _run_prune --help
    assert_success
    assert_output --partial "  -n, --dry-run"

    # Case 1: --dry-run skips retry-lock, unlock, post-verify, --with-stats, MQTT, and notify
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_POST_VERIFY_CMD="exit 19" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats \
        --dry-run
    assert_success
    assert_output --partial "Dry-run mode enabled"
    assert_output --partial "Skipping --with-stats in dry-run mode"
    assert_equal "$(mock_mqtt_count)" "0"

    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][prune][--dry-run]"
    refute_output --partial "[--retry-lock]"
    refute_output --partial "RESTIC(stats|"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    refute_output --partial "MOSQUITTO_PUB("
    refute_output --partial "NOTIFY_SEND:"

    # Case 2: -n failure propagates exit code without unlock, MQTT, or notifications
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_PRUNE=5 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        -n
    assert_failure 5
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    refute_output --partial "NOTIFY_SEND:"

    # Case 3: --dry-run runs phase::prereq while skipping gate::host, MQTT, and notifications
    mock_reset_logs
    run --separate-stderr _run_prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        MOCK_NM_ONLINE_EXIT=4 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --dry-run \
        -v
    assert_success
    assert_stderr --partial "[phase::prereq] nm-online: ok"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "NM_ONLINE:"
    refute_output --partial "NOTIFY_SEND:"
}

@test "check-prune: Verify exact literal compact JSON contract for check --output json and MQTT state" {
    local _clean_exp='{"message_type":"summary","num_errors":0,"broken_packs":null,'
    _clean_exp+='"suggest_repair_index":false,"suggest_prune":false,"last_checked":"2026-12-25T11:00:00Z"}'

    # 1. Clean check with -v keeps stdout strictly compact literal JSON matching MQTT /state
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-25T11:00:00Z" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json \
        -v
    assert_success
    assert_stderr --partial "[restic] Running restic check"
    assert_equal "${output}" "${_clean_exp}"
    assert_equal "$(mock_mqtt_payload 3)" "${_clean_exp}"

    # 2. Error summary preserves broken_packs array, booleans, integer num_errors, and adds last_checked
    mock_reset_logs
    local _err_in='{"message_type":"summary","num_errors":2,"broken_packs":["pack123","pack456"],'
    _err_in+='"suggest_repair_index":true,"suggest_prune":true}'
    local _err_exp='{"message_type":"summary","num_errors":2,"broken_packs":["pack123","pack456"],'
    _err_exp+='"suggest_repair_index":true,"suggest_prune":true,"last_checked":"2026-12-25T11:05:00Z"}'
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-25T11:05:00Z" \
        MOCK_RESTIC_EXIT_CHECK=1 \
        MOCK_RESTIC_STDOUT_CHECK="${_err_in}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output json \
        -q
    assert_failure 1
    assert_equal "${output}" "${_err_exp}"
    assert_equal "$(mock_mqtt_payload 3)" "${_err_exp}"

    # 3. Missing summary object emits empty stdout under --output=json
    mock_reset_logs
    run --separate-stderr _run_check \
        MOCK_RESTIC_EXIT_CHECK=0 \
        MOCK_RESTIC_STDOUT_CHECK="no errors were found" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    assert_stderr --partial "Warning:"
    refute_output
}

@test "check-prune: Verify check --restic-verbose streams non-summary lines to stderr and preserves JSON contract" {
    local _check_stream="${CASE_DIR}/check-stream.txt"
    local _summary='{"message_type":"summary","num_errors":0,"broken_packs":null,"suggest_repair_index":false,"suggest_prune":false}'
    local _exp='{"message_type":"summary","num_errors":0,"broken_packs":null,"suggest_repair_index":false,"suggest_prune":false,"last_checked":"2026-12-26T01:00:00Z"}'
    printf 'create exclusive lock for repository\n%s\n{"message_type":"status","info":"detail"}\nfinal-no-newline' \
        "${_summary}" >"${_check_stream}"

    # 1. --restic-verbose 2 streams non-summary lines (including final line without newline) to stderr only
    run --separate-stderr _run_check \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-26T01:00:00Z" \
        MOCK_RESTIC_STDOUT_CHECK_FILE="${_check_stream}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json \
        --restic-verbose 2
    assert_success
    assert_equal "${output}" "${_exp}"
    assert_equal "$(mock_mqtt_payload 3)" "${_exp}"
    assert_stderr --partial "create exclusive lock for repository"
    assert_stderr --partial '{"message_type":"status","info":"detail"}'
    assert_stderr --partial "final-no-newline"
    run grep '^RESTIC(check|' "${MOCK_LOG}"
    assert_output --partial '[--json][--verbose=2]'

    # 2. Repeated flags (last wins) + -q suppresses stderr streaming while still forwarding --verbose=1
    mock_reset_logs
    run --separate-stderr _run_check \
        MOCK_DATE_UTC="2026-12-26T01:00:00Z" \
        MOCK_RESTIC_STDOUT_CHECK_FILE="${_check_stream}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output json \
        --restic-verbose 2 \
        --restic-verbose=1 \
        -q
    assert_success
    assert_equal "${output}" "${_exp}"
    refute_stderr
    run grep '^RESTIC(check|' "${MOCK_LOG}"
    assert_output --partial '[--json][--verbose=1]'

    # 3. Unset --restic-verbose drops non-summary lines and omits --verbose
    mock_reset_logs
    run --separate-stderr _run_check \
        MOCK_DATE_UTC="2026-12-26T01:00:00Z" \
        MOCK_RESTIC_STDOUT_CHECK_FILE="${_check_stream}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    assert_equal "${output}" "${_exp}"
    refute_stderr
    run grep -- '--verbose' "${MOCK_LOG}"
    assert_failure 1

    # 4. Exit 11 and non-zero exit 2 survive streaming identically
    mock_reset_logs
    run --separate-stderr _run_check \
        MOCK_RESTIC_EXIT_CHECK=11 \
        MOCK_RESTIC_STDOUT_CHECK_FILE="${_check_stream}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --restic-verbose 1
    assert_failure 11
    assert_stderr --partial "create exclusive lock for repository"
    assert_stderr --partial "exit 11"

    mock_reset_logs
    run --separate-stderr _run_check \
        MOCK_RESTIC_EXIT_CHECK=2 \
        MOCK_RESTIC_STDOUT_CHECK_FILE="${_check_stream}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --restic-verbose 2
    assert_failure 2
    assert_stderr --partial "final-no-newline"
}

@test "check-prune: Verify prune and copy forward --restic-verbose when set and omit when unset" {
    cat >"${CASE_CFG}/.env.restic.source" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/source"
RESTIC_PASSWORD="synthetic-source-password"
EOF
    chmod 0600 "${CASE_CFG}/.env.restic.source"

    # prune live: --restic-verbose 2
    mock_reset_logs
    run --separate-stderr _run_prune \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --restic-verbose 2
    assert_success
    run grep '^RESTIC(prune|' "${MOCK_LOG}"
    assert_output --partial '[prune][--verbose=2]'

    # prune --dry-run: --restic-verbose=1
    mock_reset_logs
    run --separate-stderr _run_prune \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --dry-run \
        --restic-verbose=1
    assert_success
    run grep '^RESTIC(prune|' "${MOCK_LOG}"
    assert_output --partial '[--no-lock][prune][--dry-run][--verbose=1]'

    # prune unset: no --verbose
    mock_reset_logs
    run --separate-stderr _run_prune \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run grep -- '--verbose' "${MOCK_LOG}"
    assert_failure 1

    # copy live: --restic-verbose 1, then repeated =2 (last wins)
    mock_reset_logs
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.source" \
        --restic-verbose 1 \
        --restic-verbose=2
    assert_success
    run grep '^RESTIC(copy|' "${MOCK_LOG}"
    assert_output --partial '[copy][--verbose=2]'

    # copy unset: no --verbose
    mock_reset_logs
    run --separate-stderr _run_copy \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.source"
    assert_success
    run grep -- '--verbose' "${MOCK_LOG}"
    assert_failure 1

    # prune live: -q with --restic-verbose 2 suppresses stdout while keeping stderr
    mock_reset_logs
    run --separate-stderr _run_prune \
        MOCK_RESTIC_STDOUT_PRUNE="prune-stdout-noise" \
        MOCK_RESTIC_STDERR_PRUNE="prune-stderr-detail" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --restic-verbose 2 \
        -q
    assert_success
    refute_output --partial "prune-stdout-noise"
    assert_stderr --partial "prune-stderr-detail"
    run grep '^RESTIC(prune|' "${MOCK_LOG}"
    assert_output --partial '[prune][--verbose=2]'

    # prune --dry-run: -q with --restic-verbose=2 suppresses stdout while keeping stderr
    mock_reset_logs
    run --separate-stderr _run_prune \
        MOCK_RESTIC_STDOUT_PRUNE="prune-dry-stdout-noise" \
        MOCK_RESTIC_STDERR_PRUNE="prune-dry-stderr-detail" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --dry-run \
        --restic-verbose=2 \
        -q
    assert_success
    refute_output --partial "prune-dry-stdout-noise"
    assert_stderr --partial "prune-dry-stderr-detail"
    run grep '^RESTIC(prune|' "${MOCK_LOG}"
    assert_output --partial '[--no-lock][prune][--dry-run][--verbose=2]'

    # copy live: -q with --restic-verbose 2 suppresses stdout while keeping stderr
    mock_reset_logs
    run --separate-stderr _run_copy \
        MOCK_RESTIC_STDOUT_COPY="copy-stdout-noise" \
        MOCK_RESTIC_STDERR_COPY="copy-stderr-detail" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --from-env-file "${CASE_CFG}/.env.restic.source" \
        --restic-verbose 2 \
        -q
    assert_success
    refute_output --partial "copy-stdout-noise"
    assert_stderr --partial "copy-stderr-detail"
    run grep '^RESTIC(copy|' "${MOCK_LOG}"
    assert_output --partial '[copy][--verbose=2]'
}
