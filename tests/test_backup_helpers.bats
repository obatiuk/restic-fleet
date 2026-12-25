#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    BACKUP_HELPERS_LIB="${REPO_ROOT}/src/bin/restic-fleet"
    BACKUP_MOCK_BIN="${BATS_TEST_TMPDIR}/backup-mock-bin"
    mock_install_uname "${BACKUP_MOCK_BIN}"
    mock_install_hostname "${BACKUP_MOCK_BIN}"
    mock_install_sw_vers "${BACKUP_MOCK_BIN}"
}

_run_detect_os() {
    local -a _env=(PATH="${BACKUP_MOCK_BIN}:${PATH}")
    while [[ $# -gt 0 && "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        _env+=("$1")
        shift
    done
    run --separate-stderr env ${_env[@]+"${_env[@]}"} \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::backup::detect-os-tags
            printf "%s|%s\n" "${BACKUP_TAG_OS_NAME}" "${BACKUP_TAG_OS_VERSION}"
        ' _ "${BACKUP_HELPERS_LIB}"
}

_run_preview() {
    local -a _env=()
    while [[ $# -gt 0 && "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        _env+=("$1")
        shift
    done
    run --separate-stderr env ${_env[@]+"${_env[@]}"} \
        "${BASH}" -euo pipefail -c '
            source "$1"
            shift
            restic-fleet::backup::preview "$@"
        ' _ "${BACKUP_HELPERS_LIB}" "$@"
}

@test "backup: Verify public namespaced API functions are declared on restic-fleet" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        declare -F restic-fleet::backup::detect-os-tags >/dev/null
        declare -F restic-fleet::backup::preview >/dev/null
        declare -F restic-fleet::backup::build-standard-args >/dev/null
        printf "BACKUP_HELPERS_NS_OK\n"
    ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    assert_output "BACKUP_HELPERS_NS_OK"
    refute_stderr
}

@test "backup: Verify detect_os_tags parses Linux os-release, lowercases ID, exports vars, and avoids env pollution" {
    local _no_dsm="${BATS_TEST_TMPDIR}/no-dsm-version"
    local _os_rel="${BATS_TEST_TMPDIR}/os-release-fedora"
    cat >"${_os_rel}" <<'EOF'
# Comment line
NAME="Fedora Linux"
PRETTY_NAME="Fedora Linux 44 (Server Edition)"
ID="Fedora"
VERSION_ID="44"
EOF
    run --separate-stderr env \
        PATH="${BACKUP_MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        "${BASH}" -euo pipefail -c '
            unset PRETTY_NAME ID VERSION_ID BACKUP_TAG_OS_NAME BACKUP_TAG_OS_VERSION
            source "$1"
            restic-fleet::backup::detect-os-tags
            printf "NAME=%s\nVERSION=%s\nENV_NAME=%s\nENV_VERSION=%s\nPOLLUTED=%s\n" \
                "${BACKUP_TAG_OS_NAME}" \
                "${BACKUP_TAG_OS_VERSION}" \
                "$(env | awk -F= '\''$1=="BACKUP_TAG_OS_NAME"{print $2}'\'')" \
                "$(env | awk -F= '\''$1=="BACKUP_TAG_OS_VERSION"{print $2}'\'')" \
                "${PRETTY_NAME:-unset}"
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    assert_output - <<'EOF'
NAME=fedora
VERSION=fedora:44
ENV_NAME=fedora
ENV_VERSION=fedora:44
POLLUTED=unset
EOF
    refute_stderr

    local _os_rel_unquoted="${BATS_TEST_TMPDIR}/os-release-ubuntu"
    printf 'ID=Ubuntu\nVERSION_ID=24.04\n' >"${_os_rel_unquoted}"
    _run_detect_os \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel_unquoted}"
    assert_success
    assert_output "ubuntu|ubuntu:24.04"
    refute_stderr

    local _os_rel_partial="${BATS_TEST_TMPDIR}/os-release-alpine"
    printf "ID='Alpine'\n" >"${_os_rel_partial}"
    _run_detect_os \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel_partial}"
    assert_success
    assert_output "alpine|alpine:unknown"
    refute_stderr

    _run_detect_os \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_no_dsm}" \
        RESTIC_FLEET_OS_RELEASE_FILE="${BATS_TEST_TMPDIR}/missing-os-release"
    assert_success
    assert_output "linux|linux:unknown"
    refute_stderr
}

@test "backup: Verify detect_os_tags parses Synology DSM VERSION and handles missing productversion" {
    local _dsm_ver="${BATS_TEST_TMPDIR}/dsm-VERSION"
    cat >"${_dsm_ver}" <<'EOF'
majorversion="7"
minorversion="3"
productversion="7.3.2"
buildnumber="86009"
EOF
    run --separate-stderr env \
        PATH="${BACKUP_MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_ver}" \
        "${BASH}" -euo pipefail -c '
            unset productversion
            source "$1"
            restic-fleet::backup::detect-os-tags
            printf "%s|%s|%s\n" "${BACKUP_TAG_OS_NAME}" "${BACKUP_TAG_OS_VERSION}" "${productversion:-unset}"
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    assert_output "dsm|dsm:7.3.2|unset"
    refute_stderr

    local _dsm_empty="${BATS_TEST_TMPDIR}/dsm-VERSION-empty"
    printf 'majorversion="7"\n' >"${_dsm_empty}"
    _run_detect_os MOCK_UNAME_S="Linux" RESTIC_FLEET_DSM_VERSION_FILE="${_dsm_empty}"
    assert_success
    assert_output "dsm|dsm:unknown"
    refute_stderr
}

@test "backup: Verify detect_os_tags uses sw_vers on Darwin and falls back cleanly on unknown platforms" {
    _run_detect_os MOCK_UNAME_S="Darwin" MOCK_SW_VERS_VERSION="15.4.1"
    assert_success
    assert_output "macos|macos:15.4.1"
    refute_stderr

    local _no_sw_bin="${BATS_TEST_TMPDIR}/no-sw-vers-bin"
    mock_install_uname "${_no_sw_bin}"
    _run_detect_os PATH="${_no_sw_bin}" MOCK_UNAME_S="Darwin"
    assert_success
    assert_output "macos|macos:unknown"
    refute_stderr

    _run_detect_os MOCK_UNAME_S="FreeBSD"
    assert_success
    assert_output "unknown|unknown:unknown"
    refute_stderr
}

