# GAP-01（P0）BoMap 句柄越界读 —— 补丁说明

- 补丁：`gap01-bomap-bounds.patch`
- 目标：`package/Gpu/service/A650BoArena.cpp`，1 个 hunk，**+18 / −2**（净 +16 行）
- 对应行动项：**FL-01**（`_work/reports/gpu-audit-master.md:187`）
- 应用面：当前 HEAD（`git apply --check` 通过，见文末"验证方式"）

---

## 1. 改了什么

### 1.1 旧代码（`A650BoArena.cpp:135-137`，HEAD 版本）

```cpp
    if ((iova & (kPageSize - 1)) || !iova) DAGU_MAP_REFUSE("iova misaligned or zero");
    if (iova < WindowStart() || iova + entries_[HandleSlot(handle)].bytes >
                                WindowStart() + WindowBytes()) DAGU_MAP_REFUSE("outside va window");
```

### 1.2 新代码（补丁后 `A650BoArena.cpp:135-152`）

三点改动：

1. **先解析句柄，再索引 `entries_`**（新 `:140-145`）
   用与 `Lookup`/`Free`/`Unmap` 完全相同的判据——整 64 位（含 generation）线性比较——把 handle 解析成槽号；
   解析失败直接 `DAGU_MAP_REFUSE("unknown handle")`，不碰 `entries_[slot]`。
2. **窗口校验改减法**（新 `:149-152`）
   `iova < WindowStart() || window_offset >= WindowBytes() || bo_bytes > WindowBytes() - window_offset`
   —— `iova + bytes` 的 u64 回绕面被消掉，且短路顺序保证减法不会下溢。
3. **拒绝日志宏不动**（`:106-126`）：它本来就有 `handle && HandleSlot(handle) < kMaxBo` 防护。

### 1.3 为什么用"整 64 位查找"而不是 FL-01 字面写的 `HandleSlot(handle) < kMaxBo`

FL-01（master `:187`）的措辞是先校验 `HandleSlot(handle) < kMaxBo`。只做这一步仍有两个缺口：

- 槽号在界内但 handle 的 generation 不匹配（`Free` 后槽位被复用）时，`entries_[slot].bytes` 属于**另一个 BO**，日志会把错的字节数打出来，后续 `:156-164` 的扫描才拒绝；
- 与本文件其余 9 个函数（全部整 64 位比较）判据不一致。

整 64 位查找同时覆盖"越界"和"悬空句柄"，成本是一次 128 项比较（后面本来就有另一次同样扫描）。这是 FL-01 目标的**超集**，不改变任何成功路径。

---

## 2. 同文件 `HandleSlot()` 全量审计（要求项）

`HandleSlot()` 在本仓只出现在 `A650BoArena.cpp`（全仓 grep 无其它文件）：

| 位置 | 用法 | 是否先校验 |
|---|---|---|
| `A650BoArena.cpp:24` | 定义：`(UINT32)(handle & 0xffffffffu) - 1` | — |
| `A650BoArena.cpp:121-122` | `DAGU_MAP_REFUSE` 宏取 `entries_[...].bytes` 打日志 | **有**：`handle && HandleSlot(handle) < kMaxBo ? ... : 0` |
| `A650BoArena.cpp:135`（旧） | 窗口校验里索引 `entries_` | **无** ← 本补丁修的就是这一处 |

修复后：`HandleSlot()` 的两个使用点都有防御（宏的防御保留，索引点已删除）。

其余全部句柄入口都不做"句柄→下标"运算，而是整 64 位线性比较，**无同类问题**：

`HandleForToken:101`、`Unmap:172`、`Free:188`、`Lookup:214`、`CpuToken:226`、`Mapping:237`、`Descriptor:256`、`SetMetadata:275`、`GetMetadata:289`。
`Alloc:34`/`AllocMapped:83` 的槽号来自内部循环，非客户端输入。

（另核：提交路径的 handle 也走 `Lookup`——`A650UserClient.cpp:396`，同样安全。真正把客户端 handle 送进 `Map` 的是 `A650UserClient.cpp:336-337`。）

---

## 3. 为什么（证据）

**code_fact**

- `HandleSlot()` 只取低 32 位减 1（`A650BoArena.cpp:24`）：客户端传 `0x1_00000000` 得到 `0xFFFFFFFF`，传 `0xDEADBEEF` 得到 `0xDEADBEEE`。
- `kMaxBo = 128`（`A650BoArena.h:30`），`entries_` 是 `Entry entries_[128]`（`A650BoArena.h:92`）。
- BoMap 是客户端可达路径，`in->handle` 原样透传：`A650UserClient.cpp:306`（`kMethodBoMap`）→ `:336` `gArena.Map(in->handle, ...)`。
- 同一文件的拒绝日志宏自己做了防御（`:121-122`），说明"必须先校验"这件事作者是知道的，只是真正索引的地方漏了。
- 同样的防回绕写法在本仓已有先例：`A650UserClient.cpp:398-404`（`start - mapped > bo_bytes` / `len > bo_bytes - (start - mapped)`）。

**inference**

- `0xFFFFFFFF * sizeof(Entry)`（Entry 含 8 B handle + 8 B iova + 8 B pa + 8 B bytes + 2 指针 + 64 B metadata，≈ 120–128 B）≈ 500 GB 偏移，落在内核映射之外 → data abort / panic。宿主机上这是必然的段错误，因此 host 可以稳定复现（见 §5）。
- `iova + bytes` 回绕面：`iova = 0xFFFFFFFFFFFFF000` 时 `iova + bytes` 回到 0 附近，可通过窗口校验；随后 `MapUnpriv` 按截断后的 key 建页表，消耗 `A650SmmuPageTable` 的固定 L3 槽（`A650SmmuPageTable::kL3Slots`，见 `A650BoArena.cpp:150-160` 的注释）→ 页表池 DoS。这条是审计 `memory-bo` MEM-BO-01 的"附加面"，本补丁一并关掉。

