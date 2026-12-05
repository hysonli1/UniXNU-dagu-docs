# Submit 路径只读审计：`AGXDeviceUserClient::SubmitCore` / `kMethodSubmitManifest` ↔ Turnip darwin 后端

> **只读声明**：本审计只读源码与既有 `_work` 报告；未修改设备仓任何被跟踪文件，未 `git add/commit`，未运行 `build-all.sh`，未触碰 `out/`。
> 唯一写入是本报告。
>
> **标签约定**：`code_fact` = 我在本报告基线里读到的行；`inference` = 由这些行推出的因果，不作为事实；读不到或无法判定的写 **未确认**。全文不用“可能/应该”。

---

## 0. 审计基线与证据根（先钉住行号）

### 0.1 文件（短名 → 绝对路径）

| 短名 | 路径 |
|---|---|
| `UC` | `.../UniXNU-dagu/package/Gpu/service/A650UserClient.cpp` |
| `UH` | `.../UniXNU-dagu/package/Gpu/service/AGXDeviceUserClient.h` |
| `ABI` | `.../UniXNU-dagu/package/Gpu/service/A650Abi.h` |
| `PUB` | `.../UniXNU-dagu/package/Gpu/service/A650Publish.cpp` |
| `ARENA` | `.../UniXNU-dagu/package/Gpu/service/A650BoArena.cpp` |
| `ARENAH` | `.../UniXNU-dagu/package/Gpu/service/A650BoArena.h` |
| `STATE` | `.../UniXNU-dagu/package/Gpu/service/A650ServiceState.h` |
| `SUB` | `.../UniXNU-dagu/package/Gpu/submit/A650Submit.cpp` |
| `RING` | `.../UniXNU-dagu/package/Gpu/ring/A650Ring.cpp` |
| `TYPES` | `.../UniXNU-dagu/package/Gpu/include/GpuTypes.h` |
| `DIAG` | `.../UniXNU-dagu/package/Gpu/diag/A650Diag.cpp` |
| `TU` | `.../UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc` |
| `TCSH` / `TCSC` | `.../UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_cs.h` / `tu_cs.cc` |
| `QUEUE` | `.../UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_queue.cc` |
| `CMDBUF` | `.../UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_cmd_buffer.cc` |
| `VKQ` | `.../UniXNU/.cache/mesa-work/src/vulkan/runtime/vk_queue.h` |
| `REF` | `.../UniXNU/drivers/Adreno740/NativeAdrenoABI.h`（**Turnip 编译时真正用的 ABI 头**，见 0.3） |

### 0.2 基线（`code_fact`）

- 审计开始时的设备仓 HEAD = `817e908afc2e0ac7dde880a2986d97c355243d89`；**审计结束时 HEAD = `5fd3312`（并行任务把下面两处改动提交了）**。
- **审计期间工作树在变**：`A650Publish.cpp`（+25 行，给 `MakeUserClient` 加 open-type 白名单）与 `A650UserClient.cpp`（+8/−3，给 manifest 访问项加页数校验）是**并行任务在本审计进行中写入、并在 15:1x 被提交为 `5fd3312`**。两文件的 md5 与我 15:03:44 的快照**逐字节相同**（`d637e821…` / `07b1ae18…`）⇒ 本报告行号对当前 HEAD 仍然成立。
- 快照：`/tmp/submit-audit-snapshot/`（只读副本，报告所有行号以它为准）。关键 md5：
  - `A650UserClient.cpp` = `07b1ae18cb23f8884a6e0f293259209d`
  - `A650Publish.cpp` = `d637e8216825f799f0c9d7fcbb97d099`
  - `A650Abi.h` = `ccf08a7be190aafec24d9e987d548766`
  - `A650BoArena.cpp` = `e187f58fd2afce235152d4c64bd0d12a`
  - `A650Submit.cpp` = `582e61eecd6b5f16290cf65cf84f0e47`
  - `tu_knl_darwin.cc` = `ebe3f31f7584bd652e35b1a439fa2538`（mtime 12-03 07:05，本 session 内未被改）
  - `NativeAdrenoABI.h` = `ba6b2b50f02313167518c9bfd9edb764`
- 语料：本 session 内 `/tmp/salvage_all`、`/tmp/o5` 已不存在，**真机日志原文无法复核**；凡引用语料的地方都转发 `_work/reports/open5-rootcause.md` 的带行号结论，并标“二手语料”（见 §5.1）。

### 0.3 Turnip 用的到底是哪份 ABI 头（`code_fact`）

`.../UniXNU/.cache/mesa-tu-ios-configure.log:353`：`tu-darwin-abi-dir : /Users/.../UniXNU/drivers/Adreno740`。
`TU:26` `#include "NativeAdrenoABI.h"`，该树内无同名文件（`grep -rln NativeAdrenoMethodSubmit` 只命中 `tu_knl_darwin.cc`），因此 Turnip 编译到的就是 `REF`。
同文件 `:330` `b_ndebug : true`（release）⇒ Turnip 里所有 `assert` 被编译掉，包括 `TU:1194` 的 handle 断言。

---

## 1. 结论摘要（每条一句话 + 证据）

