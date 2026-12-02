#import "VirtualDisplayBridge.h"
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>

// Runtime-discovered Objective-C interfaces; not linked as public SDK classes.
@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic) unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, strong) dispatch_queue_t queue;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) unsigned int hiDPI;
@property(nonatomic, copy) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(nonatomic, readonly) CGDirectDisplayID displayID;
@end

typedef CGError (*FCConfigureEnabled)(CGDisplayConfigRef, CGDirectDisplayID, bool);

@implementation VirtualDisplayBridge {
    CGVirtualDisplay *_display;
    uint32_t _logicalWidth, _logicalHeight;
    BOOL _hiDPI;
    NSMutableArray<NSDictionary *> *_savedScreens;
    FCConfigureEnabled _setEnabled;
    BOOL _physicalDisplaysDisabled;
}
- (instancetype)init {
    if ((self = [super init])) {
        _savedScreens = [NSMutableArray array];
        _setEnabled = (FCConfigureEnabled)dlsym(RTLD_DEFAULT, "CGSConfigureDisplayEnabled");
    }
    return self;
}
- (BOOL)available {
    return NSClassFromString(@"CGVirtualDisplay") && NSClassFromString(@"CGVirtualDisplayDescriptor") &&
           NSClassFromString(@"CGVirtualDisplayMode") && NSClassFromString(@"CGVirtualDisplaySettings");
}
- (BOOL)physicalControlAvailable { return _setEnabled != nullptr; }
- (uint32_t)displayID { return _display ? _display.displayID : 0; }
- (BOOL)physicalDisplaysDisabled { return _physicalDisplaysDisabled; }
- (NSString *)createWidth:(uint32_t)width height:(uint32_t)height hiDPI:(BOOL)hiDPI {
    if (![self available]) return @"当前系统没有可用的虚拟显示接口。";
    if (width < 640 || width > 2048 || height < 480 || height > 1536) return @"虚拟显示尺寸超出支持范围。";
    @try {
        if (!_display) {
            CGVirtualDisplayDescriptor *descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
            descriptor.name = @"ForConnection Remote Desktop";
            descriptor.maxPixelsWide = 4096; descriptor.maxPixelsHigh = 3072;
            descriptor.sizeInMillimeters = CGSizeMake(320, 240);
            descriptor.redPrimary = CGPointMake(.64, .33); descriptor.greenPrimary = CGPointMake(.30, .60);
            descriptor.bluePrimary = CGPointMake(.15, .06); descriptor.whitePoint = CGPointMake(.3127, .3290);
            descriptor.vendorID = 0x4643; descriptor.productID = 1; descriptor.serialNum = 1;
            descriptor.queue = dispatch_get_main_queue();
            _display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
            if (!_display) return @"macOS 拒绝创建虚拟显示器。";
        }
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        CGVirtualDisplayMode *logical = [[modeClass alloc] initWithWidth:width height:height refreshRate:60];
        CGVirtualDisplaySettings *settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
        settings.hiDPI = hiDPI ? 1 : 0;
        if (hiDPI) {
            CGVirtualDisplayMode *backing = [[modeClass alloc] initWithWidth:width * 2 height:height * 2 refreshRate:60];
            settings.modes = @[backing, logical];
        } else {
            settings.modes = @[logical];
        }
        if (![_display applySettings:settings]) return @"macOS 拒绝应用虚拟显示模式。";
        _logicalWidth = width; _logicalHeight = height; _hiDPI = hiDPI;
        return nil;
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"虚拟显示接口不兼容：%@", exception.name];
    }
}
- (NSString *)ensureRequestedMode {
    CGDirectDisplayID screen = self.displayID;
    if (!screen || !CGDisplayIsOnline(screen)) return @"虚拟显示器尚未就绪。";
    const size_t scale = _hiDPI ? 2 : 1;
    auto matches = [&](CGDisplayModeRef mode) {
        return mode && CGDisplayModeGetWidth(mode) == _logicalWidth && CGDisplayModeGetHeight(mode) == _logicalHeight &&
               CGDisplayModeGetPixelWidth(mode) == _logicalWidth * scale && CGDisplayModeGetPixelHeight(mode) == _logicalHeight * scale;
    };
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(screen);
    BOOL applied = matches(current);
    if (current) CGDisplayModeRelease(current);
    if (applied) return nil;
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(screen, (__bridge CFDictionaryRef)options));
    for (id entry in modes) {
        CGDisplayModeRef mode = (__bridge CGDisplayModeRef)entry;
        if (matches(mode) && CGDisplaySetDisplayMode(screen, mode, nullptr) == kCGErrorSuccess) return nil;
    }
    return @"macOS 未提供请求的虚拟桌面分辨率。";
}
- (NSString *)deactivatePhysicalDisplays {
    if (_physicalDisplaysDisabled) return nil;
    if (!_setEnabled || !_display || !CGDisplayIsOnline(_display.displayID)) return @"无法安全关闭实体显示：虚拟屏或接口不可用。";
    CGDirectDisplayID displays[32]; uint32_t count = 0;
    if (CGGetOnlineDisplayList(32, displays, &count) != kCGErrorSuccess) return @"无法读取显示布局。";
    [_savedScreens removeAllObjects];
    for (uint32_t i = 0; i < count; ++i) {
        if (displays[i] == _display.displayID) continue;
        CGRect bounds = CGDisplayBounds(displays[i]);
        NSMutableDictionary *record = [@{@"id": @(displays[i]), @"x": @(bounds.origin.x), @"y": @(bounds.origin.y), @"mirror": @(CGDisplayMirrorsDisplay(displays[i]))} mutableCopy];
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displays[i]);
        if (mode) record[@"mode"] = CFBridgingRelease(mode);
        [_savedScreens addObject:record];
    }
    CGDisplayConfigRef config = nullptr;
    if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) return @"无法开始显示配置。";
    CGError result = CGConfigureDisplayOrigin(config, _display.displayID, 0, 0);
    for (NSDictionary *screen in _savedScreens) {
        if (result == kCGErrorSuccess) result = _setEnabled(config, [screen[@"id"] unsignedIntValue], false);
    }
    if (result != kCGErrorSuccess) { CGCancelDisplayConfiguration(config); return @"实体显示停用失败，已取消配置。"; }
    // App-only changes are automatically reverted by WindowServer if this process exits.
    result = CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
    if (result != kCGErrorSuccess) { [self restorePhysicalDisplays]; return @"显示配置未生效。"; }
    _physicalDisplaysDisabled = YES;
    return nil;
}
- (NSString *)restorePhysicalDisplays {
    if (_savedScreens.count == 0) { _physicalDisplaysDisabled = NO; return nil; }
    if (!_setEnabled) return @"显示恢复接口不可用。";
    CGDisplayConfigRef config = nullptr;
    if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) return @"无法开始恢复显示。";
    BOOL failed = NO;
    for (NSDictionary *screen in _savedScreens) {
        CGDirectDisplayID display = [screen[@"id"] unsignedIntValue];
        if (_setEnabled(config, display, true) != kCGErrorSuccess) { failed = YES; continue; }
        if (screen[@"mode"] && CGConfigureDisplayWithDisplayMode(config, display, (__bridge CGDisplayModeRef)screen[@"mode"], nullptr) != kCGErrorSuccess) failed = YES;
        if (CGConfigureDisplayOrigin(config, display, [screen[@"x"] intValue], [screen[@"y"] intValue]) != kCGErrorSuccess) failed = YES;
        if (CGConfigureDisplayMirrorOfDisplay(config, display, [screen[@"mirror"] unsignedIntValue]) != kCGErrorSuccess) failed = YES;
    }
    if (_display) CGConfigureDisplayOrigin(config, _display.displayID, 4096, 0);
    CGError result = CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
    if (result != kCGErrorSuccess || failed) return @"部分实体显示未能恢复，请重新连接显示线或退出主机应用。";
    _physicalDisplaysDisabled = NO;
    [_savedScreens removeAllObjects];
    return nil;
}
- (void)destroy { [self restorePhysicalDisplays]; _display = nil; }
- (void)dealloc { [self restorePhysicalDisplays]; }
@end
