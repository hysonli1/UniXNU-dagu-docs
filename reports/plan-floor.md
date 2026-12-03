# 跨过 metal2vulkan runtime floor：路径穷举与排序（只读审计，2026-12-03）

审计对象：`UniXNU/.cache/gpu-reference/metal2vulkan`（pin 87a869f7，`git rev-list --count HEAD`=1、`.git/shallow` 存在 ⇒ 历史被截断）、
`UniXNU/scripts/build-adreno-metal-bridge.py`、`UniXNU/drivers/AdrenoMetal/`（**独立子仓**，`.gitmodules` 里
`drivers/AdrenoMetal` = github.com/UniXNU/AdrenoMetal.git，pin `components.toml:108` a4f768f）、`UniXNU/.cache/mesa-work`。

## 0. 复核到的硬事实（与题面一致的部分不再复述）

| # | 事实 | 证据 |
|---|---|---|
| F1 | floor 缺项是**单项**：`storageBuffer8BitAccess` | `_work/reports/bridge-audit.md:130` 记录了逐字串 `runtime floor: BelowFloor { missing: [Feature { … "storageBuffer8BitAccess" }] }`；`decide_for` 会把**所有**缺项一次收齐再返回（`floor.rs:1336-1349` 的循环 `missing.push` + `:1384-1386`），所以"只报一项"= 真的只缺一项 |
| F2 | `presentation=false` 已在使用，且它**不改变**特性检查 | 调用点 `NativeMetalBridge.rs:148`（`Instance::without_presentation`）；`presentation` 只参与扩展过滤 `floor.rs:1322-1324`（swapchain）与 `:1452`（输出），`REQUIRED` 特性循环 `:1336-1349` **完全无条件** |
| F3 | floor 会查**两次** | 桥接层预检 `NativeMetalBridge.rs:153`；`Device::new`→`open` 里 `device.rs:581` 再 `physical.check()`。只删前者＝白改 |
| F4 | 无运行时开关 | runtime 全部环境变量：`METAL2VULKAN_{CPU_PROF,DONTCARE_STORE,DYN_FEEDBACK_LOOP,FB_INPASS,FE_DEDUP,LAZY_STAGING,LLVM_AS,M2V_REGISTRY_PROBE,OVER_DIRECTIONAL,OVER_SEED_SKIP,PASS_FUSION,REPRO_DIR,RESERVE_IDLE_MS,RESERVE_LOW_WATER_MB,TRIM_RESERVES}`、`M2V_{DIRECT_DRIVER,TEARDOWN_RUNS,TEST_*}`
、`SHENG_PHASE1_{OBS,OUT,IM_DETAIL}`、`SHENG_DIAG`——没有一个与 floor 相关；`decide_for` 无任何分支读取它们（`floor.rs:1315-1440` 通篇无 `env::var`） |
| F5 | 无第二个设备创建入口 | 唯一漏斗 `NativeMetalBridge.rs:142 open()` ← `NativeMetalObjects.rs:188 nmb_device_open` ← `NativeBridgeMetalFrontend.mm:6927`；`Device::new`（`device.rs:567`）是唯一公开构造器，`open`（含 check）是 `pub(crate)` |
| F6 | Turnip 侧 `storage_8bit` 只在 a7xx_base 置 true | `tu_device.cc:505`；`freedreno_devices.py:771`（a7xx_base）vs A650 `[a6xx_base, a6xx_gen3]`（`:519-521`）；a6xx_base 内 `storage_16bit:203`、`has_isam_v:249`，**没有** `storage_8bit` |
| F7 | 缺该特性不会让翻译失败，只让快路径失效 | 窄视图只在 profile 同时有 `storage_buffer_8bit && int8` 时声明（`metal2vulkan/src/memory/leaf.rs:470`、`memory/views.rs:13-19`）；否则同一访问走 word 组合（`views.rs:6-11` 明说 word view 在每个 profile 都合法）|

## 1. 方案逐条评估

