# MenuSleepInject（CCRespring 休眠注入）

独立小包：给 CCRespring 的控制中心快捷电源菜单注入「休眠」首行条目，点击后走 Reverie 的休眠链路（Darwin 通知 `lilliana.reverie.external`）。

与 CCRespring 主包（`CCRespring.bundle` + `Reverie.dylib`）配合使用，主包原样不动。

## 结构

- 注入进程：`com.apple.springboard`
- 目标类：`CCRespringCCUIMenuModuleViewController`
- 挂钩：`viewWillAppear:` + `populateActions`（先原实现后注入）
- 纯 ObjC runtime，不链 CydiaSubstrate
- 产物：thin arm64e（CI 从 fat 切出后重签）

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
