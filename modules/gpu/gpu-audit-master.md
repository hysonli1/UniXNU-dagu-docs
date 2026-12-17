# GPU 架构审计主报告（综合 10 份模块报告）

> 综合人：agent-18（总架构师）
> 日期：2026-12-04
> 输入：共享上下文 + 10 份模块报告（core-bringup / power-clock / smmu-vm / gmu-hfi / memory-bo / cp-ring /
> irq-timer / service-abi / platform-io / metal-contract），全部逐字读完，非摘要。
> **历史材料（2026-12-06 归档说明）**：那 10 份模块报告与共享上下文已在 fl55 后清理（结论已落进代码与
> `package/drivers/Adreno650/ARCHITECTURE.md`），需要原文时查 `_work` 的 git 历史（`chore: pre-cleanup snapshot` 之前的提交）。
> 背景决定（用户拍板，硬约束）：
> 1. 允许移植参考实现（tb371fc，MIT）——移植件必须保留 license 头并标注 adapted-from；
> 2. **先修正/完善大体代码架构，再填充代码实现**（架构是地基）；
> 3. 不追求速度，要求准确、不误导。
>
> 本报告遵守证据规则：跨模块结论以"模块报告亲自读到的 file:line"为准；本报告新增的裁决（合并/严重度/矛盾）均标注依据与推导链，`inference` 处明示。

---

## 0. 摘要（一页读懂）

**当前状态（已确证）**：内核侧 bring-up 全链路真机通过——GMU 冷启动（fw_init=0x100）→ GX → CP 消费 ring → `CP_MEM_WRITE` 自检 0x5AFE1234 → fence → IOKit 双服务发布 → AGXDeviceUserClient（20 方法 ABI v2）→ 隧道/mailbox → 官方 Metal 插件连接成功；floor 已绕过，`vkCreateDevice` 已发生（10 进程、BoAlloc 85/BoMap 80/BoCpuMap 66、6 MiB BO 成功）。

**两个当前阻塞（真机日志证实）**：① BO 无归属、客户端 BoFree 被 retire 缓存大幅延迟、全局单 arena `kMaxBo=128` 耗尽（已实测 `BoAlloc -> NoMemory`）；② 从未 `Submit`（方法集停在 Query/BoAlloc/BoMap/BoCpuMap/GetDeviceInfo/SetPriority）。

**十个模块报告的总体判断**：bring-up 的寄存器序列与 msm 基准吻合度高于预期（SMMU sCR0/SMR/CB、GMU 冷启动 12 寄存器、RBBM 掩码 0x13D0E3C2 等逐位对齐，且多份注释记录了真机踩坑修复）；但**服务层/提交链/内存模型与参考实现（NativeAdrenoVm/Submit/Ring/Memory/Publish）存在结构性差距**——"单全局页表 + 单 arena + 同步 Submit + 轮询中断"是一套 bring-up 脚手架，不是可持续的驱动架构。方向②（Metal 衔接）结论：插件连接契约成立，但 20 方法中 3 个未实现未宣告（能力缺失而非误调用），DeviceInfo 5 个字段与同 SoC 参考实测不符，`Submit` 的同步语义与 Turnip 的异步契约硬冲突。

**综合结论（行动口径）**：
1. 先做 skeleton 阶段（纯结构拆分/删除死代码，不改任何寄存器行为），再做 fill（按骨架填充 msm/参考语义），最后 verify（真机回归）。
2. 差距登记表合并去重后 **43 条**：P0×3、P1×17、P2×19、P3×4。
3. 三个 P0 全部在"提交链 + BO 映射"上，修完才允许动架构之外的大改；P1 中 GAP-04（setHwcg 缺失，参考实测 shader 零产出）与 GAP-07（BO 归属，即当前阻塞①）最优先。

---

## 1. 目标架构：package/drivers/Adreno650 模块骨架

### 1.1 保留 / 拆分 / 新建总表

| 现状（package/drivers/Adreno650） | 动作 | 目标骨架 | 移植参考（tb371fc，MIT） |
|---|---|---|---|
| core/GpuDevice.cpp | **保留**（编排器；fill 期修复双 SMMU Start、失败可见性） | core/GpuDevice.cpp | —（保留自研，删除阶段机双份序列已由 core-bringup 证实） |
| board/A650KernelIo / A650Io | **保留**（窗口映射与参考逐位一致，platform-io 已证实） | 同左（fill 期补 Read64/Write64、window 校验） | GpuProbe.cpp:123-152（mapWindow/wr 白名单，仅借鉴接口） |
| board/A650PlatformData | **保留**（fill 期把 cmd-db 快照迁回运行时读取） | 同左 | GpuProbe.cpp:184-221（commandDb） |
| board/A650BootArgs | **删除**（生产零调用方，core-bringup 已证实） | — | — |
| power/A650Power | **保留**（fill 期补 GxOff/CxOff 硬件序列、掉电） | 同左 | kgsl_gmu.c:1446-1490（msm 基准） |
| smmu/A650Smmu | **保留**（寄存器编程与 msm 逐位对齐，smmu-vm 已证实） | 同左（fill 期修 ID2 位段/TTBR1/TLB sync/回读校验） | ArmSmmu4K/ArmSmmu4KContext.c:36-90（kit 权威） |
| smmu/A650SmmuPageTable | **保留实现、换主人**：并入新建 vm/ 模块（先包壳不动行为；2026-12-06 起 vm/ 并入 smmu/） | smmu/A650Vm（页表生命周期、映射 record、TLB 维护、quarantine） | drivers/Adreno650/NativeAdrenoVm.cpp（602 行，**整模块移植参考**） |
| gmu/A650GmuColdStart | **保留**（真机验证过的冷启动；fill 期修 FENCE_RANGE、超时、诊断） | 同左 | adreno_a6xx_gmu.c:1048-1153（msm 基准） |
| gmu/A650GmuAdapter | **保留主体、删死代码**（LoadAndStartHfi/PowerGx/CleanRegion/ColdStart 零调用） | 同左 | — |
| memory/A650Memory | **保留**（GMU 四区域分配，职责收敛为"GMU 域内存"） | 同左 | NativeAdrenoGmuMemory.cpp |
| cp/A650Cp | **拆分**：hwInit/RingProgram/SubmitMeInit/SelfTest 留 cp/；ring 空间管理 + WPTR 掉写重试 + fence 语义 → 新 ring/；IB 提交/Job 表/hold-retire → 新 submit/（2026-12-06 起 ring/submit 均并入 cp/） | cp/A650Cp + cp/A650Ring + cp/A650Submit | NativeAdrenoRing.cpp（381 行）+ NativeAdrenoSubmit.cpp（422 行），**整模块移植参考** |
| irq/A650Irq | **保留**（fill 期接 armcpu_spi_attach + 0x37 ack 路径） | 同左 | NativeAdrenoIrq.cpp（138 行）+ GpuProbe.cpp:1006-1025 |
| service/A650Accelerator.cpp（1196 行，9 类职责混杂） | **拆分**：发布/多槽连接/mailbox poller → service/A650Publish；20 方法 dispatch → service/A650UserClientCore；取证/属性读计数 → diag/A650Diag；内核自测移 diag/ | 三个新文件 + 保留 A650Abi.h | NativeAdrenoPublish.cpp（761 行）+ NativeAdrenoUserClient.cpp（675 行），**整模块移植参考** |
| service/AGXAccelerator.cpp | **保留**（真 IOAcceleratorES 子类 staging，真机已验证） | 同左（fill 期去重与 A650Accelerator 的重复探针） | —（本仓自研补丁堆，勿动构建脚本钉符号路径） |
| service/A650BoArena | **保留壳、fill 期换内核**：per-client 句柄表 + 页段池（best-fit+合并）+ import | service/A650BoArena（接口不变，内部换模型） | NativeAdrenoMemory.cpp（320 行）+ NativeAdrenoUserClient.cpp:35-61 |
| kernel/DaguGpuEntry / DaguPlatformLateInit / DaguGpuBringUpService | **保留**（触发链已真机验证） | 同左（fill 期 bring-up 移独立线程、失败可见） | GpuProbe.cpp:1395-1396（5s 延迟线程，借鉴） |
| kernel/DaguGpuStubs | **删除空壳**（power/smmu 两个空体 + 过时头注释；dagu_gmu_probe_run 的 cmd-db/SMMU dump 保留，移 diag） | 同左收敛 | — |
| diag/DaguTrace | **保留**（fill 期修断点链三缺陷、加导出计数器） | 同左 | GpuProbe.cpp:106-111（native_gpu_rows 模式） |
| 新建 | **新建** | memory/ 内加 A650BoPool（页段池）或并入 A650BoArena | NativeAdrenoMemory.cpp:26-101（poolTake/poolGive） |
| 新建 | **新建** | irq 旁挂 timer/A650Timer | NativeAdrenoTimer.cpp（55 行，high-low-high 重试） |

