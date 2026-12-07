# `package/Sensors/` — 传感器 Hub 架构与工作拆解（设计底账）

> 状态：**✅ 已立项，进入 S0 硬件/ABI 精核与 P0 实施中**（M0 已于 2026-12-07 v10 真机验收后关门，当前焦点转至本模块 P0 四件套：Hub 骨架 / 霍尔翻盖 / BQ27Z561+SMB5 真实电量与充电 / 合成 Motion HID 原生横屏）。
> 证据来源：Android 实机导出 `deviceinfo_20261207-12_53_07.txt`、真机 stock FDT（`.cache/device-dump-20261201/fdt.dts`）、`refs/dagu/kernel_devicetree/qcom/dagu-sm8250.dtsi`、21H461 `kernelcache.decompressed`。

---

## 1. 硬件盘点与归属分类

`deviceinfo` 共导出 45 条传感器条目与 41 个温度源，按物理归属分为三类：

### A 类 — QCOM 片上 / PMIC 自带（AP 可直读）
| 来源 | 硬件节点 / 通路 | iPadOS 价值 |
|---|---|---|
| 充电状态（`qpnp-smb5`） | PMIC SPMI（observer 通道现成） | ★★★★ 配合电量计上报真实充电态 |
| TSENS（SoC 内部 16+12 路） | `tsens@c222000` / `tsens@c223000` | ★ 热保护 / 监控指标 |
| PMIC ADC5 / ADC_TM ×3 + 板级热敏 | `qcom,spmi-adc5`（PM8150/8150L/8150B） | ★ 监控指标 / 热保护 |

### B 类 — `dagu` 板级外挂实体芯片
| 器件 | 型号 | 实际挂载总线 | AP 直连? | iPadOS 价值 |
|---|---|---|---|---|
| **霍尔翻盖 ×2** | 裸 GPIO 开关 | **AP TLMM GPIO 110 / 121**（`ACTIVE_LOW`, `bias-pull-up`） | ✅ 直接 | ★★★★★ 磁吸保护套合盖熄屏 / 开盖亮屏 |
| **电量计** | **TI BQ27Z561** | **AP I2C** `0x55`（复用 `GeniI2c`） | ✅ 直接 | ★★★★★ 右上角真实电量百分比 / 电压电流功率 |
| **6 轴 IMU** | **STMicro LSM6DSO** | **QCOM SLPI / SSC**（PAS 12，`qcom,ssc@5c00000`） | ❌ 需 SLPI | ★★★★ 自动旋转（短期可用合成 Motion HID 解锁横屏） |
| **前环境光 / 色温** | **ams TCS3701** | **QCOM SLPI / SSC** | ❌ 需 SLPI | ★★★ 自动亮度 |
| **后环境光** | **Rohm BU27030** | **QCOM SLPI / SSC** | ❌ 需 SLPI | ★★ 辅助自动亮度 |
| **磁力计** | **AKM AK0991x** | **QCOM SLPI / SSC** | ❌ 需 SLPI | ★ 低优先（iPadOS 无指南针 UI） |

> 注：保护套键盘 MCU（**Nanosic NS803 @ AP I2C `0x4c`**）属于键盘外设，另立项不塞进 `Sensors/`。

### C 类 — 纯软件融合 / 虚拟传感器（27 / 45 条，**全部不做**）
- 包括：`Rotation Vector`、`Game Rotation Vector`、`sns_geomag_rv`、`gravity`、`linear_acceleration`、`pedometer`、`step_detector`、`stationary_detect`、`motion_detect`、`device_orient`、`screen_down`、`NonUi`、`pickup`、`knuckle` 以及各 Wakeup / Non-wakeup 分身。
- 原因：iPadOS 21H461 的 `IOHIDEventDriver` 内置 `HID SensorEvent Driver`（Page `0x20` usages `0x11/0x12/0x73/0x7a/0x8b/0x8a/0x33`），会自动从原始加速度/陀螺仪完成融合。

---

## 2. Hub 架构与目录组织（采集层与上报层解耦）

只在 `package/` 下新增 **1 个顶层目录 `package/Sensors/`**，不按芯片平铺目录，也不为每颗传感器各写 IOKit 子类：

