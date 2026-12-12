# UniXNU-dagu GPU 架构优化交接单（2026-12-12 09:20）

> **项目**：小米平板 5 Pro 12.4（`dagu`，SM8250-AC / Adreno 650 v3，8+128）跑 XNU/UniXNU + iPadOS 17.7.11（`21H461`），与 Android 双系统。
> **一句话现状**：**GPU 已从「能跑」进入「量化调优」阶段**——Phase 0 全量体检 ✅、Phase 1 `v115b` 真机验收 ✅（~145 s 进桌面、~70 FPS、零故障），Phase 2 `v116` 四路并行编码 **4/4 已交卷、待统一联调**，Phase 3 目录重整未开始。**首份真机 Perfetto 已把「跑不满 120 FPS」钉死在 `CacheMaint`（占驱动 CPU 85%+）**，`v116` 就是打这一枪。
> **基线与产物**：`v115b`（本文 §2）、`gen/img/boot-v115b-gpu-p0-trace-20261212-0808.img`。**`v116` 尚未编译、尚未上机。**

---

## 1. 阶段图

```text
Phase 0  全驱动只读架构体检（4 路并行审计 + CodeGraph 索引）              ✅ 完成
Phase 1  v115 观测底座 + P0 止血提速  →  v115b 修 panic  →  真机验收     ✅ 完成（本文 §2/§3）
Phase 2  v116 四路并行编码（缓存/清单/状态页 + CP 切表 + SMMU P1 + Trace） ← 当前位置（编码 4/4 完、待联调）
Phase 3  package/Adreno650/ 5 块目录重整（纯结构、零行为变化）             ⏳ 未开始（本文 §9）
```

- Phase 0 产出：`CacheMaint`/`WriteWptrFenced`/`TLBI`/页表 O(n)/池扩容/`StatusPage` 缺口等 P0/P1 清单，全部落进 `v115`。
- Phase 1 产出（均已在 `v115b` 生效）：`DebugTrace v2` + `dagu-trace.py`/`dagu-cdc.py`、`ddr_vote=1`、4 条带 mask SMR、O(1) L3 LUT、批量 `MapExtentsVm`、首次映射免 TLBI、小区间 `TLBIVAL`、`WriteWptrFenced` 退避+死线、切表 `CP_WAIT_FOR_IDLE+ME`、`LookupMany`、`maint_pins` 锁外刷 cache。
- Phase 2 产出：见 §5（代码已在工作区，未编译未上机）。

---

## 2. 当前基线镜像（`v115b`，真机已验收）

| 项 | 值 |
|---|---|
| 镜像 | `gen/img/boot-v115b-gpu-p0-trace-20261212-0808.img` |
| 大小 | `169,926,656 B` |
| 镜像 SHA-256 | `c5a9f0d35de188dc44f1d0545dd63e610a5e686a1a6bc863a6d7c614df3aa9fe` |
| `kernel.macho` SHA-256 | `195e195443e31a1562a0ef3316ea64c5f5b6e336ce85ba3159e9c39cad3d247b` |

**真机实测（用户主观 + `dagu-cdc.py stats` 只读采样）**：

- 进桌面 **约 145 s**（对比 `v114` 335 s，快 2.3×；GPU 初始化 + 每进程隔离自检仅 0.4 s）；体感 **~70 FPS**，未跑满 120 FPS。
- **零故障**：`smmu fault=0` / `Timeout=0` / `poison=0` / `Submit failed=0` / `BoAlloc failed=0` / `BoImport failed=0` / `wptr_ret=0` / `wptr_fail=0`。
- 关键开关全部生效：`cold: ddr_vote=1 (dagu-gpu-ddr-vote, 0=off)`、`GX rail on (sptprac=0x0, ddr_vote=1, oob ack took 2 polls)`、`smmu cb split: cb0={0/1/400/401, 2/402}->0 …, cb1={4/404, 5/405}->1 …`（4 条带 mask 路由 `{0,0x401}/{2,0x400}/{4,0x400}/{5,0x400}`）、`per-proc SMMU isolation self-test PASSED`。
- 显示管线无积压：`disp_hz=120`、`disp_dir == disp_ret`、`GPU-IRQ attached=1 masked=0 errs=0 hangs=0`。
- `maint_pins` 修复真机生效：`Free() free refused (cache maint in flight)` 拦下 **151 次**并发 `BoFree` 竞态，**0 panic / 0 泄漏**。

---

## 3. 首份真机量化结论（这是 `v116` 的全部依据）

