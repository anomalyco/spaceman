/* `SmSettingsPaneView`: draw nodes, hit targets, keyed critically damped springs,
 * hover / press / drag, menus, and the shortcut recorder.
 *
 * The pane view never creates subviews: each layout pass rebuilds immutable draw
 * nodes and hit targets from the current `SmSettingsModel`, while springs persist by
 * stable string key so motion stays continuous across live snapshot updates. The
 * 120 Hz timer stops itself as soon as everything settles (zero idle wakeups).
 */
#include "settings/shared.h"
#include "overlay_panel.h"

#import <QuartzCore/QuartzCore.h>
#include <math.h>

/* ------------------------------------------------------------------------- */
/* Spring (reuses `SmSpring` / `sm_spring_step` from `overlay_panel.h`)      */
/* ------------------------------------------------------------------------- */

static const double kSmSettingsSpringMaxDt = 0.05;
static const double kSmSettingsSpringEpsilon = 0.002;

static double sm_settings_spring_duration(double omega) {
    double w = (isfinite(omega) && omega > 0.0) ? omega : SM_DS_OMEGA_SWITCH;
    return (2.0 * M_PI) / w;
}

/* ------------------------------------------------------------------------- */
/* Pane view                                                                 */
/* ------------------------------------------------------------------------- */

@implementation SmSettingsHit
@end

@implementation SmSettingsNode
@end

@interface SmSettingsSpringBox : NSObject {
@public
    SmSpring spring;
    BOOL moving;
}
@end

@implementation SmSettingsSpringBox
@end

@implementation SmSettingsSliderSpec
@end

@interface SmSettingsPaneView ()
@property(nonatomic, strong) NSMutableDictionary<NSString *, SmSettingsSpringBox *> *springs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSValue *> *liftRows;
@property(nonatomic, strong) NSTimer *tickTimer;
@property(nonatomic, strong) NSTimer *wakeTimer;
@property(nonatomic, assign) CFTimeInterval lastTick;
@property(nonatomic, strong) NSTrackingArea *trackingArea;
@property(nonatomic, strong) SmSettingsHit *activeHit;
@property(nonatomic, strong) NSMenu *activeMenu;
@property(nonatomic, strong) id recordMonitor;
@property(nonatomic, assign) BOOL hasRecorderSeq;
- (void)ensureTicking;
@end

@implementation SmSettingsPaneView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        _nodes = [[NSMutableArray alloc] init];
        _hits = [[NSMutableArray alloc] init];
        _anchors = [[NSMutableDictionary alloc] init];
        _optimistic = [[NSMutableDictionary alloc] init];
        _drafts = [[NSMutableDictionary alloc] init];
        _disclosures = [[NSMutableDictionary alloc] init];
        _dropRects = [[NSMutableDictionary alloc] init];
        _springs = [[NSMutableDictionary alloc] init];
        _liftRows = [[NSMutableDictionary alloc] init];
        _sliderSpecs = [[NSMutableDictionary alloc] init];
        _cardSeparators = [[NSMutableArray alloc] init];
        _pal = sm_settings_palette(NO);
        _shadowScale = 1.0;
        _dragRule = -1;
        _dropTarget = -1;
        _buildClip = NSZeroRect;
        _buildAlpha = 1.0;
    }
    return self;
}

- (void)dealloc {
    [_tickTimer invalidate];
    [_wakeTimer invalidate];
    if (_recordMonitor != nil) {
        [NSEvent removeMonitor:_recordMonitor];
    }
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return !self.previewMode;
}

