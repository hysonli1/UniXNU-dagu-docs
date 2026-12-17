# CP / SQE / ZAP 静态事实（2026-12-01）

来源：vendor kgsl 源码（`adreno_a6xx.c`、`a6xx_reg.h`、`adreno.c`、`kgsl_iommu.c`）、
设备固件文件、Android dmesg 静态记录。不使用旧 framework 代码。

## 1. SQE 固件（✅）

`a650_sqe.fw`：

- 文件大小：**31632 字节**；
- 第一 u32：`0x00000000`；第二 u32：`0x016dd093`；
- `adreno_get_ucode_version()`（vendor `adreno.c:4089`）取 `data[1]`：
  - 若低 4 位 == `0xa`，用 `(version & ~0xfff) | ((data[3]&0xfff000)>>12)`；
  - 否则版本 = `data[1]`。
  因此本固件版本 = `0x016dd093`（低 4 位为 3，不走拼接分支）。
- `_load_firmware()`（`adreno_a6xx.c:977`）：
  - 申请 GPU read-only 的 ucode 内存，大小 `fw->size - 4`；
  - **跳过前 4 字节**，从 `fw->data[4]` 拷贝 `size-4` 字节；
  - 即实际加载 31628 字节。

## 2. CP 初始化（vendor `adreno_a6xx.c: a6xx_rb_start`，✅）

写入顺序（寄存器偏移来自 `a6xx_reg.h`，**dword 索引**，驱动写 `reg<<2` 字节）：

| 步骤 | 寄存器 | 值/说明 |
|---|---|---|
| RPTR | `CP_RB_RPTR_ADDR_LO/HI` | ringbuffer 读指针 GPU 地址 |
| RB 控制 | `CP_RB_CNTL` | `gpudev->cp_rb_cntl`（A650 的默认值在 `adreno_a6xx.h:155`） |
| RB 基址 | `CP_RB_BASE/BASE_HI` | ringbuffer GPU 地址 |
| APRIV（可选） | `CP_APRIV_CNTL` | `A6XX_APRIV_DEFAULT = (1<<6)|(1<<5)|(1<<3)|(1<<2)|(1<<1)` |
| SQE 基址 | `CP_SQE_INSTR_BASE_LO/HI` | SQE 固件 GPU 地址 |
| 启动 SQE | `CP_SQE_CNTL` | 写 `1`（清 SQE_HALT） |
| ME_INIT | ringbuffer 命令 | `cp_type7_packet(CP_ME_INIT, 11)` + 11 个 ordinal |

寄存器 dword 偏移（`a6xx_reg.h`）：

```
CP_RB_BASE           0x800     CP_RB_BASE_HI        0x801
CP_RB_CNTL           0x802     CP_RB_RPTR_ADDR_LO   0x804
CP_RB_RPTR_ADDR_HI   0x805     CP_SQE_CNTL          0x808
CP_SQE_INSTR_BASE_LO 0x830     CP_SQE_INSTR_BASE_HI 0x831
CP_APRIV_CNTL        0x844
```

`CP_ME_INIT` 的 11 个 ordinal 由 `_set_ordinals()` 按 `CP_INIT_MASK` 生成：

```
CP_INIT_MASK = MAX_CONTEXT(bit0) | ERROR_DETECTION_CONTROL(bit1) |
               HEADER_DUMP(bit2) | DEFAULT_RESET_STATE(bit3) |
               UCODE_WORKAROUND_MASK(bit5) | OPERATION_MODE_MASK(bit6) |
               REGISTER_INIT_LIST_WITH_SPINLOCK(bit8)
             = 0x16F
```

随后：

- `a6xx_zap_load()`：`subsystem_get("a650_zap")`；
- `adreno_set_unsecured_mode()`：把 GPU 从 secured 切成 unsecured；
- 可选 preemption 初始化。

## 3. ZAP 固件（✅）

| 文件 | 大小 |
|---|---|
| `a650_zap.elf` | 13964 |
| `a650_zap.mdt` | 6860 |
| `a650_zap.b00` | 148 |
| `a650_zap.b01` | 6712 |
| `a650_zap.b02` | 1676 |

