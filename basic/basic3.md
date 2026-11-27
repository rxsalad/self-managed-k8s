# K8S集群重建（Cilium 版）—— v2

> 本文档记录 DO 上从零重建 K8s 学习集群（1 cp + 2 worker，**全 CPU 节点**）的全过程，是 `basic1.md` 的 v2 版:
> CNI 换成 **Cilium 1.20**（kube-proxy 完全被 eBPF 替换），并**修复了 Service CIDR 与 VPC 重叠的隐患**（`basic1.md` 3.0 警示块记录的问题）。
> 实验部分见 `basic2.md`。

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
- [9. 可观测性工具（cilium-cli / hubble）](#9-可观测性工具cilium-cli--hubble)
- [10. native routing 在 DO 上的实现（as-built）](#10-native-routing-在-do-上的实现2026-11-27)

---

## 0. 重建决策记录

| 项 | v1（basic1.md） | v2（本文） | 理由 |
|----|----------------|-----------|------|
| 节点数 | 4（1cp + 1 worker + 2 GPU） | **3（1 cp + 2 worker，全 CPU）** | GPU Droplet 已删（本次实验与 GPU 无关）; H100 在 nyc2 缺货、H200 已先行退役 |
| Service CIDR | `10.96.0.0/12`（与 VPC 重叠，隐患） | **`10.96.0.0/16`** | 修复 `basic1.md` 3.0 记录的隐患: /12 覆盖 10.96.0.0–10.111.255.255，含 VPC 10.100.0.0/20; /16 避开 VPC 且保留 10.96.0.1（apiserver）与 10.96.0.10（CoreDNS） |
| CNI | Flannel（VXLAN） | **Cilium 1.20.5，native routing** | eBPF 数据面 + kube-proxy 替换 + NetworkPolicy + Hubble 可观测; 初装 tunnel、后按第 10 章方案切换为 native（subnet routes + 防火墙 UDP + MTU 1500） |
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
| CNI | Cilium 1.20.5，**`routingMode=native`（as-built，2026-11-27 由 tunnel 切换，见第 10 章）** | 初装为 tunnel（VXLAN，零平台依赖）; 后经第 10 章实验发现 DO 的 **VPC subnet routes（public preview）** 可使 native 成立（防火墙 UDP 放行 + 3 条 STATIC 路由），已切换——收益 MTU 1500。注意 **`tunnel=vxlan` 在 1.15 起已废弃**，新参数名 `routingMode`。求稳可随时回 tunnel（第 10 章有回滚命令） |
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
  （**后记**: 初装时的判断。第 10 章实验发现 DO 的 subnet routes + 防火墙 UDP 放行后 native 成立，
  已于 2026-11-27 切换——本章保留 tunnel 安装记录作为初装 as-built，当前生效配置见 10.2）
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

> 本章验证采集于初装 tunnel 期; 切 native 后（第 10 章）的关键验证（含 MTU 1500）见 10.3 的表。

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

> 本章写于初装 tunnel 期，其中「隧道模式 VXLAN」的对照在切换 native（第 10 章）后部分过时:
> 当前无隧道、无 cilium_vxlan 设备、MTU 1500——完整差异表见 `concepts/cilium.md` 第 3 章。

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

## 9. 可观测性工具（cilium-cli / hubble）

> 换 Cilium 的两大动机之一（可观测性）的实操层。安装于 2026-11-27，实测全通。

### 9.1 CLI 安装（本机，不动集群）

```bash
# cilium-cli（集群操作）+ hubble CLI（流观测）——官网二进制，装到 ~/.local/bin
curl -sSL -o cilium-cli.tgz https://github.com/cilium/cilium-cli/releases/latest/download/cilium-linux-amd64.tar.gz
curl -sSL -o hubble.tgz https://github.com/cilium/hubble/releases/latest/download/hubble-linux-amd64.tar.gz
tar xzf cilium-cli.tgz && tar xzf hubble.tgz && mkdir -p ~/.local/bin && mv cilium hubble ~/.local/bin/
cilium version && hubble version   # 实测: cilium-cli v0.20.3 / hubble v1.20.4
```

`cilium status`（不装任何东西也能跑的集群体检）:

```
Cilium: OK    Operator: OK    Envoy DaemonSet: OK    Hubble Relay: disabled(初始)
DaemonSet cilium        3/3    DaemonSet cilium-envoy 3/3    Deployment cilium-operator 1/1
```

### 9.2 踩坑: 1.20 的 agent 直连路线被 mTLS 封死

文档常见的「port-forward 到 agent 4245 直接 `hubble observe`」在 1.20 **走不通**——
agent 的 Hubble server 默认开启 **mTLS**（要求客户端证书）:

```
直连 + 明文:        error reading server preface: EOF
直连 + --tls 跳过验证: authentication handshake failed: EOF   ← mTLS，不是服务端单向 TLS
```

正解是启用 **relay**（cilium-cli 一条命令，自动补齐 TLS 配置; 不带 `--ui` 就不装 UI）:

```bash
cilium hubble enable                 # helm upgrade: + Deployment hubble-relay（1 副本）
cilium hubble port-forward &         # 以后台 port-forward 到 relay，并自动处理证书
hubble status
# 实测: Healthcheck Ok / Flows 12,285 / Flows/s 21.42 / Connected Nodes 3/3 ✓
```

### 9.3 hubble observe 实测

```bash
hubble observe --since 10s            # 最近 10 秒全量流
hubble observe --protocol icmp        # 过滤协议
hubble observe --verdict DROPPED      # 只看被 NetworkPolicy 拒绝的（配 deny 策略时用）
hubble observe --from-pod <pod>       # 按源 Pod 过滤
```

实测输出（`--since 10s`，节点出向流量）:

```
162.243.242.191:39744 (host) -> 23.22.200.48:443 (world) to-network FORWARDED (TCP Flags: ACK, FIN)
10.100.0.3:51288 (host) -> 10.100.0.5:10250 (remote-node) to-network FORWARDED (TCP Flags: SYN)
```

每行四要素: **源/目的（带 identity 括号——host/world/remote-node，不是裸 IP）、方向、裁决
（FORWARDED/DROPPED）、TCP 状态**。对照 v1 时代的排障姿势（tcpdump + iptables 逐条读）:
同一条信息 hubble 一行给全，且带身份语义——这就是「净增量」里可观测性的实物。

底层数据源（不开 relay 也可用）: agent 的 `cilium-dbg monitor -v` 是同样事件的
未加工版（见 `concepts/cilium.md` 第 4 节命令④），relay 做的是聚合 + 持久 ring buffer + TLS。

### 9.4 当前形态记录

| 组件 | 状态 |
|------|------|
| cilium-cli / hubble CLI | 本机 ~/.local/bin; **k8s0 上也装了一份**（/usr/local/bin，`KUBECONFIG=/etc/kubernetes/admin.conf` 直连 apiserver，可当场 `cilium status` / `cilium hubble port-forward` + `hubble observe`——节点上排障不用回本机） |
| hubble-relay | **已启用**（Deployment 1 副本，kube-system） |
| hubble-ui | 未装（要可视化 Service Map 时: `cilium hubble enable --ui`） |
| Prometheus metrics | 未开（要接 Grafana 时在 helm values 里开） |

---

## 10. native routing 在 DO 上的实现（as-built，2026-11-27）

> 动机: tunnel 模式有 50 字节封装开销（MTU 1450），native routing 省掉它（MTU 恢复 1500）。
> 本章只记录最终成立的方案、其原理与排障要点。
> DO VPC 的平台知识（subnet/路由/源校验/成员模型）已独立成篇: `concepts/do-vpc.md`——本章只留与方案直接相关的部分。

### 10.1 原理: STATIC 路由是往 fabric 数据库登记 Pod 网段的唯一途径

**根本: DO VPC 只转发「数据库登记过的网段」的流量**。登记来自两处——子网本身
（每建一个子网，DO 自动生成一条 VPC-scoped 路由，子网成员间天然互通）和 STATIC 路由
（用户登记「任意网段 → 某个 target」，是登记**子网之外网段**的唯一途径）。
未登记的目的不转发、不解析（ARP 也免了）; 镜像约束在源侧——源网段未登记在该
droplet 名下的包同样被丢（anti-spoofing; DO 未文档化的行为，术语来自 strongSwan
云平台参考，见 10.5 来源清单）。droplet 内核里配的任何东西（路由、从属地址）对
fabric 不可见——**唯一的登记途径是 VPC subnet routes（public preview，API-only）**:

```
一条 STATIC route（destination_cidr → target_urns: ["do:droplet:<id>"]）写入 fabric 数据库，
同时声明两件事:
  ① 投递   —— 目的在该网段的包，送到目标 droplet 的 MAC（无需 ARP 解析）
  ② 源合法 —— 目标 droplet 发出的包、源地址在该网段 → 过 anti-spoofing 校验
```

这也是 DOKS VPC-native 的实现机制（其托管子网/路由可读，对照见 10.5）。

**边界条件（重要）**: STATIC 路由只作用于 **IP 转发路径**（目的在子网网段外、经网关
路由的流量），对 ARP 解析路径无效——因此 **Pod CIDR 必须在 VPC 子网网段之外**
（10.244.0.0/16 恰好如此，所有 Pod 流量必然走 IP 转发路径）。这是方案成立的前提，
选 Pod CIDR 时要保证不与 VPC 子网重叠。

**DO VPC 转发 Pod 流量的成立条件（实测归纳，四条缺一不可）**:

| # | 条件 | 原因 |
|---|------|------|
| ① | **Pod CIDR 被预注路由覆盖（= 落在 RFC1918 三段之一）** | 这是「droplet 侧零配置」的**假设前提**: cloud-init 预注的引导路由只有 `10/8`、`172.16/12`、`192.168/16`——覆盖面恰等于 RFC1918。落在三段之外的反例: CGNAT `100.64.0.0/10`（部分发行版的默认 Pod CIDR）→ 流量走公网 eth0，根本进不了 fabric，且要每台手工补引导路由——假设破灭。注意这是经验重合不是 DO 的设计保证 |
| ② | **Pod CIDR ∩ VPC 子网网段 = ∅** | 最隐蔽的条件: 目的落在子网网段内时，客户端内核走 **ARP 直连路径**（不经网关），fabric 不替路由目的地代答 ARP → 即使建了路由也不通——**同网段的「合法」地址反而是死路**; 只有子网外的目的才走「网关 → fabric 查路由」的 IP 转发路径 |
| ③ | 每个持 Pod 的 droplet 有覆盖其 Pod 网段的 STATIC 路由 | 登记 ①投递 + ②源合法化（上表二合一）; 授权**按网段**——/24 内任意 IP 可作源，Pod 动态分配/重建对路由零影响（这也是粒度必须与 IPAM 节点分网段对齐的原因） |
| ④ | 云防火墙放行相应协议 | 云防火墙对 VPC 流量同样生效; native 下漏放 UDP = 跨节点 UDP 静默消失（10.2 第 1 步） |

一句话: **「RFC1918 且在 VPC 子网之外」的 Pod 网段 + 每 droplet 一条 STATIC 路由 +
防火墙放行 → DO VPC 可转发**。

### 10.2 方案: 三步配置（步骤 2 由脚本 `deploy/cilium-native-routes.sh` 管理，幂等）

| # | 动作 | 命令要点 | 漏配的后果 |
|---|------|---------|-----------|
| 1 | 云防火墙放行 VPC UDP（**一次性平台配置，不随节点增减变化，不入脚本**） | `doctl compute firewall add-rules … --inbound-rules "protocol:udp,ports:all,address:10.0.0.0/8"` | 跨节点 UDP 全断（DNS 超时、无报错），TCP/ICMP 正常——云防火墙对 VPC 流量同样生效，v1 只放行过 8472(VXLAN) |
| 2 | 每节点一条 STATIC 路由（Pod /24 → droplet，**脚本管这部分**: `deploy/cilium-native-routes.sh`，幂等，加节点改数组重跑） | `POST /v2/vpcs/<vpc_id>/subnets/<subnet_id>/routes`，body `{"destination_cidr":"10.244.1.0/24","target_urns":["do:droplet:623817990"]}` | 对端不可达 + 本端 Pod 源被丢 |
| 3 | cilium 切换 | `helm upgrade cilium cilium/cilium --reuse-values --set routingMode=native --set ipv4NativeRoutingCIDR=10.244.0.0/16` → **`rollout restart ds/cilium`** | 参数大小写敏感（见 10.6）; ConfigMap 型变更不触发 DS 滚动 |

路由规划（粒度 = cilium cluster-pool 的每节点 /24，与 IPAM 天然对齐）:

```
k8s0 → 10.244.0.0/24 → do:droplet:623817991
k8s1 → 10.244.1.0/24 → do:droplet:623817990
k8s2 → 10.244.2.0/24 → do:droplet:623818778
```

路由挂在**默认子网**（10.100.0.0/20，droplet 所在的子网）上——VPC 没有 VPC 级路由可建
（VPC-scoped 只读），挂载点是 API 路径里的 subnet_id。droplet 侧**零配置**:
不需要任何本地静态路由（10.4 有逐跳拆解）。

### 10.3 全套验证（2026-11-27 实测）

| 验证项 | 结果 |
|--------|------|
| DNS（跨节点 UDP 53，ClusterIP 与 Pod IP 直连） | ✓ |
| 跨节点 ICMP | ✓（RTT ~1ms，与 tunnel 持平） |
| **MTU 1500**（1472 payload 通过） | ✓ —— native 的核心收益 |
| TCP ClusterIP / 公网 NodePort 32443 | ✓ HTTP 200 |
| Hubble relay | ✓ flows 正常采集 |

### 10.4 节点形态、收益与风险、回滚

**native 的节点形态**（与 tunnel 期对照）: `cilium_vxlan 设备不存在`（agent 拆除）;
路由表只剩本节点 /24 via cilium_host，**远端 Pod 网段零本地路由**——发往其它节点 Pod
的包落到 cloud-init 预注的 `10.0.0.0/8 via 10.100.0.1`（唯一命中的兜底条目），
交给 VPC 网关后由 fabric 的 STATIC 路由投递:

```
10.244.0.0/24 via cilium_host   ← cilium 层（agent 装的）: 本节点 Pod
10.0.0.0/8 via 10.100.0.1       ← droplet 层（cloud-init 装的）: 其它节点 Pod 走它
（fabric 的 3 条 STATIC）        ← fabric 层: 精确投递——内核路由表里看不见，在 DO 的数据库里
```

ipcache 的 `tunnelendpoint` 字段照旧记录目标节点 IP（字段名历史遗留，native 下含义是
「该 IP 由哪个节点持有」）。与 tunnel 的完整逐项差异表见 `concepts/cilium.md` 第 3 章（3.1）。

风险与代价（如实记录）:

- subnet routes 是 **public preview、API-only**——DO 可能改动; 排障先 `GET routes` 确认
- 加/建节点要补路由; kubeadm 重建不自动恢复（脚本可重跑）
- 云防火墙对 VPC 全段放行 UDP（原 8472-only 收紧被放宽——VPC 本身隔离，可接受）
- 依赖 fabric 行为（源校验数据库、按路由投递），DO 未文档化承诺——比 tunnel 的
  「零平台依赖」多一层耦合
- 收益: MTU 1500（+3% 大包吞吐）、免一次封装、underlay 上包可直接读

回滚（随时可退，~5 分钟）: `helm upgrade … --set routingMode=tunnel
--set ipv4NativeRoutingCIDR=null` → `rollout restart ds/cilium` → 删 3 条路由 →
（可选）回收防火墙 UDP 规则。

### 10.5 DO 平台模型（实测归纳 + 官方文档核对）

**VPC subnet 的三重角色**（2024-10 VPC 重构引入）:

1. **资源的成员归属单位**: 资源创建时选定 subnet、从中拿 IP，创建后不可换
   （本集群 3 台的 eth1 IP 来自默认 subnet 10.100.0.0/20; 成员类型含 droplet /
   kubernetes / nfs_share——NFS 服务器即 nfs_share 成员）
2. **CIDR 的声明容器**: RFC1918、/16~/28、互不重叠
3. **fabric 路由的挂载锚点**: STATIC 路由挂在 subnet 上（API 路径含 subnet_id）——
   DO 第一次有「路由表」，长在 subnet 里

**子网的生效路由是两层之和**: VPC-scoped 层（DO 维护、传播给所有子网、提供子网间
基础连通; 每建一个子网 DO 自动生成一条对应网段的 VPC 路由）+ 子网自有层（用户建的
STATIC）。注意 API 的两个列表是分开的——查「自己建的路由」用
`GET …/subnets/{id}/routes`（实测只返回自有层），查「DO 维护的传播路由」用
`GET …/vpcs/{id}/routes`。

**让源过校验的是 route 不是 subnet**——本集群从未为 10.244.x 建过 subnet，只在默认
subnet 上挂 3 条路由。（旁证: 账户里 DOKS 的 pod subnet members:0——Pod 不是 DO 的
「资源」，那些 subnet 就是纯 CIDR 声明 + 路由挂载点。）

**路由粒度: 两种可行模式**（VPC-scoped 托管路由可读，实测读出 DOKS 的 6 条）:

| | DOKS（托管） | 本集群（DIY） |
|---|--------------|-------------|
| 路由数 | O(集群)——pod /16 每集群一条（实测 10.150.0.0/16、10.153.0.0/16） | O(节点)——pod /24 每节点一条 |
| 目标 | `do:vpc_subnet:…`（节点所在 L2 域） | `do:droplet:…`（具体机器） |
| 持有者定位 | 节点 proxy ARP 代答 | 路由自带目标 MAC，无需 ARP |
| 管理方 | DO operator 自动同步 | 手工/脚本 |

DIY 选 droplet-target 的原因: 子网-target 依赖「节点替 Pod 代答 ARP」（cilium
arp-proxy 链路）; droplet-target 无此依赖。官方唯一硬约束:
"routes currently support only one target"——单 target 决定了路由数下限
（DOKS 按 /16 拆到各集群，我们按 /24 拆到各节点）。

**托管与 DIY 的边界不是能力而是时机**: 子网成员资格创建时锁定
（"You cannot move a resource to a different subnet after you create it"），
且 10.244.0.0/16 是 DO 全区域保留网段、注册不成 subnet——「DOKS 的子网-target
模式」对 DIY 双重不可达，droplet-target 路由是不重建资源前提下的唯一路径。
DOKS 能用最优形态，是因为创建集群那一刻同时规划了网段、子网、路由三件事。

官方文档核对（均与本方案逐项一致）:

- 路由 how-to（2026-09-22 版）: https://docs.digitalocean.com/products/networking/vpc/how-to/manage-subnet-routes/
  ——public preview 且 API-only; VPC-scoped 只读; 单 target; 建子网自动生成 VPC-scoped
  路由; 文档示例 `0.0.0.0/0 → droplet`（VPN 网关）——subnet routes 是通用的
  「把一段流量引到一台机器」机制，K8s Pod 路由只是用法变体
- 子网 how-to: https://docs.digitalocean.com/products/networking/vpc/how-to/manage-subnets/
  ——成员创建时锁定、members 端点只读、DOKS 可传 worker_subnet_uuid
- VPC limits: https://docs.digitalocean.com/products/networking/vpc/details/limits/
  ——保留网段（含 10.244.0.0/16）、CIDR /16~/28、单网卡单子网
  （"Resources do not currently support multiple private network interfaces"）
- API 参考: https://docs.digitalocean.com/reference/api/reference/vpc-subnets-public-preview/
  （6 端点清单）与 …/vpc-routes-public-preview/
- strongSwan（源校验的外部佐证）: https://docs.strongswan.org/docs/latest/howtos/cloudPlatforms.html
- DO VPC 博客: https://www.digitalocean.com/blog/vpc-virtual-private-cloud-behind-the-scenes
  ——VPC 端到端 L2、隔离靠 VXLAN、OvS 按 MAC/tunnel 转发

### 10.6 配置与排障要点

1. **云防火墙对 VPC 流量同样生效**——native 下漏放 UDP 的症状是「跨节点 UDP 静默消失」
   （DNS 超时、无任何报错），而 TCP/ICMP 正常。排障先查自己配过的规则，再怀疑平台。
2. **Cilium 配置变更的两个坑**: ① `routingMode` 走 cilium-config ConfigMap、不在
   Pod template 里——`helm upgrade` + `rollout status` 双双显示成功但 agent 原地不动，
   **config-only 变更后必须 `rollout restart ds/cilium`**（与 8.4 同族）; ② helm 值大小写
   敏感（`ipv4NativeRoutingCIDR` 写成 `Cidr` → 静默不落键 → agent CrashLoop 报 fatal;
   与 3.2 的 certSANs 同族——**参数名错 = 无声跳过**）。
3. **工具假象两个**: busybox 的 ping 不支持 `-M do`（测 MTU 用默认 DF 的 `-s 1472` 即可）;
   `nc -u` 发送即成功（UDP 通否只有真实请求-应答如 nslookup 才算数）。
4. **跨节点不通的逐层排查法（native 特有）**: ① `GET …/subnets/{id}/routes`
   （fabric 路由在不在）② 云防火墙入站规则（UDP 放了没）③ cilium 配置
   （rollout restart 做了没）。

---

## 附: 重建后的资产清单

| 资产 | 状态 |
|------|------|
| `deploy/kubeadm-init-v3.yaml` | **当前生效**（新 IP / svc /16 / 1.36.7 / skip addon 用法注释） |
| `deploy/kubeadm-join-v3.yaml` | **当前生效**（新 endpoint + 实际 token/hash） |
| `deploy/kubeadm-init.yaml` / `kubeadm-join.yaml` | **v1 原版保留**（flannel 集群 / svc /12 隐患版本，对应 basic1.md，从 repo 原样恢复——不要再执行） |
| `deploy/cilium-native-routes.sh` | **native routing 的路由管理脚本**（幂等; 加节点改数组重跑; 防火墙 UDP 为一次性配置不入脚本，命令在脚本头部注释） |
| `deploy/node-setup.sh` 等 | 原样复用（与 CNI 无关） |
| `deploy/nvidia-device-plugin.yaml` / `gpu-node-setup.sh` | 暂不用（无 GPU 节点），文件保留待 GPU 补货后 join |
| `deploy/qwen-*.yaml` | 暂不部署（无 GPU）; NFS PV/PVC 已就绪，模型缓存仍在 |
| `basic1.md` | v1 存档（flannel 集群），不再更新 |
