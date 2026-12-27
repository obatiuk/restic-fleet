#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    COMMON_LIB="${REPO_ROOT}/src/bin/restic-fleet"
    CONFIG_LIB="${REPO_ROOT}/src/bin/restic-fleet"
    MQTT_LIB="${REPO_ROOT}/src/lib/extensions/mqtt.sh"
}

_assert_path_before() {
    local _label="$1"
    local _path_val="$2"
    local _first="$3"
    local _second="$4"
    local _padded=":${_path_val}:"
    local _before_second="${_padded%%":${_second}:"*}:"
    if [[ "${_padded}" != *":${_first}:"* ]]; then
        fail "${_label}: missing ${_first} in PATH=${_path_val}"
    elif [[ "${_padded}" != *":${_second}:"* ]]; then
        fail "${_label}: missing ${_second} in PATH=${_path_val}"
    elif [[ "${_before_second}" != *":${_first}:"* ]]; then
        fail "${_label}: expected ${_first} before ${_second} in PATH=${_path_val}"
    fi
}

_run_parse_args() {
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; shift; _config::parse_args "$@"' _ "${CONFIG_LIB}" "$@"
}

@test "common-config: Verify portable logging helpers write expected prefixes and streams even with custom IFS" {
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; IFS=":"; restic-fleet::common::info "hello" "world"' \
        _ "${COMMON_LIB}"
    assert_success
    assert_output "hello world"
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c 'source "$1"; IFS=":"; restic-fleet::common::warn "lock" "held"' \
        _ "${COMMON_LIB}"
    assert_success
    refute_output
    assert_stderr "Warning: lock held"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; IFS=":"; restic-fleet::common::err "fatal" "failure"' \
        _ "${COMMON_LIB}"
    assert_success
    refute_output
    assert_stderr "ERROR: fatal failure"
}

@test "common-config: Verify public namespaced API functions are declared on restic-fleet" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        source "$2"
        for _fn in \
            restic-fleet::common::err \
            restic-fleet::common::warn \
            restic-fleet::common::info \
            restic-fleet::common::detect-platform \
            restic-fleet::common::bootstrap-platform \
            _common::parse_restic_command \
            _common::validate_restic_command \
            restic-fleet::common::assert-not-binary \
            _common::rotate_logs \
            restic-fleet::common::resolve-path \
            _config::reset_state \
            _config::derive_env_name \
            _config::derive_conf_name \
            _config::resolve_instance \
            _config::parse_args \
            _config::load \
            _config::init \
            restic-fleet::config::register-temp-file \
            _config::cleanup_temp_files \
            _config::install_temp_cleanup_trap; do
            declare -F "${_fn}" >/dev/null
        done
        ! declare -F restic-fleet::common::load_mqtt_env >/dev/null
        ! declare -F restic-fleet::common::resolve_mqtt_args >/dev/null
        ! declare -F restic-fleet::common::run_mosquitto_client >/dev/null
        ! declare -F restic-fleet::common::resolve_share_dir >/dev/null
        ! declare -F restic-fleet::common::resolve_mqtt_pub_args >/dev/null
        ! declare -F restic-fleet::common::append_mqtt_cafile >/dev/null
        printf "NS_OK\n"
    ' _ "${COMMON_LIB}" "${CONFIG_LIB}"

    assert_success
    assert_output "NS_OK"
    refute_stderr
}

@test "common-config: Verify OS-aware PATH bootstrap on Linux, Synology DSM, and Darwin with Bash re-exec" {
    local _uname_bin="${BATS_TEST_TMPDIR}/uname-bin"
    local _missing_dsm="${BATS_TEST_TMPDIR}/no-such-dsm-version"
    local _dsm_version="${BATS_TEST_TMPDIR}/dsm-VERSION"
    mock_install_uname "${_uname_bin}"
    printf 'productversion="7.3"\n' >"${_dsm_version}"

    run --separate-stderr env \
        PATH="${_uname_bin}:/usr/bin:/bin" RESTIC_FLEET_BIN_PATH="" \
        MOCK_UNAME_S="Linux" RESTIC_FLEET_DSM_VERSION_FILE="${_missing_dsm}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::bootstrap-platform; printf "%s|%s\n" "${RESTIC_FLEET_PLATFORM}" "${PATH}"' \
        _ "${COMMON_LIB}"
    assert_success
    assert_output "linux|${_uname_bin}:/usr/bin:/bin"
    refute_stderr

    run --separate-stderr env \
        PATH="${_uname_bin}:/usr/bin:/bin" RESTIC_FLEET_BIN_PATH="/custom/restic/bin" \
        MOCK_UNAME_S="Linux" RESTIC_FLEET_DSM_VERSION_FILE="${_missing_dsm}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::bootstrap-platform; printf "%s|%s\n" "${RESTIC_FLEET_PLATFORM}" "${PATH}"' \
        _ "${COMMON_LIB}"
    assert_success
    assert_output "linux|/custom/restic/bin:${_uname_bin}:/usr/bin:/bin"
    refute_stderr

    # Synology DSM places native paths strictly ahead of /opt/bin:/opt/sbin
    run --separate-stderr env \
        PATH="${_uname_bin}:/opt/bin:/opt/sbin:/custom/tools:/usr/bin:/bin" \
        RESTIC_FLEET_BIN_PATH="/opt/override/bin" \
        MOCK_UNAME_S="Linux" RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_version}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::bootstrap-platform; printf "%s|%s\n" "${RESTIC_FLEET_PLATFORM}" "${PATH}"' \
        _ "${COMMON_LIB}"
    assert_success
    refute_stderr

    local _dsm_platform="${output%%|*}"
    local _dsm_path="${output#*|}"
    assert_equal "${_dsm_platform}" "synology"
    _assert_path_before "synology RESTIC_FLEET_BIN_PATH first" "${_dsm_path}" "/opt/override/bin" "/usr/sbin"
    _assert_path_before "synology /usr/sbin before /opt/bin" "${_dsm_path}" "/usr/sbin" "/opt/bin"
    _assert_path_before "synology /usr/bin before /opt/bin" "${_dsm_path}" "/usr/bin" "/opt/bin"
    _assert_path_before "synology /usr/syno/bin before /opt/bin" "${_dsm_path}" "/usr/syno/bin" "/opt/bin"
    _assert_path_before "synology /usr/local/bin before /opt/sbin" "${_dsm_path}" "/usr/local/bin" "/opt/sbin"
    run printf ':%s:\n' "${_dsm_path}"
    assert_output --partial ":/custom/tools:"

    # Darwin with Bash >= 4 prepends Homebrew coreutils/bin and /usr/local/bin without re-exec
    run --separate-stderr env \
        PATH="${_uname_bin}:/usr/bin:/bin" RESTIC_FLEET_BIN_PATH="/custom/mac/bin" \
        MOCK_UNAME_S="Darwin" RESTIC_FLEET_BASH_MAJOR_OVERRIDE="5" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::bootstrap-platform; printf "%s|%s\n" "${RESTIC_FLEET_PLATFORM}" "${PATH}"' \
        _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert_equal "${output%%|*}" "darwin"
    local _exp_mac_path="/custom/mac/bin:/opt/homebrew/opt/coreutils/libexec/gnubin"
    _exp_mac_path+=":/opt/homebrew/bin:/usr/local/bin:${_uname_bin}:/usr/bin:/bin"
    assert_equal "${output#*|}" "${_exp_mac_path}"

    # Darwin with Bash < 4 re-execs under Homebrew bash with updated PATH and exact args
    local _mock_brew_bash="${BATS_TEST_TMPDIR}/mock-brew-bash"
    write_exec "${_mock_brew_bash}" <<EOF
#!${BASH}
printf 'REEXEC_PATH=%s\n' "\${PATH}"
printf 'REEXEC_GUARD=%s\n' "\${_RESTIC_FLEET_REEXECED:-}"
printf 'ARGC=%d\n' "\$#"
for _a in "\$@"; do
    printf 'ARG=%s\n' "\${_a}"
done
EOF

    run --separate-stderr env -u _RESTIC_FLEET_REEXECED \
        PATH="${_uname_bin}:/usr/bin:/bin" RESTIC_FLEET_BIN_PATH="" \
        MOCK_UNAME_S="Darwin" RESTIC_FLEET_BASH_MAJOR_OVERRIDE="3" \
        RESTIC_FLEET_HOMEBREW_BASH="${_mock_brew_bash}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::bootstrap-platform \
                "/usr/local/bin/restic-fleet" "--config-dir" "/tmp/my dir" "--instance" "srv-primary"
            printf "SHOULD_NOT_REACH\n"
        ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    local _exp_reexec="REEXEC_PATH=/opt/homebrew/opt/coreutils/libexec/gnubin"
    _exp_reexec+=":/opt/homebrew/bin:/usr/local/bin:${_uname_bin}:/usr/bin:/bin"
    assert_output --partial "${_exp_reexec}"
    assert_output --partial "REEXEC_GUARD=1"
    assert_output --partial "ARG=/usr/local/bin/restic-fleet"
    assert_output --partial "ARG=/tmp/my dir"
    assert_output --partial "ARG=srv-primary"
    refute_output --partial "SHOULD_NOT_REACH"

    # Darwin with Bash < 4 and missing Homebrew bash fails closed
    run --separate-stderr env -u _RESTIC_FLEET_REEXECED \
        PATH="${_uname_bin}:/usr/bin:/bin" \
        MOCK_UNAME_S="Darwin" RESTIC_FLEET_BASH_MAJOR_OVERRIDE="3" \
        RESTIC_FLEET_HOMEBREW_BASH="${BATS_TEST_TMPDIR}/missing-brew-bash" \
        "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::common::bootstrap-platform "/usr/local/bin/restic-fleet"' \
        _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    # Darwin re-exec guard prevents infinite loop if re-exec still sees Bash < 4
    run --separate-stderr env \
        PATH="${_uname_bin}:/usr/bin:/bin" _RESTIC_FLEET_REEXECED="1" \
        MOCK_UNAME_S="Darwin" RESTIC_FLEET_BASH_MAJOR_OVERRIDE="3" \
        RESTIC_FLEET_HOMEBREW_BASH="${_mock_brew_bash}" \
        "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::common::bootstrap-platform "/usr/local/bin/restic-fleet"' \
        _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "common-config: Regression: restic-fleet runs bootstrap-platform before readlink -f path resolution" {
    local _init_bin="${BATS_TEST_TMPDIR}/darwin-init-bin"
    local _gnu_bin="${BATS_TEST_TMPDIR}/darwin-gnu-bin"
    local _mock_brew_bash="${BATS_TEST_TMPDIR}/mock-brew-bash"
    local _real_dirname _real_readlink
    _real_dirname="$(command -v dirname)"
    _real_readlink="$(command -v readlink)"

    mock_install_uname "${_init_bin}"
    ln -s "${_real_dirname}" "${_init_bin}/dirname"
    write_exec "${_init_bin}/readlink" <<EOF
#!${BASH}
exit 1
EOF

    mkdir -p "${_gnu_bin}"
    ln -s "${_real_readlink}" "${_gnu_bin}/readlink"

    write_exec "${_mock_brew_bash}" <<EOF
#!${BASH}
printf 'REEXEC_OK:%s\n' "\${_RESTIC_FLEET_REEXECED:-}"
EOF

    # Case 1: Darwin with Bash >= 4 resolves readlink -f from RESTIC_FLEET_BIN_PATH before path lookup
    run --separate-stderr env -u _RESTIC_FLEET_REEXECED \
        PATH="${_init_bin}" \
        RESTIC_FLEET_BIN_PATH="${_gnu_bin}" \
        MOCK_UNAME_S="Darwin" \
        RESTIC_FLEET_BASH_MAJOR_OVERRIDE="5" \
        "${BASH}" "${COMMON_LIB}" --version
    assert_success
    assert_output "restic-fleet v0.0.1"
    refute_stderr

    # Case 2: Darwin with Bash < 4 re-execs under Homebrew bash before failing on stock readlink
    run --separate-stderr env -u _RESTIC_FLEET_REEXECED \
        PATH="${_init_bin}" \
        RESTIC_FLEET_BIN_PATH="" \
        MOCK_UNAME_S="Darwin" \
        RESTIC_FLEET_BASH_MAJOR_OVERRIDE="3" \
        RESTIC_FLEET_HOMEBREW_BASH="${_mock_brew_bash}" \
        "${BASH}" "${COMMON_LIB}" --version
    assert_success
    assert_output "REEXEC_OK:1"
    refute_stderr
}

@test "common-config: Verify multi-word REPO_RESTIC_CMD array parsing, executable validation, and invocation" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-bin"
    write_exec "${_mock_bin}/sudo" <<EOF
#!${BASH}
printf 'MOCK_SUDO:'
for _arg in "\$@"; do
    printf '[%s]' "\${_arg}"
