# dualsys 笔记（从 _work/archive 原稿重建；最后实测 2026-11-16，旧环境）

每条：`结论 — 级别（已实测/已读取/待验证/已排除）— 来源（文件:行 + 原文片段 ≤40 字）`。`已实测` 全部发生在旧环境（Mac VM `mymac` + Windows 设备操作 + TWRP），不是本机复现。

## 一、切分后的几何（现状）
- 双系统切分完成：userdata 62,997,397,504 B = 58.67 GiB（Android 正常启动）；unixnu(sda35) 51,539,607,552 B = 48 GiB（UniXNU 根镜像）— 已实测 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:23-24 「userdata (sda34) | 62,997,397,504 字节 = 58.67 GiB」
- GPT 现状：entry34 userdata 2686976..18067199；entry35 unixnu 18067200..30650111 — 已实测 — _work/archive/MEASUREMENTS.md:24-25 「| unixnu | 35 | 18067200 | 30650111 |」
- sda 是主 LUN，逻辑块 4096 B、共 30650368 块；usable 6..30650362 切分前后未变，backup header 在 LBA 30650367 — 已实测 — _work/archive/MEASUREMENTS.md:27-29 「The usable range did not change in the split」
- super 是 sda29；boot/vendor_boot/dtbo/abl/vbmeta 都在 sde，不在 sda — 已实测 — _work/archive/MEASUREMENTS.md:30 「super is sda29, boot/vendor_boot/dtbo/abl/vbmeta are on sde」
- GPT 改动面很小：protective MBR 字节相同、usable range 不变、两个 CRC 重算；entry34 LastLBA 30650362→18067199，entry35 新建，其余 62 条字节相同 — 已实测 — _work/archive/UFS-INVENTORY.md:1304-1309 「entry 34 userdata | LastLBA 30650362 -> 18067199 |」
- userdata 保留原 start/type/GUID/属性，只丢尾部；尾部整体变成 unixnu，别的不动 — 已实测 — _work/archive/UFS-INVENTORY.md:1311 「keeps its start, type, GUID and attributes」
- 切分后主/备两个 GPT 区读回都与计划镜像字节一致 — 已实测 — _work/archive/UFS-INVENTORY.md:1346 「byte identical to the planned images」

## 二、board.toml 实际指向
- `board.toml [userdata]` 装的是 unixnu 区段，不是旧的 Android userdata — 已读取 — _work/archive/MEASUREMENTS.md:31 「now carries the unixnu range, not the old userdata one」
- 实际值：first_lba 0x113AF00 / last_lba 0x1D3AEFF / lba_bytes 4096 — 已读取 — board.toml:323-326 「first_lba = 0x113AF00」
- 注释确认旧 userdata 几何 0x290000..0x1D3AFFA 已被替换成新的 unixnu 几何 — 已读取 — board.toml:330-331 「旧的 userdata 几何 0x290000..0x1D3AFFA 已被替换」
- 因此 build/flash 默认仍按这里的几何产出并写入 userdata 镜像名下的东西 — 已读取 — board.toml:332 「build/flash 默认仍按这里的几何产出/写入 userdata 镜像」
- 根镜像必须小于该声明尺寸（当前 unixnu = 48 GiB，绰绰有余）— 已读取 — _work/archive/PROJECT-GUIDE.md:344 「镜像必须小于 board.toml 里 [userdata] 声明的分区大小」

