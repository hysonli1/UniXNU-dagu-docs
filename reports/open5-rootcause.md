# GPU 客户端 “OPEN #5（设备创建）之后为什么不再提交” · 语料定性

> 唯一输入：修复后解码器从磁盘窗口解出的**残留段**语料
> `/tmp/salvage_all/<镜像>_<tag>/<untagged-*>/segments/seg-00N.txt`（含 `segments.txt` 的 blocks/时间范围）。
> 源码只读：`UniXNU-dagu/package/Gpu/service/*`、`UniXNU/drivers/AdrenoMetal/*`、`UniXNU/drivers/Adreno740/NativeAdrenoABI.h`、
> `UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc`（真机上的调用方）。
>
> **证据等级标签**：`code_fact` = 我读到的行（语料或源码）；`inference` = 由这些行推出的因果，不当作事实；
> 读不到或无法判定的写 **未确认** 并列出缺什么证据。全文不用“可能/应该”。
>
> 引用简写：`[C:文件:行]` = 语料；`[S:文件:行]` = 当前工作树源码（相对 `UniXNU-dagu/`，`UniXNU/` 开头的是官方树）。

---

## 0. 语料边界与取证方法（先说清楚哪些行能用）

**0.1 语料指纹**（`code_fact`）

| 目录 | boot_id | 段 | 覆盖时间 | 结论 |
|---|---|---|---|---|
| `boot-fl03-20261204-0410_untagged-035103/untagged-2337cdd0` | 590859728 | seg-000（blocks 0..142） | 25.349–285.875 s | **本次研究的完整当期窗口，单一文件、时间单调** |
| 同上 | | seg-001（blocks 143..255） | 244.776–896.706 s | 与 fl04 的 `seg-002.txt` **md5 完全相同**（`afe6114fa7431d8e191c294a134ea964`）→ 上一轮旧镜像的残留，且尾部是 `[boot_log] panic flush: phase 2 … uptime 225s` |
| `boot-fl04-20261204-0430_untagged-035911/untagged-41f7f911` | 1106770193 | seg-000/seg-001 | 52.198–147.718 / 121.594–285.875 s | 与 fl03 seg-000 **同一条当期日志**（同一时间戳逐行重合，例如 `145.052827`、`175.768748` 两文件都有），只是环窗被切在不同块上 |
| 同上 | | seg-002 | 244.776–896.706 s | md5 与 fl03 seg-001 相同 = 残留旧日志（其行号引用的是旧构建 `A650Accelerator.cpp`，不是本树代码） |

- `code_fact`：**fl03 的 `seg-000.txt` 是当期日志最完整的单文件副本**（25.3–285.9 s 全在一条时间轴里）；fl04 的 `seg-000+seg-001` 是同一份内容的补集（窗口起点 52.2 s，缺 25–52 s）。因此下文绝大多数行号取 **fl03 `seg-000.txt`**，并在需要时给出 fl04 的等价行。
- `code_fact`：两个 dump 的 BO handle 值不同（fl03 首次分配 `handle=0x100000001`，fl04 同位置是 `handle=0x9`），说明它们是**两次不同启动**的 dump；但**本次要研究的设备创建序列在两次启动里逐毫秒重合**（126 的 OPEN #5 都是 `145.052827`，close 都是 `175.768748`）——即该序列可重复，不是偶发。
- `code_fact`：**必须剔除 seg-143..255 那一段**（fl03 seg-001 / fl04 seg-002），它的行号属于旧构建（`A650Accelerator.cpp:153/375/755`），混进来会把两个镜像的事件搞在一起。本报告所有时间戳都落在 25–286 s 的当期窗口内。

**0.2 解析方法**（`code_fact`）

msgbuf 是多 CPU 并发写、**不带换行**的环形缓冲，一行里常粘着多条消息（例：`Sandbox: backboardd(126) deny(1) …org.unixnu.metalGPU::probe AGXAccelerator::newUserClient type=0x4147`）。
解析脚本（`/tmp/o5/*.py`，只读语料）按 `\[\s*(\d+\.\d+)\]:\s*` 切分事件，再按 `pid=` / `type=` 归属；对所有“我们的方法调用”行逐条归属后做**算术闭合校验**（见 §1.2）。

**0.3 一个必须先讲清楚的归属事实**（`code_fact`）

我方方法日志（`A650BoArena.cpp:73/180`、`A650UserClient.cpp:522`、`clientMemoryForType`）**不带 pid**，只带 handle/token。因此必须用时间窗归属。本次窗口的可归属性很好：当期 7 个设备创建窗口彼此不重叠到会造成歧义的程度，唯一重叠是 `pid=126` 的窗口（145.05–175.77）里套了 `pid=58` 的短探测 open#4（147.55–147.72，只发 Query/GetTimestamp×2/DeviceInfo/SetPriority 共 5 条）；§1 已把这 5 条从 126 的账上扣掉。

---

## 1. 问 1：每个走到 OPEN #5 的进程，从 open#5 到 clientClose 的全部我方日志

### 1.1 汇总表（`code_fact`，行号均为 fl03 `seg-000.txt`）

| pid | OPEN #5 | CLOSE | life | close 的 `calls=` | close 的 `methods=` | **最后一次我方方法调用** | 该调用→close | close 前静默期内我方调用数 |
|---|---|---|---|---|---|---|---|---|
| 58 | `121.393284` `[C::1937]` | `142.759174` `[C::2153]` | 21343.653 ms | **51** | `[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` | **BoCpuMap handle=0x8** `138.308209` `[C::2129]` | **4.451 s** | **0** |
| 126 | `145.052827` `[C::2224]` | `175.768748` `[C::2475]` | 30691.575 ms | **59** | 同上 | **BoMap(handle=0xe, 0x200000)** `169.315255` `[C::2422]` | **6.453 s** | **0** |
| 167 | `177.846723` `[C::2534]` | `198.586772` `[C::2701]` | 20718.420 ms | **57** | 同上 | **BoCpuMap handle=0x1a** `190.120771` `[C::2666]` | **8.466 s** | **0** |
| 198 | `201.492229` `[C::2759]` | `212.857651` `[C::2872]` | 11335.326 ms | **61** | 同上 | **BoCpuMap handle=0x23** `209.100016` `[C::2856]` | **3.758 s** | **0** |
| 214 | `214.708286` `[C::2929]` | `221.409861` `[C::3027]` | 6685.702 ms | **55** | 同上 | **BoCpuMap handle=0x2b** `219.712045` `[C::3019]` | **1.698 s** | **0** |
| 224 | `225.075126` `[C::3088]` | `228.764957` `[C::3178]` | 3664.866 ms | **63** | `[Unknown,Query,BoAlloc,BoMap,GetTimestamp,BoCpuMap,GetDeviceInfo,SetPriority]` | **BoCpuMap handle=0x31（2 MiB）** `227.246851` `[C::3169]` | **1.518 s** | **0** |
| 235 | `236.008510` `[C::3245]` | `237.936288` `[C::3275]` | 1905.011 ms | **27** | `[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` | **BoCpuMap handle=0x37** `236.480425` `[C::3265]` | **1.456 s** | **0** |

**读出来的三条硬结论（`code_fact`）**

1. **7 个进程全部一样**：最后一次我方调用永远是设备建立阶段的 `BoAlloc/BoMap/BoCpuMap`，**close 前 1.456–8.466 s 内我方零调用**。任务描述里的“~20 s 后 clientClose”不成立：20.7 s / 30.7 s 是 **life（从 open 算）**；从**最后一次调用**算只有 1.5–8.5 s（只有 pid=167 到 8.5 s）。见 §1.2 的算术闭合——那段时间里客户端**一条方法都没发**，不是“发了没记”。
2. **没有一个进程走到 `Submit`**：整个当期窗口 `GPU::run … exit  Submit` 条数 = 0；`methods=` 里从不出现 `Submit`（5）或 `CreateQueue`（11）。语料里唯一的 `RingSubmit/SubmitIbs` 是内核自己在 70.3–72.0 s 的 CP 初始化（`[C::1422-1517]`，早于任何 user client），不是客户端提交。
3. **`methods=` 的构成恒定** = `Unknown`（隧道外层 selector 0）+ `Query`(1) + `GetDeviceInfo`(15) + `SetPriority`(17) + `BoAlloc`(2) + `BoMap`(3) + `BoCpuMap`(13)。pid=224 多一个 `GetTimestamp`(7)。

### 1.2 算术闭合：`calls=` 能把“有没有漏记的调用”钉死（`code_fact`）

隧道协议 `[S:package/Gpu/service/A650UserClient.cpp:290-307]` + 客户端 `[S:UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc:220-238,241-…]`：
`dw_probe_selector()` 先用 `{magic,0xffffffff}` 探一次（外层 selector 命中后我方 `[S:...:299]` 直接 return success，只记 `Unknown` 一次），之后每次真实调用走 `{magic,method}`，**外层记 1 次 + 内层记 1 次**。故：

> **`calls= = 1 + 2 ×（有日志的真实调用数）`**

| pid | 有日志的调用数（已扣掉重叠窗口的 5 条） | 预测 `calls=` | close 实测 `calls=` | 结论 |
|---|---|---|---|---|
| 58 | 25 | 51 | **51** | 闭合 |
| 126 | 29 | 59 | **59** | 闭合（34 条 − pid=58 的 5 条） |
| 167 | 28 | 57 | **57** | 闭合 |
| 198 | 30 | 61 | **61** | 闭合 |
| 214 | 27 | 55 | **55** | 闭合 |
| 224 | 31 | 63 | **63** | 闭合 |
| 235 | 12 | 25 | **27** | **差 1 条调用**（见下） |

