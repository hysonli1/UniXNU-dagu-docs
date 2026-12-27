# dagu 全机硬件模块点亮规划大纲（Roadmap）

> **定位**：小米平板 5 Pro 12.4（`dagu`，SM8250-AC，iPadOS 17.7.11 / 21H461）的**全机后续硬件点亮路线图（大纲级）**。只回答「有哪些大模块、拆成什么子模块、按什么先后流程推进、验收判据是什么」。
> **互补文档**：每个模块进入实操后，统一的取证、编码、构建、真机排障与验收门禁见 [`bringup-playbook.md`](bringup-playbook.md)；本文不复述通用规范，也不展开寄存器/源码细节。
> **最新状态（2026-12-27）**：Waves A–C 系统原生接口对齐、Wave D-1（SPU 6 轴/指南针 + Wi-Fi 定位/自动时区）、Safari `WebKit.GPU` 沙盒修复（`57716d9`）、SMP/SPMI 加固（`bd94919`）、横屏单趟直画 `100–115 FPS` / SDE Rotator R3 方案 I / Metal 前端瘦身（`4cae101`..`936653c`）及 **Wave D-2 Stage 1–3b 双 SC8551A 2:1 直充 + USB-PD 策略/AMS 架构重构**（`3ebce7e`/`512d6ed`/`e4862ea`/`a111466`/`17a867b`/`9cd5dbc`/`02df537`）已全部真机验通并本地提交（最新黄金镜像 `gen/img/boot-waved2-stage3b-pdarch-20261227-2118.img`，代码仓 `UniXNU-dagu@29dfd0e`，详总览见 [`../index.md`](../index.md)）。剩余方向为 Wave D-3（USB Host OTG/DP、Spectra 480 相机；磁吸键盘/触控笔暂缓）及 GPU 后续评估（`air2nir` 对比 `metal2vulkan`、可选移除 `writecombine.patch`）。
> **历史更新摘录（2026-12-10）**：（**M5 充电 Step 1/2 已真机验收（`v59` 只读摸底 / `v60` 提流）**：PM8150B SMB5 的输入限流被 `APSD` 判成 SDP 后停在 `500 mA`，`v60` 只写四个白名单寄存器（`0x1340`/`0x1342`/`0x1370`/`0x1061`，50 mA/LSB）即抬到 **`icl=2500/2500/2500/2500 mA` + `fcc=2500 mA`**（`ovr=0x01`），电池由 `v59` 的 `+596 mA`（掉电）翻转为**净充入 `−1305 mA`**（avg `−1337 mA`，`26.6°C`、`zone=normal`、1 s SW JEITA 巡检、`w=5 r=0 e=0`）；红线 = 四寄存器白名单 + 绝不写 FV/ITerm/Ship + EE0 ownership 校验 + 3000 mA 硬夹 + SW JEITA `≥42°C` 降流/`≥48°C` 停充；host **329 + 4669 + 93 checks** PASS；镜像 `gen/img/boot-v60-chg-step2-boost-20261210.img`（`169,926,656 B`，SHA-256 `d2f57004b943f6eab127d7f31c302e9a8af1e1f994cd40046488fe0ec660fc98`），细节 [`modules/charging/status.md`](../modules/charging/status.md)。**M5 蓝牙（`package/drivers/Bluetooth/`：Phase A `v66` → Phase B `v68` → Phase C-1 `v73`/`v75`）与 Wi-Fi（`package/drivers/Wifi/`：Phase A `v62` → Phase B `v69` → Phase C-1 `v77`）已全部真机验收，两端下一阶段均为 C-2**，**NS803 磁吸键盘盖跳过（无实物）**。此前 **M5-1（GPU 异步 `Submit` + 显示 fence / cache / BO-drain 护栏）已实机一次验收全绿并本地提交 `3cde262`**：`dagu-gpu-async=1` 时 `SubmitIbs` 锁内只做「判空间 → 签 seq → 入环 → 写 WPTR」即返，完成等待交客户端 `kMethodWaitFence`；显示端改问 `A650Cp::FenceProgress()` 的 `issued`/`retired`（`surf_target[0]` 不再填 0，进度不可信按未完成等），并补 cache（提交前 clean+invalidate、retire 后复刷）与 BO-drain（`BoFree` 在途返回 `Busy`、关连接等不到 retire 跳过回收）护栏。实机 `gpu_fence == count == wakes == iss == ret`（`t=213.7/217.2/229.5 s` 的 `314/427/594`）、`sleeps=76/110/115`（同 `count=314` 时同步 `v56b` 为 `766`，约 10×↓）、`errs=0 hangs=0`；镜像 `gen/img/boot-v58-gpu-async-m5-20261210.img`（`169,926,656 B`，SHA-256 `89eaf4249adcf66b4801d5b8af67d9e63b6406a57c9e56bc43c0981d9d6ef6a7`）。此前 **M4-C（GPU M6 真中断）已实机一次验收全绿并本地提交 `fde98c4`**：GIC SPI 300 / INTID 332 level-high 真接线（`armcpu_spi_attach`），attach 期间保持 masked、CP 自检后在 `Start()` 清旧位再 unmask；ISR 读 `RBBM_INT_0_STATUS(0x201)` → 写 `RBBM_INT_CLEAR_CMD(0x37)` 应答 → 记账并 `thread_wakeup`，fence 等待改 `assert_wait_timeout`/`thread_block` 真睡眠（零忙等）。实机 `gpu_fence == count == wakes` 精确 1:1:1（`t=192.9 s` `314/314`、`196.3 s` `370/370`、`208.6 s` `805/805`）、`sleeps` 同步升至 `1982`、`errs=0 hangs=0`，`12.3 s` 内 435 次提交 / 224 帧 120 Hz 零拷贝；镜像 `gen/img/boot-v56b-gpu-irq-zeropoll-20261210.img`，SHA-256 `50144db6…a21fd4d`）。同日更早 **M4-A3（`v55b`）120 Hz 零拷贝显示 + Data 卷启动竞态修复已实机验收全绿并本地提交**：`vsync=120` 配 `vsync-fixed=1`/`dpu-scanout=2`/`dagu-epss=1`；硬件 INTF1 回读 `per=0x11dd92 = 427 × 2742`、`45.58 s` 累计 `fc=0x143c=5180` 帧证物理扫描 120 Hz，`disp_hz=120`/`disp_cp=0`/`disp_dir==disp_ret`、`log.screen=0`；新增 `patches/xnu/dagu-data-mount-wait.patch`（31 行，`native_owner_data_prepare()` 里对 `native_ram_block_volume_seed()` 做 `100 × 100 ms` `IOSleep` 退避）根治 `dagu-epss=1` 提频后 `Data` 卷注册抢跑 panic；提交 `46a81ef` + `8bf2a57`，镜像 `gen/img/boot-v55b-display-120hz-datawait-20261210.img`，`169,926,656 B`，SHA-256 `7dfe3247…d3907b180`）。同日更早 **M4-B（`v54`）SM8250-AC EPSS CPU 调频**（三簇厂家 LUT 逐档对齐、`mode 1`/`mode 2` 真调频 500 µs 内 `verified`、`cpu.*` 全通；提交 `bc9b020`）、**M4-A2（`v52`）零拷贝直扫**（单帧 CPU 拷贝 `23.1–24.2 ms` → `0 µs`、`backboardd` 空闲 CPU `9.6%` → `1.46%`；提交 `5463893`）、**M4-A1（`v51`）**（`vsync=60` 刷新属性门控 + 250 ms idle watch，`31.3%` → `9.6%`；提交 `84d88f1`）。**90°/270° 横屏**真正拒因已钉死为用户态 `AdrenoMetal` 对 `rotation != 0` 的 texture 硬拒（`NativeBridgeMetalFrontend.mm:6269-6295` → `bridge/NativeMetalTexture.rs:73-75`）；用户拍板主线性能优先、横屏专题延后，顺序 **M4-A2 ✅ → M4-B ✅（`v54`）→ M4-A3 ✅（`v55b`）→ M4-C ✅（`v56b`）→ M5-1 ✅（`v58`）→ GPU M5 余项（每进程页表 / `GetSurfaceGen`）**。上一阶段：M3 USB Phase 2 的 L1 已 2026-12-09 收口于 `v50`（[`modules/usb/status.md`](../modules/usb/status.md)）；M2 Audio Phase A–E 已 2026-12-08 全部收口。
> **2026-12-10 追加（M5 无线）**：**蓝牙 Phase C-1（`v73`/`v75`）与 Wi-Fi Phase C-1（`v77`）均已真机验收**——蓝牙在 SE6 拿到 GIC **SPI 607（INTID 639）**真中断并吸收原生 QCA IBS（`poll_fallback=0`），`bt.sk start` 把 `com.apple.uart.sk.bluetooth` + Skywalk kpipe + `kern.qbt_*` 三件套架起来（`state=running boot=0 baud=3200000`，零 panic，host 1,742 checks）；Wi-Fi 一条 `wifi.phasec` 直达 **AMSS Mission Mode**（`cstg=10 cerr=0 cfail=0x000 bhi_st=0x80005eed bhie_st=0x80005eee ee=2 gfsr=0 ms=345`，345 ms 装完 9 段 4,352,144 B `amss20.bin`，host 1,797 checks），四份固件 `present=0xF`。最新归档镜像 `gen/img/boot-v77-wifi-ep-link-bhie-20261210.img`（`169,926,656 B`，SHA-256 `1ecb730e…76cb3e6`）；两端下一阶段都是 **C-2**（蓝牙 [`modules/bluetooth/phase-c2-plan.md`](../modules/bluetooth/phase-c2-plan.md)、Wi-Fi [`modules/wifi/status.md`](../modules/wifi/status.md) §5）。

---

## 1. 现状基线（已点亮模块一览）

