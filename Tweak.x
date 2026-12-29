// MenuSleepInject 1.0
//
// 作用：在 CCRespring 的「快捷电源」菜单里，把「休眠」固定在第一行（走 Reverie 休眠链路）。
//
// ── 框架行为（经真机日志实证，别再试错）───────────────────────────────
// 1. 原 -populateActions 是「追加」语义，不清空：清单非空时再调会叠成 13 条。
// 2. 但它对同一个内容页实例只真正建一次那 6 条原生条目，之后调用只返回 0 条 ——
//    所以菜单被清空后不能靠再调它恢复，只能用缓存重建。
// 3. 控制中心在收起/展开时会把 _menuItems 清成 0 条且不再补 —— 这就是"第二次展开是空菜单"。
// 4. 空菜单时那颗转圈是控制中心给"还没有内容的内容页"的占位视图，不是我们的。
// 5. _visibleMenuItems 是展开高度的依据。清 0 后胶囊只剩头部高度（约 77pt），
//    行被压在可视区外，看起来就是"空的"。必须校正成真实条目数。
// 6. 旧行视图不能塞回 UIStackView：移除时布局已打散，塞回是空壳。正确做法是用缓存条目
//    重建行：title / handler 取条目对象；图标先取条目的 UIImage，取不到再从缓存行视图的
//    UIImageView 取 —— glyph 为 nil 时框架走"无图标版式"，文字会居中。
// 7. 首次建条只有 populate 那一层能做：另两个时机若先塞休眠再转发 populateActions，
//    转发进来时清单已非空，会被"非空不追加"的保护挡住，原生 6 条建不出来。
// 8. 两条死路：把模块 _contentViewController 置 nil（模块不再建内容页，只剩占位胶囊）；
//    给模块换新内容页实例（控制中心不认，新实例永远不 viewWillAppear）。
// 9. 本地 Linux 工具链编出的 arm64e dylib ABI 不兼容，装上必 SIGBUS。出包只能走 macOS CI。
//
// 结构：populate / viewWillAppear / viewDidAppear / viewDidDisappear 四个 hook，
//       逻辑统一走 ensureMenu()，空清单时用首次缓存的整套条目重建。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <math.h>

static NSString *const kSleepTitle = @"休眠";
static const CGFloat kHeaderHeight = 77.0;   // 菜单头部（标题区）固定高度
enum { kFullItemCount = 7 };                 // 休眠 + 原生 6 条

static void (*orig_populate)(id, SEL);
static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void (*orig_viewDidDisappear)(id, SEL, BOOL);

#pragma mark - 反射工具（class_getInstanceVariable 自身会向父类查找）

static id ivarObject(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    return iv ? object_getIvar(obj, iv) : nil;
}

static NSMutableArray *menuItems(id self) {
    id v = ivarObject(self, "_menuItems");
    return [v isKindOfClass:[NSMutableArray class]] ? v : nil;
}

static UIStackView *menuContainer(id self) {
    id v = ivarObject(self, "_menuItemsContainer");
    return [v isKindOfClass:[UIStackView class]] ? v : nil;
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
    return [ivarObject(it, "_title") description];
}

static BOOL isSleepEntry(id item) {
    return [[itemTitle(item) description] isEqualToString:kSleepTitle];
}

static id sleepItemIn(id self) {
    for (id it in menuItems(self)) {
        if (isSleepEntry(it)) return it;
    }
    return nil;
}

static id menuItemOfView(UIView *v) {
    return ivarObject(v, "_menuItem");
}

#pragma mark - 行数据缓存（首次建好完整一套后抽取一次，之后重建不再反射）

typedef struct {
    NSString *title;
    UIImage *glyph;
    id handler;
} MSIRow;

enum { kRowCapacity = kFullItemCount + 1 };   // gRows 硬上界：条目再多也只缓存前这么多行
static MSIRow gRows[kRowCapacity];
static int gRowCount;
static NSArray *gCachedViews;   // 与行一一对应的行视图，只在图标缺失时用来兜底取图

// MSIRow 是 C struct，ARC 不 retain struct 字段：title/glyph/handler 存进 gRows
// 时必须显式 CFRetain，否则条目对象/handler block 随菜单实例释放后就是野指针
// （title 还可能是 autoreleased 的 description 临时串）。换缓存时逐行 CFRelease。
static void retainRow(MSIRow *row) {
    if (row->title)   CFRetain((__bridge CFTypeRef)row->title);
    if (row->glyph)   CFRetain((__bridge CFTypeRef)row->glyph);
    if (row->handler) CFRetain((__bridge CFTypeRef)row->handler);   // block 被 retain 即拷贝到堆
}