- (BOOL)resignFirstResponder {
    if (self.keyboardFocus) {
        self.keyboardFocus = NO;
        [self setNeedsDisplay:YES];
    }
    return [super resignFirstResponder];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

/* --- Model & layout ---------------------------------------------------- */

- (void)applyModel:(SmSettingsModel *)model {
    if (model == nil) {
        return;
    }
    if (self.dragActive) {
        self.pendingModel = model;
        return;
    }
    self.pendingModel = nil;
    self.model = model;
    [self.optimistic removeAllObjects];
    [self.drafts removeAllObjects];
    self.reduceMotion = [model hasFlag0:SM_SETTINGS_F0_REDUCE_MOTION];
    [self handleRecorderModel:model];
    [self rebuildLayout];
}

- (void)flushPendingModel {
    if (self.pendingModel != nil && !self.dragActive) {
        [self applyModel:self.pendingModel];
    }
}

/* Adopts a model deferred during a drag, keeping the draft of `key` (the slider being
 * released) so its committed value stays on screen until Blood answers. */
- (void)adoptPendingModelKeepingDraft:(NSString *)key {
    if (self.pendingModel == nil || self.dragActive) {
        return;
    }
    NSNumber *keep = key != nil ? self.drafts[key] : nil;
    [self applyModel:self.pendingModel];
    if (keep != nil) {
        self.drafts[key] = keep;
    }
}

- (void)rebuildLayout {
    if (!self.previewMode) {
        /* `addToolTipRect:owner:` does not retain its owner: drop the rects before the
         * hits that own their strings. */
        [self removeAllToolTips];
    }
    [self.nodes removeAllObjects];
    [self.hits removeAllObjects];
    [self.anchors removeAllObjects];
    [self.dropRects removeAllObjects];
    [self.sliderSpecs removeAllObjects];
    [self.cardSeparators removeAllObjects];
    NSDictionary<NSString *, NSValue *> *prevLiftRows = self.liftRows.count > 0 ? [self.liftRows copy] : nil;
    [self.liftRows removeAllObjects];
    self.cursorY = SM_DS_CONTENT_TOP;
    self.blockCount = 0;
    self.cardRowCount = 0;
    self.buildClip = NSZeroRect;
    self.buildAlpha = 1.0;
    if (self.model != nil) {
        sm_settings_build_pane(self);
    }
    CGFloat h = fmax(ceil(self.cursorY + SM_DS_BOTTOM_MARGIN), self.viewportHeight);
    if (fabs(self.frame.size.height - h) > 0.25) {
        [self setFrameSize:NSMakeSize(self.frame.size.width, h)];
    }
    for (NSString *liftKey in prevLiftRows) {
        if (self.liftRows[liftKey] == nil) {
            [self.springs removeObjectForKey:liftKey];
        }
    }
    [self pruneOffscreenLiftSprings];
    [self updateHover];
    [self rebuildTooltips];
    [self.root updateEdgeFades];
    [self setNeedsDisplay:YES];
}

- (void)rebuildTooltips {
    if (self.previewMode) {
        return;
    }
    for (SmSettingsHit *hit in self.hits) {
        if (hit.tooltip.length > 0) {
            [self addToolTipRect:hit.rect owner:hit.tooltip userData:NULL];
        }
    }
}

- (void)addNode:(NSRect)frame draw:(SmSettingsDrawBlock)draw {
    if (draw == nil) {
        return;
    }
    SmSettingsNode *node = [[SmSettingsNode alloc] init];
    node.frame = frame;
    node.draw = draw;
    node.clip = self.buildClip;
    node.alpha = self.buildAlpha;
    [self.nodes addObject:node];
}

- (SmSettingsHit *)addHit:(NSRect)rect key:(NSString *)key click:(SmSettingsActionBlock)click {
    SmSettingsHit *hit = [[SmSettingsHit alloc] init];
    NSRect r = rect;
    if (!NSIsEmptyRect(self.buildClip)) {
        r = NSIntersectionRect(r, self.buildClip);
    }
    hit.rect = r;
    hit.key = key;
    hit.click = click;
    if (self.buildAlpha >= 0.5 && !NSIsEmptyRect(r)) {
        [self.hits addObject:hit];
    }
    return hit;
}

/* --- Animation ---------------------------------------------------------- */

- (CGFloat)anim:(NSString *)key target:(CGFloat)target omega:(CGFloat)omega {
    if (key == nil || !isfinite(target)) {
        return target;
    }
    double duration = sm_settings_spring_duration(omega);
    SmSettingsSpringBox *box = self.springs[key];
    if (box == nil) {
        box = [[SmSettingsSpringBox alloc] init];
        sm_spring_snap(&box->spring, target, duration);
        box->moving = NO;
        self.springs[key] = box;
        return target;
    }
    BOOL retarget = fabs(box->spring.target - target) > 1e-9;
    if (self.reduceMotion || self.previewMode) {
        /* Snap, including springs already in flight when Reduce Motion turns on. */
        sm_spring_snap(&box->spring, target, duration);
        box->moving = NO;
    } else {
        sm_spring_set_target(&box->spring, target, duration, false);
        if (retarget) {
            box->moving = YES;
            [self ensureTicking];
        }
    }
    return box->spring.value;
}

- (void)trackLiftRow:(NSString *)key row:(NSRect)row {
    if (key.length == 0) {
        return;
    }
    self.liftRows[[@"lift." stringByAppendingString:key]] = [NSValue valueWithRect:row];
}

- (CGFloat)rowLift:(NSString *)key row:(NSRect)row forced:(BOOL)forced {
    NSString *liftKey = [@"lift." stringByAppendingString:key];
    self.liftRows[liftKey] = [NSValue valueWithRect:row];
    CGFloat target = (forced || [self pointerIn:row]) ? 1.0 : 0.0;
    return sm_settings_clamp([self anim:liftKey target:target omega:SM_DS_OMEGA_SWITCH], 0.0, 1.0);
}

- (void)resetLiftSprings {
    if (self.liftRows.count == 0) {
        return;
    }
    for (NSString *liftKey in self.liftRows) {
        [self.springs removeObjectForKey:liftKey];
    }
    [self.liftRows removeAllObjects];
}

- (void)pruneOffscreenLiftSprings {
    if (self.window == nil || self.liftRows.count == 0) {
        return;
    }
    NSRect visible = self.visibleRect;
    NSMutableArray<NSString *> *stale = nil;
    for (NSString *liftKey in self.liftRows) {
        if (!NSIntersectsRect(self.liftRows[liftKey].rectValue, visible)) {
            if (stale == nil) {
                stale = [[NSMutableArray alloc] init];
            }
            [stale addObject:liftKey];
        }
    }
    for (NSString *liftKey in stale) {
        [self.springs removeObjectForKey:liftKey];
        [self.liftRows removeObjectForKey:liftKey];
    }
}

- (CGFloat)animVelocity:(NSString *)key {
    SmSettingsSpringBox *box = key != nil ? self.springs[key] : nil;
    return box != nil ? box->spring.velocity : 0.0;
}

- (void)setOptimisticValue:(double)value forKey:(NSString *)key {
    if (key != nil) {
        self.optimistic[key] = @(value);
    }
}

- (double)optimisticValueForKey:(NSString *)key fallback:(double)fallback {
    NSNumber *n = key != nil ? self.optimistic[key] : nil;
    return n != nil ? n.doubleValue : fallback;
}

- (BOOL)anySpringMoving {
    for (NSString *key in self.springs) {
        if (self.springs[key]->moving) {
            return YES;
        }
    }
    return NO;
}

/* Effects that need per-frame redraws (the saved checkmark only needs its expiry). */
- (BOOL)framedEffectsActive:(CFTimeInterval)now {
    if (self.recordingCommand != nil && !self.reduceMotion) {
        return YES;
    }
    return self.highlightSlug != nil && now - self.highlightStart < SM_DS_HIGHLIGHT_SEC;
}

- (void)ensureTicking {
    if (self.previewMode || self.tickTimer != nil) {
        return;
    }
    self.lastTick = CACurrentMediaTime();
    __weak SmSettingsPaneView *weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 / 120.0 repeats:YES block:^(NSTimer *t) {
        SmSettingsPaneView *strongSelf = weakSelf;
        if (strongSelf == nil) {
            [t invalidate];
            return;
        }
        [strongSelf tick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.tickTimer = timer;
}

/* One-shot wakeups for the saved checkmark expiry and the recording time limit, so an
 * otherwise idle pane never runs the 120 Hz timer just to wait. */
- (void)scheduleTimedWakeup {
    [self.wakeTimer invalidate];
    self.wakeTimer = nil;
    if (self.previewMode) {
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval due = INFINITY;
    if (self.savedCommand != nil) {
        due = fmin(due, self.savedUntil);
    }
    if (self.recordingCommand != nil) {
        due = fmin(due, self.recordStart + SM_DS_RECORD_LIMIT_SEC);
    }
    if (!isfinite(due)) {
        return;
    }
    __weak SmSettingsPaneView *weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:fmax(due - now, 0.0) + 0.01 repeats:NO block:^(NSTimer *t) {
        SM_SETTINGS_UNUSED(t);
        SmSettingsPaneView *strongSelf = weakSelf;
        if (strongSelf != nil) {
            strongSelf.wakeTimer = nil;
            [strongSelf expireTimedEffects];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.wakeTimer = timer;
}

/* Returns YES when a relayout is needed. */
- (BOOL)expireTimedEffectsAt:(CFTimeInterval)now {
    BOOL relayout = NO;
    if (self.recordingCommand != nil && now - self.recordStart >= SM_DS_RECORD_LIMIT_SEC) {
        [self endRecordingAndNotify:YES];
        relayout = YES;
    }
    if (self.savedCommand != nil && now >= self.savedUntil) {
        self.savedCommand = nil;
        relayout = YES;
    }
    return relayout;
}

- (void)expireTimedEffects {
    if ([self expireTimedEffectsAt:CACurrentMediaTime()]) {
        [self rebuildLayout];
    }
    [self scheduleTimedWakeup];
}

- (void)tick {
    CFTimeInterval now = CACurrentMediaTime();
    double dt = fmin(fmax(now - self.lastTick, 0.0), 0.05);
    self.lastTick = now;
    BOOL relayout = NO;
    for (NSString *key in self.springs) {
        SmSettingsSpringBox *box = self.springs[key];
        if (!box->moving) {
            continue;
        }
        box->moving = sm_spring_step(&box->spring, fmin(dt, kSmSettingsSpringMaxDt), kSmSettingsSpringEpsilon) ? YES : NO;
        if ([key hasPrefix:@"dis."]) {
            relayout = YES;
        }
    }
    if ([self expireTimedEffectsAt:now]) {
        relayout = YES;
        [self scheduleTimedWakeup];
    }
    if (self.highlightSlug != nil && now - self.highlightStart >= SM_DS_HIGHLIGHT_SEC) {
        self.highlightSlug = nil;
    }
    if (relayout) {
        [self rebuildLayout];
    } else {
        [self setNeedsDisplay:YES];
    }
    /* Re-check after the relayout: it may have retargeted springs. */
    if (![self anySpringMoving] && ![self framedEffectsActive:now]) {
        [self.tickTimer invalidate];
        self.tickTimer = nil;
    }
}

- (CGFloat)recordPulse {
    if (self.previewMode || self.reduceMotion) {
        return 0.85;
    }
    double phase = (CACurrentMediaTime() - self.recordStart) * SM_DS_PULSE_HZ;
    double wave = 0.5 - 0.5 * cos(phase * 2.0 * M_PI);
    return (CGFloat)(0.35 + 0.65 * wave);
}

/* --- Interaction state -------------------------------------------------- */

- (SmSettingsInteract)interact:(NSString *)key {
    if (key == nil || self.previewMode) {
        return SmSettingsInteractIdle;
    }
    if (self.pressKey != nil) {
        if ([self.pressKey isEqualToString:key]) {
            return self.pressInside ? SmSettingsInteractPress : SmSettingsInteractHover;
        }
        return SmSettingsInteractIdle;
    }
    if (self.hoverKey != nil && [self.hoverKey isEqualToString:key]) {
        return SmSettingsInteractHover;
    }
    return SmSettingsInteractIdle;
}

- (NSInteger)hoverIndexForPrefix:(NSString *)prefix {
    NSString *k = self.pressKey != nil ? self.pressKey : self.hoverKey;
    if (k == nil || prefix == nil || self.previewMode || ![k hasPrefix:prefix]) {
        return -1;
    }
    NSString *rest = [k substringFromIndex:prefix.length];
    if (rest.length == 0) {
        return -1;
    }
    return rest.integerValue;
}

- (BOOL)pointerIn:(NSRect)rect {
    return !self.previewMode && self.pointerInside && !self.dragging && !self.dragActive && NSMouseInRect(self.pointer, rect, YES);
}

- (SmSettingsHit *)hitAt:(NSPoint)p {
    for (NSUInteger i = self.hits.count; i > 0; i--) {
        SmSettingsHit *hit = self.hits[i - 1];
        if (NSMouseInRect(p, hit.rect, YES)) {
            return hit;
        }
    }
    return nil;
}

- (void)updateHover {
    NSString *key = nil;
    if (self.pointerInside && !self.previewMode && self.root.modalKind == SmSettingsModalNone) {
        key = [self hitAt:self.pointer].key;
    }
    BOOL same = (key == nil && self.hoverKey == nil) || (key != nil && [key isEqualToString:self.hoverKey]);
    if (!same) {
        self.hoverKey = key;
        [self setNeedsDisplay:YES];
    }
}

- (void)contentDidScroll {
    if (self.window == nil) {
        return;
    }
    [self pruneOffscreenLiftSprings];
    if (self.dragActive || !self.pointerInside) {
        return;
    }
    self.pointer = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
    if (!NSMouseInRect(self.pointer, self.visibleRect, YES)) {
        self.pointerInside = NO;
    }
    [self updateHover];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.previewMode) {
        return;
    }
    if (self.trackingArea != nil) {
        [self removeTrackingArea:self.trackingArea];
    }
    NSTrackingAreaOptions options = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited
        | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:options owner:self userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)mouseMoved:(NSEvent *)event {
    self.pointer = [self convertPoint:event.locationInWindow fromView:nil];
    /* Nothing behind an open modal's scrim hovers. */
    self.pointerInside = self.root.modalKind == SmSettingsModalNone;
    [self updateHover];
}

- (void)mouseEntered:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)mouseExited:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    self.pointerInside = NO;
    if (self.hoverKey != nil) {
        self.hoverKey = nil;
        [self setNeedsDisplay:YES];
    }
}

/* Ends a press or drag that never saw its mouseUp (lost to another app, a menu, ...). */
- (void)cancelDrag {
    SmSettingsHit *hit = self.activeHit;
    self.activeHit = nil;
    self.pressKey = nil;
    self.pressInside = NO;
    if (hit != nil && hit.drag != nil) {
        hit.drag(self, self.pointer, 3);
    }
    if (self.dragActive) {
        self.dragActive = NO;
        self.dragging = NO;
        self.dragRule = -1;
        self.dropTarget = -1;
        [self flushPendingModel];
    }
    [self.root flushPendingRulesRefresh];
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (self.dragActive || self.activeHit != nil) {
        [self cancelDrag];
    }
    [self.window makeFirstResponder:self];
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.pointerWasInside = self.pointerInside;
    self.pointer = p;
    self.pointerInside = YES;
    self.keyboardFocus = NO;
    SmSettingsHit *hit = [self hitAt:p];
    if (self.recordingCommand != nil && (hit == nil || ![hit.key hasPrefix:@"rec."])) {
        [self stopRecordingAndNotify:YES];
        hit = [self hitAt:p];
    }
    if (hit == nil) {
        if (self.focusedSlider != nil) {
            self.focusedSlider = nil;
            [self setNeedsDisplay:YES];
        }
        return;
    }
    if (self.focusedSlider != nil && ![hit.key isEqualToString:self.focusedSlider]) {
        self.focusedSlider = nil;
    }
    self.activeHit = hit;
    self.pressKey = hit.key;
    self.pressInside = YES;
    if (hit.drag != nil) {
        self.dragActive = YES;
        hit.drag(self, p, 0);
    }
    [self setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent *)event {
    SmSettingsHit *hit = self.activeHit;
    if (hit == nil) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.pointer = p;
    self.pressInside = NSMouseInRect(p, hit.rect, YES);
    if (hit.drag != nil) {
        hit.drag(self, p, 1);
    }
    [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)event {
    SmSettingsHit *hit = self.activeHit;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.pointer = p;
    self.activeHit = nil;
    self.pressKey = nil;
    if (hit != nil) {
        if (hit.drag != nil) {
            /* End the drag first: the release may commit against the newest model or pop a
             * menu (nested run loop) that must see live updates. */
            self.dragActive = NO;
            [self adoptPendingModelKeepingDraft:hit.key];
            hit.drag(self, p, 2);
        } else if (NSMouseInRect(p, hit.rect, YES) && hit.click != nil) {
            hit.click(self);
        }
    }
    [self.root flushPendingRulesRefresh];
    [self updateHover];
    [self setNeedsDisplay:YES];
}

- (void)rightMouseDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (self.keyboardFocus) {
        self.keyboardFocus = NO;
        [self setNeedsDisplay:YES];
    }
    if (self.dragActive || self.activeHit != nil) {
        [self cancelDrag];
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.pointer = p;
    SmSettingsHit *hit = [self hitAt:p];
    if (hit != nil && hit.rightClick != nil) {
        if (self.recordingCommand != nil) {
            [self stopRecordingAndNotify:YES];
        }
        hit.rightClick(self);
        return;
    }
    [super rightMouseDown:event];
}

- (void)keyDown:(NSEvent *)event {
    if (![self handleKeyDown:event]) {
        [super keyDown:event];
    }
}

- (BOOL)handleKeyDown:(NSEvent *)event {
    if (event.keyCode == 53 && (self.dragActive || self.activeHit != nil)) {
        [self cancelDrag];
        return YES;
    }
    NSString *key = self.focusedSlider;
    if (key == nil) {
        return NO;
    }
    SmSettingsSliderSpec *spec = self.sliderSpecs[key];
    if (spec == nil) {
        return NO;
    }
    NSEventModifierFlags mods = event.modifierFlags
        & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl);
    NSInteger dir = 0;
    switch (event.keyCode) {
        case 123: /* left */
        case 125: /* down */
            dir = -1;
            break;
        case 124: /* right */
        case 126: /* up */
            dir = 1;
            break;
        case 53: /* escape */
            self.focusedSlider = nil;
            [self setNeedsDisplay:YES];
            return YES;
        default:
            return NO;
    }
    if (mods != 0) {
        return NO;
    }
    SmSettingsSliderRange range = spec.range;
    int64_t value = range.value;
    int64_t step = range.step > 0 ? range.step : 1;
    int64_t next = value + (int64_t)dir * step;
    if (range.format == SmSettingsSliderPointsOrOff) {
        /* Valid values are 0 (Off) or 320 and above. */
        if (dir > 0 && value < 320) {
            next = 320;
        } else if (dir < 0 && value <= 320) {
            next = 0;
        } else if (dir < 0 && next < 320) {
            next = 320;
        }
    }
    /* Never pull an out-of-range config value back toward the slider's reach on a step up. */
    int64_t hi = (int64_t)range.max_value > value ? (int64_t)range.max_value : value;
    int64_t lo = (int64_t)range.min_value < value ? (int64_t)range.min_value : value;
    if (dir < 0) {
        lo = range.min_value;
    }
    if (next < lo) {
        next = lo;
    }
    if (next > hi) {
        next = hi;
    }
    self.keyboardFocus = YES;
    if (next == value && !range.mixed) {
        [self setNeedsDisplay:YES];
        return YES;
    }
    int32_t chosen = (int32_t)next;
    self.drafts[key] = @(chosen);
    if (spec.commit != nil && !spec.commit(self, chosen)) {
        [self.drafts removeObjectForKey:key];
    }
    [self rebuildLayout];
    return YES;
}

/* --- Menus -------------------------------------------------------------- */

- (void)popUpMenu:(NSMenu *)menu inRect:(NSRect)rect {
    if (self.previewMode || menu == nil || self.window == nil) {
        return;
    }
    [self cancelMenus];
    self.activeMenu = menu;
    self.pressKey = nil;
    self.activeHit = nil;
    [self setNeedsDisplay:YES];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(rect), NSMaxY(rect) + 4.0) inView:self];
    if (self.activeMenu == menu) {
        self.activeMenu = nil;
    }
    NSWindow *window = self.window;
    if (window == nil || !window.isVisible) {
        self.pointerInside = NO;
        self.hoverKey = nil;
        return;
    }
    NSPoint p = [self convertPoint:window.mouseLocationOutsideOfEventStream fromView:nil];
    self.pointer = p;
    self.pointerInside = self.root.modalKind == SmSettingsModalNone && NSMouseInRect(p, self.visibleRect, YES);
    [self.root flushPendingRulesRefresh];
    [self updateHover];
    [self setNeedsDisplay:YES];
}

- (void)cancelMenus {
    NSMenu *menu = self.activeMenu;
    self.activeMenu = nil;
    if (menu != nil) {
        [menu cancelTrackingWithoutAnimation];
    }
}

- (void)cancelInteraction {
    self.keyboardFocus = NO;
    [self cancelMenus];
    [self stopRecordingAndNotify:YES];
    [self cancelDrag];
}

- (BOOL)isInteracting {
    return self.dragActive || self.dragging || self.activeHit != nil || self.activeMenu != nil;
}

- (void)clearTransientEffects {
    self.highlightSlug = nil;
    self.savedCommand = nil;
    [self scheduleTimedWakeup];
}

- (NSArray<NSRunningApplication *> *)runningRegularApps {
    if (self.previewMode) {
        return @[];
    }
    NSMutableArray<NSRunningApplication *> *apps = [[NSMutableArray alloc] init];
    NSMutableSet<NSString *> *seen = [[NSMutableSet alloc] init];
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        NSString *bundle = app.bundleIdentifier;
        if (app.activationPolicy != NSApplicationActivationPolicyRegular || bundle.length == 0) {
            continue;
        }
        NSString *folded = bundle.lowercaseString;
        if (sm_is_own_pid(app.processIdentifier) || sm_is_own_bundle_id(bundle.UTF8String) || [seen containsObject:folded]) {
            continue;
        }
        [seen addObject:folded];
        [apps addObject:app];
    }
    [apps sortUsingComparator:^NSComparisonResult(NSRunningApplication *a, NSRunningApplication *b) {
        NSString *na = a.localizedName;
        if (na == nil) {
            na = a.bundleIdentifier;
        }
        NSString *nb = b.localizedName;
        if (nb == nil) {
            nb = b.bundleIdentifier;
        }
        return [(na != nil ? na : @"") localizedCaseInsensitiveCompare:(nb != nil ? nb : @"")];
    }];
    return apps;
}

/* --- Shortcut recorder -------------------------------------------------- */

- (void)startRecording:(NSString *)command {
    if (command.length == 0) {
        return;
    }
    if (self.previewMode) {
        /* Headless previews show the recording row only: no monitor, timer, or emit. */
        self.recordingCommand = command;
        return;
    }
    if (self.recordingCommand != nil) {
        [self endRecordingAndNotify:YES];
    }
    self.refusalCommand = nil;
    self.refusalMessage = nil;
    self.heldModifiers = 0;
    SmBuf b;
    sm_settings_build_u8_str(&b, (uint8_t)SM_SETTINGS_CMD_SET_RECORDING, 1u, command);
    if (!sm_settings_buf_send(&b)) {
        [self rebuildLayout];
        return;
    }
    self.recordingCommand = command;
    self.recordStart = CACurrentMediaTime();
    __weak SmSettingsPaneView *weakSelf = self;
    self.recordMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskFlagsChanged)
                                                               handler:^NSEvent *(NSEvent *event) {
        SmSettingsPaneView *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.recordingCommand == nil) {
            return event;
        }
        NSWindow *window = strongSelf.window;
        if (window == nil || !window.isKeyWindow || (event.window != nil && event.window != window)) {
            return event;
        }
        [strongSelf recordEvent:event];
        return nil;
    }];
    [self ensureTicking];
    [self scheduleTimedWakeup];
    [self rebuildLayout];
}

