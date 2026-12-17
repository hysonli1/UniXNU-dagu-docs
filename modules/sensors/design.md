# `package/drivers/Sensors/` — 传感器 Hub 架构与工作拆解（设计底账）

> 状态：**P0-1 / P0-2 / P0-3 ✅ v11b 验收；P0-4 合成 Motion HID ✅ 阶段达成（v12h，2026-12-08：`p` 竖屏 / `ud` 倒立实机旋转流畅，`dagu-sensors=15`，415 s 零报错）**；90°/270° 横屏**已于 2026-12-10 定因**——不是 UI-session stall，而是用户态 `AdrenoMetal` 硬拒 `rotation != 0` 的 texture（`bridge/NativeMetalTexture.rs:73-75`），`backboardd` `[2560×1600]` framebuffer `Failed to allocate` 且未进内核 ⇒ 需用户态旋转渲染目标，用户拍板主线性能优先、横屏专题延后。**S0 精核事实与 ABI 实证冻结在 [`hardware/p0-facts.md`](hardware/p0-facts.md)**（引脚 / PPID / 寄存器 / 1S2P 合成规则 / 21H461 HID ABI），实现与实机实证以那份为准。
> **2026-12-17 路径同步**：模块已迁入四层布局，目录 `package/Sensors/` → **`package/drivers/Sensors/`**；电量/PMIC/电源上报随供电域拆到 `package/drivers/Power/battery/{fuel,pmic,source}/`（见 §2 迁移说明）。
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
| **霍尔翻盖（两对）** | 裸 GPIO 开关 | **保护盖：AP TLMM GPIO 110（`SW_LID`）/ 121（`SW_TABLET_MODE`）**，`ACTIVE_LOW` + 15 ms 去抖 + wakeup；**无线盖：GPIO 136 / 138**（pull-up 输入，不参与熄屏） | ✅ 直接 | ★★★★★ 磁吸保护套合盖熄屏 / 开盖亮屏（细节 [`hardware/p0-facts.md`](hardware/p0-facts.md) §1） |
| **电量计（1S2P 双计）** | **TI BQ27Z561 ×2** | **AP I2C `0x55` ×2，各占一条独立 GENI SE**：master 走全局 SE13（`i2c@a94000` = wrap1 S5）、slave 走 SE0（`i2c@980000` = wrap0 S0），400 kHz（复用 `GeniI2c`） | ✅ 直接 | ★★★★★ 右上角真实电量百分比 / 电压电流功率（合成规则 [`hardware/p0-facts.md`](hardware/p0-facts.md) §2） |
| **6 轴 IMU** | **STMicro LSM6DSO** | **QCOM SLPI / SSC**（PAS 12，`qcom,ssc@5c00000`） | ❌ 需 SLPI | ★★★★ 自动旋转（已用**合成 Motion HID** 供 gravity：`p`/`ud` 实机可用；90°/270° 需用户态 `AdrenoMetal` 旋转渲染目标，2026-12-10 定因、专题延后。真 IMU 仍须走 SLPI） |
| **前环境光 / 色温** | **ams TCS3701** | **QCOM SLPI / SSC** | ❌ 需 SLPI | ★★★ 自动亮度 |
| **后环境光** | **Rohm BU27030** | **QCOM SLPI / SSC** | ❌ 需 SLPI | ★★ 辅助自动亮度 |
| **磁力计** | **AKM AK0991x** | **QCOM SLPI / SSC** | ❌ 需 SLPI | ★ 低优先（iPadOS 无指南针 UI） |

> 注：保护套键盘 MCU（**Nanosic NS803 @ AP I2C `0x4c`**）属于键盘外设，另立项不塞进 `Sensors/`。

### C 类 — 纯软件融合 / 虚拟传感器（27 / 45 条，**全部不做**）
- 包括：`Rotation Vector`、`Game Rotation Vector`、`sns_geomag_rv`、`gravity`、`linear_acceleration`、`pedometer`、`step_detector`、`stationary_detect`、`motion_detect`、`device_orient`、`screen_down`、`NonUi`、`pickup`、`knuckle` 以及各 Wakeup / Non-wakeup 分身。
- 原因：iPadOS 21H461 的 `IOHIDEventDriver` 内置 `HID SensorEvent Driver`（Page `0x20` usages `0x11/0x12/0x73/0x7a/0x8b/0x8a/0x33`），会自动从原始加速度/陀螺仪完成融合。

