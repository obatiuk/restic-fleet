# Fish completion for restic-fleet.
# Never sources, evaluates, or executes any configuration or extension files.

# Locate the token index of the top-level subcommand, skipping leading verbosity flags.
function __restic_fleet_cmd_index
    set -l tokens (commandline -opc)
    set -l n (count $tokens)
    set -l i 2
    while test $i -le $n
        switch "$tokens[$i]"
            case -q --quiet -v --verbose
                set i (math $i + 1)
            case '*'
                echo $i
                return 0
        end
    end
    return 1
end

function __restic_fleet_needs_cmd
    not __restic_fleet_cmd_index >/dev/null
end

function __restic_fleet_in_cmd --argument-names target
    set -l tokens (commandline -opc)
    set -l idx (__restic_fleet_cmd_index); or return 1
    test "$tokens[$idx]" = "$target"
end

function __restic_fleet_in_help_topic
    set -l tokens (commandline -opc)
    set -l idx (__restic_fleet_cmd_index); or return 1
    test "$tokens[$idx]" = help; or return 1
    test (count $tokens) -eq $idx
end

function __restic_fleet_exec_after_dashdash
    set -l tokens (commandline -opc)
    set -l idx (__restic_fleet_cmd_index); or return 1
    test "$tokens[$idx]" = exec; or return 1
    set -l n (count $tokens)
    set -l i (math $idx + 1)
    while test $i -le $n
        if test "$tokens[$i]" = --
            return 0
        end
        set i (math $i + 1)
    end
    return 1
end

function __restic_fleet_complete_exec_cmd
    set -l tokens (commandline -opc)
    set -l current (commandline -ct)
    set -l idx (__restic_fleet_cmd_index); or return 1
    set -l n (count $tokens)
    set -l i (math $idx + 1)
    while test $i -le $n
        if test "$tokens[$i]" = --
            set -l start (math $i + 1)
            set -l line ""
            if test $start -le $n
                set line (string join ' ' -- (string escape -- $tokens[$start..-1]))' '
            end
            complete -C "$line$current"
            return 0
        end
        set i (math $i + 1)
    end
    return 1
end

function __restic_fleet_units_needs_sub
    set -l tokens (commandline -opc)
    set -l idx (__restic_fleet_cmd_index); or return 1
    test "$tokens[$idx]" = units; or return 1
    set -l n (count $tokens)
    set -l i (math $idx + 1)
    while test $i -le $n
        switch "$tokens[$i]"
            case render install uninstall enable disable status check
                return 1
            case --config --workdir --prefix --destdir --output-dir --output
                set -l next_i (math $i + 1)
                if test $next_i -le $n; and test "$tokens[$next_i]" = =
                    set i (math $i + 2)
                else
                    set i $next_i
                end
        end
        set i (math $i + 1)
    end
    return 0
end

# Locate installed extensions directory without executing any extension files.
function __restic_fleet_ext_dir
    if set -q EXT_DIR; and test -n "$EXT_DIR"; and test -d "$EXT_DIR"
        printf '%s\n' "$EXT_DIR"
        return 0
    end
    if set -q RESTIC_FLEET_LIB_DIR; and test -n "$RESTIC_FLEET_LIB_DIR"; and test -d "$RESTIC_FLEET_LIB_DIR/extensions"
        printf '%s\n' "$RESTIC_FLEET_LIB_DIR/extensions"
        return 0
    end
    set -l tokens (commandline -opc)
    set -l bin restic-fleet
    if test (count $tokens) -ge 1; and test -n "$tokens[1]"
        set bin "$tokens[1]"
    end
    set -l resolved ""
    if string match -q '*/*' -- "$bin"
        test -f "$bin"; and set resolved "$bin"
    else
        set resolved (command -s -- "$bin" 2>/dev/null)
    end
    if test -n "$resolved"
        if command -q readlink
            set -l real (readlink -f -- "$resolved" 2>/dev/null)
            test -n "$real"; and set resolved "$real"
        end
        set -l bin_dir (string replace -r '/[^/]+$' '' -- "$resolved")
        if test "$bin_dir" = "$resolved"
            set bin_dir .
        else if test -z "$bin_dir"
            set bin_dir /
        end
        if test -d "$bin_dir/../lib/restic-fleet/extensions"
            printf '%s\n' "$bin_dir/../lib/restic-fleet/extensions"
            return 0
        end
        if test -d "$bin_dir/../lib/extensions"
            printf '%s\n' "$bin_dir/../lib/extensions"
            return 0
        end
    end
    return 1
