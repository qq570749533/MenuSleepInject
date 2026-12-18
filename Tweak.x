// MenuSleepInject — 把 Reverie 休眠作为首行条目注入 CCRespring 快捷电源菜单。
//
// 结构（CCUIMenuModuleViewController 父类，ControlCenterUIKit）：
//   - 条目数组 ivar：_menuItems（NSMutableArray），元素 CCUIMenuModuleItem，标题 ivar _title
//   - 容器视图 ivar：_menuItemsContainer（UIStackView），子视图经 _menuItem ivar 反指条目
//   - 父类添加条目：- addActionWithTitle:glyph:handler:
//
// 实现要点：
//   - 空数组阶段（原生条目尚未 populate）跳过注入，避免被随后的重建冲掉。
//   - 对齐时数据层（_menuItems）与视图层（stackView arrangedSubviews）双写首行。
//   - 沿父类链遍历 ivar；仅对象类型 ivar 取 object_getIvar，避免非对象位被当对象 retain。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static void ReveriePostSleep(void) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("lilliana.reverie.external"),
        NULL, NULL, TRUE);
}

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

// 数据层 + 视图层双写首行。
static void alignSleep(id self) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items) return;

        NSUInteger idx = NSNotFound;
        for (NSUInteger j = 0; j < items.count; j++) {
            if ([[itemTitle(items[j]) description] isEqualToString:@"休眠"]) { idx = j; break; }
        }
        if (idx != NSNotFound && idx != 0) {
            id o = items[idx];
            [items removeObjectAtIndex:idx];
            [items insertObject:o atIndex:0];
        }

        UIStackView *c = menuContainer(self);
        if (c) {
            NSArray *sub = c.arrangedSubviews;
            NSUInteger vidx = NSNotFound;
            for (NSUInteger j = 0; j < sub.count; j++) {
                id mi = menuItemOfView(sub[j]);
                if ([[itemTitle(mi) description] isEqualToString:@"休眠"]) { vidx = j; break; }
            }
            if (vidx != NSNotFound && vidx != 0) {
                UIView *v = sub[vidx];
                [c removeArrangedSubview:v];
                [c insertArrangedSubview:v atIndex:0];
            }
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
                if (![[itemTitle(mi) description] isEqualToString:@"休眠"]) continue;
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
    NSString *title = @"休眠";
    UIImage *glyph  = [UIImage systemImageNamed:@"moon.zzz.fill"];
    void (^handler)(void) = ^{ ReveriePostSleep(); };
    SEL addSel = sel_registerName("addActionWithTitle:glyph:handler:");
    ((void(*)(id, SEL, NSString *, UIImage *, void(^)(void)))
     objc_msgSend)(self, addSel, title, glyph, handler);
}

static void ensureSleepItem(id self) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || items.count == 0) return;  // 原生条目尚未 populate，跳过

        BOOL hasSleep = NO;
        for (id it in items) {
            if ([[itemTitle(it) description] isEqualToString:@"休眠"]) { hasSleep = YES; break; }
        }
        if (!hasSleep) { addSleepItem(self); }

        dispatch_async(dispatch_get_main_queue(), ^{
            alignSleep(self);
            showSleepSeparator(self);
        });
    } @catch (id e) {}
}

static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    ensureSleepItem(self);
}

static void (*orig_populate)(id, SEL);
static void hw_populate(id self, SEL _cmd) {
    if (orig_populate) { orig_populate(self, _cmd); }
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
        Method m1 = class_getInstanceMethod(cls, @selector(viewWillAppear:));
        if (m1) {
            orig_viewWillAppear = (void(*)(id, SEL, BOOL))method_getImplementation(m1);
            method_setImplementation(m1, (IMP)hw_viewWillAppear);
        }
        Method m2 = class_getInstanceMethod(cls, @selector(populateActions));
        if (m2) {
            orig_populate = (void(*)(id, SEL))method_getImplementation(m2);
            method_setImplementation(m2, (IMP)hw_populate);
        }
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
