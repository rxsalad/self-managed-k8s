# CRI 实验（kubelet ↔ containerd）

> 对应 `basic2.md` 5.1。理论背景: `../concepts/oci-spec.md`（CRI 之下的 OCI 世界）。
> 可复现资产: `demo-manual-pod.sh`（实验 B，crictl 层）+ `demo-runc.sh`（实验 C，runc 层）。

## CRI 是什么（导言）

CRI（Container Runtime Interface）一句话: **kubelet 与容器运行时之间的
gRPC 插件接口标准**——K8s 只定义「我需要你提供哪些能力」，不管谁来实现。

```
为什么会有它:
2015~2021: kubelet 内置 dockershim（专门适配 Docker 的垫片）——每加一个
           新运行时就得改 kubelet 源码，耦合死了
2016:      提出 CRI——kubelet 只对接口编程（依赖倒置: 不是 K8s 适配运行时，
           而是运行时适配 K8s）
1.24:      dockershim 移出 kubelet，CRI 成为唯一通道
```

它是一份 protobuf 定义的 gRPC 服务规范，就两类服务:

| 服务 | 方法族（本 README 实验全摸过） |
|------|------|
| RuntimeService | RunPodSandbox / CreateContainer / StartContainer / ExecSync…（实验 B 的 runp/create/start/exec） |
| ImageService | PullImage / ListImages…（crictl pull/images） |

核心抽象三个: **PodSandbox（pause 容器）、Container、Image**——
实验 B 手工驱动的就是这个模型。客户端与服务端:

```
kubelet ──┐
          ├─ 都是 CRI 客户端 ─> gRPC socket ─> containerd（CRI 服务端）
crictl ───┘                                        │
                                                  └─ shim → runc（OCI 世界，已无 CRI 概念）
```

实验 B 的全部意义: **手工复刻 Pod 成功 = kubelet 只是普通客户端**;
实验后的认知修正也发生在 CRI 层: **CNI 的执行点在 CRI 实现内部**
（RunPodSandbox 里做网络——四大接口里唯一「寄生在 CRI 里」的）。
完整接口宿主地图见 `../basic2.md` 5.0。

## 目录

