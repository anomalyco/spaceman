/* Shared non-activating `NSPanel` factory, `CADisplayLink` driver (with timer
 * fallback when `screen == nil`), and 120 Hz per-region hit-test tracker.
 */
#include "overlay_panel.h"
#include "internal.h"

static const NSTimeInterval kSmFallbackTickInterval = 1.0 / 120.0;
static const NSTimeInterval kSmHitSampleInterval = 1.0 / 120.0;
static const CFTimeInterval kSmDefaultFirstDt = 1.0 / 60.0;
static const CFTimeInterval kSmMaxDt = 0.1;

NSPanel *sm_overlay_panel_create(NSString *title, NSRect frame, NSWindowLevel level) {
    NSWindowStyleMask mask = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel;
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                                styleMask:mask
                                                  backing:NSBackingStoreBuffered
                                                    defer:YES];
    panel.title = title != nil ? title : @"";
    panel.floatingPanel = YES;
    panel.becomesKeyOnlyIfNeeded = YES;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = NO;
    panel.acceptsMouseMovedEvents = YES;
    panel.ignoresMouseEvents = YES;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.level = level;
    panel.collectionBehavior = (NSWindowCollectionBehavior)SM_OVERLAY_COLLECTION_BEHAVIOR;
    return panel;
}

void sm_overlay_panel_release(NSPanel * __strong *panel_slot) {
    if (panel_slot == NULL || *panel_slot == nil) {
        return;
    }
    NSPanel *panel = *panel_slot;
    *panel_slot = nil;
    panel.contentView = nil;
    [panel orderOut:nil];
    [panel close];
}

bool sm_overlay_reduce_motion(void) {
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? true : false;
}

CGFloat sm_overlay_hairline(NSScreen *screen) {
    CGFloat scale = screen != nil ? screen.backingScaleFactor : 1.0;
    return 1.0 / MAX(1.0, scale);
}

BOOL sm_appearance_is_dark(NSAppearance *appearance) {
    if (appearance == nil) {
        return YES;
    }
    NSAppearanceName match = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua,
        NSAppearanceNameAqua,
    ]];
    return match == nil || [match isEqualToString:NSAppearanceNameDarkAqua];
}

NSDictionary<NSString *, id<CAAction>> *sm_overlay_no_actions(void) {
    static NSDictionary<NSString *, id<CAAction>> *actions = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id none = NSNull.null;
        actions = @{
            @"position": none,
            @"bounds": none,
            @"frame": none,
            @"transform": none,
            @"opacity": none,
            @"hidden": none,
            @"cornerRadius": none,
            @"backgroundColor": none,
            @"borderColor": none,
            @"borderWidth": none,
            @"colors": none,
            @"contents": none,
            @"contentsCenter": none,
            @"contentsScale": none,
            @"path": none,
        };
    });
    return actions;
}

/* Retained solely for `hud.m`; other overlays use `sm_overlay_screen_watch_update` (#1007). */
void sm_overlay_disconnect_watch_update(NSTimer * __strong *timer_slot, BOOL active, void (^on_check)(void)) {
    if (timer_slot == NULL) {
        return;
    }
    if (active && *timer_slot == nil && on_check != nil) {
        void (^callback)(void) = [on_check copy];
        *timer_slot = [NSTimer timerWithTimeInterval:SM_OVERLAY_DISCONNECT_POLL
                                             repeats:YES
                                               block:^(NSTimer *timer) {
            (void)timer;
            @autoreleasepool {
                callback();
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:*timer_slot forMode:NSRunLoopCommonModes];
    } else if (!active && *timer_slot != nil) {
        [*timer_slot invalidate];
        *timer_slot = nil;
    }
}

void sm_overlay_screen_watch_update(id __strong *observer_slot, BOOL active, void (^on_change)(void)) {
    if (observer_slot == NULL) {
        return;
    }
    if (active && *observer_slot == nil && on_change != nil) {
        void (^callback)(void) = [on_change copy];
        *observer_slot = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationDidChangeScreenParametersNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        @autoreleasepool {
                            sm_displays_invalidate_uuid_cache();
                            callback();
                        }
                    }];
    } else if (!active && *observer_slot != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:*observer_slot];
        *observer_slot = nil;
    }
}

