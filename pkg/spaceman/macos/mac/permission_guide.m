/* Floating Accessibility permission guide docked beside System Settings.
 *
 * Direct ARC `-Werror` port of oracle `native/permission_guide.m` under the
 * `spaceman_mac_*` ABI. Preserves macOS 27.0 ("Device Control and Data Access")
 * and macOS 27.3 ("System & App Protection Override" + protected_mode).
 */
#include "internal.h"
#include "overlay_draw.h"
#include "spaceman_mac_test.h"

#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    double x;
    double y;
} SmGuidePoint;

typedef struct {
    double width;
    double height;
} SmGuideSize;

typedef struct {
    double x;
    double y;
    double width;
    double height;
} SmGuideRect;

typedef struct {
    int32_t pid;
    int32_t layer;
    double alpha;
    SmGuideRect frame;
    bool is_settings_owner;
    bool is_system_prompt_owner;
    bool is_ignored_chrome;
} SmGuideWindowInfo;

typedef struct {
    bool has_settings_frame;
    SmGuideRect settings_frame;
    bool has_blocking_sheet_or_prompt;
} SmGuideWindowAnalysis;

@class SpacemanGuideDelegate;

static NSPanel *guidePanel = nil;
static SpacemanGuideDelegate *guideDelegate = nil;
static NSTimer *guideTimer = nil;
static BOOL sawSettingsWindow = NO;
static BOOL guideUserMoved = NO;
static BOOL guidePlacingProgrammatically = NO;
/* The Accessibility pane the guide points at, reopened when Settings is closed
 * under it, at most `guideReopenLimit` times before the guide gives up. */
static NSURL *guideSettingsURL = nil;
static NSUInteger guideReopens = 0;
static const NSUInteger guideReopenLimit = 2;
/* Exceeds the 2 s quit wait plus the 10 s cold-launch `pollTimer`. */
static const CFTimeInterval guideOpenTimeout = 15.0;
static CFTimeInterval guideOpenedAt = 0;
static NSView *guideTile = nil;

/* The tile flies on its own from the click in Spaceman's window to its place
 * in the guide, so the eye can follow it to System Settings. */
static NSPanel *flightPanel = nil;
static CALayer *flightLayer = nil;
static NSTimer *flightTimer = nil;
static BOOL flightHasBlur = NO;
static NSPoint flightOrigin;
static CFTimeInterval flightShownAt = 0;
static CFTimeInterval flightStartedAt = 0;
static const CGFloat flightPadding = 40;
static const CFTimeInterval flightLift = 0.18;
static const CFTimeInterval flightDuration = 0.62;
/* Settings that has not opened by then gets no flight. */
static const CFTimeInterval flightPatience = 4;

static NSString *const settingsBundleID = @"com.apple.systempreferences";
/* Bumped by every pane request or guide close, so an older request's retries
 * stand down. */
static NSUInteger settingsRequest = 0;

/* The name System Settings lists the app under. */
static NSString *sm_guide_app_name(NSURL *bundleURL) {
    if (bundleURL == nil || bundleURL.path.length == 0) {
        return @"Spaceman";
    }
    NSString *name = [[NSFileManager defaultManager] displayNameAtPath:bundleURL.path];
    if ([name.pathExtension.lowercaseString isEqualToString:@"app"]) {
        name = name.stringByDeletingPathExtension;
    }
    return name.length > 0 ? name : @"Spaceman";
}

/* macOS 27 renamed the Accessibility list to Device Control and Data Access. */
static BOOL sm_accessibility_renamed(void) {
    NSOperatingSystemVersion version = {27, 0, 0};
    return [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:version];
}

/* macOS 27.3 renamed the list again to System & App Protection Override and
 * stopped accepting tiles dragged into it; the pane adds apps with its own +
 * control instead. macOS 27.0 through 27.2 still takes the dragged tile. */
static BOOL sm_accessibility_protected(void) {
    NSOperatingSystemVersion version = {27, 3, 0};
    return [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:version];
}

static const char *sm_accessibility_list_name_cstr(void) {
    if (sm_accessibility_protected()) {
        return "System & App Protection Override";
    }
    return sm_accessibility_renamed() ? "Device Control and Data Access" : "Accessibility";
}

static BOOL sm_guide_is_dark(NSAppearance *appearance) {
    if (appearance == nil) {
        return NO;
    }
    NSAppearanceName match = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua,
        NSAppearanceNameDarkAqua,
    ]];
    return [match isEqualToString:NSAppearanceNameDarkAqua];
}

/* The app's tile as System Settings will list it: icon and name. */
static void sm_guide_draw_tile(NSRect bounds, NSImage *icon, NSString *name, BOOL dark) {
    NSBezierPath *background = [NSBezierPath bezierPathWithRoundedRect:bounds
                                                               xRadius:8
                                                               yRadius:8];
    [[NSColor colorWithWhite:(dark ? 0.18 : 0.89) alpha:1] setFill];
    [background fill];
    [[NSColor colorWithWhite:(dark ? 1 : 0) alpha:0.10] setStroke];
    background.lineWidth = 1;
    [background stroke];

    NSRect iconRect = NSMakeRect(10, 6, 32, 32);
    if (icon != nil) {
        [icon drawInRect:iconRect];
    } else {
        NSBezierPath *badge = [NSBezierPath bezierPathWithRoundedRect:iconRect
                                                              xRadius:7
                                                              yRadius:7];
        [[NSColor colorWithSRGBRed:0.22 green:0.25 blue:0.32 alpha:1.0] setFill];
        [badge fill];
        [[NSColor colorWithWhite:1.0 alpha:0.16] setStroke];
        badge.lineWidth = 1.0;
        [badge stroke];
        NSString *initial = name.length > 0 ? [[name substringToIndex:1] uppercaseString] : @"S";
        NSDictionary *badgeAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [NSColor colorWithWhite:0.92 alpha:1.0],
        };
        NSSize ts = [initial sizeWithAttributes:badgeAttrs];
        [initial drawAtPoint:NSMakePoint(
            iconRect.origin.x + (iconRect.size.width - ts.width) / 2.0,
            iconRect.origin.y + (iconRect.size.height - ts.height) / 2.0
        ) withAttributes:badgeAttrs];
    }

    NSDictionary *attributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:(dark ? 0.94 : 0.12) alpha:1],
    };
    [name drawAtPoint:NSMakePoint(52, 14) withAttributes:attributes];
}

