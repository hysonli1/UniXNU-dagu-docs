# `dagu` 蓝牙 Phase A 状态（QCA6390 · GENI SE6 UART · `HCI_Reset`）

> 状态：**M5 蓝牙 Phase A 满分验收（`v66`，2026-12-10）**——`bt.probe` 在真机打印 `outcome=ok stage=9`，
> `EDL_PATCH_VER_REQ` 与 `HCI_Reset` 都在毫秒级拿到正确应答（`status=0x00`、`rx_tail=-`、零丢包）。
> Phase A 的目标不是"点亮蓝牙栈"，而是**一次诚实的测量**：主机侧传输（SE6 + GENI UART + 脚位 + 供电）成立。
> **唯一事实源**：代码 `package/drivers/Bluetooth/`（`DaguBtProbe.{h,cpp}` 带硬件的半 + `DaguBtCore.h` 纯决策/纯变换 + `DaguBtHciTrace.h` H4 环）、
> 构建 `package/drivers/Bluetooth/build.mk`（GNU Make：`scripts/dagu/dagu.mk` 显式 include → `build/dagu/libDaguBluetooth.a`，`board.toml [kernel] archives` 已登记）、控制台 `bt.*`。
> 本文只记录**验收证据、硬件铁证、踩坑史、门控与后续**，不重复代码注释与逐寄存器出处（那些在 `DaguBtCore.h` 文件头）。
> 证据级别沿用 `work-rules.md` §2 四档：`已实测` / `已读取` / `待验证` / `已排除`。所有地址/哈希/计数于 2026-12-10 重新核实。
> **2026-12-10 追加**：Phase B（`bt.phaseb`）已在 `v68` 真机满分——`outcome=ok stage=17`、3.2 Mbit/s 切速、
> 777 片 TLV + 24 片 NVM 下载、版本跃升到 BT 5.2、3 秒扫描收到 4 台真实 BLE 设备。详见 **§8**。
> **2026-12-10 再追加**：Phase C-1 已在 `v73`/`v75` 真机验收——SE6 的 GIC **SPI 607 / INTID 639** 是真中断、原生 QCA IBS 被吸收（`v73`），`bt.sk start` 把 `com.apple.uart.sk.bluetooth` 与它的 Skywalk kpipe 架到 SE6 上（`v75`，零 panic）。详见 **§9**；下一阶段见 [`phase-c2-plan.md`](phase-c2-plan.md)。
> **2026-12-17 目录与构建同步（D-033 → D-036/D-037）**：`package/` 已重组为四层 `core / soc / drivers / _NO_USE`，
> 本模块已归位 **`package/drivers/Bluetooth/`**（D-037 前为 `Bluetooth/` 一级目录，产物 `libDaguBluetooth.a`）；公共层 `package/core/Common/{debug,hwmonitor,bootlog,mmio,fs,init}`、
> SoC 层 `package/soc/Qcom/`、板级编排 `package/core/Board/`、内核钩子 `package/core/SysHook/`。
> 构建自 `72b02b3` 起不再有每模块 Python 脚本：统一 `scripts/dagu/dagu.mk` + `package/drivers/Bluetooth/build.mk`
> （固件 blob 由 `scripts/dagu/dagu-cc.py gen-bt-fw` 生成到 `build/dagu/obj/Bluetooth/DaguBtFirmwareBlob.cpp`）；
> 用户态 `dagu-bt-userland.py` 下沉 `scripts/dagu/userland/`；SysHook Phase 3 瘦身完成（`9e1ca1c` / `_work@6dd6f55`，净 −1,231 行）——
> `addon.bin`/`launchd` 编排唯一归 `scripts/dagu/compose-hooks.py`，`build-boot.sh` 自动加载 `build/hooks/hooks-build.env`（`NO_HOOKS=1` 可关）；
> 存储已是 Wave 2 单 47 GiB APFS 整盘容器（`package/drivers/UfsDisk/`，无 Data seed `boot.img`）。
> 本文以下所有寄存器、日志、哈希与验收事实一律不变，仅路径与构建入口按现行布局校正。

---

## 1. 验收结论（已实测）

