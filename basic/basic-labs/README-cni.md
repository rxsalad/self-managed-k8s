# CNI 实验（containerd ↔ 网络插件）

> 对应 `basic2.md` 5.2。理论背景: `../concepts/flannel.md`（VXLAN 原理全景）。
> 可复现资产: `mycni`（手写最小插件，bash 版 bridge+veth+IPAM）+ `demo-cni.sh`（驱动脚本）。
> 承接 5.1 的认知修正: **CNI 的调用者是 containerd 的 CRI 插件**（RunPodSandbox 内部），
> 不是 kubelet——本实验的每次调用都是对那个内部行为的复刻。

## CNI 是什么（导言）

CNI（Container Network Interface）与 CRI 不同，**不是 gRPC 服务**——
它就是「**一些无状态的插件二进制 + 一份调用约定**」。一个集群里的「CNI」
物理上就是这两堆东西:

```
/opt/cni/bin/       ← 插件二进制（flannel、bridge、host-local、portmap…）
/etc/cni/net.d/     ← conflist 配置（声明用哪些插件、什么参数）
spec 文档 + libcni   ← 调用约定
```

**没有守护进程、没有 gRPC、没有服务端口**——四大接口里唯一的「非服务」:

| | 形态 | 通信方式 |
|---|---|---|
| CRI | containerd 是 gRPC 服务端 | 网络 socket |
| CSI | 驱动是 gRPC sidecar Pod | 网络 socket |
| device plugin | gRPC（kubelet ↔ 插件） | 网络 socket |
| **CNI** | **普通可执行文件** | **fork+exec + stdio** |

约定本体（谁调它时发生什么）:

```
运行时（containerd 的 CNI 库）按约定调插件:
  stdin     ← 一段配置 JSON（conflist 里该插件的段）
  环境变量  → CNI_COMMAND=ADD/DEL/CHECK/VERSION
              CNI_CONTAINERID / CNI_NETNS(绝对路径!) / CNI_IFNAME / CNI_ARGS
  stdout    ← ADD 时输出 CNI Result JSON——运行时拿它填 Pod 的 IP
  stderr    → 被运行时丢弃（生产）
```

「调用约定」也不止怎么调，还包括: 配置 schema（capabilities 声明如
portMappings）、VERSION 协商（实验 B3 的握手）、delegate/IPAM 委托语义、
以及**运行时的义务清单**（谁建 netns、何时调 ADD/DEL/CHECK、Result 怎么
用——所以 containerd 也算 CNI 规范的实现方之一）。

三类调用时机（全部发生在 containerd 的 CRI 插件里，实测见 5.1 实验 B）:

| 时机 | 命令 |
|------|------|
| RunPodSandbox（先建 netns 并 CNI ADD，**然后才创建 pause 容器**） | ADD |
| StopPodSandbox | DEL |
| kubelet 定期健康检查（经 CRI → containerd） | CHECK |

conflist（链式委托）: `/etc/cni/net.d/10-flannel.conflist` 里 plugins 数组
是 `[flannel, portmap]`——flannel 自己再 delegate 给 bridge/IPAM 插件。
**本实验的 mycni 相当于把 flannel 链的最底层一步（bridge+veth+IP）单独写出来**。

**为什么规范能这么薄——关键在分工**: CNI 故意只管「节点上的最后一跳」
（netns 里的接口接线），**集群级的智能全部不在规范里**——子网分配、路由
分发、跨节点隧道由各家 CNI 自己的带外控制面做（flannel daemon + subnet.env、
Calico 的 BGP、Cilium 的 eBPF）。规范薄，是因为它把难题外包给了各家的
控制面，自己只标准化「接口」本身。mycni 之所以 90 行能跑，正因为只需实现
「最后一跳」——其余的本来就不归它管。

## 目录

