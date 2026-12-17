# M2 Audio S0 硬件与固件实证事实

> 状态：**S0 取证完成（2026-12-08）**，本文件只记**已实证**的硬件/固件事实与实现抓手，不记进度与计划（进度与阶段路线见 [`design.md`](design.md)、里程碑见 [`../../knowledge/dagu-roadmap.md`](../../knowledge/dagu-roadmap.md) §M2）。Phase A（只读测绘）/ Phase C（先出纯音）/ Phase D（CoreAudio 系统出声）均已真机验收（`v13` / `v15d` / `v16c`），本文不跟踪阶段进度；待确认项集中在 §4。**Phase E（内置麦克风录音）内核通路已于 `v18d` 真机验收，其硬件结论推翻了本文件 §3.4 的 DMIC 假设（已在该节就地订正），新事实以 [`design.md`](design.md) §2.3 为准。**
>
> 记号：**✅** = 本仓内可复核（给出行号/常量，任何人能重跑）；**📦** = 来自原厂刷机包/系统镜像的离线解析（本仓不含该产物，**方法可重放**，结论不可在本仓直接复读）；**📄** = 来自下游/参考源码或参考机型项目（不在本仓）；**⚠️** = 推断；**❓** = 未确认，待实机判。
>
> 路径约定：代码/取证路径按**仓库根**（`UniXNU-dagu/`）写；md 互链用相对路径。本文件所有 `fdt.dts:NNNN` 指 `.cache/device-dump-20261201/fdt.dts`。
>
> **2026-12-17 路径迁移**：模块已迁入四层 `package/{core,soc,drivers}` 布局——音频代码在 `package/drivers/Audio/{kernel,userland,dsp,amp,ipc,board}/`（原 `package/Audio/`）；`native_ufs_part_{find,read}` 由 `package/drivers/UfsDisk/` 导出（原 `package/NativeUfs-dagu/`，已归档 `package/_NO_USE/NativeUfs/`）；`package/_Qcom/` → `package/soc/Qcom/`，`package/Backlight/GeniI2c.h` → `package/soc/Qcom/geni/QcomGeniI2c.h`（旧单片 `Sm8250Qcom.h` 已删除，TLMM 在 `pinctrl/QcomTlmm.h`、GCC 时钟位在 `clk/KonaClkTable.h`）。文中 `:NNN` 行号为迁移前旧文件行号。
>
> **与 `j716f` 的关系**：dagu 与同代参考机 `j716f`（SM8250 + iPadOS 17.7.11 21H461，实机四声道全双工已验证）在 **ADSP/IPC/Bolero 常量上逐字节一致**（§3.2），所以 M2 可复用其 60–70% 骨架；**必须改**的只有 3 处：carveout 基址+大小、`NON-HLOS.bin` 的 FAT32、RPMh TCS 编号（§3.3）。这三处任一搞错都会死在"读不到固件 / 传输超时"上，不要照抄。

## 0. 取证来源

| 来源 | 路径 | 用途 | 记号 |
|---|---|---|---|
| 真机 stock FDT | `.cache/device-dump-20261201/fdt.dts`（1592576 B，含 `dagu-sm8250.dtsi` 覆盖后的成品树） | 全部引脚/总线/中断/保留内存/编解码器事实 | ✅ |
| 原厂刷机包 | `NON-HLOS.bin`（FAT 文件系统镜像）+ `partition.xml` + `rawprogram4.xml`（**本仓不含，一次性解析**） | 分区几何、ADSP 固件文件表与 ELF 段布局 | 📦 |
| 系统镜像 | `super.img`（sparse v1.0 + LP v10.2；`vendor_a` ext4 @ sector 14538752） | `/vendor/firmware` 四路 CS35L41 调音清单 | 📦 |
| 参考机型 `j716f` | 同代参考机项目（本仓外），ADSP 已实机拉起、四声道已出声 | ADSP/IPC/AFE 常量逐项对照；FAT16、carveout、TCS 差异 | 📦 |
| 下游音频驱动 | `refs/dagu/Xiaomi_Kernel_OpenSource/techpack/...`（工作区 `unixnu/refs/`，**仓库外**；注意该副本 `techpack/` 仅含 `camera`/`display`/`video`，**无 `audio`**） | 供回查；本文件不依赖其行号 | 📄 |
| GPIO/GENI 访问原语 | [`../sensors/hardware/p0-facts.md`](../sensors/hardware/p0-facts.md) §1.1/§2.1 | `0x0f000000 + tile + gpio*0x1000` 公式、GCC/TLMM/GENI 访问模型（同一套，勿另造） | ✅ |
| 固件读取通道 | `package/drivers/UfsDisk`（`native_ufs_part_find` / `native_ufs_part_read`；原 `package/NativeUfs-dagu`，已归档） | LUN4 分区读取入口 | ✅ |

---

## 1. ADSP 主固件与分区

