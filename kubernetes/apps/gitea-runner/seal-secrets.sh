#!/usr/bin/env bash
# Creates kubernetes/apps/gitea-runner/runner/app/gitea-runner-sealed.yml. Run
# from the repo root. Prompts (input hidden) for the runner registration token:
# Gitea -> lucid-void/homelab -> Settings -> Actions -> Runners -> Create new
# runner (a repository-level token, so the runner serves this repo only).
# Plaintext lives only in a mktemp dir that is shredded on exit.
# See design/decisions/gitea-actions.md.
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
cert=kubernetes/flux/pub-cert.pem
out=kubernetes/apps/gitea-runner/runner/app/gitea-runner-sealed.yml

work=$(mktemp -d)
trap 'find "$work" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$work"' EXIT
chmod 700 "$work"

read -rsp "Runner registration token (repo Settings -> Actions -> Runners): " v; echo >&2
[ -n "$v" ] || { echo "empty token" >&2; exit 1; }
printf '%s' "$v" > "$work/token"; unset v

mise exec -- kubectl create secret generic gitea-runner-secret --namespace gitea-runner --dry-run=client -o yaml \
  --from-file=GITEA_RUNNER_REGISTRATION_TOKEN="$work/token" \
  | mise exec -- kubeseal --cert "$cert" --format yaml > "$out"
echo "Wrote $out. Commit it." >&2
