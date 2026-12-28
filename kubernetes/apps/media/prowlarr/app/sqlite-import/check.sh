#!/bin/bash
# Step 1 of the one-time SQLite import (design/decisions/media-stack.md, "Prowlarr on Postgres").
# No braces around variables in these scripts: Flux would substitute them.
set -euo pipefail

# Keep every query a plain assignment. Inside [ ] a failed psql does not stop the script, and an
# unreachable Postgres would then look like one that still needs the import.
marker=$(psql -XAtc "SELECT to_regclass('homelab.sqlite_import') IS NOT NULL")
tables=$(psql -XAtc "SELECT to_regclass('public.\"Indexers\"') IS NOT NULL")
done_id=""
indexers=0
if [ "$marker" = t ]; then
  done_id=$(psql -XAtc "SELECT id FROM homelab.sqlite_import ORDER BY imported_at DESC LIMIT 1")
fi
if [ "$tables" = t ]; then
  indexers=$(psql -XAtc 'SELECT count(*) FROM "Indexers"')
fi

if [ "$done_id" = "$IMPORT_ID" ]; then
  echo "import $IMPORT_ID is already in Postgres, nothing to do"
  echo done > /work/state
  exit 0
fi

# Indexers without our marker were not put there by this import: never truncate them.
if [ -z "$done_id" ] && [ "$indexers" != 0 ]; then
  echo "STOP: Postgres holds $indexers indexers but no import marker" >&2
  exit 1
fi

echo "import $IMPORT_ID is needed"
echo import > /work/state
