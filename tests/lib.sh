#!/usr/bin/env bash
# tests/lib.sh - shared primitives for firstmate behavior tests.
#
# Source this from a test file:
#   # shellcheck source=tests/lib.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# It provides the boilerplate every test file used to re-roll: ok/not-ok
# reporters, a self-cleaning temp root, fakebin/PATH-shim helpers, deterministic
# git identity and fixture builders, state/<id>.meta writers, and the common
# string/exit-code/file assertions. It deliberately does NOT bundle the
# behavior-specific fake tmux/treehouse/no-mistakes mocks: those encode terminal
# and lifecycle assumptions that differ per suite and belong with the tests that
# own them.
#
# ROOT is exported as the firstmate repo root (this file lives in tests/), so a
# sourcing test can use "$ROOT/bin/..." without recomputing it.

# Idempotent guard: behavior-area helper files (secondmate-helpers.sh,
# wake-helpers.sh) source this library for ROOT/fail/pass, and the test that
# includes them may also source it directly. Re-sourcing must not wipe the
# registered-cleanup array or reset state.
if [ -n "${FM_TEST_LIB_SOURCED:-}" ]; then
  return 0
fi
FM_TEST_LIB_SOURCED=1

# Resolve the repo root from this library's own location. Consumed by sourcing
# test files, not by this library, so it reads as "unused" here.
# shellcheck disable=SC2034
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- reporters --------------------------------------------------------------

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

# --- self-cleaning temp root ------------------------------------------------
#
# fm_test_tmproot <prefix> echoes a fresh temp dir and registers it for removal
# on EXIT. The first call installs the cleanup trap. A test file that needs
# extra teardown (e.g. killing a daemon) should define its own EXIT trap and
# call fm_test_cleanup from inside it so registered dirs are still removed.

FM_TEST_CLEANUP_DIRS=()

fm_test_cleanup() {
  local d
  for d in "${FM_TEST_CLEANUP_DIRS[@]:-}"; do
    [ -n "$d" ] && rm -rf "$d"
  done
}

fm_test_tmproot() {
  local prefix=${1:-fm-test} root
  root=$(mktemp -d "${TMPDIR:-/tmp}/${prefix}.XXXXXX")
  if [ "${#FM_TEST_CLEANUP_DIRS[@]}" -eq 0 ]; then
    trap fm_test_cleanup EXIT
  fi
  FM_TEST_CLEANUP_DIRS+=("$root")
  printf '%s\n' "$root"
}

# --- fakebin / PATH shims ---------------------------------------------------
#
# fm_fakebin <dir> creates <dir>/fakebin and echoes it; prepend it to PATH to
# shadow real tools with stubs. fm_fake_exit0 drops trivial exit-0 stubs for the
# named tools into a fakebin dir.

# The fixtures call `jq` themselves (extracting keys, asserting on snapshot fields),
# so they need the same CR-stripping wrapper the product uses. Windows jq is a native
# binary and emits CRLF; bash does not treat CR as whitespace, so `for k in $(jq -r
# 'keys[]')` yields "schema<CR>" and every comparison against it silently fails. No-op
# on POSIX.
# shellcheck source=bin/fm-jq-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)/fm-jq-lib.sh"

# fm_path_posix: git is a native binary and answers in native paths (C:/Users/...), while
# the shell answers in MSYS paths (/tmp/...). A fixture that stats, compares, or builds on
# git's answer has to bring it into the shell's domain first, exactly as the product does.
# Identity off Windows.
# shellcheck source=bin/fm-path-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)/fm-path-lib.sh"

# WINDOWS: fixtures that build symlinks (a symlinked project prefix, a CLAUDE.md ->
# AGENTS.md link) get a silent COPY from `ln -s` under MSYS unless this is set - it
# returns rc=0 and writes a regular file, so the fixture's own setup is wrong before
# the assertion even runs. nativestrict makes ln -s either create a real symlink or
# fail loudly. Needs Windows Developer Mode (a user toggle, no admin).
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*) export MSYS="${MSYS:+$MSYS }winsymlinks:nativestrict" ;;
esac

