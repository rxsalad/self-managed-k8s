#!/bin/bash
# =============================================================================
# CRI 实验 B 复现脚本: 手工复刻 Pod（crictl 直连 containerd，绕过 kubelet）
# 对应文档: basic2.md 5.1 实验 B
#
# 在哪跑: 任一 K8s 节点上（本例在 worker k8s1；GPU 节点亦可）
# 前提:   已装 cri-tools（apt install cri-tools）
#          /etc/crictl.yaml 已配 runtime-endpoint（node 已有）
#
# 预期时长: 手工 sandbox 存活约 10~60 秒（kubelet GC 会回收孤立 Pod）——
#           脚本全程自动、一气呵成，无需与 GC 赛跑
# 幂等:   可重复执行（开头清理旧残留，只按名字过滤，不用 -fa!）
# =============================================================================
set -euo pipefail

N="manual-pod"          # sandbox 名
C="manual-busybox"      # 容器名

# -----------------------------------------------------------------------------
# 0. 清理上次残留——⚠️ 教训: 永远 --name 过滤，绝不用 crictl rmp -fa
#    （-fa 会删掉该节点上 kubelet 管理的全部生产 sandbox）
# -----------------------------------------------------------------------------
OLD_C=$(crictl ps -aq --name "$C" 2>/dev/null); [ -n "$OLD_C" ] && crictl rm -f $OLD_C 2>/dev/null || true
OLD_P=$(crictl pods -q --name "$N" 2>/dev/null); [ -n "$OLD_P" ] && crictl rmp -f $OLD_P 2>/dev/null || true

# -----------------------------------------------------------------------------
# 1. 拉镜像（已拉过则跳过）
# -----------------------------------------------------------------------------
crictl pull busybox:latest >/dev/null 2>&1 || true

# -----------------------------------------------------------------------------
# 2. 写两个配置文件（CRI 的 PodSandboxConfig / ContainerConfig）
#    两个关键点（都是实测踩出来的）:
#    a) cgroup_parent 在 linux 节内——放顶层会被静默忽略
#    b) 值只传 slice 名（kubelet 同款）——":cri-containerd:<id>" 是 containerd
#       自己拼的; 手工传三段格式 → containerd 再拼一次 → systemd 拒绝
# -----------------------------------------------------------------------------
cat > /root/sandbox.json <<EOF
{
  "metadata": { "name": "$N", "namespace": "default", "attempt": 1 },
  "linux": { "cgroup_parent": "kubepods-besteffort.slice" }
}
EOF

cat > /root/container.json <<EOF
{
  "metadata": { "name": "$C" },
  "image": { "image": "busybox:latest" },
  "command": ["sleep", "600"],
  "linux": {}
}
EOF

# -----------------------------------------------------------------------------
# 3. 三步复刻一个 Pod: runp（sandbox/pause）→ create → start
#    （对照 kubelet 的行为: 它也只是这三个 CRI 调用 + 中间的管理逻辑）
# -----------------------------------------------------------------------------
SBX=$(crictl runp /root/sandbox.json)
echo "① sandbox(pause) 已创建: ${SBX:0:16}…"

CID=$(crictl create "$SBX" /root/container.json /root/sandbox.json)
echo "② 容器已创建: ${CID:0:16}…"

crictl start "$CID"
echo "③ 容器已启动——这就是一个完整的 Pod（没有 kubelet 参与）"

# -----------------------------------------------------------------------------
# 4. 观测（GC 随时可能来收尸，全部自动连续执行）
# -----------------------------------------------------------------------------
echo
echo "=== 观测 1: 容器内网卡（注意 eth0 有 IP——containerd 2.x 自己调了 CNI）"
crictl exec "$CID" ip -4 addr 2>/dev/null | grep -E "^[0-9]+:|inet" || echo "  (容器已被 GC，重跑即可)"

echo
echo "=== 观测 2: CRI 视角的 sandbox IP"
crictl inspectp "$SBX" -o json 2>/dev/null \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print("IP:", d["status"]["network"].get("ip") or "(空)")' \
  2>/dev/null || echo "  (sandbox 已被 GC，重跑即可)"

echo
echo "=== 观测 3: 容器的 cgroupsPath（SystemdCgroup=true 的落点）"
SPEC=/run/containerd/io.containerd.runtime.v2.task/k8s.io/$CID/config.json
[ -f "$SPEC" ] && python3 -c "import json; print(json.load(open('$SPEC'))['linux']['cgroupsPath'])" \
  || echo "  (spec 已随 GC 清理，重跑即可)"

echo
echo "=== 观测 4: containerd 日志里 RunPodSandbox 调 CNI 的证据"
journalctl -u containerd --since "1 minute ago" 2>/dev/null | grep -m2 "cniVersion" | cut -c1-120 || true

echo
echo "=== 观测 5: kubelet 看不到这个 Pod（apiserver 里没有它）"
kubectl get pod "$N" 2>&1 | head -1 || true

# -----------------------------------------------------------------------------
# 5. 清理（按名字!）
# -----------------------------------------------------------------------------
echo
echo "=== 清理"
crictl rm  -f "$CID" 2>/dev/null || true
crictl rmp -f "$SBX" 2>/dev/null || true
echo "完成。可重跑: bash $0"
