# vendor-blobs —— 厂商私有件（系统适配依赖，随仓库维护）

这些是 MediaTek / Planet 的私有固件，是**系统适配必需的依赖件**：
从 2026-11-23 起随仓库一起维护（二进制 + 本清单都入库）。

**收录策略**：凡是"在本机上跑通某项系统功能所必需、又拿不到可再分发的开源替代"的
私有件（固件、校准数据、厂商用户态库），一律随仓库维护，不再依赖构建机的家目录。
唯一例外是**凭据**：`~/.pi/agent/.secrets/` 里的 API key 和 WiFi PSK 仍然不入库。

构建脚本 `scripts/60-rootfs.sh` 的查找顺序：

1. `$VENDOR_BLOBS`（环境变量，可指向任何位置，包括另一个私有仓库的 worktree）
2. `$PROJECT_ROOT/vendor-blobs/`（本目录，约定位置）
3. 旧的 `~/gemini-fm`、`~/gemini-gnss`、`~/gemini-spm`（兼容老构建机）

某一组缺失时只回落到对应的旧目录；全都没有就跳过该功能，并在构建日志里明说。

## 目录布局

```
vendor-blobs/
├── fm/
│   ├── mt6631_fm_v1_patch.bin
│   └── mt6631_fm_v1_coeff.bin
├── gnss/
│   └── dsp-image.bin
└── spm/
    ├── pcm_suspend.bin
    ├── pcm_sodi.bin
    └── pcm_deepidle.bin
```

## 清单

| 文件 | 字节数 | sha256 | 进镜像位置 | 缺失后果 |
| --- | --- | --- | --- | --- |
| `fm/mt6631_fm_v1_patch.bin` | 1028 | `ba35c74d26660729caf83b41a567e700f633b6c99384dfa6cbb3c17ceb767e26` | `/lib/firmware/mediatek/mt6797/` | FM 不可用（`open(/dev/radio0)` → `-ENOENT`） |
| `fm/mt6631_fm_v1_coeff.bin` | 1092 | `d32f4a16b35f950ed1a57f2ae88f77ac4b5674d5c4210b65f6fe7912901fd8db` | 同上 | 同上 |
| `gnss/dsp-image.bin` | 61440 | `898a5cca5aa3011d119a7c92a1c74720753a2b1c03e253cfd88bad4f8966f603` | `/etc/gemini/gnss/` | GPS 用户态解算没有数据面 |
| `spm/pcm_suspend.bin` | 7378 | `d6e8a0b8851e78e95891c995605ffbf210eade56583b14cf6b4a67e7d770f4e0` | `/lib/firmware/mediatek/mt6797/` | `mem` 挂起失败 → 合盖/睡眠不可用 |
| `spm/pcm_sodi.bin` | 6423 | `dda8cca1e110d57137afb8ef4957da758c19d38db45ea2bb30bc7133cc122ae4` | 同上 | 只影响 `mt6797-spm` 只读诊断 |
| `spm/pcm_deepidle.bin` | 6723 | `e9066110b607379cd73560804bf195f2cd9ea1e799f130f5638c09c446eedcd8` | 同上 | 同上 |

六份文件现在都在装进镜像时按上表校验 sha256，不符就跳过并告警——
**宁可缺，也不要装错图**。

## 校验

放好文件后跑：

```bash
cd vendor-blobs
sha256sum fm/*.bin gnss/dsp-image.bin
stat -c '%s  %n' fm/*.bin gnss/dsp-image.bin
```

FM 与 GNSS 的四个值必须和上表逐字一致。SPM 的三个只核对"文件存在且非空"。

## 历史

2026-11-22：这些文件原来只放在构建机的 `~/gemini-*` 家目录。目录被清掉后没人
察觉，连着几次重建都静默少掉 FM / GNSS 数据面 / SPM 挂起三样功能，直到用户发现
FM 不可用、关机卡在 `Waiting for process`（缺固件导致 60 秒用户态兜底 + D 状态进程）
才暴露出来。本次改造就是为了让"缺件"变成构建日志里看得见、`make status` 里报得出的事情。