| 项 | 值 |
|---|---|
| 归档镜像 | `gen/img/boot-v66-bt-se6-wifi-alloc-20261210.img`（`169,926,656 B`） |
| SHA-256 | `d229ff91b4929e2012f6e5aa8de3854532f685eb15aff8bf14f895fa66c6a0a9`（2026-12-10 复算一致） |
| host 门禁 | **774 checks PASS** + `DaguBtProbe.cpp` `-fsyntax-only` 类型检查通过（`sh package/drivers/Bluetooth/tests/run-host-tests.sh`） |
| 真机结论 | `bt.probe` → **`outcome=ok stage=9`**：ROM 版本读取 + `HCI_Reset` 双双成功 |
| 丢包 | RX 环零残留（`rx_tail=-`），无超时、无重试、无 `tx-fail` |

`ok` 是 12 个 outcome 里**唯一**宣称"控制器的 HCI 应答已完成"的值；`rom-alive` 只说明 ROM 阶段活着
（`EDL_PATCH_VER_REQ` 有答、`HCI_Reset` 静默），两者不可混读——这是 Phase A 判据设计的核心。

---

## 2. 真机硬件铁证（`v65`/`v66` 实测定案）

### 2.1 总线/时钟：QCA6390 BT 实接 **SE6**，不是 SE5

| 项 | 值 | 出处 |
|---|---|---|
| SE 基址 | **`0x998000`**（`0x4000` 窗口） | `kona-qupv3.dtsi`：`qupv3_se6_i2c/spi/4uart` 的 `reg` |
| 索引 | QUPv3 **wrap0 的第 6 个 SE**（wrap0 base `0x980000`，stride `0x4000`） | 与脚位 `qup6` 的"6"是同一个 6 |
| SPI / 中断 | **SPI 607** | `msm_geni_serial` 的 SE6 实例 |
| RCG | **`0x17730`**（`gcc_qupv3_wrap0_s6_clk_src`，`mnd_width=16`、`hid_width=5`、`flags=HW_CLK_CTRL_MODE`） | `gcc-kona.c:720-728` |
| 分支 halt 状态 | **`0x1772C`**（bit31 = 仍在 halt） | `gcc-kona.c:2815-2816` |
| 分支投票寄存器 | **`0x52008` BIT(16)**（全 QUP 分支共用一张投票表） | `gcc-kona.c`：每个 `gcc_qupv3_wrapN_sM_clk.enable_reg` |

早期实现一度按 **SE5（`0x994000`）** 编程；`v66` 审计把"wrap0 索引 = `qup6` 脚位组 = `qupv3_se6_4uart` = `/dev/ttyHS0`（Android BT HAL 打开的那个口）"三处对齐后定案 SE6，**一发改到 SE6 即通关**。

### 2.2 脚位：NORTH tile，`qup6` func=1

| 信号 | GPIO | 物理块 |
|---|---|---|
| `CTS` | **16** | TLMM `0x0F000000` + NORTH `0x00900000` + `0x1000*id` |
| `RTS` | **17** | 同上 |
| `TX` | **18** | 同上 |
| `RX` | **19** | 同上 |
| `bt-en`（DT `qca,bt-reset-gpio`） | **21** | 复位门控线：先拉低再释放，模组才拿到真正的 power-on reset |
| `sw_ctrl` | **124** | 模组 strap（**只读判定**，不是门控；`qup_l5` 在本板当普通 GPIO） |

四线全部 `func=1`（`qup6`），来源 `pinctrl-kona.c:1456-1459`（`PINGROUP(16..19, NORTH, qup6, ...)`）；
SoC 固定角色序为 `CTS(16) RTS(17) TX(18) RX(19)`，探针为每个角色单独映射、单独读回比对。
`v65` 的"脚位映射"修复就是让**角色→pin→物理块**这三张表由同一份定义生成，而不是各写一份。

### 2.3 供电：5 轨 RPMh（经 AOP 命令库 + RSC drv-2 Active TCS 1）

