# GPU 架构审计 —— platform-io 模块报告

- 模块：`package/Gpu/board/a650/{A650Io,A650KernelIo,A650PlatformData}.cpp` + `package/Gpu/diag/DaguTrace.cpp`（+ 对应头文件）
- 参考：`refs/other/SM8250_UniXNU-tb371fc/package/Tb371fcGpu/GpuProbe.cpp`（1442 行）+ `drivers/A650Gmu/GpuPowerBoard.h`
- msm 基准：`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/`
- 审计性质：对抗式、只读。所有行号均系本人亲自 `read`（本会话 read 工具不可用，改用 bash `cat -n`/`sed -n` 逐段读取核实）。
- 标注规则：`code_fact` = 亲自读到的事实；`inference` = 推断。

---

## 0. 与共享上下文的冲突点

**无冲突。** 逐一核对：
- 上下文 §3 行数（58–99）与实测一致（A650Io 58、A650KernelIo 69、A650PlatformData 99、DaguTrace 59）。
- 上下文 §5「中断是轮询（无 GIC SPI 接线）」与 A650Board.cpp:48 注释「本端口没有 GIC，"中断"以状态寄存器轮询呈现」一致。
- 上下文 §6「hwInit 只到 CP 启动；ZAP 跳过」与实测一致：A650Cp::HwInit（A650Cp.cpp:218-235）只写 GBIF halt/CP 块/RBBM mask，无 UCHE/ZAP；A650Board.cpp:56 `MakeZap() { return nullptr; }`。
- 上下文 §5 提到「探针已删除」，但设备仓仍保留 **bring-up 用 cmd-db 探针**（DaguGpuStubs.cpp:78-130，boot arg 门控），属性质不同的遗留，见 §5.2。

---

## 1. 窗口映射（DTB 5+3+1 段）与参考 mapWindow 对照

### 1.1 基址与大小（code_fact）

| 窗口 | 我方（A650PlatformData.cpp / kit A650GmuPower.h） | 参考（GpuProbe.cpp:116-119 / GpuPowerBoard.h:19-30） | 结论 |
|---|---|---|---|
| GCC GPU | 0x171000 / 0x1000（A650PlatformData.cpp:23,32；A650GmuPower.h:26） | GPB_GCC_GPU_PAGE 0x171000 / 0x1000 | 一致 |
| GCC vote | 0x152000 / 0x1000（A650PlatformData.cpp:24,33） | GPB_GCC_VOTE_PAGE 0x152000 / 0x1000 | 一致 |
| GPUCC | 0x3d90000 / 0x9000（:25,34） | GPB_GPUCC_BASE/SIZE 0x3d90000 / 0x9000 | 一致 |
| SMMU | 0x3da0000 / **0x10000**（:26,34） | 7 窗口版只映射 **0x1000**（GPB_SMMU_GR0_SIZE，GpuPowerBoard.h:24）；但参考另有独立 `gSmmuMap` 全窗 0x10000（GpuProbe.cpp:241 `kSmmuWindow = 0x10000`） | 覆盖等价（我方把 GR0+CB 合一窗） |
| GPU | 0x3d00000 / 0x40000（:27,38） | GPB_GPU_BASE/WINDOW 0x3d00000 / 0x40000 | 一致 |
| GMU | 0x3d6a000 / 0x30000（:28,39） | GPB_GMU_BASE/SIZE 一致 | 一致 |
| RSCC | 0x3de0000 / 0x10000（:29,40） | GPB_RSCC_BASE/SIZE 一致 | 一致 |
| PDC | 0xb290000 / 0x10000（:30,41） | kPdcPhys 0xb290000 / 0x10000（GpuProbe.cpp:241） | 一致 |
| PDC seq | 0xb490000 / 0x10000（:50,51） | msm：PDC base + 0x280000 = 0xb490000，0x10000（adreno_a6xx_gmu.c:160-166,199-200） | 一致 |
| TCU/TBU | Tcu 0x3dc2000/0x20、Tbu0 0x3dc5000/0x1000、Tbu1 0x3dc9000/0x1000（:44-49） | 参考 7 窗口不含；TBU 由参考 SMMU 模块处理 | 我方扩展（DTS kgsl-smmu 第二段 + TBU 子节点；该开源树不含 DTS，无法逐行对照 DTB，标注"未在 msm 树确认"） |

