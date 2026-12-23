#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSString *const kZoneSuite          = @"com.iosdump.zoneprefs";
static NSString *const kZoneReload         = @"com.iosdump.zoneprefs/ReloadPrefs";
static NSString *const kZonePlist          = @"/var/mobile/Library/Preferences/com.iosdump.zoneprefs.plist";
static NSString *const kZoneMediaFallback   = @"/var/mobile/Library/Preferences/com.iosdump.zone.media/Wallpapers";
static const void *kGestureAssocKey = &kGestureAssocKey;

static id zone_ivar(id obj, const char *name);
static UIViewController *zone_responderController(id v);
static void zone_refreshButtonView(UIView *v);

#pragma mark - 偏好读写

static CFStringRef zone_suite_cf(void) {
    return CFStringCreateWithCString(NULL, kZoneSuite.UTF8String, kCFStringEncodingUTF8);
}

static NSString *zone_currentPath(void) {
    NSString *s = nil;
    CFStringRef suite = zone_suite_cf();
    CFTypeRef v = CFPreferencesCopyAppValue(CFSTR("ZonePath"), suite);
    CFRelease(suite);
    if (v) {
        if (CFGetTypeID(v) == CFStringGetTypeID()) { s = (__bridge_transfer NSString *)v; }
        else { CFRelease(v); }
    }
    return s;
}

// 布尔偏好短时缓存：按钮状态/图标回调不每帧同步读 CFPreferences；
// 写盘后由 zone_setBool 失效。
static NSMutableDictionary *gPrefCache = nil;
static CFAbsoluteTime gPrefAt = 0;
static bool zone_prefBool(NSString *key) {
    bool r = false;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gPrefCache && now - gPrefAt < 0.5) {
        NSNumber *cached = gPrefCache[key];
        if (cached) return cached.boolValue;
    }
    CFStringRef suite = zone_suite_cf();
    CFPreferencesAppSynchronize(suite);
    CFTypeRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, suite);
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) { r = CFBooleanGetValue((CFBooleanRef)v); }
        CFRelease(v);
    }
    CFRelease(suite);
    if (!gPrefCache) gPrefCache = [NSMutableDictionary dictionary];
    gPrefCache[key] = @(r);
    gPrefAt = now;
    return r;
}

static void zone_syncPlist(NSString *key, id value) {
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:kZonePlist] ?: [NSMutableDictionary dictionary];
    dict[key] = value;
    [dict writeToFile:kZonePlist atomically:YES];
}

static void zone_postReload(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                          (__bridge CFStringRef)kZoneReload, NULL, NULL, false);
}

static void zone_setBool(NSString *key, bool val) {
    CFStringRef suite = zone_suite_cf();
    CFPreferencesSetAppValue((__bridge CFStringRef)key, val ? kCFBooleanTrue : kCFBooleanFalse, suite);
    CFPreferencesAppSynchronize(suite);
    CFRelease(suite);
    zone_syncPlist(key, @(val));
    zone_postReload();
    gPrefCache = nil;   // 写盘后失效偏好缓存，下次读到新值
    gPrefAt = 0;
}

static void zone_applyPath(NSString *path) {
    CFStringRef suite = zone_suite_cf();
    CFPreferencesSetAppValue(CFSTR("ZonePath"), (__bridge CFTypeRef)path, suite);
    CFPreferencesAppSynchronize(suite);
    CFRelease(suite);
    zone_syncPlist(@"ZonePath", path);
    zone_postReload();
}

static NSString *zone_nextPath(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *cur = zone_currentPath();
    NSString *dir = cur ? [cur stringByDeletingLastPathComponent] : nil;
    BOOL isDir = NO;
    if (!dir || ![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
        dir = kZoneMediaFallback;
    }

    NSArray *entries = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray *dirs = [NSMutableArray array];
    for (NSString *n in entries) {
        if ([n hasPrefix:@"."]) continue;
        NSString *p = [dir stringByAppendingPathComponent:n];
        BOOL d = NO;
        if ([fm fileExistsAtPath:p isDirectory:&d] && d) [dirs addObject:n];
    }
    [dirs sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    if (dirs.count == 0) return nil;

    NSString *curName = [cur lastPathComponent] ?: @"";
    NSUInteger idx = [dirs indexOfObject:curName];
    NSUInteger next = (idx == NSNotFound) ? 0 : ((idx + 1) % dirs.count);
    return [dir stringByAppendingPathComponent:dirs[next]];
}

#pragma mark - 三态状态机

// 静态 -> 视频 -> 关闭 -> 静态
typedef NS_ENUM(NSInteger, ZoneState) {
    ZoneStateStatic = 0,
    ZoneStateVideo  = 1,
    ZoneStateOff    = 2
};

static ZoneState zone_state(void) {
    if (!zone_prefBool(@"Enabled")) return ZoneStateOff;
    return zone_prefBool(@"VideoModeEnabled") ? ZoneStateVideo : ZoneStateStatic;
}

static void zone_cycleTap(void) {
    ZoneState s = zone_state();
    bool en = false, vid = false;
    if (s == ZoneStateStatic)     { en = true;  vid = true;  } // 静态 -> 视频
    else if (s == ZoneStateVideo) { en = false; vid = false; } // 视频 -> 关闭
    else                          { en = true;  vid = false; } // 关闭 -> 静态
    zone_setBool(@"Enabled", en);
    zone_setBool(@"VideoModeEnabled", vid);
}

#pragma mark - 手势处理

@interface ZoneGestureHandler : NSObject
+ (instancetype)shared;
- (void)handleTap:(UITapGestureRecognizer *)g;
- (void)handleLongPress:(UILongPressGestureRecognizer *)g;
@end

@implementation ZoneGestureHandler
+ (instancetype)shared {
    static ZoneGestureHandler *s;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [self new]; });
    return s;
}