| 轨 | 资源 | 电压 | DT 依据 |
|---|---|---|---|
| `VDDIO` | `smpa4` | **1800 mV** | `fdt.dts:8130` `vdd-wlan-io-supply = <&pm8150_s4>`（BT/Wi-Fi 共用） |
| `AON` | `smpa6` | **950 mV** | `fdt.dts:39780` `qca,bt-vdd-aon-supply = <&pm8150_s6>` |
| `DIG` | `smpa6` | **950 mV** | `fdt.dts:39781` 同一个 `pm8150_s6` phandle ⇒ **`dig` 与 `aon` 共用 `smpa6`**（不是两颗） |
| `RFA1` | `smpa5` | **2000 mV** | `fdt.dts:39782` `qca,bt-vdd-rfa1-supply = <&pm8150_s5>` |
| `RFA2` | `smpc8` | **1350 mV** | `fdt.dts:39783` `qca,bt-vdd-rfa2-supply = <&pm8150a_s8>` |
| `ASD` | `ldoa16` | **3024 mV** | `fdt.dts:39784` `qca,bt-vdd-asd-supply = <&pm8150_l16>` |

安全姿态：**只投票、从不禁用**；共享投票寄存器（`0x52008` / TCS 1）一律读-改-写，保留 audio/touch/backlight/USB 已占的位；
每轨投票都有超时上界。旧的映射表曾把 `dig` 写成 `smpc8`、`rfa2` 写成 `ldoa16` 且缺 `asd`/`VDDIO`，已在 `v63/v64` 段修正。

---

## 3. `v66` 真机 `bt.probe` 实测输出（逐字段解读）

| # | 动作 | 实测 |
|---|---|---|
| 8 | `EDL_PATCH_VER_REQ` = `01 00 fc 01 19` | **2.4 ms 返回 21 B** ⇒ `struct rome_version`：**QCA6390 Hastings v2.0**，`soc=0x400a0200`、`rom=0x0200`、`product=0x10`、`patch=0x0d2b` |
| 9 | `HCI_Reset` = `01 03 0c 00` | **3.6 ms 返回 `04 0e 04 01 03 0c 00`**（H4 event `0x0e` Command Complete，`status=0x00`） |

- 帧解：`01` = H4 command、`00 fc` = opcode `0xFC00`（LE）、`01` = plen、`19` = 子命令 `EDL_PATCH_VER_REQ_CMD`（`btqca.h:21/24`）；21 B 应答是 QCA6390 ROM 实际回的形状（`0x0E` Command Complete 携带 `struct rome_version`），两种应答形状（直答 / 事件封装）都解过。
- `rx_tail=-`：读走最后一个 HCI 事件后 RX FIFO 无剩余字节 ⇒ 没有"下一次对话被上一次的尾巴污染"这类偶发。
- 两次交换都在毫秒级、无重试 ⇒ 瓶颈从来不是波特率，而是**谁在驱动哪个 SE**（§2.1）。
- 链路参数：`115200 8N1`、SE6 时钟 7.3728 MHz、分频 4、`OSR=16`（QUPv3 2.5.0 采样 16×）⇒ **`S_CLK_CFG=0x41`**（`SER_CLK_EN | 4<<4`）；FIFO 模式（非 DMA），TX 4×8 / RX 1×8 打包。

---

## 4. 排查踩坑史（`v61`→`v66`，每一版只前进一步）

| 镜像 | 这一步回答了什么 | 结果 |
|---|---|---|
| `v61` `boot-v61-bt-phase-a` | RCG 能不能按 `clk-rcg2` 的姿势起来 | ❌ `clk-fail`：`HW_CLK_CTRL_MODE` / `CMD_ROOT_EN` 的语义按"普通 RCG"读错，且 `bt.*` 控制台解析 off-by-one（命令名与参数各错一位） |
| `v62` `boot-v62-bt-wifi-phase-a` | GENI 打包与采样率 | ❌ 起得来但发不出：补齐 TX/RX packing、`OSR=16`、`S_CLK_CFG=0x41`、水位与 `RFR` 水位 |
| `v63` `boot-v63-bt-txfix-wifi-phaseb` | TX 序列器为什么不完成 | 修 TX 发起路径；同时把 5 轨 RPMh 投票接上 |
| `v64` `boot-v64-bt-edl-wifi-cb72` | 模组上电后**第一次**说话 | ✅ `EDL_PATCH_VER_REQ` 首帧有答（`rom-alive`），证明"线通了"；`HCI_Reset` 仍静默 |
| `v65` `boot-v65-bt-pinfix-wifi-parf` | 脚位是不是接对了 | 角色→pin→物理块三表统一，四线 `qup6` 读回一致；仍非 `ok` |
| `v66` `boot-v66-bt-se6-wifi-alloc` | 到底哪个 SE | ✅ 审计定案 **SE5→SE6**，一发通关：`outcome=ok stage=9` |