static void clearCachedRows(void) {
    for (int i = 0; i < gRowCount; i++) {
        if (gRows[i].title)   CFRelease((__bridge CFTypeRef)gRows[i].title);
        if (gRows[i].glyph)   CFRelease((__bridge CFTypeRef)gRows[i].glyph);
        if (gRows[i].handler) CFRelease((__bridge CFTypeRef)gRows[i].handler);
        gRows[i] = (MSIRow){ nil, nil, nil };
    }
    gRowCount = 0;
}

// 条目的 handler 是 block（type 编码 "@?"），图标是 UIImage；两者都藏在无名 ivar 里，
// 只有这一步需要枚举，抽完存进 gRows，后续重建直接用。
static void extractItemParts(id it, MSIRow *row) {
    if (!it) return;
    row->title = itemTitle(it);

    Class cls = object_getClass(it);
    while (cls && cls != [NSObject class]) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *tp = ivar_getTypeEncoding(ivs[i]);
            if (!tp || tp[0] != '@') continue;
            id v = object_getIvar(it, ivs[i]);
            if (!v) continue;
            if (tp[1] == '?') { if (!row->handler) { row->handler = v; } continue; }
            if (!row->glyph && [v isKindOfClass:[UIImage class]]) { row->glyph = v; }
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

static void cacheMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c) return;

    NSUInteger ic = items.count, vc = c.arrangedSubviews.count;
    if (ic < (NSUInteger)kFullItemCount || vc != ic) return;   // 只缓存完整的一套
    // 超出容量的条目只能截断缓存，故「更完整」也以容量为限比较，
    // 否则条目 > 容量时每次调用都会误判缓存不完整而反复重抽。
    NSUInteger cacheable = ic < (NSUInteger)kRowCapacity ? ic : (NSUInteger)kRowCapacity;
    if (gRowCount >= (int)cacheable) return;                   // 已有同等或更完整的缓存

    clearCachedRows();   // 先释放旧缓存三件套，再抽新的
    NSUInteger idx = 0;
    for (id it in items) {
        MSIRow row = { nil, nil, nil };
        extractItemParts(it, &row);
        if (!row.glyph && idx < c.arrangedSubviews.count) {
            row.glyph = glyphInView(c.arrangedSubviews[idx]);
        }
        idx++;
        // 硬上界：条目数超过容量时截断，绝不写穿静态数组；
        // 存入即显式 retain（struct 字段 ARC 不管），未存入的行不 retain、随条目自然释放
        if (row.title && row.handler && gRowCount < kRowCapacity) {
            retainRow(&row);
            gRows[gRowCount++] = row;
        }
    }
    gCachedViews = [c.arrangedSubviews copy];
}

#pragma mark - 首行对齐 / 分隔线 / 转圈 / 高度

// 只做换位，不新增不删除（清单与容器都换，保证两者顺序一致）
static void alignSleep(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);

    if (items.count > 1 && !isSleepEntry(items.firstObject)) {
        for (NSUInteger j = 1; j < items.count; j++) {
            if (!isSleepEntry(items[j])) continue;
            id o = items[j];
            [items removeObjectAtIndex:j];
            [items insertObject:o atIndex:0];
            break;
        }
    }

    if (c.arrangedSubviews.count > 1
        && !isSleepEntry(menuItemOfView(c.arrangedSubviews.firstObject))) {
        for (NSUInteger j = 1; j < c.arrangedSubviews.count; j++) {
            if (!isSleepEntry(menuItemOfView(c.arrangedSubviews[j]))) continue;
            UIView *v = c.arrangedSubviews[j];
            [c removeArrangedSubview:v];
            [c insertArrangedSubview:v atIndex:0];
            break;
        }
    }
}

// 分隔线画在"下一条目的顶部"，所以每一行都要过一遍
static void revealSeparators(id self) {
    UIStackView *c = menuContainer(self);
    if (!c) return;
    for (UIView *v in c.arrangedSubviews) {
        for (UIView *sv in v.subviews) {
            if (sv.frame.size.height > 1.0) continue;
            if ([sv isKindOfClass:[UILabel class]]) continue;
            if ([sv isKindOfClass:[UIImageView class]]) continue;
            if ([sv isKindOfClass:[UIActivityIndicatorView class]]) continue;
            sv.hidden = NO;
        }
    }
}

