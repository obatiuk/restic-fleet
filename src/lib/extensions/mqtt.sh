# shellcheck shell=bash
# Summary: MQTT pre-flight gate, telemetry, HA discovery, and alerts
#
# Consolidated MQTT env loading, client execution, publishing, and HA discovery.
#
# Role:
#   Owns all opt-in MQTT logic for restic-fleet: sourcing REPO_MQTT_ENV_FILE once,
#   resolving mosquitto connection flags without leaking MQTT_PASSWORD on argv,
#   executing mosquitto_pub/mosquitto_sub with ephemeral 0600 credential files,
#   publishing telemetry/alerts, and generating retained Home Assistant discovery
#   payloads for repositories and backup instances. Disabled by default
#   (REPO_MQTT_ENABLED=false); load_env, init, and publish return 0 immediately
#   without side effects when their governing feature switches are inactive.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_MQTT_LOADED so repeated sourcing is a no-op, and self-sources
#   bin/restic-fleet when core helpers are not already loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   REPO_MQTT_ENABLED            Master telemetry enable switch (default "false").
#   REPO_MQTT_ENV_FILE           Optional env file sourced once via _mqtt::load_env.
#   REPO_PREFLIGHT_MQTT          Enable MQTT pre-flight gate (default "false").
#   MQTT_PREFLIGHT_TOPIC         Retained MQTT topic subscribed on gate::online.
#   MQTT_PREFLIGHT_CMD           Shell command run via "bash -c" on stdin payload.
#   MQTT_PREFLIGHT_TIMEOUT       mosquitto_sub -W timeout seconds (default 5).
#   REPO_NOTIFY_MQTT_TOPIC       MQTT topic receiving alert JSON payloads.
#   REPO_NOTIFY_MQTT_SEVERITIES  Severities forwarded to MQTT (default "err").
#   MQTT_HOST                    Broker hostname or IP.
#   MQTT_PORT                    Broker port.
#   MQTT_USERNAME                Broker username.
#   MQTT_PASSWORD                Broker password (kept off argv via 0600 temp config).
#   MQTT_CAFILE                  CA bundle path.
#   MQTT_CLIENT_ID               Client identifier passed via -i.
#   MQTT_INSECURE                When "true", appends --insecure.
#   REPO_HOST_NAME               Host identity reserved for callers/discovery.
#   MQTT_ORIGIN_NAME             MQTT origin identity reserved for callers/discovery.
#   MQTT_ARGS                    Indexed array of resolved mosquitto client flags.
#   MQTT_STDOUT                  Captured stdout when run-client uses --capture-stdout.
#   _MQTT_LOADED_ENV_FILE        Private cache of the last sourced REPO_MQTT_ENV_FILE.
#   _MQTT_TLS_WARNED_KEY         Private deduplication key for TLS warnings.
#   _RESTIC_MQTT_TEMP_PATHS      Private list of active temp dirs for standalone traps.
#
# Compatibility:
#   Avoids local -n namerefs (Bash 4.0-4.2) and guards empty array expansions
#   with ${arr[@]+"${arr[@]}"} for set -u safety on Bash < 4.4.