done
printf '\n'
exit "\${MOCK_EXIT_CODE:-0}"
EOF
    write_exec "${_mock_bin}/restic" <<EOF
#!${BASH}
printf 'MOCK_RESTIC:%s\n' "\$*"
exit "\${MOCK_EXIT_CODE:-0}"
EOF

    run --separate-stderr env -u REPO_RESTIC_CMD -u RESTIC_COMMAND PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::parse_restic_command
            _common::validate_restic_command
            printf "LEN=%d|CMD0=%s\n" "${#RESTIC_CMD[@]}" "${RESTIC_CMD[0]}"
            "${RESTIC_CMD[@]}" version
        ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert_output --partial "LEN=1|CMD0=restic"
    assert_output --partial "MOCK_RESTIC:version"

    run --separate-stderr env \
        PATH="${_mock_bin}:${PATH}" \
        REPO_RESTIC_CMD="sudo --preserve-env=RESTIC_REPOSITORY,RESTIC_PASSWORD restic" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::parse_restic_command
            _common::validate_restic_command
            printf "LEN=%d|CMD0=%s|CMD1=%s|CMD2=%s\n" \
                "${#RESTIC_CMD[@]}" "${RESTIC_CMD[0]}" "${RESTIC_CMD[1]}" "${RESTIC_CMD[2]}"
            "${RESTIC_CMD[@]}" backup "/srv/my data" --tag "host=myhost"
        ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert_output --partial "LEN=3|CMD0=sudo|CMD1=--preserve-env=RESTIC_REPOSITORY,RESTIC_PASSWORD|CMD2=restic"
    assert_output --partial \
        "MOCK_SUDO:[--preserve-env=RESTIC_REPOSITORY,RESTIC_PASSWORD][restic][backup][/srv/my data][--tag][host=myhost]"

    # Propagates exact non-zero exit code (lock exit 11)
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" MOCK_EXIT_CODE="11" REPO_RESTIC_CMD="sudo restic" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::parse_restic_command
            _common::validate_restic_command
            "${RESTIC_CMD[@]}" check
        ' _ "${COMMON_LIB}"
    assert_failure 11

    run --separate-stderr env REPO_RESTIC_CMD="no-such-restic-binary-xyz --flag" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _common::parse_restic_command; _common::validate_restic_command' \
        _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr env REPO_RESTIC_CMD="   " \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::parse_restic_command' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "REPO_RESTIC_CMD"
}

@test "common-config: Verify assert_not_binary accepts plaintext or empty files and rejects binary or missing files" {
    local _plain="${BATS_TEST_TMPDIR}/plain.env"
    local _empty="${BATS_TEST_TMPDIR}/empty.env"
    local _crypt="${BATS_TEST_TMPDIR}/crypt.env"
    local _late_nul="${BATS_TEST_TMPDIR}/late-nul.env"
    printf 'RESTIC_REPOSITORY=s3:https://example.com/bucket\n' >"${_plain}"
    : >"${_empty}"
    write_git_crypt_file "${_crypt}"
    printf '%09000d\000tail\n' 0 >"${_late_nul}"

    run --separate-stderr "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::common::assert-not-binary "$2"' \
        _ "${COMMON_LIB}" "${_plain}"
    assert_success
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::common::assert-not-binary "$2"' \
        _ "${COMMON_LIB}" "${_empty}"
    assert_success
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::common::assert-not-binary "$2"' \
        _ "${COMMON_LIB}" "${_crypt}"
    assert_failure
    assert_stderr --partial "binary"

    run --separate-stderr "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::common::assert-not-binary "$2"' \
        _ "${COMMON_LIB}" "${_late_nul}"
    assert_failure
    assert_stderr --partial "binary"

    run --separate-stderr "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::common::assert-not-binary "$2"' \
        _ "${COMMON_LIB}" "${BATS_TEST_TMPDIR}/missing.env"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "common-config: Verify rotate_logs threshold, copytruncate inode, generation cap, and no-op behavior" {
    run --separate-stderr env -u RESTIC_FLEET_LOG_DIR -u RESTIC_LOG_DIR \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
    assert_success
    refute_stderr

    run --separate-stderr env RESTIC_FLEET_LOG_DIR="${BATS_TEST_TMPDIR}/nonexistent-logs" \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
    assert_success
    refute_stderr

    local _log_dir="${BATS_TEST_TMPDIR}/logs"
    mkdir -p "${_log_dir}"
    local _app_log="${_log_dir}/backup.log"
    local _small_log="${_log_dir}/small.log"
    local _other_file="${_log_dir}/notes.txt"

    # Exactly equal to threshold (32 bytes) must NOT rotate; non-.log file ignored
    printf '0123456789abcdef0123456789abcdef' >"${_small_log}"
    printf '0123456789abcdef0123456789abcdef-extra-bytes' >"${_other_file}"
    printf 'gen1-0123456789abcdef0123456789abcdef\n' >"${_app_log}"

    local _inode_before _inode_after
    _inode_before="$(stat -c '%i' "${_app_log}" 2>/dev/null || stat -f '%i' "${_app_log}")"

    run --separate-stderr env \
        RESTIC_FLEET_LOG_DIR="${_log_dir}" RESTIC_FLEET_LOG_MAX_BYTES="32" RESTIC_FLEET_LOG_MAX_GENERATIONS="3" \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
    assert_success
    refute_stderr

    _inode_after="$(stat -c '%i' "${_app_log}" 2>/dev/null || stat -f '%i' "${_app_log}")"
    assert_equal "${_inode_after}" "${_inode_before}"
    assert_equal "$(wc -c <"${_app_log}" | tr -d ' \t\n')" "0"
    assert_equal "$(wc -c <"${_small_log}" | tr -d ' \t\n')" "32"
    assert_equal "$(wc -c <"${_other_file}" | tr -d ' \t\n')" "44"
    refute [ -f "${_small_log}.1.gz" ]
    assert_equal "$(gzip -dc "${_app_log}.1.gz")" "gen1-0123456789abcdef0123456789abcdef"

    local _gen
    for _gen in gen2 gen3 gen4; do
        printf '%s-0123456789abcdef0123456789abcdef\n' "${_gen}" >"${_app_log}"
        run --separate-stderr env \
            RESTIC_FLEET_LOG_DIR="${_log_dir}" RESTIC_FLEET_LOG_MAX_BYTES="32" RESTIC_FLEET_LOG_MAX_GENERATIONS="3" \
            "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
        assert_success
        refute_stderr
    done

    assert_equal "$(gzip -dc "${_app_log}.1.gz")" "gen4-0123456789abcdef0123456789abcdef"
    assert_equal "$(gzip -dc "${_app_log}.2.gz")" "gen3-0123456789abcdef0123456789abcdef"
    assert_equal "$(gzip -dc "${_app_log}.3.gz")" "gen2-0123456789abcdef0123456789abcdef"
    refute [ -f "${_app_log}.4.gz" ]

    run --separate-stderr env RESTIC_FLEET_LOG_DIR="${_log_dir}" RESTIC_FLEET_LOG_MAX_BYTES="bad" \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "RESTIC_FLEET_LOG_MAX_BYTES"

    run --separate-stderr env RESTIC_FLEET_LOG_DIR="${_log_dir}" RESTIC_FLEET_LOG_MAX_GENERATIONS="bad" \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "RESTIC_FLEET_LOG_MAX_GENERATIONS"
}

@test "common-config: Verify longest-prefix --instance resolution with hyphenated repos and overlapping conf names" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/cfg-prefix"
    mkdir -p "${_cfg_dir}"

    printf 'CONF_ID=srv\n' >"${_cfg_dir}/.conf.backup.srv"
    printf 'CONF_ID=srv-db\n' >"${_cfg_dir}/.conf.backup.srv-db"
    printf 'CONF_ID=postgres\n' >"${_cfg_dir}/.conf.backup.postgres"
    printf 'ENV_ID=primary-infra\n' >"${_cfg_dir}/.env.restic.primary-infra"
    printf 'ENV_ID=cloud-infra\n' >"${_cfg_dir}/.env.restic.cloud-infra"
    printf 'ENV_ID=db-staging\n' >"${_cfg_dir}/.env.restic.db-staging"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::parse_args backup --config-dir "$2/" --instance "srv-primary-infra"
        printf "%s|%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_CONF_NAME}" "${RESTIC_FLEET_ENV_NAME}" \
            "${RESTIC_FLEET_CONF_FILE}" "${RESTIC_FLEET_ENV_FILE}" "${RESTIC_FLEET_CONFIG_DIR}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "srv|primary-infra|${_cfg_dir}/.conf.backup.srv|${_cfg_dir}/.env.restic.primary-infra|${_cfg_dir}"
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::parse_args backup --config-dir "$2" --instance "srv-db-primary-infra"
        printf "%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_CONF_NAME}" "${RESTIC_FLEET_ENV_NAME}" \
            "${RESTIC_FLEET_CONF_FILE}" "${RESTIC_FLEET_ENV_FILE}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "srv-db|primary-infra|${_cfg_dir}/.conf.backup.srv-db|${_cfg_dir}/.env.restic.primary-infra"
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::parse_args backup --config-dir "$2" --instance "srv-db-staging"
        printf "%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_CONF_NAME}" "${RESTIC_FLEET_ENV_NAME}" \
            "${RESTIC_FLEET_CONF_FILE}" "${RESTIC_FLEET_ENV_FILE}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "srv|db-staging|${_cfg_dir}/.conf.backup.srv|${_cfg_dir}/.env.restic.db-staging"
    refute_stderr

    _run_parse_args backup --config-dir "${_cfg_dir}" --instance "srv-nonexistent"
    assert_failure
    assert_stderr --partial "ERROR:"

    _run_parse_args backup --config-dir "${_cfg_dir}" --instance "srv-"
    assert_failure

    _run_parse_args backup --config-dir "${_cfg_dir}" --instance "srv-../escape"
    assert_failure
}

@test "common-config: Verify dual invocation modes across backup, stats, check, prune, and copy" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/cfg-modes"
    local _marker="${BATS_TEST_TMPDIR}/conf-sourced.marker"
    mkdir -p "${_cfg_dir}"

    cat >"${_cfg_dir}/.conf.backup.srv" <<EOF
printf 'SOURCED\n' >"${_marker}"
CONF_LOADED="yes"
CONF_SEEN_ENV="\${RESTIC_FLEET_ENV_NAME}"
CONF_SEEN_NAME="\${RESTIC_FLEET_CONF_NAME}"
EOF
    printf 'RESTIC_REPOSITORY=s3:https://example.com/primary\nENV_TAG=primary\n' \
        >"${_cfg_dir}/.env.restic.primary-infra"
    printf 'RESTIC_REPOSITORY=s3:https://example.com/cloud\nENV_TAG=cloud\n' \
        >"${_cfg_dir}/.env.restic.cloud-infra"

    rm -f "${_marker}"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init backup \
            --env-file "$2/.env.restic.primary-infra" \
            --conf-file "$2/.conf.backup.srv" \
            --with-stats --prune-mode forget
        printf "%s|%s|%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_CONF_NAME}" "${RESTIC_FLEET_ENV_NAME}" "${RESTIC_FLEET_INSTANCE}" \
            "${CONF_SEEN_NAME}:${CONF_SEEN_ENV}" "${ENV_TAG}" "${BACKUP_EXTRA_ARGS[*]}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "srv|primary-infra|srv-primary-infra|srv:primary-infra|primary|--with-stats --prune-mode forget"
    refute_stderr
    assert [ -f "${_marker}" ]

    rm -f "${_marker}"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init stats --env-file "$2/.env.restic.primary-infra" --backup-conf-name srv
        printf "%s|%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_CONF_NAME}" "${RESTIC_FLEET_ENV_NAME}" \
            "${RESTIC_FLEET_CONF_FILE}" "${RESTIC_FLEET_INSTANCE}" "${ENV_TAG}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "srv|primary-infra||srv-primary-infra|primary"
    refute_stderr
    refute [ -f "${_marker}" ]

    rm -f "${_marker}"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init stats --config-dir "$2" --instance "srv-primary-infra"
        printf "%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_CONF_NAME}" "${RESTIC_FLEET_ENV_NAME}" "${RESTIC_FLEET_ENV_FILE}" "${ENV_TAG}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "srv|primary-infra|${_cfg_dir}/.env.restic.primary-infra|primary"
    refute_stderr
    refute [ -f "${_marker}" ]

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init check --env-file="$2/.env.restic.primary-infra" --subset 1G
        printf "%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_ENV_NAME}" "${RESTIC_FLEET_CONF_NAME}" "${ENV_TAG}" "${BACKUP_EXTRA_ARGS[*]}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "primary-infra||primary|--subset 1G"
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init prune --env-file "$2/.env.restic.cloud-infra" --with-stats
        printf "%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_ENV_NAME}" "${RESTIC_FLEET_CONF_NAME}" "${ENV_TAG}" "${BACKUP_EXTRA_ARGS[*]}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "cloud-infra||cloud|--with-stats"
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init copy \
            --env-file "$2/.env.restic.cloud-infra" \
            --from-env-file "$2/.env.restic.primary-infra" \
            --tag daily
        printf "%s|%s|%s|%s|%s\n" \
            "${RESTIC_FLEET_ENV_NAME}" "${RESTIC_FLEET_FROM_ENV_NAME}" "${RESTIC_FLEET_FROM_ENV_FILE}" \
            "${ENV_TAG}" "${BACKUP_EXTRA_ARGS[*]}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "cloud-infra|primary-infra|${_cfg_dir}/.env.restic.primary-infra|cloud|--tag daily"
    refute_stderr

    # Conflicting, missing, and removed alias flags fail closed
    run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME \
        HOME="${BATS_TEST_TMPDIR}/no-default-home" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; shift; _config::parse_args "$@"' _ "${CONFIG_LIB}" backup --instance "srv-primary-infra"
    assert_failure
    _run_parse_args backup --config-dir "${_cfg_dir}"
    assert_failure
    _run_parse_args backup --config-dir "${_cfg_dir}" --instance "srv-primary-infra" \
        --env-file "${_cfg_dir}/.env.restic.primary-infra"
    assert_failure
    _run_parse_args backup --config-dir "${_cfg_dir}" --env-file "${_cfg_dir}/.env.restic.primary-infra" \
        --conf-file "${_cfg_dir}/.conf.backup.srv"
    assert_failure
    _run_parse_args backup --config-dir "${_cfg_dir}" --env "primary-infra" --conf "srv"
    assert_failure
    _run_parse_args stats --config-dir "${_cfg_dir}" --env "primary-infra" --conf "srv"
    assert_failure
    _run_parse_args check --config-dir "${_cfg_dir}" --instance "primary-infra"
    assert_failure
    _run_parse_args prune --config-dir "${_cfg_dir}" --env "primary-infra"
    assert_failure
    _run_parse_args copy --config-dir "${_cfg_dir}" --env "cloud-infra" --from-env "primary-infra"
    assert_failure
    _run_parse_args backup --env-file
    assert_failure
}

