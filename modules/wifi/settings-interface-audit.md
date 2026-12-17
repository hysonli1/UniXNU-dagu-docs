# Wi-Fi × iPadOS 17.7.11（21H461）`设置 → 无线局域网` 系统面接口审计

> **只读审计**（2026-12-10）。无真机、无构建；未改任何代码/补丁/`board.toml`。
> 目的：C-2 上机之前，把"设置里为什么会出现 Wi-Fi、开关与列表走哪条接口、用户态要带哪些件、要打哪些补丁"一次性钉死。
> 证据级别沿用 `work-rules.md` §2：**已实测** / **已读取** / **待验证** / **已排除**。
> 别名：`R:` = `refs/other/SM8150_UniXNU-j716f-Denis0x00/`；`X:` = `out/dagu/ipados-17.7.11-21H461/dagu/tree/.cache/xnu-work/`（本机 XNU 源码）；其余相对 `UniXNU-dagu/`。

---
## 0. 五项结论（一行版）

| # | 问题 | 结论 | 证据 |
|---|---|---|---|
| 1 | 设置里出现 Wi-Fi 的门槛 | **三道独立门**：launchd 作业的 `_LimitLoadToDeviceTree` 要 `wlan` 节点；MobileGestalt 的 wifi capability 要 `/chosen/mac-address-wifi0`；IORegistry 要空壳类 + 一串属性 | 已实测（参照机）+ 已读取（本仓 XNU） |
| 2 | 内核 ↔ `wifid` | **全部走 socket ioctl**（`SIOCSA80211`/`SIOCGA80211` + 40 B `apple80211req`）与 **kev 事件**；IOKit user client 被**故意拒绝** | 已实测（参照机 219+ 次 ioctl） |
| 3 | 用户态依赖件 | `unixnu-wpa_supplicant` + 重签 `launchd.plist` 缓存 + 两条 union-mount；TrustCache **默认 category 0**，Wi-Fi 侧**不需要** 7 | 已实测（参照机跑通） |
| 4 | 内核补丁 | 只需**一个新增补丁**（两个 mount 块）；`ifnet`/`IO80211`/`BPF`/`kev` **一个都不用打** | 已读取（本机内核产物） |
| 5 | 对接路线 | C-2（报文）→ **C-2.5（系统面骨架，可与 C-3 并行）** → C-3（真实扫描）→ C-4（开关+SSID+联网） | 设计建议 |

---
## 1. 门槛一：launchd 的 `_LimitLoadToDeviceTree`（ADT）

`com.apple.wifid` 是带设备树条件的 launchd 作业：**设备树没有名为 `wlan` 的节点它就不启动**，启动后才向 `en0` 发 `Apple80211` 请求。
- 已实测：`UniXNU/docs/zh/devices/evb10.md:459`（无节点时 `wifid` 从不启动；加了节点后 75 s 进进程表并开始发 ioctl）、`evb10.md:198`；
  `UniXNU/docs/zh/devices/sheng-vanzhang329.md:454`（并明确 **MAC 可读、流量能通都不代表 wifid 已启动**）。
- 同一 cache 里其他设备树门（`iomfb_bics_daemon`/`threadradiod`/`chassisplatformhostd`…）与本板无关，只有 `wifid (wlan)` 是我们的：`UniXNU/docs/zh/devices/aston.md:264`。
- **本仓现状（已读取）**：`dts/dagu.dts:44-48` 已有 `wlan { compatible = "qcom,wcn6855"; unixnu,adt-name = "wlan"; status = "okay"; }`。
  ADT 生成器只导出带 `unixnu,adt-name` 的节点并挂成 `/arm-io/<name>`（`UniXNU/scripts/unixnu/devicetree.py:407-417`）⇒ **门槛一已满足**。
- 两处不阻塞的漂移：compatible 写 `qcom,wcn6855` 而参照机写 `qcom,qca6390`（`R:dts/j716f.dts:9-11`）——IONameMatch 按**节点名精确匹配**、不看 compatible；`device_type` 缺失，参照机同样没有，不需补。