@interface SpacemanDragView : NSView <NSDraggingSource>
@property(nonatomic, strong) NSURL *bundleURL;
@property(nonatomic, strong) NSImage *appIcon;
@property(nonatomic, copy) NSString *appName;
@property(nonatomic, strong) NSEvent *mouseDownEvent;
@property(nonatomic, assign) BOOL forceDark;
@end

@implementation SpacemanDragView

- (instancetype)initWithFrame:(NSRect)frame bundleURL:(NSURL *)bundleURL appName:(NSString *)appName {
    self = [super initWithFrame:frame];
    if (self) {
        _bundleURL = bundleURL;
        if (bundleURL != nil && bundleURL.path.length > 0) {
            _appIcon = [[NSWorkspace sharedWorkspace] iconForFile:bundleURL.path];
            _appIcon.size = NSMakeSize(32, 32);
        }
        _appName = appName.length > 0 ? [appName copy] : sm_guide_app_name(bundleURL);
    }
    return self;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.openHandCursor];
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    BOOL dark = self.forceDark || sm_guide_is_dark(self.effectiveAppearance);
    sm_guide_draw_tile(self.bounds, self.appIcon, self.appName, dark);
}

- (void)mouseDown:(NSEvent *)event {
    self.mouseDownEvent = event;
}

- (void)mouseDragged:(NSEvent *)event {
    if (self.mouseDownEvent == nil || self.bundleURL == nil) {
        return;
    }
    CGFloat dx = event.locationInWindow.x - self.mouseDownEvent.locationInWindow.x;
    CGFloat dy = event.locationInWindow.y - self.mouseDownEvent.locationInWindow.y;
    if (hypot(dx, dy) < 3) {
        return;
    }

    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:self.bundleURL];
    NSBitmapImageRep *representation = [self bitmapImageRepForCachingDisplayInRect:self.bounds];
    if (representation == nil) {
        return;
    }
    [self cacheDisplayInRect:self.bounds toBitmapImageRep:representation];
    NSImage *snapshot = [[NSImage alloc] initWithSize:self.bounds.size];
    [snapshot addRepresentation:representation];
    [item setDraggingFrame:self.bounds contents:snapshot];

    NSDraggingSession *session = [self beginDraggingSessionWithItems:@[ item ]
                                                               event:self.mouseDownEvent
                                                              source:self];
    session.animatesToStartingPositionsOnCancelOrFail = YES;
    session.draggingFormation = NSDraggingFormationNone;
    self.mouseDownEvent = nil;
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)session
        sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session;
    (void)context;
    return NSDragOperationCopy;
}

@end

@interface SpacemanGuideContentView : NSView
@property(nonatomic, assign) BOOL drawPreviewCard;
@property(nonatomic, assign) CGFloat previewCornerRadius;
@end

@implementation SpacemanGuideContentView

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (!self.drawPreviewCard) {
        return;
    }
    NSRect rect = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath *card = [NSBezierPath bezierPathWithRoundedRect:rect
                                                         xRadius:self.previewCornerRadius
                                                         yRadius:self.previewCornerRadius];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.48];
    shadow.shadowBlurRadius = 24.0;
    shadow.shadowOffset = NSMakeSize(0.0, -10.0);
    [shadow set];
    [[NSColor colorWithSRGBRed:0.12 green:0.12 blue:0.13 alpha:1.0] setFill];
    [card fill];
    [NSGraphicsContext restoreGraphicsState];

    [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.12] setStroke];
    card.lineWidth = 1.0;
    [card stroke];
}

@end

@interface SpacemanGuideLabel : NSTextField
@end

@implementation SpacemanGuideLabel

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    [self.window performWindowDragWithEvent:event];
}

@end

@interface SpacemanCloseButton : NSButton
@end

@implementation SpacemanCloseButton

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.pointingHandCursor];
}

@end

static void sm_guide_close(void);

@interface SpacemanGuideDelegate : NSObject <NSWindowDelegate>
- (void)dismissGuide:(id)sender;
@end

@implementation SpacemanGuideDelegate

- (void)windowDidMove:(NSNotification *)notification {
    (void)notification;
    if (!guidePlacingProgrammatically) {
        guideUserMoved = YES;
    }
}

- (void)dismissGuide:(id)sender {
    (void)sender;
    sm_guide_close();
}

@end

static double sm_guide_clamp(double value, double minValue, double maxValue) {
    if (minValue > maxValue) {
        return minValue;
    }
    return MIN(MAX(value, minValue), maxValue);
}

static bool sm_guide_rects_intersect(SmGuideRect a, SmGuideRect b) {
    return a.x < b.x + b.width &&
           a.x + a.width > b.x &&
           a.y < b.y + b.height &&
           a.y + a.height > b.y;
}

/* Computes the AppKit origin (bottom-left) for the floating permission guide.
 *
 * On macOS 27.3+ (`protected_mode == true`), confirmation buttons sit along the
 * bottom of System Settings and its modal sheets. Prefer placing the bar above
 * Settings, else below Settings, else near the top of `visible`; never fall
 * back to the bottom of `visible` over those buttons. */