- `code_fact`：6/7 个进程**精确闭合到 1 条调用**——说明**没有任何“漏记的调用”**，close 前那段静默里客户端真的没发方法。
- `code_fact`：pid=235 差 1 条（13 条真实调用、只有 12 条有日志）。唯一**成功时完全不打日志**的方法是 `kMethodBoFree`（`[S:package/Gpu/service/A650UserClient.cpp:388-391]` 直接 `return gArena.Free(...)`，无 LOG）。
- `inference`：pid=235 那 1 条未记录的调用是 `BoFree`（唯一无日志的成功分支）或 1 条被环形缓冲覆盖的行；**未确认**，缺证据：需要在 `kMethodBoFree` 成功分支补一行 klog 才能判读。

### 1.3 逐进程完整行（节选锚点；完整逐行清单见文末“附录 A”）

**pid=126（用户截图那一次，fl03 `seg-000.txt`）**

```
145.052827 :2224  OPEN pid=126 type=0x4147 plugin=1 this-pid-open#5 prevMethods=[Unknown,Query,GetTimestamp,GetDeviceInfo,SetPriority]
145.090440 :2226  ##### OPEN #5 pid=126: … now type=0x4147 -> SAME TYPE (enumeration/reopen) #####
145.148440 :2228  Query -> abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000
145.168     :      DeviceInfo -> chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000 ubwc=0 flags=0x1
145.186     :      SetPriority foreground=1 background=3
145.206     :      Alloc handle=0x9  bytes=0x8000   → Map(0x70000000) → BoCpuMap(token=9)  → clientMemoryForType token=9
145.352     :      Alloc handle=0xa  bytes=0x20000  → Map(0x70005000) → BoCpuMap(token=10) → token=10
145.472     :      Alloc handle=0xb  bytes=0x4000   → Map(0x70025000) → BoCpuMap(token=11) → token=11
145.591498 :2280   Alloc handle=0xc  bytes=0x600000 (6 MiB) → Map(0x70026000) → BoCpuMap(token=12) → token=12 (:2251, 145.682769)
148.205301 :2266   Alloc handle=0xd  bytes=0x10000
148.252970 :2268   Map  handle=0xd iova=0x70626000                     ← 之后 13.114 s 无我方调用
161.366864 :2336   BoCpuMap handle=0xd token=13
161.413683 :2339   Alloc handle=0xe  bytes=0x200000 (2 MiB)             ← 之后 7.324 s 我方无方法（中间只有 168.737443 SetPriority(0,3)）
168.185988 :2378   OPEN pid=126 type=0x41476814  = 插件打点 0x6814（候选目录 #4 建出设备）
168.345817 :2387   OPEN pid=126 type=0x41476802  = 插件打点 0x6802（设备已建立）
168.515875 :2397   OPEN pid=126 type=0x41476803  = 插件打点 0x6803（已发布）
168.702698 :2404   registry property read[64]: BaseAddressAlignmentRequirement
168.737443 :2405   SetPriority foreground=0 background=3
168.761     :      Alloc 0xf(0x400000) → Map → ; Alloc 0x10(0x4000) → Map → BoCpuMap(token=16) → token=16
168.912     :      Alloc 0x11(0x10000) → Map → BoCpuMap(token=17) → token=17
169.288/169.315255 :2422  Map handle=0xe iova=0x70636000 bytes=0x200000   ← 最后一次我方调用
175.768748 :2475   CLOSE how=clientClose pid=126 type=0x4147 open#5 life=30691.575ms calls=59
                   methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]
```

> `code_fact`：这一次的 BO 集合是 **9 × BoAlloc / 9 × BoMap / 7 × BoCpuMap**，其中 `0xc=6 MiB`、`0xe=2 MiB`，与任务给的已知事实一致；**`handle=0xe` 只有 BoAlloc+BoMap、没有 BoCpuMap**，随后就再没有任何调用。

**pid=58（fl03，OPEN #5 的第一次完整样本）**：`121.393284` OPEN → Query/DeviceInfo/SetPriority → BO `0x100000001`(0x8000)/`0x100000002`(0x20000)/`0x3`(0x4000)/`0x4`(0x600000=6 MiB) 各带 Map+BoCpuMap+mapmem（121.63–122.18）→ **13.670 s 空档** → `135.854977 [C::2063]` Alloc `0x5`(0x10000)（**该 BO 无 Map、无 BoCpuMap**）→ `138.062157 [C::2116]` SetPriority(0,3) → `138.091126 [C::2117]` Alloc `0x6`(0x400000) → Map → `138.211` Alloc `0x7`(0x4000) → Map → BoCpuMap(token=7) → `138.250` Alloc `0x8`(0x10000) → Map → **`138.308209 [C::2129]` BoCpuMap handle=0x8（最后一次）** → `142.759174 [C::2153]` CLOSE calls=51。其间 140.623387 我方拒绝了第二个插件客户端（见 §6.3）。

---

## 2. 问 2：`BadArgument` 的来源；ABI 结构体是否不一致

### 2.1 语料里那条 `BadArgument` 的完整现场（`code_fact`）

```
250.812603 [C::3865]  === IOServiceOpen: AGXDeviceUserClient (type=0x1) ===
250.832709 [C::3866]  run() exit  BoAlloc depth=0 pid=235 -> 0xe00002c2 BadArgument
250.852647 [C::3867]  externalMethod() raw: selector=2 in=0 out=536 words=[00000000 … 00000000]
250.871706 [C::3868]  externalMethod() externalMethod 2 (BoAlloc) -> 0xe00002c2
250.891461 [C::3869]  CLOSE how=clientClose pid=235 type=0x1 … calls=1 methods=[BoAlloc]
```

- `code_fact`：这条 `BadArgument` **属于 `type=0x1` 那条连接**（`[C::3869]` 的 close 明确写 `type=0x1`、`calls=1`、`methods=[BoAlloc]`），**不属于任何 OPEN #5（type=0x4147）的连接**。
- `code_fact`：`raw:` 行给出**入参**（所以不是“日志未记录参数”）：`structureInputSize = 0`、`structureOutputSize = 536`。`words=[0×8]` 全零而不是 `-`，说明 `structureInput` 指针**非 NULL**（`[S:package/Gpu/service/A650UserClient.cpp:583-586]`：指针为空时打 `-`），即调用方给了一个**长度为 0** 的输入缓冲。

### 2.2 我方 `BoAlloc` 的三条拒绝路径，按触发顺序（`code_fact`）

| 顺序 | 位置 | 条件 | 本次是否命中 |
|---|---|---|---|
| ① | `[S:package/Gpu/service/A650UserClient.cpp:340]` → 宏 `[S::213-219]` | `!structureInput \|\| structureInputSize != sizeof(abi::BoAlloc)(=16)` | **命中**（实测 `in=0`） |
| ② | `[S:package/Gpu/service/A650UserClient.cpp:341]` → 宏 `[S::220-226]` | `!structureOutput \|\| structureOutputSize != sizeof(abi::BoAllocReply)(=8)` | 也会命中（实测 `out=536`），但 ① 先返回 |
| ③ | `[S:package/Gpu/service/A650UserClient.cpp:342]` | `!in->bytes \|\| in->contiguous > 1` | **不可能命中**：①已先返回，且 `in->bytes` 根本读不到 |

> 结论（`code_fact`）：这条 `BadArgument` 的**直接原因不是 `bytes=0` 或 `contiguous>1`**，而是**入参长度 0 ≠ 16**——即一个**按 Apple ABI（type=0x1，selector 2，输出 536 B、输入走 scalar）**调用的使用者，撞进了我们的 v2 记录式 ABI。`depth=0` 只是说明它没走 `'NTNL'` 隧道头。

### 2.3 客户端是否可能发出 `bytes=0` / `contiguous>1`（`code_fact`）

- Turnip 的 **唯一** `BoAlloc` 调用点：`[S:UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc:1159]`
  `NativeAdrenoAbiBoAlloc alloc = {.bytes = alloc_size, .align_log2 = 12, .contiguous = 0};` → `contiguous` **恒为 0**（字面量），`align_log2` 恒 12。
- 全语料里 `BoAlloc … BadArgument` 只出现 **2 条**，且**两条都是 `depth=0`**（`[C::3866]` pid=235；`seg-002.txt:1396` pid=248，属残留段）；**没有任何一条 `depth=1`（隧道内）的 BoAlloc 返回 `0xe00002c2`**。
  → `code_fact`：真机上的隧道调用方**从未**触发 ③ 号拒绝；触发 ③ 需要 `bytes=0`，而语料里**没有**这种调用。
- 反向证据：8 个 `BoAlloc` 全部成功并留下 `Alloc handle=…` 行（§1.3），失败只有过 `0xe00002bd NoMemory`（arena 128 槽耗尽，已修）——`seg-001.txt:1330/1379`、`seg-002.txt:806/922`。

### 2.4 逐字段对比 `abi::BoAlloc` 与官方 `NativeAdrenoAbiBoAlloc`（`code_fact`）

| # | 官方 `UniXNU/drivers/Adreno740/NativeAdrenoABI.h` | 我方 `package/Gpu/service/A650Abi.h` | 一致？ |
|---|---|---|---|
| 结构体名 | `struct NativeAdrenoAbiBoAlloc` `:55` | `struct BoAlloc` `:77` | 名字不同，布局无关 |
| 字段 1 | `uint64_t bytes;` `:56` | `UINT64 bytes;` `:78` | ✅ 8 B，偏移 0 |
| 字段 2 | `uint32_t align_log2;` `:57` | `UINT32 align_log2;` `:79` | ✅ 4 B，偏移 8 |
| 字段 3 | `uint32_t contiguous;` `:58` | `UINT32 contiguous;` `:80` | ✅ 4 B，偏移 12 |
| 总大小 | `static_assert(sizeof(...) == 16, "ABI alloc layout");` `:232` | `static_assert(sizeof(BoAlloc) == 16, "ABI alloc layout");` `:261` | ✅ 16 B |
| 回复体 | `NativeAdrenoAbiBoAllocReply{ uint64_t handle; }` `:60-62` | `BoAllocReply{ UINT64 handle; }` `:82-84`；`static_assert == 8` `:262` | ✅ 8 B |
| 方法号 | `NativeAdrenoMethodBoAlloc = 2` `:17` | `kMethodBoAlloc = 2` `:35` | ✅ |

