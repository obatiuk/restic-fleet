#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    FLEET_BIN="${REPO_ROOT}/src/bin/restic-fleet"

    CASE_DIR="${BATS_TEST_TMPDIR}/case"
    CASE_CFG="${CASE_DIR}/cfg"
    CASE_LOCK="${CASE_DIR}/backup.lock"
    mkdir -p "${CASE_CFG}"
    mock_init "${CASE_DIR}/mocks"
    mock_install_all

    cat >"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary-infra"
RESTIC_PASSWORD="synthetic-test-password"
EOF

    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--verbose --host myhost --tag srv,linux /srv/app)
BACKUP_ARGS_COMPARE=(--host myhost --tag srv,linux)
BACKUP_ARGS_FORGET=(--keep-last 10 --keep-daily 7 --group-by host,tags --host myhost --tag srv,linux)
BACKUP_ARGS_STATS=(--host myhost --tag srv,linux)
EOF
}

_backup_env() {
    local _bin_path="${1:-${MOCK_BIN}}"
    BACKUP_BASE_ENV=(
        PATH="${MOCK_BIN}:${PATH}"
        RESTIC_FLEET_BIN_PATH="${_bin_path}"
        REPO_LOCK_FILE="${CASE_LOCK}"
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version"
    )
}

_run_backup_bin() {
    local _bin="$1"
    shift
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
    _backup_env "${_bin_path}"
    env "${BACKUP_BASE_ENV[@]}" ${_env[@]+"${_env[@]}"} "${_bin}" backup "$@"
}

_run_backup() {
    _run_backup_bin "${FLEET_BIN}" "$@"
}

_install_raw_stats_fail_bin() {
    local _dir="$1"
    local _exit_code="$2"
    mkdir -p "${_dir}"
    write_exec "${_dir}/restic" <<EOF
#!${BASH}
set -uo pipefail
_has_stats=0
_has_raw=0
_prev=""
for _a in "\$@"; do
    if [[ "\${_a}" == "stats" ]]; then
        _has_stats=1
    elif [[ "\${_a}" == "--mode=raw-data" || ("\${_prev}" == "--mode" && "\${_a}" == "raw-data") ]]; then
        _has_raw=1
    fi
    _prev="\${_a}"
done
if ((_has_stats && _has_raw)); then
    printf 'RESTIC(stats|repo=%s|from=%s):' "\${RESTIC_REPOSITORY:-}" "\${RESTIC_FROM_REPOSITORY:-}" >>"${MOCK_LOG}"
    for _a in "\$@"; do
        printf '[%s]' "\${_a}" >>"${MOCK_LOG}"
    done
    printf '\n' >>"${MOCK_LOG}"
    exit ${_exit_code}
fi
exec "${MOCK_BIN}/restic" "\$@"
EOF
}

_run_backup_pgroup() {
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
    _backup_env "${_bin_path}"
    _run_in_new_pgroup env "${BACKUP_BASE_ENV[@]}" ${_env[@]+"${_env[@]}"} "${FLEET_BIN}" backup "$@"
}

_install_notify_exec() {
    local _path="$1"
    write_exec "${_path}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF
}

_run_in_new_pgroup() {
    if command -v setsid >/dev/null 2>&1 &&
        env --default-signal=HUP --default-signal=INT --default-signal=TERM true 2>/dev/null; then
        exec setsid env --default-signal=HUP --default-signal=INT --default-signal=TERM "$@"
    elif command -v perl >/dev/null 2>&1; then
        # macOS lacks setsid(1) and GNU env --default-signal; reset signals and start a session.
        exec perl -MPOSIX=setsid -e '
            $SIG{HUP} = $SIG{INT} = $SIG{TERM} = "DEFAULT";
            if (setsid() < 0 && getpgrp(0) != $$) { die "setsid: $!\n"; }
            exec { $ARGV[0] } @ARGV or die "exec: $!\n";
        ' -- "$@"
    else
        exec "$@"
    fi
}

@test "backup-agent: Verify restic-fleet backup --help documents options and rejects unknown, removed, or missing flags" {
    run --separate-stderr _run_backup --help
    assert_success
    assert_output --partial "Usage:"
    assert_output --partial "  --env-file <path>"
    assert_output --partial "  --conf-file <path>"
    assert_output --partial "  --config-dir <dir>"
    assert_output --partial ".env.restic.*"
    assert_output --partial ".conf.backup.*"
    assert_output --partial "  --instance <conf>-<env>"
    assert_output --partial "  --backup-conf-name <name>"
    assert_output --partial -- "--with-stats"
    assert_output --partial -- "--prune-mode"
    assert_output --partial "default: none"
    refute_output --partial "choose one"
    refute_output --partial -- "--env <"
    refute_output --partial -- "--conf <"
    refute_stderr
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_backup \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --conf-file "${CASE_CFG}/.conf.backup.srv" \
        --totally-unknown-flag
    assert_failure
    assert_stderr --partial -- "--totally-unknown-flag"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --env "primary-infra" \
        --conf "srv"
    assert_failure
    assert_stderr --partial -- "--env"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_backup
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "backup-agent: Verify explicit mode layers defaults and cleans temp files on success and failure" {
    local _tmp_artifact="${CASE_DIR}/export-ok.dss"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RETRY_LOCK="25m"
EOF

    cat >"${CASE_CFG}/.conf.backup.srv" <<EOF
printf 'synthetic-export\n' >"${_tmp_artifact}"
restic-fleet::config::register-temp-file "${_tmp_artifact}"
BACKUP_PRUNE_MODE="forget"
BACKUP_ARGS_BACKUP=(--host myhost --tag srv /srv/app)
BACKUP_ARGS_COMPARE=(--host myhost --tag srv)
BACKUP_ARGS_FORGET=(--keep-last 5 --host myhost --tag srv)
BACKUP_ARGS_STATS=(--host myhost --tag srv)
EOF

    run --separate-stderr _run_backup \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --conf-file "${CASE_CFG}/.conf.backup.srv"
    assert_success
    assert_path_absent "${_tmp_artifact}"

    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][25m][backup][--json]"
    assert_output --partial "repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|"

    # Verify BACKUP_TEMP_FILES also cleaned on failure
    local _tmp_fail="${CASE_DIR}/export-fail.dss"
    cat >"${CASE_CFG}/.conf.backup.srv" <<EOF
printf 'synthetic-export\n' >"${_tmp_fail}"
restic-fleet::config::register-temp-file "${_tmp_fail}"
BACKUP_ARGS_BACKUP=(--host myhost --tag srv /srv/app)
BACKUP_ARGS_FORGET=(--keep-last 5)
EOF
    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_EXIT_BACKUP=1 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --conf-file "${CASE_CFG}/.conf.backup.srv"
    assert_failure 1
    assert_path_absent "${_tmp_fail}"
}

@test "backup-agent: Verify unit mode resolves hyphenated instance, layers overrides, and rotates logs" {
    local _log_dir="${CASE_DIR}/logs"
    mkdir -p "${_log_dir}"
    printf '012345678901234567890123456789\n' >"${_log_dir}/backup.log"

    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RETRY_LOCK="40m"
BACKUP_PRUNE_MODE="none"
EOF
    cat >>"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="forget"
EOF

    run --separate-stderr _run_backup \
        RESTIC_FLEET_LOG_DIR="${_log_dir}" \
        RESTIC_FLEET_LOG_MAX_BYTES=10 \
        RESTIC_FLEET_LOG_MAX_GENERATIONS=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success

    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][40m][backup][--json]"
    assert_output --partial "RESTIC(forget|"
    assert [ -f "${_log_dir}/backup.log.1.gz" ]
    assert_equal "$(wc -c <"${_log_dir}/backup.log" | tr -d ' \t\n')" "0"
}

@test "backup-agent: Verify --retry-lock defaults to 30m and honors override across backup and forget" {
    run --separate-stderr _run_backup \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --conf-file "${CASE_CFG}/.conf.backup.srv" \
        --prune-mode forget
    assert_success

    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(backup|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):[--retry-lock][30m]"
    assert_output --partial "[--retry-lock][30m][backup][--json]"
    assert_output --partial \
        "RESTIC(forget|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):[--retry-lock][30m][forget]"

    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_RETRY_LOCK="45m" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --conf-file "${CASE_CFG}/.conf.backup.srv" \
        --prune-mode forget-prune
    assert_success

    run cat "${MOCK_LOG}"
    assert_output --partial "[--retry-lock][45m][backup][--json]"
    assert_output --partial "[--retry-lock][45m][forget][--prune]"
}

