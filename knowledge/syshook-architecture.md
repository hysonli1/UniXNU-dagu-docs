# SysHook 架构设计规格：系统服务 Hook 解耦与跨 OS 扩展方案

- **状态**：Approved v1.1（已按用户指示统一落点 `package/_SysHook/`，开始分阶段实施）
- **日期**：2026-12-16
- **落点**：`_work/knowledge/syshook-architecture.md`
- **适用范围**：`UniXNU-dagu`（SM8250-AC）内核 Hook 底座 + 用户态 Hook 声明式编排，面向 iPadOS 17 / iOS 17–18 / iPadOS 26–27 / macOS 复用同一套硬件驱动
- **前置实证**：本规格每一处函数签名、行号、格式上限、初始化时序均已基于当前工作树源码与已归档真机产物正向核实（`UniXNU-dagu @ c28dcc7` + `out/dagu/ipados-17.7.11-21H461/dagu/tree/.cache/xnu-work/` + 只读 `../UniXNU/`）

---

## §0 目标、核心边界与非目标

### 0.1 设计目标
1. **硬件驱动与系统 Hook 解耦**：`package/_Qcom/*`、`package/Common/*`、`package/Performance/*`、`package/Power/*`、`package/Sensors/*`、`package/Adreno650/*`、`package/Media/*`、`package/Wifi/*`、`package/Bluetooth/*` 等硬件驱动不再硬编码 OS 进程名或依赖 XNU 挂载全局变量。
2. **XNU 补丁收口**：将 `bsd/kern/kern_exec.c` 中不断叠加的 4 条 `dagu-*-mount.patch` 收敛为 **1 条固定薄钩子**；以后在同 OS 下新增用户态服务 Hook，**无需修改 XNU 源码、无需重编内核**。
3. **用户态编排声明化与可复现**：终结当前 9 步串行套娃构建链、手工拼 `GPU_EXTRA_CDHASH`/`GPU_TC_CATEGORY` 和 `launchd.plist` 双 owner 竞争，实现按 OS Profile 隔离的声明式单趟编排。
4. **严格遵守仓库铁律**：**零修改 `../UniXNU/`**（官方框架只读），全部能力落在 `UniXNU-dagu/` 侧并通过现行 `build-boot.sh` 接口无缝交付。

### 0.2 物理边界（为什么必须拆成“内核驱动 + 构建期编排”两层）
iPadOS / iOS / macOS 的系统卷为只读加密 SSV，且运行期受 **AMFI 代码签名 + Launch Constraint + Sandbox** 强制约束：
- **必须留在构建期（离线）的能力**：修改原版系统 Mach-O 指令（如 `lockdownd`、`bluetoothd`）、追加 `LC_LOAD_DYLIB`、保 entitlements 重签、合并并独立签名 `launchd.plist(.sig)`、计算 CDHash 与 `constraintCategory` 写入 `owner-trust.bundle`——这些必须在打包 `boot.img` 前离线算好并交由 DarwinBoot 在开机前注入内核，运行期内核无法也不应伪造签名。
- **应当收进内核可扩展驱动（运行期）的能力**：开机预 `launchd` 阶段的 VFS 联合叠挂（表/清单驱动）、挂接状态发布至 `HWMonitor`、按 OS Profile 查表提供 `NativeSandboxGrantProcess` 进程白名单与 OS 服务发布属性。

### 0.3 非目标（明确排除出 SysHook 的范围）
对 `patches/xnu/series` 全部 20 条补丁逐条盘点后，**仅 4 条 `dagu-*-mount.patch` 合并归入 SysHook；其余 16 条不属于 SysHook，保持独立**：
- **核心硬件/内核机制补丁（7 条）**：`dagu-display-video-physical.patch`（帧缓冲物理映射）、`dagu-premodload-lock-order.patch`（OSKext AB-BA 死锁修复）、`dagu-build-driverkit-headers.patch`（离线头文件）、`XnuPrelink`×2（预链接组件）、`sheng-platform-power.patch`（PMGR）、`zzz-boot-progress.patch`（早期进度）。
- **内核诊断/崩溃日志补丁（4 条）**：`dagu-lockdown-trace.patch`、`dagu-death-report.patch`、`dagu-procdiag-export.patch`、`dagu-log-kprintf-panic.patch`。
- **早期平台注册、Data 等待与只读导出（5 条）**：`dagu-ufs-storage-runtime.patch`、`dagu-gpu-bringup-register.patch`、`dagu-video-register.patch`、`dagu-data-mount-wait.patch`、`dagu-filecat-export.patch`（`dagu-filecat-export.patch` 保留给 USB 控制台，SysHook 内部复用同模式实现读文件，不直接耦合 `dagu_cat`）。

---

## §1 现状实证与硬预算红线

### 1.1 现状痛点（全部来自当前源码实证）
1. **XNU 补丁行号强耦合**：`native_gpu_addon_prepare()` 本身位于上游 arch 层补丁 `UniXNU/patches/xnu/zzy-native-gpu-addon-mount.patch`（`bsd/kern/kern_exec.c:7667`），后接 `zzyb-native-cryptex-os-view.patch`。dagu 在其内部连续叠了 4 条补丁：
   - `patches/xnu/dagu-audio-addon-mount.patch`
   - `patches/xnu/dagu-lockdown-pairtrust-mount.patch`
   - `patches/xnu/dagu-bt-addon-mount.patch`
   - `patches/xnu/dagu-wifi-addon-mount.patch`
   外加 10 个裸全局 `int dagu_*_{stage,status}`，其中 `package/Media/Audio/usb/DaguAudioCommands.cpp:510` 直接 `weak_import` 了 `dagu_audio_hal_stage`。
