# `AGENTS.md` 复核：不合理 / 已过时 / 影响效率之处

复核时间：2026-11-30　｜　复核对象：`UniXNU-dagu/AGENTS.md`（321 行，2026-11-25 前编写）
方式：逐节对照**当前 checkout 的真实目录、文件、git 历史**，不凭印象。**本文件只提清单，未改 `AGENTS.md`**——等你决定改哪几条。

严重度：**H** = 按文档做会走错路/扑空；**M** = 增加成本或误导；**L** = 表述/卫生问题。

---

## 一、已过时、会让人扑空的（H）

### A-1 · 双主机布局整体失效（H）

- 位置：`:3`（适用范围 `/Users/mymac/...`）、`:73-82`（§1.3 双主机布局）、`:238-242`（§3.3 验证环境 / 设备操作在 Windows）、`:252`（§3.4 双主机同步）。
- 问题：当前唯一工作机是 **MacBookPro x86_64 / macOS 15.8.3 / 用户 `lihaisong`**（D-002）；`/Users/mymac` 的 macOS 14.5 VM 与 `D:\...` Windows 工作区都已不存在。按文档会去 ssh 一个不存在的 VM、找不存在的 `mirror/`。
- 实测证据：`uname -a` → `RELEASE_X86_64`；`sw_vers` → `15.8.3`；`command -v qemu-system-aarch64 adb fastboot` 全部存在（旧文档说 QEMU 缺失、adb 只有 Windows 有）。
- 建议：§1.3 整节替换为「单机工作区」；§3.3 的命令行与环境变量保留，路径改成当前工作根；删掉「双主机同步 / scp 一份到 Windows」整段（§3.4 末）。

### A-2 · `drivers/ShengUfs/` 与 `patches/shengufs-dagu.patch` 已不存在（H）

- 位置：`:36`（「驱动板级改动 → `patches/`（如 `shengufs-dagu.patch`，构建时自动应用）」）、`:52`（「`drivers/ShengUfs/` | UFS 驱动（git 子模块，不要直接改）」）、`:54`（同 :36）、`:149`（「已是子模块的组件（如 `UniXNU-dagu/drivers/ShengUfs`）」）。
- 现状（git 历史可证）：
  - `74f8f23 refactor(ufs): own the ShengUfs driver instead of patching a submodule` → 驱动改为 **vendored 到 `package/NativeUfs-dagu/`**；
  - `3f704d6 chore: drop the empty gitmodules and the unused UFS patch, refresh the patch index` → `.gitmodules` 与 `patches/shengufs-dagu.patch` 已删。
- 实测证据：`ls drivers` → 无此目录；`.gitmodules` → 不存在；`ls patches/shengufs-dagu.patch` → MISSING；`package/NativeUfs-dagu/` 内含 `NativeUfs.cpp`、`GccUfs.h`、`RootCommands.h` 等；`scripts/build-native-ufs-dagu.py:4` 写明「The driver is vendored: the sources are UniXNU-dagu/package/NativeUfs-dagu，taken from UniXNU/ShengUfs at dc3a1d6」。
- 影响：按 §1.2 清单找不到驱动；「子模块不要直接改」的禁令指向空对象；新人可能误以为仓库缺件。
- 建议：清单改成 `package/NativeUfs-dagu/`（vendored，可直接改，但要同步记录来源 commit `dc3a1d6`）；删 `:36`、`:54`、`:149` 的旧条目。

### A-3 · 证据索引指向不存在的文件（M）

- 位置：`:321`（「迁移事故复盘（14 文件）| `UniXNU-私有设备仓库迁移方案.md`」）、`:104`（「按迁移方案 Q3 六步清单」）。
- 实测：仓库根 `find . -maxdepth 2 -name "*迁移*"` → 无；实际存在的是 `_work/archive/MIGRATION.md`（迁移记录）。
- 建议：把这两处指向 `_work/archive/MIGRATION.md`；若「Q3 六步清单」只存在于已丢失的旧文件里，就把六步补进 `_work/archive/MIGRATION.md` 或删除该引用。

---

## 二、缺内容 / 会误导的（M）

### A-4 · 落点速查表缺当前主战场（M）

- 位置：§1.1（`:30-42`）。
- 缺：`package/NativeUfs-dagu/`（UFS 驱动本体）、`package/A650/`（GMU/GPU 移植与诊断）、`package/DaguDisplayGlue.cpp`、`package/DaguGpuStubs.cpp`、`_work/archive/gpu-re/`（GPU 逆向证据）、`_work/`（工作记录）。
- 影响：新人/AI 不知道当前代码在哪、状态在哪读。Git 最近 20 个提交几乎全落在 A650/显示/日志，而 §1.1 一处未提。
- 建议：补 4 行；并且**在 §0 加一行指针**：「开工先读 `_work/index.md`，工作方式见 `work-rules.md`」。

### A-5 · 仓库根留着两份 2 万行级 `board-bak`（M）

