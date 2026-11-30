# NOTICE

LCStrengthen 是下面两个项目的合并衍生作品。合并后的整体按 **AGPL-3.0** 分发。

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
- 本仓库采用的版本：1.4.11

对应源码：`Sources/LCSwitcherKit.m`、`Sources/LCSwitcher.h`。类名与函数名保留 `LCSwitcher*` / `LC*` 前缀。

MIT 与 AGPL-3.0 兼容：MIT 代码可以并入 AGPL 作品，并入后整体按 AGPL-3.0 分发，MIT 的原作者署名与许可声明在本文件与源码注释中保留。

## 本次合并的改动（AGPL-3.0 第 5(a) 条要求的修改标注）

日期：2026-11-30，版本 1.0.0。

- 两个模块作为独立编译单元编进同一个 `LCStrengthen.dylib`，未合并源文件、未改前缀。
- 网格模块：dylib 名 / Release 仓库 / Asset 前缀 / install name / 更新状态键 / 日志与数据目录改为 `LCStrengthen`；设置项键名保留 `LCGridLayout.*` 以便老用户升级不丢布局。
- 切换器模块：自动检查更新关闭，设置页「检查更新」转交网格模块的检查器；`install name`、Asset 名、暂存文件名改为 LCStrengthen；宿主多任务模式下不再安装旋转 / 窗口缩放钩子（避免与网格争夺 `viewWillAppear`）。
- 两模块共用 `-DLCSTRENGTHEN_VERSION` 注入的版本号。

## 第三方组件

不引入任何第三方库，只链接系统框架：

```
Foundation  UIKit  QuartzCore  CoreGraphics  PhotosUI  LocalAuthentication
CoreHaptics  ImageIO  AVKit  AVFoundation
```
