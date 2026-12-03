# 插件 / 桥接「进度打点」完全解码 + 设备建出后零调用就 close 的定位

> **只读分析，不修改被跟踪文件，不跑构建。**
> 证据标签：`code_fact` = 我读到的行（语料或源码）；`inference` = 由这些行推出的因果，不当作事实；读不到或无法判定的写 **未确认**。
> 全文不用“可能/应该是”。

## 0. 语料与源码边界

### 0.1 语料（`code_fact`）

| 简称 | 文件 | 行数 | 覆盖时间 |
|---|---|---|---|
| **F6** | `gen/bootlog/boot-fl06-20261204-0510/untagged-051557/msgbuf.txt` | 3281 | 52.143 – 256.6 s |
| **F5** | `gen/bootlog/boot-fl05-20261204-0445/untagged-042729/msgbuf.txt` | 3932 | 至 260.1 s |
| **F3** | `gen/bootlog/boot-fl03-20261204-0410/untagged-035103/msgbuf.txt` | 4603 | 至 250.9 s |

源码根：`UniXNU/drivers/AdrenoMetal/`（插件 + 桥接，官方树）、`UniXNU-dagu/package/Gpu/service/`（我方内核驱动）。

### 0.2 语料的三类损失（`code_fact`，读结论前必须知道）

1. **丢行**：一次设备创建在驱动侧 `calls=` 是 51–63，但 F6 里 pid=58 的 `open#5` 全程只留下约 15 条业务行。F6:1943（`OPEN #5`）到 F6:2126（`0x6814`）之间是 **18 s 空洞**，驱动业务行缺失。
2. **行被拼接**：多条不同进程的 kprintf 被写在同一行（例 F6:2601 `/usr/libexec/backboardd[166] ==> backboardd[I GPU::life] …ATTEMPT#29 pid=132`），一条物理行里有两个进程的事件。
3. **时间戳损坏**：出现 7 位小数时间戳（F6:1967 `[ 147.1002234]`、F5:3331 `[247.1009441]`），说明该行是环缓冲跨界拼接的。

⇒ 本报告所有「时间→事件」结论都用**同一 pid 的驱动业务行**闭合，不用行内拼接片段。

### 0.3 源码版本指纹（`code_fact`，这决定了哪些结论能跨镜像用）

每条驱动日志都带 `文件:行`，因此可以用行号给镜像里的驱动源码打指纹：

| 日志点 | F3 | F5 | F6 | 当前工作树 |
|---|---|---|---|---|
| `run() exit` | `A650UserClient.cpp:240` | `:246` | `:246` | **:246** |
| `noteClose() CLOSE` | `:272` | `:278` | `:278` | **:278** |
| `executeMethod`/`externalMethod` | `:583/:585` | `:590/:592` | `:590/:592` | **:590/:592** |
| `Alloc() alloc` | `A650BoArena.cpp:75` | `:75` | `:93` | **:93** |
| `Map() map` | `:182` | `:182` | `:399` | **:399** |
| `map refused` | — | — | `:350` | **:350** |
| `ReleaseAllFor()` | `:220` | `:234` | `:452` | **:452** |

- `code_fact`：**F6 的驱动与当前工作树逐行对齐**（`A650BoArena.cpp:93/350/399/452/499`、`A650UserClient.cpp:246/278/326/336/451/529/546/590/592` 全部命中）。
- `code_fact`：**F5 / F3 是更旧的驱动构建**（`Alloc` 在 `:75`、`ReleaseAllFor` 在 `:234/:220`、`Map` 在 `:182`），其中 `:75` 那一版**没有** `AllocFragmented` 慢路径（当前树 `A650BoArena.cpp:62`）。
- `inference`：因此「6 MiB 连续物理分配失败」这条在 F3/F5 成立、在 F6 不成立（见 §5.2），这正好与任务说明里「fl06 证明 6 MiB 走快路径成功」的排除一致——**排除只对 F6 有效，不能搬到 F5/F3**。

---

## 1. 打点机制（`code_fact`）

`UniXNU/drivers/AdrenoMetal/NativeAdrenoUserTest.h:47-52`：

```c
// Progress marker: an IOServiceOpen with type 0x4147<value>. The driver counts it and refuses it, so it needs no selector, no
// mapping and no connection, and survives a sandbox that admits nothing else or a crash after it.
void mark(uint32_t value) {
    unsigned c = 0;
    if (openFn && port && openFn(port, mach_task_self(), 0x41470000u | (value & 0xffff), &c) == 0 && c && closeFn) closeFn(c);
}
```

- **type = `0x41470000 | value`**，`value` 取低 16 位 ⇒ 一次打点 = 一次 `IOServiceOpen` + 立刻 `IOServiceClose`。
- **静默条件（关键）**：`if (openFn && port && …)`。`port` 一旦失效（服务端口被回收），`mark()` **一次调用都不发、一条日志都不留、不返回错误** —— 打点会整体消失。这是全套打点唯一的静默失效模式。
- 驱动侧对这些 type **无任何语义处理**：`A650UserClient.cpp:86` 只打 `OPEN pid=… type=0x%x plugin=%d …`；`:93` 只在 `openIndex_>=2 && type==0x4147` 时打一条横幅；`:98` 在 `type!=0x4147` 时打 `non-plugin type`。`type_` 之后不再参与任何分支。

### 1.1 插件自己写的对照注释（`code_fact`）

`NativeAdrenoMetalPlugin.mm:96`：

```
// Progress markers 0x68xx (GPU6): 6800 entered, 6801 Turnip found, 6802 device made,
// 6803 returned to the discovery, 68f1 no Turnip, 68f2 no device.
```

这是全仓库唯一一处成文的 0x68xx 图例，且与源码逐条一致（见 §2）。

---

## 2. 完整打点对照表

### 2.1 本次三份语料里**实际出现**的全部 `0x4147xxxx` 值（`code_fact`）

```
F6: 6800 6801 6802 6803 6814 6a3f 7fff 702d 7064 7065 706e 706f 7076
F5: 6800 6801 6802 6803 6814 68f2 6a3f 7fff 7020 702d 703a 7042 7050 7055 7056
    7061 7062 7063 7064 7065 7068 7069 706b 706c 706d 706e 706f 7072 7073 7074 7075 7076
F3: 6800 6801 6802 6803 6814 68f2 6a3f 7fff 7020 702d 703a 7041 7042 7044 7045 7046 7049
    704c 704e 704f 7050 7052 7054 7055 7056 705a 705f 7061 7062 7063 7064 7065 7068 7069
    706b 706c 706d 706e 706f 7072 7073 7074 7075 7076 707d 707e
```

⇒ 三份语料加起来，**非文本打点只有 8 个值**：`0x6800 0x6801 0x6802 0x6803 0x6814 0x68f2 0x6a3f`，加文本流起行 `0x7fff` 与字符 `0x70xx`。**没有出现任何一个别的打点值**。

