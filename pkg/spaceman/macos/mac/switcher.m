/* Native AppKit `Cmd+Tab` Desk Switcher overlay (`spaceman_mac_switcher_apply`)
 * and headless offscreen preview builder (`sm_preview_build_switcher`).
 *
 * Architecture & memory discipline:
 *   - Two non-activating borderless `NSPanel`s (`canBecomeKeyWindow = NO`,
 *     `canBecomeMainWindow = NO`, `hasShadow = NO`, `opaque = NO`, `clearColor`):
 *       1. Backdrop panel (`SM_LAYER_HUD + 1`): pure solid-color layer-only view
 *          (`NSViewLayerContentsRedrawNever`, NO `drawRect:` bitmap!) that applies
 *          a subtle scrim and catches clicks outside the switcher to emit `Dismiss`.
 *       2. Stage panel (`SM_LAYER_HUD + 2`): sized strictly to the switcher's
 *          content bounds plus shadow/ghost margin (capped at `1440 x 760`), never
 *          the full display. Hosts pooled native glass views (`NSGlassEffectView`
 *          on macOS 26+, `NSVisualEffectView` on macOS 15) behind a transparent
 *          flipped `SmSwitcherInkView` that renders ink and handles pointer input.
 *   - Both panels, all glass views, the `SmDisplayLinkDriver`, the disconnect timer,
 *     and the `NSApplicationDidChangeScreenParametersNotification` observer are
 *     released promptly on `Hide` (immediately under Reduce Motion, or right after
 *     the 110 ms exit fade) and immediately on display disconnect.
 *   - Hover only fires after actual pointer movement (`>= 1.5 pt`) so opening under
 *     a stationary cursor never steals keyboard selection.
 *
 * Privacy invariant: zero observed window titles or `AXDocument` paths ever enter
 * this file's wire decoder, views, events, or logs.
 */
#include "switcher_shared.h"
#include "spaceman_mac_test.h"

#include <math.h>

static const NSWindowLevel kSmSwitcherBackdropLevel = (NSWindowLevel)(SM_LAYER_HUD + 1);
static const NSWindowLevel kSmSwitcherStageLevel = (NSWindowLevel)(SM_LAYER_HUD + 2);
static const CGFloat kSmSwitcherGhostBottomPad = 64.0;
static const CGFloat kSmSwitcherHoverMoveThreshold = 1.5;
static const CGFloat kSmSwitcherBackdropAlphaDark = 0.14;
static const CGFloat kSmSwitcherBackdropAlphaLight = 0.08;
static const CGFloat kSmSwitcherMinStageFit = 0.05;

static CGFloat sm_sw_compute_stage_fit(
    CGSize layoutSize, CGFloat pocketReserve, CGFloat maxPanelW, CGFloat maxPanelH
) {
    CGFloat fitW = (maxPanelW - 2.0 * SM_SW_SHADOW_REACH) / fmax(layoutSize.width + pocketReserve, 1.0);
    CGFloat fitH = (maxPanelH - 2.0 * SM_SW_SHADOW_REACH) / fmax(layoutSize.height, 1.0);
    return fmax(kSmSwitcherMinStageFit, fmin(1.0, fmin(fitW, fitH)));
}

static CGRect sm_sw_view_rect_from_stage_rect(
    CGRect r, CGSize layoutSize, CGPoint stageOrigin,
    CGFloat stageFit, CGFloat scaleValue, CGFloat dropValue
) {
    CGFloat s = stageFit * scaleValue;
    CGFloat cx = layoutSize.width * 0.5;
    CGFloat cy = layoutSize.height * 0.5;
    CGFloat vcx = stageOrigin.x + cx * stageFit;
    CGFloat vcy = stageOrigin.y + cy * stageFit + dropValue;
    return CGRectMake(
        vcx + (r.origin.x - cx) * s,
        vcy + (r.origin.y - cy) * s,
        r.size.width * s,
        r.size.height * s
    );
}

static CGPoint sm_sw_stage_point_from_view_point(
    CGPoint pt, CGSize layoutSize, CGPoint stageOrigin,
    CGFloat stageFit, CGFloat scaleValue, CGFloat dropValue
) {
    CGFloat s = stageFit * scaleValue;
    if (!(s > 0.001)) {
        s = stageFit > 0.001 ? stageFit : 1.0;
    }
    CGFloat cx = layoutSize.width * 0.5;
    CGFloat cy = layoutSize.height * 0.5;
    CGFloat vcx = stageOrigin.x + cx * stageFit;
    CGFloat vcy = stageOrigin.y + cy * stageFit + dropValue;
    return CGPointMake(cx + (pt.x - vcx) / s, cy + (pt.y - vcy) / s);
}

/* ------------------------------------------------------------------------- */
/* Strict SMW1 decoder (`SM_WIRE_SWITCHER = 18u`)                            */
/* ------------------------------------------------------------------------- */


static uint8_t sm_sw_read_ws_ok(SmReader *r, bool *ok, bool allowNone) {
    uint8_t v = sm_read_u8_ok(r, ok);
    if (!*ok) {
        return 0u;
    }
    if (v == SM_WORKSPACE_NONE) {
        if (!allowNone) {
            *ok = false;
        }
        return 0u;
    }
    if (v > SM_WORKSPACE_MAX) {
        *ok = false;
        return 0u;
    }
    return v;
}

static NSString *sm_sw_read_bounded_str_ok(SmReader *r, bool *ok, uint32_t maxBytes) {
    const uint8_t *bytes = NULL;
    uint32_t n = 0u;
    if (!*ok || !sm_read_str(r, &bytes, &n) || n > maxBytes) {
        *ok = false;
        return @"";
    }
    if (n == 0u) {
        return @"";
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding];
    if (s == nil) {
        *ok = false;
        return @"";
    }
    return s;
}

static NSString *sm_sw_read_opt_bounded_str_ok(SmReader *r, bool *ok, uint32_t maxBytes) {
    bool present = false;
    const uint8_t *bytes = NULL;
    uint32_t n = 0u;
    if (!*ok || !sm_read_opt_str(r, &present, &bytes, &n)) {
        *ok = false;
        return nil;
    }
    if (!present) {
        return nil;
    }
    if (n > maxBytes) {
        *ok = false;
        return nil;
    }
    if (n == 0u) {
        return @"";
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding];
    if (s == nil) {
        *ok = false;
    }
    return s;
}

static SmSwitcherSelection sm_sw_read_selection_ok(SmReader *r, bool *ok) {
    SmSwitcherSelection sel = sm_switcher_selection_none();
    sel.workspace = sm_sw_read_ws_ok(r, ok, false);
    uint8_t kind = sm_read_u8_ok(r, ok);
    if (!*ok) {
        return sel;
    }
    sel.target_kind = kind;
    if (kind == SM_SWITCHER_TARGET_NONE) {
        return sel;
    }
    if (kind == SM_SWITCHER_TARGET_SLOT) {
        sel.slot = sm_read_u64_ok(r, ok);
        return sel;
    }
    if (kind == SM_SWITCHER_TARGET_WINDOW) {
        sel.window_id = sm_read_u32_ok(r, ok);
        return sel;
    }
    *ok = false;
    return sel;
}

