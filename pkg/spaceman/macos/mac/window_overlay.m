/* Window Overlay (`[labs] window_overlay`): while the chord is held, one transparent,
 * non-activating panel over each display dims one window (the one under the pointer, or else
 * the one with keyboard focus) and draws that window's card beside it. Only the card takes the
 * pointer, so a click on one of its controls never activates Spaceman or moves focus, and
 * everything else passes through to the windows below. Port of oracle
 * `agent/src/window_overlay.rs` and `agent/src/window_overlay/{card,chips,dim,glyphs,look,place}.rs`.
 *
 * Live panels and the offscreen preview share top-down scene coordinates and card
 * drawing. Live panels host bottom-up layers; the preview needs no window or NSApp.
 *
 * Privacy: the card shows the app's icon and name, workspace labels and fixed control hints;
 * never a window title or document.
 */

#include "window_overlay/window_overlay_shared.h"

/* ------------------------------------------------------------------------- */
/* Events                                                                    */
/* ------------------------------------------------------------------------- */

/* `SM_EVENT_OVERLAY_ACTION`: u8 cmd, win_id, u8 arg (ws_raw or `SM_DIR_*`). */
static void wo_emit(WoControl control, SmWindowId window) {
    uint8_t cmd = 0;
    uint8_t arg = 0;
    switch (control.kind) {
    case WO_CONTROL_SEND:
        cmd = SM_OVERLAY_CMD_MOVE_TO;
        arg = control.arg;
        break;
    case WO_CONTROL_FLOAT:
        cmd = SM_OVERLAY_CMD_TOGGLE_FLOAT;
        break;
    case WO_CONTROL_PIN:
        cmd = SM_OVERLAY_CMD_TOGGLE_PIN;
        break;
    case WO_CONTROL_FULLSCREEN:
        cmd = SM_OVERLAY_CMD_TOGGLE_FULLSCREEN;
        break;
    case WO_CONTROL_SWAP:
        cmd = SM_OVERLAY_CMD_SWAP;
        arg = control.arg;
        break;
    default:
        return;
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, cmd);
    sm_buf_put_win_id(&b, window);
    sm_buf_put_u8(&b, arg);
    if (!b.oom) {
        (void)sm_event_push((uint16_t)SM_EVENT_OVERLAY_ACTION, 0, b.data, (uint32_t)b.len, true);
    }
    sm_buf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* View and pooled overlay panels                                            */
/* ------------------------------------------------------------------------- */

static void wo_display_watch_update(void);
static void wo_pointer_watch_update(void);
static void wo_share_pointer(uint8_t slot, BOOL here, BOOL notifyPeers);

/* The panel whose display currently has a hovered window (or held card), shared so the others
 * drop back to nothing instead of the focused window (`-1` when none). */
static NSInteger g_wo_pointing = -1;

@class SmWoPanel;

@interface SmWoView : NSView
@property(nonatomic, strong) SmWoScene *scene;
@property(nonatomic, weak) SmWoPanel *owner;
/* Origin of this view's bounded panel inside display-local flipped coordinates. */
@property(nonatomic, assign) CGPoint contentOrigin;
@end

@interface SmWoPanel : NSObject {
@public
    uint8_t slot;
    NSPanel *panel;
    SmWoView *view;
    SmWoScene *scene;
    SmDisplayLinkDriver *driver;
    SmHitRegionTracker *tracker;
    NSData *displayId;
    __weak NSScreen *attachedScreen;
    /* Full display rect in AppKit bottom-up screen coordinates; kept while `panel == nil`. */
    NSRect screenFrame;
    /* Current `panel` bounds in display-local flipped coordinates (`CGRectNull` when none). */
    CGRect panelLocalRect;
    BOOL leaving;
    BOOL sampling;
    uint64_t generation;
    BOOL hasPointer;
    SmWindowId pointerWindow;
    BOOL cardHover;
    SmWindowId cardWindow;
    NSInteger activeIndex;
    CGRect lastHit;
    BOOL pendingHitClear;
    /* The press started on the active card; a click fires only on release over the same
     * control of the same window, and the card stays latched until `mouseUp:`. */
    BOOL hasDown;
    uint8_t releasedSamples;
    SmWindowId downWindow;
    WoControl downControl;
    BOOL pointingCursor;
}
- (instancetype)initWithSlot:(uint8_t)slotIndex;
- (void)refresh:(BOOL)instant;
- (void)sample:(NSPoint)screenPoint inside:(BOOL)inside;
- (void)releaseNowNotifyPeers:(BOOL)notifyPeers;
- (void)pressAt:(CGPoint)p;
- (void)releaseAt:(CGPoint)p;
@end

@implementation SmWoView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.layer = [CALayer layer];
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    }
    return self;
}

- (BOOL)isOpaque {
    return NO;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return NO;
}

