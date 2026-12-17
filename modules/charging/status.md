# `dagu` 充电子系统状态（PM8150B SMB5 安全提流 + 软件 JEITA）

> 状态：**M5 充电 Step 1（`v59` 只读摸底）+ Step 2（`v60` 提流）均已真机验收（2026-12-10）**——Mac USB-C 口从「广告 3.0 A、实跑 500 mA」提到 `icl=2500/2500/2500/2500 mA` + `fcc=2500 mA`，电池由**持续掉电**翻转为**净充入 `−1305 mA`**。
> **唯一事实源**：代码 `package/drivers/Power/charging/`（`DaguCharging.{h,cpp}` 内核半 + `DaguChargingCore.h` 纯决策引擎）、公共层 `package/soc/Qcom/spmi/DaguSpmiV5.h`（SPMI PMIC arbiter v5：窗口布局 / 命令编码 / ownership 解码 / 轮询 / 写闸门，全树唯一一份；原 `package/_Qcom/DaguSpmiV5.h`）、构建 `package/drivers/Power/build.mk` + `scripts/dagu/module.mk`（`libDaguCharging.a` 原由已删除的 `scripts/dagu/dagu-charging.py` 打包）、控制台 `chg.*`。本文只记录**策略与红线、验收证据、后续优化**，不重复寄存器细节与代码注释。
> 证据级别沿用 `work-rules.md` §2 四档：`已实测` / `已读取` / `待验证` / `已排除`。所有地址/哈希/计数于 2026-12-10 重新核实。
> **提交状态（2026-12-17 更新）**：代码早已提交，并随 `package/` 四层重组落到 `package/drivers/Power/charging/` 与 `package/soc/Qcom/spmi/DaguSpmiV5.h`（原记录「仍在工作区 `?? package/Power/charging/`、`?? package/_Qcom/DaguSpmiV5.h`，尚未 commit」已作废）。

---

## 1. Step 1（`v59`）：只读摸底，先回答「瓶颈在哪」（已实测）

Step 1 由 `package/drivers/Power/battery/pmic/DaguPmicPower.*`（原 `package/Sensors/qcom/DaguPmicPower`）的 `sensor.status` 只读镜像充电器，一个 `v59` 镜像采到的事实：

| 项 | 实测值 | 含义 |
|---|---|---|
| `own` | `0/0/0/0` | CHGR `0x210` / DCDC `0x211` / USBIN `0x213` / TYPEC `0x215` 四个外设**全归 AP EE0 所有** ⇒ 本 EE 有写权限，提流在权限上可行 |
| `apsd` | `17/1` | DTC 已完成，协商结果为 **SDP**（标准下行口） |
| `cc` | `3.0 A` | Type-C 口广告能力 3.0 A（Rp 档位） |
| `icl` | `500/500/500/500 mA` | cfg / max / now / aicl 四值一致停在最保守的 SDP 地板 |
| `fcc` | `2000 mA` | 快充电流是 bootloader 留下的值，未被任何人改动 |
| `ovr` / `opt` | `0x00` / `0x03` | ICL_OVERRIDE 未置位（无人接管电流上限）；`opt` 只读镜像，证明未被碰过 |
| `jeita` | `0x00` | **PMIC 自带 JEITA 是关的**，且 iOS 不知道这颗充电器存在 |
| 电池 | `+596 mA`（正=放电） | 插着 Mac 仍在**持续掉电** |

**结论（Step 2 的存在理由）**：端口广告 3.0 A、充电器却只跑 500 mA，因为 APSD 把 Mac 口判成 SDP 后再没人抬过上限——实际只用到线材能力的五分之一。而 `jeita=0x00` 意味着**热保护这一层是空的**：提流必须在同一模块内自带软件 JEITA，不能指望 PMIC。

---

## 2. Step 2（`v60`）：提流 + 软件 JEITA（已实测）

- 镜像：`gen/img/boot-v60-chg-step2-boost-20261210.img`（`169,926,656 B`，SHA-256 `d2f57004b943f6eab127d7f31c302e9a8af1e1f994cd40046488fe0ec660fc98`）；`v59` 摸底镜像为 `gen/img/boot-v59-chg-step1-readonly-20261210.img`（同尺寸，SHA-256 `1f276fbce7af365ab77e962b5eaadf50a5606d6d127c7234721390e2ea0fd67a`）。
- 代码面：`package/drivers/Power/charging/` + 公共 `package/soc/Qcom/spmi/DaguSpmiV5.h`（arbiter 全树共用一份，`DaguCharging.cpp` 自己不再算地址）；host 三套 **329 + 4669 + 93 checks PASS**（`spmi-v5` 329、`charging core` 4669 含 ASan/UBSan 与假 SPMI 端到端、共享 SPMI 消费方 `sensors_hw_test` 93）。

真机验收（Mac USB-C，同一台机、同一份 `chg.status` 只读快照）：

| 项 | `v59`（Step 1） | `v60`（Step 2） |
|---|---|---|
| `icl`（cfg/max/now/aicl） | `500/500/500/500 mA` | **`2500/2500/2500/2500 mA`** |
| `fcc` | `2000 mA` | **`2500 mA`** |
| `ovr`（ICL_OVERRIDE） | `0x00` | **`0x01`**（AP 已接管） |
| 电池净电流 | `+596 mA`（放电） | **`−1305 mA`（充入）**，avg `−1337 mA` |
| 温度区间 | 未判 | `26.6°C`、`zone=normal` |
| 巡检 | 无 | **1 s** SW JEITA 巡检（`100 × 10 ms` hub 心跳） |
| 计数器 | — | `w=5 r=0 e=0`（5 次写全部回读通过、0 拒绝、0 错误） |

