# eBPF 与内核数据面 —— 从 iptables 到 Cilium

> 配套文档: `../basic3.md`（Cilium 集群重建——本文观测点在该集群实测）、`flannel.md`（v1 数据面——本文第 5 节与其逐项镜像对照）、`oci-spec.md`（eBPF 的另一处出场: cgroup 设备白名单）。
> 回答五个问题: eBPF 是什么、从哪来; 内核凭什么敢跑你塞的代码; 它和 iptables 家族是什么关系; 它能挂在内核哪些地方（不止网络）; Cilium 用它替换了什么、付出了什么。

## 目录

- [1. 是什么、从哪来](#1-是什么从哪来)
- [2. 安全模型: verifier 与 JIT](#2-安全模型-verifier-与-jit)
- [3. 与 iptables 家族的关系（三层角色）](#3-与-iptables-家族的关系三层角色)
- [4. Cilium 收编了什么（边界与性质）](#4-cilium-收编了什么边界与性质)
- [5. 节点现场实测（flannel.md 同款姿势）](#5-节点现场实测flannelmd-同款姿势)
- [6. 挂载点全景: 不止网络](#6-挂载点全景-不止网络)
- [7. 性能与代价（诚实的一面）](#7-性能与代价诚实的一面)
- [8. 观测命令速查](#8-观测命令速查)

---

## 1. 是什么、从哪来

一句话: **在内核里注册「经静态验证安全的小程序」，挂在某个挂载点上，事件发生时被内核调用**。

三个要素:

```
① 一段 C 写的、经 clang 编译成 BPF 字节码的小程序（几十~几百行）
② 一个挂载点（hook）: 网卡收发包、系统调用入口、cgroup 事件、socket 操作…
③ 一张内核数据结构（BPF map）: 程序与用户态（cilium-agent）交换状态
   ——「控制面写 map，数据面读 map」是所有 eBPF 系统的共同架构
```

事件驱动是理解它的钥匙: eBPF 程序**不运行、只等待**——每个包到达、每次系统调用、每次设备打开，内核才在事件现场调用它。所以它天然适合「每个包/每次调用都要做的决策」: 转发、过滤、统计、观测。

**历史脉络——从「看什么」到「往哪送」**:

- **cBPF（1992，BSD Packet Filter）**: 为 tcpdump/libpcap 服务的**抓包过滤器**——内核里先筛、只把匹配的包拷给用户态（省掉全量拷贝）。出生时就带 VM + 验证思想的雏形，但定位是**观察**（capture filter）
- 同时代的 **iptables/netfilter（1998~）**: 一开始就是**策略与转发**的地盘（NAT、防火墙、mangle）。两者井水不犯河水: BPF 管「看什么」，iptables 管「拦什么/往哪送」
- **eBPF（2014）**: VM 升 64 位 + JIT、新增 **map**（程序有了可变状态）和一整套**挂载点**（从网卡收包扩展到 syscall/cgroup/socket/tracepoint）——从「只读观察」进化为「**可行动**」（XDP 直接 DROP/改包、TC 上 redirect），开始正面进入 iptables 的领地
- 产业印证: Cilium 2016 年初创时卖点还是「eBPF 做策略 + 可观测」——先在 iptables 管不到的地方立足; kube-proxy 替换 2018 年后才成熟——再回头吃掉 iptables 的核心业务

## 2. 安全模型: verifier 与 JIT

用户态程序直接进内核执行? ——不可能的。eBPF 的安全性靠三道闸:

| 闸 | 做什么 | 结果 |
|----|--------|------|
| **verifier（验证器）** | 加载时静态分析: 证明程序**必定终止**（有界循环）、不越界访问内存、只访问声明过的 map | 通过才放行; 不通过直接拒绝加载 |
| JIT 编译 | 字节码即时编译成宿主 CPU 原生指令 | 执行速度接近手写内核代码 |
| 权限门槛 | 加载需要 `CAP_BPF`/root（容器场景由 cilium-agent 所在的特权 Pod 持有） | 普通容器塞不进来 |

**「一小段程序」的边界正是 verifier 画出来的**: 它能证明安全的逻辑（查表、改包、丢包、计数）写得进 BPF; 它证明不了的复杂逻辑写不进。这就是为什么 eBPF 程序都长得像「查一张表 → 做一个决定」——不是风格偏好，是安全模型的产物。

> 另一个推论: **verifier 保证安全，不保证快**——写得很差的程序（每次遍历大数组）照样慢，见第 7 节。

> 对照 `oci-spec.md` 第 6 节: cgroup v2 的设备白名单用 `BPF_PROG_TYPE_CGROUP_DEVICE` 实现——runc 在容器 cgroup 上挂一段 BPF，每次进程 `open("/dev/xxx")` 时内核执行它按清单放行。**过滤（ALLOW/DENY）只是 eBPF 用途的一种**，是返回值语义而已。

## 3. 与 iptables 家族的关系（三层角色）

先纠正一个易错点: iptables 的**执行**同样在内核态——规则常驻内核内存，每个包在挂载点被内核现场匹配，全程不出内核。「iptables 在用户态」只指**维护**（用户态工具经 `setsockopt` 提交规则）。所以 iptables 与 eBPF 在「用户态配置、内核态执行」这点上**架构同构**，真正的差异在本节末的四个维度。

**三层角色划分（谁配置、谁执行、谁转发）**:

```
用户态前端              内核态引擎                        内核转发
iptables CLI      →    xtables（挂在 netfilter 的        IP 协议栈
                        5 个 hook 上）: 规则存放           （查路由表、TTL、送出网卡——真正
nft CLI           →    nf_tables（同一批 hook 上              把包送走的是它）
（iptables-nft    →    换的新引擎: VM + set/map）      ↑
  旧语法翻译进 nf_tables）                        netfilter hook = 架在转发路径上的检查站
                                                （PREROUTING/FORWARD/…，做拦截/改写/放行的决策）
```

- **iptables 是前端不是执行者**: CLI/库把语法翻译成规则提交内核，自己不碰任何包
- **netfilter 不「转发」**: 严格说转发是 IP 层做的——包被 DNAT 改了目标后还要回到 IP 层重新查路由。netfilter 是**转发路径上的决策框架**，不是转发引擎本身（类比: netfilter 是高速公路的收费站+调度室，开车的是 IP 协议栈）
- **iptables 与 nftables 是同一层**（都是前端，区别在后端引擎 xtables vs nf_tables）; netfilter 是两者共同的 hook 基础设施

**iptables-legacy 的天花板是双重固定**: 挂载点固定（netfilter 只有 5 个钩子）+ 词汇表固定（match × target 的组合，表达不出任意算法）。它的归宿不是消失——netfilter 家族自己进化出了 **nftables**（内核 3.13+）: 小字节码 VM + set/map 数据结构（O(1) 查找、原子批量更新，思路与 BPF 同源），旧语法经 `iptables-nft` 后端兼容。K8s 生态的动向: 新版 kube-proxy 默认后端已是 **nftables 模式**。

所以三代的关系是: **iptables-legacy 做死 → nftables 续命 → eBPF 另立门户**——不借 netfilter 的 hook，在 TCX 等更早的位置直接拦截，包根本不进检查站。Cilium 的对标物严格说是「kube-proxy + 它选的任何后端」，而不只是 iptables。

四个维度的对照:

| | iptables（xtables） | eBPF |
|---|---------|------|
| 更新成本 | 用户态重新生成整表 → 原子换入内核（`iptables-restore`） | map 单条目原子更新，数据面零中断 |
| 数据结构 | 线性规则链，每包 O(n) 逐条 match + 链间跳转 | 哈希表/LRU/数组——O(1) 查找 |
| 表达力 | match + target 的固定词汇表 | 任意逻辑（过 verifier 即可） |
| 可观测 | `iptables-save` 读规则，看不到「哪条没命中」 | 每个包可打事件（Hubble 的数据来源） |

一个数字对比（本仓库两代实测）: v1（kube-proxy）iptables 里 `KUBE-SERVICES/SVC/SEP` 链共数百条; v2（Cilium）**一条都没有**——Service 逻辑收进了几张 BPF map + 每网卡一段程序（`basic3.md` 第 4 节）。

## 4. Cilium 收编了什么（边界与性质）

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
| veth 网桥转发（cni0 的 FDB 交换） | veth 对上直接 `bpf_redirect`，**不过网桥** | v1 有 cni0，v2 只有 cilium_host/cilium_net（第 5.1 节） |
| conntrack（Service 回程） | BPF 自己的 conntrack map（`ct` map） | 每包事件可见 |
| Masquerading（Pod 出公网 SNAT） | 可选 eBPF SNAT（本集群仍用 IPTables 模式，`cilium-dbg status`） | 与 flannel 时代相同 |
| NetworkPolicy 的执行点 | 每包查 policy map → ALLOW/DENY verdict（flannel 时代没有执行者） | Hubble 的 `--verdict DENIED` 事件流 |
| 可观测性（tcpdump + 人肉） | 每包产出事件进 ring buffer → Hubble 实时读取 | `hubble observe` |

**为什么「替换 kube-proxy」可行——服务发现的数据结构**: kube-proxy 的本质是「把 Endpoints 翻译成 iptables 规则」; Cilium 把同一份信息放进 **LB map**（后端列表）+ **backend map**（后端真实地址），数据面程序每个包现场查表完成选择。规则更新从「整链重写」变成「map 原子更新」——这也是 Service 变更时 kube-proxy 有可感知延迟、Cilium 几乎即时的根本原因。

**身份（identity）——Cilium 独有的概念**: 每个 Pod/IP 属于一个 security identity（标签集的哈希），策略和转发的判定基于 identity 而非 IP 段——比 NetworkPolicy 的纯 IP 语义更强的表达力，同样是 map 里的一条记录（第 5.3 节的 ipcache 实物）。

## 5. 节点现场实测（flannel.md 同款姿势）

> 本节全部为 v2 集群（k8s1，2026-11-27）实测输出，与 `flannel.md` 第 2~4 节的 flannel 版逐项对照——同一个问题（Pod 怎么连起来）的两代答案。

### 5.1 每节点的三件套（对照 flannel.md 第 2 节）

```
lxc<hash>@ifN            ← 每个 Pod 一对（容器内 eth0 ↔ 宿主端 lxc——注意不是 vethxxx，
        │ 上端              且不挂任何网桥! 对端 netns 是 cni-<uuid>）
cilium_host (10.244.1.166/32) ← veth 对（与 cilium_net 成对），持本节点 Pod 网段网关 IP
        │ 路由下一跳          ——取代 cni0 的网关角色，但不是网桥（无 FDB/MAC 学习）
cilium_vxlan             ← VTEP（UDP 8472，VNI 由程序动态选）
        │ 封装后走
eth1 (10.100.0.2)         ← VPC 物理网络（与 flannel 时代相同）
```

设备对照实测（`ip -br link`）: flannel 节点有 `cni0 + flannel.1 + vethxxx`;
Cilium 节点只有 `cilium_host/cilium_net（一对 veth）+ cilium_vxlan + lxc<hash>`——**没有网桥**。
「有没有 cni0」是区分 CNI 派系的第一个问题: bridge 派（flannel/weave）有，纯路由派（cilium/calico）没有。

**cilium_host = 本节点所有 Pod 的网关**（cni0 时代 `10.244.x.1` 角色的继任者）——Pod 内实测:

```
# k8s1 上的 Pod（10.244.1.193）内部:
default via 10.244.1.166 dev eth0     ← 默认网关 = k8s1 的 cilium_host IP
10.244.1.166 dev eth0 scope link
```

但与 cni0 的「网关」有三处不等同:

| | v1: cni0 | v2: cilium_host |
|---|---|---|
| Pod 的 default via | 10.244.x.1（网桥 IP，**/24**——接口拥有整个本节点 Pod 子网） | 10.244.x.166（veth IP，**/32**——子网所有权不在任何接口上，节点上才有 `10.244.1.0/24 via 10.244.1.166` 这种「via 自己网关」的怪路由） |
| 设备身份 | 真 IRB 设备（bridge + IP，内核三层终结） | **名义网关**——Pod 发往网关 MAC 的帧一进宿主端 lxc 就被 TCX 程序接管（查 ipcache 决定 redirect 或封装），内核真正到 cilium_host 做三层终结的场景很少; 它更多是「Pod 需要一个网关地址写默认路由」这个地址学惯例的载体 |
| 出公网 | MASQUERADE（iptables） | 同（本集群 Masquerading 仍为 IPTables 模式）——网关身后叠着 NAT 网关角色，与 v1 一致 |

### 5.2 全景证据: 路由表（k8s1 实测，对照 flannel.md 第 2 节那张表）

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

### 5.3 邻居表是空的——VTEP 映射搬进了 map（对照 flannel.md 第 4 节 ③）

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

这张 **ipcache** 是 Cilium 的中枢 map: 每行同时记录「这个 IP 是谁（identity）+ 在哪（本地 / 哪个 VTEP 后面）」——**flannel 里分属两个世界的信息**（邻居表管位置、iptables 规则管策略）**被一张 O(1) 哈希表统一**。数据面程序每包查它一次，同时完成「往哪送」和「按什么身份送」两个判定。

### 5.4 跨节点 Pod 互访: 逐跳拆解（对照 flannel.md 第 4 节）

k8s1 上的 Pod（10.244.1.x）ping k8s2 上的 Pod（10.244.2.y）:

```
① 源 Pod: 目标异网段 → 帧发网关（cilium_host 的 MAC），目的 IP 不变
   ——与 flannel 时代完全相同（Pod 寻址层面没有变化，flannel.md 5.1 的诚实三层依然成立）

② 到达宿主端 veth（lxc）: TCX 挂载的 cil_from_lxc 执行——
   查 ipcache: 「10.244.2.y → tunnelendpoint=10.100.0.5」→ 需要 VXLAN
   （flannel 时代这一步是内核查路由表 via flannel.1 + 查静态邻居表）

③ eBPF 直接封装: 外层 IP 10.100.0.2 → 10.100.0.5（eth1，VPC），UDP 8472
   ——封装动作发生在 BPF 程序里（bpf tunnel key），不经内核 vxlan 设备的邻居路径

④ 外层包正常走 eth1 路由（VPC）——underlay 行为与 flannel 时代一致

⑤ 对端反向执行: 解封装 → 查 ipcache（身份+策略判定）→ redirect 进目标 Pod 的 veth
```

对照: flannel 的 ②~③ 是「内核路由表 + PERMANENT 邻居表 + vxlan 内核模块」三层协作; Cilium 把这三步合并成「查一次 map + 程序内封装」，**内核对象只剩入口路由一个作用**。

### 5.5 同节点 Pod 互访: veth → BPF redirect → veth（无网桥、无交换）

cni0 消失后「谁来交换」的正面回答。k8s1 上 Pod A（10.244.1.x）→ Pod B（10.244.1.y），同 /24 互为「二层邻居」:

```
① Pod A: 同网段 → 直接 ARP「谁有 10.244.1.y?」
   （ARP 请求帧进入宿主端 lxc 后由 TCX 上的 BPF 程序应答——ARP responder，
    不泛洪、不经过任何真实交换机/网桥——对照 flannel 时代要靠 cni0 的 FDB 广播）

② 帧到达 Pod A 的宿主端 lxc → TCX 挂载的 cil_from_lxc 执行:
     查 ipcache → 「10.244.1.y 在本节点」（tunnelendpoint=0.0.0.0，5.3 节实测的表）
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

**把三层串起来的观察**: 同 Pod 内（lo）、同节点、跨节点其实是同一条 eBPF 流水线的三个分支——程序挂在 lxc 的 TCX 上，查同一张 ipcache: 目的在本 Pod → lo 语义; 目的在本地其它 Pod → redirect（本节）; 目的在远端 → VXLAN 封装（5.4 节）。**「同节点/跨节点」的区分不再是两个组件的分工（v1 里 cni0 管 L2、flannel.1 管隧道），而是同一段程序查表后走不同出口**。

### 5.6 概念模型 vs 物理真相（对照 flannel.md 5.2 的表）

| flannel 的物理真相 | Cilium 的实际做法 |
|--------------------|-------------------|
| VTEP MAC 静态填（PERMANENT），从不泛洪 | 连邻居表都不要——VTEP 在 ipcache map 里，**内核的 VXLAN 邻居路径整个旁路** |
| 转发查路由表（`via … dev flannel.1`） | 转发查 ipcache（路由表只引导到 cilium_host） |
| 封装由内核 vxlan 模块做 | 封装由 BPF 程序做（bpf tunnel key） |
| 同节点互访走 cni0 内核 L2 交换 | 同节点互访 veth→veth 直接 redirect，不进网桥/慢路径 |
| MTU 设在 flannel.1 设备上（1450） | MTU 标在远端路由条目上（1450），设备保持 1500 |
| 帧大小/路径用 tcpdump 看 | 同样 tcpdump 可见（VXLAN 还是普通 UDP）——**underlay 可观测性没变** |

排障姿势的迁移: flannel 时代「路由表 + 邻居表 + iptables」三板斧; Cilium 时代是「`ip route`（入口引导）+ `cilium-dbg bpf ipcache`（真决策表）+ `hubble observe`（每包裁决）」——**决策从内核对象搬进了 map，排障工具也跟着搬**。

## 6. 挂载点全景: 不止网络

挂载点决定能干什么，而挂载点**遍布内核各子系统**——网络只是最成熟的一个领地:

| 领地 | 挂载点 | 能做什么 | 代表项目 |
|------|--------|---------|---------|
| **网络** | TCX/XDP/socket | 转发、过滤、负载均衡 | Cilium |
| **设备访问** | cgroup device（`BPF_PROG_TYPE_CGROUP_DEVICE`） | 按清单放行/拒绝 `open("/dev/xxx")` | **runc**——`oci-spec.md` 第 6 节: cgroup v2 没有 devices controller，白名单变成挂在容器 cgroup 上的一段 BPF |
| **安全策略** | BPF LSM（内核 5.7+） | 在 `inode_permission`/`file_open` 等数百个安全检查点上挂自定义策略 | 运行时防护（补充/替代 SELinux/AppArmor 的思路） |
| **系统调用** | seccomp-BPF | 按调用号+参数过滤 | **容器标配**——config.json 的 `seccomp` 字段底层就是 BPF 程序 |
| **调度器** | sched_ext（内核 6.12+） | **整个 CPU 调度策略可用 BPF 写**，失败自动回退默认调度器 | scx_rusty 等（Google/Uber） |
| **观测** | kprobe/tracepoint/uprobe | 内核/用户态任意函数的事件流 | bpftrace、Pixie |
| **存储 I/O** | 块层 BPF 钩子 | I/O 调度策略 | 较新、应用少 |

**本仓库已经默默用了三处**: 设备白名单（runc）、seccomp（config.json 过滤字段）、Cilium（网络）——前两个是容器世界「天然就在用」却最容易被忽略的。

**sched_ext 是标志性事件**: 连内核最核心的调度器都开放了 BPF 编程——「挂载点 + verifier + map」已从网络技术演进成内核的**通用扩展机制**: 不改内核源码、不写内核模块（LKM 无安全边界），也能安全地改变内核行为。这也是「内核可编程层」命名的由来: filter 只是它最早的一种返回值语义。

### 6.1 网络侧的三个经典挂载点（容器场景）

1. **TC/TCX（traffic control，网卡队列）**: 每个收/发包时调用——**Cilium 数据面的主场**。本集群实测 `cilium-dbg status` 输出 `Attach Mode: TCX`: TCX 是 tc 的现代版（内核 6.2+，程序可原子替换、无需排队），Ubuntu 6.8 内核自动选用。`bpftool net` 可见 eth0/eth1 的 ingress/egress 各挂着 `cil_from_netdev`/`cil_to_netdev`。
2. **cgroup 程序**: cgroup 事件时调用——设备白名单（`oci-spec.md` 第 6 节）、socket 权限钩子。
3. **kprobe/tracepoint/uprobe**: 任意内核函数/用户函数入口调用——观测类工具（`bpftrace`、Pixie、Cilium 的部分 metrics）的地盘，不改行为只看事件。

另有一个不在容器场景但常被相提并论的: **XDP**（网卡驱动层最早点，DDoS 防御/前沿过滤，包一到位就能 DROP，内核协议栈都不用走）。Cilium 支持 XDP 加速，本集群未启用。

## 7. 性能与代价（诚实的一面）

**直接跑在内核里，是快了还是慢了? 结论: 通常更快，但有明确开销**。eBPF 的优势不是「程序本身快」，而是「用一次原生级查表，替代了原本更贵的机制」（线性规则匹配、协议栈绕行、用户态往返）。

快的一面:

- JIT 后接近手写内核代码（纳秒级）; 处理在内核现场，没有用户态往返（对照「包送用户态进程再送回来」的架构才是数量级差距）
- O(1) map 查找 vs 数百条 iptables 规则的 O(n) 链——Cilium 官方基准里高 Service 数场景 CPU/延迟差距数倍
- XDP 在驱动层即可丢包，包不用走协议栈（iptables 至少要把包送进 netfilter）

开销的一面:

| 开销 | 说明 |
|------|------|
| 逐 hook 固定成本 | 每个包经过挂载点都要执行一次程序（即使逻辑只是「查表→放行」也有几十 ns 量级）——纯增量，靠替代掉的旧开销抵消 |
| 多层挂载叠加 | TCX、cgroup、socket 层都挂程序时逐层累积; 写得差的程序照样慢——verifier 保证安全，不保证快 |
| map 并发争用 | 高流量下热点 map 的原子操作有竞争（Cilium 用 per-CPU map 规避） |
| 监控本身有价 | Hubble/monitor 是把事件拷进 ring buffer，全量开启有可观开销（本集群 Flows 上限 4095 条也是内存的刻意限制） |
| kprobe 类观测点最贵 | 挂 `connect()` 级高频路径时每秒百万次调用，开销远大于 TC 场景——观测型 eBPF 的纪律是**用完就摘** |
| 内存 | 程序 + map 常驻内核内存，不可换出（几十 KB~MB 级） |

**本集群现状**: 3 节点 + 个位数 Service，eBPF 对 iptables 的性能优势小到测不出来——**换 Cilium 的动机是可观测性与策略能力，不是性能**（性能收益是规模上去之后的事）。

**排障成本**也记一笔: 本集群的实例——`nodePort.addresses` 坑（`basic3.md` 8.4）发生在「cilium-agent 自动选地址」这个控制面逻辑里，数据面 eBPF 完全无辜——eBPF 系统的排障重点是**控制面配置如何进了 map**，而不是内核（排障工具见第 5.5 节末尾）。

## 8. 观测命令速查

第 5 节已展示的（ipcache、路由表、设备）不重复，这里是剩余四件套:

```bash
# ① 谁挂在哪（每网卡每方向一段程序——TCX 挂载的实证）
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

> **iptables 时代的 K8s 网络 = 内核提供固定机制（5 个钩子 + match/target 词汇表），组件拼装规则;
> eBPF/Cilium 时代 = 数据面逻辑整体下沉内核，map 成为新的「规则文件」。
> 换掉的不是功能，是「规则存在哪、由谁执行」这个架构本身。**
