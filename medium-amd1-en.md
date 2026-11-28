# Building a K8s Cluster on AMD GPUs

> **Instance types**: 2× CPU `s-4vcpu-8gb` (4 vCPU/8 GiB, DO-Regular); 2× GPU `gpu-mi325x8-2048gb-fabric-contracted` (160 vCPU/1.26 TiB, 8× AMD MI325 + 8× ConnectX 400G fabric NICs).
> The medium-amd series: as-built records of a **self-managed** K8s learning cluster on DO sfo2 (kubeadm, not DOKS).
> **medium-amd1.md = the final, from-scratch reproduction** (the whole build was re-run end to end; every as-built value below is from this run).
>
> **Highlights** — what this single build accomplishes:
>
> 1. **Cilium native routing + DO fabric STATIC routes**: Pod packets ride the VPC with zero encapsulation (no VXLAN, no kube-proxy; eBPF handles Service/NodePort/SNAT entirely) — Chapters 1/2
> 2. **Full AMD GPU stack**: device plugin (`amd.com/gpu`) + vLLM 8-GPU TP inference verified end to end — Chapter 3
> 3. **Two-layer RDMA exposure**: baseline device injection (`rdma/fabricN` device trio) + exclusive fabric NIC mounting (Multus + host-device), both layers used together, including the verified 300s capacity-zero/allocation-retention behavior model — Chapter 4
> 4. **Link-local fabric design**: aligned with the official DOKS model (fe80:: only, GID-based addressing); NIC behavior is identical on host and inside Pods — 1.6/4.4

## Table of Contents

