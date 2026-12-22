# shellcheck shell=bash
#
# Declarative manifest DSL and shared state for restic-fleet scheduler units.
#
# Role:
#   Defines the configuration globals, parallel job arrays, validation helpers,
#   and restic-fleet::job::* declarations sourced by .conf.restic-fleet manifests
#   via scripts/manage-units.sh and shared by the systemd and launchd backends.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_UNITS_DSL_LOADED so repeated sourcing is a no-op. Automatically
#   sources src/lib/common.sh (two directories up) if not already loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   Internal runner state:  _REPO_ROOT, _RENDER_AWK, _SUBCMD, _CONFIG_PATH,
#                           _WORKDIR, _PREFIX, _BIN_DIR, _DESTDIR, _OUTPUT_DIR,
#                           _BACKEND_MODULE, _TARGET_UNIT_DIR,
#                           _EFFECTIVE_MANIFEST, _TMP_WORK, _MANIFEST_SOURCE,
#                           _MANIFEST_ERRORS, _CACHE_ISOLATION_EFFECTIVE,
#                           _CACHE_USER_EFFECTIVE.
#   Manifest settings:      SCHED_BACKEND, SCHED_CONFIG_DIR, SCHED_UNIT_DIR,
#                           SCHED_MANIFEST_FILE, SCHED_WORKING_DIR,
#                           SCHED_STATS_ENABLED, SCHED_*, SYSTEMD_*,
#                           LAUNCHD_*.
#   Parsed env arrays:      _ENV_KEYS and _ENV_VALS (parallel arrays parsed from
#                           SCHED_ENVIRONMENT).
#   Parallel job arrays:    _JOB_TYPE, _JOB_SCHEDULE, _JOB_ID, _JOB_FROM_ENV,
#                           _JOB_CALENDAR, _JOB_COMMAND, _JOB_DESC, _JOB_KV_*,
#                           _JOB_SOURCE_LOC (one index per declared job).
#   Shared scratch arrays:  _EXTRA_ARGS_ARR (output of
#                           _build_job_extra_args_array) and _RENDERED_FILES
#                           (relative unit paths collected after rendering).
#
# Compatibility:
#   Requires Bash 4.1+ (uses declare -A associative arrays in
#   _parse_service_environment and ${arr[@]+"${arr[@]}"} guards for set -u on
#   Bash < 4.4). Avoids GNU-only sed/awk extensions and local -n namerefs.