### 1.1 分区几何（`partition.xml` / `rawprogram4.xml`）

原厂 `partition.xml` 的 `start_sector` 按 **4096 B/扇区** 计（⇒ `start_sector=3718` ⇔ 字节偏移 `0x00E86000`）；`rawprogram4.xml` 给出 `physical_partition_number=4`（UFS **LUN 4**，即 GPT 之外的第 5 个物理 LUN，**不是** LUN 0 的 GPT 分区表）。

| 分区 | LUN | `start_sector` | 字节偏移 | 扇区数 | 容量 | 内容/用途 | 记号 |
|---|---|---|---|---|---|---|---|
| `modem_a` | 4 | `3718` | `0x00E86000` | `114688` | **448 MiB** | **ADSP 主固件所在：内含 FAT32 卷，`image/adsp.mdt` + `adsp.b00..b18`** | 📦 |
| `modem_b` | 4 | `252342` | — | `114688` | 448 MiB | 冗余槽 B（S0 不读；A/B 选择由 bootloader 逻辑定，XNU 只读 `_a`） | 📦 |
| `dsp_a` | 4 | `128390` | — | — | **64 MiB** | **ext4**；只放 ADSP 动态模块（`.so`），**不含主固件** | 📦 |
| `dsp_b` | 4 | `377014` | — | — | 64 MiB | 冗余槽 B | 📦 |

- **只读 `modem_a` 就够**：`dsp_a` 是 ext4 动态库卷（Q6 的 `adsp_loader` 运行时按需 `dlopen` 的 `.so`，如 `libxxx_skel.so`），S0/Phase B 起步阶段不需要它。若日后要认 `dsp_a`，需**另写 ext4 只读路径**，别和 FAT32 混在一个驱动里。
- 448 MiB = `114688 × 4096`；别按 512 B/扇区算成 56 MiB（这是最容易犯的离线换算错误）。

### 1.2 `NON-HLOS.bin` 实测为 **FAT16 / 4096 B 扇区**（✅ Phase A `v13` 实机订正）

| 事实 | dagu (`NON-HLOS.bin`) | `j716f` | 记号 |
|---|---|---|---|
| 文件系统 | **FAT16**（Phase A `v13` 实机解析订正；此前 S0 记 FAT32 ❌） | FAT16 | ✅ |
| 扇区大小 | **4096 B/扇区** | 同代推断 4096 B | ✅ |
| FAT 表数量 | 2 | 未复核 | ✅ |
| 目录/文件名 | 长文件名 + `image/` 子目录（`image/adsp.mdt`） | — | ✅ |

⇒ **实现为 `DaguFatFs`，同时支持 FAT16 与 FAT32**（本轮实测走 FAT16 分支；FAT32 分支保留以覆盖 `j716f` 一类镜像与其他分区）。要点：
- 表项宽度、簇数上限、根目录形态**全部从 BPB 判断**（`BytsPerSec`/`SecPerClus`/`RsvdSecCnt`/`NumFATs`/`FATSz16`/`FATSz32`/`RootClus`），**不硬编码**任何偏移，也不假设固定 16/32 位；
- 4000+ B 扇区 + 长文件名 ⇒ 目录项跨扇区扫描要按 `BytsPerSec` 走，不要按 512 B 假设；
- 扇区层复用 `package/drivers/UfsDisk`（原 `package/NativeUfs-dagu`，已归档）的 `native_ufs_part_read`（以 4096 B 扇区为单位）。
- `::/image/adsp.mdt` 的 `::` 是原厂脚本的“镜像根”写法，FAT 语境下即**卷根目录下的 `image/` 子目录**。

### 1.3 ADSP 固件：`adsp.mdt` + 20 个 `b*` 段 → 精确铺满 carveout

| 项 | 值 | 记号 |
|---|---|---|
| 索引文件 | `image/adsp.mdt`，**8220 B** | 📦 |
| 段文件 | `image/adsp.b00` … `adsp.b18`，**共 20 个**（`.mdt` + 20 段 = 21 个文件） | 📦 |
| 段格式 | **ELF32 Hexagon**：`e_machine = 0xA4`（183，QUALCOMM Hexagon）、`e_phnum = 20`、`e_entry = 0x89500000` | 📦 |
| `.mdt` 作用 | 每段的哈希表（每项含 `QCOM_MDT_TYPE_HASH(0x02000000)` 标记位）+ 段名，**不是可加载段** | 📦 |
| 过滤规则 | 只取 `PT_LOAD`；剔除 `p_type & 0x02000000`（`QCOM_MDT_TYPE_HASH`）段与全部非 `PT_LOAD` 段 | 📦 |
| 装入区间 | `p_paddr` 覆盖 `0x89500000 … 0x8ba02000` | 📦 |
| 有效总长 | **`0x2500000` = 37.00 MiB**（= 37 × 1 MiB = 38797312 B） | 📦 |
| 重定位 | **逐段减去 `min_paddr`**（`0x89500000`）后，逐字节铺进 `pil_adsp_region@0x8bb00000` | 📦 |
| carveout | `pil_adsp_mem: pil_adsp_region@8bb00000`，`reg = <0x00 0x8bb00000 0x00 0x2500000>` | ✅ `fdt.dts:39621-39624` |
| 入口 | `e_entry == min_paddr == 0x89500000` ⇒ 重定位后入口恰好是 **carveout 基址 `0x8bb00000`**；PAS 只需给"基址 + 大小"，ADSP 从基址起跑 | 📦+⚠️ |

