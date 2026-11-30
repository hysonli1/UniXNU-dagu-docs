# GMU cold start 实施计划（A650 / SM8250-AC）

更新：2026-11-30 23:50
目标：让 A650 的 GMU 用**真实固件**完成 cold start，HFI 队列就绪，GX 可上电，并把 `Adreno650GpuService` 的 stage 4（gmu-cold-start）接到 kit，最终 `publish` 出 GPU 服务。
边界：本计划**不包含** AGX/Metal 用户态驱动；它是 WindowServer 能用 Metal 的前置条件，但不是全部。

## 0. 现状（起点）

- kit 已有完整实现：`A650GmuLoadAndStartHfi`（phase 1–7/61–69）、`A650GmuColdStart`（HFI 协议）、`A650GmuPowerGx`，且 `tests/` 有 host 测试；
- 平台侧 `DaguA650Platform.cpp` 已把 **CX 上电、GPUCC 时钟、SMMU 上下文、四块内存区、AHB fence** 做到真机可写并读回验证；
- 真机唯一一次 reach 到 `A650GmuLoadAndStartHfi` 的记录：**phase 69 Timeout**，但用的是 `dagu-a650-stub=2`（micro 固件），本来就不会写 `FW_INIT_RESULT`，所以**不能证明真实固件失败**；
- `Adreno650GpuService` 9 阶段仍是 `shell: not run`，stage 4 未接 kit。

## 1. 前置条件（已满足，不重复做）

| 条件 | 证据 |
|---|---|
| GPU/GMU/RSCC/PDC 窗口映射 | `M2 bases core=0x3d6a000 rscc=0x3de0000 pdc=0xb290000 gpu=0x3d00000 smmu=0x3da0000` |
| CX GDSC 上电 | `cx_gdscr=0xf8222000`（`pwr_on=1 sw_collapse=0`） |
| GMU 时钟/AHB | `gmu_clk enable=1 clk_off=0`，`GPU_CC_AHB_CLK=0x1` |
| GMU 寄存器可读 | `CM3_SYSRESET=0xad05f433` |
| SMMU 上下文/TBU | `smmu_scr0=0x00260406`，ECATS/TTBR0 探测完成 |
| 四块区域 | icache `0xd2a89000` `0xffc000`；dummy `0xd2a38000` `0x1000`；log `0xd3a85000` `0x4000`；hfi `0xd3a89000` `0x4000`，自检通过 |
| AHB fence | 已切 allow mode 并读回 0 |

## 2. 分阶段计划

### P0 基线固件与取证（0.5 天）

1. 把 `board.toml` 的 `dagu-a650-stub` 改为 **0**（真固件）。第一次**不加 `bp`**：让超时路径自己把 `fw_init/phase/fault` 打印出来；若机器直接挂死（无输出），再加 `dagu-a650-bp=69` 二分定位；
   - 注意：boot args 里已有 `dagu-a650-stub=2`，直接追加同名参数可能不覆盖；**改 board.toml 后重建 payload+bootimg**，并确认日志 `stub=0`。
2. 构建：`EXTRA_KERNEL_ARGS="smp=0" bash _work/tools/build/build-all.sh kernel-boot`；
3. 启动后抓 `msgbuf`，保存到 `gen/bootlog/`；若 spin，记录最后一行 `phase=` 与屏幕现象；
4. 同时保存 `dagu-a650-dump=1` 的一次启动（只读 SMMU/TBU 状态）作为对照。

**验收**：日志出现 `dagu-a650: phase=69 write_attempts=... fw_init=... hfi=...`，且明确 `stub=0`。

### P1 真实固件首次冷启动（1–3 天）

目的：拿到真实固件在 phase 69 的寄存器现场，区分“没跑到”“跑飞”“等错位”。

1. 先跑一次无 `bp` 的 timeout 路径（失败后 kit 会打印寄存器现场）；若挂死，再 `bp=69` 停在等 `FW_INIT_RESULT` 前。需要记录：
   - `CM3_FW_INIT_RESULT` / `CM3_CFG` / `CM3_FW_VERSION` / `CM3_SYSRESET`；
   - `GMU_AO_*`、`GMU_CM3_*` fault 寄存器；
   - `SPTPRAC_PWR_CLK_STATUS`；
   - icache/dummy 区内容（确认固件块是否真的写进内存）。
2. 判定矩阵：
   | 现象 | 含义 | 下一步 |
   |---|---|---|
   | `fw_init` 变成 `0x100` | 固件已跑，只是轮询配置不对 | 检查 poll mask/超时，进 P3 |
   | `fw_init` 仍 0，`cm3_fault!=0` | CM3 异常 | 查 fault 地址/PC，回 P2 |
   | `fw_init` 仍 0，无 fault，`FW_VERSION` 为随机 | 固件没取到/没执行 | 查 ITCM/icache 写入与 reset 释放，P2 |
   | 直接 spin/挂死 | AHB 或内存路径问题 | 用 `bypass/fault/stub` 开关二分，P2 |