- (void)syncLayersAtScale:(CGFloat)backingScale {
    SmWoScene *scene = self.scene;
    if (scene == nil) {
        return;
    }
    uint32_t scale = (uint32_t)fmin(4, fmax(1, round(backingScale)));
    scene->hairline = 1.0 / scale;
    scene->shadowScale = 1.0;
    CGPoint origin = self.contentOrigin;
    origin.y += self.bounds.size.height;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.contentsScale = scale;
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    SmWoCard *active = [scene activeCard];
    for (SmWoCard *card in scene->cards) {
        sm_wo_sync_dim(card, origin, scale);
        sm_wo_sync_card(scene, card, origin, scale);
        if (card != active) {
            [layers addObject:card->dimLayer];
        }
    }
    if (active != nil) {
        [layers addObject:active->dimLayer];
    }
    for (SmWoCard *card in scene->cards) {
        if (card != active) {
            [layers addObject:card->poseLayer];
        }
    }
    if (active != nil) {
        [layers addObject:active->poseLayer];
    }
    if (![self.layer.sublayers isEqualToArray:layers]) {
        self.layer.sublayers = layers;
    }
    [CATransaction commit];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self syncLayersAtScale:self.window.backingScaleFactor];
}

- (CGPoint)scenePointForEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    CGPoint origin = self.contentOrigin;
    return CGPointMake(p.x + origin.x, self.bounds.size.height - p.y + origin.y);
}

- (void)mouseDown:(NSEvent *)event {
    [self.owner pressAt:[self scenePointForEvent:event]];
}

- (void)mouseUp:(NSEvent *)event {
    [self.owner releaseAt:[self scenePointForEvent:event]];
}

- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
}

@end

@implementation SmWoPanel

- (instancetype)initWithSlot:(uint8_t)slotIndex {
    self = [super init];
    if (self) {
        slot = slotIndex;
        scene = [SmWoScene new];
        screenFrame = NSZeroRect;
        panelLocalRect = CGRectNull;
        activeIndex = -1;
        downControl = kWoNoControl;
        lastHit = CGRectNull;
    }
    return self;
}

- (void)createPanel:(NSRect)frame {
    NSString *title = slot == 0 ? @"Spaceman Window Overlay"
                                : [NSString stringWithFormat:@"Spaceman Window Overlay %u", (unsigned)slot + 1u];
    panel = sm_overlay_panel_create(title, frame, (NSWindowLevel)SM_LAYER_HUD);
    view = [[SmWoView alloc] initWithFrame:NSMakeRect(0.0, 0.0, frame.size.width, frame.size.height)];
    view.scene = scene;
    view.owner = self;
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    panel.contentView = view;
    __weak SmWoPanel *weakSelf = self;
    driver = [[SmDisplayLinkDriver alloc] initWithTick:^BOOL(CFTimeInterval dt) {
        SmWoPanel *strongSelf = weakSelf;
        return strongSelf != nil ? [strongSelf tick:dt] : NO;
    }];
    tracker = [[SmHitRegionTracker alloc] initWithPanel:panel
                                               onSample:^(NSPoint screenPoint, BOOL inside) {
                                                   [weakSelf sample:screenPoint inside:inside];
                                               }];
    lastHit = CGRectNull;
    pendingHitClear = NO;
}

- (void)revealPanel {
    NSPanel *p = panel;
    if (p == nil) {
        return;
    }
    p.alphaValue = 0.0;
    [p orderFrontRegardless];
    [NSAnimationContext
        runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = SM_OVERLAY_REVEAL_FADE;
            p.animator.alphaValue = 1.0;
        }
        completionHandler:nil];
}

- (void)releasePanelSurface {
    [tracker invalidate];
    tracker = nil;
    [driver invalidate];
    driver = nil;
    if (view != nil) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        view.layer.sublayers = nil;
        [CATransaction commit];
        view.scene = nil;
        view.owner = nil;
        view = nil;
    }
    if (panel != nil) {
        panel.ignoresMouseEvents = YES;
        sm_overlay_panel_release(&panel);
    }
    panelLocalRect = CGRectNull;
    lastHit = CGRectNull;
    pendingHitClear = NO;
}

- (void)orderOutEmpty {
    if (panel == nil && view == nil && driver == nil && tracker == nil) {
        return;
    }
    [self clearPress];
    [self setPointingCursor:NO];
    [self releasePanelSurface];
    wo_pointer_watch_update();
    wo_display_watch_update();
}

- (CGRect)desiredPanelLocalRect {
    if (!(screenFrame.size.width > 0.0) || !(screenFrame.size.height > 0.0)) {
        return CGRectNull;
    }
    CGRect bounds = [scene panelBounds];
    if (CGRectIsNull(bounds) || !(bounds.size.width > 0.0) || !(bounds.size.height > 0.0)) {
        return CGRectNull;
    }
    CGRect displayBounds = CGRectMake(0.0, 0.0, screenFrame.size.width, screenFrame.size.height);
    CGRect clipped = CGRectIntersection(CGRectIntegral(bounds), displayBounds);
    if (CGRectIsNull(clipped) || !(clipped.size.width > 0.0) || !(clipped.size.height > 0.0)) {
        return CGRectNull;
    }
    return clipped;
}

/* Lazily creates and sizes `panel` to the union of live cards/dims clipped to `screenFrame`.
 * Grows immediately when content exceeds `panelLocalRect`; shrinks only when `allowShrink` is
 * YES (settled or instant/fresh) to avoid resizing the panel on every spring tick. */
