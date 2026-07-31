#!/usr/bin/env bash
# Shared session-lock harness identity.
#
# ONE owner of the "which verified-harness process holds this home's session
# lock, and does the current process descend from that same harness?" decision.
# bin/fm-lock.sh uses it to acquire and inspect state/.lock;
# bin/fm-claude-stop-autoarm.sh uses it to prove a Stop hook fires inside the
# lock-owning primary session before it may arm or rewake.
# This file is sourced by scripts and has no side effects on source.

# Known harness command names; extend when a new adapter is verified.
FM_HARNESS_RE='claude|codex|opencode|grok|kimi|^pi$|^pi-signed$'

# Host and ps-capability probes. msys/Git Bash ps rejects -o entirely AND only
# lists msys processes, so it can never walk an ancestry that crosses into a
# native Windows process - which every harness chain there does (Claude Code
# is a native node.exe). On such a host the ancestry and liveness reads below
# fall back to a PowerShell Win32_Process walk keyed off the shell's real
# Windows pid (/proc/$$/winpid). FM_SESSION_LOCK_UNAME pins the host answer
# for tests.
fm_session_lock_host_is_windows() {
  case "${FM_SESSION_LOCK_UNAME:-$(uname -s 2>/dev/null)}" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

fm_session_lock_ps_capable() {
  ps -o comm= -p $$ >/dev/null 2>&1
}

# PowerShell 5.1-compatible programs for the Windows fallback. Input pids come
# in through the environment ([int]-coerced), never by string interpolation.
# Output is "pid<TAB>name<TAB>commandline" per process, CR-stripped by the
# callers; embedded tabs/newlines in a command line are flattened to spaces so
# one process is always one row.
# shellcheck disable=SC2016  # PowerShell $vars must stay literal for powershell.exe
FM_SESSION_LOCK_PS_WALK='$ErrorActionPreference="SilentlyContinue"; $p=[int]$env:FM_SESSION_LOCK_WINPID; for($i=0; $i -lt 16 -and $p -gt 0; $i++){ $w=Get-CimInstance Win32_Process -Filter ("ProcessId="+$p); if(-not $w){break}; $c=""+$w.CommandLine; $c=$c -replace "[`r`n`t]"," "; Write-Output ($w.ProcessId.ToString()+"`t"+$w.Name+"`t"+$c); $p=$w.ParentProcessId }'
# The single-process probe prints an "ok" sentinel line only when the CIM
# query itself succeeded, so a caller can tell "query succeeded, process not
# found" (sentinel alone) apart from "query failed" (no sentinel) and fail
# closed on the latter. A pid with no Win32_Process row is NOT a query error:
# Get-CimInstance returns an empty result without throwing, so the sentinel
# still prints.
# shellcheck disable=SC2016  # PowerShell $vars must stay literal for powershell.exe
FM_SESSION_LOCK_PS_PROC='$ErrorActionPreference="Stop"; try { $w=Get-CimInstance Win32_Process -Filter ("ProcessId="+[int]$env:FM_SESSION_LOCK_PID) } catch { exit 1 }; Write-Output "ok"; if($w){ $c=""+$w.CommandLine; $c=$c -replace "[`r`n`t]"," "; Write-Output ($w.ProcessId.ToString()+"`t"+$w.Name+"`t"+$c) }'

fm_session_lock_win_ps() {  # <ps-program>; env vars carry the pid input
  command -v powershell >/dev/null 2>&1 || return 1
  powershell -NoProfile -NonInteractive -WindowStyle Hidden -Command "$1" 2>/dev/null | tr -d '\r'
}

# fm_harness_ancestry_rows: print up to 16 "pid<TAB>comm<TAB>args" ancestry
# rows for the current process, innermost first. POSIX hosts walk ps. A
# Windows host whose ps cannot answer walks in two segments, and the pids
# printed (and therefore stored in the session lock) are Windows pids -
# consistent for every reader because the liveness check below uses the same
# source on the same host:
#   1. The msys segment through /proc, because the Win32 parent chain is NOT
#      walkable across msys processes: a Cygwin fork/exec leaves dead
#      intermediate Windows images as recorded parents (observed live: a
#      harness-spawned bash whose Win32 parent pid no longer existed), while
#      /proc always maps each live msys ancestor to its CURRENT winpid.
#   2. The native segment through Win32_Process from the topmost msys
#      process, whose Windows parent is the real native chain (the harness's
#      node.exe/claude.exe tree that msys ps cannot see at all).
fm_harness_ancestry_rows() {
  local pid=$$ comm args winpid exe cmd ppid top_win=''
  if fm_session_lock_ps_capable; then
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
      comm=$(ps -o comm= -p "$pid" 2>/dev/null) || break
      args=$(ps -o args= -p "$pid" 2>/dev/null)
      printf '%s\t%s\t%s\n' "$pid" "$comm" "$args"
      pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
      [ -n "$pid" ] && [ "$pid" -gt 1 ] || break
    done
    return 0
  fi
  fm_session_lock_host_is_windows || return 1
  local proc_root=${FM_SESSION_LOCK_PROC_ROOT:-/proc}
  for _ in 1 2 3 4 5 6 7 8; do
    winpid=$(cat "$proc_root/$pid/winpid" 2>/dev/null)
    case "$winpid" in ''|*[!0-9]*) break ;; esac
    exe=$(cat "$proc_root/$pid/exename" 2>/dev/null)
    cmd=$(tr '\0' ' ' < "$proc_root/$pid/cmdline" 2>/dev/null)
    printf '%s\t%s\t%s\n' "$winpid" "${exe:-unknown}" "$cmd"
    top_win=$winpid
    ppid=$(cat "$proc_root/$pid/ppid" 2>/dev/null)
    case "$ppid" in ''|*[!0-9]*) break ;; esac
    [ "$ppid" -gt 1 ] || break
    pid=$ppid
  done
  [ -n "$top_win" ] || return 1
  # The native walk re-reports the topmost msys process as its first row; the
  # duplicate is harmless to the matching pass.
  FM_SESSION_LOCK_WINPID=$top_win
  export FM_SESSION_LOCK_WINPID
  fm_session_lock_win_ps "$FM_SESSION_LOCK_PS_WALK"
  unset FM_SESSION_LOCK_WINPID
}