2. **用户态构建实际是 9 步脆弱 DAG（含 2 步手工缺口）**：
   - `[0]` `dagu-gpu-metal-bridge-variant.py`（隐式前置）→ `[1]` `dagu-gpu-metal-plugin-variant.py` → `[2]` 手工 `make-gpu-addon.py --publish`（10 entries）→ `[3]` 手工 `addon-add-dir.py audio`（13 entries）→ `[4]` `build-dagu-media-audio-hal.py` → `[5]` `dagu-lockdown-pairtrust.py`（15 entries）→ `[6]` `dagu-bt-userland.py`（18 entries）→ `[7]` `dagu-wifi-userland.py`（27 entries）→ `[8]` `dagu-diag-userland.py`（28 entries）→ `[9]` `build-dagu-owner-trust.py`。
   - `xpc/launchd.plist(.sig)` 被 `wifi` 与 `diag` 两个脚本先后改写与重签，产生被废弃的 `superseded_cdhash`，靠人工提示剔除。
   - `build-boot.sh:105` 将 `owner-trust.bundle` 写进 `$UNIXNU/build/adreno-metal-plugin/owner-trust.bundle`，与上游同名产物冲突。
   - 上游 `UniXNU/scripts/addon-add-dir.py:31-40` 写入侧不校验 `..`/前导 `/`/非法 `mode`，而内核解包器会整包 `EINVAL` 拒收。
3. **沙箱进程白名单硬编码且重复**：
   - `package/Backlight/DaguBacklight.cpp:327`：`"backboardd"`
   - `package/Media/Audio/hal/DaguAudioService.cpp:490`：`"audiomxd,mediaserverd"`
   - `package/Adreno650/services/AGXAccelerator.cpp:84-90` 与 `A650Publish.cpp:1539-1544`：34 项 iPadOS 进程列表**逐字节重复两遍**（连同 `MetalPluginName`/`MetalPluginClassName`）。

### 1.2 实测硬预算红线（设计必须正面受其约束）

| 编号 | 约束项 | 源码/产物依据 | 当前实测值 | 剩余余量 | 对 SysHook 的影响 |
|---|---|---|---|---|---|
| **A1** | **payload FAT 镜像 160 MiB 上限** | `payload.py:96-111`；实测 `payload.img = 167,772,160 B` | `kernel 138.1 MB + addon 25.1 MB + seed 1.5 MB + trust 62 KB` | **≈ 3.0 MB (1.8%)** | **最硬红线**：`hooks.manifest` 仅 ~1–2 KB 无影响；但未来若新增大体积用户态二进制，必须先把 11.4 MB 壁纸迁到 Data seed 或把 `[payload] size_mib` 提到 192 MiB（256 MiB 不启动） |
| **A2** | **GpuAddon 物理区 64 MiB 上限** | `DarwinBoot.c:929`、`NativeRamBlock.cpp:704` | `25.09 MB` | `~38.9 MB` | 受 A1 提前卡住 |
| **A3** | **kernel_args ≤ 1000 B** | DarwinBoot 1024 B 缓冲，`payload.json` 实测 | **797 B（50 个参数）** | **≈ 203 B** | 用 `hooks.manifest` 取代每 hook 一个 `*-addon=1` 参数，**立刻释放 ~40 B**，以后新增 hook **0 字节增长** |
| **A4** | **addon 条目数 ≤ 4096、路径 ≤ 160 B（含 NUL）** | `kern_exec.c:7414,7436` | `28` 条，最长 `61 B` | 充足 | 充裕 |
| **B2** | **pid 1 `scratch` 页布局（至少 4 KiB）** | `kern_exec.c:8307-8311`、`8147-8152`、`7230-7231` | `0x100..0x350` APFS 占用；`0x600` 同步复用；`0xA00` cryptex；`0xC00..0xCC0` mkdir/unlink | 顺序复用 `0x600` 安全 | **严禁**再往上新开偏移撞 `0xC00`；SysHook 内所有 mount 串行复用同一 `0x600` 槽 |
| **B7** | **Data 卷 `/private/var/ngpu/` 永不自动删旧文件** | `kern_exec.c:7351`（`native_gpu_addon_equal` 只跳过相同写） | 旧 hook 删除后文件仍残留 | — | 见 §3.4 & §4.2：**每 hook 独占源子目录 + manifest 显式列举才挂载**，彻底隔离陈旧残留 |
| **C5** | **AMFI Launch Constraint `category=7`** | `TrustCacheEntry2_t` byte 22、`build-dagu-owner-trust.py:43-45` | `lockdownd` 等 launchd daemon 需 `cat=7`，上游 `trust-append-module.py:18` 硬编码 `0` | — | **绝不可**改回上游 trust builder；必须保留 `build-dagu-owner-trust.py` 并由编排器驱动 |

---

## §2 总体架构：双层解耦模型

```text
════════════════════════════════════════════════════════════════════════════════
                       Layer A：构建期（Mac 主机，离线）
════════════════════════════════════════════════════════════════════════════════

  UniXNU-dagu/package/_SysHook/hooks/
  ├── common/                           # 跨 OS 共享用户态源码与规则模板
  └── <os-profile>/                     # 与 board.toml [board].os_profile 同名
      ├── profile.toml                  # 本 OS 的 hook 启用列表、优先级、OS 校验常量
      └── units/*.toml                  # 每个独立 hook 单元（单源目录 / launchd delta / trust）
                     │
                     ▼  scripts/dagu/compose-hooks.py（单趟确定性编排）
       ┌─────────────┼─────────────────────────────┬──────────────────────────┐
       ▼             ▼                             ▼                          ▼
  ① hooks.manifest ② xpc/launchd.plist(.sig)  ③ build/hooks/addon.bin   ④ build/hooks/hooks-trust.json
  (挂载声明清单)    (单次二进制合并 + 4KiB签名)   (全量NGPUADD2预校验)     (精确活跃CDHash+全40-hex category)
                                                   │                          │
                                                   │                          ▼ build-dagu-owner-trust.py
                                                   │               ⑤ build/hooks/owner-trust.bundle
                                                   │                          │
                                                   └──────────┬───────────────┘
                                                              ▼ _work/tools/build/build-boot.sh
                                                    boot.img (kernel + payload + trust + addon)
                                                      ※ ../UniXNU/ 零源码改动、零产物覆写

════════════════════════════════════════════════════════════════════════════════
                      Layer B：运行期（设备内核，单次启动）
════════════════════════════════════════════════════════════════════════════════

  [1] bsd_init() (bsd/kern/bsd_init.c:810)
        └─► dagu_video_module_init() ─► dagu_board_init_run_early() ─► hw_mon_init() ★ HWMonitor 已就绪
  [2] vfs_mountroot() (:1039)
  [3] bsdinit_task() ─► load_init_program() (kern_exec.c:8302)
        ├─► mach_vm_allocate_kernel(scratch)   (pid 1 用户态 1 页 ≥ 4 KiB)
        ├─► native_owner_cache_prepare()       (SystemOS)
        ├─► native_owner_data_prepare()        (Data)
        │     └─► native_gpu_addon_prepare(p, scratch)        [上游 arch 补丁，不改其框架]
        │           ├─► native_gpu_addon_install()            解包 addon.bin → /private/var/ngpu/*
        │           ├─► 上游 GPU/daemons/wallpaper 叠挂        保持原样
        │           ├─► ★ dagu_syshook_mount_all(p, scratch, &ops)  [唯一设备侧薄补丁 ~35 行]
        │           │      │
        │           │      ▼ package/_SysHook/ (libDaguSysHook.a，零 XNU 私有头)
        │           │      ├─► ops->read_file("/private/var/ngpu/hooks.manifest")
        │           │      ├─► 无堆解析每条挂载项，按可选 boot_arg 过滤
        │           │      ├─► 顺序调 ops->union_mount()（内核侧复用 scratch+0x600 + 置 native_bindfs_boot_mount）
        │           │      └─► 将每条 (stage, status) 写入静态表并立即发布至 HWMonitor (hook.<name>.*)
        │           ├─► native_cryptex_os_view()
        │           └─► native_gestalt_cache_drop() / native_ls_store_drop()
        └─► load_init_program_at_path("/sbin/launchd")        此时所有叠挂与 launchd.plist 已生效
  [4] 后续硬件驱动注册服务（Backlight / Audio / GPU ...）
        └─► registerService() 之前调 dagu_syshook_sandbox_clients(role) 查 OS Profile 白名单
            └─► setProperty("NativeSandboxGrantProcess", ...)  → 供 IOUserClient.cpp:4341 匹配放行
```

