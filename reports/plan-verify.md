# 下一步验证与取证方案（plan-verify，2026-12-03，只读审计）

> 目标：**一次跑机拿到最多信息**，尤其把 floor 的完整缺项文本一次取全，不再靠五张镜像试。
> 证据基线：`../gen/bootlog/boot-evidence-20261203-1920/untagged-181307/`（最新一次，日志到 867 s，已把插件文本流解码出来）。

## 0. 五条结论

1. 插件侧**任何**通道都拿不到完整 floor 串：186 字符的串在 `clientFailure` 里被切成「前 18 + `~` + 后 27」，续行从第 46 字符才开始，
   ⇒ **18..45 永远缺失**（`UniXNU/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:209-232`，仿真见 A.2）。
2. 唯一能一次拿到全串且**不改框架**的通道：**我们自己的探针进程**调桥接层并取 `nmb_last_error()`，再按 64 字节分块经
   `SetMetadata` 回传（驱动打 `text: %s`）+ 写 `/dev/console`（`A650Accelerator.cpp:507-520`、`ARCHITECTURE.md:313`）。
3. 更省事的一招：**不问错误文本，直接量设备**——探针自己 `vkGetPhysicalDeviceFeatures2` 打 Vulkan12 各布尔位，与
   `floor.rs` 的 `REQUIRED` 逐项比对，缺项集合与 floor 的判定同源（`floor.rs:536`、`:1336-1349`），不依赖任何截断通道。
4. 「日志总在 ~118 s 结束」**不是抓早了**：4 份 state=2 日志的最后一行都落在插件首个 user client 的方法序列中间，
   两次 panic（118.9 s / 124.2 s）同窗（C 节）。
5. 判「floor 过了」不要用 `##### OPEN #N … DIFFERENT TYPE (device create) #####`：它在任何 type 变化都打
   （`A650Accelerator.cpp:146`；实测 124.17 由 marker `0x41476a3f` 触发）。要看**方法集**（B 节）。

## A. 「一次跑机最大化信息」方案

### A.1 同一次跑机必须同时满足

| # | 条件 | 依据 |
|---|---|---|
| 1 | boot args 追加 `diag=1 log-gpu=1 dagu-watch=1`（放 `gpu-addon=1` 之后，注意 1000 B 上限） | `board.toml:188-193`；`Plugin.mm:468-470,507-509`；`BootLog.cpp:194-198` |
| 2 | 探针顶掉 `bin/adrenoprobed`（`scripts/build-dagu-gpu-probe.py`），开跑即写 Query/DeviceInfo/features | 探针已是 addon 里的官方 daemon 路径 |
| 3 | 跑够时长：等到 **≥2 个不同 pid** 出现 `type=0x4147`，且首个 open 之后 ≥60 s 再收工 | 实测 backboardd 124 s、mediaserverd 162 s 才有第二条独立文本 |
| 4 | **只拉一次**：先 `dd` 日志窗口，再 `dd` Data store（第二个取证通道） | `pull-bootlog.py:74`；`dump-data-store.py:22-24`、`rebuild-data-image.py:8-12` |
| 5 | 别超过 ~25 min：窗口 1 MiB，按本轮速率（582 KB/837 s≈696 B/s）约 1500 s 绕一圈，早于此刻的行会被覆盖 | `BootLog.cpp:43,47`；evidence header `msg_bytes=582449` |
| 6 | 关掉无关噪声源（`-v` 保留，其它 `dagu-gpu-*` 只留 `dagu-gpu-start=1`） | `board.toml:230-231` |

### A.2 完整缺项文本：通道穷举（核心算术）

串长 **186**：`runtime floor` @53、结构名 @113、`storageBuffer8BitAccess` @157（由 `NativeMetalBridge.rs:154,176` + `floor.rs:889-1000` 的 Debug 形状推出）。

