#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    LOCK_LIB="${REPO_ROOT}/src/bin/restic-fleet"
    CONFIG_LIB="${REPO_ROOT}/src/bin/restic-fleet"
}

teardown() {
    local _ro_dir
    for _ro_dir in \
        "${BATS_TEST_TMPDIR}/ro-runtime" \
        "${BATS_TEST_TMPDIR}/ro-home" \
        "${BATS_TEST_TMPDIR}/ro-sys"; do
        if [[ -d "${_ro_dir}" ]]; then
            chmod 0755 "${_ro_dir}" 2>/dev/null || true
        fi
    done
}

_make_unlock_mocks() {
    local _bin_dir="$1"
    local _log_file="$2"
    mock_write_stub --bin "${_bin_dir}" --name timeout --log "${_log_file}" --tag TIMEOUT --extra-stdin <<'EOF'
shift
exec "$@"
EOF
    mock_write_stub --bin "${_bin_dir}" --name restic --log "${_log_file}" --tag RESTIC \
        --exit-var MOCK_RESTIC_EXIT --extra-stdin <<'EOF'
if [[ -n "${MOCK_UNLOCK_STARTED_FIFO:-}" ]]; then
    exec 8<>"${MOCK_UNLOCK_STARTED_FIFO}"
    printf 'UNLOCK_STARTED\n' >&8
fi
if [[ -n "${MOCK_UNLOCK_RELEASE_FIFO:-}" ]]; then
    exec 7<>"${MOCK_UNLOCK_RELEASE_FIFO}"
    if ! read -r -t 10 _ <&7; then
        printf 'TIMEOUT waiting on %s\n' "${MOCK_UNLOCK_RELEASE_FIFO}" >&2
    fi
    exec 7>&-
fi
if [[ -n "${MOCK_UNLOCK_STARTED_FIFO:-}" ]]; then
    exec 8>&-
fi
if [[ -n "${MOCK_CHECK_LOCK_FILE:-}" ]]; then
    if flock -n "${MOCK_CHECK_LOCK_FILE}" true 2>/dev/null; then
        printf 'UNLOCK_SAW_LOCK=FREE\n' >>"${_log}"
    else
        printf 'UNLOCK_SAW_LOCK=HELD\n' >>"${_log}"
    fi
fi
EOF
    mock_write_stub --bin "${_bin_dir}" --name sudo --log "${_log_file}" --tag SUDO \
        --exit-var MOCK_SUDO_EXIT
}

_run_exit_meta_case() {
    local _mock_bin="$1"
    local _log="$2"
    local _cb_log="$3"
    local _rc="$4"
    : >"${_log}"
    : >"${_cb_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _cb_file="$2"
            _on_exit_meta() {
                local _graceful="no"
                if _common::is_graceful_stop "$1" "${2:-}"; then
                    _graceful="yes"
                fi
                printf "ARGC=%d|RC=%s|ARG2=%s|ENV_SIG=%s|GRACEFUL=%s\n" \
                    "$#" "$1" "${2:-}" "${RESTIC_EXIT_SIGNAL}" "${_graceful}" >>"${_cb_file}"
            }
            RESTIC_EXIT_CALLBACK="_on_exit_meta"
            _lock::install_exit_trap
            exit "$3"
        ' _ "${LOCK_LIB}" "${_cb_log}" "${_rc}"
}

@test "lock-traps: Verify restic-fleet lock API stays self-contained and is idempotent" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        source "$1"
        declare -F restic-fleet::common::err >/dev/null
        declare -F _common::parse_restic_command >/dev/null
        declare -F _lock::resolve_file >/dev/null
        declare -F _lock::arm_unlock >/dev/null
        declare -F _lock::disarm_unlock >/dev/null
        declare -F _lock::unlock >/dev/null
        declare -F _lock::on_exit >/dev/null
        declare -F _lock::defer_parent_signals >/dev/null
        declare -F _lock::restore_parent_signals >/dev/null
        declare -F _lock::acquire >/dev/null
        declare -F _lock::release >/dev/null
        declare -F _lock::install_exit_trap >/dev/null
        declare -F _common::is_graceful_stop >/dev/null
        declare -F _lock::run_with_lock >/dev/null
        printf "OK\n"
    ' _ "${LOCK_LIB}"
    assert_success
    assert_output "OK"
    refute_stderr
}

@test "lock-traps: Verify REPO_LOCK_FILE resolution across XDG_RUNTIME_DIR, fallbacks, and explicit overrides" {
    local _xdg_ok="${BATS_TEST_TMPDIR}/xdg-runtime"
    local _xdg_ww="${BATS_TEST_TMPDIR}/ww-runtime"
    local _xdg_ro="${BATS_TEST_TMPDIR}/ro-runtime"
    local _sys_ok="${BATS_TEST_TMPDIR}/sys-lock"
    local _home_ok="${BATS_TEST_TMPDIR}/user-home"
    local _ro_home="${BATS_TEST_TMPDIR}/ro-home"
    mkdir -p "${_xdg_ok}" "${_xdg_ww}" "${_xdg_ro}" "${_sys_ok}" "${_home_ok}" "${_ro_home}"
    chmod 0700 "${_xdg_ok}" "${_home_ok}"
    chmod 0777 "${_xdg_ww}"
    chmod 0755 "${_sys_ok}"
    chmod 0555 "${_xdg_ro}" "${_ro_home}"

    run --separate-stderr env -u XDG_CACHE_HOME \
        XDG_RUNTIME_DIR="${_xdg_ok}/" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ok}" \
        HOME="${_home_ok}" \
        RESTIC_FLEET_ENV_NAME="primary-infra" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_xdg_ok}/restic-fleet-primary-infra.lock"
    refute_stderr

    run --separate-stderr env -u XDG_CACHE_HOME \
        XDG_RUNTIME_DIR="${_xdg_ok}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ok}" \
        HOME="${_home_ok}" \
        RESTIC_FLEET_ENV_NAME="" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_xdg_ok}/restic-fleet-default.lock"
    refute_stderr

    run --separate-stderr env \
        XDG_RUNTIME_DIR="${_xdg_ok}" \
        RESTIC_FLEET_ENV_NAME="cloud/prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_xdg_ok}/restic-fleet-cloud_prod.lock"
    refute_stderr

    # World-writable XDG_RUNTIME_DIR is skipped in favor of non-world-writable system lock dir
    run --separate-stderr env -u XDG_CACHE_HOME \
        XDG_RUNTIME_DIR="${_xdg_ww}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ok}" \
        HOME="${_home_ok}" \
        RESTIC_FLEET_ENV_NAME="cloud-infra" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_sys_ok}/restic-fleet-cloud-infra.lock"
    refute_stderr

    # Unset XDG_RUNTIME_DIR without usable system lock dirs falls back to user cache dir, then fails closed
    run --separate-stderr env -u XDG_RUNTIME_DIR -u RUNTIME_DIRECTORY -u XDG_CACHE_HOME \
        _RESTIC_LOCK_SYSTEM_DIRS="" \
        HOME="${_home_ok}" \
        RESTIC_FLEET_ENV_NAME="cloud-infra" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_home_ok}/.cache/restic-fleet/restic-fleet-cloud-infra.lock"
    refute_stderr

    run --separate-stderr env -u HOME -u RUNTIME_DIRECTORY -u XDG_CACHE_HOME \
        XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/missing-runtime" \
        _RESTIC_LOCK_SYSTEM_DIRS="" \
        RESTIC_FLEET_ENV_NAME="secondary" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "REPO_LOCK_FILE"

    if [[ "$(id -u)" -ne 0 ]]; then
        run --separate-stderr env -u RUNTIME_DIRECTORY -u XDG_CACHE_HOME \
            XDG_RUNTIME_DIR="${_xdg_ro}" \
            _RESTIC_LOCK_SYSTEM_DIRS="" \
            HOME="${_ro_home}" \
            RESTIC_FLEET_ENV_NAME="secondary" \
            REPO_LOCK_FILE="" \
            "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
        assert_failure
        assert_stderr --partial "REPO_LOCK_FILE"
    fi

    run --separate-stderr env \
        XDG_RUNTIME_DIR="${_xdg_ok}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ok}" \
        RESTIC_FLEET_ENV_NAME="primary-infra" \
        REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/explicit-env.lock" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${BATS_TEST_TMPDIR}/explicit-env.lock"
    refute_stderr

    run --separate-stderr env REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/explicit-env.lock" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file "$2"' \
        _ "${LOCK_LIB}" "${BATS_TEST_TMPDIR}/arg.lock"
    assert_success
    assert_output "${BATS_TEST_TMPDIR}/arg.lock"
    refute_stderr
}

