# gmu-hfi 模块对抗式审计报告

- 模块：`gmu-hfi`（GMU 冷启动 + HFI 启动协议）
- 我方文件：
  - `package/Gpu/gmu/A650GmuAdapter.cpp`（282 行）
  - `package/Gpu/gmu/A650GmuColdStart.cpp`（760 行）
  - `package/Gpu/gmu/A650GmuAdapter.h`
- 参考：`refs/other/SM8250_UniXNU-tb371fc/drivers/AdrenoFirmware/{AdrenoHfi.c,AdrenoHfiStartup.c}`、`drivers/Adreno650/{NativeAdrenoGmuContext.cpp,NativeAdrenoGmuMemory.cpp}`、`package/Tb371fcGpu/GpuProbe.cpp`
- 基准：`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/`（本文 msm 行号全部来自该树；注意该树 `load_gmu_fw` 在 `adreno_a6xx_gmu.c:540`，非主线 `kgsl_gmu.c:540`）
- 证据规则：每结论带亲自读到的 `file:line`，`code_fact`/`inference` 标注；只读审计，未改任何源码。

**kit 溯源（code_fact）**：`UniXNU/kits/AdrenoFirmware/{AdrenoHfi.c,AdrenoHfiStartup.c,AdrenoFirmware.c}` 与参考项目同名文件逐字节相同（diff 无输出）；feed kit `A650Gmu.c` 与参考 `drivers/A650Gmu/A650Gmu.c` 唯一差异是新增 `A650GmuSetFreq`（diff 仅此一段，fix149）。因此"kit 行为"与"参考实现行为"可互相印证。

---

## 0. 摘要与上下文冲突点

模块总体结论：冷启动主序列（RSC/PDC ucode → TCM 下载+读回校验 → boot 寄存器 → 释放 CM3 → HFI_CTRL → HFI 启动协议 → OOB GX 上电）与 msm `a6xx_gmu_fw_start`/`kgsl_hfi.c:hfi_start` 同构，且真机已验证（共享上下文 §5）。发现的问题集中在：**诊断缺失、一个寄存器值错误、超时参数被忽略、块表解析硬编码、死代码**。

与共享上下文的冲突点：
1. 上下文 §5 只记载"已确证事实"，未与源码冲突；`fw_init=0x100` 等事实与 `A650GmuColdStart.cpp:525` 的轮询逻辑一致。
2. 上下文 §6 基准表第 6 行"hwInit 只到 CP 启动"：与 `GpuDevice.cpp:StartEngine` 及 `A650Cp.cpp:222-223`（GBIF halt 清除在 CP hwInit）一致，无冲突。
3. **模块内部注释与事实冲突（需修正）**：
   - `A650GmuAdapter.h:5-6` 称"顺序与寄存器值均与两者核对过"——与 FENCE_RANGE 实际值不符（见 issue 2）。
   - `A650GmuAdapter.cpp:185` 注释"validate() compares all four slots"——kit `A650Gmu.h:18` 中 `A650GmuWindows==3`，只有三个槽。
   - `A650GmuColdStart.cpp:285-295` 注释块先说"冷启动不做 RSC 唤醒请求"，随后代码在 `:309-325` 执行了完整唤醒握手（见 issue 7）。
   - `A650GmuColdStart.cpp:679` 注释称"kernel 的 oob_clear 只清 GMU2HOST 的 check 位"——与 msm `adreno_a6xx_gmu.c:653-659`（写 `HOST2GMU_INTR_SET`）矛盾（见 issue 6）。

---

## 1. 证据表（关键 file:line）

### 1.1 我方 gmu-hfi 关键行

