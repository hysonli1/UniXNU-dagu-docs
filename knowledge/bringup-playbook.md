# dagu 驱动移植流程点亮大纲（bringup-playbook）

> **定位**：本仓「从零把一个设备子系统点亮」的标准流程骨架。只回答**顺序、交付物、门禁**；具体寄存器序列、寄存器取值、镜像哈希一律指向各模块的唯一事实源，本文不复述。
> **适用**：`package/{core,soc,drivers}/` 下任何新模块（Backlight / Touch / Buttons / Usb / Audio / Adreno650 均已按此闭环跑过一遍）。
> **两条硬门禁（2026-12-07 起，用户硬性要求）**：新模块点亮必须同时满足 §3 的「类型规范（`package/core/Common/types.h`）」与「日志规范（链接 `package/core/Common/debug` v2）」；详见 `decisions.md` D-019，阶段门禁同步写入 `dagu-roadmap.md` §5。
> **证据级别**：沿用 `work-rules.md` §2 四档 —— `已实测` / `已读取` / `待验证` / `已排除`。
> **维护**：living 文档。先定总纲与每章门禁，后续逐章填充细节。最近更新：四层目录重组（`D-037`）与 GNU Make 构建体系（`D-033`）落地后，全篇旧平铺路径已同步。

---

## 0. 使用方式与证据纪律

- **一章一件事**：按 §1→§6 顺序推进，前一章门禁不过不进入下一章（`work-rules.md` §1）。
- **单变量**：真机路径上每次只改一个变量，记录「镜像名 + 改动 + 结果」；并行只允许只读审计或写域不重叠（`work-rules.md` §2）。
- **结论三态**：`文件:行` + 原文片段 / 命令+输出落盘路径+关键行 / 明写「待验证 + 怎么验」。禁止「应该可以」。

**交付物**：本文档 + 每章结束时对 `_work/modules/<模块>/` 或代码目录唯一事实源的一条落盘记录。
**门禁**：每个结论都能被第二人按引用复现；出现「文档说 X 但本机不存在」时，以实测为准并回写。

---

## 1. 硬件与固件取证

**目标**：在写第一行驱动代码前，把「这块板上到底有什么、在哪个地址、归谁管」变成可复核的引用。

1. **事实分级**：硬件地址/拓扑只认本板（stock FDT / Android 运行期 `su` / 厂商开源内核 / 同代参考机仅作形状参考）。
2. **stock FDT / DTS**：现行取证路径 `.cache/device-dump-20261201/fdt.dtb` + `fdt.dts`，交叉验证 `refs/dagu/kernel_devicetree/qcom/dagu-sm8250.dtsi` 与 `refs/dagu/Xiaomi_Kernel_OpenSource`。
3. **Android 侧一次性取证（`su`）**：分区镜像、`deviceinfo` 传感器盘点、`/vendor/firmware[-mnt]/image/*`、`/vendor/etc/*.xml`（如 `mixer_paths` / `sensors/config/*.json`），产出后登记 SHA-256。
4. **开源内核与参考机**：`vmlinux` + `llvm-objdump` / `ipsw` / `jtool2` / `rizin` / `lhs-rea` 定点核实；参考机移植件必须保留 license 头并标 `adapted-from`。
5. **21H461 kernelcache / dyld ABI 静态取证**：输出**量化的类标定**（vtable 槽数、抽象槽、实例大小、import 地址），而非散文。
6. **固件登记**：专有固件登记进 `proprietary-files.txt`（路径 | 来源 | SHA-256 | 消费者），严禁二进制入库。

**交付物**：`_work/knowledge/hardware.md` 增补条目；`_work/modules/<模块>/hardware/*.md`；`proprietary-files.txt` 新增行。
**门禁**：① 每个地址均有 `文件:行` 或命令落盘引用；② 二进制 SHA-256 已登记；③ 明确写出**没有**的节点（避免盲猜）。

---

## 2. 架构与接口设计

**目标**：拿到硬件事实后，**先定架构再填实现**。

