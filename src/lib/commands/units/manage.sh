#!/usr/bin/env bash

# Cross-platform scheduler unit manager and manifest DSL for restic-fleet.
#
# Role:
#   Provides the declarative .conf.restic-fleet DSL (restic-fleet::job::*),
#   dispatches to the matching backend module (systemd.sh or launchd.sh), and
#   executes render, install, uninstall, enable, disable, status, or check
#   operations via restic-fleet::units::main.
#
# CLI summary:
#   Subcommands: render, install, uninstall, enable, disable, status, check.
#   Options:     --config <path> (optional when default exists), --workdir <dir>,
#                --prefix <dir>, --destdir <dir> (may be empty), --output-dir <dir> (render),
#                --output <human|json>, -q | --quiet, -v | --verbose, -h | --help.
#                Both "--opt val" and "--opt=val" forms work.
#
# Sourcing and idempotency:
#   Executable (0755) that can also be sourced safely by `restic-fleet units`,
#   backends, or tests. When sourced (BASH_SOURCE[0] != $0), enables no strict
#   shell options, does not run bootstrap-platform or restic-fleet::units::main,
#   and protects initialization with _RESTIC_FLEET_UNITS_MANAGE_LOADED. Reuses
#   in-memory core helpers when already loaded, or auto-sources bin/restic-fleet
#   (RESTIC_FLEET_BIN, ../../../bin/restic-fleet, ../../../../bin/restic-fleet).
#
# Exit codes:
#   0  Command succeeded (including --help).
#   1  CLI error, manifest/validation error, missing binary, unit drift, or
#      manifest mismatch.
#   *  Non-zero exit status propagated from a backend live action or helper.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
fi

