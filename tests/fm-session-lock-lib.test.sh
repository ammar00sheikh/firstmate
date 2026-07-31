#!/usr/bin/env bash
# tests/fm-session-lock-lib.test.sh - harness ancestry identity conformance.
#
# bin/fm-session-lock-lib.sh resolves which verified-harness process owns a
# session and whether a stored lock pid is a live harness. This suite pins
# both row sources behind the shared matching policy:
#   - POSIX: a fake `ps` serving -o comm=/args=/ppid= from a table proves the
#     classic walk (innermost non-claude match wins; contiguous claude chain
#     extends outward) is unchanged.
#   - Windows (msys): a fake proc root (FM_SESSION_LOCK_PROC_ROOT) plus a fake
#     `powershell` prove the two-segment walk - msys ancestors through /proc,
#     then the native Win32_Process chain - and that Windows process names
#     match with their .exe suffix stripped (pi.exe must satisfy ^pi$).
# The fakes answer through the same environment contract the real PowerShell
# programs use (FM_SESSION_LOCK_WINPID / FM_SESSION_LOCK_PID), so the test
# exercises the lib's real call surface, not its internals.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-lock-lib-tests)

# --- POSIX walk through a fake ps table -------------------------------------
#
# Table columns: pid ppid comm args. The leaf is this test shell's own $$ so
# the walk starts from a real pid.

POSIX_FAKEBIN="$TMP_ROOT/posix-fakebin"
mkdir -p "$POSIX_FAKEBIN"
PS_TABLE="$TMP_ROOT/ps-table"
cat > "$POSIX_FAKEBIN/ps" <<'EOF'
#!/usr/bin/env bash
# Fake ps: supports -o comm=|args=|ppid= -p <pid> from $FM_FAKE_PS_TABLE.
field=""; pid=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift; field=$1 ;;
    -p) shift; pid=$1 ;;
  esac
  shift
done
[ -n "$field" ] && [ -n "$pid" ] || exit 1
while read -r t_pid t_ppid t_comm t_args; do
  if [ "$t_pid" = "$pid" ]; then
    case "$field" in
      comm=) printf '%s\n' "$t_comm" ;;
      ppid=) printf '%s\n' "$t_ppid" ;;
      args=) printf '%s\n' "$t_args" ;;
    esac
    exit 0
  fi
done < "$FM_FAKE_PS_TABLE"
exit 1
EOF
chmod +x "$POSIX_FAKEBIN/ps"

# run_posix_case <table-file> <snippet>: run <snippet> in a fresh bash with
# the fake ps on PATH. The literal LEAF pid in the table is rewritten to that
# bash's own $$ so the walk starts from the process actually calling the lib.
run_posix_case() {
  local table=$1
  shift
  FM_FAKE_PS_TABLE_SRC=$table FM_TEST_TMP=$TMP_ROOT FM_SESSION_LOCK_UNAME=Linux \
    PATH="$POSIX_FAKEBIN:$PATH" bash -c '
      FM_FAKE_PS_TABLE=$(mktemp "$FM_TEST_TMP/ps-table-live.XXXXXX")
      sed "s/^LEAF/$$/" "$FM_FAKE_PS_TABLE_SRC" > "$FM_FAKE_PS_TABLE"
      export FM_FAKE_PS_TABLE
      . "$1/bin/fm-session-lock-lib.sh"
      shift
      eval "$1"
    ' _ "$ROOT" "$@"
}

{
  printf 'LEAF 800 bash bash tests/fm-session-lock-lib.test.sh\n'
  printf '800 700 pi pi --engine\n'
  printf '700 600 pi-signed pi-signed launch\n'
  printf '600 1 alacritty alacritty\n'
} > "$PS_TABLE"
out=$(run_posix_case "$PS_TABLE" fm_harness_ancestry_pid)
[ "$out" = 800 ] || fail "POSIX: innermost non-claude harness wins (got: $out)"
pass "POSIX walk: innermost non-claude harness match wins"

{
  printf 'LEAF 800 bash bash tests/fm-session-lock-lib.test.sh\n'
  printf '800 700 claude claude --inner\n'
  printf '700 600 claude claude --outer\n'
  printf '600 500 wezterm wezterm\n'
  printf '500 1 claude claude --unrelated-session\n'
} > "$PS_TABLE"
out=$(run_posix_case "$PS_TABLE" fm_harness_ancestry_pid)
[ "$out" = 700 ] || fail "POSIX: contiguous claude chain extends to its outermost pid, never past a gap (got: $out)"
pass "POSIX walk: contiguous claude chain stops at the first non-claude gap"

printf 'LEAF 1 claude claude\n' > "$PS_TABLE"
run_posix_case "$PS_TABLE" 'fm_harness_pid_alive $$' \
  || fail "POSIX: a live pid whose comm is a harness must read alive"
pass "POSIX liveness: live harness pid reads alive"

run_posix_case "$PS_TABLE" 'fm_harness_pid_alive 999999999' \
  && fail "POSIX: a dead pid must not read alive"
pass "POSIX liveness: dead pid rejected"