end

# Print installed extension names using glob and string manipulation only.
function __restic_fleet_list_extensions
    set -l ext_dir (__restic_fleet_ext_dir); or return 0
    for path in "$ext_dir"/*.sh
        test -f "$path"; and test -r "$path"; or continue
        set -l name (string replace -r '^.*/' '' -- "$path")
        set name (string replace -r '\.sh$' '' -- "$name")
        string match -qr '^[a-z0-9][a-z0-9_-]*$' -- "$name"; or continue
        printf '%s\n' "$name"
    end
end

function __restic_fleet_disable_ext_choices
    printf 'all\n'
    __restic_fleet_list_extensions
end

function __restic_fleet_help_topics
    printf '%s\n' backup check copy doctor exec prune stats units
    __restic_fleet_list_extensions
end

# Resolve config directory from prior CLI args, RESTIC_FLEET_CONFIG_DIR, XDG/HOME, or /etc.
function __restic_fleet_config_dir
    set -l tokens (commandline -opc)
    set -l n (count $tokens)
    set -l dir ""
    set -l start 2
    set -l idx (__restic_fleet_cmd_index); and set start (math $idx + 1)
    set -l i $start
    while test $i -le $n
        set -l w "$tokens[$i]"
        if test "$w" = --
            break
        else if test "$w" = --config-dir
            set -l next_i (math $i + 1)
            set -l val_i (math $i + 2)
            if test $next_i -le $n
                if test "$tokens[$next_i]" = =; and test $val_i -le $n
                    set dir "$tokens[$val_i]"
                    set i $val_i
                else
                    set dir "$tokens[$next_i]"
                    set i $next_i
                end
            end
        else if string match -q '--config-dir=*' -- "$w"
            set dir (string sub -s 14 -- "$w")
        end
        set i (math $i + 1)
    end
    if test -n "$dir"
        if string match -q '~/*' -- "$dir"; and set -q HOME; and test -n "$HOME"
            set dir "$HOME/"(string sub -s 3 -- "$dir")
        end
        test -d "$dir"; and printf '%s\n' "$dir"; and return 0
        return 1
    end
    if set -q RESTIC_FLEET_CONFIG_DIR; and test -n "$RESTIC_FLEET_CONFIG_DIR"
        test -d "$RESTIC_FLEET_CONFIG_DIR"; and printf '%s\n' "$RESTIC_FLEET_CONFIG_DIR"; and return 0
        return 1
    end
    set -l user_base ""
    if set -q XDG_CONFIG_HOME; and test -n "$XDG_CONFIG_HOME"
        set user_base "$XDG_CONFIG_HOME/restic-fleet"
    else if set -q HOME; and test -n "$HOME"
        set user_base "$HOME/.config/restic-fleet"
    end
    for candidate in "$user_base" /etc/restic-fleet
        if test -n "$candidate"; and test -d "$candidate"
            printf '%s\n' "$candidate"
            return 0
        end
    end
    return 1
end