# fm_test_base_path: the minimal REAL PATH a fixture keeps behind its fakebin, so
# that only the tools a test deliberately stubs are faked and everything else is
# genuinely resolved.
#
# The POSIX list alone is wrong on MSYS/Git Bash: git and curl live in /mingw64/bin
# and node under /c/Program Files/nodejs, NOT /usr/bin. With only the POSIX dirs,
# `command -v git` fails inside the fixture and bootstrap correctly reports a
# genuinely-installed tool as `MISSING: git` - a fixture bug that looks exactly like
# a product bug. So on Windows the real directories of the unstubbed core tools are
# appended. FM_TEST_BASE_PATH still overrides everything, unchanged.
fm_test_base_path() {
  local base="/usr/bin:/bin:/usr/sbin:/sbin" t d
  if [ -n "${FM_TEST_BASE_PATH:-}" ]; then
    printf '%s' "$FM_TEST_BASE_PATH"
    return 0
  fi
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*)
      # Every REAL tool a fixture relies on but does not stub. On a POSIX host these
      # all sit in /usr/bin and the hardcoded list covered them by accident; on
      # Windows they are scattered (git and curl in /mingw64/bin, node under
      # /c/Program Files/nodejs, jq wherever it was installed), so each one has to be
      # found rather than assumed. A test that wants a tool ABSENT builds its PATH
      # with fm_restricted_path instead, so widening this cannot weaken those.
      # jq is handled separately, below: its real directory is typically a USER bin dir
      # that also holds gh, treehouse and no-mistakes - tools whose ABSENCE several
      # fixtures are specifically testing for - so putting that whole directory on the
      # fixture PATH would smuggle them in and silence the very MISSING: report under
      # test.
      #
      # powershell is here for the same reason git is: it is a REAL tool the product
      # depends on. bin/fm-ps-lib.sh's harness-ancestry walk reads the native Win32
      # process table through it (the MSYS table cannot see the harness at all), so
      # without it fm-lock.sh cannot locate the harness and dies with "cannot locate
      # harness process in ancestry" - which the fixture then reports as whatever
      # behavior it was actually testing.
      # node and curl are deliberately NOT here. Several fixtures test for their
      # ABSENCE (bootstrap must report `MISSING: node`), and on a Linux CI host they
      # are not in the minimal /usr/bin base either - so adding their directories
      # would silence the very diagnostic under test. A fixture that genuinely needs
      # them either fakes them or builds its PATH with fm_restricted_path.
      for t in git powershell; do
        # type -P, NOT command -v: this file defines `jq` as a shell FUNCTION (the
        # CRLF wrapper above), and command -v would answer with the function name,
        # so dirname would yield "." and the real jq would never reach the PATH.
        # type -P searches PATH only.
        d=$(type -P "$t" 2>/dev/null) || continue
        d=$(dirname "$d")
        case ":$base:" in
          *":$d:"*) ;;
          *) base="$base:$d" ;;
        esac
      done
      # jq gets a PRIVATE directory rather than its own. Unlike an MSYS binary, jq is a
      # native Windows executable and relocates cleanly, so one copy gives the fixtures
      # jq without dragging in whatever else shares its user bin dir.
      local jqbin jqdir
      jqbin=$(type -P jq 2>/dev/null || true)
      if [ -n "$jqbin" ]; then
        jqdir="${TMPDIR:-/tmp}/fm-test-jq"
        mkdir -p "$jqdir" 2>/dev/null || true
        [ -s "$jqdir/jq.exe" ] || cp "$jqbin" "$jqdir/jq.exe" 2>/dev/null || true
        [ -s "$jqdir/jq.exe" ] && base="$base:$jqdir"
      fi
      ;;
  esac
  printf '%s' "$base"
}

# fm_link_tool: expose the REAL <tool> inside <fakebin>, so a fixture can hand a
# script a PATH containing only the tools it chose to allow. Returns non-zero
# (linking nothing) when the tool is not installed, so callers can `|| continue`.
#
# WINDOWS: this is a NO-OP, and it has to be. An MSYS binary cannot be relocated at
# all - bash.exe outside /usr/bin cannot find msys-2.0.dll, and a native symlink
# whose target is a POSIX path is dangling from Windows' point of view - so a
# fakebin of links to core tools is simply not executable there. Callers must build
# the restricted PATH with fm_restricted_path instead, which restricts by DIRECTORY.
fm_link_tool() {  # <fakebin> <tool>
  local fakebin=$1 tool=$2 path
  path=$(type -P "$tool" 2>/dev/null) || return 1
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac
  ln -s "$path" "$fakebin/$tool" 2>/dev/null || cp "$path" "$fakebin/$tool" 2>/dev/null || return 1
  return 0
}

# fm_restricted_path: the PATH a fixture should use to run a script with ONLY the
# named tools available - the way "what happens when node/jq is missing?" is tested.
#
# POSIX: the fakebin of symlinks IS the PATH; nothing else is reachable. Exact.
# WINDOWS: MSYS binaries cannot be relocated (see fm_link_tool), so the PATH is
#   built from the real DIRECTORIES of the allowed tools instead. That is coarser -
#   anything else living in those directories is reachable too - so the caller names
#   what must stay ABSENT and this asserts it, rather than quietly letting an
#   excluded tool leak in and turn a fail-open test into a false pass.
# Prints the PATH, or returns 1 when the exclusion cannot be honored on this host
# (the caller should then skip, not pretend).
fm_restricted_path() {  # <fakebin> <absent-tool[,absent-tool...]> <allowed-tool>...
  local fakebin=$1 absent=$2 t p d dirs="" probe
  shift 2
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *) printf '%s' "$fakebin"; return 0 ;;
  esac
  for t in "$@"; do
    p=$(type -P "$t" 2>/dev/null) || continue
    d=$(dirname "$p")
    case ":$dirs:" in
      *":$d:"*) ;;
      *) dirs="${dirs:+$dirs:}$d" ;;
    esac
  done
  dirs="$fakebin${dirs:+:$dirs}"
  # The exclusion must actually hold, or the test would silently prove nothing.
  local IFS=,
  for probe in $absent; do
    # type -P again: a shadowing shell function must not make an ABSENT tool look present.
    if PATH="$dirs" type -P "$probe" >/dev/null 2>&1; then
      return 1
    fi
  done
  printf '%s' "$dirs"
}

