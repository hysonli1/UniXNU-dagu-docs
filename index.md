# UniXNU-dagu 工作记录（`_work`）

更新：2026-12-12
项目：用 UniXNU（XNU 内核移植）把 iPadOS 17.7.11（21H461）跑到小米平板 5 Pro 12.4（dagu，SM8250-AC，8+128）；与 Android 双系统（`boot_a`/`boot_b`，`unixnu` 分区 48 GiB）。
**焦点（2026-12-12）：Step 1 闭环（`v111`）——GPU 用户 BO 内存模型换血 + 插件窗 13 槽 + PM8150 硬件只读 RTC + 精准 3-key fairplayd 摘除，全部实机验收全绿，已在设备仓整理成 4 条本地提交（未 push，叠在上一条已推基线 `ad66d7c` 之上；文档基线 `_work` `06e69f4`）。** 最新真机基线 `v111`：连续 **488.7 s 零 panic**——`GPU iss=ret=4151 errs=0 hangs=0`、`disp_dir=3713`、零 `pmap_assert_free` / 零 `kMaxExtents` / 零 `all 13 slots busy` / 零 `0xe00002d6`、PM8150 RTC `cnt=127534854 cal=1797022716`、`设置 → 通用 → 日期与时间` 不再卡死、全部关键进程存活。本地提交：`95c8c43`（power/RTC）、`e09b321`（boot/fairplayd）、`2b78a7a`（a650）、`5a55461`（docs）。
- ✅ **XNU 启动锁序（`v103`/`v104`，`9e240ef`）**：`OSKext`/`OSMetaClass` 的 `sKextLock ↔ sStalledClassesLock` AB-BA 在本板是通用死锁（v103 屏拍先落早期 `IOGPUFamily`，摘掉后无缝转移到纯苹果原生 kext）；新增 `patches/xnu/dagu-premodload-lock-order.patch`（移植上游 `native-modload-lock-order` + D1/D2 加固）统一锁序，并把 GPU bring-up 从 IOKit 匹配窗口的内核线程改成 `native_legacy_display_late_probe()` 末尾同步 `dagu_gpu_late_start()`（`DaguGpuBringUpService::start()` 只初始化日志掩码即返回）。
- ✅ **真 `iPad7,1` + 彩色壁纸（`v95b`–`v108`，`ad66d7c`）**：删掉 ADT `"model" = "iPad7,1iFPGA"`，改在 lockdownd `create_cesm_context()` 打 4 字节跳过补丁（`0x11b1c` `cbz → b +4`，补丁件 CDHash `9bcb6afd…:7`）——`iPad7,1iFPGA` 曾使 `WallpaperKit` 拒载 `7570.iPadOS_17_Flat`（`CollectionsPoster` 5 s 崩溃循环/灰壁纸）且 `MobileGestalt` 回退 `iPod5,1`；官方 5 个 PNG 分层动画文件（`wallpaper/{J120.png,J120-Dark.png,main.caml,index.xml,assetManifest.caml}`）随之编入 **27 项**总包。
- ✅ **GPU async 加固（`v96`–`v99`，`1fcba6b`）**：异步提交 breaker 在环卡死时按通道记在飞提交、先 drain BO 再跳闸，并公开服务侧计数；Metal 沙箱白名单同步放宽。
- ✅ **Step 1 闭环 / `v111`（`95c8c43` + `e09b321` + `2b78a7a`，488.7 s 零 panic）**：① **GPU 用户 BO 迁 `IOBufferMemoryDescriptor(kIOMemoryPageable)`** 自持页 + `AGXDeviceUserClient::dropViews()` + 租约显式管映射生命期，销毁次序钉成 `waitPendingWork → dropViews → ReleaseAllFor`，根治 v109 真机 291 s 的 `pmap_assert_free`（旧实现用 `IOMallocContiguous` 拿内核页、再用不绑 `vm_object` 的 `withPhysicalAddress` 映进用户态）；插件窗 8→**13 槽**（slot 0 = 512 MiB @ `0x80000000`，slot 1..12 各 128 MiB，合计 2048 MiB 铺满 `0x80000000..0x1_00000000`）、`kMaxBo` 1024→**2048**、`kTotalQueues` 64→**104**、`kL3Slots` 768→**1056**、`kMaxOpenRecords` 12→**40**、`kMaxExtents` 2048→**65536**（= 单 BO 上限 256 MiB / 4 KiB 的最坏页数，v110 的 4000 页灰屏根因）；新增 `service/A650LogPolicy.h`，只把「`WaitFence(timeout_ns=0)` 纯非阻塞轮询返回 `0xe00002d6`」降 `LOG_DEBUG`（消掉 v108 klog 的 58.3% 噪声，`timeout_ns>0` 仍完整 WARN/ERROR）；槽位表改由 `constexpr static_assert` 守完备/对齐/连续/收在 4 GiB/装得进 L3。② **PM8150（PPID `0x060`）SPMI 硬件只读 RTC**（`package/Power/rtc/`，`board.toml` 的 `dagu-rtc=1`，0 = 一行回退）：读计数器 + 学习偏移后写进 XNU 日历，**绝不写 PMIC**（`RTC_CTRL`/`RTC_WRITE` 留给持有它们的 EE）；USB 控制台 `rtc.status` / `rtc.set <unix_secs>`。③ **精准 3-key fairplayd 摘除**：只从 `com.apple.fairplayd.A2` 的 `MachServices` 去掉 `com.apple.fairplayd`、`com.apple.fairplayd.versioned`、`com.apple.fairplayd.xpc` 三个名字，**保留 `com.apple.unfreed` 的 `HostSpecialPort 17`**（v105 整作业删除丢了它 → 灰壁纸）；`strip_fairplay_services()` 与 `verify_fairplay_identity()` 在 merge / `--check` / `--self-test` 三处复检，并显式验证「删作业」和「留名字」两种错法都会被拒。
- ➡️ **当前待推进焦点**：**插队推进 GPU 每进程页表（GAP-22）**（13 槽 / 2048 MiB 已是 VA 划窗上限，多进程隔离只剩这一条路）、网页视频卡顿、48 GB `disk0` 硬门闩重做、蓝牙 A2DP；`设置 → 通用 → 日期与时间` 已随 `v111` 的 PM8150 RTC 收口。

