# shellcheck shell=bash
#
# Backup scope tagging, top-level preview, and standard restic argument builder.
#
# Role:
#   Provides helpers sourced from .conf.backup.<conf> configuration files to
#   detect OS metadata tags, render a sorted top-level include/exclude preview
#   for backup logs, and assemble the BACKUP_ARGS_* array variables consumed by
#   restic-backup.
#
# Sourcing and idempotency:
#   Sourced library (0644, no shebang, no set -euo pipefail). Protected by
#   _RESTIC_FLEET_BACKUP_HELPERS_LOADED so repeated sourcing is a no-op, and self-sources
#   common.sh from its own directory (or ./common.sh) if not already loaded.
#   Does not initialize global variables at source time.
#
# Environment variables and globals:
#   BACKUP_TAG_OS_NAME              Exported by detect_os_tags / build_standard_args.
#   BACKUP_TAG_OS_VERSION           Exported by detect_os_tags / build_standard_args.
#   BACKUP_STAGE_DIR                Set by restic-fleet::backup::create_stage_dir.
#   BACKUP_ARGS_BACKUP              Indexed array set by build_standard_args.
#   BACKUP_ARGS_COMPARE             Indexed array set by build_standard_args.
#   BACKUP_ARGS_FORGET              Indexed array set by build_standard_args.
#   BACKUP_ARGS_STATS               Indexed array set by build_standard_args.
#   BACKUP_TEMP_FILES               Updated via config::register_temp_file when loaded.
#   RESTIC_FLEET_CONF_NAME          Fallback tag prefix; exported by --conf-name.
#   BACKUP_EXTRA_TAGS               Optional comma-separated backup-only tags.
#   RESTIC_FLEET_DSM_VERSION_FILE   Overrides /etc/VERSION on Synology DSM.
#   RESTIC_FLEET_OS_RELEASE_FILE    Overrides /etc/os-release on Linux.
#   NO_COLOR, JOURNAL_STREAM        Consulted by preview --style auto.
#   XDG_RUNTIME_DIR, XDG_CACHE_HOME Candidate staging bases in create_stage_dir.
#   HOME, XDG_*_HOME                Allowlisted vars expanded in exclude files.
#
# Runtime dependencies:
#   find (preview, create_stage_dir), install and chmod (create_stage_dir),
#   optional sudo (preview --sudo), stat (preview --style auto with
#   JOURNAL_STREAM), sw_vers (macOS detect_os_tags), and standard tools (grep,
#   tail, tr, sort).
#
# Compatibility:
#   Never sources host version files or runs eval on exclude patterns. Handles
#   Linux (/etc/os-release, GNU stat -c), Synology DSM (/etc/VERSION and #recycle
#   hash escaping), and macOS (sw_vers, BSD stat -f, symlinked roots via
#   find -H). Uses mapfile (Bash 4.1+, ensured via common.sh re-exec on macOS),
#   avoids local -n namerefs, and guards empty array expansions with
#   ${arr[@]+"${arr[@]}"} for set -u safety on Bash < 4.4.