顺手修掉的隐患：`bt.probe loopback`（SE 内部回环，`SE_UART_LOOPBACK_CFG=1`，5 字节 `01 55 AA 00 FF`）
曾**漏映 `gGcc` 窗口**就直接读 GCC 寄存器；现在入口有守卫（`DaguBtProbe.cpp:682-686`：窗口未映射即
`LOOPBACK_NO_WINDOW` 退出），host 测试把这条守卫钉住，避免"空指针读成 0 却报告成 clk-fail"的假象。

---

## 5. 命令与门控

| 项 | 值 |
|---|---|
| 引导参数 | `dagu-bt`：缺省/`0` = 完全不碰硬件（`bt.*` 只答已记录状态）；`1` = 在 boot call site 跑一次 Phase A。**没有** `2`——Phase B 不挂在引导参数上（它要重写控制器 RAM，属于"人按了才做"的事，入口是控制台 `bt.phaseb`） |
| 复位开关 | `dagu-bt-reset`：`1`/缺省 = 走 GPIO 21 的 `bt-reset` 脉冲；`0` = 只读 `sw_ctrl`、不打扰已在跑的模组（要重跑 `bt.probe` 而不重置上一轮 HCI 会话时用） |
| 阶段 | `stage` 1..9 = Phase A（9 = `HCI_Reset` 应答已解析），10..17 = Phase B（`firmware`/`switch`/`verify`/`tlv`/`nvm`/`reset`/`version`/`scan`，见 §8.3）；失败时它就是"卡在哪" |
| outcome | Phase A 12 档：`idle` / `ok` / `no-window` / `clk-fail` / `no-fw` / `tx-fail` / `rx-timeout` / `bad-event` / `status-nonzero` / `busy` / `rom-alive` / `no-power`；`bt.phaseb` 另有 15 档 `DaguBtPhaseBOutcome`（`idle`/`ok`/`no-firmware`/`no-phase-a`/`clk-fail`/`tx-fail`/`rx-timeout`/`bad-event`/`status-nonzero`/`baud-fell-back`/`tlv-fail`/`nvm-fail`/`fw-not-live`/`scan-fail`/`busy`），语义见 §8.3 |
| 控制台 | `bt.status`（Phase B/C-1 各自的小结行 + 模式/复位开关/outcome/stage/环形缓冲计数）、`bt.probe`（惰性初始化后整序列重跑）、`bt.probe loopback`（SE 内部 5 字节回环，不需要模组/轨/脚位——"UART 一个字节都没出来"时先跑它）、`bt.phaseb [slow]`（Phase B 全套：3.2 Mbit/s 切速 → TLV/NVM 下载 → 版本复核 → 3 秒被动扫描；`slow` = 始终留在 115200 的止损路径）、`bt.irqtest [slow]`（Phase C-1：把 SE6 的 SPI 607 接成真中断、跑两次 HCI 往返；`slow` = 先把链路放回 115200）、`bt.sk [status\|start\|stop]`（Phase C-1：起停 `com.apple.uart.sk.bluetooth` 的 Skywalk 传输；裸 `bt.sk` 只读、不启动）、`bt.trace`（H4 环 raw dump）、`bt.help` |
| 依赖方向 | 只链接 `package/core/Common/debug`（v2，`TAG_BLUETOOTH/BT_CORE`）；两个入口是纯 C（`dagu_bt_probe_init` / `dagu_bt_handle_command`），控制台由 `package/drivers/Usb` **弱导入** ⇒ 没有本 archive 时命令自然落空 |
| 失败姿态 | 每次轮询有界、永不 panic、永不阻塞启动；`no-fw` 单独成一档，因为"SE 里是 I2C 固件"和"控制器不应答"是两种完全不同的病 |

---

## 6. 后续（Phase B / C-1，`v68`/`v75` 已验收 → §8/§9）