| 位置 | 内容 |
|---|---|
| A650GmuColdStart.cpp:76-77 | FENCE_RANGE 常量：注释称 0x80A008A0，代码 `(1u<<31)\|(0xau<<18)\|0xa0u` = **0x802800A0** |
| A650GmuColdStart.cpp:83 | `kPollBudget = 100` |
| A650GmuColdStart.cpp:157-165 | `ResetAfterFailure`：SYSRESET=1，不读回校验、不 poison `dev_.hfi` |
| A650GmuColdStart.cpp:168-195 | `PlanBlocks`：区域表硬编码 `{ITCM,icache,DTCM,dummy}`（180-184），调 kit `AdrenoFirmwarePlanGmu`（185） |
| A650GmuColdStart.cpp:199-217 | `Poll`：纯迭代计数（budget×100µs），**无挂钟上限、无 now_us 单调校验** |
| A650GmuColdStart.cpp:217-333 | `RscPdcInit`：p1 校验（226-237）；p2 中断清/掩（242-244）+ rsc[] 表（249-270）+ `RSCC_CONTROL_REQ=1` stop（276-283）；p3 FAL/FALNEXT/GENERAL_7（296-298）+ `REQ=BIT(1)` 唤醒握手（309-325） |
| A650GmuColdStart.cpp:334-407 | `DownloadTcm`：清 icache/dummy/log（347-349）、`AdrenoHfiInitializeStopped`（354）、逐块写（362-371）、逐字读回（375-386）、`memory_->Clean` 4 区（390-400） |
| A650GmuColdStart.cpp:409-478 | `BootCm3`：boot 寄存器 12 个（422-431，含 `CM3_FW_INIT_RESULT=0`、`BOOT_CONFIG=2`、`FENCE_RANGE`、`CM3_CFG=0x4052`、`SYS_BUS/ICACHE/DCACHE=1`、`PWR_COL_INTER_FRAME_CTRL=0x9c40400`）；RPMH_CTRL regrmw `\|0xf11`（435-437）；全部读回校验（441-450）；`fw_version_ = DTCM+0xFF8`（455）；SYSRESET=1 脉冲 + `PWR_COL_CP_RESP=0`（458-462） |
| A650GmuColdStart.cpp:469-485 | `DumpSmmuFault`：仅读 GFSR(0x48)/CB0 FSR(0x8058)/FAR(0x8060)/FSYNR0(0x8068) |
| A650GmuColdStart.cpp:487-540 | `WaitFwInit`：**`:489 (void)timeout_us;`**；legacy 判断（493-495）；SYSRESET=0 释放（508）+ barrier；首读+SMMU dump（518-522）；poll（525-526）；失败只再 dump SMMU（532），**不读 DTCM 0x3FDC breadcrumb** |
| A650GmuColdStart.cpp:541-551 | `SptpracEnable`：不写任何寄存器，直接 Ok（注释理由有误，见 issue 8） |
| A650GmuColdStart.cpp:554-569 | `HfiCtrlInit`：`HFI_CTRL_INIT=1`（557）→ 轮询 `HFI_CTRL_STATUS BIT0`（559）→ `CheckFaults` |
| A650GmuColdStart.cpp:572-618 | `HfiProtocolStart`：`AdrenoHfiStartupRun`（597）；成功后 `GMU2HOST_INTR_CLR=~0` + `GMU2HOST_INTR_MASK=~0x00800000`（611-612） |
| A650GmuColdStart.cpp:620-671 | HFI 回调：HfiNow（620）/HfiWait（627）/HfiHealth（636）/HfiWaitOnce（651，固定 100µs）/HfiNotify（659，Barrier→Clean→Barrier→`HOST2GMU_INTR_SET=1`） |
| A650GmuColdStart.cpp:675-766 | `OobSet`：**enable=false 只写 `GMU2HOST_INTR_CLR BIT31`（679）**；enable：SPTPRAC 前读（692）、`vote[3]={1,perf,0}`（698，**ddr 硬编码 0**）、`AdrenoHfiExchange(30,…)`（701-703）、`HOST2GMU_INTR_SET BIT30`（730）、10000 次×100µs 轮询 BIT31（733-746）、清 BIT31（750）、SPTPRAC 后读判 `&0xc0`（754-756） |
| A650GmuAdapter.cpp:110-152 | `BuildFilteredFirmware`：硬编码 4 区域（110-116）；合成 4 条 `{addr,0,type=1,value=bytes}` 记录（119-127）；只保留区域内 payload（133-145，`if (keep && len)` 丢弃全部零长记录） |
| A650GmuAdapter.cpp:175 | `cfg->poll_budget = 1000` |
| A650GmuAdapter.cpp:181 | `dev_.io.bytes[i] = cfg->firmware_bytes ? 0u : 0u;` —— 三元两分支同为 0u（恒等赋值） |
| A650GmuAdapter.cpp:191-197 | `A650GmuBuildStartup(gfx_level, mx_level, cx_level, bcm[0..3], startup)` |
| A650GmuAdapter.cpp:198-201 | limits `{100,10,100000,1000000}`（参考项目用 `{1000,100,50000,2000000}`，GpuProbe.cpp:341） |
| A650GmuAdapter.cpp:206-251 | `StartColdBoot`：PlanBlocks→RscPdcInit→DownloadTcm→BootCm3→`WaitFwInit(100000)`（229）→SptpracEnable→HfiCtrlInit→HfiProtocolStart；每步失败 `ResetAfterFailure` |
| A650GmuAdapter.cpp:253-262 | `LoadAndStartHfi`：包装 kit `A650GmuLoadAndStartHfi` —— **无调用方** |
| A650GmuAdapter.cpp:265-273 | `CleanRegion` —— **无调用方** |
| A650GmuAdapter.cpp:275-279 | `PowerGx`：包装 kit `A650GmuPowerGx` —— **无调用方** |
| A650GmuAdapter.h:56 | `ColdStart()` = `StartColdBoot()` —— 无调用方（GpuDevice 直接调 StartColdBoot，GpuDevice.cpp:182） |
| GpuDevice.cpp:182-185 | 生产链路只调 `StartColdBoot()` + `OobSet(true)` |
| A650Memory.cpp:39-40 | GMU 四区用 `kIOMapInhibitCache`（参考用 WC：GpuProbe.cpp:305）；Clean 在 kernel 构建下空实现（113-121，注释声明非缓存无需 flush） |
| A650PlatformData.cpp:59-91 | gfx/mx/cx cmd-db 快照 + bcm `{0x50000,0x50004,0x5007c,0x50074}` 硬编码（参考项目运行时查 cmd-db：GpuProbe.cpp:330-335） |

### 1.2 参考实现 / kit 关键行

