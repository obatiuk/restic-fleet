#!/usr/bin/env bash
# Download, SHA-256-verify, and atomically install pinned ast-grep into a
# repo-local prefix (default: <repo>/.tools/bin/ast-grep).

if ((${BASH_VERSINFO[0]:-0} < 4 || (${BASH_VERSINFO[0]:-0} == 4 && ${BASH_VERSINFO[1]:-0} < 1))); then
    if [[ -z "${_REEXEC_BASH4:-}" ]]; then
        for _candidate in /opt/homebrew/bin/bash /usr/local/bin/bash /opt/bin/bash; do
            if [[ -x "${_candidate}" ]]; then
                exec env _REEXEC_BASH4=1 "${_candidate}" "$0" "$@"
            fi
        done
    fi
    printf 'ERROR: Bash 4.1+ is required (found %s)\n' "${BASH_VERSION:-unknown}" >&2
    exit 1
fi

set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

readonly AST_GREP_VERSION="0.51.4"
readonly AST_GREP_BASE_URL="https://github.com/ast-grep/ast-grep/releases/download/${AST_GREP_VERSION}"

readonly AST_GREP_SHA256_LINUX_X64="${AST_GREP_SHA256_LINUX_X64:-d45e3e09868fe7feda84a8d3ea507529c651b5a251e4a39b628a4030180b02e1}"
readonly AST_GREP_SHA256_LINUX_ARM64="${AST_GREP_SHA256_LINUX_ARM64:-f69f77886e2facaf1ef953566f2dc50cbdc8a6ee0f491d77bbb213443fc7113b}"
readonly AST_GREP_SHA256_DARWIN_X64="${AST_GREP_SHA256_DARWIN_X64:-ac58607739258f84bcfa3ca1dac5cfff91f264135a9ade70893f4d2bae826ff3}"
readonly AST_GREP_SHA256_DARWIN_ARM64="${AST_GREP_SHA256_DARWIN_ARM64:-84f40ecf1732d4c3adf62a1a5e4b4d02f825f05cf82acdfcd71a85e7100fea2c}"

declare -a _CLEANUP_PATHS=()

_log() {
    printf '%s\n' "$*" >&2
}

_err() {
    printf 'ERROR: %s\n' "$*" >&2
}

_die() {
    _err "$*"
    exit 1
}

_usage() {
    cat <<'EOF'
Usage: bootstrap-ast-grep.sh [options]

Download, SHA-256-verify, and atomically install pinned ast-grep into a
local toolchain prefix (<prefix>/bin/ast-grep).

Options:
  --prefix <dir>   Target installation directory (default: <repo>/.tools)
  --force          Reinstall even if the pinned version is already present
  -h, --help       Show this help message
EOF
}

_cleanup() {
    local path
    for path in ${_CLEANUP_PATHS[@]+"${_CLEANUP_PATHS[@]}"}; do
        if [[ -n "${path}" && -e "${path}" ]]; then
            rm -rf -- "${path}"
        fi
    done
}

_detect_tool() {
    local tool
    for tool in "$@"; do
        if command -v "${tool}" >/dev/null 2>&1; then
            printf '%s\n' "${tool}"
            return 0
        fi
    done
    return 1
}

_resolve_target() {
    local os arch
    os="$(uname -s)"
    arch="$(uname -m)"

    case "${os}:${arch}" in
        Linux:x86_64 | Linux:amd64)
            printf '%s|%s\n' "x86_64-unknown-linux-gnu" "${AST_GREP_SHA256_LINUX_X64}"
            ;;
        Linux:aarch64 | Linux:arm64)
            printf '%s|%s\n' "aarch64-unknown-linux-gnu" "${AST_GREP_SHA256_LINUX_ARM64}"
            ;;
        Darwin:x86_64)
            printf '%s|%s\n' "x86_64-apple-darwin" "${AST_GREP_SHA256_DARWIN_X64}"
            ;;
        Darwin:arm64 | Darwin:aarch64)
            printf '%s|%s\n' "aarch64-apple-darwin" "${AST_GREP_SHA256_DARWIN_ARM64}"
            ;;
        *)
            _die "Unsupported platform for ast-grep bootstrap: ${os} ${arch}"
            ;;
    esac
}

_expected_manifest() {
    local target="$1"
    local sha="$2"
    printf 'ast-grep=%s:%s:%s\n' "${AST_GREP_VERSION}" "${target}" "${sha,,}"
}

_is_installed() {
    local prefix="$1"
    local target="$2"
    local sha="$3"
    local manifest="${prefix}/.ast-grep-manifest"
    [[ -r "${manifest}" && -x "${prefix}/bin/ast-grep" ]] || return 1
    [[ "$(<"${manifest}")" == "$(_expected_manifest "${target}" "${sha}")" ]]
}

