# GPU 包的外部依赖清单与移植计划（2026-12-03）

## 约束（用户明确）

> 我们的GPU驱动，必须全部写到 `UniXNU-dagu/package/Gpu`，不许外部依赖 feed 之类的仓库；
> 可以参考 `UniXNU-sm8250-common-a7c5a8ff`，将实现**合理移植**到我们的架构中；
> 遇到这样调用外部仓库的问题，提醒用户。

## 一、现状：3 处外部依赖

### 1. soc feed kit `Sm8250Platform`（`out/feeds/UniXNU-sm8250-common-a7c5a8ff/kits/`）

| 文件 | 行数 | 我们实际调用的符号 | 使用位置 |
|---|---|---|---|
| `A650Gmu.c` | 396 | `A650GmuBuildStartup` | `gmu/A650GmuAdapter.cpp`（构造启动性能/BW 表） |
| | | `A650GmuLoadAndStartHfi` | 阶段机 `GmuLoadHfi`（**死路径**） |
| | | `A650GmuPowerGx` | 阶段机 `GxPower`（**死路径，且已知会卡死**） |
| `A650GmuPower.c` | 441 | `A650GmuClocksEnable` | `power/A650Power.cpp`（GMU 时钟 mode 6） |
| | | `A650GpuCommandDbParse`、`A650GpuBringup` | 间接（mode 3/5/6 序列） |
| `A650GmuRegions.c` | 91 | 无 | 编进归档但无人调用 |

### 2. AdrenoFirmware kit（`UniXNU/kits/AdrenoFirmware/`）

| 文件 | 行数 | 调用的符号 | 使用位置 |
|---|---|---|---|
| `AdrenoHfi.c` | 115 | `AdrenoHfiInitializeStopped`、`AdrenoHfiExchange`、`AdrenoHfiSend`、`AdrenoHfiPoll` | `A650GmuAdapter`（HFI 传输 + vote） |
| `AdrenoHfiStartup.c` | 157 | `AdrenoHfiStartupRun`、`AdrenoHfiStartupValidate`、`AdrenoHfiStartupValidateServices` | 冷启动 p8 |
| `AdrenoHfiVotes.c` | 89 | `AdrenoHfiArcVotes`（经 BuildStartup 间接） | 启动表 |
| `AdrenoFirmware.c` | 69 | `AdrenoFirmwarePlanGmu` | 固件块规划（我们另有 `BuildFilteredFirmware`） |

### 3. ArmSmmu4K kit（`UniXNU/kits/ArmSmmu4K/`）

被 `SMMU_SOURCES` 编进归档，但**我们的代码一个符号都没调用**（SMMU 是手写 stage-1），`REQUIRED` 也不含它 → 纯死重。

## 二、移植计划（全部落到 package/Gpu）

原则：**移植（adapt）而不是 vendor 一份 kit 副本**——不建 `package/Gpu/kit/` 目录，按我们现有模块职责拆开，保留上游 license 头与出处注释。

| 步骤 | 目标位置（新文件或改造） | 来源 | 说明 |
|---|---|---|---|
| P1 | `power/A650PowerClock.cpp` | `A650GmuPower.c` 的 `A650GmuClocksEnable` + gdsc/branch 序列 | 改造为 `A650Power` 的成员实现，去掉 kit 的 `A650GpuIo` 回调，直接用 `GpuIo` |
| P2 | `power/A650CmdDb.cpp` | `A650GpuCommandDbParse` | 独立解析器，输入 cmd-db blob，输出 gfx/mx/cx + BCM |
| P3 | `gmu/A650HfiTransport.cpp/.h` | `AdrenoHfi.c`（115 行） | 保留 `valid()` 的严格校验语义（我们是踩着它定位 Corrupt 的） |
| P4 | `gmu/A650HfiStartup.cpp/.h` | `AdrenoHfiStartup.c`（157 行） | stage 枚举与编码表逐条照搬，改成我们的类 |
| P5 | `gmu/A650HfiVotes.cpp` | `AdrenoHfiVotes.c`（89 行） | ARC 投票计算 |
| P6 | `gmu/A650StartupTables.cpp` | `A650GmuBuildStartup` | 与 P5 合并成"启动表构造" |
| P7 | `gmu/A650FirmwarePlan.cpp` | `AdrenoFirmwarePlanGmu` | 可只保留校验部分（块规划我们已有 `BuildFilteredFirmware`） |
| P8 | 构建脚本 | `build-dagu-a650-gmu.py`、`build-dagu-gpu-kernel.py` | 删除 `KIT_SOURCES`/`ADRENO_SOURCES`/`SMMU_SOURCES` 与 `a650_kit()`/`unixnu_root()` 解析，去掉 `-I` 外部路径；`REQUIRED` 收缩到我们自己的符号 |

预计移植量 ≈ 1100 行（含改造），分 8 步，每步可独立构建验证。

## 三、风险与注意

1. **License**：kit 是 BSD-2-Clause-Patent / MIT，移植时必须保留版权头并注明"adapted from"。不能整段抄却不署名。
2. **行为一致性**：这些代码当前是"真机跑通"的一部分，移植期必须逐个符号对照，任何语义偏差都会重现已经踩过的坑（尤其 HFI 的 `valid()` 校验与 barrier 位置、power 序列的轮询预算）。
3. **阶段机死重顺带清理**：`A650GmuLoadAndStartHfi`/`PowerGx` 的唯一调用者是已死的阶段机；收敛阶段机后这两个依赖自然消失。
4. **与旧决策的冲突**：此前用户要求"kit 只能从 feed 只读解析、不要 vendor 到 package/Gpu/kit"（当时删掉过我塞的 `kit/` 目录）。本次要求是**全部本地化**，因此采用"按模块移植"而非"整目录拷贝"，两者不冲突；但这是一个方向性变化，已向用户确认。
5. **固件**：`a650_gmu.bin`/`a650_sqe.fw` 已在 `package/Gpu/firmware/`（gitignored），属于设备侧二进制，不受此约束影响。

## 四、执行顺序建议

先 P1+P2（电源/时钟与 cmd-db，最小、最独立，能立刻去掉 `A650GmuPower.c`），
再 P3+P4（HFI 传输与协议，最大收益：把 `AdrenoFirmware` 依赖也去掉），
最后 P5–P8（启动表、固件规划、构建脚本收尾）。