if [[ -z "${_RESTIC_FLEET_UNITS_MANAGE_LOADED:-}" ]]; then
    _RESTIC_FLEET_UNITS_MANAGE_LOADED=1

    # Internal runner state shared with manage.sh and scheduler backends.
    _UNITS_DIR="${_UNITS_DIR:-}"
    _RENDER_AWK="${_RENDER_AWK:-}"
    _SUBCMD="${_SUBCMD:-}"
    _CONFIG_PATH="${_CONFIG_PATH:-}"
    _WORKDIR="${_WORKDIR:-}"
    _PREFIX="${_PREFIX:-/usr/local}"
    _BIN_DIR="${_BIN_DIR:-/usr/local/bin}"
    _DESTDIR="${_DESTDIR:-}"
    _OUTPUT_DIR="${_OUTPUT_DIR:-}"
    _OUTPUT_MODE="${_OUTPUT_MODE:-human}"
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
    # _units_dsl::reset so callers/tests can pin a target UID.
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

    # Declare a scheduled backup job running `restic-fleet backup` for a conf/env instance.
    #
    # Required flags:
    #   --schedule <name>          Schedule bucket (used in unit names and labels).
    #   --instance <conf>-<env>    Backup instance identifier (stored in _JOB_ID).
    #   --calendar <expr>          systemd OnCalendar or launchd calendar spec.
    #
    # Optional backup-specific flags:
    #   --with-stats               Pass --with-stats to run repository stats refresh.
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
        _units_dsl::register_job "backup" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
    }

    # Declare a scheduled repository integrity check job running `restic-fleet check`.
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
        _units_dsl::register_job "check" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
    }

    # Declare a scheduled repository prune job running `restic-fleet prune`.
    #
    # Required flags:
    #   --schedule <name>          Schedule bucket (used in unit names and labels).
    #   --env <env>                Repository environment name (stored in _JOB_ID).
    #   --calendar <expr>          systemd OnCalendar or launchd calendar spec.
    #
    # Optional prune-specific flags:
    #   --with-stats               Pass --with-stats to run repository stats refresh.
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
        _units_dsl::register_job "prune" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
    }

    # Declare a scheduled cross-repository copy job running `restic-fleet copy`.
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
    #   --with-stats               Pass --with-stats to run repository stats refresh.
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
        _units_dsl::register_job "copy" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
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
        _units_dsl::register_job "custom" "${BASH_SOURCE[1]:-${_MANIFEST_SOURCE}}" "${BASH_LINENO[0]:-0}" "$@"
    }

    # Resolve _UNITS_DIR without GNU readlink -f so standalone startup can source
    # restic-fleet and run bootstrap-platform first on stock macOS.
    _units::resolve_bootstrap_dir() {
        local _src="${BASH_SOURCE[0]:-$0}"
        local _dir="" _link="" _rl_arg="" _hops=0
        while [[ -L "${_src}" ]]; do
            _hops=$((_hops + 1))
            if ((_hops > 40)); then
                printf 'ERROR: Too many symlink levels while resolving script path: %s\n' "${_src}" >&2
                return 1
            fi
            _rl_arg="${_src}"
            if [[ "${_rl_arg}" == -* ]]; then
                _rl_arg="./${_rl_arg}"
            fi
            _link="$(readlink "${_rl_arg}" 2>/dev/null)" || break
            if [[ "${_link}" == /* ]]; then
                _src="${_link}"
            else
                _dir="$(dirname -- "${_src}")"
                _src="${_dir}/${_link}"
            fi
        done
        _dir="$(dirname -- "${_src}")"
        if ! _UNITS_DIR="$(cd -P -- "${_dir}" 2>/dev/null && pwd -P)" || [[ -z "${_UNITS_DIR}" ]]; then
            printf 'ERROR: Unable to resolve script directory: %s\n' "${_dir}" >&2
            return 1
        fi
    }

    _units::resolve_dir() {
        local _script_path=""
        if ! command -v readlink >/dev/null 2>&1 ||
            ! _script_path="$(readlink -f -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null)" ||
            [[ -z "${_script_path}" ]]; then
            printf 'ERROR: readlink -f is required to resolve script paths.\n' >&2
            return 1
        fi
        _UNITS_DIR="$(dirname -- "${_script_path}")"
        _RENDER_AWK="${_UNITS_DIR}/render-template.awk"
    }

    _units::ensure_core() {
        if [[ -n "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
            return 0
        fi
        local _rf_units_bin="${RESTIC_FLEET_BIN:-}"
        if [[ -z "${_rf_units_bin}" || ! -f "${_rf_units_bin}" ]]; then
            if [[ -f "${_UNITS_DIR}/../../../bin/restic-fleet" ]]; then
                _rf_units_bin="${_UNITS_DIR}/../../../bin/restic-fleet"
            elif [[ -f "${_UNITS_DIR}/../../../../bin/restic-fleet" ]]; then
                _rf_units_bin="${_UNITS_DIR}/../../../../bin/restic-fleet"
            else
                printf 'ERROR: Unable to locate restic-fleet core binary for units extension.\n' >&2
                return 1
            fi
        fi
        # shellcheck source=/dev/null
        source "${_rf_units_bin}"
    }

    # Resolve path $1 against _WORKDIR (handling "/" without double slashes) and
    # strip trailing slashes; emit nothing when $1 is empty.
    _units_dsl::resolve_against_workdir() {
        local _p="${1:-}"
        if [[ -z "${_p}" ]]; then
            return 0
        fi
        if [[ "${_p}" == /* ]]; then
            restic-fleet::common::strip-slashes "${_p}"
        elif [[ "${_WORKDIR}" == "/" ]]; then
            restic-fleet::common::strip-slashes "/${_p}"
        else
            restic-fleet::common::strip-slashes "${_WORKDIR}/${_p}"
        fi
    }

    # Prefix path $1 with _DESTDIR when non-empty, inserting a separating slash
    # only when $1 is relative.
    _units_dsl::prepend_destdir() {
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
    _units_dsl::trim_blank_edges() {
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
    _units_dsl::append_line() {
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
    _units_dsl::validate_bool() {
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
    _units_dsl::validate_nonneg_int() {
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
    _units_dsl::reset() {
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
    _units_dsl::parse_service_environment() {
        _ENV_KEYS=()
        _ENV_VALS=()
        local _raw="${SCHED_ENVIRONMENT:-}"
        [[ -n "${_raw}" ]] || return 0

        local -A _env_idx=()
        local _line _trimmed _key _val
        while IFS= read -r _line || [[ -n "${_line}" ]]; do
            if [[ "${_line}" == *$'\r'* || "${_line}" == *$'\n'* ]]; then
                restic-fleet::common::err \
                    "SCHED_ENVIRONMENT entries must not contain carriage-return or newline characters."
                return 1
            fi
            _trimmed="$(restic-fleet::common::trim-ws "${_line}")"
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
    _units_dsl::has_service_env_key() {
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
    _units_dsl::normalize_cache_path() {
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
        _trimmed="$(restic-fleet::common::trim-ws "${_raw}")"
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
        _stripped="$(restic-fleet::common::strip-slashes "${_norm}")"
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
        _resolved="$(_units_dsl::resolve_against_workdir "${_stripped}")"
        if [[ "${_resolved}" != /* || "${_resolved}" == "/" || "${_resolved}" == *"//"* ]]; then
            restic-fleet::common::err "${_name} must resolve to a valid non-root absolute path (got '${_resolved}')."
            return 1
        fi
        printf '%s' "${_resolved}"
    }

    # Validate setting $1 value $2 as a safe cache isolation username or numeric
    # UID token (^[A-Za-z0-9_][A-Za-z0-9._-]*$, no newlines or control chars).
    _units_dsl::validate_cache_user() {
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
    _units_dsl::validate_cache_segment() {
        local _loc="$1"
        local _seg="${2:-}"
        local _re_cntrl='[[:cntrl:]]'
        local _re_space='[[:space:]]'
        if [[ -z "${_seg}" || "${_seg}" == "." || "${_seg}" == ".." || "${_seg}" == */* ||
            "${_seg}" == *$'\n'* || "${_seg}" == *$'\r'* ||
            "${_seg}" =~ ${_re_cntrl} || "${_seg}" =~ ${_re_space} ]]; then
            restic-fleet::common::err \
                "${_loc}: Job identifier '${_seg}' is not a valid single path segment for SCHED_CACHE_DIR isolation."
            return 1
        fi
    }

    # Normalize SCHED_XDG_CACHE_HOME and SCHED_CACHE_DIR, validate
    # SCHED_CACHE_ISOLATION (defaulting to 'user-env' when SCHED_CACHE_DIR is
    # set) and SCHED_CACHE_USER, and store _CACHE_ISOLATION_EFFECTIVE while
    # clearing _CACHE_USER_EFFECTIVE for backend-specific resolution.
    _units_dsl::apply_cache_config_common() {
        _CACHE_ISOLATION_EFFECTIVE=""
        _CACHE_USER_EFFECTIVE=""

        if [[ -n "${SCHED_XDG_CACHE_HOME}" ]]; then
            SCHED_XDG_CACHE_HOME="$(
                _units_dsl::normalize_cache_path "SCHED_XDG_CACHE_HOME" "${SCHED_XDG_CACHE_HOME}"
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

        SCHED_CACHE_DIR="$(_units_dsl::normalize_cache_path "SCHED_CACHE_DIR" "${SCHED_CACHE_DIR}")" || return 1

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
            _units_dsl::validate_cache_user "SCHED_CACHE_USER" "${SCHED_CACHE_USER}" || return 1
        fi
    }

    # Log a manifest DSL error prefixed with source location $1 and increment
    # _MANIFEST_ERRORS so sourcing fails even if a job call's exit code is ignored.
    _units_dsl::err() {
        local _loc="$1"
        shift
        restic-fleet::common::err "${_loc}: $*"
        _MANIFEST_ERRORS=$((_MANIFEST_ERRORS + 1))
    }

    # Reject option flag $4 when disallowed for job type $2 (function $3 at $1)
    # so --flag and --flag=value share one compatibility matrix.
    _units_dsl::check_opt() {
        local _loc="$1" _type="$2" _fn="$3" _opt="$4"
        case "${_type}:${_opt}" in
            custom:--schedule)
                _units_dsl::err "${_loc}" "--schedule is not valid for ${_fn}."
                return 1
                ;;
            backup:--instance) return 0 ;;
            *:--instance)
                _units_dsl::err "${_loc}" "--instance is only valid for restic-fleet::job::backup."
                return 1
                ;;
            check:--env | prune:--env) return 0 ;;
            *:--env)
                _units_dsl::err "${_loc}" \
                    "--env is only valid for restic-fleet::job::check and restic-fleet::job::prune."
                return 1
                ;;
            copy:--target | copy:--from | copy:--tag | copy:--host) return 0 ;;
            *:--target | *:--from | *:--tag | *:--host)
                _units_dsl::err "${_loc}" "${_opt} is only valid for restic-fleet::job::copy."
                return 1
                ;;
            custom:--name | custom:--command | custom:--description) return 0 ;;
            *:--name | *:--command | *:--description)
                _units_dsl::err "${_loc}" "${_opt} is only valid for restic-fleet::job::custom."
                return 1
                ;;
            backup:--with-stats | prune:--with-stats | copy:--with-stats | \
                backup:--no-with-stats | prune:--no-with-stats | copy:--no-with-stats)
                return 0
                ;;
            *:--with-stats | *:--no-with-stats)
                _units_dsl::err "${_loc}" "${_opt} is not valid for ${_fn}."
                return 1
                ;;
        esac
    }

    # Parse and validate a restic-fleet::job::<type> declaration ($1 at $2:$3),
    # supporting --flag/--flag=value, boolean toggles, and trailing '--' extra
    # args, and append one aligned slot across all _JOB_* arrays on success.
    _units_dsl::register_job() {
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
                    _units_dsl::err "${_loc}" "Trailing '--' extra arguments are not valid for ${_fn}."
                    return 1
                fi
                while [[ $# -gt 0 ]]; do
                    if [[ "$1" == *$'\n'* || "$1" == *$'\r'* ]]; then
                        _units_dsl::err "${_loc}" \
                            "Extra argument in ${_fn} must not contain newline or carriage-return characters."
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

            _units_dsl::check_opt "${_loc}" "${_type}" "${_fn}" "${_opt}" || return 1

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
                            _units_dsl::err "${_loc}" "${_opt} requires a value in ${_fn}."
                        else
                            _units_dsl::err "${_loc}" "${_opt} requires a non-empty value in ${_fn}."
                        fi
                        return 1
                    else
                        _val="$2"
                        shift 2
                    fi
                    ;;
                -*)
                    _units_dsl::err "${_loc}" "Unknown option '${_opt}' in ${_fn}."
                    return 1
                    ;;
                *)
                    _units_dsl::err "${_loc}" "Unexpected positional argument '${_opt}' in ${_fn}."
                    return 1
                    ;;
            esac

            if [[ "${_opt}" == "--cache-dir" ]]; then
                if [[ -z "${_val}" ]]; then
                    _units_dsl::err "${_loc}" "--cache-dir requires a non-empty value in ${_fn}."
                    return 1
                fi
                if ! _kv_cache_dir="$(_units_dsl::normalize_cache_path "${_loc}: --cache-dir" "${_val}")"; then
                    _MANIFEST_ERRORS=$((_MANIFEST_ERRORS + 1))
                    return 1
                fi
                continue
            fi

            if [[ "${_val}" == *$'\n'* || "${_val}" == *$'\r'* ]]; then
                _units_dsl::err "${_loc}" \
                    "${_opt} in ${_fn} must not contain newline or carriage-return characters."
                return 1
            fi

            _val="$(restic-fleet::common::trim-ws "${_val}")"
            if [[ -z "${_val}" && "${_opt}" != "--description" ]]; then
                _units_dsl::err "${_loc}" "${_opt} requires a non-empty value in ${_fn}."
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
                --working-dir) _kv_wd="$(_units_dsl::resolve_against_workdir "${_val}")" ;;
                --label) _kv_label="${_val}" ;;
                --tag) _kv_tags="${_kv_tags:+${_kv_tags}$'\n'}${_val}" ;;
                --host) _kv_hosts="${_kv_hosts:+${_kv_hosts}$'\n'}${_val}" ;;
            esac
        done

        if [[ "${_type}" != "custom" && -z "${_schedule}" ]]; then
            _units_dsl::err "${_loc}" "Missing required --schedule in ${_fn}."
            return 1
        fi

        case "${_type}" in
            backup)
                if [[ -z "${_id}" ]]; then
                    _units_dsl::err "${_loc}" "Missing required --instance in ${_fn}."
                    return 1
                fi
                ;;
            check | prune)
                if [[ -z "${_id}" ]]; then
                    _units_dsl::err "${_loc}" "Missing required --env in ${_fn}."
                    return 1
                fi
                ;;
            copy)
                if [[ -z "${_id}" ]]; then
                    _units_dsl::err "${_loc}" "Missing required --target in ${_fn}."
                    return 1
                fi
                if [[ -z "${_from_env}" ]]; then
                    _units_dsl::err "${_loc}" "Missing required --from in ${_fn}."
                    return 1
                fi
                ;;
            custom)
                if [[ -z "${_id}" ]]; then
                    _units_dsl::err "${_loc}" "Missing required --name in ${_fn}."
                    return 1
                fi
                if [[ -z "${_command}" ]]; then
                    _units_dsl::err "${_loc}" "Missing required --command in ${_fn}."
                    return 1
                fi
                ;;
        esac

        if [[ -z "${_calendar}" ]]; then
            _units_dsl::err "${_loc}" "Missing required --calendar in ${_fn} ('${_id}')."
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

    # Populate _EXTRA_ARGS_ARR with CLI flags for job index $1 in mode $2
    # ('systemd' or 'launchd'), adding repeatable --tag/--host, --with-stats
    # (enabled by default on launchd backups when SCHED_STATS_ENABLED=true), and
    # trailing '--' passthrough arguments.
    _units_dsl::build_job_extra_args_array() {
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

    # Print CLI usage text and option summary to stdout.
    _units::usage() {
        printf '%s\n' 'Usage: restic-fleet units <command> [options]

Render, validate, install, manage, and verify cross-platform systemd and
launchd scheduler units from a declarative .conf.restic-fleet manifest.

Commands:
  render       Render and validate units into --output-dir without host changes
  install      Render, validate, diff-install units, prune orphans, and reload
  uninstall    Disable and remove all managed units and manifest state
  enable       Enable and start declared timers, triggers, or launchd jobs
  disable      Stop and disable declared timers, triggers, or launchd jobs
  status       Display active status and schedules for declared jobs
  check        Verify required binaries, installed units, and manifest state

Options:
  --config <path>      Path to .conf.restic-fleet manifest
                       (default: RESTIC_FLEET_CONFIG, XDG/HOME/.config/restic-fleet/.conf.restic-fleet,
                       or /etc/restic-fleet/.conf.restic-fleet)
  --workdir <dir>      Base directory for relative manifest paths (default: cwd)
  --prefix <dir>       Install prefix for restic-fleet binary (default: /usr/local)
  --destdir <dir>      Optional staging root; skips live systemctl/launchctl/restorecon
  --output-dir <dir>   Target directory for the render subcommand
  --output <mode>      Output format: human (default) or json
  -q, --quiet          Suppress informational output and human summaries (keep errors and JSON)
  -v, --verbose        Print timestamped progress lines to stderr
  -h, --help           Show this help message'
    }

    # Validate --output mode ('human' or 'json') and assign _OUTPUT_MODE.
    _units::parse_output_mode() {
        local _arg_count="$1"
        local _value="${2:-}"
        if [[ "${_arg_count}" -lt 2 ]]; then
            restic-fleet::common::err "--output requires a value (human or json)."
            return 1
        fi
        case "${_value}" in
            human | json) _OUTPUT_MODE="${_value}" ;;
            *)
                restic-fleet::common::err "Invalid --output mode (expected human or json): ${_value}"
                return 1
                ;;
        esac
    }

    # Encode $1 as a JSON string literal using POSIX awk (zero jq dependency).
    _units::json_escape() {
        _RAW_JSON="${1:-}" LC_ALL=C awk 'BEGIN {
            for (i = 1; i < 32; i++) {
                ctrl[sprintf("%c", i)] = sprintf("\\u%04x", i)
            }
            ctrl["\b"] = "\\b"
            ctrl["\f"] = "\\f"
            ctrl["\n"] = "\\n"
            ctrl["\r"] = "\\r"
            ctrl["\t"] = "\\t"
            s = ENVIRON["_RAW_JSON"]
            out = ""
            n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (c == "\\") out = out "\\\\"
                else if (c == "\"") out = out "\\\""
                else if (c in ctrl) out = out ctrl[c]
                else out = out c
            }
            printf "\"%s\"", out
        }'
    }

    # Emit a JSON string array from positional arguments.
    _units::json_array() {
        local _out="[" _sep="" _item _esc
        for _item in "$@"; do
            _esc="$(_units::json_escape "${_item}")"
            _out="${_out}${_sep}${_esc}"
            _sep=","
        done
        printf '%s]' "${_out}"
    }

    # Run a backend live command, suppressing stdout in quiet or JSON mode.
    _units::run_live_cmd() {
        if [[ "${_OUTPUT_MODE}" == "json" || "${RESTIC_FLEET_QUIET:-0}" == "1" ]]; then
            "$@" >/dev/null
        else
            "$@"
        fi
    }

    # Parse and normalize subcommand and option flags (--opt val or --opt=val),
    # validate required arguments, resolve _WORKDIR, and derive _BIN_DIR from _PREFIX.
    _units::parse_cli() {
        _OUTPUT_MODE="human"

        while [[ $# -gt 0 ]]; do
            case "$1" in
                --output=*)
                    set -- "${1%%=*}" "${1#*=}" "${@:2}"
                    ;;
            esac
            case "$1" in
                -q | --quiet)
                    RESTIC_FLEET_QUIET=1
                    RESTIC_FLEET_VERBOSE=0
                    export RESTIC_FLEET_QUIET RESTIC_FLEET_VERBOSE
                    shift
                    ;;
                -v | --verbose)
                    RESTIC_FLEET_VERBOSE=1
                    RESTIC_FLEET_QUIET=0
                    export RESTIC_FLEET_VERBOSE RESTIC_FLEET_QUIET
                    shift
                    ;;
                --output)
                    _units::parse_output_mode "$#" "${2:-}" || return 1
                    shift 2
                    ;;
                *) break ;;
            esac
        done

        if [[ $# -eq 0 ]]; then
            restic-fleet::common::err "Missing subcommand. Run with --help for usage."
            return 1
        fi

        case "$1" in
            -h | --help)
                _units::usage || return 1
                exit 0
                ;;
            render | install | uninstall | enable | disable | status | check)
                _SUBCMD="$1"
                shift
                ;;
            *)
                restic-fleet::common::err "Unknown subcommand: $1"
                return 1
                ;;
        esac

        while [[ $# -gt 0 ]]; do
            # Split --opt=val into two positional tokens so one case branch handles
            # both "--opt val" and "--opt=val".
            case "$1" in
                --config=* | --workdir=* | --prefix=* | --destdir=* | --output-dir=* | --output=*)
                    set -- "${1%%=*}" "${1#*=}" "${@:2}"
                    ;;
            esac
            case "$1" in
                -h | --help)
                    _units::usage || return 1
                    exit 0
                    ;;
                -q | --quiet)
                    RESTIC_FLEET_QUIET=1
                    RESTIC_FLEET_VERBOSE=0
                    export RESTIC_FLEET_QUIET RESTIC_FLEET_VERBOSE
                    shift
                    ;;
                -v | --verbose)
                    RESTIC_FLEET_VERBOSE=1
                    RESTIC_FLEET_QUIET=0
                    export RESTIC_FLEET_VERBOSE RESTIC_FLEET_QUIET
                    shift
                    ;;
                --output)
                    _units::parse_output_mode "$#" "${2:-}" || return 1
                    shift 2
                    ;;
                --config)
                    restic-fleet::common::require-opt-value "$1" "$#" "${2:-}" "a non-empty file path" || return 1
                    _CONFIG_PATH="$2"
                    shift 2
                    ;;
                --workdir | --prefix | --output-dir)
                    restic-fleet::common::require-opt-value "$1" "$#" "${2:-}" "a non-empty directory path" || return 1
                    case "$1" in
                        --workdir) _WORKDIR="$2" ;;
                        --prefix) _PREFIX="$2" ;;
                        --output-dir) _OUTPUT_DIR="$2" ;;
                    esac
                    shift 2
                    ;;
                --destdir)
                    # Unlike other path flags, --destdir may be explicitly empty to target the live root.
                    if [[ $# -lt 2 ]]; then
                        restic-fleet::common::err "--destdir requires a value (may be empty)."
                        return 1
                    fi
                    _DESTDIR="$2"
                    shift 2
                    ;;
                *)
                    restic-fleet::common::err "Unknown option: $1"
                    return 1
                    ;;
            esac
        done

        if [[ -z "${_CONFIG_PATH}" ]]; then
            if [[ -n "${RESTIC_FLEET_CONFIG:-}" ]]; then
                _CONFIG_PATH="${RESTIC_FLEET_CONFIG}"
            else
                _CONFIG_PATH="$(restic-fleet::common::default-manifest-path 2>/dev/null || true)"
            fi
        fi
        if [[ -z "${_CONFIG_PATH}" ]]; then
            restic-fleet::common::err "--config <path> is required (no default .conf.restic-fleet found)."
            return 1
        fi
        if [[ "${_SUBCMD}" == "render" && -z "${_OUTPUT_DIR}" ]]; then
            restic-fleet::common::err "render requires --output-dir <dir>."
            return 1
        fi

        if [[ -z "${_WORKDIR}" ]]; then
            _WORKDIR="$(pwd)"
        elif [[ ! -d "${_WORKDIR}" ]]; then
            restic-fleet::common::err "Working directory does not exist: ${_WORKDIR}"
            return 1
        else
            _WORKDIR="$(cd "${_WORKDIR}" && pwd)"
        fi
        _WORKDIR="$(restic-fleet::common::strip-slashes "${_WORKDIR}")"

        _PREFIX="$(restic-fleet::common::strip-slashes "${_PREFIX}")"
        if [[ "${_PREFIX}" == "/" ]]; then
            _BIN_DIR="/bin"
        else
            _BIN_DIR="${_PREFIX}/bin"
        fi

        if [[ -n "${_DESTDIR}" ]]; then
            _DESTDIR="$(restic-fleet::common::strip-slashes "${_DESTDIR}")"
        fi
    }

    # Remove the temporary _TMP_WORK scratch directory on EXIT when present.
    _units::cleanup_tmp() {
        if [[ -n "${_TMP_WORK:-}" && -d "${_TMP_WORK}" ]]; then
            rm -rf "${_TMP_WORK}"
        fi
    }

    # Map SCHED_BACKEND to the systemd or launchd backend family and lazily
    # source its module under _UNITS_DIR.
    _units::load_backend_module() {
        local _mod=""
        case "${SCHED_BACKEND}" in
            systemd-219 | systemd-system | systemd-user)
                _BACKEND_MODULE="systemd"
                if [[ -z "${_RESTIC_FLEET_UNITS_SYSTEMD_LOADED:-}" ]]; then
                    _mod="${_UNITS_DIR}/systemd.sh"
                    if [[ ! -r "${_mod}" ]]; then
                        restic-fleet::common::err "Scheduler backend module not found: ${_mod}"
                        return 1
                    fi
                    # shellcheck source=src/lib/commands/units/systemd.sh
                    source "${_mod}"
                fi
                ;;
            launchd-daemon | launchd-agent)
                _BACKEND_MODULE="launchd"
                if [[ -z "${_RESTIC_FLEET_UNITS_LAUNCHD_LOADED:-}" ]]; then
                    _mod="${_UNITS_DIR}/launchd.sh"
                    if [[ ! -r "${_mod}" ]]; then
                        restic-fleet::common::err "Scheduler backend module not found: ${_mod}"
                        return 1
                    fi
                    # shellcheck source=src/lib/commands/units/launchd.sh
                    source "${_mod}"
                fi
                ;;
            *)
                restic-fleet::common::err \
                    "Unsupported or missing SCHED_BACKEND: '${SCHED_BACKEND}'" \
                    "(expected systemd-219, systemd-system, systemd-user, launchd-daemon, or launchd-agent)."
                return 1
                ;;
        esac
    }

    # Dispatch operation $1 (forwarding remaining arguments) to the loaded
    # restic-fleet::units::<backend>::<op> function.
    _units::backend_call() {
        local _op="$1"
        shift
        case "${_BACKEND_MODULE}" in
            systemd) "restic-fleet::units::systemd::${_op}" "$@" ;;
            launchd) "restic-fleet::units::launchd::${_op}" "$@" ;;
            *)
                restic-fleet::common::err "No scheduler backend module loaded for operation: ${_op}"
                return 1
                ;;
        esac
    }

    # Resolve, verify (assert-not-binary + check-file-perms), and source the manifest,
    # load the scheduler backend, normalize SCHED_CONFIG_DIR/SCHED_UNIT_DIR/SCHED_MANIFEST_FILE/
    # SCHED_WORKING_DIR (avoiding double _DESTDIR prefixing on SCHED_MANIFEST_FILE),
    # and validate global settings and declared jobs.
    _units::load_manifest() {
        local _cfg="${_CONFIG_PATH}"
        if [[ "${_cfg}" != /* && ! -f "${_cfg}" && -f "${_WORKDIR}/${_cfg}" ]]; then
            _cfg="${_WORKDIR}/${_cfg}"
        fi
        # Prefix bare filenames with "./" so Bash source does not search PATH.
        if [[ "${_cfg}" != */* ]]; then
            _cfg="./${_cfg}"
        fi
        # Refuse binary (including git-crypt) or world-writable manifests before sourcing arbitrary shell.
        restic-fleet::common::assert-not-binary "${_cfg}" || return 1
        restic-fleet::common::check-file-perms "${_cfg}" code || return 1

        _units_dsl::reset "${_cfg}"

        local _src_rc=0
        # shellcheck disable=SC1090
        source "${_cfg}" || _src_rc=$?
        if ((_src_rc != 0 || _MANIFEST_ERRORS > 0)); then
            return 1
        fi

        _units::load_backend_module || return 1

        if [[ -z "${SCHED_CONFIG_DIR}" ]]; then
            restic-fleet::common::err "SCHED_CONFIG_DIR is required in ${_cfg}."
            return 1
        fi
        SCHED_CONFIG_DIR="$(_units_dsl::resolve_against_workdir "${SCHED_CONFIG_DIR}")"

        if [[ -n "${SCHED_UNIT_DIR:-}" ]]; then
            SCHED_UNIT_DIR="$(_units_dsl::resolve_against_workdir "${SCHED_UNIT_DIR}")"
        fi

        _units::backend_call apply-defaults || return 1
        _TARGET_UNIT_DIR="$(_units_dsl::prepend_destdir "${SCHED_UNIT_DIR}")"

        # Preserve explicit SCHED_MANIFEST_FILE paths already rooted inside _DESTDIR to
        # avoid double-prefixing during offline packaging or staged tests.
        if [[ -z "${SCHED_MANIFEST_FILE:-}" ]]; then
            _EFFECTIVE_MANIFEST="${_TARGET_UNIT_DIR%/}/.restic-fleet.manifest"
        else
            SCHED_MANIFEST_FILE="$(_units_dsl::resolve_against_workdir "${SCHED_MANIFEST_FILE}")"
            if [[ -n "${_DESTDIR}" && "${SCHED_MANIFEST_FILE}" != "${_DESTDIR}"/* ]]; then
                _EFFECTIVE_MANIFEST="$(_units_dsl::prepend_destdir "${SCHED_MANIFEST_FILE}")"
            else
                _EFFECTIVE_MANIFEST="${SCHED_MANIFEST_FILE}"
            fi
        fi

        if [[ -n "${SCHED_WORKING_DIR}" ]]; then
            SCHED_WORKING_DIR="$(_units_dsl::resolve_against_workdir "${SCHED_WORKING_DIR}")"
        fi

        _units_dsl::validate_bool "SCHED_STATS_ENABLED" "${SCHED_STATS_ENABLED}" || return 1
        _units_dsl::parse_service_environment || return 1

        if [[ "${#_JOB_TYPE[@]}" -eq 0 && "${_SUBCMD}" != "uninstall" ]]; then
            restic-fleet::common::err \
                "Manifest defines no jobs (declare jobs with restic-fleet::job::{backup,check,prune,copy,custom})."
            return 1
        fi

        _units::backend_call validate-jobs || return 1
    }

    # Dispatch enable, disable, or status to "<action>_live", skipping live
    # scheduler calls when _DESTDIR is non-empty.
    _units::run_live_action() {
        local _action="$1"
        local _jobs="${#_JOB_TYPE[@]}"
        if [[ -n "${_DESTDIR}" ]]; then
            if [[ "${_OUTPUT_MODE}" == "json" ]]; then
                printf '{"command":%s,"ok":true,"backend":%s,"unit_dir":%s,"destdir":%s' \
                    "$(_units::json_escape "${_action}")" \
                    "$(_units::json_escape "${SCHED_BACKEND}")" \
                    "$(_units::json_escape "${_TARGET_UNIT_DIR}")" \
                    "$(_units::json_escape "${_DESTDIR}")"
                if [[ "${_action}" == "status" ]]; then
                    printf ',"skipped":true,"reason":"destdir","jobs":%d,"output":""}\n' "${_jobs}"
                else
                    printf ',"skipped":true,"reason":"destdir","jobs":%d}\n' "${_jobs}"
                fi
            else
                restic-fleet::common::info "Skipping live ${_action} because --destdir is set (${_DESTDIR})."
            fi
            return 0
        fi

        if [[ "${_action}" == "status" ]]; then
            restic-fleet::common::log-verbose --scope units \
                "Querying status for ${_jobs} job(s) (${SCHED_BACKEND})..."
            if [[ "${_OUTPUT_MODE}" == "json" ]]; then
                local _status_out="" _status_rc=0 _status_ok="true"
                _status_out="$(_units::backend_call status-live)" || _status_rc=$?
                if [[ "${_status_rc}" -ne 0 ]]; then
                    _status_ok="false"
                fi
                printf '{"command":"status","ok":%s,"backend":%s,"unit_dir":%s' \
                    "${_status_ok}" \
                    "$(_units::json_escape "${SCHED_BACKEND}")" \
                    "$(_units::json_escape "${_TARGET_UNIT_DIR}")"
                printf ',"skipped":false,"jobs":%d,"exit_code":%d,"output":%s}\n' \
                    "${_jobs}" "${_status_rc}" "$(_units::json_escape "${_status_out}")"
                return "${_status_rc}"
            fi
            _units::run_live_cmd _units::backend_call status-live
            return $?
        fi

        local _verb="enabled" _gerund="Enabling"
        if [[ "${_action}" == "disable" ]]; then
            _verb="disabled"
            _gerund="Disabling"
        fi
        restic-fleet::common::log-verbose --scope units \
            "${_gerund} ${_jobs} job(s) (${SCHED_BACKEND})..."
        _units::run_live_cmd _units::backend_call "${_action}-live" || return $?
        if [[ "${_OUTPUT_MODE}" == "json" ]]; then
            printf '{"command":%s,"ok":true,"backend":%s,"unit_dir":%s,"skipped":false,"jobs":%d}\n' \
                "$(_units::json_escape "${_action}")" \
                "$(_units::json_escape "${SCHED_BACKEND}")" \
                "$(_units::json_escape "${_TARGET_UNIT_DIR}")" \
                "${_jobs}"
        else
            restic-fleet::common::info "OK: ${_verb} ${_jobs} job(s) (${SCHED_BACKEND})."
        fi
    }

    # Populate _RENDERED_FILES with LC_ALL=C-sorted relative file paths under
    # stage directory $1 for deterministic manifest ordering.
    _units::collect_staged_files() {
        local _stage="$1"
        _RENDERED_FILES=()
        local _rel
        while IFS= read -r _rel; do
            [[ -n "${_rel}" ]] || continue
            _RENDERED_FILES+=("${_rel}")
        done < <(
            cd "${_stage}"
            find . -type f | sed 's|^\./||' | LC_ALL=C sort
        )
    }

    # Create stage directory $1, run backend render, and index _RENDERED_FILES.
    _units::render_all_to_stage() {
        local _stage="$1"
        mkdir -p "${_stage}"
        _units::backend_call render "${_stage}" || return 1
        _units::collect_staged_files "${_stage}"
    }

    # Render and validate all scheduler units in scratch space, then copy them
    # (mode 0644) into _OUTPUT_DIR without writing a manifest or touching host state.
    _units::cmd_render() {
        local _stage="${_TMP_WORK}/stage"
        restic-fleet::common::log-verbose --scope units "Rendering units (${SCHED_BACKEND})..."
        _units::render_all_to_stage "${_stage}" || return 1
        _units::backend_call validate-staged "${_stage}" || return 1

        mkdir -p "${_OUTPUT_DIR}"
        local _rel _dst
        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            _dst="${_OUTPUT_DIR%/}/${_rel}"
            mkdir -p "$(dirname "${_dst}")"
            install -m 0644 "${_stage}/${_rel}" "${_dst}"
            restic-fleet::common::log-verbose --scope units "Rendered ${_dst}"
        done

        if [[ "${_OUTPUT_MODE}" == "json" ]]; then
            printf '{"command":"render","ok":true,"backend":%s,"unit_dir":%s,"output_dir":%s,"rendered":%d,"files":%s}\n' \
                "$(_units::json_escape "${SCHED_BACKEND}")" \
                "$(_units::json_escape "${_TARGET_UNIT_DIR}")" \
                "$(_units::json_escape "${_OUTPUT_DIR}")" \
                "${#_RENDERED_FILES[@]}" \
                "$(_units::json_array ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"})"
        else
            restic-fleet::common::info \
                "OK: rendered ${#_RENDERED_FILES[@]} unit(s) to ${_OUTPUT_DIR} (${SCHED_BACKEND})."
        fi
    }

    # Write _RENDERED_FILES one relative path per line to $1 (truncating to an
    # empty file when _RENDERED_FILES is empty).
    _units::write_manifest_file() {
        local _path="$1"
        : >"${_path}"
        if ((${#_RENDERED_FILES[@]} > 0)); then
            printf '%s\n' "${_RENDERED_FILES[@]}" >"${_path}"
        fi
    }

    # Reject absolute paths, dot/dotdot segments, and empty/duplicate slashes
    # before joining a manifest entry with _TARGET_UNIT_DIR.
    _units::validate_manifest_rel() {
        local _rel="$1"
        if [[ -z "${_rel}" || "${_rel}" == /* || "${_rel}" == */ ]]; then
            restic-fleet::common::err "Unsafe manifest entry in ${_EFFECTIVE_MANIFEST}: ${_rel}"
            return 1
        fi
        case "/${_rel}/" in
            *//* | */./* | */../*)
                restic-fleet::common::err "Unsafe manifest entry in ${_EFFECTIVE_MANIFEST}: ${_rel}"
                return 1
                ;;
        esac
    }

    # Verify required restic-* binaries in _BIN_DIR, render and validate expected
    # units, and compare installed unit files and _EFFECTIVE_MANIFEST byte-for-byte,
    # reporting all discrepancies before returning 1.
    _units::cmd_check() {
        local _failures=0
        local -a _check_errors=()
        local _msg=""
        local _check_bin_dir
        _check_bin_dir="$(_units_dsl::prepend_destdir "${_BIN_DIR}")"

        restic-fleet::common::log-verbose --scope units "Checking binaries and units (${SCHED_BACKEND})..."

        local _need_fleet=0
        local _i _type
        for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
            _type="${_JOB_TYPE[_i]}"
            case "${_type}" in
                backup | check | prune | copy)
                    _need_fleet=1
                    break
                    ;;
            esac
        done

        if [[ "${_need_fleet}" -eq 1 && ! -x "${_check_bin_dir}/restic-fleet" ]]; then
            _msg="Required agent binary missing or not executable: ${_check_bin_dir}/restic-fleet"
            restic-fleet::common::err "${_msg}"
            _check_errors+=("${_msg}")
            _failures=$((_failures + 1))
        fi

        local _stage="${_TMP_WORK}/check_stage"
        _units::render_all_to_stage "${_stage}" || return 1
        _units::backend_call validate-staged "${_stage}" || return 1

        local _expected_manifest="${_TMP_WORK}/expected.manifest"
        _units::write_manifest_file "${_expected_manifest}"

        local -A _expected_set=()
        local _rel _dst
        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            _expected_set["${_rel}"]=1
            _dst="${_TARGET_UNIT_DIR%/}/${_rel}"
            if [[ ! -f "${_dst}" ]]; then
                _msg="Missing installed unit: ${_dst}"
                restic-fleet::common::err "${_msg}"
                _check_errors+=("${_msg}")
                _failures=$((_failures + 1))
            elif ! cmp -s "${_stage}/${_rel}" "${_dst}"; then
                _msg="Installed unit drifted from configuration: ${_dst}"
                restic-fleet::common::err "${_msg}"
                _check_errors+=("${_msg}")
                _failures=$((_failures + 1))
            else
                restic-fleet::common::log-verbose --scope units "Verified ${_rel}"
            fi
        done

        if [[ ! -f "${_EFFECTIVE_MANIFEST}" || ! -r "${_EFFECTIVE_MANIFEST}" ]]; then
            _msg="Missing manifest file: ${_EFFECTIVE_MANIFEST}"
            restic-fleet::common::err "${_msg}"
            _check_errors+=("${_msg}")
            _failures=$((_failures + 1))
        else
            local -A _actual_set=()
            local _line
            while IFS= read -r _line || [[ -n "${_line}" ]]; do
                _line="$(restic-fleet::common::trim-ws "${_line}")"
                [[ -n "${_line}" ]] || continue
                _units::validate_manifest_rel "${_line}" || return 1
                _actual_set["${_line}"]=1
                if [[ -z "${_expected_set[${_line}]:-}" ]]; then
                    _msg="Orphaned unit listed in manifest: ${_line}"
                    restic-fleet::common::err "${_msg}"
                    _check_errors+=("${_msg}")
                    _failures=$((_failures + 1))
                fi
            done <"${_EFFECTIVE_MANIFEST}"

            for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
                if [[ -z "${_actual_set[${_rel}]:-}" ]]; then
                    _msg="Expected unit missing from manifest: ${_rel}"
                    restic-fleet::common::err "${_msg}"
                    _check_errors+=("${_msg}")
                    _failures=$((_failures + 1))
                fi
            done

            if ! cmp -s "${_expected_manifest}" "${_EFFECTIVE_MANIFEST}"; then
                _msg="Manifest file differs from expected unit set: ${_EFFECTIVE_MANIFEST}"
                restic-fleet::common::err "${_msg}"
                _check_errors+=("${_msg}")
                _failures=$((_failures + 1))
            fi
        fi

        if [[ "${_OUTPUT_MODE}" == "json" ]]; then
            local _ok="true"
            if [[ "${_failures}" -ne 0 ]]; then
                _ok="false"
            fi
            printf '{"command":"check","ok":%s,"backend":%s,"unit_dir":%s,"manifest":%s,"unit_count":%d,"errors":%s}\n' \
                "${_ok}" \
                "$(_units::json_escape "${SCHED_BACKEND}")" \
                "$(_units::json_escape "${_TARGET_UNIT_DIR}")" \
                "$(_units::json_escape "${_EFFECTIVE_MANIFEST}")" \
                "${#_RENDERED_FILES[@]}" \
                "$(_units::json_array ${_check_errors[@]+"${_check_errors[@]}"})"
            if [[ "${_failures}" -ne 0 ]]; then
                return 1
            fi
            return 0
        fi

        if [[ "${_failures}" -ne 0 ]]; then
            return 1
        fi
        restic-fleet::common::info \
            "OK: ${#_RENDERED_FILES[@]} unit(s) and required binaries verified (${SCHED_BACKEND})."
    }

    # Delete relative unit path $1 under _TARGET_UNIT_DIR and remove its parent
    # *.d drop-in directory when empty.
    _units::remove_unit_rel() {
        local _rel="$1"
        _units::validate_manifest_rel "${_rel}" || return 1
        local _path="${_TARGET_UNIT_DIR%/}/${_rel}"
        rm -f -- "${_path}"
        if [[ "${_rel}" == *.d/* ]]; then
            rmdir -- "$(dirname -- "${_path}")" 2>/dev/null || true
        fi
    }

    # Render, validate, and diff-install changed units (mode 0644), prune orphaned
    # paths from the previous manifest (disabling live first when _DESTDIR is empty),
    # update _EFFECTIVE_MANIFEST when changed, and run post-install-live if modified.
    _units::cmd_install() {
        local _stage="${_TMP_WORK}/stage"
        restic-fleet::common::log-verbose --scope units "Rendering and validating units (${SCHED_BACKEND})..."
        _units::render_all_to_stage "${_stage}" || return 1
        _units::backend_call validate-staged "${_stage}" || return 1

        mkdir -p "${_TARGET_UNIT_DIR}"

        local -A _new_set=()
        local -a _installed_paths=()
        local -a _installed_rels=()
        local -a _removed_rels=()
        local _changed=0
        local _unchanged=0
        local _manifest_updated="false"
        local _reloaded="false"
        local _rel _src _dst

        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            _new_set["${_rel}"]=1
            _src="${_stage}/${_rel}"
            _dst="${_TARGET_UNIT_DIR%/}/${_rel}"
            if [[ ! -f "${_dst}" ]] || ! cmp -s "${_src}" "${_dst}"; then
                mkdir -p "$(dirname "${_dst}")"
                install -m 0644 "${_src}" "${_dst}"
                _installed_paths+=("${_dst}")
                _installed_rels+=("${_rel}")
                _changed=1
                restic-fleet::common::log-verbose --scope units "Installed ${_rel}"
            else
                _unchanged=$((_unchanged + 1))
                restic-fleet::common::log-verbose --scope units "Unchanged ${_rel}"
            fi
        done

        # Prune orphans recorded in previous manifest
        if [[ -f "${_EFFECTIVE_MANIFEST}" && -r "${_EFFECTIVE_MANIFEST}" ]]; then
            local -a _old_rels=()
            local _old_rel
            while IFS= read -r _old_rel || [[ -n "${_old_rel}" ]]; do
                _old_rel="$(restic-fleet::common::trim-ws "${_old_rel}")"
                [[ -n "${_old_rel}" ]] || continue
                _units::validate_manifest_rel "${_old_rel}" || return 1
                _old_rels+=("${_old_rel}")
            done <"${_EFFECTIVE_MANIFEST}"
            for _old_rel in ${_old_rels[@]+"${_old_rels[@]}"}; do
                if [[ -z "${_new_set[${_old_rel}]:-}" ]]; then
                    if [[ -z "${_DESTDIR}" ]]; then
                        _units::run_live_cmd _units::backend_call disable-orphan-live "${_old_rel}"
                    fi
                    _units::remove_unit_rel "${_old_rel}" || return 1
                    _removed_rels+=("${_old_rel}")
                    _changed=1
                    restic-fleet::common::log-verbose --scope units "Removed orphan ${_old_rel}"
                fi
            done
        fi

        # Write sorted manifest file only when missing or changed to avoid mtime churn.
        local _new_manifest="${_TMP_WORK}/new.manifest"
        _units::write_manifest_file "${_new_manifest}"
        mkdir -p "$(dirname "${_EFFECTIVE_MANIFEST}")"
        if [[ ! -f "${_EFFECTIVE_MANIFEST}" ]] || ! cmp -s "${_new_manifest}" "${_EFFECTIVE_MANIFEST}"; then
            install -m 0644 "${_new_manifest}" "${_EFFECTIVE_MANIFEST}"
            _manifest_updated="true"
            restic-fleet::common::log-verbose --scope units "Updated manifest ${_EFFECTIVE_MANIFEST}"
        fi

        if [[ -z "${_DESTDIR}" && "${_changed}" -eq 1 ]]; then
            restic-fleet::common::log-verbose --scope units "Reloading scheduler daemon..."
            _units::run_live_cmd \
                _units::backend_call post-install-live ${_installed_paths[@]+"${_installed_paths[@]}"} || return $?
            _reloaded="true"
        elif [[ -n "${_DESTDIR}" ]]; then
            restic-fleet::common::log-verbose --scope units \
                "Skipping live reload because --destdir is set (${_DESTDIR})."
        else
            restic-fleet::common::log-verbose --scope units "Skipping scheduler reload (no unit changes)."
        fi

        if [[ "${_OUTPUT_MODE}" == "json" ]]; then
            local _changed_bool="false"
            if [[ "${_changed}" -eq 1 ]]; then
                _changed_bool="true"
            fi
            printf '{"command":"install","ok":true,"backend":%s,"unit_dir":%s,"manifest":%s,"destdir":%s' \
                "$(_units::json_escape "${SCHED_BACKEND}")" \
                "$(_units::json_escape "${_TARGET_UNIT_DIR}")" \
                "$(_units::json_escape "${_EFFECTIVE_MANIFEST}")" \
                "$(_units::json_escape "${_DESTDIR}")"
            printf ',"changed":%s,"installed":%d,"removed":%d,"unchanged":%d' \
                "${_changed_bool}" "${#_installed_rels[@]}" "${#_removed_rels[@]}" "${_unchanged}"
            printf ',"manifest_updated":%s,"reloaded":%s,"installed_files":%s,"removed_files":%s}\n' \
                "${_manifest_updated}" "${_reloaded}" \
                "$(_units::json_array ${_installed_rels[@]+"${_installed_rels[@]}"})" \
                "$(_units::json_array ${_removed_rels[@]+"${_removed_rels[@]}"})"
        else
            local _staged_note=""
            if [[ -n "${_DESTDIR}" ]]; then
                _staged_note=" [staged: ${_DESTDIR}]"
            fi
            if [[ "${_changed}" -eq 0 ]]; then
                restic-fleet::common::info \
                    "OK: up to date (0 installed, 0 removed, ${_unchanged} unchanged)" \
                    "in ${_TARGET_UNIT_DIR} (${SCHED_BACKEND})${_staged_note}."
            else
                restic-fleet::common::info \
                    "OK: installed ${#_installed_rels[@]}, removed ${#_removed_rels[@]}, unchanged ${_unchanged}" \
                    "unit(s) in ${_TARGET_UNIT_DIR} (${SCHED_BACKEND})${_staged_note}."
            fi
        fi
    }

    # Stop, disable, and delete all managed units (combining _EFFECTIVE_MANIFEST
    # with freshly rendered job paths) plus the manifest file, skipping live hooks
    # when _DESTDIR is non-empty.
    _units::cmd_uninstall() {
        local -a _to_remove=()
        local -a _removed_rels=()
        local -A _seen_rm=()
        local _manifest_removed="false"
        local _reloaded="false"

        if [[ -f "${_EFFECTIVE_MANIFEST}" && -r "${_EFFECTIVE_MANIFEST}" ]]; then
            local _line
            while IFS= read -r _line || [[ -n "${_line}" ]]; do
                _line="$(restic-fleet::common::trim-ws "${_line}")"
                [[ -n "${_line}" ]] || continue
                _units::validate_manifest_rel "${_line}" || return 1
                if [[ -z "${_seen_rm[${_line}]:-}" ]]; then
                    _seen_rm["${_line}"]=1
                    _to_remove+=("${_line}")
                fi
            done <"${_EFFECTIVE_MANIFEST}"
        fi

        # Include freshly rendered paths alongside the manifest so uninstall still
        # cleans up units when the manifest file is missing or incomplete.
        if [[ "${#_JOB_TYPE[@]}" -gt 0 ]]; then
            local _stage="${_TMP_WORK}/uninstall_stage"
            _units::render_all_to_stage "${_stage}" || return 1
            local _rel
            for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
                if [[ -z "${_seen_rm[${_rel}]:-}" ]]; then
                    _seen_rm["${_rel}"]=1
                    _to_remove+=("${_rel}")
                fi
            done
        fi

        if [[ -z "${_DESTDIR}" ]]; then
            restic-fleet::common::log-verbose --scope units \
                "Disabling managed units (${SCHED_BACKEND})..."
            _units::run_live_cmd _units::backend_call uninstall-live ${_to_remove[@]+"${_to_remove[@]}"}
        else
            restic-fleet::common::log-verbose --scope units \
                "Skipping live uninstall because --destdir is set (${_DESTDIR})."
        fi

        local _r _path
        for _r in ${_to_remove[@]+"${_to_remove[@]}"}; do
            _path="${_TARGET_UNIT_DIR%/}/${_r}"
            if [[ -e "${_path}" || -L "${_path}" ]]; then
                _removed_rels+=("${_r}")
                restic-fleet::common::log-verbose --scope units "Removed ${_r}"
            fi
            _units::remove_unit_rel "${_r}" || return 1
        done

        if [[ -e "${_EFFECTIVE_MANIFEST}" || -L "${_EFFECTIVE_MANIFEST}" ]]; then
            _manifest_removed="true"
            restic-fleet::common::log-verbose --scope units "Removed manifest ${_EFFECTIVE_MANIFEST}"
        fi
        rm -f -- "${_EFFECTIVE_MANIFEST}"

        if [[ -z "${_DESTDIR}" ]]; then
            restic-fleet::common::log-verbose --scope units "Reloading scheduler daemon..."
            _units::run_live_cmd _units::backend_call post-uninstall-live || return $?
            _reloaded="true"
        fi

        if [[ "${_OUTPUT_MODE}" == "json" ]]; then
            printf '{"command":"uninstall","ok":true,"backend":%s,"unit_dir":%s,"manifest":%s,"destdir":%s' \
                "$(_units::json_escape "${SCHED_BACKEND}")" \
                "$(_units::json_escape "${_TARGET_UNIT_DIR}")" \
                "$(_units::json_escape "${_EFFECTIVE_MANIFEST}")" \
                "$(_units::json_escape "${_DESTDIR}")"
            printf ',"removed":%d,"manifest_removed":%s,"reloaded":%s,"removed_files":%s}\n' \
                "${#_removed_rels[@]}" "${_manifest_removed}" "${_reloaded}" \
                "$(_units::json_array ${_removed_rels[@]+"${_removed_rels[@]}"})"
        else
            local _staged_note=""
            if [[ -n "${_DESTDIR}" ]]; then
                _staged_note=" [staged: ${_DESTDIR}]"
            fi
            restic-fleet::common::info \
                "OK: removed ${#_removed_rels[@]} unit(s) from ${_TARGET_UNIT_DIR} (${SCHED_BACKEND})${_staged_note}."
        fi
    }

    # Parse CLI flags, set up temporary scratch space, load and validate the
    # manifest, and dispatch the requested subcommand.
    restic-fleet::units::main() {
        _units::parse_cli "$@" || exit 1

        _TMP_WORK="$(mktemp -d)"
        trap '_units::cleanup_tmp' EXIT

        _units::load_manifest || exit 1

        case "${_SUBCMD}" in
            render) _units::cmd_render ;;
            install) _units::cmd_install ;;
            uninstall) _units::cmd_uninstall ;;
            enable | disable | status) _units::run_live_action "${_SUBCMD}" ;;
            check) _units::cmd_check ;;
        esac
    }

    if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
        _units::resolve_dir || return 1
        _units::ensure_core || return 1
    fi
fi

# Invoke restic-fleet::units::main only when executed directly.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    _units::resolve_bootstrap_dir || exit 1
    _units::ensure_core || exit 1
    restic-fleet::common::bootstrap-platform "$0" "$@"
    _units::resolve_dir || exit 1
    restic-fleet::units::main "$@"
fi
