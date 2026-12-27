#!/usr/bin/env bash
# Owner steps on the running OpenBao. See design/decisions/openbao.md.
#   access.sh apply         make the script areas, policies and logins of init.hcl live
#   access.sh bots-login    issue or replace the bots' login on this machine
#   access.sh app-secrets   copy the apps' sealed values into OpenBao; never overwrites one
# Needs BAO_ADDR. `apply` and `app-secrets` also need kubectl. Safe to run again.
set -euo pipefail
set +x
umask 077

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
init=$here/app/bootstrap-configmap.yml
bots_dir=$HOME/.config/openbao/bots
bots_role=auth/approle/role/bots
changed=0
different=0
new_accessor=""
tmp=""

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# The token exists only in this process and its children, and ends with it.
finish() {
  local rc=$?
  trap - EXIT
  trap '' INT TERM HUP
  if [ -n "$new_accessor" ]; then
    jq -n --arg a "$new_accessor" '{secret_id_accessor: $a}' \
      | bao write "$bots_role/secret-id-accessor/destroy" - >/dev/null 2>&1 \
      || { say "ERROR: could not revoke the unused new secret ID; run bots-login again" >&2; rc=1; }
  fi
  [ -z "$tmp" ] || rm -rf "$tmp"
  if [ -n "${BAO_TOKEN:-}" ]; then
    if bao token revoke -self >/dev/null 2>&1; then
      say "Admin token revoked."
    else
      say "ERROR: could not revoke the admin token; it ends by itself within 1 hour" >&2
      rc=1
    fi
  fi
  exit "$rc"
}

# login [role=<name>]: prints a token, asks the owner to open a link.
login() {
  env -u BAO_TOKEN bao login -method=oidc -token-only skip_browser=true "$@"
}

admin_login() {
  say "Log in as admin. From another machine, forward the port first: ssh -L 8250:localhost:8250 <this host>"
  BAO_TOKEN=$(login role=admin) || die "admin login failed"
  [ -n "$BAO_TOKEN" ] || die "admin login returned no token"
  export BAO_TOKEN
}

# live <path>: the current data as JSON, or nothing when it does not exist.
live() {
  local out
  if out=$(bao read -format=json "$1" 2>&1); then
    jq -c .data <<<"$out"
  else
    case $out in
      *"No value found"* | *"No secret engine mount at"* | *"No auth engine at"*) ;;
      *) die "cannot read $1: $out" ;;
    esac
  fi
}

# matches <live> <wanted>: every wanted field has the wanted value.
matches() {
  [ -n "$1" ] && jq -e --argjson want "$2" \
    '. as $live | $want | to_entries | all(.value == $live[.key])' <<<"$1" >/dev/null
}

# ensure <path> <wanted JSON>: write only what differs, then read it back.
ensure() {
  local now
  now=$(live "$1") # on its own line: a failed read must stop the script, not look like "missing"
  if matches "$now" "$2"; then
    say "ok       $1"
    return
  fi
  bao write "$1" - <<<"$2" >/dev/null || die "cannot write $1"
  now=$(live "$1")
  matches "$now" "$2" || die "$1 is not as written"
  changed=$((changed + 1))
  say "changed  $1"
}

# ensure_mount <path> <wanted JSON>: a mount is created, never changed.
ensure_mount() {
  local now
  now=$(live "$1")
  if [ -n "$now" ] && ! matches "$now" "$2"; then
    die "$1 exists with another type or version; look at it by hand"
  fi
  ensure "$1" "$2"
}

# policy <name>: the policy text from init.hcl, so there is one copy of it.
policy() {
  awk -v path="\"sys/policies/acl/$1\"" '
    { sub(/^    /, "") }
    $1 == "path" && $3 == path { found = 1 }
    found && $0 == "EOT" { exit }
    text { print }
    found && /policy = <<EOT$/ { text = 1 }
  ' "$init"
}

