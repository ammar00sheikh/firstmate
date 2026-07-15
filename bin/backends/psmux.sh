#!/usr/bin/env bash
# bin/backends/psmux.sh - the psmux session-provider adapter (Windows).
#
# psmux (https://github.com/.../psmux, shipped via Chocolatey) is a native Windows
# terminal multiplexer that implements tmux's CLI. It identifies itself as
# "tmux 3.3.6", and its command vocabulary - new-session, new-window, list-windows
# -F, send-keys (-l and named keys), capture-pane -e -p, display-message -p with
# #{pane_id}/#{window_id}/#{pane_current_path}/#{pane_current_command}/#S,
# kill-window, has-session - is verified to behave like tmux's, with honest exit
# codes on a bad target and a loud failure on an unknown command.
#
# It exists because tmux does not run natively on Windows. This adapter is
# therefore a THIN SHIM over the tmux reference adapter rather than an independent
# implementation like herdr/zellij: it sets FM_TMUX_BIN=psmux and REUSES
# bin/fm-tmux-lib.sh's verified composer classifier and verify-and-retry submit
# core outright, so the two cannot drift apart. Only the four places psmux
# genuinely differs from tmux are overridden below. Each was verified empirically
# against the real 0.x binary; docs/psmux-backend.md owns the evidence.
#
# THE FOUR DIFFERENCES (all silent failures if not handled - psmux never errors on
# any of them, which is precisely what makes them dangerous):
#
#   1. `new-window -P -F '#{window_id}'` EXITS 0 AND PRINTS NOTHING. The window is
#      created; the id is simply never emitted (-P alone is equally empty). The
#      tmux adapter depends on that id as its rename-proof handle, so this adapter
#      creates the window by name and then READS the id back with display-message.
#   2. `capture-pane -S -<n>` (the NEGATIVE, "n lines back" form) is IGNORED: the
#      whole buffer comes back regardless. The ABSOLUTE form (-S <n> -E <n>) does
#      work, which is why the composer classifier in fm-tmux-lib.sh is reusable.
#      Capture is bounded here with `tail -n` instead.
#   3. PANES ARE HARD-WIRED TO POWERSHELL. `new-window <command>` silently drops a
#      trailing command, and `set-option -g default-shell` returns 0 while not
#      existing at all (it never appears in show-options). Since every command
#      firstmate sends into a pane is POSIX (`treehouse get`, `export GOTMPDIR=`,
#      the harness launch line), each new window is bootstrapped into Git Bash by
#      ABSOLUTE PATH. It must be absolute: bare `bash` inside a PowerShell pane
#      resolves to WSL, which on a machine without WSL fails with
#      HCS_E_HYPERV_NOT_INSTALLED - a confusing failure a long way from its cause.
#   4. `#{pane_current_path}` reports a NATIVE path (`E:\Waselni\...`). firstmate
#      compares that against POSIX paths, so it is normalized to MSYS form here, at
#      the one boundary where the two flavors actually meet.

FM_TMUX_BIN=psmux
export FM_TMUX_BIN

# shellcheck source=bin/fm-tmux-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-tmux-lib.sh"

# The shell every task pane is bootstrapped into (see difference 3). Overridable
# for a non-default Git install; the default is Git for Windows' standard location.
FM_PSMUX_BASH="${FM_PSMUX_BASH:-C:\\Program Files\\Git\\bin\\bash.exe}"

# How long to wait for that shell to come up before driving the pane.
#
# The timeout is generous ON PURPOSE. An idle box reaches a POSIX shell in a couple of
# seconds, but firstmate's own batch dispatch (`fm-spawn.sh id1=repo1 id2=repo2 ...`)
# opens several panes AT ONCE, and each one pays Windows' process-spawn cost to start a
# Git Bash LOGIN shell (-l, so it reads the profile). Under that self-inflicted load the
# old 20s budget was measurably exceeded, and blowing it is not a slow spawn - it aborts
# the crewmate spawn outright.
#
# The two failure modes are not symmetric: waiting too long on a genuinely wrong
# FM_PSMUX_BASH only makes a hard error slower to surface (and it still surfaces, with a
# message naming the fix), while waiting too little kills a perfectly good crewmate on a
# busy machine. Bias toward the recoverable one.
FM_PSMUX_SHELL_SETTLE="${FM_PSMUX_SHELL_SETTLE:-1}"
FM_PSMUX_SHELL_TIMEOUT="${FM_PSMUX_SHELL_TIMEOUT:-60}"

