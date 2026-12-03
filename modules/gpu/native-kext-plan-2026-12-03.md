# 真 kext 计划（2026-12-03，只读调研）

## 结论
**不需要真 kext，而且在本镜像里"真 kext"走不通。** `class AGXAccelerator : public IOAcceleratorES` 在"静态链接进内核"的形态下就能成立：本地声明基类 + `.set` 绝对地址绑定 + 延后执行的静态初始化器。三件套本仓/上游都已有实现，且审计地址与本板镜像逐字节吻合（§3）。

## 1. 现状：kernelcache 与 kmod 表谁生成
- 30 个 kext **不是本地编译**，是 IPSW 原始 kernelcache 里的 Apple 镜像被重放置/重定位。选择集 = `UniXNU/profiles/os/ipados-17.7.11-21H461/profile.toml:36`（roots），由 `UniXNU/scripts/unixnu/kernel.py:336` 的 `prelink()` 以 `--root` 传入（:379-393）。
- `UniXNU/kits/XnuPrelink/emit_prelink.py` 读原 cache 的 `_PrelinkInfoDictionary`（:129-133），只复制选中 component 的段（:163-190），最后重写 `__PRELINK_INFO:__info`（:267-272）。
- `module_entrypoints` 生成者即 emit_prelink.py:225-238：从原 cache 的 `_PrelinkKmodInfo` 取 `kmod_info`，`start/stop` 在 +180/+188，加 profile slide。**kmod 表纯继承，本地从不合成。**
- 内核本体 = XNU 源码编译 + `board.toml:39-58` archives 的静态库 `-Wl,-force_load`（`UniXNU/scripts/build-xnu-4k-baseline.sh:654-656`、`:662-664`）。GPU 由 `build-dagu-gpu-kernel.py`（`libDaguGpuKernel.a`，:137）→ `build-dagu-a650-gmu.py:306` 追加进载体 `build/sheng-ufs/libShengUfs.a`。

## 2. 本地 kext 通路：不存在
- `components.toml` 的 `kind=driver` 全部只产出 `.a`；两仓无任何生成 kext bundle / `__kmod_info` / `Info.plist`（内核侧）的步骤。唯一写 `Info.plist` 的是用户态 bundle（`UniXNU/scripts/build-adreno-metal-plugin.py:144`）。
- `UniXNU-dagu/package/NativeUfs-dagu/Info.plist` **无任何脚本读取**，`CFBundlePackageType=KEXT` 与 personality 都是死配置。
- XNU 有 builtin kext 机制（`prelink.h:40-41`、`OSKext.cpp:1111-1129`、`:2218-2230` 的 `ModuleIndex`），但原 cache 与产物都只有 `__info`，没有 `__kmod_info/__kmod_start` ⇒ `gBuiltinKmodsCount==0`，本镜像未启用。
- 运行期链接同样没有：`config_kxld.h` = `NCONFIG_KXLD 0`，`OSKext.cpp:7400-7404` 在 `!CONFIG_KXLD` 下对非预链接 kext 直接拒绝（`Refusing to link non-prelinked kext ... (no kxld support)` + `kOSKextReturnLinkError`），该字符串确实存在于本板 `kernel.macho`。即真 kext 只能靠构建期预链接注入，运行期加载被拒。
- 因此 `OSBundleLibraries` 可声明，但只在 `:9580-9630` 解析、`:8364-8417` 决定 `start` 顺序，**不做符号解析**；重绑定进来的 kext 不经过 kext 加载器，我们的新代码也无法靠"被当成 kext"拿到它的运行期符号。

## 3. 关键：新内核代码 → kext 符号，prelink 不绑定
`kernel.json` 的 `bindings`（69294 = 42532 `kernel` + 26762 `component`）由 `native_prelink.py:197-230` 生成，方向只有两种：
1. kext→kext：选中 component 内指针 `target + slide`（kind `component`）；
2. kext→新内核：目标不在 collection，按原 cache 符号名在新内核唯一解析（kind `kernel`）。

站点来源是**原 cache 的 `_PrelinkLinkKASLROffsets` 列表**且只取选中 module 的站点（:206-210）；emit 只回写这批（emit_prelink.py:209-210、:264）。**没有新增站点的接口，也没有清单可登记** ⇒ 我们新增的内核代码引用 `IOAcceleratorES` 不会被自动绑定，必须在链接期自己解决。

