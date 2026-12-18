// MenuSleepInject 1.4.0
// 把「休眠」作为 CCRespring 快捷电源菜单的第一行条目。
//
// 1.4.0 相对 1.3.0 的关键修正（1.3.0 的自愈会自己调 populateActions）：
//   实测 -populateActions 是「追加」不是「重建」——它不清空 _menuItems，自己再调一次
//   就会把 6 个原生条目再追加一遍，正好造成「注销/重启/… 出现两轮、休眠夹在中间」。
//   所以这里立三条铁律：
//     1) 绝不自己调用 populateActions；
//     2) 每个实例最多注入 2 次（框架清空后可再补一次），其余情况只做校验；
//     3) 每次注入/出现都对条目做一次按标题去重：重复条目连同其视图一起摘掉，
//        把被上一次污染的状态就地修回一条一套。
//   其余与 2.0.0-32 原包插件一致：文案「休眠」、moon.zzz.fill、Darwin 通知
//   lilliana.reverie.external、addActionWithTitle:glyph:handler:、首行双写、分隔线反隐藏。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kSleepTitle = @"休眠";
static const int kMaxInjectPerInstance = 2;

static void ReveriePostSleep(void) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("lilliana.reverie.external"),
        NULL, NULL, TRUE);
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
    @try {
        id v = [it valueForKey:@"_title"];
        if (v) return [v description];
    } @catch (id e) {}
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
    NSMutableArray *items = menuItems(self);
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

#pragma mark - 注入次数（按实例记，不跨实例污染）

static char kInjectCountKey;

static int injectCount(id self) {
    NSNumber *n = objc_getAssociatedObject(self, &kInjectCountKey);
    return n ? n.intValue : 0;
}

static void bumpInject(id self) {
    objc_setAssociatedObject(self, &kInjectCountKey, @(injectCount(self) + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - 去重（修掉「两轮条目」这类被污染的状态）

// 同名条目只保留第一条，多余的连同它的视图一起摘掉。
// 原生 6 条标题各不相同，「休眠」也只有我们加，因此按标题去重是安全的。
static void dedupeMenu(id self) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || items.count < 2) return;

        NSMutableSet *seen = [NSMutableSet set];
        NSMutableArray *extra = [NSMutableArray array];
        for (id it in [items copy]) {
            NSString *t = itemTitle(it);
            if (!t) continue;
            if ([seen containsObject:t]) { [extra addObject:it]; }
            else { [seen addObject:t]; }
        }
        if (extra.count == 0) return;

        [UIView performWithoutAnimation:^{
            UIStackView *c = menuContainer(self);
            for (id it in extra) {
                UIView *v = viewOfItem(self, it);
                if (v && c) {
                    [c removeArrangedSubview:v];
                    [v removeFromSuperview];
                }
                [items removeObject:it];
            }
        }];
    } @catch (id e) {}
}

#pragma mark - 首行对齐 / 分隔线

static void alignSleep(id self) {
    @try {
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
        if (idx == 0 && vidx == 0) return;   // 已经就位，不折腾

        [UIView performWithoutAnimation:^{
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
        }];
    } @catch (id e) {}
}

// 休眠条目自带分隔线，框架默认 hidden，这里取消隐藏。
static void showSleepSeparator(id self) {
    @try {
        UIStackView *c = menuContainer(self);
        if (!c) return;
        [UIView performWithoutAnimation:^{
            for (UIView *v in c.arrangedSubviews) {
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

#pragma mark - 保证首行条目存在（绝不自调 populateActions）

static void ensureSleepItem(id self) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items) return;

        dedupeMenu(self);            // 先修掉可能已经重复的状态

        if (items.count == 0) return;   // 原生条目还没 populate，等下一次时机

        if (!sleepItemIn(self) && injectCount(self) < kMaxInjectPerInstance) {
            bumpInject(self);
            addSleepItem(self);
        }
        alignSleep(self);
        showSleepSeparator(self);
    } @catch (id e) {}
}

#pragma mark - hook

static void (*orig_viewDidLoad)(id, SEL);
static void (*orig_populate)(id, SEL);
static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);

static void hw_viewDidLoad(id self, SEL _cmd) {
    if (orig_viewDidLoad) { orig_viewDidLoad(self, _cmd); }
    ensureSleepItem(self);
}

// populateActions 只观察、只去重，绝不自己再调用一次。
static void hw_populate(id self, SEL _cmd) {
    if (orig_populate) { orig_populate(self, _cmd); }
    @try {
        BOOL loaded = ((BOOL(*)(id, SEL))objc_msgSend)(self, @selector(isViewLoaded));
        if (loaded) ensureSleepItem(self);
    } @catch (id e) {}
}

static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    ensureSleepItem(self);
}

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    ensureSleepItem(self);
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

// 只改本类自有方法；继承来的先在本类补一份，避免污染父类（会影响所有 CCUIMenuModule）。
static void swizzleOwn(Class cls, SEL sel, IMP newImp, void **origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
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
            if (++retries > 20) return;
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
