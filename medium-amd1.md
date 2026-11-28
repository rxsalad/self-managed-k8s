# K8S集群搭建 - AMD

> **机型**: CPU `s-4vcpu-8gb`（4C/8G，DO-Regular）×2; GPU `gpu-mi325x8-2048gb-fabric-contracted`
> （160C/1.26TiB，8× AMD MI325 + 8× ConnectX 400G fabric 网卡）×2。
> medium 系列: 在 DO sfo2 **自管**搭建的 K8s 学习集群 as-built（kubeadm，非 DOKS）。
> **medium-amd1.md = 从头复现的最终版**（完整重跑一遍，as-built 全为本轮实测值）。
>
> **Highlights**——本集群一次搭建里同时做到的事:
>
> 1. **Cilium native routing + DO fabric STATIC 路由**: Pod 包零封装直上 VPC
>    （无 VXLAN、无 kube-proxy，eBPF 全接管 Service/NodePort/SNAT）——第 1/2 章
> 2. **AMD GPU 全栈**: device plugin（amd.com/gpu）+ vLLM 8 卡 TP 推理端到端跑通——第 3 章
> 3. **RDMA 双层暴露**: 基础设备注入（rdma/fabricN 三件套）+ fabric 网卡独占挂载
>    （Multus + host-device），双层并用并验证 300s 容量归零/分配保持的行为模型——第 4 章
> 4. **fabric link-local 形态**: 与 DOKS 官方形态对齐（仅 fe80::、GID 寻址），
>    宿主与 Pod 内网卡行为完全一致——1.6/4.4

## 目录

