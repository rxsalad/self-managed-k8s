#!/bin/bash
# =============================================================================
# K8s 节点基础环境初始化脚本
#
# 用途: 在每台 K8s 节点（control-plane / worker 通用）上安装并配置:
#   1. 内核模块 (overlay, br_netfilter)
#   2. sysctl 网络参数
#   3. 关闭 swap
#   4. containerd 容器运行时（K8s 的 CRI 实现）
#   5. kubeadm / kubelet / kubectl
#
# 幂等: 可重复执行，重复执行无副作用。
# 执行后 kubelet 处于 inactive 是正常的，等 kubeadm init/join 激活。
# 详细说明见 basic/basic.md「节点基础环境」一节。
#
# 输出约定（脚本里大量出现的 >/dev/null）:
#   只丢弃命令的标准输出（stdout，apt/systemctl 的进度噪音），stderr 不动——
#   即「成功时闭嘴，失败时照样喊」。与 apt 的 -qq 分工: -qq 是 apt 自己的
#   安静开关但压不到底，>/dev/null 在 shell 层把漏出的兜住。两层叠加后，
#   脚本只剩有信息量的输出（如 BASE-SETUP-DONE）。适用判断: 该命令成功时的
#   stdout 无需阅读、报错全在 stderr——apt 安装属于此类; kubeadm init 这类
#   关键输出绝不能加。若连错误也要丢须写 >/dev/null 2>&1（本脚本不这么干）。
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# 1. 内核模块
#    overlay:        containerd 用 overlayfs 做镜像快照层
#    br_netfilter:   让网桥（cni0）流量经过 iptables——kube-proxy iptables 模式下
#                     Service 的 DNAT/conntrack 在同节点 Pod 互访时依赖它，
#                     CNI 的 NetworkPolicy 也依赖它（配合第 2 步 sysctl）
#                     反例: Cilium（eBPF）替代 kube-proxy 后 Service 不走 iptables，
#                     此模块即非必需——「K8s 需要 br_netfilter」严格说是「iptables 数据面的 K8s 需要」
#    /etc/modules-load.d/ 下的文件由 systemd 开机自动加载；modprobe 立即生效
# -----------------------------------------------------------------------------
cat > /etc/modules-load.d/k8s.conf <<EOF
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

# -----------------------------------------------------------------------------
# 2. sysctl 网络参数（两个关键项缺省都是 0，即「最保守」）
#    bridge-nf-call-iptables/ip6tables: 网桥流量交给 iptables 处理（依赖第 1 步的
#                     br_netfilter; 缺省 0 = 网桥流量不过 iptables，Service DNAT/
#                     conntrack 在同节点 Pod 互访时会错，NetworkPolicy 也失效）
#    ip_forward:     缺省 0 = 内核不转发「不是发给自己的包」，主机只当终端不当
#                     路由器。K8s 节点必须当路由器——跨节点 Pod 互访（cni0→flannel.1
#                     →eth1）、Service DNAT 后转发到远端 Pod、Pod 经 SNAT 出公网，
#                     三处都依赖转发。设 1 只给「可以转发」的资格，实际放行哪些
#                     转发还由 iptables FORWARD 链规则决定（kube-proxy/Flannel 插）
#    sysctl --system 重新加载全部配置目录使其生效
# -----------------------------------------------------------------------------
cat > /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null

# -----------------------------------------------------------------------------
# 3. 关闭 swap（两半: 立即关 + 永久关）
#    swapoff -a:          立即关闭所有 swap（重启失效，所以还要改 fstab）
#    sed -i.bak ...fstab: 删除 fstab 里的 swap 行 → 重启不再启用（-i.bak 先备份）
#    为什么关: kubelet 默认 fail-swap-on——K8s 的 request/limit 资源模型要求内存
#    可用量真实可信，swap 会让 OOM/性能/limit 语义全部不可预测
#    本集群实况: DO 镜像无 swap，此步为保险性幂等
# -----------------------------------------------------------------------------
swapoff -a
sed -i.bak '/swap/d' /etc/fstab