@test "backup: Verify preview expands HOME/XDG, strips comments/slashes, and lists extras" {
    local _fake_home="${BATS_TEST_TMPDIR}/home-alice"
    mkdir -p \
        "${_fake_home}/.cache" \
        "${_fake_home}/.config" \
        "${_fake_home}/.xdg-data" \
        "${_fake_home}/.xdg-state" \
        "${_fake_home}/.xdg-cache" \
        "${_fake_home}/Documents" \
        "${_fake_home}/Downloads" \
        "${_fake_home}/temp_dir" \
        "${_fake_home}/special&dir"

    local _exclude="${BATS_TEST_TMPDIR}/lst.exclude.home"
    cat >"${_exclude}" <<'EOF'
# Leading comment
    # Indented comment

$HOME/.cache/
${HOME}/Downloads///
$XDG_CONFIG_HOME
${XDG_DATA_HOME}/
$XDG_STATE_HOME
${XDG_CACHE_HOME}
  temp_dir/   # inline comment
$HOME/special&dir
EOF

    _run_preview \
        HOME="${_fake_home}" \
        XDG_CONFIG_HOME="${_fake_home}/.config" \
        XDG_DATA_HOME="${_fake_home}/.xdg-data" \
        XDG_STATE_HOME="${_fake_home}/.xdg-state" \
        XDG_CACHE_HOME="${_fake_home}/.xdg-cache" \
        --style plain "${_fake_home}" "${_exclude}" "/etc/hosts" "/etc/fstab"

    local _expected
    _expected="$(
        printf "Top-level backup scope for '%s':\n" "${_fake_home}"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/.cache"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/.config"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/.xdg-cache"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/.xdg-data"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/.xdg-state"
        printf "  [+] %s\n" "${_fake_home}/Documents"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/Downloads"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/special&dir"
        printf "  [-] %-24s (excluded)\n" "${_fake_home}/temp_dir"
        printf "  [+] %s\n" "/etc/hosts"
        printf "  [+] %s\n" "/etc/fstab"
    )"

    assert_success
    assert_output "${_expected}"
    refute_stderr

    local _exclude_default_xdg="${BATS_TEST_TMPDIR}/lst.exclude.default-xdg"
    printf '$XDG_CACHE_HOME\n${XDG_CONFIG_HOME}/\n' >"${_exclude_default_xdg}"
    run --separate-stderr env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_STATE_HOME -u XDG_CACHE_HOME \
        HOME="${_fake_home}" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::backup::preview --style plain "$2" "$3"' \
        _ "${BACKUP_HELPERS_LIB}" "${_fake_home}" "${_exclude_default_xdg}"

    assert_success
    assert_output --partial "[-] ${_fake_home}/.cache"
    assert_output --partial "[-] ${_fake_home}/.config"
    assert_output --partial "[+] ${_fake_home}/Documents"
    refute_stderr
}

@test "backup: Verify preview handles omitted, empty, or dash exclude files and rejects unreadable paths" {
    local _root="${BATS_TEST_TMPDIR}/edge-root"
    mkdir -p "${_root}/alpha" "${_root}/beta"

    local _expected
    _expected="$(
        printf "Top-level backup scope for '%s':\n" "${_root}"
        printf "  [+] %s\n" "${_root}/alpha"
        printf "  [+] %s\n" "${_root}/beta"
    )"

    _run_preview --style plain "${_root}"
    assert_success
    assert_output "${_expected}"
    refute_stderr

    _run_preview --style plain "${_root}" ""
    assert_success
    assert_output "${_expected}"
    refute_stderr

    _run_preview --style plain "${_root}" -
    assert_success
    assert_output "${_expected}"
    refute_stderr

    _run_preview --style plain "${_root}" "${BATS_TEST_TMPDIR}/does-not-exist.exclude"
    assert_failure
    assert_stderr --partial "ERROR:"

    _run_preview --style plain "${BATS_TEST_TMPDIR}/no-such-folder" -
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "backup: Verify preview supports ansi, journald, plain, and auto styling modes" {
    local _root="${BATS_TEST_TMPDIR}/style-root"
    mkdir -p "${_root}/keep" "${_root}/skip"
    local _exclude="${BATS_TEST_TMPDIR}/style.exclude"
    printf 'skip\n' >"${_exclude}"

    local _expected_ansi_line _expected_journal_line
    _expected_ansi_line="$(printf '\033[0;38;5;245m  [-] %-24s (excluded)\033[0m' "${_root}/skip")"
    _expected_journal_line="$(printf '<7>  [-] %-24s (excluded)' "${_root}/skip")"

    _run_preview --style ansi "${_root}" "${_exclude}"
    assert_success
    assert_output --partial "${_expected_ansi_line}"
    assert_output --partial $'\n  [+] '"${_root}/keep"
    refute_stderr

    _run_preview --style journald "${_root}" "${_exclude}"
    assert_success
    assert_output --partial "${_expected_journal_line}"
    refute_output --partial $'\033['
    refute_stderr

    # Auto style when JOURNAL_STREAM matches fd 1
    local _journal_out="${BATS_TEST_TMPDIR}/journal-auto.out"
    : >"${_journal_out}"
    local _fd_id
    _fd_id="$(stat -L -c '%d:%i' "${_journal_out}" 2>/dev/null || stat -L -f '%d:%i' "${_journal_out}")"
    run --separate-stderr env JOURNAL_STREAM="${_fd_id}" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::backup::preview --style auto "$2" "$3" >"$4"' \
        _ "${BACKUP_HELPERS_LIB}" "${_root}" "${_exclude}" "${_journal_out}"
    assert_success
    refute_stderr
    run cat "${_journal_out}"
    assert_output --partial "${_expected_journal_line}"

    # Auto style when JOURNAL_STREAM does not match fd 1
    local _mismatch_out="${BATS_TEST_TMPDIR}/journal-mismatch.out"
    run --separate-stderr env JOURNAL_STREAM="999999:999999" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::backup::preview --style auto "$2" "$3" >"$4"' \
        _ "${BACKUP_HELPERS_LIB}" "${_root}" "${_exclude}" "${_mismatch_out}"
    assert_success
    refute_stderr
    run cat "${_mismatch_out}"
    refute_output --partial "<7>"
    refute_output --partial $'\033['

    # Auto style on real PTY with and without NO_COLOR when util-linux script is available
    if command -v script >/dev/null 2>&1 && script -qec 'true' /dev/null >/dev/null 2>&1; then
        local pty_cmd=""
        local out_color=""
        local out_nocolor=""
        printf -v pty_cmd 'source %q; restic-fleet::backup::preview --style auto %q %q' \
            "${BACKUP_HELPERS_LIB}" "${_root}" "${_exclude}"
        out_color="$(
            env -u NO_COLOR -u JOURNAL_STREAM \
                script -qec "${BASH} -euo pipefail -c $(printf '%q' "${pty_cmd}")" /dev/null
        )"
        out_nocolor="$(
            env -u JOURNAL_STREAM NO_COLOR=1 \
                script -qec "${BASH} -euo pipefail -c $(printf '%q' "${pty_cmd}")" /dev/null
        )"
        assert_equal "$([[ "${out_color}" == *$'\033[0;38;5;245m'* ]] && echo 1 || echo 0)" "1"
        assert_equal "$([[ "${out_nocolor}" == *$'\033[0;38;5;245m'* ]] && echo 1 || echo 0)" "0"
    fi

    _run_preview --style bogus "${_root}" -
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "backup: Verify preview handles --follow-root for symlinked roots and --sudo invocation" {
    local _real_dir="${BATS_TEST_TMPDIR}/real-srv"
    local _link_dir="${BATS_TEST_TMPDIR}/link-srv"
    mkdir -p "${_real_dir}/app" "${_real_dir}/cache"
    ln -s "${_real_dir}" "${_link_dir}"

    local _exclude="${BATS_TEST_TMPDIR}/srv.exclude"
    printf 'cache\n' >"${_exclude}"

    _run_preview --style plain "${_link_dir}" "${_exclude}"
    assert_success
    assert_output "Top-level backup scope for '${_link_dir}':"
    refute_stderr

    _run_preview --follow-root --style plain "${_link_dir}" "${_exclude}"
    assert_success
    assert_output --partial "  [+] ${_link_dir}/app"
    assert_output --partial "  [-] ${_link_dir}/cache"
    refute_stderr

    local _sudo_bin="${BATS_TEST_TMPDIR}/sudo-mock-bin"
    local _sudo_log="${BATS_TEST_TMPDIR}/sudo.log"
    write_exec "${_sudo_bin}/sudo" <<EOF
#!${BASH}
printf '%s\n' "\$*" >>"${_sudo_log}"
exec "\$@"
EOF

    _run_preview PATH="${_sudo_bin}:${PATH}" --follow-root --sudo --style plain "${_link_dir}" "${_exclude}"
    assert_success
    assert_output --partial "  [+] ${_link_dir}/app"
    assert_output --partial "  [-] ${_link_dir}/cache"
    refute_stderr

    run cat "${_sudo_log}"
    assert_output --partial "find -H ${_link_dir} -mindepth 1 -maxdepth 1"
}

