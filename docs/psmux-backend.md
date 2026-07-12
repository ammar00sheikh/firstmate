# psmux backend (Windows)

Setup guide and verification record for `bin/backends/psmux.sh`.

[psmux](https://community.chocolatey.org/packages/psmux) is a native Windows terminal multiplexer that implements tmux's CLI.
It reports itself as `tmux 3.3.6`, and it exists for the reason firstmate needs it: **tmux does not run natively on Windows**.

On Windows, psmux is therefore the *reference* session provider, not an experimental one — the role tmux plays everywhere else.
The adapter is a thin shim: it sets `FM_TMUX_BIN=psmux` and reuses `bin/fm-tmux-lib.sh`'s verified composer classifier and verify-and-retry submit core outright, so the two cannot drift apart.
Only the places psmux genuinely differs from tmux are overridden.

## Prerequisites

The universal toolchain is owned by [configuration.md](configuration.md#toolchain); this section adds only the backend-specific parts.

- `choco install psmux`
- **Git for Windows** — every task pane is bootstrapped into Git Bash (see difference 3). Override the path with `FM_PSMUX_BASH` if Git is not in its default location.
- treehouse still provides the worktrees. psmux is a session provider only, like herdr and zellij.

Select it with `--backend psmux`, `FM_BACKEND=psmux`, or `config/backend`. It is also auto-detected (below).

## Container shape

One `firstmate` session, one window per task — the same shape as tmux.
Each task window carries a stable `#{window_id}` (`@N`) as its rename-proof handle.

## Runtime auto-detection

`fm_backend_detect` checks **`PSMUX_SESSION` before `$TMUX`**, and that ordering is load-bearing rather than stylistic.

psmux *deliberately sets `$TMUX`* inside its own panes as a tmux-compatibility shim, so tmux-aware tools keep working:

```
TMUX=/tmp/psmux-9568/default,51589,0
TMUX_PANE=%1
PSMUX_SESSION=__warm__
PSMUX_TARGET_SESSION=__warm__
PSMUX_CLAUDE_TEAMMATE_MODE=tmux
```

If `$TMUX` won the detection race, firstmate running inside psmux would auto-select the **tmux** adapter and then shell out to a `tmux` binary that does not exist on Windows.
`PSMUX_SESSION` is the honest marker; a real tmux never sets it.

## Verified differences from tmux

Each was verified against the real binary. **Every one of them fails silently** — psmux returns exit 0 in all five cases — which is what makes them worth writing down.

### 1. `new-window -P -F '#{window_id}'` exits 0 and prints nothing

The window *is* created; the id is simply never emitted (`-P` alone is equally empty).
The tmux adapter depends on that id as its rename-proof handle, so the psmux adapter creates the window by name and then **reads the id back** with `display-message`.

### 2. `capture-pane -S -<n>` is ignored

The **negative** ("n lines back") form returns the whole buffer regardless of `n`, bounded only by `history-limit` (default 2000).
The **absolute** form (`-S <n> -E <n>`) *does* work — which is why `fm-tmux-lib.sh`'s composer classifier, which reads exactly the cursor row, is reusable unchanged.
`fm_backend_psmux_capture` applies the bound with `tail -n` instead.

### 3. Panes are hard-wired to PowerShell

`new-window <command>` silently drops a trailing command, and `set-option -g default-shell` returns 0 while not existing at all (it never appears in `show-options`).

Every command firstmate sends into a pane is POSIX (`treehouse get`, the `GOTMPDIR` export, the harness launch line), so each new window is bootstrapped into Git Bash **by absolute path**, and the adapter blocks on a marker echo until a POSIX shell actually answers.

The absolute path is not fussiness: **bare `bash` inside a PowerShell pane resolves to WSL**, which on a machine without WSL fails with `HCS_E_HYPERV_NOT_INSTALLED` — a confusing error a long way from its cause.

After bootstrap, `#{pane_current_command}` reports `bash`, which is what keeps the agent-liveness classifier working.

### 4. `#{pane_current_path}` reports a native path

It returns `E:\Waselni\...`, while firstmate compares against POSIX paths.
`fm_backend_psmux_current_path` normalizes with `cygpath -u` at that one boundary, so fm-spawn.sh's worktree discovery — and its fail-closed isolation guard, a string comparison that decides whether a crewmate may launch at all — never sees a path flavor it cannot match.

### 5. A dead target resolves to the ACTIVE window — the dangerous one

psmux does not fail on a stale target. A killed window's `@id`, *or* its `session:window` name, keeps resolving with exit 0 to whatever window is currently active:

```
$ psmux kill-window -t @2
$ psmux list-windows -t d -F '#{window_name}'
w0                                  # @2 is gone
$ psmux display-message -p -t @2 '#{pane_id}'
%1                                  # rc=0 — and %1 is w0's pane
$ psmux send-keys -t d:t1 'hello'   # rc=0 — lands in w0
```

Unguarded, that is not a stale read but a **misdelivery**: a send aimed at a torn-down task would be typed into whatever pane happens to be active — another crewmate's, or firstmate's own — and a capture of a dead task would return another task's screen.

`list-windows` is the only surface that tells the truth, so **every** operation in the adapter gates on `fm_backend_psmux_target_ready` first.
On a dead target: capture, send, and `current_path` refuse; `composer_state` reports `unknown`; `send_text_submit` reports `send-failed`.
This is why each op is wrapped rather than calling `psmux` directly.

## Known gaps

- **No native busy state and no native event push.** Like tmux, psmux reports `unknown` for `fm_backend_busy_state`, so `fm-watch.sh` keeps its pane-hash + `FM_BUSY_REGEX` detection and its poll loop. No behavior change.
- **`--secondmate` is not separately verified** on psmux beyond the shared tmux code path.
- `set-option -g default-shell` accepting-and-ignoring is representative: treat any psmux option not visible in `show-options` as unimplemented, regardless of its exit code.
