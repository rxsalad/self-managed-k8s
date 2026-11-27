# qwen 容器的 OCI config.json —— 带注释全文

> 实物来源: qwen3-8b-h100 Pod 的 vLLM 容器（fe2dec8ee…），H100 节点运行中的 bundle。
> 理论: `oci-spec.md`; 注释为 `//`（jsonc 风格，便于阅读，非合法 JSON）。过长的值用 … 截断（完整版见 qwen-config.json）。
> 挂载列表只保留代表性条目——71 个里 54 个是 NVIDIA 注入，逐条意义相同。
>
> 用途: ① 对照 oci-spec.md 第 6 节字段呼应表; ② **5.4 实验的对照组**——
> DRA/CDI 版 GPU 容器就绪后抓取同样文件与本份 diff，hook vs CDI 注入的图纸差异直接可见;
> ③ 记忆锚点: 71 mounts 中 54 个是 NVIDIA 的。

```jsonc
{
  // OCI runtime 规范版本——runc 按此版本解析本文件
  "ociVersion": "1.3.0",

  // ─────────────────────────────────────────────
  // process: 容器里跑什么进程（图纸的"心脏"）
  // ─────────────────────────────────────────────
  "process": {
    "user": {"uid": 0, "gid": 0, "additionalGids": [0, 44, 992]},   // 容器内 uid/gid（root）+ additionalGids
    "args": [
      "vllm",
      "serve",
      "--model",
      "Qwen/Qwen3-8B",
      "--tensor-parallel-size",
      "1",
      "--host",
      "0.0.0.0",
      "--port",
      "8000"
    ],
         // ↑ vLLM 启动命令——正是 qwen.yaml 里 container.args 的落点
    "cwd": "/vllm-workspace",
    "env": [
      "PATH=/usr/local/cuda/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
      "HOSTNAME=qwen3-8b-h100-0",
      "NVARCH=x86_64",
      "NVIDIA_REQUIRE_CUDA=cuda>=12.9 brand=unknown,driver>=535,driver<536 brand=grid,driver>=535,driver<53…",
      "CUDA_VERSION=12.9.1",
      "NVIDIA_VISIBLE_DEVICES=all",
      "NVIDIA_DRIVER_CAPABILITIES=compute,utility",
      "NVIDIA_VISIBLE_DEVICES=void",   // 注意: 与上一段 all 同为镜像层 ENV（见下方注释）
      "HF_HOME=/models/hf",
      "KUBERNETES_SERVICE_HOST=10.96.0.1",
      "KUBERNETES_SERVICE_PORT=443",
      /* …共 39 条 */
    ],
      // ↑ 值得认的几条（已对照 qwen-config.json 实物核实）:
    //   NVIDIA_VISIBLE_DEVICES 出现两次且【都在镜像层 ENV 段】——实物第 7 条 all、
    //   第 20 条 void（vLLM 镜像继承的 NVIDIA 基础镜像带 all，构建时又设了 void;
    //   Pod 注入的 HF_HOME 从第 21 条才开始，可作分段证据）。生效的是 all: env 数组
    //   有重复时取第一条匹配（getenv 从头扫描），nvidia hook 同样按前面的 all 注入;
    //   DRIVER_CAPABILITIES=compute,utility 决定注入哪些库（计算+工具）;
    //   HF_HOME=/models/hf 指向 NFS PVC; KUBERNETES_* 是 apiserver 自动注入（flannel.md 6.3）
    "capabilities": { … },   // 特权白名单（本容器 privileged，接近全开）
    "rlimits": [ /* … 0 条 */ ],
    "noNewPrivileges": true
  },

  // ─────────────────────────────────────────────
  // root: 以哪个目录为世界
  // ─────────────────────────────────────────────
  "root": {"path": "rootfs"},   // rootfs 路径; readonly=false → 有可写层

  // ─────────────────────────────────────────────
  // mounts: 71 个挂载——54 个是 NVIDIA 注入（gpu-injection.md 的实证）
  // ─────────────────────────────────────────────
  "mounts": [
    // ── ④ 容器基础设施 —— Linux 标准挂载
    { "destination": "/proc", "type": "proc",
      "source": "proc", "options": ["nosuid", "noexec", "nodev"] },
    { "destination": "/dev", "type": "tmpfs",
      "source": "tmpfs", "options": ["nosuid", "strictatime", "mode=755", "size=65536k"] },
    { "destination": "/sys", "type": "sysfs",
      "source": "sysfs", "options": ["nosuid", "noexec", "nodev", "ro"] },
    { "destination": "/dev/pts", "type": "devpts",
      "source": "devpts", "options": ["nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620", "gid=5"] },
    // … 另 6 个

    // ── ③ qwen.yaml 里声明的卷（NFS 模型盘 + dshm）
    { "destination": "/models", "type": "bind",
      "source": "/var/lib/kubelet/pods/ce27bc30-17f7-460c-961c-de…", "options": ["rbind", "rprivate", "rw"] },
    { "destination": "/dev/shm", "type": "bind",
      "source": "/var/lib/kubelet/pods/ce27bc30-17f7-460c-961c-de…", "options": ["rbind", "rprivate", "rw"] },

    // ── ② K8s 注入 —— SA 凭据、hosts、hostname
    { "destination": "/etc/hosts", "type": "bind",
      "source": "/var/lib/kubelet/pods/ce27bc30-17f7-460c-961c-de…", "options": ["rbind", "rprivate", "rw"] },
    { "destination": "/etc/hostname", "type": "bind",
      "source": "/var/lib/containerd/io.containerd.grpc.v1.cri/sa…", "options": ["rbind", "rprivate", "rw"] },
    { "destination": "/etc/resolv.conf", "type": "bind",
      "source": "/var/lib/containerd/io.containerd.grpc.v1.cri/sa…", "options": ["rbind", "rprivate", "rw"] },

    // ── ① NVIDIA 注入 ×54 —— runtimeClassName:nvidia 的产物
    //    （libcuda/libnvidia-ml/nvidia-smi 等，清单同构只列代表）
    { "destination": "/run/nvidia-persistenced/socket", "type": "",
      "source": "/run/nvidia-persistenced/socket", "options": ["nosuid", "nodev", "rbind", "rprivate", "noexec"] },
    { "destination": "/usr/bin/nvidia-cuda-mps-control", "type": "",
      "source": "/usr/bin/nvidia-cuda-mps-control", "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"] },
    { "destination": "/usr/bin/nvidia-cuda-mps-server", "type": "",
      "source": "/usr/bin/nvidia-cuda-mps-server", "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"] },
    { "destination": "/usr/bin/nvidia-debugdump", "type": "",
      "source": "/usr/bin/nvidia-debugdump", "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"] },
    { "destination": "/usr/bin/nvidia-persistenced", "type": "",
      "source": "/usr/bin/nvidia-persistenced", "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"] },
    { "destination": "/usr/bin/nvidia-smi", "type": "",
      "source": "/usr/bin/nvidia-smi", "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"] },
    // … 另 50 个同类（驱动库版本 580.196.07 系列）

  ],

  // ─────────────────────────────────────────────
  // hooks: 生命周期钩子（本容器无自定义钩子）
  // ─────────────────────────────────────────────
  "hooks": { /* 共 8 条预启动类钩子 */ },

  // ─────────────────────────────────────────────
  // annotations: 容器元数据
  // ─────────────────────────────────────────────
  "annotations": {
    "io.kubernetes.cri.container-name": "vllm",
    "io.kubernetes.cri.container-type": "container",
    "io.kubernetes.cri.image-name": "vllm/vllm-openai:v0.21.0-cu129-ubuntu2404",
    "io.kubernetes.cri.sandbox-id": "5306e494da14772dbe3015193fd3f62ee95703fce0acde6c7f…",
    "io.kubernetes.cri.sandbox-name": "qwen3-8b-h100-0",
    "io.kubernetes.cri.sandbox-namespace": "default",
    "io.kubernetes.cri.sandbox-uid": "ce27bc30-17f7-460c-961c-de6cfb6747db",
  },
      // ↑ 记录了镜像、容器 ID、Pod 等映射——CRI/OCI 世界的溯源信息

  // ─────────────────────────────────────────────
  // linux: 隔离与限制的核心（node-setup.sh 各配置的落点）
  // ─────────────────────────────────────────────
  "linux": {
    "namespaces": [ pid, ipc, uts, mount, network, cgroup ],
        // ↑ 6 个 namespace——容器隔离的本质（oci-spec.md 第 1 节）
    "cgroupsPath": "kubepods-burstable-podce27bc30_….slice:cri-containerd:…",
        // ↑ SystemdCgroup=true 的落点: kubelet 与 containerd 操作同一棵树的那行字符串
        //   路径里的 burstable = QoS 等级（qwen.yaml 只写 request 部分资源 → Burstable 而非 Guaranteed）
    "devices": [
      { "path": "/dev/nvidia0", "type": "c", "major": 195, "minor": 0 },
      { "path": "/dev/dri/card1", "type": "c", "major": 226, "minor": 1 },
      { "path": "/dev/dri/renderD129", "type": "c", "major": 226, "minor": 129 },
      { "path": "/dev/nvidia-modeset", "type": "c", "major": 195, "minor": 254 },
      { "path": "/dev/nvidia-uvm", "type": "c", "major": 237, "minor": 0 },
      { "path": "/dev/nvidia-uvm-tools", "type": "c", "major": 237, "minor": 1 },
      { "path": "/dev/nvidiactl", "type": "c", "major": 195, "minor": 255 },
    ],
        // ↑ 设备白名单 ×7: /dev/nvidia0 + 控制设备（nvidiactl/uvm）——
        //   cgroup v2 无 devices controller，runc 以 eBPF 放行这些设备
    "resources": { /* CPU/内存限制: qwen.yaml request/limit 的落地，cgroup v2 写法 */ },
    "uidMappings": [ /* … 0 条 */ ],
    "seccomp": { … },   // 系统调用过滤
    "maskedPaths": [ … ], "readonlyPaths": [ … ]
  }
}
