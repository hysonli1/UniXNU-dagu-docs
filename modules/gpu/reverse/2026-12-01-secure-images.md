# 安全/引导镜像逆向：初查与计划（2026-12-01）

镜像来源：`.cache/device-dump-20261201/`（Android root 导出，未入库）。

## 1. 清单

| 镜像 | 类型 | 入口/基址 | 与 GPU 相关的初查发现 |
|---|---|---|---|
| `tz_a.img` | ELF64 AArch64 | entry `0x14680000` | 字符串：`SMMU_TZ_SOC_Program_HSR`、`SMMU_TZ_SOC_Program_S2CRBypass_NSCFG`、`gpucc_gpu_smmu_clk`、`/dev/smmu` → **TZ 会配置 SMMU 的 HSR/S2CR bypass**，GPU secure context 可能由 TZ 决定 |
| `aop_a.img` | ELF32 ARM | — | 含 cmd-db 数据表（`gfx.lvl`/`xo.lvl`/`vrm.soc`/BCM 名），已在运行时读取；AOP 负责 RPMh 投票 |
| `xbl_a.img` | ELF64 AArch64 | — | 内存映射字符串：`GPU_GMU_CX_BLK 0x02C7D000+0x2000`、`GPU_CC 0x02C90000+0xA000`、`SMMU 0x15000000+0xD0000`（XBL 的 IOMMU 虚拟地址），`AOP CMD DB 0x80860000`；SMMU 诊断 `SMMU: idr0=4C017E57 idr1=6000004A idr2=00005111 smr=87 cb=74` |
| `abl_a.img` | ELF32 ARM | — | 引导加载器；未见 GPU 字符串，后续按需 |
| `hyp_a.img` | ELF64 AArch64 | — | `/dev/smmu_V1`、`hyp_manager_handle_auth/launch`；hyp 有 SMMU 访问路径（TZApp 认证） |
| `devcfg_a.img` | ELF64 AArch64（配置镜像） | — | 配置键：`hyp_gpu_prr_config_reg_addr`、`hyp_gpu_prr_base_addr_phys_lo/hi`、`disable_smmu_ac`、`/ac/smmu` → GPU PRR/SMMU 的 hyp 配置项 |
| `a650_zap.elf` | **ELF32 Qualcomm Hexagon** | entry `0x5000` | GPU 安全处理器镜像（DSP6），不是 ARM64；负责 CP/SQE 认证，需按 Hexagon 反汇编 |
| `a650_sqe.fw` | 原始微码 | — | 头部 `00000000 93d06d01 ...`；CP 微码，M5 才用 |

## 2. 关键结论（目前）

1. **TZ 参与 GPU SMMU 配置**：TZ 里有 HSR/S2CR bypass 编程函数。我们不能假设“TZ 已经配好/或完全 bypass”，必须在 M3 用运行时读回确认 GPU SMR/S2CR 状态，再决定是否重编程。
2. **XBL 只做地址空间映射**：`GPU_CC`/`GPU_GMU_CX_BLK` 是 XBL IOMMU 的映射项，不说明 XBL 会初始化 GPU；但 XBL 的 SMMU 诊断表明它在早期就碰过 SMMU，需要确认是否留下 non-secure SMR。
3. **devcfg 有 GPU PRR/SMMU 配置键**：`hyp_gpu_prr_*` 说明 hyp/devcfg 可能控制 GPU 电源域寄存器（PRR）的访问；具体值需在 M2/M3 读回验证。
4. **ZAP 是 Hexagon ELF**：不能用 ARM64 反汇编器；需要 Hexagon 支持（Ghidra 有 Hexagon 模块，或 radare2 的 hexagon 插件）。

## 3. 逆向计划与顺序

