#!/usr/bin/env bash
# fm-ps-lib.sh - THE single owner of every process-inspection fact firstmate
# needs (parent pid, command name, full argv, start-time identity, harness
# ancestry).
#
# Why this file exists: each of those facts used to be spelled inline as a
# `ps -o <field>= -p <pid>` call, duplicated across bin/fm-lock.sh (harness
# ancestry), bin/fm-harness.sh (the same walk again), bin/fm-wake-lib.sh
# (fm_pid_identity), and bin/fm-afk-start.sh. Two facts about Windows forced
# one owner:
#
#   1. MSYS/Git Bash `ps` does not implement `-o` AT ALL ("unknown option -- o"),
#      so every one of those call sites hard-fails there.
#   2. On Windows the MSYS process table is not the real one. A bash started by a
#      native harness reports PPID=1 - MSYS cannot see a non-MSYS parent - so an
#      MSYS-side ancestry walk dead-ends immediately and can NEVER reach the
#      harness. Only the native Win32 table has the true parent chain, and only it
#      carries a process's full command line (MSYS `ps` prints the executable path
#      with no argv, which is fatal for the bare-interpreter harness match).
#
# TWO Windows mechanisms, and the split between them is deliberate:
#
#   /proc   - MSYS ships a real procfs (/proc/<pid>/{stat,cmdline,ppid,winpid,
#             exename}). It answers every question about an MSYS process with no
#             subprocess at all, so it is the fast path and serves EVERY hot
#             caller: the watcher writes its identity at startup, and the guard
#             re-reads it. This is what keeps `ps -o`'s replacement free rather
#             than costing a ~800ms PowerShell spawn per call.
#   Win32   - Get-CimInstance Win32_Process. Needed for exactly one question, the
#             harness ancestry walk, because that walk LEAVES the MSYS table
#             entirely (see (2) above) and procfs cannot see a native process. It
#             runs once per fm-lock.sh/fm-harness.sh invocation, never in a loop.
#
# PID DOMAINS - the rule every caller must respect. Two pid domains exist on
# Windows and they are NOT interchangeable; conflating them is how a liveness
# check comes to answer about an unrelated process:
#
#   MSYS domain    - what $$, $BASHPID, $! and `kill -0` all speak. Every process
#                    firstmate itself starts (watcher, daemon, arm; all bash) lives
#                    here. fm_ps_ppid/fm_ps_comm/fm_ps_args/fm_ps_identity all take
#                    an MSYS pid and are the drop-in replacements for the old
#                    `ps -o` calls, so those call sites need no domain awareness.
#   NATIVE domain  - Win32 pids. The HARNESS lives only here. Exactly two functions
#                    speak it, and both say so in their names: fm_ps_harness_pid
#                    (returns a native pid on Windows) and fm_ps_harness_alive
#                    (consumes one). Nothing else may pass a native pid anywhere,
#                    and a native pid must NEVER be used as a `kill` target.
#
# On POSIX there is one domain and all of the above collapses to plain pids.

# fm_ps_is_windows: true on Git Bash / MSYS2 / Cygwin.
fm_ps_is_windows() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac
  return 1
}

# --- test seam ---------------------------------------------------------------
#
# FM_PS_FAKE_TABLE: TSV rows `<pid>\t<comm>\t<args>[\t<ppid>]`. When set, these answer
# for any pid listed, on EVERY platform, ahead of the OS.
#
# The optional 4th column is a fake PPID. Without it a row is a leaf and the walk stops
# there, which is all a `*` row ("this whole tree is pi") needs. With it a fixture can
# declare a real ANCESTOR CHAIN - what the `ps` shadow expressed by answering `ppid=` -
# so a test can put the harness at a specific pid one hop UP, rather than at the
# walking process itself. That distinction matters whenever the pid is the thing under
# test, as in the session-start Pi loaded-marker check (marker pid == lock pid).
#
# This exists because the library, not the OS, is now the seam. Tests used to fake
# a process by shadowing `ps` on PATH, which silently stopped working the moment a
# lookup did not shell out to `ps` - and on Windows none of them do (procfs and the
# Win32 table answer instead). A PATH shadow can only mock a call that happens; an
# explicit table mocks the FACT, so it holds however the fact is fetched.
FM_PS_FAKE_TABLE="${FM_PS_FAKE_TABLE:-}"