### 2.2 表 A · 发布路径（`namespace publish`，GPU6 通道 `0x68xx`）

| value | 源码位置 | 含义 | 何时打印 | 本次实测 |
|---|---|---|---|---|
| `0x6800` | `NativeAdrenoMetalPlugin.mm:589` | `makeGpu(port)` 成功，进入发布路径 | `makeGpu` 返回非空后第一句 | **有**（16 个进程） |
| `0x68f1` | `NativeAdrenoMetalPlugin.mm:591` | 找不到 / 读不到 `libvulkan_freedreno.dylib` | `turnip::libraryPath()` 或 `access(R_OK)` 失败 | **无**（一次都没有） |
| `0x6801` | `NativeAdrenoMetalPlugin.mm:592` | Turnip 库可读 | 上一条通过后 | **有**（与 6800 同数） |
| `0x6A00 \| bits` | `NativeAdrenoMetalPlugin.mm:619` | 渲染服务的帧缓冲能力位：bit0 `CAEnableDeepFramebuffer` 存在、bit1 它是 CFBoolean 且为 false、bit2 MobileGestalt 深帧缓冲答案为 true、bit3 该答案存在、bit4 压缩能力字典存在、bit5 进程非 root | `CFPreferencesCopyAppValue` + `MGCopyAnswer` 探测之后 | **有：唯一值 `0x6a3f`（bits=0x3f，即 6 位全置）** |
| `0x6810 + i` | `NativeAdrenoMetalPlugin.mm:738` | **第 i 个候选缓存目录建出了设备**（i∈{0..6}） | 循环里 `device != nil` 时 | **有：只有 `0x6814` ⇒ i=4** |
| `0x68f2` | `NativeAdrenoMetalPlugin.mm:741` | **所有候选都没建出设备** | `for` 循环结束且 `device==nil` | **有**（F3 pid=235、F5 pid=237） |
| `0x6802` | `NativeAdrenoMetalPlugin.mm:747` | 设备已建（`device != nil` 已确认） | `0x68f2` 分支之后 | **有**（与 6814 同数） |
| `0x68f3` | `NativeAdrenoMetalPlugin.mm:787` | 扫描输出线程里 `serveScanout` 抛 NSException | 仅在异常时 | **无** |
| `0x6803` | `NativeAdrenoMetalPlugin.mm:838` | **设备已返回给 Metal 发现流程**（本函数最后一处打点） | `return device;` 前一句 | **有**（与 6802 同数，30 次） |

`0x6810+i` 只观测到 i=4 一个值（`code_fact`：三份语料 `0x6815/0x6816` 计数为 0）⇒ `gFillsSystemCache` 恒为 false（`i==6` 才为 true）。

### 2.3 表 B · 同一函数里其它条件打点

| value | 源码位置 | 含义 | 何时打印 | 本次实测 |
|---|---|---|---|---|
| `0x6C00 \| n`（n 饱和到 0xfe，拒绝为 0x6Cff） | `NativeAdrenoMetalPlugin.mm:729` | 从 `NativeAdrenoMetal.m2vpack` 导入的管线包文件数 | 只有 `requestedPath("NativeAdrenoMetal.m2vpack", …)` 命中才走 | **无**（包文件不存在） |
| `0x6E01 / 0x6EF1` | `NativeAdrenoMetalPlugin.mm:645` | 写 QuartzCore float 选项 21（EDR headroom）成功/失败 | `#if defined(__arm64e__) && !TARGET_OS_OSX`（`:623`,`:640`）且 `dlsym("CARenderServerStart")` 非空 | **无** |
| `0x6E02 / 0x6EF2` | `:646` | 同上，选项 81（FP16 阈值） | 同上 | **无** |
| `0x6E03 / 0x6EF3` | `:648` | 同上，`_ca_debug_options+156`（EDR mirroring） | 同上 | **无** |
| `0x6E40 / 0x6E41 / 0x6E42 / 0x6E50+i` | `:136-152`（`patchFramebufferBranch`） | 帧缓冲分支补丁：不可读 / 指令不符 / 已打补丁 / 各阶段失败 | `fb-bgra=1` 且 `getprogname()=="backboardd"` | **无** |
| `0x6E20 \| bits` | `NativeAdrenoMetalPlugin.mm:667` | 30 s 后回读：bit0 headroom==1、bit1 threshold>1、bit2 CA_FORCE_FP16、bit3 CA_ALLOW_EDR_MIRRORING、bit4 设备虚拟化字节 | 同上 `arm64e` 块里的 30 s 读线程 | **无** |
| `0xC000 \| row` | `:192`, `:203` | 遥测表：第 row 行开始 / 清行 | `getenv("SHENG_DIAG")` 才起 `streamTelemetry` | **无** |
| `0x8000 \| (a<<7) \| b` | `:196` | 遥测表：追加两个字符 | 同上 | **无** |

### 2.4 表 C · 文本流（GPU8，`streamText`）

| value | 源码位置 | 含义 |
|---|---|---|
| `0x7fff` | `NativeAdrenoUserTest.h:189` | 文本行起（`streamText`） |
| `0x7000 \| ch` | `NativeAdrenoUserTest.h:190` | 该行第 i 个字符，**运行时算出来的**（`0x7000 \| (uint8_t)text[i]`，上限 63 字符） |

`0x7ffe`（`streamText7`，GPU7 通道，`NativeAdrenoUserTest.h:197`）在**三份语料里计数都是 0**（`code_fact`）⇒ 本轮所有文本都走 `streamText`，没有走 `streamText7`。

### 2.5 表 D · 其它通道的完整打点清单（本轮全部未出现，列出以证明「对齐」）

