// MenuSleepInject 1.0（最终版）
//
// 作用：在 CCRespring 的「快捷电源」菜单里，把「休眠」固定在第一行（走 Reverie 休眠链路）。
//
// 这一路踩过的坑，全部记在这里，后续维护别再重走：
//
// 1) 原 -populateActions 是「追加」语义，不清空：对已有条目的清单再调一次会叠成 13 条；
//    而且每个内容页实例它只会真正建一次那 6 条原生条目，之后再调只返回 0 条（日志实证）。
//    所以不能靠反复调它来恢复菜单。
//
// 2) 控制中心在收起/展开时会自己调 populate，并把 _menuItems 清成 0 条，之后不再补 ——
//    这就是"第二次展开是空菜单"的根因。
//
// 3) 空菜单时那颗转圈不是我们的，是控制中心给"还没有内容的内容页"的占位视图。
//
// 4) _visibleMenuItems 是控制中心算展开高度的依据。清空后它是 0，胶囊只剩头部高度
//    （约 77pt），行被压在可视区外，看起来就像"空的"。必须按真实条目数校正。
//
// 5) 旧行视图不能塞回 UIStackView：视图被移除时布局已打散，塞回去是空壳。正确做法是用
//    缓存条目重建行：title / handler 从条目对象取；图标先取条目里的 UIImage，取不到就
//    从缓存行视图的 UIImageView 取 —— glyph 为 nil 时框架走"无图标版式"，文字会居中。
//
// 6) 两条死路，别再试：
//    · 收起时把模块 _contentViewController 置 nil → 模块不再创建内容页，只剩占位胶囊
//    · 给模块换一份新的内容页实例 → 控制中心不认，新实例永远不 viewWillAppear
//
// 7) 本地 Linux 工具链编出的 arm64e dylib ABI 不兼容，装上必 SIGBUS（安全模式）。
//    出包必须走 GitHub Actions 的 macOS 工具链。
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

    const char *paths[2] = { "/var/mobile/Library/Preferences/menusleepinject.log",
                             "/tmp/menusleepinject.log" };
    for (int i = 0; i < 2; i++) {
        int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) { write(fd, line, (size_t)n); close(fd); }
    }
}

#pragma mark - 反射工具

static void enumerateIvars(id obj, void (^body)(Ivar iv, id val)) {
    Class cls = object_getClass(obj);
    while (cls && cls != [NSObject class]) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *tp = ivar_getTypeEncoding(ivs[i]);
            id val = nil;
            if (tp && tp[0] == '@') { val = object_getIvar(obj, ivs[i]); }
            body(ivs[i], val);
        }
        free(ivs);
        cls = class_getSuperclass(cls);
    }
}

static NSMutableArray *menuItems(id self) {
    __block NSMutableArray *found = nil;
    enumerateIvars(self, ^(Ivar iv, id val) {
        if (![val isKindOfClass:[NSMutableArray class]]) return;
        const char *nm = ivar_getName(iv);
        if (nm && strcmp(nm, "_menuItems") == 0) { found = val; }
    });
    return found;
}

static UIStackView *menuContainer(id self) {
    __block UIStackView *found = nil;
    enumerateIvars(self, ^(Ivar iv, id val) {
        if (![val isKindOfClass:[UIStackView class]]) return;
        const char *nm = ivar_getName(iv);
        if (nm && strcmp(nm, "_menuItemsContainer") == 0) { found = val; }
    });
    return found;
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

    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(object_getClass(it), &n);
    for (unsigned int i = 0; i < n; i++) {
        if (strcmp(ivar_getName(ivs[i]), "_title") == 0) {
            id v = object_getIvar(it, ivs[i]);
            free(ivs);
            return [v description];
        }
    }
    free(ivs);
    return nil;
}

static id sleepItemIn(id self) {
    for (id it in menuItems(self)) {
        if ([[itemTitle(it) description] isEqualToString:kSleepTitle]) return it;
    }
    return nil;
}