> **结构体不一致这条根因被排除**（`code_fact`）：字段顺序、字段大小、结构体大小、方法号全部一致；两棵树各自都有 `static_assert == 16`。
> 调用方送来的长度也对得上：`dw_call()` 在隧道模式下发 `8 + sizeof(BoAlloc) = 24`（`[S:tu_knl_darwin.cc:232-237]`），我方剥掉 8 B 头后剩 16（`[S:package/Gpu/service/A650UserClient.cpp:303-307]`），正好等于 `sizeof(abi::BoAlloc)` ——所以隧道内 BoAlloc **不会**命中 ①/②。

**§2 小结**：`BadArgument` 与 ABI 结构体不一致**无关**；它是 `type=0x1`（Apple ABI 形状：`in=0/out=536`）的连接打到我们 v2 记录式 `BoAlloc` 上被长度校验挡住的结果。它发生在 **250.83 s**，与任何 `OPEN #5` 窗口（145/177/201/214/225/236 s）都不同连接，**不是放弃提交的原因**。

---

## 3. 问 3：沙箱拒绝与“失败”是否同步（只用时间关系说话）

### 3.1 每个进程的 `deny(1) file-write-create` 与它自己的时间线（`code_fact`，行号 fl03 `seg-000.txt`）

| pid | 拒绝行 | 拒绝时间 | 该进程 OPEN #5 | **Δ(拒绝→open#5)** | **最后一条我方调用** | **Δ(拒绝→最后调用)** | Δ(最后调用→close) |
|---|---|---|---|---|---|---|---|
| 58 | `:1917` `…/Library/Caches/org.unixnu.metal` | 120.742105 | 121.393284 | **+0.651 s** | 138.308209 | **+17.566 s** | 4.451 s |
| 126 | `:2207` 同上 | 144.730184 | 145.052827 | **+0.323 s** | 169.315255 | **+24.585 s** | 6.453 s |
| 167 | `:2517` 同上 | 177.049964 | 177.846723 | **+0.797 s** | 190.120771 | **+13.071 s** | 8.466 s |
| 198 | `:2743` 同上 | 201.129921 | 201.492229 | **+0.362 s** | 209.100016 | **+7.970 s** | 3.758 s |
| 214 | `:2911` 同上 | 214.370093 | 214.708286 | **+0.338 s** | 219.712045 | **+5.342 s** | 1.698 s |
| 224 | `:3072` 同上 | 224.759525 | 225.075126 | **+0.316 s** | 227.246851 | **+2.487 s** | 1.518 s |
| 235 | `:3229` 同上 | 235.696982 | 236.008510 | **+0.312 s** | 236.480425 | **+0.783 s** | 1.456 s |
| 235（后续） | `:3328` `/private/var/tmp/m2v` | 239.587822 | —（open#8 打点 0x68f2） | — | — | — | — |

### 3.2 时间关系能推出什么（`code_fact`）

1. **拒绝全部发生在 open#5 之前 0.312–0.797 s**，**没有一次**发生在最后一条调用之后。拒绝行的位置固定在「插件 mkdir 候选缓存目录 → 紧接着 IOServiceOpen(0x4147)」这个序列里。
2. 拒绝之后，客户端**继续调用了 0.783–24.585 s**，并且我方**成功建立/映射了 BO**（§1.3）。也就是说：**拒绝没有阻止 GPU 通道继续工作**。
3. 被拒的目录是谁：`/private/var/mobile/Library/Caches/org.unixnu.metal` = `[S:UniXNU/drivers/AdrenoMetal/SharedShaderCache.h:26]`（`pw_dir + "/Library/Caches/org.unixnu.metal"`）经 `[S::28] mkdir(root,0700)`；它是渲染服务取缓存目录循环的**候选 #5**（`order[] = {6,5,4,0,1,2,3}`，`[S:UniXNU/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:712]`）。
4. 而且**后备候选成功了**：`[C::2378]` 的 `type=0x41476814` 就是插件 `mark(0x6810 + i)`（`[S:NativeAdrenoMetalPlugin.mm:738]`），`0x6814` ⇒ **i=4**（`$HOME/Library/Caches/com.apple.backboardd`，`NATIVE_RENDER_SERVER="backboardd"` `[S:UniXNU/drivers/AdrenoMetal/NativeRenderServer.h:13]`）。随后 `0x6802`（`:2387`）只在 `device != nil` 时才打（`[S:NativeAdrenoMetalPlugin.mm:745-747]`），`0x6803`（`:2397`）在发布之后（`:838`）。
   → `code_fact`：**缓存目录被拒之后，设备仍然建出来了。**

**§3 结论**：用时间关系判读——“缓存目录被拒”**不是**放弃的直接原因。
（a）拒绝在最后一次调用**之前** 0.78–24.6 s；（b）拒绝后客户端还在正常工作、BO 还在成功分配与映射；（c）拒绝后设备仍被建出（0x6814+0x6802+0x6803）。
唯一成立的关联是：拒绝**改变了缓存落点**（候选 5 → 候选 4），这属于“插件选目录”的输入，不是“放弃提交”的时刻。

### 3.3 另一类拒绝（与上面必须分开）

`code_fact`：`Sandbox: mediaserverd(29) deny(1) iokit-open-user-client AGXDeviceUserClient` 出现在 `143.307453 [C::2164]`、`145.974120 [C::2257]`。这是 MACF **直接拒掉 open 本身**，属于另一类：被拒的进程（mediaserverd/29）拿不到 user client（对象在 `142.982` OPEN 后于 `143.413` CLOSE，`calls=0`），所以它连 `OPEN #5` 都到不了。它不能用来说明 backboardd 的放弃。

---

## 4. 问 4：`0x4147xxxx` 这些 type 是什么

### 4.1 协议定义（`code_fact`，源码）

- `[S:UniXNU/drivers/AdrenoMetal/NativeAdrenoUserTest.h:47-51]`：
  ```c
  void mark(uint32_t value) { … openFn(port, mach_task_self(), 0x41470000u | (value & 0xffff), &c) … closeFn(c); }
  ```
  → **type 的高 16 位恒为 `0x4147`（`'AG'`），低 16 位是一个 16 位「值」**；每次打点是一次 `IOServiceOpen` + 立刻 close。
- 文本流 `[S:NativeAdrenoUserTest.h:183-191]`：`mark(0x7fff)` 起行，然后**每个字符一次** `mark(0x7000 | (uint8_t)ch)`，上限 63 字符；`streamText7` 用 `0x7ffe` 起行（`:195-199`）。
- 打点值的语义表（插件侧）：`0x6800` = `makeGpu` 成功 `[S:NativeAdrenoMetalPlugin.mm:589]`；`0x68f1` = 找不到 turnip 库 `:591`；`0x6801` = 库可读 `:592`；`0x6A00|bits` = 渲染服务的深帧缓冲能力位 `:619`；`0x6810+i` = **第 i 个候选缓存目录建出了设备** `:738`；`0x68f2` = **没有建出设备** `:741`；`0x6802` = 设备已建 `:747`；`0x6803` = 设备已发布 `:838`。

### 4.2 判定：**两种都有，且能完全解码**（`code_fact`）

pid=235 的完整序列（fl03 `seg-000.txt`，行号见括号）：

```
0x6800 (235.233) 0x6801 (235.385) 0x6a3f (235.536)     ← 进度打点：makeGpu/库/能力位(bits=0x3f)
0x4147 (235.697) 0x4147 (235.980)                       ← 两次真实 IOServiceOpen（open#4 探测 / open#5 设备）
0x4147 (238.478) 0x4147 (238.741)                       ← 第二轮的探测/设备 open（这一轮失败）
0x68f2 (:3328, 239.587822)                              ← 失败打点：没有建出设备
0x7fff (:3337, 239.742512)                              ← 文本流起行
0x7050 0x7055 0x7042 0x7020 0x706e … (:3338…)           ← 每字符一次 IOServiceOpen
```

解码方法（`code_fact`）：取 `type & 0xffff`；`0x7fff/0x7ffe` = 起行；`0x7000..0x70ff` = `chr(value & 0xff)`。

解出的字符串（逐字符 63 个，`[C::3338]`–`[C::…250.427111]`）：

```
PUB no device: no bundled Vulkan device meets the runti
```

依据与闭合：插件在这条路径上是
`[S:NativeAdrenoMetalPlugin.mm:743] snprintf(text, sizeof text, "PUB no device: %.40s", nmb_last_error());`
`[S:NativeAdrenoMetalPlugin.mm:744] streamText(*gpu, text);`
——前缀 `"PUB no device: "` 15 字符 + `%.40s` 截断的 40 字符 = 55，但 `streamText` 上限 63，实测解出 55 字符后**正好停在 `runti`**（`"no bundled Vulkan device meets the runti"` 恰为 40 字符）⇒ 与源码逐字对齐。**这是整个语料里唯一一条显式失败文本。**

> 因此问 4 的答案是：**`0x41476800/0x6801/0x6a3f/0x6814/0x6802/0x6803` 这类是进度打点计数器（16 位值），`0x41477fff + 0x414770xx` 是分字符回传的文本**。两者共用同一个 `IOServiceOpen(0x41470000|value)` 载体。

### 4.3 我方驱动对这些 type 只打日志、无语义处理（`code_fact`，已确认）

