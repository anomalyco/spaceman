/* Window Overlay palette, glyphs, shadow cache, scene drawing, and layer sync. */
#include "window_overlay/window_overlay_shared.h"

/* ------------------------------------------------------------------------- */
/* Palette, fonts, text fit, and app-icon helpers (shared in `overlay_draw`) */
/* ------------------------------------------------------------------------- */

/* OKLCH palette (hue 255) resolved to sRGB. */
static SmDrawColor wo_text(void) {
    return sm_draw_rgb(0xe4e6e9u, 1.0);
}

static SmDrawColor wo_quiet(void) {
    return sm_draw_rgb(0xb6b9bdu, 1.0);
}

static SmDrawColor wo_faint(void) {
    return sm_draw_rgb(0x86898fu, 1.0);
}

static SmDrawColor wo_ink_on_bright(void) {
    return sm_draw_rgb(0x15191du, 1.0);
}

static NSFont *wo_name_font(void) {
    return [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
}

static NSFont *wo_hint_font(void) {
    return [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
}

SM_WO_HIDDEN NSFont *sm_wo_label_font(void) {
    return [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
}

static NSFont *wo_chip_font(BOOL current) {
    return [NSFont monospacedDigitSystemFontOfSize:12.0 weight:current ? NSFontWeightSemibold : NSFontWeightMedium];
}

/* Draws `s` cut to `max_w`, fading out over its last points when it runs long. */
static void wo_draw_text_fit(CGContextRef ctx, NSString *s, NSFont *font, SmDrawColor color, CGFloat x, CGFloat top,
                             CGFloat h, CGFloat max_w) {
    if (s.length == 0 || max_w <= 0.0) {
        return;
    }
    if (sm_draw_text_width(s, font) <= max_w + 0.01) {
        sm_draw_text(s, font, color, x, top, h);
        return;
    }
    CGRect box = CGRectMake(x, top - 3.0, max_w, h + 6.0);
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, box);
    CGContextBeginTransparencyLayerWithRect(ctx, box, NULL);
    sm_draw_text(s, font, color, x, top, h);
    CGFloat fade = fmin(WO_TEXT_FADE, max_w / 2.0);
    sm_draw_erase_edge(ctx, CGRectMake(CGRectGetMaxX(box) - fade, box.origin.y, fade, box.size.height), false);
    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
}

/* The app's display name (never a window title); cached by `icons.m`. */
static NSString *wo_app_name(NSString *bundle) {
    if (bundle.length == 0) {
        return @"";
    }
    NSString *name = sm_icon_app_name(bundle);
    if (name.length == 0) {
        name = sm_icon_fallback_name(bundle);
    }
    return name.length > 0 ? name : bundle;
}

/* An app's icon in `r`, or the initial of `name` in a rounded square (oracle `card::app_icon`). */
static void wo_draw_app_icon(CGContextRef ctx, NSString *bundle, NSString *name, CGRect r, CGFloat alpha) {
    SmDrawIconFallback fallback = { 0.14, 0.5, 7.0, wo_quiet() };
    sm_draw_app_icon(ctx, bundle, name, r, alpha, fallback);
}

/* ------------------------------------------------------------------------- */
/* Glyphs (oracle `window_overlay/glyphs.rs`, 14 x 14, line 1.4)             */
/* ------------------------------------------------------------------------- */

static void wo_stroke_path(CGContextRef ctx, CGPathRef path, CGLineCap cap, SmDrawColor ink) {
    CGContextSaveGState(ctx);
    sm_draw_set_stroke(ctx, ink);
    CGContextSetLineWidth(ctx, WO_LINE);
    CGContextSetLineCap(ctx, cap);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextAddPath(ctx, path);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

static void wo_polyline(CGContextRef ctx, const CGPoint *points, size_t count, CGLineCap cap, SmDrawColor ink) {
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddLines(path, NULL, points, count);
    wo_stroke_path(ctx, path, cap, ink);
    CGPathRelease(path);
}

static void wo_glyph_float(CGContextRef ctx, SmDrawColor ink, SmDrawColor under) {
    CGMutablePathRef back = CGPathCreateMutable();
    CGPathAddRoundedRect(back, NULL, CGRectMake(1.3, 4.6, 7.8, 7.8), 1.8, 1.8);
    wo_stroke_path(ctx, back, kCGLineCapRound, under);
    CGPathRelease(back);
    CGMutablePathRef front = CGPathCreateMutable();
    CGPathAddRoundedRect(front, NULL, CGRectMake(4.9, 1.3, 7.8, 7.8), 1.8, 1.8);
    SmDrawColor wash = ink;
    wash.a *= 0.18;
    sm_draw_set_fill(ctx, wash);
    CGContextAddPath(ctx, front);
    CGContextFillPath(ctx);
    wo_stroke_path(ctx, front, kCGLineCapRound, ink);
    CGPathRelease(front);
}

static void wo_glyph_pin(CGContextRef ctx, SmDrawColor ink) {
    static const CGPoint outline[13] = {
        { 4.9, 1.3 }, { 9.1, 1.3 }, { 8.5, 5.2 }, { 10.9, 7.3 }, { 10.9, 8.4 }, { 7.6, 8.4 }, { 7.6, 12.0 },
        { 7.0, 13.1 }, { 6.4, 12.0 }, { 6.4, 8.4 }, { 3.1, 8.4 }, { 3.1, 7.3 }, { 5.5, 5.2 },
    };
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddLines(path, NULL, outline, 13);
    CGPathCloseSubpath(path);
    sm_draw_set_fill(ctx, ink);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

static void wo_glyph_fullscreen(CGContextRef ctx, SmDrawColor ink) {
    const CGFloat a = 1.8;
    const CGFloat b = 5.2;
    const CGFloat c = 8.8;
    const CGFloat d = 12.2;
    CGPoint corners[4][3] = {
        { { a, b }, { a, a }, { b, a } },
        { { c, a }, { d, a }, { d, b } },
        { { a, c }, { a, d }, { b, d } },
        { { c, d }, { d, d }, { d, c } },
    };
    for (int i = 0; i < 4; i++) {
        wo_polyline(ctx, corners[i], 3, kCGLineCapButt, ink);
    }
}

static void wo_glyph_plus(CGContextRef ctx, SmDrawColor ink) {
    CGPoint v[2] = { { 7.0, 3.2 }, { 7.0, 10.8 } };
    CGPoint h[2] = { { 3.2, 7.0 }, { 10.8, 7.0 } };
    wo_polyline(ctx, v, 2, kCGLineCapRound, ink);
    wo_polyline(ctx, h, 2, kCGLineCapRound, ink);
}

static CGPoint wo_turn(CGPoint p, uint8_t side) {
    switch (side) {
    case SM_DIR_RIGHT:
        return CGPointMake(WO_GLYPH - p.x, p.y);
    case SM_DIR_UP:
        return CGPointMake(p.y, p.x);
    case SM_DIR_DOWN:
        return CGPointMake(p.y, WO_GLYPH - p.x);
    default:
        return p;
    }
}

static void wo_glyph_arrow(CGContextRef ctx, uint8_t side, SmDrawColor ink) {
    CGPoint shaft[2] = { wo_turn(CGPointMake(11.4, 7.0), side), wo_turn(CGPointMake(2.8, 7.0), side) };
    CGPoint head[3] = {
        wo_turn(CGPointMake(6.3, 3.4), side),
        wo_turn(CGPointMake(2.7, 7.0), side),
        wo_turn(CGPointMake(6.3, 10.6), side),
    };
    wo_polyline(ctx, shaft, 2, kCGLineCapRound, ink);
    wo_polyline(ctx, head, 3, kCGLineCapButt, ink);
}

/* Draws a control's glyph centered in `box`. */
static void wo_draw_glyph(CGContextRef ctx, WoControl control, CGRect box, SmDrawColor ink) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, CGRectGetMidX(box) - WO_GLYPH / 2.0, CGRectGetMidY(box) - WO_GLYPH / 2.0);
    switch (control.kind) {
    case WO_CONTROL_FLOAT:
        wo_glyph_float(ctx, ink, wo_faint());
        break;
    case WO_CONTROL_PIN:
        wo_glyph_pin(ctx, ink);
        break;
    case WO_CONTROL_FULLSCREEN:
        wo_glyph_fullscreen(ctx, ink);
        break;
    case WO_CONTROL_SWAP:
        wo_glyph_arrow(ctx, control.arg, ink);
        break;
    case WO_CONTROL_SEND:
        wo_glyph_plus(ctx, ink);
        break;
    default:
        break;
    }
    CGContextRestoreGState(ctx);
}

/* ------------------------------------------------------------------------- */
/* Scene: one card and dim per active window, springing between windows      */
/* ------------------------------------------------------------------------- */

@implementation SmWoBox
@end

@implementation SmWoCard
@end

#define WO_CARD_SHADOW_MAX_PT 1024.0

static void wo_draw_card_shadows_direct(CGContextRef ctx, CGRect rect, CGFloat shadowScale) {
    static const CGFloat shadows[4][4] = {
        { 1.0, 2.0, 0.0, 0.24 },
        { 6.0, 14.0, -3.0, 0.26 },
        { 18.0, 38.0, -10.0, 0.34 },
        { 40.0, 80.0, -20.0, 0.30 },
    };
    for (int i = 0; i < 4; i++) {
        CGFloat spread = shadows[i][2];
        CGPathRef cast = sm_draw_create_round_path(
            CGRectInset(rect, -spread, -spread), fmax(WO_CARD_RADIUS + spread, 0.0)
        );
        sm_draw_cast_shadow(ctx, cast, shadows[i][0], shadows[i][1],
                            sm_draw_black(shadows[i][3]), shadowScale);
        if (cast != NULL) {
            CGPathRelease(cast);
        }
    }
}

/* The broadest shadow is inset 20 pt and offset down 40 pt. Its straight sides
 * reach constant alpha 100 pt from the corners horizontally, 140/60 vertically.
 * Leave two extra points for interpolation across the edges of the strip.
 * Stretch each long axis independently so even a very wide, short card stays small. */
#define WO_SHADOW_CAP 102u
#define WO_SHADOW_STRIP 2u
#define WO_SHADOW_SPAN (2u * WO_SHADOW_CAP + WO_SHADOW_STRIP)

static SmDrawShadow *wo_create_shadow(size_t w, size_t h, uint32_t scale) {
    size_t bw = w + 2u * (size_t)WO_CARD_SHADOW_SIDE * scale;
    size_t bh = h + (size_t)(WO_CARD_SHADOW_TOP + WO_CARD_SHADOW_BOTTOM) * scale;
    CGContextRef bitmap = sm_draw_create_shadow_bitmap(NULL, bw, bh, scale);
    if (bitmap == NULL) {
        return nil;
    }
    CGRect rect = CGRectMake(WO_CARD_SHADOW_SIDE, WO_CARD_SHADOW_TOP, (CGFloat)w / scale, (CGFloat)h / scale);
    wo_draw_card_shadows_direct(bitmap, rect, scale);
    BOOL stretchX = w == WO_SHADOW_SPAN * scale;
    BOOL stretchY = h == WO_SHADOW_SPAN * scale;
    CGRect center = CGRectZero;
    if (stretchX || stretchY) {
        center = CGRectMake(stretchX ? WO_CARD_SHADOW_SIDE + WO_SHADOW_CAP : 0.0,
                            stretchY ? WO_CARD_SHADOW_TOP + WO_SHADOW_CAP + 40.0 : 0.0,
                            stretchX ? WO_SHADOW_STRIP : (CGFloat)bw / scale,
                            stretchY ? WO_SHADOW_STRIP : (CGFloat)bh / scale);
    }
    SmDrawShadow *shadow = [[SmDrawShadow alloc] initWithBitmap:bitmap scale:scale center:center];
    CGContextRelease(bitmap);
    return shadow;
}

static SmDrawShadow *wo_card_shadow(SmWoCard *card, CGSize size, uint32_t scale) {
    if (card == nil || scale == 0 || scale > 4 || !(size.width > 0 && size.height > 0)) {
        return nil;
    }
    size_t span = WO_SHADOW_SPAN * scale;
    size_t w = (size_t)llround(fmin(size.width * scale, span));
    size_t h = (size_t)llround(fmin(size.height * scale, span));
    if (w == 0 || h == 0) {
        return nil;
    }
    SmDrawShadow *cached = card->shadow;
    if (cached.scale == scale
        && CGImageGetWidth(cached.image) == w + 2u * (size_t)WO_CARD_SHADOW_SIDE * scale
        && CGImageGetHeight(cached.image) == h + (size_t)(WO_CARD_SHADOW_TOP + WO_CARD_SHADOW_BOTTOM) * scale) {
        return cached;
    }
    if (w == span && h == span) {
        /* Cards own the shared raster. The last departing card releases it. */
        static __weak SmDrawShadow *prototypes[4];
        @synchronized (SmWoCard.class) {
            cached = prototypes[scale - 1];
            if (cached == nil) {
                cached = wo_create_shadow(w, h, scale);
                prototypes[scale - 1] = cached;
            }
        }
    } else {
        cached = wo_create_shadow(w, h, scale);
    }
    card->shadow = cached;
    return cached;
}

/* Bounding rect of a card including its largest outer drop shadow and hairline. */
static CGRect wo_card_shadow_bounds(CGRect rect) {
    if (!(rect.size.width > 0.0) || !(rect.size.height > 0.0)) {
        return CGRectNull;
    }
    return CGRectMake(
        rect.origin.x - WO_CARD_SHADOW_SIDE,
        rect.origin.y - WO_CARD_SHADOW_TOP,
        rect.size.width + 2.0 * WO_CARD_SHADOW_SIDE,
        rect.size.height + WO_CARD_SHADOW_TOP + WO_CARD_SHADOW_BOTTOM
    );
}

static void wo_draw_card_shadows(
    CGContextRef ctx, CGRect rect, CGFloat hairline, CGFloat shadowScale, SmWoCard *card
) {
    uint32_t scale = sm_draw_integer_scale(hairline, shadowScale);
    SmDrawShadow *shadow = wo_card_shadow(card, rect.size, scale);
    if (shadow == nil) {
        wo_draw_card_shadows_direct(ctx, rect, shadowScale);
        return;
    }
    CGRect box = wo_card_shadow_bounds(rect);
    CGFloat w = round(rect.size.width * scale) / scale;
    CGFloat h = round(rect.size.height * scale) / scale;
    box = CGRectInset(box, (rect.size.width - w) / 2.0, (rect.size.height - h) / 2.0);
    [shadow drawInContext:ctx rect:box];
}

static CGRect wo_card_rect_value(SmWoCard *card) {
    return CGRectMake(card->x.value, card->y.value, card->w.value, card->h.value);
}

static CGRect wo_card_rect_target(SmWoCard *card) {
    return CGRectMake(card->x.target, card->y.target, card->w.target, card->h.target);
}

static CGRect wo_dim_bounds(SmWoCard *card) {
    if (!(card->dimW.value > 0.0) || !(card->dimH.value > 0.0)) {
        return CGRectNull;
    }
    return CGRectInset(CGRectMake(card->dimX.value, card->dimY.value, card->dimW.value, card->dimH.value), -2.0, -2.0);
}

static CGRect wo_dim_target_bounds(SmWoCard *card) {
    if (!(card->dimW.target > 0.0) || !(card->dimH.target > 0.0)) {
        return CGRectNull;
    }
    return CGRectInset(CGRectMake(card->dimX.target, card->dimY.target, card->dimW.target, card->dimH.target), -2.0, -2.0);
}

/* Steps `s`, sets `*moving = YES` if still animating, and returns `YES` if `value` changed. */
static BOOL wo_step_spring(SmSpring *s, double dt, double eps, BOOL *moving) {
    double prev = s->value;
    if (sm_spring_step(s, dt, eps)) {
        *moving = YES;
    }
    return s->value != prev;
}

@implementation SmWoScene

- (instancetype)init {
    self = [super init];
    if (self) {
        cards = [NSMutableArray array];
        hairline = 0.5;
        shadowScale = 1.0;
    }
    return self;
}

- (SmWoCard *)activeCard {
    for (SmWoCard *card in cards) {
        if (!card->leaving) {
            return card;
        }
    }
    return nil;
}

/* Union of current and target bounds so a traveling card expands its panel once. */
- (CGRect)panelBounds {
    CGRect out = CGRectNull;
    for (SmWoCard *card in cards) {
        out = CGRectUnion(out, wo_dim_bounds(card));
        out = CGRectUnion(out, wo_dim_target_bounds(card));
        out = CGRectUnion(out, wo_card_shadow_bounds(wo_card_rect_value(card)));
        out = CGRectUnion(out, wo_card_shadow_bounds(wo_card_rect_target(card)));
    }
    return out;
}

/* Shows the card and dim for `display->windows[index]` (or none for `index < 0`). */
- (void)setActive:(NSInteger)index instant:(BOOL)instant {
    SmWoCard *keep = nil;
    if (display != nil && index >= 0 && index < (NSInteger)display->windows.count) {
        SmWoWindow *model = display->windows[(NSUInteger)index];
        for (SmWoCard *card in cards) {
            if (sm_win_id_equal(card->window, model->window)) {
                keep = card;
                break;
            }
        }
        BOOL fresh = keep == nil;
        if (fresh) {
            keep = [SmWoCard new];
            keep->window = model->window;
            keep->hot = [NSMutableDictionary dictionary];
            keep->hotControl = kWoNoControl;
            keep->hintControl = kWoNoControl;
            keep->pressed = kWoNoControl;
            sm_spring_snap(&keep->press, 0.0, WO_HOVER);
            [cards addObject:keep];
        }
        if (!fresh && keep->leaving && (instant || reduced)) {
            keep->hintControl = kWoNoControl;
            if (keep->hint.initialized) {
                sm_spring_snap(&keep->hint, 0.0, WO_HINT_OUT);
            }
            for (SmWoBox *box in keep->hot.allValues) {
                sm_spring_snap(&box->spring, 0.0, WO_HOVER);
            }
        }
        keep->contentDirty = YES;
        keep->model = model;
        keep->leaving = NO;
        keep->plan = sm_wo_plan(model, display);
        keep->name = model->bundle != nil ? wo_app_name(model->bundle) : @"";
        NSArray<NSValue *> *fronts = sm_wo_fronts(display, (NSUInteger)index, NO);
        keep->covers = sm_wo_fronts(display, (NSUInteger)index, YES);
        CGPoint origin = sm_wo_place(display->screen, model->frame, keep->plan->size, fronts);
        CGRect frame = sm_wo_local(model->frame, display->screen);
        bool snapPlace = (fresh || instant || reduced) ? true : false;
        sm_spring_set_target(&keep->x, origin.x, WO_TRAVEL, snapPlace);
        sm_spring_set_target(&keep->y, origin.y, WO_TRAVEL, snapPlace);
        sm_spring_set_target(&keep->w, keep->plan->size.width, WO_TRAVEL, snapPlace);
        sm_spring_set_target(&keep->h, keep->plan->size.height, WO_TRAVEL, snapPlace);
        sm_spring_set_target(&keep->dimX, frame.origin.x, WO_TRAVEL, snapPlace);
        sm_spring_set_target(&keep->dimY, frame.origin.y, WO_TRAVEL, snapPlace);
        sm_spring_set_target(&keep->dimW, frame.size.width, WO_TRAVEL, snapPlace);
        sm_spring_set_target(&keep->dimH, frame.size.height, WO_TRAVEL, snapPlace);
        if (fresh && !instant) {
            sm_spring_snap(&keep->opacity, 0.0, WO_ENTER);
            sm_spring_snap(&keep->scale, reduced ? 1.0 : WO_REST_SCALE, WO_ENTER);
        }
        sm_spring_set_target(&keep->opacity, 1.0, WO_ENTER, instant ? true : false);
        sm_spring_set_target(&keep->scale, 1.0, WO_ENTER, (instant || reduced) ? true : false);
    }
    for (SmWoCard *card in cards) {
        if (card == keep || card->leaving) {
            continue;
        }
        card->leaving = YES;
        if (card->pressed.kind != WO_CONTROL_NONE || instant || reduced) {
            card->contentDirty = YES;
        }
        card->hotControl = kWoNoControl;
        card->pressed = kWoNoControl;
        bool snapLeave = (instant || reduced) ? true : false;
        if (card->hint.initialized) {
            sm_spring_set_target(&card->hint, 0.0, WO_HINT_OUT, snapLeave);
        }
        if (snapLeave) {
            card->hintControl = kWoNoControl;
        }
        for (SmWoBox *box in card->hot.allValues) {
            sm_spring_set_target(&box->spring, 0.0, WO_HOVER, snapLeave);
        }
        sm_spring_set_target(&card->press, 0.0, WO_HOVER, snapLeave);
        sm_spring_set_target(&card->opacity, 0.0, WO_EXIT, instant ? true : false);
        sm_spring_set_target(&card->scale, reduced ? 1.0 : WO_REST_SCALE, WO_EXIT, snapLeave);
    }
    if (instant) {
        NSMutableArray<SmWoCard *> *kept = [NSMutableArray array];
        for (SmWoCard *card in cards) {
            if (!card->leaving) {
                [kept addObject:card];
            }
        }
        cards = kept;
    }
}

/* Lights `control` on the active card (hover fills spring over `WO_HOVER`). */
- (BOOL)setHot:(WoControl)control instant:(BOOL)instant {
    SmWoCard *card = [self activeCard];
    if (card == nil || wo_control_equal(card->hotControl, control)) {
        return NO;
    }
    card->contentDirty = YES;
    card->hotControl = control;
    if (control.kind != WO_CONTROL_NONE) {
        NSNumber *key = wo_control_key(control);
        if (card->hot[key] == nil) {
            SmWoBox *box = [SmWoBox new];
            sm_spring_snap(&box->spring, 0.0, WO_HOVER);
            card->hot[key] = box;
        }
        BOOL changed = !wo_control_equal(card->hintControl, control);
        card->hintControl = control;
        if (changed || !card->hint.initialized) {
            sm_spring_snap(&card->hint, 0.0, WO_HINT_IN);
        }
        sm_spring_set_target(&card->hint, 1.0, WO_HINT_IN, instant ? true : false);
    } else if (card->hint.initialized) {
        sm_spring_set_target(&card->hint, 0.0, WO_HINT_OUT, instant ? true : false);
    }
    NSNumber *hotKey = control.kind != WO_CONTROL_NONE ? wo_control_key(control) : nil;
    [card->hot enumerateKeysAndObjectsUsingBlock:^(NSNumber *key, SmWoBox *box, BOOL *stop) {
        (void)stop;
        BOOL lit = hotKey != nil && [key isEqualToNumber:hotKey];
        sm_spring_set_target(&box->spring, lit ? 1.0 : 0.0, WO_HOVER, instant ? true : false);
    }];
    return YES;
}

- (void)setPressed:(WoControl)control {
    SmWoCard *card = [self activeCard];
    if (card == nil) {
        return;
    }
    card->contentDirty = YES;
    if (!card->press.initialized) {
        sm_spring_snap(&card->press, 0.0, WO_HOVER);
    }
    if (control.kind != WO_CONTROL_NONE) {
        card->pressed = control;
        sm_spring_set_target(&card->press, 1.0, WO_HOVER, reduced ? true : false);
    } else {
        sm_spring_set_target(&card->press, 0.0, WO_HOVER, reduced ? true : false);
    }
}

- (void)settleAll {
    NSMutableArray<SmWoCard *> *kept = [NSMutableArray array];
    for (SmWoCard *card in cards) {
        if (card->leaving) {
            continue;
        }
        SmSpring *springs[] = {
            &card->opacity, &card->scale, &card->x, &card->y, &card->w, &card->h,
            &card->dimX, &card->dimY, &card->dimW, &card->dimH, &card->hint, &card->press,
        };
        for (size_t i = 0; i < sizeof(springs) / sizeof(springs[0]); i++) {
            sm_spring_settle(springs[i]);
        }
        [kept addObject:card];
    }
    cards = kept;
}

- (BOOL)step:(double)dt {
    BOOL moving = NO;
    NSMutableArray<SmWoCard *> *gone = nil;
    for (SmWoCard *card in cards) {
        BOOL innerChanged = NO;
        SmSpring *positions[] = {
            &card->x, &card->y, &card->w, &card->h,
            &card->dimX, &card->dimY, &card->dimW, &card->dimH,
        };
        for (size_t i = 0; i < sizeof(positions) / sizeof(positions[0]); i++) {
            wo_step_spring(positions[i], dt, SM_OVERLAY_EPS_POS, &moving);
        }
        wo_step_spring(&card->opacity, dt, SM_OVERLAY_EPS_UNIT, &moving);
        wo_step_spring(&card->scale, dt, SM_OVERLAY_EPS_UNIT, &moving);
        if (wo_step_spring(&card->hint, dt, SM_OVERLAY_EPS_UNIT, &moving)) {
            innerChanged = YES;
        }
        if (wo_step_spring(&card->press, dt, SM_OVERLAY_EPS_UNIT, &moving)) {
            innerChanged = YES;
        }
        for (SmWoBox *box in card->hot.allValues) {
            if (wo_step_spring(&box->spring, dt, SM_OVERLAY_EPS_UNIT, &moving)) {
                innerChanged = YES;
            }
        }
        if (card->hint.initialized && card->hint.target <= 0.0 && card->hint.value <= 0.0) {
            if (card->hintControl.kind != WO_CONTROL_NONE) {
                card->hintControl = kWoNoControl;
                innerChanged = YES;
            }
        }
        if (card->press.initialized && card->press.target <= 0.0 && card->press.value <= 0.0) {
            if (card->pressed.kind != WO_CONTROL_NONE) {
                card->pressed = kWoNoControl;
                innerChanged = YES;
            }
        }
        BOOL removing = card->leaving && card->opacity.value <= 0.0 && card->opacity.target <= 0.0;
        if (innerChanged) {
            card->contentDirty = YES;
        }
        if (removing) {
            if (gone == nil) {
                gone = [NSMutableArray array];
            }
            [gone addObject:card];
        }
    }
    if (gone != nil) {
        [cards removeObjectsInArray:gone];
    }

    return moving;
}

/* The active card's current animated rect, display-local (matches `controlAt:`). */
- (CGRect)cardRect {
    SmWoCard *card = [self activeCard];
    if (card == nil || card->opacity.target <= 0.0) {
        return CGRectNull;
    }
    return wo_card_rect_value(card);
}

- (WoControl)controlAt:(CGPoint)p {
    SmWoCard *card = [self activeCard];
    if (card == nil) {
        return kWoNoControl;
    }
    CGPoint local = CGPointMake(p.x - card->x.value, p.y - card->y.value);
    for (SmWoItem *item in card->plan->items) {
        if (item->control.kind != WO_CONTROL_NONE && CGRectContainsPoint(item->rect, local)) {
            return item->control;
        }
    }
    return kWoNoControl;
}

- (void)drawDim:(SmWoCard *)card context:(CGContextRef)ctx {
    CGFloat alpha = WO_DIM_ALPHA * sm_draw_clamp01(card->opacity.value);
    if (alpha <= 0.002) {
        return;
    }
    CGRect wash = CGRectMake(card->dimX.value, card->dimY.value, card->dimW.value, card->dimH.value);
    if (!(wash.size.width > 0.0) || !(wash.size.height > 0.0)) {
        return;
    }
    if (card->covers.count == 0) {
        sm_draw_fill_round(ctx, wash, WO_DIM_RADIUS, sm_draw_rgb(0x080a0eu, alpha));
        return;
    }
    CGContextSaveGState(ctx);
    CGRect outer = CGRectInset(wash, -2.0, -2.0);
    CGContextClipToRect(ctx, outer);
    /* Subtract each intersecting cover in its own even-odd clip step so overlapping covers
     * never cancel each other out, earlier cards' dims stay intact, and no full-window
     * offscreen transparency layer is allocated. */
    for (NSValue *value in card->covers) {
        CGRect cover = NSRectToCGRect(value.rectValue);
        if (CGRectIsEmpty(CGRectIntersection(cover, wash))) {
            continue;
        }
        CGPathRef hole = sm_draw_create_round_path(cover, WO_DIM_RADIUS);
        if (hole == NULL) {
            continue;
        }
        CGContextBeginPath(ctx);
        CGContextAddRect(ctx, outer);
        CGContextAddPath(ctx, hole);
        CGContextEOClip(ctx);
        CGPathRelease(hole);
    }
    sm_draw_fill_round(ctx, wash, WO_DIM_RADIUS, sm_draw_rgb(0x080a0eu, alpha));
    CGContextRestoreGState(ctx);
}

/* The card's frosted body (oracle `look::glass`). */
- (void)drawGlass:(CGRect)rect context:(CGContextRef)ctx {
    static CGGradientRef fill = NULL;
    static CGGradientRef border = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGFloat comps[8] = {
            (CGFloat)0x1b / 255.0, (CGFloat)0x1e / 255.0, (CGFloat)0x21 / 255.0, 1.0,
            (CGFloat)0x15 / 255.0, (CGFloat)0x17 / 255.0, (CGFloat)0x1b / 255.0, 1.0,
        };
        CGFloat rim[8] = { 1.0, 1.0, 1.0, 0.30, 1.0, 1.0, 1.0, 0.11 };
        CGFloat locs[2] = { 0.0, 1.0 };
        fill = CGGradientCreateWithColorComponents(sm_draw_srgb(), comps, locs, 2);
        border = CGGradientCreateWithColorComponents(sm_draw_srgb(), rim, locs, 2);
    });
    CGFloat hair = hairline;
    CGPathRef body = sm_draw_create_round_path(rect, WO_CARD_RADIUS);
    if (body == NULL) {
        return;
    }
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, body);
    CGContextClip(ctx);
    if (fill != NULL) {
        CGContextDrawLinearGradient(ctx, fill, CGPointMake(0.0, CGRectGetMinY(rect)), CGPointMake(0.0, CGRectGetMaxY(rect)), 0);
    }
    CGContextRestoreGState(ctx);
    CGPathRelease(body);

    CGPathRef edge = sm_draw_create_round_path(CGRectInset(rect, hair / 2.0, hair / 2.0), WO_CARD_RADIUS - hair / 2.0);
    if (edge != NULL && border != NULL) {
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, edge);
        CGContextSetLineWidth(ctx, hair);
        CGContextReplacePathWithStrokedPath(ctx);
        CGContextClip(ctx);
        CGContextDrawLinearGradient(ctx, border, CGPointMake(0.0, CGRectGetMinY(rect)), CGPointMake(0.0, CGRectGetMaxY(rect)), 0);
        CGContextRestoreGState(ctx);
    }
    if (edge != NULL) {
        CGPathRelease(edge);
    }
    CGPathRef outline = sm_draw_create_round_path(CGRectInset(rect, -hair / 2.0, -hair / 2.0), WO_CARD_RADIUS + hair / 2.0);
    if (outline != NULL) {
        sm_draw_set_stroke(ctx, sm_draw_black(0.60));
        CGContextSetLineWidth(ctx, hair);
        CGContextAddPath(ctx, outline);
        CGContextStrokePath(ctx);
        CGPathRelease(outline);
    }
}