static SmGuidePoint sm_guide_origin(
    SmGuideRect settings,
    SmGuideRect visible,
    SmGuideSize panel,
    bool protected_mode
) {
    const double edgeMargin = 8.0;
    const double protectedGap = 12.0;
    const double protectedTopFallbackMargin = 12.0;
    const double bottomAvoidHeight = 120.0;

    double minX = visible.x + edgeMargin;
    double maxX = visible.x + visible.width - panel.width - edgeMargin;
    double minY = visible.y + edgeMargin;
    double maxY = visible.y + visible.height - panel.height - edgeMargin;

    if (!protected_mode) {
        double x = (settings.x + settings.width) - panel.width - 16.0;
        double y = settings.y + 16.0;
        return (SmGuidePoint){
            .x = sm_guide_clamp(x, minX, maxX),
            .y = sm_guide_clamp(y, minY, maxY),
        };
    }

    double settingsCenterX = settings.x + settings.width / 2.0;
    double x = sm_guide_clamp(settingsCenterX - panel.width / 2.0, minX, maxX);

    double aboveY = (settings.y + settings.height) + protectedGap;
    double belowY = settings.y - panel.height - protectedGap;
    double topFallbackY = visible.y + visible.height - panel.height - protectedTopFallbackMargin;

    double y;
    if (aboveY >= minY && aboveY <= maxY) {
        y = aboveY;
    } else if (belowY >= minY && belowY <= maxY) {
        y = belowY;
    } else {
        y = sm_guide_clamp(topFallbackY, minY, maxY);
        double dangerTop = settings.y + MIN(bottomAvoidHeight, settings.height);
        if (y < dangerTop && maxY > y) {
            y = maxY;
        }
    }

    return (SmGuidePoint){ .x = x, .y = y };
}

/* Inspects a front-to-back on-screen window list to locate System Settings'
 * main window and detect any modal sheet, dialog, or system security/TCC
 * approval prompt that must never be overlapped by the floating guide. */
static SmGuideWindowAnalysis sm_guide_analyze_windows(
    const SmGuideWindowInfo *windows,
    size_t count,
    int32_t self_pid,
    int32_t modal_layer
) {
    SmGuideWindowAnalysis result = {
        .has_settings_frame = false,
        .settings_frame = {0, 0, 0, 0},
        .has_blocking_sheet_or_prompt = false,
    };
    if (windows == NULL || count == 0) {
        return result;
    }

    size_t settingsIndex = count;
    double bestArea = 0.0;
    for (size_t i = 0; i < count; i++) {
        SmGuideWindowInfo w = windows[i];
        if (!w.is_settings_owner || w.layer != 0 || w.alpha <= 0.01) {
            continue;
        }
        if (w.frame.width < 300.0 || w.frame.height < 200.0) {
            continue;
        }
        double area = w.frame.width * w.frame.height;
        if (!result.has_settings_frame || area > bestArea) {
            result.has_settings_frame = true;
            result.settings_frame = w.frame;
            settingsIndex = i;
            bestArea = area;
        }
    }

    size_t settingsVisibleWindows = 0;
    for (size_t i = 0; i < count; i++) {
        SmGuideWindowInfo w = windows[i];
        if (w.alpha <= 0.01 || w.frame.width < 100.0 || w.frame.height < 60.0) {
            continue;
        }
        if (w.is_settings_owner) {
            if (w.layer >= 0 && w.layer < 24) {
                settingsVisibleWindows += 1;
                if (w.layer > 0) {
                    result.has_blocking_sheet_or_prompt = true;
                }
            }
            continue;
        }
        if (w.is_system_prompt_owner && w.layer >= 0) {
            result.has_blocking_sheet_or_prompt = true;
            continue;
        }
        if (!result.has_settings_frame || w.is_ignored_chrome || w.pid == self_pid) {
            continue;
        }
        if (sm_guide_rects_intersect(w.frame, result.settings_frame)) {
            if (w.layer == modal_layer || (w.layer == 0 && i < settingsIndex)) {
                result.has_blocking_sheet_or_prompt = true;
            }
        }
    }

    if (settingsVisibleWindows > 1) {
        result.has_blocking_sheet_or_prompt = true;
    }

    return result;
}

static BOOL sm_is_system_prompt_owner(NSString *owner) {
    return [owner isEqualToString:@"SecurityAgent"] ||
           [owner isEqualToString:@"CoreServicesUIAgent"] ||
           [owner isEqualToString:@"LocalAuthenticationUIAgent"] ||
           [owner isEqualToString:@"UniversalAccessAuthWarn"] ||
           [owner isEqualToString:@"Open and Save Panel Service"] ||
           [owner isEqualToString:@"UserNotificationCenter"];
}

static BOOL sm_is_ignored_chrome_owner(NSString *owner) {
    return [owner isEqualToString:@"Window Server"] ||
           [owner isEqualToString:@"Dock"] ||
           [owner isEqualToString:@"Control Center"] ||
           [owner isEqualToString:@"SystemUIServer"] ||
           [owner isEqualToString:@"Notification Center"];
}

static SmGuideWindowAnalysis sm_inspect_settings_windows(void) {
    NSArray<NSRunningApplication *> *settingsApps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:settingsBundleID];
    pid_t settingsPID = settingsApps.count > 0 ? settingsApps.firstObject.processIdentifier : 0;

    CFArrayRef windowInfo = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    NSArray *windows = CFBridgingRelease(windowInfo);
    size_t count = (size_t)windows.count;
    if (count == 0) {
        return sm_guide_analyze_windows(NULL, 0, (int32_t)getpid(), SM_LAYER_MODAL);
    }

    SmGuideWindowInfo *entries = calloc(count, sizeof(SmGuideWindowInfo));
    if (entries == NULL) {
        return sm_guide_analyze_windows(NULL, 0, (int32_t)getpid(), SM_LAYER_MODAL);
    }

    size_t validCount = 0;
    for (NSDictionary *window in windows) {
        CGRect frame;
        if (!CGRectMakeWithDictionaryRepresentation(
                (__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &frame)) {
            continue;
        }
        NSString *owner = window[(id)kCGWindowOwnerName];
        int32_t pid = (int32_t)[window[(id)kCGWindowOwnerPID] intValue];
        int32_t layer = (int32_t)[window[(id)kCGWindowLayer] integerValue];
        NSNumber *alphaValue = window[(id)kCGWindowAlpha];
        double alpha = alphaValue != nil ? alphaValue.doubleValue : 1.0;

        BOOL isSettingsOwner = (settingsPID > 0 && pid == (int32_t)settingsPID) ||
                               [owner isEqualToString:@"System Settings"] ||
                               [owner isEqualToString:@"System Preferences"];

        entries[validCount++] = (SmGuideWindowInfo){
            .pid = pid,
            .layer = layer,
            .alpha = alpha,
            .frame = {
                .x = frame.origin.x,
                .y = frame.origin.y,
                .width = frame.size.width,
                .height = frame.size.height,
            },
            .is_settings_owner = isSettingsOwner ? true : false,
            .is_system_prompt_owner = sm_is_system_prompt_owner(owner) ? true : false,
            .is_ignored_chrome = sm_is_ignored_chrome_owner(owner) ? true : false,
        };
    }

    int32_t modalLayer = (int32_t)CGWindowLevelForKey(kCGModalPanelWindowLevelKey);
    SmGuideWindowAnalysis analysis = sm_guide_analyze_windows(
        entries,
        validCount,
        (int32_t)getpid(),
        modalLayer
    );
    free(entries);
    return analysis;
}