static id menuItemOfView(UIView *v) {
    if (!v) return nil;
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(object_getClass(v), &n);
    for (unsigned int i = 0; i < n; i++) {
        if (strcmp(ivar_getName(ivs[i]), "_menuItem") == 0) {
            id it = object_getIvar(v, ivs[i]);
            free(ivs);
            return it;
        }
    }
    free(ivs);
    return nil;
}

#pragma mark - 缓存（把第一次建好的完整清单存下来）

static NSArray *gCachedItems;   // 7 个条目对象，休眠在首位
static NSArray *gCachedViews;   // 与条目一一对应的行视图（取图标用）

static void cacheMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c) return;

    NSUInteger ic = items.count, vc = c.arrangedSubviews.count;
    if (ic < 7 || vc != ic) return;          // 只缓存完整的一套
    if (gCachedItems.count >= ic) return;    // 已有同等或更完整的缓存

    gCachedItems = [items copy];
    gCachedViews = [c.arrangedSubviews copy];
    MSILog("cache: items=%lu views=%lu", (unsigned long)ic, (unsigned long)vc);
}

#pragma mark - 首行对齐 / 分隔线 / 转圈 / 高度

// 只做换位，不新增不删除
static void alignSleep(id self) {
    NSMutableArray *items = menuItems(self);
    NSUInteger idx = NSNotFound;
    if (items) {
        for (NSUInteger j = 0; j < items.count; j++) {
            if ([[itemTitle(items[j]) description] isEqualToString:kSleepTitle]) { idx = j; break; }
        }
    }

    UIStackView *c = menuContainer(self);
    NSUInteger vidx = NSNotFound;
    if (c) {
        NSArray *sub = c.arrangedSubviews;
        for (NSUInteger j = 0; j < sub.count; j++) {
            if ([[itemTitle(menuItemOfView(sub[j])) description] isEqualToString:kSleepTitle]) { vidx = j; break; }
        }
    }
    if (idx == 0 && vidx == 0) return;

    if (idx != NSNotFound && idx != 0) {
        id o = items[idx];
        [items removeObjectAtIndex:idx];
        [items insertObject:o atIndex:0];
    }
    if (c && vidx != NSNotFound && vidx != 0) {
        UIView *v = c.arrangedSubviews[vidx];
        [c removeArrangedSubview:v];
        [c insertArrangedSubview:v atIndex:0];
    }
}