- 实测：`board-bak.toml`（4,121 B，76 行）、`board-bak-2.toml`（22,454 B）都被 git 跟踪（`git ls-files | grep board-bak` → 2）。
- 问题：与 §4.3 末「禁止保留 `series.orig` 之类备份文件混进仓库」的精神冲突；新人无法判断哪份是权威（权威是 `board.toml`）。长期会让「哪份配置生效」变成考古题。
- 建议：移到 `_work/archive/` 或删除（git 里历史仍在）。**删/移属于仓库清理，需你点头。**

### A-6 · 26 KB 单文件，全量注入成本高（M）

- 位置：整篇（321 行、约 26 KB），每次会话被整体读入。
- 问题：真正每轮都要用的只有 §0 铁律、§1.1 落点、§4 陷阱；§2 的机制解释、§5 证据索引是**遇到具体任务才需要**的。全量读会挤占上下文，反而让人偷懒不读。
- 建议：拆成 `AGENTS.md`（铁律 + 落点 + 陷阱 + 指向，目标 ≤8 KB） + `docs/agent/{placement,mechanisms,verification,pitfalls}.md`（按需读）。拆分不影响现有引用路径。

---

## 三、表述 / 卫生（L）

- **A-7 · push 禁令写三遍**：§0 铁律 4（`:14`）、§2.7（`:161`）、§3.2（`:207-212`）内容重叠。建议 §0 保留一句、§2.7 只留「见 §3.2」；「获准只对当次有效」等细则集中在 §3.2。
- **A-8 · 提交前缀示例与实际不符**：§3.1 说 `<area>` 用模块名（kernel/ufs/payload…），但实际历史里是 `gpu:`、`a650:`、`display:`、`build(scripts):`、`docs(gpu-re):`。建议把 `<area>` 例子换成实际用过的；或者干脆规定「用 `docs/`/`scripts/` 下的目录名」。
- **A-9 · `uefi-dagu` 有未跟踪 `.DS_Store`**（实测 `git status --short`）。建议加入 `.gitignore` 并清掉，避免每次收工都看到脏行。
- **A-10 · §3.3 第 7 条要求「`unixnu status` revision 与实际 checkout 一致」但没给判定方法**。建议补：`python3 ./unixnu status -D ../UniXNU-dagu --json | python3 -m json.tool | head`，以及「lock 里每个 source 的 commit 与对应 checkout 的 `git rev-parse HEAD` 对照」。
- **A-11 · `_work/archive/PROJECT-GUIDE.md` 同类过时**（不属于 AGENTS.md，但同批）：§一「主机/工作方式」、§二「每次开新 shell 必设」的 `/Users/mymac` 路径、SSH `192.168.8.34`。建议在 A-1 一起改。

---

## 四、我建议的处理顺序（等你选）

1. **先改 A-1 + A-2 + A-3**（会直接导致走错路），改动集中、风险低。
2. 再补 A-4（落点表 + `_work` 指针）——这会让每次开工读的东西少一半。
3. A-5 / A-6 需要你决策（删备份、拆文件），可以下一轮做。
4. A-7～A-11 顺手做。

> 我没有改 `AGENTS.md`。你确认后我按批次改，并把「改了哪几条」记进 `_work/decisions.md` 与本文件末尾的「已处理」区。

---

## 五、已处理（2026-11-30 文档清理轮，对应 D-009）

| 编号 | 处理 |
|---|---|
| A-1 | 已改：`AGENTS.md` 全量重写，改单机工作区；旧双主机口径随旧 `PROJECT-GUIDE.md` 归档（`_work/archive/PROJECT-GUIDE.md`） |
| A-2 | 已改：落点改为 `package/NativeUfs-dagu/`（vendored）；删掉 `drivers/ShengUfs`、`patches/shengufs-dagu.patch` 条目；详见 `_work/knowledge/repo-placement.md` |
| A-3 | 已修：迁移记录改指 `_work/archive/MIGRATION.md` |
| A-4 | 已改：新落点表含 `package/{DaguPkg,NativeUfs-dagu,A650}`、显示 glue、`docs/archive`、`_work`；`AGENTS.md` §2 加开工顺序 |
| A-5 | **暂不处理**：`board-bak*.toml` 是用户备份，已写入 `AGENTS.md` §6 禁止项，等用户决定 |
| A-6 | 已拆：`AGENTS.md` 321 行 → ~120 行入口；机制/落点抽到 `_work/knowledge/{project-mechanics,repo-placement}.md`；另新增 `knowledge/unixnu-official-flow.md` |
| A-7 | 已合并：push 禁令只在 `AGENTS.md` §0.4 出现一次 |
| A-8 | 已改：`<area>` 示例换成实际用过的（ufs/display/a650/payload/scripts/docs） |
| A-9 | 未动：属 `uefi-dagu` 仓库卫生（未跟踪 `.DS_Store`），本轮只清理本仓 md |
| A-10 | 已并入：`project-mechanics.md`「验证最小集」第 4 条（revision/lock 一致性） |
| A-11 | 已改：`_work/archive/PROJECT-GUIDE-20261130.md` 重写；旧版归档 |

> 处理原则：能落进 `_work` 模块知识的不留在 `AGENTS.md`；只在归档里保留历史口径。
