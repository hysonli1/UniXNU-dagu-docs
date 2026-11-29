# display 结论清单（每条带来源）

> 级别：已实测＝旧文档记载真机验证；已读取＝旧文档明确陈述；待验证＝文档自述未完成/存疑；已排除＝旧文档判定作废。
> 旧文档描述的是 2026-11-20 前后的历史环境：Mac 工作区 `/Users/mymac/...`（Windows 侧为设备操作/中转区）。

- 固件帧缓冲为 `0x9c000000`、1600×2560、stride 6400、32bpp，由 UEFI 交接给内核 — 已实测 — `_work/archive/DISPLAY-STATUS.md:14`「`0x9c000000 1600×2560 stride 6400 depth 32`」
- `GopFramebuffer` 经 `[kernel] embedded_components` + `build-gop-display-dagu.py` 链进内核；180 个 `IOMobileFramebufferLegacy` 方法靠 vtable 重定位绑定（无符号表） — 已实测 — `_work/archive/DISPLAY-STATUS.md:15`「180 个 `IOMobileFramebufferLegacy` 方法靠 vtable 重定位绑定」
- 槽位数口径：真机 vtable 358 项全非空、绑定表 338 条、抽象槽 9 个 — 已实测 — `_work/archive/DISPLAY-PORT-NOTES.md:63`「vtable 358 项**全非空**」+ `:79`「abstract slots: [211, 213, 245, 246, 306, 307, 337, 338, 345]」
- 「190 槽」是 `build-arm-driver.py` 的通用驱动 ABI 口径，与显示侧 180 方法/358 槽不是同一计数，引用前需对齐 — 待验证 — 口径差异源于 `_work/archive/DISPLAY-STATUS.md:15` 与 358 vtable 描述的并存
- 类大小/元类地址正确：`metaclass 0xfffffff006b35940`、`classSize 0x18a0` 与真机精确匹配 — 已实测 — `_work/archive/DISPLAY-STATUS.md:16`「`classSize 0x18a0` **精确匹配**」
- 显示已发布到 IOKit：`stage=10`、`registration_observed` registryID 非 0；presenter `attached=1 started=1` — 已实测 — `_work/archive/DISPLAY-STATUS.md:18`「`stage=10`（已发布）」、`:19`「`attached=1 started=1`」
- swap 校验通过：`accepted=1 reason=0`，`verify_swap failed` 从 506 降到 0 — 已实测 — `_work/archive/DISPLAY-STATUS.md:20`「`verify_swap failed` 从 506 降到 **0**」
- 写通路与上屏已验证：四色带 + 苹果 logo 实际显示 — 已实测 — `_work/archive/DISPLAY-STATUS.md:21`「四色带验证 + **苹果 logo 实际显示**」
- 内核文字控制台在首次成功 transfer 后释放（`dagu_video_console_active=0`），`dagu-video-console=0` 可永久关 — 已实测 — `_work/archive/DISPLAY-STATUS.md:22`「首次成功 transfer 后 `dagu_video_console_active=0`」
- `IOSurface` 布局（21H461 实测）：`+0x30`=IOBufferMemoryDescriptor、`+0x58/60/68/80/90`=w/h/stride/format/allocation、`+0x1a8/+0x248`=OSDictionary、`+0x2d0`=IOSurfaceClient — 已实测 — `_work/archive/DISPLAY-STATUS.md:53`「`+0x30` | **`IOBufferMemoryDescriptor`** | 类名探测」
- `planes` 必须恒为 0：组件 `nativeBgra()` 对 `0x42475241` 要求 `planes==0`，给 1 会被拒 — 已实测 — `_work/archive/DISPLAY-STATUS.md:63`「`planes` 恒为 **0**」
- 21H461 无 C++ 符号：`__ZN25IOMobileFramebufferLegacy` 等计数全为 0，只能靠内容锚点 + vtable 重定位 + `getMetaClassWithName` — 已实测 — `_work/archive/DISPLAY-STATUS.md:68`「在 kernelcache 里计数**全为 0**」
- SpringBoard 崩溃根因是 `/chosen/display-scale` 缺失：scale=0 ⇒ 点尺寸 `inf` ⇒ FBS 断言；修法 `[adt.chosen.u32] "display-scale" = 2`（800×1280 点） — 已实测 — `_work/archive/DISPLAY-STATUS.md:31`「`/chosen/display-scale` 缺失 = SpringBoard 崩溃的根因」、`:41`「display-scale" = 2」
- 崩溃现场字符串证据来自 `DAGU-STK`：`FBSDisplayMode cannot be configured as requested … infxinf@0x (1600x2560/0)` — 已实测 — `_work/archive/DISPLAY-STATUS.md:209`「FBSDisplayMode cannot be configured as requested」
- 当前卡点：`accepted=4`、transfer 在跑但画面停在苹果 logo，对应参考板 e5「有 swap 无 copy」的早期态（e5 可见 UI 需 32 次真实 copy） — 已实测 — `_work/archive/DISPLAY-STATUS.md:242`「我们当前 `accepted=4`、`transfer` 在跑但画面停在 logo」
- 桌面合成在 e5/alioth 成功、dagu 不出；驱动链路（发布→presenter→surface→校验→copy→retire→walk）已逐项对齐 — 已读取 — `_work/archive/DISPLAY-STATUS.md:294`「驱动链路…与 e5/alioth 逐项对齐，全部完成」
- 未决问题：21H461 桌面是否需要 GPU——e5 出桌面证据出自 `gpu-r390-evidence.json`，可能是 GPU 合成而非纯 CPU — 待验证 — `_work/archive/DISPLAY-STATUS.md:298`「本线的桌面是否需要 GPU」、`:303`「很可能是 GPU 合成出来的」
- SpringBoard/mediaserverd 的 `sig=5` 落在 `FrontBoardServices +0xf744` 的 `brk #0`，非内核注入/jetsam；断言原文与 selector 未取到 — 已读取 — `_work/archive/DISPLAY-PORT-NOTES.md:1443`「崩溃点定位完成：FrontBoardServices + 0xf744」
- 进 SpringBoard 需 `--skip-setup`（写 `SetupDone=true`）+ `skip_setup_args=["--no-auto-dim"]`（否则约 30 秒熄屏睡眠）+ `lite=2`（无 GPU 时禁 icon services） — 已读取 — `_work/archive/DISPLAY-STATUS.md:82`「`unixnu build payload --skip-setup`」、`:83`「`skip_setup_args = ["--no-auto-dim"]`」
- presenter 之前有硬阻塞：`native_legacy_prepare_scanout` 必须返回 `true`，否则直接放弃该帧 — 已实测 — `_work/archive/DISPLAY-PORT-NOTES.md:1055`「由 `false` 改成 **`true`**。这是硬阻塞」
- 背光（KTZ8866 @ I2C 0x11）未开始，面板走默认亮度 — 已读取 — `_work/archive/DISPLAY-STATUS.md:24`「背光（KTZ8866） | ❌ 未开始 | 面板走默认亮度」
- 触控（Himax SPI）未开始，进桌面后必需 — 已读取 — `_work/archive/DISPLAY-STATUS.md:25`「触控（Himax SPI） | ❌ 未开始 | 进桌面后必需」
- 启动菜单自身按 1600×2560 portrait、scale 5 排版；与 iOS 侧 `display-scale=2` 是两个独立标度，勿混用 — 已读取 — `_work/archive/MENU-LAYOUT.md:3`「1600 x 2560 portrait, scale 5」
- 菜单四条目时第四张卡（Tools）不绘制（源码即如此），属菜单/显示交界的既知现象 — 已读取 — `_work/archive/MENU-LAYOUT.md:22-23`「four menu entries, the fourth card (Tools) is not drawn」
- 旧文档路径为 Mac 历史工作区 `/Users/mymac/Desktop/work/unixnu-dagu-3/`，本次重建的路径在 `/Users/lihaisong/...`，行号引用需按当前仓库重核 — 已读取 — `_work/archive/DISPLAY-PORT-NOTES.md:4`「所有路径相对 Mac 工作区 `/Users/mymac/Desktop/work/unixnu-dagu-3/`」