| 模块 | 代码 / 资产位置 | 硬件与通路事实 | 当前状态 |
|---|---|---|---|
| **Boot & 双系统** | `../uefi-dagu/Platforms/Xiaomi/daguPkg/`、`board.toml` | Mu-Silicium UEFI + DarwinBoot，`unixnu` 分区 48 GiB（LBA `0x113AF00..0x1D3AEFF`），与 Android 双系统共存 | ✅ 稳定可用 |
| **UFS 存储与持久日志** | `package/drivers/UfsDisk/`（原 `NativeUfs` 已归档 `_NO_USE/`）、`package/core/Common/bootlog/BootLog.cpp` | APFS 根卷/Data 卷持久化（`data-persist=2`），`unixnu` 末 32 MiB 为 BootLog 持久窗口 | ✅ 稳定可用 |
| **Display 显示输出** | `package/Display/DaguDisplayGlue.cpp` + `GopFramebuffer` + `package/NativeUfs-dagu/`（显示侧 stage 1） | 1600×2560 BGRA8888（**L81A 面板硬件原生 120 Hz，`v55b` 起已启用 `vsync=120`**），`0x9c000000` GOP 扫描输出，`gop-dst-wc=1`，`display-scale=2`，`artwork-display-gamut=sRGB`；**DPU 零拷贝直扫**（`dpu-scanout=2`；双 VIG 各 `800×2560` 共享 `0x9c000000`，`VIG1.SRC_XY.x=0x320`、`stride=0x1900`、`CTL0_FLUSH=0x1018`，DPU SID `0x0820` 走 ABL 预建的掩码 `0x402` SMR / `apps_smmu` bank 4）；**原厂 VSYNC 已真实绑定**（`_native_legacy_vsync_notify = 0xfffffff005796720`、`_native_legacy_set_refresh_properties = 0xfffffff00579ebb8`）；**刷新属性门控由 M4-A1 修正**（`patches/dagu-display-vsync60.patch`，102 行），**`INTF1`/`INTF2`（`0x6a800`/`0x6b000`）只读时序回读由 M4-A3 加入**（`patches/dagu-display-scanout-kona.patch`，76 行） | ✅ 基础出帧稳定；**M4-A2（`v52`）✅ 零拷贝直扫**：单帧 CPU 拷贝 `0 µs`、`backboardd` 空闲 CPU `1.46%`；**M4-A3（`v55b`）✅ 120 Hz 已验收**：`disp_hz=120`、硬扫 120 Hz（`INTF1 per=0x11dd92=427×2742`）、`log.screen=0` |
| **Touch 触控** | `package/drivers/Touch/`（`Hx83121` + `GeniSpi` + `DaguHidInput`） | Himax HX83121A @ QUPv3 SE4 SPI（`0x990000`），IRQ TLMM 39 / RST TLMM 100 | ✅ 桌面触控可用 |
| **Backlight 背光** | `package/drivers/Backlight/`（`DualKtz8866` + `GeniI2c`） | 双路 Kinetic KTZ8866 @ QUP wrap1 SE1/SE3 I2C `0x11`，共享 HWEN TLMM 139（0–2047） | ✅ 亮度控制可用 |
| **Buttons 物理按键** | `package/drivers/Buttons/` | PM8150 SPMI observer 只读通道：电源/音量减（PON `0x810`）、音量加（GPIO6 `0xC05`）→ 复用 `DaguHidInput` | ✅ 按键事件可用 |
| **KeyStore & PMGR 垫片** | `AppleKeyStoreState`、`package/KeyStore/`、`package/Power/PlatformPower.cpp` | `aks=1` 解决 `liveactivitiesd` 崩溃；`ApplePMGRNub` 垫片解锁 AMFI | ✅ 稳定可用 |
| **USB Phase 1（CDC 控制台）** | `package/drivers/Usb/`（`dagu-usb=1`） | USB CDC-ACM `/dev/cu.usbmodemDAGUDBG011`：实时 `msgbufp` 日志、GSC1 截屏、`reboot fastboot` | ✅ 日常主调试通道（`legacy` 身份保留，可随时回退） |
| **USB Phase 2（原生 usbmux 设备链路，M3）** | `package/drivers/Usb/`（`dagu-usb-id=apple`；`DaguUsbMux`/`DaguUsbHostMarker`）、`scripts/dagu/dagu-lockdown-pairtrust.py`、`patches/xnu/*` | 同一 DWC3 控制器上 3 接口 IAD 复合：CDC 控制 0 + CDC 数据 1 + vendor 2（`0x05AC/0x8600`）；vendor bulk 对（dep6/dep7）运 `AppleUSBDeviceMux` 帧，proto 6 真 TCP 段桥接到内核 socket `127.0.0.1:62078` → lockdownd；补丁 `ask_user_to_trust` + `/usr/libexec` union-mount + TC `constraintCategory=7`；**TCP `seq`/`ack` 为 32 位 RFC 793**（mux v2 帧头 `txSeq`/`rxSeq` 仍 16 位） | ✅ **L1 达成并收口（2026-12-09，`v50` 真机）**：识别/配对/`syslog live`/`afc`（256 KiB / 1 MiB 逐字节一致）/`crash ls`（407 条）全通，host 单测 2,230 checks；主机 `idevice*` 因 `PairRecordPath` 不兼容不可用（改用 `pymobiledevice3`） |
| **Adreno 650 GPU / Metal** | `package/drivers/Adreno650/`（详情见 [`ARCHITECTURE.md`](../../package/drivers/Adreno650/ARCHITECTURE.md)） | GMU 冷启动 + CP 自检 + SMMU + ZAP(PAS 13) + 8 槽多客户端 + sRGB/XR10 前端；**`A650BoArena` `other_busy=1` 并发缺陷已根治**（`Entry::pending_iova` + 跨连接重叠检查 + `ReentrantSmmu` 回归锁单测）；**中断为真 GIC SPI 300 / INTID 332**（`armcpu_spi_attach` + ISR `0x201` 读 / `0x37` 应答 + fence `thread_block` 真睡眠，`dagu-gpu-irq=0` 可回退轮询）；**`dagu-gpu-async=1` 异步提交**（入环即返、显示端 `FenceProgress()`、cache/BO-drain 护栏） | ✅ **A6 达成**（`fl55` 全彩桌面）；`v12g`/`v12h` 长跑 `other_busy=1`/`map refused` 归零；**GPU M6 真中断 ✅ `v56b`（`fde98c4`）**：`gpu_fence == count == wakes` 1:1:1（峰值 `805/805/805`）、`sleeps=1982`、`errs=0 hangs=0`；**M5-1 异步 `Submit` ✅ `v58`（`3cde262`）**：`gpu_fence == count == wakes == iss == ret`（`314/427/594`）、阻塞等待 `76` vs 同步 `766`（约 10×↓）、零撕裂零故障 |
| **可观测性与基础闭环（M0）** | `package/core/Common/debug/`、`package/Monitor/`、`package/drivers/Power/`、`~/tools/lhs-tools/usb/` | `DebugUtil v2` + `DebugTrace` 16 KiB 无锁计时环；`DaguMonitorSnapshot` 160 B + Mac 看板 + `DaguHud` 板载悬浮窗；`PE_halt_restart` PSCI 关机/重启闭环 | ✅ **已达成**（v10 真机验收全项 PASSED；遗留：长按电源键无响应、滑动关机卡灰屏） |
| **Sensors Hub P0（M1）** | `package/drivers/Sensors/`（`hub/` + `dagu/` + `qcom/`，`scripts/dagu/dagu-sensors.py` → `libDaguSensors.a`） | `dagu-sensors=15`：霍尔 GPIO 110/121（NORTH，`pull=3`）→ `IOPMrootDomain` Clamshell + `DaguBacklight`；双 TI BQ27Z561（SE0 `0x980000` / SE13 `0xa94000`，1S2P 合成）→ PM8150B SID 2 `qpnp-smb5` → `IOPMPowerSource`；**合成 Motion HID** 3 台独立 `IOHIDDevice`（`SPU`/`Built-In`/Report ID 5 `0xff0c`） | ✅ **P0-1/P0-2/P0-3（v11b）+ P0-4 `p`/`ud` 旋转（v12h）已实机验收**；90°/270° 横屏 2026-12-10 定因（用户态 Metal rotation 拒绝）→ 延后专题 |
| **充电提流（M5）** | `package/Power/charging/`（`DaguCharging.{h,cpp}` + `DaguChargingCore.h` 决策引擎）、`package/_Qcom/DaguSpmiV5.h`（SPMI PMIC arbiter v5，全树唯一一份）、`scripts/dagu/dagu-charging.py` → `libDaguCharging.a`、`chg.*` 控制台 | PM8150B **SMB5**：AP EE0 拥有 CHGR/DCDC/USBIN/TYPEC 四外设（`own=0/0/0/0`）；**只写** `0x1340` USBIN_CMD_IL / `0x1342` ICL_OVERRIDE / `0x1370` ICL_CFG / `0x1061` FCC_CFG（50 mA/LSB）；**绝不写** FV `0x1070` / ITerm `0x1067`/`0x1068` / Ship `0x1240`；ICL/FCC 双轨 **3000 mA 硬夹**；因 `jeita=0x00` 自带 **SW JEITA**（1 s 巡检，`≥42°C` 降流 `≤1000 mA`、`≥48°C` 停充、恢复窗 `3..45°C` 迟滞） | ✅ **Step 1/2 已真机验收（`v59`/`v60`，2026-12-10）**：`icl 500→2500/2500/2500/2500 mA`、`fcc 2000→2500 mA`、`ovr 0x00→0x01`、电池 `+596 mA`（掉电）→ **`−1305 mA`（净充入）**、`26.6°C`/`zone=normal`、`w=5 r=0 e=0`；host 329+4669+93 checks |
| **Bluetooth Phase A/B/C-1（M5）** | `package/drivers/Bluetooth/`（`DaguBtProbe.{h,cpp}`、`DaguBtCore.h`、`DaguBtPhaseB.h`、`DaguBtTransportCore.h`、`DaguBtSkCore.h`、`DaguBtSkywalk.cpp`、`DaguBtIrqTransport.cpp`、`tests/`）、`scripts/dagu/dagu-bluetooth.py` → `libDaguBluetooth.a`、`bt.*` 控制台 | QCA6390 BT 走 **GENI UART SE6**（`0x998000`；GIC **SPI 607 / INTID 639**；GPIO **16–19**（`qup6`）、reset GPIO **21**、sw-ctrl GPIO **124**；RCG `0x17730`）；Phase A = 投 QUPv3 wrap0 + SE6 时钟 → 115200 8N1 → `HCI_Reset`；Phase B = 3.2 Mbit/s + 777 片 TLV + 24 片 NVM → BT 5.2 + 3 秒扫描；**Phase C-1 = SE6 真中断 + 原生 QCA IBS（`0xFD`/`0xFC`/`0xFE` 吸收）+ `kern_control`/Skywalk kpipe/`kern.qbt_*` 三件套** | ✅ **Phase A `v66`、Phase B `v68`、Phase C-1 `v73`+`v75` 全部真机验收**：`outcome=ok stage=9/17`、BT 5.2、扫描 4 台真实 BLE；C-1 `irq spi=607 intid=639 count=6 wakes=2 rx_bytes=28 rx_frames=2 poll_fallback=0 ok=1`、`bt.sk` `state=running boot=0 baud=3200000 fw=htbtfw20.tlv@3` 零 panic，host **1,742 checks**；**下一阶段 C-2** = `BlueTool`/`QcaBTType0` union-mount + TrustCache（[`modules/bluetooth/phase-c2-plan.md`](../modules/bluetooth/phase-c2-plan.md)） |
| **Wi-Fi Phase A/B/C-1（M5）** | `package/drivers/Wifi/`（`DaguWifiPhaseA/B/C.{h,cpp}`、`DaguWifiCore.h`、`DaguWifiBoard.h`、`DaguWifiPhaseC.h`、`DaguWifiFirmware.h`、`tests/`） → `libDaguWifi.a`、`wifi.*` 控制台 | Wi-Fi 走 **PCIe0 + `cnss-qca6390`**（EP `17cb:1101`）：Phase A = WLAN_EN/PERST# + `pcie_0_gdsc`/十条 GCC 分支 + 99 步 QMP PHY + LTSSM→L0（12 ms）；Phase B = 私有 stage-1 **CB 72**（CB 73 留给 UFS 共享 bypass）+ PARF 256 槽清零 + 32-bit IOVA `0xA0000000`（`T0SZ=32`）+ arena 尾部 MSI sink `0xA07FF000` + MHI/BHI 首读；Phase C-1 = `BUS_MASTER` + BHI SBL 512 KiB + MHI 上下文 + BHIe 9 段 `amss20.bin` → **AMSS Mission Mode** | ✅ **Phase A `v62`、Phase B `v69`、Phase C-1 `v77` 全部真机验收**：`stg=9 err=0`、`bstg=10 berr=0`、`v77` `cstg=10 cerr=0 cfail=0x000 bhi_st=0x80005eed bhie_st=0x80005eee ee=2 gfsr=0 ms=345`（345 ms / 9 段 4,352,144 B）；四份固件 `present=0xF`，host **1,797 checks**；**下一阶段 C-2** = MHI QMI 通道 20/21 下发 `regdb`/BDF/`m3`（[`modules/wifi/status.md`](../modules/wifi/status.md) §5） |

