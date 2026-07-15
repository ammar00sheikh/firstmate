#!/usr/bin/env bash
# Shared durable wake queue and portable lock helpers.
#
# The singleton lock is a DIRECTORY, published with mkdir. mkdir is the one
# create-or-fail primitive that is atomic on every filesystem firstmate runs on,
# POSIX and Windows alike.
#
# It used to be published with `ln -s <ownerdir> <lockdir>`, which is atomic on
# POSIX and carries the ownership token in the link target - elegant, but it does
# not survive Windows. Under MSYS/Git Bash without Developer Mode, `ln -s`
# SUCCEEDS (rc=0) while silently producing a directory copy rather than a symlink,
# so `readlink` returns nothing, ownership can never be proven, and every acquire
# fails - while leaving a live-looking lock on disk. The lock jams permanently and
# the watcher, afk daemon, and wake queue never start. (MSYS=winsymlinks:nativestrict
# would make ln -s honest, but it needs Developer Mode or admin and fails
# "Operation not permitted" otherwise, so it cannot be relied on.)
#
# mkdir gives the same guarantee without the symlink: it fails if the target
# exists, so exactly one racer wins. The ownership TOKEN that a symlink used to
# carry in its target now lives in the `owner` file written into the lock
# directory immediately after mkdir - still a unique mktemp -d path, so a late
# claimant whose lock was recreated under it still loses (fm_lock_claim verifies
# the token BEFORE writing its pid, which is what keeps it from clobbering the new
# owner's).
#
# The mkdir publish is not atomic with the token/pid writes that follow it, which
# opens a window where the lock exists but names no pid. That window was already
# part of the contract: fm_lock_mid_acquire_is_fresh treats a pid-less lock as
# held for a minimum grace, precisely so a mid-acquire lock is not stolen. The
# directory shape is likewise not new - an externally seeded `mkdir lock; echo pid
# > lock/pid` was ALREADY the canonical foreign-lock shape that fm_lock_release and
# fm_lock_remove_path handled and that every test seeds. This change makes the
# lock firstmate CREATES the same shape as the one it already had to READ.

FM_WAKE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_WAKE_DEFAULT_ROOT="$(cd "$FM_WAKE_LIB_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_WAKE_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}"
FM_WAKE_QUEUE="${FM_WAKE_QUEUE:-$STATE/.wake-queue}"
FM_WAKE_QUEUE_LOCK="${FM_WAKE_QUEUE_LOCK:-$STATE/.wake-queue.lock}"
FM_LOCK_STALE_AFTER="${FM_LOCK_STALE_AFTER:-2}"
mkdir -p "$STATE"

# shellcheck source=bin/fm-ps-lib.sh
. "$FM_WAKE_LIB_DIR/fm-ps-lib.sh"

fm_current_pid() {
  printf '%s\n' "${BASHPID:-$$}"
}

fm_pid_alive() {
  local pid=$1
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null
}

# fm_pid_identity: start-time-pinned process identity, the PID-REUSE guard for the
# watcher lock. Delegates to fm_ps_identity (bin/fm-ps-lib.sh), the single owner of
# every process-inspection fact - `ps -o` does not exist on MSYS/Git Bash, so the
# old inline `ps -p "$pid" -o lstart= -o command=` hard-failed there and took the
# whole singleton lock with it. The locale-invariance contract is unchanged and is
# now pinned inside that library (LC_ALL=C on POSIX; an ISO-8601 CreationDate on
# Windows).
fm_pid_identity() {  # <pid>
  fm_ps_identity "$1"
}

fm_path_mtime() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

fm_path_age() {
  local path=$1 m
  m=$(fm_path_mtime "$path") || { echo 999999; return; }
  echo $(( $(date +%s) - m ))
}

fm_watcher_lock_matches_pid() {
  local state=$1 watch_path=$2 pid=$3 home=${4:-$FM_HOME} lockdir lock_home lock_path lock_identity current_identity
  lockdir="$state/.watch.lock"
  lock_home=$(cat "$lockdir/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$lockdir/watcher-path" 2>/dev/null || true)
  lock_identity=$(cat "$lockdir/pid-identity" 2>/dev/null || true)
  [ "$lock_home" = "$home" ] || return 1
  [ "$lock_path" = "$watch_path" ] || return 1
  [ -n "$lock_identity" ] || return 1
  current_identity=$(fm_pid_identity "$pid") || return 1
  [ "$current_identity" = "$lock_identity" ]
}

