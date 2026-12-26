#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    COMP_FILE="${REPO_ROOT}/src/share/bash-completion/completions/restic-fleet"
    CASE_DIR="$(cd -P -- "${BATS_TEST_TMPDIR}" && pwd -P)/completions"
    EMPTY_HOME="${CASE_DIR}/empty-home"
    mkdir -p "${CASE_DIR}" "${EMPTY_HOME}"
}

_run_complete() {
    local _cword="$1"
    shift
    local _line="$*"
    local _point="${#_line}"
    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG_DIR -u RESTIC_FLEET_LIB_DIR -u XDG_CONFIG_HOME \
        -u EXT_DIR -u BASH_COMPLETION_COMPAT_DIR \
        HOME="${EMPTY_HOME}" \
        bash -c '
            _comp_file="$1"
            _cword="$2"
            _line="$3"
            _point="$4"
            shift 4
            # shellcheck source=/dev/null
            source "${_comp_file}"
            COMP_WORDS=("$@")
            COMP_CWORD="${_cword}"
            COMP_LINE="${_line}"
            COMP_POINT="${_point}"
            COMPREPLY=()
            _restic_fleet
            if [[ "${#COMPREPLY[@]}" -gt 0 ]]; then
                printf "%s\n" "${COMPREPLY[@]}"
            fi
        ' _ "${COMP_FILE}" "${_cword}" "${_line}" "${_point}" "$@"
}

_run_complete_in_dir() {
    local _cwd="$1"
    local _cword="$2"
    shift 2
    local _line="$*"
    local _point="${#_line}"
    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG_DIR -u RESTIC_FLEET_LIB_DIR -u XDG_CONFIG_HOME \
        -u EXT_DIR -u BASH_COMPLETION_COMPAT_DIR \
        HOME="${EMPTY_HOME}" \
        bash -c '
            _cwd="$1"
            _comp_file="$2"
            _cword="$3"
            _line="$4"
            _point="$5"
            shift 5
            cd "${_cwd}"
            # shellcheck source=/dev/null
            source "${_comp_file}"
            COMP_WORDS=("$@")
            COMP_CWORD="${_cword}"
            COMP_LINE="${_line}"
            COMP_POINT="${_point}"
            COMPREPLY=()
            _restic_fleet
            if [[ "${#COMPREPLY[@]}" -gt 0 ]]; then
                printf "%s\n" "${COMPREPLY[@]}"
            fi
        ' _ "${_cwd}" "${COMP_FILE}" "${_cword}" "${_line}" "${_point}" "$@"
}

_assert_has_items() {
    local _item
    for _item in "$@"; do
        assert_line -- "${_item}"
    done
}

_refute_has_items() {
    local _item
    for _item in "$@"; do
        refute_line -- "${_item}"
    done
}

@test "completions: Verify sourcing bash completion is idempotent, non-strict, and registers complete hook" {
    run --separate-stderr bash -c '
        source "$1"
        source "$1"
        case "$-" in
            *e* | *u*) printf "STRICT_MODE_LEAKED=%s\n" "$-" >&2; exit 1 ;;
        esac
        complete -p restic-fleet
    ' _ "${COMP_FILE}"
    assert_success
    assert_output --partial "complete -F _restic_fleet restic-fleet"
    refute_stderr
}

@test "completions: Verify top-level commands, global flags, and leading global-flag skipping" {
    _run_complete 1 restic-fleet ""
    assert_success
    refute_stderr
    _assert_has_items backup check copy doctor exec help prune stats units

    _run_complete 1 restic-fleet "-"
    assert_success
    refute_stderr
    _assert_has_items -q --quiet -v --verbose -V --version -h --help

    _run_complete 2 restic-fleet -v ""
    assert_success
    refute_stderr
    _assert_has_items backup check copy doctor exec help prune stats units

    _run_complete 3 restic-fleet --quiet doctor "-"
    assert_success
    refute_stderr
    _assert_has_items --config -h --help
    _refute_has_items --prune-mode --env-file
}