// 占位转圈是控制中心的，留着就会一直转
static void hideSpinnerIn(UIView *view) {
    if (!view) return;
    for (UIView *v in view.subviews) {
        if ([v isKindOfClass:[UIActivityIndicatorView class]]) {
            [(UIActivityIndicatorView *)v stopAnimating];
            v.hidden = YES;
            continue;
        }
        hideSpinnerIn(v);
    }
}

static void hideSpinner(id self) {
    hideSpinnerIn(((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view)));
}

// _visibleMenuItems 决定控制中心按几行算展开高度；为 0 时胶囊只剩头部高度
static void syncVisibleMenuItems(id self) {
    NSMutableArray *items = menuItems(self);
    if (!items) return;

    Ivar iv = class_getInstanceVariable(object_getClass(self), "_visibleMenuItems");
    if (!iv) return;

    // 仅标量数值 ivar 按其类型编码的真实宽度读写：int/bool/float 等窄类型
    // 若一律按 double* 写 8 字节会踩相邻 ivar。未知类型（含位域 "bN"、
    // 对象、结构体、指针）一律不写。标量编码恰为单字符，故要求 type[1]=='\0'。
    const char *type = ivar_getTypeEncoding(iv);
    if (!type || !type[0] || type[1] != '\0') return;

    char *base = (char *)((__bridge void *)self) + ivar_getOffset(iv);
    NSUInteger count = items.count;

    switch (type[0]) {
        case 'c': { signed char *p = (signed char *)base;
                    if (*p != (signed char)count) { *p = (signed char)count; } break; }
        case 'C': { unsigned char *p = (unsigned char *)base;
                    if (*p != (unsigned char)count) { *p = (unsigned char)count; } break; }
        case 'B': { unsigned char *p = (unsigned char *)base;   // 按字节读写，避免 _Bool 非法表示的 UB
                    unsigned char want = (unsigned char)(count != 0);
                    if (*p != want) { *p = want; } break; }
        case 's': { short *p = (short *)base;
                    if (*p != (short)count) { *p = (short)count; } break; }
        case 'S': { unsigned short *p = (unsigned short *)base;
                    if (*p != (unsigned short)count) { *p = (unsigned short)count; } break; }
        case 'i': { int *p = (int *)base;
                    if (*p != (int)count) { *p = (int)count; } break; }
        case 'I': { unsigned int *p = (unsigned int *)base;
                    if (*p != (unsigned int)count) { *p = (unsigned int)count; } break; }
        case 'l': { long *p = (long *)base;
                    if (*p != (long)count) { *p = (long)count; } break; }
        case 'L': { unsigned long *p = (unsigned long *)base;
                    if (*p != (unsigned long)count) { *p = (unsigned long)count; } break; }
        case 'q': { long long *p = (long long *)base;
                    if (*p != (long long)count) { *p = (long long)count; } break; }
        case 'Q': { unsigned long long *p = (unsigned long long *)base;
                    if (*p != (unsigned long long)count) { *p = (unsigned long long)count; } break; }
        case 'f': { float *p = (float *)base;
                    if (fabsf(*p - (float)count) >= 0.01f) { *p = (float)count; } break; }
        case 'd': { double *p = (double *)base;
                    if (fabs(*p - (double)count) >= 0.01) { *p = (double)count; } break; }
        default:  return;   // 未知类型不写
    }
}

static void updateContentHeight(id self) {
    UIStackView *c = menuContainer(self);
    if (!c || c.frame.size.height <= 1) return;

    CGFloat want = kHeaderHeight + c.frame.size.height;
    CGSize cur = ((CGSize(*)(id, SEL))objc_msgSend)(self, @selector(preferredContentSize));
    if (fabs(want - cur.height) < 0.5) return;

    ((void(*)(id, SEL, CGSize))objc_msgSend)(self, @selector(setPreferredContentSize:),
                                            CGSizeMake(cur.width, want));
    SEL upd = sel_registerName("setNeedsUpdateOfPreferredContentSize");
    if ([self respondsToSelector:upd]) { ((void(*)(id, SEL))objc_msgSend)(self, upd); }
}

#pragma mark - 加条目

static void addAction(id self, NSString *title, UIImage *glyph, id handler) {
    ((void(*)(id, SEL, NSString *, UIImage *, id))objc_msgSend)(
        self, sel_registerName("addActionWithTitle:glyph:handler:"), title, glyph, handler);
}

static void addSleepItem(id self) {
    addAction(self, kSleepTitle, [UIImage systemImageNamed:@"moon.zzz.fill"], ^{
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR("lilliana.reverie.external"),
                                             NULL, NULL, TRUE);
    });
}