static SmSwitcherModel *sm_switcher_decode(const uint8_t *data, size_t len) {
    if (data == NULL || len < SM_WIRE_HEADER_SIZE + 1u) {
        return nil;
    }
    SmReader r;
    sm_reader_init(&r, data, len);
    if (!sm_read_header(&r, (uint16_t)SM_WIRE_SWITCHER)) {
        return nil;
    }
    bool ok = true;
    uint8_t op = sm_read_u8_ok(&r, &ok);
    if (!ok) {
        return nil;
    }

    SmSwitcherModel *m = [[SmSwitcherModel alloc] init];
    m.op = op;
    if (op == SM_SWITCHER_OP_HIDE) {
        return sm_reader_remaining(&r) == 0u ? m : nil;
    }
    if (op != SM_SWITCHER_OP_SHOW && op != SM_SWITCHER_OP_UPDATE) {
        return nil;
    }

    uint8_t appearance = sm_read_u8_ok(&r, &ok);
    uint8_t flags = sm_read_u8_ok(&r, &ok);
    if (!ok
        || appearance > SM_SETTINGS_APPEARANCE_LIGHT
        || (flags & (uint8_t)~SM_SWITCHER_FLAG_ALL) != 0u) {
        return nil;
    }
    m.appearance = appearance;
    m.reduceMotion = (flags & SM_SWITCHER_FLAG_REDUCE_MOTION) != 0u;
    m.currentOnly = (flags & SM_SWITCHER_FLAG_CURRENT_ONLY) != 0u;
    m.inDesks = (flags & SM_SWITCHER_FLAG_IN_DESKS) != 0u;

    m.activeWorkspace = sm_sw_read_ws_ok(&r, &ok, true);
    m.focusedVisibleWorkspace = sm_sw_read_ws_ok(&r, &ok, true);

    bool hasSelected = sm_read_bool_ok(&r, &ok);
    m.hasSelected = hasSelected ? YES : NO;
    if (hasSelected) {
        m.selected = sm_sw_read_selection_ok(&r, &ok);
    } else {
        m.selected = sm_switcher_selection_none();
    }

    uint16_t appCount = sm_read_u16_ok(&r, &ok);
    if (!ok || appCount > SM_SWITCHER_MAX_APPS) {
        return nil;
    }
    NSMutableArray<SmSwitcherApp *> *apps = [[NSMutableArray alloc] initWithCapacity:appCount];
    for (uint16_t i = 0; i < appCount; i++) {
        SmSwitcherApp *app = [[SmSwitcherApp alloc] init];
        app.bundleId = sm_sw_read_opt_bounded_str_ok(&r, &ok, SM_SWITCHER_MAX_STRING_BYTES);
        uint16_t winCount = sm_read_u16_ok(&r, &ok);
        if (!ok || winCount > SM_SWITCHER_MAX_APP_WINDOWS) {
            return nil;
        }
        NSMutableArray<NSValue *> *wins = [[NSMutableArray alloc] initWithCapacity:winCount];
        for (uint16_t j = 0; j < winCount; j++) {
            SmSwitcherSelection sel = sm_sw_read_selection_ok(&r, &ok);
            if (!ok) {
                return nil;
            }
            [wins addObject:[NSValue valueWithBytes:&sel objCType:@encode(SmSwitcherSelection)]];
        }
        app.windows = wins;
        [apps addObject:app];
    }
    m.apps = apps;

    uint16_t displayCount = sm_read_u16_ok(&r, &ok);
    if (!ok || displayCount > SM_SWITCHER_MAX_DISPLAYS) {
        return nil;
    }
    NSMutableArray<SmSwitcherDisplay *> *displays =
        [[NSMutableArray alloc] initWithCapacity:displayCount];
    for (uint16_t i = 0; i < displayCount; i++) {
        SmSwitcherDisplay *display = [[SmSwitcherDisplay alloc] init];
        display.displayId = sm_sw_read_bounded_str_ok(&r, &ok, SM_SWITCHER_MAX_STRING_BYTES);
        display.visible = sm_sw_read_ws_ok(&r, &ok, true);
        display.portrait = sm_read_bool_ok(&r, &ok) ? YES : NO;
        uint16_t wsCount = sm_read_u16_ok(&r, &ok);
        if (!ok || wsCount > SM_SWITCHER_MAX_WORKSPACES) {
            return nil;
        }
        NSMutableArray<SmSwitcherWorkspace *> *workspaces =
            [[NSMutableArray alloc] initWithCapacity:wsCount];
        for (uint16_t j = 0; j < wsCount; j++) {
            SmSwitcherWorkspace *ws = [[SmSwitcherWorkspace alloc] init];
            ws.workspace = sm_sw_read_ws_ok(&r, &ok, false);
            ws.label = sm_sw_read_bounded_str_ok(&r, &ok, SM_SWITCHER_MAX_LABEL_BYTES);
            if (!ok || ws.label.length == 0u) {
                return nil;
            }
            ws.fullscreen = sm_read_bool_ok(&r, &ok) ? YES : NO;
            bool hasFront = sm_read_bool_ok(&r, &ok);
            uint64_t frontSlot = sm_read_u64_ok(&r, &ok);
            if (!ok || (!hasFront && frontSlot != 0ull)) {
                return nil;
            }
            ws.hasFrontSlot = hasFront ? YES : NO;
            ws.frontSlot = frontSlot;

            uint16_t tileCount = sm_read_u16_ok(&r, &ok);
            if (!ok || tileCount > SM_SWITCHER_MAX_TILES) {
                return nil;
            }
            NSMutableArray<SmSwitcherTile *> *tiles =
                [[NSMutableArray alloc] initWithCapacity:tileCount];
            for (uint16_t k = 0; k < tileCount; k++) {
                SmSwitcherTile *tile = [[SmSwitcherTile alloc] init];
                tile.slot = sm_read_u64_ok(&r, &ok);
                tile.rect = sm_read_rect_ok(&r, &ok);
                if (!ok || tile.rect.width < 0 || tile.rect.height < 0) {
                    return nil;
                }
                bool hasWin = sm_read_bool_ok(&r, &ok);
                uint32_t winId = sm_read_u32_ok(&r, &ok);
                if (!ok || (!hasWin && winId != 0u)) {
                    return nil;
                }
                tile.hasWindowId = hasWin ? YES : NO;
                tile.windowId = winId;
                tile.bundleId = sm_sw_read_opt_bounded_str_ok(&r, &ok, SM_SWITCHER_MAX_STRING_BYTES);
                tile.active = sm_read_bool_ok(&r, &ok) ? YES : NO;
                if (!ok) {
                    return nil;
                }
                [tiles addObject:tile];
            }
            ws.tiles = tiles;

            uint16_t floatCount = sm_read_u16_ok(&r, &ok);
            if (!ok || floatCount > SM_SWITCHER_MAX_FLOATING) {
                return nil;
            }
            NSMutableArray<SmSwitcherFloat *> *floating =
                [[NSMutableArray alloc] initWithCapacity:floatCount];
            for (uint16_t k = 0; k < floatCount; k++) {
                SmSwitcherFloat *item = [[SmSwitcherFloat alloc] init];
                item.windowId = sm_read_u32_ok(&r, &ok);
                item.bundleId = sm_sw_read_opt_bounded_str_ok(&r, &ok, SM_SWITCHER_MAX_STRING_BYTES);
                item.active = sm_read_bool_ok(&r, &ok) ? YES : NO;
                if (!ok) {
                    return nil;
                }
                [floating addObject:item];
            }
            ws.floating = floating;
            [workspaces addObject:ws];
        }
        display.workspaces = workspaces;
        [displays addObject:display];
    }
    m.displays = displays;

    bool hasDrag = sm_read_bool_ok(&r, &ok);
    if (hasDrag) {
        SmSwitcherDragState *drag = [[SmSwitcherDragState alloc] init];
        drag.selection = sm_sw_read_selection_ok(&r, &ok);
        drag.bundleId = sm_sw_read_opt_bounded_str_ok(&r, &ok, SM_SWITCHER_MAX_STRING_BYTES);
        uint8_t tKind = sm_read_u8_ok(&r, &ok);
        uint8_t tWs = sm_read_u8_ok(&r, &ok);
        if (!ok) {
            return nil;
        }
        if (tKind == SM_SWITCHER_DROP_TARGET_NONE || tKind == SM_SWITCHER_DROP_TARGET_FLOAT) {
            if (tWs != 0u) {
                return nil;
            }
        } else if (tKind == SM_SWITCHER_DROP_TARGET_DESK) {
            if (tWs == SM_WORKSPACE_NONE || tWs > SM_WORKSPACE_MAX) {
                return nil;
            }
        } else {
            return nil;
        }
        drag.target = (SmSwitcherDropTarget){ tKind, tWs };
        drag.moved = YES;
        m.previewDrag = drag;
    }

    if (!ok || sm_reader_remaining(&r) != 0u) {
        return nil;
    }
    return m;
}

/* ------------------------------------------------------------------------- */
/* Event-ring emitters (`SM_EVENT_SWITCHER_ACTION = 10u`)                    */
/* ------------------------------------------------------------------------- */

static void sm_sw_put_selection(SmBuf *b, SmSwitcherSelection sel) {
    sm_buf_put_u8(b, sel.workspace);
    sm_buf_put_u8(b, sel.target_kind);
    if (sel.target_kind == SM_SWITCHER_TARGET_SLOT) {
        sm_buf_put_u64(b, sel.slot);
    } else if (sel.target_kind == SM_SWITCHER_TARGET_WINDOW) {
        sm_buf_put_u32(b, sel.window_id);
    }
}

/* Passes oversized buffers through to `sm_event_push` so the ring counts and logs the drop
 * instead of silently discarding before the queue. */
static void sm_sw_push_buf(SmBuf *b, bool priority) {
    if (b->oom) {
        sm_log("spaceman: dropped switcher action after allocation failure");
    } else if (b->len > 0u) {
        uint32_t len = b->len > (size_t)UINT32_MAX ? UINT32_MAX : (uint32_t)b->len;
        (void)sm_event_push((uint16_t)SM_EVENT_SWITCHER_ACTION, 0u, b->data, len, priority);
    }
    sm_buf_free(b);
}

static void sm_sw_emit_selection(uint8_t cmd, SmSwitcherSelection sel, bool priority) {
    if (sel.workspace == SM_WORKSPACE_NONE || sel.workspace > SM_WORKSPACE_MAX) {
        return;
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, cmd);
    sm_sw_put_selection(&b, sel);
    sm_sw_push_buf(&b, priority);
}

static void sm_sw_emit_drop(SmSwitcherDrop drop) {
    if (drop.from_workspace == SM_WORKSPACE_NONE || drop.from_workspace > SM_WORKSPACE_MAX
        || drop.to_workspace == SM_WORKSPACE_NONE || drop.to_workspace > SM_WORKSPACE_MAX
        || (drop.target_kind != SM_SWITCHER_TARGET_SLOT
            && drop.target_kind != SM_SWITCHER_TARGET_WINDOW)) {
        return;
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, SM_SWITCHER_ACTION_DROP);
    sm_buf_put_u8(&b, drop.from_workspace);
    sm_buf_put_u8(&b, drop.target_kind);
    if (drop.target_kind == SM_SWITCHER_TARGET_SLOT) {
        sm_buf_put_u64(&b, drop.slot);
    } else {
        sm_buf_put_u32(&b, drop.window_id);
    }
    sm_buf_put_u8(&b, drop.to_workspace);
    sm_buf_put_u8(&b, drop.placement);
    sm_sw_push_buf(&b, true);
}

static void sm_sw_emit_dismiss(void) {
    uint8_t cmd = SM_SWITCHER_ACTION_DISMISS;
    (void)sm_event_push((uint16_t)SM_EVENT_SWITCHER_ACTION, 0u, &cmd, 1u, true);
}

/* ------------------------------------------------------------------------- */
/* Appearance & native glass helpers                                         */
/* ------------------------------------------------------------------------- */

