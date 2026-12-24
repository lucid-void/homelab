#!/usr/bin/env bash
set -euo pipefail

GOTIFY_URL="http://gotify.monitoring.svc.cluster.local"
STATE_NS="monitoring"
STATE_CM="gotify-bootstrap-state"
SELF_SECRET="gotify-bootstrap-secret"

DRIFT=()

DUPES=()

SCRIPT_HASH="$(sha256sum "${BASH_SOURCE[0]}" | cut -c1-16)"
LAST_HASH="$(kubectl get configmap "$STATE_CM" -n "$STATE_NS" \
  -o jsonpath='{.data.scriptHash}' 2>/dev/null || true)"

if [ -z "$LAST_HASH" ]; then
  RUN_KIND="initial"
elif [ "$LAST_HASH" != "$SCRIPT_HASH" ]; then
  RUN_KIND="changed"
else
  RUN_KIND="steady"
fi
echo "Run kind: ${RUN_KIND} (script ${SCRIPT_HASH}, last seen ${LAST_HASH:-none})"

echo "Waiting for Gotify..."
until curl -sf "${GOTIFY_URL}/health" >/dev/null 2>&1; do sleep 5; done
echo "Gotify is ready."

if ! curl -sf -u "admin:${GOTIFY_ADMIN_PASS}" "${GOTIFY_URL}/current/user" >/dev/null; then
  echo "FATAL: admin auth to Gotify failed — gotify-admin-secret does not match the Gotify admin password" >&2
  exit 1
fi
echo "Admin auth OK."

