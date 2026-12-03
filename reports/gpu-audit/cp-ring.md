# cp-ring 模块审计报告（A650Cp / 提交链）

> 审计对象：`package/Gpu/cp/A650Cp.cpp`（666 行）+ `A650Cp.h`（75 行）+ 消费方 `service/A650Accelerator.cpp`（提交链）
> 参考实现：`refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/{NativeAdrenoRing,NativeAdrenoSubmit,NativeAdrenoCpInit,NativeAdrenoTimer}.cpp`
> msm 流程基准：`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/`（kgsl 树）
> 消费方契约：`UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc`
> 结论标注：`code_fact`＝亲读到的源码事实；`inference`＝由源码事实推出的判断。所有行号均为本人亲自读取。

---

## 1. 结论摘要

### top_issues（按严重度，最多 8 条）

| # | 级别 | 结论 | 首证 |
|---|---|---|---|
| 1 | P0 | `WaitFenceTimeout` 把 `mach_absolute_time()/1000` 当纳秒用（错误单位换算），且 `UINT64_MAX` 使 deadline 加法回绕 → 立即超时。Turnip 以真实纳秒传 timeout 并用 `UINT64_MAX` 表示"无限等待"，结果要么超时被放大 ~41667×，要么陷入 IOKit 死循环风暴 | A650Cp.cpp:553-560；tu_knl_darwin.cc:486-487,1379 |
| 2 | P0 | 整个提交链无任何锁：`wptr_`/`gFenceSeq` 非原子读写、`SubmitIbs` 先清 `memptrs.fence=0` 再提交，IOKit 外部方法多线程可重入 → ring 撕裂、seq 撞号、fence 假完成/假超时 | A650Cp.cpp:413-416,628；A650Accelerator.cpp:58,524（全链无 mutex，grep 证实） |
| 3 | P1 | `Submit` 同步阻塞等 fence，与 Turnip 异步契约冲突：Turnip 期望 Submit 立即返回 fence、资源满返回 `kIOReturnBusy`（其重试路径 `for(;;)` 只认 Busy）；我们阻塞在外部方法里直到 GPU 执行完，且从不返回 Busy | A650Cp.cpp:638-641；tu_knl_darwin.cc:2216-2237 |
| 4 | P1 | `RingSubmit` 无 rptr 空间检查（无背压），失败后 wptr 已推进、无任何恢复/复位路径：CP 一旦卡死，后续提交绕圈覆盖未消费数据，`ready_` 永真、永久 Timeout | A650Cp.cpp:411-416；参考 NativeAdrenoRing.cpp:314,318 |
| 5 | P1 | fence 无"已提交"上限校验、无 wrap 的 delta 语义、ABI 64 位 fence 被截断为 32 位：任意未提交 fence 立即"满足"（自检遗留 0xF00D0001 后更明显），2^32 回绕后 `>=` 假完成 | A650Cp.cpp:535,501；A650Accelerator.cpp:499,536；参考 NativeAdrenoRing.cpp:351,357 |
| 6 | P1 | 写 `CP_RB_WPTR` 无 GMU fenced-write 掉写重试：参考实现在同 SoC 上实测 5361/5397 次掉写并重试 ≤200 次；我们单次裸写 | A650Cp.cpp:416；参考 NativeAdrenoRing.cpp:104-130 |
| 7 | P2 | IB 长度无 20-bit 上限校验（≤0xFFFFF dwords = 4 MiB-4B）：6 MiB BO 整体提交时 IB_SIZE 溢出被 CP 截断 → 静默执行半截/opcode error；参考显式拒绝 | A650Cp.cpp:610；参考 NativeAdrenoSubmit.cpp:155 |
| 8 | P2 | CP hang 检测状态位不全：只读 cp_int/cp_hw_fault/rbbm_int/rbbm_status 且不解码；缺 CP_SQE_STAT_DATA（故障 opcode）、CP_PROTECT_STATUS、RBBM_STATUS1-3、CP_IB1/IB2_BASE/REM、RBBM_HANG_DETECT 位；且不清 RBBM_INT_0_STATUS | A650Cp.cpp:448-455,471；kgsl adreno_a6xx.c:1178-1183；a6xx_reg.h:37-43,27 |