采集口径：`DebugTrace v2` 环形 4096 槽 × 40 B，`freq=19200000`（`CNTVCT_EL0`），窗口 **3.30 s / 2,788 事件 / 227 帧 / 18 页 CRC 全绿 / 0 丢包**；产物 `trace.json`（Perfetto）、`trace.svg`（火焰图）、`trace.db`（SQLite `events`/`counters`/`frames`）。

| 函数（`trace.db` 聚合） | 次数 | 总计 | 均 | 峰值 | 判读 |
|---|---:|---:|---:|---:|---|
| **`CacheMaint`**（`AcquireImportedWritesFor`） | **418** | **2,629 ms** | **6.29 ms** | **13.49 ms** | **占驱动 CPU 85%+，头号元凶** |
| `WaitFence` | 528 | 2,111 ms | 4.00 ms | 15.93 ms | 其中 **1,810 ms 是内部 `CacheMaint`** |
| `FenceWait`（真正等 GPU） | 104 | 301 ms | 2.89 ms | 9.59 ms | 硬件等待本身不贵 |
| `Submit` | 134 | 794 ms | 5.92 ms | 10.22 ms | 99% 是 `CacheMaint` |
| `RingEnqueue + WptrFenced`（真入环派发） | 134 | — | **11–47 µs** | — | 派发极快 |
| `VmDrain`（CPU 切 TTBR0） | 20 | 5.15 ms | 0.26 ms | **4.95–8.04 ms** | 总占比小，但单次峰值吃掉整帧（8.33 ms） |
| `TLBI` | 26 | 1.38 ms | 52.9 µs | 166 µs | **SMMU P0 已不是瓶颈** |
| `ActivateVm` | 20 | 0.17 ms | 8.5 µs | 66 µs | 同上 |
| `MapBatch` / `Unmap` / `BoMap` / `BoFree` | 24–48 | 1.5–13.7 ms | 60–810 µs | — | 无异常 |

**结论（一句话）**：同一帧内 `Submit` + 3~4 次 `WaitFence` 会对该客户端**全部 8~17 个导入 IOSurface 反复做全量 `dc civac`**（单次 7.5 ms；一帧白烧 **30~43 ms** CPU），把 120 Hz 硬拖成 ~70 FPS。硬件渲染与派发都不慢，**慢在重复的 cache 维护**。

复现命令（设备在桌面、USB CDC 可用时）：

```bash
python3 _work/tools/forensics/dagu-trace.py --duration 3 --stats 200 --out /tmp/t --sql-summary
python3 _work/tools/forensics/dagu-trace.py --dump-only --sql-summary   # 只读拉设备上已冻结的 ring
```

---

## 4. `v115b` 已修的两个真机事故（避坑，别再犯）

1. **`v115` 滑屏必然 panic**：`panic: IOGMD: not wired for the IODMACommand @IOMemoryDescriptor.cpp:3252`，`dagu-cdc.py sym` 一秒定栈 `SubmitCore → A650BoArena::AcquireImportedWritesFor → MaintainByDescriptor → getPhysicalSegment`。
   **根因**：把维护移出全局锁时只做了 `md->retain()`，而 `retain()` **只保 C++ 对象不析构、不保 `prepare()` 的钉页计数**，并发 `BoFree → md->complete()` 一解钉就踩未钉页。
   **修法（`v115b`）**：`Entry::maint_pins` 租借计数（锁内 `++`、锁外直刷**已缓存的 `e.extents`**、复锁 `--`），`Free()`/`Unmap()`/`ReapOrphans()` 见 `maint_pins > 0` 一律返 `Result::Busy` 或跳过；**`MaintainByDescriptor` 连函数带 `#ifdef` 全删**（内核产物中该符号 0 命中已核验）。真机挡住 151 次并发竞态。
2. **`v114` 卡死与「开机超慢」是两个独立问题**：卡死是 `v115` 那类竞态的前身；慢启动是 `v114` 之前的 panic 把 APFS 留成脏盘，`disk reloading after unclean unmount, checkpoint xid 3046/2805` → 60 次 `apfs_trim_to_prev_fsize` + 多轮 datamigrator，**不是 SMMU 回归**（`v115b` 带着同样的脏盘仍 145 s 进桌面可证）。

---

## 5. `v116` 四路并行交付明细（代码已在工作区，**未编译、未上机**）