| 位置 | 内容 |
|---|---|
| AdrenoHfi.c:24-47 | `valid()`：魔数 `{0,168,6,12,3,3}`、队列头 `{1,iova+(q+1)*4096,0xa00\|q,1024,0}`、read=v[10]/write=v[11] |
| AdrenoHfi.c:48-60 | `InitializeStopped`：整表清零；`bytes!=16384` 即拒（56） |
| AdrenoHfi.c:61-86 | `Send`：序列号 `(seq+1)%4095`、padded 填充 0xfafafafa、notify 失败即 poison |
| AdrenoHfi.c:88-148 | `Poll`/`Exchange`：逐包消费、跳过非匹配包（`skipped` 计数）、`pending_header` 无锁 |
| AdrenoHfiStartup.c:81-105 | 消息序：Performance=4（v2 格式，acd 字段 0xFFFFFFFF）、Bandwidth=3、AcdEnable=11/AcdTable=7（有 acd 才发）、Ifpc=11（enable_ifpc 才发）、CoreStart=14、Start=10 |
| AdrenoHfiStartup.c:144-199 | `Run`：逐 stage send→poll→ack；失败 poison 双方 |
| AdrenoFirmware.c:10-70 | `PlanGmu`：零长记录 region_identifier=UINT32_MAX；**type/value 字段读入块但无任何消费**（49-53 只存）；区域外 payload 记录直接 `Unmapped` 失败 |
| A650Gmu.c:334-353 | `A650GmuSetFreq`（fix149）：注释明言"GX 已上电后换频只发 HFI vote，**不能**再做 OOB 握手，否则 OOB ack 永不到达、超时" |
| A650Gmu.c:294-333 | `A650GmuPowerGx`：vote `{1,perf,A650GmuDdrVote?1:0}`（296）→ OOB 握手（300-309，100 次×100µs）→ SPTPRAC 判 GX（310-313） |
| A650Gmu.c:253-256 | `notify()`：barrier→`HOST2GMU_INTR_SET=1`→barrier |
| NativeAdrenoGmuMemory.cpp:6-8 | 五区尺寸 `{0xffc000,0x4000,0x7000,0x4000,0x4000}`；28-40：icache@0x4000、dummy@0x60000000、debug@0x60400000、log/hfi 紧随其后 |
| NativeAdrenoGmuContext.cpp:22-93 | 参考把 GMU 内存五区（含 debug 区）在独立 SMMU context 中映射；icache 可执行、数据区 execute-never（NativeAdrenoGmuMemory.cpp:53-60） |
| GpuProbe.cpp:305-307 | 参考 payload 视图 WC 映射；config 用 5 区中的 4 区 |
| GpuProbe.cpp:341 | 参考 limits `{1000,100,50000,2000000}` |
| GpuProbe.cpp:631-632 | 参考 hwInit（GX 上电后）清 `GBIF_HALT(0x3C45)=0`、`RBBM_GBIF_HALT(0x16)=0` |

### 1.3 msm 基准关键行（Xiaomi_Kernel_OpenSource/drivers/gpu/msm/）

