# shellcheck shell=bash
#
# Shared Bats test helper: normalizes umask 0077 and 0700 BATS_TEST_TMPDIR so
# tests never inherit sandbox umask 0000/0002/0022 noise, resolves REPO_ROOT,
# adds repo-local .tools/lib to BATS_LIB_PATH when present, enforces
# Bats >= 1.5.0 for `run --separate-stderr`, and loads bats-support and
# bats-assert.

umask 0077
if [[ -n "${BATS_FILE_TMPDIR:-}" && -d "${BATS_FILE_TMPDIR}" ]]; then
    chmod 0700 "${BATS_FILE_TMPDIR}"
fi
if [[ -n "${BATS_TEST_TMPDIR:-}" && -d "${BATS_TEST_TMPDIR}" ]]; then
    chmod 0700 "${BATS_TEST_TMPDIR}"
fi

if [[ -n "${_RESTIC_FLEET_BATS_COMMON_LOADED:-}" ]]; then
    return 0
fi
_RESTIC_FLEET_BATS_COMMON_LOADED=1

REPO_ROOT="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
export REPO_ROOT

if [[ -d "${REPO_ROOT}/.tools/lib" && ":${BATS_LIB_PATH:-}:" != *":${REPO_ROOT}/.tools/lib:"* ]]; then
    export BATS_LIB_PATH="${REPO_ROOT}/.tools/lib${BATS_LIB_PATH:+:${BATS_LIB_PATH}}"
fi

bats_require_minimum_version 1.5.0
bats_load_library bats-support
bats_load_library bats-assert

# Assert a path does not exist and is not a dangling symlink.
assert_path_absent() {
    local _path="$1"
    assert [ ! -e "${_path}" ]
    assert [ ! -L "${_path}" ]
}

# Write stdin to an executable script path (creating parent directories).
write_exec() {
    local _path="$1"
    mkdir -p "$(dirname -- "${_path}")"
    cat >"${_path}"
    chmod 0755 "${_path}"
}

# Write synthetic git-crypt ciphertext header to a fixture file.
write_git_crypt_file() {
    local _path="$1"
    mkdir -p "$(dirname -- "${_path}")"
    printf '\000GITCRYPT\000synthetic-ciphertext-payload\n' >"${_path}"
}

# Populate an installed PREFIX layout with selected binaries and optional extensions.
setup_prefix_layout() {
    local _prefix="$1"
    shift
    mkdir -p "${_prefix}/bin" "${_prefix}/lib/restic-fleet/extensions"
    local _bin _dst
    for _bin in "$@"; do
        _dst="${_prefix}/bin/$(basename -- "${_bin}")"
        cp "${_bin}" "${_dst}"
        chmod 0755 "${_dst}"
    done
    cp "${REPO_ROOT}"/src/lib/extensions/*.sh "${_prefix}/lib/restic-fleet/extensions/"
}

# Execute a command with HUP, INT, and TERM unblocked and restored to SIG_DFL.
# Falls back to perl when BSD env lacks --default-signal (e.g. macOS under parallel Bats).
# Must be invoked inside a subshell (such as Bats `run`).
run_with_default_signals() {
    if env --default-signal=HUP --default-signal=INT --default-signal=TERM true 2>/dev/null; then
        exec env --default-signal=HUP --default-signal=INT --default-signal=TERM "$@"
    elif command -v perl >/dev/null 2>&1; then
        exec perl -e '
            use strict;
            use warnings;
            use POSIX qw(SIG_UNBLOCK SIGHUP SIGINT SIGTERM);
            POSIX::sigprocmask(SIG_UNBLOCK, POSIX::SigSet->new(SIGHUP, SIGINT, SIGTERM))
                or die "sigprocmask: $!\n";
            $SIG{HUP} = $SIG{INT} = $SIG{TERM} = "DEFAULT";
            exec { $ARGV[0] } @ARGV or die "exec: $!\n";
        ' -- "$@"
    else
        exec "$@"
    fi
}
