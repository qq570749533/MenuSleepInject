// MenuSleepInject 1.10.1
//
// 1.9.0 装上直接安全模式 —— 崩点几乎可以肯定是"在 populate 里把 _menuItemsContainer
// 的既有行全部 removeArrangedSubview + removeFromSuperview"，在系统正跑动画/布局时
// 动它的视图树，UIKit 直接抛异常打死 SpringBoard。1.9.1 彻底不做任何视图删除。
//
// 修法（最小改动，只动"清单"不动"视图树"）：
//   1) populate 进来时清单是空的 → 先加"休眠"，再调原 populateActions 追加 6 条，
//      结果 7 条、休眠第一行。这就是 1.8.0 里唯一稳定成功的路径，保持不动。
//   2) populate 进来时清单非空 → 原实现是"再追加 6 条"，会叠成 13 条（日志实证）。
//      现在直接不追加、不重建，只把"休眠"补进去（若缺）并排到首行，清单原样保留。
//   3) 容器还没建好 / 视图还没加载时一律不动手，只调原实现，等 viewWillAppear 再补。
//   4) 所有 hook 体整段 @try/@catch，异常只写日志，绝不把异常抛回控制中心。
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

static NSString *const kSleepTitle = @"休眠";

static void updateContentHeight(id self, const char *tag);
static void syncVisibleMenuItems(id self, const char *tag);
static int rebuildRowsFromCache(id self);

static void (*orig_populate)(id, SEL);
static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void (*orig_viewDidDisappear)(id, SEL, BOOL);

#pragma mark - 诊断日志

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

static void enumerateIvars(id self, void(^body)(Ivar iv, id val)) {
    Class cls = object_getClass(self);
    while (cls) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *tp = ivar_getTypeEncoding(ivs[i]);
            id val = nil;
            if (tp && tp[0] == '@') { val = object_getIvar(self, ivs[i]); }
            body(ivs[i], val);
        }
        free(ivs);
        cls = class_getSuperclass(cls);
        if (!cls || cls == [NSObject class]) break;
    }
}

static NSMutableArray *menuItems(id self) {
    __block NSMutableArray *named = nil;
    enumerateIvars(self, ^(Ivar iv, id val) {
        if (![val isKindOfClass:[NSMutableArray class]]) return;
        const char *nm = ivar_getName(iv);
        if (nm && strcmp(nm, "_menuItems") == 0) { named = val; }
    });
    return named;
}

static UIStackView *menuContainer(id self) {
    __block UIStackView *c = nil;
    enumerateIvars(self, ^(Ivar iv, id val) {
        if (![val isKindOfClass:[UIStackView class]]) return;
        const char *nm = ivar_getName(iv);
        if (nm && strcmp(nm, "_menuItemsContainer") == 0) { c = val; }
    });
    return c;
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
            if (v) return [v description];
        }
    }
    free(ivs);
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

static id sleepItemIn(id self) {
    for (id it in menuItems(self)) {
        if ([[itemTitle(it) description] isEqualToString:kSleepTitle]) return it;
    }
    return nil;
}

#pragma mark - 首行对齐 / 分隔线 / 转圈

// 只做"移到首位"的换位，不新增不删除。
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

// 每一行都过一遍：细横线（高度<=1pt）取消隐藏。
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

#pragma mark - 条目

static void addSleepItem(id self) {
    UIImage *glyph = [UIImage systemImageNamed:@"moon.zzz.fill"];
    void (^handler)(void) = ^{
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR("lilliana.reverie.external"),
                                             NULL, NULL, TRUE);
    };
    ((void(*)(id, SEL, NSString *, UIImage *, void(^)(void)))objc_msgSend)(
        self, sel_registerName("addActionWithTitle:glyph:handler:"), kSleepTitle, glyph, handler);
}

// 容器在位才能安全加条目（addAction 会建行视图）
static BOOL canTouchMenu(id self) {
    return (menuItems(self) != nil && menuContainer(self) != nil);
}

// 1.9.3 关键：原 populateActions 每个实例只真正建一次清单（1.9.2 日志实证：
// 首次 7 条之后，再调它只会得到 0 条原生条目），所以第一次成功时把
// 「7 个条目对象 + 7 个行视图」整份缓存下来，之后清单被清空就直接把这些
// 原对象放回去，不再依赖 populateActions 再跑一遍。
static NSMutableArray *gCachedItems;
static NSMutableArray *gCachedViews;

