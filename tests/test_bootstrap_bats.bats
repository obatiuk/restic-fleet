#!/usr/bin/env bats

_compute_sha256() {
    local _file="$1"
    local _out
    if command -v sha256sum >/dev/null 2>&1; then
        _out="$(sha256sum -- "${_file}")"
    else
        _out="$(shasum -a 256 -- "${_file}")"
    fi
    printf '%s\n' "${_out%%[[:space:]]*}"
}

_build_fixtures() {
    local _fixtures_dir="$1"
    local _src="${_fixtures_dir}/src"
    mkdir -p \
        "${_src}/bats-core-1.14.0/bin" \
        "${_src}/bats-core-1.14.0/libexec/bats-core" \
        "${_src}/bats-core-1.14.0/lib/bats-core" \
        "${_src}/bats-support-0.3.0/src" \
        "${_src}/bats-assert-2.2.4/src"

    write_exec "${_src}/bats-core-1.14.0/bin/bats" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
    printf 'Bats 1.14.0\n'
    exit 0
fi
printf 'synthetic bats stub\n'
EOF

    write_exec "${_src}/bats-core-1.14.0/libexec/bats-core/bats" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

    printf '# synthetic bats-core lib\n' >"${_src}/bats-core-1.14.0/lib/bats-core/common.bash"

    write_exec "${_src}/bats-core-1.14.0/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
_root="${0%/*}"
_prefix="${1%/}"
install -d -m 755 "${_prefix}/bin" "${_prefix}/libexec/bats-core" "${_prefix}/lib/bats-core"
install -m 755 "${_root}/bin/bats" "${_prefix}/bin/bats"
install -m 755 "${_root}/libexec/bats-core/bats" "${_prefix}/libexec/bats-core/bats"
install -m 644 "${_root}/lib/bats-core/common.bash" "${_prefix}/lib/bats-core/common.bash"
printf 'Installed Bats to %s/bin/bats\n' "${_prefix}"
EOF

    printf '# synthetic bats-support v0.3.0\n' >"${_src}/bats-support-0.3.0/load.bash"
    printf '# synthetic bats-support output\n' >"${_src}/bats-support-0.3.0/src/output.bash"

    printf '# synthetic bats-assert v2.2.4\n' >"${_src}/bats-assert-2.2.4/load.bash"
    printf '# synthetic bats-assert assert\n' >"${_src}/bats-assert-2.2.4/src/assert.bash"

    FIXTURE_CORE_TGZ="${_fixtures_dir}/bats-core-v1.14.0.tar.gz"
    FIXTURE_SUPPORT_TGZ="${_fixtures_dir}/bats-support-v0.3.0.tar.gz"
    FIXTURE_ASSERT_TGZ="${_fixtures_dir}/bats-assert-v2.2.4.tar.gz"

    tar -czf "${FIXTURE_CORE_TGZ}" -C "${_src}" bats-core-1.14.0
    tar -czf "${FIXTURE_SUPPORT_TGZ}" -C "${_src}" bats-support-0.3.0
    tar -czf "${FIXTURE_ASSERT_TGZ}" -C "${_src}" bats-assert-2.2.4

    FIXTURE_CORE_SHA="$(_compute_sha256 "${FIXTURE_CORE_TGZ}")"
    FIXTURE_SUPPORT_SHA="$(_compute_sha256 "${FIXTURE_SUPPORT_TGZ}")"
    FIXTURE_ASSERT_SHA="$(_compute_sha256 "${FIXTURE_ASSERT_TGZ}")"

    export FIXTURE_CORE_TGZ FIXTURE_SUPPORT_TGZ FIXTURE_ASSERT_TGZ
    export FIXTURE_CORE_SHA FIXTURE_SUPPORT_SHA FIXTURE_ASSERT_SHA
}

setup_file() {
    load 'helpers/bats_common'
    _build_fixtures "${BATS_FILE_TMPDIR}/fixtures"
}

