#!/bin/bash
set -euo pipefail

. "${SCRIPT_DIR:-/scripts}/lib.sh"

: "${GOTIFY_TOKEN:?not set}"

ROWS=20
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
warnings=""

warn() {
  echo "WARNING: $1"
  warnings+="WARNING: $1"$'\n'
}

# findings KIND: namespace, owner, Critical and High count of every report with such a finding.
findings() {
  kubectl get "$1" --all-namespaces -o json > "$WORK/$1.json" || return 1
  jq -r '
    .items[]
    | select((.report.summary.criticalCount // 0) > 0 or (.report.summary.highCount // 0) > 0)
    | [
        .metadata.namespace,
        (if .kind == "ConfigAuditReport" then .metadata.name else .metadata.ownerReferences[0].name // .metadata.name end),
        (.report.summary.criticalCount // 0),
        (.report.summary.highCount // 0)
      ]
    | @tsv
  ' "$WORK/$1.json"
}

# section TITLE HEADER SEPARATOR ROWS: a table of at most $ROWS rows.
section() {
  local count
  count=$(grep -c . <<< "$4" || true)
  [ "$count" -gt 0 ] || return 0
  printf '**%s** (%s)\n%s\n%s\n' "$1" "$count" "$2" "$3"
  head -n "$ROWS" <<< "$4" | sed 's/\t/ | /g'
  [ "$count" -le "$ROWS" ] || printf '... and %s more\n' "$(( count - ROWS ))"
  printf '\n'
}

if ! check_accepted "$SCRIPT_DIR/accepted-risks.json"; then
  warn "accepted-risks.json is invalid, so no risk is treated as accepted."
  echo '[]' > "$WORK/accepted.json"
else
  cp "$SCRIPT_DIR/accepted-risks.json" "$WORK/accepted.json"
fi

if ! fetch_kev "$WORK/kev.json"; then
  warn "The CISA KEV catalog could not be read, so exploited vulnerabilities are not marked."
  echo '{"vulnerabilities": []}' > "$WORK/kev.json"
fi

vulns=""
if fetch_reports "$WORK/reports.json"; then
  summarize "$WORK/reports.json" "$WORK/kev.json" "$WORK/accepted.json" > "$WORK/summary.json"
  vulns=$(jq -rs '
    map(. + {exploited: ([.exploited[].cve] | unique | length)})
    | map(select(.exploited > 0 or .critical > 0 or .high > 0))
    | sort_by(
        (if .exploited > 0 then 0 elif .fixable > 0 then 1 else 2 end),
        -.exploited, -.fixable, -.critical, -.high, .namespace, .workload
      )
    | .[] | [.namespace, .workload, .exploited, .fixable, .critical, .high] | @tsv
  ' "$WORK/summary.json")
else
  warn "No Trivy vulnerability report could be read."
fi
audits=$(findings configauditreports) || { audits=""; warn "The config audit reports could not be read."; }
secrets=$(findings exposedsecretreports) || { secrets=""; warn "The exposed secret reports could not be read."; }

total=$(printf '%s\n' "$vulns" "$audits" "$secrets" | grep -c . || true)
exploited=$(awk -F'\t' '$3 > 0' <<< "$vulns" | grep -c . || true)
critical=$({ cut -f5 <<< "$vulns"; cut -f3 <<< "$audits"; cut -f3 <<< "$secrets"; } | awk '$1 > 0' | grep -c . || true)
echo "Findings: $total, workloads with an exploited vulnerability: $exploited"

if [ "$total" -eq 0 ] && [ -z "$warnings" ]; then
  echo "Nothing to report, no Gotify message sent."
  exit 0
fi

priority=5
[ "$critical" -eq 0 ] || priority=7
if [ "$exploited" -gt 0 ] || [ -n "$warnings" ]; then
  priority=8
fi

{
  [ -z "$warnings" ] || printf '%s\n' "$warnings"
  section "Vulnerabilities" "Namespace | Workload | Exploited | Fixable Crit | Crit | High" "--- | --- | --- | --- | --- | ---" "$vulns"
  section "Config Audit" "Namespace | Resource | Crit | High" "--- | --- | --- | ---" "$audits"
  section "Exposed Secrets" "Namespace | Workload | Crit | High" "--- | --- | --- | ---" "$secrets"
} > "$WORK/message"

send "Security: ${total} findings, ${exploited} workloads with exploited vulnerabilities" "$priority" < "$WORK/message"
echo "Notification sent (priority ${priority})."