### 1.2 映射属性（code_fact）

- 我方：`IODeviceMemory::withRange(phys, bytes)` + `map(kIOMapAnywhere | kIOMapInhibitCache)`（A650KernelIo.cpp:21-22,29）。
- 参考：`IODeviceMemory::withRange(kPhys[w], kLen[w])` + `map(kIOMapAnywhere | kIOMapInhibitCache)`（GpuProbe.cpp:124-127）。
- **映射属性逐位一致（设备内存、禁缓存）。** 我方 A650KernelIo.cpp:18-20 的注释（普通 IOMemoryDescriptor 物理映射寄存器写读回 0）解释了历史根因，与参考同方案。
- 差异 1：参考对 cmd-db 用 `kIOMapAnywhere | kIOMapInhibitCache | kIOMapReadOnly`（GpuProbe.cpp:187）；我方 bring-up 探针用 `IOMemoryDescriptor::withPhysicalAddress(..., kIODirectionIn)` + `map()`（无禁缓存/只读标志）（DaguGpuStubs.cpp:86-87）。code_fact，探针路径，boot arg 门控。
- 差异 2：我方 12 窗全部可写；参考 wr() 有按模式的门控白名单 `writable()`（GpuProbe.cpp:137-147）拒绝非白名单写。我方全驱动需要写 GMU/RSCC/GPU 窗，白名单不适用——但**无任何只读窗口概念**（Tcu 0x20 字节也映射为可写）。inference：误写 Tcu 的破坏无第二道防线。

---

## 2. 寄存器读写路径对照（rd/wr/延时/屏障/64 位顺序）

### 2.1 边界检查（code_fact）

| | 我方 | 参考 |
|---|---|---|
| 读 | `w.base && (offset&3)==0 && offset+4<=w.bytes`（A650Io.cpp:8-13） | `w>=GPB_WINDOWS \|\| !gVa[w] \|\| off>=kLen[w] \|\| (off&3)`（GpuProbe.cpp:133）；gmuRead 同语义（:255） |
| **window 枚举越界** | **不检查**：`windows_[(UINT32)window]` 直接下标（A650Io.cpp:38,48） | **检查** `w >= GPB_WINDOWS`（GpuProbe.cpp:133,148） |
| 写 | 同读（A650Io.cpp:46-54） | 同读 + `writable()` 白名单（GpuProbe.cpp:148-152） |

我方缺 window 参数范围校验：传入越界枚举 → 读成员数组越界（UB）。inference。当前全部调用方传枚举常量，未触发；属加固缺口。

### 2.2 写屏障（我们做了但方式不同，code_fact）

- 参考：**每次写后** `dsb sy`（GpuProbe.cpp:150 wr、:482 naWrite）；64 位写 gw64 也逐次 dsb（:516）。
- 我方：`A650Io::Write` 无屏障（A650Io.cpp:46-54）；基类 `Barrier()` 是**空实现**（A650Io.h:27）；内核 `A650KernelIo::Barrier()` = `OSSynchronizeIO()`（A650KernelIo.cpp:44-47），而 OSSynchronizeIO 在 XNU 实现为 `dsb sy`（UniXNU kits/XnuPrelink/fixtures/fileset-24A446-symbols.json:810 证据行："OSSynchronizeIO is __builtin_arm_dsb(DSB_SY)"）→ 与参考等价强度。
- 我方风格更接近 **msm**（kgsl 用 `writel_relaxed` + 显式 `wmb()` 分离屏障），不是错误；但**接口不设防**：屏障靠调用方纪律。
- 已核实关键调用点均补了 Barrier：A650Cp.cpp:231（hw_init 后）、:393,395（SQE base→cntl 间）、:416,417（wptr 写前后）、:457（清错误位后）、:468（scratch 清零后）；A650GmuColdStart.cpp:148,160,245,273,310,326,372,438,462,510,558（:510 注释明确"kernel: wmb()"）；A650Power.cpp:35（kit 屏障回调）；A650Irq.cpp:64,75,90,117,123。
- 残余风险（inference）：任何新 Write 调用点漏 Barrier 不会编译期/运行期报错；参考的"每次写后 dsb"没有这个风险面。

