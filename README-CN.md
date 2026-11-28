# Self-Managed K8s 学习集群（DO sfo2 · AMD MI325）

本仓库是在 DigitalOcean 上**自管**搭建 Kubernetes 学习集群的 as-built 记录与配置集合。
集群按文档从零完整复现过一轮，所有记录均为实测值。

## 集群概览

| | |
|---|---|
| 平台 | DigitalOcean sfo2（VPC 10.112.0.0/20，kubeadm 自管，非 DOKS） |
| 版本 | Kubernetes v1.36.7 · Cilium 1.20.5（native routing，无 kube-proxy） |
| 节点 | 2× CPU（s-4vcpu-8gb）+ 2× GPU（gpu-mi325x8-2048gb-fabric-contracted，8× AMD MI325） |
| 网络 | Pod 10.200.0.0/16（VPC native，STATIC 路由投递）; Service 10.96.0.0/16 |
| RDMA | 8 轨 ConnectX 400G fabric，link-local only（fe80::，GID 寻址），MTU 4200 |
| GPU/RDMA 暴露 | AMD device plugin（amd.com/gpu）+ RDMA shared device plugin（rdma/fabricN）+ Multus/host-device（fabric 网卡独占挂载） |

## 核心技术

本集群的技术主线是三层设备的协同，三层各有其暴露机制：

**① Cilium 1.20.5 —— CNI 与数据面（第 2 章）**
- `routingMode=native`：Pod 包**零封装**直上 VPC，无 VXLAN 隧道，MTU 1500 全额有效
- `kubeProxyReplacement=true`：不部署 kube-proxy，Service/NodePort/SNAT 全部由
  eBPF 在 TCX 挂载点处理（ClusterIP 是 LB map + DNAT 的"幻影"，从不上 wire）
- IPAM `kubernetes` 模式：消费 Node.podCIDR，单一分配器，与平台路由一一对应
- 与 Multus 共存的要点：首装正常写 CNI conf → 4.4 经 overlay 开
  `cni.customConf` 停止托管 net.d → Multus shim 成为 CNI 主入口

**② VPC Native Routing —— 网络架构（第 1/2 章）**
- Pod CIDR（10.200.0.0/16）是 VPC 上可路由的"真实"网段：droplet 侧引导路由
  把 Pod 网段交给 VPC 网关，DO fabric 侧每节点一条 STATIC 路由投递到目的节点
- 跨节点 Pod 通信不经任何叠加层：eBPF 判定 → 内核路由 → VPC fabric 直接投递，
  云防火墙对 VPC UDP 全放行是静默丢包防线
- 与 DOKS 官方的 VPC-native networking 同构，但在**自管** kubeadm 上手工编排

**③ 设备插件层 —— GPU 与 RDMA 暴露（第 3/4 章）**
- **AMD device plugin**：注册 `amd.com/gpu`，注入 /dev/kfd + /dev/dri ×8;
  ROCm 用户态库在容器镜像内，节点侧零配置（对比 NVIDIA 无需 runtimeClass/toolkit）
- **RDMA shared device plugin**（基础配置，必备）：注册 `rdma/fabric0~7`，
  注入 uverbs + rdma_cm + umad 三件套——没有它 Pod 内没有 verbs 设备，
  一切 RDMA 无从谈起; 多 Pod 可按 rdmaHcaMax 记账共享同一张卡
- **Multus + host-device**（增强能力，可选）：fabric 网卡整块移入 Pod netns
  （独占）; 与基础层并用时实测出"容量归 0、分配保持"的行为模型（4.5）
- 两层插件正交组合，正好构成 [medium-amd2.md](medium-amd2.md) 中 DRA 对照的
  device plugin 基线

三层合起来的一句话：**eBPF 数据面跑在 VPC 原生路由之上，GPU 与 RDMA 硬件
经 device plugin/Multus 进入容器**——每层都可在文档中找到完整的部署、
验证与行为模型记录。

## 文档

| 文档 | 内容 |
|------|------|
| [medium-amd1.md](medium-amd1.md) | **主文档**：从 VPC/防火墙/节点到 Cilium native routing、AMD GPU、RDMA 双层暴露的完整 as-built（中文） |
| [medium-amd1-en.md](medium-amd1-en.md) | 同上（英文版） |
| [medium-amd2.md](medium-amd2.md) | GPU DRA（Dynamic Resource Allocation）与 device plugin 对照、上游 driver 已知问题 |
| basic/ | 早期 basic 系列实验（NVIDIA 对照等） |
| medium-labs/ | 全部配置文件与脚本（每个文件头注释标注对应文档章节） |

## medium-labs 配置文件索引

| 文件 | 用途 | 章节 |
|------|------|------|
| 90-roce-fabric-ll-*.yaml | fabric 网卡 link-local netplan（生效版） | 1.6 |
| 90-roce-fabric-*.yaml | fabric 网卡 IPv4 rail netplan（历史留档） | 1.6 演进注 |
| 99-pod-route.yaml | Pod 网段引导路由 | 1.7 |
| node-setup.sh | 节点基础环境（kubeadm/containerd/sysctl） | 2.2 |
| kubeadm-init-sfo2.yaml | 控制面 init 配置（certSANs 为 k8s0 公网 IP） | 2.3 |
| cilium-values-sfo2.yaml | Cilium 主 values（首装用，不含 customConf） | 2.3 |
| gen-join-configs.sh | Worker join 配置生成（注入 node-ip） | 2.4 |
| sync-pod-routes.sh | 按 Node.podCIDR 创建 DO fabric STATIC 路由 | 2.4 |
| myapp.yaml | 通信验证应用 | 2.6 |
| amd-device-plugin.yaml | AMD GPU device plugin | 3.3 |
| qwen-mi325.yaml | vLLM 8 卡 TP 端到端验证 | 3.4 |
| test-server.yaml | 开发/调试容器（GPU 基线） | 3.4 |
| rdma-shared-device-plugin.yaml | RDMA shared device plugin（三件套注入） | 4.2 |
| network-attachments.yaml | 8 个 NAD（host-device 整卡挂载） | 4.4 |
| cilium-values-multus.yaml | Cilium Multus 共存 overlay（customConf） | 4.4 |
| qwen-mi325-rdma.yaml | 联合验证：vLLM + 整卡 + rdma 资源 | 4.5 |
| test-server-rdma.yaml | 调试容器（RDMA 版） | 4.5 |

## 从零复现

按 [medium-amd1.md](medium-amd1.md) 章节顺序执行即可（1 → 2 → 3 → 4）。
注意两点：

1. **IP/ID 均为本轮 as-built**——重建集群后需同步更新：droplet 公网 IP
   （1.3 节点表、`cilium-values-sfo2.yaml` 的 nodePort.addresses、
   `kubeadm-init-sfo2.yaml` 的 certSANs）、droplet ID（`sync-pod-routes.sh`）、
   VPC/子网 ID（`sync-pod-routes.sh`）
2. 节点创建后**等 cloud-init 完成**再跑 node-setup（apt 锁竞争，见 2.2 警告）

## 安全注意

- DO API token 从 `~/.config/doctl/config.yaml` 读取，**不在仓库内**
- kubeconfig（`~/.kube/k8s-learning/config`，含 admin 证书）**不入库**
- 防火墙公网入站仅放行管理端出口 IP；该 IP 在文档中已脱敏，实际值以 DO 控制台为准