1. **落点判定（四层单向依赖，见 `soc-architecture-refactor.md`）**：
   - 芯片无关底座 → `package/core/Common/`；板级真源表与编排 → `package/core/Board/`；OS Hook 底座 → `package/core/SysHook/`；
   - 高通 SoC 共享硬件 → `package/soc/Qcom/{clk,pinctrl,geni,spmi,rpmh,scm,ipc,smmu}/`（**共享硬件的唯一写者**，模块严禁自行实现）；
   - 器件协议/状态机/IOKit 胶水 → `package/drivers/<Module>/`（单个顶层目录，不按芯片平铺）；
   - 构建接入 = 该目录下一份 `build.mk`，在 `scripts/dagu/dagu.mk` 显式 `include`（注释即禁用）；设计底账落 `_work/modules/<模块>/design.md`（若代码目录已有 `ARCHITECTURE.md`/`PLAN.md` 则以此为唯一事实源）。
2. **解耦范式**：
   - **传感器/外设 Hub 范式**（`package/drivers/Sensors/{hub,qcom,dagu,simulated}/`）：`hub/` 为唯一 IOKit 上报面，`qcom/` 与 `dagu/` 为纯 C/C++ 无 IOKit 采集层，换芯片不影响上报层；
   - **重型子系统分层范式**（`package/drivers/Adreno650/`）：按职能分层 + 唯一入口 + 依赖注入，禁止全局单例；
   - **纯逻辑核心 + 函数指针注入**：所有公共层必须能在 Mac 宿主机独立单测（链接带 `-Wl,-adhoc_codesign`），内核依赖面用后端结构体（`RpmhBackend` / `DaguSpmiV5Bus` / `SysHookKernelOps`）切出去。
3. **内核侧接入与门控**：导出 `extern "C" void dagu_<module>_probe(void)`，boot-arg 门控、幂等、后台线程不阻塞启动；**启动登记统一走 `package/core/Board/DaguBoardInit.{h,cpp}` 的分级表**（新外设默认 `DAGU_INIT_L4_PERIPHERALS`，需早于 `launchd` 的走 L3，GPU 相关只走 L6），不再往 `DaguDisplayGlue.cpp` 里加钩子；控制台命令统一登记进 `DaguCmdRegistry`（`DaguBoardCmds`），不 `weak_import` 别的模块。
4. **不碰上游 `UniXNU/` 的四条机制**：`os_overrides` / device 层补丁序列 / 构建脚本 `BOARD_PATCHES` / `build/` staging 副本。

**交付物**：模块 `ARCHITECTURE.md` 或 `_work/modules/<模块>/design.md`；新范式同步记入 `_work/decisions.md`。
**门禁**：① `git -C ../UniXNU status --ignore-submodules=dirty` 为空；② 上报层与采集层可独立替换；③ 探针有 boot-arg、幂等、无静态构造副作用；④ 参考机复用处标明 license / `adapted-from`；⑤ 共享硬件未在模块内另起一份实现（`soc/Qcom/` 之外零物理地址命中）。

---

## 3. 编码规范与主机单测

1. **类型与头文件（硬门禁 1 — `package/core/Common/types.h`）**：新模块一律 `#include "types.h"`（构建带 `-iquote package/core/Common`），用项目标准类型，不再手写裸类型：
   - 宽度 `UINT8/16/32/64`、`INT8..64`；指针宽度 `UINTN`/`INTN`；`CHAR8`、`VOID`、`BOOL`（C 侧展开 `_Bool`）；
   - 尺寸/地址 `BYTES`/`OFFSET`/`ADDRESS`/`UINTPTR`；时间 `NANOS/MICROS/MILLIS/FREQ_HZ`；位与换算 `BIT/BIT64`、`MASK/MASK64`、`ARRAY_SIZE`、`AlignUp/AlignDown`、`KiB/MiB/GiB`；
   - **不手写裸 `uint*_t` / `int*_t` / `size_t`**（`size_t` 语义写 `UINTN`，`uintptr_t` 只出现在 `ADDRESS`/`UINTPTR` 实现里）；
   - 唯一例外且必须就近注释原因：IOKit 虚函数覆盖签名、`extern "C"` 的 XNU 签名（ABI 必须与内核头一致）；
   - 纯 `.c` 头文件自带 `#ifdef __cplusplus extern "C" { #endif` 保护；与 EDK2 共存用 `SYS_HAVE_EFI_BASE_TYPES`。
