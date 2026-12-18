// MenuSleepInject v1.1.0 — 把 Reverie 休眠作为首行条目注入 CCRespring 快捷电源菜单。
//
// v1.1.0 修复「长按后停在带转圈的『快捷电源』小胶囊」：
//   1. 不再在 populateActions / viewWillAppear 里改菜单。展开动画进行中往
//      _menuItems 或 _menuItemsContainer 里插入/挪动条目，会让菜单
//      contentMetrics 与视图层短暂不一致，框架就停在空内容 + 转圈态。
//      现在所有写入都推迟到 viewDidAppear（展开结束、首帧已上屏）之后。
//   2. 布局写入包在 performWithoutAnimation + CATransaction 关隐式动画里，
//      插首行不会触发带动画的重排。
//   3. 兜底自愈：已上屏但 _menuItems 仍为空（框架停在空态）时，隔 0.7s
//      重放一次 populateActions，最多两次；空数组重放不会产生重复条目。
//   4. swizzle 只改本类自己实现的方法；继承来的（如 viewDidAppear:）用
//      class_addMethod 在本类新增，绝不改父类 IMP 影响其它菜单模块。
//
// 结构（CCUIMenuModuleViewController 父类，ControlCenterUIKit）：
//   - 条目数组 ivar：_menuItems（NSMutableArray），元素 CCUIMenuModuleItem，标题 ivar _title
//   - 容器视图 ivar：_menuItemsContainer（UIStackView），子视图经 _menuItem ivar 反指条目
//   - 父类添加条目：- addActionWithTitle:glyph:handler:
//
// 休眠动作走 Reverie 的 Darwin 通知 lilliana.reverie.external。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kSleepTitle = @"休眠";

#pragma mark - Reverie 休眠

static void ReveriePostSleep(void) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("lilliana.reverie.external"),
        NULL, NULL, TRUE);
}

#pragma mark - ivar 遍历

// 沿父类链遍历 ivar；非对象类型 ivar 不读 object_getIvar。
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

#pragma mark - 条目标题

static NSString *itemTitle(id it) {
    if (!it) return nil;
    @try {
        SEL s = @selector(title);
        if ([it respondsToSelector:s]) {
            id v = ((id(*)(id, SEL))objc_msgSend)(it, s);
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
    @try {
        id v = [it valueForKey:@"_title"];
        if (v) return [v description];
    } @catch (id e) {}
    return nil;
}

// 视图经 _menuItem ivar 反指对应条目。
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

#pragma mark - 布局

static BOOL hasSleepItem(id self) {
    NSMutableArray *items = menuItems(self);
    if (!items) return NO;
    for (id it in items) {
        if ([[itemTitle(it) description] isEqualToString:kSleepTitle]) return YES;
    }
    return NO;
}

// 把已存在的休眠条目挪到首行（数据层 + 视图层双写）。
static void alignSleep(id self) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (items) {
            NSUInteger idx = NSNotFound;
            for (NSUInteger j = 0; j < items.count; j++) {
                if ([[itemTitle(items[j]) description] isEqualToString:kSleepTitle]) { idx = j; break; }
            }
            if (idx != NSNotFound && idx != 0) {
                id o = items[idx];
                [items removeObjectAtIndex:idx];
                [items insertObject:o atIndex:0];
            }
        }

        UIStackView *c = menuContainer(self);
        if (!c) return;

        NSArray *sub = c.arrangedSubviews;
        NSUInteger vidx = NSNotFound;
        for (NSUInteger j = 0; j < sub.count; j++) {
            id mi = menuItemOfView(sub[j]);
            if ([[itemTitle(mi) description] isEqualToString:kSleepTitle]) { vidx = j; break; }
        }
        if (vidx != NSNotFound && vidx != 0) {
            UIView *v = sub[vidx];
            [c removeArrangedSubview:v];
            [c insertArrangedSubview:v atIndex:0];
        }
    } @catch (id e) {}
}

// 显示休眠条目自带的分隔线：框架已配好缩进/宽度/颜色，仅被隐藏；
// 遍历公开 subviews 找到细横线（高度<=1pt 的非 label/image 视图）取消隐藏。
static void showSleepSeparator(id self) {
    @try {
        UIStackView *c = menuContainer(self);
        if (!c) return;
        for (UIView *v in c.arrangedSubviews) {
            @try {
                id mi = menuItemOfView(v);
                if (![[itemTitle(mi) description] isEqualToString:kSleepTitle]) continue;
                for (UIView *sv in v.subviews) {
                    @try {
                        if (sv.frame.size.height <= 1.0
                            && ![sv isKindOfClass:[UILabel class]]
                            && ![sv isKindOfClass:[UIImageView class]]) {
                            sv.hidden = NO;
                        }
                    } @catch (id e) {}
                }
            } @catch (id e) {}
        }
    } @catch (id e) {}
}