---

## §3 内核侧规格：`package/_SysHook/`（`libDaguSysHook.a`）

### 3.1 目录落点与归档边界
- **不并入 `libDaguCommon.a`**，独立成 `package/_SysHook/` → `scripts/dagu/dagu-syshook.py` → `build/dagu-syshook/libDaguSysHook.a`，在 `configs/dagu_defconfig` 的 `CONFIG_XNU_EXTRA_LD_ARCHIVES` 追加一条 `-Wl,-force_load,{tree}/build/dagu-syshook/libDaguSysHook.a`（并登记到 `board.toml` 紧随 `dagu-common.py` 之后）。
  - 理由：保持 Layer 0 `libDaguCommon.a` 的“无 OS 策略通用底座”纯度，避免污染 `dagu-common.py` 的强符号互斥门禁。
- **构建门禁（与 `dagu-common.py` / `dagu-epss.py` 同规格）**：
  1. 仅 `#include "types.h"` 与 `package/Common/hwmonitor/HWMonitor.h`，**零 XNU 私有头文件**；
  2. 若含 `.c` TU，强制 `-iquote package/Common` + `-M` 依赖探测 `assert_types_h_is_ours`（防 `xnu-work/osfmk/libsa/types.h` 静默遮蔽）；
  3. 过 `macho_gate.py`：**0 `__DATA,__mod_init_func`、0 `__GLOBAL__sub_I_*` 静态构造器**；
  4. 强符号导出检查：`assert_required_symbols` 校验 `_dagu_syshook_mount_all`、`_dagu_syshook_get_mount_status`、`_dagu_syshook_sandbox_clients`、`_dagu_syshook_handle_command`。

```text
package/_SysHook/
├── SysHook.h                     # 冻结 C ABI（纯 types.h，零 XNU 头）
├── core/
│   ├── SysHookManifest.h         # 纯文本 hooks.manifest 无堆解析器（header/TU）
│   ├── SysHookMount.cpp          # 清单驱动 + 硬表兜底挂载、HWMonitor 节点发布、状态表
│   └── SysHookConsole.cpp        # `syshook.status` / `syshook.sandbox` / `syshook.help`
├── profiles/
│   ├── SysHookProfile.h          # OS Profile 策略表接口（sandbox role、OS quirks、服务属性）
│   ├── SysHookProfileIpados17.cpp# iPadOS 17.7.11 (21H461) 策略表（默认启用）
│   └── SysHookProfileMacos.cpp   # 预留扩展骨架（按编译宏或 profile 选择，不编进 iPadOS 镜像）
├── hooks/                        # 构建期声明式 OS Hook 清单（按 os_profile 分目录）
│   └── ipados-17.7.11-21H461/
└── tests/
    ├── test_syshook.cpp          # 全路径 host 单测（ASan/UBSan + 真 HwMonRegistry + 假 KernelOps）
    └── run-host-tests.sh         # 自动纳入 scripts/check-device.sh
```

### 3.2 冻结 C ABI（`SysHook.h`）

