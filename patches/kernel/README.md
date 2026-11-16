# patches/kernel —— 已清空（2026-11-16）

内核升级到主线 stable **v7.3.4** 之后，本工程自己的内核改动**已经全部并入
`sources/linux-gemini` 这棵移植树**（树里有自己的 git 历史，内核版本名就是它的
HEAD 提交号，例如 `7.3.4-gemini-gd9bdc76a914b`）。

所以这里不再有"构建时要逐个套用"的补丁：

| 东西 | 在哪 |
| --- | --- |
| 当前生效的内核改动 | `sources/linux-gemini`（git log 里能看到，`sources/` 不入库） |
| 移植配方（下载/套 delta/解 reject/构建） | `docs/KERNEL-7.3.4-PORT-CN.md` |
| 移植期间的修正补丁（可 `git am` 重放） | `patches/kernel-7.3.4/0001..0006-*.patch` |
| **7.2.9 时代的 113 个补丁（历史，构建不再使用）** | `patches/kernel-archive/` |
| 板级 DTS（唯一权威，整份覆盖） | `patches/dts/mt6797-gemini-pda-linux-gemini.dts` |

`sources/linux-gemini` 丢了的话，照 `docs/KERNEL-7.3.4-PORT-CN.md` 重建；
里面的第 3 步会把 `patches/kernel-7.3.4/*.patch` 重新 `git am` 上去。
