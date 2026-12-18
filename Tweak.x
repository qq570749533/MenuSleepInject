// MenuSleepInject 1.0（最终整理版）
//
// 作用：在 CCRespring 的「快捷电源」菜单里，把「休眠」固定在第一行（走 Reverie 休眠链路）。
//
// ── 框架行为（全部经真机日志实证，别再试错）─────────────────────────────
// 1. 原 -populateActions 是「追加」语义，不清空：清单非空时再调会叠成 13 条。
// 2. 但它对同一个内容页实例只真正建一次那 6 条原生条目，之后调用只返回 0 条 ——
//    所以菜单被清空后不能靠再调它恢复，只能用缓存重建。
// 3. 控制中心在收起/展开时会把 _menuItems 清成 0 条且不再补 —— 这就是"第二次展开是空菜单"。
// 4. 空菜单时那颗转圈是控制中心给"还没有内容的内容页"的占位视图，不是我们的。
// 5. _visibleMenuItems 是展开高度的依据。清 0 后胶囊只剩头部高度（约 77pt），
//    行被压在可视区外，看起来就是"空的"。必须校正成真实条目数。
// 6. 旧行视图不能塞回 UIStackView：移除时布局已打散，塞回是空壳。正确做法是用缓存条目
//    重建行：title / handler 取条目对象；图标先取条目的 UIImage，取不到再从缓存行视图的
//    UIImageView 取 —— glyph 为 nil 时框架走"无图标版式"，文字会居中。
// 7. 两条死路：把模块 _contentViewController 置 nil（模块不再建内容页，只剩占位胶囊）；
//    给模块换新内容页实例（控制中心不认，新实例永远不 viewWillAppear）。
// 8. 本地 Linux 工具链编出的 arm64e dylib ABI 不兼容，装上必 SIGBUS。出包只能走 macOS CI。
//
// ── 本版优化（纯等价，不改行为）───────────────────────────────────────
// · 反射从"遍历全部 ivar"改为 class_getInstanceVariable 直取（自带父类查找）
// · 行数据（title / glyph / handler）在 cacheMenu 时一次性抽取成 C 数组，
//   每次展开重建只做 addAction，不再重复反射 7 个条目
// · 三处"空清单"分支的重复代码收敛到 ensureMenu()
//
// 诊断日志：/var/mobile/Library/Preferences/menusleepinject.log 与 /tmp/menusleepinject.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>
#include <stdio.h>
#include <string.h>
#include <math.h>

static NSString *const kSleepTitle = @"休眠";
static const CGFloat kHeaderHeight = 77.0;   // 菜单头部（标题区）固定高度
enum { kFullItemCount = 7 };                 // 休眠 + 原生 6 条（数组长度要用编译期常量）

static void (*orig_populate)(id, SEL);
static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void (*orig_viewDidDisappear)(id, SEL, BOOL);

#pragma mark - 诊断日志（纯 POSIX，加载路径不碰 Foundation 对象）

static void MSILog(const char *fmt, ...) {
    char body[512];
    va_list ap; va_start(ap, fmt);
    vsnprintf(body, sizeof(body), fmt, ap);
    va_end(ap);

    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    char line[600];
    int n = snprintf(line, sizeof(line), "[%02d:%02d:%02d] %s\n",
                     tmv.tm_hour, tmv.tm_min, tmv.tm_sec, body);
    if (n <= 0) return;

    static const char *paths[2] = { "/var/mobile/Library/Preferences/menusleepinject.log",
                                    "/tmp/menusleepinject.log" };
    for (int i = 0; i < 2; i++) {
        int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) { write(fd, line, (size_t)n); close(fd); }
    }
}

#pragma mark - 反射工具（class_getInstanceVariable 自身会向父类查找）

static id ivarObject(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    return iv ? object_getIvar(obj, iv) : nil;
}

static NSMutableArray *menuItems(id self) {
    id v = ivarObject(self, "_menuItems");
    return [v isKindOfClass:[NSMutableArray class]] ? v : nil;
}

static UIStackView *menuContainer(id self) {
    id v = ivarObject(self, "_menuItemsContainer");
    return [v isKindOfClass:[UIStackView class]] ? v : nil;
}

// 清单和容器都在位，才能安全加条目（addAction 会建行视图）
static BOOL menuReady(id self) {
    return (menuItems(self) != nil && menuContainer(self) != nil);
}

