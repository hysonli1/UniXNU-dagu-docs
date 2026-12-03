# GAP-02（P0）WaitFenceTimeout 时间单位错误 —— 补丁说明

- 补丁：`gap02-waitfence-time.patch`
- 目标：`package/Gpu/submit/A650Submit.cpp`，2 个 hunk，**+20 / −5**
- 对应行动项：**FL-02**（`_work/reports/gpu-audit-master.md:188`）
- 应用面：当前 HEAD（`git apply --check` 通过）

---

## 1. 改了什么

### 1.1 旧代码（HEAD `A650Submit.cpp:111-121`）

```cpp
#ifdef DAGU_GPU_KERNEL
    const UINT64 deadline = (mach_absolute_time() / 1000u) + timeout_ns;
    for (;;) {
        if (mp[kFenceOffset / 4] >= seq) return Result::Ok;
        if ((mach_absolute_time() / 1000u) >= deadline) return Result::Timeout;
        io_.DelayUs(kPollDelayUs);
    }
#else
    const UINT64 rounds = timeout_ns / (UINT64)kPollDelayUs / 1000u + 1u;
```

### 1.2 新代码（补丁后 `:10-12`、`:112-136`）

1. **include**（`:11`）：`#ifdef DAGU_GPU_KERNEL` 块内补 `#include <kern/clock.h>`（`absolutetime_to_nanoseconds`）。
2. **钳制放在 `#ifdef` 之前**（新 `:112-117`）——
   `kMaxWaitNs = 10 s`；`wait_ns = min(timeout_ns, kMaxWaitNs)`。两个分支都用 `wait_ns`。
3. **kernel 分支**（新 `:118-132`）——
   `absolutetime_to_nanoseconds(mach_absolute_time(), &now_ns)`；`deadline = now_ns + wait_ns`；循环里同法取 `now_ns` 比较。
4. **host 分支**（新 `:134-136`）——`rounds` 改用 `wait_ns`（否则 `UINT64_MAX` 折算成 ~1.8e13 轮，host 测试直接挂死）。
5. `timeout_ns == 0` 的语义（`:109-111`，只轮询一次、不睡眠、也不钳制）**保持不变**。

---

## 2. 为什么（证据）

**code_fact**

- `mach_absolute_time()` 返回 timebase tick，不是纳秒。旧代码 `(mach_absolute_time() / 1000u)` 把它当纳秒用（`A650Submit.cpp:113`、`:116`）。
- 本仓**没有任何** timebase 常量或 `mach_timebase_info` 调用（全仓 grep `mach_timebase_info` 无命中），所以 `/1000` 不可能是某个已知换算的近似。
- 本仓已有正确写法：`service/A650UserClient.cpp:244-247`
  ```cpp
  UINT64 nsec = 0;
  absolutetime_to_nanoseconds(mach_absolute_time() - openedAt_, &nsec);
  ```
  （该段是 SK-02 从 `A650Accelerator.cpp:368` 原样搬来的；`git show HEAD:package/Gpu/service/A650Accelerator.cpp` 可见 `:21-22` include、`:134` `openedAt_ = mach_absolute_time()`、`:368` 换算调用。`service/A650Publish.cpp:26-27` 也有同一对 include。）
  ⇒ **签名 = `void absolutetime_to_nanoseconds(uint64_t abstime, uint64_t *nsec)`**，`UINT64` 传入 `uint64_t*` 在同构建组里已经编译通过。
- 0 语义与 `UINT64_MAX` 都无校验：`A650UserClient.cpp:377`（`Submit.wait_timeout_ns`）与 `:414`（`WaitFence.timeout_ns`）把客户端的 u64 直接传进 `WaitFenceTimeout`。
- `UINT64_MAX` 的失败是**确定性**的：`deadline = now + 0xFFFF…FFFF` 回绕成小值，下一轮 `now >= deadline` 必真 → 立即 `Result::Timeout`。

**inference（幅度，两种 timebase 假设下都错）**

| 假设 | now 的推进速度 | 100 ms 请求实际等待 |
|---|---|---|
| timebase 125/3 ns/tick（24 MHz，`service-abi` 与 `cp-ring` 的口径） | 慢 41667× | ≈ 69 分钟 |
| timebase 1:1（`gmu/A650GmuAdapter.cpp:50-52` 与 `A650GmuColdStart.cpp:623` 注释主张） | 慢 1000× | ≈ 100 秒 |

本仓对 timebase 的表述自相矛盾（master `:273` 的开放问题 C3），但**修复不依赖它**——这正是选 `absolutetime_to_nanoseconds` 而不是"改一个魔数除率"的理由：修完与 timebase 解耦。

---

## 3. ⚠️ 与审计报告机制的冲突（需 lead 裁决）

master `:126` 写的是"`timeout_ns=UINT64_MAX`（Turnip vkQueueWaitIdle/Busy 重试路径）使 deadline 加法回绕 → 立即超时"。**树内 Turnip 不支持这个机制描述**：