static BOOL sm_settings_frontmost(void) {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    return [front.bundleIdentifier isEqualToString:settingsBundleID];
}

static BOOL sm_settings_has_real_window(CGWindowListOption options) {
    NSArray<NSRunningApplication *> *apps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:settingsBundleID];
    if (apps.count == 0) {
        return NO;
    }
    pid_t pid = apps.firstObject.processIdentifier;
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(options, kCGNullWindowID));
    for (NSDictionary *window in windows) {
        if ([window[(id)kCGWindowOwnerPID] intValue] != pid ||
            [window[(id)kCGWindowLayer] integerValue] != 0) {
            continue;
        }
        CGRect frame;
        if (CGRectMakeWithDictionaryRepresentation(
                (__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &frame) &&
            frame.size.width >= 300 && frame.size.height >= 200) {
            return YES;
        }
    }
    return NO;
}

static BOOL sm_settings_has_window(void) {
    return sm_settings_has_real_window(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements);
}

static BOOL sm_settings_window_exists(void) {
    return sm_settings_has_real_window(kCGWindowListOptionAll);
}

static void sm_open_settings_pane_may_quit(NSURL *url, BOOL mayQuit) {
    if (url == nil) {
        return;
    }
    NSArray<NSRunningApplication *> *running =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:settingsBundleID];
    BOOL cold = running.count == 0;
    NSUInteger request = ++settingsRequest;
    /* A Settings window left on another Space would pull the whole screen
     * there, away from Spaceman. Quit it so it opens fresh on this Space. */
    if (mayQuit && !cold && !sm_settings_has_window() && sm_settings_window_exists()) {
        NSRunningApplication *settings = running.firstObject;
        [settings terminate];
        __block NSUInteger waits = 0;
        NSTimer *waitTimer = [NSTimer timerWithTimeInterval:0.05
                                                    repeats:YES
                                                      block:^(NSTimer *timer) {
            @autoreleasepool {
                waits += 1;
                if (request != settingsRequest) {
                    [timer invalidate];
                    return;
                }
                if (!settings.terminated && waits < 40) {
                    return;
                }
                [timer invalidate];
                sm_open_settings_pane_may_quit(url, NO);
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:waitTimer forMode:NSRunLoopCommonModes];
        return;
    }
    [[NSWorkspace sharedWorkspace] openURL:url];
    if (!cold) {
        return;
    }
    __block NSUInteger polls = 0;
    NSTimer *pollTimer = [NSTimer timerWithTimeInterval:0.1
                                                repeats:YES
                                                  block:^(NSTimer *timer) {
        @autoreleasepool {
            polls += 1;
            if (request != settingsRequest || polls > 100) {
                [timer invalidate];
                return;
            }
            if (!sm_settings_has_window()) {
                return;
            }
            [timer invalidate];
            for (NSNumber *delay in @[ @0.35, @1.2 ]) {
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * (double)NSEC_PER_SEC)),
                    dispatch_get_main_queue(),
                    ^{
                        @autoreleasepool {
                            if (request == settingsRequest) {
                                [[NSWorkspace sharedWorkspace] openURL:url];
                            }
                        }
                    }
                );
            }
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:pollTimer forMode:NSRunLoopCommonModes];
}

static bool sm_guide_wait_expired(double opened_at, double now, bool saw_window) {
    if (saw_window || !isfinite(opened_at) || !isfinite(now) || opened_at <= 0.0) {
        return false;
    }
    if (now <= opened_at) {
        return false;
    }
    return (now - opened_at) > guideOpenTimeout;
}

static void sm_open_settings_pane(NSURL *url) {
    guideOpenedAt = CACurrentMediaTime();
    sm_open_settings_pane_may_quit(url, YES);
}

static NSRect sm_guide_appkit_frame(CGRect frame) {
    NSScreen *primary = NSScreen.screens.firstObject;
    if (primary == nil) {
        return NSRectFromCGRect(frame);
    }
    return NSMakeRect(
        frame.origin.x,
        primary.frame.size.height - frame.origin.y - frame.size.height,
        frame.size.width,
        frame.size.height
    );
}

static void sm_guide_end_flight(void) {
    [flightTimer invalidate];
    flightTimer = nil;
    [flightPanel orderOut:nil];
    flightPanel = nil;
    flightLayer = nil;
    flightHasBlur = NO;
    guideTile.hidden = NO;
    guidePanel.alphaValue = 1;
}

static void sm_guide_close(void) {
    settingsRequest += 1;
    sm_guide_end_flight();
    [guideTimer invalidate];
    guideTimer = nil;
    guidePanel.delegate = nil;
    [guidePanel orderOut:nil];
    guidePanel = nil;
    guideDelegate = nil;
    guideTile = nil;
    guideSettingsURL = nil;
    guideOpenedAt = 0;
    sawSettingsWindow = NO;
    guideUserMoved = NO;
    guidePlacingProgrammatically = NO;
}

static CGFloat sm_guide_ease_in_out_cubic(CGFloat t) {
    return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2;
}

static CGFloat sm_guide_ease_out_cubic(CGFloat t) {
    return 1 - pow(1 - t, 3);
}