static NSString *itemTitle(id it) {
    if (!it) return nil;
    @try {
        if ([it respondsToSelector:@selector(title)]) {
            id v = ((id(*)(id, SEL))objc_msgSend)(it, @selector(title));
            if (v) return [v description];
        }
    } @catch (id e) {}
    return [ivarObject(it, "_title") description];
}

static BOOL isSleepEntry(id item) {
    return [[itemTitle(item) description] isEqualToString:kSleepTitle];
}

static id sleepItemIn(id self) {
    for (id it in menuItems(self)) {
        if (isSleepEntry(it)) return it;
    }
    return nil;
}

static id menuItemOfView(UIView *v) {
    return ivarObject(v, "_menuItem");
}

#pragma mark - 行数据缓存（首次建好完整一套后抽取一次，之后重建不再反射）

typedef struct {
    NSString *title;
    UIImage *glyph;
    id handler;
} MSIRow;

static MSIRow gRows[kFullItemCount + 1];
static int gRowCount;
static NSArray *gCachedViews;   // 与行一一对应的行视图，只在图标缺失时用来兜底取图

// 条目的 handler 是 block（type 编码 "@?"），图标是 UIImage；两者都藏在无名 ivar 里，
// 只有这一步需要枚举，抽完存进 gRows，后续重建直接用。
static void extractItemParts(id it, MSIRow *row) {
    row->title = itemTitle(it);
    if (!it) return;

    Class cls = object_getClass(it);
    while (cls && cls != [NSObject class]) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *tp = ivar_getTypeEncoding(ivs[i]);
            if (!tp || tp[0] != '@') continue;
            id v = object_getIvar(it, ivs[i]);
            if (!v) continue;
            if (tp[1] == '?') { if (!row->handler) { row->handler = v; } continue; }
            if (!row->glyph && [v isKindOfClass:[UIImage class]]) { row->glyph = v; }
        }
        free(ivs);
        cls = class_getSuperclass(cls);
    }
}

static UIImage *glyphInView(UIView *v) {
    if (!v) return nil;
    for (UIView *sv in v.subviews) {
        if ([sv isKindOfClass:[UIImageView class]]) {
            UIImage *img = ((UIImageView *)sv).image;
            if (img) return img;
        }
        UIImage *deep = glyphInView(sv);
        if (deep) return deep;
    }
    return nil;
}

static void cacheMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c) return;

    NSUInteger ic = items.count, vc = c.arrangedSubviews.count;
    if (ic < (NSUInteger)kFullItemCount || vc != ic) return;   // 只缓存完整的一套
    if (gRowCount >= (int)ic) return;                          // 已有同等或更完整的缓存

    gRowCount = 0;
    NSUInteger idx = 0;
    for (id it in items) {
        MSIRow row = { nil, nil, nil };
        extractItemParts(it, &row);
        if (!row.glyph && idx < c.arrangedSubviews.count) {
            row.glyph = glyphInView(c.arrangedSubviews[idx]);
        }
        idx++;
        if (row.title && row.handler) { gRows[gRowCount++] = row; }
    }
    gCachedViews = [c.arrangedSubviews copy];
    MSILog("cache: items=%lu views=%lu rows=%d", (unsigned long)ic, (unsigned long)vc, gRowCount);
}

#pragma mark - 首行对齐 / 分隔线 / 转圈 / 高度

// 只做换位，不新增不删除（清单与容器都换，保证两者顺序一致）
static void alignSleep(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);

    if (items.count > 1 && !isSleepEntry(items.firstObject)) {
        for (NSUInteger j = 1; j < items.count; j++) {
            if (!isSleepEntry(items[j])) continue;
            id o = items[j];
            [items removeObjectAtIndex:j];
            [items insertObject:o atIndex:0];
            break;
        }
    }

    if (c.arrangedSubviews.count > 1
        && !isSleepEntry(menuItemOfView(c.arrangedSubviews.firstObject))) {
        for (NSUInteger j = 1; j < c.arrangedSubviews.count; j++) {
            if (!isSleepEntry(menuItemOfView(c.arrangedSubviews[j]))) continue;
            UIView *v = c.arrangedSubviews[j];
            [c removeArrangedSubview:v];
            [c insertArrangedSubview:v atIndex:0];
            break;
        }
    }
}