## 三、实际方案与被否掉的路线
- F2FS 在线缩容不可用：`F2FS_IOC_RESIZE_FS` 报 errno=11 (EAGAIN)，但超级块尺寸确实变了，操作部分成功 — 已实测 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:46 「errno=11 (EAGAIN)，但超级块显示尺寸确实变了」
- 后果：TWRP 能挂载、fsck 能过，但 Android 拒绝挂载，进 MIUI 清除数据界面 — 已实测 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:47 「Android 拒绝挂载，进入 MIUI 清除数据界面」
- 单变量证明：还原 GPT（userdata 回 106 GB）保留缩容后的 fs，Android 仍不启动 ⇒ 分区表无嫌疑，问题在文件系统 — 已排除 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:49-50 「还原 GPT…Android 仍不启动」
- 无效尝试：清 fsck 标志、修 checkpoint CRC、关 MTP、最小参数挂载；pstore/misc BCB/dropbox 全无信息 — 已实测 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:52-53
- 有效方案：先写分区表，再在 TWRP 里 `Format Data` 建新尺寸文件系统，顺序反过来完全避开缩容 — 已实测 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:55
- 成功执行序：plan --size-gib 48（只计算）→ write_gpt.sh apply → 重启 recovery → Wipe/Format Data → 启动 Android — 已实测 — _work/archive/UFS-INVENTORY.md:1367-1373
- 「重启 recovery」不是可选项：格式化前不重启会给旧的大分区建文件系统 — 已实测 — _work/archive/UFS-INVENTORY.md:1370-1371 「This step is not optional」
- Android 保活：切分后 userdata 是全新 F2FS，Android 正常启动 — 已实测 — _work/archive/UFS-INVENTORY.md:1342 「fresh F2FS, Android boots normally」

## 四、根镜像刷入与校验
- 根镜像 9,382,658,048 B（8.74 GiB），转 Android sparse 后 8,811,031,268 B — 已实测 — _work/archive/PROJECT-GUIDE.md:371 「9,382,658,048 → 8,811,031,268 字节」
- 方式 A：`fastboot flash unixnu <sparse.img>`（两种方式都验证过、结果等价）— 已实测 — _work/archive/PROJECT-GUIDE.md:377-380 「两种方式都验证过，写入结果等价」
- 方式 B：TWRP 里 dd 到 /dev/block/by-name/unixnu bs=4M，再比源/分区前 64 MB sha256 — 已实测 — _work/archive/PROJECT-GUIDE.md:392-396 「分区的前 64 MB 哈希应一致」
- 9.38 GB raw 不能直接 flash：fastboot 把整镜像读进内存 → std::bad_alloc，必须先转 sparse — 已实测 — _work/archive/PROJECT-GUIDE.md:348-356 「libc++abi: … std::bad_alloc」
- 校验结论：根镜像已刷入 unixnu，前缀哈希校验通过 — 已实测 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:26 「根镜像已刷入 unixnu，前缀哈希校验通过」
- unixnu 内持久 Data store 窗口按 `1+bitmap+pages`：8,388,865 块 = 32 GiB + 1 MiB，log-reserve 262,144 块（1 GiB）— 已读取 — _work/archive/CONFIGURATION.md:136-144
- store first LBA（相对）3,931,903 = 15.0 GiB，镜像 2,290,688 块之后剩 1,640,191 块 ≈ 6.25 GiB — 已读取 — _work/archive/CONFIGURATION.md:145-147
- 内核侧分区名同步改过：`RootLayout.h` 的 "userdata" → "unixnu" — 已读取 — _work/archive/MILESTONE-2026-11-16-UFS-DUALBOOT.md:37 「分区名 "userdata" → "unixnu"」

## 五、scripts/dual_sys/ 各脚本用途（只读头部注释，未运行）
- `gpt.py`：校验常规 GPT 并把 userdata 尾部预留给 UniXNU — 已读取 — scripts/dual_sys/gpt.py:1 「reserve the tail of userdata for UniXNU」
- `partition.py`：经 root TWRP 的 ADB 规划或执行 userdata/F2FS 切分（inspect/plan/apply/verify）— 已读取 — scripts/dual_sys/partition.py:2 「Plan or apply a userdata/F2FS split through a rooted TWRP ADB」
- `restore_gpt.py`：用切分前保存的 gpt-primary/backup.before 构造恢复包并推给 TWRP 跑 restore.sh — 已读取 — scripts/dual_sys/restore_gpt.py:2 「Restore the GPT that partition.py saved before a split」
- `restore.sh`：写回原 GPT（先备份区再主区、都回读），不碰文件系统、不回滚 F2FS resize — 已读取 — scripts/dual_sys/restore.sh:5-7 「Nothing here touches a filesystem: the F2FS resize is not undone」
- `write_gpt.sh`：只写计划好的切分表、不动文件系统；因为本板内核 resize 后 Android 拒挂载，顺序被倒过来 — 已读取 — scripts/dual_sys/write_gpt.sh:4-7 「the order is inverted」
- `f2fs-shrink.c`：通过 F2FS 缩容，绝不手改 on-disk 分配元数据；非 Linux 主机只编译取整自测 — 已读取 — scripts/dual_sys/f2fs-shrink.c:2 「Resize through F2FS, never by editing its on-disk allocation metadata」
- `twrp.sh`：只在 partition.py 生成的 bundle 里、recovery RAM 中运行，对裸块设备操作不挂 /data — 已读取 — scripts/dual_sys/twrp.sh:3 「Run only from the bundle generated by partition.py, stored in recovery RAM」
- `test_dual_sys.py`：离线测试 GPT 保留、尺寸取整、ADB 选择与失败顺序 — 已读取 — scripts/dual_sys/test_dual_sys.py:2 「Offline tests: GPT preservation, size rounding, ADB selection and failure ordering」

