# uefi 笔记（只追加；每条：结论 — 级别 — 来源）

## 仓库与来源

- `uefi-dagu` 派生自 Mu-Silicium `fb4efb37b4ac289ce83ad94c7acb73defb87955c`（shallow clone）；板级包 `Platforms/Xiaomi/daguPkg` 从 `pipaPkg`（小米平板 6，同为 SM8250-AC）派生 — 已读取 — `uefi-dagu/README-PORT.md:5-7`「derived from Platforms/Xiaomi/pipaPkg」
- 相对 pipa 的改动：包名/GUID（`PLATFORM_GUID 988A6083-0CFE-471E-8425-C89E84601D8F`）、SMBIOS（Pad 5 Pro 12.4 / dagu / 22081281AC）、帧缓冲 1600×2560、`Binaries/dagu` 下所有 INF 路径 — 已读取 — `uefi-dagu/README-PORT.md:8`
- FD 布局沿用 pipa：base `0x9FC00000`、size `0x300000`（在 dagu 原厂树里确认该窗口空闲） — 已读取 — `uefi-dagu/README-PORT.md:9`
- 固件 DTB = 平板自己的 `/sys/firmware/fdt`：939,166 B，sha256 `11debe3b…9784` — 已读取 — `uefi-dagu/README-PORT.md:10`
- 已知偏差：`Project-Silicium/Device-Binaries` 没有 dagu 目录，`scripts/prepare-dagu-firmware.py` 把 `Binaries/pipa` 拷成 `Binaries/dagu`，因此 UFS/display/PMIC/USB 驱动是 **pipa 的 SM8250 构建** — 已读取 — `uefi-dagu/README-PORT.md:14-16`
- `MemoryMapLib.c` 仍是 pipa 的表，但每个 DDR 区都对照过 dagu 的 reserved-memory（PIL 到 `0x92700000`、Display Reserved `0x9C000000+0x2400000`、UEFI FD/stack `0x9FC00000..0x9FFFF000` 空闲） — 已读取 — `uefi-dagu/README-PORT.md:20`
- `uefi-dagu/Status.md`（233 KB）是**上游设备支持矩阵**，不是本板进度 — 已读取 — `head -12 uefi-dagu/Status.md`「Supported Devices / Exynos Devices…」

## 启动链（已实测的一段）

- 验证过的链：`ABL（读 boot.img header v1）→ BootShim（拷 FD 到 0x9FC00000，保留 x0=DT 指针）→ SEC（存 x0、建 entry-argument HOB、映射内存、跳 DXE）→ DXE（UniXNURamDiskDxe 发布 initrd 为 BlockIo）→ FAT 驱动挂 payload 卷 → UniXNU 应用显示菜单` — 已实测（历史环境） — `_work/archive/MILESTONE-2026-11-14-MENU.md:17-25`
- 板上实测值：DT 指针 x0 `0xA3DFE000`、DT 大小 `0xE5902`、payload `0xA3FFF000-0xAFFFF000`（192 MiB）、UEFI FD `0x9FC00000`/`0x300000`、DXE heap `0x92F00000`/`0x8D00000`（141 MiB）、log buffer `0x9E400000`/`0x100000` — 已实测（历史环境） — `_work/archive/MILESTONE-2026-11-14-MENU.md:27-36`
- 菜单：UniXNU 0.1.0，条目 `UniXNU / Restart / Power off`，配置从 `\EFI\UniXNU\unixnu.toml` 读 — 已实测（历史环境） — `_work/archive/MILESTONE-2026-11-14-MENU.md:8-9`

## 两处必须保留的 fork 改动

