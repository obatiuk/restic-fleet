#!/usr/bin/env bash
set -euo pipefail

# Cross-platform scheduler unit manager for restic-fleet.
#
# Role:
#   Loads a declarative .conf.restic-fleet manifest using scripts/units/dsl.sh,
#   dispatches to the matching backend module (scripts/units/systemd.sh or
#   scripts/units/launchd.sh), and executes render, install, uninstall, enable,
#   disable, status, or check operations.
#
# CLI summary:
#   Subcommands: render, install, uninstall, enable, disable, status, check.
#   Options:     --config <path> (required), --workdir <dir>, --prefix <dir>,
#                --destdir <dir> (may be empty), --output-dir <dir> (render),
#                -h | --help. Both "--opt val" and "--opt=val" forms work.
#
# Sourcing and backend dispatch:
#   Sources src/lib/common.sh and scripts/units/dsl.sh unconditionally; lazily
#   sources scripts/units/systemd.sh (systemd-219, systemd-system, systemd-user)
#   or scripts/units/launchd.sh (launchd-daemon, launchd-agent) after sourcing
#   the manifest so SCHED_BACKEND is known. All backend calls flow through
#   _units_backend_call.
#
# Shared globals populated or consumed (initialized in dsl.sh):
#   _REPO_ROOT, _RENDER_AWK, _SUBCMD, _CONFIG_PATH, _WORKDIR, _PREFIX, _BIN_DIR,
#   _DESTDIR, _OUTPUT_DIR, _BACKEND_MODULE, _TARGET_UNIT_DIR,
#   _EFFECTIVE_MANIFEST, _TMP_WORK, _RENDERED_FILES, SCHED_BACKEND,
#   SCHED_CONFIG_DIR, SCHED_UNIT_DIR, SCHED_MANIFEST_FILE, SCHED_WORKING_DIR,
#   SCHED_STATS_ENABLED, _JOB_TYPE, _JOB_KV_WITH_STATS, _MANIFEST_ERRORS.
#
# Install safety and --destdir behavior:
#   - Renders into a private mktemp staging directory cleaned up on EXIT before
#     running backend validation and touching destination paths.
#   - Compares staged bytes with cmp -s so unchanged unit files and manifests
#     are never overwritten.
#   - Records the sorted list of managed relative paths in _EFFECTIVE_MANIFEST
#     to detect drift during check and prune orphaned units during install.
#   - When --destdir is non-empty, prefixes target paths and binaries and skips
#     all live host actions (systemctl, launchctl, restorecon, orphan disable).
#
# Exit codes:
#   0  Command succeeded (including --help).
#   1  CLI error, manifest/validation error, missing binary, unit drift, or
#      manifest mismatch.
#   *  Non-zero exit status propagated from a backend live action or helper.

_SCRIPT_PATH=""
if ! command -v readlink >/dev/null 2>&1 ||
    ! _SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null)" ||
    [[ -z "${_SCRIPT_PATH}" ]]; then
    printf 'ERROR: readlink -f is required to resolve script paths.\n' >&2
    exit 1
fi
_INITIAL_SCRIPT_DIR="$(dirname -- "${_SCRIPT_PATH}")"
unset _SCRIPT_PATH
_REPO_ROOT="$(cd -P "${_INITIAL_SCRIPT_DIR}/.." && pwd -P)"
_UNITS_DIR="${_INITIAL_SCRIPT_DIR}/units"
_RENDER_AWK="${_REPO_ROOT}/scripts/render-template.awk"

# shellcheck source=src/lib/common.sh
source "${_REPO_ROOT}/src/lib/common.sh"
# Normalize PATH and re-exec under Homebrew Bash 4.1+ on macOS only when run as
# an executable so unit tests can source this script safely.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    restic-fleet::common::bootstrap_platform "$0" "$@"
fi

# shellcheck source=scripts/units/dsl.sh
source "${_UNITS_DIR}/dsl.sh"