@test "backup-agent: Verify guarded diff skips when fewer than 2 snapshots exist and diffs last 2 with --no-lock" {
    # Case 1: 0 snapshots ([])
    run --separate-stderr _run_backup \
        MOCK_RESTIC_STDOUT_SNAPSHOTS='[]' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_output --partial "Skipping snapshot diff"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(diff|"

    # Case 2: null snapshots payload (older restic behavior)
    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_STDOUT_SNAPSHOTS='null' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(diff|"

    # Case 3: 1 snapshot
    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_STDOUT_SNAPSHOTS='[{"id":"snap1111","time":"2026-12-13T01:00:00Z"}]' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(diff|"

    # Case 4: 3 snapshots -> diffs the last 2 in chronological order with --no-lock
    mock_reset_logs
    local _snaps='[{"id":"snap1111","time":"2026-12-11T01:00:00Z"},'
    _snaps+='{"id":"snap3333","time":"2026-12-13T01:00:00Z"},'
    _snaps+='{"id":"snap2222","time":"2026-12-12T01:00:00Z"}]'
    run --separate-stderr _run_backup \
        MOCK_RESTIC_STDOUT_SNAPSHOTS="${_snaps}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][snapshots][--json][--host][myhost][--tag][srv,linux]"
    assert_output --partial "[--no-lock][diff][snap2222][snap3333]"

    # Case 5: unset BACKUP_ARGS_COMPARE uses default --host/--tag args
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv /srv/app)
BACKUP_ARGS_FORGET=(--keep-last 5)
EOF
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][snapshots][--json][--host][myhost][--tag][srv]"
}

@test "backup-agent: Verify BACKUP_PRUNE_MODE values, CLI --prune-mode overrides, and invalid mode rejections" {
    # Put --prune inside BACKUP_ARGS_FORGET to prove default 'none' skips forget, 'forget' strips it, and 'forget-prune' avoids duplication
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv /srv/app)
BACKUP_ARGS_COMPARE=(--host myhost --tag srv)
BACKUP_ARGS_FORGET=(--prune --keep-last 10 --keep-daily 7 --prune=true)
BACKUP_ARGS_STATS=(--host myhost --tag srv)
EOF

    # Default mode: none (skips forget and prune even when BACKUP_ARGS_FORGET contains --prune)
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_output --partial "Skipping forget/prune (BACKUP_PRUNE_MODE=none)."
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(forget|"
    refute_output --partial "RESTIC(prune|"

    # Empty BACKUP_PRUNE_MODE also defaults to none (never runs forget or prune)
    mock_reset_logs
    run --separate-stderr _run_backup \
        BACKUP_PRUNE_MODE="" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_output --partial "Skipping forget/prune (BACKUP_PRUNE_MODE=none)."
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(forget|"
    refute_output --partial "RESTIC(prune|"

    # Omitted BACKUP_PRUNE_MODE under --dry-run also skips forget and prune
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --dry-run
    assert_success
    assert_output --partial "Skipping forget/prune (BACKUP_PRUNE_MODE=none)."
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(forget|"
    refute_output --partial "RESTIC(prune|"

    # Config mode: forget (strips --prune and --prune=true)
    mock_reset_logs
    run --separate-stderr _run_backup \
        BACKUP_PRUNE_MODE="forget" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_output --partial "Skipping prune (BACKUP_PRUNE_MODE=forget)."
    local _forget_line
    _forget_line="$(grep '^RESTIC(forget|' "${MOCK_LOG}" || true)"
    run printf '%s\n' "${_forget_line}"
    assert_output --partial "[forget][--keep-last][10][--keep-daily][7]"
    refute_output --partial "[--prune]"
    refute_output --partial "[--prune=true]"

    # Config mode: forget-prune (single --prune, no duplicate)
    mock_reset_logs
    run --separate-stderr _run_backup \
        BACKUP_PRUNE_MODE="forget-prune" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    _forget_line="$(grep '^RESTIC(forget|' "${MOCK_LOG}" || true)"
    run printf '%s\n' "${_forget_line}"
    assert_output --partial "[--retry-lock][30m][forget][--prune][--keep-last][10][--keep-daily][7]"
    local _prune_count
    _prune_count="$(printf '%s\n' "${_forget_line}" | grep -o '\[--prune\]' | wc -l | tr -d ' \t\n')"
    assert_equal "${_prune_count}" "1"

    # Config mode: none (skips forget)
    mock_reset_logs
    run --separate-stderr _run_backup \
        BACKUP_PRUNE_MODE="none" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(forget|"

    # CLI --prune-mode overrides config BACKUP_PRUNE_MODE
    cat >>"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="none"
EOF
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget-prune
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[forget][--prune]"

    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode=forget
    assert_success
    _forget_line="$(grep '^RESTIC(forget|' "${MOCK_LOG}" || true)"
    run printf '%s\n' "${_forget_line}"
    assert_output --partial "[forget][--keep-last]"
    refute_output --partial "[--prune]"

    # Invalid BACKUP_PRUNE_MODE in .conf.backup.* fails loudly BEFORE running backup or publishing Running
    cat >>"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="invalid-mode"
EOF
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure
    assert_stderr --partial "invalid-mode"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(backup|"

    # Invalid BACKUP_PRUNE_MODE from environment also fails loudly BEFORE running backup
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv /srv/app)
BACKUP_ARGS_COMPARE=(--host myhost --tag srv)
BACKUP_ARGS_FORGET=(--prune --keep-last 10 --keep-daily 7 --prune=true)
BACKUP_ARGS_STATS=(--host myhost --tag srv)
EOF
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        BACKUP_PRUNE_MODE="invalid-env-mode" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure
    assert_stderr --partial "invalid-env-mode"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(backup|"

    # Invalid CLI --prune-mode fails loudly BEFORE running backup
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode bogus
    assert_failure
    assert_stderr --partial "bogus"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(backup|"
}

@test "backup-agent: Verify forget failure preserves exit code, publishes Failure, skips stats, and notifies critical" {
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_FORGET=7 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget
    assert_failure 7

    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 1)" "homeassistant/device/restic-backup-myhost-srv-primary-infra/config"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_retain 3)" "1"

    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(stats|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "backup-agent: Verify exit 11 skips restic unlock while non-11 failures run bounded timeout 15 unlock" {
    # Case 1: exit 11 during backup -> skips unlock, publishes Failure, notifies err, exits 11
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_BACKUP=11 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # Case 2: exit 11 during forget -> skips unlock, publishes Failure, exits 11
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_FORGET=11 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget
    assert_failure 11
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"

    # Case 3: non-11 failure (exit 1) during backup -> runs timeout 15 restic unlock
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_BACKUP=1 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 1
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"

    # Case 4: non-11 failure (exit 2) during forget -> runs timeout 15 restic unlock
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_FORGET=2 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget
    assert_failure 2
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
}

@test "backup-agent: Verify REPO_POST_VERIFY_CMD runs after forget and failure aborts before Idle without unlock" {
    local _marker="${CASE_DIR}/verified.ok"
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_POST_VERIFY_CMD="printf 'ok\n' >'${_marker}'" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_equal "$(cat "${_marker}")" "ok"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'

    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_POST_VERIFY_CMD="exit 19" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 19
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'

    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "RESTIC(stats|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "backup-agent: Verify buffered snapshot stats merge populates all 11 HA sensor fields and enforces MQTT publish ordering" {
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" \
        MQTT_PORT="8883" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success

    assert_equal "$(mock_mqtt_count)" "4"

    local _base_topic="homeassistant/device/restic-backup-myhost-srv-primary-infra"
    assert_equal "$(mock_mqtt_topic 1)" "${_base_topic}/config"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_topic 2)" "${_base_topic}/state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_base_topic}/stats"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_topic 4)" "${_base_topic}/state"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'

    local _config_json _stats_json
    _config_json="$(mock_mqtt_payload 1)"
    _stats_json="$(mock_mqtt_payload 3)"

    assert_equal "$(jq -r '.device.name' <<<"${_config_json}")" "Restic Backup: srv/primary-infra@myhost"
    assert_equal "$(jq -r '.backup_start' <<<"${_stats_json}")" "2026-12-13T01:00:00Z"
    assert_equal "$(jq -r '.backup_end' <<<"${_stats_json}")" "2026-12-13T01:00:05Z"
    assert_equal "$(jq -r '.files_new' <<<"${_stats_json}")" "3"
    assert_equal "$(jq -r '.files_changed' <<<"${_stats_json}")" "1"
    assert_equal "$(jq -r '.files_unmodified' <<<"${_stats_json}")" "42"
    assert_equal "$(jq -r '.total_files_processed' <<<"${_stats_json}")" "46"
    assert_equal "$(jq -r '.total_file_count' <<<"${_stats_json}")" "1234"
    assert_equal "$(jq -r '.dirs_new' <<<"${_stats_json}")" "1"
    assert_equal "$(jq -r '.dirs_changed' <<<"${_stats_json}")" "2"
    assert_equal "$(jq -r '.dirs_unmodified' <<<"${_stats_json}")" "10"
    assert_equal "$(jq -r '.total_size' <<<"${_stats_json}")" "5368709120"

    # Verify stats invalid JSON aborts BEFORE Idle without spurious unlock
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_STDOUT_STATS="not-json" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"

    # Verify stats MQTT publish failure prevents Idle
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC="/stats" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'
}

@test "backup-agent: Verify REPO_MQTT_ENABLED=false default completes cleanly with zero mosquitto_pub calls" {
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "MOSQUITTO_PUB("
}

@test "backup-agent: Verify summary and stats merge handles payloads larger than ARG_MAX and streams snapshots JSON" {
    local _big_bin="${CASE_DIR}/big-restic-bin"
    mkdir -p "${_big_bin}"
    write_exec "${_big_bin}/restic" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
_sub=""
_prev=""
for _arg in "$@"; do
    if [[ "${_prev}" == "--retry-lock" ]]; then
        _prev=""
        continue
    fi
    case "${_arg}" in
        --retry-lock) _prev="--retry-lock" ;;
        --no-lock) ;;
        *) _sub="${_arg}"; break ;;
    esac
done
case "${_sub}" in
    backup)
        _pad="$(awk 'BEGIN { for (i = 0; i < 160000; i++) printf "x" }')"
        printf '{"message_type":"summary","files_new":3,"files_changed":1,"files_unmodified":42,'
        printf '"total_files_processed":46,"dirs_new":1,"dirs_changed":2,"dirs_unmodified":10,'
        printf '"pad":"%s"}\n' "${_pad}"
        ;;
    snapshots)
        printf '[]\n'
        ;;
    stats)
        printf '{"total_size":5368709120,"total_file_count":1234}\n'
        ;;
esac
EOF

    run --separate-stderr _run_backup \
        REPO_RESTIC_CMD="${_big_bin}/restic" \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    local _stats_json
    _stats_json="$(mock_mqtt_payload 3)"
    assert_equal "$(jq -r '.total_size' <<<"${_stats_json}")" "5368709120"
    assert_equal "$(jq -r '.files_new' <<<"${_stats_json}")" "3"

    # Invalid snapshots JSON fails with parse error; restic exit 11 is preserved without masking
    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_STDOUT_SNAPSHOTS="not-valid-json" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 1
    assert_stderr --partial "Failed to parse JSON output from restic snapshots."

    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_EXIT_SNAPSHOTS="11" \
        MOCK_RESTIC_STDOUT_SNAPSHOTS="not-valid-json" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    refute_stderr --partial "Failed to parse JSON output from restic snapshots."
}