### 与共享上下文"已确证事实"的冲突检查

**无冲突**。亲读源码与 gpu-audit-context.md §5/§6 全部一致（CP 消费 ring、CP_MEM_WRITE 自检、轮询中断、Submit 同步、单 arena 等均得到源码印证）。
一处**口径补充**（非冲突）：A650Cp.cpp:54-58 注释称 ME_INIT mask 取"上游 a6xx_gpu.c:254-278"的 8 词版 0x2F；而本审计指定的 msm 流程基准（Xiaomi kgsl 树）实际发 11 词版且含 bit8 `REGISTER_INIT_LIST_WITH_SPINLOCK`（adreno_a6xx.c:690-697,762-769）。我方与参考实现（NativeAdrenoCpInit.cpp:52-58）一致、与 kgsl 树不同，且真机自检通过（context §5），故按"我们做了但方式不同"分类，不判错。

---

## 2. ring 初始化对照（CP_RB_CNTL/BUFSZ/BLKSZ/RPTR_ADDR/WPTR/SQE）

| 项 | 我方（A650Cp.cpp） | kgsl（adreno_a6xx.c） | 参考（NativeAdrenoRing.cpp） | 判定 |
|---|---|---|---|---|
| ring 尺寸/BUFSZ/BLKSZ | kRingBytes=0x8000（32K，A650Layout.h:36）；CNTL=0x20C（:65,242）＝BUFSZ=12（log2(4096 四字)）+BLKSZ=2 | KGSL_RB_SIZE=32K（adreno_ringbuffer.h:17）；`A6XX_CP_RB_CNTL_DEFAULT = (ilog2(4)<<8)\|ilog2(KGSL_RB_DWORDS>>1)` = 0x20C（adreno_a6xx.h:155-156）；无 APRIV 才 OR bit27（adreno_a6xx.c:2418-2419） | ilog2(ring_bytes/8)\|ilog2(32/8)<<8（NativeAdrenoRing.cpp:302）；gen6 额外 OR NO_UPDATE bit27（:303） | **三方一致**（0x20C；参考 gen6 加 NO_UPDATE，我方与 kgsl 依据 APRIV 特性不加——真机已验证 rptr shadow 工作，code_fact:0x20C 在 :65 注释自证 vendor 内核同值） |
| 编程顺序 | BASE(:240)→BASE_HI(:241)→CNTL(:242)→RPTR_ADDR(:243-244)→WPTR=0(:245) | RPTR_ADDR(:868-869)→CNTL(:877-879)→BASE(:881-883)→APRIV(:884-885) | BASE→BASE+1→CNTL→RPTR_ADDR→WPTR→CP_SCRATCH（writes[] :280-281,306-310） | **我们做了但方式不同**：CNTL/BASE 顺序与 kgsl 相反、与工作参考一致（code_fact 双方行号）；真机自检通过，未观察到功能影响 |
| RPTR_ADDR | = kMemptrsIova 基址（:243） | SCRATCH_RPTR_GPU_ADDR（:867,868-869） | = fence_iova 基址（:305-306） | 一致 |
| memptrs 布局 | +0 rptr shadow、+4 fence、+8/+12 清零（:249-257 区域，mp[0..3]=0） | kgsl 用 device->memstore/scratch 两套 | 参考注释"msm_rbmemptrs.fence=+4"（NativeAdrenoRing.cpp:239-240）；bv_fence=+12（:63） | 一致（上游 msm_rbmemptrs 布局） |
| SQE 基址/启动 | SQE_INSTR_BASE lo/hi(:391-392)→SQE_CNTL=1(:394) | 同样顺序（:888-895） | CpInit 先写 base 再提交（NativeAdrenoCpInit.cpp:48-52） | 一致 |
| HwInit 值 | MEM_POOL=128(:223)、ROQ2=0x02000140/ROQ1=0x8040362C(:225-226)、AHB_CNTL=1(:227)、APRIV=0x6E(:228) | a650 家族 ROQ 同值（:470-472）、MEM_POOL=128（:483-489）、AHB=1（:490-491）、APRIV_DEFAULT=0x6E（:850-855） | — | **一致**（kgsl a6xx_start 逐位吻合） |
| a6xx_start 其余配置（UCHE/VBIF/NC_MODE/PERFCTR/PC_DBG_ECO） | 无（本模块只有 :220-229 七写） | adreno_a6xx.c:425-505 | 参考 bring-up GpuProbe 承担 | **他们有我们没有**（跨模块缺口，非 cp 本文件错；见 missing_nodes） |

