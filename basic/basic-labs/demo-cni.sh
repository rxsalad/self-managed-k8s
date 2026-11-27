#!/bin/bash
# =============================================================================
# CNI 实验驱动脚本（对应 cni-README.md）
#
# 实验 A: 观测 containerd 调 CNI 的现场（手工 Pod + flannel 的产物）
# 实验 B: 手写插件 mycni 的 standalone 调用（完全复刻 containerd CNI 库的行为）
# 实验 C: 网络对象观测（veth/网桥/FDB/ping/tcpdump）
#
# 在哪跑: 任一 worker 节点（本实验在 k8s1 实测）
# 前提:   /opt/cni/bin 存在（flannel 已装好 CNI 二进制）
# 幂等:   开头清理旧 netns/网桥
# =============================================================================
set -euo pipefail

BR=br-mycni
N1=cni-a; N2=cni-b

cleanup() {
  for ns in $N1 $N2; do ip netns del $ns 2>/dev/null || true; done
  ip link del $BR 2>/dev/null || true
  rm -f /var/lib/mycni/next /var/log/mycni.log
}
cleanup

echo "════════ 实验 A: containerd 调 CNI 的现场（flannel 的产物） ════════"
echo
echo "--- A1. CNI 配置目录（containerd RunPodSandbox 时读这里）:"
ls /etc/cni/net.d/ && head -22 /etc/cni/net.d/10-flannel.conflist
echo
echo "--- A2. CNI 插件二进制目录（配置里 type=flannel 对应这个文件）:"
ls /opt/cni/bin/
echo
echo "--- A3. flannel 已建的网络对象（对照 2 号实验将建的）:"
ip -br addr show cni0; ip -br addr show flannel.1
echo "   cni0 的 FDB 条目数: $(bridge fdb show br cni0 2>/dev/null | wc -l)"

echo
echo "════════ 实验 B: 手写插件 mycni——standalone 调用（模拟 containerd CNI 库） ════════"
echo
# 安装插件到标准位置
install -m 755 /tmp/mycni /opt/cni/bin/mycni 2>/dev/null || cp /tmp/mycni /opt/cni/bin/mycni
echo "--- B1. 插件已安装: $(ls -la /opt/cni/bin/mycni | awk '{print $1, $NF}')"
echo
# 写一份 conflist（与 flannel 的同构——containerd 读的就是这种文件）
cat > /tmp/mycni.conflist <<'EOF'
{
  "name": "mycni",
  "cniVersion": "1.0.0",
  "plugins": [ { "type": "mycni" } ]
}
EOF
echo "--- B2. 配置文件（conflist 同构）:"; cat /tmp/mycni.conflist

# 两个测试 netns（等价 Pod sandbox 的 netns）
ip netns add $N1
ip netns add $N2

call_cni() {  # $1=cmd $2=containerid $3=netns
  echo "{\"name\":\"mycni\",\"cniVersion\":\"1.0.0\",\"type\":\"mycni\"}" \
  | CNI_COMMAND=$1 CNI_CONTAINERID=$2 CNI_NETNS=/var/run/netns/$3 CNI_IFNAME=eth0 \
    CNI_PATH=/opt/cni/bin /opt/cni/bin/mycni
}

echo
echo "--- B3. VERSION 调用（containerd 装载时的握手）:"
call_cni VERSION cid-version none | head -1

echo
echo "--- B4. ADD 调用（真实环境: containerd 在 RunPodSandbox 里做这一步）:"
echo "    \$ echo <config> | CNI_COMMAND=ADD CNI_NETNS=... /opt/cni/bin/mycni"
call_cni ADD cid-a $N1 > /tmp/result-a.json
echo "    ADD(cid-a) 的 CNI Result（stdout——运行时拿它填 Pod IP!）:"
cat /tmp/result-a.json
echo
call_cni ADD cid-b $N2 > /tmp/result-b.json
echo "    ADD(cid-b) 的 Result IP: $(python3 -c 'import json; print(json.load(open("/tmp/result-b.json"))["ips"][0]["address"])')"

echo
echo "--- B5. CHECK 调用（kubelet 定期健康检查就调这个）:"
call_cni CHECK cid-a $N1

echo
echo "════════ 实验 C: 网络对象观测 ════════"
echo
echo "--- C1. 容器内视角（netns a）:"
echo "  地址: $(ip -n $N1 -br addr show eth0)"
echo "  路由: $(ip -n $N1 route | head -2 | tr '\n' ';')"
echo "--- C2. 网桥视角（宿主）:"
ip -br addr show $BR
echo "  FDB（MAC 学习）: $(bridge fdb show br $BR | wc -l) 条"
echo "--- C3. 连通性: a → b 同网桥 L2 交换"
PA=$(python3 -c 'import json; print(json.load(open("/tmp/result-a.json"))["ips"][0]["address"].split("/")[0])')
PB=$(python3 -c 'import json; print(json.load(open("/tmp/result-b.json"))["ips"][0]["address"].split("/")[0])')
ip netns exec $N1 ping -c 2 -W 1 $PB 2>&1 | tail -2
echo "--- C4. 抓包看交换（桥上能看到 ICMP 全过程）:"
timeout 5 tcpdump -ni $BR -c 4 icmp 2>/dev/null &
TPID=$!
sleep 0.5
ip netns exec $N1 ping -c 2 -W 1 $PB >/dev/null 2>&1
wait $TPID 2>/dev/null || true

echo
echo "--- C5. DEL 调用（StopPodSandbox 时）——幂等删除:"
call_cni DEL cid-b $N2 || true
ip netns exec $N2 ip link 2>/dev/null | grep -q eth0 && echo "  eth0 还在?" || echo "  cid-b 的 eth0 已随 veth 对消失 ✓"
ip netns exec $N1 ping -c 1 -W 1 $PB >/dev/null 2>&1 && echo "  还能 ping 通?" || echo "  a→b 不通了（b 已 DEL）✓"

echo
echo "--- C6. 插件的 stderr 日志（生产被运行时丢弃，教学可见）:"
tail -3 /var/log/mycni.log 2>/dev/null || echo "  （无输出）"

echo
echo "════════ 清理 ════════"
cleanup
echo "完成。核心认知: containerd 的 CNI 调用 = echo 配置 | 环境变量 | 插件二进制"
echo "——本实验的 call_cni 函数就是 RunPodSandbox 内部行为的逐字复刻。"
