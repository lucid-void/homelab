#!/bin/bash
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

fail() { echo "    assertion failed: $*" >&2; exit 1; }
eq() { [[ "$1" == "$2" ]] || fail "expected [$2], got [$1]"; }
contains() { [[ "$1" == *"$2"* ]] || fail "expected to contain [$2], got [$1]"; }
lacks() { [[ "$1" != *"$2"* ]] || fail "expected NOT to contain [$2], got [$1]"; }

setup() {
  mkdir -p "$T/bin" "$T/scripts" "$T/sent"
  cp "$HERE"/../report/*.sh "$T/scripts/"
  echo '[]' > "$T/scripts/accepted-risks.json"
  echo '{"vulnerabilities":[{"cveID":"CVE-2020-0001"},{"cveID":"CVE-2020-0002"}]}' > "$T/kev.json"
  echo '{"data":{}}' > "$T/configmap.json"
  echo '{"items":[]}' > "$T/configauditreports.json"
  echo '{"items":[]}' > "$T/exposedsecretreports.json"
  reports "$(report app web foo/web 1 "$(vuln CVE-2020-0001 MEDIUM 1.1)" "$(vuln CVE-2020-9999 CRITICAL 2.0)")"

  cat > "$T/bin/curl" <<'SH'
#!/bin/bash
for arg; do
  if [[ "$prev" == -o ]]; then out="$arg"; fi
  prev="$arg"
done
if [[ "$*" == *known_exploited_vulnerabilities* ]]; then
  [[ ! -e "$T/kev-down" ]] || exit 22
  [[ ! -e "$T/cisa-down" || "$*" != *www.cisa.gov* ]] || exit 28
  [[ "$*" != *kev-data* ]] || touch "$T/mirror-used"
  cp "$T/kev.json" "$out"
else
  [[ ! -e "$T/gotify-down" ]] || exit 22
  n=$(ls "$T/sent" | wc -l)
  cat > "$T/sent/$n.json"
fi
SH
  cat > "$T/bin/kubectl" <<'SH'
#!/bin/bash
case "$1 $2" in
  "get configmap") cat "$T/configmap.json" ;;
  "patch configmap")
    [[ ! -e "$T/patch-down" ]] || exit 1
    for arg; do [[ "$prev" == --patch-file ]] && cp "$arg" "$T/configmap.json"; prev="$arg"; done ;;
  "get "*) [[ ! -e "$T/$2-down" ]] || exit 1; cat "$T/$2.json" ;;
esac
SH
  chmod +x "$T/bin/"*
}

vuln() {
  jq -nc --arg id "$1" --arg sev "$2" --arg fixed "$3" --arg pkg "${4:-libfoo}" \
    '{vulnerabilityID: $id, severity: $sev, fixedVersion: $fixed, installedVersion: "1.0", resource: $pkg}'
}

report() {
  local ns=$1 name=$2 repo=$3 tag=$4; shift 4
  printf '%s\n' "$@" | jq -sc --arg ns "$ns" --arg name "$name" --arg repo "$repo" --arg tag "$tag" '{
    metadata: {namespace: $ns, name: $name, ownerReferences: [{name: $name}]},
    report: {
      registry: {server: "index.docker.io"}, artifact: {repository: $repo, tag: $tag},
      summary: {criticalCount: (map(select(.severity == "CRITICAL")) | length), highCount: (map(select(.severity == "HIGH")) | length)},
      vulnerabilities: .}}'
}

reports() { printf '%s\n' "$@" | jq -sc '{items: .}' > "$T/vulnerabilityreports.json"; }
run() { T="$T" SCRIPT_DIR="$T/scripts" GOTIFY_TOKEN=test PATH="$T/bin:$PATH" bash "$T/scripts/$1" > "$T/log" 2>&1; }
check() { run exploited-cve-check.sh; }
sent() { ls "$T/sent" | wc -l | tr -d ' '; }
field() { jq -r ".$2" "$T/sent/$1.json"; }
reported() { jq -r '.data["reported.json"] // "{}"' "$T/configmap.json"; }
is_failure_alert() {
  eq "$(sent)" 1
  eq "$(field 0 title)" "Exploited CVE check failed"
  eq "$(field 0 priority)" 8
}

test_new_match_is_sent_and_remembered() {
  check || fail "$(cat "$T/log")"
  eq "$(sent)" 1
  eq "$(field 0 priority)" 8
  contains "$(field 0 message)" "app | docker.io/foo/web:1"
  contains "$(field 0 message)" "CVE-2020-0001"
  contains "$(field 0 message)" "libfoo: installed 1.0, fixed 1.1"
  lacks "$(field 0 message)" "CVE-2020-9999"
  eq "$(reported | jq -r 'keys[]')" "app|docker.io/foo/web|CVE-2020-0001"
}

test_known_match_is_not_sent_again() {
  check; check || fail "$(cat "$T/log")"
  eq "$(sent)" 1
}

test_known_match_with_a_new_tag_is_not_sent_again() {
  check
  reports "$(report app web foo/web 2 "$(vuln CVE-2020-0001 MEDIUM 1.1)")"
  check; eq "$(sent)" 1
}

test_only_the_new_match_is_sent() {
  check
  reports "$(report app web foo/web 1 "$(vuln CVE-2020-0001 MEDIUM 1.1)" "$(vuln CVE-2020-0002 HIGH "")")"
  check; eq "$(sent)" 2
  contains "$(field 1 message)" "CVE-2020-0002"
  contains "$(field 1 message)" "no fix yet"
  lacks "$(field 1 message)" "CVE-2020-0001"
}

test_memory_expires_only_after_30_days_unseen() {
  reports "$(report app web foo/web 1 "$(vuln CVE-2020-9999 HIGH "")")"
  local recent; recent=$(jq -nr 'now - 5 * 86400 | strftime("%Y-%m-%d")')
  jq -n --arg r "$recent" '{data: {"reported.json": ({old: "2020-01-01", recent: $r} | tojson)}}' > "$T/configmap.json"
  check || fail "$(cat "$T/log")"
  eq "$(sent)" 0
  eq "$(reported | jq -r 'keys[]')" recent
}

test_accepted_match_is_not_sent() {
  echo '[{"cve":"CVE-2020-0001","namespace":"app","image":"docker.io/foo/web","reason":"not used"}]' > "$T/scripts/accepted-risks.json"
  check || fail "$(cat "$T/log")"
  eq "$(sent)" 0
}

test_acceptance_is_limited_to_its_namespace() {
  echo '[{"cve":"CVE-2020-0001","namespace":"other","image":"docker.io/foo/web","reason":"not used"}]' > "$T/scripts/accepted-risks.json"
  check; eq "$(sent)" 1
}

test_accepted_without_reason_fails() {
  echo '[{"cve":"CVE-2020-0001","namespace":"app","image":"docker.io/foo/web","reason":" "}]' > "$T/scripts/accepted-risks.json"
  check && fail "exit 0"; is_failure_alert
}

test_failed_download_fails() { touch "$T/kev-down"; check && fail "exit 0"; is_failure_alert; }
test_mirror_is_used_when_cisa_is_down() {
  touch "$T/cisa-down"; check || fail "$(cat "$T/log")"
  eq "$(sent)" 1
  contains "$(field 0 message)" "CVE-2020-0001"
}
test_empty_catalog_is_not_replaced_by_the_mirror() {
  echo '{"vulnerabilities":[]}' > "$T/kev.json"; check && fail "exit 0"; is_failure_alert
  [[ ! -e "$T/mirror-used" ]] || fail "mirror used"
}
test_empty_catalog_fails() { echo '{"vulnerabilities":[]}' > "$T/kev.json"; check && fail "exit 0"; is_failure_alert; }
test_empty_download_fails() { : > "$T/kev.json"; check && fail "exit 0"; is_failure_alert; }
test_html_download_fails() { echo '<html>' > "$T/kev.json"; check && fail "exit 0"; is_failure_alert; }
test_no_reports_fails() { echo '{"items":[]}' > "$T/vulnerabilityreports.json"; check && fail "exit 0"; is_failure_alert; }
test_unreadable_reports_fails() { touch "$T/vulnerabilityreports-down"; check && fail "exit 0"; is_failure_alert; }
test_unwritable_memory_fails() { touch "$T/patch-down"; check && fail "exit 0"; is_failure_alert; }
test_unexpected_error_fails() { echo '{"items":[{"report":{"vulnerabilities":[]}},3]}' > "$T/vulnerabilityreports.json"; check && fail "exit 0"; is_failure_alert; }

test_rejected_message_is_retried_next_run() {
  touch "$T/gotify-down"; check && fail "exit 0"
  eq "$(reported)" "{}"
  rm "$T/gotify-down"; check; eq "$(sent)" 1
}

test_many_matches_are_all_sent_in_batches() {
  local all=() i
  for i in $(seq 25); do all+=("$(report app "web$i" "foo/web$i" 1 "$(vuln CVE-2020-0001 HIGH "")")"); done
  reports "${all[@]}"
  check || fail "$(cat "$T/log")"
  eq "$(sent)" 2
  eq "$(reported | jq length)" 25
  check; eq "$(sent)" 2
}

test_weekly_ranks_exploited_then_fixable_critical() {
  reports \
    "$(report app rest foo/a 1 "$(vuln CVE-2020-9001 CRITICAL "")" "$(vuln CVE-2020-9002 CRITICAL "")")" \
    "$(report app fixable foo/b 1 "$(vuln CVE-2020-9003 CRITICAL 2.0)")" \
    "$(report app exploited foo/c 1 "$(vuln CVE-2020-0001 MEDIUM "")")" \
    "$(report app clean foo/d 1 "$(vuln CVE-2020-9004 LOW "")")"
  run report.sh || fail "$(cat "$T/log")"
  eq "$(field 0 message | grep '^app' | cut -d' ' -f3 | xargs)" "exploited fixable rest"
  eq "$(field 0 priority)" 8
}

test_weekly_accepted_match_is_not_ranked_as_exploited() {
  echo '[{"cve":"CVE-2020-0001","namespace":"app","image":"docker.io/foo/web","reason":"not used"}]' > "$T/scripts/accepted-risks.json"
  run report.sh; contains "$(field 0 message)" "app | web | 0 | 1 | 1 | 0"
  eq "$(field 0 priority)" 7
}

test_weekly_failed_download_is_reported() {
  touch "$T/kev-down"
  run report.sh || fail "$(cat "$T/log")"
  contains "$(field 0 message)" "WARNING: The CISA KEV catalog could not be read"
  contains "$(field 0 message)" "app | web"
  eq "$(field 0 priority)" 8
}

test_weekly_unreadable_reports_are_not_an_all_clear() {
  touch "$T/vulnerabilityreports-down" "$T/exposedsecretreports-down"
  run report.sh; eq "$(sent)" 1
  contains "$(field 0 message)" "No Trivy vulnerability report could be read."
  contains "$(field 0 message)" "The exposed secret reports could not be read."
}

test_weekly_long_vulnerability_list_keeps_exposed_secrets() {
  local all=() i
  for i in $(seq 25); do all+=("$(report app "web$i" "foo/web$i" 1 "$(vuln CVE-2020-9001 HIGH "")")"); done
  reports "${all[@]}"
  printf '%s\n' "$(report app leaky foo/web 1 "$(vuln x HIGH "")")" | jq -sc '{items: .}' > "$T/exposedsecretreports.json"
  run report.sh
  contains "$(field 0 message)" "... and 5 more"
  contains "$(field 0 message)" "app | leaky | 0 | 1"
}

test_weekly_nothing_found_sends_nothing() {
  reports "$(report app web foo/web 1 "$(vuln CVE-2020-9004 LOW "")")"
  run report.sh || fail "$(cat "$T/log")"
  eq "$(sent)" 0
}

failed=0
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  if ( T=$(mktemp -d); export T; trap 'rm -rf "$T"' EXIT; setup; "$t" ); then
    echo "ok   $t"
  else
    echo "FAIL $t"; failed=1
  fi
done
exit "$failed"
