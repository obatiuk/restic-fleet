# shellcheck shell=bash

if [[ -n "${_RESTIC_FLEET_TEST_MOCKS_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_TEST_MOCKS_LOADED=1

MOCK_BIN="${MOCK_BIN:-}"
MOCK_STATE_DIR="${MOCK_STATE_DIR:-}"
MOCK_LOG="${MOCK_LOG:-}"

mock_init() {
    local _base_dir="${1:?mock_init requires a base directory}"
    MOCK_BIN="${_base_dir}/bin"
    MOCK_STATE_DIR="${_base_dir}/state"
    MOCK_LOG="${_base_dir}/calls.log"
    mkdir -p "${MOCK_BIN}" "${MOCK_STATE_DIR}/mqtt"
    : >"${MOCK_LOG}"
    rm -rf "${MOCK_STATE_DIR}/mqtt"
    mkdir -p "${MOCK_STATE_DIR}/mqtt"
    export MOCK_BIN MOCK_STATE_DIR MOCK_LOG
}

mock_reset_logs() {
    local _log_file="${1:-${MOCK_LOG}}"
    local _state_dir="${2:-${MOCK_STATE_DIR}}"
    if [[ -n "${_log_file}" ]]; then
        mkdir -p "$(dirname "${_log_file}")"
        : >"${_log_file}"
    fi
    if [[ -n "${_state_dir}" ]]; then
        rm -rf "${_state_dir}/mqtt"
        mkdir -p "${_state_dir}/mqtt"
    fi
}

_mock_script_header() {
    local _log_file="$1"
    local _state_dir="${2:-}"
    printf '#!%s\n' "${BASH}"
    printf 'set -uo pipefail\n'
    printf '_DEFAULT_MOCK_LOG=%q\n' "${_log_file}"
    if [[ -n "${_state_dir}" ]]; then
        printf '_DEFAULT_MOCK_STATE_DIR=%q\n' "${_state_dir}"
        cat <<'EOF'
_state="${MOCK_STATE_DIR:-${_DEFAULT_MOCK_STATE_DIR}}"
EOF
    fi
    cat <<'EOF'
_log="${MOCK_LOG:-${_DEFAULT_MOCK_LOG}}"
[[ "${_log}" != */* || -d "${_log%/*}" ]] || mkdir -p "${_log%/*}"
EOF
}

# Write a logging executable stub with optional env-driven stdout, stderr, stdin capture, and exit code.
mock_write_stub() {
    local _bin_dir="${MOCK_BIN}"
    local _name=""
    local _log_file="${MOCK_LOG}"
    local _tag=""
    local _exit_var=""
    local _out_var=""
    local _out_file_var=""
    local _err_var=""
    local _stdin_file=""
    local _pre_log_stdin=0
    local _extra_stdin=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --bin)
                _bin_dir="$2"
                shift 2
                ;;
            --name)
                _name="$2"
                shift 2
                ;;
            --log)
                _log_file="$2"
                shift 2
                ;;
            --tag)
                _tag="$2"
                shift 2
                ;;
            --exit-var)
                _exit_var="$2"
                shift 2
                ;;
            --out-var)
                _out_var="$2"
                shift 2
                ;;
            --out-file-var)
                _out_file_var="$2"
                shift 2
                ;;
            --err-var)
                _err_var="$2"
                shift 2
                ;;
            --stdin-file)
                _stdin_file="$2"
                shift 2
                ;;
            --pre-log-stdin)
                _pre_log_stdin=1
                shift
                ;;
            --extra-stdin)
                _extra_stdin=1
                shift
                ;;
            *)
                printf 'mock_write_stub: unknown option: %s\n' "$1" >&2
                return 1
                ;;
        esac
    done

    : "${_name:?mock_write_stub requires --name}"
    if [[ -z "${_tag}" ]]; then
        _tag="${_name^^}"
        _tag="${_tag//-/_}"
    fi
    if ((_pre_log_stdin && _extra_stdin)); then
        printf 'mock_write_stub: cannot combine --pre-log-stdin and --extra-stdin\n' >&2
        return 1
    fi

    mkdir -p "${_bin_dir}"
    {
        _mock_script_header "${_log_file}"
        printf '_MOCK_TAG=%q\n' "${_tag}"
        printf '_MOCK_EXIT_VAR=%q\n' "${_exit_var}"
        printf '_MOCK_OUT_VAR=%q\n' "${_out_var}"
        printf '_MOCK_OUT_FILE_VAR=%q\n' "${_out_file_var}"
        printf '_MOCK_ERR_VAR=%q\n' "${_err_var}"
        printf '_MOCK_STDIN_FILE=%q\n' "${_stdin_file}"
        if ((_pre_log_stdin)); then
            cat
        fi
        cat <<'EOF'
{
    printf '%s:' "${_MOCK_TAG}"
    for _a in "$@"; do
        printf '[%s]' "${_a}"
    done
    printf '\n'
} >>"${_log}"
if [[ -n "${_MOCK_STDIN_FILE}" && ! -t 0 ]]; then
    cat >"${_MOCK_STDIN_FILE}"
fi
if [[ -n "${_MOCK_OUT_FILE_VAR}" && -n "${!_MOCK_OUT_FILE_VAR:-}" && -r "${!_MOCK_OUT_FILE_VAR}" ]]; then
    cat "${!_MOCK_OUT_FILE_VAR}"
elif [[ -n "${_MOCK_OUT_VAR}" && -n "${!_MOCK_OUT_VAR+x}" ]]; then
    printf '%s' "${!_MOCK_OUT_VAR}"
fi
if [[ -n "${_MOCK_ERR_VAR}" && -n "${!_MOCK_ERR_VAR+x}" ]]; then
    printf '%s\n' "${!_MOCK_ERR_VAR}" >&2
fi
EOF
        if ((_extra_stdin)); then
            cat
        fi
        cat <<'EOF'
if [[ -n "${_MOCK_EXIT_VAR}" ]]; then
    exit "${!_MOCK_EXIT_VAR:-0}"
fi
exit 0
EOF
    } >"${_bin_dir}/${_name}"
    chmod 0755 "${_bin_dir}/${_name}"
}

mock_install_restic() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    local _state_dir="${3:-${MOCK_STATE_DIR}}"
    mkdir -p "${_bin_dir}" "${_state_dir}"

    {
        _mock_script_header "${_log_file}" "${_state_dir}"
        cat <<'EOF'
mkdir -p "${_state}"

_subcmd="none"
_want_json=0
_args=("$@")
_i=0
while ((_i < ${#_args[@]})); do
    _arg="${_args[_i]}"
    if [[ "${_arg}" == "--json" ]]; then
        _want_json=1
    fi
    if [[ "${_subcmd}" == "none" ]]; then
        case "${_arg}" in
            --*=*)
                _i=$((_i + 1))
                continue
                ;;
            -r | --repo | --repository-file | -p | --password-file | --password-command | \
                -o | --option | --retry-lock | --cache-dir | --cacert | --tls-client-cert | \
                --limit-upload | --limit-download | --pack-size | --compression | --key-hint | \
                --from-repo | --from-repository-file | --from-password-file | \
                --from-password-command | --from-key-hint | --stuck-request-timeout)
                _i=$((_i + 2))
                continue
                ;;
            -*)
                _i=$((_i + 1))
                continue
                ;;
            *)
                _subcmd="${_arg}"
                ;;
        esac
    fi
    _i=$((_i + 1))
done

{
    printf 'RESTIC(%s|repo=%s|from=%s):' "${_subcmd}" "${RESTIC_REPOSITORY:-}" "${RESTIC_FROM_REPOSITORY:-}"
    for _a in "$@"; do
        printf '[%s]' "${_a}"
    done
    printf '\n'
} >>"${_log}"

_upper="${_subcmd^^}"
_upper="${_upper//-/_}"

_exit_var="MOCK_RESTIC_EXIT_${_upper}"
if [[ -n "${!_exit_var+x}" ]]; then
    _rc="${!_exit_var}"
else
    _rc="${MOCK_RESTIC_EXIT:-0}"
fi

_hook_var="MOCK_RESTIC_ON_${_upper}_CMD"
if [[ -n "${!_hook_var:-}" ]]; then
    bash -c "${!_hook_var}" || true
fi

_err_var="MOCK_RESTIC_STDERR_${_upper}"
if [[ -n "${!_err_var+x}" ]]; then
    printf '%s\n' "${!_err_var}" >&2
elif [[ -n "${MOCK_RESTIC_STDERR:-}" ]]; then
    printf '%s\n' "${MOCK_RESTIC_STDERR}" >&2
fi

_out_var="MOCK_RESTIC_STDOUT_${_upper}"
_out_file_var="MOCK_RESTIC_STDOUT_${_upper}_FILE"
if [[ -n "${!_out_file_var:-}" && -r "${!_out_file_var}" ]]; then
    cat "${!_out_file_var}"
elif [[ -n "${!_out_var+x}" ]]; then
    printf '%s' "${!_out_var}"
    if [[ -n "${!_out_var}" && "${!_out_var}" != *$'\n' ]]; then
        printf '\n'
    fi
elif [[ "${_want_json}" -eq 1 ]] && { [[ "${_rc}" -eq 0 ]] || [[ "${_subcmd}" == "backup" && "${_rc}" -eq 3 ]]; }; then
    case "${_subcmd}" in
        backup)
            printf '%s\n' '{"message_type":"status","percent_done":0.5,"total_files":46,"files_done":23}'
            printf '%s' '{"message_type":"summary","files_new":3,"files_changed":1,"files_unmodified":42,'
            printf '%s' '"dirs_new":1,"dirs_changed":2,"dirs_unmodified":10,"data_blobs":4,"tree_blobs":3,'
            printf '%s' '"data_added":1048576,"data_added_packed":524288,"total_files_processed":46,'
            printf '%s' '"total_bytes_processed":2097152,"total_duration":1.25,'
            printf '%s' '"backup_start":"2026-12-13T01:00:00Z","backup_end":"2026-12-13T01:00:05Z",'
            printf '%s\n' '"snapshot_id":"bbbbbbbb22222222bbbbbbbb22222222bbbbbbbb22222222bbbbbbbb22222222"}'
            ;;
        snapshots)
            printf '%s' '[{"id":"aaaaaaaa11111111aaaaaaaa11111111aaaaaaaa11111111aaaaaaaa11111111",'
            printf '%s' '"short_id":"aaaaaaaa","time":"2026-12-12T01:00:00Z","hostname":"myhost",'
            printf '%s' '"tags":["srv","linux"]},'
            printf '%s' '{"id":"bbbbbbbb22222222bbbbbbbb22222222bbbbbbbb22222222bbbbbbbb22222222",'
            printf '%s' '"short_id":"bbbbbbbb","time":"2026-12-13T01:00:00Z","hostname":"myhost",'
            printf '%s\n' '"tags":["srv","linux"]}]'
            ;;
        stats)
            _is_raw_data=0
            _prev=""
            for _a in "$@"; do
                if [[ "${_a}" == "--mode=raw-data" || ("${_prev}" == "--mode" && "${_a}" == "raw-data") ]]; then
                    _is_raw_data=1
                    break
                fi
                _prev="${_a}"
            done
            if [[ "${_is_raw_data}" -eq 1 ]]; then
                printf '%s' '{"total_size":10737418240,"total_uncompressed_size":15032385536,'
                printf '%s' '"compression_ratio":1.4,"compression_progress":100,"compression_space_saving":28.57,'
                printf '%s\n' '"total_blob_count":4567,"snapshots_count":12}'
            else
                printf '%s\n' '{"total_size":5368709120,"total_file_count":1234,"snapshots_count":1}'
            fi
            ;;
        check)
            printf '%s' '{"message_type":"summary","num_errors":0,"broken_packs":null,'
            printf '%s\n' '"suggest_repair_index":false,"suggest_prune":false}'
            ;;
    esac
fi

exit "${_rc}"
EOF
    } >"${_bin_dir}/restic"
    chmod 0755 "${_bin_dir}/restic"
}

mock_install_mosquitto() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    local _state_dir="${3:-${MOCK_STATE_DIR}}"
    mkdir -p "${_bin_dir}" "${_state_dir}/mqtt"

    {
        _mock_script_header "${_log_file}" "${_state_dir}"
        cat <<'EOF'
_mqtt_dir="${_state}/mqtt"
mkdir -p "${_mqtt_dir}"

_topic=""
_retain=0
_has_msg=0
_msg=""
_from_stdin=0
_null_msg=0
_args=("$@")
_i=0
while ((_i < ${#_args[@]})); do
    _arg="${_args[_i]}"
    case "${_arg}" in
        -t | --topic)
            if ((_i + 1 < ${#_args[@]})); then
                _topic="${_args[_i + 1]}"
                _i=$((_i + 2))
                continue
            fi
            ;;
        --topic=*)
            _topic="${_arg#--topic=}"
            ;;
        -r | --retain)
            _retain=1
            ;;
        -m | --message)
            if ((_i + 1 < ${#_args[@]})); then
                _msg="${_args[_i + 1]}"
                _has_msg=1
                _i=$((_i + 2))
                continue
            fi
            ;;
        --message=*)
            _msg="${_arg#--message=}"
            _has_msg=1
            ;;
        -s | --stdin-file)
            _from_stdin=1
            ;;
        -n | --null-message)
            _null_msg=1
            ;;
    esac
    _i=$((_i + 1))
done

_seq=0
if [[ -f "${_mqtt_dir}/seq" ]]; then
    read -r _seq <"${_mqtt_dir}/seq" || _seq=0
fi
_seq=$((_seq + 1))
printf '%d\n' "${_seq}" >"${_mqtt_dir}/seq"

if [[ "${_has_msg}" -eq 1 ]]; then
    printf '%s' "${_msg}" >"${_mqtt_dir}/${_seq}.payload"
elif [[ "${_null_msg}" -eq 1 ]]; then
    : >"${_mqtt_dir}/${_seq}.payload"
elif [[ "${_from_stdin}" -eq 1 || ! -t 0 ]]; then
    cat >"${_mqtt_dir}/${_seq}.payload"
else
    : >"${_mqtt_dir}/${_seq}.payload"
fi

printf '%s\n' "${_topic}" >"${_mqtt_dir}/${_seq}.topic"
printf '%d\n' "${_retain}" >"${_mqtt_dir}/${_seq}.retain"
{
    for _a in "$@"; do
        printf '[%s]' "${_a}"
    done
    printf '\n'
} >"${_mqtt_dir}/${_seq}.args"
printf '%d\t%d\t%s\n' "${_seq}" "${_retain}" "${_topic}" >>"${_mqtt_dir}/index.tsv"

{
    printf 'MOSQUITTO_PUB(topic=%s|retain=%d|seq=%d):' "${_topic}" "${_retain}" "${_seq}"
    for _a in "$@"; do
        printf '[%s]' "${_a}"
    done
    printf '\n'
} >>"${_log}"

if [[ -n "${MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC:-}" && "${_topic}" == *"${MOCK_MOSQUITTO_PUB_FAIL_ON_TOPIC}"* ]]; then
    exit "${MOCK_MOSQUITTO_PUB_FAIL_EXIT:-1}"
fi
exit "${MOCK_MOSQUITTO_PUB_EXIT:-0}"
EOF
    } >"${_bin_dir}/mosquitto_pub"
    chmod 0755 "${_bin_dir}/mosquitto_pub"

    mock_write_stub \
        --bin "${_bin_dir}" --name mosquitto_sub --log "${_log_file}" --tag MOSQUITTO_SUB \
        --out-file-var MOCK_MOSQUITTO_SUB_PAYLOAD_FILE \
        --out-var MOCK_MOSQUITTO_SUB_PAYLOAD \
        --exit-var MOCK_MOSQUITTO_SUB_EXIT
}

mock_install_timeout() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    mock_write_stub \
        --bin "${_bin_dir}" --name timeout --log "${_log_file}" --tag TIMEOUT --extra-stdin <<'EOF'
if [[ -n "${MOCK_TIMEOUT_EXIT+x}" ]]; then
    exit "${MOCK_TIMEOUT_EXIT}"
fi
while [[ $# -gt 0 ]]; do
    case "$1" in
        -k | --kill-after | -s | --signal)
            shift 2
            ;;
        --kill-after=* | --signal=* | --preserve-status | --foreground | -v | --verbose)
            shift
            ;;
        --)
            shift
            break
            ;;
        *)
            break
            ;;
    esac
done
if [[ $# -gt 0 ]]; then
    shift
fi
if [[ $# -eq 0 ]]; then
    exit 0
fi
exec "$@"
EOF
}

mock_install_notify() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    mock_write_stub \
        --bin "${_bin_dir}" --name notify-send --log "${_log_file}" --tag NOTIFY_SEND \
        --exit-var MOCK_NOTIFY_SEND_EXIT --extra-stdin <<'EOF'
if [[ -n "${MOCK_NOTIFY_SEND_OUT+x}" ]]; then
    printf '%s\n' "${MOCK_NOTIFY_SEND_OUT}"
else
    for _a in "$@"; do
        if [[ "${_a}" == "-p" ]]; then
            printf '101\n'
            break
        fi
    done
fi
EOF
    mock_write_stub \
        --bin "${_bin_dir}" --name synologset1 --log "${_log_file}" --tag SYNOLOGSET1 \
        --exit-var MOCK_SYNOLOGSET1_EXIT
    mock_write_stub \
        --bin "${_bin_dir}" --name synonotify --log "${_log_file}" --tag SYNONOTIFY \
        --exit-var MOCK_SYNONOTIFY_EXIT
}

mock_install_nm_online() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    mock_write_stub \
        --bin "${_bin_dir}" --name nm-online --log "${_log_file}" --tag NM_ONLINE \
        --exit-var MOCK_NM_ONLINE_EXIT
}

mock_install_systemctl() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    mkdir -p "${_bin_dir}"
    {
        _mock_script_header "${_log_file}"
        cat <<'EOF'
{
    printf 'SYSTEMCTL:'
    for _a in "$@"; do
        printf '[%s]' "${_a}"
    done
    printf '\n'
} >>"${_log}"

_is_user=0
_is_json=0
for _a in "$@"; do
    case "${_a}" in
        --user) _is_user=1 ;;
        --output=json) _is_json=1 ;;
    esac
done

if [[ "${_is_json}" -eq 1 && "${MOCK_REJECT_JSON:-0}" == "1" ]]; then
    printf 'Unknown output format json\n' >&2
    exit 1
fi

if [[ "${_is_user}" -eq 1 ]]; then
    if [[ -n "${MOCK_SYSTEMCTL_USER_STDOUT_FILE:-}" && -r "${MOCK_SYSTEMCTL_USER_STDOUT_FILE}" ]]; then
        cat "${MOCK_SYSTEMCTL_USER_STDOUT_FILE}"
    elif [[ -n "${MOCK_SYSTEMCTL_USER_STDOUT+x}" ]]; then
        printf '%s' "${MOCK_SYSTEMCTL_USER_STDOUT}"
    elif [[ -n "${MOCK_SYSTEMCTL_STDOUT_FILE:-}" && -r "${MOCK_SYSTEMCTL_STDOUT_FILE}" ]]; then
        cat "${MOCK_SYSTEMCTL_STDOUT_FILE}"
    elif [[ -n "${MOCK_SYSTEMCTL_STDOUT+x}" ]]; then
        printf '%s' "${MOCK_SYSTEMCTL_STDOUT}"
    fi
    if [[ -n "${MOCK_SYSTEMCTL_USER_STDERR+x}" ]]; then
        printf '%s\n' "${MOCK_SYSTEMCTL_USER_STDERR}" >&2
    fi
    if [[ -n "${MOCK_SYSTEMCTL_USER_EXIT+x}" ]]; then
        exit "${MOCK_SYSTEMCTL_USER_EXIT}"
    fi
else
    if [[ -n "${MOCK_SYSTEMCTL_SYSTEM_STDOUT_FILE:-}" && -r "${MOCK_SYSTEMCTL_SYSTEM_STDOUT_FILE}" ]]; then
        cat "${MOCK_SYSTEMCTL_SYSTEM_STDOUT_FILE}"
    elif [[ -n "${MOCK_SYSTEMCTL_SYSTEM_STDOUT+x}" ]]; then
        printf '%s' "${MOCK_SYSTEMCTL_SYSTEM_STDOUT}"
    elif [[ -n "${MOCK_SYSTEMCTL_STDOUT_FILE:-}" && -r "${MOCK_SYSTEMCTL_STDOUT_FILE}" ]]; then
        cat "${MOCK_SYSTEMCTL_STDOUT_FILE}"
    elif [[ -n "${MOCK_SYSTEMCTL_STDOUT+x}" ]]; then
        printf '%s' "${MOCK_SYSTEMCTL_STDOUT}"
    fi
    if [[ -n "${MOCK_SYSTEMCTL_SYSTEM_STDERR+x}" ]]; then
        printf '%s\n' "${MOCK_SYSTEMCTL_SYSTEM_STDERR}" >&2
    fi
    if [[ -n "${MOCK_SYSTEMCTL_SYSTEM_EXIT+x}" ]]; then
        exit "${MOCK_SYSTEMCTL_SYSTEM_EXIT}"
    fi
fi

exit "${MOCK_SYSTEMCTL_EXIT:-0}"
EOF
    } >"${_bin_dir}/systemctl"
    chmod 0755 "${_bin_dir}/systemctl"
}

mock_install_restic_stats() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    mock_write_stub \
        --bin "${_bin_dir}" --name restic-stats --log "${_log_file}" --tag RESTIC_STATS \
        --out-var MOCK_RESTIC_STATS_STDOUT \
        --err-var MOCK_RESTIC_STATS_STDERR \
        --exit-var MOCK_RESTIC_STATS_EXIT
}

mock_install_wrapper() {
    local _name="${1:?mock_install_wrapper requires a command name}"
    local _bin_dir="${2:-${MOCK_BIN}}"
    local _log_file="${3:-${MOCK_LOG}}"
    mock_write_stub \
        --bin "${_bin_dir}" --name "${_name}" --log "${_log_file}" --tag "WRAPPER(${_name})" --extra-stdin <<'EOF'
while [[ $# -gt 0 ]]; do
    case "$1" in
        --)
            shift
            break
            ;;
        -*)
            shift
            ;;
        *)
            break
            ;;
    esac
done
if [[ $# -eq 0 ]]; then
    exit 0
fi
exec "$@"
EOF
}

mock_install_uname() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    mkdir -p "${_bin_dir}"
    {
        printf '#!%s\n' "${BASH}"
        cat <<'EOF'
set -uo pipefail
if [[ -n "${MOCK_UNAME_EXIT:-}" && "${MOCK_UNAME_EXIT}" -ne 0 ]]; then
    exit "${MOCK_UNAME_EXIT}"
fi
case "${1:-}" in
    -n)
        printf '%s\n' "${MOCK_UNAME_N-myhost.example.com}"
        ;;
    -s | "")
        printf '%s\n' "${MOCK_UNAME_S-Linux}"
        ;;
    *)
        printf '%s\n' "${MOCK_UNAME_OUT-${MOCK_UNAME_S-Linux}}"
        ;;
esac
EOF
    } >"${_bin_dir}/uname"
    chmod 0755 "${_bin_dir}/uname"
}

mock_install_hostname() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    mkdir -p "${_bin_dir}"
    {
        printf '#!%s\n' "${BASH}"
        cat <<'EOF'
set -uo pipefail
if [[ -n "${MOCK_HOSTNAME_EXIT:-}" && "${MOCK_HOSTNAME_EXIT}" -ne 0 ]]; then
    exit "${MOCK_HOSTNAME_EXIT}"
fi
printf '%s\n' "${MOCK_HOSTNAME-myhost.example.com}"
EOF
    } >"${_bin_dir}/hostname"
    chmod 0755 "${_bin_dir}/hostname"
}

mock_install_sw_vers() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    mkdir -p "${_bin_dir}"
    {
        printf '#!%s\n' "${BASH}"
        cat <<'EOF'
set -uo pipefail
if [[ -n "${MOCK_SW_VERS_EXIT:-}" && "${MOCK_SW_VERS_EXIT}" -ne 0 ]]; then
    exit "${MOCK_SW_VERS_EXIT}"
fi
case "${1:-}" in
    -productVersion)
        printf '%s\n' "${MOCK_SW_VERS_VERSION-15.4.1}"
        ;;
    *)
        exit 1
        ;;
esac
EOF
    } >"${_bin_dir}/sw_vers"
    chmod 0755 "${_bin_dir}/sw_vers"
}

mock_install_date() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    mkdir -p "${_bin_dir}"
    {
        printf '#!%s\n' "${BASH}"
        printf '_MOCK_BIN_DIR=%q\n' "${_bin_dir}"
        cat <<'EOF'
set -uo pipefail
if [[ -n "${MOCK_DATE_EXIT:-}" && "${MOCK_DATE_EXIT}" -ne 0 ]]; then
    exit "${MOCK_DATE_EXIT}"
fi
_has_d=0
for _a in "$@"; do
    case "${_a}" in
        -d | -d* | --date | --date=*)
            _has_d=1
            break
            ;;
    esac
done
if [[ "${_has_d}" -eq 0 && -n "${MOCK_DATE_UTC+x}" && -n "${MOCK_DATE_UTC}" ]]; then
    printf '%s\n' "${MOCK_DATE_UTC}"
    exit 0
fi
_clean_path=""
IFS=':' read -r -a _p_entries <<<"${PATH:-}" || true
for _p in ${_p_entries[@]+"${_p_entries[@]}"}; do
    [[ -n "${_p}" ]] || continue
    if [[ "${_p%/}" == "${_MOCK_BIN_DIR%/}" || "${_p%/}/date" -ef "$0" ]]; then
        continue
    fi
    _clean_path="${_clean_path:+${_clean_path}:}${_p}"
done
PATH="${_clean_path}" exec date "$@"
EOF
    } >"${_bin_dir}/date"
    chmod 0755 "${_bin_dir}/date"
}

mock_install_all() {
    local _bin_dir="${1:-${MOCK_BIN}}"
    local _log_file="${2:-${MOCK_LOG}}"
    local _state_dir="${3:-${MOCK_STATE_DIR}}"
    mock_install_uname "${_bin_dir}"
    mock_install_hostname "${_bin_dir}"
    mock_install_sw_vers "${_bin_dir}"
    mock_install_date "${_bin_dir}"
    mock_install_restic "${_bin_dir}" "${_log_file}" "${_state_dir}"
    mock_install_mosquitto "${_bin_dir}" "${_log_file}" "${_state_dir}"
    mock_install_timeout "${_bin_dir}" "${_log_file}"
    mock_install_notify "${_bin_dir}" "${_log_file}"
    mock_install_nm_online "${_bin_dir}" "${_log_file}"
    mock_install_systemctl "${_bin_dir}" "${_log_file}"
    mock_install_restic_stats "${_bin_dir}" "${_log_file}"
}

# Convert a well-formed XML plist file to JSON via xmllint and POSIX awk for test fixtures.
mock_plist_to_json() {
    local plist_path="$1"
    if ! xmllint --nonet --noout "${plist_path}" >/dev/null 2>&1; then
        printf 'ERROR: invalid plist XML: %s\n' "${plist_path}" >&2
        return 1
    fi

    awk '
function xml_unescape(s) {
    gsub(/&lt;/, "<", s)
    gsub(/&gt;/, ">", s)
    gsub(/&quot;/, "\"", s)
    gsub(/&apos;/, "\047", s)
    gsub(/&amp;/, "\\&", s)
    return s
}
function json_str(s) {
    s = xml_unescape(s)
    gsub(/\\/, "\\\\", s)
    gsub(/"/, "\\\"", s)
    gsub(/\r/, "\\r", s)
    gsub(/\n/, "\\n", s)
    gsub(/\t/, "\\t", s)
    return "\"" s "\""
}
function trim(s) {
    sub(/^[ \t\r\n]+/, "", s)
    sub(/[ \t\r\n]+$/, "", s)
    return s
}
function emit_sep() {
    if (depth == 0) return
    if (ctype[depth] == "dict") {
        if (expect_val[depth]) {
            expect_val[depth] = 0
        } else {
            if (count[depth] > 0) printf ","
            count[depth]++
        }
    } else if (ctype[depth] == "array") {
        if (count[depth] > 0) printf ","
        count[depth]++
    }
}
{
    buf = buf $0 "\n"
}
END {
    while (match(buf, /<[^>]+>/)) {
        text = substr(buf, 1, RSTART - 1)
        tag = substr(buf, RSTART, RLENGTH)
        buf = substr(buf, RSTART + RLENGTH)

        if (capture_tag != "" && tag == "</" capture_tag ">") {
            val = trim(val_buf text)
            if (capture_tag == "key") {
                if (count[depth] > 0) printf ","
                count[depth]++
                printf "%s:", json_str(val)
                expect_val[depth] = 1
            } else if (capture_tag == "string") {
                emit_sep()
                printf "%s", json_str(val_buf text)
            } else if (capture_tag == "integer") {
                emit_sep()
                printf "%s", val
            }
            capture_tag = ""
            val_buf = ""
            continue
        }
        if (capture_tag != "") {
            val_buf = val_buf text tag
            continue
        }
        if (tag ~ /^<\?/ || tag ~ /^<!/ || tag ~ /^<plist[ >]/ || tag == "</plist>") {
            continue
        }
        if (tag == "<dict>") {
            emit_sep()
            printf "{"
            depth++
            ctype[depth] = "dict"
            count[depth] = 0
            expect_val[depth] = 0
        } else if (tag == "</dict>") {
            printf "}"
            depth--
        } else if (tag == "<dict/>") {
            emit_sep()
            printf "{}"
        } else if (tag == "<array>") {
            emit_sep()
            printf "["
            depth++
            ctype[depth] = "array"
            count[depth] = 0
        } else if (tag == "</array>") {
            printf "]"
            depth--
        } else if (tag == "<array/>") {
            emit_sep()
            printf "[]"
        } else if (tag == "<true/>") {
            emit_sep()
            printf "true"
        } else if (tag == "<false/>") {
            emit_sep()
            printf "false"
        } else if (tag == "<string/>") {
            emit_sep()
            printf "\"\""
        } else if (tag == "<key>" || tag == "<string>" || tag == "<integer>") {
            capture_tag = substr(tag, 2, length(tag) - 2)
            val_buf = ""
        }
    }
    printf "\n"
}
' "${plist_path}"
}

mock_mqtt_count() {
    local _state_dir="${1:-${MOCK_STATE_DIR}}"
    if [[ -f "${_state_dir}/mqtt/seq" ]]; then
        cat "${_state_dir}/mqtt/seq"
    else
        printf '0\n'
    fi
}

mock_mqtt_topics() {
    local _state_dir="${1:-${MOCK_STATE_DIR}}"
    if [[ -f "${_state_dir}/mqtt/index.tsv" ]]; then
        awk -F '\t' '{ print $3 }' "${_state_dir}/mqtt/index.tsv"
    fi
}

mock_mqtt_topic() {
    local _seq="${1:?mock_mqtt_topic requires sequence number}"
    local _state_dir="${2:-${MOCK_STATE_DIR}}"
    cat "${_state_dir}/mqtt/${_seq}.topic"
}

mock_mqtt_retain() {
    local _seq="${1:?mock_mqtt_retain requires sequence number}"
    local _state_dir="${2:-${MOCK_STATE_DIR}}"
    cat "${_state_dir}/mqtt/${_seq}.retain"
}

mock_mqtt_payload() {
    local _seq="${1:?mock_mqtt_payload requires sequence number}"
    local _state_dir="${2:-${MOCK_STATE_DIR}}"
    cat "${_state_dir}/mqtt/${_seq}.payload"
}
