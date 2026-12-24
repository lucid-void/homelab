#!/usr/bin/env bash
set -euo pipefail
set +x

cd "$(git rev-parse --show-toplevel)"
cert=kubernetes/flux/pub-cert.pem
idp=kubernetes/apps/keycloak/clients/app/kavita-client-sealed.yml
app=kubernetes/apps/media/kavita/app/oidc-sealed.yml

[ "$(grep -c '^    secret: ' "$idp")" = 1 ] && [ "$(grep -c '^    OIDC_CLIENT_SECRET: ' "$app")" = 1 ] \
  || { echo "expected one client secret line in $idp and in $app, nothing written" >&2; exit 1; }

seal() {
  mise exec -- kubeseal --raw --cert "$cert" --namespace "$1" --name "$2" --from-file=/dev/stdin
}

value=$(openssl rand -hex 32)
[ "${#value}" = 64 ] || { echo "openssl gave no value, nothing written" >&2; exit 1; }
idp_sealed=$(printf '%s' "$value" | seal keycloak kavita-client-secret)
app_sealed=$(printf '%s' "$value" | seal media kavita-oidc-secret)
unset value
for s in "$idp_sealed" "$app_sealed"; do
  [[ "$s" =~ ^Ag[A-Za-z0-9+/=]+$ ]] || { echo "kubeseal gave no sealed value, nothing written" >&2; exit 1; }
done

sed -i "s|^    secret: .*|    secret: $idp_sealed|" "$idp"
sed -i "s|^    OIDC_CLIENT_SECRET: .*|    OIDC_CLIENT_SECRET: $app_sealed|" "$app"
echo "Wrote the same new client secret to $idp and $app. Commit both together." >&2
