# The "basic" Series — K8s Fundamentals Experiments (DO nyc2 · NVIDIA)

This directory holds the **first-generation** K8s learning-cluster records (the
basic series). It stands in an evolutionary relation to the second-generation
cluster in [../medium-amd1-en.md](../medium-amd1-en.md) (sfo2 · AMD · Cilium
native routing): basic builds the foundational concepts; medium-amd does the
advanced architecture.

## Series Documents

| Document | Contents |
|----------|----------|
| [basic1.md](basic1.md) | **Cluster build v1**: DO nyc2, 1 cp + 1 worker + 2 GPUs (H100/H200), Flannel VXLAN, NFS storage, NVIDIA device plugin, vLLM end to end |
| [basic2.md](basic2.md) | **The four-interface experiments**: CRI / CNI / CDI / CSI, each as "concept → hands-on → observation point", plus a DRA experiment |
| [basic3.md](basic3.md) | **Cluster rebuild v2/v3**: all-CPU nodes, CNI switched to Cilium 1.20 (eBPF fully replaces kube-proxy), fixing v1's Service-CIDR-overlaps-VPC hazard |

## Layout

```
basic/
├── basic1.md / basic2.md / basic3.md   # series documents (as-built)
├── concepts/                          # principle docs (readable standalone)
│   ├── flannel.md / cilium.md / ebpf.md / do-vpc.md
│   ├── gpu-injection.md / oci-spec.md / dra-vs-device-plugin.md
│   └── qwen-config*.json (+ annotated) # line-by-line vLLM config annotations
├── deploy/                            # reproducible configs (named by generation)
│   ├── * (no suffix)                  # v1 archive (Flannel era)
│   └── *-v3.yaml                      # currently active (Cilium era)
└── basic-labs/                        # interface-experiment assets
    ├── README-{cri,cni,csi,dra}.md   # the four interface experiment guides
    ├── mycni/                         # a hand-written CNI plugin
    └── demo-*.sh / example-*.yaml     # hands-on scripts and examples
```

## Where the Key Knowledge Lives

- Where each of **CRI/CNI/CDI/CSI** lives, who calls whom, where to observe →
  the map in [basic2.md](basic2.md) section 5.0
- The **GPU injection chain** (how GPUs get into a container at the OCI-spec
  level) → [concepts/gpu-injection.md](concepts/gpu-injection.md) +
  [concepts/oci-spec.md](concepts/oci-spec.md)
- The **DRA vs device-plugin** mechanism comparison →
  [concepts/dra-vs-device-plugin.md](concepts/dra-vs-device-plugin.md)
  (the AMD experiments in medium-amd2 use this as their baseline)
- The **Flannel → Cilium evolution** and the Service-CIDR hazard → [basic3.md](basic3.md)

## Relation to the medium-amd Series

| | basic series | medium-amd series |
|---|--------------|-------------------|
| Cluster | nyc2 · NVIDIA H100/H200 · Flannel → Cilium | sfo2 · AMD MI325x8 · Cilium native routing |
| Focus | Concepts and interface mechanics (the four interfaces, GPU injection, DRA) | Production-grade architecture (VPC-native, RDMA, multi-layer device exposure) |
| GPU side | NVIDIA device plugin / runtimeClass | AMD device plugin + two-layer RDMA exposure |

The two generations validate each other: the same set of K8s device interfaces,
run once on NVIDIA hardware and once on AMD.
