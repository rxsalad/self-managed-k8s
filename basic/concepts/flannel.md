# Flannel（VXLAN）工作原理

> 配套文档: `../basic1.md` 3.3（部署与 DO 环境适配）、`../basic2.md` 5.2（CNI 实验）。
> 回答一个直击要害的问题: **所有 Pod 是通过一个 L2 交换机互联的吗？——不是。**
> 是「每节点一个小 L2 网桥（Pod 寻址层面是诚实的分层 L3）+ 节点之间用隧道把
> 网关们缝合起来」。

## 目录

- [1. 一句话答案](#1-一句话答案)
- [2. 每节点的三件套（本集群实测）](#2-每节点的三件套本集群实测)
- [3. 同节点 Pod 互访: cni0 网桥](#3-同节点-pod-互访-cni0-网桥)
- [4. 跨节点 Pod 互访: VXLAN 隧道逐跳拆解](#4-跨节点-pod-互访-vxlan-隧道逐跳拆解)
- [5. 概念模型 vs 物理真相](#5-概念模型-vs-物理真相)
- [6. Pod 访问 Internet 与 K8s Service](#6-pod-访问-internet-与-k8s-service)
  - [6.1 Pod → Internet（egress SNAT）](#61-pod--internetegress-snat)
  - [6.2 Pod → ClusterIP](#62-pod--clusterip)
  - [6.3 实例: Pod 访问 apiserver 拿集群信息](#63-实例-pod-访问-apiserver-拿集群信息)
  - [6.4 三个配置项的出场点](#64-三个配置项的出场点)
- [7. 与 DO 环境的交点（3.3 两个坑的原理）](#7-与-do-环境的交点33-两个坑的原理)
- [8. 小结与扩展阅读](#8-小结与扩展阅读)

---

## 1. 一句话答案

**Flannel VXLAN 模式 = 每个节点一个本地 L2 网桥（cni0，兼三层网关）+ 节点之间
一条 L3 上的 UDP 隧道（VXLAN），把各节点的「网关」缝合起来。**

- 同节点 Pod 互访: 真正的 L2 交换（走本节点网桥）
- 跨节点 Pod 互访: Pod 按标准三层行为发给网关（异网段），**节点**做路由 + 隧道封装
- 「逻辑大二层」的假象只存在于 VTEP 层，Pod 寻址层面从没被骗（详见第 5 节）

[⬆ 返回目录](#目录)

## 2. 每节点的三件套（本集群实测）

```
vethXXXXXXXX@ifX          ← 每个 Pod 一对（容器内 eth0 ↔ 宿主机端）
        │ 上端
cni0 (10.244.0.1/24)      ← 本节点的 L2 网桥 + 网关（本节点 Pod 子网 10.244.0.0/24）
        │ 路由下一跳
flannel.1 (10.244.0.0/32) ← VXLAN 隧道端点（VTEP，VNI=1，UDP 8472）
        │ 封装后走
eth1 (10.100.0.x)         ← VPC 物理网络（节点间真实链路）
```

本集群四个节点各分到 /24: k8s0=10.244.0.0/24、k8s1=10.244.1.0/24、
h100=10.244.4.0/24、h200=10.244.3.0/24——**Pod CIDR 10.244.0.0/16 被 flannel
按节点切成 /24**（这就是 Pod 天生知道自己在分层网络里的原因，见 5.1）。

CNI 侧的入口（`/etc/cni/net.d/10-flannel.conflist`）: 每创建 Pod sandbox，
**containerd 的 CRI 插件**在 RunPodSandbox 里调用 `flannel` 插件（delegate 给
bridge 插件做 veth/cni0 接线）+ `portmap` 插件（NodePort/DNAT 端口映射）。

> ⚠️ 认知修正: 「kubelet 调用 CNI」是 dockershim 时代的旧知识。containerd 2.x
> 的 CRI 实现里，Pod sandbox 的网络接入发生在 RunPodSandbox 内部（containerd
> 自带 CNI 库，读 /etc/cni/net.d）。实测证据: crictl 手工创建的 sandbox（完全
> 不经 kubelet）同样被配上了 eth0/IP——见 basic2.md 5.1 实验 B。

**全景证据: k8s0 的完整路由表**（一眼看清每层各占哪些路由）:

```
default via 162.243.253.1 dev eth0                        ← 出公网（Internet 流量，6.1 的 ②）
10.100.0.0/20 dev eth1  src 10.100.0.22                   ← VPC 本网段（underlay）
10.244.0.0/24    dev cni0  src 10.244.0.1                 ← 本节点 Pod 子网（第 3 节）
10.244.1.0/24 via 10.244.1.0 dev flannel.1 onlink }       ← 对端 k8s1
10.244.3.0/24 via 10.244.3.0 dev flannel.1 onlink }       ← 对端 h200   ← VTEP mesh
10.244.4.0/24 via 10.244.4.0 dev flannel.1 onlink }       ← 对端 h100    （见 5.1）
10.0.0.0/8 / 172.16.0.0/12 / 192.168.0.0/16
  via 10.100.0.1 dev eth1                                 ← DO 为 RFC1918 网段指的 VPC 网关
162.243.253.0/24 dev eth0 src 162.243.253.74              ← 公网网段
```

读法: Pod 子网（10.244.x）三行是 flannel 的世界——本地一行 dev cni0、
远端三行 via flannel.1，**恰好 N-1 条 = VTEP 的 full-mesh 证据**;
其余都是 droplet 本来的路由（underlay 与公网），flannel 一概不碰。

**cni0 的设备身份: 一台 IRB（集成路由与桥接）设备**。对照传统网络术语:

| Cisco 术语 | Linux 对应物 |
|---|---|
| VLAN 的二层域 | bridge 内部: 纯 L2（MAC 学习、FDB 表） |
| **SVI / BVI**（VLAN 三层网关接口） | **网桥 master 接口本身带 IP**（10.244.0.1/24） |
| IRB: 交换机+网关一体 | cni0 = bridge（L2）+ 接口带 IP（L3），内核原生一体 |

Linux 没有独立 BVI 概念——bridge 接口带 IP 即自动完成 IRB。cni0 一台"设备"
包办三种事: 同网段互访走 FDB 交换（L2）、网段外流量上交 IP 栈查路由表（L3 网关，
`isDefaultGateway: true` 让 Pod 默认网关指向它）、目标是 10.244.0.1 的包本地终结。
注意并非所有 CNI 都用 IRB——Calico 等纯路由派不要网桥，veth 直接挂协议栈。

[⬆ 返回目录](#目录)

## 3. 同节点 Pod 互访: cni0 网桥

```
Pod A (10.244.0.2)          Pod B (10.244.0.3)
     │                           │
   vethA ────── cni0 网桥 ────── vethB
                10.244.0.1
```

这就是一台普通的**每节点本地的 L2 交换机**（Linux bridge）:
ARP 学习、MAC 表、同网段直通——和把两台机器插进同一交换机没有区别。
Pod 的默认网关指向 cni0 的地址，出本节点网段的流量交给网关走 L3。

[⬆ 返回目录](#目录)

## 4. 跨节点 Pod 互访: VXLAN 隧道逐跳拆解

k8s1 上的 Pod（10.244.1.2）ping h100 上的 Pod（10.244.4.2）:

```
① 源 Pod: 目标 10.244.4.2 不在本网段（10.244.1.0/24）
   → 标准三层行为: ARP 网关 → 帧发 cni0 的 MAC，目的 IP 不变

② 节点路由表（k8s1 实测）:
     10.244.1.0/24 dev cni0            ← 本地
     10.244.4.0/24 via 10.244.4.0 dev flannel.1 onlink   ← 目标节点子网 → 走隧道!
   flannel 在每个节点写了「对端节点的 /24 → 对端 VTEP」的路由

③ VTEP 邻居表（实测，PERMANENT 静态项）:
     10.244.4.0 → lladdr 62:61:14:e2:0c:fa   ← 对端 flannel.1 的 MAC，提前写死
   （伪二层的关键: 路由表把 /24 指到 flannel.1，邻居表把 flannel.1 上的
    "伪网关 IP"映射到对端 VTEP 的 MAC——网关层面像二层，实际内核在做路由+封装）

④ VXLAN 封装:
     外层 IP: 10.100.0.23 → 10.100.0.24（eth1，VPC 真实网络，L3 路由）
     外层 UDP: dstport 8472
     VXLAN 头: VNI=1（同一张逻辑网）
     内层帧:   10.244.1.2 → 10.244.4.2 的原始 L2 帧

⑤ 对端解封装 → 内层帧从 flannel.1 出来 → 查本节点路由
     10.244.4.0/24 dev cni0 → 本地交换送达目标 Pod
```

**注意 ④**: 节点之间是**路由（L3）**，不是交换。VXLAN 用「L2 帧装进
UDP」的方式，让四个独立的网桥像接着同一根线——但物理路径上每一跳都是 IP 路由。

[⬆ 返回目录](#目录)

## 5. 概念模型 vs 物理真相

### 5.1 「大二层」的确切位置——Pod 没有被骗

直觉模型是一张虚拟交换机（VNI=1）四端口各接一个节点的 Pod。**但必须精化:
「同广播域、同网段」在 Pod 寻址层面不成立**——flannel 把 10.244.0.0/16 切成
每节点 /24，Pod 眼里的世界是分层的:

| 目标 | Pod 认为是 | 动作 |
|---|---|---|
| 同节点 Pod（同 /24） | 二层邻居 | ARP 对方、帧直接发对方 MAC |
| 跨节点 Pod（异 /24） | **三层远端** | 帧发**网关** MAC（cni0），目的 IP 不变 |

真正的「大二层」假象存在于另一个层面——**VTEP 之间**:

```
VTEP 层（flannel.1，被缝合的伪二层）:
  路由: 10.244.4.0/24 via 10.244.4.0 dev flannel.1 onlink
  邻居: 10.244.4.0 → 对端 VTEP MAC（静态 PERMANENT）
  = 网关到网关的伪二层（VTEP 域）

Pod 寻址层: 分层 L3（四个 /24 网段，靠节点路由互通）——诚实的三层世界
```

一句话: **VXLAN 缝合的是「网关们」，不是「Pod 们」**。对照: Weave 把所有
Pod 放一个大子网、代答远端 ARP，那才是 Pod 层面的真大二层; Flannel VXLAN
从来没打算骗 Pod。overlay 的含义在于: 上层呈现语义（全网可达）、
下层用另一种机制（路由+隧道）实现它。

### 5.2 物理真相（内核视角）——排障时必须切回来

| 交换机该有的特征 | Flannel 的实际做法 |
|---|---|
| MAC 跨端口学习和泛洪 | **没有**——VTEP MAC 是 flannel 静态填的（PERMANENT 表项），从不泛洪 |
| 广播帧到达所有端口 | **没有**——ARP 被路由+邻居表**预先静态化**，不跨节点广播 |
| 帧大小不变 | **变了**——加 50 字节封装，MTU 1500→1450 |
| 转发查 MAC 表 | **不是**——查内核路由表（`10.244.4.0/24 via … dev flannel.1`） |

### 5.3 两个模型各自的用途

```
理解整体连通性、画拓扑草图        → 用「每节点小二层 + 网关间隧道」模型
排障 / 抓包 / 防火墙 / MTU / 性能  → 必须切回「L3 路由 + VXLAN 封装」真相
```

3.3 的两个坑就是活例子: 若真是「一台交换机」，`--iface=eth1` 和 UDP 8472
根本不会有意义——正因为底层是「对端 VTEP IP + UDP 端口」的路由封装，
选哪个网卡、开哪个端口才生死攸关。

（VLAN→VXLAN 演进的核心: 12 位 VLAN ID 扩成 24 位 VNI，缝合逻辑交换机。）

[⬆ 返回目录](#目录)

## 6. Pod 访问 Internet 与 K8s Service

前面讲的是 Pod↔Pod; 把 Pod 发出的三类典型流量也过一遍——
它们复用同一套 underlay，但各多了一个关键环节。

### 6.1 Pod → Internet（egress SNAT）

以 h100 上的 vLLM Pod（10.244.4.x）访问 1.1.1.1 为例:

```
① Pod: 目标不在 10.244.0.0/16 → 交给默认网关 cni0
② 节点路由: 查不到 → 走默认路由 via <公网网关> dev eth0
③ 内核转发: cni0 → eth0 是转发——
     ip_forward=1（转发资格，node-setup.sh 第 2 步）+ FORWARD 链放行（kube-proxy/Flannel 规则）
④ SNAT: iptables nat POSTROUTING 里 flannel 插的 MASQUERADE
     source 10.244.4.x → 节点公网 IP
     （--ip-masq 只伪装出集群流量; 不 NAT 的话回包找不到 10.244.4.x 的路由）
⑤ 回包: 打到节点公网 IP → conntrack 反查改回 10.244.4.x
     → 10.244.4.0/24 via flannel.1 → VXLAN 封装 → 送达 Pod
```

一句话: **Pod 的公网身份 = 宿主机 IP**（SNAT 出、conntrack 回）。

**本节的本质——Host 同时扮演两个角色，全部由内核承担**:

| 角色 | 由宿主机的什么承担 |
|------|-------------------|
| 路由器 | 内核路由表（第 2 节那张表——出公网走 default 行，flannel 只是往表里加了 10.244 的行，两者共用同一张表） |
| NAT 网关 | netfilter 的 MASQUERADE 规则 + conntrack（**没有 NAT "服务"/daemon**——规则由 flannel 程序写入，执行是内核每次转发时自己做，数据包不经任何进程） |

① 之后发生的所有事（查路由、转发、NAT、记账）都在宿主机内核里; CNI/flannel
做的全部工作只是**把这些内核原语配置对**。对比记忆: Linux + MASQUERADE 就是
家用路由器的经典实现——**K8s 节点对 Pod 来说就是它的「家用路由器」**，
只是 Pod 到路由器之间多套了一层 VXLAN。

### 6.2 Pod → ClusterIP

以访问 Dashboard Service（10.99.218.85:443）为例:

```
⓪ CoreDNS 先把服务名解析成 ClusterIP
① Pod 发包到 10.99.218.85:443 → 不在本地子网 → 交给 cni0
② 节点 PREROUTING——kube-proxy 的 iptables 规则在这里拦截:
     KUBE-SERVICES: 匹配 dst 10.99.218.85:443
     KUBE-SVC-XXX:  按概率挑 endpoint（负载均衡）
     KUBE-SEP-XXX:  DNAT → 10.244.1.8:8443（后端 Pod 真实地址）
   —— ClusterIP 没有任何网卡/主机对应，它是 iptables 规则的「幻影」
③ DNAT 后重新查路由:
     同节点 → cni0 本地交换; 异节点 → flannel.1 → VXLAN（回到第 4 节）
④ 回包: 后端 Pod 直接以自己 IP 应答（没有「SNAT 回 ClusterIP」），
     合法性来自 conntrack 记住的 DNAT 映射; NodePort 外部访问场景
     kube-proxy 另有 MASQUERADE 规则兜底回程（否则异节点后端回包绕过 iptables 失联）
⑤ 没有 endpoint 的 Service → kube-proxy 的 REJECT 规则 → 连接被拒
```

一句话: **ClusterIP 是 iptables 幻影——DNAT 成后端 Pod IP 后，就是普通
Pod-to-Pod 流量走 flannel; conntrack 保证回包不出戏**。

### 6.3 实例: Pod 访问 apiserver 拿集群信息

最典型、也是每个 Pod 都天生会做的一件事——访问 apiserver。它就是 6.2 流程的
现成例子（实测于本集群，busybox Pod 内）:

**① 发现地址——两条自动通道**（不需要任何配置）:

```
环境变量（Pod 创建时 kubelet 自动注入）:
  KUBERNETES_SERVICE_HOST=10.96.0.1      ← apiserver Service 的 ClusterIP
  KUBERNETES_SERVICE_PORT=443
DNS（CoreDNS 提供）:
  kubernetes.default.svc.cluster.local → 10.96.0.1
```

这个 `kubernetes` Service 是 kubeadm 自动创建的**集群里最特殊的 Service**:
ClusterIP = 10.96.0.1（**Service CIDR 的第一个 IP，永远是 apiserver**），
endpoint = 10.100.0.22:6443（apiserver 本体，**无 selector——endpoint 手工指向**，
因为 apiserver 不是「被选择的某个 Pod」，而是控制面本体）。

**② 凭据——自动挂载的 ServiceAccount**（同样零配置）:

```
/var/run/secrets/kubernetes.io/serviceaccount/
├── token      ← 该 Pod 的 SA bearer token（JWT）
├── ca.crt     ← 验证 apiserver 证书的 CA
└── namespace  ← 所在 namespace
```

**③ 完整路径**（全部踩在前几节的知识点上）:

```
Pod 发 https://10.96.0.1:443/version（Bearer token）
  → 不在本地子网 → 网关 cni0（三层，Pod 诚实知道 ClusterIP 是远端，见 5.1）
  → PREROUTING: kube-proxy 把 10.96.0.1:443 DNAT → 10.100.0.22:6443
  → 路由: 10.100.0.22 走 eth1（VPC）→ apiserver
  → apiserver: 验 token（JWT 签名）→ 查 RBAC: default SA 只能读非核心资源
  → 实测返回 {"major":"1","minor":"36",...} ✓
```

**④ 这就是「in-cluster 客户端」的标准姿势**: CoreDNS、controller、operator、
Dashboard 的 auth 组件——所有在 Pod 里跑的 K8s 客户端都走同一条路
（SDK 里叫 in-cluster config: 读环境变量 + 挂载的 token）。
安全边界在 RBAC: 默认 SA 权限极小，要更多就建 SA+Role/RoleBinding——
和 3.9 Dashboard 的 admin token 同一套机制，只是那是手动建的。

### 6.4 三个配置项的出场点

| 概念（node-setup.sh 第 1-2 步） | 在哪一跳起作用 |
|---|---|
| `ip_forward=1` | Pod 包跨网卡（cni0→eth0 / →flannel.1）的转发资格 |
| `br_netfilter` | Service DNAT/conntrack 发生在网桥路径流量上时的正确性 |
| FORWARD 链 policy DROP | 放行靠规则; 没规则就掐死 |

[⬆ 返回目录](#目录)

## 7. 与 DO 环境的交点（3.3 两个坑的原理）

回看 ../basic1.md 3.3 的「两件必做的事」，原理都在本文:

| 坑 | 原理 |
|---|---|
| 必须 `--iface=eth1` | flannel 需要决定 VTEP 用哪个 IP 封装外层包（第 4 节 ④ 的源/目标地址）。选了 eth0 → 外层包打**对端公网 IP** → 防火墙 DROP |
| 防火墙放行 UDP 8472 | VXLAN 外层就是普通 UDP（第 4 节 ④），DO 云防火墙对 VPC 同样生效 → 被 DROP 时整条隧道静默失效 |
| MTU 1450 | VXLAN 封装开销 50 字节（外层 IP20+UDP8+VXLAN8+…），eth1 1500 − 50 = 1450（实测 flannel.1/cni0 均为 1450） |

[⬆ 返回目录](#目录)

## 8. 小结与扩展阅读

```
一句话: 每节点一个小 L2（cni0，兼 SVI 网关），Pod 寻址是诚实的分层 L3;
        跨节点在 VTEP 层用静态路由+邻居表把「网关们」缝成伪二层，
        underlay 是分布式路由 + UDP 隧道（VXLAN）。
```

- 观察 CNI 插件如何被 containerd 调用（veth/netns 细节）→ `../basic2.md` 5.1/5.2
- 3.3 的部署命令与排障记录 → `../basic1.md` 3.3
- 为什么 eBPF 方案（Cilium）可以绕开这套 iptables/VXLAN → `oci-spec.md` eBPF 段

[⬆ 返回目录](#目录)
