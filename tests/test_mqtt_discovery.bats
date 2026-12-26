#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    MQTT_LIB="${REPO_ROOT}/src/lib/extensions/mqtt.sh"
    DISC_MOCK_BIN="${BATS_TEST_TMPDIR}/disc-mock-bin"
    mock_install_uname "${DISC_MOCK_BIN}"
    mock_install_hostname "${DISC_MOCK_BIN}"
}

_assert_jq() {
    local _label="$1"
    local _json="$2"
    local _expr="$3"
    shift 3
    if ! printf '%s' "${_json}" | jq -e "$@" "${_expr}" >/dev/null 2>&1; then
        fail "${_label}: jq assertion failed (${_expr})"
    fi
}

_assert_component() {
    local _payload="$1"
    local _id="$2"
    local _expr="$3"
    shift 3
    _assert_jq "component ${_id}" "${_payload}" ".components[\$id] | (${_expr})" --arg id "${_id}" "$@"
}

@test "mqtt-discovery: Verify repo-discovery fails cleanly when RESTIC_FLEET_ENV_NAME is missing or empty" {
    run --separate-stderr env BACKUP_ENV_NAME="legacy-ignored" \
        bash -euo pipefail -c 'unset RESTIC_FLEET_ENV_NAME; source "$1"; restic-fleet::mqtt::build-repo-discovery' \
        _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "RESTIC_FLEET_ENV_NAME"

    run --separate-stderr env RESTIC_FLEET_ENV_NAME="" BACKUP_ENV_NAME="legacy-ignored" \
        bash -euo pipefail -c 'source "$1"; restic-fleet::mqtt::build-repo-discovery' \
        _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "RESTIC_FLEET_ENV_NAME"
}