2. **日志规范（硬门禁 2 — 链接 `package/core/Common/debug` v2 / `libCommon.a`）**：
   - 构建脚本必须带 `-iquote package/core/Common`（及模块自身目录）并在 `build.mk` 的 `DEPS` 中声明依赖 `Common`；内核已由 `scripts/dagu/dagu.mk` → `Common/build.mk` 编入一份 `DebugUtil.o + DebugConsole.o`，新模块只声明依赖，**不要再复制一份实现**；
   - 先改 `package/core/Common/debug/DebugTags.def`：新增 `MODULE_TAG(枚举, 日志打印名, bootarg/USB 短名)` 与 `MODULE_SUB(子模块枚举, 打印名, 位号 0..63)`，**子模块枚举一律去 `SUB_` 前缀**，位号每模块独立从 0 起；枚举、名称表、boot-arg 拼接、USB `log.list/log.status/log.level` 全部自动展开，不要在别处硬编码模块名/位号；
   - 模块初始化入口自配默认掩码并让 boot-arg 覆盖：`DebugUtil::SetMasks(TAG_X, MASK_I|MASK_W|MASK_E, MASK_SUB_ALL)` → `DebugUtil::ApplyBootArgs(TAG_X, MASK_ALL)`（检测 `dagu-log-<短名>-{v,d,i,w,e}`，值为该级别的 64-bit 子模块掩码）；共享 `TAG_CORE`/`TAG_DISPLAY` 等已有模块时用按位 OR 叠加 `GetMask | DEBUGUTIL_SUB_BIT(...)`，**禁止整表覆写**（会互踩其它子模块默认值）；
   - 只用强类型宏 `LOG_VERBOSE` / `LOG_DEBUG` / `LOG_INFO` / `LOG_WARN` / `LOG_ERROR` / `LOG_ALWAYS`，强制携带 `(TAG_*, SUB_*, fmt, ...)`，子模块归属编译期校验；**禁止裸 `kprintf`，禁止旧版 `LOG_S_*` / `LOG_BOOT` / `LOG_FATAL`**（旧宏已删，现只留无条件 `LOG_ALWAYS`）；
   - **日志瘦身分级（强制）**：`INFO` 极简——每模块只留 1–3 条核心里程碑（点亮/进入桌面/服务发布）；初始化与寄存器细节进 `DEBUG`；高频/每帧/每包路径进 `VERBOSE`（Release 下 `DAGU_COMPILE_LOG_V/D`=0，连格式串一起消失）；删冗余重复噪声；错误与告警必须保留 `ERROR`/`WARN`；
   - 热路径门控在 `-O2` 下折成「取 `eff` 地址 + 一条 `tbnz`」，可放心用于每帧/每包；`LOG_ALWAYS` 不受掩码与 `Enable()` 控制，只用于必须留下的事实；
   - 断点用 `DebugUtil::spin(enable, "tag")`，取证用 `DebugUtil::panic_now("tag")`，不要各写 `while(1)`；
   - 运行期热控统一走 USB CDC：`DebugUtil::HandleCommand()` 接管 `log.level`/`log.status`/`log.list`/`log.enable`/`log.screen`/`log.help`，模块不要自造日志命令；屏幕控制台开关统一 `DebugUtil::SetVideoConsole()`（联动内核 `dagu_video_console_active`）。
3. **编译基线**：`-Wall -Wextra -Werror -Wno-unused-parameter -fno-exceptions -fno-rtti`，禁止为过检查放宽断言。
4. **`__mod_init_func` 禁令**：任何进内核归档不得携带未排序静态构造器；有 OSMetaClass 的必须 late-staging（`llvm-objcopy --remove-section=__DATA,__mod_init_func --globalize-symbol=...`），无类的由 `scripts/dagu/macho_gate.py` 在 `scripts/dagu/dagu-cc.py` 里显式断言无该 section。
5. **主机单测（x86_64）**：新增模块必须带纯算法/协议/去抖逻辑的 host 单测（可参考 `package/drivers/Adreno650/tests/run-host-tests.sh` 或 ASan/UBSan 脚本），ARM 内联汇编与内核符号须用条件编译隔离；测试脚本放模块 `tests/run-host-tests.sh` 并自动纳入 `scripts/check-device.sh`。

