#!/usr/bin/env bash
# Creates kubernetes/apps/renovate/renovate/app/renovate-sealed.yml. Run from the
# repo root. Prompts (input hidden) for:
#   RENOVATE_TOKEN    - Gitea token of the `renovate` user (repository + issue
#                       read/write, user + organization read, repository access All)
#   GITHUB_COM_TOKEN  - GitHub fine-grained PAT, public repositories read-only,
#                       no permissions (changelog and release lookups only)
# Plaintext lives only in a mktemp dir that is shredded on exit; nothing is echoed.
# See design/decisions/renovate.md.
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
cert=kubernetes/flux/pub-cert.pem
out=kubernetes/apps/renovate/renovate/app/renovate-sealed.yml

work=$(mktemp -d)
trap 'find "$work" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$work"' EXIT
chmod 700 "$work"

ask() { # ask VAR "prompt"
  local v
  read -rsp "$2: " v; echo >&2
  [ -n "$v" ] || { echo "empty value for $1" >&2; exit 1; }
  printf '%s' "$v" > "$work/$1"
}

ask RENOVATE_TOKEN   "Gitea token of the 'renovate' user"
ask GITHUB_COM_TOKEN "GitHub lookup PAT (public repos, read-only)"

mise exec -- kubectl create secret generic renovate-secret --namespace renovate --dry-run=client -o yaml \
  --from-file=RENOVATE_TOKEN="$work/RENOVATE_TOKEN" \
  --from-file=GITHUB_COM_TOKEN="$work/GITHUB_COM_TOKEN" \
  | mise exec -- kubeseal --cert "$cert" --format yaml > "$out"
echo "Wrote $out. Commit it." >&2
