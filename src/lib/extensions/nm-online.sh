# shellcheck shell=bash
# Summary: NetworkManager host-readiness gate
#
# Opt-in NetworkManager nm-online host-readiness gate for restic-fleet.
#
# Role:
#   Registers a phase::prereq tool check and a gate::host pre-lock gate so
#   offline hosts abort quickly before waiting on remote services such as MQTT.
#   Disabled by default (REPO_PREFLIGHT_NM_ONLINE="false").
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_NM_ONLINE_LOADED and self-sources bin/restic-fleet when core
#   helpers are not already loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   REPO_PREFLIGHT_NM_ONLINE       Enable nm-online gate (default "false").
#   REPO_PREFLIGHT_NM_ONLINE_ARGS  Whitespace-delimited args for nm-online (default "-q").
#
# Compatibility:
#   Avoids local -n namerefs (Bash 4.0-4.2) and guards empty array expansions
#   with ${arr[@]+"${arr[@]}"} for set -u safety on Bash < 4.4.

if [[ -n "${_RESTIC_FLEET_NM_ONLINE_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_NM_ONLINE_LOADED=1

if [[ "${BASH_SOURCE[0]}" == */* ]]; then
    _RESTIC_FLEET_NM_ONLINE_DIR="${BASH_SOURCE[0]%/*}"
else
    _RESTIC_FLEET_NM_ONLINE_DIR="."
fi

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    _rf_nm_bin="${RESTIC_FLEET_BIN:-}"
    if [[ -z "${_rf_nm_bin}" || ! -f "${_rf_nm_bin}" ]]; then
        if [[ -f "${_RESTIC_FLEET_NM_ONLINE_DIR}/../../bin/restic-fleet" ]]; then
            _rf_nm_bin="${_RESTIC_FLEET_NM_ONLINE_DIR}/../../bin/restic-fleet"
        elif [[ -f "${_RESTIC_FLEET_NM_ONLINE_DIR}/../../../bin/restic-fleet" ]]; then
            _rf_nm_bin="${_RESTIC_FLEET_NM_ONLINE_DIR}/../../../bin/restic-fleet"
        else
            printf 'ERROR: Unable to locate restic-fleet core binary for nm-online extension.\n' >&2
            unset _rf_nm_bin
            return 1
        fi
    fi
    # shellcheck source=/dev/null
    source "${_rf_nm_bin}" || {
        unset _rf_nm_bin
        return 1
    }
    unset _rf_nm_bin
fi

REPO_PREFLIGHT_NM_ONLINE="${REPO_PREFLIGHT_NM_ONLINE:-false}"
REPO_PREFLIGHT_NM_ONLINE_ARGS="${REPO_PREFLIGHT_NM_ONLINE_ARGS--q}"

# Print concise configuration help for the nm-online extension.
restic-fleet::nm-online::help() {
    cat <<'EOF'
Extension: nm-online
  Opt-in NetworkManager host-readiness gate run before locking.

Hooks:
  phase::prereq, gate::host

Requirements:
  nm-online

Variables (.env.restic.<env>):
  REPO_PREFLIGHT_NM_ONLINE       Enable gate ("true" or "false") [default: "false"]
  REPO_PREFLIGHT_NM_ONLINE_ARGS  Args passed to nm-online [default: "-q"; "" omits -q]

Example:
  REPO_PREFLIGHT_NM_ONLINE="true"
  REPO_PREFLIGHT_NM_ONLINE_ARGS="-q -t 15"

See docs/configuration.md for full details.
EOF
}

# Read-only doctor inspector for a single env file (never sources or executes it).
# Arguments:
#   $1  Path to an .env.* config file to inspect.
# Returns:
#   0 when disabled or enabled with nm-online available; 1 when enabled and missing.
restic-fleet::nm-online::inspect() {
    local _file="${1:-}"
    [[ -n "${_file}" && -r "${_file}" ]] || return 0

    local _enabled=0 _line="" _key="" _val=""
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _line="${_line%$'\r'}"
        _line="$(restic-fleet::common::trim-ws "${_line}")"
        case "${_line}" in
            "" | "#"*) continue ;;
            export[[:space:]]*) _line="$(restic-fleet::common::trim-ws "${_line#export}")" ;;
        esac
        case "${_line}" in
            REPO_PREFLIGHT_NM_ONLINE=*) ;;
            *) continue ;;
        esac
        _key="${_line%%=*}"
        _val="$(restic-fleet::common::trim-ws "${_line#*=}")"
        _val="${_val%%[[:space:]]#*}"
        _val="$(restic-fleet::common::trim-ws "${_val}")"
        if [[ "${_val}" == \"*\" && "${#_val}" -ge 2 ]]; then
            _val="${_val:1:${#_val}-2}"
        elif [[ "${_val}" == \'*\' && "${#_val}" -ge 2 ]]; then
            _val="${_val:1:${#_val}-2}"
        fi
        if [[ "${_key}" == "REPO_PREFLIGHT_NM_ONLINE" ]]; then
            if [[ "${_val}" == "true" ]]; then
                _enabled=1
            else
                _enabled=0
            fi
        fi
    done <"${_file}"

    if [[ "${_enabled}" -ne 1 ]]; then
        return 0
    fi
    if ! command -v nm-online >/dev/null 2>&1; then
        restic-fleet::common::err "Pre-flight nm-online check enabled, but nm-online executable was not found in PATH."
        return 1
    fi
    printf 'OK: nm-online: %s (enabled)\n' "${_file##*/}"
}

# Verify nm-online is available in PATH when REPO_PREFLIGHT_NM_ONLINE=true.
_nm_online::prereq() {
    if [[ "${REPO_PREFLIGHT_NM_ONLINE:-false}" != "true" ]]; then
        return 0
    fi
    if ! command -v nm-online >/dev/null 2>&1; then
        restic-fleet::common::err "Pre-flight nm-online check enabled, but nm-online executable was not found in PATH."
        return 1
    fi
    restic-fleet::common::log-verbose --scope "phase::prereq" "nm-online: ok (nm-online)"
}

# Run the opt-in NetworkManager nm-online host-readiness gate.
_nm_online::run() {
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
        _nm_args_desc=" (${_nm_args[*]})"
    fi

    local _rc=0
    local _t0="${SECONDS}"
    restic-fleet::common::log-verbose --scope "gate::host" "nm-online: checking${_nm_args_desc}..."
    nm-online ${_nm_args[@]+"${_nm_args[@]}"} >&2 || _rc=$?
    if [[ "${_rc}" -ne 0 ]]; then
        restic-fleet::common::err "Pre-flight nm-online check failed (exit ${_rc})."
        return "${_rc}"
    fi
    restic-fleet::common::log-verbose --scope "gate::host" "nm-online: online ($((SECONDS - _t0))s)"
}

restic-fleet::hook::register phase::prereq _nm_online::prereq
restic-fleet::hook::register gate::host _nm_online::run