### 方案 1（首选内核改动）：把该特性从 REQUIRED 移到 OPTIONAL
- 改动点（3 处，均在 translator 源码）：
  1. `floor.rs:536` 删除该 `feature!` 行；
  2. `floor.rs:668` 的 `OPTIONAL` 表里补同一行（语义：报告了就启用，不报告就不启用 -> `floor.rs:1394-1397` 从 `reported` 拷贝）；
  3. `crates/metal2vulkan-runtime/src/tests/floor.rs:586-589` 删掉"置 FALSE 即 BelowFloor"的那条用例，否则 `cargo test` 红。
- 为什么移进 OPTIONAL 而不是写到某个专属分支：`ENABLED`（`floor.rs:784-800`）是由 `REQUIRED`/`PORTABILITY`/`OPTIONAL`…拼出来的，
  所以移入 OPTIONAL 后 `named_features()`（`:804-807`）、`enable_set()`（`:848-857`）、`shader_enables()`（`:823-838`）的
  **接口集合不变**，`scripts/check-metal-runtime-interface.py` 无需改（该脚本里无 `8bit`/`REQUIRED` 字样，已核对）。
- 副作用：`Capabilities.features.vulkan12.storage_buffer8_bit_access` 变 FALSE -> `description()`（`device.rs:1588-1602`）经
  `with_enabled` 不再声明它 -> `derive.rs:186` 得 `storage_buffer_8bit=false` -> 翻译器不声明 u8 窄视图。**这是正确降级，不是错误。**
- 落地障碍（关键）：补丁文件应放在 `drivers/AdrenoMetal/bridge/patches/0015-*.patch`（**该目录属于 AdrenoMetal 子仓，不是框架仓**，
  `git ls-files` 已确认 0001-0014 在子仓里），但**应用**它的列表硬编码在框架脚本 `build-adreno-metal-bridge.py:34-49`（14 个名字），
  且 `:64-67` 要求源码树逐字等于"pin+这 14 个补丁"的某个前缀状态。**结论：0015 只有在框架那 1 行列表里登记后才可能生效**——
  这就是"为何只能上游"的精确答案（补丁内容可进子仓 PR，启用点必须在框架）。
- 一次性验证成本：**低**。全链只在 Rust 侧，`build-adreno-metal-bridge.py --check-only` 可先做类型检查（`:150-159`）。

### 方案 2（框架 `bridge/patches` 增一条）——与方案 1 是同一件事
- 违反零修改：`build-adreno-metal-bridge.py:34-49` 与 `:64-67` 都在 `UniXNU/` 里。除此之外方案 2 无独立价值。
- 若走"框架分支本地改一次做实验"，改动面 = 2 个文件（PATCHES 列表 1 行 + 新 patch 文件），可 `git checkout` 完整回退。

### 方案 3：运行时开关 —— **证否**
- 见 F4。`decide_for` 无分支、无环境变量；`DeviceOptions`/`Instance` 也没有"放宽 floor"的参数（`device.rs:540-600` 全量读过）。

### 方案 4：`presentation=false` 少检查 —— **证否**
- 见 F2。`check_for(.., presentation)`（`floor.rs:1112-1125`）把 `presentation` 只传给 `decide_for` 的两处扩展过滤；
  特性、limits、队列族、time domain 的检查与它无关。项目**已经在用** `without_presentation`（`NativeMetalBridge.rs:148`），
  所以"再切一次 presentation"没有任何可省项。

### 方案 5：绕过 `physical.check()` —— **无效**
- 见 F3：`device.rs:581` 会重查。即使删掉 `NativeMetalBridge.rs:153`，失败只会从
  `runtime floor: …` 变成 `device creation: BelowFloor(…)`（`NativeMetalBridge.rs:174` 的 `Err` 分支收集），仍然 `vkCreateDevice` 不发生。
- 反向推论：**修 floor 本身（方案 1）是唯一同时覆盖两个调用点的改法。**