`a650_zap.elf`：

```
ELF32, Machine = Qualcomm Hexagon, Entry = 0x5000
phdr[2] LOAD: offset 0x3000, vaddr 0x5000, filesz 0x68c, memsz 0x68c, RWE
phdr[1] NULL: offset 0x1000, vaddr 0x6000, filesz 0x1a38, memsz 0x2000
```

加载路径（vendor `adreno_a6xx.c:634`）：

- `subsystem_get(a6xx_core->zap_name)`，a650 的 `zap_name = "a650_zap"`；
- PIL/TZ 负责认证与加载，Android dmesg 记录：
  ```
  subsys-pil-tz soc:qcom,kgsl-hyp: a650_zap: loading from 0xea100000 to 0xea101000
  subsys-pil-tz soc:qcom,kgsl-hyp: a650_zap: Brought out of reset
  ```
- `adreno_dev->zap_loaded` 防止重复加载。

## 4. 待静态补齐

| 项 | 状态 | 缺什么 |
|---|---|---|
| CP 寄存器 dword→字节换算逐项 | ⚠️ | `kgsl_regwrite` 的偏移缩放需在 vendor 反汇编确认 |
| `CP_INIT_MASK` 11 个 ordinal 的完整值 | ⚠️ | `_set_ordinals` 已给出条件，但 A650 的实际 `CP_INIT_MASK`/`pwrup_reglist` 需读 `adreno_a6xx.c` 的 A650 分支 |
| `adreno_set_unsecured_mode` 的 PM4 包 | ⚠️ | 反汇编/源码逐指令 |
| ZAP 段内容 | ❌ | Hexagon 反汇编（当前只确认 ELF 元数据） |

## 5. XNU 侧实际路径（2026-12-05 落地，fl55 真机通过）

Android 的 `subsystem_get` + PIL 在 XNU 不存在，我们改用 **SCM（Secure Monitor Call）直接走 PAS 13**，
实现见 `package/drivers/Adreno650/zap/A650Zap.cpp`（`ZapLoadPil`），流程：

1. 读 `RBBM_SECVID_TRUST_CNTL(0xf400)`（真机启动态 = `0x1`，即 CP 处于 secure 模式）；
2. 解析 `package/drivers/Adreno650/firmware/a650_zap.elf`（13964 B / 3 phdr / 1 reloc，span `0x1000`），
   元数据放 `0xd4e91000`（8192 B）；
3. `PAS_INIT_IMAGE(pas=13)` → `PAS_MEM_SETUP(pas=13, pa=0x8681a000, len=0x1000)` →
   `PAS_AUTH_AND_RESET(pas=13)`（三次均 `a0=0 a1=0 resumes=0`）；
4. `CP_SET_SECURE_MODE(0)` 退出安全模式，再读 `RBBM_SECVID_TRUST_CNTL` 得 `0x0`（was `0x1`）。

**教训**：只做第 4 步（不加载 ZAP）时 `Submit` 能进 ring 但 CP 立刻 `CP_OPCODE_ERROR` / ring timeout；
fl55 加 ZAP 后同一 IB 全集干净消费。⇒ **ZAP 是 M4/M5 提交路径的硬前置，不是可选项**。
真机日志（`boot-fl55-20261205-2310/untagged-232200/msgbuf.txt`）：

```
A650Zap.cpp:322 Load() before leaveSecure: RBBM_SECVID_TRUST_CNTL(0xf400)=0x1
A650Zap.cpp:228 ZapLoadPil() parsed a650_zap.elf: size=13964 phdrs=3 reloc=1 span=0x1000 meta=0xd4e91000(8192B)
A650Zap.cpp:245 ZapLoadPil() PAS_MEM_SETUP(pas=13 pa=0x8681a000 len=0x1000): a0=0 a1=0x0 resumes=0 ms=0
A650Zap.cpp:332 Load() after leaveSecure: CP_SET_SECURE_MODE(0)=Ok RBBM_SECVID_TRUST_CNTL=0x0 (was 0x1)
```