// 分隔线画在"下一条目的顶部"，所以每一行都要过一遍
static void revealSeparators(id self) {
    UIStackView *c = menuContainer(self);
    if (!c) return;
    for (UIView *v in c.arrangedSubviews) {
        for (UIView *sv in v.subviews) {
            if (sv.frame.size.height > 1.0) continue;
            if ([sv isKindOfClass:[UILabel class]]) continue;
            if ([sv isKindOfClass:[UIImageView class]]) continue;
            if ([sv isKindOfClass:[UIActivityIndicatorView class]]) continue;
            sv.hidden = NO;
        }
    }
}

static void hideSpinnerIn(UIView *view, int *hidden) {
    if (!view) return;
    for (UIView *v in view.subviews) {
        if ([v isKindOfClass:[UIActivityIndicatorView class]]) {
            UIActivityIndicatorView *sp = (UIActivityIndicatorView *)v;
            [sp stopAnimating];
            sp.hidden = YES;
            (*hidden)++;
            continue;
        }
        hideSpinnerIn(v, hidden);
    }
}

static void hideSpinner(id self) {
    int n = 0;
    hideSpinnerIn(((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view)), &n);
    if (n) MSILog("spinner hidden x%d", n);
}

// _visibleMenuItems 决定控制中心按几行算展开高度；为 0 时胶囊只剩头部高度
static void syncVisibleMenuItems(id self, const char *tag) {
    NSMutableArray *items = menuItems(self);
    if (!items) return;

    Ivar iv = class_getInstanceVariable(object_getClass(self), "_visibleMenuItems");
    if (!iv) return;

    double *p = (double *)((char *)(__bridge void *)self + ivar_getOffset(iv));
    if (!p) return;

    double cur = *p, want = (double)items.count;
    if (fabs(cur - want) < 0.01) return;
    *p = want;
    MSILog("%s: visibleMenuItems %.0f -> %.0f", tag, cur, want);
}

static void updateContentHeight(id self, const char *tag) {
    UIStackView *c = menuContainer(self);
    if (!c || c.frame.size.height <= 1) return;

    CGFloat want = kHeaderHeight + c.frame.size.height;
    CGSize cur = ((CGSize(*)(id, SEL))objc_msgSend)(self, @selector(preferredContentSize));
    if (fabs(want - cur.height) < 0.5) return;

    ((void(*)(id, SEL, CGSize))objc_msgSend)(self, @selector(setPreferredContentSize:),
                                            CGSizeMake(cur.width, want));
    SEL upd = sel_registerName("setNeedsUpdateOfPreferredContentSize");
    if ([self respondsToSelector:upd]) { ((void(*)(id, SEL))objc_msgSend)(self, upd); }
    MSILog("%s: height %.1f -> %.1f", tag, cur.height, want);
}

#pragma mark - 加条目

static void addAction(id self, NSString *title, UIImage *glyph, id handler) {
    ((void(*)(id, SEL, NSString *, UIImage *, id))objc_msgSend)(
        self, sel_registerName("addActionWithTitle:glyph:handler:"), title, glyph, handler);
}

static void addSleepItem(id self) {
    addAction(self, kSleepTitle, [UIImage systemImageNamed:@"moon.zzz.fill"], ^{
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR("lilliana.reverie.external"),
                                             NULL, NULL, TRUE);
    });
}

// 补「休眠」并保证在第一行（不产生重复条目）
static void ensureSleepFirst(id self, const char *tag) {
    if (!menuReady(self)) { MSILog("%s: menu not ready, skip", tag); return; }
    if (sleepItemIn(self) == nil) { addSleepItem(self); }
    syncVisibleMenuItems(self, tag);
    [UIView performWithoutAnimation:^{
        alignSleep(self);
        revealSeparators(self);
    }];
    hideSpinner(self);
}

#pragma mark - 从缓存重建（清单被控制中心清空时走这里）

static int rebuildRowsFromCache(id self) {
    int made = 0;
    for (int i = 0; i < gRowCount; i++) {
        MSIRow row = gRows[i];
        UIImage *glyph = row.glyph;
        if (!glyph && i < (int)gCachedViews.count) {
            glyph = glyphInView(gCachedViews[i]);   // glyph 为 nil 会走无图标版式（文字居中）
        }
        addAction(self, row.title, glyph, row.handler);
        made++;
    }
    MSILog("rebuild: rows=%d", made);
    return made;
}

static BOOL restoreMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c || gRowCount == 0) return NO;
    if (items.count > 0 || c.arrangedSubviews.count > 0) return NO;   // 只在真正空的时候还原
    if (rebuildRowsFromCache(self) <= 0) return NO;

    syncVisibleMenuItems(self, "restore");
    [UIView performWithoutAnimation:^{
        alignSleep(self);
        revealSeparators(self);
        updateContentHeight(self, "restore");
    }];
    [c setNeedsLayout];
    hideSpinner(self);
    MSILog("restore: items=%lu views=%lu",
           (unsigned long)items.count, (unsigned long)c.arrangedSubviews.count);
    return YES;
}

