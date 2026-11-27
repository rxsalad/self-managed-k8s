#!/bin/bash
# =============================================================================
# GPU 节点宿主机配置脚本（对应文档 3.5 第 1-2 步）
#
# 在哪跑: 仅 GPU 节点本地（h100x1 / h200x1），control-plane 和 CPU worker 不要跑
# 前提:   已完成 node-setup.sh + kubeadm join
# 幂等:   可重复执行
#
# 做什么——两步，重要性不同:
#   1. apt 安装 nvidia-container-toolkit —— 「确保存在」（ensure-present）语义
#   2. nvidia-ctk runtime configure --runtime=containerd —— 本脚本的核心
#
# 第 1 步的精确行为（apt 决定，不是脚本）:
#   - 已装且源里同版本 → 什么都不动（"already the newest version"）
#     AI/ML 镜像预装 1.20.2-1 = 源里 candidate，实测 0 upgraded 0 installed
#   - 已装但源里更新   → 升级（toolkit 向后兼容，可接受; 不想升可钉版本+hold）
#   - 未安装           → 安装（换普通 Ubuntu 镜像时自动补上）
#   因此这一步在 AI/ML 镜像上是幂等保险，不是「重新安装」。
#
# 第 2 步为什么是核心（AI/ML 镜像的背景知识）:
#   镜像预装 toolkit + docker，且 docker 侧已配好——`docker run --gpus all`
#   在该镜像上开箱即用。但 K8s 用的是 containerd，其配置是 node-setup.sh
#   用 `containerd config default` 重新生成的，里面没有 nvidia runtime——
#   toolkit 装了也到不了 containerd。所以必须显式注册（写 /etc/containerd/
#   conf.d/99-nvidia.toml）并重启 containerd。
#
# 为什么需要这套东西:
#   device plugin 容器里没有驱动库（NVML ERROR_LIBRARY_NOT_FOUND），必须由
#   nvidia-container-runtime 在运行时把宿主机驱动注入容器——这是 GPU Pod
#   的前提。与 gpu-plugin-deploy.sh 的分工: 本脚本管宿主机能力，那边管集群
#   对象（RuntimeClass + device plugin DS），两侧缺一 GPU Pod 都起不来。
#   更宏观的图景（hook 机制 vs CDI 机制的对照）见 gpu-injection.md——
#   这条注册步骤不是唯一路，CDI 路可以完全绕过它（basic2.md 5.4 实验）。
# =============================================================================
set -euo pipefail

# NVIDIA 官方 apt 源（--yes 允许覆盖已存在的 keyring，保证幂等）
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
  | gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
curl -sL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
  | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
  > /etc/apt/sources.list.d/nvidia-container-toolkit.list

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nvidia-container-toolkit >/dev/null

# 注册 nvidia runtime → 写 /etc/containerd/conf.d/99-nvidia.toml（drop-in）
# 主配置有 imports 行自动加载；唯一有效新增是:
#   runtimes.nvidia.options.BinaryName = /usr/bin/nvidia-container-runtime
# default_runtime_name 保持 runc 不动（普通 Pod 走 runc 零影响；
# GPU Pod 通过 RuntimeClass nvidia 切换，由 gpu-plugin-deploy.sh 部署）
nvidia-ctk runtime configure --runtime=containerd
systemctl restart containerd
sleep 3
[ "$(systemctl is-active containerd)" = "active" ] || { echo "containerd not active"; exit 1; }
echo "GPU-NODE-DONE: $(hostname) — nvidia runtime registered"