- (void)refreshModuleForView:(UIView *)v {
    @try {
        UIViewController *ctl = zone_responderController(v);
        id module = ctl ? zone_ivar(ctl, "_contentModule") : nil;
        id contentVC = ctl ? zone_ivar(ctl, "_contentViewController") : nil;
        if (contentVC) {
            if ([contentVC respondsToSelector:@selector(refreshState)]) {
                [contentVC performSelector:@selector(refreshState)];
            }
            if ([contentVC respondsToSelector:@selector(reconfigureView)]) {
                [contentVC performSelector:@selector(reconfigureView)];
            }
        } else if (module && [module respondsToSelector:@selector(refreshState)]) {
            [module performSelector:@selector(refreshState)];
        }
        zone_refreshButtonView(v);
    } @catch (...) {}
}

- (void)handleTap:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;
    @try {
        zone_cycleTap();
        [self refreshModuleForView:g.view];
    } @catch (...) {}
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (zone_state() != ZoneStateStatic) return; // 仅静态状态下长按切包
    @try {
        NSString *p = zone_nextPath();
        if (p) zone_applyPath(p);
    } @catch (...) {}
}
@end

#pragma mark - 模块图标 Hook

static BOOL gIconHooked = NO;

// 高亮只看总开关：静态/视频(Enabled=YES)都高亮，关闭(NO)不亮
static BOOL zone_hook_isSelected(id self, SEL _cmd) {
    return zone_prefBool(@"Enabled");
}

// 直接用系统 API 造 SF Symbol，不复用原包私有取图方法（arm64e 下 performSelector 调原 imp 不稳、易返回空）。
// 符号图按名缓存，避免按钮状态切换时重复离屏重绘。
static UIImage *zone_symbolImage(NSString *name) {
    if (!name) return nil;
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    UIImage *cached = cache[name];
    if (cached) return cached;

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:26.0
                                                        weight:UIImageSymbolWeightMedium];
    UIImage *icon = [UIImage systemImageNamed:name withConfiguration:cfg];
    if (!icon) return nil;

    // 复刻原包 centeredImageWithSymbolName:：50x50 画布内把符号居中绘制，再转模板色
    CGSize canvas = CGSizeMake(50.0, 50.0);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:canvas];
    UIImage *centered = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
        CGSize isz = icon.size;
        CGRect rect = CGRectMake((canvas.width - isz.width) / 2.0,
                                 (canvas.height - isz.height) / 2.0,
                                 isz.width, isz.height);
        [icon drawInRect:rect];
    }];
    centered = [centered imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    cache[name] = centered;
    return centered;
}

// 视频态胶片 film.fill；静态/关闭态手型 hand.tap
static NSString *zone_glyphName(void) {
    return zone_prefBool(@"VideoModeEnabled") ? @"film.fill" : @"hand.tap";
}

static UIImage *zone_hook_glyph(id self, SEL _cmd) {
    return zone_symbolImage(zone_glyphName());
}

static Class gBtnModuleCls = Nil;
static Class gContainerCls = Nil;
static Class ButtonModuleClass(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gBtnModuleCls = objc_getClass("CCUIButtonModuleView"); });
    return gBtnModuleCls;
}
static Class ContainerClass(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gContainerCls = objc_getClass("CCUIContentModuleContainerView"); });
    return gContainerCls;
}

static void zone_tryHookModule(void) {
    @try {
        if (gIconHooked) return;
        Class cls = objc_getClass("ZoneCCModule");
        if (!cls) return;
        Method ms = class_getInstanceMethod(cls, @selector(isSelected));
        if (ms) method_setImplementation(ms, (IMP)zone_hook_isSelected);
        Method mi = class_getInstanceMethod(cls, @selector(iconGlyph));
        if (mi) method_setImplementation(mi, (IMP)zone_hook_glyph);
        Method mg = class_getInstanceMethod(cls, @selector(selectedIconGlyph));
        if (mg) method_setImplementation(mg, (IMP)zone_hook_glyph);
        gIconHooked = YES;
    } @catch (...) {}
}