// 补「休眠」并保证在第一行（不产生重复条目）
static void ensureSleepFirst(id self) {
    if (!menuReady(self)) return;
    if (sleepItemIn(self) == nil) { addSleepItem(self); }
    syncVisibleMenuItems(self);
    [UIView performWithoutAnimation:^{
        alignSleep(self);
        revealSeparators(self);
    }];
    hideSpinner(self);
}

#pragma mark - 从缓存重建（清单被控制中心清空时走这里）

static BOOL rebuildRowsFromCache(id self) {
    if (gRowCount <= 0) return NO;
    for (int i = 0; i < gRowCount; i++) {
        MSIRow row = gRows[i];
        UIImage *glyph = row.glyph;
        if (!glyph && i < (int)gCachedViews.count) {
            glyph = glyphInView(gCachedViews[i]);   // glyph 为 nil 会走无图标版式（文字居中）
        }
        addAction(self, row.title, glyph, row.handler);
    }
    return YES;
}

static BOOL restoreMenu(id self) {
    NSMutableArray *items = menuItems(self);
    UIStackView *c = menuContainer(self);
    if (!items || !c || gRowCount == 0) return NO;
    if (items.count > 0 || c.arrangedSubviews.count > 0) return NO;   // 只在真正空的时候还原
    if (!rebuildRowsFromCache(self)) return NO;

    syncVisibleMenuItems(self);
    [UIView performWithoutAnimation:^{
        alignSleep(self);
        revealSeparators(self);
        updateContentHeight(self);
    }];
    [c setNeedsLayout];
    hideSpinner(self);
    return YES;
}

// 三个时机共用：非空只补休眠，空清单先缓存重建，其余交回"首次建条"的路径。
// inPopulate 表示当前就在 populate 这一层（首次建条只能由它做）。
static void ensureMenu(id self, BOOL inPopulate, void (*orig)(id, SEL), SEL _cmd) {
    NSMutableArray *items = menuItems(self);
    if (!items || menuContainer(self) == nil) {
        if (orig) { orig(self, _cmd); }
        return;
    }

    if (items.count > 0) {
        ensureSleepFirst(self);   // 原实现会再追加 6 条叠成 13 条 —— 绝不追加
        cacheMenu(self);
        return;
    }

    // 空清单：先用缓存整套重建（同一实例原实现只建一次，再调只返回 0 条）
    if (restoreMenu(self)) { return; }

    if (inPopulate) {
        // 真正的首次：先加休眠，再让原实现追加 6 条 → 7 条、休眠第一行
        addSleepItem(self);
        if (orig) { orig(self, _cmd); }
        ensureSleepFirst(self);
        cacheMenu(self);
    } else {
        // 原样转发给 populate（休眠由它加），自己不要再加，否则会把首次建条挡掉
        ((void(*)(id, SEL))objc_msgSend)(self, sel_registerName("populateActions"));
    }
}

#pragma mark - hook

static void hw_populate(id self, SEL _cmd) {
    @try {
        ensureMenu(self, YES, orig_populate, _cmd);
    } @catch (id e) {}
}

static void hw_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) { orig_viewWillAppear(self, _cmd, animated); }
    @try {
        ensureMenu(self, NO, NULL, _cmd);
    } @catch (id e) {}
}

static void hw_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) { orig_viewDidAppear(self, _cmd, animated); }
    @try {
        // 缓存时机由 ensureMenu 内部（非空/首次 populate 分支）与 viewDidDisappear 兜底覆盖，此处不再重复抽取。
        ensureMenu(self, NO, NULL, _cmd);
    } @catch (id e) {}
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
    if (!m) return;
    if (origOut && *origOut == NULL) { *origOut = (void *)method_getImplementation(m); }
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
            if (++retries > 40) { return; }   // 等 20 秒仍无此类就放弃
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
            return;
        }
        swizzleOwn(cls, sel_registerName("populateActions"), (IMP)hw_populate, (void **)&orig_populate);
        swizzleOwn(cls, @selector(viewWillAppear:), (IMP)hw_viewWillAppear, (void **)&orig_viewWillAppear);
        swizzleOwn(cls, @selector(viewDidAppear:), (IMP)hw_viewDidAppear, (void **)&orig_viewDidAppear);
        swizzleOwn(cls, @selector(viewDidDisappear:), (IMP)hw_viewDidDisappear, (void **)&orig_viewDidDisappear);
    } @catch (id e) {}
}

__attribute__((constructor)) static void MenuSleepInjectInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ swizzleWhenReady(); });
}
