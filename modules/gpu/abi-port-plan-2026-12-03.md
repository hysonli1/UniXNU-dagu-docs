# 官方 Adreno740 wire ABI 移植方案（2026-12-03，只读分析）

**缩写**（后接 `:行`）：`A`=UniXNU/drivers/Adreno740/NativeAdrenoABI.h；`U`=`…/NativeAdrenoUserClient.cpp`；`P`=`…/NativeAdrenoPublish.cpp`；`S`=`…/NativeAdrenoSubmit.h`；`TM`=`…/NativeAdrenoTimer.cpp`；`ST`=`…/NativeAdrenoStatus.h`；`CL`=`…/NativeAdrenoClient.cpp`；`UT`=UniXNU/drivers/AdrenoMetal/NativeAdrenoUserTest.h；`H`=UniXNU-dagu/package/Gpu/service/A650Abi.h；`AC`=`…/A650Accelerator.cpp`；`BA`/`BAH`=`…/A650BoArena.cpp`/`.h`；`CP`=`…/A650Cp.cpp`；`SM`=`…/smmu/A650Smmu.h`；`PT`=`…/smmu/A650SmmuPageTable.cpp`。官方记录尺寸另有 `static_assert` 背书（A:225-253）。

## 1 逐方法对照

| # 名 | 官方入→出(B) | 字段 / 必备语义 | 我方 | 动作 |
|---|---|---|---|---|
| 1 Query | 0→24 | abi_version,input_bits,output_bits,flags,max_bo_bytes（A:40）；客户端拒未知 flag 位（CL:16）、版本必须=2（U:134） | H:47 **同形** | 复用；flags 只报真支持的位 |
| 2 BoAlloc | 16→8 | {bytes u64,align_log2 u32,contiguous u32}→{handle}（A:55-62）；bytes%4K=0、align 12..24、contig≤1、handle≠0（U:250） | H:58 入 16B 但字段错位、出 24B | 换结构；Alloc 只分配物理、不映射。注：<4GiB 时 `size=bytes 低字` 且 handle=token，故**能过**——首个真失败是 3 |
| 3 BoMap | 32→8 | {handle,iova,perm,writeback,shareability,rsv}→{iova}（A:70-80）；perm bit0 必置且≤3、wb≤1、share∈{2,3}、rsv=0、iova 4K 对齐且整段在客户端窗口内、同 BO 二次 map=Busy、reply=请求 iova（U:317-351） | **缺**（落 default，AC:236） | 新写；需 SMMU 拆卸（SM:44 空） |
| 4 BoFree | 8→0 | {handle u64}（A:81） | H:69 {token u32,rsv} | 改 u64；先 unmap 再放页 |
| 5 Submit | 3104→8 | 32B 头{count,rsv,queue,wait_fence,wait_timeout_ns}+128×24B{handle,iova,bytes}（A:89）；count 1..128、queue 须 open、wait_fence 先等、每个 bytes%4=0 且 handle 已 map（U:492-517） | H:98 2064B、queue 用 u32 且≤1（AC:167）、按 gpu_va 提交 | 换结构；改按 handle 查 + iova 校验 |
| 6 WaitFence | 16→0 | {fence u64,timeout_ns u64}（A:106）；0=只轮询一次 | H:111 8B、timeout 未用（AC:196） | 换结构；比较改 ≥ |
| 7 GetTimestamp | 0→8 | {ticks}；CP_ALWAYS_ON_COUNTER 0x980/0x981，高低字重读防撕裂（TM:16,44-52） | **缺** | 新写：`io.Read(Window::Gpu, 0x980*4/0x981*4)` |
| 8 GetStatus | 0→16 | {faults,suspends} 单调、永不清零；faults 变化=context lost（ST:6-12） | **缺** | 新写：IRQ fatal/reset 各 +1 |
| 9/10 Set/GetMetadata | 80→80 | {handle,bytes,rsv,text[64]}；Get 要求 capacity≥已存（U:854-882）；publish 层**先记账再校验 handle**（P:877-886） | **缺** | 新写，挂 BO entry；在 `run()` 入口先记账（UT:105 传伪 handle=1，校验前必须已记下） |
| 11/12 Create/CloseQueue | 8→8 / 8→0 | {queue}；0=open 自带（U:144）、create 从 1 起、close 有在途=Busy（U:832-851） | **缺**（kMaxQueues=8，H:20） | 新写 8 槽表；单 ring 够（S:285） |
| 13 BoCpuMap | 8→16 | {handle}→{token,rsv,bytes}；token 即 IOConnectMapMemory64 type；imported=Unsupported；lease 计数（U:802-814） | H:76 出字段错位（bytes 位置） | 换结构；复用描述符缓存（BAH:45-51） |
| 14 BoCpuUnmap | 16→0 | {handle,token,rsv}；最后一条 lease 才拆视图（P:1093-1103） | H:85 字段序不同 | 换结构 + lease |
| 15 GetDeviceInfo | 0→64 | 12 字段 chip_id,gmem_bytes,gmem_base,uche_trap_base,va_start,va_size,highest_bank_bit,ubwc_swizzle,macrotile_mode,ubwc_version,flags,rsv（A:158） | H:117 32B/7 字段 | 换结构；va_start=arena 窗口（UT:132 首次 map 即用） |
| 16 BoImport | 16→8 | {address,bytes}→{handle}；pin 调用方 task 页、无 CPU-map token（A:66-69） | **缺** | 暂 Unsupported + 不宣告 flag1 |
| 17 SetPriority | 8→0 | {fg,bg} 0..5、fg=3 拒；只在 publish 层接（P:1122-1138） | **缺** | 记账即 success |
| 18 Note | 128→0 | {kind,count,words[30]}；kind 1/2、count≤30（P:1105-1121） | **缺** | 记日志即 success |
| 19 SubmitManifest | 4080→8 | Submit 前缀+{flags,count,seq}+40×24B access（A:183-200）；handle 须已 map、页段在 BO 内，否则 complete=0|reason bit8（U:443-484） | **缺** | 暂 Unsupported（不宣告 flag 8/16） |
| 20 GetSurfaceGen | 8→8 | {handle}→{gen}；非 imported/未映射 → success+0（U:424-431） | **缺** | 恒 0 + success |

