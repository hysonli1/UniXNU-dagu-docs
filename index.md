# UniXNU-dagu 工作记录（`_work`）

> 更新：**2026-12-16 18:00**
> 项目：用 UniXNU（XNU 内核移植）把 iPadOS 17.7.11（21H461）跑到小米平板 5 Pro 12.4（`dagu`，SM8250-AC，8+128）；与 Android 双系统（`boot_a`/`boot_b`，`unixnu` 分区 48 GiB）。
> 本文件只放**全局现状、子系统状态表、里程碑索引与路由指针**，长正文与细节归各自权威文档。

---

## 0. 当前现状与最新黄金基线

**当前状态（2026-12-16 ✅ 全项实机验收通过）**：整机 19 个内核模块已全部完成**四层 SoC 解耦（Wave 0–4）+ `HWMonitor` v3 + `SysHook` 声明式挂载编排 + 严格「1 个一级目录 = 1 个 `.a`」GNU Make（`dagu.mk`/`build.mk`）构建体系重构**，最新归档镜像经真机串口与业务全项体检零异常通过。

| 基线项 | 当前真值 |
|---|---|
| **代码仓本地 HEAD** | `UniXNU-dagu @ 72b02b3`（领先 `origin/main` 2 笔，待用户确认后 push；`../UniXNU/` 零改动） |
| **文档仓本地 HEAD** | `_work @ 31009a4+`（本轮文档同步后本地提交） |
| **最新真机黄金镜像** | `gen/img/boot-mk-build-20261216-1721.img`（`169,926,656 B`，SHA-256 `a916a69f83bad89d2566a2c1e3a96f10691bf9bf94cb63ddd841d9a53dd830de`） |
| **对应 `kernel.macho`** | `138,141,696 B`，SHA-256 `0bd059a92c7203033303358a99f083227055144283b2c763bcec3cf0223a3e0c`（`ArmSmmu4K` 残留 = `0`） |
| **Payload / TrustCache / Addon** | `trust_cache_sha256` `bcfceb96…`（11 条 CDHash，cat 0/7 精确）/ `gpu_addon` `b7559317…`（29 项含 `hooks.manifest`）/ `data_ramdisk` `8c73fcc3…` / `kernel_args` 50 项 797 B / FAT 剩余 `2,279,424 B` |
| **离线全仓门禁** | `bash scripts/check-device.sh` **PASS**（`macho_gate` 42/42、`dagu-cc` 12/12、`check-modules` 19/19 `build.mk` / 17 `force_load` 归档 3,812 强符号 0 重复、**31/31 host 套件全绿**） |

---

## 1. 全机子系统现状一览（`2026-12-16` 实机核验）