- 同一口径下电池电流由 `+596 mA` 变为 `−1305 mA`，跨度约 `1.9 A` ⇒ 提流确实作用在电池端，不只是寄存器读回好看。
- `fcc=2500 mA` 是 `cc=3.0A` 行的策略值（ICL/FCC 同 2500），不是 PMIC 上限。

---

## 3. 安全红线（踩过才写进代码）

1. **只写四个寄存器，多一个都不行**：`0x1340` USBIN_CMD_IL（bit0 = USBIN_SUSPEND）、`0x1342` USBIN_CMD_ICL_OVERRIDE（bit0 = ICL_OVERRIDE）、`0x1370` USBIN_CURRENT_LIMIT_CFG、`0x1061` CHGR_FAST_CHARGE_CURRENT_CFG，全部 **50 mA/LSB**（不是 25 mA——那只是 JEITA CCC 降压寄存器 `0x92/0x93`，本模块不碰）。
2. **绝不写**：`0x1070` CHGR_FLOAT_VOLTAGE_CFG（充电截止电压是电池安全参数，属 bootloader 的 pack 专属设定）、`0x1067/0x1068` ADC_ITERM_UP_THD（终止电流错了要么永不终止、要么早停）、BATIF `0x1240` SHIP_MODE_REG（船运模式必须是操作者的显式动作，绝不能是充电周期的副作用）。**这些在策略层就被拒，不到传输层**。
3. **EE0 校验**：写之前先查 arbiter ownership 表（`cnfg 0x700 + 4*apid` 低 3 位），与 arbiter 自身的判据（`write_ee != ee` ⇒ `-EPERM`）一致；`DaguSpmiV5WriteByte()` 对每个字节再验一次 ⇒ 即便 PPID 解析错，也放不进 FIFO。
4. **3000 mA 硬夹**：ICL/FCC 双轨上限 3000 mA（raw ≤ 60），编码器同样夹。PM8150B 参数表允许更高（`usb_icl` 5 A / `fcc` 8 A）——**正因如此夹在策略层**，不留给寄存器位宽。
5. **软件 JEITA**（`jeita=0x00` 的直接后果）：`≥42.0°C` 或 `≤10.0°C` → 双轨降到 `≤1000 mA`；`≥48.0°C` 或 `≤0.0°C` → suspend（CMD_IL bit0 = 1）；恢复窗口 `3.0..45.0°C` 带迟滞（47°C 不复充、3°C 才复充）；温度不可得或不可信（`-50..150°C` 窗外）→ 走 `1.5 A` 保守行，**绝不猜温度**。
6. **写后回读**：每次写都读回比对，不一致计 `mismatches`（`v60` 为 0）；写序照 Linux `smblib_set_icl_current`——先 ICL cfg、再 override、再 FCC、**最后 unsuspend**。

---

## 4. 命令与门控

| 项 | 值 |
|---|---|
| 引导参数 | `dagu-chg`：缺省/`1` = 允许写四个白名单寄存器；`0` = 只读 probe（照常打一整轮决策，便于不写就量一次启动） |
| 节拍 | `dagu_charging_tick()` 由板级 10 ms 心跳驱动，每 `100` tick（1 s）跑一轮；不自己开定时器 |
| 控制台 | `chg.status`（端口档位/温区/上次决策/已编程寄存器/计数器）、`chg.limit <mA>`（双轨临时上限，0 = 清除，夹到 3000 mA 且不超端口行）、`chg.en <0/1>`（立刻挂起/恢复输入）、`chg.apply`（无视寄存器现状整轮重下）、`chg.help` |
| 依赖方向 | 温度经 `dagu_sensor_get_battery_temp_dc()` **弱导入**（无 Sensors 也能链接，缺读数走保守行）；`chg.*` 由 `package/drivers/Usb` 弱导入 |

---

## 5. 后续优化（不阻塞已验收能力）

- **SPMI observer 与 Sensors 合并采样**：现在 `DaguPmicPower`（2 s）与 `chg.*`（1 s）各走一遍 `obsrvr` 通道，偶发 `perr=3` / `errs=8`（读失败计数，UI 无感知）。计划把两侧合并成一次共享采样，既消掉重复读也把 `perr` 归零——与 M1 遗留项「`DaguButtons` 10 ms 与 `DaguPmicPower` 2 s 未共锁」是同一笔账。
- 端口档位表（`cc=3.0A` / `cc=1.5A` / DCP / SDP）已按类别固定，后续可按实测温升与线材再收一格；`chg.limit` 已提供运行期临时上限，不需要重新烧镜像。

---

## 6. 复现与证据索引

```sh
# 决策引擎 + 内核半（-fsyntax-only + 无静态构造函数检查，ASan/UBSan）
sh package/drivers/Power/charging/tests/run-host-tests.sh
# 公共 arbiter v5
sh package/soc/Qcom/{spmi,rpmh}/tests/run-host-tests.sh
# 共享 SPMI 消费方回归
sh package/drivers/Sensors/tests/run-host-tests.sh
```

| 证据 | 位置 |
|---|---|
| 策略/白名单/写序的设计理由 | `package/drivers/Power/charging/DaguChargingCore.h` 文件头（含 `v59` 原始读数与「50 mA/LSB 不是 25」的证据链） |
| arbiter v5 事实与写闸门 | `package/soc/Qcom/spmi/DaguSpmiV5.h` |
| 内核半：映射/ownership/一轮 observer pass/`chg.*` | `package/drivers/Power/charging/DaguCharging.cpp` |
| 镜像与哈希 | `gen/img/boot-v59-chg-step1-readonly-20261210.img`、`gen/img/boot-v60-chg-step2-boost-20261210.img` |
| 路线图归口 | [`../../knowledge/dagu-roadmap.md`](../../knowledge/dagu-roadmap.md) §M5 |
