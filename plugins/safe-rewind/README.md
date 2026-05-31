# safe-rewind

Makes Claude Code's native **Esc Esc** rewind non-destructive.

After a rewind + your next prompt, a `Stop` hook detects the new fork in the session `.jsonl` and writes the abandoned (old) branch out as a fresh `<uuid>.jsonl` in the same project dir. It then shows up in `/resume` like any other session. **The original file is never mutated.**

You keep pressing `Esc Esc` exactly as before. Nothing to remember.

## What's in the plugin

| Component | What it does |
|---|---|
| `hooks/safe-rewind.sh` | Stop hook. Auto-snapshots abandoned branches every turn. |
| `skills/recover-rewind` | Manual recovery skill: `/safe-rewind:recover-rewind`. Use for forks created **before** the hook was installed, or when Claude was quit before Stop could fire. |

## Install

From a marketplace that lists this plugin:

```
/plugin install safe-rewind@safe-rewind-marketplace
```

Or load locally for development:

```bash
claude --plugin-dir /path/to/safe-rewind/plugins/safe-rewind
```

Reload after enabling:

```
/reload-plugins
```

## How it works

Sessions are JSON-Lines at `~/.claude/projects/<project-dir>/<session-id>.jsonl`. Message rows link via `uuid` ← `parentUuid`. A native rewind followed by a new prompt creates a fork: the rewind-point uuid ends up with ≥2 children. The **post-rewind continuation** is the live tail; the **abandoned** branch is the pre-rewind tip that fell off the active thread.

Not every shared parent is a rewind, though. A plain assistant `tool_use` row also has ≥2 children — the continuation assistant row *and* the `tool_result` user row — so "shared parent" alone would misfire and shred a live conversation. The hook discriminates with the **active thread**: walk the file's tail leaf up `parentUuid` to the root. A fork parent is a genuine rewind **iff exactly one of its children lies on that active thread and that child is the newest** — i.e. the live tail goes through the post-rewind branch, and the abandoned (older) branch sits off it. Anything else (tool_use/tool_result siblings, nested or interleaved forks) is skipped — declining to snapshot is always safe; destroying a live continuation is not.

The hook:

1. Reads the transcript via the Stop event payload.
2. Builds the fork set over real message rows only (`user`/`assistant`, non-sidechain), deduped by `uuid`, and computes the active thread once.
3. Keeps only genuine rewind forks (exactly-one-newest-child-on-active-thread); logs any other ≥2-child parent to stderr and skips it.
4. For each *new* genuine fork (tracked in `~/.claude/safe-rewind-state.json` so it's idempotent):
   - `head -n` truncates the file just before the post-rewind (active) branch, leaving the abandoned branch as the snapshot's tail.
   - `jq` rewrites every `sessionId` to a fresh uuid.
   - The output goes to a new `<uuid>.jsonl` in the **same project dir** — so `/resume` finds it automatically.
5. Verifies the abandoned branch's uuid **is** present in the snapshot and the active uuid is **absent**; deletes the file if either check fails.
6. Exits 0 always — failure to snapshot never blocks the Stop event.

The detection logic is covered by `test/test-fork-detection.sh` (false-positive and genuine-rewind cases).

## State file

`~/.claude/safe-rewind-state.json` — maps `sessionId → [snapshotted fork uuids]`. Tracks which forks have already been preserved so re-firing on the same fork is a no-op. Safe to delete; the hook will recreate it.

To list preserved branches:

```bash
jq -r 'to_entries[] | "\(.key) → \(.value | length) preserved fork(s): \(.value | join(", "))"' \
  ~/.claude/safe-rewind-state.json
```

## Limitations

- **Multi-rewind at same checkpoint**: one snapshot is written per fork point, and it resumes onto the *most recent* abandoned branch; any earlier abandoned branches at that same checkpoint remain reachable *inside* that snapshot and can be pulled out with `/safe-rewind:recover-rewind`. So nothing is destroyed, but you get one resumable session per checkpoint rather than one per abandoned branch.
- **Hook timing relies on Stop firing**: if Claude Code is quit immediately after rewinding without typing another prompt + receiving a reply, the abandoned branch sits in the file unsnapshotted. Run the bundled `/safe-rewind:recover-rewind` skill as the fallback.
- **No title hint on snapshots**: snapshot inherits the original's `aiTitle`/`customTitle`. Use mtime to map state-file entries to snapshot files.

## Hard rules

- NEVER modifies the original `.jsonl`. Only creates new files.
- Always exits 0 from the hook — failure to snapshot must not block Stop.
- Pure shell: `jq`, `grep`, `head`, `uuidgen`. No Python.

## Why a hook, not a slash command

A slash command can't trigger native `Esc Esc` from inside a session (TUI keystroke isn't exposed to the model). So a `/safe-rewind` command could only do the snapshot half and leave the user pressing Esc Esc separately. The Stop hook is fully transparent — user presses Esc Esc as always; the snapshot happens in the background after the next prompt completes.

## Debug: hook fired but no snapshot appeared

1. **Was there actually a *rewind* fork?** A rewind not followed by a new prompt does not create a fork, and a shared parent that is just a `tool_use`/`tool_result` pair is deliberately ignored. Count *message-row* fork points (parents with ≥2 distinct user/assistant children):
   ```bash
   jq -rs '[.[]|select((.type=="user" or .type=="assistant") and (.isSidechain//false)==false and (.uuid|type=="string"))]
           | unique_by(.uuid) | group_by(.parentUuid)
           | map(select((.[0].parentUuid!=null) and length>1)) | length' <session.jsonl>
   ```
   `0` = no candidate fork. A non-zero count still only snapshots the parents that pass the active-thread test — the hook logs `skipped fork parent …` on stderr for the rest.

2. **Was the fork already snapshotted?** Check the state file — the hook is idempotent (keyed by fork-parent uuid).

3. **Did the hook even run?** Add temporary stderr logging at the top of `safe-rewind.sh` (e.g. `echo "fired $(date)" >> /tmp/safe-rewind.log`), reproduce, then `tail /tmp/safe-rewind.log`.

4. **jq error?** Run manually:
   ```bash
   echo '{"transcript_path":"<path>","session_id":"<id>"}' \
     | bash hooks/safe-rewind.sh
   ```
