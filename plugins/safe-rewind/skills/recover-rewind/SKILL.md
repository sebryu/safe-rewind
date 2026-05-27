---
name: recover-rewind
description: Recover a Claude Code conversation branch that a rewind+fork abandoned, by cloning the session into a NEW resumable session whose active tip is the branch the user chooses — without ever modifying the original. Also splits one forked session into two parallel sessions. If no session id is given, scans recent sessions for forks and asks the user to confirm which one. Use when the user says they "rewound too far", "forked the conversation by mistake", "lost messages after a rewind", "want the old/abandoned branch back", "go back after a rewind", "find sessions with abandoned branches", or wants to recover/split a forked session. This is the MANUAL counterpart to the safe-rewind Stop hook (which auto-snapshots forks going forward); use this skill for forks created before the hook was installed, or when Claude was quit before Stop fired.
---

# Recover a rewound / forked Claude Code session

## Background you need

Claude Code stores each session as JSON-Lines at:

```
~/.claude/projects/<project-dir>/<session-id>.jsonl
```

Message rows link via `uuid` ← `parentUuid`. A **rewind followed by a new prompt creates a fork**: the rewind point (a `uuid`) ends up with **two or more children**. The newer child's branch becomes the active conversation (it is the file's tail); the older child's branch is *abandoned but never deleted* — it still lives in the file, just unreachable from the rewind menu.

On resume, Claude Code reconstructs the active thread by taking the **file's tail leaf and walking up `parentUuid`** to the root. So making a chosen branch active = making its tip the file tail. The `last-prompt`/`leafUuid` records are only the rewind-menu's checkpoint registry; they don't override the tail.

This skill **clones** the session into a new session whose tail is the branch the user picks. The original file is never touched, so you also get "best of both worlds": two parallel resumable sessions, one per branch.

## Hard rules

- **NEVER modify or delete the original `.jsonl`.** Only ever create a new file.
- Don't have the target session open in another Claude Code window during recovery (the resume picker reads the dir; the original isn't mutated, but avoid confusion).
- **Step 6 verification is mandatory** before you tell the user it worked.
- No Python. Use `jq`, `grep`, `head`, `uuidgen`. (Confirm `jq` exists: `command -v jq`.)

---

## 0. No session id given — scan recent sessions and confirm

If the user invoked this **without** a session id, don't guess — scan recent sessions for forks and let the user confirm which one to recover.

Default scope = the **current project dir** (the cwd mapped to `~/.claude/projects/<cwd-with-slashes-as-dashes>`). Scan the most recent ~15 sessions by mtime, report fork counts, and list the **forked** ones:

```bash
DIR="$HOME/.claude/projects/$(pwd | sed 's#/#-#g')"   # current project; or pick another
ls -t "$DIR"/*.jsonl 2>/dev/null | head -15 | while read f; do
  id=$(basename "$f" .jsonl)
  forks=$(jq -rs '[.[]|select(.uuid and .parentUuid)|{u:.uuid,p:.parentUuid}]
                  | group_by(.p) | map(select(length>1)) | length' "$f" 2>/dev/null)
  title=$(jq -rs 'map(.customTitle // .aiTitle)|map(select(.))|last // "—"' "$f" 2>/dev/null)
  mt=$(date -r "$f" "+%Y-%m-%d %H:%M")
  printf "%s | forks:%s | %s | %s\n" "$mt" "${forks:-?}" "$id" "$title"
done
```

Then:
- **Present only the sessions with `forks` ≥ 1** (id, title, last-modified). A forked session may be older than the recent window — if none show up, say so and offer to widen: raise the `head -15`, or scan every project with `~/.claude/projects/*/*.jsonl`.
- **Confirm with the user which session is the one they mean** (use `AskUserQuestion` if more than one candidate) before doing anything. Never auto-pick.
- A `forks:0` result means no abandoned branch in that session — note it but don't offer it for recovery.

Once the user confirms a session, set `FILE`/`DIR` from it and continue at step 2 (skip step 1).

## 1. Resolve the session file (when an id/path WAS given)

The argument may be a full id, a partial id, or a path.

```bash
find ~/.claude/projects -name '<arg>*.jsonl'
```

If several match, list them with their dir and ask which one. Record:
- `FILE` = the matched path
- `DIR` = its parent directory (the project dir)
- the session's working directory (resume must run from here):

