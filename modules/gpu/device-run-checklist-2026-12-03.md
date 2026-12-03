# 真机核对清单：GPU addon 投递 + Metal 插件加载（2026-12-03）

基线：`UniXNU`（loader/插件）+ `UniXNU-dagu/out/dagu/ipados-17.7.11-21H461/dagu/tree/.cache/xnu-work`（内核树）。日志都走 `kprintf` 进 msgbuf，默认 `MASK_DEFAULT`=I|W|E（`DebugUtil.cpp:27-31`），无需额外开关。

## 0. 上机前静态三查

| # | 命令/文件 | 通过判据 |
|---|---|---|
| P1 | `nm -m out/dagu/*/dagu/kernel/kernel.macho \| grep _native_ram_block_gpu_addon` | 须为 `(__TEXT_EXEC,__text) external`（本构建已实测存在）。若缺，`kern_exec.c:7405` 弱引用为 NULL，install 整段静默不执行 |
| P2 | payload 里的 `kernel.macho.gpuaddon` | `NGPUADD2`、`u64@+16==文件长度`、`u32@+8`∈1..4096（`kern_exec.c:7408-7453`）；>64 MiB loader 判非法（`DarwinBoot.c:927`） |
| P3 | `make-gpu-addon.py <out>` 的 stdout | 每行 `mode size name`，末行 `N files, M bytes`：即内核将写入 `/private/var/ngpu` 的全部文件与 `count` |

## A. 环节表（按执行顺序）