@test "common-config: Verify repo env and backup config layering, export propagation, and git-crypt blocking" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/cfg-layer"
    mkdir -p "${_cfg_dir}"

    cat >"${_cfg_dir}/.env.restic.primary-infra" <<'EOF'
REPO_MQTT_ENABLED=true
REPO_NOTIFY_BACKENDS="mqtt"
BACKUP_PRUNE_MODE=forget
RESTIC_RETRY_LOCK=30m
REPO_RESTIC_CMD="restic"
RESTIC_REPOSITORY="s3:https://example.com/repo"
RESTIC_PASSWORD="synthetic-password"
EOF
    cat >"${_cfg_dir}/.conf.backup.srv" <<'EOF'
BACKUP_PRUNE_MODE=forget-prune
RESTIC_RETRY_LOCK=45m
REPO_RESTIC_CMD="sudo --preserve-env=RESTIC_REPOSITORY restic"
CONF_LOCAL_ONLY="in-process-only"
EOF

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init backup --config-dir "$2" --instance "srv-primary-infra"
        _child_env="$(bash -c '\''printf "%s|%s|%s|%s" "${REPO_MQTT_ENABLED:-}" "${RESTIC_REPOSITORY:-}" \
            "${RESTIC_PASSWORD:-}" "${CONF_LOCAL_ONLY:-unset}"'\'')"
        printf "%s|%s|%s|%s|%s|%s|%s\n" \
            "${REPO_MQTT_ENABLED}" "${REPO_NOTIFY_BACKENDS}" "${BACKUP_PRUNE_MODE}" \
            "${RESTIC_RETRY_LOCK}" "${RESTIC_CMD[0]}:${RESTIC_CMD[1]}:${RESTIC_CMD[2]}" \
            "${CONF_LOCAL_ONLY}" "${_child_env}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    local _exp="true|mqtt|forget-prune|45m|sudo:--preserve-env=RESTIC_REPOSITORY:restic|in-process-only"
    _exp+="|true|s3:https://example.com/repo|synthetic-password|unset"
    assert_output "${_exp}"
    refute_stderr

    local _crypt_dir="${BATS_TEST_TMPDIR}/cfg-crypt"
    mkdir -p "${_crypt_dir}"
    cp "${_cfg_dir}/.env.restic.primary-infra" "${_cfg_dir}/.conf.backup.srv" "${_crypt_dir}/"
    write_git_crypt_file "${_crypt_dir}/.env.restic.primary-infra"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; _config::init backup --config-dir "$2" --instance "srv-primary-infra"' \
        _ "${CONFIG_LIB}" "${_crypt_dir}"
    assert_failure
    assert_stderr --partial "binary"

    cp "${_cfg_dir}/.env.restic.primary-infra" "${_crypt_dir}/"
    write_git_crypt_file "${_crypt_dir}/.conf.backup.srv"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; _config::init backup --config-dir "$2" --instance "srv-primary-infra"' \
        _ "${CONFIG_LIB}" "${_crypt_dir}"
    assert_failure
    assert_stderr --partial "binary"

    write_git_crypt_file "${_crypt_dir}/.env.restic.source-encrypted"
    local _cmd='source "$1"; _config::init copy --env-file "$2/.env.restic.primary-infra" '
    _cmd+='--from-env-file "$2/.env.restic.source-encrypted"'
    run --separate-stderr "${BASH}" -euo pipefail -c "${_cmd}" \
        _ "${CONFIG_LIB}" "${_crypt_dir}"
    assert_failure
    assert_stderr --partial "binary"
}

@test "common-config: Verify BACKUP_TEMP_FILES registration, safe removal, root-path guard, and EXIT trap cleanup" {
    local _f1="${BATS_TEST_TMPDIR}/temp-1.dss"
    local _d1="${BATS_TEST_TMPDIR}/temp-dir"
    local _f2="${BATS_TEST_TMPDIR}/temp-2.tmp"
    printf 'snapshot\n' >"${_f1}"
    mkdir -p "${_d1}"
    printf 'nested\n' >"${_d1}/inner"
    printf 'trap-file\n' >"${_f2}"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::config::register-temp-file "$2" "$3"
        BACKUP_TEMP_FILES+=("/" "" "$4")
        _config::cleanup_temp_files
        _config::cleanup_temp_files
    ' _ "${CONFIG_LIB}" "${_f1}" "${_d1}" "${BATS_TEST_TMPDIR}/already-gone"
    assert_success
    assert_path_absent "${_f1}"
    assert_path_absent "${_d1}"
    assert_stderr --partial "Warning:"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::install_temp_cleanup_trap
        restic-fleet::config::register-temp-file "$2"
        exit 7
    ' _ "${CONFIG_LIB}" "${_f2}"
    assert_failure 7
    refute_stderr
    assert_path_absent "${_f2}"
}

@test "common-config: Verify require_cmd and check_prereqs validate required and optional tools" {
    local bin_dir="${BATS_TEST_TMPDIR}/prereq-bin"
    local empty_dir="${BATS_TEST_TMPDIR}/prereq-empty"
    local cmd=""
    mkdir -p "${bin_dir}" "${empty_dir}"

    # Minimal baseline succeeds when only restic, jq, flock, and date are present
    for cmd in restic jq flock date; do
        write_exec "${bin_dir}/${cmd}" <<EOF
#!${BASH}
exit 0
EOF
    done

    run --separate-stderr env PATH="${bin_dir}" "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs --lock --jq
    ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr

    # Missing flock fails clearly
    rm -f "${bin_dir}/flock"
    run --separate-stderr env PATH="${bin_dir}" "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs --lock
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "'flock' command not found. Aborting!"

    # Restore flock and verify core check_prereqs vs extension phase::prereq checks
    write_exec "${bin_dir}/flock" <<EOF
#!${BASH}
exit 0
EOF

    run --separate-stderr env -u MQTT_ENABLED PATH="${bin_dir}" REPO_MQTT_ENABLED="true" "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs
        source "$2/mqtt.sh"
        restic-fleet::hook::run phase::prereq
    ' _ "${COMMON_LIB}" "${REPO_ROOT}/src/lib/extensions"
    assert_failure
    assert_stderr --partial "'mosquitto_pub' command not found. Aborting!"

    run --separate-stderr env PATH="${bin_dir}" RESTIC_FLEET_LOG_DIR="${BATS_TEST_TMPDIR}/logs" \
        "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "'gzip' command not found. Aborting!"

    run --separate-stderr env -u BACKUP_PREFLIGHT_NM_ONLINE \
        PATH="${bin_dir}" REPO_PREFLIGHT_NM_ONLINE="true" "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs
        source "$2/nm-online.sh"
        restic-fleet::hook::run phase::prereq
    ' _ "${COMMON_LIB}" "${REPO_ROOT}/src/lib/extensions"
    assert_failure
    assert_stderr --partial "nm-online executable was not found in PATH."

    run --separate-stderr env -u BACKUP_PREFLIGHT_MQTT \
        PATH="${bin_dir}" \
        REPO_PREFLIGHT_MQTT="false" \
        MQTT_PREFLIGHT_TOPIC="status/wan" \
        MQTT_PREFLIGHT_CMD="jq -e '.ok == true'" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::check_prereqs
            source "$2/mqtt.sh"
            restic-fleet::hook::run phase::prereq
        ' _ "${COMMON_LIB}" "${REPO_ROOT}/src/lib/extensions"
    assert_success

    run --separate-stderr env -u BACKUP_PREFLIGHT_MQTT \
        PATH="${bin_dir}" REPO_PREFLIGHT_MQTT="true" "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs
        source "$2/mqtt.sh"
        restic-fleet::hook::run phase::prereq
    ' _ "${COMMON_LIB}" "${REPO_ROOT}/src/lib/extensions"
    assert_failure
    assert_stderr --partial "'mosquitto_sub' command not found. Aborting!"

    # Free-form MQTT pre-flight check only requires mosquitto_sub, not jq
    write_exec "${bin_dir}/mosquitto_sub" <<EOF
#!${BASH}
exit 0
EOF
    rm -f "${bin_dir}/jq"
    run --separate-stderr env -u BACKUP_PREFLIGHT_MQTT \
        PATH="${bin_dir}" REPO_PREFLIGHT_MQTT="true" "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs
        source "$2/mqtt.sh"
        restic-fleet::hook::run phase::prereq
    ' _ "${COMMON_LIB}" "${REPO_ROOT}/src/lib/extensions"
    assert_success
    refute_stderr

    # REPO_NOTIFY_BACKENDS=mqtt requires mosquitto_pub and jq in mqtt phase::prereq
    write_exec "${bin_dir}/mosquitto_pub" <<EOF
#!${BASH}
exit 0
EOF
    run --separate-stderr env -u NOTIFY_BACKENDS \
        PATH="${bin_dir}" REPO_NOTIFY_BACKENDS="mqtt" "${BASH}" -euo pipefail -c '
        source "$1"
        _common::check_prereqs
        source "$2/mqtt.sh"
        restic-fleet::hook::run phase::prereq
    ' _ "${COMMON_LIB}" "${REPO_ROOT}/src/lib/extensions"
    assert_failure
    assert_stderr --partial "'jq' command not found. Aborting!"
}

@test "common-config: Verify parse_restic_command and config::load reject positional arguments" {
    local _mock_bin="${BATS_TEST_TMPDIR}/trim-cmd-bin"
    local _cfg_dir="${BATS_TEST_TMPDIR}/trim-cfg"
    local _marker="${BATS_TEST_TMPDIR}/trim-conf.ran"
    mkdir -p "${_mock_bin}" "${_cfg_dir}"

    write_exec "${_mock_bin}/restic" <<EOF
#!${BASH}
exit 0
EOF
    write_exec "${_mock_bin}/sudo" <<EOF
#!${BASH}
exit 0
EOF

    printf 'RESTIC_REPOSITORY="s3:https://example.com/primary"\n' >"${_cfg_dir}/.env.restic.primary"
    cat >"${_cfg_dir}/.conf.backup.srv" <<EOF
printf 'SOURCED\n' >"${_marker}"
EOF

    local _arg
    for _arg in "sudo restic" "restic" ""; do
        run --separate-stderr env REPO_RESTIC_CMD="restic" \
            "${BASH}" -euo pipefail -c 'source "$1"; _common::parse_restic_command "$2"' \
            _ "${COMMON_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done

    for _arg in "backup" "stats" ""; do
        rm -f "${_marker}"
        run --separate-stderr "${BASH}" -euo pipefail -c '
            source "$1"
            _config::parse_args backup --config-dir "$2" --instance "srv-primary"
            _config::load "$3"
        ' _ "${CONFIG_LIB}" "${_cfg_dir}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"
        [[ ! -e "${_marker}" ]]
    done

    # Surviving 0-arg parse_restic_command and validate_restic_command re-parse on REPO_RESTIC_CMD change
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_RESTIC_CMD="restic" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::validate_restic_command
            printf "FIRST=%s\n" "${RESTIC_CMD[*]}"
            REPO_RESTIC_CMD="sudo restic"
            _common::validate_restic_command
            printf "SECOND=%s\n" "${RESTIC_CMD[*]}"
        ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert_output $'FIRST=restic\nSECOND=sudo restic'

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; _config::reset_state; _config::load' _ "${CONFIG_LIB}"
    assert_failure
    assert_stderr --partial "RESTIC_FLEET_ENV_FILE"

    # Surviving 0-arg config::load honors _BACKUP_CONFIG_MODE saved by parse_args
    rm -f "${_marker}"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::parse_args stats --config-dir "$2" --instance "srv-primary"
        _config::load
        printf "STATS_REPO=%s\n" "${RESTIC_REPOSITORY}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    refute_stderr
    assert_output "STATS_REPO=s3:https://example.com/primary"
    [[ ! -e "${_marker}" ]]

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::parse_args backup --config-dir "$2" --instance "srv-primary"
        _config::load
        printf "BACKUP_REPO=%s\n" "${RESTIC_REPOSITORY}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    refute_stderr
    assert_output "BACKUP_REPO=s3:https://example.com/primary"
    [[ -f "${_marker}" ]]
}

