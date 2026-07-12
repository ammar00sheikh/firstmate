#!/usr/bin/env bash
# Acquire or inspect the per-home firstmate session lock.
# Writes the harness (agent) process PID found by walking the shell's ancestry,
# which lives as long as the firstmate session - unlike the transient subshell
# PID of any one tool call, which is dead moments after it is written.
# Usage: fm-lock.sh           acquire; exit 1 if another live session holds it
#        fm-lock.sh status    print holder and liveness; always exits 0
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LOCK="$STATE/.lock"
mkdir -p "$STATE"

# shellcheck source=bin/fm-ps-lib.sh
. "$SCRIPT_DIR/fm-ps-lib.sh"

# Known harness command names; extend when a new adapter is verified.
HARNESS_RE='claude|codex|opencode|grok|^pi$'

# The ancestry walk and its liveness check are owned by bin/fm-ps-lib.sh. They used
# to be spelled inline here with `ps -o comm=/-o args=/-o ppid=`, which MSYS/Git
# Bash does not implement at all ("unknown option -- o") - so this script's
# "cannot locate harness process in ancestry" hard-exit fired on every Windows
# session start, taking fm-session-start.sh with it. See that library's PID DOMAINS
# note for why the harness pid it returns is a NATIVE pid on Windows (the harness
# is not in the MSYS process table) and must never be used as a signal target - it
# is not one here: it is only recorded and liveness-checked.
harness_pid() {
  fm_ps_harness_pid "$HARNESS_RE"
}

holder_alive() {  # true if $1 is a live process that looks like a harness
  fm_ps_harness_alive "$1" "$HARNESS_RE"
}

if [ "${1:-}" = "status" ]; then
  if [ ! -f "$LOCK" ]; then echo "lock: free"; exit 0; fi
  old=$(cat "$LOCK")
  if holder_alive "$old"; then echo "lock: held by live harness pid $old"; else echo "lock: stale (pid $old dead or not a harness)"; fi
  exit 0
fi

me=$(harness_pid) || { echo "error: cannot locate harness process in ancestry" >&2; exit 1; }
if [ -f "$LOCK" ]; then
  old=$(cat "$LOCK")
  if [ "$old" != "$me" ] && holder_alive "$old"; then
    echo "error: another live firstmate session holds the lock (pid $old); operate read-only until resolved" >&2
    exit 1
  fi
fi
echo "$me" > "$LOCK"
echo "lock acquired: harness pid $me"