| 位置 | 内容 |
|---|---|
| adreno_a6xx_gmu.c:292 | `GMU_START_TIMEOUT 100 /* ms */` |
| adreno_a6xx_gmu.c:363-402 | `a6xx_gmu_start`：legacy 0xBABEFACE 判定（369-373）；**GBIF_HALT=0（378-380，adreno_has_gbif(a650)=true）**；log wptr（386-387）；SYSRESET=0（390）+wmb；100ms 轮询 FW_INIT（393-396）；**失败读 DTCM breadcrumb `0x3FDC`（398-402）** |
| adreno_a6xx_gmu.c:414-431 | `a6xx_gmu_hfi_start`：`HFI_CTRL_INIT=1`→轮询 `HFI_CTRL_STATUS BIT0` |
| adreno_a6xx_gmu.c:432-439 | `a6xx_rpmh_power_on_gpu`：`SLEEP_SEQ_DONE` 未置位直接 return 0 —— **冷启动不做 RSC 唤醒** |
| adreno_a6xx_gmu.c:540-584 | `load_gmu_fw`：**零长块跳过（557-559）**；按 memdesc 落到 ITCM/DTCM 寄存器或 hostptr memcpy（561-582）；无读回校验 |
| adreno_a6xx_gmu.c:598-640 | `a6xx_gmu_oob_set`：set=`BIT(30-2r)`、check=`BIT(31-r)`（604-605）；写 `HOST2GMU_INTR_SET`（620）；轮询 ack（622-629）；**清 `GMU2HOST_INTR_CLR` check（633）** |
| adreno_a6xx_gmu.c:645-660 | `a6xx_gmu_oob_clear`：**写 `HOST2GMU_INTR_SET` clear=`BIT(31-2r)`（653-659）** |
| adreno_a6xx_gmu.c:763-786 | `a6xx_gmu_sptprac_enable`：`!gmu_core_gpmu_isenabled \|\| !has_sptprac_gdsc` 直接 return 0（769-771）——a650 非 GPMU，**msm 运行时同样空操作** |
| adreno_a6xx_gmu.c:875-890 | `a6xx_gmu_gfx_rail_on`：`BOOT_SLUMBER_OPTION/GX_VOTE_IDX/MX_VOTE_IDX` + `oob_set(oob_boot_slumber)`（仅 legacy HFI_USE_REG quirk 走） |
| adreno_a6xx_gmu.c:1024 | `GMU_FENCE_RANGE_MASK = (1<<31)\|((0xA<<2)<<18)\|0x8A0` = **0x80A008A0** |
| adreno_a6xx_gmu.c:1027-1036 | `load_gmu_version_info`：读 DTCM 0xFF8/0xFF9/0xFFA/0xFFB/0xFFC 五个版本字 |
| adreno_a6xx_gmu.c:1048-1165 | `a6xx_gmu_fw_start`：veto_fal10 才写 FAL_INTF（1058-1060，a650 该标志为 true，adreno-gpulist.h:1221-1248）；COLD：GENERAL_7=1（1064）→`_load_gmu_rpmh_ucode`（1068-1072，**无 stop/无 wake**）→`load_gmu_fw`（1074-1080）；FW_INIT_RESULT=0（1102）、BOOT_CONFIG=load_mode（1103，TCM_BOOT=2，kgsl_gmu.h:128-134）、QTBL_ADDR/INFO（1105-1107）、FENCE_RANGE（1109-1110）、CM3_CFG=0x4052（1117）、chipid 压缩（1121-1129）、HFI_SFR（1131）、PWR_COL_CP_MSG=log（1133-1136）、power_config（1138）、version info（1141）、start（1143-1145）、gfx_rail_on 仅 legacy（1147-1152）、sptprac（1154-1158）、hfi_start（1160-1162） |
| adreno_a6xx_gmu.c:1294-1346 | `a6xx_gmu_notify_slumber`：HFI 目标走 `H2F_MSG_PREPARE_SLUMBER`（1315-1320）；关 `POWER_COUNTER_ENABLE`（1304）；slumber 后 `AO_AHB_FENCE_CTRL=0`（1344） |
| kgsl_gmu.h:59-74 | `gmu_block_header{addr,size,type,value}`；**`GMU_BLK_TYPE_PREALLOC_REQ=1`、`GMU_BLK_TYPE_PREALLOC_PERSIST_REQ=7`** |
| kgsl_gmu.h:77 | `LOGMEM_SIZE SZ_4K`（我们 log 区 0x4000=16K，A650Memory.cpp:14） |
| kgsl_gmu.h:47-53 | `RPMH_ENABLE_MASK = BIT0\|BIT4\|BIT8\|BIT9\|BIT10\|BIT11 = 0xF11` —— 与我们 `kRpmhCtrlVotes=0x00000f11`（A650GmuColdStart.cpp:78）**一致** |
| kgsl_gmu.c:430-453 | `gmu_prealloc_req`：用 `blk->addr`+`blk->value` 建立 memdesc（**type=1/7 的实际语义**） |
| kgsl_hfi.c:695-780 | `hfi_start`：强制 read=write（705-717）；`hfi_verify_fw_version`——`ver.core!=0` 直接返回（627-629，因 DTCM 已读）；DCVS v1/v2 按 hfi major（732-735，v2 含 acd=0xFFFFFFFF：483-508）；BW 表（739）；major≥2 发 ECP/LM feature ctrl + ACD + **CORE_FW_START**（750-772） |
| kgsl_hfi.c:807-817 | `H2F_MSG_GX_BW_PERF_VOTE` 入口 |
| kgsl_gmu.c:492-543 | `gmu_dcvs_set`：**换频只发 HFI GX_BW_PERF_VOTE，不碰 OOB**（543） |
| kgsl_gmu.c:1661-1693 | `gmu_start`：`hfi_start` 失败 → `gmu_core_snapshot`（1692） |
| adreno.c:2132 / 2147 / 2329 | GX 上电周期：`adreno_deassert_gbif_halt`（2132）→ `gmu_core_dev_oob_set(oob_gpu)`（2147）→（失败路径）`oob_clear(oob_gpu)`（2329） |
| adreno.c:3385-3400 | `adreno_gmu_clear_and_unmask_irqs`：GMU2HOST mask=`~HFI_IRQ_MASK`（3397-3398），AO mask=`~GMU_AO_INT_MASK` |
| kgsl_hfi.h:53-59 | `HFI_IRQ_MASK = BIT1\|BIT2\|BIT15`（msm 的 CM3_FAULT 位号是 15；kit 用 bit23=0x00800000） |
| kgsl_hfi.h:122-145 | `hfi_queue_header`：read_index=[10]、write_index=[11] —— 与 kit `valid()` 取 v[10]/v[11]（AdrenoHfi.c:41-42）**一致** |
| kernel_devicetree/qcom/kona-gpu.dtsi:56 | dagu（SM8250）`qcom,chipid=0x06050000`（kona-v2 为 0x06050001，:49）；kit 常量 `A650_GMU_CHIP_ID=0x06050002`（A650Gmu.h:23，pipa 的） |

---

## 2. 三分类对照

### A. 他们有我们没有（缺口）

