# `package/drivers/Sensors/` — 传感器 Hub 架构与工作拆解（权威设计底账）

> 状态：
> - **P0-1..P0-3 ✅ v11b 验收**（电量/PMIC/电源上报已于 2026-12-17 四层重构迁至 `package/drivers/Power/battery/`）；
> - **S0–S3-2 ✅ 全栈实机验收通过（2026-12-18）**：AP 直连 TSENS0/1（25 路）、PM8150x ADC5（9 路）、NORTH/WEST 4 路霍尔、ALS `CoreBrightness` 自动亮度桥，以及 **SLPI PAS-12 + FastRPC 反向 `apps_std` + Qualcomm SEE 5 颗物理传感器开机 6 s 异步自启**（LSM6DSO 加速度/陀螺仪、AK0991x 磁力计、TCS3701 前置光感、BU27030 后置光感），直喂 `DaguSensorHub` / HID / 22 个 `HWMonitor` 节点 / `web-diag`，与 Audio ADSP 共存零回归；
> - **架构重构 ✅ 已实机验收（`6047110` / `fddedb2`，`boot-sensors-refactor-20261218-1157.img`）**：抽离共享 `DaguHidStage.h`，拆出 `DaguSlpi{Boot,Transport,See,Probe}`，新增 15 s 存活看门狗，空闲唤醒降 ~90%；
> - **全链路降频与 HID 静置死区门控 ✅ 已实机验收（`1e45e51`，`boot-sensors-throttle-20261218-1706.img`）**：`uptime=27.9 min` 全绿，`hub polls=10.0/s`、`temp=每 3.0 s`、`als=每 10 s`、静置总 HID 上报 `~59→4.89 份/s`（降 **91.7%**）、Mag `5.06 Hz`、SLPI `drop=0 err=0`；实测原厂 `sm8250_lsm6dso_0.json` 设 `min_odr=20` 使 Accel/Gyro 硬件最低跑 `26 Hz`（顺延观察项，不阻塞）。
> - 硬件与旧 P0 ABI 事实见 [`hardware/p0-facts.md`](hardware/p0-facts.md)；本文件为 `package/drivers/Sensors/` 当前权威架构、ABI 契约与分期台账（由主控 Lead 亲自维护）。

---

## 1. S0 交叉把关结论与硬红线（2026-12-17 实证冻结）

证据来源：21H461 `kernelcache.decompressed`、OS 卷 `044-76040-038.dmg` + SystemOS Cryptex `044-76034-038.dmg`（`dyld_shared_cache_arm64`）、真机 FDT `.cache/device-dump-20261201/fdt.dts`、原厂 `vmlinux.elf` + `refs/dagu/Xiaomi_Kernel_OpenSource`（4.19.157）、本仓 `kernel.macho` / `DaguHidInput.cpp` / `DaguAdspLoad.cpp`。

### 1.1 iPadOS 21H461 内核与用户态契约红线
1. **`IOHIDEventDriver` 仅支持 17 个解析组**（`IOHIDFamily.kext` debug 格式串原证）：含 `accel`、`gyro`、`orientation`（2 int）、`compass`、`temperature`、`proximity`、`vendor (primary/child)`；**明确不含 Ambient Light (ALS)、Pressure/Barometer、Humidity**。
2. **常规启动 Matching 边界**：`IOHIDEventDriver.kext` 仅认 5 组 pair（`0x0c/1`, `0x0b/1`, `0x01/6`, `0x01/7`, `0xff0c/3`）；`0x20/{0x11,0x12,0x73,0x7a,0x8b,0x8a,0x33}` 与 `0xff00/0x23` 位于 `IOHIDEventDriverSafeBoot.kext`（其中 `0x20/0x8a` 另配 `HID Built-In Orientation Driver` + `Built-In=true`）。因此新建 HID 传感器必须沿用 **Keyboard-First 描述符头 + 覆写 `PrimaryUsagePage`/`PrimaryUsage`（及 `DeviceUsagePairs`）** 方案。
3. **`kernel.macho` 链接边界**：仅通过 `scripts/dagu/dagu-gop-display.py` 的 `prove_layer()` 审计绑定了 `IOHIDDevice`（57 条符号），未导出 `IOHIDEventService` / `IOHIDEvent` 类符号，不可直接 C++ 继承 `IOHIDEventService`。但 `package/drivers/Touch/DaguHidInput.cpp:130-244` 已实机验证 **`IOHIDEventDriver`（`IOHIDEventService` 子类）的 vtable slot 198 = `dispatchEvent`**。
   - **路线 A（6 类，零新内核符号审计）**：`Accel`、`Gyro`、`Orientation`、`Compass`、`Temperature`、`Proximity` → `IOHIDDevice → IOHIDEventDriver`。
   - **路线 B（ALS + 可选 Barometer）**：挂载 `IOHIDEventDriver` 宿主以获得已注册的 `IOHIDEventService`，再经轻量审计的 `IOHIDEvent` 构造工厂 + vtable slot 198 `dispatchEvent`（并核实 `copyEvent` 槽）直出 `kIOHIDEventTypeAmbientLightSensor (12)` / `AtmosphericPressure`。