## 3. CP_ME_INIT / CP_INDIRECT_BUFFER 语义

| 项 | 我方 | 参考 | kgsl | 判定 |
|---|---|---|---|---|
| ME_INIT 编码 | type7(0x48, 8 词)：mask=0x2F、3 硬件上下文、0x20000000、4×0（:277-283） | a6xx 分支同值（NativeAdrenoCpInit.cpp:52-58） | 11 词 + CP_INIT_MASK 含 bit8 spinlock reglist（adreno_a6xx.c:690-697,762-769） | **一致于参考/上游；异于 kgsl 树**（真机验证 8 词版有效，context §5） |
| PM4 type7 头 | 自实现偶校验（:105-121，注释以 0x70C80008 反推验证） | AdrenoPM4Type7 库函数 | cp_type7_packet | 一致（此前"CP 不消费 ring"事故即头部错编码，:105-117 注释为修复记录） |
| IB 包 | type7(0x3F,3)：[lo,hi,len/4]（:615-618） | 同（NativeAdrenoSubmit.cpp:163-172，注释列 0x3F/3 词依据） | 同（CP_INDIRECT_BUFFER 语义） | 一致 |
| IB 上限（个数） | count ≤ abi::kMaxBuffers=128（:597；A650Abi.h:24）；Turnip 侧也按 128 拆分（tu_knl_darwin.cc:2279,2294） | SubmitMaxBuffers=128（NativeAdrenoSubmit.h:8） | — | 一致 |
| IB 上限（字节） | **无**（只查非零+4 对齐 :610） | **有**：`buffer.bytes>SubmitMaxIbBytes(=0xfffffu*4u)` 拒绝（NativeAdrenoSubmit.cpp:155） | — | **我们做错了**：IB_SIZE 只有 20 bit，>4 MiB 截断执行（code_fact: :610 缺校验；参考 :155 有校验） |
| 提交 prologue | WAIT_FOR_ME(0x13,0) + 3×EVENT_WRITE(UCHE 0x31/CCU-D 0x18/CCU-C 0x19)（:602-609） | gen6 prologue＝3 个 EVENT_WRITE（NativeAdrenoRing.cpp:183-187）；无 WAIT_FOR_ME | kgsl 非 legacy 版 WAIT_FOR_ME=type7(0x13,0)（adreno_pm4types.h:348-349），在切页表/发 IB 前使用（adreno_iommu.c:80,135,162…） | **我们做了但方式不同（多加了 WAIT_FOR_ME）**：语义与 kgsl 切上下文处一致，无害；参考每提交不带 |
| fence 包 | EVENT_WRITE(4)：CACHE_FLUSH_TS(0x04)\|IRQ → memptrs+4，值=seq（:621-625；:513-517 同） | a6xx 版同：CP_SCRATCH(2) 写 seq + EVENT_WRITE CACHE_FLUSH_TS\|IRQ → fence+4（NativeAdrenoRing.cpp:229-244） | kgsl a6xx_submit 末尾 CP_SCRATCH+事件（语义同） | **他们有我们没有**：参考多一步 `CP_SCRATCH(2)=seqno`（TYPE4 写 0x885），kgsl 也在 scratch 里留 seq——诊断/挂起取证用；功能不受影响 |
| 提交前 cache 排空 | 内核构建 `dsb sy`（:636）；ring 更新前 IB 已排空（:629-636 注释引同型机"CP stopped at the end of the first IB"教训） | 同：`dsb sy` 在维护前（NativeAdrenoSubmit.cpp:198）；另有 WC 审计/reassert（:186-212） | — | 一致（WC 审计是参考的额外保险，我们没有） |