### 2.3 延时（code_fact，一致）

- 我方：`A650KernelIo::DelayUs` = `IODelay(us)`（A650KernelIo.cpp:49-52）；基类空实现（A650Io.cpp:56，host 用）。
- 参考：`delayUs` = `IODelay(us)`（GpuProbe.cpp:131）。一致。

### 2.4 64 位寄存器写顺序（code_fact，一致）

- 参考 gw64：**先低 32 位后高 32 位**（GpuProbe.cpp:516：`gw(dword, uint32_t(value)); gw(dword+1, uint32_t(value>>32))`）。
- msm：UCHE 64 位寄存器 **LO 先 HI 后**（adreno_a6xx.c:444-449：WRITE_RANGE_MAX_LO→HI、TRAP_BASE_LO→HI、WRITE_THRU_BASE_LO→HI）。
- 我方 CP：`kCpRbBase`→`kCpRbBaseHi`（A650Cp.cpp:240-241）、RptrAddr→Hi（:243-244）、SqeInstrBase→Hi（:391-392）。**顺序一致（LO→HI）。**
- 差异：我方**无 64 位写助手**（GpuIo 接口只有 32 位 Read/Write，GpuIo.h:16-17），配对写靠内联手工完成——参考有 gw64 单点封装。属接口缺口（易错面），非现有 bug。

---

## 3. 诊断能力差距：他们有我们没有（重点问题③）

### 3.1 commandDb（GpuProbe.cpp:184-221）

参考：运行时映射 AOP cmd-db（GPB_CMD_DB_BASE 0x80860000，GpuPowerBoard.h:346），32 位对齐读 + memcpy 拷贝（:193-197），按名查 8 项 **gfx.lvl/mx.lvl/cx.lvl/gmxc.lvl/SH0/MC0/ACV/CN0**（:198-210），打印版本/magic（:206）。msm 同法：`cmd_db_read_addr`（adreno_a6xx_gmu.c:122-125）、`cmd_db_read_aux_data_len/read_aux_data`（kgsl_gmu.c:578-580,604-615）。

我方（A650PlatformData.cpp:69-82）：**编译期硬编码快照**——注释明写「AOP cmd-db values read on this tablet (dagu-cmddb-dump=1, 2026-12-01)」。缺失：
1. 无运行时 magic/version 校验（参考 :206 打印 GPB_CMD_DB_MAGIC 0x0c0330db 对照）；
2. **无 gmxc.lvl 表**（参考 8 名之一，:198）；
3. BCM 地址硬编码 0x50000/0x50004/0x5007c/0x50074（:79-82），参考按名查（:201）；
4. 换板/换 AOP 固件后表失效且无任何检测手段。

硬件契约风险（inference）：gfx/mx/cx level 表是 GMU HFI 电压投票的输入（GpuPlatformData.h:24-25 注释自述），错表 = 错误 RPMh 电压等级投票。

### 3.2 regDump / hangRows / heartbeat（他们有，我们只有内联残片）