| 通道 | value | 源码位置 | 含义 |
|---|---|---|---|
| `bridgephase` 自检 | `0x6500` | `NativeMetalBridgePhase.h:145` | 自检线程启动 |
| | `0x65fd` | `:160` | `pthread_create` 失败，自检没起来 |
| | `0x6501`–`0x6506`, `0x650f` | `bridge/NativeMetalBridge.rs:393/398/403/408/413/419/424` | 桥接自检 7 步 |
| | `0x65f0 / 0x65f1` | `NativeMetalBridgePhase.h:187` | 自检通过 / 失败 |
| 前端检查 | `0x6600` | `NativeMetalBridgePhase.h:45` | 前端检查开始（`native_bridge_metal_open` 前） |
| | `0x6601`–`0x660b`, `0x660f` | `bridge/FrontendChecks.h:112/141/158/176/206/236/255/274/303/331/385/456` | 各检查步 |
| | `0x66f0 / 0x66f1` | `NativeMetalBridgePhase.h:188` | 前端检查通过 / 失败 |
| 扫描输出 | `0x6700` | `NativeMetalBridgePhase.h:103` | `serveScanout` 第一句（`sleep(3)` 之后） |
| | `0x6701 / 0x6702` | `:107 / :110` | 握手探测 / 探测通过 |
| | `0x6710`–`0x6715` | `GpuScanoutClient.h:47/49/54/56/61/64` | `open()` 六个阶段 |
| | `0x6720` | `GpuScanoutClient.h:74` | 第一次等待 |
| | `0x6730 / 0x6731` | `GpuScanoutClient.h:89/103` | 有帧 / GPU 拷贝返回 |
| 缓存导出 | `0x6900 / 0x6901 / 0x6902` | `CacheExport.h:279/284/327` | 开始 / 连上 / 一次导出完成 |
| | `0x69f0 / 0x69f1 / 0x69f2 / 0x69f3 / 0x69f4` | `CacheExport.h:282/283/325/324/298` | 无连接 / 无 selector / 读回不一致 / 发送失败 / 超上限 |
| | `0x6B00 \| MiB` | `CacheExport.h:328` | 导出体积（MiB，饱和 0xff） |
| Turnip 冒烟 | `0x6000` | `NativeAdrenoUserTest.h:562` | Turnip 阶段开始 |
| | `0x6001`–`0x600b` | `NativeTurnipSmoke.h:444/449/467/482/506/161/166/167/169/540` | 库/入口/实例/物理设备/设备/命令/缓冲/提交/栅栏/校验/销毁 |
| | `0x6100`–`0x6104`, `0x61f0\|s` | `NativeTurnipSmoke.h:182/211/239/241/245/190` | 计算测试 |
| | `0x6200`–`0x6204`, `0x62f0\|s` | `NativeTurnipSmoke.h:261/372/395/397/408/271` | 渲染测试 |
| | `0x6f00\|stage`, `0x6e00\|(-VkResult)` | `NativeTurnipSmoke.h:428/429` | 失败阶段 / 失败码 |
| | `0x6fff / 0x6ffe` | `NativeAdrenoUserTest.h:569` | Turnip 全通过 / 有失败 |
| 用户态 GPU 测试 | `0x6001`…`0x600b` 等 | `NativeAdrenoUserTest.h`（另有 `0x1000\|sel`、`0x2000/0x2001`、`0x3000\|…`、`0x4000\|err`、`0x4f01`、`0x5000\|n`、`0x6a00\|p`、`0x6b00\|t`、`0x6c00\|tag`、`0x6d00\|v`、`0x6e01/0x6e02/0x6e03`、`0x6f80\|p`、`0x6fa0`） | 见该文件 `:121/262/385/406/438/443/465/475/510/515/594/601/613` |

- `code_fact`：表 D 里的值在三份语料里**一个都没有出现**。
- `inference`：这与源码完全自洽——`bridgephase` 只在 `gAfterTurnip` 路径被赋值为 `bridgephase::run`（`NativeAdrenoMetalPlugin.mm:896`），而 `publish` 路径从不设置 `gAfterTurnip`（该字段定义在 `NativeAdrenoUserTest.h:556`，唯一赋值点就是 `NativeAdrenoMetalPlugin.mm:896`）；`CacheExport` 需要 bundle 旁有 `NativeAdrenoMetal.cacheexport` 文件；`streamTelemetry` 需要 `SHENG_DIAG`。因此**发布路径上能被点亮的打点，只有表 A 的 8 个值 + 文本流**——这就是三份语料实际看到的东西，一一对上。

### 2.6 「源码中未找到该值」的核查结论（`code_fact`）

逐值反查，**观测到的每个值都能在源码里找到常量或生成它的表达式**：

| 观测值 | 源码 | 是常量还是运行时算 |
|---|---|---|
| `0x6800/0x6801/0x6802/0x6803/0x68f2` | `NativeAdrenoMetalPlugin.mm:589/592/747/838/741` | 常量 |
| `0x6814` | `NativeAdrenoMetalPlugin.mm:738` `0x6810 + i`，i=4 | **运行时算**（候选序号） |
| `0x6a3f` | `NativeAdrenoMetalPlugin.mm:619` `0x6A00 \| bits`，bits=0x3f | **运行时算**（能力位） |
| `0x7fff` | `NativeAdrenoUserTest.h:189` | 常量 |
| `0x70xx` | `NativeAdrenoUserTest.h:190` `0x7000 \| (uint8_t)text[i]` | **运行时算**（逐个字符） |

⇒ **不存在「插件版本与源码不一致」的证据**：F6 的驱动行号与当前树逐行命中（§0.3），插件打点常量也全部命中。唯一与当前树不一致的是 **F5/F3 的内核驱动更旧**（`A650BoArena.cpp` 行号不同），这影响 §5.2 的 NoMemory 归因，不影响打点表。

---

## 3. 按进程还原打点序列

> **只取该 pid 自己的 `OPEN pid=N type=…` 行**（驱动对每次打点都打 `OPEN`/`CLOSE` 两行，且都带 pid）。文本流已解码附在表后。

### 3.1 F6（fl06）

| pid | 进程 | 打点序列（值@时间） | 真实 0x4147 打开（calls） | 最后打点 | 最后打点→设备连接 CLOSE |
|---|---|---|---|---|---|
| 58 | backboardd | `6800@145.430 → 6801@146.430 → 6a3f@146.647 → 6814@165.460 → 6802@165.649 → 6803@165.806` | open#4=11, open#5=**53** | **0x6803** `NativeAdrenoMetalPlugin.mm:838` | **3.931 s**（CLOSE@169.737，life=22456.7 ms） |
| 128 | backboardd | `6800@173.607 → 6801@173.758 → 6a3f@174.855 → 6814@196.038 → 6802@196.239 → 6803@196.408` | open#4=11, open#5=**63** | **0x6803** | **5.740 s**（CLOSE@202.149，life=26781.6 ms） |
| 166 | backboardd | `6800@205.050 → 6801@205.252 → 6a3f@205.428 → 6814@226.413 → 6802@226.699 → 6803@226.877` | open#4=11, open#5=**61** | **0x6803** | **2.671 s**（CLOSE@229.549，life=23632.6 ms） |
| 200 | backboardd | `6800@233.591 → 6801@233.744 → 6a3f@233.888 → 6814@239.278 → 6802@239.489 → 6803@239.657` | open#4=11, open#5=**53** | **0x6803** | **2.204 s**（CLOSE@241.860，life=7533.7 ms） |
| 213 | backboardd | `6800@244.494 → 6801@244.653 → 6a3f@244.809 → 6814@249.431 → 6802@249.633 → 6803@249.786` | open#4=11, open#5=**57** | **0x6803** | **3.096 s**（CLOSE@252.882，life=7612.3 ms） |
| 224 | backboardd | `6800@255.231 → 6801@255.382 → 6a3f@255.532`（日志在此结束） | open#4=11 | `0x6a3f` `:619` | 未记录到 CLOSE |
| 29, 132, 171, 205, 212 | mediaserverd / 客户端 | **无任何 0x68xx**；只有 `0x7fff`+字符流 | 0x4147 若干（calls=0） | 文本流 | — |