@test "backup: Verify build_standard_args auto-detects OS tags and populates standard arg arrays" {
    local _os_rel="${BATS_TEST_TMPDIR}/os-release-std"
    printf 'ID=fedora\nVERSION_ID=44\n' >"${_os_rel}"

    run --separate-stderr env \
        PATH="${BACKUP_MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${BATS_TEST_TMPDIR}/no-dsm" \
        RESTIC_FLEET_OS_RELEASE_FILE="${_os_rel}" \
        MOCK_HOSTNAME="myhost.example.com" \
        "${BASH}" -euo pipefail -c '
            _fmt_arr() {
                local _a
                for _a in "$@"; do
                    printf "[%s]" "${_a}"
                done
                printf "\n"
            }
            unset RESTIC_FLEET_CONF_NAME BACKUP_CONF_NAME REPO_HOST_NAME BACKUP_HOST_NAME \
                BACKUP_TAG_OS_NAME BACKUP_TAG_OS_VERSION BACKUP_EXTRA_TAGS
            export BACKUP_ARGS_BACKUP="stale-exported-scalar"
            declare -A BACKUP_ARGS_FORGET=([stale]="assoc")
            source "$1"
            restic-fleet::backup::build-standard-args --conf-name srv --exclude-file /etc/restic/lst.exclude.srv -- /srv
            for _v in BACKUP_ARGS_BACKUP BACKUP_ARGS_COMPARE BACKUP_ARGS_FORGET BACKUP_ARGS_STATS; do
                _decl="$(declare -p "${_v}")"
                [[ "${_decl}" == "declare -a ${_v}="* ]] || {
                    printf "BAD_DECL=%s\n" "${_decl}" >&2
                    exit 1
                }
            done
            printf "CONF=%s\n" "${RESTIC_FLEET_CONF_NAME}"
            printf "OS=%s|%s\n" "${BACKUP_TAG_OS_NAME}" "${BACKUP_TAG_OS_VERSION}"
            printf "BACKUP="
            _fmt_arr "${BACKUP_ARGS_BACKUP[@]}"
            printf "COMPARE="
            _fmt_arr "${BACKUP_ARGS_COMPARE[@]}"
            printf "FORGET="
            _fmt_arr "${BACKUP_ARGS_FORGET[@]}"
            printf "STATS="
            _fmt_arr "${BACKUP_ARGS_STATS[@]}"
            _exp_scalars="^(RESTIC_FLEET_CONF_NAME|BACKUP_TAG_OS_NAME|BACKUP_TAG_OS_VERSION)="
            _exp_arrays="^BACKUP_ARGS_(BACKUP|COMPARE|FORGET|STATS)="
            printf "EXPORTED_SCALARS=%s\n" "$(env | grep -cE "${_exp_scalars}")"
            printf "EXPORTED_ARRAYS=%s\n" "$(env | grep -cE "${_exp_arrays}" || true)"
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    local _exp=$'CONF=srv\nOS=fedora|fedora:44\n'
    _exp+='BACKUP=[--exclude-caches][--cleanup-cache][--host][myhost]'
    _exp+=$'[--tag][srv,fedora,fedora:44][--iexclude-file][/etc/restic/lst.exclude.srv][/srv]\n'
    _exp+=$'COMPARE=[--host][myhost][--tag][srv,fedora]\n'
    _exp+='FORGET=[--keep-last][10][--keep-daily][7][--keep-weekly][4][--keep-monthly][12][--keep-yearly][5]'
    _exp+=$'[--group-by][host][--host][myhost][--keep-tag][keep][--tag][srv,fedora]\n'
    _exp+=$'STATS=[--host][myhost][--tag][srv,fedora]\n'
    _exp+=$'EXPORTED_SCALARS=3\nEXPORTED_ARRAYS=0'
    assert_output "${_exp}"
    refute_stderr
}