- `[S:package/Gpu/service/A650UserClient.cpp:86]`：`LOG_S_INFO(… "OPEN pid=%d type=0x%x plugin=%d this-pid-open#%u prevType=0x%x prevMethods=[%s]")` —— 只记录。
- `[S::93]`：仅当 `openIndex_ >= 2 && type == abi::kPluginOpenType(0x4147)` 打一条 `##### OPEN #…` 横幅，`type` 只参与相等比较。
- `[S::98]`：`type != 0x4147` 时打一行 `user client opened with non-plugin type=0x%x (pid=%d)`。
- 之后 `initWithTask` 直接把 `type_ = type` 存起来，**`type` 不再参与任何分支**；`clientMemoryForType` 用的是 BO token，不是 type。全文件 grep `type_` 只有 init/日志/close 日志三处使用。
- 语料侧吻合：每次打点都产生 `probe → ATTEMPT#N → OPEN → "non-plugin type=…" → IOServiceOpen → CLOSE life≈70–130 ms calls=0 methods=[]` 这套 6 行（例：`[C::3337-3343]`）。**没有任何一次打点被赋予了语义或记忆。**

---

## 5. 问 5：7~13 秒空档在哪一侧

### 5.1 空档实测（`code_fact`，相邻两条**我方方法日志**的时间差）

| 进程 | 空档 | 前一条我方日志 | 后一条我方日志 | 跨过的是什么边界 |
|---|---|---|---|---|
| 126 | **2.523 s** | `145.682769` clientMemoryForType token=12（6 MiB 映射完） | `148.205301` BoAlloc 0xd | 客户端两次调用之间 |
| 126 | **13.114 s** | `148.252970` BoMap 0xd（`[C::2268]`） | `161.366864` BoCpuMap 0xd（`[C::2336]`） | 客户端两次调用之间 |
| 126 | **7.324 s** | `161.413683` BoAlloc 0xe | `168.737443` SetPriority(0,3)（`[C::2405]`） | 客户端两次调用之间 |
| 167 | 5.340 s | `178.695425` mapmem token=21 | `184.035791` BoAlloc 0x16 | 同上 |
| 167 | 4.412 s | `184.497508` mapmem token=22 | `188.909569` BoAlloc 0x17 | 同上 |
| 198 | 4.269 s | `202.129651` mapmem token=30 | `206.398814` BoAlloc 0x1f | 同上 |
| 198 | 2.257 s | `206.610311` mapmem token=32 | `208.867391` SetPriority(0,3) | 同上 |
| 214 | 3.081 s | `215.396055` mapmem token=39 | `218.477473` BoAlloc 0x28 | 同上 |
| 224 / 235 | — | 无 >1.5 s 空档（这两个进程整段只有 3.7 s / 1.9 s） | | |
| 58 | **13.670 s** | `122.184739` mapmem token=4（6 MiB，`[C::1990]`） | `135.854977` BoAlloc 0x5（`[C::2063]`） | 同上 |

### 5.2 为什么可以判定“不是我方方法内部”（`code_fact` → `inference`）

`code_fact`：这几条日志语句都是**方法返回前的最后一句**，后面只剩几条不阻塞的语句：

- `A650BoArena::Alloc`：`[S:package/Gpu/service/A650BoArena.cpp:73]` 打 alloc 行 → `:76 return Result::Ok;`；回到 `kMethodBoAlloc` 只剩 `SetOwner` / `out.handle` / `memcpy(8 B)` / `return`（`[S:package/Gpu/service/A650UserClient.cpp:344-348]`）。
- `A650BoArena::Map`：`[S:A650BoArena.cpp:180]` 打 map 行 → `:183 return Result::Ok;`；回到 `kMethodBoMap` 只剩 `out.iova` / `memcpy` / `return`（`[S:A650UserClient.cpp:384-386]`）。中间那 13.114 s 的前一条正是这个 map 行。
- `BoCpuMap`：`[S:A650UserClient.cpp:516-524]` 依次做 `Descriptor/CpuToken/Lookup`（内存表查询）→ `:522` 打行 → `memcpy` → `return`。

`inference`（结论，理由如上）：这些语句之后我方没有任何能阻塞 7–13 s 的调用（无锁等待、无 IOKit 往返、无 IOFree/IOAllocate 大块），因此**空档落在客户端用户态**：客户端拿到返回值后自己去做别的事，再发下一条方法。

`code_fact`（旁证：客户端在空档里确实在做非 GPU 的事）：

- `168.702698 [C::2404]` `registry property read[64]: BaseAddressAlignmentRequirement` —— 这是客户端在调 `getProperty`（我方 `[S:package/Gpu/service/A650Publish.cpp:95]` 打点），**不是** external method；它落在 126 的 7.324 s 空档里。
- `0x6800/0x6801/0x6a3f`（144.256/144.409/144.573，即 `[C::…]` 里 126 的三条打点 OPEN）落在 open#4 之前，说明空档前后客户端在跑插件自己的发现/建目录逻辑。
- 空档长度在 7 个进程里从 1.5 s 变到 13.7 s、且**同一进程内不固定**（126 的 13.114 s），不是固定的超时/重试节拍。

**§5 结论**：7~13 s 空档**全部发生在客户端两次调用之间**（我方相邻两条方法日志之间），**不是**我方某方法内部；因此在因果上**不能归因于驱动**，它是客户端侧的编译/等待/枚举工作。

---

## 6. 其它从语料里新拿到、会影响判读的事实

### 6.1 设备其实建出来了（`code_fact`）

`[C::2378/2387/2397]`（126）、`[C::…]`（167/198/214/224 同型）都出现 **`0x6814` → `0x6802` → `0x6803`**。按插件源码，`0x6802` 只在 `device != nil` 时打（`[S:NativeAdrenoMetalPlugin.mm:745-747]`），`0x6803` 在设备发布后打（`:838`）。
→ 对 pid=58/126/167/198/214/224：**Metal 设备建立成功的**，随后 1.5–8.5 s 静默、再 close。

### 6.2 至少有一轮明确建不出设备（`code_fact`）

pid=235 的 236.0 s / 238.8 s 两轮：open#5（`[C::3245]`）之后**没有** `0x6814/0x6802`，而 238.7 s 那轮在 `239.587822` 打出 **`0x68f2`**，随后流式回传 **`PUB no device: no bundled Vulkan device meets the runti…`**（§4.2）。
→ 同一镜像上，**“建出设备”与“建不出设备”两种结局都出现过**。

### 6.3 只有一个进程能拿到插件通道，其余被我们拒掉（`code_fact`）

`[C::2145] 140.623387`：`[E GPU::publish] A650Publish.cpp:152 MakeUserClient() refusing a second plugin client (pid=29): single address space, see ARCHITECTURE §11.2`（源码 `[S:package/Gpu/service/A650Publish.cpp:151-152]`）。
同一模式在 150 / 201 / 225 等进程上重复出现（`grep -rn 'refusing a second plugin client'` 在 fl03/fl04/fl02/p1b/sk01/sk03/l3 各有命中）。
→ `code_fact`：`mediaserverd(29/150/201)` 等**永远拿不到** 0x4147 通道；随后它们的 open 被 MACF 拒（§3.3）。**“只有渲染服务的这一条连接在做 GPU 事”是这个驱动的现状，不是本轮新故障。**

### 6.4 每次 close 之后进程就没了（`code_fact`）

- 126 的 CLOSE（`175.768748`）之后：`175.839676 [C::2479]` `Received 'Get Loaded Kext Info By UUID' request from user space.`（崩溃收集类请求）；`175.902841 [C::2482]` `Process[150] crashed: mediaserverd. Too many corpses being created.`；`175.947137` 出现 `/usr/libexec/backboardd[167] ==> backboardd`（**新 pid 的 backboardd**）；`176.481793` 起 pid=167 开始完整的 0x6800→open#4→open#5 序列。
- 全窗口 pid 顺序 `58 → 126 → 167 → 198 → 214 → 224 → 235`，每个 pid 的 GPU 行**在 close 后不再出现任何一条**。
- `inference`：这些 `clientClose` 是**进程销毁**路径（`AGXDeviceUserClient::clientClose` 由 task 拆除触发），不是客户端“主动放弃后优雅关闭”。`未确认`：backboardd(126) 自己的 `Process[126] crashed:` 行**没有**出现在语料里（只看到 mediaserverd 的），缺证据：crash report 或 `task_terminate` 原因的 klog。

### 6.5 一处与 `clientMemoryForType` 有关的未闭合观察（`未确认`）

`code_fact`：所有 42 条 `clientMemoryForType: bo token=…` 行都是 `asked=0x0 cacheMode=0x0`（例 `[C::2229]`、`[C::2251]`）。
`code_fact`：客户端那边传的是 `options = kIOMapAnywhere | kIOMapCopybackCache`（`[S:UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc:1324-1326]`，因为我们的 `Query` 回了 `flags=0x2`=`NativeAdrenoParamsOwnedCoherent`，见 `[C::2228]`），即期望 `asked=0x301`。
→ 观测与源码矛盾：`clientMemoryForType` 的 `*options` 收到的**不是** `IOConnectMapMemory64` 的调用方 flags。**未确认**这是 XNU 语义（`options` 只承载驱动侧附加位）还是我方的记录/传参问题；**缺证据**：在 `clientMemoryForType` 里把 `IOConnectMapMemory64` 的原始 options 与最终 `*options` 同时打出来（两行），或直接读 XNU `IOUserClient::clientMemoryForType` 的调用点。
影响面：如果最终映射不是客户端以为的 Copyback（`cacheMode=0` = `kIOMapDefaultCache`），CPU/GPU 一致性假设会错位——**但这不能解释“零 Submit”**（零 Submit 时还没有任何 GPU 读写）。

---

## 7. 按证据排序的最可能根因（最多 3 条）

> 排序依据：证据强度（直接观测 > 算术闭合 > 源码事实 > 间接推断）× 与“不再提交”的时间邻近度。
> 每条都给出**可判读的验证方法**（下一轮日志出现/缺失哪一行）。

### R1 · 放弃点在我方驱动之外：客户端在设备建立阶段收尾后再也没有调用，且从无提交入口被调用