- **大小丝毫不差**：有效总长 `0x2500000` 与 carveout `reg` 的 size **完全相等**（✅ 可复核 `fdt.dts:39624`）。⚠️ 推论：重定位装入必须**严格按段 prepend/append 的字节数**铺放，任何"按 4 KiB 向上对齐补零"的实现在尾段会**写出 carveout 之外**；反过来，若发现末尾还有剩余，应视为解析出错而不是填充。
- `p_paddr` 的上界 `0x8ba02000` 只是"最后一段结束地址"，不是长度；长度只看各 `PT_LOAD` 段 `p_memsz` 之和（= `0x2500000`）。
- `SMMU`/`PAS` 侧不认物理地址，认的是 carveout 基址：`paddr` 只用于**段内相对顺序**，重定位后一律以 `0x8bb00000` 起算。

---

## 2. 4× CS35L41 功放与 I2C/GPIO 拓扑

### 2.1 两条 GENI SE，同在 QUPv3 **wrap0**（`0x980000..0x9BFFFF`）

QUPv3 wrap0 的 8 个 SE 按 `0x980000 + 0x4000 × n` 排布（S0=SE0…S7=SE7）；wrap1 从 `0xA80000` 起（S0=全局 SE8，依此类推）。

| 引擎 | 地址 | DT 节点 | GIC SPI | GCC 时钟位（`GCC+0x52008`） | GENI halt / rcg | SDA / SCL | 记号 |
|---|---|---|---|---|---|---|---|
| `qupv3_se1_i2c` | `0x984000` | `fdt.dts:32968` | **602**（`interrupts = <0 0x25a 4>` ⇒ LEVEL_HIGH） | **`BIT(11)`** | `0x1713c` / `0x17140` | **GPIO 4 / 5**，NORTH，`func 1`（`function="qup1"`） | ✅ `fdt.dts:16079-16093` |
| `qupv3_se3_i2c` | `0x98c000` | `fdt.dts:33080` | **604**（`<0 0x25c 4>`） | **`BIT(13)`** | `0x1739c` / `0x173a0` | **GPIO 119 / 120**，NORTH，`func 1`（`qup3`） | ✅ `fdt.dts:16255-16269` |

- 两条总线的 active 组都是 `drive-strength = 2` + `bias-disable`；sleep 组是 `function="gpio"` + `bias-no-pull`（✅ 同上行号）。XNU 只需复现 active 组；**不要回放 sleep 组**（`bias-no-pull` 会在访问间隙把总线悬空，CS35L41 的 I2C 时序不容忍）。
- `qupv3_se1_i2c` 显式给了 `qcom,clk-freq-out = <0xF4240>`（**1 MHz**，✅ `fdt.dts:32984`）；`qupv3_se3_i2c` **没有**该属性 ⇒ 走 `i2c-geni` 缺省速率（⚠️ 取驱动缺省值，实施时按 400 kHz 起步更稳，Phase A 读到 `DEVID` 后再提速）。
- 两条 SE 都挂在同一个 wrap0 core（`qcom,wrapper-core` 同一 phandle）⇒ **共用 `wrapper` 侧 AHB 时钟与 core 复位**；先起 core 再起两条 SE，别并行初始化。

### 2.2 四颗 CS35L41 逐项（全部 ✅ `fdt.dts` 可复核）

| 声道 | sound-name-prefix | 总线 | I2C addr | reset GPIO | reset flags | irq GPIO | irq flags | 右声道标记 | DT 行 |
|---|---|---|---|---|---|---|---|---|---|
| `BR` | `BR` | `se1` `0x984000` | **`0x40`** | **6**（NORTH） | `0x00` = ACTIVE_HIGH | **7**（NORTH） | `0x08` | — | `33002-33022` |
| `BL` | `BL` | `se1` `0x984000` | **`0x41`** | **62**（SOUTH） | `0x00` | **67**（NORTH） | `0x08` | **`cirrus,right-channel-amp`** | `33024-33044` |
| `TL` | `TL` | `se3` `0x98c000` | **`0x41`** | **78**（NORTH） | `0x00` | **92**（NORTH） | `0x08` | — | `33097-33117` |
| `TR` | `TR` | `se3` `0x98c000` | **`0x43`** | **144**（WEST） | `0x00` | **129**（SOUTH） | `0x08` | — | `33119-33139` |