@test "common-config: Verify detect_platform and host_name use PATH mocks and ignore removed overrides" {
    local _mock_bin="${BATS_TEST_TMPDIR}/host-os-mocks"
    local _dsm_ver="${BATS_TEST_TMPDIR}/dsm-VERSION"
    local _no_dsm="${BATS_TEST_TMPDIR}/missing-dsm"
    mock_install_uname "${_mock_bin}"
    mock_install_hostname "${_mock_bin}"
    printf 'productversion="7.3"\n' >"${_dsm_ver}"

    run --separate-stderr env \
        PATH="${_mock_bin}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            printf "PLAT_LINUX=%s\n" "$(
                MOCK_UNAME_S="Linux" RESTIC_FLEET_OS_OVERRIDE="Darwin" RESTIC_FLEET_DSM_VERSION_FILE="$2" \
                    restic-fleet::common::detect-platform
            )"
            printf "PLAT_DARWIN=%s\n" "$(
                MOCK_UNAME_S="Darwin" RESTIC_FLEET_OS_OVERRIDE="Linux" RESTIC_FLEET_DSM_VERSION_FILE="$2" \
                    restic-fleet::common::detect-platform
            )"
            printf "PLAT_DSM=%s\n" "$(
                MOCK_UNAME_S="Linux" RESTIC_FLEET_OS_OVERRIDE="Darwin" RESTIC_FLEET_DSM_VERSION_FILE="$3" \
                    restic-fleet::common::detect-platform
            )"
            printf "PLAT_ERR=%s\n" "$(
                MOCK_UNAME_EXIT=1 RESTIC_FLEET_OS_OVERRIDE="Linux" RESTIC_FLEET_DSM_VERSION_FILE="$2" \
                    restic-fleet::common::detect-platform
            )"
            printf "HOST_OVERRIDE=%s\n" "$(
                unset BACKUP_HOST_NAME
                REPO_HOST_NAME="explicit-node" MOCK_HOSTNAME="node1.example.com" \
                    restic-fleet::common::host-name
            )"
            printf "HOST_PRIMARY=%s\n" "$(
                unset BACKUP_HOST_NAME
                REPO_HOST_NAME="" MOCK_HOSTNAME="node1.example.com" \
                    RESTIC_FLEET_HOSTNAME_OVERRIDE="ignored.example.com" \
                    restic-fleet::common::host-name
            )"
            printf "HOST_FALLBACK=%s\n" "$(
                unset BACKUP_HOST_NAME
                REPO_HOST_NAME="" MOCK_HOSTNAME_EXIT=1 MOCK_UNAME_N="fallback-box.example.org" \
                    RESTIC_FLEET_HOSTNAME_OVERRIDE="ignored.example.com" \
                    restic-fleet::common::host-name
            )"
            printf "HOST_EMPTY=%s\n" "$(
                unset BACKUP_HOST_NAME
                REPO_HOST_NAME="" MOCK_HOSTNAME_EXIT=1 MOCK_UNAME_EXIT=1 \
                    RESTIC_FLEET_HOSTNAME_OVERRIDE="ignored.example.com" \
                    restic-fleet::common::host-name
            )"
        ' _ "${COMMON_LIB}" "${_no_dsm}" "${_dsm_ver}"

    assert_success
    refute_stderr
    assert_output - <<'EOF'
PLAT_LINUX=linux
PLAT_DARWIN=darwin
PLAT_DSM=synology
PLAT_ERR=unknown
HOST_OVERRIDE=explicit-node
HOST_PRIMARY=node1
HOST_FALLBACK=fallback-box
HOST_EMPTY=
EOF
}

@test "common-config: Verify mqtt::load_env and mqtt::resolve_args reject args and ignore MQTT_PUB_ARGS" {
    local _arg
    for _arg in "extra" ""; do
        run --separate-stderr "${BASH}" -euo pipefail -c \
            'source "$1"; _mqtt::load_env "$2"' _ "${MQTT_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"

        run --separate-stderr "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::mqtt::resolve-args "$2"' _ "${MQTT_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done

    run --separate-stderr env \
        -u REPO_MQTT_ENV_FILE -u MQTT_ENV_FILE -u MQTT_USERNAME -u MQTT_PASSWORD -u MQTT_CLIENT_ID \
        MQTT_PUB_ARGS="-h ignored.example.org -p 1883 --cafile /ignored.pem" \
        MQTT_HOST="mqtt.example.com" \
        MQTT_PORT="8883" \
        MQTT_CAFILE="/etc/ssl/ca.pem" \
        MQTT_INSECURE="true" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::mqtt::resolve-args
            for _a in "${MQTT_ARGS[@]}"; do printf "[%s]" "${_a}"; done
            printf "\n"
        ' _ "${MQTT_LIB}"
    assert_success
    assert_stderr --partial "Warning:"
    assert_output "[-h][mqtt.example.com][-p][8883][--cafile][/etc/ssl/ca.pem][--insecure]"

    local _bad_client
    for _bad_client in "" "restic" "../mosquitto_pub"; do
        run --separate-stderr "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::mqtt::run-client "$2"' _ "${MQTT_LIB}" "${_bad_client}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done

    run --separate-stderr env -u REPO_MQTT_ENV_FILE -u MQTT_ENV_FILE MQTT_PASSWORD=$'bad\nline' \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::mqtt::resolve-args' _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    refute_stderr --partial "bad"
}

@test "common-config: Regression: require_array accepts unset, empty array, and elements containing spaces" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _count_elems() { printf "%d" "$#"; }

        unset RESTIC_ARGS_UNSET
        restic-fleet::common::require-array RESTIC_ARGS_UNSET
        printf "unset=%s\n" "$(_count_elems ${RESTIC_ARGS_UNSET[@]+"${RESTIC_ARGS_UNSET[@]}"})"

        declare DECL_UNSET
        export EXP_UNSET
        declare -a ARR_DECL_UNSET
        restic-fleet::common::require-array DECL_UNSET
        restic-fleet::common::require-array EXP_UNSET
        restic-fleet::common::require-array ARR_DECL_UNSET
        printf "decl=%s|%s|%s\n" \
            "$(_count_elems ${DECL_UNSET[@]+"${DECL_UNSET[@]}"})" \
            "$(_count_elems ${EXP_UNSET[@]+"${EXP_UNSET[@]}"})" \
            "$(_count_elems ${ARR_DECL_UNSET[@]+"${ARR_DECL_UNSET[@]}"})"

        RESTIC_ARGS_EMPTY=()
        restic-fleet::common::require-array RESTIC_ARGS_EMPTY
        printf "empty=%s\n" "$(_count_elems ${RESTIC_ARGS_EMPTY[@]+"${RESTIC_ARGS_EMPTY[@]}"})"

        RESTIC_ARGS_BACKUP=(
            "--exclude-file=/Users/alice/My Excludes.txt"
            "/Users/alice/My Documents"
            "--exclude=*.tmp"
            ""
        )
        restic-fleet::common::require-array RESTIC_ARGS_BACKUP
        _copied=(${RESTIC_ARGS_BACKUP[@]+"${RESTIC_ARGS_BACKUP[@]}"})
        printf "len=%d\n" "${#_copied[@]}"
        for _item in "${_copied[@]}"; do
            printf "[%s]\n" "${_item}"
        done

        SPARSE_ARGS=([2]="first item" [5]="second item")
        declare -ar RO_ARGS=("/srv/my data")
        shopt -s nocasematch
        restic-fleet::common::require-array SPARSE_ARGS
        restic-fleet::common::require-array RO_ARGS
        _sparse_copied=(${SPARSE_ARGS[@]+"${SPARSE_ARGS[@]}"})
        printf "sparse=%d:%s|%s\n" "${#_sparse_copied[@]}" "${_sparse_copied[0]}" "${_sparse_copied[1]}"
        printf "ro=%d:%s\n" "${#RO_ARGS[@]}" "${RO_ARGS[0]}"
    ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
unset=0
decl=0|0|0
empty=0
len=4
[--exclude-file=/Users/alice/My Excludes.txt]
[/Users/alice/My Documents]
[--exclude=*.tmp]
[]
sparse=2:first item|second item
ro=1:/srv/my data
EOF
}

@test "common-config: Verify require_array unsets empty scalar and rejects non-empty strings or associative arrays" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _count_elems() { printf "%d" "$#"; }

        RESTIC_ARGS_CHECK=""
        export RESTIC_ARGS_PRUNE_CMD=""
        restic-fleet::common::require-array RESTIC_ARGS_CHECK
        restic-fleet::common::require-array RESTIC_ARGS_PRUNE_CMD
        printf "check=%s:%s\n" \
            "${RESTIC_ARGS_CHECK+set}" "$(_count_elems ${RESTIC_ARGS_CHECK[@]+"${RESTIC_ARGS_CHECK[@]}"})"
        printf "prune=%s:%s\n" \
            "${RESTIC_ARGS_PRUNE_CMD+set}" "$(_count_elems ${RESTIC_ARGS_PRUNE_CMD[@]+"${RESTIC_ARGS_PRUNE_CMD[@]}"})"
    ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert_output $'check=:0\nprune=:0'

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        RESTIC_ARGS_BACKUP="--verbose /Users/alice/My Documents"
        restic-fleet::common::require-array RESTIC_ARGS_BACKUP
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "RESTIC_ARGS_BACKUP"
    assert_stderr --partial "RESTIC_ARGS_BACKUP=("

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        RESTIC_ARGS_COPY="   "
        restic-fleet::common::require-array RESTIC_ARGS_COPY
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "RESTIC_ARGS_COPY=("

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        readonly RO_EMPTY=""
        restic-fleet::common::require-array RO_EMPTY
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "RO_EMPTY"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        declare -A ASSOC_ARGS=([target]="/Users/alice/My Documents")
        restic-fleet::common::require-array ASSOC_ARGS
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "ASSOC_ARGS=("

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        declare -A ASSOC_EMPTY=()
        restic-fleet::common::require-array ASSOC_EMPTY
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "ASSOC_EMPTY=("

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        declare -A ASSOC_ZERO=([0]="")
        shopt -s nocasematch
        restic-fleet::common::require-array ASSOC_ZERO
    ' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial "ASSOC_ZERO=("

    run --separate-stderr "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::common::require-array' \
        _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    local _bad_name
    for _bad_name in "" "1BAD" "ARR[0]" "-v"; do
        run --separate-stderr "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::common::require-array "$2"' _ "${COMMON_LIB}" "${_bad_name}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::require-array "GOOD_ARR" "EXTRA"' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "common-config: Verify world-writable env file or parent dir is rejected" {
    local _safe_dir="${BATS_TEST_TMPDIR}/perm-safe"
    local _ww_dir="${BATS_TEST_TMPDIR}/perm-ww-dir"
    local _sticky_dir="${BATS_TEST_TMPDIR}/perm-sticky-dir"
    local _marker="${BATS_TEST_TMPDIR}/perm-evil.ran"
    local _conf_marker="${BATS_TEST_TMPDIR}/perm-conf-evil.ran"
    mkdir -p "${_safe_dir}" "${_ww_dir}" "${_sticky_dir}"
    chmod 0700 "${_safe_dir}"
    chmod 0777 "${_ww_dir}"
    chmod 1777 "${_sticky_dir}"

    # 1. Invalid arguments and missing files fail closed
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "" secret' _ "${COMMON_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2" bogus' \
        _ "${COMMON_LIB}" "${_safe_dir}/missing.env"
    assert_failure
    assert_stderr --partial "ERROR:"

    cat >"${_safe_dir}/.env.restic.primary" <<EOF
