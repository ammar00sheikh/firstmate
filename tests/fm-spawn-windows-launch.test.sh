#!/usr/bin/env bash
# tests/fm-spawn-windows-launch.test.sh - Windows cmd.exe claude launch shape.
#
# On Windows the pane shell after `treehouse get` is cmd.exe (sometimes bash),
# so fm-spawn's POSIX claude launch line ('export GOTMPDIR=...', 'VAR=x claude
# "$(...)"') silently fails while the spawn still reports success. The fix
# types a `cmd /c "set "VAR=..." & claude ..."` line that parses in cmd.exe,
# bash, and PowerShell, launches claude BARE, and delivers the brief as a
# verified pointer message once the composer is ready. This suite runs the
# real fm-spawn against a logging fake tmux with the host answer pinned
# (FM_SPAWN_UNAME) and asserts the typed bytes: the Windows launch shape, the
# skipped POSIX export, the pointer delivery, and - control - that a POSIX
# host still types the classic launch untouched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-windows-launch)

# Fake tmux: logs every invocation to FM_FAKE_TMUX_LOG, answers
# pane_current_path with FM_FAKE_PANE_PATH, and answers capture-pane with a
# bordered empty composer so the claude readiness gate and the submit
# verification both see a ready, cleared composer.
make_win_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "tmux $*" >> "${FM_FAKE_TMUX_LOG:?FM_FAKE_TMUX_LOG unset}"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *capture-pane*)
    printf '%s\n' '╭──────────────╮'
    printf '%s\n' '│ >            │'
    printf '%s\n' '╰──────────────╯'
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window|set-window-option) exit 0 ;;
  send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

make_case() {  # <name> <id>
  local name=$1 id=$2 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_win_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'claude\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  mkdir -p "$home/data/$id"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
  TMUX_LOG="$CASE_DIR/tmux-log"
  : > "$TMUX_LOG"
}

run_spawn() {  # <id> <pinned-uname> [extra-spawn-args...]
  local id=$1 pinned=$2
  shift 2
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_SPAWN_UNAME="$pinned" \
    FM_CLAUDE_WIN_READY_POLLS=3 FM_CLAUDE_WIN_POLL_INTERVAL=0 \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_TMUX_LOG="$TMUX_LOG" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" "$@" 2>&1
}

