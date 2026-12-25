# shellcheck shell=bash
#
# Opt-in multi-backend notification dispatcher for restic-fleet.
#
# Role:
#   Dispatches info, warn, and err events across notify-send, Synology DSM
#   (synologset1 + synonotify), MQTT, and custom command (exec) backends. Every
#   backend is opt-in (REPO_NOTIFY_BACKENDS defaults to "none") and
#   fault-isolated so one failing backend never blocks the rest or fails the
#   caller.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_NOTIFY_LOADED so repeated sourcing is a no-op. Resolves its
#   canonical directory into _RESTIC_FLEET_NOTIFY_DIR (cd -P / pwd -P) so
#   bin/restic-fleet (loaded eagerly if core helpers are absent) and mqtt.sh
#   (lazy-loaded only when the mqtt backend actually publishes) resolve
#   regardless of caller cwd or symlinks.
#
# Globals initialized (preserving caller-set values when already defined):
#   REPO_NOTIFY_BACKENDS         Whitespace-delimited backend list (default "none").
#   REPO_NOTIFY_SEND_APP         App name passed to notify-send -a ("restic backup").
#   REPO_NOTIFY_SEND_ID          Numeric replacement ID tracked across notify-send
#                                calls in the same shell.
#   REPO_NOTIFY_MQTT_TOPIC       MQTT topic receiving notification JSON payloads.
#   REPO_NOTIFY_MQTT_SEVERITIES  Severities forwarded to MQTT (default "err").
#   REPO_NOTIFY_CMD              Whitespace-delimited command prefix for exec backend.
#   _RESTIC_FLEET_NOTIFY_DIR     Canonical directory containing notify.sh.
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
REPO_NOTIFY_MQTT_TOPIC="${REPO_NOTIFY_MQTT_TOPIC:-}"
REPO_NOTIFY_MQTT_SEVERITIES="${REPO_NOTIFY_MQTT_SEVERITIES:-err}"
REPO_NOTIFY_CMD="${REPO_NOTIFY_CMD:-}"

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
# update REPO_NOTIFY_SEND_ID across repeated calls and _notify::mqtt can
# lazy-source mqtt.sh once.
# Globals:
#   REPO_NOTIFY_BACKENDS     Whitespace-delimited backends (default "none").
#   REPO_NOTIFY_SEND_APP, REPO_NOTIFY_SEND_ID
#                            Used by notify-send; REPO_NOTIFY_SEND_ID may be updated.
#   REPO_MQTT_ENABLED, REPO_NOTIFY_MQTT_TOPIC, REPO_NOTIFY_MQTT_SEVERITIES
#                            Used by mqtt (lazy-sources mqtt.sh; needs jq).
#   REPO_NOTIFY_CMD          Used by exec.
#   _RESTIC_FLEET_MQTT_LOADED, _MQTT_LOADED_ENV_FILE, MQTT_ARGS
#                            May be populated when the mqtt backend runs.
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
            "" | none) ;;
            notify-send) _notify::desktop "${_severity}" "${_title}" "${_message}" || true ;;
            synology) _notify::synology "${_severity}" "${_title}" "${_message}" || true ;;
            mqtt) _notify::mqtt "${_severity}" "${_title}" "${_message}" || true ;;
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

# Publish {"title", "message"} JSON to REPO_NOTIFY_MQTT_TOPIC when
# REPO_MQTT_ENABLED=true and the severity is listed in
# REPO_NOTIFY_MQTT_SEVERITIES (lazy-loading mqtt.sh).
_notify::mqtt() {
    local _severity="$1"
    local _title="$2"
    local _message="$3"

    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" || -z "${REPO_NOTIFY_MQTT_TOPIC:-}" ]]; then
        return 0
    fi

    local -a _severities=()
    local IFS=$' \t\n'
    read -r -d '' -a _severities <<<"${REPO_NOTIFY_MQTT_SEVERITIES:-err}" || true
    local _matched=0
    local _sev
    for _sev in ${_severities[@]+"${_severities[@]}"}; do
        if [[ "${_sev}" == "${_severity}" ]]; then
            _matched=1
            break
        fi
    done
    ((_matched)) || return 0

    if [[ -z "${_RESTIC_FLEET_MQTT_LOADED:-}" ]]; then
        if [[ ! -f "${_RESTIC_FLEET_NOTIFY_DIR}/mqtt.sh" ]]; then
            restic-fleet::common::err \
                "Extension 'mqtt' is not installed (expected ${_RESTIC_FLEET_NOTIFY_DIR}/mqtt.sh)."
            return 1
        fi
        # shellcheck source=src/lib/extensions/mqtt.sh
        source "${_RESTIC_FLEET_NOTIFY_DIR}/mqtt.sh" || return $?
    fi

    local _payload=""
    _payload="$(_notify::build_kv_json "title" "${_title}" "message" "${_message}")" || return $?
    local _rc=0
    restic-fleet::mqtt::publish "${REPO_NOTIFY_MQTT_TOPIC}" "${_payload}" || _rc=$?
    if [[ "${_rc}" -ne 0 ]]; then
        restic-fleet::common::warn "MQTT notification publish failed (exit ${_rc})."
        return "${_rc}"
    fi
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
