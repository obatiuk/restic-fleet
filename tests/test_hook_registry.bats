#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    FLEET_BIN="${REPO_ROOT}/src/bin/restic-fleet"
    NM_ONLINE_LIB="${REPO_ROOT}/src/lib/extensions/nm-online.sh"
}

@test "hook-registry: Verify register accepts all 8 slots, deduplicates, and runs FIFO" {
    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        _order=()
        _cb_a() { _order+=("a:${1:-}"); }
        _cb_b() { _order+=("b:${1:-}"); }
        for _slot in \
            phase::prereq phase::setup \
            gate::host gate::online gate::custom \
            phase::verify on::event on::alert; do
            restic-fleet::hook::register "${_slot}" _cb_a
            restic-fleet::hook::register "${_slot}" _cb_b
            restic-fleet::hook::register "${_slot}" _cb_a
            restic-fleet::hook::has "${_slot}"
        done
        restic-fleet::hook::run phase::prereq p1
        restic-fleet::hook::run gate::host g1
        restic-fleet::hook::run on::event e1
        printf "%s\n" "${_order[@]}"
    ' _ "${FLEET_BIN}"
    assert_success
    assert_output "$(printf '%s\n' a:p1 b:p1 a:g1 b:g1 a:e1 b:e1)"
}

@test "hook-registry: Verify register rejects unknown slot names and invalid function names" {
    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        restic-fleet::hook::register phase::bogus _cb_ok
    ' _ "${FLEET_BIN}"
    assert_failure 1
    assert_stderr --partial "Unknown hook slot"

    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        restic-fleet::hook::register phase::prereq "bad;fn"
    ' _ "${FLEET_BIN}"
    assert_failure 1
    assert_stderr --partial "Invalid hook callback"

    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        restic-fleet::hook::register phase::prereq "-bad-leading"
    ' _ "${FLEET_BIN}"
    assert_failure 1
    assert_stderr --partial "Invalid hook callback"
}

@test "hook-registry: Verify register accepts kebab-case public callback names" {
    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        restic-fleet::test::kebab-cb() { printf "kebab:%s\n" "${1:-}"; }
        restic-fleet::hook::register phase::setup restic-fleet::test::kebab-cb
        restic-fleet::hook::run phase::setup ok
    ' _ "${FLEET_BIN}"
    assert_success
    assert_output "kebab:ok"
}

@test "hook-registry: Verify dry-run skips every slot except phase::prereq" {
    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        _ran=()
        _rec() { _ran+=("$1"); }
        _p_prereq() { _rec prereq; }
        _p_setup() { _rec setup; }
        _g_host() { _rec host; }
        _g_online() { _rec online; }
        _g_custom() { _rec custom; }
        _p_verify() { _rec verify; }
        _o_event() { _rec event; }
        _o_alert() { _rec alert; }
        restic-fleet::hook::register phase::prereq _p_prereq
        restic-fleet::hook::register phase::setup _p_setup
        restic-fleet::hook::register gate::host _g_host
        restic-fleet::hook::register gate::online _g_online
        restic-fleet::hook::register gate::custom _g_custom
        restic-fleet::hook::register phase::verify _p_verify
        restic-fleet::hook::register on::event _o_event
        restic-fleet::hook::register on::alert _o_alert
        _RF_DRY_RUN=1
        for _slot in \
            phase::prereq phase::setup \
            gate::host gate::online gate::custom \
            phase::verify on::event on::alert; do
            restic-fleet::hook::run "${_slot}"
        done
        printf "%s\n" "${_ran[@]}"
    ' _ "${FLEET_BIN}"
    assert_success
    assert_output "prereq"
}