# A pid of `*` matches ANY process. That is not a shortcut: the `ps` shadow this seam
# replaces answered for every pid it was asked about, so a fixture saying "this whole
# process tree is pi" needs the same reach. An exact pid still wins over `*`.
fm_ps_fake_field() {  # <pid> <field: 2=comm 3=args 4=ppid>
  [ -n "$FM_PS_FAKE_TABLE" ] || return 1
  printf '%s\n' "$FM_PS_FAKE_TABLE" \
    | awk -F'\t' -v p="$1" -v f="$2" '
        $1 == p { print $f; found = 1; exit }
        $1 == "*" && !star { star = $f }
        END { if (!found) { if (star == "") exit 1; print star } }'
}

# --- Windows: the native Win32 process table --------------------------------

# FM_PS_WIN_SNAPSHOT: one TSV row per live native process,
# `<pid>\t<ppid>\t<name>\t<createdISO>\t<commandline>`.
#
# Populated at most once per shell. This MATTERS: a PowerShell invocation costs
# ~300ms, and an ancestry walk reads several fields per hop, so a naive
# call-per-field would spend ~15s and dozens of subprocesses on one walk. The
# entry points below therefore prime this global DIRECTLY (never inside a command
# substitution, whose assignment would be lost with the subshell), after which
# every internal read - including ones in subshells, which inherit it - is free.
#
# Pre-seeding this variable substitutes a synthetic process table, which is how the
# harness-ancestry walk is unit-tested without a real harness parent. The default
# must therefore PRESERVE an inherited value rather than blank it, or the injection
# this contract promises would be clobbered the moment the library is sourced.
FM_PS_WIN_SNAPSHOT="${FM_PS_WIN_SNAPSHOT:-}"