upsert_secret() {
  local ns="$1" name="$2" key="$3" value="$4"
  kubectl create secret generic "$name" \
    --namespace="$ns" \
    --from-literal="${key}=${value}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

stored_token() {
  local ns="$1" name="$2" key="$3" prefix="$4" raw
  if ! raw=$(kubectl get secret "$name" -n "$ns" --ignore-not-found \
      -o "jsonpath={.data.${key}}"); then
    echo "FATAL: could not read ${ns}/${name} — is it listed in rbac.yml?" >&2
    return 1
  fi
  raw=$(printf '%s' "$raw" | base64 -d 2>/dev/null) || raw=""
  printf '%s' "${raw#"$prefix"}"
}

ensure_app_token() {
  local name="$1" desc="$2" ns="$3" secret="$4" key="$5" prefix="${6:-}"
  local list id count stored token

  if ! list=$(curl -sf -u "admin:${GOTIFY_ADMIN_PASS}" "${GOTIFY_URL}/application"); then
    echo "FATAL: could not list Gotify applications while resolving '${name}'" >&2
    exit 1
  fi
  id=$(printf '%s' "$list" | jq -r --arg n "$name" '[.[] | select(.name == $n)] | first | .id // empty')
  count=$(printf '%s' "$list" | jq -r --arg n "$name" '[.[] | select(.name == $n)] | length')
  if [ "$count" -gt 1 ]; then
    DUPES+=("${name}: ${count} applications share this name (ids $(printf '%s' "$list" | jq -r --arg n "$name" '[.[] | select(.name == $n) | .id] | join(", ")')) — ${ns}/${secret} holds the token of exactly one; delete the others in the Gotify UI")
  fi
  stored=$(stored_token "$ns" "$secret" "$key" "$prefix")

  if [ -n "$id" ] && [ -n "$stored" ]; then
    token="$stored"
    echo "  ${name}: reused (app ${id})"
  elif [ -n "$id" ]; then
    token=$(curl -sf -X PUT -u "admin:${GOTIFY_ADMIN_PASS}" \
      -H "Content-Type: application/json" \
      -d '{"regenerateToken":true}' \
      "${GOTIFY_URL}/application/${id}/security" \
      | jq -r '.regenerateToken.token // empty') || true
    echo "  ${name}: rotated (app ${id})"
    DRIFT+=("${name}: token rotated — ${ns}/${secret} was missing key ${key}")
  else
    token=$(curl -sf -X POST -u "admin:${GOTIFY_ADMIN_PASS}" \
      -H "Content-Type: application/json" \
      -d "$(jq -nc --arg n "$name" --arg d "$desc" '{name: $n, description: $d}')" \
      "${GOTIFY_URL}/application" | jq -r '.token // empty') || true
    echo "  ${name}: created"
    DRIFT+=("${name}: application created — it did not exist in Gotify")
  fi

  if [ -z "$token" ]; then
    echo "FATAL: could not obtain app token for '${name}'" >&2
    exit 1
  fi
  upsert_secret "$ns" "$secret" "$key" "${prefix}${token}"
}

ensure_client_token() {
  local name="$1" ns="$2" secret="$3" key="$4"
  local list id count stored token

  if ! list=$(curl -sf -u "admin:${GOTIFY_ADMIN_PASS}" "${GOTIFY_URL}/client"); then
    echo "FATAL: could not list Gotify clients while resolving '${name}'" >&2
    exit 1
  fi
  id=$(printf '%s' "$list" | jq -r --arg n "$name" '[.[] | select(.name == $n)] | first | .id // empty')
  count=$(printf '%s' "$list" | jq -r --arg n "$name" '[.[] | select(.name == $n)] | length')
  if [ "$count" -gt 1 ]; then
    DUPES+=("${name} client: ${count} clients share this name (ids $(printf '%s' "$list" | jq -r --arg n "$name" '[.[] | select(.name == $n) | .id] | join(", ")')) — ${ns}/${secret} holds the token of exactly one; delete the others in the Gotify UI")
  fi
  stored=$(stored_token "$ns" "$secret" "$key" "")

  if [ -n "$id" ] && [ -n "$stored" ]; then
    token="$stored"
    echo "  ${name} client: reused (client ${id})"
  else
    if [ -n "$id" ]; then
      curl -sf -X DELETE -u "admin:${GOTIFY_ADMIN_PASS}" \
        "${GOTIFY_URL}/client/${id}" >/dev/null || true
      echo "  ${name} client: token lost — recreating (was client ${id})"
      DRIFT+=("${name} client: recreated — ${ns}/${secret} was missing key ${key}")
    else
      echo "  ${name} client: created"
      DRIFT+=("${name} client: created — it did not exist in Gotify")
    fi
    token=$(curl -sf -X POST -u "admin:${GOTIFY_ADMIN_PASS}" \
      -H "Content-Type: application/json" \
      -d "$(jq -nc --arg n "$name" '{name: $n, expiresAfterInactivitySeconds: 0}')" \
      "${GOTIFY_URL}/client" | jq -r '.token // empty') || true
  fi

  if [ -z "$token" ]; then
    echo "FATAL: could not obtain client token for '${name}'" >&2
    exit 1
  fi
  upsert_secret "$ns" "$secret" "$key" "$token"
}

notify_gotify() {
  local title="$1" msg="$2" prio="$3" token
  token=$(stored_token "$STATE_NS" "$SELF_SECRET" GOTIFY_TOKEN "") || token=""
  if [ -z "$token" ]; then
    echo "WARN: no self token in ${STATE_NS}/${SELF_SECRET}; drift not notified" >&2
    return 0
  fi
  curl -sf -X POST "${GOTIFY_URL}/message" \
    -H "X-Gotify-Key: ${token}" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg t "$title" --arg m "$msg" --argjson p "$prio" \
          '{title: $t, message: $m, priority: $p}')" >/dev/null \
    || echo "WARN: drift notification to Gotify failed" >&2
}

echo "Provisioning tokens:"

ensure_app_token "gotify-bootstrap" "Gotify token provisioning drift"  monitoring  "$SELF_SECRET"       GOTIFY_TOKEN