printf 'EVIL\n' >"${_marker}"
RESTIC_REPOSITORY="s3:https://example.com/primary"
RESTIC_PASSWORD="synthetic-password"
EOF
    chmod 0600 "${_safe_dir}/.env.restic.primary"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2" secret extra' \
        _ "${COMMON_LIB}" "${_safe_dir}/.env.restic.primary"
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2" secret' \
        _ "${COMMON_LIB}" "${_safe_dir}/does-not-exist.env"
    assert_failure
    assert_stderr --partial "ERROR:"

    # 2. World-writable env file (0666 and 0602) is rejected before sourcing
    cat >"${_safe_dir}/.conf.backup.srv" <<EOF
printf 'CONF_EVIL\n' >"${_conf_marker}"
RESTIC_ARGS_BACKUP=(--host myhost /srv/app)
EOF
    chmod 0644 "${_safe_dir}/.conf.backup.srv"

    local _mode
    for _mode in 0666 0602; do
        rm -f "${_marker}" "${_conf_marker}"
        chmod "${_mode}" "${_safe_dir}/.env.restic.primary"
        run --separate-stderr "${BASH}" -euo pipefail -c \
            'source "$1"; _config::init backup --config-dir "$2" --instance "srv-primary"' \
            _ "${CONFIG_LIB}" "${_safe_dir}"
        assert_failure
        assert_stderr --partial "ERROR:"
        assert_path_absent "${_marker}"
        assert_path_absent "${_conf_marker}"
    done
    chmod 0600 "${_safe_dir}/.env.restic.primary"

    # 3. World-writable .conf.backup.* code file is rejected before sourcing
    rm -f "${_conf_marker}"
    chmod 0666 "${_safe_dir}/.conf.backup.srv"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; _config::init backup --config-dir "$2" --instance "srv-primary"' \
        _ "${CONFIG_LIB}" "${_safe_dir}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_path_absent "${_conf_marker}"
    chmod 0644 "${_safe_dir}/.conf.backup.srv"

    # 4. World-writable parent directory (0777 and 1777 sticky) is rejected before sourcing
    local _bad_dir
    for _bad_dir in "${_ww_dir}" "${_sticky_dir}"; do
        rm -f "${_marker}"
        cat >"${_bad_dir}/.env.restic.primary" <<EOF
printf 'DIR_EVIL\n' >"${_marker}"
RESTIC_REPOSITORY="s3:https://example.com/primary"
EOF
        chmod 0600 "${_bad_dir}/.env.restic.primary"
        run --separate-stderr "${BASH}" -euo pipefail -c \
            'source "$1"; restic-fleet::common::source-env-file "$2"' \
            _ "${COMMON_LIB}" "${_bad_dir}/.env.restic.primary"
        assert_failure
        assert_stderr --partial "ERROR:"
        assert_path_absent "${_marker}"
    done

    # 5. World-writable RESTIC_FLEET_FROM_ENV_FILE in copy mode and REPO_MQTT_ENV_FILE are rejected
    cat >"${_safe_dir}/.env.restic.from-ww" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/from"
RESTIC_PASSWORD="synthetic-from-password"
EOF
    chmod 0666 "${_safe_dir}/.env.restic.from-ww"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init copy \
            --env-file "$2/.env.restic.primary" \
            --from-env-file "$2/.env.restic.from-ww"
    ' _ "${CONFIG_LIB}" "${_safe_dir}"
    assert_failure
    assert_stderr --partial "ERROR:"

    rm -f "${_marker}"
    cat >"${_safe_dir}/.env.mqtt.ww" <<EOF
printf 'MQTT_EVIL\n' >"${_marker}"
MQTT_HOST="mqtt.example.com"
EOF
    chmod 0666 "${_safe_dir}/.env.mqtt.ww"
    run --separate-stderr env -u MQTT_ENABLED -u MQTT_ENV_FILE \
        REPO_MQTT_ENABLED="true" REPO_MQTT_ENV_FILE="${_safe_dir}/.env.mqtt.ww" \
        "${BASH}" -euo pipefail -c 'source "$1"; _mqtt::load_env' _ "${MQTT_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_path_absent "${_marker}"

    # 6. Symlink to a world-writable target and bare leading-dash world-writable filename fail closed
    ln -s "${_safe_dir}/.env.mqtt.ww" "${_safe_dir}/link-to-ww.env"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2" secret' \
        _ "${COMMON_LIB}" "${_safe_dir}/link-to-ww.env"
    assert_failure
    assert_stderr --partial "ERROR:"

    cp "${_safe_dir}/.env.mqtt.ww" "${_safe_dir}/-dash-ww.env"
    chmod 0666 "${_safe_dir}/-dash-ww.env"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; cd "$2"; restic-fleet::common::check-file-perms "-dash-ww.env" secret' \
        _ "${COMMON_LIB}" "${_safe_dir}"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "common-config: Verify group-writable file warns" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/perm-gw"
    local _gw_dir="${BATS_TEST_TMPDIR}/perm-gw-dir"
    mkdir -p "${_cfg_dir}" "${_gw_dir}"
    chmod 0755 "${_cfg_dir}"
    chmod 0775 "${_gw_dir}"

    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/primary"
RESTIC_PASSWORD="synthetic-password"
EOF
    cat >"${_cfg_dir}/.conf.backup.srv" <<'EOF'
RESTIC_ARGS_BACKUP=(--host myhost /srv/app)
EOF

    # 1. Group-writable secret file (0660) warns and succeeds
    chmod 0660 "${_cfg_dir}/.env.restic.primary"
    chmod 0644 "${_cfg_dir}/.conf.backup.srv"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::common::source-env-file "$2/.env.restic.primary"
        printf "%s\n" "${RESTIC_REPOSITORY}"
    ' _ "${COMMON_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "s3:https://example.com/primary"
    assert_stderr --partial "Warning:"

    # 2. Group-writable code file (0664) warns and succeeds
    chmod 0600 "${_cfg_dir}/.env.restic.primary"
    chmod 0664 "${_cfg_dir}/.conf.backup.srv"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init backup --config-dir "$2" --instance "srv-primary"
        printf "%s\n" "${RESTIC_ARGS_BACKUP[*]}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "--host myhost /srv/app"
    assert_stderr --partial "Warning:"

    # 3. Group-writable parent directory (0775, e.g. Fedora umask 0002) warns and never fails
    cp "${_cfg_dir}/.env.restic.primary" "${_gw_dir}/.env.restic.primary"
    chmod 0600 "${_gw_dir}/.env.restic.primary"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::common::source-env-file "$2/.env.restic.primary"
        printf "%s\n" "${RESTIC_REPOSITORY}"
    ' _ "${COMMON_LIB}" "${_gw_dir}"
    assert_success
    assert_output "s3:https://example.com/primary"
    assert_stderr --partial "Warning:"
}

@test "common-config: Verify 0600 file passes silently" {
    local _dir_700="${BATS_TEST_TMPDIR}/perm-700"
    local _dir_755="${BATS_TEST_TMPDIR}/perm-755"
    mkdir -p "${_dir_700}" "${_dir_755}"
    chmod 0700 "${_dir_700}"
    chmod 0755 "${_dir_755}"

    local _dir
    for _dir in "${_dir_700}" "${_dir_755}"; do
        cat >"${_dir}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/primary"
RESTIC_PASSWORD="synthetic-password"
EOF
        cat >"${_dir}/.env.restic.secondary" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/secondary"
RESTIC_PASSWORD="synthetic-secondary-password"
EOF
        cat >"${_dir}/.conf.backup.srv" <<'EOF'
RESTIC_ARGS_BACKUP=(--host myhost /srv/app)
EOF
        chmod 0600 "${_dir}/.env.restic.primary" "${_dir}/.env.restic.secondary"
        chmod 0644 "${_dir}/.conf.backup.srv"

        run --separate-stderr "${BASH}" -euo pipefail -c '
            source "$1"
            declare -F restic-fleet::common::check-file-perms >/dev/null
            _config::init backup --config-dir "$2" --instance "srv-primary"
            _config::init copy \
                --env-file "$2/.env.restic.secondary" \
                --from-env-file "$2/.env.restic.primary"
            printf "OK\n"
        ' _ "${CONFIG_LIB}" "${_dir}"
        assert_success
        assert_output "OK"
        refute_stderr
    done

    # Leading-dash 0600 bare filename passes silently
    cp "${_dir_700}/.env.restic.primary" "${_dir_700}/-safe.env"
    chmod 0600 "${_dir_700}/-safe.env"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; cd "$2"; restic-fleet::common::check-file-perms "-safe.env" secret' \
        _ "${COMMON_LIB}" "${_dir_700}"
    assert_success
    refute_stderr
}

@test "common-config: Verify 0640 and 0604 secret files both warn" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/perm-readable"
    mkdir -p "${_cfg_dir}"
    chmod 0755 "${_cfg_dir}"

    cat >"${_cfg_dir}/.env.restic.primary" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/primary"
RESTIC_PASSWORD="synthetic-password"
EOF
    cat >"${_cfg_dir}/.env.restic.dest" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/dest"
RESTIC_PASSWORD="synthetic-dest-password"
EOF
    chmod 0600 "${_cfg_dir}/.env.restic.dest"

    local _mode
    for _mode in 0640 0604 0644; do
        chmod "${_mode}" "${_cfg_dir}/.env.restic.primary"
        run --separate-stderr "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::source-env-file "$2/.env.restic.primary"
            printf "%s:%s\n" "$3" "${RESTIC_REPOSITORY}"
        ' _ "${COMMON_LIB}" "${_cfg_dir}" "${_mode}"
        assert_success
        assert_output "${_mode}:s3:https://example.com/primary"
        assert_stderr --partial "Warning:"
    done

    # Copy source file (--from-env-file) with 0640 also warns without failing
    chmod 0640 "${_cfg_dir}/.env.restic.primary"
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init copy \
            --env-file "$2/.env.restic.dest" \
            --from-env-file "$2/.env.restic.primary"
        printf "%s\n" "${RESTIC_FLEET_FROM_ENV_NAME}"
    ' _ "${CONFIG_LIB}" "${_cfg_dir}"
    assert_success
    assert_output "primary"
    assert_stderr --partial "Warning:"
}

@test "common-config: Verify symlink to 0600 file passes" {
    local _store_dir="${BATS_TEST_TMPDIR}/dotfiles-store"
    local _cfg_dir="${BATS_TEST_TMPDIR}/symlink-cfg"
    local _dir_link="${BATS_TEST_TMPDIR}/symlink-dir-alias"
    mkdir -p "${_store_dir}" "${_cfg_dir}"
    chmod 0700 "${_store_dir}"
    chmod 0755 "${_cfg_dir}"

    cat >"${_store_dir}/primary.secret" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/primary"
RESTIC_PASSWORD="synthetic-password"
EOF
    chmod 0600 "${_store_dir}/primary.secret"

    cat >"${_store_dir}/srv.conf" <<'EOF'
RESTIC_ARGS_BACKUP=(--host myhost /srv/app)
EOF
    chmod 0644 "${_store_dir}/srv.conf"

    ln -s "${_store_dir}/primary.secret" "${_cfg_dir}/.env.restic.primary"
    ln -s "${_store_dir}/srv.conf" "${_cfg_dir}/.conf.backup.srv"
    ln -s "${_cfg_dir}" "${_dir_link}"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::init backup --config-dir "$2" --instance "srv-primary"
        printf "%s|%s\n" "${RESTIC_REPOSITORY}" "${RESTIC_ARGS_BACKUP[*]}"
    ' _ "${CONFIG_LIB}" "${_dir_link}"
    assert_success
    assert_output "s3:https://example.com/primary|--host myhost /srv/app"
    refute_stderr

    # Symlink to a 0640 secret file inspects the target mode and warns
    chmod 0640 "${_store_dir}/primary.secret"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2/.env.restic.primary" secret' \
        _ "${COMMON_LIB}" "${_cfg_dir}"
    assert_success
    assert_stderr --partial "Warning:"
}

