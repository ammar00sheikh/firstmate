#!/usr/bin/env bash
# fm-jq-lib.sh - make `jq` behave on Windows the way it does everywhere else.
#
# jq on Windows is a NATIVE binary, and that breaks it in two independent ways. Both
# are silent: nothing errors, the answers are just wrong.
#
# 1. IT EMITS CRLF. It opens stdout in text mode, so every newline it writes is CRLF:
#
#        $ echo '{"a":1,"b":2}' | jq -r 'keys_unsorted[]' | od -c
#        0000000   a  \r  \n   b  \r  \n
#
#    (MSYS-linked tools like git, and node, all emit plain LF - jq is the outlier.)
#    Bash does not treat CR as whitespace, so the CR stays GLUED to every value:
#    `for k in $(jq -r 'keys[]')` yields "schema<CR>", `[ "$x" = done ]` fails against
#    "done<CR>", and firstmate's own TOON/JSON output carried stray CRs to its readers.
#
# 2. MSYS REWRITES ITS ARGV. When MSYS invokes a native program it converts any
#    argument that looks like a POSIX path into Windows form. So
#    `jq -n --arg path /tmp/x/report.md ...` handed jq "C:/Users/.../Temp/x/report.md",
#    and jq faithfully embedded THAT in its JSON. Every path firstmate emitted through
#    --arg came out rewritten - fleet snapshots, bearings, and the fleet view all
#    reported paths no other part of the shell could match.
#
# The fix for (2) is MSYS_NO_PATHCONV=1 - but it cannot be applied bluntly, because a
# few jq arguments are paths jq itself must OPEN, and those DO need native form:
#
#        jq -r .text "$file"                 <- file operand: jq opens it
#        jq --slurpfile img "$file" ...      <- jq opens it
#        jq -n --arg path "$file" ...        <- DATA. jq must never open it, and
#                                               rewriting it is corruption.
#
# The same string is a path to be translated in one position and a value to be left
# alone in another, so the wrapper has to know jq's argument grammar. It walks argv,
# translating only the positions jq opens, and leaves every --arg/--argjson VALUE
# untouched. That is why this is a parser and not a one-liner: a call-site-by-call-site
# fix would have to be remembered at every future jq call, and forgotten once is enough.
#
# `command jq` is used inside, so the function cannot recurse into itself. The exit
# status is restored from PIPESTATUS[0], which is load-bearing rather than tidy: 11
# call sites use `jq -e`, whose entire purpose IS its exit code, and a naive
# `jq ... | tr -d '\r'` would return tr's status - always 0 - making every `jq -e`
# predicate in firstmate silently answer "true".
#
# On POSIX this file defines nothing: `jq` keeps resolving to the binary and behavior
# is byte-identical to never having sourced it.

# The wrapper is defined ONLY when a real jq binary exists (`type -P` searches PATH and
# ignores functions). Defining it unconditionally would be its own bug: a shell function
# named `jq` makes `command -v jq` SUCCEED, so every "is jq installed?" check in
# firstmate - bootstrap's `MISSING: jq` report, the hooks' fail-open guards - would
# answer "yes" on a host that has no jq at all.
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*)
    if type -P jq >/dev/null 2>&1; then

    # A path jq must OPEN, in the form a native program can resolve.
    fm_jq_native_path() {  # <path>
      [ -n "$1" ] || { printf '%s' "$1"; return 0; }
      cygpath -w "$1" 2>/dev/null || printf '%s' "$1"
    }

    jq() {
      local -a argv=()
      local arg
      local filter_seen=0 positional_are_data=0

      while [ "$#" -gt 0 ]; do
        arg=$1
        case "$arg" in
          # NAME + VALUE. The value is DATA - frequently a path we are reporting, and
          # jq never opens it. Left exactly as the caller wrote it.
          --arg|--argjson)
            argv+=("$arg" "${2-}" "${3-}")
            shift 3 || shift "$#"
            continue
            ;;
          # NAME + FILE. jq opens the file.
          --slurpfile|--rawfile|--argfile)
            argv+=("$arg" "${2-}" "$(fm_jq_native_path "${3-}")")
            shift 3 || shift "$#"
            continue
            ;;
          # FILE. jq opens the filter program.
          -f|--from-file)
            argv+=("$arg" "$(fm_jq_native_path "${2-}")")
            shift 2 || shift "$#"
            continue
            ;;
          # Everything after these is positional DATA, never a file.
          --args|--jsonargs)
            positional_are_data=1
            argv+=("$arg")
            shift
            continue
            ;;
          -*)
            argv+=("$arg")
            shift
            continue
            ;;
          *)
            if [ "$positional_are_data" -eq 1 ]; then
              argv+=("$arg")                      # data
            elif [ "$filter_seen" -eq 1 ]; then
              argv+=("$(fm_jq_native_path "$arg")")   # file operand: jq opens it
            else
              filter_seen=1
              argv+=("$arg")                      # the filter program itself
            fi
            shift
            continue
            ;;
        esac
      done

      MSYS_NO_PATHCONV=1 command jq "${argv[@]}" | tr -d '\r'
      return "${PIPESTATUS[0]}"
    }

    fi
    ;;
esac