@test "completions: Verify per-subcommand flags match every usage block without cross-leakage" {
    _run_complete 2 restic-fleet backup "-"
    assert_success
    refute_stderr
    _assert_has_items \
        --env-file --conf-file --config-dir --instance --backup-conf-name \
        --prune-mode --with-stats --disable-extension --restic-verbose \
        -n --dry-run -q --quiet -v --verbose -h --help
    _refute_has_items --from-env-file --subset --output

    _run_complete 2 restic-fleet check "-"
    assert_success
    refute_stderr
    _assert_has_items \
        --env-file --subset --output --disable-extension --restic-verbose \
        -q --quiet -v --verbose -h --help
    _refute_has_items --prune-mode --with-stats --conf-file

    _run_complete 2 restic-fleet copy "-"
    assert_success
    refute_stderr
    _assert_has_items \
        --env-file --from-env-file --tag --host --with-stats \
        --disable-extension --restic-verbose -q --quiet -v --verbose -h --help
    _refute_has_items --prune-mode --subset --output

    _run_complete 2 restic-fleet doctor "-"
    assert_success
    refute_stderr
    _assert_has_items --config -h --help
    _refute_has_items --env-file --prune-mode --disable-extension -q

    _run_complete 2 restic-fleet exec "-"
    assert_success
    refute_stderr
    _assert_has_items --env-file --env --config-dir -q --quiet -v --verbose -h --help
    _refute_has_items --prune-mode --disable-extension --with-stats

    _run_complete 2 restic-fleet prune "-"
    assert_success
    refute_stderr
    _assert_has_items \
        --env-file --with-stats --disable-extension --restic-verbose \
        -n --dry-run -q --quiet -v --verbose -h --help
    _refute_has_items --prune-mode --subset --output

    _run_complete 2 restic-fleet stats "-"
    assert_success
    refute_stderr
    _assert_has_items \
        --env-file --config-dir --instance --backup-conf-name --output \
        --disable-extension -q --quiet -v --verbose -h --help
    _refute_has_items --prune-mode --restic-verbose --with-stats
}

@test "completions: Verify units subcommands and flags complete before and after subcommand" {
    _run_complete 2 restic-fleet units ""
    assert_success
    refute_stderr
    _assert_has_items render install uninstall enable disable status check

    _run_complete 2 restic-fleet units "-"
    assert_success
    refute_stderr
    _assert_has_items \
        --config --workdir --prefix --destdir --output-dir --output \
        -q --quiet -v --verbose -h --help

    _run_complete 3 restic-fleet units render "-"
    assert_success
    refute_stderr
    _assert_has_items \
        --config --workdir --prefix --destdir --output-dir --output \
        -q --quiet -v --verbose -h --help
    _refute_has_items render install --prune-mode

    _run_complete 4 restic-fleet units --config /tmp/sample.conf ""
    assert_success
    refute_stderr
    _assert_has_items render install uninstall enable disable status check
}

@test "completions: Verify enum value completions including --opt=val and split '=' forms" {
    _run_complete 3 restic-fleet backup --prune-mode ""
    assert_success
    refute_stderr
    _assert_has_items forget forget-prune none

    _run_complete 2 restic-fleet backup --prune-mode=f
    assert_success
    refute_stderr
    _assert_has_items --prune-mode=forget --prune-mode=forget-prune
    _refute_has_items --prune-mode=none

    _run_complete 4 restic-fleet backup --prune-mode "=" f
    assert_success
    refute_stderr
    _assert_has_items forget forget-prune
    _refute_has_items none

    local _cmd
    for _cmd in check stats; do
        _run_complete 3 restic-fleet "${_cmd}" --output ""
        assert_success
        refute_stderr
        _assert_has_items human json
    done

    _run_complete 4 restic-fleet units status --output ""
    assert_success
    refute_stderr
    _assert_has_items human json

    _run_complete 2 restic-fleet units --output=j
    assert_success
    refute_stderr
    assert_output "--output=json"

    for _cmd in backup check copy prune; do
        _run_complete 3 restic-fleet "${_cmd}" --restic-verbose ""
        assert_success
        refute_stderr
        _assert_has_items 1 2
    done

    # Value-taking free-form flags do not leak subcommand flags as candidate values
    _run_complete 3 restic-fleet check --subset ""
    assert_success
    refute_stderr
    assert_output ""
}

