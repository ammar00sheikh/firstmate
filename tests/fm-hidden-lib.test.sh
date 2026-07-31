#!/usr/bin/env bash
# tests/fm-hidden-lib.test.sh - no-flash native-helper runner conformance.
#
# bin/fm-hidden-lib.sh must be a pure pass-through everywhere except a gated
# msys background context: POSIX hosts execute directly, the FM_HIDDEN_NATIVE
# gate controls whether command shadows exist at all, and a Windows host with
# no wscript/cygpath still executes directly instead of failing. Every scenario
# runs in a fresh bash process with the gate passed through the environment,
# exactly how background parents hand it to child scripts. The real wscript
# hidden path is exercised end-to-end only when this suite itself runs on a
# Windows host with wscript available (a smoke section, skipped elsewhere),
# because no fake can prove console-window behavior.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-hidden-lib-tests)

# tests/lib.sh disables the wrapper suite-wide; this suite is the one place
# that exercises it, so re-enable. The disable-specific case below overrides
# per-call.
export FM_HIDDEN_DISABLE=0

# run_lib_case <script-body>: source the lib in a fresh bash and run the body.
run_lib_case() {
  bash -c ". \"\$1/bin/fm-hidden-lib.sh\"; $2" _ "$ROOT"
}

# --- POSIX pass-through -----------------------------------------------------

out=$(FM_HIDDEN_UNAME=Linux run_lib_case _ "fm_hidden_run printf '%s-%s' alpha beta")
[ "$out" = "alpha-beta" ] || fail "POSIX pass-through preserves stdout (got: $out)"
pass "POSIX pass-through preserves stdout and args"

rc=0
FM_HIDDEN_UNAME=Linux run_lib_case _ "fm_hidden_run false" || rc=$?
[ "$rc" -ne 0 ] || fail "POSIX pass-through must propagate a nonzero exit"
pass "POSIX pass-through propagates exit status"

# --- gate controls shadow definition ---------------------------------------

declared=$(FM_HIDDEN_UNAME=MINGW64_NT-10.0 run_lib_case _ "declare -F git tmux gh 2>/dev/null || true")
[ -z "$declared" ] || fail "no shadows without the FM_HIDDEN_NATIVE gate (got: $declared)"
pass "no shadows defined without the gate, even on a Windows host"

declared=$(FM_HIDDEN_NATIVE=1 FM_HIDDEN_UNAME=Linux run_lib_case _ "declare -F git tmux gh 2>/dev/null || true")
[ -z "$declared" ] || fail "no shadows on a POSIX host, even with the gate (got: $declared)"
pass "no shadows defined on a POSIX host, even with the gate"

declared=$(FM_HIDDEN_NATIVE=1 FM_HIDDEN_UNAME=MINGW64_NT-10.0 run_lib_case _ \
  "declare -F git tmux gh glab herdr curl powershell tasklist 2>/dev/null | wc -l")
[ "$(printf '%s' "$declared" | tr -d '[:space:]')" = 8 ] \
  || fail "gate + Windows host defines all eight shadows (got: $declared)"
pass "gate + Windows host defines the eight native shadows"

declared=$(FM_HIDDEN_NATIVE=1 FM_HIDDEN_DISABLE=1 FM_HIDDEN_UNAME=MINGW64_NT-10.0 run_lib_case _ \
  "declare -F git tmux gh 2>/dev/null || true")
[ -z "$declared" ] || fail "FM_HIDDEN_DISABLE=1 must suppress shadows (got: $declared)"
pass "FM_HIDDEN_DISABLE=1 suppresses shadows"

# --- shadows fall back to direct execution when wscript is unavailable ------
#
# A fake `git` on a minimal PATH proves the shadow resolves through `command`
# to the real binary (no self-recursion) and round-trips stdout and the exit
# status even when the hidden path's tools are missing.

FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/git" <<'EOF'
#!/bin/sh
echo "fake-git:$*"
exit 3
EOF
chmod +x "$FAKEBIN/git"

out=$(FM_HIDDEN_NATIVE=1 FM_HIDDEN_UNAME=MINGW64_NT-10.0 run_lib_case _ "
  PATH=\"$FAKEBIN:/usr/bin:/bin\"
  export PATH
  hash -r
  if command -v wscript >/dev/null 2>&1; then
    echo SKIP-wscript-on-path
  else
    git status --short
    echo rc=\$?
  fi
")
if [ "$out" = "SKIP-wscript-on-path" ]; then
  pass "SKIP: wscript reachable from minimal PATH; fallback case not provable here"
else
  assert_contains "$out" "fake-git:status --short" "shadow falls back to the real command"
  assert_contains "$out" "rc=3" "shadow fallback propagates the exit status"
  pass "shadow falls back to direct execution without wscript and keeps the exit status"
fi

# --- hidden-path smoke (Windows hosts only) ---------------------------------

case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*)
    if command -v wscript >/dev/null 2>&1 && command -v cygpath >/dev/null 2>&1; then
      out=$(run_lib_case _ "fm_hidden_run git --version") \
        || fail "hidden-path smoke: fm_hidden_run git --version failed"
      assert_contains "$out" "git version" "hidden path returns real stdout"
      rc=0
      run_lib_case _ "fm_hidden_run git -C \"$TMP_ROOT\" rev-parse HEAD >/dev/null 2>&1" || rc=$?
      [ "$rc" -ne 0 ] || fail "hidden-path smoke: nonzero exit must propagate"
      pass "hidden-path smoke: wscript round-trips stdout and exit status"
    else
      pass "SKIP hidden-path smoke: wscript/cygpath unavailable"
    fi
    ;;
  *)
    pass "SKIP hidden-path smoke: not a Windows host"
    ;;
esac

echo "fm-hidden-lib tests passed"
