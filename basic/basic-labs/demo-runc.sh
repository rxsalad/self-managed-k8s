#!/bin/bash
# =============================================================================
# runc 直接跑容器实验（对应 cri/README.md 实验 C）
#
# 比 crictl 更下一层: crictl 走 CRI（containerd 代办一切），本实验完全绕开
# containerd/CRI/kubelet——亲手组装 bundle（config.json + rootfs）交给 runc。
# 验证 oci-spec.md 的核心命题: 容器 = 进程 + 控制清单（config.json）。
#
# 在哪跑: 任一 K8s 节点（需要 runc——kubeadm 环境自带）+ busybox 镜像已拉取
# 幂等:   可重复执行
# =============================================================================
set -euo pipefail

B=/root/runc-bundle        # bundle 目录
CID=runc-demo              # 容器名（runc 用它做 cgroup 目录名/记录名）

# -----------------------------------------------------------------------------
# 0. 清理上次
# -----------------------------------------------------------------------------
runc delete -f $CID 2>/dev/null || true
rm -rf $B

# -----------------------------------------------------------------------------
# 1. 组装 rootfs——从 containerd 的镜像里导出（image-spec 分层的解包实物）
#    containerd 已经有 busybox:latest（crictl 实验时拉的）
# -----------------------------------------------------------------------------
mkdir -p $B/rootfs
ctr -n k8s.io image export /tmp/busybox.tar docker.io/library/busybox:latest >/dev/null 2>&1
tar -xf /tmp/busybox.tar -C /tmp 2>/dev/null || true
# OCI tar 里是 manifest.json + <layer>.tar，取第一个层 tar 解进 rootfs
python3 - <<'PYEOF'
import tarfile, json, os
t = tarfile.open('/tmp/busybox.tar')
members = t.getnames()
# 找 manifest.json 拿层顺序
mf = json.load(t.extractfile('manifest.json'))
layers = mf[0]['Layers']
print('镜像层数:', len(layers), '→', layers)
for layer in layers:
    lt = tarfile.open(fileobj=t.extractfile(layer))
    lt.extractall('/root/runc-bundle/rootfs', filter='data')
print('rootfs 组装完成:', len(os.listdir('/root/runc-bundle/rootfs')), '个顶层条目')
PYEOF

# -----------------------------------------------------------------------------
# 2. 生成 config.json——runc spec 给模板，改两处: terminal=false、命令 sleep
# -----------------------------------------------------------------------------
cd $B
runc spec >/dev/null 2>&1 || true
python3 - <<'PYEOF'
import json
d = json.load(open('config.json'))
d['process']['terminal'] = False          # 无终端环境跑
d['process']['args'] = ['sleep', '600']   # 长睡以便观测
d['root']['readonly'] = True             # busybox 只读足够
# 注意: 模板里 cgroupsPath 为空 → runc 用默认（cgroupfs 风格）
# 直接 runc 不受 containerd 的 systemd 驱动约束（那是 CRI 层的约定）
json.dump(d, open('config.json','w'), indent=2)
print('config.json 就绪（runc spec 模板 + 2 处修改）')
PYEOF

# -----------------------------------------------------------------------------
# 3. 跑起来——这一行就是「容器」的全部秘密
# -----------------------------------------------------------------------------
runc run -d --bundle $B $CID && echo "① 容器已启动（runc run，全程无 containerd/kubelet）"

# -----------------------------------------------------------------------------
# 4. 观测——逐条验证 oci-spec.md 第 1 节的命题
# -----------------------------------------------------------------------------
echo
echo "=== 观测 1: runc list（runtime 视角）"
runc list

# 后续观测写入远端文件再 cat（避免长会话流缓冲问题）
OBS=/root/runc-obs.txt
: > $OBS
PID=$(runc list | awk -v id=$CID '$1==id {print $2}')
{
echo "=== 观测 2: 宿主机 ps 直接可见——容器就是普通进程 PID=$PID"
ps -o pid,ppid,comm,args -p $PID | tail -1
echo
echo "=== 观测 3: namespace 对比（容器 vs 宿主 init，体会「隔离」）"
echo "容器:"; ls -l /proc/$PID/ns/ | awk '{print "  ", $9, $10, $11}' | head -4
echo "宿主:"; ls -l /proc/1/ns/     | awk '{print "  ", $9, $10, $11}' | head -4
echo
echo "=== 观测 4: cgroup（限制落点）"
cat /proc/$PID/cgroup | head -1
echo
echo "=== 观测 5: rootfs 是镜像层解包的实体; config.json 是控制清单本体"
ls $B/rootfs | tr '\n' ' '; echo
echo "config.json: $(wc -c < $B/config.json) 字节"
} >> $OBS 2>&1
cat $OBS

echo
echo "=== 观测 6a: kill -TERM 它——居然杀不死!"
kill $PID 2>/dev/null; sleep 1
ST=$(runc state $CID 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status","gone"))' 2>/dev/null || echo gone)
echo "   TERM 后状态: $ST"
echo "   原因: 容器进程是它 pid namespace 的 PID 1——内核丢弃「无 handler 的信号」"
echo "   （这正是容器需要 init 进程 tini/dumb-init 的原因）"
echo
echo "=== 观测 6b: kill -9（SIGKILL 无法被丢弃）——容器死亡"
kill -9 $PID 2>/dev/null; sleep 1
ST=$(runc state $CID 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status","gone"))' 2>/dev/null || echo gone)
echo "   KILL 后状态: $ST ✓（runc list 里条目保留至 delete，属正常）"

# -----------------------------------------------------------------------------
# 观测 7: PID 1 之死的内核语义——exec 进去的进程由「内核」清理，不是 shim
# -----------------------------------------------------------------------------
echo
echo "=== 观测 7: PID 1 死后，exec 进去的进程谁清理?（内核 vs shim）"
runc delete -f $CID 2>/dev/null        # 清掉观测 6b 留下的 stopped 条目
runc run -d --bundle $B $CID           # 重新起一个容器
INIT=$(runc list | awk -v id=$CID '$1==id {print $2}')
runc exec -d $CID sleep 300            # exec 一个长命命令（模拟 kubectl exec sh）
sleep 1
EXEC_PID=$(runc ps $CID | awk '/sleep 300/ {print $2}')
echo "   init(PID 1)=$INIT, exec sleep=$EXEC_PID（宿主视角普通进程，容器内非 PID 1）"
kill -9 "$INIT"; sleep 1
ps -p "$EXEC_PID" >/dev/null 2>&1 \
  && echo "   ✗ exec 进程还在" \
  || echo "   ✓ init 死后 1 秒内 exec 进程被清理——执行者是内核:"
echo "     pid namespace 的 init 退出时，内核 SIGKILL 该 namespace 内所有残余进程"
echo "     （namespace 的内核语义，不依赖任何用户态进程）"
echo "   shim 此后做的: 收割退出状态→上报 containerd→清理运行时资源（runc delete）"
echo "   （网络 teardown 归 containerd CRI 插件——再次印证网络不归 runc/shim 管）"

# -----------------------------------------------------------------------------
# 5. 清理
# -----------------------------------------------------------------------------
runc delete -f $CID 2>/dev/null || true
echo
echo "完成。bundle 留在 $B 可自行把玩: 改 config.json 再 runc run 试试"
