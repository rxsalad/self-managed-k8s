# Self-Managed K8s Learning Cluster (DO sfo2 · AMD MI325)

This repository holds the as-built records and configuration set for a
**self-managed** Kubernetes learning cluster on DigitalOcean. The cluster was
reproduced from scratch, end to end, following these documents — every record
below is a measured value from that run.

## Cluster Overview

| | |
|---|---|
| Platform | DigitalOcean sfo2 (VPC 10.112.0.0/20, self-managed kubeadm, not DOKS) |
| Versions | Kubernetes v1.36.7 · Cilium 1.20.5 (native routing, no kube-proxy) |
| Nodes | 2× CPU (s-4vcpu-8gb) + 2× GPU (gpu-mi325x8-2048gb-fabric-contracted, 8× AMD MI325) |
| Networking | Pod 10.200.0.0/16 (VPC-native, STATIC-route delivery); Service 10.96.0.0/16 |
| RDMA | 8-rail ConnectX 400G fabric, link-local only (fe80::, GID addressing), MTU 4200 |
| GPU/RDMA exposure | AMD device plugin (amd.com/gpu) + RDMA shared device plugin (rdma/fabricN) + Multus/host-device (exclusive fabric NIC mounting) |

## Core Technologies

The cluster's technical spine is three cooperating layers, each with its own
exposure mechanism:

**① Cilium 1.20.5 — the CNI and data plane (Chapter 2)**
- `routingMode=native`: Pod packets ride the VPC with **zero encapsulation** —
  no VXLAN tunnel, the full MTU 1500 is payload
- `kubeProxyReplacement=true`: kube-proxy is not deployed; Services/NodePort/SNAT
  are handled entirely by eBPF at TCX attach points (a ClusterIP is an LB-map + DNAT
  "illusion" that never touches the wire)
- IPAM `kubernetes` mode: consumes Node.podCIDR — a single allocator, mapped 1:1 to
  the platform-side routes
- Multus coexistence: first install writes the CNI conf normally → in 4.4 an
  overlay enables `cni.customConf` to stop Cilium managing net.d → the Multus
  shim becomes the primary CNI entry

**② VPC Native Routing — the network architecture (Chapters 1/2)**
- The Pod CIDR (10.200.0.0/16) is a *real*, routable range on the VPC: a
  droplet-side bootstrap route hands Pod traffic to the VPC gateway, and one DO
  fabric STATIC route per node delivers it to the destination node
- Cross-node Pod traffic crosses no overlay: eBPF verdict → kernel routing →
  direct VPC-fabric delivery; the cloud firewall allowing all VPC UDP is the
  silent-packet-loss guard rail
- Isomorphic to DOKS's official VPC-native networking — but hand-orchestrated on
  a **self-managed** kubeadm cluster

**③ The device-plugin layer — GPU and RDMA exposure (Chapters 3/4)**
- **AMD device plugin**: registers `amd.com/gpu`, injects /dev/kfd + /dev/dri ×8;
  ROCm userspace libraries live in the container image, zero node-side config
  (no runtimeClass/toolkit needed, unlike NVIDIA)
- **RDMA shared device plugin** (the mandatory baseline): registers
  `rdma/fabric0~7`, injects the uverbs + rdma_cm + umad trio — without it a Pod
  has no verbs devices and no RDMA is possible; multiple Pods share a NIC under
  rdmaHcaMax accounting
- **Multus + host-device** (the optional enhancement): a fabric NIC moves
  wholesale into the Pod netns (exclusive); used together with the baseline, it
  produces the measured "capacity zeroed / allocation retained" behavior model (4.5)
- The two plugin layers compose orthogonally and form exactly the device-plugin
  baseline that [medium-amd2.md](medium-amd2.md) contrasts against DRA

One sentence for all three layers: **an eBPF data plane runs on VPC-native
routing, while GPUs and RDMA hardware reach containers through device
plugins/Multus** — each layer has its full deployment, verification, and behavior
model documented.

## Documents

| Document | Contents |
|----------|----------|
| [medium-amd1.md](medium-amd1.md) | **Main document**: complete as-built, from VPC/firewall/nodes through Cilium native routing, AMD GPUs, and two-layer RDMA exposure (Chinese) |
| [medium-amd1-en.md](medium-amd1-en.md) | Same (English) |
| [medium-amd2.md](medium-amd2.md) | GPU DRA (Dynamic Resource Allocation) vs the device plugin, plus a known upstream driver issue |
| basic/ | Early "basic" series experiments (NVIDIA comparison, etc.) |
| medium-labs/ | All configuration files and scripts (each file's header comment names its document chapter) |

## medium-labs File Index

| File | Purpose | Chapter |
|------|---------|---------|
| 90-roce-fabric-ll-*.yaml | link-local netplan for the fabric NICs (active version) | 1.6 |
| 90-roce-fabric-*.yaml | IPv4-rail netplan for the fabric NICs (kept for the record) | 1.6 evolution note |
| 99-pod-route.yaml | Pod-CIDR bootstrap route | 1.7 |
| node-setup.sh | Node base environment (kubeadm/containerd/sysctl) | 2.2 |
| kubeadm-init-sfo2.yaml | Control-plane init config (certSANs = k8s0 public IP) | 2.3 |
| cilium-values-sfo2.yaml | Main Cilium values (for first install; no customConf) | 2.3 |
| gen-join-configs.sh | Worker join-config generator (injects node-ip) | 2.4 |
| sync-pod-routes.sh | Creates DO fabric STATIC routes from Node.podCIDR | 2.4 |
| myapp.yaml | Communication-verification app | 2.6 |
| amd-device-plugin.yaml | AMD GPU device plugin | 3.3 |
| qwen-mi325.yaml | vLLM 8-GPU TP end-to-end verification | 3.4 |
| test-server.yaml | Dev/debug container (GPU baseline) | 3.4 |
| rdma-shared-device-plugin.yaml | RDMA shared device plugin (device-trio injection) | 4.2 |
| network-attachments.yaml | The 8 NADs (host-device wholesale mounting) | 4.4 |
| cilium-values-multus.yaml | Cilium Multus coexistence overlay (customConf) | 4.4 |
| qwen-mi325-rdma.yaml | Joint verification: vLLM + wholesale NICs + rdma resources | 4.5 |
| test-server-rdma.yaml | Dev/debug container (RDMA version) | 4.5 |

## Reproducing From Scratch

Follow [medium-amd1-en.md](medium-amd1-en.md) chapter by chapter (1 → 2 → 3 → 4).
Two caveats:

1. **IPs/IDs are this run's as-built** — after rebuilding the cluster, update:
   droplet public IPs (the 1.3 node table, `nodePort.addresses` in
   `cilium-values-sfo2.yaml`, `certSANs` in `kubeadm-init-sfo2.yaml`), droplet IDs
   (`sync-pod-routes.sh`), and the VPC/subnet IDs (`sync-pod-routes.sh`)
2. **Wait for cloud-init to finish** after droplet creation before running
   node-setup (apt lock contention — see the warning in 2.2)

## Security Notes

- The DO API token is read from `~/.config/doctl/config.yaml` and is **not** in this repository
- The kubeconfig (`~/.kube/k8s-learning/config`, containing the admin certificate) **must not be committed**
- Public inbound on the firewall allows only the operator's egress IP; that IP is
  redacted in the documents — the actual value lives in the DO console