## 2 我们没有的设施

- **每 BO 独立拆卸**：`Unmap` 空实现（SM:44），页表 Map 直接覆写 PTE（PT:160-168）⇒ 无拆卸、地址冲突静默别名。这是 BoMap/BoFree 的真正难点，不是记录格式。
- **fence 唤醒**：只有轮询 memptrs（CP:524-537）；官方可睡到中断（P:892-953）。无 RO 状态页（'STAT'）、manifest 清单、surface 代际、任务页 pin。
- **硬件常量**：GMEM/UCHE/UBWC 无来源（官方要求 "never from a guess"，A:155）；时钟只差一次寄存器读（CP counter 可读，GMU 窗口未绑）。

## 3 最小可用子集（按 UT:117-180 调用序）

`1 → 15 → 2×2 → 3×2 → 13×2 → 5 → 6 → 7 → 14×2 → 4×2`，另加伪 handle 的 `9`。经 Turnip 建设备另需 `11`（据 `first-light-pitfalls-2026-12-03.md:17`，未在仓内核到）。
- **3 是硬门槛**：官方自测第一处失败即 BoMap（UT:133-136）。
- **15 的 va_start/va_size 必须是 arena 窗口**，否则 3 必拒；2 必须只回 handle（不再回 gpu_va）。
- **5 必须回非零 fence 且 6 用 ≥ 能判到**；7 失败非致命（UT:169 只记 error）。
- 3: 只调 `smmu_->MapUnpriv(iova, pa, bytes)` 并记 mapped；13: 回 token=BO 序号、bytes；4: 先 unmap。