@test "mqtt-discovery: Verify repo-discovery exported vars, ID normalization, topics, and all 14 sensors" {
    local _meta_file="${BATS_TEST_TMPDIR}/repo-meta.txt"
    local _json_file="${BATS_TEST_TMPDIR}/repo-payload.json"

    run --separate-stderr env \
        PATH="${DISC_MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_ENV_NAME="cloud-infra" \
        bash -euo pipefail -c '
            unset MQTT_ORIGIN_NAME
            source "$1"
            restic-fleet::mqtt::build-repo-discovery
            {
                printf "REPO_UNIQUE_ID=%s\n" "${REPO_UNIQUE_ID}"
                printf "REPO_PRETTY_NAME=%s\n" "${REPO_PRETTY_NAME}"
                printf "HASS_REPO_SENSOR_ID=%s\n" "${HASS_REPO_SENSOR_ID}"
                printf "HASS_REPO_COMPONENT_ID_PREFIX=%s\n" "${HASS_REPO_COMPONENT_ID_PREFIX}"
                printf "HASS_REPO_CONFIG_TOPIC=%s\n" "${HASS_REPO_CONFIG_TOPIC}"
                printf "HASS_REPO_STATS_TOPIC=%s\n" "${HASS_REPO_STATS_TOPIC}"
                printf "HASS_REPO_STATE_TOPIC=%s\n" "${HASS_REPO_STATE_TOPIC}"
                printf "HASS_REPO_CHECK_STATE_TOPIC=%s\n" "${HASS_REPO_CHECK_STATE_TOPIC}"
                printf "HASS_REPO_STATS_STATE_TOPIC=%s\n" "${HASS_REPO_STATS_STATE_TOPIC}"
                printf "HASS_REPO_PRUNE_STATE_TOPIC=%s\n" "${HASS_REPO_PRUNE_STATE_TOPIC}"
                _re="^(REPO_UNIQUE_ID|REPO_PRETTY_NAME|HASS_REPO_SENSOR_ID|HASS_REPO_COMPONENT_ID_PREFIX"
                _re+="|HASS_REPO_CONFIG_TOPIC|HASS_REPO_STATS_TOPIC|HASS_REPO_STATE_TOPIC"
                _re+="|HASS_REPO_CHECK_STATE_TOPIC|HASS_REPO_STATS_STATE_TOPIC|HASS_REPO_PRUNE_STATE_TOPIC"
                _re+="|HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD)="
                printf "EXPORTED=%s\n" "$(env | grep -cE "${_re}")"
            } >"$2"
            printf "%s" "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD}" >"$3"
        ' _ "${MQTT_LIB}" "${_meta_file}" "${_json_file}"

    assert_success
    refute_stderr

    local _expected_meta
    _expected_meta="$(
        cat <<'EOF'
REPO_UNIQUE_ID=cloud-infra
REPO_PRETTY_NAME=Restic Repository: cloud-infra
HASS_REPO_SENSOR_ID=restic-repo-cloud-infra
HASS_REPO_COMPONENT_ID_PREFIX=restic_repo_cloud_infra
HASS_REPO_CONFIG_TOPIC=homeassistant/device/restic-repo-cloud-infra/config
HASS_REPO_STATS_TOPIC=homeassistant/device/restic-repo-cloud-infra/stats
HASS_REPO_STATE_TOPIC=homeassistant/device/restic-repo-cloud-infra/state
HASS_REPO_CHECK_STATE_TOPIC=homeassistant/device/restic-repo-cloud-infra/check_state
HASS_REPO_STATS_STATE_TOPIC=homeassistant/device/restic-repo-cloud-infra/stats_state
HASS_REPO_PRUNE_STATE_TOPIC=homeassistant/device/restic-repo-cloud-infra/prune_state
EXPORTED=11
EOF
    )"
    assert_equal "$(cat "${_meta_file}")" "${_expected_meta}"

    local _payload
    _payload="$(cat "${_json_file}")"

    _assert_jq "repo payload is valid JSON object" "${_payload}" 'type == "object"'
    _assert_jq "repo device ids and name" "${_payload}" \
        '.device.ids == "restic-repo-cloud-infra" and .device.name == "Restic Repository: cloud-infra"'
    _assert_jq "repo origin systemd on Linux" "${_payload}" '.origin.name == "systemd"'
    _assert_jq "repo top-level state_topic" "${_payload}" \
        '.state_topic == "homeassistant/device/restic-repo-cloud-infra/stats"'
    _assert_jq "repo exact 14 components" "${_payload}" '(.components | length) == 14'

    local _p="restic_repo_cloud_infra"
    local _state_topic="homeassistant/device/restic-repo-cloud-infra/state"
    local _check_state_topic="homeassistant/device/restic-repo-cloud-infra/check_state"
    local _stats_state_topic="homeassistant/device/restic-repo-cloud-infra/stats_state"
    local _prune_state_topic="homeassistant/device/restic-repo-cloud-infra/prune_state"
    local _enum_tpl='{{ value_json.state if value_json is defined and value_json.state is defined else none }}'

    _assert_component "${_payload}" "${_p}_total_size" '
        .platform == "sensor" and .unique_id == $id and .name == "Total Size"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .unit_of_measurement == "GiB" and .device_class == "data_size"
        and .suggested_display_precision == 2
        and .value_template == ("{{ (value_json.total_size / 1073741824) | round(3) "
            + "if value_json is defined and value_json.total_size is defined else none }}")'
    _assert_component "${_payload}" "${_p}_total_uncompressed_size" '
        .platform == "sensor" and .unique_id == $id and .name == "Total Uncompressed Size"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .unit_of_measurement == "GiB" and .device_class == "data_size"
        and .suggested_display_precision == 2 and .icon == "mdi:database-sync"
        and .value_template == ("{{ (value_json.total_uncompressed_size / 1073741824) | round(3) "
            + "if value_json is defined and value_json.total_uncompressed_size is defined else none }}")'
    _assert_component "${_payload}" "${_p}_compression_ratio" '
        .platform == "sensor" and .unique_id == $id and .name == "Compression Ratio"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .suggested_display_precision == 2 and (.value_template | contains("value_json.compression_ratio"))'
    _assert_component "${_payload}" "${_p}_compression_progress" '
        .platform == "sensor" and .unique_id == $id and .name == "Compression Progress"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .unit_of_measurement == "%" and .icon == "mdi:progress-upload"
        and .suggested_display_precision == 2 and (.value_template | contains("value_json.compression_progress"))'
    _assert_component "${_payload}" "${_p}_compression_space_saving" '
        .platform == "sensor" and .unique_id == $id and .name == "Compression Space Savings"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .unit_of_measurement == "%" and .icon == "mdi:percent-circle"
        and .suggested_display_precision == 2 and (.value_template | contains("value_json.compression_space_saving"))'
    _assert_component "${_payload}" "${_p}_total_blob_count" '
        .platform == "sensor" and .unique_id == $id and .name == "Total Blob Count"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:database-settings" and (.value_template | contains("value_json.total_blob_count"))'
    _assert_component "${_payload}" "${_p}_snapshots_count" '
        .platform == "sensor" and .unique_id == $id and .name == "Snapshots Count"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:history" and (.value_template | contains("value_json.snapshots_count"))'
    _assert_component "${_payload}" "${_p}_num_errors" '
        .platform == "sensor" and .unique_id == $id and .name == "Number Of Errors"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:alert-circle" and .state_topic == $st
        and (.value_template | contains("value_json.num_errors"))' --arg st "${_state_topic}"
    _assert_component "${_payload}" "${_p}_suggest_repair_index" '
        .platform == "binary_sensor" and .unique_id == $id and .name == "Index Repair Suggested"
        and .device_class == "problem" and .payload_on == true and .payload_off == false
        and .state_topic == $st and (.value_template | contains("value_json.suggest_repair_index"))' \
        --arg st "${_state_topic}"
    _assert_component "${_payload}" "${_p}_suggest_prune" '
        .platform == "binary_sensor" and .unique_id == $id and .name == "Pruning Suggested"
        and .device_class == "problem" and .payload_on == true and .payload_off == false
        and .state_topic == $st and (.value_template | contains("value_json.suggest_prune"))' \
        --arg st "${_state_topic}"
    _assert_component "${_payload}" "${_p}_last_checked" '
        .platform == "sensor" and .unique_id == $id and .name == "Last Checked"
        and .device_class == "timestamp" and .state_topic == $st
        and (.value_template | contains("value_json.last_checked"))' --arg st "${_state_topic}"
    _assert_component "${_payload}" "${_p}_check_state" '
        .platform == "sensor" and .unique_id == $id and .name == "Check State"
        and .device_class == "enum" and .options == ["Running", "Idle", "Failure", "Skipped"]
        and .state_topic == $st and .value_template == $vt' --arg st "${_check_state_topic}" --arg vt "${_enum_tpl}"
    _assert_component "${_payload}" "${_p}_stats_state" '
        .platform == "sensor" and .unique_id == $id and .name == "Stats State"
        and .device_class == "enum" and .options == ["Running", "Idle", "Failure", "Skipped"]
        and .state_topic == $st and .value_template == $vt' --arg st "${_stats_state_topic}" --arg vt "${_enum_tpl}"
    _assert_component "${_payload}" "${_p}_prune_state" '
        .platform == "sensor" and .unique_id == $id and .name == "Prune State"
        and .device_class == "enum" and .options == ["Running", "Idle", "Failure", "Skipped"]
        and .state_topic == $st and .value_template == $vt' --arg st "${_prune_state_topic}" --arg vt "${_enum_tpl}"
}

