#!/usr/bin/env bash
# Prepare the linux-gemini kernel (mainline stable v7.3.4 + Gemini support)
# for the Arch Linux ARM build.
# Unlike 20-prepare-kernel.sh this does not apply mainline patches or install
# patches/dts: the linux-gemini tree already contains the Gemini DTS, WiFi,
# DRM, USB gadget and the rest of the hardware support validated on NixOS.
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_kernel_source
install_bc_if_needed

# Kernel patches that adapt the linux-gemini drivers to this userspace:
#   0001 NETCONSOLE Kconfig placement (enable it without NET_CORE)
#   0002 mt6797-wifi: accept a STA RSN IE that lists several AKMs
#   0003 mt6797-wifi: tolerate/withhold vendor IEs (WMM) from the assoc request
#   0004 mt6797-dvfsp: do not stall probe for the 45 s late sample
#   0005 i2c6: defer (not fail) while the handoff settles, retry when READY
#   0006 gemini DTS: register DRM during boot so the Tux logo can be drawn
#   0007 clk/regulator: defer (not fail) while the DVFSP handoff is settling
#   0008 mt6797-wifi: report signal from data frames (beacons are filtered)
#   0009 AFE: register one component that carries the DAIs and the platform ops
#   0010 mt6797-wifi: accept 5 GHz beacons that carry a DS Parameter Set
#   0011 mt6797-wifi: continue a bounded RX backlog (upstream rx_work rearm)
#   0012 mt6797-wifi: WMM/QoS, HT20/HT40 and receive A-MPDU (rate fix)
#   0013 panel: add the Gemini SSD2092 LCM variant (second panel batch)
#   0014 mtk-dsi: recover video output (PHY re-arm + one restart after enable)
#   0015 console: build Terminus 12x24 into the kernel (fbcon=font:TER12x24)
#   0017 touch: Solomon SSD20xx driver + node (second LCM batch touch controller)
#   0018 dts: disable the accelerometer so KWin keeps a fixed landscape transform
#   0019 dts: disable the ambient light sensor (brightness is manual)
#   0020 dts: eMMC DDR52/HS200 (fast app start-up)
#   0021 dts: CPU cluster capacities (scheduler uses the A72 cores)
#   0022 touch: skip the touch controller this board does not have
#   0023 dts: microSD at SD high speed (50 MHz, 3.3 V)
#   0024 mmc: mtk-sd board sampling setup (iocon/pad-tune) + debugfs knob
#   0025 dts: eMMC HS400 with the data-strobe pin muxed
#   0026 dts: complete the microSD pad setup (clock pin, drive, pull-up)
#   0027 power: battery health/energy properties, charger safety timer + ICO
#   0028 AFE: advertise S32 only for playback (S32 capture is silent)
#   0029 AFE: stop advertising S32 playback too (the AFE "8_24" memif mode
#             turns 32-bit samples into 3/5/7/9 kHz images -- the speaker buzz)
#   0030 mtk-jpeg: finish the V4L2 m2m drain (EOS/LAST) so MJPEG hardware
#             decode/encode streams instead of producing one frame and hanging
#   0031 dts: keep the BMI160/STK3310 enabled so gemini-config can bind them
#   0032 dts: the four unused row-7 matrix cells report KEY_ESC (the physical
#             Esc key has no keycode otherwise)
#   0033 mt6797-wifi: report CQM RSSI events, so wpa_supplicant's bgscan can
#        see the link degrade and roam to another AP of the same SSID
#   0034 pstore: the Gemini post-ramoops checkpoint is a notice, not an emergency
#   0035 ASoC: an unrouted frontend probe (PipeWire probing DL2/DL3) is not an error
#   0036 fgadc: median-filter the gauge, never publish a sample as "empty", keep
#             the last estimate when one sample is unusable (UPower shows 0 %)
#   0037 fgadc: the current step is the vendor 158 uA per count (the constant
#             carried an extra zero, so every reading was 10x too large) and
#             FG_CAR is one 35-bit accumulator, not a slice of it
#   0038 pmdomain: admit the 365 MHz GPU operating point the hw9 bin supports
#   0039 fgadc: bound the IR correction to 150 mV, so a noisy current sample
#             cannot re-anchor the pack by tens of percent
#   0040 consys: keep a WMT transaction alive when a signal arrives (a Ctrl-C
#             during GNSS teardown used to fence the whole radio block) and set
#             the vendor GPS AFE bit so the firmware answers WMT function 2
#   0041 consys: hand the receiver its shared-EMI window (zeroed, protected as
#             EMI-MPU region 20, optional MNL.bin from /lib/firmware) before the
#             WMT GPS function comes up, the way vendor gps_emi.c does
#   0042 consys: make that EMI window programmable (gps_emi_mpu / gps_emi_zero)
#             so the two vendor-divergent steps can be A/B tested on hardware
#   0044 power: a zero charger ADC field is not 2.304 V, and a sub-3.0 V sample
#        must never reach the "pack is empty" rule (it published 0 % while the
#        board was still drawing 650 mA)
#   0047 power: clamp the input current to the port type the charger reports
#   0046 power: publish a median-filtered battery current, so one bad latch cannot
#        make UPower show the pack as discharging (the icon flicker)
#   0049 input: back the matrix-keypad polling interval off to 100 ms when idle
#        (~3000 -> ~940 IRQs/s on the AW9523 i2c line, ~9 % -> ~4 % of one core)
#   0050 drm/mediatek: allow framebuffers smaller than 64x64 on mt6797 so KWin's
#        41x41 cursor addfb2() stops failing (9 "Failed to create framebuffer"
#        per session start)
#   0045 power: log (rate limited) when the charger ADC has no conversion latched,
#        so a boot can be audited for the glitch 0044 now hides
#   0043 wifi: mt6797: mac_override module param, because the firmware invents a
#             random MAC每个 boot 导致 DHCP 每次发新地址
#   0071 AFE: save/restore the memif, format and interconnect registers across a
#        system suspend, so a stream left open through s2idle keeps working
#        (upstream 0754: without it "hw_ptr err" then -EIO after the resume)
#   0073-0077 电量计换成 gemini-pda-mainline 的方案：MT6351 AUXADC 的 BAT_TEMP/
#        BATADC 通道 + mt6351-fuel-gauge（counter + OCV、学满充、学内阻），
#        原来的 mt6351-fgadc（0036/0037/0039/0044/0046/0050）停用
#   0078-0085 从 gemini-pda-mainline 移植的一批小补丁（2026-11-14）：
#        声卡随系统挂起（0655）、memif HDALIGN（0712）、aw8736（0395）、
#        panel 8bpc（0500 的一部分）、矩阵键盘一次数组读 + ghost filter
#        （0362-0365）、mtk-sd 卡断电窗口（0758）、mtu3 总线 suspend（0632）、
#        musb/phy 卫生（0607/0616）
#   0086 Bluetooth 语音（btcvsd）：CONSYS SRAM ↔ PCM，上游 0527/0528/0531/
#        0537/0538/0540
#   0087 fusb301：状态更新加锁、sleep PM ops（醒来补读）、shutdown/remove 留在
#        sink、sink-only 口看到 sink 按拔出（上游 0595/0597/0623/0624/0631 的语义）
#   0089 mmc：每个请求都从多块模式开始（单块标志从不清除，一次错误后永久变慢）
#   0090 PM:EM 只给有 perf domain 的 CPU 重试容量更新（否则每秒自唤醒一次）
#   0091 MFD 给电量计一个 chrdet 中断资源
#   0092 MT6351 BC1.1 充电器类型检测（PMIC 比较器 + T-PHY 数据线切换）
#   0093 上一条改成由 chrdet 中断触发，不再每秒轮询
#   0095 VDECSYS 的 gate 访问经 runtime PM 上电（含 mt6797.dtsi 的 vdecsys 节点）
#   0097 MT6797 stateless 视频解码器（上游 0727-0753 折叠，DT 里默认 disabled）
#   0098 VDEC 只读诊断工具（默认不编，见 fragment）
#   0099 VDEC 电源域不再沿用 bootloader 的 on 状态（KEEP_DEFAULT_OFF）
#   0100 关掉 loader 留下、没人用的基础设施门控（SPM 深睡的前提）
#   0101 WiFi 固件重下不进挂起窗口（避免终局 -108 fence）
#   0102 MT6797 audio 域补上总线时钟（挂起时 SRAM ack 才回得来）
#   0103 DSI 命令超时后重新拉起 PHY 通道再发一次（s2idle 后的"开盖黑屏"）
#   0104 hi556 白平衡/翻转控件（0569/0570/0574；0113 让 seninf 真正协商格式/subdev）
#   0105 WiFi 醒后静默期：醒来头 10 s 拒绝扫描，别让 scan work 摸到坏 HIF
#   0106 VDEC 允许用模块参数改时钟（实验用，默认还是 338 MHz）
#   0052 已停用：7.3.4 的 fork DTS 自带 pmu-a53/pmu-a72（PPI 分区写法），
#       旧补丁那个 3-cell 的通用 pmu 节点会因 gic #interrupt-cells=<4> 解析不出
#       irq；A72 那份改用 0115 标 disabled。
#   0114 soc-thermal：拒绝单次毛刺（MT6797 偶尔报 100-130 C，一次就触发
#        critical 关机；真升温 1-1.5 C/s，所以一轮涨超 10 C 一律重读）
#   0088 GNSS：内核从 gnss_dsp_6797.bin 引导 DSP（上游 0636 的做法，接在我们
#        自己的 CONSYS GNSS 客户端上）