| 通道 | 代码 | 输出到 | 读到? | 本串实际拿到 | 判定 |
|---|---|---|---|---|---|
| 文本行 `streamText` | `NativeAdrenoUserTest.h:183-193`（`0x7fff`+`0x7000\|c`，每字符一次 `IOServiceOpen`） | 驱动 klog（`OPEN pid type=0x414770xx`） | ✅（已解码 2 行） | 每行 ≤63 | 载体可用，内容被上层截断 |
| `clientFailure` no-device/no-cachedir | `Plugin.mm:209-220` | 同上 | ✅ | 0..17 + 末 27 | `step!="problem"` **不续行**（`:223`） |
| `clientFailure` problem 续行 | `Plugin.mm:223-231`（从 46 起，每行 46，间隔 4 s，≤6 行） | 同上 | ✅ | 0..17+末27 + 46..186 | **18..45 永久丢失** |
| render server `PUB no device` | `Plugin.mm:743-744`（`%.40s`） | 同上 | ✅ 实测 142.54 | 0..40（"…meets the runti"） | 缺 40..186 |
| `NBLOG`→`os_log` | 前端 `NativeBridgeMetalFrontend.mm:6934`、`:717-719` | 统一日志（**设备内**） | ❌ 除非 dump Data | 完整（public） | 需 `log-gpu=1` |
| `NMB_LOG_STDERR`→stderr | 前端 `:713`、`:720-721`（`%.140s`） | 看进程的 stderr | ⚠ 只有自己的 daemon 能改 | 0..113 | 缺 member 名 |
| 桥 `eprintln!` 全串 | `NativeMetalObjects.rs:191-196` | 进程 stderr | ⚠ 同上 | 完整 186 | 需 `SHENG_DIAG=1` |
| `timing.log` | `NativeMetalObjects.rs:213-220,239-250` | 缓存目录文件 | 只能 dump Data | 完整（4 KB/行） | 需 `diag=1` |
| `runtime-stderr.log` | 前端 `:6920-6930` | 缓存目录文件 | 只能 dump Data | 完整 | 仅 render server |
| 遥测 `P0/P0b` | 前端 `:7787-7788`（86+86） | klog | ❌ | — | **不可用**：线程在 `if(!device) return nil` 之后才起（`Plugin.mm:747,776-780`） |
| **自家探针** | `package/GpuProbe/DaguGpuProbe.mm` | `/dev/console` + `SetMetadata` | ✅ | 完整、可分段 | **首选** |

插件内组合的拼接上限：render(0..40) ∪ problem(46..186) 仍缺 **40..46**（`"me con"`）；只靠插件永远补不齐。

### A.3 不改框架注入环境变量：四条路

| 路 | 生效机制 | 能注入 | 风险 |
|---|---|---|---|
| boot args | `sysctl kern.bootargs`（`Plugin.mm:116-127`） | `diag=1`→`SHENG_DIAG`、`log-gpu=1`→`SHENG_LOG_GPU`、`tu-debug=`、`dagu-watch=1`、`metal-flow=` | 低（己方仓 `board.toml`） |
| addon 文件通道 | `/private/var/ngpu/*` 由 addon 落盘（`ARCHITECTURE.md:280-296`） | **只有** `tu_debug`（`Plugin.mm:344-347`）与 `debug/*` 门（前端 `:261,754,1760,2416,2639`） | 低，但设不了 `SHENG_DIAG/NMB_LOG_STDERR` |
| launchd plist 覆盖 | 官方 addon 就靠"劫持系统 label"+`StandardErrorPath=/dev/console`（`ARCHITECTURE.md:305-315`） | 任意 env，含 `NMB_LOG_STDERR` | 中高：覆盖 `com.apple.backboardd.plist` 写不全 = 没有 SpringBoard |
| NVRAM 运行时写 | 无用户态路径；`kernel_args` 构建期注入（`build-boot.sh:89-112`） | — | — |

⇒ **`NMB_LOG_STDERR` 没有 boot-arg 入口（前端 `:713`）是唯一缺口**；补法只有 plist 覆盖（风险）或让探针自己当那个进程（推荐）。

### A.4 推荐组合（一次跑机）

1. `kernel_args` += `diag=1 log-gpu=1 dagu-watch=1`（`diag` 同时打开桥的 `eprintln` 全串与 `timing.log`）。
2. 探针改造（`package/GpuProbe/DaguGpuProbe.mm`，~60 行）：`dlopen` 插件 bundle（导出表已核：
   `_native_bridge_metal_open/_nmb_last_error/_native_bridge_metal_first_problem/_native_bridge_metal_telemetry`）
   → 用**自己的可写目录**当 cache 调 `native_bridge_metal_open`（`registryID` 传 0 即可，前端仅用于命名 `:6992`）
   → 读 `nmb_last_error()` 分 64 字节块 `SetMetadata` + 打 `/dev/console`
   → 再自己 `vkGetPhysicalDeviceFeatures2` 打 12 个布尔位（`apiVersion` 需 1.3）。
3. `/dev/console` 与 `text:` 双写：前者不依赖隧道，后者在 klog 里带方法名（`A650Accelerator.cpp:518`）。
4. 收工后 **先** `pull-bootlog.py`（只 `dd` 窗口，不 reboot 我们的内核，窗口不会被 `boot_log_mark_boot` 覆盖）
   **再** `dump-data-store.py` → `rebuild-data-image.py` → `hdiutil attach -readonly` 读 `/private/var`（`timing.log`、`runtime-stderr.log`）。