### 方案 6：Mesa 侧谎报 —— 可行但最贵，排最后
- 改动：`freedreno_devices.py` 的 a6xx_base（`:129-272`）加 `storage_8bit = True`（或只给 GPUId(650) 的条目加）。
- **不会被 assert 挡住**（已核对，别信"肯定断言"的说法）：`tu_descriptor_set.cc:1123-1125` 要求
  `!storage_8bit || (storage_16bit && has_isam_v)`，而 a6xx_base 已有 `storage_16bit:203`、`has_isam_v:249` ⇒ 条件成立。
- 落地障碍（两级）：① Mesa 树同样有"未记录改动即拒绝"的守卫（`scripts/mesa_patch_identity.py:12-14`，
  `build-turnip-darwin.py:16,36` 调用）⇒ 必须往框架 `patches/mesa/*` + pins 里加；② 每次改都要**整条 Turnip 重编**（`build-turnip-darwin.py`）。
- 未确认：a6xx 硬件能否用 `PIPE_FORMAT_R8_UINT` 描述符做 `isam`（`tu_descriptor_set.cc:1153` 会为 8bit 多写一个 R8_UINT descriptor）；
  若不能，得到的是**静默错误像素**而不是报错，比 floor 拒绝难查一个数量级。
- 收益：只是让"特性为真"，而翻译器缺它本来就有正确回退（F7）⇒ **收益≈0，风险最大**。

### 方案 7：降 pin —— **丢弃**
- 本地无法确认任何旧版本：检出是 shallow（`rev-list --count HEAD`=1），`git log -S "storage_buffer8_bit_access"` 只能看到唯一的
  `87a869f`；`scripts/data/gpu-metal-vulkan-inputs.json` 单一 pin；参考项目无 pin 文件（题面已给）。⇒ 目标是**不可知**的，等于赌博。

### 方案 8（唯一真正"零框架源码改动"的交付通道）：设备仓自带插件产物
- 通道存在：`make-gpu-addon.py:29-31` 认 `ADRENO_PLUGIN_DIR`（"another plugin build"）；`payload` 的 addon 由 CLI 传入
  （`cli.py:44 --gpu-addon`、`payload.py:166-168,238`），设备仓 `board.toml:188` 已开 `gpu-addon=1`。
- 代价：需要在 `UniXNU-dagu/scripts/` 里 fork 两份构建逻辑（`build-adreno-metal-bridge.py` 的 ~200 行 + `build-adreno-metal-plugin.py:69-76` 的调用与签名段），
  并在构建后用 `git -C .cache/gpu-reference/metal2vulkan checkout .` 还原检出（否则框架后续构建被 `:64-67` 拒绝）。
- 判据：这是**绕过流程**而非修复流程；只在上游 PR 周期不可接受时启用。

## 2. 排序（推荐执行顺序）

| 序 | 动作 | 改动面 | 可回退性 | 撞铁律 | 一次验证成本 |
|---|---|---|---|---|---|
| **1** | **V0-a 实验（推荐，须用户明示允许）**：临时在 `UniXNU/` 打方案 1（`.cache` 2 行 + `PATCHES` 加 0015），不提交，验完 `git checkout` 还原 | 3 文件 | 全量 `git checkout`/`git apply -R` | **违反铁律 1**（在官方仓产生未提交改动），事后必须还原 | 最低：一次 build + 一次真机 |
| **1'** | **V0-b 实验（严格零改动版）**：设备仓脚本把 `.cache` 检出拷到 scratch、打补丁、自己调 cargo 出 `libadreno_metal_bridge.a`，再走方案 8 的 addon 通道 | 设备仓 1 脚本（~80 行，复用 manifest 段） | 删 scratch + 换回原 addon | 否 | 中：要过签名链，等于提前做方案 8 的一半 |
| **3** | 方案 8：设备仓 fork 构建链 + `ADRENO_PLUGIN_DIR` 出 addon | 设备仓 2 脚本 + CI | 换回原 addon 即回退 | 否 | 中（要维护 fork、要担保签名链） |
| **4** | 方案 6：Mesa 谎报 | 框架 patches/mesa + pins + Turnip 全量重编 | 需重编即回退 | 是（两处） | 高（含硬件行为未知） |
| — | 方案 3/4/5/7 | 已证否/不可知 | — | — | — |