static NSPoint sm_guide_tile_target(void) {
    NSRect slot = [guideTile convertRect:guideTile.bounds toView:nil];
    NSRect screen = [guidePanel convertRectToScreen:slot];
    return NSMakePoint(NSMidX(screen), NSMidY(screen));
}

static void sm_guide_place_flight(NSPoint center, CGFloat scale, CGFloat blur, CGFloat opacity) {
    NSSize size = flightPanel.frame.size;
    [flightPanel setFrameOrigin:NSMakePoint(center.x - size.width / 2, center.y - size.height / 2)];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    flightLayer.transform = CATransform3DMakeScale(scale, scale, 1);
    flightLayer.opacity = (float)opacity;
    if (flightHasBlur) {
        [flightLayer setValue:@(blur) forKeyPath:@"filters.blur.inputRadius"];
    }
    [CATransaction commit];
}

static void sm_guide_step_flight(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (flightStartedAt == 0) {
        if (now - flightShownAt > flightPatience) {
            sm_guide_end_flight();
            return;
        }
        CGFloat t = sm_guide_ease_out_cubic(sm_draw_clamp01((now - flightShownAt) / flightLift));
        sm_guide_place_flight(
            NSMakePoint(flightOrigin.x, flightOrigin.y + 12 * t),
            0.7 + 0.1 * t,
            4 * (1 - t),
            t
        );
        return;
    }
    CGFloat t = sm_draw_clamp01((now - flightStartedAt) / flightDuration);
    CGFloat e = sm_guide_ease_in_out_cubic(t);
    NSPoint start = NSMakePoint(flightOrigin.x, flightOrigin.y + 12);
    NSPoint end = sm_guide_tile_target();
    CGFloat distance = hypot(end.x - start.x, end.y - start.y);
    NSPoint control = NSMakePoint(
        (start.x + end.x) / 2,
        MAX(start.y, end.y) + MIN(160, distance * 0.25)
    );
    CGFloat u = 1 - e;
    NSPoint point = NSMakePoint(
        u * u * start.x + 2 * u * e * control.x + e * e * end.x,
        u * u * start.y + 2 * u * e * control.y + e * e * end.y
    );
    sm_guide_place_flight(point, 0.8 + 0.2 * e, 6 * sin(M_PI * e), 1);
    guidePanel.alphaValue = sm_guide_ease_out_cubic(sm_draw_clamp01((t - 0.45) / 0.55));
    if (t >= 1) {
        sm_guide_end_flight();
    }
}

static BOOL sm_click_in_spaceman_window(NSPoint point) {
    if (NSApp == nil) {
        return NO;
    }
    for (NSWindow *window in NSApp.windows) {
        if (window.visible && window != guidePanel && window != flightPanel &&
            NSPointInRect(point, window.frame)) {
            return YES;
        }
    }
    return NO;
}