static NSAppearance *sm_sw_forced_appearance(uint8_t code) {
    if (code == SM_SETTINGS_APPEARANCE_DARK) {
        return [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    }
    if (code == SM_SETTINGS_APPEARANCE_LIGHT) {
        return [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    }
    return nil;
}

static SmSwitcherGlassMode sm_sw_live_glass_mode(void) {
#if defined(__MAC_26_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_26_0
    if (@available(macOS 26.0, *)) {
        return SmSwitcherGlassNative;
    }
#endif
    return SmSwitcherGlassVisualEffect;
}

static NSView *sm_sw_create_glass_view(SmSwitcherGlassMode mode, BOOL dark) {
#if defined(__MAC_26_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_26_0
    if (mode == SmSwitcherGlassNative) {
        if (@available(macOS 26.0, *)) {
            NSGlassEffectView *glass = [[NSGlassEffectView alloc] initWithFrame:NSZeroRect];
            glass.wantsLayer = YES;
            return glass;
        }
    }
#else
    (void)mode;
#endif
    NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    vev.state = NSVisualEffectStateActive;
    vev.material = dark ? NSVisualEffectMaterialHUDWindow : NSVisualEffectMaterialPopover;
    vev.wantsLayer = YES;
    vev.layer.cornerCurve = kCACornerCurveContinuous;
    vev.layer.masksToBounds = YES;
    return vev;
}

static void sm_sw_configure_glass_view(
    NSView *view, SmSwitcherGlassMode mode, CGRect frame, CGFloat radius, CGFloat alpha, BOOL dark
) {
    view.hidden = NO;
    view.frame = frame;
    view.alphaValue = alpha;
#if defined(__MAC_26_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_26_0
    if (mode == SmSwitcherGlassNative) {
        if (@available(macOS 26.0, *)) {
            if ([view isKindOfClass:[NSGlassEffectView class]]) {
                ((NSGlassEffectView *)view).cornerRadius = radius;
                return;
            }
        }
    }
#else
    (void)mode;
#endif
    if ([view isKindOfClass:[NSVisualEffectView class]]) {
        NSVisualEffectView *vev = (NSVisualEffectView *)view;
        NSVisualEffectMaterial want = dark
            ? NSVisualEffectMaterialHUDWindow
            : NSVisualEffectMaterialPopover;
        if (vev.material != want) {
            vev.material = want;
        }
        vev.layer.cornerRadius = radius;
        vev.layer.cornerCurve = kCACornerCurveContinuous;
        vev.layer.masksToBounds = YES;
    }
}

/* ------------------------------------------------------------------------- */
/* Non-activating panel & views                                              */
/* ------------------------------------------------------------------------- */

@interface SmSwitcherPanel : NSPanel
@end

@implementation SmSwitcherPanel

- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (BOOL)canBecomeMainWindow {
    return NO;
}

@end

static NSPanel *sm_sw_create_panel(NSString *title, NSRect frame, NSWindowLevel level) {
    NSWindowStyleMask mask = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel;
    SmSwitcherPanel *panel = [[SmSwitcherPanel alloc] initWithContentRect:frame
                                                                styleMask:mask
                                                                  backing:NSBackingStoreBuffered
                                                                    defer:YES];
    panel.title = title;
    panel.floatingPanel = YES;
    panel.becomesKeyOnlyIfNeeded = YES;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = NO;
    panel.acceptsMouseMovedEvents = YES;
    panel.ignoresMouseEvents = NO;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.level = level;
    panel.collectionBehavior = (NSWindowCollectionBehavior)SM_OVERLAY_COLLECTION_BEHAVIOR;
    return panel;
}

@interface SmSwitcherFlippedHost : NSView
@end

@implementation SmSwitcherFlippedHost

- (BOOL)isFlipped {
    return YES;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    }
    return self;
}

@end

/* Solid-color layer-only backdrop: NO `drawRect:` override, zero full-screen bitmap. */
@interface SmSwitcherBackdropView : NSView
@property(nonatomic, copy) void (^onDismiss)(void);
- (void)applyDark:(BOOL)dark;
@end

@implementation SmSwitcherBackdropView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        [self applyDark:YES];
    }
    return self;
}

- (void)applyDark:(BOOL)dark {
    CGFloat alpha = dark ? kSmSwitcherBackdropAlphaDark : kSmSwitcherBackdropAlphaLight;
    self.layer.backgroundColor = [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:alpha].CGColor;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (self.onDismiss != nil) {
        self.onDismiss();
    }
}

@end

@class SmSwitcherController;

@interface SmSwitcherInkView : NSView
@property(nonatomic, weak) SmSwitcherController *controller;
@end

/* ------------------------------------------------------------------------- */
/* Live controller                                                           */
/* ------------------------------------------------------------------------- */

@interface SmSwitcherController : NSObject
- (void)applyModel:(SmSwitcherModel *)model;
- (void)drawInkInView:(SmSwitcherInkView *)view context:(CGContextRef)ctx;
- (void)handleMouseMovedAtViewPoint:(NSPoint)point;
- (void)handleMouseExited;
- (void)handleMouseDownAtViewPoint:(NSPoint)point;
- (void)handleMouseDraggedAtViewPoint:(NSPoint)point;
- (void)handleMouseUpAtViewPoint:(NSPoint)point;
@end

@implementation SmSwitcherInkView {
    NSTrackingArea *_trackingArea;
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)isOpaque {
    return NO;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea != nil) {
        [self removeTrackingArea:_trackingArea];
        _trackingArea = nil;
    }
    NSTrackingAreaOptions opts = NSTrackingMouseMoved
        | NSTrackingMouseEnteredAndExited
        | NSTrackingActiveAlways
        | NSTrackingInVisibleRect;
    _trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                 options:opts
                                                   owner:self
                                                userInfo:nil];
    [self addTrackingArea:_trackingArea];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL) {
        return;
    }
    [self.controller drawInkInView:self context:ctx];
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self.controller handleMouseMovedAtViewPoint:pt];
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    [self.controller handleMouseExited];
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self.controller handleMouseDownAtViewPoint:pt];
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self.controller handleMouseDraggedAtViewPoint:pt];
}

- (void)mouseUp:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self.controller handleMouseUpAtViewPoint:pt];
}

@end

@implementation SmSwitcherController {
    NSPanel *_backdropPanel;
    SmSwitcherBackdropView *_backdropView;
    NSPanel *_stagePanel;
    SmSwitcherFlippedHost *_stageRoot;
    SmSwitcherFlippedHost *_glassHost;
    SmSwitcherInkView *_inkView;
    NSMutableArray<NSView *> *_glassPool;
    SmSwitcherGlassMode _glassMode;

    SmSwitcherModel *_model;
    SmSwitcherStageLayout *_layout;
    CGPoint _stageOrigin; /* top-left of stage in `_inkView` coordinates */
    CGFloat _stageFit;    /* <= 1.0 when clamped to a small screen */

    NSString *_displayUuid;
    CGDirectDisplayID _displayId;
    BOOL _hasDisplayId;

    BOOL _shown;
    BOOL _closing;
    CFTimeInterval _closeStartedAt;
    BOOL _reduceMotion;
    BOOL _dark;

    /* Pointer interaction state. */
    NSPoint _initialPointerScreen;
    BOOL _pointerMovedSinceOpen;
    BOOL _hasHovered;
    SmSwitcherSelection _hovered;
    BOOL _dockHovered;
    SmSwitcherDragState *_drag;
    NSPoint _dragPressView;
    uint8_t _pendingWorkspaceClick;

    /* Critically damped springs. */
    SmSpring _alphaSpring;
    SmSpring _scaleSpring;
    SmSpring _dropSpring;
    SmSpring _selectX;
    SmSpring _selectY;
    SmSpring _selectW;
    SmSpring _selectH;
    SmSpring _selectR;
    SmSpring _selectAlpha;
    SmSpring _labelX;
    SmSpring _dockLift;
    SmSpring _dockOpacity;
    SmSpring _ringLeft;
    SmSpring _ringTop;
    SmSpring _ringRight;
    SmSpring _ringBottom;
    SmSpring _ringRadius;
    SmSpring _ringAlpha;

    SmDisplayLinkDriver *_displayLink;
    id _screenParamsObserver;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _glassPool = [[NSMutableArray alloc] init];
        _glassMode = sm_sw_live_glass_mode();
        _stageFit = 1.0;
        _dark = YES;
    }
    return self;
}

- (void)dealloc {
    [self releasePanelsNow];
}

- (void)updateDisplayWatch:(BOOL)active {
    if (!active) {
        sm_overlay_screen_watch_update(&_screenParamsObserver, NO, nil);
        return;
    }
    __weak typeof(self) weakSelf = self;
    sm_overlay_screen_watch_update(&_screenParamsObserver, YES, ^{
        [weakSelf handleScreenParametersChanged];
    });
}

- (void)releasePanelsNow {
    _shown = NO;
    _closing = NO;
    _hasHovered = NO;
    _dockHovered = NO;
    _drag = nil;
    _pendingWorkspaceClick = SM_WORKSPACE_NONE;
    _displayUuid = nil;
    _hasDisplayId = NO;
    _displayId = 0;
    _model = nil;
    _layout = nil;

    [self updateDisplayWatch:NO];
    if (_displayLink != nil) {
        [_displayLink invalidate];
        _displayLink = nil;
    }
    for (NSView *v in _glassPool) {
        [v removeFromSuperview];
    }
    [_glassPool removeAllObjects];
    _inkView.controller = nil;
    _inkView = nil;
    _glassHost = nil;
    _stageRoot = nil;
    _backdropView.onDismiss = nil;
    _backdropView = nil;

    sm_overlay_panel_release(&_stagePanel);
    sm_overlay_panel_release(&_backdropPanel);
}

- (NSScreen *)resolveTargetScreenForModel:(SmSwitcherModel *)model
                                  outUuid:(NSString * __autoreleasing *)outUuid
                             outDisplayId:(CGDirectDisplayID *)outDisplayId
                          outHasDisplayId:(BOOL *)outHasDisplayId {
    uint8_t activeWs = model.activeWorkspace != SM_WORKSPACE_NONE
        ? model.activeWorkspace
        : model.focusedVisibleWorkspace;
    SmSwitcherDisplay *preferred = nil;
    if (activeWs != SM_WORKSPACE_NONE) {
        for (SmSwitcherDisplay *d in model.displays) {
            if (d.visible == activeWs) {
                preferred = d;
                break;
            }
            for (SmSwitcherWorkspace *ws in d.workspaces) {
                if (ws.workspace == activeWs) {
                    preferred = d;
                    break;
                }
            }
            if (preferred != nil) {
                break;
            }
        }
    }
    if (preferred == nil && model.displays.count > 0u) {
        preferred = model.displays[0];
    }

    NSScreen *screen = nil;
    NSString *uuid = nil;
    CGDirectDisplayID did = 0;
    BOOL hasDid = NO;
    if (preferred != nil && preferred.displayId.length > 0u) {
        NSData *utf8 = [preferred.displayId dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length > 0u) {
            screen = sm_screen_for_uuid((const uint8_t *)utf8.bytes, utf8.length);
            if (screen != nil) {
                uuid = preferred.displayId;
                hasDid = sm_display_id_for_uuid((const uint8_t *)utf8.bytes, utf8.length, &did);
            }
        }
    }
    if (screen == nil) {
        screen = sm_primary_screen();
        if (screen == nil) {
            screen = NSScreen.mainScreen;
        }
        if (screen != nil) {
            NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
            if (num != nil) {
                did = (CGDirectDisplayID)num.unsignedIntValue;
                hasDid = YES;
            }
        }
    }
    if (outUuid != NULL) {
        *outUuid = uuid;
    }
    if (outDisplayId != NULL) {
        *outDisplayId = did;
    }
    if (outHasDisplayId != NULL) {
        *outHasDisplayId = hasDid;
    }
    return screen;
}