if [[ -n "${_RESTIC_FLEET_UNITS_DSL_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_UNITS_DSL_LOADED=1

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    _restic_fleet_units_dsl_src="${BASH_SOURCE[0]}"
    if [[ "${_restic_fleet_units_dsl_src}" == */* ]]; then
        _restic_fleet_units_dsl_dir="$(cd -P "${_restic_fleet_units_dsl_src%/*}" && pwd -P)"
    else
        _restic_fleet_units_dsl_dir="$(pwd -P)"
    fi
    _restic_fleet_units_dsl_root="$(cd -P "${_restic_fleet_units_dsl_dir}/../.." && pwd -P)"
    # shellcheck source=src/lib/common.sh
    source "${_restic_fleet_units_dsl_root}/src/lib/common.sh"
    unset _restic_fleet_units_dsl_src _restic_fleet_units_dsl_dir _restic_fleet_units_dsl_root
fi

# Internal runner state shared with manage-units.sh and scheduler backends.
_REPO_ROOT="${_REPO_ROOT:-}"
_RENDER_AWK="${_RENDER_AWK:-}"
_SUBCMD="${_SUBCMD:-}"
_CONFIG_PATH="${_CONFIG_PATH:-}"
_WORKDIR="${_WORKDIR:-}"
_PREFIX="${_PREFIX:-/usr/local}"
_BIN_DIR="${_BIN_DIR:-/usr/local/bin}"
_DESTDIR="${_DESTDIR:-}"
_OUTPUT_DIR="${_OUTPUT_DIR:-}"
_BACKEND_MODULE="${_BACKEND_MODULE:-}"
_TARGET_UNIT_DIR="${_TARGET_UNIT_DIR:-}"
_EFFECTIVE_MANIFEST="${_EFFECTIVE_MANIFEST:-}"
_TMP_WORK="${_TMP_WORK:-}"
_MANIFEST_SOURCE="${_MANIFEST_SOURCE:-}"
_MANIFEST_ERRORS="${_MANIFEST_ERRORS:-0}"
_CACHE_ISOLATION_EFFECTIVE="${_CACHE_ISOLATION_EFFECTIVE:-}"
_CACHE_USER_EFFECTIVE="${_CACHE_USER_EFFECTIVE:-}"

# Public manifest variables populated when sourcing a .conf.restic-fleet file.
# Note: LAUNCHD_AGENT_UID is initialized once here and intentionally kept across
# restic-fleet::units::dsl::reset so callers/tests can pin a target UID.
SCHED_BACKEND="${SCHED_BACKEND:-}"
SCHED_CONFIG_DIR="${SCHED_CONFIG_DIR:-}"
SCHED_UNIT_DIR="${SCHED_UNIT_DIR:-}"
SCHED_MANIFEST_FILE="${SCHED_MANIFEST_FILE:-}"
SCHED_FLOCK_BIN="${SCHED_FLOCK_BIN:-}"
SCHED_FLOCK_FILE="${SCHED_FLOCK_FILE:-}"
SYSTEMD_UNIT_AFTER="${SYSTEMD_UNIT_AFTER:-}"
SCHED_EXEC_WRAPPER="${SCHED_EXEC_WRAPPER:-}"
SYSTEMD_TIMEOUT="${SYSTEMD_TIMEOUT:-}"
SYSTEMD_219_JITTER_MIN="${SYSTEMD_219_JITTER_MIN:-}"
SYSTEMD_219_JITTER_MAX="${SYSTEMD_219_JITTER_MAX:-}"
SYSTEMD_RANDOMIZED_DELAY="${SYSTEMD_RANDOMIZED_DELAY:-}"
SYSTEMD_UNIT_EXTRA="${SYSTEMD_UNIT_EXTRA:-}"
SYSTEMD_TIMER_UNIT_EXTRA="${SYSTEMD_TIMER_UNIT_EXTRA:-}"
SYSTEMD_USER_CONDITION_USER="${SYSTEMD_USER_CONDITION_USER:-true}"
SYSTEMD_SERVICE_EXTRA="${SYSTEMD_SERVICE_EXTRA:-}"
SCHED_ENVIRONMENT="${SCHED_ENVIRONMENT:-}"
SCHED_WORKING_DIR="${SCHED_WORKING_DIR:-}"
SYSTEMD_SERVICE_INSTALL="${SYSTEMD_SERVICE_INSTALL:-}"
SYSTEMD_RESTART="${SYSTEMD_RESTART:-}"
SYSTEMD_RESTART_SEC="${SYSTEMD_RESTART_SEC:-}"
SYSTEMD_START_LIMIT_BURST="${SYSTEMD_START_LIMIT_BURST:-}"
SYSTEMD_START_LIMIT_INTERVAL_SEC="${SYSTEMD_START_LIMIT_INTERVAL_SEC:-}"
SCHED_CACHE_DIR="${SCHED_CACHE_DIR:-}"
SCHED_CACHE_ISOLATION="${SCHED_CACHE_ISOLATION:-}"
SCHED_CACHE_USER="${SCHED_CACHE_USER:-}"
SCHED_XDG_CACHE_HOME="${SCHED_XDG_CACHE_HOME:-}"
SYSTEMD_TIMER_PERSISTENT="${SYSTEMD_TIMER_PERSISTENT:-}"
SYSTEMD_TIMER_ON_BOOT_SEC="${SYSTEMD_TIMER_ON_BOOT_SEC:-}"
SYSTEMD_TIMER_ACCURACY_SEC="${SYSTEMD_TIMER_ACCURACY_SEC:-}"
SYSTEMD_TIMER_WANTED_BY="${SYSTEMD_TIMER_WANTED_BY:-timers.target}"
SCHED_STATS_ENABLED="${SCHED_STATS_ENABLED:-true}"
SYSTEMD_STATS_WANTED_BY="${SYSTEMD_STATS_WANTED_BY:-restic-backup@%i.service}"
LAUNCHD_LABEL_PREFIX="${LAUNCHD_LABEL_PREFIX:-local.restic}"
LAUNCHD_DAEMON_USER="${LAUNCHD_DAEMON_USER:-}"
LAUNCHD_LOG_DIR="${LAUNCHD_LOG_DIR:-}"
LAUNCHD_LOG_MAX_BYTES="${LAUNCHD_LOG_MAX_BYTES:-}"
LAUNCHD_LOG_MAX_GENERATIONS="${LAUNCHD_LOG_MAX_GENERATIONS:-}"
LAUNCHD_PATH="${LAUNCHD_PATH:-}"
LAUNCHD_EXTRA_XML="${LAUNCHD_EXTRA_XML:-}"
LAUNCHD_AGENT_UID="${LAUNCHD_AGENT_UID:-}"

# Indexed arrays initialized only when undeclared so re-sourcing preserves state.
# _JOB_* arrays remain strictly aligned by index across every registered job.
# Multi-valued fields (_JOB_KV_TAGS, _JOB_KV_HOSTS, _JOB_KV_EXTRA_ARGS) store
# newline-delimited entries because Bash has no nested arrays.
if ! declare -p _ENV_KEYS >/dev/null 2>&1; then _ENV_KEYS=(); fi
if ! declare -p _ENV_VALS >/dev/null 2>&1; then _ENV_VALS=(); fi
if ! declare -p _JOB_TYPE >/dev/null 2>&1; then _JOB_TYPE=(); fi
if ! declare -p _JOB_SCHEDULE >/dev/null 2>&1; then _JOB_SCHEDULE=(); fi
if ! declare -p _JOB_ID >/dev/null 2>&1; then _JOB_ID=(); fi
if ! declare -p _JOB_FROM_ENV >/dev/null 2>&1; then _JOB_FROM_ENV=(); fi
if ! declare -p _JOB_CALENDAR >/dev/null 2>&1; then _JOB_CALENDAR=(); fi
if ! declare -p _JOB_COMMAND >/dev/null 2>&1; then _JOB_COMMAND=(); fi
if ! declare -p _JOB_DESC >/dev/null 2>&1; then _JOB_DESC=(); fi
if ! declare -p _JOB_KV_RAND_DELAY >/dev/null 2>&1; then _JOB_KV_RAND_DELAY=(); fi
if ! declare -p _JOB_KV_PERSISTENT >/dev/null 2>&1; then _JOB_KV_PERSISTENT=(); fi
if ! declare -p _JOB_KV_ON_BOOT >/dev/null 2>&1; then _JOB_KV_ON_BOOT=(); fi
if ! declare -p _JOB_KV_ACCURACY >/dev/null 2>&1; then _JOB_KV_ACCURACY=(); fi
if ! declare -p _JOB_KV_WITH_STATS >/dev/null 2>&1; then _JOB_KV_WITH_STATS=(); fi
if ! declare -p _JOB_KV_TAGS >/dev/null 2>&1; then _JOB_KV_TAGS=(); fi
if ! declare -p _JOB_KV_HOSTS >/dev/null 2>&1; then _JOB_KV_HOSTS=(); fi
if ! declare -p _JOB_KV_EXTRA_ARGS >/dev/null 2>&1; then _JOB_KV_EXTRA_ARGS=(); fi
if ! declare -p _JOB_KV_TIMEOUT >/dev/null 2>&1; then _JOB_KV_TIMEOUT=(); fi
if ! declare -p _JOB_KV_WORKING_DIR >/dev/null 2>&1; then _JOB_KV_WORKING_DIR=(); fi
if ! declare -p _JOB_KV_CACHE_DIR >/dev/null 2>&1; then _JOB_KV_CACHE_DIR=(); fi
if ! declare -p _JOB_KV_FLOCK >/dev/null 2>&1; then _JOB_KV_FLOCK=(); fi
if ! declare -p _JOB_KV_LABEL >/dev/null 2>&1; then _JOB_KV_LABEL=(); fi
if ! declare -p _JOB_SOURCE_LOC >/dev/null 2>&1; then _JOB_SOURCE_LOC=(); fi
if ! declare -p _EXTRA_ARGS_ARR >/dev/null 2>&1; then _EXTRA_ARGS_ARR=(); fi
if ! declare -p _RENDERED_FILES >/dev/null 2>&1; then _RENDERED_FILES=(); fi

# Resolve path $1 against _WORKDIR (handling "/" without double slashes) and
# strip trailing slashes; emit nothing when $1 is empty.
_resolve_against_workdir() {
    local _p="${1:-}"
    if [[ -z "${_p}" ]]; then
        return 0
    fi
    if [[ "${_p}" == /* ]]; then
        restic-fleet::common::strip_slashes "${_p}"
    elif [[ "${_WORKDIR}" == "/" ]]; then
        restic-fleet::common::strip_slashes "/${_p}"
    else
        restic-fleet::common::strip_slashes "${_WORKDIR}/${_p}"
    fi
}

# Prefix path $1 with _DESTDIR when non-empty, inserting a separating slash
# only when $1 is relative.
_prepend_destdir() {
    local _path="$1"
    if [[ -z "${_DESTDIR}" ]]; then
        printf '%s' "${_path}"
        return 0
    fi
    if [[ "${_path}" == /* ]]; then
        printf '%s%s' "${_DESTDIR}" "${_path}"
    else
        printf '%s/%s' "${_DESTDIR}" "${_path}"
    fi
}

# Strip leading and trailing blank lines from $1 while keeping interior
# indentation, passing input via ENVIRON so awk never mangles backslashes.
_trim_blank_edges() {
    local _raw="${1:-}"
    _RAW_IN="${_raw}" awk 'BEGIN {
        n = split(ENVIRON["_RAW_IN"], lines, "\n")
        start = 1
        while (start <= n && lines[start] ~ /^[ \t]*$/) {
            start++
        }
        stop = n
        while (stop >= start && lines[stop] ~ /^[ \t]*$/) {
            stop--
        }
        for (i = start; i <= stop; i++) {
            if (i > start) {
                printf "\n"
            }
            printf "%s", lines[i]
        }
    }'
}

# Join strings $1 and $2 with a newline, omitting the separator when either
# side is empty.
_append_line() {
    local _cur="$1"
    local _add="$2"
    if [[ -z "${_add}" ]]; then
        printf '%s' "${_cur}"
    elif [[ -z "${_cur}" ]]; then
        printf '%s' "${_add}"
    else
        printf '%s\n%s' "${_cur}" "${_add}"
    fi
}

# Validate that setting $1 holds the literal string 'true' or 'false'.
_validate_bool() {
    local _name="$1"
    local _val="$2"
    case "${_val}" in
        true | false) return 0 ;;
        *)
            restic-fleet::common::err "${_name} must be 'true' or 'false' (got '${_val}')."
            return 1
            ;;
    esac
}

# Validate that a manifest setting holds a non-negative base-10 integer.
_validate_nonneg_int() {
    local _name="$1"
    local _val="$2"
    if [[ "${_val}" == *$'\n'* || "${_val}" == *$'\r'* || ! "${_val}" =~ ^[0-9]+$ ]]; then
        restic-fleet::common::err "${_name} must be a non-negative integer (got '${_val}')."
        return 1
    fi
}

# Reset manifest settings and parallel job arrays before sourcing a manifest.
# Clears prior state so repeated loads in one process (such as Bats tests) do
# not leak settings or jobs across manifests. Uses unset for SCHED_UNIT_DIR,
# SCHED_MANIFEST_FILE, SYSTEMD_UNIT_AFTER, and SCHED_FLOCK_BIN so backends can distinguish
# "omitted" from "explicitly set to empty" (SYSTEMD_UNIT_AFTER is currently checked
# with +x, so SYSTEMD_UNIT_AFTER="" disables the default network-online.target
# dependency on systemd backends).
# Preserves caller-set LAUNCHD_AGENT_UID across resets and initializes
# _MANIFEST_SOURCE and _MANIFEST_ERRORS for source-located error reporting.
# Globals:
#   All public manifest settings (except LAUNCHD_AGENT_UID), _BACKEND_MODULE,
#   _MANIFEST_SOURCE, _MANIFEST_ERRORS, _CACHE_ISOLATION_EFFECTIVE,
#   _CACHE_USER_EFFECTIVE, _ENV_KEYS, _ENV_VALS, and all _JOB_* arrays.
# Arguments:
#   $1  Manifest file path used in diagnostics (optional; defaults to empty).
# Returns:
#   0 always.
restic-fleet::units::dsl::reset() {
    local _source_path="${1:-}"

    SCHED_BACKEND=""
    SCHED_CONFIG_DIR=""
    unset SCHED_UNIT_DIR SCHED_MANIFEST_FILE SYSTEMD_UNIT_AFTER SCHED_FLOCK_BIN
    SCHED_FLOCK_FILE=""
    SCHED_EXEC_WRAPPER=""
    SYSTEMD_TIMEOUT=""
    SYSTEMD_219_JITTER_MIN=""
    SYSTEMD_219_JITTER_MAX=""
    SYSTEMD_RANDOMIZED_DELAY=""
    SYSTEMD_UNIT_EXTRA=""
    SYSTEMD_TIMER_UNIT_EXTRA=""
    SYSTEMD_USER_CONDITION_USER="true"
    SYSTEMD_SERVICE_EXTRA=""
    SCHED_ENVIRONMENT=""
    SCHED_WORKING_DIR=""
    SYSTEMD_SERVICE_INSTALL=""
    SYSTEMD_RESTART=""
    SYSTEMD_RESTART_SEC=""
    SYSTEMD_START_LIMIT_BURST=""
    SYSTEMD_START_LIMIT_INTERVAL_SEC=""
    SCHED_CACHE_DIR=""
    SCHED_CACHE_ISOLATION=""
    SCHED_CACHE_USER=""
    SCHED_XDG_CACHE_HOME=""
    SYSTEMD_TIMER_PERSISTENT=""
    SYSTEMD_TIMER_ON_BOOT_SEC=""
    SYSTEMD_TIMER_ACCURACY_SEC=""
    SYSTEMD_TIMER_WANTED_BY="timers.target"
    SCHED_STATS_ENABLED="true"
    SYSTEMD_STATS_WANTED_BY="restic-backup@%i.service"
    LAUNCHD_LABEL_PREFIX="local.restic"
    LAUNCHD_DAEMON_USER=""
    LAUNCHD_LOG_DIR=""
    LAUNCHD_LOG_MAX_BYTES=""
    LAUNCHD_LOG_MAX_GENERATIONS=""
    LAUNCHD_PATH=""
    LAUNCHD_EXTRA_XML=""

    _BACKEND_MODULE=""
    _MANIFEST_SOURCE="${_source_path}"
    _MANIFEST_ERRORS=0
    _CACHE_ISOLATION_EFFECTIVE=""
    _CACHE_USER_EFFECTIVE=""
    _ENV_KEYS=()
    _ENV_VALS=()
    _JOB_TYPE=()
    _JOB_SCHEDULE=()
    _JOB_ID=()
    _JOB_FROM_ENV=()
    _JOB_CALENDAR=()
    _JOB_COMMAND=()
    _JOB_DESC=()
    _JOB_KV_RAND_DELAY=()
    _JOB_KV_PERSISTENT=()
    _JOB_KV_ON_BOOT=()
    _JOB_KV_ACCURACY=()
    _JOB_KV_WITH_STATS=()
    _JOB_KV_TAGS=()
    _JOB_KV_HOSTS=()
    _JOB_KV_EXTRA_ARGS=()
    _JOB_KV_TIMEOUT=()
    _JOB_KV_WORKING_DIR=()
    _JOB_KV_CACHE_DIR=()
    _JOB_KV_FLOCK=()
    _JOB_KV_LABEL=()
    _JOB_SOURCE_LOC=()
}

# Parse SCHED_ENVIRONMENT KEY=VALUE lines into parallel _ENV_KEYS and
# _ENV_VALS arrays, validating POSIX identifiers and updating duplicate keys
# in place so later definitions win without duplicating rendered entries.
_parse_service_environment() {
    _ENV_KEYS=()
    _ENV_VALS=()
    local _raw="${SCHED_ENVIRONMENT:-}"
    [[ -n "${_raw}" ]] || return 0

    local -A _env_idx=()
    local _line _trimmed _key _val
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _trimmed="$(restic-fleet::common::trim_ws "${_line}")"
        [[ -n "${_trimmed}" ]] || continue
        if [[ "${_trimmed}" != *=* ]]; then
            restic-fleet::common::err "Invalid SCHED_ENVIRONMENT entry (expected KEY=VALUE): ${_trimmed}"
            return 1
        fi
        _key="${_trimmed%%=*}"
        _val="${_trimmed#*=}"
        if [[ ! "${_key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            restic-fleet::common::err "Invalid SCHED_ENVIRONMENT variable name: ${_key}"
            return 1
        fi
        if [[ -n "${_env_idx[${_key}]:-}" ]]; then
            _ENV_VALS["${_env_idx[${_key}]}"]="${_val}"
        else
            _env_idx["${_key}"]="${#_ENV_KEYS[@]}"
            _ENV_KEYS+=("${_key}")
            _ENV_VALS+=("${_val}")
        fi
    done <<<"${_raw}"
}

# Return 0 if variable name $1 is present in _ENV_KEYS, 1 otherwise.
_has_service_env_key() {
    local _target="$1"
    local _k
    for _k in ${_ENV_KEYS[@]+"${_ENV_KEYS[@]}"}; do
        if [[ "${_k}" == "${_target}" ]]; then
            return 0
        fi
    done
    return 1
}

# Validate and resolve cache path $2 (for setting/flag $1) against _WORKDIR to
# a non-root absolute path, rejecting empty/whitespace-padded values, control
# characters, unexpanded '~', '//', and '.' or '..' segments.
_normalize_cache_path() {
    local _name="$1"
    local _raw="${2:-}"
    local _re_cntrl='[[:cntrl:]]'
    local _re_dot='(^|/)\.\.?(/|$)'

    if [[ -z "${_raw}" ]]; then
        restic-fleet::common::err "${_name} must not be empty."
        return 1
    fi
    if [[ "${_raw}" == *$'\n'* || "${_raw}" == *$'\r'* || "${_raw}" =~ ${_re_cntrl} ]]; then
        restic-fleet::common::err "${_name} must not contain control characters or newlines."
        return 1
    fi

    local _trimmed
    _trimmed="$(restic-fleet::common::trim_ws "${_raw}")"
    if [[ -z "${_trimmed}" || "${_trimmed}" != "${_raw}" ]]; then
        restic-fleet::common::err \
            "${_name} must not be whitespace-only or have leading/trailing whitespace (got '${_raw}')."
        return 1
    fi
    if [[ "${_raw}" == ~* ]]; then
        restic-fleet::common::err \
            "${_name} must not start with unexpanded '~'" \
            "(use an absolute path, \"\${HOME}/...\", or a path relative to --workdir): '${_raw}'."
        return 1
    fi

    local _norm="${_raw}"
    if [[ "${_norm}" != /* ]]; then
        while [[ "${_norm}" == "./"* ]]; do
            _norm="${_norm#./}"
        done
        if [[ -z "${_norm}" ]]; then
            restic-fleet::common::err "${_name} must be a concrete directory path (got '${_raw}')."
            return 1
        fi
    fi

    local _stripped
    _stripped="$(restic-fleet::common::strip_slashes "${_norm}")"
    if [[ "${_stripped}" == "/" ]]; then
        restic-fleet::common::err "${_name} must not be root '/'."
        return 1
    fi
    if [[ "${_stripped}" == *"//"* ]]; then
        restic-fleet::common::err "${_name} must not contain empty path segments ('//'): '${_raw}'."
        return 1
    fi
    if [[ "${_stripped}" =~ ${_re_dot} ]]; then
        restic-fleet::common::err "${_name} must not contain '.' or '..' path segments (got '${_raw}')."
        return 1
    fi

    local _resolved
    _resolved="$(_resolve_against_workdir "${_stripped}")"
    if [[ "${_resolved}" != /* || "${_resolved}" == "/" || "${_resolved}" == *"//"* ]]; then
        restic-fleet::common::err "${_name} must resolve to a valid non-root absolute path (got '${_resolved}')."
        return 1
    fi
    printf '%s' "${_resolved}"
}

# Validate setting $1 value $2 as a safe cache isolation username or numeric
# UID token (^[A-Za-z0-9_][A-Za-z0-9._-]*$, no newlines or control chars).
_validate_cache_user() {
    local _name="$1"
    local _val="${2:-}"
    local _re_cntrl='[[:cntrl:]]'
    local _re_user='^[A-Za-z0-9_][A-Za-z0-9._-]*$'
    if [[ -z "${_val}" || "${_val}" == *$'\n'* || "${_val}" == *$'\r'* ||
        "${_val}" =~ ${_re_cntrl} || ! "${_val}" =~ ${_re_user} ]]; then
        restic-fleet::common::err "${_name} must be a valid username or UID token (got '${_val}')."
        return 1
    fi
}

# Validate job identifier $2 (at location $1) as a single path segment safe
# for SCHED_CACHE_DIR isolation (no '.', '..', '/', whitespace, or cntrl).
_validate_cache_segment() {
    local _loc="$1"
    local _seg="${2:-}"
    local _re_cntrl='[[:cntrl:]]'
    local _re_space='[[:space:]]'
    if [[ -z "${_seg}" || "${_seg}" == "." || "${_seg}" == ".." || "${_seg}" == */* ||
        "${_seg}" == *$'\n'* || "${_seg}" == *$'\r'* || "${_seg}" =~ ${_re_cntrl} || "${_seg}" =~ ${_re_space} ]]; then
        restic-fleet::common::err \
            "${_loc}: Job identifier '${_seg}' is not a valid single path segment for SCHED_CACHE_DIR isolation."
        return 1
    fi
}

# Normalize SCHED_XDG_CACHE_HOME and SCHED_CACHE_DIR, validate
# SCHED_CACHE_ISOLATION (defaulting to 'user-env' when SCHED_CACHE_DIR is
# set) and SCHED_CACHE_USER, and store _CACHE_ISOLATION_EFFECTIVE while
# clearing _CACHE_USER_EFFECTIVE for backend-specific resolution.
_apply_cache_config_common() {
    _CACHE_ISOLATION_EFFECTIVE=""
    _CACHE_USER_EFFECTIVE=""

    if [[ -n "${SCHED_XDG_CACHE_HOME}" ]]; then
        SCHED_XDG_CACHE_HOME="$(
            _normalize_cache_path "SCHED_XDG_CACHE_HOME" "${SCHED_XDG_CACHE_HOME}"
        )" || return 1
    fi

    if [[ -z "${SCHED_CACHE_DIR}" ]]; then
        if [[ -n "${SCHED_CACHE_ISOLATION}" ]]; then
            restic-fleet::common::err "SCHED_CACHE_ISOLATION requires SCHED_CACHE_DIR to be set."
            return 1
        fi
        if [[ -n "${SCHED_CACHE_USER}" ]]; then
            restic-fleet::common::err "SCHED_CACHE_USER requires SCHED_CACHE_DIR to be set."
            return 1
        fi
        return 0
    fi

    SCHED_CACHE_DIR="$(_normalize_cache_path "SCHED_CACHE_DIR" "${SCHED_CACHE_DIR}")" || return 1

    if [[ -z "${SCHED_CACHE_ISOLATION}" ]]; then
        _CACHE_ISOLATION_EFFECTIVE="user-env"
    else
        case "${SCHED_CACHE_ISOLATION}" in
            user-env | env | user | none)
                _CACHE_ISOLATION_EFFECTIVE="${SCHED_CACHE_ISOLATION}"
                ;;
            *)
                restic-fleet::common::err \
                    "SCHED_CACHE_ISOLATION must be one of 'user-env', 'env', 'user', or 'none'" \
                    "(got '${SCHED_CACHE_ISOLATION}')."
                return 1
                ;;
        esac
    fi

    if [[ -n "${SCHED_CACHE_USER}" ]]; then
        if [[ "${_CACHE_ISOLATION_EFFECTIVE}" != "user" && "${_CACHE_ISOLATION_EFFECTIVE}" != "user-env" ]]; then
            restic-fleet::common::err \
                "SCHED_CACHE_USER requires SCHED_CACHE_ISOLATION to include user isolation" \
                "('user' or 'user-env')."
            return 1
        fi
        _validate_cache_user "SCHED_CACHE_USER" "${SCHED_CACHE_USER}" || return 1
    fi
}

