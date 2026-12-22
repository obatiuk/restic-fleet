# shellcheck shell=bash
#
# Local concurrency locking, exit traps, and bounded unlock recovery.
#
# Role:
#   Provides flock-based exclusive locking on a dynamically allocated file
#   descriptor, signal deferral around locked subshells, graceful SIGTERM stop
#   classification, and an EXIT/INT/TERM/HUP cleanup handler that runs bounded
#   restic unlock (never on exit 11), invokes RESTIC_EXIT_CALLBACK, cleans
#   registered temp files, and releases the local lock.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_LOCK_LOADED so repeated sourcing is a no-op, and self-sources
#   common.sh from its own directory (or ./common.sh) if not already loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   REPO_LOCK_FILE          Active or configured lock file path.
#   RESTIC_LOCK_FD          Dynamic FD opened by acquire (empty when unlocked).
#   REPO_LOCK_NONBLOCK      Default non-blocking flag ("false").
#   REPO_LOCK_WAIT          Default flock -w timeout in seconds (empty = wait).
#   REPO_UNLOCK_TIMEOUT     timeout(1) limit for restic unlock (default 15).
#   REPO_UNLOCK_ON_EXIT     Master switch allowing armed exit unlocks ("true").
#   RESTIC_EXIT_CALLBACK    Optional function or command run by on_exit.
#   RESTIC_EXIT_SIGNAL      Signal captured by on_exit (INT, TERM, HUP, or "").
#   _RESTIC_UNLOCK_ARMED    1 when non-zero, non-11 exit should run unlock.
#   _RESTIC_EXIT_TRAP_RAN   Re-entrancy guard so on_exit executes once.
#   _RESTIC_LOCK_OWNER_PID  BASHPID of the shell that locked RESTIC_LOCK_FD.
#   _RESTIC_PARENT_SIGNALS_DEFERRED  1 while parent traps are saved/deferred.
#   _RESTIC_SAVED_TRAP_INT  Saved "trap -p INT" output.
#   _RESTIC_SAVED_TRAP_TERM Saved "trap -p TERM" output.
#   _RESTIC_SAVED_TRAP_HUP  Saved "trap -p HUP" output.
#   _RESTIC_LOCK_SYSTEM_DIRS Colon-delimited system lock directory candidates.
#
# Compatibility:
#   Requires Bash 4.1+ for dynamic {var}>file FD allocation and
#   BASHPID. Avoids local -n namerefs and guards empty array expansions with
#   ${arr[@]+"${arr[@]}"} for set -u safety on Bash < 4.4.

