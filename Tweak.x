#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kZoneSuite          = @"com.iosdump.zoneprefs";
static NSString *const kZoneReload         = @"com.iosdump.zoneprefs/ReloadPrefs";
static NSString *const kZonePlist          = @"/var/mobile/Library/Preferences/com.iosdump.zoneprefs.plist";
static NSString *const kZoneMediaFallback   = @"/var/mobile/Library/Preferences/com.iosdump.zone.media/Wallpapers";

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
static Class ButtonModuleClass(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gBtnModuleCls = objc_getClass("CCUIButtonModuleView"); });
    return gBtnModuleCls;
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

#pragma mark - 身份判定（只读）

static id zone_ivar(id obj, const char *name) {
    @try {
        if (!obj) return nil;
        Class c = [obj class];
        while (c) {
            Ivar iv = class_getInstanceVariable(c, name);
            if (iv) {
                const char *type = ivar_getTypeEncoding(iv);
                if (!type || type[0] != '@') return nil;
                return object_getIvar(obj, iv);
            }
            c = class_getSuperclass(c);
        }
    } @catch (...) { return nil; }
    return nil;
}

static UIViewController *zone_responderController(id v) {
    id r = [v nextResponder];
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = [r nextResponder];
    }
    return nil;
}

// 窄命中：只认 Zone 实体前缀（module/contentVC/ident/VC 类名任一），
// 不宽泛匹配 "zone"，避免误碰 TimeZone / CKRecordZone 等无关类。
static BOOL zone_nameHit(NSString *s) {
    if (!s) return NO;
    NSString *l = s.lowercaseString;
    return [l containsString:@"zonecc"] || [l containsString:@"zonevideo"] ||
           [l containsString:@"zonepackage"] || [l containsString:@"zonecall"] ||
           [l containsString:@"zonerender"] || [l containsString:@"zoneengine"];
}

// 沿 responder 链判定当前对象所属模块是否 Zone（只读，不读未校验类型的 ivar）
static BOOL zone_moduleIsZone(id responder) {
    @try {
        id r = responder;
        while (r) {
            if ([r isKindOfClass:[UIViewController class]]) {
                if (zone_nameHit(NSStringFromClass([r class]))) return YES;
                id cm = zone_ivar(r, "_contentModule");
                id m = zone_ivar(r, "_module");
                if (cm && zone_nameHit(NSStringFromClass([cm class]))) return YES;
                if (m && zone_nameHit(NSStringFromClass([m class]))) return YES;
            }
            r = [r nextResponder];
        }
    } @catch (...) {}
    return NO;
}

static UIView *zone_rootView(id self) {
    @try {
        if ([self isKindOfClass:[UIViewController class]]) return ((UIViewController *)self).view;
        if ([self isKindOfClass:[UIView class]]) return (UIView *)self;
        UIViewController *ctl = zone_responderController(self);
        return ctl.view;
    } @catch (...) {}
    return nil;
}

#pragma mark - 原生入口 Hook（不依赖自建手势）

static IMP origZoneTap = NULL;
static IMP origZoneTb = NULL;
static BOOL gTapHooked = NO;
static BOOL gTbHooked = NO;
static BOOL gInZoneTap = NO;

// 触摸计时：buttonTapped 到来时回查距 began 的 elapsed 区分单击/长按。
// 真机实测：单击 held≈0.04s，长按 held≈0.6~1.25s，0.30s 阈值稳稳分开。
static CFAbsoluteTime gTouchBeganAt = 0;
#define ZONE_LONGPRESS_ELAPSED 0.30

static void zone_tb_hook(id self, SEL _cmd, NSSet *touches, UIEvent *e) {
    if (origZoneTb) ((void (*)(id, SEL, NSSet *, UIEvent *))origZoneTb)(self, _cmd, touches, e);
    @try {
        if (!zone_moduleIsZone(self)) return;
        gTouchBeganAt = CFAbsoluteTimeGetCurrent();
    } @catch (...) {}
}

// 单击跑三态循环；长按（elapsed≥阈值）激活态切壁纸包，不跑三态。
// 原生 toggle 会回写 VideoModeEnabled，与补丁三态冲突，故 Zone 命中时不调 orig。
static void zone_buttonTapped_hook(id self, SEL _cmd, id a, id b) {
    if (!zone_moduleIsZone(self)) {
        if (origZoneTap) ((void (*)(id, SEL, id, id))origZoneTap)(self, _cmd, a, b);
        return;
    }
    if (gInZoneTap) return;
    gInZoneTap = YES;
    @try {
        ZoneState zs = zone_state();
        double elapsed = gTouchBeganAt > 0 ? CFAbsoluteTimeGetCurrent() - gTouchBeganAt : 0;
        if (elapsed >= ZONE_LONGPRESS_ELAPSED) {
            if (zs != ZoneStateOff) {   // 关闭态（壁纸未显示）不切包
                NSString *p = zone_nextPath();
                if (p) zone_applyPath(p);
            }
        } else {
            zone_cycleTap();
            zone_refreshButtonView(zone_rootView(self));
        }
    } @catch (...) {}
    gInZoneTap = NO;
}

static void zone_installEntryHooks(void) {
    @try {
        if (!gTapHooked) {
            Class c = objc_getClass("CCUIToggleViewController");
            Method m = c ? class_getInstanceMethod(c, @selector(buttonTapped:forEvent:)) : NULL;
            if (m) {
                origZoneTap = method_getImplementation(m);
                class_replaceMethod(c, @selector(buttonTapped:forEvent:),
                                    (IMP)zone_buttonTapped_hook, method_getTypeEncoding(m));
                gTapHooked = YES;
            }
        }
        if (!gTbHooked) {
            Class c = objc_getClass("CCUIButtonModuleView");
            Method mb = c ? class_getInstanceMethod(c, @selector(touchesBegan:withEvent:)) : NULL;
            if (mb) {
                origZoneTb = method_getImplementation(mb);
                class_replaceMethod(c, @selector(touchesBegan:withEvent:),
                                    (IMP)zone_tb_hook, method_getTypeEncoding(mb));
                gTbHooked = YES;
            }
        }
    } @catch (...) {}
}

__attribute__((constructor)) static void zone_init(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        zone_tryHookModule();
        zone_installEntryHooks();
        // 有限次兜底：覆盖模块/控制器晚加载；不常驻轮询。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ zone_tryHookModule(); zone_installEntryHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ zone_tryHookModule(); zone_installEntryHooks(); });
    });
}