# Print CLI usage text and option summary to stdout.
_usage() {
    cat <<'EOF'
Usage: manage-units.sh <command> [options]

Render, validate, install, manage, and verify cross-platform systemd and
launchd scheduler units from a declarative .conf.restic-fleet manifest.

Commands:
  render       Render and validate units into --output-dir without host changes
  install      Render, validate, diff-install units, prune orphans, and reload
  uninstall    Disable and remove all managed units and manifest state
  enable       Enable and start declared timers, triggers, or launchd jobs
  disable      Stop and disable declared timers, triggers, or launchd jobs
  status       Display active status and schedules for declared jobs
  check        Verify required binaries, installed units, and manifest state

Options:
  --config <path>      Path to .conf.restic-fleet manifest (required)
  --workdir <dir>      Base directory for relative manifest paths (default: cwd)
  --prefix <dir>       Install prefix for restic-* binaries (default: /usr/local)
  --destdir <dir>      Optional staging root; skips live systemctl/launchctl/restorecon
  --output-dir <dir>   Target directory for the render subcommand
  -h, --help           Show this help message
EOF
}

# Parse CLI flags, set up temporary scratch space, load and validate the
# manifest, and dispatch the requested subcommand.
main() {
    _parse_cli "$@" || exit 1

    _TMP_WORK="$(mktemp -d)"
    trap '_cleanup_tmp' EXIT

    _load_manifest || exit 1

    case "${_SUBCMD}" in
        render) _cmd_render ;;
        install) _cmd_install ;;
        uninstall) _cmd_uninstall ;;
        enable | disable | status) _run_live_action "${_SUBCMD}" ;;
        check) _cmd_check ;;
    esac
}

# Parse and normalize subcommand and option flags (--opt val or --opt=val),
# validate required arguments, resolve _WORKDIR, and derive _BIN_DIR from _PREFIX.
_parse_cli() {
    if [[ $# -eq 0 ]]; then
        restic-fleet::common::err "Missing subcommand. Run with --help for usage."
        return 1
    fi

    case "$1" in
        -h | --help)
            _usage
            exit 0
            ;;
        render | install | uninstall | enable | disable | status | check)
            _SUBCMD="$1"
            shift
            ;;
        *)
            restic-fleet::common::err "Unknown subcommand: $1"
            return 1
            ;;
    esac

    while [[ $# -gt 0 ]]; do
        # Split --opt=val into two positional tokens so one case branch handles
        # both "--opt val" and "--opt=val".
        case "$1" in
            --config=* | --workdir=* | --prefix=* | --destdir=* | --output-dir=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                ;;
        esac
        case "$1" in
            -h | --help)
                _usage
                exit 0
                ;;
            --config)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" "a non-empty file path" || return 1
                _CONFIG_PATH="$2"
                shift 2
                ;;
            --workdir | --prefix | --output-dir)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" "a non-empty directory path" || return 1
                case "$1" in
                    --workdir) _WORKDIR="$2" ;;
                    --prefix) _PREFIX="$2" ;;
                    --output-dir) _OUTPUT_DIR="$2" ;;
                esac
                shift 2
                ;;
            --destdir)
                # Unlike other path flags, --destdir may be explicitly empty to target the live root.
                if [[ $# -lt 2 ]]; then
                    restic-fleet::common::err "--destdir requires a value (may be empty)."
                    return 1
                fi
                _DESTDIR="$2"
                shift 2
                ;;
            *)
                restic-fleet::common::err "Unknown option: $1"
                return 1
                ;;
        esac
    done

    if [[ -z "${_CONFIG_PATH}" ]]; then
        restic-fleet::common::err "--config <path> is required."
        return 1
    fi
    if [[ "${_SUBCMD}" == "render" && -z "${_OUTPUT_DIR}" ]]; then
        restic-fleet::common::err "render requires --output-dir <dir>."
        return 1
    fi

    if [[ -z "${_WORKDIR}" ]]; then
        _WORKDIR="$(pwd)"
    elif [[ ! -d "${_WORKDIR}" ]]; then
        restic-fleet::common::err "Working directory does not exist: ${_WORKDIR}"
        return 1
    else
        _WORKDIR="$(cd "${_WORKDIR}" && pwd)"
    fi
    _WORKDIR="$(restic-fleet::common::strip_slashes "${_WORKDIR}")"

    _PREFIX="$(restic-fleet::common::strip_slashes "${_PREFIX}")"
    if [[ "${_PREFIX}" == "/" ]]; then
        _BIN_DIR="/bin"
    else
        _BIN_DIR="${_PREFIX}/bin"
    fi

    if [[ -n "${_DESTDIR}" ]]; then
        _DESTDIR="$(restic-fleet::common::strip_slashes "${_DESTDIR}")"
    fi
}

