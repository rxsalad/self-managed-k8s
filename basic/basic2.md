# K8S集群搭建 —— 四大接口实验

> 前置: 集群已按 `basic1.md` 第 1~4 章就绪（4 节点 / Flannel / NFS PV / 双 GPU vLLM / Dashboard）。
> 每个实验 = 概念 → 动手 → 观测点 → 与其它接口的联系。实验环境信息见 basic1.md。

## 5.0 先备地图: 四个接口分别住在哪

四个接口的「宿主位置」不同——决定了每个实验的观测位置:

| 接口 | 谁的 gRPC/规范 | 宿主位置 | 实验时去哪观测 |
|------|--------------|---------|---------------|
| **CRI** | kubelet ↔ 运行时 | containerd 是服务端 | crictl 直连、containerd 日志 |
| **CNI** | 运行时 ↔ 网络插件 | **containerd 内部执行**（RunPodSandbox 里调插件——实测证实） | containerd 日志、节点网络对象 |
| **CDI** | 规范（非 gRPC） | **containerd 内部消费**（读 spec、改 OCI 图纸） | config.json 的 diff |
| **CSI** | kubelet ↔ 存储驱动 | **kubelet 直连，与 containerd 无关**! | kubelet 日志、节点挂载点 |

CSI 是那个例外: kubelet 调 CSI node plugin 把卷挂载到宿主路径，然后把「挂载
结果」作为 mounts 数组的一项经 CRI 传给 containerd——**containerd 只见到
CSI 的结果（一个挂好的目录），见不到它的过程**。

CDI 恰好是 CSI 的镜像对称: kubelet 经 CRI 的 `cdiDevices` 字段把设备名传给
containerd → containerd 按 CDI spec 文件展开注入到 config.json——
**过程全在 containerd 里，kubelet 只传名字**。

```
kubelet 手里握着三个「客户端身份」:
  ├── CRI 客户端 ──────> containerd
  │                      ├── CRI 服务端
  │                      ├── CNI 调用者（RunPodSandbox 里）
  │                      └── CDI 消费者（读 spec 改图纸）
  ├── CSI 客户端 ──────> CSI node plugin（与 containerd 无关!）
  └── 设备客户端（DRA，5.4）
```

---

### 5.1 CRI 实验（kubelet ↔ containerd）——已完成 ✅

完整实验记录与复现脚本: **[basic-labs/README-cri.md](basic-labs/README-cri.md)**
（`demo-manual-pod.sh` + `demo-runc.sh`）。

核心收获速览:
- 三层对照（kubectl / crictl / ctr）: 同一容器在三个抽象高度的镜头
- 手工复刻 Pod（crictl 绕过 kubelet）: 四个坑——cgroupParent 位置与格式、
  create 三参数、kubelet GC 秒回收孤立 sandbox、SystemdCgroup 格式校验
- **认知修正: containerd 2.x 在 RunPodSandbox 里自己调 CNI**（"kubelet 调 CNI"
  是 dockershim 时代旧知识; 手工 Pod 也有 eth0/IP 为证）
- 实验 C（runc 直接跑）: 「容器 = 进程 + 控制清单」终极实测——宿主 ps 直接
  可见、**PID 1 丢弃无 handler 信号（TERM 被吞，tini/dumb-init 存在的原因）**、
  KILL 立死、PID 1 死后内核 SIGKILL 全 namespace 残余
- **一条链上的角色**: containerd 管家 / runc 施工队（建完即退）/ shim 养父
  （**每 Pod 一个**、host namespace、subreaper 收养 exec 孤儿、孤儿化独立于
  containerd 重启）/ pause 管 namespace（**PID ns 默认不共享**——业务进程是
  自己 pidns 的 PID 1，TERM 优雅退出靠业务自带 handler，宽限期机制由此而来）
- **谁在执行**: mount 是 CSI 驱动、bind mount 是 runc——kubelet 只发号施令
- 事故档案: `crictl rmp -fa` 误删与 kubelet 6 秒自愈; k8s1 /bin 符号链接
  反复删除事件（debug Pod 救援 + auditd 取证，未定事件归档）

### 5.2 CNI 实验（手写最小插件）——已完成 ✅

完整实验记录与复现资产: **[basic-labs/README-cni.md](basic-labs/README-cni.md)**
（`mycni` 插件 + `demo-cni.sh` 驱动脚本）。

核心收获速览:
- CNI 不是 gRPC——是「无状态插件二进制 + stdin/stdout 契约」: 配置进 stdin、
  Result JSON 出 stdout（Pod IP 就是它的回声）、命令走环境变量;
  四大接口里唯一的「非服务」（fork+exec 而非 gRPC）
- 手写 mycni（bridge+veth+IPAM）跑通 ADD/DEL/CHECK/VERSION 四条命令，
  两个 netns 互通、桥上 tcpdump 亲眼看 L2 交换
- **调用链进程级解剖（抓现行）**: flannel 插件是 **containerd 的子进程**
  （PPID 实测）; delegate 下游（bridge/portmap）是 flannel 的子进程
- **毫秒级顺序铁证**: 建 netns → CNI ADD → 才连接 shim（CNI Result 与
  shim 连接同一毫秒）——「网络配好后 runc 才接生」; hostNetwork Pod
  跳过 CNI（日志只有 shim 连接行）