| # | 结论 | 证据 |
|---|---|---|
| 1 | **Turnip 现在只会调方法 5（Submit）**；方法 19 的切换条件是“内核 `Query.flags` 置 bit3(8) **且** 该次提交带 manifest”，我们只宣告了 bit1(2)，所以 manifest 分支在真机上不可达。 | `TU:2169-2171`；`TU:2172-2176`；`TU:2220-2221`；`PUB:546`；`ABI:67-74` |
| 2 | `iova` 是 **BO 基址 + 字节偏移**（不是 BO 基址、不是页号）；`bytes` 是 **字节数且为 4 的倍数**（不是页数）。 | `TU:1615-1617`；`TCSH:53-60`；`TCSC:421-425`；`ABI:105-109`；`SUB:183-192` |
| 3 | **`SubmitCore` 的 IB 区间判断与 Turnip 的发送方式匹配**（Turnip 自己的不变量更紧：offset<`bo->size`≤内核 `bo_bytes`），不存在“合法请求被区间判断误拒”的路径。 | `UC:389-399`；`TU:1615-1617`；`ARENA:52,95`；`ARENAH` Entry.iova 初值 0 |
| 4 | 真正的问题不在“区间判断”，而在**错误码映射**：除 `Result::Argument` 外一切失败都被映射成 `kIOReturnTimeout`，而 Turnip 只对 `kIOReturnBusy` 重试、其余一律 `vk_device_set_lost("submit failed")`；内核侧根本没有 Busy 这个返回。 | `UC:404`；`TYPES:19-34`；`TU:2227-2228`；`SUB:212-215`；`RING:78` |
| 5 | `SubmitCore` 是**同步**的（`SubmitIbs` 内部先等 ring 消费、再等 fence），与 Turnip“拿 fence 异步等待”的语义不同；单次 Submit 最坏阻塞约 200 ms，且首个 Submit 一旦等不到就变成 device lost。 | `SUB:212-215`；`RING:40-47`；`SUB:94-97`；`CP kPollCount/kPollDelayUs` = 1000×100 µs（`A650Pm4.h:29-30`） |
| 6 | `SubmitReply.fence` **被 Turnip 当作后续 `WaitFence` 的参数**（存进 sync 的 `fence`，`WaitFence.fence` 直接取它）；我们回的是软件序号 `gFenceSeq`（非 CP 时间戳），语义可用但**不是 ABI 注释里的“CP timestamp”**。 | `UC:401-405`；`TU:2223-2225`；`TU:2327-2332`；`TU:486-487`；`ABI:118-120`；`REF:103-105` |
| 7 | `SubmitManifest` 的 `access_count`/`offset_pages` 校验与 Turnip 的构造一致，但**`pages_and_flags` 的位布局根本不是“没有证据”**（`REF:179-181,186,191`），且 manifest 分支**不校验** `manifest_flags` 已知位、`manifest_seq`，也**没有 legacy 60×16 B 布局的拒绝分支**——一旦只宣告 bit3 不宣告 bit4，就会错位解析。 | `UC:531-549`；`ABI:179-206`；`REF:172-200`；`TU:2185-2213` |
| 8 | 今天**没有任何 Turnip 实际会调的方法**让我们返回 `Unsupported`（`BoImport`/`GetSurfaceGen` 被 flags 挡住，`CreateQueue/CloseQueue` Turnip 从不调用）；`0x7102`（前端帧诊断）是唯一会被 `Unsupported` 拒掉的真实方法调用，但它只是诊断、非致命。 | §2.5 表；`TU:1249-1250,1475-1476,2220-2221,393-395`；`UC:676-681` |
| 9 | “从不 Submit”的**第一根因在客户端存活期**：首次 Submit 只从“应用提交命令缓冲”那条链产生（设备创建阶段没有任何 Submit 调用点），而二手语料里从最后一次方法调用到 close 只有 1.456–8.466 s。 | `CMDBUF:5205-5217`；`QUEUE:478-492,569-581`；`TU:2300-2301,2221`；`SUB:187`（成功 Submit 必经的日志行）；二手语料 §1.1/§1.2 |
| 10 | 一旦 Submit 真的到达，第二/第三根因分别是“同步提交 + 超时→device lost”和“宣告 OwnedCoherent 但提交前只 `dsb sy`、无 cache clean”。 | §2.6 R2/R3；`PUB:546`；`TU:1324-1326`；`ARENA:404`；`SUB:204-211` |

---

## 2. 逐条审计结果

### Q1. Turnip 的提交路径实际调用哪个方法？在什么条件下切换？

**答：调用方法 5（`NativeAdrenoMethodSubmit`）。方法 19 在两种条件同时成立时才走，当前两者都不成立。**

`code_fact`：

1. 选择点在 `TU:2169-2171`：
   ```c
   const bool use_manifest =
      (dw.params.flags & NativeAdrenoParamsSubmitManifest) != 0 &&
      submit && submit->has_manifest;
   ```
2. 实际调用在 `TU:2219-2221`：`use_manifest ? dw_call(NativeAdrenoMethodSubmitManifest, &mreq, sizeof(mreq), …) : dw_call(NativeAdrenoMethodSubmit, &mreq.base, sizeof(mreq.base), …)`。
3. `mreq` 在 `TU:2172` 零初始化；`TU:2173-2176` 填 `buffer_count`、`queue=0`、`buffers[]`。**Submit 记录只填这 5 个字段里的 3 个**：`reserved`、`wait_fence`、`wait_timeout_ns` 恒为 0（零初始化）。
4. `dw.params.flags` 来自我们 `Query` 的回复：`PUB:546` `gInfo.params.flags = abi::kParamsOwnedCoherent;`（=2）。全仓 `kParamsSubmitManifest` 只出现在定义处 `ABI:71`（以及 `ABI:72` 的 seed 位），**没有任何赋值点**。
5. `submit->has_manifest` 由前端经 `tu_submit_set_manifest` 写入（`QUEUE:569-576` → `TU:1523-1538`），字段本身是 `VKQ:333` 的 `bool darwin_has_manifest`。前端“何时置真”的代码不在本 checkout → **未确认**（见 §5.2）。
6. 所以：**真机上 Turnip 走的就是 `UC:519-526` 的 `kMethodSubmit`**；`UC:527-557` 的 manifest 分支在本镜像上是死代码。

**切换条件（`code_fact`，供以后启用时对照）**：

- 需要内核 `Query.flags` 置 bit3（8）（`ABI:71`；Turnip 读 `TU:2170`、`TU:1466-1468`）。
- 若同时置 bit4（16，seed）：24 B `SubmitAccess` 布局 + `cpu_tag` + 方法 20（`TU:2184-2197`）。
- 若只置 bit3：Turnip 打包 **60 × 16 B `SubmitAccessLegacy`**（`TU:2198-2213`）。我们内核只按 24 B 步长解析 40 条（`ABI:189-206`），这一组合会**错位读**（见 §2.4）。
- 另：`tu_darwin_supports_submit_manifest()`（`TU:1464-1468`）把这个 bit 暴露给前端；前端是否用它决定 `darwin_has_manifest` → 未确认。

### Q2. IB 列表语义：`iova` 是基址还是基址+offset？`bytes` 是字节还是页？

**答：`iova` = BO 基址 + **字节**偏移；`bytes` = 字节数（4 的倍数，不是页）。**

`code_fact`：

1. 组包点 `TU:1611-1618`（`darwin_submit_add_entries`）：
   ```c
   cmds[i] = (NativeAdrenoAbiSubmitBuffer) {
      .handle = entries[i].bo->darwin_handle,
      .iova   = entries[i].bo->iova + entries[i].offset,
      .bytes  = entries[i].size,
   };
   ```
   - `.handle` 是 **BoAlloc/BoImport 返回给客户端的那个 handle**（`TU:1615`）。
   - `.iova` 明确是 **`bo->iova + offset`**（`TU:1616`）⇒ 是该 BO 内的子区间起点，不是 BO 基址。
2. `offset`/`size` 的单位由 `tu_cs_entry` 定义：`TCSH:53-60` 是 `{const struct tu_bo *bo; uint32_t size; uint32_t offset;}`；生成处在 `TCSC:421-425`：
   ```c
   .size   = tu_cs_get_size(cs) * sizeof(uint32_t),
   .offset = tu_cs_get_offset(cs) * sizeof(uint32_t),
   ```
   ⇒ **dword 数 × 4 = 字节**。`TCSC` 同函数上方的 `tu_cs_emit_ib`（`TCSC:381-390`）也用 `entry->bo->iova + entry->offset` 和 `entry->size / sizeof(uint32_t)` 喂 CP，单位自洽。
3. ABI 侧同义：`ABI:105-109` 注释 “4 字节整数倍；dword 数 = bytes / 4”；内核把 `bytes/4` 写进 `CP_INDIRECT_BUFFER`（`SUB:183-192`，第 192 行是 `bytes[i]/4`）。
4. 内核记录的 BO 长度是**对齐放大后**的：`ARENA:52` `AlignUp(size, kAllocAlign=0x4000)`，`ARENA:95` `e.bytes = bytes`。而 Turnip 的 `bo->size` 是“请求大小”（`TU:1198-1200`，`TU:1097` 的 `alloc_size` 只用于内核分配与缓存）。⇒ `ARENA` 的 `bo_bytes ≥ Turnip 的 bo->size`，区间判断因此**偏松而不是偏紧**。
5. `TU:1194` 的 `assert(bo && bo->gem_handle == 0)` 在 release 下不存在（`b_ndebug=true`），所以这里没有额外拦截。