- [1. Base Environment](#1-base-environment)
  - [1.1 VPC & Address Plan](#11-dedicated-vpc-self-managed-k8s-vpc) / [1.2 Firewall](#12-firewall-rs-sfo2-cluster) / [1.3 Node Creation](#13-node-creation-2-cpu--2-gpu) / [1.4 Firewall Attachment](#14-attach-firewall-put-the-4-nodes-behind-rs-sfo2-cluster) / [1.5 Routing Table & Connectivity](#15-routing-table-analysis--connectivity-tests) / [1.6 RDMA Network](#16-gpu-node-rdma-nic-configuration--testing) / [1.7 Bootstrap Route](#17-pod-cidr-bootstrap-route-the-droplet-side-prerequisite-of-native-routing)
- [2. Cluster Build (kubeadm + Cilium + Native Routing)](#2-cluster-build-kubeadm--cilium--native-routing)
  - [2.1 Overall Plan](#21-overall-plan) / [2.2 Node Environment](#22-node-base-environment--bootstrap-route) / [2.3 init + Cilium](#23-kubeadm-init--cilium-install) / [2.4 join + routes + verification](#24-worker-join--static-routes--verification) / [2.5 Routing Table Inspection](#25-node-routing-table-inspection-the-native-mode-shape) / [2.6 Communication Tests](#26-app-deployment--communication-verification)
- [3. GPU Node Setup (AMD MI325)](#3-gpu-node-setup-amd-mi325)
  - [3.1 Plan](#31-plan) / [3.2 Node Labels](#32-node-labels--taints) / [3.3 AMD device plugin](#33-amd-device-plugin-deployment) / [3.4 Verification](#34-verification)
- [4. RDMA Device & Multi-NIC Exposure](#4-rdma-device--multi-nic-exposure)
  - [4.1 Baseline Plan](#41-baseline-plan-rdma-shared-device-plugin) / [4.2 Baseline Deployment](#42-baseline-deployment) / [4.3 Baseline Verification](#43-baseline-verification) / [4.4 Exclusive fabric NIC Usage: Multus + NAD](#44-exclusive-fabric-nic-usage-multus--nad-host-device) / [4.5 Joint Test](#45-joint-test-gpu--rdma)
- [Appendix: Cluster End State / Links](#appendix-links)

---

## 1. Base Environment

Technical approach: **Cilium native routing** — Pod packets leave unencapsulated with
their raw IPs onto the VPC fabric. STATIC subnet routes deliver them (destination side)
and the registered CIDR legitimizes the source address (source side). MTU 1500, zero
encapsulation overhead. Three platform-side dependencies (all verified to work on DO):

1. **One Pod-CIDR STATIC route per node** — target must be a droplet (subnet targets are reserved for DO-managed clusters)
2. **Cloud firewall allowing VPC UDP** — cross-node Pod UDP is unencapsulated; a missed rule is silent packet loss
3. **A bootstrap route on the droplet** — hands Pod-CIDR traffic to the VPC gateway

### 1.1 Dedicated VPC: self-managed-k8s-vpc

**CIDR planning**:

- VPC ranges cannot overlap across regions (account-level constraint) — survey the whole account before choosing
- Selected **VPC 10.112.0.0/20**, **Pod 10.200.0.0/16**, **Service 10.96.0.0/16**

Survey command:

```bash
TOKEN=$(python3 -c "import yaml; print(yaml.safe_load(open('$HOME/.config/doctl/config.yaml'))['access-token'])")
curl -sS -H "Authorization: Bearer $TOKEN" "https://api.digitalocean.com/v2/vpcs?per_page=100"
```

Planning inputs:

| Category | Range | Owner |
|----------|-------|-------|
| Account VPCs (21) | 10.100–134, /20 each | Per-region defaults + kserve/lab + this cluster |
| DO anchor range | 10.46.0.0/16 | Secondary address on sfo2 droplet eth0 |
| DO reserved ranges | 10.244/16, 10.245/16, 10.246/24, 10.229/16 | Reserved in all regions |
| This cluster's RDMA rails | 8 independent links, link-local only (1.6) | GPU node NIC-to-NIC |

Selections:

| Item | Value | Rationale |
|------|-------|-----------|
| Pod CIDR | **10.200.0.0/16** | RFC1918; not in used/reserved ranges; no overlap with this VPC's subnet |
| Service CIDR | **10.96.0.0/16** | Never on the wire; safe as long as it overlaps no real range |
| Per-node allocation | kubernetes IPAM: /24 per node | /16 holds 256 nodes |
| Dual stack | Disabled | — |

VPC as-built:

| Item | Value |
|------|-------|
| VPC | **self-managed-k8s-vpc**, sfo2 |
| VPC ID | `574c8e03-1f0b-4a3b-80f6-9d6983652095` |
| Range | **10.112.0.0/20** |
| Default subnet | `62c80b70-178a-4031-be3f-fdc15eff3e71` |

```bash
# Create the VPC
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  "https://api.digitalocean.com/v2/vpcs" \
  -d '{"name":"self-managed-k8s-vpc","region":"sfo2","ip_range":"10.112.0.0/20"}'

# Confirm the default subnet
curl -sS -H "Authorization: Bearer $TOKEN" \
  "https://api.digitalocean.com/v2/vpcs/574c8e03-1f0b-4a3b-80f6-9d6983652095/subnets"
```

> When creating droplets later, use `--vpc-uuid 574c8e03-1f0b-4a3b-80f6-9d6983652095`.

### 1.2 Firewall: rs-sfo2-cluster

Scope: **eth0 (public) and eth1 (VPC) only** — the RDMA NICs (eth2–eth9, separate fabric) are unaffected.

Rules: allow everything from the VPC range (tcp/udp/icmp — full UDP is a prerequisite
of native routing) + tcp/icmp from the home egress IP; outbound fully open.

```bash
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  "https://api.digitalocean.com/v2/firewalls" \
  -d '{
  "name": "rs-sfo2-cluster",
  "inbound_rules": [
    {"protocol":"tcp","ports":"1-65535","sources":{"addresses":["10.0.0.0/8"]}},
    {"protocol":"udp","ports":"1-65535","sources":{"addresses":["10.0.0.0/8"]}},
    {"protocol":"icmp","ports":"0","sources":{"addresses":["10.0.0.0/8"]}},
    {"protocol":"tcp","ports":"1-65535","sources":{"addresses":["*.*.*.*"]}},
    {"protocol":"icmp","ports":"0","sources":{"addresses":["*.*.*.*"]}}
  ],
  "outbound_rules": [
    {"protocol":"tcp","ports":"1-65535","destinations":{"addresses":["0.0.0.0/0","::/0"]}},
    {"protocol":"udp","ports":"1-65535","destinations":{"addresses":["0.0.0.0/0","::/0"]}},
    {"protocol":"icmp","ports":"0","destinations":{"addresses":["0.0.0.0/0","::/0"]}}
  ]
}'
# → firewall id = 8d67ff83-af00-4697-9df6-b8fc19ef51f1
```

API notes: `ports` does not accept "all" (use `1-65535`); explicit attachment caps at
10 droplets (workaround: attach by tag `POST /v2/firewalls/{id}/actions/add_tags`, works across regions).

### 1.3 Node Creation (2 CPU + 2 GPU)

Size/image query: `medium-labs/query-sizes-images.sh` (available sizes / Ubuntu 24.04
image / GPU base image). Key values: `s-4vcpu-8gb`, image `255376831`
(ubuntu-24-04-x64), GPU image `252246858` (gpu-amd-base, ROCm stack).

```bash
# CPU
create() {
  curl -sS -X POST "https://api.digitalocean.com/v2/droplets" \
    -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
    -d "{\"name\":\"$1\",\"region\":\"sfo2\",\"size\":\"s-4vcpu-8gb\",\"image\":255376831,
         \"vpc_uuid\":\"574c8e03-1f0b-4a3b-80f6-9d6983652095\",
         \"ssh_keys\":[55531023],\"tags\":[\"rs-test\"]}"
}
create rs-sfo2-k8s0
create rs-sfo2-k8s1

# GPU (server field pins the physical host)
# k8s2: server=sfo2node2327, name=rs-sfo2-k8s2-mi325x8
# k8s3: server=sfo2node2313, name=rs-sfo2-k8s3-mi325x8
# size=gpu-mi325x8-2048gb-fabric-contracted, image=252246858
```

as-built:

| Node | Role | Droplet ID | Public IP | VPC IP | Hardware |
|------|------|-----------|-----------|--------|----------|
| rs-sfo2-k8s0 | control-plane | 624196332 | 143.110.194.1 | 10.112.0.2 | 4C/8G |
| rs-sfo2-k8s1 | worker | 624196333 | 206.189.167.211 | 10.112.0.3 | 4C/8G |
| rs-sfo2-k8s2-mi325x8 | worker (GPU) | 624196338 | 165.227.5.179 | 10.112.0.4 | 160C/1280G / 8× MI325 |
| rs-sfo2-k8s3-mi325x8 | worker (GPU) | 624196341 | 104.248.209.137 | 10.112.0.5 | same |

OS versions:

| | OS | Kernel | GPU stack |
|---|-----|--------|--------|
| CPU nodes | Ubuntu 24.04.5 | 6.8.0-149 | — |
| GPU nodes | Ubuntu 24.04.5 | 6.8.0-147 | ROCm 10.0.0-4 / amdgpu 7.1.3 |

### 1.4 Attach Firewall

```bash
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  "https://api.digitalocean.com/v2/firewalls/8d67ff83-af00-4697-9df6-b8fc19ef51f1/droplets" \
  -d '{"droplet_ids":[624196332,624196333,624196338,624196341]}'
```

### 1.5 Routing Table Analysis & Connectivity Tests

Bare routing table (identical on all four; GPU nodes additionally have eth2–eth9, omitted):

```
default via <public gateway> dev eth0          ← public internet (including RFC1918 destinations)
10.46.0.0/16 dev eth0                         ← DO anchor range
10.112.0.0/20 dev eth1                        ← VPC local subnet (directly connected)
<public IP subnet>/{20~21} dev eth0           ← public neighbor range
```

Connectivity tests:

| Test | Result |
|------|--------|
| Public ping / HTTPS | ✓ RTT 1.5–1.9 ms / 301 |
| eth1 cross-ping (12 directions) | ✓ all pass |
| VPC gateway / resolver | ✓ reachable |

VPC gateway:

```bash
curl 169.254.169.254/metadata/v1/interfaces/private/0/ipv4/gateway   # → 10.112.0.1
```

- Gateway = first usable address of the VPC range (.1, verified)
- Answers ping — usable for troubleshooting
- Role: the subnet attachment point of the fabric's internal router (next hop for
  inter-subnet / peering / STATIC-routed traffic); does not handle internet egress

### 1.6 GPU Node RDMA NIC Configuration & Testing

GPU node eth2–eth9 = 8× ConnectX VF (mlx5_0–7):

| Item | Value |
|------|-------|
| Driver | `mlx5_core` (DKMS): 24.10-5.1.6 |
| RDMA stack | Mellanox OFED 2410mlnx54 |
| NIC naming | eth2–eth9 (mlx5); eth0/eth1 are virtio |

Rail-only layout: one independent link per NIC, node-to-node NIC-to-NIC. MTU 4200.

**Addressing: IPv6 link-local only (aligned with the DOKS model)** — no IPv4 on the
fabric at all; once the interfaces are up the kernel auto-generates fe80::. The RDMA
data plane uses GID addressing (RoCEv2) and does not depend on L3 IPv4; when a NIC is
moved wholesale into a Pod (4.4) there are no addresses to flush, so host-side and
in-Pod behavior are identical.

> Evolution note: the fabric was first configured with IPv4 rails (192.168.5x.0/24
> per rail; `90-roce-fabric-rs-sfo2-k*.yaml` kept for the record). After discovering
> that host-device moves flush IPv4 (4.4), it was switched to link-local — link-layer
> behavior (rail4 down) was identical under both schemes.

Config: `medium-labs/90-roce-fabric-ll-rs-sfo2-k8s2.yaml` / `90-roce-fabric-ll-rs-sfo2-k8s3.yaml`.

| Rail | mlx5 | Iface | k8s2 fe80:: (suffix) | k8s3 fe80:: (suffix) |
|------|------|-------|---------------------|---------------------|
| 1 | mlx5_0 | eth2 | 5000:e6ff:fe8f:4744 | 7c8c:9ff:fe5e:4f38 |
| 2 | mlx5_1 | eth3 | 5000:e6ff:feb9:16be | 7c8c:9ff:fe5e:59e0 |
| 3 | mlx5_2 | eth4 | e09d:73ff:fe8f:6664 | e09d:73ff:fe8f:cf02 |
| 4 | mlx5_3 | eth5 | e09d:73ff:fe8f:672c | e09d:73ff:fe8f:cde2 |
| 5 | mlx5_4 | eth6 | 5000:e6ff:fe9c:5116 | e09d:73ff:fe8f:cf9a |
| 6 | mlx5_5 | eth7 | 7c8c:9ff:fe5e:4f48 | 5000:e6ff:fe9c:50f6 |
| 7 | mlx5_6 | eth8 | 5000:e6ff:feb9:16c6 | a088:c2ff:fe74:de72 |
| 8 | mlx5_7 | eth9 | 5000:e6ff:fe48:4e3c | 5000:e6ff:feb9:16ce |

```bash
scp medium-labs/90-roce-fabric-ll-rs-sfo2-k8s2.yaml root@<k8s2>:/etc/netplan/90-roce-fabric.yaml
scp medium-labs/90-roce-fabric-ll-rs-sfo2-k8s3.yaml root@<k8s3>:/etc/netplan/90-roce-fabric.yaml
chmod 600 /etc/netplan/90-roce-fabric.yaml && netplan apply
# netplan essentials: only dhcp4/6: false + mtu 4200, no addresses → link-local auto-generated
```

Verification:

| Item | Result |
|------|--------|
| Device state | 8× ACTIVE, eth2–9 UP (fe80:: only, MTU 4200) |
| Per-rail ping (`ping -6 -I ethN <peer fe80::>`) | 7 rails pass; rail4 (eth5) fails — same as the IPv4 era, a link-layer issue |
| MTU 4200 | ✓ |

> Link-local properties: not routable — ping must name the source interface (`-I`);
> the mere existence of fe80:: is a link-health probe (it only appears when the
> interface is up and NDP works).

**Userspace interface modules** — the gpu-amd-base image loads only the modules RDMA
communications need; two "userspace interface" modules must be added by hand (missing
one → the corresponding char device under `/dev/infiniband/` is absent → the device
plugin later registers 0 devices, see 4.2):

| Kernel module | Device nodes | Purpose |
|---------------|--------------|---------|
| `ib_uverbs` (loaded with mlx5_ib) | `uverbs0~7` | verbs API entry (QP/MR/post_send) |
| **`rdma_ucm`** | `rdma_cm` | userspace connection management (RDMA connection setup / address resolution) |
| **`ib_umad`** | `umad0~7` | userspace MAD (subnet management / performance query tools) |

```bash
# Run once on each GPU node (and persist across reboots)
ssh root@$gpu_ip 'modprobe rdma_ucm && modprobe ib_umad && \
  printf "rdma_ucm\nib_umad\n" > /etc/modules-load.d/rdma-devs.conf'
# Self-check: ls /dev/infiniband/ → uverbs0~7 + rdma_cm + umad0~7 all present
```

### 1.7 Pod-CIDR Bootstrap Route (the droplet-side prerequisite of native routing)

Pod-CIDR traffic must be handed to the VPC gateway for fabric delivery; each droplet
needs a bootstrap route.

| Approach | How | Trade-off |
|----------|-----|-----------|
| **Hand-written netplan** (chosen) | `/etc/netplan/99-pod-route.yaml` | Covers only the Pod CIDR; independent of VPC state |
| Peering auto-injection | Create a VPC peering → vendor script injects RFC1918 | Zero config but coupled to VPC state |

Config file: `medium-labs/99-pod-route.yaml`; distribution and execution happen in
2.2 (all four nodes in parallel, batched with node-setup). Resulting route:

```
10.200.0.0/16 via 10.112.0.1 dev eth1 proto static metric 101
```

---

## 2. Cluster Build (kubeadm + Cilium + Native Routing)

### 2.1 Overall Plan

| Item | Decision | Rationale |
|------|----------|-----------|
| K8s version | v1.36 (pkgs.k8s.io) | apt-mark hold pins it |
| init | `--skip-phases=addon` + CoreDNS re-added | kube-proxy not deployed |
| Pod CIDR | 10.200.0.0/16, IPAM `kubernetes` mode | Cilium consumes Node.podCIDR, single allocator |
| Service CIDR | 10.96.0.0/16 | 1.1 planning value |
| CNI | Cilium 1.20.5, `routingMode=native` | Chapter 1 approach |
| kube-proxy | Not deployed, `kubeProxyReplacement=true` | eBPF takes over Services |
| node-ip | eth1 address injected via kubeadm config | DO dual-NIC; write it correctly at the source |

Native-mode prerequisite checklist:

| # | Prerequisite | Status |
|---|--------------|--------|
| ① | Pod CIDR ⊆ RFC1918 | ✓ |
| ② | Pod CIDR ∩ VPC subnet = ∅ | ✓ |
| ③ | One droplet-target STATIC route per node (matching the actual Pod /24) | ✓ (2.4) |
| ④ | Cloud firewall allows VPC UDP | ✓ (1.2/1.4) |
| ⑤ | Droplet-side bootstrap route | ✓ (1.7) |

> Rollback: `routingMode=tunnel` only needs a helm value change + rollout restart.

### 2.2 Node Base Environment + Bootstrap Route

> ⚠️ Reproduction note: running node-setup immediately after droplet creation can hit
> cloud-init's apt lock ("Could not get lock /var/lib/apt/lists/lock") and kubeadm
> silently fails to install. Confirm `fuser /var/lib/apt/lists/lock` is empty or
> `which kubeadm` succeeds before continuing.

```bash
# node-setup.sh (kubeadm/containerd/sysctl), four nodes in parallel
for ip in <4 public IPs>; do
  scp medium-labs/node-setup.sh root@$ip:/root/
  ssh root@$ip 'bash /root/node-setup.sh' &
done; wait

# Bootstrap route (1.7), one per node
for ip in <4 public IPs>; do
  scp medium-labs/99-pod-route.yaml root@$ip:/etc/netplan/99-pod-route.yaml
  ssh root@$ip 'chmod 600 /etc/netplan/99-pod-route.yaml && netplan apply'
done
```

### 2.3 kubeadm init + Cilium Install

```bash
# init (config: medium-labs/kubeadm-init-sfo2.yaml)
scp medium-labs/kubeadm-init-sfo2.yaml root@<k8s0>:/root/
ssh root@<k8s0> '
  kubeadm init --config /root/kubeadm-init-sfo2.yaml --skip-phases=addon
  kubeadm init phase addon coredns --config /root/kubeadm-init-sfo2.yaml
  kubeadm token create --print-join-command'

# Local kubeconfig
scp root@<k8s0>:/etc/kubernetes/admin.conf ~/.kube/k8s-learning/config
sed -i 's|https://10.112.0.2:6443|https://143.110.194.1:6443|' ~/.kube/k8s-learning/config

# Cilium (values: medium-labs/cilium-values-sfo2.yaml — first install does NOT include
# customConf; that flag is appended via overlay in 4.4 before Multus)
helm install cilium cilium/cilium --version 1.20.5 -n kube-system \
  -f medium-labs/cilium-values-sfo2.yaml
```

**Cilium tolerations**: the values file sets `operator: Exists` (broad tolerance) —
the CNI agent must run on every node and must tolerate arbitrary taints. Listing
tolerations one by one (only specific keys) loses the default control-plane tolerance
and triggers the agent-not-ready taint deadlock: agent absent → Cilium taints the node
→ the DS doesn't tolerate it → agent never scheduled (DESIRED=0). See 3.2.

### 2.4 Worker join + STATIC routes + Verification

```bash
# Join config generation (node-ip must be right — a bare join uses the public IP)
bash medium-labs/gen-join-configs.sh <token> <caCertHash>
# scp to each node, then kubeadm join --config

# STATIC routes (reads Node.podCIDR, deletes stale, recreates; idempotent)
bash medium-labs/sync-pod-routes.sh
```

IPAM uses `kubernetes` mode — Cilium directly consumes Node.spec.podCIDR (single
allocator); Node.podCIDR is the single source of truth.

Verification:

| Test | Result |
|------|--------|
| Cross-node Pod ping (12 directions) | ✓ |
| MTU 1500 | ✓ |
| DNS | ✓ |
| 4 nodes INTERNAL-IP | ✓ all 10.112.0.x |
| iptables: no kube-proxy chains | ✓ (no KUBE-SERVICES/NAT/SEP; only kubelet's own KUBE-FIREWALL, which is normal) |

### 2.5 Node Routing Table Inspection (the native-mode shape)

Example, k8s1:

```
default via 206.189.160.1 dev eth0
10.46.0.0/16 dev eth0
10.112.0.0/20 dev eth1
206.189.160.0/20 dev eth0
10.200.0.0/16 via 10.112.0.1 dev eth1  proto static metric 101     ← bootstrap route
10.200.1.0/24 via 10.200.1.115 dev cilium_host proto kernel         ← local pods
10.200.1.115 dev cilium_host proto kernel scope link               ← cilium_host
```

Routing decisions:

| Destination | Match | Path |
|-------------|-------|------|
| Local pods | `/24 via cilium_host` | cilium_host → eBPF → Pod |
| Remote pods | `/16 via 10.112.0.1` | eth1 → VPC gateway → fabric STATIC → peer |
| VPC / public | bare state | eth1 directly / eth0 default |

There is **no route for any other node's Pod CIDR** in the node routing table — all
remote routing lives in the fabric's STATIC routes.

### 2.6 App Deployment & Communication Verification

Deploy `medium-labs/myapp.yaml` (4-replica Deployment + NodePort Service 30080):

```bash
kubectl apply -f medium-labs/myapp.yaml
kubectl wait --for=condition=Ready pod -l app=myapp --timeout=120s
```

Observed spread: k8s1×1, k8s2-G×2, k8s3-G×1 (across 3 workers) — *with the GPU taint
not yet applied the spread differs per run; the four scenarios below were tested
across nodes with a helper pod where needed.*

#### Scenario ① Pod → Pod (cross-node)

```bash
kubectl exec <pod-a> -- wget -qO- -T 3 http://<pod-b-ip>:8888/
```

Datapath hop by hop:

```
Pod A sends → eth0 (Pod netns)
  → lxc (host side) → cil_from_container (TCX eBPF)
    ipcache lookup: remote destination → no encapsulation (native mode)
  → cilium_host → kernel forward
  → route: 10.200.0.0/16 via 10.112.0.1 dev eth1 (bootstrap route)
  → eth1 → VPC gateway 10.112.0.1
  → DO fabric STATIC route lookup: 10.200.x.0/24 → do:droplet:<peer ID>
  → peer eth1 → eBPF ipcache lookup (identity + policy)
  → bpf_redirect → peer Pod's lxc → Pod B eth0
```

Key: the fabric's STATIC routes do cross-node delivery + source legitimization;
the node routing table carries no remote CIDRs.

#### Scenario ② Pod → ClusterIP

```bash
kubectl exec <pod-a> -- wget -qO- -T 3 http://<clusterIP>/
```

Datapath hop by hop:

```
Pod A sends to the ClusterIP (e.g. 10.96.x.x:80)
  → lxc → cil_from_container (TCX eBPF)
    LB map lookup: "10.96.x.x:80 is a Service" → pick an endpoint
    DNAT: 10.96.x.x:80 → 10.200.x.y:8888 (real backend Pod IP)
  → destination is now a Pod IP → follow Scenario ① to the peer
  → return path: the peer answers from its own Pod IP
    conntrack remembers the DNAT → Pod A receives source = backend Pod IP
    (Cilium's conntrack map, not kernel netfilter)
```

Key: ClusterIP is an eBPF illusion (LB map + DNAT); it never touches the wire. After
DNAT it is plain Pod-to-Pod.

#### Scenario ③ Internet → NodePort

```bash
for ip in 143.110.194.1 206.189.167.211 165.227.5.179 104.248.209.137; do
  echo "$ip:30080 → $(curl -sS -o /dev/null -m 5 -w '%{http_code}' http://$ip:30080 2>/dev/null)"
done
```

Datapath hop by hop:

```
External client → node public IP:30080
  → eth0 → cil_from_netdev (TCX eBPF)
    nodePort.addresses matches the public IP → NodePort logic claims the packet
    LB map lookup: DNAT → backend Pod IP:8888
  → post-DNAT destination is a Pod IP:
    same node → bpf_redirect direct (no eth1)
    other node → follow Scenario ① (bootstrap route → fabric STATIC)
  → return: peer's answer → eBPF reverse-DNAT (source = node public IP:30080) → client
```

Key: no kube-proxy — eBPF handles NodePort right at the eth0 TCX attach point; the
public IP must be in `nodePort.addresses` (DO's dual eth0 address triggers the
"prefer private" mis-selection of the public IP).

#### Scenario ④ Pod → Internet

```bash
kubectl exec <pod> -- wget -qO- -T 5 http://ifconfig.me    # egress IP
kubectl exec <pod> -- nslookup -timeout=3 digitalocean.com  # DNS
```

Datapath hop by hop:

```
Pod sends to an external IP (e.g. 1.1.1.1)
  → lxc → cil_from_container (TCX eBPF)
    ipcache lookup: destination outside the cluster → forward to host stack (no encapsulation)
  → cilium_host → kernel forward
  → route: default via <public gateway> dev eth0
    (the 10.200.0.0/16 bootstrap route doesn't match — destination not in the Pod CIDR)
  → SNAT (MASQUERADE): source 10.200.x.y → node public IP
    Cilium IPTables mode (cilium-dbg status: Masquerading: IPTables)
  → eth0 out to the internet
  → return: public gateway → node → conntrack reverse-SNAT → Pod IP
    → 10.200.x.0/24 via cilium_host → eBPF → Pod
```

Key: **a Pod's public identity = the node's public IP** (SNAT out, conntrack back).
SNAT is the last step of the forwarding path (after eBPF verdict and kernel routing,
just before the NIC); the Pod IP stays in the routing decision throughout.

Observed: egress IP = node public IP (e.g. a Pod on k8s2 egresses as 165.227.5.179); DNS resolution normal.

#### Test summary

| Path | Tests | Result |
|------|-------|--------|
| Pod → Pod (cross-node) | cross-node wget | ✓ |
| Pod → ClusterIP | 1 group | ✓ |
| Internet → NodePort | 4 public IPs | ✓ HTTP 200 ×4 |
| Pod → Internet | HTTP / DNS / egress IP | ✓ |

---

## 3. GPU Node Setup (AMD MI325)

This chapter uses the **AMD device plugin** approach (count-based allocation of the
`amd.com/gpu` extended resource, isomorphic to basic1's NVIDIA device plugin).
Zero node-side configuration — ROCm userspace libraries live in the container image;
the host needs only the kernel driver + /dev/kfd.

### 3.1 Plan

**The fundamental AMD vs NVIDIA difference**:

| | NVIDIA (basic1.md) | AMD MI325 (this chapter) |
|---|-------------------|---------------------------|
| Device nodes | /dev/nvidia0 + /dev/nvidiactl + /dev/nvidia-uvm | **only /dev/kfd** |
| Driver injection | nvidia-container-toolkit required (host drivers mounted into the container) | **ROCm libs ship in the container image**; host needs kernel driver + /dev/kfd only |
| Device plugin | NVIDIA device plugin (nvidia.com/gpu) | AMD device plugin (amd.com/gpu) |
| Using GPUs in a Pod | runtimeClassName: nvidia + nvidia.com/gpu: 1 | amd.com/gpu: 1 + ROCm image (no runtimeClass) |

Decisions:

| Item | Decision | Rationale |
|------|----------|-----------|
| Device plugin | ROCm official k8s-device-plugin (DaemonSet) | Symmetric with basic1's NVIDIA approach |
| GPU Pod image | rocm/pytorch (off-the-shelf tooling) | Ships rocm-smi / PyTorch / HIP |
| Taint | Applied (single-task exclusive GPU nodes) | Learning cluster, one job per node |
| Labels | gpu-vendor=amd + gpu-count=8 + gpu-model=mi325 | For scheduler selectors |

### 3.2 Node Labels & Taints

**Before adding taints, Cilium's toleration must be in place** — custom `tolerations`
override the defaults; you must use `operator: Exists` (broad tolerance), not an
itemized list (losing the control-plane tolerance + triggering the agent-not-ready
taint deadlock: agent absent → Cilium taints → DS doesn't tolerate → never scheduled).
Already configured in `cilium-values-sfo2.yaml`.

```bash
# Labels
kubectl label node rs-sfo2-k8s2-mi325x8 gpu-vendor=amd gpu-count=8 gpu-model=mi325
kubectl label node rs-sfo2-k8s3-mi325x8 gpu-vendor=amd gpu-count=8 gpu-model=mi325

# Taints (Cilium toleration already in place)
kubectl taint node rs-sfo2-k8s2-mi325x8 gpu=amd:NoSchedule
kubectl taint node rs-sfo2-k8s3-mi325x8 gpu=amd:NoSchedule
```

| Layer | Label/Taint | Consumer |
|-------|-------------|----------|
| Vendor | `gpu-vendor=amd` | device plugin / workload nodeSelector |
| Model | `gpu-model=mi325` | model-targeted scheduling |
| Count | `gpu-count=8` | informational |
| Taint | `gpu=amd:NoSchedule` | GPU Pods must tolerate; Cilium already does (operator: Exists) |

### 3.3 AMD device plugin Deployment

Config: `medium-labs/amd-device-plugin.yaml` (DaemonSet, based on the ROCm official
[k8s-device-plugin](https://github.com/ROCm/k8s-device-plugin) v1.31.0.12).

```bash
kubectl apply -f medium-labs/amd-device-plugin.yaml
```

Difference vs the NVIDIA device plugin: **no node-side configuration at all** (no
toolkit, no custom runtime) — ROCm userspace libraries live in the container image;
the host needs only kernel driver + /dev/kfd (already in the gpu-amd-base image). The
plugin mounts /sys to enumerate GPUs and registers the `amd.com/gpu` extended resource.

Verification:

```bash
kubectl describe node rs-sfo2-k8s2-mi325x8 | grep amd.com/gpu
# → amd.com/gpu: 8
```

### 3.4 Verification: GPU Pod Availability

Deploy `medium-labs/qwen-mi325.yaml` (vLLM on 8× MI325, Qwen3-8B) as the end-to-end check:

```bash
kubectl apply -f medium-labs/qwen-mi325.yaml
kubectl wait --for=condition=Ready pod -l app=qwen --timeout=600s
```

Results:

| Item | Result |
|------|--------|
| `amd.com/gpu: 8` allocation | ✓ (Pod landed on rs-sfo2-k8s2-mi325x8, all 8 GPUs allocated) |
| NCCL init | ✓ (world_size=8, rank 0–7, backend=nccl) |
| vLLM model load | ✓ (Qwen3-8B, tensor_parallel_size=8) |
| `GET /v1/models` | ✓ returns Qwen/Qwen3-8B |
| `POST /v1/chat/completions` | ✓ inference works (prompt 13 / completion 50 tokens) |

Datapath: public → NodePort 30800 → eBPF → DNAT → GPU Pod → /dev/kfd → MI325 ×8

Config files: `medium-labs/qwen-mi325.yaml` (vLLM server),
`medium-labs/test-server.yaml` (dev/debug container).

---

## 4. RDMA Device & Multi-NIC Exposure

> Building on 1.6 (RDMA fabric ready) and Chapter 3 (GPU layer) — this chapter answers
> "how does a Pod obtain RDMA capability", the last step toward cross-node
> GPUDirect RDMA / multi-rail NCCL.

**RDMA applications (NCCL/RCCL) need three things in the container** — the common
starting point of this chapter:

1. **RDMA char devices** (uverbs/rdma_cm/umad under `/dev/infiniband/`) — the verbs
   API entry, creating QPs/MRs and other RDMA resources
2. **Ethernet interfaces** (the fabric NICs carrying RoCE) — the physical egress of
   RDMA packets; network attributes such as IP/MTU/GID are defined at this layer
3. **An out-of-band TCP control channel** — inter-rank bootstrap / connection-info
   exchange (in practice the Pod's Cilium eth0 or the node's eth1), unused once the
   data plane is up

The chapter has two parts in dependency order — **4.1–4.3 are the mandatory baseline,
4.4 is the optional exclusive-NIC layer**:

**Baseline (4.1–4.3): RDMA device injection.** The RDMA Shared Device Plugin
registers the char devices under `/dev/infiniband/` as the `rdma/fabricN` extended
resource; when a Pod requests it, kubelet injects the uverbs trio. Without this layer
there are no uverbs devices in the Pod at all and no RDMA is possible — it is the
mandatory prerequisite of every RDMA Pod. After injection, RDMA packets still egress
through the **host's** fabric NICs: the NICs don't move, and multiple Pods can share
them (rdmaHcaMax accounting).

**Exclusive NIC (4.4): fabric wholesale mounting.** Multus + host-device moves a
host fabric NIC **wholesale** into the Pod netns, giving the Pod full control
(including MTU/link attributes; the annotation alias renames it). The cost is natural
exclusivity: one NIC in one Pod at a time, and the NIC disappears from the host
netns (impact on the baseline's capacity: the side-effect section in 4.4).

**Architecture position**:

```
Chapter 1:  RDMA fabric config (IP/MTU/connectivity)        ← network layer
Chapter 3:  AMD GPU device plugin (amd.com/gpu)            ← GPU layer
Chapter 4:  RDMA device injection (baseline) + exclusive   ← this chapter
            fabric NIC mounting (optional)
Next:       cross-node NCCL multi-rail bandwidth tests     ← application layer
```

### 4.1 Baseline Plan: RDMA Shared Device Plugin

**Choice**: Mellanox [k8s-rdma-shared-dev-plugin](https://github.com/Mellanox/k8s-rdma-shared-dev-plugin)
(DaemonSet + ConfigMap, custom resource names, each device shareable by N Pods).

**Configuration design**:

| Item | Decision | Rationale |
|------|----------|-----------|
| Resource names | `rdma/fabric0` – `rdma/fabric7` | Aligned with 1.6's rails; NCCL multi-rail affinity can request per rail |
| Shares | `rdmaHcaMax: 100` | Each NIC shareable by 100 Pods; requesting N only consumes N accounting IDs — the injected devices are identical |
| Scope | All 8 rails registered (incl. rail4) | rail4's link is down (1.6); registering is harmless — RDMA P2P may still be worth a try |
| Nodes | GPU nodes only (nodeSelector `gpu-vendor=amd`) | RDMA NICs exist only there |
| Toleration | `gpu` key | GPU nodes are tainted |

**Injection semantics**: a Pod requests `rdma/fabricN: 1`; kubelet (via the plugin's
Allocate) injects the trio `/dev/infiniband/uverbsN + rdma_cm + umadN` (rwm) — that
rail's verbs device plus the global connection-management/MAD devices, exactly the
userspace interfaces NCCL/GPUDirect RDMA needs.

### 4.2 Baseline Deployment

Config: `medium-labs/rdma-shared-device-plugin.yaml` (ConfigMap + DaemonSet).

**Host prerequisite**: the `/dev/infiniband/` trio complete (done in 1.6 — the
userspace interface modules `rdma_ucm`/`ib_umad` loaded and persisted). The plugin
validates all three char devices per RDMA device when registering (source:
`requiredRdmaDevices`); any one missing → that device is rejected → the resource
registers with capacity 0.

The ConfigMap's `configList` registers one entry per rail from 1.6 (`ifNames` matches
**host NIC names**):

```json
{"resourceName": "fabric0", "rdmaHcaMax": 100, "selectors": {"ifNames": ["eth2"]}}
// … fabric1~fabric7 → eth3~eth9
```

DaemonSet essentials: `privileged: true` (needs /dev/infiniband access), mount
`/dev/` and `/sys/` (device discovery), **`hostNetwork: true`** (the plugin resolves
NICs by `ifNames` over netlink — it must see eth2–eth9 in its netns), nodeSelector
`gpu-vendor=amd` (GPU nodes only).

```bash
kubectl apply -f medium-labs/rdma-shared-device-plugin.yaml
kubectl -n kube-system rollout status ds/rdma-shared-dev-plugin
```

as-built: one plugin Pod Running per GPU node (hostNetwork, Pod IP = the node's eth1
IP); 8 × `exposing "100" devices` in the logs — all 8 rails registered.

### 4.3 Baseline Verification

```bash
kubectl describe node rs-sfo2-k8s2-mi325x8 | grep 'rdma/fabric'
```

as-built (identical on both GPU nodes):

| Resource | Capacity | Notes |
|----------|----------|-------|
| `rdma/fabric0` – `rdma/fabric7` | **100** each | 1 uverbs device per rail × rdmaHcaMax 100 shares |
| Injected on Pod request | uverbsN + rdma_cm + umadN | Full trio mounted into the container (provable via kubelet checkpoint AllocResp) |

Log evidence: one `exposing "100" devices` line per fabric (8 total). The virtio NICs
(eth0/eth1) logging `RDMA device not found` is expected — not RDMA devices.

### 4.4 Exclusive fabric NIC Usage: Multus + NAD (host-device)

On top of the baseline, if a Pod also needs to **hold the fabric NIC itself**
(independent network stack, exclusive interface), several technical approaches exist —
essentially different ways of "bringing a host NIC into the Pod netns":

| Approach | How | Properties |
|----------|-----|------------|
| **host-device** (used here) | Move the whole physical NIC into the Pod netns | Exclusive physical NIC; one NIC per Pod; NIC leaves the host |
| ipvlan (multus NAD) | Create an ipvlan sub-interface of the host NIC in the Pod | Multiple Pods **share** one physical NIC (common MAC) — DO's RDMA-sharing approach |
| hostNetwork | Pod uses the host netns directly | Zero CNI overhead; but port conflicts between Pods, no isolation |

This cluster uses **host-device**: a learning cluster with one exclusive job per GPU
node — the exclusive physical NIC is the most direct, no virtualization layer. Switch
to ipvlan when multiple Pods must share one NIC.

**host-device's default behavior — a bare NIC into the Pod.** host-device does **no
address configuration** when moving the NIC into the Pod netns (unless the NAD config
explicitly has an `ipam` section); and the netns move itself flushes the device's
addresses and routes (kernel behavior, reproducible with a dummy interface). Observed
in-Pod fabric interface shape:

| Attribute | After moving into the Pod | Notes |
|-----------|---------------------------|-------|
| MAC / MTU 4200 | Preserved | Device attributes survive the move |
| Link state | UP (host-device sets it up) | `rdma link` mapping intact, 8 rails PORT_ACTIVE |
| Addresses | Flushed, fe80:: reborn identical | netns moves flush addresses; link-local derives from MAC via EUI-64 — **identical** on host and in Pod |

Since the fabric is link-local only (1.6) there is no L3 IPv4 to speak of — the NIC's
shape is **identical on host and in Pod**, and wholesale moving has zero impact on
RDMA/GID communication (the GID is fe80-derived and unchanged across the move). This
matches the official DOKS model. If in-Pod IPv4 is ever needed: add an `ipam` section
to the NAD config (host-device supports static/host-local) or configure manually
with `ip addr add` inside the container.

**Multus (thick)**: a meta-CNI — the primary NIC is still allocated by Cilium
(delegated via clusterNetwork), secondary NICs follow the NADs referenced by the Pod
annotation. The thick flavor uses the CRD-based (NetworkAttachmentDefinition)
delegation model and, unlike thin, has daemonset health checks and readiness probes.

**Cilium coexistence prerequisite — `cni.customConf: true`.** Cilium by default
manages `/etc/cni/net.d/` and renames foreign CNI configs (Multus's
`00-multus.conf`) to `*.cilium_bak`, disabling them. This must be turned off before
Multus — overlay: `medium-labs/cilium-values-multus.yaml` (⚠️ can only be enabled
AFTER Cilium's first install (2.3): the flag stops Cilium from writing net.d, so
enabling it at first install leaves `05-cilium.conflist` unwritten and cluster
networking never comes up):

```bash
# ① Turn off Cilium's CNI management (overlay stacked on the main values; the agent restarts)
helm upgrade cilium cilium/cilium --version 1.20.5 -n kube-system \
  -f medium-labs/cilium-values-sfo2.yaml -f medium-labs/cilium-values-multus.yaml --wait
kubectl -n kube-system rollout restart ds/cilium && kubectl -n kube-system rollout status ds/cilium

# ② Install Multus thick
kubectl apply -f https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/master/deployments/multus-daemonset-thick.yml

# ③ Create the NADs (8, one per fabric NIC)
kubectl apply -f medium-labs/network-attachments.yaml
```

> **DOKS contrast**: the DOKS docs just `kubectl apply` Multus with no step ① — the
> managed Cilium's configuration is pre-orchestrated by DO (`05-cilium.conflist` is
> provisioned by node bootstrap; the agent never writes net.d). In a self-managed
> cluster that file can only be written by the agent at first install, so the flag's
> on/off ordering must be arranged by hand. The end state is identical:
> `00-multus.conf` (primary entry) + `05-cilium.conflist` (clusterNetwork delegate)
> in `/etc/cni/net.d/`.

**NAD config** (`medium-labs/network-attachments.yaml`): MI325x8, rail-only, 8 in total.

```json
{"cniVersion": "0.3.1", "type": "host-device", "device": "eth2"}
// roce-net-fabric0 → eth2 … roce-net-fabric7 → eth9
// ⚠️ the device parameter matches by NIC name / PCI address / MAC — the host NICs are
//    named eth2~eth9, not the rail names fabric0~7
```

Pod-side usage — the annotation references NADs; after `@` is the in-container
interface alias (eth2 can be renamed fabric0):

```yaml
metadata:
  annotations:
    k8s.v1.cni.cncf.io/networks: >-
      roce-net-fabric0@fabric0, roce-net-fabric1@fabric1   # comma-separated for multiple
```

as-built:

| Item | Result |
|------|--------|
| Multus DS | ✓ 4/4 Running (one per node, thick flavor with readiness probes) |
| CNI config chain | ✓ `00-multus.conf` (multus-shim, primary) → delegates to `05-cilium.conflist` (clusterNetwork) |
| NADs | ✓ `roce-net-fabric0~7` ×8, device eth2~eth9 |
| Network regression | ✓ Pod→ClusterIP / Pod→Internet (egress = the node's public IP) / NodePort cross-node (k8s2/k8s3:30080 → HTTP 200, backends DNATed to k8s1) |

**The side effect of moving NICs (interaction with the baseline)** — the most
important behavior model when baseline and exclusive NIC are used together:

Once the NICs move into the Pod, eth2–eth9 vanish from the host netns → the
baseline's plugin can't match `ifNames` at its next periodic update (300s) → **that
node's 8-rail resource capacity drops to 0**. **This is expected behavior, not a
fault**:

- Allocations already made keep working (the uverbs char devices stay under the
  host's /dev; they don't follow the netdev)
- The Pod is not evicted (in device-plugin semantics, capacity 0 only blocks *new* allocations)
- Cost: the node cannot hand out rdma resources to new Pods while this one lives

(The official DO multi-node docs also use NAD mounting + rdma resource requests
together; node capacity likewise drops to zero at runtime.)

### 4.5 Joint Test: GPU + RDMA

Workload: `medium-labs/qwen-mi325-rdma.yaml` — vLLM on 8× MI325 (Qwen3-8B, TP=8,
single replica), baseline + exclusive NIC combined: 8 NADs attached (fabric0–7
wholesale into the Pod) + `rdma/fabric0~7: 100` requested (uverbs trio injected;
100 = exclusively consumes all shared capacity on the node — no second RDMA job can
land there; the correct spelling of "one exclusive job per node" for a learning
cluster).

> Note: single-replica TP=8 is **intra-node** parallelism — GPU-to-GPU traffic uses
> XGMI (rocm-smi topology shows all 8 GPUs fully meshed), not RDMA. What this
> section validates is the **injection chain** (GPU + wholesale NICs + RDMA char
> devices all inside one container); the scenarios that actually consume RDMA
> bandwidth are cross-node (PP/EP distributed inference or p2p bandwidth tests,
> left for a later installment).

```bash
kubectl apply -f medium-labs/qwen-mi325-rdma.yaml
kubectl wait --for=condition=Ready pod -l app=qwen --timeout=600s
```

**Injection chain as-built** (Pod: `qwen-mi325x8-0` @ k8s2):

| Layer | Injected | Mechanism | Evidence |
|-------|-----------|-----------|----------|
| Primary NIC | eth0 10.200.2.145 | Cilium (multus clusterNetwork delegation) | multus "Add eth0 from cilium" |
| Secondary NICs | fabric0–7 (wholesale move, bare: MTU preserved, addresses flushed, link-local only) | host-device (NAD annotation alias) | 8 network-status entries + host eth2–eth9 gone |
| RDMA char devices | uverbs0–7 + rdma_cm + umad0–7 | device plugin (rdma/fabricN) | complete /dev/infiniband in container |
| RDMA device enumeration | /sys/class/infiniband/ mlx5_0–7 | sysfs (host /dev, /sys visible) | visible in container |
| GPUs | /dev/kfd + /dev/dri ×8 | device plugin (amd.com/gpu: 8) | vLLM world_size=8 |

**Baseline + exclusive NIC coexistence state** (observed, first 300s cycle after Pod start):

| Item | State (observed @ k8s2) |
|------|-------------------------|
| Host NICs | eth2–eth9 absent from the host netns (wholesale in the Pod, named fabric0–7) |
| Node rdma/fabric capacity | ✓ drops to 0 — plugin periodic update `exposing "0" devices` ×8 (ifNames can't match the moved NICs) |
| Pod's rdma allocation | ✓ retained 100/100; injected devices keep working; Pod not evicted (Running, 0 restarts) |

**Service verification**:

| Test | Result |
|------|--------|
| NCCL/RCCL init | ✓ world_size=8, rank 0–7, backend=nccl (local_world_size=8; nccl==2.27.7) |
| Allocate-injection evidence | ✓ plugin logs: 100 IDs per rail → uverbsN + umadN + rdma_cm (rwm) |
| `GET /v1/models` | ✓ Qwen/Qwen3-8B (max_model_len 40960) |
| `POST /v1/chat/completions` | ✓ prompt 13 / completion 50 tokens, inference normal |

Datapath: public → NodePort 30800 (eBPF) → DNAT → qwen Pod eth0 (Cilium) → vLLM →
/dev/kfd → 8× MI325 (TP=8 over XGMI).

**Cross-node RDMA essentials** (4.5 validates the chain; RCCL configuration for real
cross-node jobs):

- Control plane: `NCCL_SOCKET_IFNAME=eth0` (the Pod's Cilium NIC, inter-rank
  bootstrap) — the Pod netns contains 8 fabric interfaces; without an explicit
  setting, NCCL's auto-probe may pick the wrong one
- Data plane: `NCCL_IB_HCA` selects the RDMA devices (this cluster's MI325 =
  `mlx5_0`–`mlx5_7`; `=mlx5_0;…;mlx5_7` for multi-rail); `NCCL_IB_GID_INDEX` is
  model-dependent (the mlx5 RoCEv2 GID is not 0; determine it with
  `ibv_devinfo -v | grep GID` — under the link-local scheme it's the fe80-derived
  RoCEv2 GID)
- Memory: `IPC_LOCK` capability (NCCL/RDMA need to pin memory for NIC/GPU DMA)
- Debugging: `NCCL_DEBUG=INFO` to confirm the transport really used RDMA rather than
  falling back to sockets

---

## Appendix: Links

### Cluster end state: pod inventory (at reproduction completion)

```bash
kubectl get pods -A -o wide
```

```
NAMESPACE     NAME                                   READY   STATUS    RESTARTS   AGE   IP             NODE                   NOMINATED NODE   READINESS GATES
default       qwen-mi325x8-0                         1/1     Running   0          16m   10.200.2.145   rs-sfo2-k8s2-mi325x8   <none>           <none>
kube-system   amdgpu-device-plugin-4jsd8             1/1     Running   0          17m   10.200.3.216   rs-sfo2-k8s3-mi325x8   <none>           <none>
kube-system   amdgpu-device-plugin-n6wfj             1/1     Running   0          17m   10.200.2.3     rs-sfo2-k8s2-mi325x8   <none>           <none>
kube-system   cilium-2tbcs                           1/1     Running   0          17m   10.112.0.4     rs-sfo2-k8s2-mi325x8   <none>           <none>
kube-system   cilium-envoy-bdstv                     1/1     Running   0          19m   10.112.0.4     rs-sfo2-k8s2-mi325x8   <none>           <none>
kube-system   cilium-envoy-c45ws                     1/1     Running   0          19m   10.112.0.5     rs-sfo2-k8s3-mi325x8   <none>           <none>
kube-system   cilium-envoy-kvwnp                     1/1     Running   0          20m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   cilium-envoy-q4wbh                     1/1     Running   0          19m   10.112.0.3     rs-sfo2-k8s1           <none>           <none>
kube-system   cilium-l87tg                           1/1     Running   0          16m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   cilium-operator-7d65d68574-tfjrw       1/1     Running   0          20m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   cilium-r5s2d                           1/1     Running   0          17m   10.112.0.3     rs-sfo2-k8s1           <none>           <none>
kube-system   cilium-tfhdl                           1/1     Running   0          16m   10.112.0.5     rs-sfo2-k8s3-mi325x8   <none>           <none>
kube-system   coredns-589f44dc88-p25d2               1/1     Running   0          20m   10.200.0.225   rs-sfo2-k8s0           <none>           <none>
kube-system   coredns-589f44dc88-zlhqp               1/1     Running   0          20m   10.200.0.124   rs-sfo2-k8s0           <none>           <none>
kube-system   etcd-rs-sfo2-k8s0                      1/1     Running   0          20m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   kube-apiserver-rs-sfo2-k8s0            1/1     Running   0          20m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   kube-controller-manager-rs-sfo2-k8s0   1/1     Running   0          20m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   kube-multus-ds-2g528                   1/1     Running   0          16m   10.112.0.5     rs-sfo2-k8s3-mi325x8   <none>           <none>
kube-system   kube-multus-ds-7k89l                   1/1     Running   0          16m   10.112.0.3     rs-sfo2-k8s1           <none>           <none>
kube-system   kube-multus-ds-c57cm                   1/1     Running   0          16m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   kube-multus-ds-prnxn                   1/1     Running   0          16m   10.112.0.4     rs-sfo2-k8s2-mi325x8   <none>           <none>
kube-system   kube-scheduler-rs-sfo2-k8s0            1/1     Running   0          20m   10.112.0.2     rs-sfo2-k8s0           <none>           <none>
kube-system   rdma-shared-dev-plugin-8f79x           1/1     Running   0          17m   10.112.0.5     rs-sfo2-k8s3-mi325x8   <none>           <none>
kube-system   rdma-shared-dev-plugin-8hrsl           1/1     Running   0          17m   10.112.0.4     rs-sfo2-k8s2-mi325x8   <none>           <none>
```

Highlights: all 24 pods Running with 0 restarts — control plane (etcd/apiserver/
scheduler/controller-manager @ k8s0), Cilium agent+envoy (all 4 nodes, hostNetwork
10.112.0.x), Multus (4/4), AMD GPU plugin (2 GPU nodes), RDMA plugin (2 GPU nodes,
hostNetwork), CoreDNS ×2 (k8s0 Pod IPs 10.200.0.x), and the qwen joint-verification
Pod (k8s2, 10.200.2.145).

### Cluster end state: node inventory

```bash
kubectl get nodes -o wide
```

```
NAME                   STATUS   ROLES           AGE   VERSION   INTERNAL-IP   EXTERNAL-IP   OS-IMAGE             KERNEL-VERSION              CONTAINER-RUNTIME
rs-sfo2-k8s0           Ready    control-plane   21m   v1.36.7   10.112.0.2    <none>        Ubuntu 24.04.5 LTS   6.8.0-149-generic (amd64)   containerd://2.2.1
rs-sfo2-k8s1           Ready    <none>          20m   v1.36.7   10.112.0.3    <none>        Ubuntu 24.04.5 LTS   6.8.0-149-generic (amd64)   containerd://2.2.1
rs-sfo2-k8s2-mi325x8   Ready    <none>          20m   v1.36.7   10.112.0.4    <none>        Ubuntu 24.04.5 LTS   6.8.0-147-generic (amd64)   containerd://2.2.1
rs-sfo2-k8s3-mi325x8   Ready    <none>          20m   v1.36.7   10.112.0.5    <none>        Ubuntu 24.04.5 LTS   6.8.0-147-generic (amd64)   containerd://2.2.1
```

Highlights: all 4 nodes Ready; INTERNAL-IP is always the eth1 VPC address (the effect
of injecting node-ip via the join config in 2.4 — CPU nodes run kernel 6.8.0-149,
GPU nodes 6.8.0-147).

### Cluster end state: control-plane node detail (k8s0)

```bash
kubectl describe node rs-sfo2-k8s0
```

```
Name:               rs-sfo2-k8s0
Roles:              control-plane
Labels:             beta.kubernetes.io/arch=amd64
                    beta.kubernetes.io/os=linux
                    kubernetes.io/arch=amd64
                    kubernetes.io/hostname=rs-sfo2-k8s0
                    kubernetes.io/os=linux
                    node-role.kubernetes.io/control-plane=
                    node.kubernetes.io/exclude-from-external-load-balancers=
Annotations:        node.alpha.kubernetes.io/ttl: 0
                    volumes.kubernetes.io/controller-managed-attach-detach: true
CreationTimestamp:  Fri, 27 Nov 2026 20:14:03 -0800
Taints:             node-role.kubernetes.io/control-plane:NoSchedule
Unschedulable:      false
Lease:
  HolderIdentity:  rs-sfo2-k8s0
  AcquireTime:     <unset>
  RenewTime:        Fri, 27 Nov 2026 20:35:33 -0800
Conditions:
  Type                 Status  LastHeartbeatTime                 LastTransitionTime                Reason                       Message
  ----                 ------  -----------------                 ------------------                ------                       -------
  NetworkUnavailable   False   Fri, 27 Nov 2026 20:14:49 -0800   Fri, 27 Nov 2026 20:14:49 -0800   CiliumIsUp                   Cilium is running on this node
  MemoryPressure       False   Fri, 27 Nov 2026 20:31:07 -0800   Fri, 27 Nov 2026 20:14:02 -0800   KubeletHasSufficientMemory   kubelet has sufficient memory available
  DiskPressure         False   Fri, 27 Nov 2026 20:31:07 -0800   Fri, 27 Nov 2026 20:14:02 -0800   KubeletHasNoDiskPressure      kubelet has no disk pressure
  PIDPressure          False   Fri, 27 Nov 2026 20:31:07 -0800   Fri, 27 Nov 2026 20:14:02 -0800   KubeletHasSufficientPID      kubelet has sufficient PID available
  Ready                True    Fri, 27 Nov 2026 20:31:07 -0800   Fri, 27 Nov 2026 20:14:47 -0800   KubeletReady                 kubelet is posting ready status
Addresses:
  InternalIP:  10.112.0.2
  Hostname:    rs-sfo2-k8s0
Capacity:
  cpu:                4
  ephemeral-storage:  161421296Ki
  hugepages-2Mi:      0
  memory:             8131768Ki
  pods:               110
Allocatable:
  cpu:                4
  ephemeral-storage:  148765866148
  hugepages-2Mi:      0
  memory:             8029368Ki
  pods:               110
System Info:
  Machine ID:                 5f168abb0a6648e5896011156b0efffc
  System UUID:                5f168abb-0a66-48e5-8960-11156b0efffc
  Boot ID:                    8c561193-2a03-466f-9e62-1f23c0ec5606
  Kernel Version:             6.8.0-149-generic
  OS Image:                   Ubuntu 24.04.5 LTS
  Operating System:           linux
  Architecture:               amd64
  Container Runtime Version:  containerd://2.2.1
  Kubelet Version:            v1.36.7
PodCIDR:                      10.200.0.0/24
PodCIDRs:                     10.200.0.0/24
Non-terminated Pods:          (10 in total)
  Namespace                   Name                                    CPU Requests  CPU Limits  Memory Requests  Memory Limits  Age
  ---------                   ----                                    ------------  ----------  ---------------  -------------  ---
  kube-system                 cilium-envoy-kvwnp                      0 (0%)        0 (0%)      0 (0%)           0 (0%)         21m
  kube-system                 cilium-l87tg                            100m (2%)     1 (25%)     10Mi (0%)        1Gi (13%)      17m
  kube-system                 cilium-operator-7d65d68574-tfjrw        0 (0%)        0 (0%)      0 (0%)           0 (0%)         21m
  kube-system                 coredns-589f44dc88-p25d2                100m (2%)     0 (0%)      70Mi (0%)        170Mi (2%)     21m
  kube-system                 coredns-589f44dc88-zlhqp                100m (2%)     0 (0%)      70Mi (0%)        170Mi (2%)     21m
  kube-system                 etcd-rs-sfo2-k8s0                       100m (2%)     0 (0%)      100Mi (1%)       0 (0%)         21m
  kube-system                 kube-apiserver-rs-sfo2-k8s0             250m (6%)     0 (0%)      0 (0%)           0 (0%)         21m
  kube-system                 kube-controller-manager-rs-sfo2-k8s0    200m (5%)     0 (0%)      0 (0%)           0 (0%)         21m
  kube-system                 kube-multus-ds-c57cm                    100m (2%)     100m (2%)   50Mi (0%)        50Mi (0%)      17m
  kube-system                 kube-scheduler-rs-sfo2-k8s0             100m (2%)     0 (0%)      0 (0%)           0 (0%)         21m
Allocated resources:
  (Total limits may be over 100 percent, i.e., overcommitted.)
  Resource           Requests     Limits
  --------           --------     ------
  cpu                1050m (26%)  1100m (27%)
  memory             300Mi (3%)   1414Mi (18%)
  ephemeral-storage  0 (0%)       0 (0%)
  hugepages-2Mi      0 (0%)       0 (0%)
Events:
  Type    Reason          Age   From             Message
  ----    ------          ----  ----             -------
  Normal  RegisteredNode  21m   node-controller  Node rs-sfo2-k8s0 event: Registered Node rs-sfo2-k8s0 in Controller
```

Highlights: the control-plane ships its own `NoSchedule` taint (only Cilium's
`operator: Exists` broad tolerance lets agent/multus/operator run on k8s0 — see
2.3/3.2); `NetworkUnavailable = CiliumIsUp` proves Cilium owns the network-status
reporting; PodCIDR 10.200.0.0/24 comes from kubernetes IPAM and maps 1:1 to the
fabric STATIC routes (2.4).

### Cluster end state: GPU node detail (k8s2, while both layers are in use)

```bash
kubectl describe node rs-sfo2-k8s2-mi325x8
```

```
Name:               rs-sfo2-k8s2-mi325x8
Roles:              <none>
Labels:             beta.kubernetes.io/arch=amd64
                    beta.kubernetes.io/os=linux
                    gpu-count=8
                    gpu-model=mi325
                    gpu-vendor=amd
                    kubernetes.io/arch=amd64
                    kubernetes.io/hostname=rs-sfo2-k8s2-mi325x8
                    kubernetes.io/os=linux
Annotations:        node.alpha.kubernetes.io/ttl: 0
                    volumes.kubernetes.io/controller-managed-attach-detach: true
CreationTimestamp:  Fri, 27 Nov 2026 20:14:57 -0800
Taints:             gpu=amd:NoSchedule
Unschedulable:      false
Lease:
  HolderIdentity:  rs-sfo2-k8s2-mi325x8
  AcquireTime:     <unset>
  RenewTime:       Fri, 27 Nov 2026 20:35:54 -0800
Conditions:
  Type                 Status  LastHeartbeatTime                 LastTransitionTime                Reason                       Message
  ----                 ------  -----------------                 ------------------                ------                       -------
  NetworkUnavailable   False   Fri, 27 Nov 2026 20:15:15 -0800   Fri, 27 Nov 2026 20:15:15 -0800   CiliumIsUp                   Cilium is running on this node
  MemoryPressure       False   Fri, 27 Nov 2026 20:35:40 -0800   Fri, 27 Nov 2026 20:14:57 -0800   KubeletHasSufficientMemory   kubelet has sufficient memory available
  DiskPressure         False   Fri, 27 Nov 2026 20:35:40 -0800   Fri, 27 Nov 2026 20:14:57 -0800   KubeletHasNoDiskPressure      kubelet has no disk pressure
  PIDPressure          False   Fri, 27 Nov 2026 20:35:40 -0800   Fri, 27 Nov 2026 20:14:57 -0800   KubeletHasSufficientPID      kubelet has sufficient PID available
  Ready                True    Fri, 27 Nov 2026 20:35:40 -0800   Fri, 27 Nov 2026 20:15:11 -0800   KubeletReady                 kubelet is posting ready status
Addresses:
  InternalIP:  10.112.0.4
  Hostname:    rs-sfo2-k8s2-mi325x8
Capacity:
  amd.com/gpu:        8
  cpu:                160
  ephemeral-storage:  2077109340Ki
  hugepages-1Gi:      0
  hugepages-2Mi:      0
  memory:             1321030828Ki
  pods:               110
  rdma/fabric0:       0
  rdma/fabric1:       0
  rdma/fabric2:       0
  rdma/fabric3:       0
  rdma/fabric4:       0
  rdma/fabric5:       0
  rdma/fabric6:       0
  rdma/fabric7:       0
Allocatable:
  amd.com/gpu:        8
  cpu:                160
  ephemeral-storage:  1914263964575
  hugepages-1Gi:      0
  hugepages-2Mi:      0
  memory:             1320928428Ki
  pods:               110
  rdma/fabric0:       0
  rdma/fabric1:       0
  rdma/fabric2:       0
  rdma/fabric3:       0
  rdma/fabric4:       0
  rdma/fabric5:       0
  rdma/fabric6:       0
  rdma/fabric7:       0
System Info:
  Machine ID:                 0ae72389fe8440c88bfca6db5b03e811
  System UUID:                0ae72389-fe84-40c8-8bfc-a6db5b03e811
  Boot ID:                    1c2d9eab-afa0-4c53-b9e8-969be3544b7d
  Kernel Version:             6.8.0-147-generic
  OS Image:                   Ubuntu 24.04.5 LTS
  Operating System:           linux
  Architecture:               amd64
  Container Runtime Version:  containerd://2.2.1
  Kubelet Version:            v1.36.7
PodCIDR:                      10.200.2.0/24
PodCIDRs:                     10.200.2.0/24
Non-terminated Pods:          (6 in total)
  Namespace                   Name                            CPU Requests  CPU Limits  Memory Requests  Memory Limits  Age
  ---------                   ----                            ------------  ----------  ---------------  -------------  ---
  default                     qwen-mi325x8-0                  0 (0%)        0 (0%)      64Gi (5%)        0 (0%)         17m
  kube-system                 amdgpu-device-plugin-n6wfj      0 (0%)        0 (0%)      0 (0%)           0 (0%)         19m
  kube-system                 cilium-2tbcs                    100m (0%)     1 (0%)      10Mi (0%)        1Gi (0%)       18m
  kube-system                 cilium-envoy-bdstv              0 (0%)        0 (0%)      0 (0%)           0 (0%)         21m
  kube-system                 kube-multus-ds-prnxn            100m (0%)     100m (0%)   50Mi (0%)        50Mi (0%)      17m
  kube-system                 rdma-shared-dev-plugin-8hrsl    0 (0%)        0 (0%)      0 (0%)           0 (0%)         18m
Allocated resources:
  (Total limits may be over 100 percent, i.e., overcommitted.)
  Resource           Requests      Limits
  --------           --------      ------
  cpu                200m (0%)     1100m (0%)
  memory             65596Mi (5%)  1074Mi (0%)
  ephemeral-storage  0 (0%)        0 (0%)
  hugepages-1Gi      0 (0%)        0 (0%)
  hugepages-2Mi      0 (0%)        0 (0%)
  amd.com/gpu        8             8
  rdma/fabric0       100           100
  rdma/fabric1       100           100
  rdma/fabric2       100           100
  rdma/fabric3       100           100
  rdma/fabric4       100           100
  rdma/fabric5       100           100
  rdma/fabric6       100           100
  rdma/fabric7       100           100
Events:
  Type    Reason          Age   From             Message
  ----    ------          ----  ----             -------
  Normal  RegisteredNode  20m   node-controller  Node rs-sfo2-k8s2-mi325x8 event: Registered Node rs-sfo2-k8s2-mi325x8 in Controller
```

Highlights (the "textbook shape" of baseline + exclusive NIC in use, from 4.5):
- **Capacity/Allocatable rdma all 0 while Allocated rdma all 100** — exactly the
  "capacity zeroed, allocation retained" state measured in 4.5 (the qwen Pod holds
  fabric0–7 wholesale; the plugin honestly reports 0 when it can't match the NICs;
  the allocated quota dangles but the injection keeps working)
- The label trio (gpu-vendor/gpu-model/gpu-count) + taint `gpu=amd:NoSchedule` —
  the scheduling and device-plugin selection surface (3.2)
- `amd.com/gpu: 8` fully allocated to qwen; PodCIDR 10.200.2.0/24 maps to the fabric STATIC route
- A 160C/1.26TiB node running just 6 pods — GPU-node resources are all reserved for workloads

### Cluster end state: VPC fabric STATIC routes (platform side)

```bash
curl -sS -H "Authorization: Bearer $TOKEN" \
  "https://api.digitalocean.com/v2/vpcs/<vpcId>/subnets/<subnetId>/routes"
```

| destination_cidr | target | type | Notes |
|------------------|--------|------|--------|
| 10.112.0.0/20 | do:vpc_subnet:62c80b70 | STATIC (not modifiable) | the subnet's own directly-connected route |
| 10.200.0.0/24 | do:droplet:624196332 (k8s0) | STATIC | created by sync-pod-routes.sh |
| 10.200.1.0/24 | do:droplet:624196333 (k8s1) | STATIC | same |
| 10.200.2.0/24 | do:droplet:624196338 (k8s2-G) | STATIC | same |
| 10.200.3.0/24 | do:droplet:624196341 (k8s3-G) | STATIC | same |

Highlights: the four Pod-CIDR routes map 1:1 to Node.podCIDR (2.4) and are the
destination side of native-routing cross-node delivery — when the fabric receives a
packet for 10.200.x.y it consults this table and delivers to the right droplet; the
directly-connected subnet route (10.112.0.0/20) is maintained automatically by DO
and was not created by this cluster.

### Links

| Topic | Link |
|-------|------|
| VPC Limits (reserved ranges, 10-droplet firewall cap) | https://docs.digitalocean.com/products/networking/vpc/details/limits/ |
| How to Manage Routes | https://docs.digitalocean.com/products/networking/vpc/how-to/manage-subnet-routes/ |
| Update Droplet Routes (RFC1918 injection) | https://docs.digitalocean.com/products/networking/vpc/how-to/update-peering-routes/ |
| VPC Routes API (target: droplet/NAT gateway) | https://docs.digitalocean.com/reference/api/reference/vpc-routes-public-preview/ |
| Plan Your Custom VPC Network | https://docs.digitalocean.com/products/networking/vpc/concepts/plan-your-network/ |
| VPC: Behind the Scenes (OvS/VXLAN) | https://www.digitalocean.com/blog/vpc-virtual-private-cloud-behind-the-scenes |
| VPC Peering Deep Dive | https://www.digitalocean.com/blog/vpc-peering-technical-deep-dive |
| Droplet metadata service | https://docs.digitalocean.com/products/droplets/how-to/access-metadata/ |
| Cilium routing modes | https://docs.cilium.io/en/latest/network/concepts/routing/ |
| strongSwan Cloud Platforms (DO source-validation) | https://docs.strongswan.org/docs/latest/howtos/cloudPlatforms.html |
| Multus (thick deployment) | https://github.com/k8snetworkplumbingwg/multus-cni |
| host-device CNI | https://www.cni.dev/plugins/current/main/host-device/ |
| RDMA Shared Device Plugin | https://github.com/Mellanox/k8s-rdma-shared-dev-plugin |
| DO multi-node GPU networking (DOKS reference) | https://docs.digitalocean.com/products/kubernetes/how-to/configure-multinode-gpus/ |
| AMD ROCm networking docs (RoCE config) | https://instinct.docs.amd.com/projects/gpu-cluster-networking/en/latest/ |