@test "completions: Verify --disable-extension and help topics discover installed extensions across layouts" {
    local _prefix_rf="${CASE_DIR}/prefix-rf"
    local _prefix_flat="${CASE_DIR}/prefix-flat"
    local _solo="${CASE_DIR}/prefix-solo"
    local _override_lib="${CASE_DIR}/override-lib"

    mkdir -p "${_prefix_rf}/bin" "${_prefix_rf}/lib/restic-fleet/extensions"
    mkdir -p "${_prefix_flat}/bin" "${_prefix_flat}/lib/extensions"
    mkdir -p "${_solo}/bin"
    mkdir -p "${_override_lib}/extensions"

    : >"${_prefix_rf}/bin/restic-fleet"
    chmod 0755 "${_prefix_rf}/bin/restic-fleet"
    : >"${_prefix_rf}/lib/restic-fleet/extensions/hooks.sh"
    : >"${_prefix_rf}/lib/restic-fleet/extensions/mqtt.sh"

    : >"${_prefix_flat}/bin/restic-fleet"
    chmod 0755 "${_prefix_flat}/bin/restic-fleet"
    : >"${_prefix_flat}/lib/extensions/nm-online.sh"

    : >"${_solo}/bin/restic-fleet"
    chmod 0755 "${_solo}/bin/restic-fleet"

    : >"${_override_lib}/extensions/custom-ext.sh"

    # 1. ../lib/restic-fleet/extensions layout via words[0]
    _run_complete 3 "${_prefix_rf}/bin/restic-fleet" backup --disable-extension ""
    assert_success
    refute_stderr
    _assert_has_items all hooks mqtt

    _run_complete 2 "${_prefix_rf}/bin/restic-fleet" help ""
    assert_success
    refute_stderr
    _assert_has_items backup check copy doctor exec prune stats units hooks mqtt

    # 2. ../lib/extensions layout via words[0]
    _run_complete 3 "${_prefix_flat}/bin/restic-fleet" check --disable-extension ""
    assert_success
    refute_stderr
    _assert_has_items all nm-online

    # 3. Standalone core with zero extensions
    _run_complete 3 "${_solo}/bin/restic-fleet" prune --disable-extension ""
    assert_success
    refute_stderr
    assert_output "all"

    _run_complete 2 "${_solo}/bin/restic-fleet" help ""
    assert_success
    refute_stderr
    _assert_has_items backup check copy doctor exec prune stats units
    _refute_has_items hooks mqtt

    # 4. EXT_DIR override
    run --separate-stderr env \
        -u RESTIC_FLEET_LIB_DIR \
        EXT_DIR="${_override_lib}/extensions" \
        bash -c '
            source "$1"
            COMP_WORDS=("$2" stats --disable-extension "")
            COMP_CWORD=3
            COMPREPLY=()
            _restic_fleet
            printf "%s\n" "${COMPREPLY[@]}"
        ' _ "${COMP_FILE}" "${_solo}/bin/restic-fleet"
    assert_success
    refute_stderr
    _assert_has_items all custom-ext

    # 5. RESTIC_FLEET_LIB_DIR override
    run --separate-stderr env \
        -u EXT_DIR \
        RESTIC_FLEET_LIB_DIR="${_override_lib}" \
        bash -c '
            source "$1"
            COMP_WORDS=("$2" help "")
            COMP_CWORD=2
            COMPREPLY=()
            _restic_fleet
            printf "%s\n" "${COMPREPLY[@]}"
        ' _ "${COMP_FILE}" "${_solo}/bin/restic-fleet"
    assert_success
    refute_stderr
    _assert_has_items backup custom-ext
}