**与审计报告的差异**：无。本补丁是 MEM-BO-01 / service-abi #1 / GAP-01 的直接实现。

---

## 4. 风险

| 风险 | 评估 |
|---|---|
| 行为变化 | 只有"非法句柄 + 窗口内 iova"这一条：旧代码读到垃圾 `bytes` 后在 `:156` 的扫描里拒绝（`Result::Argument`），新代码更早拒绝（同样 `Result::Argument`），客户端只看到 `kIOReturnBadArgument`（`A650UserClient.cpp:338`）——等价。日志原因从 `outside va window` 变成 `unknown handle`，这是**改进**（不再打印别人的字节数）。 |
| 合法句柄 | 路径不变：命中槽位后仍走 `:156-176` 的原逻辑（已映射检查、`MapUnpriv`、写 `e.iova`）。 |
| 性能 | 多一次 128 项比较（约上百 ns），相对 `IOMallocContiguous`/`MapUnpriv` 可忽略。 |
| 编译风险 | 已 host `-fsyntax-only -Wall -Wextra -Werror` 通过（`BYTES`/`UINT64` 都是无符号 64 位，无符号比较无告警）。 |
| 未覆盖 | 仅修 `Map`；`BoUnmap`/`BoFree` 的 handle 校验本来就是安全的（整值比较）。 |

---

## 5. 验证方法

### host（`-DDEBUGUTIL_HOSTED`，不定义 `DAGU_GPU_KERNEL`）

本仓 host 测试已经编 `service/A650BoArena.cpp`（`package/Gpu/tests/run-host-tests.sh` 的源文件列表），且已经有真实的 `A650Smmu` + `A650Io(FakeMap,...)` 测试骨架（`tests/gpu_host_tests.cpp:271-320`）。建议在 `gpu_host_tests.cpp` 新增（`Map` 是 public，`Init(&smmu)` 即可，不需要真硬件）：

```cpp
A650BoArena arena;
Check(arena.Init(&smmu) == Result::Ok, "arena init");
/* 1) 低 32 位为 0：HandleSlot → 0xFFFFFFFF（旧代码在读这里时越界） */
Check(arena.Map(0x1'00000000ull, A650BoArena::WindowStart(), 1, 0, 3) == Result::Argument, "h32=0 rejected");
/* 2) 任意 64 位垃圾句柄 */
Check(arena.Map(0xDEADBEEFull,   A650BoArena::WindowStart(), 1, 0, 3) == Result::Argument, "garbage rejected");
Check(arena.Map(0xFFFFFFFFull,   A650BoArena::WindowStart(), 1, 0, 3) == Result::Argument, "0xFFFFFFFF rejected");
/* 3) 回绕：合法 BO + iova 靠上界 */
UINT64 h = 0; Check(arena.Alloc(0x4000, 12, true, &h) == Result::Ok, "alloc");
Check(arena.Map(h, 0xFFFFFFFFFFFFF000ull, 1, 0, 3) == Result::Argument, "wrapping iova rejected");
Check(arena.Map(h, A650BoArena::WindowStart() + A650BoArena::WindowBytes(), 1, 0, 3) == Result::Argument, "window end rejected");
Check(arena.Map(h, A650BoArena::WindowStart(), 1, 0, 3) == Result::Ok, "legit map still ok");
```

判据：**打补丁前第 1 条整条测试二进制 SIGSEGV（越界读 ≈ +500 GB）**；打补丁后四条非法输入全部返回 `Argument` 且进程存活，最后一条合法 Map 仍返回 `Ok`。
（host 上 `DelayUs` 是空函数、`smmu_->MapUnpriv` 走 `A650Smmu` 的 host 分支，不会碰真硬件。）

### 真机

- 失败/拒绝日志（已存在，`A650BoArena.cpp:114-126`）：
  `bo: map refused (unknown handle): handle=0x100000000 iova=0x70000000 ...`
  ——出现这条而不是 panic，即修复生效。
- 正向回归：插件连接 + `BoMap` 成功率不应变化（审计基线：`BoMap 80` 成功，见 `gpu-audit-context.md:44`）。日志 `bo: map handle=0x... iova=0x... bytes=0x...` 逐条仍在。
- 反向判据（旧代码）：客户端一传非法 handle 就是内核 panic，**没有**可读日志——所以修复后"有拒绝日志、无 panic"本身就是判据。

---

## 6. 集成节点

- 位置：`phase=fill` 的**第一批**。master `:79` 的顺序约束是 `GAP-01/02/03（P0）` 先行。
- 行动项：**FL-01**（master `:187`，`depends_on = —`，可与 FL-02/FL-03 同批）。
- 下游依赖：**VF-02**（Turnip 首次 Submit，master `:228`）把 FL-01 列为前置——本补丁是"阻塞②/插件稳定"这一层的基础加固，不改变任何成功路径，因此不需要单独一轮真机，可与 FL-02 合并进同一轮 `VF-01`。

## 7. 疑点 / 未确认

1. `Entry` 的实际 `sizeof` 未在补丁里断言（`memory-bo` 的 "+137 GB" 与我算的 "≈500 GB" 只是同量级估计，不影响结论：无论 128 B 还是 136 B，偏移都在 500 GB 量级，必然越界）。**未确认精确值**，不需要确认。
2. 未确认是否存在"故意允许悬空句柄"的消费方：Turnip 侧 handle 全程 64 位往返（`memory-bo.md:74` 已核实 `tu_knl_darwin.cc:1208/1311/1615`），`Free` 后不会再用旧句柄；即便用了，正确行为也是拒绝。**无风险**。
