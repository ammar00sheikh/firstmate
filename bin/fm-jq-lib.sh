#!/usr/bin/env bash
# fm-jq-lib.sh - normalize native Windows jq line endings.
#
# A native Windows jq build (e.g. Chocolatey's jq.exe) opens stdout in text
# mode, so every output line ends in CRLF. Git Bash strips one trailing CR from
# a command substitution, which hides the problem for single-value reads, but
# every multi-line or @tsv parse keeps it: `while read` lines, the last field of
# a `read -r a b <<<`, and embedded rows all carry a stray \r, so ids, states,
# and paths silently stop matching (the herdr adapter read nothing correctly
# until a PATH wrapper stripped them).
#
# Sourcing this lib on a Windows host (Git Bash/MSYS/Cygwin) defines a `jq`
# shell function that runs the real jq and removes a CR only where it precedes
# a line end, preserving jq's exit status. A CR inside a value is left alone.
# The function is defined only when a real jq (jq or jq.exe) is on PATH, so a
# missing jq still fails every `command -v jq` probe.
# On every other host it defines nothing, so POSIX behavior is byte-identical.
# An already-defined jq function (a test double, or an earlier source) is kept.
#
# The host is read from bash's own $OSTYPE (msys/cygwin), so sourcing costs no
# fork. FM_JQ_UNAME pins the host answer for tests (a `uname -s` value);
# FM_JQ_CRLF_GUARD=0 disables the shim.

fm_jq_host_is_windows() {
  if [ -n "${FM_JQ_UNAME:-}" ]; then
    case "$FM_JQ_UNAME" in
      MINGW*|MSYS*|CYGWIN*) return 0 ;;
    esac
    return 1
  fi
  case "${OSTYPE:-}" in
    msys*|cygwin*) return 0 ;;
  esac
  return 1
}

if [ "${FM_JQ_CRLF_GUARD:-1}" != 0 ] && ! declare -F jq >/dev/null 2>&1 \
   && fm_jq_host_is_windows \
   && { type -P jq >/dev/null 2>&1 || type -P jq.exe >/dev/null 2>&1; }; then
  jq() {
    command jq "$@" | sed $'s/\r$//'
    return "${PIPESTATUS[0]}"
  }
fi