- Phase A 到此**只**证明了主机侧传输。HCI version 读取、QCA VS 命令、3.2 Mbit/s 切速、TLV/NVM 下载、版本跃升、
  被动扫描在 `v68` 已全部真机跑通（§8）；Phase B 的入口是控制台 `bt.phaseb [slow]`，不是新的 `dagu-bt` 等级。
- Phase C-1（`v73`/`v75`，§9）把"SE6 上有一个能收发 HCI 的驱动"推进到"SE6 上有一个 iPadOS 认的传输"：真中断 + 原生 IBS 吸收 + `com.apple.uart.sk.bluetooth`/Skywalk kpipe/`kern.qbt_*` 三件套；下一阶段 C-2 见 [`phase-c2-plan.md`](phase-c2-plan.md)。
- 遗留小项：SE 时钟只在探针期间被投票，长时间空闲后是否会被其它投票者收回（`CBCR` 语义）尚未观测；
  若 Phase B 要常驻 HCI，需要把这条分支投票改成持有式。

---

## 7. 复现与证据索引

```sh
# 纯决策层 + 内核半类型检查（含 H4 帧、解析器、时钟算术、TLMM 映射、HCI 环、loopback 守卫）
sh package/drivers/Bluetooth/tests/run-host-tests.sh      # 1,742 checks PASS（`v75`）
```

| 证据 | 位置 |
|---|---|
| 硬件事实与出处（SE6/RCG/halt/投票/脚位/轨/波特率/`S_CLK_CFG=0x41`） | `package/drivers/Bluetooth/DaguBtCore.h` 文件头 + §1–§8 |
| outcome/stage/loopback 状态机与判据（纯函数，host 全测） | `DaguBtCore.h` §9/§9b |
| 内核半：映射、脚位、RCG、GENI 编程、H4 收发、`bt.*` | `package/drivers/Bluetooth/DaguBtProbe.cpp` |
| 引导参数与控制台契约 | `package/drivers/Bluetooth/DaguBtProbe.h` |
| H4 事件/命令环（`bt.trace`） | `package/drivers/Bluetooth/DaguBtHciTrace.h` |
| host 测试与门禁 | `package/drivers/Bluetooth/tests/bt_host_tests.cpp`、`tests/run-host-tests.sh` |
| 构建登记 | `board.toml [kernel] archives`（`dagu/dagu-make.py all`）、`scripts/dagu/dagu.mk`、`package/drivers/Bluetooth/build.mk` |
| 镜像与哈希（Phase A） | `gen/img/boot-v66-bt-se6-wifi-alloc-20261210.img` |
| 镜像与哈希（Phase B） | `gen/img/boot-v68-bt-phaseb-wifi-phaseb-done-20261210.img`（SHA-256 见 §8.1） |
| 镜像与哈希（Phase C-1） | `gen/img/boot-v73-wifi-iova-bt-ibs-20261210.img`、`gen/img/boot-v75-wifi-civac-ap-bt-oid2-20261210.img`（SHA-256 见 §9.1） |
| Phase C-1 规格（`bt.irqtest` / `bt.sk` / `kern.qbt_*` 的 OID2 契约） | `package/drivers/Bluetooth/DaguBtTransportCore.h`、`DaguBtSkCore.h` |
| Phase C-2 实施计划（BlueTool/QcaBTType0 union-mount + TrustCache + ADT） | [`phase-c2-plan.md`](phase-c2-plan.md)、[`phase-c-design.md`](phase-c-design.md) §C-2 |
| Phase B 规格（stage 10..17 / 切速 / TLV+NVM / outcome / SHA-256） | `package/drivers/Bluetooth/DaguBtPhaseB.h`、`DaguBtFirmware.h` |
| 路线图归口 | [`../../knowledge/dagu-roadmap.md`](../../knowledge/dagu-roadmap.md) §M5 |

---

## 8. Phase B 真机满分验收（`v68`，2026-12-10）

### 8.1 结论

