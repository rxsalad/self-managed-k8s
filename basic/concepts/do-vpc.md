# DO VPC —— 平台模型与特点

> 配套文档: `../basic3.md` 第 10 章（native routing 方案与全部实测的来源）、`cilium.md`（本平台之上的 Cilium 数据面）。
> 本文是 DO VPC 平台知识的独立参考——回答: 它到底是一台什么设备; subnet/路由/源校验怎么协作; 自建 K8s 集群的用户需要知道什么。

## 目录

- [1. 根本模型: 数据库驱动的受控交换网络](#1-根本模型-数据库驱动的受控交换网络)
- [2. subnet: 三重角色与成员模型](#2-subnet-三重角色与成员模型)
- [3. 路由: VPC-scoped 与 subnet STATIC](#3-路由-vpc-scoped-与-subnet-static)
- [4. 源校验（anti-spoofing）与 ARP 行为](#4-源校验anti-spoofing与-arp-行为)
- [5. 转发 Pod 流量的成立条件](#5-转发-pod-流量的成立条件)
- [6. DOKS 与 DIY: 两种粒度与时机边界](#6-doks-与-diy-两种粒度与时机边界)
- [7. 其它特点速览](#7-其它特点速览)
- [8. 本账户 as-built](#8-本账户-as-built)
- [9. 官方文档清单](#9-官方文档清单)

---

## 1. 根本模型: 数据库驱动的受控交换网络

**DO VPC 只转发「数据库登记过的网段」的流量**——它不是会泛洪未知目的的哑交换机，
而是一台按自身 IP 数据库工作的受控 L2/L3 混合体:

```
fabric 数据库的登记来源:
  ① 子网本身——每建一个子网，DO 自动生成一条 VPC-scoped 路由（子网网段 → 该子网）
     → 子网成员之间天然互通（基础连通的来源）
  ② STATIC 路由——用户登记「任意网段 → 某个 target」
     → 登记【子网之外网段】的唯一途径

数据库之外的命运:
  目的未登记 → 不转发（ARP 也不解析——连地址解析这一步都不做）
  源未登记   → 丢弃（anti-spoofing，见第 4 节）
```

droplet 内核里配的任何东西（`ip route`、`ip addr add` 从属地址）对 fabric **不可见**——
只有 DO 的数据库说了算。这是自建 K8s 集群所有网络方案的根本约束面。

内部实现（DO 博客透露的部分）: VPC 内部租户隔离本身就靠 VXLAN——每 VPC 一个隧道，
OvS（Open vSwitch）按 tunnel ID + MAC 转发。**DO 用 VXLAN 做隔离，与我们在其上用
VXLAN/tunnel 模式组网是两层互不相干的封装**。

## 2. subnet: 三重角色与成员模型

VPC subnet（2024-10 VPC 重构引入，public preview、API-only）同时是三样东西:

1. **资源的成员归属单位**——资源创建时选定 subnet、从中拿 IP，**创建后不可换**
   （"You cannot move a resource to a different subnet after you create it"，
   members 端点只读）
2. **CIDR 的声明容器**——RFC1918、/16~/28、同 team 内互不重叠
3. **fabric 路由的挂载锚点**——STATIC 路由挂在 subnet 上（API 路径含 subnet_id），
   这是 DO 第一次有「路由表」，虽然它长在 subnet 里面

**成员类型与硬件模型**:

- 成员类型: `droplet` / `kubernetes` / `loadbalancer` / `nfs_share` 等——NFS 服务器就是
  `nfs_share` 成员（有 VPC 内网 IP 但不属于任何 droplet）
- **droplet 单网卡单子网**: "Resources do not currently support multiple private network
  interfaces"——一块 eth1、一个子网、一个 IP，不能多网卡（对比 AWS 的多 ENI 模型）。
  这是 Pod 不可能「直接进子网拿 IP」的硬件根源，也是 DOKS/DIY 都要靠路由登记的原因

## 3. 路由: VPC-scoped 与 subnet STATIC

**两层结构——子网的生效路由 = 两层之和**:

| 层 | 谁维护 | 内容 | API 可见处 |
|----|--------|------|-----------|
| VPC-scoped | DO（只读） | 每子网自动一条（基础连通）+ DO 产品（DOKS 等）创建的托管路由 | `GET /v2/vpcs/{id}/routes` |
| subnet STATIC | 用户（可增删改） | 「任意网段 → target」的登记 | `GET /v2/vpcs/{id}/subnets/{sid}/routes` |

注意两个端点的列表**不互通**——subnet 端点只返回自有的（文档说含传播层，实测没有，
排障时两个都要查）。其它要点:

- **STATIC 路由二合一**: 一条路由写入数据库，同时声明「投递」（目的在该网段 →
  送到 target 的 MAC，无需 ARP）和「源合法」（target 发出的、源在该网段 → 过源校验）
- **单 target 硬约束**: "routes currently support only one target"——决定了路由数下限
  （按 /16 拆还是按 /24 拆，见第 6 节）
- target 类型: `do:droplet:<数字ID>`（注意不是 UUID，用 UUID 会 422）、
  `do:vpc_subnet:<uuid>`（NAT gateway 等）
- 官方设计用例是「把一段流量引到一台机器」（防火墙/VPN 网关，文档示例
  `0.0.0.0/0 → droplet`）——K8s Pod 路由只是用法变体

## 4. 源校验（anti-spoofing）与 ARP 行为

**源校验**: 源网段未登记在该 droplet 名下的包，出得了网卡、fabric 直接丢弃。
DO 官方文档不承认这个行为（机制未文档化）; 唯一书面佐证是 strongSwan 云平台参考:
"On DigitalOcean the source check cannot be disabled"。解除途径只有一个——
STATIC 路由登记（第 3 节的「源合法」半边）。授权**按网段**: 登记一个 /24，
该 droplet 即可用网段内任意 IP 作源——这正是 Pod 动态分配 IP 却不需要逐 IP 登记的原因。

**ARP 行为**: 只解析数据库登记过的 IP——droplet 内部 `ip addr add` 的从属地址，
对端 ARP 请求在 fabric 里直接蒸发（不是泛洪后无人应答，是根本不泛洪）。

**两者的精确作用边界（重要）**: STATIC 路由只作用于 **IP 转发路径**（目的在子网网段外、
经网关路由的流量）; 目的落在子网网段**内**时，客户端内核走 ARP 直连路径（不经网关），
路由帮不上——**同网段的「合法」地址反而是死路**。推论见第 5 节条件 ②。

## 5. 转发 Pod 流量的成立条件

自建 K8s 集群的 Pod IP 要在 VPC fabric 里可达，四条件缺一不可（全部实测归纳）:

| # | 条件 | 原因 |
|---|------|------|
| ① | **Pod CIDR 被预注路由覆盖（= 落在 RFC1918 三段之一）** | 这是「droplet 侧零配置」的**假设前提**: cloud-init 预注的引导路由只有 `10/8`、`172.16/12`、`192.168/16` 三条——覆盖面恰等于 RFC1918。Pod CIDR 若在三段之外（反例: CGNAT `100.64.0.0/10`——部分发行版的默认 Pod CIDR），流量按 default 走公网 eth0，**根本进不了 fabric**，且要每台手工补引导路由——零配置假设破灭。另注意这是经验重合不是设计保证（预注路由内容 DO 未承诺稳定） |
| ② | **Pod CIDR ∩ VPC 子网网段 = ∅** | 同网段目的走 ARP 路径、路由无效（第 4 节）——最隐蔽的条件 |
| ③ | 每个持 Pod 的 droplet 有覆盖其 Pod 网段的 STATIC 路由 | 投递 + 源合法化; 粒度须与 IPAM 的节点分网段对齐 |
| ④ | 云防火墙放行相应协议 | 云防火墙对 VPC 流量同样生效; 漏放 UDP 的症状是「跨节点 UDP 静默消失」（DNS 超时、无报错），TCP/ICMP 正常——极具迷惑性 |

另注意 **ClusterIP 不需要任何登记**——它在节点数据面（BPF/iptables）就被 DNAT 成
Pod IP，从不上 wire（详见 `cilium.md` 第 1 章「两套地址、两层治理」）。

## 6. DOKS 与 DIY: 两种粒度与时机边界

VPC-scoped 托管路由可读（GET /vpcs/{id}/routes）——DOKS 的实现暴露了 DO 自己用的
是另一种粒度:

| | DOKS（托管） | DIY（本仓库集群） |
|---|--------------|-------------|
| 路由数 | O(集群)——pod /16 每集群一条 | O(节点)——pod /24 每节点一条 |
| 目标 | `do:vpc_subnet:…`（节点所在 L2 域） | `do:droplet:…`（具体机器） |
| 持有者定位 | 节点 proxy ARP 代答 | 路由自带目标 MAC，无需 ARP |
| 管理方 | DO operator 自动同步 | 手工/脚本 |

**托管与 DIY 的边界不是能力而是时机**: 子网成员资格创建时锁定，且 Pod CIDR
（如 10.244.0.0/16）是 DO 全区域保留网段、注册不成 subnet——「DOKS 的子网-target
模式」对 DIY 双重不可达。DOKS 能用最优形态，是因为**创建集群那一刻同时规划了
网段、子网、路由三件事**; DIY 的资源已经「出生」在默认子网里，只能走
droplet-target 路由这条不重建资源的路。

## 7. 其它特点速览

| 特点 | 内容 | 对我们的影响 |
|------|------|-------------|
| 端到端 L2 | droplet 间 ARP/MAC 直达，路由表无 gateway 概念 | 同网段互通零配置 |
| 双网卡 | eth0 公网 + eth1 VPC; eth0 上还有个 10.x 锚点 IP | 多地址网卡会干扰软件的"自动选 IP"（Cilium 的 `nodePort.addresses` 坑，`basic3.md` 8.4） |
| 内置 DNS resolver | 每子网一个 `resolver_ip`（本 VPC 为 10.100.15.254） | droplet 的 resolv.conf 指向它 |
| MTU | 1500，无 jumbo frames | 隧道模式下有效 MTU 1450（VXLAN 开销 50 字节） |
| 保留网段 | 每区域保留 10.244.0.0/16、10.245.0.0/16、10.246.0.0/24、10.229.0.0/16 等 | Pod CIDR 若撞上保留段，不能注册成 subnet（但可作 STATIC 路由的目的——我们的用法） |
| VPC 边界 | 单 region、VPC 间用 peering; 流量不计公网带宽费 | 跨 region 组网需公网或 peering |
| 资源上限 | 每 VPC 最多 10,000 个资源 | 学习集群远够 |
| **云防火墙对 VPC 生效** | 入站规则同样约束 VPC 内 droplet 间流量 | 第 5 节条件 ④——最容易漏的一条 |

## 8. 本账户 as-built

```
VPC:          9e47a3ea-b74e-48cd-94a5-cb505cbc90b5（default-nyc2，10.100.0.0/20，nyc2）
默认子网:     ada0745f-330f-4939-8cae-dd8a8e5fb953（11 成员: droplet×7 + kubernetes×3 + nfs_share×1）
STATIC 路由:  10.244.0.0/24→droplet 623817991 / 10.244.1.0/24→623817990 / 10.244.2.0/24→623818778
云防火墙:     73e99329-4666-444a-a630-6bdf5fef292a（入站: icmp/tcp 全放自 VPC，
              udp 全放自 VPC【native 化后追加】+ 家出口 IP 的 tcp/icmp）
管理脚本:     deploy/cilium-native-routes.sh（路由的幂等创建/清理）
```

## 9. 官方文档清单

- How to Manage Routes（public preview how-to）: https://docs.digitalocean.com/products/networking/vpc/how-to/manage-subnet-routes/
- How to Manage VPC Subnets: https://docs.digitalocean.com/products/networking/vpc/how-to/manage-subnets/
- VPC Limits: https://docs.digitalocean.com/products/networking/vpc/details/limits/
- VPC Subnets API（6 端点）: https://docs.digitalocean.com/reference/api/reference/vpc-subnets-public-preview/
- VPC Routes API: https://docs.digitalocean.com/reference/api/reference/vpc-routes-public-preview/
- VPC: Behind the Scenes（内部实现——OvS/VXLAN）: https://www.digitalocean.com/blog/vpc-virtual-private-cloud-behind-the-scenes
- VPC-native clusters（DOKS GA 公告）: https://www.digitalocean.com/blog/vpc-native-clusters
- strongSwan Cloud Platforms（源校验的外部佐证）: https://docs.strongswan.org/docs/latest/howtos/cloudPlatforms.html

---

一句话总结:

> **DO VPC = 一台「只认自己数据库」的受控交换机——子网定成员、路由定去向、
> 数据库外的目的与源一律不认; 用户唯一能往数据库写条目的途径是 subnet STATIC 路由，
> 而自建 K8s 的整条 native routing 方案，就是围绕这一个入口构建的。**