/* ------------------------------------------------------------------------- */
/* SmDisplayLinkDriver                                                       */
/* ------------------------------------------------------------------------- */

@class SmDisplayLinkDriver;

@interface SmDisplayLinkProxy : NSObject
@property(nonatomic, weak) SmDisplayLinkDriver *owner;
- (void)handleDisplayLink:(id)sender;
@end

@interface SmDisplayLinkDriver ()
- (void)stepWithSuggestedDuration:(CFTimeInterval)suggested;
@end

@implementation SmDisplayLinkProxy
- (void)handleDisplayLink:(id)sender {
    @autoreleasepool {
        CFTimeInterval suggested = 0.0;
        if (@available(macOS 14.0, *)) {
            if ([sender isKindOfClass:[CADisplayLink class]]) {
                suggested = ((CADisplayLink *)sender).duration;
            }
        }
        [self.owner stepWithSuggestedDuration:suggested];
    }
}
@end

@implementation SmDisplayLinkDriver {
    BOOL (^_onTick)(CFTimeInterval dt);
    __weak NSScreen *_attachedScreen;
    id _displayLink; /* CADisplayLink * on macOS 14+ */
    SmDisplayLinkProxy *_proxy;
    NSTimer *_fallbackTimer;
    CFTimeInterval _lastTimestamp;
    BOOL _running;
    BOOL _usingFallback;
    BOOL _invalidated;
}