| 顺序 | 目标 | 方法 | 产出 |
|---|---|---|---|
| 1 | TZ：`SMMU_TZ_SOC_Program_HSR` / `S2CRBypass_NSCFG` 调用点 | Ghidra/REA 自动分析 + 字符串 xref（rizin 对 stripped ELF 的 xref 不可靠） | GPU SMMU 被写入的寄存器与值；是否影响 NS 域 |
| 2 | XBL：GPU_CC/GPU_GMU_CX_BLK 映射后的访问代码 | 同上，按字符串/内存映射表交叉 | XBL 是否读写 GPU 寄存器 |
| 3 | hyp/devcfg：`hyp_gpu_prr_*` 消费者 | 字符串 xref + devcfg 配置表解析 | GPU PRR 的配置域与访问权限 |
| 4 | ZAP：Hexagon 入口/认证路径 | Ghidra Hexagon 或 radare2 hexagon | ZAP 初始化了哪些 GPU/CP 资源 |
| 5 | SQE 格式 | 与开源 kernel `a6xx_gpu.c` 的加载逻辑对照 | M5 的加载地址/大小 |

## 4. 已尝试但受限

- `rizin aa; axt` 对 TZ 的字符串 xref 为空（stripped、无 section、可能经重定位/字面量池），因此改用 **Ghidra/REA** 做自动分析与 xref。
- `readelf -l` 可给出 TZ 的 23 个 LOAD 段；字符串文件偏移 `0x126889` 对应段内 vaddr `0x1c124889`（按 LOAD `0x11d000 → 0x1c11b000` 计算），后续在 Ghidra 里按此基址查找。


## 5. GPU SMMU 运行时读回（2026-12-01，`boot-smmudump-...-0505.img`）

在 UFS 启动时、我们自己的 GPU 驱动动手之前读到（`DAGU-SMMU`）：

```
SCR0=0x00260406  ID0=0x4c017e06  ID1=0x20000005  ID2=0x00005511  GFSR=0x0
SMR[0..6]=0x00000000，S2CR[0..6] 的 TYPE 均为 FAULT(2)，CBNDX=0xff
SMR[7]=0x84000003  S2CR[7]=0x3bd06b05
```

按 `drivers/iommu/arm-smmu-regs.h` 解码：

- `SMR[7]`：VALID=1，SID=**3**，MASK=0x400；
- `S2CR[7]`：CBNDX=**5**，TYPE=**TRANS**，SHCFG=NSH，PRIVCFG=PRIV；
- `S2CR[0..6]`：TYPE=**FAULT**、CBNDX=0xff —— 这是“未匹配流一律 fault”的默认态；
- `SCR0`：CLIENTPD=0（使能），GFRE/GFIE=1，USFCFG=1（未匹配流 fault）。

### 结论（待 CB5 属性确认）

1. （2026-12-01 修正）GPU SMMU 只有 **6 个 SMR、5 个 CB**（ID0/ID1），
   之前读到的 `SMR[7]/S2CR[7]/CB5` 是**越界垃圾**，“SID3→CB5”结论撤回；
   GPU SMMU 在进入我们驱动前究竟配了哪些 NS 流，需要按有效范围重读；
2. SID 3 **不在**非安全 DTS 的 GPU 流列表里（gfx3d_user=SID0、gfx3d_secure=SID2、gmu_user=SID4、gmu_kernel=SID5）；
   它很可能是 **TZ 自己的 GPU secure stream**；
3. 因此我们 M3 必须：**不覆盖 SMR[7]/S2CR[7]/CB5**，只为 NS 流（0/2/4/5）建立自己的 SMR/S2CR/CB；
4. `S2CR[0..6]` 的 CBNDX=0xff 是无效索引，不是“已配置到 CB255”。

### 未决

- CB5 的 `CBAR/CBA2R/SCTLR/TTBR0/TCR/MAIR` 是否可读、是否呈 secure CB 形态；
- 需要第二次读回（`boot-smmudump2-smp0-20261201-0520.img`，sha `50f5bfe6…`）确认；
- `ID0` 低字节 `0x06` 与 XBL 打印的 `idr0=4C017E57` 不一致，但 XBL 那条很可能是另一个 SMMU（APPS），不能直接比较。


## 6. TZ SMMU HSR 函数反编译（2026-12-01）

用 rizin 全量分析后定位到字符串 xref：
`fcn.1c091884` 的 `0x1c091a58: add x1, x1, 0x889` 指向 `SMMU_TZ_SOC_Program_HSR` 字符串。

