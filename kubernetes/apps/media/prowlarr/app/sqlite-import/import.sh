#!/bin/bash
# Step 4: load it. One transaction: any mismatch leaves Postgres as it was and the pod in Init.
set -euo pipefail
[ "$(cat /work/state)" = import ] || exit 0

# terse and no context: psql would otherwise print the row that failed.
psql -X -q -v ON_ERROR_STOP=1 -v VERBOSITY=terse -v SHOW_CONTEXT=never \
  -v import_id="$IMPORT_ID" -o /dev/null -f /work/load.sql
# Only now: after a failure the kubelet retries this step alone and needs the file again.
rm -f /work/load.sql
echo "import $IMPORT_ID committed, row counts match"
