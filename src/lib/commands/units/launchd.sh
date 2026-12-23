# shellcheck shell=bash
#
# launchd scheduler backend for src/lib/commands/units/manage.sh.
#
# Role:
#   Implements the launchd backend interface (restic-fleet::units::launchd::*)
#   for macOS LaunchDaemons (launchd-daemon) and LaunchAgents (launchd-agent).
#   Validates manifest settings and job labels, converts calendar expressions
#   and environment/cache configuration into Apple property list (XML) files via
#   src/lib/commands/units/templates/launchd/job.plist.tmpl, verifies rendered plists with
#   plutil or xmllint, and manages live jobs through launchctl.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_UNITS_LAUNCHD_LOADED so repeated sourcing is a no-op.
#   Automatically sources src/lib/commands/units/manage.sh if not loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   _SHELL_WORDS  Shared scratch output array populated by _launchd::split_shell_words.
#
# Manifest settings consumed:
#   LAUNCHD_LABEL_PREFIX  Reverse-DNS label prefix (default: local.restic).
#   LAUNCHD_DAEMON_USER          Optional UserName for launchd-daemon plists (also
#                         default cache isolation user for launchd-daemon).
#   LAUNCHD_LOG_DIR       Optional directory for StandardOutPath,
#                         StandardErrorPath, and RESTIC_FLEET_LOG_DIR.
#   LAUNCHD_LOG_MAX_BYTES Optional non-negative byte threshold written as
#                         RESTIC_FLEET_LOG_MAX_BYTES in EnvironmentVariables.
#   LAUNCHD_LOG_MAX_GENERATIONS
#                         Optional non-negative archive count written as
#                         RESTIC_FLEET_LOG_MAX_GENERATIONS in EnvironmentVariables.
#   LAUNCHD_PATH          Optional PATH injected into EnvironmentVariables.
#   LAUNCHD_EXTRA_XML     Optional raw XML fragment appended to the root <dict>.
#   LAUNCHD_AGENT_UID           Optional GUI domain UID override for launchd-agent.
#   Also reads SCHED_BACKEND, SCHED_CONFIG_DIR, SCHED_UNIT_DIR, SCHED_FLOCK_BIN,
#   SCHED_FLOCK_FILE, SCHED_EXEC_WRAPPER, SCHED_WORKING_DIR, SCHED_CACHE_DIR,
#   SCHED_CACHE_ISOLATION, SCHED_CACHE_USER, SCHED_XDG_CACHE_HOME,
#   SCHED_STATS_ENABLED, and _ENV_KEYS/_ENV_VALS from manage.sh.
#
# Ignored systemd-specific settings and job flags:
#   Ignores SYSTEMD_*, and per-job --randomized-delay,
#   --persistent/--no-persistent, --on-boot-sec, --accuracy-sec, --timeout, and
#   custom --description.
#
# Compatibility:
#   Requires Bash 4.1+ (uses declare -A associative arrays and
#   ${arr[@]+"${arr[@]}"} guards for set -u on Bash < 4.4). On macOS, callers
#   re-exec under Homebrew Bash 4.1+ from stock Bash 3.2.