if [[ -n "${_RESTIC_FLEET_MQTT_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_MQTT_LOADED=1

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    _rf_mqtt_dir="."
    if [[ "${BASH_SOURCE[0]}" == */* ]]; then
        _rf_mqtt_dir="${BASH_SOURCE[0]%/*}"
    fi
    _rf_mqtt_bin="${RESTIC_FLEET_BIN:-}"
    if [[ -z "${_rf_mqtt_bin}" || ! -f "${_rf_mqtt_bin}" ]]; then
        if [[ -f "${_rf_mqtt_dir}/../../bin/restic-fleet" ]]; then
            _rf_mqtt_bin="${_rf_mqtt_dir}/../../bin/restic-fleet"
        elif [[ -f "${_rf_mqtt_dir}/../../../bin/restic-fleet" ]]; then
            _rf_mqtt_bin="${_rf_mqtt_dir}/../../../bin/restic-fleet"
        else
            printf 'ERROR: Unable to locate restic-fleet core binary for mqtt extension.\n' >&2
            unset _rf_mqtt_dir _rf_mqtt_bin
            return 1
        fi
    fi
    # shellcheck source=/dev/null
    source "${_rf_mqtt_bin}" || {
        unset _rf_mqtt_dir _rf_mqtt_bin
        return 1
    }
    unset _rf_mqtt_dir _rf_mqtt_bin
fi

REPO_MQTT_ENABLED="${REPO_MQTT_ENABLED:-false}"
REPO_MQTT_ENV_FILE="${REPO_MQTT_ENV_FILE:-}"
REPO_PREFLIGHT_MQTT="${REPO_PREFLIGHT_MQTT:-false}"
MQTT_PREFLIGHT_TOPIC="${MQTT_PREFLIGHT_TOPIC:-}"
MQTT_PREFLIGHT_CMD="${MQTT_PREFLIGHT_CMD:-}"
MQTT_PREFLIGHT_TIMEOUT="${MQTT_PREFLIGHT_TIMEOUT:-5}"
REPO_NOTIFY_MQTT_TOPIC="${REPO_NOTIFY_MQTT_TOPIC:-}"
REPO_NOTIFY_MQTT_SEVERITIES="${REPO_NOTIFY_MQTT_SEVERITIES:-err}"
MQTT_HOST="${MQTT_HOST:-}"
MQTT_PORT="${MQTT_PORT:-}"
MQTT_USERNAME="${MQTT_USERNAME:-}"
MQTT_PASSWORD="${MQTT_PASSWORD:-}"
MQTT_CAFILE="${MQTT_CAFILE:-}"
MQTT_CLIENT_ID="${MQTT_CLIENT_ID:-}"
MQTT_INSECURE="${MQTT_INSECURE:-false}"
REPO_HOST_NAME="${REPO_HOST_NAME:-}"
MQTT_ORIGIN_NAME="${MQTT_ORIGIN_NAME:-}"

if ! declare -p MQTT_ARGS >/dev/null 2>&1; then
    MQTT_ARGS=()
fi
MQTT_STDOUT="${MQTT_STDOUT:-}"
_MQTT_LOADED_ENV_FILE="${_MQTT_LOADED_ENV_FILE:-}"
_MQTT_TLS_WARNED_KEY="${_MQTT_TLS_WARNED_KEY:-}"
if ! declare -p _RESTIC_MQTT_TEMP_PATHS >/dev/null 2>&1; then
    _RESTIC_MQTT_TEMP_PATHS=()
fi

# Shared jq definition for the total_size sensor emitted in both repository
# and backup Home Assistant discovery payloads.
# shellcheck disable=SC2016
_MQTT_JQ_TOTAL_SIZE_DEF='
def total_size_sensor:
    {
        platform: "sensor",
        unique_id: ($prefix + "_total_size"),
        name: "Total Size",
        entity_category: "diagnostic",
        state_class: "measurement",
        unit_of_measurement: "GiB",
        device_class: "data_size",
        suggested_display_precision: 2,
        value_template: ("{{ (value_json.total_size / 1073741824) | round(3) " +
            "if value_json is defined and value_json.total_size is defined else none }}")
    };
'

# Print concise configuration help for the mqtt extension.
restic-fleet::mqtt::help() {
    cat <<'EOF'
Extension: mqtt
  Opt-in MQTT uplink gate, telemetry, Home Assistant discovery, and alerts.

Hooks:
  phase::prereq, phase::setup, gate::online, on::event, on::alert

Requirements:
  mosquitto_pub, jq (plus mosquitto_sub when REPO_PREFLIGHT_MQTT="true")

Variables - Activation and identity (.env.restic.<env>):
  REPO_MQTT_ENABLED            Enable telemetry and HA discovery [default: "false"]
  REPO_MQTT_ENV_FILE           Optional env file sourced once for MQTT_* [default: empty]
  REPO_HOST_NAME               Override host label in HA discovery [default: short hostname]

Variables - Pre-flight uplink gate (.env.restic.<env> or .env.mqtt):
  REPO_PREFLIGHT_MQTT          Enable retained-topic uplink gate [default: "false"]
  MQTT_PREFLIGHT_TOPIC         Retained topic subscribed on gate::online [default: empty]
  MQTT_PREFLIGHT_CMD           Command checking payload on stdin via bash -c [default: empty]
  MQTT_PREFLIGHT_TIMEOUT       mosquitto_sub -W timeout seconds [default: 5]

Variables - Alert forwarding (.env.restic.<env>):
  REPO_NOTIFY_BACKENDS         Must include "mqtt" (with REPO_MQTT_ENABLED="true") [default: "none"]
  REPO_NOTIFY_MQTT_TOPIC       Topic receiving alert JSON payloads [default: empty]
  REPO_NOTIFY_MQTT_SEVERITIES  Severities forwarded ("info", "warn", "err") [default: "err"]

Variables - Broker connection (.env.mqtt or environment):
  MQTT_HOST                    Broker hostname or IP [default: empty]
  MQTT_PORT                    Broker port [default: empty]
  MQTT_USERNAME                Broker username [default: empty]
  MQTT_PASSWORD                Broker password (0600 temp config, never argv) [default: empty]
  MQTT_CAFILE                  CA bundle path [default: empty]
  MQTT_CLIENT_ID               Client identifier passed via -i [default: empty]
  MQTT_INSECURE                Pass --insecure when "true" [default: "false"]
  MQTT_ORIGIN_NAME             Override origin.name in HA discovery [default: auto]

Example (.env.restic.<env>):
  REPO_MQTT_ENABLED="true"
  REPO_MQTT_ENV_FILE="${HOME}/.config/restic-fleet/.env.mqtt"
  REPO_NOTIFY_BACKENDS="mqtt"
  REPO_NOTIFY_MQTT_TOPIC="alerts/backups"

See docs/configuration.md for full details.
EOF
}

# Build MQTT_ARGS from structured MQTT_* connection variables.
# Takes no arguments. Sources REPO_MQTT_ENV_FILE once first via _mqtt::load_env
# when any MQTT feature is active, validates MQTT_PASSWORD contains no CR/LF,
# then resets MQTT_ARGS and emits -h, -p, -u, --cafile, -i, and --insecure
# (when MQTT_INSECURE="true") in that order. Never places -P or MQTT_PASSWORD
# in MQTT_ARGS; mqtt::run-client delivers MQTT_PASSWORD via a private 0600
# XDG_CONFIG_HOME config file per invocation.
# Globals:
#   REPO_MQTT_ENABLED, REPO_NOTIFY_BACKENDS, REPO_PREFLIGHT_MQTT, REPO_MQTT_ENV_FILE
#                           Inspected by _mqtt::load_env.
#   MQTT_HOST, MQTT_PORT, MQTT_USERNAME, MQTT_CAFILE, MQTT_CLIENT_ID,
#   MQTT_INSECURE           Read to build structured mosquitto client flags.
#   MQTT_PASSWORD           Validated to contain no newline/carriage return.
#   MQTT_ARGS               Reset and populated with the resolved flag array.
#   _MQTT_LOADED_ENV_FILE   May be updated by _mqtt::load_env.
# Returns:
#   0 on success; 1 on unexpected argument, load_env failure, or CR/LF in
#     MQTT_PASSWORD.
restic-fleet::mqtt::resolve-args() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::mqtt::resolve-args: ${1:-}"
        return 1
    fi

    _mqtt::load_env || return 1
    _mqtt::validate_password || return 1

    MQTT_ARGS=()
    if [[ -n "${MQTT_HOST:-}" ]]; then MQTT_ARGS+=(-h "${MQTT_HOST}"); fi
    if [[ -n "${MQTT_PORT:-}" ]]; then MQTT_ARGS+=(-p "${MQTT_PORT}"); fi
    if [[ -n "${MQTT_USERNAME:-}" ]]; then MQTT_ARGS+=(-u "${MQTT_USERNAME}"); fi
    if [[ -n "${MQTT_CAFILE:-}" ]]; then MQTT_ARGS+=(--cafile "${MQTT_CAFILE}"); fi
    if [[ -n "${MQTT_CLIENT_ID:-}" ]]; then MQTT_ARGS+=(-i "${MQTT_CLIENT_ID}"); fi
    if [[ "${MQTT_INSECURE:-false}" == "true" ]]; then MQTT_ARGS+=(--insecure); fi

    local _has_pw=0
    [[ -n "${MQTT_PASSWORD:-}" ]] && _has_pw=1
    local _tls_warn_key="${MQTT_PORT:-}|${MQTT_CAFILE:-}|${MQTT_INSECURE:-false}|${_has_pw}"
    if [[ "${_MQTT_TLS_WARNED_KEY}" != "${_tls_warn_key}" ]]; then
        _MQTT_TLS_WARNED_KEY="${_tls_warn_key}"
        if [[ "${MQTT_PORT:-}" == "8883" && -z "${MQTT_CAFILE:-}" ]]; then
            restic-fleet::common::warn \
                "MQTT_PORT is 8883 without MQTT_CAFILE; verify system CA trust or set MQTT_CAFILE."
        fi
        if [[ "${_has_pw}" -eq 1 && -z "${MQTT_CAFILE:-}" && "${MQTT_PORT:-}" != "8883" ]]; then
            restic-fleet::common::warn \
                "MQTT_PASSWORD is set without TLS (MQTT_CAFILE or MQTT_PORT=8883); credentials may traverse plaintext."
        fi
        if [[ "${MQTT_INSECURE:-false}" == "true" && -n "${MQTT_CAFILE:-}" ]]; then
            restic-fleet::common::warn \
                "MQTT_INSECURE=true is set together with MQTT_CAFILE; TLS hostname verification is disabled."
        fi
    fi
}

# Load REPO_MQTT_ENV_FILE (if set) and resolve mosquitto connection arguments.
# Takes no arguments. Checks REPO_MQTT_ENABLED both before and after load_env:
# skipping env loading completely when already disabled, and returning cleanly
# before resolving flags if the sourced REPO_MQTT_ENV_FILE itself sets
# REPO_MQTT_ENABLED to anything other than "true".
# Globals:
#   REPO_MQTT_ENABLED       Checked before and after load_env.
#   REPO_MQTT_ENV_FILE      Loaded via load_env when non-empty.
#   MQTT_ARGS               Populated by resolve-args when enabled.
#   _MQTT_LOADED_ENV_FILE   Updated by load_env.
# Returns:
#   0 when disabled (before or after env load) or initialized successfully.
#   1 on unexpected argument or if load_env or resolve-args fails.
restic-fleet::mqtt::init() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::mqtt::init: ${1:-}"
        return 1
    fi
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" ]]; then
        return 0
    fi
    _mqtt::load_env || return 1
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" ]]; then
        return 0
    fi
    restic-fleet::mqtt::resolve-args || return 1
}

# Run mosquitto_pub or mosquitto_sub while keeping MQTT_PASSWORD off argv.
# Optional leading --capture-stdout buffers client stdout into MQTT_STDOUT
# without spawning a subshell around temp-file registration. When MQTT_PASSWORD
# is unset or empty, executes the client directly with no temporary directory
# or XDG_CONFIG_HOME override. When MQTT_PASSWORD is non-empty (rejecting
# embedded CR/LF), creates a fresh 0700 directory per invocation under
# XDG_RUNTIME_DIR or RUNTIME_DIRECTORY (first entry, when writable, user-owned,
# and not world-writable) or TMPDIR (default /tmp), registers it with
# config::register-temp-file when restic-fleet config API is loaded (and
# installs a temporary EXIT cleanup trap when no caller EXIT trap is active),
# writes "-P <password>" to a 0600 "<dir>/<client>" config file, runs the client with XDG_CONFIG_HOME="<dir>" for that command only, and
# deletes "<dir>" immediately afterward.
# Globals:
#   MQTT_PASSWORD            Optional broker password delivered via config file.
#   XDG_RUNTIME_DIR, RUNTIME_DIRECTORY, TMPDIR  Candidate parent dirs for mktemp -d.
#   MQTT_STDOUT              Updated when --capture-stdout is passed.
#   _RESTIC_MQTT_TEMP_PATHS  Tracks active credential dir for standalone traps.
# Arguments:
#   [--capture-stdout]  Capture client stdout into MQTT_STDOUT.
#   $1                  Client binary name: "mosquitto_pub" or "mosquitto_sub".
#   $@                  CLI flags forwarded verbatim to the client.
# Returns:
#   0 when the client exits 0.
#   1 on invalid client name, CR/LF in MQTT_PASSWORD, or temp file setup error.
#   * Exact exit status returned by the mosquitto client.
restic-fleet::mqtt::run-client() {
    local _capture_stdout=0
    if [[ "${1:-}" == "--capture-stdout" ]]; then
        _capture_stdout=1
        MQTT_STDOUT=""
        shift
    fi

    local _client="${1:-}"
    case "${_client}" in
        mosquitto_pub | mosquitto_sub)
            shift
            ;;
        *)
            restic-fleet::common::err \
                "restic-fleet::mqtt::run-client requires mosquitto_pub or mosquitto_sub (got '${_client}')."
            return 1
            ;;
    esac

    local _rc=0
    if [[ -z "${MQTT_PASSWORD:-}" ]]; then
        if [[ "${_capture_stdout}" -eq 1 ]]; then
            MQTT_STDOUT="$("${_client}" "$@")" || _rc=$?
        else
            "${_client}" "$@" || _rc=$?
        fi
        return "${_rc}"
    fi

    _mqtt::validate_password || return 1

    local _base_dir=""
    local _systemd_rt_dir="${RUNTIME_DIRECTORY:-}"
    _systemd_rt_dir="${_systemd_rt_dir%%:*}"
    if _mqtt::runtime_dir_usable "${XDG_RUNTIME_DIR:-}"; then
        _base_dir="${XDG_RUNTIME_DIR}"
    elif _mqtt::runtime_dir_usable "${_systemd_rt_dir}"; then
        _base_dir="${_systemd_rt_dir}"
    else
        _base_dir="${TMPDIR:-/tmp}"
    fi
    _base_dir="$(restic-fleet::common::strip-slashes "${_base_dir}")"
    if [[ "${_base_dir}" == "/" ]]; then
        _base_dir=""
    fi

    local _prev_temp_count="${#_RESTIC_MQTT_TEMP_PATHS[@]}"
    local _installed_exit_trap=0
    if [[ -z "$(trap -p EXIT)" ]]; then
        trap '_mqtt::cleanup_temp_paths' EXIT
        _installed_exit_trap=1
    fi

    local _cfg_dir=""
    if ! _cfg_dir="$(umask 0077 && mktemp -d "${_base_dir}/restic-fleet-mqtt.XXXXXX")" ||
        [[ -z "${_cfg_dir}" || ! -d "${_cfg_dir}" ]]; then
        [[ -n "${_cfg_dir}" ]] && rm -rf -- "${_cfg_dir}"
        if [[ "${_installed_exit_trap}" -eq 1 ]]; then
            trap - EXIT
        fi
        restic-fleet::common::err "Failed to create temporary directory for ${_client} credentials."
        return 1
    fi

    _RESTIC_MQTT_TEMP_PATHS+=("${_cfg_dir}")
    if declare -F restic-fleet::config::register-temp-file >/dev/null 2>&1; then
        restic-fleet::config::register-temp-file "${_cfg_dir}"
    fi

    local _setup_ok=1
    if ! chmod 0700 "${_cfg_dir}"; then
        restic-fleet::common::err "Failed to set 0700 permissions on ${_cfg_dir}."
        _setup_ok=0
    else
        local _cfg_file="${_cfg_dir}/${_client}"
        if ! (umask 0077 && printf -- '-P %s\n' "${MQTT_PASSWORD}" >"${_cfg_file}") ||
            ! chmod 0600 "${_cfg_file}"; then
            restic-fleet::common::err "Failed to write temporary credentials file for ${_client}."
            _setup_ok=0
        fi
    fi

    if [[ "${_setup_ok}" -eq 1 ]]; then
        if [[ "${_capture_stdout}" -eq 1 ]]; then
            local _out_file="${_cfg_dir}/stdout"
            XDG_CONFIG_HOME="${_cfg_dir}" "${_client}" "$@" >"${_out_file}" || _rc=$?
            if [[ -r "${_out_file}" ]]; then
                MQTT_STDOUT="$(<"${_out_file}")"
            fi
        else
            XDG_CONFIG_HOME="${_cfg_dir}" "${_client}" "$@" || _rc=$?
        fi
    else
        _rc=1
    fi

    rm -rf -- "${_cfg_dir}"
    if ((_prev_temp_count > 0)); then
        _RESTIC_MQTT_TEMP_PATHS=("${_RESTIC_MQTT_TEMP_PATHS[@]:0:${_prev_temp_count}}")
    else
        _RESTIC_MQTT_TEMP_PATHS=()
    fi
    if [[ "${_installed_exit_trap}" -eq 1 ]]; then
        trap - EXIT
    fi
    return "${_rc}"
}

# Publish one message to an MQTT topic via mosquitto_pub.
# Returns 0 immediately when REPO_MQTT_ENABLED is not "true" (before parsing
# options or checking PATH). Calls mqtt::init after validating arguments and
# re-checks REPO_MQTT_ENABLED in case REPO_MQTT_ENV_FILE turned MQTT off during
# init.
#
# Payload handling and credential isolation:
#   - Empty payload (""): invokes mosquitto_pub with -n to send a null/zero-
#     byte message (used to clear retained topics).
#   - Non-empty payload: streams raw bytes via process substitution into
#     "mosquitto_pub -s" instead of -m so secrets and large JSON payloads stay
#     out of process argv and no trailing newline is added.
#   - Invokes mosquitto_pub via mqtt::run-client in the current shell so
#     MQTT_PASSWORD is passed through a temporary 0600 XDG_CONFIG_HOME file
#     rather than -P on argv.
#
# "--" terminates option parsing so topics starting with "-" can be passed
# safely.
# Globals:
#   REPO_MQTT_ENABLED      Checked up front and again after init.
#   MQTT_ARGS              Passed to mosquitto_pub after init (never holds -P).
#   MQTT_PASSWORD          Read by mqtt::run-client when non-empty.
#   _MQTT_LOADED_ENV_FILE  May be updated by init.
# Arguments:
#   -r | --retain  Publish with retained flag (-r).
#   --             End options before topic/payload.
#   <topic>        Non-empty MQTT topic string.
#   [payload]      Optional payload (defaults to empty/-n).
# Side effects:
#   Publishes a message to the configured broker via mosquitto_pub.
# Returns:
#   0 when disabled (before or after init) or publish succeeds.
#   1 on unknown option, empty topic, >2 positional args, init failure, or
#     missing mosquitto_pub in PATH.
#   * Exact exit code from mosquitto_pub on publish failure.
restic-fleet::mqtt::publish() {
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" ]]; then
        return 0
    fi

    local _retain=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --)
                shift
                break
                ;;
            -r | --retain)
                _retain=1
                shift
                ;;
            -*)
                restic-fleet::common::err "Unknown option for restic-fleet::mqtt::publish: $1"
                return 1
                ;;
            *)
                break
                ;;
        esac
    done

    if [[ $# -lt 1 || -z "${1:-}" ]]; then
        restic-fleet::common::err "restic-fleet::mqtt::publish requires a non-empty topic."
        return 1
    fi
    if [[ $# -gt 2 ]]; then
        restic-fleet::common::err "restic-fleet::mqtt::publish accepts at most topic and payload arguments."
        return 1
    fi

    local _topic="$1"
    local _payload="${2:-}"

    restic-fleet::mqtt::init || return 1
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" ]]; then
        return 0
    fi

    if ! command -v mosquitto_pub >/dev/null 2>&1; then
        restic-fleet::common::err "MQTT is enabled, but mosquitto_pub was not found in PATH."
        return 1
    fi

    local -a _cmd=(mosquitto_pub ${MQTT_ARGS[@]+"${MQTT_ARGS[@]}"})
    if [[ "${_retain}" -eq 1 ]]; then
        _cmd+=(-r)
    fi
    _cmd+=(-t "${_topic}")

    local _rc=0
    if [[ -z "${_payload}" ]]; then
        restic-fleet::mqtt::run-client "${_cmd[@]}" -n || _rc=$?
    else
        restic-fleet::mqtt::run-client "${_cmd[@]}" -s < <(printf '%s' "${_payload}") || _rc=$?
    fi

    if [[ "${_rc}" -ne 0 ]]; then
        restic-fleet::common::err "Failed to publish MQTT message to topic '${_topic}' (exit ${_rc})."
        return "${_rc}"
    fi
    if [[ "${RESTIC_FLEET_VERBOSE:-0}" == "1" && "${RESTIC_FLEET_QUIET:-0}" != "1" ]]; then
        local _retain_label="not retained"
        if [[ "${_retain}" -eq 1 ]]; then
            _retain_label="retained"
        fi
        local _detail=""
        _detail="$(_mqtt::format_publish_detail "${_payload}")"
        restic-fleet::common::log-verbose --scope mqtt "published ${_topic} (${_retain_label}, ${_detail})"
    fi
}

# Build and export Home Assistant repository discovery topics and JSON payload.
# Takes no arguments. Preserves the restic-repo-<env> device ID and topic
# contract under homeassistant/device/ with 14 repository sensors.
# Globals:
#   RESTIC_FLEET_ENV_NAME  Required repository environment name.
#   REPO_UNIQUE_ID, REPO_PRETTY_NAME, HASS_REPO_*_TOPIC, HASS_REPO_*_ID*,
#   HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD  Exported for callers.
# Returns:
#   0 on success; 1 on unexpected argument or missing RESTIC_FLEET_ENV_NAME.
restic-fleet::mqtt::build-repo-discovery() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::mqtt::build-repo-discovery: ${1:-}"
        return 1
    fi
    if [[ -z "${RESTIC_FLEET_ENV_NAME:-}" ]]; then
        restic-fleet::common::err \
            "RESTIC_FLEET_ENV_NAME is required to build Home Assistant repository discovery payload."
        return 1
    fi

    local _origin_name
    _origin_name="$(restic-fleet::common::origin-name)"

    export REPO_UNIQUE_ID="${RESTIC_FLEET_ENV_NAME}"
    export REPO_PRETTY_NAME="Restic Repository: ${RESTIC_FLEET_ENV_NAME}"
    export HASS_REPO_SENSOR_ID="restic-repo-${REPO_UNIQUE_ID//_/-}"
    export HASS_REPO_COMPONENT_ID_PREFIX="restic_repo_${REPO_UNIQUE_ID//-/_}"
    export HASS_REPO_CONFIG_TOPIC="homeassistant/device/${HASS_REPO_SENSOR_ID}/config"
    export HASS_REPO_STATS_TOPIC="homeassistant/device/${HASS_REPO_SENSOR_ID}/stats"
    export HASS_REPO_STATE_TOPIC="homeassistant/device/${HASS_REPO_SENSOR_ID}/state"
    export HASS_REPO_CHECK_STATE_TOPIC="homeassistant/device/${HASS_REPO_SENSOR_ID}/check_state"
    export HASS_REPO_STATS_STATE_TOPIC="homeassistant/device/${HASS_REPO_SENSOR_ID}/stats_state"
    export HASS_REPO_PRUNE_STATE_TOPIC="homeassistant/device/${HASS_REPO_SENSOR_ID}/prune_state"

    HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD="$(
        jq -n \
            --arg sensor_id "${HASS_REPO_SENSOR_ID}" \
            --arg pretty_name "${REPO_PRETTY_NAME}" \
            --arg origin_name "${_origin_name}" \
            --arg stats_topic "${HASS_REPO_STATS_TOPIC}" \
            --arg state_topic "${HASS_REPO_STATE_TOPIC}" \
            --arg check_state_topic "${HASS_REPO_CHECK_STATE_TOPIC}" \
            --arg stats_state_topic "${HASS_REPO_STATS_STATE_TOPIC}" \
            --arg prune_state_topic "${HASS_REPO_PRUNE_STATE_TOPIC}" \
            --arg prefix "${HASS_REPO_COMPONENT_ID_PREFIX}" \
            "${_MQTT_JQ_TOTAL_SIZE_DEF}"'{
                device: {ids: $sensor_id, name: $pretty_name},
                origin: {name: $origin_name},
                state_topic: $stats_topic,
                components: {
                    ($prefix + "_total_size"): total_size_sensor,
                    ($prefix + "_total_uncompressed_size"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_total_uncompressed_size"),
                        name: "Total Uncompressed Size",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        unit_of_measurement: "GiB",
                        device_class: "data_size",
                        suggested_display_precision: 2,
                        icon: "mdi:database-sync",
                        value_template: ("{{ (value_json.total_uncompressed_size / 1073741824) | round(3) " +
                            "if value_json is defined and value_json.total_uncompressed_size is defined else none }}")
                    },
                    ($prefix + "_compression_ratio"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_compression_ratio"),
                        name: "Compression Ratio",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        suggested_display_precision: 2,
                        value_template: ("{{ value_json.compression_ratio if value_json is defined " +
                            "and value_json.compression_ratio is defined else none }}")
                    },
                    ($prefix + "_compression_progress"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_compression_progress"),
                        name: "Compression Progress",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        unit_of_measurement: "%",
                        icon: "mdi:progress-upload",
                        suggested_display_precision: 2,
                        value_template: ("{{ value_json.compression_progress if value_json is defined " +
                            "and value_json.compression_progress is defined else none }}")
                    },
                    ($prefix + "_compression_space_saving"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_compression_space_saving"),
                        name: "Compression Space Savings",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        unit_of_measurement: "%",
                        icon: "mdi:percent-circle",
                        suggested_display_precision: 2,
                        value_template: ("{{ value_json.compression_space_saving if value_json is defined " +
                            "and value_json.compression_space_saving is defined else none }}")
                    },
                    ($prefix + "_total_blob_count"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_total_blob_count"),
                        name: "Total Blob Count",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:database-settings",
                        value_template: ("{{ value_json.total_blob_count if value_json is defined " +
                            "and value_json.total_blob_count is defined else none }}")
                    },
                    ($prefix + "_snapshots_count"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_snapshots_count"),
                        name: "Snapshots Count",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:history",
                        value_template: ("{{ value_json.snapshots_count if value_json is defined " +
                            "and value_json.snapshots_count is defined else none }}")
                    },
                    ($prefix + "_num_errors"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_num_errors"),
                        name: "Number Of Errors",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:alert-circle",
                        state_topic: $state_topic,
                        value_template: ("{{ value_json.num_errors if value_json is defined " +
                            "and value_json.num_errors is defined else none }}")
                    },
                    ($prefix + "_suggest_repair_index"): {
                        platform: "binary_sensor",
                        unique_id: ($prefix + "_suggest_repair_index"),
                        name: "Index Repair Suggested",
                        device_class: "problem",
                        payload_on: true,
                        payload_off: false,
                        state_topic: $state_topic,
                        value_template: ("{{ value_json.suggest_repair_index if value_json is defined " +
                            "and value_json.suggest_repair_index is defined else none }}")
                    },
                    ($prefix + "_suggest_prune"): {
                        platform: "binary_sensor",
                        unique_id: ($prefix + "_suggest_prune"),
                        name: "Pruning Suggested",
                        device_class: "problem",
                        payload_on: true,
                        payload_off: false,
                        state_topic: $state_topic,
                        value_template: ("{{ value_json.suggest_prune if value_json is defined " +
                            "and value_json.suggest_prune is defined else none }}")
                    },
                    ($prefix + "_last_checked"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_last_checked"),
                        name: "Last Checked",
                        device_class: "timestamp",
                        state_topic: $state_topic,
                        value_template: ("{{ value_json.last_checked if value_json is defined " +
                            "and value_json.last_checked is defined else none }}")
                    },
                    ($prefix + "_check_state"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_check_state"),
                        name: "Check State",
                        device_class: "enum",
                        options: ["Running", "Idle", "Failure", "Skipped"],
                        state_topic: $check_state_topic,
                        value_template: ("{{ value_json.state if value_json is defined " +
                            "and value_json.state is defined else none }}")
                    },
                    ($prefix + "_stats_state"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_stats_state"),
                        name: "Stats State",
                        device_class: "enum",
                        options: ["Running", "Idle", "Failure", "Skipped"],
                        state_topic: $stats_state_topic,
                        value_template: ("{{ value_json.state if value_json is defined " +
                            "and value_json.state is defined else none }}")
                    },
                    ($prefix + "_prune_state"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_prune_state"),
                        name: "Prune State",
                        device_class: "enum",
                        options: ["Running", "Idle", "Failure", "Skipped"],
                        state_topic: $prune_state_topic,
                        value_template: ("{{ value_json.state if value_json is defined " +
                            "and value_json.state is defined else none }}")
                    }
                }
            }'
    )"
    export HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD
}

# Build and export Home Assistant backup discovery topics and JSON payload.
# Takes no arguments. Preserves the restic-backup-<host>-<conf>-<env> device ID,
# "Restic Backup: <conf>/<env>@<host>" display name, via_device link, and topic
# contract under homeassistant/device/ with 13 backup sensors.
# Globals:
#   RESTIC_FLEET_CONF_NAME, RESTIC_FLEET_ENV_NAME  Required identifiers.
#   BACKUP_UNIQUE_ID, BACKUP_PRETTY_NAME, HASS_DEVICE_UNIQUE_ID,
#   HASS_BACKUP_*_TOPIC, HASS_BACKUP_*_ID*,
#   HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD           Exported for callers.
# Returns:
#   0 on success; 1 on unexpected argument, missing conf/env name, or empty host.
restic-fleet::mqtt::build-backup-discovery() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::mqtt::build-backup-discovery: ${1:-}"
        return 1
    fi
    if [[ -z "${RESTIC_FLEET_CONF_NAME:-}" ]]; then
        restic-fleet::common::err "RESTIC_FLEET_CONF_NAME is required to build Home Assistant backup discovery payload."
        return 1
    fi
    if [[ -z "${RESTIC_FLEET_ENV_NAME:-}" ]]; then
        restic-fleet::common::err "RESTIC_FLEET_ENV_NAME is required to build Home Assistant backup discovery payload."
        return 1
    fi

    local _host_name
    _host_name="$(restic-fleet::common::host-name)"
    if [[ -z "${_host_name}" ]]; then
        restic-fleet::common::err "Unable to resolve hostname for Home Assistant backup discovery payload."
        return 1
    fi

    local _origin_name
    _origin_name="$(restic-fleet::common::origin-name)"

    export BACKUP_UNIQUE_ID="${RESTIC_FLEET_CONF_NAME}_${RESTIC_FLEET_ENV_NAME}"
    export BACKUP_PRETTY_NAME="Restic Backup: ${RESTIC_FLEET_CONF_NAME}/${RESTIC_FLEET_ENV_NAME}@${_host_name}"
    export HASS_DEVICE_UNIQUE_ID="${_host_name}_${BACKUP_UNIQUE_ID}"
    export HASS_BACKUP_SENSOR_ID="restic-backup-${HASS_DEVICE_UNIQUE_ID//_/-}"
    export HASS_BACKUP_COMPONENT_ID_PREFIX="restic_backup_${HASS_DEVICE_UNIQUE_ID//-/_}"
    export HASS_BACKUP_CONFIG_TOPIC="homeassistant/device/${HASS_BACKUP_SENSOR_ID}/config"
    export HASS_BACKUP_STATS_TOPIC="homeassistant/device/${HASS_BACKUP_SENSOR_ID}/stats"
    export HASS_BACKUP_STATE_TOPIC="homeassistant/device/${HASS_BACKUP_SENSOR_ID}/state"
    export HASS_BACKUP_NEXT_START_TOPIC="homeassistant/device/${HASS_BACKUP_SENSOR_ID}/next_start"

    local _via_device="restic-repo-${RESTIC_FLEET_ENV_NAME//_/-}"
    local _attr_host _attr_conf _attr_env _attr_tmpl
    _attr_host="$(_mqtt::escape_jinja_single_quoted "${_host_name}")"
    _attr_conf="$(_mqtt::escape_jinja_single_quoted "${RESTIC_FLEET_CONF_NAME}")"
    _attr_env="$(_mqtt::escape_jinja_single_quoted "${RESTIC_FLEET_ENV_NAME}")"
    printf -v _attr_tmpl \
        "{{ { 'hostname': '%s', 'configuration': '%s', 'environment': '%s' } | tojson }}" \
        "${_attr_host}" "${_attr_conf}" "${_attr_env}"

    HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD="$(
        jq -n \
            --arg sensor_id "${HASS_BACKUP_SENSOR_ID}" \
            --arg pretty_name "${BACKUP_PRETTY_NAME}" \
            --arg via_device "${_via_device}" \
            --arg origin_name "${_origin_name}" \
            --arg stats_topic "${HASS_BACKUP_STATS_TOPIC}" \
            --arg state_topic "${HASS_BACKUP_STATE_TOPIC}" \
            --arg next_start_topic "${HASS_BACKUP_NEXT_START_TOPIC}" \
            --arg prefix "${HASS_BACKUP_COMPONENT_ID_PREFIX}" \
            --arg attr_tmpl "${_attr_tmpl}" \
            "${_MQTT_JQ_TOTAL_SIZE_DEF}"'{
                device: {ids: $sensor_id, name: $pretty_name, via_device: $via_device},
                origin: {name: $origin_name},
                state_topic: $stats_topic,
                components: {
                    ($prefix + "_last_backup_start"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_last_backup_start"),
                        name: "Last Backup Start",
                        device_class: "timestamp",
                        value_template: ("{{ value_json.backup_start if value_json is defined " +
                            "and value_json.backup_start is defined else none }}")
                    },
                    ($prefix + "_last_backup_end"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_last_backup_end"),
                        name: "Last Backup End",
                        device_class: "timestamp",
                        value_template: ("{{ value_json.backup_end if value_json is defined " +
                            "and value_json.backup_end is defined else none }}")
                    },
                    ($prefix + "_files_new"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_files_new"),
                        name: "New Files",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:file-upload",
                        value_template: ("{{ value_json.files_new if value_json is defined " +
                            "and value_json.files_new is defined else none }}")
                    },
                    ($prefix + "_files_changed"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_files_changed"),
                        name: "Changed Files",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:file-edit",
                        value_template: ("{{ value_json.files_changed if value_json is defined " +
                            "and value_json.files_changed is defined else none }}")
                    },
                    ($prefix + "_files_unmodified"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_files_unmodified"),
                        name: "Unmodified Files",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:file-check",
                        value_template: ("{{ value_json.files_unmodified if value_json is defined " +
                            "and value_json.files_unmodified is defined else none }}")
                    },
                    ($prefix + "_total_files_processed"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_total_files_processed"),
                        name: "Total Files Processed",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:file-find",
                        value_template: ("{{ value_json.total_files_processed if value_json is defined " +
                            "and value_json.total_files_processed is defined else none }}")
                    },
                    ($prefix + "_total_file_count"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_total_file_count"),
                        name: "Total File Count",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:file-multiple",
                        value_template: ("{{ value_json.total_file_count if value_json is defined " +
                            "and value_json.total_file_count is defined else none }}")
                    },
                    ($prefix + "_dirs_new"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_dirs_new"),
                        name: "New Directories",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:folder-upload",
                        value_template: ("{{ value_json.dirs_new if value_json is defined " +
                            "and value_json.dirs_new is defined else none }}")
                    },
                    ($prefix + "_dirs_changed"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_dirs_changed"),
                        name: "Changed Directories",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:folder-edit",
                        value_template: ("{{ value_json.dirs_changed if value_json is defined " +
                            "and value_json.dirs_changed is defined else none }}")
                    },
                    ($prefix + "_dirs_unmodified"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_dirs_unmodified"),
                        name: "Unmodified Directories",
                        entity_category: "diagnostic",
                        state_class: "measurement",
                        icon: "mdi:folder-check",
                        value_template: ("{{ value_json.dirs_unmodified if value_json is defined " +
                            "and value_json.dirs_unmodified is defined else none }}")
                    },
                    ($prefix + "_total_size"): total_size_sensor,
                    ($prefix + "_backup_state"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_backup_state"),
                        name: "Backup State",
                        device_class: "enum",
                        options: ["Running", "Idle", "Failure", "Partial"],
                        state_topic: $state_topic,
                        value_template: ("{{ value_json.state if value_json is defined " +
                            "and value_json.state is defined else none }}"),
                        json_attributes_topic: $state_topic,
                        json_attributes_template: $attr_tmpl
                    },
                    ($prefix + "_next_backup_start"): {
                        platform: "sensor",
                        unique_id: ($prefix + "_next_backup_start"),
                        name: "Next Backup Start",
                        device_class: "timestamp",
                        icon: "mdi:calendar-clock",
                        state_topic: $next_start_topic,
                        value_template: "{{ value if value is defined and value != \u0027null\u0027 else none }}"
                    }
                }
            }'
    )"
    export HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD
}

# Read-only doctor inspector for a single env file (never sources or connects).
# Arguments:
#   $1  Path to an .env.* config file to inspect.
# Returns:
#   0 when inactive or required binaries exist; 1 when an enabled feature lacks its binary.
restic-fleet::mqtt::inspect() {
    local _file="${1:-}"
    [[ -n "${_file}" && -r "${_file}" ]] || return 0

    local _enabled=0 _preflight=0 _notify_mqtt=0 _line="" _key="" _val=""
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _line="${_line%$'\r'}"
        _line="$(restic-fleet::common::trim-ws "${_line}")"
        case "${_line}" in
            "" | "#"*) continue ;;
            export[[:space:]]*) _line="$(restic-fleet::common::trim-ws "${_line#export}")" ;;
        esac
        case "${_line}" in
            REPO_MQTT_ENABLED=* | REPO_PREFLIGHT_MQTT=* | REPO_NOTIFY_BACKENDS=*) ;;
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
        case "${_key}" in
            REPO_MQTT_ENABLED) [[ "${_val}" == "true" ]] && _enabled=1 || _enabled=0 ;;
            REPO_PREFLIGHT_MQTT) [[ "${_val}" == "true" ]] && _preflight=1 || _preflight=0 ;;
            REPO_NOTIFY_BACKENDS)
                _notify_mqtt=0
                case " ${_val} " in
                    *[[:space:]]mqtt[[:space:]]*) _notify_mqtt=1 ;;
                esac
                ;;
        esac
    done <"${_file}"

    if [[ "${_enabled}" -ne 1 && "${_preflight}" -ne 1 && "${_notify_mqtt}" -ne 1 ]]; then
        return 0
    fi
    local _rc=0
    if [[ "${_enabled}" -eq 1 || "${_notify_mqtt}" -eq 1 ]]; then
        if ! command -v mosquitto_pub >/dev/null 2>&1; then
            restic-fleet::common::err "MQTT is enabled, but mosquitto_pub was not found in PATH."
            _rc=1
        fi
    fi
    if [[ "${_notify_mqtt}" -eq 1 ]]; then
        if ! command -v jq >/dev/null 2>&1; then
            restic-fleet::common::err "jq executable not found in PATH."
            _rc=1
        fi
    fi
    if [[ "${_preflight}" -eq 1 ]]; then
        if ! command -v mosquitto_sub >/dev/null 2>&1; then
            restic-fleet::common::err "Pre-flight MQTT check requires mosquitto_sub, but it was not found in PATH."
            _rc=1
        fi
    fi
    if [[ "${_rc}" -eq 0 ]]; then
        printf 'OK: mqtt: %s (enabled=%d, preflight=%d, alert=%d)\n' \
            "${_file##*/}" "${_enabled}" "${_preflight}" "${_notify_mqtt}"
    fi
    return "${_rc}"
}

# Return 0 when MQTT pre-flight gating is enabled.
_mqtt::preflight_enabled() {
    [[ "${REPO_PREFLIGHT_MQTT:-false}" == "true" ]]
}

# Return 0 when MQTT publishing is enabled directly or as a notification backend.
_mqtt::pub_enabled() {
    [[ "${REPO_MQTT_ENABLED:-false}" == "true" ||
        " ${REPO_NOTIFY_BACKENDS:-none} " == *[[:space:]]mqtt[[:space:]]* ]]
}

# Return 0 when any MQTT feature (publishing, notifications, or pre-flight gate) is active.
_mqtt::active() {
    _mqtt::pub_enabled || _mqtt::preflight_enabled
}

# Reject embedded newline or carriage-return characters in MQTT_PASSWORD.
_mqtt::validate_password() {
    if [[ "${MQTT_PASSWORD:-}" == *$'\n'* || "${MQTT_PASSWORD:-}" == *$'\r'* ]]; then
        restic-fleet::common::err "MQTT_PASSWORD must not contain newline or carriage-return characters."
        return 1
    fi
}

# Return 0 when $1 is an existing writable user-owned non-world-writable directory.
_mqtt::runtime_dir_usable() {
    local _dir="${1:-}"
    [[ -n "${_dir}" && -d "${_dir}" && -w "${_dir}" && -O "${_dir}" ]] &&
        restic-fleet::common::dir-not-world-writable "${_dir}"
}

# Remove active MQTT temp paths tracked when no caller EXIT trap was installed.
# shellcheck disable=SC2329
_mqtt::cleanup_temp_paths() {
    local _path=""
    for _path in ${_RESTIC_MQTT_TEMP_PATHS[@]+"${_RESTIC_MQTT_TEMP_PATHS[@]}"}; do
        if [[ -n "${_path}" ]] && { [[ -e "${_path}" || -L "${_path}" ]]; }; then
            rm -rf -- "${_path}"
        fi
    done
    _RESTIC_MQTT_TEMP_PATHS=()
}

# Source REPO_MQTT_ENV_FILE once when any MQTT feature is active.
# Takes no arguments. Returns 0 immediately when no MQTT feature is active
# (REPO_MQTT_ENABLED=true, mqtt in REPO_NOTIFY_BACKENDS, or REPO_PREFLIGHT_MQTT=true),
# when REPO_MQTT_ENV_FILE is empty, or when the active path matches
# _MQTT_LOADED_ENV_FILE. Delegates to common::source-env-file so binary files
# (including locked git-crypt blobs) are rejected, permissions are checked, and
# MQTT_PASSWORD stays unexported in process memory.
# Globals:
#   REPO_MQTT_ENABLED, REPO_NOTIFY_BACKENDS, REPO_PREFLIGHT_MQTT
#                          Checked via _mqtt::active.
#   REPO_MQTT_ENV_FILE     Path to source (no-op when empty).
#   _MQTT_LOADED_ENV_FILE  Updated to REPO_MQTT_ENV_FILE after a successful source.
# Side effects:
#   Evaluates REPO_MQTT_ENV_FILE in the current shell and exports its variables
#   (except MQTT_PASSWORD).
# Returns:
#   0 when inactive, REPO_MQTT_ENV_FILE is empty, already loaded, or sourced cleanly.
#   1 on unexpected argument.
#   * Exit status of common::source-env-file on failure.
_mqtt::load_env() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for _mqtt::load_env: ${1:-}"
        return 1
    fi

    if ! _mqtt::active; then
        return 0
    fi
    local _mqtt_env_file="${REPO_MQTT_ENV_FILE:-}"
    if [[ -z "${_mqtt_env_file}" ]]; then
        return 0
    fi
    if [[ "${_MQTT_LOADED_ENV_FILE}" == "${_mqtt_env_file}" ]]; then
        return 0
    fi

    restic-fleet::common::source-env-file "${_mqtt_env_file}" \
        "Failed to load MQTT environment file: ${_mqtt_env_file}" || return $?
    _MQTT_LOADED_ENV_FILE="${_mqtt_env_file}"
}

# Format a safe publish detail label without exposing arbitrary payload contents.
_mqtt::format_publish_detail() {
    local _payload="${1-}"
    local LC_ALL=C

    if [[ -z "${_payload}" ]]; then
        printf 'empty'
    elif [[ "${_payload}" =~ ^\{\"state\":\"(Running|Idle|Partial|Failure|Skipped)\"\}$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf '%sB' "${#_payload}"
    fi
}

# Escape a string for safe interpolation inside a Jinja2 single-quoted literal.
_mqtt::escape_jinja_single_quoted() {
    local _val="$1"
    local _bs="\\" _sq="'" _cc='}}' _ob='{' _p='%' _h='#'
    _val="${_val//"${_bs}"/"${_bs}${_bs}"}"
    _val="${_val//"${_sq}"/"${_bs}${_sq}"}"
    _val="${_val//$'\r'/\\r}"
    _val="${_val//$'\n'/\\n}"
    _val="${_val//"${_cc}"/"}${_bs}x7d"}"
    _val="${_val//"${_ob}${_p}"/"${_ob}${_bs}x25"}"
    _val="${_val//"${_ob}${_h}"/"${_ob}${_bs}x23"}"
    printf '%s' "${_val}"
}

# Verify MQTT client binaries on phase::prereq (runs on normal and --dry-run).
_mqtt::prereq() {
    local -a _checked=()
    if _mqtt::pub_enabled; then
        restic-fleet::common::require-cmd mosquitto_pub || return 1
        _checked+=("mosquitto_pub")
        if [[ " ${REPO_NOTIFY_BACKENDS:-none} " == *[[:space:]]mqtt[[:space:]]* ]]; then
            restic-fleet::common::require-cmd jq || return 1
            _checked+=("jq")
        fi
    fi
    if _mqtt::preflight_enabled; then
        restic-fleet::common::require-cmd mosquitto_sub || return 1
        _checked+=("mosquitto_sub")
    fi
    if [[ "${#_checked[@]}" -gt 0 ]]; then
        local _list=""
        local _item=""
        for _item in "${_checked[@]}"; do
            _list="${_list:+${_list}, }${_item}"
        done
        restic-fleet::common::log-verbose --scope "phase::prereq" "mqtt: ok (${_list})"
    fi
}

# Initialize MQTT connection args and build discovery payloads on phase::setup.
# Arguments:
#   $1  Active subcommand: backup, check, copy, prune, or stats.
_mqtt::setup() {
    local _subcmd="${1:-}"
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" ]]; then
        return 0
    fi
    restic-fleet::mqtt::init || return $?
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" ]]; then
        return 0
    fi
    case "${_subcmd}" in
        backup)
            restic-fleet::mqtt::build-backup-discovery || return $?
            restic-fleet::common::log-verbose --scope "phase::setup" "mqtt: discovery config ready"
            ;;
        check | prune)
            restic-fleet::mqtt::build-repo-discovery || return $?
            restic-fleet::common::log-verbose --scope "phase::setup" "mqtt: discovery config ready"
            ;;
        stats)
            restic-fleet::mqtt::build-repo-discovery || return $?
            if [[ -n "${RESTIC_FLEET_CONF_NAME:-}" ]]; then
                restic-fleet::mqtt::build-backup-discovery || return $?
            fi
            restic-fleet::common::log-verbose --scope "phase::setup" "mqtt: discovery config ready"
            ;;
        copy | "") ;;
    esac
}