**新建模块的参考文件映射（骨架阶段只建壳）**：
- `smmu/A650Vm` ← `refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/NativeAdrenoVm.{cpp,h}`（每上下文地址空间、mapping record、16 类 aliasClass、invalidateTlb/publishMapped/acquireImported、quarantine）
- `cp/A650Ring` ← `NativeAdrenoRing.{cpp,h}`（空间双检查、fenced-write 掉写重试 :104-130、fence==0/越界拒绝 :351-375）
- `cp/A650Submit` ← `NativeAdrenoSubmit.{cpp,h}`（异步 submitFramed、Job 表 hold/retire :118-130/246-276、stall 三级恢复 :296-330）
- `service/A650Publish` ← `NativeAdrenoPublish.cpp`（mailbox poller :183-212、多槽挂载 :112-114/223-274、scanout handoff :47-62/330-336）
- `service/A650UserClientCore` ← `NativeAdrenoUserClient.cpp`（per-client 句柄表 :35-61、importBo :218-297、租约 :294-320）
- BO 池 ← `NativeAdrenoMemory.cpp`（reservePool :72-101、poolTake/poolGive :26-62、importTask 阶段诊断 :177-226）
- timer ← `NativeAdrenoTimer.cpp`（:14-18 GMU 源、:44-54 撕裂重试）

移植铁律：每个移植文件头部保留 MIT license 头 + `Adapted from: SM8250_UniXNU-tb371fc/drivers/Adreno650/<file>`；寄存器值与序列照抄、注释保留；任何与 msm 基准的分歧点（如 ME_INIT 8 词 vs kgsl 树 11 词）必须写注释说明依据。

### 1.2 迁移顺序（先结构、后行为）

```
Phase skeleton（纯结构，零行为变化）
  1. SK-01 cp 拆分（代码原样搬移）
  2. SK-02 service 拆分（代码原样搬移）
  3. SK-03 vm/ 壳（现 smmu/A650Vm）（A650Vm 包住 A650SmmuPageTable，不改实现）
  4. SK-04 死代码删除（每个都有"零调用方"grep 证据）
  5. SK-05 注释与实现矛盾修正（不触寄存器行为）
  → 出口判据：构建通过 + host 测试全绿 + 真机 bring-up 日志与上一版逐行 diff 一致
Phase fill（按骨架填充行为，见 §4）
  顺序约束：GAP-01/02/03（P0）→ GAP-04/07/08/13（当前阻塞与渲染硬门槛）→
           内存模型三连（GAP-09/10/11/12）→ 异步提交（GAP-03/05/19）→
           IRQ（GAP-13/25/31/36）→ 每客户端 VM（GAP-18/22）→ DCVS/电源（GAP-14/15/33）→
           诊断/加固（P2/P3 其余）
Phase verify（真机，见 §4 VF-01..10）
```

---

## 2. bring-up 流程与 msm 对应表

格式：步骤 → 我方文件:行 → msm/参考 file:line → 状态（✅真机通过 / ⚠️有偏差（登记 GAP）/ ❌缺失 / ⏭明示跳过）。

| # | 步骤 | 我方文件 | msm / 参考 file:line | 状态 |
|---|---|---|---|---|
| 1 | 触发链：bsd_init（vfsinit 后弱符号）→ dagu_platform_late_init（IOCatalogue 登记 IOResources）→ DaguGpuBringUpService::start → dagu_gpu_bring_up | patches/xnu/dagu-gpu-bringup-register.patch:12-14；kernel/DaguGpuBringUpService.cpp:48-102；kernel/DaguPlatformLateInit.cpp:37-45 | —（自研解耦，四层已断） | ✅ |
| 2 | boot arg 分发 → dagu_gpu_start_run（gDevice 堆分配故意泄漏） | kernel/DaguGpuStubs.cpp:153-194；kernel/DaguGpuEntry.cpp:89-114 | — | ✅（⚠️空壳入口 + 头注释与代码相反，GAP-39） |
| 3 | 平台数据 + 窗口映射（12 窗，IODeviceMemory+kIOMapInhibitCache） | board/A650PlatformData.cpp:22-51；A650KernelIo.cpp:21-41 | GpuProbe.cpp:123-130 | ✅ 逐位一致 |
| 4 | CX GDSC 上电 | power/A650Power.cpp:44-57 → kit A650GmuPower.c:193-222 | kgsl_gmu.c:1465-1476（gmu_enable_gdsc；**缺 AP 侧 RPMh CX 轨投票**） | ✅（方式②） |
| 5 | GMU 时钟（GPLL0 → RCG2 200 MHz → 5 分支 + memnoc/snoc） | A650Power.cpp:58-92 → kit A650GmuPower.c:359-437 | kgsl_gmu.c:1417-1443；kgsl_gmu.h:12 | ✅（频率/分支集合等价） |
| 6 | 固件预分配 + GMU 四区域 + HFI 表构建 | core/GpuDevice.cpp:73-103；gmu/A650GmuAdapter.cpp:95-201；memory/A650Memory.cpp | kgsl_gmu.c:430-453（gmu_prealloc_req）；GpuProbe.cpp:305-341 | ✅（⚠️块表 type=1/7 语义丢弃 + 区域双份硬编码，GAP-21） |
| 7 | SMMU Start（GFSR/TLBIALL/sCR0）+ GMU 四区 Map + InitContext（6 流→CB0） | smmu/A650Smmu.cpp:98-118, 163-178, 342-466 | arm-smmu.c:4903-4936（reset/skip-init） | ✅（⚠️TLB 无同步等待 GAP-28；SID4 未路由 GAP-26；TTBR1/ID2 位段 GAP-27） |
| 8 | GMU 冷启动：RSC/PDC ucode → TCM 下载+读回 → boot 12 寄存器 → SYSRESET 释放 → FW_INIT=0x100 | gmu/A650GmuColdStart.cpp:217-540 | adreno_a6xx_gmu.c:1048-1153（a6xx_gmu_fw_start） | ⚠️ FENCE_RANGE 写 0x802800A0≠0x80A008A0（GAP-06）；超时 10ms≠100ms（GAP-16） |
| 9 | HFI_CTRL_INIT=1 → 轮询 STATUS.bit0 → HFI 启动协议（Performance/BW/CoreStart/Start） | A650GmuColdStart.cpp:554-618 | kgsl_hfi.c:695-780（hfi_start）；adreno_a6xx_gmu.c:414-431 | ✅（版本消息缺席与 msm 等价跳过，kgsl_hfi.c:627-629） |
| 10 | GX 上电：HFI msg30 {1,perf,0} + OOB bit30→bit31 + SPTPRAC 0xc0 检查 | A650GmuColdStart.cpp:675-757 | kgsl_gmu.c:504-555（gmu_dcvs_set）；adreno_a6xx_gmu.c:598-636（oob_set） | ✅（⚠️捆绑 vote+OOB=fix149 模式，换频通道缺失 GAP-15；bw 恒 0 GAP-14） |
| 11 | CP hwInit（GBIF halt×2/MEM_POOL/ROQ×2/AHB/APRIV/INT_MASK） | cp/A650Cp.cpp:213-235 | adreno_a6xx.c:425-505（a6xx_start）+ GpuProbe.cpp:630-685 | ⚠️ 缺 setHwcg（GAP-04）、UCHE trap（GAP-20）、UBWC/CP_PROTECT/HANG_INT（GAP-20/36） |
| 12 | SQE 载入+读回 → CP_SQE_INSTR_BASE → CP_SQE_CNTL=1 → ring 编程 → CP_ME_INIT → 消费验证 | cp/A650Cp.cpp:237-355, 461-508 | adreno_a6xx.c:868-895（rb_start）；NativeAdrenoCpInit.cpp:44-58 | ✅（⚠️ME_INIT 8 词/0x2F 与 kgsl 树 11 词不同、与参考/上游一致，真机验证——登记为已知差异，不判错） |
| 13 | CP 自检：CP_MEM_WRITE 0x5AFE1234 → scratch 回读；fence 0xF00D0001 → memptrs+4 | cp/A650Cp.cpp:466-508 | GpuProbe.cpp:773-847（cpStart，自检值 0xA6500C0D） | ✅ |
| 14 | ZAP（PAS13/SCM）→ CP_SET_SECURE_MODE(0) | board/A650Board.cpp:56（MakeZap=nullptr，死分支） | adreno_a6xx.c:895-906；GpuProbe.cpp:904-1004 | ⏭ 明示跳过（XNU 无 SCM/PIL，走非安全启动，ARCHITECTURE.md:59） |
| 15 | 真中断：armcpu_spi_attach(32+300) | 无（轮询：board/A650Board.cpp:48；Poll 单次调用 core/GpuDevice.cpp:233-240） | GpuProbe.cpp:1021-1039；ArmCpu.cpp:1319-1347（本内核 API 已存在、UFS 已在用 NativeUfs.cpp:1149-1156） | ❌ 缺失（GAP-13） |
| 16 | rpmhVoteDdr（apps RSC TCS0：MC0/SH0/ACV） | 无（全树无 0x18220000 访问） | GpuProbe.cpp:387-460（默认开，实测帧率 38→44） | ❌ 缺失（GAP-14） |
| 17 | 运行时 DCVS（gmu_dcvs_set 纯 HFI vote） | 无（PowerGx 死代码；SetPriority 只记账 A650Accelerator.cpp:635-642） | kgsl_gmu.c:492-543 | ❌ 缺失（GAP-15） |
| 18 | IOKit 发布（NativeAdrenoGpu 普通服务 + AGXAccelerator:IOAcceleratorES 真继承 + 手工 addInstance） | service/A650Accelerator.cpp:931-1194 | GpuProbe.cpp:1064-1078（publishMetal 单服务） | ✅（方式②，Metal 发现 `matching IOAcceleratorES -> 1`） |
| 19 | 用户客户端：20 方法 ABI v2 + 隧道 'NTNL' + mailbox 0xC0DE | service/A650Accelerator.cpp:339-657, 185-211 | NativeAdrenoUserClient.cpp；NativeAdrenoPublish.cpp:183-212 | ⚠️ 16/19/20 未实现未宣告（能力缺失）；mailbox 无 poller（GAP-23）；Submit 同步（GAP-03） |
| 20 | 自检套件：SelfTestSubmitPath（BoAlloc→CP_MEM_WRITE→IB→fence→ib_result=0xcafef00d） | core/GpuDevice.cpp:260；service/A650Accelerator.cpp:805-929 | GpuProbe.cpp:1181-1194（默认关；我方默认开） | ✅ |
| 21 | 用户态 Turnip 首次 Submit（真实渲染起点） | —（**从未发生**，当前阻塞②） | tu_knl_darwin.cc:2244-2340（darwin_queue_submit 期望异步+Busy 重试） | ❌ 待修复后验证（见 metal-contract C1-C4 候选链） |