- **同一 addr 出现在两条不同总线上是正常的**：`0x41` 在 se1 上是 `BL`、在 se3 上是 `TL`；**寻址必须带总线维度**（`(se, addr)` 二元组），只按 `0x41` 找设备会指错放大器。
- **reset 是 active-high**：DT 里 `reset-gpios = <0x65 gpio 0x00>`，第 3 个 cell `0x00` = `GPIO_ACTIVE_HIGH`（✅ 四颗全一致）。⇒ 复位序列为 **LOW 5 ms → HIGH 15 ms 释放**；HIGH 是"工作态"。写反（当 active-low 处理）会让芯片永远在复位里，表现为 I2C 全 NAK。
- **irq flags `0x08`** = `IRQ_TYPE_LEVEL_LOW`（不是 edge）⚠️：驱动侧不应配置成边沿触发，否则中断只来一次。
- GPIO tile 归属按 pinctrl-msm 分块（NORTH/SOUTH/WEST），绝对地址 = `0x0f000000 + tile + gpio*0x1000`（tile 常量见 [`../sensors/hardware/p0-facts.md`](../sensors/hardware/p0-facts.md) §1.1，该公式已由 GPIO 110/121 实机读回实证）；**本轮未逐一读回** 6/7/62/67/78/92/129/144 的 tile，Phase A 顺手核对 ⚠️。
- 芯片级通用属性四颗完全一致（✅ `fdt.dts:33010-33013` 等）：`cirrus,boost-peak-milliamp = <0xFA0>` = **4000 mA**（`j716f` 是 3500 mA，**dagu 更大，别照抄**）、`cirrus,boost-ind-nanohenry = <0x3E8>` = **1000 nH**、`cirrus,boost-cap-microfarad = <0x0F>` = **15 µF**、`cirrus,asp-sdout-hiz = <0x03>`、`cirrus,gpio-config2 { gpio-src-select = <0x04>; gpio-output-enable; }`、`cirrus,tuning-has-prefix`、`cirrus,fast-switch = "<PREFIX>-{music,voice,voip,misc}.txt"`（每颗 4 份，共 16 个引用）。
- `cirrus,tuning-has-prefix` + `sound-name-prefix` ⇒ 固件名是 **`<PREFIX>-cs35l41-dsp1-spk-prot`** 加上 `.wmfw` / `.cali.bin` 后缀（见 §2.4）。

### 2.3 与背光/霍尔等外设的隔离（避免抢总线、抢脚）

| 外设 | 总线/引脚 | 与 Audio 的关系 | 记号 |
|---|---|---|---|
| 背光 `ktz8866@11` | `qupv3_se9_i2c @ 0xa84000`（**wrap1**，`0xA8xxxx`）；`hwen-gpio = 139` | **物理隔离**：wrap1 vs wrap0，不同 core/时钟位/中断，无共享引脚 | ✅ `fdt.dts:33494-33498`、`33651-33655` |
| 霍尔翻盖 | GPIO 110 / 121（NORTH） | 与 TDM 133/134/135/137、I2C 4/5、119/120 **均不重叠** | ✅ `../sensors/hardware/p0-facts.md` §1.1 |
| `qupv3_se3_spi`（SPI 形态的同号 SE） | mux `qup3`，含 GPIO 121 | 与 `se3` 的 **I2C** 形态互斥（同一 SE 只能选一种协议）；dagu 用 I2C，`se3_spi` 不被占用，GPIO 121 仍归霍尔 | ⚠️ 见 p0-facts §1.2 第 2 条 |
| `qupv3_se1_i2c` 上的 NFC `nq@28` | 同一条 se1 总线（`0x28`），`status="disabled"` | **共用 se1**：NFC 关闭时无冲突；若日后启用 NFC，se1 上会同时有 `0x28`(NFC) 与 `0x40/0x41`(功放)，只影响总线仲裁不影响地址 | ✅ `fdt.dts:32986-33000` |

### 2.4 `/vendor/firmware` 里的调音（离线解析 `super.img`）

- `super.img` 是 **sparse v1.0 + LP v10.2** 容器；`vendor_a` 是 ext4，起始 **sector 14538752**（📦）。离线解出后 `/vendor/firmware` 里**恰好 4 组**调音：

| 前缀 | wmfw（DSP 调音程序） | cali（校准数据） | 记号 |
|---|---|---|---|
| `BR` | `BR-cs35l41-dsp1-spk-prot.wmfw` | `BR-cs35l41-dsp1-spk-prot.cali.bin` | 📦 |
| `BL` | `BL-cs35l41-dsp1-spk-prot.wmfw` | `BL-cs35l41-dsp1-spk-prot.cali.bin` | 📦 |
| `TL` | `TL-cs35l41-dsp1-spk-prot.wmfw` | `TL-cs35l41-dsp1-spk-prot.cali.bin` | 📦 |
| `TR` | `TR-cs35l41-dsp1-spk-prot.wmfw` | `TR-cs35l41-dsp1-spk-prot.cali.bin` | 📦 |