- **BootShim image_size**：上游只写 `FD_SIZE`，UniXNU 的 bootimg 要求该字段描述「shim + 固件卷」，本树改成 `(_Payload - _Head) + FD_SIZE`；不改则 bootimg 报 `the ARM64 image header does not describe the shim plus the firmware volume` — 已读取 — `uefi-dagu/README-PORT.md:29-33`
- **SEC 入口参数交接**：上游 `fb4efb37` 不保存 bootloader 的 x0，也不产出 `UniXNURamDiskDxe`/`DarwinBoot` 需要的 entry-argument HOB（GUID `DAEE82E6-8090-4E72-BFB9-78C13CD4E359`）；缺它 payload 卷永不发布、菜单无条目。本 fork 在 `AArch64/ModuleEntryPoint.S` 把 x0 存进 `mSecEntryArgument`，SEC 里再发 HOB — 已读取 — `uefi-dagu/README-PORT.md:35-45`

## 坑（12 条，全在菜单里程碑里）

- 典型：`ENABLE_SECUREBOOT` 空值 → 预处理错误（必须 `"0"`）；DXE heap 太小 → TzDxe `ASSERT Out of Resources`；DEBUG 构建 → DxeCore `Page.c(1803)` 断言，改 RELEASE；RELEASE 无日志 → `DEBUG()` 被 `MDEPKG_NDEBUG` 编译掉，需 DebugLib 覆写把 DEBUG 路由到 DebugPrint；ABL 往同一分区写自己的 UEFILOG 会破坏我们的 FAT 链 → 读取器回退到连续簇，通道仍不可靠 — 已实测（历史环境） — `_work/archive/MILESTONE-2026-11-14-MENU.md:38-52`
- SEC 里直接读 DT 会同步异常：SEC 跑在 ABL 映射上，`0xA3DFE000` 在那没映射；FDT 解析移到 DXE，并映射 `0xA0000000+0x1B000000` — 已实测（历史环境） — `_work/archive/MILESTONE-2026-11-14-MENU.md` 第 9 条
- 板级日志组件：`package/DaguPkg/Library/DaguDebugLib`（控制台 + 1 MiB RAM log buffer，不过滤等级）、`package/DaguPkg/Driver/DaguLogDxe`（解析启动 FDT、屏幕留一行摘要、把 buffer 写到 FAT 分区） — 已读取 — `_work/archive/MILESTONE-2026-11-14-MENU.md:62-64`

## 配置落点（`board.toml`）

- `[firmware]`：config `dagu`、dsc `Platforms/Xiaomi/daguPkg/dagu.dsc`、fd `Build/daguPkg/{target}_CLANGPDB/FV/SILICIUM_UEFI.fd`、submodules、preflight `scripts/prepare-dagu-firmware.py`、packages 里 `{tree}/kits/dagu` 让设备仓 `package/` 以 kit 形式挂进构建 — 已实测 — `board.toml:117-142`（2026-11-30 读取）
- `[firmware.defines]`：`DEVICE_MODEL="dagu"`、`ENABLE_SECUREBOOT="0"` — 已实测 — `board.toml:159-161`
- `[payload]`：`volume="DAGU"`、`dram_size=0x1c0000000`、`size_mib=160`、`loader="firmware"`、`title="UniXNU - iPadOS 17.7.11"`、`skip_setup_tool="scripts/seed-data-dagu-prefs.py"` — 已实测 — `board.toml:168-176`

## 菜单布局（从 archive/MENU-LAYOUT 提炼）

- dagu 走竖屏路径 `DrawFramePortrait()`（`UniXNU` 的 `Ui.c`）；在横屏尾段改 `RowHeight` 对本站**无效** — 已读取 — `_work/archive/MENU-LAYOUT.md:27-38`
- 源码实际值：`Top = Ui->Height / 20`（`Ui.c:495`）、logo 上限 `Ui->Height / 4`（`Ui.c:514`）；另有两处 `/28`、`/8` 的说法来自未提交实验，别引用 — 已读取 — `_work/archive/MENU-LAYOUT.md:9-24`
- 四个条目时第四张卡（Tools）不绘制（源码即如此）；修法是改 `[ui] scale`，不动官方树 — 已读取 — `_work/archive/MENU-LAYOUT.md:63-135`
- 菜单自身按 1600×2560 portrait、scale 5；与 iOS 侧 `[adt.chosen] display-scale=2` 是两个独立标度 — 已读取 — `_work/archive/MENU-LAYOUT.md:3`