@test "backup-agent: Verify pre-flight failure aborts before locking, MQTT Running, and restic while notifying" {
    local _tmp_artifact="${CASE_DIR}/preflight-temp.dss"
    cat >>"${CASE_CFG}/.conf.backup.srv" <<EOF
printf 'temp\n' >"${_tmp_artifact}"
restic-fleet::config::register-temp-file "${_tmp_artifact}"
EOF

    # Case 1: nm-online failure
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        MOCK_NM_ONLINE_EXIT=4 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 4
    assert_path_absent "${_tmp_artifact}"
    run cat "${MOCK_LOG}"
    assert_output --partial "NM_ONLINE:"
    refute_output --partial "RESTIC("
    refute_output --partial "MOSQUITTO_PUB("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # Case 2: custom pre-flight command failure
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="synology" \
        REPO_PREFLIGHT_CMD="exit 9" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 9
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "SYNOLOGSET1:[sys][err]"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
}

@test "backup-agent: Verify --with-stats forwards args before Idle and failure transitions to Failure" {
    local _staged="${CASE_DIR}/staged-with-stats"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    # Case 1: Explicit mode --with-stats runs internal stats before backup Idle (human stdout, no raw JSON)
    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --conf-file "${CASE_CFG}/.conf.backup.srv" \
        --with-stats
    assert_success
    assert_output --partial "Repository size:   10.00 GiB (10737418240 bytes)"
    refute_output --partial '"total_size":'

    local _bkp_base="homeassistant/device/restic-backup-myhost-srv-primary-infra"
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    assert_equal "$(mock_mqtt_count)" "10"
    assert_equal "$(mock_mqtt_topic 3)" "${_bkp_base}/stats"
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 5)" "${_bkp_base}/config"
    assert_equal "$(mock_mqtt_topic 6)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 7)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_topic 8)" "${_repo_base}/stats"
    assert_equal "$(mock_mqtt_topic 9)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 9)" '{"state":"Idle"}'
    assert_equal "$(mock_mqtt_topic 10)" "${_bkp_base}/state"
    assert_equal "$(mock_mqtt_payload 10)" '{"state":"Idle"}'

    run cat "${MOCK_LOG}"
    assert_output --partial \
        "RESTIC(stats|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):[--no-lock][stats][--mode][raw-data][--json]"

    # Verify strict order: backup stats publish (seq=3) -> raw-data stats -> backup Idle publish (seq=10)
    local _stats_pub_line _raw_stats_line _idle_pub_line
    _stats_pub_line="$(grep -n 'MOSQUITTO_PUB(.*seq=3)' "${MOCK_LOG}" | cut -d: -f1)"
    _raw_stats_line="$(grep -n '\[--mode\]\[raw-data\]' "${MOCK_LOG}" | cut -d: -f1)"
    _idle_pub_line="$(grep -n 'MOSQUITTO_PUB(.*seq=10)' "${MOCK_LOG}" | cut -d: -f1)"
    assert [ "${_stats_pub_line}" -lt "${_raw_stats_line}" ]
    assert [ "${_raw_stats_line}" -lt "${_idle_pub_line}" ]

    # Case 2: Unit mode --with-stats runs internal stats with backup discovery and next_start
    mock_reset_logs
    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_success
    assert_equal "$(mock_mqtt_count)" "10"
    assert_equal "$(mock_mqtt_topic 7)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_topic 9)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 9)" '{"state":"Idle"}'
    assert_equal "$(mock_mqtt_topic 10)" "${_bkp_base}/state"
    assert_equal "$(mock_mqtt_payload 10)" '{"state":"Idle"}'

    # Case 3: raw-data stats failure prevents Idle and publishes Failure without spurious unlock
    mock_reset_logs
    local _fail_bin="${CASE_DIR}/raw-stats-fail-5"
    _install_raw_stats_fail_bin "${_fail_bin}" 5
    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        PATH="${_fail_bin}:${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_failure 5
    assert_equal "$(mock_mqtt_count)" "9"
    assert_equal "$(mock_mqtt_topic 8)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 8)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_topic 9)" "${_bkp_base}/state"
    assert_equal "$(mock_mqtt_payload 9)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
}

@test "backup-agent: Verify multi-word REPO_RESTIC_CMD passes split wrapper flags across all subcommands and unlock" {
    mock_install_wrapper "fake-sudo"

    cat >>"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="forget"
REPO_RESTIC_CMD="fake-sudo --preserve-env=RESTIC_REPOSITORY restic"
EOF

    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success

    run cat "${MOCK_LOG}"
    assert_output --partial \
        "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic][--retry-lock][30m][backup][--json]"
    assert_output --partial \
        "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic][--no-lock][snapshots][--json]"
    assert_output --partial \
        "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic][--no-lock][diff]"
    assert_output --partial \
        "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic][--retry-lock][30m][forget]"
    assert_output --partial \
        "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic][--no-lock][stats][latest][--json]"

    # Verify non-11 failure passes split multi-word command to timeout unlock
    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_EXIT_BACKUP=1 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 1

    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][fake-sudo][--preserve-env=RESTIC_REPOSITORY][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
}