FM_WATCHER_HEALTHY_PID=
fm_watcher_healthy() {
  local state=$1 watch_path=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME} lockdir beat pid age
  FM_WATCHER_HEALTHY_PID=
  lockdir="$state/.watch.lock"
  beat="$state/.last-watcher-beat"
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$state" "$watch_path" "$pid" "$home" || return 1
  age=$(fm_path_age "$beat")
  [ "$age" -lt "$grace" ] || return 1
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_PID=$pid
  return 0
}

fm_lock_clean_known_files() {
  local lockdir=$1
  rm -f \
    "$lockdir/owner" \
    "$lockdir/pid" \
    "$lockdir/fm-home" \
    "$lockdir/pid-identity" \
    "$lockdir/watcher-path" \
    2>/dev/null || true
}

fm_lock_abs_path() {
  local path=$1 dir base
  dir=$(dirname "$path")
  base=$(basename "$path")
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "$dir" "$base"
}

fm_lock_owner_dir() {
  local lockdir=$1 lock_abs
  lock_abs=$(fm_lock_abs_path "$lockdir") || return 1
  mktemp -d "${lock_abs}.owner.XXXXXX" 2>/dev/null
}

# fm_lock_link_owner: the ownership TOKEN recorded in <lockdir>, or failure when
# there is none. A lock created by fm_lock_try_create always has one; a lock seeded
# externally as a bare `mkdir lock; echo pid > lock/pid` (the canonical foreign-lock
# shape) legitimately has none, and callers treat that absence as "no token owner",
# not as an error.
fm_lock_link_owner() {  # <lockdir>
  local lockdir=$1 owner
  owner=$(cat "$lockdir/owner" 2>/dev/null) || return 1
  [ -n "$owner" ] || return 1
  printf '%s\n' "$owner"
}

# fm_lock_points_to_owner: is <lockdir> still held under exactly the token
# <ownerdir>? The token is a unique mktemp -d path, so this is what distinguishes
# "the lock I created" from "a lock that was destroyed and recreated by someone
# else while I was paused" - a bare pid comparison cannot tell those apart.
fm_lock_points_to_owner() {  # <lockdir> <ownerdir>
  local lockdir=$1 ownerdir=$2 actual
  actual=$(cat "$lockdir/owner" 2>/dev/null) || return 1
  [ -n "$actual" ] || return 1
  [ "$actual" = "$ownerdir" ]
}

fm_lock_discard_owner() {
  local ownerdir=$1
  [ -n "$ownerdir" ] || return 0
  fm_lock_clean_known_files "$ownerdir"
  rmdir "$ownerdir" 2>/dev/null || true
}

fm_lock_claim_blocked_by_steal() {
  local lockdir=$1 allowed_steal_owner=${2:-} steal
  steal="$lockdir.steal"
  [ -e "$steal" ] || return 1
  if [ -n "$allowed_steal_owner" ] && fm_lock_points_to_owner "$steal" "$allowed_steal_owner"; then
    return 1
  fi
  return 0
}

# fm_lock_discard_lockdir: tear down a lock directory THIS caller still owns under
# <ownerdir>, used on the abort paths below. Ownership is re-verified immediately
# before removal so an abort can never delete a lock that someone else has since
# taken over.
fm_lock_discard_lockdir() {  # <lockdir> <ownerdir>
  local lockdir=$1 ownerdir=$2
  fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 0
  fm_lock_clean_known_files "$lockdir"
  rmdir "$lockdir" 2>/dev/null || true
}