# Print discovered env, conf, or <conf>-<env> names without reading or executing files.
function __restic_fleet_list_configs --argument-names kind
    set -l cfg_dir (__restic_fleet_config_dir); or return 0
    set -l envs
    set -l confs
    if test "$kind" = env; or test "$kind" = instance
        for path in "$cfg_dir"/.env.restic.*
            test -f "$path"; or continue
            set -l base (string replace -r '^.*/' '' -- "$path")
            set -l name (string sub -s 13 -- "$base")
            test -n "$name"; or continue
            if test "$name" = .; or test "$name" = ..
                continue
            end
            string match -q '*/*' -- "$name"; and continue
            string match -q '*.example' -- "$name"; and continue
            set envs $envs "$name"
        end
    end
    if test "$kind" = conf; or test "$kind" = instance
        for path in "$cfg_dir"/.conf.backup.*
            test -f "$path"; or continue
            set -l base (string replace -r '^.*/' '' -- "$path")
            set -l name (string sub -s 14 -- "$base")
            test -n "$name"; or continue
            if test "$name" = .; or test "$name" = ..
                continue
            end
            string match -q '*/*' -- "$name"; and continue
            string match -q '*.example' -- "$name"; and continue
            set confs $confs "$name"
        end
    end
    switch "$kind"
        case env
            for e in $envs
                printf '%s\n' "$e"
            end
        case conf
            for c in $confs
                printf '%s\n' "$c"
            end
        case instance
            for c in $confs
                for e in $envs
                    printf '%s-%s\n' "$c" "$e"
                end
            end
    end
end

# Disable default file completion globally; opt in explicitly per option below.
complete -c restic-fleet -f

# Global options
complete -c restic-fleet -n __restic_fleet_needs_cmd -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n __restic_fleet_needs_cmd -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n __restic_fleet_needs_cmd -s V -l version -d 'Show version information'
complete -c restic-fleet -n __restic_fleet_needs_cmd -s h -l help -d 'Show help information'

# Top-level commands
complete -c restic-fleet -n __restic_fleet_needs_cmd -a backup -d 'Run a backup job'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a check -d 'Verify repository integrity'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a copy -d 'Copy snapshots between repositories'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a doctor -d 'Run read-only environment diagnostics'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a exec -d 'Run restic with a loaded environment'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a help -d 'Show help for a command or extension'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a prune -d 'Forget and prune repository snapshots'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a stats -d 'Show repository statistics'
complete -c restic-fleet -n __restic_fleet_needs_cmd -a units -d 'Render or manage scheduler units'

# help
complete -c restic-fleet -n __restic_fleet_in_help_topic -a '(__restic_fleet_help_topics)'

# backup
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l env-file -r -F -d 'Path to restic environment file'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l conf-file -r -F -d 'Path to backup configuration file'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l config-dir -r -f \
    -a '(__fish_complete_directories)' -d 'Configuration directory'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l instance -r -f \
    -a '(__restic_fleet_list_configs instance)' -d 'Backup instance (<conf>-<env>)'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l backup-conf-name -r -f \
    -a '(__restic_fleet_list_configs conf)' -d 'Backup configuration name'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l prune-mode -r -f \
    -a 'forget forget-prune none' -d 'Post-backup retention mode'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l with-stats -d 'Collect repository statistics'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l disable-extension -r -f \
    -a '(__restic_fleet_disable_ext_choices)' -d 'Disable extension or all'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -l restic-verbose -r -f \
    -a '1 2' -d 'Restic verbosity level'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -s n -l dry-run -d 'Simulate backup without writing'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd backup' -s h -l help -d 'Show help information'

# check
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -l env-file -r -F -d 'Path to restic environment file'
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -l subset -r -f -d 'Repository subset to check'
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -l output -r -f -a 'human json' -d 'Output format'
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -l disable-extension -r -f \
    -a '(__restic_fleet_disable_ext_choices)' -d 'Disable extension or all'
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -l restic-verbose -r -f \
    -a '1 2' -d 'Restic verbosity level'
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd check' -s h -l help -d 'Show help information'

# copy
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -l env-file -r -F -d 'Path to target restic environment file'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -l from-env-file -r -F \
    -d 'Path to source restic environment file'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -l tag -r -f -d 'Filter snapshots by tag'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -l host -r -f -d 'Filter snapshots by host'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -l with-stats -d 'Collect repository statistics'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -l disable-extension -r -f \
    -a '(__restic_fleet_disable_ext_choices)' -d 'Disable extension or all'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -l restic-verbose -r -f \
    -a '1 2' -d 'Restic verbosity level'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd copy' -s h -l help -d 'Show help information'

# doctor
complete -c restic-fleet -n '__restic_fleet_in_cmd doctor' -l config -r -F -d 'Path to restic-fleet manifest'
complete -c restic-fleet -n '__restic_fleet_in_cmd doctor' -s h -l help -d 'Show help information'

