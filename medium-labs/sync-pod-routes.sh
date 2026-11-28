#!/bin/bash
# =============================================================================
# 根据 Node.spec.podCIDR 创建 DO fabric 的 STATIC 路由
#
# 前提: cilium-values 里 ipam.mode=kubernetes——Cilium 消费 Node.podCIDR，
#       单一分配器（controller-manager），Node.podCIDR 即唯一事实来源。
#       （cluster-pool 模式下 Node.podCIDR 与 Cilium 实际分配可能交叉，
#        此时须改用 Pod IP 探测法——见 git history 的旧版本脚本）
#
# 用法: bash sync-pod-routes.sh
# =============================================================================
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k8s-learning/config}"
TOKEN=$(python3 -c "import yaml; print(yaml.safe_load(open('$HOME/.config/doctl/config.yaml'))['access-token'])")
VPC_ID=574c8e03-1f0b-4a3b-80f6-9d6983652095
SUBNET_ID=62c80b70-178a-4031-be3f-fdc15eff3e71
API="https://api.digitalocean.com/v2/vpcs/$VPC_ID/subnets/$SUBNET_ID/routes"

# 节点名 → droplet ID（medium-amd1.md 1.3 as-built，重建后需更新）
declare -A DROPLET_IDS=(
  ["rs-sfo2-k8s0"]="624196332"
  ["rs-sfo2-k8s1"]="624196333"
  ["rs-sfo2-k8s2-mi325x8"]="624196338"
  ["rs-sfo2-k8s3-mi325x8"]="624196341"
)

echo "=== Node.podCIDR ==="
for node in "${!DROPLET_IDS[@]}"; do
  cidr=$(kubectl get node "$node" -o jsonpath='{.spec.podCIDR}')
  echo "  $node: $cidr → droplet ${DROPLET_IDS[$node]}"
done

echo ""
echo "=== 清理旧路由（10.200.x 范围）==="
EXISTING=$(curl -sS -H "Authorization: Bearer $TOKEN" "$API" | python3 -c "
import json,sys
for r in json.load(sys.stdin)['routes']:
    if r['destination_cidr'].startswith('10.200.'):
        print(r['id'], r['destination_cidr'])")
while read -r rid rcidr; do
  [ -z "$rid" ] && continue
  curl -sS -X DELETE -H "Authorization: Bearer $TOKEN" "$API/$rid" -o /dev/null
  echo "  删除: $rcidr"
done <<< "$EXISTING"

echo ""
echo "=== 按 Node.podCIDR 创建新路由 ==="
for node in "${!DROPLET_IDS[@]}"; do
  cidr=$(kubectl get node "$node" -o jsonpath='{.spec.podCIDR}')
  did="${DROPLET_IDS[$node]}"
  [ "$cidr" = "<none>" ] && { echo "  ⚠️ $node 无 podCIDR，跳过"; continue; }
  curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" "$API" \
    -d "{\"destination_cidr\":\"$cidr\",\"target_urns\":[\"do:droplet:$did\"]}" \
    | python3 -c "import json,sys; r=json.load(sys.stdin)['route']; print('  route OK:', r['destination_cidr'], '->', r['target_urns'][0].split(':')[2], r['type'])"
done

echo ""
echo "完成。验证: 跨节点 Pod ping 应全通。"