| 项 | 值 |
|---|---|
| 归档镜像 | `gen/img/boot-v68-bt-phaseb-wifi-phaseb-done-20261210.img`（`169,926,656 B`） |
| SHA-256 | `3e07b27c2c79c4959bbbec487e7e4e64a2cd63c24961d35ea8dec36ec252b0a4`（2026-12-10 复算一致） |
| host 门禁 | **1,128 checks PASS**（`sh package/drivers/Bluetooth/tests/run-host-tests.sh`）+ `DaguBtProbe.cpp` `-fsyntax-only` 类型检查 |
| 真机结论 | `bt.phaseb` → **`outcome=ok stage=17`**（17 = `scan`，Phase B 最后一级） |
| 切速 | 3.2 Mbit/s：SE6 时钟 **51.2 MHz** = `GPLL0_OUT_EVEN` 300 MHz × **64 / 375**、divider 1；切速后先在**新速率上**做一次真实 HCI 往返（`verify`）才继续下载 |
| 固件下载 | **777 片 TLV + 24 片 NVM** 全部通过，共 **927 ms**；NVM 只改**内存副本**：`patched=2/50 tags`，tag 17 的 `baud +1=0x11`、tag 27 DeepSleep 关、tag 2 `BD_ADDR` 保留 |
| 版本跃升 | ROM `HCI 9 / LMP 9 sub 3371` → **BT 5.2 `HCI 11 / LMP 11 sub 10220 (0x27ec) / mfg 29`** |
| 身份 | `BD_ADDR` 从 NVM tag 2 读出正常 |
| RF 实证 | 3 秒被动扫描实收 **7 条报告 / 4 台真实周边 BLE**（RSSI `-67 / -91 / -98 / -100 dBm`） |

`v68` 是**一条命令一次跑穿 10..17 全部八级**：中间没有降级、没有重试、没有落回 `baud-fell-back`。

### 8.2 原厂固件（本地输入，不入库）

| 文件 | 字节 | SHA-256 |
|---|---|---|
| `htbtfw20.tlv` | 188,628 | `37293f3583b9ebbbb6e7b5db7f3c8265bf732e4d56e10901a3ea5d93b6cb8968` |
| `htnv20.bin` | 5,733 | `7357f445b61276093820c8ec4a53e4988be286bbbc728b3e3527c5f146cfc182` |

- 落点：`package/drivers/Bluetooth/firmware/`（**gitignored**）；来源（平板 `/vendor/firmware_mnt/image/`，HyperOS 2.0.10.0）与哈希登记在
  `proprietary-files.txt` 的 `bt/htbtfw20.tlv` / `bt/htnv20.bin` 两行；说明见 `package/drivers/Bluetooth/firmware/README.md`。
- 构建期：`scripts/dagu/dagu-cc.py gen-bt-fw`（`package/drivers/Bluetooth/build.mk` 调用）读这两个文件、**校验 SHA-256**，生成 `build/dagu/obj/Bluetooth/DaguBtFirmwareBlob.cpp`
  （`const UINT8[]` + 长度 + 摘要字符串）**嵌进内核**——真机上跑的就是被钉住的那两份字节，摘要不符直接构建失败。
- 缺文件仍可构建：脚本退化为空桩（`bytes=0` / `dagu_bt_firmware_present=0`），`bt.phaseb` 在碰控制器之前答 `outcome=no-firmware`。
- 为什么必须是 `ht*20` 这组名字：`EDL_PATCH_VER_REQ` 答 `soc=0x400a0200` ⇒ `rom_ver=((soc&0xF00)>>4)|(soc&0xF)=0x20`（`btqca.c:351-352`），
  本板跟随 CAF/Hastings 分支命名；`signature`/`product_id` 由 ROM 判定，第三方副本"看起来一样"也不算基线。

### 8.3 `ok` 的确切含义

`stage` 继续 Phase A 的编号，10..17 依次为 `firmware` / `switch` / `verify` / `tlv` / `nvm` / `reset` / `version` / `scan`
（`DaguBtPhaseB.h` 末尾的 `DAGU_BT_PHASEB_STAGE_*`）。`outcome=ok` 要求八级全过，且只有在这一串都成立时才给：

