# MenuSleepInject（CCRespring 休眠注入）

独立小包：给 CCRespring 的控制中心快捷电源菜单注入「休眠」首行条目，点击后走 Reverie 的休眠链路（Darwin 通知 `lilliana.reverie.external`）。

与 CCRespring 主包（`CCRespring.bundle` + `Reverie.dylib`）配合使用，主包原样不动。

## 结构

- 注入进程：`com.apple.springboard`
- 目标类：`CCRespringCCUIMenuModuleViewController`
- 挂钩：`viewWillAppear:`、`viewDidAppear:`、`populateActions`（先原实现，再在「已上屏」后注入）
- 纯 ObjC runtime，不链 CydiaSubstrate
- 产物：thin arm64e（CI 从 fat 切出后重签）

## v1.1.0 修复

长按后偶发停在带转圈的「快捷电源」小胶囊（菜单空内容态）。原因是在 `populateActions`/`viewWillAppear` 阶段（展开动画进行中）就往 `_menuItems`、`_menuItemsContainer` 里插/挪条目，导致内容尺寸与视图层不一致，框架停在加载态。

- 所有写入推迟到 `viewDidAppear`（展开结束、首帧上屏）之后，并在 `performWithoutAnimation` + `CATransaction` 关隐式动画中执行
- 已上屏但 `_menuItems` 仍为空时自愈：隔 0.7s 重放 `populateActions`，最多两次（空数组重放不会重复条目）
- swizzle 只改本类自有方法；`viewDidAppear:` 等继承方法用 `class_addMethod` 在本类新增，不改父类 IMP

## 编译

本地：

```sh
make package FINALPACKAGE=1
```

CI：推送到 `main` 或手动触发，macOS runner 编译 → `lipo -thin arm64e` → `ldid -S` → 按 RootHide 规范打包 `iphoneos-arm64e` deb → 解包复验 → 上传 artifact。

## 依赖

- `mobilesubstrate`
- `com.sini.ccrespring`（主包，提供菜单与 Reverie）
- `rootless-compat (>= 0.9)`（RootHide / Dopamine2）
