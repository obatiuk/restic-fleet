# shellcheck shell=bash
# Summary: Automatic systemd timer next-run discovery
#
# Automatic backup timer discovery and next-run queries for restic-fleet.
#
# Role:
#   Discovers scheduled backup timers matching restic-backup-*@<conf>-<env>.timer
#   across system and user systemd managers and reports the earliest upcoming
#   run time in ISO-8601 UTC. Lazy-loaded by `restic-fleet stats` only when linked to a
#   backup configuration (RESTIC_FLEET_CONF_NAME) so it can publish next_start
#   telemetry to Home Assistant over MQTT.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_SCHEDULER_LOADED so repeated sourcing is a no-op, and
#   self-sources bin/restic-fleet when core helpers are not already loaded.
#
# Compatibility:
#   Selects the parser from the detected host platform with zero configuration:
#   macOS (darwin) emits empty output (launchd has no next-run CLI), Synology
#   DSM uses text list-timers parsing, and Linux uses JSON (--output=json via
#   jq) with automatic fallback to text list-timers on older systemd releases.
#   Hosts without systemctl on PATH emit empty output without error. Avoids
#   local -n namerefs and GNU-only sed/awk extensions.

if [[ -n "${_RESTIC_FLEET_SCHEDULER_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_SCHEDULER_LOADED=1

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    _rf_sched_dir="."
    if [[ "${BASH_SOURCE[0]}" == */* ]]; then
        _rf_sched_dir="${BASH_SOURCE[0]%/*}"
    fi
    _rf_sched_bin="${RESTIC_FLEET_BIN:-}"
    if [[ -z "${_rf_sched_bin}" || ! -f "${_rf_sched_bin}" ]]; then
        if [[ -f "${_rf_sched_dir}/../../bin/restic-fleet" ]]; then
            _rf_sched_bin="${_rf_sched_dir}/../../bin/restic-fleet"
        elif [[ -f "${_rf_sched_dir}/../../../bin/restic-fleet" ]]; then
            _rf_sched_bin="${_rf_sched_dir}/../../../bin/restic-fleet"
        else
            printf 'ERROR: Unable to locate restic-fleet core binary for scheduler extension.\n' >&2
            unset _rf_sched_dir _rf_sched_bin
            return 1
        fi
    fi
    # shellcheck source=/dev/null
    source "${_rf_sched_bin}" || {
        unset _rf_sched_dir _rf_sched_bin
        return 1
    }
    unset _rf_sched_dir _rf_sched_bin
fi

# Print concise configuration help for the scheduler extension.
restic-fleet::scheduler::help() {
    cat <<'EOF'
Extension: scheduler
  Automatic backup timer next-run discovery for "restic-fleet stats".
  Lazy-loaded when linked to a backup configuration; requires zero configuration.

Hooks:
  none (invoked directly by restic-fleet stats)

Requirements:
  systemctl (plus jq on Linux for JSON parsing; falls back to text mode)

Variables:
  none

Platform behavior:
  linux     Queries system and user timers with --output=json (text fallback)
  synology  Queries system and user timers in text list-timers mode
  darwin    Emits empty output (launchd exposes no next-run CLI)

See docs/configuration.md for full details.
EOF
}

# Discover the earliest next scheduled backup run for an instance in ISO-8601 UTC.
# Selects the discovery strategy from the detected host platform:
#   - darwin   Emits nothing (launchd exposes no next-run CLI).
#   - synology Lists all timers across system and user managers in text mode.
#   - linux    Lists all timers across system and user managers with
#              --output=json (falling back to text mode on older systemd).
#   - other    Emits nothing.
# Returns 0 with empty output when systemctl is absent from PATH or no matching
# restic-backup-*@<instance>.timer unit has an upcoming run. Fails only when
# systemctl exists and neither manager call succeeds (or JSON output is corrupt).
# Globals:
#   RESTIC_FLEET_DSM_VERSION_FILE  Used indirectly via common::detect_platform.
# Arguments:
#   $1  Combined backup "<conf>-<env>" instance identifier (required).
# Outputs:
#   Writes a single ISO-8601 UTC timestamp (YYYY-MM-DDTHH:MM:SSZ) to stdout when
#   an upcoming run exists, or nothing otherwise. Diagnostics go to stderr.
# Side effects:
#   Invokes systemctl (and jq or date/gdate) on Linux and Synology hosts when
#   systemctl is available on PATH.
# Returns:
#   0 on success (including darwin, missing systemctl, or no scheduled match).
#   1 on missing instance name or unexpected extra arguments.
#   * Non-zero exit status from systemctl (when both managers fail) or jq.
restic-fleet::scheduler::next-run() {
    local _instance="${1:-}"
    if [[ $# -gt 1 ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::scheduler::next-run: ${2:-}"
        return 1
    fi
    if [[ -z "${_instance}" ]]; then
        restic-fleet::common::err "restic-fleet::scheduler::next-run requires an instance name."
        return 1
    fi

    local _platform
    _platform="$(restic-fleet::common::detect-platform)"
    case "${_platform}" in
        darwin)
            return 0
            ;;
        synology)
            command -v systemctl >/dev/null 2>&1 || return 0
            _scheduler::next_run_text "${_instance}"
            ;;
        linux)
            command -v systemctl >/dev/null 2>&1 || return 0
            _scheduler::next_run_linux "${_instance}"
            ;;
        *)
            return 0
            ;;
    esac
}

# Return 0 when unit token $1 matches restic-backup-<schedule>@<instance>.timer for $2.
_scheduler::matches_backup_timer() {
    local _unit="$1"
    local _instance="$2"
    local _prefix="restic-backup-"
    local _suffix="@${_instance}.timer"
    local _sched

    [[ "${_unit}" == "${_prefix}"*"${_suffix}" ]] || return 1
    _sched="${_unit#"${_prefix}"}"
    _sched="${_sched%"${_suffix}"}"
    [[ -n "${_sched}" && "${_sched}" != *"@"* ]]
}

# Parse a human-readable systemd timer timestamp into ISO-8601 UTC via date or gdate.
_scheduler::parse_datetime_utc() {
    local raw_ts="$1"
    local date_bin utc=""

    for date_bin in date gdate; do
        command -v "${date_bin}" >/dev/null 2>&1 || continue
        if utc="$("${date_bin}" -u -d "${raw_ts}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)" && [[ -n "${utc}" ]]; then
            printf '%s\n' "${utc}"
            return 0
        fi
    done

    return 1
}

# Extract the earliest ISO-8601 UTC run for matching backup timers from text list-timers output.
_scheduler::extract_text_earliest() {
    local _raw_out="$1"
    local _instance="$2"
    [[ -n "${_raw_out}" ]] || return 0

    local LC_ALL=C
    local ts_re='^([A-Za-z]{3}[[:space:]]+)?'
    ts_re+='([0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[0-9]{2}:[0-9]{2}:[0-9]{2}([[:space:]]+[^[:space:]]+)?)'
    ts_re+='([[:space:]]|$)'

    local _line _trimmed _tok _matched _raw_ts _utc _best=""
    local -a _tokens=()
    while IFS= read -r _line; do
        _trimmed="$(restic-fleet::common::trim-ws "${_line}")"
        [[ -n "${_trimmed}" ]] || continue
        case "${_trimmed}" in
            n/a | n/a[[:space:]]* | - | -[[:space:]]*)
                continue
                ;;
        esac

        _tokens=()
        IFS=$' \t\n' read -r -a _tokens <<<"${_trimmed}" || true
        _matched=0
        for _tok in ${_tokens[@]+"${_tokens[@]}"}; do
            if _scheduler::matches_backup_timer "${_tok}" "${_instance}"; then
                _matched=1
                break
            fi
        done
        ((_matched == 1)) || continue

        if [[ "${_trimmed}" =~ ${ts_re} ]]; then
            _raw_ts="${BASH_REMATCH[2]}"
        else
            continue
        fi

        if _utc="$(_scheduler::parse_datetime_utc "${_raw_ts}")" && [[ -n "${_utc}" ]]; then
            if [[ -z "${_best}" || "${_utc}" < "${_best}" ]]; then
                _best="${_utc}"
            fi
        fi
    done <<<"${_raw_out}"

    if [[ -n "${_best}" ]]; then
        printf '%s\n' "${_best}"
    fi
}

# Query system and user managers via text list-timers and print the earliest matching UTC run.
_scheduler::next_run_text() {
    local _instance="$1"
    local _sys_out="" _user_out=""
    local _sys_rc=0 _user_rc=0

    _sys_out="$(systemctl list-timers --all --no-pager --no-legend 2>/dev/null)" || _sys_rc=$?
    _user_out="$(systemctl --user list-timers --all --no-pager --no-legend 2>/dev/null)" || _user_rc=$?

    if [[ "${_sys_rc}" -ne 0 && "${_user_rc}" -ne 0 ]]; then
        restic-fleet::common::err \
            "systemctl list-timers failed (system exit ${_sys_rc}, user exit ${_user_rc})."
        return "${_sys_rc}"
    fi

    local LC_ALL=C
    local _best="" _cand=""
    if [[ "${_sys_rc}" -eq 0 ]]; then
        _cand="$(_scheduler::extract_text_earliest "${_sys_out}" "${_instance}")"
        _best="${_cand}"
    fi
    if [[ "${_user_rc}" -eq 0 ]]; then
        _cand="$(_scheduler::extract_text_earliest "${_user_out}" "${_instance}")"
        if [[ -n "${_cand}" ]] && [[ -z "${_best}" || "${_cand}" < "${_best}" ]]; then
            _best="${_cand}"
        fi
    fi
    if [[ -n "${_best}" ]]; then
        printf '%s\n' "${_best}"
    fi
}

# Extract the earliest ISO-8601 UTC run for matching backup timers from JSON list-timers output.
_scheduler::extract_json_earliest() {
    local _raw_json="$1"
    local _instance="$2"
    local _trimmed
    _trimmed="$(restic-fleet::common::trim-ws "${_raw_json}")"
    [[ -n "${_trimmed}" ]] || return 0

    local _out=""
    local _jq_rc=0
    _out="$(
        jq -r --arg inst "${_instance}" '
            if type != "array" then
                error("systemctl JSON output must be an array")
            else
                ("restic-backup-") as $prefix
                | ("@" + $inst + ".timer") as $suffix
                | ($prefix | length) as $plen
                | ($suffix | length) as $slen
                | [
                    .[]
                    | select(
                        (type == "object")
                        and ((.unit | type) == "string")
                        and (.unit | startswith($prefix))
                        and (.unit | endswith($suffix))
                        and ((.unit | length) > ($plen + $slen))
                        and ((.unit[$plen : ((.unit | length) - $slen)] | contains("@")) | not)
                        and (.next != null)
                        and ((.next | type) == "number")
                        and (.next > 0)
                    )
                    | .next
                ]
                | if length > 0 then (min / 1000000 | floor | strftime("%Y-%m-%dT%H:%M:%SZ")) else empty end
            end
        ' <<<"${_trimmed}" 2>/dev/null
    )" || _jq_rc=$?
    if [[ "${_jq_rc}" -ne 0 ]]; then
        restic-fleet::common::err \
            "Failed to parse systemctl JSON output for instance '${_instance}' (jq exit ${_jq_rc})."
        return "${_jq_rc}"
    fi
    if [[ -n "${_out}" ]]; then
        printf '%s\n' "${_out}"
    fi
}

# Query Linux system and user managers via JSON list-timers, falling back to text when unsupported.
_scheduler::next_run_linux() {
    local _instance="$1"

    if command -v jq >/dev/null 2>&1; then
        local _sys_out="" _user_out=""
        local _sys_rc=0 _user_rc=0
        _sys_out="$(systemctl list-timers --all --output=json --no-pager 2>/dev/null)" || _sys_rc=$?
        _user_out="$(systemctl --user list-timers --all --output=json --no-pager 2>/dev/null)" || _user_rc=$?

        if [[ "${_sys_rc}" -eq 0 || "${_user_rc}" -eq 0 ]]; then
            local LC_ALL=C
            local _best="" _cand=""
            if [[ "${_sys_rc}" -eq 0 ]]; then
                _cand="$(_scheduler::extract_json_earliest "${_sys_out}" "${_instance}")" || return $?
                _best="${_cand}"
            fi
            if [[ "${_user_rc}" -eq 0 ]]; then
                _cand="$(_scheduler::extract_json_earliest "${_user_out}" "${_instance}")" || return $?
                if [[ -n "${_cand}" ]] && [[ -z "${_best}" || "${_cand}" < "${_best}" ]]; then
                    _best="${_cand}"
                fi
            fi
            if [[ -n "${_best}" ]]; then
                printf '%s\n' "${_best}"
            fi
            return 0
        fi
    fi

    _scheduler::next_run_text "${_instance}"
}