- 与 DT 的四颗 `sound-name-prefix` **一一对应**，说明原厂走的就是"每颗独立调音"路线，不是共用一组。
- ❓ DT 的 `cirrus,fast-switch` 另引用 16 个 `*.txt`（`<PREFIX>-music/voice/voip/misc.txt`），本轮**未逐项核对**这些 txt 是否都在镜像内（若缺，驱动在 fast-switch 时会静默失败，不影响出声）。
- **Phase C 的取舍**：ASP 直通 DAC 路径**不需要** `.wmfw`（Halo DSP 旁路），所以 S0 阶段即使固件区读不到这 8 个文件也能出声；`.wmfw` 只在要上 DSP 音效/保护时才需要，属 Phase C 之后的增强项。

### 2.5 ASP 直通 DAC 的最小寄存器集（`j716f` 已实证，📦）

| 寄存器 | 值 | 含义 | 记号 |
|---|---|---|---|
| `DEVID` | `0x00000000`，期望 **`(val & 0x00FFFFF0) == 0x00035A40`** | 芯片在位 + 型号判定（掩掉低 4 位 die rev） | 📦 |
| `REVID` | `0x00000004` | 修订号 | 📦 |
| `DAC_PCM1_SRC` | `0x4C00` ← **`0x08`** | ASP RX1 → PCM1 源选择，让 TDM 数据直进 DAC | 📦 |
| `pup_patch` | 上电补丁序列 | 修 Datasheet 未公开的上电时序缺陷；缺失会"有数据无声" | 📦 |
| `GLOBAL_EN` | 置位 | 最后一步总开关；顺序必须在 `pup_patch` 之后 | 📦 |

- 不需要 Halo DSP `.wmfw`、不需要 `bulk` 供电人肉配置（`boost` 由 §2.2 的 DT 参数决定）。
- ⚠️ **不要跳过 `pup_patch`**：这是 `j716f` 上唯一"寄存器全对但不出声"的坑；`pup_patch` 的内容与芯片 die rev 相关，Phase A 读到 `REVID` 后再定用哪套。

---

## 3. Tertiary TDM 与 ADSP/IPC/Bolero 常量

### 3.1 Tertiary TDM 端口与引脚（全 ✅ 可复核）

| 项 | 值 | 证据 |
|---|---|---|
| 后端 | `LPASS_BE_TERT_TDM_RX_0` / `_RX_1` | `fdt.dts:37249-37261` |
| 端口 ID | **`0x9020` / `0x9022`**（`qcom,msm-cpudai-tdm-group-port-id`，`fdt.dts:37239`） | ✅ |
| DAI ID | **`36896` / `36898`**（`msm-dai-q6-tdm.*`，在 `asoc-cpu` 表内，`fdt.dts:35012`） | ✅ |
| 组 ID / 端口数 | `0x9120` / `2`（`qcom,msm-dai-tdm-tert-rx`，`fdt.dts:37235-37238`） | ✅ |
| 帧参数 | `clk-rate = 0x177000`（**1.536 MHz** = 48 kHz × 32 bit）、`clk-internal = 1`、`sync-mode = 0`、`sync-src = 1`、`invert-sync = 1`、`data-delay = 1`、`data-out = 0`、`data-align = 0` | ✅ `fdt.dts:37240-37246` |
| 位宽/槽 | **4 slot × 32 bit**，48 kHz，`S16_LE` 承载 | 📦（AFE 侧既定 4 slot；DT 只给帧长，不表达 slot 数） |
| 引脚 | **133** = `mi2s2_sck`、**135** = `mi2s2_ws`、**134** = `mi2s2_data0`、**137** = `mi2s2_data1`（全 TLMM；tile = **WEST**，133/134/135 `func 1`、137 `func 3`，✅ `v15d` 实机读回） | ✅ `fdt.dts:13969-14089` |
| 引脚电气 | active：`drive-strength = 8` + `bias-disable`；sleep：`function="gpio"` + `drive-strength = 2` + `bias-pull-down` | ✅ 同上 |