@test "backup: Verify build_standard_args honors custom options, tags, host overrides, and rejects bad args" {
    run --separate-stderr env -u BACKUP_HOST_NAME -u BACKUP_CONF_NAME \
        REPO_HOST_NAME="workstation-01" \
        BACKUP_TAG_OS_NAME="macos" \
        BACKUP_TAG_OS_VERSION="macos:15.4" \
        BACKUP_EXTRA_TAGS="monthly,cold" \
        "${BASH}" -euo pipefail -c '
            _fmt_arr() {
                local _a
                for _a in "$@"; do
                    printf "[%s]" "${_a}"
                done
                printf "\n"
            }
            source "$1"
            restic-fleet::backup::build-standard-args \
                --conf-name home \
                --tag-prefix desktop \
                --exclude-flag --exclude-file \
                --exclude-file /tmp/ex.lst \
                --keep-tag pinned \
                --keep-last 5 \
                --keep-daily 3 \
                --keep-weekly 2 \
                --keep-monthly 6 \
                --keep-yearly 1 \
                -- /home/alice /etc/hosts
            BACKUP_ARGS_BACKUP+=(--one-file-system)
            printf "CONF=%s\n" "${RESTIC_FLEET_CONF_NAME}"
            printf "BACKUP="
            _fmt_arr "${BACKUP_ARGS_BACKUP[@]}"
            printf "COMPARE="
            _fmt_arr "${BACKUP_ARGS_COMPARE[@]}"
            printf "FORGET="
            _fmt_arr "${BACKUP_ARGS_FORGET[@]}"
            printf "STATS="
            _fmt_arr "${BACKUP_ARGS_STATS[@]}"
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    local _exp=$'CONF=home\n'
    _exp+='BACKUP=[--exclude-caches][--cleanup-cache][--host][workstation-01]'
    _exp+='[--tag][desktop,macos,macos:15.4,monthly,cold]'
    _exp+=$'[--exclude-file][/tmp/ex.lst][/home/alice][/etc/hosts][--one-file-system]\n'
    _exp+=$'COMPARE=[--host][workstation-01][--tag][desktop,macos]\n'
    _exp+='FORGET=[--keep-last][5][--keep-daily][3][--keep-weekly][2][--keep-monthly][6][--keep-yearly][1]'
    _exp+=$'[--group-by][host][--host][workstation-01][--keep-tag][pinned][--tag][desktop,macos]\n'
    _exp+='STATS=[--host][workstation-01][--tag][desktop,macos]'
    assert_output "${_exp}"
    refute_stderr

    run --separate-stderr env -u BACKUP_HOST_NAME \
        REPO_HOST_NAME="ignored-host" \
        BACKUP_TAG_OS_NAME="dsm" \
        BACKUP_TAG_OS_VERSION="dsm:7.3" \
        "${BASH}" -euo pipefail -c '
            _fmt_arr() {
                local _a
                for _a in "$@"; do
                    printf "[%s]" "${_a}"
                done
                printf "\n"
            }
            source "$1"
            restic-fleet::backup::build-standard-args \
                --host explicit-host \
                --tag-prefix postgres
            BACKUP_ARGS_BACKUP+=(--stdin-from-command -- pg_dumpall)
            printf "BACKUP="
            _fmt_arr "${BACKUP_ARGS_BACKUP[@]}"
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    local _exp='BACKUP=[--exclude-caches][--cleanup-cache][--host][explicit-host]'
    _exp+='[--tag][postgres,dsm,dsm:7.3][--stdin-from-command][--][pg_dumpall]'
    assert_output "${_exp}"
    refute_stderr

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::build-standard-args --conf-name srv --extra-backup-args --one-file-system' \
        _ "${BACKUP_HELPERS_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial -- "--extra-backup-args"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::build-standard-args --conf-name srv --extra-backup-args=--one-file-system' \
        _ "${BACKUP_HELPERS_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_stderr --partial -- "--extra-backup-args"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::build-standard-args --conf-name srv --keep-daily abc -- /srv' \
        _ "${BACKUP_HELPERS_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::build-standard-args --unknown-flag foo' \
        _ "${BACKUP_HELPERS_LIB}"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "backup: Regression: build_standard_args defaults to --group-by host and validates --group-by overrides" {
    run --separate-stderr env -u BACKUP_HOST_NAME \
        REPO_HOST_NAME="myhost" \
        BACKUP_TAG_OS_NAME="fedora" \
        BACKUP_TAG_OS_VERSION="fedora:42" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::backup::build-standard-args --conf-name srv -- /srv
            printf "DEFAULT=%s\n" "${BACKUP_ARGS_FORGET[*]}"
            restic-fleet::backup::build-standard-args --conf-name srv --group-by host,paths -- /srv
            printf "SPACE=%s\n" "${BACKUP_ARGS_FORGET[*]}"
            restic-fleet::backup::build-standard-args --conf-name srv --group-by=host,tags -- /srv
            printf "EQUALS=%s\n" "${BACKUP_ARGS_FORGET[*]}"
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    local _exp='DEFAULT=--keep-last 10 --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 5 '
    _exp+=$'--group-by host --host myhost --keep-tag keep --tag srv,fedora\n'
    _exp+='SPACE=--keep-last 10 --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 5 '
    _exp+=$'--group-by host,paths --host myhost --keep-tag keep --tag srv,fedora\n'
    _exp+='EQUALS=--keep-last 10 --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 5 '
    _exp+='--group-by host,tags --host myhost --keep-tag keep --tag srv,fedora'
    assert_output "${_exp}"
    refute_stderr

    local _flag
    for _flag in '--group-by ""' '--group-by=' '--group-by'; do
        run --separate-stderr env -u BACKUP_HOST_NAME \
            REPO_HOST_NAME="myhost" \
            BACKUP_TAG_OS_NAME="fedora" \
            BACKUP_TAG_OS_VERSION="fedora:42" \
            "${BASH}" -euo pipefail -c \
                "source \"\$1\"; restic-fleet::backup::build-standard-args --conf-name srv ${_flag}" \
            _ "${BACKUP_HELPERS_LIB}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done
}

@test "backup: Regression: preview unescapes leading and path hash excludes" {
    local _root="${BATS_TEST_TMPDIR}/dsm-srv"
    mkdir -p "${_root}/#recycle" "${_root}/#other" "${_root}/app" "${_root}/special&dir"

    local _exc_comments="${BATS_TEST_TMPDIR}/lst.exclude.comments"
    cat >"${_exc_comments}" <<'EOF'
# comment line
    # indented comment
#recycle
special&dir
EOF
    local _exp_comments
    _exp_comments="$(
        printf "Top-level backup scope for '%s':\n" "${_root}"
        printf "  [+] %s\n" "${_root}/#other"
        printf "  [+] %s\n" "${_root}/#recycle"
        printf "  [+] %s\n" "${_root}/app"
        printf "  [-] %-24s (excluded)\n" "${_root}/special&dir"
    )"
    _run_preview --style plain "${_root}" "${_exc_comments}"
    assert_success
    assert_output "${_exp_comments}"
    refute_stderr

    local _exc_bracket="${BATS_TEST_TMPDIR}/lst.exclude.bracket"
    cat >"${_exc_bracket}" <<'EOF'
# comment line
#other
[#]recycle   # Synology DSM trash
special&dir
EOF
    local _exp_recycle_and_special
    _exp_recycle_and_special="$(
        printf "Top-level backup scope for '%s':\n" "${_root}"
        printf "  [+] %s\n" "${_root}/#other"
        printf "  [-] %-24s (excluded)\n" "${_root}/#recycle"
        printf "  [+] %s\n" "${_root}/app"
        printf "  [-] %-24s (excluded)\n" "${_root}/special&dir"
    )"
    _run_preview --style plain "${_root}" "${_exc_bracket}"
    assert_success
    assert_output "${_exp_recycle_and_special}"
    refute_stderr

    local _exp_recycle_only
    _exp_recycle_only="$(
        printf "Top-level backup scope for '%s':\n" "${_root}"
        printf "  [+] %s\n" "${_root}/#other"
        printf "  [-] %-24s (excluded)\n" "${_root}/#recycle"
        printf "  [+] %s\n" "${_root}/app"
        printf "  [+] %s\n" "${_root}/special&dir"
    )"

    local _exc_backslash="${BATS_TEST_TMPDIR}/lst.exclude.backslash"
    printf '# comment line\n  \\#recycle   # backslash-escaped hash\n' >"${_exc_backslash}"
    _run_preview --style plain "${_root}" "${_exc_backslash}"
    assert_success
    assert_output "${_exp_recycle_only}"
    refute_stderr

    local _exc_path_bracket="${BATS_TEST_TMPDIR}/lst.exclude.path-bracket"
    printf '# comment line\n%s/[#]recycle/   # full path bracket form\n' "${_root}" >"${_exc_path_bracket}"
    _run_preview --style plain "${_root}" "${_exc_path_bracket}"
    assert_success
    assert_output "${_exp_recycle_only}"
    refute_stderr

    local _exc_path_backslash="${BATS_TEST_TMPDIR}/lst.exclude.path-backslash"
    printf '# comment line\n%s/\\#recycle   # full path backslash form\n' "${_root}" >"${_exc_path_backslash}"
    _run_preview --style plain "${_root}" "${_exc_path_backslash}"
    assert_success
    assert_output "${_exp_recycle_only}"
    refute_stderr
}

