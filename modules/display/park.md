# display 暂停快照（2026-12-01）

base：设备仓 `534343f`（display/GPU 调试改动均未提交）
原因：display 内核链路已验证，卡点转到 GPU/Metal；按 work-rules §11.5 暂停。

**已 stash（2026-12-01 02:30）**：`git stash push -u -m "display-wip-20261201-0230" --`
`package/DaguDisplayGlue.cpp`、`scripts/dagu/dagu-gop-display.py`、`patches/xnu/series`、
`patches/xnu/dagu-debug-trace.patch`、`dagu-stackshot-probe.patch`、`dagu-ca-no-accel.patch`、
`patches/dagu-display-defaultfb.patch` → `stash@{0}`。
恢复：`git stash pop`；丢弃：`git stash drop`。

## 未提交改动（设备仓）

| 文件 | 归属 | 作用 | 恢复/提交策略 |
|---|---|---|---|
| `board.toml` | 调试 | `smp=0`、`kdp_match_name=disabled`、`dagu-a650*` 等实验参数 | 功能确认后再整理提交 |
| `package/DaguDisplayGlue.cpp` | 调试 | surface 观测、default-surface、探针停用 | 同上；探针代码可删 |
| `patches/dagu-display-defaultfb.patch`（untracked） | 调试 | 槽 174/242 override、hz>=60 | 与 242 stub 拆开后再提交 |
| `patches/xnu/dagu-debug-trace.patch`、`dagu-stackshot-probe.patch`、`dagu-ca-no-accel.patch`（untracked） | 调试 | trap/stackshot/CA 注入 | 仅保留 stackshot 取证结论，补丁不提交 |
| `patches/xnu/series` | 调试 | 登记上述 xnu 补丁 | 随补丁一起处理 |
| `scripts/dagu/dagu-gop-display.py` | 调试 | 174/242 槽声明 | 随补丁整理 |
| `package/A650/firmware/FIRMWARE.md` | 文档/GPU | 设备导出 hash 核对 | 随 GPU 文档一起提交 |
| `board.toml`（剩余） | 调试（共享） | `kdp_match_name=disabled` 等；GPU 调试同样需要 | 暂不 stash，GPU 阶段继续用 |
| `package/Adreno650/`（untracked） | 新架构 | GPU 重写骨架 | 不随 display 提交 |

## 用户自己的文件（不要动）

`.vscode/`、`GPATH`、`GRTAGS`、`GTAGS`、`do_work.py`、`reindex.sh`。

## 已排除（display）

- `No Default FB Surface`：已修（槽 174 返回存在，日志 `DAGU-DEFAULT`）；
- 4 帧后停：**不是 display 驱动丢帧**，是 WindowServer `CAMetalContextCreate` 等 Metal（stackshot 符号化）；
- CPU 合成：iOS 17 WindowServer 无 SoftwareServer，不可作为路线。

## 恢复方式

- 继续 display：先读 `status.md` 的「下一步」，再按需恢复上面的调试文件；
- 继续 GPU：直接用 `package/Adreno650/`，旧调试补丁保持原样，不要混提。

## 封存命令（需要时）

```bash
git stash push -u -m "display-wip-20261201" -- board.toml package/DaguDisplayGlue.cpp \
  patches scripts/dagu/dagu-gop-display.py package/A650/firmware/FIRMWARE.md
# 恢复：git stash pop
# 丢弃：git stash drop
```