## 4. fence / waiter 语义（同步 vs 异步、回绕、清零窗口、单位 bug）

**参考实现的 fence/waiter 做法**（code_fact）：
- Submit **异步**：`submitFramed` 立即返回 fence（NativeAdrenoSubmit.cpp:271 `status=ring_->submitFramed(...)` → `*fence=value` :276-280），Job 表记录 queue/fence/handles（:246-276），BO 引用 hold 到 fence 完成才 retire（release(), :118-130）；`retireCompleted()` 在下一次提交时清扫（:220）。
- Wait 校验：`if(!fence || fence>seqno_) return Argument`（NativeAdrenoRing.cpp:351,369）；观测到 `value>seqno_` 判 poison（:357,375）；完成比较 `value>=fence`（:358,375）。
- wrap 处理：waitAll/waitRange 取"最老 fence"用差值 `job.fence-oldest->fence>0x80000000u`（NativeAdrenoSubmit.cpp:397,409）；Turnip 侧共享页用 `(int32_t)(s.submitted-fence)>=0`（tu_knl_darwin.cc:475-477）。
- 资源反馈：job 槽满（SubmitMaxJobs=8）返回 `kIOReturnBusy`，Turnip 收到 Busy 后等最老 fence 再重试（tu_knl_darwin.cc:2216-2237 `for(;;)` 只处理 `kr==KERN_SUCCESS` 与 `kIOReturnBusy`）。
- 睡眠契约：Turnip 注释"kernel sleeps between fence interrupts until the fence or the timeout"（tu_knl_darwin.cc:458-459）。

**我方做法与问题**：

1. **同步阻塞**（code_fact）：`kMethodSubmit → SubmitIbs → RingSubmit（等消费）→ WaitFence(seq)`，外部方法直到 fence 落地才返回（A650Accelerator.cpp:526；A650Cp.cpp:638-641）。`in->wait_fence` 也在提交前同步等（A650Accelerator.cpp:498-500）。Turnip 期望异步（darwin_queue_submit 发完即走、signals 挂 fence，tu_knl_darwin.cc:2244-2340 区域），且其 Busy 重试路径永不触发 → GPU 执行时间全部计入 CPU 提交线程，无流水重叠（inference：性能悬崖；功能上因单 ring 串行尚正确）。
2. **时间单位错误**（code_fact + inference）：A650Cp.cpp:553-560 用 `mach_absolute_time()/1000u` 当"纳秒"。mach 时钟以 tick 计，除以 1000 仅在 timebase=1ns/tick 时成立；Apple ARM64 标准 timebase 为 125/3 ns/tick（inference，未在本树内核实 timebase，但同一代码库 A650Accelerator.cpp:22,368 用 `absolutetime_to_nanoseconds` 正确换算，证明 /1000 是孤立错误写法）。后果：请求 100ms（Turnip 每 slice=100ms，tu_knl_darwin.cc:460-461）实际等 ~41667×≈69 分钟；且 `timeout_ns=UINT64_MAX` 时 `deadline=(m/1000)+UINT64_MAX` 回绕为 `start-1` → 第一次检查即超时 → Turnip 对 UINT64_MAX（vkQueueWaitIdle，:1379；Busy 重试 :2237）无限循环发 IOKit 调用（每次立即 kIOReturnTimeout 重进），配合 run() 每方法双日志（A650Accelerator.cpp:345,350-352）形成日志风暴+CPU 空转（inference）。
3. **fence 校验缺失**（code_fact）：`WaitFence` 仅 `mp[1]>=seq`（A650Cp.cpp:535,550,556,564），无"seq≤最后已提交"校验、无"值越界→poison"检测（对照参考 :351,357,369,375）。后果：对从未提交的 fence 调用 `kMethodWaitFence` 恒成功——自检写入 0xF00D0001（:501）后，任何 ≤0xF00D0001 的 fence 都立即"满足"（inference，由 :535 比较与 :501 取值推出）。
4. **回绕无 delta 语义**（code_fact + inference）：seq 为 32 位（A650Abi.h:118-119,122 是 UINT64 但提交链截断：A650Accelerator.cpp:499,536 `(UINT32)`；`++gFenceSeq` 无回绕处理 :524）。`>=` 直接比较在 2^32 次提交回绕后对新小 fence 立即假完成（inference，对照参考/Turnip 的 int32 差值语义）。
5. **memptrs.fence 清零窗口**（code_fact + inference）：`SubmitIbs` 提交前 `mp[1]=0`（:628；SubmitFence 同 :521）。并发提交时，B 的清零会抹掉 A 已完成 fence 的可见值：若 CP 写 6 号 fence 晚于 A 的 100ms 预算（kPollCount=1000×kPollDelayUs=100，:100-101），A 的 `WaitFence(5)` 假超时（inference）。同步设计 + 单线程提交时不触发，多线程/异步化后必中。
6. **固定 100ms 预算**（code_fact）：`WaitFence` 用 kPollCount 固定预算（:100,535），无超时参数；长 IB（>100ms 执行）即使正常完成也会假超时——由"同步 Submit 下 rptr 追平仅证明取指、fence 才是完成判据"放大（inference：a6xx CP_RB_RPTR 是读指针，kgsl 依赖 memstore eoptimestamp 判完成而非 rptr）。

