#!/bin/bash
# test-fork-detection.sh — exercises the safe-rewind Stop hook against two cases:
#   1. false positive: an assistant tool_use whose parent has two children
#      (continuation assistant + tool_result user). MUST NOT snapshot.
#   2. genuine rewind: a parent with an abandoned older branch and an active
#      newer branch reaching the file tail. MUST snapshot the abandoned branch.
#
# All outputs go to a fresh /tmp workdir with a temp $HOME so the real
# ~/.claude state is never touched. Prints PASS/FAIL per case; exits non-zero
# if any assertion fails. Pure shell — no Python/node.

set -u

HOOK="$(cd "$(dirname "$0")/.." && pwd)/hooks/safe-rewind.sh"
FIXTURE_FP="/tmp/safe-rewind-fixtures/false-positive-toolresult.jsonl"

FAILED=0

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILED=1; }

# run_hook <transcript_path> <session_id> <fake_home>
# Feeds the Stop payload to the hook with HOME pointed at a sandbox dir.
run_hook() {
  local tp="$1" sid="$2" home="$3"
  printf '{"transcript_path":"%s","session_id":"%s"}' "$tp" "$sid" \
    | HOME="$home" bash "$HOOK"
}

# count_snapshots <dir> <input_basename>
# Counts *.jsonl files in <dir> other than the input file.
count_snapshots() {
  local dir="$1" input="$2" n=0 f
  for f in "$dir"/*.jsonl; do
    [[ -e "$f" ]] || continue
    [[ "$(basename "$f")" == "$input" ]] && continue
    n=$((n+1))
  done
  echo "$n"
}

# ---------------------------------------------------------------------------
# Case 1: false positive (tool_use parent with continuation + tool_result kids)
# ---------------------------------------------------------------------------
echo "=== Case 1: false positive (tool_use/tool_result) ==="
if [[ ! -f "$FIXTURE_FP" ]]; then
  fail "case1: fixture missing at $FIXTURE_FP"
else
  WORK1=$(mktemp -d /tmp/safe-rewind-test-fp.XXXXXX)
  HOME1=$(mktemp -d /tmp/safe-rewind-home-fp.XXXXXX)
  mkdir -p "$HOME1/.claude"
  cp "$FIXTURE_FP" "$WORK1/input.jsonl"
  BEFORE_SUM=$(shasum "$WORK1/input.jsonl" | awk '{print $1}')

  run_hook "$WORK1/input.jsonl" "fp-test" "$HOME1" 2>"$WORK1/stderr.txt"
  RC=$?

  N=$(count_snapshots "$WORK1" "input.jsonl")
  AFTER_SUM=$(shasum "$WORK1/input.jsonl" | awk '{print $1}')

  [[ "$RC" -eq 0 ]] && pass "case1: hook exited 0" || fail "case1: hook exit code $RC (expected 0)"
  [[ "$N" -eq 0 ]] && pass "case1: zero snapshots created" || fail "case1: $N snapshot(s) created (expected 0)"
  [[ "$BEFORE_SUM" == "$AFTER_SUM" ]] && pass "case1: input unchanged byte-for-byte" \
                                       || fail "case1: input file was modified"
fi

# ---------------------------------------------------------------------------
# Case 2: genuine rewind. Hand-built linear chain, then a fork at parent P:
#   - older child (abandoned): a-old -> a-old2  (off the active thread)
#   - newer child (active):    a-new -> a-new2 -> a-new3 (reaches file tail)
# Timestamps make a-new the NEWEST child of P; the tail leaf (a-new3) walks up
# through a-new, so a-new is the single on-path child AND newest -> clean rewind.
# ---------------------------------------------------------------------------
echo "=== Case 2: genuine rewind ==="
WORK2=$(mktemp -d /tmp/safe-rewind-test-rw.XXXXXX)
HOME2=$(mktemp -d /tmp/safe-rewind-home-rw.XXXXXX)
mkdir -p "$HOME2/.claude"
FIX2="$WORK2/input.jsonl"

# Linear preamble: u1 -> a1 -> u2(=P). Then P forks into old/new branches.
{
  echo '{"type":"user","uuid":"u1","parentUuid":null,"sessionId":"orig","timestamp":"2026-05-27T10:00:00.000Z","message":{"role":"user","content":"hello"}}'
  echo '{"type":"assistant","uuid":"a1","parentUuid":"u1","sessionId":"orig","timestamp":"2026-05-27T10:00:01.000Z","message":{"role":"assistant","content":"hi"}}'
  echo '{"type":"user","uuid":"P","parentUuid":"a1","sessionId":"orig","timestamp":"2026-05-27T10:00:02.000Z","message":{"role":"user","content":"original prompt"}}'
  # --- abandoned (older) branch: starts at 10:00:03 ---
  echo '{"type":"assistant","uuid":"a-old","parentUuid":"P","sessionId":"orig","timestamp":"2026-05-27T10:00:03.000Z","message":{"role":"assistant","content":"ABANDONED reply"}}'
  echo '{"type":"user","uuid":"a-old2","parentUuid":"a-old","sessionId":"orig","timestamp":"2026-05-27T10:00:04.000Z","message":{"role":"user","content":"abandoned follow-up"}}'
  # --- active (newer) branch: starts at 10:00:10, extends to file tail ---
  echo '{"type":"assistant","uuid":"a-new","parentUuid":"P","sessionId":"orig","timestamp":"2026-05-27T10:00:10.000Z","message":{"role":"assistant","content":"ACTIVE reply"}}'
  echo '{"type":"user","uuid":"a-new2","parentUuid":"a-new","sessionId":"orig","timestamp":"2026-05-27T10:00:11.000Z","message":{"role":"user","content":"active follow-up"}}'
  echo '{"type":"assistant","uuid":"a-new3","parentUuid":"a-new2","sessionId":"orig","timestamp":"2026-05-27T10:00:12.000Z","message":{"role":"assistant","content":"active tail"}}'
} > "$FIX2"

BEFORE_SUM2=$(shasum "$FIX2" | awk '{print $1}')

run_hook "$FIX2" "rw-test" "$HOME2" 2>"$WORK2/stderr.txt"
RC2=$?

N2=$(count_snapshots "$WORK2" "input.jsonl")
AFTER_SUM2=$(shasum "$FIX2" | awk '{print $1}')

[[ "$RC2" -eq 0 ]] && pass "case2: hook exited 0" || fail "case2: hook exit code $RC2 (expected 0)"
[[ "$N2" -eq 1 ]] && pass "case2: exactly one snapshot created" || fail "case2: $N2 snapshot(s) created (expected 1)"
[[ "$BEFORE_SUM2" == "$AFTER_SUM2" ]] && pass "case2: original fixture unchanged" \
                                       || fail "case2: original fixture was modified"

# Locate the single snapshot for content assertions.
SNAP=""
for f in "$WORK2"/*.jsonl; do
  [[ "$(basename "$f")" == "input.jsonl" ]] && continue
  SNAP="$f"
done

if [[ -n "$SNAP" && -f "$SNAP" ]]; then
  if grep -q -F '"uuid":"a-old"' "$SNAP"; then
    pass "case2: snapshot contains abandoned child uuid (a-old)"
  else
    fail "case2: snapshot missing abandoned child uuid (a-old)"
  fi
  if grep -q -F '"uuid":"a-new"' "$SNAP"; then
    fail "case2: snapshot still contains active child uuid (a-new)"
  else
    pass "case2: snapshot excludes active child uuid (a-new)"
  fi

  # Last data row must chain cleanly to root via parentUuid.
  CHAIN_OK=$(jq -rs '
    def walk($leaf; $par):
      [ {cur:$leaf, n:0}
        | until( (.cur==null) or (.n > 100000) ;
            { cur: ($par[.cur]), n:(.n+1) } )
        | .cur ];
    ([.[] | select(.uuid|type=="string")]) as $rows
    | ($rows | map({key:.uuid, value:.parentUuid}) | from_entries) as $par
    | ($rows | last | .uuid) as $leaf
    # every parentUuid referenced on the path to root must resolve to a present
    # uuid (or null at root); walk returns the final cur which must be null.
    | (walk($leaf; $par) | last) as $end
    | if $end==null then "ok" else "broken" end
  ' "$SNAP" 2>/dev/null)
  [[ "$CHAIN_OK" == "ok" ]] && pass "case2: snapshot tail chains cleanly to root" \
                             || fail "case2: snapshot tail chain broken ($CHAIN_OK)"
else
  fail "case2: could not locate snapshot file for content checks"
fi

echo ""
if [[ "$FAILED" -ne 0 ]]; then
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: PASS"
exit 0
