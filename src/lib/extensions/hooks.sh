# shellcheck shell=bash
#
# Opt-in pre-flight gates and post-upload verification hooks for restic-fleet.
#
# Role:
#   Runs NetworkManager connectivity checks (nm-online), retained MQTT topic
#   gates (mosquitto_sub + shell check command), and user-supplied pre-flight /
#   post-verify shell commands. Every gate is disabled by default and activates
#   solely through configuration.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_HOOKS_LOADED and self-sources bin/restic-fleet when core
#   helpers are not already loaded. Lazy-sources mqtt.sh when preflight_mqtt
#   runs so REPO_MQTT_ENV_FILE loading, flag resolution, and credential
#   isolation stay consolidated in mqtt.sh.
#
# Globals initialized (preserving caller-set values when already defined):
#   REPO_PREFLIGHT_NM_ONLINE       Enable nm-online gate (default "false").
#   REPO_PREFLIGHT_NM_ONLINE_ARGS  Whitespace-delimited args for nm-online (default "-q").
#   REPO_PREFLIGHT_MQTT            Enable MQTT pre-flight gate (default "false").
#   MQTT_PREFLIGHT_TOPIC           Retained MQTT topic subscribed by the gate.
#   MQTT_PREFLIGHT_CMD             Shell command run via "bash -c" on stdin payload.
#   MQTT_PREFLIGHT_TIMEOUT         mosquitto_sub -W timeout seconds (default 5).
#   REPO_PREFLIGHT_CMD             Shell command run via "bash -c" pre-flight.
#   REPO_POST_VERIFY_CMD           Shell command run via "bash -c" post-upload.
#
# Compatibility:
#   Avoids local -n namerefs (Bash 4.0-4.2) and guards empty array expansions
#   with ${arr[@]+"${arr[@]}"} for set -u safety on Bash < 4.4.

