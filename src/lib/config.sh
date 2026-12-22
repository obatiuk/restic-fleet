# shellcheck shell=bash
#
# CLI argument parsing, config layering, and temp-file cleanup for restic-fleet.
#
# Role:
#   Resolves repository env files (.env.restic.<env>), backup configs
#   (.conf.backup.<conf>), and optional copy source env files across the six
#   runner modes (backup, stats, check, prune, env, copy). Also tracks
#   temporary files for safe EXIT cleanup.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_CONFIG_LOADED and self-sources common.sh from its own
#   directory if not already loaded.
#
# Globals initialized (preserving caller-set values when already defined):
#   RESTIC_FLEET_CONFIG_DIR     Directory holding resolved config files.
#   RESTIC_FLEET_ENV_FILE       Target repository env file path.
#   RESTIC_FLEET_CONF_FILE      Backup config file path (backup mode, optional in stats).
#   RESTIC_FLEET_ENV_NAME       Derived repository environment name.
#   RESTIC_FLEET_CONF_NAME      Derived or overridden backup configuration name.
#   RESTIC_FLEET_INSTANCE       Combined "<conf>-<env>" (backup/stats) or "<env>".
#   RESTIC_FLEET_FROM_ENV_FILE  Source repository env file path (copy mode).
#   RESTIC_FLEET_FROM_ENV_NAME  Derived source environment name (copy mode).
#   BACKUP_EXTRA_ARGS           Array of unrecognized args and everything from "--".
#   BACKUP_TEMP_FILES           Array of temp paths registered for cleanup_temp_files.
#   _BACKUP_CONFIG_MODE         Private mode string saved by parse_args for load.
#
# Compatibility:
#   Uses mapfile (Bash 4.1+) in resolve_instance; on macOS, call
#   restic-fleet::common::bootstrap_platform before invoking config helpers.

if [[ -n "${_RESTIC_FLEET_CONFIG_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_CONFIG_LOADED=1

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    if [[ "${BASH_SOURCE[0]}" == */* ]]; then
        # shellcheck source=src/lib/common.sh
        source "${BASH_SOURCE[0]%/*}/common.sh"
    else
        # shellcheck source=src/lib/common.sh
        source "./common.sh"
    fi
fi

RESTIC_FLEET_CONFIG_DIR="${RESTIC_FLEET_CONFIG_DIR:-}"
RESTIC_FLEET_ENV_FILE="${RESTIC_FLEET_ENV_FILE:-}"
RESTIC_FLEET_CONF_FILE="${RESTIC_FLEET_CONF_FILE:-}"
RESTIC_FLEET_ENV_NAME="${RESTIC_FLEET_ENV_NAME:-}"
RESTIC_FLEET_CONF_NAME="${RESTIC_FLEET_CONF_NAME:-}"
RESTIC_FLEET_INSTANCE="${RESTIC_FLEET_INSTANCE:-}"
RESTIC_FLEET_FROM_ENV_FILE="${RESTIC_FLEET_FROM_ENV_FILE:-}"
RESTIC_FLEET_FROM_ENV_NAME="${RESTIC_FLEET_FROM_ENV_NAME:-}"
if ! declare -p BACKUP_EXTRA_ARGS >/dev/null 2>&1; then
    BACKUP_EXTRA_ARGS=()
fi
if ! declare -p BACKUP_TEMP_FILES >/dev/null 2>&1; then
    BACKUP_TEMP_FILES=()
fi
_BACKUP_CONFIG_MODE=""

# Clear all RESTIC_FLEET_* config output globals, arrays, and _BACKUP_CONFIG_MODE.
# Called at the start of parse_args so repeated invocations in the same shell
# (or across unit tests) never inherit stale state from an earlier call.
# Globals:
#   RESTIC_FLEET_CONFIG_DIR, RESTIC_FLEET_ENV_FILE, RESTIC_FLEET_CONF_FILE,
#   RESTIC_FLEET_ENV_NAME, RESTIC_FLEET_CONF_NAME, RESTIC_FLEET_INSTANCE,
#   RESTIC_FLEET_FROM_ENV_FILE, RESTIC_FLEET_FROM_ENV_NAME, BACKUP_EXTRA_ARGS,
#   BACKUP_TEMP_FILES, _BACKUP_CONFIG_MODE  All reset to empty.
restic-fleet::config::reset_state() {
    RESTIC_FLEET_CONFIG_DIR=""
    RESTIC_FLEET_ENV_FILE=""
    RESTIC_FLEET_CONF_FILE=""
    RESTIC_FLEET_ENV_NAME=""
    RESTIC_FLEET_CONF_NAME=""
    RESTIC_FLEET_INSTANCE=""
    RESTIC_FLEET_FROM_ENV_FILE=""
    RESTIC_FLEET_FROM_ENV_NAME=""
    BACKUP_EXTRA_ARGS=()
    BACKUP_TEMP_FILES=()
    _BACKUP_CONFIG_MODE=""
}

# Reject empty names, path separators, ".", and ".." for derived identifiers.
_validate_safe_name() {
    local _label="$1"
    local _val="$2"
    if [[ -z "${_val}" ]]; then
        restic-fleet::common::err "${_label} must not be empty."
        return 1
    fi
    if [[ "${_val}" == */* || "${_val}" == "." || "${_val}" == ".." ]]; then
        restic-fleet::common::err "Invalid ${_label} (path separators not allowed): ${_val}"
        return 1
    fi
}

# Strip known prefix/suffix conventions from a file basename to derive a name.
# Checks long prefix, short prefix, suffix, and leading dot in that order.
_derive_name() {
    local _caller="$1"
    local _label="$2"
    local _path="$3"
    local _long_prefix="$4"
    local _short_prefix="$5"
    local _suffix="$6"

    if [[ -z "${_path}" ]]; then
        restic-fleet::common::err "${_caller} requires a file path."
        return 1
    fi
    local _base _name
    _base="$(basename -- "${_path}")"
    case "${_base}" in
        "${_long_prefix}"*) _name="${_base#"${_long_prefix}"}" ;;
        "${_short_prefix}"*) _name="${_base#"${_short_prefix}"}" ;;
        *"${_suffix}") _name="${_base%"${_suffix}"}" ;;
        .*) _name="${_base#.}" ;;
        *) _name="${_base}" ;;
    esac
    if [[ -z "${_name}" ]]; then
        restic-fleet::common::err "Unable to derive ${_label} from path: ${_path}"
        return 1
    fi
    printf '%s\n' "${_name}"
}