| # | 参考/msm 有什么 | 证据 | 我们现状 |
|---|---|---|---|
| 1 | FW_INIT 超时后读 **DTCM breadcrumb 0x3FDC**（固件 crash 现场） | adreno_a6xx_gmu.c:398-402；固件自身 prealloc 声明该区（a650_gmu.bin rec5 `addr=0x10007FDC value=0x24`，实测 bin 头部） | WaitFwInit 失败只 dump SMMU 4 寄存器（A650GmuColdStart.cpp:522-532），无 DTCM breadcrumb |
| 2 | 失败路径 `gmu_core_snapshot()`（ITCM/DTCM/寄存器全景快照） | adreno.c:2153/2162、kgsl_gmu.c:1692 | 只有 `DumpSmmuFault` + 零星日志 |
| 3 | `load_gmu_version_info` 读 5 个版本字（core/core_dev/pwr/pwr_dev/hfi） | adreno_a6xx_gmu.c:1027-1036 | 只读 DTCM+0xFF8（A650GmuColdStart.cpp:455），pwr/hfi 版本缺失（hfi major 决定 DCVS v1/v2 选择的依据在我们侧被固定为 v2） |
| 4 | **GMU idle/slumber 全路径**：`a6xx_gmu_notify_slumber`（PREPARE_SLUMBER HFI、`POWER_COUNTER_ENABLE=0`、`AO_AHB_FENCE_CTRL=0`）、`oob_boot_slumber`、`gmu_stop` | adreno_a6xx_gmu.c:1294-1346、875-890、kgsl_gmu.c:1687 | 无任何 slumber/idle 转换；`OobSet(false)` 是唯一的"关 GX"入口且语义不符（issue 6） |
| 5 | 换频（DCVS）独立通道：`gmu_dcvs_set` 只发 HFI vote 不碰 OOB | kgsl_gmu.c:492-543 | 无换频通道；kit 的 `A650GmuSetFreq`（A650Gmu.c:334-353）未接线；`PowerGx` 死代码 |
| 6 | HFI ECP/LM feature ctrl 消息（major≥2 时） | kgsl_hfi.c:750-758 | 未发送（dagu 未启用 ECP/LM，当前无害） |
| 7 | 参考有第 5 区 debug 区（0x60400000）及独立 SMMU 上下文管理 | NativeAdrenoGmuMemory.cpp:6-8、NativeAdrenoGmuContext.cpp | 我们只有 4 区（A650Memory.cpp:11-18），debug 区缺失（当前固件未用） |

### B. 我们做了但方式不同（可接受/需记录）

| # | 差异点 | 我方证据 | 参考/msm 证据 |
|---|---|---|---|
| 1 | 冷启动不做 GBIF_HALT 清除，推迟到 CP hwInit（GX 上电后） | A650GmuColdStart.cpp:499-505 注释、A650Cp.cpp:222-223 | msm 在 `a6xx_gmu_start` 提前清（adreno_a6xx_gmu.c:378-380）；参考同样在 GX 后清（GpuProbe.cpp:631-632）——**与参考一致、与 msm 不同**；真机已验证 |
| 2 | 冷启动执行 RSC stop（REQ=1）与 wake（REQ=BIT(1)）握手 | A650GmuColdStart.cpp:276-283、309-325 | msm 冷启动不执行两者（`a6xx_rpmh_power_on_gpu` 早退：adreno_a6xx_gmu.c:432-435；`a6xx_gmu_fw_start` COLD 分支只有 ucode 装载：1066-1072）。文件内注释块自相矛盾（285-295 先论证"不应做"，300-308 再引用参考"做了所以做"） |
| 3 | chipid 压缩：4-bit minor/patch 移位（speedbin 被丢弃） | A650GmuColdStart.cpp:420-421 → 0x06050000 | msm 用 8-bit 宏 `ADRENO_CHIPID_MINOR/PATCH`（adreno.h:37-39）→ 0x06055200。喂给 HFI_SFR 的值不同；双方各自真机验证可用（inference：该寄存器仅作固件识别/日志，不参与执行路径） |
| 4 | HFI 队列表初始化：整表清零+置头（含 v[6..8]=1） | AdrenoHfi.c:48-60 | msm `hfi_start` 强制 read=write 后校验（kgsl_hfi.c:705-717）。队列头布局 read=[10]/write=[11] 与 msm `hfi_queue_header`（kgsl_hfi.h:132-145）一致 |
| 5 | HFI 启动 limits `{100,10,100000,1000000}` | A650GmuAdapter.cpp:198-201 | 参考 `{1000,100,50000,2000000}`（GpuProbe.cpp:341）；msm 每命令等待 100ms 级。我们每命令 100 次×10µs≈1ms 轮询窗口更紧（真机已过，属余量差异） |
| 6 | 性能/BW 表数据：cmd-db 快照硬编码 | A650PlatformData.cpp:59-91 | 参考运行时查 cmd-db（GpuProbe.cpp:330-335）；msm 从 DT opp-table + cmd-db 建表。若 AOP/cmd-db 更新，快照会过期 |
| 7 | GMU 内存区 CPU 视图用 `kIOMapInhibitCache` | A650Memory.cpp:39-40 | 参考用 WC（GpuProbe.cpp:305）。我们注释已记录 WC 读回不可靠的实测教训，属有据的偏离 |
| 8 | FALNEXT_INTF=1 额外写入 | A650GmuColdStart.cpp:296 | msm 只写 FAL_INTF（veto_fal10 条件，adreno_a6xx_gmu.c:1058-1060；a650 veto_fal10=true，adreno-gpulist.h:1221-1248）；msm 全树无 FALNEXT 写入 |
| 9 | HFI 版本消息缺失 | AdrenoHfiStartup.c:81 起第一个消息是 Performance(4) | msm `hfi_verify_fw_version` 因 `ver.core!=0`（DTCM 已读）直接跳过版本消息（kgsl_hfi.c:627-629）——**效果等价** |
| 10 | 冷启动做逐字读回校验 + 双 dsb | A650GmuColdStart.cpp:375-386 | msm `load_gmu_fw` 无读回（adreno_a6xx_gmu.c:540-584）；属增强 |