- (BOOL)syncPanelFrameAllowShrink:(BOOL)allowShrink {
    CGRect desired = [self desiredPanelLocalRect];
    if (CGRectIsNull(desired)) {
        [self orderOutEmpty];
        return NO;
    }
    NSRect targetScreenRect = sm_overlay_screen_rect_from_view(screenFrame, desired);
    if (panel == nil) {
        NSScreen *screen = attachedScreen;
        if (screen == nil && displayId.length > 0) {
            screen = sm_screen_for_uuid((const uint8_t *)displayId.bytes, displayId.length);
            attachedScreen = screen;
        }
        if (screen == nil) {
            return NO;
        }
        [self createPanel:targetScreenRect];
        panelLocalRect = desired;
        view.contentOrigin = desired.origin;
        [driver attachToScreen:screen];
        wo_pointer_watch_update();
        wo_display_watch_update();
        return YES;
    }
    BOOL needResize = CGRectIsNull(panelLocalRect)
        || (allowShrink ? !CGRectEqualToRect(panelLocalRect, desired)
                        : !CGRectContainsRect(panelLocalRect, desired));
    if (needResize) {
        panelLocalRect = desired;
        view.contentOrigin = desired.origin;
        if (!NSEqualRects(panel.frame, targetScreenRect)) {
            [panel setFrame:targetScreenRect display:NO];
        }
    }
    return YES;
}

- (void)kickCard {
    if (scene->cards.count == 0 || panel == nil) {
        return;
    }
    [view syncLayersAtScale:panel.backingScaleFactor];
    [driver start];
}

- (void)clearPress {
    if (hasDown || downControl.kind != WO_CONTROL_NONE) {
        hasDown = NO;
        releasedSamples = 0u;
        downControl = kWoNoControl;
        memset(&downWindow, 0, sizeof(downWindow));
        [scene setPressed:kWoNoControl];
        [tracker setCaptured:NO];
    }
}

- (void)setPointingCursor:(BOOL)pointing {
    if (pointingCursor == pointing) {
        return;
    }
    pointingCursor = pointing;
    if (pointing) {
        [NSCursor.pointingHandCursor set];
    } else {
        [NSCursor.arrowCursor set];
    }
}