---

## 2. Hub 架构与目录组织（采集层与上报层解耦）

在 `package/drivers/` 下保持 **1 个模块目录 `package/drivers/Sensors/`**，不按芯片平铺目录，也不为每颗传感器各写 IOKit 子类：

```text
package/drivers/Sensors/
├── hub/                          # 唯一 IOKit 上报面（与具体芯片解耦）
│   ├── DaguSensorHub.{h,cpp}     # ✅ 统一样本接收与分发（struct DaguSample + seqlock 快照）
│   ├── DaguSensorHubProbe.cpp    # ✅ boot-arg 门控（dagu-sensors=<mask>）+ 单轮询线程
│   └── DaguSensorTypes.h         # ✅ 冻结样本结构（Hall/Fuel/Pmic/Snapshot）
├── qcom/hall/                    # dagu 板级霍尔/合盖（纯 C/C++，无 IOKit）
│   ├── DaguHall.cpp              # ✅ TLMM GPIO 110/121 轮询 + 15 ms 去抖
│   └── DaguLidClamshell.{h,cpp}  # ✅ 霍尔 → IOPMrootDomain 合盖熄屏/开盖亮屏（参考 sheng LidClamshell.h）
├── simulated/motion/             # ✅ P0-4 合成 Motion HID（无需真实 IMU/SLPI）
│   ├── DaguSensorHid.{h,cpp}     # ✅ 3 台独立 owned IOHIDDevice（Accel/Gyro/Orientation）
│   └── DaguMotionCore.h          # ✅ 四向重力矢量 + Report ID 5 的 10 字节布局（纯头，host 可测）
└── tests/                        # ✅ 主机单测：`run-host-tests.sh` + `sensors_hw_test.cpp`（80/80）+ `sensors_hub_test.cpp` + `sensors_motion_test.cpp`（173 CHECK）
```

> **2026-12-17 目录迁移说明**（`package/` 四层重组 + 供电域拆分）：
> - 电量计 `DaguFuelGauge.{h,cpp}`（原 `Sensors/dagu/`）→ `package/drivers/Power/battery/fuel/`；
> - PMIC 充电只读采集 `DaguPmicPower.{h,cpp}`（原 `Sensors/qcom/`）→ `package/drivers/Power/battery/pmic/`；
> - `IOPMPowerSource` 上报 `DaguPowerSource.cpp`（原 `Sensors/hub/`）→ `package/drivers/Power/battery/source/`；
> - 霍尔 `DaguHall.*` 与 `DaguLidClamshell.*` → `Sensors/qcom/hall/`，合成 Motion → `Sensors/simulated/motion/`。
> - `Sensors` 模块只保留 Hub + 霍尔/合盖 + 合成 Motion（`DEPS := Display Common Qcom`）；P1 的 SLPI 真实传感器（`slpi/DaguSlpiLoader.cpp`、`DaguSscClient.cpp`）与 P2-1 的 `DaguAdcThermal.cpp`（TSENS + PMIC ADC5）**尚未落地**，立项时仍放 `package/drivers/Sensors/` 下。

- **构建接入**：由 `package/drivers/Sensors/build.mk`（引入 `scripts/dagu/module.mk`）编译为 `libSensors.a`（原 `scripts/dagu/dagu-sensors.py` → `build/dagu-sensors/libDaguSensors.a`，脚本已删除），登记到 `board.toml` `[kernel] archives` 与 `configs/dagu_defconfig` `CONFIG_XNU_EXTRA_LD_ARCHIVES`。

---

## 3. 分阶段工作拆解