4. **ALS → `CoreBrightness` 匹配事实**：`CoreBrightness`（`CBABModuleExternal` / `CBColorModuleiOS` / `CBEDRModule` / `BLControl`）只匹配 **`DeviceUsagePage=0x20, DeviceUsage=0x41`** + **`Built-In=true`**（不看 `Transport`/`LocationID`），消费 `kIOHIDEventTypeAmbientLightSensor (12)`；`DaguBacklight.cpp` 暴露的 `AppleARMBacklight` + `IODisplayParameters` + `FadePeriod` + `backlight-control` 已完全匹配 `CoreBrightness` 契约，无需新增背光表。True Tone 另需 `0xFF00/0x04` 169 B 颜色数据（排在基础 Lux 自动亮度之后）。
5. **⚠️ `thermalmonitord` 防黑屏硬红线**：伪装机型 `J120AP` 加载 `/System/Library/ThermalMonitor/J120AP-Info.plist`（43 个温区），`heavy` 缓解档直接设 **`dtBacklight = 0`（黑屏）**、`dtGPU=0`、`dtCPU=2`。**严禁**任何 HID 温度服务的 `Product`/`matchName` 与 `J120AP`/`J121AP`/`J207AP`/`J208AP` 的任何原厂名重名（如 `PMU tdev*`、`PMU tjunc`、`PMGR SOC Die Temp Sensor*`、`ACC Temp Sensor*`、`gas gauge battery`、`Charger tbat`、`Ambient`、`SoCSkin`、`CGCenterSkin`、`FrontCameraDie`、`RearCameraDie`）。所有 dagu 温度服务必须带 **`Dagu ` 厂商前缀**，默认只进 `HWMonitor`，HID 发布受掩码位门控。
6. **Magnetometer / Barometer 预期边界**：21H461 两个罗盘插件（`AppleSPUAccCompassPlugin` 等）硬匹配 `Transport="SPU"` + `0xFF00/0x0A`；`/System/Library/HIDPlugins` 无气压插件。磁力计与气压计先在 Hub 与内核事件面就位，第三方 `CMMagnetometerData` / `CMAltimeter` 效果以真机实测为准。