`<框架仓>/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc`（code_fact，逐行读到的）：

- `:452` `dw_wait_fence_raw(struct tu_device *dev, uint32_t fence, uint64_t abs_timeout_ns)`
- `:459` `uint64_t slice = 100000000; /* 100 ms */` —— **下发给内核的永远是 ≤100 ms 的切片**
- `:458` `if (abs_timeout_ns == 0) slice = 0;`
- `:460-462` `else if (abs_timeout_ns != UINT64_MAX) { now...; slice = MIN2(abs_timeout_ns - now, slice); }`
  ⇒ `abs_timeout_ns == UINT64_MAX` 时 `slice` 仍是 100 ms，**不放大**
- `:486` `NativeAdrenoAbiWaitFence req = {.fence = fence, .timeout_ns = slice};` ⇒ 内核收到的是 0 或 ≤100 ms
- `:1379` / `:2237` 确有 `dw_wait_fence_locked_free(dev, …, UINT64_MAX)` 的"无限等"调用，但它同样被 `:459-462` 折成 100 ms 切片，**在客户端侧**循环重试（`:494` 的 `abs_timeout_ns != UINT64_MAX` 判断决定要不要放弃）。

因此：

1. **UINT64_MAX 回绕目前不是 Turnip 可达路径**，它是 ABI 层（任何客户端、任何旧版 Turnip）可达 —— 属纵深防御，不是当前故障的直接触发器。
2. **但 P0 症状依然成立，只是机理要改成**：内核把 100 ms 当成"要等 100 ms 的纳秒预算"，在错误的 now 上膨胀成 ~69 分钟；客户端 `abs_timeout == UINT64_MAX` 的那条链（`:1379`/`:2237`）永不放弃 → 每次 IOKit 调用卡 69 分钟、失败重来 → 就是审计说的"IOKit 死循环风暴/异常 Timeout"。`tu_knl_darwin.cc:456-457` 自己记录了同类基线（"i553: 258682 waits in 166 s, 97 % timed out"）。
3. 结论：**定级 P0 不变**（100 ms 放大 41667 倍是确定性行为，每次 WaitFence 都中）。master `:126` 的"UINT64_MAX 来自 Turnip"一句建议订正为"任何客户端可传；树内 Turnip 传 0 或 ≤100 ms"。

---

## 4. host 构建可行性（要求项）

`-DDEBUGUTIL_HOSTED` 时 `DAGU_GPU_KERNEL` **未定义**（`tests/run-host-tests.sh` 的编译行只有 `-DDEBUGUTIL_HOSTED -include cstdlib`），所以：

- `#include <kern/clock.h>`、`mach_absolute_time()`、`absolutetime_to_nanoseconds()` 全部落在 `#ifdef DAGU_GPU_KERNEL` 内，**host 完全不引用**；
- host 分支只用 `wait_ns / kPollDelayUs` 的整数除法（`:136`），不碰时钟；
- 钳制放在 `#ifdef` 之前，用 `constexpr UINT64` + 三元，host 无告警。

已实测（不产出任何目标文件，只做语法检查）：

```
clang++ -std=c++17 -fsyntax-only -Wall -Wextra -Werror \
  -I…/package/Gpu/{include,core,power,smmu,memory,gmu,board/a650,diag,cp,irq,service} \
  -I<Sm8250Platform kit> -I<AdrenoFirmware> -I…/package -I…/package/common \
  -DDEBUGUTIL_HOSTED -include cstdlib  …/submit/A650Submit.cpp        # OK（补丁前/后均 OK）
```

kernel 分支另做了一次**桩头文件**语法检查（`/tmp/stubinc/{mach/mach_time.h,kern/clock.h}` 提供两个原型，`-DDAGU_GPU_KERNEL=1 -fsyntax-only`）：**OK**，证明 `UINT64*` 与 `uint64_t*` 匹配、`#include` 位置合法。真实 XNU 头不在本机（`UniXNU/` 无 osfmk 源码），**kernel 分支未做真编译**。

---

## 5. 风险

| 风险 | 评估 |
|---|---|
| 上限值选择（10 s） | 这是行为选择，不是事实：客户端本意"无限等"时，现在最多 10 s 后拿到 `Timeout`。Turnip 侧 `Timeout` ≠ 错误（`tu_knl_darwin.cc:492-497` 把它变成"重试/继续"，`VK_TIMEOUT` 只在 `slice == 0` 或自己的 abs deadline 到期时返回）→ 语义安全。要改只改一个常量（`:116`）。 |
| 与 FL-05（fence 睡眠化）的关系 | 本补丁**不**把轮询改成 `assert_wait_timeout`，仍是 100 µs 轮询（`io_.DelayUs(kPollDelayUs)`）。睡眠化属 FL-05/GAP-13，两者不冲突：FL-05 改的是"怎么等"，本补丁改的是"等多久的换算"。 |
| kernel 分支未真编译 | 见 §4：签名与本仓现有调用一致（`A650UserClient.cpp:246`），风险低但**未完全确认**；建议合入前跑一次 `scripts/build-dagu-gpu-kernel.py`。 |
| 未改 `A650GmuAdapter.cpp:52` / `A650GmuColdStart.cpp:623` 的 `/1000u` | 那两处也在"ticks 当纳秒"，但用途只是日志/时间戳（`*now`），不影响超时判断；master 把它们列在别的 GAP。本补丁不扩大范围，**登记为遗留**。 |
| 未改 `SubmitFence`/`WaitFence` 的 100 ms 固定预算 | `kPollCount=1000 × kPollDelayUs=100`（`A650Pm4.h:29-30`）= 100 ms，是另一条路径，GAP-03/FL-10 处理。 |