| 参考能力 | 参考行号 | 我方现状（code_fact） |
|---|---|---|
| regDump：10 个寄存器块（UCHE 0xE00×64、RBBM 0x200×24、0x840/0x3C00/0x3C40/0xAE00/0xB600/0xBE00、TSB 0xF800×24、SECVID 0xF400×8） | GpuProbe.cpp:760-770 | 无独立函数。仅 A650Cp.cpp:300-355 超时路径内联读 7 个：CP_INT_STATUS(0x823)/CP_HW_FAULT(0x821)/RBBM_STATUS(0x210)/SMMU CB0 FSR/FAR/FSYNR0/GFSR（:317-326），且正确执行 FSR W1C 清理（:339） |
| regDump 触发点：UCHE_OOB_ACCESS 中断位（1<<24）时转储一次 | GpuProbe.cpp:1360 | 无（且无中断，仅轮询） |
| hangRows：无进展检测（submissions≠completed 且 rptr/ib1/rem1 三轮不变）→ RBBM_STATUS0-3、CP_IB1_BASE/REM、CP_IB2、CP_HW_FAULT、CP_INTERRUPT_STATUS、CP_PROTECT_STATUS、SQE PC(0x909)/op(0x908)、SMMU FSR/FAR/FSYNR | GpuProbe.cpp:1282-1302 | 无 IB1/IB2、无 SQE PC、无 RBBM_STATUS1-3；仅 0x210/0x821/0x823/0x824 中三个（A650Cp.cpp:317-320） |
| heartbeat 线程：2s 周期 LIVE 行（irq/sub/uc/pool/busy）、busy 计数器 hi-lo-hi 读 GMU 0x5045/0x5044（:1315-1320）、SMMU 故障行（:1346-1356） | GpuProbe.cpp:1308-1362 | 无心跳线程、无 busy 计数器 |
| memBench：32 MiB memset/memcpy 带宽（DDR 等级线索） | GpuProbe.cpp:1369-1393 | 无 |

### 3.3 导出计数器（他们有，我们为零）

参考导出（`extern "C" volatile`）：`native_gpu_step`/`native_gpu_changes`/`native_gpu_rows[30][120]`/`native_gpu_result`/`native_gpu_clocks`/`native_gpu_gmu_state`（GpuProbe.cpp:106-111）、`native_gpu_idle_sleeps/spins`（:76）、`native_adreno_pool_stats[8]`（:93）、`native_adreno_submit_phase[7]`（:723）、`native_adreno_cache_stats[5]`（:726）、`native_adreno_wc_distrusted`/`wc_audit[6]`（:727-728）、`native_adreno_trace_stage`（NativeAdrenoVm.cpp:4；NativeAdrenoUserClient.cpp:3 等模块各自写阶段号）、`native_gpu_cp[24]`（:471）。

我方：grep 全包 `extern "C"`（package/Gpu 下）——除固件 blob（A650PlatformData.cpp:9-14）与 IOKit 发布符号外，**没有任何可读导出计数器**。DaguTrace 只走 LOG_S_DEBUG 行流（DaguTrace.cpp:15-21），panic 后日志即失。

**建议引入的"导出计数器"式观测点**（方向③，最小集）：
1. `dagu_gpu_step`（volatile UINT32）——阶段/步骤号，等价 native_gpu_step/native_adreno_trace_stage；挂死现场从调试器或 kprintf 读最后位置。
2. `dagu_gpu_rows[N][120]`——最后 N 条诊断行固定缓冲（等价 native_gpu_rows），供 host 工具/kext 依赖方实时读取；绕开"日志丢在 panic 里"。
3. `dagu_io_stats[Window::Count][3]`——每窗口读/写计数 + 越界计数；总线挂死时定位最后触碰窗口。
4. `dagu_hang_state[]`——挂死采样（RBBM_STATUS0-3、IB1/IB2 BASE+REM、SQE PC/op、CB FSR/FAR），等价 hangRows。
5. `dagu_busy_ticks`——GMU_CX_GMU_POWER_COUNTER_XOCLK_0 hi-lo-hi 采样（GpuProbe.cpp:1315-1320）。
6. `dagu_cmddb_digest`——运行时 cmd-db magic/version/按名查找结果（校验快照表）。
7. `dagu_mem_bench`——启动期带宽（可选，非关键路径）。

---

## 4. 逻辑缺陷清单（对抗式逐条）

### 4.1 挂死/总线错误时的现场可读性（重点问题④）

