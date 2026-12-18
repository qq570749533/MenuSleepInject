// MenuSleepInject 1.7.0
//
// 1.5.0 日志给出的关键事实（同一实例，按时间）：
//   viewDidLoad       items=0  views=0  vh=77
//   viewWillAppear    items=0
//   viewDidAppear     items=0  views=0  vh=77     ← 这里就上屏了，所以是空白胶囊
//   populate（之后）  items=7  views=7  vh=433    ← 补跑之后完全正常
// 也就是说：空白不是"条目被清空"，而是这一份实例的 populateActions 压根没在
// 上屏前跑过。它什么时候跑、跑不跑，由 ControlCenter 内部决定，我们控制不了。
//
// 于是 1.6.0 的修法：
//   1) viewDidAppear 发现 items==0（即上屏时清单是空的）→ 延迟 0.12s 补跑一次
//      populateActions，再补休眠、排首行。因为此时清单必为空，追加不会重复；
//      万一系统随后又跑一次 populate 造成两轮，末尾的 dedupe 会立刻清回去。
//      （1.3.0 也被这句话坑过——那时是无条件在 viewWillAppear 里补跑，
//       系统自己的 populate 紧跟着再来一遍，才有"条目两轮"。）
//   2) 每个实例最多补跑 2 次，且只在 items==0 时补，绝不在有内容时调用。
//   3) 展开动画期间零 UI 操作（沿用 1.5.0）。
//   4) 条目就绪后把模块头部那个转圈（UI 里的 UIActivityIndicatorView）停掉并隐藏，
//      CCRespring 自己的二进制里没有任何指示器类，这是控制中心占位视图留下的。
//   5) 分隔线：对每一行都做一次"细线取消隐藏"，不只针对休眠——第一行的分隔线
//      实际画在下一行的顶部，只处理自己那一行会漏。
//   6) 1.6.0 日志显示：只有第一次展开的那份 contentViewController 补跑 populate 后
//      能出 7 条（vh 从 77 长到 485）；之后出现的都是 items=0 / vh=97 的空实例。
//      即"新鲜实例能用、复用实例是坏的"。所以 1.7.0 在菜单收起时把模块缓存的
//      _contentViewController 置空，让控制中心下次展开重建一份新实例，
//      每次都走"新实例"这条唯一能成功的路径。
//
// 诊断日志：/var/mobile/Library/Preferences/menusleepinject.log 与 /tmp/menusleepinject.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kSleepTitle = @"休眠";
static const int kMaxRescue = 2;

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
// 分隔线画在“下一个条目”的顶部，只处理休眠自己那行会漏掉它下面那条。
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

// 模块头部那个转圈是控制中心的占位视图，条目就绪后停掉并隐藏。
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

#pragma mark - 统一校正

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

static void syncMenu(id self, const char *tag) {
    @try {
        NSMutableArray *items = menuItems(self);
        UIStackView *c = menuContainer(self);
        if (!items) { MSILog(@"%s: no _menuItems", tag); return; }

        int removed = dedupeMenu(self);

        BOOL present = (sleepItemIn(self) != nil);
        if (!present && items.count > 0) {
            addSleepItem(self);
            present = (sleepItemIn(self) != nil);
        }
        if (present) {
            [UIView performWithoutAnimation:^{
                alignSleep(self);
                revealSeparators(self);
            }];
            hideSpinner(self);
        }

        CGFloat vh = 0, ch = 0;
        @try {
            vh = ((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view)).frame.size.height;
            ch = c.frame.size.height;
        } @catch (id e) {}

        MSILog(@"%s: items=%lu views=%lu sleep=%d dedup=%d vh=%.1f ch=%.1f",
               tag, (unsigned long)items.count, (unsigned long)c.arrangedSubviews.count,
               present, removed, vh, ch);
    } @catch (id e) {
        MSILog(@"%s: exception", tag);
    }
}

static void syncMenuAsync(id self, const char *tag) {
    dispatch_async(dispatch_get_main_queue(), ^{ syncMenu(self, tag); });
}

