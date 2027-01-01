/* Onboarding root view: lifecycle, animation, hit-testing, and pointer/key input. */
#include "onboarding/shared.h"

/* ------------------------------------------------------------------------- */
/* Hit targets                                                               */
/* ------------------------------------------------------------------------- */

@implementation SmObHit
@end

/* ------------------------------------------------------------------------- */
/* Root view                                                                 */
/* ------------------------------------------------------------------------- */

@implementation SmOnboardingRootView

- (instancetype)initWithFrame:(NSRect)frame previewMode:(BOOL)preview {
    self = [super initWithFrame:frame];
    if (self != nil) {
        _previewMode = preview;
        _pal = sm_settings_palette(NO);
        _hits = [[NSMutableArray alloc] init];
        _cardDropRects = [[NSMutableArray alloc] init];
        _cardDropWs = [[NSMutableArray alloc] init];
        _tooltipOwners = [[NSMutableArray alloc] init];
        _stepAlpha = 1.0;
        _stepOffsetX = 0.0;
    }
    return self;
}

- (void)dealloc {
    [_animTimer invalidate];
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return !self.previewMode;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (BOOL)reduceMotion {
    if (self.previewMode) {
        return YES;
    }
    if (self.model != nil && [self.model hasF0:SM_ONBOARDING_F0_REDUCE_MOTION]) {
        return YES;
    }
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
}

- (void)refreshPalette {
    uint8_t appearance = self.model != nil ? self.model.appearance : (uint8_t)SM_SETTINGS_APPEARANCE_SYSTEM;
    if (!self.previewMode && self.window != nil) {
        NSAppearance *want = nil;
        if (appearance == SM_SETTINGS_APPEARANCE_LIGHT) {
            want = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        } else if (appearance == SM_SETTINGS_APPEARANCE_DARK) {
            want = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        }
        NSAppearanceName have = self.window.appearance.name;
        NSAppearanceName wantName = want.name;
        BOOL same = (have == nil && wantName == nil) || (have != nil && wantName != nil && [have isEqualToString:wantName]);
        if (!same) {
            self.window.appearance = want;
            sm_ob_position_traffic_lights(self.window);
        }
    }
    BOOL light = NO;
    if (appearance == SM_SETTINGS_APPEARANCE_LIGHT) {
        light = YES;
    } else if (appearance == SM_SETTINGS_APPEARANCE_SYSTEM && !self.previewMode) {
        NSAppearance *effective = self.window != nil ? self.window.effectiveAppearance : NSApp.effectiveAppearance;
        light = !sm_appearance_is_dark(effective);
    }
    self.pal = sm_settings_palette(light);
    if (!self.previewMode && self.window != nil) {
        self.window.backgroundColor = sm_draw_nscolor(self.pal.window_bg);
    }
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (!self.previewMode && self.model != nil && self.model.appearance == SM_SETTINGS_APPEARANCE_SYSTEM) {
        [self refreshPalette];
    }
    if (!self.previewMode && self.window != nil) {
        sm_ob_position_traffic_lights(self.window);
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window != nil && self.model != nil) {
        [self refreshPalette];
    }
}

- (void)stopAnimTimer {
    if (self.animTimer != nil) {
        [self.animTimer invalidate];
        self.animTimer = nil;
    }
}

- (BOOL)needsAnimation {
    if (self.previewMode || self.model == nil) {
        return NO;
    }
    if (self.model.step == SM_ONBOARDING_STEP_SETUP && self.model.accessibility == SM_ONBOARDING_PERM_WAITING) {
        return YES;
    }
    if (self.stepAlpha < 0.999 || fabs(self.stepOffsetX) > 0.1) {
        return YES;
    }
    if (self.hasStagePose && self.model.step == SM_ONBOARDING_STEP_TRY_IT && ![self reduceMotion]) {
        if (fabs(self.stagePose.workspace_pos - self.stageTarget.workspace_pos) > 0.002) {
            return YES;
        }
        for (int i = 0; i < 2; i++) {
            for (int s = 0; s < 2; s++) {
                NSRect a = self.stagePose.rects[i][s];
                NSRect b = self.stageTarget.rects[i][s];
                if (fabs(a.origin.x - b.origin.x) > 0.15 || fabs(a.origin.y - b.origin.y) > 0.15
                    || fabs(a.size.width - b.size.width) > 0.15 || fabs(a.size.height - b.size.height) > 0.15
                    || fabs(self.stagePose.lift[i][s] - self.stageTarget.lift[i][s]) > 0.005
                    || fabs(self.stagePose.behind[i][s] - self.stageTarget.behind[i][s]) > 0.005) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

- (void)ensureAnimTimer {
    if (![self needsAnimation]) {
        [self stopAnimTimer];
        return;
    }
    if (self.animTimer != nil) {
        return;
    }
    self.lastTick = CACurrentMediaTime();
    __weak SmOnboardingRootView *weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:(1.0 / 60.0) repeats:YES block:^(NSTimer *t) {
        SM_SETTINGS_UNUSED(t);
        [weakSelf tickAnimation];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.animTimer = timer;
}

static CGFloat sm_ob_lerp(CGFloat a, CGFloat b, CGFloat k) {
    return a + (b - a) * k;
}

- (void)tickAnimation {
    CFTimeInterval now = CACurrentMediaTime();
    CGFloat dt = (CGFloat)fmin(fmax(now - self.lastTick, 0.001), 0.05);
    self.lastTick = now;

    CGFloat kStep = 1.0 - exp(-16.0 * dt);
    self.stepAlpha = sm_ob_lerp(self.stepAlpha, 1.0, kStep);
    self.stepOffsetX = sm_ob_lerp(self.stepOffsetX, 0.0, kStep);
    if (self.stepAlpha > 0.995) { self.stepAlpha = 1.0; }
    if (fabs(self.stepOffsetX) < 0.15) { self.stepOffsetX = 0.0; }

    if (self.model != nil && self.model.step == SM_ONBOARDING_STEP_SETUP
        && self.model.accessibility == SM_ONBOARDING_PERM_WAITING) {
        self.spinnerPhase = fmod(self.spinnerPhase + dt * 1.15, 1.0);
    }

    if (self.hasStagePose && self.model != nil && self.model.step == SM_ONBOARDING_STEP_TRY_IT) {
        CGFloat kStage = 1.0 - exp(-14.0 * dt);
        SmOnboardingStagePose p = self.stagePose;
        SmOnboardingStagePose tgt = self.stageTarget;
        p.workspace = tgt.workspace;
        p.desks[0] = tgt.desks[0];
        p.desks[1] = tgt.desks[1];
        p.reduce_motion = tgt.reduce_motion;
        p.workspace_pos = sm_ob_lerp(p.workspace_pos, tgt.workspace_pos, kStage);
        for (int i = 0; i < 2; i++) {
            for (int s = 0; s < 2; s++) {
                NSRect a = p.rects[i][s];
                NSRect b = tgt.rects[i][s];
                p.rects[i][s] = NSMakeRect(
                    sm_ob_lerp(a.origin.x, b.origin.x, kStage),
                    sm_ob_lerp(a.origin.y, b.origin.y, kStage),
                    sm_ob_lerp(a.size.width, b.size.width, kStage),
                    sm_ob_lerp(a.size.height, b.size.height, kStage)
                );
                p.lift[i][s] = sm_ob_lerp(p.lift[i][s], tgt.lift[i][s], kStage);
                p.behind[i][s] = sm_ob_lerp(p.behind[i][s], tgt.behind[i][s], kStage);
            }
        }
        self.stagePose = p;
        if (![self needsAnimation]) {
            self.stagePose = tgt;
        }
    }

    [self setNeedsDisplay:YES];
    if (![self needsAnimation]) {
        [self stopAnimTimer];
    }
}

- (void)applyModel:(SmOnboardingModel *)model opening:(BOOL)opening {
    if (model == nil) {
        return;
    }
    BOOL stepChanged = self.model != nil && self.model.step != model.step;
    self.model = model;
    [self refreshPalette];

    BOOL still = [self reduceMotion];
    if (stepChanged || opening) {
        self.arrangeScrollY = 0.0;
        self.arrangeMaxScroll = 0.0;
    }
    if (stepChanged) {
        [self cancelInteraction];
        [self clearHeldModifiers];
        if (!still && !opening) {
            self.stepAlpha = 0.0;
            if (model.direction == SM_ONBOARDING_DIR_FORWARD) {
                self.stepOffsetX = 24.0;
            } else if (model.direction == SM_ONBOARDING_DIR_BACKWARD) {
                self.stepOffsetX = -24.0;
            } else {
                self.stepOffsetX = 0.0;
            }
        } else {
            self.stepAlpha = 1.0;
            self.stepOffsetX = 0.0;
        }
    } else if (opening || still) {
        self.stepAlpha = 1.0;
        self.stepOffsetX = 0.0;
    }

    SmOnboardingDemoDesk desks[2] = { model.desk0, model.desk1 };
    SmOnboardingStagePose tgt;
    sm_onboarding_stage_target(model.demoWorkspace, desks, still, &tgt);
    self.stageTarget = tgt;
    if (!self.hasStagePose || opening || still || stepChanged) {
        self.stagePose = tgt;
        self.hasStagePose = YES;
    }

    if (!self.previewMode && self.window != nil) {
        NSWindowLevel want = [model hasF0:SM_ONBOARDING_F0_FLOAT_WINDOW] ? NSFloatingWindowLevel : NSNormalWindowLevel;
        if (self.window.level != want) {
            self.window.level = want;
        }
    }
    [self ensureAnimTimer];
    [self setNeedsDisplay:YES];
}

- (void)cancelInteraction {
    self.pressKey = nil;
    self.pressInside = NO;
    self.tilePressActive = NO;
    self.tileDragging = NO;
    self.dragBundle = nil;
    self.dropTarget = SM_OB_DROP_NONE;
    [self setNeedsDisplay:YES];
}

- (void)clearHeldModifiers {
    if (!self.previewMode && self.lastHeldMods != 0u) {
        self.lastHeldMods = 0u;
        sm_ob_emit_mods(0u);
    }
}

- (void)resetForClose {
    [self stopAnimTimer];
    [self cancelInteraction];
    [self clearHeldModifiers];
    self.hoverKey = nil;
    self.hasStagePose = NO;
    self.arrangeScrollY = 0.0;
    self.arrangeMaxScroll = 0.0;
    self.arrangeViewport = NSZeroRect;
    self.activeHitClip = NSZeroRect;
}

- (SmSettingsInteract)interact:(NSString *)key {
    if (self.previewMode || key == nil) {
        return SmSettingsInteractIdle;
    }
    if (self.pressKey != nil && [self.pressKey isEqualToString:key] && self.pressInside) {
        return SmSettingsInteractPress;
    }
    if (self.hoverKey != nil && [self.hoverKey isEqualToString:key] && !self.tileDragging) {
        return SmSettingsInteractHover;
    }
    return SmSettingsInteractIdle;
}

- (SmObHit *)addHit:(NSRect)rect key:(NSString *)key action:(void (^)(void))action {
    NSRect clipped = NSIsEmptyRect(self.activeHitClip) ? rect : NSIntersectionRect(rect, self.activeHitClip);
    SmObHit *h = [[SmObHit alloc] init];
    h.rect = clipped;
    h.key = key;
    h.action = action;
    if (!NSIsEmptyRect(clipped)) {
        [self.hits addObject:h];
    }
    return h;
}

- (SmObHit *)hitAt:(NSPoint)p {
    for (NSInteger i = (NSInteger)self.hits.count - 1; i >= 0; i--) {
        SmObHit *h = self.hits[(NSUInteger)i];
        if (NSMouseInRect(p, h.rect, YES)) {
            return h;
        }
    }
    return nil;
}

- (void)syncTooltips {
    if (self.previewMode) {
        return;
    }
    [self removeAllToolTips];
    [self.tooltipOwners removeAllObjects];
    for (SmObHit *h in self.hits) {
        if (h.tooltip.length > 0) {
            [self.tooltipOwners addObject:h.tooltip];
            [self addToolTipRect:h.rect owner:h.tooltip userData:NULL];
        }
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    SM_SETTINGS_UNUSED(dirtyRect);
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL) {
        return;
    }
    [self.hits removeAllObjects];
    [self.cardDropRects removeAllObjects];
    [self.cardDropWs removeAllObjects];
    self.stripDropRect = NSZeroRect;
    self.arrangeViewport = NSZeroRect;
    self.arrangeMaxScroll = 0.0;
    self.activeHitClip = NSZeroRect;

    SmSettingsPalette pal = self.pal;
    CGFloat scale = 1.0;
    sm_draw_metrics_for_view(self.previewMode ? nil : self, ctx, 1.0, NULL, &scale);
    NSSize s = self.bounds.size;

    sm_draw_set_fill(ctx, pal.window_bg);
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, s.width, s.height));

    /* Preview-only traffic lights at (18, 18). */
    if (self.previewMode) {
        const SmDrawColor lights[3] = { pal.traffic_close, pal.traffic_min, pal.traffic_zoom };
        for (int i = 0; i < 3; i++) {
            CGFloat lx = SM_OB_TRAFFIC_X + 20.0 * (CGFloat)i;
            NSRect lr = NSMakeRect(lx, SM_OB_TRAFFIC_Y, 12.0, 12.0);
            sm_settings_dot(ctx, NSMidX(lr), NSMidY(lr), 12.0, lights[i]);
            sm_settings_stroke_inside(ctx, lr, 6.0, sm_settings_pixel(ctx), sm_draw_black(0.14));
        }
    }

    /* Subtle top-right close/dismiss button inside the 48pt draggable strip. */
    NSRect closeR = NSMakeRect(s.width - 20.0 - 28.0, (SM_OB_TOP_H - 28.0) / 2.0, 28.0, 28.0);
    SmSettingsInteract cfx = [self interact:@"top.close"];
    if (cfx != SmSettingsInteractIdle) {
        sm_settings_fill_round(ctx, closeR, 7.0, sm_settings_wash(pal, cfx));
    }
    sm_settings_symbol(ctx, @"xmark", NSInsetRect(closeR, 7.0, 7.0), 11.5, NSFontWeightMedium,
        cfx != SmSettingsInteractIdle ? pal.label_primary : pal.label_tertiary);
    SmObHit *closeHit = [self addHit:closeR key:@"top.close" action:^{
        sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_DISMISS);
    }];
    closeHit.tooltip = @"Close setup tour";

    if (self.model == nil) {
        return;
    }

    NSRect area = NSMakeRect(0.0, SM_OB_TOP_H, s.width, fmax(s.height - SM_OB_TOP_H - SM_OB_FOOTER_TOTAL, 100.0));
    CGContextSaveGState(ctx);
    BOOL fading = self.stepAlpha < 0.999;
    if (fabs(self.stepOffsetX) > 0.05) {
        CGContextTranslateCTM(ctx, self.stepOffsetX, 0.0);
    }
    if (fading) {
        CGContextSetAlpha(ctx, sm_draw_clamp01(self.stepAlpha));
        CGContextBeginTransparencyLayer(ctx, NULL);
    }
    sm_ob_draw_step(self, ctx, area, scale);
    if (fading) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);

    sm_ob_draw_footer(self, ctx, scale);
    [self syncTooltips];
}

/* --- Pointer & keyboard events ------------------------------------------ */

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.previewMode) {
        return;
    }
    if (self.trackingArea != nil) {
        [self removeTrackingArea:self.trackingArea];
    }
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
          owner:self
       userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)mouseMoved:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSString *key = [self hitAt:p].key;
    BOOL same = (key == nil && self.hoverKey == nil) || (key != nil && [key isEqualToString:self.hoverKey]);
    if (!same) {
        self.hoverKey = key;
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseExited:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    if (self.hoverKey != nil) {
        self.hoverKey = nil;
        [self setNeedsDisplay:YES];
    }
}

