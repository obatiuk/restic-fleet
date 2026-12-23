#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    RENDERER="${REPO_ROOT}/src/lib/commands/units/render-template.awk"
}

_render_tmpl() {
    local -a _env=("PATH=${PATH}")
    local -a _awk_args=()
    while [[ $# -gt 0 && "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        _env+=("$1")
        shift
    done
    while [[ $# -gt 1 ]]; do
        _awk_args+=("$1")
        shift
    done
    run --separate-stderr env -i "${_env[@]}" awk ${_awk_args[@]+"${_awk_args[@]}"} -f "${RENDERER}" "$1"
}

@test "render-template: Verify single and multiple tokens on one line render from environment" {
    local _tmpl="${BATS_TEST_TMPDIR}/basic.tmpl"
    cat >"${_tmpl}" <<'EOF'
[Unit]
Description=Restic Backup (__NAME__)

[Service]
ExecStart=__BIN_DIR__/restic-backup --config-dir __CONFIG_DIR__
EOF
    _render_tmpl NAME="daily-srv" BIN_DIR="/usr/local/bin" CONFIG_DIR="/etc/restic-fleet" "${_tmpl}"
    assert_success
    assert_output - <<'EOF'
[Unit]
Description=Restic Backup (daily-srv)

[Service]
ExecStart=/usr/local/bin/restic-backup --config-dir /etc/restic-fleet
EOF
    refute_stderr
}

@test "render-template: Verify adjacent tokens without separators render independently" {
    local _tmpl="${BATS_TEST_TMPDIR}/adjacent.tmpl"
    printf '__PREFIX____SUFFIX__\n__A_1____B_2__\n' >"${_tmpl}"

    _render_tmpl PREFIX="restic" SUFFIX="-backup" A_1="alpha" B_2="beta" "${_tmpl}"
    assert_success
    assert_output $'restic-backup\nalphabeta'
    refute_stderr
}

@test "render-template: Verify special replacement characters render verbatim" {
    local _tmpl="${BATS_TEST_TMPDIR}/special.tmpl"
    printf 'Value=__RAW_VAL__\n' >"${_tmpl}"
    local _raw="a&b \\1 \\\\ /opt/bin \$HOME %i \"double\" 'single' end"

    _render_tmpl RAW_VAL="${_raw}" "${_tmpl}"
    assert_success
    assert_output "Value=${_raw}"
    refute_stderr
}

@test "render-template: Verify substituted values containing tokens are not recursively expanded" {
    local _tmpl="${BATS_TEST_TMPDIR}/norecurse.tmpl"
    printf 'out=__FOO__\n' >"${_tmpl}"

    _render_tmpl FOO="__BAR__" BAR="WRONG" "${_tmpl}"
    assert_success
    assert_output "out=__BAR__"
    refute_stderr
}

@test "render-template: Verify empty environment variable replaces token with empty string" {
    local _tmpl="${BATS_TEST_TMPDIR}/empty.tmpl"
    printf 'before=__OPT__=after\n' >"${_tmpl}"

    _render_tmpl OPT="" "${_tmpl}"
    assert_success
    assert_output "before==after"
    refute_stderr
}

@test "render-template: Verify omit_empty_lines drops empty token lines while keeping blank lines" {
    local _tmpl="${BATS_TEST_TMPDIR}/omit.tmpl"
    cat >"${_tmpl}" <<'EOF'
[Unit]
__UNIT_EXTRA__
    __INDENTED_EXTRA__

Description=__DESC__
EOF
    _render_tmpl UNIT_EXTRA="" INDENTED_EXTRA="" DESC="Backup Service" -v omit_empty_lines=1 "${_tmpl}"
    assert_success
    assert_output $'[Unit]\n\nDescription=Backup Service'
    refute_stderr
}

@test "render-template: Verify multiline replacement values expand verbatim across lines" {
    local _tmpl="${BATS_TEST_TMPDIR}/multi.tmpl"
    cat >"${_tmpl}" <<'EOF'
[Unit]
__UNIT_EXTRA__
EOF
    local _extra=$'RequiresMountsFor=/mnt/backup\nAfter=network-online.target'

    _render_tmpl UNIT_EXTRA="${_extra}" "${_tmpl}"
    assert_success
    assert_output $'[Unit]\nRequiresMountsFor=/mnt/backup\nAfter=network-online.target'
    refute_stderr
}

@test "render-template: Verify lowercase dunder names and systemd percent specifiers pass through" {
    local _tmpl="${BATS_TEST_TMPDIR}/passthrough.tmpl"
    printf 'ExecStart=/usr/bin/env mytool __main__.sh --unit %%i --home %%h __init__\n' >"${_tmpl}"

    _render_tmpl "${_tmpl}"
    assert_success
    assert_output 'ExecStart=/usr/bin/env mytool __main__.sh --unit %i --home %h __init__'
    refute_stderr
}

@test "render-template: Verify undefined token fails closed with token and line on stderr" {
    local _tmpl="${BATS_TEST_TMPDIR}/undef.tmpl"
    printf 'ok=__DEFINED__\nbad=__MISSING_TOKEN__\n' >"${_tmpl}"

    _render_tmpl DEFINED="yes" "${_tmpl}"
    assert_failure
    refute_output
    assert_stderr --partial "__MISSING_TOKEN__"
    assert_stderr --partial ":2:"
}

@test "render-template: Verify prefix option namespaces environment lookups" {
    local _tmpl="${BATS_TEST_TMPDIR}/prefix.tmpl"
    printf 'host=__HOST__\n' >"${_tmpl}"

    _render_tmpl TMPL_HOST="myhost" -v prefix=TMPL_ "${_tmpl}"
    assert_success
    assert_output "host=myhost"
    refute_stderr
}

@test "render-template: Verify allow_undefined leaves unset tokens literal" {
    local _tmpl="${BATS_TEST_TMPDIR}/allow_undef.tmpl"
    printf 'keep=__UNSET_VAR__ set=__SET_VAR__\n' >"${_tmpl}"

    _render_tmpl SET_VAR="ok" -v allow_undefined=1 "${_tmpl}"
    assert_success
    assert_output "keep=__UNSET_VAR__ set=ok"
    refute_stderr
}

@test "render-template: Verify strict GNU awk --posix compatibility" {
    if ! awk --version 2>/dev/null | grep -qi 'GNU Awk'; then
        skip "GNU Awk not installed"
    fi
    local _tmpl="${BATS_TEST_TMPDIR}/posix.tmpl"
    printf '__GREETING__ __TARGET__\n' >"${_tmpl}"

    _render_tmpl GREETING="hello" TARGET="myhost" --posix "${_tmpl}"
    assert_success
    assert_output "hello myhost"
    refute_stderr
}