- (void)handleDisplayDisconnected {
    BOOL wasShown = _shown;
    [self releasePanelsNow];
    if (wasShown) {
        sm_sw_emit_dismiss();
    }
}

- (void)checkDisplayConnected {
    if (!_shown && !_closing) {
        return;
    }
    if (_displayUuid.length > 0u) {
        NSData *utf8 = [_displayUuid dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length > 0u && sm_screen_for_uuid((const uint8_t *)utf8.bytes, utf8.length) == nil) {
            [self handleDisplayDisconnected];
            return;
        }
    } else if (_hasDisplayId && sm_screen_for_display_id(_displayId) == nil) {
        [self handleDisplayDisconnected];
    }
}

- (void)handleScreenParametersChanged {
    if (!sm_is_main_thread()) {
        return;
    }
    if (!_shown || _model == nil) {
        [self checkDisplayConnected];
        return;
    }
    NSScreen *screen = nil;
    if (_displayUuid.length > 0u) {
        NSData *utf8 = [_displayUuid dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length > 0u) {
            screen = sm_screen_for_uuid((const uint8_t *)utf8.bytes, utf8.length);
        }
    } else if (_hasDisplayId) {
        screen = sm_screen_for_display_id(_displayId);
    }
    if (screen == nil) {
        [self handleDisplayDisconnected];
        return;
    }
    [self positionPanelsOnScreen:screen];
    [_displayLink attachToScreen:screen];
    [self syncGlassViews];
    [_inkView setNeedsDisplay:YES];
}

- (void)ensurePanelsOnScreen:(NSScreen *)screen {
    if (_backdropPanel == nil) {
        _backdropPanel = sm_sw_create_panel(
            @"Spaceman Desk Switcher Backdrop", screen.frame, kSmSwitcherBackdropLevel
        );
        _backdropView = [[SmSwitcherBackdropView alloc] initWithFrame:NSMakeRect(
            0.0, 0.0, screen.frame.size.width, screen.frame.size.height
        )];
        __weak typeof(self) weakSelf = self;
        _backdropView.onDismiss = ^{
            [weakSelf dismissFromPointer];
        };
        _backdropPanel.contentView = _backdropView;
    }
    if (_stagePanel == nil) {
        _stagePanel = sm_sw_create_panel(
            @"Spaceman Desk Switcher", NSMakeRect(0.0, 0.0, 200.0, 200.0), kSmSwitcherStageLevel
        );
        _stageRoot = [[SmSwitcherFlippedHost alloc] initWithFrame:NSMakeRect(0.0, 0.0, 200.0, 200.0)];
        _glassHost = [[SmSwitcherFlippedHost alloc] initWithFrame:_stageRoot.bounds];
        _glassHost.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _inkView = [[SmSwitcherInkView alloc] initWithFrame:_stageRoot.bounds];
        _inkView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _inkView.controller = self;
        [_stageRoot addSubview:_glassHost];
        [_stageRoot addSubview:_inkView];
        _stagePanel.contentView = _stageRoot;
    }
    if (_displayLink == nil) {
        __weak typeof(self) weakSelf = self;
        _displayLink = [[SmDisplayLinkDriver alloc] initWithTick:^BOOL(CFTimeInterval dt) {
            return [weakSelf stepAnimation:dt];
        }];
    }
    [_displayLink attachToScreen:screen];
}

- (void)positionPanelsOnScreen:(NSScreen *)screen {
    if (screen == nil || _layout == nil) {
        return;
    }
    NSRect sf = screen.frame;
    if (!NSEqualRects(_backdropPanel.frame, sf)) {
        [_backdropPanel setFrame:sf display:NO];
    }

    /* Reserve symmetric horizontal room for the drag float-pocket so opening a drag
     * never resizes the panel or shifts the resting desks. */
    CGFloat pocketReserve = (_layout.floats == nil || _layout.floats.hasPocket)
        ? (SM_SW_FLOAT_BREATH + SM_SW_ORB_SIZE)
        : 0.0;
    CGFloat maxPanelW = fmin(SM_SW_PANEL_MAX_W, sf.size.width);
    CGFloat maxPanelH = fmin(SM_SW_PANEL_MAX_H, sf.size.height);

    CGFloat padX = SM_SW_SHADOW_REACH + pocketReserve;
    CGFloat padTop = SM_SW_SHADOW_REACH;
    CGFloat padBottom = SM_SW_SHADOW_REACH + kSmSwitcherGhostBottomPad;

    CGFloat rawW = _layout.width + 2.0 * padX;
    CGFloat rawH = _layout.height + padTop + padBottom;

    _stageFit = sm_sw_compute_stage_fit(
        CGSizeMake(_layout.width, _layout.height), pocketReserve, maxPanelW, maxPanelH
    );

    CGFloat panelW = ceil(fmin(maxPanelW, rawW));
    CGFloat panelH = ceil(fmin(maxPanelH, rawH));

    CGFloat scaledW = _layout.width * _stageFit;
    CGFloat scaledH = _layout.height * _stageFit;
    CGFloat originX = round((panelW - scaledW) / 2.0);
    CGFloat originY = round(fmax(SM_SW_SHADOW_REACH, fmin(padTop, (panelH - scaledH) / 2.0)));
    _stageOrigin = CGPointMake(originX, originY);

    /* Place the pill's vertical center at the screen's vertical center (matching macOS Cmd+Tab),
     * clamped inside `screen.frame`. */
    CGFloat pillCenterFromTop = originY + (_layout.pill.height * 0.5) * _stageFit;
    CGFloat screenCenterY = NSMidY(sf);
    CGFloat panelTop = screenCenterY + pillCenterFromTop;
    CGFloat panelY = round(panelTop - panelH);
    panelY = fmax(NSMinY(sf), fmin(panelY, NSMaxY(sf) - panelH));
    CGFloat panelX = round(NSMidX(sf) - panelW / 2.0);
    panelX = fmax(NSMinX(sf), fmin(panelX, NSMaxX(sf) - panelW));

    NSRect target = NSMakeRect(panelX, panelY, panelW, panelH);
    if (!NSEqualRects(_stagePanel.frame, target)) {
        [_stagePanel setFrame:target display:NO];
    }
}

- (BOOL)effectiveSelection:(SmSwitcherSelection *)outSel {
    if (_hasHovered) {
        if (outSel != NULL) {
            *outSel = _hovered;
        }
        return YES;
    }
    if (_model != nil && _model.hasSelected) {
        if (outSel != NULL) {
            *outSel = _model.selected;
        }
        return YES;
    }
    return NO;
}

- (void)retargetSpringsInstant:(BOOL)instant {
    if (_model == nil || _layout == nil) {
        return;
    }
    bool snap = instant || _reduceMotion;
    BOOL dragging = (_drag != nil && _drag.moved);
    SmSwitcherSelection sel = sm_switcher_selection_none();
    BOOL hasSel = [self effectiveSelection:&sel];

    NSInteger appIdx = sm_switcher_selected_app_index(_model, hasSel, sel);
    NSUInteger sqIdx = appIdx != NSNotFound ? (NSUInteger)appIdx : 0u;
    CGRect sq = sm_switcher_pill_square(_layout.pill, sqIdx);
    CGFloat sqR = sm_switcher_pill_select_radius(_layout.pill);
    CGFloat sqA = (appIdx == NSNotFound) ? 0.0 : (dragging ? 0.4 : 1.0);
    CGFloat lblX = (appIdx == NSNotFound)
        ? (_layout.pill.width / 2.0)
        : (sm_switcher_pill_cell_x(_layout.pill, sqIdx) + _layout.pill.icon / 2.0);

    bool snapSquare = snap || (_selectAlpha.initialized && _selectAlpha.value < 0.01 && sqA > 0.01);
    sm_spring_set_target(&_selectX, sq.origin.x, SM_SW_SPRING_SELECT, snapSquare);
    sm_spring_set_target(&_selectY, sq.origin.y, SM_SW_SPRING_SELECT, snapSquare);
    sm_spring_set_target(&_selectW, sq.size.width, SM_SW_SPRING_SELECT, snapSquare);
    sm_spring_set_target(&_selectH, sq.size.height, SM_SW_SPRING_SELECT, snapSquare);
    sm_spring_set_target(&_selectR, sqR, SM_SW_SPRING_SELECT, snapSquare);
    sm_spring_set_target(&_selectAlpha, sqA, SM_SW_SPRING_HOVER, snap);
    sm_spring_set_target(&_labelX, lblX, SM_SW_SPRING_SELECT, snapSquare);

    BOOL awake = _model.inDesks || _dockHovered || dragging;
    sm_spring_set_target(&_dockLift, awake ? SM_SW_DOCK_LIFT : 0.0, SM_SW_SPRING_WAKE, snap);
    sm_spring_set_target(&_dockOpacity, awake ? 1.0 : SM_SW_DOCK_REST_OPACITY, SM_SW_SPRING_WAKE, snap);

    SmSwitcherRingTarget ring = { CGRectZero, 0.0, false };
    if (hasSel) {
        ring = [_layout focusRingForSelection:sel];
        if (!ring.valid) {
            ring = [_layout screenRingForWorkspace:sel.workspace];
        }
    }
    if (ring.valid) {
        double tL = CGRectGetMinX(ring.rect);
        double tT = CGRectGetMinY(ring.rect);
        double tR = CGRectGetMaxX(ring.rect);
        double tB = CGRectGetMaxY(ring.rect);
        bool snapRing = snap || !_ringLeft.initialized || (_ringAlpha.value < 0.01);
        /* Lead/trail edge durations match oracle `RING_LEAD` / `RING_TRAIL`. */
        double dL = (tL < _ringLeft.value) ? SM_SW_SPRING_RING_LEAD : SM_SW_SPRING_RING_TRAIL;
        double dR = (tR > _ringRight.value) ? SM_SW_SPRING_RING_LEAD : SM_SW_SPRING_RING_TRAIL;
        double dT = (tT < _ringTop.value) ? SM_SW_SPRING_RING_LEAD : SM_SW_SPRING_RING_TRAIL;
        double dB = (tB > _ringBottom.value) ? SM_SW_SPRING_RING_LEAD : SM_SW_SPRING_RING_TRAIL;
        sm_spring_set_target(&_ringLeft, tL, dL, snapRing);
        sm_spring_set_target(&_ringTop, tT, dT, snapRing);
        sm_spring_set_target(&_ringRight, tR, dR, snapRing);
        sm_spring_set_target(&_ringBottom, tB, dB, snapRing);
        sm_spring_set_target(&_ringRadius, ring.radius, SM_SW_SPRING_RING, snapRing);
        sm_spring_set_target(&_ringAlpha, dragging ? 0.0 : 1.0, SM_SW_SPRING_HOVER, snap);
    } else {
        sm_spring_set_target(&_ringAlpha, 0.0, SM_SW_SPRING_HOVER, snap);
    }
}

