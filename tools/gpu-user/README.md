# gpu-user —— A650 用户态验收程序

从**用户态**验收内核已经真机验证过的 user client 面，证明下面这条链在用户态成立
（而不只是内核内自测 `SelfTestSubmitPath` 能过）：

```
IOServiceOpen(0x4147) → Query(1) → GetDeviceInfo(15) → BoAlloc(2) ×2
  → BoCpuMap(13) → IOConnectMapMemory64 → 用户态写 IB(CP_MEM_WRITE)
  → Submit(5, bytes=16) → WaitFence(6) → 映射读回 magic 0xCAFEF00D
  → BoFree(4) + IOConnectUnmapMemory64 + IOServiceClose
```

## 1. 接口事实（只读来源）

| 项 | 值 | 来源 |
|---|---|---|
| 服务名 | `NativeAdrenoGpu` | `A650Accelerator.cpp:431`（`setName`） |
| 真实类名 | `A650AcceleratorService` | `A650Accelerator.cpp:432`（`IOClass` 属性） |
| `AGXAccelerator` | **不是类**，只是布尔属性 | `A650Accelerator.cpp:436` |
| `IOServiceOpen` type | `0x4147`（'AG'） | `A650Abi.h:45` |
| ABI 版本 / 位宽 | 2 / input 32 / output 36 | `A650Accelerator.cpp:433-435, 442-444` |
| BO 窗口 | `0x70000000` 起 128 MiB | `A650BoArena.h:34-35` |

程序按 **注册名 → 类名(`A650AcceleratorService`) → 类名(`AGXAccelerator`) → 属性** 四条路找服务，
命中哪条都会打印；全失败会 dump 注册表里 GPU 相关的条目。

### 16 个方法号（`A650Abi.h:25-40`，不可重排）

| # | 名字 | 内核实现 | # | 名字 | 内核实现 |
|---|---|---|---|---|---|
| 1 | Query | ✅ `:119` | 9 | SetMetadata | ❌ Unsupported |
| 2 | BoAlloc | ✅ `:130` | 10 | GetMetadata | ❌ |
| 3 | BoMap | ❌ | 11 | CreateQueue | ❌ |
| 4 | BoFree | ✅ `:218` | 12 | CloseQueue | ❌ |
| 5 | Submit | ✅ `:150` | 13 | BoCpuMap | ✅ `:187` |
| 6 | WaitFence | ✅ `:178` | 14 | BoCpuUnmap | ✅ `:207`（只记日志） |
| 7 | GetTimestamp | ❌ | 15 | GetDeviceInfo | ✅ `:125` |
| 8 | GetStatus | ❌ | 16 | BoImport | ❌ |

❌ 的方法**没有**被调用（调用只会拿到 `kIOReturnUnsupported`）。
本程序只走 ✅ 的 8 个方法 + `IOServiceOpen/Close` + `IOConnectMap/UnmapMemory64`。

## 2. 文件

| 文件 | 作用 |
|---|---|
| `gpu-user-test.c` | 测试程序本体。记录布局逐字段镜像 `A650Abi.h`，用 `static_assert` 钉死尺寸/偏移 |
| `build.sh` | 构建：默认 iPhoneOS 交叉编译；`--host` 冒烟；`--on-device`；`--abi-check` |
| `abi-crosscheck.cpp` | `--abi-check` 用：include 内核真头文件，对**真类型**断言同一组期望值 |
| `README.md` | 本文件 |

## 3. 构建

```sh
./build.sh                 # Mac 交叉编译 → ./gpu-user-test (Mach-O arm64, iOS)
./build.sh --abi-check     # 用 A650Abi.h 交叉校验记录布局（只读，不改仓库）
./build.sh --host          # 编 macOS 版，只看语法/失败路径（不是验收）
```

`--abi-check` 已验证输出：`Params=24 BoAlloc=16 BoAllocReply=24 Submit=2064 SubmitReply=8
WaitFence=8 DeviceInfo=32`，且方法号/版本/开类型与镜像一致。

## 4. 在设备上跑（三步）

```sh
# 1) Mac 上编译（产物默认在当前目录；OUT_DIR=/tmp 可改）
./build.sh

# 2) 传到设备（通道未确认，见 §8；下面按"有 sshd"写）
scp gpu-user-test root@<dagu-ip>:/tmp/

# 3) 运行
ssh root@<dagu-ip> 'chmod +x /tmp/gpu-user-test && /tmp/gpu-user-test; echo exit=$?'
```