if [[ -n "${_RESTIC_FLEET_HOOKS_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_HOOKS_LOADED=1

if [[ "${BASH_SOURCE[0]}" == */* ]]; then
    _RESTIC_FLEET_HOOKS_DIR="${BASH_SOURCE[0]%/*}"
else
    _RESTIC_FLEET_HOOKS_DIR="."
fi

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    _rf_hooks_bin="${RESTIC_FLEET_BIN:-}"
    if [[ -z "${_rf_hooks_bin}" || ! -f "${_rf_hooks_bin}" ]]; then
        if [[ -f "${_RESTIC_FLEET_HOOKS_DIR}/../../bin/restic-fleet" ]]; then
            _rf_hooks_bin="${_RESTIC_FLEET_HOOKS_DIR}/../../bin/restic-fleet"
        elif [[ -f "${_RESTIC_FLEET_HOOKS_DIR}/../../../bin/restic-fleet" ]]; then
            _rf_hooks_bin="${_RESTIC_FLEET_HOOKS_DIR}/../../../bin/restic-fleet"
        else
            printf 'ERROR: Unable to locate restic-fleet core binary for hooks extension.\n' >&2
            unset _rf_hooks_bin
            return 1
        fi
    fi
    # shellcheck source=/dev/null
    source "${_rf_hooks_bin}" || {
        unset _rf_hooks_bin
        return 1
    }
    unset _rf_hooks_bin
fi

REPO_PREFLIGHT_NM_ONLINE="${REPO_PREFLIGHT_NM_ONLINE:-false}"
REPO_PREFLIGHT_NM_ONLINE_ARGS="${REPO_PREFLIGHT_NM_ONLINE_ARGS--q}"
REPO_PREFLIGHT_MQTT="${REPO_PREFLIGHT_MQTT:-false}"
MQTT_PREFLIGHT_TOPIC="${MQTT_PREFLIGHT_TOPIC:-}"
MQTT_PREFLIGHT_CMD="${MQTT_PREFLIGHT_CMD:-}"
MQTT_PREFLIGHT_TIMEOUT="${MQTT_PREFLIGHT_TIMEOUT:-5}"
REPO_PREFLIGHT_CMD="${REPO_PREFLIGHT_CMD:-}"
REPO_POST_VERIFY_CMD="${REPO_POST_VERIFY_CMD:-}"

# Execute a shell command string via "${BASH:-bash} -c" in a secret-scoped subshell.
# Unsets MQTT_PASSWORD and source-repository RESTIC_FROM_* credentials before
# spawning the child shell, while keeping target RESTIC_* variables exported for
# repository/mount checks and post-upload verification. Uses "${BASH:-bash}" so
# macOS Homebrew Bash 4.1+ re-exec and minimal-PATH environments resolve the active
# Bash interpreter. Child shells do NOT inherit restic-fleet shell functions or
# unexported .conf.backup.* variables.
_hooks::exec_scoped_cmd() {
    local cmd="$1"
    restic-fleet::common::run_with_scrubbed_env "${BASH:-bash}" -c "${cmd}"
}

# Run the opt-in NetworkManager nm-online pre-flight check.
# No-op returning 0 unless REPO_PREFLIGHT_NM_ONLINE is "true". Splits
# REPO_PREFLIGHT_NM_ONLINE_ARGS into a local array via read -r -d '' -a (no
# eval or globbing) and guards empty expansions for Bash < 4.4 set -u safety.
# Globals:
#   REPO_PREFLIGHT_NM_ONLINE       Must equal "true" to run the check.
#   REPO_PREFLIGHT_NM_ONLINE_ARGS  Optional whitespace-delimited flags.
# Returns:
#   0 when disabled or nm-online succeeds.
#   1 if nm-online is missing from PATH.
#   * Exact exit code from nm-online on failure.
_hooks::preflight_nm_online() {
    if [[ "${REPO_PREFLIGHT_NM_ONLINE:-false}" != "true" ]]; then
        return 0
    fi

    if ! command -v nm-online >/dev/null 2>&1; then
        restic-fleet::common::err "Pre-flight nm-online check enabled, but nm-online executable was not found in PATH."
        return 1
    fi

    local -a _nm_args=()
    if [[ -z "${REPO_PREFLIGHT_NM_ONLINE_ARGS+x}" ]]; then
        _nm_args=(-q)
    elif [[ -n "${REPO_PREFLIGHT_NM_ONLINE_ARGS}" ]]; then
        local IFS=$' \t\n'
        read -r -d '' -a _nm_args <<<"${REPO_PREFLIGHT_NM_ONLINE_ARGS}" || true
    fi

    local _nm_args_desc=""
    if [[ "${#_nm_args[@]}" -gt 0 ]]; then
        _nm_args_desc=" ${_nm_args[*]}"
    fi

    local _rc=0
    local _t0="${SECONDS}"
    restic-fleet::common::log_verbose --scope hooks "Checking network connectivity (nm-online${_nm_args_desc})..."
    nm-online ${_nm_args[@]+"${_nm_args[@]}"} >&2 || _rc=$?
    if [[ "${_rc}" -ne 0 ]]; then
        restic-fleet::common::err "Pre-flight nm-online check failed (exit ${_rc})."
        return "${_rc}"
    fi
    restic-fleet::common::log_verbose --scope hooks "nm-online ok ($((SECONDS - _t0))s)"
}

# Run the opt-in retained MQTT topic pre-flight gate via a shell check command.
# Activates solely when REPO_PREFLIGHT_MQTT=true (requires both
# MQTT_PREFLIGHT_TOPIC and MQTT_PREFLIGHT_CMD, failing closed and naming any
# missing variable). Setting topic, command, or timeout alone never gates.
# Lazy-sources mqtt.sh if not already loaded, then calls mqtt::resolve_args so
# REPO_MQTT_ENV_FILE is sourced once (even when REPO_MQTT_ENABLED=false) before
# inspecting topic, command, and timeout, and structured MQTT_* connection flags
# populate MQTT_ARGS (without -P; MQTT_PASSWORD passes through a temporary 0600
# XDG_CONFIG_HOME file via mqtt::run_client). Subscribes with
# mosquitto_sub -N -t <topic> -C 1 -W <timeout> (-N omits the trailing newline,
# -C 1 exits after one message, -W bounds wait time), rejects empty payloads,
# and feeds the free-form payload on stdin to MQTT_PREFLIGHT_CMD inside a
# secret-scoped "${BASH:-bash} -c" subshell with stdout discarded.
# Globals:
#   REPO_PREFLIGHT_MQTT            Enable flag (default "false").
#   REPO_MQTT_ENV_FILE, MQTT_*     Read by mqtt::resolve_args and mqtt::run_client.
#   MQTT_PREFLIGHT_TOPIC           MQTT topic to subscribe to.
#   MQTT_PREFLIGHT_CMD             Shell command run on the payload via stdin.
#   MQTT_PREFLIGHT_TIMEOUT         Positive integer seconds (default 5).
#   MQTT_ARGS                      Updated by mqtt::resolve_args.
#   MQTT_STDOUT                    Populated and cleared by mqtt::run_client.
# Returns:
#   0 when disabled or MQTT_PREFLIGHT_CMD exits 0.
#   1 on REPO_MQTT_ENV_FILE load failure, CR/LF in MQTT_PASSWORD, missing
#     topic/command (when enabled), invalid timeout, missing mosquitto_sub,
#     or empty MQTT payload.
#   * Exact exit code from mosquitto_sub or MQTT_PREFLIGHT_CMD on failure.
_hooks::preflight_mqtt() {
    if [[ "${REPO_PREFLIGHT_MQTT:-false}" != "true" ]]; then
        return 0
    fi

    if [[ -z "${_RESTIC_FLEET_MQTT_LOADED:-}" ]]; then
        if [[ ! -f "${_RESTIC_FLEET_HOOKS_DIR}/mqtt.sh" ]]; then
            restic-fleet::common::err \
                "Extension 'mqtt' is not installed (expected ${_RESTIC_FLEET_HOOKS_DIR}/mqtt.sh)."
            return 1
        fi
        # shellcheck source=src/lib/extensions/mqtt.sh
        source "${_RESTIC_FLEET_HOOKS_DIR}/mqtt.sh" || return $?
    fi

    restic-fleet::mqtt::resolve_args || return 1

    local _t0="${SECONDS}"
    restic-fleet::common::log_verbose --scope hooks "Checking MQTT pre-flight topic..."
    local _topic="${MQTT_PREFLIGHT_TOPIC:-}"
    local _check_cmd="${MQTT_PREFLIGHT_CMD:-}"

    if [[ -z "${_topic}" && -z "${_check_cmd}" ]]; then
        restic-fleet::common::err \
            "REPO_PREFLIGHT_MQTT=true requires MQTT_PREFLIGHT_TOPIC and MQTT_PREFLIGHT_CMD."
        return 1
    fi
    if [[ -z "${_topic}" ]]; then
        restic-fleet::common::err "REPO_PREFLIGHT_MQTT=true requires MQTT_PREFLIGHT_TOPIC."
        return 1
    fi
    if [[ -z "${_check_cmd}" ]]; then
        restic-fleet::common::err "REPO_PREFLIGHT_MQTT=true requires MQTT_PREFLIGHT_CMD."
        return 1
    fi

    local _timeout="${MQTT_PREFLIGHT_TIMEOUT:-5}"
    if [[ ! "${_timeout}" =~ ^[0-9]+$ ]]; then
        restic-fleet::common::err "MQTT_PREFLIGHT_TIMEOUT must be a positive integer: ${_timeout}"
        return 1
    fi
    _timeout=$((10#${_timeout}))
    if ((_timeout <= 0)); then
        restic-fleet::common::err "MQTT_PREFLIGHT_TIMEOUT must be a positive integer: ${_timeout}"
        return 1
    fi

    if ! command -v mosquitto_sub >/dev/null 2>&1; then
        restic-fleet::common::err "Pre-flight MQTT check requires mosquitto_sub, but it was not found in PATH."
        return 1
    fi

    local _sub_rc=0
    restic-fleet::mqtt::run_client --capture-stdout mosquitto_sub \
        ${MQTT_ARGS[@]+"${MQTT_ARGS[@]}"} \
        -N -t "${_topic}" -C 1 -W "${_timeout}" || _sub_rc=$?
    local _payload="${MQTT_STDOUT}"
    MQTT_STDOUT=""
    if [[ "${_sub_rc}" -ne 0 ]]; then
        restic-fleet::common::err "Pre-flight MQTT subscribe failed for topic '${_topic}' (exit ${_sub_rc})."
        return "${_sub_rc}"
    fi
    if [[ -z "${_payload}" ]]; then
        restic-fleet::common::err "Pre-flight MQTT subscribe returned empty payload for topic '${_topic}'."
        return 1
    fi

    local _cmd_rc=0
    _hooks::exec_scoped_cmd "${_check_cmd}" >/dev/null <<<"${_payload}" || _cmd_rc=$?
    if [[ "${_cmd_rc}" -ne 0 ]]; then
        restic-fleet::common::err "Pre-flight MQTT check failed for topic '${_topic}' (exit ${_cmd_rc})."
        return "${_cmd_rc}"
    fi
    restic-fleet::common::log_verbose --scope hooks "MQTT pre-flight ok ($((SECONDS - _t0))s)"
}

# Run an optional shell command via "${BASH:-bash} -c" in a secret-scoped subshell.
_hooks::run_shell_cmd() {
    local label="$1"
    local cmd="${2:-}"
    local exit_code=0

    if [[ -z "${cmd}" ]]; then
        return 0
    fi

    _hooks::exec_scoped_cmd "${cmd}" || exit_code=$?
    if [[ "${exit_code}" -ne 0 ]]; then
        restic-fleet::common::err "${label} failed (exit ${exit_code})."
        return "${exit_code}"
    fi
}

# Run the opt-in custom pre-flight shell command via "bash -c".
# Takes no arguments; reads REPO_PREFLIGHT_CMD. No-op returning 0 when the
# command is empty. Executes in a child bash -c shell, so it sees exported env
# vars only (no restic-fleet shell functions or unexported .conf.backup.*
# variables).
# Globals:
#   REPO_PREFLIGHT_CMD  Shell command string executed via bash -c.
# Returns:
#   0 when empty or the command succeeds.
#   1 on unexpected argument.
#   * Exact exit code of the command on failure.
_hooks::preflight_cmd() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for _hooks::preflight_cmd: ${1:-}"
        return 1
    fi
    if [[ -n "${REPO_PREFLIGHT_CMD:-}" ]]; then
        local _t0="${SECONDS}"
        restic-fleet::common::log_verbose --scope hooks "Running custom pre-flight command..."
        _hooks::run_shell_cmd "Pre-flight command" "${REPO_PREFLIGHT_CMD:-}" || return $?
        restic-fleet::common::log_verbose --scope hooks "custom pre-flight command ok ($((SECONDS - _t0))s)"
        return 0
    fi
    _hooks::run_shell_cmd "Pre-flight command" "${REPO_PREFLIGHT_CMD:-}"
}

# Run all configured pre-flight gates in order, short-circuiting on failure.
# Order: preflight_nm_online, then preflight_mqtt, then preflight_cmd.
# Returns:
#   0 if all enabled gates pass (or none are enabled).
#   * Exit code of the first gate that fails.
restic-fleet::hooks::run_preflight() {
    _hooks::preflight_nm_online || return $?
    _hooks::preflight_mqtt || return $?
    _hooks::preflight_cmd || return $?
}

# Run the opt-in post-upload verification command via "bash -c".
# Takes no arguments; reads REPO_POST_VERIFY_CMD. No-op returning 0 when the
# command is empty. Executes in a child bash -c shell, so it sees exported env
# vars only (no restic-fleet shell functions or unexported .conf.backup.*
# variables).
# Globals:
#   REPO_POST_VERIFY_CMD  Shell command string executed via bash -c.
# Returns:
#   0 when empty or the command succeeds.
#   1 on unexpected argument.
#   * Exact exit code of the command on failure.
restic-fleet::hooks::run_post_verify() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::hooks::run_post_verify: ${1:-}"
        return 1
    fi
    if [[ -n "${REPO_POST_VERIFY_CMD:-}" ]]; then
        local _t0="${SECONDS}"
        restic-fleet::common::log_verbose --scope hooks "Running post-upload verification command..."
        _hooks::run_shell_cmd "Post-upload verification command" "${REPO_POST_VERIFY_CMD:-}" || return $?
        restic-fleet::common::log_verbose --scope hooks "post-upload verification command ok ($((SECONDS - _t0))s)"
        return 0
    fi
    _hooks::run_shell_cmd "Post-upload verification command" "${REPO_POST_VERIFY_CMD:-}"
}