@test "lock-traps: Verify resolve_file prefers non-world-writable system lock dir, then user cache dir, then fails closed" {
    local _sys_ww="${BATS_TEST_TMPDIR}/sys-1777"
    local _sys_ro="${BATS_TEST_TMPDIR}/ro-sys"
    local _sys_run="${BATS_TEST_TMPDIR}/sys-run"
    local _sys_var_run="${BATS_TEST_TMPDIR}/sys-var-run"
    local _sym_to_ww="${BATS_TEST_TMPDIR}/sym-ww"
    local _sym_to_safe="${BATS_TEST_TMPDIR}/sym-safe"
    local _home_dir="${BATS_TEST_TMPDIR}/fresh-home"
    local _xdg_cache="${BATS_TEST_TMPDIR}/custom-xdg-cache"
    local _bad_cache="${BATS_TEST_TMPDIR}/bad-xdg-cache"
    mkdir -p "${_sys_ww}" "${_sys_ro}" "${_sys_run}" "${_sys_var_run}" "${_home_dir}" "${_bad_cache}/restic-fleet"
    chmod 1777 "${_sys_ww}"
    chmod 0555 "${_sys_ro}"
    chmod 0755 "${_sys_run}" "${_sys_var_run}"
    chmod 0700 "${_home_dir}"
    chmod 0777 "${_bad_cache}/restic-fleet"
    ln -s "${_sys_ww}" "${_sym_to_ww}"
    ln -s "${_sys_var_run}" "${_sym_to_safe}"

    # 1. Skips 1777 /run/lock and symlink to 1777 dir in favor of 0755 /run (stripping trailing slash)
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        -u XDG_CACHE_HOME \
        HOME="${_home_dir}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ww}:${_sym_to_ww}:${_sys_run}/:${_sys_var_run}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_sys_run}/restic-fleet-prod.lock"
    refute_stderr
    assert_path_absent "${_home_dir}/.cache/restic-fleet"

    # 2. Accepts symlinked system dir (such as /var/run -> /run) when target is non-world-writable
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        -u XDG_CACHE_HOME \
        HOME="${_home_dir}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ww}:${BATS_TEST_TMPDIR}/missing-sys:${_sym_to_safe}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_sym_to_safe}/restic-fleet-prod.lock"
    refute_stderr

    # 3. Falls back to $HOME/.cache/restic-fleet created 0700 when system lock dirs are unusable
    local _unusable_sys="${_sys_ww}:${BATS_TEST_TMPDIR}/missing-sys"
    if [[ "$(id -u)" -ne 0 ]]; then
        _unusable_sys+=":${_sys_ro}"
    fi
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        -u XDG_CACHE_HOME \
        HOME="${_home_dir}/" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_unusable_sys}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_home_dir}/.cache/restic-fleet/restic-fleet-prod.lock"
    refute_stderr
    assert [ -d "${_home_dir}/.cache/restic-fleet" ]
    run find "${_home_dir}/.cache/restic-fleet" -prune -perm 0700 -print
    assert_success
    assert_output "${_home_dir}/.cache/restic-fleet"

    # 4. Prefers XDG_CACHE_HOME/restic-fleet over HOME/.cache/restic-fleet and creates it 0700
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        XDG_CACHE_HOME="${_xdg_cache}/" \
        HOME="${_home_dir}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_unusable_sys}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_xdg_cache}/restic-fleet/restic-fleet-prod.lock"
    refute_stderr
    run find "${_xdg_cache}/restic-fleet" -prune -perm 0700 -print
    assert_success
    assert_output "${_xdg_cache}/restic-fleet"

    # 5. Skips pre-existing world-writable cache lock dir and non-existent HOME, failing closed with REPO_LOCK_FILE
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        -u RUNTIME_DIRECTORY \
        XDG_CACHE_HOME="${_bad_cache}" \
        HOME="${_home_dir}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_unusable_sys}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "REPO_LOCK_FILE"

    local _missing_home="${BATS_TEST_TMPDIR}/no-such-home"
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        -u RUNTIME_DIRECTORY \
        -u XDG_CACHE_HOME \
        HOME="${_missing_home}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_unusable_sys}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "REPO_LOCK_FILE"
    assert_path_absent "${_missing_home}"
}

@test "lock-traps: Verify resolve_file checks RUNTIME_DIRECTORY right after XDG_RUNTIME_DIR" {
    local _xdg_ok="${BATS_TEST_TMPDIR}/rt-xdg"
    local _rt_ok="${BATS_TEST_TMPDIR}/rt-systemd"
    local _rt_ww="${BATS_TEST_TMPDIR}/rt-ww"
    local _sys_ok="${BATS_TEST_TMPDIR}/rt-sys"
    mkdir -p "${_xdg_ok}" "${_rt_ok}" "${_rt_ww}" "${_sys_ok}"
    chmod 0700 "${_xdg_ok}" "${_rt_ok}"
    chmod 0777 "${_rt_ww}"
    chmod 0755 "${_sys_ok}"

    # XDG_RUNTIME_DIR wins over RUNTIME_DIRECTORY
    run --separate-stderr env \
        XDG_RUNTIME_DIR="${_xdg_ok}" \
        RUNTIME_DIRECTORY="${_rt_ok}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ok}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_xdg_ok}/restic-fleet-prod.lock"
    refute_stderr

    # RUNTIME_DIRECTORY wins over system lock dirs (first entry of colon-separated value)
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        RUNTIME_DIRECTORY="${_rt_ok}/:${_sys_ok}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ok}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_rt_ok}/restic-fleet-prod.lock"
    refute_stderr

    # World-writable RUNTIME_DIRECTORY is skipped in favor of system lock dirs
    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        RUNTIME_DIRECTORY="${_rt_ww}" \
        _RESTIC_LOCK_SYSTEM_DIRS="${_sys_ok}" \
        RESTIC_FLEET_ENV_NAME="prod" \
        REPO_LOCK_FILE="" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::resolve_file' _ "${LOCK_LIB}"
    assert_success
    assert_output "${_sys_ok}/restic-fleet-prod.lock"
    refute_stderr
}