---
## 2. 门槛二：MobileGestalt 的 wifi capability（`/chosen`）

Settings **只有**在 MG 的 wifi capability 为真时才显示 Wi-Fi 行；`kern.hv_vmm_present` 为真时（我们就是），该能力**从 `/chosen/mac-address-wifi0` 读**。
- 已实测：`UniXNU/docs/zh/devices/evb10.md:463`（"a Wi-Fi row only if MobileGestalt's wifi capability is true, and in a virtual machine it reads that from `mac-address-wifi0` of `/chosen`"）。
- 本仓 `board.toml:256`（`[adt.defaults.u32] "vmm-present" = 1`）⇒ **我们走的就是这条读法**，不是真实硬件探测。这是最容易误判的一条。
- MG 把答案缓存在 Data（`systemgroup.com.apple.mobilegestaltcache`），首启答 false 会一直 false。本仓已有每 boot 删除缓存的钩子：
  `X:bsd/kern/kern_exec.c:7557-7569`（unlink 缓存 plist）、调用点 `:7747`、整段受 `:7665` 的 `gpu-addon=1` 门控，而 `board.toml:147` 已有 `gpu-addon=1` ⇒ **不必重建 Data** 就能让新属性生效。
- 参照机写属性：`R:package/wireless/J716fWifiStack.cpp:303-323`（`publishWifiMac()` 同时写 `/chosen/mac-address-wifi0` 与 `/arm-io/wlan/local-mac-address`，**已存在则不覆盖**）；
  MAC 由 `unique-chip-id` 派生并置本地管理位（`J716fWifiStack.cpp:285-301`）。本仓 `board.toml:199` 是 `unique_chip_id = "required"` ⇒ 同一派生法可用，不必新增 ADT 键；
  若要静态写死则走 `[adt.chosen.data]`（`UniXNU/scripts/unixnu/devicetree.py:366-373`，值是字节表）。
- **本仓缺口**：这两个属性**目前无人写**（`board.toml` 无 WiFi MAC 键、`dts/dagu.dts` 不含）。且必须在**任何用户态读 MG 之前**发布（内核启动期，不是等 PCIe 探测成功之后）。

---
## 3. 门槛三：IORegistry 服务与属性（本仓没有 IO80211Family 可继承）

**硬事实（已读取，本仓产物）**：`out/dagu/ipados-17.7.11-21H461/dagu/kernel/kernel.json` 的 `components` 只 **30 项**，其中**没有** `com.apple.iokit.IO80211Family`、`IONetworkFamily`（`codeless_components` 只有 `IOHIDEventDriver`）⇒ **不能继承，只能自声明同名空壳类**。
参照机做法（`R:package/wireless/J716fWifiNet.cpp`）：`IO80211Controller : IOService`（`:1080-1081`）、`IONetworkInterface : IOService`（`:1082-1083`）、
`IO80211Interface : IONetworkInterface`（`:1084-1091`，`newUserClient` → `kIOReturnUnsupported`）、`IONetworkStack` + 其 user client（`:1093-1113`，这个反而成功）。

`publish_registry`（`:1125-1153`）发布 `IONetworkStack`、controller（名可任意，参照机 `J716fWLANController`）、interface（`J716fWLAN`），属性表如下——**这就是"系统侧认可一块 Wi-Fi 网卡"的最小充分集**：

| 节点 | 属性 | 值 | 行号 |
|---|---|---|---|
| controller | `IOMACAddress` | OSData 6 B | `:1138` |
| controller | `IOBuiltin` | `true` | `:1139` |
| interface | `IOInterfaceName` / `BSD Name` | `en0` | `:1142-1143` |
| interface | `IOInterfaceNamePrefix` | `en` | `:1144` |
| interface | `IOInterfaceType` | `IFT_ETHER`（OSNumber 32） | `:1145` |
| interface | `IOInterfaceUnit` | `0` | `:1146` |
| interface | `IOBuiltin` / `IOPrimaryInterface` | `true` / `true` | `:1147-1148` |
| interface | `IO80211InterfaceRole` | `Infrastructure` | `:1149` |