@test "backup-agent: Verify empty BACKUP_ARGS_BACKUP fails fast before locking, MQTT, or restic" {
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=""
BACKUP_ARGS_FORGET=(--keep-last 5)
EOF

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure
    assert_stderr --partial "BACKUP_ARGS_BACKUP"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("

    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=()
BACKUP_ARGS_FORGET=(--keep-last 5)
EOF

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure
    assert_stderr --partial "BACKUP_ARGS_BACKUP"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
}

@test "backup-agent: Verify MQTT pre-flight check uses REPO_MQTT_ENV_FILE credentials and gates backup execution" {
    cat >"${CASE_CFG}/.env.mqtt" <<'EOF'
MQTT_HOST="mqtt.example.com"
MQTT_PORT="8883"
EOF

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_MQTT_ENV_FILE="${CASE_CFG}/.env.mqtt" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="home/internet/primary/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'" \
        MOCK_MOSQUITTO_SUB_PAYLOAD='{"wire_connected":false}' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    assert_output --partial "MOSQUITTO_SUB:[-h][mqtt.example.com][-p][8883]"
    refute_output --partial "RESTIC("

    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_MQTT_ENV_FILE="${CASE_CFG}/.env.mqtt" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="home/internet/primary/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'" \
        MOCK_MOSQUITTO_SUB_PAYLOAD='{"wire_connected":true}' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'
}

@test "backup-agent: Verify installed PREFIX layout runs internal stats and uses built-in backup helpers" {
    local _prefix="${CASE_DIR}/prefix"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"

    local _os_rel="${CASE_DIR}/os-release"
    printf 'ID=fedora\nVERSION_ID=44\n' >"${_os_rel}"

    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
restic-fleet::backup::build-standard-args --conf-name srv /srv/app
EOF

    run --separate-stderr env \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        REPO_LOCK_FILE="${CASE_LOCK}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        REPO_MQTT_ENABLED="true" \
        "${_prefix}/bin/restic-fleet" backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_success
    assert_equal "$(mock_mqtt_count)" "10"
    assert_equal "$(mock_mqtt_payload 10)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "[--tag][srv,fedora,fedora:44][/srv/app]"
    assert_output --partial "[--no-lock][stats][--mode][raw-data][--json]"
}

@test "backup-agent: Verify non-blocking lock contention skips restic, unlock, and MQTT while notifying critical" {
    local _fd=""
    exec {_fd}>"${CASE_LOCK}"
    flock -x "${_fd}"

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_LOCK_NONBLOCK="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"

    flock -u "${_fd}" || true
    exec {_fd}>&- || true

    assert_failure
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "backup-agent: Verify SIGTERM during backup publishes Idle, warns without ERROR, unlocks, and exits 143" {
    local _notify_hook="${CASE_DIR}/notify-exec.sh"
    _install_notify_exec "${_notify_hook}"

    # Case 1: Real cgroup/process-group SIGTERM while restic backup is running (default SIGTERM kill of restic)
    local _tmp_artifact="${CASE_DIR}/sigterm-temp.dss"
    cat >>"${CASE_CFG}/.conf.backup.srv" <<EOF
printf 'temp\n' >"${_tmp_artifact}"
restic-fleet::config::register-temp-file "${_tmp_artifact}"
EOF

    local _ready_fifo="${CASE_DIR}/backup-ready.fifo"
    local _block_fifo="${CASE_DIR}/backup-block.fifo"
    mkfifo "${_ready_fifo}" "${_block_fifo}"

    local _hook_cmd
    _hook_cmd="cat <'${_block_fifo}' >/dev/null 3>&- & _w=\$!; "
    _hook_cmd+="trap 'kill \"\${_w}\" 2>/dev/null || true; exit 143' TERM; "
    _hook_cmd+="printf 'READY\n' >'${_ready_fifo}'; wait \"\${_w}\" || true"

    _run_backup_pgroup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="alerts/backups" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_ON_BACKUP_CMD="${_hook_cmd}" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra" \
        >"${CASE_DIR}/case1.out" 2>"${CASE_DIR}/case1.err" 3>&- &
    local _bg_pid=$!

    read -r _ <"${_ready_fifo}"
    kill -TERM -- "-${_bg_pid}" 2>/dev/null || kill -TERM "${_bg_pid}" 2>/dev/null || true

    local _rc=0
    wait "${_bg_pid}" || _rc=$?

    assert_equal "${_rc}" "143"
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_topic 1)" "homeassistant/device/restic-backup-myhost-srv-primary-infra/config"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "homeassistant/device/restic-backup-myhost-srv-primary-infra/state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    assert_equal "$(mock_mqtt_retain 3)" "1"

    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    refute_output --partial "RESTIC(forget|"
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_SEND:[-u][normal][-a][restic backup][-p][-r][101]"
    assert_output --partial "SYNOLOGSET1:[sys][warn]"
    refute_output --partial "SYNONOTIFY:"
    refute_output --partial "topic=alerts/backups|"
    assert_output --partial "NOTIFY_EXEC:[warn]["
    refute_output --partial "NOTIFY_EXEC:[err]["

    run cat "${CASE_DIR}/case1.err"
    assert_output --partial "Warning:"
    refute_output --partial "ERROR:"

    assert_path_absent "${_tmp_artifact}"
    run flock -n "${CASE_LOCK}" true
    assert_success

    # Case 2: Real cgroup SIGTERM when restic catches SIGTERM and exits 1 (mirrors real Go restic handler)
    mock_reset_logs
    local _trap_bin="${CASE_DIR}/trap-bin"
    local _ready2="${CASE_DIR}/trap-ready.fifo"
    local _block2="${CASE_DIR}/trap-block.fifo"
    mkfifo "${_ready2}" "${_block2}"

    write_exec "${_trap_bin}/restic" <<EOF
#!${BASH}
for _a in "\$@"; do
    if [[ "\${_a}" == "backup" ]]; then
        cat <"${_block2}" >/dev/null 3>&- &
        _w=\$!
        trap 'kill "\${_w}" 2>/dev/null || true; exit 1' TERM
        printf 'READY\n' >"${_ready2}"
        wait "\${_w}" || true
        exit 1
    fi
done
exec "${MOCK_BIN}/restic" "\$@"
EOF

    _run_backup_pgroup \
        PATH="${_trap_bin}:${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra" \
        >"${CASE_DIR}/case2.out" 2>"${CASE_DIR}/case2.err" 3>&- &
    _bg_pid=$!

    read -r _ <"${_ready2}"
    kill -TERM -- "-${_bg_pid}" 2>/dev/null || kill -TERM "${_bg_pid}" 2>/dev/null || true

    _rc=0
    wait "${_bg_pid}" || _rc=$?

    assert_equal "${_rc}" "143"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_EXEC:[warn]["
}

@test "backup-agent: Verify SIGINT and SIGHUP publish Failure while SIGTERM across all phases stays graceful" {
    local _notify_hook="${CASE_DIR}/notify-exec.sh"
    _install_notify_exec "${_notify_hook}"

    # Case 1: SIGINT (130) and SIGHUP (129) remain Failure + err + bounded unlock
    local _entry _sig _expected_rc
    for _entry in "INT:130" "HUP:129"; do
        _sig="${_entry%%:*}"
        _expected_rc="${_entry#*:}"
        mock_reset_logs

        local _ready_fifo="${CASE_DIR}/ready-${_sig}.fifo"
        local _block_fifo="${CASE_DIR}/block-${_sig}.fifo"
        mkfifo "${_ready_fifo}" "${_block_fifo}"
        local _hook_cmd
        _hook_cmd="cat <'${_block_fifo}' >/dev/null 3>&- & _w=\$!; "
        _hook_cmd+="trap 'kill \"\${_w}\" 2>/dev/null || true; exit ${_expected_rc}' ${_sig}; "
        _hook_cmd+="printf 'READY\n' >'${_ready_fifo}'; wait \"\${_w}\" || true"

        _run_backup_pgroup \
            REPO_MQTT_ENABLED="true" \
            REPO_NOTIFY_BACKENDS="notify-send synology mqtt exec" \
            REPO_NOTIFY_MQTT_TOPIC="alerts/backups" \
            REPO_NOTIFY_CMD="${_notify_hook}" \
            MOCK_RESTIC_ON_BACKUP_CMD="${_hook_cmd}" \
            --config-dir "${CASE_CFG}" --instance "srv-primary-infra" \
            >/dev/null 2>&1 3>&- &
        local _bg_pid=$!

        read -r _ <"${_ready_fifo}"
        kill "-${_sig}" -- "-${_bg_pid}" 2>/dev/null || kill "-${_sig}" "${_bg_pid}" 2>/dev/null || true

        local _rc=0
        wait "${_bg_pid}" || _rc=$?

        assert_equal "${_rc}" "${_expected_rc}"
        assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
        run cat "${MOCK_LOG}"
        assert_output --partial "TIMEOUT:[15][restic][unlock]"
        assert_output --partial "NOTIFY_SEND:[-u][critical]"
        assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
        assert_output --partial "topic=alerts/backups|"
        assert_output --partial "NOTIFY_EXEC:[err]["
    done

    # Case 2: SIGTERM (exit 143) during forget (armed) -> runs bounded unlock, publishes Idle, warns (not err)
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_FORGET=143 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget
    assert_failure 143
    refute_output --partial "ERROR:"
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_EXEC:[warn]["

    # Case 3: SIGTERM (exit 143) during disarmed post-verify -> NO spurious unlock, publishes Idle, warns (not err)
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_POST_VERIFY_CMD="exit 143" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 143
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_EXEC:[warn]["

    # Case 4: SIGTERM (exit 143) during pre-flight -> 0 MQTT messages, skips restic/unlock, warns (not err)
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_PREFLIGHT_CMD="exit 143" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 143
    assert_stderr --partial "Warning:"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_EXEC:[warn]["

    # Case 5: SIGTERM while blocked waiting on local flock -> 0 MQTT messages (never clobbers holder), no unlock, warns
    mock_reset_logs
    local _flock_bin="${CASE_DIR}/flock-bin"
    local _flock_ready="${CASE_DIR}/flock-ready.fifo"
    local _real_flock
    _real_flock="$(command -v flock)"
    mkfifo "${_flock_ready}"

    write_exec "${_flock_bin}/flock" <<EOF
#!${BASH}
if [[ "\${1:-}" == "-x" ]]; then
    printf 'WAITING\n' >"${_flock_ready}"
fi
exec "${_real_flock}" "\$@"
EOF

    local _holder_fd=""
    exec {_holder_fd}>"${CASE_LOCK}"
    flock -x "${_holder_fd}"

    _run_backup_pgroup \
        PATH="${_flock_bin}:${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra" \
        >/dev/null 2>&1 3>&- &
    local _waiter_pid=$!

    read -r _ <"${_flock_ready}"
    kill -TERM -- "-${_waiter_pid}" 2>/dev/null || kill -TERM "${_waiter_pid}" 2>/dev/null || true

    local _rc=0
    wait "${_waiter_pid}" || _rc=$?

    flock -u "${_holder_fd}" || true
    exec {_holder_fd}>&- || true

    assert_equal "${_rc}" "143"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_EXEC:[warn]["

    # Case 6: SIGTERM with REPO_UNLOCK_ON_EXIT=false skips unlock while still reporting Idle + warn + exit 143
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_UNLOCK_ON_EXIT="false" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_BACKUP=143 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 143
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial "NOTIFY_EXEC:[warn]["
}

@test "backup-agent: Verify --with-stats runs internal stats and ignores RESTIC_STATS_BIN" {
    local _staged="${CASE_DIR}/staged-sibling"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    local _hijack="${CASE_DIR}/hijack-restic-stats"
    write_exec "${_hijack}" <<EOF
#!${BASH}
printf 'HIJACKED_STATS\n' >>"${MOCK_LOG}"
exit 99
EOF

    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<EOF
RESTIC_STATS_BIN="${_hijack}"
EOF

    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        RESTIC_STATS_BIN="${_hijack}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][stats][--mode][raw-data][--json]"
    refute_output --partial "RESTIC_STATS:"
    refute_output --partial "HIJACKED_STATS"

    # Internal stats failure fails closed even when RESTIC_STATS_BIN points to an executable
    mock_reset_logs
    local _fail_bin="${CASE_DIR}/raw-stats-fail-1"
    _install_raw_stats_fail_bin "${_fail_bin}" 1
    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        PATH="${_fail_bin}:${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        RESTIC_STATS_BIN="${MOCK_BIN}/restic-stats" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_failure 1
    assert_equal "$(mock_mqtt_payload 9)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC_STATS:"
    refute_output --partial "RESTIC(unlock|"
}

@test "backup-agent: Verify BACKUP_PRUNE_MODE from .conf.backup.* is honored" {
    # A stray .env.restic-fleet in --config-dir is ignored while .conf.backup.* controls retention mode
    cat >"${CASE_CFG}/.env.restic-fleet" <<'EOF'
BACKUP_PRUNE_MODE="invalid-from-ignored-host-file"
EOF

    # 1. Omitted BACKUP_PRUNE_MODE defaults to none (even with stray .env.restic-fleet present)
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(forget|"
    local _forget_line

    # 2. BACKUP_PRUNE_MODE=forget-prune in .conf.backup.* runs forget --prune
    mock_reset_logs
    cat >>"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="forget-prune"
EOF
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    _forget_line="$(grep '^RESTIC(forget|' "${MOCK_LOG}" || true)"
    run printf '%s\n' "${_forget_line}"
    assert_output --partial "[forget][--prune][--keep-last][10]"

    # 3. BACKUP_PRUNE_MODE=none in .conf.backup.* skips forget
    mock_reset_logs
    cat >>"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="none"
EOF
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(forget|"

    # 4. BACKUP_PRUNE_MODE=forget in .conf.backup.* runs forget without --prune
    mock_reset_logs
    cat >>"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="forget"
EOF
    run --separate-stderr _run_backup \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --conf-file "${CASE_CFG}/.conf.backup.srv"
    assert_success
    _forget_line="$(grep '^RESTIC(forget|' "${MOCK_LOG}" || true)"
    run printf '%s\n' "${_forget_line}"
    assert_output --partial "[forget][--keep-last][10]"
    refute_output --partial "[--prune]"
}

@test "backup-agent: Regression: restic-fleet backup passes a target path with spaces as one restic argument" {
    # 1. Hand-written array configuration with spaces across backup, compare, prune, and snapshot stats
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE="forget"
BACKUP_ARGS_BACKUP=(
    --host myhost
    --tag "srv,my set"
    --iexclude-file "/Users/alice/My Config/lst.exclude.home"
    "/Users/alice/My Documents"
    "/Users/alice/Library/Application Support"
)
BACKUP_ARGS_COMPARE=(--host myhost --tag "srv,my set")
BACKUP_ARGS_FORGET=(--prune --keep-last 5 --keep-tag "pinned copy" --host myhost --tag "srv,my set")
BACKUP_ARGS_STATS=(--host myhost --tag "srv,my set")
EOF

    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    refute_stderr

    run cat "${MOCK_LOG}"
    local _exp_bkp="[backup][--json][--host][myhost][--tag][srv,my set]"
    _exp_bkp+="[--iexclude-file][/Users/alice/My Config/lst.exclude.home]"
    _exp_bkp+="[/Users/alice/My Documents][/Users/alice/Library/Application Support]"
    assert_output --partial "${_exp_bkp}"
    assert_output --partial "[--no-lock][snapshots][--json][--host][myhost][--tag][srv,my set]"
    assert_output --partial "[forget][--keep-last][5][--keep-tag][pinned copy][--host][myhost][--tag][srv,my set]"
    assert_output --partial "[--no-lock][stats][latest][--json][--host][myhost][--tag][srv,my set]"

    # 2. End-to-end via built-in build_standard_args + BACKUP_ARGS_BACKUP+=(...)
    mock_reset_logs
    local _os_rel="${CASE_DIR}/os-release-spaces"
    printf 'ID=fedora\nVERSION_ID=44\n' >"${_os_rel}"

    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
restic-fleet::backup::build-standard-args \
    --conf-name srv \
    --exclude-file "/Users/alice/My Config/lst.exclude.home" \
    -- \
    "/Users/alice/My Documents"
BACKUP_ARGS_BACKUP+=(--one-file-system)
EOF

    run --separate-stderr _run_backup \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    refute_stderr

    run cat "${MOCK_LOG}"
    assert_output --partial \
        "[--iexclude-file][/Users/alice/My Config/lst.exclude.home][/Users/alice/My Documents][--one-file-system]"
}

@test "backup-agent: Verify scalar string BACKUP_ARGS_* fails fast before locking, MQTT, or restic" {
    # Non-empty scalar string for each BACKUP_ARGS_* variable is rejected with clear array hint
    local _var
    for _var in BACKUP_ARGS_BACKUP BACKUP_ARGS_COMPARE BACKUP_ARGS_FORGET BACKUP_ARGS_STATS; do
        mock_reset_logs
        cat >"${CASE_CFG}/.conf.backup.srv" <<EOF
BACKUP_ARGS_BACKUP=(--host myhost --tag srv "/Users/alice/My Documents")
BACKUP_ARGS_COMPARE=(--host myhost --tag srv)
BACKUP_ARGS_FORGET=(--keep-last 5 --host myhost --tag srv)
BACKUP_ARGS_STATS=(--host myhost --tag srv)
unset -v ${_var}
${_var}="--host myhost /Users/alice/My Documents"
EOF

        run --separate-stderr _run_backup \
            REPO_MQTT_ENABLED="true" \
            --config-dir "${CASE_CFG}" \
            --instance "srv-primary-infra"
        assert_failure
        assert_stderr --partial "ERROR:"
        assert_stderr --partial "${_var}"
        assert_stderr --partial "${_var}=("
        assert_equal "$(mock_mqtt_count)" "0"
        run cat "${MOCK_LOG}"
        refute_output --partial "RESTIC("
    done

    # Associative array is also rejected cleanly before locking, MQTT, or restic
    if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2))); then
        mock_reset_logs
        cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
declare -gA BACKUP_ARGS_BACKUP=([path]="/Users/alice/My Documents")
EOF
        run --separate-stderr _run_backup \
            REPO_MQTT_ENABLED="true" \
            --config-dir "${CASE_CFG}" \
            --instance "srv-primary-infra"
        assert_failure
        assert_stderr --partial "ERROR:"
        assert_stderr --partial "BACKUP_ARGS_BACKUP=("
        assert_equal "$(mock_mqtt_count)" "0"
        run cat "${MOCK_LOG}"
        refute_output --partial "RESTIC("
    fi

    # Empty scalar strings on optional BACKUP_ARGS_{COMPARE,FORGET,STATS} unset cleanly and apply defaults
    mock_reset_logs
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv "/Users/alice/My Documents")
BACKUP_ARGS_COMPARE=""
BACKUP_ARGS_FORGET=""
BACKUP_ARGS_STATS=""
EOF

    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    refute_stderr
    run cat "${MOCK_LOG}"
    assert_output --partial "[backup][--json][--host][myhost][--tag][srv][/Users/alice/My Documents]"
    assert_output --partial "[--no-lock][snapshots][--json][--host][myhost][--tag][srv]"
    assert_output --partial "[--no-lock][stats][latest][--json][--host][myhost][--tag][srv]"
}

@test "backup-agent: Regression: restic-fleet backup exit 3 still runs forget and publishes stats" {
    local _staged="${CASE_DIR}/staged-partial"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    local _tmp_artifact="${CASE_DIR}/partial-temp.dss"
    local _verify_marker="${CASE_DIR}/partial-verified.ok"
    cat >>"${CASE_CFG}/.conf.backup.srv" <<EOF
BACKUP_PRUNE_MODE="forget"
printf 'temp\n' >"${_tmp_artifact}"
restic-fleet::config::register-temp-file "${_tmp_artifact}"
EOF

    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        REPO_MQTT_ENABLED="true" \
        REPO_POST_VERIFY_CMD="printf 'verified\n' >'${_verify_marker}'" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_failure 3

    assert_path_absent "${_tmp_artifact}"
    assert_equal "$(cat "${_verify_marker}")" "verified"
    run flock -n "${CASE_LOCK}" true
    assert_success

    assert_equal "$(mock_mqtt_count)" "10"
    local _base_topic="homeassistant/device/restic-backup-myhost-srv-primary-infra"
    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    assert_equal "$(mock_mqtt_topic 1)" "${_base_topic}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_base_topic}/state"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_base_topic}/stats"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_topic 9)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 9)" '{"state":"Idle"}'
    assert_equal "$(mock_mqtt_topic 10)" "${_base_topic}/state"
    assert_equal "$(mock_mqtt_retain 10)" "1"
    assert_equal "$(mock_mqtt_payload 10)" '{"state":"Partial"}'

    local _stats_json
    _stats_json="$(mock_mqtt_payload 3)"
    assert_equal "$(jq -r '.files_new' <<<"${_stats_json}")" "3"
    assert_equal "$(jq -r '.total_file_count' <<<"${_stats_json}")" "1234"
    assert_equal "$(jq -r '.total_size' <<<"${_stats_json}")" "5368709120"

    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(backup|"
    assert_output --partial "RESTIC(snapshots|"
    assert_output --partial "RESTIC(diff|"
    assert_output --partial "RESTIC(forget|"
    assert_output --partial "RESTIC(stats|"
    assert_output --partial "[--no-lock][stats][--mode][raw-data][--json]"

    # Also verify REPO_MQTT_ENABLED=false runs forget and stats cleanly and exits 3
    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 3
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(forget|"
    assert_output --partial "RESTIC(stats|"
}

@test "backup-agent: Verify exit 3 publishes Partial once and warns once" {
    local _notify_hook="${CASE_DIR}/notify-partial.sh"
    _install_notify_exec "${_notify_hook}"

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="alerts/backups" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 3

    assert_stderr --partial "Warning:"
    refute_stderr --partial "ERROR:"
    refute_output --partial "ERROR:"
    local _warn_lines
    _warn_lines="$(printf '%s\n' "${stderr}" | grep -c '^Warning:' || true)"
    assert_equal "${_warn_lines}" "1"

    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Partial"}'

    local _partial_pubs _warn_notifies
    _partial_pubs="$(grep -c '^NOTIFY_EXEC:\[info\]' "${MOCK_LOG}" || true)"
    assert_equal "${_partial_pubs}" "1"
    _warn_notifies="$(grep -c '^NOTIFY_EXEC:\[warn\]' "${MOCK_LOG}" || true)"
    assert_equal "${_warn_notifies}" "1"

    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_SEND:[-u][normal][-a][restic backup][-p][-r][101]"
    refute_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "SYNOLOGSET1:[sys][warn]"
    refute_output --partial "SYNONOTIFY:"
    refute_output --partial "topic=alerts/backups|"
    refute_output --partial "NOTIFY_EXEC:[err]["
}

@test "backup-agent: Verify exit 3 never runs restic unlock" {
    # Case 1: Normal partial backup completion never runs restic unlock
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_UNLOCK_ON_EXIT="true" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 3
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Partial"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"

    # Case 2: Partial backup followed by failure in a disarmed step stays disarmed and reports Failure
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_UNLOCK_ON_EXIT="true" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        MOCK_RESTIC_EXIT_STATS=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 3
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "backup-agent: Verify forget exit 3 still reports Failure" {
    local _notify_hook="${CASE_DIR}/notify-forget3.sh"
    _install_notify_exec "${_notify_hook}"

    # Case 1: Clean backup (exit 0) + forget exit 3 -> Failure, err notification, bounded unlock, exit 3
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_FORGET=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget
    assert_failure 3
    assert_stderr --partial "ERROR: Restic forget failed (exit 3)."
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'

    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    refute_output --partial "RESTIC(stats|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_EXEC:[err]["
    refute_output --partial "NOTIFY_EXEC:[warn]["

    # Case 2: Partial backup (exit 3) + forget exit 3 -> still Failure, err notification, bounded unlock, exit 3
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        MOCK_RESTIC_EXIT_FORGET=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget
    assert_failure 3
    assert_stderr --partial "ERROR: Restic forget failed (exit 3)."
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'

    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    refute_output --partial "RESTIC(stats|"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_output --partial "NOTIFY_EXEC:[err]["
    refute_output --partial "NOTIFY_EXEC:[warn]["
}

@test "backup-agent: Regression: restic-fleet backup parses the summary from large progress output" {
    local _os_rel="${CASE_DIR}/os-release-large"
    printf 'ID=fedora\nVERSION_ID=44\n' >"${_os_rel}"

    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
restic-fleet::backup::build-standard-args --conf-name srv /srv/app
EOF

    local _large_out="${CASE_DIR}/large-backup.jsonl"
    awk 'BEGIN {
        for (i = 1; i <= 10000; i++) {
            printf "{\"message_type\":\"status\",\"percent_done\":%.4f,\"total_files\":10000,\"files_done\":%d}\n", \
                i / 10000, i
        }
        printf "{\"message_type\":\"summary\",\"files_new\":42,\"files_changed\":7,\"files_unmodified\":9951,"
        printf "\"dirs_new\":5,\"dirs_changed\":3,\"dirs_unmodified\":120,\"data_blobs\":50,\"tree_blobs\":12,"
        printf "\"data_added\":4194304,\"data_added_packed\":2097152,\"total_files_processed\":10000,"
        printf "\"total_bytes_processed\":52428800,\"total_duration\":9.5,"
        printf "\"backup_start\":\"2026-12-13T02:00:00Z\",\"backup_end\":\"2026-12-13T02:00:10Z\","
        printf "\"snapshot_id\":\"cccccccc33333333cccccccc33333333cccccccc33333333cccccccc33333333\"}\n"
    }' >"${_large_out}"

    run --separate-stderr _run_backup \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_large_out}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    refute_stderr

    local _backup_call
    _backup_call="$(grep '^RESTIC(backup|' "${MOCK_LOG}" || true)"
    run printf '%s\n' "${_backup_call}"
    assert_output --partial "[backup][--json][--exclude-caches][--cleanup-cache][--host][myhost]"
    refute_output --partial "[--verbose]"

    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'

    local _stats_json
    _stats_json="$(mock_mqtt_payload 3)"
    assert_equal "$(jq -r '.files_new' <<<"${_stats_json}")" "42"
    assert_equal "$(jq -r '.files_changed' <<<"${_stats_json}")" "7"
    assert_equal "$(jq -r '.files_unmodified' <<<"${_stats_json}")" "9951"
    assert_equal "$(jq -r '.total_files_processed' <<<"${_stats_json}")" "10000"
    assert_equal "$(jq -r '.backup_start' <<<"${_stats_json}")" "2026-12-13T02:00:00Z"
    assert_equal "$(jq -r '.backup_end' <<<"${_stats_json}")" "2026-12-13T02:00:10Z"
    assert_equal "$(jq -r '.total_file_count' <<<"${_stats_json}")" "1234"
}

@test "backup-agent: Verify malformed lines are ignored" {
    local _mixed_out="${CASE_DIR}/mixed-backup.jsonl"
    cat >"${_mixed_out}" <<'EOF'

   
Wrapper: preparing snapshot environment
{"message_type":"status","broken":
123
"plain-string"
null
true
[1,2,3]
{"message_type":"status","percent_done":0.25,"total_files":103,"files_done":25}
{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":0,"dirs_new":0,"dirs_changed":0,"dirs_unmodified":0,"total_files_processed":1}
Warning: non-JSON diagnostic line on stdout
{"message_type":"summary","files_new":19,"files_changed":4,"files_unmodified":80,"dirs_new":2,"dirs_changed":1,"dirs_unmodified":15,"total_files_processed":103,"backup_start":"2026-12-13T03:00:00Z","backup_end":"2026-12-13T03:00:09Z"}
Wrapper: finished backup command
EOF

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_mixed_out}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    refute_stderr

    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'

    local _stats_json
    _stats_json="$(mock_mqtt_payload 3)"
    assert_equal "$(jq -r '.files_new' <<<"${_stats_json}")" "19"
    assert_equal "$(jq -r '.files_changed' <<<"${_stats_json}")" "4"
    assert_equal "$(jq -r '.total_files_processed' <<<"${_stats_json}")" "103"
    assert_equal "$(jq -r '.backup_start' <<<"${_stats_json}")" "2026-12-13T03:00:00Z"

    # Malformed and status lines without any summary object still fail closed without spurious unlock
    mock_reset_logs
    local _no_summary="${CASE_DIR}/no-summary.jsonl"
    cat >"${_no_summary}" <<'EOF'
not-json
{"truncated":
{"message_type":"status","percent_done":1.0}
EOF

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_no_summary}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 1
    assert_stderr --partial "Restic backup did not emit a JSON summary object."
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
}

@test "backup-agent: Verify restic exit code survives the filter" {
    # Case 1: Partial backup (exit 3) with mixed non-JSON and summary output preserves exit 3 and Partial
    local _partial_out="${CASE_DIR}/partial-stream.jsonl"
    cat >"${_partial_out}" <<'EOF'
wrapper: unreadable file encountered
{"message_type":"status","percent_done":0.8}
{"message_type":"summary","files_new":5,"files_changed":0,"files_unmodified":10,"dirs_new":1,"dirs_changed":0,"dirs_unmodified":3,"total_files_processed":15}
EOF

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_partial_out}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget
    assert_failure 3
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Partial"}'
    assert_equal "$(jq -r '.files_new' <<<"$(mock_mqtt_payload 3)")" "5"
    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(forget|"
    refute_output --partial "RESTIC(unlock|"

    # Case 2: Lock contention (exit 11) with non-JSON stdout preserves exit 11 and skips unlock
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_BACKUP=11 \
        MOCK_RESTIC_STDOUT_BACKUP=$'repo already locked\n{"broken":' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "RESTIC(forget|"

    # Case 3: Non-zero failure (exit 17) survives the filter even when a summary line was emitted
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_BACKUP=17 \
        MOCK_RESTIC_STDOUT_BACKUP='{"message_type":"summary","files_new":1,"total_files_processed":1}' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 17
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC(unlock|"
    refute_output --partial "RESTIC(forget|"

    # Case 4: Graceful SIGTERM stop (exit 143) with truncated JSON stdout preserves exit 143 and Idle
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_RESTIC_EXIT_BACKUP=143 \
        MOCK_RESTIC_STDOUT_BACKUP='{"message_type":"status","percent_done":0.4' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 143
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_count)" "3"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
}

@test "backup-agent: Verify restic-fleet backup ignores caller BACKUP_PRETTY_NAME and formats canonical job_label" {
    local _notify_hook="${CASE_DIR}/notify-label.sh"
    _install_notify_exec "${_notify_hook}"

    # 1. With REPO_MQTT_ENABLED=false, caller BACKUP_PRETTY_NAME is ignored across start and completion notifications
    run --separate-stderr _run_backup \
        BACKUP_PRETTY_NAME="Hijacked Pretty Name" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_EXEC:[info][Restic Backup: srv/primary-infra@myhost][Backup started.]"
    assert_output --partial \
        "NOTIFY_EXEC:[info][Restic Backup: srv/primary-infra@myhost][Backup completed successfully.]"
    refute_output --partial "Hijacked Pretty Name"

    # 2. Exit 11 without MQTT still formats canonical job_label and fail-policy lock contention alert
    mock_reset_logs
    run --separate-stderr _run_backup \
        BACKUP_PRETTY_NAME="Hijacked Pretty Name" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_BACKUP=11 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    local _exp_bkp_11="NOTIFY_EXEC:[err][Restic Backup: srv/primary-infra@myhost]"
    _exp_bkp_11+="[Backup failed: repository lock held by another host (exit 11).]"
    run cat "${MOCK_LOG}"
    assert_output --partial "${_exp_bkp_11}"
    refute_output --partial "Hijacked Pretty Name"
}

@test "backup-agent: Regression: follow-up and MQTT exit 11 report specific reasons and honor REPO_HOST_NAME" {
    local _notify_hook="${CASE_DIR}/notify-bkp-followup11.sh"
    _install_notify_exec "${_notify_hook}"

    local _staged="${CASE_DIR}/staged-bkp-followup11"
    setup_prefix_layout "${_staged}" "${FLEET_BIN}"

    # 1. REPO_POST_VERIFY_CMD exiting 11 reports Post-upload verification failed, not repo lock contention
    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_POST_VERIFY_CMD="exit 11" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Backup: srv/primary-infra@myhost][Post-upload verification failed (exit 11).]"
    refute_output --partial "repository lock held by another host"

    # 2. --with-stats exiting 11 reports Repository stats refresh failed, not repo lock contention
    mock_reset_logs
    local _fail_bin="${CASE_DIR}/raw-stats-fail-11"
    _install_raw_stats_fail_bin "${_fail_bin}" 11
    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        PATH="${_fail_bin}:${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_failure 11
    assert_equal "$(mock_mqtt_payload 9)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Backup: srv/primary-infra@myhost][Repository stats refresh failed (exit 11).]"
    refute_output --partial "repository lock held by another host"

    # 3. MQTT publish exiting 11 (MOSQ_ERR_AUTH) reports MQTT publish failed, not repo lock contention
    mock_reset_logs
    run --separate-stderr _run_backup_bin "${_staged}/bin/restic-fleet" \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC="/stats" \
        MOCK_MOSQUITTO_PUB_FAIL_EXIT=11 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Backup: srv/primary-infra@myhost][MQTT publish failed (exit 11).]"
    refute_output --partial "repository lock held by another host"

    # 4. REPO_HOST_NAME in REPO_MQTT_ENV_FILE aligns job_label, fallback compare_args, and discovery device.name
    mock_reset_logs
    local _mqtt_env="${CASE_CFG}/.env.mqtt"
    cat >"${_mqtt_env}" <<'EOF'
MQTT_HOST="mqtt.example.com"
REPO_HOST_NAME="mqtt-box"
EOF
    chmod 0600 "${_mqtt_env}"
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(/srv/app)
EOF
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_MQTT_ENV_FILE="${_mqtt_env}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_equal "$(jq -r '.device.name' <<<"$(mock_mqtt_payload 1)")" "Restic Backup: srv/primary-infra@mqtt-box"
    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][snapshots][--json][--host][mqtt-box][--tag][srv]"
    assert_output --partial "NOTIFY_EXEC:[info][Restic Backup: srv/primary-infra@mqtt-box][Backup started.]"
    assert_output --partial \
        "NOTIFY_EXEC:[info][Restic Backup: srv/primary-infra@mqtt-box][Backup completed successfully.]"
}

@test "backup-agent: Regression: restic-fleet backup fails fast when readlink -f is unavailable" {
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
        "${BASH}" "${FLEET_BIN}" backup --help
    assert_failure
    assert_stderr --partial "readlink -f"
}

@test "backup-agent: Regression: --with-stats does not inherit unexported vars from .conf.backup.*" {
    local _preflight_log="${CASE_DIR}/conf-preflight.log"
    cat >>"${CASE_CFG}/.conf.backup.srv" <<EOF
REPO_PREFLIGHT_CMD="printf 'PREFLIGHT\n' >> '${_preflight_log}'"
REPO_MQTT_ENABLED="true"
EOF

    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --with-stats
    assert_success

    # Backup ran preflight once and published 3 backup MQTT msgs (config, Running, stats) + Idle (4);
    # internal stats MUST NOT inherit unexported REPO_PREFLIGHT_CMD or REPO_MQTT_ENABLED from .conf.backup.srv.
    assert_equal "$(wc -l <"${_preflight_log}" | tr -d ' \t\n')" "1"
    assert_equal "$(mock_mqtt_count)" "4"
    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][stats][--mode][raw-data][--json]"
}

@test "backup-agent: Verify backup --dry-run and -n use --no-lock and skip diff, unlock, hooks, MQTT, notify, and stats" {
    run --separate-stderr _run_backup --help
    assert_success
    assert_output --partial "  -n, --dry-run"

    # Case 1: --dry-run with forget-prune, MQTT, notify, post-verify, and --with-stats
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_POST_VERIFY_CMD="exit 19" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget-prune \
        --with-stats \
        --dry-run
    assert_success
    assert_output --partial "Dry-run mode enabled"
    assert_output --partial "existing snapshots only"
    assert_output --partial "Skipping --with-stats in dry-run mode"
    assert_equal "$(mock_mqtt_count)" "0"

    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][backup][--dry-run]"
    assert_output --partial "[--no-lock][forget][--prune][--dry-run]"
    refute_output --partial "[--retry-lock]"
    refute_output --partial "[backup][--json]"
    refute_output --partial "RESTIC(snapshots|"
    refute_output --partial "RESTIC(diff|"
    refute_output --partial "RESTIC(stats|"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    refute_output --partial "MOSQUITTO_PUB("
    refute_output --partial "NOTIFY_SEND:"

    # Case 2: -n shorthand with forget strips --prune
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget \
        -n
    assert_success
    assert_output --partial "Skipping prune (BACKUP_PRUNE_MODE=forget)."
    local _forget_line
    _forget_line="$(grep '^RESTIC(forget|' "${MOCK_LOG}" || true)"
    run printf '%s\n' "${_forget_line}"
    assert_output --partial "[--no-lock][forget][--dry-run]"
    refute_output --partial "[--prune]"

    # Case 3: -n with --prune-mode none skips forget completely
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode none \
        -n
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][backup][--dry-run]"
    refute_output --partial "RESTIC(forget|"

    # Case 4: --dry-run failure propagates exit code without unlock, MQTT, or notifications
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_BACKUP=1 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --dry-run
    assert_failure 1
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "TIMEOUT:"
    refute_output --partial "NOTIFY_SEND:"

    # Case 5: --dry-run exit 3 continues to forget --dry-run and returns 3 without MQTT/notify/unlock
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget \
        --dry-run
    assert_failure 3
    assert_stderr --partial "exit 3"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    assert_output --partial "[--no-lock][forget][--dry-run]"
    refute_output --partial "RESTIC(unlock|"
    refute_output --partial "NOTIFY_SEND:"

    # Case 6: --dry-run runs phase::prereq while skipping gate::host, MQTT, and notifications
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        MOCK_NM_ONLINE_EXIT=4 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --dry-run \
        -v
    assert_success
    assert_stderr --partial "[phase::prereq] nm-online: ok"
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    refute_output --partial "NM_ONLINE:"
    refute_output --partial "NOTIFY_SEND:"
}

