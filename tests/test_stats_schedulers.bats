#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    SCHEDULER_LIB="${REPO_ROOT}/src/lib/extensions/scheduler.sh"
    FLEET_BIN="${REPO_ROOT}/src/bin/restic-fleet"
}

_run_next_run() {
    local -a _env=()
    while [[ $# -gt 0 && "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        _env+=("$1")
        shift
    done
    run --separate-stderr env ${_env[@]+"${_env[@]}"} \
        "${BASH}" -euo pipefail -c 'source "$1"; shift; restic-fleet::scheduler::next-run "$@"' \
        _ "${SCHEDULER_LIB}" "$@"
}

_setup_stats_case() {
    CASE_DIR="${BATS_TEST_TMPDIR}/stats"
    CASE_CFG="${CASE_DIR}/cfg"
    mkdir -p "${CASE_CFG}"
    mock_init "${CASE_DIR}/mocks"
    mock_install_all

    cat >"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/restic/primary-infra"
RESTIC_PASSWORD="synthetic-test-password"
EOF

    cat >"${CASE_CFG}/.conf.backup.srv" <<'EOF'
BACKUP_ARGS_BACKUP=(--host myhost --tag srv /srv/app)
EOF
}

_make_no_systemctl_bin() {
    local _dir="$1"
    mkdir -p "${_dir}"
    local _mock_tool _name
    for _mock_tool in "${MOCK_BIN}"/*; do
        [[ -e "${_mock_tool}" ]] || continue
        _name="${_mock_tool##*/}"
        [[ "${_name}" == "systemctl" || "${_name}" == "date" ]] && continue
        ln -sf "${_mock_tool}" "${_dir}/${_name}"
    done
    local _cmd _resolved
    for _cmd in bash dirname basename readlink head od tr wc jq sort cut cat rm mv mkdir chmod gzip date find; do
        [[ -e "${_dir}/${_cmd}" ]] && continue
        if _resolved="$(command -v "${_cmd}" 2>/dev/null)" && [[ -n "${_resolved}" ]]; then
            ln -sf "${_resolved}" "${_dir}/${_cmd}"
        fi
    done
}

_run_stats_bin() {
    local _bin="$1"
    local _subcmd="$2"
    shift 2
    local _host_path="${PATH}"
    local _bin_path="${MOCK_BIN}"
    local _custom_path=""
    local -a _env=()
    while [[ $# -gt 0 && "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        if [[ "$1" == PATH=* ]]; then
            _custom_path="${1#PATH=}"
            if [[ "${_custom_path}" == *":${_host_path}" ]]; then
                _bin_path="${_custom_path%":${_host_path}"}"
            else
                _bin_path="${_custom_path}"
            fi
        fi
        _env+=("$1")
        shift
    done
    env \
        PATH="${_custom_path:-${MOCK_BIN}:${PATH}}" \
        RESTIC_FLEET_BIN_PATH="${_bin_path}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        ${_env[@]+"${_env[@]}"} \
        "${_bin}" "${_subcmd}" "$@"
}

_run_stats() {
    _run_stats_bin "${FLEET_BIN}" stats "$@"
}

@test "stats-schedulers: Verify extensions/scheduler.sh auto-sources restic-fleet, is idempotent, detects parsers" {
    local _mock_bin="${BATS_TEST_TMPDIR}/plat-bin"
    local _log="${BATS_TEST_TMPDIR}/plat.log"
    local _dsm_ver="${BATS_TEST_TMPDIR}/dsm-VERSION"
    printf 'majorversion="7"\n' >"${_dsm_ver}"
    mock_install_uname "${_mock_bin}"
    mock_install_systemctl "${_mock_bin}" "${_log}"

    # 1. Auto-source, idempotency, and argument validation
    run --separate-stderr env \
        PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$1"
            declare -F restic-fleet::common::err >/dev/null
            declare -F restic-fleet::scheduler::next-run >/dev/null
            printf "loaded=1\n"
        ' _ "${SCHEDULER_LIB}"
    assert_success
    assert_output "loaded=1"
    refute_stderr

    _run_next_run PATH="${_mock_bin}:${PATH}" ""
    assert_failure
    assert_stderr --partial "ERROR:"

    _run_next_run PATH="${_mock_bin}:${PATH}" "srv-primary" "extra-arg"
    assert_failure
    assert_stderr --partial "ERROR:"

    # 2. Platform parser selection (darwin -> null, synology -> text, linux -> JSON or text fallback, unknown -> null)
    local _txt_row=$'Sun 2026-12-13 01:00:00 UTC  3h left  Sat 2026-12-12 01:00:00 UTC  21h ago  '
    _txt_row+=$'restic-backup-daily@srv-primary.timer  restic-backup@srv-primary.service\n'
    local _json_row='[{"next":1797130800000000,"unit":"restic-backup-daily@srv-primary.timer"}]'

    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Darwin" \
        MOCK_SYSTEMCTL_STDOUT="${_json_row}" \
        "srv-primary"
    assert_success
    refute_output
    refute_stderr
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_STDOUT="${_txt_row}" \
        "srv-primary"
    assert_success
    assert_output "2026-12-13T01:00:00Z"
    refute_stderr
    run cat "${_log}"
    refute_output --partial "--output=json"
    assert_output --partial "SYSTEMCTL:[list-timers][--all][--no-pager][--no-legend]"

    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
        MOCK_SYSTEMCTL_STDOUT="${_json_row}" \
        "srv-primary"
    assert_success
    assert_output "2026-12-13T03:00:00Z"
    refute_stderr
    run cat "${_log}"
    assert_output --partial "SYSTEMCTL:[list-timers][--all][--output=json][--no-pager]"

    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
        MOCK_REJECT_JSON=1 \
        MOCK_SYSTEMCTL_STDOUT="${_txt_row}" \
        "srv-primary"
    assert_success
    assert_output "2026-12-13T01:00:00Z"
    refute_stderr
    run cat "${_log}"
    assert_output --partial "SYSTEMCTL:[list-timers][--all][--no-pager][--no-legend]"

    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="FreeBSD" \
        MOCK_SYSTEMCTL_STDOUT="${_json_row}" \
        "srv-primary"
    assert_success
    refute_output
    refute_stderr
    assert_equal "$(cat "${_log}")" ""
}

@test "stats-schedulers: Verify missing systemctl on Linux and Synology emits empty output and exits 0" {
    _setup_stats_case
    local _no_sys_bin="${CASE_DIR}/no-sys-bin"
    local _dsm_ver="${CASE_DIR}/dsm6-VERSION"
    printf 'majorversion="6"\n' >"${_dsm_ver}"
    _make_no_systemctl_bin "${_no_sys_bin}"

    _run_next_run \
        PATH="${_no_sys_bin}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "srv-primary"
    assert_success
    refute_output
    refute_stderr

    _run_next_run \
        PATH="${_no_sys_bin}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        "srv-primary"
    assert_success
    refute_output
    refute_stderr
}

@test "stats-schedulers: Verify text list-timers parser handles timezones, n/a, unrelated units, and earliest" {
    local _mock_bin="${BATS_TEST_TMPDIR}/txt-bin"
    local _log="${BATS_TEST_TMPDIR}/txt.log"
    local _dsm_ver="${BATS_TEST_TMPDIR}/dsm-VERSION"
    printf 'majorversion="7"\n' >"${_dsm_ver}"
    mock_install_uname "${_mock_bin}"
    mock_install_systemctl "${_mock_bin}" "${_log}"

    : >"${_log}"
    local _sys_out=$'Sun 2026-12-13 01:00:00 UTC  3h 14min left  Sat 2026-12-12 01:00:00 UTC  20h ago  '
    _sys_out+=$'restic-backup-daily@srv-primary.timer  restic-backup@srv-primary.service\n'
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_sys_out}" \
        MOCK_SYSTEMCTL_USER_EXIT=1 \
        MOCK_SYSTEMCTL_USER_STDERR="Failed to connect to user bus" \
        "srv-primary"
    assert_success
    assert_output "2026-12-13T01:00:00Z"
    refute_stderr
    local _exp_txt_log=$'SYSTEMCTL:[list-timers][--all][--no-pager][--no-legend]\n'
    _exp_txt_log+='SYSTEMCTL:[--user][list-timers][--all][--no-pager][--no-legend]'
    assert_equal "$(cat "${_log}")" "${_exp_txt_log}"

    _sys_out=$'Sun 2026-12-13 01:00:00 EST  3h left  Sat 2026-12-12 01:00:00 EST  21h ago  '
    _sys_out+=$'restic-backup-daily@srv-primary.timer  restic-backup@srv-primary.service\n'
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_STDOUT="${_sys_out}" \
        "srv-primary"
    assert_success
    assert_output "2026-12-13T06:00:00Z"
    refute_stderr

    _sys_out=$'Wed 2026-07-15 02:30:00 EDT  1h left  Tue 2026-07-14 02:30:00 EDT  23h ago  '
    _sys_out+=$'restic-backup-weekly@srv-primary.timer  restic-backup@srv-primary.service\n'
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_STDOUT="${_sys_out}" \
        "srv-primary"
    assert_success
    assert_output "2026-07-15T06:30:00Z"
    refute_stderr

    _sys_out=$'n/a                          n/a      Sat 2026-12-12 01:00:00 UTC  20h ago  '
    _sys_out+=$'restic-backup-daily@srv-primary.timer  restic-backup@srv-primary.service\n'
    _sys_out+=$'-                            -        -                            -        '
    _sys_out+=$'restic-backup-weekly@srv-primary.timer restic-backup@srv-primary.service\n'
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_STDOUT="${_sys_out}" \
        "srv-primary"
    assert_success
    refute_output
    refute_stderr

    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_STDOUT="" \
        "srv-primary"
    assert_success
    refute_output
    refute_stderr

    _sys_out=$'Sun 2026-12-13 00:05:00 UTC  10min left  Sat 2026-12-12 00:05:00 UTC  23h ago  '
    _sys_out+=$'fstrim.timer  fstrim.service\n'
    _sys_out+=$'Sun 2026-12-13 00:10:00 UTC  15min left  Sat 2026-12-12 00:10:00 UTC  23h ago  '
    _sys_out+=$'restic-check-daily@srv-primary.timer  restic-check@srv-primary.service\n'
    _sys_out+=$'Sun 2026-12-13 00:15:00 UTC  20min left  Sat 2026-12-12 00:15:00 UTC  23h ago  '
    _sys_out+=$'restic-backup-daily@other-srv-primary.timer  restic-backup@other-srv-primary.service\n'
    _sys_out+=$'Mon 2026-12-14 05:00:00 UTC  28h left    Sun 2026-12-13 05:00:00 UTC  1h ago   '
    _sys_out+=$'restic-backup-weekly@srv-primary.timer  restic-backup@srv-primary.service\n'
    local _usr_out=$'Sun 2026-12-13 02:30:00 EST  4h left  Sat 2026-12-12 02:30:00 EST  20h ago  '
    _usr_out+=$'restic-backup-daily@srv-primary.timer  restic-backup@srv-primary.service\n'
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_sys_out}" \
        MOCK_SYSTEMCTL_USER_STDOUT="${_usr_out}" \
        "srv-primary"
    assert_success
    assert_output "2026-12-13T07:30:00Z"
    refute_stderr
}

@test "stats-schedulers: Verify JSON list-timers parser handles system and user managers, bus errors, and bad JSON" {
    local _mock_bin="${BATS_TEST_TMPDIR}/sjson-bin"
    local _log="${BATS_TEST_TMPDIR}/sjson.log"
    mock_install_uname "${_mock_bin}"
    mock_install_systemctl "${_mock_bin}" "${_log}"

    # 1. System manager match while user bus is unavailable (root service)
    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT='[{"next":1797123600000000,"unit":"restic-backup-daily@srv-primary.timer"}]' \
        MOCK_SYSTEMCTL_USER_EXIT=1 \
        MOCK_SYSTEMCTL_USER_STDERR="Failed to connect to bus: No medium found" \
        "srv-primary"
    assert_success
    assert_output "2026-12-13T01:00:00Z"
    refute_stderr
    local _exp_json_log=$'SYSTEMCTL:[list-timers][--all][--output=json][--no-pager]\n'
    _exp_json_log+='SYSTEMCTL:[--user][list-timers][--all][--output=json][--no-pager]'
    assert_equal "$(cat "${_log}")" "${_exp_json_log}"

    # 2. User manager match while system bus is restricted
    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
        MOCK_SYSTEMCTL_SYSTEM_EXIT=1 \
        MOCK_SYSTEMCTL_SYSTEM_STDERR="Failed to connect to system scope bus" \
        MOCK_SYSTEMCTL_USER_STDOUT='[{"next":1797130800000000,"unit":"restic-backup-hourly@home-primary.timer"}]' \
        "home-primary"
    assert_success
    assert_output "2026-12-13T03:00:00Z"
    refute_stderr

    # 3. Empty, zero, and null .next entries produce empty output
    local _empty_json
    for _empty_json in \
        '[{"next":null,"unit":"restic-backup-daily@srv-primary.timer"}]' \
        '[{"next":0,"unit":"restic-backup-daily@srv-primary.timer"}]' \
        '[]'; do
        _run_next_run \
            PATH="${_mock_bin}:${PATH}" \
            RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
            MOCK_SYSTEMCTL_STDOUT="${_empty_json}" \
            "srv-primary"
        assert_success
        refute_output
        refute_stderr
    done

    # 4. Both system and user managers failing propagates non-zero exit code
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
        MOCK_SYSTEMCTL_SYSTEM_EXIT=3 \
        MOCK_SYSTEMCTL_USER_EXIT=1 \
        "srv-primary"
    assert_failure 3
    assert_stderr --partial "ERROR:"

    # 5. Malformed JSON from an exiting-0 systemctl fails closed
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="not-valid-json" \
        MOCK_SYSTEMCTL_USER_STDOUT="[]" \
        "srv-primary"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "stats-schedulers: Verify darwin platform emits empty output and exits 0 without invoking systemctl" {
    local _mock_bin="${BATS_TEST_TMPDIR}/darwin-bin"
    local _log="${BATS_TEST_TMPDIR}/darwin.log"
    mock_install_uname "${_mock_bin}"
    mock_install_systemctl "${_mock_bin}" "${_log}"

    : >"${_log}"
    _run_next_run \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNAME_S="Darwin" \
        MOCK_SYSTEMCTL_EXIT=9 \
        "srv-primary"
    assert_success
    refute_output
    refute_stderr
    assert_equal "$(cat "${_log}")" ""
}

@test "stats-schedulers: Verify extensions/scheduler.sh runs standalone across working directories" {
    local _case="${BATS_TEST_TMPDIR}/direct_sched"
    local _mock_bin="${_case}/bin"
    local _log="${_case}/calls.log"
    local _dsm_ver="${_case}/dsm-VERSION"
    mkdir -p "${_case}"
    printf 'majorversion="7"\n' >"${_dsm_ver}"
    mock_install_uname "${_mock_bin}"
    mock_install_systemctl "${_mock_bin}" "${_log}"

    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _lib_dir="${1%/*}"
        printf "split_sys=%s\n" "$([[ -e "${_lib_dir}/scheduler-systemd.sh" ]] && echo 1 || echo 0)"
        printf "split_ld=%s\n" "$([[ -e "${_lib_dir}/scheduler-launchd.sh" ]] && echo 1 || echo 0)"
        printf "fn_next=%s\n" "$(declare -F restic-fleet::scheduler::next-run >/dev/null 2>&1 && echo 1 || echo 0)"
    ' _ "${SCHEDULER_LIB}"
    assert_success
    assert_output - <<'EOF'
split_sys=0
split_ld=0
fn_next=1
EOF
    refute_stderr

    local _txt_out=$'Sun 2026-12-13 01:00:00 UTC  3h left  Sat 2026-12-12 01:00:00 UTC  21h ago  '
    _txt_out+=$'restic-backup-daily@srv-primary.timer  restic-backup@srv-primary.service\n'
    local _lnx_json='[{"next":1797134400000000,"unit":"restic-backup-daily@srv-primary.timer"}]'
    run --separate-stderr env \
        PATH="${_mock_bin}:${PATH}" \
        bash -euo pipefail -c '
            source "$1"
            cd "$2"
            MOCK_UNAME_S=Linux RESTIC_FLEET_DSM_VERSION_FILE="$3" MOCK_SYSTEMCTL_STDOUT="$4" \
                restic-fleet::scheduler::next-run "srv-primary" >"$2/dsm.out"
            MOCK_UNAME_S=Linux RESTIC_FLEET_DSM_VERSION_FILE="/nonexistent/VERSION" \
                MOCK_SYSTEMCTL_STDOUT="$5" \
                restic-fleet::scheduler::next-run "srv-primary" >"$2/lnx.out"
            MOCK_UNAME_S=Darwin \
                restic-fleet::scheduler::next-run "srv-primary" >"$2/mac.out"
            printf "dsm=%s\nlnx=%s\nmac=%s\n" \
                "$(cat "$2/dsm.out")" "$(cat "$2/lnx.out")" "$(cat "$2/mac.out")"
        ' _ "${SCHEDULER_LIB}" "${_case}" "${_dsm_ver}" "${_txt_out}" "${_lnx_json}"
    assert_success
    assert_output - <<'EOF'
dsm=2026-12-13T01:00:00Z
lnx=2026-12-13T04:00:00Z
mac=
EOF
    refute_stderr
}

@test "stats-schedulers: Verify restic-fleet stats --help documents options and rejects unknown or removed flags" {
    _setup_stats_case

    run --separate-stderr _run_stats --help
    assert_success
    assert_output --partial "Usage:"
    assert_output --partial "  --env-file <path>"
    assert_output --partial "  --config-dir <dir>"
    assert_output --partial ".env.restic.*"
    assert_output --partial ".conf.backup.*"
    assert_output --partial "  --instance <conf>-<env>"
    assert_output --partial -- "--backup-conf-name"
    assert_output --partial "  --output <mode>"
    refute_output --partial "choose one"
    refute_output --partial -- "--env <"
    refute_output --partial -- "--conf <"
    refute_stderr
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_stats \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=yaml
    assert_failure 1
    assert_stderr --partial "Invalid --output mode"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_stats \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output
    assert_failure 1
    assert_stderr --partial "--output requires a value"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_stats \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --bogus-stats-flag
    assert_failure
    assert_stderr --partial -- "--bogus-stats-flag"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_stats \
        --config-dir "${CASE_CFG}" \
        --env "primary-infra" \
        --conf "srv"
    assert_failure
    assert_stderr --partial -- "--env"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_stats --config-dir "${CASE_CFG}"
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""

    run --separate-stderr _run_stats
    assert_failure
    assert_equal "$(cat "${MOCK_LOG}")" ""
}

@test "stats-schedulers: Verify restic-fleet stats modes publish discovery, state, next_start, and stats" {
    _setup_stats_case

    local _log_dir="${CASE_DIR}/logs"
    mkdir -p "${_log_dir}"
    printf '012345678901234567890123456789\n' >"${_log_dir}/stats.log"

    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_MQTT_ENABLED="true"
MQTT_HOST="mqtt.example.com"
MQTT_PORT="8883"
EOF

    # 1. Explicit mode: --env-file + --backup-conf-name (human stdout default, compact JSON on MQTT)
    local _daily_1='[{"next":1797123600000000,"unit":"restic-backup-daily@srv-primary-infra.timer"}]'
    run --separate-stderr _run_stats \
        RESTIC_FLEET_LOG_DIR="${_log_dir}" \
        RESTIC_FLEET_LOG_MAX_BYTES=10 \
        RESTIC_FLEET_LOG_MAX_GENERATIONS=2 \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_daily_1}" \
        MOCK_SYSTEMCTL_USER_STDOUT='[]' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --backup-conf-name srv
    assert_success
    assert_stderr --partial "Warning:"
    assert_output --partial "Repository size:   10.00 GiB (10737418240 bytes)"
    assert_output --partial "Uncompressed size: 14.00 GiB (15032385536 bytes)"
    assert_output --partial "Compression:       1.4x (28.57% saved, 100% processed)"
    assert_output --partial "Blobs:             4567"
    assert_output --partial "Snapshots:         12"
    assert_output --partial "Next run:          2026-12-13T01:00:00Z"
    refute_output --partial '"total_size":'
    assert [ -f "${_log_dir}/stats.log.1.gz" ]
    assert_equal "$(mock_mqtt_count)" "6"

    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _bkp_base="homeassistant/device/restic-backup-myhost-srv-primary-infra"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_topic 2)" "${_bkp_base}/config"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 4)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-13T01:00:00Z"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats"
    assert_equal "$(mock_mqtt_retain 5)" "1"
    assert_equal "$(mock_mqtt_topic 6)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 6)" "1"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'

    run mock_mqtt_topics
    refute_output --partial "/state"

    local _repo_cfg _bkp_cfg _stats_json
    _repo_cfg="$(mock_mqtt_payload 1)"
    _bkp_cfg="$(mock_mqtt_payload 2)"
    _stats_json="$(mock_mqtt_payload 5)"
    assert_equal "$(jq -r '.components | keys[] | select(endswith("_total_size"))' <<<"${_repo_cfg}")" \
        "restic_repo_primary_infra_total_size"
    assert_equal "$(jq -r '.device.name' <<<"${_bkp_cfg}")" "Restic Backup: srv/primary-infra@myhost"
    assert_equal "$(jq -r '.total_size' <<<"${_stats_json}")" "10737418240"
    assert_equal "$(jq -r '.total_uncompressed_size' <<<"${_stats_json}")" "15032385536"
    assert_equal "$(jq -r '.compression_ratio' <<<"${_stats_json}")" "1.4"
    assert_equal "$(jq -r '.snapshots_count' <<<"${_stats_json}")" "12"

    run cat "${MOCK_LOG}"
    local _exp="RESTIC(stats|repo=sftp:alice@backup.example.com:/srv/restic/primary-infra|from=):"
    _exp+="[--no-lock][stats][--mode][raw-data][--json]"
    assert_output --partial "${_exp}"
    assert_output --partial "SYSTEMCTL:[list-timers][--all][--output=json][--no-pager]"
    assert_output --partial "SYSTEMCTL:[--user][list-timers][--all][--output=json][--no-pager]"

    # 2. Unit mode: --config-dir + --instance
    mock_reset_logs
    local _daily_3='[{"next":1797130800000000,"unit":"restic-backup-daily@srv-primary-infra.timer"}]'
    run --separate-stderr _run_stats \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_daily_3}" \
        MOCK_SYSTEMCTL_USER_EXIT=1 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    assert_stderr --partial "Warning:"
    assert_equal "$(mock_mqtt_count)" "6"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-13T03:00:00Z"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
}