### ① SMMU P1（`smmu/A650Smmu.{h,cpp}`、`A650SmmuPageTable.{h,cpp}`、`A650PtPool.{h,cpp}`、`A650Vm.h`）
- 兑现 `GpuSmmu` 新接口：`VmTtbr0(vm)`（`A650Smmu.cpp:288`，返回 `(asid<<48)|root_pa`，根表未建返 0）、`VmAsid`、`ReadCbTtbr0()`（`:303`，读 CB0 `0x20/0x24`）、`NoteActiveVm(vm)`（`:318`，**零 MMIO**，供 CP 环内切表后同步软件状态）、`SmmuStats(...)`（`:347`）。
- **2 MiB Block 大页**（`A650SmmuPageTable.cpp` Map/Unmap/`Describe`）：整 2 MiB 且 iova/PA 双对齐 + L2 项为空或已是 Block 时写 `(leaf_bits & ~3)|1`，`large_maps_++`；L2 是 Table 时退回 L3；`GetL3` 遇 Block 先 `SplitBlockLocked`；`Unmap` 整块清父项、部分先拆再按页清；`Describe` 绝不把 Block 当 L3 指针解引用。
- **空 L3 回收**（`A650SmmuPageTable.cpp:257` `DrainRetiredL3`）：`Slot.valid_count` 由 Map/Unmap 维护；严格三步——**先解链（父 L2 清零 + `dsb ishst` + 摘 LUT）→ 压入 32 槽 `retired_l3_` 队列（此处绝不还池）→ 调用方 `TLBI + TLBSYNC` 后**才 `FreeTable()`（`A650Smmu.cpp:813/905`）。只对进程 VM 开启。
- **池锁外预扩容**：`A650PtPool::EnsureCapacity`（`A650PtPool.cpp:270`）+ `A650Smmu::PreGrowPtPool`（`A650Smmu.cpp:409`），在拿 `lock_` 之前按 `ceil(bytes/2MiB)+2`（上限 256 张）备好 chunk，锁内 `AllocTable` 退化成 O(1) 弹栈。
- **`dagu-gpu-actlr` A/B**（`A650Smmu.cpp:196/1479`）：默认 0 保持与 `v115` 逐位一致（只清 CPRE）；`=1` 写 `qcom,actlr=0x32B` 并把 `S2CR/sCR0.SHCFG` 具名常量化为 NSH。

### ② CP 硬件环内切表（`cp/A650Cp.{h,cpp}`、`A650Ring.cpp`、`A650Submit.cpp`、`DaguGpuStart.cpp` 不存在→落 `RingStart`）
- **`CP_SMMU_TABLE_UPDATE(0x53)` 9 词前导**（`A650Cp.cpp:797` `BuildCpTableUpdate`），逐词对齐 SM8250 `adreno_iommu.c:254-303` 的 `_adreno_iommu_set_pt_v2_a6xx`：`CP_WAIT_FOR_IDLE(0x26)` → `CP_WAIT_FOR_ME(0x13)` → **`0x70D30004`**(`0x53`, count=4) → `ttbr0_lo` → `ttbr0_hi`(含 `[63:48]` ASID) → `contextidr=0` → `cb_num=0` → `CP_WAIT_FOR_ME` → `CP_WAIT_FOR_IDLE`。头字全部由 `Pm4Type7()` 生成（与包内 0x26/0x13/0x3f 同一套奇偶校验），不手写。
- **双模式**（`dagu-gpu-ttbr`）：`Cpu`（默认/`=cpu`/`=0`）100% 保持 `v115b` 语义（drain + CPU 写 `CB0.TTBR0` + `vm_just_switched_`）；`Cp` 下 `vm == ring_vm_` 零前导零 MMIO，跨 VM **不 drain**、前导插在包最前（`A650Submit.cpp:421`）、WPTR 推出成功后才记账。`kPktWords` 527→**536**（2144 B，双 `static_assert`）。
- **`ProbeCpTableSwitch`**（`A650Cp.cpp:860`）：drain → 单次 9 词包 → `ReadCbTtbr0()` 回读 → **无条件**切回内核表 → 仅逐位相等才返回 true；`StartupTtbrProbe`（`:958`）建临时 VM 探测，任一失败 fail-closed 留 `Cpu`。当前调用点只有 `A650Ring.cpp:445`。
- **`QuiesceAndDetachVm`**：两模式都先在 `dispatch_lock_` 下等 `issued` retire，只要 `ring_vm_ == vm || active_vm_ == vm || smmu_.ActiveVm() == vm` 就用 CPU `ActivateVm(kKernelVm)` 回切并置 `ring_vm_ = kKernelVm`。
- 顺手修：11 处 `0x34u` 事件 `GPU_TRACE`→`GPU_CP`（Perfetto 里不再显示 `GPU.trace:0x0034`）、`A650Irq.cpp` 注释 `32 B 槽`→`40 B 槽`。

