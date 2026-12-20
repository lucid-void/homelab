# Runbook: Troubleshooting

One job: diagnose a symptom. Tools and conventions: [CONTEXT.md](CONTEXT.md).

## Node not joining

```bash
talosctl dmesg --nodes <ip> --talosconfig kubernetes/talos/clusterconfig/talosconfig | tail -20
talosctl service ext-netbird --nodes <ip> --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

## Flux reconciliation failures

```bash
flux get all -A
flux logs --level=error
flux get kustomizations   # look for False/Unknown ready state
```

## SealedSecret not decrypting

```bash
kubectl describe sealedsecret <name> -n <namespace>
kubectl logs -n kube-system -l app.kubernetes.io/name=sealed-secrets
```

Common causes: wrong namespace in the template, cluster rebuilt without restoring the key.

## Cilium connectivity

```bash
cilium status
cilium connectivity test
kubectl get ciliumnodes -o wide   # all INTERNALIP must be 172.16.20.x (not 100.80.x.x)
kubectl get endpointslices -n default   # all endpoints must be 172.16.20.x
```

## Cilium agent: `table filter is incompatible, use 'nft' tool`

The agent on one node logs `iptables ... table filter is incompatible, use 'nft' tool`
and stops reconciling its rules. Cause: `ext-netbird` restarted mid-uptime, after Cilium
had created the `filter` table, and wrote nft-only rules into it that Cilium's iptables
cannot read. Seen 2026-12-20 (#207).

Fix: reboot that node, which rebuilds the table with Cilium first (procedure:
[operations.md](operations.md) → "Reboot a node safely"). Confirm with
`talosctl service ext-netbird -n <ip>` that Netbird came back, and that the agent log is clean.

## Netbird IPs in cluster networking

Netbird's `wt0` interface puts a `100.80.x.x` address on every node, and components
that auto-detect the node IP can pick it. The three `talconfig.yaml` guards are in
`design/docs/networking.md` → "Netbird IP Isolation"; these are the symptoms when one
is missing or was bypassed.

- **`kubernetes` Service endpoints use Netbird IPs** — containerd hands the Netbird IP
  to the kube-apiserver static pod as `$(POD_IP)`, its default `--advertise-address`;
  pods on a node that cannot route `100.80.x.x` get DNS/API timeouts.
  Check: `kubectl get endpointslices -n default`. Fix: the per-node `advertise-address`
  patch on `cp-1/2/3`; apply the config and restart the kube-apiserver pods.
- **A CiliumNode has a Netbird InternalIP** — cross-node pod routes and WireGuard peers go to the wrong
  destination, so pods elsewhere cannot reach endpoints on that node.
  Check: `kubectl get ciliumnodes -o wide`. Fix: `kubectl delete ciliumnode <node>`;
  the agent recreates it from the node's InternalIP, which kubelet reports correctly
  under `nodeIP.validSubnets`.
- **etcd peers use Netbird IPs** — peers cannot reach each other and quorum is lost
  (one node survives on the LAN). Fix: `etcd.advertisedSubnets`/`listenSubnets` in
  `talconfig.yaml`, apply, reboot the affected nodes. If quorum is already broken:
  [recovery.md](recovery.md) → "etcd force-new-cluster (quorum already broken)".

## CNPG pod stuck

```bash
kubectl get cluster -n postgres
kubectl describe cluster postgres -n postgres
kubectl logs -n postgres -l cnpg.io/cluster=postgres -c postgres
```

## Stale VolumeAttachment blocking pod scheduling

```bash
kubectl get volumeattachments
kubectl delete volumeattachment <name>
```

Occurs after failed Job pods that mounted PVCs.

## PVC stuck in Terminating

```bash
kubectl patch pvc <name> -n <namespace> -p '{"metadata":{"finalizers":null}}'
```

## Gotify-bootstrap Job immutable field error

Should no longer happen — the Kustomization sets `force: true`, so Flux deletes
and recreates the Job when its spec changes. If a Job in another namespace hits
`field is immutable`, the manual escape is the same shape:
```bash
kubectl delete job <name> -n <namespace>
flux reconcile kustomization <name>
```