- **现状（code_fact）**：唯一寄存器转储路径是 A650Cp::RingSubmit 超时分支（A650Cp.cpp:411-459）与 CP 启动失败分支（:300-355）。这两处明确意识到"读 GPU 寄存器可能把 CPU 自己挂死"（:419-421 注释），因此设计为"轮询 memptrs、超时后才读寄存器"——这是正确的防护。
- **缺口（code_fact）**：①无 UCHE 0xE00 块转储（UCHE TRAP_LOG 记录 OOB 地址，参考 :757-759 注释）；②无 TSB/SP/TPL1/HLSQ 块；③无独立调用点（无中断 → 无 OOB 触发路径，GpuProbe.cpp:1360 的触发点我方不存在）；④挂死采样缺 CP_IB1_BASE(0x928)/IB2(0x92b)/REM_SIZE(0x92a)/SQE PC(0x909)/op(0x908)（参考 :1287-1295，寄存器定义见 msm a6xx_reg.h:109-111,55,124）。
- 结论：总线错误/挂死时我方**有**一条受控转储路径，但覆盖寄存器面只有参考的约 1/4，且无持续心跳采样。

### 4.2 断点/诊断链失效（我们做错了，code_fact）

1. `DaguTrace::Report` 首行 `if (!flags_.diag) return;`（DaguTrace.cpp:32）——**断点逻辑被 diag 门控吞掉**。而 DaguGpuEntry.cpp:47 `flags.breakpoint_on_error = (a.bp_tag[0] != 0)` 与 diag 独立。用户只设 `dagu-gpu-bp=<tag>`（不开 `dagu-gpu-diag`）→ Report 直接 return，断点永不触发。inference：参数组合 {diag=0, bp=tag} 无效，且无任何提示。
2. `DaguTrace::Breakpoint` 的日志行丢失 tag：`Emit("breakpoint node=%u", (UINT32)0, 0)`（DaguTrace.cpp:52）恒打 `node=0`，现场看不出是哪个节点断的。code_fact。
3. **成功路径 Report 全部不可达**：GpuDevice.cpp:70（:69 `return Result::Ok;` 之后）、:102（:101 之后）、:189（:188 之后）、:265（:264 之后）——4 处 `trace_.Report(tag, Ok)` 都是 `return` 之后的死代码。code_fact。且全树**没有任何失败路径的 Report 调用**（grep：Report 调用仅 GpuDevice.cpp 4 处 + tests）——trace 实际只在 tests 中产生输出。
4. `Note()` 全树零调用方（含测试）。冗余 API。code_fact。

### 4.3 Read/Write 错误静默（我们做错了，code_fact）

- `A650Io::Read` 越界：置 `error_` 后**返回 0**（A650Io.cpp:39-42）；`Write` 越界：置 `error_` 后**静默丢弃**（:49-51）。
- `LastError/ClearError` 全包生产代码**零调用方**（grep：仅 tests/gpu_host_tests.cpp:275-277）。inference：生产路径越界读被当作寄存器值 0 消费、越界写被当作成功——错误锁存形同虚设。0 是合法寄存器值，无法区分。
- 参考同位置：rd/wr 返回 -1 给调用方（GpuProbe.cpp:134,148），kit 逐次检查——错误传播链路不同，我方断裂。

### 4.4 映射生命周期缺陷（我们做错了，code_fact）

1. `A650Io::Map` 失败**无回滚**（A650Io.cpp:18-25）：窗口 i 失败即返回，0..i-1 保持映射；对象进入半映射态（后续 Read 靠 `w.base` 判空兜底，A650Io.cpp:12）。
2. `A650KernelIo::MapOne` 成功路径 `self->maps_[index] = map` **覆盖不释放旧值**（A650KernelIo.cpp:38-40）——同一 A650KernelIo 二次调用 Map() 泄漏全部旧 IOMemoryMap。inference：当前每个入口（m1/m2/start）都新建对象（DaguGpuEntry.cpp:63-75），不触发；但接口不防重入。

### 4.5 冗余与死代码（code_fact）