@test "backup-agent: Verify restic-fleet backup displays formatted progress when RESTIC_PROGRESS_FPS is positive" {
    local _progress_out="${CASE_DIR}/progress-backup.jsonl"
    cat >"${_progress_out}" <<'EOF'
not-json
{"message_type":"status","percent_done":0,"total_files":500,"total_bytes":3892}
{"message_type":"status","percent_done":0.5226,"total_files":500,"files_done":258,"total_bytes":3892,"bytes_done":2034,"seconds_elapsed":65,"seconds_remaining":55,"current_files":["/srv/secret/file"]}
{"message_type":"status","percent_done":1,"total_files":500,"files_done":500,"total_bytes":1073741824,"bytes_done":1073741824,"seconds_elapsed":3665}
{"message_type":"summary","files_new":12,"files_changed":3,"files_unmodified":485,"dirs_new":1,"dirs_changed":0,"dirs_unmodified":5,"total_files_processed":500,"backup_start":"2026-12-23T22:00:00Z","backup_end":"2026-12-23T23:01:05Z"}
EOF

    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_progress_out}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    refute_output --partial "Progress:"
    refute_output --partial '"message_type"'
    assert_stderr --partial "Progress: 0% | 0/500 files | 0 B / 3.8 KiB"
    assert_stderr --partial "Progress: 52.26% | 258/500 files | 1.99 KiB / 3.8 KiB | elapsed 1m05s | ETA 55s"
    assert_stderr --partial "Progress: 100% | 500/500 files | 1 GiB / 1 GiB | elapsed 1h01m05s"
    refute_stderr --partial "/srv/secret/file"

    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'
    assert_equal "$(jq -r '.files_new' <<<"$(mock_mqtt_payload 3)")" "12"
}