1. 两个 blob 的 type/range 检查通过（`0x01` TLV、`0x02` NVM）；
2. RCG 切到 51.2 MHz 并**在新速率上**用一次真实 HCI 往返确认（只切不验 ⇒ `baud-fell-back`）；
3. 777 片 TLV 与 24 片 NVM 每一片都拿到应答（任一片被拒 ⇒ `tlv-fail` / `nvm-fail`）；
4. 下载后 `HCI_Reset` 成功，且版本元组**确实变了**（没变 ⇒ `fw-not-live`——这是"补丁跑完了但没生效"唯一可判的形状）；
5. 3 秒扫描窗口收到至少一条可报告的广播 ⇒ **真实 RF 在场**，而不是"命令被接受"。

每种病一个 outcome（15 档，见 §5）、`bt.status` 一眼指出停在哪一级、`bt.phaseb` 可原样重跑——
RAM patch 不持久，最坏只是回到 ROM，不存在"刷砖"这个失败面。

### 8.4 Phase B 新增的雷

- **`fw-not-live` 不是"下载没成功"**：TLV/NVM 全绿而版本没动 = 补丁被 ROM 接了但没生效（`download_mode`/`product_id` 不匹配的典型形状）。
  先查 blob 来源与摘要，别去调波特率。
- **`slow` 路径必须把 NVM tag 17 的 baud code 写 `0x00`**：留 `0x11` 会让控制器下载后回到 3.2 Mbit/s，而 UART 还停在 115200 ⇒ 假死。
- **NVM 只改副本**：`htnv20.bin` 文件本身一个字节都不写（哈希在构建期已校验）。
- **切速失败不是"再试一次"**：RCG 那行没 latch 就是 `clk-fail` 立即退出；此时改跑 `bt.phaseb slow`（全程 115200）仍能完成下载——
  这正是两档参数存在的理由，而不是给 fast 路径做重试。

---

## 9. Phase C-1 真机验收（`v73` + `v75`，2026-12-10）

### 9.1 结论

| 项 | 值 |
|---|---|
| 归档镜像（中断） | `gen/img/boot-v73-wifi-iova-bt-ibs-20261210.img`（`169,926,656 B`） |
| SHA-256（中断） | `71b8bfd52988b2d38bbd2e8759ac1a4d7109c2ce2397e1863ef2840c9c84d1f2`（2026-12-10 复算一致） |
| 归档镜像（Skywalk） | `gen/img/boot-v75-wifi-civac-ap-bt-oid2-20261210.img`（`169,926,656 B`） |
| SHA-256（Skywalk） | `ecc8fc7ef3810646259b3c4332ad4b17aa5727f5b291ffba812789df71dc3ff9`（2026-12-10 复算一致） |
| host 门禁 | **1,742 checks PASS**（`sh package/drivers/Bluetooth/tests/run-host-tests.sh`）+ 内核半 `-fsyntax-only` 类型检查 |
| 中断结论 | `bt.irqtest` → **`ok=1`**：SPI 607 / INTID 639 是真中断，且原生 IBS 控制字节不再污染 H4 帧流 |
| 用户态结论 | `bt.sk start` → **`state=running`**：`kern_control` + Skywalk kpipe + 三个 `kern.qbt_*` sysctl 全部就位，**零 panic** |

C-1 不延长 Phase A/B 的 `stage` 编号：它自己的判据是 `bt.irqtest` 的一行 `irq` 与 `bt.sk` 的一行 `[bt sk]`，两行都要求"对端真的在说话"，而不是"命令被接受"。

### 9.2 `v73`：SE6 SPI 607 真中断 + 原生 QCA IBS

`bt.irqtest` 的验收行（`bt.status` 里也会印同一行）：

```text
[bt] irq spi=607 intid=639 count=6 wakes=2 rx_bytes=28 rx_frames=2 poll_fallback=0 ok=1
```