## B. 验收判据表（floor 通过之后）

| 步 | 期望关键字（klog） | 证据 | 失败先看哪一行 |
|---|---|---|---|
| 0 floor 过 | 同一 pid 的 `type=0x4147` open 的 `methods=[…]` 出现 `CreateQueue/BoAlloc`；或插件 mark `OPEN … 0x41476802` / `0x41476810+i` | `Plugin.mm:747,738`；`A650Accelerator.cpp:353` | 仍 `PUB no device:` / `problem…` ⇒ floor 未过 |
| 1 第二次 open | 同 pid 第二次 `ATTEMPT#N pid=… type=0x4147`，且上一条 `CLOSE … methods=[Unknown,Query,…]` 已含 Query | `:687`、`:141`、`:353` | 若 open 后仍 `calls=11` ⇒ 是缓存目录重试（`Plugin.mm:738`），不是 `vkCreateDevice` |
| 2 CreateQueue | `CreateQueue -> id=1` + `exit  CreateQueue … -> 0x0 Success` | `:544`、`:329` | `exit CreateQueue -> 0x%x` 非 0 ⇒ `:552` 的 `kIOReturnNoSpace`（队列表满） |
| 3 BoAlloc | `bo alloc handle=0x… pa=0x… bytes=0x… live=` + `exit  BoAlloc … -> 0x0 Success` | `A650BoArena.cpp:73` | `-> 0xe00002be`（NoMemory）⇒ 看 `A650BoArena.cpp:36-52` 的连续分配 |
| 4 BoMap | `bo map handle=… iova=… bytes=… blank=0x…` + `exit  BoMap -> 0x0` | `A650BoArena.cpp:133` | map 失败 ⇒ iova 冲突/权限；`trap` 看 SMMU 域 |
| 5 Submit | `enter Submit` + `ib[0] iova=… bytes=… dwords=…` + `exit  Submit … -> 0x0` | `A650Cp.cpp:617` | `fence %u not written (memptrs.fence=0x%x)`（`A650Cp.cpp:542`）⇒ CP 停在第一个 IB |
| 6 WaitFence | `exit  WaitFence … -> 0x0 Success` | `:329`、`A650Cp.cpp:546` | 超时 `0xe00002c2` + 上一条 fence 行；timeout_ns=0 表示只轮询一次 |
| 7 收尾 | `CLOSE how=… calls=N methods=[…CreateQueue,BoAlloc,BoMap,Submit,WaitFence…]` | `:353-357` | `calls` 停在 11 ⇒ 退回 floor |

## C. 「日志总在 ~118 s 结束」的根因

### C.1 实测场次

| 目录 | 末行 ts | `uptime_s` | `rounds` | `state` | 末行内容 |
|---|---|---|---|---|---|
| `boot-embed-20261203-1710/untagged-063155` | 117.6 | 86 | 187 | 2 | `DAGU-DISPLAY P5: prepare_scanout` |
| `boot-probe-20261203-1605/untagged-160727` | 118.2 | 86 | 187 | 2 | `GPU::client Query -> abi=2` |
| `boot-hijack-20261203-1730/untagged-170101` | 118.3 | 86 | 187 | 2 | `[after mount] gpu addon …`（`:160`，首个 open 内） |
| `boot-ent-20261203-1745/untagged-170804` | 118.3 | 86 | 187 | 2 | `SetPriority foreground=1`（`:588`，第 7/11 次调用） |
| `boot-nostk-20261203-1545` | 118.9 | 84 | 187 | 6 | `[boot_log] panic flush: phase 2` |
| `boot-chipid-20261203-1535` | 124.2 | 85 | 185 | 6 | `[boot_log] panic flush: phase 2` |
| `boot-evidence-20261203-1920/untagged-181307` | 867.5 | 943 | 2316 | 2 | 正常系统噪声 |

### C.2 判读四件套（只看这四个字段）