- (BOOL)containsWindow:(SmWindowId)win {
    SmWoDisplay *display = scene->display;
    if (display == nil) {
        return NO;
    }
    for (SmWoWindow *window in display->windows) {
        if (sm_win_id_equal(window->window, win)) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)hasHoveredWindow {
    return !leaving && scene->display != nil && (hasPointer || cardHover);
}

- (void)syncHitRect {
    CGRect card = scene->display != nil && !leaving && panel != nil ? [scene cardRect] : CGRectNull;
    if (!pendingHitClear && CGRectEqualToRect(card, lastHit)) {
        return;
    }
    pendingHitClear = NO;
    lastHit = card;
    NSArray<NSValue *> *rects = @[];
    if (!CGRectIsNull(card) && panel != nil) {
        rects = @[ [NSValue valueWithRect:sm_overlay_screen_rect_from_view(screenFrame, card)] ];
    }
    [tracker setHitRects:rects];
}

- (BOOL)tick:(CFTimeInterval)dt {
    BOOL moving = [scene step:dt];
    if (scene->cards.count == 0) {
        if (leaving) {
            [self releaseNowNotifyPeers:YES];
        } else if (panel != nil) {
            [self orderOutEmpty];
        }
        return NO;
    }
    if (panel != nil && ![self syncPanelFrameAllowShrink:(!moving && !leaving)]) {
        if (leaving) {
            [self releaseNowNotifyPeers:YES];
        }
        return NO;
    }
    [self syncHitRect];
    [view syncLayersAtScale:panel.backingScaleFactor];
    return moving;
}

/* The window the card belongs to: the card's own while the pointer is on it (or held), else
 * the one under the pointer, else (with the pointer on no window anywhere) the focused one. */
- (NSInteger)computeActive {
    SmWoDisplay *display = scene->display;
    if (display == nil) {
        return -1;
    }
    NSArray<SmWoWindow *> *windows = display->windows;
    if (cardHover) {
        for (NSUInteger i = 0; i < windows.count; i++) {
            if (sm_win_id_equal(windows[i]->window, cardWindow)) {
                return (NSInteger)i;
            }
        }
    }
    if (hasPointer) {
        for (NSUInteger i = 0; i < windows.count; i++) {
            if (sm_win_id_equal(windows[i]->window, pointerWindow)) {
                return (NSInteger)i;
            }
        }
    }
    if (g_wo_pointing >= 0 && g_wo_pointing != (NSInteger)slot) {
        return -1;
    }
    for (NSUInteger i = 0; i < windows.count; i++) {
        if ((windows[i]->flags & SM_OVERLAY_WIN_FOCUSED) != 0) {
            return (NSInteger)i;
        }
    }
    return -1;
}

- (void)refresh:(BOOL)instant {
    NSInteger index = [self computeActive];
    activeIndex = index;
    [scene setActive:index instant:instant];
    if (hasDown) {
        SmWoCard *active = [scene activeCard];
        if (active == nil || !sm_win_id_equal(active->window, downWindow)) {
            [self clearPress];
        }
    }
    if (index < 0) {
        [self setPointingCursor:NO];
    }
    if (scene->cards.count == 0) {
        [self syncHitRect];
        if (!leaving && panel != nil) {
            [self orderOutEmpty];
        }
        return;
    }
    if (!leaving && ![self syncPanelFrameAllowShrink:instant]) {
        [self syncHitRect];
        return;
    }
    [self syncHitRect];
    if (!leaving && panel != nil && !panel.isVisible) {
        [self revealPanel];
    }
    if (!leaving && panel != nil) {
        [tracker setActive:YES];
    }
    [self kickCard];
}

/* Reads the pointer at 120 Hz (through the hit tracker or shared idle timer) and follows it
 * across windows, including on displays that do not currently have a panel allocated. */
- (void)notePointer:(NSPoint)screenPoint inside:(BOOL)inside notifyPeers:(BOOL)notifyPeers {
    SmWoDisplay *display = scene->display;
    if (display == nil || !(screenFrame.size.width > 0.0) || !(screenFrame.size.height > 0.0)) {
        return;
    }
    BOOL onDisplay = sm_overlay_screen_contains_point(screenFrame, screenPoint);
    double px = screenPoint.x;
    double py = sm_primary_screen_height() - screenPoint.y;
    hasPointer = NO;
    if (onDisplay) {
        for (NSInteger i = (NSInteger)display->windows.count - 1; i >= 0; i--) {
            SmRect f = display->windows[(NSUInteger)i]->frame;
            if (px >= (double)f.x && px < (double)f.x + (double)f.width && py >= (double)f.y
                && py < (double)f.y + (double)f.height) {
                hasPointer = YES;
                pointerWindow = display->windows[(NSUInteger)i]->window;
                break;
            }
        }
    }
    if (hasDown && [self containsWindow:downWindow]) {
        cardHover = YES;
        cardWindow = downWindow;
    } else {
        SmWoCard *active = [scene activeCard];
        cardHover = inside && active != nil;
        if (cardHover) {
            cardWindow = active->window;
        }
    }
    wo_share_pointer(slot, [self hasHoveredWindow], notifyPeers);
}

- (void)sample:(NSPoint)screenPoint inside:(BOOL)inside {
    if (sampling) {
        return;
    }
    if (leaving || scene->display == nil
        || !(screenFrame.size.width > 0.0) || !(screenFrame.size.height > 0.0)) {
        [self setPointingCursor:NO];
        return;
    }
    sampling = YES;
    if (hasDown) {
        if ((NSEvent.pressedMouseButtons & 1u) == 0u) {
            /* Wait several 120 Hz run-loop turns (~50 ms) before treating a release as swallowed,
             * so a queued `mouseUp:` NSEvent after main-thread lag is not dropped. */
            if (++releasedSamples >= 6u) {
                [self clearPress];
                [self kickCard];
            }
        } else {
            releasedSamples = 0u;
        }
    }
    [self notePointer:screenPoint inside:inside notifyPeers:YES];
    NSInteger index = [self computeActive];
    if (index != activeIndex) {
        [self refresh:NO];
    }
    /* Recompute containment against `lastHit` because `refresh:` may have created or moved the
     * card (and re-entrant `sample:` calls are suppressed while `sampling` is YES). */
    NSPoint viewPt = sm_overlay_view_point_from_screen(screenFrame, screenPoint);
    BOOL nowInside = !CGRectIsNull(lastHit) && CGRectContainsPoint(lastHit, viewPt);
    WoControl hot = nowInside ? [scene controlAt:viewPt] : kWoNoControl;
    if ([scene setHot:hot instant:NO]) {
        [self kickCard];
    }
    [self setPointingCursor:(nowInside && !leaving && hot.kind != WO_CONTROL_NONE)];
    sampling = NO;
}

- (void)pressAt:(CGPoint)p {
    SmWoCard *card = [scene activeCard];
    if (card == nil || leaving) {
        [self clearPress];
        return;
    }
    hasDown = YES;
    releasedSamples = 0u;
    downWindow = card->window;
    cardHover = YES;
    cardWindow = card->window;
    [tracker setCaptured:YES];
    wo_share_pointer(slot, YES, YES);
    WoControl control = [scene controlAt:p];
    downControl = control;
    if (control.kind == WO_CONTROL_NONE) {
        return;
    }
    [scene setPressed:control];
    [self kickCard];
}

- (void)releaseAt:(CGPoint)p {
    BOOL wasDown = hasDown;
    WoControl pressed = downControl;
    SmWindowId pressedWindow = downWindow;
    [self clearPress];
    SmWoCard *card = [scene activeCard];
    if (wasDown && card != nil && pressed.kind != WO_CONTROL_NONE) {
        WoControl control = [scene controlAt:p];
        [self kickCard];
        if (sm_win_id_equal(card->window, pressedWindow) && wo_control_equal(control, pressed)) {
            /* Stays open: the next snapshot redraws the card with the change. */
            wo_emit(control, card->window);
        }
    }
    if (!leaving && scene->display != nil
        && screenFrame.size.width > 0.0 && screenFrame.size.height > 0.0) {
        NSPoint mouse = NSEvent.mouseLocation;
        NSPoint viewPt = sm_overlay_view_point_from_screen(screenFrame, mouse);
        BOOL inside = !CGRectIsNull(lastHit) && CGRectContainsPoint(lastHit, viewPt);
        [self sample:mouse inside:inside];
    }
}

- (void)keepHover {
    SmWoDisplay *display = scene->display;
    BOOL pointerShown = NO;
    BOOL cardShown = NO;
    BOOL downShown = NO;
    for (SmWoWindow *window in display->windows) {
        if (hasPointer && sm_win_id_equal(window->window, pointerWindow)) {
            pointerShown = YES;
        }
        if (cardHover && sm_win_id_equal(window->window, cardWindow)) {
            cardShown = YES;
        }
        if (hasDown && sm_win_id_equal(window->window, downWindow)) {
            downShown = YES;
        }
    }
    if (hasDown && !downShown) {
        [self clearPress];
    }
    hasPointer = pointerShown;
    cardHover = cardShown;
    wo_share_pointer(slot, [self hasHoveredWindow], NO);
}

/* Updates panel geometry, scene snapshot, and pointer seed without calling `refresh:` or
 * `[tracker setHitRects:]` yet, so `spaceman_mac_window_overlay_apply` can seed `g_wo_pointing`
 * across every display before any panel picks its active card. */
- (BOOL)prepareShow:(SmWoDisplay *)display
            reduced:(BOOL)reduced
      mouseLocation:(NSPoint)mouseLocation
           outFresh:(BOOL *)outFresh {
    NSScreen *screen = sm_screen_for_uuid((const uint8_t *)display->displayId.bytes, display->displayId.length);
    if (screen == nil) {
        [self releaseNowNotifyPeers:NO];
        return NO;
    }
    SmRect s = display->screen;
    if (s.width <= 0 || s.height <= 0) {
        [self releaseNowNotifyPeers:NO];
        return NO;
    }
    NSRect frame = NSRectFromCGRect(sm_appkit_from_rect(s, sm_primary_screen_height()));
    BOOL displayChanged = displayId == nil || ![displayId isEqualToData:display->displayId];
    BOOL fresh = scene->display == nil || leaving || displayChanged;
    generation++;
    leaving = NO;
    displayId = display->displayId;
    attachedScreen = screen;
    if (!NSEqualRects(screenFrame, frame)) {
        /* Clear mouse capture transiently without triggering synchronous tracker sampling
         * against the old `scene->display`; `finishShow:` sizes the panel and publishes the
         * new hit rect. */
        screenFrame = frame;
        panelLocalRect = CGRectNull;
        if (panel != nil) {
            panel.ignoresMouseEvents = YES;
        }
        lastHit = CGRectNull;
        pendingHitClear = YES;
    }
    if (driver != nil) {
        [driver attachToScreen:screen];
    }
    scene->display = display;
    scene->reduced = reduced;
    if (fresh) {
        [self clearPress];
        hasPointer = NO;
        cardHover = NO;
        activeIndex = -1;
        panelLocalRect = CGRectNull;
        pendingHitClear = YES;
        [scene->cards removeAllObjects];
        [self notePointer:mouseLocation inside:NO notifyPeers:NO];
    } else {
        [self keepHover];
    }
    if (outFresh != NULL) {
        *outFresh = fresh;
    }
    return YES;
}

- (void)finishShow:(BOOL)fresh mouseLocation:(NSPoint)mouseLocation {
    if (scene->display == nil) {
        return;
    }
    if (fresh) {
        [scene setHot:kWoNoControl instant:YES];
        [self setPointingCursor:NO];
    }
    BOOL wasVisible = panel != nil && panel.isVisible;
    [self refresh:NO];
    if (!fresh) {
        NSPoint viewPt = sm_overlay_view_point_from_screen(screenFrame, mouseLocation);
        BOOL inside = !CGRectIsNull(lastHit) && CGRectContainsPoint(lastHit, viewPt);
        WoControl hot = inside ? [scene controlAt:viewPt] : kWoNoControl;
        if ([scene setHot:hot instant:NO]) {
            [self kickCard];
        }
        [self setPointingCursor:(inside && !leaving && hot.kind != WO_CONTROL_NONE)];
    }
    if (fresh) {
        if (scene->cards.count > 0 && wasVisible && panel != nil) {
            [self revealPanel];
        } else if (scene->cards.count == 0 && panel != nil) {
            [self orderOutEmpty];
        }
    }
}

/* Fades out over `WO_LEAVE_FADE`, then releases the panel. Releases immediately if no panel is
 * allocated, it is unordered/empty, or its display already disconnected so a relocated panel
 * never fades over another. */
- (void)hideNotifyPeers:(BOOL)notifyPeers {
    if (leaving || (panel == nil && scene->display == nil && displayId == nil)) {
        return;
    }
    if (panel == nil || !panel.isVisible || scene->cards.count == 0
        || (displayId.length > 0
            && sm_screen_for_uuid((const uint8_t *)displayId.bytes, displayId.length) == nil)) {
        [self releaseNowNotifyPeers:notifyPeers];
        return;
    }
    leaving = YES;
    uint64_t gen = ++generation;
    hasPointer = NO;
    cardHover = NO;
    [self clearPress];
    [self setPointingCursor:NO];
    wo_share_pointer(slot, NO, notifyPeers);
    [tracker setActive:NO];
    [tracker setHitRects:@[]];
    lastHit = CGRectNull;
    pendingHitClear = NO;
    [scene setActive:-1 instant:NO];
    [self kickCard];
    NSPanel *p = panel;
    __weak SmWoPanel *weakSelf = self;
    [NSAnimationContext
        runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = WO_LEAVE_FADE;
            p.animator.alphaValue = 0.0;
        }
        completionHandler:^{
            SmWoPanel *strongSelf = weakSelf;
            if (strongSelf != nil && strongSelf->leaving && strongSelf->generation == gen) {
                [strongSelf releaseNowNotifyPeers:YES];
            }
        }];
}

