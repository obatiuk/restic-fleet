# shellcheck shell=bash
# Summary: Desktop, Synology DSM, and custom command alerts
#
# Opt-in multi-backend notification dispatcher for restic-fleet.
#
# Role:
#   Dispatches info, warn, and err alerts across notify-send, Synology DSM
#   (synologset1 + synonotify), and custom command (exec) backends via the
#   on::alert hook. MQTT alerts are owned directly by mqtt.sh on on::alert, so
#   "mqtt" in REPO_NOTIFY_BACKENDS is ignored silently here. Every backend is
#   opt-in (REPO_NOTIFY_BACKENDS defaults to "none") and fault-isolated.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_NOTIFY_LOADED so repeated sourcing is a no-op. Resolves its
#   canonical directory into _RESTIC_FLEET_NOTIFY_DIR (cd -P / pwd -P) so
#   bin/restic-fleet loads reliably regardless of caller cwd or symlinks.
#
# Globals initialized (preserving caller-set values when already defined):
#   REPO_NOTIFY_BACKENDS      Whitespace-delimited backend list (default "none").
#   REPO_NOTIFY_SEND_APP      App name passed to notify-send -a ("restic backup").
#   REPO_NOTIFY_SEND_ID       Numeric replacement ID tracked across notify-send
#                             calls in the same shell.
#   REPO_NOTIFY_CMD           Whitespace-delimited command prefix for exec backend.
#   _RESTIC_FLEET_NOTIFY_DIR  Canonical directory containing notify.sh.
#
# Compatibility:
#   Encodes JSON exclusively with jq (never string interpolation), avoids
#   local -n namerefs (Bash 4.0-4.2), and guards empty array expansions with
#   ${arr[@]+"${arr[@]}"} for set -u safety on Bash < 4.4.