- (CGFloat)hotOf:(SmWoCard *)card control:(WoControl)control {
    if (control.kind == WO_CONTROL_NONE) {
        return 0.0;
    }
    SmWoBox *box = card->hot[wo_control_key(control)];
    return box != nil ? sm_draw_clamp01(box->spring.value) : 0.0;
}

- (void)drawHeader:(SmWoCard *)card context:(CGContextRef)ctx {
    CGFloat inner = card->plan->inner;
    NSString *name = card->name != nil ? card->name : @"";
    wo_draw_app_icon(ctx, card->model->bundle, name, CGRectMake(WO_PAD, WO_PAD, WO_ICON, WO_ICON), 1.0);
    CGFloat textX = WO_PAD + WO_ICON + WO_ICON_GAP;
    CGFloat textW = inner - WO_ICON - WO_ICON_GAP;
    NSFont *nameFont = wo_name_font();
    CGFloat nameW = fmin(ceil(sm_draw_text_width(name, nameFont)), textW);
    wo_draw_text_fit(ctx, name, nameFont, wo_text(), textX, WO_PAD + (WO_HEADER_H - 16.0) / 2.0, 16.0, textW);
    CGFloat room = textW - nameW - WO_NAME_GAP;
    CGFloat hintAlpha = card->hint.initialized ? sm_draw_clamp01(card->hint.value) : 0.0;
    if (room < WO_HINT_MIN || hintAlpha <= 0.002 || card->hintControl.kind == WO_CONTROL_NONE) {
        return;
    }
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    NSArray<NSString *> *apps = @[];
    NSString *says = sm_wo_status(card->model, display, card->hintControl, notes, &apps);
    if (says.length == 0) {
        return;
    }
    NSFont *hintFont = wo_hint_font();
    for (NSString *note in notes) {
        NSString *longer = [NSString stringWithFormat:@"%@ \u00b7 %@", says, note];
        if (sm_draw_text_width(longer, hintFont) <= room) {
            says = longer;
        }
    }
    CGFloat saysW = sm_draw_text_width(says, hintFont);
    NSUInteger fit = (NSUInteger)fmax((room - saysW) / (WO_HINT_ICON + WO_HINT_GAP), 0.0);
    if (fit > WO_HINT_APPS) {
        fit = WO_HINT_APPS;
    }
    if (fit > apps.count) {
        fit = apps.count;
    }
    CGFloat hx = textX + nameW + WO_NAME_GAP;
    CGFloat top = WO_PAD + (WO_HEADER_H - WO_HINT_H) / 2.0 + WO_HINT_DROP;
    SmDrawColor ink = wo_quiet();
    ink.a *= hintAlpha;
    wo_draw_text_fit(ctx, says, hintFont, ink, hx, top, WO_HINT_H, room);
    CGFloat ix = hx + ceil(fmin(saysW, room)) + WO_HINT_GAP;
    for (NSUInteger i = 0; i < fit; i++) {
        NSString *bundle = apps[i];
        wo_draw_app_icon(ctx, bundle, sm_icon_fallback_name(bundle),
                         CGRectMake(ix, top + (WO_HINT_H - WO_HINT_ICON) / 2.0, WO_HINT_ICON, WO_HINT_ICON), hintAlpha);
        ix += WO_HINT_ICON + WO_HINT_GAP;
    }
}

