# 蓝牙 Phase B 设计：TLV+NVM 下载 · 3.2 Mbps · `HCI_Reset` 复验 · BLE 实扫

> 状态：**设计（未上机）**。Phase A 已于 `v66` 在真机满分通关（[`status.md`](status.md) §1/§3）：
> `EDL_PATCH_VER_REQ` `2.4 ms` 回 21 B → **QCA6390 Hastings v2.0**（`soc=0x400a0200`、`rom=0x0200`、
> `product=0x10`、`patch=0x0d2b`），`HCI_Reset` `3.6 ms` 回 `04 0e 04 01 03 0c 00`。
>
> Phase B 要回答的问题只有一个：**这块模组的 ROM 能不能被我们自己的补丁替换掉，替换后还能不能扫到真实射频**。
> 全部设计围绕这一句，其余的（IOKit 传输、`bluetoothd`、音频 A2DP）属 Phase C。
>
> 写入范围：本文 + 后续 `package/drivers/Bluetooth/`、`scripts/dagu/dagu-bluetooth.py`（代码另起提交）。
> **不改** `board.toml` 的既有开关语义、不改 `../UniXNU/`、不把厂商固件入库。

---

## 0. 一句话

Phase A 证明了**线通了**；Phase B 证明**固件是我们的了**。骨架：

```
固件进入构建（.tlv/.nv 两个 blob，sha256 钉死）
→ 115200 ROM 握手（Phase A 的 stage 8/9，复用）
→ 切 3.2 Mbps（关流控 → SE6 RCG 改 51.2 MHz → S_CLK_CFG=(1<<4)|1 → 开流控 → 在新波特率等 0xFC48 CC）
→ 新波特率复验 GET_TARGET_VERSION（0xFC00/0x19，仍是 ROM 的 0x400a0200 才算链路真的在 3.2M 上）
→ 下载 htbtfw20.tlv（0xFC00/0x1E 分片，243 B/片，HCI 参数长 245 B，download_mode 取自文件偏移 14）
→ 下发 htnv20.bin（打 tag17 波特率码 / tag27 deep-sleep，原文件不动，用副本）
→ 关 SoC ACL 调试打印（0xFC17/0x14/0x00）
→ HCI_Reset → Read_Local_Version_Information 必须**跃升**（不再是 ROM 的 LMP）→ Read_BD_ADDR → LE 实扫
```

**顺序不可交换**：切速必须在 TLV 之前（`hci_qca.c` 的 `qca_uart_setup()` 里 NVM 的 baud code 就是此刻的链路速率，
`btqca.h:82` 的 `user_baud_rate`），TLV 必须在 NVM 之前（`btqca.c:345-378` 两段下载 + 中间 `msleep(10)`），
`Read_Local_Version` 必须在 `HCI_Reset` 之后（补丁要等 reset 才生效）。

---

## 1. 事实基线与置信度