> **内存现状（2026-12-08，v12h 实测）**：`board.toml:158 owned_memory_size = 0x180000000` = **6 GiB**（`dram_size` 仍 7 GiB，`dts/dagu.dts` 不动）；真机 `vm_page_bootstrap: 1510324 free + 62540 wired = 1,572,864 页 = 精确 6.0 GiB`，桌面 `free: 2159M`（`act: 771M`、`wire: 845M`）。**4 KiB bootstrap 16 页是精确硬上限**，再往上需要更大的 bootstrap 页表，不能只改数字 —— 细节见 [`hardware.md`](hardware.md)。
> **当前最高焦点**：**M5 无线已到 C-1（充电 Step 1/2 ✅ `v59`/`v60`；蓝牙 Phase C-1 ✅ `v73`/`v75`；Wi-Fi Phase C-1 ✅ `v77`；两端下一阶段都是 C-2）与 GPU M5 余项（每进程 GPU 页表 GAP-22、`GetSurfaceGen`(20)）并行**。**M5-1（异步 `Submit` + 显示 fence/cache/BO-drain 护栏）已实机一次验收并本地提交 `3cde262`**：`dagu-gpu-async=1` 时 `SubmitIbs` 锁内「判空间 → 签 seq → 入环 → 写 WPTR」即返，完成等待交客户端 `kMethodWaitFence`；显示端改问 `A650Cp::FenceProgress()`（`surf_target[0]` 填 `issued`、进度不可信按未完成等），并补 cache（提交前 clean+invalidate、retire 后复刷）与 BO-drain（`BoFree` 在途 `Busy`、关连接等不到 retire 跳过回收）护栏；实机 `gpu_fence == count == wakes == iss == ret`（`314`/`427`/`594`）、`sleeps=76/110/115`（同 `count=314` 同步为 `766`，约 10×↓）、`errs=0 hangs=0`；全机回归（120 Hz 零拷贝、EPSS `mode=1`、sensor `0xf`、audio `amp 0xf`、usbmux `DAGUDBG01`、`log.screen=0`）全绿，宿主 `Adreno650` + `UsbDagu`（2230 checks）全绿；镜像 `gen/img/boot-v58-gpu-async-m5-20261210.img`（SHA-256 `89eaf424…6ef6a7`）。此前 M4-C `v56b`（`fde98c4`，真中断）、M4-A3 `v55b`（`46a81ef` + `8bf2a57`）、M4-B `v54`（`bc9b020`）、M4-A2 `v52`（`5463893`）、M4-A1 `v51`（`84d88f1`）均已验收。**M3 USB Phase 2 的 L1 已于 2026-12-09 达成并收口于 `v50`**（详见 [`modules/usb/status.md`](../modules/usb/status.md)）；M2 Audio 已于 `v18d`/`v18e` 全部收口（[`modules/audio/design.md`](../modules/audio/design.md) §2.3）。
> **90°/270° 横屏（M1 P0-4 移交；2026-12-10 定因，专题延后）**：`p` 竖屏 / `ud` 倒立已可用；`ll`/`lr` 能触发 iPadOS 旋转（`SpringBoard` `0.09 s` 完成 `SBRotateScenesWorkspaceTransaction`），但画面仍为竖屏。真因是**用户态 `AdrenoMetal` 硬拒 `rotation != 0` 的 texture**（`NativeBridgeMetalFrontend.mm:6269-6295` → `bridge/NativeMetalTexture.rs:73-75`），`backboardd` 连 `[740×1600]`/`[2560×1600]` BGRA framebuffer 都 `Failed to allocate`，内核 `gpu bo` verbose 证其对 `[2560×1600]` 零 `BoAlloc`/`BoImport`；`NativeLegacyDisplay.cpp:1939-1953` 亦只接受未变换 `1600×2560`（`options==0`）⇒ **不是 UI-session stall，也无需 stackshot**。参照机 `gts7xlwifi` 同样只做到竖屏。**用户拍板：横屏需在用户态实现旋转渲染目标，作为独立专题延后**；取证见 [`modules/display/notes.md`](../modules/display/notes.md) §2.3，事实见 [`modules/sensors/hardware/p0-facts.md`](../modules/sensors/hardware/p0-facts.md) §4.2。
> **M0 已关门（2026-12-07）**：`DebugUtil v2` + `DebugTrace` 计时环 + `DaguMonitor` Step 1/Step 2 `DaguHud` + `PE_halt_restart` PSCI 闭环 + 全仓 7 包 `types.h` 全部 v10 真机验收 PASSED；关机链路另有两项已知遗留（长按物理电源键无响应、设置内滑动关机卡背光灰屏）按用户决定「当后边遗留项，后续再看」。
> **推进顺序**：~~M0 基础设施与可观测性~~（✅ 已达成）→ ~~M1 Sensors~~（P0-1..P0-4 ✅，横屏延后专题）→ ~~M2 Audio~~（✅ **Phase A/B/C/D/E 全部真机验收通过并收口**：`v13`/`v14b`/`v15d`/`v16c` + **Phase E ✅ `v18d`/`v18e`**）→ ~~M3 USB Phase 2~~（✅ **L1 达成 2026-12-09 并收口于 `v50`**，详见 [`modules/usb/status.md`](../modules/usb/status.md)）→ **M4 Display/GPU 进阶优化**（**M4-A1 `v51` ✅** → **M4-A2 `v52` ✅ 零拷贝直扫** → **M4-B `v54` ✅ EPSS 调频** → **M4-A3 `v55b` ✅ 120 Hz 零拷贝显示** → **M4-C `v56b` ✅ GPU M6 真中断** → **M5-1 `v58` ✅ 异步 `Submit`** → 下一步 **每进程 GPU 页表（GAP-22）/`GetSurfaceGen`(20)**）→ **当前：M5**（S0 取证已完成；**充电 Step 1/2 ✅ `v59`/`v60`**、**蓝牙 Phase C-1 ✅ `v73`/`v75`**、**Wi-Fi Phase C-1 ✅ `v77`**，两端下一阶段都是 **C-2**；NS803 跳过；GPU M5 余项并行）。

---

## 2. 总览路线图（M0 → M5）

```mermaid
flowchart LR
    M0["M0 基础设施与可观测性: DebugUtil v2 / 监控 / 电源重启"]
    M1["M1 Sensors Hub: 霍尔 / 电量 / 充电 / 温度 / 横屏 → SLPI"]
    M2["M2 Audio ✅: S0取证 → ADSP → 4×CS35L41 → HAL → 麦克风"]
    M3["M3 USB Phase 2: QcomDwc3 → 热切换 → usbmuxd"]
    M4["M4 Display & GPU 进阶: Trace定因 → 零拷贝 → GPU M5/M6"]
    M5["M5 Wireless 与扩展外设: Wi-Fi/BT / 键盘盖 / 马达 / 相机"]

    M0 --> M1
    M0 --> M2
    M0 --> M3
    M0 --> M4
    M1 -. "电量/温度/电池指标" .-> M0
    M3 -. "userspace 日志与文件传输" .-> M4
    M4 --> M5
```

| 阶段 | 大模块 | 核心目标 | 依赖关系 | 阶段完成标志 |
|---|---|---|---|---|
| **M0** | **基础设施与可观测性** | 统一日志/Trace、实时性能与状态监控、完善重启/关机闭环 | 无（**✅ 2026-12-07 v10 验收通过，已关门**） | ✅ USB/Mac 仪表盘与板载悬浮窗可见核心指标；日志可热控不淹没 `msgbuf`；重启链稳定 |
| **M1** | **Sensors Hub** (`package/drivers/Sensors/`) | 磁吸翻盖、真实电量与充电态、系统原生横屏、温度采集；探索 SLPI 真实 IMU/光感 | M0 ✅（监控出口共用） | P0 四件套真机可用（P0-1..P0-3 ✅ v11b；P0-4 `p`/`ud` ✅ v12h，90°/270° 横屏转 M4）；SLPI 完成 P1-0 止损判定（通过则接真实自动旋转/亮度） |
| **M2** | **Audio** (`package/drivers/Audio/`) | 四扬声器功放出声 + CoreAudio 接入 + 麦克风全双工 | M0 ✅ + S0 取证 ✅（2026-12-08） | ✅ **Phase A/B/C/D/E 全部真机验收通过（M2 收口）**：`v13` 4× CS35L41 Rev B2；`v14b` ADSP 144 ms + TCS 1 + GLink/Q6AFE 各 6 ms；`v15d` TDM 6.144 MHz + 24/24 DMA + 四扬声器逐颗 440/554/659/880 Hz；`v16c` CoreAudio 系统出声（`hal mount stage=5 status=0`、`host_clock hz=19200000`、`audio.ping 5 ms`）。**Phase E（`v18d`/`v18e`）实测**：4× WCD938x 模拟麦 → `swr2` → Bolero DEC0，`audio.wcd probed=1 init=1 mic=1 rc=0 stage=12 chip=00000d01`；`audio.mic 0..3 1000` 四路 `rc=0 got=100/100 96000B`（peak 6447/102/94/2225）；`audio.cap 0 2000` → `periods=199(+199) gained_peak=932`，与 `audio.tone 0xf 440 4000` 并发 `periods=347(+148) gained_peak=428`（真全双工） |
| **M3** | **USB Phase 2** | 原生 usbmux 设备端 + `lockdown` 联通（同控制器 Apple 复合身份，非 XDCI 移交） | M0（CDC 兜底保留） | ✅ **L1 达成并收口（2026-12-09，`v50` 真机）**：宿主机 `pymobiledevice3` 识别/配对、实时 userspace syslog（4 s = 1,317 行）、`afc` 256 KiB / 1 MiB 双向逐字节一致、`crash ls` 407 条、TCP 序号 32 位（host 单测 2,230 checks），免 TWRP |
| **M4** | **Display & GPU 进阶优化** | 零拷贝显示、EPSS 调频、GPU 真中断/异步提交/每进程页表/`CP_SMMU_TABLE_UPDATE`/Cache 收底 | M0 + M3 ✅ | ✅ **内核侧收官（2026-12-10–13，`v51`–`v119`）**：DPU 零拷贝 60/120 Hz + EPSS 三簇调频 + GPU SPI 300 中断 + 异步 Submit + GAP-22 每进程页表 + `0x53` 硬件切表 + `CacheMaint` 降 400×（`v119`）；90°/270° 横屏旋转渲染目标（用户态 `AdrenoMetal`）顺延 |
| **M5** | **Wireless / Video / 平台架构收口** | 充电提流、BT/Wi-Fi 联网、IRIS2 硬解+硬编、整仓 SoC 解耦、`HWMonitor` v3、`SysHook`、GNU Make 构建体系 | M0–M4 ✅ | ✅ **核心全线真机验收通过（2026-12-10–16）**：SMB5 2.5A 充电（`v60`）、QCA6390 蓝牙（`v87`）与 Wi-Fi 5GHz 联网（`v95b`）、PM8150 RTC + `fairplayd` 修复（`v111`）、IRIS2 `AppleD5500` 4K60 硬解（`v154`）+ `VtParavirt` `,ver=3` 硬编（`v159`）、四层 SoC 解耦（Wave 0–4）+ `HWMonitor` v3 + `SysHook` Phase 1–2 + 19 目录 GNU Make 构建体系（`72b02b3` / `boot-mk-build-20261216-1721.img` 全绿）；NS803 键盘盖无实物跳过，Camera 暂未立项 |

---

## 3. 分模块拆解与点亮流程

### M0：基础设施与可观测性（✅ 已达成，2026-12-07 v10 真机验收通过）