if [[ -n "${_RESTIC_FLEET_NOTIFY_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_NOTIFY_LOADED=1

_RESTIC_FLEET_NOTIFY_DIR="$(
    _d="${BASH_SOURCE[0]%/*}"
    [[ "${_d}" == "${BASH_SOURCE[0]}" ]] && _d=.
    cd -P "${_d:-/}" && pwd -P
)"
if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    _rf_notify_bin="${RESTIC_FLEET_BIN:-}"
    if [[ -z "${_rf_notify_bin}" || ! -f "${_rf_notify_bin}" ]]; then
        if [[ -f "${_RESTIC_FLEET_NOTIFY_DIR}/../../bin/restic-fleet" ]]; then
            _rf_notify_bin="${_RESTIC_FLEET_NOTIFY_DIR}/../../bin/restic-fleet"
        elif [[ -f "${_RESTIC_FLEET_NOTIFY_DIR}/../../../bin/restic-fleet" ]]; then
            _rf_notify_bin="${_RESTIC_FLEET_NOTIFY_DIR}/../../../bin/restic-fleet"
        else
            printf 'ERROR: Unable to locate restic-fleet core binary for notify extension.\n' >&2
            unset _rf_notify_bin
            return 1
        fi
    fi
    # shellcheck source=/dev/null
    source "${_rf_notify_bin}" || {
        unset _rf_notify_bin
        return 1
    }
    unset _rf_notify_bin
fi

REPO_NOTIFY_BACKENDS="${REPO_NOTIFY_BACKENDS:-none}"
REPO_NOTIFY_SEND_APP="${REPO_NOTIFY_SEND_APP:-restic backup}"
REPO_NOTIFY_SEND_ID="${REPO_NOTIFY_SEND_ID:-}"
REPO_NOTIFY_CMD="${REPO_NOTIFY_CMD:-}"

# Print concise configuration help for the notify extension.
restic-fleet::notify::help() {
    cat <<'EOF'
Extension: notify
  Opt-in alert dispatcher for desktop, Synology DSM, and custom commands.
  MQTT alerts are handled by the mqtt extension; "mqtt" is ignored here.

Hooks:
  on::alert

Requirements:
  notify-send (desktop), synologset1/synonotify (synology), or custom command (exec)

Variables (.env.restic.<env>):
  REPO_NOTIFY_BACKENDS  Backends: none, notify-send, synology, exec [default: "none"]
  REPO_NOTIFY_SEND_APP  App name passed to notify-send -a [default: "restic backup"]
  REPO_NOTIFY_SEND_ID   Numeric replacement ID for notify-send [default: empty]
  REPO_NOTIFY_CMD       Whitespace-delimited command prefix for exec [default: empty]

Example:
  REPO_NOTIFY_BACKENDS="notify-send"
  REPO_NOTIFY_SEND_APP="restic-fleet"

See docs/configuration.md for full details.
EOF
}

# Read-only doctor inspector for a single env file (never sources or executes it).
# Arguments:
#   $1  Path to an .env.* config file to inspect.
# Returns:
#   0 always (reports configured non-MQTT backends).
restic-fleet::notify::inspect() {
    local _file="${1:-}"
    [[ -n "${_file}" && -r "${_file}" ]] || return 0

    local _backends="" _line="" _val=""
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _line="${_line%$'\r'}"
        _line="$(restic-fleet::common::trim_ws "${_line}")"
        case "${_line}" in
            "" | "#"*) continue ;;
            export[[:space:]]*) _line="$(restic-fleet::common::trim_ws "${_line#export}")" ;;
        esac
        case "${_line}" in
            REPO_NOTIFY_BACKENDS=*) ;;
            *) continue ;;
        esac
        _val="$(restic-fleet::common::trim_ws "${_line#*=}")"
        _val="${_val%%[[:space:]]#*}"
        _val="$(restic-fleet::common::trim_ws "${_val}")"
        if [[ "${_val}" == \"*\" && "${#_val}" -ge 2 ]]; then
            _val="${_val:1:${#_val}-2}"
        elif [[ "${_val}" == \'*\' && "${#_val}" -ge 2 ]]; then
            _val="${_val:1:${#_val}-2}"
        fi
        _backends="${_val}"
    done <"${_file}"

    if [[ -n "${_backends}" && "${_backends}" != "none" ]]; then
        local -a _tokens=()
        local _nb="" _effective=""
        local IFS=$' \t\n'
        read -r -d '' -a _tokens <<<"${_backends}" || true
        for _nb in ${_tokens[@]+"${_tokens[@]}"}; do
            if [[ "${_nb}" != "none" && "${_nb}" != "mqtt" ]]; then
                _effective="${_effective:+${_effective} }${_nb}"
            fi
        done
        if [[ -n "${_effective}" ]]; then
            printf 'OK: notify: %s (backends=%s)\n' "${_file##*/}" "${_effective}"
        fi
    fi
}

# Dispatch a notification across REPO_NOTIFY_BACKENDS with per-backend isolation.
# Validates that at least severity and title are supplied (message defaults to
# "") and that severity is strictly "info", "warn", or "err". Iterates through
# REPO_NOTIFY_BACKENDS in order, swallowing individual backend failures
# ("|| true") so a warning or missing executable in one backend never prevents
# remaining backends from running or aborts the caller. Empty entries and
# "none" are ignored silently; unknown backend names emit a warning and
# continue.
#
# Runs backend helpers in the current shell (no subshell) so _notify::desktop can
# update REPO_NOTIFY_SEND_ID across repeated calls. MQTT alerts are handled
# independently by mqtt.sh on the on::alert hook.
# Globals:
#   REPO_NOTIFY_BACKENDS     Whitespace-delimited backends (default "none").
#   REPO_NOTIFY_SEND_APP, REPO_NOTIFY_SEND_ID
#                            Used by notify-send; REPO_NOTIFY_SEND_ID may be updated.
#   REPO_NOTIFY_CMD          Used by exec.
# Arguments:
#   $1  Severity: "info", "warn", or "err".
#   $2  Notification title.
#   $3  Optional notification message (defaults to "").
# Side effects:
#   Sends notifications via enabled backends; logs warnings to stderr on
#   invalid arguments, unknown backends, missing binaries, or backend failures.
# Returns:
#   1 if fewer than 2 arguments are provided or severity is unrecognized.
#   0 otherwise (including when one or more backends fail).
restic-fleet::notify::send() {
    if [[ $# -lt 2 ]]; then
        restic-fleet::common::warn "restic-fleet::notify::send requires severity, title, and message arguments."
        return 1
    fi

    local _severity="$1"
    local _title="$2"
    local _message="${3:-}"

    case "${_severity}" in
        info | warn | err) ;;
        *)
            restic-fleet::common::warn "Unknown notification severity: ${_severity}"
            return 1
            ;;
    esac

    local -a _backends=()
    local IFS=$' \t\n'
    read -r -d '' -a _backends <<<"${REPO_NOTIFY_BACKENDS:-none}" || true
    if [[ "${#_backends[@]}" -eq 0 ]]; then
        return 0
    fi

    local _backend
    for _backend in "${_backends[@]}"; do
        case "${_backend}" in
            "" | none | mqtt) ;;
            notify-send) _notify::desktop "${_severity}" "${_title}" "${_message}" || true ;;
            synology) _notify::synology "${_severity}" "${_title}" "${_message}" || true ;;
            exec) _notify::exec "${_severity}" "${_title}" "${_message}" || true ;;
            *) restic-fleet::common::warn "Unknown notification backend: ${_backend}" ;;
        esac
    done
    return 0
}

# Encode a two-key JSON object via jq so arbitrary text is safely escaped.
# Emits the exact "jq executable not found in PATH." error and returns 1 when
# jq is unavailable.
_notify::build_kv_json() {
    if ! command -v jq >/dev/null 2>&1; then
        restic-fleet::common::err "jq executable not found in PATH."
        return 1
    fi
    jq -nc --arg k1 "$1" --arg v1 "$2" --arg k2 "$3" --arg v2 "$4" \
        '{($k1): $v1, ($k2): $v2}'
}