## 4 风险

1. **Submit 同步等 fence**（CP:590）：官方异步返 fence，我们阻塞到 CP 完成（1000×100 µs 两段轮询，CP:86-87）。须拆"只等 ring 消费"，否则每帧 5 拉长到 100 ms 级。
2. **fence 用 `==`**（CP:529）：后续提交抬高 memptrs.fence 后旧 fence 永远等不到 ⇒ 必须 ≥ + 退役高水位。
3. **iova 不回收**（BA:70,91）＋无 unmap：128 MiB 窗口（BAH:33）在真实 Turnip 反复 map/free 下必耗尽；客户端自选地址后必须实现 unmap 与复用。
4. **槽位/单地址空间**：`kMaxBo=128`（BAH:30）、单 SMMU 页表（BA:5-8）⇒ 多队列/多进程撞上限。
5. **多 buffer**：pkt 固定 640 词、128 IB（CP:547）、ring 32 KiB（A650Layout.h:36）；一帧 524 词可容，但无 BATCH 合并，IB 多时全是同步开销。
6. **权限/缓存无法落实**：SMMU 叶子只有 kLeafPriv/kLeafUnpriv 两档（SM:122-127），perm=1(RO)/writeback/shareability 只能记录后忽略（官方真机验证过的正是非一致映射，U:337-344）。
7. **DeviceInfo 编造**：UBWC/GMEM 填错比失败更糟（Turnip 按错布局做 tiling）。
8. **长度校验**：官方按 `!=` 严格比（U:650-655），我们只比 `<`（AC:132 等）⇒ 比我们长的记录被静默接受、尾部丢弃，正是 2064/3104 错配能跑过去的原因；必须改严格相等。

## 5 改动清单（全在 package/Gpu）

| 文件 | 改动 |
|---|---|
| `service/A650Abi.h` | **替换，不做兼容层**：唯一消费者是插件/Turnip，方法号只能一套 ⇒ 20 方法 + 20 记录 + 照 A:225-253 加 `static_assert`；**版本号仍为 2**（官方 open 严格比 2，U:134，勿升级）；头注 `Adapted from: …/Adreno740/NativeAdrenoABI.h (MIT)，仅摘线格式，实现自写` |
| `service/A650BoArena.{h,cpp}` | Alloc 不映射；新增 `Map(iova,perm)`/`Unmap`/`Metadata`/`Leases`；Entry 加 mapped、metadata[64] |
| `service/A650Accelerator.cpp` | dispatch 8→20；精确长度；新增 16/17/18/19/20 分支；内核自测（AC:347-471）改直调内部 API |
| `cp/A650Cp.{h,cpp}` | WaitFence ≥；SubmitIbs 拆"提交/等 fence"；新增 GetTimestamp |
| `include/A650Regs.h` | 加 `kCpAlwaysOnCounterLo/Hi=0x980/0x981` |
| `smmu/A650Smmu.{h,cpp}` | 实现 `Unmap`（清 L3 PTE）——3/4 的前提 |
| `tests/gpu_host_tests.cpp` | 加布局 static_assert + dispatch 契约测试；`run()` 整段在 `#ifdef DAGU_GPU_KERNEL`（AC:9-332），须把编解码/校验抽成无 IOKit 的 TU 才能 host 测 |
| 文档 | `ARCHITECTURE.md` 与 `native-kext-plan`、`agx-integration` 里"16 方法"表述同步为 20 |

## 6 未确认

- GMEM 字节/基址、UCHE trap、highest_bank_bit/ubwc_swizzle/macrotile_mode/ubwc_version 真值：仓内无来源（`gpu-info-matrix.md:38` 仍 ⚠️）。
- Turnip 是否真调 16/19/20：`libvulkan_freedreno.dylib` 不在仓内，只能由 UT + 官方内核侧推断。
- `chip_id` 现值 `0x06050000|0x650`（AC:677）与真机 fuse 未对账。
