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