参考项目正因如此没走 prelink：`refs/other/SM8250_UniXNU-tb371fc/package/Tb371fcGpu/GpuProbe.cpp:70`（`__asm__` 改名静态初始化器）+ `:1210-1224`（load → `getClassSize()==136` → `preModLoad` → 手调 init → `postModLoad` → allocate）。本项目已有同一套材料：
- 基类声明 `UniXNU/drivers/AdrenoMetal/OriginalAcceleratorABI.h:16-21`（`class IOAcceleratorES : public IOService`，`sizeof==136` 断言）；
- 真身类 `UniXNU/drivers/Adreno740/NativeAdrenoAccelerator.cpp:16,25`；
- 绑定 `UniXNU/scripts/build-adreno740-accelerator.py:92-121`（`.set` 钉 ctor/dtor/metaclass 三符号）；
- 审计数据 `UniXNU/scripts/data/ioaccelerator-base-abi.json`：**实测 4 个入口地址的 32 字节 sha256 在本板 `kernel.macho` 上全部匹配，vtable 槽 0/7 = dtor/getMetaClass** ⇒ 该 ABI 就是本镜像的；
- `NativeUfs.cpp:3078-3095` 已是同一套 `preModLoad → 手调 init → postModLoad`。

## 4. 改动清单（按依赖顺序）
1. `package/Gpu/service/IOAcceleratorESBase.h`：vendored 复制 `OriginalAcceleratorABI.h`（记 sha），保留 136 断言。
2. `package/Gpu/service/AGXAccelerator.cpp`（新）：`class AGXAccelerator : public IOAcceleratorES`；`newUserClient` 转调现有 `AGXDeviceUserClient`（`A650Accelerator.cpp:295`），`copyProperty` 计数；导出 `dagu_accelerator_static_init()`（`__asm__("__GLOBAL__sub_I_AGXAccelerator.cpp")`）与 `native_dagu_accelerator_allocate()`。
3. `scripts/build-dagu-accelerator.py`（新，仿 a740）：`IOPlatformExpert.cpo.json` 编译记录 → 生成 `.set`（地址取自上述 json）→ `llvm-objcopy --remove-section=__DATA,__mod_init_func --globalize-symbol`（:126）→ `ar rcs libDaguAccelerator.late.a` → `ar r` 进 `build/sheng-ufs/libShengUfs.a`（同 `build-dagu-a650-gmu.py:306`）。
4. `board.toml:53` 后追加该脚本一行（必须在 :50 `build-native-ufs-dagu.py` 重建载体之后）。
5. `package/Gpu/service/A650Accelerator.cpp:492-517`：把 `mc->alloc()` 段换成 load IOGPUFamily → 136 校验 → `preModLoad(g_kernel_kmod_info.name)` → static init → `postModLoad` → allocate → init/setProperty/registerService；旧 `A650AcceleratorService` 保留为回落。

## 5. 最小可行实验
产物：`libDaguAccelerator.late.a`（late + 绑定对象）→ `libShengUfs.a` → `kernel.macho`。步骤：`build kernel` → `build payload` → `bootimg`，boot arg `dagu-gpu-start=1`。预期日志：`IOGPUFamily load=0x0`、`classSize=136`、`AGXAccelerator size=136`、service 注册成功。判定：不 panic 且 `IOServiceMatching("IOAcceleratorES")` 命中新实例。

## 6. 风险与回滚
- **绝对地址依赖镜像布局**：若 boot 期 KASLR slide≠0（本仓 boot 日志无 `kaslr:` 行，未确认），三处绑定错位 → 表现：`preModLoad`/static init 立即 panic（PC 不在 `__PLK_TEXT_EXEC`），或 metaclass 取不到 ⇒ `classSize!=136` 静默返回。回滚：删 board.toml 那行 + 还原 `A650Accelerator.cpp:492-517`，重建 kernel/payload/bootimg。
- **锁顺序**：sheng 曾因 `preModLoad/postModLoad` 与 kext 锁死锁（`UniXNU/docs/zh/devices/asteroids-filipnavara.md:243`），本板无 `OSKextRegisterBoardClasses` 补丁 → 表现：启动期 hang 而非 panic。缓解：整条路径仅 `dagu-gpu-start=1` 下执行。
- **不动 kernelcache 结构**：不新增/删除 kext，不写 `_PrelinkInfoDictionary`，`components`/`module_entrypoints`/`bindings` 全不变 ⇒ 现有启动链与 trust cache 不受影响。

## 未确认
- 本板 boot KASLR slide 实际值；IOGPUFamily start 后 `0xfffffff006aeb688` 的元类是否已填充（镜像内为 0，靠 Runtime 初始化；参考项目 gdb 证据来自同一镜像）。
- Metal 是否接受该类名/属性（需实机）。
