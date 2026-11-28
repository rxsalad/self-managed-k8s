# basic 系列 —— K8s 基础实验（DO nyc2 · NVIDIA）

本目录是 K8s 学习集群的**第一代实验记录**（basic 系列），与 [../medium-amd1.md](../medium-amd1.md)
的第二代集群（sfo2 · AMD · Cilium native routing）是前后演进关系：basic 打基础概念，
medium-amd 做进阶架构。

## 系列文档

| 文档 | 内容 |
|------|------|
| [basic1.md](basic1.md) | **集群搭建 v1**：DO nyc2，1 cp + 1 worker + 2 GPU（H100/H200），Flannel VXLAN，NFS 存储，NVIDIA device plugin，vLLM 端到端 |
| [basic2.md](basic2.md) | **四大接口实验**：CRI / CNI / CDI / CSI 逐个"概念 → 动手 → 观测点"，外加 DRA 实验 |
| [basic3.md](basic3.md) | **集群重建 v2/v3**：全 CPU 节点，CNI 换 Cilium 1.20（eBPF 完全替换 kube-proxy），修复 v1 的 Service CIDR 与 VPC 重叠隐患 |

## 目录

```
basic/
├── basic1.md / basic2.md / basic3.md   # 系列文档（as-built）
├── concepts/                          # 原理文档（可独立阅读）
│   ├── flannel.md / cilium.md / ebpf.md / do-vpc.md
│   ├── gpu-injection.md / oci-spec.md / dra-vs-device-plugin.md
│   └── qwen-config*.json (+ annotated) # vLLM 配置逐行注解
├── deploy/                            # 可复现配置（按代命名）
│   ├── *（无后缀）                    # v1 存档（Flannel 版）
│   └── *-v3.yaml                      # 当前生效（Cilium 版）
└── basic-labs/                        # 接口实验资产
    ├── README-{cri,cni,csi,dra}.md   # 四大接口实验手册
    ├── mycni/                         # 手写 CNI 插件
    └── demo-*.sh / example-*.yaml     # 动手脚本与样例
```

## 关键知识点分布

- **CRI/CNI/CDI/CSI 四大接口**分别住在哪、谁调谁、去哪观测 → [basic2.md](basic2.md) 5.0 节地图
- **GPU 注入链**（OCI spec 层面怎么把 GPU 塞进容器）→ [concepts/gpu-injection.md](concepts/gpu-injection.md) + [concepts/oci-spec.md](concepts/oci-spec.md)
- **DRA vs device plugin** 的机制对照 → [concepts/dra-vs-device-plugin.md](concepts/dra-vs-device-plugin.md)（medium-amd2 的 AMD 实验即以此为基线）
- **Flannel → Cilium 的演进**与 Service CIDR 隐患 → [basic3.md](basic3.md)

## 与 medium-amd 系列的关系

| | basic 系列 | medium-amd 系列 |
|---|-----------|----------------|
| 集群 | nyc2 · NVIDIA H100/H200 · Flannel → Cilium | sfo2 · AMD MI325x8 · Cilium native routing |
| 侧重 | 概念与接口机制（四大接口、GPU 注入、DRA） | 生产化架构（VPC native、RDMA、多层设备暴露） |
| GPU 侧 | NVIDIA device plugin / runtimeClass | AMD device plugin + RDMA 双层暴露 |

两代实验互为印证：同一套 K8s 设备接口，在 NVIDIA 和 AMD 两种硬件上各跑一遍。