@test "backup-agent: Verify restic-fleet backup suppresses progress when zero, invalid, or quiet" {
    local _progress_out="${CASE_DIR}/progress-suppressed.jsonl"
    cat >"${_progress_out}" <<'EOF'
{"message_type":"status","percent_done":0.5,"total_files":10,"files_done":5,"total_bytes":2048,"bytes_done":1024}
{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":9,"dirs_new":0,"dirs_changed":0,"dirs_unmodified":1,"total_files_processed":10}
EOF

    local _fps
    for _fps in "0" "0.0" "-1" "invalid"; do
        mock_reset_logs
        run --separate-stderr _run_backup \
            RESTIC_PROGRESS_FPS="${_fps}" \
            MOCK_RESTIC_STDOUT_BACKUP_FILE="${_progress_out}" \
            --config-dir "${CASE_CFG}" \
            --instance "srv-primary-infra"
        assert_success
        refute_stderr
    done

    mock_reset_logs
    run --separate-stderr _run_backup \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_progress_out}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        -q
    assert_success
    refute_stderr

    # Exit codes survive the progress pipeline (partial exit 3, lock contention exit 11, failure exit 17, SIGTERM 143)
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_progress_out}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 3
    assert_stderr --partial "Progress: 50% | 5/10 files | 1 KiB / 2 KiB"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Partial"}'

    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_EXIT_BACKUP=11 \
        MOCK_RESTIC_STDOUT_BACKUP='repo already locked' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 11
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC(unlock|"

    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_EXIT_BACKUP=17 \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_progress_out}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 17
    assert_stderr --partial "Progress: 50% | 5/10 files | 1 KiB / 2 KiB"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(unlock|"

    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_EXIT_BACKUP=143 \
        MOCK_RESTIC_STDOUT_BACKUP='{"message_type":"status","percent_done":0.4,"total_files":10,"files_done":4}' \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_failure 143
    assert_stderr --partial "Progress: 40% | 4/10 files"
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "RESTIC(unlock|"
}

