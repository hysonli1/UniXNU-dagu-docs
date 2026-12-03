# 红队评审：ARCHITECTURE.md §9 阻塞结论与 floor 补丁计划

范围：只读。证据 = `package/Gpu/ARCHITECTURE.md`、`gen/bootlog/boot-evidence-20261203-1920/untagged-181307/msgbuf.txt`（下称 L:行号）、
Turnip `UniXNU/.cache/mesa-work/src/freedreno/vulkan/`、runtime `UniXNU/.cache/gpu-reference/metal2vulkan/`、桥/插件源。

## 0. 一句话结论

第 2 条**方向对但论证有三处硬伤**（其中一处被日志直接反证）；第 4 条**在日志里根本不可证**（消息在缺项列表之前就被截断），
只能算静态推断；floor 补丁是**必要**的（可静态证明），但**充分性未知**，且已能看到 2 个后续阻塞。

---

## A. 逐条质疑

### A1「内核链路全通；插件连上并成功 Query/GetDeviceInfo/SetPriority/GetTimestamp×2」

- 替代解释：这 11 次调用**不是插件的 ABI 握手，而是 Turnip 的 VkInstance 创建**。
  `dw_open_connection()` 里依次调 Query(285)、GetDeviceInfo(289)、SetPriority(313)；
  `tu_knl_darwin_load()` 末尾成对调 GetTimestamp(2662-2666)。5 方法 = 一次 `vkCreateInstance`。
  ⇒ §9.1 把"evidences of plugin handshake"归因错了对象（不影响结论，但影响后面所有"谁在调"的判断）。
- 证伪所需证据：`tu_knl_darwin.cc:285-313` 与 L:2118-2149 的方法序列是**逐一对应**的；若插件另有握手代码，
  `NativeAdrenoUserTest.h` 中应有对应调用而 Turnip 侧不应有。
- 最便宜反证：纯代码阅读（已完成）。另：文档引用的时间戳 `0x65c2050f→0x65d39610` 不属本日志；
  本 boot 实际是 `0x796c3b84→0x7983c556`（L:2131 / L:2144）——证据出处没标 boot，属卫生问题。
- `ib_result=0xcafef00d` 在本 boot 确有（L:950、L:954），"内核链路通"这一分句成立。

### A2「vkCreateDevice 从未被调用」── 论证不成立（结论可救，判据要换）

三处硬伤：

1. **前提事实错**：`darwin_device_init` 不是"第一件事就 dw_open_connection"，而是
   `if (!dw.open) { dw_open_connection(...) }`（`tu_knl_darwin.cc:2344-2352`）。
   只因 `tu_knl_darwin_load` 结尾 `dw_close_connection()`（:2679）关掉了连接，本 pinned 版本才等价。
   换个 pin / 换条路径（连接被复用）该判据立刻失效，文档必须写出这个依赖。
2. **"任何 vkCreateDevice 都会 open"过强**：vkCreateDevice 可以在 `darwin_device_init` **之前**失败
   （扩展/特性/队列申请），此时不会产生 open。所以"没有第二次 open"只能证明**没走到 device_init**，
   不能证明"没调用过 vkCreateDevice"。
3. **字面反证**：pid=58 的 `type=0x4147` 打开了**两次**：L:1940（124.46，CLOSE L:1972）与 L:2118（141.61，CLOSE L:2150），
   内核横幅自己写的是 `SAME TYPE (enumeration/reopen)`（L:2119）。所以"没有第二次 open"这句话不成立。

- 服务级 MACF 假设：**已排除**，且是三重排除。
  (a) 白名单含 backboardd：`NativeSandboxGrantProcess="backboardd,iconservicesagent,Preferences,MobileSlideShow"`
  （`A650Accelerator.cpp:906-907`，`AGXAccelerator.cpp:111-112`），
  `IOUserClient.cpp:4390` 是 `if (!native_sandbox_grant(service) && mac_iokit_check_open_service(...))` —— 命中即跳过 MACF；
  (b) backboardd 在本 boot 成功 open 63 次（L:1903…L:2762），服务级门是**按进程名确定性**的，不可能第 64 次才拦；
  (c) 更关键：即使是**user-client 级**拒绝也**不会隐藏 open**——mediaserverd 的 deny 出现在 `initWithTask`/`IOServiceOpen` 横幅**之后**
  （L:2861→L:2864→L:2865）。全库 60+ 份 bootlog grep `iokit-open-service` **0 命中**。
- 最便宜反证（零成本，已完成）：对 pid=58 做 OPEN/CLOSE 配对。每次 `0x4147` open 的 calls 恒为 11，
  方法集恒为 `[Unknown,Query,GetTimestamp,GetDeviceInfo,SetPriority]`（L:2118-2149 → L:2150 等）；
  若进过 device_init，则第二次 open 的方法集至少应多出 Query/GetDeviceInfo（`dw_open_connection` 会重调）。
  **结论 2 应改写为："没有任何一次 0x4147 open 走出枚举方法集 ⇒ 没有走到 darwin_device_init"**。

