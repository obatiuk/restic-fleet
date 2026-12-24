# shellcheck shell=bash
#
# systemd scheduler backend for src/lib/commands/units/manage.sh.
#
# Role:
#   Implements the systemd backend interface (restic-fleet::units::systemd::*)
#   for Linux system units (systemd-system), Linux user units (systemd-user),
#   and Synology DSM systemd 219 (systemd-219). Validates manifest settings and
#   job declarations, renders template services, timers, stats units, drop-ins,
#   and custom units via src/lib/commands/units/templates/systemd/*.tmpl, verifies staged output
#   with defense-in-depth checks and systemd-analyze verify, and manages live
#   units through systemctl (or systemctl --user).
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_UNITS_SYSTEMD_LOADED so repeated sourcing is a no-op.
#   Automatically sources src/lib/commands/units/manage.sh if not loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   _DECLARED_TIMERS            Timer units declared by the current manifest.
#   _DECLARED_STATS             restic-stats@<id>.service units triggered when
#                               SCHED_STATS_ENABLED=true.
#   _DECLARED_SERVICES          Concrete or instantiated service units declared
#                               by the current manifest.
#   _DECLARED_TARGETS_COLLECTED Cache flag (0 or 1) for the three arrays above;
#                               reset by apply_defaults and render, lazily
#                               populated by disable_orphan_live, and refreshed
#                               by enable_live, disable_live, status_live, and
#                               uninstall_live.
#
# Manifest settings consumed:
#   SCHED_BACKEND, SCHED_CONFIG_DIR, SCHED_UNIT_DIR, SCHED_FLOCK_BIN, SCHED_FLOCK_FILE,
#   SYSTEMD_UNIT_AFTER, SCHED_EXEC_WRAPPER, SYSTEMD_TIMEOUT, SYSTEMD_219_JITTER_MIN,
#   SYSTEMD_219_JITTER_MAX, SYSTEMD_RANDOMIZED_DELAY, SYSTEMD_UNIT_EXTRA, SYSTEMD_TIMER_UNIT_EXTRA,
#   SYSTEMD_USER_CONDITION_USER, SYSTEMD_SERVICE_EXTRA, SCHED_WORKING_DIR,
#   SYSTEMD_SERVICE_INSTALL, SYSTEMD_RESTART, SYSTEMD_RESTART_SEC,
#   SYSTEMD_START_LIMIT_BURST, SYSTEMD_START_LIMIT_INTERVAL_SEC,
#   SCHED_CACHE_DIR, SCHED_CACHE_ISOLATION, SCHED_CACHE_USER,
#   SCHED_XDG_CACHE_HOME, SYSTEMD_TIMER_PERSISTENT, SYSTEMD_TIMER_ON_BOOT_SEC,
#   SYSTEMD_TIMER_ACCURACY_SEC, SYSTEMD_TIMER_WANTED_BY, SCHED_STATS_ENABLED, SYSTEMD_STATS_WANTED_BY,
#   plus parallel job arrays, _ENV_KEYS/_ENV_VALS, _EXTRA_ARGS_ARR, and
#   _RENDERED_FILES from manage.sh.
#
# Ignored launchd-specific settings:
#   Ignores LAUNCHD_* manifest settings and per-job --label overrides.
#
# Compatibility:
#   Requires Bash 4.1+ (uses declare -A associative arrays and
#   ${arr[@]+"${arr[@]}"} guards for set -u on Bash < 4.4). Avoids GNU-only
#   sed/awk extensions; template rendering uses src/lib/commands/units/render-template.awk and
#   verify-copy path rewriting uses POSIX awk index() loops.
#   Handles systemd 219 constraints (Synology DSM) by rejecting unsupported
#   directives (RandomizedDelaySec=, ExecCondition=, StartLimitIntervalSec=,
#   CacheDirectory*, and active Restart= on Type=oneshot), using TimeoutSec=
#   instead of TimeoutStartSec=, placing StartLimitInterval=/StartLimitBurst=
#   in [Service] rather than [Unit], and emulating jitter via ExecStartPre +
#   shuf when SYSTEMD_219_JITTER_MIN/MAX are configured.