**先做 V0-a（若用户不允许动 `UniXNU/` 工作区则做 V0-b）。** 它把唯一的未知量（"过了 floor 之后 `vkCreateDevice` 是否真的发生"）
用一晚一次真机换成已知；后面无论走 2 还是 3，V0 的证据都是它们的验收基线。注意 `UniXNU-dagu/AGENTS.md` 铁律 1 明文禁止"在官方仓库产生任何未提交改动"，
所以 V0-a 属违规操作，**必须先拿到用户明确同意，并在同一次会话内还原**（`git -C UniXNU status` 必须回到空）；否则只能走 V0-b。

## 3. 验证判据（跑一次镜像后看什么）

| 判据 | 含义 |
|---|---|
| 出现**第二次** `IOServiceOpen type=0x4147` | `vkCreateDevice` 真的发生（`tu_knl_darwin.cc:2678` 注释：device 在 device_init 里再次取槽）。这是**金标准**，其余都是辅助 |
| 出现 `CreateQueue -> id=` / `bo alloc handle=` | 设备创建后的队列/BO 路径已通（题面给出的指纹） |
| 日志不再出现 `no-device no bundled Vulkan ~orageBuffer8BitAccess" }] }` | floor 已过（该行是 `NativeAdrenoMetalPlugin.mm:216-220` 把 >46 字符截成前 18+`~`+后 27） |
| 该行**换成别的 member 名** | floor 还有第二个缺项（`decide_for` 会一次列全，所以只会一次出现） |
| `SHENG_DIAG=1` 时出现 `device-open refused: device creation: …` | floor 已过、失败点前移到 `vkCreateDevice`/`objects`（`NativeMetalObjects.rs:191-196` 打印完整串） |
| `--check-only` 通过 | 补丁至少类型正确（`build-adreno-metal-bridge.py:150-159`），不含真机信息 |

## 4. 风险与回退

1. **shader 真用到 8-bit SSBO 会怎样**：不会错，只会慢。翻译器的窄视图门是
   `storage_buffer_8bit && int8`（`leaf.rs:470`），不满足就走 word 组合（`views.rs:6-11`）；代价是访问里多出移位/合并，
   以及子字存取的两次原子（`views.rs:16-19` 的描述）。**未确认（但已排除失败路径）**：`grep -rn storage_8bit` 全仓只有
   `memory/leaf.rs`、`memory/views.rs`(注释)、`device/derive.rs:186` 三处，无任何 `Err`/"feature required"分支 ⇒ 缺该特性不产生翻译错误。
2. **性能**：Metal 侧大量 `uchar` 写入的资源（索引/粒子/量化权重）会退化为字级 RMW；A650 上这类写入占比未知，未测量。
3. **语义**：floor 的意图是"runtime 只用它能保证的东西"，把一项移进 OPTIONAL 与该文件自身对 OPTIONAL 的定义
   （`floor.rs:666-667`："device 报了才用，两种形式之一"）一致，不是特例分支。
4. **回退**：V0 全在 git 里（`.cache` 检出 + 框架 2 文件），`git checkout`/`git apply -R`；方案 1 撤 PR；方案 8 换回原 addon 文件即回退
   （`payload.py:166-168` 只认 `NGPUADD2` 头，不认来源）。
5. **不要做的一件事**：伪造 `build/adreno-metal-bridge/<target>/libadreno_metal_bridge.a.json` 的 `identity`（`build-adreno-metal-bridge.py:161-175`
   的 prebuilt/reuse 分支按 `source_tree`/`runtime` 校验）。技术上能骗过 `--reuse-current`，但等于伪造构建来源记录，与本项目"证据可追溯"的底线冲突。
