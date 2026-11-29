# userland 状态

更新：2026-11-30（从 _work/archive 原稿重建；最后实测 2026-11-20 前后，**历史环境**）

阶段：userland 能起来（131 进程、稳定 284 s、零崩溃），但**停在苹果 logo，未进 SpringBoard 桌面**；背光/触控未开始。
目标：进入 SpringBoard 桌面（图标底/欢迎界面）并保持 30 秒不熄屏；之后背光、触控可用。
在做：无（P4-A「进 SpringBoard」是上一条工作线的下一步，本机尚未继续）。

卡住：
- **SpringBoard 不进桌面**：`display-scale` 缺失的根因已修（`[adt.chosen.u32] display-scale = 2`），但之后仍停在 logo；桌面是否需要 GPU 合成是未决问题（见 `modules/display/status.md`）。
- `--skip-setup` 与 `skip_setup_args = ["--no-auto-dim"]` 是**必须**项（否则 SpringBoard 起来约 30 秒自动熄屏睡眠），但它们是否已进入当前 payload 未实测确认。
- 无 GPU 时 `IconRendering uses Metal` 必然失败，需要 `lite=2` 关掉 icon services 才能看到 Home Screen/Dock。

下一步：
1) 本机重建 payload 时确认 `payload.json` 里 `"skip_setup": true`、`trust_cache_sha256` 非 null、`[ui] scale == 4`（`scripts/verify-boot-artifacts.py` 会自动卡这三项）。
2) 真机取一次完整日志，确认卡在 SpringBoard 的哪一步（是等 GPU 合成、还是会话/激活）。
3) 按 `lite=2` + `/chosen` 身份属性做一轮单变量对照，判「桌面是否需要 GPU」。

最近验证：2026-11-20 前后 131 进程/284 s/零崩溃；`bsd_init: done` 后 launchd 能被 AMFI 接受（靠 owner trust cache）——均为历史环境。
已排除：AMFI `unsuitable CT policy 0` **不是无解**，缺的是 `--owner-trust-cache`（见 notes）；`display-scale` 缺失导致 SpringBoard+mediaserverd 一起死，已修。