@test "backup: Verify preview fails fast on unsupported variable syntax in exclude files" {
    local _root="${BATS_TEST_TMPDIR}/bad-var-root"
    mkdir -p "${_root}/keep"

    local _entry _bad_file="${BATS_TEST_TMPDIR}/bad.exclude"
    for _entry in '$HOME_EXTRA/Documents' '${UNKNOWN_VAR}/x' '${}' '/tmp/price$100' '/tmp/end$'; do
        printf '%s\n' "${_entry}" >"${_bad_file}"
        _run_preview --style plain "${_root}" "${_bad_file}"
        assert_failure
        assert_stderr --partial "ERROR:"
    done
}

@test "backup: Verify detect_os_tags ignores RESTIC_FLEET_SW_VERS_BIN and handles failing sw_vers" {
    local _fake_sw="${BATS_TEST_TMPDIR}/fake-sw-vers"
    write_exec "${_fake_sw}" <<EOF
#!${BASH}
printf '99.9.9\n'
EOF

    _run_detect_os MOCK_UNAME_S="Darwin" MOCK_SW_VERS_VERSION="15.4.1" \
        RESTIC_FLEET_SW_VERS_BIN="${_fake_sw}"
    assert_success
    assert_output "macos|macos:15.4.1"
    refute_stderr

    _run_detect_os MOCK_UNAME_S="Darwin" MOCK_SW_VERS_VERSION="15.4.1" \
        RESTIC_FLEET_SW_VERS_BIN="${BATS_TEST_TMPDIR}/missing-sw-vers"
    assert_success
    assert_output "macos|macos:15.4.1"
    refute_stderr

    local _no_sw_bin="${BATS_TEST_TMPDIR}/isolated-no-sw-vers"
    mock_install_uname "${_no_sw_bin}"
    _run_detect_os PATH="${_no_sw_bin}" MOCK_UNAME_S="Darwin" \
        RESTIC_FLEET_SW_VERS_BIN="${_fake_sw}"
    assert_success
    assert_output "macos|macos:unknown"
    refute_stderr

    _run_detect_os MOCK_UNAME_S="Darwin" MOCK_SW_VERS_EXIT=1
    assert_success
    assert_output "macos|macos:unknown"
    refute_stderr

    _run_detect_os MOCK_UNAME_S="Darwin" MOCK_SW_VERS_VERSION=$'  \r'
    assert_success
    assert_output "macos|macos:unknown"
    refute_stderr
}

@test "backup: Regression: build_standard_args keeps exclude-file and target paths with spaces intact" {
    run --separate-stderr env -u BACKUP_HOST_NAME \
        REPO_HOST_NAME="alice-mac" \
        BACKUP_TAG_OS_NAME="macos" \
        BACKUP_TAG_OS_VERSION="macos:15.4" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::backup::build-standard-args \
                --conf-name home \
                --exclude-file "/Users/alice/My Config/lst.exclude.home" \
                -- \
                "/Users/alice/My Documents" \
                "/Users/alice/Library/Application Support" \
                "/Users/alice/Wildcard * [Dir]"
            restic-fleet::common::require-array BACKUP_ARGS_BACKUP
            restic-fleet::common::require-array BACKUP_ARGS_COMPARE
            restic-fleet::common::require-array BACKUP_ARGS_FORGET
            restic-fleet::common::require-array BACKUP_ARGS_STATS
            printf "LEN=%d\n" "${#BACKUP_ARGS_BACKUP[@]}"
            for _item in "${BACKUP_ARGS_BACKUP[@]}"; do
                printf "[%s]\n" "${_item}"
            done
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    refute_stderr
    assert_output - <<'EOF'
LEN=11
[--exclude-caches]
[--cleanup-cache]
[--host]
[alice-mac]
[--tag]
[home,macos,macos:15.4]
[--iexclude-file]
[/Users/alice/My Config/lst.exclude.home]
[/Users/alice/My Documents]
[/Users/alice/Library/Application Support]
[/Users/alice/Wildcard * [Dir]]
EOF
}

