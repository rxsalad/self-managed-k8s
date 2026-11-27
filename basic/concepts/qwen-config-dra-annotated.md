# DRA/CDI 版 config.json —— 与 hook 版的终极对照

> 实物来源: qwen3-8b-h200-0 Pod 的 vLLM 容器（9afd95b7…），H200 节点运行中的 bundle。
> 对照基线: `qwen-config.json`（hook 版，H100）。理论: `oci-spec.md` + `gpu-injection.md`。
> 这是 basic2.md 5.4 实验 D 的核心交付——两条注入路的图纸 diff。

## 核心发现: 53 = 53（殊途同归）

```
                    hook 版（H100）    DRA/CDI 版（H200）
total mounts:       71                  70
NVIDIA mounts:      54                   53
devices:            7                   7
runtimeClassName:   nvidia             （无）
注入机制:           nvidia-container-runtime（替身）  containerd 原生按 CDI spec 展开
```

**53 个 NVIDIA mounts 的目的地列表完全一致**——libcuda、libnvidia-ml、nvidia-smi、
/dev/nvidia0……两条不同的注入路径产出**几乎完全相同的图纸**。

**唯一的差异**: hook 版多了 `/var/run/nvidia-container-devices/void`
——这是 NVIDIA Container Toolkit 的「签名」（hook 路专有的标记文件），
DRA 路不需要它（不走 toolkit）。**这一个挂载就是两条路的指纹差异**。

## 意义

> **config.json 是「图纸」，两条路改变的只是「谁写图纸」——
> hook 路: nvidia-container-runtime（runc 替身）拦截并改写;
> DRA 路: containerd 原生读 CDI spec 文件展开 containerEdits。
> 写出来的内容几乎一样（53=53），殊途同归。

这精确验证了 `gpu-injection.md` 的核心命题:「注入注入的靶点都是同一份文件」。

## DRA 版的完整结构速览

```jsonc
{
  "ociVersion": "1.3.0",
  "process": { "args": ["vllm", "serve", ...] }
  "root": {"path": "rootfs"}
  "mounts": [ /* 70 total, 53 NVIDIA */ ]
  "linux": { "devices": [/* 7 个 */] }
}
```

## 对照文件

| 文件 | 说明 |
|------|------|
| `qwen-config.json` | hook 版实物（H100） |
| `qwen-config-dra.json` | **DRA/CDI 版实物**（H200）← 本文档 |
| `qwen-config-annotated.md` | hook 版的带注释全文 |