@test "stats-schedulers: Verify restic-fleet stats repo-only mode skips backup discovery and next-run introspection" {
    _setup_stats_case

    local _repo_base="homeassistant/device/restic-repo-primary-infra"

    # Explicit --env-file only (used directly and by restic-fleet prune / copy --with-stats)
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/stats"
    assert_equal "$(mock_mqtt_retain 3)" "1"
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'

    run mock_mqtt_topics
    refute_output --partial "restic-backup-"
    refute_output --partial "/state"

    run cat "${MOCK_LOG}"
    refute_output --partial "SYSTEMCTL:"
}

@test "stats-schedulers: Verify restic-fleet stats platform discovery across Synology, Linux fallback, macOS, and no tool" {
    _setup_stats_case

    local _dsm_ver="${CASE_DIR}/dsm-VERSION"
    printf 'majorversion="7"\n' >"${_dsm_ver}"
    local _txt_row=$'Sun 2026-12-13 01:00:00 EST  3h left  Sat 2026-12-12 01:00:00 EST  21h ago  '
    _txt_row+=$'restic-backup-daily@srv-primary-infra.timer  restic-backup@srv-primary-infra.service\n'

    # 1. Synology DSM uses text list-timers without probing --output=json
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_txt_row}" \
        MOCK_SYSTEMCTL_USER_EXIT=1 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-13T06:00:00Z"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "--output=json"
    assert_output --partial "SYSTEMCTL:[list-timers][--all][--no-pager][--no-legend]"

    # 2. Linux older systemd (rejecting --output=json) falls back to text list-timers
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        MOCK_REJECT_JSON=1 \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_txt_row}" \
        MOCK_SYSTEMCTL_USER_EXIT=1 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-13T06:00:00Z"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "SYSTEMCTL:[list-timers][--all][--no-pager][--no-legend]"

    # 3. macOS (Darwin) publishes retained literal null without invoking systemctl
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        MOCK_UNAME_S="Darwin" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_payload 4)" "null"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "SYSTEMCTL:"

    # 4. Missing systemctl on PATH (minimal container / DSM 6) publishes retained literal null
    mock_reset_logs
    local _no_sys_bin="${CASE_DIR}/no-sys-bin"
    _make_no_systemctl_bin "${_no_sys_bin}"
    run --separate-stderr _run_stats \
        PATH="${_no_sys_bin}" \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_payload 4)" "null"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "SYSTEMCTL:"
}