- **没有** `IO80211CountryCode`（参照机全仓 grep 零命中）。国家码只经 `apple80211` 请求 51 回答，值从最强 BSS 的 beacon IE 7 现算，扫不到给 `XX`
  （`:714-731`，回答处 `:960-962`）⇒ 别去找"缺 CountryCode 所以列表空"这种因。
- `en0` 必须真是 `en0`：本板没有别的 ifnet，unit 0 空闲（`board.toml` 无冲突项）。

---
## 4. 内核 ↔ `wifid` / AirPort：接口面清点

### 4.1 控制面 = socket ioctl（**不是** IOKit 方法）

`IO80211Interface::newUserClient` 返回不支持（`R:package/wireless/J716fWifiNet.cpp:1087-1089`）⇒ 用户态没有 IOKit 通道，全部控制压在 ifnet 的 `ioctl` 上。

| ioctl | 值 | 语义 | 行号 |
|---|---|---|---|
| `SIOCSA80211` | `0x802869c8` | set：开关/扫描/关联/断开 | `:57` |
| `SIOCGA80211` | `0xc02869c9` | get：状态/结果/能力 | `:58` |
| 参数 | `apple80211req` **40 B** | `if_name[16] type val len kernel data` | `:61-71` |
| `SIOCGIFMEDIA` | — | 报 `IFM_IEEE80211|IFM_AUTO`，`IFM_ACTIVE` 随链路 | `:1041-1055` |
| `SIOCSIFFLAGS`/`MTU`/`SIFADDR`/多播 | — | 直接返回 0（不做事） | `:1058-1063` |

`req_type` 枚举 `:73-82`、分发 `:744-1018`。**Settings 的一条完整"连接"只用 5 个 type**：

| type | 名 | 方向 | 行为 |
|---|---|---|---|
| **19** | `kPower` | set/get | 开关。set 读 `in[2]`→`gPower`，关时 `disconnect_user()`；get 回 24 B（`w[2]`=电源∧非off）`:758-767`, `:904-907` |
| **10/86** | `kScanReq`/`kScanReqMultiple` | set | 触发扫描；86 是命名扫描，体 `0x14e8` | `:768-833` |
| **11** | `kScanResult` | get | **迭代式**，每次一条、游标前移，读完 `EIO` | `:982-995` |
| **20** | `kAssociate` | set | Settings 的 Join；`key_cipher=6`（32 B PSK）→ 转 64 hex | `:834-881` |
| **21** | `kAssociateResult` | get | `0 pending/1 ok/2 failed/9 timeout/21 bad-key` | `:964-965` |
| 其余常被问 | 13 state、1/9 SSID/BSSID、12 caps、51 country、27/254 信道、103 current network、22/29 断开/去认证 | | `:906-1010` |

**三个布局必须照抄，否则列表空或扫描被拒**（`R:package/wireless/WifiScan.h`）：
1. **caps 12 字节位图，bit 22 = 命名扫描、bit 46 = scan-done 事件**（`:1-25`）。缺 22，命名扫描在框架里立刻 `-3903`、到不了驱动；缺 46，框架不等 scan-done。
2. 命名扫描体：`0x8` 条目数、`0xc` 起每项 **40 B**（version/长度/32 B SSID），最多 9 名 + 1 个零项通配，`0x200` 是 scan type（3=用已有结果）（`:29-46`）。
3. 信道表：86 号在 `0x210` 计数、`0x214` 起每项 **12 B** `{version, channel, flags}`，`0x8`=2.4 G、`0x10`=5 G，最多 32 频点（`:85-96`）。

### 4.2 事件面 = kev（`kev_post_msg`）

