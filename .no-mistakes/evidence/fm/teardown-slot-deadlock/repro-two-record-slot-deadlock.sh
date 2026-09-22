#!/usr/bin/env bash
# Reproduce the live 2026-09-22 two-record treehouse pool-slot deadlock end to
# end against a real bin/fm-teardown.sh, using the names from the report:
#   cache-tags-guard  - the stale record (worker gone, PR merged)
#   ts-parity-s1      - the real current owner, named by the slot's own claim
# Both metas record worktree=<pool>/2/waselni-backend, mirroring
# /Users/cto/.treehouse/waselni-backend-89119c/2/waselni-backend.
#
# usage: repro-two-record-slot-deadlock.sh <fm-teardown.sh path> <repo root>
set -u

TEARDOWN=${1:?teardown script}
ROOT=${2:?repo root}
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/fm-slot-deadlock-repro.XXXXXX")
# Canonicalize: on macOS $TMPDIR is a symlink, and a home reachable under two
# spellings makes the record scan match a record against itself.
SCRATCH=$(cd "$SCRATCH" && pwd -P)
trap 'rm -rf "$SCRATCH"' EXIT

STALE=cache-tags-guard
OWNER=ts-parity-s1
HOME_DIR="$SCRATCH/home"
PROJECT="$SCRATCH/projects/waselni-backend"
POOL="$SCRATCH/.treehouse/waselni-backend-89119c"
SLOT="$POOL/2/waselni-backend"
RUNTIME_LOG="$SCRATCH/runtime.log"

mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" \
  "$SCRATCH/fakebin" "$POOL/2" "$PROJECT"
: > "$RUNTIME_LOG"

for cmd in tmux treehouse; do
  cat > "$SCRATCH/fakebin/$cmd" <<SH
#!/usr/bin/env bash
printf '$cmd' >> "\${FM_RUNTIME_LOG:?}"
printf ' <%s>' "\$@" >> "\${FM_RUNTIME_LOG:?}"
printf '\n' >> "\${FM_RUNTIME_LOG:?}"
exit 0
SH
  chmod +x "$SCRATCH/fakebin/$cmd"
done

git init -q "$PROJECT"
git -C "$PROJECT" -c user.name=test -c user.email=test@example.invalid \
  commit --allow-empty -qm pool-fixture
git -C "$PROJECT" worktree add -q --detach "$SLOT"
printf '{"worktrees":[{"name":"2","path":"%s"}]}\n' "$SLOT" > "$POOL/treehouse-state.json"

write_meta() {  # <id>
  { printf 'window=firstmate:fm-%s\n' "$1"
    printf 'endpoint_task_id=%s\n' "$1"
    printf 'worktree=%s\n' "$SLOT"
    printf 'project=%s\n' "$PROJECT"
    printf 'kind=scout\n'
  } > "$HOME_DIR/state/$1.meta"
}
write_meta "$STALE"
write_meta "$OWNER"
# The slot's own claim, written by fm-spawn.sh when ts-parity-s1 took the slot.
printf 'task=%s\nhome=%s\n' "$OWNER" "$HOME_DIR" > "$POOL/2/.fm-slot-owner"

# ts-parity-s1's live worker, running inside the contested slot.
( cd "$SLOT" && exec sleep 60 ) &
WORKER=$!

run_teardown() {  # <id> [extra args...]
  local id=$1; shift
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$RUNTIME_LOG" \
    FM_GATE_REFUSE_BYPASS=1 \
    PATH="$SCRATCH/fakebin:$PATH" "$TEARDOWN" "$id" "$@" 2>&1
  return $?
}

state_line() {  # <label> <path>
  if [ -e "$2" ]; then printf '  %-46s PRESENT\n' "$1"; else printf '  %-46s GONE\n' "$1"; fi
}

report_state() {
  state_line "state/$STALE.meta (stale record)" "$HOME_DIR/state/$STALE.meta"
  state_line "state/$OWNER.meta (live owner record)" "$HOME_DIR/state/$OWNER.meta"
  state_line "pool/2/.fm-slot-owner (slot claim)" "$POOL/2/.fm-slot-owner"
  state_line "pool/2/waselni-backend/.git (slot checkout)" "$SLOT/.git"
  if kill -0 "$WORKER" 2>/dev/null; then
    printf '  %-46s ALIVE (pid %s)\n' "ts-parity-s1 worker in the slot" "$WORKER"
  else
    printf '  %-46s KILLED\n' "ts-parity-s1 worker in the slot"
  fi
  if grep -Fq 'treehouse <return>' "$RUNTIME_LOG" 2>/dev/null; then
    printf '  %-46s YES\n' "slot returned to the treehouse pool"
  else
    printf '  %-46s no\n' "slot returned to the treehouse pool"
  fi
}

printf '=== fixture ===\n'
printf 'teardown under test : %s\n' "$TEARDOWN"
printf 'contested slot      : %s\n' "$SLOT"
printf 'slot claim          : task=%s\n' "$OWNER"
printf 'records naming it   : %s (stale), %s (live owner)\n\n' "$STALE" "$OWNER"

printf '=== $ fm-teardown.sh %s --force ===\n' "$STALE"
rc=0
run_teardown "$STALE" --force || rc=$?
printf '[exit %s]\n\n' "$rc"
printf '=== state after tearing down the stale record ===\n'
report_state
printf '\n'

kill "$WORKER" 2>/dev/null || true
wait "$WORKER" 2>/dev/null || true

printf '=== $ fm-teardown.sh %s   (the real owner, after its worker finished) ===\n' "$OWNER"
: > "$RUNTIME_LOG"
rc=0
run_teardown "$OWNER" --force || rc=$?
printf '[exit %s]\n\n' "$rc"
printf '=== state after tearing down the owner record ===\n'
report_state