@test "lock-traps: Regression: lock acquire never truncates an existing lock file" {
    local _lock_file="${BATS_TEST_TMPDIR}/existing-sentinel.lock"
    printf 'DO-NOT-TRUNCATE-LINE-1\nDO-NOT-TRUNCATE-LINE-2\n' >"${_lock_file}"

    run --separate-stderr env REPO_LOCK_FILE="${_lock_file}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _lock::acquire
            _lock::release
            _lock::run_with_lock --disarmed true
        ' _ "${LOCK_LIB}"
    assert_success
    refute_stderr
    run cat "${_lock_file}"
    assert_output - <<'EOF'
DO-NOT-TRUNCATE-LINE-1
DO-NOT-TRUNCATE-LINE-2
EOF
}

@test "lock-traps: Regression: lock acquire refuses a symlinked lock path" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-symlink"
    local _log="${BATS_TEST_TMPDIR}/symlink.log"
    _make_unlock_mocks "${_mock_bin}" "${_log}"

    local _victim="${BATS_TEST_TMPDIR}/victim.txt"
    local _sym_lock="${BATS_TEST_TMPDIR}/symlink.lock"
    local _dangling_target="${BATS_TEST_TMPDIR}/dangling-target.txt"
    local _dangling_lock="${BATS_TEST_TMPDIR}/dangling.lock"
    local _dir_lock="${BATS_TEST_TMPDIR}/dir.lock"
    local _fifo_lock="${BATS_TEST_TMPDIR}/fifo.lock"
    printf 'PRECIOUS-VICTIM-CONTENT\n' >"${_victim}"
    ln -s "${_victim}" "${_sym_lock}"
    ln -s "${_dangling_target}" "${_dangling_lock}"
    mkdir -p "${_dir_lock}"
    mkfifo "${_fifo_lock}"

    run --separate-stderr env REPO_LOCK_FILE="${_sym_lock}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            if _lock::acquire; then
                exit 99
            fi
            [[ -z "${RESTIC_LOCK_FD}" ]]
        ' _ "${LOCK_LIB}"
    assert_success
    assert_stderr --partial "ERROR:"
    assert_equal "$(cat "${_victim}")" "PRECIOUS-VICTIM-CONTENT"

    run --separate-stderr env REPO_LOCK_FILE="${_dangling_lock}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_path_absent "${_dangling_target}"

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${_sym_lock}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _body() { printf "RAN_UNDER_SYMLINK\n"; }
            _lock::run_with_lock _body
        ' _ "${LOCK_LIB}"
    assert_failure
    assert_output ""
    assert_stderr --partial "ERROR:"
    assert_equal "$(cat "${_log}")" ""
    assert_equal "$(cat "${_victim}")" "PRECIOUS-VICTIM-CONTENT"

    run --separate-stderr env REPO_LOCK_FILE="${_dir_lock}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr env REPO_LOCK_FILE="${_fifo_lock}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "lock-traps: Verify real flock exclusive contention, blocking wait, and clean FD release" {
    local _lock_file="${BATS_TEST_TMPDIR}/real.lock"
    local _holder_ready="${BATS_TEST_TMPDIR}/holder.ready"
    local _holder_release="${BATS_TEST_TMPDIR}/holder.release"
    local _waiter_done="${BATS_TEST_TMPDIR}/waiter.done"
    mkfifo "${_holder_ready}" "${_holder_release}" "${_waiter_done}"
    exec 6<>"${_holder_ready}"
    exec 7<>"${_holder_release}"
    exec 8<>"${_waiter_done}"

    bash -euo pipefail -c '
        source "$1"
        REPO_LOCK_FILE="$2"
        _lock::acquire
        _fd="${RESTIC_LOCK_FD}"
        if [[ ! "${_fd}" =~ ^[0-9]+$ ]] || ((_fd < 3)); then
            printf "BAD_FD=%s\n" "${_fd}" >&2
            exit 1
        fi
        exec 6<>"$3"
        printf "LOCKED:%s\n" "${_fd}" >&6
        exec 6>&-
        exec 7<>"$4"
        if ! read -r -t 10 _ <&7; then
            printf "TIMEOUT waiting on %s\n" "$4" >&2
            exec 7>&-
            exit 1
        fi
        exec 7>&-
        _lock::release
        _lock::release
        if [[ -n "${RESTIC_LOCK_FD}" ]]; then
            printf "FD_NOT_CLEARED\n" >&2
            exit 1
        fi
        if ( true >&"${_fd}" ) 2>/dev/null; then
            printf "FD_STILL_OPEN\n" >&2
            exit 1
        fi
        printf "STDERR_ALIVE_AFTER_RELEASE\n" >&2
    ' _ "${LOCK_LIB}" "${_lock_file}" "${_holder_ready}" "${_holder_release}" \
        >"${BATS_TEST_TMPDIR}/holder.out" 2>"${BATS_TEST_TMPDIR}/holder.err" 3>&- 6>&- 7>&- 8>&- &
    local _holder_pid=$!

    local _holder_msg=""
    if ! read -r -t 10 _holder_msg <&6; then
        printf 'TIMEOUT waiting on %s\n' "${_holder_ready}" >&2
        kill "${_holder_pid}" 2>/dev/null || true
        wait "${_holder_pid}" || true
        exec 6>&- 7>&- 8>&-
        return 1
    fi
    assert_regex "${_holder_msg}" '^LOCKED:[0-9]+$'

    run --separate-stderr env REPO_LOCK_NONBLOCK="true" REPO_LOCK_FILE="${_lock_file}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire' _ "${LOCK_LIB}" 6>&- 7>&- 8>&-
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr env REPO_LOCK_NONBLOCK="1" REPO_LOCK_FILE="${_lock_file}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire' _ "${LOCK_LIB}" 6>&- 7>&- 8>&-
    assert_failure
    assert_stderr --partial "ERROR:"

    local _waiter_flag="${BATS_TEST_TMPDIR}/waiter.acquired"
    bash -euo pipefail -c '
        source "$1"
        REPO_LOCK_FILE="$2"
        _lock::acquire
        printf "ACQUIRED\n" >"$3"
        _lock::release
        exec 8<>"$4"
        printf "DONE\n" >&8
        exec 8>&-
    ' _ "${LOCK_LIB}" "${_lock_file}" "${_waiter_flag}" "${_waiter_done}" 3>&- 6>&- 7>&- 8>&- &
    local _waiter_pid=$!

    assert [ ! -f "${_waiter_flag}" ]

    printf 'GO\n' >&7
    local _waiter_msg=""
    if ! read -r -t 10 _waiter_msg <&8; then
        printf 'TIMEOUT waiting on %s\n' "${_waiter_done}" >&2
        kill "${_holder_pid}" "${_waiter_pid}" 2>/dev/null || true
        wait "${_holder_pid}" || true
        wait "${_waiter_pid}" || true
        exec 6>&- 7>&- 8>&-
        return 1
    fi

    local _holder_rc=0 _waiter_rc=0
    wait "${_holder_pid}" || _holder_rc=$?
    wait "${_waiter_pid}" || _waiter_rc=$?
    exec 6>&- 7>&- 8>&-
    assert_equal "${_holder_rc}" "0"
    run cat "${BATS_TEST_TMPDIR}/holder.err"
    assert_output --partial "STDERR_ALIVE_AFTER_RELEASE"
    assert_equal "${_waiter_rc}" "0"
    assert_equal "${_waiter_msg}" "DONE"
    assert_equal "$(cat "${_waiter_flag}")" "ACQUIRED"
    assert [ -f "${_lock_file}" ]
}

