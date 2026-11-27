# CSI 实验（kubelet ↔ 存储驱动）—— NFS 与 S3 双驱动

> 对应 `basic2.md` 5.3。承接 5.0 宿主地图: **CSI 是 kubelet 自己的接口，
> containerd 完全不参与**——kubelet 作为 gRPC 客户端直连 CSI Node Plugin，
> 挂载好后只把「结果」（一个挂载点路径）经 CRI 传进 config.json 的 mounts。
> 本实验在同一个集群上部署了两种后端的 CSI 驱动——**NFS**（文件存储）
> 和 **S3**（对象存储），并列对照。
>
> 可复现资产:
> - NFS: `storageclass-nfs-csi.yaml`（配方）+ `example-csi.yaml`（PVC+Pod）
> - S3: `example-s3.yaml`（PVC+Pod; SC 由 chart 自动建，无需人写）

## CSI 是什么（导言）

CSI（Container Storage Interface）与 CRI 同为 gRPC 服务，但形态和分工不同:

| | CRI | CSI |
|---|---|---|
| 谁的接口 | kubelet ↔ 运行时 | kubelet ↔ 存储驱动 |
| 服务端 | containerd（守护进程） | **驱动 Pod**（sidecar 集群） |
| 插件形态 | 换个守护进程 | **一堆 sidecar + 驱动容器** |
| K8s 内核配合 | 无 | **大量「协调者」sidecar + 内置 API 对象**（CSIDriver/CSINode，非 CRD） |

为什么 CSI 的部署形态是「sidecar 集群」——历史教训 + 设计选择:

```
in-tree（老）: 存储驱动代码编译进 kubelet——每加一种存储改一次 kubelet
out-of-tree CSI: 存储厂商只实现三个 gRPC 服务（Identity/Controller/Node），
  K8s 侧用「外部 sidecar」补上所有 K8s API 交互（谁都不用改 kubelet）:
  ├── csi-provisioner      watch PVC  → 调 Controller.CreateVolume（动态供给）
  ├── csi-attacher         watch VolumeAttachment → 调 Controller 控制器挂载
  ├── csi-resizer          watch PVC 扩容 → Controller.ControllerExpandVolume
  ├── csi-snapshotter      watch VolumeSnapshot → 快照
  ├── node-driver-registrar 驱动启动时向 kubelet 注册（写 CSINode）
  └── liveness-probe       健康探针
```

**驱动的三个 gRPC 服务与两个「平面」**:

```
Controller Service（控制面: 集群级，几个副本就够）
  CreateVolume / DeleteVolume / ControllerPublishVolume…
Node Service（数据面: 每节点一个 DaemonSet）
  NodeStageVolume / NodePublishVolume / NodeGetCapabilities…
Identity Service（握手: GetPluginInfo / Probe）
```

**kubelet 的两步挂载协议**（Node 侧，CSI 独有设计）:

```
NodeStageVolume:   卷挂到节点级 staging 路径（globalmount）——每卷每节点 1 次
                   （设计原因: 块设备只能一个挂载点持有 + attach/format 最贵）
NodePublishVolume: 从 staging bind mount 到 Pod 的具体路径——每 Pod 1 次
                   （bind mount 便宜，可分发给多个 Pod）
```

**多 Pod 同节点共享一卷的调用次数**（staging 的设计意义）:

```
节点 N 上 3 个 Pod 挂同一个卷:
  NodeStageVolume ×1    → globalmount（重活: attach + format + mount）
    ├── NodePublishVolume Pod-A → bind mount → /pods/<uid-A>/…/mount
    ├── NodePublishVolume Pod-B → bind mount → /pods/<uid-B>/…/mount
    └── NodePublishVolume Pod-C → bind mount → /pods/<uid-C>/…/mount
```

**NFS 和 S3 驱动都跳过 staging**（`attachRequired=false`）:

```
NFS:  无块设备 attach 语义 → 每个 Pod 独立 mount
S3:   无块设备 → 每个 Pod 起一个 GeeseFS FUSE 进程
块设备(RBD/EBS): attachRequired=true → 走两步（Stage + N×publish）
```

**两步协议是块设备驱动的优化，不是每个驱动的义务**。

## NFS vs S3 CSI 总对比（本集群两种后端并列）