**目标**：让后续每个硬件模块的 bring-up 与性能调优都具备「低噪声可热控日志 + 实时量化指标 + 稳定一键重启」，避免靠猜和反复进 TWRP。

- **子模块拆分**：
  1. **`DebugUtil v2`**（`package/core/Common/debug/`）：在现有按 Tag/Level 过滤基础上，升级为两级掩码（编译期裁剪 + 运行期按模块/子域动态掩码）、轻量 Trace 计时点、与 `pe_kprintf` 联动抑制刷屏，并接入 USB CDC 热控命令（运行期开关日志与 Trace）。
  2. **实时监控体系**：
     - **Step 1（内核只读出口 + USB/Mac 仪表盘）— ✅ 已落地**：`package/Monitor/DaguMonitor.{h,cpp}` 暴露 160 B 稳定 ABI 的 `DaguMonitorSnapshot`（Uptime / EPSS 3 簇 CPU 频率 / VM 内存页 / 背光 / GPU OPP·fence·busy ticks / Display copy·transfer·retire·vsync 与 copy 耗时），Display 与 A650 侧为只读统计 getter（弱符号调用，子系统未就绪不崩）；USB CDC 提供 `stats` / `stats.on [ms]` / `stats.off` 周期流；Mac 侧零依赖 Python 仪表盘 `_work/tools/monitor/dagu-monitor.py`（终端 TUI、`--web` SSE 曲线、`--csv` 落盘、`--mock` 离线冒烟）。
     - **Step 2（`DaguHud` 板载悬浮窗）— ✅ 已落地**：`package/Monitor/DaguHud.{h,cpp}`（Kernel GOP Scanout Overlay，零外部 SDK / 零 TrustCache / `Keep Data` 直用）直接消费已冻结的 160 B `DaguMonitorSnapshot`，纯整数 5×7×3 位图渲染 FPS / Copy ms / GPU MHz·busy% / CPU 3 簇 / Free MEM / 背光，支持 `dagu-hud=1` 及 USB `hud.on/off/pos/status` 瞬时刷新。
  3. **电源与重启补齐**（`package/drivers/Power/` + `package/drivers/Usb/`）：✅ 已落地：`PlatformPower.cpp` + `DaguPowerDispatch.h` 原子注册 `PE_halt_restart`，按 `reboot.probe` 实证走 PSCI 1.1 `SYSTEM_OFF` / `SYSTEM_RESET`（前先无阻塞停 DWC3 `RUN_STOP`），Panic 通知类返回 `0` 不误触发；USB `reboot.fastboot` / `reboot fastboot` 互通。
- **大致流程**：`DebugUtil v2` 两级掩码与 USB 热控 → 内核只读监控出口 + Mac 端仪表盘 → 补齐 `PE_halt_restart` / `DebugTrace` 无锁计时环 / `DaguHud` 板载悬浮窗 → v10 真机收官验收。
- **前置依赖与验收里程碑**：
  - 依赖：基于现有 USB Phase 1（`dagu-usb=1`）与 `DebugUtil` 骨架。
  - 验收：① ✅ v9 实机已验证 USB 热控日志与 Mac 仪表盘（驱动日志仅 48 行，`stats` / `dagu-monitor.py` 全通）；② ✅ **v10 真机验收全部 PASSED（2026-12-07）**：`DaguHud`（`hud.on`/`hud.off`/`hud.pos`/`hud.status`）、`DebugTrace`（`trace.on`/`trace.dump`/…）与 M0 其余检查项均按预期通过。

#### M0 实施进展（2026-12-07）

**✅ 已完成**
1. **全机硬件模块点亮大纲已落盘**：即本文（`knowledge/dagu-roadmap.md`）+ [`bringup-playbook.md`](bringup-playbook.md)。
2. **监控基础设施 Step 1**：已通过归档编译 / 符号 / 烟雾测试（见上 §M0-2 Step 1）。
3. **`DebugUtil v2` + `pe_kprintf` 治本联动 + 全仓迁移与日志瘦身**（详见 [`../../package/core/Common/ARCHITECTURE.md`](../../package/core/Common/ARCHITECTURE.md)）：
   - 4 文件结构：`DebugTags.def`（模块/子模块唯一真源）、`DebugUtil.h`、`DebugUtil.cpp`、`DebugConsole.cpp`；
   - **5 行 `eff[MODULE_MAX][LVL_COUNT]` 默认全 0**（全静默，不存在“全局默认级别”），每模块 64 子模块强类型绑定，子模块枚举**去 `SUB_` 前缀**；
   - 删 `LOG_BOOT` / `LOG_FATAL` / 旧版 `LOG_S_*`，只留无条件 `LOG_ALWAYS`；
   - Release 用 `#if` 裁剪掉 `V/D`（连同格式串一起消失），可用 `-DDAGU_COMPILE_LOG_V=1` 单独打开；
   - 与 `pe_kprintf` 联动：`dagu-video-console` 解析一次（`STARTUP(TUNABLES)`），`=0` 全程原生快路径、`=1` 首帧桌面无缝切快路径——两个补丁（`dagu-log-kprintf-panic.patch` 471 行、`dagu-display-video-physical.patch` 83 行）共同守护符号 `dagu_video_console_active`；
   - USB CDC 接入 `DebugUtil::HandleCommand`：`log.level` / `log.status` / `log.list` / `log.enable` / `log.screen` / `log.help`，且保留 `log` / `replay` / `log.on` / `log.off`；
   - 全仓 Display / Backlight / Touch / Buttons / USB / KeyStore / NativeUfs（保留 `IOLog` 套 `ShouldLog`）/ Adreno650 全部迁完并完成日志瘦身（删冗余、`INFO` 极简、细节降 `D/V`）；
   - 通过 `Adreno650/tests/run-host-tests.sh`（含 `TestDebugUtilV2` 掩码契约用例）与单 TU `-Werror` 验证。

**✅ 2026-12-07 全部收尾项已落地并通过 v10 真机验收**
- 全仓 **7 个包** `package/core/Common/types.h` 规范化重构已合入（commit `6971fea` / `1d21cff` / `1f90ba6`），v9 真机全链路已验收通过；
- **`DebugTrace` 16 KiB 无锁计时环**：`package/core/Common/debug/DebugTrace.{h,cpp}` + `DebugConsole.cpp`（`trace.on/off/clear/status/dump/help`），已埋点 Display copy/vsync 与 GPU `SubmitIbs`，28 条单测全绿；
- **监控 Step 2 `DaguHud` 板载悬浮窗**：`package/Monitor/DaguHud.{h,cpp}`（消费冻结 160 B `DaguMonitorSnapshot`、整数定点 5×7×3 渲染、4 锚点边界裁剪、`hud.on/off/pos/status` 瞬时绘制），`hud_host_test.cpp` 全绿；
- **`PE_halt_restart` 平台重启/关机闭环**：`package/Power/{DaguPowerDispatch.h,PlatformPower.cpp}`（PSCI 1.1 `SYSTEM_OFF`/`SYSTEM_RESET` + 无阻塞 `dagu_usb_quiesce_for_reset`），`power_host_test.cpp` 全 12 个 `kPE*` 单测全绿。

**⏸️ M0 遗留项（用户决定「当后边遗留项，后续再看」，不阻塞 M1）**
1. **长按物理电源键无系统响应**（电源键长按未触发系统关机/重启动作；根因待查）。
2. **设置 → 通用 → 关机（滑动关机）卡在背光灰屏**：未走 `PE_halt_restart` 的 PSCI `SYSTEM_OFF` 路径；当前可经 `~/tools/lhs-tools/usb/usb.sh reboot-fastboot` 恢复。

> **门禁结论**：v10 真机验收已通过，**M0 正式关门**（✅ 已达成，含上述电源关机遗留项）；**当前焦点转入 M1 Sensors Hub**。

---

### M1：Sensors Hub（`package/drivers/Sensors/`）—— P0-1..P0-3 ✅（v11b）+ P0-4 `p`/`ud` ✅（v12h）；90°/270° 横屏转入 M4

> 详细硬件盘点、目录布局与分阶段设计见 [`modules/sensors/design.md`](../modules/sensors/design.md)。

**目标**：建立「采集层与上报层解耦」的统一传感器 Hub，先零 SLPI 依赖交付体验收益最高的翻盖/电量/横屏，再用最小探针判定 SLPI 真实传感器可行性。

- **子模块拆分**：
  1. **`hub/`（唯一 IOKit 上报面）**：`DaguSensorHub` 统一样本分发 ✅、`DaguSensorHid`（3 台独立 owned `IOHIDDevice`，`Transport="SPU"`、`Built-In=true`、Report ID 5）✅ v12h、`DaguLidClamshell`（`IOPMrootDomain` 合盖熄屏）✅、`DaguPowerSource`（`IOPMPowerSource` 电量/功率上报）✅（v11b 实机状态栏电量与充电图标正常）、`dagu-sensors=<mask>` 门控 ✅（v12h 起 `dagu-sensors=15` 含 Motion）。
  2. **`dagu/`（板级外挂采集，纯 C/C++）**：
     - 霍尔翻盖 ×2（AP TLMM GPIO 110 / 121，15 ms 去抖）+ `DaguHallCore.h` ✅；
     - 电量计 **TI BQ27Z561 ×2**（AP I2C `0x55` ×2，复用 `GeniI2c`：master SE13 `i2c@a94000`、slave SE0 `i2c@980000`）+ `DaguFuelGaugeCore.h` ✅；
     - 合成重力源（`DaguMotionCore.h`：`p`/`ll`/`lr`/`ud` 四向重力矢量 + `raw X Y Z` 标定）✅ v12h（`p`/`ud` 实机旋转流畅；`ll`/`lr` 画面旋转需用户态 `AdrenoMetal` 旋转渲染目标，2026-12-10 定因）。
  3. **`qcom/`（SoC / PMIC 片上采集，纯 C/C++）**：
     - 充电状态 `qpnp-smb5`（PM8150B **SID 2** SPMI observer，`chgr=30 dcdc=31 usbin=33`）+ `DaguPmicPowerCore.h` ✅；
     - 温度采集（SoC TSENS `0xc222000` / `0xc223000` + PMIC ADC5，供监控与热保护使用）⏳ P2-1。
  4. **`slpi/`（高通传感器子系统，按探针结果条件建项）**：PAS `0x0c`（`qcom,ssc@5c00000`）固件加载 + GLINK/QRTR + `sns_smgr` QMI，接入 **LSM6DSO**（6 轴 IMU 自动旋转）与 **TCS3701**（环境光自动亮度）；27 条 Android 软件融合虚拟传感器与磁力计明确不做。
- **大致流程**：`P0-1` Hub 骨架与构建接入 ✅ → `P0-2` 霍尔翻盖熄屏/亮屏 ✅ → `P0-3` BQ27Z561 + SMB5 真实电量/充电态 ✅ → `P0-4` 合成 Motion HID ✅（`p`/`ud` 实机；`ll`/`lr` 稳态转 M4）→ `P2-1` TSENS/ADC 温度并入监控 → `P1-0` SLPI 止损探针（拉取 `slpi.mdt` 与 `sensors/config/*.json` 验 PAS `0x0c` 鉴权）→ 通过则展开 `P1-1..P1-3` 接入真实 IMU/ALS，失败则止损保留合成横屏。
- **前置依赖与验收里程碑**：
  - 依赖：复用已有 `GeniI2c`、SPMI observer 与 `DaguHidInput` 骨架；温度/电量监控消费端对接 M0。
  - 验收：① ✅ **P0-1/P0-2/P0-3 已达成（v11b 真机验收）**：合盖熄屏/背光联动 OK、状态栏真实百分比与充电图标 OK、`sensor.status` 电量/充电/hall 三项实证；② ✅ **P0-4 部分达成（v12h）**：`p` 竖屏与 `ud` 倒立竖屏实机旋转流畅可交互；90°/270° 横屏 2026-12-10 定因为用户态 Metal rotation 拒绝（非内核）⇒ 延后专题；③ P1-0 产出明确可复核结论（SLPI 能否被 TZ 鉴权拉起并公告服务 400）。