# The linux-gemini tarball ships read-only directories and patch(1) creates its
# temporary file next to the target, so the DTS directory has to be writable
# even though the loop below already chmods every patched file.
chmod u+w "$LINUX_DIR"/arch "$LINUX_DIR"/arch/arm64 "$LINUX_DIR"/arch/arm64/boot \
	  "$LINUX_DIR"/arch/arm64/boot/dts "$LINUX_DIR"/arch/arm64/boot/dts/mediatek 2>/dev/null || true
chmod u+w "$LINUX_DIR"/drivers "$LINUX_DIR"/drivers/pmdomain \
	  "$LINUX_DIR"/drivers/pmdomain/mediatek 2>/dev/null || true

# The board DTS is shipped as a whole file and installed *after* the patch
# loop: a dozen of the patches below touch it, several of them were written
# against a different base and a few hunks no longer line up, so the patched
# result drifts from what actually booted on the device.  The file in
# patches/dts/ is the tree the images were built from and always wins; edit it
# (and only it) for DT changes.
GEMINI_DTS="patches/dts/mt6797-gemini-pda-linux-gemini.dts"

# 0036/0037/0039/0044/0046/0050（自研 mt6351-fgadc 电量计）已停用，改用
# 0073-0077（gemini-pda-mainline 的方案）。
for p in \
	patches/kernel/0001-netconsole-move-outside-net-core.patch \
	patches/kernel/0002-mt6797-wifi-accept-multi-akm-sta-rsn.patch \
	patches/kernel/0003-mt6797-wifi-wpa-supplicant-2.12-assoc-ies.patch \
	patches/kernel/0004-mt6797-dvfsp-do-not-block-probe-on-late-sample.patch \
	patches/kernel/0005-i2c6-defer-until-dvfsp-ready.patch \
	patches/kernel/0006-gemini-dts-register-drm-at-boot-for-the-logo.patch \
	patches/kernel/0007-defer-cpu-clock-and-sram-probe-until-handoff-ready.patch \
	patches/kernel/0008-mt6797-wifi-report-signal-from-data-frames.patch \
	patches/kernel/0009-afe-register-one-component-with-dais.patch \
	patches/kernel/0010-mt6797-wifi-accept-5ghz-beacons-with-ds-params.patch \
	patches/kernel/0011-mt6797-wifi-rx-continuation.patch \
	patches/kernel/0012-mt6797-wifi-wmm-ht-aggregation.patch \
	patches/kernel/0013-panel-add-the-gemini-ssd2092-lcm-variant.patch \
	patches/kernel/0014-mtk-dsi-restart-the-video-stream-once-after-enable.patch \
	patches/kernel/0015-console-add-terminus-12x24-as-a-built-in-font.patch \
	patches/kernel/0017-touch-add-solomon-ssd20xx-for-the-ssd2092-lcm.patch \
	patches/kernel/0018-dts-disable-the-accelerometer-keep-a-fixed-landscape.patch \
	patches/kernel/0019-dts-disable-the-ambient-light-sensor.patch \
	patches/kernel/0020-dts-emmc-use-ddr52-hs200-instead-of-high-speed.patch \
	patches/kernel/0021-dts-give-the-cpu-clusters-their-real-capacity.patch \
	patches/kernel/0022-touch-skip-the-absent-touch-controller.patch \
	patches/kernel/0023-dts-microsd-run-at-sd-high-speed.patch \
	patches/kernel/0024-mmc-mtk-sd-board-sampling-setup-and-tuning-knob.patch \
	patches/kernel/0025-dts-emmc-run-in-hs400-with-the-data-strobe-pin.patch \
	patches/kernel/0026-dts-complete-the-microsd-pad-setup.patch \
	patches/kernel/0027-power-battery-health-and-charger-restart.patch \
	patches/kernel/0028-afe-do-not-advertise-s32-capture.patch \
	patches/kernel/0029-afe-do-not-advertise-s32-playback.patch \
	patches/kernel/0030-mtk-jpeg-finish-m2m-drain.patch \
	patches/kernel/0031-dts-keep-sensors-enabled-for-userspace.patch \
	patches/kernel/0032-dts-give-the-unmapped-matrix-cells-key-esc.patch \
	patches/kernel/0033-mt6797-wifi-cqm-roaming.patch \
	patches/kernel/0034-pstore-checkpoint-at-notice-level.patch \
	patches/kernel/0035-asoc-unrouted-fe-probe-is-not-an-error.patch \
	patches/kernel/0038-pmdomain-admit-a-365mhz-gpu-point-for-the-hw9-bin.patch \
	patches/kernel/0040-gnss-keep-a-wmt-transaction-alive-and-enable-the-gps.patch \
	patches/kernel/0041-gnss-give-the-receiver-its-shared-emi-window.patch \
	patches/kernel/0042-gnss-emi-window-module-params.patch \
	patches/kernel/0043-wifi-mt6797-mac-override-param.patch \
	patches/kernel/0045-power-charger-log-empty-adc.patch \
	patches/kernel/0047-power-clamp-input-current-to-port-type.patch \
	patches/kernel/0048-power-sdp-default-1p5a.patch \
	patches/kernel/0049-power-allow-a-bigger-ir-correction.patch \
	patches/kernel/0051-power-give-the-gauge-the-current-direction.patch \
	patches/kernel/0061-power-charge-from-a-2A-source.patch \
	patches/kernel/0053-pinctrl-mediatek-mt6797-describe-msdc1-pad-fields.patch \
	patches/kernel/0054-pinctrl-aw9523-no-default-irq-trigger.patch \
	patches/kernel/0055-soc-mediatek-mt6797-consys-let-the-FM-receiver-use-the-STP-link.patch \
	patches/kernel/0056-media-radio-add-the-MT6797-CONSYS-FM-receiver.patch \
	patches/kernel/0057-ASoC-mediatek-mt6797-add-the-CONSYS-I2S-input-and-FM-path.patch \
	patches/kernel/0058-media-mediatek-add-the-MT6797-sensor-interface.patch \
	patches/kernel/0059-media-i2c-hi556-stream-at-24-MHz.patch \
	patches/kernel/0060-arm64-dts-mediatek-mt6797-describe-the-sensor-interface.patch \
	patches/kernel/0062-drm-mediatek-mt6797-small-framebuffer.patch \
	patches/kernel/0063-input-matrix-keypad-poll-override.patch \
	patches/kernel/0064-ASoC-mediatek-mt6797-allow-speakers-with-headphones.patch \
	patches/kernel/0065-input-matrix-keypad-adaptive-poll.patch \
	patches/kernel/0066-ASoC-mediatek-mt6797-give-headphones-their-own-sink.patch \
	patches/kernel/0067-ASoC-mediatek-mt6797-let-UL2-record-the-CONSYS-I2S-input.patch \
	patches/kernel/0068-clk-mediatek-mt6797-dont-register-clk13m-twice.patch \
	patches/kernel/0069-mmc-mtk-sd-let-userspace-cap-the-sd-slot-speed.patch \
	patches/kernel/0070-ASoC-mt6351-add-antenna-mode-jack-ignore.patch \
	patches/kernel/0071-ASoC-mediatek-mt6797-keep-open-streams-across-system-suspend.patch \
	patches/kernel/0073-iio-adc-mt6359-auxadc-add-the-MT6351-channels.patch \
	patches/kernel/0074-dt-bindings-iio-adc-add-the-MT6351-AUXADC-channels.patch \
	patches/kernel/0075-dt-bindings-iio-adc-mt6359-auxadc-allow-the-MT6351.patch \
	patches/kernel/0076-mfd-mt6397-add-the-MT6351-AUXADC-and-fuel-gauge-cells.patch \
	patches/kernel/0077-power-supply-add-the-MT6351-fuel-gauge-from-mainline.patch \
	patches/kernel/0078-ASoC-mt6797-suspend-the-sound-card-with-the-system.patch \
	patches/kernel/0079-ASoC-mt6797-describe-the-memif-HD-alignment.patch \
	patches/kernel/0080-ASoC-aw8738-add-the-AW8736-compatible.patch \
	patches/kernel/0081-drm-panel-nt36672e-declare-8-bpc-so-the-dither-stays.patch \
	patches/kernel/0082-Input-matrix_keypad-one-array-read-and-the-ghost-filter.patch \
	patches/kernel/0082-dt-bindings-input-document-needs-ghost-filter.patch \
	patches/kernel/0083-mmc-mtk-sd-power-the-card-off-for-real.patch \
	patches/kernel/0084-usb-mtu3-let-a-suspended-bus-suspend-the-system.patch \
	patches/kernel/0085-usb-musb-and-phy-small-MT6797-USB-hygiene.patch \
	patches/kernel/0086-ASoC-mediatek-add-the-MT6797-Bluetooth-voice-path.patch \
	patches/kernel/0087-usb-typec-fusb301-lock-and-stop-the-status-reader.patch \
	patches/kernel/0088-gnss-boot-the-MT6797-DSP-from-its-firmware-file.patch \
	patches/kernel/0089-mmc-core-start-each-request-in-multi-block-mode.patch \
	patches/kernel/0090-PM-EM-retry-the-capacity-update-only-for-CPUs-with-a-perf-domain.patch \
	patches/kernel/0091-mfd-mt6397-give-the-MT6351-fuel-gauge-the-charger-detect-irq.patch \
	patches/kernel/0092-power-supply-add-MT6351-BC1.1-USB-charger-type-detection.patch \
	patches/kernel/0093-power-supply-mt6351-usb-type-detect-at-the-charger-detect-irq.patch \
	patches/kernel/0095-clk-mediatek-mt6797-power-VDECSYS-through-runtime-PM.patch \
	patches/kernel/0097-media-mediatek-add-the-MT6797-stateless-video-decoder.patch \
	patches/kernel/0098-soc-mediatek-add-the-MT6797-VDEC-bring-up-probes.patch \
	patches/kernel/0099-pmdomain-mediatek-do-not-adopt-the-loader-VDEC-power-state.patch \
	patches/kernel/0100-soc-mediatek-gate-the-MT6797-infra-clocks-nothing-uses.patch \
	patches/kernel/0101-wifi-mt6797-keep-the-firmware-restart-out-of-the-suspend-window.patch \
	patches/kernel/0102-pmdomain-mediatek-give-the-MT6797-AUDIO-domain-its-bus-clock.patch \
	patches/kernel/0104-media-i2c-hi556-add-white-balance-and-flip-controls.patch \
	patches/kernel/0105-wifi-mt6797-refuse-scans-right-after-resume.patch \
	patches/kernel/0106-media-mt6797-vdec-allow-overriding-the-clock-rate.patch \
	patches/kernel/0103-drm-mediatek-retry-a-DSI-command-after-re-arming-the-PHY-lanes.patch \
	patches/kernel/0107-soc-mediatek-add-MT6797-SPM-mem-suspend.patch \
	patches/kernel/0108-watchdog-mtk_wdt-let-suspend_keep_running-be-toggled.patch \
	patches/kernel/0109-wifi-mt6797-quiesce-scan-join-before-suspend.patch \
	patches/kernel/0110-devfreq-mt6797-cci-ignore-policy-removal-while-suspended.patch \
	patches/kernel/0111-soc-mediatek-mt6797-spm-sleep-add-stop-at-debug.patch \
	patches/kernel/0112-soc-mediatek-allow-a-controlled-EMI-MPU-reclaim.patch \
	patches/kernel/0113-media-mediatek-seninf-negotiate-formats-with-the-sensor.patch \
	patches/kernel/0114-thermal-mediatek-filter-the-zone-garbage-samples.patch \
	patches/kernel/0115-dts-mediatek-mt6797-leave-the-a72-pmu-disabled.patch; do
	[ -f "$PROJECT_ROOT/$p" ] || continue
	for f in drivers/net/Kconfig \
		 drivers/net/wireless/mediatek/mt6797/ais_rsn.c \
		 drivers/net/wireless/mediatek/mt6797/ais_hif.c \
		 drivers/net/wireless/mediatek/mt6797/ais_hif.h \
		 drivers/net/wireless/mediatek/mt6797/ais_join.c \
		 drivers/net/wireless/mediatek/mt6797/ais_join.h \
		 drivers/net/wireless/mediatek/mt6797/ais_protocol.c \
		 drivers/net/wireless/mediatek/mt6797/ais_protocol.h \
		 drivers/net/wireless/mediatek/mt6797/data_rx.c \
		 drivers/net/wireless/mediatek/mt6797/data_rx.h \
		 drivers/net/wireless/mediatek/mt6797/hif_runtime.c \
		 drivers/net/wireless/mediatek/mt6797/protocol.c \
		 drivers/net/wireless/mediatek/mt6797/protocol.h \
		 drivers/net/wireless/mediatek/mt6797/tx_credit.c \
		 drivers/net/wireless/mediatek/mt6797/tx_credit.h \
		 drivers/net/wireless/mediatek/mt6797/radio.c \
		 drivers/soc/mediatek/mt6797-dvfsp-handoff.c \
		 drivers/i2c/busses/i2c-mt65xx.c \
		 arch/arm64/boot/dts/mediatek/mt6797-gemini-pda.dts \
		 drivers/clk/mediatek/clk-mt6797-cpu.c \
		 drivers/regulator/mt6797-cpu-sram-regulator.c \
		 sound/soc/mediatek/mt6797/mt6797-afe-pcm.c \
		 sound/soc/mediatek/mt6797/mt6797-dai-adda.c \
		 sound/soc/mediatek/mt6797/mt6797-mt6351.c \
		 drivers/net/wireless/mediatek/mt6797/rx_metadata.c \
		 drivers/net/wireless/mediatek/mt6797/rx_metadata.h \
		 drivers/gpu/drm/panel/panel-novatek-nt36672e.c \
		 drivers/gpu/drm/mediatek/mtk_dsi.c \
		 include/linux/font.h \
		 lib/fonts/Kconfig lib/fonts/Makefile lib/fonts/font.h lib/fonts/fonts.c \
		 drivers/input/touchscreen/Kconfig drivers/input/touchscreen/Makefile \
		 drivers/input/touchscreen/novatek-nt36xxx.c \
		 drivers/power/supply/mt6351-fgadc.c \
		 drivers/power/supply/bq25890_charger.c \
		 drivers/watchdog/mtk_wdt.c \
		 drivers/devfreq/mt6797-cci-devfreq.c \
		 drivers/soc/mediatek/Kconfig drivers/soc/mediatek/Makefile \
		 drivers/soc/mediatek/mt6797-spm-sleep.c \
		 drivers/soc/mediatek/mt6797-consys-emi-mpu.c \
		 drivers/mmc/host/mtk-sd.c \
		 drivers/media/platform/mediatek/jpeg/mtk_jpeg_core.c \
		 drivers/media/platform/mediatek/seninf/mt6797-seninf.c; do
		chmod u+w "$LINUX_DIR/$f" 2>/dev/null || true
	done
	if patch -p1 -N --forward --dry-run -d "$LINUX_DIR" < "$PROJECT_ROOT/$p" >/dev/null 2>&1; then
		log "applying $(basename "$p")"
		patch -p1 -N --forward -d "$LINUX_DIR" < "$PROJECT_ROOT/$p"
	else
		log "$(basename "$p"): already applied or not needed"
	fi