| 层级 / 模块 | 代码路径（1 目录 = 1 `.a`） | 状态 | 真机关键实测（`boot-mk-build-20261216-1721.img`） | 权威文档 |
|---|---|---|---|---|
| **L0 公共底座 / 观测** | `package/Common/`（`DebugUtil`/`hwmonitor`/`mmio`/`fs`/`init`/`bootlog`/`gate`） | ✅ | `HWMonitor` v3 83 节点在线、`STATS v=3`；`dagu-diagd` 19 min 仅耗 `465 ms` CPU（0.04%） | `knowledge/soc-architecture-refactor.md`、`../package/Common/README.md` |
| **L1 SM8250 SoC** | `package/_Qcom/`（`clk/pinctrl/geni/spmi/rpmh/scm/ipc/smmu`） | ✅ | 单一硬件主权；`apps_smmu` `gfsr=0x0`、`kept_fw=1`；SPMI 共享锁 `perr=0` | `knowledge/soc-architecture-refactor.md` |
| **L1.5 系统 Hook** | `package/_SysHook/` + `scripts/dagu/compose-hooks.py` | ✅ Phase 1–2 | `mode=manifest records=6 failed=0`（6/6 `stage=5 status=0`），GPU/Audio/Backlight 沙箱白名单完整 | `knowledge/syshook-architecture.md` |
| **L2 板级真源与编排** | `package/Board/`（5 张真源表 + `DaguBoardInit` + `DaguBoardCmds`） | ✅ | 统一分级启动（L0–L6）与控制台命令注册，Display/USB 外部弱符号清零 | `knowledge/soc-architecture-refactor.md` |
| **存储 (UFS)** | `package/NativeUfs/`（→ `libNativeUfs.a`） | ✅ | `SHNGROOT` 异步 I/O worker + 37 GiB Data seed；告别历史 `libShengUfs.a` 命名 | `modules/bringup/status.md` |
| **显示 & 背光** | `package/Display/`、`package/Backlight/` | ✅ | DPU 零拷贝 `dpu_state=0x80000004 disp_dir=14006`、`60 Hz`（支持 `120 Hz`）；双 KTZ8866 `level=1427/2047` | `modules/display/status.md` |
| **GPU (Adreno 650)** | `package/Adreno650/`（5 块目录，单 `.a`） | ✅ 收底 | `670 MHz`、SPI 300 真中断、`iss=ret=14099 errs=0 hangs=0`、`CP_SMMU_TABLE_UPDATE(0x53)` `drain=0`、cache 跳过率 `99.2%` | `../package/Adreno650/PLAN.md`、`ARCHITECTURE.md` |
| **CPU 调频 (EPSS)** | `package/Performance/`（`epss/`） | ✅ | 8 核真调频 `1517 / 1766 / 1978 MHz`（`mode 1`），`cpu.*` 节点与 `cpu.freq` 热调正常 | `knowledge/dagu-roadmap.md` §M4 |
| **电源 / 充电 / RTC** | `package/Power/`（`platform/battery/charging/rtc` 4→1） | ✅ | 双 BQ27Z561 `100% 4478mV -110mA +28.5°C`；SMB5 `2500mA` + SW JEITA `errs=0`；PM8150 RTC 2026 年正常 | `modules/charging/status.md` |
| **触摸 / 按键 / 传感器** | `package/Touch/`、`package/Buttons/`、`package/Sensors/`、`package/KeyStore/` | ✅ | HX83121A 110 Hz + 边缘手势；PM8150 按键；霍尔 `lid/tab` + Motion `rep=49122 err=0` | `modules/sensors/design.md` |
| **音频 (Audio)** | `package/Audio/`（含用户态 `hal/`） | ✅ 全双工 | ADSP ping `6 ms`；4×CS35L41 `mask=0xf`；CoreAudio HAL 放音 `25670/25666` + 4×WCD938x 录音 `25642 peak=7892` | `modules/audio/design.md`、`s0-facts.md` |
| **视频 (Video IRIS2)** | `package/Video/`（`core/hfi/codec/services` 单 `.a`） | ✅ 解编全通 | `AppleD5500` 硬解（H.264/HEVC 4K60 + 零拷贝 + 动态 4 档 OPP）+ `VtParavirt` `,ver=3` 硬编全绿 | `../package/Video/PLAN.md`、`ARCHITECTURE.md` |
| **蓝牙 (QCA6390)** | `package/Bluetooth/` | ✅ | SE6 SPI 607 + Skywalk `ok=1`、`bluetoothd` `tx=551 rx=1242 drops=0`、真实蓝牙音箱配对连接通过 | `modules/bluetooth/status.md` |
| **Wi-Fi (QCA6390)** | `package/Wifi/` | ✅ | `ath11k` + DW MSI + `en0` 已连 5 GHz `"H153-381_02F1_5G"`（`rssi=-25`，`rx=35121 tx=45225` 0 丢包） | `modules/wifi/status.md` |
| **USB / usbmux** | `package/UsbDagu/` | ✅ | Apple 复合身份（CDC 串口 + 原生 usbmux），`bad=0 tx_dropped=0 timeouts=0`，`pymobiledevice3` 全通 | `modules/usb/status.md` |

---

## 2. 近期下一步与顺延待办

1. **远端推送**：待用户确认后将 `UniXNU-dagu`（`72b02b3` + 本轮文档同步）与 `_work`（`31009a4` + 本轮文档同步）推送至 `origin/main`。
2. **SysHook Phase 3（预算回收）**：将 `audio/bt/wifi` 切为 manifest-only（从 `board.toml` 清理 `audio/bt/wifi-addon=1` 省 ~40 B `kernel_args`），并清理旧串行脚本中的重复 `addon.bin`/`launchd.plist` 组装逻辑（见 `knowledge/syshook-architecture.md` §7）。
3. **专项专题讲解（用户已点单 TODO）**：结合本仓 `package/_SysHook/`、XNU 补丁、`NativeSandboxGrantProcess`、`AGXAccelerator`、`DaguAudio`、`AppleD5500`/`VtParavirt`，系统讲解各驱动是如何 hook iPadOS 服务接口的。
4. **远期功能/观察项（不阻塞）**：
   - 90°/270° 横屏渲染（用户态 `AdrenoMetal` `MTLTextureDescriptor.rotation != 0`）；
   - 蓝牙 A2DP 音箱实播验证、软键盘 `.?123` 宽度与数字键、WebCodecs `latencyMode:'realtime'`（`ftvc`）与长时 VideoDecoder Jetsam 观察；
   - `scripts/dagu/` 按 `kernel/userland/boot` 子目录细分（可选）；Camera（Spectra 480 + `CMIOExtension`，暂未立项）。