```text
package/Sensors/
├── hub/                          # 唯一 IOKit 上报面（与具体芯片解耦）
│   ├── DaguSensorHub.{h,cpp}     # 统一样本接收与分发（struct DaguSample）
│   ├── DaguSensorHid.cpp         # 单个 owned IOHIDDevice（Page 0x20 + vendor 0xff00/3,9 + 0xff15/2 时间戳）
│   ├── DaguLidClamshell.{h,cpp}  # 霍尔 → IOPMrootDomain 合盖熄屏/开盖亮屏（参考 sheng LidClamshell.h）
│   ├── DaguPowerSource.cpp       # 电量/充放电功率/温度 → IOPMPowerSource（参考 sheng ShengBattery.cpp）
│   └── DaguSensorHubProbe.cpp    # boot-arg 门控（dagu-sensors=<mask>）
├── qcom/                         # QCOM 片上 / PMIC 采集（纯 C/C++，无 IOKit）
│   ├── DaguPmicPower.cpp         # qpnp-smb5 SPMI 充电状态
│   └── DaguAdcThermal.cpp        # TSENS + PMIC ADC5 温度采集（供系统监控 App / 热保护）
├── dagu/                         # dagu 板级外挂采集（纯 C/C++，无 IOKit）
│   ├── DaguHall.cpp              # TLMM GPIO 110/121 轮询 + 15 ms 去抖
│   ├── DaguFuelGauge.cpp         # BQ27Z561 @ I2C 0x55（电量/电压/电流/温度）
│   ├── DaguMotionSynth.cpp       # 合成重力源（解锁横竖屏切换，支持 USB/快捷键切换）
│   └── slpi/                     # 仅当 P1-0 探针验证 SLPI 可起后再建
│       ├── DaguSlpiLoader.cpp    # PAS 12 固件加载 + SMEM + IPCC
│       └── DaguSscClient.cpp     # GLINK + QRTR + sns_smgr QMI
└── tests/                        # 主机单测（decode / 去抖 / 归一化）
```

- **构建接入**：统一由 `scripts/dagu/dagu-sensors.py` 打包为 `build/dagu-sensors/libDaguSensors.a`，登记到 `board.toml` `[kernel] archives` 与 `configs/dagu_defconfig` `CONFIG_XNU_EXTRA_LD_ARCHIVES`。

---

## 3. 分阶段工作拆解

### P0 — 零 SLPI 依赖，体验收益最高（优先实施）
1. **P0-1 Hub 骨架**：`package/Sensors/` 目录、`DaguSensorHub` 窄接口、`scripts/dagu/dagu-sensors.py`、主机单测框架。
2. **P0-2 霍尔翻盖**：`DaguHall`（TLMM GPIO 110/121）→ `DaguLidClamshell`（`IOPMrootDomain` + 背光联动熄灭）。
3. **P0-3 真实电量与充电状态**：`DaguFuelGauge`（BQ27Z561 I2C `0x55`）+ `DaguPmicPower`（SMB5 SPMI）→ `IOPMPowerSource`（同时向监控 App 暴露实时电量、电压、电流、功率、电池温度）。
4. **P0-4 合成 Motion HID（解锁原生横屏）**：复用 `DaguHidInput` 的 keyboard-first + `Built-In` 骨架，发布 Accel `{0xff00,3}` / Gyro `{0xff00,9}` / Orientation `{0x20,0x8a}` + `mach_absolute_time` 子事件 `0xff15/2`，通过恒定重力矢量让 iPadOS 原生横屏（`gts7xlwifi` 同 SoC 同 21H461 已实证；注意 21H461 不读 `/chosen/display-rotation`）。

### P1 — SLPI 真实传感器（先探针止损）
1. **P1-0 止损探针**：拉取 Android `/vendor/firmware_mnt/image/slpi.mdt` 与 `/vendor/etc/sensors/config/*.json`，验证 PAS id `0x0c` 能否被 TZ 鉴权拉起并公告 sensor service 400；失败则止损，不盲目投入 QMI 客户端开发。
2. **P1-1 ~ P1-3（仅 P1-0 通过后）**：移植 GLINK/QRTR → 实现 `sns_smgr` QMI 订阅 → 将 LSM6DSO（真实自动旋转）与 TCS3701（自动亮度）灌入既有 `DaguSensorHub`，上报层零改动。

### P2 — 监控与可选
- **P2-1**：`DaguAdcThermal`（TSENS + PMIC ADC 温度），供系统监控悬浮窗 App 读取展示。
- **P2-2**：磁力计与 C 类 27 条虚拟传感器明确不做。