- **支撑（`code_fact`）**：
  1. 7/7 个进程的最后一条我方调用都是设备建立期的 `BoAlloc/BoMap/BoCpuMap`，之后 **1.456–8.466 s 零调用**才 close（§1.1）。
  2. `calls=` 算术在 6/7 个进程上**精确闭合**，证明那段静默里没有任何被我方漏记的调用（§1.2）。
  3. 全窗口 `Submit` 方法调用 = 0；`methods=` 从不含 `Submit`/`CreateQueue`（§1.1）。
  4. **Turnip 后端根本没有 `CreateQueue` 调用点**：`[S:UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc]` 里 `NativeAdrenoMethod*` 的完整出现集合是 BoAlloc/BoCpuMap/BoCpuUnmap/BoFree/BoImport/BoMap/GetDeviceInfo/GetMetadata/GetStatus/GetSurfaceGen/GetTimestamp/Note/Query/SetMetadata/SetPriority/**Submit**/SubmitManifest/WaitFence —— **没有 `CreateQueue`**。→ “方法集里没有 CreateQueue”**不能**当作失败判据。
  5. 7~13 s 空档全部落在客户端两次调用之间（§5），不是驱动内部。
- **含义**：驱动没有在这个窗口里拒绝任何真实请求；给驱动加日志/加校验都无法解释这一段。
- **验证方法**：在客户端侧加一条**不可被截断**的判据——在 `tu_knl_darwin.cc` 的 `darwin_submit_chunk()`（`[S::2164]`）入口、以及 `tu_queue_submit` 入口各写一条 `NativeAdrenoMethodNote`（方法 18，插件侧已实现，受 kNoteWords 限制但单值足够）带序号。
  **若 R1 成立**：下一轮日志里 `Note kind=…` 行**整轮不出现**（说明从未走到提交）；反之若出现 `Note` 而紧跟着没有 `Submit`，则根因改为“提交在客户端内部被丢弃”，方向换成 `Submit` 组包/IB 校验。

### R2 · 设备建立本身在 bridge/turnip 层不稳定（同一镜像既有成功也有显式失败）

- **支撑（`code_fact`）**：
  1. pid=58/126/167/198/214/224 的 `0x6814 + 0x6802 + 0x6803` ⇒ 设备建出并发布（§6.1）。
  2. pid=235 的 238.7 s 轮次打出 `0x68f2` 并流式回传 **`PUB no device: no bundled Vulkan device meets the runti…`**（§4.2 / §6.2），该文本与 `[S:NativeAdrenoMetalPlugin.mm:743]` 的 `"PUB no device: %.40s"` 逐字对齐。
  3. 同一进程（235）在 236.0 s 轮次**既没有** `0x6814/0x6802` **也没有** `0x68f2`（只有 open#5 的 3 组 BO，`[C::3245-3275]`）——即“设备建立没完成、也没走到报错文本”的中间态也存在。
- **含义**：`native_bridge_metal_open()` 的返回值在同一个镜像上不稳定；当它失败时客户端拿不到可用设备，自然永远不会提交；当它“成功”时（0x6802），客户端仍然在 1.5–8.5 s 内消失（交给 R1/R3）。
- **验证方法**：把 `nmb_last_error()` 的**全文（不只 40 字符）**+ `native_bridge_metal_open` 的返回指针，在 `[S:NativeAdrenoMetalPlugin.mm:738-747]` 的**两个分支**都打点（成功也打），并用 `streamText` 回传。
  **若 R2 成立**：下一轮每个设备创建轮次都会出现三者之一——`0x6810..0x6816`（成功，带候选号 i）、`0x68f2 + "PUB no device: " + 完整 error`（失败）——且**失败轮次的 open#5 之后不再出现任何 BoAlloc**（对照本语料：235 的失败轮次恰好在 open#5 后只有 3 组 BO、无 `0x6814`）。

### R3 · `clientClose` 是进程销毁：设备刚建好、渲染服务就被拆掉（crash/重启环）

- **支撑（`code_fact`）**：
  1. 每个 close 之后同一 pid **再无任何 GPU 行**，0.03–0.19 s 内出现下一个 pid 的完整 `0x6800→open#4→open#5` 序列（126 的 close `175.768748` → `175.947137` 新 backboardd[167] 的 protobox 行 → `176.481793` 起 167 的 GPU 序列）。
  2. close 之后 0.071 s 出现 `Received 'Get Loaded Kext Info By UUID' request from user space.`（`[C::2479]`），0.134 s 出现 `Process[150] crashed: mediaserverd. Too many corpses being created.`（`[C::2482]`）。
  3. pid 序列 `58→126→167→198→214→224→235` 是**同一可执行文件的连续新实例**（每个新 pid 都从 `0x6800` 重新开始）。
  4. 设备建成功（`0x6802`）之后仅 1.5–8.5 s 就 close，期间零调用——**不是**客户端自己算完/画完再退出（那会伴随 `Submit`）。
- **含义**：如果客户端进程在设备发布后随即被杀，那么“为什么不提交”就等于“它没有活到能提交”。这与 R1 相容（R1 说“没走到提交”，R3 说“没时间走到”）。
- **`未确认`**：语料里**没有** `Process[126/167/198/214/224/235] crashed: backboardd` 这样的行。缺证据：①崩溃报告（`/private/var/mobile/Library/Logs/CrashReporter/…`）；②`clientClose` 里打印 `task_pid` 与 `task->active()` 状态；③XNU 侧 `task_terminate` 原因。
- **验证方法**：在 `AGXDeviceUserClient::clientClose`（`[S:package/Gpu/service/A650UserClient.cpp:280-291]`）里加一行 `klog`：`CLOSE why=… task=%p pid=%d active_before=%d`（在 `terminate()` 之前取 `task_->active()`；若取不到就用 `proc_pidinfo` 判存活）。
  **若 R3 成立**：下一轮每个 close 行之后 1 s 内必出现 `Process[<同一 pid>] crashed: …` 或该 pid 的 crash-report 生成行；且 close 行的 `active_before` 为 0（task 已被标记死亡）而不是 1。

### 明确排除（有证据，不再是候选）

| 候选 | 排除依据 |
|---|---|
| ABI 结构体不一致 / 字段错位 | §2.4 逐字段 + 双方 `static_assert == 16` 全一致；隧道内 BoAlloc 从未返回 `BadArgument`（只有 2 条 `depth=0`） |
| `bytes=0` / `contiguous>1` 触发的 `BadArgument` | §2.2：该次调用 `in=0`（长度 0 ≠ 16）先命中长度校验，`in->bytes` 读不到；客户端 `contiguous` 是字面量 0（`[S:tu_knl_darwin.cc:1159]`） |
| `BadArgument` 让客户端放弃 | 它发生在 `250.83 s` 的 `type=0x1` 连接上（`[C::3865-3869]`），与 7 个 OPEN #5 窗口是不同连接、不同时刻 |
| 缓存目录 `deny(1) file-write-create` 让客户端放弃 | §3.2：拒绝在最后一次调用**之前** 0.78–24.6 s；拒绝后 BO 仍成功分配、设备仍建出（`0x6814+0x6802+0x6803`） |
| 驱动在空档里卡住 | §5.2：空档两侧的日志都是方法返回前最后一句，其后无阻塞调用；空档长度在 1.5–13.7 s 间无固定节拍 |
| arena 128 槽耗尽（`NoMemory`） | 本期 7 个窗口内 **0 条** `0xe00002bd`（该错只在 `seg-001/seg-002` 的 pid=235/248 段出现，且属已修问题） |

---

## 8. 未确认清单（缺什么证据）

1. **pid=235 少记的那 1 条调用**是什么 → 需在 `kMethodBoFree` 成功分支补日志（§1.2）。
2. **backboardd 每个 pid 为什么会消失**（R3）→ 需 crash report 或 `clientClose` 里的 task 状态（§6.4）。
3. **`nmb_last_error()` 全文**（`"no bundled Vulkan device meets the runti…"` 之后的 40 字符外内容）→ 本工作树里 `grep -rI 'no bundled' .` 无命中，产生该字符串的翻译单元**不在当前 checkout**，无法从源码确认为何拒绝（§4.2 / §6.2）。
4. **一次设备创建为什么会有两次 0x4147 open**（短探测 open#4 + 长 open#5）→ 需插件侧在 `native_bridge_metal_open` 前后打点（或看 `nmb_open_device` 是否先开一条能力探测连接）。本报告只按观测把 BO 全部归到 open#5。
5. **`clientMemoryForType` 的 `asked=0x0`** 与客户端传 `0x301` 的矛盾（§6.5）→ 需在 `clientMemoryForType` 里同时打 `IOConnectMapMemory64` 原始 options 与最终 `*options`。
6. **`0x6a3f` 的 bits=0x3f 是否全为 1 是正常值**（`0x6A00|bits`，`[S:NativeAdrenoMetalPlugin.mm:619]` 的位定义）→ 需对照 `CAEnableDeepFramebuffer`/MobileGestalt 的实际返回值。

---

## 附录 A：逐进程完整我方方法日志（自动生成，行号均为 fl03 `seg-000.txt`）

> 生成方式：按 `OPEN #5` 与配对 `CLOSE` 切窗，取窗内所有“我方方法/映射”行，剔除带其他 `pid=` 的行。
> 说明 1：本表**不剔除**重叠时段的 pid 无主行（见我方的 `pid=58` 短 open#4 与 126 的窗口重叠），因为那些行确实落在该窗口内；`calls=` 的闭合校验已在 §1.2 用剔除后的数字做过。
>
> 说明 2：`open#6`、`open#7`（仅 pid=235）也一并列出——它们是**短探测连接**（`calls=11`，只发 Query/GetTimestamp×2/DeviceInfo/SetPriority，无任何 BO），与 `open#5` 的设备创建连接要分开看。
>
> 说明 3：`IOConnectMapMemory64` 行是我方 `clientMemoryForType` 被调用（客户端 `IOConnectMapMemory64`），不是 external method，故不计入 `calls=`。

### pid=58 · open#5 · 121.393284 `[C::1937]` → 142.759174 `[C::2153]`（life=21343.653 ms, calls=51）

