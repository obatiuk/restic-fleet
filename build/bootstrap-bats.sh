#!/usr/bin/env bash
# Download, SHA-256-verify, and atomically install pinned bats-core, bats-support,
# and bats-assert into a repo-local prefix (default: <repo>/.tools).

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

readonly BATS_CORE_VERSION="v1.14.0"
readonly BATS_SUPPORT_VERSION="v0.3.0"
readonly BATS_ASSERT_VERSION="v2.2.4"

readonly BATS_CORE_URL="https://github.com/bats-core/bats-core/archive/refs/tags/${BATS_CORE_VERSION}.tar.gz"
readonly BATS_SUPPORT_URL="https://github.com/bats-core/bats-support/archive/refs/tags/${BATS_SUPPORT_VERSION}.tar.gz"
readonly BATS_ASSERT_URL="https://github.com/bats-core/bats-assert/archive/refs/tags/${BATS_ASSERT_VERSION}.tar.gz"

readonly BATS_CORE_SHA256="${BATS_CORE_SHA256:-bb537b70b15b732f6d8827dd6578e3d8ce166636ce1f18ea9a074184fcce9177}"
readonly BATS_SUPPORT_SHA256="${BATS_SUPPORT_SHA256:-7815237aafeb42ddcc1b8c698fc5808026d33317d8701d5ec2396e9634e2918f}"
readonly BATS_ASSERT_SHA256="${BATS_ASSERT_SHA256:-e305df20c4c36cba4570e10f1cd824efb1ae71d88b5ef474550781ebee04192f}"

declare -a _CLEANUP_PATHS=()

_usage() {
    cat <<'EOF'
Usage: bootstrap-bats.sh [options]

Download, SHA-256-verify, and atomically install pinned bats-core, bats-support,
and bats-assert into a local toolchain prefix.

Options:
  --prefix <dir>   Target installation directory (default: <repo>/.tools)
  --force          Reinstall even if pinned versions are already present
  -h, --help       Show this help message
EOF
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

    if ((force == 0)) && _is_installed "${prefix}"; then
        _log "bats-core ${BATS_CORE_VERSION}, bats-support ${BATS_SUPPORT_VERSION}," \
            "and bats-assert ${BATS_ASSERT_VERSION} already installed in ${prefix}"
        return 0
    fi

    local downloader=""
    local hasher=""
    downloader="$(_detect_tool curl wget)" || _die "Missing required downloader: install curl or wget"
    hasher="$(_detect_tool sha256sum shasum)" || _die "Missing required SHA-256 tool: install sha256sum or shasum"
    command -v tar >/dev/null 2>&1 || _die "Missing required archive tool: tar"

    trap _cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    local work_dir
    work_dir="$(mktemp -d)"
    _CLEANUP_PATHS+=("${work_dir}")

    local -a specs=(
        "bats-core|${BATS_CORE_VERSION}|${BATS_CORE_URL}|${BATS_CORE_SHA256}"
        "bats-support|${BATS_SUPPORT_VERSION}|${BATS_SUPPORT_URL}|${BATS_SUPPORT_SHA256}"
        "bats-assert|${BATS_ASSERT_VERSION}|${BATS_ASSERT_URL}|${BATS_ASSERT_SHA256}"
    )

    # Fetch and verify all archives before extracting or touching the target prefix.
    local spec name version url sha
    for spec in "${specs[@]}"; do
        IFS='|' read -r name version url sha <<<"${spec}"
        _fetch_verified_archive "${downloader}" "${hasher}" \
            "${name}" "${version}" "${url}" "${sha}" "${work_dir}/${name}.tar.gz"
    done

    local extract_dir="${work_dir}/src"
    mkdir -p -- "${extract_dir}"
    for name in bats-core bats-support bats-assert; do
        tar -xzf "${work_dir}/${name}.tar.gz" -C "${extract_dir}"
    done

    local core_src="${extract_dir}/bats-core-${BATS_CORE_VERSION#v}"
    local support_src="${extract_dir}/bats-support-${BATS_SUPPORT_VERSION#v}"
    local assert_src="${extract_dir}/bats-assert-${BATS_ASSERT_VERSION#v}"

    [[ -r "${core_src}/install.sh" ]] || _die "Missing bats-core install.sh in extracted archive"
    [[ -r "${support_src}/load.bash" ]] || _die "Missing bats-support load.bash in extracted archive"
    [[ -r "${assert_src}/load.bash" ]] || _die "Missing bats-assert load.bash in extracted archive"

    local prefix_parent stage_dir
    prefix_parent="$(dirname -- "${prefix}")"
    mkdir -p -- "${prefix_parent}"
    stage_dir="$(mktemp -d "${prefix_parent}/.tools-stage.XXXXXX")"
    _CLEANUP_PATHS+=("${stage_dir}")

    bash "${core_src}/install.sh" "${stage_dir}" >/dev/null
    mkdir -p -- "${stage_dir}/lib"
    cp -R -- "${support_src}" "${stage_dir}/lib/bats-support"
    cp -R -- "${assert_src}" "${stage_dir}/lib/bats-assert"

    _has_bats_files "${stage_dir}" || _die "Staged installation missing bin/bats or bats-support/bats-assert load.bash"

    _expected_manifest >"${stage_dir}/.bats-manifest"
    _commit_staged_prefix "${stage_dir}" "${prefix}"

    _log "Installed bats-core ${BATS_CORE_VERSION}, bats-support ${BATS_SUPPORT_VERSION}," \
        "and bats-assert ${BATS_ASSERT_VERSION} into ${prefix}"
}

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