# Log a manifest DSL error prefixed with source location $1 and increment
# _MANIFEST_ERRORS so sourcing fails even if a job call's exit code is ignored.
_job_dsl_err() {
    local _loc="$1"
    shift
    restic-fleet::common::err "${_loc}: $*"
    _MANIFEST_ERRORS=$((_MANIFEST_ERRORS + 1))
}

# Reject option flag $4 when disallowed for job type $2 (function $3 at $1)
# so --flag and --flag=value share one compatibility matrix.
_check_job_opt() {
    local _loc="$1" _type="$2" _fn="$3" _opt="$4"
    case "${_type}:${_opt}" in
        custom:--schedule)
            _job_dsl_err "${_loc}" "--schedule is not valid for ${_fn}."
            return 1
            ;;
        backup:--instance) return 0 ;;
        *:--instance)
            _job_dsl_err "${_loc}" "--instance is only valid for restic-fleet::job::backup."
            return 1
            ;;
        check:--env | prune:--env) return 0 ;;
        *:--env)
            _job_dsl_err "${_loc}" "--env is only valid for restic-fleet::job::check and restic-fleet::job::prune."
            return 1
            ;;
        copy:--target | copy:--from | copy:--tag | copy:--host) return 0 ;;
        *:--target | *:--from | *:--tag | *:--host)
            _job_dsl_err "${_loc}" "${_opt} is only valid for restic-fleet::job::copy."
            return 1
            ;;
        custom:--name | custom:--command | custom:--description) return 0 ;;
        *:--name | *:--command | *:--description)
            _job_dsl_err "${_loc}" "${_opt} is only valid for restic-fleet::job::custom."
            return 1
            ;;
        backup:--with-stats | prune:--with-stats | copy:--with-stats | \
            backup:--no-with-stats | prune:--no-with-stats | copy:--no-with-stats)
            return 0
            ;;
        *:--with-stats | *:--no-with-stats)
            _job_dsl_err "${_loc}" "${_opt} is not valid for ${_fn}."
            return 1
            ;;
    esac
}