没有 sshd 时：把二进制放进 `userdata` 镜像再刷，或经 Android/TWRP 侧写入 `unixnu` 数据卷
（具体路径未确认）。**能否执行**还取决于 AMFI/trust cache：ad-hoc 签名不等于放行，
现有 trust cache 来自 IPSW（`_work/tools/build/build-boot.sh` 的 owner trust cache），只覆盖 Apple 自己的二进制，不含本程序。

参数：`--type=<hex>`（默认 0x4147）、`--timeout-ms=<n>`、`--bo-size=<n>`、`-h`。

## 5. 预期输出（成功时）

```
=== A650 user client acceptance test (ABI v2) ===
    service=NativeAdrenoGpu  open type=0x4147  'AG'=0x4147 (A650Abi.h:45)
[PASS] ABI layout self-check (static_assert)   ...  Submit=2064 ...
[PASS] PM4 type-7 header (CP_MEM_WRITE count=3) ... built=0x703d8003 want=0x703d8003
      [match] name NativeAdrenoGpu -> 1 service(s)
      property NativeAdrenoAbiVersion = 2
[PASS] IOServiceOpen (AGXDeviceUserClient)     ... IOReturn=0x00000000 (kIOReturnSuccess)
[PASS] Query (kMethodQuery=1)                  ... abi=2 in=32 out=36 max_bo=0x10000000
[PASS] GetDeviceInfo (kMethodGetDeviceInfo=15) ... gpu_id=0x06050650
[PASS] BoAlloc #1 (IB, 4 KiB) kMethodBoAlloc=2 ... token=3 gpu_va=0x70008000 bytes=4096
[PASS] BoAlloc #2 (target, 4 KiB) ...             token=4 gpu_va=0x7000c000 bytes=4096
[PASS] BoCpuMap (IB) kMethodBoCpuMap=13        ... map_token=3 bytes=4096
[PASS] IOConnectMapMemory64 (IB)               ... addr=0x... len=0x1000
[PASS] BoCpuMap (target) ... / [PASS] IOConnectMapMemory64 (target) ...
[PASS] write IB (4 dwords) + CPU readback      ... ib=703d8003 7000c000 00000000 cafef00d
[PASS] Submit (kMethodSubmit=5, bytes=16)      ... fence=<n>
[PASS] WaitFence (kMethodWaitFence=6)          ... fence=<n>
[PASS] read back target BO (CP_MEM_WRITE magic) ... tgt[0]=0xcafef00d tgt[1]=0xdeadbeef polls=0
[PASS] IOConnectUnmapMemory64 (target) / (IB)
[PASS] BoCpuUnmap (target) / (IB)   [PASS] BoFree (target) / (IB)   [PASS] IOServiceClose
=== summary: 23 pass, 0 fail ===
RESULT: PASS
```

上面 token 3/4、`0x70008000` 只是**典型值**：内核在 `StartEngine` 里先跑了一次
`SelfTestSubmitPath`（`GpuDevice.cpp:260`），吃掉 token 1-2、iova `0x70000000`/`0x70004000`
（每个 BO 按 16 KiB 粒度，`A650BoArena.cpp:15`），之后才是用户态的分配。
`exit=0` 才算全过。任一步 FAIL 会立刻打印 `RESULT: FAIL` 并走清理，`exit=1`。

关键点：**`Submit.buffers[0].bytes` 必须是 16**（4 dwords），不是整个 4 KiB BO；
传 4096 会让 CP 读完 4 个有效词后读到全 0 → type-0 包 → `CP_OPCODE_ERROR`（`service/A650UserClient.cpp` 的 Submit 校验已踩过）。

## 6. 失败时看内核日志

日志格式是 `[级别 组名] 文件:行 函数() 消息`，组名渲染成 `GPU::publish` / `GPU::cp`
（任务里写的 `publish:` / `cp: ib[0]` 是简写）。需要 `log=1`（board 已有）与
`dagu-gpu-diag=1`（GPU 全量日志，关键字判读见 `package/Gpu/ARCHITECTURE.md` §10）。