**推论（`inference`）**：`UC:382-388` 注释里引用的 `tu_knl_darwin.cc:1612-1617` 与当前文件一致（当前为 `1615-1617`，因上方注释增行）；结论（“基址+偏移、非严格相等”）成立。

### Q3. `SubmitCore` 的校验是否与 Turnip 的发送方式匹配？

总判定（`code_fact` + `inference`）：**参数与区间校验匹配；错误码/同步语义不匹配。** 逐项：

#### 3.1 `buffer_count`

- 我们：`UC:366` `if (!in->buffer_count || in->buffer_count > abi::kMaxBuffers || in->reserved) return BadArgument;`，`kMaxBuffers`=128（`ABI:24`）。
- Turnip：`TU:2173` `mreq.base.buffer_count = count;`；`count` 由 `TU:2277-2278` 以 `NativeAdrenoAbiMaxBuffers`(128) 为上限切块（`MIN2(total-at, 128)`），且只在 `total>0` 时进入（`TU:2267-2269`），故 `count ∈ [1,128]`。
- 判定：**匹配**，不误拒。

#### 3.2 `reserved`

- 我们：`UC:366` 要求 `reserved==0`。
- Turnip：`mreq` 零初始化（`TU:2172`）且只写 `buffer_count/queue/buffers`（`TU:2173-2176`）⇒ `reserved==0`。
- 判定：**匹配**，不误拒（且这是正确的严格性）。

#### 3.3 `queue`

- 我们：`UC:368-372` 只有 `in->queue != 0` 时才查 `gQueues[8]`，未知则 `BadArgument`。
- Turnip：**恒发 0**（`TU:2174` `mreq.base.queue = 0;`）。`darwin_submitqueue_new`（`TU:519-527`）只写 `queue->msm_queue_id = 0`，**从不调用方法 11/12**（全树 `NativeAdrenoMethodCreateQueue` 零命中）。
- 判定：当前**匹配**（分支不可达）。两点隐患：
  - `gQueues` 是**跨客户端全局**数组（`UC:284`，`STATE:45`），队列 id 对所有连接可见 ⇒ 客户端 A 的 id 能被客户端 B 通过校验（**误放**，低危）。
  - 语义上“0 = open() 时创建的队列”（`ABI:113`）我们从未创建过任何队列，`SubmitIbs` 也不带队列参数（`SUB:165-166`）⇒ 队列只是记账，别处无对应物。

#### 3.4 IB 区间包含（重点）

- 我们（`UC:389-399`）：
  ```c
  Lookup(handle, &mapped, &bo_bytes)            // 391
  start = iova; len = bytes;                   // 393-394
  if (!len || (len & 3))      -> BadArgument;  // 395
  if (start < mapped || start - mapped > bo_bytes) -> BadArgument;   // 396
  if (len > bo_bytes - (start - mapped))           -> BadArgument;   // 397
  ```
- `Lookup` 返回的是该 BO 的 `e.iova`（`ARENA:542-552`），`e.iova` 在 `BoMap` 时被写成客户端给的 iova（`ARENA:423`），未映射时保持 0（`ARENA:93`，`ARENAH` Entry 注释“0 = 未映射”）。
- Turnip 侧：`bo->iova` 是它在 `BoMap` 里传的同一个值（`TU:1176-1187`，`iova` 由它自己的 VA 分配器给出），IB 起点再减/加 `offset`（`TU:1616`），且 `offset + size ≤ bo->size` 由 `TCSC:381-390` 与 `tu_cs` 的断言/不变量保证；`bo->size ≤` 内核 `bo_bytes`（见 Q2 第 4 条）。
- 边界分析（`code_fact`）：
  - `start == mapped + bo_bytes`（正好落在尾部）会通过第 396 行，但第 397 行为 `len > 0` ⇒ 必拒；无洞。
  - `start < mapped` 拒绝向下越界；`start-mapped` 已被第 396 行夹在 `[0, bo_bytes]`，第 397 行的减法不会下溢。
  - 因此接受集是 `[mapped, mapped+bo_bytes)` 内的合法子区间，**与 Turnip 的发送集合一致**。
- 判定：**匹配，不误拒**。缺的两个检查见 §3 表格（未映射 BO、地址对齐）。

#### 3.5 `wait_fence` / `wait_timeout_ns` 的单位与量级

- ABI：`ABI:114-115` “0 或本客户端更早的 fence；仅在 wait_fence 非零时使用”；`ABI:121-124` WaitFence “timeout_ns，0 = 只轮询一次”。
- 我们：`UC:375-378` `WaitFenceTimeout((UINT32)in->wait_fence, in->wait_timeout_ns)`；实现 `SUB:106-117`：`timeout_ns==0` → 只查一次内存（`SUB:109-111`）；非 0 → 以 `absolutetime_to_nanoseconds` 为时钟的**纳秒**截止时间，上限钳到 10 s（`SUB:116-117`），每 `kPollDelayUs=100 µs` 轮询（`A650Pm4.h:29-30`）。
- Turnip 的实际量级（`code_fact`）：
  - **Submit 的 `wait_fence` 恒为 0**（零初始化，`TU:2172`）⇒ `SubmitCore` 的这段在真机上是**死代码**。
  - Turnip 的等待走方法 6：`TU:486-487` 发 `NativeAdrenoAbiWaitFence{.fence, .timeout_ns = slice}`；`slice` 的取值在 `TU:457-463`：默认 100 ms（`100000000`），`abs_timeout_ns==0` → `slice=0`，否则 `MIN2(剩余, 100 ms)`。⇒ **单位是 ns，量级 ≤ 1e8**，与我们一致；`slice==0` 的“只轮询一次”语义也与 `SUB:109-111` 一致。
  - 因此 **不存在单位/量级失配**；我们 10 s 的钳制对 Turnip 永不触发。
- 隐患（`inference`，当前不可达）：
  - `wait_fence` 被**截断成 u32**（`UC:376`）。若有人传 `0x1_0000_0000`，会变成 0 ⇒ `SUB:110` 的 `mp[0] >= 0` 恒真 ⇒ 等待被“已满足”地放行（**误放**）。
  - 若未来客户端按 ABI 语义传 `UINT64_MAX`（无限等），我们钳到 10 s 后返回 `Timeout` ⇒ **误拒**（合法请求被当超时）。

#### 3.6 `SubmitReply.fence` 的期望 / 是否被用作 WaitFence 的参数