- (CGRect)viewRectFromStageRect:(CGRect)r {
    CGSize layoutSize = _layout != nil ? CGSizeMake(_layout.width, _layout.height) : CGSizeZero;
    return sm_sw_view_rect_from_stage_rect(
        r, layoutSize, _stageOrigin, _stageFit,
        (CGFloat)_scaleSpring.value, (CGFloat)_dropSpring.value
    );
}

- (CGPoint)stagePointFromViewPoint:(NSPoint)pt {
    CGSize layoutSize = _layout != nil ? CGSizeMake(_layout.width, _layout.height) : CGSizeZero;
    return sm_sw_stage_point_from_view_point(
        pt, layoutSize, _stageOrigin, _stageFit,
        (CGFloat)_scaleSpring.value, (CGFloat)_dropSpring.value
    );
}

- (void)syncGlassViews {
    if (_glassHost == nil || _model == nil || _layout == nil) {
        return;
    }
    SmSwitcherGlassSpec specs[SM_SWITCHER_MAX_GLASS];
    NSUInteger count = sm_switcher_collect_glass_specs(
        _model, _layout, (CGFloat)_dockLift.value, specs, SM_SWITCHER_MAX_GLASS
    );
    while (_glassPool.count < count) {
        NSView *v = sm_sw_create_glass_view(_glassMode, _dark);
        [_glassHost addSubview:v];
        [_glassPool addObject:v];
    }
    CGFloat s = _stageFit * (CGFloat)_scaleSpring.value;
    for (NSUInteger i = 0; i < count; i++) {
        CGRect vr = [self viewRectFromStageRect:specs[i].rect];
        sm_sw_configure_glass_view(
            _glassPool[i], _glassMode, vr, specs[i].radius * s, specs[i].alpha, _dark
        );
    }
    for (NSUInteger i = count; i < _glassPool.count; i++) {
        _glassPool[i].hidden = YES;
    }
}

- (void)applyPanelAlpha {
    CGFloat a = sm_draw_clamp01((CGFloat)_alphaSpring.value);
    _backdropPanel.alphaValue = a;
    _stagePanel.alphaValue = a;
}

- (BOOL)stepAnimation:(CFTimeInterval)dt {
    if (!_shown && !_closing) {
        return NO;
    }
    bool moving = false;
    moving = sm_spring_step(&_alphaSpring, dt, SM_OVERLAY_EPS_UNIT) || moving;
    moving = sm_spring_step(&_scaleSpring, dt, SM_OVERLAY_EPS_UNIT) || moving;
    moving = sm_spring_step(&_dropSpring, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_selectX, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_selectY, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_selectW, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_selectH, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_selectR, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_selectAlpha, dt, SM_OVERLAY_EPS_UNIT) || moving;
    moving = sm_spring_step(&_labelX, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_dockLift, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_dockOpacity, dt, SM_OVERLAY_EPS_UNIT) || moving;
    moving = sm_spring_step(&_ringLeft, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_ringTop, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_ringRight, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_ringBottom, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_ringRadius, dt, SM_OVERLAY_EPS_POS) || moving;
    moving = sm_spring_step(&_ringAlpha, dt, SM_OVERLAY_EPS_UNIT) || moving;

    [self applyPanelAlpha];
    if (_closing) {
        CFTimeInterval elapsed = CACurrentMediaTime() - _closeStartedAt;
        if (_alphaSpring.value <= 0.005 || elapsed >= SM_SW_LEAVE_FADE_SEC || !moving) {
            [self releasePanelsNow];
            return NO;
        }
    }
    [self syncGlassViews];
    [_inkView setNeedsDisplay:YES];
    return moving ? YES : NO;
}

- (void)beginHide {
    if (!_shown && !_closing) {
        return;
    }
    _shown = NO;
    _hasHovered = NO;
    _dockHovered = NO;
    _drag = nil;
    _pendingWorkspaceClick = SM_WORKSPACE_NONE;
    _backdropPanel.ignoresMouseEvents = YES;
    _stagePanel.ignoresMouseEvents = YES;

    if (_reduceMotion || sm_overlay_reduce_motion()) {
        [self releasePanelsNow];
        return;
    }
    _closing = YES;
    _closeStartedAt = CACurrentMediaTime();
    sm_spring_set_target(&_alphaSpring, 0.0, SM_SW_SPRING_EXIT, false);
    sm_spring_set_target(&_scaleSpring, SM_SW_REST_SCALE, SM_SW_SPRING_EXIT, false);
    sm_spring_set_target(&_dropSpring, SM_SW_ENTER_DROP, SM_SW_SPRING_EXIT, false);
    [_displayLink start];
}

- (void)dismissFromPointer {
    if (!_shown) {
        return;
    }
    [self beginHide];
    sm_sw_emit_dismiss();
}

- (void)applyModel:(SmSwitcherModel *)model {
    if (model.op == SM_SWITCHER_OP_HIDE) {
        [self beginHide];
        return;
    }
    /* Ignore preview-only synthetic drag in live mode. */
    model.previewDrag = nil;

    NSString *uuid = nil;
    CGDirectDisplayID did = 0;
    BOOL hasDid = NO;
    NSScreen *screen = [self resolveTargetScreenForModel:model
                                                 outUuid:&uuid
                                            outDisplayId:&did
                                         outHasDisplayId:&hasDid];
    if (screen == nil) {
        [self releasePanelsNow];
        return;
    }

    BOOL opening = !_shown;
    _closing = NO;
    _shown = YES;
    _reduceMotion = model.reduceMotion || sm_overlay_reduce_motion();
    _displayUuid = [uuid copy];
    _displayId = did;
    _hasDisplayId = hasDid;
    _model = model;

    /* Keyboard/session updates take precedence over stale pointer hover. */
    if (_hasHovered && (!model.hasSelected || !sm_switcher_selection_equal(_hovered, model.selected))) {
        _hasHovered = NO;
        _initialPointerScreen = NSEvent.mouseLocation;
        _pointerMovedSinceOpen = NO;
    }
    if (opening) {
        _hasHovered = NO;
        _dockHovered = NO;
        _drag = nil;
        _pendingWorkspaceClick = SM_WORKSPACE_NONE;
        _initialPointerScreen = NSEvent.mouseLocation;
        _pointerMovedSinceOpen = NO;
    }

    BOOL dragging = (_drag != nil && _drag.moved);
    _layout = sm_switcher_build_layout(_model, dragging);

    [self ensurePanelsOnScreen:screen];
    NSAppearance *forced = sm_sw_forced_appearance(model.appearance);
    _stagePanel.appearance = forced;
    _backdropPanel.appearance = forced;
    _dark = sm_appearance_is_dark(_stagePanel.effectiveAppearance);
    [_backdropView applyDark:_dark];

    _backdropPanel.ignoresMouseEvents = NO;
    _stagePanel.ignoresMouseEvents = NO;
    [self positionPanelsOnScreen:screen];

    if (opening) {
        if (_reduceMotion) {
            sm_spring_snap(&_alphaSpring, 1.0, SM_SW_SPRING_ENTER);
            sm_spring_snap(&_scaleSpring, 1.0, SM_SW_SPRING_ENTER);
            sm_spring_snap(&_dropSpring, 0.0, SM_SW_SPRING_ENTER);
        } else {
            sm_spring_snap(&_alphaSpring, 0.0, SM_SW_SPRING_ENTER);
            sm_spring_snap(&_scaleSpring, SM_SW_REST_SCALE, SM_SW_SPRING_ENTER);
            sm_spring_snap(&_dropSpring, SM_SW_ENTER_DROP, SM_SW_SPRING_ENTER);
            sm_spring_set_target(&_alphaSpring, 1.0, SM_SW_SPRING_ENTER, false);
            sm_spring_set_target(&_scaleSpring, 1.0, SM_SW_SPRING_ENTER, false);
            sm_spring_set_target(&_dropSpring, 0.0, SM_SW_SPRING_ENTER, false);
        }
    } else {
        sm_spring_set_target(&_alphaSpring, 1.0, SM_SW_SPRING_ENTER, _reduceMotion);
        sm_spring_set_target(&_scaleSpring, 1.0, SM_SW_SPRING_ENTER, _reduceMotion);
        sm_spring_set_target(&_dropSpring, 0.0, SM_SW_SPRING_ENTER, _reduceMotion);
    }

    [self retargetSpringsInstant:opening];
    [self applyPanelAlpha];
    [self syncGlassViews];
    [_inkView setNeedsDisplay:YES];

    [_backdropPanel orderFrontRegardless];
    [_stagePanel orderFrontRegardless];
    [self updateDisplayWatch:YES];
    if (!_reduceMotion) {
        [_displayLink start];
    }
}