# Derive the repository environment name from an env file path.
# Recognizes .env.restic.<name>, .env.<name>, <name>.env, leading ".", or
# plain basename.
# Arguments:
#   $1  Path to the environment file.
# Outputs:
#   Writes the derived environment name to stdout.
# Returns:
#   0 on success; 1 if the path is empty or yields an empty name.
restic-fleet::config::derive_env_name() {
    _derive_name "restic-fleet::config::derive_env_name" "environment name" "${1:-}" \
        ".env.restic." ".env." ".env"
}

# Derive the backup config name from a backup config file path.
# Recognizes .conf.backup.<name>, .conf.<name>, <name>.conf, leading ".", or
# plain basename.
# Arguments:
#   $1  Path to the backup config file.
# Outputs:
#   Writes the derived config name to stdout.
# Returns:
#   0 on success; 1 if the path is empty or yields an empty name.
restic-fleet::config::derive_conf_name() {
    _derive_name "restic-fleet::config::derive_conf_name" "backup config name" "${1:-}" \
        ".conf.backup." ".conf." ".conf"
}

# Resolve "<conf>-<env>" via longest matching .conf.backup.* prefix in config_dir.
# Only matches canonical .conf.backup.<conf> and .env.restic.<env> pairs (not
# short .conf.* / .env.* names). Sorting candidates longest-first ensures
# hyphenated config names like "srv-db" match before a shorter prefix "srv".
# Globals:
#   RESTIC_FLEET_CONFIG_DIR, RESTIC_FLEET_CONF_NAME, RESTIC_FLEET_ENV_NAME,
#   RESTIC_FLEET_CONF_FILE, RESTIC_FLEET_ENV_FILE, RESTIC_FLEET_INSTANCE
#       Set on success.
# Arguments:
#   $1  Directory containing .conf.backup.* and .env.restic.* files.
#   $2  Combined "<conf>-<env>" instance identifier (no path separators).
# Returns:
#   0 on match; 1 if directory is missing, instance is invalid, no configs
#   exist, or no matching config/env pair is found.
restic-fleet::config::resolve_instance() {
    local _config_dir="${1:-}"
    local _instance="${2:-}"

    if [[ -z "${_config_dir}" || ! -d "${_config_dir}" ]]; then
        restic-fleet::common::err "Config directory does not exist: ${_config_dir}"
        return 1
    fi
    _config_dir="$(restic-fleet::common::strip_slashes "${_config_dir}")"
    _validate_safe_name "instance" "${_instance}" || return 1

    local -a _conf_names=()
    local _entry _name
    for _entry in "${_config_dir}"/.conf.backup.*; do
        [[ -f "${_entry}" ]] || continue
        _name="${_entry##*/.conf.backup.}"
        [[ -n "${_name}" ]] || continue
        _conf_names+=("${_name}")
    done

    if [[ "${#_conf_names[@]}" -eq 0 ]]; then
        restic-fleet::common::err "No .conf.backup.* files found in config directory: ${_config_dir}"
        return 1
    fi

    # Sort longest config name first so "srv-db" matches before "srv".
    local -a sorted_names=()
    mapfile -t sorted_names < <(
        for _name in "${_conf_names[@]}"; do
            printf '%d\t%s\n' "${#_name}" "${_name}"
        done | LC_ALL=C sort -t $'\t' -k1,1nr -k2,2 | cut -f2-
    )

    local _rest _env_candidate _conf_candidate
    for _name in "${sorted_names[@]}"; do
        [[ "${_instance}" == "${_name}-"* ]] || continue
        _rest="${_instance#"${_name}-"}"
        [[ -n "${_rest}" ]] || continue
        _validate_safe_name "env" "${_rest}" >/dev/null 2>&1 || continue
        _env_candidate="${_config_dir}/.env.restic.${_rest}"
        _conf_candidate="${_config_dir}/.conf.backup.${_name}"
        if [[ -f "${_conf_candidate}" && -f "${_env_candidate}" ]]; then
            RESTIC_FLEET_CONFIG_DIR="${_config_dir}"
            RESTIC_FLEET_CONF_NAME="${_name}"
            RESTIC_FLEET_ENV_NAME="${_rest}"
            RESTIC_FLEET_CONF_FILE="${_conf_candidate}"
            RESTIC_FLEET_ENV_FILE="${_env_candidate}"
            RESTIC_FLEET_INSTANCE="${_instance}"
            return 0
        fi
    done

    restic-fleet::common::err "Unable to resolve instance '${_instance}' in config directory: ${_config_dir}"
    return 1
}