### 1.2 dagu 物理传感器底账与红线
| 类别 | 器件 / 节点 | 挂载总线 / 基址 | S0 冻结事实与红线 | 落地阶段 |
|---|---|---|---|---|
| **霍尔（合盖/平板）** | GPIO 110 / 121 | AP TLMM **NORTH** (`0x0F96E000`/`0x0F979000`) | `ACTIVE_LOW` + 3 样本去抖 → `IOPMrootDomain` Clamshell | ✅ 已通 |
| **霍尔（无线充电盖）** | GPIO 136 / 138 | AP TLMM **WEST** (`0x0F188000`/`0x0F18A000`) | pull-up 输入、**不同 tile（非 NORTH）**；独立去抖，**绝不进合盖熄屏链** | S2 |
| **SoC 温感** | `tsens0@c222000` / `tsens1@c223000` | TM `0xC263000` (`0..15`) / `0xC265000` (`0..8`) | ABL 已置 `SROT+0x04` bit0；XNU 只读 `TM+0xE4`（bit3 TRDY）与 `TM+0xA0+4*sid`（bit21 valid、12-bit 补码 ×0.1°C、连读 3 次取中位）；**绝不写 SROT / 发 SCM `0x02001E05`** | S2 |
| **PMIC 热敏** | PM8150/B/L `spmi-adc5` | SPMI PPID `0x031` / `0x231` / `0x431`（Vref 1875 mV） | 复用 `DaguSpmiV5`；**须加整次转换驱动级互斥锁**（`0x42..0x46`→`0x47=0x08`→轮询 `0x08` EOC→读 `0x50/0x51`）；PM8150L `0x4D`/`0x52` DT label 互换，以 `reg` 为准 | S2 |
| **IMU / ALS / 磁力计** | LSM6DSO、TCS3701、BU27030、AK0991x | **全挂 SSC/SLPI**（AP FDT 零节点，不可绕过） | `QcomPas`(PAS 12, `0x88c00000+47MiB`) / `QcomGlink`(`dsps`, pid 3, SMEM `478/479/480`, `IPCRTR`, IPCC client 4 sig 0) / `QcomSmp2p`(481/430, client 4 sig 2) / `QcomQmp` 零改复用；上层为 **QRTR + Qualcomm SEE**（订正旧文档 `sns_smgr` 误记）；S3-0 探针一轮定性 SUID 是否依赖 `SNS_REG_SVC` | S3-0 → S3 |
| **纯软件融合（27 条）** | Rotation Vector / Gravity / Step 等 | — | **全部不做**，交由 iPadOS 原生融合 | 不做 |

---

## 2. 三层解耦架构与目录布局

保持单模块 `package/drivers/Sensors/`，彻底隔离 **采集源（纯 C/C++）↔ 中心 Hub（纯 C/C++）↔ 上报面（最薄 IOKit）**：

```text
package/drivers/Sensors/
├── hub/                              # 中心仲裁层（无 IOKit/MMIO，全量支持 host 单测）
│   ├── DaguSensorTypes.h             # 冻结全类型样本 ABI + 源路由 (AUTO/HW/SIM/OFF) + mask 位
│   ├── DaguSensorHub.{h,cpp}         # 分类型双槽 (hw/sim) + seqlock 快照 + HWMonitor + sensor.* 控制台
│   └── DaguSensorHubProbe.cpp        # dagu-sensors=<mask> 门控 + 串行 staging + 单轮询线程
├── sink/                             # 唯一 IOKit 上报面（单 STAGE_SRCS 承载所有 IOHIDDevice）
│   ├── DaguSensorHidCore.h           # 纯 C++ 描述符/报文打包/安全名校验（可 host 单测）
│   ├── DaguSensorHidSink.{h,cpp}     # STAGE_SRCS：单 IOHIDDevice 子类承载 Motion/Compass/Temp/Prox + ALS/Baro 宿主
│   └── DaguEventInjectSink.{h,cpp}   # [S1-B] ALS(0x20/0x41, type=12) + Baro(可选) slot-198 直出桥
├── simulated/                        # 可注入模拟源（纯 C/C++，无 IOKit）
│   ├── motion/DaguMotionCore.h       # ✅ 保留路径兼容既有单测（四向重力 + 7B/10B 报文布局）
│   └── DaguSimEnv.h                  # ALS / Compass / Temperature / Proximity / Barometer 模拟默认值与范围约束
├── qcom/                             # 物理硬件采集源（纯 C/C++，只向 Hub 喂数据，不碰 IOKit）
│   ├── hall/                         # ✅ 已有 GPIO 110/121 + Clamshell；[S2] 补 WEST GPIO 136/138
│   ├── tsens/                        # [S2] SM8250 TSENS0/TSENS1 只读 TM
│   ├── adc/                          # [S2] PM8150/B/L SPMI ADC5（含整次转换锁）
│   └── slpi/                         # [S3] S3-0 探针 + SEE/QRTR 客户端（通用 QcomQrtr 放 package/soc/Qcom/ipc/）
└── tests/                            # 全套 host 单测（run-host-tests.sh）
```