---

## 3. 已完成里程碑速查表（按时间倒序）

| 日期 | 里程碑 | 关键提交 / 黄金镜像（`gen/img/`） | 核心成果 |
|---|---|---|---|
| **2026-12-16** | **GNU Make `build.mk` + 19 目录 = 19 `.a` 统一重构** | `UniXNU-dagu@72b02b3` / `_work@31009a4`<br>`boot-mk-build-20261216-1721.img`（`a916a69f…`） | 删 17 个重复 Python 构建脚本，落地 `dagu.mk`+`module.mk`+`dagu-cc.py`+19 `build.mk`；`Media/{Audio,Video}`/`hal/`/`NativeUfs-dagu` 归一；`libNativeUfs.a` 取代 `libShengUfs.a`；31/31 host 全绿，实机全子系统零异常 |
| **2026-12-16** | **SysHook Phase 1–2 落地** | `UniXNU-dagu@712bdce` / `_work@0b919e7`<br>`boot-syshook-20261216-0606.img` | 4 条 `dagu-*-mount.patch` 收口为 `dagu-syshook-mount.patch`；`package/_SysHook/` + `compose-hooks.py` 单趟编排 `addon.bin`/`hooks.manifest`/`owner-trust.bundle`；实机 `mode=manifest records=6 failed=0` |
| **2026-12-16** | **`HWMonitor` v3 + `Performance`/`Power`/`Sensors` 解耦** | `UniXNU-dagu@c28dcc7` / `_work@2a1b37b`<br>`boot-hwmon-power-sensors-20261216-0315.img`（`6ecc00f6…`） | 无锁 SeqLock 值槽节点中心、`STATS v=3`、`web-diag` `HwStore` 底层分割；移除 `dagu-diagd` 无效用户态 OSLog（CPU 降至 0.04%）；全链路单位换算核实闭环 |
| **2026-12-15** | **整仓高通 SoC 四层解耦（Wave 0–4）** | `ca7559e`→`35bd0e8`→`c1c26e0`→`e56416a`→`1e3b177`→`55900d7`<br>`boot-refactor-w34-usbfix-20261215-2345.img`（`48c50f18…`） | 建立 `Common`/`_Qcom`/`Board` 四层 DAG，Apps SMMU/RPMh/SPMI/GCC/TLMM/GENI/SCM/IPC 全部收口单主权，`usb0` UEFI bypass 零写入保留；全机两轮刷机验收通过 |
| **2026-12-13–15** | **Video M0–M5.1 硬解与硬编全线打通** | `boot-v159-vtpv-epfr-20261215-0756.img`（`37fe42d1…`）<br>`boot-v154-lock-split-20261214.img`（`3ac184dc…`） | IRIS2 HFI 4xx + `AppleD5500` 4K60 零拷贝硬解 + 4 档动态 OPP；路线 A `VtParavirt` `,ver=3`（含 `epfr`）WebCodecs H.264/HEVC 7/7 10/10 & 长序列 90/90 全绿 |
| **2026-12-12–13** | **GPU 架构重构与性能收底（GAP-22 + v115–v119）** | `UniXNU-dagu@f39f27f`..`c788262`<br>`boot-v119-60hz-20261213-0010.img`（`e0d059d5…`） | 每进程独立 SMMU 页表 + `CP_SMMU_TABLE_UPDATE(0x53)` 硬件切表 + `StatusPage`/`SubmitManifest` + `owner_uncached` 判据（`CacheMaint` 降 400×）+ `DebugTrace v2`/Perfetto/火焰图/SQLite 工具链 + 5 块目录重整 |
| **2026-12-11–12** | **v95b–v111 稳定性 / 真 `iPad7,1` / 设置与 RTC 闭环** | `ad66d7c` / `95c8c43`..`5a55461`<br>`boot-v111-gpu-bo-extents64k-20261212-0453.img` | `lockdownd` `create_cesm_context` 4B 补丁恢复原生 `iPad7,1` 与彩色壁纸；`dagu-premodload-lock-order.patch` 根治开机死锁；3-key `fairplayd` 摘除修好 `locationd`/`Preferences` hang；PM8150 RTC 恢复 2026 年 |
| **2026-12-09–11** | **M3 USB usbmux + M4 120Hz/EPSS/GPU-IRQ + M5 充电/蓝牙/Wi-Fi** | `ca71b5b` / `fde98c4` / `3cde262` / `c1aff5e` / `97679f2` / `47a9ceb` | 原生 usbmux（v50）、DPU 零拷贝 120 Hz（v55b）、EPSS 调频（v54）、SPI 300 GPU 真中断 + 异步 Submit（v56b/v58）、SMB5 2.5A 充电（v60）、QCA6390 蓝牙全栈（v87）与 Wi-Fi `ath11k` 联网（v95b） |
| **2026-12-06–08** | **GPU A6 全彩桌面 + M0/M1/M2 基础外设点亮** | `boot-fl55-20261205-2310.img`（`2ec3aef7…`）<br>v10 / v12h / v18e | Adreno 650 + ZAP PAS 13 全彩进桌面；触摸/双背光/按键；`DebugUtil v2`/HUD/PSCI；双 BQ27Z561/霍尔/Motion；4×CS35L41 + 4×WCD938x 全双工音频 + CoreAudio HAL |