- (void)recordEvent:(NSEvent *)event {
    NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSEventModifierFlags mods = flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption
        | NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (event.type == NSEventTypeFlagsChanged) {
        self.heldModifiers = (NSUInteger)mods;
        if (mods != 0) {
            self.refusalCommand = nil;
            self.refusalMessage = nil;
        }
        [self rebuildLayout];
        return;
    }
    if (event.type != NSEventTypeKeyDown || event.isARepeat) {
        return;
    }
    unsigned short code = event.keyCode;
    /* Esc (with or without Shift) cancels locally, matching Blood's recorder. */
    if (code == 53 && (mods & ~NSEventModifierFlagShift) == 0) {
        [self stopRecordingAndNotify:YES];
        return;
    }
    self.refusalMessage = nil;
    self.refusalCommand = nil;
    uint8_t m = 0;
    if ((mods & NSEventModifierFlagControl) != 0) {
        m |= (uint8_t)SM_SETTINGS_MOD_CONTROL;
    }
    if ((mods & NSEventModifierFlagOption) != 0) {
        m |= (uint8_t)SM_SETTINGS_MOD_OPTION;
    }
    if ((mods & NSEventModifierFlagShift) != 0) {
        m |= (uint8_t)SM_SETTINGS_MOD_SHIFT;
    }
    if ((mods & NSEventModifierFlagCommand) != 0) {
        m |= (uint8_t)SM_SETTINGS_MOD_COMMAND;
    }
    NSString *chars = event.charactersIgnoringModifiers;
    SmBuf b;
    sm_settings_build_record_shortcut(&b, self.recordingCommand, (uint16_t)code, m, chars);
    (void)sm_settings_buf_send(&b);
    [self rebuildLayout];
}

