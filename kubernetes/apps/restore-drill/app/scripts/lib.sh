#!/usr/bin/env bash

check_subset() {
  local week=$((10#$1))
  echo "$(( (week - 1) % 52 + 1 ))/52"
}

snapshot_fresh() {
  local taken
  taken=$(jq -rn --arg t "$1" '$t | sub("\\.[0-9]+"; "") | fromdateiso8601' 2>/dev/null) || return 1
  [[ "$taken" =~ ^[0-9]+$ ]] || return 1
  (( $2 - taken < 48 * 3600 ))
}

marker_is_today() {
  [[ -f "$1" ]] && grep -qx "DRILL_DATE=$2" "$1"
}

floor() {
  local label=$1 actual=$2 minimum=$3
  if [[ "$actual" =~ ^[0-9]+$ ]] && (( actual >= minimum )); then
    return 0
  fi
  echo "$${label}: $${actual:-nothing} is below the floor of $${minimum}"
  return 1
}

pick_sample() {
  local count=$1 max_bytes=$2
  jq -r 'select(.struct_type == "node" and .type == "file")
         | select(.path | test("^/library/(upload|library)/.+/"))
         | "\(.size)\t\(.path)"' \
    | shuf \
    | awk -F'\t' -v n="$count" -v max="$max_bytes" '
        picked >= n { next }   # never exit: that SIGPIPEs shuf and pipefail fails the drill
        total + $1 > max { next }
        { total += $1; picked++; print $2 }'
}

glob_escape() {
  sed 's/[][*?\\]/\\&/g'
}

version_older() {
  local image=$${1#v} data=$${2#v} i a b
  [[ -n "$data" ]] || return 1
  local -a iv dv
  IFS=. read -ra iv <<<"$image"
  IFS=. read -ra dv <<<"$data"
  for i in 0 1 2; do
    a=$${iv[i]:-0}; b=$${dv[i]:-0}
    a=$${a%%[!0-9]*}; b=$${b%%[!0-9]*}
    (( 10#$${a:-0} < 10#$${b:-0} )) && return 0
    (( 10#$${a:-0} > 10#$${b:-0} )) && return 1
  done
  return 1
}

# Keep dropping CONTEXT/DETAIL lines: on a failed COPY they quote restored rows, secrets included.
fail_body() {
  { grep -a -v -E '^(CONTEXT|DETAIL|HINT):|^pg_restore: detail:' "$1" 2>/dev/null || true; } \
    | tail -10 | jq -Rs . | sed -e 's/^"//' -e 's/"$//'
}

# The probe IP must be one the ISP does not block, or an unsealed pod looks sealed.
egress_open() {
  local probe=$${EGRESS_PROBE_IP:-8.8.8.8}
  if curl -sk -m 5 -o /dev/null "https://$probe/"; then
    echo "the internet (https://$probe)"
  fi
  if [[ -n "$${KUBERNETES_SERVICE_HOST:-}" ]] &&
     curl -sk -m 5 -o /dev/null "https://$KUBERNETES_SERVICE_HOST:$${KUBERNETES_SERVICE_PORT:-443}/"; then
    echo "the Kubernetes API ($KUBERNETES_SERVICE_HOST)"
  fi
  if getent hosts kubernetes.default.svc.cluster.local >/dev/null 2>&1; then
    echo "cluster DNS"
  fi
}

notify_gotify() {
  local ip=$1 title=$2 msg=$3 priority=$${4:-5}
  curl -sf -m 20 -X POST "http://$${ip}/message" \
    -H "Content-Type: application/json" \
    -H @<(printf 'X-Gotify-Key: %s' "$${GOTIFY_TOKEN:-}") \
    -d "{\"title\":\"$${title}\",\"message\":\"$${msg}\",\"priority\":$${priority}}" \
    >/dev/null || true
}
