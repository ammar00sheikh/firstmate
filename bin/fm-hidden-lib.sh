#!/usr/bin/env bash
# fm-hidden-lib.sh - run native Windows console helpers without flashing a window.
#
# On Windows (msys/Git Bash), a NATIVE console executable (git.exe, gh.exe,
# powershell.exe, tasklist.exe, the chocolatey psmux tmux shim, the herdr CLI)
# launched from a process with no attached console allocates a brand-new
# console, and its window flashes on screen. msys-linked tools (bash, awk,
# grep, msys ps) do not do this - only native console-subsystem binaries do.
# Firstmate's background contexts - the watcher poll loop, the guards, away-mode
# daemon work, crew-state reads, and the backend libs they source - run
# windowless, so every native helper call there flashed a console at the
# captain, several times per poll cycle.
#
# fm_hidden_run <cmd> [args...] is the primitive: run a command with no visible
# window, preserving stdout, stderr, and the exit status.
#   - POSIX hosts: executes the command directly - byte-identical behavior.
#   - msys hosts: serializes the command to a private temp script and runs it
#     through wscript.exe, a GUI-subsystem binary that never owns a console,
#     with window style 0, so the child's console is CREATED hidden (never
#     shown, not shown-then-hidden). stdout/stderr round-trip through temp
#     files; WScript.Quit propagates the real exit status back.
#   - If wscript or cygpath is unavailable, falls back to running directly.
# stdin is /dev/null on the hidden path: callers are background pollers, and
# spooling an inherited-but-idle pipe would block forever. Never route a
# command that reads piped stdin through this lib.
#
# Sourcing this lib additionally defines hidden shell-function shadows for the
# known native offenders (git, gh, glab, tmux, herdr, curl, powershell,
# tasklist) ONLY when BOTH hold:
#   - the host is msys/Windows, and
#   - FM_HIDDEN_NATIVE=1 is exported, which only firstmate's background entry
#     points (fm-watch.sh, fm-watch-arm.sh, fm-guard.sh, the turn-end guards,
#     fm-claude-stop-autoarm.sh, fm-supervise-daemon.sh) set.
# Everywhere else - every POSIX host and every interactive Windows call path -
# sourcing this lib defines no shadows and changes nothing. The env var is
# inherited by child processes, so scripts the watcher or daemon invoke
# (fm-crew-state.sh, fm-peek.sh, fm-pr-poll.sh, fm-x-poll.sh, fm-send.sh)
# only need to source this lib to inherit the same no-flash behavior.
#
# FM_HIDDEN_UNAME pins the host answer for tests, mirroring FM_SPAWN_UNAME.
# FM_HIDDEN_DISABLE=1 forces direct execution even on msys (escape hatch).

fm_hidden_host_is_windows() {
  case "${FM_HIDDEN_UNAME:-$(uname -s 2>/dev/null)}" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_hidden_run <cmd> [args...]: run with no visible console window.
# `command "$@"` on every direct path so a gated shadow of the same name can
# never recurse into itself.
fm_hidden_run() {
  if [ "${FM_HIDDEN_DISABLE:-0}" = 1 ] || ! fm_hidden_host_is_windows \
     || ! command -v wscript >/dev/null 2>&1 || ! command -v cygpath >/dev/null 2>&1; then
    command "$@"
    return $?
  fi
  local tmp bash_w script_m rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-hidden.XXXXXX" 2>/dev/null) || {
    command "$@"
    return $?
  }
  bash_w=$(cygpath -w "$(command -v bash)" 2>/dev/null)
  if [ -z "$bash_w" ]; then
    rm -rf "$tmp"
    command "$@"
    return $?
  fi
  {
    printf 'command'
    printf ' %q' "$@"
    printf ' </dev/null >%q 2>%q\n' "$tmp/out" "$tmp/err"
  } > "$tmp/run.sh"
  script_m=$(cygpath -m "$tmp/run.sh" 2>/dev/null)
  # VBS: "" inside a string literal is one literal quote; window style 0 means
  # the console window is created hidden; True waits and Run() returns the
  # exit status, which WScript.Quit propagates as wscript's own.
  printf 'WScript.Quit CreateObject("WScript.Shell").Run("""%s"" --norc --noprofile ""%s""", 0, True)\r\n' \
    "$bash_w" "$script_m" > "$tmp/run.vbs"
  if wscript //B //Nologo "$(cygpath -m "$tmp/run.vbs")"; then
    rc=0
  else
    rc=$?
  fi
  [ ! -s "$tmp/out" ] || cat "$tmp/out"
  [ ! -s "$tmp/err" ] || cat "$tmp/err" >&2
  rm -rf "$tmp"
  return "$rc"
}

if [ "${FM_HIDDEN_NATIVE:-0}" = 1 ] && [ "${FM_HIDDEN_DISABLE:-0}" != 1 ] && fm_hidden_host_is_windows; then
  git() { fm_hidden_run git "$@"; }
  gh() { fm_hidden_run gh "$@"; }
  glab() { fm_hidden_run glab "$@"; }
  tmux() { fm_hidden_run tmux "$@"; }
  herdr() { fm_hidden_run herdr "$@"; }
  curl() { fm_hidden_run curl "$@"; }
  powershell() { fm_hidden_run powershell "$@"; }
  tasklist() { fm_hidden_run tasklist "$@"; }
fi
