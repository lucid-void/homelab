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