@test "stats-schedulers: Verify restic-fleet stats transitions to Failure and notifies err on restic or JSON errors" {
    _setup_stats_case

    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _bkp_base="homeassistant/device/restic-backup-myhost-srv-primary-infra"

    # 1. Non-zero exit from restic stats (next_start null publishes before restic stats runs)
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_EXIT_STATS=9 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure 9
    assert_equal "$(mock_mqtt_count)" "5"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_bkp_base}/config"
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 4)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_payload 4)" "null"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 5)" "1"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Failure"}'
    run mock_mqtt_topics
    refute_line "${_repo_base}/stats"
    refute_output --partial "/state"
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 2. Invalid non-JSON stdout
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_STDOUT_STATS="not-json-at-all" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_count)" "5"
    assert_equal "$(mock_mqtt_topic 4)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_payload 4)" "null"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 5)" "1"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Failure"}'
    run mock_mqtt_topics
    refute_line "${_repo_base}/stats"
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 3. Non-object JSON stdout (JSON array)
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_RESTIC_STDOUT_STATS='[1, 2, 3]' \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_count)" "5"
    assert_equal "$(mock_mqtt_topic 4)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_payload 4)" "null"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Failure"}'
    run mock_mqtt_topics
    refute_line "${_repo_base}/stats"
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "stats-schedulers: Verify restic-fleet stats MQTT-disabled, Skipped, multi-word cmd, and prefix layout" {
    _setup_stats_case

    local _repo_base="homeassistant/device/restic-repo-primary-infra"

    # 1. REPO_MQTT_ENABLED=false runs cleanly with zero mosquitto_pub calls and prints stats JSON with --output=json
    run --separate-stderr _run_stats \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    assert_equal "$(mock_mqtt_count)" "0"
    assert_equal "$(jq -r '.total_size' <<<"${output}")" "10737418240"

    # 2. Pre-flight failure aborts BEFORE restic and systemctl, publishing retained config + stats_state Skipped
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        MOCK_NM_ONLINE_EXIT=4 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure 4
    run cat "${MOCK_LOG}"
    assert_output --partial "NM_ONLINE:"
    refute_output --partial "RESTIC("
    refute_output --partial "SYSTEMCTL:"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
    assert_equal "$(mock_mqtt_count)" "2"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Skipped"}'
    run mock_mqtt_topics
    refute_output --partial "restic-backup-"
    refute_output --partial "/state"

    # 3. Multi-word REPO_RESTIC_CMD
    mock_reset_logs
    mock_install_wrapper "fake-sudo"
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_RESTIC_CMD="fake-sudo --preserve-env=RESTIC_REPOSITORY restic"
EOF
    run --separate-stderr _run_stats \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "WRAPPER(fake-sudo):[--preserve-env=RESTIC_REPOSITORY][restic][--no-lock][stats][--mode][raw-data][--json]"

    # 4. Installed prefix layout (<prefix>/bin/restic-fleet + lib/restic-fleet)
    mock_reset_logs
    local _prefix="${CASE_DIR}/prefix"
    setup_prefix_layout "${_prefix}" "${FLEET_BIN}"

    run --separate-stderr _run_stats_bin "${_prefix}/bin/restic-fleet" stats \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/stats"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Idle"}'
}