if [[ -n "${_RESTIC_FLEET_UNITS_LAUNCHD_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_UNITS_LAUNCHD_LOADED=1

if [[ -z "${_RESTIC_FLEET_UNITS_MANAGE_LOADED:-}" ]]; then
    _restic_fleet_units_ld_src="${BASH_SOURCE[0]}"
    if [[ "${_restic_fleet_units_ld_src}" == */* ]]; then
        _restic_fleet_units_ld_dir="$(cd -P "${_restic_fleet_units_ld_src%/*}" && pwd -P)"
    else
        _restic_fleet_units_ld_dir="$(pwd -P)"
    fi
    # shellcheck source=/dev/null
    source "${_restic_fleet_units_ld_dir}/manage.sh"
    unset _restic_fleet_units_ld_src _restic_fleet_units_ld_dir
fi

if ! declare -p _SHELL_WORDS >/dev/null 2>&1; then _SHELL_WORDS=(); fi

# Escape XML special characters (&, <, >, ", ') via POSIX awk reading ENVIRON
# (avoiding Bash 5.2+ patsub_replacement '&' expansion and awk -v backslash
# mangling).
_launchd::xml_escape() {
    _XML_IN="${1:-}" awk 'BEGIN {
        s = ENVIRON["_XML_IN"]
        gsub(/&/, "\\&amp;", s)
        gsub(/</, "\\&lt;", s)
        gsub(/>/, "\\&gt;", s)
        gsub(/"/, "\\&quot;", s)
        gsub(/\047/, "\\&apos;", s)
        printf "%s", s
    }'
}

# Emit an indented, XML-escaped <key>$2</key> and <string>$3</string> pair.
_launchd::plist_string_kv() {
    local _indent="$1" _key="$2" _val="$3"
    printf '%s<key>%s</key>\n%s<string>%s</string>' \
        "${_indent}" "$(_launchd::xml_escape "${_key}")" "${_indent}" "$(_launchd::xml_escape "${_val}")"
}

# Split shell-quoted command string $1 into _SHELL_WORDS without a subshell,
# honoring whitespace, single/double quotes, and POSIX double-quote escapes
# without variable or glob expansion.
_launchd::split_shell_words() {
    local _input="${1:-}"
    _SHELL_WORDS=()
    local _len="${#_input}" _i=0 _state="normal" _token="" _in_token=0 _ch _next
    local _bs=$'\\'

    while ((_i < _len)); do
        _ch="${_input:_i:1}"
        case "${_state}" in
            normal)
                if [[ "${_ch}" == " " || "${_ch}" == $'\t' || "${_ch}" == $'\n' ]]; then
                    if ((_in_token == 1)); then
                        _SHELL_WORDS+=("${_token}")
                        _token=""
                        _in_token=0
                    fi
                elif [[ "${_ch}" == "'" ]]; then
                    _state="single"
                    _in_token=1
                elif [[ "${_ch}" == '"' ]]; then
                    _state="double"
                    _in_token=1
                elif [[ "${_ch}" == "${_bs}" ]]; then
                    if ((_i + 1 >= _len)); then
                        restic-fleet::common::err "Trailing backslash in command string: ${_input}"
                        return 1
                    fi
                    _i=$((_i + 1))
                    _token+="${_input:_i:1}"
                    _in_token=1
                else
                    _token+="${_ch}"
                    _in_token=1
                fi
                ;;
            single)
                if [[ "${_ch}" == "'" ]]; then
                    _state="normal"
                else
                    _token+="${_ch}"
                fi
                ;;
            double)
                if [[ "${_ch}" == '"' ]]; then
                    _state="normal"
                elif [[ "${_ch}" == "${_bs}" ]]; then
                    if ((_i + 1 >= _len)); then
                        restic-fleet::common::err "Unclosed escape inside double-quoted string: ${_input}"
                        return 1
                    fi
                    _next="${_input:_i+1:1}"
                    if [[ "${_next}" == '"' || "${_next}" == "${_bs}" || "${_next}" == '$' || "${_next}" == '`' ]]; then
                        _token+="${_next}"
                        _i=$((_i + 1))
                    else
                        _token+="${_ch}"
                    fi
                else
                    _token+="${_ch}"
                fi
                ;;
        esac
        _i=$((_i + 1))
    done

    if [[ "${_state}" != "normal" ]]; then
        restic-fleet::common::err "Unclosed quote in command string: ${_input}"
        return 1
    fi
    if ((_in_token == 1)); then
        _SHELL_WORDS+=("${_token}")
    fi
}

# Print the launchd job label for index $1 (--label override, "<prefix>.<id>"
# for custom jobs, or "<prefix>-<type>-<schedule>.<id>" otherwise).
_launchd::job_label() {
    local _idx="$1"
    if [[ -n "${_JOB_KV_LABEL[_idx]}" ]]; then
        printf '%s' "${_JOB_KV_LABEL[_idx]}"
    elif [[ "${_JOB_TYPE[_idx]}" == "custom" ]]; then
        printf '%s.%s' "${LAUNCHD_LABEL_PREFIX}" "${_JOB_ID[_idx]}"
    else
        printf '%s-%s-%s.%s' "${LAUNCHD_LABEL_PREFIX}" "${_JOB_TYPE[_idx]}" "${_JOB_SCHEDULE[_idx]}" "${_JOB_ID[_idx]}"
    fi
}

# Format unsigned decimal string $1 as a canonical base-10 integer without
# leading zeros so plist <integer> tags and Bash arithmetic avoid octal parsing.
_launchd::strip_leading_zeros() {
    printf '%d' "$((10#$1))"
}

# Map English weekday name or 3-letter abbreviation $1 (case-insensitive) to
# launchd's integer convention (0=Sunday through 6=Saturday).
_launchd::weekday_to_int() {
    local _low
    _low="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "${_low}" in
        sun | sunday) printf '0' ;;
        mon | monday) printf '1' ;;
        tue | tuesday) printf '2' ;;
        wed | wednesday) printf '3' ;;
        thu | thursday) printf '4' ;;
        fri | friday) printf '5' ;;
        sat | saturday) printf '6' ;;
        *) return 1 ;;
    esac
}

# Validate launchd StartCalendarInterval field $2=$3 (Month 1-12, Day 1-31,
# Weekday 0-7, Hour 0-23, Minute 0-59) and emit its <key>/<integer> XML pair.
_launchd::cal_entry() {
    local _indent="$1" _key="$2" _val="$3" _err_prefix="$4"
    local _min _max
    case "${_key}" in
        Month) _min=1 _max=12 ;;
        Day) _min=1 _max=31 ;;
        Weekday) _min=0 _max=7 ;;
        Hour) _min=0 _max=23 ;;
        Minute) _min=0 _max=59 ;;
        *)
            restic-fleet::common::err "Unsupported launchd StartCalendarInterval key: '${_key}'"
            return 1
            ;;
    esac
    if ((_val < _min || _val > _max)); then
        restic-fleet::common::err "${_err_prefix} ${_key} out of range (${_min}-${_max}): ${_val}"
        return 1
    fi
    printf '%s    <key>%s</key>\n%s    <integer>%d</integer>' "${_indent}" "${_key}" "${_indent}" "${_val}"
}

# Convert one launchd Key=Int list, daily/weekly/monthly shorthand, or simple
# systemd OnCalendar expression ($1, indented by $2) into a plist <dict> block
# (ignoring optional seconds because StartCalendarInterval has minute precision).
_launchd::render_cal_dict_xml() {
    local _expr="$1" _indent="$2"
    local _trimmed _body="" _entry
    _trimmed="$(restic-fleet::common::trim_ws "${_expr}")"

    if [[ "${_trimmed}" == *=* ]]; then
        local -a _parts=()
        local IFS=','
        read -r -a _parts <<<"${_trimmed}" || true
        local _part _k _v _num
        for _part in ${_parts[@]+"${_parts[@]}"}; do
            _part="$(restic-fleet::common::trim_ws "${_part}")"
            [[ -n "${_part}" ]] || continue
            if [[ "${_part}" != *=* ]]; then
                restic-fleet::common::err "Invalid launchd calendar entry '${_part}' in '${_expr}'."
                return 1
            fi
            _k="$(restic-fleet::common::trim_ws "${_part%%=*}")"
            _v="$(restic-fleet::common::trim_ws "${_part#*=}")"
            if [[ ! "${_v}" =~ ^[0-9]+$ ]]; then
                restic-fleet::common::err "Launchd calendar key '${_k}' requires an integer value (got '${_v}')."
                return 1
            fi
            _num="$(_launchd::strip_leading_zeros "${_v}")"
            _entry="$(_launchd::cal_entry "${_indent}" "${_k}" "${_num}" "Launchd")" || return 1
            _body="$(_units_dsl::append_line "${_body}" "${_entry}")"
        done
    else
        local _month="" _day="" _wd="" _hour="" _min=""
        case "${_trimmed}" in
            daily)
                _hour="0"
                _min="0"
                ;;
            weekly)
                _wd="1"
                _hour="0"
                _min="0"
                ;;
            monthly)
                _day="1"
                _hour="0"
                _min="0"
                ;;
            *)
                local _dow_re='^([A-Za-z]+)[[:space:]]+\*-\*-\*[[:space:]]+'
                _dow_re+='([0-9]{1,2}):([0-9]{2})(:[0-9]{2})?$'
                local _md_re='^\*-([0-9]{1,2})-([0-9]{1,2})[[:space:]]+'
                _md_re+='([0-9]{1,2}):([0-9]{2})(:[0-9]{2})?$'
                if [[ "${_trimmed}" =~ ${_dow_re} ]]; then
                    _wd="$(_launchd::weekday_to_int "${BASH_REMATCH[1]}")" || {
                        restic-fleet::common::err "Unknown weekday in calendar expression: '${_trimmed}'"
                        return 1
                    }
                    _hour="$(_launchd::strip_leading_zeros "${BASH_REMATCH[2]}")"
                    _min="$(_launchd::strip_leading_zeros "${BASH_REMATCH[3]}")"
                elif [[ "${_trimmed}" =~ ^\*-\*-\*[[:space:]]+([0-9]{1,2}):([0-9]{2})(:[0-9]{2})?$ ]]; then
                    _hour="$(_launchd::strip_leading_zeros "${BASH_REMATCH[1]}")"
                    _min="$(_launchd::strip_leading_zeros "${BASH_REMATCH[2]}")"
                elif [[ "${_trimmed}" =~ ^\*-\*-([0-9]{1,2})[[:space:]]+([0-9]{1,2}):([0-9]{2})(:[0-9]{2})?$ ]]; then
                    _day="$(_launchd::strip_leading_zeros "${BASH_REMATCH[1]}")"
                    _hour="$(_launchd::strip_leading_zeros "${BASH_REMATCH[2]}")"
                    _min="$(_launchd::strip_leading_zeros "${BASH_REMATCH[3]}")"
                elif [[ "${_trimmed}" =~ ${_md_re} ]]; then
                    _month="$(_launchd::strip_leading_zeros "${BASH_REMATCH[1]}")"
                    _day="$(_launchd::strip_leading_zeros "${BASH_REMATCH[2]}")"
                    _hour="$(_launchd::strip_leading_zeros "${BASH_REMATCH[3]}")"
                    _min="$(_launchd::strip_leading_zeros "${BASH_REMATCH[4]}")"
                else
                    restic-fleet::common::err \
                        "Cannot convert calendar expression to launchd StartCalendarInterval: '${_trimmed}'"
                    return 1
                fi
                ;;
        esac

        local _field _fval
        for _field in Month Day Weekday Hour Minute; do
            case "${_field}" in
                Month) _fval="${_month}" ;;
                Day) _fval="${_day}" ;;
                Weekday) _fval="${_wd}" ;;
                Hour) _fval="${_hour}" ;;
                Minute) _fval="${_min}" ;;
            esac
            [[ -n "${_fval}" ]] || continue
            _entry="$(_launchd::cal_entry "${_indent}" "${_field}" "${_fval}" "Calendar")" || return 1
            _body="$(_units_dsl::append_line "${_body}" "${_entry}")"
        done
    fi

    if [[ -z "${_body}" ]]; then
        restic-fleet::common::err "Empty launchd calendar dictionary in '${_expr}'."
        return 1
    fi
    printf '%s<dict>\n%s\n%s</dict>' "${_indent}" "${_body}" "${_indent}"
}

# Render StartCalendarInterval XML for ';'-separated calendar spec $1 (a single
# <dict> for one schedule, or an <array> of <dict> elements for multiple).
_launchd::build_calendar_xml() {
    local -a _raw_dicts=() _dicts=()
    local IFS=';'
    read -r -a _raw_dicts <<<"$1" || true

    local _d _td _dict_xml
    for _d in ${_raw_dicts[@]+"${_raw_dicts[@]}"}; do
        _td="$(restic-fleet::common::trim_ws "${_d}")"
        [[ -n "${_td}" ]] || continue
        _dicts+=("${_td}")
    done

    if [[ "${#_dicts[@]}" -eq 0 ]]; then
        restic-fleet::common::err "Empty launchd StartCalendarInterval specification."
        return 1
    fi

    local _xml="    <key>StartCalendarInterval</key>"
    if [[ "${#_dicts[@]}" -eq 1 ]]; then
        _dict_xml="$(_launchd::render_cal_dict_xml "${_dicts[0]}" "    ")" || return 1
        _xml="$(_units_dsl::append_line "${_xml}" "${_dict_xml}")"
    else
        _xml="$(_units_dsl::append_line "${_xml}" "    <array>")"
        for _d in "${_dicts[@]}"; do
            _dict_xml="$(_launchd::render_cal_dict_xml "${_d}" "        ")" || return 1
            _xml="$(_units_dsl::append_line "${_xml}" "${_dict_xml}")"
        done
        _xml="$(_units_dsl::append_line "${_xml}" "    </array>")"
    fi
    printf '%s' "${_xml}"
}

# Print SCHED_CACHE_DIR for job ID $1 with _CACHE_USER_EFFECTIVE and/or job
# ID subdirectories appended per _CACHE_ISOLATION_EFFECTIVE.
_launchd::build_cache_dir_value() {
    local _path="${SCHED_CACHE_DIR}"
    if [[ "${_CACHE_ISOLATION_EFFECTIVE}" == "user" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env" ]]; then
        _path="${_path}/${_CACHE_USER_EFFECTIVE}"
    fi
    if [[ "${_CACHE_ISOLATION_EFFECTIVE}" == "env" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env" ]]; then
        _path="${_path}/$1"
    fi
    printf '%s' "${_path}"
}

# Assemble the plist EnvironmentVariables <dict> for job index $1: auto-inject
# LAUNCHD_PATH, LAUNCHD_LOG_*, SCHED_XDG_CACHE_HOME, and RESTIC_CACHE_DIR when
# absent from SCHED_ENVIRONMENT, then emit SCHED_ENVIRONMENT entries (with
# per-job --cache-dir overriding RESTIC_CACHE_DIR).
_launchd::build_env_xml() {
    local _idx="$1"
    local -a _keys=() _vals=()
    local -A _has_env=()
    local _i _job_cache_dir="${_JOB_KV_CACHE_DIR[_idx]:-}"

    for ((_i = 0; _i < ${#_ENV_KEYS[@]}; _i++)); do
        _has_env["${_ENV_KEYS[_i]}"]=1
    done

    if [[ -n "${LAUNCHD_PATH}" && -z "${_has_env[PATH]:-}" ]]; then
        _keys+=(PATH)
        _vals+=("${LAUNCHD_PATH}")
    fi
    if [[ -n "${LAUNCHD_LOG_DIR}" && -z "${_has_env[RESTIC_FLEET_LOG_DIR]:-}" ]]; then
        _keys+=(RESTIC_FLEET_LOG_DIR)
        _vals+=("${LAUNCHD_LOG_DIR}")
    fi
    if [[ -n "${LAUNCHD_LOG_MAX_BYTES}" && -z "${_has_env[RESTIC_FLEET_LOG_MAX_BYTES]:-}" ]]; then
        _keys+=(RESTIC_FLEET_LOG_MAX_BYTES)
        _vals+=("${LAUNCHD_LOG_MAX_BYTES}")
    fi
    if [[ -n "${LAUNCHD_LOG_MAX_GENERATIONS}" && -z "${_has_env[RESTIC_FLEET_LOG_MAX_GENERATIONS]:-}" ]]; then
        _keys+=(RESTIC_FLEET_LOG_MAX_GENERATIONS)
        _vals+=("${LAUNCHD_LOG_MAX_GENERATIONS}")
    fi
    if [[ -n "${SCHED_XDG_CACHE_HOME}" && -z "${_has_env[XDG_CACHE_HOME]:-}" ]]; then
        _keys+=(XDG_CACHE_HOME)
        _vals+=("${SCHED_XDG_CACHE_HOME}")
    fi
    if [[ -z "${_has_env[RESTIC_CACHE_DIR]:-}" ]]; then
        if [[ -n "${_job_cache_dir}" ]]; then
            _keys+=(RESTIC_CACHE_DIR)
            _vals+=("${_job_cache_dir}")
        elif [[ -n "${SCHED_CACHE_DIR}" ]]; then
            _keys+=(RESTIC_CACHE_DIR)
            _vals+=("$(_launchd::build_cache_dir_value "${_JOB_ID[_idx]}")")
        fi
    fi
    for ((_i = 0; _i < ${#_ENV_KEYS[@]}; _i++)); do
        _keys+=("${_ENV_KEYS[_i]}")
        if [[ "${_ENV_KEYS[_i]}" == "RESTIC_CACHE_DIR" && -n "${_job_cache_dir}" ]]; then
            _vals+=("${_job_cache_dir}")
        else
            _vals+=("${_ENV_VALS[_i]}")
        fi
    done

    [[ "${#_keys[@]}" -gt 0 ]] || return 0

    local _xml="    <key>EnvironmentVariables</key>"
    _xml="$(_units_dsl::append_line "${_xml}" "    <dict>")"
    for ((_i = 0; _i < ${#_keys[@]}; _i++)); do
        _xml="$(
            _units_dsl::append_line \
                "${_xml}" \
                "$(_launchd::plist_string_kv "        " "${_keys[_i]}" "${_vals[_i]}")"
        )"
    done
    _units_dsl::append_line "${_xml}" "    </dict>"
}

# Return 0 if LAUNCHD_EXTRA_XML already defines <key>EnvironmentVariables</key>
# so callers can prevent duplicate plist dictionary keys.
_launchd::has_env_xml() {
    grep -qE '<key>[[:space:]]*EnvironmentVariables[[:space:]]*</key>' <<<"${LAUNCHD_EXTRA_XML}"
}

# Print the launchctl domain target ('system' for launchd-daemon, or
# 'gui/<LAUNCHD_AGENT_UID|id -u>' for launchd-agent).
_launchd::domain() {
    if [[ "${SCHED_BACKEND}" == "launchd-daemon" ]]; then
        printf 'system'
    else
        printf 'gui/%s' "${LAUNCHD_AGENT_UID:-$(id -u)}"
    fi
}

# Apply launchd backend defaults and validate global cache/log/XML interactions.
# Sets default SCHED_UNIT_DIR (/Library/LaunchDaemons for launchd-daemon or
# "${HOME}/Library/LaunchAgents" for launchd-agent), defaults SCHED_FLOCK_BIN to
# /opt/homebrew/bin/flock, resolves LAUNCHD_LOG_DIR against _WORKDIR, and
# validates LAUNCHD_LOG_MAX_BYTES and LAUNCHD_LOG_MAX_GENERATIONS as
# non-negative integers when set.
# Runs _units_dsl::apply_cache_config_common and, when SCHED_CACHE_DIR uses 'user' or
# 'user-env' isolation, resolves _CACHE_USER_EFFECTIVE from SCHED_CACHE_USER,
# else LAUNCHD_DAEMON_USER (validated here) or 'root' for launchd-daemon, else
# "${USER:-$(id -un)}" for launchd-agent. Rejects LAUNCHD_EXTRA_XML containing
# <key>EnvironmentVariables</key> when SCHED_CACHE_DIR,
# SCHED_XDG_CACHE_HOME, LAUNCHD_LOG_DIR, LAUNCHD_LOG_MAX_BYTES,
# LAUNCHD_LOG_MAX_GENERATIONS, or LAUNCHD_PATH is set to avoid emitting
# duplicate plist keys.
# Globals:
#   SCHED_BACKEND, SCHED_UNIT_DIR, HOME, SCHED_FLOCK_BIN, LAUNCHD_LOG_DIR,
#   LAUNCHD_LOG_MAX_BYTES, LAUNCHD_LOG_MAX_GENERATIONS, LAUNCHD_PATH,
#   LAUNCHD_DAEMON_USER, LAUNCHD_EXTRA_XML, SCHED_CACHE_DIR, SCHED_CACHE_USER,
#   SCHED_XDG_CACHE_HOME, _CACHE_ISOLATION_EFFECTIVE, _CACHE_USER_EFFECTIVE,
#   USER.
# Outputs:
#   Writes an error message to stderr on invalid cache, log limit, user, or
#   duplicate XML configuration.
# Returns:
#   0 on success, 1 on validation failure.
restic-fleet::units::launchd::apply_defaults() {
    if [[ -z "${SCHED_UNIT_DIR:-}" ]]; then
        case "${SCHED_BACKEND}" in
            launchd-daemon) SCHED_UNIT_DIR="/Library/LaunchDaemons" ;;
            launchd-agent)
                if [[ -z "${HOME:-}" ]]; then
                    restic-fleet::common::err "HOME (or SCHED_UNIT_DIR) must be set for launchd-agent."
                    return 1
                fi
                SCHED_UNIT_DIR="${HOME}/Library/LaunchAgents"
                ;;
        esac
    fi
    if [[ -n "${LAUNCHD_LABEL_PREFIX}" ]] &&
        [[ ! "${LAUNCHD_LABEL_PREFIX}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ||
            "${LAUNCHD_LABEL_PREFIX}" == *..* ]]; then
        restic-fleet::common::err \
            "Invalid LAUNCHD_LABEL_PREFIX (expected alphanumeric, '.', '_', or '-' without '..'):" \
            "${LAUNCHD_LABEL_PREFIX}"
        return 1
    fi
    SCHED_FLOCK_BIN="${SCHED_FLOCK_BIN:-/opt/homebrew/bin/flock}"
    if [[ -n "${LAUNCHD_LOG_DIR}" ]]; then
        LAUNCHD_LOG_DIR="$(_units_dsl::resolve_against_workdir "${LAUNCHD_LOG_DIR}")"
    fi
    if [[ -n "${LAUNCHD_LOG_MAX_BYTES}" ]]; then
        _units_dsl::validate_nonneg_int "LAUNCHD_LOG_MAX_BYTES" "${LAUNCHD_LOG_MAX_BYTES}" || return 1
    fi
    if [[ -n "${LAUNCHD_LOG_MAX_GENERATIONS}" ]]; then
        _units_dsl::validate_nonneg_int "LAUNCHD_LOG_MAX_GENERATIONS" "${LAUNCHD_LOG_MAX_GENERATIONS}" || return 1
    fi

    _units_dsl::apply_cache_config_common || return 1
    if [[ -n "${SCHED_CACHE_DIR}" &&
        ("${_CACHE_ISOLATION_EFFECTIVE}" == "user" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env") ]]; then
        if [[ -n "${SCHED_CACHE_USER}" ]]; then
            _CACHE_USER_EFFECTIVE="${SCHED_CACHE_USER}"
        elif [[ "${SCHED_BACKEND}" == "launchd-daemon" ]]; then
            if [[ -n "${LAUNCHD_DAEMON_USER}" ]]; then
                _units_dsl::validate_cache_user "LAUNCHD_DAEMON_USER" "${LAUNCHD_DAEMON_USER}" || return 1
                _CACHE_USER_EFFECTIVE="${LAUNCHD_DAEMON_USER}"
            else
                _CACHE_USER_EFFECTIVE="root"
            fi
        else
            local _agent_user="${USER:-}"
            if [[ -z "${_agent_user}" ]]; then
                _agent_user="$(id -un 2>/dev/null || true)"
            fi
            if [[ -z "${_agent_user}" ]]; then
                restic-fleet::common::err \
                    "Unable to determine cache user for launchd-agent (set SCHED_CACHE_USER explicitly)."
                return 1
            fi
            _units_dsl::validate_cache_user "launchd-agent user" "${_agent_user}" || return 1
            _CACHE_USER_EFFECTIVE="${_agent_user}"
        fi
    fi

    if [[ -n "${SCHED_CACHE_DIR}" || -n "${SCHED_XDG_CACHE_HOME}" ||
        -n "${LAUNCHD_LOG_DIR}" || -n "${LAUNCHD_LOG_MAX_BYTES}" ||
        -n "${LAUNCHD_LOG_MAX_GENERATIONS}" || -n "${LAUNCHD_PATH}" ]] &&
        _launchd::has_env_xml; then
        restic-fleet::common::err \
            "Duplicate EnvironmentVariables block: do not define <key>EnvironmentVariables</key> in" \
            "LAUNCHD_EXTRA_XML when SCHED_CACHE_DIR, SCHED_XDG_CACHE_HOME, LAUNCHD_LOG_DIR," \
            "LAUNCHD_LOG_MAX_BYTES, LAUNCHD_LOG_MAX_GENERATIONS, or LAUNCHD_PATH is set."
        return 1
    fi
}

# Validate all declared jobs for launchd label uniqueness and cache safety.
# Rejects <key>EnvironmentVariables</key> in LAUNCHD_EXTRA_XML when
# SCHED_ENVIRONMENT defines entries or any job sets --cache-dir (to avoid
# duplicate plist dictionary keys), verifies each job ID is a safe single path
# segment when SCHED_CACHE_DIR uses 'env' or 'user-env' isolation, and ensures
# no two jobs resolve to the same launchd label.
# Globals:
#   SCHED_CACHE_DIR, _CACHE_ISOLATION_EFFECTIVE, _ENV_KEYS, _JOB_TYPE,
#   _JOB_ID, _JOB_KV_CACHE_DIR, _JOB_SOURCE_LOC, LAUNCHD_EXTRA_XML.
# Outputs:
#   Writes source-located error messages to stderr on invalid job config.
# Returns:
#   0 when all jobs pass validation, 1 on the first error.
restic-fleet::units::launchd::validate_jobs() {
    local -A _seen_keys=()
    local _i _lbl

    if [[ "${#_ENV_KEYS[@]}" -gt 0 ]] && _launchd::has_env_xml; then
        restic-fleet::common::err \
            "Duplicate EnvironmentVariables block: do not define <key>EnvironmentVariables</key> in" \
            "LAUNCHD_EXTRA_XML when SCHED_ENVIRONMENT is set."
        return 1
    fi

    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        if [[ -n "${SCHED_CACHE_DIR}" &&
            ("${_CACHE_ISOLATION_EFFECTIVE}" == "env" || "${_CACHE_ISOLATION_EFFECTIVE}" == "user-env") ]]; then
            _units_dsl::validate_cache_segment "${_JOB_SOURCE_LOC[_i]}" "${_JOB_ID[_i]}" || return 1
        fi
        if [[ -n "${_JOB_KV_CACHE_DIR[_i]}" ]] &&
            _launchd::has_env_xml; then
            restic-fleet::common::err \
                "${_JOB_SOURCE_LOC[_i]}: Duplicate EnvironmentVariables block: do not define" \
                "<key>EnvironmentVariables</key> in LAUNCHD_EXTRA_XML when --cache-dir is set."
            return 1
        fi

        _lbl="$(_launchd::job_label "${_i}")"
        if [[ ! "${_lbl}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || "${_lbl}" == *..* ]]; then
            if [[ -n "${_JOB_KV_LABEL[_i]}" ]]; then
                restic-fleet::common::err \
                    "${_JOB_SOURCE_LOC[_i]}: Invalid --label (expected alphanumeric, '.', '_', or '-' without '..'):" \
                    "${_lbl}"
            else
                restic-fleet::common::err \
                    "${_JOB_SOURCE_LOC[_i]}: Invalid launchd label (check LAUNCHD_LABEL_PREFIX and job name):" \
                    "${_lbl}"
            fi
            return 1
        fi
        if [[ -n "${_seen_keys[${_lbl}]:-}" ]]; then
            restic-fleet::common::err "${_JOB_SOURCE_LOC[_i]}: Duplicate launchd label: ${_lbl}"
            return 1
        fi
        _seen_keys["${_lbl}"]=1
    done
}

# Report whether a backup job will invoke `restic-fleet stats` via --with-stats.
# Used by src/lib/commands/units/manage.sh check to decide whether stats execution is
# required. True when --with-stats was set on the job, or when neither
# --with-stats nor --no-with-stats was set and SCHED_STATS_ENABLED is 'true'.
# Globals:
#   _JOB_KV_WITH_STATS, SCHED_STATS_ENABLED.
# Arguments:
#   $1  Zero-based job index (expected to reference a backup job).
# Returns:
#   0 when stats execution is required, 1 otherwise.
restic-fleet::units::launchd::backup_requires_stats() {
    local _idx="$1"
    [[ "${_JOB_KV_WITH_STATS[_idx]}" == "true" ]] ||
        [[ -z "${_JOB_KV_WITH_STATS[_idx]}" && "${SCHED_STATS_ENABLED}" == "true" ]]
}

# Render one launchd plist file per declared job into a staging directory.
# Builds each job's label, optional UserName (launchd-daemon + LAUNCHD_DAEMON_USER
# only), optional WorkingDirectory (per-job --working-dir over
# SCHED_WORKING_DIR), ProgramArguments (optional SCHED_EXEC_WRAPPER, optional
# SCHED_FLOCK_BIN/SCHED_FLOCK_FILE unless --no-flock, custom command or
# "${_BIN_DIR}/restic-<type>" with launchd-mode flags), EnvironmentVariables,
# StartCalendarInterval, StandardOutPath/StandardErrorPath (both pointing to
# "<LAUNCHD_LOG_DIR>/<label>.log" when LAUNCHD_LOG_DIR is set), and trimmed
# LAUNCHD_EXTRA_XML. Renders src/lib/commands/units/templates/launchd/job.plist.tmpl via
# _RENDER_AWK with omit_empty_lines=1 and sets mode 0644.
# Globals:
#   _REPO_ROOT, _RENDER_AWK, _BIN_DIR, SCHED_BACKEND, SCHED_CONFIG_DIR,
#   LAUNCHD_DAEMON_USER, LAUNCHD_LOG_DIR, LAUNCHD_EXTRA_XML, SCHED_WORKING_DIR,
#   SCHED_EXEC_WRAPPER, SCHED_FLOCK_BIN, SCHED_FLOCK_FILE, _JOB_TYPE, _JOB_ID,
#   _JOB_FROM_ENV, _JOB_COMMAND, _JOB_CALENDAR, _JOB_KV_WORKING_DIR,
#   _JOB_KV_FLOCK, _SHELL_WORDS, _EXTRA_ARGS_ARR.
# Arguments:
#   $1  Staging directory path (created by the caller).
# Outputs:
#   Writes "<stage>/<label>.plist" (mode 0644) for each job; errors to stderr.
# Returns:
#   0 on success, 1 if command splitting, argument building, or calendar
#   conversion fails.
restic-fleet::units::launchd::render() {
    local _stage="$1"
    local _tmpl_dir="${_UNITS_DIR}/templates/launchd"
    local _extra_xml _user_xml="" _i

    _extra_xml="$(_units_dsl::trim_blank_edges "${LAUNCHD_EXTRA_XML}")"
    if [[ "${SCHED_BACKEND}" == "launchd-daemon" && -n "${LAUNCHD_DAEMON_USER}" ]]; then
        _user_xml="$(_launchd::plist_string_kv "    " "UserName" "${LAUNCHD_DAEMON_USER}")"
    fi

    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        local _type="${_JOB_TYPE[_i]}" _id="${_JOB_ID[_i]}" _label _label_xml _env_xml
        local _wd="${_JOB_KV_WORKING_DIR[_i]:-${SCHED_WORKING_DIR}}" _wd_xml=""
        local _prog_xml="" _arg _cal_xml _log_xml="" _log_path
        local -a _prog_args=()

        _label="$(_launchd::job_label "${_i}")"
        _env_xml="$(_launchd::build_env_xml "${_i}")"
        if [[ -n "${_wd}" ]]; then
            _wd_xml="$(_launchd::plist_string_kv "    " "WorkingDirectory" "${_wd}")"
        fi

        if [[ -n "${SCHED_EXEC_WRAPPER}" ]]; then
            _launchd::split_shell_words "${SCHED_EXEC_WRAPPER}" || return 1
            _prog_args+=(${_SHELL_WORDS[@]+"${_SHELL_WORDS[@]}"})
        fi
        if [[ -n "${SCHED_FLOCK_FILE}" && "${_JOB_KV_FLOCK[_i]}" != "false" ]]; then
            _prog_args+=("${SCHED_FLOCK_BIN}" "${SCHED_FLOCK_FILE}")
        fi

        if [[ "${_type}" == "custom" ]]; then
            _launchd::split_shell_words "${_JOB_COMMAND[_i]}" || return 1
            if [[ "${#_SHELL_WORDS[@]}" -eq 0 ]]; then
                restic-fleet::common::err "Custom job '${_id}' produced empty command arguments."
                return 1
            fi
            _prog_args+=("${_SHELL_WORDS[@]}")
        else
            case "${_type}" in
                backup)
                    _prog_args+=(
                        "${_BIN_DIR}/restic-fleet" backup
                        --config-dir "${SCHED_CONFIG_DIR}" --instance "${_id}"
                    )
                    ;;
                check | prune)
                    _prog_args+=(
                        "${_BIN_DIR}/restic-fleet" "${_type}"
                        --env-file "${SCHED_CONFIG_DIR}/.env.restic.${_id}"
                    )
                    ;;
                copy)
                    _prog_args+=(
                        "${_BIN_DIR}/restic-fleet" copy
                        --env-file "${SCHED_CONFIG_DIR}/.env.restic.${_id}"
                        --from-env-file "${SCHED_CONFIG_DIR}/.env.restic.${_JOB_FROM_ENV[_i]}"
                    )
                    ;;
            esac
            _units_dsl::build_job_extra_args_array "${_i}" "launchd" || return 1
            _prog_args+=(${_EXTRA_ARGS_ARR[@]+"${_EXTRA_ARGS_ARR[@]}"})
        fi

        for _arg in "${_prog_args[@]}"; do
            _prog_xml="$(
                _units_dsl::append_line \
                    "${_prog_xml}" \
                    "        <string>$(_launchd::xml_escape "${_arg}")</string>"
            )"
        done

        _cal_xml="$(_launchd::build_calendar_xml "${_JOB_CALENDAR[_i]}")" || return 1

        if [[ -n "${LAUNCHD_LOG_DIR}" ]]; then
            _log_path="${LAUNCHD_LOG_DIR%/}/${_label}.log"
            _log_xml="$(_launchd::plist_string_kv "    " "StandardOutPath" "${_log_path}")"
            _log_xml="$(
                _units_dsl::append_line \
                    "${_log_xml}" \
                    "$(_launchd::plist_string_kv "    " "StandardErrorPath" "${_log_path}")"
            )"
        fi

        _label_xml="$(_launchd::xml_escape "${_label}")"
        LABEL="${_label_xml}" \
            USER_NAME_XML="${_user_xml}" \
            WORKING_DIRECTORY_XML="${_wd_xml}" \
            PROGRAM_ARGUMENTS_XML="${_prog_xml}" \
            ENVIRONMENT_VARIABLES_XML="${_env_xml}" \
            START_CALENDAR_INTERVAL_XML="${_cal_xml}" \
            LOG_PATHS_XML="${_log_xml}" \
            EXTRA_PLIST_XML="${_extra_xml}" \
            awk -f "${_RENDER_AWK}" -v omit_empty_lines=1 \
            "${_tmpl_dir}/job.plist.tmpl" \
            >"${_stage}/${_label}.plist"
        chmod 0644 "${_stage}/${_label}.plist"
    done
}

# Validate every staged *.plist file listed in _RENDERED_FILES.
# Prefers native macOS 'plutil -lint' when available and falls back to
# 'xmllint --nonet --noout' on hosts without plutil (such as Linux CI/dev).
# Fails if neither validator is installed so malformed plists are never
# silently accepted or installed.
# Globals:
#   _RENDERED_FILES  Relative unit paths collected from the staging directory.
# Arguments:
#   $1  Staging directory containing the rendered plist files.
# Outputs:
#   Writes an error message to stderr on validation failure or missing tool.
# Returns:
#   0 when all staged plists are valid, 1 otherwise.
restic-fleet::units::launchd::validate_staged() {
    local stage="$1"
    local rel plist
    for rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
        [[ "${rel}" == *.plist ]] || continue
        plist="${stage}/${rel}"
        if command -v plutil >/dev/null 2>&1; then
            if ! plutil -lint "${plist}" >/dev/null; then
                restic-fleet::common::err "plutil -lint failed for ${rel}"
                return 1
            fi
        elif command -v xmllint >/dev/null 2>&1; then
            if ! xmllint --nonet --noout "${plist}" >/dev/null 2>&1; then
                restic-fleet::common::err "xmllint validation failed for ${rel}"
                return 1
            fi
        else
            restic-fleet::common::err "Neither plutil nor xmllint is available to validate launchd plist: ${rel}"
            return 1
        fi
    done
}

# Boot out a previously managed plist that was removed from the manifest.
# Called by manage.sh install before deleting each orphaned unit file
# when --destdir is empty. Ignores non-*.plist entries and suppresses bootout
# errors (for instance when the orphan is already unloaded).
# Globals:
#   _TARGET_UNIT_DIR  Live launchd directory holding installed plists.
# Arguments:
#   $1  Relative path of the orphaned unit file.
# Returns:
#   0 always.
restic-fleet::units::launchd::disable_orphan_live() {
    local _rel="$1"
    [[ "${_rel}" == *.plist ]] || return 0
    local _domain
    _domain="$(_launchd::domain)"
    launchctl bootout "${_domain}" "${_TARGET_UNIT_DIR%/}/${_rel}" 2>/dev/null || true
}

# Post-install hook required by the manage.sh backend contract.
# No-op on launchd because there is no global daemon-reload step; jobs are
# loaded explicitly via enable_live.
# Returns:
#   0 always.
restic-fleet::units::launchd::post_install_live() {
    return 0
}

# Load and enable all declared jobs in the active launchctl domain.
# Runs bootout first (suppressing errors when a job is not yet loaded) so
# re-enabling refreshes the in-memory definition, then runs bootstrap and
# enable without suppressing errors so load failures fail fast.
# Globals:
#   _TARGET_UNIT_DIR, _JOB_TYPE (and label globals via _launchd::job_label).
# Returns:
#   0 if all jobs load and enable cleanly, or non-zero from launchctl
#   bootstrap/enable on failure.
restic-fleet::units::launchd::enable_live() {
    local _domain _i _label _plist
    _domain="$(_launchd::domain)"
    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        _label="$(_launchd::job_label "${_i}")"
        _plist="${_TARGET_UNIT_DIR%/}/${_label}.plist"
        launchctl bootout "${_domain}" "${_plist}" 2>/dev/null || true
        launchctl bootstrap "${_domain}" "${_plist}"
        launchctl enable "${_domain}/${_label}"
    done
}

# Disable and boot out all declared jobs from the active launchctl domain.
# Errors from launchctl disable/bootout are suppressed so disabling remains
# idempotent when jobs are already stopped or unloaded.
# Globals:
#   _TARGET_UNIT_DIR, _JOB_TYPE (and label globals via _launchd::job_label).
# Returns:
#   0 always.
restic-fleet::units::launchd::disable_live() {
    local _domain _i _label _plist
    _domain="$(_launchd::domain)"
    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        _label="$(_launchd::job_label "${_i}")"
        _plist="${_TARGET_UNIT_DIR%/}/${_label}.plist"
        launchctl disable "${_domain}/${_label}" 2>/dev/null || true
        launchctl bootout "${_domain}" "${_plist}" 2>/dev/null || true
    done
}

# Print launchctl service status for every declared job in the active domain.
# Propagates any non-zero exit status from launchctl print (for example when a
# job is not loaded).
# Globals:
#   _JOB_TYPE (and label globals via _launchd::job_label).
# Outputs:
#   Writes launchctl print output for each job.
# Returns:
#   0 if launchctl print succeeds for all jobs, non-zero otherwise.
restic-fleet::units::launchd::status_live() {
    local _domain _i _label
    _domain="$(_launchd::domain)"
    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        _label="$(_launchd::job_label "${_i}")"
        launchctl print "${_domain}/${_label}"
    done
}

# Disable and boot out each listed plist prior to removal during uninstall.
# Skips non-*.plist paths and strips the .plist suffix to derive the job
# label for launchctl disable. Suppresses launchctl errors so uninstall
# succeeds even when jobs were already disabled or unloaded.
# Globals:
#   _TARGET_UNIT_DIR  Live launchd directory holding installed plists.
# Arguments:
#   $@  Relative paths of unit files being uninstalled.
# Returns:
#   0 always.
restic-fleet::units::launchd::uninstall_live() {
    local _domain _r _lbl
    _domain="$(_launchd::domain)"
    for _r in "$@"; do
        [[ "${_r}" == *.plist ]] || continue
        _lbl="${_r%.plist}"
        launchctl disable "${_domain}/${_lbl}" 2>/dev/null || true
        launchctl bootout "${_domain}" "${_TARGET_UNIT_DIR%/}/${_r}" 2>/dev/null || true
    done
}

# Post-uninstall hook required by the manage.sh backend contract.
# No-op on launchd because launchctl needs no global reload after removal.
# Returns:
#   0 always.
restic-fleet::units::launchd::post_uninstall_live() {
    return 0
}
