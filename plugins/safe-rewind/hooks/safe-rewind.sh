#!/bin/bash
# safe-rewind: auto-snapshot abandoned branches after native Esc-Esc rewind.
# Fires on Stop; reads transcript via stdin payload; for each newly-detected
# GENUINE rewind fork it preserves the abandoned (pre-rewind) branch as a
# brand-new resumable session in the same project dir.
#
# A native Esc-Esc rewind + new prompt makes one parentUuid have >=2 children.
# But a plain assistant tool_use row ALSO has >=2 children (the continuation
# assistant row + the tool_result user row), so "shared parent" alone is NOT a
# rewind. Discriminator (verified): a fork parent P is a genuine rewind IFF
# exactly one of its children lies on the ACTIVE THREAD (tail leaf walked up
# via parentUuid to root) AND that on-path child is the NEWEST child of P.
#   - genuine rewind: live tail goes through the NEWER child; OLDER child is
#     off-path -> preserve the older child's branch.
#   - tool_use/tool_result false positive: live tail goes through the OLDER
#     child, newer (tool_result) child is off-path -> NOT newest-on-path -> skip.
# Anything else (nested/interleaved/multi-rewind) is skipped too: skipping is
# the safe choice since we must never destroy a live continuation.
#
# State: ~/.claude/safe-rewind-state.json maps sessionId -> [snapshotted fork uuids].
# Output: one stderr line per snapshot; exit 0 always (never blocks Stop).

set -u

PAYLOAD=$(cat)

# jq is required for everything below. Warn (don't go silent) and bail safely.
if ! command -v jq >/dev/null 2>&1; then
  echo "safe-rewind: jq not found on PATH; cannot scan for rewind forks (skipping)." >&2
  exit 0
fi

TRANSCRIPT=$(echo "$PAYLOAD" | jq -r '.transcript_path // empty')
SESSION=$(echo "$PAYLOAD" | jq -r '.session_id // empty')

[[ -z "$TRANSCRIPT" || ! -f "$TRANSCRIPT" ]] && exit 0
[[ -z "$SESSION" ]] && exit 0

STATE_FILE="$HOME/.claude/safe-rewind-state.json"
[[ -f "$STATE_FILE" ]] || echo '{}' > "$STATE_FILE"

DIR=$(dirname "$TRANSCRIPT")