- (instancetype)initWithTick:(BOOL (^)(CFTimeInterval dt))onTick {
    self = [super init];
    if (self) {
        _onTick = [onTick copy];
        _proxy = [[SmDisplayLinkProxy alloc] init];
        _proxy.owner = self;
        _usingFallback = YES;
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (void)stopFallbackTimer {
    if (_fallbackTimer != nil) {
        [_fallbackTimer invalidate];
        _fallbackTimer = nil;
    }
}

- (void)ensureFallbackTimer {
    if (_fallbackTimer != nil || _invalidated || !_running) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    _fallbackTimer = [NSTimer timerWithTimeInterval:kSmFallbackTickInterval
                                            repeats:YES
                                              block:^(NSTimer *timer) {
        (void)timer;
        @autoreleasepool {
            [weakSelf stepWithSuggestedDuration:kSmFallbackTickInterval];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:_fallbackTimer forMode:NSRunLoopCommonModes];
}

- (void)destroyDisplayLink {
    if (_displayLink != nil) {
        if (@available(macOS 14.0, *)) {
            [(CADisplayLink *)_displayLink invalidate];
        }
        _displayLink = nil;
    }
}

- (void)attachToScreen:(NSScreen *)screen {
    if (_invalidated) {
        return;
    }
    if (screen != nil && _attachedScreen == screen && (_displayLink != nil || _usingFallback)) {
        return;
    }
    if (screen == nil && _attachedScreen == nil && _displayLink == nil && _usingFallback) {
        return;
    }

    [self destroyDisplayLink];
    [self stopFallbackTimer];
    _attachedScreen = screen;
    _lastTimestamp = 0.0;
    _usingFallback = YES;

    if (screen != nil) {
        if (@available(macOS 14.0, *)) {
            CADisplayLink *link = [screen displayLinkWithTarget:_proxy
                                                       selector:@selector(handleDisplayLink:)];
            if (link != nil) {
                link.paused = !_running;
                [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
                _displayLink = link;
                _usingFallback = NO;
            }
        }
    }

    if (_usingFallback && _running) {
        [self ensureFallbackTimer];
    }
}

- (void)start {
    if (_invalidated || _running) {
        return;
    }
    _running = YES;
    _lastTimestamp = 0.0;
    if (_displayLink != nil) {
        if (@available(macOS 14.0, *)) {
            ((CADisplayLink *)_displayLink).paused = NO;
        }
    } else {
        _usingFallback = YES;
        [self ensureFallbackTimer];
    }
}

- (void)pause {
    _running = NO;
    _lastTimestamp = 0.0;
    if (_displayLink != nil) {
        if (@available(macOS 14.0, *)) {
            ((CADisplayLink *)_displayLink).paused = YES;
        }
    }
    [self stopFallbackTimer];
}

- (void)invalidate {
    _invalidated = YES;
    _running = NO;
    _lastTimestamp = 0.0;
    _onTick = nil;
    _attachedScreen = nil;
    _proxy.owner = nil;
    [self destroyDisplayLink];
    [self stopFallbackTimer];
}

- (void)stepWithSuggestedDuration:(CFTimeInterval)suggested {
    if (_invalidated || !_running) {
        [self pause];
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt;
    if (_lastTimestamp > 0.0) {
        dt = now - _lastTimestamp;
    } else if (suggested > 0.0 && suggested <= kSmMaxDt) {
        dt = suggested;
    } else {
        dt = kSmDefaultFirstDt;
    }
    if (dt < 0.0) {
        dt = 0.0;
    } else if (dt > kSmMaxDt) {
        dt = kSmMaxDt;
    }
    _lastTimestamp = now;

    BOOL (^callback)(CFTimeInterval) = _onTick;
    BOOL keepRunning = (callback != nil) ? callback(dt) : NO;
    if (!keepRunning && !_invalidated) {
        [self pause];
    }
}

@end

/* ------------------------------------------------------------------------- */
/* SmHitRegionTracker                                                        */
/* ------------------------------------------------------------------------- */

@implementation SmHitRegionTracker {
    __weak NSPanel *_panel;
    void (^_onSample)(NSPoint screenPoint, BOOL inside);
    NSArray<NSValue *> *_hitRects;
    NSTimer *_timer;
    BOOL _active;
    BOOL _captured;
    BOOL _sampling;
    BOOL _invalidated;
}

- (instancetype)initWithPanel:(NSPanel *)panel
                     onSample:(void (^)(NSPoint screenPoint, BOOL inside))onSample {
    self = [super init];
    if (self) {
        _panel = panel;
        _onSample = [onSample copy];
        _hitRects = @[];
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (BOOL)updateIgnoreForPoint:(NSPoint)point {
    BOOL inside = NO;
    for (NSValue *value in _hitRects) {
        if (sm_overlay_screen_contains_point(value.rectValue, point)) {
            inside = YES;
            break;
        }
    }
    NSPanel *panel = _panel;
    if (panel != nil) {
        BOOL wantIgnore = !(inside || _captured);
        if (panel.ignoresMouseEvents != wantIgnore) {
            panel.ignoresMouseEvents = wantIgnore;
        }
    }
    return inside;
}

- (void)sampleNow {
    if (_invalidated || !_active) {
        return;
    }
    NSPoint point = NSEvent.mouseLocation;
    BOOL inside = [self updateIgnoreForPoint:point];
    if (_sampling) {
        return;
    }
    void (^callback)(NSPoint, BOOL) = _onSample;
    if (callback != nil) {
        _sampling = YES;
        callback(point, inside);
        _sampling = NO;
    }
}

- (void)setHitRects:(NSArray<NSValue *> *)screenRects {
    if (_invalidated) {
        return;
    }
    _hitRects = screenRects != nil ? [screenRects copy] : @[];
    if (_active) {
        [self sampleNow];
    }
}

- (void)setCaptured:(BOOL)captured {
    if (_invalidated || _captured == captured) {
        return;
    }
    _captured = captured;
    if (_active) {
        (void)[self updateIgnoreForPoint:NSEvent.mouseLocation];
    }
}

- (void)setActive:(BOOL)active {
    if (_invalidated || _active == active) {
        return;
    }
    _active = active;
    if (active) {
        [self sampleNow];
        if (!_active || _invalidated) {
            return;
        }
        __weak typeof(self) weakSelf = self;
        _timer = [NSTimer timerWithTimeInterval:kSmHitSampleInterval
                                        repeats:YES
                                          block:^(NSTimer *timer) {
            (void)timer;
            @autoreleasepool {
                [weakSelf sampleNow];
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    } else {
        _captured = NO;
        [_timer invalidate];
        _timer = nil;
        NSPanel *panel = _panel;
        if (panel != nil && !panel.ignoresMouseEvents) {
            panel.ignoresMouseEvents = YES;
        }
    }
}

- (void)invalidate {
    _invalidated = YES;
    _active = NO;
    _captured = NO;
    [_timer invalidate];
    _timer = nil;
    NSPanel *panel = _panel;
    if (panel != nil && !panel.ignoresMouseEvents) {
        panel.ignoresMouseEvents = YES;
    }
    _panel = nil;
    _onSample = nil;
    _hitRects = @[];
}

@end