---

## 4. 路由

| 想知道 | 去哪 |
|---|---|
| **全机硬件模块点亮路线图（M0→M5）** | `knowledge/dagu-roadmap.md` |
| **整仓四层 SoC 架构解耦蓝图与台账** | `knowledge/soc-architecture-refactor.md` |
| **SysHook 架构规格（内核挂载 + 声明式构建编排）** | `knowledge/syshook-architecture.md` |
| **驱动移植通用流程、类型/日志硬门禁（D-019）** | `knowledge/bringup-playbook.md`、`decisions.md` |
| **公共底座 / 日志框架 / `HWMonitor` v3** | `../package/Common/README.md`、`../package/Common/hwmonitor/HWMonitor.h` |
| **板内/Web 硬件测试台 & 实时监控工具** | `tools/web-diag/`、`tools/monitor/dagu-monitor.py`、`tools/forensics/dagu-{trace,cdc}.py` |
| **构建链封装、脚本目录与 `dagu.mk` 体系** | `tools/README.md`、`knowledge/scripts-catalog.md`、`knowledge/build-chain-2026-11-30.md` |
| **仓库落点、禁止项、提交规范、构建机制** | `knowledge/repo-placement.md`、`knowledge/project-mechanics.md`、`knowledge/unixnu-official-flow.md` |
| **硬件事实（地址/拓扑）与环境/启动状态** | `knowledge/hardware.md`、`modules/env/status.md`、`modules/bringup/status.md` |
| **显示子系统状态（零拷贝直扫 / 横屏专题）** | `modules/display/status.md`、`modules/display/notes.md` |
| **GPU（Adreno 650）计划、架构与硬件取证** | `../package/Adreno650/PLAN.md`、`../package/Adreno650/ARCHITECTURE.md`、`modules/gpu/` |
| **视频（IRIS2 / `AppleD5500` / `VtParavirt`）计划、架构与规格** | `../package/Video/PLAN.md`、`../package/Video/ARCHITECTURE.md`、`modules/video/` |
| **音频 / 媒体向下驱动总路线** | `modules/audio/design.md`、`modules/audio/s0-facts.md`、`modules/media/mediaserverd-downward-plan.md` |
| **传感器 / 充电 / USB / 蓝牙 / Wi-Fi 状态与设计** | `modules/sensors/design.md`、`modules/charging/status.md`、`modules/usb/status.md`、`modules/bluetooth/status.md`、`modules/wifi/status.md` |
| **重大方向决策历史（D-001..D-033）** | `decisions.md` |

---

## 5. 文件地图（新增/删除 md 必须改这张表）