F6 文本流解码（`0x7fff` + 逐字符）：

```
pid=29  @161.520  "no-dev"      ← 被丢行截断
pid=132 @195.191  "no-"
pid=171 @221.787  "n"
pid=205 @241.615  ""
```

### 3.2 F5（fl05）

| pid | 打点序列 | 真实打开（calls） | 最后打点 | 最后打点→CLOSE |
|---|---|---|---|---|
| 58 | `6800@127.154 → 6801@127.296 → 6a3f@127.440 → 6814@171.590 → 6802@171.826 → 6803@171.993` | #4=11, #5=59 | `0x6803` | **10.509 s**（life=54571.9 ms） |
| 166 | `6800@183.121 → … → 6814@205.727 → 6802@205.957 → 6803@206.106` | #4=11, #5=53 | `0x6803` | **3.932 s**（life=26094.9 ms） |
| 205 | `6800@212.465 → … → 6814@216.504 → 6802@216.728 → 6803@216.884` | #4=11, #5=53 | `0x6803` | **2.125 s**（life=5769.2 ms） |
| 218 | `6800@224.346 → … → 6814@228.155 → 6802@228.367 → 6803@228.513` | #4=11, #5=61 | `0x6803` | **4.107 s**（life=7533.6 ms） |
| 230 | `6800@234.645 → … → 6814@237.915 → 6802@238.076 → 6803@238.240` | #4=11, #5=61 | `0x6803` | **2.298 s**（life=5118.2 ms） |
| **237** | `6800@245.459 → 6801@245.619 → 6a3f@245.769 → **68f2@248.474**` + 文本流 | #4=11, #5=**27**, #6=11, #7=**27** | **`0x68f2`** `:741` | —— （它从没建出设备） |
| 29, 150, 168, 201 | 无 0x68xx | — | 文本流 | — |

F5 文本流解码：

```
pid=29  @144.172  "no-device Vulka"                                      ← 被丢行截断
pid=168 @204.508  ""
pid=237 @248.637  "PUB no device: no bundled Vulkan device meets the runti"
```

### 3.3 F3（fl03）

| pid | 打点序列 | 真实打开（calls） | 最后打点 | 最后打点→CLOSE |
|---|---|---|---|---|
| 58 | `6800@119.415 → 6801@119.526 → 6a3f@119.640 → 6814@137.359 → 6802@137.529 → 6803@137.692` | #4=11, #5=51 | `0x6803` | **5.068 s**（life=21343.7 ms） |
| 126 | `6800@144.295 → … → 6814@168.186 → 6802@168.346 → 6803@168.516` | #4=11, #5=59 | `0x6803` | **7.253 s**（life=30691.6 ms） |
| 167 | `6800@176.566 → … → 6814@189.271 → 6802@189.456 → 6803@189.629` | #4=11, #5=57 | `0x6803` | **8.958 s**（life=20718.4 ms） |
| 198 | `6800@200.656 → … → 6814@208.289 → 6802@208.462 → 6803@208.626` | #4=11, #5=61 | `0x6803` | **4.232 s**（life=11335.3 ms） |
| 214 | `6800@213.923 → … → 6814@218.924 → 6802@219.082 → 6803@219.241` | #4=11, #5=55 | `0x6803` | **2.168 s**（life=6685.7 ms） |
| 224 | `6800@224.328 → … → 6814@225.892 → 6802@226.090 → 6803@226.347` | #4=11, #5=63 | `0x6803` | **2.418 s**（life=3664.9 ms） |
| **235** | `6800@235.271 → 6801@235.423 → 6a3f@235.574 → **68f2@239.639**` + 文本流 | #4=11, #5=**27**, #6=11, #7=**27** | **`0x68f2`** `:741` | —— |
| 29, 150, 201, 230 | 无 0x68xx | — | 文本流 | — |

F3 文本流解码：

```
pid=29  @142.982  "n"
pid=230 @253.807  "no-device Vulkan devices: Vu~ROR_INITIALIZATION_FAILED }"
pid=235 @239.793  "PUB no device: no bundled Vulkan device meets the runti"
```

> `pid=230` 这条是本轮**唯一一条带出底层原因的客户端文本**：`clientFailure`（`NativeAdrenoMetalPlugin.mm:209-221`，折叠在 `:217`）把长原因折叠成 `%.18s~%s`（前 18 字符 + `~` + 末 27 字符）。`"Vulkan devices: Vu"`（18）+ `~` + `"ROR_INITIALIZATION_FAILED }"`（27）⇒ 原文末 27 字符是 `VK_ERROR_INITIALIZATION_FAILED }`，即 `NativeMetalBridge.rs:150` 的 `format!("Vulkan devices: {e:?}")`，失败点是 **`instance.physical_devices()` 返回 `VK_ERROR_INITIALIZATION_FAILED`**（`code_fact` 对齐长度；`inference` 该字符串由 metal2vulkan 的 error Debug 形式给出）。

---

## 4. 「最后一处打点」在源码里的下一条语句

### 4.1 建出设备的那批（最后打点 = `0x6803`）

`NativeAdrenoMetalPlugin.mm:838-845`（`code_fact`）：

```c
838:        gpu->mark(0x6803);
839: #if TARGET_OS_OSX
840:        iogpu::install(device, port);
841:        quartzCoreBundleReport();
842: #endif
843:        return device;
844:    }
845: }
```

- 下一句 `#if TARGET_OS_OSX` 块**在 iPadOS 镜像上不成立**（镜像里渲染服务是 `backboardd`，`NativeRenderServer.h:12-14`；`NativeRenderServer.h:16-18` 用 `getprogname()==NATIVE_RENDER_SERVER` 判定）。
- 因此 **`0x6803` 之后的第一条可执行语句就是 `return device;`（`:843`）**，`publish::deviceForPort()` 返回，`-initWithAcceleratorPort:` 在 `:862` `return publish::deviceForPort(port);` 把它交回 Metal 发现流程。
- **`publish()` 里 `0x6803` 之后再也不打任何点**（`:839-843` 无 `mark`）。所以「设备建出之后的整段行为」在这套打点里是**盲区**。

在建出设备之后、仍属于插件自己的执行体只有四个线程，全部在 `0x6803` **之前**创建（`code_fact`）：