fm_fakebin() {
  local dir=$1 fakebin="$1/fakebin"
  mkdir -p "$fakebin"
  printf '%s\n' "$fakebin"
}

fm_fake_exit0() {
  local fakebin=$1 tool
  shift
  for tool in "$@"; do
    cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    chmod +x "$fakebin/$tool"
  done
}

# fm_fake_node <fakebin> [version]: node is NOT stubbable with fm_fake_exit0.
# bin/fm-bootstrap.sh version-GATES node (>=22.18, because Pi's .ts extensions do
# not load on older node), and that gate reads `node --version`. An exit-0 stub
# prints nothing, which the gate reads as "present but reports no version" -
# i.e. INCOMPATIBLE - so it emits `MISSING: node` and any fixture asserting a
# quiet bootstrap fails. The stub therefore has to answer --version.
#
# Defaulting to a compatible version also makes the fixture hermetic: the quiet
# case used to pass only because a real, new-enough node happened to sit in
# /usr/bin on the CI host, which is not true on Windows (node lives under
# /c/Program Files/nodejs, off the fixture PATH). Pass an older version to
# exercise the gate deliberately; a fixture wanting node ABSENT removes the stub.
fm_fake_node() {
  local fakebin=$1 version=${2:-v22.18.0}
  cat > "$fakebin/node" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\n' '$version'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/node"
}

# --- deterministic git identity and fixtures --------------------------------

# fm_git_identity [name] [email]: export a fixed author/committer identity so
# fixture commits never depend on the host git config.
fm_git_identity() {
  export GIT_AUTHOR_NAME=${1:-fmtest} GIT_AUTHOR_EMAIL=${2:-fmtest@example.invalid}
  export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
}

# fm_git_init_commit <dir>: create a git repo at <dir> with a README and one
# commit. Uses an inline identity so it works whether or not fm_git_identity was
# called.
fm_git_init_commit() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -q
  printf '# %s\n' "$(basename "$dir")" > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
}

# fm_git_add_origin <repo> <bare>: clone <repo> bare into <bare> and register it
# as <repo>'s origin via a file:// URL (so later clones resolve an absolute path).
fm_git_add_origin() {
  local repo=$1 remote=$2 remote_abs
  git clone --quiet --bare "$repo" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$repo" remote add origin "file://$remote_abs"
}

# fm_git_worktree <repo> <worktree> <branch>: init <repo> with one commit, then
# add a worktree on a fresh branch.
fm_git_worktree() {
  local repo=$1 worktree=$2 branch=$3
  fm_git_init_commit "$repo"
  git -C "$repo" worktree add --quiet -b "$branch" "$worktree"
}

# --- state/<id>.meta writers ------------------------------------------------

# fm_write_meta <file> <key=val> ...: write the given key=val lines to a meta
# file (truncating any prior content).
fm_write_meta() {
  local file=$1 kv
  shift
  : > "$file"
  for kv in "$@"; do
    printf '%s\n' "$kv" >> "$file"
  done
}

# fm_write_secondmate_meta <file> <home> [window] [projects]: write the standard
# kind=secondmate meta block used across the secondmate suites. window defaults
# to firstmate:fm-<basename-of-home-dir's parent id>? No - window is explicit;
# defaults to firstmate:fm-domain and projects to alpha to match the common case.
fm_write_secondmate_meta() {
  local file=$1 home=$2 window=${3:-firstmate:fm-domain} projects=${4:-alpha}
  fm_write_meta "$file" \
    "window=$window" \
    "worktree=$home" \
    "project=$home" \
    "harness=echo" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "home=$home" \
    "projects=$projects"
}

# --- common assertions ------------------------------------------------------

# assert_contains <haystack> <needle> <msg>
assert_contains() {
  case "$1" in
    *"$2"*) : ;;
    *) fail "$3 (missing: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
  esac
}

# assert_not_contains <haystack> <needle> <msg>
assert_not_contains() {
  case "$1" in
    *"$2"*) fail "$3 (unexpected: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
    *) : ;;
  esac
}

# expect_code <expected> <actual> <label>
expect_code() {
  local expected=$1 actual=$2 label=$3
  [ "$actual" = "$expected" ] || fail "$label: expected exit $expected, got $actual"
}

# assert_grep <pattern> <file> <msg>: fixed-string grep must match in <file>.
# `--` guards patterns that begin with '-' (e.g. backlog/registry lines).
assert_grep() {
  grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# assert_no_grep <pattern> <file> <msg>: fixed-string grep must NOT match.
assert_no_grep() {
  ! grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# assert_absent <path> <msg>: path must not exist.
assert_absent() {
  [ ! -e "$1" ] || fail "$2"
}

# assert_present <path> <msg>: path must exist.
assert_present() {
  [ -e "$1" ] || fail "$2"
}
