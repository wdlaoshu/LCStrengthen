# NOTICE

LCStrengthen 是下面三个项目的合并衍生作品。合并后的整体按 **AGPL-3.0** 分发。

## 图标网格模块 — LCGridLayout

- 作品：LCGridLayout — LiveContainer 宿主侧图标网格插件
- 原始作者：Kan9e（<https://github.com/Kan9e>）
- 原始仓库：<https://github.com/Kan9e/LCGridLayout>
- 许可：GNU Affero General Public License v3.0
- 本仓库采用的版本：wdlaoshu/LCGridLayout 1.2.2（在 Kan9e v24 基础上二次开发）

对应源码：`Sources/LCGridKit.m`。类名与函数名保留 `LG*` 前缀，未改名。

## 切换器模块 — LCSwitcher

- 作品：LCSwitcher — LiveContainer / Gnoix 单任务 & 多任务侧边栏切换器
- 作者：Oily / Gnoix
- 仓库：<https://github.com/wdlaoshu/lcswitcher>
- 许可：MIT License（Copyright (c) 2026 Oily / Gnoix）

对应源码：`Sources/LCSwitcherKit.m`、`Sources/LCSwitcherKit.tail.m`。类名保留 `LC*` 前缀，未改名。

## 更新与源管理模块 — LCAppUpdater

- 作品：LCAppUpdater — LiveContainer 宿主侧的源管理与应用更新插件
- 作者：LCAppUpdater contributors（<https://github.com/wdlaoshu/LCAppUpdater>）
- 许可：MIT License（Copyright (c) 2026 LCAppUpdater contributors）
- 本仓库采用的版本：1.5.20

对应源码：`Sources/Updater/`（23 个文件，类名保留 `LCUpdater*` / `LCS*` 前缀）。

合并时的改动：

- 构造函数增加旧插件冲突检测，命中时整体停用（与 1.7.9 的保护一致）
- 移除浮动入口与长按手势，入口改为网格页「管理与更新」按钮
- 自身更新（`LCUpdaterSelfUpdate`）整体停用，更新通道统一由 `LGUpdateChecker` 负责
- 源页网格默认关闭，保留开关

## 合并时的统一改动

- 身份：dylib 名 / Release 仓库 / Asset 前缀 / install name / 更新状态键 / 日志与数据目录改为 `LCStrengthen`；设置项键名保留 `LCGridLayout.*` 以便老用户升级不丢布局。
- 切换器模块：自动检查更新关闭，设置页「检查更新」转交网格模块的检查器；`install name`、Asset 名、暂存文件名改为 LCStrengthen；宿主多任务模式下不再安装旋转 / 窗口缩放钩子（避免与网格争夺 `viewWillAppear`）。
- 更新模块：自带更新器停用，避免两个更新通道互相覆盖；入口与手势收敛到网格页。
- 三个模块共用 `-DLCSTRENGTHEN_VERSION` 注入的版本号。

## 第三方组件

不引入任何第三方库源码，只链接系统框架：

```
Foundation  UIKit  QuartzCore  CoreGraphics  PhotosUI  LocalAuthentication
CoreHaptics  ImageIO  AVKit  AVFoundation  UniformTypeIdentifiers  libz
```