@test "hook-registry: Verify fail-fast policies, alert isolation, and gate stdout handling" {
    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        _fail_7() { return 7; }
        _after() { printf "after\n"; }
        restic-fleet::hook::register gate::host _fail_7
        restic-fleet::hook::register gate::host _after
        _rc=0
        restic-fleet::hook::run gate::host || _rc=$?
        printf "gate_rc=%d\n" "${_rc}"

        restic-fleet::hook::clear
        restic-fleet::hook::register on::event _fail_7
        restic-fleet::hook::register on::event _after
        _rc=0
        restic-fleet::hook::run on::event "{}" || _rc=$?
        printf "event_rc=%d\n" "${_rc}"

        restic-fleet::hook::clear
        restic-fleet::hook::register on::alert _fail_7
        restic-fleet::hook::register on::alert _after
        restic-fleet::hook::run on::alert err "Title" "Msg"
    ' _ "${FLEET_BIN}"
    assert_success
    assert_output "$(printf '%s\n' "gate_rc=7" "event_rc=7" "after")"

    run --separate-stderr bash -c '
        set -euo pipefail
        source "$1"
        _noisy() { printf "noisy-stdout\n"; }
        restic-fleet::hook::register gate::custom _noisy
        restic-fleet::hook::run gate::custom
        RESTIC_FLEET_QUIET=1
        restic-fleet::hook::run gate::custom
    ' _ "${FLEET_BIN}"
    assert_success
    assert_output ""
    assert_stderr "noisy-stdout"
}

@test "hook-registry: Verify nm-online extension registers hooks, enforces opt-in, and runs args" {
    local _bin_dir="${BATS_TEST_TMPDIR}/bin"
    local _log_file="${BATS_TEST_TMPDIR}/nm.log"
    mkdir -p "${_bin_dir}"

    # Disabled by default even when nm-online is absent from PATH
    run --separate-stderr env \
        PATH="${_bin_dir}:/usr/bin:/bin" \
        RESTIC_FLEET_BIN="${FLEET_BIN}" \
        bash -c '
            set -euo pipefail
            source "$1"
            restic-fleet::hook::has phase::prereq
            restic-fleet::hook::has gate::host
            restic-fleet::hook::run phase::prereq
            restic-fleet::hook::run gate::host
        ' _ "${NM_ONLINE_LIB}"
    assert_success

    # Enabled with missing binary fails in phase::prereq
    run --separate-stderr env \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        RESTIC_FLEET_BIN="${FLEET_BIN}" \
        bash -c '
            set -euo pipefail
            source "$1"
            PATH="$2"
            restic-fleet::hook::run phase::prereq
        ' _ "${NM_ONLINE_LIB}" "${_bin_dir}"
    assert_failure 1
    assert_stderr --partial "nm-online"

    mock_write_stub --bin "${_bin_dir}" --name nm-online --log "${_log_file}" --tag NM_ONLINE \
        --exit-var MOCK_NM_EXIT

    # Enabled with custom args and verbose output emits [phase::prereq] and [gate::host]
    run --separate-stderr env \
        PATH="${_bin_dir}:${PATH}" \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        REPO_PREFLIGHT_NM_ONLINE_ARGS="-s --timeout=15" \
        RESTIC_FLEET_VERBOSE=1 \
        RESTIC_FLEET_BIN="${FLEET_BIN}" \
        bash -c '
            set -euo pipefail
            source "$1"
            restic-fleet::hook::run phase::prereq
            restic-fleet::hook::run gate::host
        ' _ "${NM_ONLINE_LIB}"
    assert_success
    assert_stderr --partial "[phase::prereq] nm-online: ok"
    assert_stderr --partial "[gate::host] nm-online: online ("
    run cat "${_log_file}"
    assert_output "NM_ONLINE:[-s][--timeout=15]"

    # Failure preserves exact exit code
    run --separate-stderr env \
        PATH="${_bin_dir}:${PATH}" \
        MOCK_NM_EXIT=42 \
        REPO_PREFLIGHT_NM_ONLINE="true" \
        RESTIC_FLEET_BIN="${FLEET_BIN}" \
        bash -c '
            set -euo pipefail
            source "$1"
            restic-fleet::hook::run gate::host
        ' _ "${NM_ONLINE_LIB}"
    assert_failure 42
    assert_stderr --partial "Pre-flight nm-online check failed (exit 42)."
}

