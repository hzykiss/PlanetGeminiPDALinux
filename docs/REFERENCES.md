# 参考源码与资料

本工程在开发时检出了以下仓库作为参考（位于 `sources/`，不提交到 git）。
提交号记录了撰写本工程时的状态，便于复现。

## 内核与设备树

| 仓库 | 提交 | 用途 |
| --- | --- | --- |
| <https://github.com/torvalds/linux> | `32c52ec87d6245ee2d12ed5dd509e40062939b50`（v7.3-rc7） | 目标主线内核 |
| <https://github.com/gemian/linux> | `45be9c8a1235a0f550f534df02e175d8c95334c9` | `mt6797-gemini-pda.dts` 起点、`gemini_pda_defconfig` |
| <https://github.com/Jasu/gemini-pda-buildroot> | `c6abc5058142735f15efb297e6e504bf788e0cd0` | 4.19 时代主线 DTS、infracfg reset/clk 补丁、DTB/LK 笔记 |
| <https://github.com/gemian/gemini-linux-kernel-3.18> | `bf7daa4483d5dce94c9d478fc28854f5978d60da`（postmarketOS 使用） | 下游完整 DTS（`aeon6797_6m_n.dts`）、寄存器/中断/GPIO |
| <https://gitlab.com/postmarketOS/pmaports> | `817ed870e92a64963d926354fb74c75090811fcc` | 设备包、分区/loop 启动方式、fastboot 参数 |
| <https://github.com/gemian/gemian.wiki> | `650574b4764f5f37a613e1950b292025bd29908d` | 刷机、boot.img 地址、硬件笔记 |

## 文档与硬件资料

- MT6797 功能规格书（96boards X20）：
  <https://www.96boards.org/documentation/consumer/mediatekx20/additional-docs/docs/MT6797_Functional_Specification_V1_0.pdf>
- MT6797 寄存器表：
  <https://www.96boards.org/documentation/consumer/mediatekx20/additional-docs/docs/MT6797_Register_Table_Part_1.pdf>
- MediaTek X20 原理图：
  <https://github.com/96boards/documentation/raw/master/consumer/mediatekx20/hardware-docs/MediaTekX20_Schematics_v2.0.pdf>
- Gemian wiki（刷机、内核编译、硬件）：
  <https://github.com/gemian/gemian/wiki>
  - `Bootloader.md`、`Flashing.md`、`KernelCompilation.md`
  - `HardwareHacking.md`、`LinuxMainlining.md`
- Jasu 的硬件/启动笔记：
  <https://github.com/Jasu/gemini-pda-buildroot/tree/master/docs>
  - `BOOT.md`、`USB-UART.md`、`LCD.md`、`CLOCKS.md`
- Omegamoon：MediaTek USB-UART on Gemini-PDA
  <http://www.omegamoon.com/blog/index.php?entry=entry180626-210224>
- postmarketOS Gemini 设备包：
  <https://gitlab.com/postmarketOS/pmaports/-/tree/master/device/testing/device-planet-geminipda>
- Linux MediaTek 邮件列表与 patchwork：
  <https://patchwork.kernel.org/project/linux-mediatek/list/>
  <http://lists.infradead.org/pipermail/linux-mediatek/>
- MTK 主线化资料汇总：<https://mtk.bcnfs.org/>

## 许可

- 本工程新增的脚本、设备树、驱动胶水代码：GPL-2.0。
- Linux 内核及其设备树：GPL-2.0（见上游 `COPYING`）。
- Gemian / Jasu / postmarketOS 的代码遵循其各自仓库的许可证。
- “Gemini PDA” 是 Planet Computers 的商标；本工程与 Planet Computers
  无隶属关系。

## 如何更新源码

```bash
make distclean          # 删除 sources/、out/、.toolchain/
make KERNEL_REF=v7.4 sources
make all
```

更换内核版本后，`patches/kernel/` 里的补丁可能需要 rebase；`make prepare`
会在补丁无法应用时明确报错。