| | NFS CSI | S3 CSI（Yandex csi-s3） |
|---|---|---|
| 后端 | DO Volume NFS（10.100.0.12） | DO Spaces（S3 兼容，sfo2 区域） |
| 后端协议 | NFSv4 | S3 API（HTTP） |
| SC 指定什么 | server + share（**直接传参数**） | Secret 引用（accessKey/secretKey/**endpoint**/region） |
| **SC 谁创建** | **人写**（storageclass-nfs-csi.yaml） | **chart 自动建**（含 Secret 引用） |
| 每 PVC 得到什么 | NFS 导出下的子目录 | **两种模式**: 独立 bucket（默认）或已有 bucket 里的 prefix（singleBucket） |
| 挂载方式 | 内核 `mount -t nfs` | **用户态 GeeseFS FUSE 守护进程** |
| **每次 I/O 路径** | Pod → 内核 NFS → 网络 → NFS 服务器 | Pod → FUSE → /dev/fuse → GeeseFS 进程 → HTTP → S3 |
| 驱动形态 | Deployment（controller 5 容器）+ DaemonSet（node 3 容器） | StatefulSet（provisioner 2 容器）+ DaemonSet（node 2 容器） |
| 前置条件 | 节点已装 nfs-common | 节点 privileged + FUSE 可用 |
| POSIX 完整性 | **完整**（网络文件系统） | **不完整**（FUSE 映射; 无原子 rename/文件锁） |
| 多 Pod 开销 | 每个多一个内核 NFS 连接 | **每个多一个用户态 FUSE 进程** |

## 目录