@test "lock-traps: Verify flock argument passing, invalid wait or missing binary errors, and removed alias rejections" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-flock-bin"
    local _flock_log="${BATS_TEST_TMPDIR}/flock.log"
    mock_write_stub --bin "${_mock_bin}" --name flock --log "${_flock_log}" --tag FLOCK --exit-var MOCK_FLOCK_EXIT

    : >"${_flock_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/mock.lock" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _lock::acquire
            _lock::release
            REPO_LOCK_NONBLOCK=true _lock::acquire
            _lock::release
            REPO_LOCK_NONBLOCK=1 REPO_LOCK_WAIT=9 _lock::acquire
            _lock::release
            REPO_LOCK_WAIT=12 _lock::acquire
            _lock::release
            REPO_LOCK_WAIT=0.5 _lock::acquire
            _lock::release
        ' _ "${LOCK_LIB}"
    assert_success

    run cat "${_flock_log}"
    assert_output --partial "FLOCK:[-x]["
    assert_output --partial "FLOCK:[-x][-n]["
    assert_output --partial "FLOCK:[-x][-w][12]["
    assert_output --partial "FLOCK:[-x][-w][0.5]["
    refute_output --partial "FLOCK:[-x][-w][9]["
    assert_output --partial "FLOCK:[-u]["

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/mock.lock" \
        REPO_LOCK_WAIT="not-a-number" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "REPO_LOCK_WAIT"

    local _empty_bin="${BATS_TEST_TMPDIR}/no-flock-bin"
    mkdir -p "${_empty_bin}"
    run --separate-stderr env PATH="${_empty_bin}" REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/mock.lock" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    # Double acquisition in the same process without release fails closed
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/mock.lock" \
        "${BASH}" -euo pipefail -c \
            'source "$1"; _lock::acquire; _lock::acquire' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    # Environment file/wait work; removed aliases (--lock-file, --no-unlock, -w=) fail loudly
    : >"${_flock_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/canon.lock" REPO_LOCK_WAIT="3" \
        "${BASH}" -euo pipefail -c \
            'source "$1"; _lock::acquire; _lock::release' \
        _ "${LOCK_LIB}"
    assert_success
    assert [ -f "${BATS_TEST_TMPDIR}/canon.lock" ]
    run cat "${_flock_log}"
    assert_output --partial "FLOCK:[-x][-w][3]["

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire --lock-file "$2"' \
        _ "${LOCK_LIB}" "${BATS_TEST_TMPDIR}/alias.lock"
    assert_failure

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire -w=5 "$2"' \
        _ "${LOCK_LIB}" "${BATS_TEST_TMPDIR}/alias.lock"
    assert_failure

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::install_exit_trap --no-unlock' _ "${LOCK_LIB}"
    assert_failure

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::run_with_lock --lock-file "$2" true' \
        _ "${LOCK_LIB}" "${BATS_TEST_TMPDIR}/alias.lock"
    assert_failure

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::run_with_lock --no-unlock true' _ "${LOCK_LIB}"
    assert_failure
}

@test "lock-traps: Verify exit 0 and exit 11 skip unlock while running callback, cleanup, and release" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-exit11"
    local _log="${BATS_TEST_TMPDIR}/exit11.log"
    _make_unlock_mocks "${_mock_bin}" "${_log}"

    local _tmp0="${BATS_TEST_TMPDIR}/temp-exit0.dss"
    local _cb0="${BATS_TEST_TMPDIR}/cb0.log"
    printf 'data\n' >"${_tmp0}"
    : >"${_log}"
    : >"${_cb0}"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$2"
            _cb_file="$4"
            _on_exit() { printf "CB:%s\n" "$1" >>"${_cb_file}"; }
            RESTIC_EXIT_CALLBACK="_on_exit"
            REPO_LOCK_FILE="$5"
            _lock::install_exit_trap
            _lock::acquire
            restic-fleet::config::register-temp-file "$3"
            exit 0
        ' _ "${CONFIG_LIB}" "${LOCK_LIB}" "${_tmp0}" "${_cb0}" "${BATS_TEST_TMPDIR}/exit0.lock"
    assert_success
    assert_equal "$(cat "${_log}")" ""
    assert_equal "$(cat "${_cb0}")" "CB:0"
    assert_path_absent "${_tmp0}"

    # exit 11 (lock held by another host) must never run restic unlock
    local _tmp11="${BATS_TEST_TMPDIR}/temp-exit11.dss"
    local _cb11="${BATS_TEST_TMPDIR}/cb11.log"
    printf 'data\n' >"${_tmp11}"
    : >"${_log}"
    : >"${_cb11}"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$2"
            _cb_file="$4"
            _on_exit() { printf "CB:%s\n" "$1" >>"${_cb_file}"; }
            RESTIC_EXIT_CALLBACK="_on_exit"
            REPO_LOCK_FILE="$5"
            _lock::install_exit_trap
            _lock::acquire
            restic-fleet::config::register-temp-file "$3"
            exit 11
        ' _ "${CONFIG_LIB}" "${LOCK_LIB}" "${_tmp11}" "${_cb11}" "${BATS_TEST_TMPDIR}/exit11.lock"
    assert_failure 11
    assert_equal "$(cat "${_log}")" ""
    assert_stderr --partial "Warning:"
    assert_equal "$(cat "${_cb11}")" "CB:11"
    assert_path_absent "${_tmp11}"
}

@test "lock-traps: Verify non-11 crashes run bounded unlock, split REPO_RESTIC_CMD, and hold lock" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-crash"
    local _log="${BATS_TEST_TMPDIR}/crash.log"
    _make_unlock_mocks "${_mock_bin}" "${_log}"

    local _lock_file="${BATS_TEST_TMPDIR}/crash.lock"
    local _tmp_file="${BATS_TEST_TMPDIR}/crash.tmp"
    local _cb_log="${BATS_TEST_TMPDIR}/crash-cb.log"
    printf 'tmp\n' >"${_tmp_file}"
    : >"${_log}"
    : >"${_cb_log}"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" MOCK_CHECK_LOCK_FILE="${_lock_file}" MOCK_RESTIC_EXIT="1" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$2"
            _cb_file="$4"
            _lock_path="$5"
            _on_exit() {
                printf "CB:%s\n" "$1" >>"${_cb_file}"
                if flock -n "${_lock_path}" true 2>/dev/null; then
                    printf "CB_LOCK=FREE\n" >>"${_cb_file}"
                else
                    printf "CB_LOCK=HELD\n" >>"${_cb_file}"
                fi
            }
            RESTIC_EXIT_CALLBACK="_on_exit"
            REPO_LOCK_FILE="${_lock_path}"
            _lock::install_exit_trap
            _lock::acquire
            restic-fleet::config::register-temp-file "$3"
            exit 3
        ' _ "${CONFIG_LIB}" "${LOCK_LIB}" "${_tmp_file}" "${_cb_log}" "${_lock_file}"
    assert_failure 3

    run cat "${_log}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
    assert_output --partial "RESTIC:[unlock]"
    assert_output --partial "UNLOCK_SAW_LOCK=HELD"

    run cat "${_cb_log}"
    assert_output --partial "CB:3"
    assert_output --partial "CB_LOCK=HELD"

    assert_path_absent "${_tmp_file}"
    run flock -n "${_lock_file}" true
    assert_success

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        REPO_RESTIC_CMD="sudo --preserve-env=RESTIC_REPOSITORY restic" REPO_UNLOCK_TIMEOUT="7" \
        "${BASH}" -euo pipefail -c 'source "$1"; RESTIC_CMD=(); _lock::install_exit_trap; exit 2' \
        _ "${LOCK_LIB}"
    assert_failure 2

    run cat "${_log}"
    assert_output --partial "TIMEOUT:[7][sudo][--preserve-env=RESTIC_REPOSITORY][restic][unlock]"
    assert_output --partial "SUDO:[--preserve-env=RESTIC_REPOSITORY][restic][unlock]"
}