**上一阶段（2026-12-10 晚，已完成留档）：M5 逐项上机验收连下三项——充电 Step 1/2（`v59`/`v60` ✅）、蓝牙 Phase C-1（`v75` ✅ → C-2）、Wi-Fi Phase C-1（`v77` ✅ → C-2）。** 最新归档镜像 `gen/img/boot-v77-wifi-ep-link-bhie-20261210.img`（`169,926,656 B`，SHA-256 `1ecb730efee5c1f85751ca28ff1cf9af8dc137c2ee9ac2cc41ebe554a76cb3e6`）；两条无线主线现在停在同一个入口——**C-2 才能让用户态真正用上**（蓝牙要 `设置 → 蓝牙` 能扫、Wi-Fi 要 QMI 把 `regdb.bin`/`bd_l81a.elf`/`m3.bin` 下发到芯片）。
- ✅ **蓝牙 Phase C-1（`v73`/`v75`，2026-12-10）**：`bt.irqtest` 把 SE6 的 **GIC SPI 607（INTID 639）接成真中断**并跑通两次 HCI 往返（`count=6 wakes=2 rx_bytes=28 rx_frames=2 poll_fallback=0 ok=1`），原生 **QCA IBS**（`0xFD` WAKE_IND → `0xFC` WAKE_ACK，`0xFE`/`0xFC` 被吸收）不再污染 H4 帧流；`bt.sk start` 让 **`kern_control "com.apple.uart.sk.bluetooth"` + Skywalk kpipe `"com.apple.kpipe.uart.bluetooth"` + 动态 sysctl `kern.qbt_{boot,firmware,power_on}`**（补齐 `CTLFLAG_OID2` + `SYSCTL_OID_VERSION` 防 arm64 panic）三件套落地（`state=running boot=0 baud=3200000 fw=htbtfw20.tlv@3`，零 panic）；host **1,742 checks PASS**。归档镜像 `gen/img/boot-v73-wifi-iova-bt-ibs-20261210.img`（SHA-256 `71b8bfd5…c84d1f2`）、`gen/img/boot-v75-wifi-civac-ap-bt-oid2-20261210.img`（SHA-256 `ecc8fc7e…dc3ff9`）；细节 [`modules/bluetooth/status.md`](modules/bluetooth/status.md) §9，下一步 [`modules/bluetooth/phase-c2-plan.md`](modules/bluetooth/phase-c2-plan.md)。
- ✅ **Wi-Fi Phase A/B/C-1（`v62`/`v69`/`v77`，2026-12-10）**：`v62` PCIe0 上电 + 99 步 QMP PHY + Gen2 x1 **L0 in 12 ms** + EP `17cb:1101`（`stg=9 err=0`）；`v69` 私有 stage-1 **CB 72**（CB 73 留给 UFS 共享 bypass）+ PARF 256 槽清零 + 32-bit IOVA `0xA0000000`（`T0SZ=32`）+ arena 尾部 MSI sink `0xA07FF000` + MHI/BHI 首读（`bstg=10 berr=0`）；`v77` 一条 `wifi.phasec` 直达 **AMSS Mission Mode**：`cstg=10 cerr=0 cfail=0x000 rom=0x111 bhi_st=0x80005eed mhi_st=0x00000201 bhie_st=0x80005eee ee=2 gfsr=0 cfsr=0x400 ms=345`（345 ms 装完 9 段 4,352,144 B `amss20.bin`）。四个真机突破：`dc civac + dsb sy` 缓存清理、CB 72 叶子 PTE `0xE43`（`AP[1]=1`）、C1-0 后 `restoreEndpointLink()`（清 EP ASPM + 重配 MSI `MME=2`）、ER0 SBL EE 事件消费。四份固件（`amss20.bin`/`m3.bin`/`bd_l81a.elf`/`regdb.bin`，`present=0xF`）gitignored + `proprietary-files.txt` 登记 + `.incbin` 嵌入；host **1,797 checks, 0 failed**。细节 [`modules/wifi/status.md`](modules/wifi/status.md)；下一步 C-2 = MHI QMI 通道 20/21 下发三份固件。
- ✅ **充电（`v59` 只读摸底 / `v60` 提流）**：一句话概括：**PM8150B SMB5 的输入限流从「APSD 判成 SDP 后停在 500 mA」抬到策略值 2500 mA**——`v59`（`gen/img/boot-v59-chg-step1-readonly-20261210.img`，SHA-256 `1f276fbc…0fd67a`）只读证实 `own=0/0/0/0`（CHGR `0x210`/DCDC `0x211`/USBIN `0x213`/TYPEC `0x215` 全归 AP EE0，写权限成立）、端口 `cc=3.0 A` 而 `icl=500/500/500/500 mA`、`fcc=2000 mA`、`jeita=0x00`（PMIC 自带热保护是关的）、电池 `+596 mA` 持续掉电；`v60`（`gen/img/boot-v60-chg-step2-boost-20261210.img`，`169,926,656 B`，SHA-256 `d2f57004…660fc98`）只写四个白名单寄存器（`0x1340`/`0x1342`/`0x1370`/`0x1061`，50 mA/LSB）即得 `icl=2500/2500/2500/2500 mA`、`fcc=2500 mA`、`ovr=0x01`，电池由掉电翻转为**净充入 `−1305 mA`**（avg `−1337 mA`，`26.6°C`、`zone=normal`、1 s SW JEITA 巡检、`w=5 r=0 e=0`）。
- ✅ **安全红线全在模块内**：绝不写 FV/ITerm/Ship（`0x1070`/`0x1067`/`0x1068`/`0x1240`，策略层即拒）、写前验 EE0 ownership（`DaguSpmiV5WriteByte()` 每字节再验）、ICL/FCC 双轨 **3000 mA 硬夹**、**SW JEITA** `≥42°C` 降流 `≤1000 mA` / `≥48°C` 停充 / 恢复窗 `3..45°C` 迟滞 / 无温度走保守 1.5 A、每次写后回读校验。
- ✅ **宿主机单测 329 + 4669 + 93 checks PASS**：`package/common/qcom/tests`（arbiter v5，329）、`package/Power/charging/tests`（决策引擎 ASan/UBSan + 假 SPMI 端到端 + 内核半 `-fsyntax-only` + 无静态构造函数，4669）、`package/Sensors/tests`（共享 SPMI 消费方回归，93）。
- 📌 **后续优化**：`DaguPmicPower`（2 s）与 `chg.*`（1 s）各走一遍 SPMI `obsrvr` 通道，偶发 `perr=3` / `errs=8` ⇒ 计划合并成一次共享采样（与 M1 遗留「Sensors/Buttons 未共锁」同一笔账）。
- ✅ **M5 其余子项**：**NS803 磁吸键盘盖跳过（无实物）**；**QCA6390 蓝牙 C-1（`package/Bluetooth/`，1,742 checks）与 Wi-Fi C-1（`package/Wifi/`，1,797 checks）已真机验收**（`dagu-bt`/`dagu-wifi` 缺省 0＝不动硬件，`bt.irqtest`/`bt.sk`/`wifi.phasec` 均人按才跑），两端下一阶段都是 C-2。
- 📁 **大件目录规范（已确认）**：`package/Power/{platform,charging}`、`package/Performance/epss`（待纯重构迁移，现仍在 `package/Power/DaguEpss*`）、`package/Bluetooth/`、`package/Wifi/`、`package/common/qcom/DaguSpmiV5.h`（SPMI arbiter v5 等跨模块公共总线，全树唯一一份）；`package/Sensors/` 后续按器件分目录（`hall/imu/fuel/pmic/hub`）提升可读性。
- ➡️ **排期**：M5 无线两端并行进 **C-2**（蓝牙 = `BlueTool`/`QcaBTType0` union-mount + TrustCache；Wi-Fi = MHI QMI 通道 20/21 下发 `regdb`/BDF/`m3`），充电只余共享 SPMI 采样合并；GPU 主线余项（每进程页表 GAP-22 / `GetSurfaceGen`(20)）并行推进。无线细节见 [`modules/bluetooth/status.md`](modules/bluetooth/status.md) 与 [`modules/wifi/status.md`](modules/wifi/status.md)。

**上一阶段（2026-12-10 早，已完成留档）：GPU M5-1（异步 `Submit` + 显示 fence / cache / BO-drain 护栏）已实机一次验收全绿并本地提交（`3cde262`）。** 一句话概括：**把 `SubmitIbs` 从「入环后同步等 fence」改成「入环即返」**——`dagu-gpu-async=1`（`board.toml`）时锁内只做「确认环有空间 → 分配单调 seq → 入环 → 写 WPTR」，不再等 fence，完成等待交给客户端 `kMethodWaitFence`（真中断/轮询）；显示端改问 `A650Cp::FenceProgress()` 的 `issued`/`retired`，并补齐三道护栏：**显示 fence**（`surf_target[0]` 填 `issued` 不再填 0、进度不可信一律按「未完成」等，宁停不撕）、**cache**（提交前先 clean+invalidate 导入 BO，fence retire 后再刷一次）、**BO-drain**（`BoFree` 等不到 retire 返回 `Busy`，`clientClose`/`free` 等不到 2 s 就跳过回收，宁泄漏不拆 PTE）。本地提交 `3cde262`（`feat(a650): enable async GPU Submit with display-fence, cache, and BO-drain guardrails (M5-1 v58)`，**11 文件 / +546 −60**）；归档镜像 `gen/img/boot-v58-gpu-async-m5-20261210.img`（`169,926,656 B`，SHA-256 `89eaf4249adcf66b4801d5b8af67d9e63b6406a57c9e56bc43c0981d9d6ef6a7`）。
- ✅ **启动三行（实机）**：`[56.093007] spi 332 attached: readback=0xa002 router=0x0` → `[56.135481] submit mode: async=1 (dagu-gpu-async, 0=synchronous)` → `[56.304879] spi 332 unmasked (drained=0x0 isr=0)`——真中断先挂好、异步开关随之生效，CP 自检通过后才 unmask。
- ✅ **运行态三采样 1:1:1 + 零故障**（`gpu_fence == count == wakes == iss == ret`）：`t=213.7 s` `GPU-IRQ: attached=1 masked=0 count=314 wakes=314 sleeps=76 errs=0 hangs=0 seen=0x100000 async=1 iss=314 ret=314`；`t=217.2 s` `count=427 wakes=427 sleeps=110 ... iss=427 ret=427`；`t=229.5 s` `count=594 wakes=594 sleeps=115 ... iss=594 ret=594`——零撕裂、零 `ring full` / `ring timeout` / `Submit failed`、零 `cb0_fsr` TF。
- ✅ **阻塞等待降约 10×**：同一 `count=314` 下 `sleeps=76`（异步）vs `v56b` 同步模式 `sleeps=766` ⇒ 客户端不再为每次提交阻塞整段 fence 时间，提交线程只睡在真正需要结果的 `WaitFence` 上。
- ✅ **全机回归**：120 Hz 零拷贝（`disp_hz=120`、`disp_cp=0`、`dpu_state=0x80000004`、`disp_dir == disp_ret == 257`、`log.screen=0`）、EPSS `mode=1`（`1517/1766/1978 MHz`）、传感器 `0xf`（`23.7°C`）、音频 `amp 0xf`、usbmux `DAGUDBG01` 全绿。
- ✅ **宿主机单测**：`Adreno650`（含新增 3 个异步 / 环满不烧号 / 未就绪进度用例）与 `UsbDagu`（**2230 checks**）全绿；`dagu-gpu-async=0` 可一键退回同步提交。
- 📌 **四条红线（踩过才写进代码）**：① **空号死锁**——先判环空间再签 seq，环满时**不分配 seq**（旧顺序「先 `NextFenceSeq()` 再入环」在异步下会让序号空转、fence 永不落地）；② **撕屏**——`surf_target[0]` 绝不能填 0（显示端把 0 当「无需等待」立刻换帧），进度不可信（未就绪/中毒）必须继续等；③ **cache 时机**——异步下「提交后刷 cache」已无意义，改成提交前 clean+invalidate、fence retire 后再刷一次；④ **BO 生命周期**——`BoFree` / `clientClose` / `free` 等不到 retire 就拒放/跳过回收，泄漏几页好过 SMMU TF 后的不可恢复 CP hang。
- ➡️ **排期**：M5-1 收口；GPU 主线下一步 **每进程 GPU 页表（GAP-22）** 与 **`GetSurfaceGen`(20)**（Job 表/完成队列的独立化若需要再单列）；90°/270° 横屏仍需先在用户态 `AdrenoMetal` 实现旋转渲染目标，继续延后。