if [[ -n "${_RESTIC_FLEET_UNITS_SYSTEMD_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_UNITS_SYSTEMD_LOADED=1

if [[ -z "${_RESTIC_FLEET_UNITS_MANAGE_LOADED:-}" ]]; then
    _restic_fleet_units_sys_src="${BASH_SOURCE[0]}"
    if [[ "${_restic_fleet_units_sys_src}" == */* ]]; then
        _restic_fleet_units_sys_dir="$(cd -P "${_restic_fleet_units_sys_src%/*}" && pwd -P)"
    else
        _restic_fleet_units_sys_dir="$(pwd -P)"
    fi
    # shellcheck source=/dev/null
    source "${_restic_fleet_units_sys_dir}/manage.sh"
    unset _restic_fleet_units_sys_src _restic_fleet_units_sys_dir
fi

if ! declare -p _DECLARED_TIMERS >/dev/null 2>&1; then _DECLARED_TIMERS=(); fi
if ! declare -p _DECLARED_STATS >/dev/null 2>&1; then _DECLARED_STATS=(); fi
if ! declare -p _DECLARED_SERVICES >/dev/null 2>&1; then _DECLARED_SERVICES=(); fi
if [[ -z "${_DECLARED_TARGETS_COLLECTED+x}" ]]; then _DECLARED_TARGETS_COLLECTED=0; fi

# Trim outer whitespace on each line of $1 and drop blank lines so injected
# unit blocks preserve INI section layout.
_systemd::trim_multiline() {
    local _raw="${1:-}"
    [[ -n "${_raw}" ]] || return 0
    local _out="" _line _trimmed
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _trimmed="$(restic-fleet::common::trim_ws "${_line}")"
        [[ -n "${_trimmed}" ]] || continue
        _out="$(_units_dsl::append_line "${_out}" "${_trimmed}")"
    done <<<"${_raw}"
    printf '%s' "${_out}"
}

# Escape backslashes and double quotes in $1 for systemd double-quoted values,
# and double literal '%' as '%%' only when $2 is "1" (used for cache paths so
# intentional specifiers elsewhere remain active).
_systemd::escape_env_value() {
    local _val="${1:-}"
    _val="${_val//\\/\\\\}"
    _val="${_val//\"/\\\"}"
    if [[ "${2:-0}" == "1" ]]; then
        _val="${_val//%/%%}"
    fi
    printf '%s' "${_val}"
}

# Strict variant escaping backslashes, double quotes, and every literal '%' as '%%'
# so values that must remain literal never undergo systemd specifier expansion.
_systemd::escape_env_value_strict() {
    _systemd::escape_env_value "${1:-}" 1
}

# Return 0 if multiline unit snippet $1 has a line matching anchored ERE $2.
_systemd::has_directive() {
    grep -qE "^[[:space:]]*$2" <<<"$1"
}

# Print the last configured User= value from raw SYSTEMD_SERVICE_EXTRA lines $1,
# matching systemd's last-assignment precedence.
_systemd::extract_service_user() {
    local _raw="${1:-}" _user="" _line _trimmed
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _trimmed="$(restic-fleet::common::trim_ws "${_line}")"
        if [[ "${_trimmed}" =~ ^User[[:space:]]*=(.*)$ ]]; then
            _user="$(restic-fleet::common::trim_ws "${BASH_REMATCH[1]}")"
        fi
    done <<<"${_raw}"
    printf '%s' "${_user}"
}

# Return 0 if raw SYSTEMD_SERVICE_EXTRA $1 assigns environment variable $2 in an
# unquoted, quoted, or multi-assignment Environment= line.
_systemd::has_service_extra_env_var() {
    grep -qE "^[[:space:]]*Environment[[:space:]]*=([[:space:]\"']*|.*[[:space:]\"'])$2=" <<<"${1:-}"
}

# Build an escaped RESTIC_CACHE_DIR value for mode $1 ("template" or "custom" $2),
# escaping literal '%' in paths while keeping intentional %u and %i specifiers
# unescaped for per-instance expansion.
_systemd::build_cache_dir_value() {
    local _mode="$1" _custom_name="${2:-}"
    local _path
    _path="$(_systemd::escape_env_value "${SCHED_CACHE_DIR}" 1)"

    if [[ "${_CACHE_ISOLATION_EFFECTIVE}" == "user" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env" ]]; then
        if [[ "${_CACHE_USER_EFFECTIVE}" == "%u" ]]; then
            _path="${_path}/%u"
        else
            _path="${_path}/$(_systemd::escape_env_value "${_CACHE_USER_EFFECTIVE}" 1)"
        fi
    fi

    if [[ "${_CACHE_ISOLATION_EFFECTIVE}" == "env" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env" ]]; then
        if [[ "${_mode}" == "template" ]]; then
            _path="${_path}/%i"
        else
            _path="${_path}/$(_systemd::escape_env_value "${_custom_name}" 1)"
        fi
    fi

    printf '%s' "${_path}"
}

# Render Environment="..." lines for mode $1 ("template" or "custom" $2, optional
# --cache-dir $3): auto-inject XDG_CACHE_HOME and RESTIC_CACHE_DIR when absent
# from SCHED_ENVIRONMENT, then emit SCHED_ENVIRONMENT entries (with $3
# overriding RESTIC_CACHE_DIR on custom units).
_systemd::build_service_env() {
    local _mode="$1" _custom_name="${2:-}" _job_cache_dir="${3:-}"
    local _out="" _cache_val _i

    if [[ -n "${SCHED_XDG_CACHE_HOME}" ]] && ! _units_dsl::has_service_env_key "XDG_CACHE_HOME"; then
        _cache_val="$(_systemd::escape_env_value "${SCHED_XDG_CACHE_HOME}" 1)"
        _out="$(_units_dsl::append_line "${_out}" "Environment=\"XDG_CACHE_HOME=${_cache_val}\"")"
    fi

    if ! _units_dsl::has_service_env_key "RESTIC_CACHE_DIR"; then
        if [[ -n "${_job_cache_dir}" ]]; then
            _cache_val="$(_systemd::escape_env_value "${_job_cache_dir}" 1)"
            _out="$(_units_dsl::append_line "${_out}" "Environment=\"RESTIC_CACHE_DIR=${_cache_val}\"")"
        elif [[ -n "${SCHED_CACHE_DIR}" ]]; then
            _cache_val="$(_systemd::build_cache_dir_value "${_mode}" "${_custom_name}")"
            _out="$(_units_dsl::append_line "${_out}" "Environment=\"RESTIC_CACHE_DIR=${_cache_val}\"")"
        fi
    fi

    for ((_i = 0; _i < ${#_ENV_KEYS[@]}; _i++)); do
        if [[ "${_ENV_KEYS[_i]}" == "RESTIC_CACHE_DIR" && -n "${_job_cache_dir}" ]]; then
            _cache_val="$(_systemd::escape_env_value "${_job_cache_dir}" 1)"
            _out="$(_units_dsl::append_line "${_out}" "Environment=\"RESTIC_CACHE_DIR=${_cache_val}\"")"
        else
            _out="$(
                _units_dsl::append_line "${_out}" \
                    "Environment=\"${_ENV_KEYS[_i]}=$(_systemd::escape_env_value "${_ENV_VALS[_i]}")\""
            )"
        fi
    done
    printf '%s' "${_out}"
}

# Quote ExecStart argument token $1 in escaped double quotes when it contains
# whitespace, quotes, or backslashes; print plain tokens verbatim.
_systemd::format_arg() {
    local _arg="$1"
    if [[ "${_arg}" =~ [[:space:]\"\'\\] ]]; then
        printf '"%s"' "$(_systemd::escape_env_value "${_arg}")"
    else
        printf '%s' "${_arg}"
    fi
}

# Serialize _EXTRA_ARGS_ARR into a leading-space-prefixed ExecStart fragment.
_systemd::format_extra_args() {
    local _out="" _arg
    for _arg in ${_EXTRA_ARGS_ARR[@]+"${_EXTRA_ARGS_ARR[@]}"}; do
        _out="${_out} $(_systemd::format_arg "${_arg}")"
    done
    printf '%s' "${_out}"
}

# Render [Timer] directives from ($1=RandomizedDelaySec, $2=Persistent,
# $3=OnBootSec, $4=AccuracySec), omitting RandomizedDelaySec= on systemd-219.
_systemd::build_timer_extra() {
    local _rand="$1" _pers="$2" _boot="$3" _acc="$4"
    local _out=""
    if [[ "${SCHED_BACKEND}" != "systemd-219" && -n "${_rand}" ]]; then
        _out="$(_units_dsl::append_line "${_out}" "RandomizedDelaySec=${_rand}")"
    fi
    if [[ -n "${_pers}" ]]; then
        _out="$(_units_dsl::append_line "${_out}" "Persistent=${_pers}")"
    fi
    if [[ -n "${_boot}" ]]; then
        _out="$(_units_dsl::append_line "${_out}" "OnBootSec=${_boot}")"
    fi
    if [[ -n "${_acc}" ]]; then
        _out="$(_units_dsl::append_line "${_out}" "AccuracySec=${_acc}")"
    fi
    printf '%s' "${_out}"
}

# Normalize [Unit] extra block $1 and append ConditionUser=!root on
# systemd-user when SYSTEMD_USER_CONDITION_USER=true and ConditionUser= is absent.
_systemd::build_unit_extra() {
    local _out
    _out="$(_systemd::trim_multiline "$1")"
    if [[ "${SCHED_BACKEND}" == "systemd-user" && "${SYSTEMD_USER_CONDITION_USER}" == "true" ]]; then
        if ! _systemd::has_directive "${_out}" "ConditionUser="; then
            _out="$(_units_dsl::append_line "${_out}" "ConditionUser=!root")"
        fi
    fi
    printf '%s' "${_out}"
}

# Validate setting $1 value $2 against systemd.time(7) syntax, rejecting
# 'infinity' unless mode $3 is 'allow_infinity'.
_systemd::validate_timespan() {
    local _name="$1" _val="$2" _mode="${3:-finite}"
    if [[ -z "${_val}" || "${_val}" == *$'\n'* ]]; then
        restic-fleet::common::err "${_name} must be a valid systemd time span (got '${_val}')."
        return 1
    fi
    if [[ "${_val}" == "infinity" ]]; then
        if [[ "${_mode}" == "allow_infinity" ]]; then
            return 0
        fi
        restic-fleet::common::err "${_name} does not accept 'infinity' (specify a finite systemd time span)."
        return 1
    fi

    local _num='[0-9]+(\.[0-9]+)?'
    local _unit='(usec|us|msec|ms|seconds|second|sec|s|minutes|minute|min|m'
    _unit+='|hours|hour|hr|h|days|day|d|weeks|week|w|months|month|M|years|year|y)'
    local _plain_re="^${_num}$"
    local _span_re="^${_num}[ ]*${_unit}([ ]*${_num}[ ]*${_unit})*$"
    if [[ "${_val}" =~ ${_plain_re} || "${_val}" =~ ${_span_re} ]]; then
        return 0
    fi
    restic-fleet::common::err "${_name} must be a valid systemd time span (got '${_val}')."
    return 1
}

# Return 0 if unit snippet or file content $1 sets Restart= to a non-empty
# value other than 'no'.
_systemd::has_active_restart_directive() {
    local _raw="${1:-}" _line _trimmed _val
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _trimmed="$(restic-fleet::common::trim_ws "${_line}")"
        if [[ "${_trimmed}" =~ ^Restart[[:space:]]*=(.*)$ ]]; then
            _val="$(restic-fleet::common::trim_ws "${BASH_REMATCH[1]}")"
            if [[ -n "${_val}" && "${_val}" != "no" ]]; then
                return 0
            fi
        fi
    done <<<"${_raw}"
    return 1
}

# Return 0 if rendered unit file $1 defines StartLimitBurst=,
# StartLimitInterval=, or StartLimitIntervalSec= inside its [Unit] section.
_systemd::has_unit_section_start_limit() {
    local _path="$1" _in_unit=0 _line _trimmed
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _trimmed="$(restic-fleet::common::trim_ws "${_line}")"
        case "${_trimmed}" in
            \[Unit\]) _in_unit=1 ;;
            \[*\]) _in_unit=0 ;;
            *)
                if ((_in_unit == 1)) &&
                    [[ "${_trimmed}" =~ ^StartLimit(Burst|Interval|IntervalSec)[[:space:]]*= ]]; then
                    return 0
                fi
                ;;
        esac
    done <"${_path}"
    return 1
}

# Build the service [Unit] extra block from $1, appending StartLimit*
# directives on non-219 backends (systemd-219 places them in [Service]).
_systemd::build_service_unit_extra() {
    local _out
    _out="$(_systemd::build_unit_extra "$1")"
    if [[ "${SCHED_BACKEND}" != "systemd-219" ]]; then
        if [[ -n "${SYSTEMD_START_LIMIT_INTERVAL_SEC}" ]]; then
            _out="$(_units_dsl::append_line "${_out}" "StartLimitIntervalSec=${SYSTEMD_START_LIMIT_INTERVAL_SEC}")"
        fi
        if [[ -n "${SYSTEMD_START_LIMIT_BURST}" ]]; then
            _out="$(_units_dsl::append_line "${_out}" "StartLimitBurst=${SYSTEMD_START_LIMIT_BURST}")"
        fi
    fi
    printf '%s' "${_out}"
}

# Build the trailing [Service] block from SYSTEMD_RESTART*, systemd-219
# StartLimitInterval=/StartLimitBurst=, and normalized SYSTEMD_SERVICE_EXTRA $1.
_systemd::build_service_extra() {
    local _out="" _trimmed_extra
    if [[ -n "${SYSTEMD_RESTART}" ]]; then
        _out="$(_units_dsl::append_line "${_out}" "Restart=${SYSTEMD_RESTART}")"
    fi
    if [[ -n "${SYSTEMD_RESTART_SEC}" ]]; then
        _out="$(_units_dsl::append_line "${_out}" "RestartSec=${SYSTEMD_RESTART_SEC}")"
    fi
    if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
        if [[ -n "${SYSTEMD_START_LIMIT_INTERVAL_SEC}" ]]; then
            _out="$(_units_dsl::append_line "${_out}" "StartLimitInterval=${SYSTEMD_START_LIMIT_INTERVAL_SEC}")"
        fi
        if [[ -n "${SYSTEMD_START_LIMIT_BURST}" ]]; then
            _out="$(_units_dsl::append_line "${_out}" "StartLimitBurst=${SYSTEMD_START_LIMIT_BURST}")"
        fi
    fi
    _trimmed_extra="$(_systemd::trim_multiline "$1")"
    _units_dsl::append_line "${_out}" "${_trimmed_extra}"
}

# Build the trailing-space-terminated ExecStart prefix from SCHED_EXEC_WRAPPER
# and (when $1 is 'true' and SCHED_FLOCK_FILE is set) SCHED_FLOCK_BIN/FILE.
_systemd::build_exec_prefix() {
    local _use_flock="$1" _prefix=""
    if [[ -n "${SCHED_EXEC_WRAPPER}" ]]; then
        _prefix="${SCHED_EXEC_WRAPPER} "
    fi
    if [[ "${_use_flock}" == "true" && -n "${SCHED_FLOCK_FILE}" ]]; then
        _prefix="${_prefix}$(_systemd::format_arg "${SCHED_FLOCK_BIN//%/%%}")"
        _prefix+=" $(_systemd::format_arg "${SCHED_FLOCK_FILE//%/%%}") "
    fi
    printf '%s' "${_prefix}"
}

# Emit TimeoutSec=$1 on systemd-219 or TimeoutStartSec=$1 on newer backends
# when timeout $1 is non-empty.
_systemd::build_timeout_line() {
    local _timeout="$1"
    [[ -n "${_timeout}" ]] || return 0
    if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
        printf 'TimeoutSec=%s' "${_timeout}"
    else
        printf 'TimeoutStartSec=%s' "${_timeout}"
    fi
}

# Write [Service] drop-in body $2 to "$1/10-restic-fleet.conf" (mode 0644).
_systemd::write_dropin() {
    local _dir="$1" _body="$2"
    mkdir -p "${_dir}"
    printf '[Service]\n%s\n' "${_body}" >"${_dir}/10-restic-fleet.conf"
    chmod 0644 "${_dir}/10-restic-fleet.conf"
}

# Copy staged units from $1 to scratch dir $2 for systemd-analyze verify,
# rewriting "${_BIN_DIR}/restic-fleet" literally via POSIX awk ENVIRON/index()
# to DESTDIR or in-tree binaries when live binaries are not yet installed.
_systemd::prepare_verify_copy() {
    local _stage="$1" _vdir="$2"
    mkdir -p "${_vdir}"

    local _staged_bin_dir _verify_bin_dir=""
    _staged_bin_dir="$(_units_dsl::prepend_destdir "${_BIN_DIR}")"
    if [[ -n "${_DESTDIR}" && -d "${_staged_bin_dir}" ]]; then
        _verify_bin_dir="${_staged_bin_dir}"
    elif [[ ! -x "${_BIN_DIR}/restic-fleet" && -x "${_UNITS_DIR}/../../../bin/restic-fleet" ]]; then
        _verify_bin_dir="$(cd -P "${_UNITS_DIR}/../../../bin" && pwd -P)"
    fi

    local _rel _src _dst
    for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
        _src="${_stage}/${_rel}"
        _dst="${_vdir}/${_rel}"
        mkdir -p "$(dirname "${_dst}")"
        if [[ -n "${_verify_bin_dir}" ]]; then
            _FROM_BIN="${_BIN_DIR}/restic-fleet" _TO_BIN="${_verify_bin_dir}/restic-fleet" \
                awk '{
                    from = ENVIRON["_FROM_BIN"]
                    to = ENVIRON["_TO_BIN"]
                    line = $0
                    out = ""
                    while ((idx = index(line, from)) > 0) {
                        out = out substr(line, 1, idx - 1) to
                        line = substr(line, idx + length(from))
                    }
                    print out line
                }' "${_src}" >"${_dst}"
        else
            cp "${_src}" "${_dst}"
        fi
        chmod 0644 "${_dst}"
    done
}

# Run systemctl (adding --user on systemd-user) with all given arguments.
_systemd::systemctl_run() {
    if [[ "${SCHED_BACKEND}" == "systemd-user" ]]; then
        systemctl --user "$@"
    else
        systemctl "$@"
    fi
}

# Rebuild deduplicated _DECLARED_TIMERS, _DECLARED_STATS, and
# _DECLARED_SERVICES from loaded jobs and set _DECLARED_TARGETS_COLLECTED=1.
_systemd::collect_declared_targets() {
    _DECLARED_TIMERS=()
    _DECLARED_STATS=()
    _DECLARED_SERVICES=()
    local -A _seen_stats=() _seen_services=()
    local _i _type _sc _id _svc

    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        _type="${_JOB_TYPE[_i]}"
        _sc="${_JOB_SCHEDULE[_i]}"
        _id="${_JOB_ID[_i]}"
        if [[ "${_type}" == "custom" ]]; then
            _DECLARED_TIMERS+=("${_id}.timer")
            _svc="${_id}.service"
        else
            _DECLARED_TIMERS+=("restic-${_type}-${_sc}@${_id}.timer")
            _svc="restic-${_type}@${_id}.service"
            if [[ "${_type}" == "backup" && "${SCHED_STATS_ENABLED}" == "true" &&
                -z "${_seen_stats[${_id}]:-}" ]]; then
                _seen_stats["${_id}"]=1
                _DECLARED_STATS+=("restic-stats@${_id}.service")
            fi
        fi
        if [[ -z "${_seen_services[${_svc}]:-}" ]]; then
            _seen_services["${_svc}"]=1
            _DECLARED_SERVICES+=("${_svc}")
        fi
    done
    _DECLARED_TARGETS_COLLECTED=1
}

# Return 0 if concrete unit $1 belongs to _DECLARED_TIMERS, _DECLARED_STATS,
# or _DECLARED_SERVICES (preventing orphan drop-in pruning from disabling it).
_systemd::is_declared_unit() {
    local _unit="$1" _cand
    for _cand in \
        ${_DECLARED_TIMERS[@]+"${_DECLARED_TIMERS[@]}"} \
        ${_DECLARED_STATS[@]+"${_DECLARED_STATS[@]}"} \
        ${_DECLARED_SERVICES[@]+"${_DECLARED_SERVICES[@]}"}; do
        if [[ "${_cand}" == "${_unit}" ]]; then
            return 0
        fi
    done
    return 1
}

# Best-effort "systemctl disable --now" for removed relative unit or drop-in
# path $1, skipping bare *@.* templates.
_systemd::disable_rel_live() {
    local _rel="$1"
    case "${_rel}" in
        *@.*) return 0 ;;
        *.timer.d/* | *.service.d/*)
            _systemd::systemctl_run disable --now "${_rel%%.d/*}" 2>/dev/null || true
            ;;
        *.timer | *.service)
            _systemd::systemctl_run disable --now "${_rel}" 2>/dev/null || true
            ;;
    esac
}

# Apply systemd backend defaults and validate global manifest directives.
# Resets _DECLARED_TARGETS_COLLECTED=0 so any subsequent orphan check recomputes
# declared targets after reloading state. Sets default SCHED_UNIT_DIR
# (/etc/systemd/system for systemd-219/systemd-system, or
# "${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user" for systemd-user),
# SCHED_FLOCK_BIN (/usr/bin/flock), and SYSTEMD_UNIT_AFTER (network-online.target on
# system backends, empty on systemd-user). Validates boolean settings, cache
# isolation (inferring _CACHE_USER_EFFECTIVE from SCHED_CACHE_USER, %u on
# systemd-user, the last User= line in SYSTEMD_SERVICE_EXTRA, or root), duplicate cache
# Environment= entries in SYSTEMD_SERVICE_EXTRA, jitter bounds, Type=oneshot restart
# policies, StartLimit* settings, and systemd-219-incompatible directives as
# pre-render validation (validate_staged performs a second post-render scan).
# Globals:
#   _DECLARED_TARGETS_COLLECTED, SCHED_BACKEND, SCHED_UNIT_DIR, XDG_CONFIG_HOME,
#   HOME, SCHED_FLOCK_BIN, SYSTEMD_UNIT_AFTER, SYSTEMD_USER_CONDITION_USER, SYSTEMD_TIMER_PERSISTENT,
#   SCHED_CACHE_DIR, SCHED_CACHE_USER, SCHED_XDG_CACHE_HOME,
#   SYSTEMD_SERVICE_EXTRA, SYSTEMD_UNIT_EXTRA, SYSTEMD_TIMER_UNIT_EXTRA, SYSTEMD_219_JITTER_MIN,
#   SYSTEMD_219_JITTER_MAX, SYSTEMD_RANDOMIZED_DELAY, SYSTEMD_RESTART,
#   SYSTEMD_RESTART_SEC, SYSTEMD_START_LIMIT_BURST,
#   SYSTEMD_START_LIMIT_INTERVAL_SEC, _CACHE_ISOLATION_EFFECTIVE,
#   _CACHE_USER_EFFECTIVE.
# Outputs:
#   Writes actionable error messages to stderr on invalid or incompatible
#   settings.
# Returns:
#   0 on success, 1 on validation failure.
restic-fleet::units::systemd::apply_defaults() {
    _DECLARED_TARGETS_COLLECTED=0
    if [[ -z "${SCHED_UNIT_DIR:-}" ]]; then
        case "${SCHED_BACKEND}" in
            systemd-219 | systemd-system) SCHED_UNIT_DIR="/etc/systemd/system" ;;
            systemd-user)
                if [[ -z "${XDG_CONFIG_HOME:-}" && -z "${HOME:-}" ]]; then
                    restic-fleet::common::err "HOME (or SCHED_UNIT_DIR) must be set for systemd-user."
                    return 1
                fi
                SCHED_UNIT_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
                ;;
        esac
    fi
    if [[ "${_BIN_DIR:-}" == *[[:space:]]* ]]; then
        restic-fleet::common::err \
            "Install prefix (--prefix) cannot contain whitespace for ${SCHED_BACKEND}: ${_PREFIX:-${_BIN_DIR}}"
        return 1
    fi
    SCHED_FLOCK_BIN="${SCHED_FLOCK_BIN:-/usr/bin/flock}"
    if [[ -z "${SYSTEMD_UNIT_AFTER+x}" ]]; then
        case "${SCHED_BACKEND}" in
            systemd-219 | systemd-system) SYSTEMD_UNIT_AFTER="network-online.target" ;;
            *) SYSTEMD_UNIT_AFTER="" ;;
        esac
    fi

    _units_dsl::validate_bool "SYSTEMD_USER_CONDITION_USER" "${SYSTEMD_USER_CONDITION_USER}" || return 1
    if [[ -n "${SYSTEMD_TIMER_PERSISTENT}" ]]; then
        _units_dsl::validate_bool "SYSTEMD_TIMER_PERSISTENT" "${SYSTEMD_TIMER_PERSISTENT}" || return 1
    fi

    _units_dsl::apply_cache_config_common || return 1
    if [[ -n "${SCHED_CACHE_DIR}" &&
        ("${_CACHE_ISOLATION_EFFECTIVE}" == "user" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env") ]]; then
        if [[ -n "${SCHED_CACHE_USER}" ]]; then
            _CACHE_USER_EFFECTIVE="${SCHED_CACHE_USER}"
        elif [[ "${SCHED_BACKEND}" == "systemd-user" ]]; then
            _CACHE_USER_EFFECTIVE="%u"
        else
            local _svc_user
            _svc_user="$(_systemd::extract_service_user "${SYSTEMD_SERVICE_EXTRA}")"
            if [[ -n "${_svc_user}" ]]; then
                _units_dsl::validate_cache_user "SYSTEMD_SERVICE_EXTRA User=" "${_svc_user}" || return 1
                _CACHE_USER_EFFECTIVE="${_svc_user}"
            else
                _CACHE_USER_EFFECTIVE="root"
            fi
        fi
    fi

    if [[ -n "${SCHED_CACHE_DIR}" ]] &&
        _systemd::has_service_extra_env_var "${SYSTEMD_SERVICE_EXTRA}" "RESTIC_CACHE_DIR"; then
        restic-fleet::common::err \
            "Duplicate RESTIC_CACHE_DIR directive: use SCHED_ENVIRONMENT" \
            "(instead of Environment= in SYSTEMD_SERVICE_EXTRA) to override SCHED_CACHE_DIR."
        return 1
    fi
    if [[ -n "${SCHED_XDG_CACHE_HOME}" ]] &&
        _systemd::has_service_extra_env_var "${SYSTEMD_SERVICE_EXTRA}" "XDG_CACHE_HOME"; then
        restic-fleet::common::err \
            "Duplicate XDG_CACHE_HOME directive: use SCHED_ENVIRONMENT" \
            "(instead of Environment= in SYSTEMD_SERVICE_EXTRA) to override SCHED_XDG_CACHE_HOME."
        return 1
    fi

    if [[ -n "${SYSTEMD_219_JITTER_MIN}" || -n "${SYSTEMD_219_JITTER_MAX}" ]]; then
        if [[ ! "${SYSTEMD_219_JITTER_MIN}" =~ ^[0-9]+$ || ! "${SYSTEMD_219_JITTER_MAX}" =~ ^[0-9]+$ ]]; then
            restic-fleet::common::err \
                "SYSTEMD_219_JITTER_MIN and SYSTEMD_219_JITTER_MAX must both be non-negative integers."
            return 1
        fi
        SYSTEMD_219_JITTER_MIN=$((10#${SYSTEMD_219_JITTER_MIN}))
        SYSTEMD_219_JITTER_MAX=$((10#${SYSTEMD_219_JITTER_MAX}))
        if ((SYSTEMD_219_JITTER_MIN > SYSTEMD_219_JITTER_MAX)); then
            restic-fleet::common::err \
                "SYSTEMD_219_JITTER_MIN (${SYSTEMD_219_JITTER_MIN}) cannot exceed" \
                "SYSTEMD_219_JITTER_MAX (${SYSTEMD_219_JITTER_MAX})."
            return 1
        fi
    fi

    if [[ -n "${SYSTEMD_RESTART}" ]]; then
        case "${SYSTEMD_RESTART}" in
            no) ;;
            on-failure | on-abnormal | on-abort | on-watchdog)
                if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
                    restic-fleet::common::err \
                        "systemd-219 does not support SYSTEMD_RESTART='${SYSTEMD_RESTART}'" \
                        "on Type=oneshot services (requires systemd 244+)."
                    return 1
                fi
                ;;
            always | on-success)
                restic-fleet::common::err \
                    "SYSTEMD_RESTART='${SYSTEMD_RESTART}' is not allowed for Type=oneshot services" \
                    "(use on-failure, on-abnormal, on-abort, on-watchdog, or no)."
                return 1
                ;;
            *)
                restic-fleet::common::err \
                    "SYSTEMD_RESTART must be one of 'no', 'on-failure', 'on-abnormal', 'on-abort', or 'on-watchdog'" \
                    "(got '${SYSTEMD_RESTART}')."
                return 1
                ;;
        esac
        if _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'Restart[[:space:]]*='; then
            restic-fleet::common::err \
                "Duplicate Restart= directive: set SYSTEMD_RESTART without also defining" \
                "Restart= in SYSTEMD_SERVICE_EXTRA."
            return 1
        fi
    fi

    if [[ -n "${SYSTEMD_RESTART_SEC}" ]]; then
        if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
            restic-fleet::common::err \
                "systemd-219 does not support SYSTEMD_RESTART_SEC on Type=oneshot services (requires systemd 244+)."
            return 1
        fi
        if [[ -z "${SYSTEMD_RESTART}" || "${SYSTEMD_RESTART}" == "no" ]]; then
            restic-fleet::common::err \
                "SYSTEMD_RESTART_SEC requires an active SYSTEMD_RESTART policy" \
                "(for example SYSTEMD_RESTART='on-failure')."
            return 1
        fi
        _systemd::validate_timespan "SYSTEMD_RESTART_SEC" "${SYSTEMD_RESTART_SEC}" "finite" || return 1
        if _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'RestartSec[[:space:]]*='; then
            restic-fleet::common::err \
                "Duplicate RestartSec= directive: set SYSTEMD_RESTART_SEC without also defining" \
                "RestartSec= in SYSTEMD_SERVICE_EXTRA."
            return 1
        fi
    fi

    if [[ -n "${SYSTEMD_START_LIMIT_BURST}" ]]; then
        if [[ "${SYSTEMD_START_LIMIT_BURST}" == *$'\n'* || ! "${SYSTEMD_START_LIMIT_BURST}" =~ ^[0-9]+$ ]]; then
            restic-fleet::common::err \
                "SYSTEMD_START_LIMIT_BURST must be a non-negative integer (got '${SYSTEMD_START_LIMIT_BURST}')."
            return 1
        fi
        if _systemd::has_directive "${SYSTEMD_UNIT_EXTRA}" 'StartLimitBurst[[:space:]]*=' ||
            _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'StartLimitBurst[[:space:]]*='; then
            restic-fleet::common::err \
                "Duplicate StartLimitBurst= directive: set SYSTEMD_START_LIMIT_BURST without also defining" \
                "StartLimitBurst= in SYSTEMD_UNIT_EXTRA or SYSTEMD_SERVICE_EXTRA."
            return 1
        fi
    fi

    if [[ -n "${SYSTEMD_START_LIMIT_INTERVAL_SEC}" ]]; then
        if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
            if [[ "${SYSTEMD_START_LIMIT_INTERVAL_SEC}" == "infinity" ]]; then
                restic-fleet::common::err \
                    "systemd-219 does not support SYSTEMD_START_LIMIT_INTERVAL_SEC='infinity'" \
                    "(use a finite duration or '0')."
                return 1
            fi
            _systemd::validate_timespan \
                "SYSTEMD_START_LIMIT_INTERVAL_SEC" "${SYSTEMD_START_LIMIT_INTERVAL_SEC}" "finite" || return 1
        else
            _systemd::validate_timespan \
                "SYSTEMD_START_LIMIT_INTERVAL_SEC" "${SYSTEMD_START_LIMIT_INTERVAL_SEC}" "allow_infinity" || return 1
        fi
        if _systemd::has_directive "${SYSTEMD_UNIT_EXTRA}" 'StartLimitInterval(Sec)?[[:space:]]*=' ||
            _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'StartLimitInterval(Sec)?[[:space:]]*='; then
            restic-fleet::common::err \
                "Duplicate StartLimitInterval* directive: set SYSTEMD_START_LIMIT_INTERVAL_SEC without also" \
                "defining StartLimitInterval= or StartLimitIntervalSec= in SYSTEMD_UNIT_EXTRA or SYSTEMD_SERVICE_EXTRA."
            return 1
        fi
    fi

    # Guard against directives unsupported by Synology DSM systemd 219.
    if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
        if [[ -n "${SYSTEMD_RANDOMIZED_DELAY}" ]]; then
            restic-fleet::common::err \
                "systemd-219 does not support SYSTEMD_RANDOMIZED_DELAY" \
                "(use SYSTEMD_219_JITTER_MIN / SYSTEMD_219_JITTER_MAX)."
            return 1
        fi
        if _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'ExecCondition='; then
            restic-fleet::common::err "systemd-219 does not support ExecCondition= in SYSTEMD_SERVICE_EXTRA."
            return 1
        fi
        if _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'RandomizedDelaySec=' ||
            _systemd::has_directive "${SYSTEMD_UNIT_EXTRA}" 'RandomizedDelaySec='; then
            restic-fleet::common::err "systemd-219 does not support RandomizedDelaySec=."
            return 1
        fi
        if _systemd::has_directive "${SYSTEMD_UNIT_EXTRA}" 'StartLimitIntervalSec[[:space:]]*=' ||
            _systemd::has_directive "${SYSTEMD_TIMER_UNIT_EXTRA}" 'StartLimitIntervalSec[[:space:]]*=' ||
            _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'StartLimitIntervalSec[[:space:]]*='; then
            restic-fleet::common::err \
                "systemd-219 does not support StartLimitIntervalSec= (use SYSTEMD_START_LIMIT_INTERVAL_SEC," \
                "which renders StartLimitInterval= in [Service])."
            return 1
        fi
        if _systemd::has_directive "${SYSTEMD_UNIT_EXTRA}" 'StartLimit(Burst|Interval)[[:space:]]*=' ||
            _systemd::has_directive "${SYSTEMD_TIMER_UNIT_EXTRA}" 'StartLimit(Burst|Interval)[[:space:]]*='; then
            restic-fleet::common::err \
                "systemd-219 does not support StartLimit* directives in [Unit]" \
                "(use SYSTEMD_START_LIMIT_BURST / SYSTEMD_START_LIMIT_INTERVAL_SEC)."
            return 1
        fi
        if _systemd::has_active_restart_directive "${SYSTEMD_SERVICE_EXTRA}"; then
            restic-fleet::common::err \
                "systemd-219 does not support active Restart= in SYSTEMD_SERVICE_EXTRA on Type=oneshot services" \
                "(requires systemd 244+)."
            return 1
        fi
        if _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'CacheDirectory(Mode)?[[:space:]]*='; then
            restic-fleet::common::err \
                "systemd-219 does not support CacheDirectory= or CacheDirectoryMode= in SYSTEMD_SERVICE_EXTRA" \
                "(requires systemd 235+; use SCHED_CACHE_DIR instead)."
            return 1
        fi
    elif _systemd::has_directive "${SYSTEMD_SERVICE_EXTRA}" 'StartLimitIntervalSec[[:space:]]*='; then
        restic-fleet::common::err \
            "StartLimitIntervalSec= belongs in [Unit], not SYSTEMD_SERVICE_EXTRA" \
            "(use SYSTEMD_START_LIMIT_INTERVAL_SEC)."
        return 1
    fi
}

# Validate all declared jobs for systemd constraints and cross-schedule parity.
# Checks four invariants across every job index:
#   1. Rejects per-job --randomized-delay on systemd-219 (use SYSTEMD_219_JITTER_*).
#   2. Validates job IDs as safe cache path segments when env/user-env cache
#      isolation is active, and rejects Environment=RESTIC_CACHE_DIR= in
#      SYSTEMD_SERVICE_EXTRA when any job passes --cache-dir.
#   3. Rejects duplicate (type, schedule, id) job keys and conflicting
#      copy --from sources targeting the same instance ID.
#   4. Requires all schedules sharing the same non-custom (type, id) service
#      instance to agree on every service-level option (with-stats, tags,
#      hosts, extra args, timeout, working dir, flock, cache dir), since
#      systemd renders a single restic-<type>@<id>.service (plus at most one
#      instance drop-in) per ID.
# Globals:
#   SCHED_BACKEND, SCHED_CACHE_DIR, SYSTEMD_SERVICE_EXTRA,
#   _CACHE_ISOLATION_EFFECTIVE, _JOB_TYPE, _JOB_SCHEDULE, _JOB_ID,
#   _JOB_FROM_ENV, _JOB_SOURCE_LOC, _JOB_KV_*.
# Outputs:
#   Writes error messages referencing _JOB_SOURCE_LOC to stderr on failure.
# Returns:
#   0 on success, 1 on validation failure.
restic-fleet::units::systemd::validate_jobs() {
    local -A _seen_keys=() _copy_from_map=() _svc_sig_map=()
    local _i _key _svc_key _svc_sig

    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        if [[ "${SCHED_BACKEND}" == "systemd-219" && -n "${_JOB_KV_RAND_DELAY[_i]}" ]]; then
            restic-fleet::common::err \
                "${_JOB_SOURCE_LOC[_i]}: systemd-219 does not support --randomized-delay" \
                "(use SYSTEMD_219_JITTER_MIN / SYSTEMD_219_JITTER_MAX)."
            return 1
        fi

        if [[ -n "${SCHED_CACHE_DIR}" &&
            ("${_CACHE_ISOLATION_EFFECTIVE}" == "env" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env") ]]; then
            _units_dsl::validate_cache_segment "${_JOB_SOURCE_LOC[_i]}" "${_JOB_ID[_i]}" || return 1
        fi

        if [[ -n "${_JOB_KV_CACHE_DIR[_i]}" ]] &&
            _systemd::has_service_extra_env_var "${SYSTEMD_SERVICE_EXTRA}" "RESTIC_CACHE_DIR"; then
            restic-fleet::common::err \
                "${_JOB_SOURCE_LOC[_i]}: Duplicate RESTIC_CACHE_DIR directive: remove" \
                "Environment=RESTIC_CACHE_DIR= from SYSTEMD_SERVICE_EXTRA when using --cache-dir."
            return 1
        fi

        _key="${_JOB_TYPE[_i]}|${_JOB_SCHEDULE[_i]}|${_JOB_ID[_i]}"
        if [[ -n "${_seen_keys[${_key}]:-}" ]]; then
            restic-fleet::common::err "${_JOB_SOURCE_LOC[_i]}: Duplicate systemd job definition: ${_key}"
            return 1
        fi
        _seen_keys["${_key}"]=1

        if [[ "${_JOB_TYPE[_i]}" == "custom" ]]; then
            if [[ ! "${_JOB_ID[_i]}" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ || "${_JOB_ID[_i]}" == *..* ]]; then
                restic-fleet::common::err \
                    "${_JOB_SOURCE_LOC[_i]}: Invalid restic-fleet::job::custom --name" \
                    "(expected alphanumeric, '.', '_', ':', or '-' without '..'): ${_JOB_ID[_i]}"
                return 1
            fi
        fi

        if [[ "${_JOB_TYPE[_i]}" == "copy" ]]; then
            if [[ -n "${_copy_from_map[${_JOB_ID[_i]}]:-}" &&
                "${_copy_from_map[${_JOB_ID[_i]}]}" != "${_JOB_FROM_ENV[_i]}" ]]; then
                restic-fleet::common::err \
                    "${_JOB_SOURCE_LOC[_i]}: Conflicting restic-fleet::job::copy --from for target '${_JOB_ID[_i]}':" \
                    "'${_copy_from_map[${_JOB_ID[_i]}]}' vs '${_JOB_FROM_ENV[_i]}'."
                return 1
            fi
            _copy_from_map["${_JOB_ID[_i]}"]="${_JOB_FROM_ENV[_i]}"
        fi

        if [[ "${_JOB_TYPE[_i]}" != "custom" ]]; then
            _svc_key="${_JOB_TYPE[_i]}|${_JOB_ID[_i]}"
            _svc_sig="${_JOB_KV_WITH_STATS[_i]}|${_JOB_KV_TAGS[_i]}|${_JOB_KV_HOSTS[_i]}"
            _svc_sig+="|${_JOB_KV_EXTRA_ARGS[_i]}|${_JOB_KV_TIMEOUT[_i]}|${_JOB_KV_WORKING_DIR[_i]}"
            _svc_sig+="|${_JOB_KV_FLOCK[_i]}|${_JOB_KV_CACHE_DIR[_i]}"
            if [[ -n "${_svc_sig_map[${_svc_key}]+x}" && "${_svc_sig_map[${_svc_key}]}" != "${_svc_sig}" ]]; then
                restic-fleet::common::err \
                    "${_JOB_SOURCE_LOC[_i]}: Conflicting systemd service options for" \
                    "${_JOB_TYPE[_i]} instance '${_JOB_ID[_i]}' across schedules."
                return 1
            fi
            _svc_sig_map["${_svc_key}"]="${_svc_sig}"
        fi
    done
}

# Determine whether a backup job index requires repository stats execution.
# Used by src/lib/commands/units/manage.sh check. True when either the global systemd
# stats trigger unit is enabled (SCHED_STATS_ENABLED=true) or the individual
# job requested --with-stats (which invokes `restic-fleet stats` directly from
# `restic-fleet backup` even when SCHED_STATS_ENABLED is false).
# Globals:
#   SCHED_STATS_ENABLED, _JOB_KV_WITH_STATS.
# Arguments:
#   $1  Zero-based job index.
# Returns:
#   0 if stats execution is required, 1 otherwise.
restic-fleet::units::systemd::backup_requires_stats() {
    local _idx="$1"
    [[ "${SCHED_STATS_ENABLED}" == "true" || "${_JOB_KV_WITH_STATS[_idx]}" == "true" ]]
}

# Render all systemd templates, drop-ins, stats units, and custom units into a stage.
# Resets _DECLARED_TARGETS_COLLECTED=0 because newly rendered manifests may
# change the declared unit set. For each built-in type (backup, check, prune,
# copy) with at least one job:
#   - Computes formatted extra CLI args per job and hoists them directly into
#     restic-<type>@.service when every job of that type matches; otherwise
#     emits per-instance drop-ins with an ExecStart= reset line.
#   - Always emits a drop-in for copy jobs (RESTIC_FLEET_COPY_FROM_ENV_FILE) and for
#     any per-instance cache dir, working dir, timeout, or --no-flock override.
#   - Emits restic-stats@.service (without flock and without ExecStartPre
#     jitter) when _type is backup and SCHED_STATS_ENABLED is true, plus a
#     matching stats cache-dir drop-in when a backup overrides --cache-dir.
#   - Groups timers by schedule name, hoists timer options shared across the
#     group into restic-<type>-<schedule>@.timer, and emits timer drop-ins for
#     divergent jobs (clearing OnCalendar= before replacing it and resetting
#     RandomizedDelaySec=/Persistent= with 0/false when disabled).
# Finally renders concrete <name>.service and <name>.timer files for custom jobs.
# Globals:
#   _DECLARED_TARGETS_COLLECTED, _REPO_ROOT, _RENDER_AWK, SCHED_BACKEND,
#   SCHED_CONFIG_DIR, _BIN_DIR, SYSTEMD_UNIT_AFTER, SYSTEMD_UNIT_EXTRA, SYSTEMD_TIMER_UNIT_EXTRA,
#   SYSTEMD_TIMEOUT, SYSTEMD_219_JITTER_MIN, SYSTEMD_219_JITTER_MAX, SYSTEMD_RANDOMIZED_DELAY,
#   SCHED_WORKING_DIR, SYSTEMD_SERVICE_EXTRA, SYSTEMD_SERVICE_INSTALL,
#   SYSTEMD_TIMER_PERSISTENT, SYSTEMD_TIMER_ON_BOOT_SEC, SYSTEMD_TIMER_ACCURACY_SEC, SYSTEMD_TIMER_WANTED_BY,
#   SCHED_STATS_ENABLED, SYSTEMD_STATS_WANTED_BY, _JOB_TYPE, _JOB_SCHEDULE, _JOB_ID,
#   _JOB_FROM_ENV, _JOB_CALENDAR, _JOB_COMMAND, _JOB_DESC, _JOB_KV_*,
#   _EXTRA_ARGS_ARR.
# Arguments:
#   $1  Target stage directory where unit files and *.d drop-ins are written.
# Outputs:
#   Writes error messages to stderr if building job extra args fails.
# Returns:
#   0 on success, non-zero if rendering or argument construction fails.
restic-fleet::units::systemd::render() {
    _DECLARED_TARGETS_COLLECTED=0
    local _stage="$1"
    local _tmpl_dir="${_UNITS_DIR}/templates/systemd"
    local _unit_extra_svc _unit_extra_tmr _svc_env _svc_rt_dir="" _svc_wd="" _svc_timeout _svc_pre=""
    local _svc_extra _install_sec
    local _unit_after_line="" _exec_prefix_main _exec_prefix_stats _cfg_dir_arg _env_file_arg _bin_dir_esc
    local _i _type

    _unit_extra_svc="$(_systemd::build_service_unit_extra "${SYSTEMD_UNIT_EXTRA}")"
    _unit_extra_tmr="$(_systemd::build_unit_extra "${SYSTEMD_TIMER_UNIT_EXTRA}")"
    _svc_env="$(_systemd::build_service_env "template")"
    if [[ "${SCHED_BACKEND}" == "systemd-system" ]]; then
        _svc_rt_dir="RuntimeDirectory=restic-fleet"
    fi
    if [[ -n "${SCHED_WORKING_DIR}" ]]; then
        _svc_wd="WorkingDirectory=${SCHED_WORKING_DIR}"
    fi
    _svc_timeout="$(_systemd::build_timeout_line "${SYSTEMD_TIMEOUT}")"
    # Emulate RandomizedDelaySec= on systemd-219 via ExecStartPre + shuf.
    # Omitted from restic-stats@.service below so stats do not sleep twice.
    if [[ "${SCHED_BACKEND}" == "systemd-219" && -n "${SYSTEMD_219_JITTER_MIN}" ]]; then
        _svc_pre="ExecStartPre=/bin/sh -c"
        _svc_pre+=" 'sleep \"\$(shuf -i ${SYSTEMD_219_JITTER_MIN}-${SYSTEMD_219_JITTER_MAX} -n 1)\"'"
    fi
    _svc_extra="$(_systemd::build_service_extra "${SYSTEMD_SERVICE_EXTRA}")"
    _install_sec="$(_units_dsl::trim_blank_edges "${SYSTEMD_SERVICE_INSTALL}")"
    if [[ -n "${SYSTEMD_UNIT_AFTER}" ]]; then
        _unit_after_line="After=${SYSTEMD_UNIT_AFTER}"
    fi

    _exec_prefix_main="$(_systemd::build_exec_prefix "true")"
    _exec_prefix_stats="$(_systemd::build_exec_prefix "false")"
    _bin_dir_esc="${_BIN_DIR//%/%%}"
    _cfg_dir_arg="$(_systemd::format_arg "${SCHED_CONFIG_DIR//%/%%}")"
    _env_file_arg="$(_systemd::format_arg "${SCHED_CONFIG_DIR//%/%%}/.env.restic.%i")"

    for _type in backup check prune copy; do
        local -a _idxs=()
        for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
            if [[ "${_JOB_TYPE[_i]}" == "${_type}" ]]; then
                _idxs+=("${_i}")
            fi
        done
        [[ "${#_idxs[@]}" -gt 0 ]] || continue

        local _base_copy_arg=""
        if [[ "${_type}" == "copy" ]]; then
            _base_copy_arg=" --from-env-file \${RESTIC_FLEET_COPY_FROM_ENV_FILE}"
        fi

        # Collect formatted extra args so identical args across all instances
        # of this type can be hoisted into the shared template service unit.
        local -a _per_job_extra_str=()
        local _first_extra="" _all_same_extra=1 _k _idx _extra_s
        for ((_k = 0; _k < ${#_idxs[@]}; _k++)); do
            _idx="${_idxs[_k]}"
            _units_dsl::build_job_extra_args_array "${_idx}" "systemd" || return 1
            _extra_s="$(_systemd::format_extra_args)"
            _per_job_extra_str+=("${_extra_s}")
            if ((_k == 0)); then
                _first_extra="${_extra_s}"
            elif [[ "${_extra_s}" != "${_first_extra}" ]]; then
                _all_same_extra=0
            fi
        done

        local _tmpl_extra_args="${_base_copy_arg}"
        if [[ "${_all_same_extra}" -eq 1 ]]; then
            _tmpl_extra_args="${_base_copy_arg}${_first_extra}"
        fi

        TMPL_UNIT_AFTER="${_unit_after_line}" \
            TMPL_UNIT_EXTRA="${_unit_extra_svc}" \
            TMPL_SERVICE_RUNTIME_DIR="${_svc_rt_dir}" \
            TMPL_SERVICE_WORKING_DIR="${_svc_wd}" \
            TMPL_SERVICE_ENVIRONMENT="${_svc_env}" \
            TMPL_SERVICE_TIMEOUT="${_svc_timeout}" \
            TMPL_SERVICE_EXEC_START_PRE="${_svc_pre}" \
            TMPL_EXEC_PREFIX="${_exec_prefix_main}" \
            TMPL_BIN_DIR="${_bin_dir_esc}" \
            TMPL_CONFIG_DIR="${_cfg_dir_arg}" \
            TMPL_ENV_FILE="${_env_file_arg}" \
            TMPL_EXEC_EXTRA_ARGS="${_tmpl_extra_args}" \
            TMPL_SERVICE_EXTRA="${_svc_extra}" \
            TMPL_INSTALL_SECTION="${_install_sec}" \
            awk -f "${_RENDER_AWK}" -v prefix=TMPL_ -v omit_empty_lines=1 \
            "${_tmpl_dir}/restic-${_type}@.service.tmpl" \
            >"${_stage}/restic-${_type}@.service"
        chmod 0644 "${_stage}/restic-${_type}@.service"

        # Per-instance service drop-ins (always for copy --from, or whenever an
        # instance overrides cache dir, working dir, timeout, flock, or extra
        # args that could not be hoisted into the shared template).
        local -A _emitted_svc_dropin=() _emitted_stats_dropin=()
        for ((_k = 0; _k < ${#_idxs[@]}; _k++)); do
            _idx="${_idxs[_k]}"
            local _inst="${_JOB_ID[_idx]}" _dropin_body="" _inst_flock="true" _inst_prefix _inst_extra

            if [[ "${_type}" == "copy" ]]; then
                _dropin_body="$(
                    _units_dsl::append_line "${_dropin_body}" \
                        "Environment=\"RESTIC_FLEET_COPY_FROM_ENV_FILE=$(
                            _systemd::escape_env_value_strict "${SCHED_CONFIG_DIR}/.env.restic.${_JOB_FROM_ENV[_idx]}"
                        )\""
                )"
            fi
            if [[ -n "${_JOB_KV_CACHE_DIR[_idx]}" ]]; then
                _dropin_body="$(
                    _units_dsl::append_line "${_dropin_body}" \
                        "Environment=\"RESTIC_CACHE_DIR=$(
                            _systemd::escape_env_value "${_JOB_KV_CACHE_DIR[_idx]}" 1
                        )\""
                )"
            fi
            if [[ -n "${_JOB_KV_WORKING_DIR[_idx]}" ]]; then
                _dropin_body="$(
                    _units_dsl::append_line "${_dropin_body}" \
                        "WorkingDirectory=${_JOB_KV_WORKING_DIR[_idx]}"
                )"
            fi
            if [[ -n "${_JOB_KV_TIMEOUT[_idx]}" ]]; then
                _dropin_body="$(
                    _units_dsl::append_line "${_dropin_body}" \
                        "$(_systemd::build_timeout_line "${_JOB_KV_TIMEOUT[_idx]}")"
                )"
            fi

            if [[ "${_JOB_KV_FLOCK[_idx]}" == "false" ]]; then
                _inst_flock="false"
            fi
            _inst_prefix="$(_systemd::build_exec_prefix "${_inst_flock}")"
            _inst_extra="${_base_copy_arg}${_per_job_extra_str[_k]}"
            # systemd appends ExecStart= lines, so emit an empty reset first.
            if [[ "${_all_same_extra}" -eq 0 && -n "${_per_job_extra_str[_k]}" ]] ||
                [[ "${_inst_prefix}" != "${_exec_prefix_main}" ]]; then
                _dropin_body="$(_units_dsl::append_line "${_dropin_body}" "ExecStart=")"
                local _exec_line="ExecStart=${_inst_prefix}${_bin_dir_esc}/restic-fleet ${_type}"
                if [[ "${_type}" == "backup" ]]; then
                    _exec_line+=" --config-dir ${_cfg_dir_arg} --instance %i${_inst_extra}"
                else
                    _exec_line+=" --env-file ${_env_file_arg}${_inst_extra}"
                fi
                _dropin_body="$(_units_dsl::append_line "${_dropin_body}" "${_exec_line}")"
            fi

            if [[ -n "${_dropin_body}" && -z "${_emitted_svc_dropin[${_inst}]:-}" ]]; then
                _emitted_svc_dropin["${_inst}"]=1
                _systemd::write_dropin "${_stage}/restic-${_type}@${_inst}.service.d" "${_dropin_body}"
            fi

            if [[ "${_type}" == "backup" && "${SCHED_STATS_ENABLED}" == "true" &&
                -n "${_JOB_KV_CACHE_DIR[_idx]}" && -z "${_emitted_stats_dropin[${_inst}]:-}" ]]; then
                _emitted_stats_dropin["${_inst}"]=1
                _systemd::write_dropin "${_stage}/restic-stats@${_inst}.service.d" \
                    "Environment=\"RESTIC_CACHE_DIR=$(_systemd::escape_env_value "${_JOB_KV_CACHE_DIR[_idx]}" 1)\""
            fi
        done

        # Emit restic-stats@.service only when triggered by systemd; jobs using
        # --with-stats with SCHED_STATS_ENABLED=false run stats inline
        # inside `restic-fleet backup` instead.
        if [[ "${_type}" == "backup" && "${SCHED_STATS_ENABLED}" == "true" ]]; then
            local _stats_after="After=restic-backup@%i.service"
            if [[ -n "${SYSTEMD_UNIT_AFTER}" ]]; then
                _stats_after="After=${SYSTEMD_UNIT_AFTER} restic-backup@%i.service"
            fi
            TMPL_UNIT_AFTER="${_stats_after}" \
                TMPL_UNIT_EXTRA="${_unit_extra_svc}" \
                TMPL_SERVICE_RUNTIME_DIR="${_svc_rt_dir}" \
                TMPL_SERVICE_WORKING_DIR="${_svc_wd}" \
                TMPL_SERVICE_ENVIRONMENT="${_svc_env}" \
                TMPL_SERVICE_TIMEOUT="${_svc_timeout}" \
                TMPL_EXEC_PREFIX="${_exec_prefix_stats}" \
                TMPL_BIN_DIR="${_bin_dir_esc}" \
                TMPL_CONFIG_DIR="${_cfg_dir_arg}" \
                TMPL_SERVICE_EXTRA="${_svc_extra}" \
                TMPL_STATS_WANTED_BY="${SYSTEMD_STATS_WANTED_BY}" \
                awk -f "${_RENDER_AWK}" -v prefix=TMPL_ -v omit_empty_lines=1 \
                "${_tmpl_dir}/restic-stats@.service.tmpl" \
                >"${_stage}/restic-stats@.service"
            chmod 0644 "${_stage}/restic-stats@.service"
        fi

        # Group timers by schedule name so each schedule emits one template.
        local -a _scheds=()
        local -A _seen_sched=()
        local _sc _type_desc=""
        for _idx in "${_idxs[@]}"; do
            _sc="${_JOB_SCHEDULE[_idx]}"
            if [[ -z "${_seen_sched[${_sc}]:-}" ]]; then
                _seen_sched["${_sc}"]=1
                _scheds+=("${_sc}")
            fi
        done

        case "${_type}" in
            backup) _type_desc="Restic backup" ;;
            check) _type_desc="Restic repository integrity check" ;;
            prune) _type_desc="Restic repository prune" ;;
            copy) _type_desc="Restic snapshot copy" ;;
        esac

        for _sc in "${_scheds[@]}"; do
            local -a _gidxs=()
            for _idx in "${_idxs[@]}"; do
                if [[ "${_JOB_SCHEDULE[_idx]}" == "${_sc}" ]]; then
                    _gidxs+=("${_idx}")
                fi
            done

            # Promote timer options shared by every job in the schedule group
            # into the template unit; per-job overrides fall through to drop-ins.
            local _base_cal="${_JOB_CALENDAR[${_gidxs[0]}]}"
            local _all_rand=1 _all_pers=1 _all_boot=1 _all_acc=1
            local _first_rand="" _first_pers="" _first_boot="" _first_acc="" _g _er _ep _eb _ea
            for ((_g = 0; _g < ${#_gidxs[@]}; _g++)); do
                _idx="${_gidxs[_g]}"
                _er="${_JOB_KV_RAND_DELAY[_idx]:-${SYSTEMD_RANDOMIZED_DELAY}}"
                _ep="${_JOB_KV_PERSISTENT[_idx]:-${SYSTEMD_TIMER_PERSISTENT}}"
                _eb="${_JOB_KV_ON_BOOT[_idx]:-${SYSTEMD_TIMER_ON_BOOT_SEC}}"
                _ea="${_JOB_KV_ACCURACY[_idx]:-${SYSTEMD_TIMER_ACCURACY_SEC}}"
                if ((_g == 0)); then
                    _first_rand="${_er}"
                    _first_pers="${_ep}"
                    _first_boot="${_eb}"
                    _first_acc="${_ea}"
                else
                    [[ "${_er}" == "${_first_rand}" ]] || _all_rand=0
                    [[ "${_ep}" == "${_first_pers}" ]] || _all_pers=0
                    [[ "${_eb}" == "${_first_boot}" ]] || _all_boot=0
                    [[ "${_ea}" == "${_first_acc}" ]] || _all_acc=0
                fi
            done

            local _base_rand="${SYSTEMD_RANDOMIZED_DELAY}" _base_pers="${SYSTEMD_TIMER_PERSISTENT}"
            local _base_boot="${SYSTEMD_TIMER_ON_BOOT_SEC}" _base_acc="${SYSTEMD_TIMER_ACCURACY_SEC}"
            if ((_all_rand)); then _base_rand="${_first_rand}"; fi
            if ((_all_pers)); then _base_pers="${_first_pers}"; fi
            if ((_all_boot)); then _base_boot="${_first_boot}"; fi
            if ((_all_acc)); then _base_acc="${_first_acc}"; fi

            local _tmpl_timer_extra
            _tmpl_timer_extra="$(
                _systemd::build_timer_extra "${_base_rand}" "${_base_pers}" "${_base_boot}" "${_base_acc}"
            )"

            TMPL_DESCRIPTION="${_type_desc} (${_sc})" \
                TMPL_UNIT_EXTRA="${_unit_extra_tmr}" \
                TMPL_TARGET_UNIT="restic-${_type}@%i.service" \
                TMPL_ON_CALENDAR="${_base_cal}" \
                TMPL_TIMER_EXTRA="${_tmpl_timer_extra}" \
                TMPL_TIMER_WANTED_BY="${SYSTEMD_TIMER_WANTED_BY}" \
                awk -f "${_RENDER_AWK}" -v prefix=TMPL_ -v omit_empty_lines=1 \
                "${_tmpl_dir}/restic-timer@.timer.tmpl" \
                >"${_stage}/restic-${_type}-${_sc}@.timer"
            chmod 0644 "${_stage}/restic-${_type}-${_sc}@.timer"

            for _idx in "${_gidxs[@]}"; do
                local _jcal="${_JOB_CALENDAR[_idx]}" _drop_clear="" _drop_cal="" _drop_extra=""
                _er="${_JOB_KV_RAND_DELAY[_idx]:-${SYSTEMD_RANDOMIZED_DELAY}}"
                _ep="${_JOB_KV_PERSISTENT[_idx]:-${SYSTEMD_TIMER_PERSISTENT}}"
                _eb="${_JOB_KV_ON_BOOT[_idx]:-${SYSTEMD_TIMER_ON_BOOT_SEC}}"
                _ea="${_JOB_KV_ACCURACY[_idx]:-${SYSTEMD_TIMER_ACCURACY_SEC}}"

                # systemd appends multiple OnCalendar= lines instead of replacing
                # them, so emit an empty reset line before overriding. Empty
                # RandomizedDelaySec= and Persistent= are ignored, so pass 0 or
                # false to override inherited template defaults.
                if [[ "${_jcal}" != "${_base_cal}" ]]; then
                    _drop_clear="OnCalendar="
                    _drop_cal="OnCalendar=${_jcal}"
                fi
                if [[ "${SCHED_BACKEND}" != "systemd-219" && "${_er}" != "${_base_rand}" ]]; then
                    _drop_extra="$(_units_dsl::append_line "${_drop_extra}" "RandomizedDelaySec=${_er:-0}")"
                fi
                if [[ "${_ep}" != "${_base_pers}" ]]; then
                    _drop_extra="$(_units_dsl::append_line "${_drop_extra}" "Persistent=${_ep:-false}")"
                fi
                if [[ "${_eb}" != "${_base_boot}" ]]; then
                    _drop_extra="$(_units_dsl::append_line "${_drop_extra}" "OnBootSec=${_eb}")"
                fi
                if [[ "${_ea}" != "${_base_acc}" ]]; then
                    _drop_extra="$(_units_dsl::append_line "${_drop_extra}" "AccuracySec=${_ea}")"
                fi

                if [[ -n "${_drop_cal}" || -n "${_drop_extra}" ]]; then
                    local _td_dir="${_stage}/restic-${_type}-${_sc}@${_JOB_ID[_idx]}.timer.d"
                    mkdir -p "${_td_dir}"
                    TMPL_DROPIN_CLEAR_CALENDAR="${_drop_clear}" \
                        TMPL_DROPIN_ON_CALENDAR="${_drop_cal}" \
                        TMPL_TIMER_EXTRA="${_drop_extra}" \
                        awk -f "${_RENDER_AWK}" -v prefix=TMPL_ -v omit_empty_lines=1 \
                        "${_tmpl_dir}/restic-timer-dropin.conf.tmpl" \
                        >"${_td_dir}/10-restic-fleet.conf"
                    chmod 0644 "${_td_dir}/10-restic-fleet.conf"
                fi
            done
        done
    done

    # Concrete service and timer units for custom jobs.
    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        [[ "${_JOB_TYPE[_i]}" == "custom" ]] || continue
        local _cname="${_JOB_ID[_i]}"
        local _cdesc="${_JOB_DESC[_i]:-Restic custom job (${_cname})}"
        local _cwd="${_svc_wd}" _ctimeout="${_svc_timeout}" _cflock="true" _cprefix _cenv _ctimer_extra
        if [[ -n "${_JOB_KV_WORKING_DIR[_i]}" ]]; then
            _cwd="WorkingDirectory=${_JOB_KV_WORKING_DIR[_i]}"
        fi
        if [[ -n "${_JOB_KV_TIMEOUT[_i]}" ]]; then
            _ctimeout="$(_systemd::build_timeout_line "${_JOB_KV_TIMEOUT[_i]}")"
        fi
        if [[ "${_JOB_KV_FLOCK[_i]}" == "false" ]]; then
            _cflock="false"
        fi
        _cprefix="$(_systemd::build_exec_prefix "${_cflock}")"
        _cenv="$(_systemd::build_service_env "custom" "${_cname}" "${_JOB_KV_CACHE_DIR[_i]}")"

        TMPL_DESCRIPTION="${_cdesc}" \
            TMPL_UNIT_AFTER="${_unit_after_line}" \
            TMPL_UNIT_EXTRA="${_unit_extra_svc}" \
            TMPL_SERVICE_RUNTIME_DIR="${_svc_rt_dir}" \
            TMPL_SERVICE_WORKING_DIR="${_cwd}" \
            TMPL_SERVICE_ENVIRONMENT="${_cenv}" \
            TMPL_SERVICE_TIMEOUT="${_ctimeout}" \
            TMPL_SERVICE_EXEC_START_PRE="${_svc_pre}" \
            TMPL_EXEC_PREFIX="${_cprefix}" \
            TMPL_CUSTOM_COMMAND="${_JOB_COMMAND[_i]}" \
            TMPL_SERVICE_EXTRA="${_svc_extra}" \
            TMPL_INSTALL_SECTION="${_install_sec}" \
            awk -f "${_RENDER_AWK}" -v prefix=TMPL_ -v omit_empty_lines=1 \
            "${_tmpl_dir}/restic-custom.service.tmpl" \
            >"${_stage}/${_cname}.service"
        chmod 0644 "${_stage}/${_cname}.service"

        _ctimer_extra="$(_systemd::build_timer_extra \
            "${_JOB_KV_RAND_DELAY[_i]:-${SYSTEMD_RANDOMIZED_DELAY}}" \
            "${_JOB_KV_PERSISTENT[_i]:-${SYSTEMD_TIMER_PERSISTENT}}" \
            "${_JOB_KV_ON_BOOT[_i]:-${SYSTEMD_TIMER_ON_BOOT_SEC}}" \
            "${_JOB_KV_ACCURACY[_i]:-${SYSTEMD_TIMER_ACCURACY_SEC}}")"

        TMPL_DESCRIPTION="${_cdesc} timer" \
            TMPL_UNIT_EXTRA="${_unit_extra_tmr}" \
            TMPL_TARGET_UNIT="${_cname}.service" \
            TMPL_ON_CALENDAR="${_JOB_CALENDAR[_i]}" \
            TMPL_TIMER_EXTRA="${_ctimer_extra}" \
            TMPL_TIMER_WANTED_BY="${SYSTEMD_TIMER_WANTED_BY}" \
            awk -f "${_RENDER_AWK}" -v prefix=TMPL_ -v omit_empty_lines=1 \
            "${_tmpl_dir}/restic-custom.timer.tmpl" \
            >"${_stage}/${_cname}.timer"
        chmod 0644 "${_stage}/${_cname}.timer"
    done
}

# Validate staged systemd units with defense-in-depth checks and systemd-analyze.
# First performs a post-render scan on systemd-219 to guarantee no rendered
# unit or drop-in (including template text or injected snippets) contains
# RandomizedDelaySec=, ExecCondition=, StartLimitIntervalSec=, CacheDirectory*,
# [Unit] StartLimit*, or active Restart= on Type=oneshot services. This backs
# up the pre-render checks in apply_defaults and validate_jobs.
# Then, if systemd-analyze is installed, copies units via
# _systemd::prepare_verify_copy and runs "systemd-analyze [--user] verify":
#   - On systemd-219, verifies only concrete top-level .service/.timer units
#     (skipping templates and drop-ins for older verifier compatibility).
#   - On systemd-system and systemd-user, creates @dummy.* symlinks for bare
#     templates and concrete instance symlinks for drop-in directories so the
#     verifier parses templates together with their overrides.
# Skips (with a warning) when systemd-analyze --user fails due to a headless
# environment with no user manager or D-Bus session; all other failures return 1.
# Globals:
#   SCHED_BACKEND, _RENDERED_FILES, _TMP_WORK.
# Arguments:
#   $1  Stage directory containing rendered unit files.
# Outputs:
#   Writes validation errors (and headless --user warnings) to stderr.
# Returns:
#   0 when valid (or skipped because systemd-analyze is absent or headless
#   --user), 1 on policy violation or systemd-analyze verify failure.
restic-fleet::units::systemd::validate_staged() {
    local _stage="$1" _rel

    # Defense-in-depth post-render scan catching forbidden systemd-219
    # directives even if introduced through templates, custom units, or drop-ins.
    if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
        local _rule _pat _msg
        local -a _s219_rules=(
            '^[[:space:]]*RandomizedDelaySec=|forbidden RandomizedDelaySec='
            '^[[:space:]]*ExecCondition=|forbidden ExecCondition='
            '^[[:space:]]*StartLimitIntervalSec[[:space:]]*=|forbidden StartLimitIntervalSec='
            '^[[:space:]]*CacheDirectory(Mode)?[[:space:]]*=|forbidden CacheDirectory* directive'
        )
        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            local _path="${_stage}/${_rel}"
            for _rule in "${_s219_rules[@]}"; do
                _pat="${_rule%%|*}"
                _msg="${_rule#*|}"
                if grep -qE "${_pat}" "${_path}"; then
                    restic-fleet::common::err "Validation failed: systemd-219 unit contains ${_msg}: ${_rel}"
                    return 1
                fi
            done
            if _systemd::has_unit_section_start_limit "${_path}"; then
                restic-fleet::common::err \
                    "Validation failed: systemd-219 unit contains forbidden [Unit] StartLimit* directive: ${_rel}"
                return 1
            fi
            if [[ "${_rel}" == *.service || "${_rel}" == *.service.d/*.conf ]] &&
                _systemd::has_active_restart_directive "$(<"${_path}")"; then
                restic-fleet::common::err \
                    "Validation failed: systemd-219 Type=oneshot unit contains forbidden Restart= directive: ${_rel}"
                return 1
            fi
        done
    fi

    command -v systemd-analyze >/dev/null 2>&1 || return 0

    local _vdir="${_TMP_WORK}/verify"
    rm -rf "${_vdir}"
    _systemd::prepare_verify_copy "${_stage}" "${_vdir}"

    local -a _verify_targets=()
    # On systemd-219, older systemd-analyze builds only handle concrete
    # top-level units cleanly; newer backends verify templates via @dummy.*
    # symlinks and materialize instance symlinks so drop-ins are parsed too.
    if [[ "${SCHED_BACKEND}" == "systemd-219" ]]; then
        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            case "${_rel}" in
                */* | *@.*) continue ;;
                *.service | *.timer) _verify_targets+=("${_vdir}/${_rel}") ;;
            esac
        done
    else
        local -A _seen_vtarget=()
        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            case "${_rel}" in
                *@.*)
                    local _inst_name="${_rel/@./@dummy.}"
                    ln -sf "${_rel}" "${_vdir}/${_inst_name}"
                    if [[ -z "${_seen_vtarget[${_inst_name}]:-}" ]]; then
                        _seen_vtarget["${_inst_name}"]=1
                        _verify_targets+=("${_vdir}/${_inst_name}")
                    fi
                    ;;
                *.service.d/* | *.timer.d/*)
                    local _unit_inst="${_rel%%.d/*}"
                    if [[ "${_unit_inst}" == *@* ]]; then
                        local _tmpl_base="${_unit_inst%%@*}@.${_unit_inst##*.}"
                        if [[ -f "${_vdir}/${_tmpl_base}" && -z "${_seen_vtarget[${_unit_inst}]:-}" ]]; then
                            ln -sf "${_tmpl_base}" "${_vdir}/${_unit_inst}"
                            _seen_vtarget["${_unit_inst}"]=1
                            _verify_targets+=("${_vdir}/${_unit_inst}")
                        fi
                    fi
                    ;;
                *.service | *.timer)
                    if [[ -z "${_seen_vtarget[${_rel}]:-}" ]]; then
                        _seen_vtarget["${_rel}"]=1
                        _verify_targets+=("${_vdir}/${_rel}")
                    fi
                    ;;
            esac
        done
    fi

    [[ "${#_verify_targets[@]}" -gt 0 ]] || return 0

    local _sa_err="" _sa_rc=0
    local -a _sa_cmd=(systemd-analyze)
    if [[ "${SCHED_BACKEND}" == "systemd-user" ]]; then
        _sa_cmd+=(--user)
    fi
    _sa_err="$("${_sa_cmd[@]}" verify "${_verify_targets[@]}" 2>&1)" || _sa_rc=$?
    if [[ "${_sa_rc}" -ne 0 ]]; then
        # Headless CI containers and offline build hosts lack a user manager
        # and D-Bus session; warn and pass instead of failing verification.
        if [[ "${SCHED_BACKEND}" == "systemd-user" ]] &&
            grep -qE \
                -e 'Failed to lookup RuntimeDirectory path|Failed to initialize manager' \
                -e 'Failed to connect to bus|System has not been booted with systemd' \
                <<<"${_sa_err}"; then
            restic-fleet::common::warn "Skipping systemd-analyze --user verify in headless environment: ${_sa_err}"
            return 0
        fi
        restic-fleet::common::err "${_sa_cmd[*]} verify failed (exit ${_sa_rc}):"
        if [[ -n "${_sa_err}" ]]; then
            printf '%s\n' "${_sa_err}" >&2
        fi
        return 1
    fi
}

# Disable and stop an orphaned live systemd unit removed from the manifest.
# Called by manage.sh install for each previous manifest entry absent
# from the new render when --destdir is empty. Skips bare templates (*@.*) and
# strips ".d/*" suffixes so drop-ins resolve to their owning instance unit.
# Lazily populates the declared target cache via _systemd::collect_declared_targets
# (guarding on _DECLARED_TARGETS_COLLECTED) so removing a redundant drop-in for
# a still-declared unit never disables that live unit. Ignores systemctl errors
# for already-absent or inactive units.
# Globals:
#   _DECLARED_TARGETS_COLLECTED.
# Arguments:
#   $1  Relative unit or drop-in path from the previous manifest.
# Returns:
#   0 always.
restic-fleet::units::systemd::disable_orphan_live() {
    local _rel="$1" _unit_inst=""
    case "${_rel}" in
        *@.*) return 0 ;;
        *.timer.d/* | *.service.d/*) _unit_inst="${_rel%%.d/*}" ;;
        *.timer | *.service) _unit_inst="${_rel}" ;;
        *) return 0 ;;
    esac

    if [[ "${_DECLARED_TARGETS_COLLECTED:-0}" -ne 1 ]]; then
        _systemd::collect_declared_targets
    fi
    if _systemd::is_declared_unit "${_unit_inst}"; then
        return 0
    fi
    _systemd::systemctl_run disable --now "${_unit_inst}" 2>/dev/null || true
}

# Restore SELinux labels (when applicable) and reload the systemd daemon.
# Runs restorecon -RF on newly installed paths only for systemd-system when
# both restorecon and selinuxenabled succeed (leaving systemd-user and
# non-SELinux hosts untouched), ignoring restorecon errors. Then runs
# "systemctl [--user] daemon-reload" so systemd picks up changed or pruned
# units.
# Globals:
#   SCHED_BACKEND.
# Arguments:
#   $@  Absolute paths of newly installed or updated unit files (may be empty
#       when only orphans were pruned).
# Returns:
#   Exit status of systemctl daemon-reload.
restic-fleet::units::systemd::post_install_live() {
    if [[ "${SCHED_BACKEND}" == "systemd-system" ]] &&
        command -v restorecon >/dev/null 2>&1 && selinuxenabled 2>/dev/null && [[ $# -gt 0 ]]; then
        restorecon -RF "$@" 2>/dev/null || true
    fi
    _systemd::systemctl_run daemon-reload
}

# Enable and start declared timers, and enable declared stats services.
# Refreshes _DECLARED_* unconditionally via _systemd::collect_declared_targets.
# Uses "enable --now" on timers so schedules activate immediately, and plain
# "enable" on restic-stats@*.service because those services are triggered via
# WantedBy=restic-backup@%i.service rather than started standalone.
# Globals:
#   _DECLARED_TIMERS, _DECLARED_STATS.
# Returns:
#   0 when all enabled operations succeed, or the non-zero exit status from
#   systemctl.
restic-fleet::units::systemd::enable_live() {
    _systemd::collect_declared_targets
    if [[ "${#_DECLARED_TIMERS[@]}" -gt 0 ]]; then
        _systemd::systemctl_run enable --now "${_DECLARED_TIMERS[@]}"
    fi
    if [[ "${#_DECLARED_STATS[@]}" -gt 0 ]]; then
        _systemd::systemctl_run enable "${_DECLARED_STATS[@]}"
    fi
}

# Stop and disable declared timers, and disable declared stats services.
# Refreshes _DECLARED_* unconditionally via _systemd::collect_declared_targets.
# Mirrors enable_live by passing "disable --now" for timers and plain "disable"
# for triggered restic-stats@*.service units.
# Globals:
#   _DECLARED_TIMERS, _DECLARED_STATS.
# Returns:
#   0 when all disable operations succeed, or the non-zero exit status from
#   systemctl.
restic-fleet::units::systemd::disable_live() {
    _systemd::collect_declared_targets
    if [[ "${#_DECLARED_TIMERS[@]}" -gt 0 ]]; then
        _systemd::systemctl_run disable --now "${_DECLARED_TIMERS[@]}"
    fi
    if [[ "${#_DECLARED_STATS[@]}" -gt 0 ]]; then
        _systemd::systemctl_run disable "${_DECLARED_STATS[@]}"
    fi
}

# Display systemd timer status for declared jobs without paging.
# Refreshes _DECLARED_* via _systemd::collect_declared_targets and runs
# "systemctl [--user] list-timers --all --no-pager", scoped to _DECLARED_TIMERS
# when non-empty (falling back to listing all timers otherwise).
# Globals:
#   _DECLARED_TIMERS.
# Outputs:
#   Writes systemctl list-timers output directly to stdout.
# Returns:
#   Exit status of systemctl list-timers.
restic-fleet::units::systemd::status_live() {
    _systemd::collect_declared_targets
    if [[ "${#_DECLARED_TIMERS[@]}" -gt 0 ]]; then
        _systemd::systemctl_run list-timers --all --no-pager "${_DECLARED_TIMERS[@]}"
    else
        _systemd::systemctl_run list-timers --all --no-pager
    fi
}

# Disable and stop declared and previously installed units before file removal.
# Refreshes _DECLARED_* via _systemd::collect_declared_targets, disables
# declared timers (--now) and stats services, and then calls
# _systemd::disable_rel_live for every relative path queued for removal (which
# also catches orphaned entries recorded in an older manifest). Errors are
# suppressed so partially removed or already-disabled units do not halt
# uninstall.
# Globals:
#   _DECLARED_TIMERS, _DECLARED_STATS.
# Arguments:
#   $@  Relative unit and drop-in paths queued for deletion by manage.sh.
# Returns:
#   0 always.
restic-fleet::units::systemd::uninstall_live() {
    _systemd::collect_declared_targets
    if [[ "${#_DECLARED_TIMERS[@]}" -gt 0 ]]; then
        _systemd::systemctl_run disable --now "${_DECLARED_TIMERS[@]}" 2>/dev/null || true
    fi
    if [[ "${#_DECLARED_STATS[@]}" -gt 0 ]]; then
        _systemd::systemctl_run disable "${_DECLARED_STATS[@]}" 2>/dev/null || true
    fi
    local _r
    for _r in "$@"; do
        _systemd::disable_rel_live "${_r}"
    done
}

# Reload systemd manager state after uninstalling managed unit files.
# Called by manage.sh uninstall after unit files and the manifest have
# been removed so systemd drops stale definitions from memory.
# Returns:
#   Exit status of systemctl daemon-reload.
restic-fleet::units::systemd::post_uninstall_live() {
    _systemd::systemctl_run daemon-reload
}