### ③ 缓存 / 清单 / 状态页（`service/A650BoArena.{h,cpp}`、`A650UserClient.cpp`、`AGXDeviceUserClient.h`、`A650Publish.cpp`）
- **子区间定向维护**：`MaintainSpansRange`（`A650BoArena.h:269`）、`PublishImportedScoped`（`:239`，提交前只刷"这一笔真写过"的子区间）、`AcquireImportedScoped`（`:249`，**只刷 `access & 2u` 即 GPU 写入的 BO**，纯 READ 纹理/壁纸 100% skip）、`SurfaceGen`（`:254`）、`CacheMaintStats`（`:257`）。**`maint_pins` 租借与「先解链后还池」纪律全部保留**。
- **Seed-Skip**：`Entry::last_cleaned_cpu_tag / cleaned_lo_page / cleaned_hi_page`，`cpu_tag` 命中且区间已覆盖且本次不写 GPU 时直接跳过 `dc civac`；GPU 写入后清 tag 防陈旧命中（对照 `Adreno740/NativeAdrenoVm.cpp:716-743`）。
- **退休队列 + `WaitFence` 去重**：`RecordSubmittedJob`（`A650Publish.cpp:316`）登记每笔作业的 GPU-WRITE 写集合（≤16 条，超出或非 manifest 标 `full_acquire`）；`RetireCompletedJobs`（`:389`）读 `cp->FenceProgress()` 后对 `hw_retired` **一次性推进**，追平即 0 µs 返回；`WaitFence` 返回 `Ok` 后改调 `RetireCompletedJobs()`（`A650UserClient.cpp:1215`）而**不再无条件全量刷**。锁序钉死：**先读 CP 进度，再拿 `retire_lock_`，`AcquireImportedScoped` 一律在锁外**（绝不 AB-BA）。
- **4 KiB 只读 `StatusPage`**：`'STAT'`（`kStatusPageType`），`IOBufferMemoryDescriptor` 分配清零（`A650Publish.cpp:260`）、`magic='ADRS'/version=1`、seqlock 发布（`seq+1 → RELEASE 栅栏 → 载荷 → seq+2`）；`clientMemoryForType`（`A650UserClient.cpp:159/172`）`retain()` + `kIOMapReadOnly` 交出。
- **启用 `SubmitManifest(19)` / `GetSurfaceGen(20)`**（`A650UserClient.cpp:1109/1400`）+ `Params.flags` 宣告 `kParamsSubmitManifest|kParamsSubmitManifestSeed|kParamsStatusPage`（`A650Publish.cpp:1525-1527`，受 `dagu-gpu-manifest` / `-manifest-seed` / `-status-page` 三开关控制）。
- 遥测：`dagu_gpu_get_v116_stats(...)`（`A650Publish.cpp:1880`）→ CDC `[usb] GPU-V116: cp_sw=… flush=… skip=… retire=… stat_pub=… flags=0x…`（`DaguUsbCdc.cpp:5630`）。`cache maint in flight` 降 `LOG_DEBUG`。

### ④ Trace 打磨（`common/DebugUtil/{DebugTrace.cpp,TraceEvents.def}`、`UsbDagu/DaguUsbCdc.cpp`、`_work/tools/forensics/dagu-trace.py`）
- **真机 `pid` 全 0 已修**：非 ISR 且调用方未显式给 pid 时用 `proc_selfpid()` 兜底（`DebugTrace.cpp:142/331`；ISR 分支恒 0，**绝不碰 `current_proc`**）。已核验 `kernel.macho` 里 `_proc_selfpid` 为 `(__TEXT_EXEC,__text) external` 可链接，且 XNU 自己的 `IOUserClient.cpp` 就在用。
- 新增 4 条事件（不改既有编号）：`GPU_CLIENT 0x08 RetirePass`、`GPU_CLIENT 0x09 StatusPagePub`、`GPU_BO 0x16 CacheMaintSkip`、`GPU_CP 0x36 CpTableSwitch`；`dagu-trace.py` 内建表已同步（`--self-test` 70 项全 PASS）。
- `dagu-trace.py` 关键修复（`v115b` 期间踩到）：`phase='X'` 的 `ticks` **就是区间起点**（`end = start + durUs`，早前误写成 `ts-dur` 导致 Perfetto 全是零宽箭头）；`trace.dump` 的 `first` **严格 1-based**；`stats.off` 必须早于 `trace.status/dump`；进程轨拆成 `dagu-kernel`(pid 1) 与 `dagu-kernel-ISR`(pid 0)。

---

## 6. 联调前必须处理的 5 个待办（按优先级）