_download_file() {
    local downloader="$1"
    local url="$2"
    local dest="$3"

    case "${downloader}" in
        curl)
            curl -fsSL -o "${dest}" -- "${url}" || _die "Failed to download ${url} via curl"
            ;;
        wget)
            wget -q -O "${dest}" -- "${url}" || _die "Failed to download ${url} via wget"
            ;;
        *)
            _die "Unsupported downloader: ${downloader}"
            ;;
    esac
}

_verify_sha256() {
    local hasher="$1"
    local file="$2"
    local expected="${3,,}"
    local output actual

    case "${hasher}" in
        sha256sum)
            output="$(sha256sum -- "${file}")"
            ;;
        shasum)
            output="$(shasum -a 256 -- "${file}")"
            ;;
        *)
            _die "Unsupported SHA-256 tool: ${hasher}"
            ;;
    esac

    actual="${output%%[[:space:]]*}"
    actual="${actual,,}"
    if [[ ! "${actual}" =~ ^[0-9a-f]{64}$ ]]; then
        _die "Invalid SHA-256 output for ast-grep (${AST_GREP_VERSION}): ${output}"
    fi
    if [[ "${actual}" != "${expected}" ]]; then
        _die "SHA-256 mismatch for ast-grep (${AST_GREP_VERSION}): expected ${expected}, got ${actual}"
    fi
}

_install_binary_atomic() {
    local src_bin="$1"
    local prefix="$2"
    local target="$3"
    local sha="$4"
    local bin_dir="${prefix}/bin"
    local stage_bin stage_manifest

    mkdir -p -- "${bin_dir}"
    stage_bin="$(mktemp "${bin_dir}/.ast-grep.stage.XXXXXX")"
    _CLEANUP_PATHS+=("${stage_bin}")
    stage_manifest="$(mktemp "${prefix}/.ast-grep-manifest.stage.XXXXXX")"
    _CLEANUP_PATHS+=("${stage_manifest}")

    cp -- "${src_bin}" "${stage_bin}"
    chmod 0755 -- "${stage_bin}"
    _expected_manifest "${target}" "${sha}" >"${stage_manifest}"

    mv -f -- "${stage_bin}" "${bin_dir}/ast-grep"
    mv -f -- "${stage_manifest}" "${prefix}/.ast-grep-manifest"
}

main() {
    local script_dir repo_root prefix
    local force=0

    script_dir="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
    repo_root="$(cd -P -- "${script_dir}/.." && pwd -P)"
    prefix="${repo_root}/.tools"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --prefix)
                [[ $# -ge 2 ]] || _die "--prefix requires a directory path"
                prefix="$2"
                shift 2
                ;;
            --force)
                force=1
                shift
                ;;
            -h | --help)
                _usage
                exit 0
                ;;
            *)
                _die "unknown option: $1"
                ;;
        esac
    done

    while [[ "${prefix}" == */ && "${prefix}" != "/" ]]; do
        prefix="${prefix%/}"
    done
    if [[ -z "${prefix}" || "${prefix}" == "/" || "${prefix}" == "." || "${prefix}" == ".." ]]; then
        _die "Refusing unsafe install prefix: ${prefix:-<empty>}"
    fi

    local target_spec target expected_sha
    target_spec="$(_resolve_target)"
    IFS='|' read -r target expected_sha <<<"${target_spec}"

    if ((force == 0)) && _is_installed "${prefix}" "${target}" "${expected_sha}"; then
        _log "ast-grep ${AST_GREP_VERSION} (${target}) already installed in ${prefix}/bin/ast-grep"
        return 0
    fi

    local downloader=""
    local hasher=""
    downloader="$(_detect_tool curl wget)" || _die "Missing required downloader: install curl or wget"
    hasher="$(_detect_tool sha256sum shasum)" || _die "Missing required SHA-256 tool: install sha256sum or shasum"
    command -v unzip >/dev/null 2>&1 || _die "Missing required archive tool: unzip"

    trap _cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    local work_dir
    work_dir="$(mktemp -d)"
    _CLEANUP_PATHS+=("${work_dir}")

    local archive="${work_dir}/app-${target}.zip"
    local url="${AST_GREP_BASE_URL}/app-${target}.zip"

    _log "Fetching ast-grep ${AST_GREP_VERSION} (${target})..."
    _download_file "${downloader}" "${url}" "${archive}"
    _verify_sha256 "${hasher}" "${archive}" "${expected_sha}"

    local extract_dir="${work_dir}/src"
    mkdir -p -- "${extract_dir}"
    unzip -q -o -- "${archive}" -d "${extract_dir}"

    local extracted_bin="${extract_dir}/ast-grep"
    if [[ ! -f "${extracted_bin}" || -L "${extracted_bin}" ]]; then
        _die "Extracted archive missing regular ast-grep binary"
    fi

    _install_binary_atomic "${extracted_bin}" "${prefix}" "${target}" "${expected_sha}"
    _log "Installed ast-grep ${AST_GREP_VERSION} (${target}) into ${prefix}/bin/ast-grep"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