static void sm_guide_begin_flight(NSPoint origin, NSURL *bundleURL, NSSize tileSize) {
    flightOrigin = origin;
    flightShownAt = CACurrentMediaTime();
    flightStartedAt = 0;
    NSString *bundlePath = bundleURL.path;
    NSImage *icon = bundlePath != nil
        ? [[NSWorkspace sharedWorkspace] iconForFile:bundlePath]
        : nil;
    icon.size = NSMakeSize(32, 32);
    NSString *name = sm_guide_app_name(bundleURL);
    BOOL dark = sm_guide_is_dark(NSApp != nil ? NSApp.effectiveAppearance : nil);
    NSImage *image = [NSImage imageWithSize:tileSize
                                    flipped:NO
                             drawingHandler:^BOOL(NSRect rect) {
        sm_guide_draw_tile(rect, icon, name, dark);
        return YES;
    }];

    NSSize size = NSMakeSize(tileSize.width + 2 * flightPadding, tileSize.height + 2 * flightPadding);
    flightPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                                             styleMask:NSWindowStyleMaskBorderless |
                                                       NSWindowStyleMaskNonactivatingPanel
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
    flightPanel.level = NSFloatingWindowLevel + 1;
    flightPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                     NSWindowCollectionBehaviorFullScreenAuxiliary;
    flightPanel.opaque = NO;
    flightPanel.backgroundColor = NSColor.clearColor;
    flightPanel.hasShadow = NO;
    flightPanel.ignoresMouseEvents = YES;
    flightPanel.hidesOnDeactivate = NO;
    flightPanel.releasedWhenClosed = NO;

    NSView *host = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    host.layer = [CALayer layer];
    host.wantsLayer = YES;
    host.layerUsesCoreImageFilters = YES;
    flightLayer = [CALayer layer];
    flightLayer.bounds = CGRectMake(0, 0, tileSize.width, tileSize.height);
    flightLayer.position = CGPointMake(size.width / 2, size.height / 2);
    flightLayer.contents = image;
    CGFloat backingScale = NSScreen.mainScreen != nil ? NSScreen.mainScreen.backingScaleFactor : 2.0;
    flightLayer.contentsScale = backingScale > 0 ? backingScale : 1.0;
    flightLayer.shadowOpacity = 0.25f;
    flightLayer.shadowRadius = 12;
    flightLayer.shadowOffset = CGSizeMake(0, -6);
    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    if (blur != nil) {
        blur.name = @"blur";
        [blur setValue:@0 forKey:kCIInputRadiusKey];
        flightLayer.filters = @[ blur ];
        flightHasBlur = YES;
    } else {
        flightHasBlur = NO;
    }
    [host.layer addSublayer:flightLayer];
    flightPanel.contentView = host;

    sm_guide_place_flight(origin, 0.7, 4, 0);
    [flightPanel orderFrontRegardless];
    flightTimer = [NSTimer timerWithTimeInterval:1.0 / 120.0 repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        @autoreleasepool {
            sm_guide_step_flight();
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:flightTimer forMode:NSRunLoopCommonModes];
}

static void sm_guide_update_position(void) {
    if (AXIsProcessTrusted()) {
        sm_guide_close();
        return;
    }
    SmGuideWindowAnalysis analysis = sm_inspect_settings_windows();
    if (!analysis.has_settings_frame) {
        if (!sawSettingsWindow) {
            if (sm_guide_wait_expired(guideOpenedAt, CACurrentMediaTime(), false)) {
                sm_guide_close();
            }
            return;
        }
        [guidePanel orderOut:nil];
        if (sm_settings_window_exists()) {
            return;
        }
        if (guideSettingsURL == nil || guideReopens >= guideReopenLimit) {
            sm_guide_close();
            return;
        }
        guideReopens += 1;
        sawSettingsWindow = NO;
        sm_open_settings_pane(guideSettingsURL);
        return;
    }
    sawSettingsWindow = YES;
    if (!sm_settings_frontmost() || analysis.has_blocking_sheet_or_prompt) {
        if (analysis.has_blocking_sheet_or_prompt && flightPanel != nil) {
            sm_guide_end_flight();
        }
        [guidePanel orderOut:nil];
        return;
    }
    CGRect quartzFrame = CGRectMake(
        analysis.settings_frame.x,
        analysis.settings_frame.y,
        analysis.settings_frame.width,
        analysis.settings_frame.height
    );
    NSRect settings = sm_guide_appkit_frame(quartzFrame);
    NSSize size = guidePanel.frame.size;
    NSScreen *screen = nil;
    for (NSScreen *candidate in NSScreen.screens) {
        if (NSIntersectsRect(candidate.frame, settings)) {
            screen = candidate;
            break;
        }
    }
    if (screen == nil) {
        screen = NSScreen.mainScreen;
    }
    NSRect visible = screen != nil ? screen.visibleFrame : settings;
    if (!guideUserMoved) {
        SmGuidePoint origin = sm_guide_origin(
            (SmGuideRect){
                .x = settings.origin.x,
                .y = settings.origin.y,
                .width = settings.size.width,
                .height = settings.size.height,
            },
            (SmGuideRect){
                .x = visible.origin.x,
                .y = visible.origin.y,
                .width = visible.size.width,
                .height = visible.size.height,
            },
            (SmGuideSize){
                .width = size.width,
                .height = size.height,
            },
            sm_accessibility_protected() ? true : false
        );
        guidePlacingProgrammatically = YES;
        [guidePanel setFrameOrigin:NSMakePoint(origin.x, origin.y)];
        guidePlacingProgrammatically = NO;
    }
    if (flightPanel != nil && flightStartedAt == 0) {
        flightStartedAt = CACurrentMediaTime();
    }
    if (flightPanel != nil) {
        [flightPanel orderFrontRegardless];
    }
    guidePlacingProgrammatically = YES;
    [guidePanel orderFrontRegardless];
    guidePlacingProgrammatically = NO;
}

static SpacemanGuideContentView *sm_guide_build_content(
    BOOL protectedMode,
    NSString *appName,
    NSString *listName,
    NSURL *bundleURL,
    CGFloat maxWidth,
    BOOL isPreview,
    id closeTarget,
    NSView * __autoreleasing *outTile
) {
    NSFont *instructionFont = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    NSString *text;
    NSSize panelSize;
    if (protectedMode) {
        text = [NSString stringWithFormat:
            @"Click the Privacy & Security notification, or add %@ in %@",
            appName, listName];
        CGFloat width = ceil([text sizeWithAttributes:@{ NSFontAttributeName: instructionFont }].width) + 66;
        if (maxWidth > 0) {
            width = MIN(width, maxWidth);
        }
        panelSize = NSMakeSize(MAX(width, 320), 52);
    } else {
        text = [NSString stringWithFormat:@"\u2191  Drag %@ into the %@ list above",
                appName, listName];
        CGFloat width = MAX(
            480,
            ceil([text sizeWithAttributes:@{ NSFontAttributeName: instructionFont }].width) + 66
        );
        if (maxWidth > 0) {
            width = MIN(width, maxWidth);
        }
        panelSize = NSMakeSize(width, 116);
    }

    CGFloat cornerRadius = protectedMode ? 14 : 20;
    SpacemanGuideContentView *content = [[SpacemanGuideContentView alloc]
        initWithFrame:NSMakeRect(0, 0, panelSize.width, panelSize.height)];
    if (isPreview) {
        content.drawPreviewCard = YES;
        content.previewCornerRadius = cornerRadius;
    } else {
        content.wantsLayer = YES;
        content.layer.backgroundColor = NSColor.controlBackgroundColor.CGColor;
        content.layer.cornerRadius = cornerRadius;
        content.layer.borderWidth = 1;
        content.layer.borderColor = [NSColor colorWithWhite:0 alpha:0.10].CGColor;
    }

    SpacemanGuideLabel *instruction = [SpacemanGuideLabel labelWithString:text];
    instruction.frame = protectedMode
        ? NSMakeRect(18, (panelSize.height - 18) / 2, panelSize.width - 66, 18)
        : NSMakeRect(18, 76, panelSize.width - 66, 18);
    instruction.font = instructionFont;
    instruction.textColor = isPreview
        ? [NSColor colorWithSRGBRed:0.94 green:0.94 blue:0.96 alpha:1.0]
        : NSColor.labelColor;
    instruction.lineBreakMode = NSLineBreakByTruncatingTail;
    [content addSubview:instruction];

    SpacemanCloseButton *closeButton = [[SpacemanCloseButton alloc]
        initWithFrame:protectedMode
            ? NSMakeRect(panelSize.width - 36, (panelSize.height - 24) / 2, 24, 24)
            : NSMakeRect(panelSize.width - 36, 73, 24, 24)];
    closeButton.bordered = NO;
    [closeButton setButtonType:NSButtonTypeMomentaryPushIn];
    NSImage *xmark = [NSImage imageWithSystemSymbolName:@"xmark"
                               accessibilityDescription:@"Dismiss"];
    if (xmark != nil) {
        NSImageSymbolConfiguration *config =
            [NSImageSymbolConfiguration configurationWithPointSize:11
                                                            weight:NSFontWeightSemibold];
        closeButton.image = [xmark imageWithSymbolConfiguration:config];
        closeButton.imagePosition = NSImageOnly;
        closeButton.contentTintColor = isPreview
            ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.60]
            : NSColor.secondaryLabelColor;
    } else {
        closeButton.title = @"\u00d7";
        closeButton.font = [NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
    }
    closeButton.toolTip = @"Dismiss";
    if (closeTarget != nil) {
        closeButton.target = closeTarget;
        closeButton.action = @selector(dismissGuide:);
    }
    [content addSubview:closeButton];

    if (!protectedMode) {
        SpacemanDragView *dragView = [[SpacemanDragView alloc]
            initWithFrame:NSMakeRect(18, 17, panelSize.width - 36, 44)
                bundleURL:bundleURL
                  appName:appName];
        dragView.forceDark = isPreview;
        [content addSubview:dragView];
        if (outTile != NULL) {
            *outTile = dragView;
        }
    } else if (outTile != NULL) {
        *outTile = nil;
    }
    return content;
}

/* ------------------------------------------------------------------------- */
/* Public `spaceman_mac_*` ABI                                               */
/* ------------------------------------------------------------------------- */

uint8_t spaceman_mac_permission_guide_drag_supported(void) {
    return sm_accessibility_protected() ? 0u : 1u;
}

int32_t spaceman_mac_permission_guide_list_name(
    uint8_t *out, uint64_t out_cap, uint64_t *out_len
) {
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    const char *name = sm_accessibility_list_name_cstr();
    return sm_pending_return_bytes(name, strlen(name), false, out, out_cap, out_len);
}

uint8_t spaceman_mac_permission_guide_prompt_trust(void) {
    if (!sm_is_main_thread()) {
        return AXIsProcessTrusted() ? 1u : 0u;
    }
    @autoreleasepool {
        NSDictionary *options = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options) ? 1u : 0u;
    }
}