---

## 6. 验证方法

### host（已有测试骨架）

`A650Cp::WaitFenceTimeout` 在 `A650Cp.h:57` 是 private，但基类 `GpuCp.h:26` 的 `WaitFenceTimeout` 是 **public 虚函数**（`GpuCp` 的 `public:` 段），所以 `GpuCp &c = cp; c.WaitFenceTimeout(...)` 合法可测。`A650Cp::Init()` 在 host 有完整实现（`A650Cp.cpp:85-113` 的 `#else` 分支用 `calloc`；`:307-316` 先分配 4 个 buffer），host 上 `HwInit` 会失败但 `memptrs_` 已分配；`WaitFenceTimeout` 不检查 `ready_`，因此可直接调用。

建议新增（`tests/gpu_host_tests.cpp`，用一个把 `DelayUs` 计数的 `GpuIo` 子类）：

| 用例 | 断言 |
|---|---|
| `timeout_ns = 0`（fence 未到） | 返回 `Timeout`，`DelayUs` 计数 == 0（只查一次） |
| `timeout_ns = 1'000'000`（1 ms） | 返回 `Timeout`，计数 == **11**（`1e6/100/1000+1`），证明 host 折算没被改坏 |
| `timeout_ns = UINT64_MAX` | **必须在 ms 级返回** `Timeout`，计数 ≤ 200001（钳制后 `10e9/100/1000+1 = 100001`）。**旧代码此处 rounds ≈ 1.8e13 → 测试挂死**，因此这条用例本身就是"钳制存在"的判据 |
| fence 已满足（先写 memptrs） | 立即返回 `Ok`，计数 == 0 |

host 分支是"按轮询次数折算"，**验证不了 ns 精度**；精度只能在真机看。host 能证明的是：0 语义没变、钳制生效、不挂死。

### 真机

1. **正向**：日志 `cp: fence %u seen after %u polls`（`A650Submit.cpp:93-95`，`WaitFence`）在正常提交里仍出现；`Submit` 返回的 `kIOReturnTimeout` 频率显著下降。
2. **定量**：客户端侧用 `GetTimestamp` 前后取差，或直接对比 `tu_knl_darwin.cc:456-457` 记录的基线（166 s 内 258682 次 wait、97% timed out）——修复后单次 `WaitFence(100ms)` 的墙钟耗时应落在 100 ms 量级而不是分钟量级。
3. **回归判据**：`VF-01`（master `:227`）全程日志与基线逐行 diff，除时间戳外不应出现新的 `fence ... not written`。

---

## 7. 集成节点

- 位置：`phase=fill` **第一批**（master `:79`：`GAP-01/02/03（P0）` 先行）。
- 行动项：**FL-02**（master `:188`，`depends_on = —`）。
  ⚠️ FL-02 正文引用的 `A650Accelerator.cpp:22/368` 已随 SK-02 拆分失效（该文件在当前工作区是 `D` 删除态，HEAD 里仍存在）；现等价物是 **`service/A650UserClient.cpp:22`（include）/ `:246`（调用）**。实现本补丁时按新路径理解。
- 下游依赖：**VF-02**（Turnip 首次 Submit，master `:228`）把 FL-02 列为前置；`FL-13`（fence seq 语义）与本补丁相邻但不重叠（它改 `mp[1]=0` 与 seq 校验，本补丁只改时间换算）。

## 8. 疑点 / 未确认

1. **timebase 实际值未确认**（master `:273` C3 仍未解）。不影响本补丁正确性（换算交给内核 API），只影响 §2 表里的倍数表述。
2. **`UINT64_MAX` 是否真的来自某个 Turnip 版本未确认**：树内版本不发 `UINT64_MAX`（§3）；审计的表述可能来自更早的 turnip 实现，本机无从核对。
3. `kern/clock.h` 的真声明未读到（本机没有 XNU 头树），依据是同构建组 `A650UserClient.cpp:246` 的实际调用。**若该 API 在目标 SDK 上不可见，编译会立刻报错**（不会静默错），修复方式是在 `:11` 换成等价 API 或改用 `clock_get_uptime` + `absolutetime_to_nanoseconds` 的成对用法。
4. 10 s 上限是否合适属策略问题（§5），请 lead 确认；也可改为"钳到 `UINT64_MAX - now` 但不超过 10 s"的写法，若你们更希望保语义而不是保上限。
