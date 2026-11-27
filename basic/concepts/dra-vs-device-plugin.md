# DRA vs Device Plugin 全方位对比

> 基于 basic1.md 3.5（device plugin 实验）和 basic2.md 5.4（DRA 实验）的实测总结。
> 理论背景: `concepts/gpu-injection.md`（注入三条路）、`concepts/dra-vs-device-plugin.md`（含 CDI 因果）。

## 一、安装依赖

| | Device Plugin | DRA |
|---|---|---|
| K8s 版本要求 | 无特殊要求（1.8+ 均可） | **≥1.32**（DRA API GA）、本集群 1.36 |
| DRA API 对象 | 无 | DeviceClass / ResourceClaim / ResourceClaimTemplate / ResourceSlice（内置 API，非 CRD） |
| 运行时要求 | **NVIDIA Container Toolkit**（必须） | **CDI 支持**（containerd 2.2 默认 `enable_cdi=true`） |
| 驱动端要求 | NVIDIA driver + NVML | NVIDIA driver + NVML（相同） |
| 本集群额外依赖 | gpu-node-setup.sh 装 toolkit | gpu-node-setup.sh 装了 toolkit（DRA 路其实不需要，但两路共存时需要） |
| containerd 配置 | 注册 `nvidia` runtimeHandler | **零修改**（enable_cdi 已默认开） |
| 差异本质 | 运行时层必须有 toolkit 注入能力 | **运行时层零额外依赖**（CDI 是原生能力） |

## 二、部署架构

| | Device Plugin | DRA |
|---|---|---|
| 安装方式 | kubectl apply（一个 DaemonSet manifest） | **helm**（SIG OCI chart，0.5.1） |
| 控制面组件 | 无（纯 kubelet 内存计数） | Deployment `dra-driver-…-controller`（1 副本，1 容器） |
| 数据面组件 | DaemonSet `nvidia-device-plugin-…`（每 GPU 节点，1 容器） | DaemonSet `dra-driver-…-kubelet-plugin`（每 GPU 节点，**2 容器**: gpus + compute-domains） |
| Sidecar 数量 | 0（单容器） | 1（node-driver-registrar） |
| 向 K8s 注册的方式 | gRPC socket → kubelet 内存（**无 API 对象**） | **ResourceSlice API 对象** → apiserver |
| 注册结果 | 节点 Capacity 出现 `nvidia.com/gpu: N` | apiserver 里有 DeviceClass ×5 + ResourceSlice ×4 |
| RBAC | 最少（DaemonSet 运行即可） | 较多（controller 和 kubelet-plugin 各需 ClusterRole） |
| DaemonSet 的 toleration | 自带 `gpu` / `control-plane` toleration | **默认只 tolerate `nvidia.com/gpu`**——本集群必须 patch 加 `gpu` |

### 注册的 API 对象对比

```
Device Plugin 注册后的 "对象":
  Node.status.capacity.nvidia.com/gpu = 1    ← 只是 kubelet 内存里的一个数字
  （apiserver 里没有任何新对象）

DRA 注册后的对象（apiserver 里真实存在的 API 资源）:
  DeviceClass gpu.nvidia.com:
    extendedResourceName: nvidia.com/gpu
    selectors:
    - cel:
        expression: "device.driver == 'gpu.nvidia.com' && device.attributes['gpu.nvidia.com'].type == 'gpu'"
  ResourceSlice 00000-gpu.nvidia.com-rs-nyc2-k8s2-h100x1-…:
    该节点有 H100 一张，属性（型号/显存/驱动版本）全部结构化
```

## 三、工作原理

### 3.1 分配流程

```
Device Plugin:
  Pod spec → kubelet → Device Manager（简单计数分配） → "GPU-0 给你了"
  kubelet 内存里把 GPU-0 标记为已用
  没有持久化、没有 API 对象、没有拓扑感知

DRA:
  Pod spec → kubelet → 向 DRA scheduler plugin 请求
  → DRA driver 的 Controller 执行分配（CEL 表达式筛选）
  → 写 ResourceClaim 对象（allocated,reserved）
  → 驱动在节点上生成 CDI spec 文件
  → kubelet 经 CRI 把设备名传给 containerd
  → containerd 按 CDI spec 展开注入
```