@test "mqtt-discovery: Verify repo-discovery Darwin launchd origin, normalization, and override" {
    run --separate-stderr env \
        PATH="${DISC_MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Darwin" \
        RESTIC_FLEET_ENV_NAME="primary_infra" \
        bash -euo pipefail -c '
            unset MQTT_ORIGIN_NAME
            source "$1"
            restic-fleet::mqtt::build-repo-discovery
            printf "%s|%s|%s|%s|%s|%s\n" \
                "${HASS_REPO_SENSOR_ID}" \
                "${HASS_REPO_COMPONENT_ID_PREFIX}" \
                "$(printf "%s" "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD}" | jq -r ".origin.name")" \
                "${HASS_REPO_CHECK_STATE_TOPIC}" \
                "${HASS_REPO_STATS_STATE_TOPIC}" \
                "${HASS_REPO_PRUNE_STATE_TOPIC}"
        ' _ "${MQTT_LIB}"

    assert_success
    local _exp="restic-repo-primary-infra|restic_repo_primary_infra|launchd|"
    _exp+="homeassistant/device/restic-repo-primary-infra/check_state|"
    _exp+="homeassistant/device/restic-repo-primary-infra/stats_state|"
    _exp+="homeassistant/device/restic-repo-primary-infra/prune_state"
    assert_output "${_exp}"
    refute_stderr

    run --separate-stderr env \
        MQTT_ORIGIN_NAME="custom-scheduler" \
        RESTIC_FLEET_ENV_NAME="archive" \
        bash -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::build-repo-discovery
            printf "%s" "${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD}" | jq -r ".origin.name"
        ' _ "${MQTT_LIB}"

    assert_success
    assert_output "custom-scheduler"
    refute_stderr
}

@test "mqtt-discovery: Verify backup-discovery fails cleanly when RESTIC_FLEET_CONF_NAME or ENV_NAME is missing" {
    run --separate-stderr env \
        RESTIC_FLEET_ENV_NAME="primary" \
        BACKUP_CONF_NAME="legacy-ignored" \
        bash -euo pipefail -c 'unset RESTIC_FLEET_CONF_NAME; source "$1"; restic-fleet::mqtt::build-backup-discovery' \
        _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "RESTIC_FLEET_CONF_NAME"

    run --separate-stderr env \
        RESTIC_FLEET_CONF_NAME="srv" \
        BACKUP_ENV_NAME="legacy-ignored" \
        bash -euo pipefail -c 'unset RESTIC_FLEET_ENV_NAME; source "$1"; restic-fleet::mqtt::build-backup-discovery' \
        _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "RESTIC_FLEET_ENV_NAME"
}

