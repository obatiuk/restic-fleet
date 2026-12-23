#!/usr/bin/awk -f
# Portable POSIX awk __TOKEN__ template renderer (zero envsubst dependency).
#
# Usage:
#   TOKEN=value awk -f src/lib/commands/units/render-template.awk [-v prefix=...] [-v allow_undefined=1] [-v omit_empty_lines=1] <file>

BEGIN {
    token_re = "__[A-Z][A-Z0-9]*(_[A-Z0-9]+)*__"
    failed = 0
    line_count = 0
}

{
    rest = $0
    out = ""
    had_token = 0
    has_non_ws_literal = 0

    while (match(rest, token_re)) {
        lit = substr(rest, 1, RSTART - 1)
        if (lit ~ /[^ \t]/) {
            has_non_ws_literal = 1
        }
        token = substr(rest, RSTART, RLENGTH)
        name = substr(token, 3, RLENGTH - 4)
        env_key = prefix name

        if (env_key in ENVIRON) {
            val = ENVIRON[env_key]
        } else if (allow_undefined + 0) {
            val = token
        } else {
            src_name = (FILENAME != "" ? FILENAME : "<stdin>")
            printf "ERROR: render-template.awk: %s:%d: undefined token %s\n", src_name, FNR, token > "/dev/stderr"
            failed = 1
            val = token
        }

        out = out lit val
        had_token = 1
        rest = substr(rest, RSTART + RLENGTH)
    }

    if (rest ~ /[^ \t]/) {
        has_non_ws_literal = 1
    }
    out = out rest

    if ((omit_empty_lines + 0) && had_token && !has_non_ws_literal && out ~ /^[ \t]*$/) {
        next
    }

    out_lines[++line_count] = out
}

END {
    if (failed) {
        exit 1
    }
    for (i = 1; i <= line_count; i++) {
        print out_lines[i]
    }
}