| 线程 | 创建点 | 首个打点 | 前置条件 | 静默失败 |
|---|---|---|---|---|
| 遥测 | `:779` | `0xC000\|row` `:192` | `getenv("SHENG_DIAG")` | `pthread_create` 返回值被丢弃 |
| 扫描输出 | `:781-790` | `0x6700` `NativeMetalBridgePhase.h:103`，且先 `sleep(3)`（`:783`） | 端口仍可用；`serveScanout` 用**另一个** type `0x4148` 连接（`:104`） | `pthread_create` 返回值被丢弃；端口失效则 `0x6700` 静默不发（`mark()` 的 `if (openFn && port …)`） |
| 缓存导出 | `:797-800` | `0x6900` `CacheExport.h:279` | bundle 旁有 `NativeAdrenoMetal.cacheexport` | `pthread_create` 返回值被丢弃 |
| 预编译 | `:806-813` | 无打点 | 非 `gpu-prime=0` | `pthread_create` 返回值被丢弃；`prime::run` 全程无打点 |
| GMEM 色序测试 | `:818-836` | 无打点（走 GPU trace） | `swaptest=1` 且是渲染服务 | `pthread_create` 返回值被丢弃 |

⇒ **「设备建出之后还能看到什么」完全取决于扫描输出线程能不能在 3 s 后把 `0x6700` 发出去**。三份语料里 `0x6700` 计数是 **0**（§2.1），说明这 16 次设备发布中没有一次走到 `serveScanout` 的第一句。

### 4.2 没建出设备的那批（最后打点 = `0x68f2`）

`NativeAdrenoMetalPlugin.mm:740-745`（`code_fact`）：

```c
740:        if (!device) {
741:            gpu->mark(0x68f2);
742:            char text[64];
743:            snprintf(text, sizeof text, "PUB no device: %.40s", nmb_last_error());
744:            streamText(*gpu, text);
745:            return nil;
746:        }
```

- 下一条语句是 `streamText`：**先 `0x7fff`，再逐字符 `0x7000|ch`**（`NativeAdrenoUserTest.h:187-192`），然后 `return nil`。
- 语料逐字对上（`code_fact`）：F5:3346 `0x414768f2` = `0x68f2` 那次 open；F5:3355 `0x41477fff` = `0x7fff` 起行；之后 54 个 `0x70xx`。`"PUB no device: "` 是 15 字符 + `%.40s` 截 40 字符 = 55 字符，`streamText` 上限 63 ⇒ 正好停在 `runti`（实测 54 字符，最后一个是 `i`）。

### 4.3 哪些前置条件会静默失败

| 前置条件 | 代码 | 失败表现 | 证据 |
|---|---|---|---|
| `Gpu::port` 仍有效 | `NativeAdrenoUserTest.h:51` | **打点全部消失，无任何日志** | `:51` 的 `if (openFn && port && …)` |
| `pthread_create`（4 处） | `NativeAdrenoMetalPlugin.mm:779/781/797/806` | 线程不起，无打点无日志 | 返回值全部被丢弃 |
| 缓存目录可写 | `NativeAdrenoMetalPlugin.mm:719` | `access(W_OK)!=0` → `continue`，**本候选不打任何点** | F3:3328 / F5:3342 的 `deny(1) file-write-create /private/var/tmp/m2v` |
| 插件包旁有可选文件 | `:729/795` | 文件不存在则不导入、不导出，无打点 | `requestedPath()` 只在 `access(R_OK)==0` 时返回 true |
| `-initWithAcceleratorPort:` 只试一次 | `:338-343`（`static bool tried`，在做事**之前**置 true） | 同一进程第二次调用**直接返回缓存的 nil，不打任何点** | `:341` `if (tried) return device;` |
| `nmb_last_error()` 的 40 字符截断 | `:743` | 真实原因进不了日志 | 三份语料都只看到 `…meets the runti` |

---

## 5. 两类进程：建出设备 vs 建不出设备

### 5.1 打点序列差异（`code_fact`）

| | 建出设备（`0x6814+0x6802+0x6803`） | 建不出设备（`0x68f2`） |
|---|---|---|
| 打点序列 | `6800 → 6801 → 6a3f → 6814 → 6802 → 6803`（6 个） | `6800 → 6801 → 6a3f → 68f2`（4 个）+ 文本流 |
| 真实 `0x4147` 打开 | 2 次：11 calls 失败、**第 2 次成功**（calls 51–63） | **4 次**：11 → 27 → 11 → 27 calls，全失败 |
| 结尾 | `0x6803` 之后 `return device` | `0x68f2` 之后 `streamText` + `return nil` |
| 进程结局 | 全部在 `0x6803` 后 1.4–2.0 s 死亡（§6） | `publish` 返回 nil；该 backboardd 之后被重启（F5: 245.0 起 pid=237，F3: 235.3 起 pid=235） |
| 出现次数 | F6: 5（pid 58/128/166/200/213）+ 1 未完成（224）；F5: 5（58/166/205/218/230）；F3: 6（58/126/167/198/214/224） | F5: 1（pid 237）；F3: 1（pid 235）；F6: **0** |

### 5.2 4 次打开分别对应哪个候选目录（`code_fact` + 算术闭合）

发布路径的候选顺序是 `static const unsigned order[] = {6, 5, 4, 0, 1, 2, 3};`（`NativeAdrenoMetalPlugin.mm:712`），`i==6` 只在 `TARGET_OS_OSX` 下被填（`:707-711` 在 `#if TARGET_OS_OSX` 内）⇒ iPadOS 上 i=6 恒为空被跳过。

候选填法（`:690-706`）：`c[0]=_CS_DARWIN_USER_CACHE_DIR/com.apple.metal/`、`c[1]=_CS_DARWIN_USER_TEMP_DIR`、`c[2]="/tmp/"`、`c[3]="/private/var/tmp/"`、`c[4]=<pw_dir>/Library/Caches/com.apple.backboardd`、`c[5]=sharedShaderCacheDirectory()`；`i<5` 时追加 `"m2v"`（`:717`）。

- 建出设备的进程：只有 2 次真实打开 ⇒ **i=5 打开失败（11 calls），i=4 打开成功（`0x6814`）**，`break` 出循环，i=0/1/2/3 根本没试（`code_fact`：`:714` `if (device) break;`）。
- 建不出设备的进程：4 次真实打开 ⇒ `i=5`(11) → `i=4`(27) → `i=0`(11) → `i=1`(27)，然后 i=2、i=3 被 `access(W_OK)` 跳过，循环结束打 `0x68f2`。
- **跳过 i=2/i=3 的直接证据**（`code_fact`）：
  - F3:3328 `Sandbox: backboardd(235) deny(1) file-write-create /private/var/tmp/m2v` @239.588 —— 距 `0x68f2`（F3:3330 @239.639）**51 ms**；
  - F5:3342 `Sandbox: backboardd(237) deny(1) file-write-create /private/var/tmp/m2v` @248.343 —— 距 `0x68f2`（F5:3346 @248.474）**131 ms**。
  - `/tmp` 在 Darwin 上是 `/private/var/tmp` 的同一目录，两次 mkdir 内容相同，sandbox 合并成一条报告（同文件里可见 `N duplicate reports` 合并计数）。