**上一阶段（2026-12-10，已完成留档）：M4-C（GPU M6 真中断，GIC SPI 300 / INTID 332 + 零忙等直推）已实机一次验收全绿并本地提交（`fde98c4`）。** 一句话概括：**GPU 中断从 200 µs 轮询换成真 GIC 中断**——`armcpu_spi_attach(332, edge=false, …)`（SPI 300 为 level-high）注册 ISR，attach 期间保持 masked，CP 自检通过后在 `Start()` 清旧位再 unmask；ISR 在 primary interrupt context 读 `RBBM_INT_0_STATUS(0x201)`、写 `RBBM_INT_CLEAR_CMD(0x37)` 应答、记账后 `thread_wakeup` 唤醒 fence 等待者；fence 等待改 `assert_wait_timeout` + `thread_block` 真睡眠，零忙等。本地提交 `fde98c4`（`feat(a650): enable GIC SPI 300 true IRQ, zero-poll fence wait, and GPU-IRQ stats (M4-C v56b)`，**13 文件 / +769 −62**）；归档镜像 `gen/img/boot-v56b-gpu-irq-zeropoll-20261210.img`（`169,926,656 B`，SHA-256 `50144db69e84c3d07df6d4fb886973792e643820381f6f6d576538431a21fd4d`）。
- ✅ **挂载与开线（实机）**：`[35.217943] spi 332 attached: readback=0xa002 router=0x0 (masked until Start)` → CP 自检 `SelfTest` 通过 → `[35.396127] spi 332 unmasked (drained=0x0 isr=0)`。接线顺序被钉死：**先填好 ISR 令牌与计数器，再 `armcpu_spi_attach`，再 unmask**（旧草案「先 attach 再填 `gIsr`」的 bug 已修正）。
- ✅ **精确 1:1:1 真中断计数 + 零忙等睡眠**：`t=192.9 s` `gpu_fence=314` / `GPU-IRQ: attached=1 masked=0 count=314 wakes=314 sleeps=766 errs=0 hangs=0 seen=0x100000`；`t=196.3 s` `gpu_fence=370` / `count=370 wakes=370 sleeps=899`；`t=208.6 s` `gpu_fence=805` / `count=805 wakes=805 sleeps=1982`、`errs=0 hangs=0 seen=0x100000`——`12.3 s` 内完成 `435` 次 GPU 提交、`224` 帧 120 Hz 零拷贝直扫，**`gpu_fence == count == wakes` 逐一相等** ⇒ 每次 fence 完成恰由一次 ISR 唤醒、零抢清、零故障位；`sleeps` 随提交同步上升 ⇒ 线程真正 `thread_block` 睡在 SPI 300 上（不再抢 CPU 轮询）。
- ✅ **全机回归**：120 Hz 零拷贝（`disp_hz=120`、`disp_cp=0`、`dpu_state=0x80000004`、`disp_dir == disp_ret`）、EPSS `mode=1`（`1517/1766/1978 MHz`）、传感器 `0xf`（`24.7°C`）、音频 `amp 0xf`、usbmux `DAGUDBG01`、`log.screen=0` 全绿。
- ✅ **宿主机单测**：`Adreno650`（`-Wall -Wextra -Werror`）与 `UsbDagu`（**2230 checks**）全绿；`dagu-gpu-irq=0` 可退回状态轮询，接线失败（GIC 未就绪 / SPI 槽满 / INTID 被占）也不致命、自动降级。
- 📌 **设计约束（踩过）**：本内核 SPI 注册表**没有 detach**（handler 活到 platform shutdown），而 `A650Irq`/`GpuIo` 会随 `GpuDevice::Stop()` 删除 ⇒ ISR 只引用 `irq/A650IrqShared.h` 的内核生命周期静态对象（`gFenceEvent` 令牌 + `__atomic_*` 计数），绝不解引用宿主；**ISR 里不打日志**（`kprintf` 关中断并抢自旋锁，可能与被打断的日志者互锁）；清位必须 `RBBM_INT_CLEAR_CMD(0x37)`（写 `0x201` 在 level-high 线上清不掉、接 GIC 后会风暴）。USB `stats` 末尾新增 `GPU-IRQ:` 一行（纯 ISR 计数只读、不动 GPU），`count/wakes/sleeps/errs/hangs/seen` 都在里面。
- ➡️ **排期（已兑现）**：M4-C 收口后主线已进 M5；**异步 `Submit`（M5-1）已于 `v58`（`3cde262`）实机验收**（见顶部焦点），下一步每进程页表（GAP-22）与 `GetSurfaceGen`(20)；90°/270° 横屏仍需先在用户态 `AdrenoMetal` 实现旋转渲染目标，继续延后。

上一阶段（2026-12-10 早，已完成留档）：**M4-A3（`v55b`）120 Hz 零拷贝显示 + Data 卷启动竞态修复已实机验收全绿并本地提交（`46a81ef` + `8bf2a57`）。** `board.toml` 从策略值 `vsync=60` 切到面板原生 `vsync=120`（配 `vsync-fixed=1`、`dpu-scanout=2`、`dagu-epss=1`），并根治 `dagu-epss=1` 提频后 `bsd_init` 抢跑 `disk0` APFS `Data` 卷注册导致的 panic。两笔本地提交：`46a81ef`（`fix(boot): wait up to 10s for Data volume seed on fast EPSS boot (v55b)`）新增 `patches/xnu/dagu-data-mount-wait.patch`（31 行）——在 `bsd/kern/kern_exec.c` 的 `native_owner_data_prepare()` 里对 `native_ram_block_volume_seed()` 加最多 `100 × 100 ms` 的 `IOSleep` 退避等待，根治 `offline scratch Data mount failed: 2` panic，并登记至 `patches/xnu/series` 与 `patches/README.md`；`8bf2a57`（`feat(display): enable native 120 Hz vsync and INTF1/2 timing readback (M4-A3 v55b)`）把 `board.toml` 切到 `"vsync=120"`，`patches/dagu-display-scanout-kona.patch`（76 行）新增 `INTF1`/`INTF2`（`0x6a800`/`0x6b000`）只读寄存器回读。归档镜像 `gen/img/boot-v55b-display-120hz-datawait-20261210.img`（`169,926,656 B`，SHA-256 `7dfe3247e48930e0a5698be5677b6a553cb2486da3b2909f091ad57d3907b180`）。
- ✅ **硬件寄存器铁证（120 Hz 物理扫描）**：`[45.578699]: DAGU-DPU: intf1=(en=1 per=11dd92 fc=143c) intf2=(en=0 per=11dd92 fc=143c)`；`0x11dd92 = 1,170,834 = 427 × 2742`（`2742 = 2560+160+18+4` 行，正是面板 120 Hz 时序），`45.58 s` 时累计 `fc = 0x143c = 5180` 帧（`v55` 在 `65.10 s` 为 `fc = 0x1d3d = 7485` 帧）⇒ 物理扫描确为 120 Hz，**DPU 侧无需重算/改 VFP 时序**。
- ✅ **运行态指标**：`disp_hz=120`、`disp_cp=0`、`disp_cp_us=0`、`dpu_state=0x80000004`；`disp_dir == disp_ret` 1:1 推进（`9 → 10 → 14 → 17 → 23`）；`log.screen=0` 自动释放，截屏无叠字。
- ✅ **120 Hz 空闲开销（12.3 s 窗口）**：`backboardd` `+384 ms`（~3.1% 单核）、`SpringBoard` `+453 ms`（~3.7% 单核），电池 `24.0°C / 558 mA`；全机回归全绿（EPSS `1517/1766/1978 MHz`、GPU `670 MHz` fence `1261`、sensor `0xf`、audio `amp 0xf`、usbmux `DAGUDBG01`）。
- 🧾 **已知外观问题（不阻塞）**：设置页「总容量」显示 4 GB，是因为 `com.apple.disk_usage` 的 `TotalDiskCapacity = 3,303,014,400 B`（`806,400 × 4096`）读到了先注册为 `disk0` 的 `SystemCryptex` 卷（3.30 GB），被按 2 的幂向上取整显示；实际 `Data` 容器（`disk3s1`；`diskN` 随 APFS 探测顺序分配、非固定编号，新增整盘介质后编号还可能再变）为 `8,388,608 × 4096 = 34,359,738,368 B`（**32 GiB**，`AFC` 实报 `FSFreeBytes = 32.19 GB`，`com.apple.disk_usage` `TotalDataCapacity = 31.19 GB` / `TotalDataAvailable = 29.09 GB`），可用空间不受影响。
- ➡️ **排期（已兑现）**：M4-A3 收口后主线焦点已切至 M4-C（GPU M6 真中断），`v56b` 已实机验收（见顶部焦点）；90°/270° 横屏仍需先在用户态 `AdrenoMetal` 实现旋转渲染目标，继续延后。