static void cacheMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c) return;
    NSUInteger iv = items.count, vv = c.arrangedSubviews.count;
    if (iv < 7 || vv != iv) return;
    if (gCachedItems.count >= iv) return;
    gCachedItems = [items copy];
    gCachedViews = [c.arrangedSubviews copy];
    MSILog("cache: items=%lu views=%lu", (unsigned long)iv, (unsigned long)vv);
}

static BOOL restoreMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c || gCachedItems.count == 0) return NO;
    if (items.count > 0 || c.arrangedSubviews.count > 0) return NO;

    // 优先用框架自己的 addAction: 重建行视图（新视图、原生布局）；
    // 直接塞回旧视图会出现"胶囊高度对了但行是空白的"。
    SEL addSel = sel_registerName("addAction:");
    BOOL viaAdd = [self respondsToSelector:addSel];
    if (viaAdd) {
        for (id it in gCachedItems) {
            ((void(*)(id, SEL, id))objc_msgSend)(self, addSel, it);
        }
        MSILog("restore: via addAction: items=%lu views=%lu",
               (unsigned long)items.count, (unsigned long)c.arrangedSubviews.count);
    } else if (rebuildRowsFromCache(self) > 0) {
        MSILog("restore: via rebuild items=%lu views=%lu",
               (unsigned long)items.count, (unsigned long)c.arrangedSubviews.count);
    } else {
        [items addObjectsFromArray:gCachedItems];
        for (UIView *v in gCachedViews) {
            if (v.superview != c) { [c addArrangedSubview:v]; }
        }
        MSILog("restore: via stale views items=%lu views=%lu",
               (unsigned long)items.count, (unsigned long)c.arrangedSubviews.count);
    }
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


#pragma mark - 探针：把模块与内容页的真实状态打出来

static void dumpMethods(Class cls) {
    const char *cn = class_getName(cls);
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    NSMutableString *buf = [NSMutableString string];
    for (unsigned int i = 0; i < n && i < 80; i++) {
        [buf appendFormat:@" %s", sel_getName(method_getName(ms[i]))];
    }
    free(ms);
    MSILog("methods %s (%u):%s", cn, n, [buf UTF8String]);
}

static void dumpObject(id obj, const char *label) {
    if (!obj) { MSILog("%s: nil", label); return; }
    const char *cn = class_getName(object_getClass(obj));
    MSILog("%s: %s (%p)", label, cn, obj);
    Class cls = object_getClass(obj);
    while (cls && cls != [NSObject class]) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *tn = ivar_getName(ivs[i]);
            const char *tp = ivar_getTypeEncoding(ivs[i]);
            if (tp && tp[0] == '@') {
                id v = object_getIvar(obj, ivs[i]);
                MSILog("   ivar %s = %s (%p)", tn, v ? class_getName(object_getClass(v)) : "nil", v);
            } else if (tn && tp) {
                ptrdiff_t off = ivar_getOffset(ivs[i]);
                char *base = (char *)(__bridge void *)obj;
                if (tp[0] == 'B' || tp[0] == 'c') {
                    MSILog("   ivar %s = %d", tn, (int)(*(char *)(base + off)));
                } else if (tp[0] == 'd') {
                    MSILog("   ivar %s = %.2f", tn, *(double *)(base + off));
                } else if (tp[0] == 'q' || tp[0] == 'Q') {
                    MSILog("   ivar %s = %lld", tn, *(long long *)(base + off));
                }
            }
        }
        free(ivs);
        cls = class_getSuperclass(cls);
    }
}

#pragma mark - 内容页替换（每份实例都像第一次那样重新加载）

static id gFreshKeepAlive;

static id ivarValue(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return nil;
    return object_getIvar(obj, iv);
}

static BOOL setIvarValue(id obj, const char *name, id val) {
    if (!obj) return NO;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return NO;
    object_setIvar(obj, iv, val);
    return YES;
}

