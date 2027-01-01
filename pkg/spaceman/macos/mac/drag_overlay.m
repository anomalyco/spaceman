/* Non-activating, click-through drop-slot outline overlay shown while dragging
 * a tile. Mirrors oracle `agent/src/drag_overlay.rs`.
 *
 * Single level-4 panel, zero text, zero window titles, always
 * `ignoresMouseEvents = YES`, released when hidden (macOS 27 Mission Control
 * thumbnail fix), with a 250 ms display-disconnect poll.
 */
#include "internal.h"
#include "overlay_panel.h"

static const CGFloat kSmDragRadius = 12.0;
static const CGFloat kSmDragBorderWidth = 1.5;
static const CGFloat kSmDragFillAlpha = 0.07;
static const CGFloat kSmDragBorderAlpha = 0.42;

static const double kSmDragTravelSec = 0.16;
static const double kSmDragEnterSec = 0.10;
static const double kSmDragExitSec = 0.09;
static const double kSmDragRevealFadeSec = SM_OVERLAY_REVEAL_FADE;
static const double kSmDragLeaveFadeSec = 0.090;

static CALayer *sm_drag_make_outline_layer(CGFloat contentsScale) {
    CALayer *layer = [CALayer layer];
    layer.cornerRadius = kSmDragRadius;
    layer.cornerCurve = kCACornerCurveContinuous;
    layer.backgroundColor = [NSColor colorWithSRGBRed:1.0
                                                green:1.0
                                                 blue:1.0
                                                alpha:kSmDragFillAlpha].CGColor;
    layer.borderWidth = kSmDragBorderWidth;
    layer.borderColor = [NSColor colorWithSRGBRed:1.0
                                            green:1.0
                                             blue:1.0
                                            alpha:kSmDragBorderAlpha].CGColor;
    layer.contentsScale = MAX(1.0, contentsScale);
    layer.actions = @{
        @"position": NSNull.null,
        @"bounds": NSNull.null,
        @"opacity": NSNull.null,
        @"cornerRadius": NSNull.null,
    };
    return layer;
}

@interface SmDragOverlayController : NSObject
- (void)applyDisplayId:(const uint8_t *)displayId
                   len:(size_t)displayIdLen
               outline:(const SmDragOutline *)outline;
@end

@implementation SmDragOverlayController {
    NSPanel *_panel;
    CALayer *_outlineLayer;
    SmDisplayLinkDriver *_driver;
    id _screenParamsObserver;

    BOOL _visible;
    BOOL _hiding;
    BOOL _hasDisplay;
    BOOL _reduceMotion;
    CGDirectDisplayID _displayId;
    SmRect _screenRect;
    SmRect _frameRect;
    CGFloat _scale;

    SmSpring _springX;
    SmSpring _springY;
    SmSpring _springW;
    SmSpring _springH;
    SmSpring _springOpacity;

    double _panelAlpha;
    double _panelAlphaTarget;
    double _panelAlphaRate; /* units per second */
}

- (void)dealloc {
    sm_overlay_screen_watch_update(&_screenParamsObserver, NO, nil);
    [_driver invalidate];
}

- (void)stopDisconnectTimer {
    sm_overlay_screen_watch_update(&_screenParamsObserver, NO, nil);
}

- (void)ensureDisconnectTimer {
    __weak typeof(self) weakSelf = self;
    sm_overlay_screen_watch_update(&_screenParamsObserver, YES, ^{
        [weakSelf checkDisplayConnected];
    });
}

- (void)releasePanelNow {
    [self stopDisconnectTimer];
    [_driver pause];
    [_driver attachToScreen:nil];
    _outlineLayer = nil;
    sm_overlay_panel_release(&_panel);
    _visible = NO;
    _hiding = NO;
    _hasDisplay = NO;
    _displayId = 0;
    _panelAlpha = 0.0;
    _panelAlphaTarget = 0.0;
    _panelAlphaRate = 0.0;
    _springX.initialized = false;
    _springY.initialized = false;
    _springW.initialized = false;
    _springH.initialized = false;
    _springOpacity.initialized = false;
}