- (void)drawItem:(SmWoItem *)item card:(SmWoCard *)card context:(CGContextRef)ctx {
    CGRect r = item->rect;
    if (item->type == WO_ITEM_TRACK) {
        sm_draw_fill_round(ctx, r, WO_CONTROL_RADIUS, sm_draw_white(0.065));
        if (item->text != nil) {
            sm_draw_text(item->text, sm_wo_label_font(), wo_faint(), r.origin.x + WO_TRACK_PAD + WO_LABEL_PAD_L,
                         r.origin.y + WO_TRACK_PAD, WO_CHIP);
        }
        return;
    }
    CGFloat lit = [self hotOf:card control:item->control];
    BOOL pressed = item->control.kind != WO_CONTROL_NONE && wo_control_equal(card->pressed, item->control);
    CGFloat press = pressed && card->press.initialized ? sm_draw_clamp01(card->press.value) : 0.0;
    CGContextSaveGState(ctx);
    if (press > 0.0 && !reduced) {
        CGFloat s = 1.0 - (1.0 - WO_PRESS_SCALE) * press;
        CGContextTranslateCTM(ctx, CGRectGetMidX(r), CGRectGetMidY(r));
        CGContextScaleCTM(ctx, s, s);
        CGContextTranslateCTM(ctx, -CGRectGetMidX(r), -CGRectGetMidY(r));
    }
    CGFloat radius = item->type == WO_ITEM_CHIP ? WO_CHIP_RADIUS : WO_CONTROL_RADIUS;
    SmDrawColor ink;
    if (item->type == WO_ITEM_CHIP) {
        SmDrawColor fill;
        if (item->chipKind == WO_CHIP_CURRENT) {
            fill = wo_text();
            ink = wo_ink_on_bright();
            CGPathRef lift = sm_draw_create_round_path(r, radius);
            sm_draw_cast_shadow(ctx, lift, 0.5, 1.5, sm_draw_black(0.4), shadowScale);
            if (lift != NULL) {
                CGPathRelease(lift);
            }
        } else {
            SmDrawColor rest = item->chipKind == WO_CHIP_EMPTY ? wo_faint() : wo_quiet();
            fill = sm_draw_white(0.14 * lit);
            ink = sm_draw_mix(rest, wo_text(), lit);
        }
        sm_draw_fill_round(ctx, r, radius, fill);
    } else {
        SmDrawColor fill = item->on ? sm_draw_white(0.17 + 0.06 * lit) : sm_draw_white(0.10 * lit);
        SmDrawColor rim = item->on ? sm_draw_white(0.14 + 0.04 * lit) : sm_draw_white(0.0);
        ink = item->on ? wo_text() : sm_draw_mix(wo_quiet(), wo_text(), lit);
        sm_draw_fill_round(ctx, r, radius, fill);
        sm_draw_stroke_round_inside(ctx, r, radius, hairline, rim);
    }
    if (press > 0.0) {
        sm_draw_fill_round(ctx, r, radius, sm_draw_white(0.08 * press));
    }
    if (item->type == WO_ITEM_CHIP && item->chipKind != WO_CHIP_EMPTY) {
        NSFont *font = wo_chip_font(item->chipKind == WO_CHIP_CURRENT);
        CGFloat tw = sm_draw_text_width(item->text, font);
        sm_draw_text(item->text, font, ink, r.origin.x + (r.size.width - tw) / 2.0,
                     r.origin.y + (r.size.height - 16.0) / 2.0, 16.0);
    } else {
        wo_draw_glyph(ctx, item->control, r, ink);
    }
    CGContextRestoreGState(ctx);
}