> **Staging 约束（铁律）**：`DaguSensorHubProbe.cpp` 必须在主探测线程上、启动轮询线程**之前**串行调用 `dagu_sensor_hid_start(mask)`，避免 `OSKextLoadKextWithIdentifier` / `OSMetaClass::preModLoad` 与显示/GPU 线程触发 `sKextLock` vs `sStalledClassesLock` AB-BA 死锁。全模块尽量收口为**单个 `STAGE_SRCS` 文件**承载 `IOHIDDevice` 子类，减少 `__GLOBAL__sub_I_*` staging 面。

---

## 3. 统一 Hub ABI 与控制面契约

### 3.1 `dagu-sensors=<mask>` 位定义（向后兼容 `board.toml` 的 `15`）
| Bit | 掩码 | 常量 | 含义 |
|---|---|---|---|
| 0 | `0x001` | `DAGU_SENS_HALL` | 霍尔翻盖（GPIO 110/121；S2 附带只读 136/138） |
| 1–2 | `0x006` | *(退役保留)* | 旧电池/PMIC 占位，不复用（保持 `dagu-sensors=15` 语义兼容） |
| 3 | `0x008` | `DAGU_SENS_MOTION` | Motion HID（Accel + Gyro + Orientation） |
| 4 | `0x010` | `DAGU_SENS_ALS` | 环境光 ALS（S1-B 接 `CoreBrightness`） |
| 5 | `0x020` | `DAGU_SENS_COMPASS` | 磁力计 / Compass HID（`0x20/0x8b`） |
| 6 | `0x040` | `DAGU_SENS_TEMP` | 温度 HID（`0x20/0x33`，**强制 `Dagu *` 安全命名**） |
| 7 | `0x080` | `DAGU_SENS_PROX` | 接近传感器 HID（`proximity` 组） |
| 8 | `0x100` | `DAGU_SENS_BARO` | 气压计（S1-B 可选模拟事件 + `HWMonitor`） |
| 9 | `0x200` | `DAGU_SENS_AP_THERMAL` | S2 AP 直连物理温感采集（TSENS0/1 + PMIC ADC5） |
| 10 | `0x400` | `DAGU_SENS_SLPI` | S3 SLPI 物理传感器（S3-0 探针 / SEE 客户端） |

### 3.2 源仲裁规则（`DaguSensorSourceMode`）
每类环境/姿态传感器维护独立 `hw` 槽、`sim` 槽与 `mode`：
- `DAGU_SRC_AUTO`（默认）：`hw.valid` 为真则输出 `hw`，否则无缝回落 `sim`；
- `DAGU_SRC_HW`：仅输出 `hw`（`!hw.valid` 时无有效输出）；
- `DAGU_SRC_SIM`：强制输出 `sim`（控制台注入命令自动将对应传感器切到 `SIM` 或刷新 `sim` 槽，便于真机即时覆写）；
- `DAGU_SRC_OFF`：停止向 Sink 上报。

### 3.3 统一样本单位（全整数、零浮点、Host/Kernel 共用）
- `DaguAlsSample`：`lux`（`UINT32`，lux）、`cctKelvin`（`UINT32`，K，0=未提供）、`rawCh[4]`（`UINT32`）
- `DaguCompassSample`：`xMilliUT`/`yMilliUT`/`zMilliUT`（`INT32`，毫微特斯拉 = nT，如 50 µT = `50000`）
- `DaguTempSample`：`milliC`（`INT32`，毫摄氏度，如 32.0 °C = `32000`，与 TSENS/ADC5 单位一致）
- `DaguProxSample`：`near`（`BOOL`）、`distMm`（`UINT16`，毫米）
- `DaguBaroSample`：`pascal`（`UINT32`，Pa，如 1013.25 hPa = `101325`）、`tempMilliC`（`INT32`）

### 3.4 `sensor.*` 控制台命令（全量兼容既有命令）
- 保留：`sensor.status`、`sensor.lid <open|close|auto>`、`sensor.orient <p|ll|lr|ud|raw x y z>`、`sensor.motion <on|off|ts 0|1|2>`、`sensor.help`
- 新增：
  - `sensor.src <als|mag|temp|prox|baro> <auto|hw|sim|off>`
  - `sensor.als <lux> [cct]`
  - `sensor.mag <x_uT> <y_uT> <z_uT>`（输入微特斯拉整数，内部 ×1000 存 `milliUT`）
  - `sensor.temp <mC>`（安全夹紧 `[-40000, 125000]` m°C）
  - `sensor.prox <0|1> [dist_mm]`
  - `sensor.baro <pa>`（输入帕斯卡，如 `101325`）