#### M1 实施进展（2026-12-07，v11b 真机验收）

**✅ 已完成并通过真机验收（P0-1 / P0-2 / P0-3，代码已提交 `731b86c`：28 文件 / +3866 行）**
- 代码：`package/Sensors/hub/` 8 文件（`DaguSensorTypes.h`、`DaguSensorHub.{h,cpp}`、`DaguLidClamshell.{h,cpp}`、`DaguPowerSource.{h,cpp}`、`DaguSensorHubProbe.cpp`）+ `package/Sensors/dagu/` 6 文件（`DaguHallCore.h`、`DaguHall.{h,cpp}`、`DaguFuelGaugeCore.h`、`DaguFuelGauge.{h,cpp}`）+ `package/Sensors/qcom/` 3 文件（`DaguPmicPowerCore.h`、`DaguPmicPower.{h,cpp}`）+ `package/Sensors/tests/` 3 文件（`sensors_hw_test.cpp`、`sensors_hub_test.cpp`、`run-host-tests.sh`）+ `scripts/dagu/dagu-sensors.py`；配套改动 7 个既有文件（`board.toml`、`configs/dagu_defconfig`、`DaguBacklight.cpp`、`DaguDisplayGlue.cpp`、`DaguUsbCdc.cpp`、`DebugTags.def`、`Sm8250Qcom.h`）。
- 镜像：`gen/img/boot-v11b-sensors-p0-20261207-1640.img`（169,926,656 B），SHA-256 `00717bb81f4a00518830825fdb4a1c667b8208a92e5663027c3fe5a7095ac026`；`dagu-sensors=7`（Hall|Fuel|PMIC），`kernel_args` 610 B，持续运行 **650 s+ 零回归**。
- 实机 `sensor.status` 实证：
  ```text
  [sensor] hub mask=0x7 polls=52641 ferr=0 perr=4 ps=1
  [sensor] hall v=1 lid=0 tab=0 raw=1/1 ovr=0
  [sensor] fuel v=1 on=0x3 soc=94% 4298mV 1135mA avg=1130mA 28.6C 8364mAh/8857mAh cc=390
  [sensor] pmic v=1 usbin=1 chg=1 full=0 flt=0 st=3 apsd=17/1 qc=0 path=149 jei=0
  ```
- 霍尔翻盖：GPIO 110/121 NORTH 上拉 `pull=3` + `IOPMrootDomain` Clamshell + `DaguBacklight` 背光联动实机 OK。
- 电量/充电：SE0/SE13 GENI FW 已由 ABL 预载（`on=0x3`，`master=1 slave=1`）；FCC 实测 `8857 mAh`；PM8150B SID 2 `qpnp-smb5` APID 实测 `chgr=30 dcdc=31 usbin=33`，`IOPMPowerSource` 状态栏电量与充电图标正常。
- **`DaguPowerSource` 已根治 v11 死锁**：父类 `IOPMPowerSource` 在 `__kernel__` 本体，改为正常 `__DATA,__mod_init_func` 早期单线程注册（`dagu-sensors.py` 专门校验该 section 只有 1 条、其余 TU 不得带 `__GLOBAL__sub_I_*`），不再做 `.late.o` / `preModLoad`。
- Host 单测：`run-host-tests.sh` PASS、`sensors_hw_test.cpp` 80/80、`sensors_hub_test.cpp` 0 失败；D-019 双门禁全绿。

**⚠️ 已知非阻塞项**：`perr=4`——650 s 内偶发 4 次 SPMI 读错（`DaguButtons` 10 ms 与 `DaguPmicPower` 2 s 并发访问 SPMI v5 observer 未共锁），UI 无感知，后续加一把共享轻量锁归零。

**⏳ 下一步（P0-4，v12）**：合成 Motion HID 解锁原生横屏；关键 A/B 项与陷阱见 [`modules/sensors/hardware/p0-facts.md`](../modules/sensors/hardware/p0-facts.md) §4。

##### v12h 追加（2026-12-08）：P0-4 阶段成果 + 横屏勘误

- **镜像**：`gen/img/boot-v12h-6g-motion-20261208-0111.img`（169,926,656 B），SHA-256 `cbbe51b4b78cbb0af4a66da7c8caf4ccf09a2035ea68529f21ad7a9142e059a5`；`dagu-sensors=15`（Hall|Fuel|PMIC|Motion），`kernel_args` 611 B。
- **代码**：新增 `package/Sensors/hub/DaguMotionCore.h`、`DaguSensorHid.{h,cpp}`、`package/Sensors/tests/sensors_motion_test.cpp`；改 `DaguSensorHub.{h,cpp}`、`DaguSensorHubProbe.cpp`、`DaguHidInput.cpp`、`DaguUsbCdc.cpp`、`run-host-tests.sh`、`scripts/dagu/dagu-sensors.py`。
- **上报面**：3 台独立 `IOHIDDevice`（Accel / Gyro / Orientation），`Transport="SPU"`、`Built-In=true`；Accel/Gyro 用 `Unit Exponent -3` 的 int16（mg / mrad）+ 双对 `DeviceUsagePairs`；Orientation 用 **10 字节原生 Report ID 5**（`0xff0c/{0x64..0x6a}`）+ `0xff00/0x23` Physical collection + `0xff15/0x02` 64 bit 字段，由事件驱动发送。
- **交互**：开机默认 `p`（竖屏）；`sensor.orient <p|ll|lr|ud|raw X Y Z>` 切向/标定；`sensor.motion <on|off|ts 0|1|2>` 控开关与时间戳注入；`sensors_motion_test.cpp` 173 CHECK，三套 host 单测全绿。
- **实机**：`p`（0°）与 `ud`（180°）旋转流畅、可正常交互。
- **⚠️ 勘误（推翻旧假设）**：`gts7xlwifi` **并未实现可用 90°/270° 横屏**（`UniXNU-gts7xlwifi/README.md:24,29`："rotation currently triggers a GPU-side reset under investigation, so the default holds portrait"）。dagu 在 `ll`/`lr` 能触发 iPadOS 旋转（可见横屏过渡帧），旧记录把 90°/270° 稳态不转记为「UI-session stall」——**2026-12-10 已订正**：真因是用户态 `AdrenoMetal` 硬拒 `rotation != 0` 的 texture，`backboardd` `[2560×1600]` framebuffer `Failed to allocate`，内核侧本就零报错 ⇒ 横屏归 M4 且需用户态旋转渲染目标，延后专题。

---

### M2：Audio（`package/drivers/Audio/`）（✅ 已达成，2026-12-08 v18e 真机验收通过）

> 详细硬件拓扑与分阶段落地路线见 [`modules/audio/design.md`](../modules/audio/design.md)。

**目标**：点亮四扬声器（4× CS35L41）与内置麦克风（~~Bolero DMIC~~ **`v18d` 订正：4× WCD938x 模拟麦 → `swr2` → Bolero DEC0**），并完整接入 iPadOS CoreAudio（可复用同 SoC 同 OS 参考机 `j716f` 约 60–70% 链路）。

- **子模块拆分**：
  1. **`S0 取证`**：Android `su` 一次性拉取 `modem` 分区 ADSP 固件（`adsp.mdt/b*`）及 `/vendor/etc/mixer_paths*.xml`，确认四颗 CS35L41 的 TDM slot 映射并登记 `proprietary-files.txt`。
  2. **`adsp`（子系统与 IPC）**：只读测绘 SMEM（`0x80900000`）/ SMP2P / AOSS QMP / RSC → PAS 1（`qcom,lpass@17300000`，`0x8bb00000 + 37 MiB`，SMMU SID `0x1801`）拉起 ADSP → 打通 IPCC（SPI 229）+ GLink `apr_audio_svc` + Q6AFE。
  3. **`amp`（四扬声器功放）**：4× Cirrus **CS35L41**（`qupv3_se1_i2c` `0x40`/`0x41` + `qupv3_se3_i2c` `0x41`/`0x43`，四条独立 reset GPIO），走 **Tertiary TDM**（`LPASS_BE_TERT_TDM_RX_0/1`，48 kHz / S16_LE）ASP 直通 DAC 先出纯音（绕过 Halo DSP，无需 `.wmfw` 固件），标定四声道方位。
  4. **`hal`（CoreAudio 接入）** ✅ `v16c`：自研 `AudioServerPlugIn`（`DaguAudio.driver`，Bundle `org.unixnu.dagu.audio`）+ **19.2 MHz 时钟补丁**（消除 IO 周期偏长 25% 导致的播放卡顿）+ union-mount `/System/Library/Audio/Plug-Ins/HAL`（保留 `BTAudioHALPlugin.driver`）；设备传输类型用 **`kAudioDeviceTransportTypeThunderbolt`**（21H461 对 `BuiltIn` 强校 DataSource family，不实现即被 `audiosessiond` 拒建路由）；部署**只经 `boot.img` 内 `audio-addon=1` addon**，不落分区/Data 改动，HAL CDHash 进 owner trust 模块。
  5. **`mic`（内置麦克风）** —— `v18d` 实机订正：~~Bolero VA/TX Macro DMIC0..3（LPI GPIO 6/7/8/9，本机无 WSA881x/WCD938x 路径）~~ ⇒ **本机无 DMIC 焊接**；实为 **4× WCD938x 模拟麦 → TX SoundWire `swr2` → Bolero TX Macro DEC0 → `TX_CODEC_DMA_TX_3`**（MICBIAS 2750 mV，`pm8150a_bob` 供电）+ Q6ASM Session 2 全双工。裸机驱动 `package/Audio/dsp/DaguSwrWcd.{h,cpp} + DaguAudioMic.{h,cpp}`。
- **大致流程**：`S0` 取证 ✅ → `Phase A` 只读测绘/I2C 扫 4 颗 `DEVID/REVID` ✅（`v13`）→ `Phase B` 拉起 ADSP 通 GLink/Q6AFE ✅（`v14b`）→ `Phase C` 功放直通纯音 + 标定声道 ✅（`v15d`）→ `Phase D` CoreAudio 插件 + 19.2 MHz 时钟补丁系统出声 ✅（`v16c`）→ **`Phase E` 内置麦克风录音 ✅（`v18d` 内核通路 + 5 处寄存器级缺陷修复、`v18e` HAL 输入通路与真全双工，均已真机验证）**。
- **前置依赖与验收里程碑**：
  - 依赖：`NativeUfs.cpp` 已有 `native_ufs_part_find`/`read` 固件读取接口；S0 取证 ✅ 已完成。
  - 验收：① ✅ **Phase A/B/C 已达成（`v13`→`v14b`→`v15d` 真机全绿）**：4 颗 CS35L41 Rev B2 `0x00035a40/0xb2`、ADSP 144 ms 启动、GLink/Q6AFE 各 6 ms、TDM 6.144 MHz、24/24 DMA 完成、四角逐颗 440/554/659/880 Hz 发声确认（`slot0..3 = BR/BL/TL/TR`，`L=BL+TL`、`R=BR+TR`）；② ✅ **Phase D 已达成（`v16c`）**：iPadOS 音量键、提示音与媒体播放流畅不破音不卡顿——`hal mount: stage=5 status=0`、`service: published=1 opens=1`、`host_clock: kr=0x0 hz=19200000`、`audio.ping 5 ms`、`stream ... rc=0 stage=15`，Settings → Sound 可交互且四扬声器系统音频干净；③ ✅ **Phase E 已达成（`v18d` 内核侧 + `v18e` HAL 侧）**：`audio.wcd` 诊断全绿（`probed=1 init=1 mic=1 rc=0 stage=12`）、`audio.mic 0..3 1000` 四路均 `rc=0 got=100/100 96000B` 且有真实本底噪声/零直流偏置；**原「语音备忘录可录得清晰人声」口径不可用**（本机 iOS 无「语音备忘录」App），改以新增 `audio.cap` 命令行自检 + HAL 输入流验证：`v18e` `audio.cap 0 2000` → `rc=0 adc=0 ms=2000 periods=199(+199) peak=932 resync=0 in_rc=0 stage=32 active=1`（`gained_peak=932`，HAL 输入环有真实数据）；`audio.tone 0xf 440 4000 -18 0123 1`（4× CS35L41 全 `pup=1`、`wr=99/99`）与 `audio.cap 0 1500` 并发 → `periods=347(+148) gained_peak=428`，ASM session 1（播放）+ session 2（采集）同时 `rc=0`，**真全双工成立，HAL 输入已验证**。详见 [`modules/audio/design.md`](../modules/audio/design.md) §2.3。