@test "backup-agent: Verify verbose_status and error lines are dropped and stats merge preserves exact JSON contract" {
    local _stream="${CASE_DIR}/verbose-status.jsonl"
    cat >"${_stream}" <<'EOF'
{"message_type":"verbose_status","action":"new","item":"/srv/secret/file","duration":0.01,"data_size":100,"metadata_size":0,"total_files":1}
{"message_type":"error","error":{"message":"ignored error record"},"during":"archival","item":"/srv/unreadable"}
{"message_type":"status","percent_done":0.5,"total_files":2,"files_done":1}
{"message_type":"summary","files_new":2,"files_changed":0,"files_unmodified":0,"dirs_new":1,"dirs_changed":0,"dirs_unmodified":0,"total_files_processed":2,"data_added":512,"snapshot_id":"deadbeef"}
EOF

    local _stats_override='{"total_size":2048,"total_file_count":9,"files_new":7}'
    local _exp_merged='{"backup_end":"2026-12-25T10:00:00Z","backup_start":"2026-12-25T10:00:00Z",'
    _exp_merged+='"data_added":512,"dirs_changed":0,"dirs_new":1,"dirs_unmodified":0,"files_changed":0,'
    _exp_merged+='"files_new":7,"files_unmodified":0,"message_type":"summary","snapshot_id":"deadbeef",'
    _exp_merged+='"total_file_count":9,"total_files_processed":2,"total_size":2048}'

    # 1. Without RESTIC_PROGRESS_FPS: drops verbose_status/error/status, fills null/missing timestamps, stats overrides summary
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        MOCK_DATE_UTC="2026-12-25T10:00:00Z" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_STDOUT_STATS="${_stats_override}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    refute_stderr
    refute_output --partial "verbose_status"
    refute_output --partial "/srv/secret/file"
    refute_output --partial "ignored error record"
    assert_equal "$(jq -cS . <<<"$(mock_mqtt_payload 3)")" "${_exp_merged}"

    # 2. With RESTIC_PROGRESS_FPS: drops verbose_status/error, formats status only, emits identical merged payload
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_DATE_UTC="2026-12-25T10:00:00Z" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_STDOUT_STATS="${_stats_override}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra"
    assert_success
    assert_stderr --partial "Progress: 50% | 1/2 files"
    refute_stderr --partial "verbose_status"
    refute_stderr --partial "/srv/secret/file"
    refute_stderr --partial "ignored error record"
    refute_output --partial "verbose_status"
    assert_equal "$(jq -cS . <<<"$(mock_mqtt_payload 3)")" "${_exp_merged}"
}