done

# DT hunks of the older patches no longer line up with this base, so patch(1)
# leaves rejects behind even though the file below replaces them wholesale.
# 插入式 DT 补丁（例如 0060 加 seninf 节点）每跑一次 prepare 就会被再插一份，
# 因为 patch -N --forward 只在“整块 hunk 已在”时才跳过，而插入的上下文仍然匹配。
# 两份一模一样的节点会让 dtc 以 duplicate_node_names 中断整个 dtbs 构建。
python3 "$PROJECT_ROOT/scripts/dt-dedupe.py" \
	"$LINUX_DIR/arch/arm64/boot/dts/mediatek/mt6797.dtsi" \
	"$LINUX_DIR/arch/arm64/boot/dts/mediatek/mt6797.dtsi" 2>/dev/null || true

find "$LINUX_DIR/arch/arm64/boot/dts/mediatek" -name '*.rej' -delete 2>/dev/null || true
find "$LINUX_DIR/arch/arm64/boot/dts/mediatek" -name '*.orig' -delete 2>/dev/null || true
install -m644 "$PROJECT_ROOT/$GEMINI_DTS" \
	"$LINUX_DIR/arch/arm64/boot/dts/mediatek/mt6797-gemini-pda.dts"
log "installed $GEMINI_DTS as the board DTS"
# 电池档案（OCV 表 / 内阻表 / 容量）以前只在内核树里，仓库里没有；现在跟板级
# DTS 一样以整份文件交付，改电池参数只改 patches/dts/mt6797-gemini-battery.dtsi。
install -m644 "$PROJECT_ROOT/patches/dts/mt6797-gemini-battery.dtsi" \
	"$LINUX_DIR/arch/arm64/boot/dts/mediatek/mt6797-gemini-battery.dtsi"