1. `descs_` 死成员：唯一赋值 `descs_[index] = nullptr`（A650KernelIo.cpp:38），Unmap 里空转释放（:61-64）；声明于 A650KernelIo.h:26。
2. **死窗口**：`Window::Tcu`（0x3dc2000/0x20）与 `Window::PdcSeq`（0xb490000）映射后**全树零读写方**（grep 仅 GpuTypes.h:11-15 枚举与 A650PlatformData.cpp:44-51 填表；Tbu0/Tbu1 有 A650Smmu.cpp:218,228 使用；Pdc 供 GMU kit，A650GmuAdapter.cpp:16）。每窗 1 个 IOMemoryMap + 内核 VA 常驻。
3. 注释过时：A650KernelIo.h:2「maps the eight A650 windows」——实际 Window::Count=12（GpuTypes.h:11-15）。
4. 数据双口径冗余：gfx 同时有 freq_khz/rpmh OPP 表（A650PlatformData.cpp:55-61）与 cmd-db level word 表（:70-78），mx/cx 也各定义两遍（:62-67 与 :71-72）——两表若漂移，无校验钩子（ValidateProbe 只查非空，core/GpuPlatformData.cpp:6-13）。

### 4.6 硬件契约风险（重点问题⑤）

1. **UCHE trap 范围未编程**（code_fact）：全包 grep 无任何 0xE00-0xE3F 寄存器写。参考 hwInit 写 UCHE_WRITE_RANGE_MAX/TRAP_BASE/WRITE_THRU_BASE/GMEM_RANGE（GpuProbe.cpp:644-646,651）；msm 同（adreno_a6xx.c:444-449）。**未编程 trap 范围 → GPU OOB 访问不落入 trap → 静默读写越界内存**；即使 kRbbmIntMaskA650=0x13D0E3C2u 的 bit24（UCHE_OOB_ACCESS）已使能（A650Cp.cpp:71,230），该位也永不置位。此缺陷主体属 cp 模块（修复点 A650Cp::HwInit），诊断面归本模块（无 OOB 转储）。同时我方无 TSB_TRUSTED_BASE/SIZE 清零（参考 :634）。
2. cmd-db 快照（§3.1）——电压表漂移风险同上。
3. 轮询代替中断是已确证事实（上下文 §5），本模块窗口映射不加重也不缓解；但 heartbeat 缺失使轮询只有"提交时"一处采样点（A650Cp.cpp:424-431），运行期无挂死发现手段。

### 4.7 竞态/越界/回绕复查（结论：无新增）

- `InBounds` 用 `(UINT64)offset + 4` 防 32 位回绕（A650Io.cpp:12），BYTES=size_t（package/common/types.h:58）。code_fact。
- A650Io/A650KernelIo 成员仅在单线程 bring-up 路径访问（GpuDevice 阶段机），无共享并发写。inference。
- DaguTrace::spins_ 单调计数无并发（仅断点路径）。code_fact。

---

## 5. 三分类汇总

### 5.1 他们有我们没有
1. commandDb 运行时读取 + 按名查找 + magic/version 校验（GpuProbe.cpp:184-221；msm kgsl_gmu.c:604-615、adreno_a6xx_gmu.c:122-125）。
2. regDump 10 块寄存器转储 + OOB/init 双触发点（GpuProbe.cpp:760-770,1360,1426）。
3. hangRows 挂死采样（IB1/IB2/SQE PC/RBBM_STATUS0-3）（GpuProbe.cpp:1282-1302）。
4. heartbeat 线程 + busy 计数器 hi-lo-hi + SMMU fault 行（GpuProbe.cpp:1308-1362）。
5. memBench（GpuProbe.cpp:1369-1393）。
6. 导出计数器全套（native_gpu_step/rows/trace_stage/pool_stats/submit_phase/cache_stats/idle_sleeps/spins/gpu_cp）（GpuProbe.cpp:76,93,106-111,471,723-728；NativeAdrenoVm.cpp:4）。
7. gw64 64 位写助手（GpuProbe.cpp:516）。
8. writable() 写白名单（探针安全网）（GpuProbe.cpp:137-147）。