上一阶段（2026-12-10 早，已完成留档）：**M4-B（`v54`）SM8250-AC EPSS CPU 调频**（已实机一次验收并本地提交 `bc9b020`）。一句话概括：**自研 EPSS 驱动直接写 `REG_PERF_STATE`，让三簇 CPU 跑厂家 LUT 的真值档位**，全部与硬件逐档对齐、运行期换档 500 µs 内 `verified`，`cpu.freq`/`cpu.lut`/`cpu.help` 控制台命令全通。本地提交 `bc9b020`（`feat(power): enable SM8250-AC EPSS CPU frequency scaling and cpu.* console commands (M4-B v54)`，9 文件：`DaguEpssCore.h`/`DaguEpss.{h,cpp}`/`DaguPlatformReset.cpp`/`dagu-power-platform.py`/`DaguUsbCdc.cpp`/`board.toml`（`dagu-epss=1`）；宿主机单测 `Power` **664 checks**、`UsbDagu` **2,230 checks** 全绿）；归档镜像 `gen/img/boot-v54-epss-mode1-20261210.img`（`169,926,656 B`，SHA-256 `8d3de472943f741a6630bc315ec404c9d9460c617f143f9cae160b91644b11bc`）。
- ✅ **接线要点（`DaguEpss.o` 为什么不进 `libShengPlatformPower.a`）**：`configs/dagu_defconfig:57` 是 `CONFIG_XNU_SHENG_PMGR=n`，`libShengPlatformPower.a` 根本不进链接；故 `DaguEpss.o` 归档进**始终 `-force_load`** 的 `libDaguPowerReset.a`，由 `dagu_power_halt_restart_init()` 尾部弱符号调用初始化（`dagu_epss_init()` 幂等、自己读 `dagu-epss`，缺省走只读 probe）。
- ✅ **三簇 LUT 真值与调频验收（`v54` 实机）**：`little`（CPU0..3，4 物理核）**17/17 档 `300–1805 MHz`**（`576–784 mV`，全 `cc=4`），`mode 1` 保持 `1517 MHz`、`mode 2` 升 **`1709 MHz`**；`big`（CPU4..6，3 物理核）**18/18 档 `710–2419 MHz`**（`592–944 mV`，全 `cc=4`），`mode 1` **`710 → 1766 MHz`（2.49×）**、`mode 2` 升 **`2054 MHz`**；`prime`（CPU7，1 物理核）21 档中 **20 档 `cc=4`**（`845–2842 MHz`，`580–972 mV`），第 20 档 `[20] 3187 MHz 1072 mV (cc=3) [thermal]` **自动屏蔽**（与 `qcom-cpufreq-hw.c:483-495` 的 `max_cores=4` 逻辑标志逐位一致），`mode 1` **`845 → 1978 MHz`（2.34×）**、`mode 2` 升 **`2362 MHz`**。
- ✅ **稳定性与回归**：电池温度 `24.3°C`（`mode 1` 574 mA / `mode 2` 669 mA），三簇均 500 µs 内回读 `verified`、`w=1 e=0`；零拷贝下的自动 `log.screen=0`（显示 console 释放）在 `v53`/`v54` 两版同步验收通过。
- ✅ **重要勘正：L81A 面板原生刷新率实为 `120 Hz`（不是 60 Hz）**：面板 XML 写 `<DSIRefreshRate>0x780000</DSIRefreshRate>`（Q16.16 = **120.0 Hz**）、`<VerticalFrontPorch>160</VerticalFrontPorch>`，`DSIInitSequence` 无降频 DCS；stock FDT 的 `qcom,mdss-dsi-panel-framerate = <0x78>`、`qcom,dsi-supported-dfps-list = <0x78 0x3c>`（120/60，纯 VFP 切换）。⇒ `vsync=60` 是我们钉的策略值，不是硬件上限。取证与订正见 [`modules/display/notes.md`](modules/display/notes.md) §2.5、[`modules/display/status.md`](modules/display/status.md)。
- ➡️ **排期（已兑现）**：M4-A3 `vsync=120` 零拷贝显示已于 **`v55b`** 实机验收全绿（见顶部焦点），主线焦点切至 **M4-C GPU M6 真中断**；90°/270° 横屏必须先在**用户态 `AdrenoMetal` 实现旋转渲染目标**（与内核扫描器/swap 无关），继续延后。

上一阶段（2026-12-10 早，已完成留档）：**M4-A2（`v52`）DPU 零拷贝直扫**。一句话概括：**`dpu-scanout=2` 让 DPU 直接扫合成器的 IOSurface**（走 display bank 的 stage 1 窗口），不再每帧把 16 MiB 全屏 CPU 拷贝进 boot framebuffer。改动 **12 个文件**（`patches/dagu-display-scanout-kona.patch` 73 行、UFS 侧 `SmmuTakeover.h` 的 `planDpuSmmu()` + `NativeUfs.cpp` 的 `dpuAttachFresh()` 兜底、`package/Adreno650/service/A650Publish.cpp` 的 fence 强符号、零拷贝控制台自动释放 3 行补齐）；镜像 `gen/img/boot-v52-dpu-scanout-20261210.img`（`169,926,656 B`，SHA-256 `8cec362bba31df060ef3c6544d93a3858cf334da935f090650fa8d5d59359cd6`，含 Metal 插件 + Audio HAL + lockdownd `cc=7`）。
- ✅ **三代实机对比（同一台机、同一份 `stats` 只读快照）**：单帧 CPU 拷贝 **`23.3–28.7 ms`（`v50`）→ `23.1–24.2 ms`（`v51`）→ `0 µs`（`v52`）**；`backboardd` 空闲 CPU **`31.3%` → `9.6%` → `1.46%`**（5 s 仅 73 ms）；`disp_dir`（display 自己管子实际取帧数）`88→162→210` 与 `disp_ret` **1:1 同步增长**，证明在屏画面确实由 DPU 直扫、而非残留 boot framebuffer。
- ✅ **SM8250-AC DPU 拓扑与 SMMU 实机定论**：`DAGU-DPU: ready state=0x80000004 vig0=(sz=a000320 xy=0 addr=9c000000 str=1900) vig1=(sz=a000320 xy=320 addr=9c000000 str=1900) ctl=(l0=1000005 l1=1000028 fl=0)`——双 VIG 各 `800×2560` 共享平面基址 `0x9c000000`，`VIG1.SRC_XY.x = 0x320 (800)`、`stride = 0x1900 (6400 B)`、`CTL0_FLUSH = 0x1018`（hardware clears to 0）。ABL 原生已为 DPU SID `0x0820` 预建**带掩码 `0x402`** 的 SMR 并挂在 `apps_smmu` **bank 4**（旧 `usb.smmu` 只做无掩码精确匹配，故一直不打印）；`NativeUfs` 改掩码匹配后**一次命中 bank 4、零 fault 开启 Stage-1**，`dpuAttachFresh()` 动态建流只作冷启动兜底。
- ✅ **两个连带缺陷一并根治**：① `ADRENO_STUBS_SOURCE` 弱桩返回 `false` 使显示侧 `gpuWrote()` 每 200 µs 轮询到 5 s 超时（每帧死锁）→ `A650Publish.cpp` 导出真实 `native_adreno_fences`/`_fences_detail`/`native_adreno_surface_fence` 强符号覆盖；② 零拷贝跳过 CPU 拷贝回调导致 `dagu_video_console_active` 恒 1 污染截屏 → 释放移入首次 `accepted` swap，并把 `native_legacy_direct_snapshot()` 接进 `screen.snapshot`（实测 `log.screen 0` 后截图像素完全锐利无撕裂）。
- ✅ **回归**：`pymobiledevice3 usbmux list` 正常，`audio.survey` 4/4 功放与 ADSP 正常。
- ➡️ **排期（用户拍板：主线性能优先，横屏专题延后）**：**M4-B EPSS CPU 调频已在 `v54` 验收，M4-A3（`v55b`）`vsync=120` 零拷贝显示亦已验收 → 下一步 M4-C GPU M6 真中断**；90°/270° 横屏必须先在**用户态 `AdrenoMetal` 实现旋转渲染目标**（与内核扫描器/swap 无关），继续延后。