ensure_app_token "etcd-snapshot"    "etcd snapshot backup notifications"    kube-system gotify-secret        GOTIFY_TOKEN
ensure_app_token "homebox-backup"   "Homebox backup job notifications"      homebox     gotify-secret        GOTIFY_TOKEN
ensure_app_token "changedetection-backup" "Changedetection.io backup job notifications" changedetection gotify-secret GOTIFY_TOKEN
ensure_app_token "postgres-backup"  "Postgres backup job notifications"     postgres    gotify-secret        GOTIFY_TOKEN
ensure_app_token "immich-backup"    "Immich backup job notifications"       immich      gotify-secret        GOTIFY_TOKEN
ensure_app_token "paperless-backup" "Paperless backup job notifications"    paperless   gotify-secret        GOTIFY_TOKEN
ensure_app_token "gitea-backup"     "Gitea backup job notifications"        gitea       gotify-secret        GOTIFY_TOKEN
ensure_app_token "obsidian-backup"  "Obsidian CouchDB backup notifications" obsidian    gotify-secret        GOTIFY_TOKEN
ensure_app_token "minecraft-backup" "Minecraft backup job notifications"    media       gotify-secret        GOTIFY_TOKEN
ensure_app_token "media-config-backup" "Media app config backup notifications" media media-config-backup-gotify-secret GOTIFY_TOKEN
ensure_app_token "openbao-backup"   "OpenBao snapshot backup notifications"   openbao     gotify-secret        GOTIFY_TOKEN
ensure_app_token "freshrss-backup" "FreshRSS backup job notifications"     freshrss    gotify-secret        GOTIFY_TOKEN
ensure_app_token "reactive-resume-backup" "Reactive Resume backup job notifications" reactive-resume gotify-secret GOTIFY_TOKEN
ensure_app_token "telegram-bot-backup" "Telegram bot state backup notifications" monitoring telegram-bot-backup-gotify-secret GOTIFY_TOKEN
ensure_app_token "restore-drill" "Restore drill results" restore-drill gotify-secret GOTIFY_TOKEN
ensure_app_token "minecraft-events" "Minecraft player join/leave events"    media       minecraft-events-gotify-secret GOTIFY_TOKEN
ensure_app_token "jellyfin"         "Jellyfin server and plugin events"     media       jellyfin-gotify-secret GOTIFY_TOKEN
ensure_app_token "security-scanner" "Trivy weekly security report"          security    gotify-secret        GOTIFY_TOKEN
ensure_app_token "falco"            "Falco runtime security alerts"         security    falco-gotify-secret  GOTIFY_TOKEN
ensure_app_token "gatus"            "Gatus health monitoring alerts"        monitoring  gatus-gotify-secret  GOTIFY_TOKEN
ensure_app_token "keycloak-entitlements" "Keycloak entitlement changes"     keycloak    gotify-secret        GOTIFY_TOKEN
ensure_app_token "sso-audit"        "SSO role and login gate mismatches"    postgres    sso-audit-gotify-secret GOTIFY_TOKEN
ensure_app_token "coverage-audit"   "Services missing a health check, tile or backup" monitoring coverage-audit-gotify-secret GOTIFY_TOKEN
ensure_app_token "alertmanager"     "AlertManager firing rule notifications" monitoring gotify-secret        GOTIFY_TOKEN

ensure_app_token "flux" "Flux GitOps reconciliation failures" \
  monitoring flux-gotify headers "X-Gotify-Key: "

ensure_client_token "admin" monitoring gotify-client-secret CLIENT_TOKEN

if [ "${#DRIFT[@]}" -eq 0 ]; then
  echo "No drift: every token matched the stored state."
elif [ "$RUN_KIND" != "steady" ]; then
  echo "Changes below are expected for a '${RUN_KIND}' run, not reported as drift:"
  printf '  %s\n' "${DRIFT[@]}"
else
  echo "DRIFT DETECTED (${#DRIFT[@]}) — repaired, but something removed this state:"
  printf '  DRIFT: %s\n' "${DRIFT[@]}"
  notify_gotify "⚠ Gotify token drift repaired" \
    "$(printf 'gotify-bootstrap found %s token(s) missing on an unchanged config and re-provisioned them:\n\n' "${#DRIFT[@]}"
       printf '• %s\n' "${DRIFT[@]}"
       printf '\nUntil this run, the affected workloads were posting with a dead token.\n')" \
    8
fi

if [ "${#DUPES[@]}" -gt 0 ]; then
  echo "DUPLICATE OBJECTS (${#DUPES[@]}) — not repaired, needs a human:"
  printf '  DUPE: %s\n' "${DUPES[@]}"
  notify_gotify "⚠ Duplicate Gotify applications" \
    "$(printf 'gotify-bootstrap found %s name(s) with more than one object in Gotify:\n\n' "${#DUPES[@]}"
       printf '• %s\n' "${DUPES[@]}"
       printf '\nThe extra object holds a token nothing provisions or reads. This script cannot tell which one is live (Gotify blanks tokens on GET), so delete the orphan by hand.\n')" \
    8
fi

kubectl create configmap "$STATE_CM" -n "$STATE_NS" \
  --from-literal=scriptHash="$SCRIPT_HASH" \
  --from-literal=lastRun="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --from-literal=lastRunKind="$RUN_KIND" \
  --from-literal=lastRunDrift="${#DRIFT[@]}" \
  --from-literal=lastRunDupes="${#DUPES[@]}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

echo "Bootstrap complete."