@test "lock-traps: Verify unlock runs directly when timeout binary is unavailable in PATH" {
    local _no_timeout_bin="${BATS_TEST_TMPDIR}/no-timeout-bin"
    local _log="${BATS_TEST_TMPDIR}/no-timeout.log"
    write_exec "${_no_timeout_bin}/restic" <<EOF
#!${BASH}
printf 'DIRECT_RESTIC:%s\n' "\$*" >>"${_log}"
EOF

    : >"${_log}"
    run --separate-stderr env PATH="${_no_timeout_bin}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::install_exit_trap; exit 5' _ "${LOCK_LIB}"
    assert_failure 5
    assert_equal "$(cat "${_log}")" "DIRECT_RESTIC:unlock"
}

@test "lock-traps: Verify arm, disarm, and REPO_UNLOCK_ON_EXIT=false unlock controls" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-arm"
    local _log="${BATS_TEST_TMPDIR}/arm.log"
    _make_unlock_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c \
            'source "$1"; _lock::install_exit_trap --disarmed; exit 4' _ "${LOCK_LIB}"
    assert_failure 4
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_UNLOCK_ON_EXIT="false" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::install_exit_trap; exit 4' _ "${LOCK_LIB}"
    assert_failure 4
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _lock::install_exit_trap; _lock::disarm_unlock; exit 6' _ "${LOCK_LIB}"
    assert_failure 6
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _lock::install_exit_trap --disarmed; _lock::arm_unlock; exit 6' \
        _ "${LOCK_LIB}"
    assert_failure 6
    run cat "${_log}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
}

@test "lock-traps: Verify SIGINT, SIGTERM, and SIGHUP run bounded unlock once and preserve normalized exit codes" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-signals"
    local _sig _expected_rc _entry
    for _entry in "INT:130" "TERM:143" "HUP:129"; do
        _sig="${_entry%%:*}"
        _expected_rc="${_entry#*:}"

        local _log="${BATS_TEST_TMPDIR}/sig-${_sig}.log"
        local _cb_log="${BATS_TEST_TMPDIR}/sig-cb-${_sig}.log"
        local _tmp_file="${BATS_TEST_TMPDIR}/sig-tmp-${_sig}.dss"
        local _ready_fifo="${BATS_TEST_TMPDIR}/sig-ready-${_sig}.fifo"
        local _block_fifo="${BATS_TEST_TMPDIR}/sig-block-${_sig}.fifo"
        _make_unlock_mocks "${_mock_bin}" "${_log}"
        : >"${_log}"
        : >"${_cb_log}"
        printf 'temp\n' >"${_tmp_file}"
        mkfifo "${_ready_fifo}" "${_block_fifo}"
        exec 6<>"${_ready_fifo}"
        exec 9<>"${_block_fifo}"

        (
            if ! read -r -t 10 _target_pid <&6; then
                printf 'TIMEOUT waiting on %s\n' "${_ready_fifo}" >&2
                printf 'UNBLOCK\n' >&9
                exit 1
            fi
            if [[ "${_target_pid}" == "STOP" ]]; then
                exit 0
            fi
            kill "-${_sig}" "${_target_pid}"
        ) 3>&- &
        local _signaller_pid=$!

        run --separate-stderr run_with_default_signals env PATH="${_mock_bin}:${PATH}" \
            "${BASH}" -euo pipefail -c '
                source "$1"
                source "$2"
                _cb_file="$4"
                _wait_pid=""
                _on_sig_exit() {
                    printf "CB:%s\n" "$1" >>"${_cb_file}"
                    if [[ -n "${_wait_pid}" ]]; then
                        kill "${_wait_pid}" 2>/dev/null || true
                    fi
                }
                RESTIC_EXIT_CALLBACK="_on_sig_exit"
                _lock::install_exit_trap
                restic-fleet::config::register-temp-file "$3"
                exec 9<>"$6"
                head -n 1 <&9 9>&- >/dev/null 3>&- &
                _wait_pid=$!
                exec 9>&-
                printf "%s\n" "${BASHPID}" >"$5"
                wait "${_wait_pid}" || true
            ' _ "${CONFIG_LIB}" "${LOCK_LIB}" "${_tmp_file}" "${_cb_log}" "${_ready_fifo}" "${_block_fifo}" 6>&- 9>&-

        local _signaller_rc=0
        printf 'STOP\n' >&6
        printf 'UNBLOCK\n' >&9
        wait "${_signaller_pid}" || _signaller_rc=$?
        exec 6>&- 9>&-

        local _unlock_count _cb_count
        _unlock_count="$(grep -c '^RESTIC:\[unlock\]$' "${_log}" || true)"
        _cb_count="$(grep -c "^CB:${_expected_rc}\$" "${_cb_log}" || true)"

        assert_equal "${_signaller_rc}" "0"
        assert_failure "${_expected_rc}"
        assert_equal "${_unlock_count}" "1"
        assert_equal "${_cb_count}" "1"
        assert_path_absent "${_tmp_file}"

        run cat "${_log}"
        assert_output --partial "TIMEOUT:[15][restic][unlock]"
    done
}