# Verify that a required file path is non-empty and exists as a regular file.
_require_file() {
    local path="$1"
    local missing_msg="$2"
    local not_found_msg="$3"

    if [[ -z "${path}" ]]; then
        restic-fleet::common::err "${missing_msg}"
        return 1
    fi
    if [[ ! -f "${path}" ]]; then
        restic-fleet::common::err "${not_found_msg}: ${path}"
        return 1
    fi
}

# Fail if parse_args left any unrecognized or passthrough arguments.
# Used by runners (such as restic-backup) that disallow extra positional args.
# Globals:
#   BACKUP_EXTRA_ARGS  Checked for length > 0.
# Returns:
#   0 if BACKUP_EXTRA_ARGS is empty; 1 after logging an error otherwise.
restic-fleet::config::reject_extra_args() {
    if [[ "${#BACKUP_EXTRA_ARGS[@]}" -gt 0 ]]; then
        restic-fleet::common::err "Unexpected arguments: ${BACKUP_EXTRA_ARGS[*]}"
        return 1
    fi
}

# Parse mode-specific config CLI flags without sourcing any config files.
# Resets config state first. Splits --flag=value only for the six known config
# flags so unknown passthrough options (e.g., --tag=daily) remain intact in
# BACKUP_EXTRA_ARGS. Stops option parsing at "--", preserving "--" and all
# trailing tokens verbatim in BACKUP_EXTRA_ARGS.
#
# Mode rules:
#   backup  Requires --config-dir + --instance OR --env-file + --conf-file
#           (--backup-conf-name optionally overrides derived conf name).
#   stats   Same as backup, except --conf-file may be omitted when
#           --backup-conf-name is provided.
#   check, prune, env
#           Reject --config-dir/--instance; require --env-file; set
#           RESTIC_FLEET_INSTANCE to RESTIC_FLEET_ENV_NAME.
#   copy    Same as check/prune/env, plus requires --from-env-file.
#   Note:   --conf-file and --backup-conf-name are ignored in check/prune/env/
#           copy, and --from-env-file is ignored outside copy.
#
# Globals:
#   RESTIC_FLEET_*       Reset and populated according to mode and flags.
#   BACKUP_EXTRA_ARGS    Reset and populated with unrecognized/trailing args.
#   BACKUP_TEMP_FILES    Reset to empty array.
#   _BACKUP_CONFIG_MODE  Set to the validated mode string.
# Arguments:
#   $1  Mode: backup, stats, check, prune, env, or copy.
#   $@  CLI flags and optional passthrough arguments.
# Returns:
#   0 on success; 1 on unsupported mode, missing/conflicting flags, missing
#   files/directories, or invalid instance/config names.
restic-fleet::config::parse_args() {
    local _mode="${1:-}"
    case "${_mode}" in
        backup | stats | check | prune | env | copy)
            shift
            ;;
        *)
            restic-fleet::common::err "Unsupported config mode: ${_mode}"
            return 1
            ;;
    esac

    restic-fleet::config::reset_state
    _BACKUP_CONFIG_MODE="${_mode}"

    local _config_dir=""
    local _instance=""
    local _env_file_opt=""
    local _conf_file_opt=""
    local _conf_name_opt=""
    local _from_env_file_opt=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --)
                BACKUP_EXTRA_ARGS+=("$@")
                break
                ;;
            # Split only known --flag=value options so passthrough args like --tag=daily stay intact.
            --config-dir=* | --instance=* | --env-file=* | --conf-file=* | --backup-conf-name=* | --from-env-file=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                ;;
        esac
        case "$1" in
            --config-dir)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" || return 1
                _config_dir="$2"
                shift 2
                ;;
            --instance)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" || return 1
                _instance="$2"
                shift 2
                ;;
            --env-file)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" || return 1
                _env_file_opt="$2"
                shift 2
                ;;
            --conf-file)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" || return 1
                _conf_file_opt="$2"
                shift 2
                ;;
            --backup-conf-name)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" || return 1
                _conf_name_opt="$2"
                shift 2
                ;;
            --from-env-file)
                restic-fleet::common::require_opt_value "$1" "$#" "${2:-}" || return 1
                _from_env_file_opt="$2"
                shift 2
                ;;
            *)
                BACKUP_EXTRA_ARGS+=("$1")
                shift
                ;;
        esac
    done

    case "${_mode}" in
        backup | stats)
            if [[ -n "${_instance}" && -z "${_config_dir}" ]]; then
                restic-fleet::common::err "--instance requires --config-dir."
                return 1
            fi
            if [[ -n "${_config_dir}" && -z "${_instance}" ]]; then
                restic-fleet::common::err "--config-dir requires --instance."
                return 1
            fi
            if [[ -n "${_instance}" ]] && { [[ -n "${_env_file_opt}" || -n "${_conf_file_opt}" ]]; }; then
                restic-fleet::common::err "Cannot combine --config-dir/--instance with --env-file or --conf-file."
                return 1
            fi
            if [[ -n "${_config_dir}" ]]; then
                _config_dir="$(restic-fleet::common::strip_slashes "${_config_dir}")"
                if [[ ! -d "${_config_dir}" ]]; then
                    restic-fleet::common::err "Config directory does not exist: ${_config_dir}"
                    return 1
                fi
            fi

            if [[ -n "${_instance}" ]]; then
                restic-fleet::config::resolve_instance "${_config_dir}" "${_instance}" || return 1
                if [[ -n "${_conf_name_opt}" ]]; then
                    _validate_safe_name "backup-conf-name" "${_conf_name_opt}" || return 1
                    RESTIC_FLEET_CONF_NAME="${_conf_name_opt}"
                fi
            else
                if [[ -n "${_env_file_opt}" ]]; then
                    RESTIC_FLEET_ENV_FILE="${_env_file_opt}"
                    RESTIC_FLEET_ENV_NAME="$(restic-fleet::config::derive_env_name "${_env_file_opt}")" || return 1
                fi
                if [[ -n "${_conf_file_opt}" ]]; then
                    RESTIC_FLEET_CONF_FILE="${_conf_file_opt}"
                    RESTIC_FLEET_CONF_NAME="$(restic-fleet::config::derive_conf_name "${_conf_file_opt}")" || return 1
                fi
                if [[ -n "${_conf_name_opt}" ]]; then
                    _validate_safe_name "backup-conf-name" "${_conf_name_opt}" || return 1
                    RESTIC_FLEET_CONF_NAME="${_conf_name_opt}"
                fi
                _require_file "${RESTIC_FLEET_ENV_FILE}" \
                    "${_mode} mode requires --env-file or --config-dir with --instance." \
                    "Environment file not found" || return 1
                if [[ "${_mode}" == "backup" ]]; then
                    _require_file "${RESTIC_FLEET_CONF_FILE}" \
                        "backup mode requires --conf-file or --config-dir with --instance." \
                        "Backup config file not found" || return 1
                fi
                if [[ -z "${RESTIC_FLEET_CONF_NAME}" ]]; then
                    restic-fleet::common::err \
                        "${_mode} mode requires --backup-conf-name, --conf-file, or --config-dir with --instance."
                    return 1
                fi
                RESTIC_FLEET_CONFIG_DIR="$(
                    restic-fleet::common::strip_slashes "$(dirname -- "${RESTIC_FLEET_ENV_FILE}")"
                )"
                RESTIC_FLEET_INSTANCE="${RESTIC_FLEET_CONF_NAME}-${RESTIC_FLEET_ENV_NAME}"
            fi
            ;;
        check | prune | env | copy)
            if [[ -n "${_config_dir}" || -n "${_instance}" ]]; then
                restic-fleet::common::err "${_mode} mode does not accept --config-dir or --instance; use --env-file."
                return 1
            fi
            if [[ -n "${_env_file_opt}" ]]; then
                RESTIC_FLEET_ENV_FILE="${_env_file_opt}"
                RESTIC_FLEET_ENV_NAME="$(restic-fleet::config::derive_env_name "${_env_file_opt}")" || return 1
                RESTIC_FLEET_INSTANCE="${RESTIC_FLEET_ENV_NAME}"
            fi
            _require_file "${RESTIC_FLEET_ENV_FILE}" \
                "${_mode} mode requires --env-file." \
                "Environment file not found" || return 1
            RESTIC_FLEET_CONFIG_DIR="$(restic-fleet::common::strip_slashes "$(dirname -- "${RESTIC_FLEET_ENV_FILE}")")"

            if [[ "${_mode}" == "copy" ]]; then
                if [[ -n "${_from_env_file_opt}" ]]; then
                    RESTIC_FLEET_FROM_ENV_FILE="${_from_env_file_opt}"
                    RESTIC_FLEET_FROM_ENV_NAME="$(
                        restic-fleet::config::derive_env_name "${_from_env_file_opt}"
                    )" || return 1
                fi
                _require_file "${RESTIC_FLEET_FROM_ENV_FILE}" \
                    "copy mode requires --from-env-file." \
                    "Source environment file not found" || return 1
            fi
            ;;
    esac
}