---

## 4. 分阶段实施路线与验收标准

### S1-A — 统一 Hub 升级 + 6 类 `IOHIDEventDriver` 传感器模拟闭环（已实机验收 2026-12-18，见 §6）
1. **Wave 1（并行）**：
   - `s1-hub-core`：升级 `DaguSensorTypes.h` / `DaguSensorHub.{h,cpp}`、新增 `simulated/DaguSimEnv.h`、补齐 `sensors_hub_test.cpp` 与 `run-host-tests.sh`；
   - `s0-hid-kernel`（复用，只读审计）：一次性钉死两件事——① `IOHIDEventDriver` 的 `compass`/`temperature`/`proximity` Element 级 usage 与缩放；② S1-B 所需 `IOHIDEvent::ambientLightSensorEvent` / `atmosphericPressureEvent` / `copyEvent` 槽在 `kernelcache.decompressed` 中的精确地址与签名。
2. **Wave 2**：基于 Wave 1 冻结的实证参数，落地 `sink/DaguSensorHidCore.h` + `sink/DaguSensorHidSink.{h,cpp}` + `DaguSensorHubProbe.cpp` + `build.mk` + Host 单测，编译 `boot.img` 并做真机验收（`dagu-sensors` 开启后零崩溃、无 `thermalmonitord` 黑屏）。

### S1-B — ALS（自动亮度）+ Barometer（可选）`IOHIDEvent` 直出桥
- 在 `scripts/dagu/dagu-gop-display.py` 的 `prove_layer` 增补已审计的最小 `IOHIDEvent` 绑定；
- 落地 `sink/DaguEventInjectSink.{h,cpp}`，挂接 `0x20/0x41` + `Built-In=true` 宿主服务，经 slot 198 `dispatchEvent` 派发 `type=12` ALS 事件；
- **真机验收**：开启“自动亮度”，`sensor.als 10` ↔ `sensor.als 5000` 实测 `CoreBrightness` 自动联动 `DaguBacklight` 调节亮度。

### S2 — AP 直连物理传感器（无 SLPI 依赖）
- `qcom/tsens/`：只读 TSENS0 (`0..15`) + TSENS1 (`0..8`)，喂入 `HWMonitor` 与 Hub 温度 `hw` 槽；
- `qcom/adc/`：复用 `DaguSpmiV5` + 驱动级整次转换互斥锁读取 PM8150/B/L 热敏通道；
- `qcom/hall/`：新增 WEST tile GPIO 136/138 独立去抖状态（仅报监控/配件态，绝不进合盖熄屏）。

### S3 — SLPI 物理传感器（S3-0 / S3-1 / S3-FastRPC / S3-2 已全部实机验收通过）
- **S3-0 止损探针**：复用 `QcomPas`/`QcomGlink`/`QcomSmp2p`/`QcomQmp`，从 UFS `modem` 读 `slpi.mdt`，一轮实机测齐 6 项仪表（PAS rc / SMP2P READY / SMEM host 3 478-480 / GLINK `IPCRTR` / QRTR 原始帧 / `NEW_SERVER` 与 SUID 列表）。
  - SUID 含物理芯片 → 进 S3-1/S3-2（`package/soc/Qcom/ipc/QcomQrtr` + `qcom/slpi/` SEE 客户端回灌 LSM6DSO / TCS3701 / BU27030 / AK0991x）；
  - SUID 为空/仅虚拟 → 触发止损，保留 S1/S2 成果，另行评估 `SNS_REG_SVC` 静态回放。

---

## 5. 历史真机验收归档（基线参照）

