// MenuSleepInject 1.9.0
//
// 1.8.0 日志给出的决定性事实：
//   · 同一份实例反复展开时 items 一直是 7、views 一直是 7，但界面仍然异常；
//   · 收尾处 01:38:02 的 populate 把清单从 7 变 13（=7+6），紧接着 dedupe 摘掉 6 个，
//     随后 4 次 populate 全部得到 items=0 —— 说明"事后删视图/删条目"这套修补
//     会把模块内部状态弄坏，比不做更糟。
//   · 也说明 -populateActions 每次被调用都会把 6 条原生条目再追加一遍，既不清空、
//     也不判断重复。
//
// 所以 1.9.0 换思路：不再在 populate 之后打补丁，而是把 populate 本身变成"重建"：
//   1) populate 被调用的第一件事：清空 _menuItems 与 _menuItemsContainer 的所有行；
//   2) 先加"休眠"，再调原 populateActions → 追加 6 条原生条目；
//   3) 结果恒定为 7 条、休眠在第一行，不产生任何重复，也不做视图手术。
//   这样无论系统调几次 populate、在什么时候调，清单都是一份干净完整的 7 条。
//   4) 上屏前若清单仍是空的（这份实例系统压根没 populate），viewWillAppear /
//      viewDidAppear 里补跑一次 populateActions，走的就是上面同一条重建路径。
//   5) 继续保持：展开动画期间不做 UI 操作、分隔线全行扫描、停掉头部占位转圈。
//
// 诊断日志：/var/mobile/Library/Preferences/menusleepinject.log 与 /tmp/menusleepinject.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kSleepTitle = @"休眠";

static void (*orig_populate)(id, SEL);

#pragma mark - 诊断日志

static void MSILog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                      [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                     dateStyle:NSDateFormatterNoStyle
                                                     timeStyle:NSDateFormatterMediumStyle], body];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *path in @[ @"/var/mobile/Library/Preferences/menusleepinject.log",
                              @"/tmp/menusleepinject.log" ]) {
        @try {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!fh) {
                [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
                fh = [NSFileHandle fileHandleForWritingAtPath:path];
            }
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } @catch (id e) {}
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
    for (id it in menuItems(self)) {
        if ([[itemTitle(it) description] isEqualToString:kSleepTitle]) return it;
    }
    return nil;
}

#pragma mark - 首行对齐 / 分隔线 / 转圈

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
    } @catch (id e) {}
}

// 每一行都过一遍：细横线（高度<=1pt）取消隐藏。
// 分隔线画在"下一个条目"的顶部，只处理休眠自己那行会漏掉它下面那条。
static void revealSeparators(id self) {
    @try {
        UIStackView *c = menuContainer(self);
        if (!c) return;
        for (UIView *v in c.arrangedSubviews) {
            for (UIView *sv in v.subviews) {
                @try {
                    if (sv.frame.size.height <= 1.0
                        && ![sv isKindOfClass:[UILabel class]]
                        && ![sv isKindOfClass:[UIImageView class]]
                        && ![sv isKindOfClass:[UIActivityIndicatorView class]]) {
                        sv.hidden = NO;
                    }
                } @catch (id e) {}
            }
        }
    } @catch (id e) {}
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
    @try {
        int n = 0;
        hideSpinnerIn(((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view)), &n);
        if (n) MSILog(@"spinner hidden x%d", n);
    } @catch (id e) {}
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

// 把清单恢复成"干净的 7 条"：清空行与条目 → 加休眠 → 由原 populateActions 追加 6 条
static void rebuildMenu(id self, const char *tag) {
    @try {
        NSMutableArray *items = menuItems(self);
        UIStackView *c = menuContainer(self);
        if (!items) { MSILog(@"%s: no _menuItems", tag); return; }

        NSUInteger beforeItems = items.count;
        NSUInteger beforeViews = c ? c.arrangedSubviews.count : 0;

        if (c) {
            for (UIView *v in [c.arrangedSubviews copy]) {
                [c removeArrangedSubview:v];
                [v removeFromSuperview];
            }
        }
        [items removeAllObjects];

        addSleepItem(self);

        if (orig_populate) { orig_populate(self, sel_registerName("populateActions")); }

        [UIView performWithoutAnimation:^{
            alignSleep(self);
            revealSeparators(self);
        }];
        hideSpinner(self);

        MSILog(@"%s: rebuilt %lu/%lu -> items=%lu views=%lu sleep=%d self=%p",
               tag, (unsigned long)beforeItems, (unsigned long)beforeViews,
               (unsigned long)items.count,
               (unsigned long)(c ? c.arrangedSubviews.count : 0),
               sleepItemIn(self) != nil ? 1 : 0, self);
    } @catch (id e) {
        MSILog(@"%s: exception", tag);
    }
}

// 上屏后的兜底：清单里一条都没有（连休眠都没加进去）才补
static void rescueIfEmpty(id self, const char *tag) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || items.count > 0) return;
        MSILog(@"%s: empty -> rebuild", tag);
        rebuildMenu(self, tag);
    } @catch (id e) {}
}

