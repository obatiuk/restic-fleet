#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    SCANNER="${REPO_ROOT}/build/check-pii.sh"
}

_run_in_dir() {
    local _dir="$1"
    shift
    (
        cd "${_dir}"
        "$@"
    )
}

_scan_pii() {
    run --separate-stderr "${SCANNER}" --no-default-denylist --no-current-user "$@"
}

_assert_pii_rejected() {
    local _name="$1"
    local _rule="$2"
    local _fmt="$3"
    shift 3
    local _file="${BATS_TEST_TMPDIR}/${_name}"
    # shellcheck disable=SC2059
    printf -- "${_fmt}" "$@" >"${_file}"
    _scan_pii "${_file}"
    assert_failure
    assert_stderr --partial "${_rule}"
}

@test "check-pii: Verify clean content with RFC 2606 domains and doc IPs passes" {
    local _dir="${BATS_TEST_TMPDIR}/clean"
    mkdir -p "${_dir}"
    cat >"${_dir}/sample.md" <<'EOF'
# Sample Documentation

- Synthetic user: alice on myhost
- Contact: alice@example.com, ops@example.org, alerts@example.net, ci@sub.example.com
- Paths: ~/Projects/restic-fleet, $HOME/.local/bin, /usr/local/bin, /home/alice, /Users/alice
- Documentation IPs: 192.0.2.10, 198.51.100.25, 203.0.113.42, 127.0.0.1, 0.0.0.0, 2001:db8::1
- Non-private boundary IPs: 172.15.0.1, 172.32.0.1
EOF

    _scan_pii "${_dir}"
    assert_success
}

@test "check-pii: Verify personal Linux and macOS home directory paths are rejected" {
    _assert_pii_rejected linux_home.txt personal-home-path 'backup_dir=/%s/%s/documents\n' home jdoe
    _assert_pii_rejected macos_home.txt personal-home-path 'backup_dir=/%s/%s/Documents\n' Users jsmith
}

@test "check-pii: Verify RFC 1918 private IPv4 ranges and RFC 4193 IPv6 ULA are rejected" {
    _assert_pii_rejected ip10.txt private-ip 'host=%s.%s.%s.%s\n' 10 0 1 25
    _assert_pii_rejected ip172_low.txt private-ip 'host=%s.%s.%s.%s\n' 172 16 4 8
    _assert_pii_rejected ip172_high.txt private-ip 'host=%s.%s.%s.%s\n' 172 31 255 1
    _assert_pii_rejected ip192.txt private-ip 'host=%s.%s.%s.%s\n' 192 168 1 50
    _assert_pii_rejected ula.txt private-ip 'host=%s%s::1\n' fd 12:3456:789a
}

@test "check-pii: Verify private local domain suffixes are rejected" {
    _assert_pii_rejected lan.txt private-domain 'broker=mqtt.%s\n' lan
    _assert_pii_rejected arpa.txt private-domain 'broker=nas.%s.%s\n' home arpa
    _assert_pii_rejected internal.txt private-domain 'broker=db.%s\n' internal
    _assert_pii_rejected localdomain.txt private-domain 'broker=host.%s\n' localdomain
}

@test "check-pii: Verify non-RFC-2606 email addresses are rejected" {
    _assert_pii_rejected email.txt email-address 'author=%s@%s.%s\n' jdoe acme-corp com
}

@test "check-pii: Verify private keys, secret tokens, and git-crypt ciphertext are rejected" {
    _assert_pii_rejected key.pem secret-token '-----%s %s-----\n' 'BEGIN RSA' 'PRIVATE KEY'
    _assert_pii_rejected ghp.txt secret-token 'token=%s%s\n' ghp_ 1234567890abcdefghij123456
    _assert_pii_rejected aws.txt secret-token 'key=%s%s\n' AKIA 0123456789ABCDEF
    _assert_pii_rejected slack.txt secret-token 'token=%s%s\n' xoxb- 1234567890-abcdef1234
    _assert_pii_rejected secret.env git-crypt-ciphertext '\000%s%s\000\001payload' GIT CRYPT
}

@test "check-pii: Verify custom deny-file patterns reject matches and allow clean files" {
    local _deny="${BATS_TEST_TMPDIR}/deny.list"
    cat >"${_deny}" <<'EOF'
# Custom internal hostnames

zephyr
quasar
EOF
    local _bad="${BATS_TEST_TMPDIR}/has_host.txt"
    printf 'target=zephyr-node\n' >"${_bad}"
    _scan_pii --deny-file "${_deny}" "${_bad}"
    assert_failure
    assert_stderr --partial "deny-pattern"

    local _ok="${BATS_TEST_TMPDIR}/no_host.txt"
    printf 'target=myhost\n' >"${_ok}"
    _scan_pii --deny-file "${_deny}" "${_ok}"
    assert_success
}