# --- the stale-target gate (difference 5, and the dangerous one) -------------
#
# psmux DOES NOT FAIL ON A DEAD TARGET. A killed window's `@id` - or its
# `session:window` name - keeps resolving, with exit 0, to whatever window is
# currently ACTIVE:
#
#     kill-window @2            -> windows: w0
#     display-message -t @2     -> rc=0, pane_id %1     (that is w0's pane)
#     send-keys      -t d:t1    -> rc=0                 (lands in w0)
#
# Left unguarded that is not a stale read, it is a MISDELIVERY: a send aimed at a
# torn-down task would be typed into whatever pane happens to be active - another
# crewmate's, or firstmate's own - and a capture of a dead task would return
# another task's screen. (tmux has a milder version of this, which is exactly why
# the tmux adapter pins window ids and disables automatic-rename; on psmux the
# fallback is unconditional, so an id is not enough.)
#
# `list-windows` is the ONE surface that tells the truth, so every operation below
# gates on it first. This is the reason each op is wrapped rather than calling
# psmux directly.
# A target may be any of the three forms firstmate hands around, and all three must
# be recognized or a LIVE endpoint is reported gone:
#   %<n>            a PANE id - what the away-mode daemon supervises firstmate's own
#                   pane by (TMUX_PANE / display-message '#{pane_id}').
#   @<n>            a WINDOW id - the rename-proof handle a task is spawned with.
#   <session>:<win> a session:window name - the meta-recorded `window=` form.
# list-panes -a carries all three at once, which is why it is used rather than
# list-windows: gating on windows alone silently refused every pane-targeted
# operation, so the daemon read a healthy supervisor pane as unknown and never
# injected.
fm_backend_psmux_target_ready() {  # <target> [expected-label]
  local target=$1
  [ -n "$target" ] || return 1
  psmux list-panes -a -F '#{pane_id}	#{window_id}	#{session_name}:#{window_name}' 2>/dev/null \
    | awk -F'\t' -v t="$target" '$1 == t || $2 == t || $3 == t { found = 1; exit } END { exit !found }'
}

fm_backend_psmux_require_target() {  # <target>
  fm_backend_psmux_target_ready "$1" && return 0
  echo "error: psmux target '$1' does not exist (refusing to act: psmux resolves a dead target to the ACTIVE window, which would misdeliver to another pane)" >&2
  return 1
}

# --- capture ----------------------------------------------------------------

# fm_backend_psmux_capture: bounded plain-text capture. psmux ignores `-S -<n>`
# (difference 2), so the bound is applied here rather than trusted to the binary -
# otherwise every caller that asked for a 40-line tail would silently receive the
# entire scrollback.
fm_backend_psmux_capture() {  # <target> <lines>
  fm_backend_psmux_require_target "$1" || return 1
  psmux capture-pane -p -t "$1" 2>/dev/null | tail -n "$2"
}

fm_backend_psmux_send_key() {  # <target> <key>
  fm_backend_psmux_require_target "$1" || return 1
  psmux send-keys -t "$1" "$2"
}

# Re-exported from the shared tmux core (FM_TMUX_BIN drives psmux), so the
# composer-verification and Enter-retry contract is literally the same code. The
# stale-target gate runs first: the core sends before it verifies, so an unguarded
# dead target would type the message into the active pane and only then discover it
# could not confirm it.
fm_backend_psmux_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle>
  fm_backend_psmux_require_target "$1" || { printf 'send-failed'; return 0; }
  fm_tmux_submit_core "$@"
}

fm_backend_psmux_composer_state() {  # <target> -> empty|pending|unknown
  fm_backend_psmux_target_ready "$1" || { printf 'unknown'; return 0; }
  fm_tmux_composer_state "$1"
}

fm_backend_psmux_send_text_line() {  # <target> <text>
  fm_backend_psmux_require_target "$1" || return 1
  psmux send-keys -t "$1" "$2" Enter
}

fm_backend_psmux_send_literal() {  # <target> <text>
  fm_backend_psmux_require_target "$1" || return 1
  psmux send-keys -t "$1" -l "$2"
}

fm_backend_psmux_kill() {  # <target>
  psmux kill-window -t "$1" 2>/dev/null || true
}

# --- paths ------------------------------------------------------------------