伪代码要点（`/tmp/tz_hsr.txt`，节选）：

```c
iVar4 = cfg_get(&"SMMUSettingsV1", &cfg);           // 配置名
cfg_get(cfg, "HSRID", ...); cfg_get(cfg, "HSRVersion", ...);
cfg_get(cfg, "NumSettings", ...); cfg_get(cfg, "RegisterSettings", ...);
for (i = 0; i < NumSettings; i++)
    settings[i].value = settings_blob[i].value;      // 16 字节/项
...
smmu_base = 0x15000000;                              // 注意：APPS SMMU，不是 GPU SMMU
reg = read32(smmu_base + ...);
if (reg == 0x80000420) {                             // HSR 寄存器特征值
    v = read32(...); v &= 0xfff3ffff; write32(...);   // 清 HSR 的某些位
}
...
log("SMMU_TZ_SOC_Program_S2CRBypass_NSCFG", expected, found);
```

结论：

1. **TZ 的 HSR 编程是数据驱动的**：从 `SMMUSettingsV1` 配置读 `HSRID/HSRVersion/NumSettings/RegisterSettings`，不是硬编码；
2. 这个函数操作的是 **`0x15000000`（APPS SMMU）**，不是 GPU SMMU（`0x3da0000`）；
3. TZ 镜像里确实存在包含 **GPU SMMU 0x3da0000 + GPU RSCC 0x3de0000** 的设置表（数据段 `0x1c2f83a0` 附近，与 `0x15000000/0x15200000` 并列），说明 TZ 也为 GPU SMMU 准备了配置；消费该表的函数仍需定位；
4. `0x80000420` 是 HSR 寄存器读回特征值，`0xfff3ffff` 是 TZ 清理的位掩码——后续可用运行时读回对照。

## 7. GR1 读取导致死机的教训（2026-12-01）

第二张探针在打印完 GR0 的 `SMR/S2CR` 后、读第一条 `CBAR[0]`（GR1 区，`0x3da8000`）时死机：

- 说明**在 SMMU 时钟/电源未使能时读 GR1 会挂总线**（我们当时在 UFS 启动早期，kit 的 M4/M5 尚未执行）；
- 这不一定是 secure 访问导致，但结论一致：**M3 必须在 CX/SMMU vote clock 使能后**再访问 GR1/context bank；
- 后续探针要么在 kit 的 M5 之后读，要么不读 GR1。


## 8. 继续追：GPU SMMU 设置表不是被代码直接引用（2026-12-01）

- 对数据表 `0x1c2f83d0` / `0x1c2f1640` / `0x1c169a8c` 做 qword 指针搜索：**没有绝对指针**；
- 对表地址做 adrp+add 扫描：没有命中；
- 全量分析后的唯一 axt 命中的是 `fcn.1c08ed8c`（`ldr w19,[x8,0x3b7c]`），反编译后是
  **另一套按 0x9c 步长的表**（`0x1c16d610`），与 SMMU 设置无关，**排除**。

结合第 6 节：TZ 的 HSR 设置来自 **配置框架**（`cfg_get("SMMUSettingsV1")` →
`HSRID/HSRVersion/NumSettings/RegisterSettings`），设置数据是配置 blob，由
`fcn.1c08d8d0`（config open）→ `fcn.1c08dab0`（cfg get，内部 `func_0x1c08d994` 解析）
按名字取出，因此**代码里没有对设置表的直接引用**。

### 当前可下的结论

| 结论 | 置信度 | 依据 |
|---|---|---|
| TZ 的 SMMU HSR 编程是配置驱动，不是硬编码 | 高 | `fcn.1c091884` 伪代码 |
| 该 HSR 函数操作 APPS SMMU `0x15000000` | 高 | 反编译中显式 base |
| TZ 镜像里存在包含 GPU SMMU `0x3da0000`/RSCC `0x3de0000` 的设置表 | 中高 | 数据段表解析 |
| TZ 通过配置框架读取这些设置（含 GPU SMMU）并写入 | 中 | 配置框架调用链；尚未解出 blob 解析 |
| GPU SMMU 上 SID3→CB5 是 TZ 配置的 secure 流 | 中 | GR0 运行时读回 + SID3 不在 NS DTS |