| # | 事实 | 值 / 结论 | 出处 | 置信 |
|---|---|---|---|---|
| F1 | 同芯片（QCA6390）在 j716f 上跑通「3.2 Mbps + TLV/NVM + `HCI_Reset` + BLE 扩展扫描」 | — | `refs/other/SM8150_UniXNU-j716f-Denis0x00/package/wireless/J716fWcnProbe.cpp:1095-1280`；README `:121-127` | ✅ 实机 |
| F2 | **本机没有任何 QCA6390 BT 固件** | `*.tlv` 0 个；`htbtfw*/htnv*/crbtfw*/crnv*` 0 个（`/Users/lihaisong/Desktop/work/unixnu/` 全树含 `refs/`、`.cache/`、`firmware/`） | 见 §3.1 清点表 | ✅ 已排除 |
| F3 | 固件文件名里的 `20` **由 `rom=0x0200` 压缩得来**，不是常量 | `rom_ver = ((soc_ver & 0xf00) >> 4) \| (soc_ver & 0xf)` → `0x0200` ⇒ `0x20` | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/bluetooth/btqca.c:351-357`（拼 `qca/crbtfw%02x.tlv`）、`:371-376`（`qca/crnv%02x.bin`） | ✅ 算术 |
| F4 | 3.2 Mbps = **SE6 RCG 51.2 MHz + 分频 1**（GPLL0_OUT_EVEN 300 MHz × 64 / 375） | `{3200000, 51200000, hid_div 1, m 64, n 375}` | `refs/other/SM8150_UniXNU-j716f-Denis0x00/socs/sm8250/kits/Sm8250Platform/Sm8250GeniUart.c:25`；`:61-88` 写 M/N/D + CFG + CMD | ✅ 实机 |
| F5 | `gcc_qupv3_wrap0_s6_clk_src` 的 FTBL **没有 51.2 MHz，也没有 102.4 MHz**（上限 100 MHz） | S6 用 `ftbl_gcc_qupv3_wrap0_s2_clk_src`，行止于 `F(100000000, …)` | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/clk/qcom/gcc-kona.c:720-729`（S6 引用）、`:590-604`（表尾） | ✅ 已读取 |
| F6 | 102.4 MHz 这一行**只存在于 S0 的表**里（`128/375`） | `F(102400000, P_GPLL0_OUT_EVEN, 1, 128, 375)` | `gcc-kona.c:533` | ✅ 已读取 |
| F7 | 切速命令 opcode = `0xFC48`，参数 1 字节 QCA 速率码；**切速期间必须关硬件流控** | `cmd[] = {0x01,0x48,0xFC,0x01,bps}`（H4 类型 + 小端 opcode + plen + 参数） | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/bluetooth/hci_qca.c:956`、`:969-974`、`:991-992` | ✅ 已读取 |
| F8 | 速率码：`115200=0x00`、`3000000=0x0E`、`3200000=0x11`、`4000000=0x0F` | 与 `btqca.h:43-65` 的枚举顺序一致（`3000000` 是第 15 项 ⇒ `0x0E`） | `J716fWcnBoard.h:185-189`；`btqca.h:43-65` | ✅ |
| F9 | TLV 分片 = **243 B/片**，HCI 参数 **245 B**（`0x1E` + 1 B 长度 + 243 B 数据） | `MAX_SIZE_PER_TLV_SEGMENT 243`；`u8 cmd[243+2]`、`cmd[0]=0x1E`、`cmd[1]=seg_size` | `btqca.h:27`；`btqca.c:220-231` | ✅ 已读取 |
| F10 | `download_mode` 在 **TLV 文件偏移 14**（`type_len(4)` + `total_size(4)` + `data_length(4)` + `format_version(1)` + `signature(1)`） | 结构体逐字段可数 | `btqca.h:103-115`；`btqca.c:146`；j716f 直接取 `tlv_fw[14]`（`J716fWcnProbe.cpp:1126`） | ✅ |
| F11 | NVM 里要改的 tag：**17 = HCI（IBS bit 0x80 + 波特率码）**、**27 = DeepSleep（bit 0x01）**、**2 = BD_ADDR（6 B 小端）** | 前两个 `btqca.c:182-202` 有据；BD_ADDR 走 `0xFC14` 而非 NVM 亦可（j716f 两条路都有） | `btqca.c:182-202`；`J716fWcnBoard.h:322-347`、`:351-370`；`J716fWcnProbe.cpp:1233-1238` | ✅ |
| F12 | Phase A 的纯决策层已具备 RCG 编解码、H4 帧、`struct rome_version` 解析、HCI 环 | `daguBtRcg{DecodeHz,TargetImage,MWort,NWord,DWord,MergeCfg,Cmd*}`、`daguBtBuildCommand`、`daguBtParseQcaVersion` | `package/drivers/Bluetooth/DaguBtCore.h:1203-1351`、`:983-1130`；`DaguBtHciTrace.h` | ✅ |
| F13 | 5 轨供电、GPIO 21 复位脉冲、GPIO 124 strap 已在 Phase A 落地，Phase B 不改 | `VDDIO/AON/DIG/RFA1/RFA2/ASD` = `smpa4/smpa6/smpa5/smpc8/ldoa16` | [`status.md`](status.md) §2.3 | ✅ 实机 |

---

## 2. 目标与验收判据

### 2.1 阶段编号（接着 Phase A 的 `stage` 1..9 继续，不重排）

| stage | 动作 | 判据（必须**同时**满足） |
|---|---|---|
| 10 | 载入固件 | 两个 blob 长度/首字节/sha256 全对：TLV `64..0x80000` 且 `[0]==0x01`；NVM `32..0x10000` 且 `[0]==0x02`（同 j716f `build-j716f-display-keystore.py:1192-1199`） |
| 11 | 切 3.2 Mbps | `0xFC48` 发出前流控=off；RCG 回读 `CMD_RCGR.bit0` 自清、`daguBtRcgDecodeHz()==51200000`；`S_CLK_CFG==0x11`；**在新波特率**收到 `0xFC48` 的 Command Complete 且 `status==0` |
| 12 | 速率复验 | `0xFC00/0x19` 在 3.2 Mbps 上回 21 B，且 `soc==0x400a0200`、`rom==0x0200`（证明**速率真的换了**，不是回到 115200 蒙对） |
| 13 | TLV 下载 | 分片数 `ceil(size/243)`；末片必等 CC 且 `status==0`；中间片按 `download_mode` 跳过 VSE；总耗时打印（j716f 是 `dl=` ms 一栏） |
| 14 | NVM 下载 | 副本内 tag17/27 补丁计数 `patched==2`（stock `htnv20.bin` 就是 2 个，`J716fWcnBoard.h:321`）；每片都等 CC 且 `status==0` |
| 15 | 关调试打印 + `HCI_Reset` | `0xFC17/0x14/0x00` 允许失败（只记状态）；`0x0C03` 必须 `status==0`，超时 2 s |
| 16 | **版本跃升** | `0x1001` 回 ≥15 B 且 `status==0`，并记 `hci_ver/hci_rev/lmp_ver/mfg_id/lmp_subver`；**`lmp_subver` 必须 ≠ Phase A 记录的 ROM 值**（见 §2.2），否则判 `fw-not-live` |
| 17 | `BD_ADDR` + BLE 实扫 | `0x1009` 回 13 B 且 `status==0`，MAC 落账；`0x0C01`/`0x2001` 掩码 → `0x200B`（被动，`interval=window=0x0030`）→ `0x200C(0x01,0x00)` → **3 s 内 `bt.status` 报出 ≥1 个真实广播**（`addr`+`rssi`，有 `name` 更好）→ `0x200C(0x00,0x00)` 关扫描 |

### 2.2 「跃升」用什么钉死

- Phase A 已把 ROM 阶段的 `patch=0x0d2b`、`soc=0x400a0200` 落账（[`status.md`](status.md) §3）。ROM 的 LMP 是 ROM 自己的；
  补丁生效后 `Read_Local_Version` 的 `lmp_subver` 换成固件自带值。
- **判据取「变化」而非「等于某个常量」**：我们不预先假设某个 `lmp_subver` 就是对的（本机没有固件可反读，
  OTA 版本差异也不可控），只要求 `(hci_ver, hci_rev, lmp_ver, mfg=29, lmp_subver)` 的**元组在 reset 前后不同**，
  且 `mfg_id==29`（Qualcomm Technologies International，j716f `BlueTool.c:65` 的同一个值）持续成立。
- 日志必须把 `before`/`after` 两个元组都打出来（`bt.status` 一栏），否则「跃升」不可复核。

### 2.3 `outcome` 扩展（Phase A 的 12 档不加不减，只加 3 档）

`no-firmware`（blob 缺失/校验失败）、`fw-not-live`（TLV/NVM 下完但版本没变）、`baud-fell-back`（`0xFC48` 后复验仍在 115200）。
理由与 Phase A 相同：**每一种病单独一档**，`no-firmware` 与 `fw-not-live` 的止损动作完全不同。

---

## 3. 固件来源与打包

### 3.1 本机清点（2026-12-10，`✅ 已排除`：本机零副本）

| 搜过的位置 | 结果 |
|---|---|
| `/Users/lihaisong/Desktop/work/unixnu/` 全树 `*.tlv` | **0 个** |
| 全树 `htbtfw* / htnv* / crbtfw* / crnv* / msbtfw* / msnv*`（含二进制 `grep -a`） | **0 个**（命中项全是 `lightnvm.c` / `MsNVBootReason*` 这类同名词） |
| `refs/dagu/Xiaomi_Kernel_OpenSource/firmware/` | 只有 touch/display 的 `.ihex`（`focaltech`/`goodix`/`novatek`/`st_fts`），**无 QCA** |
| `refs/other/*/firmware/`（8 个机型） | 只有 `novatek` 触摸固件；j716f **没有**把 BT blob 入库，它在构建期从 `J716F_WCN_FIRMWARE_DIR` 读（`scripts/build-j716f-display-keystore.py:1181-1216`） |
| `UniXNU-dagu/.cache/firmware/` | `data-21H461.dbr`、`ipsw-21H461-trust.bundle`、两个 iPadOS `.dmg` 占位、空的 `os-mount/` —— **都是 iPadOS 侧资产，与 QCA 无关** |
| `UniXNU-dagu/.cache/device-dump-20261201/` | `boot_a/vendor_boot_a/xbl_a/tz_a/hyp_a/abl_a/aop_a/devcfg_a/dtbo_a` + `fdt.dts` + `vmlinux.elf` —— **`vendor_boot_a.img` 里搜不到 `htbtfw`**（只搜到 `qca6390` 节点名与 `qca6390/%s` 路径模板，说明固件是**运行时**从文件系统读的，不在镜像里） |
| `package/drivers/Adreno650/firmware/` | 只有 `a650_*`（GPU） |

⇒ **结论：Phase B 的第一步不在代码，在「把两个文件拿到本机」**。这与路线图里已写下的前置条件一致
（`_work/knowledge/dagu-roadmap.md:274`：「Phase B 需先定固件提取」）。

### 3.2 该拿哪两个文件（名字可推导，不靠猜）

`soc=0x400a0200` ⇒ `soc_ver` 高 16 位 `0x400a`、低 16 位 `0x0200`；`rom_ver` 压缩公式（`btqca.c:351-352`）：

```
rom_ver = ((0x400a0200 & 0xf00) >> 4) | (0x400a0200 & 0xf) = (0x200 >> 4) | 0 = 0x20
```

于是两台机器的两套命名指向**同一个后缀 `20`**：

| 命名族 | patch 文件 | NVM 文件 | 出处 |
|---|---|---|---|
| 本仓内核树（上游版，只有 ROME/WCN3990 分支） | `qca/crbtfw20.tlv` | `qca/crnv20.bin` | `btqca.c:353-357`、`:371-376` |
| 高通 CAF「Hastings」分支（stock Android 用的就是它，`boot_a.img` 里 `compatible = "qca,qca6390"`） | `qca/htbtfw20.tlv` | `qca/htnv20.bin` | j716f 实测用名 `J716fWcnProbe.cpp:1123`/`:1133`、`README.md:126` |

设备 `fdt.dts:39777-39795` 的 `bt_qca6390` 节点**没有** `firmware-name` 属性 ⇒ 用驱动缺省名 ⇒ 落地路径就是上表两个之一。

### 3.3 提取路径（按优先级）

1. **`/vendor/firmware_mnt/image/`**（Phase A 探针已按此路径做只读核对；本机 `HyperOS 2.0.10.0` 的 `/vendor/firmware` 是同一份的 bind）
   —— 取 `htbtfw20.tlv`、`htnv20.bin`，以及顺手的 `qca6390/amss20.bin`（Phase C WiFi 用，先不取）。
2. 若 1 不存在，走 `adb pull /vendor/firmware/...`；仍无则从 `vendor_a.img`（ext4/erofs）离线解包 `firmware/` 目录。
3. **禁止**：从网上第三方仓库抓 `htbtfw*.tlv` 当基线（签名/版本不可核）。第一份必须是**本机 stock 分区**的副本，
   记 sha256 进 [`proprietary-files.txt`](../../../proprietary-files.txt)（该文件已有 gpu 三条同样的先例）。

### 3.4 打包：构建期生成 C 数组，**blob 不入库**

沿用 GPU 的做法（`scripts/dagu/dagu-gpu-a650-gmu.py:231-237`：数组 + 字节数 + 期望 sha256 三元组），
在 `scripts/dagu/dagu-bluetooth.py` 里加一段：

```python
# 环境变量 DAGU_BT_FIRMWARE_DIR（或 <tree>/.cache/firmware/bt/）提供两个 blob
tlv = (dir/'htbtfw20.tlv').read_bytes(); nvm = (dir/'htnv20.bin').read_bytes()
require(64 <= len(tlv) <= 0x80000 and tlv[0] == 0x01, ...)   # PATCH 型 TLV
require(32 <= len(nvm) <= 0x10000 and nvm[0]  == 0x02, ...)   # NVM 型 TLV
# 生成 build/dagu-bluetooth/DaguBtFirmware.c
#   const UINT8  dagu_bt_tlv_firmware[];  const UINTN dagu_bt_tlv_firmware_bytes;
#   const CHAR8 *const dagu_bt_tlv_firmware_sha;  以下同理 nvm
```

四条硬约束：
1. **缺省不失败**：没有 blob 时生成一个 `bytes=0` 的弱定义，`bt.status` 显示 `firmware=none`、`outcome=no-firmware`，
   但构建与启动都不受影响（与 `dagu-bt=0` 的「不动硬件」姿态一致）。
2. **sha256 进代码**：运行时把 blob 的 sha256 与编译期常量比对，不等就拒绝下载（防止 `out/` 里混进别的固件）。
3. **NVM 只改副本**：`IOMallocData` + `memcpy` 后打补丁再下载（j716f `J716fWcnProbe.cpp:1135-1144` 就是这样，
   `qca_tlv_check_data()` 也是原地改 `fw->data`，`btqca.c:188-199`）。
4. **数据段**：数组放 `__TEXT`（`const`），不产生 `__DATA,__mod_init_func`——沿用 `dagu-bluetooth.py:30-33` 的静态初始化门禁。

---

## 4. 时钟与流控：3.2 Mbps 怎么做（本节的三个数都被核过）

### 4.1 速率 → 采样时钟 → RCG 行

`OSR = 16`（本板 `CONFIG_SERIAL_MSM_GENI_HALF_SAMPLING=y`，`refs/dagu/Xiaomi_Kernel_OpenSource/arch/arm64/configs/vendor/dagu_user_defconfig:373`；
与 `DaguBtCore.h:386-398` 的 `DAGU_BT_UART_OVERSAMPLING 16` 一致）：

| 波特率 | 需要的采样时钟 | RCG 行（父 = GPLL0_OUT_EVEN **300 MHz**） | 分频 | `SER_M/S_CLK_CFG` | 该行在 S6 的 FTBL 里？ |
|---|---|---|---|---|---|
| 115200 | 1.8432 MHz | 7.3728 MHz = `384/15625` | 4 | `0x41` | ✅ `gcc-kona.c:591`（Phase A 已在用，`DaguBtCore.h:367-370`） |
| **3 000 000** | 48 MHz | 48 MHz = `4/25` | 1 | `0x11` | ✅ `gcc-kona.c:596` |
| **3 200 000** | 51.2 MHz | **51.2 MHz = `64/375`** | 1 | `0x11` | ❌ **表里没有**（S6 表止于 100 MHz，`gcc-kona.c:590-604`） |
| 4 000 000 | 64 MHz | 64 MHz = `16/75` | 1 | `0x11` | ✅ `gcc-kona.c:598` |

**这是本节唯一需要拍板的事**：j716f 实测走的是 **51.2 MHz**（`Sm8250GeniUart.c:25` 的注释就写明
`300 MHz * 64 / 375 = 51.2 MHz (3200000 * 16 * 1)`），而这个 RCG 行在 kona 的 S6 FTBL 里**不存在**——
102.4 MHz 那行（`128/375`）只在 S0 的表里（`gcc-kona.c:533`）。两条推论：

- 我们不能拿「厂商内核在 S6 上切 3.2 Mbps」当先验：Linux 的 `geni_se_clk_freq_match()`
  （`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/soc/qcom/qcom-geni-se.c:561-600`）只在
  `clk_round_rate()` 给出的可达集合里挑，而 `clk_rcg2_set_rate()` 只认 FTBL 精确行
  （`drivers/clk/qcom/clk-rcg2.c:619-640` 的 `qcom_find_freq()`，找不到就 `-EINVAL`）。
  **该路径无法解释 51.2 MHz 是怎么来的**，所以它也不能作为我们的依据。
- 我们是自己写寄存器（Phase A 已经这么干），**不受 FTBL 约束**：`M_REG=64`、`N_REG=~(375-64)`、`D_REG=~375`、
  `CFG_RCGR = 分频1 | src(6<<8) | mode(2<<12，dual-edge) | BIT(20) HW_CLK_CTRL_MODE`、`CMD_RCGR |= BIT(0)` 后轮询自清。
  这与 j716f 的 `sm8250_geni_uart6_source()` 逐行等价（`Sm8250GeniUart.c:61-88`），也与 Phase A 已验证的
  `daguBtRcgMWord/NWord/DWord/MergeCfg/CmdForceEnable/CmdWithUpdate` 完全对得上（`DaguBtCore.h:1252-1314`）。

**决定**：Phase B 主路径 = **3.2 Mbps / 51.2 MHz**（跟着唯一一份有实机背书的 j716f 走）；
`dagu-bt-baud=3000000` 作为**回退档**（48 MHz 是 S6 表里现成的一行，风险更低），
`dagu-bt-baud=115200` 作为**止损档**（只下 TLV/NVM 不切速，慢但能证明固件本身）。

### 4.2 切速时序（每一步都不可省）

```
1. uart6SetFlow(false)            —— 关硬件流控；hci_qca.c:969-974 明确「切速期间必须关」
2. 发 0xFC48 (H4: 01 48 FC 01 <code>)   —— 只入 TX 队列，不等 CC（此时旧波特率还没变）
3. 等 ~2 ms（j716f IOSleep(2)，J716fWcnProbe.cpp:739）
4. 停 RX 次级序列器：GENI_STATUS.bit12 → S_CMD_CTRL |= BIT(2)，轮询 ≤20 ms，超时再 |= BIT(1)
5. 改 RCG（§4.1 的五个寄存器，每次写后 dsb + 回读）
6. 写 SER_M_CLK_CFG = SER_S_CLK_CFG = (div<<4)|SER_CLK_EN（3.2M 时 0x11），CLK_SEL = 0
7. RX 复位 + 清 S_IRQ_CLEAR 全 1 + 发 S_CMD0 = BIT(27)|BIT(7)，等 200 µs
8. uart6SetFlow(true)             —— 新速率下恢复 CTS/RFR
9. 在新速率等 0xFC48 的 Command Complete（≥300 ms；hci_qca.c:983-988 的 BAUDRATE_SETTLE_TIMEOUT_MS 同理）
10. IOSleep(25) + 清空 RX（旧速率下的残帧会污染下一次解析）
```

第 3/4/9 步是本设计里**最容易省掉、省掉就必挂**的三步：省 3 会让 SE 在写 RCG 的瞬间还在发旧字节；
省 4 会让 RX 序列器带着旧分频继续跑；省 9 则把「控制器还没切完」当成「切完了」，随后每一帧都错位。

### 4.3 每步在 `bt.status` 里要能看见

一行打印：`baud=3200000 rcg=51200000 div=1 clk_cfg=0x11 fc=0/1 switch=ok|timeout verify=0x400a0200/0x0200`。
「切速成功但复验还是 115200」= `baud-fell-back`（§2.3），这是**唯一能区分「RCG 写错」与「模组没换速」**的位置。

---

## 5. 协议时序细则（照 `btqca.c` 与 j716f 双向对齐）

### 5.1 TLV 分片

```
H4 帧:  01 | 00 FC | <2+seg> | 1E | <seg> | <seg 字节数据>
                              └ 参数总长 ≤ 245（2 头 + 243 数据）
```

- 每片数据长度 `min(243, remain)`；**末片必等 CC**（`btqca.c:293-295`：最后一片无论 `download_mode` 都等），
  中间片在 `download_mode ∈ {VSE_CC(3), VSE(1)}` 时不等（`btqca.c:227-229`）。
- `download_mode` 读**文件偏移 14**（§F10）。j716f 在 `htbtfw20.tlv` 上读到的是「跳过中间 VSE、末片仍收 CC」，
  必须原样沿用——**不硬编码成 3**。
- 判定 CC：`cresp==0x00 && rtype==0x04 && result==0x00`（`btqca.c:254-259`）。
  若下载途中收到非零 `result`，立刻停（不要继续发完剩余分片——残片会污染 RAM 里的补丁镜像）。

### 5.2 NVM 补丁（**唯一有分歧的一处，必须实测裁定**）

| 来源 | tag 17 的波特率码写在哪 | 出处 |
|---|---|---|
| 本仓内核树（上游） | `tlv_nvm->data[2]` | `btqca.c:190-191` |
| j716f（QCA6390 实机） | `data[dataOff + 1]` | `J716fWcnBoard.h:337` |

两者差一个字节。**裁定规则**：以 j716f 的 `+1` 为主（唯一实机背书），并在代码里把这个偏移做成
`daguBtNvmBaudOffset()` 纯函数（host 测试直接钉住「写 +1 后，索引 +1 的字节等于速率码」）。
若上机后出现 `baud-fell-back` 而 RCG 回读完全正确，则说明模组按旧值重初始化了 UART ——
那正是「NVM 波特率字节写错位置」的签名，此时切到 `+2` 一次即可分辨。两个候选都写进 `bt.status`。

NVM 补丁就两条（+ 可选的第三条）：
1. tag17：`data[0] |= 0x80`（IBS / in-band sleep 使能）—— `btqca.c:188`；j716f 在 Phase B 里传 `enableIbs=false`
   （`J716fWcnProbe.cpp:1142`），因为它把 IBS 判据留到 Phase C 的常驻链路。**我们跟 j716f：先关**，
   理由是本阶段只要「一次性扫到广播」，IBS 的醒睡握手会额外引入 `0xFD`/`0xFC` 注入时序（`J716fWcnProbe.cpp:1183-1190` 的补救路径就是为此写的）。
2. tag27：`data[0] = (data[0] & ~0x01)`（DeepSleep 关）—— `btqca.c:195-200`；同理先关。
3. BD_ADDR：**不进 NVM**，改用 `0xFC14`（MSB-first 6 B，`J716fWcnProbe.cpp:1233-1234`、`:2199` 注释），
   随后 `0x1009` 必须回读一致（`status==0` 且 6 B 相同）。这样 MAC 的事和 NVM 的事彼此独立，谁坏了都一眼能看出来。

### 5.3 `HCI_Reset` 之后到 BLE 实扫

```
0xFC17 / 14 00         关 SoC ACL 调试打印（可选，失败不致命；否则固件会插一堆 0xFC17 事件打乱解析）
0x0C03                 HCI_Reset     → status 0（超时 2 s）
IOSleep(25)            等固件把控制权交回 HCI（j716f:1174）
0x1001                 Read_Local_Version_Information → ≥15 B：ev[6]=status, [7]=hci_ver, [8..9]=hci_rev,
                       [10]=lmp_ver, [11..12]=mfg(=29), [13..14]=lmp_subver   ← §2.2 的跃升判据取这 5 个字段
0xFC14 + 0x1009        Set/Read BD_ADDR → 13 B，ev[7..12] 为 6 B
0x0C01 FF FF FF FF FF FF FF 3F      Set_Event_Mask
0x2001 FF 07 00×6                   LE_Set_Event_Mask
0x200B 00 30 00 30 00 00 00         LE_Set_Scan_Parameters（被动扫、interval=window=48、public addr、不过滤）
0x200C 01 00                        LE_Set_Scan_Enable(1, filter_dup=0)
3 s 轮询收集        LE Advertising Report（0x3E/0x02）→ addr/rssi/name
0x200C 00 00                        LE_Set_Scan_Enable(0, 0)
```

三处细节：
- **`0x2001` 的掩码 `FF 07`** 才能收到 `LE Advertising Report`（bit 1 = LE Meta）；`0x0C01` 末字节 `0x3F` 而非 `0xFF`
  （bit 6/7 保留），两处都照 j716f 的常量（`J716fWcnProbe.cpp:1242-1243`）。
- **被动扫描**（`scan_type=0`）足够验收「扫到真实广播」；主动扫描会额外发 `SCAN_REQ`，在射频合规上多一层不必要的解释。
- 收集窗口内**每 1 ms 轮询一次 RX 环**（j716f `IOSleep(1)`），不能只在 3 s 结束时读——GENI FIFO 深度撑不住 3 s 的广播量。

---

## 6. 代码落点

| 文件 | 改什么 | 边界 |
|---|---|---|
| `package/drivers/Bluetooth/DaguBtCore.h` | 新增 §10「补丁下载」纯层：`daguBtRcgImageFor(baud)`（把 `daguBtRcgTargetImage()` 参数化，51.2 MHz/48 MHz 两行）、`daguBtRateCode(baud)`、`daguBtBaudSwitchFrame()`、`daguBtTlvSegmentFrame()`、`daguBtNvmPatchTags()`、`daguBtParseLocalVersion()`、`daguBtParseBdAddr()`、`daguBtLeScanParams()`、`daguBtParseLeAdv()` | 仍然**零 IOKit / 零状态 / 零分配**（沿用 `DaguBtCore.h:17-20` 的自我约束），全部能被 host 测试钉住 |
| `package/drivers/Bluetooth/DaguBtProbe.cpp` | stage 10..17 的硬件半：读 blob、写 RCG、切速、发分片、打补丁、解析 | 所有轮询有界；任何失败只落日志不 panic（`status.md` §5「失败姿态」） |
| `package/drivers/Bluetooth/DaguBtFirmware.h` | 两个 blob 的弱定义（`bytes=0`）+ sha256 常量；构建期由脚本覆盖 | 无 blob 时整包仍可链接 |
| `scripts/dagu/dagu-bluetooth.py` | §3.4 的生成逻辑 + 静态初始化门禁不变 | 缺 blob 打印 `firmware=none` 而非报错 |
| `package/drivers/Bluetooth/tests/bt_host_tests.cpp` | 新增：速率码表、51.2 MHz 的 M/N/D 三字、TLV 分片边界（243/244/1/0）、`download_mode` 读偏移 14、NVM 补丁计数=2、CC 三种拒绝、`Read_Local_Version` 截断、BD_ADDR 字节序、LE 报告截断 | 目标 ≥ 900 checks（现 774） |
| `board.toml` | 新增 `dagu-bt-baud`（`0`/缺省=115200 止损档、`3000000`、`3200000`）、`dagu-bt-fw`（`0`=只读校验、`1`=下载） | **不改** `dagu-bt` 既有语义（`0`=完全不碰硬件） |
| `proprietary-files.txt` | 两行：`bt/htbtfw20.tlv`、`bt/htnv20.bin`（来源=`tablet /vendor/firmware_mnt/image`，sha256 实填） | 与 gpu 三条同格式 |

**为什么不让 `dagu-bt=2` 直接开 Phase B**：`status.md` §5 已写下「没有 `2`——Phase B 还没定义」。
Phase B 落地后建议改成**两个独立开关**（`dagu-bt` 管「碰不碰硬件」，`dagu-bt-fw` 管「下不下固件」），
因为「探针跑通但固件缺失」是一个必须能复现的中间态（`no-firmware`），单值等级表达不了它。

---

## 7. 失败模式 → 判据 → 止损

| 现象 | 最可能的病因 | 判据位置 | 止损 |
|---|---|---|---|
| `0xFC48` 之后完全静默 | RCG 写错 / 分频算错 | `bt.status` 的 `rcg=`/`div=` 与 `S_CLK_CFG` 回读 | 退回 `dagu-bt-baud=115200` |
| `0xFC48` 有 CC，但 `0xFC00/0x19` 超时 | 模组没换速（NVM/ROM 侧拒绝） | `verify=` 栏 | 判 `baud-fell-back`，试 3.0 Mbps（48 MHz 走现成 FTBL 行） |
| TLV 第 N 片 `result≠0` | 分片越界 / `download_mode` 误判 | 打印片号 + `result` | 停止下载，重跑 `bt.probe`（ROM 仍在，可重来；补丁未生效不会变砖） |
| NVM 下完 `HCI_Reset` 后 `0x1001` 仍超时 | tag17 波特率字节位置错（§5.2）或 reset 后模组回到 115200 | `baud-fell-back` 与 `fw-not-live` 二选一 | 换 `+2` 偏移；仍不行则 `0xFC48` 后立刻回到 115200 逐片下载 |
| 版本没变但一切 `status=0` | TLV 被「接受」但未生效（签名/产品号不符） | `lmp_subver` 前后相同 | 判 `fw-not-live`，核对 `htbtfw20.tlv` 的 `product_id=0x10`/`rom_build=0x0200` 是否与模组自报一致 |
| 扫描 `status=0` 但 3 s 零报告 | 天线/RFA 轨（`RFA1 2000 mV`/`RFA2 1350 mV`）或 coexist | `bt.status` 的 5 轨回读 + 报告计数 | 先跑 `bt.probe loopback` 分「UART 死」与「射频死」，再查 `ASD 3024 mV` |

**不可逆性评估**：RAM 补丁只在本次上电有效，`bt-reset` 脉冲（GPIO 21）即可回到 ROM 态；
本阶段**不写任何持久存储**（不碰 `/vendor`、不碰 NVM 分区）⇒ 最坏结果是「重启一次」，与 Phase A 同级别。

---

## 8. Phase C 接口勘探摘要（只记结论，不实现）

Phase C 的目标是让 iPadOS 自己的 `bluetoothd` 把这条 UART 当成一块蓝牙控制器。j716f 已经趟通，接口面是三层：

| 层 | 机制 | 证据 |
|---|---|---|
| 内核传输 | **`kern_control` 名为 `com.apple.uart.sk.bluetooth`**（`CTL_FLAG_REG_SOCK_STREAM`，带 `ctl_connect/disconnect/send/setopt/getopt`） | `refs/other/SM8150_UniXNU-j716f-Denis0x00/package/wireless/J716fBtTransport.c:610-621` |
| 队列 | **Skywalk nexus**：provider `com.apple.uart.sk.bluetooth`、kpipe `com.apple.kpipe.uart.bluetooth`，双 ring（RX/TX 各 8 KiB），`kern_channel_notify` 通知 | 同上 `:344`、`:356`；`:42-60`（状态机）、`:98-110`（通知） |
| 用户态 | **`BlueTool` XPC 适配器**接 `com.apple.BlueTool` 的 `RunBuiltinScript`（`boot`/`init`/`deepsleep`），回 `manufacturer=29` + `firmware` 字符串；配 **`QcaBTType0.dylib`** 给 `bluetoothd` 补能力表（Type-0 描述符） | `package/wireless/bt/BlueTool.c:37-73`、`:79`；`package/wireless/bt/Type0.c:2-10`；`tests/J716fBtType0Test.c:7` |

对 dagu 的三条含义：

1. **不需要写 `IOBluetoothHCIController`**：iPadOS 的蓝牙用户态走的是「串口式字节流 + BlueTool 上报」，
   j716f 连 `IOSerialStreamSync` 都没实现，直接用一个与苹果同名同族的 `kern_control` 顶上。dagu 可照抄这套形状。
2. **控制面要留 sysctl**：`kern.qbt_power_on`、`kern.qbt_boot`、`kern.qbt_firmware`（`BlueTool.c:23/32/63`），
   分别回答「能不能上电」「boot 结果 errno」「当前固件名」。dagu 版应复用 `bt.status` 已有的账（少一套状态）。
3. **部署仍走 boot.img 附加物**：`BlueTool` 是用户态二进制，`Type0` 是注入 `bluetoothd` 的 dylib，两者都要
   **CDHash 进 owner TrustCache + union-mount 覆盖**（本仓已有先例：`_work/modules/audio/design.md:63`）。
   这正是 `dagu-bt-fw` 与 Phase C 应当分开提交的原因——Phase B 完全不碰用户态与 TrustCache。

---

## 9. 待定项（开工前需要拍板）

| # | 待定 | 建议 | 阻塞谁 |
|---|---|---|---|
| D1 | 主路径 3.2 Mbps（51.2 MHz，FTBL 无此行）还是 3.0 Mbps（48 MHz，有现成行） | 先按 j716f 的 3.2 Mbps；`dagu-bt-baud=3000000` 作为一次即切回退 | stage 11 |
| D2 | NVM tag17 波特率字节偏移 `+1`（j716f）还是 `+2`（上游） | 默认 `+1`，代码留 `daguBtNvmBaudOffset()` 一处可改，`bt.status` 同时打印两个候选 | stage 14 |
| D3 | IBS / DeepSleep 在本阶段开不开 | **都不开**（跟 j716f Phase B 一致），留到 Phase C 常驻链路再谈 | stage 14/15 |
| D4 | TLV/NVM 的 sha256 基线从哪来 | 只认本机 stock `/vendor/firmware_mnt/image/` 的第一份副本，记进 `proprietary-files.txt` | §3.3 |
| D5 | 是否允许把两台样机的固件都收（Hastings v2.0 vs v2.1） | 只收 `rom=0x0200` 对应的一份；版本不符直接 `fw-not-live`，不做模糊匹配 | §2.2 |

---

## 10. 证据索引

| 想知道 | 去哪 |
|---|---|
| Phase A 的实测数字、踩坑史、门控 | [`status.md`](status.md) §1–§5 |
| 硬件事实（SE6/RCG/脚位/5 轨/`S_CLK_CFG=0x41`） | `package/drivers/Bluetooth/DaguBtCore.h` 文件头 + §1–§8 |
| 固件命名与下载协议（Linux 侧唯一权威） | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/bluetooth/{btqca.h,btqca.c}` |
| 切速命令与流控纪律 | 同上 `hci_qca.c:950-1003` |
| RCG 表项（S6 用 S2 的表、止于 100 MHz） | `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/clk/qcom/gcc-kona.c:520-538,590-604,720-729` |
| 3.2 Mbps 的 RCG 五字（实机背书） | `refs/other/SM8150_UniXNU-j716f-Denis0x00/socs/sm8250/kits/Sm8250Platform/Sm8250GeniUart.c:21-88` |
| TLV/NVM 下载全流程（实机背书） | `…/j716f-Denis0x00/package/wireless/J716fWcnProbe.cpp:1095-1280`、`:782-830`、`J716fWcnBoard.h:317-370` |
| iPadOS 侧接口（kern_control / Skywalk / BlueTool / Type0） | `…/j716f-Denis0x00/package/wireless/{J716fBtTransport.c,bt/BlueTool.c,bt/Type0.c}` |
| 构建期 blob → C 数组的模板 | `…/j716f-Denis0x00/scripts/build-j716f-display-keystore.py:1181-1216`；本仓 `scripts/dagu/dagu-gpu-a650-gmu.py:231-237` |