- **v11b（2026-12-07）**：`gen/img/boot-v11b-sensors-p0-20261207-1640.img`，`dagu-sensors=7`，650 s+ 零回归（Hall + 双 BQ27Z561 + PM8150B SMB5；电量栈后迁至 `package/drivers/Power/battery/`）。
- **v12h（2026-12-08）**：`gen/img/boot-v12h-6g-motion-20261208-0111.img`，`dagu-sensors=15`，3 台 `SPU`/`Built-In` Motion `IOHIDDevice`（`0xff00/0x03`, `0xff00/0x09`, Report ID 5 `0xff0c/{0x64..0x6a}` + `0xff15/0x02`），`p`/`ud` 旋转通过，415 s 零报错，Host 单测 `sensors_motion_test.cpp` 173 CHECK 全绿。
- **v51（2026-12-10）**：90°/270° 横屏定因为用户态 `AdrenoMetal` 拒绝 `rotation != 0` texture（`bridge/NativeMetalTexture.rs:73-75`），非 Sensors/内核问题。

---

## 6. 阶段验收记录（截至 2026-12-18，实机）

### S1-A + S2 — 已实机验收
- 镜像：`gen/img/boot-sensors-s1a-s2-20261218-0106.img`；`sensor.*` 控制台节点 **19/19 全绿**。
- 覆盖：TSENS0/1 共 25 路、PM8150x ADC5 共 9 路、WEST 霍尔 GPIO 136/138、Motion/Compass/Safe-Temp 三组 HID 设备。
- 配套：`web-diag` 精简传感器页 + `_work/modules/sensors/scripts/verify-sensors.sh` 自检脚本。

### S1-B — ALS 自动亮度：已打通至 `backboardd{CoreBrightness}`
- 双顶层集合 `0xFF00/0x04` + `0x20/0x41`，规避 `registerService` 抢跑；
- prelink 重定位双指纹绑定 `0xfffffff004b036c8`；
- 实机日志证实 `_state=kAABStateAutoBrightness` 且 `_Esensor_trusted` 实时跟随 `sensor.als 1↔300`。
- 遗留：`_L_minimum=1.0` 亮度曲线下限待后续确认。

### S3-0 — PAS-12 + Qualcomm SEE 止损探针：实机 `Verdict=A`
- 镜像 `gen/img/boot-sensors-s1b-s30-v3-20261218-0453.img`；
- `RpmhClient::kSlpi` 投 `lcx=384 / lmx=384`；
- `PAS 12` 20 段冷启动 979~1015 ms；`SMP2P READY bits=0x6`；
- `GLINK "IPCRTR"` `up=1`；QRTR 8 服务，含 `400:1@9:11/12`（`SNS_CLIENT_SVC`）。

### S3-1 — SEE 双向通信：通过，但 `ind=0`
- 镜像 `gen/img/boot-sensors-s31-see-v3-20261218-0619.img`；
- 纯整数零浮点 `QcomSee.h`、QRTR `RESUME_TX(7)`、`8 KiB` GLINK intent；
- `23/23` RESP（`qmi=0/0`、`sns=0`）、`drop=0`，但 `ind=0`。
- 已证实 SM8250 SLPI 的 Sensors PD 依赖 GLINK `"fastrpcglink-apps-dsp"` 通道上的 FastRPC `INIT_ATTACH_SNS` + 反向 `apps_std` 文件服务（提供 Android `/vendor/etc/sensors/config/` 与 `/mnt/vendor/persist/sensors/registry/` 配置）；据此转入下一阶段 **S3-FastRPC**。

### S3-FastRPC — 反向 `apps_std` + 全量 4 颗物理传感器实采：已实机通关（v7）
- 镜像：`gen/img/boot-sensors-s3-fastrpc-v7-20261218-0914.img`（已分两笔本地提交 `29464fb` + `7a4c12b`）。
- 关键突破：
  - `apps_smmu@15000000` 附着 `0x541/0x542/0x543` BYPASS、`qcomScmAssignMem` (`HYP_ASSIGN` `0x42000C16`) 共享 DMA 池给 `[HLOS=0x3, SSC_Q6=0x5]`、`QcomGlink` 延迟认领早到 `OPEN`；
  - `DaguSlpiFastRpc` 跑通 `INIT_ATTACH_SNS (v2=1, pd=2)` → `adsp_default_listener` → `init2` → `next2` 反向 `apps_std` 服务（`DaguSlpiHexFs` 内嵌 40 份 dagu JSON + `soc0` + 512 KiB RAM 覆写层）；
  - 对照 AOSP `external/fastrpc` `src/apps_std_skel.c` 实现 `SC_METHOD(sc)==31` 扩展方法解包（`31=stat / 32=ftrunc / 33=frename`）、修正 `8=ftell / 10=flen / 24=fremove` 并补齐 `dagu_hexfs_canon_` 的 `.`/`..` 折叠。