@test "backup-agent: Verify --restic-verbose forwards to backup --json only, streams verbose_status to stderr, and keeps MQTT unchanged" {
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv,linux /srv/app)
BACKUP_ARGS_COMPARE=(--host myhost --tag srv,linux)
BACKUP_ARGS_FORGET=(--keep-last 10 --group-by host,tags --host myhost --tag srv,linux)
BACKUP_ARGS_STATS=(--host myhost --tag srv,linux)
EOF

    local _stream="${CASE_DIR}/restic-verbose-backup.jsonl"
    cat >"${_stream}" <<'EOF'
{"message_type":"verbose_status","action":"scan_finished","item":"","duration":0.005,"data_size":3,"data_size_in_repo":0,"metadata_size":0,"metadata_size_in_repo":0,"total_files":1}
{"message_type":"status","percent_done":0.5,"total_files":2,"files_done":1,"total_bytes":4096,"bytes_done":2048}
{"message_type":"verbose_status","action":"new","item":"/srv/app/file.txt","duration":0.004,"data_size":3,"data_size_in_repo":85,"metadata_size":0,"metadata_size_in_repo":0,"total_files":0}
{"message_type":"verbose_status"}
{"message_type":"error","error":{"message":"ignored error record"},"item":"/srv/app/skip"}
{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":1,"dirs_new":0,"dirs_changed":0,"dirs_unmodified":1,"total_files_processed":2,"backup_start":"2026-12-26T00:00:00Z","backup_end":"2026-12-26T00:00:05Z"}
EOF
    local _stats_override='{"total_size":2048,"total_file_count":2}'
    local _exp_merged
    _exp_merged="$(jq -cS . <<<'{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":1,"dirs_new":0,"dirs_changed":0,"dirs_unmodified":1,"total_files_processed":2,"backup_start":"2026-12-26T00:00:00Z","backup_end":"2026-12-26T00:00:05Z","total_size":2048,"total_file_count":2}')"

    # 1. Without RESTIC_PROGRESS_FPS (0): streams verbose_status only, omits Progress:, forwards --verbose=1 only to backup
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_STDOUT_STATS="${_stats_override}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget \
        --restic-verbose 1
    assert_success
    assert_stderr --partial "verbose: scan_finished (1 files, 3 B)"
    assert_stderr --partial "verbose: new /srv/app/file.txt"
    assert_stderr --partial "verbose: event"
    refute_stderr --partial "Progress:"
    refute_stderr --partial "ignored error record"
    refute_output --partial "verbose_status"
    refute_output --partial "verbose:"
    assert_equal "$(jq -cS . <<<"$(mock_mqtt_payload 3)")" "${_exp_merged}"
    run grep '^RESTIC(' "${MOCK_LOG}"
    assert_output --partial 'RESTIC(backup|'
    assert_output --partial '[--verbose=1]'
    refute_line --regexp '^RESTIC\((snapshots|diff|forget|stats)\|.*\[--verbose='

    # 2. Repeated flags (last wins) + positive RESTIC_PROGRESS_FPS: emits both Progress: and verbose: lines
    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_STDOUT_STATS="${_stats_override}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --restic-verbose 1 \
        --restic-verbose=2
    assert_success
    assert_stderr --partial "Progress: 50% | 1/2 files"
    assert_stderr --partial "verbose: scan_finished (1 files, 3 B)"
    assert_stderr --partial "verbose: new /srv/app/file.txt"
    refute_output --partial "verbose_status"
    assert_equal "$(jq -cS . <<<"$(mock_mqtt_payload 3)")" "${_exp_merged}"
    run grep '^RESTIC(backup|' "${MOCK_LOG}"
    assert_output --partial '[--verbose=2]'

    # 3. Quiet mode suppresses stderr streaming while still forwarding --verbose=2 to backup --json
    mock_reset_logs
    run --separate-stderr _run_backup \
        RESTIC_PROGRESS_FPS="0.016666" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_STDOUT_STATS="${_stats_override}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --restic-verbose=2 \
        -q
    assert_success
    refute_stderr
    run grep '^RESTIC(backup|' "${MOCK_LOG}"
    assert_output --partial '[--verbose=2]'

    # 4. Exit 3 and non-zero exit 2 survive streaming identically
    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_STDOUT_STATS="${_stats_override}" \
        MOCK_RESTIC_EXIT_BACKUP=3 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --restic-verbose 1
    assert_failure 3
    assert_stderr --partial "verbose: new /srv/app/file.txt"

    mock_reset_logs
    run --separate-stderr _run_backup \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_EXIT_BACKUP=2 \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --restic-verbose 2
    assert_failure 2
    assert_stderr --partial "verbose: new /srv/app/file.txt"
}

@test "backup-agent: Verify backup --dry-run forwards --restic-verbose to backup and opted-in forget steps" {
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv,linux /srv/app)
BACKUP_ARGS_COMPARE=(--host myhost --tag srv,linux)
BACKUP_ARGS_FORGET=(--keep-last 10 --group-by host,tags --host myhost --tag srv,linux)
BACKUP_ARGS_STATS=(--host myhost --tag srv,linux)
EOF

    # 1. --dry-run with --prune-mode forget forwards --verbose=2 to backup and forget
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget \
        --dry-run \
        --restic-verbose 2
    assert_success
    run grep '^RESTIC(' "${MOCK_LOG}"
    assert_line --regexp '^RESTIC\(backup\|.*\[--no-lock\]\[backup\]\[--dry-run\]\[--verbose=2\]'
    assert_line --regexp '^RESTIC\(forget\|.*\[--no-lock\]\[forget\]\[--dry-run\]\[--verbose=2\]'

    # 2. --dry-run with --prune-mode forget-prune forwards --verbose=1 to forget --prune
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget-prune \
        --dry-run \
        --restic-verbose=1
    assert_success
    run grep '^RESTIC(' "${MOCK_LOG}"
    assert_line --regexp '^RESTIC\(backup\|.*\[--no-lock\]\[backup\]\[--dry-run\]\[--verbose=1\]'
    assert_line --regexp '^RESTIC\(forget\|.*\[--no-lock\]\[forget\]\[--prune\]\[--dry-run\]\[--verbose=1\]'

    # 3. Unset --restic-verbose adds zero --verbose flags
    mock_reset_logs
    run --separate-stderr _run_backup \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --prune-mode forget \
        --dry-run
    assert_success
    run grep -- '--verbose' "${MOCK_LOG}"
    assert_failure 1
}

@test "backup-agent: Regression: fmt_verbose escapes CR and LF in verbose_status items and actions without forging S:/P: lines" {
    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv,linux /srv/app)
BACKUP_ARGS_COMPARE=(--host myhost --tag srv,linux)
BACKUP_ARGS_FORGET=(--keep-last 10 --group-by host,tags --host myhost --tag srv,linux)
BACKUP_ARGS_STATS=(--host myhost --tag srv,linux)
EOF

    local _stream="${CASE_DIR}/restic-verbose-multiline.jsonl"
    cat >"${_stream}" <<'EOF'
{"message_type":"verbose_status","action":"new","item":"/srv/app/line1\nS:{\"message_type\":\"summary\",\"files_new\":999}\nP:Progress: 99%\ncontinued\rtrailing"}
{"message_type":"verbose_status","action":"new\r\nS:forged","item":"/srv/app/a.txt"}
{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":1,"dirs_new":0,"dirs_changed":0,"dirs_unmodified":1,"total_files_processed":2,"backup_start":"2026-12-26T00:00:00Z","backup_end":"2026-12-26T00:00:05Z"}
EOF
    local _stats_override='{"total_size":2048,"total_file_count":2}'
    local _exp_merged
    _exp_merged="$(jq -cS . <<<'{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":1,"dirs_new":0,"dirs_changed":0,"dirs_unmodified":1,"total_files_processed":2,"backup_start":"2026-12-26T00:00:00Z","backup_end":"2026-12-26T00:00:05Z","total_size":2048,"total_file_count":2}')"

    mock_reset_logs
    run --separate-stderr _run_backup \
        REPO_MQTT_ENABLED="true" \
        RESTIC_PROGRESS_FPS="0" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_STDOUT_STATS="${_stats_override}" \
        --config-dir "${CASE_CFG}" \
        --instance "srv-primary-infra" \
        --restic-verbose 1
    assert_success
    assert_stderr --partial 'verbose: new /srv/app/line1\nS:{"message_type":"summary","files_new":999}\nP:Progress: 99%\ncontinued\rtrailing'
    assert_stderr --partial 'verbose: new\r\nS:forged /srv/app/a.txt'
    refute_stderr --partial $'\r'
    assert_equal "$(printf '%s\n' "${stderr}" | grep -c '^verbose: ')" "2"
    refute_output --partial "999"
    assert_equal "$(jq -cS . <<<"$(mock_mqtt_payload 3)")" "${_exp_merged}"
}

@test "backup-agent: Regression: _backup::run non-progress pipeline preserves exit status when pipefail is off" {
    local _stream="${CASE_DIR}/non-progress-fail.jsonl"
    cat >"${_stream}" <<'EOF'
{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":0,"dirs_new":0,"dirs_changed":0,"dirs_unmodified":0,"total_files_processed":1,"backup_start":"2026-12-26T00:00:00Z","backup_end":"2026-12-26T00:00:05Z"}
EOF

    run --separate-stderr env \
        PATH="${MOCK_BIN}:${PATH}" \
        MOCK_LOG="${MOCK_LOG}" \
        MOCK_RESTIC_STDOUT_BACKUP_FILE="${_stream}" \
        MOCK_RESTIC_EXIT_BACKUP=2 \
        "${BASH}" -eu -c '
            set +o pipefail
            source "$1"
            RESTIC_CMD=("restic")
            RESTIC_PROGRESS_FPS="0"
            RESTIC_FLEET_QUIET=0
            RESTIC_FLEET_ENV_NAME="primary-infra"
            RESTIC_FLEET_CONF_NAME="srv"
            BACKUP_PRUNE_MODE="none"
            _RF_DRY_RUN=0
            _RF_WITH_STATS=0
            _RF_RESTIC_VERBOSE=""
            _RF_JOB_LABEL="Restic Backup: srv/primary-infra@myhost"
            _RF_BACKUP_ARGS=(/srv/app)
            _RF_COMPARE_ARGS=()
            _RF_FORGET_ARGS=()
            _RF_STATS_ARGS=()
            _backup::run
        ' _ "${FLEET_BIN}"
    assert_failure 2
}