### A3「GetTimestamp×2 只可能来自 tu_knl_darwin_load」

- 代码事实支持：成对调用只有一处 `tu_knl_darwin.cc:2662-2666`；单次调用是 `darwin_device_get_gpu_timestamp`（:2432-2435）。
- **但**：插件侧也存在 GetTimestamp 打点（`A650Accelerator.cpp:494`），而"两次相邻、递增、间隔 ~1.6 ms"
  与 load 的两次**签名相同**（本 boot 间隔 L:2131→L:2144 ≈ 1.6 ms）。单靠方法名/次数无法区分两者，只能靠"每次 open 共 11 次调用"这个总量。
- 未确认：无法从日志排除"这两次是插件自己发的"。最便宜确认：`strings libvulkan_freedreno.dylib` 是否含插件侧私有的
  GetTimestamp 用法——价值低；更实用的是接受 A2 的配对判据（它不依赖这条）。
- 另一个隐性依赖：`if (result == VK_SUCCESS)` 只证明 `tu_physical_device_init` 成功（:2658），
  即 **VkInstance 创建成功**；把它当作"`vkEnumeratePhysicalDevices` 必然 SUCCESS"要再过一步
  （实例已存在、物理设备已入 list，:2681 `list_addtail`），这一步文档没写但确实成立。

### A4「根因 = floor.rs:536 storageBuffer8BitAccess」

- **日志不可证**：`decide_for()` 是**收集全部缺项**（`floor.rs:1322-1383`，多处 `missing.push`），
  不是首个失败即返回；错误串形如 `no bundled Vulkan device meets the runtime contract: runtime floor: [...]`。
  但插件把它截成 **40 字符**：`snprintf(text,...,"PUB no device: %.40s", nmb_last_error())`（`NativeAdrenoMetalPlugin.mm:743`），
  `streamText` 又只发 **63 字符**（`NativeAdrenoUserTest.h:187-193`）。
  解码本 boot 文本流（L:2166 起，逐字符 0x70xx）：`'PUB no device: no bundled Vulkan device meets the runti'` —— **正好停在 "contract:" 之前**，
  一个缺项字符都没留下。所以"缺项 = 8-bit SSBO"是代码推断；"它是第一个缺项"更无从谈起（REQUIRED 约 40 项，`floor.rs:490-...`）。
- **静态部分成立（这是唯一硬证据）**：`tu_device.cc:505` 直取 `props.storage_8bit`；`freedreno_devices.py:771` 才置 True，
  位于 a7xx 段（A650=a6xx_gen3）⇒ `storageBuffer8BitAccess=false` ⇒ `decide_for` **必然**把该设备判为 BelowFloor。
  ⇒ floor 补丁**必要**。
- **但不充分**：同一份 refusals 还包含
  - `DEVICE_EXTENSIONS`：swapchain / robustness2 / calibrated_timestamps / line_rasterization（`floor.rs:30-35`）；
  - 17 条 limits（`floor.rs:1606-...`，如 16384 texture / 2000 sampler / update-after-bind 描述符数）；
  - `TIME_DOMAINS`：要求 `DEVICE + CLOCK_MONOTONIC`（`floor.rs:39-40, 1380`），依赖 Turnip 的
    `vk_common_GetPhysicalDeviceCalibrateableTimeDomainsKHR`（`vk_physical_device.c:287-317`）在本次运行里返回成功（**未确认**）；
  - `VERSION=1.3`（`floor.rs:16`）vs Turnip 的 apiVersion（`tu_device.cc:1291-1295`，a6xx 有 multiview 才给 1.3）。
- 最便宜实验（见 B 的"一次暴露多个"）：不用改逻辑，`diag=1` 即可拿到**全量** refusals。

---

## B. 计划风险（"给 floor 打补丁"推进）

最坏情况，按概率从高到低：

1. **补一个暴露一个**（高）。缺项数量**未知**，因为全量列表被 40 字符截断。且这是个串行过程：
   每轮 = 一次镜像 + 一次启动。风险不在"补错"，而在"每轮只学到一个缺项"。
2. **8-bit SSBO 真的是 shader 用到的**（中）。`floor.rs:529-536` 注释明说 8/16/64-bit 整数、8/16-bit buffer 值是
   translator 生成的 shader 用的；放宽 floor 只是"允许进門"，不改变生成的 SPIR-V 仍可能用 8-bit 类型，
   而 Turnip 在 a6xx 上是否 lowering 干净**未确认**（`tu_device.cc:1469-1470` 的 `has_isam_v` 条件就是这类分叉）。
   表现会是**运行期编译失败/花屏**而不是启动失败，最难查。
