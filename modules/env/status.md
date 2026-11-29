# env 状态

更新：2026-11-30（本机首次探测，无旧文档可依）

阶段：环境迁移中 —— 新机工具链就绪，但**构建链未验证**（无 `out/`、无 `inputs/`、`uefi-dagu/Build/` 不存在）
目标：在本机复现旧环境的完整链路：`defconfig → fetch → build kernel/firmware/payload → bootimg`，产物 sha256 与旧记录可比；设备操作（adb/fastboot）也在本机完成。

在做：清点工具链、确定还缺什么、把「旧环境前提」翻译成本机可执行步骤。

卡住：
- `inputs/` 缺失（旧环境有 `stock.fdt`、`boot_a.img`、`vendor_boot_a.img`、`dtbo_a.img`、交叉工具链），需从设备/固件包重新取或确认可不用。
- `unixnu fetch` 需要网络拉 XNU 等源码；本机网络可用性未测。
- 旧文档要求 `UNIXNU_PROBE_CAVE_BASE=0xFFFFFFF0073F92D8` 与四段 PATH，本机 `~/.zshrc` 未配置。

下一步：
1) 配 shell 环境（PATH + `UNIXNU_PROBE_CAVE_BASE`），写进 `~/.zshrc` 并验证 `echo`/`which`。
2) 在 `UniXNU/` 跑 `python3 ./unixnu status -D ../UniXNU-dagu`，确认三仓库与 lock 一致、无官方仓库脏改动。
3) 跑 `defconfig dagu_defconfig` + `fetch`，记录退出码与 `unixnu.lock` diff。
4) `build kernel` 一次，核对 `kernel.macho` sha256；再 `build firmware/payload/bootimg`。

最近验证：2026-11-30 工具探测（见 `notes.md`），全部为本机实测。
已排除：无（尚未开始试）。
