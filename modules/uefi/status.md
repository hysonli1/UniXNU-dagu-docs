# uefi 状态

更新：2026-11-30（从 `_work/archive/` 与 `uefi-dagu/` 原稿重建；最后实测 2026-11-20 前后，**历史环境**）

阶段：UEFI 阶段已可用——`boot.img` 能起 Mu-Silicium、发布 payload 卷、显示 UniXNU 0.1.0 菜单、选条目进 DarwinBoot；板级包是 `uefi-dagu/Platforms/Xiaomi/daguPkg`（从 pipaPkg 派生）。本机 `uefi-dagu/Build/` 不存在 ⇒ **固件未在本机构建过**。
目标：固件在本机可重复构建（同 sha256 或可解释差异）；板级内存图/驱动二进制从 pipa 借用改为 dagu 实测值；菜单与 payload 卷稳定。

在做：无活跃开发（最近工作是显示侧 `package/DaguDisplayGlue.cpp`，已划到 display 模块）。

卡住：
- 本机缺 `uefi-dagu/Build/`、子模块（`Binaries`、`Common/Mu`、`Common/Mu_OEM_Sample`、`Silicium-ACPI`）与 edk2 依赖，固件链路未验证。
- Qualcomm DXE 驱动仍是 **pipa 的 SM8250 二进制**（`prepare-dagu-firmware.py` 把 `Binaries/pipa` 拷成 `Binaries/dagu`）——已知偏差，未替换成 dagu 原厂提取物。
- `MemoryMapLib.c` 仍是 pipa 的内存表（每个 DDR 区已对照 dagu reserved-memory 核过，但不是 dagu 自己的表）。

下一步：
1) 本机初始化 `[firmware] submodules` + edk2 依赖，跑 `./unixnu build firmware -D ../UniXNU-dagu --uefi ../uefi-dagu`，记录退出码与 `SILICIUM_UEFI.fd` 大小/sha256（旧产物 3,145,728 B）。
2) 从线刷固件包/设备提取 dagu 自己的 QcomPkg DXE 驱动，替换 pipa 借用（需先在设备上确认可读）。
3) 复核菜单行为与 `[payload] size_mib`（当前 160）是否仍匹配，并确认 `boot.img` 头部描述 shim+FD（见 notes 的 BootShim 改动）。

最近验证：2026-11-14 菜单里程碑——`boot-release3.img` 203,370,496 B，sha256 `f5fceffc…20de`，`fastboot boot` 起菜单（`_work/archive/MILESTONE-2026-11-14-MENU.md:9-11`，历史环境）。
已排除：`ENABLE_SECUREBOOT` 留空（空值是预处理错误，必须 `"0"`）；BootShim 只写 `FD_SIZE`（bootimg 报「header does not describe the shim plus the firmware volume」）；DXE heap 51 MiB（TzDxe `ASSERT Out of Resources`，改 141 MiB）；DEBUG 构建（DxeCore `Page.c(1803)` 断言）；上游 SEC 不保存 x0（payload 卷不发布，菜单空）。