/* Stops recording without relaying out; returns YES when recording or refusal state cleared. */
- (BOOL)endRecordingAndNotify:(BOOL)notify {
    if (self.recordMonitor != nil) {
        [NSEvent removeMonitor:self.recordMonitor];
        self.recordMonitor = nil;
    }
    BOOL hadRefusal = self.refusalCommand != nil || self.refusalMessage != nil;
    self.refusalCommand = nil;
    self.refusalMessage = nil;
    if (self.recordingCommand == nil) {
        return hadRefusal;
    }
    self.recordingCommand = nil;
    self.heldModifiers = 0;
    if (notify && !self.previewMode) {
        SmBuf b;
        sm_settings_build_u8_str(&b, (uint8_t)SM_SETTINGS_CMD_SET_RECORDING, 0u, @"");
        (void)sm_settings_buf_send(&b);
    }
    [self scheduleTimedWakeup];
    return YES;
}

- (void)stopRecordingAndNotify:(BOOL)notify {
    if ([self endRecordingAndNotify:notify]) {
        [self rebuildLayout];
    }
}

/* Called from `applyModel:`, which relays out right after (so nothing here does). */
- (void)handleRecorderModel:(SmSettingsModel *)model {
    if (!self.hasRecorderSeq) {
        self.hasRecorderSeq = YES;
        self.lastRecorderSeq = model.recorderSeq;
        return;
    }
    if (model.recorderSeq == self.lastRecorderSeq) {
        return;
    }
    self.lastRecorderSeq = model.recorderSeq;
    NSString *cmd = model.recorderCommand.length > 0 ? model.recorderCommand : self.recordingCommand;
    BOOL matches = self.recordingCommand != nil
        && (model.recorderCommand.length == 0 || [self.recordingCommand isEqualToString:model.recorderCommand]);
    if (model.recorderState == SM_SETTINGS_RECORDER_SAVED) {
        self.savedCommand = cmd;
        self.savedUntil = CACurrentMediaTime() + SM_DS_SAVED_SEC;
        self.refusalCommand = nil;
        self.refusalMessage = nil;
        /* A save for row A must not cancel a recording the user already moved to row B. */
        if (matches) {
            (void)[self endRecordingAndNotify:YES];
        }
        [self scheduleTimedWakeup];
    } else if (model.recorderState == SM_SETTINGS_RECORDER_REFUSED) {
        if (matches) {
            self.refusalCommand = cmd;
            self.refusalMessage = model.recorderMessage.length > 0 ? model.recorderMessage : @"That shortcut is already in use";
        }
    } else if (matches) {
        /* Blood cancelled (Esc variants, timeout): it already released the hotkey hold. */
        (void)[self endRecordingAndNotify:NO];
    }
}