log "installed patches/dts/mt6797-gemini-battery.dtsi"

log "generating linux-gemini kernel configuration"
make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PWD/$KERNEL_OUT" gemini_defconfig </dev/null
"$LINUX_DIR/scripts/kconfig/merge_config.sh" -m -O "$PWD/$KERNEL_OUT" \
	"$PWD/$KERNEL_OUT/.config" \
	"$PROJECT_ROOT/patches/config/gemini-arch-linux-gemini.fragment" >/dev/null
make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PWD/$KERNEL_OUT" olddefconfig </dev/null

f="$KERNEL_OUT/.config"
for opt in CONFIG_ARCH_MEDIATEK=y CONFIG_MMC_MTK=y CONFIG_MTK_PMIC_WRAP=y \
	   CONFIG_PINCTRL_MT6797=y CONFIG_SERIAL_8250_MT6577=y \
	   CONFIG_CFG80211=y CONFIG_MAC80211=y CONFIG_MTK_MT6797_WIFI=m \
	   CONFIG_MTK_MT6797_WIFI_RADIO=y CONFIG_MT6797_WIFI_AHB_HIF=m \
	   CONFIG_CMDLINE_FORCE=y; do
	if ! grep -qx "$opt" "$f"; then
		die "expected $opt in $f (Kconfig symbol changed?)"
	fi
done
if grep -qx 'CONFIG_CMDLINE_EXTEND=y' "$f"; then
	die "CONFIG_CMDLINE_EXTEND is still enabled; Arch cmdline would be appended"
fi

# 版本名带源码树提交号：7.3.4-gemini-g<sha12>。gemini_defconfig 里那个
# "-gemini-da921x-lkro" 是历史遗留，会被这里覆盖（LOCALVERSION_AUTO 保持关闭，
# 否则树上有补丁时会变成 -dirty）。
rev="$(kernel_scm_rev)"
if [ -n "$rev" ]; then
	"$LINUX_DIR/scripts/config" --file "$f" --set-str LOCALVERSION "-gemini-g$rev"
	make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PWD/$KERNEL_OUT" olddefconfig </dev/null
	log "kernel localversion: -gemini-g$rev (源码树 HEAD)"
fi

log "kernel configuration ready: $f"
