# 架构与合并说明

## 一个 dylib，两个编译单元

> 切换器源码在仓库里存成 `LCSwitcherKit.m` + `LCSwitcherKit.tail.m` 两段：GitHub 网页上传单个文件有体积上限，321 KB 的源文件传不上去。`build.sh` 在编译前把它们原样 `cat` 成一个文件，拼接是无损的，等价于单文件。

```
Sources/LCGridKit.m      (~4.9k 行，LG*  前缀)  —— 网格
Sources/LCSwitcherKit.m  (~3.3k 行，LCSwitcher*/LC* 前缀) —— 切换器（上半）
Sources/LCSwitcherKit.tail.m  (~3.4k 行) —— 切换器（下半，build.sh 拼接后编译）
```

`scripts/build.sh` 一次 `clang` 就把两个 `.m` 编进 `LCStrengthen_v<版本>.dylib`。

没有把两份源码拼成一个文件，原因有三：

1. **前缀不重叠**：静态函数、类名、宏、typedef 的交集为空（已逐项比对），两个 TU 直接共存不会重名。
2. **改动面最小**：每个模块只有几处身份/协调性修改，原始逻辑一行没动，出问题时容易定位是哪个模块。
3. **编译期隔离**：一个模块的警告/错误不会牵连另一个；出问题能单独回退。

代价是两个模块各有一个 `__attribute__((constructor))`，都会在 dylib 加载时执行。两者互相独立（网格做宿主门禁与提前挂载，切换器做多任务钩子安装），顺序无依赖。

## 钩子归属

| 方法 | 网格 | 切换器 | 说明 |
| --- | --- | --- | --- |
| `UIViewController -viewWillAppear:` | ✅ 独占（exchange） | ❌ 宿主模式禁用 | 网格靠它提前挂载；切换器原本也换同一个 IMP，还原时会摘掉网格的钩子 |
| `UIViewController -shouldAutorotate` / `-supportedInterfaceOrientations` | — | 仅单开应用 | 宿主多任务模式不接管 |
| `UIApplication -supportedInterfaceOrientationsForWindow:` | — | 仅单开应用 | 同上 |
| `UIWindow -setFrame:` | — | 仅单开应用（缩放） | 宿主窗口尺寸归 LC 管 |
| `UIWindow -didAddSubview:` | — | 多任务模式 | 用于同帧隐藏原生侧边栏 |
| `LCAppInfo -displayName` / `-icon` | ✅ | — | 原生列表与网格的显示同步 |
| `SwiftUI.UIKitTabBarController` setter | ✅ | — | 标签切换时同帧恢复网格 |

合并时的关键修复就在第一行：切换器的 `LCInstallOrientationHooksIfNeeded` / `LCRefreshInterfaceOrientationsNow` / `LCInstallScaleHooksIfNeeded` 现在在 `gIsMultitaskHostMode` 为真时直接返回。旋转与缩放本来也只对「单开应用」有意义，而单开进程里网格模块的门禁 `LGHost()` 为假、根本不运行，所以两个模块在**任何进程里都不会同时操作 `viewWillAppear:`**。

## 进程门禁

| 进程 | 网格 | 切换器 |
| --- | --- | --- |
| LC 宿主主进程（多任务模式） | 运行 | 运行 |
| LC 宿主主进程（单任务模式） | 运行（网格仍可用） | 不挂微珠 |
| `.appex` 多任务子进程 | 不运行 | 不运行 |
| 单开沙盒应用进程 | 不运行（`LGHost()` 为假） | 只做旋转/缩放 |

## 更新链路

只有网格模块的 `LGUpdateChecker` 在跑：

```
GET /repos/wdlaoshu/LCStrengthen/releases/latest
  → 取 LCStrengthen*.dylib + sha256: digest
  → 下载 → SHA-256 比对 → Mach-O 校验（arm64 / MH_DYLIB / install name 含 LCStrengthen）
  → 写入 Tweaks/.lcstrengthen-update/
  → rename 成 LCStrengthen_v<新版本>.dylib，删除旧文件
  → 提示「打开 Tweaks 签名 → 完全退出重开」
```

切换器模块自带的更新器代码保留但不再自动调度；设置页「检查更新」通过 `NSClassFromString(@"LGUpdateChecker")` 转给上面这条链路。

## 身份与持久化

| 内容 | 取值 | 原因 |
| --- | --- | --- |
| dylib 名 | `LCStrengthen_v<版本>.dylib` | 版本可读，便于同时存在多份时排查 |
| install name | `@rpath/LCStrengthen_v<版本>.dylib` | `verify_macho.py` 校验 |
| 更新状态键 | `LCStrengthen.update.*` | 新身份，避免继承旧插件的检查时间 |
| 网格设置键 | `LCGridLayout.columns` 等 | **故意保留**：老用户升级不丢列数/空间/排序 |
| 数据目录 | `Application Support/LCStrengthen/` | 背景图与图标缓存；背景需重新选一次 |
| 日志 | `Library/Logs/LCStrengthen.log` | 上限 128 KB |