- 真机数据（`stage=6 next2=1349 opens=244 reads=186 writes=548 errs=11`，0 shape/unknown 错误；SEE `ep=9:11 req=12 resp=12 err=0 ind=446 ev=446`）：
  - **Accel** (LSM6DSO): `9a418d19f8d7ba44:1fbb6afc01727ea6`，`182` 样本，`(-364, -579, 9866)` milli-m/s²（平放 ~1g）；
  - **Gyro** (LSM6DSO): `b9418a10491511c1:97d3c48969f972a0`，`179` 样本，`(-2, -11, 2)` milli-rad/s；
  - **Mag** (AK0991x): `a54dcf30ec041e0f:ebd5604d09d379bc`，`69` 样本，`(-4255, -94284, 73117)` milli-µT；
  - **ALS** (ams TCS3701): `3733534354736d61:5f5f5f534c413130` (`amsTCS3701ALS___`)，on-change，`57600` milli-lux（57.6 lux）。

### S3-2 — 持续实时流接入 `DaguSensorHub` → iPadOS + `web-diag` 22 节点（✅ 已实机验收通过，v2）
- **纯整数桥接（`DaguSlpiBridgeCore.h`）**：SEE `accel` 三轴反号并按 `-(v*1000)/9807` 转 Apple HID milli-g，`gyro`（milli-rad/s）与 `mag`（milli-µT）1:1 直通限幅，`ambient_light` 四舍五入转整数 `lux`。
- **Motion 源仲裁与硬件自动旋转**：`DaguSensorHub` 新增 `DAGU_SENSOR_KIND_MOTION`（`sensor.src motion <auto|hw|sim|off>`）；`DaguSensorHidSink` 在 `HW` 模式下直喂 Accel/Gyro HID 并通过 `DaguOrientHysteresis`（`max(|x|,|y|) >= 600 mg`、主轴差 `>= 200 mg`、连续 5 拍 200 ms 去抖）事件式驱动 Report 5 自动旋转；ALS/Mag 复用既有 `dagu_sensor_hub_update_{als,compass}_hw()` 直达 `CoreBrightness` 与 Compass HID。
- **持续订阅与启动序护栏**：`DaguSlpiProbe` 新增异步 `dagu_slpi_live_start/stop/running`（`sensor.slpi live|stop`），订阅 `accel/gyro @ 25 Hz`、`mag @ 10 Hz`、`ambient_light @ on-change` 并每秒刷新状态快照；`DaguSensorHubProbe` 去掉同步阻塞并改为 `tick=600`（6 s 后异步拉起，避开 `prio 70` `DaguAudioProbe` 的 AOSS QMP 初始化），`board.toml` 切至 `dagu-sensors=1663`。
- **真机验收（v2：`gen/img/boot-sensors-s32-live-v2-20261218-1035.img`，`dagu-sensors=1663`）**：
  - 开机 6 s 后自动异步拉起 SLPI，与 Audio ADSP（`phaseb stage=7 rc=0 live=1`, `apr alive=1`）共存零回归；
  - `sensor.slpi`：`live=1`、`fastrpc stage=6 next2=1349 errs=11`、`glink rx=25046 drop=0`、`see ep=9:12 req=27 resp=27 err=0 ind=25010 ev=25010`；
  - **5 颗 SLPI 物理传感器全在线**：`accel` (`n=10330`)、`gyro` (`n=10327`)、`mag` (`n=4020`)、`ambient_light` 前置 TCS3701 (`n=237`, `74.9 lux`)、**`rear_als` 后置 Rohm BU27030 (`id=147aee96..2a2aa3a2`, `n=66`, `st=3`)**；
  - **22 个 `HWMonitor` 传感器节点全通**（含新增 `sensor.accel.vec`、`sensor.gyro.vec`、`sensor.als.rear_lux`），`web-diag` 极简卡片实时可见；物理旋转方向与前置光感均经实机确认正常（横屏常驻受 GPU `NativeMetalTexture.rs` 限制，非传感器问题）。
