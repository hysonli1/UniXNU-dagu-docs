# `dagu` Wi-Fi 状态（QCA6390 · PCIe0 · MHI/BHI 固件冷启动）

> 状态：**M5 Wi-Fi Phase A/B/C-1 均已真机验收（2026-12-10）**——`v62` 把 PCIe0 训到 Gen2 x1 L0 并读回 `17cb:1101`；
> `v69` 用私有 stage-1 bank 让 endpoint 安全成为 bus master 并完成 MHI/BHI 首读；`v77` 一条 `wifi.phasec`
> 直达 **AMSS Mission Mode**（`ee=2`），345 ms 装完 9 段 4,352,144 B `amss20.bin`。
> 点亮的不是"能上网的网卡"，而是**三次交接**：PBL → SBL → AMSS，每一段前后都有能读回的证据，每一步也都能停手。
> **唯一事实源**：代码 `package/drivers/Wifi/`（`DaguWifiPhaseA.{h,cpp}` / `DaguWifiPhaseB.{h,cpp}` / `DaguWifiPhaseC.{h,cpp}` 内核半 +
> `DaguWifiCore.h`、`DaguWifiBoard.h`、`DaguWifiPhaseC.h`、`DaguWifiFirmware.h` 纯决策与常量）、
> 构建 `package/drivers/Wifi/build.mk`（GNU Make：`scripts/dagu/dagu.mk` 显式 include，`CUSTOM_BUILD` 调 `scripts/dagu/dagu-wifi.py` → `build/dagu-wifi/libDaguWifi.a`，`board.toml [kernel] archives` 已登记）、控制台 `wifi.*`。
> 本文只记录**验收证据、硬件铁证、踩坑史、门控与后续**，不重复代码注释与逐寄存器出处（那些在 `DaguWifiBoard.h` 与两份设计文档里）。
> 证据级别沿用 `work-rules.md` §2 四档：`已实测` / `已读取` / `待验证` / `已排除`。所有地址/哈希/计数于 2026-12-10 重新核实。
> 设计文档：Phase B [`phase-b-design.md`](phase-b-design.md)、Phase C [`phase-c-design.md`](phase-c-design.md)。
> **2026-12-17 目录与构建同步（D-033 → D-036/D-037）**：`package/` 已重组为四层 `core / soc / drivers / _NO_USE`，
> 本模块已归位 **`package/drivers/Wifi/`**（D-037 前为 `Wifi/` 一级目录，产物 `libDaguWifi.a` 仍落 `build/dagu-wifi/`）；PCIe/SMMU 参照件在
> `package/drivers/Adreno650/`（同为 D-037 归位的驱动层），公共层 `package/core/Common/{debug,hwmonitor,bootlog,mmio,fs,init}`、SoC 层 `package/soc/Qcom/`。
> 构建自 `72b02b3` 起统一 GNU Make：`scripts/dagu/dagu.mk` include `package/drivers/Wifi/build.mk`，其 `CUSTOM_BUILD` 调
> 特异脚本 `scripts/dagu/dagu-wifi.py`（仍负责 Phase A/B/C 内核半编译与 4 份固件打包）；用户态 `dagu-wifi-userland.py` 已在 `scripts/dagu/userland/`；
> SysHook Phase 3 瘦身完成（`9e1ca1c`）——`addon.bin`/`launchd` 编排唯一归 `scripts/dagu/compose-hooks.py`；
> 存储已是 Wave 2 单 47 GiB APFS 整盘容器（`package/drivers/UfsDisk/`，无 Data seed `boot.img`）。
> 本文以下所有寄存器、QMP 步数、日志、哈希与验收事实一律不变，仅路径与构建入口按现行布局校正。

---

## 1. 验收结论（已实测）

| 阶段 | 镜号 / 归档镜像 | 真机结论 | 判据 |
|---|---|---|---|
| **Phase A** | `v62`（`gen/img/boot-v62-bt-wifi-phase-a-20261210.img`，`169,926,656 B`） | PCIe0 上电 + 99 步 QMP PHY + Gen2 x1 **L0 in 12 ms** | `stg=9 err=0`，EP `17cb:1101` |
| **Phase B** | `v69` | 私有 stage-1 bank 建好、endpoint 可安全 DMA、MHI/BHI 首读通过 | **`bstg=10 berr=0`** |
| **Phase C-1** | `v77`：`gen/img/boot-v77-wifi-ep-link-bhie-20261210.img`（`169,926,656 B`，SHA-256 `1ecb730e…76cb3e6`） | 一条 `wifi.phasec` 直达 **AMSS Mission Mode** | `cstg=10 cerr=0 cfail=0x000`、`ee=2`、`gfsr=0` |
| host 门禁 | `sh package/drivers/Wifi/tests/run-host-tests.sh` | **1,797 checks, 0 failed** | — |