- (void)drawInkInView:(SmSwitcherInkView *)view context:(CGContextRef)ctx {
    if (_model == nil || _layout == nil) {
        return;
    }
    BOOL dark = sm_appearance_is_dark(view.effectiveAppearance);
    if (dark != _dark) {
        _dark = dark;
        [_backdropView applyDark:dark];
    }
    CGFloat s = _stageFit * (CGFloat)_scaleSpring.value;
    CGFloat hairline = 1.0;
    CGFloat shadowScale = 1.0;
    sm_draw_metrics_for_view(view, ctx, s, &hairline, &shadowScale);

    SmSwitcherSelection sel = sm_switcher_selection_none();
    BOOL hasSel = [self effectiveSelection:&sel];

    SmSwitcherDrawState ds;
    memset(&ds, 0, sizeof(ds));
    ds.dark = dark;
    ds.glassMode = _glassMode;
    ds.hairline = hairline / fmax(s, 0.1);
    ds.shadowScale = shadowScale * s;
    ds.hasSelected = hasSel;
    ds.selected = sel;
    ds.selectRect = CGRectMake(
        (CGFloat)_selectX.value,
        (CGFloat)_selectY.value,
        fmax(0.0, (CGFloat)_selectW.value),
        fmax(0.0, (CGFloat)_selectH.value)
    );
    ds.selectRadius = fmax(0.0, (CGFloat)_selectR.value);
    ds.selectAlpha = sm_draw_clamp01((CGFloat)_selectAlpha.value);
    ds.labelCenterX = (CGFloat)_labelX.value;
    ds.dockLift = (CGFloat)_dockLift.value;
    ds.dockOpacity = sm_draw_clamp01((CGFloat)_dockOpacity.value);
    ds.ringRect = CGRectMake(
        (CGFloat)_ringLeft.value,
        (CGFloat)_ringTop.value,
        fmax(0.0, (CGFloat)(_ringRight.value - _ringLeft.value)),
        fmax(0.0, (CGFloat)(_ringBottom.value - _ringTop.value))
    );
    ds.ringRadius = fmax(0.0, (CGFloat)_ringRadius.value);
    ds.ringAlpha = sm_draw_clamp01((CGFloat)_ringAlpha.value);

    CGFloat cx = _layout.width * 0.5;
    CGFloat cy = _layout.height * 0.5;
    CGFloat vcx = _stageOrigin.x + cx * _stageFit;
    CGFloat vcy = _stageOrigin.y + cy * _stageFit + (CGFloat)_dropSpring.value;

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, vcx, vcy);
    CGContextScaleCTM(ctx, s, s);
    CGContextTranslateCTM(ctx, -cx, -cy);
    sm_switcher_draw_stage(ctx, _model, _layout, &ds, _drag);
    CGContextRestoreGState(ctx);
}

/* ------------------------------------------------------------------------- */
/* Hit-testing & pointer events                                              */
/* ------------------------------------------------------------------------- */

typedef struct SmSwHit {
    BOOL hitWindow;
    BOOL hitApp;
    NSUInteger appIndex;
    SmSwitcherSelection selection;
    __unsafe_unretained NSString *bundleId;
    uint8_t hitWorkspaceCard; /* 0 when not inside a card */
    BOOL hitEmptyCard;
    BOOL insidePill;
    BOOL insideMoreOrb;
    BOOL insideDock;
} SmSwHit;

- (SmSwHit)hitTestStagePoint:(CGPoint)pt {
    SmSwHit hit;
    memset(&hit, 0, sizeof(hit));
    if (_model == nil || _layout == nil) {
        return hit;
    }

    /* 1. Top app pill. */
    SmSwitcherPillLayout pill = _layout.pill;
    CGRect pillRect = CGRectMake(_layout.pillX, 0.0, pill.width, pill.height);
    if (CGRectContainsPoint(pillRect, pt)) {
        hit.insidePill = YES;
        CGFloat px = pt.x - _layout.pillX;
        CGFloat py = pt.y;
        if (py >= SM_SW_PILL_PAD && py <= SM_SW_PILL_PAD + pill.icon) {
            for (NSUInteger i = 0; i < _model.apps.count; i++) {
                CGFloat cx = sm_switcher_pill_cell_x(pill, i);
                if (px >= cx && px <= cx + pill.icon) {
                    SmSwitcherApp *app = _model.apps[i];
                    SmSwitcherSelection cur = sm_switcher_selection_none();
                    BOOL hasCur = [self effectiveSelection:&cur];
                    SmSwitcherSelection chosen = sm_switcher_selection_none();
                    BOOL hasChosen = NO;
                    if (hasCur && [app containsSelection:cur]) {
                        chosen = cur;
                        hasChosen = YES;
                    } else {
                        hasChosen = [app firstSelection:&chosen];
                    }
                    if (hasChosen) {
                        hit.hitWindow = YES;
                        hit.hitApp = YES;
                        hit.appIndex = i;
                        hit.selection = chosen;
                        hit.bundleId = app.bundleId;
                    }
                    return hit;
                }
            }
        }
        return hit;
    }

    /* 2. Desk row (account for current lift). */
    CGFloat lift = (CGFloat)_dockLift.value;
    CGRect dockRect = CGRectOffset(_layout.dock, 0.0, -lift);
    hit.insideDock = CGRectContainsPoint(dockRect, pt);
    CGPoint cp = CGPointMake(pt.x - _layout.canvasOrigin.x, pt.y - (_layout.canvasOrigin.y - lift));

    SmSwitcherFloatSection *floats = _layout.floats;
    if (floats != nil) {
        for (SmSwitcherFloatBox *orb in floats.orbs) {
            if (CGRectContainsPoint(orb.rect, cp)) {
                hit.hitWindow = YES;
                hit.selection = sm_switcher_selection_window(orb.workspace, orb.windowId);
                hit.bundleId = orb.bundleId;
                return hit;
            }
        }
        if (floats.hasMore && CGRectContainsPoint(floats.moreRect, cp)) {
            hit.insideMoreOrb = YES;
            return hit;
        }
    }

    for (SmSwitcherCardLayout *card in _layout.cards) {
        if (!CGRectContainsPoint(card.screen, cp)) {
            continue;
        }
        hit.hitWorkspaceCard = card.workspace;
        if (card.kind == SmSwitcherCardEmpty) {
            hit.hitEmptyCard = YES;
            hit.selection = sm_switcher_selection_ws(card.workspace);
            return hit;
        }
        /* Check tiles (or Fullscreen deck chips) first. */
        for (SmSwitcherTileBox *tile in card.tiles) {
            if (CGRectContainsPoint(tile.rect, cp)) {
                hit.hitWindow = YES;
                hit.selection = sm_switcher_selection_slot(card.workspace, tile.slot);
                hit.bundleId = tile.bundleId;
                return hit;
            }
        }
        if (card.kind == SmSwitcherCardFullscreenDeck && CGRectContainsPoint(card.heroRect, cp)) {
            SmSwitcherSelection cur = sm_switcher_selection_none();
            BOOL hasCur = [self effectiveSelection:&cur];
            SmSwitcherTileBox *hero = sm_switcher_hero_chip(card, hasCur, cur);
            if (hero != nil) {
                hit.hitWindow = YES;
                hit.selection = sm_switcher_selection_slot(card.workspace, hero.slot);
                hit.bundleId = hero.bundleId;
                return hit;
            }
        }
        return hit;
    }
    return hit;
}

- (void)setHoveredSelection:(SmSwitcherSelection)sel active:(BOOL)active {
    if (active) {
        if (!_hasHovered || !sm_switcher_selection_equal(_hovered, sel)) {
            _hasHovered = YES;
            _hovered = sel;
            sm_sw_emit_selection(SM_SWITCHER_ACTION_HOVER, sel, false);
            [self retargetSpringsInstant:NO];
            if (_reduceMotion) {
                [self syncGlassViews];
                [_inkView setNeedsDisplay:YES];
            } else {
                [_displayLink start];
            }
        }
    } else if (_hasHovered) {
        _hasHovered = NO;
        [self retargetSpringsInstant:NO];
        if (_reduceMotion) {
            [self syncGlassViews];
            [_inkView setNeedsDisplay:YES];
        } else {
            [_displayLink start];
        }
    }
}

- (void)handleMouseMovedAtViewPoint:(NSPoint)point {
    if (!_shown || (_drag != nil && _drag.moved)) {
        return;
    }
    if (!_pointerMovedSinceOpen) {
        NSPoint now = NSEvent.mouseLocation;
        if (hypot(now.x - _initialPointerScreen.x, now.y - _initialPointerScreen.y)
            < kSmSwitcherHoverMoveThreshold) {
            return;
        }
        _pointerMovedSinceOpen = YES;
    }

    CGPoint sp = [self stagePointFromViewPoint:point];
    SmSwHit hit = [self hitTestStagePoint:sp];

    if (_dockHovered != hit.insideDock) {
        _dockHovered = hit.insideDock;
        [self retargetSpringsInstant:NO];
        if (_reduceMotion) {
            [self syncGlassViews];
            [_inkView setNeedsDisplay:YES];
        } else {
            [_displayLink start];
        }
    }

    if (hit.hitApp) {
        SmSwitcherApp *app = _model.apps[hit.appIndex];
        SmSwitcherSelection cur = sm_switcher_selection_none();
        BOOL hasCur = [self effectiveSelection:&cur];
        if (hasCur && [app containsSelection:cur]) {
            return;
        }
        SmSwitcherSelection first = sm_switcher_selection_none();
        if ([app firstSelection:&first]) {
            [self setHoveredSelection:first active:YES];
        }
    } else if (hit.hitWindow || hit.hitEmptyCard) {
        [self setHoveredSelection:hit.selection active:YES];
    } else {
        [self setHoveredSelection:sm_switcher_selection_none() active:NO];
    }
}

- (void)handleMouseExited {
    if (!_shown || (_drag != nil && _drag.moved)) {
        return;
    }
    BOOL changed = _dockHovered || _hasHovered;
    _dockHovered = NO;
    _hasHovered = NO;
    if (changed) {
        [self retargetSpringsInstant:NO];
        if (_reduceMotion) {
            [self syncGlassViews];
            [_inkView setNeedsDisplay:YES];
        } else {
            [_displayLink start];
        }
    }
}

- (void)commitSelection:(SmSwitcherSelection)sel {
    if (!_shown) {
        return;
    }
    [self beginHide];
    sm_sw_emit_selection(SM_SWITCHER_ACTION_COMMIT, sel, true);
}