#pragma mark - hook

static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void (*orig_viewDidDisappear)(id, SEL, BOOL);

// 核心：populate 一进来就把清单重建成 7 条。
// 原来"先让系统追加、再删重复"的做法会把模块状态弄坏（1.8.0 日志已证实），
// 现在改成"先清干净再追加"，populate 被调多少次结果都一样。
static void hw_populate(id self, SEL _cmd) {
    NSMutableArray *items = menuItems(self);
    if (!items) { if (orig_populate) orig_populate(self, _cmd); return; }

    // 系统往非空清单里追加会叠成 13 条（1.8.0 日志实证），直接全量重建
    if (items.count > 0) { rebuildMenu(self, "populate-reset"); return; }

    addSleepItem(self);
    if (orig_populate) { orig_populate(self, _cmd); }
    [UIView performWithoutAnimation:^{
        alignSleep(self);
        revealSeparators(self);
    }];
    hideSpinner(self);
    UIStackView *c = menuContainer(self);
    MSILog(@"populate: items=%lu views=%lu sleep=%d self=%p",
           (unsigned long)items.count,
           (unsigned long)(c ? c.arrangedSubviews.count : 0),
           sleepItemIn(self) != nil ? 1 : 0, self);
}

static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }

    NSMutableArray *items = menuItems(self);
    MSILog(@"viewWillAppear: items=%lu sleep=%d self=%p",
           (unsigned long)items.count, sleepItemIn(self) != nil, self);

    // 内容上屏前清单是空的 → 这份实例系统没 populate 过，立即重建
    rescueIfEmpty(self, "viewWillAppear");
}

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    MSILog(@"viewDidAppear: items=%lu sleep=%d",
           (unsigned long)menuItems(self).count, sleepItemIn(self) != nil);
    rescueIfEmpty(self, "viewDidAppear");
}

static void hw_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidDisappear) { orig_viewDidDisappear(self, _cmd, animated); }
    NSMutableArray *items = menuItems(self);
    MSILog(@"viewDidDisappear: items=%lu self=%p", (unsigned long)items.count, self);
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
    if (!m) { MSILog(@"hook missing %s", sel_getName(sel)); return; }
    IMP inherited = method_getImplementation(m);
    if (origOut && *origOut == NULL) { *origOut = (void *)inherited; }
    if (classImplementsSelector(cls, sel)) {
        method_setImplementation(m, newImp);
    } else {
        class_addMethod(cls, sel, newImp, method_getTypeEncoding(m));
    }
    MSILog(@"hooked %s", sel_getName(sel));
}

static void swizzleWhenReady(void) {
    @try {
        static int retries = 0;
        Class cls = objc_getClass("CCRespringCCUIMenuModuleViewController");
        if (!cls) {
            if (++retries > 40) { MSILog(@"class not found, give up"); return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
            return;
        }
        MSILog(@"=== MenuSleepInject 1.9.0 loaded ===");
        swizzleOwn(cls, sel_registerName("populateActions"), (IMP)hw_populate, (void **)&orig_populate);
        swizzleOwn(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear, (void **)&orig_viewWillAppear);
        swizzleOwn(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear, (void **)&orig_viewDidAppear);
        swizzleOwn(cls, @selector(viewDidDisappear:), (IMP)hw_viewDidDisappear, (void **)&orig_viewDidDisappear);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