- 三级判据是递进的：`err=0` 只说明 PHY 训通；`berr=0` 只说明"能发 DMA"；**`ee=2` 才说明芯片真的在自己的 AMSS 上跑起来**
  （`ee`：0 = PBL、1 = SBL、2 = AMSS/mission）。三个数字不能互相代读。
- `v77` 的 SHA-256 全值：`1ecb730efee5c1f85751ca28ff1cf9af8dc137c2ee9ac2cc41ebe554a76cb3e6`（2026-12-10 复算一致）。

---

## 2. 真机硬件铁证

### 2.1 Phase A（`v62`）：PCIe0 训到 L0，端点自证身份

- 供电/时钟：`WLAN_EN`/`PERST#`/`CLKREQ#`/`WAKE#` 四线 mux → GPLL0 + `pcie_0_gdsc` + 十条 GCC 分支（**六条控制器分支走 APCS 投票寄存器 `0x52008`，四条 PHY/AUX/TBU/DDRSS 直接置位 CBCR**；全程**只开不关**）。
- PHY：**99 步 QMP 序列**逐条落地后轮询 ready——不是"写一批寄存器再赌它起来"。
- 链路：`PERST#` 释放 → LTSSM enable → **Gen2 x1 L0，12 ms** 完成（`stg=9` 就是 Phase A 的最后一级）。
- 身份：iATU region 0 指向 bus 1 / dev 0 / fn 0，读 config 得 **`17cb:1101`**（QCA6390 v2.0）⇒ "插着的是这颗芯片"从此不靠猜。
- Phase A **不做** SMMU/stream table、DMA、BAR 分配、MHI/BHI：它只回答"链路能不能起来"。

### 2.2 Phase B（`v69`）：流路由不是"配过一次"，是本轮可读回

| 项 | 值 | 为什么必须这样 |
|---|---|---|
| stage-1 context bank | **CB 72**（私有），**CB 73 保留给 UFS 共享 bypass** | 20 s 整机复位事故的根因就是"流没有合法 stage-1 路由就允许 DMA"；CB 73 是别人的，不能被本模块抢 |
| PARF | **256 槽清零**后再写本模块的 BDF→SID | 残槽会让旧 BDF 的访问落到旧 bank，表现为随机的总线挂死 |
| IOVA | **32-bit，基址 `0xA0000000`（`T0SZ=32`）** | MSI 目标与 MHI 上下文都必须在 4 GiB 内；身份映射的 64-bit 地址是 `v72` 的死因（§2.3） |
| MSI sink | **arena 尾部 `0xA07FF000`** | 4 KiB sink 页 + `MME=2`（两向量），BHI/BHIe 的完成事件有确定落点 |
| MHI/BHI 首读 | **`bstg=10 berr=0`**（10 = Phase B 的 DONE） | "寄存器应答"是 Phase B 的唯一判据；`BUS_MASTER` **不在这里置位** |

- `BUS_MASTER` 是最后一道闸、也是 Phase C-1 才做的事：Phase B 结束时 endpoint 能发 DMA 的路径已经验证，但使能位还没开。
- 每次启动的 SMR/S2CR 都是新的 ⇒ "上一轮配过"永远不算数，必须本轮写后读回（Phase C-1 的 `gfsr`/`cfail` 就是这个读回）。

### 2.3 Phase C-1（`v77`）：一条命令直达 Mission Mode

`wifi.phasec` 一次跑穿 C1-0..C1-5（stage 1..10，10 = DONE）。四个真机突破都在"看起来是固件问题、其实是主机动错了"的那一层：

1. **`dc civac` + `dsb sy`**：镜像由 CPU 写进 DRAM 后必须按 cache 行清到 PoC，再 `dsb sy` 保证 PBL 看见。缺一就是"命令发了、芯片读到旧字节"。
2. **CB 72 叶子 PTE `0xE43`（`AP[1]=1`）**：Phase B 的叶子是只读形态；C-1 芯片要写回 MSI/sink 元数据 ⇒ 叶子必须给 AP 写权限，否则第一次写就 abort。
3. **C1-0 之后 `restoreEndpointLink()`**：芯片内部的 PCIe core 复位会把 EP 的 `COMMAND`、ASPM、MSI 配置全清掉 ⇒ 必须清 EP ASPM 并重配 MSI `MME=2`，否则 BHIe 的完成事件永远不进 sink。
4. **ER0 SBL EE 事件消费**：SBL 交接后芯片把 EE 变更事件塞进 ER0；不消费就会在 MHI 状态机里表现成"停在 SBL"，而寄存器看起来全是好的。

