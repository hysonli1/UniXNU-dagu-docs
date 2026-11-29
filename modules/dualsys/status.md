# dualsys 状态

更新：2026-11-30（从 _work/archive 原稿重建；最后实测 2026-11-16，历史环境）

阶段：分区切分已完成并实测通过——两 GPT 区读回与计划镜像字节一致、Android 正常启动、根镜像已刷入 unixnu 且前缀哈希校验通过。**boot_a/boot_b 槽位切换无任何旧记录**，是本模块最大空白。
目标：同一块 UFS 上 Android + iPadOS 共存——Android 留在 boot_a、iPadOS 走 boot_b；userdata 缩到 58.67 GiB 给 Android，末段 48 GiB 新建 unixnu(sda35) 作 iPadOS 系统分区，根镜像刷进 unixnu。

在做：无（2026-11-16 之后没再动分区；本机也未接设备只读复核）。

卡住：
- **旧文档未见 boot_a/boot_b 槽位切换记录，待验证**：只到「payload 缩到塞进 slot b」和两槽 boot 的 sha256 对比，没有 `--set-active` / `current-slot` / 从 boot_b 启动的实测。`_work/index.md` 里「Android 走 boot_a、iPadOS 走 boot_b」目前无旧 docs 支撑。
- `board.toml [userdata]` 已指向 unixnu 窗口（0x113AF00..0x1D3AEFF），但构建/刷写命令仍叫 userdata：照旧跑 `build userdata` / `flash userdata` 会写错分区——靠人记，没有脚本护栏。
- 回滚只能还原 GPT，不能恢复文件系统尺寸（还原后 userdata 大于其 fs，Android 可启动但容量不回）。

下一步：
  1) 本机接设备只读复核几何：GPT 读回 + `/proc/partitions`，确认仍是 userdata 2686976..18067199 / unixnu 18067200..30650111。
  2) 查清槽位：`fastboot getvar current-slot`、`slot-count`、两槽 boot 分区 sha256，判断 iPadOS 是否真的走 boot_b，结论回填本模块。
  3) 给刷写加护栏：脚本断言目标分区名 = unixnu、镜像 ≤ 48 GiB，拒绝 `flash userdata`。

最近验证：2026-11-16 05:00 双系统切分——userdata 62,997,397,504 B（58.67 GiB）Android 正常启动；unixnu 51,539,607,552 B（48 GiB）；两 GPT 区读回与计划镜像字节一致；根镜像刷入 unixnu、前缀哈希通过（_work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:23-26、_work/archive/UFS-INVENTORY.md:1342-1346）。
已排除：F2FS 内核在线缩容 + 写表这条路线（`F2FS_IOC_RESIZE_FS` errno=11 留下 Android 拒挂载的文件系统）；「还原 GPT 就能让 Android 启动」也不成立——单变量测试还原 GPT 后 Android 仍不启动。