@test "completions: Regression: config, env, and instance discovery never source or execute config files" {
    local _cfg_cli="${CASE_DIR}/cfg-cli"
    local _cfg_env="${CASE_DIR}/cfg-env"
    local _xdg_base="${CASE_DIR}/xdg-base"
    local _xdg_cfg="${_xdg_base}/restic-fleet"
    local _fake_home="${CASE_DIR}/fake-home"
    local _home_cfg="${_fake_home}/.config/restic-fleet"
    local _marker="${CASE_DIR}/must-not-execute"

    mkdir -p "${_cfg_cli}" "${_cfg_env}" "${_xdg_cfg}" "${_home_cfg}"

    printf 'touch %s\n' "${_marker}" >"${_cfg_cli}/.env.restic.evil"
    printf 'touch %s\n' "${_marker}" >"${_cfg_cli}/.conf.backup.evil"
    : >"${_cfg_cli}/.env.restic.primary"
    : >"${_cfg_cli}/.env.restic.offsite"
    : >"${_cfg_cli}/.conf.backup.srv"
    : >"${_cfg_cli}/.conf.backup.docs"

    : >"${_cfg_env}/.env.restic.envrepo"
    : >"${_xdg_cfg}/.env.restic.xdgrepo"
    : >"${_home_cfg}/.env.restic.homerepo"

    # 1. Explicit --config-dir discovers envs, confs, and <conf>-<env> instances without executing files
    _run_complete 5 restic-fleet exec --config-dir "${_cfg_cli}" --env ""
    assert_success
    refute_stderr
    _assert_has_items evil primary offsite
    assert_path_absent "${_marker}"

    _run_complete 4 restic-fleet backup --config-dir="${_cfg_cli}" --backup-conf-name ""
    assert_success
    refute_stderr
    _assert_has_items evil srv docs
    assert_path_absent "${_marker}"

    _run_complete 5 restic-fleet backup --config-dir "${_cfg_cli}" --instance ""
    assert_success
    refute_stderr
    _assert_has_items srv-primary srv-offsite docs-primary docs-offsite evil-evil
    assert_path_absent "${_marker}"

    # 2. Split '=' form for --config-dir
    _run_complete 6 restic-fleet stats --config-dir "=" "${_cfg_cli}" --instance ""
    assert_success
    refute_stderr
    _assert_has_items srv-primary docs-offsite
    assert_path_absent "${_marker}"

    # 3. Nonexistent explicit --config-dir does not fall back to RESTIC_FLEET_CONFIG_DIR
    run --separate-stderr env \
        RESTIC_FLEET_CONFIG_DIR="${_cfg_env}" \
        HOME="${_fake_home}" \
        XDG_CONFIG_HOME="${_xdg_base}" \
        bash -c '
            source "$1"
            COMP_WORDS=(restic-fleet exec --config-dir "$2" --env "")
            COMP_CWORD=5
            COMPREPLY=()
            _restic_fleet
            if [[ "${#COMPREPLY[@]}" -gt 0 ]]; then
                printf "%s\n" "${COMPREPLY[@]}"
            fi
        ' _ "${COMP_FILE}" "${CASE_DIR}/no-such-dir"
    assert_success
    refute_stderr
    assert_output ""

    # 4. RESTIC_FLEET_CONFIG_DIR > XDG_CONFIG_HOME > HOME/.config precedence
    run --separate-stderr env \
        RESTIC_FLEET_CONFIG_DIR="${_cfg_env}" \
        XDG_CONFIG_HOME="${_xdg_base}" \
        HOME="${_fake_home}" \
        bash -c '
            source "$1"
            COMP_WORDS=(restic-fleet exec --env "")
            COMP_CWORD=3
            COMPREPLY=()
            _restic_fleet
            printf "%s\n" "${COMPREPLY[@]}"
        ' _ "${COMP_FILE}"
    assert_success
    refute_stderr
    assert_output "envrepo"

    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG_DIR \
        XDG_CONFIG_HOME="${_xdg_base}" \
        HOME="${_fake_home}" \
        bash -c '
            source "$1"
            COMP_WORDS=(restic-fleet exec --env "")
            COMP_CWORD=3
            COMPREPLY=()
            _restic_fleet
            printf "%s\n" "${COMPREPLY[@]}"
        ' _ "${COMP_FILE}"
    assert_success
    refute_stderr
    assert_output "xdgrepo"

    run --separate-stderr env \
        -u RESTIC_FLEET_CONFIG_DIR -u XDG_CONFIG_HOME \
        HOME="${_fake_home}" \
        bash -c '
            source "$1"
            COMP_WORDS=(restic-fleet exec --env "")
            COMP_CWORD=3
            COMPREPLY=()
            _restic_fleet
            printf "%s\n" "${COMPREPLY[@]}"
        ' _ "${COMP_FILE}"
    assert_success
    refute_stderr
    assert_output "homerepo"
}