`wifi.phasec` 的验收字段（摘录，字段按语义分组）：

| 字段 | 值 | 含义 |
|---|---|---|
| `cstg` / `cerr` / `cfail` | `10` / `0` / `0x000` | 跑到最后一级、无错误、无失败位 |
| `rom` | `0x111` | BHI ROM 控制字（C1-0 的芯片内复位后读回） |
| `bhi_st` | `0x80005eed` | BHI SBL 512 KiB 交接成功（与同芯片参考机 j716f 逐字相同） |
| `mhi_st` | `0x00000201` | MHI 已进 READY/M0 |
| `bhie_st` | `0x80005eee` | BHIe 成功（`0x80005eee` 同为 j716f 的 AMSS 值） |
| `ee` | **`2`** | **AMSS / Mission Mode**——这一项才是"固件栈起来了" |
| `gfsr` / `cfsr` | `0x00000000` / `0x00000400` | SMMU 全局状态干净；`cfsr` 的 `0x400` 是 Phase B 已定案的**非致命残留位**，判据看 `gfsr=0` |
| `ms` | `345` | 5 ms 轮询计数：345 ms 装完 **9 段 / 4,352,144 B**（≈12.6 MB/s） |

- 参考机 j716f 的同一串是 `452 ms`、`bhi/bhie/ee` 三值一致 ⇒ 我们的差异只在耗时，不在状态。
- 回退姿态：Phase B 的 `berr=0` 一变红，`wifi.phasec` 会先重跑 Phase A/B 再决定是否开 `BUS_MASTER`；`gfsr != 0` 时**拒绝**置位并把现场留在 `cfail` 行。

---

## 3. 固件清单（本地输入，不入库）

| 文件 | 字节 | SHA-256 | 用途 |
|---|---|---|---|
| `amss20.bin` | 4,352,144 | `dd8d8355b368af77fefd25f7b8d5b66476a042427f98365242973f438577262e` | SBL + AMSS（BHI 取前 512 KiB，BHIe 取 9 段） |
| `m3.bin` | 266,684 | `936a00c4eb759caa321af63946cb2541bafee19f9066ca1af5dbf94e164ba61b` | M3 传感器镜像（C-2 `M3_INFO`） |
| `bd_l81a.elf` | 57,868 | `fc3100d41d81cf7ffc0cfe8cf80e3a4db2666fa433c75ab51c15df30da69896f` | 板级 BDF（ELF，type 1） |
| `regdb.bin` | 19,348 | `501b25c39f9a5962fc21eb40cee47ab607fa7034cc5349a85a148738b316c102` | 监管数据库（type 4） |

- 落点 `package/drivers/Wifi/firmware/`（**gitignored**）；来源（平板 `/vendor/firmware_mnt/image/`，HyperOS 2.0.10.0）与哈希登记在
  `proprietary-files.txt` 的 `wifi/*` 四行。
- 构建期：`scripts/dagu/dagu-wifi.py` 读四份文件、**校验 size + SHA-256**，以 **`.incbin`** 生成 `build/dagu-wifi/DaguWifiFirmwareBlob.S` 嵌进镜像
  （一次汇编、没有文本膨胀）；真机 `present=0xF` 即四份都在。
- 缺件仍可构建：脚本退化为空前桩，`wifi.phasec` 在碰芯片之前就答 `no-firmware`。
- 主机侧**不解析任何一份**：`amss20.bin` 是 `ELF 32-bit ARM EXEC`（SBL 自己解），`regdb.bin` 不是 ELF（首 dword `0x000485DD`），`m3.bin` 的 `e_machine=0x03`。逐字节搬运 + clean。
- 为什么必须是 `_l81a`：`board_id == 0xFF` 时 cnss2 选 `bd_l81a.elf`；通用 BDF 会因校准/电源表不匹配失败。

---

## 4. 命令与门控