# Source a .conf.backup.* file directly without set -a so local/array config
# variables stay unexported and do not leak into child process environments.
_source_conf_file() {
    local _file="$1"
    [[ "${_file}" == */* ]] || _file="./${_file}"
    restic-fleet::common::assert_decrypted "${_file}" || return 1
    restic-fleet::common::check_file_perms "${_file}" code || return 1
    # shellcheck disable=SC1090
    source "${_file}"
}

# Layer repository env and mode-specific config files, then parse cmd.
# Takes no arguments; uses _BACKUP_CONFIG_MODE saved by parse_args (defaulting
# to "backup" when unset). Precedence (later files override earlier ones):
#   1. RESTIC_FLEET_ENV_FILE (required) via source_env_file (exported, secret perms).
#   2. RESTIC_FLEET_CONF_FILE (backup mode only, required) via _source_conf_file
#      without set -a so shell-only config values and arrays are not exported.
#   3. RESTIC_FLEET_FROM_ENV_FILE (copy mode only, required) is verified plaintext
#      and checked for secret file permissions without sourcing, so source repo
#      variables never overwrite destination repo settings in this shell.
# Finally calls parse_restic_command so RESTIC_CMD reflects the layered result.
# Globals:
#   _BACKUP_CONFIG_MODE         Active mode set by parse_args (defaults to "backup").
#   RESTIC_FLEET_ENV_FILE       Required target repository env file.
#   RESTIC_FLEET_CONF_FILE      Required backup config file in backup mode.
#   RESTIC_FLEET_FROM_ENV_FILE  Required source env file in copy mode.
#   RESTIC_CMD                  Populated from final REPO_RESTIC_CMD.
# Returns:
#   0 on success; 1 on unexpected argument or if required paths are unset,
#     encrypted, world-writable, or fail to load.
restic-fleet::config::load() {
    if [[ -n "${1+x}" ]]; then
        restic-fleet::common::err "Unexpected argument for restic-fleet::config::load: ${1:-}"
        return 1
    fi

    local _mode="${_BACKUP_CONFIG_MODE:-backup}"

    if [[ -z "${RESTIC_FLEET_ENV_FILE}" ]]; then
        restic-fleet::common::err "RESTIC_FLEET_ENV_FILE is not set; call restic-fleet::config::parse_args first."
        return 1
    fi
    restic-fleet::common::source_env_file "${RESTIC_FLEET_ENV_FILE}" || return 1

    if [[ "${_mode}" == "backup" ]]; then
        if [[ -z "${RESTIC_FLEET_CONF_FILE}" ]]; then
            restic-fleet::common::err "RESTIC_FLEET_CONF_FILE is not set; call restic-fleet::config::parse_args first."
            return 1
        fi
        _source_conf_file "${RESTIC_FLEET_CONF_FILE}" || return 1
    fi

    if [[ "${_mode}" == "copy" ]]; then
        if [[ -z "${RESTIC_FLEET_FROM_ENV_FILE}" ]]; then
            restic-fleet::common::err \
                "RESTIC_FLEET_FROM_ENV_FILE is not set; call restic-fleet::config::parse_args first."
            return 1
        fi
        restic-fleet::common::assert_decrypted "${RESTIC_FLEET_FROM_ENV_FILE}" || return 1
        restic-fleet::common::check_file_perms "${RESTIC_FLEET_FROM_ENV_FILE}" secret || return 1
    fi

    restic-fleet::common::parse_restic_command || return 1
}

# Convenience wrapper that runs parse_args followed by load for a mode.
# Globals:
#   See restic-fleet::config::parse_args and restic-fleet::config::load.
# Arguments:
#   $1  Mode: backup, stats, check, prune, env, or copy.
#   $@  CLI flags forwarded to parse_args.
# Returns:
#   0 on success; 1 if either parse_args or load fails.
restic-fleet::config::init() {
    restic-fleet::config::parse_args "$@" || return 1
    restic-fleet::config::load || return 1
}

# Append non-empty temporary file or directory paths for EXIT cleanup.
# Globals:
#   BACKUP_TEMP_FILES  Non-empty arguments are appended in order.
# Arguments:
#   $@  Zero or more filesystem paths to remove during cleanup.
# Returns:
#   0 always.
restic-fleet::config::register_temp_file() {
    local _path
    for _path in "$@"; do
        if [[ -n "${_path}" ]]; then
            BACKUP_TEMP_FILES+=("${_path}")
        fi
    done
}

# Remove all registered temp paths while refusing unsafe targets.
# Strips trailing slashes before refusing "", "/", ".", and ".." with a warning.
# Deletes existing entries and symlinks (-e || -L) with rm -rf --, then clears
# BACKUP_TEMP_FILES (even if an unsafe entry was skipped).
# Globals:
#   BACKUP_TEMP_FILES  Iterated and reset to empty array.
# Returns:
#   0 always.
restic-fleet::config::cleanup_temp_files() {
    if [[ "${#BACKUP_TEMP_FILES[@]}" -eq 0 ]]; then
        return 0
    fi
    local _path _norm
    for _path in "${BACKUP_TEMP_FILES[@]}"; do
        [[ -n "${_path}" ]] || continue
        _norm="$(restic-fleet::common::strip_slashes "${_path}")"
        case "${_norm}" in
            "" | "/" | "." | "..")
                restic-fleet::common::warn "Refusing to remove unsafe temporary path: ${_path}"
                continue
                ;;
        esac
        if [[ -e "${_path}" || -L "${_path}" ]]; then
            rm -rf -- "${_path}"
        fi
    done
    BACKUP_TEMP_FILES=()
}

# Install an EXIT trap that calls restic-fleet::config::cleanup_temp_files.
# Replaces any previously installed EXIT trap in the current shell.
# Returns:
#   0 always.
restic-fleet::config::install_temp_cleanup_trap() {
    trap 'restic-fleet::config::cleanup_temp_files' EXIT
}