- [0. 原理速览: 一次 ADD 的完整契约](#0-原理速览-一次-add-的完整契约)
- [1. 谁在调用: 进程级解剖（抓现行）](#1-谁在调用-进程级解剖抓现行)
- [2. 实验 A: 观测 flannel 的产物](#2-实验-a-观测-flannel-的产物)
- [3. 实验 B: mycni——手写最小插件](#3-实验-b-mycni手写最小插件)
- [4. 实验 C: 网络对象观测（实测结果）](#4-实验-c-网络对象观测实测结果)
- [5. 踩坑档案](#5-踩坑档案)
- [6. mycni 与 flannel 的对照](#6-mycni-与-flannel-的对照)

---

## 0. 原理速览: 一次 ADD 的完整契约

`demo-cni.sh` 里的 `call_cni` 函数就是 containerd CRI 插件 fork 插件二进制
那一跳（第 1 节解剖图的第 ② 步）的逐字复刻:

```bash
echo '{"name":"mycni","cniVersion":"1.0.0","type":"mycni"}' \
  | CNI_COMMAND=ADD CNI_CONTAINERID=cid-a \
    CNI_NETNS=/var/run/netns/cni-a CNI_IFNAME=eth0 \
    CNI_PATH=/opt/cni/bin \
  /opt/cni/bin/mycni
```

插件收到后（mycni 的 ADD 六步）: 建桥（幂等）→ 建 veth 对 → 容器端移进
netns 改名 eth0 → 分配 IP → 默认路由 → **输出 Result JSON**。
运行时解析 Result 的 `ips[0].address` 填进 sandbox 状态——
`crictl inspectp` 看到的 `.status.network.ip` 就是插件 stdout 的回声。

[⬆ 返回目录](#目录)

## 1. 谁在调用: 进程级解剖（抓现行）

「谁 exec 插件」的最终答案——完整进程树:

```
kubelet ──CRI gRPC──> containerd（守护进程）
                        │ ① CRI 插件（containerd 进程内的代码）:
                        │    创建 netns（/var/run/netns/<uuid> 是 containerd 建的!）
                        │    加载 conflist（/etc/cni/net.d 按字典序取第一个）
                        │ ② CNI 库 fork+exec 插件二进制
                        ▼
                     flannel 插件进程（短命，containerd 的子进程）
                        │ ③ 读 /run/flannel/subnet.env（flannel daemon 预先写好的）
                        │ ④ delegate: 自己再 fork+exec 下游插件
                        ▼
                     bridge 插件进程 ──exec──> host-local（IPAM）
                        │    Result JSON 逐级回传: host-local → bridge → flannel
                        ▼                    → stdout → containerd 解析存档
                     containerd 这才启动 shim，在「已配好的」netns 里建 pause
                        —— shim 全程零网络操作
```

实测方法（k8s1）——手工 Pod 创建期间高频采样 containerd 的子进程:

```bash
CDPID=$(pgrep -x containerd)
while true; do
  ps -eo ppid,comm --no-headers \
    | awk -v p=$CDPID '$1==p && $2 ~ /flannel|bridge|portmap/ {print $2}'
done
# 另一终端触发: bash demo-manual-pod.sh
```

结果: 抓到 `flannel`（PPID=874=containerd），时间与 containerd 日志的 CNI
动作同秒; **bridge/portmap 没抓到**——delegate 机制下它们是 flannel 插件的
子进程而非 containerd 的（这个「没抓到」本身就是 delegate 的证据）。

**顺序的毫秒级铁证**（journal 精确时间戳，两个样本一致）——
「CNI 先、shim 后」不是推断是实测:

| 时刻 | 事件（8a9dfbff，kubelet 建） | 时刻 | 事件（aaf6c734，手工建） |
|------|------------------------------|------|--------------------------|
| 21.097 | RunPodSandbox 开始 | 46.848 | RunPodSandbox 开始 |
| 21.118 | CNI 配置加载 | 46.877 | CNI 配置加载 |
| | flannel/bridge 插件 fork+exec… | | 插件执行… |
| **21.142** | **connecting to shim 8a9dfbff（sandbox shim）** | **46.902** | **CNI Result 输出的同一毫秒，连接 shim** |
| 21.249 | RunPodSandbox 完成 | 46.950 | RunPodSandbox 完成 |

即: **建 netns → CNI ADD（网络配好）→ 这才连接 sandbox 的 shim（pause 进
已配好的 netns）→ RunPodSandbox 返回**。CNI Result 与 shim 连接发生在同一
毫秒——衔接零间隙。附注: hostNetwork Pod（kube-proxy/flannel）跳过 CNI，
日志里只有 shim 连接没有 cniVersion 行——两个 flannel 疑点的最终解释。

关键事实五条:

1. **执行者与顺序**: ADD 发生在 containerd 进程内、且**先于 shim 启动**
   （毫秒级时间线见上）——完整顺序:
   ① containerd 建 netns → ② CNI fork 插件（配 veth/IP）→ ③ 连接/启动 shim
   → ④ shim fork runc → ⑤ runc clone 出 pause，孩子出生在已配好的 netns 里

2. **所有工具都站在 host 世界**——常见误解修正「runc 在 pod 名字空间运行」:
   CNI 插件、shim、runc 全程都在 **host namespace** 里跑。它们操作目标
   namespace 的方式是伸手不是搬家:
   - CNI 插件: 通过 `ip -n <ns>` 用 fd 操作 netns（自己不进去）
   - runc: clone(CLONE_NEWNET|…, netns_fd) 让**孩子**出生在目标 namespace
     ——出生地由 clone 决定，不是 runc 搬进去的; runc 干完即退，从没进过
     容器世界（shim 同理，README-cri 3.3 实测过 ns inode 与宿主 init 相同）
   - 真正「住在」pod namespace 里的只有被创建出来的进程（pause + 业务容器）

   统一心智模型: **整条链上的工具（插件/shim/runc）全站在 host 世界，
   靠 fd/clone/setns 伸手操作; 住在 pod namespace 里的只有它们的孩子**。

3. **runc 到场时网络已完全就绪**——「准备好了什么」的精确分类:

   | namespace | 谁准备 | runc 调用时的状态 |
   |-----------|--------|------------------|
   | **net** | containerd 建 + CNI 配 | **完全就绪**: eth0（改名/UP）、IP、默认路由、lo; 宿主侧对端挂 cni0 + FDB/iptables |
   | pid/ipc/uts | runc 的 clone flags | 出生时新建（无需预配） |
   | mount | rootfs 由 containerd 先组好 | runc pivot_root 进入 |
   | cgroup | containerd 定路径、runc 写入 | 创建时落位 |

   证据: 手工 Pod `crictl runp` 一返回 inspectp 就有 IP——此刻 pause 还没跑
   （CNI Result 与 shim 连接同一毫秒，pause 更晚）; config.json 里只有指向
   现成 netns 的 fd，runc 对网络零操作。

   一句话: **runc 是最后一位到场的人**——网络世界早已建好配好、图纸
   （config.json）已画好，它只是 clone 出进程住进去。所以分工本质是:
   containerd + CNI 是「建设者」（世界在 runc 之前就绪），runc 是「接生员」
   （孩子出生，世界现成）——GPU 注入的 CDI 路选在 containerd 写图纸时
   做手脚而不是 runc 时，正因为图纸定稿后 runc 只照图施工。

4. **两个 flannel 别混淆**: 调用链里的是**插件二进制**（短命，每次 ADD 临时起）;
   flannel **daemon**（kube-flannel Pod，常驻）不在调用链里——它只维护
   subnet.env 和路由，插件读它的产出
5. **delegate 是进程树的分叉**: flannel 把 merge 好的配置以同样方式
   （stdin+env）喂给下游——CNI 的链式委托在进程树上就是一层层 fork

[⬆ 返回目录](#目录)

## 2. 实验 A: 观测 flannel 的产物

（demo-cni.sh 的 A 段，k8s1 实测）:

- **配置目录** `/etc/cni/net.d/10-flannel.conflist`: name=kube-flannel、
  plugins=[flannel, portmap]、delegate 配置（isDefaultGateway、hairpinMode）
- **插件二进制目录** `/opt/cni/bin/`: flannel/bridge/host-local/portmap/
  loopback/…（标准的 containernetworking 插件全家桶）
- **flannel 已建的网络对象**: cni0（10.244.1.1/24，IRB/SVI，见
  `../concepts/flannel.md` 第 2 节）、flannel.1（VTEP）、cni0 的 FDB 条目
  （MAC 学习表）

[⬆ 返回目录](#目录)

## 3. 实验 B: mycni——手写最小插件

**设计**（约 90 行 bash，`mycni` 文件）: bridge（br-mycni，10.250.0.1/24）
+ veth 对 + 顺序 IP 发号（host-local 的极简版，无回收账本）+ 默认路由;
支持规范的四条命令，ADD 的核心六步全部带注释。

**实测**（k8s1，`demo-cni.sh` 驱动）:

```
B3 VERSION（运行时装载握手）: {"cniVersion":"1.0.0","supportedVersions":[...]}
B4 ADD(cid-a) → CNI Result JSON:
   { "ips": [{"address":"10.250.0.2/24","gateway":"10.250.0.1"}], ... }
   ↑ 运行时拿这串填 Pod IP
B4 ADD(cid-b) → 10.250.0.3/24
B5 CHECK(cid-a) → {"cniVersion":"1.0.0","valid":true}   ← kubelet 健康检查的应答
```

[⬆ 返回目录](#目录)

## 4. 实验 C: 网络对象观测（实测结果）

| 观测 | 结果 | 验证 |
|------|------|------|
| C1 容器内视角 | `eth0@if25 UP 10.250.0.2/24`; 路由 `default via 10.250.0.1` | ADD ④⑤ 的产物 |
| C2 网桥视角 | `br-mycni UP 10.250.0.1/24`; FDB 19 条（MAC 学习中） | ADD ①② 的产物; mycni 版的 cni0 |
| C3 连通性 | a→b ping 0% loss（RTT 0.05-0.1ms） | 同桥 L2 交换（flannel.md 第 3 节的最小复刻） |
| C4 tcpdump 桥上 | ICMP echo request/reply 成对可见（10.250.0.2↔10.250.0.3） | 抓包亲眼看交换 |
| C5 DEL(cid-b) | b 的 eth0 随 veth 对消失; a→b 不通 | DEL 幂等删除; **删宿主端=整对消失**（veth 语义） |

[⬆ 返回目录](#目录)

## 5. 踩坑档案（真实世界级 gotcha）

**`ip -n` 只认名字，不认路径**（Ubuntu 24.04 的 iproute2 6.1.0 实测）:

```
CNI 规范的 CNI_NETNS 是绝对路径: /var/run/netns/cni-a

ip link set $vpeer netns /var/run/netns/cni-a   ✓ 成功（直接 open 路径）
ip -n /var/run/netns/cni-a link set ...         ✗ "Cannot open network namespace"
                                                 （把整个路径当名字拼到
                                                  /var/run/netns/ 下找!）
```

症状极具迷惑性: 同一脚本里「移动接口成功、随后操作全部失败」——接口进了
netns 却没改名没配 IP，容器里是 DOWN 状态的原始接口。修复: `ns=${netns##*/}`。
任何真写 CNI 插件的人都会踩（flannel/bridge 官方插件内部也做了同样的处理）。

[⬆ 返回目录](#目录)

## 6. mycni 与 flannel 的对照

| | mycni（本实验） | flannel（生产在用） |
|---|---|---|
| 本质 | bridge+veth+发号 的最底层一步 | 同样的底层 + 整套集群网络 |
| 跨节点 | ✗（只有本桥） | VXLAN 隧道缝 VTEP（flannel.md 第 4 节） |
| IPAM | 顺序发号（无账本） | host-local 插件（etcd 子网租约，每节点 /24） |
| 网络对象 | br-mycni | cni0 + flannel.1 + 路由表 + 邻居表 |
| 调用链 | 单插件 | conflist 链: flannel → delegate bridge/portmap |
| 谁调它 | 本实验: 人（call_cni 函数） | containerd 的 CRI 插件（同一约定，自动发生） |

一句话: **mycni 是 flannel 大厦的一块砖的独立复刻**——写出它并跑通三个观测，
就理解了 flannel 在每个节点上做的最核心的事; flannel 额外的部分（VXLAN/子网
管理/路由分发）是「把 N 个节点的 mycni 串成一张网」，原理在 `../concepts/flannel.md`。

[⬆ 返回目录](#目录)