# fm_lock_claim: record this process as the holder of <lockdir>, which it must
# already own under the token <ownerdir>.
#
# ORDERING IS LOAD-BEARING. The token is verified BEFORE the pid is written. Under
# the old symlink lock the pid lived in the caller's own private ownerdir, so
# writing it first was harmless; now it lives inside the shared lock directory, so
# a late claimant that wrote first would clobber the pid of whoever legitimately
# recreated the lock underneath it. Verifying first is what preserves the invariant
# that a late claimant loses AND leaves the new owner's pid untouched.
fm_lock_claim() {  # <lockdir> <ownerdir> [allowed-steal-owner]
  local lockdir=$1 ownerdir=$2 allowed_steal_owner=${3:-} mypid back
  mypid=${BASHPID:-$$}
  if ! fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if fm_lock_claim_blocked_by_steal "$lockdir" "$allowed_steal_owner"; then
    fm_lock_discard_lockdir "$lockdir" "$ownerdir"
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! { printf '%s\n' "$mypid" > "$lockdir/pid"; } 2>/dev/null; then
    fm_lock_discard_lockdir "$lockdir" "$ownerdir"
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  back=$(cat "$lockdir/pid" 2>/dev/null || true)
  if [ "$back" != "$mypid" ]; then
    fm_lock_discard_lockdir "$lockdir" "$ownerdir"
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  return 0
}

# fm_lock_try_create: publish <lockdir> with mkdir - the atomic create-or-fail gate
# that decides the single winner - then write the ownership token and claim it.
# mkdir failing IS the existence check, and unlike the `[ -e ] || [ -L ]` pre-check
# the symlink version needed, it cannot race.
fm_lock_try_create() {  # <lockdir> [allowed-steal-owner]
  local lockdir=$1 allowed_steal_owner=${2:-} ownerdir
  FM_LOCK_OWNER_DIR=
  ownerdir=$(fm_lock_owner_dir "$lockdir") || return 1
  if ! mkdir "$lockdir" 2>/dev/null; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! { printf '%s\n' "$ownerdir" > "$lockdir/owner"; } 2>/dev/null; then
    rmdir "$lockdir" 2>/dev/null || true
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  # fm_lock_claim owns every cleanup path from here (both the lockdir and the
  # ownerdir) on failure.
  if fm_lock_claim "$lockdir" "$ownerdir" "$allowed_steal_owner"; then
    FM_LOCK_OWNER_DIR=$ownerdir
    return 0
  fi
  return 1
}

fm_lock_remove_path() {
  local lockdir=$1 ownerdir
  ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
  fm_lock_clean_known_files "$lockdir"
  rmdir "$lockdir" 2>/dev/null || return 1
  [ -n "$ownerdir" ] && fm_lock_discard_owner "$ownerdir"
  return 0
}

fm_lock_mid_acquire_is_fresh() {
  local lockdir=$1 pid=$2 mid_acquire_stale floor
  case "$pid" in
    ''|*[!0-9]*)
      # The floor covers the acquirer's own mkdir -> pid-write window. On POSIX
      # that is milliseconds and 2s is generous; on Windows every file op and
      # subprocess in fm_lock_try_create pays spawn tax, so under load the window
      # itself can approach 2s - and misreading a LIVE mid-acquire as stale steals
      # a healthy singleton's lock. Widen the floor there: the failure directions
      # are not symmetric (an extra poll of patience is benign, a stolen live lock
      # is not), and this lib fails safe by design.
      case "$(uname -s 2>/dev/null)" in
        MINGW*|MSYS*|CYGWIN*) floor=5 ;;
        *) floor=2 ;;
      esac
      mid_acquire_stale=$FM_LOCK_STALE_AFTER
      [ "$mid_acquire_stale" -lt "$floor" ] && mid_acquire_stale=$floor
      [ "$(fm_path_age "$lockdir")" -lt "$mid_acquire_stale" ]
      return
      ;;
  esac
  return 1
}

fm_lock_recheck_stale_owner() {
  local lockdir=$1 expected_owner=$2 expected_pid=$3 actual_pid
  if [ -n "$expected_owner" ]; then
    fm_lock_points_to_owner "$lockdir" "$expected_owner" || return 1
  elif [ -e "$lockdir" ]; then
    # A token-less lock (externally seeded) must still be a plain directory.
    [ -d "$lockdir" ] || return 1
  fi
  actual_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$actual_pid" = "$expected_pid" ] || return 1
  if fm_pid_alive "$actual_pid"; then
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$actual_pid"; then
    return 1
  fi
  return 0
}

