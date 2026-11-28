# GPU DRA（Dynamic Resource Allocation）- AMD

> medium-amd 系列第二篇: GPU DRA 实验。
> 承接 [medium-amd1.md](medium-amd1.md) 第 3 章 device plugin baseline——DRA 是 K8s 原生的
> 结构化设备分配框架（与 basic2.md 5.4 的 NVIDIA DRA 同一体系），本文用 AMD 的
> DRA driver 复现对照。

## 目录

- [1. 规划](#1-规划)
- [2. 已知问题: 上游 driver 的版本解析 bug](#2-已知问题-上游-driver-的版本解析-bug)

---

## 1. 规划

**DRA vs device plugin**——两条路的本质差异:

| | device plugin（medium-amd1 第 3 章） | DRA（本文） |
|---|---|---|
| 分配决策 | kubelet 内存计数（先到先得） | DRA driver CEL 表达式 |
| 分配结果 | 不进 etcd（kubelet 内存） | ResourceClaim 进 etcd（可审计） |
| 能力 | 只按数量（`amd.com/gpu: 8`） | 可按型号/PCIe 拓扑/NUMA 联合分配 |
| 注册方式 | gRPC socket → kubelet | ResourceSlice API 对象 → apiserver |
| 注入 | kubelet 设备白名单 | **CDI spec** → containerd 原生展开 |

**AMD DRA driver**（[ROCm/k8s-gpu-dra-driver](https://github.com/ROCm/k8s-gpu-dra-driver) v1.0.1）:

| 项 | 值 |
|----|-----|
| 安装 | helm chart: `rocm-k8s-gpu-dra-driver/k8s-gpu-dra-driver` |
| DeviceClass | `gpu.amd.com` |
| 架构 | controller（Deployment）+ kubelet-plugin（DaemonSet，每 GPU 节点一个） |

**与 device plugin 的共存关系**——两者机制独立（gRPC socket 记账 vs ResourceSlice API 对象），
**不使用互不影响**——只要 Pod spec 不写 `amd.com/gpu`，device plugin 的存在对 DRA 零干扰。
风险仅在于误写: `amd.com/gpu: 1` 会走旧路分配，与 DRA 分的同一张卡撞（超卖）。

**本文决策**:

| 项 | 决策 |
|----|------|
| 安装 | helm（官方 chart，`kube-amd-gpu` namespace） |
| device plugin | **保留不删**——不使用即不影响; 超卖风险已知即可 |
| 测试 | 同一个 Qwen 工作负载，改用 ResourceClaim 分配——对照验证 |
| 回滚 | 删 DRA driver + 恢复 `amd.com/gpu` 调度（device plugin 始终在，随时切回） |

## 2. 已知问题: 上游 driver 的版本解析 bug

上游 [ROCm/k8s-gpu-dra-driver](https://github.com/ROCm/k8s-gpu-dra-driver) v1.0.1
在本集群实测**无法工作**——driver 读取宿主机 amdgpu 版本 `7.1.3.31500000`（DKMS 格式），
解析为 `"1"` 填入 ResourceSlice 的 `driverVersion` 属性（version 类型，要求 semver 格式），
apiserver 拒绝 → ResourceSlice 创建失败 → DRA 完全不工作。

**确认依据**:

- [PR #68](https://github.com/ROCm/k8s-gpu-dra-driver/pull/68) "fix: normalize AMDGPU driver
  version to valid semver for ResourceSlice"（2026-07-16 合入 develop）——但 v1.0.1 release
  从 main 切出，**fix 未包含在 release 中**
- Docker Hub 的 `latest` 镜像同样不含 fix
- 非环境问题: CDI 已开（4 台 `enable_cdi=true` ✓）、tolerations/nodeSelector 已 patch、
  driver Pod 在 GPU 节点正常 Running——问题仅在版本解析环节

**可行方案**（未实测，留待后续）:

| # | 方案 | 依据 |
|---|------|------|
| A | 用 DO 的 patch 镜像 `ghcr.io/digitalocean-packages/amd-gpu-dra-driver:v1.0.1` | DOKS 环境实测 `driverVersion: "6.19.14"` 合法（`/home/ubuntu/work/dra/basic2.md`），DO 的版本可能包含 semver 处理 |
| B | 从 develop 分支构建镜像 | PR #68 的 fix 在 develop |
| C | 等 v1.0.2 release | fix 最终会合入 |

**本文档不做 DRA 实验**——device plugin（medium-amd1 第 3 章）已验证端到端可用，
DRA 的概念框架和对照分析见第 1 章及 `concepts/dra-vs-device-plugin.md`（basic 系列文档）。