setup() {
    load 'helpers/bats_common'
    BOOTSTRAP="${REPO_ROOT}/build/bootstrap-bats.sh"
    CASE_DIR="${BATS_TEST_TMPDIR}/case"
    CASE_BIN="${CASE_DIR}/bin"
    CASE_HOME="${CASE_DIR}/home"
    CASE_TMP="${CASE_DIR}/tmp"
    CASE_PARENT="${CASE_DIR}/repo"
    CASE_PREFIX="${CASE_PARENT}/.tools"
    CASE_LOG="${CASE_DIR}/calls.log"
    mkdir -p "${CASE_HOME}" "${CASE_TMP}" "${CASE_PARENT}"
    : >"${CASE_LOG}"
}

_make_isolated_bin() {
    local _dir="$1"
    shift
    mkdir -p "${_dir}"
    local _cmd _src
    for _cmd in bash mkdir mktemp rm mv cp tar gzip chmod dirname install cat awk env "$@"; do
        _src="$(command -v "${_cmd}" 2>/dev/null || true)"
        if [[ -n "${_src}" ]]; then
            ln -sf "${_src}" "${_dir}/${_cmd}"
        fi
    done
}

_install_mock_downloader() {
    local _bin="$1"
    local _log="$2"
    local _name="$3"
    local _short_out="$4"
    local _long_out="$5"
    local _fail_rc="$6"
    local _tag="${_name^^}"
    {
        printf '#!%s\n' "${BASH}"
        printf 'set -euo pipefail\n'
        printf '_LOG=%q _TAG=%q _SHORT_OUT=%q _LONG_OUT=%q _FAIL_RC=%q\n' \
            "${_log}" "${_tag}" "${_short_out}" "${_long_out}" "${_fail_rc}"
        printf '_CORE=%q _SUPPORT=%q _ASSERT=%q\n' \
            "${FIXTURE_CORE_TGZ}" "${FIXTURE_SUPPORT_TGZ}" "${FIXTURE_ASSERT_TGZ}"
        cat <<'EOF'
printf '%s:' "${_TAG}" >>"${_LOG}"
for _a in "$@"; do
    printf '[%s]' "${_a}" >>"${_LOG}"
done
printf '\n' >>"${_LOG}"

_out=""
_url=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "${_SHORT_OUT}" || "$1" == "${_LONG_OUT}" ]]; then
        _out="$2"
        shift 2
    elif [[ "$1" == "--" ]]; then
        shift
        _url="${1:-}"
        break
    elif [[ "$1" == -* ]]; then
        shift
    else
        _url="$1"
        shift
    fi
done

case "${_url}" in
    "https://github.com/bats-core/bats-core/archive/refs/tags/v1.14.0.tar.gz")
        cp "${_CORE}" "${_out}"
        ;;
    "https://github.com/bats-core/bats-support/archive/refs/tags/v0.3.0.tar.gz")
        cp "${_SUPPORT}" "${_out}"
        ;;
    "https://github.com/bats-core/bats-assert/archive/refs/tags/v2.2.4.tar.gz")
        cp "${_ASSERT}" "${_out}"
        ;;
    *)
        printf 'mock %s: unexpected URL: %s\n' "${_TAG}" "${_url}" >&2
        exit "${_FAIL_RC}"
        ;;
esac
EOF
    } >"${_bin}/${_name}"
    chmod 0755 "${_bin}/${_name}"
}

_install_mock_curl() {
    _install_mock_downloader "$1" "$2" curl -o --output 22
}

_install_mock_wget() {
    _install_mock_downloader "$1" "$2" wget -O --output-document 8
}

_run_bootstrap() {
    local _bin="$1"
    local _home="$2"
    local _tmp="$3"
    shift 3
    env -i PATH="${_bin}" HOME="${_home}" TMPDIR="${_tmp}" "$@"
}

_run_bootstrap_pinned() {
    local _bin="$1"
    local _home="$2"
    local _tmp="$3"
    shift 3
    _run_bootstrap "${_bin}" "${_home}" "${_tmp}" \
        BATS_CORE_SHA256="${FIXTURE_CORE_SHA}" \
        BATS_SUPPORT_SHA256="${FIXTURE_SUPPORT_SHA}" \
        BATS_ASSERT_SHA256="${FIXTURE_ASSERT_SHA}" \
        "$@"
}