- **所有工具站在 host 世界**: 插件/shim/runc 全在 host namespace（runc 靠
  clone 让孩子出生在目标 ns，不是搬进去）; runc 到场时网络完全就绪
- 真实世界级踩坑: `ip -n` 只认名字不认路径（CNI_NETNS 是绝对路径）

### 5.3 CSI 实验（NFS + S3 双驱动）——已完成 ✅

完整实验记录与复现资产:
**[basic-labs/README-csi.md](basic-labs/README-csi.md)**（NFS 与 S3 合并版）
+ `basic-labs/storageclass-nfs-csi.yaml` + `basic-labs/example-csi.yaml` + `basic-labs/example-s3.yaml`。

核心收获速览:
- CSI 部署形态是「sidecar 集群」: 每个 sidecar 只 watch 一种资源
  （provisioner→PVC / attacher→VolumeAttachment / registrar→注册 CSINode）——
  存储运维被拆成一群自动控制循环，无人需要改 kubelet
- **动态供给实测**（~260ms）: StorageClass+PVC → provisioner 日志的
  Provisioning→CreateVolume→PV 生成 → NFS/S3 上自动出现实体——
  **没有调用链，只有观察者接力**（watch 推送 → provisioner 认领 →
  驱动建实体 → pv-controller 翻 Bound）
- **两种后端、同一接口**: NFS（内核 mount）和 S3（用户态 GeeseFS FUSE）
  收到 kubelet **完全相同的指令**（NodePublishVolume）——接口统一性建立在
  允许底层实现完全不同的前提上
- **S3 的 singleBucket 模式**: 所有 PVC 在已有 bucket 下创建 prefix
  （与 NFS 子目录同构）; 默认模式是每个 PVC 一个独立 bucket
- **CSI 凭据传递两种模式**: NFS 直接传参数（无认证）; S3 走 Secret 引用
  （SC parameters 指向 Secret——漏了引用就是「endpoint 空」的坑）
- **两步挂载协议是能力协商**: NFS/S3 均跳过 staging（attachRequired=false），
  NodePublishVolume 一步直达——块设备驱动才需要两步
- **宿主地图实证**: 容器 config.json 的 mounts 只有一个 bind mount 指向
  kubelet 挂好的路径——containerd 全程不知 NFS/S3/CSI 存在
- 踩坑: SC `parameters` 不可变（改 subDir/singleBucket 必须删 SC 重建）、
  S3 endpoint 默认连 Yandex、S3 DaemonSet 不容忍 GPU taint
- 与 3.6 静态 PV 对照: 静态 = 运维自己当 provisioner; CSI = 声明 PVC，
  循环们满足需求

### 5.4 CDI 实验（NVIDIA DRA driver）——已完成 ✅

完整实验记录: **[basic-labs/README-dra.md](basic-labs/README-dra.md)**
+ `deploy/qwen-h200-dra.yaml`（DRA 版 vLLM Pod，在 deploy/ 与 qwen-h100.yaml 并列对比）。

核心收获速览:
- **DRA driver 部署**: SIG 官方 OCI chart（v0.5.1）→ controller（k8s0）+
  kubelet-plugin（H100/H200 各一个，2 容器: gpus + compute-domains）;
  注册 5 个 DeviceClass + 4 个 ResourceSlice（每 GPU 节点各写设备清单）
- **注册方式与 device plugin 的根本差异**: device plugin 用 gRPC socket
  → kubelet 内存计数; DRA 用 **ResourceSlice API 对象** → apiserver
  （分配决策从「kubelet 计数」升级为「DRA driver CEL 表达式」）
- **双路并列运行成功**: H100 走 hook 路（runtimeClassName:nvidia +
  nvidia.com/gpu:1），H200 走 DRA 路（ResourceClaimTemplate +
  resourceClaims——**无 runtimeClassName**）——两个 vLLM 都跑通
- **config.json 对比**: H200（DRA/CDI 路）53 个 NVIDIA mounts vs
  H100（hook 路）54 个——数量几乎相同，但来源不同: H100 的由
  nvidia-container-runtime（替身）写入，H200 的由 **containerd 原生
  按 CDI spec 展开**
- **CSI 与 CDI 是完美的镜像对称**: CSI 的过程在 kubelet→驱动（containerd
  只见结果）; CDI 的过程在 containerd 内部（kubelet 只传设备名）
- ⚠️ **双路共存 ≠ 共管**: 两个分配器有独立库存账本（互不通信），
  同时对同一 GPU 分配是资源超卖风险; 生产做法: 节点分区 / 禁用其一 /
  MIG 物理隔离
- 踩坑: DRA DS 默认 tolerate `nvidia.com/gpu` 但本集群 taint key 是 `gpu`
  ——必须 patch 加 toleration 否则 DS 不上 GPU 节点; DRA API v1 的
  ResourceClaimTemplate 字段是 `exactly.deviceClassName`（非顶层的
  `deviceClassName`）

#### 理论支撑文档

| 文档 | 与 5.4 的关系 |
|------|---------------|
| `concepts/gpu-injection.md` | 注入三条路（手工→hook→CDI）——5.4 验证路三 |
| `concepts/dra-vs-device-plugin.md` | DRA 与 Device Plugin 全方位对比（含 CDI 因果） |
| `concepts/qwen-config-annotated.md` | hook 路的 71 mounts 中 54 个 NVIDIA——对照基线 |
| `concepts/oci-spec.md` | config.json = 容器的图纸——观测工具 |