@test "stats-schedulers: Verify restic-fleet stats MQTT pre-flight gate, scheduler failures, and broker publish failures" {
    _setup_stats_case

    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _bkp_base="homeassistant/device/restic-backup-myhost-srv-primary-infra"

    # 1. Metered-link MQTT pre-flight rejects run -> publishes config and stats_state Skipped before scheduler/restic
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        MQTT_HOST="mqtt.example.com" \
        REPO_PREFLIGHT_MQTT="true" \
        MQTT_PREFLIGHT_TOPIC="home/internet/primary/state" \
        MQTT_PREFLIGHT_CMD="jq -e '.wire_connected == true'" \
        MOCK_MOSQUITTO_SUB_PAYLOAD='{"wire_connected":false}' \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure
    run cat "${MOCK_LOG}"
    refute_output --partial "SYSTEMCTL:"
    refute_output --partial "RESTIC("
    assert_equal "$(mock_mqtt_count)" "2"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 2)" "1"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Skipped"}'
    run mock_mqtt_topics
    refute_output --partial "restic-backup-"
    refute_output --partial "/state"

    # 2. REPO_PREFLIGHT_CMD skip with unreachable broker preserves exact pre-flight exit code
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_PREFLIGHT_CMD="exit 8" \
        MOCK_MOSQUITTO_PUB_EXIT=5 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 8

    # 3. Pre-flight failure with REPO_MQTT_ENABLED=false publishes zero MQTT messages and preserves exit code
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_PREFLIGHT_CMD="exit 8" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 8
    assert_equal "$(mock_mqtt_count)" "0"

    # 4. Corrupt systemctl JSON output transitions stats_state Running -> Failure and skips next_start and restic
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="not-valid-json" \
        MOCK_SYSTEMCTL_USER_STDOUT="[]" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 5. Scheduler next_run failure (both managers fail) transitions stats_state Running -> Failure
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_SYSTEMCTL_EXIT=3 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure 3
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'
    run mock_mqtt_topics
    refute_output --partial "/next_start"
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 6. next_start MQTT publish failure transitions stats_state Running -> Failure and skips restic
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        MOCK_SYSTEMCTL_STDOUT='[{"next":1797123600000000,"unit":"restic-backup-daily@srv-primary-infra.timer"}]' \
        MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC="/next_start" \
        MOCK_MOSQUITTO_PUB_FAIL_EXIT=4 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure 4
    assert_equal "$(mock_mqtt_count)" "5"
    assert_equal "$(mock_mqtt_topic 4)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    refute_output --partial "RESTIC("
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 7. Exact repo /stats publish failure prevents Idle, transitions stats_state to Failure, and emits empty stdout
    local _fail_wrap_bin="${CASE_DIR}/fail-wrap-bin"
    write_exec "${_fail_wrap_bin}/mosquitto_pub" <<EOF
#!${BASH}
set -uo pipefail
"${MOCK_BIN}/mosquitto_pub" "\$@" || exit \$?
_seq="\$(cat "${MOCK_STATE_DIR}/mqtt/seq")"
_topic="\$(cat "${MOCK_STATE_DIR}/mqtt/\${_seq}.topic")"
_payload="\$(cat "${MOCK_STATE_DIR}/mqtt/\${_seq}.payload")"
if [[ -n "\${WRAP_FAIL_EXACT_TOPIC:-}" && "\${_topic}" == "\${WRAP_FAIL_EXACT_TOPIC}" ]]; then
    if [[ -z "\${WRAP_FAIL_PAYLOAD:-}" || "\${_payload}" == "\${WRAP_FAIL_PAYLOAD}" ]]; then
        exit "\${WRAP_FAIL_EXIT:-4}"
    fi
fi
exit 0
EOF

    mock_reset_logs
    run --separate-stderr _run_stats \
        PATH="${_fail_wrap_bin}:${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        WRAP_FAIL_EXACT_TOPIC="${_repo_base}/stats" \
        WRAP_FAIL_EXIT=4 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 4
    refute_output
    assert_equal "$(mock_mqtt_count)" "4"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/stats"
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 4)" "1"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"

    # 8. Idle publish failure exits non-zero, attempts Failure, emits empty stdout, and notifies err
    mock_reset_logs
    run --separate-stderr _run_stats \
        PATH="${_fail_wrap_bin}:${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="notify-send" \
        WRAP_FAIL_EXACT_TOPIC="${_repo_base}/stats_state" \
        WRAP_FAIL_PAYLOAD='{"state":"Idle"}' \
        WRAP_FAIL_EXIT=6 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_failure 6
    refute_output
    assert_equal "$(mock_mqtt_count)" "5"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_SEND:[-u][critical]"
}