```c
#pragma once
#include "types.h"

#ifdef __cplusplus
extern "C" {
#endif

#define SYSHOOK_MAX_MOUNTS      24u
#define SYSHOOK_MAX_NAME        32u
#define SYSHOOK_MAX_PATH        160u
#define SYSHOOK_MANIFEST_MAX    8192u   /* 与 dagu_cat / 单页栈+静态缓冲安全上限一致 */

/* 内核侧提供的最小回调表 —— 所有 XNU 私有结构（proc_t / mount_args / copyout /
 * native_bindfs_boot_mount / vnode_open / PE_parse_boot_argn）全部封装在 kern_exec.c 内。 */
typedef struct SysHookKernelOps {
    /* 执行单次 bindfs MNT_RDONLY|MNT_UNION 挂载（内核侧同步复用 scratch+0x600，
     * 并在 mount 前后置位/清零 native_bindfs_boot_mount 以保留 BINDM_FORCE_ROOT 语义）。
     * stage 语义与原 native_gpu_addon_mount 逐项等价：
     *   1=源缺失(自门控跳过), 2=源就绪, 3=mount成功, 4=keeper可见, 5=probe可见。 */
    VOID (*union_mount)(VOID *proc_ctx, UINT64 scratch,
                        const CHAR8 *source, UINTN source_size,
                        const CHAR8 *point, UINTN point_size,
                        const CHAR8 *keeper, const CHAR8 *probe,
                        INT32 *out_stage, INT32 *out_status);

    /* 读取单个只读文本文件（如 /private/var/ngpu/hooks.manifest），最多 cap-1 字节并补 NUL。
     * 返回 0 表示成功，负值表示 -errno（如 -ENOENT）。 */
    INT32 (*read_file)(VOID *proc_ctx, const CHAR8 *path,
                       CHAR8 *buf, UINTN cap, UINTN *out_len);

    /* 读取 uint32 boot arg；存在返回 TRUE 并写入 *out_val，否则 FALSE。 */
    BOOL (*boot_arg_u32)(const CHAR8 *name, UINT32 *out_val);

    /* 读取字符串 boot arg（用于 syshook-skip=<name> 应急跳过单条 hook）。 */
    BOOL (*boot_arg_str)(const CHAR8 *name, CHAR8 *buf, UINTN cap);

    /* 内核日志回调（映射到 printf）。 */
    VOID (*log_line)(const CHAR8 *line);
} SysHookKernelOps;

/* 开机预 launchd 唯一入口：由 kern_exec.c 的 native_gpu_addon_prepare() 弱调用。
 * 返回实际尝试挂载的条目数（>=0）。 */
INT32 dagu_syshook_mount_all(VOID *proc_ctx, UINT64 scratch,
                             const SysHookKernelOps *ops);

/* 查询某条挂载结果（供驱动/控制台使用，替代散落的 extern int dagu_*_stage）。
 * 找到返回 TRUE；未找到返回 FALSE（*out_stage=0, *out_status=0）。 */
BOOL dagu_syshook_get_mount_status(const CHAR8 *name,
                                   INT32 *out_stage, INT32 *out_status);

/* 硬件驱动角色枚举 —— 驱动只声明角色，不硬编码 OS 进程名。 */
typedef enum SysHookSandboxRole {
    SYSHOOK_ROLE_GPU       = 0,
    SYSHOOK_ROLE_BACKLIGHT = 1,
    SYSHOOK_ROLE_AUDIO     = 2,
    SYSHOOK_ROLE_VIDEO     = 3,
    SYSHOOK_ROLE_SENSORS   = 4,
    SYSHOOK_ROLE_COUNT
} SysHookSandboxRole;

/* 返回当前 OS Profile 对该角色应设置的 NativeSandboxGrantProcess 逗号分隔串；
 * 返回 NULL 表示该角色在当前 OS 无需额外沙箱放行。 */
const CHAR8 *dagu_syshook_sandbox_clients(SysHookSandboxRole role);

/* 返回 OS 强耦合服务属性（如 GPU 的 MetalPluginName / MetalPluginClassName）。 */
const CHAR8 *dagu_syshook_gpu_metal_plugin_name(VOID);
const CHAR8 *dagu_syshook_gpu_metal_plugin_class(VOID);

/* USB 控制台命令族 `syshook.*`（syshook.status | syshook.sandbox | syshook.help）。 */
BOOL dagu_syshook_handle_command(const CHAR8 *cmd, CHAR8 *out, UINTN cap);

#ifdef __cplusplus
}
#endif
```

### 3.3 XNU 唯一设备补丁规格（`patches/xnu/dagu-syshook-mount.patch`）
- **删除**：`dagu-audio-addon-mount.patch`、`dagu-lockdown-pairtrust-mount.patch`、`dagu-bt-addon-mount.patch`、`dagu-wifi-addon-mount.patch`（4 条合并为 1 条）。
- **落点**：仍在 `bsd/kern/kern_exec.c` 的 `native_gpu_addon_prepare()` 内——位于上游 wallpaper 叠挂之后、`native_cryptex_os_view()` 之前。**不改 `../UniXNU/patches/xnu/zzy-native-gpu-addon-mount.patch`**。
- **补丁体（仅 ~45 行）做 4 件纯胶水事**：
  1. `syshook_kern_union_mount(...)`：直接转发给本文件已有的 `native_gpu_addon_mount(p, scratch, 0x600, source, source_size, point, point_size, keeper, probe, &st, &rc)`（同步复用 `0x600`，`native_bindfs_boot_mount` 置位/清零与 `BINDM_FORCE_ROOT` 100% 沿用既有逻辑，零复制！）。
  2. `syshook_kern_read_file(...)`：用 `vnode_open(path, FREAD, 0, 0, &vp, ctx)` + `vn_rdwr(UIO_READ, ...)` + `vnode_close()` 读入最多 `cap - 1` 字节（与 `dagu-filecat-export.patch` 同模式，不依赖额外符号）。
  3. `syshook_kern_boot_arg_u32/str` 与 `syshook_kern_log_line`：包装 `PE_parse_boot_argn()` 与 `printf("%s\n", line)`。
  4. 弱调用：
     ```c
     extern int dagu_syshook_mount_all(void *, uint64_t, const void *) __attribute__((weak_import));
     if (&dagu_syshook_mount_all) {
         dagu_syshook_mount_all(p, (uint64_t)scratch, &ops);
     }
     ```
- **安全约束核实**：
  - `ops->union_mount` 全程在 pid 1 单线程上下文同步顺序调用，不会与之后的 `native_cryptex_os_view()`（`0xA00`）重叠；
  - `source_size`/`point_size` 由内核侧做边界防御：`point_size <= 0xE0`（因为 `path` 在 `+0x20`、`data` 在 `+0x100`，间距 `224 B`）、`source_size <= 0x100`（`0x600 + 0x100 + 0x100 = 0x800`，绝不踩到 `0xC00`）。

### 3.4 `hooks.manifest` 运行时清单格式与解析契约
文件固定落盘为 `/private/var/ngpu/hooks.manifest`（`mode 0644`，位于未挂载的 `/private/var/ngpu` 根，绝不进入任何系统 union 目录）：

