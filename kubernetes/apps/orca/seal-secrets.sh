#!/usr/bin/env bash
# Creates the two Orca SealedSecrets. Run from anywhere in the repo:
#
#   kubernetes/apps/orca/seal-secrets.sh          # orca-secret: the `orca` Gitea user's token
#   kubernetes/apps/orca/seal-secrets.sh claude   # orca-claude-secret: Claude Code token
#
# `claude` takes the same token Hermes uses (owner decision): paste the value
# `claude setup-token` printed for Hermes, or a fresh one — a fresh one also
# needs `kubernetes/apps/hermes/seal-secrets.sh claude` so both pods match.
#
# Input is hidden; plaintext lives only in a mktemp dir that is shredded on
# exit. Writes into kubernetes/apps/orca/orca/app/. See design/decisions/orca.md.
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
cert=kubernetes/flux/pub-cert.pem
out=kubernetes/apps/orca/orca/app
seal() { mise exec -- kubeseal --cert "$cert" --format yaml; }

work=$(mktemp -d)
trap 'find "$work" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$work"' EXIT
chmod 700 "$work"

ask() { # ask VAR "prompt"
  local v
  read -rsp "$2: " v; echo >&2
  [ -n "$v" ] || { echo "empty value for $1" >&2; exit 1; }
  printf '%s' "$v" > "$work/$1"
}

if [ "${1:-}" = claude ]; then
  echo "Claude Code OAuth token (the one Hermes uses). Input is hidden." >&2
  ask token "Claude Code OAuth token"
  mise exec -- kubectl create secret generic orca-claude-secret --namespace orca --dry-run=client -o yaml \
    --from-file=token="$work/token" \
    | seal > "$out/orca-claude-sealed.yml"
  echo "Wrote $out/orca-claude-sealed.yml. Commit it." >&2
  exit 0
fi

echo "Token of the 'orca' Gitea user (repo read/write, issues/PRs write). Input is hidden." >&2
ask GITEA_TOKEN "Gitea token"
mise exec -- kubectl create secret generic orca-secret --namespace orca --dry-run=client -o yaml \
  --from-file=GITEA_TOKEN="$work/GITEA_TOKEN" \
  | seal > "$out/orca-sealed.yml"
echo "Wrote $out/orca-sealed.yml. Commit it." >&2
