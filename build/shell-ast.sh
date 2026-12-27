#!/usr/bin/env bash
# AST-based shell inspection and refactor drift checker built on `shfmt --to-json`
# and `jq`. Supports symbols, calls, summary, diff, order, and raw AST JSON output.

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

declare -a _CLEANUP_PATHS=()

_die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

_usage() {
    cat <<'EOF'
Usage: shell-ast.sh <command> [args...]

Commands:
  symbols <file>...            List function declarations (<file>:<line>:<name>)
  calls <func> <file>...       List exact literal CallExpr sites for <func>
  summary <file>               List unique declared functions and literal call targets
  diff <before> <after>        Compare declared functions and call counts (exit 1 on drift)
  order <file>...              Check pub -> priv (bottom-up) -> main order and forward calls
  json <file>                  Emit raw `shfmt --to-json` AST JSON
  -h, --help                   Show this help message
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

_require_deps() {
    command -v shfmt >/dev/null 2>&1 || _die "Missing required command: shfmt"
    command -v jq >/dev/null 2>&1 || _die "Missing required command: jq"
}

_require_readable_file() {
    local file="$1"
    [[ -f "${file}" && -r "${file}" ]] || _die "File not found or unreadable: ${file}"
}

_ast_json() {
    local file="$1"
    _require_readable_file "${file}"
    shfmt --to-json <"${file}"
}

_signature_json() {
    local file="$1"
    _ast_json "${file}" | jq '
        {
            fns: ([recurse | objects | select(.Type == "FuncDecl" and (.Name.Value? != null)) | .Name.Value]
                | unique),
            calls: ([recurse | objects
                | select(.Type == "CallExpr"
                    and (.Args | type == "array")
                    and (.Args | length > 0)
                    and (.Args[0].Parts | type == "array")
                    and (.Args[0].Parts | length == 1)
                    and (.Args[0].Parts[0].Type == "Lit"))
                | .Args[0].Parts[0].Value]
                | sort
                | group_by(.)
                | map({key: .[0], value: length})
                | from_entries)
        }
    '
}

_cmd_symbols() {
    (($# >= 1)) || _die "symbols requires at least one file"
    local file
    for file in "$@"; do
        _ast_json "${file}" | jq -r --arg file "${file}" '
            [recurse | objects
                | select(.Type == "FuncDecl" and (.Name.Value? != null))
                | {line: (.Name.Pos.Line // .Pos.Line), name: .Name.Value}]
            | sort_by(.line, .name)[]
            | "\($file):\(.line):\(.name)"
        '
    done
}

_cmd_calls() {
    (($# >= 2)) || _die "calls requires <func> and at least one file"
    local target="$1"
    shift
    local file
    for file in "$@"; do
        _ast_json "${file}" | jq -r --arg file "${file}" --arg target "${target}" '
            [recurse | objects
                | select(.Type == "CallExpr"
                    and (.Args | type == "array")
                    and (.Args | length > 0)
                    and (.Args[0].Parts | type == "array")
                    and (.Args[0].Parts | length == 1)
                    and (.Args[0].Parts[0].Type == "Lit")
                    and (.Args[0].Parts[0].Value == $target))
                | {line: (.Args[0].Pos.Line // .Pos.Line), name: .Args[0].Parts[0].Value}]
            | sort_by(.line, .name)[]
            | "\($file):\(.line):\(.name)"
        '
    done
}

_cmd_summary() {
    (($# == 1)) || _die "summary requires exactly one file"
    _signature_json "$1" | jq -r '
        "FUNCTIONS",
        (.fns[]),
        "CALLS",
        (.calls | keys[])
    '
}

_cmd_diff() {
    (($# == 2)) || _die "diff requires <before> and <after> files"
    local before="$1"
    local after="$2"
    local work_dir before_sig after_sig drift

    work_dir="$(mktemp -d)"
    _CLEANUP_PATHS+=("${work_dir}")
    before_sig="${work_dir}/before.json"
    after_sig="${work_dir}/after.json"

    _signature_json "${before}" >"${before_sig}"
    _signature_json "${after}" >"${after_sig}"

    drift="$(jq -rn --slurpfile b "${before_sig}" --slurpfile a "${after_sig}" '
        ($b[0]) as $bs | ($a[0]) as $as |
        (($bs.fns - $as.fns)[] | "- fn \(.)"),
        (($as.fns - $bs.fns)[] | "+ fn \(.)"),
        ((($bs.calls | keys) + ($as.calls | keys) | unique)[]
            | . as $k
            | ($bs.calls[$k] // 0) as $bc
            | ($as.calls[$k] // 0) as $ac
            | if $bc == $ac then empty
              else
                  (if $bc > 0 then "- call \($k) \($bc)" else empty end),
                  (if $ac > 0 then "+ call \($k) \($ac)" else empty end)
              end)
    ')"

    if [[ -n "${drift}" ]]; then
        printf '%s\n' "${drift}"
        return 1
    fi
    return 0
}

_cmd_json() {
    (($# == 1)) || _die "json requires exactly one file"
    _ast_json "$1"
}

_cmd_order() {
    (($# >= 1)) || _die "order requires at least one file"
    local file out
    local rc=0
    for file in "$@"; do
        out="$(_ast_json "${file}" | jq -r --arg file "${file}" '
            def classify($name):
                if ($name == "main" or ($name | endswith("::main"))) then "main"
                elif ($name | startswith("_")) then "priv"
                else "pub"
                end;

            def calls_in_body:
                if type == "object" then
                    if .Type == "FuncDecl" then
                        empty
                    else
                        (if .Type == "CallExpr"
                            and (.Args | type == "array")
                            and (.Args | length > 0)
                            and (.Args[0].Parts | type == "array")
                            and (.Args[0].Parts | length == 1)
                            and (.Args[0].Parts[0].Type == "Lit")
                        then
                            {
                                name: .Args[0].Parts[0].Value,
                                line: (.Args[0].Pos.Line // .Pos.Line)
                            }
                        else empty end),
                        (.[] | calls_in_body)
                    end
                elif type == "array" then
                    .[] | calls_in_body
                else
                    empty
                end;

            ([recurse | objects
                | select(.Type == "FuncDecl" and (.Name.Value? != null))
                | {
                    line: (.Name.Pos.Line // .Pos.Line),
                    name: .Name.Value,
                    kind: classify(.Name.Value),
                    calls: ([.Body? | calls_in_body]
                        | group_by(.name)
                        | map(min_by(.line))
                        | sort_by(.line, .name))
                }] | sort_by(.line, .name)) as $fns
            | ($fns | to_entries | reduce .[] as $e ({};
                if has($e.value.name) then .
                else . + {($e.value.name): {idx: $e.key, line: $e.value.line}}
                end
            )) as $decls
            | ((reduce ($fns | to_entries[]) as $e (
                {seen_priv: false, seen_main: false, v: []};
                ($e.value) as $fn
                | (if $fn.kind == "pub" and .seen_main then
                    .v += [{line: $fn.line, msg: "pub \($fn.name) declared after main"}]
                   elif $fn.kind == "pub" and .seen_priv then
                    .v += [{line: $fn.line, msg: "pub \($fn.name) declared after priv"}]
                   elif $fn.kind == "priv" and .seen_main then
                    .v += [{line: $fn.line, msg: "priv \($fn.name) declared after main"}]
                   else . end)
                | if $fn.kind == "priv" then .seen_priv = true else . end
                | if $fn.kind == "main" then .seen_main = true else . end
            )).v) as $order_violations
            | [($fns | to_entries[]) as $e
                | ($e.value) as $fn
                | select($fn.kind == "pub" or $fn.kind == "priv")
                | ($fn.calls[]) as $call
                | ($decls[$call.name] // null) as $target
                | select($target != null
                    and $call.name != $fn.name
                    and classify($call.name) == $fn.kind
                    and $target.idx > $e.key)
                | {
                    line: $call.line,
                    msg: "\($fn.kind) \($fn.name) forward-calls \($fn.kind) \($call.name) (line \($target.line))"
                }] as $call_violations
            | ($order_violations + $call_violations)
            | sort_by(.line, .msg)[]
            | "\($file):\(.line): \(.msg)"
        ')"
        if [[ -n "${out}" ]]; then
            printf '%s\n' "${out}"
            rc=1
        fi
    done
    return "${rc}"
}

main() {
    if (($# == 0)); then
        _usage >&2
        exit 1
    fi

    local cmd="$1"
    shift

    case "${cmd}" in
        -h | --help | help)
            _usage
            return 0
            ;;
    esac

    _require_deps
    trap _cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    case "${cmd}" in
        symbols) _cmd_symbols "$@" ;;
        calls) _cmd_calls "$@" ;;
        summary) _cmd_summary "$@" ;;
        diff) _cmd_diff "$@" ;;
        order) _cmd_order "$@" ;;
        json) _cmd_json "$@" ;;
        *) _die "Unknown subcommand: ${cmd}" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