# Parse and validate a restic-fleet::job::<type> declaration ($1 at $2:$3),
# supporting --flag/--flag=value, boolean toggles, and trailing '--' extra
# args, and append one aligned slot across all _JOB_* arrays on success.
_register_job() {
    local _type="$1"
    local _caller_file="${2:-${_MANIFEST_SOURCE}}"
    local _caller_line="${3:-0}"
    shift 3

    local _loc="${_caller_file}:${_caller_line}"
    local _fn="restic-fleet::job::${_type}"

    local _schedule="" _id="" _from_env="" _calendar="" _command="" _desc=""
    local _kv_rand="" _kv_pers="" _kv_boot="" _kv_acc=""
    local _kv_stats="" _kv_tags="" _kv_hosts="" _kv_eargs=""
    local _kv_timeout="" _kv_wd="" _kv_cache_dir="" _kv_flock="" _kv_label=""
    local _raw_opt _opt _val _has_eq

    while [[ $# -gt 0 ]]; do
        _raw_opt="$1"
        _opt="${_raw_opt}"
        _val=""
        _has_eq=0

        if [[ "${_opt}" == "--" ]]; then
            shift
            if [[ "${_type}" == "custom" ]]; then
                _job_dsl_err "${_loc}" "Trailing '--' extra arguments are not valid for ${_fn}."
                return 1
            fi
            while [[ $# -gt 0 ]]; do
                if [[ "$1" == *$'\n'* ]]; then
                    _job_dsl_err "${_loc}" "Extra argument in ${_fn} must not contain newline characters."
                    return 1
                fi
                _kv_eargs="${_kv_eargs:+${_kv_eargs}$'\n'}$1"
                shift
            done
            break
        fi

        # Split --flag=value once for known value-taking DSL flags only.
        case "${_raw_opt}" in
            --schedule=* | --instance=* | --env=* | --target=* | --from=* | --name=* | \
                --calendar=* | --command=* | --description=* | --randomized-delay=* | \
                --on-boot-sec=* | --accuracy-sec=* | --timeout=* | --working-dir=* | \
                --cache-dir=* | --label=* | --tag=* | --host=*)
                _opt="${_raw_opt%%=*}"
                _val="${_raw_opt#*=}"
                _has_eq=1
                ;;
        esac

        _check_job_opt "${_loc}" "${_type}" "${_fn}" "${_opt}" || return 1

        case "${_opt}" in
            --persistent)
                _kv_pers="true"
                shift
                continue
                ;;
            --no-persistent)
                _kv_pers="false"
                shift
                continue
                ;;
            --flock)
                _kv_flock="true"
                shift
                continue
                ;;
            --no-flock)
                _kv_flock="false"
                shift
                continue
                ;;
            --with-stats)
                _kv_stats="true"
                shift
                continue
                ;;
            --no-with-stats)
                _kv_stats="false"
                shift
                continue
                ;;
            --schedule | --instance | --env | --target | --from | --name | \
                --calendar | --command | --description | --randomized-delay | \
                --on-boot-sec | --accuracy-sec | --timeout | --working-dir | \
                --cache-dir | --label | --tag | --host)
                if ((_has_eq)); then
                    shift
                elif [[ $# -lt 2 ]]; then
                    if [[ "${_opt}" == "--description" ]]; then
                        _job_dsl_err "${_loc}" "${_opt} requires a value in ${_fn}."
                    else
                        _job_dsl_err "${_loc}" "${_opt} requires a non-empty value in ${_fn}."
                    fi
                    return 1
                else
                    _val="$2"
                    shift 2
                fi
                ;;
            -*)
                _job_dsl_err "${_loc}" "Unknown option '${_opt}' in ${_fn}."
                return 1
                ;;
            *)
                _job_dsl_err "${_loc}" "Unexpected positional argument '${_opt}' in ${_fn}."
                return 1
                ;;
        esac

        if [[ "${_opt}" == "--cache-dir" ]]; then
            if [[ -z "${_val}" ]]; then
                _job_dsl_err "${_loc}" "--cache-dir requires a non-empty value in ${_fn}."
                return 1
            fi
            if ! _kv_cache_dir="$(_normalize_cache_path "${_loc}: --cache-dir" "${_val}")"; then
                _MANIFEST_ERRORS=$((_MANIFEST_ERRORS + 1))
                return 1
            fi
            continue
        fi

        _val="$(restic-fleet::common::trim_ws "${_val}")"
        if [[ -z "${_val}" && "${_opt}" != "--description" ]]; then
            _job_dsl_err "${_loc}" "${_opt} requires a non-empty value in ${_fn}."
            return 1
        fi

        case "${_opt}" in
            --schedule) _schedule="${_val}" ;;
            --instance | --env | --target | --name) _id="${_val}" ;;
            --from) _from_env="${_val}" ;;
            --calendar) _calendar="${_val}" ;;
            --command) _command="${_val}" ;;
            --description) _desc="${_val}" ;;
            --randomized-delay) _kv_rand="${_val}" ;;
            --on-boot-sec) _kv_boot="${_val}" ;;
            --accuracy-sec) _kv_acc="${_val}" ;;
            --timeout) _kv_timeout="${_val}" ;;
            --working-dir) _kv_wd="$(_resolve_against_workdir "${_val}")" ;;
            --label) _kv_label="${_val}" ;;
            --tag) _kv_tags="${_kv_tags:+${_kv_tags}$'\n'}${_val}" ;;
            --host) _kv_hosts="${_kv_hosts:+${_kv_hosts}$'\n'}${_val}" ;;
        esac
    done

    if [[ "${_type}" != "custom" && -z "${_schedule}" ]]; then
        _job_dsl_err "${_loc}" "Missing required --schedule in ${_fn}."
        return 1
    fi

    case "${_type}" in
        backup)
            if [[ -z "${_id}" ]]; then
                _job_dsl_err "${_loc}" "Missing required --instance in ${_fn}."
                return 1
            fi
            ;;
        check | prune)
            if [[ -z "${_id}" ]]; then
                _job_dsl_err "${_loc}" "Missing required --env in ${_fn}."
                return 1
            fi
            ;;
        copy)
            if [[ -z "${_id}" ]]; then
                _job_dsl_err "${_loc}" "Missing required --target in ${_fn}."
                return 1
            fi
            if [[ -z "${_from_env}" ]]; then
                _job_dsl_err "${_loc}" "Missing required --from in ${_fn}."
                return 1
            fi
            ;;
        custom)
            if [[ -z "${_id}" ]]; then
                _job_dsl_err "${_loc}" "Missing required --name in ${_fn}."
                return 1
            fi
            if [[ -z "${_command}" ]]; then
                _job_dsl_err "${_loc}" "Missing required --command in ${_fn}."
                return 1
            fi
            ;;
    esac

    if [[ -z "${_calendar}" ]]; then
        _job_dsl_err "${_loc}" "Missing required --calendar in ${_fn} ('${_id}')."
        return 1
    fi

    _JOB_TYPE+=("${_type}")
    _JOB_SCHEDULE+=("${_schedule}")
    _JOB_ID+=("${_id}")
    _JOB_FROM_ENV+=("${_from_env}")
    _JOB_CALENDAR+=("${_calendar}")
    _JOB_COMMAND+=("${_command}")
    _JOB_DESC+=("${_desc}")
    _JOB_KV_RAND_DELAY+=("${_kv_rand}")
    _JOB_KV_PERSISTENT+=("${_kv_pers}")
    _JOB_KV_ON_BOOT+=("${_kv_boot}")
    _JOB_KV_ACCURACY+=("${_kv_acc}")
    _JOB_KV_WITH_STATS+=("${_kv_stats}")
    _JOB_KV_TAGS+=("${_kv_tags}")
    _JOB_KV_HOSTS+=("${_kv_hosts}")
    _JOB_KV_EXTRA_ARGS+=("${_kv_eargs}")
    _JOB_KV_TIMEOUT+=("${_kv_timeout}")
    _JOB_KV_WORKING_DIR+=("${_kv_wd}")
    _JOB_KV_CACHE_DIR+=("${_kv_cache_dir}")
    _JOB_KV_FLOCK+=("${_kv_flock}")
    _JOB_KV_LABEL+=("${_kv_label}")
    _JOB_SOURCE_LOC+=("${_loc}")
}