@test "lock-traps: Verify run_with_lock preserves set -e, skips unlock on contention, and defers parent signals" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-rwl"
    local _log="${BATS_TEST_TMPDIR}/rwl.log"
    _make_unlock_mocks "${_mock_bin}" "${_log}"

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/rwl-ok.lock" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _work() { printf "WORK:%s|%s\n" "$1" "$2"; }
            _lock::run_with_lock _work "alpha beta" "gamma"
        ' _ "${LOCK_LIB}"
    assert_success
    assert_output "WORK:alpha beta|gamma"
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    local _leaked_file="${BATS_TEST_TMPDIR}/rwl-leaked"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/rwl-fail.lock" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _leak_path="$2"
            _work_fail() { (exit 9); printf "LEAKED\n" >"${_leak_path}"; }
            _lock::run_with_lock _work_fail
        ' _ "${LOCK_LIB}" "${_leaked_file}"
    assert_failure 9
    assert_path_absent "${_leaked_file}"
    run cat "${_log}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"

    # Lock contention inside run_with_lock with REPO_LOCK_NONBLOCK=true must never run restic unlock
    local _cont_lock="${BATS_TEST_TMPDIR}/rwl-contend.lock"
    local _cont_ready="${BATS_TEST_TMPDIR}/cont.ready"
    local _cont_release="${BATS_TEST_TMPDIR}/cont.release"
    mkfifo "${_cont_ready}" "${_cont_release}"
    exec 6<>"${_cont_ready}"
    exec 7<>"${_cont_release}"

    bash -euo pipefail -c '
        source "$1"
        REPO_LOCK_FILE="$2"
        _lock::acquire
        exec 6<>"$3"
        printf "HELD\n" >&6
        exec 6>&-
        exec 7<>"$4"
        if ! read -r -t 10 _ <&7; then
            printf "TIMEOUT waiting on %s\n" "$4" >&2
            exec 7>&-
            exit 1
        fi
        exec 7>&-
        _lock::release
    ' _ "${LOCK_LIB}" "${_cont_lock}" "${_cont_ready}" "${_cont_release}" 3>&- 6>&- 7>&- &
    local _cont_holder=$!
    if ! read -r -t 10 _ <&6; then
        printf 'TIMEOUT waiting on %s\n' "${_cont_ready}" >&2
        printf 'DONE\n' >&7
        kill "${_cont_holder}" 2>/dev/null || true
        wait "${_cont_holder}" || true
        exec 6>&- 7>&-
        return 1
    fi

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" \
        REPO_LOCK_FILE="${_cont_lock}" REPO_LOCK_NONBLOCK="true" \
        "${BASH}" -euo pipefail -c \
        'source "$1"; _work() { printf "SHOULD_NOT_RUN\n"; }; _lock::run_with_lock _work' \
        _ "${LOCK_LIB}" 6>&- 7>&-

    printf 'DONE\n' >&7
    wait "${_cont_holder}" || true
    exec 6>&- 7>&-

    assert_failure
    assert_output ""
    assert_equal "$(cat "${_log}")" ""

    # Parent defers TERM/INT until subshell completes unlock & cleanup, then restores traps and returns 143
    : >"${_log}"
    local _pids_fifo="${BATS_TEST_TMPDIR}/defer-pids.fifo"
    local _block_fifo="${BATS_TEST_TMPDIR}/defer-block.fifo"
    local _unlock_started="${BATS_TEST_TMPDIR}/defer-unlock-started.fifo"
    local _unlock_release="${BATS_TEST_TMPDIR}/defer-unlock-release.fifo"
    local _parent_state="${BATS_TEST_TMPDIR}/defer-parent.state"
    local _alive_check="${BATS_TEST_TMPDIR}/defer-alive.out"
    mkfifo "${_pids_fifo}" "${_block_fifo}" "${_unlock_started}" "${_unlock_release}"
    exec 6<>"${_pids_fifo}"
    exec 7<>"${_unlock_started}"
    exec 8<>"${_unlock_release}"
    exec 9<>"${_block_fifo}"

    (
        if ! read -r -t 10 _pids_line <&6; then
            printf 'TIMEOUT waiting on %s\n' "${_pids_fifo}" >&2
            printf 'FINISH_UNLOCK\n' >&8
            printf 'UNBLOCK\n' >&9
            exit 1
        fi
        if [[ "${_pids_line}" == "STOP" ]]; then
            exit 0
        fi
        _parent_pid="${_pids_line%%:*}"
        _rest="${_pids_line#*:}"
        _sub_pid="${_rest%%:*}"
        _cat_pid="${_rest#*:}"
        kill -TERM "${_parent_pid}" "${_sub_pid}"
        _unlock_msg=""
        if ! read -r -t 10 _unlock_msg <&7; then
            printf 'TIMEOUT waiting on %s\n' "${_unlock_started}" >&2
            printf 'FINISH_UNLOCK\n' >&8
            printf 'UNBLOCK\n' >&9
            if [[ -n "${_cat_pid}" ]]; then
                kill "${_cat_pid}" 2>/dev/null || true
            fi
            exit 1
        fi
        if [[ "${_unlock_msg}" == "STOP" ]]; then
            printf 'FINISH_UNLOCK\n' >&8
            printf 'UNBLOCK\n' >&9
            if [[ -n "${_cat_pid}" ]]; then
                kill "${_cat_pid}" 2>/dev/null || true
            fi
            exit 0
        fi
        if kill -0 "${_parent_pid}" 2>/dev/null; then
            printf 'PARENT_ALIVE_DURING_UNLOCK=yes\n' >"${_alive_check}"
        else
            printf 'PARENT_ALIVE_DURING_UNLOCK=no\n' >"${_alive_check}"
        fi
        printf 'FINISH_UNLOCK\n' >&8
        printf 'UNBLOCK\n' >&9
        if [[ -n "${_cat_pid}" ]]; then
            kill "${_cat_pid}" 2>/dev/null || true
        fi
    ) 3>&- &
    local _defer_sig_pid=$!

    run --separate-stderr run_with_default_signals env \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_UNLOCK_STARTED_FIFO="${_unlock_started}" \
        MOCK_UNLOCK_RELEASE_FIFO="${_unlock_release}" \
        REPO_LOCK_FILE="${BATS_TEST_TMPDIR}/defer.lock" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _parent_pid="${BASHPID}"
            _pids_out="$2"
            _block_in="$3"
            trap "printf CUSTOM_INT" INT
            _sub_work() {
                exec 9<>"${_block_in}"
                head -n 1 <&9 9>&- >/dev/null 3>&- &
                _w=$!
                exec 9>&-
                printf "%s:%s:%s\n" "${_parent_pid}" "${BASHPID}" "${_w}" >"${_pids_out}"
                wait "${_w}" || true
            }
            _sub_rc=0
            set +e
            _lock::run_with_lock _sub_work
            _sub_rc=$?
            set -e
            _restored_int="$(trap -p INT)"
            _restored_term="$(trap -p TERM)"
            printf "SUB_RC=%s|INT=%s|TERM=%s\n" "${_sub_rc}" "${_restored_int}" "${_restored_term}" >"$4"
            exit "${_sub_rc}"
        ' _ "${LOCK_LIB}" "${_pids_fifo}" "${_block_fifo}" "${_parent_state}" 6>&- 7>&- 8>&- 9>&-

    local _defer_sig_rc=0
    printf 'STOP\n' >&6
    printf 'STOP\n' >&7
    printf 'FINISH_UNLOCK\n' >&8
    printf 'UNBLOCK\n' >&9
    wait "${_defer_sig_pid}" || _defer_sig_rc=$?
    exec 6>&- 7>&- 8>&- 9>&-

    assert_equal "${_defer_sig_rc}" "0"
    assert_failure 143
    assert_equal "$(cat "${_alive_check}")" "PARENT_ALIVE_DURING_UNLOCK=yes"

    run cat "${_parent_state}"
    assert_output --partial "SUB_RC=143|"
    assert_output --partial "CUSTOM_INT"
    assert_output --partial "|TERM="
    refute_output --partial "trap -- ':' SIGTERM"

    run cat "${_log}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
}

@test "lock-traps: Verify signal metadata propagation, RESTIC_EXIT_SIGNAL reset, and is_graceful_stop semantics" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-graceful"

    run --separate-stderr env RESTIC_EXIT_SIGNAL="TERM" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            printf "INIT_SIG=%s\n" "${RESTIC_EXIT_SIGNAL}"
            _common::is_graceful_stop 143 TERM && printf "143_TERM=yes\n" || printf "143_TERM=no\n"
            _common::is_graceful_stop 1 TERM && printf "1_TERM=yes\n" || printf "1_TERM=no\n"
            _common::is_graceful_stop 143 && printf "143_EMPTY=yes\n" || printf "143_EMPTY=no\n"
            _common::is_graceful_stop 130 INT && printf "130_INT=yes\n" || printf "130_INT=no\n"
            _common::is_graceful_stop 143 INT && printf "143_INT=yes\n" || printf "143_INT=no\n"
            _common::is_graceful_stop 129 HUP && printf "129_HUP=yes\n" || printf "129_HUP=no\n"
            _common::is_graceful_stop 11 && printf "11_EMPTY=yes\n" || printf "11_EMPTY=no\n"
            _common::is_graceful_stop 1 && printf "1_EMPTY=yes\n" || printf "1_EMPTY=no\n"
            _common::is_graceful_stop 0 && printf "0_EMPTY=yes\n" || printf "0_EMPTY=no\n"
            _common::is_graceful_stop "bogus" && printf "BOGUS=yes\n" || printf "BOGUS=no\n"
            RESTIC_EXIT_SIGNAL="TERM"
            _common::is_graceful_stop 1 && printf "GLOBAL_TERM=yes\n" || printf "GLOBAL_TERM=no\n"
            RESTIC_EXIT_SIGNAL="INT"
            _common::is_graceful_stop 143 && printf "GLOBAL_INT=yes\n" || printf "GLOBAL_INT=no\n"
            _lock::install_exit_trap --disarmed
            trap - EXIT INT TERM HUP
            printf "POST_INSTALL_SIG=%s\n" "${RESTIC_EXIT_SIGNAL}"
        ' _ "${LOCK_LIB}"
    assert_success
    assert_output - <<'EOF'