// 分隔线画在"下一条目的顶部"，所以每一行都要过一遍
static void revealSeparators(id self) {
    UIStackView *c = menuContainer(self);
    if (!c) return;
    for (UIView *v in c.arrangedSubviews) {
        for (UIView *sv in v.subviews) {
            if (sv.frame.size.height <= 1.0
                && ![sv isKindOfClass:[UILabel class]]
                && ![sv isKindOfClass:[UIImageView class]]
                && ![sv isKindOfClass:[UIActivityIndicatorView class]]) {
                sv.hidden = NO;
            }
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
    UIView *v = ((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view));
    if (!c || !v) return;

    CGFloat ch = c.frame.size.height;
    if (ch <= 1) return;

    CGFloat want = kHeaderHeight + ch;
    CGSize cur = ((CGSize(*)(id, SEL))objc_msgSend)(self, @selector(preferredContentSize));
    if (fabs(want - cur.height) < 0.5) return;

    ((void(*)(id, SEL, CGSize))objc_msgSend)(self, @selector(setPreferredContentSize:),
                                            CGSizeMake(cur.width, want));
    SEL upd = sel_registerName("setNeedsUpdateOfPreferredContentSize");
    if ([self respondsToSelector:upd]) { ((void(*)(id, SEL))objc_msgSend)(self, upd); }
    MSILog("%s: height %.1f -> %.1f", tag, cur.height, want);
}

#pragma mark - 条目

static void addSleepItem(id self) {
    UIImage *glyph = [UIImage systemImageNamed:@"moon.zzz.fill"];
    void (^handler)(void) = ^{
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR("lilliana.reverie.external"),
                                             NULL, NULL, TRUE);
    };
    ((void(*)(id, SEL, NSString *, UIImage *, void (^)(void)))objc_msgSend)(
        self, sel_registerName("addActionWithTitle:glyph:handler:"), kSleepTitle, glyph, handler);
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

#pragma mark - 重建（清单被控制中心清空时走这里）

// 从条目对象里取 title / handler（block）；图标优先取条目里的 UIImage
static void extractItemParts(id it, NSString **title, UIImage **glyph, id *handler) {
    *title = itemTitle(it);
    *glyph = nil;
    *handler = nil;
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
            if (tp[1] == '?') { if (!*handler) { *handler = v; } continue; }
            if (!*glyph && [v isKindOfClass:[UIImage class]]) { *glyph = v; }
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

// glyph 为 nil 时框架会走"无图标版式"（文字居中），所以图标必须补齐
static int rebuildRowsFromCache(id self) {
    int made = 0;
    NSUInteger idx = 0;
    for (id it in gCachedItems) {
        NSString *title = nil; UIImage *glyph = nil; id handler = nil;
        extractItemParts(it, &title, &glyph, &handler);
        if (!glyph && idx < gCachedViews.count) { glyph = glyphInView(gCachedViews[idx]); }
        idx++;
        if (!title || !handler) continue;

        ((void(*)(id, SEL, NSString *, UIImage *, id))objc_msgSend)(
            self, sel_registerName("addActionWithTitle:glyph:handler:"), title, glyph, handler);
        made++;
    }
    MSILog("rebuild: rows=%d", made);
    return made;
}

static BOOL restoreMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c || gCachedItems.count == 0) return NO;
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

#pragma mark - hook

static void hw_populate(id self, SEL _cmd) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || menuContainer(self) == nil) {
            if (orig_populate) { orig_populate(self, _cmd); }
            return;
        }

        if (items.count > 0) {
            // 原实现会再追加 6 条叠成 13 条 —— 不追加，只补休眠并保证首行
            ensureSleepFirst(self, "populate-nonempty");
            cacheMenu(self);
            return;
        }

        // 空清单：先用缓存整套重建（同一实例原实现只建一次，再调它只返回 0 条）
        if (restoreMenu(self)) { return; }

        // 真正的首次：先加休眠，再让原实现追加 6 条 → 7 条、休眠第一行
        addSleepItem(self);
        if (orig_populate) { orig_populate(self, _cmd); }
        ensureSleepFirst(self, "populate-empty");
        cacheMenu(self);

        MSILog("populate: items=%lu views=%lu sleep=%d",
               (unsigned long)items.count,
               (unsigned long)menuContainer(self).arrangedSubviews.count,
               sleepItemIn(self) != nil ? 1 : 0);
    } @catch (id e) {
        MSILog("populate: exception %s", [[e description] UTF8String] ?: "?");
    }
}

static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    @try {
        NSMutableArray *items = menuItems(self);
        MSILog("viewWillAppear: items=%lu", (unsigned long)items.count);

        if (items.count == 0 && menuReady(self)) {
            if (restoreMenu(self)) { return; }
            ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
            ensureSleepFirst(self, "viewWillAppear");
            cacheMenu(self);
        } else {
            ensureSleepFirst(self, "viewWillAppear");
            cacheMenu(self);
        }
    } @catch (id e) {
        MSILog("viewWillAppear: exception %s", [[e description] UTF8String] ?: "?");
    }
}

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    @try {
        NSMutableArray *items = menuItems(self);
        if (items.count == 0 && menuReady(self)) {
            if (!restoreMenu(self)) {
                ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
                ensureSleepFirst(self, "viewDidAppear");
            }
        } else {
            ensureSleepFirst(self, "viewDidAppear");
        }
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
    IMP inherited = method_getImplementation(m);
    if (origOut && *origOut == NULL) { *origOut = (void *)inherited; }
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
