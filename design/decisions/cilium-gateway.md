# Cilium and Gateway API

**Contents:** Current state · Rules · Verify

**Read before editing:** `kubernetes/apps/kube-system/cilium/`, `kubernetes/apps/gateway/`, `kubernetes/talos/talconfig.yaml`

## Current state

Cilium is both the CNI and the Gateway API controller. Ingress is **Cilium Gateway API
only**: `HTTPRoute`/`GRPCRoute` attach to the `shared` Gateway in the `gateway`
namespace. No `Ingress` objects, no Traefik. The Gateway also carries one **TCP:22
listener** (`ssh`) for git-over-SSH; raw TCP otherwise goes to pool-b LoadBalancers, not
the Gateway.

The Gateway API CRD bundle is **pinned to 1.6.x** (experimental channel), with Renovate
constrained to `<1.7.0`. Cilium 1.20 documents support for Gateway API **v1.6.1**, so
the bundle matches the controller rather than running ahead of it. The bundle ships an
enforcing VAP that blocks rollbacks below **v1.6.0**.

Two Cilium Helm values in `kubernetes/apps/kube-system/cilium/app/helm-values.yml` are
load-bearing and must stay explicit:

- `gatewayAPI.enableAlpn: true`
- `MTU: 9000`

The datapath is full eBPF: `kubeProxyReplacement: true` (settings table in
`design/docs/networking.md`), BPF host routing and BPF masquerade.
`bpf.masquerade: true` turns on BPF host routing (it is a hard requirement; without it
the agent falls back to legacy host routing through netfilter), and `devices: ens18,wt0`
attaches it to the LAN NIC and to Netbird. Routing is native (`routingMode: native`,
`autoDirectNodeRoutes: true`, `ipv4NativeRoutingCIDR: 10.244.0.0/16`): every node holds a
kernel route to each peer's podCIDR via that peer's `ens18` IP, which works only because all
nodes share one L2 segment. WireGuard still encrypts pod → remote-pod traffic, but in native
mode a LAN client → LoadBalancer IP → pod on another node is node-to-node traffic and goes
unencrypted unless `encryption.nodeEncryption` is on (upstream "Which traffic is encrypted"
table).