### C. 我们做错了（需修）

| # | 问题 | 严重度 |
|---|---|---|
| 1 | `WaitFwInit` 忽略入参 `timeout_us`（`(void)timeout_us`），实际预算恒为 100×≥100µs≈10ms，而调用方传 100ms、msm 用 100ms | P1 |
| 2 | AHB_FENCE_RANGE_0 写入 0x802800A0，与 msm 0x80A008A0 及自己注释引用的 vendor 值不符 | P1 |
| 3 | 固件块表 type=1/7 语义未实现 + 区域硬编码双份 + 越界记录静默丢弃 | P2 |
| 4 | GX 上电捆绑 vote+OOB（fix149 已知缺陷模式），且 `OobSet` 与 kit `A650GmuPowerGx` 的 ddr vote 语义不一致 | P2 |
| 5 | `OobSet(false)` 写错寄存器/语义（与 msm `a6xx_gmu_oob_clear` 不符），注释与 msm 源码矛盾 | P3 |
| 6 | `GMU2HOST_INTR_MASK` 掩码位与 msm 位表不同（bit23 vs bit1/2/15）；接 GIC 前需对齐 | P3 |
| 7 | 死代码/冗余/错误注释一批（LoadAndStartHfi、PowerGx、ColdStart、CleanRegion、三元恒等赋值、`SptpracEnable` 注释理由错误） | P3 |
| 8 | `Poll` 无挂钟上限与时钟单调校验（kit 的 poll 有 10ms 上限 + now_us 校验：A650Gmu.c:60-79） | P3 |

---

## 3. top_issues（按严重度 P0→P3）

> 未发现 P0（会导致当前已验证链路崩溃/数据破坏的确定 bug）。真机事实（fw_init=0x100 → GX → CP，共享上下文 §5）与代码路径一致。

### P1-1 固件启动超时参数被静默丢弃，实际超时 10ms 而非 100ms
- code_fact：`A650GmuColdStart.cpp:489` `(void)timeout_us;`；`A650GmuColdStart.cpp:83` `kPollBudget=100`；`Poll`（199-217）每轮 `DelayUs(100)`。
- code_fact：调用方传 `WaitFwInit(100000)`（A650GmuAdapter.cpp:229），语义是 100ms。
- code_fact：msm `GMU_START_TIMEOUT 100 /* ms */`（adreno_a6xx_gmu.c:292），`timed_poll_check(..., GMU_START_TIMEOUT, ...)`（393-396）。
- inference：时钟爬坡慢/首次冷启动抖动时，10ms 预算比 msm 小一个数量级，会在固件本可正常启动时误判失败并触发 `ResetAfterFailure`（157-165）。
- 修复方向：把 `timeout_us` 换算成预算或改为挂钟截止（复用 `KitNowUs`），与 msm 100ms 对齐。

### P1-2 AHB_FENCE_RANGE_0 程序值 0x802800A0，与 msm（0x80A008A0）及自己注释引用的 vendor 立即数不符
- code_fact：`A650GmuColdStart.cpp:77` `kFenceRange = (1u<<31)|(0xau<<18)|0xa0u` = 0x802800A0；写入 `BootCm3` 的 regs[]（422-431）。
- code_fact：`:76` 注释写"vendor 二进制确认立即数 **0x80A008A0**"；msm `GMU_FENCE_RANGE_MASK`（adreno_a6xx_gmu.c:1024）= 0x80A008A0。
- code_fact：kit 同错（A650Gmu.c:26 定义相同表达式），即参考项目真机也在跑 0x802800A0（inference：该差值（bit23/19/5，XOR=0x00880020）落在 fence 范围字段，当前无 IFPC/slumber，无可见影响）。
- 处置：注释与代码必须自洽；按 msm/注释改为 0x80A008A0 前需真机回归（当前值已在真机工作，改动有风险但方向正确）。

### P2-1 GMU 启动失败诊断缺失：不读 DTCM breadcrumb、无快照
- code_fact：msm 在 FW_INIT 超时时读 `DTCM_START + 0x3FDC` 并打印（adreno_a6xx_gmu.c:398-402）；失败路径 `gmu_core_snapshot`（adreno.c:2153/2162、kgsl_gmu.c:1692）。
- code_fact：我们失败路径只有 `fw_init_result_` 日志 + `DumpSmmuFault`（A650GmuColdStart.cpp:522-532），`DumpSmmuFault` 仅 4 个寄存器（469-485）。
- code_fact：固件镜像自带的第 5 条 prealloc 声明正是 breadcrumb 区（a650_gmu.bin rec5 `addr=0x10007FDC value=0x24`，本审计实测 bin 头部），证明该区是固件崩溃协议的一部分。
- 影响：下一次真机启动失败时无法区分"总线死/SMMU 翻译失败/固件崩溃在哪一步"，只能靠 SMMU FAR。