@test "hook-registry: Verify nm-online inspect checks config without sourcing or executing" {
    local _cfg="${BATS_TEST_TMPDIR}/.env.restic.primary"
    local _marker="${BATS_TEST_TMPDIR}/must-not-exist"
    local _bin_dir="${BATS_TEST_TMPDIR}/empty-bin"
    mkdir -p "${_bin_dir}"

    cat >"${_cfg}" <<EOF
REPO_PREFLIGHT_NM_ONLINE="true"
touch "${_marker}"
EOF

    run --separate-stderr env \
        RESTIC_FLEET_BIN="${FLEET_BIN}" \
        bash -c '
            set -euo pipefail
            source "$1"
            PATH="$3"
            restic-fleet::nm-online::inspect "$2"
        ' _ "${NM_ONLINE_LIB}" "${_cfg}" "${_bin_dir}"
    assert_failure 1
    assert_stderr --partial "nm-online executable was not found"
    [ ! -e "${_marker}" ]
}

@test "hook-registry: Verify REPO_EXTENSIONS loads in explicit order and rejects path traversal" {
    local _ext_dir="${BATS_TEST_TMPDIR}/custom-exts"
    mkdir -p "${_ext_dir}"

    cat >"${_ext_dir}/alpha.sh" <<'EOF'
_alpha_cb() { printf 'alpha\n'; }
restic-fleet::hook::register phase::setup _alpha_cb
EOF
    cat >"${_ext_dir}/beta.sh" <<'EOF'
_beta_cb() { printf 'beta\n'; }
restic-fleet::hook::register phase::setup _beta_cb
EOF

    run --separate-stderr env \
        REPO_EXTENSIONS="beta alpha" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            _common::load_optional_libs "$2"
            restic-fleet::hook::run phase::setup
        ' _ "${FLEET_BIN}" "${_ext_dir}"
    assert_success
    assert_output $'beta\nalpha'
    refute_stderr

    local _bad_ext
    for _bad_ext in "../evil" "sub/mod" "alpha.sh" ".hidden" "-dash" "UPPER"; do
        run --separate-stderr env \
            REPO_EXTENSIONS="${_bad_ext}" \
            "${BASH}" -euo pipefail -c '
                source "$1"
                _common::load_optional_libs "$2"
            ' _ "${FLEET_BIN}" "${_ext_dir}"
        assert_failure 1
        assert_stderr --partial "Invalid extension name in REPO_EXTENSIONS:"
    done
}

@test "hook-registry: Verify exact literal JSON envelope emitted by _common::emit_event" {
    local _mock_bin="${BATS_TEST_TMPDIR}/event-bin"
    mkdir -p "${_mock_bin}"
    mock_install_hostname "${_mock_bin}"
    write_exec "${_mock_bin}/date" <<'EOF'
#!/usr/bin/env bash
printf '2026-12-25T12:00:00Z\n'
EOF

    run --separate-stderr env \
        PATH="${_mock_bin}:${PATH}" \
        MOCK_HOSTNAME="myhost.example.com" \
        RESTIC_FLEET_ENV_NAME="primary-infra" \
        RESTIC_FLEET_CONF_NAME="srv" \
        "${BASH}" -euo pipefail -c '
            source "$1"
            unset REPO_HOST_NAME
            _RF_JOB_LABEL="Restic Backup: srv/primary-infra@myhost"
            _capture() { printf "%s\n" "$1"; }
            restic-fleet::hook::register on::event _capture
            _common::emit_event state backup "{\"state\":\"Partial\",\"phase\":\"job\",\"scope\":\"backup\"}" 3
            _common::emit_event next_run stats "{\"next_run\":null}"
            _RF_DRY_RUN=1
            _common::emit_event state backup "{\"state\":\"Running\",\"phase\":\"job\",\"scope\":\"backup\"}"
        ' _ "${FLEET_BIN}"
    assert_success
    refute_stderr

    local _exp1='{"type":"state","command":"backup","host":"myhost","env":"primary-infra","conf":"srv",'
    _exp1+='"job_label":"Restic Backup: srv/primary-infra@myhost","exit_code":3,"timestamp":"2026-12-25T12:00:00Z",'
    _exp1+='"data":{"state":"Partial","phase":"job","scope":"backup"}}'
    local _exp2='{"type":"next_run","command":"stats","host":"myhost","env":"primary-infra","conf":"srv",'
    _exp2+='"job_label":"Restic Backup: srv/primary-infra@myhost","exit_code":0,"timestamp":"2026-12-25T12:00:00Z",'
    _exp2+='"data":{"next_run":null}}'
    assert_output "$(printf '%s\n%s' "${_exp1}" "${_exp2}")"
}