- (void)releaseNowNotifyPeers:(BOOL)notifyPeers {
    generation++;
    leaving = NO;
    hasPointer = NO;
    cardHover = NO;
    activeIndex = -1;
    [self clearPress];
    [self setPointingCursor:NO];
    wo_share_pointer(slot, NO, notifyPeers);
    [self releasePanelSurface];
    [scene->cards removeAllObjects];
    scene->display = nil;
    displayId = nil;
    attachedScreen = nil;
    screenFrame = NSZeroRect;
    wo_pointer_watch_update();
    wo_display_watch_update();
}

@end

static SmWoPanel *g_wo_panels[SM_OVERLAY_POOL];
static id g_wo_display_observer;
static NSTimer *g_wo_pointer_timer;
static const NSTimeInterval kWoPointerSampleInterval = 1.0 / 120.0;

static void wo_share_pointer(uint8_t slot, BOOL here, BOOL notifyPeers) {
    NSInteger was = g_wo_pointing;
    if (here) {
        g_wo_pointing = (NSInteger)slot;
    } else if (was == (NSInteger)slot) {
        g_wo_pointing = -1;
    }
    if (!notifyPeers || g_wo_pointing == was) {
        return;
    }
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *peer = g_wo_panels[i];
        if (i != slot && peer != nil && !peer->leaving && peer->scene->display != nil) {
            [peer refresh:NO];
        }
    }
}

