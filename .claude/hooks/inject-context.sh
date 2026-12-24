#!/usr/bin/env bash
#
#
#
#
#
# Every failure must print nothing and exit 0: exit 2 would block the tool call.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd)" || exit 0
[[ -n "$REPO" ]] || exit 0

INPUT="$(cat)" || exit 0

FILE_PATH=$(printf '%s' "$INPUT" | grep -o '"file_path"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/^[^:]*:[[:space:]]*"//; s/"$//')

[[ -z "$FILE_PATH" ]] && exit 0

DOCS="$("$REPO/.agents/scripts/route-context.sh" "$FILE_PATH" 2>/dev/null)" || exit 0
[[ -z "$DOCS" ]] && exit 0

SESSION_ID=$(printf '%s' "$INPUT" | grep -o '"session_id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/^[^:]*:[[:space:]]*"//; s/"$//')
SESSION_ID="${SESSION_ID//[^A-Za-z0-9_-]/}"

STATE_FILE=""
if [[ -n "$SESSION_ID" ]]; then
  STATE_DIR="${TMPDIR:-/tmp}/claude-inject-context-$(id -u 2>/dev/null || echo 0)"
  if mkdir -p "$STATE_DIR" 2>/dev/null; then
    chmod 700 "$STATE_DIR" 2>/dev/null
    STATE_FILE="$STATE_DIR/$SESSION_ID"
    { : >> "$STATE_FILE"; } 2>/dev/null || STATE_FILE=""
  fi
fi

already_named() {
  [[ -n "$STATE_FILE" ]] || return 1
  grep -qxF "$1" "$STATE_FILE" 2>/dev/null
}

NAMED=()
while IFS= read -r doc; do
  [[ -z "$doc" ]] && continue
  [[ -f "$REPO/$doc" ]] || continue
  already_named "$doc" && continue
  NAMED+=("$doc")
done <<< "$DOCS"

(( ${#NAMED[@]} == 0 )) && exit 0

PAYLOAD="$FILE_PATH is governed by the design doc(s) below. If you have not read one this session, read it before your next edit here — its Contents list first when it has one, then only the section you need:"
for doc in "${NAMED[@]}"; do
  PAYLOAD+=$'\n'"  $doc"
done

OUT=""
if command -v jq >/dev/null 2>&1; then
  OUT=$(jq -n --arg c "$PAYLOAD" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}' 2>/dev/null) || OUT=""
elif command -v python3 >/dev/null 2>&1; then
  OUT=$(PAYLOAD="$PAYLOAD" python3 -c 'import json,os,sys
sys.stdout.write(json.dumps({"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":os.environ["PAYLOAD"]}}))' 2>/dev/null) || OUT=""
fi

[[ -z "$OUT" ]] && exit 0

printf '%s\n' "$OUT"

if [[ -n "$STATE_FILE" ]]; then
  printf '%s\n' "${NAMED[@]}" >> "$STATE_FILE" 2>/dev/null
fi

exit 0