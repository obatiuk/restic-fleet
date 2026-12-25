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
