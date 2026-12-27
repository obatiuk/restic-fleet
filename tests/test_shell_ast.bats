#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    AST_BIN="${REPO_ROOT}/build/shell-ast.sh"
}

@test "shell-ast: Verify symbols lists function declarations and ignores comments and strings" {
    local _sample="${BATS_TEST_TMPDIR}/sample.sh"
    cat >"${_sample}" <<'EOF'
#!/usr/bin/env bash
# fake_comment_fn() { echo nope; }
_msg="fake_string_fn() { echo nope; }"
_helper() {
    printf '%s\n' "${_msg}"
}
pkg::mod::run() {
    _helper
}
EOF

    run --separate-stderr "${AST_BIN}" symbols "${_sample}"
    assert_success
    assert_output "$(printf '%s:4:_helper\n%s:7:pkg::mod::run' "${_sample}" "${_sample}")"
    refute_stderr
}

@test "shell-ast: Verify calls matches exact CallExpr names and ignores comments, substrings, and strings" {
    local _sample="${BATS_TEST_TMPDIR}/sample.sh"
    cat >"${_sample}" <<'EOF'
#!/usr/bin/env bash
# target_fn ignored
echo "target_fn ignored"
target_fn_extra arg
FOO=1 target_fn arg1
if target_fn arg2; then
    true
fi
EOF

    run --separate-stderr "${AST_BIN}" calls target_fn "${_sample}"
    assert_success
    assert_output "$(printf '%s:5:target_fn\n%s:6:target_fn' "${_sample}" "${_sample}")"
    refute_stderr
}

@test "shell-ast: Verify summary prints declared functions and literal call targets" {
    local _sample="${BATS_TEST_TMPDIR}/sample.sh"
    cat >"${_sample}" <<'EOF'
#!/usr/bin/env bash
_alpha() {
    printf 'ok\n'
}
beta() {
    _alpha
}
EOF

    run --separate-stderr "${AST_BIN}" summary "${_sample}"
    assert_success
    assert_output "$(printf 'FUNCTIONS\n_alpha\nbeta\nCALLS\n_alpha\nprintf')"
    refute_stderr
}

@test "shell-ast: Verify diff passes on formatting-only refactor and fails on symbol or call drift" {
    local _before="${BATS_TEST_TMPDIR}/before.sh"
    local _same="${BATS_TEST_TMPDIR}/same.sh"
    local _drifted_fn="${BATS_TEST_TMPDIR}/drifted_fn.sh"
    local _drifted_call="${BATS_TEST_TMPDIR}/drifted_call.sh"

    cat >"${_before}" <<'EOF'
_a() { echo one; }
_b() { _a; }
EOF
    cat >"${_same}" <<'EOF'
# Added comment and reformatted whitespace
_a() {
    echo one
}

_b() {
    _a
}
EOF
    cat >"${_drifted_fn}" <<'EOF'
_a() { echo one; }
_b() { _a; }
_c() { echo two; }
EOF
    cat >"${_drifted_call}" <<'EOF'
_a() { echo one; }
_b() { _a; _a; }
EOF

    run --separate-stderr "${AST_BIN}" diff "${_before}" "${_same}"
    assert_success
    assert_output ""
    refute_stderr

    run --separate-stderr "${AST_BIN}" diff "${_before}" "${_drifted_fn}"
    assert_failure
    assert_output --partial "+ fn _c"

    run --separate-stderr "${AST_BIN}" diff "${_before}" "${_drifted_call}"
    assert_failure
    assert_output --partial "- call _a 1"
    assert_output --partial "+ call _a 2"
}

@test "shell-ast: Verify json outputs valid AST JSON and invalid arguments fail" {
    local _sample="${BATS_TEST_TMPDIR}/sample.sh"
    printf 'hello() { printf "hi\\n"; }\n' >"${_sample}"

    run --separate-stderr "${AST_BIN}" json "${_sample}"
    assert_success
    run jq -e '.Type == "File"' <<<"${output}"
    assert_success

    run --separate-stderr "${AST_BIN}" bogus "${_sample}"
    assert_failure
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${AST_BIN}" symbols "${BATS_TEST_TMPDIR}/missing.sh"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "shell-ast: Verify order passes for pub, bottom-up priv, and main including load guards and allowed calls" {
    local _guarded="${BATS_TEST_TMPDIR}/guarded.sh"
    local _standalone="${BATS_TEST_TMPDIR}/standalone.sh"
    local _empty="${BATS_TEST_TMPDIR}/empty.conf"

    cat >"${_guarded}" <<'EOF'
if [[ -z "${_DEMO_LOADED:-}" ]]; then
    _DEMO_LOADED=1

    pkg::pub_a() {
        _priv_leaf
        pkg::pub_a
    }

    pkg::pub_b() {
        pkg::pub_a
        _priv_top
    }

    _priv_leaf() {
        pkg::pub_a
        _priv_leaf
    }

    _priv_top() {
        _priv_leaf
    }

    pkg::main() {
        pkg::pub_b
        _priv_top
    }
fi
EOF
    cat >"${_standalone}" <<'EOF'
run_task() {
    _helper
}

_helper() {
    printf 'ok\n'
}

main() {
    run_task
    _helper
}
EOF
    cat >"${_empty}" <<'EOF'
# Config-only file with zero function declarations
FOO="bar"
EOF

    run --separate-stderr "${AST_BIN}" order "${_guarded}" "${_standalone}" "${_empty}"
    assert_success
    assert_output ""
    refute_stderr
}