### 3.1.1 etcd 层对比: 两条路写入 etcd 的「层次」不同

| | Device Plugin | DRA |
|---|---|---|
| **容量信息**（"有几张卡"） | ✓ 经 Node.status.capacity 写入 etcd | ✓ 经 ResourceSlice 写入 etcd |
| **分配结果**（"哪张卡给谁"） | ✗ **不写 etcd**——kubelet 内存里的 Device Manager 记账 | ✓ 经 ResourceClaim.status 写入 etcd |

```
Device Plugin 的流程:
  device plugin → gRPC socket → kubelet → Node.capacity 更新 → etcd  （容量层 ✓）
  调度器选节点 → Binding → etcd（跟 GPU 无关，只看数量）
  kubelet 领到 Pod → Device Manager 从内存池里挑一张 → kubelet 内存记账
                                                             （分配层不进 etcd ✗）

DRA 的流程:
  DRA driver → ResourceSlice → apiserver → etcd                  （容量层 ✓）
  调度器 + DRA scheduler plugin → 选节点 → Binding → etcd
  DRA driver 分配 → ResourceClaim.status = allocated,reserved → etcd（分配层 ✓）
  kubelet 领到 Pod → 读 ResourceClaim → 获知 CDI 设备名 → CRI 传给 containerd
```

调度器选节点 → kubelet 领任务的大流程两条路**完全相同**:
① 调度器 watch Pending Pod → 策略决策（Device Plugin 只看数量; DRA 可看具体设备+拓扑）
→ 选定节点 → Binding → etcd
② kubelet watch Binding 指向本节点 → "这是我的任务" → 创建 Pod → 经 CRI 传给 containerd

**差异的本质**: Device Plugin 的 apiserver 和调度器知道有多少卡，不知道哪张卡给了谁
（kubelet 重启丢失记账）; DRA 全链路可审计、apiserver 是唯一事实来源——
这也是 DRA 能做拓扑感知调度的根本原因（调度器能看到 ResourceSlice 里 GPU 间的
NVLink/PCIe 关系，而 Device Plugin 的调度器只知道一个整数）。

### 3.2 注入机制（关键差异）

| | Device Plugin（hook 路） | DRA（CDI 路） |
|---|---|---|
| kubelet 传什么给运行时 | `runtimeClassName: nvidia`（告诉 containerd 用替身） | `cdiDevices` 字段（只传设备名，如 `nvidia.com/gpu=gpu-0`） |
| 谁写 config.json | **nvidia-container-runtime**（runc 的替身，拦截并改写 OCI spec） | **containerd 原生**（读 CDI spec 文件展开 containerEdits） |
| runtimeHandler | 走 nvidia-container-runtime（不是原生 runc） | **走原生 runc**（containerd 内部注入） |
| CDI spec 谁生成 | 不需要 | DRA driver 分配时生成 |
| 注入内容 | NVIDIA_VISIBLE_DEVICES=all 等**环境变量约定** | CDI spec 里的**声明式描述**（设备节点+库挂载+env） |
| config.json 结果 | 54 个 NVIDIA mounts | **53 个 NVIDIA mounts**（几乎相同，殊途同归） |

实测对照: H100（hook 路）54 mounts vs H200（DRA 路）53 mounts——数量几乎一样，
唯一差异是 hook 版多一个 `/var/run/nvidia-container-devices/void`（toolkit 签名）。

### 3.3 分配粒度

| | Device Plugin | DRA |
|---|---|---|
| 分配单位 | 整卡（`nvidia.com/gpu: 1`） | 结构化设备（DeviceClass 里的 CEL 筛选） |
| 能选型号 | **不能**（所有 GPU 都是同一个扩展资源） | **能**（`device.attributes['gpu.nvidia.com'].productName` CEL 筛选） |
| MIG 支持 | 需要独立 device plugin（nvidia.com/mig-1g.10gb） | **原生**（`mig.nvidia.com` DeviceClass） |
| 拓扑感知 | 无 | **有**（ResourceSlice 报告 GPU 间拓扑，DRA driver 可感知 NVLink） |
| 多卡约束 | 无（kubelet 只是减一个计数） | **有**（同一 ResourceClaim 里可以要求多卡同节点/同 PCIe 组） |
| 谁做分配决策 | kubelet（先到先得，无策略） | **DRA driver**（CEL 表达式，可做策略/优先级） |