### P0 — 零 SLPI 依赖，体验收益最高（P0-1..P0-3 ✅ v11b 已验收，P0-4 阶段达成 v12h）
1. **P0-1 Hub 骨架 ✅**：`package/drivers/Sensors/` 目录、`DaguSensorHub` 窄接口（seqlock 快照 + `sensor.*` 控制台族）、`package/drivers/Sensors/build.mk`（打包 `libSensors.a`，`-force_load` 接入；原 `scripts/dagu/dagu-sensors.py` 已删除）、主机单测框架（`run-host-tests.sh`）。
2. **P0-2 霍尔翻盖 ✅**：`DaguHall`（TLMM GPIO 110/121，3 样本去抖，NORTH tile 上拉 `pull=3`）→ `DaguLidClamshell`（`IOPMrootDomain` Clamshell + `DaguBacklight` 背光联动熄灭）；实机翻盖熄屏/开盖亮屏 OK。
3. **P0-3 真实电量与充电状态 ✅**：`DaguFuelGauge`（**双** BQ27Z561，master SE13 `i2c@a94000` + slave SE0 `i2c@980000`，均 `0x55`；电压取 MAX、容量相加、电流取负相加）+ `DaguPmicPower`（PM8150B **SID 2** SPMI 只读）→ `IOPMPowerSource`（**核内类，与 stock 头 43/43 方法签名匹配，无需 vtable 补丁**；同时向监控 App 暴露实时电量、电压、电流、功率、电池温度）；实机 `soc=94% 4298mV 1135mA ... 8364mAh/8857mAh cc=390`、`usbin=1 chg=1 full=0 flt=0 st=3 apsd=17/1 qc=0 path=149 jei=0`，状态栏电量与充电图标正常。寄存器与 ABI 规格见 [`hardware/p0-facts.md`](hardware/p0-facts.md) §2–§3。
4. **P0-4 合成 Motion HID（解锁原生横屏）✅ 阶段达成 / ⏳ 横屏待用户态旋转渲染目标**：`hub/DaguMotionCore.h` + `hub/DaguSensorHid.{h,cpp}`，发布 **3 台独立 `IOHIDDevice`**（Accel / Gyro / Orientation）——`Transport="SPU"`、`Built-In=true`、Accel/Gyro 用 `Unit Exponent -3` 的 int16（mg / mrad）+ 双对 `DeviceUsagePairs`，Orientation 走 **10 字节原生 Report ID 5**（`0xff0c/{0x64..0x6a}`）+ `0xff00/0x23` Physical collection + `0xff15/0x02` 64 bit 字段，由事件驱动发送（不再依赖 `{0x20,0x73}` 的 SafeBoot personality——那个 kext 不在 dagu prelink 根里）。交互：开机默认 `p`，`sensor.orient <p|ll|lr|ud|raw X Y Z>`、`sensor.motion <on|off|ts 0|1|2>`。实机 `p`/`ud` 旋转流畅可交互；`ll`/`lr` 能触发 iPadOS 旋转（`SBRotateScenesWorkspaceTransaction` `0.09 s` 完成），但画面仍竖屏——**2026-12-10 定因为用户态 `AdrenoMetal` 硬拒 `rotation != 0` 的 texture**，非内核、非 UI-session stall，需用户态旋转渲染目标（专题延后）。细节与 ABI 实证见 [`hardware/p0-facts.md`](hardware/p0-facts.md) §4。

#### P0-1..P0-3 真机验收记录（v11b，2026-12-07）

| 项 | 结论 |
|---|---|
| 镜像 | `gen/img/boot-v11b-sensors-p0-20261207-1640.img`（169,926,656 B），SHA-256 `00717bb81f4a00518830825fdb4a1c667b8208a92e5663027c3fe5a7095ac026` |
| 启动参数 | `dagu-sensors=7`（`1=Hall`\|`2=Fuel`\|`4=PMIC`），`kernel_args` 总长 610 B（≤1000 B） |
| 稳定性 | 持续运行 **650 s+ 零回归**（`polls=52641`，`ferr=0`）；已知非阻塞 `perr=4`（650 s 内偶发 4 次 SPMI 读错，`DaguButtons` 与 `DaguPmicPower` 未共锁，UI 无感知） |
| 类注册 | `Kext __kernel__ registered class DaguPowerSource.` — **已根治 v11 死锁**：父类 `IOPMPowerSource` 在 `__kernel__` 本体，改为正常 `__DATA,__mod_init_func` 早期单线程注册，不再做 `.late.o` / `preModLoad` |
| 实机 `sensor.status` | `hub mask=0x7 polls=52641 ferr=0 perr=4 ps=1` / `hall v=1 lid=0 tab=0 raw=1/1 ovr=0` / `fuel v=1 on=0x3 soc=94% 4298mV 1135mA avg=1130mA 28.6C 8364mAh/8857mAh cc=390` / `pmic v=1 usbin=1 chg=1 full=0 flt=0 st=3 apsd=17/1 qc=0 path=149 jei=0` |
| 电量计链路 | SE0/SE13 **GENI FW 已由 ABL 预载**（`on=0x3`，`master=1 slave=1`，XNU 无需自行加载）；FCC 实测 `8857 mAh` |
| 充电器链路 | PM8150B **SID 2** `qpnp-smb5` APID 实测 `chgr=30 dcdc=31 usbin=33`；`IOPMPowerSource` 状态栏电量与充电图标正常显示 |
| Host 单测 | `run-host-tests.sh` PASS；`sensors_hw_test.cpp` 80/80 PASS；`sensors_hub_test.cpp` 0 失败；D-019 双门禁全绿 |