`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 31 行（其中 25 条真实方法调用 + 6 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 121.553792 | 1941 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 121.573437 | 1942 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 121.609126 | 1960 | SetPriority | `fg=1 bg=3` |
| 121.630164 | 1961 | BoAlloc | `handle=0x100000001 bytes=0x8000` |
| 121.678029 | 1964 | BoMap | `handle=0x100000001 iova=0x70000000 bytes=0x8000` |
| 121.708471 | 1966 | BoCpuMap | `handle=0x100000001 token=1 bytes=0x8000` |
| 121.730718 | 1967 | IOConnectMapMemory64 | `token=1 bytes=32768 asked=0x0` |
| 121.790679 | 1974 | BoAlloc | `handle=0x100000002 bytes=0x20000` |
| 121.851556 | 1977 | BoMap | `handle=0x100000002 iova=0x70005000 bytes=0x20000` |
| 121.871493 | 1978 | BoCpuMap | `handle=0x100000002 token=2 bytes=0x20000` |
| 121.907749 | 1979 | IOConnectMapMemory64 | `token=2 bytes=131072 asked=0x0` |
| 121.945931 | 1980 | BoAlloc | `handle=0x3 bytes=0x4000` |
| 121.998525 | 1983 | BoMap | `handle=0x3 iova=0x70025000 bytes=0x4000` |
| 122.008191 | 1984 | BoCpuMap | `handle=0x3 token=3 bytes=0x4000` |
| 122.028462 | 1985 | IOConnectMapMemory64 | `token=3 bytes=16384 asked=0x0` |
| 122.079741 | 1986 | BoAlloc | `handle=0x4 bytes=0x600000` |
| 122.119733 | 1988 | BoMap | `handle=0x4 iova=0x70026000 bytes=0x600000` |
| 122.163128 | 1989 | BoCpuMap | `handle=0x4 token=4 bytes=0x600000` |
| 122.184739 | 1990 | IOConnectMapMemory64 | `token=4 bytes=6291456 asked=0x0` |
| 135.854977 | 2063 | BoAlloc ⏱**13.670 s 空档** | `handle=0x5 bytes=0x10000` |
| 138.062157 | 2116 | SetPriority ⏱**2.207 s 空档** | `fg=0 bg=3` |
| 138.091126 | 2117 | BoAlloc | `handle=0x6 bytes=0x400000` |
| 138.131716 | 2119 | BoMap | `handle=0x6 iova=0x70636000 bytes=0x400000` |
| 138.151898 | 2120 | BoAlloc | `handle=0x7 bytes=0x4000` |
| 138.191269 | 2122 | BoMap | `handle=0x7 iova=0x70a36000 bytes=0x4000` |
| 138.210551 | 2123 | BoCpuMap | `handle=0x7 token=7 bytes=0x4000` |
| 138.230315 | 2124 | IOConnectMapMemory64 | `token=7 bytes=16384 asked=0x0` |
| 138.250109 | 2126 | BoAlloc | `handle=0x8 bytes=0x10000` |
| 138.289290 | 2128 | BoMap | `handle=0x8 iova=0x70a3a000 bytes=0x10000` |
| 138.308209 | 2129 | BoCpuMap | `handle=0x8 token=8 bytes=0x10000` |
| 138.336800 | 2130 | IOConnectMapMemory64 | `token=8 bytes=65536 asked=0x0` |

### pid=126 · open#5 · 145.052827 `[C::2224]` → 175.768748 `[C::2475]`（life=30691.575 ms, calls=59）

`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 36 行（其中 29 条真实方法调用 + 7 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 145.148440 | 2228 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 145.167731 | 2229 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 145.186382 | 2230 | SetPriority | `fg=1 bg=3` |
| 145.205693 | 2231 | BoAlloc | `handle=0x9 bytes=0x8000` |
| 145.244279 | 2233 | BoMap | `handle=0x9 iova=0x70000000 bytes=0x8000` |
| 145.263167 | 2234 | BoCpuMap | `handle=0x9 token=9 bytes=0x8000` |
| 145.282337 | 2235 | IOConnectMapMemory64 | `token=9 bytes=32768 asked=0x0` |
| 145.352100 | 2237 | BoAlloc | `handle=0xa bytes=0x20000` |
| 145.399157 | 2239 | BoMap | `handle=0xa iova=0x70005000 bytes=0x20000` |
| 145.417967 | 2240 | BoCpuMap | `handle=0xa token=10 bytes=0x20000` |
| 145.452007 | 2241 | IOConnectMapMemory64 | `token=10 bytes=131072 asked=0x0` |
| 145.472246 | 2242 | BoAlloc | `handle=0xb bytes=0x4000` |
| 145.515176 | 2244 | BoMap | `handle=0xb iova=0x70025000 bytes=0x4000` |
| 145.543174 | 2245 | BoCpuMap | `handle=0xb token=11 bytes=0x4000` |
| 145.563196 | 2246 | IOConnectMapMemory64 | `token=11 bytes=16384 asked=0x0` |
| 145.591498 | 2247 | BoAlloc | `handle=0xc bytes=0x600000` |
| 145.630851 | 2249 | BoMap | `handle=0xc iova=0x70026000 bytes=0x600000` |
| 145.663508 | 2250 | BoCpuMap | `handle=0xc token=12 bytes=0x600000` |
| 145.682769 | 2251 | IOConnectMapMemory64 | `token=12 bytes=6291456 asked=0x0` |
| 148.205301 | 2266 | BoAlloc ⏱**2.523 s 空档** | `handle=0xd bytes=0x10000` |
| 148.252970 | 2268 | BoMap | `handle=0xd iova=0x70626000 bytes=0x10000` |
| 161.366864 | 2336 | BoCpuMap ⏱**13.114 s 空档** | `handle=0xd token=13 bytes=0x10000` |
| 161.384485 | 2337 | IOConnectMapMemory64 | `token=13 bytes=65536 asked=0x0` |
| 161.413683 | 2339 | BoAlloc | `handle=0xe bytes=0x200000` |
| 168.737443 | 2405 | SetPriority ⏱**7.324 s 空档** | `fg=0 bg=3` |
| 168.761230 | 2406 | BoAlloc | `handle=0xf bytes=0x400000` |
| 168.796771 | 2408 | BoMap | `handle=0xf iova=0x70836000 bytes=0x400000` |
| 168.823849 | 2409 | BoAlloc | `handle=0x10 bytes=0x4000` |
| 168.859126 | 2411 | BoMap | `handle=0x10 iova=0x70c36000 bytes=0x4000` |
| 168.876382 | 2412 | BoCpuMap | `handle=0x10 token=16 bytes=0x4000` |
| 168.894557 | 2413 | IOConnectMapMemory64 | `token=16 bytes=16384 asked=0x0` |
| 168.912211 | 2414 | BoAlloc | `handle=0x11 bytes=0x10000` |
| 168.947647 | 2417 | BoMap | `handle=0x11 iova=0x70c3a000 bytes=0x10000` |
| 168.964920 | 2418 | BoCpuMap | `handle=0x11 token=17 bytes=0x10000` |
| 168.982652 | 2419 | IOConnectMapMemory64 | `token=17 bytes=65536 asked=0x0` |
| 169.315255 | 2422 | BoMap | `handle=0xe iova=0x70636000 bytes=0x200000` |

### pid=167 · open#5 · 177.846723 `[C::2534]` → 198.586772 `[C::2701]`（life=20718.420 ms, calls=57）