```text
# SYSHOOK-MANIFEST v1
# 字段(TAB分隔): name	boot_arg	src	target	keeper	probe
# boot_arg 为 "-" 表示无 boot arg 门控（只要在清单内且源目录存在即挂）
audio.hal	audio-addon	/private/var/ngpu/audio	/System/Library/Audio/Plug-Ins/HAL	/System/Library/Audio/Plug-Ins/HAL/BTAudioHALPlugin.driver	/System/Library/Audio/Plug-Ins/HAL/DaguAudio.driver/Info.plist
lockdown	-	/private/var/ngpu/lockdown	/usr/libexec	/usr/libexec/amfid	/usr/libexec/lockdownd
bt.lib	bt-addon	/private/var/ngpu/bt-lib	/usr/lib	/usr/lib/dyld	/usr/lib/QcaBTType0.dylib
bt.bin	bt-addon	/private/var/ngpu/bt-bin	/usr/sbin	/usr/sbin/notifyd	/usr/sbin/BlueTool
wifi.bin	wifi-addon	/private/var/ngpu/wifi-bin	/usr/libexec	/usr/libexec/launchd_cache_loader	/usr/libexec/unixnu-wpa_supplicant
wifi.xpc	wifi-addon	/private/var/ngpu/xpc	/System/Library/xpc	/System/Library/xpc/extensions.plist	/System/Library/xpc/launchd.plist
```

**解析与执行规则（无堆分配、零信任防御）**：
1. **第一行魔数校验**：必须以 `# SYSHOOK-MANIFEST v1` 开头，否则拒解析并打警告日志。
2. **字段校验**：每行恰 6 列 TAB 分隔；`name` 仅 `[a-z0-9._-]` 且 `≤ 31 B`；`src` 必须以 `/private/var/ngpu/` 开头且不含 `..`；`target`/`keeper`/`probe` 必须以 `/` 开头、不含 `..` 且 `< 160 B`（`point < 224 B`）。坏行只跳过并记 `status = -EINVAL`，不中断其他条目。
3. **全局/单条应急闸**：
   - `syshook=0`：整套 SysHook 挂载跳过（纯安全模式排障）；
   - `syshook-skip=<name>`：单条应急跳过（无需重打镜像即可禁用某条有问题的新 hook）；
   - 若行内 `boot_arg` 非 `"-"`，仍兼容检查 `ops->boot_arg_u32(boot_arg) == 1`（Phase 1 过渡期保留；Phase 2 切入 manifest-only 后，清单本身即为开关，`boot_arg` 填 `"-"`，**释放 3 个 kernel_args 槽位**）。
4. **Phase 1 兜底**：若 `hooks.manifest` 不存在（`ENOENT`，例如旧 `addon.bin` 尚未走 `compose-hooks.py`），回退到编译进 `SysHookProfileIpados17.cpp` 的内置静态挂载表（与今日 6 条挂载 100% 等价），确保 Phase 1 与 Phase 2 可独立上线验证、零耦合。
5. **状态发布到 `HWMonitor`**：每条尝试挂载后立即通过 `hw_mon_register_value` + `hw_mon_publish_i64` 发布两个节点：
   - `hook.<name>.stage`（group `hook`，`HW_MON_LVL_DETAIL`，`i64`）
   - `hook.<name>.status`（group `hook`，`HW_MON_LVL_DETAIL`，`i64`）
   - 以及汇总节点 `hook.count` / `hook.failed`（group `hook`，`HW_MON_LVL_BASIC`，`u64`）——默认 BASIC 只多 2 槽，零负担，故障时一眼可见，开 DETAIL 或 `syshook.status` 可看明细。
   - **时序已实证**：`bsd_init.c:810`（`hw_mon_init()`）严格早于 `bsd_init.c:1307`（`load_init_program()` → `native_gpu_addon_prepare()`），无需延迟暂存队列；且 `hw_mon_register_value()` 本身也不依赖 `hw_mon_init()`。

### 3.5 `NativeSandboxGrantProcess` 策略表与 16 字符契约守卫
根据 `iokit/Kernel/IOUserClient.cpp:4341-4364`（arch 层 `zzw-native-adreno-sandbox-grant.patch`）实证：
- 仅认逗号 `,` 分隔（**禁止空格、换行、分号**）、大小写敏感、无通配符；
- 匹配对象是 `proc_selfname()` 返回的 `p->p_name[0..15]`（最多 **16 字符**），判断逻辑为 `strncmp(name, at, min(L, 16)) == 0 && (L >= 16 || name[L] == 0)`。
- **硬性守卫（写进 `test_syshook.cpp` host 单测）**：
  1. 校验每个 role 返回串非空、无空白字符、无连续/首尾逗号；
  2. 校验每项长度 `1..16`（禁止写超过 16 字符让维护者误以为第 17+ 字符参与区分；对 `iconservicesagen`、`CollectionsPoste`、`PridePosterExten`、`PhotosPosterProv`、`WidgetRenderer_D`、`MTLCompilerServi` 等 16 字符截断名加源码注释注明全名）；
  3. 校验无重复条目。
- **调用方纪律**：硬件驱动（`DaguBacklight.cpp`、`DaguAudioService.cpp`、`AGXAccelerator.cpp`、`A650Publish.cpp`）**必须在 `registerService()` 之前**调用 `dagu_syshook_sandbox_clients(role)` 设属性（`DaguAudioService.cpp:487-491` 已实证）。

---

## §4 构建期规格：`package/_SysHook/hooks/<os-profile>/` + `compose-hooks.py`

### 4.1 目录组织与上游 `UniXNU/` 对齐
严格对齐 `UniXNU/profiles/os/<name>/` 命名，**不修改 `UniXNU/scripts/unixnu/profiles.py`**（绝不注册新的 `hooks:` 前缀）：

```text
UniXNU-dagu/package/_SysHook/hooks/
├── common/
│   └── ...                             # 跨 OS 共用的用户态源码/模板（或引用 package/* 源码）
└── ipados-17.7.11-21H461/              # 必须与 board.toml [board].os_profile 逐字一致
    ├── profile.toml                    # OS 身份校验（os_name, page_size=4096, stock_launchd_sha256/cdhash, ipsw_os_dmg）
    ├── gpu-metal.toml                  # 单元 1：封装 bridge-variant + plugin-variant + make-gpu-addon 产物
    ├── audio-hal.toml                  # 单元 2：封装 DaguAudio.driver（收编手工 addon-add-dir 缺口）
    ├── lockdown-pairtrust.toml         # 单元 3：21H461 lockdownd VA 补丁 + 隔离源目录 + cat=7
    ├── bluetooth.toml                  # 单元 4：QcaBTType0.dylib + BlueTool + patched bluetoothd
    ├── wifi-supplicant.toml            # 单元 5：unixnu-wpa_supplicant + launchd delta(prio=10) + fairplay 裁剪 + BlueTool 提权
    ├── wallpaper.toml                  # 单元 6：5 张壁纸（可独立开关，方便给 160 MiB FAT 腾 11.4 MB）
    └── diagd.toml                      # 单元 7：dagu-diagd + launchd delta(prio=20, PathState 按需启停)
```

