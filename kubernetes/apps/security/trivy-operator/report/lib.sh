#!/bin/bash

GOTIFY_URL="http://gotify.monitoring.svc.cluster.local"
KEV_URL="https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json"
KEV_MIRROR_URL="https://raw.githubusercontent.com/cisagov/kev-data/develop/known_exploited_vulnerabilities.json"
SCRIPT_DIR="${SCRIPT_DIR:-/scripts}"

# send TITLE PRIORITY < message
send() {
  jq -Rs --arg title "$1" --argjson priority "$2" \
    '{title: $title, message: ., priority: $priority}' \
    | curl -sf --max-time 30 -o /dev/null -X POST "${GOTIFY_URL}/message" \
        -H @<(printf 'X-Gotify-Key: %s' "${GOTIFY_TOKEN}") \
        -H "Content-Type: application/json" \
        --data-binary @-
}

download() {
  curl -fsSL --proto '=https' --retry 2 --retry-delay 10 --connect-timeout 10 --max-time 60 -o "$1" "$2"
}

# fetch_kev FILE: uses CISA's own GitHub mirror only when the download fails. An empty or
# invalid catalog is a failure and is never replaced by the mirror.
fetch_kev() {
  if ! download "$1" "$KEV_URL"; then
    echo "The catalog could not be downloaded from cisa.gov, trying CISA's GitHub mirror."
    download "$1" "$KEV_MIRROR_URL" || return 1
  fi
  jq -e '[.vulnerabilities[].cveID | select(test("^CVE-[0-9]+-[0-9]+$"))] | length > 0' "$1" >/dev/null
}

# fetch_reports FILE: fails when the API call fails or no report holds a vulnerability list.
fetch_reports() {
  kubectl get vulnerabilityreports --all-namespaces -o json > "$1" || return 1
  jq -e 'any(.items[]; .report.vulnerabilities | type == "array")' "$1" >/dev/null
}

# check_accepted FILE: every entry needs a CVE id, a namespace, an image without tag, and a reason.
check_accepted() {
  jq -e 'type == "array" and all(.[];
    (.cve | type == "string" and test("^CVE-[0-9]+-[0-9]+$"))
    and ([.namespace, .image, .reason] | all(type == "string" and test("\\S"))))' "$1" >/dev/null
}

# summarize REPORTS KEV ACCEPTED: one JSON object per VulnerabilityReport, with its
# exploited vulnerabilities that are not accepted.
summarize() {
  jq -c --slurpfile kev "$2" --slurpfile accepted "$3" '
    (reduce $kev[0].vulnerabilities[] as $v ({}; .[$v.cveID] = true)) as $exploited
    | (reduce $accepted[0][] as $a ({}; .["\($a.namespace)|\($a.image)|\($a.cve)"] = true)) as $ok
    | .items[]
    | .metadata.namespace as $ns
    | ((.report.registry.server // "" | sub("^index\\."; "")) as $server
       | [$server, .report.artifact.repository // "unknown"] | map(select(. != "")) | join("/")) as $image
    | {
        namespace: $ns,
        workload: (.metadata.ownerReferences[0].name // .metadata.name),
        image: $image,
        tag: (.report.artifact.tag // .report.artifact.digest // "unknown"),
        critical: (.report.summary.criticalCount // 0),
        high: (.report.summary.highCount // 0),
        fixable: ([.report.vulnerabilities[]? | select(.severity == "CRITICAL" and (.fixedVersion // "") != "")] | length),
        exploited: [
          .report.vulnerabilities[]?
          | select($exploited[.vulnerabilityID] and ($ok["\($ns)|\($image)|\(.vulnerabilityID)"] | not))
          | {
              key: "\($ns)|\($image)|\(.vulnerabilityID)",
              cve: .vulnerabilityID,
              package: .resource,
              installed: .installedVersion,
              fixed: (if (.fixedVersion // "") == "" then "no fix yet" else .fixedVersion end)
            }
        ]
      }
  ' "$1"
}