- (void)drawBody:(SmWoCard *)card rect:(CGRect)rect context:(CGContextRef)ctx {
    [self drawGlass:rect context:ctx];
    CGPathRef clip = sm_draw_create_round_path(rect, WO_CARD_RADIUS);
    if (clip != NULL) {
        CGContextAddPath(ctx, clip);
        CGContextClip(ctx);
        CGPathRelease(clip);
    }
    CGContextTranslateCTM(ctx, rect.origin.x, rect.origin.y);
    [self drawHeader:card context:ctx];
    for (SmWoItem *item in card->plan->items) {
        [self drawItem:item card:card context:ctx];
    }
}

- (void)drawCard:(SmWoCard *)card context:(CGContextRef)ctx {
    CGFloat alpha = sm_draw_clamp01(card->opacity.value);
    if (alpha <= 0.002 || card->plan == nil) {
        return;
    }
    CGRect rect = wo_card_rect_value(card);
    if (!(rect.size.width > 0.0) || !(rect.size.height > 0.0)) {
        return;
    }
    CGFloat s = card->scale.value;
    BOOL useLayer = alpha < 1.0;
    CGContextSaveGState(ctx);
    if (useLayer) {
        CGContextSetAlpha(ctx, alpha);
        CGContextBeginTransparencyLayerWithRect(ctx, wo_card_shadow_bounds(rect), NULL);
    }
    CGContextTranslateCTM(ctx, CGRectGetMidX(rect), CGRectGetMidY(rect));
    CGContextScaleCTM(ctx, s, s);
    CGContextTranslateCTM(ctx, -CGRectGetMidX(rect), -CGRectGetMidY(rect));
    wo_draw_card_shadows(ctx, rect, hairline, shadowScale, card);
    [self drawBody:card rect:rect context:ctx];
    if (useLayer) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

- (void)drawInContext:(CGContextRef)ctx {
    for (SmWoCard *card in cards) {
        if (card->leaving) {
            [self drawDim:card context:ctx];
        }
    }
    for (SmWoCard *card in cards) {
        if (!card->leaving) {
            [self drawDim:card context:ctx];
        }
    }
    for (SmWoCard *card in cards) {
        if (card->leaving) {
            [self drawCard:card context:ctx];
        }
    }
    for (SmWoCard *card in cards) {
        if (!card->leaving) {
            [self drawCard:card context:ctx];
        }
    }
}

@end

@implementation SmWoContentLayer

/* Display can replace contents after the action-disabled sync transaction ends. */
- (id<CAAction>)actionForKey:(NSString *)event {
    (void)event;
    return nil;
}

- (void)drawInContext:(CGContextRef)ctx {
    SmWoScene *scene = self.scene;
    SmWoCard *card = self.card;
    if (scene == nil || card == nil) {
        return;
    }
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, self.bounds.size.height);
    CGContextScaleCTM(ctx, 1, -1);
    NSGraphicsContext *previous = NSGraphicsContext.currentContext;
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
    [scene drawBody:card rect:CGRectInset(self.bounds, scene->hairline, scene->hairline) context:ctx];
    NSGraphicsContext.currentContext = previous;
    CGContextRestoreGState(ctx);
}

