# eBPF —— 内核可编程层

> 配套文档: `cilium.md`（eBPF 在 K8s 网络的头号应用——本仓库 v2 集群的数据面）、`flannel.md`（v1 数据面——被 eBPF 方案替代的 iptables 世界）、`oci-spec.md`（eBPF 的另一处出场: cgroup 设备白名单）。
> 本文只讲 eBPF 本体: 是什么、从哪来、凭什么安全、能挂在哪、快不快——不绑定任何具体项目。

## 目录

- [1. 是什么、从哪来](#1-是什么从哪来)
- [2. 安全模型: verifier 与 JIT](#2-安全模型-verifier-与-jit)
- [3. 与 iptables 家族的关系（三层角色）](#3-与-iptables-家族的关系三层角色)
- [4. 挂载点全景: 不止网络](#4-挂载点全景-不止网络)
- [5. 性能与代价（诚实的一面）](#5-性能与代价诚实的一面)

---

## 1. 是什么、从哪来

一句话: **在内核里注册「经静态验证安全的小程序」，挂在某个挂载点上，事件发生时被内核调用**。

三个要素:

```
① 一段 C 写的、经 clang 编译成 BPF 字节码的小程序（几十~几百行）
② 一个挂载点（hook）: 网卡收发包、系统调用入口、cgroup 事件、socket 操作…
③ 一张内核数据结构（BPF map）: 程序与用户态（控制面 agent）交换状态
   ——「控制面写 map，数据面读 map」是所有 eBPF 系统的共同架构
```

事件驱动是理解它的钥匙: eBPF 程序**不运行、只等待**——每个包到达、每次系统调用、每次设备打开，内核才在事件现场调用它。所以它天然适合「每个包/每次调用都要做的决策」: 转发、过滤、统计、观测。

**历史脉络——从「看什么」到「往哪送」**:

- **cBPF（1992，BSD Packet Filter）**: 为 tcpdump/libpcap 服务的**抓包过滤器**——内核里先筛、只把匹配的包拷给用户态（省掉全量拷贝）。出生时就带 VM + 验证思想的雏形，但定位是**观察**（capture filter）
- 同时代的 **iptables/netfilter（1998~）**: 一开始就是**策略与转发**的地盘（NAT、防火墙、mangle）。两者井水不犯河水: BPF 管「看什么」，iptables 管「拦什么/往哪送」
- **eBPF（2014）**: VM 升 64 位 + JIT、新增 **map**（程序有了可变状态）和一整套**挂载点**（从网卡收包扩展到 syscall/cgroup/socket/tracepoint）——从「只读观察」进化为「**可行动**」（XDP 直接 DROP/改包、TC 上 redirect），开始正面进入 iptables 的领地
- 产业印证: Cilium 2016 年初创时卖点还是「eBPF 做策略 + 可观测」——先在 iptables 管不到的地方立足; kube-proxy 替换 2018 年后才成熟——再回头吃掉 iptables 的核心业务（详见 `cilium.md`）

## 2. 安全模型: verifier 与 JIT

用户态程序直接进内核执行? ——不可能的。eBPF 的安全性靠三道闸:

| 闸 | 做什么 | 结果 |
|----|--------|------|
| **verifier（验证器）** | 加载时静态分析: 证明程序**必定终止**（有界循环）、不越界访问内存、只访问声明过的 map | 通过才放行; 不通过直接拒绝加载 |
| JIT 编译 | 字节码即时编译成宿主 CPU 原生指令 | 执行速度接近手写内核代码 |
| 权限门槛 | 加载需要 `CAP_BPF`/root（容器场景由特权组件持有，如 cilium-agent） | 普通容器塞不进来 |

**「一小段程序」的边界正是 verifier 画出来的**: 它能证明安全的逻辑（查表、改包、丢包、计数）写得进 BPF; 它证明不了的复杂逻辑写不进。这就是为什么 eBPF 程序都长得像「查一张表 → 做一个决定」——不是风格偏好，是安全模型的产物。

> 推论一: **verifier 保证安全，不保证快**——写得很差的程序（每次遍历大数组）照样慢（见第 5 节）。
> 推论二: **过滤只是用途之一**——cgroup v2 的设备白名单用 `BPF_PROG_TYPE_CGROUP_DEVICE` 实现（runc 挂一段 BPF，每次进程 `open("/dev/xxx")` 时内核按清单放行），ALLOW/DENY 只是返回值语义（见 `oci-spec.md` 第 6 节）。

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

所以三代的关系是: **iptables-legacy 做死 → nftables 续命 → eBPF 另立门户**——不借 netfilter 的 hook，在 TCX 等更早的位置直接拦截，包根本不进检查站（实证见 `cilium.md` 第 1 章对照表——KUBE-* 链一条不剩）。

四个维度的对照:

| | iptables（xtables） | eBPF |
|---|---------|------|
| 更新成本 | 用户态重新生成整表 → 原子换入内核（`iptables-restore`） | map 单条目原子更新，数据面零中断 |
| 数据结构 | 线性规则链，每包 O(n) 逐条 match + 链间跳转 | 哈希表/LRU/数组——O(1) 查找 |
| 表达力 | match + target 的固定词汇表 | 任意逻辑（过 verifier 即可） |
| 可观测 | `iptables-save` 读规则，看不到「哪条没命中」 | 每个包可打事件（Hubble 的数据来源） |

## 4. 挂载点全景: 不止网络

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

### 4.1 容器场景最常见的三类挂载点（深入）

上面第 4 节的总表里，容器场景最常碰到的是这三类——注意它们分属三个领地，**只有第一类是网络**:

1. **TC/TCX（traffic control，网卡队列）——网络领地**: 每个收/发包时调用——Cilium 的 `cil_from_container` 就挂在这（实物见 `cilium.md` 2.5）。TCX 是 tc 的现代版（内核 6.2+，程序可原子替换、无需排队），Ubuntu 6.8 内核自动选用。
2. **cgroup 程序——设备访问领地**: cgroup 事件时调用——**设备白名单**（GPU/字符设备等任何 `/dev` 设备的放行与拒绝，`oci-spec.md` 第 6 节: 容器拿到 `/dev/nvidia0` 靠的就是它）+ socket 权限钩子。与网络无关。
3. **kprobe/tracepoint/uprobe——观测领地**: 任意内核函数/用户函数入口调用——观测类工具（`bpftrace`、Pixie）的地盘，不改行为只看事件。

另有一个属于网络领地但容器场景不常用的: **XDP**（网卡驱动层最早点，DDoS 防御/前沿过滤，包一到位就能 DROP，内核协议栈都不用走）。Cilium 支持 XDP 加速，本集群未启用。

## 5. 性能与代价（诚实的一面）

**直接跑在内核里，是快了还是慢了? 结论: 通常更快，但有明确开销**。eBPF 的优势不是「程序本身快」，而是「用一次原生级查表，替代了原本更贵的机制」（线性规则匹配、协议栈绕行、用户态往返）。

快的一面:

- JIT 后接近手写内核代码（纳秒级）; 处理在内核现场，没有用户态往返（对照「包送用户态进程再送回来」的架构才是数量级差距）
- O(1) map 查找 vs 数百条 iptables 规则的 O(n) 链——高 Service 数场景 CPU/延迟差距数倍（Cilium 官方基准）
- XDP 在驱动层即可丢包，包不用走协议栈（iptables 至少要把包送进 netfilter）

开销的一面:

| 开销 | 说明 |
|------|------|
| 逐 hook 固定成本 | 每个包经过挂载点都要执行一次程序（即使逻辑只是「查表→放行」也有几十 ns 量级）——纯增量，靠替代掉的旧开销抵消 |
| 多层挂载叠加 | TCX、cgroup、socket 层都挂程序时逐层累积; 写得差的程序照样慢——verifier 保证安全，不保证快 |
| map 并发争用 | 高流量下热点 map 的原子操作有竞争（Cilium 用 per-CPU map 规避） |
| 监控本身有价 | 事件拷进 ring buffer 有成本，全量开启有可观开销 |
| kprobe 类观测点最贵 | 挂 `connect()` 级高频路径时每秒百万次调用，开销远大于 TC 场景——观测型 eBPF 的纪律是**用完就摘** |
| 内存 | 程序 + map 常驻内核内存，不可换出（几十 KB~MB 级） |

**本仓库集群的现状**（3 节点 + 个位数 Service）: eBPF 对 iptables 的性能优势小到测不出来——**换 Cilium 的动机是可观测性与策略能力，不是性能**（性能收益是规模上去之后的事; 排障成本的实例——`nodePort.addresses` 坑，见 `basic3.md` 8.4 与 `cilium.md` 3.4）。

---

一句话总结:

> **eBPF = 「挂载点 + verifier + map」三件套构成的内核通用扩展机制:
> 不改内核源码、不写内核模块，也能安全地把「每个包/每次调用都要做的决策」下沉进内核现场执行。**
