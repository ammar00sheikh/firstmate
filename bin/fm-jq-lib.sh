#!/usr/bin/env bash
# fm-jq-lib.sh - make `jq` behave the same on Windows as everywhere else.
#
# THE PROBLEM. The official Windows jq is a NATIVE binary, so it opens stdout in
# TEXT mode and every newline it writes comes out as CRLF:
#
#     $ echo '{"a":1,"b":2}' | jq -r 'keys_unsorted[]' | od -c
#     0000000   a  \r  \n   b  \r  \n
#
# (MSYS-linked tools like git, and node, all emit plain LF - jq is the outlier.)
#
# Bash does not treat CR as whitespace, so the CR stays GLUED to every value jq
# produces. `for k in $(jq -r 'keys[]')` yields "schema<CR>", `[ "$x" = "done" ]`
# fails against "done<CR>", and firstmate's own TOON/JSON output carries stray CRs
# out to whatever reads it. Nothing errors; results are just quietly wrong - the
# same class of silent Windows failure as `ln -s` writing a copy and `grep '\r$'`
# never matching.
#
# THE FIX. Define a shell function named `jq` that shadows the binary for every
# call site in any script that sources this file. Call sites need no change at all,
# which is the point: there are 18 of them across bin/, and a fix that has to be
# remembered at each one is a fix that will be forgotten at the nineteenth.
#
# `command jq` is used inside, so the function cannot recurse into itself.
#
# The exit status is explicitly restored from PIPESTATUS[0]. This is load-bearing,
# not tidiness: 11 call sites use `jq -e`, whose whole purpose is its exit code, and
# a naive `command jq "$@" | tr -d '\r'` would return TR's status - always 0 - so
# every `jq -e` predicate in firstmate would silently answer "true".
#
# On POSIX this file defines nothing and `jq` keeps resolving to the binary, so the
# behavior there is byte-identical to having never sourced it.

case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*)
    jq() {
      command jq "$@" | tr -d '\r'
      return "${PIPESTATUS[0]}"
    }
    ;;
esac