_cleanup() {
    local path
    for path in ${_CLEANUP_PATHS[@]+"${_CLEANUP_PATHS[@]}"}; do
        if [[ -n "${path}" && -e "${path}" ]]; then
            rm -rf -- "${path}"
        fi
    done
}

_expected_manifest() {
    printf 'bats-core=%s:%s\n' "${BATS_CORE_VERSION}" "${BATS_CORE_SHA256,,}"
    printf 'bats-support=%s:%s\n' "${BATS_SUPPORT_VERSION}" "${BATS_SUPPORT_SHA256,,}"
    printf 'bats-assert=%s:%s\n' "${BATS_ASSERT_VERSION}" "${BATS_ASSERT_SHA256,,}"
}

_has_bats_files() {
    [[ -x "$1/bin/bats" && -r "$1/lib/bats-support/load.bash" && -r "$1/lib/bats-assert/load.bash" ]]
}

_is_installed() {
    local prefix="$1"
    local manifest="${prefix}/.bats-manifest"
    [[ -r "${manifest}" ]] || return 1
    _has_bats_files "${prefix}" || return 1
    [[ "$(<"${manifest}")" == "$(_expected_manifest)" ]]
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
    local name="$2"
    local version="$3"
    local file="$4"
    local expected="${5,,}"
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
        _die "Invalid SHA-256 output for ${name} (${version}): ${output}"
    fi
    if [[ "${actual}" != "${expected}" ]]; then
        _die "SHA-256 mismatch for ${name} (${version}): expected ${expected}, got ${actual}"
    fi
}

_fetch_verified_archive() {
    local downloader="$1"
    local hasher="$2"
    local name="$3"
    local version="$4"
    local url="$5"
    local expected_sha="$6"
    local dest="$7"

    _log "Fetching ${name} ${version}..."
    _download_file "${downloader}" "${url}" "${dest}"
    _verify_sha256 "${hasher}" "${name}" "${version}" "${dest}" "${expected_sha}"
}

# Swap stage_dir into prefix on the same filesystem with rollback on replace failure.
_commit_staged_prefix() {
    local stage_dir="$1"
    local prefix="$2"
    local prefix_parent backup_dir

    prefix_parent="$(dirname -- "${prefix}")"
    if [[ -e "${prefix}" || -L "${prefix}" ]]; then
        backup_dir="$(mktemp -d "${prefix_parent}/.tools-backup.XXXXXX")"
        _CLEANUP_PATHS+=("${backup_dir}")
        mv -- "${prefix}" "${backup_dir}/prev"
        if ! mv -- "${stage_dir}" "${prefix}"; then
            mv -- "${backup_dir}/prev" "${prefix}" 2>/dev/null || true
            _die "Failed to replace ${prefix} with staged toolchain"
        fi
    else
        mv -- "${stage_dir}" "${prefix}"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