static SmWoPanel *wo_panel(uint8_t slot) {
    if (slot >= SM_OVERLAY_POOL) {
        return nil;
    }
    if (g_wo_panels[slot] == nil) {
        g_wo_panels[slot] = [[SmWoPanel alloc] initWithSlot:slot];
    }
    return g_wo_panels[slot];
}

/* Single shared 120 Hz sampler for active displays that currently have no panel allocated
 * (so moving the pointer onto a window on an inactive display lazily creates and reveals it). */
static void wo_pointer_sample(void) {
    NSPoint mouse = NSEvent.mouseLocation;
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p != nil && p->panel == nil && !p->leaving
            && p->scene->display != nil && p->scene->display->windows.count > 0) {
            [p sample:mouse inside:NO];
        }
    }
    wo_pointer_watch_update();
}

static void wo_pointer_watch_update(void) {
    BOOL need = NO;
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p != nil && p->panel == nil && !p->leaving
            && p->scene->display != nil && p->scene->display->windows.count > 0) {
            need = YES;
            break;
        }
    }
    if (need && g_wo_pointer_timer == nil) {
        g_wo_pointer_timer = [NSTimer timerWithTimeInterval:kWoPointerSampleInterval
                                                    repeats:YES
                                                      block:^(NSTimer *timer) {
            (void)timer;
            @autoreleasepool {
                wo_pointer_sample();
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:g_wo_pointer_timer forMode:NSRunLoopCommonModes];
    } else if (!need && g_wo_pointer_timer != nil) {
        [g_wo_pointer_timer invalidate];
        g_wo_pointer_timer = nil;
    }
}

/* Drops a slot whose display went away so it is never stranded on another one. */
static void wo_display_check(void) {
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p == nil || (p->panel == nil && p->scene->display == nil) || p->displayId.length == 0) {
            continue;
        }
        if (sm_screen_for_uuid((const uint8_t *)p->displayId.bytes, p->displayId.length) == nil) {
            [p releaseNowNotifyPeers:YES];
        }
    }
}

static void wo_display_watch_update(void) {
    BOOL any = NO;
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p != nil && (p->panel != nil || p->scene->display != nil)) {
            any = YES;
            break;
        }
    }
    sm_overlay_screen_watch_update(&g_wo_display_observer, any, ^{
        wo_display_check();
    });
}

/* ------------------------------------------------------------------------- */
/* C ABI                                                                     */
/* ------------------------------------------------------------------------- */

