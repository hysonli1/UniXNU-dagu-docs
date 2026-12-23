# SysHook 架构契约：系统服务 Hook 的双层解耦

> **定位**：本文是 SysHook 的**现行架构契约**。Phase 1–3 已全部落地并真机验收通过（`D-032` / `D-036`），施工待办与迁移草稿已退出本文。
> **状态**：已落地。`check-device.sh` 全绿；真机实测 `mode=manifest records=6 failed=0`（6 条挂载全部 `stage=5 status=0`，`hook.*` 节点在线）。
> **相关**：[`soc-architecture-refactor.md`](soc-architecture-refactor.md) · [`repo-placement.md`](repo-placement.md) · [`project-mechanics.md`](project-mechanics.md)

---

## §1 为什么必须是两层

iPadOS / iOS / macOS 的系统卷是只读加密 SSV，运行期受 AMFI 代码签名 + Launch Constraint + Sandbox 强制约束，因此能力按**物理可行性**切两层：

- **构建期（Mac 主机，离线）** — 修改原版系统 Mach-O 指令、追加 `LC_LOAD_DYLIB`、保 entitlements 重签、合并并独立签名 `launchd.plist(.sig)`、计算 CDHash 与 `constraintCategory` 写进 `owner-trust.bundle`。这些必须在打包 `boot.img` 前算好交由 DarwinBoot 注入，运行期内核无法也不应伪造签名。
- **运行期（设备内核）** — 开机预 `launchd` 阶段的 VFS 联合叠挂（清单驱动）、挂接状态发布到 `HWMonitor`、按 OS Profile 查表提供 `NativeSandboxGrantProcess` 白名单与 OS 服务属性。

**净收益**：XNU 侧从 4 条叠加的 `dagu-*-addon-mount.patch` 收口为**唯一 1 条薄钩子**，此后同 OS 下新增用户态服务 Hook **无需改 XNU、无需重编内核**。

---

## §2 运行期内核侧：`package/core/OsProfile/`（`libSysHook.a`）

### 2.1 落点与门禁

独立一级模块目录 `core/OsProfile/`（原 `core/SysHook/`，保留输出归档名 `libSysHook.a` 以兼容 `configs/dagu_defconfig`，并新增 `PacCompat.h`、`OsIdentity.h`、`DaguHidStage.h` 与 `profiles/<os-profile>/OsAbiOffsets.h`）→ `build.mk` → `libSysHook.a`，在 `configs/dagu_defconfig` 的 `CONFIG_XNU_EXTRA_LD_ARCHIVES` 单独 `-Wl,-force_load`。**不并入 `libCommon.a`**，以保持 Layer 0「无 OS 策略通用底座」的纯度。

门禁（与 `Common` / `Performance` 同规格，全部为硬性）：
1. 仅 `#include "types.h"` 与 `"hwmonitor/HWMonitor.h"`，**零 XNU 私有头文件**（`build.mk` 的 `IQUOTES := core/Common`）；
2. `scripts/dagu/dagu-cc.py` 的 **types.h probe** 强制校验：`-iquote core/Common` + `-M` 依赖探测，若解析到的 `types.h` 不是 `package/core/Common/types.h` 直接 `die`（防 `xnu-work/osfmk/libsa/types.h` 静默遮蔽）；
3. 过 `scripts/dagu/macho_gate.py`：0 `__DATA,__mod_init_func`、0 `__GLOBAL__sub_I_*`；
4. 强符号导出检查：`_dagu_syshook_mount_all`、`_dagu_syshook_get_mount_status`、`_dagu_syshook_sandbox_clients`、`_dagu_syshook_handle_command`。

```text
package/core/OsProfile/
├── SysHook.h                  # 冻结 C ABI（纯 types.h，零 XNU 头）
├── core/
│   ├── SysHookManifest.h      # hooks.manifest 无堆解析器（header/TU）
│   ├── SysHookMount.cpp       # 清单驱动 + 内置硬表兜底、HWMonitor 发布、状态表
│   └── SysHookConsole.cpp     # syshook.status / syshook.sandbox / syshook.help
├── profiles/
│   ├── SysHookProfile.h       # OS Profile 策略表接口（sandbox role、quirks、服务属性）
│   ├── SysHookProfileIpados17.cpp
│   └── SysHookProfileMacos.cpp    # 预留骨架，不编进 iPadOS 镜像
├── hooks/ipados-17.7.11-21H461/   # 构建期声明式单元清单（见 §5）
└── tests/{test_syshook.cpp,run-host-tests.sh}
```