Node encryption stays off; the pool-b Services avoid the hop instead. Every pool-b
Service (`.51`–`.54`) runs `externalTrafficPolicy: Local`, so only a node with a ready
local backend announces the IP and the packet never leaves that node in plaintext. The
Gateway (`.50`) needs none of this: Envoy's hop to the backend pod is pod traffic and
already goes through WireGuard. Why not node encryption (issue #207):

- Cilium opts control-plane nodes out by default, and 3 of the 4 nodes are control
  planes, so it would cover almost nothing.
- Forcing them in (empty `node-encryption-opt-out-labels`) breaks on every reboot. The
  agent keeps its WireGuard private key at `/var/run/cilium/state/cilium_wg0.key`, and on
  Talos `/var/run` is a symlink to the `/run` tmpfs, so each reboot generates a new key
  (seen live: the key file's mtime matches each node's last boot). Peers keep encrypting to
  the old key, so the rebooted node cannot reach the API to publish the new one, and with
  control planes in, etcd peer traffic is cut off too. KubePrism does not help: it only
  proxies to the same apiservers.

**kube-proxy was removed on 2026-12-21.** Its DaemonSet had been left running on all 4 nodes
although `talconfig.yaml` sets `cluster.proxy.disabled: true`, and it rejected Netbird
traffic to `.50`. Its nftables rules stay on each node until that node reboots. If the
DaemonSet comes back, check that the live Talos machine config also has the proxy disabled.

Jumbo frames run end to end: node `ens18` is pinned to `mtu: 9000` in `talconfig.yaml`,
and the Proxmox tap is already 9000 via `infra/terraform/kubernetes.tf`, propagated into
the guest by virtio `host_mtu`. All three control planes are VMs on the same Proxmox
host, so inter-node pod traffic rides the bridge rather than the physical switch —
confirm the bridge supports 9000 before changing anything here.

## Rules

- **Never set `gatewayAPI.enableAlpn` to false or drop it** — without it the Envoy HTTPS
  listener negotiates **no** ALPN protocol. curl and browsers silently fall back to
  HTTP/1.1, but strict clients fail the TLS handshake outright with
  `server did not agree on a protocol`. That breaks any gRPC route (gRPC needs h2)
  and external OIDC clients such as Proxmox `proxmox-openid` ("Failed to contact
  token endpoint: Request failed").
- **Never remove the explicit `MTU: 9000`** — Cilium's MTU auto-detection otherwise
  picks the Netbird `wt0` interface (MTU 1280) and throttles ALL pod traffic to
  ~1200–1280 byte frames (pod `lxc*` at 1280, `cilium_wg0` at 1200; seen in tunnel mode).
  The talconfig Netbird IP guards do not cover MTU detection.
- **Never turn on `bpf.masquerade` without Talos `forwardKubeDNSToHost: false`** on every
  node — Talos documents CoreDNS breaking with the two together (see `dns.md`). Turning
  the Talos setting back on needs `bpf.masquerade` off first.
- **Keep both `ens18` and `wt0` in `devices`** — with `ens18` alone (PR 237), Netbird
  clients lost the Gateway VIP `.50`. A capture on the entry node (2026-12-21) showed the
  SYN arriving on `wt0` and the node answering with ICMP port unreachable, without
  forwarding it. The leftover kube-proxy listed `.50:80` and `.50:443` under
  `no-endpoint-services` on every node, probably because the Gateway Service has only
  Cilium's dummy endpoint, so it did not matter which node held the VIP's L2 lease. LAN
  clients were unaffected, because BPF on `ens18` takes the packet first.
- **Over Netbird, `.51`–`.54` only work if the entry node runs a backend for that Service** —
  they are `externalTrafficPolicy: Local`, and the entry node does the service lookup
  itself, so with no local backend it rejects the packet. With `ens18` alone and no
  kube-proxy rules left, the packet would be forwarded over the LAN instead; untested. The entry
  node is whichever node the Netbird client routes through.
- **Keep all four nodes (three control planes and llm-1) as Netbird routing peers** — owner
  decision, 2026-12-21: remote access must survive a node going down, so never move the route to
  a single machine. The owner confirmed that remote access to `.50` works since PR 258 added `wt0`.
- **`wt0` in `devices` also opens NodePorts on each node's Netbird address**; only the
  Netbird access policy limits who reaches them. Traffic to `.50` now ends on the entry
  node itself, so that policy must also allow clients to reach the node on 80, 443 and 22.
- **Keep `externalTrafficPolicy: Local` on every pool-b Service, and give a new one
  `Local` too** — with native routing and no node encryption, `Cluster` sends LAN client
  traffic to a pod on another node unencrypted. `Local` works with L2 announcements on
  1.20 despite the docs: Cilium's L2 page still calls them incompatible, but
  `pkg/l2announcer` only campaigns on nodes with a live local backend and releases the
  lease when it loses that backend. Expect one brief gap while the announcement moves
  during a rollout. In-cluster clients (Gatus, mc-monitor) still reach every backend.
  Re-check that code before a Cilium major upgrade.
- **Never add a node outside `172.16.20.0/24`, or on another L2 segment, while
  `autoDirectNodeRoutes` is on** — the direct routes point straight at the peer's node IP
  as next hop, so a node across a router gets unreachable pod routes. That needs BGP or a
  return to `routingMode: tunnel`.
- **1.6.1 is the floor for TCPRoute — do not roll the bundle below it** — Cilium 1.20
  added TCPRoute/UDPRoute, but `HasTCPRouteSupport` checks the
  **`gateway.networking.k8s.io/v1`** GVK, and TCPRoute only reaches `v1` in bundle 1.6;
  1.5.1 serves `v1alpha2` only.
- **Do not treat `GatewayClass.status.supportedFeatures` as evidence that TCPRoute
  works** — Cilium lists `TCPRoute` there either way, because the check runs against its
  compiled-in scheme rather than the installed CRD. Test the actual CRD instead.
- **Re-check Cilium's own `gateway-api` dependency before bumping the bundle** —
  `curl -s .../cilium/<ver>/go.mod | grep gateway-api`. Running ahead of the controller
  is the failure this pin exists to prevent.
- **Restart the Cilium operator after bumping the bundle** —
  `kubectl -n kube-system rollout restart deploy/cilium-operator`. Cilium discovers
  optional Gateway API CRDs *once at startup* with a version-exact check, so a running
  operator ignores newly installed CRDs; the symptom is an empty route `status` with
  every Gateway listener `Programmed` and the port refusing connections.
- **Remember the CRD Kustomization is `prune: true`** — a bundle version that drops a
  CRD deletes it from the cluster. 1.6.1 only *adds* (`xbackends`), but a future bump
  may not.

- **An HTTPRoute with no `timeouts` gets Envoy's 15s route timeout.** Cilium only writes
  `route.timeout` when `timeouts.request` or `timeouts.backendRequest` is set, and Envoy's
  default for an unset value is 15s, so any single request slower than that returns 504.
  Set `timeouts.request` on a route that serves long uploads or slow responses
  (`openspeedtest` uses `60s`). Envoy streams bodies; the Gateway adds no body-size cap.

- **Keep `rollOutCiliumPods`, `operator.rollOutPods` and `envoy.rollOutPods` on.** On a values
  change the chart rewrites only `cilium-config`, and running agents keep their startup
  config: before #238 a values change touched the ConfigMap and nothing else. These add a configmap checksum to each pod template, so a config change rolls the
  pods (two nodes at a time). Without them, BPF masquerade sat in the ConfigMap while every
  agent kept logging "Falling back to legacy host routing" (#207). The
  Gateway API CRD case above is different: the config does not change there, so the
  operator still needs a manual restart.

## Verify

```bash
# ALPN actually negotiated
curl -v --http2 https://<host>/ 2>&1 | grep -i alpn

# TCPRoute really served at v1 (not just claimed in supportedFeatures)
mise exec -- kubectl get tcproutes.v1.gateway.networking.k8s.io -A

# MTU end to end on a node
mise exec -- talosctl get links -o yaml | grep -iE 'id:|mtu:'
```