```bash
jq -rs 'map(.cwd)|map(select(.))|.[0]' "$FILE"
```

## 2. Find fork points

A fork point is a `parentUuid` shared by ≥2 distinct child `uuid`s:

```bash
jq -rs '[.[]|select(.uuid and .parentUuid)|{u:.uuid,p:.parentUuid}]
        | group_by(.p) | map(select(length>1))
        | map({fork:.[0].p, children:[.[].u]})' "$FILE"
```

If the result is empty: tell the user there is **no fork** in this session — nothing to recover — and stop.

## 3. Describe each fork's branches

For the fork point `P`, show what the branches share and how they differ.

Shared context — preview the nearest preceding **user/assistant** message (the fork point itself is often a `system` row, so walk back if needed):

```bash
jq -rc --arg u "<P>" 'select(.uuid==$u)|{type,role:(.message.role//.type)}' "$FILE"
```

Children (branch heads) with preview + timestamp — the **newer** timestamp is the branch the rewind created (currently active); the **older** is the abandoned one:

```bash
jq -rc --arg p "<P>" 'select(.parentUuid==$p and .uuid)
  | {uuid:.uuid[0:8], ts:.timestamp, role:(.message.role//.type),
     text:((.message.content)|if type=="array"
            then (map(select(.type=="text").text)|join(" "))
            else (.|tostring) end)[0:60]}' "$FILE"
```

## 4. Ask which branch to KEEP active

Use `AskUserQuestion`, one option per branch, each labelled with its preview + timestamp, and mark which is *currently active* (newest). The chosen branch becomes the new clone's active tip.

If the user picks the branch that is **already active** (the newest / file tail), there's nothing to re-point — offer to clone as-is (a plain duplicate session) or stop.

## 5. Build the clone

For a rewind-fork the **rejected** (newer) branch is a contiguous block at the **end** of the file, starting at the rejected child's line. Keep everything before it; the chosen branch becomes the tail.

```bash
# a. line where the rejected branch head starts
L=$(grep -n '"uuid":"<REJECTED_CHILD_UUID>"' "$FILE" | head -1 | cut -d: -f1)

# b. new id + output path (same project dir)
NEW=$(uuidgen | tr 'A-Z' 'a-z'); OUT="$DIR/$NEW.jsonl"

# c. truncate before the rejected branch AND rewrite sessionId to the new id
head -n $((L-1)) "$FILE" \
  | jq -c 'if has("sessionId") then .sessionId=$nid else . end' --arg nid "$NEW" \
  > "$OUT"
```

Trailing `file-history-snapshot` / `last-prompt` lines for the fork's submit may sit just above line `L`; they are harmless to keep (no `uuid`/`parentUuid`, so not part of the tree).

**Fallback for nested/interleaved forks (rare):** if the rejected branch is *not* a clean tail block, instead keep only the lines whose `uuid` lies on the root→chosen-leaf path, plus metadata lines before the chosen leaf, then verify hard in step 6.

## 6. Verify (mandatory)

```bash
# rejected branch head must be gone
grep -c '"uuid":"<REJECTED_CHILD_UUID>"' "$OUT"      # expect 0

# user prompts now present — chosen branch's distinguishing prompt should appear,
# the rejected branch's should NOT
jq -rc 'select(.message.role=="user")
  | (.message.content|if type=="array"
       then (map(select(.type=="text").text)|join(" ")) else . end)' "$OUT"
```

Also confirm the last message line's `parentUuid` resolves to a `uuid` present in `$OUT` (the chain is intact), and show the user the final 1–2 message texts so they can confirm it's the branch they wanted. Only proceed if all checks pass.

## 7. Report

```
cd <session cwd>
claude --resume <NEW>
```

Tell the user:
- The new session `<NEW>` resumes onto the branch they chose.
- The **original** session id is unchanged and still resumable (it keeps the other branch) — so both branches now survive as two sessions.
- To discard the recovery: `rm "<OUT>"`.

## Scope / honesty

- This recovers the **conversation transcript** cleanly.
- It does **not** restore working-tree files. `file-history-snapshot` entries are tied to the rewind/checkpoint machinery and won't replay onto disk from a hand-built clone. If the lost content was *code changes*, recover the text from the transcript but rely on **git** for file state.