# exec
complete -c restic-fleet -n '__restic_fleet_in_cmd exec; and not __restic_fleet_exec_after_dashdash' \
    -l env-file -r -F -d 'Path to restic environment file'
complete -c restic-fleet -n '__restic_fleet_in_cmd exec; and not __restic_fleet_exec_after_dashdash' \
    -l env -r -f -a '(__restic_fleet_list_configs env)' -d 'Environment name'
complete -c restic-fleet -n '__restic_fleet_in_cmd exec; and not __restic_fleet_exec_after_dashdash' \
    -l config-dir -r -f -a '(__fish_complete_directories)' -d 'Configuration directory'
complete -c restic-fleet -n '__restic_fleet_in_cmd exec; and not __restic_fleet_exec_after_dashdash' \
    -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd exec; and not __restic_fleet_exec_after_dashdash' \
    -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd exec; and not __restic_fleet_exec_after_dashdash' \
    -s h -l help -d 'Show help information'
complete -c restic-fleet -n '__restic_fleet_in_cmd exec; and not __restic_fleet_exec_after_dashdash' \
    -a '(__restic_fleet_list_configs env)' -d 'Environment name'
complete -c restic-fleet -n '__restic_fleet_exec_after_dashdash' \
    -a '(__restic_fleet_complete_exec_cmd)'

# prune
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -l env-file -r -F -d 'Path to restic environment file'
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -l with-stats -d 'Collect repository statistics'
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -l disable-extension -r -f \
    -a '(__restic_fleet_disable_ext_choices)' -d 'Disable extension or all'
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -l restic-verbose -r -f \
    -a '1 2' -d 'Restic verbosity level'
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -s n -l dry-run -d 'Simulate prune without writing'
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd prune' -s h -l help -d 'Show help information'

# stats
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -l env-file -r -F -d 'Path to restic environment file'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -l config-dir -r -f \
    -a '(__fish_complete_directories)' -d 'Configuration directory'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -l instance -r -f \
    -a '(__restic_fleet_list_configs instance)' -d 'Backup instance (<conf>-<env>)'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -l backup-conf-name -r -f \
    -a '(__restic_fleet_list_configs conf)' -d 'Backup configuration name'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -l output -r -f -a 'human json' -d 'Output format'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -l disable-extension -r -f \
    -a '(__restic_fleet_disable_ext_choices)' -d 'Disable extension or all'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd stats' -s h -l help -d 'Show help information'

# units
complete -c restic-fleet -n __restic_fleet_units_needs_sub -a render -d 'Render scheduler unit files'
complete -c restic-fleet -n __restic_fleet_units_needs_sub -a install -d 'Install rendered scheduler unit files'
complete -c restic-fleet -n __restic_fleet_units_needs_sub -a uninstall -d 'Remove installed scheduler unit files'
complete -c restic-fleet -n __restic_fleet_units_needs_sub -a enable -d 'Enable installed scheduler units'
complete -c restic-fleet -n __restic_fleet_units_needs_sub -a disable -d 'Disable installed scheduler units'
complete -c restic-fleet -n __restic_fleet_units_needs_sub -a status -d 'Show status of scheduler units'
complete -c restic-fleet -n __restic_fleet_units_needs_sub -a check -d 'Validate scheduler configuration and units'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -l config -r -F -d 'Path to restic-fleet manifest'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -l workdir -r -f \
    -a '(__fish_complete_directories)' -d 'Working directory for rendered units'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -l prefix -r -f \
    -a '(__fish_complete_directories)' -d 'Installation prefix directory'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -l destdir -r -f \
    -a '(__fish_complete_directories)' -d 'Staging root directory'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -l output-dir -r -f \
    -a '(__fish_complete_directories)' -d 'Output directory for rendered units'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -l output -r -f -a 'human json' -d 'Output format'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -s q -l quiet -d 'Reduce output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -s v -l verbose -d 'Increase output verbosity'
complete -c restic-fleet -n '__restic_fleet_in_cmd units' -s h -l help -d 'Show help information'