**交付物**：模块源码 + `tests/` 主机单测 + 可复跑命令。
**门禁**：① `-Werror` 零告警；② x86_64 host 单测实跑 PASS（参考 `package/drivers/Adreno650/tests/run-host-tests.sh`，其中 `TestDebugUtilV2` 已覆盖掩码契约）；③ 归档无残留 `__mod_init_func`（macho_gate 通过）；④ **两条硬门禁抽查零违规**：裸 `uint*_t`/`int*_t`/`size_t` 与裸 `kprintf`/`LOG_S_*` 均为 0，`DebugTags.def` 已登记模块与子模块，`ApplyBootArgs` 已接入。

---

## 4. 构建集成与产物校验

1. **模块构建契约（`package/<layer>/<Module>/build.mk`）**：由 `scripts/dagu/dagu.mk` 显式 `include`，`scripts/dagu/module.mk` + `scripts/dagu/dagu-cc.py` 负责编译、`DEPS` 自动补编、`.d` 增量与 Mach-O 门禁；复用 `build/xnu/ios-obj/.../IOPlatformExpert.cpo.json` 编译记录，通过 `UNIXNU_DEVICE` 解析仓库路径，产出 `lib<Module>.a` 与 `build-report.json`。仅 4 类特异脚本仍留在 `scripts/dagu/`（`dagu-gop-display.py` / `dagu-media-video.py` / `dagu-ufs-disk.py` / `dagu-wifi.py`），挂各自 `build.mk` 下。
2. **三处接入**：
   - `board.toml` `[kernel] archives`（**整体替换，不是追加**，arch 层 8 项须重列）；embedded 组件同步登记 `[kernel.embedded_components]`；
   - `configs/dagu_defconfig` `CONFIG_XNU_EXTRA_LD_ARCHIVES`（改完必跑 `_work/tools/build/defconfig-dagu.sh` 刷新 `.config`）；
   - `board.toml` `kernel_args`（**硬上限 1000 字节**，关键开关放最前）。
3. **编译期自证**：vtable 槽数/抽象槽/实例大小校验、`original-bindings.S` 符号守恒、late 对象与普通对象 import 集合一致。
4. **构建与产物门禁**：统一通过 `_work/tools/build/build-all.sh <target>`（内核/驱动用 `kernel-boot`，纯 ADT/args 用 `boot`，UEFI 用 `uefi-boot`），必须通过 `_work/tools/build/verify-boot-artifacts.py`（trust cache / `[ui] scale=4` / `kernel_args` / 三产物 SHA-256）。

**交付物**：`build.mk` + 配置接线 + `build-report.json` + 归档镜像路径与 SHA-256。
**门禁**：① 退出码 0 且 `verify-boot-artifacts: OK`；② 目标字符串/符号在 `kernel.macho` 中实证命中且零未定义符号；③ `../UniXNU` 构建前后 `--ignore-submodules=dirty` 均为空；④ `scripts/dagu/macho_gate.py --self-test` 与 `scripts/dagu/check-modules.py` 全绿（强符号零重复）。

---

## 5. 真机点亮与排障闭环

1. **单变量与镜像命名**：归档到 `gen/img/boot-<topic>-YYYYMMDD-HHMM.img`，记录「镜像 SHA-256 + 唯一变量 + 预期判据 + 失败排查表」。
2. **主通道（优先，免进 TWRP）— USB CDC-ACM（`dagu-usb=1`）**：
   - `/dev/cu.usbmodemDAGUDBG011`（VID `0x1209` / PID `0x0001`）；
   - 实时内核日志：`log` / `replay` / `log.on` / `log.off`（直读 `msgbufp`）；
   - **日志热控（DebugUtil v2）**：`log.status` / `log.list <mod>` / `log.level <mod> <v|d|i|w|e> <hex64|all|none>` / `log.enable 0|1` / `log.screen 0|1` / `log.help`（由 `DebugUtil::HandleCommand()` 接管，`log.on`/`log.off` 仍归 USB）；
   - **遥测快照**：`stats` 单次、`stats.on [ms]` 周期流、`stats.off` 停止（`DaguMonitorSnapshot` 160 B 固定 ABI：Uptime / EPSS 3 簇 CPU 频率 / GPU OPP·fence / Display copy·vsync / XNU 页 / 背光）；Mac 端用 `_work/tools/monitor/dagu-monitor.py` 看 TUI 或 `--web 8765` 仪表盘；
   - **SysHook 观测**：`syshook.status` / `syshook.sandbox` / `syshook.help` 查每条挂载 `stage/status` 与沙箱白名单（命令族经 `DaguCmdRegistry` 分发）；
   - 实时截图：`screen.snapshot`（GSC1 帧缓冲直读，SpringBoard 崩了也能截）；
   - 一键进 fastboot：先 `reboot.probe` 确认，再 `reboot fastboot`（`reboot.fastboot` 为等价别名，两者均已分发）。
