#!/usr/bin/env bash
# Prepares $HOME (a PVC) from the pod's env on every start, then runs the Orca
# server in the foreground. Pairing is off at start: create links with
# `orca-ide pair` over kubectl exec (design/decisions/orca.md).
#
# Env:
#   ORCA_PAIRING_ADDRESS  advertised address, e.g. wss://orca.<domain> (required)
#   ORCA_PORT             listen port (default 6768)
#   GITEA_TOKEN           token of the `orca` Gitea user (git push + gitea MCP)
#   GITEA_URL             git base URL for the credential (default in-cluster Service)
#   ORCA_MCP_SERVERS      newline-separated "name url" pairs to register in Claude Code
set -euo pipefail

: "${ORCA_PAIRING_ADDRESS:?set ORCA_PAIRING_ADDRESS}"
port="${ORCA_PORT:-6768}"
gitea_url="${GITEA_URL:-http://gitea-http.gitea.svc.cluster.local:3000}"

mkdir -p "$HOME/.config/git" "$HOME/work"

# git: identity and a credential file built from the env, never committed.
git config --global user.name orca
git config --global user.email orca@noreply.localhost
git config --global init.defaultBranch main
if [ -n "${GITEA_TOKEN:-}" ]; then
  umask 077
  proto="${gitea_url%%://*}"; rest="${gitea_url#*://}"
  printf '%s://orca:%s@%s\n' "$proto" "$GITEA_TOKEN" "$rest" > "$HOME/.config/git/credentials"
  git config --global credential.helper "store --file $HOME/.config/git/credentials"
  umask 022
fi

# Claude Code MCP servers, user scope, re-registered from the env each start so
# git stays the source of truth. The gitea server gets the orca user's token.
if [ -n "${ORCA_MCP_SERVERS:-}" ]; then
  while read -r name url; do
    [ -n "$name" ] || continue
    claude mcp remove --scope user "$name" >/dev/null 2>&1 || true
    if [ "$name" = gitea ] && [ -n "${GITEA_TOKEN:-}" ]; then
      claude mcp add --scope user --transport http "$name" "$url" \
        --header "Authorization: Bearer ${GITEA_TOKEN}" >/dev/null
    else
      claude mcp add --scope user --transport http "$name" "$url" >/dev/null
    fi
  done <<< "$ORCA_MCP_SERVERS"
fi

exec orca-ide serve --port "$port" --bind 0.0.0.0 \
  --pairing-address "$ORCA_PAIRING_ADDRESS" --no-pairing