# Run the opt-in retained MQTT topic pre-flight gate on gate::online.
_mqtt::preflight() {
    if [[ "${REPO_PREFLIGHT_MQTT:-false}" != "true" ]]; then
        return 0
    fi

    restic-fleet::mqtt::resolve-args || return 1

    local _t0="${SECONDS}"
    restic-fleet::common::log-verbose --scope "gate::online" "mqtt: checking pre-flight topic..."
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
    restic-fleet::mqtt::run-client --capture-stdout mosquitto_sub \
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
    restic-fleet::common::run-with-scrubbed-env "${BASH:-bash}" -c "${_check_cmd}" \
        >/dev/null <<<"${_payload}" || _cmd_rc=$?
    if [[ "${_cmd_rc}" -ne 0 ]]; then
        restic-fleet::common::err "Pre-flight MQTT check failed for topic '${_topic}' (exit ${_cmd_rc})."
        return "${_cmd_rc}"
    fi
    restic-fleet::common::log-verbose --scope "gate::online" "mqtt: broker reachable ($((SECONDS - _t0))s)"
}

# Publish a structured lifecycle JSON event to Home Assistant MQTT topics.
# Sets _RF_EVENT_FAIL_REASON="MQTT publish failed" on publish failure so core
# preserves user-visible error context without naming MQTT directly.
_mqtt::on_event() {
    local _event_json="${1:-}"
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" || -z "${_event_json}" ]]; then
        return 0
    fi

    local _type="" _scope="" _phase="" _state="" _data=""
    if ! _type="$(jq -r '.type // empty' <<<"${_event_json}" 2>/dev/null)" || [[ -z "${_type}" ]]; then
        return 0
    fi

    local _rc=0
    case "${_type}" in
        state)
            _scope="$(jq -r '.data.scope // empty' <<<"${_event_json}" 2>/dev/null)" || return 0
            _phase="$(jq -r '.data.phase // empty' <<<"${_event_json}" 2>/dev/null)" || return 0
            _state="$(jq -r '.data.state // empty' <<<"${_event_json}" 2>/dev/null)" || return 0
            case "${_state}" in
                Running | Idle | Partial | Failure | Skipped) ;;
                *) return 0 ;;
            esac

            local _state_topic=""
            case "${_scope}" in
                backup) _state_topic="${HASS_BACKUP_STATE_TOPIC:-}" ;;
                repo_check) _state_topic="${HASS_REPO_CHECK_STATE_TOPIC:-}" ;;
                repo_stats) _state_topic="${HASS_REPO_STATS_STATE_TOPIC:-}" ;;
                repo_prune) _state_topic="${HASS_REPO_PRUNE_STATE_TOPIC:-}" ;;
                *) return 0 ;;
            esac
            [[ -n "${_state_topic}" ]] || return 0

            if [[ "${_state}" == "Running" || ("${_phase}" == "preflight" && "${_state}" == "Skipped") ]]; then
                case "${_scope}" in
                    backup)
                        if [[ -n "${HASS_BACKUP_CONFIG_TOPIC:-}" && -n "${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD:-}" ]]; then
                            restic-fleet::mqtt::publish -r "${HASS_BACKUP_CONFIG_TOPIC}" \
                                "${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD}" || _rc=$?
                        fi
                        ;;
                    repo_check | repo_prune)
                        if [[ -n "${HASS_REPO_CONFIG_TOPIC:-}" && -n "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD:-}" ]]; then
                            restic-fleet::mqtt::publish -r "${HASS_REPO_CONFIG_TOPIC}" \
                                "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD}" || _rc=$?
                        fi
                        ;;
                    repo_stats)
                        if [[ -n "${HASS_REPO_CONFIG_TOPIC:-}" && -n "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD:-}" ]]; then
                            restic-fleet::mqtt::publish -r "${HASS_REPO_CONFIG_TOPIC}" \
                                "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD}" || _rc=$?
                        fi
                        if [[ "${_rc}" -eq 0 && "${_state}" == "Running" && -n "${RESTIC_FLEET_CONF_NAME:-}" &&
                            -n "${HASS_BACKUP_CONFIG_TOPIC:-}" && -n "${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD:-}" ]]; then
                            restic-fleet::mqtt::publish -r "${HASS_BACKUP_CONFIG_TOPIC}" \
                                "${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD}" || _rc=$?
                        fi
                        ;;
                esac
                if [[ "${_rc}" -ne 0 ]]; then
                    _RF_EVENT_FAIL_REASON="MQTT publish failed"
                    return "${_rc}"
                fi
            fi

            restic-fleet::mqtt::publish -r "${_state_topic}" "{\"state\":\"${_state}\"}" || _rc=$?
            if [[ "${_rc}" -ne 0 ]]; then
                _RF_EVENT_FAIL_REASON="MQTT publish failed"
                return "${_rc}"
            fi
            ;;
        backup_stats)
            [[ -n "${HASS_BACKUP_STATS_TOPIC:-}" ]] || return 0
            _data="$(jq -c '.data' <<<"${_event_json}" 2>/dev/null)" || return 1
            restic-fleet::mqtt::publish -r "${HASS_BACKUP_STATS_TOPIC}" "${_data}" || _rc=$?
            if [[ "${_rc}" -ne 0 ]]; then
                _RF_EVENT_FAIL_REASON="MQTT publish failed"
                return "${_rc}"
            fi
            ;;
        repo_stats)
            [[ -n "${HASS_REPO_STATS_TOPIC:-}" ]] || return 0
            _data="$(jq -c '.data' <<<"${_event_json}" 2>/dev/null)" || return 1
            restic-fleet::mqtt::publish -r "${HASS_REPO_STATS_TOPIC}" "${_data}" || _rc=$?
            if [[ "${_rc}" -ne 0 ]]; then
                _RF_EVENT_FAIL_REASON="MQTT publish failed"
                return "${_rc}"
            fi
            ;;
        check_summary)
            [[ -n "${HASS_REPO_STATE_TOPIC:-}" ]] || return 0
            _data="$(jq -c '.data' <<<"${_event_json}" 2>/dev/null)" || return 1
            restic-fleet::mqtt::publish -r "${HASS_REPO_STATE_TOPIC}" "${_data}" || _rc=$?
            if [[ "${_rc}" -ne 0 ]]; then
                _RF_EVENT_FAIL_REASON="MQTT publish failed"
                return "${_rc}"
            fi
            ;;
        next_run)
            [[ -n "${HASS_BACKUP_NEXT_START_TOPIC:-}" ]] || return 0
            _data="$(jq -r '.data.next_run // "null"' <<<"${_event_json}" 2>/dev/null)" || return 1
            restic-fleet::mqtt::publish -r "${HASS_BACKUP_NEXT_START_TOPIC}" "${_data}" || _rc=$?
            if [[ "${_rc}" -ne 0 ]]; then
                _RF_EVENT_FAIL_REASON="MQTT publish failed"
                return "${_rc}"
            fi
            ;;
    esac
    return 0
}