| 文件 | 性质 | 更新时机 |
|---|---|---|
| `index.md` | living | 全局焦点、基线镜像、子系统状态或路由/文件地图变化 |
| `decisions.md` | 只追加 | 重大方向与架构决定（D-001 起） |
| `assets.md` | living | 仓库/资产/产物变化 |
| `knowledge/dagu-roadmap.md` | living | 全机阶段路线、模块拆分或优先级变化 |
| `knowledge/soc-architecture-refactor.md` | living | 四层 SoC 公共底座、硬件单主权与重构台账演进 |
| `knowledge/syshook-architecture.md` | living | SysHook 内核驱动、声明式 `hooks/` 与 Phase 1–3 演进 |
| `knowledge/bringup-playbook.md` | living | 驱动移植规范、门禁或调试通道演进（含 D-019 硬门禁） |
| `knowledge/scripts-catalog.md` | living | `scripts/` 与 `scripts/dagu/`（`dagu.mk` 等）增删/引用变化 |
| `knowledge/repo-placement.md` | living | 落点/禁止清单变化 |
| `knowledge/build-chain-2026-11-30.md` | living | 构建链实测与流程变化 |
| `knowledge/hardware.md` | living | 硬件事实增补 |
| `knowledge/project-mechanics.md`、`unixnu-official-flow.md` | living | 构建机制 / 官方流程变化 |
| `tools/README.md` | living | `_work/tools/`（`build`/`forensics`/`dual_sys`/`monitor`/`web-diag`）用法变化 |
| `modules/env/status.md`、`notes.md` | living / 追加 | 环境状态 |
| `modules/bringup/status.md`、`notes.md` | living / 追加 | 真机启动状态 |
| `modules/display/status.md`、`notes.md`、`park.md` | living / 追加 | 显示子系统状态、零拷贝直扫与横屏专题 |
| `modules/gpu/hardware/*`、`evidence/*`、`known-facts.md`、`sk-verify.md`、`gpu-audit-master.md`、`irq-design.md` | living / 追加 | GPU 硬件事实、取证与审计底账（进度/架构权威在 `../package/Adreno650/{PLAN,ARCHITECTURE}.md`） |
| `modules/sensors/design.md`、`hardware/p0-facts.md` | living | 传感器 Hub 设计与 P0 硬件/ABI 事实 |
| `modules/audio/design.md`、`s0-facts.md` | living | 音频拓扑、S0 实证与分阶段路线 |
| `modules/media/mediaserverd-downward-plan.md` | living | 21H461 `mediaserverd` 向下驱动（Audio/Video/Camera）总路线 |
| `modules/usb/status.md` | living | USB 复合描述符、usbmux 因果链、`usb.*` 命令与验收 |
| `modules/charging/status.md` | living | SMB5 提流策略、SW JEITA 与 `chg.*` 验收 |
| `modules/bluetooth/status.md`、`phase-{b,c}-design.md`、`phase-c2-plan.md` | living | QCA6390 蓝牙全栈设计与实机验收 |
| `modules/wifi/status.md`、`phase-{b,c}-design.md`、`settings-interface-audit.md` | living | QCA6390 Wi-Fi（PCIe/SMMU/MHI/ath11k/en0）设计与验收 |
| `modules/video/design.md`、`m2-apple-d5500-spec.md`、`m2-iosurface-bind-table.md`、`m4-iosurface-nv12-spec.md`、`m5-iris2-encode-spec.md`、`m51-vtparavirt-ver3-spec.md` | living / 定稿 | IRIS2 / `AppleD5500` / `IOSurface` / `VtParavirt` `,ver=3` 硬件与协议权威规格（进度/架构权威在 `../package/Video/{PLAN,ARCHITECTURE}.md`） |

---

## 6. `_work/` 目录布局

```text
_work/                         # 独立 git 仓（远端 UniXNU-dagu-docs）；顶层封闭白名单
├── index.md                   # 本文：全局焦点、基线、子系统表、里程碑与路由
├── decisions.md               # 重大方向决策（只追加）
├── assets.md                  # 资产清单
├── knowledge/                 # 跨模块通用知识（架构、路线、构建、脚本、硬件）
├── modules/<模块>/            # 按模块归口（代码仓已有 PLAN/ARCHITECTURE 时不重复建）
├── tools/                     # 跨模块工具：build / forensics / dual_sys / monitor / diag / web-diag
├── third-party/               # 第三方只读参考
└── tmp/                       # 临时产出兜底（.gitignore 忽略）
```

## 7. 规则

- 仓库边界、命名、提交、验收规则见 [`../AGENTS.md`](../AGENTS.md) 与 [`../work-rules.md`](../work-rules.md)。
- 构建输出在 `../out/`，待测镜像归档在工作区顶层 `../../gen/img/`（**严禁**放进 `UniXNU-dagu/gen/img/`），密钥备份在 `../../gen/key/`。
- 临时产物一律写 `tmp/`（`_work/tmp/` 或 `_work/modules/<m>/tmp/`），不提交。
