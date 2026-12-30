# 电源菜单补丁

电源菜单补丁：给 CCRespring 快捷电源菜单注入「休眠」条目（thin arm64e / RootHide）

## 基本信息

- 包名：`com.sini.menusleepinject`
- 当前版本：`1.0.2`
- 架构：`iphoneos-arm64e`
- 依赖：`mobilesubstrate (>= 0.9.5000), firmware (>= 14.0)`
- 构建：GitHub Actions，Intel 免 brew（macos-15-intel）

## 功能

- 给 CCRespring 快捷电源菜单注入「休眠」条目。

## 详细说明

给 CCRespring 的「快捷电源」菜单注入「休眠」首行条目，并修掉「同一会话内第二次长按变空菜单」的问题。

## 行为

- 长按控制中心「快捷电源」→ 菜单第一行是「休眠」，下面依次是注销 / 重启 / 关机 / 安全模式 / 软重启设备 / 重启用户空间
- 反复长按、收起、再展开，每次都是完整的 7 条（休眠始终第一行）
- 「休眠」通过 Darwin 通知 `lilliana.reverie.external` 触发 Reverie 的休眠链路

## 实现要点（踩坑记录）

1. 原 `-populateActions` 是追加语义且每个内容页实例只真正建一次原生条目，不能靠反复调用恢复
2. 控制中心会清空 `_menuItems` 且不再补；本插件缓存首次完整清单，空时用 `addActionWithTitle:glyph:handler:` 重建
3. `_visibleMenuItems` 必须校正为真实条目数，否则展开区域只有头部高度（看起来是空的）
4. 重建行时图标不能为空，否则框架走无图标版式（文字居中）；图标优先取条目对象的 UIImage，取不到再从缓存行视图的 UIImageView 取
5. 出包必须用 macOS 工具链（GitHub Actions），Linux 本地编出的 arm64e 有 ABI 问题会安全模式

## 构建

推送到 main 触发 `.github/workflows/build.yml`，产物为 `packages/com.sini.menusleepinject_*_iphoneos-arm64e.deb`（RootHide 无前缀、单切片 arm64e）。