ensure_policy() {
  local text
  text=$(policy "$1")
  [ -n "$text" ] || die "policy $1 not found in $init"
  ensure "sys/policies/acl/$1" "$(jq -n --arg p "$text"$'\n' '{policy: $p}')"
}

ensure_demo() {
  local try out
  for try in 1 2 3 4 5 6 7 8 9 10; do
    if out=$(bao kv get -mount=tools -field=value test/demo 2>&1); then
      say "ok       tools/test/demo"
      return
    fi
    case $out in
      *"No value found"* | *"No data found"*)
        if printf 'not-a-secret' | bao kv put -mount=tools test/demo value=- >/dev/null 2>&1; then
          changed=$((changed + 1))
          say "changed  tools/test/demo"
          return
        fi
        ;;
    esac
    [ "$try" = 10 ] || sleep 1 # a new KV mount refuses requests for a moment
  done
  die "cannot write tools/test/demo"
}

# A write to auth/oidc/config replaces every field, and the client secret cannot be read back.
# So send all of it again, with the secret straight from its Kubernetes Secret.
ensure_default_role() {
  local config now secret token policies
  config=$(live auth/oidc/config)
  [ -n "$config" ] || die "auth/oidc/config is empty"
  if matches "$config" '{"default_role":"admin"}'; then
    say "ok       auth/oidc/config"
    return
  fi
  config=$(jq -c 'del(.status) | .default_role = "admin"' <<<"$config")
  secret=$(kubectl get secret -n openbao openbao-oidc -o jsonpath='{.data.client-secret}' | base64 -d) \
    || die "cannot get the OIDC client secret from the cluster"
  [ -n "$secret" ] || die "the OIDC client secret in the cluster is empty"
  printf '%s' "$secret" | jq -Rsc --argjson config "$config" '$config + {oidc_client_secret: .}' \
    | bao write auth/oidc/config - >/dev/null || die "cannot write auth/oidc/config; it is unchanged"
  unset secret
  now=$(live auth/oidc/config)
  matches "$now" "$config" || die "auth/oidc/config is not as written"
  changed=$((changed + 1))
  say "changed  auth/oidc/config"

  say "Log in once more, now without a role. This proves the client secret still works."
  token=$(login) || die "the login failed: OIDC logins may be broken. Repair: design/decisions/openbao.md, \"First login\" step 3, with break-glass"
  policies=$(BAO_TOKEN=$token bao token lookup -format=json | jq -r '.data.policies | sort | join(" ")') || policies=""
  BAO_TOKEN=$token bao token revoke -self >/dev/null || say "WARNING: could not revoke the test token, which has admin rights; it ends within 1 hour" >&2
  [ "$policies" = "admin default" ] || die "a login without a role got the policies: $policies"
  say "ok       login without a role gets: $policies"
}

apply() {
  command -v kubectl >/dev/null || die "kubectl is missing"
  admin_login
  ensure_mount sys/mounts/tools '{"type":"kv","description":"Secrets for scripts and bots on a workstation","options":{"version":"2"}}'
  ensure_mount sys/mounts/breakglass '{"type":"kv","description":"Second copy of the break-glass accounts, admin only","options":{"version":"2"}}'
  ensure_policy shell
  ensure_policy bots
  ensure_policy external-secrets
  ensure_mount sys/auth/approle '{"type":"approle"}'
  ensure sys/auth/approle/tune '{"max_lease_ttl":7776000}' # caps secret_id_ttl too
  ensure "$bots_role" '{"token_policies":["bots"],"token_ttl":900,"token_max_ttl":3600,"secret_id_ttl":7776000}'
  ensure auth/oidc/role/shell '{
    "role_type": "oidc",
    "user_claim": "sub",
    "oidc_scopes": ["profile", "email"],
    "bound_claims": {"openbao_roles": ["admin"]},
    "claim_mappings": {"preferred_username": "username"},
    "allowed_redirect_uris": ["http://localhost:8250/oidc/callback"],
    "token_policies": ["shell"],
    "token_ttl": 3600,
    "token_max_ttl": 28800
  }'
  ensure_demo
  ensure_default_role
  say "Done: $changed changed."
}