@test "mqtt-discovery: Verify backup-discovery Telegraf contract, FQDN trim, via_device, and 13 sensors" {
    local _meta_file="${BATS_TEST_TMPDIR}/backup-meta.txt"
    local _json_file="${BATS_TEST_TMPDIR}/backup-payload.json"

    run --separate-stderr env \
        PATH="${DISC_MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        MOCK_HOSTNAME="myhost.example.com" \
        RESTIC_FLEET_CONF_NAME="srv" \
        RESTIC_FLEET_ENV_NAME="cloud-infra" \
        bash -euo pipefail -c '
            unset REPO_HOST_NAME BACKUP_HOST_NAME MQTT_ORIGIN_NAME
            source "$1"
            restic-fleet::mqtt::build-backup-discovery
            {
                printf "BACKUP_UNIQUE_ID=%s\n" "${BACKUP_UNIQUE_ID}"
                printf "BACKUP_PRETTY_NAME=%s\n" "${BACKUP_PRETTY_NAME}"
                printf "HASS_DEVICE_UNIQUE_ID=%s\n" "${HASS_DEVICE_UNIQUE_ID}"
                printf "HASS_BACKUP_SENSOR_ID=%s\n" "${HASS_BACKUP_SENSOR_ID}"
                printf "HASS_BACKUP_COMPONENT_ID_PREFIX=%s\n" "${HASS_BACKUP_COMPONENT_ID_PREFIX}"
                printf "HASS_BACKUP_CONFIG_TOPIC=%s\n" "${HASS_BACKUP_CONFIG_TOPIC}"
                printf "HASS_BACKUP_STATS_TOPIC=%s\n" "${HASS_BACKUP_STATS_TOPIC}"
                printf "HASS_BACKUP_STATE_TOPIC=%s\n" "${HASS_BACKUP_STATE_TOPIC}"
                printf "HASS_BACKUP_NEXT_START_TOPIC=%s\n" "${HASS_BACKUP_NEXT_START_TOPIC}"
                _re="^(BACKUP_UNIQUE_ID|BACKUP_PRETTY_NAME|HASS_DEVICE_UNIQUE_ID|HASS_BACKUP_SENSOR_ID"
                _re+="|HASS_BACKUP_COMPONENT_ID_PREFIX|HASS_BACKUP_CONFIG_TOPIC|HASS_BACKUP_STATS_TOPIC"
                _re+="|HASS_BACKUP_STATE_TOPIC|HASS_BACKUP_NEXT_START_TOPIC"
                _re+="|HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD)="
                printf "EXPORTED=%s\n" "$(env | grep -cE "${_re}")"
            } >"$2"
            printf "%s" "${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD}" >"$3"
        ' _ "${MQTT_LIB}" "${_meta_file}" "${_json_file}"

    assert_success
    refute_stderr

    local _expected_meta
    _expected_meta="$(
        cat <<'EOF'
BACKUP_UNIQUE_ID=srv_cloud-infra
BACKUP_PRETTY_NAME=Restic Backup: srv/cloud-infra@myhost
HASS_DEVICE_UNIQUE_ID=myhost_srv_cloud-infra
HASS_BACKUP_SENSOR_ID=restic-backup-myhost-srv-cloud-infra
HASS_BACKUP_COMPONENT_ID_PREFIX=restic_backup_myhost_srv_cloud_infra
HASS_BACKUP_CONFIG_TOPIC=homeassistant/device/restic-backup-myhost-srv-cloud-infra/config
HASS_BACKUP_STATS_TOPIC=homeassistant/device/restic-backup-myhost-srv-cloud-infra/stats
HASS_BACKUP_STATE_TOPIC=homeassistant/device/restic-backup-myhost-srv-cloud-infra/state
HASS_BACKUP_NEXT_START_TOPIC=homeassistant/device/restic-backup-myhost-srv-cloud-infra/next_start
EXPORTED=10
EOF
    )"
    assert_equal "$(cat "${_meta_file}")" "${_expected_meta}"

    local _payload
    _payload="$(cat "${_json_file}")"

    _assert_jq "backup payload is valid JSON object" "${_payload}" 'type == "object"'
    _assert_jq "backup device contract with via_device" "${_payload}" '
        .device.ids == "restic-backup-myhost-srv-cloud-infra"
        and .device.name == "Restic Backup: srv/cloud-infra@myhost"
        and .device.via_device == "restic-repo-cloud-infra"'
    _assert_jq "backup origin systemd on Linux" "${_payload}" '.origin.name == "systemd"'
    _assert_jq "backup top-level state_topic" "${_payload}" \
        '.state_topic == "homeassistant/device/restic-backup-myhost-srv-cloud-infra/stats"'
    _assert_jq "backup exact 13 components" "${_payload}" '(.components | length) == 13'

    local _p="restic_backup_myhost_srv_cloud_infra"
    local _state_topic="homeassistant/device/restic-backup-myhost-srv-cloud-infra/state"
    local _next_topic="homeassistant/device/restic-backup-myhost-srv-cloud-infra/next_start"

    _assert_component "${_payload}" "${_p}_last_backup_start" '
        .platform == "sensor" and .unique_id == $id and .name == "Last Backup Start"
        and .device_class == "timestamp" and (.value_template | contains("value_json.backup_start"))'
    _assert_component "${_payload}" "${_p}_last_backup_end" '
        .platform == "sensor" and .unique_id == $id and .name == "Last Backup End"
        and .device_class == "timestamp" and (.value_template | contains("value_json.backup_end"))'
    _assert_component "${_payload}" "${_p}_files_new" '
        .platform == "sensor" and .unique_id == $id and .name == "New Files"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:file-upload" and (.value_template | contains("value_json.files_new"))'
    _assert_component "${_payload}" "${_p}_files_changed" '
        .platform == "sensor" and .unique_id == $id and .name == "Changed Files"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:file-edit" and (.value_template | contains("value_json.files_changed"))'
    _assert_component "${_payload}" "${_p}_files_unmodified" '
        .platform == "sensor" and .unique_id == $id and .name == "Unmodified Files"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:file-check" and (.value_template | contains("value_json.files_unmodified"))'
    _assert_component "${_payload}" "${_p}_total_files_processed" '
        .platform == "sensor" and .unique_id == $id and .name == "Total Files Processed"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:file-find" and (.value_template | contains("value_json.total_files_processed"))'
    _assert_component "${_payload}" "${_p}_total_file_count" '
        .platform == "sensor" and .unique_id == $id and .name == "Total File Count"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:file-multiple" and (.value_template | contains("value_json.total_file_count"))'
    _assert_component "${_payload}" "${_p}_dirs_new" '
        .platform == "sensor" and .unique_id == $id and .name == "New Directories"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:folder-upload" and (.value_template | contains("value_json.dirs_new"))'
    _assert_component "${_payload}" "${_p}_dirs_changed" '
        .platform == "sensor" and .unique_id == $id and .name == "Changed Directories"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:folder-edit" and (.value_template | contains("value_json.dirs_changed"))'
    _assert_component "${_payload}" "${_p}_dirs_unmodified" '
        .platform == "sensor" and .unique_id == $id and .name == "Unmodified Directories"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .icon == "mdi:folder-check" and (.value_template | contains("value_json.dirs_unmodified"))'
    _assert_component "${_payload}" "${_p}_total_size" '
        .platform == "sensor" and .unique_id == $id and .name == "Total Size"
        and .entity_category == "diagnostic" and .state_class == "measurement"
        and .unit_of_measurement == "GiB" and .device_class == "data_size"
        and .suggested_display_precision == 2
        and .value_template == ("{{ (value_json.total_size / 1073741824) | round(3) "
            + "if value_json is defined and value_json.total_size is defined else none }}")'
    _assert_component "${_payload}" "${_p}_backup_state" '
        .platform == "sensor" and .unique_id == $id and .name == "Backup State"
        and .device_class == "enum" and .options == ["Running", "Idle", "Failure", "Partial"]
        and .state_topic == $st and .json_attributes_topic == $st
        and .json_attributes_template == ("{{ { '\''hostname'\'': '\''myhost'\'', "
            + "'\''configuration'\'': '\''srv'\'', '\''environment'\'': '\''cloud-infra'\'' } | tojson }}")
        and (.value_template | contains("value_json.state"))' --arg st "${_state_topic}"
    _assert_component "${_payload}" "${_p}_next_backup_start" '
        .platform == "sensor" and .unique_id == $id and .name == "Next Backup Start"
        and .device_class == "timestamp" and .icon == "mdi:calendar-clock"
        and .state_topic == $nt
        and .value_template == "{{ value if value is defined and value != '\''null'\'' else none }}"' \
        --arg nt "${_next_topic}"
}

