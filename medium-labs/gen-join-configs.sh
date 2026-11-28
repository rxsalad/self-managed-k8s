#!/bin/bash
# =============================================================================
# Worker join 配置生成器（对应 medium-amd1.md 3.4）
#
# 用途: 为每台 worker 生成带正确 node-ip 的 kubeadm join 配置。
#       裸 join 命令不带 node-ip → worker 的 INTERNAL-IP 会变成公网 IP（实测踩坑），
#       必须经 config 文件从源头写对。
#
# 用法: bash gen-join-configs.sh <token> <caCertHash>
# 输出: /tmp/join-<nodeName>.yaml ×N（scp 到对应节点后 kubeadm join --config）
#
# 节点 node-ip 对照表（medium-amd1.md 1.3 as-built）:
#   rs-sfo2-k8s1          → 10.112.0.3
#   rs-sfo2-k8s2-mi325x8  → 10.112.0.4
#   rs-sfo2-k8s3-mi325x8  → 10.112.0.6
# =============================================================================
set -euo pipefail

TOKEN="$1"
HASH="$2"
[ -z "$TOKEN" ] || [ -z "$HASH" ] && { echo "用法: $0 <token> <caCertHash>"; exit 1; }

declare -A NODE_IPS=(
  ["rs-sfo2-k8s1"]="10.112.0.3"
  ["rs-sfo2-k8s2-mi325x8"]="10.112.0.4"
  ["rs-sfo2-k8s3-mi325x8"]="10.112.0.5"
)

for node in "${!NODE_IPS[@]}"; do
  ip="${NODE_IPS[$node]}"
  cat > "/tmp/join-${node}.yaml" <<EOF
apiVersion: kubeadm.k8s.io/v1beta4
kind: JoinConfiguration
discovery:
  bootstrapToken:
    apiServerEndpoint: 10.112.0.2:6443
    token: "${TOKEN}"
    caCertHashes:
    - "${HASH}"
nodeRegistration:
  kubeletExtraArgs:
  - name: node-ip
    value: ${ip}
EOF
  echo "生成: /tmp/join-${node}.yaml (node-ip=${ip})"
done
echo "scp 到各节点后执行: kubeadm join --config /root/kubeadm-join.yaml"