# Resolve a Synology executable by checking its default /usr/syno/bin path, then PATH.
_notify::resolve_synology_bin() {
    local _default_path="$1"
    local _fallback_name="$2"

    restic-fleet::common::resolve_exec "${_default_path}" && return 0
    restic-fleet::common::resolve_exec "${_fallback_name}" && return 0
    return 1
}

# Send via notify-send (-u critical on err, normal otherwise) and track its
# numeric replacement ID in REPO_NOTIFY_SEND_ID across calls in the same shell.
_notify::desktop() {
    local _severity="$1"
    local _title="$2"
    local _message="$3"

    if ! command -v notify-send >/dev/null 2>&1; then
        restic-fleet::common::warn "notify-send backend enabled, but notify-send was not found in PATH."
        return 1
    fi

    local _urgency="normal"
    [[ "${_severity}" == "err" ]] && _urgency="critical"

    local -a _args=(-u "${_urgency}" -a "${REPO_NOTIFY_SEND_APP:-restic backup}" -p)
    if [[ -n "${REPO_NOTIFY_SEND_ID:-}" && "${REPO_NOTIFY_SEND_ID}" =~ ^[0-9]+$ ]]; then
        _args+=(-r "${REPO_NOTIFY_SEND_ID}")
    fi
    _args+=(-- "${_title}" "${_message}")

    local _out=""
    local _rc=0
    _out="$(notify-send "${_args[@]}")" || _rc=$?
    if [[ "${_rc}" -ne 0 ]]; then
        restic-fleet::common::warn "notify-send failed (exit ${_rc})."
        return "${_rc}"
    fi

    _out="${_out//$'\r'/}"
    _out="${_out//$'\n'/}"
    if [[ "${_out}" =~ ^[0-9]+$ ]]; then
        REPO_NOTIFY_SEND_ID="${_out}"
    fi
}

# Log via synologset1 on all severities and send synonotify JSON on err,
# attempting both DSM channels even if synologset1 is missing or fails.
_notify::synology() {
    local _severity="$1"
    local _title="$2"
    local _message="$3"

    local _failed=0
    local _logset_bin=""
    if _logset_bin="$(_notify::resolve_synology_bin "/usr/syno/bin/synologset1" "synologset1")"; then
        local _rc=0
        "${_logset_bin}" sys "${_severity}" 0x11100000 "${_title}: ${_message}" || _rc=$?
        if [[ "${_rc}" -ne 0 ]]; then
            restic-fleet::common::warn "synologset1 failed (exit ${_rc})."
            _failed=1
        fi
    else
        restic-fleet::common::warn \
            "synology backend enabled, but synologset1 executable was not found: /usr/syno/bin/synologset1"
        _failed=1
    fi

    if [[ "${_severity}" == "err" ]]; then
        local _notify_bin=""
        if _notify_bin="$(_notify::resolve_synology_bin "/usr/syno/bin/synonotify" "synonotify")"; then
            local _payload="" _nrc=0
            if _payload="$(_notify::build_kv_json "%SUBJECT%" "${_title}" "%CONTENT%" "${_message}")"; then
                "${_notify_bin}" DSMSupportFormCustomFailure "${_payload}" || _nrc=$?
                if [[ "${_nrc}" -ne 0 ]]; then
                    restic-fleet::common::warn "synonotify failed (exit ${_nrc})."
                    _failed=1
                fi
            else
                _failed=1
            fi
        else
            restic-fleet::common::warn \
                "synology backend enabled, but synonotify executable was not found: /usr/syno/bin/synonotify"
            _failed=1
        fi
    fi

    return "${_failed}"
}

# Run REPO_NOTIFY_CMD with (severity, title, message) as an argv array in a
# subshell with MQTT_PASSWORD and RESTIC_FROM_* credentials unset.
_notify::exec() {
    local _severity="$1"
    local _title="$2"
    local _message="$3"

    [[ -n "${REPO_NOTIFY_CMD:-}" ]] || return 0

    local -a _cmd=()
    local IFS=$' \t\n'
    read -r -d '' -a _cmd <<<"${REPO_NOTIFY_CMD}" || true
    if [[ "${#_cmd[@]}" -eq 0 ]]; then
        return 0
    fi

    if ! command -v "${_cmd[0]}" >/dev/null 2>&1; then
        restic-fleet::common::warn "Notification command executable not found: ${_cmd[0]}"
        return 1
    fi

    local _rc=0
    restic-fleet::common::run_with_scrubbed_env \
        "${_cmd[@]}" "${_severity}" "${_title}" "${_message}" || _rc=$?
    if [[ "${_rc}" -ne 0 ]]; then
        restic-fleet::common::warn "Notification command failed (exit ${_rc})."
        return "${_rc}"
    fi
}

# on::alert callback delegating to restic-fleet::notify::send.
_notify::on_alert() {
    restic-fleet::notify::send "$@" || true
}

restic-fleet::hook::register on::alert _notify::on_alert
