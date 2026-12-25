# shellcheck shell=bash
# Summary: Custom pre-flight and post-verify shell commands
#
# Opt-in custom pre-lock and post-run shell hooks for restic-fleet.
#
# Role:
#   Owns strictly generic user-supplied shell commands: REPO_PREFLIGHT_CMD
#   (registered on gate::custom) and REPO_POST_VERIFY_CMD (registered on
#   phase::verify). NetworkManager nm-online lives in nm-online.sh and MQTT
#   pre-flight checks live in mqtt.sh.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_HOOKS_LOADED and self-sources bin/restic-fleet when core
#   helpers are not already loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   REPO_PREFLIGHT_CMD    Shell command run via "bash -c" on gate::custom.
#   REPO_POST_VERIFY_CMD  Shell command run via "bash -c" on phase::verify.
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

REPO_PREFLIGHT_CMD="${REPO_PREFLIGHT_CMD:-}"
REPO_POST_VERIFY_CMD="${REPO_POST_VERIFY_CMD:-}"

# Print concise configuration help for the hooks extension.
restic-fleet::hooks::help() {
    cat <<'EOF'
Extension: hooks
  Opt-in custom shell commands executed via "bash -c" in a secret-scoped
  subshell (MQTT_PASSWORD and RESTIC_FROM_* are unset).

Hooks:
  gate::custom, phase::verify

Requirements:
  bash

Variables (.env.restic.<env>):
  REPO_PREFLIGHT_CMD    Command run before locking; non-zero aborts [default: empty]
  REPO_POST_VERIFY_CMD  Command run after backup, copy, or prune [default: empty]

Example:
  REPO_PREFLIGHT_CMD="mountpoint -q /mnt/backup"
  REPO_POST_VERIFY_CMD="rclone hashsum sha256 remote:restic/data >/dev/null"

See docs/configuration.md for full details.
EOF
}

# Read-only doctor inspector for a single env file (never sources or executes it).
# Arguments:
#   $1  Path to an .env.* config file to inspect.
# Returns:
#   0 always (reports which custom hook commands are set without printing them).
restic-fleet::hooks::inspect() {
    local _file="${1:-}"
    [[ -n "${_file}" && -r "${_file}" ]] || return 0

    local _has_pre=0 _has_post=0 _line="" _key="" _val=""
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _line="${_line%$'\r'}"
        _line="$(restic-fleet::common::trim-ws "${_line}")"
        case "${_line}" in
            "" | "#"*) continue ;;
            export[[:space:]]*) _line="$(restic-fleet::common::trim-ws "${_line#export}")" ;;
        esac
        case "${_line}" in
            REPO_PREFLIGHT_CMD=* | REPO_POST_VERIFY_CMD=*) ;;
            *) continue ;;
        esac
        _key="${_line%%=*}"
        _val="$(restic-fleet::common::trim-ws "${_line#*=}")"
        if [[ "${_val}" == \"*\" && "${#_val}" -ge 2 ]]; then
            _val="${_val:1:${#_val}-2}"
        elif [[ "${_val}" == \'*\' && "${#_val}" -ge 2 ]]; then
            _val="${_val:1:${#_val}-2}"
        fi
        case "${_key}" in
            REPO_PREFLIGHT_CMD) [[ -n "${_val}" ]] && _has_pre=1 || _has_pre=0 ;;
            REPO_POST_VERIFY_CMD) [[ -n "${_val}" ]] && _has_post=1 || _has_post=0 ;;
        esac
    done <"${_file}"

    if [[ "${_has_pre}" -eq 1 || "${_has_post}" -eq 1 ]]; then
        local _pre_lbl="unset" _post_lbl="unset"
        [[ "${_has_pre}" -eq 1 ]] && _pre_lbl="set"
        [[ "${_has_post}" -eq 1 ]] && _post_lbl="set"
        printf 'OK: hooks: %s (preflight_cmd %s, post_verify_cmd %s)\n' \
            "${_file##*/}" "${_pre_lbl}" "${_post_lbl}"
    fi
}

# Execute a shell command string via "${BASH:-bash} -c" in a secret-scoped subshell.
# Unsets MQTT_PASSWORD and source-repository RESTIC_FROM_* credentials before
# spawning the child shell while keeping target RESTIC_* variables exported.
_hooks::exec_scoped_cmd() {
    local cmd="$1"
    restic-fleet::common::run-with-scrubbed-env "${BASH:-bash}" -c "${cmd}"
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

# Run the opt-in custom pre-flight shell command on gate::custom.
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
        restic-fleet::common::log-verbose --scope "gate::custom" "hooks: running pre-flight command..."
        _hooks::run_shell_cmd "Pre-flight command" "${REPO_PREFLIGHT_CMD:-}" || return $?
        restic-fleet::common::log-verbose --scope "gate::custom" "hooks: exit 0 ($((SECONDS - _t0))s)"
    fi
    return 0
}

# Run the opt-in post-upload verification command on phase::verify.
# Returns:
#   0 when empty or the command succeeds.
#   1 on unexpected argument.
#   * Exact exit code of the command on failure.
_hooks::post_verify() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for _hooks::post_verify: ${1:-}"
        return 1
    fi
    if [[ -n "${REPO_POST_VERIFY_CMD:-}" ]]; then
        local _t0="${SECONDS}"
        restic-fleet::common::log-verbose --scope "phase::verify" "hooks: running post-verify command..."
        _hooks::run_shell_cmd "Post-upload verification command" "${REPO_POST_VERIFY_CMD:-}" || return $?
        restic-fleet::common::log-verbose --scope "phase::verify" "hooks: post-verify exit 0 ($((SECONDS - _t0))s)"
    fi
    return 0
}

restic-fleet::hook::register gate::custom _hooks::preflight_cmd
restic-fleet::hook::register phase::verify _hooks::post_verify