在 `board.toml` 中通过现成的 `[os_overrides."<profile>"]` 机制挂接（上游 `profiles.py:62-65` 通用合并，**零上游改动**）：
```toml
[os_overrides."ipados-17.7.11-21H461".hooks]
profile_dir = "package/_SysHook/hooks/ipados-17.7.11-21H461"
enabled = [
  "gpu-metal",
  "audio-hal",
  "lockdown-pairtrust",
  "bluetooth",
  "wifi-supplicant",
  "wallpaper",
  "diagd",
]
```

### 4.2 单个 Hook 单元声明 Schema（`units/*.toml`）

```toml
[unit]
id       = "diagd"
priority = 20                     # 决定 launchd delta 与 manifest 的确定性排序（决定 CDHash）
builder  = "scripts/dagu/hooks/build_diagd.py"   # 只负责编译/补丁产出到 build/hooks/stage/diagd/，绝不碰 addon.bin 或 launchd.plist！

[[mounts]]
name     = "diagd.bin"
boot_arg = "-"                    # "-" 表示清单驱动，不再消耗 kernel_args
src      = "diagd-bin"            # 相对 /private/var/ngpu/，严格一 hook 一隔离源目录（防 B7 残留污染与 B3 意外遮蔽）
target   = "/usr/libexec"
keeper   = "/usr/libexec/launchd_cache_loader"
probe    = "/usr/libexec/dagu-diagd"

[[files]]
src      = "build/hooks/stage/diagd/dagu-diagd"
dst      = "diagd-bin/dagu-diagd"
mode     = 0o755
trust    = true
category = 7                      # 明确声明 AMFI constraintCategory（0 或 7）

[[launchd.add_jobs]]
key = "/System/Library/LaunchDaemons/org.unixnu.dagu-diagd.plist"
[launchd.add_jobs.body]
Label       = "org.unixnu.dagu-diagd"
UserName    = "root"
RunAtLoad   = false
ProcessType = "Interactive"
ProgramArguments = ["/usr/libexec/dagu-diagd"]
[launchd.add_jobs.body.KeepAlive.PathState]
"/var/mobile/Media/diag/enable" = true
```

> **针对 `fairplayd.A2` 的 v105 防回归声明语法**（必须支持精确全集后置断言，而不仅是删除键）：
> ```toml
> [[launchd.strip_mach_services]]
> job_key = "/System/Library/LaunchDaemons/com.apple.fairplayd.A2.plist"
> remove  = ["com.apple.fairplayd", "com.apple.fairplayd.versioned", "com.apple.fairplayd.xpc"]
> assert_remaining = ["com.apple.unfreed"]   # 严格全等断言：若新 OS 新增第 5 个 Mach 名直接报错中止
> ```

### 4.3 `scripts/dagu/compose-hooks.py` 单趟编排流水线
输入：`board.toml`（选定 `os_profile` 与 `enabled` 列表）+ `package/_SysHook/hooks/<os-profile>/*.toml`。
按以下 **6 个确定性步骤**一次性完成，彻底消灭串行套娃：

1. **前置自证**：
   - 验证 `profile.toml` 的 `os_name == os_profile`；
   - 若启用了任何 `launchd.*` delta，先用内置 `build_detached_codesig(page_shift=12)` 重算 stock `launchd.plist` 的 CDHash，**必须等于 `profile.toml` 记录的苹果原值**（沿用 `check_stock_cdhash()` 证据链）。
2. **并行/独立执行各单元 builder**：
   - 每个 builder 只负责把自己的产物输出到 `build/hooks/stage/<unit_id>/` + `unit-meta.json`（含产出文件 sha256 与 40-hex CDHash）；
   - **禁止**任何 builder 读取/修改 `addon.bin` 或 `launchd.plist`。
3. **单次合并与签名 `xpc/launchd.plist(.sig)`**（由 composer 独占所有权，解决 B4/B5/B6）：
   - 从只读 stock `launchd.plist` 起步；
   - 按 `(priority, unit_id)` **严格确定性顺序**依次施加 `set_fields` / `strip_mach_services`（含 `assert_remaining` 全集断言）/ `add_jobs`（校验 `Label.startswith("org.unixnu.")` 且不与 stock key 冲突）；
   - 逐 job 核对未触碰的 560+ 条 stock job 逐字节未变；
   - **固定单一路线序列化**：`plistlib.dumps(data, fmt=plistlib.FMT_BINARY, sort_keys=False)`；
   - **单次生成 4 KiB 独立签名** `xpc/launchd.plist.sig` 并算出唯一最终 CDHash（**零 `superseded_cdhash`**）。
4. **生成 `/private/var/ngpu/hooks.manifest`**：
   - 按 `(priority, unit_id)` 输出所有启用单元的 `[[mounts]]`（上游 `zzy-native-gpu-addon-mount.patch` 已有固定挂载的 `addons`/`daemons`/`wallpaper` 标 `upstream_mounted = true`，不重复写进 `hooks.manifest`）。
5. **全量预校验并一次性打包 `build/hooks/<profile>-addon.bin`**（解决 E1/A1）：
   - 校验所有四道内核约束（`1 ≤ count ≤ 4096`、`2 ≤ plen ≤ 160`、无前导 `/`、无 `..`、`mode & ~0777 == 0`、`0 < packed ≤ INT32_MAX`、`size ≤ INT32_MAX`、`total == len(bytes)`、无重名路径）；
   - 检查预算：若 `addon_bytes > 28 MiB`（或 `kernel + addon + seed + trust > payload_size_mib`），直接打印清晰字节账单并报错（不等到 `mcopy` 失败）。