# fm_backend_psmux_current_path: the pane's cwd, normalized to the MSYS form the
# rest of firstmate compares against (difference 4).
#
# DIFFERENCE 6: psmux's #{pane_current_path} is FROZEN at the pane's spawn
# directory. It never tracks the foreground shell's cd (verified live: the pane's
# prompt sat inside a treehouse worktree while psmux still reported the project
# dir; #{pane_current_command} DOES track, reporting the nested bash). tmux reads
# the foreground process's cwd from the OS; psmux evidently records the initial
# one. A passive read is therefore USELESS for fm-spawn.sh's worktree discovery,
# which polls exactly this op waiting for the cwd to MOVE - on psmux it never can,
# so every spawn died with "treehouse get did not enter a worktree".
#
# So on psmux this op ASKS THE SHELL ITSELF: it types a nonce-marked `echo ...$PWD`
# into the pane and captures the expanded answer. That is safe precisely because
# this op is only consumed pre-launch (fm-spawn's discovery and isolation guard run
# while the pane is a bare shell); it is additionally gated on the pane's foreground
# being a bare shell, so a future post-launch caller can never type into a live
# agent - it falls back to the frozen native read instead. The probe rides the
# swallowed-keystroke reality too (see bootstrap above): a lost echo just means an
# empty answer this poll, and fm-spawn's once-per-second retry sends a fresh probe.
fm_backend_psmux_current_path() {  # <target>
  local raw nonce out i
  # Gated: an ungated read of a dead target would return the ACTIVE pane's cwd, and
  # fm-spawn.sh feeds this straight into worktree discovery - it would happily adopt
  # firstmate's own pane path as the crewmate's worktree.
  fm_backend_psmux_target_ready "$1" || return 0
  case "$(psmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null)" in
    bash|sh|dash|ash|zsh|ksh|mksh)
      nonce="${RANDOM}${RANDOM}"
      psmux send-keys -t "$1" "echo __FM_CWD_${nonce}__:\$PWD" Enter 2>/dev/null || return 0
      for i in 1 2 3 4; do
        # The typed COMMAND also appears in the capture, but with a literal $PWD and
        # behind a prompt; only the OUTPUT form starts the line with the marker.
        out=$(psmux capture-pane -p -t "$1" 2>/dev/null \
          | grep "^__FM_CWD_${nonce}__:" | grep -v '\$PWD' | tail -1)
        [ -n "$out" ] && break
        sleep 0.5
      done
      [ -n "$out" ] || return 0
      printf '%s' "${out#__FM_CWD_${nonce}__:}"
      ;;
    *)
      # Not a bare POSIX shell (agent already live, or still PowerShell): never type
      # into the pane. The frozen native read is all psmux offers here.
      raw=$(psmux display-message -p -t "$1" '#{pane_current_path}' 2>/dev/null) || return 0
      [ -n "$raw" ] || return 0
      cygpath -u "$raw" 2>/dev/null || printf '%s' "$raw"
      ;;
  esac
}

fm_backend_psmux_current_command() {  # <target>
  fm_backend_psmux_target_ready "$1" || return 1
  psmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null
}

# --- container + task creation ----------------------------------------------

# fm_backend_psmux_container_ensure: psmux sets $TMUX inside its own panes as a
# tmux-compatibility shim, so - unlike the tmux adapter - "$TMUX is set" is NOT
# usable here to mean "reuse my ambient session". PSMUX_SESSION is the honest
# marker. A dedicated detached `firstmate` session is ensured otherwise.
fm_backend_psmux_container_ensure() {
  if [ -n "${PSMUX_SESSION:-}" ] && [ "${PSMUX_SESSION}" != "__warm__" ]; then
    printf '%s' "$PSMUX_SESSION"
    return 0
  fi
  psmux has-session -t firstmate 2>/dev/null || psmux new-session -d -s firstmate
  printf 'firstmate'
}

