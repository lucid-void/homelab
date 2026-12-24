#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FILE_PATH=$(python3 -c "
import json, sys
try:
    print(json.load(sys.stdin).get('tool_input', {}).get('file_path', ''))
except Exception:
    print('')
" 2>/dev/null || true)

[[ -z "$FILE_PATH" ]] && exit 0

"$REPO/.agents/scripts/validate-manifests.sh" "$FILE_PATH" >&2 || {
  echo "kubeconform FAILED: $FILE_PATH" >&2
  exit 2
}
