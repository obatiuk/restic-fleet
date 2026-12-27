#!/usr/bin/env bash
set -euo pipefail

_CHECK_PII_TMP_DIR=""
DISPLAY_PREFIX=""
declare -a CANDIDATE_FILES=()

_usage() {
    cat <<'EOF'
Usage: check-pii.sh [options] [path...]

Scan repository or specified files for personal paths, private IPs, internal
domains, non-RFC-2606 emails, private keys, secret tokens, and git-crypt blobs.

Options:
  --staged                 Scan staged Git index content instead of working tree
  --deny-file <path>       Load additional case-insensitive ERE patterns (repeatable)
  --no-default-denylist    Skip auto-loading .pii-denylist and XDG pii-denylist
  --no-current-user        Skip checking for the active OS username
  -h, --help               Show this help message
EOF
}

_cleanup() {
    if [[ -n "${_CHECK_PII_TMP_DIR}" ]]; then
        rm -rf -- "${_CHECK_PII_TMP_DIR}"
    fi
}

_resolve_current_user() {
    local raw_user
    raw_user="${PII_CURRENT_USER:-$(id -un 2>/dev/null || true)}"
    case "${raw_user}" in
        "" | root | runner | runneradmin | ubuntu | user | admin | nobody | \
            ci | test | alice | bob | vscode | codespace | container) ;;
        *)
            if [[ "${#raw_user}" -ge 3 ]]; then
                printf '%s' "${raw_user}"
            fi
            ;;
    esac
}

