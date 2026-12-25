# shellcheck shell=bash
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
#   REPO_MQTT_ENABLED       Master telemetry enable switch (default "false").
#   REPO_MQTT_ENV_FILE      Optional env file sourced once via mqtt::load_env.
#   MQTT_HOST               Broker hostname or IP.
#   MQTT_PORT               Broker port.
#   MQTT_USERNAME           Broker username.
#   MQTT_PASSWORD           Broker password (kept off argv via 0600 temp config).
#   MQTT_CAFILE             CA bundle path.
#   MQTT_CLIENT_ID          Client identifier passed via -i.
#   MQTT_INSECURE           When "true", appends --insecure.
#   REPO_HOST_NAME          Host identity reserved for callers/discovery.
#   MQTT_ORIGIN_NAME        MQTT origin identity reserved for callers/discovery.
#   MQTT_ARGS               Indexed array of resolved mosquitto client flags.
#   MQTT_STDOUT             Captured stdout when run_client uses --capture-stdout.
#   _MQTT_LOADED_ENV_FILE   Private cache of the last sourced REPO_MQTT_ENV_FILE.
#   _MQTT_TLS_WARNED_KEY    Private deduplication key for TLS warnings.
#   _RESTIC_MQTT_TEMP_PATHS Private list of active temp dirs for standalone traps.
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

# Build MQTT_ARGS from structured MQTT_* connection variables.
# Takes no arguments. Sources REPO_MQTT_ENV_FILE once first via mqtt::load_env
# when any MQTT feature is active, validates MQTT_PASSWORD contains no CR/LF,
# then resets MQTT_ARGS and emits -h, -p, -u, --cafile, -i, and --insecure
# (when MQTT_INSECURE="true") in that order. Never places -P or MQTT_PASSWORD
# in MQTT_ARGS; mqtt::run_client delivers MQTT_PASSWORD via a private 0600
# XDG_CONFIG_HOME config file per invocation.
# Globals:
#   REPO_MQTT_ENABLED, REPO_NOTIFY_BACKENDS, REPO_PREFLIGHT_MQTT, REPO_MQTT_ENV_FILE
#                           Inspected by mqtt::load_env.
#   MQTT_HOST, MQTT_PORT, MQTT_USERNAME, MQTT_CAFILE, MQTT_CLIENT_ID,
#   MQTT_INSECURE           Read to build structured mosquitto client flags.
#   MQTT_PASSWORD           Validated to contain no newline/carriage return.
#   MQTT_ARGS               Reset and populated with the resolved flag array.
#   _MQTT_LOADED_ENV_FILE   May be updated by mqtt::load_env.
# Returns:
#   0 on success; 1 on unexpected argument, load_env failure, or CR/LF in
#     MQTT_PASSWORD.
restic-fleet::mqtt::resolve_args() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::mqtt::resolve_args: ${1:-}"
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
#   MQTT_ARGS               Populated by resolve_args when enabled.
#   _MQTT_LOADED_ENV_FILE   Updated by load_env.
# Returns:
#   0 when disabled (before or after env load) or initialized successfully.
#   1 on unexpected argument or if load_env or resolve_args fails.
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
    restic-fleet::mqtt::resolve_args || return 1
}

# Run mosquitto_pub or mosquitto_sub while keeping MQTT_PASSWORD off argv.
# Optional leading --capture-stdout buffers client stdout into MQTT_STDOUT
# without spawning a subshell around temp-file registration. When MQTT_PASSWORD
# is unset or empty, executes the client directly with no temporary directory
# or XDG_CONFIG_HOME override. When MQTT_PASSWORD is non-empty (rejecting
# embedded CR/LF), creates a fresh 0700 directory per invocation under
# XDG_RUNTIME_DIR or RUNTIME_DIRECTORY (first entry, when writable, user-owned,
# and not world-writable) or TMPDIR (default /tmp), registers it with
# config::register_temp_file when restic-fleet config API is loaded (and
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
restic-fleet::mqtt::run_client() {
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
                "restic-fleet::mqtt::run_client requires mosquitto_pub or mosquitto_sub (got '${_client}')."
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
    _base_dir="$(restic-fleet::common::strip_slashes "${_base_dir}")"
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
    if declare -F restic-fleet::config::register_temp_file >/dev/null 2>&1; then
        restic-fleet::config::register_temp_file "${_cfg_dir}"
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
#   - Invokes mosquitto_pub via mqtt::run_client in the current shell so
#     MQTT_PASSWORD is passed through a temporary 0600 XDG_CONFIG_HOME file
#     rather than -P on argv.
#
# "--" terminates option parsing so topics starting with "-" can be passed
# safely.
# Globals:
#   REPO_MQTT_ENABLED      Checked up front and again after init.
#   MQTT_ARGS              Passed to mosquitto_pub after init (never holds -P).
#   MQTT_PASSWORD          Read by mqtt::run_client when non-empty.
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
        restic-fleet::mqtt::run_client "${_cmd[@]}" -n || _rc=$?
    else
        restic-fleet::mqtt::run_client "${_cmd[@]}" -s < <(printf '%s' "${_payload}") || _rc=$?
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
        restic-fleet::common::log_verbose --scope mqtt "published ${_topic} (${_retain_label}, ${_detail})"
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
restic-fleet::mqtt::build_repo_discovery() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::mqtt::build_repo_discovery: ${1:-}"
        return 1
    fi
    if [[ -z "${RESTIC_FLEET_ENV_NAME:-}" ]]; then
        restic-fleet::common::err \
            "RESTIC_FLEET_ENV_NAME is required to build Home Assistant repository discovery payload."
        return 1
    fi

    local _origin_name
    _origin_name="$(restic-fleet::common::origin_name)"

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
restic-fleet::mqtt::build_backup_discovery() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::mqtt::build_backup_discovery: ${1:-}"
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
    _host_name="$(restic-fleet::common::host_name)"
    if [[ -z "${_host_name}" ]]; then
        restic-fleet::common::err "Unable to resolve hostname for Home Assistant backup discovery payload."
        return 1
    fi

    local _origin_name
    _origin_name="$(restic-fleet::common::origin_name)"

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
        restic-fleet::common::dir_not_world_writable "${_dir}"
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
# _MQTT_LOADED_ENV_FILE. Delegates to common::source_env_file so binary files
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
#   * Exit status of common::source_env_file on failure.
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

    restic-fleet::common::source_env_file "${_mqtt_env_file}" \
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