- (void)handleMouseDownAtViewPoint:(NSPoint)point {
    if (!_shown) {
        return;
    }
    _pendingWorkspaceClick = SM_WORKSPACE_NONE;
    _drag = nil;

    CGPoint sp = [self stagePointFromViewPoint:point];
    SmSwHit hit = [self hitTestStagePoint:sp];
    if (hit.hitWindow) {
        SmSwitcherDragState *drag = [[SmSwitcherDragState alloc] init];
        drag.selection = hit.selection;
        drag.bundleId = hit.bundleId;
        drag.press = sp;
        drag.delta = CGPointZero;
        drag.moved = NO;
        drag.target = (SmSwitcherDropTarget){ SM_SWITCHER_DROP_TARGET_NONE, 0u };
        _drag = drag;
        _dragPressView = point;
        return;
    }
    if (hit.hitWorkspaceCard != SM_WORKSPACE_NONE) {
        _pendingWorkspaceClick = hit.hitWorkspaceCard;
        return;
    }
    if (hit.insidePill || hit.insideMoreOrb) {
        return;
    }
    /* Click in the transparent margin outside the pill and desk capsules dismisses. */
    [self dismissFromPointer];
}

- (void)handleMouseDraggedAtViewPoint:(NSPoint)point {
    if (!_shown || _drag == nil) {
        return;
    }
    CGPoint sp = [self stagePointFromViewPoint:point];
    _drag.delta = CGPointMake(sp.x - _drag.press.x, sp.y - _drag.press.y);
    BOOL wasMoved = _drag.moved;
    if (!_drag.moved && _drag.selection.target_kind != SM_SWITCHER_TARGET_NONE) {
        /* Measure slop in view points so enter-spring settling and low _stageFit keep clicks intact. */
        CGFloat travel = fmax(fabs(point.x - _dragPressView.x), fabs(point.y - _dragPressView.y));
        if (travel >= SM_SW_DRAG_SLOP) {
            _drag.moved = YES;
        }
    }
    if (_drag.moved) {
        if (!wasMoved) {
            _layout = sm_switcher_build_layout(_model, YES);
            [self retargetSpringsInstant:NO];
            if (!_reduceMotion) {
                [_displayLink start];
            }
        }
        CGPoint dp = [_drag point];
        CGPoint cp = CGPointMake(
            dp.x - _layout.canvasOrigin.x,
            dp.y - (_layout.canvasOrigin.y - SM_SW_DOCK_LIFT)
        );
        _drag.target = [_layout dropAtCanvasPoint:cp];
        [self syncGlassViews];
        [_inkView setNeedsDisplay:YES];
    }
}

- (void)handleMouseUpAtViewPoint:(NSPoint)point {
    if (!_shown) {
        _drag = nil;
        _pendingWorkspaceClick = SM_WORKSPACE_NONE;
        return;
    }
    if (_drag != nil) {
        SmSwitcherDragState *drag = _drag;
        _drag = nil;
        if (!drag.moved) {
            [self commitSelection:drag.selection];
            return;
        }
        SmSwitcherDrop drop;
        memset(&drop, 0, sizeof(drop));
        if ([drag resolveDrop:&drop]) {
            sm_sw_emit_drop(drop);
        }
        _layout = sm_switcher_build_layout(_model, NO);
        [self retargetSpringsInstant:NO];
        [self syncGlassViews];
        [_inkView setNeedsDisplay:YES];
        if (!_reduceMotion) {
            [_displayLink start];
        }
        return;
    }
    if (_pendingWorkspaceClick != SM_WORKSPACE_NONE) {
        uint8_t ws = _pendingWorkspaceClick;
        _pendingWorkspaceClick = SM_WORKSPACE_NONE;
        CGPoint sp = [self stagePointFromViewPoint:point];
        SmSwHit hit = [self hitTestStagePoint:sp];
        if (hit.hitWorkspaceCard == ws) {
            [self commitSelection:sm_switcher_selection_ws(ws)];
        }
    }
}

@end

/* ------------------------------------------------------------------------- */
/* Public C ABI entry point                                                  */
/* ------------------------------------------------------------------------- */

static SmSwitcherController *g_sm_switcher = nil;

int32_t spaceman_mac_switcher_apply(const uint8_t *data, uint64_t len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (data == NULL || len == 0u || len > SIZE_MAX) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmSwitcherModel *model = sm_switcher_decode(data, (size_t)len);
        if (model == nil) {
            return SM_ERR_INVALID;
        }
        if (model.op == SM_SWITCHER_OP_HIDE && g_sm_switcher == nil) {
            return SM_OK;
        }
        if (g_sm_switcher == nil) {
            g_sm_switcher = [[SmSwitcherController alloc] init];
        }
        [g_sm_switcher applyModel:model];
        return SM_OK;
    }
}

/* ------------------------------------------------------------------------- */
/* Headless offscreen preview view (`SM_PREVIEW_SWITCHER = 12u`)             */
/* ------------------------------------------------------------------------- */

@interface SmSwitcherPreviewView : NSView
@property(nonatomic, strong) SmSwitcherModel *model;
@property(nonatomic, strong) SmSwitcherStageLayout *stageLayout;
@property(nonatomic, strong) SmSwitcherDragState *drag;
@property(nonatomic, assign) BOOL dark;
@end

@implementation SmSwitcherPreviewView

- (BOOL)isFlipped {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL || self.model == nil || self.stageLayout == nil) {
        return;
    }
    CGSize size = self.bounds.size;
    sm_switcher_draw_preview_backdrop(ctx, size, self.dark);

    CGFloat totalW = self.stageLayout.width + self.stageLayout.pocketWidth;
    CGFloat totalH = self.stageLayout.height;
    CGFloat availW = fmax(1.0, size.width - 2.0 * SM_SW_SHADOW_REACH);
    CGFloat availH = fmax(1.0, size.height - 2.0 * SM_SW_SHADOW_REACH);
    CGFloat fit = fmin(1.0, fmin(availW / fmax(totalW, 1.0), availH / fmax(totalH, 1.0)));

    CGFloat hairline = 1.0;
    CGFloat shadowScale = 1.0;
    sm_draw_metrics_for_view(self, ctx, fit, &hairline, &shadowScale);

    SmSwitcherDrawState ds = sm_switcher_settled_draw_state(
        self.model,
        self.stageLayout,
        self.dark,
        SmSwitcherGlassStandIn,
        hairline,
        shadowScale,
        NO,
        self.drag
    );

    CGFloat room = availH / fmax(fit, 0.1);
    CGFloat lift = [self.stageLayout centringLiftForRoom:room];
    CGFloat scaledW = self.stageLayout.width * fit;
    CGFloat scaledH = (self.stageLayout.height + lift) * fit;
    CGFloat ox = round((size.width - scaledW) / 2.0);
    CGFloat oy = round((size.height - scaledH) / 2.0 + lift * fit);

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, ox, oy);
    CGContextScaleCTM(ctx, fit, fit);
    sm_switcher_draw_stage(ctx, self.model, self.stageLayout, &ds, self.drag);
    CGContextRestoreGState(ctx);
}

@end

static void sm_sw_place_preview_drag(SmSwitcherDragState *drag, SmSwitcherStageLayout *layout) {
    if (drag == nil || layout == nil) {
        return;
    }
    CGRect targetRect = CGRectZero;
    BOOL found = NO;
    if (drag.target.kind == SM_SWITCHER_DROP_TARGET_DESK) {
        for (SmSwitcherCardLayout *card in layout.cards) {
            if (card.workspace == drag.target.workspace) {
                targetRect = card.screen;
                found = YES;
                break;
            }
        }
    } else if (drag.target.kind == SM_SWITCHER_DROP_TARGET_FLOAT && layout.floats != nil) {
        if (layout.floats.hasPocket) {
            targetRect = layout.floats.pocketRect;
            found = YES;
        } else if (layout.floats.orbs.count > 0u) {
            targetRect = layout.floats.orbs[0].rect;
            found = YES;
        }
    }
    if (found) {
        drag.press = CGPointMake(
            layout.canvasOrigin.x + targetRect.origin.x + targetRect.size.width * 0.62,
            layout.canvasOrigin.y - SM_SW_DOCK_LIFT + targetRect.origin.y + targetRect.size.height * 0.58
        );
    } else {
        drag.press = CGPointMake(layout.width * 0.5, layout.height * 0.6);
    }
    drag.delta = CGPointZero;
    drag.moved = YES;
}