- (void)scrollWheel:(NSEvent *)event {
    if (self.previewMode || self.model == nil || self.model.step != SM_ONBOARDING_STEP_ARRANGE
        || !(self.arrangeMaxScroll > 0.0)) {
        [super scrollWheel:event];
        return;
    }
    CGFloat dy = event.scrollingDeltaY;
    if (!event.hasPreciseScrollingDeltas) {
        dy *= 24.0;
    }
    CGFloat next = fmax(0.0, fmin(self.arrangeMaxScroll, self.arrangeScrollY - dy));
    if (fabs(next - self.arrangeScrollY) > 0.01) {
        self.arrangeScrollY = next;
        if (self.tileDragging) {
            self.dragPoint = [self convertPoint:event.locationInWindow fromView:nil];
        }
        [self setNeedsDisplay:YES];
    }
}

- (NSInteger)dropTargetAt:(NSPoint)p {
    if (!NSIsEmptyRect(self.arrangeViewport) && !NSMouseInRect(p, self.arrangeViewport, YES)) {
        return SM_OB_DROP_NONE;
    }
    for (NSUInteger i = 0; i < self.cardDropRects.count; i++) {
        if (NSMouseInRect(p, self.cardDropRects[i].rectValue, YES)) {
            return self.cardDropWs[i].integerValue;
        }
    }
    if (!NSIsEmptyRect(self.stripDropRect) && NSMouseInRect(p, self.stripDropRect, YES)) {
        return SM_OB_DROP_FLOAT;
    }
    return SM_OB_DROP_NONE;
}