- [0. 安装方法与部署清单（两个驱动）](#0-安装方法与部署清单两个驱动)
- [1. 部署形态观测（实验 A）](#1-部署形态观测实验-a)
- [2. 动态供给全流程（实验 B）](#2-动态供给全流程实验-b)
- [3. 宿主地图实证: containerd 只见结果](#3-宿主地图实证-containerd-只见结果)
- [4. 常用查询命令速查](#4-常用查询命令速查)
- [5. 踩坑档案](#5-踩坑档案)
- [6. 与 3.6 静态 PV 的对照](#6-与-36-静态-pv-的对照)

---

## 0. 安装方法与部署清单

### 0.1 NFS 驱动

```bash
helm repo add csi-driver-nfs https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts
helm upgrade --install csi-driver-nfs csi-driver-nfs/csi-driver-nfs \
  --namespace kube-system \
  --set driver.name=nfs.csi.k8s.io
```

| 资源 | 说明 |
|------|------|
| Deployment `csi-nfs-controller`（1 副本，5 容器） | 控制面 |
| DaemonSet `csi-nfs-node`（每节点，3 容器）×4 | 数据面 |
| RBAC: SA×2 + ClusterRole×2 + Binding×2 | sidecar 权限 |
| CSIDriver `nfs.csi.k8s.io` + CSINode×4 | 驱动注册 |

### 0.2 S3 驱动

```bash
helm repo add yandex-s3-csi https://yandex-cloud.github.io/k8s-csi-s3/charts
helm upgrade --install csi-s3 yandex-s3-csi/csi-s3 \
  --namespace kube-system \
  --set secret.accessKey=$(grep access_key_id ~/.config/rclone/rclone.conf | cut -d'=' -f2 | tr -d ' ') \
  --set secret.secretKey=$(grep secret_access_key ~/.config/rclone/rclone.conf | cut -d'=' -f2 | tr -d ' ') \
  --set secret.endpoint=https://sfo2.digitaloceanspaces.com \
  --set secret.region=sfo2 \
  --set tolerations.all=true \
  --set storageClass.singleBucket=rs-hpc
```

| 资源 | 说明 |
|------|------|
| StatefulSet `csi-s3-provisioner`（1 副本，2 容器） | 控制面 |
| DaemonSet `csi-s3`（每节点，2 容器）×4 | 数据面 |
| Secret `csi-s3-secret`（accessKey/secretKey/endpoint/region） | S3 凭据 |
| StorageClass `csi-s3`（**chart 自动建**，含 Secret 引用） | 配方 |

### 0.3 S3 的两种供给模式

| | 默认模式 | singleBucket 模式（本集群用的） |
|---|---|---|
| 每 PVC 得到什么 | **一个独立的 S3 bucket**（bucket 名 = PVC UID） | 已有 bucket 里的一个 **prefix** |
| bucket 数量 | 随 PVC 增长 | 恒定一个 |
| volumeHandle | `s3#https://…#pvc-uid#` | `rs-hpc/pvc-uid` |
| 与 NFS 对应 | 无对应 | **完全同构**（NFS 子目录 ≈ S3 prefix） |

切换方法（SC parameters 不可变——必须删 SC 重建）:

```bash
kubectl delete sc csi-s3
helm upgrade csi-s3 yandex-s3-csi/csi-s3 \
  --namespace kube-system --reuse-values \
  --set storageClass.singleBucket=rs-hpc
```

**选择建议**: 学习/生产用 singleBucket（可控、与 NFS 模型同构）; 默认模式
适合「每个 PVC 需要物理隔离」的场景。

### 0.4 通用注意五点

1. **无 CRD**——CSIDriver/CSINode 是 K8s **内置 API 对象**（`storage.k8s.io/v1`）。
   历史注脚: 曾经真是 CRD（K8s ≤1.17），1.18 GA 后毕业成内置。倒推: **CSI
   驱动安装的「重」全在 sidecar/RBAC，API 层面零负担**
2. **驱动安装 ≠ 能用**——定义 SC 才算「可用」:
   - NFS: **SC 必须人写**（`storageclass-nfs-csi.yaml`，server/share 只有用户知道）
   - S3: **SC 由 chart 自动建**（含 Secret 引用），但 endpoint 必须在安装时指定

   逐层排障定位:

   | 层 | 验证命令 | 没配好的表现 |
   |----|---------|-------------|
   | 驱动就绪 | `kubectl get csidriver` | 空 → 驱动没装好 |
   | **配方定义** | `kubectl get sc` | **空 → 有厨师没菜谱，PVC 永远 Pending** |
   | PVC 绑定 | `kubectl get pvc` | Pending → 查 provisioner 日志 |
   | Pod 挂载 | `kubectl get pod` | ContainerCreating 卡住 → kubelet 侧 |
3. **RBAC 是 sidecar 模式的代价**——每个 sidecar 要有权 watch 自己的对象
4. **SC 的 `parameters` 字段不可变**——改任何参数（subDir 模板/singleBucket）
   必须删 SC 重建（连动 PVC/PV 一起删）
5. 卸载: `helm uninstall <release> -n kube-system`（SC/PVC/PV 另删）

[⬆ 返回目录](#目录)

## 1. 部署形态观测（实验 A）

**NFS 命令集**（全部实测）:

```bash
# A1. Pod/工作负载形态
kubectl -n kube-system get pods -l app.kubernetes.io/instance=csi-driver-nfs -o wide
# A2. 容器清单（sidecar 都是谁）
kubectl -n kube-system get pods -l app.kubernetes.io/instance=csi-driver-nfs \
  -o jsonpath='{range .items[*]}{.metadata.name}: {range .spec.containers[*]}{.name} {end}{"\n"}{end}'
# A3. 握手通道（hostPath 挂载）
kubectl -n kube-system get pod csi-nfs-node-q29dd \
  -o jsonpath='{range .spec.volumes[*]}{.name} <- {.hostPath.path}{"\n"}{end}'
# A4. sidecar 启动参数
kubectl -n kube-system get pod csi-nfs-controller-… \
  -o jsonpath='{range .spec.containers[*]}── {.name}: {.args}{"\n"}{end}'
# A5. 注册结果
kubectl get csidriver && kubectl get csinode
# A6. 宿主侧 socket 实证
ls /var/lib/kubelet/plugins_registry/          # nfs.csi.k8s.io-reg.sock
ls /var/lib/kubelet/plugins/csi-nfsplugin/    # csi.sock
```

**NFS A1 形态**（实测，13 秒全 Ready）:

```
csi-nfs-controller-…   5/5   rs-nyc2-k8s1   csi-provisioner/csi-resizer/csi-snapshotter/liveness-probe/nfs
csi-nfs-node-…(×4)     3/3   每节点一个      liveness-probe/node-driver-registrar/nfs
```

**S3 形态**（更简洁——只有 2 个 sidecar）:

```
csi-s3-…(×4)           2/2   每节点一个      driver-registrar/csi-s3
csi-s3-provisioner-0   2/2   rs-nyc2-k8s1   csi-provisioner/csi-s3
```

**A3 握手通道**——「kubelet 怎么找到并连上一个它不认识的驱动」的机制。
三个 hostPath 挂载各司其职（实测）:

```
/var/lib/kubelet/plugins_registry/    ← 「电话簿」: 注册通道
    └── nfs.csi.k8s.io-reg.sock          (registrar sidecar 放的)
/var/lib/kubelet/plugins/csi-nfsplugin/ ← 「工作热线」: 调用通道
    └── csi.sock                          (驱动本体监听的)
/var/lib/kubelet/pods                   ← 「工地」: 挂载目标路径
```

**完整握手流程（时序）**:

```
① 驱动 node Pod 启动 → registrar 在「电话簿」目录放下 socket
    （文件名 = 驱动名）
② kubelet watch 该目录 → 看到新文件，主动拨号 → 调 registrar 的 GetInfo
    → 得答: "我叫 nfs.csi.k8s.io，socket 在 unix:///var/lib/kubelet/plugins/…/csi.sock"
③ kubelet 把「名字→地址」写进 CSINode 对象
④ 此后每次 Pod 挂卷，kubelet 拨「工作热线」调 NodePublishVolume
```

**两条 socket 的职责分离**: registrar（前台，只管登记）vs 驱动本体（工程师，
只管存储）。设计哲学: **约定优于修改**——与 CNI「固定目录找 conflist」同一哲学。

**A5 注册结果**（两个 K8s 对象）:

```
CSIDriver nfs.csi.k8s.io: attachRequired=false（NFS/S3 无「设备 attach」概念）
CSIDriver ru.yandex.s3.csi: attachRequired=false（同上）
CSINode rs-nyc2-k8s1:     drivers: [nfs.csi.k8s.io, ru.yandex.s3.csi]
                          ← 每个 node-driver-registrar 写的
```

[⬆ 返回目录](#目录)

## 2. 动态供给全流程（实验 B）

**B0. 三角关系**——StorageClass 不是「动态 PV」，是**供给配方**:

```
PVC（需求）:   "我要 1Gi、RWX"
     │ 指定 storageClassName
     ▼
StorageClass（配方）: "这种需求，找这个 provisioner、传什么参数"
     ▼
provisioner 照方抓药 → 创建 PV（供给） → PVC Bound
```

**B1. NFS 申请与使用**:

```bash
kubectl apply -f storageclass-nfs-csi.yaml  # 配方（人写的 SC）
kubectl apply -f example-csi.yaml    # PVC + Pod
```

**B1'. S3 申请与使用**:

```bash
kubectl apply -f example-s3.yaml     # PVC + Pod（SC 是 chart 建的，不用再建）
```

**B2. 自动供给**——PVC 创建后的内核级时序（NFS 与 S3 相同，**没有调用链，
只有观察者接力**）:

```
T+0ms     kubectl apply → apiserver → etcd（PVC = Pending）
              │ watch 推送
              ▼
T+~10ms    csi-provisioner 收到事件 → 查 SC 的 provisioner → 是我！认领
              │ 拨号 csi.sock → CSI CreateVolume
              ▼
T+~20ms    驱动 → 在存储后端创建实体:
              NFS: 创建子目录 csi-lab-default-csi-lab-pvc/
              S3:  创建 prefix pvc-07ddc725-…/（或独立 bucket）
              │ provisioner 写 PV 对象（带 claimRef 预绑定）
              ▼
T+~210ms   pv-controller → PVC 从 Pending 翻成 Bound
T+~260ms   完成
```

**参与者分工（谁没参与同样重要）**:

| 角色 | 做了什么 | 没做什么 |
|------|---------|---------|
| apiserver/etcd | 存储 PVC、推送 watch | 不做决策 |
| **csi-provisioner**（sidecar） | watch Pending PVC → 调驱动 → 写 PV | 不做存储操作 |
| **CSI 驱动** | 在存储后端创建实体（子目录/prefix） | 不建 PV 对象 |
| **pv-controller**（内置） | 绑定 PV↔PVC | 不做供给 |
| kubelet / runc / Node Plugin | **此刻都还没醒来** | 挂载是 Pod 创建之后的事 |

**B3. 使用**——Pod 挂载 PVC 写文件:

```
NFS: 容器内 /data/proof.txt → NFS 服务器上 csi-lab-…/proof.txt（跨节点可读）
S3:  容器内 /data/proof.txt → bucket 里 pvc-07ddc725-…/proof.txt（rclone 可读）
```

[⬆ 返回目录](#目录)

## 3. 宿主地图实证: containerd 只见结果

**完整挂载流程**（从 PVC Bound 到容器内可见）:

```
PVC Bound → Pod 调度到节点 N
  → kubelet 的 VolumeManager 看到这个 Pod 引用了 PVC
      │ ① 查 CSINode → 找到驱动 socket 地址（读电话簿）
      │ ② 拨号 csi.sock → NodePublishVolume
      ▼
  CSI Node Plugin（驱动 Pod）执行「mount」:
      NFS 驱动: 调内核 mount -t nfs …       ← 在宿主上
      S3 驱动:  启动 GeeseFS FUSE 进程        ← 也在宿主上
      │
      │ ③ kubelet 组装容器配置，经 CRI 传给 containerd
      ▼
  containerd → shim → runc（读 config.json 的 mounts）
      → bind mount 进容器 namespace → 容器内 /data
```

**两个常见偏差修正**:
1. **CSINode 不是「沟通对象」**——是登记表。kubelet **查**它但不**连**它。
   真正执行 mount 的是 **CSI Node Plugin**（驱动容器）。
2. **「kubelet 传给 runc」中间还有三跳**——kubelet → CRI → containerd
   → shim → runc。runc 是施工队，图纸（config.json）是 containerd 写的。

**角色分工**——**谁决策、谁执行、谁搬运**:

| 操作 | 谁决策 | 谁执行 | 为什么 |
|------|--------|--------|--------|
| mount（NFS/FUSE 启动） | kubelet | **CSI Node Plugin**（驱动） | 驱动知道怎么连特定存储 |
| bind mount 进容器 | kubelet（写 spec） | **runc**（读 config.json） | runc 负责容器 namespace 全部设置 |

**为什么 kubelet 不自己做 mount**——因为 kubelet 不知道 NFS/S3/RBD 怎么连。
CSI 的核心设计就是**决策与执行分离**:

```
kubelet（决策者）:   "什么时候挂、挂到哪"     ← 它知道 K8s 的事
CSI 驱动（执行者）:  "怎么连 NFS/S3/RBD"      ← 它知道存储的事
runc（搬运工）:      "把宿主上的路径搬进容器"   ← 它知道容器的事
```

**NFS 与 S3 在 mount 阶段的一致性与差异**——kubelet 对两者发出**完全相同的
指令**（NodePublishVolume），接口层行为完全一致; 但驱动内部做的事不同:

| | NFS 驱动 | S3 驱动（GeeseFS） |
|---|---|---|
| **kubelet 的调用** | NodePublishVolume（相同） | NodePublishVolume（相同） |
| **驱动做什么** | 调 `mount(2)` syscall → 内核 NFS 客户端 | **启动一个用户态 FUSE 守护进程** |
| **文件系统在哪** | 内核里（NFS 客户端模块） | 用户态（GeeseFS 进程模拟文件系统） |
| **每次 I/O 路径** | Pod → 内核 NFS → 网络 → NFS 服务器 | Pod → FUSE → /dev/fuse → GeeseFS → HTTP → S3 |
| **多一个 Pod** | 多一个内核 NFS 连接 | **多一个 GeeseFS 进程**（用户态开销） |
| **Pod 删除后** | 内核卸载 mount | **GeeseFS 进程被杀死** |

**CSI 接口统一的**: "kubelet 说挂，驱动把路径准备好"（决策/执行分离）
**CSI 接口不管的**: "路径背后是什么、怎么实现的"（驱动自己决定）

接口的统一性恰恰建立在允许底层实现完全不同的前提上——**这就是 CSI 抽象的精髓**。

**多 Pod 共用一卷的实测**（k8s1 上两个 Pod 各自挂不同 CSI 卷）:

```
Pod(58f848cf…) → pvc-07ddc725-… → rs-hpc                    ← S3 卷（GeeseFS FUSE）
Pod(f1e88269…) → pvc-4566cc9f-… → 10.100.0.12:/35310957/…  ← NFS 卷（mount -t nfs）
```

NodePublishVolume **一定每 Pod 一次**（规范）; 但「每次做什么」取决于驱动类型。
S3 的 GeeseFS 是每 Pod 一个用户态进程——多 Pod 共用 S3 卷时 FUSE 进程数随
Pod 数增长（比 NFS 的多 Pod 开销大）。

**config.json 实证**（containerd 只见结果）:

```
/data ← bind ← /var/lib/kubelet/pods/<uid>/volumes/kubernetes.io~csi/…/mount
```

kubelet 调 CSI 驱动挂好后，把挂载点作为普通 bind mount 经 CRI 传给
containerd——containerd 全程不知道 NFS/S3 存在、不知道有 CSI，
只照图施工。这正是 5.0 宿主地图「containerd 只见结果不见过程」的实测。

[⬆ 返回目录](#目录)

## 4. 常用查询命令速查

```bash
# 存储类——配方一览
kubectl get sc
kubectl describe sc <name>

# PVC——需求与绑定状态
kubectl get pvc
kubectl describe pvc <name>

# PV——供给实体（集群级资源，无 namespace）
kubectl get pv
kubectl get pv <name> -o jsonpath='{.spec.csi.driver}{"\n"}{.spec.csi.volumeHandle}'

# 一张表看全
kubectl get pv -o custom-columns=\
  'PV:.metadata.name,STATUS:.status.phase,PVC:.spec.claimRef.name,\
   SC:.spec.storageClassName,容量:.spec.capacity.storage,\
   回收:.spec.persistentVolumeReclaimPolicy'

# 谁在用这个 PVC
kubectl get pods -A -o json | python3 -c "
import json,sys
for p in json.load(sys.stdin)['items']:
    for v in p['spec'].get('volumes',[]):
        if v.get('persistentVolumeClaim',{}).get('claimName')=='<pvc-name>':
            print(p['metadata']['name'], 'on', p['spec'].get('nodeName',''))"

# S3 外部验证（rclone 直连 bucket，绕过 FUSE）
rclone ls ds:rs-hpc/<pvc-uid>/          # 看 prefix 内容
rclone cat ds:rs-hpc/<pvc-uid>/file    # 直接读文件

# 排障定位
#   PVC Pending → provisioner 没接单
#     kubectl -n kube-system logs <provisioner-pod> -c csi-provisioner
#   PVC Bound 但 Pod ContainerCreating 卡住 → Node 侧问题
#     查 kubelet 日志、findmnt、CSI node Pod 日志
```

排障习惯: **PVC 出问题先看 STATUS 列**——Pending 说明 provisioner 没接单，
Bound 但 Pod 挂载失败则是 Node 侧问题。

[⬆ 返回目录](#目录)

## 5. 踩坑档案

### NFS 坑: subDir 模板语法 + SC immutable

驱动只支持三种展开: `${pvc.metadata.namespace}` / `${pvc.metadata.name}` /
`${pv.metadata.name}`（点号分隔）。写成 `${pvcMetadata.namespace}` 不报错但
**不展开**——NFS 上会出现字面量命名的目录。另: SC 的 `parameters` 字段
**不可变**，改模板必须删 SC 重建。

### S3 坑 1: SC 缺 Secret 引用 → provisioner 报「Endpoint 空」

```
症状: PVC Pending，报 "failed to initialize S3 client: Endpoint:  is empty"
```

根因: 自己另建了一个 SC 但没在 parameters 里声明 Secret 引用。
CSI 驱动的凭据传递是**三段式**: Secret（有凭据）→ **SC 的 parameters**
（指向 Secret 名字）→ 驱动按声明去读。漏了第二段 → endpoint 为空。
解法: 用 chart 自动创建的 SC。

### S3 坑 2: 默认 endpoint 连 Yandex

chart 默认 `storage.yandexcloud.net`，对 DO Spaces 必须
`--set secret.endpoint=https://sfo2.digitaloceanspaces.com`。

### S3 坑 3: DaemonSet 不容忍 GPU taint

默认 tolerations 不覆盖 gpu=nvidia → 只在无 taint 的 k8s1 跑。
解法: `--set tolerations.all=true`。
对照: NFS CSI 的 DaemonSet 已自带这些 toleration 所以四台全跑。

### SC parameters immutable（两个驱动通用）

改 subDir 模板（NFS）或 singleBucket（S3），都必须:
`kubectl delete sc <name>` → `helm upgrade --reuse-values --set …`

[⬆ 返回目录](#目录)

## 6. 与 3.6 静态 PV 的对照

| | 3.6 静态 PV | NFS CSI 动态 | S3 CSI 动态 |
|---|---|---|---|
| 谁创建 PV | **人**（手写 yaml） | csi-provisioner | csi-provisioner |
| 目录分配 | 人指定整个导出 | NFS 上的子目录 | S3 bucket 里的 prefix |
| 生命周期 | 手工删 | reclaimPolicy=Delete | reclaimPolicy=Delete |
| 扩容 | 重建 | csi-resizer 自动 | csi-resizer 自动 |
| 驱动兼容 | 仅 NFS | 换 SC 即换 NFS 后端 | 换 SC 即换 S3 后端 |
| 凭据 | 无（NFS 无认证） | SC 直接传参数 | Secret 引用 |

一句话: **静态 PV 是「运维自己当 provisioner」; CSI 的本质是把「存储运维」
变成一群 sidecar 上的自动控制循环**——你写 PVC 声明需求，循环们满足它。
NFS 和 S3 只是「循环们」背后对接了不同的存储后端。

[⬆ 返回目录](#目录)