`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 35 行（其中 28 条真实方法调用 + 7 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 178.036663 | 2540 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 178.057556 | 2541 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 178.077895 | 2542 | SetPriority | `fg=1 bg=3` |
| 178.108760 | 2543 | BoAlloc | `handle=0x12 bytes=0x8000` |
| 178.158178 | 2545 | BoMap | `handle=0x12 iova=0x70000000 bytes=0x8000` |
| 178.178552 | 2546 | BoCpuMap | `handle=0x12 token=18 bytes=0x8000` |
| 178.206921 | 2547 | IOConnectMapMemory64 | `token=18 bytes=32768 asked=0x0` |
| 178.248347 | 2548 | BoAlloc | `handle=0x13 bytes=0x20000` |
| 178.289240 | 2550 | BoMap | `handle=0x13 iova=0x70005000 bytes=0x20000` |
| 178.326539 | 2551 | BoCpuMap | `handle=0x13 token=19 bytes=0x20000` |
| 178.347154 | 2552 | IOConnectMapMemory64 | `token=19 bytes=131072 asked=0x0` |
| 178.368691 | 2553 | BoAlloc | `handle=0x14 bytes=0x4000` |
| 178.417485 | 2555 | BoMap | `handle=0x14 iova=0x70025000 bytes=0x4000` |
| 178.446538 | 2556 | BoCpuMap | `handle=0x14 token=20 bytes=0x4000` |
| 178.467023 | 2557 | IOConnectMapMemory64 | `token=20 bytes=16384 asked=0x0` |
| 178.594941 | 2563 | BoAlloc | `handle=0x15 bytes=0x600000` |
| 178.635913 | 2565 | BoMap | `handle=0x15 iova=0x70026000 bytes=0x600000` |
| 178.674927 | 2566 | BoCpuMap | `handle=0x15 token=21 bytes=0x600000` |
| 178.695425 | 2567 | IOConnectMapMemory64 | `token=21 bytes=6291456 asked=0x0` |
| 184.035791 | 2605 | BoAlloc ⏱**5.340 s 空档** | `handle=0x16 bytes=0x10000` |
| 184.431866 | 2607 | BoMap | `handle=0x16 iova=0x70626000 bytes=0x10000` |
| 184.452461 | 2608 | BoCpuMap | `handle=0x16 token=22 bytes=0x10000` |
| 184.497508 | 2609 | IOConnectMapMemory64 | `token=22 bytes=65536 asked=0x0` |
| 188.909569 | 2621 | BoAlloc ⏱**4.412 s 空档** | `handle=0x17 bytes=0x200000` |
| 189.100466 | 2659 | BoMap | `handle=0x19 iova=0x70c36000 bytes=0x4000` |
| 189.858491 | 2653 | SetPriority | `fg=0 bg=3` |
| 189.897742 | 2654 | BoAlloc | `handle=0x18 bytes=0x400000` |
| 189.941056 | 2656 | BoMap | `handle=0x18 iova=0x70836000 bytes=0x400000` |
| 189.962374 | 2657 | BoAlloc | `handle=0x19 bytes=0x4000` |
| 190.014814 | 2660 | BoCpuMap | `handle=0x19 token=25 bytes=0x4000` |
| 190.036048 | 2661 | IOConnectMapMemory64 | `token=25 bytes=16384 asked=0x0` |
| 190.057585 | 2663 | BoAlloc | `handle=0x1a bytes=0x10000` |
| 190.100006 | 2665 | BoMap | `handle=0x1a iova=0x70c3a000 bytes=0x10000` |
| 190.120771 | 2666 | BoCpuMap | `handle=0x1a token=26 bytes=0x10000` |
| 190.142012 | 2667 | IOConnectMapMemory64 | `token=26 bytes=65536 asked=0x0` |

### pid=198 · open#5 · 201.492229 `[C::2759]` → 212.857651 `[C::2872]`（life=11335.326 ms, calls=61）

`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 37 行（其中 30 条真实方法调用 + 7 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 201.597727 | 2764 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 201.618914 | 2765 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 201.639230 | 2766 | SetPriority | `fg=1 bg=3` |
| 201.659816 | 2767 | BoAlloc | `handle=0x1b bytes=0x8000` |
| 201.700031 | 2769 | BoMap | `handle=0x1b iova=0x70000000 bytes=0x8000` |
| 201.719701 | 2770 | BoCpuMap | `handle=0x1b token=27 bytes=0x8000` |
| 201.774001 | 2771 | IOConnectMapMemory64 | `token=27 bytes=32768 asked=0x0` |
| 201.823999 | 2772 | BoAlloc | `handle=0x1c bytes=0x20000` |
| 201.865236 | 2774 | BoMap | `handle=0x1c iova=0x70005000 bytes=0x20000` |
| 201.884880 | 2775 | BoCpuMap | `handle=0x1c token=28 bytes=0x20000` |
| 201.904944 | 2776 | IOConnectMapMemory64 | `token=28 bytes=131072 asked=0x0` |
| 201.925729 | 2777 | BoAlloc | `handle=0x1d bytes=0x4000` |
| 201.965563 | 2779 | BoMap | `handle=0x1d iova=0x70025000 bytes=0x4000` |
| 201.985503 | 2780 | BoCpuMap | `handle=0x1d token=29 bytes=0x4000` |
| 202.048131 | 2782 | BoAlloc | `handle=0x1e bytes=0x600000` |
| 202.088432 | 2784 | BoMap | `handle=0x1e iova=0x70026000 bytes=0x600000` |
| 202.109256 | 2786 | BoCpuMap | `handle=0x1e token=30 bytes=0x600000` |
| 202.129651 | 2787 | IOConnectMapMemory64 | `token=30 bytes=6291456 asked=0x0` |
| 206.398814 | 2799 | BoAlloc ⏱**4.269 s 空档** | `handle=0x1f bytes=0x10000` |
| 206.439665 | 2801 | BoMap | `handle=0x1f iova=0x70626000 bytes=0x10000` |
| 206.459321 | 2802 | BoCpuMap | `handle=0x1f token=31 bytes=0x10000` |
| 206.498021 | 2803 | IOConnectMapMemory64 | `token=31 bytes=65536 asked=0x0` |
| 206.520599 | 2804 | BoAlloc | `handle=0x20 bytes=0x200000` |
| 206.561308 | 2806 | BoMap | `handle=0x20 iova=0x70636000 bytes=0x200000` |
| 206.581021 | 2807 | BoCpuMap | `handle=0x20 token=32 bytes=0x200000` |
| 206.610311 | 2808 | IOConnectMapMemory64 | `token=32 bytes=2097152 asked=0x0` |
| 208.867391 | 2844 | SetPriority ⏱**2.257 s 空档** | `fg=0 bg=3` |
| 208.895040 | 2845 | BoAlloc | `handle=0x21 bytes=0x400000` |
| 208.934413 | 2847 | BoMap | `handle=0x21 iova=0x70836000 bytes=0x400000` |
| 208.954123 | 2848 | BoAlloc | `handle=0x22 bytes=0x4000` |
| 208.993200 | 2850 | BoMap | `handle=0x22 iova=0x70c36000 bytes=0x4000` |
| 209.001861 | 2851 | BoCpuMap | `handle=0x22 token=34 bytes=0x4000` |
| 209.022043 | 2852 | IOConnectMapMemory64 | `token=34 bytes=16384 asked=0x0` |
| 209.041611 | 2853 | BoAlloc | `handle=0x23 bytes=0x10000` |
| 209.080846 | 2855 | BoMap | `handle=0x23 iova=0x70c3a000 bytes=0x10000` |
| 209.100016 | 2856 | BoCpuMap | `handle=0x23 token=35 bytes=0x10000` |
| 209.119692 | 2857 | IOConnectMapMemory64 | `token=35 bytes=65536 asked=0x0` |

### pid=214 · open#5 · 214.708286 `[C::2929]` → 221.409861 `[C::3027]`（life=6685.702 ms, calls=55）