# -----------------------------------------------------------------------------
# 4. containerd —— K8s 的容器运行时（CRI 服务端）
#
# 做什么: 安装 containerd，生成官方默认配置，唯一修改 SystemdCgroup = true，
#         然后重启并 enable。
#
# 为什么改这一行——驱动对齐问题:
#   kubelet 只支持 systemd 驱动管理 cgroup。若 containerd 保持默认的 cgroupfs
#   驱动，集群里就有两个写入者各自改 cgroup 树: 统计口径对不上、驱逐决策失真，
#   典型症状是 Pod 起不来。SystemdCgroup=true 把 containerd 对齐到 systemd 驱动，
#   kubelet 和 containerd 从此操作同一棵树、由同一个管家维护。
#
# 澄清一个易混淆点——它不做资源限制:
#   CPU/内存的限制由内核 cgroup 子系统执行，与这一行无关。SystemdCgroup=true
#   决定的只是「谁管理 cgroup 层级」，不是「限制多严」。
#
# 术语区分（三个词经常被混用）:
#   cgroup     = 内核的资源控制机制（cpu/memory/pids 等 controller）
#   cgroupfs   = /sys/fs/cgroup 虚拟文件系统，访问 cgroup 的唯一接口——
#                两种驱动最终都写它
#   「驱动」之别 = 谁当管家: cgroupfs 驱动 = runtime 直接 mkdir/裸写文件;
#                systemd 驱动 = 经 systemd API 统一建管（单元生命周期绑定、
#                集中记账，systemd-cgtop 可见）。K8s 要求后者，只因 kubelet
#                自己也按 systemd 语义给 Pod 建 slice、读统计做驱逐。
#
# 本机现状——cgroup v2:
#   Ubuntu 24.04 默认 v2（验证: stat -f /sys/fs/cgroup 输出 cgroup2fs）。
#   v2 是统一单树、controller 按需启用；设备访问不再有 devices controller，
#   改由 runtime 给容器 cgroup 挂 eBPF 规则放行——第 5 章 CDI 实验中
#   「容器如何拿到 /dev/nvidia0」与此相关。
# -----------------------------------------------------------------------------
apt-get update -qq
apt-get install -y -qq containerd apt-transport-https ca-certificates curl gpg >/dev/null
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd >/dev/null

# -----------------------------------------------------------------------------
# 5. kubeadm / kubelet / kubectl
#
# 做什么: 用官方 pkgs.k8s.io apt 源（非 Ubuntu 自带仓库，版本较新且可控）
#         安装三件套，然后 apt-mark hold 锁版本。
#
# 为什么锁版本:
#   K8s 要求 kubelet / kubeadm / 控制面组件严格同版本（升级须逐节点受控滚动）。
#   Ubuntu 默认开启 unattended-upgrades，不锁的话哪天一次自动升级就把 kubelet
#   悄悄升上去、与 apiserver 及其它节点失配——集群悄悄坏掉且极难排查。
#   hold 把升级决定权从「系统自动行为」收回到「人的显式操作」。
#
#   源与 hold 各防一层: 上面的 v1.36 源已杜绝跨 minor 跳跃（1.37 在另一个源
#   URL 里，本机未配置）; hold 防的是 minor 内补丁（1.36.6 → 1.36.7）的自动
#   漂移——补丁升级虽官方支持，但无人值守下四台节点各自随机升级会造成版本
#   不一致、破坏排障前提（文档实测均基于 v1.36.6）。源管大版本，hold 管小补丁。
#
#   hold 的效果: apt upgrade 跳过这些包（提示 kept back）。
#   查看:   apt-mark showhold
#   想升级: apt-mark unhold → 按版本号 install → 重新 hold
# -----------------------------------------------------------------------------
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.36/deb/Release.key | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.36/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
apt-get update -qq
apt-get install -y -qq kubelet kubeadm kubectl >/dev/null
apt-mark hold kubelet kubeadm kubectl >/dev/null

echo "BASE-SETUP-DONE: $(hostname) containerd=$(containerd --version | awk '{print $3}') kubeadm=$(kubeadm version -o short)"
