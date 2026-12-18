// MenuSleepInject 1.5.0
// 目标：休眠固定在快捷电源菜单第一行，且同一控制中心会话内反复长按不再卡空白转圈。
//
// 1.5.0 的两处根本调整（前几版都没做到）：
//   1) 展开动画期间绝对不动菜单：viewWillAppear 里一句 UI 操作都不做，
//      所有增删/排序/显示分隔线都推到 viewDidAppear 之后的下一个 runloop，
//      并用 CATransaction 关掉隐式动画。前几版在 viewWillAppear 同步改
//      arrangedSubviews，等于在系统正在做的展开事务里插队，转圈占位迟迟不撤，
//      这就是「转圈一直在、第二次展开空白」的来源。
//   2) 绝不自己调 populateActions（它是追加不是重建），
//      条目缺失就补一条，存在就只校正位置，不再限制注入次数。
//
// 另外带一份诊断日志，出问题时可以直接看现场：
//   /var/mobile/Library/Preferences/menusleepinject.log
//   /tmp/menusleepinject.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kSleepTitle = @"休眠";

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

static UIView *viewOfItem(id self, id item) {
    UIStackView *c = menuContainer(self);
    if (!c || !item) return nil;
    for (UIView *v in c.arrangedSubviews) {
        if (menuItemOfView(v) == item) return v;
    }
    return nil;
}

#pragma mark - 去重

// 同名条目只保留第一条，多余的连同其视图摘掉（原生 6 条标题互不相同，安全）。
static int dedupeMenu(id self) {
    int removed = 0;
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || items.count < 2) return 0;

        NSMutableSet *seen = [NSMutableSet set];
        NSMutableArray *extra = [NSMutableArray array];
        for (id it in [items copy]) {
            NSString *t = itemTitle(it);
            if (!t) continue;
            if ([seen containsObject:t]) { [extra addObject:it]; }
            else { [seen addObject:t]; }
        }
        if (extra.count == 0) return 0;

        UIStackView *c = menuContainer(self);
        for (id it in extra) {
            UIView *v = viewOfItem(self, it);
            if (v && c) {
                [c removeArrangedSubview:v];
                [v removeFromSuperview];
            }
            [items removeObject:it];
            removed++;
        }
    } @catch (id e) {}
    return removed;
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

static void showSleepSeparator(id self) {
    @try {
        UIStackView *c = menuContainer(self);
        if (!c) return;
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
    } @catch (id e) {}
}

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

#pragma mark - 统一入口：只在校正阶段做，永远不在展开动画里做

static void syncMenu(id self, const char *tag, BOOL allowAdd) {
    @try {
        NSMutableArray *items = menuItems(self);
        UIStackView *c = menuContainer(self);
        if (!items) { MSILog(@"%s: no _menuItems", tag); return; }

        int removed = dedupeMenu(self);

        BOOL present = (sleepItemIn(self) != nil);
        if (!present && allowAdd && items.count > 0) {
            addSleepItem(self);
            present = (sleepItemIn(self) != nil);
            MSILog(@"%s: added sleep -> present=%d", tag, present);
        }

        [UIView performWithoutAnimation:^{
            alignSleep(self);
            showSleepSeparator(self);
        }];

        MSILog(@"%s: items=%lu views=%lu sleep=%d dedup=%d vh=%.1f ch=%.1f",
               tag, (unsigned long)items.count,
               (unsigned long)c.arrangedSubviews.count,
               present, removed,
               self ? ((UIView *)((id(*)(id,SEL))objc_msgSend)(self, @selector(view))).frame.size.height : 0,
               c.frame.size.height);
    } @catch (id e) {
        MSILog(@"%s: exception", tag);
    }
}

static void syncMenuAsync(id self, const char *tag, BOOL allowAdd) {
    dispatch_async(dispatch_get_main_queue(), ^{
        syncMenu(self, tag, allowAdd);
    });
}

#pragma mark - hook

static void (*orig_viewDidLoad)(id, SEL);
static void (*orig_populate)(id, SEL);
static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);

static void hw_viewDidLoad(id self, SEL _cmd) {
    if (orig_viewDidLoad) { orig_viewDidLoad(self, _cmd); }
    MSILog(@"viewDidLoad");
    syncMenuAsync(self, "viewDidLoad", YES);
}

static void hw_populate(id self, SEL _cmd) {
    if (orig_populate) { orig_populate(self, _cmd); }
    MSILog(@"populate");
    syncMenuAsync(self, "populate", YES);
}

// 展开动画进行中：一句 UI 操作都不做，只记日志。
static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    NSMutableArray *items = menuItems(self);
    MSILog(@"viewWillAppear: items=%lu sleep=%d",
           (unsigned long)items.count, sleepItemIn(self) != nil);
}

// 展开结束：这时事务已经收尾，补条目、排首行、显分隔线都不会干扰系统动画。
static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    MSILog(@"viewDidAppear");
    syncMenuAsync(self, "viewDidAppear", YES);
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
        MSILog(@"=== MenuSleepInject 1.5.0 loaded ===");
        swizzleOwn(cls, @selector(viewDidLoad), (IMP)hw_viewDidLoad, (void **)&orig_viewDidLoad);
        swizzleOwn(cls, sel_registerName("populateActions"), (IMP)hw_populate, (void **)&orig_populate);
        swizzleOwn(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear, (void **)&orig_viewWillAppear);
        swizzleOwn(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear, (void **)&orig_viewDidAppear);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