- [0. 工具准备](#0-工具准备)
- [1. 实验 A: 三层对照](#1-实验-a-三层对照)
- [2. 实验 B: 手工复刻 Pod（crictl 直连 containerd）](#2-实验-b-手工复刻-podcrictl-直连-containerd)
- [3. 一条链上的角色: containerd、shim、runc、pause](#3-一条链上的角色-containerdshimruncpause)
  - [3.1 三层角色总图](#31-三层角色总图)
  - [3.2 pause 容器 vs shim](#32-pause-容器-vs-shim)
  - [3.3 shim 的独立性与进程定位（实测）](#33-shim-的独立性与进程定位实测)
  - [3.4 容器的死亡分工（PID 1 之死）](#34-容器的死亡分工pid-1-之死)
  - [3.5 与 GPU 注入的联系](#35-与-gpu-注入的联系)
- [4. 实验 C: runc 直接跑容器](#4-实验-c-runc-直接跑容器)
- [5. 事故与救援档案](#5-事故与救援档案)

---

## 0. 工具准备

`apt install cri-tools`（crictl v1.36.0，注意包名不是 kubernetes-crictl）;
`/etc/crictl.yaml` 固定 endpoint:

```yaml
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
```

## 1. 实验 A: 三层对照

同一个容器（qwen3-8b-h100 的 vLLM，fe2dec8ee…）在三个视图下:

```
kubectl get pod        → Pod 视角: Ready/IP/AGE…（控制面对象）
crictl ps              → CRI 视角: id + podSandboxId + state（运行时对象）
ctr -n k8s.io c ls     → containerd 原生视角: id + image + runtime（最底层）
```

三层抽象的实体对照: kubectl 看到的是 Pod 对象（API），crictl 看到的是 CRI
容器（sandbox + 容器两级），ctr 看到的是 containerd 的任务——同一条链上
三个高度的镜头。

[⬆ 返回目录](#目录)

## 2. 实验 B: 手工复刻 Pod（crictl 直连 containerd）

核心认知: **kubelet 只是 CRI 的一个客户端**，crictl 是另一个——手工创建
sandbox + 容器完全可行（`demo-manual-pod.sh` 一键复现）。踩了四个坑，每个都是知识点:

1. **cgroupParent 的位置与格式**: 字段在 sandbox config 的 `linux` 节内
   （顶层放会被静默忽略）; 值必须**只传 slice 名**（`kubepods-besteffort.slice`）——
   kubelet 就是这么传的，`:` 后面的 `cri-containerd:<id>` 是 containerd 自己拼的。
   手工传三段格式 → containerd 再拼一次 → systemd 拒绝（Invalid unit name）。
2. **crictl create 需要三个参数**: `crictl create <sandbox> <container.json> <sandbox.json>`
   （pod-config 不是可选的）。
3. **kubelet GC 会秒回收手工 sandbox**（~10-60 秒）: kubelet 的容器垃圾回收
   把「apiserver 里不存在的 Pod」当孤儿清理——手工 Pod 生命周期只有几十秒，
   观测要一气呵成。
4. **systemd cgroup driver 的格式校验是活的**: 缺 cgroupParent 时 containerd
   回退 cgroupfs 路径（`/k8s.io/<id>`）→ runc 直接拒绝——SystemdCgroup=true
   那行配置的现场证据。

**手工 Pod 成功样本**（k8s1 实测）:

```
sandbox: ee525e14329f…  container: 6ac6e9b34965…
容器内:  eth0 10.244.1.66/24  ← 有 IP！（见下面认知修正）
cgroupsPath: kubepods-besteffort.slice:cri-containerd:6ac6e9b34965…
             ↑ 与 qwen 的 kubepods-burstable-pod… 同构——SystemdCgroup 落点实证
```

### 认知修正: containerd 2.x 自己调 CNI（不是 kubelet）

预期: 手工 Pod 不经过 kubelet → 没人调 CNI → 只有 lo。实测: **eth0 + IP 都有**。
追查 containerd 日志: RunPodSandbox 里加载了 `/etc/cni/net.d/10-flannel.conflist`
的完整配置并执行——**CNI 发生在 containerd 的 CRI 插件内部**。

```
旧认知（dockershim 时代）: kubelet 调 CNI 插件
实测（containerd 2.x）:    RunPodSandbox → containerd 自带 CNI 库 → flannel 插件
                           （kubelet 只是传 sandbox 配置的客户端）
```

这个修正同步到了 flannel.md 第 2 节和 basic1.md 3.3。

[⬆ 返回目录](#目录)

## 3. 一条链上的角色: containerd、shim、runc、pause

### 3.1 三层角色总图

```
containerd（常驻守护进程）
  │  管: 镜像拉取与分层存储（image-spec/content store）、快照组装（overlayfs）、
  │      CRI 服务、CNI 网络接入、生成 bundle（config.json + rootfs）
  │  不管: 创建容器进程本身
  │
  ├─ 每个 Pod（sandbox）fork 一个 containerd-shim-runc-v2（每 Pod 一个养父进程）
  │    │  管: Pod 内全部容器（pause + 业务容器）进程的 stdio（FIFO）、退出状态上报、
  │    │      让容器脱离 containerd 守护进程独立存活（containerd 重启容器不死）
  │    │
  │    └─ shim 进程 fork+exec runc create/start…（每次操作拉起一次 runc CLI）
  │         runc: clone(带 namespace flags)、写 cgroup、pivot_root、exec——干完即退
  │         ←—— oci-spec.md 第 1 节的「受控进程」就是 runc 创建的（../concepts/oci-spec.md）
  │         物证: 审计日志里 shim 的子进程 proctitle =
  │         "runc --root /run/containerd/runc/k8s.io --log …"（每次操作一条）
  │
  └─ 容器进程（runc 转身离场后，由 shim 收养）
```

职责一句话: **containerd 是管家（镜像→bundle→调度创建），runc 是施工队
（按 config.json 施工、建完即退），shim 是养父（Pod 一生的爹，负责 IO 和善后）**。
证据就在节点上: `ps aux | grep shim`——每 Pod 一个 shim 进程（命令行 `-id`
是 sandbox/pause 容器的 ID）; `/run/containerd/io.containerd.runtime.v2.task/k8s.io/<容器ID>/`
下就是 containerd 写的图纸（config.json，qwen-config.json 的来源）+ rootfs 实体。

### 3.2 pause 容器 vs shim——不同层，别混淆

`registry.k8s.io/pause:3.10.1`（node-setup.sh 里 containerd 配置的
sandbox_image）是**每个 Pod 的第一个容器**，里面只有 /pause 一个无限 sleep
的程序——它的意义是**占住 Pod 的所有 namespace**:

```
Pod 创建（RunPodSandbox）:
  ① 先跑 pause 容器 → 持有 net/ipc/uts（并作为 Pod 级 pidns 的 init）
  ② 业务容器 join 这些 namespace（pidns 默认例外，见下）
  → vLLM 崩了重建，网络栈（IP 等）不丢——「容器重启不影响 Pod」
    （infra container 模式）
```

进程树上两者互补:

```
PID 1 (systemd)
└── containerd-shim-runc-v2   ← 宿主机进程: 管「进程生命周期」
    ├── /pause                ← pause 容器: 管「Pod 的 namespace」
    └── vllm 等业务容器进程（活在 pause 的 net/ipc namespace 里，pidns 默认独立）
```

**一层管进程（shim），一层管命名空间（pause），互补而非对应**。
精确边界（NSpid 实测，h100）: pause 与业务容器**共享** net/ipc/uts
（pause 持有、业务 join）; **PID namespace 默认不共享**——每个业务容器有
自己独立（嵌套在 Pod pidns 内）的 pidns，业务进程是**自己 pidns 的 PID 1**
（vllm: NSpid `27126 1`，kubectl exec 进去看不到 pause）; 只有
`shareProcessNamespace: true` 才共享进程视图。

由此修正信号语义: K8s 业务进程同样是 pidns 的 PID 1 → TERM 是否生效
**取决于业务进程有没有 TERM handler**——vllm（python）有 → 优雅退出;
无 handler 的（busybox sleep）→ TERM 被内核丢弃 → 等
`terminationGracePeriodSeconds` 超时 → SIGKILL。**这才是优雅退出与宽限期
的真正机制**，与 pause 无关（实验 C 观测 6a 的裸容器是同一内核规则的
无宽限期版本）。

另一个呼应: qwen-config.json 注解里的 `sandbox-id: 5306e494…` 就是
qwen Pod 的 pause 容器 ID。

### 3.3 shim 的独立性与进程定位（实测）

**独立性的三个手段**（k8s1 实测: shim PID=1400，PPID=1，containerd PID=874 活着）:

```
containerd ──fork+exec──> shim 首进程（此刻 PPID=containerd）
                            │  启动序列中的「自我孤儿化」步骤（父退出，init 收养）
                            ▼
                          PPID=1，独立进程组，通信走 socket
```

| 手段 | 作用 | 语义细节 |
|------|------|----------|
| 孤儿化（PPID→1） | containerd 退出不向它发任何信号 | exec 只替换映像**不改 PPID**——PPID=1 只能来自「父亲退出、init 收养」; 孤儿化是刻意的一步 |
| 独立进程组（Setpgid） | 组信号（终端 Ctrl-C 等）不波及 | |
| 通信走 socket 而非管道 | containerd 重启后**重连**即恢复管理 | 参数实测: `-namespace k8s.io -id <sandboxID> -address …`（命令行参数，非环境变量）; 每个 Pod 目录下有独立 socket |

反面对照: `PR_SET_PDEATHSIG`（父死子亡）containerd 对 shim **刻意不用**，
对 runc 创建的容器进程**用**（shim 死容器陪葬）——分层设计:
「containerd 死 → 容器活」，但「shim 死 → 容器死」。生产价值:
**升级/重启 containerd 不中断任何容器**。

**containerd-shim-runc-v2 的进程定位——三条实测**（k8s1/h100）:

1. **containerd-shim-runc-v2 运行在 Host 的缺省 namespace**: shim 与宿主
   PID 1 的 namespace inode 完全相同（pid/mnt/net 逐项一致）——验证:
   `readlink /proc/<shim>/ns/{pid,mnt,net}` 对比 `/proc/1/ns/`。
   shim 不进任何容器 namespace，站在 Host 世界里托管。
2. **每个 Pod（sandbox）一个 containerd-shim-runc-v2，不是每个容器一个**:
   h100 上 4 个 Pod 恰好 4 个 shim 进程，命令行 `-id` 是 sandbox（pause）
   容器的 ID; qwen Pod 的 shim（26244）子进程表同时挂着 /pause（26276）
   和 vllm（27126）——**一个 containerd-shim-runc-v2 是整个 Pod 所有进程的
   直接父进程**。（纠错: 曾误记「每容器一个 shim」——那适用于裸 containerd
   任务，CRI 插件按 sandbox 复用同一个 shim。）
3. **exec 进去的进程也归 containerd-shim-runc-v2 收养**: shim 是
   subreaper——`kubectl exec`（CRI ExecSync → shim 调 runc exec）留下的
   孤儿进程由 shim 接管，所以 exec 会话的进程也是 Pod shim 的子进程;
   对照 demo-runc.sh 裸容器场景（无 shim），exec 出来的进程 PPID=1
   （宿主 init 收养）——有无 shim 的收养行为差异一目了然。

一句话: **containerd-shim-runc-v2 = Pod 的进程树之根**（Host namespace 里的
常驻养父），Pod 的「进程生命周期」全部托付给它——它是常驻的进程面担当
（fork runc 是它、收 exec 孤儿是它、上报退出状态也是它）。

### 3.4 容器的死亡分工（PID 1 之死）

实测: 容器 init（pidns 的 PID 1）被 kill 后，`runc exec` 进去的进程 1 秒内
随之消失——执行者是**内核**（pid namespace 的 init 退出时，内核 SIGKILL 该
namespace 所有残余进程——namespace 内核语义，不依赖任何用户态进程）。

| 谁 | 在 PID 1 死后干什么 |
|----|---------------------|
| **内核** | SIGKILL 该 namespace 内所有残余进程（exec 进去的命令就是这么死的） |
| **shim** | 收割 init 退出状态 → 上报 containerd → 清理运行时资源（FIFO/bundle，执行 runc delete） |
| **containerd CRI 插件** | CNI teardown（StopPodSandbox 时拆网络） |

再次印证: **网络不归 runc/shim 管**——runc 全程不做任何网络配置，
netns 是 CRI 层配好后写进 config.json 的，runc 只让进程 join 进去。

### 3.5 与 GPU 注入的联系（gpu-injection.md 三条路的落点，文件在 ../concepts/）

- 路二（hook）: 调 runc 的那一跳由 **shim 进程**执行（3.1: 每次 fork+exec）——
  runtimeClassName: nvidia 让它按配置改成 exec nvidia-container-runtime（替身），
  替身改完图纸再 exec 真正的 runc。插的位置就是「shim → runc」之间
- 路三（CDI）: containerd 在写 config.json 时就把注入合并进去，
  shim 照常 exec 原装 runc
- 两条路改变的都只是「runc 拿到的图纸」——runc 本身从头到尾没变过

[⬆ 返回目录](#目录)

## 4. 实验 C: runc 直接跑容器

用 `runc spec` 模板手写 config.json、亲手解包镜像层做 rootfs、`runc run -d`
跑起一个完整容器——全程零 containerd/CRI/kubelet（`demo-runc.sh` 一键复现）。
这是「容器 = 进程 + 控制清单」（`../concepts/oci-spec.md` 第 1 节）的终极实测。

**实测结果**（k8s1，busybox sleep 600）:

| 观测 | 结果 | 验证的命题 |
|------|------|-----------|
| runc list | runc-demo running, PID 12523 | runtime 视角 |
| **宿主 ps 直接可见** | `12523  1  sleep  sleep 600`（PPID=1） | **容器=普通进程** |
| namespace 对比 | 容器 4026532850 vs 宿主 4026531835（inode 不同） | 隔离=不同实体 |
| cgroup | `0::/user.slice/user-0.slice/runc-demo` | 限制落点（无 containerd 约束，cgroupfs 风格） |
| rootfs + config.json | 镜像层解包实体 + 3024 字节控制清单 | 图纸与实物 |
| **TERM 杀不死** | running 不变 | **namespace PID 1 丢弃无 handler 信号** |
| KILL 立死 | stopped | SIGKILL 不可丢弃 |
| **PID 1 死后 exec 进程消失** | exec 的 sleep 300 在 init 被 kill 后 1 秒内消失 | **内核 SIGKILL 全 namespace 残余进程**——清理者是内核不是 shim |

观测 6a 的教训是两次「假 bug」换来的黄金知识点: 容器进程是它 pid namespace 的
PID 1——内核丢弃「无 handler 的信号」，TERM 就这么被吞了（这也正是容器需要
tini/dumb-init 的原因）; 只有 SIGKILL（或 `runc kill`）有效。**K8s Pod 里业务
进程同样是自己容器 pidns 的 PID 1（3.2 的 NSpid 实测）**——TERM 优雅退出靠的是
业务进程自己装了 handler（vllm/python 有），没装的等 terminationGracePeriodSeconds
超时被 SIGKILL。同一内核规则，K8s 只是加了宽限期兜底。

**收尾之问: 手工跑 runc 时，谁扮演了 shim?**

答案是「两面论」——**你（操作者/脚本）是 shim 的「人肉控制面」**，
demo-runc.sh 的 7 个观测就是与 shim 完全相同的 runc 命令词汇表的手工重演:

| containerd 世界里自动发生 | 手工等价命令 |
|--------------------------|-------------|
| shim 调 runc create/start | `runc run` |
| ListPodSandbox / ContainerStatus | `runc list` / `runc state` |
| kubectl exec → ExecSync → runc exec | `runc exec` |
| StopPodSandbox → runc kill | `kill` / `runc kill` |
| RemovePodSandbox → runc delete | `runc delete` |

（你其实同时扮演了两层: kubelet 的决策（该起该停）+ shim 的执行（调 runc）。）

而 shim 的「**进程面**」（做父进程、管 stdio FIFO、subreaper 收养 exec 孤儿、
主动上报退出状态）无人接管——这些只有常驻进程能干，外部命令发起者永远做不了
（实测对照: 手工场景容器 init 和 exec 进程 PPID=1 归 systemd 收尸，状态靠
手工 runc state 查 = 把 shim 的「主动推送」退化成「人肉轮询」）。

```
控制面: 可以外包给人（命令谁都能发）
进程面: 只能由常驻进程做——shim 存在的全部理由
手工场景 = 控制面有人（你）、进程面真空 → 容器「能活但没人管」:
  活，靠内核原语自足（实验 C 证明）; 管，靠常驻进程站岗（shim 的意义）。
```

注意此前的一轮辨析: 说「shell 承担了 shim 功能」不成立——shell 的子进程是
runc 而非容器进程，runc 退出后容器 init 直接孤儿化归 systemd，父子关系无法
「继承」给 shell; 「操作者扮演 shim」只在控制面意义上成立。

[⬆ 返回目录](#目录)

## 5. 事故与救援档案（实验期间真实发生，本身就是教材）

1. **`crictl rmp -fa` 误删生产 sandbox**: 重试实验时清残留用了 `-fa`（全部），
   把 k8s1 上 kubelet 管的所有 Pod 杀了一遍——kubelet 的声明式调和 6 秒内全部
   自愈（Pod 控制器重建）。教训: **共享节点上清理必须 `--name` 过滤，-fa 是
   危险操作**; 也现场验证了「控制器调和」。
2. **k8s1 的 /bin 符号链接被反复删除**（原因最终未定）: 症状是 SSH 拒登
   （`User root not allowed because shell /bin/bash does not exist`）。
   排障与救援全程通过 K8s 自己完成（节点 SSH 失效）:
   - privileged Pod + hostPath `/` 检查宿主文件系统 → 定位 /bin 丢失
     （lib/lib64/sbin 链接都在，唯独 bin）
   - debug Pod 重建符号链接（`ln -s usr/bin /host/bin`）恢复 SSH
   - 链接在 ~1 分钟内被再次删除 → 发现是周期性行为（间隔 ~2 分钟）
   - 装 auditd（chroot + 临时 resolv.conf）+ `auditctl -w /bin` 取证:
     **规则在删除前 1 秒被定向移除**（先拆摄像头再动手）
   - `auditctl -e 2` immutable 锁定 + 重置顺序（先加规则再锁）→ 重启节点
     后 /bin 稳定存活，凶手未再现（归档为未定事件，可能与实验期间的
     systemd transient unit 混乱有关）

   学习点: debug Pod 是「节点 SSH 失效时的救援通道」（hostPath + chroot +
   nsenter 足以完成大部分运维）; auditd 是文件删除取证的标准工具;
   `-e 2` immutable 让规则无法被移除——代价是解锁要重启。

[⬆ 返回目录](#目录)