- 我们：`UC:401-405` `seq = ++gFenceSeq; … SubmitIbs(..., seq, &done); out->fence = done;`。`gFenceSeq` 是全局 u32（`STATE:39`）；`SubmitIbs` 只在成功时写 `*fence_out=seq`（`SUB:214`），且在此之前**已经** `WaitFence(seq)` 成功（`SUB:215`）。
- Turnip：`TU:2223-2225` `*fence = (uint32_t)reply.fence;` → `TU:2308/2320` → 作为 sync 的 fence（`TU:2330-2332`：`s->fence = fence; state = fence ? DARWIN_SYNC_FENCE : DARWIN_SYNC_SIGNALED`）→ 之后的等待 `TU:486-487` 把**同一个值**当 `NativeAdrenoAbiWaitFence.fence` 发回来（`darwin_queue_wait_fence` `TU:512-517`；`dw_wait_fence_raw` `TU:452`）。**是，被用作 WaitFence 的参数。**
- 匹配性（`code_fact`）：
  - 非零：我们从 `seq=1` 起单调递增（`UC:401`），成功回复恒非零；`TU:2331` 的“0 = 已信号”分支不会被正常路径触发。
  - 语义差异：`ABI:119`/`REF:105` 写的是“nonzero CP timestamp value”，我们给的是**软件提交序号**，不是 `CP_ALWAYS_ON_COUNTER`。Turnip 把它当不透明值用（只比较/传回），所以当前**不用改也能工作**；但这意味着 `GetTimestamp` 与 fence 不同源，任何“fence≈时间戳”的假设都不成立。
  - 单调性对 `>=` 比较（`SUB:110/128`）是安全的：单 ring FIFO + 全局序号，后提交的序号一定大于先提交的。
  - 极端：`gFenceSeq` 回绕到 0 时 `out->fence=0` ⇒ Turnip 把该 sync 当“已信号”（`TU:2331`）。4G 次提交后才发生，标注为边界风险。

#### 3.7 参数校验以外的匹配性问题（本次审计的主要发现）

1. **错误码映射（致命）**：`UC:404` `return r == Result::Argument ? kIOReturnBadArgument : kIOReturnTimeout;`。
   - `Result` 没有 Busy（`TYPES:19-34`），`RingSubmit` 失败只有 `Argument`/`Timeout`（`RING:25-28,78`），`SubmitIbs` 的 `WaitFence` 失败是 `Timeout`（`SUB:88-104,215`）。
   - Turnip：`TU:2227-2228` **只有 `kIOReturnBusy` 会重试**（`TU:2229-2239` 等 ring 空间），其他任何非 `KERN_SUCCESS` 都 `vk_device_set_lost(&dev->vk, "submit failed: 0x%x", kr)`。device lost 之后该设备的后续提交全部失败。
   - 后果：**第一次 Submit 若因 ring 未被消费 / fence 未落地而超时，客户端看到的是“设备丢失”，不是“稍后重试”**。内核侧也永远不会回 Busy（`grep Result::Busy` 零命中）。
   - 这是“合法请求被拒”里最重的一条：它把**瞬态**失败升级成**永久**失败。
2. **同步提交**（PLAN 里的 GAP-03）：`SubmitIbs` 在返回前完成两次各最多 100 ms 的轮询（`RING:40-47`，`SUB:94-103`），`SubmitCore` 在此期间一直占着 IOKit 调用；Turnip 期望 Submit 只返回 fence、等待另走方法 6。功能上可用（Turnip 后续 WaitFence 会立即成功），但**首个提交的时延预算只有 100 ms/阶段**，且失败即 device lost（同上）。
3. **并发**：`IOUserClient::externalMethod` 在同一连接上可并发进入（PLAN F3），而 `gFenceSeq` 是普通 `++`（`UC:401`）、`RingSubmit` 的 `wptr_` 无锁（`RING:23-33`）。两条并发 Submit 会拿到相同/交错的 seq 或写坏 ring → 超时 → device lost。Turnip 的 `tu_queue_submit` 持 `submit_mutex`（`QUEUE:579` 附近，读锁语义见 `QUEUE:583-585`），单设备下单队列是串行的，所以这是“未来多设备/多线程”隐患，不是当前根因。
4. **`SubmitCore` 不看 `args`**（`UC:365` `(void)args;`），记录完全来自调用方缓冲；`DAGU_ABI_IN/OUT` 已保证长度精确（`UC:268-280`），因此不存在“记录越界读”。这一项**没问题**。

### Q4. `SubmitManifest` 分支对 `access_count`、`offset_pages` 的校验是否与 Turnip 的构造一致？`pages_and_flags` 的真实位布局？

**结论：`access_count`/`offset_pages` 一致；`pages_and_flags` 的布局是有定义的（不是“没有证据”），新加的页数校验（`UC:546-548`，审计期间写入）也与 Turnip 的构造相容。但 manifest 分支整体仍是一个“只宣告 bit3 就会错位”的陷阱，且缺若干契约校验。**

`code_fact`：

1. 布局（谁定义）：`REF:181` `NativeAdrenoAccessPageCountMask = 0x3fffffffu`；`REF:179-180` `READ=bit30`、`WRITE=bit31`；`REF:186`/`REF:191` 字段注释 “bits [29:0] page_count (>0), bit 30 READ, bit 31 WRITE”。我方同义定义在 `ABI:185-187`、结构在 `ABI:189-199`。
   ⇒ **bit[29:0] 是页数，bit30 READ，bit31 WRITE**。`UC:539-544` 的旧注释（“bit1 起还是 bit2 起没有证据”）已被并行任务改成正确描述；这印证了“布局本来就有定义”。
2. Turnip 的构造（`code_fact`）：
   - `off_p = e->offset >> 12`（`TU:1550`）；
   - `end_p = (offset+size+4095)>>12`，并 `clamp` 到 `bo_pages = bo->size>>12`（`TU:1551-1554`）；
   - `cnt_p = end_p>off_p ? end_p-off_p : 0`，非法则打 reason 并跳过（`TU:1555-1560`）；
   - `acc_bits` 由 READ/WRITE 位映射（`TU:1561-1565`）；
   - 落盘 `dst.offset_pages=(u32)off_p; dst.pages_and_flags=(u32)cnt_p|acc_bits;`（`TU:1597-1601`）；
   - 同 handle 的条目会**合并**并取 min/max（`TU:1569-1590`）；
   - 最多 40 条（`TU:1591-1596`，`REF:36`）。
3. 我们的校验（`UC:527-549`）：
   - 精确长度 4080（`UC:531` 宏→`UC:268-274`；`ABI:285` `sizeof(SubmitManifest)==4080`；Turnip 发 `sizeof(mreq)`，`TU:2220`）⇒ 长度匹配。
   - `access_count > 40` → `BadArgument`（`UC:533`）。Turnip 的 `access_count = MIN2(submit->access_count, 40)`（`TU:2191`）⇒ 不会触发。
   - 每条：`Lookup(handle)`（`UC:537`）；`offset_bytes = offset_pages*4096`；`offset_bytes >= bo_bytes` → 拒（`UC:547`）；`pages∈[1,mask]` 时 `pages*4096 > bo_bytes - offset_bytes` → 拒（`UC:548`）。
   - 与 Turnip 构造的相容性（`inference`）：`offset_pages < bo_pages = floor(bo->size/4096)`，`cnt_p ≤ bo_pages - off_p`，且内核 `bo_bytes = round_up(bo->size,16 KiB) ≥ bo->size` ⇒ `offset_bytes < bo_bytes`、`pages*4096 ≤ bo_bytes - offset_bytes` 恒成立 ⇒ **合法 manifest 不会被新校验误拒**。