# fm_backend_psmux_bootstrap_shell: put <target>'s PowerShell pane into Git Bash
# (difference 3) and block until a POSIX shell is actually answering.
#
# The readiness probe is a marker echo rather than a fixed sleep: the pane must be
# a POSIX shell before fm-spawn.sh sends `treehouse get` into it, and sending that
# to a PowerShell prompt that has not yet handed over would run it as a PowerShell
# command and fail in a way that looks like a treehouse problem.
fm_backend_psmux_bootstrap_shell() {  # <target>
  local target=$1 waited=0 marker='__FM_PSMUX_BASH_READY__'
  psmux send-keys -t "$target" "& '$FM_PSMUX_BASH' -l" Enter 2>/dev/null || return 1
  sleep "$FM_PSMUX_SHELL_SETTLE"
  psmux send-keys -t "$target" "echo $marker-ok" Enter 2>/dev/null || return 1
  while [ "$waited" -lt "$FM_PSMUX_SHELL_TIMEOUT" ]; do
    # The echoed COMMAND also contains the marker, so match the OUTPUT form
    # ("<marker>-ok" on a line of its own) rather than the marker alone.
    if fm_backend_psmux_capture "$target" 40 2>/dev/null | grep -qx -- "$marker-ok"; then
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
    # RE-SEND the probe, do not merely keep waiting for the first one. Keys sent
    # during the PowerShell->bash handoff are SWALLOWED (verified empirically:
    # ~1 in 3 new-window panes shows bash's prompt up and healthy while the
    # marker echo sent 1-2s after the launch simply never ran - and a re-sent
    # probe recovered 4/4 wedges). A marker that was never typed can never be
    # echoed, so a wait-only loop turns a lost keystroke into a spawn failure.
    # Re-echoing into a live bash is idempotent and harmless.
    if [ $((waited % 5)) -eq 0 ]; then
      psmux send-keys -t "$target" "echo $marker-ok" Enter 2>/dev/null || true
    fi
  done
  echo "error: psmux pane $target did not reach a POSIX shell within ${FM_PSMUX_SHELL_TIMEOUT}s (tried '$FM_PSMUX_BASH'; set FM_PSMUX_BASH if Git Bash lives elsewhere)" >&2
  return 1
}

# fm_backend_psmux_create_task: create <window-name> in <session> at <proj-abs>,
# refusing a duplicate, bootstrap it into Git Bash, and print its stable window id.
#
# The id is READ BACK with display-message instead of taken from `new-window -P -F`
# (difference 1), which would silently hand back an empty string - and an empty
# target is not an error to psmux, it is a target that resolves to whatever pane
# happens to be active. That is exactly the failure mode the tmux adapter's window
# id exists to prevent, so it must not be re-introduced here.
fm_backend_psmux_create_task() {  # <session> <window-name> <proj-abs> -> prints window id
  local ses=$1 wname=$2 proj_abs=$3 wid native
  if psmux list-windows -t "$ses" -F '#{window_name}' 2>/dev/null | grep -qx "$wname"; then
    echo "error: window $ses:$wname already exists" >&2
    return 1
  fi
  # psmux accepts either flavor for -c and normalizes internally; hand it the
  # native one so nothing depends on its POSIX-path handling.
  native=$(cygpath -w "$proj_abs" 2>/dev/null || printf '%s' "$proj_abs")
  psmux new-window -d -t "$ses:" -n "$wname" -c "$native" || return 1
  wid=$(psmux display-message -p -t "$ses:$wname" '#{window_id}' 2>/dev/null)
  case "$wid" in
    ''|*[!@0-9]*)
      echo "error: psmux created $ses:$wname but reported no window id" >&2
      psmux kill-window -t "$ses:$wname" 2>/dev/null || true
      return 1
      ;;
  esac
  fm_backend_psmux_bootstrap_shell "$wid" || {
    psmux kill-window -t "$wid" 2>/dev/null || true
    return 1
  }
  printf '%s\n' "$wid"
}

fm_backend_psmux_resolve_bare_selector() {  # <name>
  local name=$1
  psmux list-windows -a -F '#{session_name}:#{window_name}' 2>/dev/null | grep -m1 ":$name\$" \
    || { echo "error: no window named $name" >&2; return 1; }
}

# fm_backend_psmux_agent_alive: same classifier as the tmux adapter, plus the two
# Windows shells. `powershell`/`pwsh` MUST count as a bare shell (i.e. `dead`):
# a task pane whose agent has exited falls back to its PowerShell prompt, and
# leaving that unclassified would report `unknown` - which the session-start
# secondmate-liveness sweep never acts on, so a dead supervisor would never be
# respawned.
fm_backend_psmux_agent_alive() {  # <target>
  local target=$1 comm
  comm=$(fm_backend_psmux_current_command "$target") || { printf 'unknown'; return 0; }
  comm=${comm#-}
  comm=${comm%.exe}
  case "$comm" in
    '') printf 'unknown' ;;
    *claude*|*codex*|*opencode*|*grok*) printf 'alive' ;;
    zsh|bash|sh|dash|ash|ksh|mksh|tcsh|csh|fish|powershell|pwsh|cmd) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}