# Enumerate GENUINE rewind forks. One jq pass emits, per clean rewind parent, a
# TAB-separated line:  <fork_parent>\t<abandoned_child_uuid>\t<active_child_uuid>
# Non-clean >=2-child parents are reported on stderr (status "skip:<reason>")
# so they're debuggable, and never produce a snapshot line on stdout.
#
# Two row sets are used:
#   $allrows  - every row carrying a string uuid; used to build the parentUuid
#               map for the active-thread walk (the live chain can pass through
#               non-message rows, so the walk must see them).
#   $urows    - real message rows only (user/assistant, not sidechain),
#               deduped by uuid to drop resume/crash duplicate lines; used for
#               fork grouping so tool/system noise can't fabricate forks.
FORKS=$(jq -rs '
  def walk($leaf; $par):
    # tail leaf -> root, guarding null/missing parents and cycles (iteration cap)
    [ {cur:$leaf, n:0, acc:[]}
      | until( (.cur==null) or (.n > 1000000) ;
          { cur: ($par[.cur]), n:(.n+1), acc:(.acc + [.cur]) } )
      | .acc ] | add // [];

  ([.[] | select(.uuid|type=="string")]) as $ordered
  | ($ordered | unique_by(.uuid)) as $allrows
  | ($allrows | map({key:.uuid, value:(.parentUuid)}) | from_entries) as $par
  | ($ordered | last | .uuid) as $leaf            # tail leaf in FILE order
  | (walk($leaf; $par) | map({key:., value:true}) | from_entries) as $aset

  | ([.[]
       | select((.type=="user" or .type=="assistant")
                and ((.isSidechain // false)==false)
                and (.uuid|type=="string"))]
     | unique_by(.uuid)) as $urows

  | $urows
  | group_by(.parentUuid)
  | map(select((.[0].parentUuid != null) and (length>=2)))
  | map(
      (sort_by(.timestamp)) as $kids
    | ($kids | map(select($aset[.uuid] != null))) as $onpath
    | ($kids | max_by(.timestamp) | .uuid) as $newest
    | if (($onpath|length)==1) and ($onpath[0].uuid == $newest)
      then {ok:true,
            fork:$kids[0].parentUuid,
            abandoned:($kids | map(select($aset[.uuid] == null)) | .[0].uuid),
            active:$onpath[0].uuid}
      else {ok:false, fork:$kids[0].parentUuid,
            nchild:($kids|length), onpath:($onpath|length)}
      end )
  | .[]
  | if .ok
    then "OK\t\(.fork)\t\(.abandoned)\t\(.active)"
    else "SKIP\t\(.fork)\t\(.nchild)\t\(.onpath)"
    end
' "$TRANSCRIPT" 2>/dev/null)

[[ -z "$FORKS" ]] && exit 0

# Load already-snapshotted fork uuids for this session.
SEEN=$(jq -r --arg s "$SESSION" '.[$s] // [] | .[]' "$STATE_FILE" 2>/dev/null | sort -u)

NEW_FORK_UUIDS=()
SNAPSHOTS=()

while IFS=$'\t' read -r STATUS FORK A B; do
  [[ -z "$STATUS" ]] && continue

  if [[ "$STATUS" == "SKIP" ]]; then
    # A=child count, B=on-path count. Note why we declined, for debugging.
    echo "safe-rewind: skipped fork parent $FORK ($A children, $B on active thread) — not a clean rewind" >&2
    continue
  fi

  # STATUS == OK: A=abandoned child uuid, B=active child uuid.
  ABANDONED_UUID="$A"
  ACTIVE_UUID="$B"

  if echo "$SEEN" | grep -qx "$FORK"; then
    continue
  fi

  # Truncate at the ACTIVE child's first line L; keep everything before it so
  # the snapshot's tail is the abandoned branch. grep -F: fixed-string match,
  # robust to any line-format change around the uuid.
  L=$(grep -n -F "\"uuid\":\"$ACTIVE_UUID\"" "$TRANSCRIPT" | head -1 | cut -d: -f1)
  [[ -z "$L" ]] && continue

  NEW=$(uuidgen | tr 'A-Z' 'a-z')
  OUT="$DIR/$NEW.jsonl"

  # head -n (L-1) | rewrite sessionId to the new id, leaving every field intact.
  head -n $((L-1)) "$TRANSCRIPT" \
    | jq -c --arg nid "$NEW" 'if has("sessionId") then .sessionId=$nid else . end' \
    > "$OUT" 2>/dev/null

  if [[ ! -s "$OUT" ]]; then
    rm -f "$OUT"
    continue
  fi

  # Verify BOTH: abandoned child present, active child absent. Either failing
  # means our truncation didn't isolate the abandoned branch -> discard.
  if ! grep -q -F "\"uuid\":\"$ABANDONED_UUID\"" "$OUT"; then
    rm -f "$OUT"
    continue
  fi
  if grep -q -F "\"uuid\":\"$ACTIVE_UUID\"" "$OUT"; then
    rm -f "$OUT"
    continue
  fi

  NEW_FORK_UUIDS+=("$FORK")
  SNAPSHOTS+=("$NEW")
done <<< "$FORKS"

(( ${#NEW_FORK_UUIDS[@]} == 0 )) && exit 0

# Persist state: append new fork uuids to this session's snapshotted list.
# Stop can fire concurrently, so serialise the read-modify-write. Use flock if
# available (Linux); macOS lacks flock by default, so degrade gracefully to the
# atomic-mv behaviour rather than failing.
persist_state() {
  TMP_STATE=$(mktemp)
  jq --arg s "$SESSION" \
     --argjson add "$(printf '%s\n' "${NEW_FORK_UUIDS[@]}" | jq -R . | jq -s .)" '
    .[$s] = ((.[$s] // []) + $add | unique)
  ' "$STATE_FILE" > "$TMP_STATE" && mv "$TMP_STATE" "$STATE_FILE"
}

if command -v flock >/dev/null 2>&1; then
  (
    flock 9
    persist_state
  ) 9>"$STATE_FILE.lock"
else
  persist_state
fi

# Notify (stderr; non-blocking on Stop).
for i in "${!SNAPSHOTS[@]}"; do
  echo "safe-rewind: preserved abandoned branch as ${SNAPSHOTS[$i]}" >&2
done
exit 0