if [[ -n "${_RESTIC_FLEET_LOCK_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_LOCK_LOADED=1

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    if [[ "${BASH_SOURCE[0]}" == */* ]]; then
        # shellcheck source=src/lib/common.sh
        source "${BASH_SOURCE[0]%/*}/common.sh"
    else
        # shellcheck source=src/lib/common.sh
        source "./common.sh"
    fi
fi

REPO_LOCK_FILE="${REPO_LOCK_FILE:-}"
RESTIC_LOCK_FD="${RESTIC_LOCK_FD:-}"
REPO_LOCK_NONBLOCK="${REPO_LOCK_NONBLOCK:-false}"
REPO_LOCK_WAIT="${REPO_LOCK_WAIT:-}"
REPO_UNLOCK_TIMEOUT="${REPO_UNLOCK_TIMEOUT:-15}"
REPO_UNLOCK_ON_EXIT="${REPO_UNLOCK_ON_EXIT:-true}"
RESTIC_EXIT_CALLBACK="${RESTIC_EXIT_CALLBACK:-}"
RESTIC_EXIT_SIGNAL=""

_RESTIC_UNLOCK_ARMED="${_RESTIC_UNLOCK_ARMED:-0}"
_RESTIC_EXIT_TRAP_RAN=0
_RESTIC_LOCK_OWNER_PID=""
_RESTIC_PARENT_SIGNALS_DEFERRED=0
_RESTIC_SAVED_TRAP_INT=""
_RESTIC_SAVED_TRAP_TERM=""
_RESTIC_SAVED_TRAP_HUP=""
_RESTIC_LOCK_SYSTEM_DIRS="${_RESTIC_LOCK_SYSTEM_DIRS-/run/lock:/run:/var/run}"

# Return 0 when $1 resolves (following symlinks) to a non-world-writable path.
_lock_dir_not_world_writable() {
    local _dir="$1"
    case "${_dir}" in
        /* | ./* | ../*) ;;
        *) _dir="./${_dir}" ;;
    esac
    local _match=""
    _match="$(find -L "${_dir}" -prune ! -perm -0002 -print 2>/dev/null)" || return 1
    [[ -n "${_match}" ]]
}

# Resolve and ensure a 0700 user cache lock directory when creatable/writable.
_lock_resolve_user_cache_dir() {
    local _cache_base=""
    if [[ -n "${XDG_CACHE_HOME:-}" ]]; then
        _cache_base="$(restic-fleet::common::strip_slashes "${XDG_CACHE_HOME}")"
    elif [[ -n "${HOME:-}" ]]; then
        local _home_clean=""
        _home_clean="$(restic-fleet::common::strip_slashes "${HOME}")"
        if [[ "${_home_clean}" == "/" ]]; then
            _home_clean=""
        fi
        _cache_base="${_home_clean}/.cache"
    else
        return 1
    fi

    local _cache_dir="${_cache_base}/restic-fleet"
    if [[ "${_cache_base}" == "/" ]]; then
        _cache_dir="/restic-fleet"
    fi

    if [[ ! -e "${_cache_dir}" && ! -L "${_cache_dir}" ]]; then
        if [[ -d "${_cache_base}" && -w "${_cache_base}" ]]; then
            (umask 0077 && mkdir -p "${_cache_dir}") 2>/dev/null || return 1
        elif [[ ! -e "${_cache_base}" && ! -L "${_cache_base}" ]]; then
            local _cache_parent="."
            if [[ "${_cache_base}" == */* ]]; then
                _cache_parent="${_cache_base%/*}"
                [[ -n "${_cache_parent}" ]] || _cache_parent="/"
            fi
            if [[ -d "${_cache_parent}" && -w "${_cache_parent}" ]]; then
                (umask 0077 && mkdir -p "${_cache_dir}") 2>/dev/null || return 1
            else
                return 1
            fi
        else
            return 1
        fi
    fi

    if [[ ! -L "${_cache_dir}" && -d "${_cache_dir}" && -w "${_cache_dir}" && -O "${_cache_dir}" ]] &&
        _lock_dir_not_world_writable "${_cache_dir}"; then
        printf '%s\n' "${_cache_dir}"
        return 0
    fi
    return 1
}

# Resolve the local lock file path using explicit-then-runtime precedence.
# Precedence: explicit $1, then REPO_LOCK_FILE, then writable user-owned and
# non-world-writable XDG_RUNTIME_DIR, then the first existing writable and
# non-world-writable system lock directory (/run/lock, /run, /var/run), then
# ${XDG_CACHE_HOME:-$HOME/.cache}/restic-fleet (created 0700 when creatable),
# falling back to /tmp last. Forward slashes in RESTIC_FLEET_ENV_NAME (default
# "default") are replaced with "_" so env names stay flat filenames. Trailing
# slashes on candidate directories are stripped so paths never double slashes.
# Globals:
#   REPO_LOCK_FILE            Used when $1 is empty and REPO_LOCK_FILE is set.
#   RESTIC_FLEET_ENV_NAME     Embedded in the default filename (default "default").
#   XDG_RUNTIME_DIR           Preferred per-user runtime directory when safe.
#   XDG_CACHE_HOME            Preferred user cache base ahead of $HOME/.cache.
#   HOME                      Fallback base for $HOME/.cache/restic-fleet.
#   _RESTIC_LOCK_SYSTEM_DIRS  Colon-delimited system lock directory candidates.
# Arguments:
#   $1  Optional explicit lock file path.
# Outputs:
#   Writes the resolved lock file path followed by a newline to stdout.
# Returns:
#   0 always.
restic-fleet::lock::resolve_file() {
    local _explicit="${1:-}"
    if [[ -n "${_explicit}" ]]; then
        printf '%s\n' "${_explicit}"
        return 0
    fi
    if [[ -n "${REPO_LOCK_FILE:-}" ]]; then
        printf '%s\n' "${REPO_LOCK_FILE}"
        return 0
    fi

    local _env_name="${RESTIC_FLEET_ENV_NAME:-default}"
    _env_name="${_env_name//\//_}"

    local _runtime_dir="${XDG_RUNTIME_DIR:-}"
    if [[ -n "${_runtime_dir}" && -d "${_runtime_dir}" && -w "${_runtime_dir}" && -O "${_runtime_dir}" ]] &&
        _lock_dir_not_world_writable "${_runtime_dir}"; then
        _runtime_dir="$(restic-fleet::common::strip_slashes "${_runtime_dir}")"
        if [[ "${_runtime_dir}" == "/" ]]; then
            _runtime_dir=""
        fi
        printf '%s/restic-fleet-%s.lock\n' "${_runtime_dir}" "${_env_name}"
        return 0
    fi

    local _sys_dirs="${_RESTIC_LOCK_SYSTEM_DIRS-/run/lock:/run:/var/run}"
    if [[ -n "${_sys_dirs}" ]]; then
        local -a _sys_candidates=()
        local _candidate=""
        IFS=':' read -r -a _sys_candidates <<<"${_sys_dirs}" || true
        for _candidate in ${_sys_candidates[@]+"${_sys_candidates[@]}"}; do
            [[ -n "${_candidate}" ]] || continue
            if [[ -d "${_candidate}" && -w "${_candidate}" ]] &&
                _lock_dir_not_world_writable "${_candidate}"; then
                _candidate="$(restic-fleet::common::strip_slashes "${_candidate}")"
                if [[ "${_candidate}" == "/" ]]; then
                    _candidate=""
                fi
                printf '%s/restic-fleet-%s.lock\n' "${_candidate}" "${_env_name}"
                return 0
            fi
        done
    fi

    local _cache_lock_dir=""
    if _cache_lock_dir="$(_lock_resolve_user_cache_dir)"; then
        printf '%s/restic-fleet-%s.lock\n' "${_cache_lock_dir}" "${_env_name}"
        return 0
    fi

    printf '/tmp/restic-fleet-%s.lock\n' "${_env_name}"
}

# Acquire an exclusive flock on a dynamically allocated file descriptor.
# Validates that the lock path is neither a symlink nor a file owned by another
# user before and after opening in append mode ("exec {RESTIC_LOCK_FD}>>",
# never truncating existing files), then runs flock -x (adding -n for
# non-blocking mode or -w <timeout> to wait). Records BASHPID in
# _RESTIC_LOCK_OWNER_PID so this shell refuses double-acquisition while a
# forked subshell with a different BASHPID is not blocked from taking its own
# lock. Takes no options or positional arguments; configuration comes from
# REPO_LOCK_FILE, REPO_LOCK_NONBLOCK, and REPO_LOCK_WAIT.
# Globals:
#   REPO_LOCK_FILE          Read via resolve_file; updated to the resolved path.
#   REPO_LOCK_NONBLOCK      Non-blocking toggle ("true" or "1").
#   REPO_LOCK_WAIT          Wait timeout (non-negative int or decimal).
#   RESTIC_FLEET_ENV_NAME   Read via resolve_file.
#   XDG_RUNTIME_DIR         Read via resolve_file.
#   RESTIC_LOCK_FD          Set to the open numeric FD; cleared on failure.
#   _RESTIC_LOCK_OWNER_PID  Set to BASHPID on success; cleared on failure.
# Side effects:
#   Creates or opens the lock file in append mode and holds an exclusive kernel
#   flock until restic-fleet::lock::release runs or this process closes the FD.
# Returns:
#   0 on success.
#   1 on unexpected argument, lock already held by this BASHPID, missing flock
#     binary, invalid timeout, missing/unwritable dir, unsafe/symlinked/unowned
#     lock path, or open failure.
#   * Exact exit code returned by flock when lock acquisition fails.
restic-fleet::lock::acquire() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::lock::acquire: ${1:-}"
        return 1
    fi

    local _nonblock="${REPO_LOCK_NONBLOCK:-false}"
    local _wait="${REPO_LOCK_WAIT:-}"

    if [[ -n "${RESTIC_LOCK_FD:-}" && "${_RESTIC_LOCK_OWNER_PID:-}" == "${BASHPID}" ]]; then
        restic-fleet::common::err \
            "Lock already held on FD ${RESTIC_LOCK_FD} (${REPO_LOCK_FILE}); release before re-acquiring."
        return 1
    fi

    if ! command -v flock >/dev/null 2>&1; then
        restic-fleet::common::err "flock executable not found in PATH."
        return 1
    fi

    if [[ -n "${_wait}" && ! "${_wait}" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        restic-fleet::common::err "REPO_LOCK_WAIT must be a non-negative number: ${_wait}"
        return 1
    fi

    local _lock_file
    _lock_file="$(restic-fleet::lock::resolve_file)"

    local _lock_dir="."
    if [[ "${_lock_file}" == */* ]]; then
        _lock_dir="${_lock_file%/*}"
        if [[ -z "${_lock_dir}" ]]; then
            _lock_dir="/"
        fi
    fi
    if [[ ! -d "${_lock_dir}" || ! -w "${_lock_dir}" ]]; then
        restic-fleet::common::err "Lock file directory does not exist or is not writable: ${_lock_dir}"
        return 1
    fi

    if [[ -L "${_lock_file}" ]]; then
        restic-fleet::common::err "Refusing symlinked lock file: ${_lock_file}"
        return 1
    fi
    if [[ -e "${_lock_file}" ]]; then
        if [[ ! -f "${_lock_file}" ]]; then
            restic-fleet::common::err "Refusing non-regular lock file: ${_lock_file}"
            return 1
        fi
        if [[ ! -O "${_lock_file}" ]]; then
            restic-fleet::common::err "Refusing lock file not owned by current user: ${_lock_file}"
            return 1
        fi
    fi

    REPO_LOCK_FILE="${_lock_file}"
    if ! exec {RESTIC_LOCK_FD}>>"${REPO_LOCK_FILE}"; then
        RESTIC_LOCK_FD=""
        restic-fleet::common::err "Failed to open lock file: ${REPO_LOCK_FILE}"
        return 1
    fi

    if [[ -L "${REPO_LOCK_FILE}" || ! -f "${REPO_LOCK_FILE}" || ! -O "${REPO_LOCK_FILE}" ]]; then
        local _unsafe_fd="${RESTIC_LOCK_FD}"
        RESTIC_LOCK_FD=""
        _RESTIC_LOCK_OWNER_PID=""
        if [[ "${_unsafe_fd}" =~ ^[0-9]+$ ]]; then
            exec {_unsafe_fd}>&- || true
        fi
        restic-fleet::common::err \
            "Refusing unsafe lock file after open (symlink, non-regular, or not owned by current user):" \
            "${REPO_LOCK_FILE}"
        return 1
    fi

    local -a _flock_args=(-x)
    if [[ "${_nonblock}" == "true" || "${_nonblock}" == "1" ]]; then
        _flock_args+=(-n)
    elif [[ -n "${_wait}" ]]; then
        _flock_args+=(-w "${_wait}")
    fi

    local _rc=0
    flock "${_flock_args[@]}" "${RESTIC_LOCK_FD}" || _rc=$?
    if [[ "${_rc}" -ne 0 ]]; then
        local _failed_fd="${RESTIC_LOCK_FD}"
        RESTIC_LOCK_FD=""
        _RESTIC_LOCK_OWNER_PID=""
        if [[ "${_failed_fd}" =~ ^[0-9]+$ ]]; then
            exec {_failed_fd}>&- || true
        fi
        restic-fleet::common::err "Failed to acquire exclusive lock on ${REPO_LOCK_FILE} (exit ${_rc})."
        return "${_rc}"
    fi
    _RESTIC_LOCK_OWNER_PID="${BASHPID}"
}

# Release and close the dynamic lock FD (idempotent).
# Clears RESTIC_LOCK_FD and _RESTIC_LOCK_OWNER_PID before unlocking and closing
# so re-entrant calls cannot double-close. Calls "flock -u" only when this
# shell owns the lock (or owner is unset): in a forked child subshell, calling
# "flock -u" would unlock the parent's shared open file description, whereas
# closing the child's FD leaves the parent's lock intact.
# Globals:
#   RESTIC_LOCK_FD          Read and cleared unconditionally when non-empty.
#   _RESTIC_LOCK_OWNER_PID  Read to verify ownership and cleared.
# Returns:
#   0 always (unlock/close errors are suppressed).
restic-fleet::lock::release() {
    if [[ -z "${RESTIC_LOCK_FD:-}" ]]; then
        return 0
    fi
    local _fd="${RESTIC_LOCK_FD}"
    local _owner="${_RESTIC_LOCK_OWNER_PID:-}"
    RESTIC_LOCK_FD=""
    _RESTIC_LOCK_OWNER_PID=""
    if [[ -z "${_owner}" || "${_owner}" == "${BASHPID}" ]] && command -v flock >/dev/null 2>&1; then
        flock -u "${_fd}" 2>/dev/null || true
    fi
    if [[ "${_fd}" =~ ^[0-9]+$ ]]; then
        exec {_fd}>&- || true
    fi
    return 0
}

# Arm automatic restic unlock on non-zero, non-11 exit when allowed by config.
# Intended to be called in the same shell as install_exit_trap (never inside
# command substitution) immediately before mutating restic commands so setup
# or read-only failures never trigger "restic unlock".
# Globals:
#   REPO_UNLOCK_ON_EXIT  Must equal "true" (default) for arming to take effect.
#   _RESTIC_UNLOCK_ARMED Set to 1 when REPO_UNLOCK_ON_EXIT is "true".
# Returns:
#   0 always.
restic-fleet::lock::arm_unlock() {
    if [[ "${REPO_UNLOCK_ON_EXIT:-true}" == "true" ]]; then
        _RESTIC_UNLOCK_ARMED=1
    fi
}

# Disarm automatic restic unlock on exit.
# Called right after a mutating restic command finishes so failures in later
# steps (JSON parsing, MQTT publishing, post-verify) do not run restic unlock.
# Globals:
#   _RESTIC_UNLOCK_ARMED  Set to 0 unconditionally.
# Returns:
#   0 always.
restic-fleet::lock::disarm_unlock() {
    _RESTIC_UNLOCK_ARMED=0
}

# Run a bounded "restic unlock" without aborting the caller on failure.
# Lazily parses REPO_RESTIC_CMD via _ensure_restic_command and wraps unlock with
# timeout(1) when installed (falling back to an unbounded call where timeout is
# absent). Invalid REPO_UNLOCK_TIMEOUT values warn and revert to 15 seconds.
# Skips unlock with a warning when REPO_RESTIC_CMD cannot be parsed or its
# executable is missing from PATH.
# Globals:
#   REPO_RESTIC_CMD       Read via _ensure_restic_command.
#   RESTIC_CMD            Populated if stale/empty; invoked with "unlock".
#   _RESTIC_CMD_SOURCE    May be updated by _ensure_restic_command.
#   REPO_UNLOCK_TIMEOUT   Optional timeout(1) duration (default 15).
# Side effects:
#   May remove stale lock files in the restic repository; warns to stderr on
#   skip or invalid timeout.
# Returns:
#   0 always (restic unlock failures are suppressed).
restic-fleet::lock::unlock() {
    if ! _ensure_restic_command; then
        restic-fleet::common::warn "Skipping restic unlock: REPO_RESTIC_CMD could not be parsed."
        return 0
    fi
    if ! command -v "${RESTIC_CMD[0]}" >/dev/null 2>&1; then
        restic-fleet::common::warn "Skipping restic unlock: executable not found: ${RESTIC_CMD[0]}"
        return 0
    fi

    local _timeout="${REPO_UNLOCK_TIMEOUT:-15}"
    if [[ ! "${_timeout}" =~ ^[0-9]+([.][0-9]+)?[smhd]?$ ]]; then
        restic-fleet::common::warn "Invalid REPO_UNLOCK_TIMEOUT '${_timeout}'; falling back to 15."
        _timeout="15"
    fi

    if command -v timeout >/dev/null 2>&1; then
        timeout "${_timeout}" "${RESTIC_CMD[@]}" unlock || true
    else
        "${RESTIC_CMD[@]}" unlock || true
    fi
}

# Return 0 for graceful SIGTERM stops and 1 for failures or other signals.
# An explicit signal name (from $2 or RESTIC_EXIT_SIGNAL) takes precedence over
# the numeric exit code: "TERM" returns 0, while any other non-empty signal
# (such as "INT" or "HUP") returns 1 even if $1 is 143. When no signal name is
# set, falls back to testing whether $1 is numerically equal to 143.
# Globals:
#   RESTIC_EXIT_SIGNAL  Default signal name when $2 is omitted or empty.
# Arguments:
#   $1  Optional exit code (default 0).
#   $2  Optional signal name (defaults to RESTIC_EXIT_SIGNAL).
# Returns:
#   0 for SIGTERM stop; 1 otherwise.
restic-fleet::lock::is_graceful_stop() {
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

# Run EXIT/INT/TERM/HUP cleanup once and terminate the current shell with rc.
# Designed to run from traps installed by install_exit_trap (often inside the
# subshell of run_with_lock) because it finishes with "exit ${_rc}". Protected
# by _RESTIC_EXIT_TRAP_RAN so chained traps execute cleanup only once. Before
# cleanup starts, disables errexit (set +e), clears EXIT, and catches
# INT/TERM/HUP with ":" so cleanup finishes without recursion.
#
# Cleanup sequence:
#   1. If _RESTIC_UNLOCK_ARMED=1 and _rc is non-zero, call unlock - EXCEPT on
#      exit 11 (repository lock held by another host), which logs a warning and
#      must never run "restic unlock".
#   2. If RESTIC_EXIT_CALLBACK is set, prefer a shell function via declare -F
#      before falling back to command -v, passing (_rc, _signal) when _signal
#      is non-empty or (_rc) alone otherwise. Errors are swallowed; missing
#      targets emit a warning.
#   3. If config.sh is loaded (_RESTIC_FLEET_CONFIG_LOADED), invoke
#      restic-fleet::config::cleanup_temp_files best-effort.
#   4. Release the local flock via restic-fleet::lock::release and exit _rc.
# Globals:
#   _RESTIC_EXIT_TRAP_RAN       Checked and set to 1 on first entry.
#   RESTIC_EXIT_SIGNAL          Set to the normalized signal argument.
#   _RESTIC_UNLOCK_ARMED        Gates conditional restic unlock.
#   RESTIC_EXIT_CALLBACK        Optional callback function or executable name.
#   _RESTIC_FLEET_CONFIG_LOADED Gates config::cleanup_temp_files dispatch.
# Arguments:
#   $1  Exit status (defaults to $?; non-numeric values normalize to 1).
#   $2  Optional signal name (INT, TERM, HUP, or empty).
# Side effects:
#   May run restic unlock, invoke RESTIC_EXIT_CALLBACK, delete registered temp
#   files, release RESTIC_LOCK_FD, replace shell traps, and exit the shell.
restic-fleet::lock::on_exit() {
    local _rc="${1:-$?}"
    local _signal="${2:-}"
    if [[ ! "${_rc}" =~ ^[0-9]+$ ]]; then
        _rc=1
    fi

    if [[ "${_RESTIC_EXIT_TRAP_RAN:-0}" -eq 1 ]]; then
        return 0
    fi
    _RESTIC_EXIT_TRAP_RAN=1
    RESTIC_EXIT_SIGNAL="${_signal}"

    set +e
    trap - EXIT
    trap ':' INT TERM HUP

    # Never run restic unlock on exit 11 (lock held by another host).
    if [[ "${_RESTIC_UNLOCK_ARMED:-0}" -eq 1 ]]; then
        if [[ "${_rc}" -eq 11 ]]; then
            restic-fleet::common::warn "Skipping restic unlock on exit 11 (repository lock held by another host)."
        elif [[ "${_rc}" -ne 0 ]]; then
            restic-fleet::lock::unlock
        fi
    fi

    if [[ -n "${RESTIC_EXIT_CALLBACK:-}" ]]; then
        if declare -F "${RESTIC_EXIT_CALLBACK}" >/dev/null 2>&1 ||
            command -v "${RESTIC_EXIT_CALLBACK}" >/dev/null 2>&1; then
            if [[ -n "${_signal}" ]]; then
                "${RESTIC_EXIT_CALLBACK}" "${_rc}" "${_signal}" || true
            else
                "${RESTIC_EXIT_CALLBACK}" "${_rc}" || true
            fi
        else
            restic-fleet::common::warn "RESTIC_EXIT_CALLBACK target not found: ${RESTIC_EXIT_CALLBACK}"
        fi
    fi

    if [[ -n "${_RESTIC_FLEET_CONFIG_LOADED:-}" ]]; then
        restic-fleet::config::cleanup_temp_files || true
    fi

    restic-fleet::lock::release
    exit "${_rc}"
}

# Install INT (130), TERM (143), HUP (129), and EXIT traps via on_exit.
# Resets _RESTIC_EXIT_TRAP_RAN and RESTIC_EXIT_SIGNAL so reused shells or
# subshells start clean. Sets _RESTIC_UNLOCK_ARMED=0 when --disarmed is passed
# or REPO_UNLOCK_ON_EXIT is not "true"; otherwise arms unlock immediately.
# Passing --disarmed lets callers arm unlock narrowly around mutating restic
# commands via restic-fleet::lock::arm_unlock.
# Globals:
#   REPO_UNLOCK_ON_EXIT    Checked when --disarmed is not passed.
#   _RESTIC_EXIT_TRAP_RAN  Reset to 0.
#   RESTIC_EXIT_SIGNAL     Reset to empty string.
#   _RESTIC_UNLOCK_ARMED   Set to 0 (disarmed) or 1 (armed).
# Arguments:
#   --disarmed  Install traps with automatic restic unlock initially disabled.
# Side effects:
#   Replaces INT, TERM, HUP, and EXIT traps in the current shell.
# Returns:
#   0 on success; 1 on unknown option.
restic-fleet::lock::install_exit_trap() {
    local _disarmed=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --disarmed)
                _disarmed=1
                shift
                ;;
            *)
                restic-fleet::common::err "Unknown option for restic-fleet::lock::install_exit_trap: $1"
                return 1
                ;;
        esac
    done

    _RESTIC_EXIT_TRAP_RAN=0
    RESTIC_EXIT_SIGNAL=""
    if [[ "${_disarmed}" -eq 1 || "${REPO_UNLOCK_ON_EXIT:-true}" != "true" ]]; then
        _RESTIC_UNLOCK_ARMED=0
    else
        _RESTIC_UNLOCK_ARMED=1
    fi

    trap 'restic-fleet::lock::on_exit 130 INT' INT
    trap 'restic-fleet::lock::on_exit 143 TERM' TERM
    trap 'restic-fleet::lock::on_exit 129 HUP' HUP
    trap 'restic-fleet::lock::on_exit "$?"' EXIT
}

# Save current INT/TERM/HUP traps and defer them while a child cleans up.
# Captures "trap -p" output only when _RESTIC_PARENT_SIGNALS_DEFERRED is 0 so
# repeated calls do not overwrite saved handlers with ":". Uses trap ":" rather
# than trap "" because ignoring signals with "" is inherited as SIG_IGN across
# exec, whereas ":" keeps the parent alive until cleanup completes without
# ignoring signals inside exec'd child commands.
# Globals:
#   _RESTIC_PARENT_SIGNALS_DEFERRED  Checked and set to 1.
#   _RESTIC_SAVED_TRAP_INT           Stores prior INT trap definition.
#   _RESTIC_SAVED_TRAP_TERM          Stores prior TERM trap definition.
#   _RESTIC_SAVED_TRAP_HUP           Stores prior HUP trap definition.
# Side effects:
#   Replaces INT, TERM, and HUP traps in the current shell with ":".
# Returns:
#   0 always.
restic-fleet::lock::defer_parent_signals() {
    if [[ "${_RESTIC_PARENT_SIGNALS_DEFERRED:-0}" -eq 0 ]]; then
        _RESTIC_SAVED_TRAP_INT="$(trap -p INT)"
        _RESTIC_SAVED_TRAP_TERM="$(trap -p TERM)"
        _RESTIC_SAVED_TRAP_HUP="$(trap -p HUP)"
        _RESTIC_PARENT_SIGNALS_DEFERRED=1
    fi
    trap ':' INT TERM HUP
}

# Restore INT/TERM/HUP traps saved by restic-fleet::lock::defer_parent_signals.
# No-op returning 0 when no traps are currently deferred. Re-evaluates each
# saved "trap -p" command (or runs "trap -" when the signal had no prior trap),
# then clears the saved variables and resets _RESTIC_PARENT_SIGNALS_DEFERRED.
# Globals:
#   _RESTIC_PARENT_SIGNALS_DEFERRED  Checked; reset to 0 after restoring.
#   _RESTIC_SAVED_TRAP_INT           Restored and cleared.
#   _RESTIC_SAVED_TRAP_TERM          Restored and cleared.
#   _RESTIC_SAVED_TRAP_HUP           Restored and cleared.
# Side effects:
#   Restores INT, TERM, and HUP traps in the current shell.
# Returns:
#   0 always.
restic-fleet::lock::restore_parent_signals() {
    if [[ "${_RESTIC_PARENT_SIGNALS_DEFERRED:-0}" -eq 0 ]]; then
        return 0
    fi

    if [[ -n "${_RESTIC_SAVED_TRAP_INT}" ]]; then
        eval "${_RESTIC_SAVED_TRAP_INT}"
    else
        trap - INT
    fi
    if [[ -n "${_RESTIC_SAVED_TRAP_TERM}" ]]; then
        eval "${_RESTIC_SAVED_TRAP_TERM}"
    else
        trap - TERM
    fi
    if [[ -n "${_RESTIC_SAVED_TRAP_HUP}" ]]; then
        eval "${_RESTIC_SAVED_TRAP_HUP}"
    else
        trap - HUP
    fi

    _RESTIC_SAVED_TRAP_INT=""
    _RESTIC_SAVED_TRAP_TERM=""
    _RESTIC_SAVED_TRAP_HUP=""
    _RESTIC_PARENT_SIGNALS_DEFERRED=0
}

# Run a command or function inside a locked subshell with exit cleanup.
# Defers parent INT/TERM/HUP traps and temporarily disables errexit around the
# subshell so parent trap restoration and errexit restoration always run even
# when the subshell fails. Inside the subshell, preserves the caller's errexit
# mode, installs exit traps --disarmed first (so a failed acquire never runs
# restic unlock), acquires the lock, arms unlock only if --disarmed was not
# passed and REPO_UNLOCK_ON_EXIT is "true", then invokes "$@".
#
# Because "$@" runs in a subshell, arm_unlock/disarm_unlock calls inside it
# are visible to the subshell's on_exit trap while parent shell state stays
# isolated. If acquire fails, install_exit_trap is already active, so on_exit
# still fires RESTIC_EXIT_CALLBACK (callers typically guard failure state with
# their own flag set after lock acquisition succeeds).
# Globals:
#   REPO_UNLOCK_ON_EXIT    Checked when arming unlock after acquire.
#   _RESTIC_SAVED_TRAP_*   Updated and restored via defer/restore_parent_signals.
# Arguments:
#   --disarmed          Start subshell with restic unlock disarmed until the
#                       body calls arm_unlock.
#   <cmd|fn> [args...]  Command or shell function executed locked.
# Returns:
#   1 on unknown option or missing command.
#   * Exact exit status of the locked subshell (acquire or "$@").
restic-fleet::lock::run_with_lock() {
    local _disarmed=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --disarmed)
                _disarmed=1
                shift
                ;;
            -*)
                restic-fleet::common::err "Unknown option for restic-fleet::lock::run_with_lock: $1"
                return 1
                ;;
            *)
                break
                ;;
        esac
    done

    if [[ $# -eq 0 ]]; then
        restic-fleet::common::err "restic-fleet::lock::run_with_lock requires a function or command."
        return 1
    fi

    local _had_errexit=0
    case "$-" in
        *e*) _had_errexit=1 ;;
    esac

    restic-fleet::lock::defer_parent_signals
    local _rc=0
    set +e
    (
        if [[ "${_had_errexit}" -eq 1 ]]; then
            set -e
        fi
        restic-fleet::lock::install_exit_trap --disarmed
        restic-fleet::lock::acquire || exit "$?"
        if [[ "${_disarmed}" -eq 0 && "${REPO_UNLOCK_ON_EXIT:-true}" == "true" ]]; then
            restic-fleet::lock::arm_unlock
        fi
        "$@"
    )
    _rc=$?
    restic-fleet::lock::restore_parent_signals
    if [[ "${_had_errexit}" -eq 1 ]]; then
        set -e
    fi
    return "${_rc}"
}