# Publish {"title", "message"} JSON alerts on on::alert when mqtt is listed in
# REPO_NOTIFY_BACKENDS, REPO_MQTT_ENABLED=true, and REPO_NOTIFY_MQTT_TOPIC is set.
_mqtt::on_alert() {
    if [[ $# -lt 2 ]]; then
        return 0
    fi
    local _severity="$1"
    local _title="$2"
    local _message="${3:-}"

    case "${_severity}" in
        info | warn | err) ;;
        *) return 0 ;;
    esac
    if [[ "${REPO_MQTT_ENABLED:-false}" != "true" ||
        " ${REPO_NOTIFY_BACKENDS:-none} " != *[[:space:]]mqtt[[:space:]]* ||
        -z "${REPO_NOTIFY_MQTT_TOPIC:-}" ]]; then
        return 0
    fi

    local -a _severities=()
    local IFS=$' \t\n'
    read -r -d '' -a _severities <<<"${REPO_NOTIFY_MQTT_SEVERITIES:-err}" || true
    local _matched=0 _sev=""
    for _sev in ${_severities[@]+"${_severities[@]}"}; do
        if [[ "${_sev}" == "${_severity}" ]]; then
            _matched=1
            break
        fi
    done
    ((_matched)) || return 0

    if ! command -v jq >/dev/null 2>&1; then
        restic-fleet::common::err "jq executable not found in PATH."
        return 1
    fi
    local _payload=""
    _payload="$(jq -nc --arg title "${_title}" --arg message "${_message}" \
        '{title: $title, message: $message}')" || return $?
    local _rc=0
    restic-fleet::mqtt::publish "${REPO_NOTIFY_MQTT_TOPIC}" "${_payload}" || _rc=$?
    if [[ "${_rc}" -ne 0 ]]; then
        restic-fleet::common::warn "MQTT notification publish failed (exit ${_rc})."
        return "${_rc}"
    fi
}

restic-fleet::hook::register phase::prereq _mqtt::prereq
restic-fleet::hook::register phase::setup _mqtt::setup
restic-fleet::hook::register gate::online _mqtt::preflight
restic-fleet::hook::register on::event _mqtt::on_event
restic-fleet::hook::register on::alert _mqtt::on_alert
