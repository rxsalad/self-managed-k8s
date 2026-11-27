# GPU 如何进入容器 —— 注入机制详解

> 配套文档: `../basic1.md` 3.5（device plugin 实操）、`../basic2.md` 5.4（CDI 实验——已完成）、
> `oci-spec.md`（注入的靶点 config.json 详解）、
> `dra-vs-device-plugin.md`（DRA vs DP 全方位对比 + 为什么 DRA 需要 CDI 的设计边界论证）。
> 回答一个贯穿性问题: **容器里没有装 NVIDIA 驱动，`nvidia-smi` 和 CUDA 是怎么跑起来的？**

## 目录

- [0. 问题本身: 缺的是什么](#0-问题本身-缺的是什么)
  - [0.1 libcuda ≠ CUDA Runtime](#01-libcuda--cuda-runtime)
  - [0.2 libcuda 与 libnvidia-ml: 计算面 vs 管理面](#02-libcuda-与-libnvidia-ml-计算面-vs-管理面)
  - [0.3 GPU 注入 = 三样东西](#03-gpu-注入--三样东西)
- [1. 路一: 纯手工](#1-路一-纯手工docker-时代)
- [2. 路二: hook 机制 —— NVIDIA Container Toolkit](#2-路二-hook-机制--nvidia-container-toolkit)
- [3. 路三: CDI —— 声明式注入](#3-路三-cdi--声明式注入)
  - [3.1 CDI spec 文件: 是什么、谁生成](#31-cdi-spec-文件是什么谁生成)
  - [3.2 Docker 的两种「注册」方式（本集群实测）](#32-docker-的两种注册方式本集群实测)
  - [3.3 一个节点、两条注入路径并存](#33-一个节点两条注入路径并存)
- [4. 三条路一条线看](#4-三条路一条线看)
- [5. 本集群的安排（对应实验）](#5-本集群的安排对应实验)

---

## 0. 问题本身: 缺的是什么

宿主机: 驱动（kernel 模块 nvidia.ko + 用户态库 libcuda / libnvidia-ml）+ 硬件。
容器: 一个隔离的 rootfs，镜像里只有 CUDA *runtime/toolkit*（编译器和用户工具），**没有驱动用户态库**——驱动库必须与宿主机 kernel 模块版本严格匹配，镜像无法预知宿主机跑什么版本。

### 0.1 libcuda ≠ CUDA Runtime

CUDA 的软件栈是两层的，名字都带 "cuda"，但归属完全不同:

```
┌──────────────────────────────────────────────────────────────┐
│ 应用 (vLLM / PyTorch / nvidia-smi)                             │ ← 镜像里
├──────────────────────────────────────────────────────────────┤
│ CUDA Runtime 库  libcudart.so（+ cublas/cufft/cudnn 等）       │ ← 镜像里（随框架安装，
│   = "CUDA Runtime"，应用一般链接这层                             │    如 pip torch 自带）
├──────────────────────────────────────────────────────────────┤
│ CUDA Driver 库  libcuda.so.XXX + libnvidia-ml.so              │ ← 宿主机注入！
│   = 驱动的一部分，必须与 kernel 模块 nvidia.ko 逐版本匹配        │
├──────────────────────────────────────────────────────────────┤
│ /dev/nvidia0 /dev/nvidiactl（字符设备）                        │ ← 宿主机注入！
├──────────────────────────────────────────────────────────────┤
│ kernel 模块 nvidia.ko │ 硬件                                   │ ← 宿主机
└──────────────────────────────────────────────────────────────┘
```

**为什么镜像能带 cudart 却不能带 libcuda**:

- `libcudart`（Runtime 层）: NVIDIA 随 toolkit/框架分发，**对驱动版本宽容**
  （CUDA minor version compatibility）——pip 装 torch 就带上了，打进镜像没问题
- `libcuda`（Driver 层）: 是**驱动发行版的一部分**，通过 ioctl 与同版本的
  `nvidia.ko` 通信——版本错一点都不行，只能由宿主机注入
- `libnvidia-ml`（NVML）: 同为驱动发行版的一部分——3.5 那个
  `NVML ERROR_LIBRARY_NOT_FOUND` 的主角

一句话: **镜像里 "CUDA Runtime" 齐全 ≠ 容器能用 GPU；缺的是 Driver 层的 libcuda/libnvidia-ml + 设备节点——注入注入的正是这一层。**

### 0.2 libcuda 与 libnvidia-ml: 计算面 vs 管理面

驱动用户态库里注入的这两个，用途正交（同随驱动发行版、版本都跟驱动走）:

> 命名澄清: NVML 的 "ml" = **M**anagement **L**ibrary（NVIDIA Management Library，
> 「管卡的库」），与 Machine Learning 毫无关系，纯属缩写撞车。历史上有过同名缩写
> （NVIDIA Virtual Machine Library，早期 GPU 虚拟化接口，已淘汰），查老资料别混淆。

```
                 ┌────────────────────────────┐
  管理面          │ libnvidia-ml.so.1 (NVML)   │ ← nvidia-smi、监控、device plugin
                 │   "卡还好吗？"              │
  ┌──────────┐   ├────────────────────────────┤
  │ nvidia-smi │  │                           │
  │ DCGM/监控  │  │  ioctl (/dev/nvidiactl)   │
  └──────────┘   ├────────────────────────────┤
  计算面          │ libcuda.so.XXX             │ ← CUDA 程序、训练/推理
                 │   "给我算东西"              │
                 ├────────────────────────────┤
                 │ kernel 模块 nvidia.ko       │
                 └────────────────────────────┘
```

**本集群里 NVML 的出场时刻**:

1. 3.5 报错的主角是它: device plugin 只做管理（枚举 GPU + 健康检查），**只依赖
   NVML**——`Failed to initialize NVML: ERROR_LIBRARY_NOT_FOUND` 说的是
   libnvidia-ml 缺失，全程没提 libcuda
2. 3.5 部署日志 `Ignoring the following XIDs for health checks: ...`——
   device plugin 用 NVML 做 GPU 健康检查的现场证据（XID 不可恢复错误时把 GPU
   标记 unhealthy、驱逐 Pod）
3. `kubectl describe node` 看到的 `nvidia.com/gpu` 数量、Pod 里 `nvidia-smi`
   的输出——背后都是 NVML

### 0.3 GPU 注入 = 三样东西

```
1. 设备节点:     /dev/nvidia0（字符设备）              —— "能看到卡"
2. 驱动用户态库:  libcuda.so.XXX / libnvidia-ml.so.1   —— "能调卡"（0.1 的 Driver 层）
3. 环境变量/挂载: LD_LIBRARY_PATH 等
```

以下三条路，是同一件事的三代解法。

[⬆ 返回目录](#目录)

## 1. 路一: 纯手工（docker 时代）

```bash
docker run --device /dev/nvidia0 \
  -v /usr/lib/x86_64-linux-gnu/libcuda.so.580.196:/usr/lib/x86_64-linux-gnu/libcuda.so.580.196 \
  -v /usr/lib/x86_64-linux-gnu/libnvidia-ml.so.1:...:... \
  -v /usr/lib/.../libnvidia-nvvm.so:... \
  -e LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu \
  ...   # 二十多个挂载点，版本随宿主机驱动变
```

理论可行，实际不可维护: 库版本必须与宿主机驱动逐字匹配、文件多、路径随发行版漂移。这是 toolkit 出现前的历史，也是「注入问题」的原始形态——后两代解法本质上都是在自动化它。

[⬆ 返回目录](#目录)

## 2. 路二: hook 机制 —— NVIDIA Container Toolkit

**把路一的所有手工挂载变成自动。** 原理: 用一个 runc 替身（不是拦截器）在容器创建那一刻改写 OCI spec，再转手给真正的 runc:

```
Pod: runtimeClassName: nvidia
  → containerd 按 handler 查表执行 BinaryName（替身顶替了 runc 的位置）
    → nvidia-container-runtime 读 bundle 的 config.json（OCI spec）
      → 发现 NVIDIA 需求 → 改写 spec: +设备节点 +驱动库挂载 +env
        → exec 真正的 runc create（同样的参数转手）
          → 之后 start/exec/删除都是 runc 在管，替身退场
```

**「替身」而不是「拦截器」——两个常见误解**:

1. **没有运行时拦截**: containerd 调谁由配置决定，`runtimes.nvidia.options.BinaryName`
   填的就是替身路径——替换发生在配置层。不是守护进程、没有监听。
2. **只在创建那一刻介入**: 替身是实现了 OCI runtime 接口的命令行程序（参数与
   runc 一致），create 时读 spec→改写→转手，之后容器的一生与它无关。
   类比: 不像 iptables/代理每次检查流量，更像**开工前有人把建筑图纸加了几项**，
   施工队（runc）从头到尾没见过改图的人。

（加分细节: toolkit 1.17+ 的替身有 `mode = "auto"` 配置，支持 legacy / cdi / csv
三种注入模式——CDI 模式下替身退化为转手 runc、注入完全交给运行时原生 CDI 层。
同一个替身正从路二平滑演化为路三的兼容垫片。）

**使用前提——两件配置**:

1. toolkit 已安装（AI/ML 镜像预装; 普通镜像 `apt install nvidia-container-toolkit`）
2. **容器运行时注册了这个 handler**——`gpu-node-setup.sh` 核心一步的由来:

```bash
nvidia-ctk runtime configure --runtime=containerd
# 生成 /etc/containerd/conf.d/99-nvidia.toml，唯一有效新增:
#   runtimes.nvidia.options.BinaryName = /usr/bin/nvidia-container-runtime
```

每个运行时**各自独立**注册: containerd 的配置被 kubeadm 流程（`containerd config
default`）重建过、没有 nvidia runtime——`gpu-node-setup.sh` 补的就是这块。

**按需触发——只有 GPU Pod 才经过替身**。配置不是把全局默认换掉，而是一张
「按名查表」的登记项，容器创建时 containerd 按 Pod 的 runtimeClassName 查表:

```
Pod 未指定 runtimeClassName（CoreDNS、flannel、qwen 的 pause 容器…）
  → handler 默认 runc → 原装 runc                     ← 99% 的容器，替身从不出场
Pod 指定 runtimeClassName: nvidia
  → handler nvidia → 替身 → 注入 → 转手 runc           ← 只有声明者
```

集群里的直接证据: **同一个 qwen Pod 里，vLLM 容器走替身、pause 容器走原装 runc**。
`gpu-node-setup.sh` 特意不把 `default_runtime_name` 改成 nvidia——否则所有无关
容器都要过一遍 NVIDIA 判断逻辑。

配套组件: **device plugin**（DaemonSet，向 kubelet 上报 `nvidia.com/gpu` 资源）——
它管「分配给谁」，hook 管「怎么塞进去」，两者组合是 GPU Pod 的经典老机制。

[⬆ 返回目录](#目录)

## 3. 路三: CDI —— 声明式注入

**关键转变: 注入不再需要 hook，容器运行时（containerd / docker / podman / cri-o）原生按 spec 做。**

CDI（Container Device Interface）= 一个 JSON/YAML 规范，一个文件描述一个「设备」:

```json
{
  "cdiVersion": "0.6.0",
  "kind": "nvidia.com/gpu",
  "devices": [{
    "name": "gpu-0",
    "containerEdits": {
      "deviceNodes": [{ "path": "/dev/nvidia0" }],
      "mounts": [{ "hostPath": "/usr/lib/.../libcuda.so.580", "containerPath": "..." }],
      "env": [{ "name": "NVIDIA_VISIBLE_DEVICES", "value": "gpu-0" }]
    }
  }]
}
```

本质: 把路一那二十多个手工挂载，固化成一个**可引用的声明文件**。

```
Pod 引用设备 nvidia.com/gpu=gpu-0
  → kubelet 经 CRI 的 cdi_devices 字段把设备名传给 containerd
    → containerd 读 /etc/cdi/ 等目录下的 spec（enable_cdi 默认 true）
      → 在 CRI 层展开为设备/挂载/env —— 走默认 runc，无需任何 nvidia handler
        → 容器内 CUDA 可用
```

**时序澄清: runc 对 CDI 一无所知**。注入发生在 runc 出场之前——
containerd 组装 bundle 时①发现 CDI 设备引用 →②读 spec →③把 containerEdits
合并进 OCI spec →④写好 config.json，**然后才** exec runc。runc 拿到的图纸
已经是改好的，它照常施工、从头到尾不知道 CDI 存在。

**与 hook 机制的本质区别**:

| | hook 机制（路二） | CDI 机制（路三） |
|---|---|---|
| 谁读需求/改图纸 | 替身（在 containerd 与 runc **之间**） | containerd 自己（调 runc **之前**） |
| 需要注册 handler | 是（nvidia-ctk configure） | **否**（enable_cdi 原生支持） |
| 「设备」的描述 | 隐式（包装器内部逻辑 + 环境变量） | 显式文件（可读、可校验、可审计） |
| 与 K8s 的接口 | RuntimeClass + device plugin | **DRA**（ResourceClaim）或 pod annotation |

**两代机制一行总结**:

```
hook:  改图纸的能力在【 containerd 外面 】的二进制里 → 要注册、要多一层
CDI:   改图纸的能力在【 containerd 里面 】（原生 enable_cdi）→ 零注册、少一层

图纸（config.json）和施工队（runc）在两条路里都没变。
这就是 CDI 是「路二的继任」而非并列方案的原因: 把注入从外挂变成了内建。
```

**依赖不是消失，是转移**——「CDI 后不再依赖 toolkit」要加限定。分时间点看:

| 时间点 | hook 模式 | CDI 模式（本集群） |
|---|---|---|
| spec 文件生成（一次性） | 不需要 spec | **toolkit 干的**（nvidia-ctk cdi generate，3.1）——依赖在这 |
| 容器创建（每次） | toolkit 替身介入 | **纯 containerd**，toolkit 零参与 |
| 容器运行 | runc | runc（不变） |

所以准确说法是: **CDI 把 toolkit 从「创建容器的必经之路」降级为「spec 的可能作者
之一」**——containerd 只认目录里的文件，谁写都行（手工 / toolkit / DRA driver），
toolkit 只是默认最方便的作者。真正完全脱离 toolkit 的路径是 spec 由 DRA driver
或手工提供（5.4 的正式路线）。

### 3.1 CDI spec 文件: 是什么、谁生成

**是什么**: 磁盘上的声明文件，登记可引用的设备名及其 containerEdits。
本集群的真实文件（见 3.2 时间线）: `/var/run/cdi/nvidia.yaml`，登记
`nvidia.com/gpu` 的三个名字（`0` / `GPU-82411d…` UUID / `all`），引用任何一个
就把对应注入项合并进容器。

**谁生成**（实测溯源，纠正一个想当然）: 不是 k8s device plugin——是
**nvidia-container-toolkit 1.17+ 自带的一对 systemd 单元**:

```
nvidia-cdi-refresh.path    ← 触发器: 监听 /lib/modules/*/modules.dep（驱动变化）
                             和 /usr/bin/nvidia-ctk（toolkit 安装/升级）
        ▼ 变化即触发
nvidia-cdi-refresh.service ← oneshot:
                             1. nvidia-ctk system create-device-nodes（确保控制设备在）
                             2. nvidia-ctk cdi generate（扫描宿主机，生成 spec）
                             3. 写 NVIDIA_CTK_CDI_OUTPUT_FILE_PATH=/var/run/cdi/nvidia.yaml
```

**这套 systemd 机制的原理**——path 单元 + oneshot 服务是「事件驱动刷新」的经典模式:

- `.path` 单元: systemd 用 inotify 监听路径，文件一变就拉起配对的 `.service`
  ——**常驻的不是脚本而是 systemd 自己**，零轮询
- `.service` 是 `Type=oneshot`: 跑完就退不留进程; `Restart=on-failure` 兜底
- 触发点选得讲究: `modules.dep` 变 = 驱动装卸了; `/usr/bin/nvidia-ctk` 变 =
  toolkit 装了/升了——**恰好是「CDI spec 可能过期」的两种时刻**
- 输出路径可用 `/etc/nvidia-container-toolkit/nvidia-cdi-refresh.env` 覆盖

时间线实证: `gpu-node-setup.sh` apt 安装 toolkit → 04:17:07 path 单元触发 →
04:17:08 spec 生成——比 device plugin Pod 启动（04:17:35）早 27 秒，
与「plugin 生成」的假说不符。

**能生成 spec 的不止一家**: 手工写、`nvidia-ctk cdi generate`（本集群路径）、
device plugin 的 CDI annotation 模式、DRA driver（5.4 会用到）——
**containerd 只认目录里的文件，不关心作者**。

### 3.2 Docker 的两种「注册」方式（本集群实测）

**老式——runtime 注册（Docker < 28 的唯一方式）**，写 `/etc/docker/daemon.json`:

```json
{
  "runtimes": {
    "nvidia": { "path": "/usr/bin/nvidia-container-runtime" }
  }
}
```

`nvidia-ctk runtime configure --runtime=docker` 生成这个文件，之后 `--runtime=nvidia`
或 `--gpus`（依赖 default-runtime=nvidia）走 hook 包装器。

**新式——Docker 28+/29 原生 CDI**。本节点（AI/ML 镜像 + docker 29.1.3）实际是这种状态:

```
实测证据（rs-nyc2-k8s2-h100x1）:
  /etc/docker/daemon.json                  → 不存在（老式注册为空）
  docker info Runtimes                     → 只有 runc/crun，没有 nvidia
  docker info CDI                          → spec directories: /etc/cdi, /var/run/cdi ✓
  /var/run/cdi/nvidia.yaml                 → 存在（3.1 的 systemd 单元生成）
  docker run --device nvidia.com/gpu=all   → H100 直接可用（默认 runc，零注册）
```

`--gpus all` 与 `--device nvidia.com/gpu=all` 都解析为 CDI 设备——不需要 daemon.json、
不需要 runtime 注册。

**这修正了一个想当然**: AI/ML 镜像上 `docker run --gpus all` 开箱即用，表面看像
「docker 侧 hook 已配好」，实测证明不是——是 **Docker 29 原生走 CDI**，而前提是
镜像预装 toolkit → `nvidia-cdi-refresh` systemd 单元在安装那一刻就生成了 spec。

### 3.3 一个节点、两条注入路径并存

```
Docker（29）          → 路三 CDI（原生，零注册）                ← --gpus 实测走这条
containerd（K8s 用）  → 路二 hook（gpu-node-setup.sh 注册）     ← qwen Pod 走这条
同一台机器、同一张卡，互不干扰。
```

这正是 5.4 实验的核心教材: hook 机制（RuntimeClass → nvidia-container-runtime）
与 CDI（`cdiDevices` 字段 → 运行时原生注入）的对照，两版 config.json 已 diff 完成
（见 `qwen-config-dra-annotated.md`）。

[⬆ 返回目录](#目录)

## 4. 三条路一条线看

```
路一（手工）              路二（hook 自动化）              路三（声明式，运行时原生）
docker 挂载二十项     →   nvidia-container-runtime     →   CDI spec + 运行时原生注入
                          把手工变成自动                   把「自动」变成「可见、标准、可移植」
                          配 device plugin 分配           配 DRA 分配（spec 由驱动生成）

问题不变: 设备 + 驱动库 + env 怎么进容器
变的是:   谁知道挂载细节 → 谁来做注入 → 描述是否标准化
```

[⬆ 返回目录](#目录)

## 5. 本集群的安排（对应实验）

| 阶段 | 机制 | 状态 |
|------|------|------|
| 3.5 device plugin baseline | 路二 hook（runtimeClassName: nvidia） | 已部署运行（qwen 双端点即此） |
| Docker `--gpus` | 路三 CDI（Docker 29 原生） | 已实测（见 3.2） |
| 5.4 CDI 实验 | 路三 CDI + NVIDIA DRA driver | **已完成 ✅**——双路并列运行，config.json diff 完成 |

**5.4 已验证**（实测）:
- **同一个 GPU Pod 不经过 nvidia runtimeHandler 也能用卡**——H200 走 DRA 路
  （ResourceClaim → CDI spec → containerd 原生展开），vLLM 正常推理
- H100（hook 路）54 NVIDIA mounts vs H200（CDI 路）**53 mounts**——殊途同归
  （唯一差异: hook 版多一个 toolkit 签名文件）
- 详见 `qwen-config-dra-annotated.md`（两版 config.json 对照分析）

这正是「注入问题的两代解法」实验的完整闭环。

[⬆ 返回目录](#目录)