@test "shell-ast: Verify order fails when pub is declared after priv" {
    local _sample="${BATS_TEST_TMPDIR}/pub_after_priv.sh"
    cat >"${_sample}" <<'EOF'
_helper() { printf 'ok\n'; }
pkg::late_pub() { _helper; }
EOF

    run --separate-stderr "${AST_BIN}" order "${_sample}"
    assert_failure
    [ "${status}" -eq 1 ]
    assert_output --partial "${_sample}:2:"
    refute_stderr
}

@test "shell-ast: Verify order fails when priv or pub is declared after main" {
    local _priv_after="${BATS_TEST_TMPDIR}/priv_after_main.sh"
    local _pub_after="${BATS_TEST_TMPDIR}/pub_after_main.sh"

    cat >"${_priv_after}" <<'EOF'
main() { printf 'ok\n'; }
_late_priv() { printf 'nope\n'; }
EOF
    cat >"${_pub_after}" <<'EOF'
pkg::main() { printf 'ok\n'; }
late_pub() { printf 'nope\n'; }
EOF

    run --separate-stderr "${AST_BIN}" order "${_priv_after}"
    assert_failure
    [ "${status}" -eq 1 ]
    assert_output --partial "${_priv_after}:2:"
    refute_stderr

    run --separate-stderr "${AST_BIN}" order "${_pub_after}"
    assert_failure
    [ "${status}" -eq 1 ]
    assert_output --partial "${_pub_after}:2:"
    refute_stderr
}

@test "shell-ast: Verify order fails on pub-to-pub and priv-to-priv forward calls" {
    local _sample="${BATS_TEST_TMPDIR}/forward_calls.sh"
    cat >"${_sample}" <<'EOF'
pub_a() {
    pub_b
}
pub_b() {
    printf 'ok\n'
}
_priv_a() {
    _priv_b
}
_priv_b() {
    printf 'ok\n'
}
EOF

    run --separate-stderr "${AST_BIN}" order "${_sample}"
    assert_failure
    [ "${status}" -eq 1 ]
    assert_output --partial "${_sample}:2:"
    assert_output --partial "${_sample}:8:"
    refute_stderr
}

@test "shell-ast: Regression: order does not leak calls from nested FuncDecl into outer function" {
    local _sample="${BATS_TEST_TMPDIR}/nested_func.sh"
    cat >"${_sample}" <<'EOF'
_outer() {
    _inner() {
        _later
    }
}
_later() {
    printf 'ok\n'
}
EOF

    run --separate-stderr "${AST_BIN}" order "${_sample}"
    assert_failure
    [ "${status}" -eq 1 ]
    assert_output --partial "${_sample}:3:"
    refute_output --partial "_outer"
    refute_stderr
}

@test "shell-ast: Verify order reports violations across multiple files and rejects bad args" {
    local _file_a="${BATS_TEST_TMPDIR}/a.sh"
    local _file_b="${BATS_TEST_TMPDIR}/b.sh"

    cat >"${_file_a}" <<'EOF'
_p() { printf 'ok\n'; }
late_pub() { _p; }
EOF
    cat >"${_file_b}" <<'EOF'
_a() {
    _b
}
_b() { printf 'ok\n'; }
EOF

    run --separate-stderr "${AST_BIN}" order "${_file_a}" "${_file_b}"
    assert_failure
    [ "${status}" -eq 1 ]
    assert_output --partial "${_file_a}:2:"
    assert_output --partial "${_file_b}:2:"
    refute_stderr

    run --separate-stderr "${AST_BIN}" order
    assert_failure
    [ "${status}" -eq 1 ]
    assert_stderr --partial "ERROR:"

    run --separate-stderr "${AST_BIN}" order "${BATS_TEST_TMPDIR}/missing.sh"
    assert_failure
    [ "${status}" -eq 1 ]
    assert_stderr --partial "ERROR:"
}
