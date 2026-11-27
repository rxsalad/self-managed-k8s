# K8S集群重建（Cilium 版）—— v2

> 本文档记录 DO 上从零重建 K8s 学习集群（1 cp + 2 worker，**全 CPU 节点**）的全过程，是 `basic1.md` 的 v2 版:
> CNI 换成 **Cilium 1.20**（kube-proxy 完全被 eBPF 替换），并**修复了 Service CIDR 与 VPC 重叠的隐患**（`basic1.md` 3.0 警示块记录的问题）。
> 实验部分见 `basic2.md`; 曾考虑的「原地切换 CNI」方案已放弃（未执行，方案文档已删），第 0 节记录了取舍理由。

## 目录

- [0. 重建决策记录](#0-重建决策记录)
- [1. 部署虚拟机](#1-部署虚拟机)
- [2. NFS 客户端挂载](#2-nfs-客户端挂载)
- [3. 集群搭建（kubeadm + Cilium）](#3-集群搭建kubeadm--cilium)
- [4. 集群验证](#4-集群验证)
- [5. NFS 存储](#5-nfs-存储)
- [6. Dashboard](#6-dashboard)
- [7. 与 v1（flannel 集群）的对照](#7-与-v1flannel-集群的对照)
- [8. 踩坑全记录](#8-踩坑全记录)

---

## 0. 重建决策记录

| 项 | v1（basic1.md） | v2（本文） | 理由 |
|----|----------------|-----------|------|
| 节点数 | 4（1cp + 1 worker + 2 GPU） | **3（1 cp + 2 worker，全 CPU）** | GPU Droplet 已删（本次实验与 GPU 无关）; H100 在 nyc2 缺货、H200 已先行退役 |
| Service CIDR | `10.96.0.0/12`（与 VPC 重叠，隐患） | **`10.96.0.0/16`** | 修复 `basic1.md` 3.0 记录的隐患: /12 覆盖 10.96.0.0–10.111.255.255，含 VPC 10.100.0.0/20; /16 避开 VPC 且保留 10.96.0.1（apiserver）与 10.96.0.10（CoreDNS） |
| CNI | Flannel（VXLAN） | **Cilium 1.20.5（VXLAN tunnel）** | eBPF 数据面 + kube-proxy 替换 + NetworkPolicy + Hubble 可观测 |
| kube-proxy | iptables 模式 | **不部署**（`kubeProxyReplacement=true`） | Cilium eBPF 接管 Service/NodePort 转发 |
| Pod CIDR | 10.244.0.0/16 | 同 | 不变 |
| K8s 版本 | v1.36.6 | **v1.36.7** | apt 源滚动（pkgs.k8s.io 同一 URL） |
| 运行时 | containerd 2.2.1 | 同 | 不变 |
| NFS / Dashboard / 脚本 | — | 复用 v1 全套 | `deploy/` 目录: 配置文件按代命名: 原版不带后缀（`kubeadm-init.yaml` 等，v1/flannel），当前集群用 `-v3` 后缀（`kubeadm-init-v3.yaml` 等） |

不重建 droplet、只 `kubeadm reset` 的路径被放弃: 本重建从**删除 droplet 开始**（IP 全新），保证文档与实际环境一一对应，无任何残留状态。

## 1. 部署虚拟机

**目标拓扑**: 1 control-plane + 2 worker，共 3 台，全部在 DO nyc2 的同一 VPC:

```
rs-nyc2-k8s0 (control-plane, 4C/8G)   ┐
rs-nyc2-k8s1 (worker, 4C/8G)         ├─ VPC 10.100.0.0/20，节点间走私网 eth1
rs-nyc2-k8s2 (worker, 4C/8G)         ┘
```

创建命令与 v1（`basic1.md` 1.1）完全相同（同 VPC、同 ssh key、同 tag、CPU 机型 `s-4vcpu-8gb-amd` + Ubuntu 24.04 镜像 255376831），此处不重复——唯一差异是**不建 GPU 节点**。

### 1.1 实际创建结果（2026-11-27）

| 节点 | 角色 | Droplet ID | 公网 IP | VPC 内网 IP |
|------|------|-----------|---------|------------|
| rs-nyc2-k8s0 | control-plane | 623817991 | 162.243.58.184 | 10.100.0.3 |
| rs-nyc2-k8s1 | worker | 623817990 | 162.243.121.50 | 10.100.0.2 |
| rs-nyc2-k8s2 | worker | 623818778 | 162.243.242.191 | 10.100.0.5 |

> ⚠️ 这批 VPC IP 与 v1 不同（v1 是 0.22–0.25，本批是 0.2/0.3/0.5）——所有配置按本表为准。
> 另注意: 本地 `known_hosts` 有旧 droplet 同名条目时的报错是 `Host key verification failed`，
> `ssh-keygen -R <ip>` 清掉即可（本次实测踩过，删除重建的 droplet 公网 IP 可能复用旧值）。

防火墙: `doctl compute firewall add-droplets 73e99329-… --droplet-ids 623817990,623817991,623818778`。
**VXLAN 规则复用 v1 的**（UDP 8472 from 10.0.0.0/8）——Cilium VXLAN 用同一个端口，无需新增。

### 1.2 私网互通检测（eth1）

每台 ping 其余两台（`ping -c2 -W2 -I eth1 <对端>`），实测 6 个方向 0% loss ✓。

## 2. NFS 客户端挂载

与 v1 第 2 章完全相同（`nfs-common` + 挂载 `10.100.0.12:/35310957/…` 到 `/root/k8s` + fstab 持久化），三台实测全部挂载成功（500G 共享，v1 集群的模型缓存/manifest 备份原样可见）。复用 v1 的命令块，不重复。

## 3. 集群搭建（kubeadm + Cilium）

### 3.0 总体规划

| 项 | 决策 | 理由 |
|----|------|------|
| init 方式 | `kubeadm init --config kubeadm-init-v3.yaml --skip-phases=addon` | addon phase 含 CoreDNS 和 kube-proxy，**两个都不要**: kube-proxy 由 Cilium 替换，CoreDNS 随后用独立 phase 补装 |
| Service CIDR | `10.96.0.0/16` | 见第 0 节决策表——**v1 隐患在本文件修复**（`deploy/kubeadm-init-v3.yaml` 已同步） |
| CNI | Cilium 1.20.5，`routingMode=tunnel`（VXLAN） | DO VPC 不路由自定义 CIDR，与 v1 flannel 同款约束; 注意 **`tunnel=vxlan` 在 1.15 起已废弃、1.20 直接拒绝安装**，新参数名是 `routingMode` |
| kube-proxy | 不部署，`kubeProxyReplacement=true` | Cilium 接管 Service/NodePort/Session Affinity 数据面 |
| NodePort 地址 | **必须显式指定 `nodePort.addresses=[162.243.0.0/16, 10.100.0.0/20]`** | DO eth0 双地址（公网 IP + 10.13.x 内网锚点 IP）触发 Cilium 「优先私网」选择逻辑——见 8.4，本重建最大的坑 |
| node-ip | 经 kubeadm config 注入 eth1 | 与 v1 相同（DO 双网卡，node-ip 必须从源头写对） |

实施顺序:

```
3.1 基础环境（3 台） → 3.2 控制面 init（无 kube-proxy） → 3.3 Cilium 安装
  → 3.4 worker join ×2 → 3.5 验证（第 4 章）
```

### 3.1 节点基础环境（3 台）

复用 `deploy/node-setup.sh`（scp + 并行执行），三台输出 `BASE-SETUP-DONE`，containerd 2.2.1 active，kubeadm/kubelet/kubectl **v1.36.7**（比 v1 的 .6 新一个补丁，apt 源自然滚动）。

### 3.2 控制面初始化（k8s0）

`deploy/kubeadm-init-v3.yaml`（变更点: 新 IP、`serviceSubnet: 10.96.0.0/16`、版本 1.36.7）:

```bash
kubeadm init --config kubeadm-init-v3.yaml --skip-phases=addon
kubeadm init phase addon coredns --config kubeadm-init-v3.yaml   # 单独补 CoreDNS
```

> `--skip-phases` 的合法粒度是 **addon**（整体），没有 `addon:kube-proxy` 这种细粒度——所以 CoreDNS 必须事后补装，这是本节的固定动作（实测: 直接写 `addon:kube-proxy` 报 `invalid phase name`）。

初始化后（与 v1 相同）: kubeconfig 落地 + NFS 备份; 记录 token/caCertHash（已填入 `deploy/kubeadm-join-v3.yaml`）。

**实施结果（2026-11-27 实测）**: init 成功，apiserver 端点 10.100.0.3:6443; CoreDNS 补装后因节点 NotReady（CNI 未装）短暂 Pending，**属预期**; etcd/apiserver/scheduler/cm 正常，**kube-system 里没有 kube-proxy Pod——这是本集群与 v1 的第一个结构差异**。

### 3.3 Cilium 安装（本机执行）

```bash
helm repo add cilium https://helm.cilium.io/
helm install cilium cilium/cilium --version 1.20.5 \
  --namespace kube-system \
  --set routingMode=tunnel \
  --set kubeProxyReplacement=true \
  --set k8sServiceHost=10.100.0.3 \
  --set k8sServicePort=6443 \
  --set ipam.mode=cluster-pool \
  --set ipam.operator.clusterPoolIPv4PodCIDRList=10.244.0.0/16 \
  --set operator.replicas=1
```

参数说明:

- `routingMode=tunnel`: VXLAN（8472 复用 v1 的防火墙规则）; DO VPC 不路由 Pod CIDR，native routing 不可用——v1 3.3 flannel 同款约束
- `kubeProxyReplacement=true`: eBPF 接管 Service 数据面; `k8sServiceHost` 指向 apiserver 的 VPC 地址
- `ipam operator cluster-pool 10.244.0.0/16`: 与 kubeadm `podSubnet` 一致，每节点分 /24（与 flannel 同构）
- node-ip 无需配置: Cilium 按 kubelet node-ip 选 VTEP，kubeadm config 已从源头写对（v1 3.2 的设计直接受益）

**实施结果**: cilium DS + operator + envoy（每节点 3 个 Pod）全 Running; `cilium-dbg status` 显示
`KubeProxyReplacement: True`、`Routing: Network: Tunnel [vxlan]`、`CNI Config file: successfully wrote … 05-cilium.conflist`。
节点从 NotReady 翻 Ready 约 30 秒（kubelet 轮询 CNI 配置的固有延迟）。

### 3.4 Worker 加入（k8s1 / k8s2）

`deploy/kubeadm-join-v3.yaml` 按节点改 node-ip（10.100.0.2 / 10.100.0.5）后 join。

**实施结果**: 两台并行 join 成功，**从 join 到 Ready 仅 19 秒**——比 v1 的 flannel 快（cilium DS 铺开即插 CNI，无额外等待）; INTERNAL-IP 从 join 即正确（config 注入，v1 的经验直接复用）。

## 4. 集群验证

| 验证项 | 命令 | 结果（2026-11-27 实测） |
|--------|------|------------------------|
| 节点 | `kubectl get nodes -o wide` | 3 台 Ready，INTERNAL-IP 全为 10.100.0.x ✓ |
| 跨节点 Pod 互访 | 各节点起 busybox 互 ping | 0% loss，RTT ~1.2ms（VXLAN over VPC）✓ |
| Service（eBPF 数据面） | ClusterIP wget | `web-svc` 10.96.66.136 → nginx 页面 ✓（**无 kube-proxy**） |
| Service CIDR | 新建 Service 观察 ClusterIP | 10.96.0.1（apiserver）、10.96.66.136——**全部落在 10.96.0.0/16 内**，v1 隐患修复的直接证据 ✓ |
| NodePort 公网访问 | `curl https://162.243.58.184:32443` | HTTP 200（经 8.4 的修复后）✓ |
| VXLAN 路径 | 节点 tcpdump eth1 udp 8472 | 外层 IP 10.100.0.x → 10.100.0.x（走私网）✓ |
| kube-proxy 痕迹 | `iptables-save \| grep KUBE-` | **仅剩 kubelet 自身的 3 条**（KUBE-FIREWALL + canary），v1 时代 kube-proxy 的 KUBE-SERVICES/SVC/SEP 数百条链**全部不存在** ✓ |

> 验证踩坑提醒: busybox 测试 Pod **必须带长命命令**（`-- sh -c 'sleep 300'`），裸 `kubectl run busybox` 立即 Completed，
> 此时 ping 它会得到「100% loss」的假象——本次实测把「Pod 已退出」误判为「跨节点不通」，白排查了半天隧道（8.2）。

## 5. NFS 存储

复用 `deploy/nfs-pv.yaml` + `nfs-pvc.yaml`（与 v1 3.6 完全相同），apply 后 `nfs-models-pv`/`nfs-models-pvc` 均 `Bound`（500G / RWX / Retain）。

## 6. Dashboard

与 v1 3.9 相同: helm（kubernetes-retired repo）部署 v7.14.0，kong-proxy patch 为 NodePort 32443，`dashboard-admin` SA + 90 天 token（`dashboard-token.txt`，仓库根，已在 .gitignore，2027-02-25 过期）。

访问: `https://162.243.58.184:32443`（任一节点公网 IP）。

**实施结果**: 5 Pod 全 Running（api/auth/web 落 k8s2、kong/metrics-scraper 落 k8s1——eBPF LB 的正常打散），公网 NodePort HTTP 200。

本地 kubeconfig（`~/.kube/k8s-learning/config`）:

```bash
scp root@162.243.58.184:/etc/kubernetes/admin.conf ~/.kube/k8s-learning/config
chmod 600 ~/.kube/k8s-learning/config
# ⚠️ admin.conf 的 server 是 VPC 地址（10.100.0.3:6443），本地够不到——必须 sed 成公网 SAN:
sed -i 's|https://10.100.0.3:6443|https://162.243.58.184:6443|' ~/.kube/k8s-learning/config
```

（v1 3.9 就有这步，本次重演时漏了一次、本地 kubectl 直接 i/o timeout——写进文档防止再漏。）

## 7. 与 v1（flannel 集群）的对照

| | v1（flannel） | v2（Cilium） |
|---|--------------|--------------|
| Pod 网关对象 | cni0 网桥（IRB，带 IP） | cilium_host/cilium_net veth 对（纯路由派，无网桥） |
| VTEP | flannel.1 + 静态 PERMANENT 邻居表 | cilium_vxlan + 动态维护 |
| Service 数据面 | iptables KUBE-SVC/SEP 链（kube-proxy） | eBPF（无 iptables 痕迹） |
| 隧道模式 | VXLAN 8472 eth1 | 同（参数名从 `--iface` 变成「按 node-ip 自动选」） |
| CNI 配置注入点 | 10-flannel.conflist | 05-cilium.conflist |
| NetworkPolicy | 不支持（静默不生效） | 支持（后续实验素材） |
| 可观测性 | tcpdump + iptables 逐条读 | Hubble 流级别可见 |
| worker Ready 延迟 | ~1 分钟量级 | **19 秒** |

`concepts/flannel.md` 的原理分析（VXLAN 封装、VPC 约束）在 Cilium 下全部依然成立——隧道机制是共用的，换的是数据面实现（iptables → eBPF）和调用者（flannel daemon → cilium agent）。

## 8. 踩坑全记录（本次重建实测，按严重度排序）

### 8.1 `tunnel=vxlan` 已被 Cilium 1.20 移除

helm install 直接报错: `tunnel was deprecated in v1.14 and has been removed in v1.15`。
新参数: `routingMode=tunnel`。`basic3.md` 里写的旧参数在执行时已失效——**文档里的 helm 参数要跟版本走，装前先 `helm show values` 对一遍**。

### 8.2 假故障: ping 一个已退出的测试 Pod

裸 `kubectl run net-b --image=busybox`（无命令）秒退 Completed，之后跨节点 ping 它 100% loss——
表象与「VXLAN 不通」完全一致。排查手段（本次实测有效）: 先 `kubectl get pods` 确认目标 Pod Running，
再 tcpdump 双向（发现去程 VXLAN 正常、内层 ICMP request 已到对端，回程缺失 → 转向怀疑对端 → Pod 早已退出）。
**教训: 排障第一步永远是确认被测对象活着。**

### 8.3 kubeadm 没有 `addon:kube-proxy` 这个 phase 粒度

`--skip-phases=addon:kube-proxy` 报 `invalid phase name`。粒度只有 `addon`（整体），代价是 CoreDNS 一起被跳过，用 `kubeadm init phase addon coredns --config` 补装。

### 8.4 DO 双地址 eth0 + Cilium「优先私网」: 公网 NodePort 被拒（本重建最大的坑）

**症状**: 私网 NodePort 正常（节点互访 `10.100.0.3:32443` = 200），公网（`162.243.58.184:32443`）Connection refused——SYN 到达 eth0 后内核直接回 RST（tcpdump 实证），eBPF 根本不认领这个包。

**根因**（cilium agent 日志实锤）:

```
addresses="10.13.0.6 (nodeport), 162.243.58.184 (primary)" device=eth0
```

DO 给 eth0 配了**两个 IPv4**: 公网 IP + 10.13.0.x 区域内网锚点 IP。Cilium 的 NodePort 地址自动选择逻辑是
「每张网卡选第一个合适的、**优先私网**的地址」——于是 10.13.0.6 被标为 nodeport 地址、公网 IP 只剩 primary。
发往公网 IP:NodePort 的包不进 NodePort 逻辑 → 无监听 → RST。

**修复**（已固化进安装参数）:

```yaml
nodePort:
  addresses: ["162.243.0.0/16", "10.100.0.0/20"]   # 显式圈定 NodePort 生效地址（覆盖公网段 + VPC 段）
```

**修复验证**: agent 重启后公网 NodePort HTTP 200。

**另一个坑中坑**: `helm upgrade` 后 `rollout status` 显示成功，但 k8s0 的 agent Pod **没有换新**（仍是旧 Pod，日志时间戳不动）——
rollout status 的完成条件在 DS 场景下有偏差。配置类变更后要确认 **每个节点**的 agent 都滚动过（比对 Pod AGE），必要时手动 delete Pod。

### 8.5 本地 kubeconfig 的 server 是 VPC 地址

`admin.conf` 里 server=10.100.0.3:6443（VPC 私网），本地机器不可达——直接 `kubectl get nodes` 表现为 i/o timeout。
必须 sed 成公网 SAN 地址（3.2 的 certSANs 为此而设）。v1 文档已有这步，重建时仍会漏，因为 scp 之后「看起来一切正常」。

---

## 附: 重建后的资产清单

| 资产 | 状态 |
|------|------|
| `deploy/kubeadm-init-v3.yaml` | **当前生效**（新 IP / svc /16 / 1.36.7 / skip addon 用法注释） |
| `deploy/kubeadm-join-v3.yaml` | **当前生效**（新 endpoint + 实际 token/hash） |
| `deploy/kubeadm-init.yaml` / `kubeadm-join.yaml` | **v1 原版保留**（flannel 集群 / svc /12 隐患版本，对应 basic1.md，从 repo 原样恢复——不要再执行） |
| `deploy/node-setup.sh` 等 | 原样复用（与 CNI 无关） |
| `deploy/nvidia-device-plugin.yaml` / `gpu-node-setup.sh` | 暂不用（无 GPU 节点），文件保留待 GPU 补货后 join |
| `deploy/qwen-*.yaml` | 暂不部署（无 GPU）; NFS PV/PVC 已就绪，模型缓存仍在 |
| `basic1.md` | v1 存档（flannel 集群），不再更新 |
