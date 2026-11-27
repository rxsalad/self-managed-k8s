# Cilium —— eBPF 数据面的 K8s 网络（本集群 v2 as-built）

> **模式注记（2026-11-27）**: 本集群由初装的 tunnel 模式切换为 **native routing**（`basic3.md` 第 10 章的方案）。
> 第 2 章的实测全部采集于 tunnel 时期——cilium_host/ipcache/redirect 这些与模式无关的部分依然是当前原理，
> 但涉及 VXLAN 的内容（2.3 的 mtu 1450 路由、2.5 的封装步骤、2.7 的对照表）是历史形态——
> **当前数据面见第 3 章**。
>
> 配套文档: `../basic3.md`（v2 集群重建——本文全部实测的来源）、`ebpf.md`（eBPF 本体原理——verifier/挂载点/性能）、`flannel.md`（v1 数据面——第 2 章与其逐项镜像对照，同一个问题的两代答案）、`do-vpc.md`（DO VPC 平台模型——fabric/subnet/路由/源校验）。
> 回答: Cilium 收编了什么; Pod 在它下面怎么连起来（三件套/网关/路由/ipcache/逐跳）; 和 flannel 差在哪; 应用看到什么。

## 目录

- [1. Cilium 收编了什么（边界与性质）](#1-cilium-收编了什么边界与性质)
  - [1.1 Cilium 的三个组件: 谁在数据路径上](#11-cilium-的三个组件-谁在数据路径上) / [1.2 Hubble: 可观测层](#12-hubble-可观测层)
- [2. 节点现场实测（tunnel 期）](#2-节点现场实测tunnel-期)
  - [2.1 三件套与 veth 对账](#21-三件套与-veth-对账) / [2.2 cilium_host: 名义网关](#22-cilium_host-名义网关) / [2.3 路由表: 决策上移](#23-路由表-决策上移) / [2.4 ipcache: 邻居表的继任者](#24-ipcache-邻居表的继任者) / [2.5 跨节点逐跳拆解](#25-跨节点逐跳拆解) / [2.6 同节点互访: redirect](#26-同节点互访-redirect) / [2.7 概念模型 vs 物理真相](#27-概念模型-vs-物理真相) / [2.8 Pod 的地址身份: IPv4 only](#28-pod-的地址身份-ipv4-only) / [2.9 抽象层边界: 应用看到什么](#29-抽象层边界-应用看到什么)
- [3. 当前数据面: native routing](#3-当前数据面-native-routing)
  - [3.1 模式对照](#31-模式对照) / [3.2 路由表读法](#32-路由表读法) / [3.3 切换前后的路由变化](#33-切换前后的路由变化) / [3.4 排障](#34-排障)
- [4. 观测命令速查](#4-观测命令速查)

---

## 1. Cilium 收编了什么（边界与性质）

**先划清边界——kube-proxy 与 CNI 是两个正交组件**:

- **kube-proxy 管 Service 面**: watch Services/Endpoints，把变化翻译成数据面规则——ClusterIP（纯虚拟 IP，没有任何网卡/进程持有）、NodePort、LoadBalancer、Session Affinity 的 DNAT 翻译。iptables 模式下它只是**规则维护者**，数据路径上没有它的进程（「proxy」是历史误导）
- **CNI 管 Pod 面**: veth/网桥/IPAM/跨节点隧道/每节点 Pod 子网——Pod↔Pod 直连流量根本不经过 Service，也不经过 kube-proxy
- 它们都不管的: DNS 服务发现（CoreDNS）、NetworkPolicy 执行（flannel 时代没有执行者——换 Cilium 的动机之一）

**两层「替换」的性质不同**:

- Pod 网络（CNI 角色）: **必然替换**——作为 CNI 占了这个位置，veth/IPAM/隧道就是它的职责
- Service 网络（kube-proxy 角色）: **可选替换**——参数叫 *Replacement* 正因此; 置 false 时 kube-proxy 照常工作（生产常见的「半接管」形态）。本集群一步到位是学习目的的选择

再加上两件不是替换、而是**净增量**的东西: NetworkPolicy 执行点 + Hubble 可观测（flannel + kube-proxy 组合里完全没有的）。完整公式: **Cilium = Pod 网络（必然）+ Service 网络（可选）+ 策略执行 + 可观测**。

逐项对照（传统组件 → eBPF 对应物，均本集群实测）:

| 传统组件 | eBPF 世界的对应物 | 本集群证据 |
|----------|------------------|-----------|
| kube-proxy（Service DNAT/LB） | 每包查 LB map 选后端、直接改包转发 | `iptables-save \| grep KUBE-` 只剩 kubelet 自身 3 条; ClusterIP/NodePort 全通 |
| veth 网桥转发（cni0 的 FDB 交换） | veth 对上直接 `bpf_redirect`，**不过网桥** | v1 有 cni0，v2 只有 cilium_host/cilium_net（2.1） |
| conntrack（Service 回程） | BPF 自己的 conntrack map（`ct` map） | 每包事件可见 |
| Masquerading（Pod 出公网 SNAT） | 可选 eBPF SNAT（本集群仍用 IPTables 模式，`cilium-dbg status`） | 与 flannel 时代相同 |
| NetworkPolicy 的执行点 | 每包查 policy map → ALLOW/DENY verdict（flannel 时代没有执行者） | Hubble 的 `--verdict DENIED` 事件流 |
| 可观测性（tcpdump + 人肉） | 每包产出事件进 ring buffer → Hubble 实时读取 | `hubble observe` |

一个数字对比（本仓库两代实测）: v1（kube-proxy）iptables 里 `KUBE-SERVICES/SVC/SEP` 链共数百条; v2（Cilium）**一条都没有**（`basic3.md` 第 4 节）。

**为什么「替换 kube-proxy」可行——服务发现的数据结构**: kube-proxy 的本质是「把 Endpoints 翻译成 iptables 规则」; Cilium 把同一份信息放进 **LB map**（后端列表）+ **backend map**（后端真实地址），数据面程序每个包现场查表完成选择。规则更新从「整链重写」变成「map 原子更新」——这也是 Service 变更时 kube-proxy 有可感知延迟、Cilium 几乎即时的根本原因。

**ClusterIP 从不上 wire——两套地址、两层治理**: Pod 发往 ClusterIP（10.96.x）的包，
在**第一个 BPF 挂载点**（lxc 的 TCX）就被查 LB map DNAT 成后端 Pod 的真实 IP
（10.244.y.z）——之后上 underlay 的包目的已是 Pod IP。所以 **ClusterIP 是节点数据面
本地的「幻影」**（v1 时代是 iptables 幻影，Cilium 时代是 BPF 幻影——位置变了，
「从不上 wire」没变）。推论:

- 需要 underlay/fabric 登记的只有 **Pod CIDR**（native 模式的 STATIC 路由只登记
  Pod /24，`basic3.md` 10.2）; **Service CIDR 不需要任何 fabric 登记**——
  不进路由规划、不占防火墙规则、不适用 `basic3.md` 10.1 的四条件
- Service CIDR 的规划约束依然存在但**纯属集群内的事**（v1 的 /12 隐患: ClusterIP 若与
  Pod 直连可达的真实地址重叠——如 NFS 的 10.100.0.12 被分配成 ClusterIP——Pod 连它
  就被 DNAT 劫走; 冲突发生在节点数据面的 map/conntrack 层，与 fabric 无关，
  修复靠 kubeadm serviceSubnet，不靠 VPC 路由）

一句话: **fabric 层治理 Pod IP（路由/源校验/防火墙），节点数据面治理 Service IP
（map/conntrack）——两套地址体系、两层治理，互不越界**。

**身份（identity）——Cilium 独有的概念**: 每个 Pod/IP 属于一个 security identity（标签集的哈希），策略和转发的判定基于 identity 而非 IP 段——比 NetworkPolicy 的纯 IP 语义更强的表达力，同样是 map 里的一条记录（2.4 的 ipcache 实物）。

### 1.1 Cilium 的三个组件: 谁在数据路径上

本集群实测（k8s1）: 每节点两个 DaemonSet Pod（`cilium` + `cilium-envoy`），加一个集群级 Deployment（`cilium-operator`，1 副本在控制面节点）:

| 组件 | 形态 | 干什么 | 在数据路径上吗 |
|------|------|--------|---------------|
| **cilium-agent** | DS，每节点，hostNetwork + 特权 | 节点的「大脑」: watch K8s API → 写 map（ipcache/LB/policy）、生成并挂载 BPF 程序（`cil_from_container` 就是它挂的）、IPAM 分配、健康探测（`lxc_health`）、写 05-cilium.conflist | **否**——它是「控制面写 map」的写方; 加载 BPF 需要 `CAP_BPF`（`ebpf.md` 第 2 节的权限闸），故特权运行 |
| **cilium-envoy** | DS，每节点 | Envoy L7 代理: CiliumNetworkPolicy 的 L7 规则（如「允许 GET /v1/models」）、Ingress 网关、Hubble L7 可见性 | 仅 L7 场景（**本集群纯 L3/L4，闲置**——流量根本不经过它; 1.20 默认安装带上，不用 L7 可关掉省一个 Pod） |
| **cilium-operator** | Deployment，集群级，1 副本 | 「行政官」: IPAM operator（按节点切 cluster-pool 子网）、CiliumIdentity/CiliumNode 的 GC | **否**——挂了不影响现有流量转发（map 还在内核里），只影响新建 Pod 的 IP 分配和对象清理 |

一句话: **agent 是翻译官+施工队（K8s 意图 → BPF 和 map），envoy 是 L7 外挂（不用 L7 就是摆设），operator 是行政官（不碰数据面）**。

关键认知: Pod 里的组件**没有一个在数据路径上**（Envoy 除外，且仅 L7 场景）——数据面全在内核的 BPF 程序和 map 里。这与 flannel 时代「kube-flannel daemon 也在数据路径外」是同一个设计哲学: **常驻进程只负责配置，转发由内核执行**（`ebpf.md` 第 1 节「控制面写 map，数据面读 map」的另一半在内核里）。排障时也顺着这个结构找: 数据面问题 → 查 map（2.4/第 4 节的命令）; 控制面问题 → 查 agent 日志（`nodePort.addresses` 坑就在 agent 的自动选择逻辑里，`basic3.md` 8.4）。

### 1.2 Hubble: 可观测层

**一句话: Hubble 把 eBPF 数据面「顺手」产生的每包判定，变成一条可查询的流量记录流**——Cilium 的可观测层，本集群已启用（`basic3.md` 第 9 章）。

**它为什么能存在——零成本采集**: Cilium 的 BPF 程序本来就要在每个包上做判定（查 ipcache、查 policy map、决定 redirect/转发/丢包）——**判定过程本身就是信息**（这个包是谁、从哪到哪、走哪条路、被允许还是拒绝）。Hubble 只是让程序把判定写进每节点一个 ring buffer（本集群 4095 条/节点）——**没有第二个探针，数据面自己就是传感器**。这是 eBPF 架构的独门优势: iptables 时代的 kube-proxy 同样做判定但从不记录，要看只能 tcpdump。

**三层结构**（正好对应本集群在用的三样东西）:

```
数据面 BPF 程序        判定时顺手产出事件 → 每节点 ring buffer
    ↑ mTLS
hubble-relay           聚合所有节点的事件流（Deployment，本集群已启用）
    ↑ cilium hubble port-forward
hubble CLI / UI        消费端: 过滤、回放、可视化（CLI 已装于本机与 k8s0，UI 未装）
```

`cilium-dbg monitor`（第 4 节命令④）是这条链路的**未加工版**——直接读本节点 buffer 的调试工具;
Hubble 把同样的事件产品化: 跨节点聚合、TLS、可过滤、可回放。

**每条流的字段**——比 `kubectl`/tcpdump 多出的维度是 identity 和 verdict:

```
162.243.242.191:39744 (host) -> 23.22.200.48:443 (world) to-network FORWARDED (TCP Flags: ACK, FIN)
└─ IP:端口            └─identity┘    └─identity┘   └─方向      └─裁决       └─协议细节
```

| 场景 | 命令 |
|------|------|
| 「这个 Pod 到底能不能连出去」 | `hubble observe --from-pod <pod>` |
| 「NetworkPolicy 是不是误伤」 | `hubble observe --verdict DROPPED`（flannel 时代不存在的能力——那时根本没有执行者） |
| 「这个 Service 有没有真实流量」 | `hubble observe --to-service <svc>` |
| 全集群流量拓扑图 | Hubble UI 的 Service Map（`cilium hubble enable --ui`） |

定位: **Cilium 数据面 = 让包怎么走（BPF + map）; Hubble = 让你看见包怎么走了（同一事件流的消费端）**——「可观测」这个换 Cilium 的动机，落到实物就是这一层。

## 2. 节点现场实测（tunnel 期）

> 全部为 v2 集群（k8s1，2026-11-27）实测输出。2.1~2.8 是实现层，2.9 升到应用层收束。
> **本章按初装 tunnel 模式采集**; 当前 native 形态的差异集中在「跨节点一跳」，见第 3 章逐项对照。

### 2.1 三件套与 veth 对账（对照 flannel.md 第 2 节）

```
lxc<hash>@ifN            ← 每个 Pod 一对（容器内 eth0 ↔ 宿主端 lxc——不是 vethxxx，
        │ 上端              且不挂任何网桥! 对端 netns 是 cni-<uuid>）
cilium_host (10.244.1.166/32) ← veth 对（与 cilium_net 成对），持本节点 Pod 网段网关 IP
        │ 路由下一跳          ——取代 cni0 的网关角色，但不是网桥（无 FDB/MAC 学习）
cilium_vxlan             ← VTEP（UDP 8472，VNI 由程序动态选）【tunnel 期存在，native 已拆除】
        │ 封装后走
eth1 (10.100.0.2)         ← VPC 物理网络（与 flannel 时代相同）
```

设备对照实测（`ip -br link`）: flannel 节点有 `cni0 + flannel.1 + vethxxx`;
Cilium 节点只有 `cilium_host/cilium_net（一对 veth）+ cilium_vxlan + lxc<hash>`——**没有网桥**。
「有没有 cni0」是区分 CNI 派系的第一个问题: bridge 派（flannel/weave）有，纯路由派（cilium/calico）没有。

**veth 数量对账（k8s1 实测）**: 5 个 Pod 只有 3 个 `lxc<hash>`——hostNetwork Pod（cilium agent 自己，Pod IP 显示的是节点 IP）不建 veth，`lxc_health` 是 agent 自建的健康探测端点（不是 Pod）。即: lxc 数 ≈ Pod 数 − hostNetwork Pod 数 + 1（health）。

**veth 的双向 ifindex 互指**（宿主与 Pod netns 各执一端、互相用编号指认对方）:

```
（Pod netns）                      （宿主 netns）
eth0@if22（ifindex=21，IP 10.244.1.87）⇄ 一对 veth ⇄ lxc34e…@if21（ifindex=22）
   eth0 的 @22 = 宿主端 ifindex ──────────┘      └ lxc 的 @21 = Pod 端 ifindex
```

两端名字互不可见（跨 netns 只显示 `ifN` 编号），配对靠 ifindex 交叉验证。想从宿主钻进 Pod netns
而不依赖容器里有工具: 找 Pod 的任一业务进程（宿主 `ps` 直接可见——容器=普通进程），
`nsenter -t <PID> -n ip …`（业务进程与 pause 共享 Pod netns）。

### 2.2 cilium_host: 名义网关

cilium_host = 本节点所有 Pod 的网关（cni0 时代 `10.244.x.1` 角色的继任者）。Pod 内实测:

```
# k8s1 上的 Pod（10.244.1.193）内部:
default via 10.244.1.166 dev eth0     ← 默认网关 = k8s1 的 cilium_host IP
```

但与 cni0 的「网关」有三处不等同:

| | v1: cni0 | v2: cilium_host |
|---|---|---|
| 地址形态 | 10.244.x.1（**/24**——接口拥有整个本节点 Pod 子网） | 10.244.x.166（**/32**——子网所有权不在任何接口上，节点上才有 `10.244.1.0/24 via 10.244.1.166` 这种「via 自己网关」的怪路由） |
| 设备身份 | 真 IRB 设备（bridge + IP，内核三层终结） | **名义网关**——Pod 发往网关 MAC 的帧一进宿主端 lxc 就被 TCX 程序接管（查 ipcache 决定 redirect 或封装），内核真正到 cilium_host 做三层终结的场景很少 |
| 出公网 | MASQUERADE（iptables） | 同（本集群 Masquerading 仍为 IPTables 模式）——网关身后叠着 NAT 网关角色 |

数据路径上的真实位置: **Pod 世界通向宿主网络栈的匝道**——BPF 判定「这个包交给宿主栈处理」时把它 redirect 进 cilium_net（对端），包从 cilium_host 冒出 → 进内核协议栈 → SNAT → eth0 出去。

**cni0 角色拆分表**（思维陷阱的来源: cni0 在 v1 身兼两职，v2 把它**拆成两个去处、没有单一继任者**）:

| cni0 的角色（v1） | v2 的去处 |
|------------------|-----------|
| L2 交换机（veth 全接入，FDB 查表） | **无设备**——交换进 BPF（每端一段程序，redirect 直达目标 veth，2.6） |
| L3 网关（持 10.244.x.1） | **cilium_host**（只持网关 IP，名义网关） |

### 2.3 路由表: 决策上移（k8s1 实测，对照 flannel.md 第 2 节那张表）【tunnel 期形态】

```
default via 162.243.121.1 dev eth0                        ← 出公网
10.100.0.0/20 dev eth1  src 10.100.0.2                    ← VPC 本网段（underlay，与 v1 同）
10.244.1.0/24 via 10.244.1.166 dev cilium_host            ← 本节点 Pod 子网
10.244.0.0/24 via 10.244.1.166 dev cilium_host mtu 1450   ← 对端 k8s0 ┐
10.244.2.0/24 via 10.244.1.166 dev cilium_host mtu 1450   ← 对端 k8s2 ┘ 全部指 cilium_host!
10.244.1.166 dev cilium_host scope link                   ← 网关本体
10.13.0.0/16 / 162.243.121.0/24 …                        ← droplet 本来的路由（DO 锚点网段等）
```

**读法——两处与 flannel 时代的关键差异**:

1. **flannel 的远端路由指 `flannel.1`，Cilium 的远端路由指 `cilium_host`**——路由表只负责「把包送到 cilium_host」，之后**查 ipcache map 决定是本地 redirect 还是 VXLAN 封装**——转发决策从「查路由表」上移进了 eBPF，路由表退化成入口引导，不再是决策者
2. **MTU 1450 挂在路由上而不是设备上**——flannel 直接把 flannel.1 设备设成 1450，Cilium 的 cilium_vxlan 设备保持 1500、在远端路由条目上标 mtu 1450（PMTU 约束的施加位置不同）

（native 期这两条远端条目被拆除——见 3.3 的两期对照。）

### 2.4 ipcache: 邻居表的继任者（对照 flannel.md 第 4 节 ③）

flannel 的「伪二层」靠**静态邻居表**（`10.244.4.0 → 对端 VTEP MAC`，PERMANENT 项）。
Cilium 节点上 `ip neigh show dev cilium_vxlan` **是空的**——因为 VTEP 映射收进了 BPF map:

```
cilium-dbg bpf ipcache list（k8s1 实测节选）:
IP PREFIX/ADDRESS   IDENTITY                    tunnelendpoint
10.244.0.34/32      identity=50164  ...         tunnelendpoint=10.100.0.3  flags=hastunnel
10.244.2.27/32      identity=5391   ...         tunnelendpoint=10.100.0.5  flags=hastunnel
10.244.1.63/32      identity=4      ...         tunnelendpoint=0.0.0.0     ← 本地，无需隧道
162.243.121.50/32   identity=1      ...         tunnelendpoint=0.0.0.0     ← 节点公网 IP 也在表里
```

这张 **ipcache** 是 Cilium 的中枢 map: 每行同时记录「这个 IP 是谁（identity）+ 在哪（本地 / 哪个节点后面）」——**flannel 里分属两个世界的信息**（邻居表管位置、iptables 规则管策略）**被一张 O(1) 哈希表统一**。数据面程序每包查它一次，同时完成「往哪送」和「按什么身份送」两个判定。

### 2.5 跨节点逐跳拆解（对照 flannel.md 第 4 节）【tunnel 期形态】

k8s1 上的 Pod（10.244.1.x）ping k8s2 上的 Pod（10.244.2.y）:

```
① 源 Pod: 目标异网段 → 帧发网关（cilium_host 的 MAC），目的 IP 不变
   ——与 flannel 时代完全相同（Pod 寻址层面没有变化，flannel.md 5.1 的诚实三层依然成立）

② 到达宿主端 veth（lxc）: TCX 挂载的 cil_from_container 执行——
   查 ipcache: 「10.244.2.y → tunnelendpoint=10.100.0.5」→ 需要 VXLAN
   （flannel 时代这一步是内核查路由表 via flannel.1 + 查静态邻居表）

③ eBPF 直接封装: 外层 IP 10.100.0.2 → 10.100.0.5（eth1，VPC），UDP 8472
   ——封装动作发生在 BPF 程序里（bpf tunnel key），不经内核 vxlan 设备的邻居路径

④ 外层包正常走 eth1 路由（VPC）——underlay 行为与 flannel 时代一致

⑤ 对端反向执行: 解封装 → 查 ipcache（身份+策略判定）→ redirect 进目标 Pod 的 veth
```

对照: flannel 的 ②~③ 是「内核路由表 + PERMANENT 邻居表 + vxlan 内核模块」三层协作; Cilium 把这三步合并成「查一次 map + 程序内封装」，**内核对象只剩入口路由一个作用**。

**程序挂载的实物**（`bpftool net | grep lxc`——**与模式无关，native 期相同**）:

```
lxc7a82…(20) tcx/ingress cil_from_container
lxc34e…(22)  tcx/ingress cil_from_container
```

每个 lxc 挂一段 tcx/ingress 程序，无 master、不接任何网桥——「接入交换机」被替换成「每个端口自带一段可编程门卫」。注意只有 ingress 方向（= 从 Pod 过来的流量）: 宿主→Pod 的包由另一端的程序 `bpf_redirect` 塞进来，**redirect 的包不重走钩子链**——这正是「旁路内核慢路径」的机制细节。

### 2.6 同节点互访: redirect（无网桥、无交换）——与模式无关

k8s1 上 Pod A（10.244.1.x）→ Pod B（10.244.1.y），同 /24 互为「二层邻居」:

```
① Pod A: 同网段 → 直接 ARP「谁有 10.244.1.y?」
   （ARP 请求帧进入宿主端 lxc 后由 TCX 上的 BPF 程序应答——ARP responder，
    不泛洪、不经过任何真实交换机——对照 flannel 时代要靠 cni0 的 FDB 广播）

② 帧到达 Pod A 的宿主端 lxc → cil_from_container 执行:
     查 ipcache → 「10.244.1.y 在本节点」（tunnelendpoint=0.0.0.0，2.4 的表）
     查 policy map → identity 判定 ALLOW/DENY
     → bpf_redirect 直接把包塞进 Pod B 的 lxc 设备

③ 包从 Pod B 容器内的 eth0 出现
```

关键: 这条路径**不进内核协议栈的完整收包处理**——没有网桥 FDB 查表、没有 IP 路由、没有 iptables，一次 map 查找 + 一次 redirect 完成。对照三代实现:

| | 同节点 Pod 互访的实现 |
|---|---|
| flannel（v1） | cni0 网桥的**内核 L2 交换**（MAC 学习/FDB 表） |
| Calico | 路由表 + veth 直连协议栈（纯 L3） |
| **Cilium（v2）** | **veth→veth 的 eBPF redirect**（旁路协议栈慢路径） |

经 Service 的同节点互访: 先由同一段 BPF 查 LB map 完成 DNAT（挑中的后端可能就在本节点），之后走同一条 redirect 路径——flannel 时代这一步在 iptables PREROUTING。

**把三层串起来的观察**: 同 Pod 内（lo）、同节点、跨节点是同一条 eBPF 流水线的三个分支——程序挂在 lxc 的 TCX 上，查同一张 ipcache: 目的在本 Pod → lo 语义; 目的在本地其它 Pod → redirect（本节）; 目的在远端 → 封装/直接转发（2.5 的 ③，tunnel/native 各有形态）。**「同节点/跨节点」的区分不再是两个组件的分工（v1 里 cni0 管 L2、flannel.1 管隧道），而是同一段程序查表后走不同出口**。

### 2.7 概念模型 vs 物理真相（对照 flannel.md 5.2 的表）【tunnel 期形态】

| flannel 的物理真相 | Cilium 的实际做法 |
|--------------------|-------------------|
| VTEP MAC 静态填（PERMANENT），从不泛洪 | 连邻居表都不要——VTEP 在 ipcache map 里，**内核的 VXLAN 邻居路径整个旁路** |
| 转发查路由表（`via … dev flannel.1`） | 转发查 ipcache（路由表只引导到 cilium_host） |
| 封装由内核 vxlan 模块做 | 封装由 BPF 程序做（bpf tunnel key） |
| 同节点互访走 cni0 内核 L2 交换 | 同节点互访 veth→veth 直接 redirect，不进网桥/慢路径 |
| MTU 设在 flannel.1 设备上（1450） | MTU 标在远端路由条目上（1450），设备保持 1500 |
| 帧大小/路径用 tcpdump 看 | 同样 tcpdump 可见（VXLAN 还是普通 UDP）——**underlay 可观测性没变** |

排障姿势的迁移: flannel 时代「路由表 + 邻居表 + iptables」三板斧; Cilium 时代是「`ip route`（入口引导）+ `cilium-dbg bpf ipcache`（真决策表）+ `hubble observe`（每包裁决）」——**决策从内核对象搬进了 map，排障工具也跟着搬**。排障重点也随之变化: eBPF 系统的坑多在**控制面配置如何进了 map**（实例: `basic3.md` 8.4 的 `nodePort.addresses` 坑），数据面程序本身通常无辜。

### 2.8 Pod 的地址身份: IPv4 only（dual-stack 说明）——与模式无关

Pod eth0 实测有两个地址，但只有 IPv4 是真的:

| 地址 | 性质 |
|------|------|
| `inet 10.244.1.239/32 scope global` | **真正的 Pod 地址**——Cilium IPAM 从 10.244.0.0/16 分配; `/32` 是 Cilium 风格（2.2 的怪路由由此而来） |
| `inet6 fe80::…/64 scope link tentative` | **IPv6 链路本地地址**——内核给每个 up 的接口自动生成（由 MAC 派生，`tentative` = 还在 DAD 冲突检测）; 不是 CNI 分配的 |

关于 `fe80::` 的三点澄清:

1. **内核默认行为，与 CNI 无关**: 节点上 cilium_host/eth0/eth1 输出里的一堆 `fe80::` 全是这个——每台机器每个网卡都有
2. **不能用来通信**: `scope link` 只在本链路内有效、不可路由——K8s 的 ClusterIP/DNS/跨节点互访全走 10.244.x
3. **本集群没有 IPv6 Pod 网络**: `cilium-dbg status` 显示 SRv6/IPv6 BIG TCP/IPv6 Masquerading 全 Disabled，安装时未配 IPv6 pool——`fe80::` 在 K8s 网络里没有任何角色

**想启用 dual-stack（IPv4+IPv6 双栈）**——它是 init 时就要配齐的参数集（与 Service CIDR 同性质，事后改要大动作）:

| 层 | 要配什么 |
|----|---------|
| kubeadm | `podSubnet`/`serviceSubnet` 各写 IPv4+IPv6 两段 |
| Cilium | `ipam.operator.clusterPoolIPv6PodCIDRList` + `ipv6.enabled=true`（VXLAN/native 都承载 v6） |
| underlay | DO VPC 有 IPv6 能力，但需先确认节点/防火墙的 v6 连通（与 `basic3.md` 1.2 的 eth1 互通检测同理） |

本集群未启用——「Pod 唯一可用的身份是 IPv4 10.244.x.x/32」，遇到 `fe80::` 不要当成漏配的 IPv6。

### 2.9 抽象层边界: 应用看到什么（v1/v2 在此层不可区分）

以上全是实现。**升到应用层，模型只剩一句话: Pod 在一个网段里，网关是 10.244.x.166**:

```
网段:  10.244.1.0/24          ← 同节点 Pod 互为同网段邻居（ARP 直达，不走网关）
网关:  10.244.1.166          ← cilium_host 持有（v1 是 cni0 的 10.244.1.1）
```

| 目的 | 应用层语义 |
|------|-----------|
| 同网段 Pod | 二层直达，ARP 后直接发包（不经网关） |
| 异网段 Pod / ClusterIP / 公网 | 发给网关（default via 10.244.x.166） |

两个辨析:

1. **「接在 cilium_host 上」的越层**——正确的抽象是「接在同一个**虚拟网段**上，cilium_host 是网段的**网关**」。
   把「网段」具象成「设备」就越了一层: 交换的主体是 Cilium 数据面整体（2.2 的 cni0 角色拆分表——交换进 BPF、无设备载体），路由的主体才是 cilium_host。
   思维陷阱的来源: cni0 在 v1 身兼两职（L2 交换机 + L3 网关），v2 把它**拆成两个去处、没有单一继任者**——「cilium_host 相当于新 cni0」一半对一半错
2. **这层模型在 v1/v2 不可区分**——Pod 看到的都是「同网段 + 网关 10.244.1.x」，这就是重建换掉整个 CNI 后
   Dashboard/CoreDNS/所有应用零感知零改动的原因: **应用依赖语义（网段/网关/可达性），不依赖任何 CNI 的实现**。
   CNI 规范薄（README-cni 开头「只管最后一跳」）、数据面可以整体替换，靠的正是这个分层

## 3. 当前数据面: native routing

> 配置三件套与「DO VPC subnet 概念模型」（subnet 三重角色、STATIC route 二合一、droplet 侧零路由）
> 见 `basic3.md` 第 10 章。本章是节点侧视角的形态记录。

### 3.1 模式对照

| | tunnel 期（第 2 章的实测） | native 期（当前） |
|---|---|---|
| 跨节点封装 | eBPF 程序内封装 VXLAN（外层节点 IP，UDP 8472） | **无封装**——Pod 包带原始 IP 直接上 underlay，DO fabric 按 STATIC 路由投递到目标 droplet |
| 节点设备 | cilium_vxlan（VTEP） | **cilium_vxlan 不存在**（agent 拆除） |
| 远端 Pod 路由 | `10.244.x.0/24 via cilium_host mtu 1450` | **零本地远端路由**——出口走 `10.0.0.0/8 via 10.100.0.1`（VPC 网关），fabric 路由接管 |
| MTU | 1450（封装开销 50 字节） | **1500**（实测 1472 payload 通过） |
| 云防火墙要求 | 仅 UDP 8472 | **全端口 UDP 放行**（Pod 的 DNS/QUIC 等裸奔; 漏了就是「跨节点 UDP 静默消失」——`basic3.md` 10.6 的坑） |
| ipcache | `tunnelendpoint` + `flags=hastunnel` | **字段照旧**（tunnelendpoint 记录「该 IP 由哪个节点持有」——字段名历史遗留，native 下是 direct routing 的依据） |
| 不变的部分 | cilium_host 名义网关、lxc 的 TCX 程序与 redirect、ipcache 身份判定、Service eBPF LB | 同左——**换模式只换「跨节点这一跳」，节点内的一切照旧** |

### 3.2 路由表读法（k8s0 实测，`ip route`）——「去往其它节点 Pod」到底是哪条

```
default via 162.243.58.1 dev eth0                      ← 出公网
10.13.0.0/16 / 162.243.58.0/24 dev eth0                ← DO 锚点网段 / 公网网段
10.100.0.0/20 dev eth1  src 10.100.0.3                 ← VPC 本地子网
10.244.0.0/24 via 10.244.0.171 dev cilium_host         ← cilium 层: 本节点 Pod 的入口引导
10.244.0.171 dev cilium_host                           ←   （k8s0 是 .0 网段，精确圈住本节点）
10.0.0.0/8 via 10.100.0.1 dev eth1                     ← ★ 唯一命中 10.244.1.x/2.x 的条目
172.16.0.0/12 / 192.168.0.0/16 via 10.100.0.1 dev eth1 ← 同款兜底（Pod 流量用不到）
```

发往其它节点 Pod（如 10.244.1.x）做最长前缀匹配: 本节点 /24 不命中（精确圈住 .0）、
VPC /20 不命中 → **落到 `10.0.0.0/8` 兜底 → 交给 VPC 网关 .1 → fabric 查 STATIC
路由 → 投递到目标 droplet**。三层各一行、一行一层:

```
10.244.0.0/24 via cilium_host   ← cilium 层（agent 装的）: 本节点 Pod
10.0.0.0/8 via 10.100.0.1       ← droplet 层（cloud-init 装的）: 其它节点 Pod 走它
（fabric 的 3 条 STATIC）        ← fabric 层: 精确投递——内核路由表里看不见，在 DO 的数据库里
```

这张表是「路由上移」的直观形态: **节点路由表里没有一条写着其它节点的 Pod 网段**——
那部分知识整个搬进了 fabric。

### 3.3 切换前后的路由变化（k8s1 两期实测对照）

骨架不变、只有 cilium 自管条目生灭:

```
tunnel 期                                  native 期（当前）
10.244.1.0/24 via cilium_host             10.244.1.0/24 via cilium_host        ← 不变（入口引导）
10.244.0.0/24 via cilium_host mtu 1450    （消失）                              ← 远端条目
10.244.2.0/24 via cilium_host mtu 1450    （消失）                                 全拆
10.244.1.166 dev cilium_host              10.244.1.166 dev cilium_host         ← 不变（网关本体）
10.0.0.0/8 via 10.100.0.1（cloud-init 注）  同一条                                ← 不变（DO 注的，cilium 不碰）
```

远端 /24 条目在 tunnel 期的作用是「把远端 Pod 流量逼进 cilium_host/BPF 去封装」;
native 不封装了，它们失去存在意义、agent 主动拆除，远端流量改由 /8 兜底送进 fabric。

**排障旁证**: 切换后 `ip route` 里若还能看到带 `mtu 1450` 的远端条目，说明 agent 没有
真正以 native 配置重启——路由是配置的下游产物，这个检查比比对 Pod AGE 更直接。

### 3.4 排障（native 特有）

跨节点不通时查三层，每层都有独立故障面:

| # | 查什么 | 命令 | 典型故障 |
|---|--------|------|---------|
| ① | fabric 路由在不在 | `GET /v2/vpcs/<id>/subnets/<sid>/routes` | 加节点漏配 /24 → 对端不可达 + 本端 Pod 源被丢 |
| ② | 云防火墙 UDP 放了没 | `doctl compute firewall get …` | 漏放 → 跨节点 UDP 静默消失（DNS 超时），TCP/ICMP 正常 |
| ③ | cilium 配置生效没 | `ip route`（看有无 mtu 1450 远端条目，3.3 旁证） | ConfigMap 变更没 rollout restart → agent 跑旧配置 |

逐层排查方法与工具假象见 `basic3.md` 10.6。

## 4. 观测命令速查

第 2 章已展示的（ipcache、路由表、设备、bpftool lxc）不重复，这里是剩余四件套:

```bash
# ① 谁挂在哪（网卡级程序——eth0/eth1 每方向各一段）
ssh root@<节点IP> bpftool net | grep -E 'eth[01]'

# ② 内核里加载了多少 BPF 程序、什么类型
ssh root@<节点IP> bpftool prog show | head -20

# ③ cilium 的 LB map（Service -> 后端 的翻译现场，对照 kubectl get endpoints 看）
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf ct list global | head -5

# ④ 每个包的裁决现场（Hubble 事件流的底层数据）
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg monitor -v --to-drop 2>/dev/null | head
```

---

一句话总结:

> **Cilium = Pod 网络（必然）+ Service 网络（可选）+ 策略执行 + 可观测;
> 「交换机/路由器」这些设备概念全部内化进每端一段的 eBPF 程序与几张 map——
> 应用层看到的仍是那个最朴素的「网段 + 网关」模型，这正是 CNI 可整体替换的原因。**