### 下一步（仍可纯静态）

1. 反编译 `func_0x1c08d994`（配置 blob 解析器），解出 `HSRID/NumSettings/RegisterSettings`
   的实际条目（地址/值），确认其中是否有 `0x3da0000` 的 GPU 条目；
2. 若配置 blob 在 TZ 内（而不是 devcfg），按解析器格式直接提取；
3. 解出后再决定 M3：GPU SMMU 的哪些寄存器必须保留、哪些可以重写。


## 9. 配置 blob 格式初解（`func_0x1c08d994`）

伪代码显示的格式特征：

- blob 头 4 字节，**最高字节 = 0x14**（magic/version）；
- 头里有两个 u32 偏移：`+4`（名字/字符串区）和 `+0x10`（查找表区）；
- 查找表项是 **u32：高 16 位 = key 的 hash，低 16 位 = 数据偏移**；
  命中后返回 `blob + 低16位` 作为值指针；
- 名称匹配通过 `func_0x1c0f34f0(blob + name_off + ..., 目标字符串)`；
- 另一条路径用 `0xff00ff00` 作为分段标记（后续大块/子表）。

这意味着：只要在 TZ 镜像里找到 **magic 最高字节 0x14 的 blob**，就可以按
`hash<<16 | offset` 的规则把 `SMMUSettingsV1` 的 `RegisterSettings` 条目直接解出来，
不需要继续追消费代码。

### 下一步（可执行）

1. 在 `tz_a.img` 中扫描候选 blob（4 字节最高字节 0x14，`+4`/`+0x10` 偏移在文件范围内）；
2. 用 `SMMUSettingsV1`/`RegisterSettings` 的 hash（可从 `cfg_get` 的 hash 计算函数得到，
   或从表中反推）查找条目；
3. 解出 `RegisterSettings` 的 `{address, value}` 数组，确认是否包含
   `0x3da0000`（GPU SMMU）与具体寄存器值；
4. 与运行时 GR0 读回（SCR0/SMR/S2CR）交叉验证。


## 10. 配置框架的存储位置：数据不在 TZ 镜像内

对 `0x1c18f090`（配置查找用的全局）做全量 xref 后，得到：

- `fcn.1c08df94`：
  ```c
  func_0x14682fd4(0x1c18f090, 4, 0x1fc8000, 4);   // 从 0x1fc8000 拷贝 4 字节选择子
  fcn.1c08deac(0x1c15d2a8);                        // 在 RAM 表里按 u16 id 找条目
  ... 0x1c00d000 另一张表 ...
  ```
- `fcn.1c08deac` / `fcn.1c08def0`：遍历 **0x20 字节/项**的表（`{u32 id, u64 ptr, ...}`），
  用 `*(u16 *)0x1c18f092` 作为 key 匹配；
- 表基址是 `0x1c15d2a8`（RAM 描述符）与 `0x1c00d000`（镜像内表），
  而真正配置数据的选择子来自 **`0x1fc8000`**——不是 TZ ELF 的 vaddr 空间（TZ 镜像只到 ~0x1c3d5000）。

结论：**SMMUSettingsV1 的 RegisterSettings 数据不在 `tz_a.img` 里**，而是由 TZ 从
flash/共享配置区（`0x1fc8000` 附近）读入。仅靠 TZ 镜像静态反编译**无法**还原具体寄存器值。

## 11. 对 M3 的最终结论

1. 不要试图“复制 TZ 的 GPU SMMU 配置”：数据源在 flash 配置区，静态拿不到；
2. 运行时只读 **GR0**（SCR0/SMR/S2CR，已验证安全）；
3. GR1/context bank 必须在 **CX + SMMU vote clock 使能后**访问，否则挂总线（已实测）；
4. 保留未知的 SID3→CB5（疑似 TZ secure 流），NS 侧只新增 0/2/4/5 的映射；
5. 若必须知道 CB5 属性，只能等 M3 时在“先上电/时钟”的顺序下读，或从 flash 配置区
   （devcfg/共享内存）另行取证。