4. 不一致/缺口（`code_fact`）：
   - **legacy 布局陷阱**：只宣告 bit3 时 Turnip 发 60×16 B（`TU:2198-2212`），总长仍是 4080（`REF:250-252` 的 parity 断言），我们按 40×24 B 解析（`ABI:194-199`）⇒ handle/offset/pages 全部错位。当前不可达（我们不宣告 bit3），但一旦启用就是 ABI bug。
   - **不校验 `manifest_flags`**：未知位应拒绝（`REF:11-12` “Unknown versions, methods and flags are refused rather than ignored”；`ABI:182` `KnownMask=0x0000ff07`）。我们完全不读它（`UC:527-557` 只在成功日志里打印）。
   - **不校验 bit0 HasManifest / bit2 HasCpuTags / reason 位**：`TU:2187-2190`、`TU:2200-2202` 会置这些位。
   - **不校验 `manifest_seq`**（`ABI:204`；`TU:2192/2204`）单调性。
   - **不校验页数 > 0 与 READ/WRITE 位是否在 mask 内**之外的东西：`pages==0` 被放过（`UC:548` 的 `pages &&` 短路）；`pages_and_flags` 的 bit30/31 与我们无关（清单不参与任何内存操作）。
   - **清单本身没被使用**：`SubmitCore` 只拿 `&in->base`（`UC:550`），访问清单不产生任何 cache 维护/映射动作 ⇒ 即使校验通过，“manifest”对硬件没有效果。
   - `DAGU_ABI_IN(kMaxManifestBytes, …)`（`UC:531`）的第一个实参 **`kMaxManifestBytes` 未定义**；宏不用它（`UC:268-274`），所以能编译。意图里的 64 KiB 上限（`ABI:263`）没有被任何代码使用。

### Q5. 是否存在“Turnip 会调用、而我们返回 Unsupported/BadArgument”的方法？

**结论：今天没有任何 Turnip 实际会调的方法返回 `Unsupported`；`BadArgument` 只从数据相关路径来（例如区间/长度/句柄不合法），且 Turnip 的正常数据不会触发。** 逐方法对照（`code_fact`）：

| 方法 | 我们 | Turnip 调用点 | 当前可达？ |
|---|---|---|---|
| 1 Query | ✅ `UC:447-455` | `TU:285` | 是 |
| 15 GetDeviceInfo | ✅ `UC:456-465` | `TU:289` | 是 |
| 17 SetPriority | ✅ `UC:661-668` | `TU:313`、`TU:357-358` | 是 |
| 18 Note | ✅ `UC:669-675` | `TU:378` | 是（前端调用 `tu_darwin_note` 时） |
| 2 BoAlloc | ✅ `UC:466-476` | `TU:1161` | 是 |
| 3 BoMap | ✅ `UC:478-514` | `TU:1184`、`TU:1268` | 是 |
| 4 BoFree | ✅ `UC:515-518` | `TU:751`、`TU:1063` | 是 |
| 13 BoCpuMap | ✅ `UC:636-651` | `TU:1313` | 是 |
| 14 BoCpuUnmap | ✅ `UC:652-660`（仅日志） | `TU:745`、`TU:1329` | 是 |
| 9/10 Set/GetMetadata | ✅ `UC:584-611` | `TU:1354`、`TU:1364` | 是 |
| 5 Submit | ✅ `UC:519-526` | `TU:2221` | 是（但从语料看 0 次） |
| 6 WaitFence | ✅ `UC:558-564` | `TU:487` | 是（sync 等待时） |
| 8 GetStatus | ✅ `UC:574-583` | `TU:2382`、`TU:2450`、`TU:2479` | 是（无状态页时必经 `TU:2479`） |
| 7 GetTimestamp | ✅ `UC:565-573` | `TU:2435`、`TU:2663-2666` | 是 |
| 11/12 Create/CloseQueue | ✅ `UC:612-635` | **无调用点**（`TU:519-527` 只写 `msm_queue_id=0`） | 否 |
| 16 BoImport | ❌ `UC:676-681`（Unsupported） | `TU:1261`，但被 `TU:1249-1250` 的 `params.flags & HostImport` 挡住 | 否（我们不宣告 bit0，`PUB:546`） |
| 19 SubmitManifest | ✅ `UC:527-557` | `TU:2220`，但被 `TU:2169-2171` 挡住 | 否（我们不宣告 bit3） |
| 20 GetSurfaceGen | ❌ `UC:676-681` | `TU:1482`，被 `TU:1475-1476` 挡住 | 否（不宣告 bit4） |
| 0x7102（前端帧诊断） | ❌ 走 `default` `UC:678-681` → Unsupported | `TU:390-396` `dw_call(0x7102, …, 120 B, NULL, 0)` | **是**（前端调用 `tu_darwin_frame_diagnostic` 时）。Turnip 只看 `==KERN_SUCCESS`，返回 false 非致命 |
| 21（状态页） | 非方法：`IOConnectMapMemory64(kStatusPageType)`（`ABI:236-244`），我们未实现 | `TU:318-334`，被 `params.flags & StatusPage` 挡住 | 否（不宣告 bit5） |

`inference`：Turnip 唯一的“功能性缺口”是 `BoImport`（VK_EXT_external_memory_host / IOSurface 导入）与 `GetSurfaceGen`，都因能力位未宣告而不会被调用，因此**不会造成方法级误拒**；它们影响的是“能不能用 IOSurface 路径”，与当前“零 Submit”无直接因果（见 §5.4）。

### Q6. 最可能的 3 个“从不 Submit”的根因

> 排序依据：`code_fact` 的直接性 × 与内核/驱动代码的相关度。每条的“判据”都是下一轮真机日志里**出现/缺失哪一行**就能判定的。

#### R1（第一根因）客户端没活到第一次 `vkQueueSubmit`：设备建出后，从最后一次方法调用到 close 只有 1.456–8.466 s