@end

/* Subtract separately: overlapping covers must not restore a patch of dim, and a
 * cover that crosses the outside edge must never paint outside the wash. */
static CGPathRef wo_create_dim_path(CGRect wash, NSArray<NSValue *> *covers) {
    CGPathRef path = sm_draw_create_round_path((CGRect){ CGPointZero, wash.size }, WO_DIM_RADIUS);
    for (NSValue *value in covers) {
        CGRect cover = NSRectToCGRect(value.rectValue);
        if (path == NULL || !CGRectIntersectsRect(cover, wash)) {
            continue;
        }
        cover.origin.x -= wash.origin.x;
        cover.origin.y = CGRectGetMaxY(wash) - CGRectGetMaxY(cover);
        CGPathRef hole = sm_draw_create_round_path(cover, WO_DIM_RADIUS);
        if (hole != NULL) {
            CGPathRef cut = CGPathCreateCopyBySubtractingPath(path, hole, true);
            CGPathRelease(hole);
            CGPathRelease(path);
            path = cut;
        }
    }
    return path;
}

SM_WO_HIDDEN void sm_wo_sync_dim(SmWoCard *card, CGPoint origin, CGFloat scale) {
    CGRect wash = CGRectMake(card->dimX.value, card->dimY.value, card->dimW.value, card->dimH.value);
    BOOL holes = card->covers.count != 0;
    if (card->dimLayer == nil || holes != [card->dimLayer isKindOfClass:CAShapeLayer.class]) {
        NSColor *color = sm_draw_nscolor(sm_draw_rgb(0x080a0eu, 1));
        if (holes) {
            CAShapeLayer *shape = [CAShapeLayer layer];
            shape.fillRule = kCAFillRuleEvenOdd;
            shape.fillColor = color.CGColor;
            card->dimLayer = shape;
        } else {
            card->dimLayer = [CALayer layer];
            card->dimLayer.backgroundColor = color.CGColor;
        }
        card->dimLayer.actions = sm_overlay_no_actions();
        card->lastWash = CGRectNull;
    }
    CALayer *dim = card->dimLayer;
    dim.hidden = !(wash.size.width > 0.0) || !(wash.size.height > 0.0);
    if (dim.hidden) {
        return;
    }
    dim.frame = CGRectMake(wash.origin.x - origin.x, origin.y - CGRectGetMaxY(wash),
                           wash.size.width, wash.size.height);
    dim.contentsScale = scale;
    CGFloat alpha = WO_DIM_ALPHA * sm_draw_clamp01(card->opacity.value);
    dim.opacity = alpha > 0.002 ? alpha : 0;
    if (!CGRectEqualToRect(card->lastWash, wash) || card->lastCovers != card->covers) {
        if (holes) {
            CGPathRef path = wo_create_dim_path(wash, card->covers);
            ((CAShapeLayer *)dim).path = path;
            CGPathRelease(path);
        } else {
            dim.cornerRadius = fmin(WO_DIM_RADIUS, fmin(wash.size.width, wash.size.height) / 2);
        }
        card->lastWash = wash;
        card->lastCovers = card->covers;
    }
}