| 字段 | 正常含义 | 异常含义 |
|---|---|---|
| `boot_id` | 每次启动随机（`BootLog.cpp:170-180` 写 state=1/rounds=0） | **变了 = 设备重启过**，上一轮证据已被覆盖 |
| `state` | 2=正常提交；1=本次启动还没提交过 round；5/6=panic 落盘（`:278-289,349`）；3=写失败 | 1/rounds=0 ⇒ 你抓到的是"新 boot 的空窗口" |
| `uptime_s` vs 末行 ts | Δ=ts−up 稳定在 **+32~+39 s**（writer 启动偏移，12 份样本实测 31.6~39.3） | Δ<0 ⇒ writer 比最后一行更新（活着但静默：evidence 那轮 Δ=−75.5）；Δ 突增/`rounds` 不随 up 走 ⇒ writer 被卡 |
| `rounds` | ≈ `uptime_s/0.4`（`LogPeriodMs=400`，`BootLog.cpp:47`） | 明显偏小 ⇒ 该段循环被阻塞 |

**是否需要更硬的"还活着"证据**：`dagu-watch=1` 每 5 s 打 `[dagu] beat t=%llu rounds=%u`（`BootLog.cpp:203-210`）——
数据行停止后心跳还在 ⇒ 内核活着、只是不打印；心跳同步停止 ⇒ 机器停了。

### C.3 结论

- 118 s 那批**不是抓早了**：`state=2`（最后一轮完整落盘）+ Δ 正常 + 最后一行落在插件首个 0x4147 open 的**方法序列中间**
  ⇒ 机器在那一刻停住/被复位；同窗两例 panic 为旁证。118 s 只是"插件首次 open 的时刻"（`A650Accelerator.cpp:159` 注释亦记 ~117 s）。
- 是否"重启"只能靠 `boot_id`：同一次跑机里 `boot-probe-20261203-1605` 的两个目录 boot_id = `573708437` / `609190984`
  ⇒ 两次拉取之间设备确实重启过，旧窗口被覆盖——这正是"证据一次次消失"的机制。
- 单次拉取**原理上无法**区分"抓早/静默/停住"，必须靠 C.2 四件套 + 心跳；想让一次跑机自证，见 C.4。

### C.4 下次跑机自证法

1. 开 `dagu-watch=1`；2. 首次 `type=0x4147` 出现后再等 ≥60 s（且要求 ≥2 个 pid）；
3. 拉取后立刻比对 `header.txt` 的 `boot_id` 与上一次；4. 60 s 后再 dump 一次同一窗口：
   同一 boot_id 且内容变多 ⇒ 上次是抓早了；内容不变 ⇒ 设备已停；boot_id 变 ⇒ 中间重启过。
5. 顺手补 `read-sheng-log.py`：现在它只打印 uptime/rounds/bytes（`:158`），不解 `0x7fff` 文本流、不报 `state`
   ⇒ **把 0x7fff/0x7ffe 文本与 0xC000/0x8000 遥测行解码加进去**，并强制打印 `state/boot_id/Δ`（本报告的 2 行文本就是手工解出来的）。

## D. 回归清单（每次改驱动必跑的最小集）

| # | 项 | 命令/文件 | 判据 |
|---|---|---|---|
| 1 | host 测试 | `sh package/Gpu/tests/run-host-tests.sh` | 末尾 `gpu-host-tests` 全 PASS，exit 0 |
| 2 | 构建（含 verify） | `GPU_ADDON=<gpuaddon.bin> CLANG_BIN=/opt/local/libexec/llvm-20/bin _work/tools/build/build-all.sh kernel-boot` | exit 0；`verify` 段不得报缺 `[ui]`/信任缓存（`build-all.sh:143-149`、`verify-boot-artifacts.py`） |
| 3 | config 新鲜度 | 构建期自动 `config-freshness.py`（`build-all.sh:59-63`） | 报 stale 就先跑 `defconfig-dagu.sh`，禁止带旧 `.config` 出镜像 |
| 4 | 产物 sha256 | `shasum -a 256 out/dagu/…/kernel.macho payload/payload.img boot/boot.img`＋归档 `../gen/img/boot*.img` | 与改前逐项比对；只应出现预期的 kernel/boot 变化 |
| 5 | 官方仓干净 | `git -C ../UniXNU status` | 必须为空（铁律 1）；bridge 补丁改动另跑 `build-adreno-metal-bridge.py --check-only` |
| 6 | 真机判据 | 本报告 B 表 0→6 + C.2 四件套 | 出现 `CreateQueue -> id=` 即 floor 已过；`state≠2` 或 Δ 异常先查 C |
| 7 | 证据归档 | `gen/bootlog/<tag>/` + `header.txt` + 解码文本 + 手工解码的 `0x7fff` 行 | 一次跑机一份目录；`boot_id` 记入 `_work/modules/gpu/status.md` |

> 注：本仓 `build-all.sh` 的 `package` 目标指 `UniXNU.efi`，驱动改动落在内核 archives ⇒ 用 `kernel-boot` 是正确的（`build-all.sh:194`）。