@test "mqtt-discovery: Verify backup-discovery FQDN trim, host override, via_device, and re-sourcing" {
    local _host_bin="${BATS_TEST_TMPDIR}/host-mock-bin"
    mock_install_uname "${_host_bin}"
    write_exec "${_host_bin}/hostname" <<EOF
#!${BASH}
printf 'alice-box.example.org\n'
EOF

    run --separate-stderr env \
        PATH="${_host_bin}:${PATH}" \
        MOCK_UNAME_S="Darwin" \
        RESTIC_FLEET_CONF_NAME="home_data" \
        RESTIC_FLEET_ENV_NAME="primary_infra" \
        bash -euo pipefail -c '
            unset REPO_HOST_NAME BACKUP_HOST_NAME MQTT_ORIGIN_NAME
            source "$1"
            restic-fleet::mqtt::build-backup-discovery
            printf "%s|%s|%s|%s\n" \
                "${BACKUP_PRETTY_NAME}" \
                "${HASS_BACKUP_SENSOR_ID}" \
                "${HASS_BACKUP_COMPONENT_ID_PREFIX}" \
                "$(printf "%s" "${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD}" \
                    | jq -r ".device.via_device + \":\" + .origin.name")"
        ' _ "${MQTT_LIB}"

    assert_success
    local _exp="Restic Backup: home_data/primary_infra@alice-box|"
    _exp+="restic-backup-alice-box-home-data-primary-infra|"
    _exp+="restic_backup_alice_box_home_data_primary_infra|"
    _exp+="restic-repo-primary-infra:launchd"
    assert_output "${_exp}"
    refute_stderr

    run --separate-stderr env -u BACKUP_HOST_NAME bash -euo pipefail -c '
        REPO_HOST_NAME="custombox"
        RESTIC_FLEET_CONF_NAME="srv"
        RESTIC_FLEET_ENV_NAME="primary"
        source "$1"
        restic-fleet::mqtt::build-backup-discovery
        _first="${BACKUP_PRETTY_NAME}|${HASS_BACKUP_SENSOR_ID}"
        RESTIC_FLEET_CONF_NAME="postgres"
        RESTIC_FLEET_ENV_NAME="secondary-infra"
        restic-fleet::mqtt::build-backup-discovery
        _second="${BACKUP_PRETTY_NAME}|${HASS_BACKUP_SENSOR_ID}"
        printf "%s\n%s\n" "${_first}" "${_second}"
    ' _ "${MQTT_LIB}"

    assert_success
    assert_output - <<'EOF'