3. **过 floor 之后的新阻塞（已埋伏笔，可预先看到）**：
   - `Device::new` 之前就会 `registry.seed_driver_blobs()` + `options.pipeline_cache_dir`（`NativeMetalBridge.rs:155-160`），
     要写缓存目录；而 backboardd 对 `/private/var/tmp/m2v…` 的写入**已被沙箱拒绝**（L:2153、L:2242）。
     插件按 7 个候选目录轮询（`NativeAdrenoMetalPlugin.mm:706-738`），本 boot 只有 2 个通过了 `access(W_OK)`（对应 L:1940/L:2118 两次 open）。
   - 单客户端/单一地址空间（ARCHITECTURE §11.2）+ Turnip 注释 "take the single slot for this device"（`tu_knl_darwin.cc:2347`）：
     设备建好后，扫描输出线程还要用 **open type 0x4148** 再开一条连接（`NativeMetalBridgePhase.h:104`；`CacheExport.h:282`），
     届时可能撞 slot。
   - `grant_indices` 用 `?` 直接冒出 `open()`（`NativeMetalBridge.rs:168`），会绕过 refusals 汇总，错误串形如 `resource-ID grant: …`。
4. **一个未解释的真实调用者**：pid=58 于 L:2762 以 `type=0x1` 打开，L:2765 调 `BoAlloc`，`in=0 out=536`，
   被我们的 `!=` 长度校验拒成 `0xe00002c2`（L:2767-2770）。我们的 `BoAllocReply` 只有 8 字节（`A650Abi.h:82,262`），
   ⇒ 这是按 **Apple 自己的 ABI 编号**（method 2 ≠ 我们的 BoAlloc）说话的客户端。是否会成为第二阻塞：未确认，但它证明"方法集/type"推理必须逐次核对。

**如何在一个镜像里同时暴露多个缺项**（推荐做法）：

- 首选（零代码）：boot arg `diag=1` → 插件设 `SHENG_DIAG`（`NativeAdrenoMetalPlugin.mm:469`）→
  `nmb_device_open` 失败时 `eprintln!("{} device-open refused: {error}")` + `note_encoder_timing(...)`
  （`NativeMetalObjects.rs:188-193`、:212-219 写 `<cache>/timing.log`），
  frontend 在 `diagOn() && nativeIsRenderServer()` 时把 stderr 改指 `<cache>/runtime-stderr.log`（`NativeBridgeMetalFrontend.mm:6918-6930`）。
  **代价：一次启动 + 取文件，无代码改动、无语义改动。**
- 次选（小代码，不依赖设备取文件）：把 `NativeAdrenoMetalPlugin.mm:743` 的 `%.40s` 改为
  `for (p=err; *p; p+=63) streamText(*gpu, chunk)`（`streamText` 自带 0x7fff 分帧，`NativeAdrenoUserTest.h:187`）——
  全量 refusals 直接进 dmesg。
- 同一镜像里顺带做掉的两件事（去噪，不改变行为）：
  ① `NativeMetalBridge.rs:168` 的 `?` 改成 `refusals.push`，让 grant 失败也出现在同一份列表；
  ② 修 `A650Accelerator.cpp:146` 的无条件横幅（见下）。
- 不建议：为了"证伪第 2 条"单独跑一次机——A2 的配对判据用现有日志就能做完（本报告已完成）。

**文档必须同时修的错（会误导后续判断）**：
- §10 排障表 `##### OPEN #2 … DIFFERENT TYPE (device create)` → "出现即说明进入设备创建"**必错**：
  `A650Accelerator.cpp:140-148` 对 `openIndex_>=2` **无条件**打这条，本 boot 打了 60+ 次（L:1916…L:2764），全是 0x4147xxxx 进度打点。
- §9.2 第 3 步的"第一件事就 open"应改为"load 结尾关闭连接、device_init 在 `!dw.open` 时才 open"。
- §9.2/§9.3 的日志引用要标 boot；`0x65c2050f` 不是本日志的数。

---

## C. 决策建议

**先"证伪第 2 条"，但不要为它单独付一次启动：把它与 floor 补丁合进同一个镜像的同一次启动。**理由：

1. 第 2 条现在的**论证是错的**（A2 三点），而它不是结论错。留着它，后面所有"卡在 floor、不在我们驱动"的判断都踩在沙子上；
   修正成本 ≈ 0（读码 + OPEN/CLOSE 配对，已完成）。
2. floor 补丁**必要**（A650 storage_8bit=false 可静态证明），所以两条路都绕不开它；差别只在"什么时候拿到全量缺项"。
3. 成本：一次启动 ≈ 一次镜像构建。串行补丁法最坏 N 次（N=缺项数，未知且 ≥1，可能包含 extensions/limits/time-domains）；
   "一次暴露全量"只需 1 次。用 `diag=1` 或分块 streamText，把 N 变成已知量，再决定补丁边界（只补 A650 真缺的，而不是逐个试）。
4. 判据更新（下次启动直接看这几条，不必再猜）：
   - 出现**第二条** `0x4147` open 且其 CLOSE 含 `BoAlloc`/`CreateQueue` ⇒ 已进 device_init（原判据需作废）；
   - `PUB no device:` 之后跟着的**完整** refusals ⇒ floor 是否唯一缺项；
   - 同一日志里 `type=0x1` / `0x4148` 的调用是否变成 `Success` ⇒ 是否撞上单 slot / 缓存目录沙箱。