# Declare a scheduled backup job running restic-backup for a conf/env instance.
#
# Required flags:
#   --schedule <name>          Schedule bucket (used in unit names and labels).
#   --instance <conf>-<env>    Backup instance identifier (stored in _JOB_ID).
#   --calendar <expr>          systemd OnCalendar or launchd calendar spec.
#
# Optional backup-specific flags:
#   --with-stats               Pass --with-stats / require restic-stats.
#   --no-with-stats            Explicitly disable stats for this job.
#
# Optional shared flags:
#   --cache-dir <path>         Override RESTIC_CACHE_DIR (no leading/trailing
#                              whitespace, '~', '.', '..', or '//' segments).
#   --working-dir <dir>        Override WorkingDirectory (resolved vs _WORKDIR).
#   --flock / --no-flock       Enable or disable SCHED_FLOCK_FILE locking.
#   --label <str>              Explicit launchd job label (ignored by systemd).
#   -- <args...>               Extra arguments passed through (no newlines).
#
# Optional systemd-only flags (accepted here and ignored by launchd):
#   --randomized-delay <val>   Per-timer RandomizedDelaySec override.
#   --persistent               Set Persistent=true on the timer.
#   --no-persistent            Set Persistent=false on the timer.
#   --on-boot-sec <val>        Per-timer OnBootSec override.
#   --accuracy-sec <val>       Per-timer AccuracySec override.
#   --timeout <val>            Per-service TimeoutStartSec override.
#
# Validation and state:
#   Rejects --env, --target, --from, --tag, --host, --name, --command,
#   --description, unknown options, and positional arguments. On success,
#   appends one aligned slot to _JOB_TYPE ("backup"), _JOB_SCHEDULE, _JOB_ID,
#   _JOB_FROM_ENV (empty), _JOB_CALENDAR, _JOB_COMMAND (empty), _JOB_DESC
#   (empty), all _JOB_KV_* arrays, and _JOB_SOURCE_LOC.
# Returns:
#   0 when registered, 1 on any option or validation error (bumps
#   _MANIFEST_ERRORS).
restic-fleet::job::backup() {
    _register_job "backup" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
}