### 5.2 我们做了但方式不同
1. cmd-db：编译期快照（A650PlatformData.cpp:69-82）vs 运行时读；dump 探针（DaguGpuStubs.cpp:78-130）映射属性不带禁缓存/只读（:86-87 vs GpuProbe.cpp:187）。
2. 写屏障：显式 Barrier() 调用（=OSSynchronizeIO=dsb sy，A650KernelIo.cpp:44-47）vs 每次写后 dsb（GpuProbe.cpp:150,482）；我方风格同 msm（writel_relaxed+wmb），现有调用点已核实（§2.2）。
3. 挂死诊断：A650Cp 内联 7 寄存器 + FSR W1C 清理（A650Cp.cpp:300-355,411-459）vs 独立 regDump/hangRows；且我方多了"先轮询 memptrs 再读寄存器"的总线挂死防护（A650Cp.cpp:419-433），参考无此防护注释。
4. SMMU 窗口 0x10000 一窗（A650PlatformData.cpp:34）vs 参考 7 窗口 GR0 0x1000 + 独立全窗映射（GpuProbe.cpp:241）。
5. 诊断 sink：LOG_S_DEBUG 行流（DaguTrace.cpp:15-21）vs 固定 rows 数组 + 变更检测 IOLog（GpuProbe.cpp:154-164）。
6. PDC/PdcSeq/Tcu/Tbu 为一级窗口枚举（GpuTypes.h:11-15）vs 参考 kit 内部自映射。

### 5.3 我们做错了
1. 断点链三缺陷（DaguTrace.cpp:32 × DaguGpuEntry.cpp:47-48 参数解耦；GpuDevice.cpp:70,102,189,265 不可达 Report；DaguTrace.cpp:52 丢 tag）——§4.2。
2. Read OOB 静默 0 + error_ 零读者——§4.3。
3. Map 无回滚 + MapOne 覆盖泄漏 + Read/Write 无 window 枚举校验——§4.4、§2.1。
4. UCHE trap 未编程（对照 msm adreno_a6xx.c:444-449）——§4.6.1。
5. 死代码/冗余：descs_、Tcu/PdcSeq 死窗口、Note() 无调用、过时注释、OPP/level 双口径——§4.5。

---

## 6. top_issues（P0→P3，最多 8 条）

| # | 严重度 | 问题 | 证据（file:line） | confidence |
|---|---|---|---|---|
| 1 | P1 | 挂死/总线错误现场可读性缺口：无导出计数器（零 `extern "C" volatile`）、无独立 regDump/hangRows、无心跳线程；现有转储仅 A650Cp 内联 7 寄存器 | A650Cp.cpp:300-355,411-459；对照 GpuProbe.cpp:760-770,1282-1302,1308-1362,106-111 | code_fact |
| 2 | P1 | UCHE_WRITE_RANGE_MAX/TRAP_BASE/WRITE_THRU_BASE 从未编程 → GPU OOB 不落 trap、静默破坏内存；无 UCHE 0xE00 转储路径 | 全包 grep 无 0xE0x 写；A650Cp.cpp:218-235；对照 msm adreno_a6xx.c:444-449、GpuProbe.cpp:644-646 | code_fact |
| 3 | P2 | cmd-db 编译期硬编码快照（单机 2026-12-01 dump），无运行时 magic/version 校验、缺 gmxc.lvl、BCM 地址硬编码；换板/换固件 → 电压投票表错 | A650PlatformData.cpp:69-82；对照 GpuProbe.cpp:184-221、kgsl_gmu.c:578-580,604-615 | code_fact |
| 4 | P2 | 断点链失效：Report 被 diag 门控吞掉（与 bp 参数独立）；成功路径 Report 4 处不可达死代码；断点日志恒 node=0 | DaguTrace.cpp:32,52；DaguGpuEntry.cpp:47-48；GpuDevice.cpp:70,102,189,265 | code_fact |
| 5 | P2 | Read 越界静默返回 0、Write 越界静默丢弃；LastError 生产零调用方 → 错误不可观测 | A650Io.cpp:39-42,49-51；grep 仅 tests/gpu_host_tests.cpp:275-277 | code_fact |
| 6 | P3 | Map 失败无回滚 + MapOne 覆盖 maps_[i] 不释放（二次 Map 泄漏旧映射）+ Read/Write 无 window 枚举越界校验 | A650Io.cpp:18-25,38,48；A650KernelIo.cpp:38-40；对照 GpuProbe.cpp:133 | code_fact |
| 7 | P3 | 死代码/冗余：descs_ 死成员、Tcu/PdcSeq 死窗口（映射后零读写）、Note() 零调用、A650KernelIo.h:2 "eight windows" 过时、gfx/mx/cx 双口径表并存 | A650KernelIo.cpp:38,61-64；A650KernelIo.h:26,2；GpuTypes.h:11-15；A650PlatformData.cpp:55-72；grep Note 零命中 | code_fact |
| 8 | P3 | 写屏障不设防：Write 无屏障、基类 Barrier 空实现，靠调用方纪律（现有调用点已核实补 Barrier，但接口无保障） | A650Io.cpp:46-54；A650Io.h:27；对照 GpuProbe.cpp:150,482 | code_fact |