- `inference`：`i=5` / `i=0` 在分配 BO **之前**就失败（11 calls），`i=4` / `i=1` 走到分配 BO 之后才失败（27 calls）。11 calls 的构成可从 F5:3246-3250 逐条读出：`Query`、`DeviceInfo`、`SetPriority`、`GetTimestamp`×2；27 calls 的构成可从 F5:3260-3279 读出：上面 5 个 + **3 个 BO 完整走完 Alloc→BoMap→BoCpuMap**（`0x8000`/`0x20000`/`0x4000`）+ **第 4 个 BO（6 MiB）分配失败**。为什么 i=5/i=0 提前失败 —— **未确认**；缺证据：`NativeMetalBridge.rs::open` 在 `Instance::without_presentation` / `physical_devices` / `physical.check` 三处的成功/失败打点（现在一处都没有）。

### 5.3 fl03/fl05 的第 4 个 BO 到底死在谁手上（`code_fact`）

F5:3256-3286（`i=4` 的那次 27 calls 打开）逐行：

```
3260 Query → 3261 DeviceInfo → 3262 SetPriority
3263 alloc handle=0x100000021 bytes=0x8000   → 3266 BoCpuMap token=33
3268 alloc handle=0x24        bytes=0x20000  → 3271 BoCpuMap token=36
3273 alloc handle=0x25        bytes=0x4000   → 3276 BoCpuMap token=37
3278 vm_page_find_contiguous(num=1536,low=1048575): found 0 pages …
3279 vm_page_find_contiguous: zone_gc called … wired count is 119414
3280 vm_page_find_contiguous(num=1536,low=1048575): found 0 pages …
3281 vm_page_find_contiguous: zone_gc called … wired count is 118320
3282 run() exit  BoAlloc depth=1 pid=237 -> 0xe00002bd NoMemory
3284 externalMethod raw: selector=0 in=24 words=[4e544e4c 00000002 00600000 00000000 0000000c …]
```

- `code_fact`：`words[2]=0x00600000` = **6 MiB**，`words[4]=0x0000000c` = `align_log2=12` ⇒ 这次 `BoAlloc` 请求的正是 6 MiB。
- `code_fact`：`vm_page_find_contiguous(num=1536, …)` 的 **1536 = 6 MiB / 4 KiB**，两次都 `found 0 pages`，然后 44 ms 后 `BoAlloc` 返回 `0xe00002bd`。
- `code_fact`：同一进程的 `live=` 在失败前是 **37**（F5:3273），`kMaxBo = 128`（`A650BoArena.h:30`）⇒ **不是槽位耗尽**，是 `IOMallocContiguous` 拿不到连续物理。
- `code_fact`：F6 的同位置是另一结果 —— F6:2680/2683 同样两次 `num=1536 found 0 pages`（206.699/206.731），但 F6:2685 `alloc handle=0x12 bytes=0x600000 live=18` **成功**。F6 的驱动是当前树（`A650BoArena.cpp:93` 快路径 + `:62` `AllocFragmented` 慢路径），F5/F3 是 `Alloc` 在 `:75` 的旧版（无慢路径）。
- `inference`：F5/F3 的 6 MiB 失败是**连续物理分配失败**；F6 因为有 GAP-09 分段慢路径所以不再失败。这修正了任务说明里「物理连续分配失败已排除」的适用范围：**排除只对 F6 成立**。

### 5.4 F6 里那条 `BadArgument` 的真实身份（`code_fact`）

```
F6:2173  [E GPU::bo] A650BoArena.cpp:350 Map() map refused (unknown handle):
         handle=0x5 iova=0x70626000 perms=3 wb=0 share=2 bytes=0x400000 window=[0x70000000,0x78000000)
F6:2174  [I GPU::run] A650UserClient.cpp:246 run() exit  BoMap depth=1 pid=58 -> 0xe00002c2 BadArgument
F6:2176  [E GPU::publish] A650UserClient.cpp:590 externalMethod() raw: selector=0 in=40 out=8
         words=[4e544e4c 00000003 00000005 00000000 70626000 00000000 00000003 00000000]
```

- 隧道体 `{magic=4e544e4c('NTNL'), method=3(BoMap), handle=0x5, iova=0x70626000, perms=3}` ⇒ 客户端请求映射 **handle 0x5**。
- `A650BoArena.cpp:22`：`handle = (generation << 32) | (slot + 1)` ⇒ `0x5` = **slot 4、generation 0**。
- `A650BoArena.cpp:501`：`Free()` 里 `if (++generations_[slot] == 0) generations_[slot] = 1;` ⇒ slot 复用它就作废旧句柄。
- 同一连接在 F6:2159 已经**把 slot 4 重新分配成 `0x100000005`（generation 1）** ⇒ `0x5` 是**过期句柄**，`Map()` 的整 64 位比对（`A650BoArena.cpp:346-350`）必然拒绝。
- `inference`：谁把 slot 4 的 generation 从 0 推到 1 —— 见 §6.3：**打点自身**（每次 `IOServiceOpen` 都会在 close 时执行 `ReleaseAllFor(pid)`）。

---

## 6. 最可能的放弃点（3 条）与判据

### 结论先行（`code_fact`）

**「设备建出之后 1.4–2.0 s 内不再发起任何 GPU 调用就 close」不是插件里的某条分支，是进程死了。**
三份语料里，**每一个建出设备的进程，都在 `0x6803` 之后 1.40–1.98 s 被记录为崩溃**，随后它的设备连接才被内核拆除（`clientClose`）。

| 日志 | pid | `0x6803` | 崩溃行 | `0x6803→崩溃` | `崩溃→CLOSE` | `0x6803→CLOSE` |
|---|---|---|---|---|---|---|
| F6 | 58 | 165.806 | F6:2186 `backboardd[58] Corpse allowed 5 of 5` @167.679 | **1.873 s** | 2.058 s | 3.931 s |
| F6 | 128 | 196.408 | F6:2522 `backboardd[128] Corpse failure…` @198.080 | **1.672 s** | 4.069 s | 5.740 s |
| F6 | 166 | 226.877 | F6:2848 `backboardd[166] Corpse failure…` @228.403 | **1.526 s** | 1.146 s | 2.671 s |
| F6 | 200 | 239.657 | F6:3033 `backboardd[200] Corpse failure…` @241.260 | **1.604 s** | 0.599 s | 2.204 s |
| F6 | 213 | 249.786 | F6:3203 `backboardd[213] Corpse failure…` @251.320 | **1.534 s** | 1.562 s | 3.096 s |
| F5 | 58 | 171.993 | F5:2402 `backboardd[58] Corpse failure…` @173.896 | **1.903 s** | 8.606 s | 10.509 s |
| F5 | 166 | 206.106 | F5:2668 `backboardd[166] Corpse failure…` @207.684 | **1.578 s** | 2.355 s | 3.932 s |
| F5 | 205 | 216.884 | F5:2840 `backboardd[205] Corpse failure…` @218.545 | **1.661 s** | 0.464 s | 2.125 s |
| F5 | 218 | 228.513 | F5:3015 `backboardd[218] Corpse failure…` @230.107 | **1.594 s** | 2.514 s | 4.107 s |
| F5 | 230 | 238.240 | F5:3173 `backboardd[230] Corpse failure…` @239.641 | **1.401 s** | 0.897 s | 2.298 s |
| F3 | 58 | 137.692 | F3:2134 `backboardd[58] Corpse allowed 4 of 5` @139.597 | **1.905 s** | 3.162 s | 5.068 s |
| F3 | 126 | 168.516 | F3:2430 `backboardd[126] Corpse failure…` @170.071 | **1.555 s** | 5.698 s | 7.253 s |
| F3 | 167 | 189.629 | F3:2671 `backboardd[167] Corpse failure…` @191.226 | **1.597 s** | 7.361 s | 8.958 s |
| F3 | 198 | 208.626 | F3:2860 `backboardd[198] Corpse failure…` @210.129 | **1.503 s** | 2.729 s | 4.232 s |
| F3 | 214 | 219.241 | F3:3024 `backboardd[214] Corpse failure…` @220.790 | **1.549 s** | 0.620 s | 2.168 s |
| F3 | 224 | 226.347 | F3:3176 `backboardd[224] Corpse failure…` @228.327 | **1.980 s** | 0.438 s | 2.418 s |