### 2.2 冻结的 C ABI

| 符号 | 语义 |
|---|---|
| `dagu_syshook_mount_all(proc_ctx, scratch, ops)` | 开机预 `launchd` 唯一入口，由 `native_gpu_addon_prepare()` 弱调用；返回实际尝试挂载条数 |
| `dagu_syshook_get_mount_status(name, &stage, &status)` | 查单条结果，替代散落的 `extern int dagu_*_{stage,status}` |
| `dagu_syshook_sandbox_clients(role)` | 返回该角色在当前 OS 的 `NativeSandboxGrantProcess` 逗号分隔串（`NULL` = 无需放行） |
| `dagu_syshook_gpu_metal_plugin_name/_class()` | OS 强耦合的 Metal 插件属性 |
| `dagu_syshook_handle_command(cmd, out, cap)` | USB 控制台 `syshook.*` 命令族 |

内核侧私有结构（`proc_t` / `mount_args` / `copyout` / `native_bindfs_boot_mount` / `vnode_open` / `PE_parse_boot_argn`）**全部封装在补丁内的 `SysHookKernelOps` 回调表**里，`.a` 只认函数指针，因此对外零 XNU 依赖。编译期上限：`SYSHOOK_MAX_MOUNTS=24`、`SYSHOOK_MAX_NAME=32`、`SYSHOOK_MAX_PATH=160`、`SYSHOOK_MANIFEST_MAX=8192`。

---

## §3 XNU 侧唯一补丁：`patches/xnu/dagu-syshook-mount.patch`

- **合并**：原 `dagu-audio-addon-mount` / `dagu-lockdown-pairtrust-mount` / `dagu-bt-addon-mount` / `dagu-wifi-addon-mount` 四条（~150 行）收口为这 1 条（~45 行）。
- **落点**：`bsd/kern/kern_exec.c` 的 `native_gpu_addon_prepare()` 内，位于上游 wallpaper 叠挂之后、`native_cryptex_os_view()` 之前。**不改** `../UniXNU/patches/xnu/zzy-native-gpu-addon-mount.patch`。
- **补丁体只做 4 件胶水事**：
  1. `syshook_kern_union_mount(...)` 直接转发已存在的 `native_gpu_addon_mount(p, scratch, 0x600, ...)`——`native_bindfs_boot_mount` 置位/清零与 `BINDM_FORCE_ROOT` 语义 100% 沿用，零复制；
  2. `syshook_kern_read_file(...)` 用 `vnode_open` + `vn_rdwr(UIO_READ)` + `vnode_close` 读至多 `cap - 1` 字节（与 `usb-console/dagu-filecat-export.patch` 同模式，不引入额外符号）；
  3. `boot_arg_u32/str` 与 `log_line` 分别包装 `PE_parse_boot_argn()` 与 `printf`；
  4. `__attribute__((weak_import))` 弱调用 `dagu_syshook_mount_all(p, scratch, &ops)`——库缺省时内核照常启动。
- **边界防御**：全部挂载在 pid 1 单线程上下文串行复用 `scratch+0x600`，`point_size ≤ 0xE0`、`source_size ≤ 0x100`（`0x600+0x100+0x100 = 0x800`），**绝不踩 `0xA00`（cryptex）与 `0xC00`（mkdir/unlink）**。

---

## §4 `/private/var/ngpu/hooks.manifest` 契约与 `hook.*` 节点

固定落盘 `mode 0644`，位于**未挂载的** `/private/var/ngpu` 根，绝不进入任何系统 union 目录。格式（TAB 分隔 6 列）：`name \t boot_arg \t src \t target \t keeper \t probe`。

```text
# SYSHOOK-MANIFEST v1
audio.hal	-	/private/var/ngpu/audio	/System/Library/Audio/Plug-Ins/HAL	.../BTAudioHALPlugin.driver	.../DaguAudio.driver/Info.plist
lockdown	-	/private/var/ngpu/lockdown	/usr/libexec	/usr/libexec/amfid	/usr/libexec/lockdownd
```

