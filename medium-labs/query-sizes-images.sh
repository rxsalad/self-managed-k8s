#!/bin/bash
# =============================================================================
# 查询 sfo2 可用的 droplet size 与 OS 镜像（对应 medium-amd1.md 1.3 节点创建前的选型）
#
# 用法: bash query-sizes-images.sh [region]     # 默认 sfo2
# 输出: ① 可用 size（4~8G 内存、≤4 vCPU，可按需改过滤条件）
#       ② Ubuntu 24.04 x64 镜像
#       ③ GPU base 镜像（AMD/NVIDIA AI-ML Ready，见 medium-amd1.md 1.3 GPU 节点选型）
# =============================================================================
set -euo pipefail

REGION="${1:-sfo2}"
TOKEN=$(python3 -c "import yaml; print(yaml.safe_load(open('$HOME/.config/doctl/config.yaml'))['access-token'])")

echo "================ 可用 size（$REGION，4~8G 内存）================"
curl -sS -H "Authorization: Bearer $TOKEN" "https://api.digitalocean.com/v2/sizes?per_page=200" \
  | python3 -c "
import json,sys
region = '$REGION'
for s in json.load(sys.stdin)['sizes']:
    if region in s['regions'] and s['available'] and 4096 <= s['memory'] <= 8192 and s['vcpus'] <= 4:
        print('%-24s vcpu=%-2s mem=%dG disk=%dG' % (s['slug'], s['vcpus'], s['memory']//1024, s['disk']))"

echo
echo "================ Ubuntu 24.04 镜像（$REGION）================"
curl -sS -H "Authorization: Bearer $TOKEN" \
  "https://api.digitalocean.com/v2/images?region=$REGION&per_page=200&type=distribution" \
  | python3 -c "
import json,sys
for i in json.load(sys.stdin)['images']:
    if '24.04' in (i['name'] or '') and 'x64' in (i['name'] or '') and i['distribution']=='Ubuntu':
        print('%-10s %s  slug=%s' % (i['id'], i['name'], i.get('slug')))"

echo
echo "================ GPU base 镜像（$REGION）================"
curl -sS -H "Authorization: Bearer $TOKEN" \
  "https://api.digitalocean.com/v2/images?region=$REGION&per_page=200&type=distribution" \
  | python3 -c "
import json,sys
for i in json.load(sys.stdin)['images']:
    text = (i['name'] or '').lower() + (i.get('slug') or '').lower()
    if any(k in text for k in ['gpu','amd','nvidia']):
        print('%-10s %-32s slug=%s' % (i['id'], i['name'], i.get('slug')))"
