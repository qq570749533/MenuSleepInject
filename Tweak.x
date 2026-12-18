// MenuSleepInject 1.3.0
// 把「休眠」作为 CCRespring 快捷电源菜单的第一行条目。
//
// 与 2.0.0-32 原包插件保持一致的部分：
//   - 条目文案「休眠」、图标 moon.zzz.fill、handler 发 Darwin 通知 lilliana.reverie.external
//   - 父类接口 -addActionWithTitle:glyph:handler:
//   - 首行对齐：_menuItems（数据层）+ _menuItemsContainer.arrangedSubviews（视图层）双写
//   - 休眠条目自带分隔线取消隐藏
//
// 调整的部分（针对「同一控制中心会话内第二次展开卡在转圈胶囊」）：
//   1) 注入时机前移到 viewDidLoad / populateActions（视图已加载），
//      不在展开动画过程中的 viewWillAppear 里增删条目，避免动画期间重入布局。
//   2) 所有顺序调整与隐藏操作包在 performWithoutAnimation + CATransaction 里，
//      不触发额外的布局动画。
//   3) viewDidAppear 只做一致性校验：条目为空 → 重放一次 populateActions；
//      条目数与视图数不一致（说明我们的条目没生成视图）→ 重建一次。
//      重建有次数上限，避免死循环。
//   4) 条目按标题判重，永不重复添加。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kSleepTitle = @"休眠";

static void ReveriePostSleep(void) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("lilliana.reverie.external"),
        NULL, NULL, TRUE);
}

#pragma mark - 反射工具

// 沿父类链遍历 ivar；仅对象类型 ivar 取 object_getIvar，避免非对象位被当对象 retain。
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

static id sleepItemIn(id self) {
    NSMutableArray *items = menuItems(self);
    if (!items) return nil;
    for (id it in items) {
        if ([[itemTitle(it) description] isEqualToString:kSleepTitle]) return it;
    }
    return nil;
}

static UIView *viewOfItem(id self, id item) {
    UIStackView *c = menuContainer(self);
    if (!c || !item) return nil;
    for (UIView *v in c.arrangedSubviews) {
        if (menuItemOfView(v) == item) return v;
    }
    return nil;
}

#pragma mark - 首行对齐 / 分隔线

// 数据层 + 视图层双写首行，全程关闭隐式动画。
static void alignSleep(id self) {
    @try {
        [UIView performWithoutAnimation:^{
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
            if (c) {
                NSArray *sub = c.arrangedSubviews;
                NSUInteger vidx = NSNotFound;
                for (NSUInteger j = 0; j < sub.count; j++) {
                    if ([[itemTitle(menuItemOfView(sub[j])) description] isEqualToString:kSleepTitle]) { vidx = j; break; }
                }
                if (vidx != NSNotFound && vidx != 0) {
                    UIView *v = sub[vidx];
                    [c removeArrangedSubview:v];
                    [c insertArrangedSubview:v atIndex:0];
                }
            }
        }];
    } @catch (id e) {}
}

// 休眠条目自带的分隔线：框架已配好缩进/宽度/颜色，仅被隐藏；
// 遍历公开 subviews 找到细横线（高度<=1pt 的非 label/image 视图）取消隐藏。
static void showSleepSeparator(id self) {
    @try {
        [UIView performWithoutAnimation:^{
            UIStackView *c = menuContainer(self);
            if (!c) return;
            for (UIView *v in c.arrangedSubviews) {
                @try {
                    if (![[itemTitle(menuItemOfView(v)) description] isEqualToString:kSleepTitle]) continue;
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
        }];
    } @catch (id e) {}
}

static void addSleepItem(id self) {
    UIImage *glyph = [UIImage systemImageNamed:@"moon.zzz.fill"];
    void (^handler)(void) = ^{ ReveriePostSleep(); };
    SEL addSel = sel_registerName("addActionWithTitle:glyph:handler:");
    ((void(*)(id, SEL, NSString *, UIImage *, void(^)(void)))
     objc_msgSend)(self, addSel, kSleepTitle, glyph, handler);
}

// 保证条目存在并落在首行；返回是否可对齐（条目为空时不注入）。
static BOOL ensureSleepItem(id self) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || items.count == 0) return NO;   // 原生条目尚未 populate，跳过

        if (!sleepItemIn(self)) {
            addSleepItem(self);
        }
        alignSleep(self);
        showSleepSeparator(self);
        return YES;
    } @catch (id e) {}
    return NO;
}

