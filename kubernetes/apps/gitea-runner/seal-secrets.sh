#!/usr/bin/env bash
# Seals a runner registration token. Run from the repo root:
#   seal-secrets.sh            -> runner/app/gitea-runner-sealed.yml
#                                 token from lucid-void/homelab
#   seal-secrets.sh runner-nix -> runner-nix/app/gitea-runner-nix-sealed.yml
#                                 token from lucid-void/nixos-dotfiles
# Prompts (input hidden) for the token: Gitea -> <repo> -> Settings -> Actions
# -> Runners -> Create new runner (a repository-level token, so each runner
# serves its own repo only).
# Plaintext lives only in a mktemp dir that is shredded on exit.
# See design/decisions/gitea-actions.md.
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
cert=kubernetes/flux/pub-cert.pem

case "${1:-runner}" in
  runner)     name=gitea-runner-secret     repo=lucid-void/homelab
              out=kubernetes/apps/gitea-runner/runner/app/gitea-runner-sealed.yml ;;
  runner-nix) name=gitea-runner-nix-secret repo=lucid-void/nixos-dotfiles
              out=kubernetes/apps/gitea-runner/runner-nix/app/gitea-runner-nix-sealed.yml ;;
  *) echo "usage: $0 [runner|runner-nix]" >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'find "$work" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$work"' EXIT
chmod 700 "$work"

read -rsp "Runner registration token ($repo Settings -> Actions -> Runners): " v; echo >&2
[ -n "$v" ] || { echo "empty token" >&2; exit 1; }
printf '%s' "$v" > "$work/token"; unset v

mise exec -- kubectl create secret generic "$name" --namespace gitea-runner --dry-run=client -o yaml \
  --from-file=GITEA_RUNNER_REGISTRATION_TOKEN="$work/token" \
  | mise exec -- kubeseal --cert "$cert" --format yaml > "$out"
echo "Wrote $out. Commit it." >&2