6. **自动生成 `build/hooks/hooks-trust.json` 与 `build/hooks/owner-trust.bundle`**（解决 C1/C4/C7/E3/E4）：
   - 收集所有启用单元的 `trust = true` 条目 + 最终 `xpc/launchd.plist` 的 CDHash，去重并**强制全 40 字符十六进制**精确绑定 `constraintCategory`（0 或 7），调用修正后的 `build-dagu-owner-trust.py`（修掉重复检测无效与前缀匹配歧义，支持 `--manifest hooks-trust.json`）输出至 **`$ROOT/build/hooks/owner-trust.bundle`**（不再覆写 `$UNIXNU/build/`！）。
   - 同时输出 `build/hooks/hooks-build.env`（仅 2 个变量：`GPU_ADDON=...`、`OWNER_TRUST_BUNDLE=...`），`build-boot.sh` 检测到 `HOOKS_ENV` 或直接读取该 manifest 即可一步打包，**彻底告别人工拼写 8 条 CDHash 与 5 条 `:7`**。

---

## §5 正向全流程可行性验证（端到端 Walkthrough）

逐环节正向推演，确认**每一步都有已实证的前置条件与回滚保底**，无悬空假设：

| 步骤 | 执行主体 | 前置条件 | 实证可行性 | 失败时的安全降级 |
|---|---|---|---|---|
| **1. 编排** | `compose-hooks.py` | `board.toml` + `hooks/<profile>/*.toml` + 只读 IPSW DMG | `NGPUADD2` 与 `build_detached_codesig` 已有 6 个真机 addon 与 stock CDHash 自证 | 任一校验/预算超限立即非零退出，不产出半成品 |
| **2. 信任组装** | `build-dagu-owner-trust.py` | `hooks-trust.json` + Apple 基座 bundle | 维持 `TrustCacheEntry2_t` 24 B 布局、严格升序、`category=0/7`（实测 11 条真机通过） | 重复/长度≠40/无匹配直接报错 |
| **3. 镜像打包** | `build-boot.sh` → `unixnu build payload` | `addon.bin` + `owner-trust.bundle` | `payload.py:148-168` 只查首 8 字节 `NGPUADD2` 并透传 `--owner-trust-cache`，**零改 `../UniXNU/`** | 160 MiB 超限前已在步骤 1 拦住 |
| **4. 固件移交** | `DarwinBoot` → `NativeRamBlock` | `addon.bin ≤ 64 MiB`、`trust.bundle` 升序 | `DarwinBoot.c:427-442,921-942` 与 `NativeRamBlock.cpp:704` 已实证 | `EFI_COMPROMISED_DATA` 或跳过 |
| **5. 内核早启** | `bsd_init.c:810` | `libDaguCommon.a` + `libDaguBoard` 链入 | `dagu_board_init_run_early()` 先于 `vfs_mountroot()` 拉起 `hw_mon_init()`；`hw_mon_register_value()` 无 init 依赖 | 即使 `hw_mon_init()` 未跑，节点注册仍安全 |
| **6. 解包落盘** | `native_gpu_addon_install()` | Data 卷已挂、`NGPUADD2` 合法 | `kern_exec.c:7400-7480` 支持 `/private/var/ngpu/hooks.manifest`（`plen=15`, `0644`）及各隔离源目录 | 任一条目非法会整包拒写，故步骤 1 必须前置全量校验 |
| **7. SysHook 挂载** | `dagu_syshook_mount_all()` | `ops->read_file` + `ops->union_mount`（`scratch+0x600` + `native_bindfs_boot_mount`） | `0x600` 已被 6 次调用实证可顺序复用；`vnode_open/vn_rdwr` 已在 `dagu_cat` 实证；`stage 1..5` 与 `BINDM_FORCE_ROOT` 100% 保持 | manifest 缺失回退内置表；`syshook=0` 全局旁路；单条失败不阻断后续条且上报 `HWMonitor` |
| **8. 启动 `launchd`** | `load_init_program_at_path("/sbin/launchd")` | `/System/Library/xpc/launchd.plist(.sig)` 已叠挂、CDHash 在 owner trust | union mount 在 `exec /sbin/launchd` 之前完成，首次加载即生效 | 保留原 `keeper` 探针验证下层密封卷未被吞掉 |
| **9. 驱动沙箱放行** | `Backlight`/`Audio`/`GPU` → `dagu_syshook_sandbox_clients()` | 在 `registerService()` 之前设 `OSString` 属性 | `IOUserClient.cpp:4341-4364` 按逗号切分匹配 16 字符 `p_name`；host 单测强校验格式与长度 | 未知 role 返回 `NULL` 不崩溃 |

### 风险关闭汇总
- **A1（160 MiB FAT 仅剩 3 MB）**：重构本身只增 ~1.5 KB（`hooks.manifest`）+ ~15 KB（`libDaguSysHook.a`），**不会触碰红线**；且把 `wallpaper`（11.4 MB）抽成独立单元后，需要空间时一行配置即可把壁纸移出 `addon.bin` 迁到 Data seed，立刻腾出 11.4 MB。
- **B2（4 KiB `scratch`）**：所有 SysHook 挂载串行复用 `0x600`，最大占用 `0x600..0x800`，永不碰 `0xA00`（cryptex）与 `0xC00`（mkdir/unlink）。
- **B7（Data 卷陈旧残留）**：一 hook 一隔离源目录 + 仅挂载 `hooks.manifest` 列出的前缀 → 禁用 hook 后残留文件永不进入系统命名空间。
- **与 `../UniXNU/` 上游演进关系**：当前只需 1 条 ~45 行的设备侧 `patches/xnu/dagu-syshook-mount.patch`（比现有 4 条 ~150 行补丁更小、上下文面更窄）；未来若向上游提 PR 在 `zzy-native-gpu-addon-mount.patch` 尾部加入该弱调用钩子，设备侧补丁可直接归零。

---

## §6 跨 OS 迁移扩展性评估

