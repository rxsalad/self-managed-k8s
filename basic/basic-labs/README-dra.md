# 实验 A: 部署 NVIDIA DRA driver（完整命令集）

> 对应 basic2.md 5.4 实验 A。全部在本集群实测。
> DRA 版 vLLM Pod 的部署文件: `../qwen-h200-dra.yaml`（与 `../qwen-h100.yaml` hook 版并列）。

## A1. 安装（helm，OCI chart）

```bash
# K8s 官方 SIG 维护的 DRA driver（非 NGC 版）
helm install dra-driver-nvidia-gpu \
  oci://registry.k8s.io/dra-driver-nvidia/charts/dra-driver-nvidia-gpu \
  --version 0.5.1 \
  --create-namespace \
  --namespace dra-driver-nvidia-gpu \
  --set gpuResourcesEnabledOverride=true
```

参数说明:
- `oci://registry.k8s.io/...` — K8s SIG 官方 OCI registry（不走 GitHub raw URL）
- `--version 0.5.1` — chart 版本（app version 0.5.1）
- `--create-namespace` — 自动建 `dra-driver-nvidia-gpu` namespace
- `gpuResourcesEnabledOverride=true` — 强制启用 GPU 资源注册

## A2. 部署后必须 patch toleration（本集群的坑）

```bash
# chart 默认 tolerate nvidia.com/gpu taint，但本集群的 GPU taint key 是 gpu
# 不 patch 的话 DS 只在无 taint 节点跑（0/2），GPU 节点不跑
kubectl -n dra-driver-nvidia-gpu patch ds dra-driver-nvidia-gpu-kubelet-plugin --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/tolerations/-","value":{"key":"gpu","operator":"Exists"}}]'
```

对照: NFS CSI 的 DaemonSet 已自带此 toleration 所以四台全跑——
DRA driver 是 SIG 项目（不知道你有自定义 taint key），默认不够宽容。

## A3. 验证命令集

```bash
# ① Pod 状态（controller + 每个GPU节点一个 kubelet-plugin）
kubectl -n dra-driver-nvidia-gpu get pods -o wide

# ② 工作负载形态
kubectl -n dra-driver-nvidia-gpu get deploy,ds

# ③ DRA 驱动注册的 DeviceClass（类比 CSI 的 CSIDriver）
kubectl get deviceclass

# ④ GPU 节点报告的 ResourceSlice（类比 CSI 的 CSINode——但它是驱动自己写的）
kubectl get resourceslice

# ⑤ DeviceClass 的详细内容（CEL 表达式筛选设备）
kubectl get deviceclass gpu.nvidia.com -o jsonpath='{.spec}' | python3 -m json.tool

# ⑥ RBAC（controller 和 kubelet-plugin 各一个 ClusterRole + Binding）
kubectl get clusterrole,clusterrolebinding | grep dra

# ⑦ SA 清单
kubectl -n dra-driver-nvidia-gpu get sa

# ⑧ 卸载
helm uninstall dra-driver-nvidia-gpu -n dra-driver-nvidia-gpu
kubectl delete namespace dra-driver-nvidia-gpu
```

## 实测结果

**Pod 分布**:

```
dra-driver-nvidia-gpu-controller-…   1/1   rs-nyc2-k8s0           (控制面，CPU节点即可)
dra-driver-nvidia-gpu-kubelet-plugin-wshgz  2/2   rs-nyc2-k8s2-h100x1  (数据面，GPU节点)
dra-driver-nvidia-gpu-kubelet-plugin-bpf28  2/2   rs-nyc2-k8s3-h200x1  (数据面，GPU节点)
```

**kubelet-plugin Pod 的 2 个容器**:
- `gpus` — 枚举 GPU、写 ResourceSlice、处理 ResourceClaim 分配
- `compute-domains` — 管理 GPU 间的通信拓扑（NVLink 等）

**DeviceClass 注册**:

```
NAME                                        AGE
gpu.nvidia.com                              ← 用于 ResourceClaim 引用
mig.nvidia.com                              ← 用于 MIG 分区
compute-domain-daemon.nvidia.com            ← 用于 NCCL/IMEX
compute-domain-default-channel.nvidia.com
vfio.gpu.nvidia.com                         ← 用于 SR-IOV VFIO
```

**ResourceSlice**（每 GPU 节点各一份）:

```
00000-gpu.nvidia.com-rs-nyc2-k8s2-h100x1-m2nm8   ← H100 节点报告"我有 1 张卡"
00000-gpu.nvidia.com-rs-nyc2-k8s3-h200x1-89877  ← H200 节点报告"我有 1 张卡"
00000-compute-domain.nvidia.com-…（各节点）      ← 通信拓扑信息
```

**gpu.nvidia.com DeviceClass 的完整 spec**:

```json
{
  "extendedResourceName": "nvidia.com/gpu",
  "selectors": [
    {
      "cel": {
        "expression": "device.driver == 'gpu.nvidia.com' && device.attributes['gpu.nvidia.com'].type == 'gpu'"
      }
    }
  ]
}
```

## 安装落下的全部资源清单

| 类别 | 资源 | 说明 |
|------|------|------|
| 工作负载 | Deployment `dra-driver-nvidia-gpu-controller`（1 副本，1 容器） | 控制面（集群级） |
| | DaemonSet `dra-driver-nvidia-gpu-kubelet-plugin`（每 GPU 节点，2 容器） | 数据面 |
| RBAC | SA ×3（controller/kubeletplugin/compute-domain） | |
| | ClusterRole ×2 + ClusterRoleBinding ×2 | |
| DRA API 对象 | DeviceClass ×5 | 驱动能力声明（内置 API，非 CRD） |
| | ResourceSlice ×4 | 每 GPU 节点写的设备清单 |

与 device plugin 的注册对比:

| | device plugin（3.5） | DRA driver（本实验） |
|---|---|---|
| 注册方式 | gRPC socket → kubelet 内存 | **ResourceSlice API 对象** → apiserver |
| K8s API 对象 | 无（只是 kubelet 计数） | **DeviceClass + ResourceSlice**（内置 API） |
| 分配决策 | kubelet（简单计数） | **DRA driver（CEL 表达式筛选）** |
| Pod 引用 | `nvidia.com/gpu: 1` | `resourceClaims` → `deviceClassName` |