// 收起时给模块换一份全新的内容页实例（不是置空：1.7.0 证实置空不会重建）。
// 新实例从未 populate 过，展开时必然重走"第一次"那条路径，原生 6 条 + 休眠都在。
static void replaceContentVC(id self) {
    @try {
        Class cls = object_getClass(self);
        id module = ivarValue(self, "_module");
        if (!module) { MSILog("replace: no _module"); return; }

        id fresh = [[cls alloc] init];
        if (!fresh) { MSILog("replace: alloc failed"); return; }
        setIvarValue(fresh, "_module", module);

        BOOL ok = NO;
        SEL setter = sel_registerName("setContentViewController:");
        if ([module respondsToSelector:setter]) {
            ((void(*)(id, SEL, id))objc_msgSend)(module, setter, fresh);
            ok = YES;
        } else {
            @try { [module setValue:fresh forKey:@"contentViewController"]; ok = YES; }
            @catch (id e) { ok = NO; }
        }
        if (!ok) { ok = setIvarValue(module, "_contentViewController", fresh); }
        if (!ok) { MSILog("replace: cannot set contentViewController"); return; }

        gFreshKeepAlive = fresh;
        MSILog("replace: fresh %p for module %p", fresh, module);
    } @catch (id e) {
        MSILog("replace: exception %s", [[e description] UTF8String] ?: "?");
    }
}

// 1.9.5 探针结论：内容页的视图一直在窗口里（window 非 0）、7 条 7 行也都在，
// 但内容页 view 的高度只有头部那么高（vh=77），行都被压在可视区外 —— 所以
// 看起来就是"空的 + 转圈"。真正缺的是"按内容把高度报上去"。
// 1.9.7 探针结论：第二次展开时 _visibleMenuItems = 0（应为 7），
// 控制中心就是按这个数算展开高度的 —— 它是 0，胶囊就只剩头部那么高，
// 行全被压在可视区外，看起来"空的 + 转圈"。这里把它校正成真实条目数。
static void syncVisibleMenuItems(id self, const char *tag) {
    NSMutableArray *items = menuItems(self);
    if (!items) return;
    Ivar iv = class_getInstanceVariable(object_getClass(self), "_visibleMenuItems");
    if (!iv) { MSILog("%s: no _visibleMenuItems", tag); return; }
    double *p = (double *)((char *)(__bridge void *)self + ivar_getOffset(iv));
    if (!p) return;
    double cur = *p;
    double want = (double)items.count;
    if (fabs(cur - want) < 0.01) return;
    *p = want;
    MSILog("%s: visibleMenuItems %.0f -> %.0f", tag, cur, want);
}

static void updateContentHeight(id self, const char *tag) {
    UIStackView *c = menuContainer(self);
    UIView *v = ((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view));
    if (!c || !v) return;

    [v setNeedsLayout];
    [v layoutIfNeeded];

    CGFloat top = 77.0;            // 菜单头部（标题区）固定高度，避免首次展开时容器还没布局导致 top=0
    CGFloat ch = c.frame.size.height;
    if (ch <= 1) return;

    CGFloat want = top + ch;
    CGSize cur = ((CGSize(*)(id, SEL))objc_msgSend)(self, @selector(preferredContentSize));
    if (fabs(want - cur.height) < 0.5) return;

    CGSize nps = CGSizeMake(cur.width, want);
    ((void(*)(id, SEL, CGSize))objc_msgSend)(self, @selector(setPreferredContentSize:), nps);
    SEL upd = sel_registerName("setNeedsUpdateOfPreferredContentSize");
    if ([self respondsToSelector:upd]) { ((void(*)(id, SEL))objc_msgSend)(self, upd); }
    MSILog("%s: height %.1f -> %.1f (top=%.1f stack=%.1f)", tag, cur.height, want, top, ch);
}

#pragma mark - 呈现链探针

static void (*orig_present)(id, SEL, UIViewController *, BOOL, void (^)(void));

static void hw_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    @try {
        id p = ((id(*)(id, SEL))objc_msgSend)(self, @selector(presentedViewController));
        MSILog("present: self=%s(%p) target=%s presented=%s(%p)",
               class_getName(object_getClass(self)), self,
               vc ? class_getName(object_getClass(vc)) : "nil",
               p ? class_getName(object_getClass(p)) : "nil", p);
        if (p && p != vc) {
            MSILog("present: stale presented VC -> dismiss then present");
            ((void(*)(id, SEL, BOOL, void (^)(void)))objc_msgSend)(
                self, @selector(dismissViewControllerAnimated:completion:), NO, ^{
                    if (orig_present) { orig_present(self, _cmd, vc, animated, completion); }
                });
            return;
        }
    } @catch (id e) {
        MSILog("present: exception %s", [[e description] UTF8String] ?: "?");
    }
    if (orig_present) { orig_present(self, _cmd, vc, animated, completion); }
}


