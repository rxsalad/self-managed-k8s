# OCI 规范详解 —— 容器的「图纸」

> 配套文档: `gpu-injection.md`（GPU 注入——注入的靶点就是本文的 config.json）、
> `../basic1.md` 3.1/3.5（node-setup.sh 里的 cgroup / 驱动注入实操）。
> 回答: CRI 之下、runc 之上，那份决定容器一切的 JSON 到底长什么样。

## 目录

- [1. 本质: 容器 = 进程 + 控制清单](#1-本质-容器--进程--控制清单)
- [2. OCI: 两份规范与来历](#2-oci-两份规范与来历)
- [3. image-spec 详解: 镜像是分层的、可寻址的](#3-image-spec-详解-镜像是分层的可寻址的)
- [4. runtime-spec: bundle](#4-runtime-spec-bundle)
- [5. 实测: 本集群 qwen 容器的 config.json](#5-实测-本集群-qwen-容器的-configjson)
- [6. config.json 字段与本集群知识点的呼应](#6-configjson-字段与本集群知识点的呼应)
- [7. 在整条链里的位置](#7-在整条链里的位置)

---

## 1. 本质: 容器 = 进程 + 控制清单

**runtime-spec = 「怎么在一个受控环境下运行一个进程」的标准。**

容器没有虚拟机那样的「实体」——它就是一个普通 Linux 进程，只是出生时被套上了一整套控制; config.json 就是这套控制清单的标准格式:

```
config.json 的每一节 = 一种「受控」的维度:
  namespaces            → 看得见什么（隔离: 自己的 pid 表、网络栈、挂载点…）
  cgroups/resources     → 用得了多少（限制: CPU 份额、内存上限 → 超限 OOMKill）
  devices              → 碰得到哪些设备（白名单 → runtime 以 eBPF 放行）
  root / pivot_root    → 以哪个目录为世界（rootfs: 进程眼里 / 就是镜像内容）
  process              → 进程本体（argv/env/cwd/user）
  capabilities/seccomp → 能干哪些事（特权、系统调用过滤）
  hooks                → 生命周期各阶段还能插什么
```

`runc create` 干的事就是 `clone(带 namespace flags)` + 写 cgroup + `pivot_root` + `exec`——全是内核几十年前就有的原语，runtime 只是把这些原语的组合方式标准化了。

一秒验证: 在 GPU 节点 `ps aux | grep vllm`——vLLM 就是宿主机进程表里一个普通进程。「容器」从来不在进程表里，进程表里只有进程。

贯穿全套文档的推论: **所有容器技术的争论，本质都是「往这张清单里写什么、谁来写」**——CDI 往 mounts/devices 里写、SystemdCgroup 决定 cgroupsPath 那行谁维护、GPU 注入的路一手工写、路二替身写、路三运行时按 spec 展开。

[⬆ 返回目录](#目录)

## 2. OCI: 两份规范与来历

OCI（Open Container Initiative）= 2015 年 Docker 把容器格式捐出来成立的中立标准项目（Linux 基金会旗下，Docker/CoreOS/Google/IBM 等共建）。动机: 容器不能是任何一家的私有实现——格式必须是开放标准，否则生态被单一厂商锁死。

两份规范，正好对应容器的两个阶段:

| 规范 | 管什么 | 在本集群的体现 |
|------|--------|----------------|
| **image-spec** | 镜像怎么打包、寻址、验证（分层、manifest、digest） | `vllm/vllm-openai:v0.21.0-cu129-ubuntu2404` 镜像本身; containerd pull 按层下载 → 详见第 3 节 |
| **runtime-spec** | 容器怎么运行: config.json + rootfs 完整描述一个容器 | runc 拿着它创建容器进程; GPU 注入改的就是它 → 详见第 4 节起 |

记忆方式: **image-spec 管「怎么打包和分发」，runtime-spec 管「怎么跑起来」**。

[⬆ 返回目录](#目录)

## 3. image-spec 详解: 镜像是分层的、可寻址的

### 3.1 镜像的解剖: 四层引用链

```
index（manifest list / OCI image index）        ← 入口: 按架构选 manifest
  └─ manifest                                    ← 一份镜像的清单: 有哪些层、config 是谁
       ├─ config blob（JSON）                   ← 元数据: env、entrypoint、层顺序
       └─ layer blob × N（tar.gz）              ← 内容本体: 每层是一份文件系统增量
```

每一环都用**内容摘要（digest）**互相引用——`sha256:ee4aa708…` 就是 blob 内容本身的哈希。三个性质:

- **可验证**: 摘要对不上 = 内容被篡改/损坏，pull 直接失败
- **可去重**: 内容相同 = 摘要相同 = 只存一份（多镜像共享同一 base 层）
- **不可变**: 镜像「版本」本质是 digest; `v0.21.0` 标签只是 digest 的别名

### 3.2 本集群实测: vllm 镜像

```
ctr -n k8s.io image ls（rs-nyc2-k8s2-h100x1 实测）:
  vllm/vllm-openai:v0.21.0-cu129-ubuntu2404
  类型: application/vnd.docker.distribution.manifest.list.v2+json   ← 多架构 index
  digest: sha256:ee4aa708…      大小: 10.3 GiB
  平台: linux/amd64, linux/arm64                                     ← index 里两份 manifest

content store: 98 个 blob         ← 所有镜像的 层+config+manifest 的实体
overlayfs 快照: 87 个              ← 已解包、可组装的层（见 3.3）
```

### 3.3 层怎么变成 rootfs: overlayfs 组装

镜像层只是「文件系统增量」的堆栈，拼成容器 rootfs 靠 overlayfs
（node-setup.sh 第 1 步加载 overlay 模块就是为它）:

```
镜像层（解包后）:  layer1..layerN     ← 只读 lowerdir（共享、无副本）
容器启动时叠加:     upperdir + workdir ← 容器自己的可写层（snapshot 之一）
                     ↓ overlayfs 合并视图
容器看到的:        /（rootfs）        ← 写时复制: 改文件先拷进 upperdir
```

分层的全部意义: **十个容器用同一个镜像，磁盘上镜像层只有一份**，每个容器只付自己 upperdir 的代价。

### 3.4 两份规范在流水线上交接

```
registry 里的镜像（image-spec 世界: 只读、分层、按摘要寻址）
  → containerd pull: 按 digest 验证、逐层下载进 content store
  → 解包: 层 → overlayfs 快照（lowerdir 备好）
  → 容器启动: + upperdir → bundle 的 rootfs（runtime-spec 世界开始）
  → + config.json → runc 施工
```

镜像 = 冻结的模板; 容器 = 模板的运行实例（可写层 + 控制清单）。

[⬆ 返回目录](#目录)

## 4. runtime-spec: bundle

**容器 = bundle 目录**（一个 `config.json` + 一个 rootfs）。任何符合规范的 runtime（runc / crun / kata…）拿到同一个 bundle，创建出的容器行为完全一致——图纸标准化了，施工队随便换。

```
bundle/
├── config.json     ← 容器的完整描述（图纸本体）
└── rootfs/         ← 容器的根文件系统（镜像层组装而来，见 3.3）
```

runtime 的 CLI 也标准化了: `runc create <id>` / `start` / `delete` …
——这就是 nvidia-container-runtime 能当**替身**的根本原因: 它实现了同一套接口，
containerd 根本感知不到换过人（见 gpu-injection.md 路二的「替身而非拦截器」）。

[⬆ 返回目录](#目录)

## 5. 实测: 本集群 qwen 容器的 config.json

真实文件（非文档示例）——qwen3-8b-h100 Pod 的 vLLM 容器:

```
/run/containerd/io.containerd.runtime.v2.task/k8s.io/fe2dec8ee…/config.json
（fe2dec8ee… = kubectl describe pod 里看到的 Container ID）
```

```jsonc
{
  "ociVersion": "1.x",                          // 规范版本
  "process": {                                  // 容器里跑什么进程
    "args": ["vllm", "serve", "Qwen/Qwen3-8B", ...],
    "env": [...], "cwd": "/", ...
  },
  "root":     { "path": "rootfs", "readonly": false },
  "mounts":   [ /* 共 71 个 */ ],
  "hooks":    { ... },
  "annotations": { ... },
  "linux": {                                    // Linux 特有的隔离与限制
    "namespaces": [ /* net, pid, ipc, uts, mount, cgroup */ ],
    "cgroupsPath": "…kubepod.slice…",           // ← SystemdCgroup 的落点
    "devices": [                                // ← 设备白名单
      "/dev/nvidia0", "/dev/dri/card1",
      "/dev/dri/renderD129", "/dev/nvidia-modeset", "/dev/nvidia-uvm", ...
    ],
    "resources": { /* CPU/内存限制，cgroup v2 写法 */ }
  }
}
```

**最有说服力的数字: 71 个 mounts 中 54 个是 NVIDIA 注入的**
（libcuda.so.XXX、libnvidia-ml.so.1、nvidia-cuda-mps-control、
persistenced socket、nvidia-smi 二进制……）。

gpu-injection.md 三条路的实证: 路一要手工写这 54 项，路二由 nvidia-container-runtime 自动改图纸，路三由运行时按 CDI spec 的 containerEdits 展开——**殊途同归，靶点都是这份文件**。

[⬆ 返回目录](#目录)

## 6. config.json 字段与本集群知识点的呼应

| config.json 字段 | 对应的概念 | 本集群哪里讨论过 |
|---|---|---|
| `linux.cgroupsPath` | cgroup 树上的位置 | node-setup.sh 第 4 步: SystemdCgroup=true 让 kubelet 与 containerd 操作同一棵树，路径就在这行字符串上对齐 |
| `linux.resources` | CPU/内存限制 | node-setup.sh: cgroup v2（cgroup2fs），限制由内核 cgroup 子系统执行 |
| `linux.devices` | 设备白名单 | cgroup v2 无 devices controller，runtime 以 eBPF 放行（细节见下）; GPU 注入的设备清单就在这里 |
| `mounts`（54 个 NVIDIA） | 驱动库/工具注入 | gpu-injection.md 全文 |
| `linux.namespaces` | 容器隔离的本质 | ../basic2.md 5.2 CNI 实验: Pod netns 就是这里 net namespace 的实体 |
| `ociVersion` / runtime CLI | 替身可替换的前提 | gpu-injection.md 路二: nvidia-container-runtime 实现同一套 OCI 接口 |

**设备放行为什么落在 eBPF 上（一小段背景）**: cgroup v1 有专门的 devices
controller（白名单写成 `/sys/fs/cgroup/devices/...` 下的文件）; cgroup v2 统一层级时刻意
不收编它，改由 **BPF_PROG_TYPE_CGROUP_DEVICE** 程序接管——runc 在容器 cgroup 上
挂一个 BPF 程序，每次该 cgroup 里的进程 `open("/dev/xxx")` 时内核执行它，按
config.json `linux.devices` 的清单返回允许/拒绝。所以「设备白名单」在 v2 上的实体是:
**一段 BPF 字节码，挂着 cgroup 上，由内核在每次设备打开时调用**——5.4 CDI 实验
注入 `/dev/nvidia0` 时，最终生效的就是这条 BPF 规则。

**eBPF 本身一句话**: 在内核注册「经验证安全的小程序」，挂在某个挂载点上，
事件发生时被内核调用。三个精确化:

1. **「过滤」只是用途之一**: 通用形态是「事件驱动的内核内回调」——
   cgroup device 挂载点 = 过滤（open → 允许/拒绝）; XDP = 过滤/改包（DDoS 防护）;
   tracepoint/kprobe = 观测上报（BPF observability）; socket ops = 数据面加速（Cilium）。
   过滤只是其中一种返回值语义（ALLOW/DENY）。
2. **内核凭什么敢跑你塞的代码——验证器（verifier）**: 加载时静态分析，证明程序
   必定终止（有界循环）、不越界访问内存; 通过后 JIT 成原生指令，接近手写内核代码
   的速度。「一小段程序」的边界正是 verifier 画出来的。
3. **更大的背景——内核策略层可编程化**:
   iptables = 挂载点固定、语言固定（match/target）→ 声明式;
   eBPF = 挂载点任选、逻辑任意（过验证即可）→ 可编程。
   kube-proxy 的 iptables → Cilium 的 eBPF、v1 devices controller →
   BPF_PROG_TYPE_CGROUP_DEVICE，是同一场「声明式 → 可编程」迁移的两个片段。

[⬆ 返回目录](#目录)

## 7. 在整条链里的位置

```
K8s (Pod spec)                      ← kubectl/Helm 的世界
  │  CRI 协议（kubelet ↔ 运行时）
containerd                          ← K8s 与运行时之间的"翻译官"
  │  按 image-spec 组装 rootfs（overlayfs 快照层，第 3 节）
  │  按 runtime-spec 生成 config.json + bundle（第 4 节）
  │  ★ GPU 注入发生在这份 config.json 上:
  │     路二 hook: nvidia-container-runtime 改写 → runc
  │     路三 CDI: containerd 按 spec 展开 containerEdits → runc
runc                                ← 按 config.json 施工: clone(namespaces)、
  │                                   写 cgroup、放行设备、exec 进程
Linux kernel                        ← namespaces + cgroup + seccomp 真正生效
```

一句总结:

> **CRI 是 K8s 与运行时之间的协议，OCI 是运行时与内核之间的协议——
> config.json 是两代 GPU 注入机制共同的靶点，也是「容器即标准」的物理形态。**

[⬆ 返回目录](#目录)