fm_lock_try_acquire() {
  local lockdir=$1 pid steal cur rc steal_owner primary_owner
  FM_LOCK_HELD_PID=
  FM_LOCK_OWNER_DIR=

  if fm_lock_try_create "$lockdir"; then
    return 0
  fi

  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  if fm_pid_alive "$pid"; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    return 1
  fi

  steal="$lockdir.steal"
  if ! fm_lock_try_acquire "$steal"; then
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  steal_owner=${FM_LOCK_OWNER_DIR:-}

  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if fm_pid_alive "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if fm_lock_mid_acquire_is_fresh "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  if ! fm_lock_points_to_owner "$steal" "$steal_owner"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  primary_owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if ! fm_lock_recheck_stale_owner "$lockdir" "$primary_owner" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  fm_lock_remove_path "$lockdir" || true
  rc=1
  if fm_lock_try_create "$lockdir" "$steal_owner"; then
    rc=0
  fi
  if [ "$rc" -ne 0 ]; then
    # shellcheck disable=SC2034 # Read by callers after fm_lock_try_acquire returns.
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
  fi
  fm_lock_release "$steal"
  return "$rc"
}

fm_lock_acquire_wait() {
  local lockdir=$1
  while ! fm_lock_try_acquire "$lockdir"; do
    sleep 0.1
  done
}

# fm_lock_release: drop <lockdir>, but ONLY if this process is still the recorded
# holder - a lock that has already been taken over by someone else must survive an
# late/duplicate release from its previous owner untouched.
fm_lock_release() {
  local lockdir=$1 pid current ownerdir
  current=${BASHPID:-$$}
  ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$pid" = "$current" ] || return 0
  fm_lock_clean_known_files "$lockdir"
  rmdir "$lockdir" 2>/dev/null || true
  [ -n "$ownerdir" ] && fm_lock_discard_owner "$ownerdir"
  return 0
}

fm_wake_clean_field() {
  LC_ALL=C tr '\t\r\n' '   '
}

fm_wake_append() {
  local kind=$1 key=$2 payload=$3 clean_key clean_payload epoch seq seq_file status
  case "$kind" in
    signal|stale|check|heartbeat) ;;
    *) printf 'fm_wake_append: invalid wake kind: %s\n' "$kind" >&2; return 2 ;;
  esac

  clean_key=$(printf '%s' "$key" | fm_wake_clean_field)
  clean_payload=$(printf '%s' "$payload" | fm_wake_clean_field)
  epoch=$(date +%s)
  seq_file="$STATE/.wake-queue.seq"
  status=0

  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  seq=$(cat "$seq_file" 2>/dev/null || echo 0)
  case "$seq" in
    ''|*[!0-9]*) seq=0 ;;
  esac
  seq=$((seq + 1))
  printf '%s\n' "$seq" > "$seq_file" || status=$?
  if [ "$status" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$clean_key" "$clean_payload" >> "$FM_WAKE_QUEUE" || status=$?
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

fm_wake_restore_queue() {
  local drained=$1 restore
  restore="$STATE/.wake-queue.restore.$(fm_current_pid)"
  if [ -e "$FM_WAKE_QUEUE" ]; then
    cat "$drained" "$FM_WAKE_QUEUE" > "$restore" && mv "$restore" "$FM_WAKE_QUEUE"
  else
    mv "$drained" "$FM_WAKE_QUEUE"
  fi
}

fm_wake_print_deduped() {
  local file=$1
  awk -F '\t' '
    NF >= 5 {
      dedupe = $3 SUBSEP $4
      if ($3 == "heartbeat") {
        dedupe = "heartbeat"
      }
      if (!(dedupe in seen)) {
        order[++count] = dedupe
        seen[dedupe] = 1
      }
      line[dedupe] = $0
    }
    END {
      for (i = 1; i <= count; i++) {
        print line[order[i]]
      }
    }
  ' "$file"
}