/* --- Anchors & highlight ------------------------------------------------ */

- (void)pulseAnchor:(NSString *)slug {
    if (slug.length == 0) {
        return;
    }
    self.highlightSlug = slug;
    self.highlightStart = self.previewMode ? 0.0 : CACurrentMediaTime();
    [self ensureTicking];
    [self setNeedsDisplay:YES];
}

- (NSRect)anchorRect:(NSString *)slug {
    NSValue *v = slug != nil ? self.anchors[slug] : nil;
    return v != nil ? v.rectValue : NSZeroRect;
}

- (void)drawHighlight:(CGContextRef)ctx {
    NSString *slug = self.highlightSlug;
    if (slug == nil) {
        return;
    }
    NSRect r = [self anchorRect:slug];
    if (NSIsEmptyRect(r)) {
        return;
    }
    CGFloat env = 0.8;
    if (!self.previewMode) {
        double t = CACurrentMediaTime() - self.highlightStart;
        if (t >= SM_DS_HIGHLIGHT_SEC) {
            return;
        }
        env = t < 0.15 ? (CGFloat)(t / 0.15) : (CGFloat)(1.0 - (t - 0.15) / (SM_DS_HIGHLIGHT_SEC - 0.15));
        env = sm_settings_clamp(env, 0.0, 1.0);
    }
    NSRect pill = NSInsetRect(r, SM_DS_HOVER_INSET, SM_DS_HOVER_INSET);
    sm_settings_round(ctx, pill, SM_DS_R_CARD - SM_DS_HOVER_INSET, sm_settings_alpha(self.pal.accent, 0.16 * env),
        sm_settings_alpha(self.pal.accent, 0.60 * env));
}