| 事件 | class / subclass | event_code | 行号 |
|---|---|---|---|
| Apple80211 族 | `kev_class=6`、`kev_subclass=1`、`KEV_VENDOR_APPLE` | 1 power、2 ssid、3 bssid、4 link、**9 assoc done**、**10 scan done**、39 rssi | `:161-176`，枚举 `:83-88` |
| 链路层（`configd`/IPConfiguration 用） | `KEV_NETWORK_CLASS`/`KEV_DL_SUBCLASS` | `KEV_DL_LINK_ON`/`_OFF` + `net_event_data` | `:179-196` |
| 关联结果载荷 | 27 版 `assoc_event27`（10×52 attempts）；17 版只发空载荷 | — | `:210-222`，结构 `:90-93` |

`post_link()` 还会同步 `ifnet_set_flags(IFF_RUNNING)`（`:181`）——Settings 的"已连接"读的是它 + kev，不是某个 IOKit 方法。

### 4.3 ifnet 面与私有面

`:1156-1203`：`ifnet_allocate_extended()` 用 `IFNET_INIT_LEGACY|IFNET_INIT_NX_NOAUTO`（`:1166`）、`family=IFNET_FAMILY_ETHERNET`、
**`subfamily=IFNET_SUBFAMILY_WIFI`（`:1170`）**、`type=IFT_ETHER`、`demux=ether_demux`、`framer=ether_frameout`、`ioctl=if_ioctl`；
`ifnet_set_eflags(IFEF_ENQUEUE_MULTI)`（`:1194`）、**`bpf_attach(ifp, DLT_EN10MB, 14)`**（`:1196`，`tcpdump`/pktap 可用）；`ifnet_set_lladdr`+`IFF_UP` 后 `publish_registry("en0")`（`:1197-1200`）。
本仓 XNU 有 `IFNET_SUBFAMILY_WIFI = 3`（`X:bsd/net/kpi_interface.h:143`），但**没有** `ifnet_set_subfamily()` 函数——只能经 `ifnet_init_eparams` 字段给（`X:bsd/net/kpi_interface.h:1140`）。
**私有面别混**：`R:package/wireless/nw_control.h:1-16` 的 `org.unixnu.wifi.control`（magic `0x3143574e`、40 B 头、13 个操作）是**我们自己**的 supplicant↔驱动通道，
替换的是 nl80211/cfg80211；`nw_control_endpoint.h:1-12` 明确"回调与指针绝不跨用户态"。系统**不**经它。

---
## 5. 用户态依赖件、union-mount 与 TrustCache

| 件 | 落点（union 之后） | 内容 | 证据 |
|---|---|---|---|
| `unixnu-wpa_supplicant` | `/usr/libexec/unixnu-wpa_supplicant` | 自建 arm64 iOS17 二进制，`-Dsheng -ien0 -c/private/var/ngpu/etc/wifi/wpa_supplicant.conf -q -s` | `R:scripts/pack-j716f-wifi-overlay.py:24,152-167` |
| `wpa_supplicant.conf` | `/private/var/ngpu/etc/wifi/wpa_supplicant.conf` | 只有 `ap_scan=1`，网络来自控制通道，**不预置 SSID/PSK** | 同上 `:262-263` |
| `launchd.plist`（合并缓存） | `/System/Library/xpc/launchd.plist`(+`.sig`) | stock 作业表 + `org.unixnu.wifi.supplicant`（`RunAtLoad`/`KeepAlive`/root） | 同上 `:140-181,236-243` |

必须换 launchd **缓存**而非 `LaunchDaemons/*.plist`：launchd 开机即缓存作业定义——我们蓝牙已实测过（`_work/decisions.md` D-023 ③，`v47`）。参照机用 `build_detached_codesig` 重签，identifier `org.unixnu.wifi.launchd-cache`。