SM_WO_HIDDEN void sm_wo_sync_card(SmWoScene *scene, SmWoCard *card, CGPoint origin, uint32_t scale) {
    if (card->poseLayer == nil) {
        card->poseLayer = [CALayer layer];
        card->poseLayer.actions = sm_overlay_no_actions();
        card->shadowLayer = [CALayer layer];
        card->shadowLayer.actions = sm_overlay_no_actions();
        card->contentLayer = [SmWoContentLayer layer];
        card->contentLayer.scene = scene;
        card->contentLayer.card = card;
        card->poseLayer.sublayers = @[ card->shadowLayer, card->contentLayer ];
        card->contentDirty = YES;
    }
    CGRect rect = wo_card_rect_value(card);
    CALayer *pose = card->poseLayer;
    BOOL validRect = isfinite(rect.origin.x) && isfinite(rect.origin.y)
        && isfinite(rect.size.width) && isfinite(rect.size.height)
        && rect.size.width > 0.0 && rect.size.height > 0.0;
    pose.hidden = !validRect;
    if (!validRect) {
        return;
    }
    pose.position = CGPointMake(CGRectGetMidX(rect) - origin.x, origin.y - CGRectGetMidY(rect));
    CGFloat alpha = sm_draw_clamp01(card->opacity.value);
    pose.opacity = alpha > 0.002 ? alpha : 0;
    pose.transform = CATransform3DMakeScale(card->scale.value, card->scale.value, 1);
    if (!CGSizeEqualToSize(pose.bounds.size, rect.size) || card->contentLayer.contentsScale != scale) {
        pose.bounds = (CGRect){ CGPointZero, rect.size };
        SmDrawShadow *shadow = wo_card_shadow(card, rect.size, scale);
        CALayer *shade = card->shadowLayer;
        shade.hidden = (shadow == nil);
        if (shadow != nil) {
            shade.contentsScale = scale;
            shade.contents = (__bridge id)shadow.image;
            shade.contentsCenter = shadow.contentsCenter;
            CGRect frame = wo_card_shadow_bounds(pose.bounds);
            frame.origin.y = -WO_CARD_SHADOW_BOTTOM;
            shade.frame = frame;
        } else {
            shade.contents = nil;
        }
        card->contentLayer.frame = CGRectInset(pose.bounds, -scene->hairline, -scene->hairline);
        card->contentLayer.contentsScale = scale;
        card->contentDirty = YES;
    }
    if (card->contentDirty) {
        [card->contentLayer setNeedsDisplay];
        card->contentDirty = NO;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_wo_shadow_cache(
    uint32_t scale, uint32_t width_pt, uint32_t height_pt,
    uint32_t *out_info, uint64_t out_info_cap
) {
    if (scale == 0u || scale > 4u || width_pt == 0u || height_pt == 0u
        || (CGFloat)width_pt > WO_CARD_SHADOW_MAX_PT || (CGFloat)height_pt > WO_CARD_SHADOW_MAX_PT
        || out_info == NULL || out_info_cap < 4u) {
        return SM_ERR_INVALID;
    }
    size_t bw = ((size_t)width_pt + 2u * (size_t)WO_CARD_SHADOW_SIDE) * (size_t)scale;
    size_t bh = ((size_t)height_pt + (size_t)WO_CARD_SHADOW_TOP + (size_t)WO_CARD_SHADOW_BOTTOM)
        * (size_t)scale;
    uint8_t *direct_buf = (uint8_t *)calloc(bw * bh, 4u);
    uint8_t *cached_buf = (uint8_t *)calloc(bw * bh, 4u);
    if (direct_buf == NULL || cached_buf == NULL) {
        free(direct_buf);
        free(cached_buf);
        return SM_ERR_FAILED;
    }
    CGContextRef ca = sm_draw_create_shadow_bitmap(direct_buf, bw, bh, scale);
    CGContextRef cb = sm_draw_create_shadow_bitmap(cached_buf, bw, bh, scale);
    if (ca == NULL || cb == NULL) {
        if (ca != NULL) {
            CGContextRelease(ca);
        }
        if (cb != NULL) {
            CGContextRelease(cb);
        }
        free(direct_buf);
        free(cached_buf);
        return SM_ERR_FAILED;
    }
    uint32_t reused = 0u;
    @autoreleasepool {
        SmWoCard *card = [SmWoCard new];
        CGRect rect = CGRectMake(WO_CARD_SHADOW_SIDE, WO_CARD_SHADOW_TOP,
                                 (CGFloat)width_pt, (CGFloat)height_pt);
        CGFloat hairline = 1.0 / (CGFloat)scale;
        wo_draw_card_shadows(ca, rect, hairline, (CGFloat)scale, nil);
        wo_draw_card_shadows(cb, rect, hairline, (CGFloat)scale, card);
        CGImageRef first = card->shadow.image;
        /* Second draw at same size into a cleared context must reuse the cached CGImageRef. */
        CGContextClearRect(cb, CGRectMake(0.0, 0.0, (CGFloat)bw / (CGFloat)scale,
                                          (CGFloat)bh / (CGFloat)scale));
        wo_draw_card_shadows(cb, rect, hairline, (CGFloat)scale, card);
        reused = (first != NULL && card->shadow.image == first) ? 1u : 0u;
        if (width_pt >= WO_SHADOW_SPAN && height_pt >= WO_SHADOW_SPAN) {
            SmWoCard *other = [SmWoCard new];
            SmDrawShadow *otherShadow = wo_card_shadow(other, rect.size, scale);
            reused &= (otherShadow != nil && otherShadow.image == card->shadow.image) ? 1u : 0u;
        }
    }
    CGContextRelease(ca);
    CGContextRelease(cb);

    uint32_t max_diff = 0u;
    size_t total = bw * bh * 4u;
    for (size_t i = 0u; i < total; i++) {
        uint32_t d = direct_buf[i] >= cached_buf[i]
            ? (uint32_t)(direct_buf[i] - cached_buf[i])
            : (uint32_t)(cached_buf[i] - direct_buf[i]);
        if (d > max_diff) {
            max_diff = d;
        }
    }
    const uint32_t *px = (const uint32_t *)(const void *)cached_buf;
    uint32_t max_edge = 0u;
    for (size_t x = 0u; x < bw; x++) {
        uint32_t top = (px[x] >> 24) & 0xffu;
        uint32_t bot = (px[(bh - 1u) * bw + x] >> 24) & 0xffu;
        if (top > max_edge) {
            max_edge = top;
        }
        if (bot > max_edge) {
            max_edge = bot;
        }
    }
    for (size_t y = 0u; y < bh; y++) {
        uint32_t left = (px[y * bw] >> 24) & 0xffu;
        uint32_t right = (px[y * bw + (bw - 1u)] >> 24) & 0xffu;
        if (left > max_edge) {
            max_edge = left;
        }
        if (right > max_edge) {
            max_edge = right;
        }
    }
    free(direct_buf);
    free(cached_buf);

    uint32_t scale_bits = 0u;
    if (sm_draw_integer_scale(1.0, 1.0) == 1u) { scale_bits |= 1u << 0; }
    if (sm_draw_integer_scale(0.5, 1.0) == 2u) { scale_bits |= 1u << 1; }
    if (sm_draw_integer_scale(0.5, 2.0) == 2u) { scale_bits |= 1u << 2; }
    if (sm_draw_integer_scale(1.0, 0.5) == 0u) { scale_bits |= 1u << 3; }
    if (sm_draw_integer_scale(1.0 / 1.5, 1.5) == 0u) { scale_bits |= 1u << 4; }
    if (sm_draw_integer_scale(0.2, 5.0) == 0u) { scale_bits |= 1u << 5; }
    if (sm_draw_integer_scale(0.0, 1.0) == 0u) { scale_bits |= 1u << 6; }

    out_info[0] = max_diff;
    out_info[1] = max_edge;
    out_info[2] = reused;
    out_info[3] = scale_bits;
    return SM_OK;
}
