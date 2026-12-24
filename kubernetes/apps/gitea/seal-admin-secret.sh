#!/usr/bin/env bash
set -euo pipefail
set +x

cd "$(git rev-parse --show-toplevel)"
out=kubernetes/apps/gitea/gitea/app/admin-sealed.yml

read -rsp "New password for Gitea admin 'void': " pw; echo >&2
read -rsp "Again: " again; echo >&2
[ "$pw" = "$again" ] || { echo "passwords differ, nothing written" >&2; exit 1; }
[ "${#pw}" -ge 16 ] || { echo "use at least 16 characters, nothing written" >&2; exit 1; }

sealed=$(printf '%s' "$pw" \
  | mise exec -- kubectl create secret generic gitea-admin-secret --namespace gitea \
      --dry-run=client -o yaml --from-literal=username=void --from-file=password=/dev/stdin \
  | mise exec -- kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml)
printf '%s\n' "$sealed" > "$out"
echo "Wrote $out. Commit it." >&2