- **为什么“没走到”而不是“被我们拒了”**（`code_fact`）：
  1. 设备创建阶段**没有任何 Submit 调用点**：首个 primary command buffer 的 `vkBeginCommandBuffer` 才把 `tu_init_hw` 写进命令流（`CMDBUF:5205-5217`）；提交只在 `vkQueueSubmit` → `QUEUE:478-492` 建 submit、`QUEUE:569-581` → `TU:2300-2301` → `TU:2221` 这条链上。
  2. Turnip 后端没有 `CreateQueue` 调用（`TU:519-527`），所以“方法集里没有 CreateQueue”不是判据；**Submit 的成功日志行**才是：`SUB:187-188` 对每个 IB 无条件打印 `ib[%u] iova=0x%llx bytes=%u dwords=%u`，成功后 `SUB:94-97` 还会打 `fence %u seen after %u polls`；失败则 `UC:317-318` 打 `exit  Submit depth=%u pid=%d -> 0x%x %s`（`DIAG:51-64` 给出 `Timeout/BadArgument` 等名字），外层还会打 `externalMethod 0 (Unknown) -> 0x…` 与原始字（`UC:729-735`）。
  3. 二手语料（`_work/reports/open5-rootcause.md` §1.1/§1.2，行号为其 fl03 `seg-000`）：
     - 7 个走到 `OPEN #5` 的进程（58/126/167/198/214/224/235），`methods=[Unknown,Query,BoAlloc,BoMap,BoCpuMap,GetDeviceInfo,SetPriority]`，**无 Submit、无 CreateQueue**；
     - `calls=` 算术在 6/7 个进程上精确闭合（`calls=1+2×有日志调用数`），说明 close 前 1.5–8.5 s 的静默里**没有漏记的调用**；
     - 全窗口 `GPU::run … exit Submit` 计数 = 0；
     - 设备确实建出（`0x6814`/`0x6802`/`0x6803`），随后 `Process[N] crashed: backboardd. Too many corpses`。
  - **判据**：下一轮日志 grep 三样：`ib\[0\] iova=`、`exit  Submit`、`SELECTOR 0 .* inner=5`。**三者全缺** ⇒ 客户端没走到提交（R1 成立，问题在存活期/前端）；**`ib[0]` 出现** ⇒ Submit 到底了，转 R2/R3；**`exit  Submit` 出现但无 `ib[0]`** ⇒ 在我们的校验层被拒（转 §3 表格）。
  - 与“type=0x1 BoAlloc(in=0)”的关系（`code_fact`）：`type=0x1` 不是 Turnip（Turnip 默认 `IOAcceleratorES` + `0x4147`，`TU:259-266`、`TU:272`）；且当前工作树已在 open 处拒绝非 `0x4147`（`PUB:154-160`），该连接连 BoAlloc 都到不了。二手语料亦确认那条 `BadArgument` 属于 250.83 s 的独立连接（open5 报告 §2.1），与本轮 7 个设备创建窗口无关。⇒ **type=1 不是“从不 Submit”的原因**。
  - 未确认：backboardd 为什么死（无 `.ips`、无 `crashed:` 行）。见 §5.3。

#### R2（第二根因，Submit 一旦到达就会立刻命中）同步提交 + 超时→device lost，第一次未命中就永久停摆

- **代码证据**（`code_fact`）：
  - `UC:403-404`：`SubmitIbs` 的任何非 `Argument` 失败 → `kIOReturnTimeout`。
  - `SUB:212-215`：`RingSubmit` 非 Ok 直接返回；`fence_out` 写了也白写；`WaitFence(seq)` 再等一次。
  - `RING:40-47,78`：`mp[0] == want` 精确相等才算消费，否则轮询 1000×100 µs 后返回 `Result::Timeout`。
  - `TYPES:19-34`：Result 里没有 Busy ⇒ 我们永远回不出 `kIOReturnBusy`。
  - `TU:2227-2228`：非 `KERN_SUCCESS` 且非 `kIOReturnBusy` ⇒ `vk_device_set_lost("submit failed: 0x…")`；此后该 VkDevice 的所有命令都失败，**不会再有一次成功的 Submit**。
- **`inference`**：即使客户端活到了提交，只要 CP 第一次没在 100 ms 内消费 ring（或 fence 没落地），结果就是“设备丢失”，与“从未成功 Submit”的表现完全一致；这解释了为什么“出现过提交尝试的窗口”里也见不到成功。
- **判据**：日志出现 `ring submit %u dwords: not consumed(…)`（`RING:60-70`，含 `cp_fault/cb0_fsr` 等现场）或 `fence %u not written`（`SUB:101-103`），随后 `exit  Submit … -> Timeout`（`DIAG:62`）；再往后同 pid 若出现 `submit failed: 0x…`（Turnip 侧文本）即闭合。若出现 `ring submit … consumed` 但紧跟 `fence … not written` ⇒ 转 R3。

#### R3（第三根因）CP 消费了 ring 但 fence 不落地：宣告 OwnedCoherent，却只在提交前 `dsb sy`，没有 cache clean

- **代码证据**（`code_fact`）：
  - `PUB:546` 宣告 `kParamsOwnedCoherent`（bit1=2）。
  - Turnip 因此**用 Copyback 建立用户映射**：`TU:1324-1326` `((dw.params.flags & NativeAdrenoParamsOwnedCoherent) ? kIOMapCopybackCache : kIOMapWriteCombineCache)`；同处注释（`TU:1322-1323`）明说“GPU 写回共享、CPU 视图也是写回”。
  - 我们的 GPU 侧映射**不区分 writeback**：`ARENA:404` `(void)writeback;`；内核 CPU 视图用 `kIOMapInhibitCache`（`ARENA:86`、`ARENA:244`）。
  - 提交前只有 `dsb sy`（`SUB:204-211`），**没有 `dc civac`/clean**；`PLAN §4` 的 GAP-10 也是这么记的。
- **`inference`**：Turnip 把命令流写进 Copyback 用户映射后直接 Submit；CPU 脏行若未被清洁，GPU（SMMU 非缓存叶子）读到的是旧内容 ⇒ CP 执行旧/垃圾命令流 ⇒ fence 不写 ⇒ `WaitFence` 超时 ⇒ 落进 R2 的失败面（device lost）。
- **判据**：`ring submit … consumed (rptr=…)` 出现，但随后 `fence … not written`；或 `RING:60-70` 报出 SMMU/CP 故障现场。若把提交前的 clean 补上后该现象消失，即确认。
- 注：GAP-10 是 PLAN 已登记的 P1；本条把它与“首个 Submit 失败”直接连起来。

#### 明确排除（有代码证据，不再是候选）

| 候选 | 排除依据 |
|---|---|
| IB 区间/长度校验误拒合法提交 | §3.4：接受集与 Turnip 发送集一致；内核 `bo_bytes` 还被 16 KiB 放大（`ARENA:52`） |
| `Submit`/`SubmitReply`/`SubmitManifest` 布局不一致 | `ABI:260-289` vs `REF:235-252` 尺寸全等；方法号 `ABI:33-54` vs `REF:16-35` 全等；Turnip 编译用 `REF`（0.3） |
| 方法 19 的 manifest 解析会拒绝首个提交 | 本轮根本不走方法 19（`PUB:546` + `TU:2169-2171`） |
| `type=0x1` 的 `BoAlloc(in=0)` 导致放弃 | ≠ Turnip 连接（`TU:259-266,272`）；现已被 open 白名单挡掉（`PUB:154-160`）；二手语料确认是另一条连接 |
| 队列校验（`queue != 0`）挡住提交 | Turnip 恒发 0（`TU:2174`） |
| `buffer_count`/`reserved` 校验挡住提交 | Turnip 的取值域见 §3.1/§3.2 |
| `SubmitReply` 输出长度不匹配 | Turnip 传 `sizeof(reply)=8`（`TU:2221`），`ABI:271` `sizeof(SubmitReply)==8` |

---

## 3. 误拒 / 误放清单