- **SPI 607 / INTID 639 是真中断**：`count=6` 次进 ISR、`wakes=2` 次真的唤醒了睡眠中的等待者（不是每次都有等待者，`wakes < count` 是正常形状）；两次 HCI 往返（`Read_Local_Version` + `Read_BD_ADDR`）**在中断驱动下**完成，`rx_bytes=28` / `rx_frames=2` 与两帧应答逐字节相符。
- **`poll_fallback=0`** 是这道门的重点：C-1 之前所有 `bt.*` 都靠轮询 FIFO，任何一次"中断没来就退回去读"都会记在这里；为 0 才允许进 C-2（`phase-c-design.md` §3 R4 的硬门）。
- **原生 QCA IBS**（in-band sleep）：控制器会在 H4 帧之间插三种单字节控制码 **`0xFD`（WAKE_IND）/ `0xFC`（WAKE_ACK）/ `0xFE`（SLEEP_IND）**。重组器把它们**吸收**掉（`0xFD → 0xFC` 的唤醒握手在内部完成），H4 解析器因此只看见真帧。`v72` 曾出现 `rx_bytes=50 rx_frames=0`——五十个 `0xFD`、零个帧：中断本身是好的，坏在没人认得 IBS；`v73` 修的就是这一层。
- 回退姿态：`dagu-bt-sk=0`（板级缺省）时 SPI 607 根本不 attach，`bt.phaseb` 的轮询路径与 Phase A/B 原样可用。

### 9.3 `v75`：`bt.sk start` 把 iPadOS 的"嘴"接到 SE6

`bluetoothd` 不跟驱动说话：它按名打开 `kern_control "com.apple.uart.sk.bluetooth"`、设 channel spec、设 termios，再经 `"com.apple.kpipe.uart.bluetooth"` 的 kernel-pipe nexus 搬字节。C-1 要做到的是让这套**逐字节契约**在 SE6 上成立：

| 环节 | 内容 |
|---|---|
| `kern_control` | `com.apple.uart.sk.bluetooth`（`MAX_KCTL_NAME` 96 B 容量）；五个 option 编号与 `_IOR`/`_IOW` 字段拆分照 Apple 原件逐字对齐，做到"编号或长度写反 = host 测试失败"，而不是"`bluetoothd` 永远连不上" |
| Skywalk nexus | provider 名 `com.apple.kpipe.uart.bluetooth`，由本 archive 注册；**只有一个客户端槽**，第二个客户端被拒（EBUSY 语义）而不是静默共享 FIFO |
| termios | `3200000` 8N1、RTS/CTS、无 `PARENB`——与 Phase B 切速之后的线路状态一致 |
| 动态 sysctl | `kern.qbt_boot` / `kern.qbt_firmware` / `kern.qbt_power_on` 由文件作用域 `sysctl_oid` 在运行期填（不是 linker-set oid）。三者的 `oid_kind` 必带 **`CTLFLAG_OID2`** 且 `oid_version = SYSCTL_OID_VERSION`，否则 `kern_newsysctl` 直接 panic（arm64 上就是启动崩溃）；`CTLFLAG_PERMANENT` 绝不能加 |
| 状态机 | 四态 `IDLE → POWERING → RUNNING → STOPPING`，替代参考实现的三个布尔 + `int boot`；任一步失败也不会把 boot 留在中间态 |

- 名字是 ABI，不是标签：`BlueTool` 用 `sysctlbyname()` 按字符串取 `kern.qbt_power_on`，改名即静默"蓝牙关"。
- `state=running` + `boot=0` + `baud=3200000` + `fw=htbtfw20.tlv@3`：传输已起、`kern.qbt_boot` 已从 `-1`（pending）走到 **0**（控制器应答过）、线路就是 Phase B 下载 TLV 的那一档速率。
- **零 panic** 本身是这一版的验收项：上一轮漏掉 OID2/`oid_version` 就是 arm64 启动崩溃。

### 9.4 下一阶段：Phase C-2

C-2 让 `设置 → 蓝牙` 的开关真能打开、能扫出周边设备（**不配对**，配对属 C-3）：`BlueTool` + `QcaBTType0.dylib` 走 owner Data 的 union-mount（`/usr/lib`、`/usr/sbin`）+ TrustCache + launchd 作业判定。完整清单、补丁形状、门控与回退见 [`phase-c2-plan.md`](phase-c2-plan.md)，设计背景见 [`phase-c-design.md`](phase-c-design.md) §C-2。

**C-2 的前置已经在 C-1 全部兑现**：三个 `kern.qbt_*` OID 已注册、`poll_fallback=0`、`state=running` 已成立；C-2 唯一的内核改动是 `patches/xnu/dagu-bt-addon-mount.patch`（`bt-addon=1` 的门控块），不碰传输层。
