# shellcheck shell=bash
#
# Shared runtime helpers for restic-fleet scripts and libraries.
#
# Role:
#   Provides logging, string helpers, platform/PATH bootstrapping,
#   restic command parsing, array validation, git-crypt ciphertext and file
#   permission checks, env sourcing, prerequisite checks, log rotation,
#   optional-library loading, pre-flight and job-exit orchestration, and
#   notification/host/origin helpers.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_COMMON_LOADED so repeated sourcing is a no-op.
#
# Globals initialized (preserving caller-set values when already defined):
#   RESTIC_FLEET_PLATFORM    Detected OS token (darwin, synology, linux, unknown).
#   RESTIC_FLEET_LIB_DIR     Canonical restic-fleet library directory (set by bin/*).
#   RESTIC_CMD               Indexed argv array parsed from REPO_RESTIC_CMD.
#   _RESTIC_CMD_SOURCE       Private cache of the raw string parsed into RESTIC_CMD.
#
# Compatibility:
#   Supports Bash 4.1+ on Linux, Synology DSM (systemd 219; native OS paths
#   kept ahead of Entware /opt/bin), and macOS (re-execs under Homebrew Bash 4.1+
#   from stock Bash 3.2). Avoids local -n namerefs (Bash 4.3+) and guards empty
#   array expansions with ${arr[@]+"${arr[@]}"} for set -u on Bash < 4.4.

if [[ -n "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_COMMON_LOADED=1

RESTIC_FLEET_PLATFORM="${RESTIC_FLEET_PLATFORM:-}"
RESTIC_FLEET_LIB_DIR="${RESTIC_FLEET_LIB_DIR:-}"
if ! declare -p RESTIC_CMD >/dev/null 2>&1; then
    RESTIC_CMD=()
fi
_RESTIC_CMD_SOURCE=""

# Write an error line prefixed with "ERROR: " to stderr.
# Forces IFS=' ' so "$*" joins arguments with single spaces regardless of the
# caller's IFS.
# Arguments:
#   Message fragments to join and print.
# Outputs:
#   Writes one formatted line to stderr.
restic-fleet::common::err() {
    local IFS=' '
    printf 'ERROR: %s\n' "$*" >&2
}

# Write a warning line prefixed with "Warning: " to stderr.
# Forces IFS=' ' so "$*" joins arguments with single spaces regardless of the
# caller's IFS.
# Arguments:
#   Message fragments to join and print.
# Outputs:
#   Writes one formatted line to stderr.
restic-fleet::common::warn() {
    local IFS=' '
    printf 'Warning: %s\n' "$*" >&2
}

# Write an informational line to stdout.
# Forces IFS=' ' so "$*" joins arguments with single spaces regardless of the
# caller's IFS.
# Arguments:
#   Message fragments to join and print.
# Outputs:
#   Writes one line to stdout.
restic-fleet::common::info() {
    local IFS=' '
    printf '%s\n' "$*"
}

# Trim leading and trailing POSIX whitespace using pure Bash expansion.
# Arguments:
#   $1  Input string (defaults to empty string).
# Outputs:
#   Writes the trimmed string to stdout without a trailing newline.
restic-fleet::common::trim_ws() {
    local _s="${1-}"
    _s="${_s#"${_s%%[![:space:]]*}"}"
    _s="${_s%"${_s##*[![:space:]]}"}"
    printf '%s' "${_s}"
}

# Strip trailing slashes from a path while preserving root "/".
# Arguments:
#   $1  Path string (defaults to empty string).
# Outputs:
#   Writes the normalized path to stdout without a trailing newline.
restic-fleet::common::strip_slashes() {
    local _p="${1-}"
    while [[ "${_p}" != "/" && "${_p}" == */ ]]; do
        _p="${_p%/}"
    done
    printf '%s' "${_p}"
}

# Deduplicate colon-delimited PATH entries while preserving first-seen order.
# Drops empty segments and prints the resulting string with a trailing newline.
_dedupe_path() {
    local _raw="$1"
    local _result=""
    local _entry
    local -a _parts=()
    local IFS=':'
    read -r -a _parts <<<"${_raw}" || true
    for _entry in ${_parts[@]+"${_parts[@]}"}; do
        [[ -n "${_entry}" ]] || continue
        case ":${_result}:" in
            *":${_entry}:"*) continue ;;
        esac
        _result="${_result:+${_result}:}${_entry}"
    done
    printf '%s\n' "${_result}"
}

# Detect the host platform token used for PATH normalization and MQTT origin.
# On Linux, checks for DSM's /etc/VERSION marker to distinguish Synology from
# generic Linux.
# Globals:
#   RESTIC_FLEET_DSM_VERSION_FILE   Optional path overriding /etc/VERSION.
# Outputs:
#   Writes darwin, synology, linux, or unknown to stdout.
restic-fleet::common::detect_platform() {
    local _uname_s=""
    local _dsm_version_file="${RESTIC_FLEET_DSM_VERSION_FILE:-/etc/VERSION}"
    _uname_s="$(uname -s 2>/dev/null || true)"
    case "${_uname_s}" in
        Darwin)
            printf 'darwin\n'
            ;;
        Linux)
            if [[ -f "${_dsm_version_file}" ]]; then
                printf 'synology\n'
            else
                printf 'linux\n'
            fi
            ;;
        *)
            printf 'unknown\n'
            ;;
    esac
}