3. 每次只改一个变量（`stub`、`bypass`、`fault`、`bp`），记录到 `notes.md`。

**验收**：`fw_init=0x100` 或明确 fault 现场。

### P2 修正启动序列（1–3 天，仅在 P1 未通过时）

按 Linux v6.6 `a6xx_gmu.c` 的 `a6xx_gmu_fw_start` 顺序逐项对照 kit 的 phase：

1. FAL 接口使能 / register retention；
2. RSC wake（`RSC_CTRL`/`RSCC_CTRL` 握手）；
3. 固件块写入：ITCM、DTCM、icache region（**clean dcache**，GMU 不 snoop）；
4. `FW_INIT` 地址、`BOOT` 寄存器、`CM3_CFG`；
5. `a6xx_gmu_power_config`（`GMU_PWR_*`）；
6. `a6xx_gmu_start`（`CM3_SYSRESET` 释放）；
7. 逐 phase 加 `bp`，确保每步可停、可断电恢复。

**验收**：`fw_init=0x100`，`firmware_ready=1`。

### P3 HFI 就绪 + `A650GmuColdStart`（2–5 天）

1. `A650GmuLoadAndStartHfi` 成功后，HFI 队列应可通信（`hfi_ready=1`）；
2. `A650GmuColdStart` 需要 `AdrenoHfiStartupConfig`：
   - 来源：AOP command DB 的 gfx/mx/cx OPP 表与 BCM 地址；
   - 若 AOP 不可用：用 DTS `gpu-opp-table_v2`（305–670 MHz）+ 已记录的 BCM 地址（`mc0/sh0/acv/cn0`）内嵌构建；
3. 调用 `A650GmuBuildStartup()` → `A650GmuColdStart()`；
4. 失败时按返回的 `protocol_status` 分类（clock/timeout/platform fault）。

**验收**：`A650GmuColdStart -> Success`，HFI ack 全收到，`GMU2HOST` 中断已清/只留 CM3 fatal。

### P4 GX 上电 + 服务发布（2–4 天）

1. `A650GmuPowerGx(perf=1..7)`：发 GX_BW_PERF_VOTE，等待 `SPTPRAC_PWR_CLK_STATUS` 的 GX 位；
2. 把 `Adreno650GpuService` 的 stage 4 从 `shell` 改为调用 kit（stage 1/2/3 复用平台已完成的能力）；
3. stage 9 `publish`：注册 IOService、设置必要属性（含 GPU 相关）；
4. 验收日志：
   - `DAGU-ADRENO: service: stage 4 gmu-cold-start ... started=1`
   - `DAGU-ADRENO: service: 9 stages walked, started=1`
   - `A650GmuPowerGx` 的 `gx_on=1`

### P5 稳定性与回归（3–5 天）

1. 冷启动连续 20 次（含断电重启），统计失败率；
2. 故障注入回归：`stub=1/2`、`bypass=1`、`fault=1`、`bp` 全部应可恢复（spin 后断电）；
3. 与显示模块联动：GPU 服务 publish 后，重跑 `boot-canoaccel3` 同款镜像，确认 `CAMetalContextCreate` 是否前进（预期仍会停在 AGX/Metal 缺失，但应不再是“服务不存在”）。

## 3. 风险与回滚

| 风险 | 规避 |
|---|---|
| 真固件启动挂死整机 | 全程 `bp` 停在关键 phase；spin 后断电，不改分区 |
| 电源/时钟写导致硬挂（历史 commit 006abfb） | M4/M5 现已读回验证，保持现有顺序；每次只动一个写 |
| SMMU 映射错误导致固件取指 fault | 先用 `bypass/fault` 二分，确认“取指 vs 数据”路径 |
| AOP 表拿不到 | 内嵌 DTS OPP + 现有 BCM 地址，先跑通协议 |
| 固件签名/ZAP | GMU 固件不需要 ZAP；ZAP 属于 CP 阶段（stage 5），在本计划 publish 之后 |
| 时间被“GPU 服务 publish”误判为完成 | 明确：本计划只到 publish；Metal/AGX 仍是下一个独立项目 |

## 4. 交付物

- `modules/gpu/notes.md`：每次启动的寄存器现场、变量矩阵、结论；
- 阶段补丁（不提交，功能验证后再整理）：`dagu-a650-stub=0` 的 board 改动、断点配置、P2/P3/P4 代码；
- 验收日志归档到 `gen/bootlog/` 与 `gen/img/`（带 sha256）。

## 5. 工作量

P0 0.5 天；P1 1–3 天；P2 1–3 天（条件）；P3 2–5 天；P4 2–4 天；P5 3–5 天。**合计约 1.5–3 周**，不含 AGX/Metal。