if [[ -n "${_RESTIC_FLEET_BACKUP_HELPERS_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_BACKUP_HELPERS_LOADED=1

if [[ -z "${_RESTIC_FLEET_COMMON_LOADED:-}" ]]; then
    if [[ "${BASH_SOURCE[0]}" == */* ]]; then
        # shellcheck source=src/lib/common.sh
        source "${BASH_SOURCE[0]%/*}/common.sh"
    else
        # shellcheck source=src/lib/common.sh
        source "./common.sh"
    fi
fi

# Lowercase ASCII letters under LC_ALL=C to avoid locale-dependent folding.
_backup_lower_ascii() {
    printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

# Read the last matching KEY=VALUE entry without sourcing host files and strip
# matching outer quotes. Caller supplies fixed identifier keys for grep -E.
_backup_kv_value() {
    local file="$1"
    local target_key="$2"
    local value=""

    [[ -r "${file}" && ! -d "${file}" ]] || return 1

    value="$(grep -E "^[[:space:]]*${target_key}[[:space:]]*=" "${file}" | tail -n 1)" || return 1
    value="${value#*=}"
    value="${value%$'\r'}"
    value="$(restic-fleet::common::trim_ws "${value}")"
    if ((${#value} >= 2)) && [[ "${value}" == \"*\" || "${value}" == \'*\' ]]; then
        value="${value:1:${#value}-2}"
    fi
    printf '%s\n' "${value}"
}

# Print '<dev>:<ino>' for fd comparison against systemd JOURNAL_STREAM (GNU -c, BSD -f).
# Checks /dev/fd/<n> first and falls back to /proc/self/fd/<n>; -L dereferences
# the descriptor symlink to the underlying journal socket or pipe.
_backup_stdout_dev_ino() {
    local _fd="${1:-1}"
    local _fd_path="/dev/fd/${_fd}"
    [[ -e "${_fd_path}" ]] || _fd_path="/proc/self/fd/${_fd}"
    if [[ -e "${_fd_path}" ]] && stat -L -c '%d:%i' "${_fd_path}" 2>/dev/null; then
        return 0
    fi
    # BSD/macOS stat(1) calls fstat(0) with no operand, avoiding devfs dev:ino on /dev/fd/N.
    stat -f '%d:%i' <&"${_fd}" 2>/dev/null
}

# Expand allowlisted HOME and XDG_{CONFIG,DATA,STATE,CACHE}_HOME variables (with
# XDG defaults when HOME is non-empty), strip trailing slashes, and fail fast on
# any other '$' syntax so malformed exclude rules never fail open.
_backup_expand_vars() {
    local line="$1"
    local line_num="$2"
    local out="" rest="" var_name="" value=""

    while [[ "${line}" == *'$'* ]]; do
        out+="${line%%\$*}"
        rest="${line#*\$}"

        if [[ "${rest}" =~ ^\{([A-Za-z_][A-Za-z0-9_]*)\} ]]; then
            var_name="${BASH_REMATCH[1]}"
            rest="${rest#"${BASH_REMATCH[0]}"}"
        elif [[ "${rest}" =~ ^([A-Za-z_][A-Za-z0-9_]*) ]]; then
            var_name="${BASH_REMATCH[1]}"
            rest="${rest#"${BASH_REMATCH[0]}"}"
        else
            restic-fleet::common::err "Unsupported '\$' syntax in exclude file line ${line_num}."
            return 1
        fi

        case "${var_name}" in
            HOME) value="${HOME:-}" ;;
            XDG_CONFIG_HOME) value="${XDG_CONFIG_HOME:-${HOME:+${HOME}/.config}}" ;;
            XDG_DATA_HOME) value="${XDG_DATA_HOME:-${HOME:+${HOME}/.local/share}}" ;;
            XDG_STATE_HOME) value="${XDG_STATE_HOME:-${HOME:+${HOME}/.local/state}}" ;;
            XDG_CACHE_HOME) value="${XDG_CACHE_HOME:-${HOME:+${HOME}/.cache}}" ;;
            *)
                restic-fleet::common::err "Unsupported variable '\$${var_name}' in exclude file line ${line_num}."
                return 1
                ;;
        esac

        out+="$(restic-fleet::common::strip_slashes "${value}")"
        line="${rest}"
    done

    printf '%s\n' "${out}${line}"
}

# Parse exclude entries: strip CR, comments, and outer whitespace, unescape
# leading '\#', internal '/\#', and '[#]' for restic/DSM paths, expand HOME/XDG
# variables, and strip trailing slashes (preserving '/').
_backup_parse_excludes() {
    local exclude_file="$1"
    local line=""
    local line_num=0

    while IFS= read -r line || [[ -n "${line}" ]]; do
        line_num=$((line_num + 1))
        line="${line%$'\r'}"
        line="${line%%[[:space:]]#*}"
        line="$(restic-fleet::common::trim_ws "${line}")"
        [[ -z "${line}" || "${line}" == \#* ]] && continue

        # Unescape restic and Synology DSM hash patterns (such as [#]recycle or \#recycle).
        [[ "${line}" == \\#* ]] && line="${line#\\}"
        line="${line//\/\\#//#}"
        line="${line//\[#\]/#}"

        if [[ "${line}" == *'$'* ]]; then
            line="$(_backup_expand_vars "${line}" "${line_num}")" || return 1
        fi

        line="$(restic-fleet::common::trim_ws "${line}")"
        line="$(restic-fleet::common::strip_slashes "${line}")"
        [[ -n "${line}" ]] && printf '%s\n' "${line}"
    done <"${exclude_file}"
}

# Detect OS tags without sourcing host files and export BACKUP_TAG_OS_{NAME,VERSION}.
# Maps the host platform from common::detect_platform to stable snapshot tags:
#   - darwin   -> os_name "macos", version from "sw_vers -productVersion"
#   - synology -> os_name "dsm", version from productversion in /etc/VERSION
#   - linux    -> os_name lowercased ID (fallback "linux"), version from VERSION_ID
#   - other    -> os_name "unknown", version "unknown"
# Missing binaries, unreadable metadata files, or absent keys fall back to
# "unknown" (or "linux" for missing Linux ID) instead of failing.
# Globals:
#   RESTIC_FLEET_DSM_VERSION_FILE  Optional override for /etc/VERSION on DSM.
#   RESTIC_FLEET_OS_RELEASE_FILE   Optional override for /etc/os-release on Linux.
#   BACKUP_TAG_OS_NAME             Set and exported (for example: fedora, macos, dsm).
#   BACKUP_TAG_OS_VERSION          Set and exported as "<os_name>:<version>".
# Side effects:
#   Runs sw_vers on macOS or reads metadata files via _backup_kv_value (never
#   sourcing them); exports BACKUP_TAG_OS_NAME and BACKUP_TAG_OS_VERSION.
# Returns:
#   0.
restic-fleet::backup::detect_os_tags() {
    local _platform
    _platform="$(restic-fleet::common::detect_platform)"

    local _os_name="unknown"
    local _os_ver="unknown"

    case "${_platform}" in
        darwin)
            _os_name="macos"
            local _raw_ver=""
            if command -v sw_vers >/dev/null 2>&1; then
                if _raw_ver="$(sw_vers -productVersion 2>/dev/null)"; then
                    _raw_ver="$(restic-fleet::common::trim_ws "${_raw_ver%$'\r'}")"
                else
                    _raw_ver=""
                fi
            fi
            _os_ver="${_raw_ver:-unknown}"
            ;;
        synology)
            _os_name="dsm"
            local _dsm_file="${RESTIC_FLEET_DSM_VERSION_FILE:-/etc/VERSION}"
            local _dsm_ver=""
            _dsm_ver="$(_backup_kv_value "${_dsm_file}" "productversion" || true)"
            _dsm_ver="$(restic-fleet::common::trim_ws "${_dsm_ver}")"
            _os_ver="${_dsm_ver:-unknown}"
            ;;
        linux)
            local _os_rel_file="${RESTIC_FLEET_OS_RELEASE_FILE:-/etc/os-release}"
            local _raw_id=""
            local _raw_ver_id=""
            _raw_id="$(_backup_kv_value "${_os_rel_file}" "ID" || true)"
            _raw_id="$(restic-fleet::common::trim_ws "${_raw_id}")"
            if [[ -n "${_raw_id}" ]]; then
                _os_name="$(_backup_lower_ascii "${_raw_id}")"
            else
                _os_name="linux"
            fi
            _raw_ver_id="$(_backup_kv_value "${_os_rel_file}" "VERSION_ID" || true)"
            _raw_ver_id="$(restic-fleet::common::trim_ws "${_raw_ver_id}")"
            _os_ver="${_raw_ver_id:-unknown}"
            ;;
    esac

    BACKUP_TAG_OS_NAME="${_os_name}"
    BACKUP_TAG_OS_VERSION="${_os_name}:${_os_ver}"
    export BACKUP_TAG_OS_NAME BACKUP_TAG_OS_VERSION
}

# Print sorted top-level included/excluded scope entries for <folder> [exclude-file|-] [extras...].
# Enumerates immediate children of <folder> using "find -mindepth 1 -maxdepth 1"
# (sorted under LC_ALL=C) and labels each entry "[+]" or "[-] ... (excluded)"
# against parsed exclude entries. Intended for .conf.backup.<conf> files so
# backup logs show the active scope before restic runs.
#
# Matching is exact against the normalized full entry path (collapsing any
# leading "//" produced when <folder> is "/") or its basename; it does not
# emulate full restic glob syntax. Extra positional paths after exclude-file are
# appended verbatim as "[+]" without filesystem checks or exclude matching.
#
# In "--style auto", picks "ansi" (dim gray) on a TTY unless NO_COLOR is set;
# otherwise duplicates fd 1 before command substitution and compares its
# <dev>:<ino> against JOURNAL_STREAM to pick "journald" (<7> debug prefix) or
# "plain". Fails fast on unreadable/directory exclude files or invalid '$'
# variable syntax so broken exclude rules stop the backup job immediately.
# Globals:
#   NO_COLOR         When non-empty, suppresses ANSI styling in auto mode.
#   JOURNAL_STREAM   Compared against stdout <dev>:<ino> in auto mode.
#   HOME, XDG_*      Allowlisted variables expanded inside exclude-file.
# Arguments:
#   --follow-root     Pass -H to find (for symlinked roots such as macOS /srv).
#   --sudo            Prefix find with sudo and skip local [ -d <folder> ] check.
#   --style <mode>    Output style: auto (default), ansi, journald, or plain
#                     (also accepts --style=<mode>).
#   --                End option parsing.
#   <folder>          Required target directory to enumerate.
#   [exclude-file|-]  Optional exclude file path, or "-" / "" to skip parsing.
#   [extra-files...]  Optional additional paths printed unconditionally as "[+]".
# Outputs:
#   Writes header and sorted scope lines to stdout; diagnostics go to stderr.
# Side effects:
#   Invokes find (and optionally sudo, stat, and sort) to inspect <folder>.
# Returns:
#   0 on success.
#   1 on unknown option, missing/invalid --style, missing or non-directory
#     <folder> (unless --sudo), unreadable or malformed exclude file, or find
#     failure.
restic-fleet::backup::preview() {
    local _follow_root=0
    local _use_sudo=0
    local _style="auto"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --follow-root)
                _follow_root=1
                shift
                ;;
            --sudo)
                _use_sudo=1
                shift
                ;;
            --style)
                if [[ $# -lt 2 ]]; then
                    restic-fleet::common::err \
                        "restic-fleet::backup::preview option $1 requires a value (auto, ansi, journald, or plain)."
                    return 1
                fi
                _style="$2"
                shift 2
                ;;
            --style=*)
                _style="${1#--style=}"
                shift
                ;;
            --)
                shift
                break
                ;;
            -*)
                restic-fleet::common::err "Unknown option for restic-fleet::backup::preview: $1"
                return 1
                ;;
            *)
                break
                ;;
        esac
    done

    case "${_style}" in
        auto | ansi | journald | plain) ;;
        *)
            restic-fleet::common::err \
                "Invalid style for restic-fleet::backup::preview (expected auto, ansi, journald, or plain): ${_style}"
            return 1
            ;;
    esac

    if [[ $# -lt 1 || -z "${1:-}" ]]; then
        restic-fleet::common::err "restic-fleet::backup::preview requires a target folder."
        return 1
    fi

    local _folder="$1"
    shift

    local _exclude_file=""
    if [[ $# -gt 0 ]]; then
        _exclude_file="$1"
        shift
    fi

    local -a _extra_files=()
    if [[ $# -gt 0 ]]; then
        _extra_files=("$@")
    fi

    local -a _excludes=()
    if [[ -n "${_exclude_file}" && "${_exclude_file}" != "-" ]]; then
        if [[ ! -r "${_exclude_file}" || -d "${_exclude_file}" ]]; then
            restic-fleet::common::err "Exclude file does not exist or is not readable: ${_exclude_file}"
            return 1
        fi
        local _parsed_excludes=""
        if ! _parsed_excludes="$(_backup_parse_excludes "${_exclude_file}")"; then
            restic-fleet::common::err "Failed to parse exclude file: ${_exclude_file}"
            return 1
        fi
        if [[ -n "${_parsed_excludes}" ]]; then
            mapfile -t _excludes <<<"${_parsed_excludes}"
        fi
    fi

    if [[ "${_use_sudo}" -eq 0 && ! -d "${_folder}" ]]; then
        restic-fleet::common::err "Backup scope folder does not exist or is not a directory: ${_folder}"
        return 1
    fi

    local _effective_style="${_style}"
    if [[ "${_effective_style}" == "auto" ]]; then
        if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
            _effective_style="ansi"
        elif [[ -n "${JOURNAL_STREAM:-}" ]]; then
            local _backup_fd=""
            local _stdout_id=""
            # Duplicate stdout because command substitution redirects fd 1 to a pipe.
            if exec {_backup_fd}>&1; then
                _stdout_id="$(_backup_stdout_dev_ino "${_backup_fd}" || true)"
                exec {_backup_fd}>&-
            fi
            if [[ -n "${_stdout_id}" && "${_stdout_id}" == "${JOURNAL_STREAM}" ]]; then
                _effective_style="journald"
            else
                _effective_style="plain"
            fi
        else
            _effective_style="plain"
        fi
    fi

    local _prefix=""
    local _suffix=""
    case "${_effective_style}" in
        ansi)
            _prefix=$'\033[0;38;5;245m'
            _suffix=$'\033[0m'
            ;;
        journald)
            _prefix='<7>'
            ;;
    esac

    local _find_root
    _find_root="$(restic-fleet::common::strip_slashes "${_folder}")"

    local -a _find_cmd=()
    if [[ "${_use_sudo}" -eq 1 ]]; then
        _find_cmd+=(sudo)
    fi
    _find_cmd+=(find)
    if [[ "${_follow_root}" -eq 1 ]]; then
        _find_cmd+=(-H)
    fi
    _find_cmd+=("${_find_root}" -mindepth 1 -maxdepth 1)

    local _raw_entries=""
    if ! _raw_entries="$("${_find_cmd[@]}")"; then
        restic-fleet::common::err "Failed to enumerate top-level entries for: ${_folder}"
        return 1
    fi

    local -a _entries=()
    if [[ -n "${_raw_entries}" ]]; then
        mapfile -t _entries < <(printf '%s\n' "${_raw_entries}" | LC_ALL=C sort)
    fi

    printf "Top-level backup scope for '%s':\n" "${_folder}"

    local _entry _base _pat _is_excluded
    for _entry in ${_entries[@]+"${_entries[@]}"}; do
        [[ -n "${_entry}" ]] || continue
        while [[ "${_entry}" == //* ]]; do
            _entry="${_entry#/}"
        done
        _base="${_entry##*/}"
        _is_excluded=0
        for _pat in ${_excludes[@]+"${_excludes[@]}"}; do
            if [[ "${_entry}" == "${_pat}" || "${_base}" == "${_pat}" ]]; then
                _is_excluded=1
                break
            fi
        done
        if [[ "${_is_excluded}" -eq 1 ]]; then
            printf '%s  [-] %-24s (excluded)%s\n' "${_prefix}" "${_entry}" "${_suffix}"
        else
            printf '  [+] %s\n' "${_entry}"
        fi
    done

    local _extra
    for _extra in ${_extra_files[@]+"${_extra_files[@]}"}; do
        [[ -n "${_extra}" ]] || continue
        printf '  [+] %s\n' "${_extra}"
    done
}

# Build BACKUP_ARGS_{BACKUP,COMPARE,FORGET,STATS} arrays from structured options.
# Validates retention counts and flag inputs, resolves tag prefix, host name,
# and OS tags, unsets any prior definitions, and assigns the four indexed
# argument arrays read in-process by restic-backup:
#   - BACKUP_ARGS_BACKUP: (--exclude-caches --cleanup-cache
#     --host <host> --tag <prefix>,<os_name>,<os_version>[,<extra_tags>]
#     [<exclude_flag> <exclude_file>] [<targets...>])
#   - BACKUP_ARGS_COMPARE / BACKUP_ARGS_STATS:
#     (--host <host> --tag <prefix>,<os_name>)
#   - BACKUP_ARGS_FORGET: (retention flags --group-by <group_by> --host <host>
#     [--keep-tag <tag>] --tag <prefix>,<os_name>) (intentionally omits --prune;
#     BACKUP_PRUNE_MODE in restic-backup controls pruning).
#
# --group-by defaults to "host" rather than "host,tags" because --host and
# --tag <prefix>,<os_name> already isolate each config, keeping OS upgrades,
# BACKUP_EXTRA_TAGS changes, and ephemeral dump paths in one continuous
# retention group. BACKUP_EXTRA_TAGS is trimmed of outer whitespace and
# commas and appended only to BACKUP_ARGS_BACKUP so query tags remain stable.
#
# Each option and target path is stored as its own array element (unexported,
# since .conf.backup.* files are sourced in-process without set -a), preserving
# spaces and glob characters intact. Append extra flags after the call with
# BACKUP_ARGS_BACKUP+=(--one-file-system). To override OS tags, set both
# BACKUP_TAG_OS_NAME and BACKUP_TAG_OS_VERSION to non-empty strings before
# calling; otherwise detect_os_tags runs automatically.
# Globals:
#   RESTIC_FLEET_CONF_NAME  Read as tag-prefix fallback; updated and exported
#                           when --conf-name is non-empty.
#   BACKUP_TAG_OS_NAME      Auto-detected via detect_os_tags if empty.
#   BACKUP_TAG_OS_VERSION   Auto-detected via detect_os_tags if empty.
#   BACKUP_EXTRA_TAGS       Optional comma-separated tags for backup only.
#   BACKUP_ARGS_BACKUP      Unset and assigned as an indexed array.
#   BACKUP_ARGS_COMPARE     Unset and assigned as an indexed array.
#   BACKUP_ARGS_FORGET      Unset and assigned as an indexed array.
#   BACKUP_ARGS_STATS       Unset and assigned as an indexed array.
# Arguments (all named options accept --opt value or --opt=value):
#   --conf-name <name>         Sets RESTIC_FLEET_CONF_NAME; default for --tag-prefix.
#   --host <host>              Snapshot host (default: common::host_name).
#   --tag-prefix <prefix>      Primary tag (falls back to --conf-name, then
#                              RESTIC_FLEET_CONF_NAME; required if all are empty).
#   --exclude-file <path>      Optional exclude file added to backup args.
#   --exclude-flag <flag>      Exclude flag name (default --iexclude-file;
#                              must be non-empty).
#   --group-by <spec>          Forget grouping (default host; must be non-empty
#                              and contain no whitespace).
#   --keep-tag <tag>           Protected tag (default keep; pass "" to omit).
#   --keep-last <n>            Keep last N snapshots (default 10; integer >= 0).
#   --keep-daily <n>           Keep daily snapshots (default 7; integer >= 0).
#   --keep-weekly <n>          Keep weekly snapshots (default 4; integer >= 0).
#   --keep-monthly <n>         Keep monthly snapshots (default 12; integer >= 0).
#   --keep-yearly <n>          Keep yearly snapshots (default 5; integer >= 0).
#   --                         End option parsing.
#   [targets...]               Positional backup paths appended to backup args.
# Side effects:
#   May invoke detect_os_tags and common::host_name; unsets and sets
#   BACKUP_ARGS_* arrays (and exports RESTIC_FLEET_CONF_NAME when --conf-name
#   is given).
# Returns:
#   0 on success.
#   1 on unknown option, missing option value, non-integer --keep-*, empty
#     --exclude-flag, empty or whitespace-containing --group-by, missing tag
#     prefix, empty host name, readonly BACKUP_ARGS_*, or detect_os_tags
#     failure.
restic-fleet::backup::build_standard_args() {
    local _conf_name=""
    local _host=""
    local _tag_prefix=""
    local _exclude_file=""
    local _exclude_flag="--iexclude-file"
    local _group_by="host"
    local _keep_tag="keep"
    local _keep_last="10"
    local _keep_daily="7"
    local _keep_weekly="4"
    local _keep_monthly="12"
    local _keep_yearly="5"
    local -a _targets=()

    local _opt _val
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --conf-name | --host | --tag-prefix | --exclude-file | --exclude-flag | \
                --group-by | --keep-tag | --keep-last | --keep-daily | --keep-weekly | \
                --keep-monthly | --keep-yearly)
                if [[ $# -lt 2 ]]; then
                    restic-fleet::common::err "restic-fleet::backup::build_standard_args option $1 requires a value."
                    return 1
                fi
                _opt="$1"
                _val="$2"
                shift 2
                ;;
            --conf-name=* | --host=* | --tag-prefix=* | --exclude-file=* | --exclude-flag=* | \
                --group-by=* | --keep-tag=* | --keep-last=* | --keep-daily=* | --keep-weekly=* | \
                --keep-monthly=* | --keep-yearly=*)
                _opt="${1%%=*}"
                _val="${1#*=}"
                shift
                ;;
            --)
                shift
                if [[ $# -gt 0 ]]; then
                    _targets+=("$@")
                fi
                break
                ;;
            -*)
                restic-fleet::common::err "Unknown option for restic-fleet::backup::build_standard_args: $1"
                return 1
                ;;
            *)
                _targets+=("$1")
                shift
                continue
                ;;
        esac

        case "${_opt}" in
            --conf-name) _conf_name="${_val}" ;;
            --host) _host="${_val}" ;;
            --tag-prefix) _tag_prefix="${_val}" ;;
            --exclude-file) _exclude_file="${_val}" ;;
            --exclude-flag) _exclude_flag="${_val}" ;;
            --group-by) _group_by="${_val}" ;;
            --keep-tag) _keep_tag="${_val}" ;;
            --keep-last) _keep_last="${_val}" ;;
            --keep-daily) _keep_daily="${_val}" ;;
            --keep-weekly) _keep_weekly="${_val}" ;;
            --keep-monthly) _keep_monthly="${_val}" ;;
            --keep-yearly) _keep_yearly="${_val}" ;;
        esac
    done

    local _opt_pair _opt_name _opt_val
    for _opt_pair in \
        "--keep-last:${_keep_last}" \
        "--keep-daily:${_keep_daily}" \
        "--keep-weekly:${_keep_weekly}" \
        "--keep-monthly:${_keep_monthly}" \
        "--keep-yearly:${_keep_yearly}"; do
        _opt_name="${_opt_pair%%:*}"
        _opt_val="${_opt_pair#*:}"
        if [[ ! "${_opt_val}" =~ ^[0-9]+$ ]]; then
            restic-fleet::common::err \
                "restic-fleet::backup::build_standard_args ${_opt_name} must be a non-negative integer: ${_opt_val}"
            return 1
        fi
    done

    if [[ -z "${_exclude_flag}" ]]; then
        restic-fleet::common::err "restic-fleet::backup::build_standard_args --exclude-flag must not be empty."
        return 1
    fi

    if [[ -z "${_group_by}" || "${_group_by}" == *[[:space:]]* ]]; then
        restic-fleet::common::err "restic-fleet::backup::build_standard_args --group-by must not be empty or whitespace."
        return 1
    fi

    if [[ -z "${_tag_prefix}" ]]; then
        _tag_prefix="${_conf_name:-${RESTIC_FLEET_CONF_NAME:-}}"
    fi
    if [[ -z "${_tag_prefix}" ]]; then
        restic-fleet::common::err "restic-fleet::backup::build_standard_args requires --tag-prefix or --conf-name."
        return 1
    fi

    if [[ -z "${_host}" ]]; then
        _host="$(restic-fleet::common::host_name)"
    fi
    if [[ -z "${_host}" ]]; then
        restic-fleet::common::err "restic-fleet::backup::build_standard_args could not determine host name."
        return 1
    fi

    if [[ -z "${BACKUP_TAG_OS_NAME:-}" || -z "${BACKUP_TAG_OS_VERSION:-}" ]]; then
        restic-fleet::backup::detect_os_tags || return 1
    fi

    local _query_tags="${_tag_prefix},${BACKUP_TAG_OS_NAME}"
    local _backup_tags="${_tag_prefix},${BACKUP_TAG_OS_NAME},${BACKUP_TAG_OS_VERSION}"
    local _extra_tags="${BACKUP_EXTRA_TAGS:-}"
    _extra_tags="${_extra_tags#"${_extra_tags%%[![:space:],]*}"}"
    _extra_tags="${_extra_tags%"${_extra_tags##*[![:space:],]}"}"
    if [[ -n "${_extra_tags}" ]]; then
        _backup_tags="${_backup_tags},${_extra_tags}"
    fi

    local -a _backup_parts=(
        --exclude-caches
        --cleanup-cache
        --host "${_host}"
        --tag "${_backup_tags}"
    )
    if [[ -n "${_exclude_file}" ]]; then
        _backup_parts+=("${_exclude_flag}" "${_exclude_file}")
    fi
    _backup_parts+=(${_targets[@]+"${_targets[@]}"})

    local -a _prune_parts=(
        --keep-last "${_keep_last}"
        --keep-daily "${_keep_daily}"
        --keep-weekly "${_keep_weekly}"
        --keep-monthly "${_keep_monthly}"
        --keep-yearly "${_keep_yearly}"
        --group-by "${_group_by}"
        --host "${_host}"
    )
    if [[ -n "${_keep_tag}" ]]; then
        _prune_parts+=(--keep-tag "${_keep_tag}")
    fi
    _prune_parts+=(--tag "${_query_tags}")

    unset -v BACKUP_ARGS_BACKUP BACKUP_ARGS_COMPARE BACKUP_ARGS_FORGET BACKUP_ARGS_STATS || return 1
    # shellcheck disable=SC2034
    BACKUP_ARGS_BACKUP=("${_backup_parts[@]}")
    # shellcheck disable=SC2034
    BACKUP_ARGS_COMPARE=(--host "${_host}" --tag "${_query_tags}")
    # shellcheck disable=SC2034
    BACKUP_ARGS_FORGET=("${_prune_parts[@]}")
    # shellcheck disable=SC2034
    BACKUP_ARGS_STATS=(--host "${_host}" --tag "${_query_tags}")

    if [[ -n "${_conf_name}" ]]; then
        RESTIC_FLEET_CONF_NAME="${_conf_name}"
        export RESTIC_FLEET_CONF_NAME
    fi
}