@test "check-pii: Verify active non-generic username is rejected unless current-user check is disabled" {
    local _file="${BATS_TEST_TMPDIR}/current_user.txt"
    printf 'owner=jdoe_dev\n' >"${_file}"

    run --separate-stderr env PII_CURRENT_USER="jdoe_dev" "${SCANNER}" --no-default-denylist "${_file}"
    assert_failure
    assert_stderr --partial "current-user"

    run --separate-stderr env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist --no-current-user "${_file}"
    assert_success
}

@test "check-pii: Verify public GitHub HTTPS links pass current-user check while mixed and non-HTTPS forms fail" {
    local _gh_ok="${BATS_TEST_TMPDIR}/current_user_github_ok.md"
    cat >"${_gh_ok}" <<'EOF'
git clone https://github.com/jdoe_dev/restic-fleet.git
See [netgear-lte2mqtt](https://github.com/jdoe_dev/netgear-lte2mqtt) for details.
https://github.com/jdoe_dev/demo-repo
EOF
    run --separate-stderr env PII_CURRENT_USER="jdoe_dev" "${SCANNER}" --no-default-denylist "${_gh_ok}"
    assert_success

    local _name _fmt _file
    local -a _cases=(
        "current_user_github_mixed.txt:https://github.com/jdoe_dev/restic-fleet.git owner=jdoe_dev"
        "current_user_github_repo_name.txt:https://github.com/other/jdoe_dev"
        "current_user_github_no_repo.txt:https://github.com/jdoe_dev/"
    )
    local _entry
    for _entry in "${_cases[@]}"; do
        _name="${_entry%%:*}"
        _fmt="${_entry#*:}"
        _file="${BATS_TEST_TMPDIR}/${_name}"
        printf '%s\n' "${_fmt}" >"${_file}"
        run --separate-stderr env PII_CURRENT_USER="jdoe_dev" "${SCANNER}" --no-default-denylist "${_file}"
        assert_failure
        assert_stderr --partial "current-user"
    done

    local _gh_ssh="${BATS_TEST_TMPDIR}/current_user_github_ssh.txt"
    printf '%s@%s.%s:jdoe_dev/restic-fleet.git\n' git github com >"${_gh_ssh}"
    run --separate-stderr env PII_CURRENT_USER="jdoe_dev" "${SCANNER}" --no-default-denylist "${_gh_ssh}"
    assert_failure
    assert_stderr --partial "current-user"
}

@test "check-pii: Verify Shields.io GitHub tag badge URLs pass current-user check while mixed and invalid forms fail" {
    local _badge_ok="${BATS_TEST_TMPDIR}/current_user_shields_ok.md"
    cat >"${_badge_ok}" <<'EOF'
[![Release](https://img.shields.io/github/v/tag/jdoe_dev/restic-fleet?label=release)](https://github.com/jdoe_dev/restic-fleet/releases)
https://img.shields.io/github/v/tag/jdoe_dev/demo-repo
EOF
    run --separate-stderr env PII_CURRENT_USER="jdoe_dev" "${SCANNER}" --no-default-denylist "${_badge_ok}"
    assert_success

    local _name _fmt _file
    local -a _cases=(
        "current_user_shields_mixed.txt:https://img.shields.io/github/v/tag/jdoe_dev/restic-fleet?label=release owner=jdoe_dev"
        "current_user_shields_repo_name.txt:https://img.shields.io/github/v/tag/other/jdoe_dev"
        "current_user_shields_no_repo.txt:https://img.shields.io/github/v/tag/jdoe_dev/"
        "current_user_shields_http.txt:http://img.shields.io/github/v/tag/jdoe_dev/restic-fleet"
        "current_user_shields_query.txt:https://img.shields.io/github/v/tag/jdoe_dev/restic-fleet?label=jdoe_dev"
    )
    local _entry
    for _entry in "${_cases[@]}"; do
        _name="${_entry%%:*}"
        _fmt="${_entry#*:}"
        _file="${BATS_TEST_TMPDIR}/${_name}"
        printf '%s\n' "${_fmt}" >"${_file}"
        run --separate-stderr env PII_CURRENT_USER="jdoe_dev" "${SCANNER}" --no-default-denylist "${_file}"
        assert_failure
        assert_stderr --partial "current-user"
    done
}

@test "check-pii: Verify root LICENSE copyright lines pass current-user check while other lines and paths fail" {
    local _work="${BATS_TEST_TMPDIR}/license_current_user"
    mkdir -p "${_work}/sub"

    printf 'MIT License\n\nCopyright (c) 2026 jdoe_dev\n' >"${_work}/LICENSE"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist LICENSE
    assert_success

    printf 'MIT License\n\nCopyright (c) 2025-2026 jdoe_dev\n' >"${_work}/LICENSE"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist LICENSE
    assert_success

    printf 'MIT License\n\nCopyright (c) 2026 jdoe_dev\nContact: jdoe_dev\n' >"${_work}/LICENSE"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist LICENSE
    assert_failure
    assert_stderr --partial "current-user"

    printf 'MIT License\n\nCopyright (c) 2026 jdoe_dev owner=jdoe_dev\n' >"${_work}/LICENSE"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist LICENSE
    assert_failure
    assert_stderr --partial "current-user"

    printf 'MIT License\n\nCopyright (c) 2026 jdoe_dev\n' >"${_work}/NOTICE.txt"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist NOTICE.txt
    assert_failure
    assert_stderr --partial "current-user"

    printf 'MIT License\n\nCopyright (c) 2026 jdoe_dev\n' >"${_work}/sub/LICENSE"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist sub/LICENSE
    assert_failure
    assert_stderr --partial "current-user"

    printf 'MIT License\n\nCopyright (c) 2026 jdoe_dev\nhost=%s.%s.%s.%s\n' 192 168 1 50 >"${_work}/LICENSE"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist LICENSE
    assert_failure
    assert_stderr --partial "private-ip"
}

@test "check-pii: Verify --staged scans Git index only and ignores unstaged working-tree edits" {
    local _repo="${BATS_TEST_TMPDIR}/gitrepo"
    mkdir -p "${_repo}"
    git -C "${_repo}" init -q -b main
    printf 'host=myhost\n' >"${_repo}/config.txt"
    git -C "${_repo}" add config.txt

    # Append private IP only in working tree (unstaged)
    printf 'ip=%s.%s.%s.%s\n' 192 168 50 10 >>"${_repo}/config.txt"
    run --separate-stderr _run_in_dir "${_repo}" "${SCANNER}" --staged --no-default-denylist --no-current-user
    assert_success

    git -C "${_repo}" add config.txt
    run --separate-stderr _run_in_dir "${_repo}" "${SCANNER}" --staged --no-default-denylist --no-current-user
    assert_failure
    assert_stderr --partial "private-ip"
}

@test "check-pii: Regression: leading-hyphen filenames do not bypass git-crypt or text scans" {
    local _work="${BATS_TEST_TMPDIR}/dash-files"
    mkdir -p "${_work}"
    printf '\000GITCRYPT\000payload' >"${_work}/-crypt"
    printf 'ip=%s.%s.%s.%s\n' 192 168 50 10 >"${_work}/-secret.env"

    run --separate-stderr _run_in_dir "${_work}" "${SCANNER}" --no-default-denylist --no-current-user -- -crypt
    assert_failure
    assert_stderr --partial "git-crypt-ciphertext"
    refute_stderr --partial "invalid number of bytes"

    run --separate-stderr _run_in_dir "${_work}" "${SCANNER}" --no-default-denylist --no-current-user -- -secret.env
    assert_failure
    assert_stderr --partial "private-ip"
    refute_stderr --partial "invalid option"
}

@test "check-pii: Verify full-file NUL detection, ENVIRON backslash safety, and expanded low-FP detectors" {
    # 1. File with NUL byte after 8 KiB is treated as binary (text scan skipped)
    local _late_nul="${BATS_TEST_TMPDIR}/late-nul.bin"
    printf 'ip=%s.%s.%s.%s\n' 192 168 1 50 >"${_late_nul}"
    printf '%09000d\000tail\n' 0 >>"${_late_nul}"
    _scan_pii "${_late_nul}"
    assert_success

    # 2. DISPLAY_PREFIX / deny-file / current-user with backslashes work safely via ENVIRON
    local _bs_dir="${BATS_TEST_TMPDIR}/bs\\dir"
    mkdir -p "${_bs_dir}"
    printf 'clean=yes\n' >"${_bs_dir}/ok.txt"
    run --separate-stderr env PII_CURRENT_USER='jdoe\dev' "${SCANNER}" --no-default-denylist "${_bs_dir}/ok.txt"
    assert_success
    refute_stderr

    # 3. Expanded low-FP secret, home-path, domain, and private-IP detectors
    _assert_pii_rejected pgp.asc secret-token '-----%s %s-----\n' 'BEGIN PGP' 'PRIVATE KEY BLOCK'
    _assert_pii_rejected asia.txt secret-token 'key=%s%s\n' ASIA 0123456789ABCDEF
    _assert_pii_rejected gcp.txt secret-token 'key=%s%s\n' AIza 0123456789abcdefghijklmnopqrstuvwxy
    _assert_pii_rejected hf.txt secret-token 'tok=%s%s\n' hf_ abcdefghijklmnopqrstuvwx
    _assert_pii_rejected npm.txt secret-token 'tok=%s%s\n' npm_ 0123456789abcdefghijklmnopqrstuvwxyz
    _assert_pii_rejected pypi.txt secret-token 'tok=%s%s\n' pypi- 0123456789abcdefghijklmnopqrstuv
    _assert_pii_rejected silverblue.txt personal-home-path 'p=/%s/%s/%s\n' var home jdoe
    _assert_pii_rejected winuser.txt personal-home-path 'p=%s\\%s\\%s\n' 'C:' Users jdoe
    _assert_pii_rejected tsnet.txt private-domain 'host=box.%s.%s\n' ts net
    _assert_pii_rejected cgnat.txt private-ip 'ip=%s.%s.%s.%s\n' 100 64 0 1
    _assert_pii_rejected linklocal.txt private-ip 'ip=%s%s::1\n' fe 80
    # Verify synthetic alice path on Silverblue/Windows and excluded .local / bare sk- still pass
    local _allowed="${BATS_TEST_TMPDIR}/allowed-expanded.txt"
    printf 'a=/var/home/alice\nb=C:\\Users\\alice\nc=box.local\nd=sk-short\n' >"${_allowed}"
    _scan_pii "${_allowed}"
    assert_success
}

@test "check-pii: Verify packaging/rpm/restic-fleet.spec %changelog header passes email-address check" {
    local _work="${BATS_TEST_TMPDIR}/spec_changelog_ok"
    local _email
    printf -v _email '%s@%s.%s' 'alice.person' 'acme-mail' 'org'
    mkdir -p "${_work}/packaging/rpm"
    cat >"${_work}/packaging/rpm/restic-fleet.spec" <<EOF
Name:           restic-fleet
Version:        0.0.1

%changelog
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
- Initial RPM package for restic-fleet 0.0.1
EOF

    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_success
    refute_stderr

    git -C "${_work}" init -q -b main
    git -C "${_work}" add packaging/rpm/restic-fleet.spec
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --staged --no-default-denylist --no-current-user
    assert_success
    refute_stderr
}

@test "check-pii: Verify RPM %changelog email-address exemption stays scoped to valid spec headers" {
    local _work="${BATS_TEST_TMPDIR}/spec_changelog_scope"
    local _email _email2
    printf -v _email '%s@%s.%s' 'alice.person' 'acme-mail' 'org'
    printf -v _email2 '%s@%s.%s' 'other.person' 'acme-mail' 'org'
    mkdir -p "${_work}/packaging/rpm"

    # (b) Non-header body line in %changelog still fails email-address
    cat >"${_work}/packaging/rpm/restic-fleet.spec" <<EOF
Name:           restic-fleet

%changelog
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
- Contact: ${_email}
EOF
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "packaging/rpm/restic-fleet.spec:5: email-address"

    # (c) Header-shaped line before %changelog still fails email-address
    cat >"${_work}/packaging/rpm/restic-fleet.spec" <<EOF
Name:           restic-fleet
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1

%changelog
- Initial package
EOF
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "packaging/rpm/restic-fleet.spec:2: email-address"

    # (c) Header-shaped line in a %section after %changelog still fails email-address
    cat >"${_work}/packaging/rpm/restic-fleet.spec" <<EOF
Name:           restic-fleet

%changelog
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
- Initial package

%files
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
EOF
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "packaging/rpm/restic-fleet.spec:8: email-address"

    # (d) Valid %changelog header in another file or legacy path still fails email-address
    cat >"${_work}/other.spec" <<EOF
%changelog
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
- Initial package
EOF
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user other.spec
    assert_failure
    assert_stderr --partial "other.spec:2: email-address"

    cat >"${_work}/packaging/restic-fleet.spec" <<EOF
%changelog
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
- Initial package
EOF
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/restic-fleet.spec
    assert_failure
    assert_stderr --partial "packaging/restic-fleet.spec:2: email-address"

    # (e) Scanning another file immediately after packaging/rpm/restic-fleet.spec resets in_changelog
    cat >"${_work}/packaging/rpm/restic-fleet.spec" <<EOF
%changelog
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
- Initial package
EOF
    printf '* Sat Dec 26 2026 Alice Person <%s> - 0.0.1-1\n' "${_email}" >"${_work}/after.spec"
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec after.spec
    assert_failure
    assert_stderr --partial "after.spec:1: email-address"
    refute_stderr --partial "packaging/rpm/restic-fleet.spec:"

    # (f) Second email appended after version-release or inside maintainer name still fails email-address
    printf '%%changelog\n* Sat Dec 26 2026 Alice Person <%s> - 0.0.1-1 %s\n' \
        "${_email}" "${_email2}" >"${_work}/packaging/rpm/restic-fleet.spec"
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "packaging/rpm/restic-fleet.spec:2: email-address"

    printf '%%changelog\n* Sat Dec 26 2026 Alice %s <%s> - 0.0.1-1\n' \
        "${_email2}" "${_email}" >"${_work}/packaging/rpm/restic-fleet.spec"
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "packaging/rpm/restic-fleet.spec:2: email-address"

    # (g) Other rules on a %changelog header line are not exempted
    printf '%%changelog\n* Sat Dec 26 2026 Alice /%s/%s <%s> - 0.0.1-1\n' \
        'home' 'jdoe' "${_email}" >"${_work}/packaging/rpm/restic-fleet.spec"
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "personal-home-path"
    refute_stderr --partial "email-address"

    printf '%%changelog\n* Sat Dec 26 2026 Alice %s.%s.%s.%s <%s> - 0.0.1-1\n' \
        192 168 1 50 "${_email}" >"${_work}/packaging/rpm/restic-fleet.spec"
    run --separate-stderr _run_in_dir "${_work}" \
        "${SCANNER}" --no-default-denylist --no-current-user packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "private-ip"
    refute_stderr --partial "email-address"

    printf '%%changelog\n* Sat Dec 26 2026 jdoe_dev <%s> - 0.0.1-1\n' \
        "${_email}" >"${_work}/packaging/rpm/restic-fleet.spec"
    run --separate-stderr _run_in_dir "${_work}" env PII_CURRENT_USER="jdoe_dev" \
        "${SCANNER}" --no-default-denylist packaging/rpm/restic-fleet.spec
    assert_failure
    assert_stderr --partial "current-user"
    refute_stderr --partial "email-address"
}

@test "check-pii: Verify single-directory scans normalize paths for RPM %changelog and LICENSE exemptions" {
    local _work="${BATS_TEST_TMPDIR}/single_dir_root"
    local _parent="${BATS_TEST_TMPDIR}/single_dir_rel"
    local _email
    printf -v _email '%s@%s.%s' 'alice.person' 'acme-mail' 'org'

    mkdir -p "${_work}/packaging/rpm"
    printf 'MIT License\n\nCopyright (c) 2026 testuser\n' >"${_work}/LICENSE"
    cat >"${_work}/packaging/rpm/restic-fleet.spec" <<EOF
Name:           restic-fleet
Version:        0.0.1

%changelog
* Sat Dec 26 2026 Alice Person <${_email}> - 0.0.1-1
- Initial RPM package for restic-fleet 0.0.1
EOF

    # (a) Absolute directory without trailing slash
    run --separate-stderr env PII_CURRENT_USER="testuser" \
        "${SCANNER}" --no-default-denylist "${_work}"
    assert_success
    refute_stderr

    # (b) Absolute directory with trailing slash
    run --separate-stderr env PII_CURRENT_USER="testuser" \
        "${SCANNER}" --no-default-denylist "${_work}/"
    assert_success
    refute_stderr

    # (c) Relative subdirectory without leading ./
    mkdir -p "${_parent}/sub/packaging/rpm"
    cp "${_work}/packaging/rpm/restic-fleet.spec" "${_parent}/sub/packaging/rpm/restic-fleet.spec"
    run --separate-stderr _run_in_dir "${_parent}" \
        "${SCANNER}" --no-default-denylist --no-current-user sub
    assert_success
    refute_stderr

    # (d) Non-header body email in absolute directory scan still fails with clean relative path
    printf -- '- Contact: %s\n' "${_email}" >>"${_work}/packaging/rpm/restic-fleet.spec"
    run --separate-stderr env PII_CURRENT_USER="testuser" \
        "${SCANNER}" --no-default-denylist "${_work}"
    assert_failure
    assert_stderr --partial "packaging/rpm/restic-fleet.spec:7: email-address"
    refute_stderr --partial "${_work}"
}