### 3.4 与 K8s 生态的集成

| | Device Plugin | DRA |
|---|---|---|
| Extended Resource | `nvidia.com/gpu`（节点级计数） | `extendedResourceName` 可映射（DeviceClass 里声明） |
| 调度器感知 | 只有数量（不知道哪张卡） | **知道具体设备**（可以跟 CPU/NUMA 联合调度） |
| 前置检查 | 无 | CEL 表达式（如 `device.attributes['gpu.nvidia.com'].productName.lowerAscii().matches('^.*h100.*$')`） |

## 四、使用方式（Pod Spec 对比）

### Device Plugin 版（hook 路）

```yaml
apiVersion: v1
kind: Pod
spec:
  runtimeClassName: nvidia           # ← 必须: 走 nvidia-container-runtime
  nodeSelector:
    gpu-model: h100                 # ← 靠节点标签挑型号
  containers:
  - name: vllm
    resources:
      limits:
        nvidia.com/gpu: 1           # ← 扩展资源计数
    # 容器里出现 GPU 靠环境变量约定 + toolkit 运行时钩子
```

### DRA 版（CDI 路）

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: gpu-claim-template
spec:
  spec:
    devices:
      requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.nvidia.com
          allocationMode: ExactCount
          count: 1
          # 可以加 selectors 筛选型号:
          # selectors:
          # - cel:
          #     expression: "device.attributes['gpu.nvidia.com'].productName..."
---
apiVersion: v1
kind: Pod
spec:
  # ← 没有 runtimeClassName! 走原生 runc
  nodeSelector:
    gpu-model: h200
  resourceClaims:                    # ← DRA 的核心声明
  - name: gpu
    resourceClaimTemplateName: gpu-claim-template
  containers:
  - name: vllm
    resources:
      requests: { cpu: "4", memory: 8Gi }
      limits: { cpu: "8", memory: 32Gi }
      claims:                        # ← 引用 ResourceClaim
      - name: gpu
      # 没有 nvidia.com/gpu: 1 ← 不走扩展资源计数
```

## 五、完整链路对比

```
Device Plugin 路:
  kubelet → Device Manager → "GPU-0 给你了"
  → Pod spec 里 runtimeClassName: nvidia
  → CRI → containerd → 查 runtimeHandler 表 → nvidia-container-runtime
  → 替身改写 config.json（注入 54 个 NVIDIA mounts）
  → runc → 容器内 GPU 可用

DRA 路:
  kubelet → DRA scheduler plugin → DRA driver 分配
  → 驱动生成 CDI spec（/var/run/cdi/nvidia.yaml）
  → kubelet 经 CRI 把设备名传给 containerd
  → containerd 读 CDI spec → 原生展开 containerEdits → 写 config.json（53 个 mounts）
  → 原生 runc → 容器内 GPU 可用
```

## 六、共存与风险

| | 说明 |
|---|---|
| **能共存吗** | 能（两个 DaemonSet 互不干扰） |
| **能共管吗** | **不能**——两个分配器有独立库存账本，互不通信 |
| **同时分配同一 GPU** | **资源超卖**——两条路都以为自己独占了那张卡 |
| **单卡节点风险** | 100% 冲突（两种 Pod 同时跑就撞） |
| **多卡节点风险** | 更隐蔽——各分各的看似没事，偶发冲突极难排查 |
| **生产建议** | 选一条路; 或节点分区（taint/label 区分）; 或 MIG 物理隔离 |

## 七、演进时间线

```
2017     Device Plugin API（K8s 1.8+）→ Extended Resource 计数分配
         GPU 注入外包给 NVIDIA Container Toolkit（hook 机制）
         分配粒度: 整卡，无拓扑，无 MIG 原生支持