# Normalize PATH for the active platform and re-exec under Bash 4.1+ on macOS.
# Must run before helpers that depend on Bash 4.1+ features or GNU readlink -f
# (such as resolve_path on stock macOS). On macOS with Bash < 4, exec
# replaces the current process with _RESTIC_FLEET_REEXECED=1 to prevent loops.
# On Synology DSM, native OS paths are kept ahead of Entware /opt/bin:/opt/sbin
# so Entware tools do not shadow DSM system binaries while remaining fallbacks.
# Globals:
#   RESTIC_FLEET_PLATFORM            Set to the detected platform token.
#   PATH                             Exported with deduplicated platform ordering.
#   RESTIC_FLEET_BIN_PATH            Optional prefix prepended ahead of defaults.
#   RESTIC_FLEET_BASH_MAJOR_OVERRIDE Optional Bash major override for testing.
#   RESTIC_FLEET_HOMEBREW_BASH       Optional Bash 4.1+ binary path; only falls back
#                                    to /usr/local/bin/bash when unset.
#   _RESTIC_FLEET_REEXECED           Guards against infinite re-exec loops.
# Arguments:
#   $1    Script path to re-exec on macOS (defaults to $0).
#   $@    Remaining arguments forwarded verbatim to the re-execed script.
# Returns:
#   0 on success (does not return if macOS re-exec succeeds).
#   1 if macOS Bash 4.1+ is missing or re-exec fails to upgrade Bash.
restic-fleet::common::bootstrap_platform() {
    local _script="${1:-${0}}"
    if [[ $# -gt 0 ]]; then
        shift
    fi

    local _platform
    _platform="$(restic-fleet::common::detect_platform)"
    RESTIC_FLEET_PLATFORM="${_platform}"

    local _bin_prefix="${RESTIC_FLEET_BIN_PATH:-}"
    local _existing_path="${PATH:-}"

    case "${_platform}" in
        darwin)
            local _darwin_paths="/opt/homebrew/opt/coreutils/libexec/gnubin:/opt/homebrew/bin:/usr/local/bin"
            PATH="$(_dedupe_path "${_bin_prefix:+${_bin_prefix}:}${_darwin_paths}:${_existing_path}")"
            export PATH

            local _bash_major="${RESTIC_FLEET_BASH_MAJOR_OVERRIDE:-${BASH_VERSINFO[0]:-0}}"
            local _bash_minor="${BASH_VERSINFO[1]:-0}"
            if [[ -n "${RESTIC_FLEET_BASH_MAJOR_OVERRIDE:-}" ]]; then
                _bash_minor=1
            fi
            if ((_bash_major < 4 || (_bash_major == 4 && _bash_minor < 1))); then
                local _brew_bash="${RESTIC_FLEET_HOMEBREW_BASH:-/opt/homebrew/bin/bash}"
                if [[ -z "${RESTIC_FLEET_HOMEBREW_BASH:-}" && ! -x "${_brew_bash}" && -x "/usr/local/bin/bash" ]]; then
                    _brew_bash="/usr/local/bin/bash"
                fi
                if [[ "${_RESTIC_FLEET_REEXECED:-0}" == "1" ]]; then
                    restic-fleet::common::err \
                        "Bash 4.1+ is required on macOS; re-exec via ${_brew_bash} did not upgrade Bash."
                    return 1
                fi
                if [[ ! -x "${_brew_bash}" ]]; then
                    restic-fleet::common::err "Bash 4.1+ is required on macOS; executable not found: ${_brew_bash}"
                    return 1
                fi
                _RESTIC_FLEET_REEXECED=1 exec "${_brew_bash}" "${_script}" "$@"
            fi
            ;;
        synology)
            # Keep DSM native paths ahead of Entware /opt/bin:/opt/sbin.
            local _dsm_native
            _dsm_native="/usr/sbin:/usr/bin:/sbin:/bin:/usr/syno/sbin:/usr/syno/bin:/usr/local/sbin:/usr/local/bin"
            local _extra=""
            local _entry _norm
            local -a _parts=()
            local IFS=':'
            read -r -a _parts <<<"${_existing_path}" || true
            for _entry in ${_parts[@]+"${_parts[@]}"}; do
                [[ -n "${_entry}" ]] || continue
                _norm="${_entry%/}"
                [[ -n "${_norm}" ]] || _norm="/"
                case "${_norm}" in
                    /opt/bin | /opt/sbin) continue ;;
                esac
                _extra="${_extra:+${_extra}:}${_entry}"
            done
            PATH="$(_dedupe_path "${_bin_prefix:+${_bin_prefix}:}${_dsm_native}:${_extra}:/opt/bin:/opt/sbin")"
            export PATH
            ;;
        *)
            if [[ -n "${_bin_prefix}" ]]; then
                PATH="$(_dedupe_path "${_bin_prefix}:${_existing_path}")"
                export PATH
            fi
            ;;
    esac
}

# Parse REPO_RESTIC_CMD into the RESTIC_CMD argv array.
# Takes no arguments; reads REPO_RESTIC_CMD (defaulting to "restic"). Splitting
# into an array prevents word-splitting bugs and eval when invoking wrapper
# commands such as "sudo restic" or custom paths.
# Globals:
#   REPO_RESTIC_CMD     Raw command string (defaults to "restic").
#   RESTIC_CMD          Overwritten with the parsed command tokens.
#   _RESTIC_CMD_SOURCE  Updated to the raw string that produced RESTIC_CMD.
# Returns:
#   0 if at least one token was parsed.
#   1 on unexpected argument or if REPO_RESTIC_CMD is whitespace-only.
restic-fleet::common::parse_restic_command() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::common::parse_restic_command: ${1:-}"
        return 1
    fi

    local _raw="${REPO_RESTIC_CMD:-restic}"
    local -a _words=()
    local IFS=$' \t\n'
    read -r -d '' -a _words <<<"${_raw}" || true
    RESTIC_CMD=()
    _RESTIC_CMD_SOURCE=""
    if [[ "${#_words[@]}" -eq 0 ]]; then
        restic-fleet::common::err "REPO_RESTIC_CMD is empty."
        return 1
    fi
    RESTIC_CMD=("${_words[@]}")
    _RESTIC_CMD_SOURCE="${_raw}"
}

# Lazily parse REPO_RESTIC_CMD if RESTIC_CMD is empty or its source string changed.
# Leaves manually populated RESTIC_CMD arrays intact when _RESTIC_CMD_SOURCE is empty.
_ensure_restic_command() {
    local _current="${REPO_RESTIC_CMD:-restic}"
    if [[ "${#RESTIC_CMD[@]}" -eq 0 ]]; then
        restic-fleet::common::parse_restic_command || return 1
    elif [[ -n "${_RESTIC_CMD_SOURCE}" && "${_current}" != "${_RESTIC_CMD_SOURCE}" ]]; then
        restic-fleet::common::parse_restic_command || return 1
    fi
}

# Ensure RESTIC_CMD is parsed and its executable exists in PATH or on disk.
# Globals:
#   REPO_RESTIC_CMD     Read via _ensure_restic_command.
#   RESTIC_CMD          Populated if stale/empty; RESTIC_CMD[0] is verified.
#   _RESTIC_CMD_SOURCE  Updated if re-parsed.
# Returns:
#   0 if RESTIC_CMD is non-empty and RESTIC_CMD[0] is executable via command -v.
#   1 if REPO_RESTIC_CMD is empty or the executable cannot be found.
restic-fleet::common::validate_restic_command() {
    _ensure_restic_command || return 1
    if ! command -v "${RESTIC_CMD[0]}" >/dev/null 2>&1; then
        restic-fleet::common::err "Restic command executable not found: ${RESTIC_CMD[0]}"
        return 1
    fi
}