# kv_entry <path>: {version, data} of an entry in kv; version 0 when there is none.
kv_entry() {
  local out
  if out=$(bao kv get -mount=kv -format=json "$1" 2>&1); then
    jq -c '{version: .data.metadata.version, data: (.data.data // {})}' <<<"$out"
  else
    case $out in
      *"No value found"*) say '{"version":0,"data":{}}' ;;
      *) die "cannot read kv/$1" ;;
    esac
  fi
}

# compare <wanted> <entry>: one line per key, "<same|missing|DIFFERENT> <key>", never a value.
compare() {
  printf '%s\n%s\n' "$1" "$2" | jq -rs '.[0] as $want | .[1].data as $have | $want | to_entries[]
    | .key as $key | .value as $value
    | (if ($have | has($key) | not) then "missing" elif $have[$key] == $value then "same" else "DIFFERENT" end)
      + " " + $key'
}

# copy_secret <kv path> <namespace> <secret> <key>[=<key in OpenBao>]...
# Adds what is missing. An entry with a value that differs is left alone as a whole, so that an
# old and a new half of one login never mix.
copy_secret() {
  local path=$1 ns=$2 name=$3 raw want entry before after state key
  shift 3
  raw=$(kubectl get secret -n "$ns" "$name" -o jsonpath='{.data}') || die "cannot get Secret $ns/$name"
  want=$(printf '%s' "$raw" | jq -ce '. as $secret
    | [$ARGS.positional[] | split("=") | . as [$from, $to]
        | ($secret[$from] // "") as $b64
        | if $b64 == "" or ($b64 | @base64d | @base64) != $b64 then error("bad")
          else {(($to // $from)): ($b64 | @base64d)} end]
    | add' --args "$@" 2>/dev/null) || die "Secret $ns/$name: a key is empty, missing or binary, of: $*"
  unset raw
  entry=$(kv_entry "$path")
  before=$(compare "$want" "$entry")

  if grep -q '^missing ' <<<"$before" && ! grep -q '^DIFFERENT ' <<<"$before"; then
    # -cas refuses the write if the entry changed in between.
    printf '%s\n%s\n' "$want" "$entry" | jq -cs '.[0] + .[1].data' \
      | bao kv put -mount=kv -cas="$(jq .version <<<"$entry")" "$path" - >/dev/null 2>&1 \
      || die "cannot write kv/$path"
    entry=$(kv_entry "$path")
    changed=$((changed + 1))
    ! compare "$want" "$entry" | grep -qv '^same ' || die "kv/$path is not as written"
  fi
  after=$(compare "$want" "$entry")

  while read -r state key; do
    if [ "$state" != same ]; then
      different=$((different + 1))
    elif grep -qxF "missing $key" <<<"$before"; then
      state=copied
    fi
    printf '%-10s kv/%s %s, from %s/%s\n' "$state" "$path" "$key" "$ns" "$name"
  done <<<"$after"
}

app_secrets() {
  command -v kubectl >/dev/null || die "kubectl is missing"
  admin_login
  ensure_policy external-secrets
  copy_secret renovate/renovate renovate renovate-secret RENOVATE_TOKEN GITHUB_COM_TOKEN
  copy_secret media/romm media romm-igdb-secret IGDB_CLIENT_ID IGDB_CLIENT_SECRET
  copy_secret monitoring/telegram-bot monitoring freshrss-api-secret FRESHRSS_USER FRESHRSS_API_PASSWORD
  copy_secret media/tdarr media tdarr-api apiKey
  copy_secret media/tdarr monitoring tdarr-exporter-api TDARR_API_KEY=apiKey # one key, two Secrets
  copy_secret ai/litellm ai litellm-providers SPARK1_API_BASE SPARK1_API_KEY SPARK2_API_BASE SPARK2_API_KEY
  copy_secret monitoring/unpoller monitoring unpoller-credentials UP_UNIFI_DEFAULT_USER UP_UNIFI_DEFAULT_PASS
  copy_secret media/minecraft media minecraft-secret RCON_PASSWORD
  copy_secret media/minecraft-proxy media velocity-secret CFG_VELOCITY_SECRET
  copy_secret media/minecraft-proxy media velocity-secret forwarding.secret=CFG_VELOCITY_SECRET # one value, two keys
  copy_secret degoog/degoog degoog degoog-secret DEGOOG_SETTINGS_PASSWORDS
  [ "$different" = 0 ] \
    || die "$different value(s) in OpenBao differ or are missing. Those entries were left alone. Do not merge a move of that app"
  say "Every value is in OpenBao and equal to its sealed copy. Changes made: $changed."
}

# Prove the login in $tmp works before it replaces the old one.
check_bots_login() {
  local token policies
  token=$(bao write -field=token auth/approle/login role_id=@"$tmp/role-id" secret_id=@"$tmp/secret-id") \
    || die "the new bots login does not work"
  policies=$(BAO_TOKEN=$token bao token lookup -format=json | jq -r '.data.policies | sort | join(" ")') || policies=""
  BAO_TOKEN=$token bao token revoke -self >/dev/null || die "the bots token cannot revoke itself"
  [ "$policies" = "bots default" ] || die "the bots login got the policies: $policies"
}

bots_login() {
  local answer accessor old ends
  admin_login
  mkdir -p "$bots_dir"
  chmod 700 "${bots_dir%/*}" "$bots_dir"
  tmp=$(mktemp -d "$bots_dir/.new.XXXXXX")

  bao read -format=json "$bots_role/role-id" | jq -j .data.role_id > "$tmp/role-id" \
    || die "no role bots; run apply first"
  answer=$(bao write -f -format=json "$bots_role/secret-id") || die "cannot issue a secret ID"
  new_accessor=$(jq -r .data.secret_id_accessor <<<"$answer")
  jq -j .data.secret_id <<<"$answer" > "$tmp/secret-id"
  unset answer
  check_bots_login
  ends=$(jq -n --arg a "$new_accessor" '{secret_id_accessor: $a}' \
    | bao write -format=json "$bots_role/secret-id-accessor/lookup" - \
    | jq -r '.data.expiration_time[:10]') || die "cannot read when the new secret ID ends"

  mv -f "$tmp/role-id" "$bots_dir/role-id"
  mv -f "$tmp/secret-id" "$bots_dir/secret-id"
  accessor=$new_accessor
  new_accessor=""
  say "Wrote role-id and secret-id to $bots_dir."

  old=$(bao list -format=json "$bots_role/secret-id" | jq -r --arg new "$accessor" '.[] | select(. != $new)') \
    || die "cannot list the previous secret IDs; run bots-login again"
  while read -r accessor; do
    [ -n "$accessor" ] || continue
    jq -n --arg a "$accessor" '{secret_id_accessor: $a}' \
      | bao write "$bots_role/secret-id-accessor/destroy" - >/dev/null \
      || die "cannot revoke a previous secret ID; run bots-login again"
    say "Revoked a previous secret ID."
  done <<<"$old"
  say "The new secret ID ends on $ends. Run this again before then."
}

case "${1:-}" in
  apply | bots-login | app-secrets) ;;
  *) sed -n '2,6s/^# //p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
[ -n "${BAO_ADDR:-}" ] || die "set BAO_ADDR to https://openbao.<domain>"
for tool in bao jq; do command -v "$tool" >/dev/null || die "$tool is missing"; done
unset BAO_TOKEN VAULT_TOKEN
trap finish EXIT
trap 'exit 130' INT TERM HUP

case "$1" in
  apply) apply ;;
  bots-login) bots_login ;;
  app-secrets) app_secrets ;;
esac