#### M2 实施进展（2026-12-08，Phase A/B/C/D 真机验收）

| 阶段 | 提交 | 关键实测 |
|---|---|---|
| **A**（`v13`） | `bf789d6` | 4× CS35L41 **Rev B2**（`DEVID` 掩码 `0x00035a40`、`REVID 0xb2`）；`VA/VP` 常供电；GENI FW 读回 `0x303`；`NON-HLOS.bin` 实测 **FAT16/4096 B 扇区**（`DaguFatFs` 兼支持 FAT16+FAT32） |
| **B**（`v14b`） | `e6643be` | ADSP **144 ms** 启动；**RPMh TCS 1**（TCS 0 被 USB 占）；**GLink 6 ms**、**Q6AFE 6 ms** |
| **C**（`v15d`） | `c2169b1` | SMMU **`0x80001801` bypass** + DMA `<4 GiB`；Tertiary TDM **6.144 MHz**（`CLOCK_SET TER_TDM_IBIT=0x204`/`clk_attri=0x1`）；4 颗 `pup=1`；**24/24 DMA 完成**；逐颗发声 `440→BR`、`554→BL`、`659→TL`、`880→TR` |
| **D**（`v16c`） | 设备仓工作区（尚未提交） | `AudioServerPlugIn` 系统出声：`hal mount stage=5 status=0`、`published=1 opens=1`、`host_clock hz=19200000`、`volume scalar=353/1000 db=-31042mB sets=60`、`stream starts=15 stops=15 sent=16129 done=16101 underruns=21 silence=7 rc=0 stage=15`、`audio.ping 5 ms`@907 s；镜像 `gen/img/boot-v16c-audio-phased-20261208.img`（169,926,656 B，SHA-256 `b6341ee1…cde7c063`，HAL `cdhash 0f0d74cf…f767c3`，`page_size=4096`）；host 7 套单测 **1,616 CHECK** 全绿 |

**Phase D 三轮 bring-up 与根因（`v16`→`v16b`→`v16c`）**

1. **`v16`**：设备声明为 `BuiltIn`，但未实现 DataSource（`dSrc`/`dSNA`/`dSID`）family，21H461 的 `audiosessiond` 直接拒建路由 → 系统里看不到设备。
2. **`v16b`**：改 `Thunderbolt`（走通用外置设备默认路由，与参考机 `j716f` 一致）后设备可见，但同时暴露三个内核侧缺陷——`CLOCK_SET` 返回 `status=22`（`ADSP_ENOTREADY`，冷启动 AFE 调度器未就绪）、`DaguAudioLink.cpp` 用 200 ms 无锁 busy-wait 假装持锁、`StartIO` 阻塞且 DMA 立即释放。
3. **`v16c`**：真 `IOLock` 守链路状态机（`IOLockAlloc` 竞态收敛）、`CLOCK_SET` 对 `22` 重试 2.5 s、`StartIO` 改非阻塞请求、DMA 常驻 + **5 s keep-alive**、音量改线性 **`-48..0 dB`** 曲线并逐样本斜坡（滑块/音量键无 zipper 噪声）。
4. **回归**：新增 `audio_abi_test`（58 CHECK，钉 HAL↔内核 `DaguAudioAbi.h` ABI）与 `audio_stream_test`（306 CHECK，钉 `[R,L,L,R]` slot 标定、环消费/欠载补零、19.2 MHz `ticks_per_frame`），合计 7 套 1,616 CHECK。

> 事实底账（分区几何 / `adsp.mdt` 段表 / 功放 I2C+GPIO / TDM 常量 / 闭环项）见 [`modules/audio/s0-facts.md`](../modules/audio/s0-facts.md)。

---

### M3：USB Phase 2（原生 USB Mux）—— ✅ L1 达成并收口（2026-12-09，`v50` 真机）

> 详细架构、六层因果链、5 个 XNU 补丁、`usb.*` 命令清单与 v50 验收表见 [`modules/usb/status.md`](../modules/usb/status.md)；本节只保留路线图级别的目标与结论。

**目标**：从内核自研 CDC 调试串口升级出 iPadOS 原生 USB 设备端通道，解锁 `usbmuxd` / `pymobiledevice3`，实现免进 TWRP 的实时 userspace 日志、崩溃报告拉取、文件传输。

**实际路径（与原计划不同，已落地）**：原计划是复用 21H461 的 XDCI 设备端 IOKit 栈；实证后改为**继续用本仓裸机 DWC3 驱动**，在同一控制器上以 Apple 复合身份（`dagu-usb-id=apple`）自实现 usbmux 设备侧，把 proto 6 TCP 段桥接到本机 `127.0.0.1:62078`（lockdownd）。因此**没有 CDC→XDCI 热切换**：CDC 控制台与 vendor usbmux 同处一个 3 接口 IAD 复合设备，早段/救砖通道天然保留，`legacy` 身份可随时回退。

- **子模块（实际交付）**：
  1. `DaguUsbMux.{h,cpp}`：纯逻辑编解码 + 设备侧 TCP 状态机（无 IOKit/socket/USB），host 单测 **2,230 CHECK** 钉死两份真实抓包 + 三组 32 位序号用例（128 KiB 跨 64 KiB、`hostSeq=0x00010000`、ISN `0xFFFFFF80` 的 2^32 回绕）；
  2. `DaguUsbCdc.cpp`：Apple 复合描述符（98 B / 3 接口 / IAD）、vendor bulk 对（dep6/dep7）、4 槽 mux 会话与内核 socket 桥、`usb.*` 诊断命令；
  3. `DaguUsbHostMarker.{h,cpp}`：IOKit `AppleUSBDeviceMux`（扫描门控）+ `IOUSBDeviceInterface`（`USBDeviceFunction=AppleUSBMux`、`IsActive`）两个 marker；
  4. `scripts/dagu/dagu-lockdown-pairtrust.py` + `patches/xnu/dagu-lockdown-pairtrust-mount.patch` + owner TC `constraintCategory=7`：让 lockdownd 在弹窗不可显示时视为已信任，并以 `/usr/libexec` union-mount 保证原路径即补丁件；
  5. 主机工具链：`pymobiledevice3`（Apple usbmuxd 的 `SavePairRecord` 要 `PairRecordPath`，libusbmuxd 2.1.1 不发 ⇒ `idevice*` 不可用）。
- **大致流程（已完成）**：ADT `iPad7,1iFPGA` 跳 FairPlay → `AppleUSBDeviceMux` 帧格式 → IOKit 门控 → `ask_user_to_trust` patch + union-mount → AMFI/TC `cc=7` → 主机 `pymobiledevice3` 全链路 → TCP `seq`/`ack` 升 32 位（v50，根除跨 65,535 B 回绕卡死）。
- **前置依赖与验收里程碑**：
  - 依赖：M0（CDC/日志/重启兜底）。
  - 验收：① ✅ `pymobiledevice3 usbmux list` 识别 `21H461 / DAGUDBG01 / USB`；② ✅ `lockdown info`（**1.44 s**，`Activated`/`21H461`/`J120AP`）、**`syslog live` 实时设备 userspace 日志（4 s = 1,317 行）**、`afc` **256 KiB / 1 MiB 双向 SHA-256 逐字节一致**（1 MiB `push` 13.28 s / `pull` 2.24 s）、`crash ls` **407 条真实目录项**（8.34 s / 8.04 s 两次）、`processes ps` 1.08 s（13,889 B）、`audio.ping` 11 ms 全通；③ ✅ **TCP 序号 32 位化**（RFC 793；mux v2 帧头仍 16 位）根除单方向 >64 KiB 回绕卡死，host 单测 **`PASS: 2230 checks`**、终检 `usb.mux bad=0 timeouts=0` / `usb.tcpstat rcvbadsum=0`；④ ⏳ `.ips` 崩溃报告**通道**已验证（`crash ls` 有 407 条真实目录项），尚未逐份导出解析；⑤ ⏳ `daguhud` 侧载未做（AFC 通道已具备条件）；⑥ ⏳ 信任弹窗本体的「凭据正规化」未做（现靠二进制 patch 绕过）。
- **遗留（不阻塞）**：设备 `WiFiAddress` 返回 NULL 迫使 `pmd3-venv` 两处本地 `None` 过滤补丁（重建 venv 需重打，位置见 [`../modules/usb/status.md`](../modules/usb/status.md) §7.3）；`idevice*` 主机协议不匹配；`dagu-lockdown-trace.patch`/`dagu-death-report.patch` 可评估裁剪；`board.toml:114-117` 注释与 `usb.help` 命令列表存在漂移。

---

### M4：Display & GPU 进阶优化（M4-A1 ✅ `v51`、M4-A2 ✅ `v52`、M4-B ✅ `v54`、M4-A3 ✅ `v55b`、M4-C ✅ `v56b`、M5-1 ✅ `v58`；含 GPU M5–M7 性能项）

> GPU 详细缺陷表与里程碑见 [`package/drivers/Adreno650/ARCHITECTURE.md`](../../package/drivers/Adreno650/ARCHITECTURE.md)；Display 历史遗留项见 [`modules/display/status.md`](../modules/display/status.md)。

**目标**：从「能出桌面」迈向「流畅、低延迟、长跑不崩」，所有优化必须以 M0 观测数据为依据，不做盲目改写。

