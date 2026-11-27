
# K8S集群搭建

> 本文档记录在 DO 上从零搭建 K8s 学习集群（1 cp + 1 worker + 2 GPU）并部署 vLLM 应用端到端的全过程。
> 实验部分见 `basic2.md`; 原理文档见 `concepts/`（flannel / gpu-injection / oci-spec / dra-vs-device-plugin / qwen-config）。可复现资产在 `deploy/`: `node-setup.sh` / `gpu-node-setup.sh` / `gpu-plugin-deploy.sh` / `kubeadm-init.yaml` / `kubeadm-join.yaml` / `nfs-pv.yaml` / `nfs-pvc.yaml` / `nvidia-device-plugin.yaml` / `qwen-h100.yaml` / `qwen-h200.yaml` / `qwen-h200-dra.yaml`。

## 目录

- [1. 部署虚拟机](#1-部署虚拟机)
- [2. 安装 NFS 客户端并挂载共享存储](#2-安装-nfs-客户端并挂载共享存储)
- [3. K8S集群搭建](#3-k8s集群搭建)
  - [3.1 节点基础环境](#31-节点基础环境4-台) / [3.2 控制面初始化](#32-控制面初始化k8s0) / [3.3 部署 CNI Flannel](#33-部署-cni--flannelvxlan)
  - [3.4 Worker 加入](#34-worker-加入k8s1) / [3.5 GPU worker + 设备插件](#35-gpu-worker-加入--设备插件h100x1--h200x1)
  - [3.6 集群 NFS 存储](#36-集群-nfs-存储nfs-pvyaml--nfs-pvcyaml) / [3.7 集群验证](#37-集群验证) / [3.8 运维工具](#38-运维工具可选) / [3.9 Dashboard](#39-k8s-dashboard公网访问)
- [4. 应用部署](#4-应用部署)
  - [4.1 Qwen3-8B on H100](#41-qwen3-8b-on-vllm--h100-节点qwen-h100yaml) / [4.2 Qwen3-8B on H200](#42-qwen3-8b-on-vllm--h200-节点qwen-h200yaml)

---

## 1. 部署虚拟机

[⬆ 返回目录](#目录)

**目标拓扑**: 1 control-plane + 1 worker + 2 GPU worker，共 4 台，全部在 DO nyc2 的同一 VPC 内:

```
rs-nyc2-k8s0 (control-plane, 4C/8G)      ┐
rs-nyc2-k8s1 (worker,         4C/8G)    ├─ VPC 10.100.0.0/20，节点间走私网 eth1
rs-nyc2-k8s2-h100x1 (GPU worker, H100)  │
rs-nyc2-k8s3-h200x1 (GPU worker, H200)  ┘
```

**设计考虑**:

- CPU 节点只留 2 台: kubeadm 控制面 + 1 个普通 worker，足够承载系统组件和普通测试负载，K8s 组件本身不需要更多
- GPU 节点放 2 台不同型号（H100 / H200）: 一台做 3.5 的 device plugin baseline，两台一起验证 `gpu-model` 标签的异构调度，并为 basic2.md 5.4 CDI/DRA 实验提供素材
- 节点命名带 GPU 型号（`-h100x1` / `-h200x1`）: 从名字即可读出硬件，与 3.5 的 `gpu-model` 标签一一对应
- GPU 机型用 DO「NVIDIA AI/ML Ready Image」（镜像 252254616）: 自带宿主机驱动与 CUDA，省掉驱动安装这一步（容器内驱动注入是 3.5 的内容）

### 1.1 创建命令

方式一: doctl（推荐，`doctl auth` 已配好）:

```bash
# 2 台 CPU 节点（镜像 255376831 = Ubuntu 24.04 x64）
doctl compute droplet create rs-nyc2-k8s0 rs-nyc2-k8s1 \
  --region nyc2 --size s-4vcpu-8gb-amd --image 255376831 \
  --vpc-uuid 9e47a3ea-b74e-48cd-94a5-cb505cbc90b5 \
  --ssh-keys 55531023 --tag-names rs-test --wait

# GPU 节点（镜像 252254616 = DO NVIDIA AI/ML Ready Image，自带 NVIDIA 驱动/CUDA）
doctl compute droplet create rs-nyc2-k8s2-h100x1 \
  --region nyc2 --size gpu-h100x1-80gb --image 252254616 \
  --vpc-uuid 9e47a3ea-b74e-48cd-94a5-cb505cbc90b5 \
  --ssh-keys 55531023 --tag-names rs-test --wait

doctl compute droplet create rs-nyc2-k8s3-h200x1 \
  --region nyc2 --size gpu-h200x1-141gb --image 252254616 \
  --vpc-uuid 9e47a3ea-b74e-48cd-94a5-cb505cbc90b5 \
  --ssh-keys 55531023 --tag-names rs-test --wait
```

方式二: 原生 API（需要 `DIGITALOCEAN_ACCESS_TOKEN` 环境变量）:

```bash
create() {   # 用法: create <name> <region> <size> <image-id>
  curl -sS -X POST "https://api.digitalocean.com/v2/droplets" \
    -H "Authorization: Bearer ${DIGITALOCEAN_ACCESS_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"$1\",\"region\":\"$2\",\"size\":\"$3\",\"image\":$4,
         \"vpc_uuid\":\"9e47a3ea-b74e-48cd-94a5-cb505cbc90b5\",
         \"ssh_keys\":[55531023],\"tags\":[\"rs-test\"]}"
}
create rs-nyc2-k8s0 nyc2 s-4vcpu-8gb-amd 255376831
create rs-nyc2-k8s1 nyc2 s-4vcpu-8gb-amd 255376831
create rs-nyc2-k8s2-h100x1 nyc2 gpu-h100x1-80gb 252254616
create rs-nyc2-k8s3-h200x1 nyc2 gpu-h200x1-141gb 252254616

doctl compute droplet list | grep rs-nyc2-k8s
```

通用参数说明:

- `--vpc-uuid 9e47a3ea-…`: 4 台同在 nyc2 的 VPC，节点间走私网（eth1）
- `--ssh-keys 55531023`: root 可用对应私钥直接登录
- `--tag-names rs-test`: 统一打标签，方便 `doctl compute droplet list --tag-name rs-test`
- 创建后把 droplet 加入防火墙 `rs-access-from-home`，实际命令见 1.2

> ⚠️ **DO 云防火墙对 VPC 流量同样生效**——入站规则里没有 UDP 时，节点之间的 UDP 也会被 DROP。装完 K8s 后（3.3 Flannel）需要补一条规则放行 VPC 内的 VXLAN:

```bash
doctl compute firewall add-rules 73e99329-4666-444a-a630-6bdf5fef292a \
  --inbound-rules "protocol:udp,ports:8472,address:10.0.0.0/8"
```

### 1.2 实际创建结果（2026-11-25）

创建命令里 `--wait` 会阻塞到 droplet active，但 SSH 通常还需再等 1~2 分钟（cloud-init 初始化）。

加入防火墙（`rs-access-from-home`，入站放行 VPC 内网与指定来源 IP 的 TCP/ICMP; 出站全开，不影响节点拉镜像。实际规则以 `doctl compute firewall list` 为准）:

```bash
doctl compute firewall list

doctl compute firewall add-droplets 73e99329-4666-444a-a630-6bdf5fef292a \
  --droplet-ids 623162411,623162410,623162484,623162689
```

> 若需从 Internet 访问 NodePort / Dashboard，可另建防火墙开放 30000-32767 段并挂到 4 台（DO 多防火墙取并集，SSH 等其余端口仍受 `rs-access-from-home` 限制）。默认不开放。

| 节点 | 角色 | Droplet ID | 公网 IP | VPC 内网 IP |
|------|------|-----------|---------|------------|
| rs-nyc2-k8s0 | control-plane | 623162411 | 162.243.253.74 | 10.100.0.22 |
| rs-nyc2-k8s1 | worker | 623162410 | 162.243.72.247 | 10.100.0.23 |
| rs-nyc2-k8s2-h100x1 | worker (GPU) | 623162484 | 192.241.185.136 | 10.100.0.24 |
| rs-nyc2-k8s3-h200x1 | worker (GPU) | 623162689 | 162.243.194.42 | 10.100.0.25 |

SSH 登录: `ssh root@<公网IP>`（防火墙 `rs-access-from-home` 放行本地出口 IP，NodePort 公网访问需另开防火墙，见上方说明）

各节点硬件 / 系统实测（2026-11-25）:

| 项目 | k8s0 / k8s1（一致） | k8s2-h100x1 | k8s3-h200x1 |
|------|--------------------|------------|-------------|
| CPU | 4 vCPU（DO-Premium-AMD） | 20 vCPU | 24 vCPU |
| 内存 | 7.8 GiB | 235 GiB | 235 GiB |
| 磁盘 | 160 GB（virtio vda） | 720 GB | 720 GB |
| GPU | — | H100 80GB HBM3（81559 MiB） | H200（143771 MiB） |
| 驱动 / CUDA | — | 580.196.07 / 13.1 | 580.196.07 / 13.1 |
| OS | Ubuntu 24.04.5 LTS (x86_64) | 同左 | 同左 |
| 内核 | 6.8.0-149-generic | 6.8.0-147-generic | 6.8.0-147-generic |
| 虚拟化 | KVM | KVM | KVM |
| swap | 0 条 | 0 条 | 0 条 |

> 内核小版本 `-149` 与 `-147` 的差异对 K8s 无影响，仅记录。

GPU 节点后续用途: K8s GPU worker（device plugin baseline + basic2.md 5.4 CDI/DRA 实验，两种型号正好验证 `gpu-model` 标签的异构调度）。

### 1.3 私网互通检测（eth1）

每台 droplet 两个网卡: `eth0` = 公网（默认路由走这里），`eth1` = VPC 私网。K8s 节点间通信（apiserver 6443、etcd 2379、Flannel VXLAN 8472、kubelet 10250）全部规划走 eth1 私网——不产生公网流量费，也不暴露在公网上。这条路径必须在装 K8s 之前验证，否则 VXLAN 会悄悄走公网。

| 节点 | eth1 (VPC) |
|------|------------|
| rs-nyc2-k8s0 | 10.100.0.22/20 |
| rs-nyc2-k8s1 | 10.100.0.23/20 |
| rs-nyc2-k8s2-h100x1 | 10.100.0.24/20 |
| rs-nyc2-k8s3-h200x1 | 10.100.0.25/20 |

检测方法（每台 ping 其余三台，强制走 eth1）:

```bash
ping -c 2 -W 2 -I eth1 <对端私网IP>
```

实测（2026-11-25）全部 12 个方向 0% packet loss:

```
k8s0 → k8s1 / h100 / h200   0% loss ✓
k8s1 → k8s0 / h100 / h200   0% loss ✓
h100 → k8s0 / k8s1 / h200   0% loss ✓
h200 → k8s0 / k8s1 / h100   0% loss ✓
```

后续 kubeadm 有两处必须使用 eth1/VPC 地址（DO 环境强制，原因见 3.2 的 node-ip 说明）:

- `--apiserver-advertise-address` → 10.100.0.22
- kubelet node-ip → 各节点 eth1 地址，经 kubeadm config `nodeRegistration` 注入（不设则 Flannel VXLAN 打对端公网 IP，被防火墙 DROP）

### 1.4 常用工具安装（4 台）

```bash
apt-get install -y tree net-tools
```

- `tree`: 目录结构可视化，后续查看 CNI/CSI 的配置文件树用
- `net-tools`: 经典网络工具集（`ifconfig` / `netstat` / `route`），排查 CNI 网络时直观；新工具（`ip` / `ss`）在 iproute2 中已自带

四台实测（2026-11-25）: tree v2.1.1 ✓，net-tools 2.10 ✓

## 2. 安装 NFS 客户端并挂载共享存储

[⬆ 返回目录](#目录)

每台节点（含 GPU 节点）安装 `nfs-common` 并挂载 NFS 共享（服务端为 VPC 内 `10.100.0.12` 的 DO Volume NFS 导出，500G）:

```bash
# 1. 安装 NFS 客户端库
apt-get update && apt-get install -y nfs-common

# 2. 创建挂载点
mkdir -p /root/k8s

# 3. 挂载（nconnect=8 建立多条 TCP 连接提升吞吐，session mount 重启后不保留）
mount -t nfs -o nconnect=8 10.100.0.12:/35310957/d0effffa-7098-4ee2-a498-80810845ea0a /root/k8s

# 4. 写入 fstab 持久化（重启自动挂载）
echo "10.100.0.12:/35310957/d0effffa-7098-4ee2-a498-80810845ea0a /root/k8s nfs _netdev,nofail,x-systemd.automount,x-systemd.idle-timeout=600,nconnect=8,vers=4.1 0 0" >> /etc/fstab
mount -a
```

fstab 参数说明:

- `_netdev`: 等网络就绪后再挂载（NFS 必需）
- `nofail`: NFS 不可达时不阻塞开机
- `x-systemd.automount` + `idle-timeout=600`: 按需挂载，10 分钟无访问自动卸载
- `vers=4.1`: NFS 协议版本

四台实测（2026-11-25）:

| 节点 | nfs-common | 挂载点 | fstab 持久化 | 共享可见性 |
|------|-----------|--------|--------------|-----------|
| rs-nyc2-k8s0 | ✓ | /root/k8s (500G) | ✓ 1 条 | 写入测试文件 ✓ |
| rs-nyc2-k8s1 | ✓ | /root/k8s (500G) | ✓ 1 条 | 读到 k8s0 写的文件 ✓ |
| rs-nyc2-k8s2-h100x1 | ✓ | /root/k8s (500G) | ✓ 1 条 | 读到 k8s0 写的文件 ✓ |
| rs-nyc2-k8s3-h200x1 | ✓ | /root/k8s (500G) | ✓ 1 条 | 读到 k8s0 写的文件 ✓ |

> 复用提示: 写 fstab 前先 `grep` 防重（重跑脚本不会堆重复行），挂载统一 `mount -a` 生效。

这个共享存储后面的用途: K8s 集群的共享 PV（CSI 实验素材）。

## 3. K8S集群搭建

[⬆ 返回目录](#目录)

> 目标: 在 4 台节点（1 control-plane + 1 worker + 2 GPU worker）上用 kubeadm 建立 K8s v1.36 集群，containerd 运行时，节点间通信走 VPC 私网。脚本: `deploy/node-setup.sh` / `deploy/gpu-node-setup.sh`（GPU 宿主机） / `deploy/gpu-plugin-deploy.sh`（集群层） / `deploy/nvidia-device-plugin.yaml`。

### 3.0 总体规划

| 项 | 决策 | 理由 |
|----|------|------|
| 部署方式 | kubeadm | 裸装能看清每个组件，学习目的最优 |
| K8s 版本 | v1.36（pkgs.k8s.io apt 源） | 1.34 已 EOL；1.36 支持到 2027-06，且与 DO 托管集群版本对齐 |
| 运行时 | containerd（CRI） | 官方默认链路 kubelet → CRI → containerd → runc |
| 控制面 | k8s0 单节点（无 HA） | 学习环境，etcd 单副本够用 |
| apiserver 地址 | `--apiserver-advertise-address=10.100.0.22`（k8s0 eth1） | 节点间流量走 VPC 私网，不出公网 |
| Pod CIDR | `10.244.0.0/16` | Flannel 默认；与 VPC 10.100.0.0/20 无重叠 |
| Service CIDR | `10.96.0.0/12`（默认） | ⚠️ 见下方「已知隐患」——与 VPC 网段重叠，仅因 Service 数量少未触发；新集群应改用 `10.96.0.0/16` |
| CNI | Flannel（VXLAN） | 代码量小、可读性最好，学习曲线最平；后续可换 Calico/Cilium 对比 |
| GPU 调度 | NVIDIA device plugin（baseline）→ basic2.md 5.4 DRA | device plugin 验证链路; CDI 学习用 DRA driver 展开 |
| kubeconfig | k8s0 本地 `~/.kube/config`，NFS `/root/k8s/` 存备份 | 凭据不长期暴露在共享存储 |

> **⚠️ 已知隐患: Service CIDR `10.96.0.0/12` 与 VPC `10.100.0.0/20` 重叠（本集群实测未触发，后续部署/借鉴务必避开）**
>
> `10.96.0.0/12` 覆盖 **10.96.0.0 – 10.111.255.255**，DO VPC 网段 `10.100.0.0/20`（4 个节点的 eth1 所在）正好落在其中。apiserver 在 Service CIDR 内随机分配 ClusterIP，一旦某次分配落在 `10.100.0.0/20` 内，ClusterIP 就与节点 VPC IP 冲突，kube-proxy 的 DNAT 规则会截走本应发往节点私网的流量，表现为**间歇性、难排查的跨节点不通**。当前集群没触发只是因为 Service 数量少（撞上概率约 0.4%/次分配），属于潜伏炸弹。
>
> **新集群正确做法**: Service CIDR 改为 `10.96.0.0/16`（或任何避开 VPC 的段），在 `kubeadm-init.yaml` 的 `networking.serviceSubnet` 一次写对——它和 Pod CIDR 一样是 init 时定死、事后改要重建的参数。规划任意 CIDR 前先列出**全部**已占用网段（VPC、Pod、Service、Node 各层）做一次区间包含性检查，而不是只比 Pod CIDR——本集群当初就是漏了这一层检查。

实施顺序（每小节一步，出问题可回退）:

```
3.1 节点基础环境（4 台）  →  3.2 控制面初始化（k8s0）
      →  3.3 部署 CNI（Flannel）  →  3.4 worker 加入（k8s1）
      →  3.5 GPU worker 加入 ×2（h100x1 / h200x1）+ 设备插件  →  3.6 集群验证
```

### 3.1 节点基础环境（4 台）

执行 `deploy/node-setup.sh`（幂等，可重复执行），内容:

1. **内核模块** `/etc/modules-load.d/k8s.conf`: `overlay`（containerd 快照层）、`br_netfilter`（让网桥流量过 iptables——kube-proxy iptables 模式下 Service DNAT/conntrack 在同节点 Pod 互访时依赖它，CNI NetworkPolicy 同样依赖。反例: Cilium 用 eBPF 替代 kube-proxy 后 Service 不走 iptables，此模块即非必需），modprobe 立即生效
2. **sysctl** `/etc/sysctl.d/k8s.conf`: `bridge-nf-call-iptables=1`、`bridge-nf-call-ip6tables=1`、`ip_forward=1`，`sysctl --system` 生效。两项关键缺省都是 0: ip_forward 缺省 0 = 内核不转发「不是发给自己的包」（主机只当终端不当路由器，而 K8s 节点的跨节点 Pod 互访、Service 转发到远端 Pod、Pod 出公网全依赖转发）; bridge-nf-call-iptables 缺省 0 = 网桥流量不过 iptables
3. **关闭 swap**: `swapoff -a` + 清 fstab（当前镜像 swap 本来就是 0，此步为保险）
4. **containerd**: `containerd config default > /etc/containerd/config.toml`，唯一修改 `SystemdCgroup = true`（kubelet 要求 cgroup 由 systemd 管理），重启并 enable
5. **kubeadm/kubelet/kubectl**: pkgs.k8s.io `v1.36` 源，安装后 `apt-mark hold` 锁版本

执行方式（4 台并行）:

```bash
for ip in 162.243.253.74 162.243.72.247 192.241.185.136 162.243.194.42; do
  scp deploy/node-setup.sh root@$ip:/root/
  ssh root@$ip 'bash /root/node-setup.sh' &
done; wait
```

验收: 每台输出 `BASE-SETUP-DONE`，`containerd` active，`kubeadm version` 为 1.36.x，kubelet `inactive`（正常，等 join 后激活）。

**实施结果（2026-11-25 实测，4 台并行执行）**:

| 项目 | k8s0 / k8s1 / h100x1 / h200x1（一致） |
|------|----------------------------------------|
| containerd | 2.2.1，active |
| kubeadm / kubelet / kubectl | v1.36.6，已 apt-mark hold |
| 内核模块 | overlay、br_netfilter 均已加载 |
| kubelet 服务 | inactive（待 3.2 init / 3.4-3.5 join 激活） |

**脚本分工矩阵**——3.1 刻意四台一致（kubelet 对节点的要求不因 GPU 与否而不同），差异化是之后逐层叠加:

| 脚本 / 操作 | k8s0 (cp) | k8s1 (worker) | h100x1 / h200x1 (GPU) |
|------------|-----------|---------------|------------------------|
| `node-setup.sh`（本节，基础环境） | ✓ | ✓ | ✓ |
| kubeadm init / join | init | join | join |
| node-ip = eth1（经 kubeadm config 注册时写入） | ✓ 10.100.0.22 | ✓ 10.100.0.23 | ✓ 0.24 / 0.25 |
| `gpu-node-setup.sh`（GPU 宿主机配置，见 3.5） | — | — | ✓ |
| `gpu-plugin-deploy.sh`（RuntimeClass+DS，见 3.5） | ✓ | — | — |

重建任何节点的拉平路径: CPU 节点 = node-setup.sh + join; GPU 节点 = node-setup.sh + gpu-node-setup.sh + join; 控制面 = node-setup.sh + init。

### 3.2 控制面初始化（k8s0）

用声明式配置 `deploy/kubeadm-init.yaml`（已实机 `--dry-run` 验证）:

```yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: 10.100.0.22   # eth1 VPC 私网
  bindPort: 6443
nodeRegistration:
  kubeletExtraArgs:
  - name: node-ip
    value: 10.100.0.22            # ← 从源头写对，无需事后修正
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: v1.36.6
networking:
  podSubnet: 10.244.0.0/16        # 必须与 Flannel 一致
  serviceSubnet: 10.96.0.0/12
apiServer:
  certSANs:
  - 162.243.253.74                # k8s0 公网 IP 进证书 SAN，本地可直连 kubectl
```

```bash
kubeadm init --config kubeadm-init.yaml
```

配置要点:

- `advertiseAddress` 用 eth1 私网 IP: kubelet/其它组件连 apiserver 走 VPC
- `nodeRegistration.kubeletExtraArgs.node-ip`: kubelet 的 Node IP 从注册那一刻就是 eth1——见下方"为什么必须"
- `certSANs`（k8s0 公网 IP）: 本地电脑可经公网直连 apiserver 用 kubectl

**certSANs 是什么**: apiserver 是 HTTPS 服务端，客户端 TLS 握手时验证证书的
SAN（Subject Alternative Name）列表——「我要连的地址在不在证书的名单里」。
kubeadm 默认只写集群内部的名字:

```
DNS: kubernetes(.default/.svc/...), rs-nyc2-k8s0
IP:  10.96.0.1（apiserver 的 ClusterIP）, 10.100.0.22（advertise）
     ← 公网 IP 天然不在
```

所以任何外部地址（公网 IP / 负载均衡 VIP / 域名）都必须靠 certSANs 补进证书;
不配的话，本地直连报 `x509: certificate is valid for 10.96.0.1, 10.100.0.22,
not 162.243.253.74`。且证书是 init 时一次性生成，init 后想加就要重新生成
（`rm` apiserver.crt/.key → `kubeadm init phase certs apiserver --config` →
删 apiserver Pod 重启）——这就是写进 config 一次做对的原因。

**⚠️ v1beta4 字段名是 `certSANs`**: 写成 `extraSANs` 会因严格解码被静默忽略
（仅 warning），证书里不会有公网 IP，等本地 kubectl 连不上才暴露——本集群实测踩过。

> **⚠️ DO 环境: node-ip 必须指定为 eth1（VPC）地址，否则集群跨节点不通。**
>
> **为什么**（DO 环境的特点）:
> 1. DO droplet 双网卡: eth0 = 公网（默认路由所在），eth1 = VPC 私网。kubelet 默认按默认路由选 Node IP → 会上报 **eth0 公网 IP** 为 Internal-IP
> 2. Flannel VXLAN 隧道的对端地址取自 Internal-IP → 跨节点 Pod 流量会打**对端的公网 IP**
> 3. 我们的防火墙 `rs-access-from-home` 入站只放行 VPC 内网（10.0.0.0/8）和家里出口 IP——**节点公网 IP 之间互相访问直接被 DROP**
> 4. 结果: VXLAN 建不起来，Pod 跨节点不通——3.3 装完 Flannel 也只是"看起来 Ready"
>
> 所以在这个环境里，eth1/VPC 不是"更优"，而是**唯一能工作的选择**（1.3 的互通检测就是为了它）。kubeadm 的 `--node-ip` 不是命令行 flag（join 直接传会报 `unknown flag`），配置文件 `nodeRegistration` 是唯一正确的注入点——这也是本节用 `--config` 而不是命令行参数的原因。

初始化后:

```bash
mkdir -p /root/.kube
cp -i /etc/kubernetes/admin.conf /root/.kube/config
chmod 600 /root/.kube/config
cp /etc/kubernetes/admin.conf /root/k8s/admin.conf.bak   # NFS 备份（chmod 600）
```

验证 node-ip（应在 init 后立刻就正确，无需修正）:

```bash
kubectl get nodes -o wide   # INTERNAL-IP 应为 10.100.0.22（eth1），而不是 162.243.253.74（eth0）
```

记录 `kubeadm init` 输出的 join token 与 caCertHash，填入 3.4 的 `deploy/kubeadm-join.yaml`。若丢失，可用 `kubeadm token create --print-join-command` 重新生成。

**实施结果（2026-11-25 实测）**:

- `kubeadm init --config` 成功，v1.36.6；apiserver 端点 10.100.0.22:6443
- **INTERNAL-IP 在 init 后即为 10.100.0.22（eth1）——config 注入生效，全程无需 node-ip 修正**
- kubeconfig `/root/.kube/config`（600）+ NFS 备份 `/root/k8s/admin.conf.bak` ✓
- join 端点输出正确（10.100.0.22:6443），token/caCertHash 已记录进 kubeadm-join.yaml
- 节点 `NotReady` 为预期（未装 CNI，3.3 解决）；etcd/apiserver/scheduler/controller-manager 启动中

### 3.3 部署 CNI —— Flannel（VXLAN）

**前置**: 防火墙已放行 VPC 内 UDP 8472（VXLAN 端口，见 1.2）。

**部署**: 在 k8s0 执行——下载官方 manifest（想钉版本改 URL 里的 tag）、注入 `--iface=eth1`（DO 双网卡适配，原因见下方要点 1）、apply:

```bash
curl -sL https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml \
  | sed 's|^        - --ip-masq|        - --iface=eth1\n        - --ip-masq|' \
  | kubectl apply -f -
```

此时仅控制面，节点 NotReady 是预期的（没有 CNI 时 kubelet 无法配置 Pod 网络）。

**DO 环境的两个要点**（上面的命令与前置规则已覆盖，重建集群时须保持）:

1. **`--iface=eth1`**: flannel 不指定网卡时用默认路由接口，DO 上是 eth0（公网）——VTEP 会选公网地址，VXLAN 全部被防火墙丢弃。kubelet 的 node-ip 配置管不到这里，flannel 的网卡选择独立于 kubelet
2. **UDP 8472 入站放行**: DO 云防火墙对 VPC 流量同样生效，缺这条 VXLAN 同样不通

三层验证（都不能省）:

```bash
kubectl -n kube-flannel get pods -o wide      # 1. DaemonSet 每节点一个 Pod，Running
kubectl get node <节点> -o jsonpath='{.metadata.annotations.flannel\.alpha\.coreos\.com/public-ip}'
                                              # 2. 应为 10.100.0.x（eth1）
kubectl run net-test --image=busybox --rm -it --restart=Never -- ping -c2 <对端节点上的Pod IP>
                                              # 3. 数据面实测——Ready ≠ 跨节点通
```

**实施结果（2026-11-25 实测）**: 部署命令执行后，4 节点 flannel Pod 全 Running、`public-ip` 注解全为 10.100.0.x（eth1）、跨节点 Pod ping 0% loss（RTT 1.4~7.2ms）。

原理（学习要点）: 每个 Pod sandbox 创建时（CRI RunPodSandbox，containerd 2.x 自己调 CNI——实测见 basic2.md 5.1），`/opt/cni/bin/flannel` 插件从本节点网卡的 `10.244.x.0/24` 子网内取 IP，创建 veth 对，一端在容器 netns、一端在 cni0 网桥，节点间封装 VXLAN 隧道。

### 3.4 Worker 加入（k8s1）

在 k8s1 上填好 `deploy/kubeadm-join.yaml`（token/caCertHash 来自 3.2，`node-ip: 10.100.0.23`）后 join——node-ip 在配置里写对，join 后即正确，无需修正:

```bash
kubeadm join --config kubeadm-join.yaml
```

验证: `kubectl get nodes -o wide`，k8s1 变 `Ready` 且 INTERNAL-IP = 10.100.0.23；`kubectl -n kube-flannel get pods -o wide` 可看到 flannel Pod 分布到新节点。

**实施结果（2026-11-25 实测）**: k8s1 用 `kubeadm-join.yaml` join 成功，**INTERNAL-IP 从 join 即为 10.100.0.23（eth1），无修正**；flannel DaemonSet 自动在新节点起 Pod，两节点 Ready、flannel Pod 全 Running。

### 3.5 GPU worker 加入 + 设备插件（h100x1 / h200x1）

两个 GPU 节点步骤完全相同，仅标签值不同（`gpu-model`）。

1. 各自执行 3.1 基础环境，再用 `kubeadm-join.yaml` join（node-ip 分别填 10.100.0.24 / 10.100.0.25，见 3.4 方式）
2. 各自执行 `deploy/gpu-node-setup.sh`（装 NVIDIA Container Toolkit + 注册 nvidia runtime，容器内驱动注入的前提——AI/ML 镜像只有宿主机驱动）

   脚本在本地仓库 `deploy/` 目录，节点上没有，用 **scp 落地 + ssh 执行**（与 node-setup.sh 同模式，节点留副本可重跑）:

```bash
# 从本地执行（替换 <节点公网IP> 依次为 h100x1 / h200x1）:
scp -q deploy/gpu-node-setup.sh root@<节点公网IP>:/root/
ssh root@<节点公网IP> 'bash /root/gpu-node-setup.sh'
```

   完成标志: 输出 `GPU-NODE-DONE: <主机名> — nvidia runtime registered`
3. 打标签 + 污点（**改在 k8s0 上执行 kubectl**，分层设计，兼容将来 AMD/NVIDIA、1 卡/8 卡异构节点）:

```bash
# 厂商层: NVIDIA 官方组件（device plugin / DRA driver）按此约定识别节点
kubectl label node rs-nyc2-k8s2-h100x1 nvidia.com/gpu.present=true
kubectl label node rs-nyc2-k8s3-h200x1 nvidia.com/gpu.present=true

# 通用层: 跨厂商统一命名，给负载的 nodeSelector/亲和性用
kubectl label node rs-nyc2-k8s2-h100x1 gpu-vendor=nvidia gpu-count=1 gpu-model=h100
kubectl label node rs-nyc2-k8s3-h200x1 gpu-vendor=nvidia gpu-count=1 gpu-model=h200

# 污点: key 与厂商无关（value 区分），所有 GPU 节点 toleration 写法统一
kubectl taint node rs-nyc2-k8s2-h100x1 gpu=nvidia:NoSchedule
kubectl taint node rs-nyc2-k8s3-h200x1 gpu=nvidia:NoSchedule
```

| 层 | 谁消费 | 例子 |
|----|--------|------|
| `nvidia.com/gpu.present` | NVIDIA device plugin / DRA driver DaemonSet | 官方约定，别改 |
| `gpu-vendor` / `gpu-count` / `gpu-model` | 负载 nodeSelector/亲和性 | 只上 H200: `gpu-model=h200`; 双型号异构调度全靠这层 |
| taint `gpu=<vendor>` | Pod toleration | 一段 toleration 适用所有 GPU 节点; "任意 GPU 节点"可写 `operator: Exists` |
| `resources.limits: nvidia.com/gpu: N` | 调度器 | 真正的每 Pod 卡数分配，与上面两层正交 |

4. 在 k8s0 执行 `deploy/gpu-plugin-deploy.sh`（部署 `nvidia-device-plugin.yaml` = RuntimeClass + 改造过的 device plugin DaemonSet）。同样 scp 落地后执行:

```bash
scp -q deploy/gpu-plugin-deploy.sh deploy/nvidia-device-plugin.yaml root@162.243.253.74:/root/
ssh root@162.243.253.74 'bash /root/gpu-plugin-deploy.sh'   # 会自动找同目录的 nvidia-device-plugin.yaml
```
5. 验证: 两个 GPU 节点 `Capacity` 都出现 `nvidia.com/gpu: 1`

**实施结果（2026-11-25 实测，三个坑零复现）**:

- h100x1 / h200x1 用 `kubeadm-join.yaml` join 成功（并行），**node-ip 从 join 即正确**（10.100.0.24 / 0.25）
- `gpu-node-setup.sh` 两台并行执行成功（`GPU-NODE-DONE` ×2，nvidia runtime 注册）
- 标签/taint 打齐（gpu-model=h100 / h200）
- `gpu-plugin-deploy.sh` 一次成功: **device plugin Pod 两台同时 Running、`nvidia.com/gpu: 1` 双双注册**——脚本内置的三个解法（nodeSelector/tolerations/runtimeClassName）全部生效，上一批集群踩的坑零复现
- 至此 4 节点全部 Ready，flannel 全覆盖

> **已知的三个坑（上一批集群实测踩过，脚本已内置解法）**:
> 1. v1.36 的 DaemonSet 控制器对 Pod 未 tolerate 的 NoSchedule taint 不计数（DESIRED=0）——`nvidia-device-plugin.yaml` 的 DS 模板已带 `gpu`/`gpu-vendor`/`gpu-count` 的 tolerations
> 2. device plugin 镜像不含驱动库（NVML ERROR_LIBRARY_NOT_FOUND）——必须先在 GPU 节点跑 `gpu-node-setup.sh` 装 toolkit
> 3. 默认 runtime 是 runc 不注入——用 RuntimeClass `nvidia`（不设 default runtime，普通 Pod 零影响），DS 模板已带 `runtimeClassName: nvidia`
>
> 另: containerd 2.2 默认 `enable_cdi = true`、`cdi_spec_dirs = [/etc/cdi, /var/run/cdi]`，basic2.md 5.4 CDI 实验无需改运行时配置。

GPU 任务模板（指定型号 + tolerate + 资源请求三层）:

```yaml
nodeSelector:
  gpu-vendor: nvidia
  gpu-model: h200          # 挑型号时用，不挑可删
tolerations:
- key: gpu
  operator: Equal
  value: nvidia
  effect: NoSchedule
resources:
  limits:
    nvidia.com/gpu: 1
```

> 说明: device plugin 是老机制（Extended Resource 计数分配），GPU 注入容器靠 NVIDIA Container Toolkit 运行时钩子，**不经 CDI**。这里仅作 baseline——验证驱动/运行时/CUDA 链路可用。CDI 的学习在 basic2.md 5.4 用 NVIDIA DRA driver（DRA 分配 → CDI spec → CRI 注入）展开。

### 3.6 集群 NFS 存储（nfs-pv.yaml + nfs-pvc.yaml）

第 2 章在每个**节点**上挂了 NFS（`/root/k8s`），这一步把同一份 NFS 提供给 **Pod** 用: PV/PVC 静态绑定（`storageClassName: ""`，指名绑定不走动态供给——CSI 动态供给是 basic2.md 5.3 的实验内容）。

```bash
kubectl apply -f deploy/nfs-pv.yaml -f deploy/nfs-pvc.yaml
kubectl get pv,pvc        # 两者都应为 Bound
```

**实施结果（2026-11-25 实测）**: `nfs-models-pv` 与 `nfs-models-pvc` 均为 `Bound`（500G / RWX / Retain），manifest 已备份到 NFS `/root/k8s/manifests/`。

要点:

- `accessModes: ReadWriteMany`: NFS 的多 Pod/多节点共享挂载，模型缓存、数据集场景正需要
- PV 的 `mountOptions`（nconnect=8, vers=4.1）与第 2 章节点侧挂载参数一致
- 谁用: `deploy/qwen-h100.yaml` 的 `nfs-models-pvc`（模型权重 + HF 缓存跨节点复用）

### 3.7 集群验证

```bash
kubectl get nodes -o wide              # 4 台 Ready，INTERNAL-IP 全为 10.100.0.x
kubectl get pods -A                    # 系统组件全 Running
kubectl run test --image=busybox --rm -it --restart=Never -- ping -c3 <另一节点Flannel IP>
kubectl describe node rs-nyc2-k8s2-h100x1 | grep nvidia   # nvidia.com/gpu: 1
kubectl describe node rs-nyc2-k8s3-h200x1 | grep nvidia
```

验收标准: 4 节点 Ready；测试 Pod 跨节点互通（证明 CRI+CNI 链路通）；两个型号的 GPU 资源均可见。

**实施结果（2026-11-25 实测）**:

- 4 节点 Ready，INTERNAL-IP 全为 10.100.0.x（eth1）；系统组件（etcd/apiserver/scheduler/cm、CoreDNS×2、kube-proxy×4、flannel×4、device plugin×2）全 Running
- 跨节点实测: k8s1 上的 busybox Pod ping h100 节点上 device plugin Pod（10.244.4.2）——0% loss，RTT 1.4~7.6ms
- 双 GPU `nvidia.com/gpu: 1` 均可见（3.5 已验证）
- 排障中暴露并修复了两个问题，已固化到 3.3 的"两件必做的事"（flannel `--iface=eth1` + 防火墙 UDP 8472），详见 3.3 实测补充

### 3.8 运维工具（可选）

- `cri-tools`（k8s apt 源的包名，**不是** kubernetes-crictl）: CRI 客户端 crictl，直接查容器/sandbox/镜像，学习 CRI 的主力工具
- `crictl ps` / `crictl pods` 与 `ctr` / `kubectl get pods` 的对照是理解三层抽象（CRI/容器/编排）的最好练习

### 3.9 K8s Dashboard（公网访问）

> **背景**: 官方 Dashboard 项目已于 2026-01 归档（`kubernetes-retired/dashboard`），最后版本 v7.14.0，不再有安全更新；官方建议新装用 Headlamp。学习环境按 v7.14 部署。v7 只提供 Helm chart（无 manifest），架构带 Kong 网关，共 5 个 Pod: api / auth / web / kong / metrics-scraper。

**在本地电脑部署**（需要 helm + 指向本集群的 kubeconfig; 见下方"本地 kubectl"）:

```bash
export KUBECONFIG=~/.kube/k8s-learning/config   # 本集群的 kubeconfig（见下方说明）

# 归档后的 helm repo（原 kubernetes.github.io/dashboard 已 404）
helm repo add kubernetes-dashboard https://kubernetes-retired.github.io/dashboard/
helm repo update kubernetes-dashboard

helm upgrade --install kubernetes-dashboard kubernetes-dashboard/kubernetes-dashboard \
  --create-namespace --namespace kubernetes-dashboard
```

chart v7.14 的 service values 键不生效，NodePort 用 patch 实现:

```bash
kubectl -n kubernetes-dashboard patch svc kubernetes-dashboard-kong-proxy \
  -p '{"spec":{"type":"NodePort","ports":[{"port":443,"nodePort":32443}]}}'
```

生成登录 token:

```bash
kubectl create serviceaccount dashboard-admin -n kubernetes-dashboard
kubectl create clusterrolebinding dashboard-admin --clusterrole=cluster-admin --serviceaccount=kubernetes-dashboard:dashboard-admin

# 90 天 token（--duration 控制有效期，bound token 形式、不落地 Secret）
kubectl create token dashboard-admin -n kubernetes-dashboard --duration=2160h > dashboard-token.txt
chmod 600 dashboard-token.txt
```

token 过期后重新生成同一条命令即可。原理: `kubectl create token` 签发的是 bound token（JWT），`--duration` 写进 `exp` 声明、由 apiserver 在线校验；老式 Secret 型 SA token 永不过期、只能手动删除——按需选型。

> 当前有效的 90 天 token 存于 `dashboard-token.txt`（仓库根，已在 .gitignore）（2027-02-23 过期）。⚠️ 这是 cluster-admin 凭据，若仓库纳入 git 须先加 `.gitignore` 排除。

访问: `https://162.243.253.74:32443`（任一节点公网 IP 均可——家出口 IP 被 `rs-access-from-home` 防火墙放行全部 TCP 端口。浏览器证书告警需手动接受，Dashboard 用自签证书）

**本地 kubectl/helm 的 kubeconfig**（本机默认 kubeconfig 指向别的集群，务必隔离）:

```bash
mkdir -p ~/.kube/k8s-learning
scp root@162.243.253.74:/etc/kubernetes/admin.conf ~/.kube/k8s-learning/config
chmod 600 ~/.kube/k8s-learning/config
sed -i 's|https://10.100.0.22:6443|https://162.243.253.74:6443|' ~/.kube/k8s-learning/config   # server 换公网 SAN 地址
export KUBECONFIG=~/.kube/k8s-learning/config
kubectl get nodes                                                        # 验证: 应看到本集群 4 节点
```

说明:
- 浏览器 → Dashboard 走公网 NodePort; Dashboard Pod → apiserver 走集群内网，**纯 token 登录不需要** apiserver 公网可达
- 本地 kubectl/helm 直连 apiserver 才需要 3.2 的 certSANs（v1beta4 字段名是 `certSANs`，见 3.2 说明）
- **教训: 本机有多个集群的 kubeconfig 时，helm/kubectl 一定先确认 current-context**——本次误装到别的集群后才发现（已回滚）

**实施结果（2026-11-25 实测）**: helm 部署 v7.14.0 成功（5 Pod 全 Running 于 k8s1），kong-proxy patch 为 NodePort 32443，从家访问 `https://162.243.253.74:32443` HTTP 200。

## 4. 应用部署

[⬆ 返回目录](#目录)

### 4.1 Qwen3-8B on vLLM —— H100 节点（qwen-h100.yaml）

用 `deploy/qwen-h100.yaml` 部署（按 3.5 的 `gpu-model=h100` 标签只落 H100 节点）:

```bash
export KUBECONFIG=~/.kube/k8s-learning/config
kubectl apply -f deploy/qwen-h100.yaml
kubectl get pods -l app=qwen3-8b-h100 -o wide   # 应 Running 在 rs-nyc2-k8s2-h100x1
```

链路: NFS PVC（3.6）挂到 /models，`HF_HOME=/models/hf` → 首次启动 vLLM 自动把 Qwen3-8B（约 16GB）下载到 NFS → 之后任何节点复用缓存; GPU 经 `runtimeClassName: nvidia` 注入; NodePort 30800 从家直接访问。

验证:

```bash
curl http://162.243.253.74:30800/v1/models          # 应列出 Qwen/Qwen3-8B
curl http://162.243.253.74:30800/v1/chat/completions -H "Content-Type: application/json" \
  -d '{"model":"Qwen/Qwen3-8B","messages":[{"role":"user","content":"hi"}],"max_tokens":50}'
```

**实施结果（2026-11-25 实测）**:

- Pod 落位正确: `qwen3-8b-h100-0` Running 于 rs-nyc2-k8s2-h100x1（10.244.4.3），gpu-model 选择器生效
- 模型 16GB 下载至 NFS `/root/k8s/hf`（DO 带宽下很快完成）
- `GET /v1/models` 返回 Qwen/Qwen3-8B（max_model_len 40960）; `POST /chat/completions` 推理正常（Qwen3 思考模式）

### 4.2 Qwen3-8B on vLLM —— H200 节点（qwen-h200.yaml）

`qwen-h200.yaml` 与 h100 版仅 2 处不同: `gpu-model: h200`、NodePort 30810。部署时机: **h100 版模型下载完成后**再 apply（避免两个 Pod 同时冷启动竞争下载同一份模型到 NFS; h200 起来后直接复用 NFS 缓存，秒级就绪）。

```bash
kubectl apply -f deploy/qwen-h200.yaml
kubectl get pods -l app=qwen3-8b-h200 -o wide   # 应 Running 在 rs-nyc2-k8s3-h200x1
curl http://162.243.253.74:30810/v1/models
```

**实施结果（2026-11-25 实测）**: Pod 落位 rs-nyc2-k8s3-h200x1（gpu-model=h200 选择器生效），复用 NFS 模型缓存快速就绪; `30810/v1/models` 与 `/chat/completions` 均正常。**双 GPU 端点齐活**:

| 端点 | NodePort | 节点 | GPU |
|------|----------|------|-----|
| qwen3-8b-h100 | 30800 | rs-nyc2-k8s2-h100x1 | H100 80G |
| qwen3-8b-h200 | 30810 | rs-nyc2-k8s3-h200x1 | H200 141G |