## 5. 并发、背压与失败路径

| 问题 | 证据 | 对照 |
|---|---|---|
| 全链无锁 | A650Cp.cpp 无任何锁；wptr_ 读改写在 :413-416；gFenceSeq 普通 UINT32（A650Accelerator.cpp:58）`++`（:524,897）；全文件 grep 仅 `__sync` 用于客户端计数（:365,767-768） | IOKit 外部方法可被同一客户端多线程并发进入（code_fact：runInner 无锁；单客户端准入 ≠ 单线程）→ ring 撕裂/seq 撞号（inference）。参考以 attach 单例 + job 槽全量校验规避（NativeAdrenoSubmit.cpp:246-276） |
| 无空间/背压检查 | RingSubmit 仅 `dwords>=ring_dwords`（:412），从不读 rptr 检查可用空间 | 参考双检查：`word_count>size_words-extra-8` 与 `word_count+extra+8>size_words-used`（NativeAdrenoRing.cpp:314,318）；kgsl `adreno_ringbuffer_allocspace` 检查 rptr 与剩余（adreno_ringbuffer.c:243-279 区域） |
| 失败不可回滚/恢复 | 超时后 wptr_ 已推进、`ready_` 仍 true（:413-416 先写后等；:474 只打日志返回 Timeout）；无 reset、无 ring 状态回退 | 参考 stall 三级处理：TLB inval+kick→drainBus（NativeAdrenoSubmit.cpp:296-330；Ring:158-175）；kgsl `a6xx_reset`（adreno_a6xx.c:1135）+ RBBM_SW_RESET_CMD（:1060-1073） |
| CP 卡死后续提交绕圈覆盖 | wptr_ 不回退 + 无 rptr 检查（:412-416）→ 8192 dwords 失败提交后 wptr_ 绕回覆盖未消费数据（inference） | 参考 NoResources 阻断（Ring:314,318） |
| 析构不 Unmap | ~A650Cp 只 FreeBuffer（:129-135），Init 的 4 处 MapUnpriv（:367-370）无对应 Unmap；GpuDevice::Stop 先 delete cp_ 后 delete smmu_（GpuDevice.cpp:272-277） | SMMU 映射在设备拆除后残留（inference；GpuSmmu.h:25 有 Unmap 接口却未调用——code_fact） |
| SubmitMeInit 轮询读 GPU 寄存器 | :291 每 100µs 读 CP_RB_RPTR | 本文件 RingSubmit 明令"不要在循环里读 GPU 寄存器（AHB 挂死会卡死 CPU）"（:433-435）——自相矛盾（code_fact 双方）。ME_INIT 阶段 CP 全新，风险窗口小，但规则被自己打破 |
| Init 失败重入泄漏 | 失败路径不释放已分配的 Buffer/SMMU 映射（:362-374 早退），重入 Init 会再分配（inference） | 参考 attach 失败即 poison 不可重试（Ring:283-313） |