更早（2026-12-10 早，已完成留档）：**M4-A1（`v51`）`vsync=60` 刷新属性门控 + 250 ms idle watch**。结论一行概括：两处 refresh 属性原实现都只认 `hz>60`，而当时 `vsync` 钉在 60 Hz（**面板硬件原生 120 Hz**，2026-12-10 勘正，见 [`modules/display/notes.md`](modules/display/notes.md) §2.5）⇒ 既不发布 `IOMFBDisplayRefresh` 也不填 refresh 属性，render server 只能走自己的 1/60 s 心跳、idle 后 vsync 客户端永不 arm；修在 `patches/dagu-display-vsync60.patch`（102 行）。镜像 `gen/img/boot-v51-display-vsync60-20261210.img`（`169,926,656 B`，SHA-256 `b437eae08dc2586dfce9740b0de0643d89e117088db801d1b9bc9110b56e3970`），本地提交 `84d88f1`。实机收益：`backboardd` 空闲 CPU **`31.3%` → `9.6%`**；`sensor.orient ll` 不再触发 25 s 卡死与 `long update sync wait : 58:989fa1e5`，`SpringBoard` 在 **`0.09 s`** 内完成 `SBRotateScenesWorkspaceTransaction`。
- ✅ **90°/270° 横屏画面不转的真正根因已钉死（推翻旧的「未知 UI-session stall」表述）**：`ll` 下实机截图逐像素确认仍是竖屏；未缓冲 syslog（`PYTHONUNBUFFERED=1`）直接抓到 `backboardd{QuartzCore}[58] <ERROR>` 连续 `Failed to allocate [740 x 1600] / [2560 x 1600] BGRA framebuffer MTLPixelFormatBGRA8Unorm`，内核 `gpu bo` verbose 证明 `pid=58 (backboardd)` 对 `[2560×1600]` **零 `BoAlloc`/`BoImport`**（压根没进内核）。拒绝点在用户态：`UniXNU/drivers/AdrenoMetal/NativeBridgeMetalFrontend.mm:6269-6295` 读 `MTLTextureDescriptor.rotation` → `bridge/NativeMetalTexture.rs:73-75` 直接 `Err("texture rotation needs the consumer's coordinate transform")`（对当前打包的 `NativeAdrenoMetal` 二进制 `strings` 已确认编入）；`NativeLegacyDisplay.cpp:1939-1953` 亦只接受未变换 `1600×2560`（`options==0`）。取证与方法见 [`modules/display/notes.md`](modules/display/notes.md) §2.3。

上一阶段（2026-12-09，已完成留档）：**M3 USB Phase 2（L1）达成并收口于 `v50`**。M3 结论一行概括：**macOS 通过原生 usbmux 把 dagu 当 iPadOS 设备使用**（`v50` 镜像 `gen/img/boot-v50-usb-tcpseq32-20261209.img`，`169,926,656 B`，SHA-256 `699b7f7c134cfa9d6ec75c8fcce59ac1999a851ce854dd88b470e13688aaecac`）：`usbmux list` → `21H461 / DAGUDBG01 / USB`，`lockdown info` **1.44 s**（`Activated` / `21H461` / `J120AP`），**`syslog live` 实时设备 userspace 日志（4 s = 1,317 行）**、`afc` **256 KiB / 1 MiB 双向逐字节一致**（1 MiB `pull` 2.24 s）、`crash ls` **407 条真实崩溃目录项**，**免 TWRP**。六层因果链、5 个 XNU 补丁、`usb.*` 命令清单与 v50 验收表见 [`modules/usb/status.md`](modules/usb/status.md)。
- ✅ **M3 六层因果链全部闭环（2026-12-09；单笔提交 `ca71b5b`，`19 files changed, +10042 −496`，合并原 v19–v49 的 21 笔 + v50 seq32 修复；基线 `81cd218`）**：① ADT `model="iPad7,1iFPGA"` 命中苹果 FPGA 分支跳过 FairPlay（v38）→ ② 按 `AppleUSBDeviceMux` 修正出站帧（`tx_seq` 从 0、`rx_seq` 初值 `0xFFFF`、数据段 ACK `0x10`、magic `FACEFACE`，v43）→ ③ 发布 IOKit `AppleUSBDeviceMux`（门控）+ `IOUSBDeviceInterface`（`USBDeviceFunction=AppleUSBMux`、`IsActive`，v44/v45）→ ④ patch `ask_user_to_trust`（VA `0x100016278` → `mov x0,#0; ret`）并 union-mount 覆盖 `/usr/libexec`（v47/v48）→ ⑤ TrustCache `constraintCategory` 0→**7** 过 AMFI 约束（v49）→ ⑥ 主机改用 `pymobiledevice3`（Apple usbmuxd 的 `SavePairRecord` 要 `PairRecordPath`，libusbmuxd 2.1.1 不发）。阶段标记 `（vNN）` 是该能力首次真机通过点，现全部落在 `ca71b5b` 内。
- ✅ **v50 收口修复（同日，同一提交 `ca71b5b`）**：TCP `seq`/`ack`/`ourIsn`/`ourSeq`/`hostIsn`/`hostSeq`（含 `daguMuxQueueRefusal`）由 `UINT16` 升 RFC 793 **`UINT32`**，mux v2 帧头 `txSeq`/`rxSeq` 仍 16 位；根除单方向 >64 KiB 跨 65,535 B 回绕卡死 30 s。host 单测 **`PASS: 2230 checks`**（ASan/UBSan + `-Werror`）；构建补传 Audio HAL CDHash（`0f0d74cf…`）与 patched lockdownd（`09ef339b…`，`constraintCategory=7`）双哈希。终检 `usb.mux` `bad=0 tx_dropped=0 timeouts=0`、`usb.tcpstat rcvbadsum=0`。
- ⚠️ **M3 遗留（不阻塞 L1）**：设备 `WiFiAddress` 返回 NULL（`libMobileGestalt: Failed to find key WMac`）迫使 `pmd3-venv` 两处本地 `None` 过滤补丁；主机 `idevice*`（libimobiledevice）协议不匹配不可用；`dagu-lockdown-trace.patch`/`dagu-death-report.patch` 等诊断探针可评估裁剪；`board.toml:114-117` 注释仍写 legacy 为默认（实际 `:119` 已钉 `apple`，本次未改）。