- **必须发 `CLOCK_SET`（✅ Phase C `v15d` 实机订正；S0 原先“TDM 无 CLOCK_SET”的判断作废）**：Tertiary TDM 要显式下发 `AFE_SVC_CMD_SET_PARAM` 的时钟参数 —— `LPASS_CLK_ID_TER_TDM_IBIT = 0x204`、**6.144 MHz**（`6144000`）、`clk_attri = 0x1`（COUPLE_NO）、`enable` 开关各一次；参数体为 `param_hdr_v1 + struct afe_clk_set`（单测 `package/drivers/Audio/tests/audio_tone_test.cpp:58-96` 已锁布局）。
- **`AFE_PARAM_ID_TDM_CONFIG = 0x0001029D`**（📦）仍必须给；命令顺序固定：**`CLOCK_SET(0x204, 6.144 MHz)` → `TDM_CONFIG` → `SLOT_MAPPING` → `DEVICE_START`**；顺序错会得到"`DEVICE_START` 成功但无数据"。
- **4 slot ↔ 4 颗功放映射（✅ `v15d` 逐颗纯音标定）**：`slot0 = BR`、`slot1 = BL`、`slot2 = TL`、`slot3 = TR`；声道合成 **`L = BL(slot1) + TL(slot2)`**、**`R = BR(slot0) + TR(slot3)`**。两条 RX 端口（`0x9020`/`0x9022`）各承载 2 个 slot（`data0`=TLMM 134 / `data1`=TLMM 137）。
- **`tert_tdm` 引脚 mux 已确认走 TLMM**（不是 LPI）：`133/134/135 = func 1`、`137 = func 3`，**tile = WEST**（与 S0 原登记的“TLMM 但未定 tile/func”不同，✅ `v15d` 实机读回）。
- `invert-sync = 1` + `data-delay = 1` 是原厂取值，**先照抄再调**：CS35L41 的 ASP 对 WS 极性敏感，改这两项等于改整条链的相位。

### 3.2 ADSP / IPC / 资源常量（与 `j716f` **逐字节一致**）

| 资源 | 值 | 证据 |
|---|---|---|
| SMEM | **`0x80900000` + 2 MiB** | 📦 |
| TCSR mutex | **`0x1F40000`**，`idx = 3` | 📦 |
| IPCC | **`0x408000`**（`reg = <0x408000 0x1000>`） | ✅ `fdt.dts:5892-5894` |
| IPCC 中断 | **SPI 229 ⇒ INTID 261**（= 229 + 32） | 📦 |
| AOSS QMP | **`0xC300000`** | ✅ `fdt.dts:7236`、`31335` |
| SMP2P | in = **443** / out = **429**，条目名 `master-kernel` / `slave-kernel` | ✅ `fdt.dts:18267-18279`（编号 📦） |
| ADSP crash item | **423**（DT `qcom,smem-id = <0x1a7>` = 423） | ✅ `fdt.dts:7280` |
| GLINK items | **478 / 479 / 480** | 📦 |
| PAS | **id = 1**（`qcom,pas-id = <0x01>`） | ✅ `fdt.dts:7278` |
| ssctl | **`0x14`**（实例 id） | ✅ `fdt.dts:7282` |
| sysmon | `qcom,sysmon-id = <0x01>`，`firmware-name = "adsp"` | ✅ `fdt.dts:7281`、`7283` |
| SMMU SID | **`0x1801`**，mask **`0x0f`**；ADSP TBU range **`0x1800..0x1bff`** | 📦 |
| carveout | `pil_adsp_region@0x8bb00000`，size `0x2500000`（§1.3） | ✅ `fdt.dts:39621-39624` |
| ADSP 节点 | `qcom,lpass@17300000`（`compatible = "qcom,pil-tz-generic"`） | ✅ `fdt.dts:7267-7297` |
| PAS 中断 | `interrupts-extended` 5 条：`qcom,wdog`、`qcom,err-fatal`、`qcom,proxy-unvote`、`qcom,err-ready`、`qcom,stop-ack`（wdog 经 PDC phandle `0x75`） | ✅ `fdt.dts:7287-7288` |

- `SID 0x1801` 的含义：ADSP 在 SMMU 上的 **StreamID 低 4 位 = 1**，mask `0x0f` ⇒ 上下文匹配只看低 4 位，TBU 区间 `0x1800..0x1bff` 是 LPASS 整块（含 CDSP 等）；给 ADSP 建 context 时**只挂 `0x1801`**，别把整段都 SID 化。

### 3.3 与 `j716f` 的三处**必须改**（照抄即死）

| 项 | dagu | `j716f` | 后果 | 记号 |
|---|---|---|---|---|
| ADSP carveout | **`0x8bb00000` + 37 MiB（`0x2500000`）** | `0x8A100000` + 29 MiB | 照抄 j716f ⇒ 固件铺到错误物理页，PAS 认证后 ADSP 立刻挂；37 MiB 是新固件真实需求（17 MiB 增量） | ✅ `fdt.dts:39621` + 📦 |
| `NON-HLOS.bin` FS | **FAT32**（4096 B/扇区） | FAT16 | 照抄 ⇒ 读不到 `image/adsp.mdt`，PAS 拿不到固件 | 📦 |
| RPMh TCS | **Audio 必须用 `TCS 1`**（Active TCS **0 已被 USB 占用**） | TCS 0 | 争用 TCS 0 ⇒ ADSP 与 USB 抢同一个 RPMh 命令槽，表现为随机 `-EBUSY`/超时且**不可复现** | 📦 |

- TCS 这条最阴：两套子系统各自"单独跑都正常"，同开才炸，且炸在 RPMh 而不是音频栈 ⇒ 看到"USB 一插音频就哑"先查这条。