#pragma mark - 空清单补跑

static char kRescueCountKey;

static int rescueCount(id self) {
    NSNumber *n = objc_getAssociatedObject(self, &kRescueCountKey);
    return n ? n.intValue : 0;
}

// 只在清单为空时补跑 populateActions：
// 空清单追加 ⇒ 刚好一套；系统随后若再来一次，dedupe 会把重复摘掉。
static void rescueIfEmpty(id self, NSTimeInterval delay) {
    @try {
        NSMutableArray *items = menuItems(self);
        if (!items || items.count > 0) return;
        if (rescueCount(self) >= kMaxRescue) return;
        objc_setAssociatedObject(self, &kRescueCountKey,
                                 @(rescueCount(self) + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                NSMutableArray *now = menuItems(self);
                if (!now || now.count > 0) { syncMenu(self, "rescue-skip"); return; }
                MSILog(@"rescue: calling populateActions");
                ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    syncMenu(self, "rescue");
                });
            } @catch (id e) {}
        });
    } @catch (id e) {}
}

#pragma mark - 收尾：让模块下次重建 contentViewController

static void clearModuleContentVC(id self) {
    @try {
        __block id module = nil;
        enumerateIvars(self, ^(Ivar iv, id val) {
            const char *nm = ivar_getName(iv);
            if (nm && strcmp(nm, "_module") == 0) { module = val; }
        });
        if (!module) { MSILog(@"clearContentVC: no module"); return; }

        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(object_getClass(module), &n);
        for (unsigned int i = 0; i < n; i++) {
            if (strcmp(ivar_getName(ivs[i]), "_contentViewController") == 0) {
                object_setIvar(module, ivs[i], nil);
                MSILog(@"clearContentVC: done (module=%p)", module);
                break;
            }
        }
        free(ivs);
    } @catch (id e) {}
}

#pragma mark - hook

static void (*orig_viewDidLoad)(id, SEL);
static void (*orig_populate)(id, SEL);
static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void (*orig_viewDidDisappear)(id, SEL, BOOL);

static void hw_viewDidLoad(id self, SEL _cmd) {
    if (orig_viewDidLoad) { orig_viewDidLoad(self, _cmd); }
    MSILog(@"viewDidLoad");
    syncMenuAsync(self, "viewDidLoad");
}

static void hw_populate(id self, SEL _cmd) {
    if (orig_populate) { orig_populate(self, _cmd); }
    MSILog(@"populate");
    syncMenuAsync(self, "populate");
}

// 展开动画进行中：不碰任何 UI，只记日志。
static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    NSMutableArray *items = menuItems(self);
    MSILog(@"viewWillAppear: items=%lu sleep=%d",
           (unsigned long)items.count, sleepItemIn(self) != nil);
}

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    MSILog(@"viewDidAppear");
    syncMenuAsync(self, "viewDidAppear");
    // 上屏时清单还是空的 → 这份实例没有 populate 过，延迟补跑一次
    rescueIfEmpty(self, 0.12);
}

static void hw_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidDisappear) { orig_viewDidDisappear(self, _cmd, animated); }
    NSMutableArray *items = menuItems(self);
    MSILog(@"viewDidDisappear: items=%lu self=%p", (unsigned long)items.count, self);
    clearModuleContentVC(self);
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
        MSILog(@"=== MenuSleepInject 1.7.0 loaded ===");
        swizzleOwn(cls, @selector(viewDidLoad), (IMP)hw_viewDidLoad, (void **)&orig_viewDidLoad);
        swizzleOwn(cls, sel_registerName("populateActions"), (IMP)hw_populate, (void **)&orig_populate);
        swizzleOwn(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear, (void **)&orig_viewWillAppear);
        swizzleOwn(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear, (void **)&orig_viewDidAppear);
        swizzleOwn(cls, @selector(viewDidDisappear:), (IMP)hw_viewDidDisappear, (void **)&orig_viewDidDisappear);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