**上一阶段（2026-12-08，已完成留档）：M2 Audio 全部收口。** M2 结论一行概括：**Phase A–E 全部真机验收通过**（`v13` 4× CS35L41 Rev B2 + FAT16 固件通路、`v14b` ADSP 144 ms + TCS 1 + GLink/Q6AFE 各 6 ms、`v15d` TDM 6.144 MHz + 24/24 DMA + 四扬声器逐颗 440/554/659/880 Hz、`v16c` CoreAudio HAL 系统出声、`v18d`/`v18e` 内置麦克风录音与真全双工）。
- ✅ **M2 Phase A（`v13`）**：4× CS35L41 **Rev B2**（`DEVID` 命 `0x00035a40`、`REVID 0xb2`）；`VA/VP` 常供电成立；`NON-HLOS.bin` 实测 **FAT16 / 4096 B 扇区**（`DaguFatFs` 兼支持 FAT16+FAT32）；`modem_a` 固件读取通路打通。
- ✅ **M2 Phase B（`v14b`）**：ADSP **144 ms** 启动（PAS 1 + 37 MiB 固件铺放）；**RPMh 用 TCS 1**（TCS 0 被 USB 占用）；**GLink 6 ms**、**Q6AFE 6 ms** 就绪。
- ✅ **M2 Phase C（`v15d`）**：ADSP SMMU **`0x80001801` bypass** + DMA 全 **`<4 GiB`**；Tertiary TDM **6.144 MHz**（`CLOCK_SET` `TER_TDM_IBIT=0x204`、`clk_attri=0x1`）；4 颗功放 `pup=1`；**24/24 DMA 完成**；四角逐颗纯音通过，`slot0..3 = BR/BL/TL/TR`。
- ✅ **M2 Phase D（`v16c`，2026-12-08）**：`AudioServerPlugIn` 系统出声落地——归档镜像 `gen/img/boot-v16c-audio-phased-20261208.img`（`169,926,656 B`，SHA-256 `b6341ee1f28378448ae73685eaefd47e8fc1d907b83a913d87758fcecde7c063`，HAL `cdhash 0f0d74cf204ab23707bb289681111ef372f767c3`，`page_size=4096`）；真机遥测 `hal mount: stage=5 status=0`、`service: published=1 opens=1`、`host_clock: kr=0x0 hz=19200000`、`volume: scalar=353/1000 db=-31042mB sets=60`、`stream: init=1 active=0 starts=15 stops=15 written=7741920 consumed=5110184 sent=16129 done=16101 underruns=21 silence=7 rc=0 stage=15`，`audio.ping` **5 ms**（907 s uptime）；Settings → Sound 可交互，四颗扬声器同时出声干净，音量键与滑块无 zipper 噪声。
- ✅ **Phase D 三轮 bring-up 根因全部收敛**：`v16` 用 `BuiltIn` 但缺 DataSource family 被 `audiosessiond` 拒建路由 → `v16b` 改 `Thunderbolt`（走通用外置设备默认路由）；`v16b` 同时暴露 `CLOCK_SET status=22 ADSP_ENOTREADY`、`DaguAudioLink.cpp` 200 ms 无锁 busy-wait「假锁」、阻塞 `StartIO` 与 DMA 立即释放 → `v16c` 以真 `IOLock` 守链路状态、`CLOCK_SET` 重试（2.5 s）、非阻塞请求 + DMA 常驻 + **5 s keep-alive**、线性 **`-48..0 dB`** 逐样本增益斜坡。
- ✅ **Host 单测 7 套 = 1,616 CHECK 全绿**（新增 `audio_abi_test` 58 CHECK 钉 HAL↔内核 ABI、`audio_stream_test` 306 CHECK 钉 `[R,L,L,R]` slot 标定与 19.2 MHz `ticks_per_frame`）。
- ✅ **Phase E 内核侧（`v18d`）**：**硬件结论订正——本机无 Bolero LPI DMIC 焊接**（`v17` 实扫 LPI GPIO 6/7/8/9 采出精确全 0），实为 **4× WCD938x 模拟麦 → TX SoundWire `swr2` → Bolero TX Macro DEC0 → `TX_CODEC_DMA_TX_3`**；新增 `package/Audio/dsp/DaguSwrWcd.{h,cpp}`（裸机 SWR v1.5 主控 + WCD938x），修掉 5 处寄存器级缺陷（LPI TX SWR 引脚 OE 误置 / Bolero SWR 复位脉冲缺失 / SWRM `CLK_DIV` 错致活帧字 `0x0005010F` 应为 `0x0005000F` / WCD938x TX-hold 只置不清 / Bolero `ADC_MUX0_CFG0` 1-based 差 1）；镜像 `gen/img/boot-v18d-audio-phasee-wcd938x-20261208.img`（SHA-256 `c90294ef2b53e35739a684ef8a7b1b8e96a76e52ef02a64bcfca084940a5d983`）；`audio.wcd` 全绿（`probed=1 init=1 mic=1 rc=0 stage=12 chip=00000d01`）、`audio.mic 0..3 1000` 四路均 `rc=0 got=100/100 96000B`（peak 6447/102/94/2225）且有真实本底噪声/零直流偏置。详见 [`modules/audio/design.md`](modules/audio/design.md) §2.3。
- ✅ **Phase E HAL 输入通路 + 真全双工（`v18e`，2026-12-08，已验证）**：`DaguAudioStream` 的 ASM session 2 capture → 128 KiB mono ring → HAL 输入流已真机跑通——`audio.cap 0 2000` → `rc=0 ms=2000 periods=199(+199) peak=932 resync=0 in_rc=0 stage=32 active=1`，`gained_peak=932`（HAL 输入环确有真实数据）；与 `audio.tone 0xf 440 4000 -18 0123 1` 并发 → `periods=347(+148) gained_peak=428`，ASM session 1（播放）+ session 2（采集）同时 `rc=0`，**真全双工成立**。镜像 `gen/img/boot-v18e-audio-phasee-captest-20261208.img`（`169,926,656 B`，SHA-256 `fd46e78c02a2d7632ca94e9c0cff2ab4577182850b4776287c7837ee55846321`），host 单测 **9 套 3,284 CHECK**；Phase E 代码已提交 `8b3f695`（主体）+ `81cd218`（标签规范化）。本机 iOS **无「语音备忘录」App**，故验收改用 `audio.cap` 命令行自检。硬件事实底账见 [`modules/audio/s0-facts.md`](modules/audio/s0-facts.md) §3.4 订正。
- **同日更早里程碑（v12h，2026-12-08 01:11；M1 P0-4 + 6 GiB + GPU + Display）**：
- ✅ **v12h 真机验收**：镜像 `gen/img/boot-v12h-6g-motion-20261208-0111.img`（169,926,656 B），SHA-256 `cbbe51b4b78cbb0af4a66da7c8caf4ccf09a2035ea68529f21ad7a9142e059a5`，`dagu-sensors=15`，`kernel_args` 611 B，415 s 零报错。
- ✅ **6 GiB 内存扩容实机通过**：`board.toml:158 owned_memory_size = 0x180000000`（6 GiB；`dram_size` 仍 7 GiB、`dts/dagu.dts` 不动；受 4 KiB bootstrap **16 页硬上限**约束）；真机 `vm_page_bootstrap: 1510324 free pages, 62540 wired pages`（合计 **1,572,864 页 = 精确 6.0 GiB**），桌面空闲从 4 GiB 时的 35~450 MiB 涨到 `free: 2159M`（`act: 771M`、`wire: 845M`），GPU SMMU `TTBR0=0xd72f4000`，连续运行 415 s+ 零报错。详见 [`knowledge/hardware.md`](knowledge/hardware.md)。
- ✅ **GPU `A650BoArena` `other_busy=1` 并发缺陷根治**：`A650BoArena.cpp:793-798` 曾把忙态兄弟 BO 的起点用当前请求 `iova` 顶替 → 恒真重叠误拒；引入 `Entry::pending_iova`，补齐 `Unmap` 锁外拆页表占位与跨连接重叠检查，新增 `ReentrantSmmu` 回归 host 单测。`v12g`（1860 s / 31 分钟）与 `v12h`（415 s）全程 `other_busy=1` / `map refused` **彻底归零**（此前每启必撞并伴随 `backboardd`/`SpringBoard` SIGSEGV）。
- ✅ **M1 P0-4 合成 Motion HID 阶段成果**：新增 `DaguMotionCore.h` + `DaguSensorHid.{h,cpp}`，3 台独立 `IOHIDDevice`（`Transport="SPU"`、`Built-In=true`、Accel/Gyro `Unit Exponent -3` int16 mg/mrad + 双对 `DeviceUsagePairs`、Orientation 10 字节原生 **Report ID 5** `0xff0c/{0x64..0x6a}` + `0xff00/0x23` + `0xff15/0x02` 事件驱动发送）；开机默认 `p`（竖屏），支持 `sensor.orient <p|ll|lr|ud|raw X Y Z>` 与 `sensor.motion <on|off|ts 0|1|2>`；新增 `sensors_motion_test.cpp`（**173 CHECK**），三套 host 单测全绿。实机 `p`（0° 正向竖屏）与 `ud`（180° 倒立竖屏）旋转流畅可交互。
- ⚠️ **90°/270° 横屏（2026-12-10 根因已钉死，见顶部焦点与 [`modules/display/notes.md`](modules/display/notes.md) §2.3）**：`ll`/`lr` **确实触发** iPadOS 旋转（可见横屏过渡帧、设置滚动条按横屏布局响应），但画面不转的真因是用户态 `AdrenoMetal` 硬拒 `rotation != 0` 的 texture，**不是** UI-session stall（内核槽 178 `swap_submit`、347、`validateSwap`、`surface_fallback`、`A650BoArena` 本来零报错）。参照机 `gts7xlwifi` **也未实现**可用 90°/270° 横屏（`UniXNU-gts7xlwifi/README.md:24,29`："rotation currently triggers a GPU-side reset under investigation, so the default holds portrait"）。
- ✅ **Display 原厂 VSYNC 真实绑定**：`scripts/dagu/dagu-gop-display.py` 对 6/6 字节校验后真实绑定 `_native_legacy_vsync_notify = 0xfffffff005796720` 与 `_native_legacy_set_refresh_properties = 0xfffffff00579ebb8`，移除 `DaguDisplayGlue.cpp` 空壳桩，并解除 `validateSwap` 拒绝与 `surface_fallback` 的 6 次日志盲区；dagu `kernel.macho` 侧坐标与 `vptr = __ZTV + 0x10` 注释补进 [`modules/display/notes.md`](modules/display/notes.md)。
- ✅ **M0 v10 真机验收通过（2026-12-07）**：`DaguHud`（`hud.on/off/pos/status`）、`DebugTrace`（`trace.on/dump/...`）以及 M0 其余检查项全部按预期 PASSED；M0 至此正式关门。
- ⏸️ **M0 遗留项（用户决定「当后边遗留项，后续再看」）**：① 长按物理电源键无系统响应；② 设置 → 通用 → 关机（滑动关机）卡在背光灰屏，未走 PSCI 关机（可经 `~/tools/lhs-tools/usb/usb.sh reboot-fastboot` 恢复）。
- ✅ **监控 Step 1 & Step 2（`DaguHud`）**：`package/Monitor/DaguMonitor.{h,cpp}` 160 B 稳定 ABI（v9 真机已通）+ `DaguHud.{h,cpp}` 板载 GOP 悬浮窗（`hud.on/off/pos/status` 零外部 SDK 瞬时绘制，Host 单测全绿）；Mac 仪表盘与 USB 工具箱已整合至 `~/tools/lhs-tools/usb/` 并接入 DoWork 侧栏。
- ✅ **`DebugUtil v2` + `DebugTrace` 计时环 + `pe_kprintf` 快路径 + 全仓 7 包 `types.h`**：v9 真机已验（全程驱动日志 48 行，USB 热控全通）；新增 16 KiB 无锁 `DebugTrace` 计时环（`trace.on/off/clear/status/dump`），已埋点 Display copy/vsync 与 GPU `SubmitIbs`。
- ✅ **`PE_halt_restart` 补齐**：`package/Power/{DaguPowerDispatch.h,PlatformPower.cpp}` 原子注册 PSCI 1.1 关机/重启（实机 `reboot.probe` 已验 `psci=v10001 reset=0 off=0`），前先无阻塞停 DWC3 `RUN_STOP`，Host 单测全绿。
- ✅ **M1 P0-1/P0-2/P0-3 v11b 真机全链路验收通过（2026-12-07）**：`package/Sensors/`（`hub/` 8 + `dagu/` 6 + `qcom/` 3 + `tests/` 3 文件，`scripts/dagu/dagu-sensors.py` 打包 `libDaguSensors.a`）的 **Hub 骨架 / 霍尔翻盖 / 双 BQ27Z561 + SMB5 真实电量与充电** 三件套已在真机落地，`dagu-sensors=7`（`1=Hall | 2=Fuel | 4=PMIC`），持续运行 **650 s+ 零回归**。
  - 镜像 `gen/img/boot-v11b-sensors-p0-20261207-1640.img`（169,926,656 B），SHA-256 `00717bb81f4a00518830825fdb4a1c667b8208a92e5663027c3fe5a7095ac026`。
  - 实机 `sensor.status` 实证：`[sensor] fuel v=1 on=0x3 soc=94% 4298mV 1135mA avg=1130mA 28.6C 8364mAh/8857mAh cc=390`（FCC 实测 `8857 mAh`；SE0/SE13 GENI FW 已由 ABL 预载 `master=1 slave=1`）；`[sensor] pmic v=1 usbin=1 chg=1 full=0 flt=0 st=3 apsd=17/1 qc=0 path=149 jei=0`；`[sensor] hall v=1 lid=0 tab=0 raw=1/1 ovr=0`；`[sensor] hub mask=0x7 polls=52641 ferr=0 perr=4 ps=1`。
  - 霍尔：GPIO 110/121 NORTH 上拉 `pull=3` + `IOPMrootDomain` Clamshell + `DaguBacklight` 背光联动实机 OK；PMIC：PM8150B **SID 2** `qpnp-smb5` APID 实测 `chgr=30 dcdc=31 usbin=33`，`IOPMPowerSource` 状态栏电量与充电图标正常显示。
  - **`DaguPowerSource` 已根治 v11 死锁**：因父类 `IOPMPowerSource` 在 `__kernel__` 本体，类注册改为正常 `__DATA,__mod_init_func` 早期单线程注册，不再做 `.late.o` / `preModLoad`。
  - 已知非阻塞项：`perr=4`（650 s 内偶发 4 次 SPMI 读错，`DaguButtons`（10 ms）与 `DaguPmicPower`（2 s）未共锁，UI 无感知；加一把共享轻量锁即可归零）。