# Walk the current process ancestry (up to 16 hops) and print a harness pid.
# For every harness except Claude, the first match wins (innermost pid), which
# is where e.g. Pi's shared signed-wrapper ancestry actually holds the session:
# a "pi-signed" launcher can be the direct parent of the inner "pi" engine
# pid that owns the lock, and the wrapper pid above it is not that owner.
# Claude Code's bg-spare hook worker chain is the opposite shape: it nests
# several claude-named processes directly parent-child with no non-harness
# process between them, and the lock is held by the outermost pid of that
# run. So once a claude-named match is found, this keeps walking past it
# looking for a still-more-ancestral claude-named match, and stops the
# instant a non-match follows - never walking past that gap to an unrelated
# claude-named process further up the real process tree (e.g. the live
# session that launched a test as its own subprocess). The harness pid lives
# as long as the session, unlike the transient subshell pid of any one tool
# call. Windows process names carry an .exe suffix the harness regex does not
# expect (its ^pi$ anchor would never match "pi.exe"), so the basename is
# stripped of one trailing .exe before matching - a no-op on POSIX comms.
fm_harness_ancestry_pid() {
  local pid comm args best='' bc extending=0 hit=0 is_claude=0 rows
  # Buffer the bounded row set (at most 16 per segment) before matching: the
  # matching loop breaks early on a hit, and reading live from a process
  # substitution would leave the abandoned rows writer to die on SIGPIPE with
  # "printf: write error: Broken pipe" noise on stderr - observed polluting
  # the Stop auto-arm's clean-close silence contract in CI.
  rows=$(fm_harness_ancestry_rows) || return 1
  while IFS=$'\t' read -r pid comm args; do
    bc=$(basename -- "$comm")
    bc=${bc%.exe}
    hit=0; is_claude=0
    if printf '%s' "$bc" | grep -qE "$FM_HARNESS_RE"; then
      hit=1
      case "$bc" in *claude*) is_claude=1 ;; esac
    else
      # Bare interpreter (e.g. node): match the harness name in its script path.
      case "$comm" in
        *node*|*python*)
          if printf '%s' "$args" | grep -qE "$FM_HARNESS_RE"; then
            hit=1
            case "$args" in *claude*) is_claude=1 ;; esac
          fi
          ;;
      esac
    fi
    if [ "$hit" -eq 1 ]; then
      best="$pid"
      if [ "$is_claude" -eq 1 ]; then
        extending=1
      else
        break
      fi
    elif [ "$extending" -eq 1 ]; then
      break
    fi
  done <<EOF
$rows
EOF
  [ -n "$best" ] && { echo "$best"; return 0; }
  return 1
}

# True if $1 is a live process that looks like a verified harness.
fm_harness_pid_alive() {
  local pid=$1 comm args row name
  if ! fm_session_lock_ps_capable && fm_session_lock_host_is_windows; then
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    FM_SESSION_LOCK_PID=$pid
    export FM_SESSION_LOCK_PID
    row=$(fm_session_lock_win_ps "$FM_SESSION_LOCK_PS_PROC")
    unset FM_SESSION_LOCK_PID
    # Fail closed like the POSIX kill -0 path: only a query that provably
    # succeeded (sentinel present) may declare the pid dead. No sentinel means
    # powershell was missing or the CIM query failed - assume alive so the
    # session lock is never stolen from a live harness on uncertainty.
    case "$row" in
      ok) return 1 ;;
      ok$'\n'*) row=${row#ok$'\n'} ;;
      *) return 0 ;;
    esac
    row=${row#*$'\t'}
    name=${row%%$'\t'*}
    args=${row#*$'\t'}
    name=${name%.exe}
    if printf '%s' "$name" | grep -qE "$FM_HARNESS_RE"; then
      return 0
    fi
    case "$name" in
      *node*|*python*) printf '%s' "$args" | grep -qE "$FM_HARNESS_RE" ;;
      *) return 1 ;;
    esac
    return $?
  fi
  kill -0 "$pid" 2>/dev/null || return 1
  comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
  if printf '%s' "$(basename -- "$comm")" | grep -qE "$FM_HARNESS_RE"; then
    return 0
  fi
  case "$comm" in
    *node*|*python*)
      args=$(ps -o args= -p "$pid" 2>/dev/null)
      printf '%s' "$args" | grep -qE "$FM_HARNESS_RE"
      ;;
    *) return 1 ;;
  esac
}

# True when state dir $1 holds a session lock whose pid is the harness ancestor
# of the current process: this script runs inside the session that owns the
# home's fleet lock. A missing lock, a lock held by another live harness, or an
# ancestry that cannot be resolved all fail closed.
fm_session_lock_owned_by_self() {
  local state=$1 lock_pid my_pid
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  case "$lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  my_pid=$(fm_harness_ancestry_pid) || return 1
  [ "$my_pid" = "$lock_pid" ]
}