### P2-2 固件块表解析不完整：type=1/7 语义被丢弃、区域表硬编码双份、越界记录静默丢弃
- code_fact：msm 定义 `GMU_BLK_TYPE_PREALLOC_REQ=1`、`GMU_BLK_TYPE_PREALLOC_PERSIST_REQ=7`（kgsl_gmu.h:67-74），`gmu_prealloc_req` 用 `addr`+`value` 建 memdesc（kgsl_gmu.c:430-453）。
- code_fact：kit `PlanGmu` 读入 type/value 但从不消费（AdrenoFirmware.c:49-53）；零长记录 `region_identifier=UINT32_MAX`。
- code_fact：`BuildFilteredFirmware` 丢弃固件自带 9 条零长声明（含 1 条 type=7 PERSIST），合成 4 条硬编码 type=1 记录（A650GmuAdapter.cpp:110-152）；实测 `package/Gpu/firmware/a650_gmu.bin` 头部 = 8×type1 + 1×type7 声明、7 条 payload、16 条记录全部落在 4 区域内。
- code_fact：区域表在 A650GmuAdapter.cpp:110-116 与 A650GmuColdStart.cpp:180-184 双份硬编码；kit 的 `A650GmuBuildRegions`（按 type=1+value 解析声明）在 package/Gpu 中**零调用方**。
- inference：当前固件图像恰好全部落在 4 区域内（实测 0 dropped），所以能工作；一旦固件更新新增区域，filter 会**静默丢弃**（A650GmuAdapter.cpp:135-145 的 keep 逻辑）而不是像 PlanGmu 对原始图像那样报 `Unmapped`——把可检测错误转成无诊断的启动挂死。
- 处置：删除 filter 或让它用 `A650GmuBuildRegions` 派生区域表；保留原始声明语义（至少校验固件声明 == 硬编码表，不一致即报错）。

### P2-3 GX 上电捆绑 HFI vote + OOB 握手（fix149 模式），换频通道完全缺失
- code_fact：msm 分离两者：电源转换走 `oob_set(oob_gpu)`（adreno.c:2147），换频走 `gmu_dcvs_set` 纯 HFI vote（kgsl_gmu.c:492-543）。
- code_fact：kit 记录捆绑版 `A650GmuPowerGx` 在"GX 已上电换频"时 OOB ack 永不到达、超时（A650Gmu.c:334-341 fix149 注释），并为此新增 vote-only 的 `A650GmuSetFreq`。
- code_fact：我们的 `OobSet(true)` 重实现的就是捆绑逻辑（vote 于 698-703，OOB 于 730-752）；`PowerGx`（A650GmuAdapter.cpp:275-279）无调用方；`A650GmuSetFreq` 未接线。当前唯一 GX 上电点是 `GpuDevice.cpp:185` `OobSet(true)`。
- code_fact：`OobSet` 的 vote 硬编码 `{1,perf,0}`（A650GmuColdStart.cpp:698），而 kit 用 `A650GmuDdrVote?1:0`（A650Gmu.c:296）——同一设备两套 GX 路径语义不一致。
- inference：上下文 §5 的"SetPriority 只记账"意味着换频尚未接入；一旦接入并复用 OobSet/PowerGx，必踩 fix149 超时。正确形态：GX 上电 = OobSet(或 kit PowerGx)，换频 = A650GmuSetFreq。

### P3-1 OobSet(false) 写错寄存器语义 + 注释与 msm 矛盾（当前死代码）
- code_fact：msm `a6xx_gmu_oob_clear` 写 **HOST2GMU_INTR_SET** clear=`BIT(31-2r)`（adreno_a6xx_gmu.c:653-659）；我们写 **GMU2HOST_INTR_CLR** BIT31（A650GmuColdStart.cpp:679）。
- code_fact：:679 上方注释"kernel 的 oob_clear 只清 GMU2HOST 的 check 位"与 msm 源码直接矛盾。
- code_fact：`OobSet(false)` 无任何调用方（package/Gpu 内 grep 仅 GpuDevice.cpp:185 `OobSet(true)`）——错误语义目前无运行时影响，但复活此分支前必须修。

### P3-2 GMU2HOST_INTR_MASK 位表与 msm 不同
- code_fact：我们写 `~kCm3Fatal = ~0x00800000`（A650GmuColdStart.cpp:611-612），只解掩 bit23。
- code_fact：msm 写 `~HFI_IRQ_MASK = ~(BIT1|BIT2|BIT15)`（kgsl_hfi.h:53-59 → adreno.c:3397-3399），解掩 bits 1/2/15。
- inference：当前轮询驱动（上下文 §5 无 GIC 接线）不受影响；接 GIC SPI 前必须按 a6xx_gmu.xml 实际位表对齐，否则 CM3 fault/HFI 队列中断不会到达。

### P3-3 死代码与冗余
- code_fact：`LoadAndStartHfi`（A650GmuAdapter.cpp:253-262）、`PowerGx`（:275-279）、`CleanRegion`（:265-273）、`ColdStart()`（A650GmuAdapter.h:56）在 package/Gpu 内无调用方（grep 证实；生产链路只走 StartColdBoot+OobSet，GpuDevice.cpp:182-185）。
- code_fact：`dev_.io.bytes[i] = cfg->firmware_bytes ? 0u : 0u;` 三元两分支同为 0u（A650GmuAdapter.cpp:181）。
- code_fact：`:185` 注释"all four slots"错误——`A650GmuWindows==3`（A650Gmu.h:18），validate 三槽（A650Gmu.c:93-95）。
- code_fact：`KitNowUs`（A650GmuAdapter.cpp:52）与 `HfiNow`（A650GmuColdStart.cpp:620-624）重复实现同一换算。
- code_fact：`SptpracEnable` 注释理由错误：msm 在 `idle_level < GPU_HW_SPTP_PC` 时会调用 `a6xx_gmu_sptprac_enable`（adreno_a6xx_gmu.c:1154-1158），是函数内 `gpmu_isenabled` 检查（769-771）使 a650 返回 0；结论（不操作）恰好正确，理由错了。