## 6. CP hang 检测状态位（问题：CP_OPCODE_ERROR 之外该查什么）

我方超时诊断只读 4 个 GPU 寄存器 + SMMU CB0：cp_int(0x823)/cp_hw_fault(0x821)/rbbm_int0(0x201)/rbbm_status(0x210)（A650Cp.cpp:448-455），且 CP_INT_STATUS 只打 hex 不解码、超时后 W1C 清 CP_INT_STATUS 与 SMMU FSR（:470-471），**不清 RBBM_INT_0_STATUS**。

按 kgsl/参考应补的状态位（逐条亲读）：

| 状态 | 偏移/位 | 来源 | 意义 |
|---|---|---|---|
| CP_INT_STATUS 各错误位（不只 bit0 opcode） | bit1 UCODE、bit2 HW_FAULT、bit4 REGISTER_PROTECTION、bit5 AHB、bit7 ILLEGAL_INSTR（a6xx_reg.h:37-43） | kgsl `a6xx_cp_hw_err_callback` 逐位处理（adreno_a6xx.c:1173-1210） | 我方 :452 读原始值但不解码，错误类别不可见 |
| 故障 opcode | CP_SQE_STAT_ADDR=0x908/CP_SQE_STAT_DATA=0x909（a6xx_reg.h:99-100） | kgsl 在 OPCODE_ERROR 时写 addr=1 读 DATA 取坏指令（adreno_a6xx.c:1178-1183） | 我方未读——定位"哪个包出错"的关键寄存器 |
| 保护错误地址 | CP_PROTECT_STATUS | kgsl（adreno_a6xx.c:1191-1197 区域） | 我方未读 |
| 当前 IB 进度 | CP_IB1_BASE 0x928/IB1_REM_SIZE 0x92A/IB2 0x92B/0x92D（a6xx_reg.h:109-114） | 参考 stallState 必读（NativeAdrenoRing.cpp:143-151 列表 0x928..0x92d） | 我方未读——无法知道 CP 停在哪个 IB 的哪个位置 |
| RBBM 三级状态 | RBBM_STATUS1-3（0x211-0x213，a6xx_reg.h:125 起） | 参考 stallState（Ring:143-151） | 我方只读 0x210 |
| RBBM_INT_0_STATUS 挂起检测 | bit23 RBBM_HANG_DETECT（a6xx_reg.h:27）；bit20 CP_CACHE_FLUSH_TS 等 | 我方 mask 0x13D0E3C2（:66-71 注释）已放开这些位但因无 GIC 只粘滞在状态寄存器 | 每次 fence 带 IRQ 位（:515,622）→ 状态位永久置位且从不清理（:470-471 只清 CP 侧），后续接中断前必须先清 |

## 7. 三分类清单

### 他们有我们没有
1. GMU fenced-write 掉写重试（writeWptr ≤200 次，NativeAdrenoRing.cpp:104-130）——同 SoC 实测 5361/5397 掉写（:100-103 注释）。
2. ring 空间双检查 + `kIOReturnNoResources/Busy` 反馈（NativeAdrenoRing.cpp:314,318；NativeAdrenoSubmit.cpp:246-276 job 槽）。
3. fence 校验（fence≤seqno、value 越界 poison，NativeAdrenoRing.cpp:351,357,369,375）。
4. wrap 的 delta 语义（NativeAdrenoSubmit.cpp:397,409）。
5. stall 三级恢复 + drainBus（NativeAdrenoSubmit.cpp:296-330；Ring:158-175）；kgsl a6xx_reset（adreno_a6xx.c:1135）。
6. hang 取证全寄存器集（stallState 22 寄存器，Ring:143-151；故障 opcode 读取，adreno_a6xx.c:1178-1183）。
7. fence 包附带 CP_SCRATCH(2)=seqno（Ring:229-244）。
8. WC 审计/reassert（NativeAdrenoSubmit.cpp:186-212）。
9. 睡眠式等 fence（Turnip 契约 tu_knl_darwin.cc:458-459；参考 Irq 模块真中断）。