@test "stats-schedulers: Verify a weekly-only instance publishes its weekly timer's next run" {
    _setup_stats_case

    # Return only a weekly timer (return empty if systemctl is given a daily@ pattern argument)
    write_exec "${MOCK_BIN}/systemctl" <<EOF
#!${BASH}
set -uo pipefail
{
    printf 'SYSTEMCTL:'
    for _a in "\$@"; do
        printf '[%s]' "\${_a}"
    done
    printf '\n'
} >>"${MOCK_LOG}"
for _a in "\$@"; do
    case "\${_a}" in
        *.timer)
            printf '[]\n'
            exit 0
            ;;
        --user)
            printf '[]\n'
            exit 0
            ;;
    esac
done
printf '%s\n' '[{"next":1797210000000000,"unit":"restic-backup-weekly@srv-primary-infra.timer"}]'
EOF

    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_output --partial "Repository size:   10.00 GiB (10737418240 bytes)"
    assert_output --partial "Next run:          2026-12-14T01:00:00Z"
    assert_equal "$(mock_mqtt_topic 4)" "homeassistant/device/restic-backup-myhost-srv-primary-infra/next_start"
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-14T01:00:00Z"
}

@test "stats-schedulers: Verify user-manager timers are found when the system manager has none" {
    _setup_stats_case

    # 1. System manager has empty timer list; user manager has the instance's timer
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT='[]' \
        MOCK_SYSTEMCTL_USER_STDOUT='[{"next":1797138000000000,"unit":"restic-backup-daily@srv-primary-infra.timer"}]' \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-13T05:00:00Z"

    # 2. System manager bus is restricted (exits non-zero); user manager succeeds
    mock_reset_logs
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        MOCK_SYSTEMCTL_SYSTEM_EXIT=1 \
        MOCK_SYSTEMCTL_SYSTEM_STDERR="Failed to connect to system bus" \
        MOCK_SYSTEMCTL_USER_STDOUT='[{"next":1797141600000000,"unit":"restic-backup-weekly@srv-primary-infra.timer"}]' \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-13T06:00:00Z"
}

