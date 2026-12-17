# DaguLab.app（原生 iPadOS 17 硬件诊断应用 — 已暂存/独立归档）

> **当前状态**：已暂停，**与主线内核/SysHook/addon 完全解耦**（不参与 `board.toml`、`compose-hooks.py` 或任何 `boot.img` 构建）。

## 目录结构

- `ObjC/{main.m, DLProbeApp.h, DLProbeApp.m}`：App-0 原生 UIKit 探针（检测 `sysctlbyname("kern.hw_mon_read")` 沙箱直读权限、`127.0.0.1:8766` 探测与 `CoreMotion` 采样）。
- `Resources/{Info.plist, DaguLab.entitlements}`：Bundle 清单与权限文件（已修正为 `0644`）。
- `build-dagulab.py`：独立编译、生成图标、4 KiB ad-hoc 签名与自检脚本（产物默认输出到本目录 `build/`，不写入主仓 `build/`）。

```bash
# 自检（不依赖主线，纯宿主侧）
python3 _work/tools/dagulab-app/build-dagulab.py --self-test

# 仅编签名出 bundle（输出到 _work/tools/dagulab-app/build/DaguLab.app）
python3 _work/tools/dagulab-app/build-dagulab.py
```

## 为什么放弃 SysHook `/Applications` addon 方案

2026-12-18 实机验证 + 21H461 `mobile_installation_proxy` / `SpringBoard.framework` / `SpringBoardHome.framework` 逆向结论：

1. 通过 SysHook `bindfs` union 叠挂到 `/Applications/DaguLab.app` 后，虽然 `installd` 已注册 `org.unixnu.dagulab`（187 号应用），但 `uid=mobile` 的 `mobile_installation_proxy` / `lsd` / `SpringBoard` 调用 `CFBundleGetInfoDictionary` 读取 `Info.plist` 失败并静默返回空字典（仅剩 17 个基础键，丢失 `CFBundlePackageType` 等全部原始键），导致 `SBApplicationController` 建不出 `SBApplication`，桌面与 Spotlight 均不可见。
2. 决定**后续不再走内核 addon 叠挂方案**，以免污染主线 `patches/xnu/dagu-syshook-mount.patch` 与 `SysHook/hooks/`。

## 后续重启方向（非 addon 路线）

- 将 `Info.plist` 转为 `binary1`（`plutil -convert binary1`）并保持 `0644` 权限；
- 研究直接作为 **User App** 安装/部署到 Data 卷应用容器（`/private/var/containers/Bundle/Application/<UUID>/DaguLab.app` 或走标准安装通道），免去 `/Applications` union 与 `IconState` 手工维护，实现自动出图标与 Spotlight 收录。