# Validate that a CLI option received a non-empty value argument.
# Intended to be called before shifting the option, passing the caller's $#.
# Arguments:
#   $1  Option flag name (e.g., --env-file) for error reporting.
#   $2  Remaining argument count ($#) including the flag itself.
#   $3  Candidate option value (defaults to empty string).
#   $4  Optional description for error output (defaults to "a non-empty value").
# Returns:
#   0 if argc >= 2 and value is non-empty; 1 otherwise.
restic-fleet::common::require_opt_value() {
    local flag="$1"
    local argc="$2"
    local value="${3:-}"
    local hint="${4:-a non-empty value}"

    if ((argc < 2)) || [[ -z "${value}" ]]; then
        restic-fleet::common::err "${flag} requires ${hint}."
        return 1
    fi
}

# Validate that a variable is unset or a Bash indexed array (normalize empty scalar).
# Avoids eval and local -n namerefs (Bash 4.3+) so it works
# safely on Bash 4.1+. Returns 0 unchanged when the variable is unset or
# declare -p starts with "declare -a". Unsets an empty scalar string ("") and
# returns 0 so ${VAR[@]+"${VAR[@]}"} expands to 0 elements. Rejects non-empty
# scalar strings and associative arrays (declare -A) with an actionable error
# showing Bash array syntax.
# Arguments:
#   $1  Variable name to validate (valid Bash identifier).
# Side effects:
#   Unsets $1 in the current shell when it is set to an empty scalar string.
# Returns:
#   0 when unset, an indexed array, or an empty scalar that was unset cleanly.
#   1 on missing/extra/invalid variable name, non-empty scalar, readonly empty
#     scalar, associative array, or nameref.
restic-fleet::common::require_array() {
    local _rf_req_arr_name="${1:-}"
    local _rf_req_arr_decl=""

    if [[ $# -eq 0 || -z "${_rf_req_arr_name}" ]]; then
        restic-fleet::common::err "restic-fleet::common::require_array requires a variable name."
        return 1
    fi
    if [[ $# -gt 1 ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::common::require_array: $2"
        return 1
    fi
    if [[ ! "${_rf_req_arr_name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        restic-fleet::common::err "Invalid variable name for restic-fleet::common::require_array: ${_rf_req_arr_name}"
        return 1
    fi

    if ! _rf_req_arr_decl="$(declare -p "${_rf_req_arr_name}" 2>/dev/null)"; then
        return 0
    fi

    if [[ "${_rf_req_arr_decl#declare -a}" != "${_rf_req_arr_decl}" ]]; then
        return 0
    fi

    if [[ "${_rf_req_arr_decl#declare -A}" != "${_rf_req_arr_decl}" ]]; then
        restic-fleet::common::err \
            "${_rf_req_arr_name} must be a Bash indexed array, not an associative array" \
            "(use ${_rf_req_arr_name}=('--option' '/path with spaces'))."
        return 1
    fi

    if [[ "${_rf_req_arr_decl#declare -n}" != "${_rf_req_arr_decl}" ]]; then
        restic-fleet::common::err \
            "${_rf_req_arr_name} must be a Bash indexed array" \
            "(use ${_rf_req_arr_name}=('--option' '/path with spaces'))."
        return 1
    fi

    if [[ "${_rf_req_arr_decl}" != *=* ]]; then
        return 0
    fi

    if [[ -z "${!_rf_req_arr_name-}" ]]; then
        if ! unset -v "${_rf_req_arr_name}" 2>/dev/null; then
            restic-fleet::common::err \
                "${_rf_req_arr_name} must be a Bash indexed array" \
                "(use ${_rf_req_arr_name}=('--option' '/path with spaces')); cannot unset readonly string."
            return 1
        fi
        return 0
    fi

    restic-fleet::common::err \
        "${_rf_req_arr_name} must be a Bash indexed array, not a string" \
        "(use ${_rf_req_arr_name}=('--option' '/path with spaces'))."
    return 1
}

# Resolve an executable by explicit path or PATH lookup.
# Paths containing "/" are checked directly (-f and -x) without searching PATH;
# bare names are resolved with command -v.
# Arguments:
#   $1  Executable path or command name.
# Outputs:
#   Writes the resolved executable path to stdout on success.
# Returns:
#   0 if found and executable; 1 if empty, missing, or not executable.
restic-fleet::common::resolve_exec() {
    local bin="${1:-}"
    if [[ -z "${bin}" ]]; then
        return 1
    fi
    if [[ "${bin}" == */* ]]; then
        if [[ -f "${bin}" && -x "${bin}" ]]; then
            printf '%s\n' "${bin}"
            return 0
        fi
        return 1
    fi
    command -v "${bin}" 2>/dev/null
}

# Verify plaintext and permissions, then source an env file with allexport (set -a).
# Prepends "./" to bare filenames so Bash source does not search PATH, rejects
# git-crypt ciphertext and world-writable files/directories (warning on
# group-writable or group/world-readable secrets) before evaluating any code,
# restores the caller's prior allexport state so set -a never leaks outward,
# and un-exports MQTT_PASSWORD so broker passwords stay in-process only.
# Arguments:
#   $1  Path to the env file to source.
#   $2  Optional error message logged only when sourcing exits non-zero.
# Side effects:
#   Evaluates file contents in the current shell and exports assigned variables
#   (except MQTT_PASSWORD, which is kept in-process via export -n) so child
#   processes inherit repository settings without broker credentials.
# Returns:
#   0 on success; 1 if assert_decrypted or check_file_perms fails; otherwise
#   the sourced file's exit code.
restic-fleet::common::source_env_file() {
    local file="$1"
    local err_msg="${2:-}"
    local had_allexport=0
    local exit_code=0

    [[ "${file}" == */* ]] || file="./${file}"
    restic-fleet::common::assert_decrypted "${file}" || return 1
    restic-fleet::common::check_file_perms "${file}" secret || return 1

    case "$-" in
        *a*) had_allexport=1 ;;
    esac
    export -n MQTT_PASSWORD
    set -a
    # shellcheck disable=SC1090
    source "${file}" || exit_code=$?
    if [[ "${had_allexport}" -eq 0 ]]; then
        set +a
    fi
    export -n MQTT_PASSWORD

    if [[ "${exit_code}" -ne 0 && -n "${err_msg}" ]]; then
        restic-fleet::common::err "${err_msg}"
    fi
    return "${exit_code}"
}

# Return 0 when NetworkManager nm-online pre-flight gating is enabled.
_nm_online_preflight_enabled() {
    [[ "${REPO_PREFLIGHT_NM_ONLINE:-false}" == "true" ]]
}

# Verify that a required command is available via command -v.
# Arguments:
#   $1  Command name or executable path to look up.
# Returns:
#   0 if found; 1 after logging an error if missing.
restic-fleet::common::require_cmd() {
    local cmd="$1"
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        restic-fleet::common::err "'${cmd}' command not found. Aborting!"
        return 1
    fi
}

# Verify required commands up front for the active script and enabled features.
# Always checks RESTIC_CMD[0] and date. Checks jq when --jq is passed or when
# REPO_NOTIFY_BACKENDS includes mqtt (note that REPO_MQTT_ENABLED=true and
# REPO_PREFLIGHT_MQTT=true do not check jq unless --jq is passed). Also checks
# flock (--lock), gzip (when RESTIC_FLEET_LOG_DIR is set), mosquitto_pub (MQTT
# publishing or mqtt notification backend), mosquitto_sub (MQTT pre-flight), and
# nm-online (REPO_PREFLIGHT_NM_ONLINE=true).
# Globals:
#   RESTIC_CMD, REPO_RESTIC_CMD, REPO_NOTIFY_BACKENDS, REPO_MQTT_ENABLED,
#   RESTIC_FLEET_LOG_DIR, REPO_PREFLIGHT_NM_ONLINE, REPO_PREFLIGHT_MQTT.
# Arguments:
#   --lock  Require flock for local concurrency locking.
#   --jq    Require jq for JSON processing.
# Returns:
#   0 if all required executables are available; 1 on unknown option or missing cmd.
restic-fleet::common::check_prereqs() {
    local need_lock=0
    local need_jq=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --lock)
                need_lock=1
                shift
                ;;
            --jq)
                need_jq=1
                shift
                ;;
            *)
                restic-fleet::common::err "Unknown check_prereqs option: $1"
                return 1
                ;;
        esac
    done

    restic-fleet::common::validate_restic_command || return 1

    if [[ "${need_jq}" -eq 1 ||
        " ${REPO_NOTIFY_BACKENDS:-none} " == *[[:space:]]mqtt[[:space:]]* ]]; then
        restic-fleet::common::require_cmd jq || return 1
    fi

    if [[ "${need_lock}" -eq 1 ]]; then
        restic-fleet::common::require_cmd flock || return 1
    fi

    restic-fleet::common::require_cmd date || return 1

    if [[ -n "${RESTIC_FLEET_LOG_DIR:-}" ]]; then
        restic-fleet::common::require_cmd gzip || return 1
    fi

    if [[ "${REPO_MQTT_ENABLED:-false}" == "true" ||
        " ${REPO_NOTIFY_BACKENDS:-none} " == *[[:space:]]mqtt[[:space:]]* ]]; then
        restic-fleet::common::require_cmd mosquitto_pub || return 1
    fi

    if [[ "${REPO_PREFLIGHT_MQTT:-false}" == "true" ]]; then
        restic-fleet::common::require_cmd mosquitto_sub || return 1
    fi

    if _nm_online_preflight_enabled; then
        restic-fleet::common::require_cmd nm-online || return 1
    fi
}

# Resolve and run restic-stats while preserving its exact exit status.
# Uses resolve_exec so explicit paths (containing "/") are checked directly and
# bare names are searched in PATH.
# Arguments:
#   $1  Path or command name of the restic-stats executable.
#   $@  Arguments forwarded verbatim to restic-stats.
# Returns:
#   0 on success.
#   1 if stats_bin is empty or cannot be resolved to an executable.
#   * Exact exit code returned by restic-stats on failure.
restic-fleet::common::run_restic_stats() {
    local stats_bin="${1:-}"
    local resolved=""
    local exit_code=0

    if [[ -z "${stats_bin}" ]]; then
        restic-fleet::common::err "restic-stats executable path is empty."
        return 1
    fi
    shift

    resolved="$(restic-fleet::common::resolve_exec "${stats_bin}" || true)"
    if [[ -z "${resolved}" ]]; then
        restic-fleet::common::err "restic-stats executable not found: ${stats_bin}"
        return 1
    fi

    "${resolved}" "$@" || exit_code=$?
    if [[ "${exit_code}" -ne 0 ]]; then
        if ! restic-fleet::common::is_graceful_stop "${exit_code}"; then
            restic-fleet::common::err "restic-stats failed (exit ${exit_code})."
        fi
        return "${exit_code}"
    fi
}

# Reject missing, unreadable, or git-crypt encrypted files.
# Reads the first 9 bytes with head and od (LC_ALL=C) and rejects the git-crypt
# magic header "\0GITCRYPT" (004749544352595054) before files are sourced.
# Arguments:
#   $1  File path to inspect.
# Returns:
#   0 if the file exists, is readable, and does not start with the git-crypt magic.
#   1 if the path is empty, missing, unreadable, or appears encrypted.
restic-fleet::common::assert_decrypted() {
    local _file="${1:-}"
    if [[ -z "${_file}" ]]; then
        restic-fleet::common::err "restic-fleet::common::assert_decrypted requires a file path."
        return 1
    fi
    if [[ ! -f "${_file}" || ! -r "${_file}" ]]; then
        restic-fleet::common::err "File does not exist or is not readable: ${_file}"
        return 1
    fi
    local _read_file="${_file}"
    case "${_read_file}" in
        /* | ./* | ../*) ;;
        *) _read_file="./${_read_file}" ;;
    esac
    local _hex=""
    if ! _hex="$(head -c 9 "${_read_file}" | LC_ALL=C od -An -tx1 2>/dev/null | tr -d ' \t\n\r')"; then
        restic-fleet::common::err "Failed to inspect file header: ${_file}"
        return 1
    fi
    if [[ "${_hex}" == "004749544352595054" ]]; then
        restic-fleet::common::err "File appears to be git-crypt encrypted (unlock the repository first): ${_file}"
        return 1
    fi
}

# Validate file and parent-directory permissions before sourcing Bash config/env files.
# Uses POSIX find -L with -prune and -perm so symlinked dotfile configs inspect
# target modes rather than 0777 symlinks, avoiding stat dialects and ls parsing.
# Policy:
#   - World-writable (-perm -0002) file or parent directory: log error and return 1.
#   - Group-writable (-perm -0020) file or parent directory: log warning and continue.
#   - Group- or world-readable (\( -perm -0040 -o -perm -0004 \)) secret file:
#     log warning and continue (skipped for "code" files).
# Arguments:
#   $1  File path to inspect.
#   $2  File kind: "secret" (env files) or "code" (backup configs and manifests).
# Outputs:
#   Writes warnings or errors to stderr via warn / err.
# Returns:
#   0 when the file exists, is readable, and neither file nor parent dir is world-writable.
#   1 on invalid arguments, missing/unreadable file, find failure, or world-writable mode.
restic-fleet::common::check_file_perms() {
    local _file="${1:-}"
    local _kind="${2:-}"

    if [[ -z "${_file}" ]]; then
        restic-fleet::common::err "restic-fleet::common::check_file_perms requires a file path."
        return 1
    fi
    if [[ $# -gt 2 ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::common::check_file_perms: $3"
        return 1
    fi
    case "${_kind}" in
        secret | code) ;;
        *)
            restic-fleet::common::err \
                "restic-fleet::common::check_file_perms kind must be 'secret' or 'code' (got '${_kind}')."
            return 1
            ;;
    esac

    if [[ ! -f "${_file}" || ! -r "${_file}" ]]; then
        restic-fleet::common::err "File does not exist or is not readable: ${_file}"
        return 1
    fi

    local _display_dir="."
    if [[ "${_file}" == */* ]]; then
        _display_dir="${_file%/*}"
        while [[ "${_display_dir}" != "/" && "${_display_dir}" == */ ]]; do
            _display_dir="${_display_dir%/}"
        done
        [[ -n "${_display_dir}" ]] || _display_dir="/"
    fi

    local _find_file="${_file}"
    case "${_find_file}" in
        /* | ./* | ../*) ;;
        *) _find_file="./${_find_file}" ;;
    esac

    local _find_dir="${_display_dir}"
    case "${_find_dir}" in
        /* | . | .. | ./* | ../*) ;;
        *) _find_dir="./${_find_dir}" ;;
    esac

    local _dir_hits="" _file_hits="" _hit=""
    if ! _dir_hits="$(find -L "${_find_dir}" -prune \( -perm -0002 -o -perm -0020 \) -print 2>/dev/null)"; then
        restic-fleet::common::err "Failed to inspect directory permissions for '${_display_dir}' (${_file})."
        return 1
    fi

    if [[ "${_kind}" == "secret" ]]; then
        if ! _file_hits="$(
            find -L "${_find_file}" -prune \
                \( -perm -0002 -o -perm -0020 -o -perm -0040 -o -perm -0004 \) -print 2>/dev/null
        )"; then
            restic-fleet::common::err "Failed to inspect file permissions for: ${_file}"
            return 1
        fi
    else
        if ! _file_hits="$(
            find -L "${_find_file}" -prune \( -perm -0002 -o -perm -0020 \) -print 2>/dev/null
        )"; then
            restic-fleet::common::err "Failed to inspect file permissions for: ${_file}"
            return 1
        fi
    fi

    if [[ -z "${_dir_hits}" && -z "${_file_hits}" ]]; then
        return 0
    fi

    if [[ -n "${_file_hits}" ]]; then
        if ! _hit="$(find -L "${_find_file}" -prune -perm -0002 -print 2>/dev/null)"; then
            restic-fleet::common::err "Failed to inspect file permissions for: ${_file}"
            return 1
        fi
        if [[ -n "${_hit}" ]]; then
            restic-fleet::common::err \
                "Refusing to load world-writable configuration file: ${_file} (fix with: chmod go-w)"
            return 1
        fi
    fi

    if [[ -n "${_dir_hits}" ]]; then
        if ! _hit="$(find -L "${_find_dir}" -prune -perm -0002 -print 2>/dev/null)"; then
            restic-fleet::common::err "Failed to inspect directory permissions for '${_display_dir}' (${_file})."
            return 1
        fi
        if [[ -n "${_hit}" ]]; then
            restic-fleet::common::err \
                "Refusing to load configuration file from world-writable directory '${_display_dir}':" \
                "${_file} (fix with: chmod o-w)"
            return 1
        fi
        restic-fleet::common::warn \
            "Configuration directory '${_display_dir}' is group-writable for ${_file} (recommended: chmod g-w)"
    fi

    if [[ -n "${_file_hits}" ]]; then
        if ! _hit="$(find -L "${_find_file}" -prune -perm -0020 -print 2>/dev/null)"; then
            restic-fleet::common::err "Failed to inspect file permissions for: ${_file}"
            return 1
        fi
        if [[ -n "${_hit}" ]]; then
            if [[ "${_kind}" == "secret" ]]; then
                restic-fleet::common::warn \
                    "Configuration file is group-writable: ${_file} (recommended: chmod 0600)"
            else
                restic-fleet::common::warn \
                    "Configuration file is group-writable: ${_file} (recommended: chmod g-w)"
            fi
        fi

        if [[ "${_kind}" == "secret" ]]; then
            if ! _hit="$(find -L "${_find_file}" -prune \( -perm -0040 -o -perm -0004 \) -print 2>/dev/null)"; then
                restic-fleet::common::err "Failed to inspect file permissions for: ${_file}"
                return 1
            fi
            if [[ -n "${_hit}" ]]; then
                restic-fleet::common::warn \
                    "Secret configuration file is readable by group or others: ${_file} (recommended: chmod 0600)"
            fi
        fi
    fi
}

# Rotate oversized top-level *.log files in RESTIC_FLEET_LOG_DIR with gzip archives.
# No-op when RESTIC_FLEET_LOG_DIR is unset or does not exist. For each *.log
# larger than RESTIC_FLEET_LOG_MAX_BYTES (default 10485760 / 10 MiB), deletes
# archives with generation >= RESTIC_FLEET_LOG_MAX_GENERATIONS (default 5),
# shifts generations (max-1)..1 upward, compresses the current log to a
# PID-scoped temp file in the same directory for atomic rename to .1.gz, and
# truncates the active log in place (copytruncate). When max generations is 0,
# removes existing .gz archives before truncating.
# Globals:
#   RESTIC_FLEET_LOG_DIR              Directory containing *.log files (optional).
#   RESTIC_FLEET_LOG_MAX_BYTES        Non-negative byte threshold (default 10485760).
#   RESTIC_FLEET_LOG_MAX_GENERATIONS  Non-negative archive count (default 5).
# Returns:
#   0 on success or when rotation is disabled / directory is absent.
#   1 on invalid numeric settings, missing gzip (when needed), or gzip failure.
restic-fleet::common::rotate_logs() {
    local _log_dir="${RESTIC_FLEET_LOG_DIR:-}"
    if [[ -z "${_log_dir}" || ! -d "${_log_dir}" ]]; then
        return 0
    fi

    local _max_bytes="${RESTIC_FLEET_LOG_MAX_BYTES:-10485760}"
    local _max_gens="${RESTIC_FLEET_LOG_MAX_GENERATIONS:-5}"

    if [[ ! "${_max_bytes}" =~ ^[0-9]+$ ]]; then
        restic-fleet::common::err "RESTIC_FLEET_LOG_MAX_BYTES must be a non-negative integer: ${_max_bytes}"
        return 1
    fi
    if [[ ! "${_max_gens}" =~ ^[0-9]+$ ]]; then
        restic-fleet::common::err "RESTIC_FLEET_LOG_MAX_GENERATIONS must be a non-negative integer: ${_max_gens}"
        return 1
    fi
    _max_bytes=$((10#${_max_bytes}))
    _max_gens=$((10#${_max_gens}))

    local _log_file _size _i _stale _gen_str _tmp_gz
    for _log_file in "${_log_dir}"/*.log; do
        [[ -f "${_log_file}" ]] || continue
        _size="$(wc -c <"${_log_file}" | tr -d ' \t\n')"
        _size=$((10#${_size}))
        ((_size <= _max_bytes)) && continue

        if ((_max_gens > 0)); then
            if ! command -v gzip >/dev/null 2>&1; then
                restic-fleet::common::err "gzip is required to rotate logs in ${_log_dir}"
                return 1
            fi

            for _stale in "${_log_file}".*.gz; do
                [[ -f "${_stale}" ]] || continue
                _gen_str="${_stale#"${_log_file}."}"
                _gen_str="${_gen_str%.gz}"
                if [[ "${_gen_str}" =~ ^[0-9]+$ ]] && ((10#${_gen_str} >= _max_gens)); then
                    rm -f -- "${_stale}"
                fi
            done

            for ((_i = _max_gens - 1; _i >= 1; _i--)); do
                if [[ -f "${_log_file}.${_i}.gz" ]]; then
                    mv -f -- "${_log_file}.${_i}.gz" "${_log_file}.$((_i + 1)).gz"
                fi
            done

            _tmp_gz="${_log_file}.1.gz.tmp.$$"
            if ! gzip -c <"${_log_file}" >"${_tmp_gz}"; then
                rm -f -- "${_tmp_gz}"
                restic-fleet::common::err "Failed to compress log file: ${_log_file}"
                return 1
            fi
            mv -f -- "${_tmp_gz}" "${_log_file}.1.gz"
        else
            for _stale in "${_log_file}".*.gz; do
                [[ -f "${_stale}" ]] && rm -f -- "${_stale}"
            done
        fi

        # Truncate in place so open stdout/stderr and log-tail descriptors stay valid.
        : >"${_log_file}"
    done
}

# Canonicalize a filesystem path or PATH command through symlinks.
# When given a bare name that does not exist in the current directory, resolves
# it via command -v first. Relies on readlink -f (on macOS, call
# bootstrap_platform first so Homebrew GNU coreutils is ahead of BSD binaries).
# Arguments:
#   $1  Filesystem path or command name to resolve.
# Outputs:
#   Writes the canonical path from readlink -f to stdout.
# Returns:
#   0 on success; 1 if empty or if readlink -f fails.
restic-fleet::common::resolve_path() {
    local target="${1:-}"
    local resolved_cmd=""

    if [[ -z "${target}" ]]; then
        restic-fleet::common::err "restic-fleet::common::resolve_path requires a path."
        return 1
    fi
    if [[ "${target}" != */* && ! -e "${target}" && ! -L "${target}" ]]; then
        if resolved_cmd="$(command -v "${target}" 2>/dev/null)" && [[ "${resolved_cmd}" == */* ]]; then
            target="${resolved_cmd}"
        fi
    fi

    readlink -f -- "${target}"
}

# Conditionally source optional libraries enabled by loaded configuration.
# Sources hooks.sh when nm-online, custom pre-flight, MQTT pre-flight, or (with
# --with-post-verify as $2) REPO_POST_VERIFY_CMD is configured. Sources mqtt.sh
# when MQTT publishing, mqtt notification backend, or MQTT pre-flight is enabled.
# Sources notify.sh when REPO_NOTIFY_BACKENDS is non-empty and not literally
# "none". Call after config::load so all config toggles are populated.
# Globals:
#   REPO_PREFLIGHT_NM_ONLINE, REPO_PREFLIGHT_CMD, REPO_POST_VERIFY_CMD,
#   REPO_PREFLIGHT_MQTT, REPO_MQTT_ENABLED, REPO_NOTIFY_BACKENDS.
# Arguments:
#   $1  Directory containing hooks.sh, mqtt.sh, and notify.sh.
#   $2  Optional "--with-post-verify" flag for callers that invoke
#       restic-fleet::hooks::run_post_verify.
# Side effects:
#   Sources enabled library files into the current shell.
# Returns:
#   0 on success (or propagates sourcing errors).
restic-fleet::common::load_optional_libs() {
    local lib_dir="$1"
    local with_post_verify=0
    local load_hooks=0
    local load_mqtt=0

    if [[ "${2:-}" == "--with-post-verify" ]]; then
        with_post_verify=1
    fi

    if _nm_online_preflight_enabled ||
        [[ -n "${REPO_PREFLIGHT_CMD:-}" || "${REPO_PREFLIGHT_MQTT:-false}" == "true" ]] ||
        { [[ "${with_post_verify}" -eq 1 && -n "${REPO_POST_VERIFY_CMD:-}" ]]; }; then
        load_hooks=1
    fi
    if [[ "${load_hooks}" -eq 1 ]]; then
        # shellcheck source=/dev/null
        source "${lib_dir}/hooks.sh"
    fi

    if [[ "${REPO_MQTT_ENABLED:-false}" == "true" ||
        " ${REPO_NOTIFY_BACKENDS:-none} " == *[[:space:]]mqtt[[:space:]]* ||
        "${REPO_PREFLIGHT_MQTT:-false}" == "true" ]]; then
        load_mqtt=1
    fi
    if [[ "${load_mqtt}" -eq 1 ]]; then
        # shellcheck source=/dev/null
        source "${lib_dir}/mqtt.sh"
    fi

    if [[ -n "${REPO_NOTIFY_BACKENDS:-}" && "${REPO_NOTIFY_BACKENDS}" != "none" ]]; then
        # shellcheck source=/dev/null
        source "${lib_dir}/notify.sh"
    fi
}

# Run loaded pre-flight hooks with optional MQTT Skipped state and alerts.
# Silent no-op returning 0 if hooks.sh was not sourced (_RESTIC_FLEET_HOOKS_LOADED
# is unset). On failure, optionally publishes retained repo discovery and
# {"state":"Skipped"} to --state-topic (ignoring publish errors) when
# REPO_MQTT_ENABLED=true, then logs and notifies as warn (on SIGTERM when
# --graceful-stop is set) or err.
# Callers passing --graceful-stop must have sourced lock.sh for
# restic-fleet::lock::is_graceful_stop. Callers passing a non-empty --state-topic
# with REPO_MQTT_ENABLED=true must have sourced mqtt.sh and built repo discovery.
# Globals:
#   _RESTIC_FLEET_HOOKS_LOADED               Gates whether hooks run.
#   REPO_MQTT_ENABLED                        Gates MQTT Skipped publishing.
#   HASS_REPO_CONFIG_TOPIC                   Used when publishing Skipped state.
#   HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD Used when publishing Skipped state.
# Arguments:
#   $1                   Human-readable job label for logs and notifications.
#   --graceful-stop      Treat SIGTERM exits as warnings instead of errors.
#   --state-topic <str>  Optional MQTT topic to publish {"state":"Skipped"} to
#                        (an empty value is accepted and disables publishing).
# Returns:
#   0 if hooks are unloaded or all gates pass.
#   1 on an unknown option.
#   * Exact exit code returned by restic-fleet::hooks::run_preflight on failure.
restic-fleet::common::run_preflight() {
    local job_label="$1"
    local graceful_stop=0
    local state_topic=""
    local preflight_exit=0
    shift

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --graceful-stop)
                graceful_stop=1
                shift
                ;;
            --state-topic)
                state_topic="${2:-}"
                shift 2
                ;;
            *)
                restic-fleet::common::err "Unknown run_preflight option: $1"
                return 1
                ;;
        esac
    done

    if [[ -z "${_RESTIC_FLEET_HOOKS_LOADED:-}" ]]; then
        return 0
    fi

    restic-fleet::hooks::run_preflight || preflight_exit=$?
    if [[ "${preflight_exit}" -eq 0 ]]; then
        return 0
    fi

    if [[ -n "${state_topic}" && "${REPO_MQTT_ENABLED:-false}" == "true" ]]; then
        restic-fleet::mqtt::publish -r "${HASS_REPO_CONFIG_TOPIC}" \
            "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD}" || true
        restic-fleet::mqtt::publish -r "${state_topic}" '{"state":"Skipped"}' || true
    fi

    if [[ "${graceful_stop}" -eq 1 ]] && restic-fleet::lock::is_graceful_stop "${preflight_exit}"; then
        restic-fleet::common::warn \
            "Pre-flight checks stopped for ${job_label} (SIGTERM, exit ${preflight_exit})."
        restic-fleet::common::notify warn "${job_label}" \
            "Backup stopped during pre-flight (SIGTERM, exit ${preflight_exit})."
    else
        restic-fleet::common::err "Pre-flight checks failed for ${job_label} (exit ${preflight_exit})."
        restic-fleet::common::notify err "${job_label}" "Pre-flight checks failed (exit ${preflight_exit})."
    fi
    return "${preflight_exit}"
}

# Send a notification when notify.sh is loaded, swallowing backend failures.
# Intentionally a silent no-op before notify.sh is sourced so callers can emit
# alerts unconditionally without checking _RESTIC_FLEET_NOTIFY_LOADED. Never
# aborts the caller or masks a backup exit code.
# Globals:
#   _RESTIC_FLEET_NOTIFY_LOADED  Gates dispatch to restic-fleet::notify::send.
# Arguments:
#   $@  Forwarded to restic-fleet::notify::send (severity, title, [message]).
# Returns:
#   0 always.
restic-fleet::common::notify() {
    if [[ -n "${_RESTIC_FLEET_NOTIFY_LOADED:-}" ]]; then
        restic-fleet::notify::send "$@" || true
    fi
}

# Return 0 for graceful SIGTERM stops via lock::is_graceful_stop or fallback.
# Globals:
#   RESTIC_EXIT_SIGNAL  Default signal name when $2 is omitted or empty.
# Arguments:
#   $1  Optional exit code (default 0).
#   $2  Optional signal name (defaults to RESTIC_EXIT_SIGNAL).
# Returns:
#   0 for SIGTERM stop; 1 otherwise.
restic-fleet::common::is_graceful_stop() {
    if declare -F restic-fleet::lock::is_graceful_stop >/dev/null 2>&1; then
        restic-fleet::lock::is_graceful_stop "$@"
        return $?
    fi
    local _rc="${1:-0}"
    local _sig="${2:-${RESTIC_EXIT_SIGNAL:-}}"
    if [[ "${_sig}" == "TERM" ]]; then
        return 0
    fi
    if [[ -n "${_sig}" ]]; then
        return 1
    fi
    [[ "${_rc}" =~ ^[0-9]+$ && "${_rc}" -eq 143 ]]
}

# Report a locked job's exit status via MQTT state transition and notification.
# Implements the D-07 shared exit-reporting policy across restic-fleet agents:
#   - Exit 0: silent no-op returning 0.
#   - Graceful SIGTERM stop (exit 143 or signal TERM): logs a stderr warning,
#     reverts --state-topic to retained {"state":"Idle"} when --mqtt-running=1
#     and REPO_MQTT_ENABLED=true, and notifies warn.
#   - Exit 11 without --reason (repository lock held by another host):
#     * "fail" policy (backup, copy): publishes retained {"state":"Failure"}
#       when --lock-acquired=1 and REPO_MQTT_ENABLED=true, and notifies err.
#     * "skip" policy (check, prune): publishes retained {"state":"Skipped"}
#       when --lock-acquired=1 and REPO_MQTT_ENABLED=true, and notifies warn.
#   - Non-empty --reason or other non-zero exits: publishes retained
#     {"state":"Failure"} when --lock-acquired=1 and REPO_MQTT_ENABLED=true, and
#     notifies err with "<reason> (exit <code>)." when --reason is non-empty
#     (even on exit 11 from a follow-up step) or "<action> failed (exit <code>)."
#     otherwise.
# MQTT publish errors are ignored so exit reporting never masks the job exit code.
# Globals:
#   REPO_MQTT_ENABLED   Gates MQTT state publishing when "true".
#   RESTIC_EXIT_SIGNAL  Consulted by common::is_graceful_stop when --signal is empty.
# Arguments:
#   $1                      Human-readable job label (notification title).
#   $2                      Action prefix (e.g. "Backup", "Repository check").
#   $3                      Exit-11 policy: "fail" or "skip".
#   $4                      Numeric job exit code (0 is a no-op; non-numeric -> 1).
#   --signal <name>         Optional signal name (e.g. TERM, INT, HUP, or "").
#   --state-topic <topic>   Optional MQTT state topic (empty disables publishing).
#   --lock-acquired <0|1>   1 when this subshell holds the local flock (default 0).
#   --mqtt-running <0|1>    1 when MQTT Running state was published (default 0).
#   --reason <text>         Optional failure detail overriding "<action> failed"
#                           and taking precedence over the exit-11 policy.
# Returns:
#   0 on valid arguments; 1 on missing required arguments or invalid options.
restic-fleet::common::report_job_exit() {
    if [[ $# -lt 4 ]]; then
        restic-fleet::common::err \
            "restic-fleet::common::report_job_exit requires <job_label> <action> <fail|skip> <exit_code>."
        return 1
    fi

    local _job_label="$1"
    local _action="$2"
    local _exit11_policy="$3"
    local _exit_code="$4"
    local _signal_name=""
    local _state_topic=""
    local _lock_acquired=0
    local _mqtt_running=0
    local _reason=""
    shift 4

    if [[ -z "${_job_label}" ]]; then
        restic-fleet::common::err "restic-fleet::common::report_job_exit requires a non-empty job label."
        return 1
    fi
    if [[ -z "${_action}" ]]; then
        restic-fleet::common::err "restic-fleet::common::report_job_exit requires a non-empty action label."
        return 1
    fi
    case "${_exit11_policy}" in
        fail | skip) ;;
        *)
            restic-fleet::common::err \
                "Invalid exit-11 policy for restic-fleet::common::report_job_exit (expected fail or skip):" \
                "${_exit11_policy}"
            return 1
            ;;
    esac
    if [[ ! "${_exit_code}" =~ ^[0-9]+$ ]]; then
        _exit_code=1
    fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --signal)
                if [[ $# -lt 2 ]]; then
                    restic-fleet::common::err "--signal requires a value argument."
                    return 1
                fi
                _signal_name="$2"
                shift 2
                ;;
            --state-topic)
                if [[ $# -lt 2 ]]; then
                    restic-fleet::common::err "--state-topic requires a value argument."
                    return 1
                fi
                _state_topic="$2"
                shift 2
                ;;
            --lock-acquired)
                if [[ $# -lt 2 ]] || { [[ "$2" != "0" && "$2" != "1" ]]; }; then
                    restic-fleet::common::err "--lock-acquired requires 0 or 1."
                    return 1
                fi
                _lock_acquired="$2"
                shift 2
                ;;
            --mqtt-running)
                if [[ $# -lt 2 ]] || { [[ "$2" != "0" && "$2" != "1" ]]; }; then
                    restic-fleet::common::err "--mqtt-running requires 0 or 1."
                    return 1
                fi
                _mqtt_running="$2"
                shift 2
                ;;
            --reason)
                if [[ $# -lt 2 ]]; then
                    restic-fleet::common::err "--reason requires a value argument."
                    return 1
                fi
                _reason="$2"
                shift 2
                ;;
            *)
                restic-fleet::common::err "Unknown option for restic-fleet::common::report_job_exit: $1"
                return 1
                ;;
        esac
    done

    if [[ "${_exit_code}" -eq 0 ]]; then
        return 0
    fi

    if restic-fleet::common::is_graceful_stop "${_exit_code}" "${_signal_name}"; then
        restic-fleet::common::warn "${_action} stopped for ${_job_label} (SIGTERM, exit ${_exit_code})."
        if [[ "${_mqtt_running}" -eq 1 && -n "${_state_topic}" && "${REPO_MQTT_ENABLED:-false}" == "true" ]]; then
            restic-fleet::mqtt::publish -r "${_state_topic}" '{"state":"Idle"}' || true
        fi
        restic-fleet::common::notify warn "${_job_label}" "${_action} stopped (SIGTERM, exit ${_exit_code})."
        return 0
    fi

    if [[ -z "${_reason}" && "${_exit_code}" -eq 11 ]]; then
        if [[ "${_exit11_policy}" == "skip" ]]; then
            if [[ "${_lock_acquired}" -eq 1 && -n "${_state_topic}" && "${REPO_MQTT_ENABLED:-false}" == "true" ]]; then
                restic-fleet::mqtt::publish -r "${_state_topic}" '{"state":"Skipped"}' || true
            fi
            restic-fleet::common::notify warn "${_job_label}" \
                "${_action} skipped: repository lock held by another host (exit 11)."
        else
            if [[ "${_lock_acquired}" -eq 1 && -n "${_state_topic}" && "${REPO_MQTT_ENABLED:-false}" == "true" ]]; then
                restic-fleet::mqtt::publish -r "${_state_topic}" '{"state":"Failure"}' || true
            fi
            restic-fleet::common::notify err "${_job_label}" \
                "${_action} failed: repository lock held by another host (exit 11)."
        fi
        return 0
    fi

    if [[ "${_lock_acquired}" -eq 1 && -n "${_state_topic}" && "${REPO_MQTT_ENABLED:-false}" == "true" ]]; then
        restic-fleet::mqtt::publish -r "${_state_topic}" '{"state":"Failure"}' || true
    fi

    if [[ -n "${_reason}" ]]; then
        restic-fleet::common::notify err "${_job_label}" "${_reason} (exit ${_exit_code})."
    else
        restic-fleet::common::notify err "${_job_label}" "${_action} failed (exit ${_exit_code})."
    fi
}

# Resolve the short hostname used in job labels and MQTT device names.
# Returns REPO_HOST_NAME verbatim when set; otherwise checks hostname and
# uname -n, stripping any domain suffix at the first ".".
# Globals:
#   REPO_HOST_NAME  Explicit override (returned unchanged).
# Outputs:
#   Writes the resolved hostname to stdout (may be empty if all probes fail).
restic-fleet::common::host_name() {
    local raw_hostname=""

    if [[ -n "${REPO_HOST_NAME:-}" ]]; then
        printf '%s\n' "${REPO_HOST_NAME}"
        return 0
    fi

    raw_hostname="$(hostname 2>/dev/null || uname -n 2>/dev/null || true)"
    printf '%s\n' "${raw_hostname%%.*}"
}

# Resolve the Home Assistant MQTT origin name for the active scheduler.
# Globals:
#   MQTT_ORIGIN_NAME  Optional explicit override (returned unchanged).
# Outputs:
#   Writes MQTT_ORIGIN_NAME, or launchd (darwin), systemd (linux/synology), or
#   restic-fleet (unknown) to stdout.
restic-fleet::common::origin_name() {
    local platform=""

    if [[ -n "${MQTT_ORIGIN_NAME:-}" ]]; then
        printf '%s\n' "${MQTT_ORIGIN_NAME}"
        return 0
    fi

    platform="$(restic-fleet::common::detect_platform)"
    case "${platform}" in
        darwin) printf 'launchd\n' ;;
        linux | synology) printf 'systemd\n' ;;
        *) printf 'restic-fleet\n' ;;
    esac
}
