#!/usr/bin/env bash
# Exit 2 hands Claude a schema violation. A file that was not validated is reported as
# context with exit 0, so a missing tool does not fail every edit.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

command -v jq >/dev/null 2>&1 || {
  echo '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"SKIPPED: jq is not on the PATH, so the edited file was not validated."}}'
  exit 0
}
note() { jq -n --arg c "$1" '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$c}}'; }

FILE_PATH=$(jq -r '.tool_input.file_path // empty' 2>/dev/null) || {
  note "SKIPPED: the hook input could not be parsed, so the edited file was not validated."
  exit 0
}
[[ -z "$FILE_PATH" ]] && exit 0

OUT=$("$REPO/.agents/scripts/validate-manifests.sh" "$FILE_PATH" 2>&1)
RC=$?
if (( RC == 0 || RC == 3 )); then
  [[ -n "$OUT" ]] && note "$OUT"
  exit 0
fi
printf '%s\nkubeconform FAILED: %s\n' "$OUT" "$FILE_PATH" >&2
exit 2