// 用按钮真实 setter 同步普通图/选中图/选中态
static void zone_applyButtonState(id btn) {
    @try {
        BOOL on = zone_prefBool(@"Enabled");
        UIImage *g = zone_symbolImage(zone_glyphName());
        if (g && [btn respondsToSelector:@selector(setGlyphImage:)]) {
            [btn performSelector:@selector(setGlyphImage:) withObject:g];
        }
        if (g && [btn respondsToSelector:@selector(setSelectedGlyphImage:)]) {
            [btn performSelector:@selector(setSelectedGlyphImage:) withObject:g];
        }
        if ([btn respondsToSelector:@selector(setSelected:)]) {
            [btn setValue:@(on) forKey:@"selected"];
        }
    } @catch (...) {}
}

// 递归找 CCUIButtonModuleView 并按当前状态同步
static void zone_refreshButtonView(UIView *v) {
    @try {
        if ([v class] == ButtonModuleClass()) {
            zone_applyButtonState(v);
        }
        for (UIView *s in v.subviews) zone_refreshButtonView(s);
    } @catch (...) {}
}

#pragma mark - 视图扫描

static id zone_ivar(id obj, const char *name) {
    @try {
        if (!obj) return nil;
        Ivar iv = class_getInstanceVariable([obj class], name);
        if (!iv) return nil;
        const char *type = ivar_getTypeEncoding(iv);
        if (!type || type[0] != '@') return nil;
        return object_getIvar(obj, iv);
    } @catch (...) { return nil; }
}

static UIViewController *zone_responderController(id v) {
    id r = [v nextResponder];
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = [r nextResponder];
    }
    return nil;
}

static void zone_inspectContainer(UIView *v) {
    NSString *ident = zone_ivar(v, "_moduleIdentifier");
    UIViewController *ctl = zone_responderController(v);
    id contentModule = ctl ? zone_ivar(ctl, "_contentModule") : nil;
    NSString *modClass = contentModule ? NSStringFromClass([contentModule class]) : @"-";

    BOOL hit = NO;
    if (contentModule && [modClass localizedCaseInsensitiveContainsString:@"ZoneCC"]) hit = YES;
    if (ident && [ident localizedCaseInsensitiveContainsString:@"zonecc"]) hit = YES;
    if (!hit) return;
    if (objc_getAssociatedObject(v, kGestureAssocKey)) return;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:[ZoneGestureHandler shared] action:@selector(handleTap:)];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:[ZoneGestureHandler shared] action:@selector(handleLongPress:)];
    lp.minimumPressDuration = 0.5;
    lp.allowableMovement = 10;

    objc_setAssociatedObject(v, kGestureAssocKey, @(YES), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [v addGestureRecognizer:tap];
    [v addGestureRecognizer:lp];
}

static void zone_attach(void) {
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        NSArray *wins = app.windows ?: @[];
        for (UIWindow *w in wins) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
            while (stack.count) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v class] == ContainerClass()) {
                    zone_inspectContainer(v);
                }
                for (UIView *s in v.subviews) [stack addObject:s];
            }
        }
    } @catch (...) {}
}

// 事件驱动补扫：视图进层级时触发；0.5s 节流，挂载标记去重，不重复挂手势。
static NSTimeInterval gLastAttach = 0;
static IMP g_o_didMove = NULL;

static void zone_attachThrottled(void) {
    NSTimeInterval now = CACurrentMediaTime();
    if (gLastAttach != 0 && now - gLastAttach < 0.5) return;
    gLastAttach = now;
    zone_attach();
}

static void zone_didMove(id self, SEL _cmd) {
    if (g_o_didMove) ((void (*)(id, SEL))g_o_didMove)(self, _cmd);
    @try {
        if ([self window]) zone_attachThrottled();
    } @catch (...) {}
}

static void zone_installViewHook(void) {
    static BOOL done = NO;
    if (done) return;
    Class viewCls = ContainerClass();
    if (!viewCls) return;   // 容器类尚未加载，由 0.6s/1.6s 兜底回调重试挂载
    Method m = class_getInstanceMethod(viewCls, @selector(didMoveToWindow));
    if (!m) return;
    g_o_didMove = method_getImplementation(m);
    class_replaceMethod(viewCls, @selector(didMoveToWindow), (IMP)zone_didMove, method_getTypeEncoding(m));
    done = YES;
}

__attribute__((constructor)) static void zone_gesture_init(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        zone_tryHookModule();
        zone_installViewHook();
        zone_attach();
        // 有限次兜底：覆盖模块/控制器晚加载；不再常驻轮询，后续由容器 didMoveToWindow 事件补扫。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ zone_tryHookModule(); zone_installViewHook(); zone_attach(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ zone_tryHookModule(); zone_installViewHook(); zone_attach(); });
    });
}
