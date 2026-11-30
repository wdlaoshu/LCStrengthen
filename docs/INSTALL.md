# 安装、升级与排错

## 环境要求

- LiveContainer **3.8.0 及以上**（3.8.0 / 3.8.2 / 3.8.11 / 3.9.x 均按同一套 API 适配）
- **iOS 16.0 及以上**，arm64
- 已导入 JIT-Less 证书（用于给 dylib 重签）

低于 3.8.0 时插件直接不启用，不会盖住界面。

## 安装

1. Releases 下载 `LCStrengthen_v<版本>.dylib`
2. LiveContainer → **Tweaks** → 全局根目录 → **Import Tweak** 导入
3. 点 Tweaks 页的**签名按钮**，用当前证书重签
4. **Settings** 拉到最底部，连点版本号 5 次 → **Developer Settings** → 打开 **Load Tweaks to LiveContainer Itself**
5. **完全划掉退出 LiveContainer**，重新打开

> 全局 Tweaks 只有 1 个条目时，上游 `TweakLoader` 会跳过加载；目录里至少保留两个条目。

## 从 LCGridLayout + LCSwitcher 迁移

1. 在 Tweaks 页面把 `LCGridLayout*.dylib` 和 `LCSwitcher*.dylib` **都删掉**
2. 导入 `LCStrengthen_v<版本>.dylib` 并签名
3. 完全退出重开

只删一个、或两个都留着，同一份代码会被加载多次，表现为界面重影、微珠重复、钩子互覆盖。

保留的内容：网格的列数、空间、排序、每应用自定义（键名未变）。
需要重做一次：自定义背景图（数据目录改成了 `LCStrengthen`，图标缓存会自动重建）。

## 打开设置

- **网格设置**：网格右上角的齿轮（原生列表模式下也有入口）
- **微珠设置**：抽屉底部「微珠」按钮，或 LC「设置 → 多任务」右上角「微珠设置」

## 更新

- 启动约 5 秒后自动检查；成功一次后 6 小时内不再自动查，失败则 15 分钟后重试
- 网格设置 →「检查更新」可手动检查；切换器设置页的按钮走同一条链路
- 「立即更新」会下载、校验 SHA-256、确认是 arm64 LCStrengthen 动态库，然后替换 Tweaks 里的文件并删除旧的
- 替换完**必须去 Tweaks 点签名**，再完全退出重开；未签名前新版本不会被加载
- 下载 / 哈希 / Mach-O / 写入任一步失败，旧版本保持不动
- 「跳过此版本」只影响自动提示

## 回退与删除

- 网格内点「恢复原生」，或「网格设置 → 恢复原生列表」
- 关掉 Developer Settings 里的宿主注入开关并重启，插件不再加载
- 把 dylib 改名成 `*.disabled`（上游 TweakLoader 会跳过）或直接在 Tweaks 页删除
- 可选清理：`Library/Logs/LCStrengthen.log`、`Library/Application Support/LCStrengthen/`

## 排错

| 现象 | 处理 |
| --- | --- |
| 完全没反应 | 确认已重签、已开 `Load Tweaks to LiveContainer Itself`、已完全退出重开 |
| 界面重影 / 微珠两个 | Tweaks 里还有旧的 `LCGridLayout` 或 `LCSwitcher`，删掉 |
| 网格不出现，只有原生列表 | 检查是否停在「恢复原生」状态；或看日志有没有 `Host gate passed` |
| 微珠不出现 | 只在多任务模式下挂载；确认 LC 处于多任务模式且「单任务快捷切换」开着 |
| 签名后仍不加载 | 全局 Tweaks 只有 1 个条目时 TweakLoader 会跳过，再放一个条目 |
| 想看清发生了什么 | 网格设置 →「导出调试日志」 |

日志里正常应有类似：

```
Host gate passed: LiveContainer 3.8.11 (>= 3.8.0); LCStrengthen_v1.0.0.dylib loaded; hooks viewWillAppear=1 viewDidLayoutSubviews=1
```
