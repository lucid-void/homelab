#!/usr/bin/env bash
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
cert=kubernetes/flux/pub-cert.pem
out=kubernetes/flux/config/gitea-deploy-key-sealed.yml
flux_host='[gitea-ssh.gitea.svc.cluster.local]:2222'
gateway_vip=172.16.20.50

work=$(mktemp -d)
trap 'find "$work" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$work"' EXIT
chmod 700 "$work"

ssh-keygen -q -t ed25519 -N '' -C flux-gitea-deploy-key -f "$work/identity"
ssh-keyscan -T 10 -p 22 "$gateway_vip" 2>/dev/null \
  | awk -v h="$flux_host" '!/^#/ && NF>=3 {print h, $2, $3}' > "$work/known_hosts"
[ -s "$work/known_hosts" ] || { echo "ssh-keyscan of $gateway_vip:22 returned no host keys" >&2; exit 1; }

mise exec -- kubectl create secret generic gitea-deploy-key --namespace flux-system --dry-run=client -o yaml \
  --from-file=identity="$work/identity" \
  --from-file=identity.pub="$work/identity.pub" \
  --from-file=known_hosts="$work/known_hosts" \
  | mise exec -- kubeseal --cert "$cert" --format yaml > "$out"

echo "Wrote $out. Add this public key in Gitea as a read-only deploy key:" >&2
cat "$work/identity.pub"