- `code_fact`：16 次「设备建出」→ 16 条 `Process[N] crashed: backboardd. Too many corpses being created.`，**`0x6803 → 崩溃` 落在 1.401–1.980 s**（16/16），`崩溃 → CLOSE` 落在 0.438–8.606 s。
- `code_fact`：崩溃之后**该 pid 在三份日志里不再出现任何一行**（例 F6:2209 是 pid=58 的最后一行）。
- `code_fact`：backboardd 的重启链逐次闭合 —— F6: `58`→F6:2248 `[128]`→F6:2601 `[166]`→F6:2881 `[200]`→F6:3061 `[213]`；F5: `[166]`→`[205]`→`[218]`→`[230]`→`[237]`；F3: `[58]`→`[126]`→`[167]`→`[198]`→`[214]`→`[224]`→`[235]`。
- ⇒ 任务里那个「1.5~8.5 s 静默再 close」的区间，**前 1.4–2.0 s 是活着的静默，之后是死掉的静默**；close 发生在内核拆除死者 user client 的时候。

### R1 · 放弃点在打点覆盖范围之外：`0x6803` 之后插件一句打点都没有，唯一能亮的是 3 s 后才发的 `0x6700`

- `code_fact`：`0x6803`（`NativeAdrenoMetalPlugin.mm:838`）之后到 `return device`（`:843`）之间只有 `#if TARGET_OS_OSX` 的两句（`:840-841`，iPadOS 不编译）。
- `code_fact`：发布后唯一会在设备连接上再发打点的是扫描输出线程，它先 `sleep(3)`（`:783`），第一句才是 `0x6700`（`NativeMetalBridgePhase.h:103`）；而 16 次崩溃全部发生在 `0x6803` 后 1.40–1.98 s ⇒ **`sleep(3)` 还没睡满，进程就死了**。
- `code_fact`：三份语料 `0x6700` 计数 = 0，`0x68f3` 计数 = 0，`0x4148`（扫描输出专用 open type，`NativeMetalBridgePhase.h:104`）计数 = 0 ⇒ 扫描输出线程一次都没握上手。
- **判据（下一轮日志）**：对某个出现 `0x6814 → 0x6802 → 0x6803` 的 pid，
  ① `grep '0x41476700'`（即 `type=0x41476700`）——若在 `0x6803` 之后出现，说明扫描输出线程跑到了第一句，R1 排除；若始终不出现，R1 成立。
  ② `grep "backboardd\[<pid>\] Corpse\|Process\[<pid>\] crashed"` —— 该行时间戳减去 `0x6803` 的时间戳，若落在 1.4–2.0 s，则「静默」是死亡造成的，不是代码在等什么。

### R2 · 建不出设备的那一侧：候选目录 i=4/i=1 都死在 6 MiB `BoAlloc` 上（旧镜像），i=2/i=3 被沙箱拒写

- `code_fact`：F5:3282 / F5:3333、F3:3271 / F3:3320 —— 4 次 `BoAlloc -> 0xe00002bd NoMemory`，载荷 `words[2]=0x00600000`（6 MiB）。
- `code_fact`：紧邻其前的 `vm_page_find_contiguous(num=1536)` 两次 `found 0 pages`（F5:3278/3280、F3:3267/3269），`num` 正是 6 MiB 的页数。
- `code_fact`：失败时 `live=` 只有 37（F5:3273）/ 55（F3:3262），`kMaxBo=128`（`A650BoArena.h:30`）⇒ 槽位未耗尽。
- `code_fact`：F3:3328 / F5:3342 `backboardd(N) deny(1) file-write-create /private/var/tmp/m2v`，距 `0x68f2` 51 ms / 131 ms ⇒ i=2、i=3 两个候选是被沙箱挡掉后才走到 `0x68f2`。
- `code_fact`：F6 同位置（F6:2680/2683 两次 `num=1536` 失败）之后 6 MiB 分配**成功**（F6:2685），因为 F6 的驱动有 GAP-09 分段慢路径（`A650BoArena.cpp:62`），F5/F3 没有。
- **判据（下一轮日志）**：`grep 'BoAlloc.*0xe00002bd'` ——
  ① 若出现，且同一秒内有 `vm_page_find_contiguous(num=1536 … found 0 pages)`，且此前 `live=` < 128 ⇒ 连续物理分配失败（R2 成立）；
  ② 若不出现、但出现 `map refused (unknown handle)` ⇒ 是 R3；
  ③ 若出现且此前 `live=` = 128 ⇒ 128 槽全局 arena 耗尽（`A650BoArena.h:29`），与物理无关。

### R3 · 「打点自己在拆客户的 BO」：每次 `0x6814/0x6802/0x6803` 打点都会触发一次 `ReleaseAllFor(pid)`

- `code_fact`：`AGXDeviceUserClient::clientClose()` 里逐语句是（`A650UserClient.cpp:186-196`）
  `:188 noteClose("clientClose")` → **`:193 if (pid_ > 0) gArena.ReleaseAllFor(pid_);`** → `:194 terminate()`。
  **`ReleaseAllFor` 按 pid 扫全表，不区分是哪个连接**（`A650BoArena.cpp:428-456`，注释自己写着「GAP-07：把该进程持有的 BO 全部退回 arena」）。