P0：无。未发现确定性崩溃/数据破坏 bug（bring-up 路径真机已验证，窗口映射属性与 64 位写序均与参考一致）。

## 7. missing_nodes（方向③：本模块缺失的系统节点）

1. **导出计数器节点**：`dagu_gpu_step` / `dagu_gpu_rows[N][120]` / `dagu_io_stats[Window::Count][3]` / `dagu_hang_state[]` / `dagu_busy_ticks`（对应参考 native_gpu_step/rows、trace_stage、pool_stats、submit_phase）。
2. **独立寄存器转储节点**：diag/ 下共享 regDump（UCHE 0xE00、RBBM 0x200、TSB 0xF800 等块表，参考 GpuProbe.cpp:761-762）+ hangRows（IB1/IB2/SQE PC 采样）——现散落 A650Cp 内联。
3. **挂死发现节点**：rptr/IB1/REM_SIZE 无进展检测 + heartbeat 线程（参考 GpuProbe.cpp:1327-1328,1308-1362）；当前只有提交时单点轮询（A650Cp.cpp:424-431）。
4. **运行时 cmd-db 节点**：magic/version 校验 + gfx/mx/cx/gmxc.lvl/SH0/MC0/ACV/CN0 按名查找（参考 GpuProbe.cpp:184-221）——取代编译期快照，并导出 digest 计数器。
5. **GpuIo 接口扩展节点**：Read64/Write64 助手（参考 gw64，GpuProbe.cpp:516）+ Read/Write 的 window 枚举越界校验（参考 GpuProbe.cpp:133）。
6. **只读窗口支持**：kIOMapReadOnly 映射位（参考 commandDb GpuProbe.cpp:187），供 cmd-db/只读寄存器窗（Tcu）使用。

## 8. summary

platform-io 四个文件的窗口基址/大小、映射属性（IODeviceMemory + kIOMapInhibitCache）、边界检查语义、IODelay、64 位寄存器 LO→HI 写序均与参考实现逐位一致；写屏障经 OSSynchronizeIO（=dsb sy）与参考等价强度，但由调用方显式调用（msm 风格）而非逐写内置。与共享上下文无冲突。

本模块的真问题全部集中在**诊断面**：cmd-db 被固化为单机快照（无运行时校验、缺 gmxc、BCM 硬编码）；trace/断点链有三处确定性失效（diag 门控吞断点、成功路径 Report 不可达死代码、断点行丢 tag）；Read/Write 错误静默且 LastError 无读者；映射生命周期无回滚/防重入；Tcu/PdcSeq 死窗口与 descs_ 死成员。最严重的是两个跨模块 P1：①挂死/总线错误时现场可读性只有 A650Cp 内联的 7 个寄存器（无导出计数器、无 UCHE/RBBM/TSB 块转储、无心跳采样），而参考有 30 行遥测 + regDump + hangRows + heartbeat 全套；②UCHE trap 范围从未编程（msm adreno_a6xx.c:444-449 对照），GPU OOB 访问静默破坏内存且无从观测。建议按 §7 的 missing_nodes 清单补齐观测点，优先 dagu_gpu_step + dagu_gpu_rows + regDump + hangRows，并把 cmd-db 从编译期快照迁回运行时读取。
