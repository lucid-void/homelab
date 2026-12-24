#!/usr/bin/env bash
# Creates kubernetes/apps/gitea/gitea/app/admin-sealed.yml, the login of Gitea's local
# admin account. Prompts for the password (input hidden) and passes it only through
# pipes: never on disk, in a process argument, in shell history or on the terminal.
# The username must stay `void`: another name makes the chart create a second admin.
# See design/decisions/gitea.md.
set -euo pipefail
set +x

cd "$(git rev-parse --show-toplevel)"
out=kubernetes/apps/gitea/gitea/app/admin-sealed.yml

read -rsp "New password for Gitea admin 'void': " pw; echo >&2
read -rsp "Again: " again; echo >&2
[ "$pw" = "$again" ] || { echo "passwords differ, nothing written" >&2; exit 1; }
# Gitea refuses fewer than 8 characters, and the pod would then fail to start.
[ "${#pw}" -ge 16 ] || { echo "use at least 16 characters, nothing written" >&2; exit 1; }

sealed=$(printf '%s' "$pw" \
  | mise exec -- kubectl create secret generic gitea-admin-secret --namespace gitea \
      --dry-run=client -o yaml --from-literal=username=void --from-file=password=/dev/stdin \
  | mise exec -- kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml)
printf '%s\n' "$sealed" > "$out"
echo "Wrote $out. Commit it." >&2