INIT_SIG=
143_TERM=yes
1_TERM=yes
143_EMPTY=yes
130_INT=no
143_INT=no
129_HUP=no
11_EMPTY=no
1_EMPTY=no
0_EMPTY=no
BOGUS=no
GLOBAL_TERM=yes
GLOBAL_INT=no
POST_INSTALL_SIG=
EOF
    refute_stderr

    local _entry _sig _expected_rc _expected_graceful
    for _entry in "TERM:143:yes" "INT:130:no" "HUP:129:no"; do
        _sig="${_entry%%:*}"
        _expected_rc="${_entry#*:}"
        _expected_graceful="${_expected_rc#*:}"
        _expected_rc="${_expected_rc%%:*}"

        local _log="${BATS_TEST_TMPDIR}/meta-sig-${_sig}.log"
        local _cb_log="${BATS_TEST_TMPDIR}/meta-cb-${_sig}.log"
        local _ready_fifo="${BATS_TEST_TMPDIR}/meta-ready-${_sig}.fifo"
        local _block_fifo="${BATS_TEST_TMPDIR}/meta-block-${_sig}.fifo"
        _make_unlock_mocks "${_mock_bin}" "${_log}"
        : >"${_log}"
        : >"${_cb_log}"
        mkfifo "${_ready_fifo}" "${_block_fifo}"
        exec 6<>"${_ready_fifo}"
        exec 9<>"${_block_fifo}"

        (
            if ! read -r -t 10 _target_pid <&6; then
                printf 'TIMEOUT waiting on %s\n' "${_ready_fifo}" >&2
                printf 'UNBLOCK\n' >&9
                exit 1
            fi
            if [[ "${_target_pid}" == "STOP" ]]; then
                exit 0
            fi
            kill "-${_sig}" "${_target_pid}"
        ) 3>&- &
        local _signaller_pid=$!

        run --separate-stderr run_with_default_signals env PATH="${_mock_bin}:${PATH}" \
            "${BASH}" -euo pipefail -c '
                source "$1"
                _cb_file="$2"
                _wait_pid=""
                _on_sig_meta() {
                    local _graceful="no"
                    if _common::is_graceful_stop "$1" "${2:-}"; then
                        _graceful="yes"
                    fi
                    printf "ARGC=%d|RC=%s|ARG2=%s|ENV_SIG=%s|GRACEFUL=%s\n" \
                        "$#" "$1" "${2:-}" "${RESTIC_EXIT_SIGNAL}" "${_graceful}" >>"${_cb_file}"
                    if [[ -n "${_wait_pid}" ]]; then
                        kill "${_wait_pid}" 2>/dev/null || true
                    fi
                }
                RESTIC_EXIT_CALLBACK="_on_sig_meta"
                _lock::install_exit_trap
                exec 9<>"$4"
                head -n 1 <&9 9>&- >/dev/null 3>&- &
                _wait_pid=$!
                exec 9>&-
                printf "%s\n" "${BASHPID}" >"$3"
                wait "${_wait_pid}" || true
            ' _ "${LOCK_LIB}" "${_cb_log}" "${_ready_fifo}" "${_block_fifo}" 6>&- 9>&-

        local _signaller_rc=0
        printf 'STOP\n' >&6
        printf 'UNBLOCK\n' >&9
        wait "${_signaller_pid}" || _signaller_rc=$?
        exec 6>&- 9>&-

        assert_equal "${_signaller_rc}" "0"
        assert_failure "${_expected_rc}"
        assert_equal "$(cat "${_cb_log}")" \
            "ARGC=2|RC=${_expected_rc}|ARG2=${_sig}|ENV_SIG=${_sig}|GRACEFUL=${_expected_graceful}"
        run cat "${_log}"
        assert_output --partial "TIMEOUT:[15][restic][unlock]"
    done

    local _exit_log="${BATS_TEST_TMPDIR}/meta-exit.log"
    local _exit_cb="${BATS_TEST_TMPDIR}/meta-exit-cb.log"
    _make_unlock_mocks "${_mock_bin}" "${_exit_log}"

    _run_exit_meta_case "${_mock_bin}" "${_exit_log}" "${_exit_cb}" 11
    assert_failure 11
    assert_equal "$(cat "${_exit_cb}")" "ARGC=1|RC=11|ARG2=|ENV_SIG=|GRACEFUL=no"
    assert_equal "$(cat "${_exit_log}")" ""

    _run_exit_meta_case "${_mock_bin}" "${_exit_log}" "${_exit_cb}" 143
    assert_failure 143
    assert_equal "$(cat "${_exit_cb}")" "ARGC=1|RC=143|ARG2=|ENV_SIG=|GRACEFUL=yes"
    run cat "${_exit_log}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
}

@test "lock-traps: Verify acquire takes no arguments and run_with_lock accepts only --disarmed" {
    local _mock_bin="${BATS_TEST_TMPDIR}/mock-trimmed"
    local _log="${BATS_TEST_TMPDIR}/trimmed.log"
    local _lock_path="${BATS_TEST_TMPDIR}/trimmed.lock"
    _make_unlock_mocks "${_mock_bin}" "${_log}"

    local _arg
    for _arg in \
        "--file" \
        "--file=${_lock_path}" \
        "-n" \
        "--nonblock" \
        "-w" \
        "--wait" \
        "--wait=5" \
        "--" \
        "${_lock_path}" \
        ""; do
        run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${_lock_path}" \
            "${BASH}" -euo pipefail -c 'source "$1"; _lock::acquire "$2"' _ "${LOCK_LIB}" "${_arg}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done

    local _flag
    for _flag in \
        "--file" \
        "--file=${_lock_path}" \
        "-n" \
        "--nonblock" \
        "-w" \
        "--wait" \
        "--wait=5" \
        "--"; do
        run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${_lock_path}" \
            "${BASH}" -euo pipefail -c 'source "$1"; _lock::run_with_lock "$2" true' \
            _ "${LOCK_LIB}" "${_flag}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${_lock_path}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::run_with_lock' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${_lock_path}" \
        "${BASH}" -euo pipefail -c 'source "$1"; _lock::run_with_lock --disarmed' _ "${LOCK_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    # --disarmed leaves unlock disabled on early failure, forwards command flags, and honors arm_unlock
    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${_lock_path}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _cmd() { printf "ARGS:%s|%s\n" "$1" "$2"; return 7; }
            _lock::run_with_lock --disarmed _cmd --flag value
        ' _ "${LOCK_LIB}"
    assert_failure 7
    assert_output "ARGS:--flag|value"
    assert_equal "$(cat "${_log}")" ""

    : >"${_log}"
    run --separate-stderr env PATH="${_mock_bin}:${PATH}" REPO_LOCK_FILE="${_lock_path}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _cmd_armed() { _lock::arm_unlock; return 8; }
            _lock::run_with_lock --disarmed _cmd_armed
        ' _ "${LOCK_LIB}"
    assert_failure 8
    run cat "${_log}"
    assert_output --partial "TIMEOUT:[15][restic][unlock]"
}