2022     CDI 规范发布（v0.6.0）
         容器运行时原生支持声明式设备注入
         摆脱 hook 依赖

2023~    DRA 开发（K8s 1.26 alpha）
         K8s 原生的结构化设备分配框架
         NVIDIA DRA driver 同步开发

2024~    DRA beta（K8s 1.32+）
         DeviceClass / ResourceClaim / ResourceSlice GA
         NVIDIA DRA driver v25.x 稳定发布

未来     Device Plugin → 逐步被 DRA 取代
         DRA 是 K8s 原生方向: 分配更精细 + 注入更标准（CDI）
```

## 八、选择建议

| 场景 | 推荐 | 原因 |
|------|------|------|
| **学习理解 K8s 设备体系** | 两个都学 | Device plugin 理解"老路怎么走"; DRA 理解"K8s 原生方向" |
| **生产环境，只需整卡分配** | Device Plugin | 成熟、简单、生态广泛 |
| **生产环境，需要 MIG** | DRA | MIG 原生支持（不用装单独的 MIG device plugin） |
| **生产环境，需要拓扑感知** | DRA | NVLink/PCIe 拓扑可参与调度决策 |
| **不想依赖 NVIDIA Container Toolkit** | DRA | CDI 路运行时零额外依赖 |
| **有旧的 Pod 大量使用 nvidia.com/gpu** | Device Plugin | 迁移成本高; DRA 和 DP 共存时能共存但别共管 |

## 九、为什么 Device Plugin 不需要 CDI 而 DRA 必须（设计边界论证）

以上是操作层面的对比，但**为什么 K8s 生态走了两条不同的路**？根源在于两条路分配出的"东西"的复杂度不同:

**Device Plugin 把问题砍小到「只传一个 ID 字符串」**:

```
Device Plugin 分配出的信息:
  "GPU-uuid-82411d…"  ← 就是一个字符串，CRI 已有的 ContainerDevices 字段装得下

两条腿各干各的:
  分配 → kubelet 内存计数 → 传 ID 字符串 → CRI 已有字段 → 搞定
  注入 → 外包给 NVIDIA Container Toolkit（hook）→ 凑合搞定
  （两条腿各解决一半，互不通信，没有标准）
```

**DRA 的分配是富结构——一个 ID 装不下了**:

```
DRA 分配出的信息:
  "MIG 实例 1g.10gb，特定 topology、NVLink 关联、SR-IOV VF + 配置、
   FPGA + 固件镜像…" ← 依厂商、型号、分配方式而变
  CRI 设备字段装不下这种表达力——它只会说"挂这个设备节点"，
  不会说"还要挂这 54 个库、设这些 env、做这个配置"
```

所以 DRA 必须有一种**厂商中立的语言**把「让它在容器里可用」完整表达出来——CDI 正是这个语言: 一份 JSON/YAML 描述"该分配对应哪些设备节点、哪些挂载、哪些环境变量"，任何运行时都能展开。

| | Device Plugin | DRA |
|---|---|---|
| 分配结果的形态 | 简单字符串 ID | 富结构（MIG/拓扑/多卡） |
| CRI 已有字段够用吗 | **够**（ContainerDevices 只需传 ID） | **不够**（富分配需要完整描述） |
| 库注入谁做 | 外包给 hook（非标准） | CDI spec（标准、可审计） |
| 设计本质 | 把问题拆小，用已有机制凑合 | 承认问题复杂，建立标准语言 |

一句话: **老路 = 拆开凑合（ID 走 CRI + 注入走 hook，各自非标准）;
新路 = 一体化标准化（富分配 → CDI spec → 运行时原生展开）——CDI 不是 DRA 的可选项，是 DRA 的地基**。

## 十、总结

> **Device Plugin 是「把 GPU 告诉 kubelet」（计数 + 环境变量约定 + hook 注入），
> DRA 是「把 GPU 描述给整个 K8s 生态」（API 对象 + CEL 表达式 + CDI 声明文件）。
> 前者解决"能不能用"，后者解决"怎么精细地用"。**