# --- Windows two-segment walk ----------------------------------------------
#
# Fake proc tree: this shell ($$, winpid 5000) under an msys parent (msys pid
# 900, winpid 4900) whose msys ppid is 1 - the top of the msys segment. The
# fake powershell then serves the native segment from winpid 4900 upward:
# bash.exe -> node.exe (claude in argv) -> claude.exe -> cmd.exe. The
# expected harness pid is 3900: the node.exe row starts the contiguous
# claude chain and claude.exe extends it; cmd.exe ends it.

WIN_FAKEBIN="$TMP_ROOT/win-fakebin"
mkdir -p "$WIN_FAKEBIN"
cat > "$WIN_FAKEBIN/ps" <<'EOF'
#!/usr/bin/env bash
# msys ps: rejects -o like the real one.
case "$*" in *-o*) echo "ps: unknown option -- o" >&2; exit 1 ;; esac
exit 0
EOF
chmod +x "$WIN_FAKEBIN/ps"
cat > "$WIN_FAKEBIN/powershell" <<'EOF'
#!/usr/bin/env bash
# Fake PowerShell honoring the lib's environment contract: a walk request
# carries FM_SESSION_LOCK_WINPID, a single-process probe FM_SESSION_LOCK_PID.
if [ -n "${FM_SESSION_LOCK_WINPID:-}" ]; then
  [ "$FM_SESSION_LOCK_WINPID" = 4900 ] || exit 0
  printf '4900\tbash.exe\tC:\\msys\\bash.exe\n'
  printf '4000\tnode.exe\tnode C:\\npm\\claude.cmd --session\n'
  printf '3900\tclaude.exe\tclaude --resume\n'
  printf '3800\tcmd.exe\tC:\\WINDOWS\\cmd.exe\n'
  exit 0
fi
# A single-process probe answers with the real program's contract: an "ok"
# sentinel line whenever the query itself succeeded, then the row if the pid
# has one. Pid 6600 simulates a failed CIM query: no sentinel, no row.
case "${FM_SESSION_LOCK_PID:-}" in
  6600) exit 1 ;;
  3900) printf 'ok\n3900\tclaude.exe\tclaude --resume\n' ;;
  4100) printf 'ok\n4100\tpi.exe\tpi --engine\n' ;;
  3800) printf 'ok\n3800\tcmd.exe\tC:\\WINDOWS\\cmd.exe\n' ;;
  *) printf 'ok\n' ;;
esac
exit 0
EOF
chmod +x "$WIN_FAKEBIN/powershell"

FAKE_PROC="$TMP_ROOT/proc"
mkdir -p "$FAKE_PROC/LEAF" "$FAKE_PROC/900"
printf '5000\n' > "$FAKE_PROC/LEAF/winpid"
printf '/usr/bin/bash\n' > "$FAKE_PROC/LEAF/exename"
printf 'bash\0tests\0' > "$FAKE_PROC/LEAF/cmdline"
printf '900\n' > "$FAKE_PROC/LEAF/ppid"
printf '4900\n' > "$FAKE_PROC/900/winpid"
printf '/usr/bin/bash\n' > "$FAKE_PROC/900/exename"
printf 'bash\0' > "$FAKE_PROC/900/cmdline"
printf '1\n' > "$FAKE_PROC/900/ppid"

# run_win_case <snippet>: run <snippet> in a fresh bash on a pinned Windows
# host with the fake proc root and fake powershell. The LEAF proc entry is
# copied to that bash's own $$ so the msys segment starts from the caller.
run_win_case() {
  FM_FAKE_PROC=$FAKE_PROC FM_SESSION_LOCK_UNAME=MINGW64_NT-10.0 \
    FM_SESSION_LOCK_PROC_ROOT=$FAKE_PROC PATH="$WIN_FAKEBIN:$PATH" bash -c '
      rm -rf "$FM_FAKE_PROC/$$"
      cp -r "$FM_FAKE_PROC/LEAF" "$FM_FAKE_PROC/$$"
      . "$1/bin/fm-session-lock-lib.sh"
      shift
      eval "$1"
    ' _ "$ROOT" "$@"
}

out=$(run_win_case fm_harness_ancestry_pid)
[ "$out" = 3900 ] || fail "Windows: two-segment walk resolves the outermost contiguous claude pid (got: $out)"
pass "Windows walk: msys /proc segment hands off to the native chain and finds the harness"

run_win_case "fm_harness_pid_alive 3900" \
  || fail "Windows: a live claude.exe pid must read alive"
pass "Windows liveness: claude.exe matches with .exe stripped"

run_win_case "fm_harness_pid_alive 4100" \
  || fail "Windows: pi.exe must satisfy the anchored ^pi\$ pattern once .exe is stripped"
pass "Windows liveness: pi.exe satisfies the anchored harness pattern"

run_win_case "fm_harness_pid_alive 3800" \
  && fail "Windows: cmd.exe must not read as a harness"
pass "Windows liveness: non-harness process rejected"

run_win_case "fm_harness_pid_alive 7777" \
  && fail "Windows: a pid with no Win32_Process row must read dead"
pass "Windows liveness: missing process rejected"

run_win_case "fm_harness_pid_alive 6600" \
  || fail "Windows: a failed liveness query must fail closed and read alive"
pass "Windows liveness: query failure fails closed as alive"

echo "fm-session-lock-lib tests passed"
