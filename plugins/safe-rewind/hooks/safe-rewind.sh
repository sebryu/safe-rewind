#!/bin/bash
# safe-rewind: auto-snapshot abandoned branches after native Esc-Esc rewind.
# Fires on Stop; reads transcript via stdin payload; for each newly-detected
# fork point (parent uuid shared by >=2 children) it preserves the oldest
# child's branch as a brand-new resumable session in the same project dir.
#
# State: ~/.claude/safe-rewind-state.json maps sessionId -> [snapshotted fork uuids].
# Output: one stderr line per snapshot; exit 0 always (never blocks Stop).

set -u

PAYLOAD=$(cat)
TRANSCRIPT=$(echo "$PAYLOAD" | jq -r '.transcript_path // empty')
SESSION=$(echo "$PAYLOAD" | jq -r '.session_id // empty')

[[ -z "$TRANSCRIPT" || ! -f "$TRANSCRIPT" ]] && exit 0
[[ -z "$SESSION" ]] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

STATE_FILE="$HOME/.claude/safe-rewind-state.json"
[[ -f "$STATE_FILE" ]] || echo '{}' > "$STATE_FILE"

DIR=$(dirname "$TRANSCRIPT")

# Enumerate fork points: parent uuid -> children sorted by timestamp asc.
FORKS=$(jq -rs '
  [.[] | select(.uuid and .parentUuid) | {u:.uuid, p:.parentUuid, t:.timestamp}]
  | group_by(.p) | map(select(length>=2))
  | map({fork:.[0].p, children:(sort_by(.t) | map(.u))})
  | .[] | "\(.fork)\t\(.children | join(","))"
' "$TRANSCRIPT" 2>/dev/null)

[[ -z "$FORKS" ]] && exit 0

# Load already-snapshotted fork uuids for this session.
SEEN=$(jq -r --arg s "$SESSION" '.[$s] // [] | .[]' "$STATE_FILE" 2>/dev/null | sort -u)

NEW_FORK_UUIDS=()
SNAPSHOTS=()

while IFS=$'\t' read -r FORK CHILDREN; do
  [[ -z "$FORK" ]] && continue
  if echo "$SEEN" | grep -qx "$FORK"; then
    continue
  fi

  # children is comma-separated, sorted oldest-first.
  IFS=',' read -r -a KIDS <<< "$CHILDREN"
  (( ${#KIDS[@]} >= 2 )) || continue

  # Truncate at the FIRST rewound branch (kids[1]); keep kids[0] (original) as snapshot tail.
  REJECT_UUID="${KIDS[1]}"
  L=$(grep -n "\"uuid\":\"$REJECT_UUID\"" "$TRANSCRIPT" | head -1 | cut -d: -f1)
  [[ -z "$L" ]] && continue

  NEW=$(uuidgen | tr 'A-Z' 'a-z')
  OUT="$DIR/$NEW.jsonl"

  # head -n (L-1) | rewrite sessionId to the new id, leaving every other field intact.
  head -n $((L-1)) "$TRANSCRIPT" \
    | jq -c --arg nid "$NEW" 'if has("sessionId") then .sessionId=$nid else . end' \
    > "$OUT" 2>/dev/null

  if [[ ! -s "$OUT" ]]; then
    rm -f "$OUT"
    continue
  fi

  # Verify the original (preserved) child uuid is still present in the snapshot.
  KEEP_UUID="${KIDS[0]}"
  if ! grep -q "\"uuid\":\"$KEEP_UUID\"" "$OUT"; then
    rm -f "$OUT"
    continue
  fi

  NEW_FORK_UUIDS+=("$FORK")
  SNAPSHOTS+=("$NEW")
done <<< "$FORKS"

(( ${#NEW_FORK_UUIDS[@]} == 0 )) && exit 0

# Persist state: append new fork uuids to this session's snapshotted list.
TMP_STATE=$(mktemp)
jq --arg s "$SESSION" --argjson add "$(printf '%s\n' "${NEW_FORK_UUIDS[@]}" | jq -R . | jq -s .)" '
  .[$s] = ((.[$s] // []) + $add | unique)
' "$STATE_FILE" > "$TMP_STATE" && mv "$TMP_STATE" "$STATE_FILE"

# Notify (stderr; non-blocking on Stop).
for i in "${!SNAPSHOTS[@]}"; do
  echo "safe-rewind: preserved abandoned branch as ${SNAPSHOTS[$i]}" >&2
done
exit 0
