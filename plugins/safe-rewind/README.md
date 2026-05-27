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

Sessions are JSON-Lines at `~/.claude/projects/<project-dir>/<session-id>.jsonl`. Message rows link via `uuid` ← `parentUuid`. A native rewind followed by a new prompt creates a fork: the rewind-point uuid has ≥2 children. The oldest child is the **abandoned** branch (the pre-rewind tip); the newest is the **post-rewind continuation** (currently active).

The hook:

1. Reads the transcript via the Stop event payload.
2. Enumerates fork points: `parentUuid`s shared by ≥2 children, sorted by timestamp.
3. For each *new* fork (tracked in `~/.claude/safe-rewind-state.json` so it's idempotent):
   - `head -n` truncates the file just before the post-rewind branch.
   - `jq` rewrites every `sessionId` to a fresh uuid.
   - The output goes to a new `<uuid>.jsonl` in the **same project dir** — so `/resume` finds it automatically.
4. Verifies the preserved branch's uuid is present in the snapshot; deletes the file if not.
5. Exits 0 always — failure to snapshot never blocks the Stop event.

## State file

`~/.claude/safe-rewind-state.json` — maps `sessionId → [snapshotted fork uuids]`. Tracks which forks have already been preserved so re-firing on the same fork is a no-op. Safe to delete; the hook will recreate it.

To list preserved branches:

```bash
jq -r 'to_entries[] | "\(.key) → \(.value | length) preserved fork(s): \(.value | join(", "))"' \
  ~/.claude/safe-rewind-state.json
```

## Limitations

- **Multi-rewind at same checkpoint**: only the OLDEST branch per fork point is preserved. If the user rewinds to the same checkpoint three times, intermediate rewound branches are lost.
- **Hook timing relies on Stop firing**: if Claude Code is quit immediately after rewinding without typing another prompt + receiving a reply, the abandoned branch sits in the file unsnapshotted. Run the bundled `/safe-rewind:recover-rewind` skill as the fallback.
- **No title hint on snapshots**: snapshot inherits the original's `aiTitle`/`customTitle`. Use mtime to map state-file entries to snapshot files.

## Hard rules

- NEVER modifies the original `.jsonl`. Only creates new files.
- Always exits 0 from the hook — failure to snapshot must not block Stop.
- Pure shell: `jq`, `grep`, `head`, `uuidgen`. No Python.

## Why a hook, not a slash command

A slash command can't trigger native `Esc Esc` from inside a session (TUI keystroke isn't exposed to the model). So a `/safe-rewind` command could only do the snapshot half and leave the user pressing Esc Esc separately. The Stop hook is fully transparent — user presses Esc Esc as always; the snapshot happens in the background after the next prompt completes.

## Debug: hook fired but no snapshot appeared

1. **Was there actually a fork?** A rewind not followed by a new prompt does not create a fork.
   ```bash
   jq -rs '[.[]|select(.uuid and .parentUuid)|{u:.uuid,p:.parentUuid}]
           | group_by(.p) | map(select(length>1)) | length' <session.jsonl>
   ```
   `0` = no fork; hook is correct to do nothing.

2. **Was the fork already snapshotted?** Check the state file — the hook is idempotent.

3. **Did the hook even run?** Add temporary stderr logging at the top of `safe-rewind.sh` (e.g. `echo "fired $(date)" >> /tmp/safe-rewind.log`), reproduce, then `tail /tmp/safe-rewind.log`.

4. **jq error?** Run manually:
   ```bash
   echo '{"transcript_path":"<path>","session_id":"<id>"}' \
     | bash hooks/safe-rewind.sh
   ```