`native_gpu_addon_mount(source, point, visible, own, stage, status)` 的契约（`X:bsd/kern/kern_exec.c:7213-7260`）：source 必须存在（stage 1，天然自门控）
→ `bindfs` `MNT_RDONLY|MNT_UNION` → **`visible` 这条被封存 lower 条目仍可见**（stage 3-4）→ **`own` 透过 union 可见**（stage 5 才算成功）。挂在 Data 之后、launchd 之前，受 `gpu-addon=1` 门控。
参照机两块（`R:patches/xnu/j716f-wifi-launchd-cache.patch:8-26`）：

| source | point | `visible`（keeper，必须是 overlay **不**替换的 stock 条目） | `own`（判定项） |
|---|---|---|---|
| `/private/var/ngpu/xpc` | `/System/Library/xpc` | `/System/Library/xpc/launchd.plist.sig` | `/System/Library/xpc/launchd.plist` |
| `/private/var/ngpu/wifi-bin` | `/usr/libexec` | `/usr/libexec/launchd_cache_loader` | `/usr/libexec/unixnu-wpa_supplicant` |

**TrustCache `constraintCategory`：Wi-Fi 侧默认 0，不需要 7。**
- 参照机对**每个** extra CDHash 写 `hash + bytes([2,0,0,0])`，即 **category 0**（`R:scripts/pack-j716f-gpu-addon.py:116-117`），`wifi_supplicant_cdhash` 也走这条
  （`pack-j716f-wifi-overlay.py:335-344`），而该机 **Settings → Wi-Fi 自动加入真机跑通**（`R:porting.toml:556`）。
- 我们 `cc=7` 的教训（D-023 ④、`v48` `Launch Constraint Violation c[8]p[1]`）成立条件是**替换被封存的 Apple 平台二进制**（`/usr/libexec/lockdownd`、`/usr/sbin/bluetoothd`），AMFI 按路径/entitlement 查约束模板。
- ⇒ `unixnu-wpa_supplicant` 是**新路径、非平台二进制**，先给 **0**；只有日志真出现 `AMFI: launch constraint`，才对**单个** CDHash 升 7（一次一个，不改共享默认；入口 `scripts/dagu/build-dagu-owner-trust.py:46-48`）。重签的 `launchd.plist` 缓存条目同理先 0。

---
## 6. 内核补丁需求：已有 / 需新增 / 明确不需要

**已有可复用（已读取）**：`native_gpu_addon_mount` + `NGPUADD2` addon 链已落地——`patches/xnu/dagu-bt-addon-mount.patch:34-40`、`dagu-audio-addon-mount.patch:29-31`、
`dagu-lockdown-pairtrust-mount.patch:32`；boot args 已有 `gpu-addon=1`/`bt-addon=1`/`audio-addon=1`（`board.toml:144-147`）；MG 缓存清理与时序钩子在 `X:bsd/kern/kern_exec.c:7557,7665,7747`；
addon 打包/测量可照抄 `scripts/dagu/userland/dagu-bt-userland.py`（条目表 + cdhash + `--no-addon` 两段式）。

**需新增（1 个）**：`patches/xnu/dagu-wifi-addon-mount.patch`——在 `native_gpu_addon_prepare()` 里加第三个块（§5 的两个 mount + 4 个诊断全局量），
门控用新 boot arg `wifi-addon=1`（比复用 `gpu-addon=1` 更利于单变量止损），`patches/xnu/series` 登记。visible/own 两参数别写反：`xpc` 的 keeper 是 `.sig`，`/usr/libexec` 的是 `launchd_cache_loader`。

**明确不需要（已读取，重要）**：① 任何 `ifnet`/`IO80211`/`BPF`/`kev` 的 XNU 补丁——本机内核产物里 `_kev_post_msg`、`_ifnet_allocate_extended`、
`_ifnet_attach`、`_ifnet_set_lladdr`、`_ifnet_set_eflags`、`_bpf_attach`、`_ether_demux` 逐个在 `out/.../kernel/kernel.macho` 命中；
② IO80211Family 预链接（`kernel.json` 30 项里没有，见 §3），自声明空壳类是唯一路；③ patch Apple 用户态二进制（supplicant 自建，蓝牙 `bluetoothd` 那套不适用）。