- (void)mouseDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    SmObHit *hit = [self hitAt:p];
    if (hit != nil) {
        self.pressKey = hit.key;
        self.pressInside = YES;
        if (hit.isTile) {
            self.tilePressActive = YES;
            self.tileDragging = NO;
            self.dragFromWs = hit.tileWorkspace;
            self.dragIndex = hit.tileIndex;
            self.dragBundle = hit.tileBundle;
            self.dragTileSize = (hit.tileSize.width > 0.0 && hit.tileSize.height > 0.0) ? hit.tileSize : hit.rect.size;
            self.dragStart = p;
            self.dragPoint = p;
            self.dropTarget = SM_OB_DROP_NONE;
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (p.y < SM_OB_TOP_H && self.window != nil) {
        [self.window performWindowDragWithEvent:event];
        return;
    }
    [super mouseDown:event];
}

- (void)mouseDragged:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.tilePressActive) {
        self.dragPoint = p;
        CGFloat dx = fabs(p.x - self.dragStart.x);
        CGFloat dy = fabs(p.y - self.dragStart.y);
        if (!self.tileDragging && fmax(dx, dy) >= SM_OB_DRAG_SLOP) {
            self.tileDragging = YES;
            self.pressInside = NO;
        }
        if (self.tileDragging) {
            self.dropTarget = [self dropTargetAt:p];
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (self.pressKey != nil) {
        SmObHit *hit = [self hitAt:p];
        BOOL inside = hit != nil && [hit.key isEqualToString:self.pressKey];
        if (inside != self.pressInside) {
            self.pressInside = inside;
            [self setNeedsDisplay:YES];
        }
    }
}

- (void)mouseUp:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.tilePressActive && self.tileDragging) {
        NSInteger target = [self dropTargetAt:p];
        uint8_t from = self.dragFromWs;
        uint32_t idx = self.dragIndex;
        NSString *bundle = self.dragBundle;
        [self cancelInteraction];
        if (target == SM_OB_DROP_FLOAT) {
            sm_ob_emit_set_floating(bundle, YES);
        } else if (target >= 1 && target <= (NSInteger)SM_WORKSPACE_MAX && (uint8_t)target != from) {
            sm_ob_emit_move_tile(from, idx, (uint8_t)target);
        }
        return;
    }
    NSString *pressed = self.pressKey;
    [self cancelInteraction];
    if (pressed != nil) {
        SmObHit *hit = [self hitAt:p];
        if (hit != nil && [hit.key isEqualToString:pressed] && hit.action != nil) {
            hit.action();
        }
    }
}

- (void)keyDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (event.keyCode == 53) { /* Escape */
        [self cancelOperation:nil];
        return;
    }
    if (self.model != nil && self.model.step == SM_ONBOARDING_STEP_TRY_IT) {
        if (!event.isARepeat) {
            uint8_t mods = sm_ob_mods_from_flags(event.modifierFlags);
            NSString *chars = event.charactersIgnoringModifiers;
            sm_ob_emit_key((uint16_t)event.keyCode, mods, chars != nil ? chars : @"");
        }
        return;
    }
    [super keyDown:event];
}

- (void)flagsChanged:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (self.model != nil && self.model.step == SM_ONBOARDING_STEP_TRY_IT) {
        uint8_t mods = sm_ob_mods_from_flags(event.modifierFlags);
        if (mods != self.lastHeldMods) {
            self.lastHeldMods = mods;
            sm_ob_emit_mods(mods);
        }
        return;
    }
    [super flagsChanged:event];
}

- (void)cancelOperation:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    if (self.tileDragging || self.tilePressActive) {
        [self cancelInteraction];
        return;
    }
    sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_DISMISS);
}

@end