- 🔄 **v12h 时点的遗留与后续（横屏已移交 M4，根因见顶部焦点）**：① **90°/270° 横屏**归入 M4 Display/GPU 专项——根因已在 `v51` 定位到用户态 `AdrenoMetal` 的 rotation 拒绝，需实现旋转渲染目标，勿再往内核/stackshot 方向盲试；② M1 剩余 `P2-1 DaguAdcThermal`（TSENS + PMIC ADC5 温度并入监控）与 `P1-0` SLPI 止损探针（PAS `0x0c`）；③ 6 GiB 扩容后可评估 GPU `owned_memory_size`/多任务内存压力进一步放开。开工前必读 [`modules/sensors/hardware/p0-facts.md`](modules/sensors/hardware/p0-facts.md) §4，并防坑：`package/Touch/DaguHidInput.cpp` 的 `edge::install` 用全局单例闩 `gInstallStarted`，Motion 设备不得抢占 `IOHIDEventDriver` 致边缘手势失效。
- ❗ **新模块硬门禁**（用户硬性要求，见 `decisions.md` D-019）：后续所有新模块点亮必须按 `package/common/types.h` 写类型、并链接 `package/common/DebugUtil`（v2）按统一日志规范打印——细则 [`knowledge/bringup-playbook.md`](knowledge/bringup-playbook.md) §3，阶段门禁 [`knowledge/dagu-roadmap.md`](knowledge/dagu-roadmap.md) §5。
- **全机路线图（M0→M5）**：[`knowledge/dagu-roadmap.md`](knowledge/dagu-roadmap.md)。

**上一阶段（2026-12-06，已完成留档）：Adreno 650 GPU / Metal 接入 —— A6 达成（`fl55` 出全彩桌面）。**
- **A1–A6 全部真机通过**：内核 GPU 上电/CP 自检/SMMU/ABI v2 → 首次真实 `SubmitIbs` 207 µs 无 fault（`fl44` `0xF47` WB-IS）→ sRGB+XR10 前端跨过 `'b3a8'`（`fl43`）→ 8 槽多客户端（`fl52`）→ **ZAP 走 SCM PAS 13 退出安全模式（`fl55`）**。
- **A6 证据（`fl55`，`boot-fl55-20261205-2310.img` sha256 `2ec3aef7`）**：`backboardd`(slot 0) / `SpringBoard`(slot 1) / `WidgetRenderer_Default`(slot 2) 并发用 GPU，18 次 `DAGU-SWAP` 1600×2560 全 `accepted=1`，`crashed=0` / `ring timeout=0` / SMMU fault=0。真机日志 `gen/bootlog/boot-fl55-20261205-2310/untagged-232200/msgbuf.txt`。
- **关键教训**：CP 上电默认在**安全模式**（`RBBM_SECVID_TRUST_CNTL(0xf400)=0x1`）；不加载 ZAP 时提交要么 `CP_OPCODE_ERROR` 要么 `ring timeout`——这是 `fl53`/`fl54` 两轮失败的真因。
- **GPU 下一阶段（归入路线图 M4）**：每进程 GPU 页表（GAP-22）、`GetSurfaceGen`(20)——见 [`knowledge/dagu-roadmap.md`](knowledge/dagu-roadmap.md) §M4；**GIC SPI 300 真中断已于 2026-12-10 由 M4-C（`v56b`，提交 `fde98c4`）落地闭环**，**M5-1 异步 `Submit` 亦已于 `v58`（`3cde262`）落地**（均见顶部焦点）；**`v111` Step 1 闭环后 GAP-22 每进程页表为插队项**，`GetSurfaceGen`(20) 随后。
- **计划与进度（单一事实来源）**：[`../package/Adreno650/PLAN.md`](../package/Adreno650/PLAN.md)（§0 现状、§1 验收阶梯、§5.2 镜像谱系、§7 变更记录）
- **架构与判据**：[`../package/Adreno650/ARCHITECTURE.md`](../package/Adreno650/ARCHITECTURE.md)
- **GPU 参考文档（现行）**：[`modules/gpu/`](modules/gpu/) —— `hardware/`（硬件事实：`power-clock`、`smmu-programming`、`smmu-initcontext`、`gmu-hfi`、`cp-sqe-zap`、`agx-abi`）、`evidence/`（取证：`vendor-boot-trace`、`vendor-kernel-rev`、`xnu-io`、`reverse/`）、`known-facts.md`、`sk-verify.md`、`gpu-audit-master.md`、`irq-design.md` + `irq-attach.patch`

## 路由