# Declare a scheduled repository integrity check job running restic-check.
#
# Required flags:
#   --schedule <name>          Schedule bucket (used in unit names and labels).
#   --env <env>                Repository environment name (stored in _JOB_ID).
#   --calendar <expr>          systemd OnCalendar or launchd calendar spec.
#
# Optional shared flags:
#   --cache-dir <path>         Override RESTIC_CACHE_DIR (validated path).
#   --working-dir <dir>        Override WorkingDirectory (resolved vs _WORKDIR).
#   --flock / --no-flock       Enable or disable SCHED_FLOCK_FILE locking.
#   --label <str>              Explicit launchd job label (ignored by systemd).
#   -- <args...>               Extra arguments passed through (no newlines).
#
# Optional systemd-only flags (accepted here and ignored by launchd):
#   --randomized-delay <val>, --persistent / --no-persistent,
#   --on-boot-sec <val>, --accuracy-sec <val>, --timeout <val>.
#
# Validation and state:
#   Rejects --instance, --with-stats, --no-with-stats, --target, --from, --tag,
#   --host, --name, --command, --description, unknown options, and positional
#   arguments. On success, appends one aligned slot to _JOB_TYPE ("check"),
#   _JOB_SCHEDULE, _JOB_ID, _JOB_CALENDAR, the other _JOB_* arrays, and
#   _JOB_SOURCE_LOC.
# Returns:
#   0 when registered, 1 on any option or validation error (bumps
#   _MANIFEST_ERRORS).
restic-fleet::job::check() {
    _register_job "check" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
}