@test "stats-schedulers: Verify the earliest of several matching timers wins" {
    _setup_stats_case

    local _sys_json='['
    _sys_json+='{"next":1797000000000000,"unit":"restic-backup-hourly@other-primary-infra.timer"},'
    _sys_json+='{"next":1797000000000000,"unit":"restic-check-daily@srv-primary-infra.timer"},'
    _sys_json+='{"next":null,"unit":"restic-backup-adhoc@srv-primary-infra.timer"},'
    _sys_json+='{"next":1797296400000000,"unit":"restic-backup-monthly@srv-primary-infra.timer"},'
    _sys_json+='{"next":1797210000000000,"unit":"restic-backup-weekly@srv-primary-infra.timer"}'
    _sys_json+=']'

    local _usr_json='['
    _usr_json+='{"next":1797134400000000,"unit":"restic-backup-daily@srv-primary-infra.timer"}'
    _usr_json+=']'

    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_sys_json}" \
        MOCK_SYSTEMCTL_USER_STDOUT="${_usr_json}" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_payload 4)" "2026-12-13T04:00:00Z"
}

@test "stats-schedulers: Verify no match publishes null" {
    _setup_stats_case

    local _sys_json='['
    _sys_json+='{"next":1797123600000000,"unit":"restic-backup-daily@other-primary-infra.timer"},'
    _sys_json+='{"next":1797123600000000,"unit":"restic-check-weekly@primary-infra.timer"},'
    _sys_json+='{"next":null,"unit":"restic-backup-daily@srv-primary-infra.timer"}'
    _sys_json+=']'

    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        MOCK_SYSTEMCTL_SYSTEM_STDOUT="${_sys_json}" \
        MOCK_SYSTEMCTL_USER_STDOUT='[{"next":1797123600000000,"unit":"fstrim.timer"}]' \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_success
    refute_stderr
    assert_output --partial "Repository size:   10.00 GiB (10737418240 bytes)"
    assert_output --partial "Next run:          none"
    assert_equal "$(mock_mqtt_topic 4)" "homeassistant/device/restic-backup-myhost-srv-primary-infra/next_start"
    assert_equal "$(mock_mqtt_payload 4)" "null"
    assert_equal "$(mock_mqtt_retain 4)" "1"
}

@test "stats-schedulers: Verify restic-fleet stats enforces file permission checks while keeping stdout pure JSON on 0644" {
    _setup_stats_case
    chmod 0644 "${CASE_CFG}/.conf.backup.srv"

    # 1. World-writable 0666 repository env file fails closed before running restic or MQTT
    chmod 0666 "${CASE_CFG}/.env.restic.primary-infra"
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure 1
    refute_output
    assert_stderr --partial "world-writable"
    assert_equal "$(mock_mqtt_count)" "0"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 2. World-readable 0644 secret env file warns on stderr while --output=json stdout stays pure valid JSON
    chmod 0644 "${CASE_CFG}/.env.restic.primary-infra"
    run --separate-stderr _run_stats \
        MOCK_SYSTEMCTL_STDOUT='[]' \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra" \
        --output=json
    assert_success
    assert_stderr --partial "Warning:"
    assert_equal "$(jq -er '.total_size' <<<"${output}")" "10737418240"
    assert_equal "$(jq -er '.snapshots_count' <<<"${output}")" "12"
}

@test "stats-schedulers: Verify restic-fleet stats human output handles omitted fields, unit scaling, and --output json" {
    _setup_stats_case

    local _custom_bin="${CASE_DIR}/stats-custom-bin"
    mkdir -p "${_custom_bin}"
    write_exec "${_custom_bin}/restic" <<EOF
#!${BASH}
printf '%s\n' "\${MOCK_STATS_PAYLOAD}"
EOF

    # 1. Optional compression fields omitted and repo-only run omits Next run
    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD='{"total_size":512,"snapshots_count":2}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
Repository size:   512 B
Snapshots:         2
EOF

    # 2. Explicit --output json (space form) emits compact single-line JSON
    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD='{"total_size":2097152,"total_uncompressed_size":1099511627776,"snapshots_count":4}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output json
    assert_success
    refute_stderr
    assert_equal "${output}" '{"total_size":2097152,"total_uncompressed_size":1099511627776,"snapshots_count":4}'

    # 3. KiB / MiB / TiB scaling in human mode (with zero bytes edge case via separate run)
    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD='{"total_size":2097152,"total_uncompressed_size":1099511627776,"snapshots_count":4}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_output --partial "Repository size:   2.00 MiB (2097152 bytes)"
    assert_output --partial "Uncompressed size: 1.00 TiB (1099511627776 bytes)"

    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD='{"total_size":0,"snapshots_count":0}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    assert_output --partial "Repository size:   0 B"

    # 4. Human mode rounds compression floats to at most 2 decimals while JSON preserves raw values
    local _float_payload='{"total_size":1024,"compression_ratio":1.6633529145955717,"compression_space_saving":39.88046726433034,"compression_progress":99.996}'
    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD="${_float_payload}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    assert_output --partial "Compression:       1.66x (39.88% saved, 100% processed)"

    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD='{"total_size":1024,"compression_ratio":0.996,"compression_space_saving":-0.004,"compression_progress":50.504}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    assert_output --partial "Compression:       1x (0% saved, 50.5% processed)"

    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD='{"total_size":1024,"compression_ratio":0.95,"compression_space_saving":-5.266,"compression_progress":100}' \
        --env-file "${CASE_CFG}/.env.restic.primary-infra"
    assert_success
    refute_stderr
    assert_output --partial "Compression:       0.95x (-5.27% saved, 100% processed)"

    run --separate-stderr _run_stats \
        PATH="${_custom_bin}:${MOCK_BIN}:${PATH}" \
        MOCK_STATS_PAYLOAD="${_float_payload}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    refute_stderr
    assert_equal "${output}" "${_float_payload}"
}