## 六、boot_a/boot_b 槽位
- 切分前设备 active slot 是 `_a`（2026-11-14 adb 实测）— 已实测 — _work/archive/MEASUREMENTS.md:6 「active slot _a」
- payload 从 192 缩到 124 MiB，唯一目的是让 boot 镜像塞进一个 boot slot — 已实测 — _work/archive/PORTING-LOG.md:421-428 「boot.img shrunk to fit slot b」
- boot_b 分区 201,326,592 B（192 MiB），余 69,259,264 B — 已实测 — _work/archive/PORTING-LOG.md:430 「boot_b partition | 201,326,592 (192 MiB)」
- 两槽内容：boot_b = 未改动的原厂镜像；boot_a = Magisk patched — 已实测 — _work/archive/PORTING-LOG.md:440-441 「device boot_b … matches: untouched factory image」
- **旧文档未见 boot_a/boot_b 槽位切换记录，待验证**：docs/ 全量 grep 无 `--set-active`/`current-slot`/从 boot_b 启动的实测，只有容量与哈希对比 — 待验证 — _work/archive/PORTING-LOG.md:421-449
- 「Android 走 boot_a、iPadOS 走 boot_b」目前只出现在 _work 背景陈述里，旧 docs 无支撑 — 待验证 — _work/index.md:4 「Android 走 boot_a，iPadOS 走 boot_b」

## 七、风险与回滚
- 回滚：restore.sh + restore_gpt.py 写回原表，先备份区（带读回）再主区，最后双区再读回 — 已实测 — _work/archive/UFS-INVENTORY.md:1324-1326
- 回滚边界：不恢复 F2FS 尺寸——还原后 userdata 大于其文件系统，Android 能启动，满容量需另做 grow 或刷含分区表的原厂固件 — 已实测 — _work/archive/UFS-INVENTORY.md:1328-1331
- 风险：含分区表的原厂固件包会恢复原布局，unixnu 消失 — 已读取 — _work/archive/UFS-INVENTORY.md:1318 「restores the original layout; unixnu disappears」
- 风险：用整尺寸镜像 `fastboot flash userdata` 会失败，分区现在只有 58.67 GiB — 已读取 — _work/archive/UFS-INVENTORY.md:1319
- 反例（安全）：不含 userdata 镜像的原厂固件没问题，Android 首启会自己格式化更小的 userdata — 已读取 — _work/archive/UFS-INVENTORY.md:1320
- 风险：构建命令仍默认 userdata，若未改成 unixnu 就会写穿 Android — 已读取 — _work/archive/UFS-INVENTORY.md:1397-1398 「would write over Android」
- 历史环境：原厂 `flash_all.bat` 只擦 boot_ab/metadata/imagefv_ab，不动 GPT，所以改过 GPT 不会被重刷原厂包撤销 — 已实测 — _work/archive/PORTING-LOG.md:446-448
- 历史环境：`f2fs-shrink` 要 aarch64 交叉编译，旧 Mac 无交叉工具链、无 brew、GitHub 不通 — 已实测 — _work/archive/UFS-INVENTORY.md:1283
- 历史环境：设备侧命令用 Windows PowerShell（`C:\env\platform-tools_r37.0.1-win`）— 已读取 — _work/archive/PROJECT-GUIDE.md:386
- 历史环境：原厂镜像/备份放 Windows 主机 `dagu-measured/meas`，设备与主机哈希一致 — 已读取 — _work/archive/MEASUREMENTS.md:49