# Declare a scheduled repository prune job running restic-prune.
#
# Required flags:
#   --schedule <name>          Schedule bucket (used in unit names and labels).
#   --env <env>                Repository environment name (stored in _JOB_ID).
#   --calendar <expr>          systemd OnCalendar or launchd calendar spec.
#
# Optional prune-specific flags:
#   --with-stats               Pass --with-stats / require restic-stats.
#   --no-with-stats            Explicitly disable stats for this job.
#
# Optional shared flags:
#   --cache-dir <path>         Override RESTIC_CACHE_DIR (validated path).
#   --working-dir <dir>        Override WorkingDirectory (resolved vs _WORKDIR).
#   --flock / --no-flock       Enable or disable SCHED_FLOCK_FILE locking.
#   --label <str>              Explicit launchd job label (ignored by systemd).
#   -- <args...>               Extra arguments passed through (no newlines).
#
# Optional systemd-only flags (accepted here and ignored by launchd):
#   --randomized-delay <val>, --persistent / --no-persistent,
#   --on-boot-sec <val>, --accuracy-sec <val>, --timeout <val>.
#
# Validation and state:
#   Rejects --instance, --target, --from, --tag, --host, --name, --command,
#   --description, unknown options, and positional arguments.
#   On success, appends one aligned slot to _JOB_TYPE ("prune"), _JOB_SCHEDULE,
#   _JOB_ID, _JOB_CALENDAR, _JOB_KV_WITH_STATS, the other _JOB_* arrays, and
#   _JOB_SOURCE_LOC.
# Returns:
#   0 when registered, 1 on any option or validation error (bumps
#   _MANIFEST_ERRORS).
restic-fleet::job::prune() {
    _register_job "prune" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
}

