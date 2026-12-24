#!/usr/bin/env bash
#
#
set -euo pipefail

out="${1:?usage: kube-linter-run.sh <output.json>}"
cfg=".github/kube-linter-config.yaml"
err="$(mktemp)"

targets=$( { grep -rlE '^kind: (Deployment|StatefulSet|DaemonSet|Job|CronJob|Pod)$' \
               kubernetes/ --include='*.yml' --include='*.yaml' || true; } \
           | xargs -r -n1 dirname | sort -u )

if [ -z "$targets" ]; then
  echo "::error::kube-linter found no workload manifests under kubernetes/ — discovery is broken and the gate would be vacuous."
  exit 1
fi

echo "Linting $(printf '%s\n' "$targets" | wc -l) director(ies):"
printf '%s\n' "$targets" | sed 's/^/  /'

set +e
printf '%s\n' "$targets" | xargs kube-linter lint --config "$cfg" --format json >"$out" 2>"$err"
rc=$?
set -e

if ! jq -e 'has("Reports")' "$out" >/dev/null 2>&1; then
  echo "::error::kube-linter produced no parseable report (exit ${rc}) — tooling/config failure, not a clean scan."
  echo "--- stderr ---"; cat "$err"
  echo "--- stdout (first 20 lines) ---"; head -20 "$out"
  exit 1
fi

cat "$err" >&2 || true
echo "kube-linter reported $(jq '.Reports | length' "$out") finding(s)."