1. **`v116` 全量 host 单测未跑**：四路各自只做了局部自测（`-fsyntax-only` / 私有 harness）。中途两处 `-Werror` 报错（`A650BoArena.h:614` 未使用私有字段、`A650Publish.cpp` `FALSE` 未声明）**现已消失**（已 grep 复核 `seed_skip_known_` 在 `.cpp:1775` 有使用），但需**整体**复跑 `sh package/Adreno650/tests/run-host-tests.sh` 至 0 FAIL。
2. **`StartupTtbrProbe()` 未在发布路径接线**：当前唯一入口是 `A650Ring.cpp:445`；建议在 `A650Publish.cpp` 的 `SelfTestPerProcIsolation()` 之后再加一次幂等调用。**`Cp` 模式能否真的探针通过尚未上机实证**（编码期 SMMU 侧还没实现 `VmTtbr0`，现在补上了，可以验了）。
3. **2 MiB 大页 / 空 L3 回收默认关闭**（`dagu-gpu-large-pages=1` / `dagu-gpu-l3-reclaim=1` 才开）：冻结的 `gpu_host_tests.cpp` 断言了「32 MiB == 精确 18 张表」「烧穿 L3 必须 `MemoryFailed`」「回滚后槽位仍耗尽」，默认开必然打红。**需决定**：改测试断言后默认开，还是保持默认关只做 A/B 单变量。Block 的 Unmap/Describe/Dump 处理**始终生效**，不会踩踏。
4. `DebugTrace.h` 两处过时注释（`:65` 的「pid（显式传入或 0）」、`:94` 的「pid == 0 表示没有显式 pid」）——实现已改为「非 ISR 由内核补 `proc_selfpid()`」。
5. `GPU-V116` 行尾用 `\r\n`（与该文件 151 处 USB 回复行一致，非裸 `\n`）；`_work/tools/README.md` 已同步 `--dump-only`/`stats.off`/1-based 协议。

---

## 7. 下一步清单（按序执行）

1. 派 1 个统一测试子代理：把 `gpu_host_tests.cpp` 同步到 `v116` 契约（`SubmitManifest`/`StatusPage`/scoped cache/`0x53` 前导 9 词/2 MiB/空 L3 回收）并补回归；跑全套至 **0 FAIL**。
2. 接线 `cp->StartupTtbrProbe()` 到发布路径，复跑单测。
3. 复用 `build-v96` 出 **`v116 boot.img`**（§10 流程），归档 + 报 SHA-256。
4. 真机：先看体感（目标 120 FPS 附近），再拉一份 Perfetto / `trace.db` 与 `v115b` 做 **Before/After 定量对比**（`CacheMaint` 应从 2.63 s 降到 <0.1 s 量级）。
5. 达标后进 Phase 3 目录重整（§9），然后才允许 `git commit`。

---

## 8. 回退开关总表（一行一个，全部 `kernel_args`）

```text
dagu-gpu-ddr-vote      默认 1   GMU 向 RPMh 投 DDR 带宽（0 = 回退 v115 前的"无带宽档"）
dagu-gpu-ttbr          cp|cpu  切表方式（缺省探测 Cp，失败 fail-closed 留 Cpu；=0 同 cpu）
dagu-gpu-manifest      默认 1   宣告 SubmitManifest(19)，0 = 退回 v115b 全量刷
dagu-gpu-manifest-seed 默认 1   cpu_tag Seed-Skip（依赖 manifest）
dagu-gpu-status-page   默认 1   4 KiB 只读状态页（方法 21 的 'STAT' 映射）
dagu-gpu-large-pages   默认 0   2 MiB Block 大页（A/B 用）
dagu-gpu-l3-reclaim    默认 0   空 L3 回收（A/B 用）
dagu-gpu-actlr         默认 0   CB ACTLR = qcom,actlr 0x32B（A/B 用）
dagu-gpu-async         默认 1   异步提交（0 = 同步等 fence）
dagu-gpu-irq           默认 1   GIC SPI 300 真中断（0 = 状态轮询）
dagu-gpu-smmu-split    默认 1   CB0/CB1 拆分（0 = 全落 CB0）
```

---

## 9. Phase 3 架构决策：`package/Adreno650/` 收拢为 5 块（用户已拍板）