/* --- Drawing ------------------------------------------------------------ */

- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL) {
        return;
    }
    CGFloat scale = 1.0;
    sm_draw_metrics_for_view(self.previewMode ? nil : self, ctx, 1.0, NULL, &scale);
    self.shadowScale = scale;
    for (SmSettingsNode *node in self.nodes) {
        NSRect f = node.frame;
        if (!NSIsEmptyRect(f) && !NSIntersectsRect(NSInsetRect(f, -24.0, -24.0), dirtyRect)) {
            continue;
        }
        CGContextSaveGState(ctx);
        if (!NSIsEmptyRect(node.clip)) {
            CGContextClipToRect(ctx, NSRectToCGRect(node.clip));
        }
        BOOL layer = node.alpha < 0.999;
        if (layer) {
            CGContextSetAlpha(ctx, sm_settings_clamp(node.alpha, 0.0, 1.0));
            NSRect bounds = !NSIsEmptyRect(node.clip) ? node.clip : NSInsetRect(f, -24.0, -24.0);
            CGContextBeginTransparencyLayerWithRect(ctx, NSRectToCGRect(bounds), NULL);
        }
        node.draw(self, ctx);
        if (layer) {
            CGContextEndTransparencyLayer(ctx);
        }
        CGContextRestoreGState(ctx);
    }
    CGContextSaveGState(ctx);
    [self drawHighlight:ctx];
    CGContextRestoreGState(ctx);
    if (self.dragging) {
        CGContextSaveGState(ctx);
        sm_settings_rules_draw_drag(self, ctx);
        CGContextRestoreGState(ctx);
    }
}

@end
