// MenuSleepInject v1.2.0 — 把 Reverie 休眠条目注入 CCRespring 快捷电源菜单。
//
// v1.2.0：放弃「挪到首行」，改为只追加、绝不改顺序/层级。
//
// 现场：下拉控制中心后第一次长按正常；不关闭控制中心再长按，菜单停在
// 带转圈的「快捷电源」空内容态；必须收起控制中心重开才恢复（且只恢复一次）。
//
// 判断：手动把条目从 _menuItems 搬到 index 0、再对 _menuItemsContainer 做
// removeArrangedSubview/insertArrangedSubview，会打乱模块内部「条目 ↔ 视图」
// 的对应关系。当前这一次能正确显示，但模块下次重新展开时会用被改乱的顺序
// 重建内容，尺寸算出来是空，框架就停在 loading 态。
//
// 做法：只用父类的 addActionWithTitle:glyph:handler: 追加条目（框架自己维护
// 模型与视图，顺序天然一致），不再触碰 _menuItems 顺序、不再动 stackView、
// 不再改分隔线。条目位置为末尾。
//
// 其他：populateActions 后条目已在场（原生条目 populate 完成）才追加；已存在
// 同名条目不重复添加；已上屏但条目为空时重放 populateActions 自愈（空数组
// 重放不会产生重复条目）。swizzle 只改本类自有方法，继承方法用 class_addMethod。
//
// 休眠动作走 Reverie 的 Darwin 通知 lilliana.reverie.external。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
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

static BOOL hasSleepItem(id self) {
    NSMutableArray *items = menuItems(self);
    if (!items) return NO;
    for (id it in items) {
        if ([[itemTitle(it) description] isEqualToString:kSleepTitle]) return YES;
    }
    return NO;
}

#pragma mark - 追加条目（只走父类 API，不改顺序）

static void addSleepItem(id self) {
    NSString *title = kSleepTitle;
    UIImage *glyph  = [UIImage systemImageNamed:@"moon.zzz.fill"];
    void (^handler)(void) = ^{ ReveriePostSleep(); };
    SEL addSel = sel_registerName("addActionWithTitle:glyph:handler:");
    if (![self respondsToSelector:addSel]) return;
    ((void(*)(id, SEL, NSString *, UIImage *, void(^)(void)))
     objc_msgSend)(self, addSel, title, glyph, handler);
}

// 条目已 populate（自然存在原生条目）且没有同名条目时追加；不做任何挪位/改层级。
static void ensureSleepItem(id self) {
    @try {
        if (!self) return;
        NSMutableArray *items = menuItems(self);
        if (!items || items.count == 0) return;   // 框架尚未 populate，等下一次
        if (hasSleepItem(self)) return;
        addSleepItem(self);
    } @catch (id e) {}
}

#pragma mark - 自愈

// 已上屏但条目仍为空（框架停在空内容 + 转圈）：重放 populateActions。
// 只在 count == 0 时调用，空数组重放不会重复条目。
static void rescueEmptyMenu(id self, int attempt) {
    @try {
        if (attempt > 2) return;
        if (!self || ![self isViewLoaded]) return;
        UIView *host = [self view];
        if (!host || !host.window) return;
        NSMutableArray *items = menuItems(self);
        if (items.count > 0) { ensureSleepItem(self); return; }

        SEL sel = sel_registerName("populateActions");
        if (![self respondsToSelector:sel]) return;
        ((void(*)(id, SEL))objc_msgSend)(self, sel);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ rescueEmptyMenu(self, attempt + 1); });
    } @catch (id e) {}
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

static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void (*orig_populate)(id, SEL);

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    @try {
        ensureSleepItem(self);
        if (menuItems(self).count == 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ rescueEmptyMenu(self, 0); });
        }
    } @catch (id e) {}
}

static void hw_populate(id self, SEL _cmd) {
    if (orig_populate) { orig_populate(self, _cmd); }
    // populate 是框架自己的建条目窗口，在这里追加顺序最自然，尺寸也一并算好。
    ensureSleepItem(self);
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
        hookOwnMethod(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear,
                      (IMP *)&orig_viewDidAppear);
        hookOwnMethod(cls, @selector(populateActions), (IMP)hw_populate,
                      (IMP *)&orig_populate);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