@test "common-config: Verify check_file_perms rejects foreign owners and untrusted symlink target parent dirs" {
    local _safe_dir="${BATS_TEST_TMPDIR}/sec02-safe"
    local _ww_dir="${BATS_TEST_TMPDIR}/sec02-ww"
    local _gw_dir="${BATS_TEST_TMPDIR}/sec02-gw"
    local _mock_bin="${BATS_TEST_TMPDIR}/sec02-bin"
    mkdir -p "${_safe_dir}" "${_ww_dir}" "${_gw_dir}" "${_mock_bin}"
    chmod 0700 "${_safe_dir}"
    chmod 0777 "${_ww_dir}"
    chmod 0775 "${_gw_dir}"

    cat >"${_safe_dir}/safe.env" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/safe"
EOF
    chmod 0600 "${_safe_dir}/safe.env"

    cat >"${_ww_dir}/target.env" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/target"
EOF
    chmod 0600 "${_ww_dir}/target.env"

    cat >"${_gw_dir}/gw-target.env" <<'EOF'
RESTIC_REPOSITORY="s3:https://example.com/gw-target"
EOF
    chmod 0600 "${_gw_dir}/gw-target.env"

    ln -s "${_ww_dir}/target.env" "${_safe_dir}/link-to-ww-dir.env"
    ln -s "${_gw_dir}/gw-target.env" "${_safe_dir}/link-to-gw-dir.env"

    # 1. Symlink in 0700 dir pointing to a 0600 file inside a 0777 dir is rejected
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2" secret' \
        _ "${COMMON_LIB}" "${_safe_dir}/link-to-ww-dir.env"
    assert_failure
    assert_stderr --partial "ERROR:"

    # 2. Files and resolved symlink targets/parents not owned by id -u or 0 are rejected
    cat >"${_mock_bin}/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then
    printf '99999\n'
    exit 0
fi
exec /usr/bin/id "$@"
EOF
    chmod 0755 "${_mock_bin}/id"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2" secret' \
        _ "${COMMON_LIB}" "${_safe_dir}/safe.env"
    assert_failure
    assert_stderr --partial "owner"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::common::check-file-perms "$2" secret' \
        _ "${COMMON_LIB}" "${_safe_dir}/link-to-gw-dir.env"
    assert_failure
    assert_stderr --partial "owner"

    # 3. _copy::source_from_env_isolated re-checks binary and permissions immediately before sourcing
    local _evil_marker="${BATS_TEST_TMPDIR}/sec02-copy-evil.ran"
    local _ww_src="${_safe_dir}/.env.restic.ww-src"
    cat >"${_ww_src}" <<EOF
printf 'EVIL\n' >"${_evil_marker}"
RESTIC_REPOSITORY="s3:https://example.com/evil"
EOF
    chmod 0666 "${_ww_src}"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; (_copy::source_from_env_isolated "$2" "ww-src" "$3")' \
        _ "${CONFIG_LIB}" "${_ww_src}" "${_safe_dir}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_path_absent "${_evil_marker}"

    local _bin_src="${_safe_dir}/.env.restic.bin-src"
    printf 'RESTIC_REPOSITORY="s3:https://example.com/bin"\n\000' >"${_bin_src}"
    chmod 0600 "${_bin_src}"
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; (_copy::source_from_env_isolated "$2" "bin-src" "$3")' \
        _ "${CONFIG_LIB}" "${_bin_src}" "${_safe_dir}"
    assert_failure
    assert_stderr --partial "binary"
}

@test "common-config: Verify source_env_file keeps MQTT_PASSWORD in-process only" {
    local _cfg_dir="${BATS_TEST_TMPDIR}/mqtt-unexport"
    mkdir -p "${_cfg_dir}"
    chmod 0700 "${_cfg_dir}"

    cat >"${_cfg_dir}/.env.mqtt" <<'EOF'
MQTT_HOST="broker.example.org"
MQTT_PASSWORD="shared-broker-secret"
EOF
    cat >"${_cfg_dir}/.env.restic.primary" <<EOF
RESTIC_REPOSITORY="s3:https://example.com/primary"
RESTIC_PASSWORD="target-repo-secret"
REPO_MQTT_ENABLED="true"
REPO_MQTT_ENV_FILE="${_cfg_dir}/.env.mqtt"
MQTT_PASSWORD="repo-broker-secret"
EOF
    chmod 0600 "${_cfg_dir}/.env.mqtt" "${_cfg_dir}/.env.restic.primary"

    run --separate-stderr env -u MQTT_ENABLED -u MQTT_ENV_FILE MQTT_PASSWORD="pre-exported-secret" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::source-env-file "$2/.env.restic.primary"
            _child1="$("$3" -c '\''printf "%s|%s|%s" \
                "${RESTIC_REPOSITORY:-}" "${RESTIC_PASSWORD:-}" "${MQTT_PASSWORD+set}"'\'')"
            printf "REPO=%s||%s\n" "${MQTT_PASSWORD}" "${_child1}"

            source "$4"
            _mqtt::load_env
            _child2="$("$3" -c '\''printf "%s|%s" "${MQTT_HOST:-}" "${MQTT_PASSWORD+set}"'\'')"
            printf "SHARED=%s||%s\n" "${MQTT_PASSWORD}" "${_child2}"
        ' _ "${COMMON_LIB}" "${_cfg_dir}" "${BASH}" "${MQTT_LIB}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
REPO=repo-broker-secret||s3:https://example.com/primary|target-repo-secret|
SHARED=shared-broker-secret||broker.example.org|
EOF
}

@test "common-config: Verify report_job_exit handles exit 0, SIGTERM Idle rollback, and fail vs skip exit 11" {
    local _mock_dir="${BATS_TEST_TMPDIR}/exit-policy-mocks"
    local _notify_hook="${BATS_TEST_TMPDIR}/notify-exit-policy.sh"
    mock_init "${_mock_dir}"
    mock_install_all
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    local _mqtt_lib="${REPO_ROOT}/src/lib/extensions/mqtt.sh"
    local _notify_lib="${REPO_ROOT}/src/lib/extensions/notify.sh"
    local _lock_lib="${REPO_ROOT}/src/bin/restic-fleet"

    local _bkp_topic="homeassistant/device/restic-backup-myhost-srv-primary/state"
    local _chk_topic="homeassistant/device/restic-repo-primary/check_state"
    local _prn_topic="homeassistant/device/restic-repo-primary/prune_state"

    # 1. Exit 0 is a silent no-op even when MQTT, lock_acquired, and state_running are active
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_BACKUP_STATE_TOPIC="${_bkp_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"; source "$4"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Backup: srv/primary@myhost" "Backup" fail 0 \
                --signal "" \
                --command backup \
                --scope backup \
                --lock-acquired 1 \
                --state-running 1
        ' _ "${COMMON_LIB}" "${_lock_lib}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    refute_output
    refute_stderr
    assert_equal "$(mock_mqtt_count)" "0"
    assert_equal "$(cat "${MOCK_LOG}")" ""

    # 2. Graceful SIGTERM stop with --state-running 1 logs warning, reverts state to Idle, and notifies warn
    mock_reset_logs
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_BACKUP_STATE_TOPIC="${_bkp_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Backup: srv/primary@myhost" "Backup" fail 143 \
                --command backup \
                --scope backup \
                --lock-acquired 1 \
                --state-running 1
        ' _ "${COMMON_LIB}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    assert_stderr "Warning: Backup stopped for Restic Backup: srv/primary@myhost (SIGTERM, exit 143)."
    assert_equal "$(mock_mqtt_count)" "1"
    assert_equal "$(mock_mqtt_topic 1)" "${_bkp_topic}"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_payload 1)" '{"state":"Idle"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_EXEC:[warn][Restic Backup: srv/primary@myhost][Backup stopped (SIGTERM, exit 143).]"

    # 3. Graceful SIGTERM stop via --signal TERM with --state-running 0 warns without publishing MQTT Idle
    mock_reset_logs
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_REPO_CHECK_STATE_TOPIC="${_chk_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"; source "$4"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Check: primary@myhost" "Repository check" skip 1 \
                --signal "TERM" \
                --command check \
                --scope repo_check \
                --lock-acquired 1 \
                --state-running 0
        ' _ "${COMMON_LIB}" "${_lock_lib}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    assert_stderr "Warning: Repository check stopped for Restic Check: primary@myhost (SIGTERM, exit 1)."
    assert_equal "$(mock_mqtt_count)" "0"
    run cat "${MOCK_LOG}"
    assert_output "NOTIFY_EXEC:[warn][Restic Check: primary@myhost][Repository check stopped (SIGTERM, exit 1).]"

    # 4. Exit 143 with --signal INT is treated as Failure/err, not graceful SIGTERM
    mock_reset_logs
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_BACKUP_STATE_TOPIC="${_bkp_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"; source "$4"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Backup: srv/primary@myhost" "Backup" fail 143 \
                --signal "INT" \
                --command backup \
                --scope backup \
                --lock-acquired 1 \
                --state-running 1
        ' _ "${COMMON_LIB}" "${_lock_lib}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_count)" "1"
    assert_equal "$(mock_mqtt_payload 1)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_EXEC:[err][Restic Backup: srv/primary@myhost][Backup failed (exit 143).]"

    # 5. Exit 11 with "fail" policy publishes Failure (when lock_acquired=1) and notifies err
    mock_reset_logs
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_BACKUP_STATE_TOPIC="${_bkp_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Backup: srv/primary@myhost" "Backup" fail 11 \
                --command backup \
                --scope backup \
                --lock-acquired 1
        ' _ "${COMMON_LIB}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_count)" "1"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_payload 1)" '{"state":"Failure"}'
    local _exp_fail_11="NOTIFY_EXEC:[err][Restic Backup: srv/primary@myhost]"
    _exp_fail_11+="[Backup failed: repository lock held by another host (exit 11).]"
    run cat "${MOCK_LOG}"
    assert_output --partial "${_exp_fail_11}"

    # 6. Exit 11 with "skip" policy publishes Skipped (only when lock_acquired=1) and notifies warn
    mock_reset_logs
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_REPO_PRUNE_STATE_TOPIC="${_prn_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Prune: primary@myhost" "Repository prune" skip 11 \
                --command prune \
                --scope repo_prune \
                --lock-acquired 1
            _common::report_job_exit \
                "Restic Prune: primary@myhost" "Repository prune" skip 11 \
                --command prune \
                --scope repo_prune \
                --lock-acquired 0
        ' _ "${COMMON_LIB}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_count)" "1"
    assert_equal "$(mock_mqtt_topic 1)" "${_prn_topic}"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_payload 1)" '{"state":"Skipped"}'
    local _skip_warns
    _skip_warns="$(grep -c '^NOTIFY_EXEC:\[warn\]\[Restic Prune: primary@myhost\]' "${MOCK_LOG}" || true)"
    assert_equal "${_skip_warns}" "2"
    run cat "${MOCK_LOG}"
    assert_output --partial "Repository prune skipped: repository lock held by another host (exit 11)."
}

@test "common-config: Verify report_job_exit honors lock_acquired, reason override, broker errors, and arg checks" {
    local _mock_dir="${BATS_TEST_TMPDIR}/exit-reason-mocks"
    local _notify_hook="${BATS_TEST_TMPDIR}/notify-exit-reason.sh"
    mock_init "${_mock_dir}"
    mock_install_all
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    local _mqtt_lib="${REPO_ROOT}/src/lib/extensions/mqtt.sh"
    local _notify_lib="${REPO_ROOT}/src/lib/extensions/notify.sh"
    local _bkp_topic="homeassistant/device/restic-backup-myhost-srv-primary/state"
    local _chk_topic="homeassistant/device/restic-repo-primary/check_state"
    local _prn_topic="homeassistant/device/restic-repo-primary/prune_state"

    # 1. Generic failure honors lock_acquired (0 skips MQTT, 1 publishes Failure) and formats "<action> failed"
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_REPO_PRUNE_STATE_TOPIC="${_prn_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Prune: primary@myhost" "Repository prune" skip 7 \
                --command prune \
                --scope repo_prune \
                --lock-acquired 0 \
                --reason ""
            _common::report_job_exit \
                "Restic Prune: primary@myhost" "Repository prune" skip 7 \
                --command prune \
                --scope repo_prune \
                --lock-acquired 1
        ' _ "${COMMON_LIB}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_count)" "1"
    assert_equal "$(mock_mqtt_payload 1)" '{"state":"Failure"}'
    local _err_count
    _err_count="$(grep -c 'Repository prune failed (exit 7)\.' "${MOCK_LOG}" || true)"
    assert_equal "${_err_count}" "2"

    # 2. Custom --reason overrides the failure text while keeping "(exit <code>)." and MQTT Failure state
    mock_reset_logs
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_REPO_CHECK_STATE_TOPIC="${_chk_topic}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Copy: src->dst@myhost" "Repository copy" fail 9 \
                --command copy \
                --scope "" \
                --reason "Post-upload verification failed"
            _common::report_job_exit \
                "Restic Check: primary@myhost" "Repository check" skip 1 \
                --command check \
                --scope repo_check \
                --lock-acquired 1 \
                --reason "Repository check reported 2 error(s)"
        ' _ "${COMMON_LIB}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_count)" "1"
    assert_equal "$(mock_mqtt_topic 1)" "${_chk_topic}"
    assert_equal "$(mock_mqtt_payload 1)" '{"state":"Failure"}'
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Copy: src->dst@myhost][Post-upload verification failed (exit 9).]"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Check: primary@myhost][Repository check reported 2 error(s) (exit 1).]"

    # 3. MQTT broker errors during exit reporting are swallowed so notifications still fire
    mock_reset_logs
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_BACKUP_STATE_TOPIC="${_bkp_topic}" \
        MOCK_MOSQUITTO_PUB_EXIT=5 \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Backup: srv/primary@myhost" "Backup" fail 4 \
                --command backup \
                --scope backup \
                --lock-acquired 1
        ' _ "${COMMON_LIB}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    run cat "${MOCK_LOG}"
    assert_output --partial "NOTIFY_EXEC:[err][Restic Backup: srv/primary@myhost][Backup failed (exit 4).]"

    # 4. Missing required args, invalid policy, invalid boolean flags, or unknown options fail closed
    local _bad_case
    for _bad_case in \
        '_common::report_job_exit "Label" "Backup" fail' \
        '_common::report_job_exit "" "Backup" fail 1' \
        '_common::report_job_exit "Label" "" fail 1' \
        '_common::report_job_exit "Label" "Backup" bogus 11' \
        '_common::report_job_exit "Label" "Backup" fail 1 --lock-acquired 2' \
        '_common::report_job_exit "Label" "Backup" fail 1 --state-running yes' \
        '_common::report_job_exit "Label" "Backup" fail 1 --signal' \
        '_common::report_job_exit "Label" "Backup" fail 1 --command' \
        '_common::report_job_exit "Label" "Backup" fail 1 --scope' \
        '_common::report_job_exit "Label" "Backup" fail 1 --reason' \
        '_common::report_job_exit "Label" "Backup" fail 0 --unknown'; do
        run --separate-stderr "${BASH}" -euo pipefail -c \
            "source \"\$1\"; ${_bad_case}" _ "${COMMON_LIB}"
        assert_failure 1
        assert_stderr --partial "ERROR:"
    done
}