test_windows_launch_is_cmd_compatible() {
  local rec id out status cmd_line gotmp_clause
  id=winlaunch-cmd-z1
  rec=$(make_case win-cmd "$id")
  read_case "$rec"

  out=$(run_spawn "$id" MINGW64_NT-10.0)
  status=$?
  expect_code 0 "$status" "spawn should succeed on the pinned Windows host"
  assert_contains "$out" "spawned $id" "spawn did not report success"

  assert_grep 'cmd /c "set "GOTMPDIR=' "$TMUX_LOG" \
    "the typed launch must be the cmd /c form carrying GOTMPDIR"
  # The GOTMPDIR clause sits in an UNQUOTED span once bash collapses the
  # quote pairs, where backslashes are escape characters and get eaten; the
  # embedded path must be the forward-slash mixed form.
  cmd_line=$(grep -F 'cmd /c' "$TMUX_LOG" || true)
  [ -n "$cmd_line" ] || fail "no cmd /c launch line was typed"
  gotmp_clause=${cmd_line#*GOTMPDIR=}
  gotmp_clause=${gotmp_clause%%&*}
  case "$gotmp_clause" in
    *\\*) fail "the GOTMPDIR clause must not carry backslashes (got: $gotmp_clause)" ;;
  esac
  case "$gotmp_clause" in
    */*) ;;
    *) fail "the GOTMPDIR clause must carry a forward-slash path (got: $gotmp_clause)" ;;
  esac
  assert_grep 'set "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false" & ' "$TMUX_LOG" \
    "the cmd launch must carry the ghost-text env prefix as a set clause"
  assert_grep 'claude --dangerously-skip-permissions' "$TMUX_LOG" \
    "the cmd launch must still launch claude with permissions skipped"
  assert_no_grep 'export GOTMPDIR' "$TMUX_LOG" \
    "the POSIX export line must not be typed into a cmd.exe pane"
  assert_no_grep 'encode launch-brief' "$TMUX_LOG" \
    "the cmd launch must not carry the POSIX command-substituted brief"
  assert_grep 'Read the brief at' "$TMUX_LOG" \
    "the brief must arrive as a pointer message after the composer is ready"
  pass "Windows host types a cmd.exe-compatible claude launch and delivers a brief pointer"
}

test_posix_launch_is_unchanged() {
  local rec id out status
  id=winlaunch-posix-z2
  rec=$(make_case posix-control "$id")
  read_case "$rec"

  out=$(run_spawn "$id" Linux)
  status=$?
  expect_code 0 "$status" "spawn should succeed on the pinned POSIX host"
  assert_contains "$out" "spawned $id" "spawn did not report success"

  assert_grep 'export GOTMPDIR=' "$TMUX_LOG" \
    "a POSIX host must still export GOTMPDIR into the pane"
  assert_grep 'CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude' "$TMUX_LOG" \
    "a POSIX host must keep the classic env-prefixed claude launch"
  assert_grep 'encode launch-brief' "$TMUX_LOG" \
    "a POSIX host must keep the command-substituted launch brief"
  assert_no_grep 'cmd /c' "$TMUX_LOG" \
    "a POSIX host must never type the cmd.exe launch"
  assert_no_grep 'Read the brief at' "$TMUX_LOG" \
    "a POSIX host must not use the pointer delivery"
  pass "POSIX host launch behavior is byte-identical to the classic template"
}

# The tri-shell line treats shell_quote's POSIX single quotes as literal argv
# bytes in every target shell, so a non-default model/effort must land as raw
# flag words with no quoting anywhere on the typed cmd line.
test_windows_launch_model_effort_flags_are_raw() {
  local rec id out status cmd_line
  id=winlaunch-model-z4
  rec=$(make_case win-model "$id")
  read_case "$rec"

  out=$(run_spawn "$id" MINGW64_NT-10.0 --model opus --effort high)
  status=$?
  expect_code 0 "$status" "spawn should succeed with a non-default model on the pinned Windows host"
  assert_contains "$out" "spawned $id" "spawn did not report success"

  assert_grep 'claude --dangerously-skip-permissions --model opus --effort high' "$TMUX_LOG" \
    "the cmd launch must carry the raw model and effort flag words"
  cmd_line=$(grep -F 'cmd /c' "$TMUX_LOG" || true)
  [ -n "$cmd_line" ] || fail "no cmd /c launch line was typed"
  case "$cmd_line" in
    *"'"*) fail "the typed cmd line must not carry POSIX single quotes (got: $cmd_line)" ;;
  esac
  pass "Windows launch embeds model/effort flags without POSIX quoting"
}

# A raw launch command is the escape hatch's documented contract: it must
# reach the pane verbatim even when it names claude on a Windows host, never
# replaced by the rebuilt canonical cmd launch.
test_windows_raw_launch_command_wins_verbatim() {
  local rec id out status raw
  id=winlaunch-raw-z3
  rec=$(make_case win-raw "$id")
  read_case "$rec"
  raw='MY_FLAG=1 claude --my-custom-experiment'

  out=$(run_spawn "$id" MINGW64_NT-10.0 "$raw")
  status=$?
  expect_code 0 "$status" "spawn should succeed for a raw launch command"
  assert_contains "$out" "spawned $id" "spawn did not report success"

  assert_grep "$raw" "$TMUX_LOG" \
    "the raw launch command must reach the pane verbatim"
  assert_no_grep 'cmd /c' "$TMUX_LOG" \
    "a raw launch command must never be replaced by the rebuilt cmd launch"
  assert_grep 'export GOTMPDIR=' "$TMUX_LOG" \
    "a raw launch keeps the classic separate GOTMPDIR export"
  pass "Windows host passes a raw captain-supplied launch command through verbatim"
}

test_windows_launch_is_cmd_compatible
test_posix_launch_is_unchanged
test_windows_launch_model_effort_flags_are_raw
test_windows_raw_launch_command_wins_verbatim

echo "# all fm-spawn-windows-launch tests passed"