// 三个时机共用的处理：非空只补休眠，空清单先缓存重建，最后交回"首次建条"的路径。
// 注意：只有在 populate 自身这一层才加休眠 —— 另两个时机若先加休眠再转发 populateActions，
// 转发进来时清单已非空，populate 的防重复逻辑会拒绝追加，原生 6 条就建不出来。
static void ensureMenu(id self, const char *tag, BOOL inPopulate, void (*orig)(id, SEL), SEL _cmd) {
    NSMutableArray *items = menuItems(self);
    if (!items || menuContainer(self) == nil) {
        if (orig) { orig(self, _cmd); }
        return;
    }

    if (items.count > 0) {
        ensureSleepFirst(self, tag);   // 原实现会再追加 6 条叠成 13 条 —— 绝不追加
        cacheMenu(self);
        return;
    }

    // 空清单：先用缓存整套重建（同一实例原实现只建一次，再调只返回 0 条）
    if (restoreMenu(self)) { return; }

    // 真正的首次
    if (inPopulate) {
        addSleepItem(self);          // 先加休眠，再让原实现追加 6 条 → 7 条、休眠第一行
        if (orig) { orig(self, _cmd); }
        ensureSleepFirst(self, tag);
        cacheMenu(self);
    } else {
        // 原样转发给 populate（休眠由它加），自己不要再加，否则会把首次建条挡掉
        ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
    }
}

#pragma mark - hook

static void hw_populate(id self, SEL _cmd) {
    @try {
        ensureMenu(self, "populate", YES, orig_populate, _cmd);
        MSILog("populate: items=%lu views=%lu sleep=%d",
               (unsigned long)menuItems(self).count,
               (unsigned long)menuContainer(self).arrangedSubviews.count,
               sleepItemIn(self) != nil ? 1 : 0);
    } @catch (id e) {
        MSILog("populate: exception %s", [[e description] UTF8String] ?: "?");
    }
}

static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    @try {
        MSILog("viewWillAppear: items=%lu", (unsigned long)menuItems(self).count);
        ensureMenu(self, "viewWillAppear", NO, NULL, _cmd);
    } @catch (id e) {
        MSILog("viewWillAppear: exception %s", [[e description] UTF8String] ?: "?");
    }
}

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    @try {
        ensureMenu(self, "viewDidAppear", NO, NULL, _cmd);
        cacheMenu(self);
    } @catch (id e) {
        MSILog("viewDidAppear: exception %s", [[e description] UTF8String] ?: "?");
    }
}

static void hw_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidDisappear) { orig_viewDidDisappear(self, _cmd, animated); }
    @try {
        if (menuItems(self).count > 0) { cacheMenu(self); }   // 收起前把这套存下来
    } @catch (id e) {}
}

#pragma mark - 安装 hook

static BOOL classImplementsSelector(Class cls, SEL sel) {
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    BOOL found = NO;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(ms[i]) == sel) { found = YES; break; }
    }
    free(ms);
    return found;
}

static void swizzleOwn(Class cls, SEL sel, IMP newImp, void **origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { MSILog("hook missing %s", sel_getName(sel)); return; }
    if (origOut && *origOut == NULL) { *origOut = (void *)method_getImplementation(m); }
    if (classImplementsSelector(cls, sel)) {
        method_setImplementation(m, newImp);
    } else {
        class_addMethod(cls, sel, newImp, method_getTypeEncoding(m));
    }
}

static void swizzleWhenReady(void) {
    @try {
        static int retries = 0;
        Class cls = objc_getClass("CCRespringCCUIMenuModuleViewController");
        if (!cls) {
            if (++retries > 40) { MSILog("class not found, give up"); return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
            return;
        }
        MSILog("=== MenuSleepInject 1.0 loaded ===");
        swizzleOwn(cls, sel_registerName("populateActions"), (IMP)hw_populate, (void **)&orig_populate);
        swizzleOwn(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear, (void **)&orig_viewWillAppear);
        swizzleOwn(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear, (void **)&orig_viewDidAppear);
        swizzleOwn(cls, @selector(viewDidDisappear:), (IMP)hw_viewDidDisappear, (void **)&orig_viewDidDisappear);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