# Resolve, verify (assert_decrypted + check_file_perms), and source the manifest,
# load the scheduler backend, normalize SCHED_CONFIG_DIR/SCHED_UNIT_DIR/SCHED_MANIFEST_FILE/
# SCHED_WORKING_DIR (avoiding double _DESTDIR prefixing on SCHED_MANIFEST_FILE),
# and validate global settings and declared jobs.
_load_manifest() {
    local _cfg="${_CONFIG_PATH}"
    if [[ "${_cfg}" != /* && ! -f "${_cfg}" && -f "${_WORKDIR}/${_cfg}" ]]; then
        _cfg="${_WORKDIR}/${_cfg}"
    fi
    # Prefix bare filenames with "./" so Bash source does not search PATH.
    if [[ "${_cfg}" != */* ]]; then
        _cfg="./${_cfg}"
    fi
    # Refuse git-crypt encrypted or world-writable manifests before sourcing arbitrary shell.
    restic-fleet::common::assert_decrypted "${_cfg}" || return 1
    restic-fleet::common::check_file_perms "${_cfg}" code || return 1

    restic-fleet::units::dsl::reset "${_cfg}"

    local _src_rc=0
    # shellcheck disable=SC1090
    source "${_cfg}" || _src_rc=$?
    if ((_src_rc != 0 || _MANIFEST_ERRORS > 0)); then
        return 1
    fi

    _load_backend_module || return 1

    if [[ -z "${SCHED_CONFIG_DIR}" ]]; then
        restic-fleet::common::err "SCHED_CONFIG_DIR is required in ${_cfg}."
        return 1
    fi
    SCHED_CONFIG_DIR="$(_resolve_against_workdir "${SCHED_CONFIG_DIR}")"

    if [[ -n "${SCHED_UNIT_DIR:-}" ]]; then
        SCHED_UNIT_DIR="$(_resolve_against_workdir "${SCHED_UNIT_DIR}")"
    fi

    _units_backend_call apply_defaults || return 1
    _TARGET_UNIT_DIR="$(_prepend_destdir "${SCHED_UNIT_DIR}")"

    # Preserve explicit SCHED_MANIFEST_FILE paths already rooted inside _DESTDIR to
    # avoid double-prefixing during offline packaging or staged tests.
    if [[ -z "${SCHED_MANIFEST_FILE:-}" ]]; then
        _EFFECTIVE_MANIFEST="${_TARGET_UNIT_DIR%/}/.restic-fleet.manifest"
    else
        SCHED_MANIFEST_FILE="$(_resolve_against_workdir "${SCHED_MANIFEST_FILE}")"
        if [[ -n "${_DESTDIR}" && "${SCHED_MANIFEST_FILE}" != "${_DESTDIR}"/* ]]; then
            _EFFECTIVE_MANIFEST="$(_prepend_destdir "${SCHED_MANIFEST_FILE}")"
        else
            _EFFECTIVE_MANIFEST="${SCHED_MANIFEST_FILE}"
        fi
    fi

    if [[ -n "${SCHED_WORKING_DIR}" ]]; then
        SCHED_WORKING_DIR="$(_resolve_against_workdir "${SCHED_WORKING_DIR}")"
    fi

    _validate_bool "SCHED_STATS_ENABLED" "${SCHED_STATS_ENABLED}" || return 1
    _parse_service_environment || return 1

    if [[ "${#_JOB_TYPE[@]}" -eq 0 && "${_SUBCMD}" != "uninstall" ]]; then
        restic-fleet::common::err \
            "Manifest defines no jobs (declare jobs with restic-fleet::job::{backup,check,prune,copy,custom})."
        return 1
    fi

    _units_backend_call validate_jobs || return 1
}

# Render and validate all scheduler units in scratch space, then copy them
# (mode 0644) into _OUTPUT_DIR without writing a manifest or touching host state.
_cmd_render() {
    local _stage="${_TMP_WORK}/stage"
    _render_all_to_stage "${_stage}" || return 1
    _units_backend_call validate_staged "${_stage}" || return 1

    mkdir -p "${_OUTPUT_DIR}"
    local _rel _dst
    for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
        _dst="${_OUTPUT_DIR%/}/${_rel}"
        mkdir -p "$(dirname "${_dst}")"
        install -m 0644 "${_stage}/${_rel}" "${_dst}"
    done
}

# Render, validate, and diff-install changed units (mode 0644), prune orphaned
# paths from the previous manifest (disabling live first when _DESTDIR is empty),
# update _EFFECTIVE_MANIFEST when changed, and run post_install_live if modified.
_cmd_install() {
    local _stage="${_TMP_WORK}/stage"
    _render_all_to_stage "${_stage}" || return 1
    _units_backend_call validate_staged "${_stage}" || return 1

    mkdir -p "${_TARGET_UNIT_DIR}"

    local -A _new_set=()
    local -a _installed_paths=()
    local _changed=0
    local _rel _src _dst

    for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
        _new_set["${_rel}"]=1
        _src="${_stage}/${_rel}"
        _dst="${_TARGET_UNIT_DIR%/}/${_rel}"
        if [[ ! -f "${_dst}" ]] || ! cmp -s "${_src}" "${_dst}"; then
            mkdir -p "$(dirname "${_dst}")"
            install -m 0644 "${_src}" "${_dst}"
            _installed_paths+=("${_dst}")
            _changed=1
        fi
    done

    # Prune orphans recorded in previous manifest
    if [[ -f "${_EFFECTIVE_MANIFEST}" && -r "${_EFFECTIVE_MANIFEST}" ]]; then
        local -a _old_rels=()
        local _old_rel
        while IFS= read -r _old_rel || [[ -n "${_old_rel}" ]]; do
            _old_rel="$(restic-fleet::common::trim_ws "${_old_rel}")"
            [[ -n "${_old_rel}" ]] || continue
            _validate_manifest_rel "${_old_rel}" || return 1
            _old_rels+=("${_old_rel}")
        done <"${_EFFECTIVE_MANIFEST}"
        for _old_rel in ${_old_rels[@]+"${_old_rels[@]}"}; do
            if [[ -z "${_new_set[${_old_rel}]:-}" ]]; then
                if [[ -z "${_DESTDIR}" ]]; then
                    _units_backend_call disable_orphan_live "${_old_rel}"
                fi
                _remove_unit_rel "${_old_rel}" || return 1
                _changed=1
            fi
        done
    fi

    # Write sorted manifest file only when missing or changed to avoid mtime churn.
    local _new_manifest="${_TMP_WORK}/new.manifest"
    _write_manifest_file "${_new_manifest}"
    mkdir -p "$(dirname "${_EFFECTIVE_MANIFEST}")"
    if [[ ! -f "${_EFFECTIVE_MANIFEST}" ]] || ! cmp -s "${_new_manifest}" "${_EFFECTIVE_MANIFEST}"; then
        install -m 0644 "${_new_manifest}" "${_EFFECTIVE_MANIFEST}"
    fi

    if [[ -z "${_DESTDIR}" && "${_changed}" -eq 1 ]]; then
        _units_backend_call post_install_live ${_installed_paths[@]+"${_installed_paths[@]}"}
    fi
}

# Dispatch enable, disable, or status to "<action>_live", skipping live
# scheduler calls when _DESTDIR is non-empty.
_run_live_action() {
    local _action="$1"
    if [[ -n "${_DESTDIR}" ]]; then
        restic-fleet::common::info "Skipping live ${_action} because --destdir is set (${_DESTDIR})."
        return 0
    fi
    _units_backend_call "${_action}_live"
}

# Stop, disable, and delete all managed units (combining _EFFECTIVE_MANIFEST
# with freshly rendered job paths) plus the manifest file, skipping live hooks
# when _DESTDIR is non-empty.
_cmd_uninstall() {
    local -a _to_remove=()
    local -A _seen_rm=()

    if [[ -f "${_EFFECTIVE_MANIFEST}" && -r "${_EFFECTIVE_MANIFEST}" ]]; then
        local _line
        while IFS= read -r _line || [[ -n "${_line}" ]]; do
            _line="$(restic-fleet::common::trim_ws "${_line}")"
            [[ -n "${_line}" ]] || continue
            _validate_manifest_rel "${_line}" || return 1
            if [[ -z "${_seen_rm[${_line}]:-}" ]]; then
                _seen_rm["${_line}"]=1
                _to_remove+=("${_line}")
            fi
        done <"${_EFFECTIVE_MANIFEST}"
    fi

    # Include freshly rendered paths alongside the manifest so uninstall still
    # cleans up units when the manifest file is missing or incomplete.
    if [[ "${#_JOB_TYPE[@]}" -gt 0 ]]; then
        local _stage="${_TMP_WORK}/uninstall_stage"
        _render_all_to_stage "${_stage}" || return 1
        local _rel
        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            if [[ -z "${_seen_rm[${_rel}]:-}" ]]; then
                _seen_rm["${_rel}"]=1
                _to_remove+=("${_rel}")
            fi
        done
    fi

    if [[ -z "${_DESTDIR}" ]]; then
        _units_backend_call uninstall_live ${_to_remove[@]+"${_to_remove[@]}"}
    fi

    local _r
    for _r in ${_to_remove[@]+"${_to_remove[@]}"}; do
        _remove_unit_rel "${_r}"
    done

    rm -f -- "${_EFFECTIVE_MANIFEST}"

    if [[ -z "${_DESTDIR}" ]]; then
        _units_backend_call post_uninstall_live
    fi
}

# Verify required restic-* binaries in _BIN_DIR, render and validate expected
# units, and compare installed unit files and _EFFECTIVE_MANIFEST byte-for-byte,
# reporting all discrepancies before returning 1.
_cmd_check() {
    local _failures=0
    local _check_bin_dir
    _check_bin_dir="$(_prepend_destdir "${_BIN_DIR}")"

    local -A _req_bins=()
    local _i _type
    for ((_i = 0; _i < ${#_JOB_TYPE[@]}; _i++)); do
        _type="${_JOB_TYPE[_i]}"
        case "${_type}" in
            backup)
                _req_bins["restic-backup"]=1
                if _units_backend_call backup_requires_stats "${_i}"; then
                    _req_bins["restic-stats"]=1
                fi
                ;;
            check | prune | copy)
                _req_bins["restic-${_type}"]=1
                if [[ "${_type}" != "check" && "${_JOB_KV_WITH_STATS[_i]}" == "true" ]]; then
                    _req_bins["restic-stats"]=1
                fi
                ;;
        esac
    done

    local _bin
    for _bin in restic-backup restic-stats restic-check restic-prune restic-copy; do
        if [[ -n "${_req_bins[${_bin}]:-}" && ! -x "${_check_bin_dir}/${_bin}" ]]; then
            restic-fleet::common::err "Required agent binary missing or not executable: ${_check_bin_dir}/${_bin}"
            _failures=$((_failures + 1))
        fi
    done

    local _stage="${_TMP_WORK}/check_stage"
    _render_all_to_stage "${_stage}" || return 1
    _units_backend_call validate_staged "${_stage}" || return 1

    local _expected_manifest="${_TMP_WORK}/expected.manifest"
    _write_manifest_file "${_expected_manifest}"

    local -A _expected_set=()
    local _rel _dst
    for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
        _expected_set["${_rel}"]=1
        _dst="${_TARGET_UNIT_DIR%/}/${_rel}"
        if [[ ! -f "${_dst}" ]]; then
            restic-fleet::common::err "Missing installed unit: ${_dst}"
            _failures=$((_failures + 1))
        elif ! cmp -s "${_stage}/${_rel}" "${_dst}"; then
            restic-fleet::common::err "Installed unit drifted from configuration: ${_dst}"
            _failures=$((_failures + 1))
        fi
    done

    if [[ ! -f "${_EFFECTIVE_MANIFEST}" || ! -r "${_EFFECTIVE_MANIFEST}" ]]; then
        restic-fleet::common::err "Missing manifest file: ${_EFFECTIVE_MANIFEST}"
        _failures=$((_failures + 1))
    else
        local -A _actual_set=()
        local _line
        while IFS= read -r _line || [[ -n "${_line}" ]]; do
            _line="$(restic-fleet::common::trim_ws "${_line}")"
            [[ -n "${_line}" ]] || continue
            _actual_set["${_line}"]=1
            if [[ -z "${_expected_set[${_line}]:-}" ]]; then
                restic-fleet::common::err "Orphaned unit listed in manifest: ${_line}"
                _failures=$((_failures + 1))
            fi
        done <"${_EFFECTIVE_MANIFEST}"

        for _rel in ${_RENDERED_FILES[@]+"${_RENDERED_FILES[@]}"}; do
            if [[ -z "${_actual_set[${_rel}]:-}" ]]; then
                restic-fleet::common::err "Expected unit missing from manifest: ${_rel}"
                _failures=$((_failures + 1))
            fi
        done

        if ! cmp -s "${_expected_manifest}" "${_EFFECTIVE_MANIFEST}"; then
            restic-fleet::common::err "Manifest file differs from expected unit set: ${_EFFECTIVE_MANIFEST}"
            _failures=$((_failures + 1))
        fi
    fi

    if [[ "${_failures}" -ne 0 ]]; then
        return 1
    fi
    restic-fleet::common::info \
        "OK: ${#_RENDERED_FILES[@]} unit(s) and required binaries verified (${SCHED_BACKEND})."
}

# Remove the temporary _TMP_WORK scratch directory on EXIT when present.
_cleanup_tmp() {
    if [[ -n "${_TMP_WORK:-}" && -d "${_TMP_WORK}" ]]; then
        rm -rf "${_TMP_WORK}"
    fi
}

# Map SCHED_BACKEND to the systemd or launchd backend family and lazily
# source its module under _UNITS_DIR.
_load_backend_module() {
    local _mod=""
    case "${SCHED_BACKEND}" in
        systemd-219 | systemd-system | systemd-user)
            _BACKEND_MODULE="systemd"
            if [[ -z "${_RESTIC_FLEET_UNITS_SYSTEMD_LOADED:-}" ]]; then
                _mod="${_UNITS_DIR}/systemd.sh"
                if [[ ! -r "${_mod}" ]]; then
                    restic-fleet::common::err "Scheduler backend module not found: ${_mod}"
                    return 1
                fi
                # shellcheck source=scripts/units/systemd.sh
                source "${_mod}"
            fi
            ;;
        launchd-daemon | launchd-agent)
            _BACKEND_MODULE="launchd"
            if [[ -z "${_RESTIC_FLEET_UNITS_LAUNCHD_LOADED:-}" ]]; then
                _mod="${_UNITS_DIR}/launchd.sh"
                if [[ ! -r "${_mod}" ]]; then
                    restic-fleet::common::err "Scheduler backend module not found: ${_mod}"
                    return 1
                fi
                # shellcheck source=scripts/units/launchd.sh
                source "${_mod}"
            fi
            ;;
        *)
            restic-fleet::common::err \
                "Unsupported or missing SCHED_BACKEND: '${SCHED_BACKEND}'" \
                "(expected systemd-219, systemd-system, systemd-user, launchd-daemon, or launchd-agent)."
            return 1
            ;;
    esac
}

# Dispatch operation $1 (forwarding remaining arguments) to the loaded
# restic-fleet::units::<backend>::<op> function.
_units_backend_call() {
    local _op="$1"
    shift
    case "${_BACKEND_MODULE}" in
        systemd) "restic-fleet::units::systemd::${_op}" "$@" ;;
        launchd) "restic-fleet::units::launchd::${_op}" "$@" ;;
        *)
            restic-fleet::common::err "No scheduler backend module loaded for operation: ${_op}"
            return 1
            ;;
    esac
}

# Populate _RENDERED_FILES with LC_ALL=C-sorted relative file paths under
# stage directory $1 for deterministic manifest ordering.
_collect_staged_files() {
    local _stage="$1"
    _RENDERED_FILES=()
    local _rel
    while IFS= read -r _rel; do
        [[ -n "${_rel}" ]] || continue
        _RENDERED_FILES+=("${_rel}")
    done < <(
        cd "${_stage}"
        find . -type f | sed 's|^\./||' | LC_ALL=C sort
    )
}

# Create stage directory $1, run backend render, and index _RENDERED_FILES.
_render_all_to_stage() {
    local _stage="$1"
    mkdir -p "${_stage}"
    _units_backend_call render "${_stage}" || return 1
    _collect_staged_files "${_stage}"
}

# Write _RENDERED_FILES one relative path per line to $1 (truncating to an
# empty file when _RENDERED_FILES is empty).
_write_manifest_file() {
    local _path="$1"
    : >"${_path}"
    if ((${#_RENDERED_FILES[@]} > 0)); then
        printf '%s\n' "${_RENDERED_FILES[@]}" >"${_path}"
    fi
}

# Reject absolute paths, dot/dotdot segments, and empty/duplicate slashes
# before joining a manifest entry with _TARGET_UNIT_DIR.
_validate_manifest_rel() {
    local _rel="$1"
    if [[ -z "${_rel}" || "${_rel}" == /* || "${_rel}" == */ ]]; then
        restic-fleet::common::err "Unsafe manifest entry in ${_EFFECTIVE_MANIFEST}: ${_rel}"
        return 1
    fi
    case "/${_rel}/" in
        *//* | */./* | */../*)
            restic-fleet::common::err "Unsafe manifest entry in ${_EFFECTIVE_MANIFEST}: ${_rel}"
            return 1
            ;;
    esac
}

# Delete relative unit path $1 under _TARGET_UNIT_DIR and remove its parent
# *.d drop-in directory when empty.
_remove_unit_rel() {
    local _rel="$1"
    _validate_manifest_rel "${_rel}" || return 1
    local _path="${_TARGET_UNIT_DIR%/}/${_rel}"
    rm -f -- "${_path}"
    if [[ "${_rel}" == *.d/* ]]; then
        rmdir -- "$(dirname -- "${_path}")" 2>/dev/null || true
    fi
}

# Invoke main only when executed directly so tests can source helper functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
