#!/bin/bash
# =============================================================================
# GPU 设备插件部署脚本（对应文档 3.5 第 4 步，集群层）
#
# 在哪跑: 仅 control-plane（需要 kubectl + kubeconfig），其它节点不要跑
# 前提:   GPU 节点已跑过 gpu-node-setup.sh（nvidia runtime 已注册）
#          GPU 节点已打标签/污点（文档 3.5 第 3 步）
# 幂等:   可重复执行
#
# 做什么: apply nvidia-device-plugin.yaml —— 一个文件两个对象:
#         RuntimeClass nvidia（handler=nvidia）+ 改造过的 device plugin DaemonSet
#         （已内置三个坑的解法: nodeSelector=nvidia.com/gpu.present、
#           tolerate gpu/gpu-vendor/gpu-count taint、runtimeClassName=nvidia）
# =============================================================================
set -euo pipefail

# manifest 查找顺序: 脚本同目录 → NFS 备份（control-plane 已挂载 /root/k8s）
MANIFEST=""
for f in "$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd)/nvidia-device-plugin.yaml" \
         /root/k8s/manifests/nvidia-device-plugin.yaml; do
  [ -f "$f" ] && MANIFEST="$f" && break
done
[ -n "$MANIFEST" ] || { echo "找不到 nvidia-device-plugin.yaml（脚本目录或 /root/k8s/manifests/）"; exit 1; }
echo "使用 manifest: $MANIFEST"
kubectl apply -f "$MANIFEST"

cat <<'EOF'

完成。验证方法:
  kubectl -n kube-system get pods -o wide | grep nvidia-device-plugin   # 应 Running 在 GPU 节点
  kubectl describe node <GPU节点> | grep nvidia.com/gpu                # Capacity 应含 nvidia.com/gpu

新 GPU 节点接入前记得（文档 3.5 第 3 步的标签/污点规范）:
  kubectl label node <节点> nvidia.com/gpu.present=true gpu-vendor=nvidia gpu-count=N gpu-model=XXX
  kubectl taint node <节点> gpu=nvidia:NoSchedule
EOF