- `code_fact`：打点本身就是一次 `IOServiceOpen`，驱动为它建一个 user client，客户端立刻 close 它（`NativeAdrenoUserTest.h:51`）。所以**每发一次打点，就等于对该 pid 做一次全量 BO 清扫**。
- `code_fact` 语料现场：F6:2127 `OPEN pid=58 type=0x41476814`（`0x6814`）→ F6:2131 `CLOSE … type=0x41476814` → **F6:2134 `ReleaseAllFor() clientClose pid=58 released 1 BO(s), deferred 4 (user mapping alive), arena live=4`**。
- `code_fact`：紧接着 F6:2159 又把 slot 4 重新分配成 `0x100000005`（generation 1）；F6:2173 客户端再映射旧句柄 `0x5` 被拒（§5.4）。
- `inference`：这条因果链只能解释 F6 pid=58 那一次 `BadArgument`，**不能**解释 16 次崩溃（其余 15 次没有 `BadArgument`）。它是真实缺陷，但不是本轮「零调用就 close」的成因。
- **判据（下一轮日志）**：`grep 'map refused (unknown handle)'` 与 `grep 'BoMap .* 0xe00002c2'`——两者同时出现 ⇒ R3 被触发；再把被拒 handle 的低 32 位与同一 pid 在此之前 `Free()`（`A650BoArena.cpp:499` 的 `free handle=…`）的 handle 比对：低 32 位相同而高 32 位不同，就是 generation 失配。

### 6.1 明确排除（有证据，不再是候选）

| 候选 | 排除依据（`code_fact`） |
|---|---|
| 找不到 Turnip 库 | `0x68f1`（`:591`）在三份语料计数 **0**；且 `0x6801`（`:592`，库可读）与 `0x6800` 数量相同 |
| 沙箱在 open#5 **之后**才拒绝 | 三次 `deny` 都在 `0x6803` 之前或与建不出设备的过程相邻（F3:3328 / F5:3342 落在 `0x68f2` 前；F6:1923 / F6:2333 落在 open#4/open#5 前） |
| `BadArgument` 是 ABI 结构不一致 | F6:2173 的拒绝理由是 `unknown handle`，即**句柄代际**问题；`BoMap` 的 4 条 `kIOReturnBadArgument` 出口里，前 3 条各自会打一条错误行（`A650UserClient.cpp:354` `BoMap refused (input)`、`:362` `BoMap refused (output)`、`:371` `BoMap refused (reserved=)`），三份语料**一条都没有**（`grep 'BoMap refused'` 计数 0）⇒ 只可能是第 4 条 `:383`，即 `gArena.Map()` 返回非 Ok |
| Turnip 有 `CreateQueue` 调用点导致放弃 | 三份语料 `0x6005`（设备）/`0x6101`（计算管线）等 Turnip 打点计数全为 0 ⇒ 发布路径**从未**进入 Turnip 冒烟阶段（`gAfterTurnip` 只在 `NativeAdrenoMetalPlugin.mm:896` 赋值） |
| 扫描输出线程抛异常 | `0x68f3`（`:787`）计数 0 |

---

## 7. 未确认清单（缺什么证据）

1. **`i=5`（`sharedShaderCacheDirectory()`）和 `i=0`（user cache/com.apple.metal/m2v）为什么在分配 BO 之前就失败**。缺证据：`NativeMetalBridge.rs::open`（`:142-177`）在 `Instance::without_presentation` / `physical_devices` / `physical.check` / `Device::new` 四个失败出口各加一个打点或一行 `native_bridge_metal_note`。
2. **`clientMemoryForType` 收到的 `asked` 恒为 `0x0`**（F6:1954/1959/1965/1970 等全部 `asked=0x0 cacheMode=0x0`），而客户端传的是 `kIOMapAnywhere|kIOMapCopybackCache`。缺证据：在 `A650UserClient.cpp:174-177` 那条日志里同时打出 `IOConnectMapMemory64` 的原始 options 与最终 `*options`。
3. **`0x6E01/0x6E02/0x6E03/0x6E20` 一个都没出现**。两种解释无法用现有语料区分：(a) 插件不是按 `__arm64e__` 编译（`:623` 的 `#if defined(__arm64e__)` 整块没进镜像）；(b) `dlsym(RTLD_DEFAULT,"CARenderServerStart")` 返回空。缺证据：对插件二进制 `nm`/`strings` 反查 `CARenderServerStart` 与 `ca virtualized key`（后者只在 `:673` 的字符串里）。
4. **backboardd 崩溃的具体原因**（是 GPU 设备被 QuartzCore 使用时崩，还是与 GPU 无关的既有崩溃环）。缺证据：crash report（`Process[N] crashed` 只有一行汇总）、或 `kdp`/panic 日志、或 `native_bridge_metal_problem_hook`（`NativeAdrenoMetalPlugin.mm:295`）在崩溃前的输出。
5. **F6 pid=224 / F5 pid=230 之后的日志被截断**，无法确认它们各自的 `0x6814/0x6802/0x6803`（F6 pid=224）与完整 CLOSE 序列。

---

## 8. 三句话总结

1. **打点表与源码完全对齐**：三份语料里出现的非文本打点只有 8 个值（`0x6800/0x6801/0x6802/0x6803/0x6814/0x68f2/0x6a3f` + 文本起行 `0x7fff`），全部在 `UniXNU/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm:589/592/747/838/738/741/619` 与 `NativeAdrenoUserTest.h:189` 命中；`0x6814`、`0x6a3f`、`0x70xx` 是运行时算的（`0x6810+i`、`0x6A00|bits`、`0x7000|ch`）；没有「源码中找不到的值」。唯一版本不一致的是 **F5/F3 的内核驱动更旧**（`A650BoArena.cpp` 日志行号 `:75/:182/:234` vs 当前树 `:93/:399/:452`）。
2. **建出设备那批的最后打点是 `0x6803`**（`NativeAdrenoMetalPlugin.mm:838`「returned to the discovery」），下一条可执行语句就是 `return device`（`:843`）；它之后插件不再打任何点，唯一会亮的 `0x6700` 要先 `sleep(3)`，而 16 个这样的进程全部在 `0x6803` 后 **1.401–1.980 s** 被记录 `Process[N] crashed: backboardd`。
3. **最可能的放弃点：R1 —— 不是代码在等，是进程死了**（`0x6803 → 崩溃` 16/16 落在 1.4–2.0 s，崩溃后该 pid 再无一行，`0x6700`/`0x4148`/`0x68f3` 计数全为 0）；次选 **R2** —— 建不出设备那侧是 6 MiB `BoAlloc` 拿不到 1536 页连续物理（F5:3282/F3:3271，`live=37/55` 远未到 128，且 F6 同请求因有分段慢路径而成功），加上 i=2/i=3 被沙箱拒写 `/private/var/tmp/m2v`（F5:3342/F3:3328）；**R3** 独立成因为「打点自身触发 `ReleaseAllFor(pid)` 清掉客户的 BO，使 slot 复用时旧句柄失效」（F6:2134 → F6:2159 → F6:2173），但它只解释 F6 pid=58 的一次 `BadArgument`。