- **子模块拆分**：
  1. **瓶颈定因（数据先行）**：利用 M0 `DebugUtil` Trace 与监控仪表盘，拆解每帧在 GPU Submit/Fence、CPU copy（16 MiB/帧）、swap 队列与内存回收上的真实耗时分布。
  2. **Display 管线减拷贝与收尾**：
     - **M4-A1（`v51`）✅ 已实机验收**：`vsync=60` 刷新属性门控 + 250 ms idle watch（`patches/dagu-display-vsync60.patch` 由 `scripts/dagu/dagu-gop-display.py` 应用）；`backboardd` 空闲 CPU `31.3%`→`9.6%`，`ll` 不再 25 s 卡死；提交 `84d88f1`，镜像 `gen/img/boot-v51-display-vsync60-20261210.img`（SHA-256 `b437eae0…56e3970`）；
     - **M4-A2（`v52`）✅ 已实机一次验收**：`dpu-scanout=2` 零拷贝直扫（`patches/dagu-display-scanout-kona.patch`，dagu 的 DPU 9.2 偏移 `kCtlFlush 0x15018→0x1018` / `kBootIova 0xb8000000→0x9c000000` / `kBootStride 0x2fa0→0x1900`、右半屏 `vigAddrOff=3200`；UFS 侧 `planDpuSmmu()` 以掩码 `0x402` 命中 ABL 为 DPU SID `0x0820` 预建的 SMR、接管 `apps_smmu` bank 4，`dpuAttachFresh()` 冷启动动态建流兜底）——单帧 CPU 拷贝 `23.1–24.2 ms` → **`0 µs`**（`disp_cp=0`），`backboardd` 空闲 CPU `9.6%` → **`1.46%`**，`disp_dir 88→162→210` 与 `disp_ret` 1:1；提交 `5463893`，镜像 `gen/img/boot-v52-dpu-scanout-20261210.img`（SHA-256 `8cec362b…59359cd6`）。GPU 侧帧缓冲路径（`fb-gpu=1`）不再需要；
     - **M4-A3（`v55b`）✅ 已实机一次验收**：`board.toml` 切 `vsync=120`（配 `vsync-fixed=1`、`dpu-scanout=2`、`dagu-epss=1`），`patches/dagu-display-scanout-kona.patch`（76 行）新增 `INTF1`/`INTF2`（`0x6a800`/`0x6b000`）只读回读；硬件铁证 `intf1=(en=1 per=11dd92 fc=143c)`（`0x11dd92 = 427 × 2742`，`2742 = 2560+160+18+4`），`45.58 s` 累计 `fc=5180` 帧 ⇒ 120 Hz 物理扫描，**DPU 侧无需改 VFP 时序**；运行态 `disp_hz=120`/`disp_cp=0`/`dpu_state=0x80000004`、`disp_dir == disp_ret`、`log.screen=0`；同版 `patches/xnu/dagu-data-mount-wait.patch`（31 行）根治 `dagu-epss=1` 提频后 `Data` 卷注册抢跑 panic；提交 `46a81ef` + `8bf2a57`，镜像 `gen/img/boot-v55b-display-120hz-datawait-20261210.img`（SHA-256 `7dfe3247…d3907b180`）。
     - 回归 Display 暂停期留项：用真实 `installDefaultSurface` 替换 slot 242 stub、复查 `vsync notify` 与 `IOMFBDisplayRefresh`；原厂 VSYNC 绑定已于 v12h 落地（`_native_legacy_vsync_notify = 0xfffffff005796720`、`_native_legacy_set_refresh_properties = 0xfffffff00579ebb8`），后续只需回归不再动桩；
     - **90°/270° 横屏（M1 P0-4 移交；2026-12-10 定因，专题延后）**：`sensor.orient ll|lr` 能触发旋转与 `SBRotateScenesWorkspaceTransaction`（`0.09 s`），但画面不转——用户态 `AdrenoMetal` 对 `rotation != 0` 的 texture 硬拒（`bridge/NativeMetalTexture.rs:73-75`），`backboardd` `[2560×1600]` framebuffer `Failed to allocate` 且零 `BoAlloc`/`BoImport` ⇒ **需在用户态实现旋转渲染目标**（动扫描器旋转/DPU 无效）。用户拍板延后，先做主线性能项。
  3. **CPU 调频（M4-B，`v54` ✅ 已实机一次验收）**：
     - 自研 EPSS 驱动（`package/Power/DaguEpss.{h,cpp}` + 纯逻辑 `DaguEpssCore.h`，宿主机单测 **664 CHECK**）直接写三簇 `REG_PERF_STATE`，取代原厂 `qcom-cpufreq-hw` 的 DVFS 投票；`cpu.freq` / `cpu.lut` / `cpu.help` 进 CDC 控制台。
     - **接线**：`configs/dagu_defconfig:57` 是 `CONFIG_XNU_SHENG_PMGR=n` ⇒ `libShengPlatformPower.a` 不进链接，故 `DaguEpss.o` 归档进始终 `-force_load` 的 `libDaguPowerReset.a`，由 `dagu_power_halt_restart_init()` 尾部初始化（`dagu_epss_init()` 幂等且自己读 `board.toml` 的 `dagu-epss=1`）。
     - **实机真值**：`little` 17/17 档 `300–1805 MHz`（`576–784 mV`，全 `cc=4`）、`big` 18/18 档 `710–2419 MHz`（`592–944 mV`，全 `cc=4`）、`prime` 20/21 档 `845–2842 MHz`（`580–972 mV`，`cc=4`；第 20 档 `[20] 3187 MHz 1072 mV (cc=3) [thermal]` 按 `qcom-cpufreq-hw.c:483-495` 的 `max_cores=4` 自动屏蔽）。`mode 1`：little 保持 `1517`、big `710→1766`（2.49×）、prime `845→1978`（2.34×）；`mode 2`：`1709` / `2054` / `2362 MHz`。`24.3°C` 电池下 `mode 1` 574 mA、`mode 2` 669 mA；三簇 500 µs 内回读 `verified`、`w=1 e=0`。提交 `bc9b020`。
     - **Display 侧连带验收**：零拷贝下的自动 `log.screen=0`（console 释放）在 `v53`/`v54` 两版同步通过 ⇒ CPU 调频未扰动显示 console 释放时序。
  4. **GPU M5–M6 核心能力升级**：
     - **M5（M5-1 ✅ `v58`，余项 ⏳）**：异步 `Submit` ✅（`dagu-gpu-async=1`，入环即返；显示 fence / cache / BO-drain 护栏；实测 `gpu_fence == count == wakes == iss == ret`、阻塞等待约 10×↓）、cache 维护 ✅（提交前 clean+invalidate、retire 后复刷）、超时恢复 ✅（2 s 未 retire 锁 `poisoned_` 并拒放 BO）；**余项**：每进程 GPU 页表隔离（GAP-22）、`GetSurfaceGen`(20)，以及 Job 表/完成队列的独立化（如需要）。
     - **M6（`v56b` ✅ 已实机一次验收）**：接入 GIC 真中断（`kgsl_3d0_irq` SPI 300 ⇒ INTID 332，level-high，复用内核 `armcpu_spi_attach`），去掉 200 µs 轮询。**落地要点**：attach 期间保持 masked → CP 自检后 `Start()` 清旧位再 unmask；ISR（primary interrupt context）读 `RBBM_INT_0_STATUS(0x201)` → 写 `RBBM_INT_CLEAR_CMD(0x37)` 应答 → 记账/风暴防护 → `thread_wakeup`；fence 等待改 `assert_wait_timeout` + `thread_block` 真睡眠（零忙等），`dagu-gpu-irq=0` 或接线失败自动降级轮询；因 SPI 注册表无 detach，ISR 只引用 `irq/A650IrqShared.h` 的内核生命周期静态对象，且 ISR 内不打日志。**实机证据**：`spi 332 attached: readback=0xa002 router=0x0 (masked until Start)` → `SelfTest` → `spi 332 unmasked (drained=0x0 isr=0)`；`t=192.9 s` `gpu_fence=314 count=314 wakes=314 sleeps=766`、`196.3 s` `370/370/899`、`208.6 s` `gpu_fence=805 count=805 wakes=805 sleeps=1982 errs=0 hangs=0 seen=0x100000` ⇒ `gpu_fence == count == wakes` 1:1:1、零抢清，`sleeps` 随提交同步上升证真睡眠；`12.3 s` 内 435 次提交 / 224 帧 120 Hz 零拷贝直扫。提交 `fde98c4`（13 文件 / +769 −62），镜像 `gen/img/boot-v56b-gpu-irq-zeropoll-20261210.img`（SHA-256 `50144db6…a21fd4d`）；宿主 `Adreno650` + `UsbDagu`（2230 checks）全绿。
  5. **流畅度、功耗与内存上限（含 GPU M7）**：
     - 定位并消除快速滑动时的撕裂与偶发 respring；
     - 补齐 GPU DCVS / DDR 投票（真机 OPP 305–670 MHz）；
     - ~~评估将 `owned_memory_size` 从 4 GiB 提升至 6 GiB~~ ✅ **v12h 已落地并实机验收 6 GiB**（`0x180000000`；4 KiB bootstrap 16 页是精确硬上限，再涨须改 bootstrap 页表）；后续只需观察多任务 `memorystatus` 压力是否还需进一步放开。
- **大致流程**：M0 Trace 采样定因 → 优先切掉最大瓶颈（DPU 零拷贝 ✅ / EPSS CPU 调频 ✅ / GPU 异步 Submit）→ `vsync=120` 零拷贝显示 ✅（`v55b`）→ SPI 300 真中断 ✅（M4-C `v56b`，零忙等 fence 等待）→ 每进程页表 + 异步 `Submit`（GPU M5）→ Display 遗留项回归 + DCVS/内存上限评估 → 长时间交互压力回归。
- **前置依赖与验收里程碑**：
  - 依赖：强依赖 M0（可观测性定因），推荐 M3 就绪后加速 userspace 崩溃/性能取证。
  - 验收：① GPU 达成 A7（异步 `Submit` + 真中断 + 每进程页表）——**真中断已 ✅（M4-C `v56b`，`gpu_fence == count == wakes` 1:1:1）**、**异步 `Submit` 已 ✅（M5-1 `v58`，`gpu_fence == count == wakes == iss == ret`、`sleeps` 约 10×↓）**，每进程页表仍 ⏳；CPU 三簇可按需调频且阶跃结果与厂家 LUT 逐档一致（M4-B ✅ `v54`）；显示达面板原生 120 Hz 零拷贝硬扫（M4-A3 ✅ `v55b`，`INTF1 per=0x11dd92=427×2742` 寄存器实证）；② 连续多应用切换与快滑无撕裂、无 SMMU fault、无 ring timeout、无异常 respring（M5-1 回归已覆盖：零 `ring full`/`ring timeout`/`Submit failed`/`cb0_fsr` TF）；③ 帧率与耗时曲线经 M0 仪表盘实测显著改善。

---

### M5：Wireless 与扩展外设（充电 Step 1/2 ✅ `v59`/`v60`；蓝牙 Phase C-1 ✅ `v73`/`v75`；Wi-Fi Phase C-1 ✅ `v77`；两端 → C-2）

**目标**：在核心体验（系统稳、有声、有感、流畅、好调试）成型后，按独立子项目逐步补齐联网、充电与平板外设生态。