| # | 环节 | 期望日志/证据（精确关键字） | 成功判据 | 失败表现 | 失败时查什么 |
|---|---|---|---|---|---|
| 1 | loader 读 addon | 无日志；失败即 `EFI_COMPROMISED_DATA`（`DarwinBoot.c:927-936`） | P2 过且能进系统 | 不启动/卡 loader | 文件是否与 kernel 同目录、头与长度、ADT 的 `AddonOffset` 是否为 0（`DarwinBoot.c:930`） |
| 2 | loader 交付 DT | DT `/chosen/memory-map/GpuAddon` = {addr,size} 16 字节（`DarwinBoot.c:1014-1018`） | 16 字节、4K 对齐 | 属性缺失→内核 return | `NativeRamBlock.cpp:693-710`：长度≠16/未对齐/>64 MiB/越 `gPhysSize` 均返回 0 |
| 3 | 内核 install | 无日志。`native_gpu_addon_files/written/same/failed/error`（`kern_exec.c:7307-7311`）**未导出**（无 sysctl、无 kprintf，仅 `__DATA,__common`）→ **未确认可读** | 以 6 号代理判 | 静默 | `kern_exec.c:7401-7500`；写 `/private/var/ngpu/%s`；`ENOENT` 先建父目录 |
| 4 | mount 生效 | 无日志。stage：1 源可查、2 已发 mount、3 已挂上、4 密封下层可见、5 我方条目可见（`kern_exec.c:7225-7260`）；status=errno | stage=5、status=0 | ENOENT/EPERM 停在 stage 2 | `/private/var/ngpu/addons` 存在？`gpu-addon=1` 被解析（`kern_exec.c:7648`）？ |
| 5 | 目录内容存在 | 同上，无独立日志 | addons/ daemons/ bin/ wallpaper/ 齐 | 部分缺失 | P3 清单 vs 实际列表 |
| 6 | 服务发布 | `start: publish: result=Ok`（`GpuDevice.cpp:256`）；`=== published: NativeAdrenoGpu (abi=2, open type=0x4147, bo arena: ready) ===`（`A650Accelerator.cpp:685`）；`=== published AGXAccelerator (real IOAcceleratorES subclass) ===` | 三行齐、`bo arena: ready` | `bo arena init failed` / `AGXAccelerator staging failed (...)` / `accelerator TU not linked; plain IOService only` | `A650Accelerator.cpp:479-700`；`dagu_accelerator_create` 是否弱链为空 |
| 7 | IOAcceleratorES 可发现 | `GPU::probe AGXAccelerator::start(provider=...)`（`AGXAccelerator.cpp:114`）；`GPU::probe [after start] matching IOAcceleratorES -> N service(s), first=AGXAccelerator`；`GPU::probe [notify] IOAcceleratorES matched notification installed`（:141,:151） | N≥1 且 first=AGXAccelerator | `-> 0 service(s)` / `matched notification install failed` / `accelerator personality registration failed` | `AGXAccelerator.cpp:101-158`；personality `{IOClass=AGXAccelerator,IOProviderClass=IOResources}` 登记（`A650Accelerator.cpp:575-605`） |
| 8 | 读 MetalPluginName | `[I GPU::probe] A650Accelerator.cpp:281 NotePropertyRead() registry property read[n]: MetalPluginName`（前 32 次 + 每 64 次） | 同时出现 `MetalPluginName` 与 `MetalPluginClassName` | 只见 `IOClass` 等、永不见这两个键 → 无进程在场 | `A650Accelerator.cpp:277-300`（日志只记键名，无 pid） |
| 9 | 加载 bundle | 无内核日志。AMFI 文案**未确认**（仓内无 AMFI 源，`bsd/kern` 无 `AMFI:`/`unsuitable CT policy`） | 出现 10 号证据即视为已加载 | 有 7/8、无 10 | 见 B2 |
| 10 | `initWithAcceleratorPort:` | `GPU::probe AGXAccelerator::newUserClient type=0x4147 (hook=0x...)`（`AGXAccelerator.cpp:163`）+ `=== IOServiceOpen: AGXDeviceUserClient (type=0x4147) ===`（`A650Accelerator.cpp:319`） | 两行成对、type 正是 0x4147 | `(hook=0x0)`（→ `kIOReturnUnsupported`）或 `user client attach/start failed (type=0x%x)` | `AGXAccelerator.cpp:160-170`；`A650Accelerator.cpp:305-325` |
| 11 | 插件调 Query/BoAlloc | Query(1)/BoAlloc(2) 无打点；未实现分支才打 `externalMethod %u (%s) not implemented yet`（`A650Accelerator.cpp:238`） | **当前不可达** | 只有 marker、无方法日志 | **通道不匹配**：`NativeAdrenoUserTest.h:98-108` 要求「隧道 magic `0x4e544e4c` 返回 0 的 selector」，`:82-87` 要求 `0xC0DE` mailbox；`package/Gpu` 两者皆无（grep 空），`A650Accelerator.cpp:126-240` 只按裸 selector 分派 → 256 个 selector 全非 0、mailbox 开不了 → `NativeAdrenoUserTest.h:604` `return -2`，`runTest`/`report` 不执行 |

**11 号的可观测替代**：插件保证打点走 `IOServiceOpen(port,task,0x41470000|value)`（`NativeAdrenoUserTest.h:52-56`），故 `user client opened with non-plugin type=0x4147XXXX`（`A650Accelerator.cpp:64-66`）就是进度。代码顺序应见 `...70001`→`...70002`→`...70003`（0x4147 打开成功）→`...71000`（admitted=0）→`...72000`（mailbox 失败）→结束；**看不到 `...70003` 即卡在 user client 打开**。

## B. 三类失败分诊

### B1 内核/loader 层

| 症状 | 判据 | 下一步 |
|---|---|---|
| addon 没写入 | `/private/var/ngpu` 空、无下游证据 | 先 P1 查弱符号；再查 DT 属性 16 字节/4K 对齐/是否真在 `/chosen/memory-map`（`NativeRamBlock.cpp:696`） |
| mount 没生效 | 8 号完全不出现 | `gpu-addon=1` 须精确等于 1（`kern_exec.c:7648-7650`：`PE_parse_boot_argn` 失败或 `enabled!=1` 即 return）；install 早于 mount（:7652） |
| boot-arg 被截断 | 构建期 `payload.py:52-53` 直接 `raise`（>1000 字节），不静默；结构上限 `BOOT_LINE_LENGTH=1024`（`pexpert/pexpert/arm64/boot.h:25`） | 只有绕过 payload.py 手改 DT 才会截断（历史：开关被切成 `gpu-a`，`board.toml:185-188`）；`gpu-addon=1` 必须在首位 |
| 通用 | boot-args 不进 msgbuf（仅 panic 文案经 `PE_boot_args()` 出现） | 以产物为准：`board.toml:188` + 重打记录 |