@test "common-config: Regression: report_job_exit prioritizes --reason over exit 11 lock-contention policy" {
    local _mock_dir="${BATS_TEST_TMPDIR}/exit11-reason-mocks"
    local _notify_hook="${BATS_TEST_TMPDIR}/notify-exit11-reason.sh"
    mock_init "${_mock_dir}"
    mock_install_all
    write_exec "${_notify_hook}" <<EOF
#!${BASH}
printf 'NOTIFY_EXEC:[%s][%s][%s]\n' "\$1" "\$2" "\$3" >>"${MOCK_LOG}"
EOF

    local _mqtt_lib="${REPO_ROOT}/src/lib/extensions/mqtt.sh"
    local _notify_lib="${REPO_ROOT}/src/lib/extensions/notify.sh"
    local _prn_topic="homeassistant/device/restic-repo-primary/prune_state"

    # 1. "skip" policy with exit 11 and non-empty --reason publishes Failure (not Skipped) and fires err alerts
    run --separate-stderr env -u MQTT_ENABLED -u NOTIFY_BACKENDS -u NOTIFY_MQTT_TOPIC -u NOTIFY_MQTT_SEVERITIES \
        -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_MQTT_ENABLED="true" \
        HASS_REPO_PRUNE_STATE_TOPIC="${_prn_topic}" \
        REPO_NOTIFY_BACKENDS="synology mqtt exec" \
        REPO_NOTIFY_MQTT_TOPIC="alerts/restic" \
        REPO_NOTIFY_MQTT_SEVERITIES="err" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"; source "$3"
            restic-fleet::mqtt::init
            _common::report_job_exit \
                "Restic Prune: primary@myhost" "Repository prune" skip 11 \
                --command prune \
                --scope repo_prune \
                --lock-acquired 1 \
                --reason "Post-upload verification failed"
        ' _ "${COMMON_LIB}" "${_mqtt_lib}" "${_notify_lib}"
    assert_success
    refute_stderr
    assert_equal "$(mock_mqtt_count)" "2"
    assert_equal "$(mock_mqtt_topic 1)" "${_prn_topic}"
    assert_equal "$(mock_mqtt_retain 1)" "1"
    assert_equal "$(mock_mqtt_payload 1)" '{"state":"Failure"}'
    assert_equal "$(mock_mqtt_topic 2)" "alerts/restic"
    assert_equal "$(mock_mqtt_retain 2)" "0"
    assert_equal "$(mock_mqtt_payload 2)" \
        '{"title":"Restic Prune: primary@myhost","message":"Post-upload verification failed (exit 11)."}'
    run cat "${MOCK_LOG}"
    assert_output --partial "SYNOLOGSET1:[sys][err]"
    assert_output --partial "SYNONOTIFY:[DSMSupportFormCustomFailure]"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Prune: primary@myhost][Post-upload verification failed (exit 11).]"

    # 2. "fail" policy with exit 11 and non-empty --reason preserves --reason instead of lock-contention copy text
    mock_reset_logs
    run --separate-stderr env -u NOTIFY_BACKENDS -u NOTIFY_CMD \
        PATH="${MOCK_BIN}:${PATH}" \
        REPO_NOTIFY_BACKENDS="exec" \
        REPO_NOTIFY_CMD="${_notify_hook}" \
        "${BASH}" -euo pipefail -c '
            source "$1"; source "$2"
            _common::report_job_exit \
                "Restic Copy: src->dst@myhost" "Repository copy" fail 11 \
                --lock-acquired 1 \
                --reason "Repository stats refresh failed"
        ' _ "${COMMON_LIB}" "${_notify_lib}"
    assert_success
    refute_stderr
    run cat "${MOCK_LOG}"
    assert_output --partial \
        "NOTIFY_EXEC:[err][Restic Copy: src->dst@myhost][Repository stats refresh failed (exit 11).]"
    refute_output --partial "repository lock held by another host"
}

@test "common-config: Regression: assert_not_binary handles bare leading-hyphen filenames without failing open" {
    local _work="${BATS_TEST_TMPDIR}/dash-decrypt"
    mkdir -p "${_work}"
    chmod 0700 "${_work}"

    printf 'RESTIC_REPOSITORY="s3:https://example.com/plain"\n' >"${_work}/-plain.env"
    chmod 0600 "${_work}/-plain.env"
    write_git_crypt_file "${_work}/-encrypted.env"
    chmod 0600 "${_work}/-encrypted.env"

    # 1. Bare leading-hyphen plaintext file passes silently without option errors
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        cd "$2"
        restic-fleet::common::assert-not-binary "-plain.env"
    ' _ "${COMMON_LIB}" "${_work}"
    assert_success
    refute_output
    refute_stderr

    # 2. Bare leading-hyphen binary file fails closed instead of failing open
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        cd "$2"
        restic-fleet::common::assert-not-binary "-encrypted.env"
    ' _ "${COMMON_LIB}" "${_work}"
    assert_failure 1
    assert_stderr --partial "binary"

    # 3. config::init copy rejects a bare leading-hyphen binary --from-env-file
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        cd "$2"
        _config::init copy --env-file "-plain.env" --from-env-file "-encrypted.env"
    ' _ "${CONFIG_LIB}" "${_work}"
    assert_failure 1
    assert_stderr --partial "binary"
}

@test "common-config: Regression: rotate_logs handles leading-zero byte and generation limits in base 10" {
    local _log_dir="${BATS_TEST_TMPDIR}/octal-logs"
    mkdir -p "${_log_dir}"
    printf 'hi' >"${_log_dir}/small.log"

    run --separate-stderr env \
        RESTIC_FLEET_LOG_DIR="${_log_dir}" \
        RESTIC_FLEET_LOG_MAX_BYTES="08" \
        RESTIC_FLEET_LOG_MAX_GENERATIONS="08" \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert_equal "$(wc -c <"${_log_dir}/small.log" | tr -d ' ')" "2"

    printf '01234567890123456789\n' >"${_log_dir}/big.log"
    printf 'old' | gzip -c >"${_log_dir}/big.log.1.gz"
    run --separate-stderr env \
        RESTIC_FLEET_LOG_DIR="${_log_dir}" \
        RESTIC_FLEET_LOG_MAX_BYTES="08" \
        RESTIC_FLEET_LOG_MAX_GENERATIONS="08" \
        "${BASH}" -euo pipefail -c 'source "$1"; _common::rotate_logs' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
    assert [ -f "${_log_dir}/big.log.1.gz" ]
    assert [ -f "${_log_dir}/big.log.2.gz" ]
    assert_equal "$(wc -c <"${_log_dir}/big.log" | tr -d ' ')" "0"
}

@test "common-config: Regression: source_env_file unexports pre-existing MQTT_PASSWORD before sourcing" {
    local _env_file="${BATS_TEST_TMPDIR}/.env.restic.probe"
    cat >"${_env_file}" <<'EOF'
_seen_during_source="$(env | awk -F= '$1 == "MQTT_PASSWORD" { print $2 }')"
printf 'SEEN=%s\n' "${_seen_during_source}"
EOF
    chmod 0600 "${_env_file}"

    run --separate-stderr env \
        MQTT_PASSWORD="preexported-secret" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::common::source-env-file "$2"' \
        _ "${COMMON_LIB}" "${_env_file}"
    assert_success
    refute_stderr
    assert_output "SEEN="
}

@test "common-config: Verify restic-fleet::common::dir-not-world-writable checks dirs and symlinks safely" {
    local _safe_dir="${BATS_TEST_TMPDIR}/safe-dir"
    local _ww_dir="${BATS_TEST_TMPDIR}/ww-dir"
    local _link_safe="${BATS_TEST_TMPDIR}/link-safe"
    local _link_ww="${BATS_TEST_TMPDIR}/link-ww"
    local _reg_file="${BATS_TEST_TMPDIR}/reg-file"
    mkdir -m 0700 "${_safe_dir}"
    mkdir -m 0777 "${_ww_dir}"
    chmod 0777 "${_ww_dir}"
    ln -s "${_safe_dir}" "${_link_safe}"
    ln -s "${_ww_dir}" "${_link_ww}"
    printf 'file\n' >"${_reg_file}"
    chmod 0600 "${_reg_file}"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _check() {
            local _label="$1" _path="$2"
            if restic-fleet::common::dir-not-world-writable "${_path}"; then
                printf "%s=0\n" "${_label}"
            else
                printf "%s=1\n" "${_label}"
            fi
        }
        _check safe "$2"
        _check ww "$3"
        _check link_safe "$4"
        _check link_ww "$5"
        _check missing "$6"
        _check file "$7"
        cd "$8"
        _check rel_safe "safe-dir"
        _check rel_ww "ww-dir"
    ' _ "${COMMON_LIB}" \
        "${_safe_dir}" "${_ww_dir}" "${_link_safe}" "${_link_ww}" \
        "${BATS_TEST_TMPDIR}/does-not-exist" "${_reg_file}" "${BATS_TEST_TMPDIR}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
safe=0
ww=1
link_safe=0
link_ww=1
missing=1
file=1
rel_safe=0
rel_ww=1
EOF
}

@test "common-config: Verify restic-fleet::common::run-with-scrubbed-env isolates secrets and preserves contract" {
    local _probe="${BATS_TEST_TMPDIR}/probe-env.sh"
    write_exec "${_probe}" <<EOF
#!${BASH}
printf 'ARGS=[%s][%s]\n' "\$1" "\$2"
printf 'SCRUBBED=%s|%s|%s|%s|%s\n' \
    "\${MQTT_PASSWORD-<UNSET>}" \
    "\${RESTIC_FROM_PASSWORD-<UNSET>}" \
    "\${RESTIC_FROM_PASSWORD_FILE-<UNSET>}" \
    "\${RESTIC_FROM_PASSWORD_COMMAND-<UNSET>}" \
    "\${RESTIC_FROM_KEY_HINT-<UNSET>}"
printf 'KEPT=%s|%s\n' "\${RESTIC_REPOSITORY-}" "\${RESTIC_PASSWORD-}"
exit "\${MOCK_PROBE_RC:-0}"
EOF

    # 1. All 5 secret vars unset in child, target RESTIC_* kept, parent vars preserved, spaced args intact
    run --separate-stderr env \
        MQTT_PASSWORD="mqtt-secret" \
        RESTIC_FROM_PASSWORD="from-pw" \
        RESTIC_FROM_PASSWORD_FILE="/tmp/from-pw-file" \
        RESTIC_FROM_PASSWORD_COMMAND="echo from" \
        RESTIC_FROM_KEY_HINT="from-key" \
        RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/repo" \
        RESTIC_PASSWORD="target-pw" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::run-with-scrubbed-env "$2" "arg one" "arg two"
            printf "PARENT=%s|%s|%s|%s|%s\n" \
                "${MQTT_PASSWORD}" "${RESTIC_FROM_PASSWORD}" "${RESTIC_FROM_PASSWORD_FILE}" \
                "${RESTIC_FROM_PASSWORD_COMMAND}" "${RESTIC_FROM_KEY_HINT}"
        ' _ "${COMMON_LIB}" "${_probe}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
ARGS=[arg one][arg two]
SCRUBBED=<UNSET>|<UNSET>|<UNSET>|<UNSET>|<UNSET>
KEPT=sftp:alice@backup.example.com:/srv/repo|target-pw
PARENT=mqtt-secret|from-pw|/tmp/from-pw-file|echo from|from-key
EOF

    # 2. Non-zero exit code propagates unchanged
    run --separate-stderr env MOCK_PROBE_RC="42" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::run-with-scrubbed-env "$2" "a" "b"
        ' _ "${COMMON_LIB}" "${_probe}"
    assert_failure 42
    refute_stderr

    # 3. Missing command fails non-zero
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::common::run-with-scrubbed-env
    ' _ "${COMMON_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"
}