### P3-4 Poll 无挂钟上限与时钟单调校验
- code_fact：我们的 `Poll`（A650GmuColdStart.cpp:199-217）只按迭代计数；kit 的 `poll` 有 10ms 挂钟上限与 `now<last` 单调校验（A650Gmu.c:60-79）。
- inference：若 `DelayUs` 被裁剪（如某天走 A650Io 空实现基类路径），我们的轮询会变成忙转；kit 版本免疫此问题。

---

## 4. missing_nodes（方向③：GPU 与系统结构衔接缺失的节点）

1. **GMU 启动失败诊断节点**：DTCM breadcrumb（0x3FDC）读取 + ITCM/DTCM/寄存器快照（对照 msm `gmu_core_snapshot`，adreno.c:2153；breadcrumb 见 adreno_a6xx_gmu.c:398-402）。挂在 `WaitFwInit`/`HfiCtrlInit` 失败路径。
2. **GMU 版本信息节点**：读齐 DTCM 0xFF8-0xFFC 五个版本字（adreno_a6xx_gmu.c:1027-1036），并据此做 DCVS v1/v2 与 HFI major 分支决策（kgsl_hfi.c:732-735），替代目前"固定 v2"的假设。
3. **GMU 频率/带宽控制节点（DCVS）**：vote-only 换频通道（对照 kgsl_gmu.c:492-543 与 kit `A650GmuSetFreq`），供 SetPriority/负载感知调用；与 OOB 上电握手分离（fix149）。
4. **GMU idle/主动关电节点**：`PREPARE_SLUMBER` HFI 消息、`POWER_COUNTER_ENABLE` 开关、`AO_AHB_FENCE_CTRL` 管理、`oob_boot_slumber` 路径（adreno_a6xx_gmu.c:1294-1346、875-890）；当前无任何 IFPC/slumber 骨架，长跑功耗路径为空。
5. **GMU2HOST 中断接线前置**：真中断接入（GIC SPI）前必须先把 GMU2HOST/AO 掩码位表与 a6xx_gmu.xml 对齐（当前 bit23 与 msm bit1/2/15 不一致，P3-2）。
6. **GMU 固件块表一致性校验节点**：用 `A650GmuBuildRegions`（或对等解析）在启动时校验"固件声明的区域 == 硬编码区域表"，不一致即失败（把 P2-2 的静默丢弃转成显式错误）。
7. **GMU 内存第 5 区（debug 区）**：参考有五区（NativeAdrenoGmuMemory.cpp:6-8），debug 区当前缺失；若固件/调试需要 0x60400000 映射即缺。

---

## 5. 附：本审计亲自核实过的正向事实（防误伤）

- RPMH_CTRL votes 0xF11 == msm `RPMH_ENABLE_MASK`（kgsl_gmu.h:47-53 / A650GmuColdStart.cpp:78）✓
- `CM3_BOOT_CONFIG=2` == msm `TCM_BOOT`（kgsl_gmu.h:128-134）✓
- `CM3_CFG=0x4052` == msm（adreno_a6xx_gmu.c:1117）✓
- boot 寄存器序列（FW_INIT=0/QTBL/CM3_CFG/HFI_SFR/PWR_COL_CP_MSG）与 msm a6xx_gmu_fw_start（1102-1136）同序 ✓
- AO mask `~0x29` == msm `~GMU_AO_INT_MASK`（kgsl_gmu.h:28-32）✓
- HFI 队列头 read=[10]/write=[11] 与 msm `hfi_queue_header` 一致（kgsl_hfi.h:132-145 / AdrenoHfi.c:41-42）✓
- 消息序 Performance(4,v2 含 acd=0xFFFFFFFF)→Bandwidth(3)→CoreStart(14)→Start(10) 与 msm hfi_start 兼容（kgsl_hfi.c:732-772）；版本消息缺席因 `ver.core!=0` 在 msm 同样跳过（627-629）✓
- OOB GPU 位（set BIT30/ack BIT31）== msm `oob_gpu`(req0) 的 `BIT(30-0)`/`BIT(31-0)`（adreno_a6xx_gmu.c:604-605）✓
- GX 判据 `SPTPRAC_PWR_CLK_STATUS & 0xc0 == 0` == msm `is_on()`（adreno_a6xx_gmu.c:868-871）✓
- RSC/PDC ucode 常量与 msm a650 分支逐字一致（adreno_a6xx_gmu.c:90-131 / A650GmuColdStart.cpp:249-270）✓
- `SptpracEnable` 空操作 == msm a650 运行期行为（gpmu 检查短路，769-771）✓
- HFI 队列 16 KiB == kit 强制 `bytes!=16384` 拒收（AdrenoHfi.c:56）与 msm `HFI_QUEUE_SIZE`（参考实现）✓