| # | 条件（我们的代码） | 我们的行为 | Turnip 实际发送 | 后果 / 判定 |
|---|---|---|---|---|
| 1 | `buffer_count==0 \|\| >128 \|\| reserved!=0`（`UC:366`） | `BadArgument` | `count∈[1,128]`（`TU:2275-2278`）、`reserved=0`（`TU:2172`） | 不误拒（`code_fact`） |
| 2 | `queue!=0` 且不在 `gQueues`（`UC:368-372`） | `BadArgument` | 恒 0（`TU:2174`） | 不误拒；**误放**：`gQueues` 全局（`UC:284`），跨连接可见，别的客户端的 id 也能通过（低危） |
| 3 | `Lookup(handle)` 失败（`UC:391`） | `BadArgument` | handle 来自 BoAlloc，且 BO 生命周期由 refcount+retire 保护（`TU:1426-1433`、`TU:750-751` 只在 retire 时 BoFree） | 不误拒；若客户端提交已释放的 handle，拒绝正确 |
| 4 | `!len \|\| (len&3)`（`UC:395`） | `BadArgument` | `size` 是 dword 数×4（`TCSC:423`），恒 4 的倍数 | 不误拒 |
| 5 | `start < mapped \|\| start-mapped > bo_bytes`（`UC:396`） | `BadArgument` | `iova = bo->iova + offset`，`offset<bo->size≤bo_bytes`（`TU:1616`、`ARENA:52,95`） | 不误拒 |
| 6 | `len > bo_bytes-(start-mapped)`（`UC:397`） | `BadArgument` | `offset+size ≤ bo->size`（`TCSC:381-390` 的断言族） | 不误拒；无下溢（396 行已夹紧） |
| 7 | **未检查 `mapped != 0`**（`UC:389-397`） | 未映射 BO 的 `mapped=0` 被当作合法基址；若客户端传 `start=0` 且 `len≤bo_bytes`，通过 | Turnip 的 VA 从 `va_start=0x70000000` 起（`PUB:570`、`TU:2607-2609`），不会发 0 | **误放**：可让 CP 去取 GPU VA 0（我们页表里未映射）→ SMMU 故障（DoS，非越权） |
| 8 | **未检查 `start & 3`** | 接受非 4 字节对齐的 IB 地址 | Turnip 的 iova 来自 4 KiB 对齐分配器 | **误放**（低危）：CP 侧未定义/被忽略 |
| 9 | `wait_fence` 非 0 时 `(UINT32)` 截断（`UC:376`） | `0x1_0000_0000` → 0 → `mp[0]>=0` 恒真 | Turnip 不发 `wait_fence`（`TU:2172`） | **误放**（当前不可达）：等待被伪成功 |
| 10 | 同上，`wait_timeout_ns=UINT64_MAX`（无限等） | 钳到 10 s（`SUB:116-117`）后返回 `Timeout` | Turnip 不发（`TU:2172`）；方法 6 的 slice ≤100 ms（`TU:457-463`） | **误拒**（潜在）：合法无限等被当超时 |
| 11 | `SubmitIbs` 非 `Argument` 失败（`UC:404`） | 一律 `kIOReturnTimeout` | Turnip 只对 `kIOReturnBusy` 重试（`TU:2227-2228`） | **误拒（致命）**：瞬态超时 → `vk_device_set_lost`，之后永久不提交 |
| 12 | 同步 `SubmitIbs`（`SUB:212-215`） | 最多约 200 ms 后返回，成功时 fence 已完成 | 期望异步：Submit 只回 fence，等待走方法 6（`TU:486-487`） | 语义失配：拉长 IOKit 调用、放大 R2 的触发概率（`inference`） |
| 13 | `SubmitReply.fence`=软件 seq（`UC:401-405`） | 非零单调，`>=` 比较安全 | Turnip 当作不透明值并用回 WaitFence（`TU:2224,2330-2332,486-487`） | 可工作；但 `ABI:119` 的“CP timestamp”名不符实。回绕到 0 时 Turnip 视为“已信号”（`TU:2331`） |
| 14 | manifest `access_count>40`（`UC:533`） | `BadArgument` | seed 布局 ≤40（`TU:2191`）；legacy 布局 ≤60（`TU:2203`） | seed 下不误拒；**legacy 下误拒**（若只宣告 bit3） |
| 15 | manifest `offset_pages*4096 >= bo_bytes`（`UC:547`） | `BadArgument` | `off_p=offset>>12` 且 `offset<bo->size≤bo_bytes`（`TU:1550,1543-1544`） | 不误拒 |
| 16 | manifest `pages*4096 > bo_bytes-offset_bytes`（`UC:548`，新加） | `BadArgument` | `cnt_p` 已 clamp 到 `bo_pages`（`TU:1551-1555`） | 不误拒（`inference`，见 Q4.3） |
| 17 | manifest 完全不校验 `manifest_flags`/`manifest_seq`/`pages>0` | 接受 | Turnip 会置 bit0/bit1/bit2+reason（`TU:2187-2202`） | **误放**：违反 `REF:11-12`“未知标志一律拒绝”的契约；无硬件效果（清单未被使用） |
| 18 | manifest 精确长度 4080 + 24 B 步长（`UC:531`、`ABI:194-199`） | 接受 | 只宣告 bit3 时 Turnip 发 60×16 B（`TU:2198-2212`），长度同为 4080 | **误放**：错位解析（若启用 bit3 未启用 bit4）。当前不可达 |
| 19 | `kMethodGetStatus` 精确 16 B 输出（`UC:575`） | `BadArgument` 若长度不符 | 传 `sizeof(NativeAdrenoAbiStatus)=16`（`TU:2450,2479`） | 不误拒 |
| 20 | 方法 6 的 fence 也做 `(UINT32)` 截断（`UC:562`） | 截断后比较 | fence 来自我们的 u32 回复 | 不误拒（当前自洽） |

---

## 4. 建议改动（只给方案，不落地）

> 目标顺序与 PLAN M4/M5 一致：先让“第一个 Submit 能到、能成功”，再补齐异步与一致性。

### 4.1 让首个 Submit 的可观测性无歧义（先做，成本最低）

- `AGXDeviceUserClient::SubmitCore`（`UC:362`）入口加一条**无条件** `LOG_S_INFO`：`Submit count=%u queue=%llu wait=0x%llx pid=%d`（现在 Submit 成功时只有 `SUB:187` 的每 IB 行，失败时才有 `UC:317` 的 exit 行）。
- `A650Submit.cpp` 的 `SubmitIbs` 出口加一条 `submit seq=%u count=%u fence=%u`；`RING:42` 的消费行补 pid。
- 目的：把 Q6 的三条判据（到没到、被谁拒、CP 消没消费）各压到**一行**，不用回头猜。

### 4.2 错误码：把“瞬态”和“致命”分开，禁止把超时升级成 device lost

- `TYPES:19-34` 增加 `Result::Busy`；`RING:48-78` 的“ring 未被消费但 CP 状态健康”返回 `Busy`，只有 `cp_fault`/`rbbm` 报故障才返回 `Timeout`/`Fault`。
- `UC:404` 改成显式映射：`Argument→kIOReturnBadArgument`、`Busy→kIOReturnBusy`、`Timeout/Fault→kIOReturnTimeout`（并考虑对 Timeout 也返回 Busy 让客户端重试，前提是 `RING` 已判定 GPU 健康）。
- 目的：对上 Turnip 的 `TU:2227-2239` 重试语义，避免第一次瞬态失败就 `vk_device_set_lost`。