- **子模块拆分与进展**：
  1. **充电提流（`package/Power/charging/`）✅ Step 1/2 已真机验收（2026-12-10，`v59`/`v60`）**：PM8150B SMB5 的输入限流被 APSD 判成 SDP 后停在 `500 mA`（端口 `cc=3.0 A`，只用到五分之一），本模块只写四个白名单寄存器把它抬到策略值；因 `jeita=0x00`（PMIC 自带热保护关闭、iOS 也不知道这颗充电器存在）自带 **SW JEITA**。实测 `icl 500→2500/2500/2500/2500 mA`、`fcc 2000→2500 mA`、`ovr 0x00→0x01`，电池 `+596 mA`（掉电）→ **`−1305 mA`（净充入）**、`26.6°C`/`zone=normal`、`w=5 r=0 e=0`；红线（四寄存器白名单 / 绝不写 FV·ITerm·Ship / EE0 校验 / 3000 mA 硬夹 / SW JEITA）与后续优化见 [`modules/charging/status.md`](../modules/charging/status.md)。
  2. **QCA6390 Bluetooth（`package/drivers/Bluetooth/`）✅ Phase A/B/C-1 已真机验收（`v66`/`v68`/`v73`+`v75`），下一阶段 C-2**：BT 走 **GENI UART SE6**（`0x998000`；GIC **SPI 607 / INTID 639**；GPIO **16–19**（`qup6`）、reset GPIO **21**、sw-ctrl GPIO **124**；RCG `0x17730`）。Phase A 只证明主机侧传输（`HCI_Reset` 有答），Phase B 把控制器补到 **BT 5.2**（3.2 Mbit/s + 777 片 TLV + 24 片 NVM，3 秒扫到 4 台真实 BLE），**Phase C-1 把 SE6 接成 iPadOS 认的传输**：SPI 607 真中断 + 原生 QCA IBS 吸收 + `kern_control "com.apple.uart.sk.bluetooth"` / Skywalk kpipe `"com.apple.kpipe.uart.bluetooth"` / 动态 `kern.qbt_{boot,firmware,power_on}`（`CTLFLAG_OID2` + `SYSCTL_OID_VERSION` 防 arm64 panic），`bt.sk start` → `state=running boot=0 baud=3200000`、零 panic，host **1,742 checks**。C-2 = `BlueTool`/`QcaBTType0` union-mount + TrustCache + launchd 作业判定（[`modules/bluetooth/phase-c2-plan.md`](../modules/bluetooth/phase-c2-plan.md)），目标 `设置 → 蓝牙` 能开、能扫（不配对，配对属 C-3）；细节 [`modules/bluetooth/status.md`](../modules/bluetooth/status.md) §9。
  3. **QCA6390 Wi-Fi（`package/drivers/Wifi/`）✅ Phase A/B/C-1 已真机验收（`v62`/`v69`/`v77`），下一阶段 C-2**：`v62` PCIe0 上电 + 99 步 QMP PHY + Gen2 x1 **L0（12 ms）** + EP `17cb:1101`（`stg=9 err=0`）；`v69` 私有 stage-1 **CB 72**（CB 73 留给 UFS 共享 bypass）+ PARF 256 槽清零 + 32-bit IOVA `0xA0000000`（`T0SZ=32`）+ arena 尾部 MSI sink `0xA07FF000` + MHI/BHI 首读（`bstg=10 berr=0`）；`v77` 一条 `wifi.phasec` 直达 **AMSS Mission Mode**（`cstg=10 cerr=0 cfail=0x000 rom=0x111 bhi_st=0x80005eed mhi_st=0x00000201 bhie_st=0x80005eee ee=2 gfsr=0 cfsr=0x400 ms=345`），345 ms 装完 9 段 4,352,144 B `amss20.bin`，四个真机突破为 `dc civac + dsb sy` 缓存清理、CB 72 叶子 PTE `0xE43`（`AP[1]=1`）、C1-0 后 `restoreEndpointLink()`（清 EP ASPM + 重配 MSI `MME=2`）、ER0 SBL EE 事件消费。四份固件 `amss20.bin`/`m3.bin`/`bd_l81a.elf`/`regdb.bin` 已 gitignored + `proprietary-files.txt` 登记 + `.incbin` 嵌入（`present=0xF`），host **1,797 checks**。C-2 = MHI QMI 通道 20/21 下发 `regdb.bin` + `bd_l81a.elf` + `m3.bin`（主判据 `FW_INIT_DONE_IND`），细节 [`modules/wifi/status.md`](../modules/wifi/status.md)。⚠️ 本仓 `dts/dagu.dts:44-57` 仍写 `wcn6855`，待修正为 QCA6390（不影响已验收的 bring-up）。
  4. **~~Nanosic NS803 磁吸键盘盖~~ 跳过（无实物，2026-12-10 用户拍板）**：S0 已定（GENI I2C **SE2** `0x988000`、地址 **`0x4c`**，无固件依赖，复用 `GeniI2c` + `DaguHidInput`），但本机没有该配件实体 ⇒ 不再投入；硬件事实保留在 [`hardware.md`](hardware.md) §M5 外设，日后拿到实物可直接按 S0 结论立项。
  5. **AW8697 线性马达 & BCM4775 GNSS（2026-12-23 真机 Android root + `fdt.dts` 实锤：均不存在，移除）**：`aw8697@5A` 显式 `disabled` 且 GPIO 130 改作屏幕 ENP、`CONFIG_INPUT_QTI_HAPTICS` 未开；`bcm4775` 整段注释且 GPIO 46 改作键盘 `status_pin`、Android 无 GPS feature 与 GNSS HAL（原厂纯 Wi-Fi 定位）⇒ 两项均从外设清单移除，不再立项。
  6. **相机 / 视频硬件编解码（远期低优先）**：`venus@aab0000` / `vidc@aa00000`、`CAMERA_ICP.elf` 等多媒体子系统，待前面全部模块稳定后再评估投入产出比。
> **已确认的大件目录规范（2026-12-10）**：`package/Power/{platform,charging}`（`charging` 已落地；`platform` 与 **`package/Performance/epss`** 是待迁目标——`PlatformPower.cpp` / `DaguEpss*` 目前仍在 `package/drivers/Power/` 根，迁移按纯重构做，不改行为）、`package/drivers/Bluetooth/`、`package/drivers/Wifi/`、`package/_Qcom/DaguSpmiV5.h`（SPMI arbiter v5 等跨模块公共总线沉淀在 `package/_Qcom/`，禁止各模块自带副本）；`package/drivers/Sensors/` 后续按器件分目录（`hall/imu/fuel/pmic/hub`）。
> **M5 S0 取证（2026-12-10）**：键盘盖 / 蓝牙 / Wi-Fi / 马达四项已按厂商 `dagu-sm8250.dtsi` + 本仓 `dts/dagu.dts` + 平板 `/vendor/firmware_mnt/image/` 固件清单核对完毕（硬件事实见 [`hardware.md`](hardware.md) §M5 外设）；结论：**QCA6390 BT → QCA6390 Wi-Fi 先行（两端现均已到 Phase C-1 并真机验收，下一阶段 C-2）、NS803 无实物跳过、AW8697 移除**；高风险 QCA6390（Wi-Fi 固件/BDF、BT 固件提取）在 Phase B 前必须先做最小止损探针，不通即停手复盘。
- **前置依赖与验收里程碑**：
  - 依赖：M0–M4 基础稳固；**M5 S0 硬件取证已完成（2026-12-10）**，每个子项按 S0 结论立项。
  - 验收：① ✅ **充电 Step 1/2（`v59`/`v60`）**：`icl 500→2500 mA`、电池 `+596→−1305 mA`、host 329+4669+93 checks；② ✅ **蓝牙 Phase C-1（`v73`/`v75`）**：`poll_fallback=0` 的真中断 + `bt.sk` `state=running`（零 panic），host 1,742 checks；✅ **Wi-Fi Phase C-1（`v77`）**：`ee=2`（AMSS Mission Mode）、`gfsr=0`、345 ms 装完 9 段 AMSS，host 1,797 checks；③ ⏳ **两端 C-2**：蓝牙要让 `设置 → 蓝牙` 能扫出设备（union-mount + TrustCache），Wi-Fi 要让 MHI QMI 把 `regdb`/BDF/`m3` 下发到芯片（主判据 `FW_INIT_DONE`）——任一不通即停手复盘。

---

## 4. 跨模块原则与止损门禁

所有大模块落地时统一遵循 [`bringup-playbook.md`](bringup-playbook.md) 的六章闭环，这里只强调三条跨模块硬原则：

1. **先取证、再探针、后全量**：严禁在未完成 S0 硬件/固件取证前盲写大段驱动代码；高风险子系统（如 M1 SLPI、M2 ADSP、M5 QCA6390）必须先做最小止损探针，不通即停手复盘。
2. **事实只认本板，保留兜底通道**：地址、GPIO、固件名一律以 `dagu` 本板 stock FDT 与 Android 运行期导出为准；注意小米平板 5 Pro 12.4 **有**硬件 UART，只是未拆机引出所以默认不启用，任何新模块改动都不得破坏 USB CDC-ACM 主通道与 BootLog 持久窗口两条观测退路（同时留意 `board.toml` 的 `kernel_args` 1000 字节上限）。
3. **单变量推进与文档同步**：真机验证每次只变一个关键变量；每个子模块达成里程碑后，按「唯一事实源」原则同步回写对应模块的 `design.md`/`ARCHITECTURE.md` 与本文阶段状态。

---

## 5. 新模块强制门禁（2026-12-07 起，用户硬性要求）

> **效力**：M0 之后（≥ M1）每个新点亮的模块，**开工前就要按这张表设计、合入前必须两条全过**；不满足即不合入、不推进阶段。细则与代码级写法定在 [`bringup-playbook.md`](bringup-playbook.md) §3（硬门禁 1/2），决策记录见 `decisions.md` D-019。

### 5.1 硬门禁 1：类型规范（`package/core/Common/types.h`）

- 统一 `#include "types.h"`，不直接 `#include <cstdint>`；
- 用 `UINT8/16/32/64`、`INT8..64`、`UINTN`/`INTN`、`CHAR8`、`VOID`、`BOOL`、`BYTES`/`OFFSET`/`ADDRESS`/`UINTPTR`、`NANOS/MICROS/MILLIS/FREQ_HZ`、`BIT/BIT64`/`MASK/MASK64`/`ARRAY_SIZE`/`AlignUp/AlignDown`/`KiB/MiB/GiB`；
- **不再手写裸 `uint*_t` / `int*_t` / `size_t`**；
- 例外仅限：IOKit 虚函数覆盖签名、`extern "C"` 的 XNU 签名（ABI 必须与内核头一致），且必须就近注释原因；
- 纯 `.c` 头文件必须加 `#ifdef __cplusplus extern "C"` 保护。

### 5.2 硬门禁 2：日志规范（链接 `package/core/Common/debug` v2）

- 构建脚本带 `-I package/core/Common` 并链接 `libCommon.a`（内核已统一带一份 `DebugUtil.o + DebugConsole.o`，新模块只声明依赖）；
- 在 `package/core/Common/debug/DebugTags.def` 注册 `MODULE_TAG` 与 `MODULE_SUB`（**去 `SUB_` 前缀**，位号 0..63）；
- 模块初始化入口自配默认掩码并调 `DebugUtil::ApplyBootArgs(TAG_*, MASK_ALL)`；共享 `TAG_CORE`/`TAG_DISPLAY` 等时用按位 OR `GetMask | DEBUGUTIL_SUB_BIT(...)` 防互踩；
- 全程用强类型宏 `LOG_VERBOSE`/`LOG_DEBUG`/`LOG_INFO`/`LOG_WARN`/`LOG_ERROR`/`LOG_ALWAYS(TAG_*, SUB_*, ...)`；**禁止裸 `kprintf` 与旧版 `LOG_S_*`**；
- 严格遵守日志瘦身分级：`INFO` 极简仅留 1–3 条核心里程碑，初始化细节放 `DEBUG`，高频/每帧/每包放 `VERBOSE`，删冗余噪音，错误与告警保 `ERROR`/`WARN`。

### 5.3 阶段门禁与自动检查

| 检查点 | 时机 | 不通过后果 |
|---|---|---|
| 类型/日志抽查 | 模块合入前 | 不合入，回写修正（`grep -n 'uint[0-9]*_t\|int[0-9]*_t\|size_t'` 与 `LOG_S_\|LOG_BOOT\|LOG_FATAL\|裸 kprintf` 均应为 0） |
| 主机单测 | §4 构建集成之后 | `run-host-tests.sh` 不过不进行真机联调 |
| 真机里程碑 | 阶段验收 | 未达标不推进到下一大模块（M0→M1→M2…） |

> **对既有模块的约束**：不合格即重构（正在进行的 7 包 `types.h` 规范化就是补这笔旧账）；但**不得以“历史惯例”作为豁免理由**。