int32_t spaceman_mac_window_overlay_apply(const uint8_t *payload, uint64_t payload_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (payload == NULL && payload_len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmWoCommand *c = sm_wo_parse(payload, (size_t)payload_len);
        if (c == nil) {
            return SM_ERR_INVALID;
        }
        SmWoDisplay *assigned[SM_OVERLAY_POOL] = { nil };
        BOOL used[SM_OVERLAY_POOL] = { NO };
        if (c->op == SM_OVERLAY_OP_SHOW) {
            NSUInteger count = c->displays.count;
            /* Match active panels by `displayId` first (oracle `overlay::assign_panels`). */
            for (NSUInteger i = 0; i < count; i++) {
                SmWoDisplay *d = c->displays[i];
                for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                    SmWoPanel *p = g_wo_panels[s];
                    if (assigned[s] == nil && p != nil && p->scene->display != nil && !p->leaving
                        && p->displayId != nil && [p->displayId isEqualToData:d->displayId]) {
                        assigned[s] = d;
                        used[i] = YES;
                        break;
                    }
                }
            }
            /* Reuse leaving panels with the same `displayId` before arbitrary free slots. */
            for (NSUInteger i = 0; i < count; i++) {
                if (used[i]) {
                    continue;
                }
                SmWoDisplay *d = c->displays[i];
                for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                    SmWoPanel *p = g_wo_panels[s];
                    if (assigned[s] == nil && p != nil && p->displayId != nil
                        && [p->displayId isEqualToData:d->displayId]) {
                        assigned[s] = d;
                        used[i] = YES;
                        break;
                    }
                }
            }
            /* Place remaining displays in free or leaving slots, else any unassigned slot. */
            for (NSUInteger i = 0; i < count; i++) {
                if (used[i]) {
                    continue;
                }
                SmWoDisplay *d = c->displays[i];
                NSInteger pick = -1;
                for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                    SmWoPanel *p = g_wo_panels[s];
                    if (assigned[s] == nil && (p == nil || p->scene->display == nil || p->leaving)) {
                        pick = (NSInteger)s;
                        break;
                    }
                }
                if (pick < 0) {
                    for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                        if (assigned[s] == nil) {
                            pick = (NSInteger)s;
                            break;
                        }
                    }
                }
                if (pick >= 0) {
                    assigned[pick] = d;
                    used[i] = YES;
                }
            }
        }
        for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
            if (assigned[s] == nil) {
                [g_wo_panels[s] hideNotifyPeers:NO];
            }
        }
        NSPoint mouse = NSEvent.mouseLocation;
        BOOL prepared[SM_OVERLAY_POOL] = { NO };
        BOOL fresh[SM_OVERLAY_POOL] = { NO };
        for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
            if (assigned[s] != nil) {
                prepared[s] = [wo_panel(s) prepareShow:assigned[s]
                                               reduced:c->reduced
                                         mouseLocation:mouse
                                              outFresh:&fresh[s]];
            }
        }
        for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
            if (prepared[s]) {
                [g_wo_panels[s] finishShow:fresh[s] mouseLocation:mouse];
            }
        }
        wo_pointer_watch_update();
        wo_display_watch_update();
    }
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Headless preview wrapper (kept separate from production `SmWoView`)       */
/* ------------------------------------------------------------------------- */

/* Mock desktop for the headless preview only: light and dark window slabs at each frame. */
static void wo_draw_mock_windows(CGContextRef ctx, SmWoDisplay *display, CGFloat shadowScale) {
    NSUInteger index = 0;
    for (SmWoWindow *window in display->windows) {
        CGRect r = sm_wo_local(window->frame, display->screen);
        BOOL light = (index % 2u) == 0u;
        CGPathRef path = sm_draw_create_round_path(r, 10.0);
        sm_draw_cast_shadow(ctx, path, 8.0, 24.0, sm_draw_black(0.30), shadowScale);
        sm_draw_fill_round(ctx, r, 10.0, light ? sm_draw_rgb(0xf4f4f6u, 1.0) : sm_draw_rgb(0x26282cu, 1.0));
        CGRect bar = CGRectMake(r.origin.x, r.origin.y, r.size.width, fmin(28.0, r.size.height));
        CGContextSaveGState(ctx);
        if (path != NULL) {
            CGContextAddPath(ctx, path);
            CGContextClip(ctx);
        }
        sm_draw_fill_round(ctx, bar, 0.0, light ? sm_draw_rgb(0xe6e6eau, 1.0) : sm_draw_rgb(0x1d1f22u, 1.0));
        for (int k = 0; k < 3; k++) {
            sm_draw_fill_round(ctx, CGRectMake(r.origin.x + 12.0 + 20.0 * k, r.origin.y + 8.0, 12.0, 12.0), 6.0,
                               light ? sm_draw_black(0.14) : sm_draw_white(0.16));
        }
        CGContextRestoreGState(ctx);
        sm_draw_stroke_round_inside(ctx, r, 10.0, 0.5, light ? sm_draw_black(0.12) : sm_draw_white(0.12));
        if (path != NULL) {
            CGPathRelease(path);
        }
        index++;
    }
}

@interface SmWoPreviewView : NSView
@property(nonatomic, strong) SmWoScene *scene;
@property(nonatomic, assign) CGFloat fit;
@end