# CreationDate is emitted with ToString('o') - ISO 8601 round-trip - NOT the
# ambient-locale default (`7/12/2026 6:54:09 AM`). That is what makes the derived
# identity locale-invariant: the same property fm_ps_identity pins with LC_ALL=C on
# POSIX, and that tests/fm-watcher-lock.test.sh asserts.
fm_ps_win_snapshot_ensure() {
  [ -n "$FM_PS_WIN_SNAPSHOT" ] && return 0
  # shellcheck disable=SC2016  # The $_ and $() inside are PowerShell, not bash:
  # single quotes are exactly right here, since bash must NOT expand them.
  FM_PS_WIN_SNAPSHOT=$(powershell -NoProfile -NonInteractive -Command '
    Get-CimInstance Win32_Process | ForEach-Object {
      "{0}`t{1}`t{2}`t{3}`t{4}" -f $_.ProcessId, $_.ParentProcessId, $_.Name,
        $(if ($_.CreationDate) { $_.CreationDate.ToString("o") } else { "" }),
        $($_.CommandLine -replace "[\r\n\t]", " ")
    }' 2>/dev/null) || return 1
  [ -n "$FM_PS_WIN_SNAPSHOT" ] || return 1
  return 0
}

# fm_ps_win_field: field <n> of the snapshot row for NATIVE pid <winpid>.
fm_ps_win_field() {  # <winpid> <field-index>
  local winpid=$1 n=$2
  case "$winpid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_ps_win_snapshot_ensure || return 1
  printf '%s\n' "$FM_PS_WIN_SNAPSHOT" \
    | awk -F'\t' -v p="$winpid" -v f="$n" '$1 == p { print $f; found = 1; exit } END { exit !found }'
}

# fm_ps_winpid: the NATIVE pid behind an MSYS pid. The only bridge between the two
# domains, and procfs hands it over directly.
fm_ps_winpid() {  # <msys-pid>
  local pid=$1 out
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  out=$(cat "/proc/$pid/winpid" 2>/dev/null) || return 1
  case "$out" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s\n' "$out"
}

# --- portable primitives (MSYS/POSIX pid domain in) --------------------------
#
# On Windows all four read procfs and spawn nothing. `ps` is never used: MSYS `ps`
# has no `-o`, prints no argv, and costs a subprocess for facts procfs gives away.

# fm_ps_ppid: parent of <pid>, in the SAME domain as <pid>. On Windows this is
# deliberately the MSYS parent, not the native one: a caller walking MSYS pids must
# stay in the MSYS domain. fm_ps_harness_pid is the one walk that needs the native
# chain, and it crosses over explicitly.
fm_ps_ppid() {  # <pid>
  local pid=$1 out
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if fm_ps_is_windows; then
    [ -r "/proc/$pid/ppid" ] || return 1
    # $(<file) is read by bash itself - no `cat` fork. That matters: these run in
    # the watcher/guard path, and a Windows process spawn costs ~100ms, so forking
    # cat+awk+tr per call turned a free procfs read into a ~290ms one.
    out=$(<"/proc/$pid/ppid")
  else
    out=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  fi
  out=${out//[[:space:]]/}
  case "$out" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s\n' "$out"
}

# fm_ps_comm: executable name of <pid> (no argv).
fm_ps_comm() {  # <pid>
  local pid=$1 out
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_ps_fake_field "$pid" 2 && return 0
  if fm_ps_is_windows; then
    [ -r "/proc/$pid/exename" ] || return 1
    out=$(<"/proc/$pid/exename")
  else
    out=$(ps -o comm= -p "$pid" 2>/dev/null)
  fi
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# fm_ps_args: the FULL command line of <pid>, argv included - the fact MSYS `ps`
# cannot supply at all, and the one the bare-interpreter harness match depends on
# (a harness that execs into a generic `node`/`python` has no name of its own, so
# its script path in argv is the only thing that attributes it back). procfs stores
# argv NUL-separated.
# Newlines are flattened to spaces: procfs stores argv verbatim, so a process
# launched with an embedded newline (`bash -c $'a\nb'`, which is exactly how these
# scripts invoke helpers) would otherwise emit a MULTI-LINE value into
# single-line-per-field consumers. POSIX `ps -o args=` already collapses to one
# line; this keeps the two shapes identical.
fm_ps_args() {  # <pid>
  local pid=$1 out
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_ps_fake_field "$pid" 3 && return 0
  if fm_ps_is_windows; then
    [ -r "/proc/$pid/cmdline" ] || return 1
    out=$(tr '\0\n\t\r' '    ' < "/proc/$pid/cmdline" 2>/dev/null) || return 1
  else
    out=$(ps -o args= -p "$pid" 2>/dev/null)
  fi
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# fm_ps_identity: a start-time-pinned identity for <pid>, used to defeat PID REUSE -
# a bare recorded pid can silently come to name an unrelated process after a
# wrap-around, which is precisely what the watcher singleton lock must never trust.
#
# POSIX: `lstart` + `command`, with LC_ALL=C pinned so lstart's date format is
# locale-invariant (the identity is written under one locale and re-read under the
# machine's ambient locale; an unpinned read under e.g. ko_KR would differ only in
# the date portion and would reject a genuinely live watcher).
# Windows: procfs `starttime` (field 22 of /proc/<pid>/stat - clock ticks since
# boot) + the executable name. Locale-invariance is structural rather than pinned -
# starttime is an integer, so there is no date formatting to vary.
#
# starttime alone already carries the anti-reuse property (a recycled pid cannot
# share its predecessor's start tick); exename rides along as the cheap
# command-identity half, mirroring POSIX's `command`. Full argv is deliberately NOT
# used here even though fm_ps_args could supply it: reading it costs a `tr` fork per
# call in a path the watcher and guard both hit, and it buys no discrimination that
# starttime does not already give.
#
# The `${raw##*') '}` strip is not cosmetic: field 2 of stat is the command in
# PARENTHESES and may itself contain spaces, so positional splitting is only safe
# after the last ')'. starttime is then field 20 of the remainder.
fm_ps_identity() {  # <pid>
  local pid=$1 out raw rest started comm
  local -a f
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if fm_ps_is_windows; then
    [ -r "/proc/$pid/stat" ] || return 1
    raw=$(<"/proc/$pid/stat")
    [ -n "$raw" ] || return 1
    rest=${raw##*') '}
    read -r -a f <<< "$rest"
    started=${f[19]:-}
    case "$started" in
      ''|*[!0-9]*) return 1 ;;
    esac
    # Read exename inline rather than through fm_ps_comm: calling it would be a
    # command substitution on a FUNCTION, which forks a subshell (~100ms on
    # Windows) purely to re-read a file bash can read for free.
    comm=""
    [ -r "/proc/$pid/exename" ] && comm=$(<"/proc/$pid/exename")
    printf '%s %s\n' "$started" "$comm"
    return 0
  fi
  out=$(LC_ALL=C ps -p "$pid" -o lstart= -o command= 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | sed 's/^[[:space:]]*//'
}

# --- harness ancestry (the NATIVE-domain exception) --------------------------

# fm_ps_ancestry: THE ancestry walk. Prints the chain from <start-pid> (default:
# this shell) upward, one generation per line, as `<pid>\t<basename-comm>\t<args>`.
# Stops at init/root or after <max-hops>. Never fails loudly: an unreadable
# generation simply ends the chain.
#
# THE PID-DOMAIN EXCEPTION lives here, once. Windows needs TWO phases, and the
# reason is subtle enough to be worth stating exactly, because each phase alone is
# provably insufficient:
#
#   Phase 1, the MSYS chain (procfs). Reliable, but it ENDS at the outermost MSYS
#     process: the harness is a native process, so a bash it spawned reports
#     ppid=1. This phase alone can never reach the harness.
#   Phase 2, the Win32 chain. Reaches the harness, but CANNOT be used from a script
#     directly: MSYS emulates fork() by spawning the child from a transient helper
#     that exits immediately, so a forked bash's Win32 ParentProcessId is a DANGLING
#     pid that is already absent from the process table. Since every firstmate
#     script is exactly such a forked bash child, a Win32-only walk dies at hop one.
#     (Verified: a child bash's recorded Win32 parent is neither its real shell nor
#     any live process.)
#
# The join is what works. The OUTERMOST MSYS process - the harness's own shell - was
# spawned NATIVELY by the harness (CreateProcess, no fork emulation), so ITS Win32
# parent link is genuine. So: walk procfs to the top of the MSYS chain, then cross
# into the Win32 chain from there. Verified end to end on this box, reaching
# `claude.exe` through bash -> bash -> claude.
#
# The pids printed on Windows are NATIVE (winpid). They are only ever used for
# harness identity - matched by name, handed to fm_ps_harness_alive, recorded in a
# lock file. A native pid must NEVER be used as a `kill` target.
#
# Three callers needed this same walk and each had spelled it inline: fm-lock.sh
# (which harness owns the fleet lock), fm-harness.sh (which harness am I running
# under), and fm_ps_harness_pid below. They now share it.
fm_ps_ancestry() {  # [start-pid] [max-hops]
  local pid=${1:-$$} max=${2:-16} hops=0 comm args ppid winpid top row TAB
  TAB=$(printf '\t')

  # The test seam short-circuits the whole walk. A fixture that declares what this
  # process tree LOOKS like has said everything the walk exists to discover, so the OS
  # is never consulted. A row with no ppid column is a leaf and ends the walk - that is
  # the `*` row case ("everything here is pi"), the same reach the `ps` shadow had. A
  # row WITH a ppid keeps climbing through the faked chain, so a fixture can place the
  # harness at a specific ancestor pid.
  if comm=$(fm_ps_fake_field "$pid" 2); then
    while [ "$hops" -lt "$max" ]; do
      args=$(fm_ps_fake_field "$pid" 3) || args=""
      printf '%s\t%s\t%s\n' "$pid" "$(basename "$comm")" "$args"
      ppid=$(fm_ps_fake_field "$pid" 4) || ppid=""
      [ -n "$ppid" ] && [ "$ppid" != "$pid" ] || return 0
      comm=$(fm_ps_fake_field "$ppid" 2) || return 0
      pid=$ppid
      hops=$((hops + 1))
    done
    return 0
  fi

  if ! fm_ps_is_windows; then
    while [ "$hops" -lt "$max" ]; do
      comm=$(fm_ps_comm "$pid") || return 0
      args=$(fm_ps_args "$pid" 2>/dev/null) || args=""
      printf '%s\t%s\t%s\n' "$pid" "$(basename "$comm")" "$args"
      pid=$(fm_ps_ppid "$pid") || return 0
      [ "$pid" -gt 1 ] || return 0
      hops=$((hops + 1))
    done
    return 0
  fi

  # Phase 1: the MSYS chain, via procfs. Emits winpids so both phases speak one
  # pid domain, and records the outermost MSYS process as the crossover point.
  top=$pid
  while [ "$hops" -lt "$max" ]; do
    [ -r "/proc/$pid/exename" ] || break
    comm=$(<"/proc/$pid/exename")
    args=$(fm_ps_args "$pid" 2>/dev/null) || args=""
    winpid=$(fm_ps_winpid "$pid" 2>/dev/null) || winpid=$pid
    printf '%s\t%s\t%s\n' "$winpid" "$(basename "${comm%.exe}")" "$args"
    top=$pid
    ppid=$(fm_ps_ppid "$pid" 2>/dev/null) || break
    case "$ppid" in
      ''|0|1) break ;;
    esac
    [ -r "/proc/$ppid/exename" ] || break
    pid=$ppid
    hops=$((hops + 1))
  done

  # Phase 2: cross into the Win32 chain, starting at the outermost MSYS process's
  # native PARENT (it printed itself above, so resuming at its parent avoids a
  # duplicate row).
  fm_ps_win_snapshot_ensure || return 0
  winpid=$(fm_ps_winpid "$top" 2>/dev/null) || return 0
  row=$(printf '%s\n' "$FM_PS_WIN_SNAPSHOT" | awk -F'\t' -v p="$winpid" '$1 == p { print; exit }')
  [ -n "$row" ] || return 0
  winpid=$(printf '%s' "$row" | cut -d"$TAB" -f2)
  while [ "$hops" -lt "$max" ]; do
    case "$winpid" in
      ''|*[!0-9]*|0) return 0 ;;
    esac
    row=$(printf '%s\n' "$FM_PS_WIN_SNAPSHOT" | awk -F'\t' -v p="$winpid" '$1 == p { print; exit }')
    [ -n "$row" ] || return 0
    comm=$(printf '%s' "$row" | cut -d"$TAB" -f3)
    args=$(printf '%s' "$row" | cut -d"$TAB" -f5)
    # Strip the .exe so a native `claude.exe` matches the same patterns a POSIX
    # `claude` does, and callers need no platform-specific regex.
    printf '%s\t%s\t%s\n' "$winpid" "$(basename "${comm%.exe}")" "$args"
    winpid=$(printf '%s' "$row" | cut -d"$TAB" -f2)
    hops=$((hops + 1))
  done
  return 0
}

# fm_ps_harness_pid: the first ancestor that looks like a coding harness, per
# <harness-regex>. NATIVE pid on Windows (see fm_ps_ancestry).
#
# The bare-interpreter arm matches the harness name inside argv, for a harness that
# execs into a generic `node`/`python` and so has no name of its own. (Claude Code
# on Windows is a real `claude.exe` and matches by name directly, but npx-launched
# harnesses do not, so the arm stays.)
fm_ps_harness_pid() {  # <harness-regex> [start-pid]
  local re=$1 start=${2:-$$} pid comm args
  while IFS="$(printf '\t')" read -r pid comm args; do
    [ -n "$pid" ] || continue
    if printf '%s' "$comm" | grep -qE "$re"; then
      printf '%s\n' "$pid"
      return 0
    fi
    case "$comm" in
      *node*|*python*)
        printf '%s' "$args" | grep -qE "$re" && { printf '%s\n' "$pid"; return 0; }
        ;;
    esac
  done <<EOF
$(fm_ps_ancestry "$start")
EOF
  return 1
}

# fm_ps_harness_alive: is <pid> - a pid produced by fm_ps_harness_pid, so NATIVE on
# Windows - still a live process that still looks like a harness?
#
# The regex re-check is not belt-and-braces: it is what makes the answer survive
# PID reuse, since a recycled pid names some unrelated process that will not match.
# Windows resolves against the native table (a native pid is invisible to `kill -0`,
# which speaks MSYS pids - answering "dead" there would let a second harness take a
# live one's lock). POSIX keeps the original `kill -0` + name/argv check.
fm_ps_harness_alive() {  # <pid> <harness-regex>
  local pid=$1 re=$2 comm args
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac

  # 1. The fake table, when a test has declared this pid.
  if comm=$(fm_ps_fake_field "$pid" 2); then
    args=$(fm_ps_fake_field "$pid" 3) || args=""
    printf '%s %s' "$(basename "$comm")" "$args" | grep -qE "$re"
    return
  fi

  if fm_ps_is_windows; then
    # 2. The NATIVE table. Checked before procfs because in real use this pid came
    #    from fm_ps_harness_pid and is therefore native. Order matters: the two pid
    #    spaces are numbered independently, so an MSYS pid can collide with an
    #    unrelated native pid and vice versa. Resolving in the domain the value
    #    actually came from is what keeps the answer about the right process - and
    #    the regex re-check below means a collision must ALSO look like a harness to
    #    do any damage, which then fails safe (a lock is left alone, never stolen).
    if fm_ps_win_snapshot_ensure && comm=$(fm_ps_win_field "$pid" 3) && [ -n "$comm" ]; then
      args=$(fm_ps_win_field "$pid" 5) || args=""
      printf '%s %s' "$(basename "${comm%.exe}")" "$args" | grep -qE "$re" && return 0
    fi
    # 3. procfs, for a harness that really is an MSYS process.
    comm=$(fm_ps_comm "$pid" 2>/dev/null) || return 1
    args=$(fm_ps_args "$pid" 2>/dev/null) || args=""
    printf '%s %s' "$(basename "$comm")" "$args" | grep -qE "$re"
    return
  fi

  kill -0 "$pid" 2>/dev/null || return 1
  comm=$(fm_ps_comm "$pid") || return 1
  args=$(fm_ps_args "$pid" 2>/dev/null) || args=""
  printf '%s %s' "$(basename "$comm")" "$args" | grep -qE "$re"
}
