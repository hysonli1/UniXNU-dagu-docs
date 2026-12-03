# native-sandbox-grant.patch（草案，未在真机验证）

对象：`out/feeds/xnu-b7545ced/iokit/Kernel/IOUserClient.cpp`（commit d8b8029）。
放行须同时成立：provider 类在白名单内、client 属性 `NativeSandboxGrant` 为 `OSBoolean true`、调用者不是 `kernel_task`。缺一即走原路径与原日志。

## Hunk（源行 → 打后行）

| # | 位置 | 意图 |
|---|---|---|
| 1 | :4326 → :4327-4384 | key、provider 类白名单、`native_sandbox_grant_client()`。类白名单是防通用后门的关键：grant 只对驱动自己的 provider 类生效，别的 kext 的 client 借不到。 |
| 2 | :4356 → :4420 | 服务级 `mac_iokit_check_open_service()` 之前放行；此处还没有 client，只能读 provider 上的同名 key。**未确认是否必要，可整块删除。** |
| 3 | :4515 → :4585；:4524 → :4598 | client 级 `mac_iokit_check_open()` 放行并写审计行；同一 hunk 内跳过 `io_filter_resolver`，否则 grant 会被 resolver 再拒一次。 |

## 驱动侧配合（补丁本身不放行任何东西）

`A650AcceleratorService::newUserClient()` 返回前 `client->setProperty("NativeSandboxGrant", kOSBooleanTrue)`；用 hunk 2 时 `PublishAccelerator()` 里还要在 service 上设同一 key（`agx` 上的 `NativeSandboxGrantProcess` 是旧机制，与本草案无关）。

## 真机验证

- 出现 `IOUC <client> opened by the grant of provider <provider> in process <proc> (sandbox verdict replaced)` = 驱动授予。
- 沙箱自己放行时**没有**这一行；被拒仍是 `IOUC %s failed MACF` / `failed sandbox`。
- 抓取：`idevicesyslog | grep IOUC`，或 `log show --predicate 'eventMessage CONTAINS "IOUC"'`。

## 回滚

删 `patches/xnu/series` 里那行与补丁文件后重建；只删 hunk 2 即退回"仅客户端级"。强制重展开：删 `out/.../tree/.cache/xnu-work`（别删 `tree/build/`）。

## 未确认

- `:4356` 是否真挡：同型 12377 树的同类补丁同时改了它（`UniXNU/patches/xnu/zzw-native-adreno-sandbox-grant.patch:42`），本树未验证。
- `io_filter_resolver` 是否必挡；跳过它后 client 没有 `filterPolicy`，`:4950/:5072/:5186` 的外部方法过滤行为可能变化。
- 类名：今天发布的是 `A650AcceleratorService`（`package/Gpu/service/A650Accelerator.cpp:295`），接入计划要做成 `AGXAccelerator`（`_work/modules/gpu/agx-integration-2026-12-03.md` D2）；白名单两条都在，稳态后按实际类名留一条。

## 与现有补丁冲突（必读）

arch 层已应用 `zzw-native-adreno-sandbox-grant`、`zzwb-native-sandbox-grant-set-properties`（`UniXNU/profiles/arch/arm64/patches/xnu/series:50-51`；`xnu-inputs.json` 也列；`tree/.cache/xnu-work` 的 `:4390/:4550/:4559` 已有 `native_sandbox_grant(service)`）。它们与本草案改同一段代码，不能并存（对 xnu-work 跑 `git apply --check` 报 patch does not apply）。落地二选一：以本草案替代那两条（需在 device series 重列 arch 条目），或按 zzw 之后的树重生成叠加版。

## series 建议

`dagu-native-sandbox-grant.patch`，device 层，排在 `dagu-video-physical.patch` 之后。

## 校验

对 feed 树 `git apply --check` 通过，应用结果与 `new/` 逐字节相同；`orig/`、`new/` 为生成用的两份副本。未编译、未上机。