@implementation SmWoPreviewView

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)isOpaque {
    return NO;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    SmWoScene *scene = self.scene;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL || scene == nil) {
        return;
    }
    CGFloat fit = self.fit > 0.0 ? self.fit : 1.0;
    sm_draw_metrics_for_view(self, ctx, fit, &scene->hairline, &scene->shadowScale);
    CGContextSaveGState(ctx);
    if (fit != 1.0) {
        CGContextScaleCTM(ctx, fit, fit);
    }
    if (scene->display != nil) {
        wo_draw_mock_windows(ctx, scene->display, scene->shadowScale);
    }
    [scene drawInContext:ctx];
    CGContextRestoreGState(ctx);
}

@end

/* Headless overlay for `spaceman_mac_render_preview_png`: the first display's mock desktop
 * under the real dim and card, settled, fitted into `size`. No window, no NSApp. */
NSView *sm_preview_build_window_overlay(const uint8_t *payload, size_t len, CGSize size) {
    if (payload == NULL || !(size.width > 0.0) || !(size.height > 0.0)) {
        return nil;
    }
    SmWoCommand *c = sm_wo_parse(payload, len);
    if (c == nil) {
        return nil;
    }
    SmWoScene *scene = [SmWoScene new];
    scene->reduced = c->reduced;
    CGFloat fit = 1.0;
    if (c->op == SM_OVERLAY_OP_SHOW && c->displays.count > 0) {
        SmWoDisplay *display = c->displays.firstObject;
        scene->display = display;
        if (display->screen.width > 0 && display->screen.height > 0) {
            fit = fmin(size.width / (CGFloat)display->screen.width, size.height / (CGFloat)display->screen.height);
        }
        NSInteger active = -1;
        for (NSUInteger i = 0; i < display->windows.count; i++) {
            if ((display->windows[i]->flags & SM_OVERLAY_WIN_FOCUSED) != 0) {
                active = (NSInteger)i;
                break;
            }
        }
        [scene setActive:active instant:YES];
        [scene settleAll];
    }
    SmWoPreviewView *view = [[SmWoPreviewView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    view.scene = scene;
    view.fit = fit > 0.0 ? fit : 1.0;
    return view;
}

/* A flipped input with a green stretch row and a red mirror row makes an inverted
 * contentsCenter visible even if the source and destination are both upright. */
static BOOL wo_test_shadow_center(void) {
    CGContextRef bitmap = sm_draw_create_shadow_bitmap(NULL, 4, 10, 1);
    if (bitmap == NULL) {
        return NO;
    }
    CGRect center = CGRectMake(0, 2, 4, 1);
    CGContextSetRGBFillColor(bitmap, 0, 1, 0, 1);
    CGContextFillRect(bitmap, center);
    CGContextSetRGBFillColor(bitmap, 1, 0, 0, 1);
    CGContextFillRect(bitmap, CGRectMake(0, 7, 4, 1));
    SmDrawShadow *shadow = [[SmDrawShadow alloc] initWithBitmap:bitmap scale:1 center:center];
    CGContextRelease(bitmap);
    if (fabs(shadow.contentsCenter.origin.y - 0.7) > 1e-6) {
        return NO;
    }
    CALayer *layer = [CALayer layer];
    layer.frame = CGRectMake(0, 0, 4, 20);
    layer.contents = (__bridge id)shadow.image;
    layer.contentsCenter = shadow.contentsCenter;
    uint32_t pixels[20][4] = {0};
    CGContextRef output = sm_draw_create_shadow_bitmap(pixels, 4, 20, 1);
    if (output == NULL) {
        return NO;
    }
    [layer renderInContext:output];
    CGContextRelease(output);
    /* Linear filtering can reduce alpha at the midpoint of a one-pixel strip. */
    uint32_t pixel = pixels[10][2];
    return ((pixel >> 8) & 0xffu) > 127u && ((pixel >> 16) & 0xffu) < 128u;
}

SM_TEST_HOOK uint32_t spaceman_mac_test_wo_layers(void) {
    @autoreleasepool {
        uint32_t bits = wo_test_shadow_center() ? 1u : 0u;
        SmWoContentLayer *content = [SmWoContentLayer layer];
        /* A detached layer can return nil by default. Supply an action to suppress. */
        content.actions = @{ @"contents": [CABasicAnimation animationWithKeyPath:@"contents"] };
        if ([content actionForKey:@"contents"] == nil) {
            bits |= 2u;
        }
        if (![NSThread isMainThread]) {
            return bits;
        }
        NSRect frame = NSMakeRect(0, 0, 200, 200);
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered defer:YES];
        SmWoView *view = [[SmWoView alloc] initWithFrame:frame];
        panel.contentView = view;
        [view.layer addSublayer:content];
        [panel displayIfNeeded];
        if (panel != nil && view.layer != nil && !view.layer.geometryFlipped && !content.contentsAreFlipped) {
            bits |= 4u;
        }
        [panel setFrame:NSMakeRect(10, 10, 240, 220) display:NO];
        if (content.superlayer == view.layer && !view.layer.geometryFlipped && !content.contentsAreFlipped) {
            bits |= 8u;
        }
        return bits;
    }
}