---
## 7. 与 C-2 / C-3 的分阶段对接路线（最小里程碑）

| 里程碑 | 做什么 | 可读回判据 | 系统面上首次可见 |
|---|---|---|---|
| **C-2**（`FW_INIT_DONE_IND 0x0038`） | MHI Ch20/21 + QRTR + QMI WLFW 下发 `regdb`/BDF/`m3`（`package/drivers/Wifi/DaguWifiPhaseC2.h:1-30` 已写好顺序，命令 `wifi.phasec2`） | `0x0038` 一次 + `resp.result=0` 全绿；`gfsr=0` | 全黑（有意） |
| **C-2.5**（新增建议，**可与 C-3 并行、不依赖固件**） | 空壳类 + `en0` ifnet + kev + registry 属性 + `/chosen/mac-address-wifi0`；**用假 scan 结果**驱动列表 | Settings 出现 Wi-Fi 行（§2）、开关 → `SA80211 19`、列表出现假 SSID（`GA80211 11` 迭代） | **Settings 行、开关、列表** |
| **C-3** | CE/HTC/WMI（或移植 ath11k），真 SSID/RSSI 落进 `sheng_wifi_scan_multiple` | `WMI_READY` + ≥1 条 scan event + ≥1 条 BSS（SSID+RSSI） | 真列表 |
| **C-3.5** | `kAssociate` 链路：20（cipher 6/PSK）→ 状态机到 UP | `kEvAssocDone=1`、`kEvSsidChanged`、`KEV_DL_LINK_ON`、`IFF_RUNNING` | 打勾/转圈结束 |
| **C-4** | DHCP/IP 就绪 + 记住网络 + 自动加入 | `en0` 有 IPv4、`SIOCGIFMEDIA` 报 ACTIVE、重连无需再输密码 | **完整"设置 → Wi-Fi"闭环** |

把 C-2.5 单列的理由：§1/§2/§3 三道门与全部 ioctl 布局都能用假数据在**一次上机**里验完，失败点与芯片完全解耦；否则 C-3 一失败就分不清"射频没通"还是"布局错了"——蓝牙 C-2 是同一种形状。

---
## 8. 未决（按会咬人的顺序）

| # | 未决 | 怎么解 | 阻塞 |
|---|---|---|---|
| U1 | `publish_registry` 是否 load-bearing（wifid 认可 Wi-Fi 网卡靠 `IO80211Interface` 类名，还是只靠 ifnet+ioctl） | 单变量：C-2.5 后临时去掉三个空壳类的发布，看 Settings 行/开关是否仍在 | C-2.5 |
| U2 | MAC 来源：`board.toml` 无 WiFi MAC 键，`/chosen/mac-address-wifi0` 无人写 | 照参照机从 `unique-chip-id` 派生（`board.toml:199` 已 required，`R:package/wireless/J716fWifiStack.cpp:285-301`），且须在 MG 读之前发布 | 门槛二 |
| U3 | `IO80211InterfaceIPConfigurationBusy` 是否必须发布 | evb10 记录转圈靠它变 false 才结束（`UniXNU/docs/zh/devices/evb10.md:462`），但**参照机全仓没有该属性**且照样连上 ⇒ 大概率由 `configd` 自己置；C-4 若转圈不停就在 `en0` 上补发布 | C-4（弱） |
| U4 | 缺 `IO80211CountryCode` 会不会拖慢/拒绝扫描 | 参照机零命中仍能扫（`R:package/wireless/J716fWifiNet.cpp:714-731` 走 IE 7 + `XX` 兜底）⇒ 先不补；出现"扫描成功但列表空"再作单变量加 | C-4（弱） |
| U5 | 去掉 `vmm-present=1` 会让 MG 改走真实硬件判据，`/chosen` 捷径失效 | 保持 `board.toml:256` 不动；任何改 vmm/身份的决定都要重跑 §2 验证 | 门槛二 |