- (void)checkDisplayConnected {
    if ((!_visible && !_hiding) || !_hasDisplay) {
        [self stopDisconnectTimer];
        return;
    }
    if (sm_screen_for_display_id(_displayId) == nil) {
        [self releasePanelNow];
    }
}

- (void)ensureDriver {
    if (_driver != nil) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    _driver = [[SmDisplayLinkDriver alloc] initWithTick:^BOOL(CFTimeInterval dt) {
        SmDragOverlayController *strongSelf = weakSelf;
        return strongSelf != nil ? [strongSelf step:dt] : NO;
    }];
}

- (void)ensurePanelOnScreen:(NSScreen *)screen {
    NSRect frame = screen.frame;
    _scale = MAX(1.0, screen.backingScaleFactor);
    if (_panel == nil) {
        _panel = sm_overlay_panel_create(
            @"Spaceman Drag Outline",
            frame,
            (NSWindowLevel)SM_LAYER_CLICK_THROUGH
        );
        _panel.ignoresMouseEvents = YES;
        _panel.acceptsMouseMovedEvents = NO;
        _panel.alphaValue = 0.0;

        NSView *host = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, frame.size.width, frame.size.height)];
        /* Layer-hosting view with a pure CALayer outline: never allocate a bitmap backing store. */
        host.layer = [CALayer layer];
        host.wantsLayer = YES;
        host.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        host.layer.backgroundColor = NSColor.clearColor.CGColor;
        host.layer.contentsScale = _scale;
        host.accessibilityElement = NO;

        _outlineLayer = sm_drag_make_outline_layer(_scale);
        [host.layer addSublayer:_outlineLayer];
        _panel.contentView = host;
    } else {
        if (!NSEqualRects(_panel.frame, frame)) {
            [_panel setFrame:frame display:NO];
            _panel.contentView.frame = NSMakeRect(0.0, 0.0, frame.size.width, frame.size.height);
        }
        CALayer *hostLayer = _panel.contentView.layer;
        if (hostLayer != nil && hostLayer.contentsScale != _scale) {
            hostLayer.contentsScale = _scale;
        }
        if (_outlineLayer != nil && _outlineLayer.contentsScale != _scale) {
            _outlineLayer.contentsScale = _scale;
        }
    }
    [self ensureDriver];
    [_driver attachToScreen:screen];
}

- (void)commitVisuals {
    if (_panel == nil || _outlineLayer == nil) {
        return;
    }
    CGFloat w = (CGFloat)MAX(0.0, _springW.value);
    CGFloat h = (CGFloat)MAX(0.0, _springH.value);
    CGFloat x = (CGFloat)_springX.value;
    CGFloat y = (CGFloat)_springY.value;
    float opacity = (float)MIN(MAX(_springOpacity.value, 0.0), 1.0);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _outlineLayer.frame = CGRectMake(x, y, w, h);
    _outlineLayer.opacity = opacity;
    [CATransaction commit];

    _panel.alphaValue = (CGFloat)MIN(MAX(_panelAlpha, 0.0), 1.0);
}