| 想知道 | 去哪 |
|---|---|
| **全机硬件模块后续点亮规划大纲（M0→M5）** | `knowledge/dagu-roadmap.md` |
| **驱动移植通用流程与验收门禁** | `knowledge/bringup-playbook.md` |
| **新模块两条硬门禁（类型 `types.h` + 日志 `DebugUtil` v2）** | `knowledge/bringup-playbook.md` §3、`knowledge/dagu-roadmap.md` §5、`decisions.md` D-019 |
| **日志框架用法与热控命令** | `../package/common/README.md` |
| **实时监控仪表盘（Mac 端 TUI / Web）** | `tools/monitor/dagu-monitor.py`、`../package/Monitor/DaguMonitor.h` |
| 构建链命令、环境、bootstrap、产物哈希 | `knowledge/build-chain-2026-11-30.md` |
| **改了什么之后该编译/打包哪些**（组合与预设） | `tools/README.md` §2 |
| 每个脚本的用途/用法 | `tools/README.md` §1 |
| 工具与脚本清单（谁被配置引用） | `knowledge/scripts-catalog.md` |
| 硬件事实（地址/拓扑） | `knowledge/hardware.md` |
| 仓库落点、禁止项、提交规范 | `knowledge/repo-placement.md` |
| 构建机制（三棵树、同名覆盖、补丁分层） | `knowledge/project-mechanics.md` |
| 官方 UniXNU 流程 | `knowledge/unixnu-official-flow.md` |
| 环境/工具就绪状态 | `modules/env/status.md` |
| 真机启动状态/卡点分析 | `modules/bringup/status.md`、`modules/bringup/notes.md` |
| 显示子系统状态（零拷贝直扫 / 横屏专题 / 证据方法） | `modules/display/status.md`、`modules/display/notes.md` |
| **GPU 计划与进度** | `../package/Adreno650/PLAN.md` |
| **GPU 架构与判据** | `../package/Adreno650/ARCHITECTURE.md` |
| **GPU 真中断（M4-C `v56b`）与异步 Submit（M5-1 `v58`）实现与判据** | `../package/Adreno650/irq/A650Irq.h`（三层分工 ISR / Start / Poll）、`A650IrqShared.h`（ISR 令牌与 `__atomic` 计数）、`../package/Adreno650/cp/A650Submit.cpp`（fence 真睡眠 / 异步入环即返）、`../package/Adreno650/service/A650Publish.cpp`（`FenceProgress` 显示 fence）、本文顶部「焦点」 |
| **GPU 硬件/取证参考** | `modules/gpu/`（目录布局见上「焦点」末条） |
| **传感器 Hub（`package/Sensors/`）设计底账** | `modules/sensors/design.md` |
| **传感器 P0 硬件与 21H461 ABI 事实（S0 精核）** | `modules/sensors/hardware/p0-facts.md` |
| **音频子系统（`package/Audio/`）设计底账** | `modules/audio/design.md` |
| **音频 S0 实证事实（固件段表 / 功放拓扑 / TDM / ADSP 常量）** | `modules/audio/s0-facts.md` |
| **USB 子系统（`package/UsbDagu/`）：CDC 控制台 + 原生 usbmux 设备链路** | `modules/usb/status.md` |
| **充电子系统（`package/Power/charging/`）：SMB5 安全提流 + 软件 JEITA** | `modules/charging/status.md`、`../package/Power/charging/DaguChargingCore.h`（白名单/策略/温区）、`../package/common/qcom/DaguSpmiV5.h`（arbiter v5）、`../package/Power/charging/tests/`、`chg.*` 控制台 |
| **M5 无线 Phase C-1（`package/Bluetooth/`、`package/Wifi/`）** | `modules/bluetooth/status.md` §9 + `phase-c2-plan.md`、`modules/wifi/status.md` + `phase-c-design.md`、`../package/Bluetooth/DaguBtSkCore.h`（naming/kpipe/OID2 契约）、`../package/Wifi/DaguWifiPhaseC.h`（BHI/BHIe 判据）、`bt.*`/`wifi.*` 控制台 |
| **CPU 调频（EPSS，M4-B `v54`）** | `../package/Power/DaguEpssCore.h`（LUT/上限决策与常量）、`../package/Power/DaguEpss.h`（控制台 ABI）、`../package/Power/tests/epss_core_test.cpp`、本文顶部「焦点」 |
| 决策历史 | `decisions.md` |
| 当天工作记录 | `log/2026-11-30.md`（旧；现行进展直接看顶部「焦点」） |

## 文件地图（新增/删除 md 必须改这张表）

| 文件 | 性质 | 更新时机 |
|---|---|---|
| `index.md` | living | 路由/地图/焦点变化 |
| `decisions.md` | 只追加 | 方向性决定 |
| `assets.md` | living | 仓库/资产/产物变化 |
| `knowledge/dagu-roadmap.md` | living | 全机阶段路线、模块拆分或优先级变化 |
| `knowledge/bringup-playbook.md` | living | 驱动移植规范、门禁或调试通道演进（含新模块两条强制硬门禁） |
| `knowledge/build-chain-2026-11-30.md` | living | 构建链结果变化 |
| `knowledge/hardware.md` | living | 硬件事实增补 |
| `knowledge/repo-placement.md` | living | 落点/禁止清单变化 |
| `knowledge/project-mechanics.md` | living | 构建机制变化 |
| `knowledge/unixnu-official-flow.md` | living | 官方流程变化 |
| `knowledge/scripts-catalog.md` | living | 脚本增删/引用变化 |
| `modules/env/status.md`、`notes.md` | living / 追加 | 环境状态 |
| `modules/bringup/status.md`、`notes.md` | living / 追加 | 真机启动状态 |
| `modules/display/status.md`、`notes.md`、`park.md` | living / 追加 | 显示子系统状态、零拷贝直扫与横屏专题、证据方法（`park.md` 为 2026-12-01 暂停期快照） |
| `modules/gpu/hardware/*` | living | 硬件事实订正（寄存器/序列/ABI） |
| `modules/gpu/evidence/*` | 只追加 | 新取证材料（trace/反编译/日志分析） |
| `modules/gpu/known-facts.md`、`sk-verify.md`、`gpu-audit-master.md`、`irq-design.md` | living | 事实清单、骨架回归判据、审计结论、中断方案 |
| `modules/sensors/design.md` | living | 传感器 Hub 架构/拆解/阶段进展变化 |
| `modules/sensors/hardware/p0-facts.md` | living | 传感器 P0 硬件/ABI 事实订正（引脚、PPID、寄存器、合成规则） |
| `modules/audio/design.md` | living | 音频拓扑/S0 取证/分阶段路线变化 |
| `modules/audio/s0-facts.md` | living | 音频 S0 实证事实订正（分区/FAT32/adsp 段表、功放 I2C+GPIO、TDM、ADSP/IPC/SMMU 常量、`j716f` 差异） |
| `modules/usb/status.md` | living | USB 身份/复合描述符、usbmux 六层因果链、XNU 补丁与 `usb.*` 命令、镜像验收与遗留项 |
| `modules/charging/status.md` | living | 充电提流策略/安全红线、SW JEITA、`chg.*`、镜像验收与后续优化 |
| `modules/bluetooth/status.md` | living | 蓝牙 Phase A/B 验收、Phase C-1 真机验收（`v73` 中断 + IBS、`v75` `bt.sk`）、踩坑史与 C-2 入口 |
| `modules/bluetooth/phase-b-design.md`、`phase-c-design.md`、`phase-c2-plan.md` | living | 蓝牙 Phase B/C 设计与 C-2（BlueTool/QcaBTType0 union-mount + TrustCache）实施计划 |
| `modules/wifi/status.md` | living | Wi-Fi Phase A/B/C-1 真机验收（`v62`/`v69`/`v77`）、固件清单、门控与 C-2 入口 |
| `modules/wifi/phase-b-design.md`、`phase-c-design.md` | living | Wi-Fi Phase B（私有 stage-1/BAR0/MHI）与 Phase C（BHI/BHIe/QMI/CE）设计 |
| `tools/README.md` | living | 工具增删或用法变化 |
| `tools/monitor/dagu-monitor.py` | living | 遥测字段/仪表盘视图/采样参数变化 |
| `log/<日期>.md` | 只追加 | 当天工作 |

## `_work/` 目录布局（2026-12-06 清理后）

```
_work/
├── index.md  decisions.md  assets.md        顶层：路由 / 决策 / 资产
├── knowledge/                                现行通用知识（8 份）
├── modules/                                 单模块：env/ bringup/ display/ gpu/ sensors/ audio/ usb/ charging/ bluetooth/ wifi/
│   └── <m>/tmp/                             ← 模块专属临时产物（gitignore）
├── tools/                                    build/ dual_sys/ forensics/ + README.md
├── third-party/LLM-Docs/                    上游文档副本
├── log/                                      当天工作记录（只追加）
└── tmp/                                      ← 跨模块临时产物（gitignore）
```

> 已删除（git 历史可取回）：`patch-work/`、`patches-draft/`、`tools/gpu-user/`、`tools/forensics/bootlog-tools/hosted/`、空文件 `pdev`。

## 规则（2026-11-30 起）

- **新起点**：旧的 docs 总结与历史归档已清理（D-018）；不再保留独立 archive，需要旧材料时查设备仓 git 历史。
- 现行知识只写 `knowledge/`；单模块状态/细节写 `modules/<x>/`（现在是 `env`、`bringup`、`display`、`gpu`、`sensors`、`audio`、`usb`、`charging`、`bluetooth`、`wifi`）。
- GPU 的**进度**只写 `../package/Adreno650/PLAN.md`、**架构**只写 `ARCHITECTURE.md`；`modules/gpu/` 只放硬件事实与取证，不再保留第二份 status/plan/living-plan（2026-12-06 清理了 55 份过期过程文档）。
- 构建入口统一是 `_work/tools/build/build-all.sh`；设备仓共 **15 个**随代码提交的构建脚本，分两处：`scripts/` 根 3 个（`build-arm-driver.py`、`build-owner-systemos-policy.py`、`package.sh`）+ `scripts/dagu/` 12 个设备专属脚本（`dagu-<module>.py` 命名；`__pycache__` 不入库）。`board.toml` 里 dagu 脚本写 `dagu/<name>.py`（相对 `tree/scripts/`），另一类写 `scripts/dagu/<name>.py`（相对树根）。
- 产物归档到工作区 `gen/img/`、owner 密钥备份到 `gen/key/`（都不在 git 内）。
- **临时产物一律写 `tmp/`**：`_work/tmp/` 为跨模块共用，模块专属用 `_work/modules/<m>/tmp/`；两者都在 `.gitignore` 内，不提交、不放参考材料。
- 本仓 `_work/` 不再保留草稿区：`patch-work/`、`patches-draft/`、`tools/gpu-user/`、`bootlog-tools/hosted/` 已于 2026-12-06 删除（需要时查本仓 git 历史），实验性补丁草案只放 `tmp/` 或直接按 `package/Adreno650/PLAN.md` 的正式补丁路径落地。