#pragma mark - 自愈

static char kHealCountKey;

static int healCount(id self) {
    NSNumber *n = objc_getAssociatedObject(self, &kHealCountKey);
    return n ? n.intValue : 0;
}

static void bumpHeal(id self) {
    objc_setAssociatedObject(self, &kHealCountKey, @(healCount(self) + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 一致性问题自愈（每次实例内最多 2 次，避免循环）：
//   1) 条目为空：说明 populate 没跑成功，补跑一次 populateActions。
//   2) 条目数与视图数不符、且休眠条目没有对应视图：
//      把休眠条目从数据层撤掉，先恢复成框架原生的自洽状态（菜单可正常显示），
//      再延迟重加一次，让框架在新状态下为它生成视图。
static void healIfNeeded(id self, BOOL allowRebuild) {
    @try {
        NSMutableArray *items = menuItems(self);
        UIStackView *c = menuContainer(self);
        if (!items) return;
        if (!allowRebuild) return;
        if (healCount(self) >= 2) return;

        BOOL empty = (items.count == 0);
        id sleep = sleepItemIn(self);
        BOOL sleepHasView = (sleep != nil && viewOfItem(self, sleep) != nil);
        BOOL mismatch = (c && items.count != c.arrangedSubviews.count);

        if (empty) {
            bumpHeal(self);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    [UIView performWithoutAnimation:^{
                        ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
                    }];
                    ensureSleepItem(self);
                } @catch (id e) {}
            });
            return;
        }

        if (mismatch && sleep && !sleepHasView) {
            bumpHeal(self);
            [items removeObject:sleep];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                ensureSleepItem(self);
            });
        }
    } @catch (id e) {}
}

#pragma mark - hook

static void (*orig_viewDidLoad)(id, SEL);
static void (*orig_populate)(id, SEL);
static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);

// 视图加载完成：此时容器已建好、条目已 populate，是最稳的注入点。
static void hw_viewDidLoad(id self, SEL _cmd) {
    if (orig_viewDidLoad) { orig_viewDidLoad(self, _cmd); }
    ensureSleepItem(self);
}

// populateActions 会在每次重建条目时被调用；视图已加载则顺便补注入。
static void hw_populate(id self, SEL _cmd) {
    if (orig_populate) { orig_populate(self, _cmd); }
    @try {
        BOOL loaded = ((BOOL(*)(id, SEL))objc_msgSend)(self, @selector(isViewLoaded));
        if (loaded) ensureSleepItem(self);
    } @catch (id e) {}
}

// 展开前不增删条目，只做低成本校正（条目已在 viewDidLoad 阶段准备好）。
static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    @try {
        NSMutableArray *items = menuItems(self);
        if (items && items.count == 0) {
            // 上一轮展开被中断（例如点了休眠后设备睡眠）会留下空清单，
            // 这里在布局前补跑一次 populate，避免整块菜单停在空白态。
            [UIView performWithoutAnimation:^{
                ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
            }];
        }
        if (sleepItemIn(self)) { alignSleep(self); }
    } @catch (id e) {}
}

// 展开完成后校验：条目/视图是否完整；异常则自愈，避免下次展开沿用坏状态。
static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    @try {
        ensureSleepItem(self);
        healIfNeeded(self, YES);
    } @catch (id e) {}
}

// 只改本类自有方法：继承来的方法先在本类补一份实现，原实现记为 super IMP，
// 避免直接改到父类（会污染所有 CCUIMenuModule 控制器）。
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
    if (!m) return;

    IMP inherited = method_getImplementation(m);
    if (classImplementsSelector(cls, sel)) {
        if (origOut && *origOut == NULL) { *origOut = (void *)inherited; }
        method_setImplementation(m, newImp);
    } else {
        if (origOut && *origOut == NULL) { *origOut = (void *)inherited; }
        class_addMethod(cls, sel, newImp, method_getTypeEncoding(m));
    }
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
        swizzleOwn(cls, @selector(viewDidLoad), (IMP)hw_viewDidLoad, (void **)&orig_viewDidLoad);
        swizzleOwn(cls, sel_registerName("populateActions"), (IMP)hw_populate, (void **)&orig_populate);
        swizzleOwn(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear, (void **)&orig_viewWillAppear);
        swizzleOwn(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear, (void **)&orig_viewDidAppear);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