| 项 | 值 |
|---|---|
| 引导参数 | `dagu-wifi`：缺省/`0` = 完全不碰硬件（`wifi.*` 只答已记录状态）；`1` = 只在 boot call site 跑一次 Phase A。**Phase B/C-1 永不自动**（它们要重写芯片的流路由与固件，属"人按了才做"） |
| 阶段 | `wifi.probe` → Phase A（`stg` 1..9）／`wifi.phaseb [b1\|b2]` → Phase B（`bstg` 1..10，缺省 `b2` = stage-1 identity，`b1` = `SCTLR.M=0` 直通）／`wifi.phasec [1]` → Phase C-1（`cstg` 1..10） |
| `BUS_MASTER` | **只有 Phase C-1 置位**；Phase A/B 从不置位；`gfsr != 0` 时拒绝置位 |
| 级联 | `wifi.phasec` 需要 Phase B 的 `berr=0`，必要时自己先跑 A 与一份干净的 B；任一失败只报"卡在哪一级"，不重试 |
| 失败姿态 | 任何失败都把端点打回 reset 并 unmap 全部窗口——坏模块占不住总线；启动路径永不阻塞、永不 panic |
| 依赖方向 | 只链接 `package/core/Common/debug`（v2）；入口是纯 C（`dagu_wifi_phase_a_init` / `dagu_wifi_handle_command`），控制台由 `package/drivers/Usb` **弱导入** ⇒ 没有本 archive 时命令自然落空 |

---

## 5. 后续（Phase C-2）

- C-2 = **MHI QMI 通道 20/21**：`IND_REGISTER → HOST_CAP → REQUEST/RESPOND_MEM → CAP → BDF(regdb.bin) → BDF(bd_l81a.elf) → M3_INFO(m3.bin) → MISSION`，
  主判据是 **`FW_INIT_DONE_IND 0x0038`**（参考机口径 105 ms；我们设 15 s 上限，超时只报"卡在第几步"）。
- 三份 C-2 固件已就位（§3）且已 `.incbin` 嵌入 ⇒ C-2 **不需要新的取件步骤**，全部风险在报文形状而不在资产。
- 已知硬约束（来自 `phase-c-design.md` §3）：
  - C-2 需要 **≥32 MiB** DVMA arena（参考机按 64 MiB 预留），而 Phase B 的 arena 只有 8 MiB ⇒ **扩 arena 是 C-2 的第一个动作**；
  - `REQUEST_MEM_IND` 要多少给多少、地址必须 <4 GiB（少 1 KiB 固件就停在 `FW_MEM_READY` 之前，现象只是"没事件"）；
  - `regdb.bin` 与 BDF 的先后按 cnss2（**先 REGDB**）；`regdb` 不对时第一次 BDF 就 `resp != 0`，此时才单变量换序。
- 设计细节与风险表见 [`phase-c-design.md`](phase-c-design.md) §3/§4；Phase D（系统侧接口边界）同文档 §5。

---

## 6. 复现与证据索引

```sh
# 纯决策层 + 内核半类型检查（阶段推进、BHI/BHIe 表、SMMU 窗口、QMI 报文、固件 blob 摘要）
sh package/drivers/Wifi/tests/run-host-tests.sh        # 1,797 checks, 0 failed（`v77`）
```

| 证据 | 位置 |
|---|---|
| 硬件事实（PCIe0 引脚/供电/时钟、99 步 QMP、SMMU CB、BAR0 与 MHI/BHI 偏移） | `package/drivers/Wifi/DaguWifiBoard.h` + §1–§3 |
| Phase C-1 状态机与判据（纯函数，host 全测） | `package/drivers/Wifi/DaguWifiPhaseC.h` |
| 内核半：上电/PHY/LTSSM/BAR0/上下文/BHI/BHIe | `DaguWifiPhaseA.cpp`、`DaguWifiPhaseB.cpp`、`DaguWifiPhaseC.cpp` |
| 固件与校验（size + SHA-256、`.incbin`） | `package/drivers/Wifi/firmware/`、`proprietary-files.txt`、`scripts/dagu/dagu-wifi.py` |
| host 测试与门禁 | `package/drivers/Wifi/tests/wifi_host_tests.cpp`、`tests/run-host-tests.sh` |
| 镜像与哈希（Phase A / C-1） | `gen/img/boot-v62-bt-wifi-phase-a-20261210.img`、`gen/img/boot-v77-wifi-ep-link-bhie-20261210.img`（§1） |
| 设计（Phase B / Phase C） | [`phase-b-design.md`](phase-b-design.md)、[`phase-c-design.md`](phase-c-design.md) |
| 路线图归口 | [`../../knowledge/dagu-roadmap.md`](../../knowledge/dagu-roadmap.md) §M5 |
