#!/usr/bin/env bash
# tests/fm-backend-psmux.test.sh - the psmux adapter against the REAL binary.
#
# The two properties worth real-process coverage are the ones that fail SILENTLY on
# psmux (it returns exit 0 for all of them), so no amount of rc-checking would catch
# a regression:
#   - the window id must be read back after creation (`new-window -P -F` prints
#     nothing), and the pane must reach a POSIX shell (panes are PowerShell);
#   - a DEAD target must be refused, because psmux resolves one to the ACTIVE
#     window - an unguarded send would be misdelivered into another pane.
# docs/psmux-backend.md owns the full evidence.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v psmux >/dev/null 2>&1 || { echo "skip: psmux not found"; exit 0; }

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SES="fm-psmux-test-$$"

cleanup() { psmux kill-session -t "$SES" 2>/dev/null || true; }
trap cleanup EXIT

# shellcheck source=bin/fm-backend.sh
. "$ROOT_DIR/bin/fm-backend.sh"
fm_backend_source psmux || { echo "not ok - could not source the psmux adapter"; exit 1; }

test_psmux_is_known_and_spawn_capable() {
  fm_backend_is_known psmux || fail "psmux is not in FM_BACKEND_KNOWN"
  fm_backend_validate_spawn psmux >/dev/null 2>&1 || fail "psmux is not spawn-capable"
  pass "psmux is a known, spawn-capable backend"
}

test_psmux_detect_beats_the_tmux_shim() {
  # psmux sets $TMUX inside its own panes as a compatibility shim. If $TMUX won,
  # firstmate inside psmux would select the tmux adapter and shell out to a binary
  # that does not exist on Windows. PSMUX_SESSION must win.
  local got
  got=$(TMUX="/tmp/psmux-1/default,1,0" PSMUX_SESSION="s0" bash -c \
    ". '$ROOT_DIR/bin/fm-backend.sh' >/dev/null 2>&1; fm_backend_detect")
  [ "$got" = psmux ] || fail "detect chose '$got' with PSMUX_SESSION set alongside psmux's \$TMUX shim; expected psmux"
  # A real tmux (no PSMUX_SESSION) must still resolve to tmux.
  got=$(env -u PSMUX_SESSION TMUX="/tmp/tmux-1/default,1,0" bash -c \
    ". '$ROOT_DIR/bin/fm-backend.sh' >/dev/null 2>&1; fm_backend_detect")
  [ "$got" = tmux ] || fail "detect chose '$got' for a real tmux marker; expected tmux"
  pass "PSMUX_SESSION outranks psmux's \$TMUX compatibility shim, and real tmux still detects as tmux"
}

test_psmux_is_the_windows_platform_default() {
  # Auto-detection only fires for a firstmate ALREADY inside a psmux pane. A
  # firstmate launched from a plain Windows terminal falls through to the platform
  # default, and defaulting that to tmux would shell out to a binary that does not
  # exist on Windows at all.
  local got
  got=$(env -u FM_BACKEND -u TMUX -u PSMUX_SESSION -u HERDR_ENV -u CMUX_WORKSPACE_ID \
    bash -c ". '$ROOT_DIR/bin/fm-backend.sh' >/dev/null 2>&1; fm_backend_platform_default")
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      [ "$got" = psmux ] || fail "Windows platform default is '$got'; expected psmux (tmux has no native Windows binary)" ;;
    *)
      [ "$got" = tmux ] || fail "non-Windows platform default is '$got'; expected tmux" ;;
  esac

  # An explicit setting must still outrank the platform default.
  got=$(env -u TMUX -u PSMUX_SESSION FM_BACKEND=tmux \
    bash -c ". '$ROOT_DIR/bin/fm-backend.sh' >/dev/null 2>&1; fm_backend_name")
  [ "$got" = tmux ] || fail "FM_BACKEND=tmux did not outrank the platform default (got '$got')"

  # And the meta compatibility contract must NOT shift with the default: a task
  # meta with no backend= line still means tmux, because fm-spawn.sh writes an
  # explicit backend= for every non-tmux backend (so a psmux task always records one).
  local meta
  meta=$(mktemp)
  printf 'window=x\n' > "$meta"
  got=$(fm_backend_of_meta "$meta")
  rm -f "$meta"
  [ "$got" = tmux ] || fail "a meta with no backend= resolved to '$got'; the compat contract requires tmux"
  pass "psmux is the Windows platform default, explicit settings still win, and the backend= meta contract is unchanged"
}