```text
package/Adreno650/
├── include/    跨层冻结契约：A650Abi.h / Gpu*.h / GpuSmmu.h / GpuCp.h / A650SmmuRegs.h / GpuFenceEvent.h
├── services/   IOKit 对外服务层：AGXAccelerator / A650UserClient / A650Publish / A650StatusPage + bo/（拆分 1790 行 A650BoArena）
├── kernel/     硬件核心层：DaguGpuStart.* 与 GpuDevice.* 直放本层根（不建 bringup/），下分 board/ smmu/ gmu/ cp/ irq/
├── diag/       无状态诊断与返回码策略（A650Diag / A650ReturnPolicy）
└── tests/      按域拆分 host 单测（test_smmu / test_cp / test_bo / test_publish）
```

依赖方向单向：`services/ → include/ ← kernel/`；同步删薄壳（`smmu/A650Vm.h`、`power/A650Power.*`、`data/ioaccelerator-base-abi.json` 迁 `docs/`）、更新 3 个 `scripts/dagu/dagu-gpu-*.py` 源清单与 `ARCHITECTURE.md`（**不新增脚本、`UniXNU/` 零改动**）。

---

## 10. 工具链、协议与构建（交接必读）

**取证工具**（`_work/tools/forensics/`，零第三方依赖）：

- `dagu-trace.py`：`--duration N` 录制 / `--dump-only` **只读拉设备上已冻结的 ring** / `--replay raw/` / `--sql-summary`；产物 `trace.json`（Perfetto `ph:"X"` 嵌套）、`trace.folded`+`trace.svg`（火焰图）、`trace.db`（`events`/`counters`/`frames` 逐帧表）。
- `dagu-cdc.py`：`status`/`stats`/`replay`/`loglevel <mod> <level> <subs>`（按 `DebugTags.def` 算掩码，不用手算 hex）/`thr <pid> --sym`/`sym <addr…>`（内核 `xcrun llvm-nm`+bisect，用户态 `ipsw dyld a2s`）。

**`DebugTrace v2` 内核协议（读侧必须照这个来）**：

- 40 B × 4096 槽 = 160 KiB BSS，时钟 `CNTVCT_EL0`，真机 `freq=19200000`；**`phase='X'` 的 `ticks` 即区间起点**（`end = start + durUs`）；`dur_us == 0` 才是瞬时标记。
- `trace.dump <first> <count>`：`first` **严格 1-based**（`first=0` 被内核回 usage）；单页 = `[trace] page v=2 cap=4096 freq=… first=… n=… total=… lost=… dropped=…` + `E ` 行 + `[trace] end n=… crc=0x…`，CRC16-CCITT（poly `0x1021`/init `0xFFFF`）覆盖该页全部 `E ` 行（含 `\n` 不含 `\r`）。
- 调 `trace.status` / `trace.dump` 之前**必须先 `stats.off`**，否则流式 `STATS`/`GPU-PERF` 行会插进页里。

**真机崩溃取证**：

```bash
python3 ~/Desktop/work/unixnu/tools/pull-bootlog_v1.py --no-reboot --out gen/bootlog/<tag>
python3 _work/tools/forensics/dagu-cdc.py sym 0xfffffff00c… --kernel out/dagu/ipados-17.7.11-21H461/dagu/kernel/kernel.macho
```

**构建与归档**：`_work/tools/build/build-all.sh kernel` → `_work/tools/build/build-boot.sh`（`build-boot.sh` 自身不编内核，会拒绝过期内核，**改了源码必须先跑 `build-all.sh kernel`**）；镜像必须复制到 `gen/img/boot-<用途>-YYYYMMDD-HHMM.img` 并报 SHA-256 + 测试步骤。构建环境变量（27 项 addon、`GPU_EXTRA_CDHASH`、`GPU_TC_CATEGORY`）**复用上次成功构建的那一组，勿重建 addon**（见 `gen/` 构建日志）。

**Live 调试**：USB CDC `/dev/cu.usbmodemDAGUDBG011`（`log.off`→`replay`→`log.on`；`stats`；`trace.*`；`usb.procs/thr/mach/fd/smmu`；`chg.*`）；`pymobiledevice3` 在 `~/Desktop/work/unixnu/tools/pmd3-venv/bin/`。

---

## 11. 代码现状清单（设备仓 `HEAD` = `971ea47`，Phase 2 全部未提交）

`git status`：**29 个已改 + 1 个新增**（`?? package/common/DebugUtil/TraceEvents.def`）。**`v113`/`v114`/`v115`/`v115b`/`v116` 全部叠在 `971ea47`（GAP-22 Phase 1）之上的工作区里，一次都没提交。**