### 4.3 `SubmitCore` 的校验补洞（保持“不误拒”的前提下）

- `UC:391` 之后加：`if (!mapped) return kIOReturnBadArgument;`（未映射 BO 不得作为 IB）。
- `UC:395` 之后加：`if (start & 3) return kIOReturnBadArgument;`（CP_INDIRECT_BUFFER 地址至少 4 字节对齐）。
- `UC:375-378`：把 `wait_fence` 保留 64 位（或显式拒绝 `>0xffffffff`），避免截断成 0 的伪成功；对 `wait_timeout_ns` 增加“饱和到无限”的语义说明（当前 10 s 钳制与 `ABI:121-124` 未对齐）。
- `UC:368-372`：`gQueues` 移进 `AGXDeviceUserClient` 实例（每连接 8 槽），或删除该校验并在 `queue!=0` 时明确拒绝（Turnip 恒 0）。当前全局数组会跨连接放行。
- `UC:401` `++gFenceSeq` 与 `RING` 的 `wptr_`：至少加同一把锁（或改用原子并给 `RingSubmit` 加互斥），避免并发 externalMethod 写坏 ring（PLAN F3）。

### 4.4 异步化（PLAN M5 / GAP-03）

- `SubmitCore` 只做校验 + `RingSubmit`（写 ring、推 WPTR），立即返回 `seq`；`WaitFence` 与 `SubmitIbs` 里的 `WaitFence(seq)` 解耦。
- 这样 `SubmitReply.fence` 才是“可等待的 future”，与 `TU:2330-2332`/`TU:486-487` 的模型一致，也把 IOKit 调用时延从 ~200 ms 降到一次 ring 写入。
- 异步化后 `RING` 的超时就不再直接等于提交失败，`4.2` 的 Busy 语义才有意义。

### 4.5 一致性（GAP-10）

- 二选一，必须选一个并写进 ARCHITECTURE：
  1. 保留 `OwnedCoherent` 宣告（`PUB:546`），则提交前按**物理地址**对每个 IB 区间做 clean（`ARENA:82/209` 已有 `flush_dcache64(pa, bytes, …)` 的先例），或对整块 BO 做；分片 BO 要逐 extent 做（`ARENAH` Extent 表）。
  2. 或撤销 bit1 宣告，让 Turnip 走 `kIOMapWriteCombineCache`（`TU:1325`），并确认 floor 检查仍通过（`PUB:536-544` 的注释说明撤销会 BelowFloor，因此这条路需要前端/floor 配合，风险更大）。
- 在选定前，R3 的判据（`ring consumed` + `fence not written`）会持续出现。

### 4.6 Manifest（方法 19）在启用前的必备项

- 只宣告 bit3 时**必须**实现 legacy 60×16 B 解析，或**同时宣告 bit4** 并把 `access_count` 上限与步长绑定到 `manifest_flags` 的 bit2/bit4（否则 `UC:531-549` 与 `TU:2198-2212` 错位）。
- 校验 `manifest_flags & ~kManifestFlagKnownMask`（`ABI:182`）与 `manifest_seq` 单调；`pages==0` 与 bit30/31 之外的位置 1。
- 清理 `UC:531` 的未定义实参 `kMaxManifestBytes`（宏不用它，但会误导下一位维护者）。

### 4.7 工具链

- `_work/tools/gpu-user/gpu-user-test.c:211` 仍断言 `sizeof(struct abi_submit)==2064`（旧 16 方法 ABI），`README.md` 的方法表也还是 16 个。**用它对真机做 Submit 验收会必然得到 `BadArgument`（我们要求 3104，`UC:520`）**，从而制造“Submit 被拒”的假象。启用前应先把它迁到 3104/24 B 记录（或标注为历史工具，别再拿它当判据）。

---

## 5. 未确认清单（缺什么证据）

1. **真机语料原文**：`/tmp/salvage_all`、`/tmp/o5` 在本 session 已不存在，§1/§2.6 引用的 fl03 行号（如 `[C::2224]`）只能转引 `_work/reports/open5-rootcause.md`，我无法亲自复核行内容。缺证据：重新从 Data 卷解出当轮 msgbuf 段，或保留 `gen/bootlog/*` 的原始段。
2. **前端何时置 `darwin_has_manifest`**：`VKQ:333` 只是字段；写入方在 metal2vulkan 前端，不在本 checkout（`grep` 全树只命中 `VKQ:333` 与 `QUEUE:570`）。不影响本轮结论（bit3 未宣告），但影响“以后启用 manifest”的路径。
3. **backboardd 为什么死**：PLAN §3.3/§3.4 已列（无 `.ips`、无 `crashed:` 行、stackshot 无我们产物帧）。缺证据：crash report 或 `clientClose` 里的 task 退出状态。
4. **`BoImport`（方法 16）是否是 IOSurface 路径的硬需求**：Turnip 侧被 `TU:1249-1250` 挡住，返回 `VK_ERROR_INVALID_EXTERNAL_HANDLE`；前端是否因此放弃整个设备 → 未确认。缺证据：前端对 `VK_EXT_external_memory_host` 的使用与失败处理。
5. **`GetStatus` 返回恒定 0/0 对 Turnip 的影响**：`darwin_device_check_status`（`TU:2466-2499`）在无状态页时每次都调方法 8；我们恒回 `faults=0,suspends=0`（`SUB:157-163`）。它不会判 device lost（`TU:2484-2492` 只在变化时记 restart），但我无法确认前端是否别处依赖该计数 → 未确认。
6. **并发进入 externalMethod 的实际频率**：PLAN F3 说 XNU 只给读锁；我在本树里没有 XNU 源码可复核该断言（工作树无 `osfmk/IOUserClient.cpp`）→ 未确认。
7. **`IOConnectCallStructMethod` 的内联大小上限**：Turnip 自己用 `static_assert(8+4080<=4096)` 断言（`TU:227-228`），Submit 实际外层长度 8+3104=3112。本树无 IOKit 头，无法确认 4096 是硬上限还是客户端约定 → 未确认（但对 Submit 无影响，3112 < 4096）。
8. **`PLAN` 与本报告的编号对照**：本报告的 R1/R2/R3 与 `PLAN §3.1` 的现象链、`open5-rootcause.md §7` 的 R1/R2/R3 不是同一套编号（那份是“进程消失”视角）。合并时以 `PLAN` 为准，把本文的 R1 对应到 PLAN“A3/A4 阻塞”，R2/R3 对应 `GAP-03/GAP-10`。

---

## 附录 A：一句话速查

- 调哪个方法：`TU:2169-2171` → 当前恒 `TU:2221` 方法 5。
- IB 语义：`iova = bo->iova + offset`（`TU:1616`），`bytes` 是字节（`TCSC:423`、`SUB:192`）。
- 区间判断：`UC:396-397` 与 Turnip 一致，不误拒。
- 真误拒：`UC:404` 的 `Timeout` 映射 vs `TU:2227-2228` 的 device lost。
- Manifest 位布局：`REF:179-181,186,191`（bit29:0 页数，30 READ，31 WRITE）。
- 从不 Submit：先查 `ib[0]` 行（`SUB:187`）在不在；不在就是客户端没活到（R1）。