NSView *sm_preview_build_switcher(const uint8_t *payload, size_t len, CGSize size) {
    SmSwitcherModel *model = sm_switcher_decode(payload, len);
    if (model == nil || model.op == SM_SWITCHER_OP_HIDE) {
        return nil;
    }
    BOOL dragging = (model.previewDrag != nil);
    SmSwitcherStageLayout *layout = sm_switcher_build_layout(model, dragging);
    if (dragging) {
        sm_sw_place_preview_drag(model.previewDrag, layout);
    }
    BOOL dark = (model.appearance != SM_SETTINGS_APPEARANCE_LIGHT);
    SmSwitcherPreviewView *view = [[SmSwitcherPreviewView alloc]
        initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    view.model = model;
    view.stageLayout = layout;
    view.drag = model.previewDrag;
    view.dark = dark;
    view.appearance = [NSAppearance appearanceNamed:
        dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    return view;
}

/* ------------------------------------------------------------------------- */
/* Pure test hooks (zero windows, zero NSApp)                                */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_switcher_decode(
    const uint8_t *payload, uint64_t payload_len,
    uint32_t *out_counts, uint64_t out_cap
) {
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    if (out_counts != NULL && out_cap < 8u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        SmSwitcherModel *model = sm_switcher_decode(payload, (size_t)payload_len);
        if (model == nil) {
            return SM_ERR_INVALID;
        }
        if (out_counts != NULL) {
            uint32_t flags = 0u;
            if (model.reduceMotion) { flags |= 1u << 0; }
            if (model.currentOnly) { flags |= 1u << 1; }
            if (model.inDesks) { flags |= 1u << 2; }
            if (model.hasSelected) { flags |= 1u << 3; }
            if (model.previewDrag != nil) { flags |= 1u << 4; }
            uint32_t totalAppWins = 0u;
            for (SmSwitcherApp *app in model.apps) {
                totalAppWins += (uint32_t)app.windows.count;
            }
            uint32_t totalWs = 0u;
            uint32_t totalTiles = 0u;
            uint32_t totalFloats = 0u;
            for (SmSwitcherDisplay *display in model.displays) {
                totalWs += (uint32_t)display.workspaces.count;
                for (SmSwitcherWorkspace *ws in display.workspaces) {
                    totalTiles += (uint32_t)ws.tiles.count;
                    totalFloats += (uint32_t)ws.floating.count;
                }
            }
            out_counts[0] = (uint32_t)model.op;
            out_counts[1] = flags;
            out_counts[2] = (uint32_t)model.apps.count;
            out_counts[3] = totalAppWins;
            out_counts[4] = (uint32_t)model.displays.count;
            out_counts[5] = totalWs;
            out_counts[6] = totalTiles;
            out_counts[7] = totalFloats;
        }
        return SM_OK;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_switcher_layout(void) {
    @autoreleasepool {
        /* 1..4: FullscreenDeck chips stay strictly inside card.screen and remain
         * non-overlapping and individually hit-testable in landscape and portrait. */
        static const NSUInteger kDeckCounts[4] = { 2u, 4u, 10u, SM_SWITCHER_MAX_TILES };
        for (NSUInteger ci = 0; ci < 4u; ci++) {
            NSUInteger n = kDeckCounts[ci];
            for (NSUInteger p = 0; p < 2u; p++) {
                BOOL portrait = (p == 1u);
                NSMutableArray<SmSwitcherTile *> *tiles = [[NSMutableArray alloc] initWithCapacity:n];
                for (NSUInteger k = 0; k < n; k++) {
                    SmSwitcherTile *t = [[SmSwitcherTile alloc] init];
                    t.slot = (uint64_t)(k + 1u);
                    t.rect = (SmRect){ 0, 0, 1500, 1100 };
                    t.bundleId = @"com.apple.Safari";
                    [tiles addObject:t];
                }
                SmSwitcherWorkspace *ws = [[SmSwitcherWorkspace alloc] init];
                ws.workspace = 1u;
                ws.label = @"1";
                ws.fullscreen = YES;
                ws.hasFrontSlot = YES;
                ws.frontSlot = 1ull;
                ws.tiles = tiles;
                ws.floating = @[];

                SmSwitcherDisplay *disp = [[SmSwitcherDisplay alloc] init];
                disp.displayId = @"d0";
                disp.visible = 1u;
                disp.portrait = portrait;
                disp.workspaces = @[ ws ];

                SmSwitcherModel *model = [[SmSwitcherModel alloc] init];
                model.op = SM_SWITCHER_OP_SHOW;
                model.apps = @[];
                model.displays = @[ disp ];

                SmSwitcherStageLayout *layout = sm_switcher_build_layout(model, NO);
                if (layout.cards.count != 1u) {
                    return 1;
                }
                SmSwitcherCardLayout *card = layout.cards[0];
                if (card.kind != SmSwitcherCardFullscreenDeck || card.tiles.count != n) {
                    return 1;
                }
                CGRect inner = CGRectInset(card.screen, SM_SW_DESK_INSET, SM_SW_DESK_INSET);
                if (!CGRectContainsRect(card.screen, card.heroRect)) {
                    return 2;
                }
                CGFloat prevMaxX = -1.0;
                for (NSUInteger k = 0; k < n; k++) {
                    CGRect r = card.tiles[k].rect;
                    if (!(r.size.width > 0.0) || fabs(r.size.height - SM_SW_STACK_CHIP_H) > 1e-6) {
                        return 2;
                    }
                    if (!CGRectContainsRect(card.screen, r)
                        || CGRectGetMinX(r) < CGRectGetMinX(inner) - 1e-6
                        || CGRectGetMaxX(r) > CGRectGetMaxX(inner) + 1e-6
                        || CGRectGetMinY(r) < CGRectGetMaxY(card.heroRect) - 1e-6
                        || CGRectGetMaxY(r) > CGRectGetMaxY(inner) + 1e-6) {
                        return 3;
                    }
                    if (k > 0u && CGRectGetMinX(r) + 1e-9 < prevMaxX) {
                        return 4;
                    }
                    prevMaxX = CGRectGetMaxX(r);
                    CGPoint mid = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
                    if (!CGRectContainsPoint(card.screen, mid) || !CGRectContainsPoint(r, mid)) {
                        return 4;
                    }
                    for (NSUInteger j = 0; j < n; j++) {
                        if (j != k && CGRectContainsPoint(card.tiles[j].rect, mid)) {
                            return 4;
                        }
                    }
                }
            }
        }

        /* 5..6: Tall multi-display stacks (3x36 and max-cap 8x36) scale below 0.4 to fit. */
        static const NSUInteger kStackDisplays[2] = { 3u, SM_SWITCHER_MAX_DISPLAYS };
        CGFloat availW = SM_SW_PANEL_MAX_W - 2.0 * SM_SW_SHADOW_REACH;
        CGFloat availH = SM_SW_PANEL_MAX_H - 2.0 * SM_SW_SHADOW_REACH;
        CGFloat pocketReserve = SM_SW_FLOAT_BREATH + SM_SW_ORB_SIZE;
        for (NSUInteger si = 0; si < 2u; si++) {
            NSUInteger dc = kStackDisplays[si];
            NSMutableArray<SmSwitcherDisplay *> *displays = [[NSMutableArray alloc] initWithCapacity:dc];
            for (NSUInteger d = 0; d < dc; d++) {
                NSMutableArray<SmSwitcherWorkspace *> *wss =
                    [[NSMutableArray alloc] initWithCapacity:SM_SWITCHER_MAX_WORKSPACES];
                for (NSUInteger w = 0; w < SM_SWITCHER_MAX_WORKSPACES; w++) {
                    SmSwitcherWorkspace *ws = [[SmSwitcherWorkspace alloc] init];
                    ws.workspace = (uint8_t)(1u + w);
                    ws.label = @"1";
                    ws.tiles = @[];
                    ws.floating = @[];
                    [wss addObject:ws];
                }
                SmSwitcherDisplay *disp = [[SmSwitcherDisplay alloc] init];
                disp.displayId = [NSString stringWithFormat:@"d%lu", (unsigned long)d];
                disp.visible = 1u;
                disp.workspaces = wss;
                [displays addObject:disp];
            }
            SmSwitcherModel *model = [[SmSwitcherModel alloc] init];
            model.op = SM_SWITCHER_OP_SHOW;
            model.apps = @[];
            model.displays = displays;
            SmSwitcherStageLayout *layout = sm_switcher_build_layout(model, NO);
            CGFloat fit = sm_sw_compute_stage_fit(
                CGSizeMake(layout.width, layout.height), pocketReserve,
                SM_SW_PANEL_MAX_W, SM_SW_PANEL_MAX_H
            );
            if (!(fit >= kSmSwitcherMinStageFit && fit < 0.4)) {
                return 5;
            }
            if (layout.height * fit > availH + 1e-6
                || (layout.width + pocketReserve) * fit > availW + 1e-6) {
                return 5;
            }
        }
        CGFloat normalFit = sm_sw_compute_stage_fit(
            CGSizeMake(400.0, 300.0), pocketReserve, SM_SW_PANEL_MAX_W, SM_SW_PANEL_MAX_H
        );
        CGFloat tinyFit = sm_sw_compute_stage_fit(
            CGSizeMake(400.0, 100000.0), pocketReserve, SM_SW_PANEL_MAX_W, 100.0
        );
        if (fabs(normalFit - 1.0) > 1e-9 || fabs(tinyFit - kSmSwitcherMinStageFit) > 1e-9) {
            return 6;
        }

        /* 7..8: Mid-spring viewRectFromStageRect <-> stagePointFromViewPoint round-trip. */
        static const CGFloat kFits[3] = { 1.0, 0.23, 0.75 };
        static const CGFloat kScales[3] = { SM_SW_REST_SCALE, 0.98, 1.0 };
        static const CGFloat kDrops[3] = { SM_SW_ENTER_DROP, 3.25, 0.0 };
        CGSize stageSize = CGSizeMake(860.0, 420.0);
        CGPoint origin = CGPointMake(112.0, 48.0);
        CGRect sample = CGRectMake(37.5, 211.25, 160.0, 98.0);
        for (NSUInteger i = 0; i < 3u; i++) {
            CGRect vr = sm_sw_view_rect_from_stage_rect(
                sample, stageSize, origin, kFits[i], kScales[i], kDrops[i]
            );
            CGPoint stagePts[3] = {
                sample.origin,
                CGPointMake(CGRectGetMidX(sample), CGRectGetMidY(sample)),
                CGPointMake(CGRectGetMaxX(sample), CGRectGetMaxY(sample)),
            };
            CGPoint viewPts[3] = {
                vr.origin,
                CGPointMake(CGRectGetMidX(vr), CGRectGetMidY(vr)),
                CGPointMake(CGRectGetMaxX(vr), CGRectGetMaxY(vr)),
            };
            for (NSUInteger j = 0; j < 3u; j++) {
                CGPoint rt = sm_sw_stage_point_from_view_point(
                    viewPts[j], stageSize, origin, kFits[i], kScales[i], kDrops[i]
                );
                if (fabs(rt.x - stagePts[j].x) > 1e-6 || fabs(rt.y - stagePts[j].y) > 1e-6) {
                    return 7;
                }
            }
        }
        CGPoint zeroScale = sm_sw_stage_point_from_view_point(
            CGPointMake(200.0, 150.0), stageSize, origin, 0.5, 0.0, 4.0
        );
        CGPoint zeroFit = sm_sw_stage_point_from_view_point(
            CGPointMake(200.0, 150.0), stageSize, origin, 0.0, 0.0, 4.0
        );
        if (!isfinite(zeroScale.x) || !isfinite(zeroScale.y)
            || !isfinite(zeroFit.x) || !isfinite(zeroFit.y)) {
            return 8;
        }
        return 0;
    }
}