_assert_dir_empty() {
    local _dir="$1"
    local _entries
    _entries="$(find "${_dir}" -mindepth 1 -maxdepth 1 2>/dev/null || true)"
    assert_equal "${_entries}" ""
}

_assert_no_staging_dirs() {
    local _parent="$1"
    local _leftover
    _leftover="$(find "${_parent}" -maxdepth 1 -name '.tools-*' 2>/dev/null || true)"
    assert_equal "${_leftover}" ""
}

@test "bootstrap-bats: Verify fresh install with curl and sha256sum installs and cleans temp dirs" {
    _make_isolated_bin "${CASE_BIN}" sha256sum
    _install_mock_curl "${CASE_BIN}" "${CASE_LOG}"

    run --separate-stderr _run_bootstrap_pinned "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"

    assert_success
    refute_output
    assert [ -x "${CASE_PREFIX}/bin/bats" ]
    assert [ -r "${CASE_PREFIX}/lib/bats-support/load.bash" ]
    assert [ -r "${CASE_PREFIX}/lib/bats-assert/load.bash" ]
    assert [ -r "${CASE_PREFIX}/.bats-manifest" ]

    run --separate-stderr "${CASE_PREFIX}/bin/bats" --version
    assert_success
    assert_output "Bats 1.14.0"

    assert_equal "$(wc -l <"${CASE_LOG}" | tr -d ' ')" "3"
    _assert_dir_empty "${CASE_TMP}"
    _assert_no_staging_dirs "${CASE_PARENT}"
}

@test "bootstrap-bats: Verify idempotent rerun skips downloads, repairs missing binary, and --force reinstalls" {
    local _bin_nodl="${CASE_DIR}/bin_nodl"
    _make_isolated_bin "${CASE_BIN}" sha256sum
    _install_mock_curl "${CASE_BIN}" "${CASE_LOG}"
    _make_isolated_bin "${_bin_nodl}" sha256sum

    run --separate-stderr _run_bootstrap_pinned "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"
    assert_success

    : >"${CASE_LOG}"
    run --separate-stderr _run_bootstrap_pinned "${_bin_nodl}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"
    assert_success
    assert_stderr --partial "already installed"
    assert_equal "$(wc -l <"${CASE_LOG}" | tr -d ' ')" "0"

    rm -f -- "${CASE_PREFIX}/bin/bats"
    run --separate-stderr _run_bootstrap_pinned "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"
    assert_success
    assert [ -x "${CASE_PREFIX}/bin/bats" ]
    assert_equal "$(wc -l <"${CASE_LOG}" | tr -d ' ')" "3"

    : >"${CASE_LOG}"
    run --separate-stderr _run_bootstrap_pinned "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}" --force
    assert_success
    assert_equal "$(wc -l <"${CASE_LOG}" | tr -d ' ')" "3"
    assert [ -x "${CASE_PREFIX}/bin/bats" ]
    _assert_no_staging_dirs "${CASE_PARENT}"
}

@test "bootstrap-bats: Verify default pinned checksum rejects mismatched bats-core archive cleanly" {
    _make_isolated_bin "${CASE_BIN}" sha256sum
    _install_mock_curl "${CASE_BIN}" "${CASE_LOG}"

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"

    assert_failure
    assert_stderr --partial "SHA-256 mismatch"
    assert_stderr --partial "bats-core"
    assert_path_absent "${CASE_PREFIX}"
    _assert_dir_empty "${CASE_TMP}"
}

@test "bootstrap-bats: Verify late bats-assert checksum mismatch leaves no partial prefix or staging dirs" {
    local _bad_sha="0000000000000000000000000000000000000000000000000000000000000000"
    _make_isolated_bin "${CASE_BIN}" sha256sum
    _install_mock_curl "${CASE_BIN}" "${CASE_LOG}"

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        BATS_CORE_SHA256="${FIXTURE_CORE_SHA}" \
        BATS_SUPPORT_SHA256="${FIXTURE_SUPPORT_SHA}" \
        BATS_ASSERT_SHA256="${_bad_sha}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"

    assert_failure
    assert_stderr --partial "bats-assert"
    assert_path_absent "${CASE_PREFIX}"
    _assert_no_staging_dirs "${CASE_PARENT}"
    _assert_dir_empty "${CASE_TMP}"
}