```text
cp/       A650Cp.cpp A650Cp.h A650Ring.cpp A650Submit.cpp
gmu/      A650GmuColdStart.cpp
include/  A650SmmuRegs.h GpuCp.h GpuSmmu.h
irq/      A650Irq.cpp
smmu/     A650PtPool.cpp A650PtPool.h A650Smmu.cpp A650Smmu.h
          A650SmmuPageTable.cpp A650SmmuPageTable.h A650Vm.h
service/  A650Accelerator.h A650BoArena.cpp A650BoArena.h A650Publish.cpp
          A650ServiceState.h A650UserClient.cpp AGXDeviceUserClient.h
tests/    gpu_host_tests.cpp
Display/  DaguDisplayGlue.cpp
UsbDagu/  DaguUsbCdc.cpp
common/   DebugUtil/DebugConsole.cpp DebugUtil/DebugTrace.cpp DebugUtil/DebugTrace.h
新增      common/DebugUtil/TraceEvents.def
```

提交纪律：**用户真机验收通过后才允许 `git commit`**（`AGENTS.md` §4，一个提交一件事）；`_work/` 是独立仓库，文档单独提交；**任何 push 都要用户当次明确许可**。

## 12. v116 真机验收实测（2026-12-12 18:05，已通过）

**镜像** `gen/img/boot-v116-gpu-p1-cache-cp-smmu-20261212-1201.img`（`169,926,656 B`），SHA-256 `17652b234bd61f6a17d1d366aa0a177efa547376ce4d7988c7823641760576bf`；上游 `kernel.macho` SHA-256 `799a1dce55c93dc39029925bc031571bba0d116006293a2f5c4e82234678386e`。

- **稳定性（21 分钟连续跑）**：`up=1274.9s`、`iss=ret=6568`、`disp_dir=disp_ret=5961`，**0** err / hang / fault / Timeout / poison / free refused / panic。
- **硬件切表首跑 PASSED**：`[47.76s] cp: CP_SMMU_TABLE_UPDATE probe PASSED (ttbr0=0x100000dcdde000)`；`SelfTestPerProcIsolation` 在 **Cp 模式**下通过（**0 降级**，探针未 fail-closed 回退）；`GPU-PERF: vm_sw=389 drain_us=0 max_us=0`。

**量化对比**（`gen/trace/v116-after/trace.db`：3.395 s / 3,709 事件 / 405 帧 / 0 丢包 / 0 CRC 错）：

| 指标 | v115b | v116 | 变化 |
|---|---|---|---|
| `CacheMaint` | 2,629 ms | **292.24 ms** | -88.9%（**9.0×**） |
| `WaitFence` | 2,111 ms | **1,087.25 ms** | -48.5% |
| `VmDrain` | 5.15 ms（峰 8.04 ms） | **0.00 ms** | 归零 |
| `SubmitIbs` | — | 均 11 µs（11.4） | — |

- 后台退休线程分担 `275.3 ms`，skip 率 **87.9%**：`GPU-V116: cp_sw=389 flush=16188 skip=117632 retire=6566 stat_pub=67801 flags=0xf`；`pid` 归因生效（`pid=59 backboardd`、`pid=224 WidgetRenderer`）。
- **当前帧率与新 #1**：`Swap` 均 **61.6 FPS**（`p50=14.00 ms`、`min=8.51 ms`）；新 #1（唯一大瓶颈）为 `FenceWait` **897.91 ms**（171 次、均 5.25 ms 等 GPU 渲染），加 CPU/Metal 侧 ~6–7 ms 即单帧主体。
- **待修 2 处 trace 编号瑕疵**：`A650BoArena.cpp:1768` 的 `0x12u`、`A650Cp.cpp:829` 的 `0x31u` 未走 `TraceEvents.def` 具名枚举（只影响 dump 可读性，不影响功能）。
- **提交**：设备仓 `f9b86f0`（trace）/ `c2aceb6`（SMMU P1）/ `02cfe50`（CP 切表）/ `c05711b`（service + 测试），**均本地、未 push**；`sh package/Adreno650/tests/run-host-tests.sh` EXIT=0 PASS。

## 13. Phase 3（v117）收官验收（2026-12-12 19:10，全部 4 阶段完结）

**镜像** `gen/img/boot-v117-gpu-phase3-reorg-20261212-1857.img`（`169,926,656 B`，SHA-256 `a956bcaa3481cdfdf05bc9310bdc7701945d4ae1bc2525383b69638bef0d8048`）；`kernel.macho` SHA-256 `94518c0afea6250c86e59898b45311e00be5fd4b7800208153e4fbf193fb4483`；`__GLOBAL__sub_I_`=110、`MaintainByDescriptor`=0（v110 内存模型无回流），addon 27 项未重建。