`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 33 行（其中 27 条真实方法调用 + 6 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 214.805859 | 2933 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 214.825557 | 2934 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 214.844562 | 2935 | SetPriority | `fg=1 bg=3` |
| 214.864126 | 2936 | BoAlloc | `handle=0x24 bytes=0x8000` |
| 214.903463 | 2938 | BoMap | `handle=0x24 iova=0x70000000 bytes=0x8000` |
| 214.959497 | 2939 | BoCpuMap | `handle=0x24 token=36 bytes=0x8000` |
| 214.992528 | 2940 | IOConnectMapMemory64 | `token=36 bytes=32768 asked=0x0` |
| 215.023693 | 2941 | BoAlloc | `handle=0x25 bytes=0x20000` |
| 215.073488 | 2943 | BoMap | `handle=0x25 iova=0x70005000 bytes=0x20000` |
| 215.092618 | 2944 | BoCpuMap | `handle=0x25 token=37 bytes=0x20000` |
| 215.139006 | 2945 | IOConnectMapMemory64 | `token=37 bytes=131072 asked=0x0` |
| 215.159573 | 2946 | BoAlloc | `handle=0x26 bytes=0x4000` |
| 215.201154 | 2949 | BoMap | `handle=0x26 iova=0x70025000 bytes=0x4000` |
| 215.233427 | 2950 | BoCpuMap | `handle=0x26 token=38 bytes=0x4000` |
| 215.253078 | 2951 | IOConnectMapMemory64 | `token=38 bytes=16384 asked=0x0` |
| 215.292779 | 2952 | BoAlloc | `handle=0x27 bytes=0x600000` |
| 215.347668 | 2954 | BoMap | `handle=0x27 iova=0x70026000 bytes=0x600000` |
| 215.376310 | 2955 | BoCpuMap | `handle=0x27 token=39 bytes=0x600000` |
| 215.396055 | 2956 | IOConnectMapMemory64 | `token=39 bytes=6291456 asked=0x0` |
| 218.477473 | 2970 | BoAlloc ⏱**3.081 s 空档** | `handle=0x28 bytes=0x10000` |
| 218.517034 | 2972 | BoMap | `handle=0x28 iova=0x70626000 bytes=0x10000` |
| 218.536447 | 2973 | BoCpuMap | `handle=0x28 token=40 bytes=0x10000` |
| 219.458777 | 3007 | SetPriority | `fg=0 bg=3` |
| 219.486523 | 3008 | BoAlloc | `handle=0x29 bytes=0x400000` |
| 219.535403 | 3010 | BoMap | `handle=0x29 iova=0x70636000 bytes=0x400000` |
| 219.555364 | 3011 | BoAlloc | `handle=0x2a bytes=0x4000` |
| 219.594618 | 3013 | BoMap | `handle=0x2a iova=0x70a36000 bytes=0x4000` |
| 219.614511 | 3014 | BoCpuMap | `handle=0x2a token=42 bytes=0x4000` |
| 219.634209 | 3015 | IOConnectMapMemory64 | `token=42 bytes=16384 asked=0x0` |
| 219.653713 | 3016 | BoAlloc | `handle=0x2b bytes=0x10000` |
| 219.692882 | 3018 | BoMap | `handle=0x2b iova=0x70a3a000 bytes=0x10000` |
| 219.712045 | 3019 | BoCpuMap | `handle=0x2b token=43 bytes=0x10000` |
| 219.731776 | 3021 | IOConnectMapMemory64 | `token=43 bytes=65536 asked=0x0` |

### pid=224 · open#5 · 225.075126 `[C::3088]` → 228.764957 `[C::3178]`（life=3664.866 ms, calls=63）

`methods=[Unknown,Query,BoAlloc,BoMap,GetTimestamp,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 39 行（其中 31 条真实方法调用 + 8 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 225.169250 | 3092 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 225.188224 | 3093 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 225.206577 | 3094 | SetPriority | `fg=1 bg=3` |
| 225.225565 | 3095 | BoAlloc | `handle=0x2c bytes=0x8000` |
| 225.263333 | 3098 | BoMap | `handle=0x2c iova=0x70000000 bytes=0x8000` |
| 225.281914 | 3099 | BoCpuMap | `handle=0x2c token=44 bytes=0x8000` |
| 225.301126 | 3100 | IOConnectMapMemory64 | `token=44 bytes=32768 asked=0x0` |
| 225.378226 | 3101 | BoAlloc | `handle=0x2d bytes=0x20000` |
| 225.424263 | 3103 | BoMap | `handle=0x2d iova=0x70005000 bytes=0x20000` |
| 225.443667 | 3104 | BoCpuMap | `handle=0x2d token=45 bytes=0x20000` |
| 225.462676 | 3105 | IOConnectMapMemory64 | `token=45 bytes=131072 asked=0x0` |
| 225.500981 | 3106 | BoAlloc | `handle=0x2e bytes=0x4000` |
| 225.538755 | 3108 | BoMap | `handle=0x2e iova=0x70025000 bytes=0x4000` |
| 225.576471 | 3109 | BoCpuMap | `handle=0x2e token=46 bytes=0x4000` |
| 225.603685 | 3110 | IOConnectMapMemory64 | `token=46 bytes=16384 asked=0x0` |
| 225.633130 | 3111 | BoAlloc | `handle=0x2f bytes=0x600000` |
| 225.678632 | 3113 | BoMap | `handle=0x2f iova=0x70026000 bytes=0x600000` |
| 225.697972 | 3114 | BoCpuMap | `handle=0x2f token=47 bytes=0x600000` |
| 225.740294 | 3115 | IOConnectMapMemory64 | `token=47 bytes=6291456 asked=0x0` |
| 225.798553 | 3117 | BoAlloc | `handle=0x30 bytes=0x10000` |
| 225.838829 | 3119 | BoMap | `handle=0x30 iova=0x70626000 bytes=0x10000` |
| 226.049342 | 3128 | GetTimestamp | `ticks=0xd29c34ee` |
| 226.272818 | 3139 | BoCpuMap | `handle=0x30 token=48 bytes=0x10000` |
| 226.486746 | 3148 | IOConnectMapMemory64 | `token=48 bytes=65536 asked=0x0` |
| 226.708389 | 3151 | SetPriority | `fg=0 bg=3` |
| 226.737890 | 3152 | BoAlloc | `handle=0x32 bytes=0x400000` |
| 226.758485 | 3153 | BoAlloc | `handle=0x31 bytes=0x200000` |
| 226.808597 | 3156 | BoMap | `handle=0x32 iova=0x70836000 bytes=0x400000` |
| 226.827290 | 3158 | BoMap | `handle=0x31 iova=0x70636000 bytes=0x200000` |
| 226.854698 | 3159 | BoAlloc | `handle=0x33 bytes=0x4000` |
| 226.893554 | 3161 | BoMap | `handle=0x33 iova=0x70c36000 bytes=0x4000` |
| 226.933490 | 3162 | BoCpuMap | `handle=0x33 token=51 bytes=0x4000` |
| 226.952521 | 3163 | IOConnectMapMemory64 | `token=51 bytes=16384 asked=0x0` |
| 226.971467 | 3164 | BoAlloc | `handle=0x34 bytes=0x10000` |
| 227.024068 | 3166 | BoMap | `handle=0x34 iova=0x70c3a000 bytes=0x10000` |
| 227.042949 | 3167 | BoCpuMap | `handle=0x34 token=52 bytes=0x10000` |
| 227.073516 | 3168 | IOConnectMapMemory64 | `token=52 bytes=65536 asked=0x0` |
| 227.246851 | 3169 | BoCpuMap | `handle=0x31 token=49 bytes=0x200000` |
| 227.411036 | 3171 | IOConnectMapMemory64 | `token=49 bytes=2097152 asked=0x0` |

### pid=235 · open#5 · 236.008510 `[C::3245]` → 237.936288 `[C::3275]`（life=1905.011 ms, calls=27）

`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 15 行（其中 12 条真实方法调用 + 3 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 236.114541 | 3249 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 236.133904 | 3250 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 236.152621 | 3251 | SetPriority | `fg=1 bg=3` |
| 236.172030 | 3252 | BoAlloc | `handle=0x35 bytes=0x8000` |
| 236.210674 | 3254 | BoMap | `handle=0x35 iova=0x70000000 bytes=0x8000` |
| 236.230151 | 3255 | BoCpuMap | `handle=0x35 token=53 bytes=0x8000` |
| 236.249546 | 3256 | IOConnectMapMemory64 | `token=53 bytes=32768 asked=0x0` |
| 236.302373 | 3257 | BoAlloc | `handle=0x36 bytes=0x20000` |
| 236.343375 | 3259 | BoMap | `handle=0x36 iova=0x70005000 bytes=0x20000` |
| 236.369018 | 3260 | BoCpuMap | `handle=0x36 token=54 bytes=0x20000` |
| 236.388349 | 3261 | IOConnectMapMemory64 | `token=54 bytes=131072 asked=0x0` |
| 236.408560 | 3262 | BoAlloc | `handle=0x37 bytes=0x4000` |
| 236.459499 | 3264 | BoMap | `handle=0x37 iova=0x70025000 bytes=0x4000` |
| 236.480425 | 3265 | BoCpuMap | `handle=0x37 token=55 bytes=0x4000` |
| 236.510004 | 3266 | IOConnectMapMemory64 | `token=55 bytes=16384 asked=0x0` |

### pid=235 · open#6 · 238.527516 `[C::3280]` → 238.705645 `[C::3289]`（life=175.696 ms, calls=11）

`methods=[Unknown,Query,GetTimestamp,GetDeviceInfo,SetPriority]` · 表内 5 行（其中 5 条真实方法调用 + 0 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 238.620106 | 3284 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 238.636821 | 3285 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 238.652762 | 3286 | SetPriority | `fg=1 bg=3` |
| 238.671960 | 3287 | GetTimestamp | `ticks=0xdf1eb298` |
| 238.687693 | 3288 | GetTimestamp | `ticks=0xe247964a` |

### pid=235 · open#7 · 238.790504 `[C::3294]` → 239.463728 `[C::3324]`（life=715.569 ms, calls=27）

`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]` · 表内 15 行（其中 12 条真实方法调用 + 3 条 `IOConnectMapMemory64`）

| 时间 | 行 | 方法 | 参数 |
|---|---|---|---|
| 238.872939 | 3298 | Query | `abi=2 in=32 out=36 flags=0x2 max_bo=0x10000000` |
| 238.889557 | 3299 | GetDeviceInfo | `chip=0x6050002 gmem=1179648 va=0x70000000+0x8000000` |
| 238.905616 | 3300 | SetPriority | `fg=1 bg=3` |
| 238.922027 | 3301 | BoAlloc | `handle=0x38 bytes=0x8000` |
| 238.954866 | 3303 | BoMap | `handle=0x38 iova=0x70026000 bytes=0x8000` |
| 238.971353 | 3304 | BoCpuMap | `handle=0x38 token=56 bytes=0x8000` |
| 238.987831 | 3305 | IOConnectMapMemory64 | `token=56 bytes=32768 asked=0x0` |
| 239.018159 | 3306 | BoAlloc | `handle=0x39 bytes=0x20000` |
| 239.051487 | 3308 | BoMap | `handle=0x39 iova=0x7002b000 bytes=0x20000` |
| 239.067820 | 3309 | BoCpuMap | `handle=0x39 token=57 bytes=0x20000` |
| 239.084629 | 3310 | IOConnectMapMemory64 | `token=57 bytes=131072 asked=0x0` |
| 239.102168 | 3311 | BoAlloc | `handle=0x3a bytes=0x4000` |
| 239.135865 | 3313 | BoMap | `handle=0x3a iova=0x7004b000 bytes=0x4000` |
| 239.152256 | 3314 | BoCpuMap | `handle=0x3a token=58 bytes=0x4000` |
| 239.169066 | 3315 | IOConnectMapMemory64 | `token=58 bytes=16384 asked=0x0` |

---

## 附录 B：语料/源码索引速查

| 结论 | 语料锚点 | 源码锚点 |
|---|---|---|
| OPEN #5 定义与横幅 | `[C::1937]`(58) `[C::2224]`(126) `[C::2534]`(167) `[C::2759]`(198) `[C::2929]`(214) `[C::3088]`(224) `[C::3245]`(235) | `A650UserClient.cpp:86/93` |
| close 的 `calls=/methods=` | `[C::2153]` `[C::2475]` `[C::2701]` `[C::2872]` `[C::3027]` `[C::3178]` `[C::3275]` | `A650UserClient.cpp:265-277`（`noteClose`） |
| 最后一次调用 | 58:`[C::2129]` 126:`[C::2422]` 167:`[C::2666]` 198:`[C::2856]` 214:`[C::3019]` 224:`[C::3169]` 235:`[C::3265]` | `A650BoArena.cpp:180` / `A650UserClient.cpp:522` |
| 13.114 s 空档 | `[C::2268]` → `[C::2336]` | `A650BoArena.cpp:180-183`、`A650UserClient.cpp:384-386` |
| `BadArgument` 现场 | `[C::3865]`–`[C::3869]` | `A650UserClient.cpp:340/341/342`、`:213-226`、`:583-591` |
| ABI 一致性 | — | `NativeAdrenoABI.h:55-62/232` vs `A650Abi.h:77-84/261-262` |
| 沙箱拒绝（缓存目录） | `[C::1917]` `[C::2207]` `[C::2517]` `[C::2743]` `[C::2911]` `[C::3072]` `[C::3229]` | `SharedShaderCache.h:26/28`、`NativeAdrenoMetalPlugin.mm:712/738` |
| MACF 拒 open | `[C::2164]` `[C::2257]` | — |
| 打点/文本协议 | `[C::3337]`–（235 的文本流） | `NativeAdrenoUserTest.h:47-51/183-199`、`NativeAdrenoMetalPlugin.mm:589/591/592/619/738/741/743/744/747/838` |
| 设备建出/建不出 | `[C::2378/2387/2397]`（成功）、`[C::3328/3337]`（失败） | `NativeAdrenoMetalPlugin.mm:745-747/838` |
| 拒绝第二插件客户端 | `[C::2145]` | `A650Publish.cpp:151-152` |
| 进程销毁线索 | `[C::2479]` `[C::2482]` `175.947137` | `A650UserClient.cpp:280-291` |
