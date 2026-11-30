# bringup 笔记（每条：结论 — 级别 — 来源）

- 真机启动已到用户态：日志中出现 fileproviderd/fileproviderd、medialibraryd、liveactivitiesd、bluetoothd、CoreAnalytics 等进程的 sandbox/日志行 — 已实测 — `gen/bootlog/.../msgbuf.txt:801-2020`
- `/private/var`（Data 卷）已挂载：`ustate: caching container path {'com.apple.*' : '/private/var/...'}` 持续出现 — 已实测 — `msgbuf.txt:796-11870`
- Data 块设备写路径失效：`disk2: device is not ready` 5406 次、`executeRequest ... failed to start` 4720 次 — 已实测 — `msgbuf.txt` 全文（首行即 796.153840）
- APFS 写入失败为 EBUSY：`apfs_vnop_pageout ... returned 16` — 已实测 — `msgbuf.txt:111`
- APFS 元数据校验和损坏：`nx_corruption_detected_int` 275 次、`obj_checksum_verify ... failed` 274 次 — 已实测 — `msgbuf.txt` 去重统计
- UI 未出现，且内核日志窗口内没有 SpringBoard/backboardd 的成功启动记录 — 待验证 — `grep SpringBoard` 仅命中容器路径（`com.apple.SpringBoardEducation` 等）
- 尾部 panic 是 stackshot 捕获时的内部不一致，不是第一现场：`thread wait info count mismatch ... @kern_stackshot.c:3451` — 已实测 — `msgbuf.txt:11875`；panic flush `uptime 225s` 与窗口 796→896 s 不一致，说明该行来自 BootLog 计数器（另一轮），不能当成本次 uptime — 待验证
- 源码给出失败模式：无 store 时 `RamBlock` 对每次写返回 `kIOReturnNotReady`，APFS 循环报错 — 已读取 — `board.toml:232-233`（注释）
- store 位置在 `unixnu` 分区尾部、大小=Data 页数，且必须避开 root image+4 MiB guard、尾部预留 1 GiB 日志区；只有 `data-reset=1/2` 会丢弃旧 store 重建 — 已读取 — `UniXNU/drivers/RamBlock/NativeRamBlock.cpp:205-260`、`UniXNU-dagu/package/NativeUfs-dagu/NativeUfs.cpp:1495-1560`
- 旧 store 被“保留但不启用”时，日志会打印 `the persistent store holds no Data of this seed ... use Install and boot to start it over`；本次窗口早段已被覆盖，未捕获该行 — 待验证
- `data-reset=1` 可由 payload kernel args 注入（菜单 “Install and boot” 的 confirm_args 第二项就是它） — 已读取 — `board.toml:258-262`
