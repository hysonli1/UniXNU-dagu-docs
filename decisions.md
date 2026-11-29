# 决策记录（只追加，不改写历史；推翻旧决定就新加一条并注明 supersedes）

格式：`D-编号 · 日期 · 决定 · 为什么 · 影响`

- **D-001 · 2026-11-30 · `docs/` 旧输出保留原样，`_work` 只做索引 + 摘要** · 用户确认；1.3 万行细节里有大量实测证据，删除不可逆，先保零信息损失 · 后续要删/归档某份文档时逐份确认，删除动作单独记一条。
- **D-002 · 2026-11-30 · 本机（MacBookPro x86_64 / macOS 15.8.3 / `lihaisong`）为唯一权威工作区；旧「Mac VM(`mymac`) 编译 + Windows 设备操作」双机流程作废** · 用户确认；本机已具备 qemu-system-aarch64 / adb / fastboot / dtc / llvm-nm，双机同步成本不再必要 · `AGENTS.md` §1.3、`docs/PROJECT-GUIDE.md` §一「主机/工作方式」、§3.3 的 `/Users/mymac/...` 路径需修订（列入 `AGENTS-review` 建议）。
- **D-003 · 2026-11-30 · `_work/` 自身是独立 git 仓库；外层 `UniXNU-dagu/.git/info/exclude` 忽略 `_work/`** · 采纳 coding-discipline §4（用户也要求给 `_work` 建 git） · 外层仓库状态保持干净，`_work` 历史可单独追踪；不进外层提交。
- **D-004 · 2026-11-30 · 模块划分 8 个：env / kernel / uefi / storage / dualsys / display / gpu / userland** · 旧输出正好落在这 8 个面，且 `dualsys` 是项目目标本身，不与 `storage` 混 · 见 `index.md` 模块清单。
- **D-005 · 2026-11-30 · 工作准则文件 `work-rules.md` 放 `UniXNU-dagu/` 根目录** · 用户指定；与 `AGENTS.md`（代码修改铁律）分工：`AGENTS.md` 管「改哪里」，`work-rules.md` 管「怎么干活」 · 两份都进外层仓库。
- **D-006 · 2026-11-30 · 默认只在本地 commit，不 push；任何远端可见动作先问用户** · 沿用并确认 `AGENTS.md` §0 铁律 4 / §3.2 · 本会话只做本地 commit。
- **D-007 · 2026-11-30 · 旧文档里的环境事实（`/Users/mymac`、`D:\...`、Windows、VMware、旧 `out/` 路径）一律视为历史环境，不作为当前事实** · 环境已换（D-002） · `_work` 中相关条目须标「历史环境」，本机复现前不得当已验证结论。
- **D-008 · 2026-11-30 · GPU(A650) 维持 2026-11-25 的冻结，本轮不重启** · 前次结论：卡在 GPU SMMU 安全侧（TZ/PIL），AP 侧手段已穷尽；当前主线是显示 → 桌面与双系统复核 · 重开条件：拿到 hyp/tz 侧证据或平台换路线，另记决策。
