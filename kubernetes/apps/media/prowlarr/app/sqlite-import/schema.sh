#!/bin/bash
# Step 2: this Prowlarr version creates its own tables, with a throwaway config directory.
set -euo pipefail
[ "$(cat /work/state)" = import ] || exit 0

mkdir -p /work/scratch
# Its log holds the connection string, so it goes nowhere.
/app/prowlarr/bin/Prowlarr -nobrowser -data=/work/scratch >/dev/null 2>&1 &
pid=$!

for i in $(seq 150); do
  if curl -sf -m 5 -o /dev/null http://127.0.0.1:9696/ping; then
    echo "schema ready after $i tries"
    kill -TERM "$pid"
    wait "$pid" || true
    rm -rf /work/scratch
    exit 0
  fi
  kill -0 "$pid" 2>/dev/null || break
  sleep 1
done
echo "STOP: Prowlarr did not create its schema" >&2
exit 1