### 3.4 Bolero VA/TX Macro DMIC（Phase E 用，S0 先登记）——【Phase E `v18d` 实机订正：本机无 DMIC 焊接，本节结论作废，原文保留】

> **订正（2026-12-08，`v18d` 实机）**：`v17` 用 `audio.mic 0..3` 实扫 LPI GPIO `6/7/8/9` 采出**精确全 0**，叠原厂 `super.img` 的 `vendor_a` 内 `/vendor/etc/mixer_paths_overlay_static.xml` 与 `audio_platform_info.xml` 交叉印证 ⇒ **dagu 没有 Bolero LPI DMIC 物理焊接**，下表与「无需 WCD938x / SoundWire」一句均不成立。实际：4 颗内置麦全为 **WCD938x 模拟麦**，经 TX SoundWire 主控 `swr2` 进 Bolero TX Macro **DEC0** → `TX_CODEC_DMA_TX_3`（ADC1=AMIC1 硬连/MIC BIAS1、ADC2=INP3/BIAS2、ADC3=INP4/BIAS4、ADC4=INP5/BIAS3，MICBIAS 均 2750 mV）。下表仍可作**引脚复用登记**参考（LPI GPIO 6/7/8/9 确实是 DMIC 功能脚位，只是本机无器件），但**不可作为接线依据**。详见 [`design.md`](design.md) §2.3。

| 项 | 值 | 证据 |
|---|---|---|
| DMIC 时钟/数据脚 | **LPI GPIO 6**（clk01）、**7**（data01）、**8**（clk23）、**9**（data23），`function = "func1"`、`drive-strength = 8`、`output-high` | ✅ `fdt.dts:36781-36842`、`36843-36890` |
| DMIC 引脚组 | `qcom,cdc-dmic01-gpios` / `cdc-dmic23-gpios` / `cdc-dmic45-gpios` | ✅ `fdt.dts:35020-35022` |
| 后端 DMA | **`TX_CODEC_DMA_TX_3` = `0xB037`** | ✅ `fdt.dts:34536` |
| micbias | **2750 mV**（`qcom,cdc-micbias1..4-mv = <0xABE>` = 2750，四路同值） | ✅ `fdt.dts:34990-34993` |
| 采样率 | `tx-dmic-sample-rate = 0x249F00`（2.4 MHz，DMIC 时钟域） | ✅ `fdt.dts:34825` |
| 编解码器 | `bolero-cdc`（`fdt.dts:34801-34802`）；`wsa-macro` 在 dagu **未启用**，无 WSA881x / SoundWire 外放 | ✅ |
| 与 `j716f` | **完全同构**，无需 WCD938x | 📦 |

- LPI GPIO 是**独立于 TLMM 的另一套 pinctrl**（`lpi_pinctrl@33c0000`，`fdt.dts:35036`）⇒ 不要把 DMIC 的 6/7/8/9 按 TLMM 的 `0x0f000000` 公式去算地址，那会打到完全不相干的 TLMM 脚。
- 2750 mV 是"四路同值"的实配；Phase E 起麦克风前先量 micbias 是否真的在，不要默认 PMIC 已给。

---

## 4. 实机确认项与闭环记录（A-1/A-2/C-1/C-2 ✅ 已闭环）

### 4.0 已闭环项（✅ 实测值）

| # | 项 | ✅ 实测结论 | 镜像 |
|---|---|---|---|
| **A-1** | CS35L41 `VA`/`VP` 是否常供电 | **常供电成立**：复位释放（LOW 5 ms → HIGH 15 ms）后即应答，4 颗 `DEVID` 全命中 `(val & 0x00FFFFF0) == 0x00035a40`、`REVID = 0xb2`（Rev B2） | `v13` |
| **A-2** | SE1 / SE3 GENI FW 是否预载 | **已预载**：GENI 状态读回 **`0x303`**（`on=0x3` + FW 在位位），XNU 只填引擎参数，不跑 FW 握手 | `v13` |
| **C-1** | 4 颗功放的 TDM slot 映射（`ASPRX1 Slot Position 0x4820`） | **`slot0 = BR`、`slot1 = BL`、`slot2 = TL`、`slot3 = TR`**；声道合成 **`L = BL(slot1) + TL(slot2)`**、**`R = BR(slot0) + TR(slot3)`**（440/554/659/880 Hz 逐颗纯音确认） | `v15d` |
| **C-2** | `tert_tdm` 引脚 mux：TLMM vs LPI | **走 TLMM，tile = WEST**：`133/134/135 = func 1`、`137 = func 3`；`data0`=134、`data1`=137 | `v15d` |

> 下面 §4.1 / §4.2 保留为**取证过程记录**（为何当初无法靠猜、怎么判）；已被 4.0 闭环的条目不再作为前置阻塞项。