@test "stats-schedulers: Regression: restic-fleet stats handles SIGTERM and signal exits without leaving Running state" {
    _setup_stats_case

    local _repo_base="homeassistant/device/restic-repo-primary-infra"
    local _bkp_base="homeassistant/device/restic-backup-myhost-srv-primary-infra"
    local _notify_hook="${CASE_DIR}/notify-stats-sig.sh"
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    # 1. Child restic exiting 143 reverts stats_state Running -> Idle, logs/notifies warn, and exits 143
    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        MOCK_RESTIC_EXIT_STATS=143 \
        --config-dir "${CASE_CFG}" --instance "srv-primary-infra"
    assert_failure 143
    refute_output
    assert_stderr --partial "Warning:"
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_count)" "5"
    assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
    assert_equal "$(mock_mqtt_topic 2)" "${_bkp_base}/config"
    assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 3)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 4)" "${_bkp_base}/next_start"
    assert_equal "$(mock_mqtt_payload 4)" "null"
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_retain 5)" "1"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[warn][Restic Stats: srv/primary-infra@myhost][Repository stats stopped (SIGTERM, exit 143).]"
    refute_output --partial "NOTIFY_EXEC:[err]"

    # 2. Direct SIGTERM and SIGINT delivered while restic stats is running after publishing Running
    local _sig_bin="${CASE_DIR}/sig-bin"
    local _stats_pid_file="${CASE_DIR}/stats-main.pid"
    write_exec "${_sig_bin}/mosquitto_pub" <<EOF
#!${BASH}
set -uo pipefail
printf '%s\n' "\${PPID}" >"${_stats_pid_file}"
exec "${MOCK_BIN}/mosquitto_pub" "\$@"
EOF

    local _entry _sig _expected_rc _expected_state _expected_sev
    for _entry in "TERM:143:Idle:warn" "INT:130:Failure:err"; do
        _sig="${_entry%%:*}"
        _expected_rc="${_entry#*:}"
        _expected_state="${_expected_rc#*:}"
        _expected_sev="${_expected_state#*:}"
        _expected_rc="${_expected_rc%%:*}"
        _expected_state="${_expected_state%%:*}"

        mock_reset_logs
        local _ready_fifo="${CASE_DIR}/ready-${_sig}.fifo"
        local _block_fifo="${CASE_DIR}/block-${_sig}.fifo"
        rm -f "${_ready_fifo}" "${_block_fifo}" "${_stats_pid_file}"
        mkfifo "${_ready_fifo}" "${_block_fifo}"
        exec 6<>"${_ready_fifo}"
        exec 9<>"${_block_fifo}"

        write_exec "${_sig_bin}/restic" <<EOF
#!${BASH}
set -uo pipefail
printf 'RESTIC_SIG(%s):%s\n' "${_sig}" "\$*" >>"${MOCK_LOG}"
_main_pid="\$(cat "${_stats_pid_file}" 2>/dev/null || true)"
exec 9<>"${_block_fifo}"
exec 8<>"${_ready_fifo}"
printf '%s:%s:%s\n' "\${_main_pid}" "\${PPID}" "\${BASHPID}" >&8
exec 8>&-
exec head -n 1 <&9 9>&- >/dev/null
EOF

        (
            if ! read -r -t 10 _pids_line <&6; then
                printf 'TIMEOUT waiting on %s\n' "${_ready_fifo}" >&2
                printf 'UNBLOCK\n' >&9
                exit 1
            fi
            if [[ "${_pids_line}" == "STOP" ]]; then
                exit 0
            fi
            _stats_pid="${_pids_line%%:*}"
            _rest="${_pids_line#*:}"
            _ppid="${_rest%%:*}"
            _restic_pid="${_rest#*:}"
            _kill_pids=("${_restic_pid}")
            if [[ -n "${_ppid}" && "${_ppid}" != "${_restic_pid}" ]]; then
                _kill_pids+=("${_ppid}")
            fi
            if [[ -n "${_stats_pid}" && "${_stats_pid}" != "${_ppid}" && "${_stats_pid}" != "${_restic_pid}" ]]; then
                _kill_pids+=("${_stats_pid}")
            fi
            kill "-${_sig}" "${_kill_pids[@]}" 2>/dev/null || true
        ) 3>&- &
        local _signaller_pid=$!

        run --separate-stderr run_with_default_signals env \
            PATH="${_sig_bin}:${MOCK_BIN}:${PATH}" \
            RESTIC_FLEET_BIN_PATH="${_sig_bin}:${MOCK_BIN}" \
            RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
            REPO_MQTT_ENABLED="true" \
            REPO_NOTIFY_BACKENDS="exec" \
            REPO_NOTIFY_CMD="${_notify_hook}" \
            "${FLEET_BIN}" stats --env-file "${CASE_CFG}/.env.restic.primary-infra" 6>&- 9>&-

        local _signaller_rc=0
        printf 'STOP\n' >&6
        printf 'UNBLOCK\n' >&9
        wait "${_signaller_pid}" || _signaller_rc=$?
        exec 6>&- 9>&-

        assert_equal "${_signaller_rc}" "0"
        assert_failure "${_expected_rc}"
        refute_output
        assert_equal "$(mock_mqtt_count)" "3"
        assert_equal "$(mock_mqtt_topic 1)" "${_repo_base}/config"
        assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/stats_state"
        assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
        assert_equal "$(mock_mqtt_topic 3)" "${_repo_base}/stats_state"
        assert_equal "$(mock_mqtt_retain 3)" "1"
        assert_equal "$(mock_mqtt_payload 3)" "{\"state\":\"${_expected_state}\"}"
        if [[ "${_sig}" == "TERM" ]]; then
            assert_stderr --partial "Warning:"
            refute_stderr --partial "ERROR:"
        fi
        run cat "${MOCK_LOG}"
        assert_output --partial "NOTIFY_EXEC:[${_expected_sev}][Restic Stats: primary-infra@myhost]"
    done

    # 3. Parent restic-fleet prune --with-stats reverts both stats_state and prune_state to Idle on SIGTERM (exit 143)
    mock_reset_logs
    run --separate-stderr _run_stats_bin "${FLEET_BIN}" prune \
        REPO_MQTT_ENABLED="true" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        REPO_LOCK_FILE="${CASE_DIR}/prune-stats-143.lock" \
        MOCK_RESTIC_EXIT_STATS=143 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --with-stats
    assert_failure 143
    assert_stderr --partial "Warning:"
    refute_stderr --partial "ERROR:"
    assert_equal "$(mock_mqtt_count)" "6"
    assert_equal "$(mock_mqtt_topic 2)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 2)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 4)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 4)" '{"state":"Running"}'
    assert_equal "$(mock_mqtt_topic 5)" "${_repo_base}/stats_state"
    assert_equal "$(mock_mqtt_payload 5)" '{"state":"Idle"}'
    assert_equal "$(mock_mqtt_topic 6)" "${_repo_base}/prune_state"
    assert_equal "$(mock_mqtt_payload 6)" '{"state":"Idle"}'
}