Restic Backup: srv/primary@custombox|restic-backup-custombox-srv-primary
Restic Backup: postgres/secondary-infra@custombox|restic-backup-custombox-postgres-secondary-infra
EOF
    refute_stderr
}

@test "mqtt-discovery: Regression: json_attributes_template escapes quotes, backslashes, and Jinja2 delimiters" {
    run --separate-stderr env \
        REPO_HOST_NAME="alice's\\mac}}x" \
        RESTIC_FLEET_CONF_NAME="home{%y" \
        RESTIC_FLEET_ENV_NAME="pri{#z" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::build-backup-discovery
            jq -r --arg key "${HASS_BACKUP_COMPONENT_ID_PREFIX}_backup_state" \
                ".components[\$key].json_attributes_template" \
                <<<"${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD}"
        ' _ "${MQTT_LIB}"
    assert_success
    refute_stderr
    local _expected="{{ { 'hostname': 'alice\\'s\\\\mac}\\x7dx', "
    _expected+="'configuration': 'home{\\x25y', 'environment': 'pri{\\x23z' } | tojson }}"
    assert_output "${_expected}"
}

@test "mqtt-discovery: Verify exact literal JSON schemas for repo and backup discovery configs" {
    local _repo_out="${BATS_TEST_TMPDIR}/repo-exact.json"
    local _bkp_out="${BATS_TEST_TMPDIR}/bkp-exact.json"

    run --separate-stderr env \
        PATH="${DISC_MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        MOCK_HOSTNAME="myhost.example.com" \
        RESTIC_FLEET_CONF_NAME="srv" \
        RESTIC_FLEET_ENV_NAME="cloud-infra" \
        bash -euo pipefail -c '
            unset REPO_HOST_NAME MQTT_ORIGIN_NAME
            source "$1"
            restic-fleet::mqtt::build-repo-discovery
            restic-fleet::mqtt::build-backup-discovery
            jq -cS . <<<"${HASS_RESTIC_REPOSITORY_DISCOVERY_PAYLOAD}" >"$2"
            jq -cS . <<<"${HASS_RESTIC_BACKUP_DISCOVERY_PAYLOAD}" >"$3"
        ' _ "${MQTT_LIB}" "${_repo_out}" "${_bkp_out}"
    assert_success
    refute_stderr

    local _exp_repo _exp_bkp
    _exp_repo="$(
        jq -cS . <<'EOF'
{
  "device": {
    "ids": "restic-repo-cloud-infra",
    "name": "Restic Repository: cloud-infra"
  },
  "origin": {
    "name": "systemd"
  },
  "state_topic": "homeassistant/device/restic-repo-cloud-infra/stats",
  "components": {
    "restic_repo_cloud_infra_total_size": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_total_size",
      "name": "Total Size",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "unit_of_measurement": "GiB",
      "device_class": "data_size",
      "suggested_display_precision": 2,
      "value_template": "{{ (value_json.total_size / 1073741824) | round(3) if value_json is defined and value_json.total_size is defined else none }}"
    },
    "restic_repo_cloud_infra_total_uncompressed_size": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_total_uncompressed_size",
      "name": "Total Uncompressed Size",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "unit_of_measurement": "GiB",
      "device_class": "data_size",
      "suggested_display_precision": 2,
      "icon": "mdi:database-sync",
      "value_template": "{{ (value_json.total_uncompressed_size / 1073741824) | round(3) if value_json is defined and value_json.total_uncompressed_size is defined else none }}"
    },
    "restic_repo_cloud_infra_compression_ratio": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_compression_ratio",
      "name": "Compression Ratio",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "suggested_display_precision": 2,
      "value_template": "{{ value_json.compression_ratio if value_json is defined and value_json.compression_ratio is defined else none }}"
    },
    "restic_repo_cloud_infra_compression_progress": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_compression_progress",
      "name": "Compression Progress",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "unit_of_measurement": "%",
      "icon": "mdi:progress-upload",
      "suggested_display_precision": 2,
      "value_template": "{{ value_json.compression_progress if value_json is defined and value_json.compression_progress is defined else none }}"
    },
    "restic_repo_cloud_infra_compression_space_saving": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_compression_space_saving",
      "name": "Compression Space Savings",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "unit_of_measurement": "%",
      "icon": "mdi:percent-circle",
      "suggested_display_precision": 2,
      "value_template": "{{ value_json.compression_space_saving if value_json is defined and value_json.compression_space_saving is defined else none }}"
    },
    "restic_repo_cloud_infra_total_blob_count": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_total_blob_count",
      "name": "Total Blob Count",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:database-settings",
      "value_template": "{{ value_json.total_blob_count if value_json is defined and value_json.total_blob_count is defined else none }}"
    },
    "restic_repo_cloud_infra_snapshots_count": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_snapshots_count",
      "name": "Snapshots Count",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:history",
      "value_template": "{{ value_json.snapshots_count if value_json is defined and value_json.snapshots_count is defined else none }}"
    },
    "restic_repo_cloud_infra_num_errors": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_num_errors",
      "name": "Number Of Errors",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:alert-circle",
      "state_topic": "homeassistant/device/restic-repo-cloud-infra/state",
      "value_template": "{{ value_json.num_errors if value_json is defined and value_json.num_errors is defined else none }}"
    },
    "restic_repo_cloud_infra_suggest_repair_index": {
      "platform": "binary_sensor",
      "unique_id": "restic_repo_cloud_infra_suggest_repair_index",
      "name": "Index Repair Suggested",
      "device_class": "problem",
      "payload_on": true,
      "payload_off": false,
      "state_topic": "homeassistant/device/restic-repo-cloud-infra/state",
      "value_template": "{{ value_json.suggest_repair_index if value_json is defined and value_json.suggest_repair_index is defined else none }}"
    },
    "restic_repo_cloud_infra_suggest_prune": {
      "platform": "binary_sensor",
      "unique_id": "restic_repo_cloud_infra_suggest_prune",
      "name": "Pruning Suggested",
      "device_class": "problem",
      "payload_on": true,
      "payload_off": false,
      "state_topic": "homeassistant/device/restic-repo-cloud-infra/state",
      "value_template": "{{ value_json.suggest_prune if value_json is defined and value_json.suggest_prune is defined else none }}"
    },
    "restic_repo_cloud_infra_last_checked": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_last_checked",
      "name": "Last Checked",
      "device_class": "timestamp",
      "state_topic": "homeassistant/device/restic-repo-cloud-infra/state",
      "value_template": "{{ value_json.last_checked if value_json is defined and value_json.last_checked is defined else none }}"
    },
    "restic_repo_cloud_infra_check_state": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_check_state",
      "name": "Check State",
      "device_class": "enum",
      "options": ["Running", "Idle", "Failure", "Skipped"],
      "state_topic": "homeassistant/device/restic-repo-cloud-infra/check_state",
      "value_template": "{{ value_json.state if value_json is defined and value_json.state is defined else none }}"
    },
    "restic_repo_cloud_infra_stats_state": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_stats_state",
      "name": "Stats State",
      "device_class": "enum",
      "options": ["Running", "Idle", "Failure", "Skipped"],
      "state_topic": "homeassistant/device/restic-repo-cloud-infra/stats_state",
      "value_template": "{{ value_json.state if value_json is defined and value_json.state is defined else none }}"
    },
    "restic_repo_cloud_infra_prune_state": {
      "platform": "sensor",
      "unique_id": "restic_repo_cloud_infra_prune_state",
      "name": "Prune State",
      "device_class": "enum",
      "options": ["Running", "Idle", "Failure", "Skipped"],
      "state_topic": "homeassistant/device/restic-repo-cloud-infra/prune_state",
      "value_template": "{{ value_json.state if value_json is defined and value_json.state is defined else none }}"
    }
  }
}
EOF
    )"
    assert_equal "$(cat "${_repo_out}")" "${_exp_repo}"

    _exp_bkp="$(
        jq -cS . <<'EOF'
{
  "device": {
    "ids": "restic-backup-myhost-srv-cloud-infra",
    "name": "Restic Backup: srv/cloud-infra@myhost",
    "via_device": "restic-repo-cloud-infra"
  },
  "origin": {
    "name": "systemd"
  },
  "state_topic": "homeassistant/device/restic-backup-myhost-srv-cloud-infra/stats",
  "components": {
    "restic_backup_myhost_srv_cloud_infra_last_backup_start": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_last_backup_start",
      "name": "Last Backup Start",
      "device_class": "timestamp",
      "value_template": "{{ value_json.backup_start if value_json is defined and value_json.backup_start is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_last_backup_end": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_last_backup_end",
      "name": "Last Backup End",
      "device_class": "timestamp",
      "value_template": "{{ value_json.backup_end if value_json is defined and value_json.backup_end is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_files_new": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_files_new",
      "name": "New Files",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:file-upload",
      "value_template": "{{ value_json.files_new if value_json is defined and value_json.files_new is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_files_changed": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_files_changed",
      "name": "Changed Files",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:file-edit",
      "value_template": "{{ value_json.files_changed if value_json is defined and value_json.files_changed is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_files_unmodified": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_files_unmodified",
      "name": "Unmodified Files",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:file-check",
      "value_template": "{{ value_json.files_unmodified if value_json is defined and value_json.files_unmodified is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_total_files_processed": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_total_files_processed",
      "name": "Total Files Processed",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:file-find",
      "value_template": "{{ value_json.total_files_processed if value_json is defined and value_json.total_files_processed is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_total_file_count": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_total_file_count",
      "name": "Total File Count",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:file-multiple",
      "value_template": "{{ value_json.total_file_count if value_json is defined and value_json.total_file_count is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_dirs_new": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_dirs_new",
      "name": "New Directories",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:folder-upload",
      "value_template": "{{ value_json.dirs_new if value_json is defined and value_json.dirs_new is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_dirs_changed": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_dirs_changed",
      "name": "Changed Directories",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:folder-edit",
      "value_template": "{{ value_json.dirs_changed if value_json is defined and value_json.dirs_changed is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_dirs_unmodified": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_dirs_unmodified",
      "name": "Unmodified Directories",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "icon": "mdi:folder-check",
      "value_template": "{{ value_json.dirs_unmodified if value_json is defined and value_json.dirs_unmodified is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_total_size": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_total_size",
      "name": "Total Size",
      "entity_category": "diagnostic",
      "state_class": "measurement",
      "unit_of_measurement": "GiB",
      "device_class": "data_size",
      "suggested_display_precision": 2,
      "value_template": "{{ (value_json.total_size / 1073741824) | round(3) if value_json is defined and value_json.total_size is defined else none }}"
    },
    "restic_backup_myhost_srv_cloud_infra_backup_state": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_backup_state",
      "name": "Backup State",
      "device_class": "enum",
      "options": ["Running", "Idle", "Failure", "Partial"],
      "state_topic": "homeassistant/device/restic-backup-myhost-srv-cloud-infra/state",
      "value_template": "{{ value_json.state if value_json is defined and value_json.state is defined else none }}",
      "json_attributes_topic": "homeassistant/device/restic-backup-myhost-srv-cloud-infra/state",
      "json_attributes_template": "{{ { 'hostname': 'myhost', 'configuration': 'srv', 'environment': 'cloud-infra' } | tojson }}"
    },
    "restic_backup_myhost_srv_cloud_infra_next_backup_start": {
      "platform": "sensor",
      "unique_id": "restic_backup_myhost_srv_cloud_infra_next_backup_start",
      "name": "Next Backup Start",
      "device_class": "timestamp",
      "icon": "mdi:calendar-clock",
      "state_topic": "homeassistant/device/restic-backup-myhost-srv-cloud-infra/next_start",
      "value_template": "{{ value if value is defined and value != 'null' else none }}"
    }
  }
}
EOF
    )"
    assert_equal "$(cat "${_bkp_out}")" "${_exp_bkp}"
}