#### P0-4 真机验收记录（v12h，2026-12-08）

| 项 | 结论 |
|---|---|
| 镜像 | `gen/img/boot-v12h-6g-motion-20261208-0111.img`（169,926,656 B），SHA-256 `cbbe51b4b78cbb0af4a66da7c8caf4ccf09a2035ea68529f21ad7a9142e059a5` |
| 启动参数 | `dagu-sensors=15`（`Hall\|Fuel\|PMIC\|Motion`），`kernel_args` 611 B |
| 设备面 | 3 台独立 `IOHIDDevice`：`Transport="SPU"`、`Built-In=true`；Accel/Gyro `Unit Exponent -3` int16（mg/mrad）+ 双对 `DeviceUsagePairs`；Orientation 10 字节原生 Report ID 5（`0xff0c/{0x64..0x6a}`）+ `0xff00/0x23` + `0xff15/0x02` |
| 交互面 | 开机默认 `p`；`sensor.orient <p\|ll\|lr\|ud\|raw X Y Z>`、`sensor.motion <on\|off\|ts 0\|1\|2>` |
| 实机旋转 | ✅ `p`（0° 正向竖屏）与 `ud`（180° 倒立竖屏）旋转流畅、可正常交互；GPU `free: 2159M` 下 415 s 零报错 |
| ⚠️ 横屏（2026-12-10 定因） | `ll`/`lr` 确实触发 iPadOS 旋转（`SpringBoard` `0.09 s` 完成 `SBRotateScenesWorkspaceTransaction`），但画面仍竖屏：用户态 `AdrenoMetal` 硬拒 `rotation != 0` 的 texture（`bridge/NativeMetalTexture.rs:73-75`），`backboardd` `[2560×1600]` framebuffer `Failed to allocate` 且零 `BoAlloc`/`BoImport` ⇒ 需用户态旋转渲染目标，**非内核问题、非 UI-session stall**；专题延后 |
| **勘误** | `gts7xlwifi` **并未实现**可用 90°/270° 横屏（`UniXNU-gts7xlwifi/README.md:24,29`："rotation currently triggers a GPU-side reset under investigation, so the default holds portrait"）；旧记录"同 SoC 同 21H461 已实证横屏"作废。**2026-12-10 再订正**：不转的阻因也不是「UI-session stall」，而是用户态 `AdrenoMetal` 的 rotation 拒绝（见上） |
| Host 单测 | `sensors_motion_test.cpp` **173 CHECK** 全过；`sensors_hw_test.cpp` 80/80、`sensors_hub_test.cpp` 0 失败；三套(`run-host-tests.sh`) 全绿 |

### P1 — SLPI 真实传感器（先探针止损）
1. **P1-0 止损探针**：拉取 Android `/vendor/firmware_mnt/image/slpi.mdt` 与 `/vendor/etc/sensors/config/*.json`，验证 PAS id `0x0c` 能否被 TZ 鉴权拉起并公告 sensor service 400；失败则止损，不盲目投入 QMI 客户端开发。
2. **P1-1 ~ P1-3（仅 P1-0 通过后）**：移植 GLINK/QRTR → 实现 `sns_smgr` QMI 订阅 → 将 LSM6DSO（真实自动旋转）与 TCS3701（自动亮度）灌入既有 `DaguSensorHub`，上报层零改动。

### P2 — 监控与可选
- **P2-1**：`DaguAdcThermal`（TSENS + PMIC ADC 温度），供系统监控悬浮窗 App 读取展示。
- **P2-2**：磁力计与 C 类 27 条虚拟传感器明确不做。