int32_t spaceman_mac_permission_guide_settings_state(void) {
    if (!sm_is_main_thread()) {
        return 0;
    }
    @autoreleasepool {
        BOOL frontmost = sm_settings_frontmost();
        BOOL active = (NSApp != nil) && NSApp.isActive;
        return (frontmost ? SM_SETTINGS_FRONTMOST : 0)
            | (active ? SM_SETTINGS_SPACEMAN_ACTIVE : 0);
    }
}

uint8_t spaceman_mac_permission_guide_active(void) {
    if (!sm_is_main_thread()) {
        return 0u;
    }
    return guidePanel != nil ? 1u : 0u;
}

void spaceman_mac_permission_guide_close(void) {
    if (!sm_is_main_thread()) {
        return;
    }
    @autoreleasepool {
        sm_guide_close();
    }
}

void spaceman_mac_permission_guide_show(void) {
    if (!sm_is_main_thread()) {
        return;
    }
    @autoreleasepool {
        NSPoint click = NSEvent.mouseLocation;
        BOOL protectedMode = sm_accessibility_protected();
        BOOL fly = !protectedMode && sm_click_in_spaceman_window(click) &&
                   !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
        sm_guide_close();
        guideReopens = 0;

        NSURL *bundleURL = NSBundle.mainBundle.bundleURL.standardizedURL;
        NSString *listName = [NSString stringWithUTF8String:sm_accessibility_list_name_cstr()];
        NSString *appName = sm_guide_app_name(bundleURL);
        NSURL *settingsURL = [NSURL URLWithString:
            @"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"];
        sm_open_settings_pane(settingsURL);
        guideSettingsURL = settingsURL;
        /* A development binary has no bundle to list, so it gets the pane alone. */
        if (![bundleURL.pathExtension.lowercaseString isEqualToString:@"app"]) {
            return;
        }

        NSScreen *mainScreen = NSScreen.mainScreen;
        CGFloat maxWidth = mainScreen != nil ? (mainScreen.visibleFrame.size.width - 32) : 0;
        guideDelegate = [[SpacemanGuideDelegate alloc] init];
        NSView *tile = nil;
        SpacemanGuideContentView *content = sm_guide_build_content(
            protectedMode,
            appName,
            listName,
            bundleURL,
            maxWidth,
            NO,
            guideDelegate,
            &tile
        );
        guideTile = tile;
        NSSize panelSize = content.frame.size;

        guidePanel = [[NSPanel alloc]
            initWithContentRect:NSMakeRect(0, 0, panelSize.width, panelSize.height)
                      styleMask:NSWindowStyleMaskBorderless |
                                NSWindowStyleMaskNonactivatingPanel |
                                NSWindowStyleMaskFullSizeContentView
                        backing:NSBackingStoreBuffered
                          defer:NO];
        guidePanel.delegate = guideDelegate;
        guidePanel.floatingPanel = YES;
        guidePanel.level = NSFloatingWindowLevel;
        guidePanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                        NSWindowCollectionBehaviorFullScreenAuxiliary;
        guidePanel.opaque = NO;
        guidePanel.backgroundColor = NSColor.clearColor;
        guidePanel.hasShadow = YES;
        guidePanel.hidesOnDeactivate = NO;
        guidePanel.releasedWhenClosed = NO;
        guidePanel.movableByWindowBackground = YES;
        guidePanel.contentView = content;

        /* Ensure backing-layer properties are applied once attached to the panel. */
        if (content.layer != nil) {
            content.layer.backgroundColor = NSColor.controlBackgroundColor.CGColor;
            content.layer.cornerRadius = protectedMode ? 14 : 20;
            content.layer.borderWidth = 1;
            content.layer.borderColor = [NSColor colorWithWhite:0 alpha:0.10].CGColor;
        }

        if (fly && guideTile != nil) {
            guideTile.hidden = YES;
            guidePanel.alphaValue = 0;
            sm_guide_begin_flight(click, bundleURL, guideTile.frame.size);
        }

        guideTimer = [NSTimer timerWithTimeInterval:0.12
                                            repeats:YES
                                              block:^(NSTimer *timer) {
            (void)timer;
            @autoreleasepool {
                sm_guide_update_position();
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:guideTimer forMode:NSRunLoopCommonModes];
        sm_guide_update_position();
    }
}

SM_TEST_HOOK void spaceman_mac_test_guide_origin(
    const SmRect *settings, const SmRect *visible,
    int32_t width, int32_t height, uint8_t protected_mode,
    double *out_x, double *out_y
) {
    if (out_x == NULL && out_y == NULL) {
        return;
    }
    if (settings == NULL || visible == NULL) {
        if (out_x != NULL) {
            *out_x = 0.0;
        }
        if (out_y != NULL) {
            *out_y = 0.0;
        }
        return;
    }
    SmGuidePoint pt = sm_guide_origin(
        (SmGuideRect){
            .x = (double)settings->x,
            .y = (double)settings->y,
            .width = (double)settings->width,
            .height = (double)settings->height,
        },
        (SmGuideRect){
            .x = (double)visible->x,
            .y = (double)visible->y,
            .width = (double)visible->width,
            .height = (double)visible->height,
        },
        (SmGuideSize){
            .width = (double)width,
            .height = (double)height,
        },
        protected_mode != 0
    );
    if (out_x != NULL) {
        *out_x = pt.x;
    }
    if (out_y != NULL) {
        *out_y = pt.y;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_guide_analyze_windows(
    const uint8_t *payload, uint64_t payload_len
) {
    if (payload_len > 0u && payload == NULL) {
        return SM_ERR_INVALID;
    }
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);
    int32_t self_pid = 0;
    int32_t modal_layer = 0;
    uint32_t count = 0;
    if (!sm_read_i32(&r, &self_pid)
        || !sm_read_i32(&r, &modal_layer)
        || !sm_read_u32(&r, &count)) {
        return SM_ERR_INVALID;
    }
    const size_t entry_bytes = 4u + 4u + 8u + 32u + 1u;
    if ((size_t)count > sm_reader_remaining(&r) / entry_bytes) {
        return SM_ERR_INVALID;
    }
    SmGuideWindowInfo *entries = NULL;
    if (count > 0u) {
        entries = (SmGuideWindowInfo *)calloc((size_t)count, sizeof(SmGuideWindowInfo));
        if (entries == NULL) {
            return SM_ERR_FAILED;
        }
    }
    for (uint32_t i = 0u; i < count; i++) {
        uint8_t flags = 0u;
        if (!sm_read_i32(&r, &entries[i].pid)
            || !sm_read_i32(&r, &entries[i].layer)
            || !sm_read_f64(&r, &entries[i].alpha)
            || !sm_read_f64(&r, &entries[i].frame.x)
            || !sm_read_f64(&r, &entries[i].frame.y)
            || !sm_read_f64(&r, &entries[i].frame.width)
            || !sm_read_f64(&r, &entries[i].frame.height)
            || !sm_read_u8(&r, &flags)
            || (flags & 0xF8u) != 0u) {
            free(entries);
            return SM_ERR_INVALID;
        }
        entries[i].is_settings_owner = (flags & 1u) != 0u;
        entries[i].is_system_prompt_owner = (flags & 2u) != 0u;
        entries[i].is_ignored_chrome = (flags & 4u) != 0u;
    }
    if (sm_reader_remaining(&r) != 0u) {
        free(entries);
        return SM_ERR_INVALID;
    }
    SmGuideWindowAnalysis analysis =
        sm_guide_analyze_windows(entries, (size_t)count, self_pid, modal_layer);
    free(entries);
    return (analysis.has_settings_frame ? 1 : 0)
        | (analysis.has_blocking_sheet_or_prompt ? 2 : 0);
}

SM_TEST_HOOK int32_t spaceman_mac_test_permission_guide_deadline(void) {
    double opened_at = 100.0;
    if (sm_guide_wait_expired(opened_at, 100.0, false)) {
        return 1;
    }
    if (sm_guide_wait_expired(opened_at, 114.99, false)) {
        return 2;
    }
    if (sm_guide_wait_expired(opened_at, 115.0, false)) {
        return 3;
    }
    if (!sm_guide_wait_expired(opened_at, 115.01, false)) {
        return 4;
    }
    if (sm_guide_wait_expired(opened_at, 115.01, true)
        || sm_guide_wait_expired(opened_at, 1000.0, true)) {
        return 5;
    }
    /* Reopen resets the monotonic open timestamp. */
    opened_at = 112.0;
    if (sm_guide_wait_expired(opened_at, 115.01, false)
        || sm_guide_wait_expired(opened_at, 127.0, false)
        || !sm_guide_wait_expired(opened_at, 127.01, false)) {
        return 6;
    }
    /* Unset timestamp, negative values, clock skew, and non-finite inputs never expire. */
    if (sm_guide_wait_expired(0.0, 100.0, false)
        || sm_guide_wait_expired(-1.0, 100.0, false)) {
        return 7;
    }
    if (sm_guide_wait_expired(100.0, 99.0, false)
        || sm_guide_wait_expired(100.0, 0.0, false)) {
        return 8;
    }
    if (sm_guide_wait_expired(NAN, 100.0, false)
        || sm_guide_wait_expired(100.0, NAN, false)
        || sm_guide_wait_expired(INFINITY, 100.0, false)
        || sm_guide_wait_expired(100.0, INFINITY, false)) {
        return 9;
    }
    return SM_OK;
}

NSView *sm_preview_build_permission_guide(bool protected_mode, CGSize size) {
    if (size.width <= 0.0 || size.height <= 0.0) {
        return nil;
    }
    NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    NSAppearance *dark = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    if (dark != nil) {
        container.appearance = dark;
    }
    NSString *listName = protected_mode
        ? @"System & App Protection Override"
        : @"Accessibility";
    CGFloat maxWidth = MAX(320.0, size.width - 48.0);
    SpacemanGuideContentView *card = sm_guide_build_content(
        protected_mode ? YES : NO,
        @"Spaceman",
        listName,
        nil,
        maxWidth,
        YES,
        nil,
        NULL
    );
    if (dark != nil) {
        card.appearance = dark;
    }
    NSSize cardSize = card.frame.size;
    card.frame = NSMakeRect(
        round((size.width - cardSize.width) / 2.0),
        round((size.height - cardSize.height) / 2.0),
        cardSize.width,
        cardSize.height
    );
    [container addSubview:card];
    return container;
}