### 我们做了但方式不同
1. CP_RB_CNTL/BASE 编程顺序与 kgsl 相反（与工作参考一致；真机验证，见 §2）。
2. ME_INIT 用 8 词/0x2F（同参考/上游），kgsl 树用 11 词+spinlock reglist（§3）。
3. 每提交多带一个 CP_WAIT_FOR_ME（:602；kgsl 仅在切页表处用，adreno_iommu.c:80 等）。
4. 所有队列共用一条 ring 且队列只记账（A650Accelerator.cpp:327-329,590-603）——参考按 queue 记 job/排序等待（NativeAdrenoSubmit.cpp:126-131,399-410），kgsl 多优先级 RB+抢占。
5. 轮询（IODelay 忙等，A650KernelIo.cpp:49-52）代替中断+睡眠。
6. CNTL 不加 NO_UPDATE（依据 APRIV，:65 注释自证 vendor 同值）；参考 gen6 加 NO_UPDATE（Ring:303）。

### 我们做错了
1. `WaitFenceTimeout` 时间单位错误 + deadline 溢出（A650Cp.cpp:553-560）——P0，§4-2。
2. 提交链零同步：非原子 seq/wptr、fence 清零窗口（§5）——P0。
3. Submit 同步阻塞 vs 异步契约、永不返回 Busy（§4-1）——P1。
4. RingSubmit 无背压检查、失败无恢复（A650Cp.cpp:411-416）——P1。
5. fence 无校验 + 64→32 位截断 + 无 wrap 语义（§4-3/4/5）——P1。
6. IB 无 4 MiB 上限校验（:610）——P2。
7. hang 状态位不全、RBBM_INT_0_STATUS 永不清理（§6）——P2。
8. 死代码与杂项（P3）：`Wptr()/RptrReadback()/Consumed()` 全仓无调用方（A650Cp.h:23-25，grep 证实）；Timestamp 单次 low→high 读有进位撕裂窗口（:577-578；参考 high-low-high 重试 8 次，NativeAdrenoTimer.cpp:44-53）；析构不 Unmap（:129-135 vs :367-370）；SubmitMeInit 注释把 rptr shadow 误写为"memptrs[1]"而代码读 mp2[0]（:286-287 vs :292）；SubmitIbs 注释"留余量到 640"与实际 524 词不符（:595-598）。

## 8. missing_nodes（方向③：GPU↔系统衔接缺的关键节点）

1. **中断/睡眠节点**：fence 包已带 IRQ 位（A650Cp.cpp:515,622）、mask 已放开（:229），但无 GIC SPI 接线（context §5）、无 RBBM_INT_0_STATUS 清理、`WaitFenceTimeout` 忙等不睡眠——Turnip 契约明确要求"kernel sleeps between fence interrupts"（tu_knl_darwin.cc:458-459）。需：armcpu_spi_attach + 状态清位 + 等待改睡眠。
2. **Hang 检测/恢复节点**：无 hangcheck（Turnip 依赖"the kernel's hangcheck ends a hang"，tu_knl_darwin.cc:1379）；无 stall 分级处理与 bus drain（参考 NativeAdrenoSubmit.cpp:296-330）；无 a6xx_reset/上下文丢失上报——`Status()` 恒 0（A650Cp.cpp:583-589），Turnip 的 context-lost 路径（vk_device_set_lost，tu_knl_darwin.cc:2226）永远不触发。
3. **Job/BO 生命周期节点**：无 job 表、无 hold/retire（参考 NativeAdrenoSubmit.cpp:118-130,246-276）——异步化 Submit 的前置条件；与已知阻塞①（BO 无归属不释放）同源。
4. **队列语义节点**：queue 字段只校验不生效（A650Accelerator.cpp:490-495）——异步化后需按 queue 排序/等待（参考 waitRange）。
5. **GMU 域状态节点**：写 WPTR 前无 GMU fence_status 查询（参考 Ring:104-130）——GMU 电源模块引入 SLUMBER 后为硬依赖。
6. **CP 保护寄存器节点**：无 CP_PROTECT 配置（kgsl a6xx_protected_regs，adreno_a6xx.h:14-66）——userland IB 当前可写任意 CP 寄存器（安全/稳健性）。
7. **多上下文/抢占节点**：ME_INIT 开了 3 硬件上下文（:279）但无 ctxrecord/抢占初始化（kgsl a6xx_post_start，adreno_a6xx.c:793+；`_preemption_init` :775-792）——多客户端/多队列的硬前提。
8. **ZAP/安全模式节点**：kgsl rb_start 序列含 zap_load + set_unsecured（adreno_a6xx.c:902-907）；我方显式跳过（GpuDevice.cpp:239-250）——当前真机自检通过说明设备默认非安全，但无显式保障与失败路径。
9. **a6xx_start 剩余配置节点**：UCHE/VBIF/NC_MODE_CNTL/PERFCTR_CNTL/PC_DBG_ECO 等（adreno_a6xx.c:425-505）不在 cp 模块——归属 power/board 模块，但 CP 取指正确性依赖 UCHE 配置（跨模块依赖）。