static void addSleepItem(id self) {
    NSString *title = kSleepTitle;
    UIImage *glyph  = [UIImage systemImageNamed:@"moon.zzz.fill"];
    void (^handler)(void) = ^{ ReveriePostSleep(); };
    SEL addSel = sel_registerName("addActionWithTitle:glyph:handler:");
    ((void(*)(id, SEL, NSString *, UIImage *, void(^)(void)))
     objc_msgSend)(self, addSel, title, glyph, handler);
}

#pragma mark - 注入时机

static void injectMenu(id self) {
    @try {
        if (!self) return;
        if (![self isViewLoaded]) return;
        UIView *host = [self view];
        if (!host || !host.window) return;               // 已消失或尚未上屏
        NSMutableArray *items = menuItems(self);
        if (!items || items.count == 0) return;           // 框架还没 populate，交给自愈逻辑

        if (!hasSleepItem(self)) {
            [UIView performWithoutAnimation:^{ addSleepItem(self); }];
        }
        [UIView performWithoutAnimation:^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            alignSleep(self);
            showSleepSeparator(self);
            [CATransaction commit];
        }];
    } @catch (id e) {}
}

// 自愈：已上屏但菜单条目仍为空（框架停在空内容 + 转圈），重放 populateActions。
// 只在 items.count == 0 时调用，空数组重放不会产生重复条目。
static void rescueEmptyMenu(id self, int attempt) {
    @try {
        if (attempt > 2) return;
        if (!self) return;
        if (![self isViewLoaded]) return;
        UIView *host = [self view];
        if (!host || !host.window) return;
        NSMutableArray *items = menuItems(self);
        if (items.count > 0) { injectMenu(self); return; }

        SEL sel = sel_registerName("populateActions");
        if (![self respondsToSelector:sel]) return;
        ((void(*)(id, SEL))objc_msgSend)(self, sel);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ rescueEmptyMenu(self, attempt + 1); });
    } @catch (id e) {}
}

static void injectWhenPresented(id self) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            injectMenu(self);
            NSMutableArray *items = menuItems(self);
            if (items.count == 0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ rescueEmptyMenu(self, 0); });
            }
        } @catch (id e) {}
    });
}

#pragma mark - 安全 swizzle（只动本类自己的方法）

static BOOL classImplementsSelector(Class cls, SEL sel) {
    unsigned int n = 0;
    Method *list = class_copyMethodList(cls, &n);
    BOOL found = NO;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(list[i]) == sel) { found = YES; break; }
    }
    free(list);
    return found;
}

// 只改 cls 自身实现的方法；继承来的用 class_addMethod 在 cls 上新增，
// 避免把父类（CCUIMenuModuleViewController / UIViewController）的 IMP 改掉。
static BOOL hookOwnMethod(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    const char *types = method_getTypeEncoding(m);
    IMP orig = method_getImplementation(m);
    if (origOut) *origOut = orig;

    if (classImplementsSelector(cls, sel)) {
        method_setImplementation(m, newImp);
    } else {
        class_addMethod(cls, sel, newImp, types);
    }
    return YES;
}

#pragma mark - 钩子

static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void (*orig_populate)(id, SEL);

static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    // 不在此处改菜单：展开动画进行中写入会让菜单停在空内容态。
}

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    injectWhenPresented(self);
}

static void hw_populate(id self, SEL _cmd) {
    if (orig_populate) { orig_populate(self, _cmd); }
    // populate 可能发生在展开前；只有已上屏才直接补条目，否则等 viewDidAppear。
    @try {
        if ([self isViewLoaded] && [self view].window) injectWhenPresented(self);
    } @catch (id e) {}
}

static void swizzleWhenReady(void) {
    @try {
        static int retries = 0;
        Class cls = objc_getClass("CCRespringCCUIMenuModuleViewController");
        if (!cls) {
            retries++;
            if (retries > 20) return;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
            return;
        }
        hookOwnMethod(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear,
                      (IMP *)&orig_viewWillAppear);
        hookOwnMethod(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear,
                      (IMP *)&orig_viewDidAppear);
        hookOwnMethod(cls, @selector(populateActions), (IMP)hw_populate,
                      (IMP *)&orig_populate);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
