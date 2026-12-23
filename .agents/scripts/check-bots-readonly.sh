#!/usr/bin/env bash
# Check what the bots' read-only login may do. Sends only `kubectl auth can-i` questions.
#
# Usage: .agents/scripts/check-bots-readonly.sh <kubeconfig>
#
# Prints one line per check and exits 1 if any answer is not the expected one.
# `can-i -A` only sees cluster-wide grants, so every namespaced "no" is also asked
# inside a few namespaces, where a RoleBinding could have granted it.
set -uo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 2

CFG="${1:-}"
[[ -r "$CFG" ]] || { echo "usage: $0 <kubeconfig>" >&2; exit 2; }
CFG=$(realpath "$CFG")
NAMESPACES=(flux-system gitea kube-system media postgres security)
fail=0

# want <yes|no> <can-i arguments...>; anything but a clean yes or no is a failure
want() {
  local expected=$1 answer mark=ok; shift
  answer=$(mise exec -- kubectl --kubeconfig="$CFG" auth can-i "$@" 2>/dev/null | head -1)
  answer=${answer%% *}
  [[ "$answer" == "$expected" ]] || { mark=FAIL; fail=1; }
  printf '%-4s expected %-3s got %-5s %s\n' "$mark" "$expected" "${answer:-error}" "$*"
}
# never <can-i arguments...>: "no" cluster-wide and in each sampled namespace
never() {
  local ns
  want no "$@" -A
  for ns in "${NAMESPACES[@]}"; do want no "$@" -n "$ns"; done
}

echo "== identity"
who=$(mise exec -- kubectl --kubeconfig="$CFG" auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null)
echo "${who:-could not authenticate}"
[[ "$who" == system:serviceaccount:security:bots-readonly ]] || { echo "FAIL not the read-only login"; exit 1; }

echo "== must be yes: cluster-wide"
for r in events namespaces nodes persistentvolumeclaims persistentvolumes serviceaccounts services \
  customresourcedefinitions.apiextensions.k8s.io \
  ciliumnetworkpolicies.cilium.io ciliumclusterwidenetworkpolicies.cilium.io \
  fluxinstances.fluxcd.controlplane.io fluxreports.fluxcd.controlplane.io \
  gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io \
  grpcroutes.gateway.networking.k8s.io tcproutes.gateway.networking.k8s.io \
  helmreleases.helm.toolkit.fluxcd.io kustomizations.kustomize.toolkit.fluxcd.io \
  networkpolicies.networking.k8s.io \
  clusters.postgresql.cnpg.io databases.postgresql.cnpg.io \
  clusterroles.rbac.authorization.k8s.io clusterrolebindings.rbac.authorization.k8s.io \
  roles.rbac.authorization.k8s.io rolebindings.rbac.authorization.k8s.io \
  gitrepositories.source.toolkit.fluxcd.io helmcharts.source.toolkit.fluxcd.io \
  helmrepositories.source.toolkit.fluxcd.io ocirepositories.source.toolkit.fluxcd.io \
  storageclasses.storage.k8s.io; do
  want yes list "$r" -A
done

echo "== pod specs and ConfigMaps: yes in a bound namespace, no in gitea, no cluster-wide"
for r in configmaps pods daemonsets.apps deployments.apps replicasets.apps statefulsets.apps \
  cronjobs.batch jobs.batch; do
  want yes list "$r" -n security
  want no list "$r" -n gitea
  want no list "$r" -A
done

echo "== must be no: Secrets"
for v in get list watch; do never "$v" secrets; done

echo "== must be no: connect subresources (a GET can open some, a POST the others)"
for v in get create; do
  for s in exec attach portforward proxy; do never "$v" pods --subresource="$s"; done
  never "$v" services --subresource=proxy
  want no "$v" nodes --subresource=proxy
done
never get pods --subresource=log

echo "== must be no: ways to become someone else or gain rights"
never create serviceaccounts --subresource=token
want no impersonate users
want no impersonate groups
never impersonate serviceaccounts
for v in bind escalate; do
  want no "$v" clusterroles.rbac.authorization.k8s.io
  never "$v" roles.rbac.authorization.k8s.io
done

echo "== must be no: writes"
for v in create update patch delete deletecollection; do
  never "$v" pods
  never "$v" deployments.apps
  never "$v" configmaps
  never "$v" kustomizations.kustomize.toolkit.fluxcd.io
  want no "$v" clusterrolebindings.rbac.authorization.k8s.io
done
never '*' '*'

echo "== must be no: kinds left out because they can hold a credential"
for r in exposedsecretreports.aquasecurity.github.io \
  generatorstates.generators.external-secrets.io webhooks.generators.external-secrets.io \
  keycloakrealmimports.k8s.keycloak.org \
  providers.notification.toolkit.fluxcd.io receivers.notification.toolkit.fluxcd.io \
  resourcesets.fluxcd.controlplane.io resourcesetinputproviders.fluxcd.controlplane.io \
  sealedsecrets.bitnami.com \
  alertmanagerconfigs.monitoring.coreos.com \
  vmalertmanagerconfigs.operator.victoriametrics.com vmauths.operator.victoriametrics.com \
  vmscrapeconfigs.operator.victoriametrics.com vmusers.operator.victoriametrics.com; do
  never list "$r"
done

[[ $fail -eq 0 ]] && echo "PASS" || echo "FAILED: see the FAIL lines above"
exit "$fail"