@test "stats-schedulers: Regression: restic-fleet stats fails fast when readlink -f is unavailable" {
    local _no_readlink="${BATS_TEST_TMPDIR}/no-readlink-bin"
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
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm-version" \
        "${BASH}" "${FLEET_BIN}" stats --help
    assert_failure
    assert_stderr --partial "readlink -f"
}

@test "stats-schedulers: Regression: stats --output=json keeps stdout valid JSON when pre-flight writes to stdout" {
    _setup_stats_case
    local _nm_bin="${CASE_DIR}/nm-stdout-bin"
    mkdir -p "${_nm_bin}"
    write_exec "${_nm_bin}/nm-online" <<'EOF'
#!/usr/bin/env bash
printf 'Connecting...............   30s [online]\n'
exit 0
EOF

    run --separate-stderr _run_stats \
        PATH="${_nm_bin}:${MOCK_BIN}:${PATH}" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        REPO_PREFLIGHT_CMD="printf 'preflight-ready\\n'" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    assert_stderr --partial "Connecting...............   30s [online]"
    assert_stderr --partial "preflight-ready"
    assert_equal "$(jq -er '.total_size' <<<"${output}")" "10737418240"
    assert_equal "$(jq -er '.snapshots_count' <<<"${output}")" "12"
}

@test "stats-schedulers: Verify -v and --verbose emit phase progress on stderr without polluting JSON stdout" {
    _setup_stats_case
    local _nm_bin="${CASE_DIR}/nm-verbose-bin"
    mkdir -p "${_nm_bin}"
    write_exec "${_nm_bin}/nm-online" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

    # 1. Subcommand -v flag
    run --separate-stderr _run_stats \
        PATH="${_nm_bin}:${MOCK_BIN}:${PATH}" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        REPO_PREFLIGHT_CMD="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json \
        -v
    assert_success
    assert_stderr --partial "Running pre-flight checks"
    assert_stderr --partial "nm-online"
    assert_stderr --partial "hooks: running pre-flight command"
    assert_stderr --partial "Running restic stats"
    assert_stderr --partial "Finished stats"
    assert_equal "$(jq -er '.total_size' <<<"${output}")" "10737418240"

    # 2. Leading --verbose flag before subcommand
    run --separate-stderr env \
        PATH="${_nm_bin}:${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        MOCK_LOG="${MOCK_LOG}" \
        MOCK_MQTT_LOG="${MOCK_MQTT_LOG}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${FLEET_BIN}" --verbose stats \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    assert_stderr --partial "Running restic stats"
    assert_stderr --partial "Finished stats"
    assert_equal "$(jq -er '.snapshots_count' <<<"${output}")" "12"
}

@test "stats-schedulers: Verify -q and --quiet silence human output, warnings, and pre-flight noise while preserving JSON and errors" {
    _setup_stats_case
    chmod 0644 "${CASE_CFG}/.env.restic.primary-infra"

    # 1. Human mode with -q after -v emits zero stdout and zero stderr (last flag wins)
    run --separate-stderr _run_stats \
        REPO_PREFLIGHT_CMD="printf 'noisy-preflight\\n'; printf 'noisy-stderr\\n' >&2" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        -v -q
    assert_success
    refute_output
    refute_stderr

    # 2. Explicit --output=json with --quiet preserves JSON stdout while silencing warnings
    run --separate-stderr env \
        PATH="${MOCK_BIN}:${PATH}" \
        RESTIC_FLEET_BIN_PATH="${MOCK_BIN}" \
        MOCK_LOG="${MOCK_LOG}" \
        MOCK_MQTT_LOG="${MOCK_MQTT_LOG}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${FLEET_BIN}" --quiet stats \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output=json
    assert_success
    refute_stderr
    assert_equal "$(jq -er '.total_size' <<<"${output}")" "10737418240"

    # 3. Errors still print to stderr under -q
    run --separate-stderr _run_stats \
        MOCK_RESTIC_EXIT_STATS=2 \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        -q
    assert_failure 2
    assert_stderr --partial "ERROR:"
}

@test "stats-schedulers: Verify verbose stats emits flat [scope] tags for core, slots, mqtt, scheduler, and restic" {
    _setup_stats_case
    local _nm_bin="${CASE_DIR}/nm-scope-bin"
    mkdir -p "${_nm_bin}"
    write_exec "${_nm_bin}/nm-online" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    ln -sf "${MOCK_BIN}/systemctl" "${_nm_bin}/systemctl" 2>/dev/null || true
    cat >>"${CASE_CFG}/.env.restic.primary-infra" <<'EOF'
REPO_MQTT_ENABLED="true"
MQTT_HOST="broker.example.com"
REPO_PREFLIGHT_NM_ONLINE="true"
EOF

    run --separate-stderr _run_stats \
        PATH="${_nm_bin}:${MOCK_BIN}:${PATH}" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --backup-conf-name srv \
        --output=json \
        -v
    assert_success
    assert_stderr --partial "[core] extensions loaded: nm-online, mqtt"
    assert_stderr --partial "[phase::prereq] nm-online: ok"
    assert_stderr --partial "[phase::prereq] mqtt: ok"
    assert_stderr --partial "[phase::setup] mqtt: discovery config ready"
    assert_stderr --partial "[core] extension loaded: scheduler"
    assert_stderr --partial "[gate::host] nm-online: checking (-q)..."
    assert_stderr --partial "[gate::host] nm-online: online ("
    assert_stderr --partial "[mqtt] published homeassistant/device/restic-repo-primary-infra/config (retained,"
    assert_stderr --partial "[mqtt] published homeassistant/device/restic-repo-primary-infra/stats_state (retained, Running)"
    assert_stderr --partial "[scheduler] Querying scheduler next run for srv-primary-infra..."
    assert_stderr --partial "[scheduler] queried next run for srv-primary-infra:"
    assert_stderr --partial "[restic] Running restic stats (raw-data)"
    assert_stderr --partial "[restic] restic stats ok ("
    assert_stderr --partial "[mqtt] published homeassistant/device/restic-repo-primary-infra/stats (retained,"
    assert_stderr --partial "[mqtt] published homeassistant/device/restic-repo-primary-infra/stats_state (retained, Idle)"
    assert_stderr --partial "[core] Finished stats"
    assert_equal "$(jq -er '.total_size' <<<"${output}")" "10737418240"
}

@test "stats-schedulers: Verify exact literal compact JSON contract for 7-field stats stdout and MQTT payload" {
    _setup_stats_case
    local _exp='{"total_size":10737418240,"total_uncompressed_size":15032385536,'
    _exp+='"compression_ratio":1.4,"compression_progress":100,"compression_space_saving":28.57,'
    _exp+='"total_blob_count":4567,"snapshots_count":12}'

    run --separate-stderr _run_stats \
        REPO_MQTT_ENABLED="true" \
        --env-file "${CASE_CFG}/.env.restic.primary-infra" \
        --output json
    assert_success
    refute_stderr
    assert_equal "${output}" "${_exp}"
    assert_equal "$(mock_mqtt_payload 3)" "${_exp}"
}
