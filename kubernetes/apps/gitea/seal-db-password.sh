#!/usr/bin/env bash
set -euo pipefail
set +x

cd "$(git rev-parse --show-toplevel)"
cert=kubernetes/flux/pub-cert.pem
out=kubernetes/apps/gitea/database/app/role-sealed.yml

grep -q 'name: gitea-role-secret' kubernetes/apps/gitea/gitea/app/helmrelease.yml \
  && grep -q 'name: gitea-role-secret' kubernetes/apps/gitea/backup/app/cronjob.yml \
  && grep -q 'cnpg.io/reload: "true"' "$out" \
  || { echo "this checkout does not read the password from gitea-role-secret yet, nothing written" >&2; exit 1; }
[ "$(grep -c '^    password: ' "$out")" = 1 ] \
  || { echo "$out does not have exactly one password line, nothing written" >&2; exit 1; }

sealed=$(openssl rand -hex 32 | tr -d '\n' \
  | mise exec -- kubeseal --raw --cert "$cert" --namespace postgres --name gitea-role-secret --from-file=/dev/stdin)
[[ "$sealed" =~ ^Ag[A-Za-z0-9+/=]+$ ]] || { echo "kubeseal gave no sealed value, nothing written" >&2; exit 1; }

sed -i "s|^    password: .*|    password: $sealed|" "$out"
echo "Wrote a new password to $out. Commit it." >&2