_load_deny_patterns() {
    local merged_deny="$1"
    local use_default="$2"
    shift 2

    local -a files=()
    if [[ $# -gt 0 ]]; then
        files=("$@")
    fi
    if [[ -n "${PII_DENY_FILE:-}" ]]; then
        files+=("${PII_DENY_FILE}")
    fi

    local df line
    for df in ${files[@]+"${files[@]}"}; do
        if [[ ! -r "${df}" ]]; then
            printf 'ERROR: deny file is not readable: %s\n' "${df}" >&2
            exit 2
        fi
    done

    if [[ "${use_default}" -eq 1 ]]; then
        local xdg_deny="${XDG_CONFIG_HOME:-${HOME}/.config}/restic-fleet/pii-denylist"
        for df in ".pii-denylist" "${xdg_deny}"; do
            if [[ -r "${df}" ]]; then
                files+=("${df}")
            fi
        done
    fi

    : >"${merged_deny}"
    for df in ${files[@]+"${files[@]}"}; do
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "${line}" || "${line}" == \#* ]] && continue
            printf '%s\n' "${line}" >>"${merged_deny}"
        done <"${df}"
    done
}

_collect_dir_files() {
    local dir="$1"
    local f
    while IFS= read -r -d '' f; do
        CANDIDATE_FILES+=("${f}")
    done < <(find "${dir}" -path '*/.git' -prune -o -type f -print0)
}

_collect_candidates() {
    local staged="$1"
    local stage_root="$2"
    shift 2

    if [[ "${staged}" -eq 1 ]]; then
        if [[ $# -gt 0 ]]; then
            printf 'ERROR: --staged cannot be combined with explicit path arguments.\n' >&2
            exit 2
        fi
        if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            printf 'ERROR: --staged requires a Git working tree.\n' >&2
            exit 2
        fi
        mkdir -p "${stage_root}"
        DISPLAY_PREFIX="${stage_root}/"
        local rel dest
        while IFS= read -r -d '' rel; do
            if [[ "$(git cat-file -t ":${rel}" 2>/dev/null || true)" != "blob" ]]; then
                continue
            fi
            dest="${stage_root}/${rel}"
            mkdir -p "$(dirname "${dest}")"
            git show ":${rel}" >"${dest}"
            CANDIDATE_FILES+=("${dest}")
        done < <(git diff --cached --name-only --diff-filter=ACM -z)
    elif [[ $# -eq 1 && -d "$1" ]]; then
        local target="$1"
        while [[ "${target}" != "/" && "${target}" == */ ]]; do
            target="${target%/}"
        done
        if [[ "${target}" == "/" ]]; then
            DISPLAY_PREFIX="/"
        else
            DISPLAY_PREFIX="${target}/"
        fi
        _collect_dir_files "${target}"
    elif [[ $# -gt 0 ]]; then
        local target
        for target in "$@"; do
            if [[ -d "${target}" ]]; then
                _collect_dir_files "${target}"
            elif [[ -f "${target}" ]]; then
                CANDIDATE_FILES+=("${target}")
            else
                printf 'ERROR: path not found: %s\n' "${target}" >&2
                exit 2
            fi
        done
    elif git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        local rel
        while IFS= read -r -d '' rel; do
            if [[ -f "${rel}" ]]; then
                CANDIDATE_FILES+=("${rel}")
            fi
        done < <(git ls-files -z --cached --others --exclude-standard)
    else
        _collect_dir_files "."
    fi
}

_is_git_crypt_blob() {
    local hex
    hex="$(head -c 9 -- "$1" | LC_ALL=C od -An -tx1 2>/dev/null | tr -d ' \n\t')"
    [[ "${hex}" == "004749544352595054" ]]
}

_is_binary_file() {
    local nul_count
    nul_count="$(LC_ALL=C tr -cd '\000' <"$1" | wc -c | tr -d ' \t\n\r')"
    [[ "${nul_count}" != "0" ]]
}

_display_path() {
    local path="$1"
    if [[ -n "${DISPLAY_PREFIX}" && "${DISPLAY_PREFIX}" != ./* && "${path}" == ./* ]]; then
        path="${path#./}"
    fi
    if [[ -n "${DISPLAY_PREFIX}" && "${path}" == "${DISPLAY_PREFIX}"* ]]; then
        printf '%s' "${path#"${DISPLAY_PREFIX}"}"
    else
        printf '%s' "${path#./}"
    fi
}

_scan_text_files() {
    local merged_deny="$1"
    local current_user="$2"
    shift 2

    _PII_DENY_FILE="${merged_deny}" \
        _PII_CURRENT_USER="${current_user}" \
        _PII_DISPLAY_PREFIX="${DISPLAY_PREFIX}" \
        LC_ALL=C awk '
BEGIN {
    deny_file = ENVIRON["_PII_DENY_FILE"]
    current_user = ENVIRON["_PII_CURRENT_USER"]
    display_prefix = ENVIRON["_PII_DISPLAY_PREFIX"]
    deny_count = 0
    if (deny_file != "") {
        while ((getline pat < deny_file) > 0) {
            if (pat != "") {
                deny_pats[++deny_count] = tolower(pat)
            }
        }
        close(deny_file)
    }
    cu_lower = tolower(current_user)
    cu_len = length(cu_lower)
    gh_prefix = "https://github.com/"
    gh_len = length(gh_prefix)
    shields_gh_prefix = "https://img.shields.io/github/v/tag/"
    shields_gh_len = length(shields_gh_prefix)
    found = 0
    in_changelog = 0
}

function fmt_path(p) {
    if (display_prefix != "") {
        if (substr(display_prefix, 1, 2) != "./" && substr(p, 1, 2) == "./") {
            p = substr(p, 3)
        }
        if (index(p, display_prefix) == 1) {
            return substr(p, length(display_prefix) + 1)
        }
    }
    if (substr(p, 1, 2) == "./") {
        return substr(p, 3)
    }
    return p
}

function report(rule, detail) {
    printf "ERROR: %s:%d: %s: %s\n", fmt_path(FILENAME), FNR, rule, detail > "/dev/stderr"
    found = 1
}

function is_allowed_user(u) {
    return (u == "alice" || u == "bob" || u == "user" || u == "username")
}

function is_allowed_email_domain(d) {
    if (d == "example.com" || d == "example.org" || d == "example.net" || d == "localhost") {
        return 1
    }
    if (d ~ /\.(example\.com|example\.org|example\.net|example|invalid|test|localhost)$/) {
        return 1
    }
    if (d ~ /\.(service|timer|target|socket|mount|automount|slice|scope|path|device|swap|conf|tmpl|plist)$/) {
        return 1
    }
    return 0
}

function is_license_copyright(path, low, user) {
    if (path != "LICENSE") {
        return 0
    }
    if (!match(low, /^copyright \(c\) [0-9][0-9][0-9][0-9](-[0-9][0-9][0-9][0-9])? /)) {
        return 0
    }
    return (substr(low, RLENGTH + 1) == user)
}

function is_rpm_changelog_header(path, line, in_changelog) {
    if (path != "packaging/rpm/restic-fleet.spec" || !in_changelog) {
        return 0
    }
    return (line ~ /^\* (Mon|Tue|Wed|Thu|Fri|Sat|Sun) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [ 0-9][0-9] [0-9][0-9][0-9][0-9] [^<>@]+ <[^<>[:space:]@]+@[^<>[:space:]@]+> - [0-9][A-Za-z0-9._~^+:-]*[[:space:]]*$/)
}

function is_exempt_gh_url(low, abs_pos, cu_len, next_ch, prefix, prefix_len,    before_p, repo_ch) {
    if (abs_pos <= prefix_len || next_ch != "/") {
        return 0
    }
    if (substr(low, abs_pos - prefix_len, prefix_len) != prefix) {
        return 0
    }
    before_p = (abs_pos - prefix_len > 1 ? substr(low, abs_pos - prefix_len - 1, 1) : "")
    repo_ch = substr(low, abs_pos + cu_len + 1, 1)
    return (before_p != "/" && before_p !~ /[a-z0-9._-]/ && repo_ch ~ /^[a-z0-9._-]$/)
}

function scan_token(text, re, min_len, max_len, prev_bad, label,    rest, prev_ch, tok, len) {
    rest = text
    while (match(rest, re)) {
        prev_ch = (RSTART > 1 ? substr(rest, RSTART - 1, 1) : "")
        tok = substr(rest, RSTART, RLENGTH)
        len = length(tok)
        if ((prev_bad == "" || prev_ch !~ prev_bad) && len >= min_len && (max_len == 0 || len <= max_len)) {
            report("secret-token", label)
        }
        rest = substr(rest, RSTART + RLENGTH)
    }
}

{
    line = $0
    low = tolower(line)
    if (FNR == 1) {
        in_changelog = 0
    }
    if (line ~ /^%changelog[[:space:]]*$/) {
        in_changelog = 1
    } else if (in_changelog && line ~ /^%[a-zA-Z]/) {
        in_changelog = 0
    }

    # 1. Personal Linux, Fedora Silverblue, macOS, and Windows home paths
    rest = line
    offset = 0
    while (match(rest, /\/(var\/home|home|Users)\/[a-zA-Z0-9._-]+/)) {
        abs_start = offset + RSTART
        prev_ch = (abs_start > 1 ? substr(line, abs_start - 1, 1) : "")
        seg = substr(rest, RSTART, RLENGTH)
        if (prev_ch !~ /[a-zA-Z0-9._-]/) {
            nparts = split(seg, parts, "/")
            if (!is_allowed_user(parts[nparts])) {
                report("personal-home-path", seg)
            }
        }
        offset += RSTART + RLENGTH - 1
        rest = substr(rest, RSTART + RLENGTH)
    }
    rest = line
    offset = 0
    while (match(rest, /[Cc]:\\[Uu]sers\\[a-zA-Z0-9._-]+/)) {
        abs_start = offset + RSTART
        prev_ch = (abs_start > 1 ? substr(line, abs_start - 1, 1) : "")
        seg = substr(rest, RSTART, RLENGTH)
        if (prev_ch !~ /[a-zA-Z0-9._-]/) {
            split(seg, wparts, "\\")
            if (!is_allowed_user(tolower(wparts[3]))) {
                report("personal-home-path", seg)
            }
        }
        offset += RSTART + RLENGTH - 1
        rest = substr(rest, RSTART + RLENGTH)
    }

    # 2. Private RFC 1918 and RFC 6598 CGNAT IPv4 addresses
    rest = line
    while (match(rest, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
        prev_ch = (RSTART > 1 ? substr(rest, RSTART - 1, 1) : "")
        next_ch = substr(rest, RSTART + RLENGTH, 1)
        ip = substr(rest, RSTART, RLENGTH)
        if (prev_ch !~ /[0-9.]/ && next_ch !~ /[0-9.]/) {
            split(ip, oct, ".")
            a = oct[1] + 0; b = oct[2] + 0; c = oct[3] + 0; d = oct[4] + 0
            if (a <= 255 && b <= 255 && c <= 255 && d <= 255) {
                if (a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) ||
                    (a == 100 && b >= 64 && b <= 127)) {
                    report("private-ip", ip)
                }
            }
        }
        rest = substr(rest, RSTART + RLENGTH)
    }

    # 3. Private RFC 4193 IPv6 ULA and RFC 4291 link-local addresses
    if (match(low, /(^|[^a-z0-9:])f[cd][0-9a-f][0-9a-f]:[0-9a-f]*:/)) {
        report("private-ip", "IPv6 ULA address")
    }
    if (match(low, /(^|[^a-z0-9:])fe[89ab][0-9a-f]:[0-9a-f]*:/)) {
        report("private-ip", "IPv6 link-local address")
    }

    # 4. Private local/internal domain suffixes (including Tailscale .ts.net)
    rest = low
    while (match(rest, /[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+/)) {
        dom = substr(rest, RSTART, RLENGTH)
        if (dom ~ /\.(lan|home\.arpa|internal|localdomain|ts\.net)$/) {
            report("private-domain", dom)
        }
        rest = substr(rest, RSTART + RLENGTH)
    }

    # 5. Non-RFC-2606 email addresses (exempt maintainer header lines in packaging/rpm/restic-fleet.spec %changelog)
    if (!is_rpm_changelog_header(fmt_path(FILENAME), line, in_changelog)) {
        rest = line
        while (match(rest, /[a-zA-Z0-9._%+-]+@[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+/)) {
            em = substr(rest, RSTART, RLENGTH)
            dom = tolower(substr(em, index(em, "@") + 1))
            if (dom ~ /\.[a-z][a-z]+$/ && !is_allowed_email_domain(dom)) {
                report("email-address", dom)
            }
            rest = substr(rest, RSTART + RLENGTH)
        }
    }

    # 6. Private keys and secret tokens (bracketed prefixes avoid self-matching)
    if (match(line, /-----[B]EGIN ([A-Z0-9 ]+ )?[P]RIVATE [K]EY-----/)) {
        report("secret-token", "PEM private key header")
    }
    if (match(line, /-----[B]EGIN [P]GP [P]RIVATE [K]EY [B]LOCK-----/)) {
        report("secret-token", "PGP private key header")
    }
    scan_token(line, "[g]h[pousr]_[A-Za-z0-9]+", 24, 0, "", "GitHub token pattern")
    scan_token(line, "[g]ithub_pat_[A-Za-z0-9_]+", 31, 0, "", "GitHub fine-grained token pattern")
    scan_token(line, "[g]lpat-[A-Za-z0-9_-]+", 22, 0, "", "GitLab token pattern")
    scan_token(line, "[A]KIA[0-9A-Z]+", 20, 20, "[A-Z0-9]", "AWS access key ID pattern")
    scan_token(line, "[A]SIA[0-9A-Z]+", 20, 20, "[A-Z0-9]", "AWS temporary access key ID pattern")
    scan_token(line, "[A]Iza[0-9A-Za-z_-]+", 39, 39, "[A-Za-z0-9_-]", "Google API key pattern")
    scan_token(line, "[h]f_[A-Za-z0-9]+", 23, 0, "[A-Za-z0-9_]", "Hugging Face token pattern")
    scan_token(line, "[n]pm_[A-Za-z0-9]+", 36, 0, "[A-Za-z0-9_]", "npm token pattern")
    scan_token(line, "[p]ypi-[A-Za-z0-9_-]+", 30, 0, "[A-Za-z0-9_-]", "PyPI token pattern")
    scan_token(line, "[x]ox[baprs]-[A-Za-z0-9-]+", 15, 0, "[A-Za-z0-9]", "Slack token pattern")

    # 7. Active non-generic OS username (exempt public GitHub HTTPS links, Shields.io tag badges, and root LICENSE)
    if (cu_len > 0 && !is_license_copyright(fmt_path(FILENAME), low, cu_lower)) {
        pos_rest = low
        cu_offset = 0
        while ((idx = index(pos_rest, cu_lower)) > 0) {
            abs_pos = cu_offset + idx
            prev_ch = (abs_pos > 1 ? substr(low, abs_pos - 1, 1) : "")
            next_ch = substr(low, abs_pos + cu_len, 1)
            if (prev_ch !~ /[a-z0-9]/ && next_ch !~ /[a-z0-9]/) {
                is_gh_repo = (is_exempt_gh_url(low, abs_pos, cu_len, next_ch, gh_prefix, gh_len) ||
                    is_exempt_gh_url(low, abs_pos, cu_len, next_ch, shields_gh_prefix, shields_gh_len))
                if (!is_gh_repo) {
                    report("current-user", "active OS username detected")
                    break
                }
            }
            cu_offset += idx + cu_len - 1
            pos_rest = substr(pos_rest, idx + cu_len)
        }
    }

    # 8. Custom deny-file patterns
    for (i = 1; i <= deny_count; i++) {
        if (low ~ deny_pats[i]) {
            report("deny-pattern", "matched custom deny rule")
        }
    }
}

END {
    if (found) {
        exit 1
    }
}
' "$@"
}

main() {
    local staged=0
    local use_default_denylist=1
    local check_current_user=1
    local -a deny_files=()
    local -a target_paths=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --staged)
                staged=1
                shift
                ;;
            --deny-file)
                if [[ $# -lt 2 ]]; then
                    printf 'ERROR: --deny-file requires a file path.\n' >&2
                    exit 2
                fi
                deny_files+=("$2")
                shift 2
                ;;
            --no-default-denylist)
                use_default_denylist=0
                shift
                ;;
            --no-current-user)
                check_current_user=0
                shift
                ;;
            -h | --help)
                _usage
                exit 0
                ;;
            --)
                shift
                if [[ $# -gt 0 ]]; then
                    target_paths+=("$@")
                fi
                break
                ;;
            -*)
                printf 'ERROR: unknown option: %s\n' "$1" >&2
                exit 2
                ;;
            *)
                target_paths+=("$1")
                shift
                ;;
        esac
    done

    local current_user=""
    if [[ "${check_current_user}" -eq 1 ]]; then
        current_user="$(_resolve_current_user)"
    fi

    _CHECK_PII_TMP_DIR="$(mktemp -d)"
    trap _cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    local merged_deny="${_CHECK_PII_TMP_DIR}/deny.patterns"
    _load_deny_patterns "${merged_deny}" "${use_default_denylist}" ${deny_files[@]+"${deny_files[@]}"}

    CANDIDATE_FILES=()
    DISPLAY_PREFIX=""
    _collect_candidates "${staged}" "${_CHECK_PII_TMP_DIR}/staged" ${target_paths[@]+"${target_paths[@]}"}

    local violations=0
    local -a text_files=()
    local file scan_file
    for file in ${CANDIDATE_FILES[@]+"${CANDIDATE_FILES[@]}"}; do
        [[ -r "${file}" ]] || continue
        # Prefix relative paths so head and awk never parse leading '-' or '=' as options.
        if [[ "${file}" != /* && "${file}" != ./* ]]; then
            scan_file="./${file}"
        else
            scan_file="${file}"
        fi
        if _is_git_crypt_blob "${scan_file}"; then
            printf 'ERROR: %s:1: git-crypt-ciphertext: encrypted git-crypt file detected\n' \
                "$(_display_path "${file}")" >&2
            violations=$((violations + 1))
            continue
        fi
        if _is_binary_file "${scan_file}"; then
            continue
        fi
        text_files+=("${scan_file}")
    done

    if [[ "${#text_files[@]}" -gt 0 ]]; then
        if ! _scan_text_files "${merged_deny}" "${current_user}" "${text_files[@]}"; then
            violations=$((violations + 1))
        fi
    fi

    if [[ "${violations}" -ne 0 ]]; then
        exit 1
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