test_psmux_create_reads_back_id_and_reaches_posix_shell() {
  local wid cmd path out i
  psmux new-session -d -s "$SES" >/dev/null 2>&1 || fail "could not create psmux session"
  wid=$(fm_backend_psmux_create_task "$SES" "fm-probe" "$ROOT_DIR") \
    || fail "create_task failed"
  # `new-window -P -F` prints nothing on psmux; an empty id is not an error to
  # psmux, it is a target that resolves to whatever pane is active.
  case "$wid" in
    @[0-9]*) ;;
    *) fail "create_task did not read back a window id (got '$wid')" ;;
  esac

  # Panes are PowerShell; the adapter must have handed over to Git Bash, or every
  # POSIX command fm-spawn.sh sends next would be run by PowerShell.
  cmd=$(fm_backend_psmux_current_command "$wid")
  [ "$cmd" = bash ] || fail "pane did not reach a POSIX shell (pane_current_command='$cmd')"

  # ...and a POSIX command must actually run in it.
  fm_backend_psmux_send_text_line "$wid" 'echo FM_PSMUX_POSIX_OK' || fail "send_text_line failed"
  i=0
  while [ "$i" -lt 20 ]; do
    out=$(fm_backend_psmux_capture "$wid" 30 2>/dev/null || true)
    printf '%s\n' "$out" | grep -qx FM_PSMUX_POSIX_OK && break
    sleep 1
    i=$((i + 1))
  done
  printf '%s\n' "$out" | grep -qx FM_PSMUX_POSIX_OK || fail "POSIX command did not run in the pane"

  # pane_current_path must be POSIX, not psmux's native E:\... form.
  path=$(fm_backend_psmux_current_path "$wid")
  case "$path" in
    /*) ;;
    *) fail "current_path was not normalized to POSIX (got '$path')" ;;
  esac

  # Bounded capture: psmux ignores `-S -<n>`, so the adapter must bound it.
  [ "$(fm_backend_psmux_capture "$wid" 3 | wc -l)" -le 3 ] || fail "capture was not bounded to 3 lines"

  PROBE_WID=$wid
  pass "create_task reads back a window id, reaches a POSIX shell, normalizes the path, and bounds capture"
}

test_psmux_dead_target_is_refused_not_misdelivered() {
  # THE safety property. psmux resolves a dead target to the ACTIVE window, so an
  # unguarded op would not merely read stale state - it would type into someone
  # else's pane.
  local wid=$PROBE_WID leaked i=0
  fm_backend_psmux_kill "$wid"
  while [ "$i" -lt 10 ] && fm_backend_psmux_target_ready "$wid"; do
    sleep 1
    i=$((i + 1))
  done

  fm_backend_psmux_target_ready "$wid" && fail "target_ready reported a killed window as alive"
  fm_backend_psmux_capture "$wid" 5 >/dev/null 2>&1 && fail "capture succeeded on a dead target"
  fm_backend_psmux_send_text_line "$wid" 'FM_PSMUX_LEAK' 2>/dev/null && fail "send_text_line succeeded on a dead target"
  fm_backend_psmux_send_literal "$wid" 'FM_PSMUX_LEAK' 2>/dev/null && fail "send_literal succeeded on a dead target"
  [ "$(fm_backend_psmux_composer_state "$wid" 2>/dev/null)" = unknown ] \
    || fail "composer_state did not report unknown for a dead target"
  [ "$(fm_backend_psmux_send_text_submit "$wid" 'FM_PSMUX_LEAK' 1 1 1 2>/dev/null)" = send-failed ] \
    || fail "send_text_submit did not report send-failed for a dead target"
  [ -z "$(fm_backend_psmux_current_path "$wid" 2>/dev/null)" ] \
    || fail "current_path returned a path for a dead target (it would be the ACTIVE pane's)"

  # The real assertion: nothing reached the surviving pane.
  leaked=$(psmux capture-pane -p -t "$SES:" 2>/dev/null | grep -c 'FM_PSMUX_LEAK' || true)
  [ "$leaked" -eq 0 ] || fail "a send to a DEAD target was misdelivered into the active pane ($leaked hits)"
  pass "every op refuses a dead target, and nothing is misdelivered to the active pane"
}

test_psmux_is_known_and_spawn_capable
test_psmux_detect_beats_the_tmux_shim
test_psmux_is_the_windows_platform_default
test_psmux_create_reads_back_id_and_reaches_posix_shell
test_psmux_dead_target_is_refused_not_misdelivered