@test "common-config: Verify restic-fleet::common::require-cmd accepts multiple commands and fails fast on missing" {
    local _mock_bin="${BATS_TEST_TMPDIR}/req-cmd-bin"
    write_exec "${_mock_bin}/stub-tool" <<EOF
#!${BASH}
exit 0
EOF

    # 1. Multiple present commands succeed quietly
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::require-cmd bash stub-tool
            printf "REQ_OK\n"
        ' _ "${COMMON_LIB}"
    assert_success
    assert_output "REQ_OK"
    refute_stderr

    # 2. Missing command among multiple fails exit 1 with exact message
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::common::require-cmd bash missing-cmd-xyz stub-tool
        ' _ "${COMMON_LIB}"
    assert_failure 1
    assert_stderr --partial "'missing-cmd-xyz' command not found"

    # 3. Zero arguments fail exit 1 with stderr error
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::common::require-cmd
    ' _ "${COMMON_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"
}

@test "common-config: Verify restic-fleet::config::derive-env-name strips env prefixes and preserves dotted names" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        printf "1=%s\n" "$(restic-fleet::config::derive-env-name /cfg/.env.restic.primary)"
        printf "2=%s\n" "$(restic-fleet::config::derive-env-name /cfg/.env.restic.s3.prod)"
        printf "3=%s\n" "$(restic-fleet::config::derive-env-name /cfg/.env.foo)"
        printf "4=%s\n" "$(restic-fleet::config::derive-env-name /cfg/bar.env)"
        printf "5=%s\n" "$(restic-fleet::config::derive-env-name /cfg/.baz)"
        printf "6=%s\n" "$(_config::derive_env_name /cfg/.env.restic.legacy)"
    ' _ "${CONFIG_LIB}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
1=primary
2=s3.prod
3=foo
4=bar
5=baz
6=legacy
EOF

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::config::derive-env-name ""
    ' _ "${CONFIG_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"
}

@test "common-config: Verify secret_tool_lookup helper is not exposed by restic-fleet" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        ! declare -F restic-fleet::common::secret_tool_lookup >/dev/null 2>&1
    ' _ "${COMMON_LIB}"
    assert_success
    refute_stderr
}

@test "common-config: Verify --instance resolves default config directory from env, XDG_CONFIG_HOME, and HOME/.config" {
    local _base="${BATS_TEST_TMPDIR}/default-cfg-dirs"
    local _empty_home="${_base}/empty-home"
    local _fake_home="${_base}/home"
    local _home_cfg="${_fake_home}/.config/restic-fleet"
    local _xdg_base="${_base}/xdg"
    local _xdg_cfg="${_xdg_base}/restic-fleet"
    local _env_cfg="${_base}/env-cfg"
    local _cli_cfg="${_base}/cli-cfg"
    mkdir -p "${_empty_home}" "${_home_cfg}" "${_xdg_cfg}" "${_env_cfg}" "${_cli_cfg}"

    local _d
    for _d in "${_home_cfg}" "${_xdg_cfg}" "${_env_cfg}" "${_cli_cfg}"; do
        : >"${_d}/.env.restic.primary"
        : >"${_d}/.conf.backup.home"
    done

    # 1. Missing default config dir fails closed
    run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${_empty_home}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _config::parse_args backup --instance home-primary' _ "${CONFIG_LIB}"
    assert_failure 1
    assert_stderr --partial "--instance requires --config-dir"

    # 2. HOME/.config/restic-fleet used when XDG_CONFIG_HOME and RESTIC_FLEET_CONFIG_DIR are unset
    run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME HOME="${_fake_home}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _config::parse_args backup --instance home-primary; printf "%s\n" "${RESTIC_FLEET_CONFIG_DIR}"' \
        _ "${CONFIG_LIB}"
    assert_success
    assert_output "${_home_cfg}"

    # 3. XDG_CONFIG_HOME/restic-fleet overrides HOME/.config/restic-fleet
    run --separate-stderr env -u RESTIC_FLEET_CONFIG_DIR HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _config::parse_args stats --instance home-primary; printf "%s\n" "${RESTIC_FLEET_CONFIG_DIR}"' \
        _ "${CONFIG_LIB}"
    assert_success
    assert_output "${_xdg_cfg}"

    # 4. RESTIC_FLEET_CONFIG_DIR overrides XDG_CONFIG_HOME/restic-fleet
    run --separate-stderr env HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        RESTIC_FLEET_CONFIG_DIR="${_env_cfg}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _config::parse_args backup --instance home-primary; printf "%s\n" "${RESTIC_FLEET_CONFIG_DIR}"' \
        _ "${CONFIG_LIB}"
    assert_success
    assert_output "${_env_cfg}"

    # 5. Explicit --config-dir overrides RESTIC_FLEET_CONFIG_DIR
    run --separate-stderr env HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        RESTIC_FLEET_CONFIG_DIR="${_env_cfg}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _config::parse_args backup --config-dir "$2" --instance home-primary; printf "%s\n" "${RESTIC_FLEET_CONFIG_DIR}"' \
        _ "${CONFIG_LIB}" "${_cli_cfg}"
    assert_success
    assert_output "${_cli_cfg}"
}

@test "common-config: Verify top-level local variables in env and conf files do not shadow loader locals or leak" {
    local _cfg="${BATS_TEST_TMPDIR}/local-isolation"
    mkdir -p "${_cfg}"

    cat >"${_cfg}/.env.restic.ok" <<'EOF'
local file="shadow-file"
local err_msg="shadow-err"
local had_allexport=9
local exit_code=99
local -a _arr=(alpha beta)
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/${_arr[0]}"
EOF
    chmod 0600 "${_cfg}/.env.restic.ok"

    cat >"${_cfg}/.env.restic.fail" <<'EOF'
local file="shadow-file"
local err_msg="shadow-err"
local exit_code=0
return 7
EOF
    chmod 0600 "${_cfg}/.env.restic.fail"

    cat >"${_cfg}/.conf.backup.ok" <<'EOF'
local _file="shadow-conf"
local _tmp="scoped-value"
BACKUP_PRUNE_MODE="forget"
CAPTURED_TMP="${_tmp}"
EOF
    chmod 0644 "${_cfg}/.conf.backup.ok"

    cat >"${_cfg}/.conf.backup.fail" <<'EOF'
local _file="shadow-conf"
return 5
EOF
    chmod 0644 "${_cfg}/.conf.backup.fail"

    # 1. source_env_file returns 0 even when env declares local exit_code=99, and drops all locals
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::common::source-env-file "$2" "outer error"
        printf "repo=%s\n" "${RESTIC_REPOSITORY}"
        for _v in file err_msg had_allexport exit_code _arr; do
            if [[ -n "${!_v+x}" ]]; then
                printf "LEAKED=%s\n" "${_v}" >&2
                exit 1
            fi
        done
    ' _ "${CONFIG_LIB}" "${_cfg}/.env.restic.ok"
    assert_success
    assert_output "repo=sftp:alice@backup.example.com:/srv/alpha"
    refute_stderr

    # 2. source_env_file preserves non-zero return and outer err_msg even when env declares local err_msg
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        restic-fleet::common::source-env-file "$2" "outer error"
    ' _ "${CONFIG_LIB}" "${_cfg}/.env.restic.fail"
    assert_failure 7
    assert_stderr --partial "outer error"
    refute_stderr --partial "shadow-err"

    # 3. _config::source_conf_file exposes globals and drops top-level locals
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::source_conf_file "$2"
        printf "mode=%s tmp=%s\n" "${BACKUP_PRUNE_MODE}" "${CAPTURED_TMP}"
        for _v in _file _tmp; do
            if [[ -n "${!_v+x}" ]]; then
                printf "LEAKED=%s\n" "${_v}" >&2
                exit 1
            fi
        done
    ' _ "${CONFIG_LIB}" "${_cfg}/.conf.backup.ok"
    assert_success
    assert_output "mode=forget tmp=scoped-value"
    refute_stderr

    # 4. _config::source_conf_file preserves non-zero return code
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        _config::source_conf_file "$2"
    ' _ "${CONFIG_LIB}" "${_cfg}/.conf.backup.fail"
    assert_failure 5
}

@test "common-config: Regression: source_env_file keeps top-level locals unexported inside env file while exporting globals" {
    local _cfg="${BATS_TEST_TMPDIR}/local-env-export"
    local _probe_out="${BATS_TEST_TMPDIR}/local-env-probe.txt"
    mkdir -p "${_cfg}"

    cat >"${_cfg}/.env.restic.envlocal" <<EOF
local _priv_secret="never-export-me"
local _rf_se_probe="safe-local"
"${BASH}" -c 'printf "inside_priv=%s|inside_rf=%s\n" "\${_priv_secret-UNSET}" "\${_rf_se_probe-UNSET}"' \
    >"${_probe_out}"
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/new"
EXISTING_VAR="updated"
file="exported-file"
MQTT_PASSWORD="keep-unexported"
EOF
    chmod 0600 "${_cfg}/.env.restic.envlocal"

    run --separate-stderr env \
        -u EXISTING_VAR -u RESTIC_REPOSITORY -u MQTT_PASSWORD -u file -u SECONDS -u RANDOM -u IFS \
        "${BASH}" -euo pipefail -c '
            source "$1"
            EXISTING_VAR="old"
            restic-fleet::common::source-env-file "$2"
            "$3" -c '\''
                for _k in RESTIC_REPOSITORY EXISTING_VAR file MQTT_PASSWORD _priv_secret SECONDS RANDOM IFS; do
                    _v="$(printenv "${_k}" 2>/dev/null || printf "UNSET")"
                    printf "%s=%s\n" "${_k}" "${_v}"
                done
            '\''
        ' _ "${CONFIG_LIB}" "${_cfg}/.env.restic.envlocal" "${BASH}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
RESTIC_REPOSITORY=sftp:alice@backup.example.com:/srv/new
EXISTING_VAR=updated
file=exported-file
MQTT_PASSWORD=UNSET
_priv_secret=UNSET
SECONDS=UNSET
RANDOM=UNSET
IFS=UNSET
EOF
    assert_equal "$(cat "${_probe_out}")" "inside_priv=UNSET|inside_rf=UNSET"
}

@test "common-config: Regression: source_env_file respects export -n on pre-existing exported variables" {
    local _cfg="${BATS_TEST_TMPDIR}/env-unexport"
    mkdir -p "${_cfg}"

    cat >"${_cfg}/.env.restic.unexport" <<'EOF'
export -n PRE_EXPORTED_SECRET
export -n PRE_EXPORTED_MODIFIED
PRE_EXPORTED_MODIFIED="updated-local"
export -n PRE_EXPORTED_INT
EXISTING_EXPORTED="updated-exported"
RESTIC_REPOSITORY="sftp:alice@backup.example.com:/srv/new"
EOF
    chmod 0600 "${_cfg}/.env.restic.unexport"

    run --separate-stderr env \
        -u PRE_EXPORTED_SECRET -u PRE_EXPORTED_MODIFIED -u PRE_EXPORTED_INT \
        -u EXISTING_EXPORTED -u RESTIC_REPOSITORY \
        "${BASH}" -euo pipefail -c '
            source "$1"
            export PRE_EXPORTED_SECRET="initial-secret"
            export PRE_EXPORTED_MODIFIED="initial-mod"
            declare -ix PRE_EXPORTED_INT=7
            export EXISTING_EXPORTED="initial-exported"
            restic-fleet::common::source-env-file "$2"
            "$3" -c '\''
                for _k in PRE_EXPORTED_SECRET PRE_EXPORTED_MODIFIED PRE_EXPORTED_INT EXISTING_EXPORTED RESTIC_REPOSITORY; do
                    _v="$(printenv "${_k}" 2>/dev/null || printf "UNSET")"
                    printf "%s=%s\n" "${_k}" "${_v}"
                done
            '\''
            printf "caller_mod=%s\n" "${PRE_EXPORTED_MODIFIED}"
        ' _ "${CONFIG_LIB}" "${_cfg}/.env.restic.unexport" "${BASH}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
PRE_EXPORTED_SECRET=UNSET
PRE_EXPORTED_MODIFIED=UNSET
PRE_EXPORTED_INT=UNSET
EXISTING_EXPORTED=updated-exported
RESTIC_REPOSITORY=sftp:alice@backup.example.com:/srv/new
caller_mod=updated-local
EOF
}
