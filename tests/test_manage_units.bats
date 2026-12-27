#!/usr/bin/env bats

setup() {
    load 'helpers/bats_common'
    # shellcheck source=tests/helpers/mocks.sh
    source "${REPO_ROOT}/tests/helpers/mocks.sh"
    MANAGE_UNITS="${REPO_ROOT}/src/lib/commands/units/manage.sh"
    SCHEDULER_LIB="${REPO_ROOT}/src/lib/extensions/scheduler.sh"
    CASE_DIR="$(cd -P -- "${BATS_TEST_TMPDIR}" && pwd -P)/case"
    MOCK_BIN="${CASE_DIR}/bin"
    CASE_LOG="${CASE_DIR}/calls.log"
    mkdir -p "${CASE_DIR}"
    _setup_mock_tools "${MOCK_BIN}" "${CASE_LOG}"
}

_list_rel_files() {
    local _dir="$1"
    if [[ ! -d "${_dir}" ]]; then
        return 0
    fi
    (
        cd "${_dir}"
        find . -type f ! -name '.restic-fleet.manifest' | sed 's|^\./||' | LC_ALL=C sort
    )
}

_setup_mock_tools() {
    local _bin_dir="$1"
    local _log_file="$2"
    mkdir -p "${_bin_dir}"
    : >"${_log_file}"
    mock_write_stub --bin "${_bin_dir}" --name systemctl --log "${_log_file}" --tag SYSTEMCTL \
        --out-var MOCK_SYSTEMCTL_STDOUT --exit-var MOCK_SYSTEMCTL_EXIT
    mock_write_stub --bin "${_bin_dir}" --name systemd-analyze --log "${_log_file}" --tag SYSTEMD_ANALYZE \
        --err-var MOCK_SYSTEMD_ANALYZE_STDERR --exit-var MOCK_SYSTEMD_ANALYZE_EXIT
    mock_write_stub --bin "${_bin_dir}" --name plutil --log "${_log_file}" --tag PLUTIL \
        --err-var MOCK_PLUTIL_STDERR --exit-var MOCK_PLUTIL_EXIT
    mock_write_stub --bin "${_bin_dir}" --name launchctl --log "${_log_file}" --tag LAUNCHCTL \
        --out-var MOCK_LAUNCHCTL_STDOUT --exit-var MOCK_LAUNCHCTL_EXIT
    mock_write_stub --bin "${_bin_dir}" --name restorecon --log "${_log_file}" --tag RESTORECON \
        --exit-var MOCK_RESTORECON_EXIT
    write_exec "${_bin_dir}/selinuxenabled" <<EOF
#!${BASH}
exit "\${MOCK_SELINUXENABLED_EXIT:-0}"
EOF
}

_assert_valid_plist() {
    run --separate-stderr xmllint --nonet --noout "$1"
    assert_success
    refute_stderr
}