# Declare a scheduled cross-repository copy job running restic-copy.
#
# Required flags:
#   --schedule <name>          Schedule bucket (used in unit names and labels).
#   --target <env>             Destination repo env name (stored in _JOB_ID).
#   --from <env>               Source repo env name (stored in _JOB_FROM_ENV).
#   --calendar <expr>          systemd OnCalendar or launchd calendar spec.
#
# Optional copy-specific flags:
#   --tag <tag>                Repeatable tag filter (newline-delimited in
#                              _JOB_KV_TAGS).
#   --host <host>              Repeatable host filter (newline-delimited in
#                              _JOB_KV_HOSTS).
#   --with-stats               Pass --with-stats / require restic-stats.
#   --no-with-stats            Explicitly disable stats for this job.
#
# Optional shared flags:
#   --cache-dir <path>         Override RESTIC_CACHE_DIR (validated path).
#   --working-dir <dir>        Override WorkingDirectory (resolved vs _WORKDIR).
#   --flock / --no-flock       Enable or disable SCHED_FLOCK_FILE locking.
#   --label <str>              Explicit launchd job label (ignored by systemd).
#   -- <args...>               Extra arguments passed through (no newlines).
#
# Optional systemd-only flags (accepted here and ignored by launchd):
#   --randomized-delay <val>, --persistent / --no-persistent,
#   --on-boot-sec <val>, --accuracy-sec <val>, --timeout <val>.
#
# Validation and state:
#   Rejects --instance, --env, --name, --command, --description, unknown
#   options, and positional arguments. On success, appends one aligned slot to
#   _JOB_TYPE ("copy"), _JOB_SCHEDULE, _JOB_ID, _JOB_FROM_ENV, _JOB_CALENDAR,
#   _JOB_KV_TAGS, _JOB_KV_HOSTS, _JOB_KV_WITH_STATS, the other _JOB_* arrays,
#   and _JOB_SOURCE_LOC.
# Returns:
#   0 when registered, 1 on any option or validation error (bumps
#   _MANIFEST_ERRORS).
restic-fleet::job::copy() {
    _register_job "copy" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
}

# Declare a scheduled custom job running an arbitrary command.
#
# Required flags:
#   --name <name>              Custom job name (stored in _JOB_ID).
#   --command <cmd>            Command string to run (stored in _JOB_COMMAND).
#   --calendar <expr>          systemd OnCalendar or launchd calendar spec.
#
# Optional shared flags:
#   --cache-dir <path>         Override RESTIC_CACHE_DIR (validated path).
#   --working-dir <dir>        Override WorkingDirectory (resolved vs _WORKDIR).
#   --flock / --no-flock       Enable or disable SCHED_FLOCK_FILE locking.
#   --label <str>              Explicit launchd job label (ignored by systemd).
#
# Optional systemd-only flags (accepted here and ignored by launchd):
#   --description <text>       Unit Description (empty allowed; systemd falls
#                              back to a generated default).
#   --randomized-delay <val>, --persistent / --no-persistent,
#   --on-boot-sec <val>, --accuracy-sec <val>, --timeout <val>.
#
# Validation and state:
#   Rejects --schedule, trailing '--' extra arguments, --instance, --env,
#   --target, --from, --tag, --host, --with-stats, --no-with-stats, unknown
#   options, and positional arguments. On success, appends one aligned slot to
#   _JOB_TYPE ("custom"), _JOB_SCHEDULE (empty), _JOB_ID, _JOB_FROM_ENV (empty),
#   _JOB_CALENDAR, _JOB_COMMAND, _JOB_DESC, the remaining _JOB_KV_* arrays, and
#   _JOB_SOURCE_LOC.
# Returns:
#   0 when registered, 1 on any option or validation error (bumps
#   _MANIFEST_ERRORS).
restic-fleet::job::custom() {
    _register_job "custom" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
}

# Populate _EXTRA_ARGS_ARR with CLI flags for job index $1 in mode $2
# ('systemd' or 'launchd'), adding repeatable --tag/--host, --with-stats
# (enabled by default on launchd backups when SCHED_STATS_ENABLED=true), and
# trailing '--' passthrough arguments.
_build_job_extra_args_array() {
    local _idx="$1"
    local _mode="$2"
    _EXTRA_ARGS_ARR=()
    local _type="${_JOB_TYPE[_idx]}"

    case "${_type}" in
        backup)
            if [[ "${_mode}" == "launchd" ]]; then
                if [[ "${_JOB_KV_WITH_STATS[_idx]}" == "true" ]] ||
                    [[ -z "${_JOB_KV_WITH_STATS[_idx]}" && "${SCHED_STATS_ENABLED}" == "true" ]]; then
                    _EXTRA_ARGS_ARR+=(--with-stats)
                fi
            elif [[ "${_JOB_KV_WITH_STATS[_idx]}" == "true" ]]; then
                _EXTRA_ARGS_ARR+=(--with-stats)
            fi
            ;;
        prune)
            if [[ "${_JOB_KV_WITH_STATS[_idx]}" == "true" ]]; then
                _EXTRA_ARGS_ARR+=(--with-stats)
            fi
            ;;
        copy)
            if [[ -n "${_JOB_KV_TAGS[_idx]}" ]]; then
                local _tag
                while IFS= read -r _tag; do
                    [[ -n "${_tag}" ]] || continue
                    _EXTRA_ARGS_ARR+=(--tag "${_tag}")
                done <<<"${_JOB_KV_TAGS[_idx]}"
            fi
            if [[ -n "${_JOB_KV_HOSTS[_idx]}" ]]; then
                local _host
                while IFS= read -r _host; do
                    [[ -n "${_host}" ]] || continue
                    _EXTRA_ARGS_ARR+=(--host "${_host}")
                done <<<"${_JOB_KV_HOSTS[_idx]}"
            fi
            if [[ "${_JOB_KV_WITH_STATS[_idx]}" == "true" ]]; then
                _EXTRA_ARGS_ARR+=(--with-stats)
            fi
            ;;
    esac

    if [[ -n "${_JOB_KV_EXTRA_ARGS[_idx]}" ]]; then
        local _earg
        while IFS= read -r _earg; do
            _EXTRA_ARGS_ARR+=("${_earg}")
        done <<<"${_JOB_KV_EXTRA_ARGS[_idx]}"
    fi
}