# Create a private 0700 staging directory and register it for EXIT cleanup.
# Picks the first existing, writable, non-world-writable base from
# XDG_RUNTIME_DIR, /run, and XDG_CACHE_HOME (default $HOME/.cache when HOME is
# set). Creates and validates both <base>/restic-fleet-stage and
# <base>/restic-fleet-stage/<name> as non-symlink directories owned by the
# current user with mode 0700. Only the <name> leaf directory is registered via
# config::register_temp_file (when loaded) so concurrent jobs do not delete
# each other's files.
#
# Sets BACKUP_STAGE_DIR directly so callers and shellcheck -x can reference it
# without namerefs, printf -v, or subshells (keeping BACKUP_TEMP_FILES updates
# in the caller's shell).
# Globals:
#   XDG_RUNTIME_DIR, XDG_CACHE_HOME, HOME  Candidate staging bases.
#   BACKUP_STAGE_DIR                       Set to the created leaf directory.
#   BACKUP_TEMP_FILES                      Updated via config::register_temp_file
#                                          when config.sh is loaded.
# Arguments:
#   $1  Safe leaf directory name (^[A-Za-z0-9._-]+$, not ".", "..", or "-*").
# Side effects:
#   Creates/chmods <base>/restic-fleet-stage[/<name>], registers the leaf path
#   for cleanup when config.sh is loaded, and sets BACKUP_STAGE_DIR.
# Returns:
#   0 on success; 1 on invalid argument, no safe base directory, or unsafe
#   existing path (symlink, non-directory, or not owned by the current user).
restic-fleet::backup::create_stage_dir() {
    if [[ $# -ne 1 ]]; then
        restic-fleet::common::err "Usage: restic-fleet::backup::create_stage_dir <name>"
        return 1
    fi

    local _name="$1"
    local _name_re='^[A-Za-z0-9._-]+$'
    if [[ -z "${_name}" || "${_name}" == "." || "${_name}" == ".." ||
        "${_name}" == -* || ! "${_name}" =~ ${_name_re} ]]; then
        restic-fleet::common::err "Invalid staging directory name: ${_name}"
        return 1
    fi

    local _base=""
    local _cand
    local _cache_default="${HOME:+${HOME}/.cache}"
    for _cand in "${XDG_RUNTIME_DIR:-}" "/run" "${XDG_CACHE_HOME:-${_cache_default}}"; do
        [[ -n "${_cand}" && -d "${_cand}" && -w "${_cand}" ]] || continue
        if [[ -n "$(find -L "${_cand}" -maxdepth 0 -prune ! -perm -0002 2>/dev/null)" ]]; then
            _base="$(restic-fleet::common::strip_slashes "${_cand}")"
            [[ "${_base}" == "/" ]] && _base=""
            break
        fi
    done
    if [[ -z "${_base}" ]]; then
        restic-fleet::common::err "No writable non-world-writable staging directory found."
        return 1
    fi

    local _root="${_base}/restic-fleet-stage"
    local _dir="${_root}/${_name}"
    local _path
    for _path in "${_root}" "${_dir}"; do
        if [[ -e "${_path}" || -L "${_path}" ]]; then
            if [[ -L "${_path}" || ! -d "${_path}" || ! -O "${_path}" ]]; then
                restic-fleet::common::err "Unsafe staging directory: ${_path}"
                return 1
            fi
        fi
        install -d -m 0700 -- "${_path}" || return 1
        if [[ -L "${_path}" || ! -d "${_path}" || ! -O "${_path}" ]]; then
            restic-fleet::common::err "Unsafe staging directory: ${_path}"
            return 1
        fi
        chmod -- 0700 "${_path}" || return 1
    done

    if declare -F restic-fleet::config::register_temp_file >/dev/null 2>&1; then
        restic-fleet::config::register_temp_file "${_dir}"
    fi

    # shellcheck disable=SC2034
    BACKUP_STAGE_DIR="${_dir}"
}