@test "completions: Verify file and directory path completion fallbacks work without bash-completion" {
    local _fs="${CASE_DIR}/fs"
    mkdir -p "${_fs}/alpha-dir"
    : >"${_fs}/alpha-file"

    local _opt _cmd
    for _cmd in backup check copy prune stats; do
        _run_complete_in_dir "${_fs}" 3 restic-fleet "${_cmd}" --env-file "alpha"
        assert_success
        refute_stderr
        _assert_has_items alpha-dir alpha-file
    done

    _run_complete_in_dir "${_fs}" 3 restic-fleet backup --conf-file "alpha"
    assert_success
    refute_stderr
    _assert_has_items alpha-dir alpha-file

    _run_complete_in_dir "${_fs}" 3 restic-fleet copy --from-env-file "alpha"
    assert_success
    refute_stderr
    _assert_has_items alpha-dir alpha-file

    _run_complete_in_dir "${_fs}" 3 restic-fleet doctor --config "alpha"
    assert_success
    refute_stderr
    _assert_has_items alpha-dir alpha-file

    _run_complete_in_dir "${_fs}" 3 restic-fleet backup --config-dir "alpha"
    assert_success
    refute_stderr
    assert_line -- "alpha-dir"
    refute_line -- "alpha-file"

    for _opt in --workdir --prefix --destdir --output-dir; do
        _run_complete_in_dir "${_fs}" 4 restic-fleet units render "${_opt}" "alpha"
        assert_success
        refute_stderr
        assert_line -- "alpha-dir"
        refute_line -- "alpha-file"
    done
}

@test "completions: Verify exec stops offering restic-fleet flags after '--'" {
    local _cfg="${CASE_DIR}/exec-cfg"
    mkdir -p "${_cfg}"
    : >"${_cfg}/.env.restic.primary"

    # Before '--': positional word completes env name
    _run_complete 4 restic-fleet exec --config-dir "${_cfg}" ""
    assert_success
    refute_stderr
    assert_line -- "primary"

    # After '--': zero restic-fleet flags offered
    _run_complete 4 restic-fleet exec primary -- "-"
    assert_success
    refute_stderr
    assert_output ""

    _run_complete 5 restic-fleet exec primary -- restic "--"
    assert_success
    refute_stderr
    assert_output ""
}

@test "completions: Regression: bash completion skips *.example env and backup config files" {
    local _cfg="${CASE_DIR}/example-cfg"
    mkdir -p "${_cfg}"
    : >"${_cfg}/.env.restic.real"
    : >"${_cfg}/.env.restic.sample.example"
    : >"${_cfg}/.conf.backup.real"
    : >"${_cfg}/.conf.backup.sample.example"

    _run_complete 5 restic-fleet exec --config-dir "${_cfg}" --env ""
    assert_success
    refute_stderr
    assert_line -- "real"
    refute_line -- "sample.example"

    _run_complete 5 restic-fleet backup --config-dir "${_cfg}" --backup-conf-name ""
    assert_success
    refute_stderr
    assert_line -- "real"
    refute_line -- "sample.example"

    _run_complete 5 restic-fleet backup --config-dir "${_cfg}" --instance ""
    assert_success
    refute_stderr
    assert_line -- "real-real"
    refute_line -- "real-sample.example"
    refute_line -- "sample.example-real"
    refute_line -- "sample.example-sample.example"
}