| 关键字 | 典型行 | 说明 |
|---|---|---|
| `publish` | `=== published: NativeAdrenoGpu (abi=2, open type=0x4147, bo arena: ready) ===` | 服务有没有发布；`bo arena: absent` 表示之后 BoAlloc 全失败 |
| `IOServiceOpen` | `=== IOServiceOpen: AGXDeviceUserClient (type=0x4147) ===` | 打开成功；没有这行 = `newUserClient` 没走到 |
| `externalMethod` | `externalMethod 2 (BoAlloc) -> 0x%x` | 哪个方法返回什么 IOReturn（`kIOReturnBadArgument` 多为长度/参数，`NotReady` 是 CP 没起，`Timeout` 是 ring/fence） |
| `clientMemoryForType` | `clientMemoryForType type=%u: no such BO` | `IOConnectMapMemory64` 的 type 在 arena 里找不到（map_token 传错或 BO 已 free） |
| `BoCpuMap` | `BoCpuMap token=%u map_token=%u bytes=0x%llx` | 应满足 `map_token == BO token`（1:1，`A650Accelerator.cpp:199`） |
| `ib[0]` | `ib[0] iova=0x... bytes=16 dwords=4` | 提交的 IB 长度：必须 `bytes=16 dwords=4`，否则见上一条 |
| `ring submit` | `ring submit %u dwords: consumed (rptr=... polls=...)` | CP 真的消费了 ring |
| `not consumed` | `ring submit ... not consumed (wptr=.. mp0=..) cp_int=0x.. cp_fault=0x..` | CP 没消费：先查 IB 长度/内容 |
| `cp_int=` | 同上 | CP 中断位；`cp_fault` 是 CP 侧故障码 |

## 7. 设计取舍

- **先 Query 再 BoAlloc**：Query/GetDeviceInfo 不分配、不碰 GPU、不改 arena/SMMU 状态，
  是"只读探针"。先跑它们能把「user client 通道/ABI 版本不匹配」与「GPU/BO/SMMU 侧失败」
  彻底分开：Query 就失败 → 先查 `publish`/`externalMethod`，与 GPU 无关；
  两个 BO 都失败 → 查 arena/SMMU（`bo` 日志）。反之先分配，失败现场会混在一起。
- **两个 BO 都做 CPU map**：IB 要写，结果区要读回；都从 `BoAllocReply.gpu_va` 拿地址，
  交叉检查 `BoCpuMapReply.gpu_va` 是否一致（不一致说明 arena 记账有问题）。
- **写 0xDEADBEEF 哨兵**：证明 CP 只写了 1 个 dword，不是整页被覆盖。
- **清理顺序**：`IOConnectUnmapMemory64` → `BoCpuUnmap` → `BoFree` → `IOServiceClose`。
  反了会让用户 PTE 越过 `BoFree` 存活（`A650BoArena.h:46-50` 记录的坑）。
- **`--type=0` 重试**：驱动只记录 type 不据此拒绝（`A650Accelerator.cpp:52-58`），
  重试成功就说明之前失败与服务无关，失败也可以排除"type 不对"这个假设。

## 8. 未验证 / 不确定

1. **没在真机上跑过**（本机没有设备）。逻辑只在 macOS 上验证到"服务不存在时干净失败"，
   以及交叉编译出 arm64 iPhoneOS 可执行文件。
2. **传输通道未确认**：设备是否跑 sshd、userdata 里放文件的准确路径、TWRP 侧写入方式。
3. **AMFI/trust cache 未确认**：ad-hoc 签名能否被放行、是否需要把 cdhash 加进 trust cache
   或加 entitlement（`IOServiceOpen` 对自有服务通常不需要私有 entitlement，未验证）。
4. **设备上 IOKit.framework 的二进制**未确认：本机树内 `.cache/fakeroot` 只解出 IPSW 的
   头文件；交叉编译链接的是 SDK 里的 `.tbd`。若设备缺这个框架，运行时会 dyld 失败。
5. `WaitFence.timeout_ms` 被驱动忽略（`A650Accelerator.cpp:185` 只传 fence_value），
   真正的超时在 CP 内部；程序里的值只是占位。
6. `queue_id` 内核只校验 `<= 1` 且该路径不使用（`A650Accelerator.cpp:156`），本程序填 0。
7. 时间数字（ms）只反映本机 Mac 的调用开销，**不代表真机**。