## 9. msm 流程逐条对照（附行号）

| msm（kgsl 树）file:line | 内容 | 我方位置 | 差异结论 |
|---|---|---|---|
| adreno_ringbuffer.h:17 | RB=32K | A650Layout.h:36 | 同 |
| adreno_a6xx.h:155-156 | CNTL 默认 0x20C | A650Cp.cpp:65,242 | 同 |
| adreno_a6xx.c:868-885 | rb_start：RPTR_ADDR→CNTL→BASE→APRIV | A650Cp.cpp:240-245,228 | 顺序不同（同参考），真机 OK |
| adreno_a6xx.c:888-895 | SQE base→CNTL=1 | A650Cp.cpp:391-394 | 同 |
| adreno_a6xx.c:690-697,762-769 | ME_INIT 11 词含 bit8 | A650Cp.cpp:277-283（8 词 0x2F） | 异于 kgsl、同参考/上游，真机 OK |
| adreno_a6xx.c:902-907 | zap_load + unsecured | GpuDevice.cpp:239-250 跳过 | 他们有我们没有 |
| adreno_a6xx.c:793-821 | a6xx_post_start（抢占初始化） | 无 | 他们有我们没有（缺抢占） |
| adreno_a6xx.c:470-491,850-855 | ROQ/MEM_POOL/AHB/APRIV 值 | A650Cp.cpp:223-228 | 同（逐位） |
| adreno_a6xx.c:425-505 | a6xx_start 其余配置（UCHE 等） | 无 | 他们有我们没有（跨模块） |
| adreno_a6xx.c:1171-1210 | CP 错误位逐位处理+SQE opcode 读 | A650Cp.cpp:448-455 只读不解码 | 他们做得多 |
| adreno_a6xx.c:1135 | a6xx_reset | 无 | 他们有我们没有 |
| adreno_pm4types.h:339-349 | cp_wait_for_me（a6xx=type7 0 词） | A650Cp.cpp:602 | 同（我们用于每次提交，kgsl 用于切页表） |
| adreno_iommu.c:80,135,162… | 切页表前 WAIT_FOR_ME | — | 参考点 |
| a6xx_reg.h:37-43,27,99-100,109-114,123-125 | CP 错误位/HANG_DETECT/SQE_STAT/IB1-2 基址/STATUS1-3 | A650Regs.h 只定义到 0x210/0x821/0x823 | 缺挂起取证寄存器定义 |

## 10. 审计过程备注

- 全部引用行号均为本会话亲读（str_replace_editor view / grep -n），未依赖二手转述。
- 未修改任何源码、未运行构建（只读审计约束遵守）。
- `inference` 项均已给出推导链；涉及 Apple timebase 数值（125/3 ns/tick）的结论以"同库正确换算佐证错误写法"方式呈现，未在树内核实 timebase 常量本身。