### B2 信任层

| 症状 | 判据 | 下一步 |
|---|---|---|
| 插件/dylib 被拒 | **未确认**（无 AMFI 源）；loader 侧仅 `ValidTrustCaches`（`DarwinBoot.c:418-448`）格式校验：count 1..128、模块头 `u32==2`、每条 24 字节、hash type 1..4、cdhash 升序 | ①loader 判非法 → `EFI_COMPROMISED_DATA`，直接不启动；②运行期唯一判据：8 号正常但 10 号无 `type=0x4147` 打开；③构建期确认插件 CDHash 已进 owner trust bundle（`build-boot.sh:96-103`） |

### B3 驱动层

| 症状 | 判据（日志/返回码） | 下一步 |
|---|---|---|
| user client 打不开 | `(hook=0x0)`；或 `user client attach/start failed (type=0x%x)` | type 是否等于 `A650Abi.h:45` 的 0x4147；attach/start（`A650Accelerator.cpp:305-325`） |
| ABI 版本不符 | `Query` 回的 `params.abi_version` 须 == 2（`A650Abi.h:16`）；`GetDeviceInfo` 同 | `gInfo` 赋值（`A650Accelerator.cpp:665-680`） |
| BO 分配失败 | `kIOReturnNoMemory`；启动期 `bo arena init failed` | `A650Accelerator.cpp:640-646`；`A650BoArena::Init(Smmu())`；`max_bo_bytes=1<<28` |
| fence 超时 | `Submit`/`WaitFence` → `kIOReturnTimeout`；`kIOReturnNotReady` 表示 `gDevice->Cp()` 空 | `A650Accelerator.cpp:168-215`；CP 是否起（`=== StartEngine done: Ok ===` 之前各步） |
| 通道不匹配（当前最可能） | marker 停在 `...71000`/`...72000`，无 `externalMethod`/`BoCpuMap` 日志 | 见 A11：补隧道+mailbox，或换一份按 16 方法裸 selector 写的 user test |

## C. 需要用户额外提供

| # | 东西 | 怎么取 |
|---|---|---|
| C1 | 解码后的 `msgbuf.txt` + 原始 `bootlog.bin` | `_work/tools/forensics/bootlog-tools/pull-bootlog.py`（bootloader → `fastboot boot TWRP` → `adb dd` → pull → 解码），或 `read-sheng-log.py --decode bootlog.bin --out bootlog/` |
| C2 | `oslog.txt.gz`（插件/backboardd 的 `os_log`） | 无需单独取：`NativeOsLogExport.mm:17` 写到 `/private/var/mobile/Library/Caches/com.apple.backboardd/m2v/zz-oslog/oslog.txt.gz`，随 UFS 日志导出，与 C1 同批回来 |
| C3 | 本次 boot 的 addon 清单 | 主机侧 `make-gpu-addon.py <out>` 的 stdout，与 `payload.json` 的 `--gpu-addon` 路径对账 |
| C4 | `/private/var/ngpu` 实际列表 | **未确认**：Data 是 RAM 盘（`CacheExport.h:1-4`），主机侧读不到，TWRP 下该卷不挂载；现场取只能让 root 无沙箱的 `adrenoprobed` 代跑 `ls -lR`（需改 daemon，不预设） |

## 未确认清单

1. `native_gpu_addon_*` 计数器无用户态出口（无 sysctl/kprintf）——A3/A4 只能用下游代理判。
2. AMFI 拒绝精确字符串（仓内无 AMFI 源）——B2 用「0x4147 打开是否发生」代替。
3. `/private/var/ngpu` 现场读取通道（C4）。
