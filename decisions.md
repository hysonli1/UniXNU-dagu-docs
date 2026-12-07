# 决策记录（只追加，不改写历史；推翻旧决定就新加一条并注明 supersedes）

格式：`D-编号 · 日期 · 决定 · 为什么 · 影响`

- **D-001（已被 D-011 取代）· 2026-11-30 · `docs/` 旧输出保留原样，`_work` 只做索引 + 摘要** · 用户确认；1.3 万行细节里有大量实测证据，删除不可逆，先保零信息损失 · 后续要删/归档某份文档时逐份确认，删除动作单独记一条。
- **D-002 · 2026-11-30 · 本机（MacBookPro x86_64 / macOS 15.8.3 / `lihaisong`）为唯一权威工作区；旧「Mac VM(`mymac`) 编译 + Windows 设备操作」双机流程作废** · 用户确认；本机已具备 qemu-system-aarch64 / adb / fastboot / dtc / llvm-nm，双机同步成本不再必要 · `AGENTS.md` §1.3、`_work/archive/PROJECT-GUIDE.md` §一「主机/工作方式」、§3.3 的 `/Users/mymac/...` 路径需修订（列入 `AGENTS-review` 建议）。
- **D-003 · 2026-11-30 · `_work/` 自身是独立 git 仓库；外层 `UniXNU-dagu/.git/info/exclude` 忽略 `_work/`** · 采纳 coding-discipline §4（用户也要求给 `_work` 建 git） · 外层仓库状态保持干净，`_work` 历史可单独追踪；不进外层提交。
- **D-004 · 2026-11-30 · 模块划分 8 个：env / kernel / uefi / storage / dualsys / display / gpu / userland** · 旧输出正好落在这 8 个面，且 `dualsys` 是项目目标本身，不与 `storage` 混 · 见 `index.md` 模块清单。
- **D-005 · 2026-11-30 · 工作准则文件 `work-rules.md` 放 `UniXNU-dagu/` 根目录** · 用户指定；与 `AGENTS.md`（代码修改铁律）分工：`AGENTS.md` 管「改哪里」，`work-rules.md` 管「怎么干活」 · 两份都进外层仓库。
- **D-006 · 2026-11-30 · 默认只在本地 commit，不 push；任何远端可见动作先问用户** · 沿用并确认 `AGENTS.md` §0 铁律 4 / §3.2 · 本会话只做本地 commit。
- **D-007 · 2026-11-30 · 旧文档里的环境事实（`/Users/mymac`、`D:\...`、Windows、VMware、旧 `out/` 路径）一律视为历史环境，不作为当前事实** · 环境已换（D-002） · `_work` 中相关条目须标「历史环境」，本机复现前不得当已验证结论。
- **D-008 · 2026-11-30 · GPU(A650) 维持 2026-11-25 的冻结，本轮不重启** · 前次结论：卡在 GPU SMMU 安全侧（TZ/PIL），AP 侧手段已穷尽；当前主线是显示 → 桌面与双系统复核 · 重开条件：拿到 hyp/tz 侧证据或平台换路线，另记决策。
- **D-009 · 2026-11-30 · 文档清理：历史文档移入 `_work/archive/`，根目录只留现状/事实参考；重复文件合并删除；`AGENTS.md` 拆成「入口 + _work 知识」** · 用户确认「很多 md 不适配当前环境、太混乱，可以补删/修正」，并建议把 AGENTS 有用部分抽到 `_work` 相关模块 · 移入而非直接删：证据不丢、行号引用仍有效；只删了与合并目标重复的 `BUILD-GUIDE-FULL.md`。`board-bak*.toml` 按用户要求**不动**（仍被 git 跟踪）。
- **D-010 · 2026-11-30 · `_work/archive/` 是只读历史区** · 归档文档「只查证、不更新」；任何新结论写进 `_work/modules/*/notes.md` 或 `_work/knowledge/`（docs/ 已于 D-011 撤销） · 防止历史文档继续生长、再次制造「入口互相矛盾」。
- **D-011（archive 已于 D-018 删除）· 2026-11-30 · `docs/` 整体撤销；`_work/` 成为唯一知识入口** · 用户要求「有用的提炼进 _work、不要冗余；整理完把 docs 归档或删除」 · 原文全部搬入 `_work/archive/`（不删证据、行号引用仍有效）；`abi-scripts`/`bootlog-tools` 移入仓内 `scripts/`；`docs/gpu-re`、`_work/archive/ref-adreno740` 移入 archive。新知识只写 `_work/knowledge|modules`。
- **D-012 · 2026-11-30 · `_work/archive/` 永久只读** · 与 D-010 一致，且现在承担原 `docs/` 的全部历史证据职责 · 任何新结论只落 `_work/knowledge` / `modules/*/notes.md`；要删归档内容须单独决策。
- **D-013 · 2026-11-30 · uefi-dagu 子模块改钉可达 revision** · 上游 gitlink（Binaries `d92339e`、Silicium-ACPI `b6f2e3a`）已被 force-push 删除，`submodule update` 无法初始化 · Binaries→`f878f991`（main，pipa 齐全）、Silicium-ACPI→`57a0268`；两处已本地 commit，未 push。
- **D-014 · 2026-11-30 · 本机 `out/`（feeds 1.1G+、ipsw 21H461、tree、kernel/package/firmware）继续保留在 `.gitignore` 内** · 构建缓存/产物，不入库 · 清理时注意 owner 密钥不可重建，`tree/build/verified-root-host/keys/` 需单独备份。
- **D-015 · 2026-11-30 · 首次安装资产在本机生成并长期保留** · Data seed 用官方 `make-data-seed.py`（`-owners off`，无需 root）生成 32 GiB packed DBRDISK1；trust bundle 由 IPSW 的 StaticTrustCache+SystemTrustCache+AppTrustCache 组成（sha256 `aaf8776b…`，与 payload.json 一致） · seed 是安装态（APFS UUID/事务元数据绑定），后续构建必须复用；两者都在 device `.cache/firmware/`，不入库。
- **D-016 · 2026-11-30 · payload/bootimg 只经 `build-boot.sh`（或 `build-all.sh`）产出** · 裸 `unixnu build payload` 不写 `[ui]`、不带 trust cache，`verify-boot-artifacts.py` 会失败；`build-boot.sh` 已内置这两个补丁步骤与门禁 · `build-all.sh all` 为一键入口，`userdata` 子命令（带 `IPSW=`）产出 raw+sparse。
- **D-017 · 2026-11-30 · `scripts/` 只保留与代码结构强绑定的 9 个构建脚本；封装/取证/双系统工具迁入 `_work/tools/`** · 这些文件需要随代码提交、被 `board.toml`/`configs`/bootstrap 直接引用；纯人用的封装不是产品代码，放 `_work`（独立仓）更合适 · 迁移后路径推导改为 `$SCRIPT_DIR/../../..`，`tree/scripts` 仍含官方 383 + 设备 9；已用 `_work/tools/build/build-all.sh` 复跑验证。
- **D-018 · 2026-11-30 · `_work` 瘦身：删除 `archive/` 全部旧文档、6 个旧模块总结与 3 份过时知识文件** · 用户要求「新起点，过时/无必要 md 直接删除，大部分重新累积」 · 保留 `index/decisions/assets/log` + `knowledge/{build-chain,hardware,repo-placement,project-mechanics,unixnu-official-flow,scripts-catalog}` + `modules/env` + `tools/`；旧材料仍可从设备仓 git 历史找回（docs/ 曾跟踪在设备仓）。
- **D-019 · 2026-12-07 · 后续所有新模块点亮必须同时满足两条编码硬门禁：类型规范（`package/common/types.h`）+ 日志规范（链接 `package/common/DebugUtil` v2）** · 用户硬性要求；M0 期间 `DebugUtil v2` 已与 `pe_kprintf` 治本联动、完成全仓迁移与日志瘦身并通过 `Adreno650/tests/run-host-tests.sh`（含 `TestDebugUtilV2`），同时 7 个包正按 `types.h` 规范化重构——此时若不把规范钉成门禁，M1–M5 新模块会重新长出裸 `uint*_t` 与裸 `kprintf`/旧版 `LOG_S_*` · 细则写入 `_work/knowledge/bringup-playbook.md` §3，阶段门禁写入 `_work/knowledge/dagu-roadmap.md` §5，入口摘要写入 `AGENTS.md` §3；新模块提交前按此抽查，不满足即不合入。
