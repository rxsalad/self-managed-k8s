#!/bin/bash
# =============================================================================
# Cilium native routing 的平台侧配置（对应 basic3.md 第 10 章——as-built）
#
# 在哪跑: 本地（需要 doctl 已配好 + DIGITALOCEAN_ACCESS_TOKEN 或 doctl token）
# 前提:   droplets 在 VPC 9e47a3ea… 的默认子网 ada0745f… 里; kubeadm 集群已建
# 幂等:   路由创建用「先删后建」（API 无 upsert）
#
# 本脚本只管路由。云防火墙的 UDP 放行是**一次性平台配置**（不随节点增减变化），
# 手工执行一次即可:
#   doctl compute firewall add-rules 73e99329-4666-444a-a630-6bdf5fef292a \
#     --inbound-rules "protocol:udp,ports:all,address:10.0.0.0/8"
# （漏配的后果: 跨节点 UDP 静默消失——DNS 超时，见 basic3.md 10.2/10.6）
#
# 脚本的两个动作（缺一不可）:
#   1. 建 VPC subnet routes（public preview）: 每 Pod 网段 → 持有它的 droplet。
#      这是 DO fabric 的「路由表」+「源地址合法化」——Pod IP 不在其中即被
#      anti-spoofing 丢弃，ARP 也不被解析
#   2. cilium 切 native（--set routingMode=native --set ipv4NativeRoutingCIDR=…，
#      注意大写 CIDR; ConfigMap 型变更后必须 rollout restart ds/cilium）
# =============================================================================
set -euo pipefail

VPC_ID=9e47a3ea-b74e-48cd-94a5-cb505cbc90b5
SUBNET_ID=ada0745f-330f-4939-8cae-dd8a8e5fb953
# Pod 网段 → droplet ID（按节点规划; 加节点时在此追加一行）
declare -A POD_ROUTES=(
  ["10.244.0.0/24"]=623817991   # rs-nyc2-k8s0
  ["10.244.1.0/24"]=623817990   # rs-nyc2-k8s1
  ["10.244.2.0/24"]=623818778   # rs-nyc2-k8s2
)
POD_CIDR=10.244.0.0/16

TOKEN=$(python3 -c "import yaml; print(yaml.safe_load(open('$HOME/.config/doctl/config.yaml'))['access-token'])")
API="https://api.digitalocean.com/v2/vpcs/$VPC_ID/subnets/$SUBNET_ID/routes"
AUTH="Authorization: Bearer $TOKEN"

# --- 1. subnet routes: 先列出现有并删掉同名目的，再建 ---
for cidr in "${!POD_ROUTES[@]}"; do
  did=${POD_ROUTES[$cidr]}
  # 删旧（不存在则跳过）
  old_id=$(curl -sS -H "$AUTH" "$API" | python3 -c "
import json,sys
for r in json.load(sys.stdin)['routes']:
    if r['destination_cidr']=='$cidr': print(r['id'])")
  [ -n "$old_id" ] && curl -sS -X DELETE -H "$AUTH" "$API/$old_id" -o /dev/null
  # 建新
  curl -sS -X POST -H "$AUTH" -H "Content-Type: application/json" "$API" \
    -d "{\"destination_cidr\":\"$cidr\",\"target_urns\":[\"do:droplet:$did\"]}" \
    | python3 -c "import json,sys; r=json.load(sys.stdin)['route']; print('route OK:', r['destination_cidr'], '->', r['target_urns'][0], r['type'])"
done

# --- 2. cilium 切 native（helm 在有 kubeconfig 的机器上本来就会做，此处提示）---
echo ""
echo "平台侧完成。集群侧（本机执行）:"
echo "  helm upgrade cilium cilium/cilium --version 1.20.5 -n kube-system --reuse-values \\"
echo "    --set routingMode=native --set ipv4NativeRoutingCIDR=$POD_CIDR"
echo "  kubectl -n kube-system rollout restart ds/cilium   # ConfigMap 变更必须手动滚动"