- (BOOL)step:(CFTimeInterval)dt {
    if (_panel == nil) {
        return NO;
    }
    double posEps = 0.25 / (double)MAX(1.0, _scale);
    double alphaEps = 0.002;

    bool moving = false;
    moving = sm_spring_step(&_springX, dt, posEps) || moving;
    moving = sm_spring_step(&_springY, dt, posEps) || moving;
    moving = sm_spring_step(&_springW, dt, posEps) || moving;
    moving = sm_spring_step(&_springH, dt, posEps) || moving;
    moving = sm_spring_step(&_springOpacity, dt, alphaEps) || moving;

    if (fabs(_panelAlpha - _panelAlphaTarget) > 0.001) {
        double delta = _panelAlphaRate * dt;
        if (_panelAlpha < _panelAlphaTarget) {
            _panelAlpha = MIN(_panelAlphaTarget, _panelAlpha + delta);
        } else {
            _panelAlpha = MAX(_panelAlphaTarget, _panelAlpha - delta);
        }
        if (fabs(_panelAlpha - _panelAlphaTarget) > 0.001) {
            moving = true;
        } else {
            _panelAlpha = _panelAlphaTarget;
        }
    } else {
        _panelAlpha = _panelAlphaTarget;
    }

    [self commitVisuals];

    if (_hiding && _panelAlpha <= 0.001 && !moving) {
        [self releasePanelNow];
        return NO;
    }
    return moving ? YES : NO;
}

- (void)applyDisplayId:(const uint8_t *)displayId
                   len:(size_t)displayIdLen
               outline:(const SmDragOutline *)outline {
    BOOL reduceMotion = ((outline->flags & SM_DRAG_FLAG_REDUCE_MOTION) != 0)
        || sm_overlay_reduce_motion();
    BOOL wantVisible = (outline->flags & SM_DRAG_FLAG_VISIBLE) != 0;

    CGDirectDisplayID targetId = 0;
    NSScreen *screen = nil;
    if (wantVisible) {
        if (displayId == NULL || displayIdLen == 0
            || outline->frame.width <= 0 || outline->frame.height <= 0
            || outline->screen.width <= 0 || outline->screen.height <= 0
            || !sm_display_id_for_uuid(displayId, displayIdLen, &targetId)) {
            wantVisible = NO;
        } else {
            screen = sm_screen_for_display_id(targetId);
            if (screen == nil) {
                wantVisible = NO;
            }
        }
    }

    if (!wantVisible) {
        if (!_visible && !_hiding) {
            return;
        }
        _visible = NO;
        _reduceMotion = reduceMotion;
        if (_panel == nil || (_hasDisplay && sm_screen_for_display_id(_displayId) == nil)) {
            [self releasePanelNow];
            return;
        }
        _hiding = YES;
        if (_hasDisplay) {
            [self ensureDisconnectTimer];
        }
        if (reduceMotion) {
            /* Keep the outline visible at its current opacity while _panelAlpha fades out. */
            sm_spring_snap(&_springOpacity, _springOpacity.value, kSmDragExitSec);
        } else {
            sm_spring_set_target(&_springOpacity, 0.0, kSmDragExitSec, false);
        }
        _panelAlphaTarget = 0.0;
        _panelAlphaRate = 1.0 / kSmDragLeaveFadeSec;
        if (reduceMotion) {
            sm_spring_settle(&_springX);
            sm_spring_settle(&_springY);
            sm_spring_settle(&_springW);
            sm_spring_settle(&_springH);
            [self commitVisuals];
        }
        [self ensureDriver];
        [_driver start];
        return;
    }

    BOOL retarget = !_hasDisplay || _displayId != targetId;
    BOOL wasVisible = _visible && !_hiding;
    if (wasVisible && !retarget
        && sm_rect_equal(_screenRect, outline->screen)
        && sm_rect_equal(_frameRect, outline->frame)
        && _reduceMotion == reduceMotion) {
        return;
    }

    BOOL wasHiding = _hiding;
    _visible = YES;
    _hiding = NO;
    _hasDisplay = YES;
    _displayId = targetId;
    _screenRect = outline->screen;
    _frameRect = outline->frame;
    _reduceMotion = reduceMotion;

    [self ensurePanelOnScreen:screen];

    /* Convert CG top-left global rect into unflipped panel-local coordinates. */
    double panelH = (double)screen.frame.size.height;
    double localX = (double)outline->frame.x - (double)outline->screen.x;
    double localTop = (double)outline->frame.y - (double)outline->screen.y;
    double localW = (double)outline->frame.width;
    double localH = (double)outline->frame.height;
    double localY = panelH - localTop - localH;

    bool instant = (!wasVisible || retarget || reduceMotion);
    sm_spring_set_target(&_springX, localX, kSmDragTravelSec, instant);
    sm_spring_set_target(&_springY, localY, kSmDragTravelSec, instant);
    sm_spring_set_target(&_springW, localW, kSmDragTravelSec, instant);
    sm_spring_set_target(&_springH, localH, kSmDragTravelSec, instant);

    if (!wasVisible && !wasHiding) {
        sm_spring_snap(&_springOpacity, 1.0, kSmDragEnterSec);
        _panelAlpha = 0.0;
        _panelAlphaTarget = 1.0;
        _panelAlphaRate = 1.0 / kSmDragRevealFadeSec;
    } else {
        sm_spring_set_target(&_springOpacity, 1.0, kSmDragEnterSec, reduceMotion ? true : false);
        _panelAlphaTarget = 1.0;
        _panelAlphaRate = 1.0 / kSmDragRevealFadeSec;
    }

    [self commitVisuals];
    [_panel orderFrontRegardless];
    [self ensureDisconnectTimer];

    if (!instant || fabs(_panelAlpha - _panelAlphaTarget) > 0.001
        || fabs(_springOpacity.value - _springOpacity.target) > 0.002) {
        [_driver start];
    }
}