---

## 3. 差距登记表（gap_registry）

合并规则：多份报告报同一缺陷 → 合并为一条，`来源` 列记录原始 issue id；严重度冲突时取"后果最确凿"的报告并说明（如 cp-ring P0 vs service-abi P1 的单位 bug，因 cp-ring 证明了 UINT64_MAX 回绕的确定性行为，定 P0）。
排序：P0→P3；同级按依赖（被依赖者在前）。

| ID | 严重度 | 模块 | 标题 | 来源（合并自） | blocked_by |
|---|---|---|---|---|---|
| GAP-01 | **P0** | service/BO | BoMap 未校验句柄越界读：`A650BoArena.cpp:135` 在句柄合法性校验**之前**用 `HandleSlot(handle)`（低32位-1，可到 0xFFFFFFFE）索引 `entries_[128]` → 内核 OOB 读/panic；同函数 :121-122 的拒绝宏有防护、:135 漏加；附加面：iova+bytes 回绕穿窗口校验 → 页表池 DoS | MEM-BO-01(P0) + service-abi #1(P0) + MC-1(P1，同缺陷定级偏低) | — |
| GAP-02 | **P0** | cp | WaitFenceTimeout 时间单位错误：`mach_absolute_time()/1000` 当纳秒（A650Cp.cpp:553-560）；`timeout_ns=UINT64_MAX`（Turnip vkQueueWaitIdle/Busy 重试路径）使 deadline 加法回绕 → **立即超时 → IOKit 死循环风暴**；正常 100ms 切片被放大 ~41667 倍（timebase 41.67ns/tick 时）→ ~69 分钟阻塞 | cp-ring #1(P0) + service-abi #7(P1) + irq-timer（做错了清单 #7）。定 P0 依据：UINT64_MAX 回绕是确定性行为 | — |
| GAP-03 | **P0** | cp/service | Submit 同步阻塞等 fence（A650Cp.cpp:641）+ 固定 100ms 轮询上限（kPollCount=1000×100µs）+ 从不返回 Busy：Turnip 期望异步立即返回 fence、资源满回 Busy 重试（tu_knl_darwin.cc:2245-2254）；非 Busy 错误 → `vk_device_set_lost` → 重负载帧（>100ms 执行）确定性设备丢失 | cp-ring #3(P1) + service-abi #2(P1) + MC-7(P2)。定 P0 依据：客户端协议根本错配 + 确定性 lost | GAP-05, GAP-19 |
| GAP-04 | P1 | power/cp | setHwcg 整体缺失：SP 时钟切换 + a650 49 项 hwcg 表 + RBBM_CLOCK_CNTL=0x8aa8aa82；参考实测缺失后果="shader 零产出、UI 全零帧"（GpuProbe.cpp:610-612）。当前只验证到 CP 消费 ring，未跑 shader | power-clock #2 + core-bringup §2/6.8 + cp-ring §2（跨模块） | — |
| GAP-05 | P1 | cp/submit | 提交链无并发防护：`wptr_`/`gFenceSeq` 非原子、ring 无空间检查/背压（A650Cp.cpp:412-416）、失败后 wptr 不回退无恢复、WPTR 写无 GMU fenced-write 掉写重试（参考同 SoC 实测 5361/5397 次掉写，NativeAdrenoRing.cpp:100-130） | cp-ring #2/#4/#6 + smmu-vm P0-1（锁部分）+ service-abi #4 + MC-6。**nuance**：irq-timer 证实 XNU IOUserClient 默认每客户端写锁串行化同客户端 externalMethod（IOUserClient.cpp:6426-6430），故同客户端多线程竞态被内核串行化、不成立为 P0；但非 0x4147 type 的客户端被接受（service-abi #4）→ 跨客户端竞态仍成立 → 定 P1 | — |
| GAP-06 | P1 | gmu | AHB_FENCE_RANGE_0 写 0x802800A0，与 msm `GMU_FENCE_RANGE_MASK`=0x80A008A0（adreno_a6xx_gmu.c:1024）及本文件注释引用的 vendor 立即数不符（A650GmuColdStart.cpp:76-77 代码 vs 注释自相矛盾；kit A650Gmu.c:33 同错）。XOR=0x00880020 落在 fence 范围字段；当前无 IFPC/slumber 无可见影响，改值需真机回归 | power-clock #1 + gmu-hfi P1-2 | — |
| GAP-07 | P1 | memory/service | BO 无 client 归属、clientClose 不回收（A650Accelerator.cpp:227-238 只 terminate）、全局单 arena kMaxBo=128 → 多进程建设备累积耗尽（**当前阻塞①**，实测 NoMemory）。参考三层保障：per-client 句柄表 + releaseAll + 关闭拒绝/隔离 | MEM-BO-02 + service-abi #6 + MC-9（C2 候选） | — |
| GAP-08 | P1 | memory/service | BoFree 无 CPU 映射租约门控、无 in-flight 检查：Free 直接 IOFreeContiguous（A650BoArena.cpp:188-213），用户 PTE 越过 BoFree 存活 → pmap 断言/数据破坏；token 无代际保护（slot+1 复用后旧 token 指新 BO）。参考 freeBo 在 leases 非零回 Busy（NativeAdrenoUserClient.cpp:302）+ dropViews 强制拆视图 | MEM-BO-03 + service-abi #3 + MC-5 | GAP-07 |
| GAP-09 | P1 | memory/smmu | 强制 IOMallocContiguous（`(void)contiguous`，A650BoArena.cpp:36-52）+ AlignUp 16 KiB 膨胀 + 页表无占用检查静默覆写 PTE（A650SmmuPageTable.cpp:188）：Turnip 4 KiB 粒度发 iova 且把"内核会拒绝重叠"当契约（tu_knl_darwin.cc:194-196），相邻 BO 间隔 <16 KiB 时合法布局互相覆写；物理连续对逐页 SMMU 映射无收益、大 BO 碎片化失败 | MEM-BO-04 + MC-2 + MC-3 + smmu-vm（缺重叠预检） | — |
| GAP-10 | P1 | smmu/memory/service | writeback/shareability/**permissions** 三属性整体丢弃 + 仍宣告 kParamsOwnedCoherent + 无提交前后缓存维护钩子（publishForDevice/acquireDeviceWrites）：客户端以 kIOMapCopybackCache 写 IB（脏行在 CPU cache）而提交前只有 dsb（不 clean cache）→ CP 读旧 IB（参考 int-147 同构：cacheable+WB → IB 执行全零、GPU 挂死，NativeAdrenoUserClient.cpp:197-207）；`*options |= kIOMapInhibitCache` 对 copyback 是 no-op、对 WC(0x401) 扭成 CopybackInner(0x501)——两个方向都错或无效，必须删 | MEM-BO-06 + service-abi #8 + MC-4 | GAP-09 |
| GAP-11 | P1 | smmu/memory | Map 中途失败无回滚（半映射残留）+ Unmap 是 VOID 失败静默（GpuSmmu.h:15）+ Free 在 `e.iova==0` 时跳过 Unmap 直接释放物理内存 → 残留 PTE 指向已释放 PA（A650BoArena.cpp:192-203）。参考：预检 span 容量 + 批事务 + quarantine | smmu-vm P0-2(P0) + P1-3 + MEM-BO-05(P2)。定 P1 依据：需"槽耗尽+Free"组合触发，非无条件 | GAP-12 |
| GAP-12 | P1 | smmu | 页表无锁（l2/l3_count_/pool_used_ 裸奔，跨客户端并发可撕裂）+ 每次 Map 向活页表 root[0x1fe] 写诊断魔数（S/A650Smmu.cpp:149，可能毁掉整条 L2/L3 链）+ L3 槽 96 永不回收（Unmap 只清叶子不还槽，长命 render server 硬上限 192 MiB 去重窗口，耗尽后永久 Map 失败） | smmu-vm P0-1（锁部分，nuance 见 GAP-05）+ P1-4 + P1-5 | GAP-05 |
| GAP-13 | P1 | irq | 中断清位写 RBBM_INT_0_STATUS(0x201) 而非 RBBM_INT_CLEAR_CMD(0x37)（A650Irq.cpp:74/115/122）：level-high SPI 300 接上后电平不掉 → **第一天即中断风暴**（vendor adreno.c:710-711、GpuProbe.cpp:1011 全是 0x37）；HANG_INT_CNTL(0x1f) 从未配置（bit23 形同虚设）；request_only 语义丢失（probe 期即写寄存器且在上电前，与自家"时钟未开读寄存器挂总线"注释矛盾）；GIC 接线 API 本内核已有（ArmCpu.cpp:1319）且 UFS 在用——注释"本端口没有 GIC"已过时 | irq-timer（合并 2.1/5.1/6-6/6-8 + P1 修复优先级 #1/#3） | — |
| GAP-14 | P1 | power/gmu | DDR 带宽投票两条路全缺：GMU bw 表只有 "off" 一级（vote={1,perf,0}，bw 恒 0）+ 无 AP 侧 RSC TCS 投票（rpmhVoteDdr）。参考实测无投票时 DDR 停 1555 MHz、投票后帧率 38→44 | power-clock #3 + core-bringup §2 | — |
| GAP-15 | P1 | power/gmu/service | 运行时 DCVS 换频通道不存在：PowerGx 死代码、GxOn 恒 Unsupported、SetPriority 只记账；GX 上电捆绑 vote+OOB（fix149 已知缺陷模式：GX 已上电后换频再走 OOB 握手 → ack 永不到达）；perf_index 生产零赋值 → 静默钳到 7 → GPU 恒锁启动档 | power-clock #4 + gmu-hfi P2-3 | — |
| GAP-16 | P1 | gmu | WaitFwInit 忽略 timeout_us 参数（`(void)timeout_us`，A650GmuColdStart.cpp:489）：实际预算 100×100µs=10ms，调用方传 100ms、msm GMU_START_TIMEOUT=100ms（adreno_a6xx_gmu.c:292）→ 首启时钟爬坡慢时误判失败触发 ResetAfterFailure | gmu-hfi P1-1 + power-clock #7(P2) | — |
| GAP-17 | P1 | service/metal | DeviceInfo 5 字段与同 SoC 参考实测不符：gmem_bytes=512K（应 0x120000，错 tile 预算→GMEM 渲染路径错误）、ubwc_swizzle=0（应 6，UBWC 布局错）、macrotile_mode=0（应 1）、uche_trap_base=0（应 0x1fffffffff000）、chip_id 低字节 0xff（非硬件 ADRENO_CHIPID 值） | MC-17（+ platform-io #2 uche 部分与 GAP-20 同源） | — |
| GAP-18 | P1 | service | 单客户端门（gPluginClientsLive，仅拦 type=0x4147）与多进程并发渲染硬冲突：第二进程 Busy → VK_ERROR_INITIALIZATION_FAILED（壁纸/小组件黑屏，参考 int-196 同款）；同时任意非 0x4147 type 都被授予完整客户端（打点 0x4147xxxx 也建真 client）→ 门给出"单客户端"幻觉却不是真单客户端 | service-abi #5 + metal-contract（每客户端 VM 缺失的同一后果） | GAP-22 |
| GAP-19 | P1 | cp | fence seq 语义缺陷：无"seq≤最后已提交"校验（任意未提交 fence 立即满足，自检残留 0xF00D0001 放大）、fence=0 不拒绝（回绕后恒真）、无 wrap delta 语义（UINT32 回绕后 `>=` 假完成）、ABI 64 位 fence 被截断为 32 位、提交前 `mp[1]=0` 清零窗口（异步化后击穿其他等待者） | cp-ring #5 + irq-timer（7.3 #8/#10）+ service-abi（6.6 顺带项） | GAP-03 |
| GAP-20 | P1 | cp/platform | UCHE trap 范围从未编程（WRITE_RANGE_MAX/TRAP_BASE/WRITE_THRU_BASE）→ GPU OOB 访问不落 trap、静默读写越界内存；且无 UCHE 0xE00 块转储路径。msm adreno_a6xx.c:444-449；参考 GpuProbe.cpp:644-646 | platform-io #2 + MC-17（uche 行） | GAP-04 |
| GAP-21 | P2 | gmu | 固件块表解析不完整：type=1/7（PREALLOC_REQ/PERSIST）语义读入不消费、区域表在 Adapter/ColdStart 双份硬编码、越界记录静默丢弃（BuildFilteredFirmware 把"可检测错误"变"无诊断挂死"）；固件更新新增区域即静默丢 payload | gmu-hfi P2-2 | — |
| GAP-22 | P2 | smmu/service | 每客户端 VM/页表/地址窗口缺失（架构级）：单页表+ASID=1+6 流固定 CB0+单 VA 窗口。是 GAP-18 单客户端门与跨进程 PTE 覆写（GAP-09）的根因；迁移需先补齐"映射元数据+锁+失败状态机"三件 | smmu-vm missing#1 + service-abi missing#2 + MC missing#5 | GAP-09, GAP-12 |
| GAP-23 | P2 | service | mailbox 只有被动页、无轮询线程：沙箱不放行任何 selector 时客户端回退 mailbox 3s 超时 -2 → 后备通道是死的（官方契约 NativeAdrenoUserTest.h:55-71）；参考 nativeAdrenoMailboxPoller 1kHz 轮询 + owner 绑定 | service-abi #8 + metal-contract missing#6 | — |
| GAP-24 | P2 | service/metal | scanout handoff 整链缺失：open type 0x4148、方法 0x7000-0x7003、scanout 内存 type 0x5343 全无 → GopFramebuffer 无法经 GPU 呈现（显示链） | metal-contract §4 + missing#4 | — |
| GAP-25 | P2 | irq/service | GetStatus 恒 0 且返回 Success：客户端按"无计数器=健康"与"计数变化=重启记账"二选一，我们恒 0+Success 使上下文丢失检测永久失效（真挂死也报健康）；参考无挂接时返回 Unsupported | MC-15/H5 + service-abi #6 + memory-bo 上下文 | GAP-13 |
| GAP-26 | P2 | smmu | gmu_user(SID 4) 未路由 + 6/6 槽满无余量 + `route_count>num_smr` 静默丢路由 + sCR0.USFCFG 未置位（未匹配流行为实现定义）+ 先 SMR 后 S2CR 写序与 msm 相反（运行时重定向时暴露）；"SMR.MASK 只有 5 位"注释与寄存器定义矛盾（实际 15 位） | smmu-vm P2-6 | — |
| GAP-27 | P2 | smmu | 硬编码 CB 映像 + ID2 位段读错（IAS 读 [3:0] 应为 [11:8]，自描述校验门失效）+ TTBR1 位段写错（ASID<<16 写低字，应在 [63:48]，靠 EPD1=1 掩盖）+ CB 写完无回读校验；OAS≠36 的板子上静默截断设备地址空间 | smmu-vm P2-7 | — |
| GAP-28 | P2 | smmu | TLB 同步等待缺失：map/unmap 写 TLBSYNC 后不轮询 TLBSTATUS（只有 InitContext 轮询）、Start 的全局 TLBI 后无全局 sTLBGSYNC → "映射变更已对硬件生效"无硬件证据；并发模型修复后的必要前置 | smmu-vm P2-8 | GAP-12 |
| GAP-29 | P2 | platform | cmd-db 编译期单机快照（2026-12-01 dump）：无运行时 magic/version 校验、缺 gmxc.lvl、BCM 地址硬编码；换板/换 AOP 固件后电压投票表静默过期 | platform-io #3 + gmu-hfi B-6 | — |
| GAP-30 | P2 | platform/diag | 挂死/总线错误现场可读性：零导出计数器（无 extern "C" volatile）、无独立 regDump（参考 10 块）/hangRows（IB1/IB2/SQE PC）/heartbeat 线程；现有转储仅 A650Cp 内联 7 寄存器 | platform-io #1 | — |
| GAP-31 | P2 | platform/diag | 断点链三缺陷：Report 被 diag 门控吞掉（与 bp 参数独立设置时断点永不触发）、成功路径 Report 4 处不可达死代码（GpuDevice.cpp:70/102/189/265）、断点日志恒 node=0 丢 tag | platform-io #4 + core-bringup B1 | — |
| GAP-32 | P2 | platform | Read 越界静默返回 0、Write 越界静默丢弃、LastError 生产零调用方 → 寄存器读写错误不可观测（0 是合法值无法区分）；缺 window 枚举越界校验 | platform-io #5/#6（校验部分） | — |
| GAP-33 | P2 | power | 掉电路径不存在：CxOff 只清标志、GxOff 空、OobSet(false) 写错寄存器（清 GMU2HOST ack 锁存 vs msm 写 HOST2GMU_INTR_SET BIT31）且无调用方、GpuDevice::Stop 只 delete 不下电不 unpublish；对照 msm gmu_disable_clks/gdsc + slumber 序列 | power-clock #5/#6 + gmu-hfi P3-1 + core-bringup §4 | GAP-15 |
| GAP-34 | P2 | core | StartEngine 重调 smmu_->Start()（GMU 已运行、GX 已上电后第二次全局复位 GFSR/TLBI/sCR0）；StartEngine 吞 Publish/自检错误恒返回 Ok（失败不可见）；bring-up 同步阻塞 IOKit start() 线程（参考刻意独立线程+5s 延迟）；失败不回滚（电源已开即漏） | core-bringup R1/H1/H2/H3/B3 | — |
| GAP-35 | P2 | cp | IB 长度无 20-bit 上限校验（≤0xFFFFF dwords=4MiB-4B）：6 MiB BO 整体提交时 IB_SIZE 溢出被 CP 截断 → 静默执行半截/opcode error；参考显式拒绝（NativeAdrenoSubmit.cpp:155） | cp-ring #7 | — |
| GAP-36 | P2 | cp/irq | CP hang 检测状态位不全：只读 cp_int/cp_hw_fault/rbbm_int/rbbm_status 且不解码；缺 CP_SQE_STAT_DATA（故障 opcode）、CP_PROTECT_STATUS、RBBM_STATUS1-3、CP_IB1/IB2_BASE/REM；超时路径不清 RBBM_INT_0_STATUS（每 fence 带 IRQ 位 → 状态位永久累积，接中断前必须先清） | cp-ring #8 + irq-timer（4.5 相关） | GAP-13 |
| GAP-37 | P2 | gmu | GMU 启动失败诊断缺失：FW_INIT 超时不读 DTCM breadcrumb 0x3FDC（固件崩溃协议区，a650_gmu.bin rec5 实证）、无 ITCM/DTCM 全景快照（msm gmu_core_snapshot）、只读 1/5 个版本字（pwr/hfi 版本缺失 → DCVS v1/v2 决策被固定 v2） | gmu-hfi P2-1 + missing#2 | — |
| GAP-38 | P2 | service | 沙箱放行方案的两个弱点：白名单属性 NativeSandboxGrantProcess 是用户可写注册表属性（set-properties 被放行 → 白名单内进程可改写提权）；两道沙箱门从不执行 → 丢失"谁被哪道门拒绝"的取证 | service-abi 4.2 | — |
| GAP-43 | P2 | memory/service | BoImport(16) 未实现且未宣告（kParamsHostImport 不置位，Turnip 侧 gating 一致、不会误调用）：丢失 IOSurface 零拷贝/只读导入与逐页 PA 诊断能力。移植清单=importTask 阶段诊断（busy/参数/CPU 4K 检查 :179-187、importRange 双路径 :163-176、RO 回退 :191-202、逐页 PA 校验 :207-218）+ prepare/complete/quarantine（NativeAdrenoMemory.cpp:228-263） | MEM-BO-07 + service-abi missing#9 + MC missing#1 | GAP-09 |
| GAP-39 | P3 | 多模块 | 死代码/注释漂移批：DaguGpuStubs 两个空壳+头注释三处与代码相反、A650BootArgs 零生产调用、descs_ 死成员、Tcu/PdcSeq 死窗口、LoadAndStartHfi/PowerGx/CleanRegion/ColdStart 零调用、A650BoArena::Unmap 零调用方（Free 内联重写未复用）、A650Memory::AllocRegion 死路径槽泄漏（P3 未列 top-8）、三元恒等赋值、GpuDevice.h/A650Power.h/A650KernelIo.h/A650GmuAdapter.h 头注释与实现矛盾、SptpracEnable 论证理由错误（结论恰巧正确）、ARCHITECTURE.md:159 OobSet 恒 Unsupported 注释已过时 | core-bringup B5/B6 + power-clock + gmu-hfi P3-3 + platform-io #7 + memory-bo（§6 死代码/潜在缺陷 P3） | — |
| GAP-40 | P3 | gmu/irq | GMU2HOST_INTR_MASK 掩码位与 msm 不同（bit23 vs BIT1|2|15，接 GIC 前必须按 a6xx_gmu.xml 对齐）；RSC 冷启动唤醒握手注释自相矛盾（代码与 kit/参考一致、真机工作）；chipid 压缩 4-bit 移位丢 speedbin（双方真机可用）；Poll 无挂钟上限与时钟单调校验；HFI limits {100,10,...} 比参考紧 | gmu-hfi P3-2/P3-4 + 方式不同 #2/#3/#5 | — |
| GAP-41 | P3 | cp/service | 小缺陷批：Timestamp 单次 low→high 读有进位撕裂窗口（参考 high-low-high 8 次重试）；BoCpuUnmap 恒 Success 不校验 token；SetPriority 不校验 foreground==3；GetMetadata 静默截断（参考拒绝）；gQueues 全局跨客户端 + gNextQueue 回绕；mailbox 页 kIODirectionOutIn 与参考相反；隧道头对所有 depth=0 调用无条件判定（合法输入恰为 'NTNL' 会误判） | cp-ring #8 杂项 + MC-10/11 + service-abi 6.9 | — |
| GAP-42 | P3 | power | perf_index 生产零赋值（唯一赋值在 host mock）→ OobSet 静默钳到 7 → GX 恒启动档；ValidateFirmware 要求 1..gfx_count 却无生产调用方（数据与契约脱钩）；GX 恒顶档无 boot-arg 控制（参考 tb371fc-gpu-perf） | core-bringup R3 + power-clock #4 附项 | GAP-15 |

---

## 4. 行动项

### 4.1 phase=skeleton（纯结构改动，不改任何寄存器/协议行为）

| ID | 标题 | depends_on | verification |
|---|---|---|---|
| SK-01 | 拆分 cp/A650Cp.cpp：hwInit/RingProgram/SubmitMeInit/SelfTest 留 cp/；ring 空间管理+fence 语义 → 新 cp/A650Ring；IB 提交+自检路径 → 新 cp/A650Submit（代码原样搬移、函数名不改） | — | 构建通过；host 测试全绿；真机 bring-up 日志（寄存器写序列）与拆分前逐行 diff 一致 |
| SK-02 | 拆分 service/A650Accelerator.cpp 按 9 类职责 → service/A650Publish（发布/连接管理/mailbox 页）+ service/A650UserClientCore（20 方法 dispatch）+ diag/A650Diag（取证/属性读计数）；内核自测 SelfTestSubmitPath 移 diag | — | 同上；真机插件连接 + 方法集 + 打点流与拆分前一致 |
| SK-03 | 新建 vm/ 模块壳（现 smmu/）：A650Vm 类接管 A650SmmuPageTable 的生命周期与调用（先做一层转发，内部实现零改动）；service 对页表的访问改经 A650Vm | — | 构建 + host 测试；真机 6 MiB BO 映射行为不变 |
| SK-04 | 删除已证实零调用方的死代码：DaguGpuStubs 两个空壳（保留 dagu_gmu_probe_run 的 cmd-db/SMMU dump，移 diag）、A650BootArgs.cpp 整个文件、A650GmuAdapter::LoadAndStartHfi/PowerGx/CleanRegion/ColdStart、A650KernelIo::descs_ 死成员、死窗口 Tcu/PdcSeq 映射（保留枚举防 ABI 断）、DaguTrace::Note | — | 全仓 grep 每个被删符号零调用方（含 tests）；`nm kernel.macho` 无残留；真机 bring-up 回归 |
| SK-05 | 修正头注释与实现矛盾（不触行为）：GpuDevice.h:27/29、A650Power.h:5-8、A650KernelIo.h:2、A650Irq.h:4-8（"没有 GIC"→"GIC API 已存在未接线"）、A650GmuAdapter.h:5-6、RSC 注释块（287-320）、SptpracEnable 论证、ARCHITECTURE.md:159、A650Smmu.cpp:138-144（"可缓存 VA 写"矛盾）、槽位注释"16 个"→96 | — | 每条修正与源码逐行对照复核；无任何 .cpp 行为行改动（diff 仅注释） |

### 4.2 phase=fill（按骨架填充实现）

| ID | 标题 | depends_on | verification |
|---|---|---|---|
| FL-01 | 修 GAP-01：BoMap 先校验 `HandleSlot(handle) < kMaxBo`（对齐 :121-122 防御写法）再走窗口校验；iova+bytes 用防回绕比较 | — | host 测试注入 handle=0x1_00000000/0xDEADBEEF/0xFFFFFFFF 全部拒绝不崩溃；真机插件连接回归 |
| FL-02 | 修 GAP-02：WaitFenceTimeout 改用 `absolutetime_to_nanoseconds`（与同包 A650Accelerator.cpp:22/368 一致）；timeout_ns=UINT64_MAX 钳制为上限而非回绕 | — | host 测试：0 超时单查、有限超时精确截止、UINT64_MAX 不立即返回；真机 WaitFence 不再异常 Timeout |
| FL-03 | 修 GAP-06：FENCE_RANGE 常量改 0x80A008A0（对齐 msm 宏与注释；kit 侧同改或注释说明为何不改） | — | 真机冷启动回归：fw_init=0x100、HFI 正常（改动有风险，单独一轮真机） |
| FL-04 | 修 GAP-13 前半：A650Regs.h 增 0x37/0x824/0x1f；三处清位改走 RBBM_INT_CLEAR_CMD(0x37)；HwInit 补 `RBBM_INTERFACE_HANG_INT_CNTL=(1<<30)|0x3ffff`（a650v2）；Configure 恢复 request_only 语义（probe 期不写/不读 GPU 寄存器） | — | 寄存器 dump（dagu-gpu-smr/smmuctx）确认 0x1f 写入；boot 日志无 probe 期 GPU 寄存器读 |
| FL-05 | 修 GAP-13 后半：`armcpu_spi_attach(332, false, isr, ...)` 接 GIC SPI 300；ISR=读 0x201→写 0x37 ack→分类→bit20 唤醒 fence 等待者/bit9 记账/bit23 关 mask；fence 等待改 assert_wait_timeout+thread_block（NativeUfs.cpp:1085-1090 同型）；重复中断计数>阈值自动关 mask | FL-04 | 真机：ISR 计数递增、无中断风暴（dmesg 无重复 irq 刷屏）、fence 等待睡眠化 |
| FL-06 | 修 GAP-07：per-client BO 归属表（移植 NativeAdrenoUserClient.cpp:35-61 的 entries_+index_ 模型）+ clientClose→releaseAll（先等提交静默再逐个 freeBo） | SK-02 | 真机：10 进程反复建设备不再 NoMemory；CLOSE 日志显示逐 BO 回收 |
| FL-07 | 修 GAP-08：mapping_leases 租约计数（BoCpuMap/BoCpuUnmap 记账）+ Free 在 leases 非零或 in-flight 时回 kIOReturnBusy + token 加代际或租约兜底 | FL-06 | host 测试：有租约时 Free→Busy；真机客户端重试路径可达 |
| FL-08 | 修 GAP-09：BO 分配改页段池（移植 NativeAdrenoMemory reservePool/poolTake/poolGive best-fit+合并，池外走散页 span）；删除 16 KiB AlignUp；Map 前重叠预检（移植 rangeAt 二分）；`(void)contiguous` 真正按页分配 | SK-03 | host 测试：池切分/合并/span 回退；真机 6 MiB 与 256 MiB 级 BO 不依赖物理连续；重叠 Map 返回错误 |
| FL-09 | 修 GAP-10：叶子属性矩阵（移植 aliasClass 16 类 + MAIR 扩展）+ 提交前后维护钩子（publishForDevice/acquireDeviceWrites/ReassertWriteCombined）+ 删除 clientMemoryForType 的 `|= kIOMapInhibitCache`（A650Accelerator.cpp:221）；OwnedCoherent 宣告与交付对齐（或降宣告） | FL-08, FL-05 | 真机：客户端 copyback 写 IB 提交正确执行（int-147 挂死形态不复现）；WC 审计日志 |
| FL-10 | 修 GAP-03：Submit 异步化（移植 submitFramed 立即返回 fence）+ Job 表（8 槽）+ ring 满/槽满回 kIOReturnBusy + hold/retire（BO 引用到 fence 完成才释放）+ 去掉 100ms 固定上限 | FL-05, FL-06, FL-07, SK-01 | 真机：Turnip Submit 出现且立即返回、Busy 重试路径被日志证实；fence 由中断唤醒 |
| FL-11 | 修 GAP-05：ring 空间双检查（移植 NativeAdrenoRing.cpp:314/318）+ WPTR 掉写重试（fenced-write ≤200 次，:104-130）+ 失败回滚/复位路径 | SK-01 | host 测试模拟掉写；真机长提交流无 ring 覆写 |
| FL-12 | 修 GAP-11/GAP-12：Map 前预算 L3 槽（两阶段）或失败反向清叶+TLBI；Unmap 改返回 Result 且 Free 失败不释放物理内存；删 root[0x1fe] 魔数写；空 L3/L2 回收（引用计数或动态池） | SK-03, FL-08 | host 测试：槽耗尽时 Map 干净失败无残留；真机长跑 Map/Unmap 循环槽位复用 |
| FL-13 | 修 GAP-19：fence seq 校验（0 拒绝、>last 拒绝、wrap delta int32 语义）+ 删除提交前 `mp[1]=0` 清零（改纯单调）+ 64 位 seq 不截断 | FL-10 | host 测试：回绕模拟、未提交 fence 拒绝；真机 WaitFence 语义与参考一致 |
| FL-14 | 修 GAP-04：移植 setHwcg（SP 时钟切换 + 49 项表 + RBBM_CLOCK_CNTL=0x8aa8aa82），置于 GX 上电后、CP/SQE 启动前 | — | 真机：计算 shader 写字 + 三角形出像素（参考 GpuProbe.cpp:610-612 的零产出判据反转） |
| FL-15 | 修 GAP-20：hwInit 补 UCHE_WRITE_RANGE_MAX/TRAP_BASE/WRITE_THRU_BASE（LO→HI 序）+ UCHE 0xE00 块转储 | FL-14 | 真机寄存器读回确认；OOB 访问产生 trap 而非静默 |
| FL-16 | 修 GAP-17：DeviceInfo 五字段改同 SoC 实测值（gmem_bytes=0x120000、ubwc_swizzle=6、macrotile_mode=1、uche_trap_base、chip_id 低字节）；每个值先对照 freedreno_devices.py a6xx_gen3 行 | — | 真机：Turnip GMEM 路径 tile 预算正确；UBWC 渲染无颜色错乱 |
| FL-17 | 修 GAP-15：DCVS 换频通道（接线 kit A650GmuSetFreq——vote-only，不碰 OOB）+ SetPriority→PowerGx 接线 + perf 索引语义先定（见矛盾 6） | — | 真机：SetPriority 后 HFI 换频 ack、GMU 状态寄存器频率变化 |
| FL-18 | 修 GAP-14：DDR 投票（AP 侧移植 rpmhVoteDdr：apps RSC TCS0 MC0/SH0/ACV，或 GMU bw 表二级；boot-arg 门控默认开，与参考一致） | — | 真机：帧率/scanout 时间对照参考实测（38→44fps 量级） |
| FL-19 | 修 GAP-22：每客户端 VM（多页表根 + ASID 分配 + 运行时 SMR/S2CR 重定向 + 每客户端 VA 窗口）+ 多连接槽（移植 mount/setScope/4 槽模型）+ 放宽单客户端门（GAP-18） | FL-06, FL-08, FL-12, SK-03 | 真机：两个渲染进程并发 open/BoMap/Submit 互不干扰（壁纸+主进程场景） |
| FL-20 | 修 GAP-23：mailbox 轮询线程（移植 nativeAdrenoMailboxPoller：seq/status/方法协议 + owner 绑定 + dmb） | SK-02 | 真机：非白名单进程回退 mailbox 后响应 seq 正常（3s 超时不再发生） |
| FL-21 | 修 GAP-24：0x4148 handoff 连接 + 0x7000-0x7003 转发 + 0x5343 scanout 内存（与 GopFramebuffer 对接） | — | 真机：显示链经 GPU 呈现（GOP 握手调用链） |
| FL-22 | 修 GAP-25：Status 计数器接 IRQ（faults/suspends 单调计数；无挂接时返回 Unsupported） | FL-05 | 真机：GetStatus 返回真实值；客户端 status 页更新 |
| FL-23 | 修 GAP-26/27/28：SID4 路由 + USFCFG + route_count 溢出报错 + SMR/S2CR 写序；ID2 位段修正 + TTBR1 修正 + CB 回读校验（移植 ArmSmmu4KValidateContextReadback）；全路径 TLBSTATUS/sTLBGSTATUS 轮询预算 | SK-03 | host/真机：SMR/S2CR/CB 读回与 kit 期望逐字段一致；TLB sync 状态落 0 |
| FL-24 | 修 GAP-29：cmd-db 运行时读取（移植 commandDb：magic/version 校验 + 8 名按名查找，含 gmxc）替换编译期快照；导出 digest 计数器 | — | 真机：dump 值与快照一致（当前固件）；magic 校验生效 |
| FL-25 | 修 GAP-30：导出计数器骨架（dagu_gpu_step/dagu_gpu_rows/dagu_io_stats/dagu_hang_state/dagu_busy_ticks）+ 独立 regDump（10 块表）+ hangRows + 2s heartbeat 线程 | — | 真机挂死演练：debugger/kprintf 能读最后 step 与 rows |
| FL-26 | 修 GAP-31：断点链——Report 不再被 diag 门控吞（bp_tag 独立生效）、4 处不可达 Report 移入路径、断点日志带 tag | — | 真机 `dagu-gpu-bp=<tag>` 单独设置可断点 |
| FL-27 | 修 GAP-32：Read/Write 越界返回错误码并打日志（0 不再伪装成功）；window 枚举校验 | — | host 测试越界注入；生产路径错误可观测 |
| FL-28 | 修 GAP-33：CxOff/GxOff 硬件序列（对照 gmu_disable_clks/gdsc）+ OobSet(false) 写 HOST2GMU_INTR_SET BIT31 + GpuDevice::Stop 接线（下电+unpublish+先 Release irq） | FL-17 | 真机：重启循环/卸载不残留电源状态 |
| FL-29 | 修 GAP-34：消除双 SMMU Start（StartEngine 复用已启动状态或改幂等）；StartEngine 错误传播；bring-up 移独立内核线程（参考 5s 延迟模式）；dagu_gpu_bring_up 失败可见（属性/日志） | — | 真机：日志顺序确认单次 SMMU reset；人为失败注入可观测 |
| FL-30 | 修 GAP-35：IB 字节上限校验（≤0xFFFFF*4） | — | host 测试：>4MiB IB 拒绝 |
| FL-31 | 修 GAP-36：超时诊断补 SQE_STAT_ADDR/DATA、CP_PROTECT_STATUS、RBBM_STATUS1-3、IB1/IB2_BASE/REM + RBBM_INT_0_STATUS 清理 | FL-05 | 真机挂死演练：能定位故障 opcode 与 IB 位置 |
| FL-32 | 修 GAP-37：FW_INIT 超时读 DTCM breadcrumb 0x3FDC + 失败快照（ITCM/DTCM/寄存器）+ 5 个版本字（决定 DCVS v1/v2） | — | 注入 GMU 启动失败观察诊断输出 |
| FL-33 | 修 GAP-38：沙箱两道门自查记录（mac_iokit_check_open + resolver 裁决日志）+ 白名单属性收敛（减少可写提权面） | SK-02 | dmesg 出现 deny 裁决记录 |
| FL-34 | 修 P3 批（GAP-39/40/41/42）：死代码与注释清理（SK-04 收尾）、GMU 掩码位对齐、Poll 挂钟上限、Timestamp 重试、BoCpuUnmap/SetPriority/GetMetadata 校验、perf_index 板级赋值 + ValidateFirmware 接线 | — | 各条按对应模块报告的修复方向验收 |
| FL-35 | 修 GAP-43：BoImport(16) 全链路（移植 importTask：withAddressRange+kIOMemoryPersistent 双路径 pin、RO 回退、逐页 PA 校验+阶段号诊断、prepare/complete+quarantine）+ 宣告 kParamsHostImport | FL-08 | host/真机：IOSurface 导入映射成功、失败可定位具体页/PA、RO 导入路径正常 |

### 4.3 phase=verify（真机验证，每轮 boot 一次）

| ID | 标题 | depends_on | verification（判据） |
|---|---|---|---|
| VF-01 | 冷启动全链回归 | SK-01..05 后每批 | fw_init=0x100 → GX → CP 自检 0x5AFE1234 → fence → 发布 → 插件连接（与基线日志逐行对比） |
| VF-02 | Turnip 首次 Submit | FL-01/02/06/07/09/10/13 | 方法集出现 Submit/WaitFence；`ring submit N dwords: consumed`；fence 由中断唤醒；**阻塞②解除** |
| VF-03 | shader 产出 | FL-14 | 计算 shader 写非零字 + 三角形出像素 + UI 帧非零（参考 setHwcg 判据） |
| VF-04 | UBWC/GMEM 渲染正确 | FL-15/16 | 颜色无错乱、tile 预算正确、无 CP_OPCODE_ERROR |
| VF-05 | 多进程并发渲染 | FL-19 | backboardd+iconservicesagent 并发 open 全部成功；壁纸/小组件不黑屏（int-196 症状不出现） |
| VF-06 | 中断风暴检测 | FL-04/05 | dmesg 无重复 irq 刷屏；重复计数关 mask 机制可触发；fence 睡眠等待生效 |
| VF-07 | 长跑泄漏测试 | FL-06/08/12 | 数小时建设备/销毁循环：BO 槽不耗尽、无 NoMemory、L3 槽回收、pool stats 健康 |
| VF-08 | DCVS/掉电循环 | FL-17/18/28 | SetPriority 换频生效；重启/卸载循环电源干净（对照 GX_GDSCR/CX 状态） |
| VF-09 | BoImport/IOSurface 零拷贝 | FL-08, FL-35（宣告 HostImport 后） | IOSurface 导入映射成功、逐页 PA 诊断可用 |
| VF-10 | mailbox 兜底通道 | FL-20 | 非白名单进程回退 mailbox 正常响应（3s 超时不再发生） |

---

## 5. 系统集成地图（方向③：missing_nodes 去重后按依赖排序）

合并 10 份报告的 missing_nodes（去重后 18 个节点），依赖序 = 数字小者先建：

1. **GIC SPI 中断接线 + 0x37 ack + fence 睡眠等待**（irq；GAP-13）——所有异步化/挂死检测/睡眠等待的前提。前置：FL-04。
2. **提交链生命周期锁 + 在飞 job 计数（hold/retire）**（cp/service；GAP-05/08/19）——异步提交前置。依赖 1。
3. **per-client BO 归属表 + 关闭回收**（memory/service；GAP-07）——当前阻塞①。独立，建议与 2 并行。
4. **页段池分配器 + BoImport/HostImport 全链路**（memory；GAP-09/43）——零拷贝与碎片化解除。独立于 1-3。
5. **每客户端 VM/页表/ASID 分配 + 多连接槽 + 运行时 SMR 重定向**（smmu/service；GAP-22/18）——依赖 3、4；是"单客户端"与"跨进程 PTE 覆写"两个根因的公共解。
6. **属性矩阵叶子 + 提交前后缓存维护钩子**（smmu；GAP-10）——依赖 4、1。
7. **异步提交队列 + ring 空间/Busy 语义 + 共享状态页（方法 21/'STAT'）**（cp/service；GAP-03）——依赖 2、3、1。
8. **fault/suspend 计数 + hangcheck + quarantine 状态机**（smmu/irq/service；GAP-25/36）——依赖 1、2。
9. **mailbox 轮询线程**（service；GAP-23）——沙箱兜底。独立。
10. **scanout handoff 0x4148/0x5343**（service/display；GAP-24）——显示链。独立。
11. **DCVS 换频 + DDR 带宽投票**（power/gmu；GAP-14/15）——依赖 HFI 已就绪（已具备）。独立。
12. **slumber/掉电路径**（power/gmu；GAP-33）——依赖 11。
13. **导出计数器 + regDump/hangRows/heartbeat**（diag；GAP-30）——贯穿全程，建议最早就位（骨架期可做）。
14. **cmd-db 运行时读取 + digest**（platform；GAP-29）——独立。
15. **GMU 固件块表一致性校验 + 版本字 + breadcrumb**（gmu；GAP-21/37）——独立。
16. **SubmitManifest(19)/GetSurfaceGen(20) + StatusPage**（service；能力补齐）——依赖 7。
17. **沙箱裁决自查记录 + per-client grant**（service；GAP-38）——独立。
18. **ZAP/PAS13 安全模式**（board）——⏭ 维持跳过（XNU 无 SCM/PIL，ARCHITECTURE.md:107-108），仅当有安全需求时重开。

---

## 6. 矛盾与未确认

### 6.1 模块报告之间的不一致结论（已裁决）

| # | 冲突 | 双方依据 | 裁决 |
|---|---|---|---|
| C1 | GPU 叶子缓存属性：metal-contract 称叶子实为 **WBWA-IS 可缓存**（引 VtcrFromId2 默认 SH0=IS/ORGN=WBWA/IRGN=WBWA，A650Smmu.cpp:68-70），并据此推出 int-147 同构挂死 | smmu-vm + memory-bo 称叶子为 **Non-Cacheable**（生效 TCR 是硬编码 0x80802020，IRGN0/ORGN0=00 → MAIR0=0xFF44 Attr0=0x44=NC；VtcrFromId2 返回值只当非零门、被丢弃，smmu-vm E27/E28） | **以 smmu-vm 为准**（VtcrFromId2 结果确实未生效）。但 metal-contract 的**风险结论仍然成立**：机制改为"客户端 copyback 脏行 + 无 clean 钩子 → CP 读旧 IB"，int-147 同构挂死照旧成立；GAP-10 按此机制登记 |
| C2 | 并发严重度：cp-ring P0（"外部方法多线程可重入→ring 撕裂"）vs irq-timer（XNU IOUserClient 默认每客户端写锁串行化同客户端 externalMethod，IOUserClient.cpp:6426-6430，defaultLocking 位域默认 1） | 各自证据 | 同客户端多线程竞态**被内核串行化，P0 不成立**；但 service-abi 证实任意非 0x4147 type 都被授予完整客户端 → 跨客户端竞态仍无锁成立；且未来 mailbox poller/异步化后写锁覆盖不了内部线程 → **综合定 P1（GAP-05/GAP-12）** |
| C3 | WaitFenceTimeout 严重度：cp-ring P0 vs service-abi P1；timebase 表述 cp-ring"125/3 ns/tick"与 service-abi"24 MHz→41.67µs/单位"数值一致（41.67ns/tick），但本仓 A650GmuAdapter.cpp:50-52 注释自称 timebase 1:1（与两者矛盾） | 各单位证据 | 单位错误是 code_fact 无需 timebase；UINT64_MAX 回绕行为与 timebase 无关 → **定 P0（GAP-02）**；timebase 实际值列为 open question（修复统一用 absolutetime_to_nanoseconds 后与 timebase 解耦） |
| C4 | "客户端从不调 BoFree"（共享上下文/memory-bo 语境）vs service-abi（tu_knl_darwin.cc:751 有 BoFree 调用，但 BO 进 retire 缓存大幅延迟） | 各自证据 | **口径修正**：会调但被缓存延迟；"128 槽耗尽"的后果判断不变（GAP-07 照登） |
| C5 | Map 失败不回滚：smmu-vm P0 vs memory-bo P2 | 同缺陷不同定级 | 需"槽耗尽+Free 组合"触发、非无条件崩溃 → **定 P1（GAP-11）** |
| C6 | perf 索引语义：kit 表 A650Gmu.c:379 idx7=670 MHz（顶档，与 Linux freq=num-pwrlevel-1 一致）vs 参考 GpuProbe.cpp:448 注释称 perf=1 才是顶档 | 两处原文矛盾未解 | **open question**；GAP-15 动工前必须先定（影响 DCVS 档位方向） |
| C7 | ME_INIT 8 词/0x2F（我方=参考/上游）vs kgsl 树 11 词含 bit8 spinlock reglist | cp-ring §1 | 真机验证 8 词有效 → 登记为"与 msm 基准树的已知差异"，不判错；kgsl 树 11 词版留档 |
| C8 | SMMU "先 SMR 后 S2CR"（我方）vs msm "先 S2CR 后 SMR"（arm-smmu.c:2885-2890） | smmu-vm §3.4 | 当前因预清 FAULT+无流量窗口安全；运行时重定向（GAP-22）时改为 msm 序——并入 GAP-26 |
| C9 | irq-timer 称 Configure 在上电前写/读 GPU 寄存器，与 GpuDevice.cpp:29-30 自注"时钟未开读寄存器挂总线"矛盾 | irq-timer §6-10 | 真机日志显示该步 Ok 未挂 → open question（CX 域寄存器上电前可读性未定性）；FL-04 恢复 request_only 语义后自然消除 |

### 6.2 本分析最可能出错的 5 处（各配证伪方法）

1. **综合严重度与依赖排序**（43 条 GAP 的 P0/P1 边界与 blocked_by 图）。证伪：对每个 P0 写 host 测试构造触发条件（GAP-01 注入恶意句柄、GAP-02 UINT64_MAX、GAP-03 100ms 大 IB）；P1 按"修复后真机回归是否消除症状"复核；任一 P0 无法构造触发即降级。
2. **叶子缓存属性裁决（NC）**。证伪：真机读回 CB0 TCR(0x8030)==0x80802020 且 MAIR0(0x8038)==0xFF44；或做"CPU 可缓存写→GPU 读"实验，若 GPU 读到旧值则证 NC 成立、若读到新值说明另有 flush 路径。
3. **DeviceInfo 五字段的正确值**（尤其 gmem_bytes=0x120000、swizzle=6、macrotile=1 全来自参考单点实测）。证伪：对 `freedreno_devices.py` a6xx_gen3 行与 `a6xx.xml` 独立核对；真机用候选值各跑一轮 GMEM 渲染比对颜色/性能。
4. **"从未 Submit"主因排序 C1≈C2**（缓存模式改写 vs arena 耗尽）。证伪：真机上**只修 C2（FL-06 回收）单独回归**观察方法集是否出现 Submit；未出现再修 C1（FL-09 删 `|=`）；顺序颠倒即排序错。
5. **skeleton 阶段"纯结构"判定**（尤其 SK-04 死代码删除是否真零调用方）。证伪：`grep -rn` 全仓 + tests + 构建脚本引用 + `nm kernel.macho` 三关核对；若删除后真机日志有任何差异行，则该删除被错误归类，回滚并移入 fill。

### 6.3 open questions（动工前需定）

1. perf 索引语义（C6）——阻塞 GAP-15。
2. 本 BSP mach timebase（1:1 vs 125/3）——不影响 GAP-02 修法，只影响文档表述。
3. CX 域寄存器上电前可读性（C9）。
4. 客户端 WC 映射 flags 的覆盖语义（调用方 flags vs 驱动返回值，MC C1 两种解读）——决定 C1 候选是否成立。
5. gmem_bytes/ubwc_swizzle/macrotile_mode 的权威值（证伪方法 3）。
6. GMU2HOST_INTR_MASK 位表以 a6xx_gmu.xml 为准（bit23 vs BIT1|2|15）。
7. 隧道 probe 恒 Success 与未来方法 21（StatusPage）的 selector 探测是否冲突（ARCHITECTURE.md §5.2 的"无条件成功方法被选为隧道"教训）。

---

## 附录 A：合并对照表（原始 issue → GAP）

| GAP | 原始 issue 来源 |
|---|---|
| GAP-01 | MEM-BO-01、service-abi #1、MC-1 |
| GAP-02 | cp-ring #1、service-abi #7、irq-timer 做错了 #7 |
| GAP-03 | cp-ring #3、service-abi #2、MC-7 |
| GAP-04 | power-clock #2、core-bringup §2/6.8 |
| GAP-05 | cp-ring #2/#4/#6、smmu-vm P0-1（锁）、service-abi #4、MC-6 |
| GAP-06 | power-clock #1、gmu-hfi P1-2 |
| GAP-07 | MEM-BO-02、service-abi #6、MC-9 |
| GAP-08 | MEM-BO-03、service-abi #3、MC-5 |
| GAP-09 | MEM-BO-04、MEM-BO-08（align 固定 16 KiB 部分）、MC-2、MC-3、smmu-vm（重叠预检） |
| GAP-10 | MEM-BO-06、service-abi #8、MC-4 |
| GAP-11 | smmu-vm P0-2、P1-3、MEM-BO-05 |
| GAP-12 | smmu-vm P0-1（页表）、P1-4、P1-5 |
| GAP-13 | irq-timer（合并全部核心项） |
| GAP-14 | power-clock #3、core-bringup §2 |
| GAP-15 | power-clock #4、gmu-hfi P2-3 |
| GAP-16 | gmu-hfi P1-1、power-clock #7 |
| GAP-17 | MC-17 |
| GAP-18 | service-abi #5、metal-contract |
| GAP-19 | cp-ring #5、irq-timer 做错了 #8/#10、service-abi 6.6 附项 |
| GAP-20 | platform-io #2、MC-17（uche 行） |
| GAP-21 | gmu-hfi P2-2 |
| GAP-22 | smmu-vm missing#1、service-abi missing#2、MC missing#5 |
| GAP-23 | service-abi #8、MC missing#6 |
| GAP-24 | metal-contract §4 |
| GAP-25 | MC-15/H5、service-abi #6 |
| GAP-26 | smmu-vm P2-6 |
| GAP-27 | smmu-vm P2-7 |
| GAP-28 | smmu-vm P2-8 |
| GAP-29 | platform-io #3、gmu-hfi 方式不同 #6 |
| GAP-30 | platform-io #1 |
| GAP-31 | platform-io #4、core-bringup B1 |
| GAP-32 | platform-io #5/#6 |
| GAP-33 | power-clock #5/#6、gmu-hfi P3-1、core-bringup §4 |
| GAP-34 | core-bringup R1/H1/H2/H3/B3 |
| GAP-35 | cp-ring #7 |
| GAP-36 | cp-ring #8、irq-timer（hang 部分） |
| GAP-37 | gmu-hfi P2-1、missing#2 |
| GAP-38 | service-abi 4.2 |
| GAP-39 | core-bringup B5/B6、power-clock 死代码、gmu-hfi P3-3、platform-io #7 |
| GAP-40 | gmu-hfi P3-2/P3-4、方式不同 #2/#3/#5 |
| GAP-41 | cp-ring #8 杂项、MC-10/MC-11、service-abi 6.9 |
| GAP-42 | core-bringup R3、power-clock #4 附项 |
| GAP-43 | MEM-BO-07、service-abi missing#9、MC missing#1 |

## 附录 B：证据与置信度说明

- 所有 file:line 均来自 10 份模块报告（各 agent 亲自 read/grep 核实）；本综合报告不新增未经核实的 file:line。
- 本报告新增的裁决（合并、定级、矛盾裁决）标注了推理链；其中"最可能出错"清单见 §6.2。
- 未确认项统一写入 §6.3，禁止在行动项里把"未确认"当事实执行。
- 移植自 tb371fc（MIT）的代码必须保留 license 头与 adapted-from 标注；SK 阶段不引入任何移植代码，FL 阶段引入的移植代码走 §1.1 的映射表。