**真机冒烟（`up=642.2s`，全部 PASS、0 故障）**：
- `CP_SMMU_TABLE_UPDATE probe PASSED`（`A650Cp.cpp:943`）；`SelfTestPerProcIsolation PASSED`（Cp 模式 0 降级）。
- `GPU-IRQ iss=ret=2708 errs=0 hangs=0`；`GPU-PERF vm_sw=143 drain_us=0 max_us=0`。
- `GPU-V116 cp_sw=143 flush=10600 skip=88909 retire=2706 flags=0xf`（skip 率 **89.3%**）；`disp_dir=disp_ret=3002`。
- 0 err / hang / fault / poison；代码仓 `git status --short` 仅余未入库 `?? gen/`。

**本地提交（`f9b86f0..HEAD` 共 6 笔，均本地、未 push）**：
`f9b86f0` trace v2 · `c2aceb6` SMMU P1 · `02cfe50` CP 切表 · `c05711b` service+测试 · `e604c1c` 5 块目录重整（+`A650BoCache` 拆分、2 处 trace 编号）· `f39f27f` host 测试拆域（70 tests）+ 文档同步。`sh package/Adreno650/tests/run-host-tests.sh` EXIT=0 PASS。

**4 阶段全部收官**：Phase 0 体检 → Phase 1 `v115b` → Phase 2 `v116` → Phase 3 `v117`（本笔，目录重整定型为 `include/ services/ kernel/ diag/ docs/` 五块）。

## 14. v118 帧率冲刺版真机验收（2026-12-12 22:45，已通过）

**镜像** `gen/img/boot-v118-gpu-fps-sprint-20261212-2101.img`（`169,926,656 B`，SHA-256 `251d8c65…`）；`kernel.macho` SHA-256 `5bf8a042…`；`__GLOBAL__sub_I_`=110、`MaintainByDescriptor`=0；3 个 display-watch 强符号反汇编核验通过。

- **长稳（98 分钟）**：`up=5868.5s`、`iss=ret=16424`、`disp_dir=disp_ret=15905`、`vm_sw=cp_sw=364(drain=0)`；**0** err / hang。
- **量化对比**（`gen/trace/v118-fps/trace.db` vs `v117` `fps-check`）：`CacheMaintPub` `356.42 → 1.19 ms`（**-99.7%**），全局 skip 率 `89.3% → 95.3%`；`FenceWait` 晚醒 p50 `861 → 68 µs`（**12.7×**）；`Swap` p50 `12.92 → 10.82 ms`、`Retire` p50 `9.69 → 8.80 ms`。
- **Display Fence-Watch 中断实证**：`0.10–0.70 ms` 唤醒 `DirectScanout`（不再等定时器 tick）。
- **下一瓶颈**：`CacheMaintAcq` 在 `backboardd` `WaitFence` 仍每帧刷 4000 页（15.625 MiB = 1600×2560×4 全屏面），均 `1.56 ms`，186× = **290.1 ms**。

## 15. v119 `owner_uncached` 验收与内核侧收底（2026-12-12 23:48）

**镜像** `gen/img/boot-v119-gpu-uncached-gate-20261212-2340.img`（`169,926,656 B`，SHA-256 `cc79974b…`，`kernel.macho` `19264e78…`，`__GLOBAL__sub_I_`=110、`MaintainByDescriptor`=0）。

- **真机实证**：`[151.69s] v119 uncached-gate: gate=1 owner_uncached=1 pages=4000 attr=0x17 needs_maint=0`；`up=367.4s`、`iss=ret=2370`、`disp_dir=disp_ret=2117`、`vm_sw=cp_sw=154(drain=0)`，**0 故障**。
- **量化收底**（`gen/trace/v119-fps/trace.db`，整帧 `events` 口径）：`CacheMaint` 总计（Pub+Acq）由 `v115b` **2,629 ms → 6.58 ms（400×↓）**（其中 `backboardd` `Acq` 仅 **0.21 ms**）；`SubmitIbs` 均 **10 µs**、显示 IRQ 唤醒 **60–110 µs**；`Swap→Retire` 配对 p50 **9.17 ms**、相邻 `Retire` 间隔 p50 **8.74 ms**、相邻 `Swap` `≤9 ms` 占 **30.7%**（73/238）。
- **结论**：整套内核 GPU 驱动仅占 **~2.6% 单核 CPU** ⇒ **内核侧已见底**，剩余 **4.7–6.3 ms** 帧间隔在用户态。
- **提交**：设备仓 `ef00d23`（`v119` 判据）+ `c788262`（PLAN.md 同步），已推 `origin/main`；`sh package/Adreno650/tests/run-host-tests.sh` EXIT=0 PASS。