**解析与执行规则（无堆分配、零信任）**：
1. 第一行魔数必须是 `# SYSHOOK-MANIFEST v1`，否则拒解析并告警。
2. 每行恰 6 列；`name` 限 `[a-z0-9._-]` 且 `≤ 31 B`；`src` 必须以 `/private/var/ngpu/` 开头且不含 `..`；`target`/`keeper`/`probe` 以 `/` 开头、不含 `..` 且 `< 160 B`。坏行只跳过记 `status = -EINVAL`，不中断其他条目。
3. **应急闸**：`syshook=0` 整套跳过（纯安全模式排障）；`syshook-skip=<name>` 单条跳过（无需重打镜像）。
4. **内置兜底表**：`hooks.manifest` 不存在（`ENOENT`）时回退到编译进 `SysHookProfileIpados17.cpp` 的静态挂载表，与清单内容逐项等价——两层可独立验证、零耦合。
5. **状态发布**：每条挂载后立即 `hw_mon_register_value` + `hw_mon_publish_i64` 发布 `hook.<name>.stage` / `hook.<name>.status`（`HW_MON_LVL_DETAIL`，`i64`），以及汇总 `hook.count` / `hook.failed`（`HW_MON_LVL_BASIC`，`u64`）。时序已实证：`hw_mon_init()` 严格早于 `load_init_program()`，且 `hw_mon_register_value()` 本身不依赖 `hw_mon_init()`。

**B7 隔离**：Data 卷 `/private/var/ngpu/` 永不自动删旧文件，因此坚持**一 hook 一独占源子目录 + 只挂载 manifest 显式列举的前缀**，禁用 hook 后的残留文件永不进入系统命名空间。

---

## §5 构建期：`hooks/<os-profile>/*.toml` → `compose-hooks.py` → `build/hooks/*`

### 5.1 目录与声明

`package/core/OsProfile/hooks/ipados-17.7.11-21H461/`（目录名必须与 `board.toml` `[board].os_profile` 逐字一致）内含 `profile.toml`（OS 身份校验：`os_name`、`page_size=4096`、stock `launchd.plist` 的 sha256/cdhash、`ipsw_os_dmg`）+ 7 个单元：`gpu-metal` / `audio-hal` / `lockdown-pairtrust` / `bluetooth` / `wifi-supplicant` / `wallpaper` / `diagd`。

每个单元声明 `[unit]`（`id`、`priority` — 决定确定性排序进而决定 CDHash、`builder`）+ `[[mounts]]`（`name`/`boot_arg`/`src`/`target`/`keeper`/`probe`）+ `[[files]]`（`src`/`dst`/`mode`/`trust`/`category`）+ `[[launchd.*]]` delta。**builder 只产出到 `build/hooks/stage/<unit_id>/`，绝不可读改 `addon.bin` 或 `launchd.plist`。**

### 5.2 `scripts/dagu/compose-hooks.py` 单趟确定性编排（唯一编排入口）

输入 `board.toml` + `hooks/<os-profile>/*.toml`，6 步一次完成，彻底消灭旧 9 步串行套娃：
1. **前置自证**：校验 `profile.toml` 的 `os_name`；如启用了 `launchd.*` delta，先用内置 `build_detached_codesig(page_shift=12)` 重算 stock `launchd.plist` 的 CDHash，**必须等于 `profile.toml` 记录的苹果原值**。
2. **并行执行各单元 builder**，只落 `build/hooks/stage/<unit>/` + `unit-meta.json`（产出 sha256 与 40-hex CDHash）。
3. **单次合并与签名 `launchd.plist(.sig)`**（composer 独占所有权）：从只读 stock 起步，按 `(priority, unit_id)` 严格顺序施加 `set_fields` / `strip_mach_services`（支持 `assert_remaining` 精确全集断言）/ `add_jobs`；固定 `plistlib.FMT_BINARY, sort_keys=False`；单次生成 4 KiB 独立签名与唯一最终 CDHash（**零 `superseded_cdhash`**）。
4. **生成 `hooks.manifest`**：按 `(priority, unit_id)` 输出所有 `[[mounts]]`；上游已固定挂载的 `addons`/`daemons`/`wallpaper` 标 `upstream_mounted = true`，不重复写入。
5. **全量预校验 + 一次性打包 `build/hooks/<profile>-addon.bin`**：校验 `1 ≤ count ≤ 4096`、`2 ≤ plen ≤ 160`、无前导 `/`、无 `..`、`mode & ~0777 == 0`、大小上限；并**前置算字节账单**（`kernel + addon + seed + trust > payload_size_mib` 直接报错，不等 `mcopy` 失败）。
6. **生成 `build/hooks/hooks-trust.json` + `build/hooks/owner-trust.bundle` + `build/hooks/hooks-build.env`**：收集所有 `trust = true` 条目与最终 `launchd.plist` CDHash，去重后强制**全 40 字符十六进制**精确绑定 `constraintCategory`（0 或 7，launchd daemon 需 `cat=7`），调 `scripts/dagu/build-dagu-owner-trust.py --manifest` 输出 bundle（**不再写 `../UniXNU/build/`**）；env 只含 `GPU_ADDON` / `HOOKS_TRUST_MANIFEST` / `OWNER_TRUST_BUNDLE`。