| 目标系统 | 内核硬件驱动（`qcom/`、`Adreno650/`、`Power/`、`Sensors/`、`Wifi/`、`Bluetooth/`、`Media/`） | 仅需改动的 Hook 层（`package/_SysHook/hooks/<os-profile>/` + `SysHookProfile*.cpp`） | Hook 层之外的剩余适配面（如实评估） |
|---|---|---|---|
| **iPadOS 17.x（同代小版本）** | **100% 不动** | 仅更新 `lockdown`/`bluetooth`/`wifi` 的 VA 偏移、`LC_UUID`、stock `launchd.plist` 哈希 | 无 |
| **iOS 17.x / 18.x** | **~95%+ 不动** | 新建 `package/_SysHook/hooks/ios-18.x/` + 更新 `SysHookProfile` 沙箱列表（同为 `backboardd`/`SpringBoard` 体系） | 屏幕/手势/UI 属性（`board.toml` `[os_overrides]`）与少量新系统 kext ABI |
| **iPadOS 26 / 27（arm64e）** | **~90% 不动** | 新建 `package/_SysHook/hooks/ipados-27.x/`（`page_size` 仍 4096，需验证新 `launchd.plist` schema 与偏移） | arm64e ABI 与新 XNU 12377 内核补丁适配 |
| **macOS（如 `macos-27.3`）** | **~85%+ 不动**（底层 SoC/电源/传感器/网络/GPU 核心全复用） | 新建 `package/_SysHook/hooks/macos-*/`（删掉 `lockdownd`/iOS `launchd.plist` 缓存，切 `LaunchDaemons`）；`SysHookProfileMacos.cpp` 将沙箱白名单切为 `WindowServer`/`coreaudiod` 等 | ① 显示框架接口（`IOMobileFramebuffer` vs `IOFramebuffer`）；② 用户态插件编译目标 `-target arm64-apple-ios` → `arm64-apple-macos`；③ 若无 `zzy-native-gpu-addon-mount.patch`，只需挂接对应 OS 的启动挂载入口 |

---

## §7 分阶段实施路线与门禁清单（Checklist）

坚持**每阶段独立可编译、独立过全仓门禁、真机等价可回滚**，绝不一次性大爆炸改动：

### Phase 1：内核 `package/_SysHook/` 落地（零用户态改动，真机行为 100% 等价）
- [ ] 新建 `package/_SysHook/`（`SysHook.h`、`SysHookManifest.h`、`SysHookMount.cpp`、`SysHookConsole.cpp`、`SysHookProfileIpados17.cpp`、`tests/test_syshook.cpp`、`tests/run-host-tests.sh`）
- [ ] 新建 `scripts/dagu/dagu-syshook.py`（`-iquote` + `assert_types_h_is_ours` + `macho_gate` 0 静态构造器 + 强符号检查），接入 `board.toml` 与 `configs/dagu_defconfig`
- [ ] 将 4 条 `patches/xnu/dagu-{audio,lockdown-pairtrust,bt,wifi}-addon-mount.patch` 合并替换为 1 条 `patches/xnu/dagu-syshook-mount.patch`（`patches/xnu/series` 同步）
- [ ] 迁移 4 处 `NativeSandboxGrantProcess`（`DaguBacklight.cpp`、`DaguAudioService.cpp`、`AGXAccelerator.cpp`、`A650Publish.cpp`）及 `DaguAudioCommands.cpp`（改调 `dagu_syshook_get_mount_status("audio.hal", ...)`），并登记 `syshook.*` 命令族进 `DaguBoardCmds`
- [ ] **Phase 1 验收门禁**：
  - `bash scripts/check-device.sh` 全绿（含新 `package/_SysHook/tests` 套件：manifest 合法/恶意用例、16 字符白名单守卫、`HWMonitor` 节点发布）
  - 沿用现有 `addon.bin`（此时无 `hooks.manifest`，命中内置表）编内核刷真机：验证 6 个挂载全部 `stage=5 status=0`、GPU/背光/音频/蓝牙/Wi-Fi/`lockdownd`/`dagu-diagd` 与现镜像逐项等价，`web-diag` 节点面板可见 `hook.*` 节点

### Phase 2：构建期 `package/_SysHook/hooks/<os-profile>/` + `compose-hooks.py` 落地
- [ ] 建立 `package/_SysHook/hooks/ipados-17.7.11-21H461/`（`profile.toml` + 7 个单元 `.toml`）及 `board.toml` `[os_overrides."ipados-17.7.11-21H461".hooks]`
- [ ] 实现 `scripts/dagu/compose-hooks.py`（收编 GPU 基座与 `audio/` 手工缺口、单趟 `launchd.plist` 合并+签名、产出 `hooks.manifest` + 全量预校验 `addon.bin` + `hooks-trust.json`）
- [ ] 加固 `scripts/dagu/build-dagu-owner-trust.py`（修重复检测/全 40-hex 精确 category 匹配/支持 `--manifest`，输出路径迁离 `$UNIXNU/build/` 至 `$ROOT/build/hooks/owner-trust.bundle`）
- [ ] 更新 `_work/tools/build/build-boot.sh` 支持一键读取 `build/hooks/hooks-build.env`（不再手抄 `GPU_EXTRA_CDHASH` / `GPU_TC_CATEGORY`）
- [ ] **Phase 2 验收门禁**：
  - 对比 `compose-hooks.py` 产出的 `xpc/launchd.plist(.sig)`、`owner-trust.bundle`（逐条目 CDHash 与 category）、`addon.bin`（全部 28 条内容逐字节哈希）与现行黄金基线完全一致（仅多 1 条合法 `hooks.manifest`）
  - 真机刷机验证内核走 **`hooks.manifest` 运行时路径**（非兜底内置表），且日志打印 `syshook: manifest v1 loaded (6 mounts)`、`stage=5` 全绿

### Phase 3：清理退场与预算回收
- [ ] 将 `hooks.manifest` 内 `audio/bt/wifi` 的 `boot_arg` 切为 `"-"`，从 `board.toml` 清理冗余 `audio-addon=1 bt-addon=1 wifi-addon=1`，实测 `kernel_args` 回收 ~40 B
- [ ] 删除旧串行追加脚本中的 `addon.bin` / `launchd.plist` 重复组装代码（保留纯单单元编译/补丁 helper）
- [ ] 验证「在 `package/_SysHook/hooks/ipados-17.7.11-21H461/` 中新增 1 个最小测试 hook 并重跑 `compose-hooks.py` + `build-boot.sh`」**全程零内核重编**即在真机生效
- [ ] 更新 `_work/knowledge/repo-placement.md` 与 `_work/index.md` 登记新落点