@test "backup: Verify create_stage_dir creates 0700 dir, sets BACKUP_STAGE_DIR, and registers cleanup" {
    local _xdg_rt="${BATS_TEST_TMPDIR}/xdg-runtime"
    mkdir -m 0700 "${_xdg_rt}"

    run --separate-stderr env \
        XDG_RUNTIME_DIR="${_xdg_rt}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            source "$2"
            _config::reset_state
            unset BACKUP_STAGE_DIR
            restic-fleet::backup::create-stage-dir postgres
            _first="${BACKUP_STAGE_DIR}"
            printf "DIR=%s\n" "${_first}"
            printf "COUNT=%d\n" "${#BACKUP_TEMP_FILES[@]}"
            printf "REG=%s\n" "${BACKUP_TEMP_FILES[0]}"
            printf "ROOT_MODE=%s\n" "$(stat -c "%a" "${_first%/*}" 2>/dev/null || stat -f "%Lp" "${_first%/*}")"
            printf "DIR_MODE=%s\n" "$(stat -c "%a" "${_first}" 2>/dev/null || stat -f "%Lp" "${_first}")"
            restic-fleet::backup::create-stage-dir openwrt-r1
            printf "DEF_DIR=%s\n" "${BACKUP_STAGE_DIR}"
            printf "COUNT2=%d\n" "${#BACKUP_TEMP_FILES[@]}"
            printf "REG2=%s\n" "${BACKUP_TEMP_FILES[1]}"
            _config::cleanup_temp_files
            [[ ! -e "${_first}" && ! -e "${BACKUP_STAGE_DIR}" && -d "${_first%/*}" ]]
            printf "CLEANUP_OK=1\n"
        ' _ "${REPO_ROOT}/src/bin/restic-fleet" "${BACKUP_HELPERS_LIB}"

    assert_success
    refute_stderr
    assert_output - <<EOF
DIR=${_xdg_rt}/restic-fleet-stage/postgres
COUNT=1
REG=${_xdg_rt}/restic-fleet-stage/postgres
ROOT_MODE=700
DIR_MODE=700
DEF_DIR=${_xdg_rt}/restic-fleet-stage/openwrt-r1
COUNT2=2
REG2=${_xdg_rt}/restic-fleet-stage/openwrt-r1
CLEANUP_OK=1
EOF
}

@test "backup: Verify create_stage_dir skips world-writable dirs, handles unset HOME, and works without config API" {
    local _ww_rt="${BATS_TEST_TMPDIR}/world-writable-rt"
    local _cache_home="${BATS_TEST_TMPDIR}/cache-home"
    mkdir -m 0777 "${_ww_rt}"
    chmod 0777 "${_ww_rt}"
    mkdir -m 0700 "${_cache_home}"

    run --separate-stderr env \
        XDG_RUNTIME_DIR="${_ww_rt}" \
        XDG_CACHE_HOME="${_cache_home}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::backup::create-stage-dir openwrt-router1
            printf "%s\n" "${BACKUP_STAGE_DIR}"
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_success
    refute_stderr
    assert_output "${_cache_home}/restic-fleet-stage/openwrt-router1"

    run --separate-stderr env \
        -u XDG_RUNTIME_DIR \
        -u XDG_CACHE_HOME \
        -u HOME \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::backup::create-stage-dir postgres
        ' _ "${BACKUP_HELPERS_LIB}"

    assert_failure
    assert_stderr --partial "ERROR: No writable non-world-writable staging directory found."
    refute_stderr --partial "unbound variable"
}

@test "backup: Verify create_stage_dir validates args, tightens 0755 dirs, and refuses symlink dirs" {
    local _xdg_rt="${BATS_TEST_TMPDIR}/xdg-runtime-val"
    local _outside="${BATS_TEST_TMPDIR}/outside"
    mkdir -m 0700 "${_xdg_rt}" "${_outside}"

    run --separate-stderr env \
        XDG_RUNTIME_DIR="${_xdg_rt}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            declare -F restic-fleet::backup::create-stage-dir >/dev/null
            _err=""
            for _bad_name in "" "." ".." "../escape" "a/b" "-leading" "has space" "bad\$name"; do
                if _err="$(restic-fleet::backup::create-stage-dir "${_bad_name}" 2>&1)"; then
                    printf "UNEXPECTED_NAME_OK=%s\n" "${_bad_name}"
                    exit 1
                fi
                [[ "${_err}" == *"ERROR:"* ]] || { printf "BAD_NAME_ERR=%s\n" "${_err}"; exit 1; }
            done
            if _err="$(restic-fleet::backup::create-stage-dir valid-name valid_var 2>&1)"; then
                printf "UNEXPECTED_EXTRA_ARG_OK\n"
                exit 1
            fi
            [[ "${_err}" == *"ERROR:"* ]] || { printf "BAD_EXTRA_ERR=%s\n" "${_err}"; exit 1; }
            if _err="$(restic-fleet::backup::create-stage-dir 2>&1)"; then
                printf "UNEXPECTED_NO_ARG_OK\n"
                exit 1
            fi
            [[ "${_err}" == *"ERROR:"* ]] || { printf "BAD_NO_ARG_ERR=%s\n" "${_err}"; exit 1; }
            mkdir -p "$2/restic-fleet-stage"
            chmod 0755 "$2/restic-fleet-stage"
            ln -s "$3" "$2/restic-fleet-stage/sym-leaf"
            if _err="$(restic-fleet::backup::create-stage-dir sym-leaf 2>&1)"; then
                printf "UNEXPECTED_LEAF_SYMLINK_OK\n"
                exit 1
            fi
            [[ "${_err}" == *"ERROR: Unsafe staging directory:"* ]] || { printf "BAD_LEAF_ERR=%s\n" "${_err}"; exit 1; }
            rm -rf "$2/restic-fleet-stage"
            ln -s "$3" "$2/restic-fleet-stage"
            if _err="$(restic-fleet::backup::create-stage-dir safe-name 2>&1)"; then
                printf "UNEXPECTED_ROOT_SYMLINK_OK\n"
                exit 1
            fi
            [[ "${_err}" == *"ERROR: Unsafe staging directory:"* ]] || { printf "BAD_ROOT_ERR=%s\n" "${_err}"; exit 1; }
            rm -f "$2/restic-fleet-stage"
            mkdir -m 0755 "$2/restic-fleet-stage" "$2/restic-fleet-stage/tighten"
            chmod 0755 "$2/restic-fleet-stage" "$2/restic-fleet-stage/tighten"
            restic-fleet::backup::create-stage-dir tighten
            _rm="$(stat -c "%a" "$2/restic-fleet-stage" 2>/dev/null || stat -f "%Lp" "$2/restic-fleet-stage")"
            _lm="$(stat -c "%a" "${BACKUP_STAGE_DIR}" 2>/dev/null || stat -f "%Lp" "${BACKUP_STAGE_DIR}")"
            printf "TIGHT_ROOT=%s\n" "${_rm}"
            printf "TIGHT_LEAF=%s\n" "${_lm}"
            printf "ALL_REJECTED\n"
        ' _ "${BACKUP_HELPERS_LIB}" "${_xdg_rt}" "${_outside}"

    assert_success
    refute_stderr
    assert_output - <<'EOF'
TIGHT_ROOT=700
TIGHT_LEAF=700
ALL_REJECTED
EOF
}

@test "backup: Regression: preview and create_stage_dir handle BSD stat and chmod syntax" {
    local _mock_bin="${BATS_TEST_TMPDIR}/bsd-bin"
    local _root="${BATS_TEST_TMPDIR}/bsd-root"
    local _exclude="${BATS_TEST_TMPDIR}/bsd.exclude"
    local _out="${BATS_TEST_TMPDIR}/bsd-journal.out"
    local _xdg_rt="${BATS_TEST_TMPDIR}/bsd-xdg-rt"
    local _chmod_log="${BATS_TEST_TMPDIR}/bsd-chmod.log"
    local _real_stat _real_chmod
    _real_stat="$(command -v stat)"
    _real_chmod="$(command -v chmod)"

    mkdir -p "${_mock_bin}" "${_root}"
    mkdir -m 0700 "${_xdg_rt}"
    printf 'skip\n' >"${_root}/skip"
    printf 'skip\n' >"${_exclude}"
    : >"${_out}"
    : >"${_chmod_log}"

    cat >"${_mock_bin}/stat" <<EOF
#!${BASH}
if [[ "\${1:-}" == "-L" && "\${2:-}" == "-c" ]]; then
    printf 'stat: illegal option -- c\n' >&2
    exit 1
fi
if [[ "\${1:-}" == "-f" && "\${2:-}" == "%d:%i" && \$# -eq 2 ]]; then
    if [[ -e /proc/self/fd/0 ]]; then
        "${_real_stat}" -L -c '%d:%i' /proc/self/fd/0
        exit \$?
    fi
    exec "${_real_stat}" "\$@"
fi
if [[ "\${1:-}" == "-L" && "\${2:-}" == "-f" && "\${3:-}" == "%d:%i" && "\${4:-}" == /dev/fd/* ]]; then
    printf '999:999\n'
    exit 0
fi
exec "${_real_stat}" "\$@"
EOF
    cat >"${_mock_bin}/chmod" <<EOF
#!${BASH}
printf '%s\n' "\$*" >>"${_chmod_log}"
if [[ "\${1:-}" != "--" && "\${2:-}" == "--" ]]; then
    printf 'chmod: --: No such file or directory\n' >&2
    exit 1
fi
exec "${_real_chmod}" "\$@"
EOF
    chmod 0755 "${_mock_bin}/stat" "${_mock_bin}/chmod"

    local _fd_id _expected_journal_line
    _fd_id="$("${_real_stat}" -L -c '%d:%i' "${_out}" 2>/dev/null || "${_real_stat}" -L -f '%d:%i' "${_out}")"
    _expected_journal_line="$(printf '<7>  [-] %-24s (excluded)' "${_root}/skip")"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" JOURNAL_STREAM="${_fd_id}" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::backup::preview --style auto "$2" "$3" >"$4"' \
        _ "${BACKUP_HELPERS_LIB}" "${_root}" "${_exclude}" "${_out}"
    assert_success
    refute_stderr
    run cat "${_out}"
    assert_output --partial "${_expected_journal_line}"

    run --separate-stderr env PATH="${_mock_bin}:${PATH}" XDG_RUNTIME_DIR="${_xdg_rt}" \
        "${BASH}" -euo pipefail -c 'source "$1"; restic-fleet::backup::create-stage-dir bsd-case' \
        _ "${BACKUP_HELPERS_LIB}"
    assert_success
    refute_stderr
    run cat "${_chmod_log}"
    assert_line "-- 0700 ${_xdg_rt}/restic-fleet-stage"
    assert_line "-- 0700 ${_xdg_rt}/restic-fleet-stage/bsd-case"
}

@test "backup: Verify build_standard_args supports repeatable --exclude-file in order and skips empty values" {
    local _ef1="${BATS_TEST_TMPDIR}/lst.exclude.root"
    local _ef2="${BATS_TEST_TMPDIR}/lst.exclude.opt"
    local _ef3="${BATS_TEST_TMPDIR}/lst.exclude.etc"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_TAG_OS_NAME="fedora"
        BACKUP_TAG_OS_VERSION="fedora:44"
        restic-fleet::backup::build-standard-args \
            --conf-name system \
            --host myhost \
            --exclude-file "$2" \
            --exclude-file="" \
            --exclude-file="$3" \
            --exclude-file "" \
            --exclude-file "$4" \
            /root /opt /etc
        printf "[%s]\n" "${BACKUP_ARGS_BACKUP[@]}"
    ' _ "${BACKUP_HELPERS_LIB}" "${_ef1}" "${_ef2}" "${_ef3}"
    assert_success
    refute_stderr
    assert_output - <<EOF
[--exclude-caches]
[--cleanup-cache]
[--host]
[myhost]
[--tag]
[system,fedora,fedora:44]
[--iexclude-file]
[${_ef1}]
[--iexclude-file]
[${_ef2}]
[--iexclude-file]
[${_ef3}]
[/root]
[/opt]
[/etc]
EOF

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_TAG_OS_NAME="fedora"
        BACKUP_TAG_OS_VERSION="fedora:44"
        restic-fleet::backup::build-standard-args \
            --conf-name system \
            --host myhost \
            --exclude-flag --exclude-file \
            --exclude-file "$2" \
            --exclude-file="" \
            --exclude-file="$3" \
            /root /opt
        printf "[%s]\n" "${BACKUP_ARGS_BACKUP[@]}"
    ' _ "${BACKUP_HELPERS_LIB}" "${_ef1}" "${_ef2}"
    assert_success
    refute_stderr
    assert_output - <<EOF
[--exclude-caches]
[--cleanup-cache]
[--host]
[myhost]
[--tag]
[system,fedora,fedora:44]
[--exclude-file]
[${_ef1}]
[--exclude-file]
[${_ef2}]
[/root]
[/opt]
EOF
}

@test "backup: Verify preview --home overrides HOME and unset XDG defaults without mutating caller HOME" {
    local _caller_home="${BATS_TEST_TMPDIR}/caller-home"
    local _alt_home="${BATS_TEST_TMPDIR}/alt-root"
    local _explicit_xdg="${BATS_TEST_TMPDIR}/explicit-xdg"
    local _exclude="${BATS_TEST_TMPDIR}/lst.exclude"

    mkdir -p \
        "${_caller_home}" \
        "${_alt_home}/cache" \
        "${_alt_home}/keep" \
        "${_alt_home}/.config/cfg" \
        "${_alt_home}/.config/keep" \
        "${_explicit_xdg}/cfg" \
        "${_explicit_xdg}/keep"

    cat >"${_exclude}" <<'EOF'
$HOME/cache
$XDG_CONFIG_HOME/cfg
EOF

    # 1. --home <dir> expands $HOME and unset XDG_CONFIG_HOME without mutating caller HOME
    run --separate-stderr env \
        -u XDG_CONFIG_HOME \
        HOME="${_caller_home}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::backup::preview --style plain --home "$2" "$2" "$3"
            restic-fleet::backup::preview --style plain --home "$2" "$2/.config" "$3"
            printf "AFTER_HOME=%s\n" "${HOME}"
        ' _ "${BACKUP_HELPERS_LIB}" "${_alt_home}" "${_exclude}"
    assert_success
    refute_stderr
    assert_output --partial "[-] ${_alt_home}/cache"
    assert_output --partial "(excluded)"
    assert_output --partial "[+] ${_alt_home}/keep"
    assert_output --partial "[-] ${_alt_home}/.config/cfg"
    assert_output --partial "[+] ${_alt_home}/.config/keep"
    assert_line "AFTER_HOME=${_caller_home}"

    # 2. --home=<dir> preserves explicitly exported XDG_CONFIG_HOME
    run --separate-stderr env \
        HOME="${_caller_home}" \
        XDG_CONFIG_HOME="${_explicit_xdg}" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            restic-fleet::backup::preview --style plain --home="$2" "$2" "$4"
            restic-fleet::backup::preview --style plain --home="$2" "$2/.config" "$4"
            restic-fleet::backup::preview --style plain --home="$2" "$3" "$4"
            printf "AFTER_HOME=%s\n" "${HOME}"
        ' _ "${BACKUP_HELPERS_LIB}" "${_alt_home}" "${_explicit_xdg}" "${_exclude}"
    assert_success
    refute_stderr
    assert_output --partial "[-] ${_alt_home}/cache"
    assert_output --partial "[+] ${_alt_home}/.config/cfg"
    assert_output --partial "[-] ${_explicit_xdg}/cfg"
    assert_line "AFTER_HOME=${_caller_home}"

    # 3. Missing or empty --home fails fast with exit 1
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::preview --home' _ "${BACKUP_HELPERS_LIB}"
    assert_failure 1
    assert_stderr --partial "--home"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::preview --home "" "$2" "$3"' \
        _ "${BACKUP_HELPERS_LIB}" "${_alt_home}" "${_exclude}"
    assert_failure 1
    assert_stderr --partial "--home"

    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::preview --home= "$2" "$3"' \
        _ "${BACKUP_HELPERS_LIB}" "${_alt_home}" "${_exclude}"
    assert_failure 1
    assert_stderr --partial "--home"
}

@test "backup: Verify replace_tag updates a single --tag option across targets and ignores args after --" {
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_ARGS_BACKUP=(
            --host myhost
            --tag "home,fedora,fedora:43"
            --stdin-from-command -- curl --tag ignored-flag
        )
        BACKUP_ARGS_COMPARE=(--host myhost --tag=home,fedora)
        BACKUP_ARGS_FORGET=(--keep-last 10 --group-by host --host myhost --tag home,fedora)
        BACKUP_ARGS_STATS=(--host myhost --tag home,fedora)

        restic-fleet::backup::replace-tag backup home fedora "my tag"
        _cmp_tags=(home fedora "fedora:43")
        restic-fleet::backup::replace-tag compare "${_cmp_tags[@]}"
        restic-fleet::backup::replace-tag forget "stream,openwrt,openwrt:24.10"
        restic-fleet::backup::replace-tag stats home fedora "fedora:43"

        printf "B=[%s]\n" "${BACKUP_ARGS_BACKUP[@]}"
        printf "C=[%s]\n" "${BACKUP_ARGS_COMPARE[@]}"
        printf "F=[%s]\n" "${BACKUP_ARGS_FORGET[@]}"
        printf "S=[%s]\n" "${BACKUP_ARGS_STATS[@]}"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_success
    refute_stderr
    assert_output - <<'EOF'
B=[--host]
B=[myhost]
B=[--tag]
B=[home,fedora,my tag]
B=[--stdin-from-command]
B=[--]
B=[curl]
B=[--tag]
B=[ignored-flag]
C=[--host]
C=[myhost]
C=[--tag=home,fedora,fedora:43]
F=[--keep-last]
F=[10]
F=[--group-by]
F=[host]
F=[--host]
F=[myhost]
F=[--tag]
F=[stream,openwrt,openwrt:24.10]
S=[--host]
S=[myhost]
S=[--tag]
S=[home,fedora,fedora:43]
EOF
}

@test "backup: Verify replace_tag fails closed without mutating target array on invalid inputs" {
    # Wrong arg count (missing tag value)
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::replace-tag compare' _ "${BACKUP_HELPERS_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"

    # Invalid target name
    run --separate-stderr "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::replace-tag prune "home,fedora"' _ "${BACKUP_HELPERS_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"

    # Empty tag value (single or within variadic list)
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_ARGS_COMPARE=(--host myhost --tag home)
        if restic-fleet::backup::replace-tag compare ""; then
            exit 99
        fi
        if restic-fleet::backup::replace-tag compare home "" fedora; then
            exit 98
        fi
        printf "[%s]\n" "${BACKUP_ARGS_COMPARE[@]}"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_success
    assert_stderr --partial "ERROR:"
    assert_output - <<'EOF'
[--host]
[myhost]
[--tag]
[home]
EOF

    # Unset array
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        unset -v BACKUP_ARGS_STATS
        restic-fleet::backup::replace-tag stats "home,fedora"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"

    # Scalar (non-array) variable
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_ARGS_STATS="--host myhost --tag home"
        restic-fleet::backup::replace-tag stats "home,fedora"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"

    # Empty array / zero --tag options / only --tag after --
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_ARGS_STATS=()
        restic-fleet::backup::replace-tag stats "home,fedora"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_failure 1
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_ARGS_COMPARE=(--host myhost -- --tag ignored)
        if restic-fleet::backup::replace-tag compare "home,fedora"; then
            exit 99
        fi
        printf "[%s]\n" "${BACKUP_ARGS_COMPARE[@]}"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_success
    assert_stderr --partial "ERROR:"
    assert_output - <<'EOF'
[--host]
[myhost]
[--]
[--tag]
[ignored]
EOF

    # Multiple --tag options fail without mutating array
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_ARGS_FORGET=(--host myhost --tag home --tag=fedora)
        if restic-fleet::backup::replace-tag forget "home,fedora"; then
            exit 99
        fi
        printf "[%s]\n" "${BACKUP_ARGS_FORGET[@]}"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_success
    assert_stderr --partial "ERROR:"
    assert_output - <<'EOF'
[--host]
[myhost]
[--tag]
[home]
[--tag=fedora]
EOF

    # Dangling --tag with no value fails without mutating array
    run --separate-stderr "${BASH}" -euo pipefail -c '
        source "$1"
        BACKUP_ARGS_BACKUP=(--host myhost --tag)
        if restic-fleet::backup::replace-tag backup "home,fedora"; then
            exit 99
        fi
        printf "[%s]\n" "${BACKUP_ARGS_BACKUP[@]}"
    ' _ "${BACKUP_HELPERS_LIB}"
    assert_success
    assert_stderr --partial "ERROR:"
    assert_output - <<'EOF'
[--host]
[myhost]
[--tag]
EOF
}

@test "backup: Verify preview suppresses output under RESTIC_FLEET_QUIET=1 while still validating inputs" {
    local _root="${BATS_TEST_TMPDIR}/quiet-root"
    mkdir -p "${_root}/keep"

    run --separate-stderr env RESTIC_FLEET_QUIET=1 "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::preview --style plain "$2" -' \
        _ "${BACKUP_HELPERS_LIB}" "${_root}"
    assert_success
    refute_output
    refute_stderr

    run --separate-stderr env RESTIC_FLEET_QUIET=1 "${BASH}" -euo pipefail -c \
        'source "$1"; restic-fleet::backup::preview --style plain "$2" "$3"' \
        _ "${BACKUP_HELPERS_LIB}" "${_root}" "${_root}/missing-exclude"
    assert_failure 1
    assert_stderr --partial "ERROR:"
}