@end

static SmDragOverlayController *g_drag_overlay = nil;

int32_t spaceman_mac_drag_overlay_apply(
    const uint8_t *display_id, uint64_t display_id_len,
    const SmDragOutline *outline
) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (outline == NULL) {
        return SM_ERR_INVALID;
    }
    if (display_id_len > 0 && display_id == NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        if (g_drag_overlay == nil) {
            if ((outline->flags & SM_DRAG_FLAG_VISIBLE) == 0) {
                return SM_OK;
            }
            g_drag_overlay = [[SmDragOverlayController alloc] init];
        }
        [g_drag_overlay applyDisplayId:display_id len:(size_t)display_id_len outline:outline];
    }
    return SM_OK;
}

NSView *sm_preview_build_drag_outline(const uint8_t *payload, size_t len, CGSize size) {
    /* Encoded by `present_encode_preview`: `u8 reduced, SmRect screen, SmRect frame`. */
    SmReader r;
    sm_reader_init(&r, payload, len);
    uint8_t reduced = 0;
    SmRect screen = {0, 0, 0, 0};
    SmRect frame = {0, 0, 0, 0};
    if (!sm_read_u8(&r, &reduced)
        || !sm_read_rect(&r, &screen)
        || !sm_read_rect(&r, &frame)
        || sm_reader_remaining(&r) != 0) {
        return nil;
    }
    (void)reduced;
    if (screen.width <= 0 || screen.height <= 0 || size.width <= 0.0 || size.height <= 0.0) {
        return nil;
    }

    CGFloat sx = size.width / (CGFloat)screen.width;
    CGFloat sy = size.height / (CGFloat)screen.height;
    CGFloat localX = ((CGFloat)frame.x - (CGFloat)screen.x) * sx;
    CGFloat localTop = ((CGFloat)frame.y - (CGFloat)screen.y) * sy;
    CGFloat localW = MAX(0.0, (CGFloat)frame.width * sx);
    CGFloat localH = MAX(0.0, (CGFloat)frame.height * sy);
    CGFloat localY = size.height - localTop - localH;

    NSView *host = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    host.layer = [CALayer layer];
    host.wantsLayer = YES;
    host.layer.backgroundColor = NSColor.clearColor.CGColor;

    if (localW > 0.0 && localH > 0.0) {
        CALayer *outlineLayer = sm_drag_make_outline_layer(2.0);
        outlineLayer.frame = CGRectMake(localX, localY, localW, localH);
        [host.layer addSublayer:outlineLayer];
    }
    return host;
}