3. **兜底通道 A — BootLog 持久窗口**（panic / 断电后唯一证据）：
   - `unixnu` 分区末 32 MiB（`first_lba=30641920`），通过 `pull-bootlog_v1.py` 拉取；
   - 先看 `boot_index`（防读到旧启动）、`state`（0–6）与 `panic_attempts`；panic 路径禁发 UFS 读（`!boot_log_panicked`）。
4. **兜底通道 B — Data 卷取证**（用户态崩溃 / `tracev3`）：
   - 通过 `dagu-data-mount.py` 只读挂 `/Volumes/dagu-data`（用完务必 `--unmount`）；
   - `CrashReporter/*.ips` 用 `ipsw dyld a2s` 符号化；`db/diagnostics/{Persist,Special}/*.tracev3` 因无 RTC **必须按文件名十六进制编号排序取最大，禁止按 `mtime` 排序**。
5. **排障纪律**：同一类失败连续两轮无进展立即停手换假设（改用二分探针验证链路分段）；`已排除` 项登记在模块笔记中防止重复试错。

**交付物**：真机测试记录 + 关键日志/截图证据 + `已排除` 清单。
**门禁**：① 每个结论绑定具体镜像 SHA-256 与日志/截图；② 至少一条主通道或兜底通道提供可复核证据。

---

## 6. 验收、文档回写与提交

1. **验收阶梯**：`L0 host 单测` → `L1 构建与产物校验` → `L2 ABI/符号自证` → `L3 真机核心判据` → `L4 长跑稳定性`。
2. **文档回写（唯一事实源原则）**：
   - 架构/进度回写代码目录 `ARCHITECTURE.md`/`PLAN.md` 或 `_work/modules/<m>/status.md`（禁止两处并存）；
   - 硬件/ABI 回写 `_work/modules/<m>/hardware/`；跨模块知识回写 `_work/knowledge/`；决策回写 `_work/decisions.md`；
   - 新增/删除 `.md` 同步更新 `_work/index.md` 文件地图。
3. **提交与清理收工门**：
   - Conventional Commits（`feat/fix/refactor/chore/docs(<area>)`），一提交一件事，显式路径 `git add`，未获许可不 push；
   - `_work` 独立提交并清空对应 `tmp/`；确认 `../UniXNU` 干净。

---

## 附录：既有文档漂移（已收敛项）

- ✅ **已收敛（2026-12-07）**：`DaguUsbCdc.cpp` 的 `reboot.fastboot`（点号）/`reboot fastboot`（空格）已统一——`features` 与 `help` 同时广播两者，命令分发也两者都认；`stats`/`stats.on`/`stats.off` 同步上线。
- ✅ **已收敛（2026-12-16/17）**：四层重组（`D-033`/`D-037`）前的一级平铺目录与过渡目录名（含旧监控中心、旧 Qcom/SysHook/Board 过渡层、旧三容器 UFS 与旧 USB 模块名）已全部退出，本文无旧路径残留；旧监控中心已演进为 `package/core/Common/hwmonitor/`（`HWMonitor` v3）并编入 `libCommon.a`。
- 🔲 **待核对**：`_work/index.md` 与 `AGENTS.md` 的 `scripts/` 脚本计数需随 `scripts/dagu/userland/` 迁移与 17 个 `dagu-*.py` 退役重新点数。
- 🔲 **待核对**：`board.toml` 组件数注释与 `[components].include` 实际条目数一致性。