// 从条目对象里把 title / glyph(UIImage) / handler(block) 抠出来，
// 再用框架的 addActionWithTitle:glyph:handler: 重新建行 —— 这样得到的是
// 全新、布局正确的行视图，而不是把被打散的旧视图塞回去。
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
            if (!tp) continue;
            if (tp[0] == '@') {
                id v = object_getIvar(it, ivs[i]);
                if (!v) continue;
                if (tp[1] == '?') { if (!*handler) { *handler = v; } continue; }
                if (!*glyph && [v isKindOfClass:[UIImage class]]) { *glyph = v; }
            }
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

static int rebuildRowsFromCache(id self) {
    int made = 0;
    NSUInteger idx = 0;
    for (id it in gCachedItems) {
        NSString *title = nil; UIImage *glyph = nil; id handler = nil;
        extractItemParts(it, &title, &glyph, &handler);
        if (!glyph && idx < gCachedViews.count) {
            // 条目里抠不到图标时，直接从缓存的行视图里把 UIImageView 的图取出来
            glyph = glyphInView(gCachedViews[idx]);
        }
        idx++;
        if (!title) continue;
        if (!handler) {
            MSILog("rebuild: no handler for %s, skip", [title UTF8String]);
            continue;
        }
        ((void(*)(id, SEL, NSString *, UIImage *, id))objc_msgSend)(
            self, sel_registerName("addActionWithTitle:glyph:handler:"), title, glyph, handler);
        made++;
    }
    MSILog("rebuild: rows=%d", made);
    return made;
}

static void ensureSleepFirst(id self, const char *tag) {
    if (!canTouchMenu(self)) { MSILog("%s: menu not ready, skip", tag); return; }
    if (sleepItemIn(self) == nil) { addSleepItem(self); }
    syncVisibleMenuItems(self, tag);
    [UIView performWithoutAnimation:^{
        alignSleep(self);
        revealSeparators(self);
    }];
    hideSpinner(self);
}

#pragma mark - hook

// 空清单：先加休眠，再让原实现追加 6 条 → 7 条、休眠首行。
// 非空清单：原实现会再追加 6 条叠成 13 条 —— 直接不追加，只补缺的休眠并排首行。
static void hw_populate(id self, SEL _cmd) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || menuContainer(self) == nil) {
            MSILog("populate: menu not ready -> orig only");
            if (orig_populate) { orig_populate(self, _cmd); }
            return;
        }

        if (items.count > 0) {
            MSILog("populate: non-empty(%lu) -> no append", (unsigned long)items.count);
            ensureSleepFirst(self, "populate-nonempty");
            return;
        }

        if (restoreMenu(self)) { return; }

        addSleepItem(self);
        if (orig_populate) { orig_populate(self, _cmd); }
        ensureSleepFirst(self, "populate-empty");
        cacheMenu(self);

        UIStackView *c = menuContainer(self);
        MSILog("populate: items=%lu views=%lu sleep=%d self=%p",
               (unsigned long)items.count,
               (unsigned long)(c ? c.arrangedSubviews.count : 0),
               sleepItemIn(self) != nil ? 1 : 0, self);
    } @catch (id e) {
        MSILog("populate: exception %s", [[e description] UTF8String] ?: "?");
    }
}

static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    @try {
        NSMutableArray *items = menuItems(self);
        MSILog("viewWillAppear: items=%lu sleep=%d self=%p window=%p",
               (unsigned long)items.count, sleepItemIn(self) != nil, self,
               ((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view)).window);

        if (items.count == 0 && canTouchMenu(self)) {
            if (restoreMenu(self)) { return; }
            MSILog("viewWillAppear: empty -> populateActions");
            ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
            ensureSleepFirst(self, "viewWillAppear");
            cacheMenu(self);
        } else {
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
        MSILog("viewDidAppear: items=%lu sleep=%d",
               (unsigned long)items.count, sleepItemIn(self) != nil);
        if (items.count == 0 && canTouchMenu(self)) {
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
        NSMutableArray *items = menuItems(self);
        MSILog("viewDidDisappear: items=%lu self=%p", (unsigned long)items.count, self);
        if (items.count > 0) { cacheMenu(self); }

    } @catch (id e) {}
}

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
    MSILog("hooked %s", sel_getName(sel));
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
        MSILog("=== MenuSleepInject 1.10.1 loaded ===");
        swizzleOwn(cls, sel_registerName("populateActions"), (IMP)hw_populate, (void **)&orig_populate);
        swizzleOwn(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear, (void **)&orig_viewWillAppear);
        swizzleOwn(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear, (void **)&orig_viewDidAppear);
        swizzleOwn(cls, @selector(viewDidDisappear:), (IMP)hw_viewDidDisappear, (void **)&orig_viewDidDisappear);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
