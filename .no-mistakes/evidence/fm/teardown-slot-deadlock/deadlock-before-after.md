# Two-record treehouse slot deadlock - before vs after

End-to-end reproduction of the live 2026-09-22 report, with the names from it:
`cache-tags-guard` (stale) and `ts-parity-s1` (the real owner) both record
`worktree=<pool>/2/waselni-backend`, and the slot's own claim file reads
`task=ts-parity-s1`. A live worker process runs inside the contested slot.

Driver: `repro-two-record-slot-deadlock.sh` (in this directory). It builds a real
treehouse pool slot (git worktree + `treehouse-state.json` + `.fm-slot-owner`),
two task records, and a live process in the slot, then runs the real
`bin/fm-teardown.sh` against them. Full output: `before-fix-deadlock-transcript.txt`,
`after-fix-deadlock-transcript.txt`.

## Before (base f5735dc) - both members permanently stuck

```
$ fm-teardown.sh cache-tags-guard --force
REFUSED: task cache-tags-guard's recorded worktree .../2/waselni-backend is also task ts-parity-s1's recorded worktree.
Returning that pool slot would kill ts-parity-s1's processes and reset its copy, so nothing was changed - not even with --force.
[exit 1]

$ fm-teardown.sh ts-parity-s1 --force
REFUSED: task ts-parity-s1's recorded worktree .../2/waselni-backend is also task cache-tags-guard's recorded worktree.
Returning that pool slot would kill cache-tags-guard's processes and reset its copy, so nothing was changed - not even with --force.
[exit 1]

  state/cache-tags-guard.meta (stale record)     PRESENT   <- stale endpoint stays in the fleet view
  state/ts-parity-s1.meta (live owner record)    PRESENT
  slot returned to the treehouse pool            no
```

## After (b7049e7) - the claim breaks the tie

```
$ fm-teardown.sh cache-tags-guard --force
warning: task cache-tags-guard's recorded worktree .../2/waselni-backend was reassigned to task
ts-parity-s1 (home ...), which claimed that pool slot after this record was written; that slot is
no longer cache-tags-guard's, so its processes, copy, and claim are left untouched and only
cache-tags-guard's own cleanup runs.
teardown cache-tags-guard complete (window firstmate:fm-cache-tags-guard; pool slot
.../2/waselni-backend left to task ts-parity-s1 (home ...), which it was reassigned to)
[exit 0]

  state/cache-tags-guard.meta (stale record)     GONE      <- stale endpoint cleared
  state/ts-parity-s1.meta (live owner record)    PRESENT
  pool/2/.fm-slot-owner (slot claim)             PRESENT   <- owner's claim untouched
  ts-parity-s1 worker in the slot                ALIVE     <- live worker never killed
  slot returned to the treehouse pool            no        <- slot never returned/reset

$ fm-teardown.sh ts-parity-s1 --force     # the real owner, once its worker finished
teardown ts-parity-s1 complete (window firstmate:fm-ts-parity-s1, worktree .../2/waselni-backend)
[exit 0]

  state/ts-parity-s1.meta (live owner record)    GONE
  pool/2/.fm-slot-owner (slot claim)             GONE
  slot returned to the treehouse pool            YES
```

## Guard states that must still refuse

Covered by `tests/fm-teardown-endpoint-safety.test.sh`
(`test_claim_breaks_the_two_record_slot_deadlock_only_for_the_non_owner`):

- no claim on the contested slot -> still REFUSED (no evidence which record is stale)
- claim naming *this* record -> still REFUSED (the other record is the stale one)
- unreadable claim -> still REFUSED, and names the claim file to inspect

## Descendant (secondmate) half

`tests/fm-secondmate-safety.test.sh::test_secondmate_force_teardown_clears_reassigned_duplicated_child_slot`
(added in this test pass) drives `fm-teardown.sh domain --force` over a secondmate
home whose two child records name one reused slot whose claim names a third task:
before the fix the whole forced teardown refused; after it the home is retired, both
child windows are killed, and the slot's checkout, sentinel file and claim survive
with no `treehouse return`.