### 5.3 `build-boot.sh` 自动加载

`_work/tools/build/build-boot.sh` 在调用方未显式设 `HOOKS_ENV`/`HOOKS_TRUST_MANIFEST`/`GPU_ADDON` 且 `NO_HOOKS != 1` 时，**自动加载 `build/hooks/hooks-build.env`**。优先级：显式入参 > 自动加载 > `NO_HOOKS=1`（裸 payload）。彻底告别人工拼写 CDHash 与 `:7` 后缀。

### 5.4 用户态脚本职责分离（`scripts/dagu/userland/`）

7 个手工用户态/GPU 脚本已迁 `scripts/dagu/userland/`：`build-dagu-media-audio-hal.py`、`dagu-bt-userland.py`、`dagu-diag-userland.py`、`dagu-gpu-metal-bridge-variant.py`、`dagu-gpu-metal-plugin-variant.py`、`dagu-lockdown-pairtrust.py`、`dagu-wifi-userland.py`。其中 4 个（`lockdown-pairtrust`/`bt`/`wifi`/`diag`）已完成 Phase 3 瘦身（删旧 `addon.bin` 串联与 `launchd` 合并代码，净 −1,231 行），**只保留纯单单元编译/补丁 helper 身份，编排所有权唯一归 `compose-hooks.py`**。

---

## §6 沙箱白名单：16 字符硬契约

`NativeSandboxGrantProcess` 由 `iokit/Kernel/IOUserClient.cpp` 侧匹配，规则已实证：
- 仅认逗号 `,` 分隔（**禁空格/换行/分号**）、大小写敏感、无通配符；
- 匹配对象是 `proc_selfname()` 的 `p->p_name[0..15]`，即**最多 16 字符**；判据 `strncmp(name, at, min(L,16)) == 0 && (L >= 16 || name[L] == 0)`。

**硬性守卫（写进 `test_syshook.cpp`）**：① 每个 role 返回串非空、无空白字符、无连续/首尾逗号；② 每项长度 `1..16`（对 `iconservicesagen`、`CollectionsPoste`、`PridePosterExten`、`PhotosPosterProv`、`WidgetRenderer_D`、`MTLCompilerServi` 等截断名加注释注明全名）；③ 无重复条目。

**调用方纪律**：驱动只声明角色（`SYSHOOK_ROLE_GPU/BACKLIGHT/AUDIO/VIDEO/SENSORS`），**必须在 `registerService()` 之前**调 `dagu_syshook_sandbox_clients(role)` 设 `OSString` 属性。禁止再在各驱动内硬编码进程名列表。

---

## §7 实施结果与预算

| Phase | 内容 | 结果 |
|---|---|---|
| **Phase 1** | 内核 `core/SysHook/` 落地；4 条 mount 补丁合 1 条；4 处 `NativeSandboxGrantProcess` 迁移；登记 `syshook.*` 命令族 | 已落地并真机验收（372 host checks） |
| **Phase 2** | `hooks/<profile>/*.toml` + `compose-hooks.py` 单趟编排；`build-dagu-owner-trust.py --manifest`；`build-boot.sh` 一键加载 | 已落地；28 条黄金哈希与 11 条 CDHash/category 逐字节吻合；真机 `mode=manifest records=6 failed=0` |
| **Phase 3** | 清单 `boot_arg` 切 `"-"`、清理 `board.toml` 冗余 `*-addon=1`；删除旧串行脚本中的 `addon.bin`/`launchd.plist` 重复组装；验证「加 1 个 hook 全程零内核重编」 | 已落地（`D-036`，净 −1,231 行） |

**预算结论**：payload FAT 160 MiB 是最硬红线（`hooks.manifest` ~1–2 KB，`libSysHook.a` ~15 KB，**增量不影响红线**）；`wallpaper` 已抽成独立单元，需要空间时一行配置即可腾出 11.4 MB。scratch 布局、B7 残留、AMFI `category=7` 三条已由 §3/§4/§5 的设计正面消解。