- [1. 基础环境](#1-基础环境)
  - [1.1 VPC 与地址规划](#11-专用-vpc-self-managed-k8s-vpc) / [1.2 防火墙](#12-防火墙-rs-sfo2-cluster) / [1.3 节点创建](#13-节点创建2-cpu--2-gpu) / [1.4 应用防火墙](#14-应用防火墙把-4-台节点挂到-rs-sfo2-cluster) / [1.5 路由表与连通性](#15-路由表分析与连通性实测) / [1.6 RDMA 网络](#16-gpu-节点-rdma-网卡配置与测试) / [1.7 引导路由](#17-pod-网段引导路由native-routing-的-droplet-侧前提)
- [2. 集群搭建](#2-集群搭建kubeadm--cilium--native-routing)
  - [2.1 总体规划](#21-总体规划) / [2.2 节点环境](#22-节点基础环境--引导路由) / [2.3 init + Cilium](#23-kubeadm-init--cilium-安装) / [2.4 join + 路由 + 验证](#24-worker-join--static-路由--验证) / [2.5 路由表检测](#25-节点路由表检测cilium-native-模式下的形态) / [2.6 通信验证](#26-应用部署与通信验证)
- [3. GPU 节点配置](#3-gpu-节点配置amd-mi325)
  - [3.1 规划](#31-规划) / [3.2 Node 标签](#32-node-标签) / [3.3 AMD device plugin](#33-amd-device-plugin-部署) / [3.4 验证](#34-验证)
- [4. RDMA 设备与多网卡暴露](#4-rdma-设备与多网卡暴露)
  - [4.1 基础配置规划](#41-基础配置规划-rdma-shared-device-plugin) / [4.2 基础配置部署](#42-基础配置部署) / [4.3 基础配置验证](#43-基础配置验证) / [4.4 fabric 网卡独占使用: Multus + NAD](#44-fabric-网卡独占使用-multus--nad-host-device-挂卡) / [4.5 联合测试](#45-联合测试-gpu--rdma)
- [附录: 集群终态 / 相关链接](#附录-相关链接)

---

## 1. 基础环境

技术路线: **Cilium native routing**——Pod 包不经 VXLAN 封装、原始 IP 直接上 VPC fabric，
STATIC 子网路由投递（目的侧）+ 网段登记合法化源地址（源侧），MTU 1500、零封装开销。
依赖三个平台侧配合（全部在 DO 上验证可行）:

1. **每节点一条 Pod 网段 STATIC 路由**——target 只能是 droplet（subnet-target 为 DO 托管专用）
2. **云防火墙放行 VPC UDP**——Pod 跨节点 UDP 不封装，漏放即静默丢
3. **droplet 侧引导路由**——把 Pod 网段流量交给 VPC 网关

### 1.1 专用 VPC: self-managed-k8s-vpc

**CIDR 规划**:

- VPC 网段不能跨 region 重叠（账户级约束）——选段前先做全账户普查
- 选定 **VPC 10.112.0.0/20**、**Pod 10.200.0.0/16**、**Service 10.96.0.0/16**

普查命令:

```bash
TOKEN=$(python3 -c "import yaml; print(yaml.safe_load(open('$HOME/.config/doctl/config.yaml'))['access-token'])")
curl -sS -H "Authorization: Bearer $TOKEN" "https://api.digitalocean.com/v2/vpcs?per_page=100"
```

规划输入:

| 类别 | 网段 | 归属 |
|------|------|------|
| 账户 VPC（21 个） | 10.100~134 各 /20 | 各 region 默认 VPC + kserve/lab + 本集群 |
| DO 锚点段 | 10.46.0.0/16 | sfo2 droplet 的 eth0 辅助地址 |
| DO 保留段 | 10.244/16、10.245/16、10.246/24、10.229/16 | 全区域保留 |
| 本集群 RDMA 轨 | 8 轨独立链路，link-local only（1.6） | GPU 节点卡对卡 |

选定:

| 项 | 值 | 理由 |
|----|-----|------|
| Pod CIDR | **10.200.0.0/16** | RFC1918; 不在已占用/保留段; 不与本 VPC 子网重叠 |
| Service CIDR | **10.96.0.0/16** | 不上 wire，与全部真实网段不重叠即安全 |
| 每节点分配 | kubernetes IPAM: 每节点 /24 | /16 容量 256 节点 |
| 双栈 | 不启用 | — |

VPC as-built:

| 项 | 值 |
|----|-----|
| VPC | **self-managed-k8s-vpc**，sfo2 |
| VPC ID | `574c8e03-1f0b-4a3b-80f6-9d6983652095` |
| 网段 | **10.112.0.0/20** |
| 默认子网 | `62c80b70-178a-4031-be3f-fdc15eff3e71` |

```bash
# 建 VPC
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  "https://api.digitalocean.com/v2/vpcs" \
  -d '{"name":"self-managed-k8s-vpc","region":"sfo2","ip_range":"10.112.0.0/20"}'

# 确认默认子网
curl -sS -H "Authorization: Bearer $TOKEN" \
  "https://api.digitalocean.com/v2/vpcs/574c8e03-1f0b-4a3b-80f6-9d6983652095/subnets"
```

> 后续建 droplet 用 `--vpc-uuid 574c8e03-1f0b-4a3b-80f6-9d6983652095`。

### 1.2 防火墙: rs-sfo2-cluster

作用范围: **仅 eth0（公网）与 eth1（VPC）**——RDMA 网卡（eth2~eth9，独立 fabric）不受约束。

规则: VPC 网段全放（tcp/udp/icmp，UDP 全放是 native routing 的前提）+ 家出口 IP 放 tcp/icmp; 出站全开。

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

API 要点: ports 不收 "all"（用 `1-65535`）; 显式挂载上限 10 台（突破: 按 tag 挂载 `POST /v2/firewalls/{id}/actions/add_tags`，跨 region 生效）。

### 1.3 节点创建（2 CPU + 2 GPU）

size 与镜像查询: `medium-labs/query-sizes-images.sh`（可用 size / Ubuntu 24.04 镜像 / GPU base 镜像）。
关键值: `s-4vcpu-8gb`、镜像 `255376831`（ubuntu-24-04-x64）、GPU 镜像 `252246858`（gpu-amd-base，ROCm 栈）。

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

# GPU（server 指定物理机）
# k8s2: server=sfo2node2327, name=rs-sfo2-k8s2-mi325x8
# k8s3: server=sfo2node2313, name=rs-sfo2-k8s3-mi325x8
# size=gpu-mi325x8-2048gb-fabric-contracted, image=252246858
```

as-built:

| 节点 | 角色 | Droplet ID | 公网 IP | VPC IP | 硬件 |
|------|------|-----------|---------|--------|------|
| rs-sfo2-k8s0 | control-plane | 624196332 | 143.110.194.1 | 10.112.0.2 | 4C/8G |
| rs-sfo2-k8s1 | worker | 624196333 | 206.189.167.211 | 10.112.0.3 | 4C/8G |
| rs-sfo2-k8s2-mi325x8 | worker (GPU) | 624196338 | 165.227.5.179 | 10.112.0.4 | 160C/1280G / 8× MI325 |
| rs-sfo2-k8s3-mi325x8 | worker (GPU) | 624196341 | 104.248.209.137 | 10.112.0.5 | 同上 |

系统版本:

| | OS | Kernel | GPU 栈 |
|---|-----|--------|--------|
| CPU 节点 | Ubuntu 24.04.5 | 6.8.0-149 | — |
| GPU 节点 | Ubuntu 24.04.5 | 6.8.0-147 | ROCm 10.0.0-4 / amdgpu 7.1.3 |

### 1.4 应用防火墙

```bash
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  "https://api.digitalocean.com/v2/firewalls/8d67ff83-af00-4697-9df6-b8fc19ef51f1/droplets" \
  -d '{"droplet_ids":[624196332,624196333,624196338,624196341]}'
```

### 1.5 路由表分析与连通性实测

裸路由表（四台一致，GPU 机另有 eth2~eth9 略）:

```
default via <公网网关> dev eth0          ← 出公网（含 RFC1918 目的）
10.46.0.0/16 dev eth0                   ← DO 锚点网段
10.112.0.0/20 dev eth1                  ← VPC 本地子网（直连）
<公网IP所在>/{20~21} dev eth0           ← 公网邻居网段
```

连通性实测:

| 测试 | 结果 |
|------|------|
| 外网 ping / HTTPS | ✓ RTT 1.5~1.9ms / 301 |
| eth1 互访（12 方向） | ✓ 全通 |
| VPC 网关 / resolver | ✓ 可达 |

VPC 网关:

```bash
curl 169.254.169.254/metadata/v1/interfaces/private/0/ipv4/gateway   # → 10.112.0.1
```

- 网关 = VPC 网段第一个可用地址（.1，实测一致）
- 响应 ping——可作排障手段
- 职责: fabric 内部路由器的子网接入点（子网间/peering/STATIC 路由流量的下一跳），不管上网

### 1.6 GPU 节点 RDMA 网卡配置与测试

GPU 节点 eth2~eth9 = 8× ConnectX VF（mlx5_0~7）:

| 项 | 值 |
|----|-----|
| 驱动 | `mlx5_core`（DKMS）: 24.10-5.1.6 |
| RDMA 栈 | Mellanox OFED 2410mlnx54 |
| 网卡命名 | eth2~eth9（mlx5）; eth0/eth1 为 virtio |

rail-only 布局: 每张网卡一条独立链路、节点间卡对卡直连。MTU 4200。

**地址方案: IPv6 link-local only（与 DOKS 形态一致）**——不为 fabric 配任何 IPv4，
接口置起后内核自动生成 fe80::。RDMA 数据面走 GID 寻址（RoCEv2），不依赖 L3 IPv4;
整卡挂入 Pod（4.4）时无地址可清，宿主/容器内形态一致。

> 演进注: 最初按 IPv4 rail 配置（每轨 192.168.5x.0/24，`90-roce-fabric-rs-sfo2-k*.yaml`
> 留档），后发现 host-device 整卡挂载会清空 IPv4（4.4），遂切换为 link-local——
> 链路层行为（rail4 不通）两种方案下完全一致。

配置: `medium-labs/90-roce-fabric-ll-rs-sfo2-k8s2.yaml` / `90-roce-fabric-ll-rs-sfo2-k8s3.yaml`。

| 轨 | mlx5 | 接口 | k8s2 fe80::（后缀） | k8s3 fe80::（后缀） |
|----|------|------|--------------------|---------------------|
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
# netplan 要点: 仅 dhcp4/6: false + mtu 4200，不配 addresses → link-local 自动生成
```

验证:

| 项 | 结果 |
|----|------|
| 设备状态 | 8× ACTIVE，eth2~9 UP（仅 fe80::，MTU 4200） |
| 逐轨 ping（`ping -6 -I ethN <对端 fe80::>`） | 7 轨全通; rail4（eth5）不通——与 IPv4 时期一致，链路层问题 |
| MTU 4200 | ✓ |

> link-local 的特性: 不可路由，ping 必须显式指定源接口（`-I`）;
> fe80:: 的存在性本身即链路健康探针（接口 UP 且 NDP 正常才会生成）。

**用户态接口模块**——gpu-amd-base 镜像只加载 RDMA 通信所需模块，
两个"用户态接口"模块需手动补齐（缺一 → `/dev/infiniband/` 下对应字符设备
缺失 → 后续 device plugin 注册数为 0，见 4.2）:

| 内核模块 | 生成设备节点 | 用途 |
|---------|------------|------|
| `ib_uverbs`（随 mlx5_ib 自带） | `uverbs0~7` | verbs API 入口（QP/MR/post_send） |
| **`rdma_ucm`** | `rdma_cm` | 用户态连接管理（RDMA 连接建立/地址解析） |
| **`ib_umad`** | `umad0~7` | 用户态 MAD（子网管理/性能查询工具用） |

```bash
# 两台 GPU 节点各执行一次（并持久化，重启不丢）
ssh root@$gpu_ip 'modprobe rdma_ucm && modprobe ib_umad && \
  printf "rdma_ucm\nib_umad\n" > /etc/modules-load.d/rdma-devs.conf'
# 自查: ls /dev/infiniband/ → uverbs0~7 + rdma_cm + umad0~7 齐全
```

### 1.7 Pod 网段引导路由（native routing 的 droplet 侧前提）

Pod 网段流量须进 VPC 网关交给 fabric 投递，droplet 侧需一条引导路由。

| 方式 | 做法 | 取舍 |
|------|------|------|
| **手工 netplan**（采用） | `/etc/netplan/99-pod-route.yaml` | 只覆盖 Pod 网段、不依赖 VPC 状态 |
| peering 自动注入 | VPC 建 peering → vendor 脚本注入 RFC1918 | 零配置但与 VPC 状态绑定 |

配置文件: `medium-labs/99-pod-route.yaml`，分发与执行在 2.2（四台并行）与
node-setup 同批进行。生效后的路由形态:

```
10.200.0.0/16 via 10.112.0.1 dev eth1 proto static metric 101
```

---

## 2. 集群搭建（kubeadm + Cilium + Native Routing）

### 2.1 总体规划

| 项 | 决策 | 理由 |
|----|------|------|
| K8s 版本 | v1.36（pkgs.k8s.io） | apt-mark hold 锁版本 |
| init | `--skip-phases=addon` + 补装 CoreDNS | kube-proxy 不部署 |
| Pod CIDR | 10.200.0.0/16，IPAM `kubernetes` 模式 | Cilium 消费 Node.podCIDR，单一分配器 |
| Service CIDR | 10.96.0.0/16 | 1.1 规划值 |
| CNI | Cilium 1.20.5，`routingMode=native` | 第 1 章技术路线 |
| kube-proxy | 不部署，`kubeProxyReplacement=true` | eBPF 接管 Service |
| node-ip | kubeadm config 注入 eth1 地址 | DO 双网卡，从源头写对 |

native 模式前提自查:

| # | 前提 | 状态 |
|---|------|------|
| ① | Pod CIDR ⊆ RFC1918 | ✓ |
| ② | Pod CIDR ∩ VPC 子网 = ∅ | ✓ |
| ③ | 每节点 droplet-target STATIC 路由（匹配实际 Pod /24） | ✓（2.4） |
| ④ | 云防火墙 VPC UDP 全放 | ✓（1.2/1.4） |
| ⑤ | droplet 侧引导路由 | ✓（1.7） |

> 回滚: `routingMode=tunnel` 只需 helm 改参数 + rollout restart。

### 2.2 节点基础环境 + 引导路由

> ⚠️ 复现实测: 节点创建后立即跑 node-setup 可能撞上 cloud-init 的 apt 锁
> （"Could not get lock /var/lib/apt/lists/lock"），kubeadm 静默装不上。
> 先确认 `fuser /var/lib/apt/lists/lock` 为空或 `which kubeadm` 成功再继续。

```bash
# node-setup.sh（kubeadm/containerd/sysctl），四台并行
for ip in <4台公网IP>; do
  scp medium-labs/node-setup.sh root@$ip:/root/
  ssh root@$ip 'bash /root/node-setup.sh' &
done; wait

# 引导路由（1.7），四台各一份
for ip in <4台公网IP>; do
  scp medium-labs/99-pod-route.yaml root@$ip:/etc/netplan/99-pod-route.yaml
  ssh root@$ip 'chmod 600 /etc/netplan/99-pod-route.yaml && netplan apply'
done
```

### 2.3 kubeadm init + Cilium 安装

```bash
# init（config: medium-labs/kubeadm-init-sfo2.yaml）
scp medium-labs/kubeadm-init-sfo2.yaml root@<k8s0>:/root/
ssh root@<k8s0> '
  kubeadm init --config /root/kubeadm-init-sfo2.yaml --skip-phases=addon
  kubeadm init phase addon coredns --config /root/kubeadm-init-sfo2.yaml
  kubeadm token create --print-join-command'

# 本地 kubeconfig
scp root@<k8s0>:/etc/kubernetes/admin.conf ~/.kube/k8s-learning/config
sed -i 's|https://10.112.0.2:6443|https://143.110.194.1:6443|' ~/.kube/k8s-learning/config

# Cilium（values: medium-labs/cilium-values-sfo2.yaml——首装不含 customConf，
#          该 flag 在 4.4 装 Multus 前经 overlay 追加）
helm install cilium cilium/cilium --version 1.20.5 -n kube-system \
  -f medium-labs/cilium-values-sfo2.yaml
```

**Cilium tolerations**: values 文件里设了 `operator: Exists`（广谱容忍）——CNI agent
必须在所有节点跑，不容忍任意污点。如果逐条列举（只容忍特定 key），会因丢失默认的
control-plane 容忍 + agent-not-ready 污点死锁导致 DESIRED=0（详见 3.2）。

### 2.4 Worker join + STATIC 路由 + 验证

```bash
# join config 生成（node-ip 写对——裸 join 会用公网 IP）
bash medium-labs/gen-join-configs.sh <token> <caCertHash>
# scp 到各节点后 kubeadm join --config

# STATIC 路由（读 Node.podCIDR，删旧建新，幂等）
bash medium-labs/sync-pod-routes.sh
```

IPAM 采用 `kubernetes` 模式——Cilium 直接消费 Node.spec.podCIDR（单一分配器），
Node.podCIDR 即唯一事实来源。

验证:

| 测试 | 结果 |
|------|------|
| 跨节点 Pod ping（12 方向） | ✓ |
| MTU 1500 | ✓ |
| DNS | ✓ |
| 4 节点 INTERNAL-IP | ✓ 全为 10.112.0.x |
| iptables 无 kube-proxy 链 | ✓（无 KUBE-SERVICES/NAT/SEP; 仅 kubelet 自带 KUBE-FIREWALL，属正常） |

### 2.5 节点路由表检测（Cilium native 模式下的形态）

以 k8s1 为例:

```
default via 206.189.160.1 dev eth0
10.46.0.0/16 dev eth0
10.112.0.0/20 dev eth1
206.189.160.0/20 dev eth0
10.200.0.0/16 via 10.112.0.1 dev eth1  proto static metric 101     ← 引导路由
10.200.1.0/24 via 10.200.1.115 dev cilium_host proto kernel         ← 本节点 Pod
10.200.1.115 dev cilium_host proto kernel scope link                ← cilium_host
```

路由决策:

| 目的 | 命中 | 走哪 |
|------|------|------|
| 本节点 Pod | `/24 via cilium_host` | cilium_host → eBPF → Pod |
| 远端 Pod | `/16 via 10.112.0.1` | eth1 → VPC 网关 → fabric STATIC → 对端 |
| VPC / 公网 | 裸状态 | eth1 直连 / eth0 default |

节点路由表里**没有一条写着其它节点的 Pod 网段**——远端路由全部在 fabric 的 STATIC 路由里。

### 2.6 应用部署与通信验证

部署 `medium-labs/myapp.yaml`（4 副本 Deployment + NodePort Service 30080）:

```bash
kubectl apply -f medium-labs/myapp.yaml
kubectl wait --for=condition=Ready pod -l app=myapp --timeout=120s
```

实测 Pod 分布: k8s1×1、k8s2-G×2、k8s3-G×1（跨 3 台 worker）。

#### 场景 ① Pod → Pod（跨节点）

```bash
kubectl exec <pod-a> -- wget -qO- -T 3 http://<pod-b-ip>:8888/
```

数据面逐跳:

```
Pod A 发包 → eth0（Pod netns）
  → lxc（宿主端）→ cil_from_container（TCX eBPF）
    查 ipcache: 目的远端 → 不封装（native 模式）
  → cilium_host → 内核转发
  → 路由: 10.200.0.0/16 via 10.112.0.1 dev eth1（引导路由）
  → eth1 → VPC 网关 10.112.0.1
  → DO fabric 查 STATIC 路由: 10.200.x.0/24 → do:droplet:<对端ID>
  → 对端 eth1 → eBPF 查 ipcache（身份+策略判定）
  → bpf_redirect → 对端 Pod 的 lxc → Pod B eth0
```

关键: fabric 的 STATIC 路由完成跨节点投递 + 源合法化; 节点路由表不写远端网段。

#### 场景 ② Pod → ClusterIP

```bash
kubectl exec <pod-a> -- wget -qO- -T 3 http://<clusterIP>/
```

数据面逐跳:

```
Pod A 发包到 ClusterIP（如 10.96.207.210:80）
  → lxc → cil_from_container（TCX eBPF）
    查 LB map: "10.96.207.210:80 是 Service" → 挑一个 endpoint
    DNAT: 10.96.207.210:80 → 10.200.x.y:8888（后端 Pod 真实 IP）
  → DNAT 后目的已是 Pod IP → 走场景 ① 的路径到达对端
  → 回程: 对端 Pod 直接以自己 IP 应答
    conntrack 记住 DNAT 映射 → Pod A 收到的包源=后端 Pod IP
    （Cilium 的 conntrack map，不是内核 netfilter）
```

关键: ClusterIP 是 eBPF 幻影（LB map + DNAT），从不上 wire; DNAT 后就是普通 Pod-to-Pod。

#### 场景 ③ Internet → NodePort

```bash
for ip in 143.110.194.1 206.189.167.211 165.227.5.179 104.248.209.137; do
  echo "$ip:30080 → $(curl -sS -o /dev/null -m 5 -w '%{http_code}' http://$ip:30080 2>/dev/null)"
done
```

数据面逐跳:

```
外部客户端 → 节点公网 IP:30080
  → eth0 → cil_from_netdev（TCX eBPF）
    nodePort.addresses 匹配该公网 IP → NodePort 逻辑认领
    查 LB map: DNAT → 后端 Pod IP:8888
  → DNAT 后目的是 Pod IP:
    同节点 → bpf_redirect 直达（不经 eth1）
    异节点 → 走场景 ① 的路径（引导路由 → fabric STATIC）
  → 回程: 对端应答 → eBPF 反 DNAT（源=节点公网IP:30080）→ 外部客户端
```

关键: 无 kube-proxy——eBPF 在 eth0 的 TCX 挂载点直接处理 NodePort; 公网 IP 须在 `nodePort.addresses` 里（DO eth0 双地址触发「优先私网」漏选公网 IP）。

#### 场景 ④ Pod → Internet

```bash
kubectl exec <pod> -- wget -qO- -T 5 http://ifconfig.me    # 看出口 IP
kubectl exec <pod> -- nslookup -timeout=3 digitalocean.com  # DNS
```

数据面逐跳:

```
Pod 发包到外部 IP（如 1.1.1.1）
  → lxc → cil_from_container（TCX eBPF）
    查 ipcache: 目的不在集群 → 转发到宿主协议栈（无封装）
  → cilium_host → 内核转发
  → 路由: default via <公网网关> dev eth0
    （10.200.0.0/16 引导路由不命中——目的不在 Pod 网段）
  → SNAT（MASQUERADE）: 源 IP 10.200.x.y → 节点公网 IP
    Cilium IPTables 模式（cilium-dbg status: Masquerading: IPTables）
  → eth0 出公网
  → 回程: 公网网关 → 节点 → conntrack 反 SNAT → Pod IP
    → 10.200.x.0/24 via cilium_host → eBPF → Pod
```

关键: **Pod 的公网身份 = 宿主机公网 IP**（SNAT 出、conntrack 回）; SNAT 在转发路径
的最后一步（eBPF 判定完 → 内核路由完 → 出网卡前），Pod IP 全程保持在路由决策里。

实测: 出口 IP = 节点公网 IP（如 k8s2 的 Pod 出口为 165.227.5.179）; DNS 解析正常。

#### 测试结果汇总

| 通信路径 | 测试数 | 结果 |
|----------|--------|------|
| Pod → Pod（跨节点） | 4 组互访 | ✓ ×4 |
| Pod → ClusterIP | 2 组 | ✓ ×2 |
| Internet → NodePort | 4 台公网 IP | ✓ HTTP 200 ×4 |
| Pod → Internet | HTTP / DNS / 出口 IP | ✓ |

---

## 3. GPU 节点配置（AMD MI325）

本章采用 **AMD device plugin** 方案（`amd.com/gpu` 扩展资源计数分配，与 basic1 的 NVIDIA device plugin 同构）。节点侧零配置——ROCm 用户态库在容器镜像里，宿主机只需内核驱动 + /dev/kfd。

### 3.1 规划

**AMD vs NVIDIA 的根本差异**:

| | NVIDIA (basic1.md) | AMD MI325 (本章) |
|---|---|---|
| 设备节点 | /dev/nvidia0 + /dev/nvidiactl + /dev/nvidia-uvm | **仅 /dev/kfd** |
| 驱动注入 | 必须靠 nvidia-container-toolkit（宿主机驱动挂载进容器） | **ROCm 库装在容器镜像里**，宿主机只需内核驱动 + /dev/kfd |
| 设备插件 | NVIDIA device plugin（nvidia.com/gpu） | AMD device plugin（amd.com/gpu） |
| Pod 里用 GPU | runtimeClassName: nvidia + nvidia.com/gpu: 1 | amd.com/gpu: 1 + ROCm 镜像（无 runtimeClass） |

决策:

| 项 | 决策 | 理由 |
|----|------|------|
| 设备插件 | ROCm 官方 k8s-device-plugin（DaemonSet） | 与 basic1 的 NVIDIA 方式对称 |
| GPU Pod 镜像 | rocm/pytorch（现成验证工具） | 开箱含 rocm-smi / PyTorch / HIP |
| 污点 | 不加（学习集群简化） | 4 台集群 GPU Pod 落哪台都行 |
| 标签 | gpu-vendor=amd + gpu-count=8 + gpu-model=mi325 | 调度选择器用 |

### 3.2 Node 标签与污点

**加污点前必须先给 Cilium 补 toleration**——自定义 `tolerations` 会覆盖默认值，
必须用 `operator: Exists`（广谱容忍），不能用逐条列举（丢失 control-plane 容忍 +
触发 agent-not-ready 污点死锁: agent 不在 → Cilium 打污点 → DS 不容忍 → 永远不在）。
已在 `cilium-values-sfo2.yaml` 配置好。

```bash
# 标签
kubectl label node rs-sfo2-k8s2-mi325x8 gpu-vendor=amd gpu-count=8 gpu-model=mi325
kubectl label node rs-sfo2-k8s3-mi325x8 gpu-vendor=amd gpu-count=8 gpu-model=mi325

# 污点（Cilium toleration 已就绪）
kubectl taint node rs-sfo2-k8s2-mi325x8 gpu=amd:NoSchedule
kubectl taint node rs-sfo2-k8s3-mi325x8 gpu=amd:NoSchedule
```

| 层 | 标签/污点 | 消费者 |
|----|----------|--------|
| 厂商 | `gpu-vendor=amd` | device plugin / 负载 nodeSelector |
| 型号 | `gpu-model=mi325` | 负载按型号调度 |
| 数量 | `gpu-count=8` | 信息性 |
| 污点 | `gpu=amd:NoSchedule` | GPU Pod 须 tolerate; Cilium 已容忍（operator: Exists） |

### 3.3 AMD device plugin 部署

配置: `medium-labs/amd-device-plugin.yaml`（DaemonSet，基于 ROCm 官方
[k8s-device-plugin](https://github.com/ROCm/k8s-device-plugin) v1.31.0.12）。

```bash
kubectl apply -f medium-labs/amd-device-plugin.yaml
```

与 NVIDIA device plugin 的差异: **不需要任何节点侧配置**（无 toolkit、无自定义
runtime）——ROCm 用户态库在容器镜像里，宿主机只需内核驱动 + /dev/kfd（gpu-amd-base
镜像已就绪）。device plugin 挂 /sys 枚举 GPU、注册 `amd.com/gpu` 扩展资源。

验证:

```bash
kubectl describe node rs-sfo2-k8s2-mi325x8 | grep amd.com/gpu
# → amd.com/gpu: 8
```

### 3.4 验证: GPU Pod 可用性

部署 `medium-labs/qwen-mi325.yaml`（vLLM on 8× MI325，Qwen3-8B）作为端到端验证:

```bash
kubectl apply -f medium-labs/qwen-mi325.yaml
kubectl wait --for=condition=Ready pod -l app=qwen --timeout=600s
```

验证结果:

| 项 | 结果 |
|----|------|
| `amd.com/gpu: 8` 资源分配 | ✓（Pod 落位 rs-sfo2-k8s2-mi325x8，8 卡全部分配） |
| NCCL 初始化 | ✓（world_size=8, rank 0~7, backend=nccl） |
| vLLM 模型加载 | ✓（Qwen3-8B，tensor_parallel_size=8） |
| `GET /v1/models` | ✓ 返回 Qwen/Qwen3-8B |
| `POST /v1/chat/completions` | ✓ 推理正常（prompt 9 / completion 50 tokens） |

数据面链路: 公网 → NodePort 30800 → eBPF → DNAT → GPU Pod → /dev/kfd → MI325 ×8

配置文件: `medium-labs/qwen-mi325.yaml`（vLLM 服务端）、
`medium-labs/test-server.yaml`（开发/调试容器）。

---

## 4. RDMA 设备与多网卡暴露

> 承接 1.6（RDMA fabric 网络就绪）与第 3 章（GPU 层）——本章解决"Pod 怎么拿到
> RDMA 通信能力"的问题，是通向跨节点 GPUDirect RDMA / NCCL 多轨的最后一段。

**RDMA 应用（NCCL/RCCL）在容器里需要三样东西**——这是本章的根本出发点:

1. **RDMA 字符设备**（`/dev/infiniband/` 下 uverbs/rdma_cm/umad）——verbs API 入口，
   创建 QP/MR 等 RDMA 资源
2. **以太网接口**（承载 RoCE 的 fabric 网卡）——RDMA 报文的物理出口;
   IP/MTU/GID 等网络属性定义在这一层
3. **带外 TCP 控制通道**——rank 间 bootstrap/交换连接信息
   （场景上用 Pod 的 Cilium eth0 或节点 eth1 承担），数据面就绪后不再参与

本章按依赖顺序分两部分，**4.1~4.3 是必备基础，4.4 是 Pod 独占使用
RDMA 网卡的可选方案**:

**基础（4.1~4.3）: RDMA 设备注入**。RDMA Shared Device Plugin 把
`/dev/infiniband/` 下的字符设备注册为 `rdma/fabricN` 扩展资源，Pod 请求后
kubelet 注入 uverbs 三件套。没有这一层，Pod 里根本没有 uverbs 设备，一切
RDMA 无从谈起——它是所有 RDMA Pod 的必备前提。注入后 RDMA 报文仍从**宿主机**
网络栈的 fabric 网卡出去，网卡不动、多 Pod 可共享（rdmaHcaMax 记账）。

**网卡独占（4.4）: fabric 整卡挂载**。Multus + host-device 把
宿主机网卡**整块移入** Pod netns，给 Pod 对网卡的完全控制（含 MTU/链路属性，
接口名可用 annotation 别名改）。代价是天然独占: 一张卡同一时间只进一个 Pod，
且宿主机 netns 里该网卡消失（对基础层的容量影响见 4.4 副作用段）。

**架构位置**:

```
第 1 章: RDMA fabric 网络配置（IP/MTU/连通性）          ← 网络层
第 3 章: AMD GPU device plugin（amd.com/gpu）            ← GPU 层
第 4 章: RDMA 设备注入（基础）+ fabric 网卡独占挂载        ← 本章
后续:   跨节点 NCCL 多轨带宽测试（p2p）                  ← 应用层
```

### 4.1 基础配置规划: RDMA Shared Device Plugin

**选型**: Mellanox [k8s-rdma-shared-dev-plugin](https://github.com/Mellanox/k8s-rdma-shared-dev-plugin)
（DaemonSet + ConfigMap，资源名自定义，每设备可共享给 N 个 Pod）。

**配置设计**:

| 项 | 决策 | 理由 |
|----|------|------|
| 资源命名 | `rdma/fabric0` ~ `rdma/fabric7` | 与 1.6 的轨名对齐，NCCL 多轨亲和可按轨请求 |
| 共享数 | `rdmaHcaMax: 100` | 每卡可被 100 个 Pod 共享; 请求 N 只是占 N 个记账 ID，注入的设备相同 |
| 范围 | 8 轨全注册（含 rail4） | rail4 链路不通（1.6），注册无害——RDMA P2P 尚可一试 |
| Node | 仅 GPU 节点（nodeSelector `gpu-vendor=amd`） | RDMA 网卡只在 GPU 节点 |
| Toleration | `gpu` key | GPU 节点有污点 |

**注入语义**: Pod 请求 `rdma/fabricN: 1`，kubelet 经 plugin Allocate 注入
`/dev/infiniband/uverbsN + rdma_cm + umadN`（rwm）三件套——即该轨 verbs 设备
加全局连接管理/MAD 设备，正是 NCCL/GPUDirect RDMA 需要的用户态接口。

### 4.2 基础配置部署

配置: `medium-labs/rdma-shared-device-plugin.yaml`（ConfigMap + DaemonSet）。

**宿主机前提**: `/dev/infiniband/` 三件套齐全（1.6 已完成——用户态接口模块
`rdma_ucm`/`ib_umad` 已加载并持久化）。plugin 注册设备时逐一验证三个字符
设备节点（源码 `requiredRdmaDevices`），任一缺失 → 该设备被拒绝 →
资源注册数为 0。

ConfigMap 的 `configList` 按 1.6 的 8 轨逐轨注册（`ifNames` 用**宿主机网卡名**匹配）:

```json
{"resourceName": "fabric0", "rdmaHcaMax": 100, "selectors": {"ifNames": ["eth2"]}}
// … fabric1~fabric7 → eth3~eth9
```

DaemonSet 要点: `privileged: true`（需访问 /dev/infiniband）、
mount `/dev/` 与 `/sys/`（设备发现）、**`hostNetwork: true`**（plugin 经 netlink
按 `ifNames` 解析网卡，容器 netns 里必须能看到 eth2~eth9）、
nodeSelector `gpu-vendor=amd`（仅 GPU 节点）。

```bash
kubectl apply -f medium-labs/rdma-shared-device-plugin.yaml
kubectl -n kube-system rollout status ds/rdma-shared-dev-plugin
```

as-built: 两台 GPU 节点各一个 plugin Pod Running（hostNetwork，Pod IP = 节点 eth1 IP）;
日志 8 条 `exposing "100" devices`，即 8 轨资源全部注册成功。

### 4.3 基础配置验证

```bash
kubectl describe node rs-sfo2-k8s2-mi325x8 | grep 'rdma/fabric'
```

as-built（两台 GPU 节点一致）:

| 资源 | 容量 | 说明 |
|------|------|------|
| `rdma/fabric0` ~ `rdma/fabric7` | 各 **100** | 每轨 1 张 uverbs 设备 × rdmaHcaMax 100 共享 |
| Pod 请求后注入 | uverbsN + rdma_cm + umadN | 三件套全部挂进容器（kubelet checkpoint AllocResp 可证） |

日志佐证: 每 fabric 一条 `exposing "100" devices`（8 条）。
virtio 网卡（eth0/eth1）报 `RDMA device not found` 属预期——非 RDMA 设备。

### 4.4 fabric 网卡独占使用: Multus + NAD（host-device 挂卡）

基础层（4.1~4.3）之上，若 Pod 还需要**直接持有 fabric 网卡**（独立网络栈、
独占接口），有若干技术方案——本质都是"把宿主机网卡引入 Pod netns"的不同方式:

| 方案 | 做法 | 特点 |
|------|------|------|
| **host-device**（本节采用） | 整块物理网卡移入 Pod netns | 物理卡独占; 一卡一 Pod; 网卡离开宿主机 |
| ipvlan（multus NAD） | 在宿主网卡上创建 ipvlan 子接口进 Pod | 多 Pod **共享**同一物理卡（共用 MAC）——DO 文档的 RDMA 共享方案 |
| hostNetwork | Pod 直接用宿主机 netns | 零 CNI 开销; 但 Pod 间端口冲突、无网络隔离 |

本集群采用 **host-device**: 学习集群单任务独占 GPU 节点，独占物理卡最直接、
无虚拟层; 需要多 Pod 共享一张卡时再切 ipvlan 方案。

**host-device 的缺省行为——裸卡进 Pod**。host-device 把网卡移入 Pod netns 时
**不做任何地址配置**（除非 NAD config 显式写 `ipam` 段）; 且 netns 迁移本身会
清空设备上的地址与路由（内核行为，dummy 口实验可复现）。实测 Pod 内 fabric
接口的形态:

| 属性 | 移入 Pod 后 | 说明 |
|------|------------|------|
| MAC / MTU 4200 | 保留 | 设备属性随迁移保留 |
| 链路状态 | UP（host-device 置起） | `rdma link` 映射完好，8 轨 PORT_ACTIVE |
| 地址 | 清空后 fe80:: 原样重生 | netns 迁移清地址; link-local 由 MAC 经 EUI-64 生成，宿主/容器内**完全一致** |

fabric 本就是 link-local only（1.6），无 L3 IPv4 可言——**宿主与容器内的网卡
形态完全一致**，整卡迁移对 RDMA/GID 通信零影响（GID 即 fe80 派生，迁移前后不变）。
这与 DO 官方 DOKS 形态一致。若未来需要 Pod 内 IPv4，两个途径: NAD config 加
`ipam` 段（host-device 支持 static/host-local），或容器内手动 `ip addr add`。

**Multus（thick 版）**: 多网卡 CNI meta-plugin——主网卡仍由 Cilium 分配
（clusterNetwork 委托给 Cilium），附加网卡按 Pod annotation 引用的 NAD 配置。
thick 版使用 CRD-based（NetworkAttachmentDefinition）委托模式，较 thin 版
具备 daemonset 自身健康检查与就绪探针。

**Cilium 共存前提——`cni.customConf: true`**。Cilium 默认托管 `/etc/cni/net.d/`，
会把外来 CNI 配置（Multus 写的 `00-multus.conf`）改名 `*.cilium_bak` 禁用。
与 Multus 共存必须先关掉这个行为——overlay: `medium-labs/cilium-values-multus.yaml`
（⚠️ 只能在 Cilium 首装（2.3）之后开启: 该 flag 让 Cilium 不写 net.d，
首装就带会没人写 `05-cilium.conflist`，集群网络起不来）:

```bash
# ① Cilium 关闭 CNI 托管（overlay 叠加在主 values 上，agent 随之重启）
helm upgrade cilium cilium/cilium --version 1.20.5 -n kube-system \
  -f medium-labs/cilium-values-sfo2.yaml -f medium-labs/cilium-values-multus.yaml --wait
kubectl -n kube-system rollout restart ds/cilium && kubectl -n kube-system rollout status ds/cilium

# ② 安装 Multus thick
kubectl apply -f https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/master/deployments/multus-daemonset-thick.yml

# ③ 创建 NAD（8 个，每个对应一块 fabric 网卡）
kubectl apply -f medium-labs/network-attachments.yaml
```

> **DOKS 对照**: DOKS 文档直接 `kubectl apply` Multus 即可，无 ① 步——托管
> Cilium 的配置由 DO 预编排（`05-cilium.conflist` 由节点引导预置，agent 出厂
> 即不写 net.d）。自管集群该文件只能由 agent 首装时写入，故 flag 的开关顺序
> 必须自己编排。终态两者一致: `/etc/cni/net.d/` 下 `00-multus.conf`（主入口）
> + `05-cilium.conflist`（clusterNetwork delegate）。

**NAD 配置**（`medium-labs/network-attachments.yaml`）: MI325x8、Rail-Only、共 8 个。

```json
{"cniVersion": "0.3.1", "type": "host-device", "device": "eth2"}
// roce-net-fabric0 → eth2 … roce-net-fabric7 → eth9
// ⚠️ device 参数按网卡名/PCI 地址/MAC 匹配——宿主机网卡名是 eth2~eth9，
//    不是轨名 fabric0~7
```

Pod 侧用法——annotation 引用 NAD，`@` 后是容器内接口别名（可把 eth2 改名为 fabric0）:

```yaml
metadata:
  annotations:
    k8s.v1.cni.cncf.io/networks: >-
      roce-net-fabric0@fabric0, roce-net-fabric1@fabric1   # 逗号分隔挂多块
```

as-built:

| 项 | 结果 |
|----|------|
| Multus DS | ✓ 4/4 Running（每节点一个，thick 版带就绪探针） |
| CNI 配置链 | ✓ `00-multus.conf`（multus-shim，主入口）→ 委托 `05-cilium.conflist`（clusterNetwork） |
| NAD | ✓ `roce-net-fabric0~7` ×8，device eth2~eth9 |
| 网络回归 | ✓ Pod→ClusterIP / Pod→Internet（出口=所在节点公网 IP）/ NodePort 跨节点（k8s2/k8s3:30080 → HTTP 200，后端 DNAT 到 k8s1） |

**挂卡的副作用（与基础配置的交互）**——这是基础+整卡并用时最重要的行为模型:

网卡移入 Pod 后，宿主机 netns 里 eth2~eth9 消失 → 基础配置的 plugin 在下一个
periodic update（300s）用 `ifNames` 匹配不到 → **该节点 8 轨资源容量归 0**。
**这是预期行为而非故障**:

- 已分配的注入继续有效（uverbs 字符设备留在宿主机 /dev 下，不随 netdev 迁移）
- Pod 不被驱逐（device plugin 语义里资源归 0 只影响"新分配"）
- 代价: 该节点在 Pod 存续期间不能再给新 Pod 分配 rdma 资源

（DO 官方多节点文档同样是 NAD 挂卡 + rdma 资源请求并用，运行时节点容量同样归零。）

### 4.5 联合测试: GPU + RDMA

工作负载: `medium-labs/qwen-mi325-rdma.yaml`——vLLM on 8× MI325（Qwen3-8B，
TP=8，单副本），基础+整卡并用: 挂 8 个 NAD（fabric0~7 整卡进 Pod）
+ 请求 `rdma/fabric0~7: 100`（uverbs 三件套注入; 100 = 独占该节点全部共享额度，
同节点跑不了第二个 RDMA 任务——学习集群单任务独占的正解写法）。

> 说明: 单副本 TP=8 是**节点内**并行——GPU 间通信走 XGMI（rocm-smi 拓扑 8 卡全
> 互联），不经 RDMA。本节验证的是**注入链路闭环**（GPU + 整网卡 + RDMA 字符设备
> 同时进入容器）; 真正吃 RDMA 带宽的是跨节点场景（PP/EP 分布式推理或 p2p 带宽
> 测试，留待后续篇章）。

```bash
kubectl apply -f medium-labs/qwen-mi325-rdma.yaml
kubectl wait --for=condition=Ready pod -l app=qwen --timeout=600s
```

**注入链路 as-built**（Pod: `qwen-mi325x8-0` @ k8s2）:

| 层 | 注入物 | 机制 | 验证 |
|----|--------|------|------|
| 主网卡 | eth0 10.200.2.145 | Cilium（multus clusterNetwork 委托） | multus Add eth0 from cilium |
| 附加网卡 | fabric0~7（整卡移入，裸卡: MTU 保留、IPv4 清空、仅 link-local） | host-device（NAD annotation 别名） | network-status 8 条 + 宿主机 eth2~eth9 消失 |
| RDMA 字符设备 | uverbs0~7 + rdma_cm + umad0~7 | device plugin（rdma/fabricN） | 容器内 /dev/infiniband 齐全 |
| RDMA 设备枚举 | /sys/class/infiniband/ mlx5_0~7 | sysfs（host /dev、/sys 可见） | 容器内可见 |
| GPU | /dev/kfd + /dev/dri ×8 | device plugin（amd.com/gpu: 8） | vLLM world_size=8 |

**基础+整卡并存的关键状态**（实测，Pod 起后首个 300s 周期）:

| 项 | 状态（本轮实测 @ k8s2） |
|----|------|
| 宿主机网卡 | eth2~eth9 不在宿主 netns（整卡在 Pod 内，以 fabric0~7 命名） |
| 节点 rdma/fabric 容量 | ✓ 归 0——plugin periodic update `exposing "0" devices` ×8（ifNames 匹配不到被移走的网卡） |
| Pod 的 rdma 分配 | ✓ 保持 100/100，注入设备继续可用，Pod 不被驱逐（Running、0 restart） |

**服务验证**:

| 测试 | 结果 |
|------|------|
| NCCL/RCCL 初始化 | ✓ world_size=8, rank 0~7, backend=nccl（local_world_size=8; nccl==2.27.7） |
| Allocate 注入实证 | ✓ plugin 日志: 每轨 100 ID → uverbsN + umadN + rdma_cm（rwm） |
| `GET /v1/models` | ✓ Qwen/Qwen3-8B（max_model_len 40960） |
| `POST /v1/chat/completions` | ✓ prompt 13 / completion 50 tokens，推理正常 |

数据面链路: 公网 → NodePort 30800（eBPF）→ DNAT → qwen Pod eth0（Cilium）
→ vLLM → /dev/kfd → 8× MI325（TP=8 经 XGMI）。

**跨节点 RDMA 通信要点**（4.5 验证的是链路，跑真跨节点任务时的 RCCL 配置）:

- 控制面: `NCCL_SOCKET_IFNAME=eth0`（Pod 的 Cilium 网卡，rank 间 bootstrap）——
  Pod netns 里还有 8 个 fabric 接口，不显式指定时 NCCL 自动探测可能选错
- 数据面: `NCCL_IB_HCA` 选 RDMA 设备（本集群 MI325 = `mlx5_0`~`mlx5_7`，可
  `=mlx5_0;…;mlx5_7` 多轨）; `NCCL_IB_GID_INDEX` 机型相关（mlx5 的 RoCEv2 GID
  非 0，按 `ibv_devinfo -v | grep GID` 实测选定——link-local 方案下即 fe80 派生的
  RoCEv2 GID）
- 内存: `IPC_LOCK` capability（NCCL/RDMA 需要 pin memory 供 NIC/GPU 直接 DMA）
- 调试: `NCCL_DEBUG=INFO` 确认 transport 走了 RDMA 而非 fallback 到 socket

---

## 附录: 相关链接

### 集群终态 Pod 清单（复现完成时）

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

要点: 全部 24 个 Pod Running、0 restart——控制面（etcd/apiserver/scheduler/
controller-manager @ k8s0）、Cilium agent+envoy（4 节点全覆盖，hostNetwork
10.112.0.x）、Multus（4/4）、AMD GPU plugin（2 GPU 节点）、RDMA plugin
（2 GPU 节点，hostNetwork）、CoreDNS ×2（k8s0 Pod IP 10.200.0.x）、
qwen 联合验证 Pod（k8s2，10.200.2.145）。

### 集群终态 Node 清单（复现完成时）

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

要点: 4 节点全部 Ready; INTERNAL-IP 全为 eth1 的 10.112.0.x（2.4 join config
注入 node-ip 的效果——CPU 节点 kernel 6.8.0-149、GPU 节点 6.8.0-147）。

### 集群终态: control-plane 节点详情（k8s0）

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
  RenewTime:       Fri, 27 Nov 2026 20:35:33 -0800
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
  hugepages-2Mi     0 (0%)       0 (0%)
Events:
  Type    Reason          Age   From             Message
  ----    ------          ----  ----             -------
  Normal  RegisteredNode  21m   node-controller  Node rs-sfo2-k8s0 event: Registered Node rs-sfo2-k8s0 in Controller
```

要点: control-plane 自带 `NoSchedule` 污点（Cilium 用 `operator: Exists`
广谱容忍才能在 k8s0 跑 agent/multus/operator，见 2.3/3.2）; `NetworkUnavailable
= CiliumIsUp` 证明 Cilium 接管了网络状态上报; PodCIDR 10.200.0.0/24 由
kubernetes IPAM 分配、与 fabric STATIC 路由一一对应（2.4）。

### 集群终态: GPU 节点详情（k8s2，双路线并用运行中）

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

要点（4.5 双路线并用运行中的"教科书形态"）:
- **Capacity/Allocatable 的 rdma 全 0 + Allocated 的 rdma 全 100**——正是 4.5
  实测的"容量归 0、分配保持"状态（qwen Pod 持有 fabric0~7 整卡，plugin
  匹配不到网卡如实上报 0，已分配额度悬置但注入有效）
- 标签三件套（gpu-vendor/gpu-model/gpu-count）+ 污点 `gpu=amd:NoSchedule`——
  调度与 device plugin 的选择面（3.2）
- `amd.com/gpu: 8` 全部分配给 qwen; PodCIDR 10.200.2.0/24 对应 fabric STATIC 路由
- 160C/1.26Ti 内存的大节点上跑 6 个 Pod——GPU 节点资源全部为业务预留

### 集群终态: VPC fabric STATIC 路由（平台侧）

```bash
curl -sS -H "Authorization: Bearer $TOKEN" \
  "https://api.digitalocean.com/v2/vpcs/<vpcId>/subnets/<subnetId>/routes"
```

| destination_cidr | target | type | 说明 |
|------------------|--------|------|------|
| 10.112.0.0/20 | do:vpc_subnet:62c80b70 | STATIC（不可修改） | 子网自带直连路由 |
| 10.200.0.0/24 | do:droplet:624196332（k8s0） | STATIC | sync-pod-routes.sh 创建 |
| 10.200.1.0/24 | do:droplet:624196333（k8s1） | STATIC | 同上 |
| 10.200.2.0/24 | do:droplet:624196338（k8s2-G） | STATIC | 同上 |
| 10.200.3.0/24 | do:droplet:624196341（k8s3-G） | STATIC | 同上 |

要点: 4 条 Pod 网段路由与 Node.podCIDR 一一对应（2.4），是 native routing
跨节点投递的目的侧——fabric 收到 10.200.x.y 的包按此投递到对应 droplet;
子网直连路由（10.112.0.0/20）由 DO 自动维护，非本集群创建。

### 相关链接

| 主题 | 链接 |
|------|------|
| VPC Limits（保留网段、防火墙 10 台） | https://docs.digitalocean.com/products/networking/vpc/details/limits/ |
| How to Manage Routes | https://docs.digitalocean.com/products/networking/vpc/how-to/manage-subnet-routes/ |
| Update Droplet Routes（RFC1918 注入） | https://docs.digitalocean.com/products/networking/vpc/how-to/update-peering-routes/ |
| VPC Routes API（target: droplet/NAT gateway） | https://docs.digitalocean.com/reference/api/reference/vpc-routes-public-preview/ |
| Plan Your Custom VPC Network | https://docs.digitalocean.com/products/networking/vpc/concepts/plan-your-network/ |
| VPC: Behind the Scenes（OvS/VXLAN） | https://www.digitalocean.com/blog/vpc-virtual-private-cloud-behind-the-scenes |
| VPC Peering Deep Dive | https://www.digitalocean.com/blog/vpc-peering-technical-deep-dive |
| droplet metadata 服务 | https://docs.digitalocean.com/products/droplets/how-to/access-metadata/ |
| Cilium 路由模式 | https://docs.cilium.io/en/latest/network/concepts/routing/ |
| strongSwan Cloud Platforms（DO 源校验） | https://docs.strongswan.org/docs/latest/howtos/cloudPlatforms.html |
| Multus（thick 部署） | https://github.com/k8snetworkplumbingwg/multus-cni |
| host-device CNI | https://www.cni.dev/plugins/current/main/host-device/ |
| RDMA Shared Device Plugin | https://github.com/Mellanox/k8s-rdma-shared-dev-plugin |
| DO 多节点 GPU 网络配置（DOKS 参考） | https://docs.digitalocean.com/products/kubernetes/how-to/configure-multinode-gpus/ |
| AMD ROCm 网络文档（RoCE 配置） | https://instinct.docs.amd.com/projects/gpu-cluster-networking/en/latest/ |