### 4.1 Phase A：只读，先回答"供电在不在、GENI 活着吗"

| # | 待确认 | 方法 | 判据 |
|---|---|---|---|
| A-1 | **CS35L41 的 `VA`/`VP` 是否常供电** —— `fdt.dts` 里四颗**都没有任何 `*-supply` 节点**（无 `vdd-a-supply`/`vdd-b-supply`/`vdd-io-supply`），软件无法控制其电源 | Phase A 只做"读 `DEVID(0x00000000)`"：不碰 reset 直接读一次 → 拉 reset（LOW 5 ms → HIGH 15 ms）→ 再读一次 | **读到 `(val & 0x00FFFFF0) == 0x00035A40` ⇒ 常供电成立**（复位释放即响应）；两次都全 `0xFF`/NAK ⇒ 该路供电由 PMIC 常开但未使能（❓需查 PMIC/GPIO 使能脚），**不要**盲目加 `-supply` 到 DT 就完事 |
| A-2 | **SE1 / SE3 的 GENI FW 是否已预载** | 读 GENI 状态（与 M1 相同路径，`p0-facts` §2 已实证同类 SE 的 `on = 0x3`） | `on == 0x3` ⇒ 固件在位可直接收发；`0x0` ⇒ 需先灌 GENI FW（M1 已有现成序列，复用不要另写） |
| A-3 | 四颗 reset / irq GPIO 的 tile 归属 | 按 `0x0f000000 + tile + gpio*0x1000` 逐脚读 `CTL`/`IO` | 与 §2.2 表一致（tile 归属本轮只按下游分块登记，未逐一读回 ⚠️） |
| A-4 | 两条 I2C 实际可达速率 | 先 400 kHz 扫 `0x40/0x41/0x43`，再按 se1 的 `clk-freq-out = 1 MHz` 提速 | 四颗 `DEVID` 全读到 ⇒ 拓扑与 §2.2 完全对上；某颗缺失 ⇒ 先查该颗 reset 极性/供电，不要先怀疑总线 |

### 4.2 Phase C：出声前必须标定的两件事

| # | 待确认 | 为什么不能靠猜 | 方法 |
|---|---|---|---|
| C-1 | **4 颗各自的 TDM slot 映射**：`ASPRX1 Slot Position`（`0x4820`）—— 哪颗吃 `data0` 的 slot0/1、哪颗吃 `data1` 的 slot0/1 | DT 只给"4 slot × 32 bit"的帧结构，**不给**每颗功放取哪两个 slot；原厂这份信息在 `/vendor/etc/mixer_paths*.xml`（`modem`/`vendor` 侧），S0 未取到 | **逐颗发纯音**（一次只开一颗，其余 `GLOBAL_EN` 关）确认"响的是不是预期那颗"；或 Android 侧 `tinymix` 读当前 `ASPRX1 Slot Position` 值反推。⚠️ 若一次全开，4 颗同时出声只能证明"链路通"，证明不了映射对 |
| C-2 | **`tert_tdm` 引脚 mux：TLMM 还是 LPI** | DT 的 `tert_tdm_*` 组按 **TLMM** 133/134/135/137 配（§3.1），但同代平台存在把 TDM 走到 LPI 域的变体；且 `tert_tdm` 的 active 组用的是 `mi2s2_*` 功能名（TDM 复用 MI2S2 引脚），**功能名与"TDM"字面不一致**，容易配错 | Phase C 出声前先确认 133/135 上真有 BCLK/WS 波形（示波器或环回）；若无声先查 mux 而不是 AFE 参数 |

- C-1 与 C-2 是**互相独立**的失败面：C-2 挂 ⇒ 四颗全哑；C-1 挂 ⇒ 只有部分声道响/左右颠倒。定位时先按"全哑 / 部分哑"分流，能省掉大量试错。
- 两者都闭环后，Phase C 的验收口径是"**四颗各自单响 + 四声道同时响不破音**"，而不是"有声音"。

---

## 5. XNU 侧落点（不新增事实，仅指路）

- 分区读取：`package/drivers/UfsDisk`（`native_ufs_part_find` / `native_ufs_part_read`，按 4096 B 扇区；原 `NativeUfs-dagu` 已归档）→ 新增 FAT32 只读层（§1.2）→ ADSP 段装载器（§1.3）。
- 总线/引脚：复用 `package/soc/Qcom/{pinctrl/QcomTlmm.h,clk/KonaClkTable.h}` 与 `package/soc/Qcom/geni/QcomGeniI2c.h` 的 GCC/TLMM/GENI 原语（原 `package/_Qcom/Sm8250Qcom.h` 与 `package/Backlight/GeniI2c.h`）（与 M1 同一套，`p0-facts` §1.1），**不要**为 Audio 另写一份地址运算。
- 子系统：PAS(1) → GLINK(`apr_audio_svc`) → Q6AFE（§3.2 常量表）；RPMh 用 **TCS 1**（§3.3）。