@test "lock-traps: Verify run_with_scrubbed_env and _common::run_restic close RESTIC_LOCK_FD while keeping parent lock" {
    local _lock_path="${BATS_TEST_TMPDIR}/sec03.lock"
    local _mock_bin="${BATS_TEST_TMPDIR}/sec03-bin"
    mkdir -p "${_mock_bin}"

    run --separate-stderr env REPO_LOCK_FILE="${_lock_path}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _lock::acquire
            _saved_fd="${RESTIC_LOCK_FD}"
            # Verify run_with_scrubbed_env closes lock FD and unsets lock vars in child
            restic-fleet::common::run-with-scrubbed-env "${BASH}" -c '\''
                printf "ENV=%s|%s|%s\n" \
                    "${RESTIC_LOCK_FD:-<unset>}" \
                    "${_RESTIC_LOCK_OWNER_PID:-<unset>}" \
                    "${_RESTIC_UNLOCK_ARMED:-<unset>}"
                if ( exec 3>&"$1" ) 2>/dev/null; then
                    printf "FD_STATE=OPEN\n"
                else
                    printf "FD_STATE=CLOSED\n"
                fi
            '\'' _ "${_saved_fd}"
            # Verify _common::run_restic closes lock FD and unsets lock vars while preserving RESTIC_FROM_PASSWORD
            RESTIC_FROM_PASSWORD="keep-for-copy" \
                _common::run_restic "${BASH}" -c '\''
                    printf "RESTIC_ENV=%s|%s|%s|%s\n" \
                        "${RESTIC_LOCK_FD:-<unset>}" \
                        "${_RESTIC_LOCK_OWNER_PID:-<unset>}" \
                        "${_RESTIC_UNLOCK_ARMED:-<unset>}" \
                        "${RESTIC_FROM_PASSWORD:-<unset>}"
                    if ( exec 3>&"$1" ) 2>/dev/null; then
                        printf "RESTIC_FD=OPEN\n"
                    else
                        printf "RESTIC_FD=CLOSED\n"
                    fi
                '\'' _ "${_saved_fd}"
            # Parent must still hold the exclusive flock
            if flock -n "$2" true; then
                printf "PARENT_LOCK=LOST\n"
            else
                printf "PARENT_LOCK=HELD\n"
            fi
            _lock::release
        ' _ "${LOCK_LIB}" "${_lock_path}"
    assert_success
    assert_output - <<'EOF'
ENV=<unset>|<unset>|<unset>
FD_STATE=CLOSED
RESTIC_ENV=<unset>|<unset>|<unset>|keep-for-copy
RESTIC_FD=CLOSED
PARENT_LOCK=HELD
EOF
}

@test "lock-traps: Regression: close_lock_fd_in_child preserves child stderr while closing RESTIC_LOCK_FD" {
    local _lock_path="${BATS_TEST_TMPDIR}/fd-stderr.lock"

    run --separate-stderr env "${BASH}" -euo pipefail -c '
        source "$1"
        exec 10>>"$2"
        RESTIC_LOCK_FD=10

        _common::run_restic "${BASH}" -c '\''
            if ( exec 3>&10 ) 2>/dev/null; then
                printf "RESTIC_FD=OPEN\n"
            else
                printf "RESTIC_FD=CLOSED\n"
            fi
            printf "RESTIC_CHILD_STDERR\n" >&2
        '\''
        if ( exec 3>&10 ) 2>/dev/null; then
            printf "PARENT_FD_AFTER_RESTIC=OPEN\n"
        else
            printf "PARENT_FD_AFTER_RESTIC=CLOSED\n"
        fi

        MQTT_PASSWORD="synthetic-mqtt-secret" \
            RESTIC_FROM_PASSWORD="synthetic-from-pass" \
            RESTIC_FROM_PASSWORD_FILE="/tmp/synthetic-pass-file" \
            RESTIC_FROM_PASSWORD_COMMAND="echo synthetic" \
            RESTIC_FROM_KEY_HINT="synthetic-key" \
            restic-fleet::common::run-with-scrubbed-env "${BASH}" -c '\''
                if ( exec 3>&10 ) 2>/dev/null; then
                    printf "SCRUBBED_FD=OPEN\n"
                else
                    printf "SCRUBBED_FD=CLOSED\n"
                fi
                printf "SCRUBBED=%s|%s|%s|%s|%s\n" \
                    "${MQTT_PASSWORD:-<unset>}" \
                    "${RESTIC_FROM_PASSWORD:-<unset>}" \
                    "${RESTIC_FROM_PASSWORD_FILE:-<unset>}" \
                    "${RESTIC_FROM_PASSWORD_COMMAND:-<unset>}" \
                    "${RESTIC_FROM_KEY_HINT:-<unset>}"
                printf "SCRUBBED_CHILD_STDERR\n" >&2
            '\''
        if ( exec 3>&10 ) 2>/dev/null; then
            printf "PARENT_FD_AFTER_SCRUBBED=OPEN\n"
        else
            printf "PARENT_FD_AFTER_SCRUBBED=CLOSED\n"
        fi
        exec 10>&-
    ' _ "${LOCK_LIB}" "${_lock_path}"
    assert_success
    assert_output - <<'EOF'
RESTIC_FD=CLOSED
PARENT_FD_AFTER_RESTIC=OPEN
SCRUBBED_FD=CLOSED
SCRUBBED=<unset>|<unset>|<unset>|<unset>|<unset>
PARENT_FD_AFTER_SCRUBBED=OPEN
EOF
    assert_stderr - <<'EOF'
RESTIC_CHILD_STDERR
SCRUBBED_CHILD_STDERR
EOF
}

@test "lock-traps: Regression: run_internal_stats preserves child stderr while closing RESTIC_LOCK_FD" {
    local _lock_path="${BATS_TEST_TMPDIR}/stats-fd-stderr.lock"
    local _self_bin="${BATS_TEST_TMPDIR}/mock-self-bin"

    write_exec "${_self_bin}" <<EOF
#!${BASH}
if ( exec 3>&10 ) 2>/dev/null; then
    printf 'STATS_FD=OPEN\n'
else
    printf 'STATS_FD=CLOSED\n'
fi
printf 'LOCK_VAR=%s\n' "\${RESTIC_LOCK_FD:-<unset>}"
printf 'FROM_PASS=%s\n' "\${RESTIC_FROM_PASSWORD:-<unset>}"
printf 'STATS_ARGS=%s\n' "\$*"
printf 'STATS_CHILD_STDERR\n' >&2
EOF

    run --separate-stderr env "${BASH}" -euo pipefail -c '
        source "$1"
        exec 10>>"$2"
        flock -n 10
        RESTIC_LOCK_FD=10
        _RF_SELF_BIN="$3"
        RESTIC_FROM_PASSWORD="synthetic-from-pass" \
            _runner::run_internal_stats --clear-from-env --env-file /tmp/synthetic.env
        if ( exec 3>&10 ) 2>/dev/null; then
            printf "PARENT_FD_AFTER_STATS=OPEN\n"
        else
            printf "PARENT_FD_AFTER_STATS=CLOSED\n"
        fi
        if flock -n "$2" true; then
            printf "PARENT_LOCK=LOST\n"
        else
            printf "PARENT_LOCK=HELD\n"
        fi
        exec 10>&-
    ' _ "${LOCK_LIB}" "${_lock_path}" "${_self_bin}"
    assert_success
    assert_output - <<'EOF'
STATS_FD=CLOSED
LOCK_VAR=<unset>
FROM_PASS=<unset>
STATS_ARGS=stats --env-file /tmp/synthetic.env
PARENT_FD_AFTER_STATS=OPEN
PARENT_LOCK=HELD
EOF
    assert_stderr - <<'EOF'
STATS_CHILD_STDERR
EOF
}