@test "bootstrap-bats: Verify failed --force checksum check preserves existing installation" {
    local _bad_sha="0000000000000000000000000000000000000000000000000000000000000000"
    _make_isolated_bin "${CASE_BIN}" sha256sum
    _install_mock_curl "${CASE_BIN}" "${CASE_LOG}"

    run --separate-stderr _run_bootstrap_pinned "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"
    assert_success
    printf 'sentinel\n' >"${CASE_PREFIX}/.sentinel"

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        BATS_CORE_SHA256="${FIXTURE_CORE_SHA}" \
        BATS_SUPPORT_SHA256="${FIXTURE_SUPPORT_SHA}" \
        BATS_ASSERT_SHA256="${_bad_sha}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}" --force

    assert_failure
    assert [ -r "${CASE_PREFIX}/.sentinel" ]
    assert [ -x "${CASE_PREFIX}/bin/bats" ]
    _assert_no_staging_dirs "${CASE_PARENT}"
    _assert_dir_empty "${CASE_TMP}"
}

@test "bootstrap-bats: Verify fallback to wget and shasum -a 256 succeeds" {
    if command -v shasum >/dev/null 2>&1; then
        _make_isolated_bin "${CASE_BIN}" shasum perl
    else
        _make_isolated_bin "${CASE_BIN}"
        local _real_sha256sum
        _real_sha256sum="$(command -v sha256sum)"
        {
            printf '#!%s\n' "${BASH}"
            printf '_REAL_SHA256SUM=%q\n' "${_real_sha256sum}"
            cat <<'EOF'
if [[ "${1:-}" == "-a" && "${2:-}" == "256" ]]; then
    shift 2
    exec "${_REAL_SHA256SUM}" "$@"
fi
exit 2
EOF
        } >"${CASE_BIN}/shasum"
        chmod 0755 "${CASE_BIN}/shasum"
    fi
    _install_mock_wget "${CASE_BIN}" "${CASE_LOG}"

    run --separate-stderr _run_bootstrap_pinned "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"

    assert_success
    assert [ -x "${CASE_PREFIX}/bin/bats" ]
    assert [ -r "${CASE_PREFIX}/lib/bats-support/load.bash" ]
    assert [ -r "${CASE_PREFIX}/lib/bats-assert/load.bash" ]
    assert_equal "$(wc -l <"${CASE_LOG}" | tr -d ' ')" "3"
}

@test "bootstrap-bats: Verify missing curl and wget exits non-zero with actionable error" {
    _make_isolated_bin "${CASE_BIN}" sha256sum

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"

    assert_failure
    assert_stderr --partial "curl"
    assert_stderr --partial "wget"
    assert_path_absent "${CASE_PREFIX}"
}

@test "bootstrap-bats: Verify missing sha256sum and shasum exits non-zero before any downloads" {
    _make_isolated_bin "${CASE_BIN}"
    _install_mock_curl "${CASE_BIN}" "${CASE_LOG}"

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${CASE_PREFIX}"

    assert_failure
    assert_stderr --partial "sha256sum"
    assert_stderr --partial "shasum"
    assert_equal "$(wc -l <"${CASE_LOG}" | tr -d ' ')" "0"
    assert_path_absent "${CASE_PREFIX}"
}

@test "bootstrap-bats: Verify CLI help, invalid flags, unsafe root prefix, and prefix with spaces" {
    _make_isolated_bin "${CASE_BIN}" sha256sum
    _install_mock_curl "${CASE_BIN}" "${CASE_LOG}"

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --help
    assert_success
    assert_output --partial "Usage:"

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --bogus
    assert_failure
    assert_stderr --partial "unknown option"

    run --separate-stderr _run_bootstrap "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix /
    assert_failure

    local _space_prefix="${CASE_DIR}/dir with space/my tools"
    run --separate-stderr _run_bootstrap_pinned "${CASE_BIN}" "${CASE_HOME}" "${CASE_TMP}" \
        "${BOOTSTRAP}" --prefix "${_space_prefix}"
    assert_success
    assert [ -x "${_space_prefix}/bin/bats" ]
    _assert_dir_empty "${CASE_TMP}"
}