_plist_env() {
    local plist_path="$1"
    shift
    local json=""
    json="$(mock_plist_to_json "${plist_path}")"
    run --separate-stderr jq -r --args '
        (.EnvironmentVariables // {}) as $e
        | [$ARGS.positional[] | ($e[.] // "")]
        | join("|")
    ' "$@" <<<"${json}"
}

_run_manage() {
    local -a _env=()
    while [[ $# -gt 0 && "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
        _env+=("$1")
        shift
    done
    env \
        PATH="${MOCK_BIN}:${PATH}" \
        MOCK_LOG="${CASE_LOG}" \
        ${_env[@]+"${_env[@]}"} \
        "${MANAGE_UNITS}" "$@"
}

_assert_file_eq() {
    local _path="$1"
    local _expected
    if [[ $# -ge 2 ]]; then
        _expected="$2"
    else
        _expected="$(cat)"
    fi
    assert [ -f "${_path}" ]
    assert_equal "$(cat "${_path}")" "${_expected}"
}

@test "manage-units: Verify CLI help, option validation, ciphertext guard, and manifest error handling" {
    run --separate-stderr _run_manage --help
    assert_success
    assert_output --partial "render"
    assert_output --partial -- "--config"
    assert_output --partial ".conf.restic-fleet"
    refute_stderr

    run --separate-stderr _run_manage -h
    assert_success
    refute_stderr

    run --separate-stderr _run_manage
    assert_failure

    run --separate-stderr _run_manage bogus-cmd --config "${CASE_DIR}/none.conf"
    assert_failure

    run --separate-stderr _run_manage render --unknown-flag
    assert_failure

    run --separate-stderr env -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${CASE_DIR}/empty-home" \
        PATH="${MOCK_BIN}:${PATH}" \
        MOCK_LOG="${CASE_LOG}" \
        "${MANAGE_UNITS}" install
    assert_failure

    # git-crypt ciphertext config is rejected before sourcing
    write_git_crypt_file "${CASE_DIR}/encrypted.conf"
    run --separate-stderr _run_manage render --config "${CASE_DIR}/encrypted.conf" --output-dir "${CASE_DIR}/out"
    assert_failure
    assert_stderr --partial "binary"

    # Invalid backend
    cat >"${CASE_DIR}/bad-backend.conf" <<'EOF'
SCHED_BACKEND="cron-magic"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/bad-backend.conf" --output-dir "${CASE_DIR}/out"
    assert_failure

    # Missing SCHED_CONFIG_DIR
    cat >"${CASE_DIR}/no-cfgdir.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/no-cfgdir.conf" --output-dir "${CASE_DIR}/out"
    assert_failure

    # Render without --output-dir
    cat >"${CASE_DIR}/minimal.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/minimal.conf"
    assert_failure

    # Unknown DSL option fails loudly with file and line number
    cat >"${CASE_DIR}/bad-opt.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --randomised-delay 1h
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/bad-opt.conf" --output-dir "${CASE_DIR}/out"
    assert_failure
    assert_stderr --partial "bad-opt.conf:3:"

    # Empty jobs fails loudly on render
    cat >"${CASE_DIR}/empty-jobs.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/empty-jobs.conf" --output-dir "${CASE_DIR}/out"
    assert_failure

    # Invalid jitter range (min > max)
    cat >"${CASE_DIR}/bad-jitter.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_219_JITTER_MIN="60"
SYSTEMD_219_JITTER_MAX="30"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/bad-jitter.conf" --output-dir "${CASE_DIR}/out"
    assert_failure

    # Conflicting service options for the same systemd instance across schedules fails loudly
    cat >"${CASE_DIR}/conflict-svc.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily -- --prune-mode forget
restic-fleet::job::backup --schedule weekly --instance srv-primary --calendar weekly -- --prune-mode forget-prune
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/conflict-svc.conf" --output-dir "${CASE_DIR}/out"
    assert_failure
    assert_stderr --partial "Conflicting systemd service options"
}

@test "manage-units: Verify job DSL validation, ergonomics, pipe and comma safety, and error diagnostics" {
    mkdir -p "${CASE_DIR}/workdir"

    # Error in an earlier job call is NOT masked by a later valid job call
    cat >"${CASE_DIR}/masked-err.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-bad --calendar daily --subset 1G
restic-fleet::job::backup --schedule daily --instance srv-good --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/masked-err.conf" --output-dir "${CASE_DIR}/out-masked"
    assert_failure
    assert_stderr --partial "masked-err.conf:3:"

    # Wrong-type flags and unexpected positional args fail loudly
    cat >"${CASE_DIR}/wrong-flag.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::check --schedule monthly --env primary --calendar monthly --instance srv-primary
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/wrong-flag.conf" --output-dir "${CASE_DIR}/out-wrong"
    assert_failure
    assert_stderr --partial "wrong-flag.conf:3:"

    cat >"${CASE_DIR}/positional.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --with-stats false
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/positional.conf" --output-dir "${CASE_DIR}/out-pos"
    assert_failure

    # systemd-219 rejects --randomized-delay even if the job is declared before SCHED_BACKEND
    cat >"${CASE_DIR}/order-219.conf" <<'EOF'
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00' --randomized-delay 30s
SCHED_BACKEND="systemd-219"
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/order-219.conf" --output-dir "${CASE_DIR}/out-219"
    assert_failure
    assert_stderr --partial "order-219.conf:2:"

    # Removed DSL alias forms (--extra-arg, --<bool>=true|false) fail loudly with line numbers
    cat >"${CASE_DIR}/alias-extra-arg.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --extra-arg=--verbose
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/alias-extra-arg.conf" --output-dir "${CASE_DIR}/out-alias1"
    assert_failure
    assert_stderr --partial "alias-extra-arg.conf:3:"

    cat >"${CASE_DIR}/alias-bool-eq.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --with-stats=false
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/alias-bool-eq.conf" --output-dir "${CASE_DIR}/out-alias2"
    assert_failure
    assert_stderr --partial "alias-bool-eq.conf:3:"

    cat >"${CASE_DIR}/alias-pers-eq.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --persistent=true
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/alias-pers-eq.conf" --output-dir "${CASE_DIR}/out-alias3"
    assert_failure
    assert_stderr --partial "alias-pers-eq.conf:3:"

    cat >"${CASE_DIR}/alias-flock-eq.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --flock=false
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/alias-flock-eq.conf" --output-dir "${CASE_DIR}/out-alias4"
    assert_failure
    assert_stderr --partial "alias-flock-eq.conf:3:"

    # Pipe characters in hook commands, commas/spaces in trailing -- args, --no-flock, --working-dir, and --label
    cat >"${CASE_DIR}/workdir/advanced-systemd.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_FLOCK_FILE="/tmp/restic-backup.service.flock"

restic-fleet::job::copy \
    --schedule=daily \
    --target=offsite \
    --from=primary \
    --calendar='*-*-* 05:00:00' \
    --tag srv \
    --tag db \
    --host myhost \
    --working-dir=sub/work \
    --timeout=3h \
    --no-flock \
    -- --limit-upload=5000 --verbose --option 's3.connections=4,8'

restic-fleet::job::custom \
    --name pipe-hook \
    --calendar '*-*-16 06:00:00' \
    --command "/bin/sh -c 'echo ok | cat'" \
    --description 'Hook with pipe' \
    --no-flock \
    --accuracy-sec 1m \
    --no-persistent
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/workdir/advanced-systemd.conf" \
        --workdir "${CASE_DIR}/workdir" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out-adv-sys"
    assert_success

    run cat "${CASE_DIR}/out-adv-sys/restic-copy@.service"
    assert_success
    assert_output --partial -- "--tag srv --tag db --host myhost"
    assert_output --partial -- "--limit-upload=5000 --verbose --option s3.connections=4,8"

    run cat "${CASE_DIR}/out-adv-sys/restic-copy@offsite.service.d/10-restic-fleet.conf"
    assert_success
    assert_output --partial "WorkingDirectory=${CASE_DIR}/workdir/sub/work"
    assert_output --partial "TimeoutStartSec=3h"
    refute_output --partial "/usr/bin/flock"
    local _exp='ExecStart=/usr/local/bin/restic-fleet copy --env-file /srv/app/restic/.env.restic.%i '
    _exp+='--from-env-file ${RESTIC_FLEET_COPY_FROM_ENV_FILE}'
    assert_output --partial "${_exp}"

    run cat "${CASE_DIR}/out-adv-sys/pipe-hook.service"
    assert_success
    assert_output --partial "ExecStart=/bin/sh -c 'echo ok | cat'"
    refute_output --partial "/usr/bin/flock"

    run cat "${CASE_DIR}/out-adv-sys/pipe-hook.timer"
    assert_success
    assert_output --partial "AccuracySec=1m"
    assert_output --partial "Persistent=false"

    # Verify launchd DSL preserves pipe hook command, --label override, --no-with-stats, and trailing -- extra args
    cat >"${CASE_DIR}/workdir/advanced-launchd.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_FLOCK_FILE="/tmp/restic-backup.service.flock"
LAUNCHD_LABEL_PREFIX="local.restic"

restic-fleet::job::backup \
    --schedule daily \
    --instance srv-primary \
    --calendar 'Hour=4,Minute=0' \
    --no-with-stats \
    --no-flock \
    --label local.custom-backup \
    -- --verbose --option 'foo,bar'

restic-fleet::job::custom \
    --name pipe-hook \
    --calendar 'Day=1,Hour=5,Minute=30' \
    --command "/bin/sh -c 'echo ok | cat'" \
    --description 'Hook with pipe' \
    --label local.custom-pipe-hook
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/workdir/advanced-launchd.conf" \
        --workdir "${CASE_DIR}/workdir" \
        --prefix "/Users/alice/.local" \
        --output-dir "${CASE_DIR}/out-adv-ld"
    assert_success
    assert [ -e "${CASE_DIR}/out-adv-ld/local.custom-backup.plist" ]
    assert [ -e "${CASE_DIR}/out-adv-ld/local.custom-pipe-hook.plist" ]

    run cat "${CASE_DIR}/out-adv-ld/local.custom-backup.plist"
    assert_success
    refute_output --partial -- "--with-stats"
    refute_output --partial "flock"
    assert_output --partial "<string>foo,bar</string>"

    run cat "${CASE_DIR}/out-adv-ld/local.custom-pipe-hook.plist"
    assert_success
    assert_output --partial "<string>echo ok | cat</string>"
}

@test "manage-units: Verify golden-file rendering and strict dialect guards for systemd-219" {
    local _workdir="${CASE_DIR}/host"
    local _out_dir="${CASE_DIR}/rendered"
    mkdir -p "${_workdir}/config"

    cat >"${_workdir}/config/.conf.restic-fleet" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="app/restic"
SCHED_FLOCK_FILE="/tmp/restic-backup.service.flock"
SYSTEMD_TIMEOUT="2h"
SYSTEMD_219_JITTER_MIN="30"
SYSTEMD_219_JITTER_MAX="60"
SYSTEMD_UNIT_EXTRA="Requires=volume1.mount
Requisite=volume1.mount
Conflicts=safe-shutdown.target
Before=safe-shutdown.target"

restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '*-*-* 01:00:00'
restic-fleet::job::check --schedule monthly --env primary --calendar '*-*-02 06:00:00' -- --subset 1G
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-15 06:00:00' \
    --command '/usr/bin/make -C /srv/ops full-backup' \
    --description 'Monthly Full Backup'
EOF

    run --separate-stderr _run_manage render \
        --config "config/.conf.restic-fleet" \
        --workdir "${_workdir}" \
        --prefix "/usr/local" \
        --output-dir "${_out_dir}"
    assert_success

    local _expected_files
    _expected_files="$(
        cat <<'EOF'
restic-backup-daily@.timer
restic-backup@.service
restic-check-monthly@.timer
restic-check@.service
restic-full-backup-monthly.service
restic-full-backup-monthly.timer
restic-stats@.service
EOF
    )"
    assert_equal "$(_list_rel_files "${_out_dir}")" "${_expected_files}"

    local _b_exec="ExecStart=/usr/bin/flock /tmp/restic-backup.service.flock /usr/local/bin/restic-fleet backup"
    _b_exec+=" --config-dir ${_workdir}/app/restic --instance %i"
    local _c_exec="ExecStart=/usr/bin/flock /tmp/restic-backup.service.flock /usr/local/bin/restic-fleet check"
    _c_exec+=" --env-file ${_workdir}/app/restic/.env.restic.%i --subset 1G"
    _assert_file_eq "${_out_dir}/restic-backup@.service" <<EOF
# Managed by restic-fleet units (source: restic-backup@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic backup (%i)
After=network-online.target
Requires=volume1.mount
Requisite=volume1.mount
Conflicts=safe-shutdown.target
Before=safe-shutdown.target

[Service]
Type=oneshot
TimeoutSec=2h
ExecStartPre=/bin/sh -c 'sleep "\$(shuf -i 30-60 -n 1)"'
${_b_exec}
EOF

    _assert_file_eq "${_out_dir}/restic-stats@.service" <<EOF
# Managed by restic-fleet units (source: restic-stats@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; runs after restic-backup@%i.service when enabled.
[Unit]
Description=Restic repository statistics (%i)
After=network-online.target restic-backup@%i.service
Requires=volume1.mount
Requisite=volume1.mount
Conflicts=safe-shutdown.target
Before=safe-shutdown.target

[Service]
Type=oneshot
TimeoutSec=2h
ExecStart=/usr/local/bin/restic-fleet stats --config-dir ${_workdir}/app/restic --instance %i

[Install]
WantedBy=restic-backup@%i.service
EOF

    _assert_file_eq "${_out_dir}/restic-backup-daily@.timer" <<'EOF'
# Managed by restic-fleet units (source: restic-timer@.timer.tmpl). Do not edit directly.
# Empty optional lines are omitted; triggers the target service unit on the configured schedule.
[Unit]
Description=Restic backup (daily) (%i)

[Timer]
Unit=restic-backup@%i.service
OnCalendar=*-*-* 01:00:00

[Install]
WantedBy=timers.target
EOF

    _assert_file_eq "${_out_dir}/restic-check@.service" <<EOF
# Managed by restic-fleet units (source: restic-check@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic repository integrity check (%i)
After=network-online.target
Requires=volume1.mount
Requisite=volume1.mount
Conflicts=safe-shutdown.target
Before=safe-shutdown.target

[Service]
Type=oneshot
TimeoutSec=2h
ExecStartPre=/bin/sh -c 'sleep "\$(shuf -i 30-60 -n 1)"'
${_c_exec}
EOF

    _assert_file_eq "${_out_dir}/restic-check-monthly@.timer" <<'EOF'
# Managed by restic-fleet units (source: restic-timer@.timer.tmpl). Do not edit directly.
# Empty optional lines are omitted; triggers the target service unit on the configured schedule.
[Unit]
Description=Restic repository integrity check (monthly) (%i)

[Timer]
Unit=restic-check@%i.service
OnCalendar=*-*-02 06:00:00

[Install]
WantedBy=timers.target
EOF

    _assert_file_eq "${_out_dir}/restic-full-backup-monthly.service" <<'EOF'
# Managed by restic-fleet units (source: restic-custom.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Monthly Full Backup
After=network-online.target
Requires=volume1.mount
Requisite=volume1.mount
Conflicts=safe-shutdown.target
Before=safe-shutdown.target

[Service]
Type=oneshot
TimeoutSec=2h
ExecStartPre=/bin/sh -c 'sleep "$(shuf -i 30-60 -n 1)"'
ExecStart=/usr/bin/flock /tmp/restic-backup.service.flock /usr/bin/make -C /srv/ops full-backup
EOF

    _assert_file_eq "${_out_dir}/restic-full-backup-monthly.timer" <<'EOF'
# Managed by restic-fleet units (source: restic-custom.timer.tmpl). Do not edit directly.
# Empty optional lines are omitted; triggers the paired concrete custom service unit.
[Unit]
Description=Monthly Full Backup timer

[Timer]
Unit=restic-full-backup-monthly.service
OnCalendar=*-*-15 06:00:00

[Install]
WantedBy=timers.target
EOF

    # Verify systemd-analyze verify was called ONLY on non-template units
    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "restic-full-backup-monthly.service"
    assert_output --partial "restic-full-backup-monthly.timer"
    refute_output --partial "restic-backup@"

    # Verify ZERO RandomizedDelaySec= or ExecCondition=
    run cat "${_out_dir}"/*
    assert_success
    refute_output --partial "RandomizedDelaySec="
    refute_output --partial "ExecCondition="

    # Verify systemd-219 rejects SYSTEMD_RANDOMIZED_DELAY loudly
    cat >"${CASE_DIR}/bad-delay.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RANDOMIZED_DELAY="60s"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/bad-delay.conf" --output-dir "${CASE_DIR}/bad-out1"
    assert_failure

    # Verify systemd-219 rejects per-job --randomized-delay loudly
    cat >"${CASE_DIR}/bad-job-delay.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00' --randomized-delay 30s
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad-job-delay.conf" --output-dir "${CASE_DIR}/bad-out2"
    assert_failure

    # Verify systemd-219 rejects ExecCondition= in SYSTEMD_SERVICE_EXTRA loudly
    cat >"${CASE_DIR}/bad-cond.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_SERVICE_EXTRA="ExecCondition=/usr/bin/true"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/bad-cond.conf" --output-dir "${CASE_DIR}/bad-out3"
    assert_failure
}

@test "manage-units: Verify golden-file rendering for systemd-system units, timers, and drop-ins" {
    local _out_dir="${CASE_DIR}/rendered"

    cat >"${CASE_DIR}/.conf.restic-fleet" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_FLOCK_FILE="/tmp/restic-backup.service.flock"
SYSTEMD_TIMEOUT="2h"
SYSTEMD_RANDOMIZED_DELAY="60s"
SYSTEMD_UNIT_EXTRA="RequiresMountsFor=/srv"
SCHED_WORKING_DIR="/srv/app"
SCHED_ENVIRONMENT="RESTIC_CACHE_DIR=/var/cache/restic
CUSTOM_FLAG=hello world"

restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup \
    --schedule daily \
    --instance srv-secondary \
    --calendar '*-*-* 03:00:00' \
    --randomized-delay 120s \
    --persistent
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00' --with-stats
restic-fleet::job::copy \
    --schedule daily \
    --target offsite \
    --from primary \
    --calendar '*-*-* 05:00:00' \
    --tag srv \
    --with-stats
restic-fleet::job::check --schedule monthly --env primary --calendar '*-*-02 06:00:00' -- --subset 1G
restic-fleet::job::check --schedule monthly --env secondary --calendar '*-*-02 06:00:00' -- --subset 512M
EOF

    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/.conf.restic-fleet" \
        --prefix "/usr/local" \
        --output-dir "${_out_dir}"
    assert_success

    local _expected_files
    _expected_files="$(
        cat <<'EOF'
restic-backup-daily@.timer
restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf
restic-backup@.service
restic-check-monthly@.timer
restic-check@.service
restic-check@primary.service.d/10-restic-fleet.conf
restic-check@secondary.service.d/10-restic-fleet.conf
restic-copy-daily@.timer
restic-copy@.service
restic-copy@offsite.service.d/10-restic-fleet.conf
restic-prune-weekly@.timer
restic-prune@.service
restic-stats@.service
EOF
    )"
    assert_equal "$(_list_rel_files "${_out_dir}")" "${_expected_files}"

    local _exec_b="ExecStart=/usr/bin/flock /tmp/restic-backup.service.flock /usr/local/bin/restic-fleet backup"
    _exec_b+=" --config-dir /srv/app/restic --instance %i"
    local _exec_p="ExecStart=/usr/bin/flock /tmp/restic-backup.service.flock /usr/local/bin/restic-fleet prune"
    _exec_p+=" --env-file /srv/app/restic/.env.restic.%i --with-stats"
    local _exec_cp="ExecStart=/usr/bin/flock /tmp/restic-backup.service.flock /usr/local/bin/restic-fleet copy"
    _exec_cp+=' --env-file /srv/app/restic/.env.restic.%i --from-env-file ${RESTIC_FLEET_COPY_FROM_ENV_FILE}'
    _exec_cp+=" --tag srv --with-stats"
    local _exec_ck="ExecStart=/usr/bin/flock /tmp/restic-backup.service.flock /usr/local/bin/restic-fleet check"
    _exec_ck+=" --env-file /srv/app/restic/.env.restic.%i --subset 512M"
    _assert_file_eq "${_out_dir}/restic-backup@.service" <<EOF
# Managed by restic-fleet units (source: restic-backup@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic backup (%i)
After=network-online.target
RequiresMountsFor=/srv

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
WorkingDirectory=/srv/app
Environment="RESTIC_CACHE_DIR=/var/cache/restic"
Environment="CUSTOM_FLAG=hello world"
TimeoutStartSec=2h
${_exec_b}
EOF

    _assert_file_eq "${_out_dir}/restic-backup-daily@.timer" <<'EOF'
# Managed by restic-fleet units (source: restic-timer@.timer.tmpl). Do not edit directly.
# Empty optional lines are omitted; triggers the target service unit on the configured schedule.
[Unit]
Description=Restic backup (daily) (%i)

[Timer]
Unit=restic-backup@%i.service
OnCalendar=*-*-* 02:30:00
RandomizedDelaySec=60s

[Install]
WantedBy=timers.target
EOF

    _assert_file_eq "${_out_dir}/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" <<'EOF'
# Managed by restic-fleet units (source: restic-timer-dropin.conf.tmpl). Do not edit directly.
# Overrides schedule timing for one timer instance; empty OnCalendar= clears inherited values first.
[Timer]
OnCalendar=
OnCalendar=*-*-* 03:00:00
RandomizedDelaySec=120s
Persistent=true
EOF

    _assert_file_eq "${_out_dir}/restic-prune@.service" <<EOF
# Managed by restic-fleet units (source: restic-prune@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic repository prune (%i)
After=network-online.target
RequiresMountsFor=/srv

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
WorkingDirectory=/srv/app
Environment="RESTIC_CACHE_DIR=/var/cache/restic"
Environment="CUSTOM_FLAG=hello world"
TimeoutStartSec=2h
${_exec_p}
EOF

    _assert_file_eq "${_out_dir}/restic-prune-weekly@.timer" <<'EOF'
# Managed by restic-fleet units (source: restic-timer@.timer.tmpl). Do not edit directly.
# Empty optional lines are omitted; triggers the target service unit on the configured schedule.
[Unit]
Description=Restic repository prune (weekly) (%i)

[Timer]
Unit=restic-prune@%i.service
OnCalendar=Sun *-*-* 05:15:00
RandomizedDelaySec=60s

[Install]
WantedBy=timers.target
EOF

    _assert_file_eq "${_out_dir}/restic-copy@.service" <<EOF
# Managed by restic-fleet units (source: restic-copy@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic snapshot copy (%i)
After=network-online.target
RequiresMountsFor=/srv

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
WorkingDirectory=/srv/app
Environment="RESTIC_CACHE_DIR=/var/cache/restic"
Environment="CUSTOM_FLAG=hello world"
TimeoutStartSec=2h
${_exec_cp}
EOF

    _assert_file_eq "${_out_dir}/restic-copy@offsite.service.d/10-restic-fleet.conf" <<'EOF'
[Service]
Environment="RESTIC_FLEET_COPY_FROM_ENV_FILE=/srv/app/restic/.env.restic.primary"
EOF

    _assert_file_eq "${_out_dir}/restic-check@secondary.service.d/10-restic-fleet.conf" <<EOF
[Service]
ExecStart=
${_exec_ck}
EOF

    # Verify systemd-analyze verify instantiated @dummy symlinks
    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "restic-backup@dummy.service"
    assert_output --partial "restic-backup-daily@dummy.timer"

    # Verify SCHED_STATS_ENABLED=false omits restic-stats@.service
    cat >"${CASE_DIR}/no-stats.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_STATS_ENABLED="false"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/no-stats.conf" \
        --output-dir "${CASE_DIR}/no-stats-out"
    assert_success
    assert [ ! -e "${CASE_DIR}/no-stats-out/restic-stats@.service" ]
}

@test "manage-units: Verify golden-file rendering and headless bus handling for systemd-user" {
    local _out_dir="${CASE_DIR}/rendered"

    cat >"${CASE_DIR}/.conf.restic-fleet" <<'EOF'
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SYSTEMD_TIMEOUT="2h"
SCHED_EXEC_WRAPPER='/usr/bin/gnome-session-inhibit --inhibit suspend:idle --reason "Restic backup"'
SYSTEMD_SERVICE_EXTRA="IOSchedulingClass=idle
RuntimeDirectory=restic-fleet"

restic-fleet::job::backup \
    --schedule daily \
    --instance home-primary \
    --calendar daily \
    --randomized-delay 30m \
    --persistent \
    --on-boot-sec 15min
restic-fleet::job::backup \
    --schedule daily \
    --instance home-secondary \
    --calendar daily \
    --randomized-delay 30m \
    --persistent \
    --on-boot-sec 15min
restic-fleet::job::backup \
    --schedule monthly \
    --instance router-primary \
    --calendar monthly \
    --randomized-delay 1h \
    --persistent
EOF

    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/.conf.restic-fleet" \
        --prefix "/home/alice/.local" \
        --output-dir "${_out_dir}"
    assert_success

    local _expected_files
    _expected_files="$(
        cat <<'EOF'
restic-backup-daily@.timer
restic-backup-monthly@.timer
restic-backup@.service
restic-stats@.service
EOF
    )"
    assert_equal "$(_list_rel_files "${_out_dir}")" "${_expected_files}"

    local _inh='ExecStart=/usr/bin/gnome-session-inhibit --inhibit suspend:idle --reason "Restic backup"'
    local _inh_b="${_inh} /home/alice/.local/bin/restic-fleet backup --config-dir /home/alice/.config/restic --instance %i"
    local _inh_s="${_inh} /home/alice/.local/bin/restic-fleet stats --config-dir /home/alice/.config/restic --instance %i"
    _assert_file_eq "${_out_dir}/restic-backup@.service" <<EOF
# Managed by restic-fleet units (source: restic-backup@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic backup (%i)
ConditionUser=!root

[Service]
Type=oneshot
TimeoutStartSec=2h
${_inh_b}
IOSchedulingClass=idle
RuntimeDirectory=restic-fleet
EOF

    _assert_file_eq "${_out_dir}/restic-stats@.service" <<EOF
# Managed by restic-fleet units (source: restic-stats@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; runs after restic-backup@%i.service when enabled.
[Unit]
Description=Restic repository statistics (%i)
After=restic-backup@%i.service
ConditionUser=!root

[Service]
Type=oneshot
TimeoutStartSec=2h
${_inh_s}
IOSchedulingClass=idle
RuntimeDirectory=restic-fleet

[Install]
WantedBy=restic-backup@%i.service
EOF

    _assert_file_eq "${_out_dir}/restic-backup-daily@.timer" <<'EOF'
# Managed by restic-fleet units (source: restic-timer@.timer.tmpl). Do not edit directly.
# Empty optional lines are omitted; triggers the target service unit on the configured schedule.
[Unit]
Description=Restic backup (daily) (%i)
ConditionUser=!root

[Timer]
Unit=restic-backup@%i.service
OnCalendar=daily
RandomizedDelaySec=30m
Persistent=true
OnBootSec=15min

[Install]
WantedBy=timers.target
EOF

    _assert_file_eq "${_out_dir}/restic-backup-monthly@.timer" <<'EOF'
# Managed by restic-fleet units (source: restic-timer@.timer.tmpl). Do not edit directly.
# Empty optional lines are omitted; triggers the target service unit on the configured schedule.
[Unit]
Description=Restic backup (monthly) (%i)
ConditionUser=!root

[Timer]
Unit=restic-backup@%i.service
OnCalendar=monthly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMD_ANALYZE:[--user][verify]"

    # SYSTEMD_USER_CONDITION_USER=false suppresses ConditionUser=!root
    cat >"${CASE_DIR}/no-cond-user.conf" <<'EOF'
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SYSTEMD_USER_CONDITION_USER="false"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/no-cond-user.conf" \
        --output-dir "${CASE_DIR}/no-cond-out"
    assert_success
    run cat "${CASE_DIR}/no-cond-out/restic-backup@.service"
    assert_success
    refute_output --partial "ConditionUser="

    # Headless systemd-analyze --user bus error warns and succeeds, while real verification failure blocks
    run --separate-stderr _run_manage \
        MOCK_SYSTEMD_ANALYZE_EXIT=1 \
        MOCK_SYSTEMD_ANALYZE_STDERR="Failed to lookup RuntimeDirectory path: No such device or address" \
        render --config "${CASE_DIR}/no-cond-user.conf" --output-dir "${CASE_DIR}/headless-out"
    assert_success

    run --separate-stderr _run_manage \
        MOCK_SYSTEMD_ANALYZE_EXIT=1 \
        MOCK_SYSTEMD_ANALYZE_STDERR="restic-backup@dummy.service: Unknown section '[BadSection]'." \
        render --config "${CASE_DIR}/no-cond-user.conf" --output-dir "${CASE_DIR}/real-err-out"
    assert_failure
}

@test "manage-units: Verify launchd golden rendering, plist validation, next-run, and daemon vs agent" {
    local _out_dir="${CASE_DIR}/daemon_out"

    cat >"${CASE_DIR}/daemon.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_FLOCK_FILE="/tmp/restic-backup.service.flock"
LAUNCHD_LABEL_PREFIX="local.restic"
LAUNCHD_DAEMON_USER="alice"
LAUNCHD_LOG_DIR="/opt/homebrew/var/log/restic"
LAUNCHD_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
SCHED_ENVIRONMENT="RESTIC_NOTE=a&b<c>\"d'e"
LAUNCHD_EXTRA_XML="    <key>LowPriorityIO</key>
    <true/>"

restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '*-*-* 04:15:00'
restic-fleet::job::backup --schedule twice --instance srv-cloud \
    --calendar 'Hour=6,Minute=0;Hour=18,Minute=30' --no-with-stats
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00' --with-stats
restic-fleet::job::copy --schedule daily --target offsite --from primary --calendar 'Hour=5,Minute=0' --tag srv
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar 'Day=1,Hour=5,Minute=30' \
    --command '/opt/homebrew/bin/gmake -C /srv/ops full-backup' \
    --description 'Monthly Full Backup'
EOF

    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/daemon.conf" \
        --prefix "/Users/alice/.local" \
        --output-dir "${_out_dir}"
    assert_success

    local _expected_files
    _expected_files="$(
        cat <<'EOF'
local.restic-backup-daily.srv-primary.plist
local.restic-backup-daily.srv-secondary.plist
local.restic-backup-twice.srv-cloud.plist
local.restic-copy-daily.offsite.plist
local.restic-prune-weekly.primary.plist
local.restic.restic-full-backup-monthly.plist
EOF
    )"
    assert_equal "$(_list_rel_files "${_out_dir}")" "${_expected_files}"

    _assert_file_eq "${_out_dir}/local.restic-backup-daily.srv-primary.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Managed by restic-fleet units (source: job.plist.tmpl). Do not edit directly. -->
<!-- Optional XML blocks are omitted when empty; regenerate from .conf.restic-fleet. -->
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>local.restic-backup-daily.srv-primary</string>
    <key>UserName</key>
    <string>alice</string>
    <key>ProgramArguments</key>
    <array>
        <string>/opt/homebrew/bin/flock</string>
        <string>/tmp/restic-backup.service.flock</string>
        <string>/Users/alice/.local/bin/restic-fleet</string>
        <string>backup</string>
        <string>--config-dir</string>
        <string>/srv/app/restic</string>
        <string>--instance</string>
        <string>srv-primary</string>
        <string>--with-stats</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>RESTIC_FLEET_LOG_DIR</key>
        <string>/opt/homebrew/var/log/restic</string>
        <key>RESTIC_NOTE</key>
        <string>a&amp;b&lt;c&gt;&quot;d&apos;e</string>
    </dict>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>4</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>/opt/homebrew/var/log/restic/local.restic-backup-daily.srv-primary.log</string>
    <key>StandardErrorPath</key>
    <string>/opt/homebrew/var/log/restic/local.restic-backup-daily.srv-primary.log</string>
    <key>LowPriorityIO</key>
    <true/>
</dict>
</plist>
EOF

    _assert_file_eq "${_out_dir}/local.restic-copy-daily.offsite.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Managed by restic-fleet units (source: job.plist.tmpl). Do not edit directly. -->
<!-- Optional XML blocks are omitted when empty; regenerate from .conf.restic-fleet. -->
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>local.restic-copy-daily.offsite</string>
    <key>UserName</key>
    <string>alice</string>
    <key>ProgramArguments</key>
    <array>
        <string>/opt/homebrew/bin/flock</string>
        <string>/tmp/restic-backup.service.flock</string>
        <string>/Users/alice/.local/bin/restic-fleet</string>
        <string>copy</string>
        <string>--env-file</string>
        <string>/srv/app/restic/.env.restic.offsite</string>
        <string>--from-env-file</string>
        <string>/srv/app/restic/.env.restic.primary</string>
        <string>--tag</string>
        <string>srv</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>RESTIC_FLEET_LOG_DIR</key>
        <string>/opt/homebrew/var/log/restic</string>
        <key>RESTIC_NOTE</key>
        <string>a&amp;b&lt;c&gt;&quot;d&apos;e</string>
    </dict>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>5</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>/opt/homebrew/var/log/restic/local.restic-copy-daily.offsite.log</string>
    <key>StandardErrorPath</key>
    <string>/opt/homebrew/var/log/restic/local.restic-copy-daily.offsite.log</string>
    <key>LowPriorityIO</key>
    <true/>
</dict>
</plist>
EOF

    run cat "${_out_dir}/local.restic-prune-weekly.primary.plist"
    assert_success
    assert_output --partial "<string>--env-file</string>"
    assert_output --partial "<string>/srv/app/restic/.env.restic.primary</string>"
    refute_output --partial "<string>--instance</string>"

    run cat "${_out_dir}/local.restic-backup-twice.srv-cloud.plist"
    assert_success
    assert_output --partial "<array>"
    refute_output --partial -- "--with-stats"

    # Verify EVERY rendered plist is well-formed XML
    local _plist
    for _plist in "${_out_dir}"/*.plist; do
        _assert_valid_plist "${_plist}"
    done

    # Verify extensions/scheduler.sh returns empty output cleanly on Darwin (launchd)
    mock_install_uname "${MOCK_BIN}"
    # shellcheck disable=SC2016
    run --separate-stderr env \
        PATH="${MOCK_BIN}:${PATH}" \
        MOCK_UNAME_S="Darwin" \
        bash -euo pipefail -c '
            source "$1"
            restic-fleet::scheduler::next-run "srv-primary"
        ' _ "${SCHEDULER_LIB}"
    assert_success
    refute_output
    refute_stderr

    # Verify launchd-agent omits UserName even when LAUNCHD_DAEMON_USER is set and defaults SCHED_UNIT_DIR to
    # ~/Library/LaunchAgents
    local _agent_home="${CASE_DIR}/agent_home"
    mkdir -p "${_agent_home}"
    cat >"${CASE_DIR}/agent.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
LAUNCHD_DAEMON_USER="alice"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage \
        HOME="${_agent_home}" \
        LAUNCHD_AGENT_UID="501" \
        install --config "${CASE_DIR}/agent.conf" --prefix "/Users/alice/.local"
    assert_success

    local _agent_plist="${_agent_home}/Library/LaunchAgents/local.restic-backup-daily.home-primary.plist"
    assert [ -e "${_agent_plist}" ]
    run cat "${_agent_plist}"
    assert_success
    refute_output --partial "<key>UserName</key>"

    _assert_valid_plist "${_agent_plist}"

    : >"${CASE_LOG}"
    run --separate-stderr _run_manage \
        HOME="${_agent_home}" \
        LAUNCHD_AGENT_UID="501" \
        enable --config "${CASE_DIR}/agent.conf" --prefix "/Users/alice/.local"
    assert_success

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "LAUNCHCTL:[bootstrap][gui/501][${_agent_plist}]"
    assert_output --partial "LAUNCHCTL:[enable][gui/501/local.restic-backup-daily.home-primary]"
}

@test "manage-units: Verify systemd-analyze, plutil, and xmllint validation failures block install cleanly" {
    local _unit_dir="${CASE_DIR}/units"

    cat >"${CASE_DIR}/sys.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
EOF

    run --separate-stderr _run_manage \
        MOCK_SYSTEMD_ANALYZE_EXIT=1 \
        MOCK_SYSTEMD_ANALYZE_STDERR="Invalid unit syntax" \
        install --config "${CASE_DIR}/sys.conf"
    assert_failure
    assert [ ! -e "${_unit_dir}/restic-backup@.service" ]
    assert [ ! -e "${_unit_dir}/.restic-fleet.manifest" ]

    # Mock plutil failure blocks launchd install
    local _ld_units="${CASE_DIR}/ld_units"
    cat >"${CASE_DIR}/ld.conf" <<EOF
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_ld_units}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage \
        MOCK_PLUTIL_EXIT=1 \
        MOCK_PLUTIL_STDERR="plist syntax error" \
        install --config "${CASE_DIR}/ld.conf"
    assert_failure
    assert [ ! -e "${_ld_units}/local.restic-backup-daily.srv-primary.plist" ]

    # Without plutil in PATH, xmllint fallback catches malformed XML
    local _no_plutil_bin="${CASE_DIR}/no_plutil_bin"
    mkdir -p "${_no_plutil_bin}"
    cp "${MOCK_BIN}/launchctl" "${_no_plutil_bin}/launchctl"
    cat >"${CASE_DIR}/ld_bad_xml.conf" <<EOF
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${CASE_DIR}/ld_bad_units"
LAUNCHD_EXTRA_XML="    <unclosed>"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr env \
        PATH="${_no_plutil_bin}:/usr/bin:/bin" \
        MOCK_LOG="${CASE_LOG}" \
        "${MANAGE_UNITS}" install --config "${CASE_DIR}/ld_bad_xml.conf"
    assert_failure
    assert [ ! -e "${CASE_DIR}/ld_bad_units/local.restic-backup-daily.srv-primary.plist" ]
}

@test "manage-units: Verify diff-install idempotency, restorecon, and orphan pruning on systemd and launchd" {
    local _unit_dir="${CASE_DIR}/units"

    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
SYSTEMD_RANDOMIZED_DELAY="60s"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '*-*-* 03:00:00'
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/usr/bin/make -C /srv/ops full-backup' \
    --description 'Monthly Full Backup'
EOF

    # 1. First install writes units, manifest, calls restorecon + daemon-reload
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert [ -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" ]
    assert [ -e "${_unit_dir}/restic-full-backup-monthly.timer" ]
    assert [ -e "${_unit_dir}/.restic-fleet.manifest" ]

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "RESTORECON:[-RF]"
    assert_output --partial "SYSTEMCTL:[daemon-reload]"

    # 2. Second identical install is a no-op with ZERO daemon-reload and ZERO restorecon
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success
    run cat "${CASE_LOG}"
    assert_success
    refute_output --partial "SYSTEMCTL:[daemon-reload]"
    refute_output --partial "RESTORECON:"

    # 3. Remove srv-secondary and hook job -> orphan pruning disables/removes obsolete units and empty .d/ dir
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
SYSTEMD_RANDOMIZED_DELAY="60s"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
EOF
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert [ ! -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d" ]
    assert [ ! -e "${_unit_dir}/restic-full-backup-monthly.service" ]
    assert [ ! -e "${_unit_dir}/restic-full-backup-monthly.timer" ]

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-full-backup-monthly.timer]"
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-backup-daily@srv-secondary.timer]"
    assert_output --partial "SYSTEMCTL:[daemon-reload]"

    _assert_file_eq "${_unit_dir}/.restic-fleet.manifest" <<'EOF'
restic-backup-daily@.timer
restic-backup@.service
restic-stats@.service
EOF

    # 4. Launchd orphan pruning boots out obsolete plist
    local _ld_dir="${CASE_DIR}/ld_units"
    cat >"${CASE_DIR}/ld.conf" <<EOF
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_ld_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar 'Hour=4,Minute=15'
EOF
    run --separate-stderr _run_manage install --config "${CASE_DIR}/ld.conf"
    assert_success
    assert [ -e "${_ld_dir}/local.restic-backup-daily.srv-secondary.plist" ]

    cat >"${CASE_DIR}/ld.conf" <<EOF
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_ld_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install --config "${CASE_DIR}/ld.conf"
    assert_success
    assert [ ! -e "${_ld_dir}/local.restic-backup-daily.srv-secondary.plist" ]
    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "LAUNCHCTL:[bootout][system][${_ld_dir}/local.restic-backup-daily.srv-secondary.plist]"
}

@test "manage-units: Verify check drift detection, lifecycle subcommands, and DESTDIR staging isolation" {
    local _prefix="${CASE_DIR}/prefix"
    local _unit_dir="${CASE_DIR}/units"
    mkdir -p "${_prefix}/bin"

    local _b
    for _b in restic-fleet; do
        printf '#!/bin/sh\nexit 0\n' >"${_prefix}/bin/${_b}"
        chmod 0755 "${_prefix}/bin/${_b}"
    done

    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '*-*-* 02:30:00'
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00'
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/usr/bin/true' \
    --description 'Monthly Full Backup'
EOF

    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success

    # 1. Clean check passes
    run --separate-stderr _run_manage check --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success

    # 2. Missing required binary fails check
    chmod 0644 "${_prefix}/bin/restic-fleet"
    run --separate-stderr _run_manage check --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_failure
    chmod 0755 "${_prefix}/bin/restic-fleet"

    # 3. Drifted unit fails check
    printf '# drift\n' >>"${_unit_dir}/restic-backup@.service"
    run --separate-stderr _run_manage check --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_failure
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success

    # 4. Orphan entry in manifest fails check
    printf 'restic-stale.timer\n' >>"${_unit_dir}/.restic-fleet.manifest"
    run --separate-stderr _run_manage check --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_failure
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success

    # 5. enable, disable, status, uninstall invoke exact expected systemctl calls
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage enable --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    run cat "${CASE_LOG}"
    assert_success
    local _exp="SYSTEMCTL:[enable][--now][restic-backup-daily@srv-primary.timer]"
    _exp+="[restic-backup-daily@srv-secondary.timer]"
    _exp+="[restic-prune-weekly@primary.timer][restic-full-backup-monthly.timer]"
    assert_output --partial "${_exp}"
    assert_output --partial \
        "SYSTEMCTL:[enable][restic-stats@srv-primary.service][restic-stats@srv-secondary.service]"

    : >"${CASE_LOG}"
    run --separate-stderr _run_manage status --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMCTL:[list-timers][--all]"

    : >"${CASE_LOG}"
    run --separate-stderr _run_manage disable --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    run cat "${CASE_LOG}"
    assert_success
    local _exp="SYSTEMCTL:[disable][--now][restic-backup-daily@srv-primary.timer]"
    _exp+="[restic-backup-daily@srv-secondary.timer]"
    _exp+="[restic-prune-weekly@primary.timer][restic-full-backup-monthly.timer]"
    assert_output --partial "${_exp}"
    assert_output --partial \
        "SYSTEMCTL:[disable][restic-stats@srv-primary.service][restic-stats@srv-secondary.service]"

    : >"${CASE_LOG}"
    run --separate-stderr _run_manage uninstall --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMCTL:[daemon-reload]"
    assert [ ! -e "${_unit_dir}/.restic-fleet.manifest" ]
    assert_equal "$(_list_rel_files "${_unit_dir}")" ""

    # 6. systemd-user lifecycle uses systemctl --user
    local _user_dir="${CASE_DIR}/user_units"
    cat >"${CASE_DIR}/user.conf" <<EOF
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SCHED_UNIT_DIR="${_user_dir}"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install --config "${CASE_DIR}/user.conf" --prefix "${_prefix}"
    assert_success
    run --separate-stderr _run_manage enable --config "${CASE_DIR}/user.conf" --prefix "${_prefix}"
    assert_success
    run --separate-stderr _run_manage disable --config "${CASE_DIR}/user.conf" --prefix "${_prefix}"
    assert_success
    run --separate-stderr _run_manage status --config "${CASE_DIR}/user.conf" --prefix "${_prefix}"
    assert_success
    run --separate-stderr _run_manage uninstall --config "${CASE_DIR}/user.conf" --prefix "${_prefix}"
    assert_success

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMCTL:[--user][daemon-reload]"
    assert_output --partial "SYSTEMCTL:[--user][enable][--now][restic-backup-daily@home-primary.timer]"
    assert_output --partial "SYSTEMCTL:[--user][disable][--now][restic-backup-daily@home-primary.timer]"
    assert_output --partial "SYSTEMCTL:[--user][list-timers][--all]"

    # 7. launchd-daemon lifecycle uses launchctl system domain
    local _ld_dir="${CASE_DIR}/ld_units"
    cat >"${CASE_DIR}/ld.conf" <<EOF
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_ld_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage install --config "${CASE_DIR}/ld.conf" --prefix "${_prefix}"
    assert_success
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage enable --config "${CASE_DIR}/ld.conf" --prefix "${_prefix}"
    assert_success
    run --separate-stderr _run_manage status --config "${CASE_DIR}/ld.conf" --prefix "${_prefix}"
    assert_success
    run --separate-stderr _run_manage disable --config "${CASE_DIR}/ld.conf" --prefix "${_prefix}"
    assert_success
    run --separate-stderr _run_manage uninstall --config "${CASE_DIR}/ld.conf" --prefix "${_prefix}"
    assert_success

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "LAUNCHCTL:[bootstrap][system][${_ld_dir}/local.restic-backup-daily.srv-primary.plist]"
    assert_output --partial "LAUNCHCTL:[enable][system/local.restic-backup-daily.srv-primary]"
    assert_output --partial "LAUNCHCTL:[print][system/local.restic-backup-daily.srv-primary]"
    assert_output --partial "LAUNCHCTL:[disable][system/local.restic-backup-daily.srv-primary]"
    assert_output --partial "LAUNCHCTL:[bootout][system][${_ld_dir}/local.restic-backup-daily.srv-primary.plist]"
    assert [ ! -e "${_ld_dir}/local.restic-backup-daily.srv-primary.plist" ]
    assert [ ! -e "${_ld_dir}/.restic-fleet.manifest" ]

    # 8. Non-empty DESTDIR skips ALL live systemctl/launchctl/restorecon calls
    local _stage="${CASE_DIR}/destdir"
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install \
        --config "${CASE_DIR}/fleet.conf" --prefix "/usr/local" --destdir "${_stage}"
    assert_success
    run --separate-stderr _run_manage enable \
        --config "${CASE_DIR}/fleet.conf" --prefix "/usr/local" --destdir "${_stage}"
    assert_success
    run --separate-stderr _run_manage disable \
        --config "${CASE_DIR}/fleet.conf" --prefix "/usr/local" --destdir "${_stage}"
    assert_success
    run --separate-stderr _run_manage status \
        --config "${CASE_DIR}/fleet.conf" --prefix "/usr/local" --destdir "${_stage}"
    assert_success
    run --separate-stderr _run_manage uninstall \
        --config "${CASE_DIR}/fleet.conf" --prefix "/usr/local" --destdir "${_stage}"
    assert_success

    run cat "${CASE_LOG}"
    assert_success
    refute_output --partial "SYSTEMCTL:"
    refute_output --partial "LAUNCHCTL:"
    refute_output --partial "RESTORECON:"
}

@test "manage-units: Verify end-to-end Makefile integration with DESTDIR staging and real-boundary render" {
    local _workdir="${CASE_DIR}/host"
    local _stage="${CASE_DIR}/stage"
    mkdir -p "${_workdir}/config"

    cat >"${_workdir}/config/.conf.restic-fleet" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="app/restic"
SYSTEMD_RANDOMIZED_DELAY="60s"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00' --with-stats
EOF

    run --separate-stderr env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL \
        make -C "${REPO_ROOT}" install \
        DESTDIR="${_stage}" \
        PREFIX="/usr/local"
    assert_success
    assert [ -x "${_stage}/usr/local/bin/restic-fleet" ]
    assert [ -x "${_stage}/usr/local/lib/restic-fleet/commands/units/manage.sh" ]
    assert [ -r "${_stage}/usr/local/lib/restic-fleet/extensions/hooks.sh" ]

    run --separate-stderr "${_stage}/usr/local/bin/restic-fleet" units install \
        --config "${_workdir}/config/.conf.restic-fleet" \
        --workdir "${_workdir}" \
        --prefix "/usr/local" \
        --destdir "${_stage}"
    assert_success
    assert [ -e "${_stage}/etc/systemd/system/restic-backup@.service" ]
    assert [ -e "${_stage}/etc/systemd/system/restic-prune@.service" ]
    assert [ -e "${_stage}/etc/systemd/system/.restic-fleet.manifest" ]

    run --separate-stderr "${_stage}/usr/local/bin/restic-fleet" units check \
        --config "${_workdir}/config/.conf.restic-fleet" \
        --workdir "${_workdir}" \
        --prefix "/usr/local" \
        --destdir "${_stage}"
    assert_success

    run --separate-stderr "${_stage}/usr/local/bin/restic-fleet" units uninstall \
        --config "${_workdir}/config/.conf.restic-fleet" \
        --workdir "${_workdir}" \
        --prefix "/usr/local" \
        --destdir "${_stage}"
    assert_success
    assert [ ! -e "${_stage}/etc/systemd/system/restic-backup@.service" ]
    assert [ ! -e "${_stage}/etc/systemd/system/.restic-fleet.manifest" ]

    # Also test launchd-daemon end-to-end via Makefile install + restic-fleet units
    local _ld_stage="${CASE_DIR}/ld_stage"
    cat >"${_workdir}/config/launchd.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="app/restic"
LAUNCHD_DAEMON_USER="alice"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL \
        make -C "${REPO_ROOT}" install \
        DESTDIR="${_ld_stage}" \
        PREFIX="/Users/alice/.local"
    assert_success
    run --separate-stderr "${_ld_stage}/Users/alice/.local/bin/restic-fleet" units install \
        --config "${_workdir}/config/launchd.conf" \
        --workdir "${_workdir}" \
        --prefix "/Users/alice/.local" \
        --destdir "${_ld_stage}"
    assert_success
    run --separate-stderr "${_ld_stage}/Users/alice/.local/bin/restic-fleet" units check \
        --config "${_workdir}/config/launchd.conf" \
        --workdir "${_workdir}" \
        --prefix "/Users/alice/.local" \
        --destdir "${_ld_stage}"
    assert_success
    run --separate-stderr "${_ld_stage}/Users/alice/.local/bin/restic-fleet" units uninstall \
        --config "${_workdir}/config/launchd.conf" \
        --workdir "${_workdir}" \
        --prefix "/Users/alice/.local" \
        --destdir "${_ld_stage}"
    assert_success
    assert [ ! -e "${_ld_stage}/Library/LaunchDaemons/local.restic-backup-daily.srv-primary.plist" ]

    # Real-boundary render with system PATH (exercises real systemd-analyze verify when present)
    cat >"${_workdir}/config/full-system.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="app/restic"
SYSTEMD_RANDOMIZED_DELAY="60s"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '*-*-* 03:00:00' --randomized-delay 120s
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00' --with-stats
restic-fleet::job::copy --schedule daily --target offsite --from primary --calendar '*-*-* 05:00:00' --tag srv
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF
    run --separate-stderr "${MANAGE_UNITS}" render \
        --config "${_workdir}/config/full-system.conf" \
        --workdir "${_workdir}" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/real_render"
    assert_success
    assert [ -e "${CASE_DIR}/real_render/restic-copy@offsite.service.d/10-restic-fleet.conf" ]
    assert [ -e "${CASE_DIR}/real_render/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" ]
}

@test "manage-units: Verify units manager lazily loads only the scheduler backend module required by SCHED_BACKEND" {
    cat >"${CASE_DIR}/sys.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
EOF

    cat >"${CASE_DIR}/ld.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF

    cat >"${CASE_DIR}/sys219.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF

    cat >"${CASE_DIR}/bad.conf" <<'EOF'
SCHED_BACKEND="unsupported-backend"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF

    # 1. Sourcing manage.sh loads core + manager only (neither backend module)
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        printf "manage=%s\n" "${_RESTIC_FLEET_UNITS_MANAGE_LOADED:-0}"
        printf "sys=%s\n" "${_RESTIC_FLEET_UNITS_SYSTEMD_LOADED:-0}"
        printf "ld=%s\n" "${_RESTIC_FLEET_UNITS_LAUNCHD_LOADED:-0}"
        printf "fn_sys=%s\n" "$(declare -F restic-fleet::units::systemd::render >/dev/null 2>&1 && echo 1 || echo 0)"
        printf "fn_ld=%s\n" "$(declare -F restic-fleet::units::launchd::render >/dev/null 2>&1 && echo 1 || echo 0)"
    ' _ "${MANAGE_UNITS}"
    assert_success
    assert_output - <<'EOF'
manage=1
sys=0
ld=0
fn_sys=0
fn_ld=0
EOF
    refute_stderr

    # 2. Loading a systemd-system manifest lazily loads only systemd.sh
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _SUBCMD="render"
        _CONFIG_PATH="$2"
        _WORKDIR="$3"
        _units::load_manifest
        printf "sys=%s\nld=%s\nfn_sys=%s\nfn_ld=%s\n" \
            "${_RESTIC_FLEET_UNITS_SYSTEMD_LOADED:-0}" \
            "${_RESTIC_FLEET_UNITS_LAUNCHD_LOADED:-0}" \
            "$(declare -F restic-fleet::units::systemd::render >/dev/null 2>&1 && echo 1 || echo 0)" \
            "$(declare -F restic-fleet::units::launchd::render >/dev/null 2>&1 && echo 1 || echo 0)"
    ' _ "${MANAGE_UNITS}" "${CASE_DIR}/sys.conf" "${CASE_DIR}"
    assert_success
    assert_output - <<'EOF'
sys=1
ld=0
fn_sys=1
fn_ld=0
EOF
    refute_stderr

    # 3. Loading a launchd-daemon manifest lazily loads only launchd.sh
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _SUBCMD="render"
        _CONFIG_PATH="$2"
        _WORKDIR="$3"
        _units::load_manifest
        printf "sys=%s\nld=%s\nfn_sys=%s\nfn_ld=%s\n" \
            "${_RESTIC_FLEET_UNITS_SYSTEMD_LOADED:-0}" \
            "${_RESTIC_FLEET_UNITS_LAUNCHD_LOADED:-0}" \
            "$(declare -F restic-fleet::units::systemd::render >/dev/null 2>&1 && echo 1 || echo 0)" \
            "$(declare -F restic-fleet::units::launchd::render >/dev/null 2>&1 && echo 1 || echo 0)"
    ' _ "${MANAGE_UNITS}" "${CASE_DIR}/ld.conf" "${CASE_DIR}"
    assert_success
    assert_output - <<'EOF'
sys=0
ld=1
fn_sys=0
fn_ld=1
EOF
    refute_stderr

    # 4. Invalid SCHED_BACKEND fails without loading either backend module
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _SUBCMD="render"
        _CONFIG_PATH="$2"
        _WORKDIR="$3"
        _load_rc=0
        _units::load_manifest >/dev/null 2>&1 || _load_rc=$?
        printf "rc=%d\nsys=%s\nld=%s\n" \
            "${_load_rc}" \
            "${_RESTIC_FLEET_UNITS_SYSTEMD_LOADED:-0}" \
            "${_RESTIC_FLEET_UNITS_LAUNCHD_LOADED:-0}"
    ' _ "${MANAGE_UNITS}" "${CASE_DIR}/bad.conf" "${CASE_DIR}"
    assert_success
    assert_output - <<'EOF'
rc=1
sys=0
ld=0
EOF
    refute_stderr

    # 5. Switching backends in the same shell (systemd -> launchd -> systemd-219) renders cleanly
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _SUBCMD="render"
        _WORKDIR="$2"

        _CONFIG_PATH="$2/sys.conf"
        _units::load_manifest
        _units::render_all_to_stage "$2/stage_sys"
        printf "sys_count=%d\n" "${#_RENDERED_FILES[@]}"

        _CONFIG_PATH="$2/ld.conf"
        _units::load_manifest
        _units::render_all_to_stage "$2/stage_ld"
        printf "ld_first=%s\n" "${_RENDERED_FILES[0]}"

        _CONFIG_PATH="$2/sys219.conf"
        _units::load_manifest
        _units::render_all_to_stage "$2/stage_219"
        printf "s219_first=%s\n" "${_RENDERED_FILES[0]}"
    ' _ "${MANAGE_UNITS}" "${CASE_DIR}"
    assert_success
    assert_output - <<'EOF'
sys_count=3
ld_first=local.restic-backup-daily.srv-primary.plist
s219_first=restic-backup-daily@.timer
EOF
    refute_stderr
}

@test "manage-units: Verify opt-in systemd retry directives, validation, systemd-219 guards, and real verify" {
    # 1. Disabled defaults emit zero retry or start-limit directives (golden parity)
    cat >"${CASE_DIR}/defaults.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/defaults.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_defaults"
    assert_success

    run cat "${CASE_DIR}/out_defaults"/*
    assert_success
    refute_output --partial "Restart="
    refute_output --partial "RestartSec="
    refute_output --partial "StartLimitBurst="
    refute_output --partial "StartLimitInterval"

    # 2. Retry rendering on systemd-system puts StartLimit* in [Unit] and Restart* in [Service], omitting timers
    cat >"${CASE_DIR}/retry_sys.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_TIMEOUT="2h"
SYSTEMD_RANDOMIZED_DELAY="60s"
SYSTEMD_UNIT_EXTRA="RequiresMountsFor=/srv"
SYSTEMD_RESTART="on-failure"
SYSTEMD_RESTART_SEC="3"
SYSTEMD_START_LIMIT_BURST="2"
SYSTEMD_START_LIMIT_INTERVAL_SEC="10"
SYSTEMD_SERVICE_EXTRA="IOSchedulingClass=idle"

restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::check --schedule monthly --env primary --calendar '*-*-02 06:00:00' -- --subset 1G
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00'
restic-fleet::job::copy --schedule daily --target offsite --from primary --calendar '*-*-* 05:00:00' --tag srv
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/retry_sys.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_sys"
    assert_success

    _assert_file_eq "${CASE_DIR}/out_sys/restic-backup@.service" <<'EOF'
# Managed by restic-fleet units (source: restic-backup@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic backup (%i)
After=network-online.target
RequiresMountsFor=/srv
StartLimitIntervalSec=10
StartLimitBurst=2

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
TimeoutStartSec=2h
ExecStart=/usr/local/bin/restic-fleet backup --config-dir /srv/app/restic --instance %i
Restart=on-failure
RestartSec=3
IOSchedulingClass=idle
EOF

    _assert_file_eq "${CASE_DIR}/out_sys/restic-stats@.service" <<'EOF'
# Managed by restic-fleet units (source: restic-stats@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; runs after restic-backup@%i.service when enabled.
[Unit]
Description=Restic repository statistics (%i)
After=network-online.target restic-backup@%i.service
RequiresMountsFor=/srv
StartLimitIntervalSec=10
StartLimitBurst=2

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
TimeoutStartSec=2h
ExecStart=/usr/local/bin/restic-fleet stats --config-dir /srv/app/restic --instance %i
Restart=on-failure
RestartSec=3
IOSchedulingClass=idle

[Install]
WantedBy=restic-backup@%i.service
EOF

    _assert_file_eq "${CASE_DIR}/out_sys/restic-full-backup-monthly.service" <<'EOF'
# Managed by restic-fleet units (source: restic-custom.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Monthly Full Backup
After=network-online.target
RequiresMountsFor=/srv
StartLimitIntervalSec=10
StartLimitBurst=2

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
TimeoutStartSec=2h
ExecStart=/bin/true
Restart=on-failure
RestartSec=3
IOSchedulingClass=idle
EOF

    run cat "${CASE_DIR}/out_sys/restic-check@.service"
    assert_success
    assert_output --partial "Restart=on-failure"
    assert_output --partial "StartLimitIntervalSec=10"

    run cat "${CASE_DIR}/out_sys/restic-prune@.service"
    assert_success
    assert_output --partial "Restart=on-failure"

    run cat "${CASE_DIR}/out_sys/restic-copy@.service"
    assert_success
    assert_output --partial "Restart=on-failure"

    run cat "${CASE_DIR}/out_sys"/*.timer
    assert_success
    refute_output --partial "Restart="
    refute_output --partial "RestartSec="
    refute_output --partial "StartLimitBurst="
    refute_output --partial "StartLimitInterval"

    # Real-boundary render with system PATH (exercises real systemd-analyze verify when available)
    run --separate-stderr "${MANAGE_UNITS}" render \
        --config "${CASE_DIR}/retry_sys.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_sys_real"
    assert_success

    # 3. Enabled retry rendering on systemd-user with ConditionUser=!root, compound timespan, and infinity
    cat >"${CASE_DIR}/retry_user.conf" <<'EOF'
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SYSTEMD_RESTART="on-abnormal"
SYSTEMD_RESTART_SEC="1min 30s"
SYSTEMD_START_LIMIT_BURST="3"
SYSTEMD_START_LIMIT_INTERVAL_SEC="infinity"
SYSTEMD_SERVICE_EXTRA="IOSchedulingClass=idle"

restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/retry_user.conf" \
        --prefix "/home/alice/.local" \
        --output-dir "${CASE_DIR}/out_user"
    assert_success

    _assert_file_eq "${CASE_DIR}/out_user/restic-backup@.service" <<'EOF'
# Managed by restic-fleet units (source: restic-backup@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic backup (%i)
ConditionUser=!root
StartLimitIntervalSec=infinity
StartLimitBurst=3

[Service]
Type=oneshot
ExecStart=/home/alice/.local/bin/restic-fleet backup --config-dir /home/alice/.config/restic --instance %i
Restart=on-abnormal
RestartSec=1min 30s
IOSchedulingClass=idle
EOF

    # Zero values for RestartSec, StartLimitBurst, and StartLimitIntervalSec are accepted
    cat >"${CASE_DIR}/retry_zeros.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART="on-failure"
SYSTEMD_RESTART_SEC="0"
SYSTEMD_START_LIMIT_BURST="0"
SYSTEMD_START_LIMIT_INTERVAL_SEC="0"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/retry_zeros.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_zeros"
    assert_success

    run cat "${CASE_DIR}/out_zeros/restic-backup@.service"
    assert_success
    assert_output --partial "RestartSec=0"
    assert_output --partial "StartLimitBurst=0"
    assert_output --partial "StartLimitIntervalSec=0"

    # 4. systemd-219 dialect handling: rejects Type=oneshot Restart= retries, maps StartLimit* into [Service]
    cat >"${CASE_DIR}/s219_start_limit.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_TIMEOUT="2h"
SYSTEMD_RESTART="no"
SYSTEMD_START_LIMIT_BURST="2"
SYSTEMD_START_LIMIT_INTERVAL_SEC="10"
SYSTEMD_SERVICE_EXTRA="Nice=10"

restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-15 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_start_limit.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_219"
    assert_success

    _assert_file_eq "${CASE_DIR}/out_219/restic-backup@.service" <<'EOF'
# Managed by restic-fleet units (source: restic-backup@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic backup (%i)
After=network-online.target

[Service]
Type=oneshot
TimeoutSec=2h
ExecStart=/usr/local/bin/restic-fleet backup --config-dir /srv/app/restic --instance %i
Restart=no
StartLimitInterval=10
StartLimitBurst=2
Nice=10
EOF

    run cat "${CASE_DIR}/out_219"/*
    assert_success
    refute_output --partial "StartLimitIntervalSec="

    # Real-boundary systemd-219 hook verify passes systemd-analyze verify when present
    run --separate-stderr "${MANAGE_UNITS}" render \
        --config "${CASE_DIR}/s219_start_limit.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_219_real"
    assert_success

    # systemd-219 rejects Restart=on-failure on Type=oneshot
    cat >"${CASE_DIR}/s219_bad_restart.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART="on-failure"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_bad_restart.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure
    assert_stderr --partial "oneshot"

    # systemd-219 rejects SYSTEMD_RESTART_SEC
    cat >"${CASE_DIR}/s219_bad_rsec.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART_SEC="3"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_bad_rsec.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # systemd-219 rejects SYSTEMD_START_LIMIT_INTERVAL_SEC=infinity
    cat >"${CASE_DIR}/s219_bad_inf.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_START_LIMIT_INTERVAL_SEC="infinity"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/s219_bad_inf.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # systemd-219 rejects raw Restart=on-failure in SYSTEMD_SERVICE_EXTRA
    cat >"${CASE_DIR}/s219_raw_restart.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_SERVICE_EXTRA="Restart=on-failure"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_raw_restart.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # systemd-219 rejects raw StartLimitIntervalSec= in SYSTEMD_UNIT_EXTRA and StartLimitBurst= in SYSTEMD_UNIT_EXTRA
    cat >"${CASE_DIR}/s219_raw_sl_sec.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_UNIT_EXTRA="StartLimitIntervalSec=10"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_raw_sl_sec.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    cat >"${CASE_DIR}/s219_raw_sl_unit.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_UNIT_EXTRA="StartLimitBurst=2"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_raw_sl_unit.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # 5. Strict validation errors on systemd-system
    local _bad_val
    for _bad_val in always on-success yes bogus; do
        cat >"${CASE_DIR}/bad_restart_${_bad_val}.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART="${_bad_val}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_restart_${_bad_val}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # SYSTEMD_RESTART_SEC without active SYSTEMD_RESTART fails
    cat >"${CASE_DIR}/rsec_no_restart.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART_SEC="3"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/rsec_no_restart.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    cat >"${CASE_DIR}/rsec_restart_no.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART="no"
SYSTEMD_RESTART_SEC="3"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/rsec_restart_no.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # Invalid SYSTEMD_RESTART_SEC values (infinity, negative, bad unit, ns, leading space)
    local _i=0
    for _bad_val in "infinity" "-3" "3x" "100ns" "abc" " 3s"; do
        _i=$((_i + 1))
        cat >"${CASE_DIR}/bad_rsec_${_i}.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART="on-failure"
SYSTEMD_RESTART_SEC="${_bad_val}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_rsec_${_i}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # Invalid SYSTEMD_START_LIMIT_BURST values
    _i=0
    for _bad_val in "-1" "2.5" "2s" "abc"; do
        _i=$((_i + 1))
        cat >"${CASE_DIR}/bad_burst_${_i}.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_START_LIMIT_BURST="${_bad_val}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_burst_${_i}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # Invalid SYSTEMD_START_LIMIT_INTERVAL_SEC values
    _i=0
    for _bad_val in "-10" "10x" "100ns" "abc"; do
        _i=$((_i + 1))
        cat >"${CASE_DIR}/bad_interval_${_i}.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_START_LIMIT_INTERVAL_SEC="${_bad_val}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_interval_${_i}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # Duplicate directive conflict and misplaced StartLimitIntervalSec= in SYSTEMD_SERVICE_EXTRA
    cat >"${CASE_DIR}/dup_restart.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_RESTART="on-failure"
SYSTEMD_SERVICE_EXTRA="Restart=on-abort"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/dup_restart.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    cat >"${CASE_DIR}/dup_burst.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_START_LIMIT_BURST="2"
SYSTEMD_UNIT_EXTRA="StartLimitBurst=5"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/dup_burst.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    cat >"${CASE_DIR}/misplaced_sl.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_SERVICE_EXTRA="StartLimitIntervalSec=10"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/misplaced_sl.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # 6. dsl::reset clears all retry variables when switching manifests in one shell
    cat >"${CASE_DIR}/s219_clean.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _SUBCMD="render"
        _WORKDIR="$2"

        _CONFIG_PATH="$2/retry_sys.conf"
        _units::load_manifest

        _CONFIG_PATH="$2/s219_clean.conf"
        _units::load_manifest
        printf "r=%s|rs=%s|b=%s|i=%s\n" \
            "${SYSTEMD_RESTART}" "${SYSTEMD_RESTART_SEC}" \
            "${SYSTEMD_START_LIMIT_BURST}" "${SYSTEMD_START_LIMIT_INTERVAL_SEC}"
    ' _ "${MANAGE_UNITS}" "${CASE_DIR}"
    assert_success
    assert_output "r=|rs=|b=|i="
    refute_stderr
}

@test "manage-units: Verify cache isolation, precedence, escaping, and validation on systemd and launchd" {
    local _workdir="${CASE_DIR}/host"
    mkdir -p "${_workdir}"

    # 1. Disabled defaults emit zero RESTIC_CACHE_DIR or XDG_CACHE_HOME (golden parity)
    cat >"${CASE_DIR}/defaults_sys.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/defaults_sys.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_def_sys"
    assert_success
    run cat "${CASE_DIR}/out_def_sys"/*
    assert_success
    refute_output --partial "RESTIC_CACHE_DIR"
    refute_output --partial "XDG_CACHE_HOME"

    cat >"${CASE_DIR}/defaults_ld.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/defaults_ld.conf" \
        --prefix "/Users/alice/.local" \
        --output-dir "${CASE_DIR}/out_def_ld"
    assert_success
    run cat "${CASE_DIR}/out_def_ld/local.restic-backup-daily.srv-primary.plist"
    assert_success
    refute_output --partial "RESTIC_CACHE_DIR"
    refute_output --partial "XDG_CACHE_HOME"

    # 2. systemd-system user-env isolation, relative --workdir resolution, XDG_CACHE_HOME, and per-job --cache-dir
    cat >"${_workdir}/sys_cache.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_TIMEOUT="2h"
SCHED_CACHE_DIR="var/cache/restic"
SCHED_XDG_CACHE_HOME="./var/cache/xdg"
SCHED_ENVIRONMENT="CUSTOM_FLAG=ok"

restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup --schedule daily --instance srv-fast --calendar '*-*-* 03:00:00' --cache-dir fast/srv-fast
restic-fleet::job::check --schedule monthly --env primary --calendar '*-*-02 06:00:00'
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00'
restic-fleet::job::copy --schedule daily --target offsite --from primary --calendar '*-*-* 05:00:00'
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
restic-fleet::job::custom \
    --name restic-custom-hook \
    --calendar '*-*-17 06:00:00' \
    --command '/bin/true' \
    --description 'Custom Cache Hook' \
    --cache-dir=hook-cache/custom
EOF
    run --separate-stderr _run_manage render \
        --config "${_workdir}/sys_cache.conf" \
        --workdir "${_workdir}" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_sys_cache"
    assert_success

    _assert_file_eq "${CASE_DIR}/out_sys_cache/restic-backup@.service" <<EOF
# Managed by restic-fleet units (source: restic-backup@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Restic backup (%i)
After=network-online.target

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
Environment="XDG_CACHE_HOME=${_workdir}/var/cache/xdg"
Environment="RESTIC_CACHE_DIR=${_workdir}/var/cache/restic/root/%i"
Environment="CUSTOM_FLAG=ok"
TimeoutStartSec=2h
ExecStart=/usr/local/bin/restic-fleet backup --config-dir /srv/app/restic --instance %i
EOF

    _assert_file_eq "${CASE_DIR}/out_sys_cache/restic-stats@.service" <<EOF
# Managed by restic-fleet units (source: restic-stats@.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; runs after restic-backup@%i.service when enabled.
[Unit]
Description=Restic repository statistics (%i)
After=network-online.target restic-backup@%i.service

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
Environment="XDG_CACHE_HOME=${_workdir}/var/cache/xdg"
Environment="RESTIC_CACHE_DIR=${_workdir}/var/cache/restic/root/%i"
Environment="CUSTOM_FLAG=ok"
TimeoutStartSec=2h
ExecStart=/usr/local/bin/restic-fleet stats --config-dir /srv/app/restic --instance %i

[Install]
WantedBy=restic-backup@%i.service
EOF

    _assert_file_eq "${CASE_DIR}/out_sys_cache/restic-backup@srv-fast.service.d/10-restic-fleet.conf" <<EOF
[Service]
Environment="RESTIC_CACHE_DIR=${_workdir}/fast/srv-fast"
EOF

    _assert_file_eq "${CASE_DIR}/out_sys_cache/restic-stats@srv-fast.service.d/10-restic-fleet.conf" <<EOF
[Service]
Environment="RESTIC_CACHE_DIR=${_workdir}/fast/srv-fast"
EOF

    assert [ ! -e "${CASE_DIR}/out_sys_cache/restic-backup@srv-primary.service.d/10-restic-fleet.conf" ]

    run cat "${CASE_DIR}/out_sys_cache/restic-check@.service"
    assert_success
    assert_output --partial "Environment=\"RESTIC_CACHE_DIR=${_workdir}/var/cache/restic/root/%i\""

    run cat "${CASE_DIR}/out_sys_cache/restic-prune@.service"
    assert_success
    assert_output --partial "Environment=\"RESTIC_CACHE_DIR=${_workdir}/var/cache/restic/root/%i\""

    run cat "${CASE_DIR}/out_sys_cache/restic-copy@.service"
    assert_success
    assert_output --partial "Environment=\"RESTIC_CACHE_DIR=${_workdir}/var/cache/restic/root/%i\""

    _assert_file_eq "${CASE_DIR}/out_sys_cache/restic-full-backup-monthly.service" <<EOF
# Managed by restic-fleet units (source: restic-custom.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Monthly Full Backup
After=network-online.target

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
Environment="XDG_CACHE_HOME=${_workdir}/var/cache/xdg"
Environment="RESTIC_CACHE_DIR=${_workdir}/var/cache/restic/root/restic-full-backup-monthly"
Environment="CUSTOM_FLAG=ok"
TimeoutStartSec=2h
ExecStart=/bin/true
EOF

    _assert_file_eq "${CASE_DIR}/out_sys_cache/restic-custom-hook.service" <<EOF
# Managed by restic-fleet units (source: restic-custom.service.tmpl). Do not edit directly.
# Empty optional lines are omitted; ExecStart may include configured wrapper or flock prefixes.
[Unit]
Description=Custom Cache Hook
After=network-online.target

[Service]
Type=oneshot
RuntimeDirectory=restic-fleet
Environment="XDG_CACHE_HOME=${_workdir}/var/cache/xdg"
Environment="RESTIC_CACHE_DIR=${_workdir}/hook-cache/custom"
Environment="CUSTOM_FLAG=ok"
TimeoutStartSec=2h
ExecStart=/bin/true
EOF

    run cat "${CASE_DIR}/out_sys_cache"/*.timer
    assert_success
    refute_output --partial "RESTIC_CACHE_DIR"
    refute_output --partial "XDG_CACHE_HOME"

    # Real-boundary systemd-analyze verify with isolated cache units and drop-ins
    run --separate-stderr "${MANAGE_UNITS}" render \
        --config "${_workdir}/sys_cache.conf" \
        --workdir "${_workdir}" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_sys_cache_real"
    assert_success

    # 3. systemd-system User= auto-detection, SCHED_CACHE_USER override, isolation modes, and safe escaping
    cat >"${CASE_DIR}/sys_user_extra.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SYSTEMD_SERVICE_EXTRA="IOSchedulingClass=idle
User=alice"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/sys_user_extra.conf" \
        --output-dir "${CASE_DIR}/out_sys_uextra"
    assert_success
    run cat "${CASE_DIR}/out_sys_uextra/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/alice/%i"'

    cat >"${CASE_DIR}/sys_cache_user.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_USER="svc-backup"
SYSTEMD_SERVICE_EXTRA="User=alice"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/sys_cache_user.conf" \
        --output-dir "${CASE_DIR}/out_sys_cuser"
    assert_success
    run cat "${CASE_DIR}/out_sys_cuser/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/svc-backup/%i"'

    cat >"${CASE_DIR}/sys_mode_env.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_ISOLATION="env"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
restic-fleet::job::custom --name my-hook --calendar monthly --command '/bin/true'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/sys_mode_env.conf" \
        --output-dir "${CASE_DIR}/out_sys_env"
    assert_success
    run cat "${CASE_DIR}/out_sys_env/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/%i"'
    run cat "${CASE_DIR}/out_sys_env/my-hook.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/my-hook"'

    cat >"${CASE_DIR}/sys_mode_user.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_ISOLATION="user"
SCHED_CACHE_USER="alice"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
restic-fleet::job::custom --name my-hook --calendar monthly --command '/bin/true'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/sys_mode_user.conf" \
        --output-dir "${CASE_DIR}/out_sys_user"
    assert_success
    run cat "${CASE_DIR}/out_sys_user/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/alice"'
    run cat "${CASE_DIR}/out_sys_user/my-hook.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/alice"'

    cat >"${CASE_DIR}/sys_mode_none.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_ISOLATION="none"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/sys_mode_none.conf" \
        --output-dir "${CASE_DIR}/out_sys_none"
    assert_success
    run cat "${CASE_DIR}/out_sys_none/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet"'

    # Escaping of %, ", and \ in literal systemd cache paths (and real systemd-analyze verify)
    cat >"${CASE_DIR}/sys_escape.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR='/var/cache/50% "restic" \dir'
SCHED_XDG_CACHE_HOME='/var/cache/100% "xdg"'
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr "${MANAGE_UNITS}" render \
        --config "${CASE_DIR}/sys_escape.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_sys_esc"
    assert_success
    run cat "${CASE_DIR}/out_sys_esc/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/50%% \"restic\" \\dir/root/%i"'
    assert_output --partial 'Environment="XDG_CACHE_HOME=/var/cache/100%% \"xdg\""'

    # 4. systemd-user isolation (%u default, explicit SCHED_CACHE_USER, and env mode)
    cat >"${CASE_DIR}/user_cache.conf" <<'EOF'
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_XDG_CACHE_HOME="/home/alice/.cache/restic-xdg"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
restic-fleet::job::custom --name user-hook --calendar monthly --command '/bin/true'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/user_cache.conf" \
        --prefix "/home/alice/.local" \
        --output-dir "${CASE_DIR}/out_user_cache"
    assert_success
    run cat "${CASE_DIR}/out_user_cache/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/%u/%i"'
    assert_output --partial 'Environment="XDG_CACHE_HOME=/home/alice/.cache/restic-xdg"'
    run cat "${CASE_DIR}/out_user_cache/user-hook.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/%u/user-hook"'

    cat >"${CASE_DIR}/user_cache_explicit.conf" <<'EOF'
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_USER="alice"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/user_cache_explicit.conf" \
        --output-dir "${CASE_DIR}/out_user_exp"
    assert_success
    run cat "${CASE_DIR}/out_user_exp/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/restic-fleet/alice/%i"'

    # 5. systemd-219 isolation and CacheDirectory=/CacheDirectoryMode= legacy guards
    cat >"${CASE_DIR}/s219_cache.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_TIMEOUT="2h"
SCHED_CACHE_DIR="/volume1/cache/restic"
SYSTEMD_SERVICE_EXTRA="User=alice"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
restic-fleet::job::custom --name restic-full-backup-monthly --calendar '*-*-15 06:00:00' --command '/bin/true'
EOF
    run --separate-stderr "${MANAGE_UNITS}" render \
        --config "${CASE_DIR}/s219_cache.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out_s219_cache"
    assert_success
    run cat "${CASE_DIR}/out_s219_cache/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/volume1/cache/restic/alice/%i"'
    run cat "${CASE_DIR}/out_s219_cache/restic-full-backup-monthly.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/volume1/cache/restic/alice/restic-full-backup-monthly"'

    cat >"${CASE_DIR}/s219_bad_cachedir.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_SERVICE_EXTRA="CacheDirectory=restic-fleet"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_bad_cachedir.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure
    assert_stderr --partial "CacheDirectory"

    cat >"${CASE_DIR}/s219_bad_cachedirmode.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_SERVICE_EXTRA="CacheDirectoryMode=0700"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/s219_bad_cachedirmode.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # 6. launchd-daemon and launchd-agent isolated cache rendering, XML escaping, and plist parsing
    cat >"${_workdir}/ld_daemon_cache.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LABEL_PREFIX="local.restic"
LAUNCHD_DAEMON_USER="alice"
LAUNCHD_LOG_DIR="/opt/homebrew/var/log/restic"
LAUNCHD_PATH="/opt/homebrew/bin:/usr/bin:/bin"
SCHED_CACHE_DIR="cache/restic"
SCHED_XDG_CACHE_HOME="./cache/xdg"
SCHED_ENVIRONMENT="CUSTOM_FLAG=1"

restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
restic-fleet::job::backup --schedule daily --instance srv-fast --calendar 'Hour=4,Minute=15' --cache-dir fast/srv-fast
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00'
restic-fleet::job::copy --schedule daily --target offsite --from primary --calendar 'Hour=5,Minute=0'
restic-fleet::job::custom --name monthly-hook --calendar 'Day=1,Hour=5,Minute=30' --command '/bin/true'
EOF
    run --separate-stderr _run_manage render \
        --config "${_workdir}/ld_daemon_cache.conf" \
        --workdir "${_workdir}" \
        --prefix "/Users/alice/.local" \
        --output-dir "${CASE_DIR}/out_ld_daemon"
    assert_success

    local plist_summary=""
    local plist_item=""
    for plist_item in \
        "${CASE_DIR}/out_ld_daemon/local.restic-backup-daily.srv-primary.plist" \
        "${CASE_DIR}/out_ld_daemon/local.restic-backup-daily.srv-fast.plist" \
        "${CASE_DIR}/out_ld_daemon/local.restic-prune-weekly.primary.plist" \
        "${CASE_DIR}/out_ld_daemon/local.restic-copy-daily.offsite.plist" \
        "${CASE_DIR}/out_ld_daemon/local.restic.monthly-hook.plist"; do
        plist_summary+="$(mock_plist_to_json "${plist_item}" | jq -r '
            (.EnvironmentVariables // {}) as $env
            | [.Label, ($env.RESTIC_CACHE_DIR // ""), ($env.XDG_CACHE_HOME // ""),
               ($env.RESTIC_FLEET_LOG_DIR // ""), ($env.PATH // ""), ($env.CUSTOM_FLAG // "")]
            | join("|")
        ')"$'\n'
    done
    run --separate-stderr printf '%s' "${plist_summary}"
    assert_success
    refute_stderr
    local _tail="${_workdir}/cache/xdg|/opt/homebrew/var/log/restic|/opt/homebrew/bin:/usr/bin:/bin|1"
    assert_output - <<EOF
local.restic-backup-daily.srv-primary|${_workdir}/cache/restic/alice/srv-primary|${_tail}
local.restic-backup-daily.srv-fast|${_workdir}/fast/srv-fast|${_tail}
local.restic-prune-weekly.primary|${_workdir}/cache/restic/alice/primary|${_tail}
local.restic-copy-daily.offsite|${_workdir}/cache/restic/alice/offsite|${_tail}
local.restic.monthly-hook|${_workdir}/cache/restic/alice/monthly-hook|${_tail}
EOF

    # launchd-daemon without LAUNCHD_DAEMON_USER defaults user segment to root, and XML-escapes special chars
    cat >"${CASE_DIR}/ld_daemon_root_xml.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR='/var/cache/a&b<c>"d'\''e'
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld_daemon_root_xml.conf" \
        --output-dir "${CASE_DIR}/out_ld_root"
    assert_success
    _plist_env "${CASE_DIR}/out_ld_root/local.restic-backup-daily.srv-primary.plist" RESTIC_CACHE_DIR
    assert_success
    assert_output "/var/cache/a&b<c>\"d'e/root/srv-primary"
    refute_stderr

    # launchd-agent uses $USER (ignoring LAUNCHD_DAEMON_USER), supports SCHED_CACHE_USER and env/user/none modes
    cat >"${CASE_DIR}/ld_agent_cache.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
LAUNCHD_DAEMON_USER="bob"
SCHED_CACHE_DIR="/Users/alice/Library/Caches/restic-fleet"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage USER="alice" render \
        --config "${CASE_DIR}/ld_agent_cache.conf" \
        --output-dir "${CASE_DIR}/out_ld_agent"
    assert_success
    _plist_env "${CASE_DIR}/out_ld_agent/local.restic-backup-daily.home-primary.plist" RESTIC_CACHE_DIR
    assert_success
    assert_output "/Users/alice/Library/Caches/restic-fleet/alice/home-primary"
    refute_stderr

    cat >"${CASE_DIR}/ld_agent_modes.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
SCHED_CACHE_DIR="/Users/alice/Library/Caches/restic-fleet"
SCHED_CACHE_ISOLATION="user"
SCHED_CACHE_USER="custom_u"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage USER="alice" render \
        --config "${CASE_DIR}/ld_agent_modes.conf" \
        --output-dir "${CASE_DIR}/out_ld_agent_u"
    assert_success
    _plist_env "${CASE_DIR}/out_ld_agent_u/local.restic-backup-daily.home-primary.plist" RESTIC_CACHE_DIR
    assert_success
    assert_output "/Users/alice/Library/Caches/restic-fleet/custom_u"
    refute_stderr

    cat >"${CASE_DIR}/ld_agent_env_mode.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
SCHED_CACHE_DIR="/Users/alice/Library/Caches/restic-fleet"
SCHED_CACHE_ISOLATION="env"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage USER="alice" render \
        --config "${CASE_DIR}/ld_agent_env_mode.conf" \
        --output-dir "${CASE_DIR}/out_ld_agent_e"
    assert_success
    _plist_env "${CASE_DIR}/out_ld_agent_e/local.restic-backup-daily.home-primary.plist" RESTIC_CACHE_DIR
    assert_success
    assert_output "/Users/alice/Library/Caches/restic-fleet/home-primary"
    refute_stderr

    cat >"${CASE_DIR}/ld_agent_none_mode.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
SCHED_CACHE_DIR="/Users/alice/Library/Caches/restic-fleet"
SCHED_CACHE_ISOLATION="none"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage USER="alice" render \
        --config "${CASE_DIR}/ld_agent_none_mode.conf" \
        --output-dir "${CASE_DIR}/out_ld_agent_n"
    assert_success
    _plist_env "${CASE_DIR}/out_ld_agent_n/local.restic-backup-daily.home-primary.plist" RESTIC_CACHE_DIR
    assert_success
    assert_output "/Users/alice/Library/Caches/restic-fleet"
    refute_stderr

    # 7. Explicit SCHED_ENVIRONMENT precedence on both systemd and launchd (no duplicate keys)
    cat >"${CASE_DIR}/sys_env_override.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/derived"
SCHED_XDG_CACHE_HOME="/var/cache/derived-xdg"
SCHED_ENVIRONMENT="RESTIC_CACHE_DIR=/explicit/cache
XDG_CACHE_HOME=/explicit/xdg
EXTRA=1"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
restic-fleet::job::custom --name job-override-hook --calendar monthly --command '/bin/true' --cache-dir /job/override
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/sys_env_override.conf" \
        --output-dir "${CASE_DIR}/out_sys_ovr"
    assert_success
    run cat "${CASE_DIR}/out_sys_ovr/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/explicit/cache"'
    assert_output --partial 'Environment="XDG_CACHE_HOME=/explicit/xdg"'
    refute_output --partial "/var/cache/derived"
    assert_equal "$(grep -c 'RESTIC_CACHE_DIR=' "${CASE_DIR}/out_sys_ovr/restic-backup@.service")" "1"
    assert_equal "$(grep -c 'XDG_CACHE_HOME=' "${CASE_DIR}/out_sys_ovr/restic-backup@.service")" "1"

    run cat "${CASE_DIR}/out_sys_ovr/job-override-hook.service"
    assert_success
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/job/override"'
    assert_equal "$(grep -c 'RESTIC_CACHE_DIR=' "${CASE_DIR}/out_sys_ovr/job-override-hook.service")" "1"

    # Independent XDG_CACHE_HOME override leaves SCHED_CACHE_DIR intact
    cat >"${CASE_DIR}/sys_indep_override.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/derived"
SCHED_XDG_CACHE_HOME="/var/cache/derived-xdg"
SCHED_ENVIRONMENT="XDG_CACHE_HOME=/explicit/xdg"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/sys_indep_override.conf" \
        --output-dir "${CASE_DIR}/out_sys_indep"
    assert_success
    run cat "${CASE_DIR}/out_sys_indep/restic-backup@.service"
    assert_success
    assert_output --partial 'Environment="XDG_CACHE_HOME=/explicit/xdg"'
    assert_output --partial 'Environment="RESTIC_CACHE_DIR=/var/cache/derived/root/%i"'

    # launchd SCHED_ENVIRONMENT override and per-job --cache-dir precedence (strictly 1 XML key each)
    cat >"${CASE_DIR}/ld_env_override.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_DAEMON_USER="alice"
SCHED_CACHE_DIR="/var/cache/derived"
SCHED_XDG_CACHE_HOME="/var/cache/derived-xdg"
SCHED_ENVIRONMENT="RESTIC_CACHE_DIR=/explicit/cache
XDG_CACHE_HOME=/explicit/xdg"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
restic-fleet::job::backup --schedule daily --instance srv-job --calendar 'Hour=4,Minute=15' --cache-dir /job/override
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld_env_override.conf" \
        --output-dir "${CASE_DIR}/out_ld_ovr"
    assert_success
    local _ld_ovr_p1="${CASE_DIR}/out_ld_ovr/local.restic-backup-daily.srv-primary.plist"
    local _ld_ovr_p2="${CASE_DIR}/out_ld_ovr/local.restic-backup-daily.srv-job.plist"
    assert_equal "$(grep -c '<key>RESTIC_CACHE_DIR</key>' "${_ld_ovr_p1}")" "1"
    assert_equal "$(grep -c '<key>XDG_CACHE_HOME</key>' "${_ld_ovr_p1}")" "1"
    assert_equal "$(grep -c '<key>RESTIC_CACHE_DIR</key>' "${_ld_ovr_p2}")" "1"

    _plist_env "${_ld_ovr_p1}" RESTIC_CACHE_DIR XDG_CACHE_HOME
    assert_success
    assert_output "/explicit/cache|/explicit/xdg"
    refute_stderr

    _plist_env "${_ld_ovr_p2}" RESTIC_CACHE_DIR XDG_CACHE_HOME
    assert_success
    assert_output "/job/override|/explicit/xdg"
    refute_stderr

    # 8. Strict validation errors across systemd and launchd
    # SCHED_CACHE_ISOLATION without SCHED_CACHE_DIR
    local _be
    for _be in systemd-system launchd-daemon; do
        cat >"${CASE_DIR}/bad_iso_nodir_${_be}.conf" <<EOF
SCHED_BACKEND="${_be}"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_ISOLATION="env"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_iso_nodir_${_be}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # SCHED_CACHE_USER without SCHED_CACHE_DIR
    cat >"${CASE_DIR}/bad_user_nodir.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_USER="alice"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_user_nodir.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # SCHED_CACHE_USER with isolation=env or isolation=none
    local _mode
    for _mode in env none; do
        cat >"${CASE_DIR}/bad_user_mode_${_mode}.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_ISOLATION="${_mode}"
SCHED_CACHE_USER="alice"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_user_mode_${_mode}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # Invalid SCHED_CACHE_ISOLATION values
    local _bad_iso
    for _bad_iso in bogus env-user true false; do
        cat >"${CASE_DIR}/bad_iso_${_bad_iso}.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_ISOLATION="${_bad_iso}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_iso_${_bad_iso}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # Invalid SCHED_CACHE_USER values
    local _i=0 _bad_u
    for _bad_u in "../root" "alice/bob" "alice bob" "%u" "-bad" "."; do
        _i=$((_i + 1))
        cat >"${CASE_DIR}/bad_cuser_${_i}.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_USER="${_bad_u}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_cuser_${_i}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # Invalid SCHED_CACHE_DIR and SCHED_XDG_CACHE_HOME paths
    # shellcheck disable=SC2088
    local -a _bad_paths=(
        "   "
        " /var/cache/restic"
        "/var/cache/restic "
        "~/.cache/restic"
        "~alice/.cache/restic"
        "/"
        "."
        "./"
        ".."
        "../escape"
        "/var/cache/../etc"
        "/var/cache/./sub"
        "/var//cache"
        $'/var/cache/a\nExecStart=/bin/false'
        $'/var/cache/a\tb'
    )
    _i=0
    local _bp
    for _bp in "${_bad_paths[@]}"; do
        _i=$((_i + 1))
        {
            printf 'SCHED_BACKEND="systemd-system"\n'
            printf 'SCHED_CONFIG_DIR="/srv/app/restic"\n'
            printf 'SCHED_CACHE_DIR=%q\n' "${_bp}"
            printf 'restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily\n'
        } >"${CASE_DIR}/bad_cdir_${_i}.conf"
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_cdir_${_i}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure

        {
            printf 'SCHED_BACKEND="launchd-daemon"\n'
            printf 'SCHED_CONFIG_DIR="/srv/app/restic"\n'
            printf 'SCHED_XDG_CACHE_HOME=%q\n' "${_bp}"
            printf 'restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily\n'
        } >"${CASE_DIR}/bad_xdg_${_i}.conf"
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/bad_xdg_${_i}.conf" \
            --output-dir "${CASE_DIR}/out_bad"
        assert_failure
    done

    # Invalid per-job --cache-dir reports manifest file and line number
    cat >"${CASE_DIR}/bad_job_cdir.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --cache-dir "../escape"
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/bad_job_cdir.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure
    assert_stderr --partial "bad_job_cdir.conf:3:"

    # Invalid auto-derived users (SYSTEMD_SERVICE_EXTRA User= and LAUNCHD_DAEMON_USER) fail under user isolation
    cat >"${CASE_DIR}/bad_derived_sys_u.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SYSTEMD_SERVICE_EXTRA="User=../bad"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_derived_sys_u.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    cat >"${CASE_DIR}/bad_derived_ld_u.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_DAEMON_USER="../bad"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_derived_ld_u.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # Unsafe job ID fails under env isolation
    cat >"${CASE_DIR}/bad_job_id_cache.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
restic-fleet::job::backup --schedule daily --instance ../escape --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_job_id_cache.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure
    assert_stderr --partial "bad_job_id_cache.conf:4:"

    # Conflicting per-job --cache-dir across schedules for the same systemd instance fails
    cat >"${CASE_DIR}/conflict_cdir.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --cache-dir /var/cache/a
restic-fleet::job::backup --schedule weekly --instance srv-primary --calendar weekly --cache-dir /var/cache/b
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/conflict_cdir.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # Duplicate raw Environment= in SYSTEMD_SERVICE_EXTRA conflicts with SCHED_CACHE_DIR / SCHED_XDG_CACHE_HOME
    cat >"${CASE_DIR}/dup_extra_cdir.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SYSTEMD_SERVICE_EXTRA='Environment="RESTIC_CACHE_DIR=/raw/cache"'
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/dup_extra_cdir.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    cat >"${CASE_DIR}/dup_extra_xdg.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_XDG_CACHE_HOME="/var/cache/xdg"
SYSTEMD_SERVICE_EXTRA="Environment=XDG_CACHE_HOME=/raw/xdg"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/dup_extra_xdg.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # Duplicate <key>EnvironmentVariables</key> in LAUNCHD_EXTRA_XML fails when cache env is active
    cat >"${CASE_DIR}/dup_ld_envxml.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
LAUNCHD_EXTRA_XML="    <key>EnvironmentVariables</key>
    <dict/>"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/dup_ld_envxml.conf" --output-dir "${CASE_DIR}/out_bad"
    assert_failure

    # 9. dsl::reset clears all cache variables and per-job cache dirs across manifest loads in one shell
    cat >"${CASE_DIR}/reset_full.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_CACHE_DIR="/var/cache/restic-fleet"
SCHED_CACHE_ISOLATION="user-env"
SCHED_CACHE_USER="alice"
SCHED_XDG_CACHE_HOME="/var/cache/xdg"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --cache-dir /var/cache/job
EOF
    cat >"${CASE_DIR}/reset_clean_219.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 01:00:00'
EOF
    cat >"${CASE_DIR}/reset_clean_ld.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _SUBCMD="render"
        _WORKDIR="$2"

        _CONFIG_PATH="$2/reset_full.conf"
        _units::load_manifest

        _CONFIG_PATH="$2/reset_clean_219.conf"
        _units::load_manifest
        _units::render_all_to_stage "$2/stage_reset_219"
        printf "sys=%s|%s|%s|%s|%s|%s\n" \
            "${SCHED_CACHE_DIR}" "${SCHED_CACHE_ISOLATION}" "${SCHED_CACHE_USER}" \
            "${SCHED_XDG_CACHE_HOME}" "${_JOB_KV_CACHE_DIR[0]}" \
            "$(grep -cE "RESTIC_CACHE_DIR|XDG_CACHE_HOME" "$2/stage_reset_219/restic-backup@.service" || true)"

        _CONFIG_PATH="$2/reset_full.conf"
        _units::load_manifest

        _CONFIG_PATH="$2/reset_clean_ld.conf"
        _units::load_manifest
        _units::render_all_to_stage "$2/stage_reset_ld"
        printf "ld=%s|%s|%s|%s|%s|%s\n" \
            "${SCHED_CACHE_DIR}" "${SCHED_CACHE_ISOLATION}" "${SCHED_CACHE_USER}" \
            "${SCHED_XDG_CACHE_HOME}" "${_JOB_KV_CACHE_DIR[0]}" \
            "$(grep -cE "RESTIC_CACHE_DIR|XDG_CACHE_HOME" \
                "$2/stage_reset_ld/local.restic-backup-daily.home-primary.plist" || true)"
    ' _ "${MANAGE_UNITS}" "${CASE_DIR}"
    assert_success
    assert_output - <<'EOF'
sys=|||||0
ld=|||||0
EOF
    refute_stderr
}

@test "manage-units: Regression: install keeps active timers and stats services when pruning drop-ins" {
    local _unit_dir="${CASE_DIR}/units"

    # 1. Install manifest with per-instance timer, service, and stats drop-ins plus a concrete hook unit
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup \
    --schedule daily \
    --instance srv-secondary \
    --calendar '*-*-* 03:00:00' \
    --cache-dir /var/cache/restic-fleet/custom \
    --timeout 2h
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF

    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert [ -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" ]
    assert [ -e "${_unit_dir}/restic-backup@srv-secondary.service.d/10-restic-fleet.conf" ]
    assert [ -e "${_unit_dir}/restic-stats@srv-secondary.service.d/10-restic-fleet.conf" ]
    assert [ -e "${_unit_dir}/restic-full-backup-monthly.service" ]
    assert [ -e "${_unit_dir}/restic-full-backup-monthly.timer" ]

    # Seed a stale drop-in for the still-declared concrete hook service in the previous manifest
    mkdir -p "${_unit_dir}/restic-full-backup-monthly.service.d"
    printf '[Service]\nTimeoutStartSec=1h\n' >"${_unit_dir}/restic-full-backup-monthly.service.d/10-restic-fleet.conf"
    printf 'restic-full-backup-monthly.service.d/10-restic-fleet.conf\n' >>"${_unit_dir}/.restic-fleet.manifest"

    # 2. Keep srv-secondary and hook declared while aligning srv-secondary with template defaults
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '*-*-* 02:30:00'
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success

    assert [ ! -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d" ]
    assert [ ! -e "${_unit_dir}/restic-backup@srv-secondary.service.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-backup@srv-secondary.service.d" ]
    assert [ ! -e "${_unit_dir}/restic-stats@srv-secondary.service.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-stats@srv-secondary.service.d" ]
    assert [ ! -e "${_unit_dir}/restic-full-backup-monthly.service.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-full-backup-monthly.service.d" ]

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMCTL:[daemon-reload]"
    refute_output --partial "SYSTEMCTL:[disable][--now][restic-backup-daily@srv-secondary.timer]"
    refute_output --partial "SYSTEMCTL:[disable][--now][restic-backup@srv-secondary.service]"
    refute_output --partial "SYSTEMCTL:[disable][--now][restic-stats@srv-secondary.service]"
    refute_output --partial "SYSTEMCTL:[disable][--now][restic-full-backup-monthly.service]"
    refute_output --partial "SYSTEMCTL:[disable]"

    # 3. Re-install with drop-ins, then verify truly orphaned stats, backup, and hook units still run disable --now
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup \
    --schedule daily \
    --instance srv-secondary \
    --calendar '*-*-* 03:00:00' \
    --cache-dir /var/cache/restic-fleet/custom \
    --timeout 2h
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success

    # 3a. Disabling SCHED_STATS_ENABLED disables orphaned restic-stats@srv-secondary.service only
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
SCHED_STATS_ENABLED="false"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup \
    --schedule daily \
    --instance srv-secondary \
    --calendar '*-*-* 03:00:00' \
    --cache-dir /var/cache/restic-fleet/custom \
    --timeout 2h
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert [ ! -e "${_unit_dir}/restic-stats@.service" ]
    assert [ ! -e "${_unit_dir}/restic-stats@srv-secondary.service.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-stats@srv-secondary.service.d" ]
    assert [ -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" ]
    assert [ -e "${_unit_dir}/restic-backup@srv-secondary.service.d/10-restic-fleet.conf" ]

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-stats@srv-secondary.service]"
    assert_output --partial "SYSTEMCTL:[daemon-reload]"
    refute_output --partial "SYSTEMCTL:[disable][--now][restic-backup-daily@srv-secondary.timer]"
    refute_output --partial "SYSTEMCTL:[disable][--now][restic-backup@srv-secondary.service]"
    refute_output --partial "SYSTEMCTL:[disable][--now][restic-full-backup-monthly.service]"

    # 3b. Removing srv-secondary and hook disables all of their orphaned timers and services
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
SCHED_STATS_ENABLED="false"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
EOF
    : >"${CASE_LOG}"
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert [ ! -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-backup-daily@srv-secondary.timer.d" ]
    assert [ ! -e "${_unit_dir}/restic-backup@srv-secondary.service.d/10-restic-fleet.conf" ]
    assert [ ! -e "${_unit_dir}/restic-backup@srv-secondary.service.d" ]
    assert [ ! -e "${_unit_dir}/restic-full-backup-monthly.service" ]
    assert [ ! -e "${_unit_dir}/restic-full-backup-monthly.timer" ]

    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-backup-daily@srv-secondary.timer]"
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-backup@srv-secondary.service]"
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-full-backup-monthly.service]"
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-full-backup-monthly.timer]"
    assert_output --partial "SYSTEMCTL:[daemon-reload]"
    refute_output --partial "srv-primary"

    # 4. Uninstall still disables concrete hook .service units along with all declared timers and stats
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::custom \
    --name restic-full-backup-monthly \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true' \
    --description 'Monthly Full Backup'
EOF
    run --separate-stderr _run_manage install --config "${CASE_DIR}/fleet.conf"
    assert_success

    : >"${CASE_LOG}"
    run --separate-stderr _run_manage uninstall --config "${CASE_DIR}/fleet.conf"
    assert_success
    run cat "${CASE_LOG}"
    assert_success
    assert_output --partial \
        "SYSTEMCTL:[disable][--now][restic-backup-daily@srv-primary.timer][restic-full-backup-monthly.timer]"
    assert_output --partial "SYSTEMCTL:[disable][restic-stats@srv-primary.service]"
    assert_output --partial "SYSTEMCTL:[disable][--now][restic-full-backup-monthly.service]"
    assert_output --partial "SYSTEMCTL:[daemon-reload]"
    assert [ ! -e "${_unit_dir}/.restic-fleet.manifest" ]
    assert_equal "$(_list_rel_files "${_unit_dir}")" ""
}

@test "manage-units: Verify --prune-mode and --subset job flags are rejected with a clear DSL error" {
    cat >"${CASE_DIR}/bad-pmode.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --prune-mode forget
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad-pmode.conf" --output-dir "${CASE_DIR}/out-pmode"
    assert_failure
    assert_stderr --partial "bad-pmode.conf:3:"
    assert_stderr --partial "Unknown option '--prune-mode' in restic-fleet::job::backup."

    cat >"${CASE_DIR}/bad-pmode-eq.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0' --prune-mode=forget-prune
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad-pmode-eq.conf" --output-dir "${CASE_DIR}/out-pmode-eq"
    assert_failure
    assert_stderr --partial "bad-pmode-eq.conf:3:"
    assert_stderr --partial "Unknown option '--prune-mode=forget-prune' in restic-fleet::job::backup."

    cat >"${CASE_DIR}/bad-subset.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::check --schedule monthly --env primary --calendar monthly --subset 1G
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad-subset.conf" --output-dir "${CASE_DIR}/out-subset"
    assert_failure
    assert_stderr --partial "bad-subset.conf:3:"
    assert_stderr --partial "Unknown option '--subset' in restic-fleet::job::check."

    cat >"${CASE_DIR}/bad-subset-eq.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::check --schedule monthly --env primary --calendar 'Day=2,Hour=6,Minute=0' --subset=1G
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad-subset-eq.conf" --output-dir "${CASE_DIR}/out-subset-eq"
    assert_failure
    assert_stderr --partial "bad-subset-eq.conf:3:"
    assert_stderr --partial "Unknown option '--subset=1G' in restic-fleet::job::check."
}

@test "manage-units: Verify -- --prune-mode forget-prune renders into the backup ExecStart" {
    cat >"${CASE_DIR}/hoisted.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00' \
    -- --prune-mode forget-prune
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/hoisted.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out-hoisted"
    assert_success

    run cat "${CASE_DIR}/out-hoisted/restic-backup@.service"
    assert_success
    assert_output --partial \
        "ExecStart=/usr/local/bin/restic-fleet backup --config-dir /srv/app/restic --instance %i --prune-mode forget-prune"
    assert [ ! -e "${CASE_DIR}/out-hoisted/restic-backup@srv-primary.service.d" ]

    # Divergent backup passthrough renders a per-instance service drop-in
    cat >"${CASE_DIR}/divergent.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:30:00'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '*-*-* 03:00:00' \
    -- --prune-mode forget-prune
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/divergent.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out-divergent"
    assert_success

    run cat "${CASE_DIR}/out-divergent/restic-backup@.service"
    assert_success
    refute_output --partial -- "--prune-mode"

    _assert_file_eq "${CASE_DIR}/out-divergent/restic-backup@srv-secondary.service.d/10-restic-fleet.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/local/bin/restic-fleet backup --config-dir /srv/app/restic --instance %i --prune-mode forget-prune
EOF

    # launchd ProgramArguments also preserves -- passthrough for --prune-mode and --subset
    cat >"${CASE_DIR}/ld-pass.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_STATS_ENABLED="false"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0' \
    -- --prune-mode forget-prune
restic-fleet::job::check --schedule monthly --env primary --calendar 'Day=2,Hour=6,Minute=0' \
    -- --subset 1G
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld-pass.conf" \
        --prefix "/Users/alice/.local" \
        --output-dir "${CASE_DIR}/out-ld-pass"
    assert_success

    local _exp_b="/Users/alice/.local/bin/restic-fleet|backup|--config-dir|/srv/app/restic|--instance|srv-primary"
    _exp_b+="|--prune-mode|forget-prune"
    run --separate-stderr jq -r '(.ProgramArguments // []) | join("|")' \
        <<<"$(mock_plist_to_json "${CASE_DIR}/out-ld-pass/local.restic-backup-daily.srv-primary.plist")"
    assert_success
    assert_output "${_exp_b}"

    run --separate-stderr jq -r '(.ProgramArguments // []) | join("|")' \
        <<<"$(mock_plist_to_json "${CASE_DIR}/out-ld-pass/local.restic-check-monthly.primary.plist")"
    assert_success
    assert_output \
        "/Users/alice/.local/bin/restic-fleet|check|--env-file|/srv/app/restic/.env.restic.primary|--subset|1G"
}

@test "manage-units: Verify LAUNCHD_LOG_MAX_BYTES renders into the plist" {
    cat >"${CASE_DIR}/ld-log-limits.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_PATH="/opt/homebrew/bin:/usr/bin:/bin"
LAUNCHD_LOG_DIR="/opt/homebrew/var/log/restic"
LAUNCHD_LOG_MAX_BYTES="5242880"
LAUNCHD_LOG_MAX_GENERATIONS="3"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld-log-limits.conf" \
        --prefix "/Users/alice/.local" \
        --output-dir "${CASE_DIR}/out-ld-limits"
    assert_success
    refute_stderr

    local _plist="${CASE_DIR}/out-ld-limits/local.restic-backup-daily.srv-primary.plist"
    _assert_valid_plist "${_plist}"

    _plist_env "${_plist}" PATH RESTIC_FLEET_LOG_DIR RESTIC_FLEET_LOG_MAX_BYTES RESTIC_FLEET_LOG_MAX_GENERATIONS
    assert_success
    assert_output "/opt/homebrew/bin:/usr/bin:/bin|/opt/homebrew/var/log/restic|5242880|3"
    refute_stderr

    # Verify RESTIC_FLEET_LOG_MAX_BYTES and RESTIC_FLEET_LOG_MAX_GENERATIONS are emitted next to RESTIC_FLEET_LOG_DIR
    run cat "${_plist}"
    assert_success
    assert_output --partial "$(
        cat <<'EOF'
        <key>RESTIC_FLEET_LOG_DIR</key>
        <string>/opt/homebrew/var/log/restic</string>
        <key>RESTIC_FLEET_LOG_MAX_BYTES</key>
        <string>5242880</string>
        <key>RESTIC_FLEET_LOG_MAX_GENERATIONS</key>
        <string>3</string>
EOF
    )"

    # Single limit set alone renders only its key; zero values (0) are valid non-negative integers
    cat >"${CASE_DIR}/ld-bytes-only.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LOG_MAX_BYTES="1048576"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld-bytes-only.conf" \
        --output-dir "${CASE_DIR}/out-ld-bytes-only"
    assert_success
    refute_stderr
    local _bytes_plist="${CASE_DIR}/out-ld-bytes-only/local.restic-backup-daily.srv-primary.plist"
    _assert_valid_plist "${_bytes_plist}"
    _plist_env "${_bytes_plist}" RESTIC_FLEET_LOG_MAX_BYTES RESTIC_FLEET_LOG_MAX_GENERATIONS
    assert_success
    assert_output "1048576|"
    run cat "${_bytes_plist}"
    assert_success
    refute_output --partial "RESTIC_FLEET_LOG_MAX_GENERATIONS"

    cat >"${CASE_DIR}/ld-zero-limits.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
LAUNCHD_LOG_MAX_BYTES="0"
LAUNCHD_LOG_MAX_GENERATIONS="0"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld-zero-limits.conf" \
        --output-dir "${CASE_DIR}/out-ld-zeros"
    assert_success
    refute_stderr
    local _zero_plist="${CASE_DIR}/out-ld-zeros/local.restic-backup-daily.home-primary.plist"
    _assert_valid_plist "${_zero_plist}"
    _plist_env "${_zero_plist}" RESTIC_FLEET_LOG_MAX_BYTES RESTIC_FLEET_LOG_MAX_GENERATIONS
    assert_success
    assert_output "0|0"

    # SCHED_ENVIRONMENT overrides LAUNCHD_LOG_MAX_* without emitting duplicate plist keys
    cat >"${CASE_DIR}/ld-env-ovr.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LOG_DIR="/opt/homebrew/var/log/restic"
LAUNCHD_LOG_MAX_BYTES="5242880"
LAUNCHD_LOG_MAX_GENERATIONS="3"
SCHED_ENVIRONMENT="RESTIC_FLEET_LOG_MAX_BYTES=2097152"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld-env-ovr.conf" \
        --output-dir "${CASE_DIR}/out-ld-ovr"
    assert_success
    refute_stderr
    local _ovr_plist="${CASE_DIR}/out-ld-ovr/local.restic-backup-daily.srv-primary.plist"
    _assert_valid_plist "${_ovr_plist}"
    assert_equal "$(grep -c '<key>RESTIC_FLEET_LOG_MAX_BYTES</key>' "${_ovr_plist}")" "1"
    assert_equal "$(grep -c '<key>RESTIC_FLEET_LOG_MAX_GENERATIONS</key>' "${_ovr_plist}")" "1"
    _plist_env "${_ovr_plist}" RESTIC_FLEET_LOG_MAX_BYTES RESTIC_FLEET_LOG_MAX_GENERATIONS
    assert_success
    assert_output "2097152|3"

    # Duplicate <key>EnvironmentVariables</key> in LAUNCHD_EXTRA_XML is rejected when either limit is set
    local _var
    for _var in LAUNCHD_LOG_MAX_BYTES LAUNCHD_LOG_MAX_GENERATIONS; do
        cat >"${CASE_DIR}/dup_${_var}.conf" <<EOF
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
${_var}="10"
LAUNCHD_EXTRA_XML="    <key>EnvironmentVariables</key>
    <dict/>"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/dup_${_var}.conf" \
            --output-dir "${CASE_DIR}/out-dup"
        assert_failure
        assert_stderr --partial "Duplicate EnvironmentVariables"
    done

    # Non-negative integer validation rejects negative, unit-suffixed, decimal, whitespace, and multiline values
    local -a _bad_ints=("-1" "10M" "1.5" "abc" " 10" "10 " "   " $'10\n20')
    local _i=0 _bad
    for _bad in "${_bad_ints[@]}"; do
        _i=$((_i + 1))
        for _var in LAUNCHD_LOG_MAX_BYTES LAUNCHD_LOG_MAX_GENERATIONS; do
            {
                printf 'SCHED_BACKEND="launchd-daemon"\n'
                printf 'SCHED_CONFIG_DIR="/srv/app/restic"\n'
                printf '%s=%q\n' "${_var}" "${_bad}"
                printf 'restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily\n'
            } >"${CASE_DIR}/bad_${_var}_${_i}.conf"
            run --separate-stderr _run_manage render \
                --config "${CASE_DIR}/bad_${_var}_${_i}.conf" \
                --output-dir "${CASE_DIR}/out-bad"
            assert_failure
            assert_stderr --partial "non-negative integer"
        done
    done
}

@test "manage-units: Verify unset limits render no keys" {
    cat >"${CASE_DIR}/ld-unset-with-logdir.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LOG_DIR="/opt/homebrew/var/log/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld-unset-with-logdir.conf" \
        --output-dir "${CASE_DIR}/out-unset-logdir"
    assert_success
    refute_stderr
    run cat "${CASE_DIR}/out-unset-logdir/local.restic-backup-daily.srv-primary.plist"
    assert_success
    assert_output --partial "<key>RESTIC_FLEET_LOG_DIR</key>"
    refute_output --partial "RESTIC_FLEET_LOG_MAX_BYTES"
    refute_output --partial "RESTIC_FLEET_LOG_MAX_GENERATIONS"

    cat >"${CASE_DIR}/ld-unset-bare.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/Users/alice/.config/restic"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/ld-unset-bare.conf" \
        --output-dir "${CASE_DIR}/out-unset-bare"
    assert_success
    refute_stderr
    run cat "${CASE_DIR}/out-unset-bare/local.restic-backup-daily.home-primary.plist"
    assert_success
    refute_output --partial "<key>EnvironmentVariables</key>"
    refute_output --partial "RESTIC_FLEET_LOG_MAX_"

    # Verify dsl::reset clears LAUNCHD_LOG_MAX_BYTES and LAUNCHD_LOG_MAX_GENERATIONS across manifest loads
    cat >"${CASE_DIR}/ld-with-limits.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LOG_MAX_BYTES="5242880"
LAUNCHD_LOG_MAX_GENERATIONS="3"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        _SUBCMD="render"
        _WORKDIR="$2"

        _CONFIG_PATH="$2/ld-with-limits.conf"
        _units::load_manifest
        _units::render_all_to_stage "$2/stage_set"
        printf "set=%s|%s|%s\n" \
            "${LAUNCHD_LOG_MAX_BYTES}" "${LAUNCHD_LOG_MAX_GENERATIONS}" \
            "$(grep -c "RESTIC_FLEET_LOG_MAX_" "$2/stage_set/local.restic-backup-daily.srv-primary.plist" || true)"

        _CONFIG_PATH="$2/ld-unset-bare.conf"
        _units::load_manifest
        _units::render_all_to_stage "$2/stage_unset"
        printf "unset=%s|%s|%s\n" \
            "${LAUNCHD_LOG_MAX_BYTES}" "${LAUNCHD_LOG_MAX_GENERATIONS}" \
            "$(grep -c "RESTIC_FLEET_LOG_MAX_" "$2/stage_unset/local.restic-backup-daily.home-primary.plist" || true)"
    ' _ "${MANAGE_UNITS}" "${CASE_DIR}"
    assert_success
    assert_output - <<'EOF'
set=5242880|3|2
unset=||0
EOF
    refute_stderr
}

@test "manage-units: Verify systemd units never carry RESTIC_FLEET_LOG_MAX_*" {
    local _backend _cal
    for _backend in systemd-system systemd-user systemd-219; do
        _cal="daily"
        if [[ "${_backend}" == "systemd-219" ]]; then
            _cal="*-*-* 01:00:00"
        fi
        cat >"${CASE_DIR}/sys_${_backend}.conf" <<EOF
SCHED_BACKEND="${_backend}"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LOG_DIR="/opt/homebrew/var/log/restic"
LAUNCHD_LOG_MAX_BYTES="5242880"
LAUNCHD_LOG_MAX_GENERATIONS="3"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '${_cal}'
restic-fleet::job::backup --schedule daily --instance srv-secondary --calendar '${_cal}' --cache-dir /var/cache/custom
restic-fleet::job::check --schedule monthly --env primary --calendar '*-*-02 06:00:00'
restic-fleet::job::prune --schedule weekly --env primary --calendar 'Sun *-*-* 05:15:00'
restic-fleet::job::copy --schedule daily --target offsite --from primary --calendar '*-*-* 05:00:00'
restic-fleet::job::custom --name custom-hook --calendar '*-*-15 06:00:00' --command '/bin/true'
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/sys_${_backend}.conf" \
            --output-dir "${CASE_DIR}/out_${_backend}"
        assert_success
        refute_stderr

        run bash -c 'find "$1" -type f -exec cat {} +' _ "${CASE_DIR}/out_${_backend}"
        assert_success
        refute_output --partial "RESTIC_FLEET_LOG_MAX_BYTES"
        refute_output --partial "RESTIC_FLEET_LOG_MAX_GENERATIONS"
        refute_output --partial "LAUNCHD_LOG_MAX"
        refute_output --partial "RESTIC_FLEET_LOG_DIR"
    done
}

@test "manage-units: Verify _units::load_manifest rejects world-writable manifests, warns on group-writable, and allows 0644" {
    local _safe_dir="${CASE_DIR}/perm-safe"
    local _ww_dir="${CASE_DIR}/perm-ww"
    local _gw_dir="${CASE_DIR}/perm-gw"
    local _marker="${CASE_DIR}/manifest-evil.ran"
    mkdir -p "${_safe_dir}" "${_ww_dir}" "${_gw_dir}"
    chmod 0755 "${_safe_dir}"
    chmod 0777 "${_ww_dir}"
    chmod 0775 "${_gw_dir}"

    cat >"${_safe_dir}/.conf.restic-fleet" <<EOF
printf 'RAN\n' >"${_marker}"
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF

    # 1. World-writable manifest (0666) is rejected before sourcing
    rm -f "${_marker}"
    chmod 0666 "${_safe_dir}/.conf.restic-fleet"
    run --separate-stderr _run_manage render \
        --config "${_safe_dir}/.conf.restic-fleet" \
        --output-dir "${CASE_DIR}/out-ww-file"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_path_absent "${_marker}"

    # 2. Manifest inside a world-writable directory (0777) is rejected before sourcing
    cp "${_safe_dir}/.conf.restic-fleet" "${_ww_dir}/.conf.restic-fleet"
    chmod 0644 "${_ww_dir}/.conf.restic-fleet"
    rm -f "${_marker}"
    run --separate-stderr _run_manage render \
        --config "${_ww_dir}/.conf.restic-fleet" \
        --output-dir "${CASE_DIR}/out-ww-dir"
    assert_failure
    assert_stderr --partial "ERROR:"
    assert_path_absent "${_marker}"

    # 3. Group-writable manifest (0664) warns and succeeds
    rm -f "${_marker}"
    chmod 0664 "${_safe_dir}/.conf.restic-fleet"
    run --separate-stderr _run_manage render \
        --config "${_safe_dir}/.conf.restic-fleet" \
        --output-dir "${CASE_DIR}/out-gw-file"
    assert_success
    assert_stderr --partial "Warning:"
    assert [ -f "${_marker}" ]

    # 4. 0644 manifest in group-writable directory (0775) warns and succeeds
    cp "${_safe_dir}/.conf.restic-fleet" "${_gw_dir}/.conf.restic-fleet"
    chmod 0644 "${_gw_dir}/.conf.restic-fleet"
    rm -f "${_marker}"
    run --separate-stderr _run_manage render \
        --config "${_gw_dir}/.conf.restic-fleet" \
        --output-dir "${CASE_DIR}/out-gw-dir"
    assert_success
    assert_stderr --partial "Warning:"
    assert [ -f "${_marker}" ]

    # 5. 0644 manifest and symlink to 0644 manifest in 0755 dir pass silently
    chmod 0644 "${_safe_dir}/.conf.restic-fleet"
    ln -s "${_safe_dir}/.conf.restic-fleet" "${_safe_dir}/link.conf.restic-fleet"
    rm -f "${_marker}"
    run --separate-stderr _run_manage render \
        --config "${_safe_dir}/link.conf.restic-fleet" \
        --output-dir "${CASE_DIR}/out-ok"
    assert_success
    refute_stderr
    assert [ -f "${_marker}" ]
}

@test "manage-units: Regression: launchd rejects duplicate EnvironmentVariables across log dir, path, and service env" {
    local _assign _idx=0
    for _assign in \
        'LAUNCHD_LOG_DIR="/opt/homebrew/var/log/restic"' \
        'LAUNCHD_PATH="/opt/homebrew/bin:/usr/bin:/bin"' \
        'SCHED_ENVIRONMENT="CUSTOM_FLAG=1"'; do
        _idx=$((_idx + 1))
        cat >"${CASE_DIR}/dup_env_${_idx}.conf" <<EOF
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
${_assign}
LAUNCHD_EXTRA_XML="    <key>EnvironmentVariables</key>
    <dict>
        <key>EXTRA_ONLY</key>
        <string>1</string>
    </dict>"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/dup_env_${_idx}.conf" \
            --output-dir "${CASE_DIR}/out-dup-env-${_idx}"
        assert_failure
        assert_stderr --partial "Duplicate EnvironmentVariables"
    done

    # Custom EnvironmentVariables in LAUNCHD_EXTRA_XML still renders cleanly when no env-generating setting is active
    cat >"${CASE_DIR}/custom_only_env.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_EXTRA_XML="    <key>EnvironmentVariables</key>
    <dict>
        <key>EXTRA_ONLY</key>
        <string>1</string>
    </dict>"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar 'Hour=4,Minute=0'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/custom_only_env.conf" \
        --output-dir "${CASE_DIR}/out-custom-only-env"
    assert_success
    refute_stderr
    local _plist="${CASE_DIR}/out-custom-only-env/local.restic-backup-daily.srv-primary.plist"
    _assert_valid_plist "${_plist}"
    assert_equal "$(grep -c '<key>EnvironmentVariables</key>' "${_plist}")" "1"
}

@test "manage-units: Verify job::custom default description and flag guards" {
    # 1. Default systemd Description= when --description is omitted on restic-fleet::job::custom
    cat >"${CASE_DIR}/custom_default_desc.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::custom \
    --name restic-cold-backup \
    --calendar '*-*-16 06:00:00' \
    --command '/bin/true'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/custom_default_desc.conf" \
        --output-dir "${CASE_DIR}/out_custom_desc"
    assert_success
    run cat "${CASE_DIR}/out_custom_desc/restic-cold-backup.service"
    assert_success
    assert_output --partial "Description=Restic custom job (restic-cold-backup)"
    run cat "${CASE_DIR}/out_custom_desc/restic-cold-backup.timer"
    assert_success
    assert_output --partial "Description=Restic custom job (restic-cold-backup) timer"

    # 2. Flag compatibility matrix for restic-fleet::job::custom and non-custom jobs
    cat >"${CASE_DIR}/custom_bad_sched.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::custom --schedule monthly --name bad-job --calendar monthly --command '/bin/true'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/custom_bad_sched.conf" --output-dir "${CASE_DIR}/out_bad1"
    assert_failure
    assert_stderr --partial "--schedule is not valid for restic-fleet::job::custom."

    cat >"${CASE_DIR}/custom_bad_trail.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::custom --name bad-job --calendar monthly --command '/bin/true' -- --verbose
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/custom_bad_trail.conf" --output-dir "${CASE_DIR}/out_bad2"
    assert_failure
    assert_stderr --partial "Trailing '--' extra arguments are not valid for restic-fleet::job::custom."

    cat >"${CASE_DIR}/backup_bad_cmd.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --command '/bin/true'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/backup_bad_cmd.conf" --output-dir "${CASE_DIR}/out_bad3"
    assert_failure
    assert_stderr --partial "--command is only valid for restic-fleet::job::custom."

    # 3. Empty manifest diagnostic advertises supported job directives including custom
    cat >"${CASE_DIR}/empty_manifest.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/empty_manifest.conf" --output-dir "${CASE_DIR}/out_empty"
    assert_failure
    assert_stderr --partial "restic-fleet::job::{backup,check,prune,copy,custom}"
}

@test "manage-units: Regression: reject unsafe manifest entries during install and uninstall" {
    local _parent="${CASE_DIR}/manifest-parent"
    local _unit_dir="${_parent}/units"

    cat >"${CASE_DIR}/safe_manifest.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF

    local _dest_parent="${CASE_DIR}/manifest-dest${_parent}"
    local _dest_unit_dir="${CASE_DIR}/manifest-dest${_unit_dir}"
    local _dest_canary="${_dest_parent}/canary.service"
    mkdir -p "${_dest_unit_dir}"
    printf 'KEEP\n' >"${_dest_canary}"

    local _bad_rel
    for _bad_rel in "../canary.service" "${_dest_canary}" "sub/../../canary.service" "./canary.service"; do
        printf '%s\n' "${_bad_rel}" >"${_dest_unit_dir}/.restic-fleet.manifest"
        run --separate-stderr _run_manage install \
            --config "${CASE_DIR}/safe_manifest.conf" \
            --destdir "${CASE_DIR}/manifest-dest"
        assert_failure
        assert_stderr --partial "Unsafe manifest entry"
        assert [ -f "${_dest_canary}" ]
    done

    printf '../canary.service\n' >"${_dest_unit_dir}/.restic-fleet.manifest"
    run --separate-stderr _run_manage uninstall \
        --config "${CASE_DIR}/safe_manifest.conf" \
        --destdir "${CASE_DIR}/manifest-dest"
    assert_failure
    assert_stderr --partial "Unsafe manifest entry"
    assert [ -f "${_dest_canary}" ]
}

@test "manage-units: Regression: reject unsafe launchd label prefixes, --label values, and systemd custom --name values" {
    cat >"${CASE_DIR}/bad_ld_prefix_dotdot.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LABEL_PREFIX="../escape"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_ld_prefix_dotdot.conf" --output-dir "${CASE_DIR}/out_bad_ld1"
    assert_failure
    assert_stderr --partial "LAUNCHD_LABEL_PREFIX"

    cat >"${CASE_DIR}/bad_ld_prefix_slash.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
LAUNCHD_LABEL_PREFIX="com.example/escape"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_ld_prefix_slash.conf" --output-dir "${CASE_DIR}/out_bad_ld2"
    assert_failure
    assert_stderr --partial "LAUNCHD_LABEL_PREFIX"

    cat >"${CASE_DIR}/bad_ld_label.conf" <<'EOF'
SCHED_BACKEND="launchd-daemon"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily --label "../escape-lbl"
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_ld_label.conf" --output-dir "${CASE_DIR}/out_bad_ld3"
    assert_failure
    assert_stderr --partial "--label"

    cat >"${CASE_DIR}/bad_sd_custom_dotdot.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::custom --name "../escape" --calendar monthly --command "/bin/true"
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_sd_custom_dotdot.conf" --output-dir "${CASE_DIR}/out_bad_sd1"
    assert_failure
    assert_stderr --partial "--name"

    cat >"${CASE_DIR}/bad_sd_custom_slash.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::custom --name "sub/escape" --calendar monthly --command "/bin/true"
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/bad_sd_custom_slash.conf" --output-dir "${CASE_DIR}/out_bad_sd2"
    assert_failure
    assert_stderr --partial "--name"
}

@test "manage-units: Regression: normalize leading-zero SYSTEMD_219_JITTER_MIN and MAX in base 10" {
    cat >"${CASE_DIR}/jitter_octal_ok.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_219_JITTER_MIN="08"
SYSTEMD_219_JITTER_MAX="10"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/jitter_octal_ok.conf" --output-dir "${CASE_DIR}/out_jitter_ok"
    assert_success
    refute_stderr
    run cat "${CASE_DIR}/out_jitter_ok/restic-backup@.service"
    assert_output --partial "shuf -i 8-10"

    cat >"${CASE_DIR}/jitter_octal_bad.conf" <<'EOF'
SCHED_BACKEND="systemd-219"
SCHED_CONFIG_DIR="/srv/app/restic"
SYSTEMD_219_JITTER_MIN="09"
SYSTEMD_219_JITTER_MAX="08"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/jitter_octal_bad.conf" --output-dir "${CASE_DIR}/out_jitter_bad"
    assert_failure
    assert_stderr --partial "cannot exceed"
}

@test "manage-units: Regression: fail fast when systemd --prefix contains whitespace" {
    cat >"${CASE_DIR}/spaced_prefix.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar daily
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/spaced_prefix.conf" \
        --prefix "${CASE_DIR}/my prefix" \
        --output-dir "${CASE_DIR}/out_spaced_prefix"
    assert_failure
    assert_stderr --partial "whitespace"
}

@test "manage-units: Regression: fail with actionable error when HOME is unset for user-scoped backends" {
    cat >"${CASE_DIR}/sd_user_no_home.conf" <<'EOF'
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr env -u HOME -u XDG_CONFIG_HOME \
        "${BASH}" "${MANAGE_UNITS}" render \
        --config "${CASE_DIR}/sd_user_no_home.conf" \
        --workdir "${CASE_DIR}" \
        --prefix /usr/local \
        --output-dir "${CASE_DIR}/out_sd_no_home"
    assert_failure
    assert_stderr --partial "HOME (or SCHED_UNIT_DIR) must be set"
    refute_stderr --partial "unbound variable"

    cat >"${CASE_DIR}/ld_agent_no_home.conf" <<'EOF'
SCHED_BACKEND="launchd-agent"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr env -u HOME \
        "${BASH}" "${MANAGE_UNITS}" render \
        --config "${CASE_DIR}/ld_agent_no_home.conf" \
        --workdir "${CASE_DIR}" \
        --prefix /usr/local \
        --output-dir "${CASE_DIR}/out_ld_no_home"
    assert_failure
    assert_stderr --partial "HOME (or SCHED_UNIT_DIR) must be set"
    refute_stderr --partial "unbound variable"
}

@test "manage-units: Regression: fail fast with actionable error when readlink -f is unavailable" {
    local _no_readlink="${CASE_DIR}/no-readlink-bin"
    mkdir -p "${_no_readlink}"
    cat >"${_no_readlink}/readlink" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    chmod 0755 "${_no_readlink}/readlink"
    mock_install_uname "${_no_readlink}"

    run --separate-stderr env \
        -u RESTIC_FLEET_BIN_PATH \
        PATH="${_no_readlink}:${PATH}" \
        MOCK_UNAME_S="Linux" \
        RESTIC_FLEET_DSM_VERSION_FILE="${CASE_DIR}/no-dsm-version" \
        "${BASH}" "${MANAGE_UNITS}" --help
    assert_failure
    assert_stderr --partial "readlink -f"
}

@test "manage-units: Regression: standalone manage.sh runs bootstrap-platform before readlink -f path resolution" {
    local _init_bin="${CASE_DIR}/darwin-init-bin"
    local _gnu_bin="${CASE_DIR}/darwin-gnu-bin"
    local _mock_brew_bash="${CASE_DIR}/mock-brew-bash"
    local _real_dirname _real_readlink _real_cat
    _real_dirname="$(command -v dirname)"
    _real_readlink="$(command -v readlink)"
    _real_cat="$(command -v cat)"

    mock_install_uname "${_init_bin}"
    ln -s "${_real_dirname}" "${_init_bin}/dirname"
    ln -s "${_real_cat}" "${_init_bin}/cat"
    write_exec "${_init_bin}/readlink" <<EOF
#!${BASH}
exit 1
EOF

    mkdir -p "${_gnu_bin}"
    ln -s "${_real_readlink}" "${_gnu_bin}/readlink"

    write_exec "${_mock_brew_bash}" <<EOF
#!${BASH}
printf 'REEXEC_OK:%s\n' "\${_RESTIC_FLEET_REEXECED:-}"
EOF

    # Case 1: Darwin with Bash >= 4 resolves readlink -f from RESTIC_FLEET_BIN_PATH before path lookup
    run --separate-stderr env -u _RESTIC_FLEET_REEXECED \
        PATH="${_init_bin}" \
        RESTIC_FLEET_BIN_PATH="${_gnu_bin}" \
        MOCK_UNAME_S="Darwin" \
        RESTIC_FLEET_BASH_MAJOR_OVERRIDE="5" \
        "${BASH}" "${MANAGE_UNITS}" --help
    assert_success
    assert_output --partial "Usage:"
    refute_stderr

    # Case 2: Darwin with Bash < 4 re-execs under Homebrew bash before failing on stock readlink
    run --separate-stderr env -u _RESTIC_FLEET_REEXECED \
        PATH="${_init_bin}" \
        RESTIC_FLEET_BIN_PATH="" \
        MOCK_UNAME_S="Darwin" \
        RESTIC_FLEET_BASH_MAJOR_OVERRIDE="3" \
        RESTIC_FLEET_HOMEBREW_BASH="${_mock_brew_bash}" \
        "${BASH}" "${MANAGE_UNITS}" --help
    assert_success
    assert_output "REEXEC_OK:1"
    refute_stderr
}

@test "manage-units: Regression: --help succeeds without external cat in PATH" {
    local _min_bin="${CASE_DIR}/no-cat-bin"
    local _real_dirname _real_readlink
    _real_dirname="$(command -v dirname)"
    _real_readlink="$(command -v readlink)"

    mkdir -p "${_min_bin}"
    ln -s "${_real_dirname}" "${_min_bin}/dirname"
    ln -s "${_real_readlink}" "${_min_bin}/readlink"

    run --separate-stderr env PATH="${_min_bin}" "${BASH}" "${MANAGE_UNITS}" --help
    assert_success
    assert_output --partial "Usage: restic-fleet units <command> [options]"
    refute_stderr

    run --separate-stderr env PATH="${_min_bin}" "${BASH}" "${MANAGE_UNITS}" render --help
    assert_success
    assert_output --partial "Usage: restic-fleet units <command> [options]"
    refute_stderr
}

@test "manage-units: Verify default manifest auto-discovery follows --config > RESTIC_FLEET_CONFIG > XDG_CONFIG_HOME > HOME/.config" {
    local _empty_home="${CASE_DIR}/empty-home"
    local _fake_home="${CASE_DIR}/def-home"
    local _home_cfg="${_fake_home}/.config/restic-fleet"
    local _xdg_base="${CASE_DIR}/def-xdg"
    local _xdg_cfg="${_xdg_base}/restic-fleet"
    local _env_cfg="${CASE_DIR}/def-env"
    local _cli_cfg="${CASE_DIR}/def-cli"
    local _out="${CASE_DIR}/def-out"
    mkdir -p "${_empty_home}" "${_home_cfg}" "${_xdg_cfg}" "${_env_cfg}" "${_cli_cfg}"

    local _label _d
    for _pair in "home:${_home_cfg}" "xdg:${_xdg_cfg}" "env:${_env_cfg}" "cli:${_cli_cfg}"; do
        _label="${_pair%%:*}"
        _d="${_pair#*:}"
        cat >"${_d}/.conf.restic-fleet" <<EOF
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="${_d}"
restic-fleet::job::backup --schedule daily --instance "${_label}-primary" --calendar daily
EOF
        chmod 0644 "${_d}/.conf.restic-fleet"
    done

    # 1. No default manifest fails closed with actionable error
    run --separate-stderr env -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${_empty_home}" PATH="${MOCK_BIN}:${PATH}" MOCK_LOG="${CASE_LOG}" \
        "${MANAGE_UNITS}" render --output-dir "${_out}/none"
    assert_failure 1
    assert_stderr --partial ".conf.restic-fleet"

    # 2. HOME/.config/restic-fleet/.conf.restic-fleet auto-discovered
    run --separate-stderr env -u RESTIC_FLEET_CONFIG -u XDG_CONFIG_HOME \
        HOME="${_fake_home}" PATH="${MOCK_BIN}:${PATH}" MOCK_LOG="${CASE_LOG}" \
        "${MANAGE_UNITS}" render --output-dir "${_out}/user-cfg"
    assert_success
    run cat "${_out}/user-cfg/restic-backup@.service"
    assert_output --partial "--config-dir ${_home_cfg}"

    # 3. XDG_CONFIG_HOME overrides HOME/.config
    run --separate-stderr env -u RESTIC_FLEET_CONFIG \
        HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        PATH="${MOCK_BIN}:${PATH}" MOCK_LOG="${CASE_LOG}" \
        "${MANAGE_UNITS}" render --output-dir "${_out}/xdg"
    assert_success
    run cat "${_out}/xdg/restic-backup@.service"
    assert_output --partial "--config-dir ${_xdg_cfg}"

    # 4. RESTIC_FLEET_CONFIG overrides XDG_CONFIG_HOME
    run --separate-stderr env \
        HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        RESTIC_FLEET_CONFIG="${_env_cfg}/.conf.restic-fleet" \
        PATH="${MOCK_BIN}:${PATH}" MOCK_LOG="${CASE_LOG}" \
        "${MANAGE_UNITS}" render --output-dir "${_out}/env"
    assert_success
    run cat "${_out}/env/restic-backup@.service"
    assert_output --partial "--config-dir ${_env_cfg}"

    # 5. Explicit --config overrides RESTIC_FLEET_CONFIG
    run --separate-stderr env \
        HOME="${_fake_home}" XDG_CONFIG_HOME="${_xdg_base}" \
        RESTIC_FLEET_CONFIG="${_env_cfg}/.conf.restic-fleet" \
        PATH="${MOCK_BIN}:${PATH}" MOCK_LOG="${CASE_LOG}" \
        "${MANAGE_UNITS}" render --config "${_cli_cfg}/.conf.restic-fleet" --output-dir "${_out}/cli"
    assert_success
    run cat "${_out}/cli/restic-backup@.service"
    assert_output --partial "--config-dir ${_cli_cfg}"
}

@test "manage-units: Verify summaries, -q/-v precedence, and JSON output for render, install, check, and uninstall" {
    local _prefix="${CASE_DIR}/prefix"
    local _unit_dir="${CASE_DIR}/units"
    local _out="${CASE_DIR}/rendered"
    mkdir -p "${_prefix}/bin"
    write_exec "${_prefix}/bin/restic-fleet" <<EOF
#!${BASH}
exit 0
EOF

    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF

    # Help advertises -q, -v, and --output
    run --separate-stderr _run_manage --help
    assert_success
    assert_output --partial "-q, --quiet"
    assert_output --partial "-v, --verbose"
    assert_output --partial "--output <mode>"

    # Invalid --output modes fail cleanly
    run --separate-stderr _run_manage render --config "${CASE_DIR}/fleet.conf" --output-dir "${_out}" --output
    assert_failure
    assert_stderr --partial "--output requires a value (human or json)."
    run --separate-stderr _run_manage render --config "${CASE_DIR}/fleet.conf" --output-dir "${_out}" --output xml
    assert_failure
    assert_stderr --partial "Invalid --output mode (expected human or json): xml"

    # render: human summary, -q, -v, last-flag-wins, and JSON
    run --separate-stderr _run_manage render --config "${CASE_DIR}/fleet.conf" --output-dir "${_out}"
    assert_success
    assert_output "OK: rendered 3 unit(s) to ${_out} (systemd-user)."
    refute_stderr

    run --separate-stderr _run_manage -q render --config "${CASE_DIR}/fleet.conf" --output-dir "${_out}"
    assert_success
    refute_output
    refute_stderr

    run --separate-stderr _run_manage render -q -v --config "${CASE_DIR}/fleet.conf" --output-dir "${_out}"
    assert_success
    assert_output "OK: rendered 3 unit(s) to ${_out} (systemd-user)."
    assert_stderr --partial "[units]"

    run --separate-stderr _run_manage render -v -q --config "${CASE_DIR}/fleet.conf" --output-dir "${_out}"
    assert_success
    refute_output
    refute_stderr

    run --separate-stderr _run_manage render -v --output json --config "${CASE_DIR}/fleet.conf" --output-dir "${_out}"
    assert_success
    assert_stderr --partial "[units]"
    jq -e --arg out "${_out}" '
        .command == "render"
        and .ok == true
        and .backend == "systemd-user"
        and .output_dir == $out
        and .rendered == 3
        and (.files | length) == 3
    ' <<<"${output}" >/dev/null

    # install: first install, second no-op, orphan prune, DESTDIR, -q, and JSON
    run --separate-stderr _run_manage install -v --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    assert_output "OK: installed 3, removed 0, unchanged 0 unit(s) in ${_unit_dir} (systemd-user)."
    assert_stderr --partial "[units]"
    assert_stderr --partial "Reloading scheduler daemon"

    run --separate-stderr _run_manage install -v --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    assert_output "OK: up to date (0 installed, 0 removed, 3 unchanged) in ${_unit_dir} (systemd-user)."
    assert_stderr --partial "[units]"
    assert_stderr --partial "no unit changes"

    run --separate-stderr _run_manage install -q --output=json --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    refute_stderr
    jq -e '
        .command == "install"
        and .ok == true
        and .backend == "systemd-user"
        and .changed == false
        and .installed == 0
        and .removed == 0
        and .unchanged == 3
        and .manifest_updated == false
        and .reloaded == false
    ' <<<"${output}" >/dev/null

    # Add a custom job, install JSON, then remove it to test orphan removal counts
    cat >>"${CASE_DIR}/fleet.conf" <<'EOF'
restic-fleet::job::custom --name extra-hook --calendar weekly --command '/bin/true'
EOF
    run --separate-stderr _run_manage install --output=json --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    jq -e '.installed == 2 and .removed == 0 and .unchanged == 3 and .reloaded == true' <<<"${output}" >/dev/null

    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF
    run --separate-stderr _run_manage install --output=json --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    jq -e '
        .command == "install"
        and .changed == true
        and .installed == 0
        and .removed == 2
        and .unchanged == 3
        and .manifest_updated == true
        and .reloaded == true
        and (.removed_files | length) == 2
    ' <<<"${output}" >/dev/null

    local _stage="${CASE_DIR}/stage"
    run --separate-stderr _run_manage install \
        --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}" --destdir "${_stage}"
    assert_success
    assert_output --partial "[staged: ${_stage}]"

    # check: human, -v, -q, JSON pass, and JSON failure
    run --separate-stderr _run_manage check --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    assert_output "OK: 3 unit(s) and required binaries verified (systemd-user)."
    refute_stderr

    run --separate-stderr _run_manage check -v --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    assert_output "OK: 3 unit(s) and required binaries verified (systemd-user)."
    assert_stderr --partial "[units] Verified restic-backup-daily@.timer"
    assert_stderr --partial "[units] Verified restic-backup@.service"
    assert_stderr --partial "[units] Verified restic-stats@.service"

    run --separate-stderr _run_manage check -q --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    refute_output

    run --separate-stderr _run_manage --output=json check --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    jq -e '.command == "check" and .ok == true and .unit_count == 3 and (.errors | length) == 0' \
        <<<"${output}" >/dev/null

    rm -f "${_unit_dir}/restic-stats@.service"
    run --separate-stderr _run_manage check -v --output json --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_failure
    assert_stderr --partial "Missing installed unit"
    assert_stderr --partial "[units] Verified restic-backup-daily@.timer"
    assert_stderr --partial "[units] Verified restic-backup@.service"
    refute_stderr --partial "[units] Verified restic-stats@.service"
    jq -e '.command == "check" and .ok == false and (.errors | length) == 1' <<<"${output}" >/dev/null

    # uninstall: removes remaining 2 files + manifest, repeat reports 0 removed
    run --separate-stderr _run_manage uninstall --output json --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    jq -e '
        .command == "uninstall"
        and .ok == true
        and .removed == 2
        and .manifest_removed == true
        and .reloaded == true
        and (.removed_files | length) == 2
    ' <<<"${output}" >/dev/null

    run --separate-stderr _run_manage uninstall --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    assert_output "OK: removed 0 unit(s) from ${_unit_dir} (systemd-user)."

    run --separate-stderr _run_manage uninstall -q --config "${CASE_DIR}/fleet.conf" --prefix "${_prefix}"
    assert_success
    refute_output
}

@test "manage-units: Verify summaries, -q/-v, JSON escaping, and stdout isolation for enable, disable, and status" {
    local _unit_dir="${CASE_DIR}/units"
    local _stage="${CASE_DIR}/stage"
    cat >"${CASE_DIR}/fleet.conf" <<EOF
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF

    # enable / disable: human summary, -q silences stray systemctl stdout, JSON stays clean
    run --separate-stderr _run_manage enable --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert_output "OK: enabled 1 job(s) (systemd-user)."

    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="noisy enable output" \
        enable -q --config "${CASE_DIR}/fleet.conf"
    assert_success
    refute_output

    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="noisy enable output" \
        enable --output json -v --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert_stderr --partial "[units]"
    jq -e '.command == "enable" and .ok == true and .skipped == false and .jobs == 1' <<<"${output}" >/dev/null

    run --separate-stderr _run_manage disable --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert_output "OK: disabled 1 job(s) (systemd-user)."

    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="noisy disable output" \
        disable --output=json --config "${CASE_DIR}/fleet.conf"
    assert_success
    jq -e '.command == "disable" and .ok == true and .skipped == false and .jobs == 1' <<<"${output}" >/dev/null

    # status: native human output, -q silences, JSON escapes special chars and propagates exit code
    local _raw_status=$'NEXT "LEFT"\tUNIT\\PATH\nline2'
    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="${_raw_status}" \
        status --config "${CASE_DIR}/fleet.conf"
    assert_success
    assert_output --partial 'NEXT "LEFT"'

    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="${_raw_status}" \
        status -q --config "${CASE_DIR}/fleet.conf"
    assert_success
    refute_output

    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="${_raw_status}" \
        status --output json --config "${CASE_DIR}/fleet.conf"
    assert_success
    jq -e --arg exp "${_raw_status}" '
        .command == "status"
        and .ok == true
        and .skipped == false
        and .jobs == 1
        and .exit_code == 0
        and .output == $exp
    ' <<<"${output}" >/dev/null

    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="inactive" MOCK_SYSTEMCTL_EXIT=3 \
        status --output json --config "${CASE_DIR}/fleet.conf"
    assert_equal "${status}" 3
    jq -e '.command == "status" and .ok == false and .exit_code == 3 and .output == "inactive"' \
        <<<"${output}" >/dev/null

    # DESTDIR staging reports skipped=true in JSON and preserves human skip notice
    run --separate-stderr _run_manage enable --config "${CASE_DIR}/fleet.conf" --destdir "${_stage}"
    assert_success
    assert_output "Skipping live enable because --destdir is set (${_stage})."

    run --separate-stderr _run_manage status --output json --config "${CASE_DIR}/fleet.conf" --destdir "${_stage}"
    assert_success
    jq -e --arg d "${_stage}" '
        .command == "status"
        and .ok == true
        and .skipped == true
        and .reason == "destdir"
        and .destdir == $d
        and .output == ""
    ' <<<"${output}" >/dev/null
}

@test "manage-units: Verify exact literal JSON schemas and key sets for all 7 subcommands" {
    local _unit_dir="${CASE_DIR}/exact-units"
    local _out="${CASE_DIR}/exact-out"
    local _stage="${CASE_DIR}/exact-stage"
    local _prefix="${CASE_DIR}/exact-prefix"
    local _manifest="${_unit_dir}/.restic-fleet.manifest"
    mkdir -p "${_prefix}/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${_prefix}/bin/restic-fleet"
    chmod 0755 "${_prefix}/bin/restic-fleet"

    cat >"${CASE_DIR}/exact.conf" <<EOF
SCHED_BACKEND="systemd-user"
SCHED_CONFIG_DIR="/home/alice/.config/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance home-primary --calendar daily
EOF

    local _files='["restic-backup-daily@.timer","restic-backup@.service","restic-stats@.service"]'

    run --separate-stderr _run_manage render --output json --config "${CASE_DIR}/exact.conf" --output-dir "${_out}"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"render\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_unit_dir}\",\"output_dir\":\"${_out}\",\"rendered\":3,\"files\":${_files}}"

    run --separate-stderr _run_manage install --output json --config "${CASE_DIR}/exact.conf" --prefix "${_prefix}"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"install\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_unit_dir}\",\"manifest\":\"${_manifest}\",\"destdir\":\"\",\"changed\":true,\"installed\":3,\"removed\":0,\"unchanged\":0,\"manifest_updated\":true,\"reloaded\":true,\"installed_files\":${_files},\"removed_files\":[]}"

    run --separate-stderr _run_manage enable --output json --config "${CASE_DIR}/exact.conf"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"enable\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_unit_dir}\",\"skipped\":false,\"jobs\":1}"

    run --separate-stderr _run_manage enable --output json --config "${CASE_DIR}/exact.conf" --destdir "${_stage}"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"enable\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_stage}${_unit_dir}\",\"destdir\":\"${_stage}\",\"skipped\":true,\"reason\":\"destdir\",\"jobs\":1}"

    run --separate-stderr _run_manage disable --output json --config "${CASE_DIR}/exact.conf" --destdir "${_stage}"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"disable\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_stage}${_unit_dir}\",\"destdir\":\"${_stage}\",\"skipped\":true,\"reason\":\"destdir\",\"jobs\":1}"

    run --separate-stderr _run_manage disable --output json --config "${CASE_DIR}/exact.conf"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"disable\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_unit_dir}\",\"skipped\":false,\"jobs\":1}"

    run --separate-stderr _run_manage MOCK_SYSTEMCTL_STDOUT="active" status --output json --config "${CASE_DIR}/exact.conf"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"status\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_unit_dir}\",\"skipped\":false,\"jobs\":1,\"exit_code\":0,\"output\":\"active\"}"

    run --separate-stderr _run_manage status --output json --config "${CASE_DIR}/exact.conf" --destdir "${_stage}"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"status\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_stage}${_unit_dir}\",\"destdir\":\"${_stage}\",\"skipped\":true,\"reason\":\"destdir\",\"jobs\":1,\"output\":\"\"}"

    run --separate-stderr _run_manage check --output json --config "${CASE_DIR}/exact.conf" --prefix "${_prefix}"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"check\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_unit_dir}\",\"manifest\":\"${_manifest}\",\"unit_count\":3,\"errors\":[]}"

    run --separate-stderr _run_manage uninstall --output json --config "${CASE_DIR}/exact.conf" --prefix "${_prefix}"
    assert_success
    assert_equal "${output}" \
        "{\"command\":\"uninstall\",\"ok\":true,\"backend\":\"systemd-user\",\"unit_dir\":\"${_unit_dir}\",\"manifest\":\"${_manifest}\",\"destdir\":\"\",\"removed\":3,\"manifest_removed\":true,\"reloaded\":true,\"removed_files\":${_files}}"
}

@test "manage-units: Verify DSL options and SCHED_ENVIRONMENT reject CR and LF characters" {
    # 1. Single-line DSL option containing newline or carriage return is rejected
    cat >"${CASE_DIR}/dsl-nl.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::custom \
    --name job-nl \
    --calendar '*-*-* 02:00:00' \
    --command '/bin/true' \
    --description $'Good\nExecStart=/bin/evil'
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/dsl-nl.conf" --output-dir "${CASE_DIR}/out-nl"
    assert_failure
    assert_stderr --partial "ERROR:"

    cat >"${CASE_DIR}/dsl-cr.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::custom \
    --name job-cr \
    --calendar '*-*-* 02:00:00' \
    --command '/bin/true' \
    --description $'Good\rExecStart=/bin/evil'
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/dsl-cr.conf" --output-dir "${CASE_DIR}/out-cr"
    assert_failure
    assert_stderr --partial "ERROR:"

    cat >"${CASE_DIR}/dsl-extra-cr.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup \
    --schedule daily \
    --instance srv-primary \
    --calendar '*-*-* 02:00:00' \
    -- $'--tag=ok\rbad'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/dsl-extra-cr.conf" --output-dir "${CASE_DIR}/out-extra-cr"
    assert_failure
    assert_stderr --partial "ERROR:"

    # 2. SCHED_ENVIRONMENT entry containing CR is rejected
    cat >"${CASE_DIR}/env-cr.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_ENVIRONMENT=$'FOO=bar\rbaz'
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:00:00'
EOF
    run --separate-stderr _run_manage render --config "${CASE_DIR}/env-cr.conf" --output-dir "${CASE_DIR}/out-env-cr"
    assert_failure
    assert_stderr --partial "ERROR:"
}

@test "manage-units: Verify RESTIC_FLEET_COPY_FROM_ENV_FILE and literal ExecStart paths escape % while preserving %i and %u" {
    cat >"${CASE_DIR}/pct.conf" <<'EOF'
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/100%/restic"
SCHED_STATS_ENABLED="false"
SCHED_ENVIRONMENT="KEEP_SPEC=%u-%i"
restic-fleet::job::copy \
    --schedule daily \
    --target offsite \
    --from primary \
    --calendar '*-*-* 02:00:00'
EOF
    run --separate-stderr _run_manage render \
        --config "${CASE_DIR}/pct.conf" \
        --prefix "/usr/local" \
        --output-dir "${CASE_DIR}/out-pct"
    assert_success

    run cat "${CASE_DIR}/out-pct/restic-copy@offsite.service.d/10-restic-fleet.conf"
    assert_output --partial 'Environment="RESTIC_FLEET_COPY_FROM_ENV_FILE=/srv/100%%/restic/.env.restic.primary"'

    run cat "${CASE_DIR}/out-pct/restic-copy@.service"
    assert_output --partial 'Environment="KEEP_SPEC=%u-%i"'
    assert_output --partial '--env-file /srv/100%%/restic/.env.restic.%i'
}

@test "manage-units: Verify RuntimeDirectory=restic-fleet is emitted only on systemd-system units" {
    local _be
    for _be in systemd-system systemd-user systemd-219; do
        cat >"${CASE_DIR}/rt-${_be}.conf" <<EOF
SCHED_BACKEND="${_be}"
SCHED_CONFIG_DIR="/srv/app/restic"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:00:00'
EOF
        run --separate-stderr _run_manage render \
            --config "${CASE_DIR}/rt-${_be}.conf" \
            --prefix "/usr/local" \
            --output-dir "${CASE_DIR}/out-rt-${_be}"
        assert_success
        run cat "${CASE_DIR}/out-rt-${_be}/restic-backup@.service"
        if [[ "${_be}" == "systemd-system" ]]; then
            assert_output --partial "RuntimeDirectory=restic-fleet"
        else
            refute_output --partial "RuntimeDirectory=restic-fleet"
        fi
    done
}

@test "manage-units: Verify check rejects unsafe manifest entries matching install and uninstall" {
    local _prefix="${CASE_DIR}/prefix-sec20"
    local _unit_dir="${CASE_DIR}/units-sec20"
    mkdir -p "${_prefix}/bin" "${_unit_dir}"
    write_exec "${_prefix}/bin/restic-fleet" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

    cat >"${CASE_DIR}/sec20.conf" <<EOF
SCHED_BACKEND="systemd-system"
SCHED_CONFIG_DIR="/srv/app/restic"
SCHED_UNIT_DIR="${_unit_dir}"
restic-fleet::job::backup --schedule daily --instance srv-primary --calendar '*-*-* 02:00:00'
EOF
    run --separate-stderr _run_manage install --config "${CASE_DIR}/sec20.conf" --prefix "${_prefix}"
    assert_success

    printf '../escape.service\n' >>"${_unit_dir}/.restic-fleet.manifest"
    run --separate-stderr _run_manage check --config "${CASE_DIR}/sec20.conf" --prefix "${_prefix}"
    assert_failure
    assert_stderr --partial "Unsafe manifest entry"
}
