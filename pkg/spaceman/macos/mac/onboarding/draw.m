/* Onboarding Arrange board geometry, drawing primitives, and step/footer rendering. */
#include "onboarding/shared.h"

/* ------------------------------------------------------------------------- */
/* Arrange Dwindle & board geometry                                          */
/* ------------------------------------------------------------------------- */

typedef struct SmObCardGeom {
    uint8_t workspace;
    int8_t caption; /* -1 = none, 0 = Main, 1 = Secondary */
    NSRect head;
    NSRect mini;
    NSRect hit;
} SmObCardGeom;

static void sm_ob_dwindle_rects(NSRect mini, NSUInteger count, NSRect *out) {
    CGFloat rx = 0.0;
    CGFloat ry = 0.0;
    CGFloat rw = 1.0;
    CGFloat rh = 1.0;
    CGFloat innerW = fmax(mini.size.width - 2.0 * SM_OB_TILE_INSET, 1.0);
    CGFloat innerH = fmax(mini.size.height - 2.0 * SM_OB_TILE_INSET, 1.0);
    for (NSUInteger i = 0; i < count; i++) {
        CGFloat ux = rx;
        CGFloat uy = ry;
        CGFloat uw = rw;
        CGFloat uh = rh;
        if (i + 1 < count) {
            if (rw * SM_OB_ASPECT >= rh) {
                uw = rw / 2.0;
                rx += uw;
                rw = uw;
            } else {
                uh = rh / 2.0;
                ry += uh;
                rh = uh;
            }
        }
        CGFloat lx = mini.origin.x + SM_OB_TILE_INSET + ux * innerW + (ux > 0.001 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        CGFloat ex = ux + uw;
        CGFloat tx = mini.origin.x + SM_OB_TILE_INSET + ex * innerW - (ex < 0.999 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        CGFloat ly = mini.origin.y + SM_OB_TILE_INSET + uy * innerH + (uy > 0.001 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        CGFloat ey = uy + uh;
        CGFloat ty = mini.origin.y + SM_OB_TILE_INSET + ey * innerH - (ey < 0.999 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        out[i] = NSMakeRect(lx, ly, fmax(tx - lx, 2.0), fmax(ty - ly, 2.0));
    }
}

/* `fit` in [0, 1]: 1.0 keeps full oracle spacing and 1.6-aspect card height;
 * lower values gently tighten vertical gaps and card height when Arrange is crowded. */
static CGFloat sm_ob_board_layout(
    NSArray<SmOnboardingWorkspaceCard *> *cards, CGFloat origin_x, CGFloat origin_y,
    CGFloat fit, SmObCardGeom *out_cards, NSRect *out_strip,
    CGFloat *out_caption_h, CGFloat *out_strip_gap
) {
    CGFloat t = fmax(0.0, fmin(1.0, fit));
    NSUInteger raw = cards.count;
    NSUInteger count = raw > 0 ? raw : 1;
    BOOL dual = NO;
    for (SmOnboardingWorkspaceCard *c in cards) {
        if (c.screen == SM_ONBOARDING_SCREEN_SECONDARY) {
            dual = YES;
            break;
        }
    }
    NSUInteger perRow = count < SM_OB_PER_ROW ? count : SM_OB_PER_ROW;
    CGFloat cardW = floor(fmin((SM_OB_BOARD_W - SM_OB_CARD_GAP * (CGFloat)(perRow - 1)) / (CGFloat)perRow, SM_OB_CARD_MAX_W));
    CGFloat baseMiniH = round(cardW / SM_OB_ASPECT);
    CGFloat miniH = round(baseMiniH * (0.76 + 0.24 * t));
    CGFloat headGap = round(4.0 + (SM_OB_HEAD_GAP - 4.0) * t);
    CGFloat rowGap = round(10.0 + (SM_OB_ROW_GAP - 10.0) * t);
    CGFloat stripGap = round(10.0 + (SM_OB_STRIP_GAP - 10.0) * t);
    CGFloat captionH = dual ? round(16.0 + (SM_OB_CAPTION_H - 16.0) * t) : 0.0;
    CGFloat rowH = captionH + SM_OB_HEAD_H + headGap + miniH;
    BOOL namedMain = NO;
    BOOL namedSecond = NO;
    if (out_cards != NULL) {
        for (NSUInteger i = 0; i < raw; i++) {
            SmOnboardingWorkspaceCard *c = cards[i];
            NSUInteger line = i / perRow;
            NSUInteger col = i % perRow;
            NSUInteger rem = count - line * perRow;
            NSUInteger inLine = rem < perRow ? rem : perRow;
            CGFloat lineW = (CGFloat)inLine * cardW + (CGFloat)(inLine - 1) * SM_OB_CARD_GAP;
            CGFloat cx = origin_x + round((SM_OB_BOARD_W - lineW) / 2.0) + (CGFloat)col * (cardW + SM_OB_CARD_GAP);
            CGFloat cy = origin_y + (CGFloat)line * (rowH + rowGap) + captionH;
            int8_t cap = -1;
            if (dual) {
                if (c.screen == SM_ONBOARDING_SCREEN_MAIN && !namedMain) {
                    namedMain = YES;
                    cap = 0;
                } else if (c.screen == SM_ONBOARDING_SCREEN_SECONDARY && !namedSecond) {
                    namedSecond = YES;
                    cap = 1;
                }
            }
            out_cards[i].workspace = c.workspace;
            out_cards[i].caption = cap;
            out_cards[i].head = NSMakeRect(cx, cy, cardW, SM_OB_HEAD_H);
            out_cards[i].mini = NSMakeRect(cx, cy + SM_OB_HEAD_H + headGap, cardW, miniH);
            out_cards[i].hit = NSMakeRect(cx, cy, cardW, SM_OB_HEAD_H + headGap + miniH);
        }
    }
    NSUInteger lines = (count + perRow - 1) / perRow;
    CGFloat stripY = (CGFloat)lines * rowH + (CGFloat)(lines - 1) * rowGap + stripGap;
    if (out_strip != NULL) {
        *out_strip = NSMakeRect(origin_x, origin_y + stripY, SM_OB_BOARD_W, SM_OB_STRIP_H);
    }
    if (out_caption_h != NULL) {
        *out_caption_h = captionH;
    }
    if (out_strip_gap != NULL) {
        *out_strip_gap = stripGap;
    }
    return stripY + SM_OB_STRIP_H;
}

static CGFloat sm_ob_tile_icon_size(NSSize s) {
    CGFloat v = fmin(s.width, s.height) - 8.0;
    return fmax(SM_OB_ICON_MIN, fmin(SM_OB_ICON_MAX, v));
}

/* ------------------------------------------------------------------------- */
/* Small drawing helpers                                                     */
/* ------------------------------------------------------------------------- */

static void sm_ob_draw_wrapped_centered(
    NSString *text, NSFont *font, SmDrawColor color, CGFloat cx, CGFloat top_y, CGFloat max_w, CGFloat line_h
) {
    if (text.length == 0 || font == nil) {
        return;
    }
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    ps.minimumLineHeight = line_h;
    ps.maximumLineHeight = line_h;
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: sm_draw_nscolor(color),
        NSParagraphStyleAttributeName: ps,
    };
    NSRect box = NSMakeRect(cx - max_w / 2.0, top_y, max_w, line_h * 4.0);
    sm_draw_text_run(NULL, ^CGRect{ return box; }, ^(CGContextRef unused) {
        (void)unused;
        [text drawWithRect:box options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
                attributes:attrs context:nil];
    });
}

static NSDictionary *sm_ob_wrapped_left_attrs(NSFont *font, SmDrawColor color, CGFloat line_h) {
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentLeft;
    ps.minimumLineHeight = line_h;
    ps.maximumLineHeight = line_h;
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    return @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: sm_draw_nscolor(color),
        NSParagraphStyleAttributeName: ps,
    };
}

static CGFloat sm_ob_measure_wrapped(NSString *text, NSDictionary *attrs, CGFloat max_w, CGFloat min_h) {
    if (text.length == 0 || attrs == nil || !(max_w > 1.0)) {
        return 0.0;
    }
    NSRect bounds = [text boundingRectWithSize:NSMakeSize(max_w, CGFLOAT_MAX)
                                       options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                    attributes:attrs
                                       context:nil];
    return fmax(min_h, ceil(bounds.size.height));
}

static void sm_ob_draw_heading(NSString *heading, CGFloat cx, CGFloat top_y, SmSettingsPalette pal) {
    NSFontWeight weight = pal.is_light ? NSFontWeightSemibold : NSFontWeightMedium;
    NSFont *font = sm_settings_font(26.0, weight);
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSKernAttributeName: @(-0.35),
        NSForegroundColorAttributeName: sm_draw_nscolor(pal.label_primary),
    };
    NSSize sz = [heading sizeWithAttributes:attrs];
    CGFloat x = round(cx - sz.width / 2.0);
    sm_settings_text_tracked(heading, font, pal.label_primary, -0.35, x, top_y + 16.0);
}

static void sm_ob_draw_card(CGContextRef ctx, NSRect r, SmSettingsPalette pal, CGFloat scale) {
    sm_settings_shadow(ctx, r, SM_DS_R_CARD, 1.0, 3.0, pal.card_shadow, scale);
    sm_settings_fill_round(ctx, r, SM_DS_R_CARD, pal.group_bg);
    sm_settings_rim(ctx, r, SM_DS_R_CARD, pal.card_rim_top, pal.card_rim_bottom);
}

static CGFloat sm_ob_footer_button_w(NSString *label, BOOL forward) {
    NSFont *font = sm_settings_font(13.0, NSFontWeightMedium);
    CGFloat w = ceil(sm_draw_text_width(label, font)) + 28.0;
    if (forward) {
        w += 13.0;
    }
    return fmax(w, 72.0);
}

static void sm_ob_draw_footer_button(
    CGContextRef ctx, NSRect r, NSString *label, SmSettingsButtonTone tone, BOOL forward,
    BOOL enabled, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    CGContextSaveGState(ctx);
    if (!enabled) {
        CGContextSetAlpha(ctx, 0.42);
        CGContextBeginTransparencyLayer(ctx, NULL);
        fx = SmSettingsInteractIdle;
    }
    if (tone == SmSettingsButtonAccent) {
        sm_settings_shadow(ctx, r, 8.0, 1.0, 3.0, pal.control_shadow, scale);
        SmDrawColor top = pal.accent;
        SmDrawColor bot = pal.accent_deep;
        if (fx == SmSettingsInteractHover) {
            top = sm_draw_mix(top, sm_draw_white(1.0), 0.08);
            bot = sm_draw_mix(bot, sm_draw_white(1.0), 0.05);
        } else if (fx == SmSettingsInteractPress) {
            top = sm_draw_mix(top, sm_draw_black(1.0), 0.08);
            bot = sm_draw_mix(bot, sm_draw_black(1.0), 0.10);
        }
        sm_settings_gradient_round(ctx, r, 8.0, top, bot);
        sm_settings_rim(ctx, r, 8.0, sm_draw_white(0.28), sm_draw_black(0.16));
    } else if (tone == SmSettingsButtonQuiet) {
        if (fx != SmSettingsInteractIdle) {
            sm_settings_fill_round(ctx, r, 8.0, sm_settings_wash(pal, fx));
        }
    } else {
        sm_settings_draw_bezel(ctx, r, 8.0, fx, pal, scale);
    }

    SmDrawColor ink = tone == SmSettingsButtonAccent
        ? sm_draw_white(0.98)
        : (tone == SmSettingsButtonQuiet && fx == SmSettingsInteractIdle ? pal.label_secondary : pal.label_primary);
    NSFont *font = sm_settings_font(13.0, tone == SmSettingsButtonAccent ? NSFontWeightSemibold : NSFontWeightMedium);
    CGFloat tw = ceil(sm_draw_text_width(label, font));
    CGFloat total = tw + (forward ? 13.0 : 0.0);
    CGFloat tx = NSMidX(r) - total / 2.0;
    sm_settings_text_line(label, font, ink, tx, NSMidY(r), tw + 2.0, SmSettingsAlignLeft);
    if (forward) {
        sm_settings_symbol(ctx, @"chevron.right", NSMakeRect(tx + tw + 4.0, NSMidY(r) - 5.0, 9.0, 10.0),
            9.5, NSFontWeightSemibold, sm_settings_alpha(ink, 0.92));
    }
    if (!enabled) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

static void sm_ob_draw_spinner(CGContextRef ctx, NSPoint center, CGFloat radius, CGFloat phase, SmDrawColor color) {
    const int spokes = 8;
    CGContextSaveGState(ctx);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineWidth(ctx, 1.7);
    for (int i = 0; i < spokes; i++) {
        CGFloat angle = ((CGFloat)i / (CGFloat)spokes) * (CGFloat)(2.0 * M_PI);
        CGFloat rel = fmod((CGFloat)i / (CGFloat)spokes - phase + 10.0, 1.0);
        CGFloat alpha = 0.20 + 0.80 * (1.0 - rel);
        sm_draw_set_stroke(ctx, sm_settings_alpha(color, alpha));
        CGFloat r0 = radius * 0.48;
        CGFloat r1 = radius;
        CGContextMoveToPoint(ctx, center.x + cos(angle) * r0, center.y + sin(angle) * r0);
        CGContextAddLineToPoint(ctx, center.x + cos(angle) * r1, center.y + sin(angle) * r1);
        CGContextStrokePath(ctx);
    }
    CGContextRestoreGState(ctx);
}

static void sm_ob_draw_checkbox(
    CGContextRef ctx, NSRect box, BOOL checked, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    if (checked) {
        sm_settings_shadow(ctx, box, 4.0, 0.5, 1.5, pal.control_shadow, scale);
        SmDrawColor top = fx == SmSettingsInteractPress ? pal.accent_deep : pal.accent;
        sm_settings_gradient_round(ctx, box, 4.0, top, pal.accent_deep);
        sm_settings_rim(ctx, box, 4.0, sm_draw_white(0.28), sm_draw_black(0.16));
        CGContextSaveGState(ctx);
        sm_draw_set_stroke(ctx, sm_draw_white(0.98));
        CGContextSetLineWidth(ctx, 1.65);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextMoveToPoint(ctx, box.origin.x + 3.6, box.origin.y + 7.8);
        CGContextAddLineToPoint(ctx, box.origin.x + 6.3, box.origin.y + 10.5);
        CGContextAddLineToPoint(ctx, box.origin.x + 11.4, box.origin.y + 4.8);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    } else {
        sm_settings_fill_round(ctx, box, 4.0, pal.field_bg);
        if (fx != SmSettingsInteractIdle) {
            sm_settings_fill_round(ctx, box, 4.0, sm_settings_wash(pal, fx));
        }
        sm_settings_rim(ctx, box, 4.0, pal.bezel_rim_top, pal.bezel_rim_bottom);
    }
}

static CGFloat sm_ob_prompt_cap_w(NSString *legend) {
    NSFont *font = sm_settings_font(12.5, NSFontWeightMedium);
    return fmax(26.0, ceil(sm_draw_text_width(legend, font)) + 14.0);
}

static CGFloat sm_ob_draw_prompt_keycaps(
    CGContextRef ctx, NSArray<SmOnboardingKeycap *> *caps, CGFloat right_x, CGFloat cy,
    SmSettingsPalette pal, CGFloat scale
) {
    if (caps.count == 0) {
        return right_x;
    }
    const CGFloat capH = 26.0;
    const CGFloat gap = 4.0;
    const CGFloat pad = 4.0;
    CGFloat innerW = 0.0;
    for (NSUInteger i = 0; i < caps.count; i++) {
        innerW += sm_ob_prompt_cap_w(caps[i].legend);
        if (i > 0) {
            innerW += gap;
        }
    }
    NSRect tray = NSMakeRect(right_x - innerW - pad * 2.0, cy - (capH + pad * 2.0) / 2.0,
        innerW + pad * 2.0, capH + pad * 2.0);
    sm_settings_fill_round(ctx, tray, 9.0, pal.control_well);
    sm_settings_rim(ctx, tray, 9.0, pal.well_rim_top, pal.well_rim_bottom);

    CGFloat x = tray.origin.x + pad;
    NSFont *font = sm_settings_font(12.5, NSFontWeightMedium);
    for (SmOnboardingKeycap *cap in caps) {
        CGFloat w = sm_ob_prompt_cap_w(cap.legend);
        CGFloat sink = cap.down ? 1.5 : 0.0;
        NSRect r = NSMakeRect(x, cy - capH / 2.0 + sink, w, capH - sink * 0.5);
        if (!cap.down) {
            sm_settings_shadow(ctx, r, 6.0, 1.5, 2.0, pal.key_shadow, scale);
            sm_settings_fill_round(ctx, NSMakeRect(r.origin.x, r.origin.y + 1.5, r.size.width, r.size.height - 0.5),
                6.0, pal.key_skirt);
            sm_settings_gradient_round(ctx, r, 6.0, pal.key_top, pal.key_bottom);
            sm_settings_rim(ctx, r, 6.0, pal.key_highlight, pal.key_rim);
        } else {
            SmDrawColor fill = sm_draw_mix(pal.key_bottom, pal.accent, pal.is_light ? 0.16 : 0.24);
            sm_settings_fill_round(ctx, r, 6.0, fill);
            sm_settings_stroke_inside(ctx, r, 6.0, 1.0, sm_settings_alpha(pal.accent, 0.55));
        }
        SmDrawColor ink = cap.down ? (pal.is_light ? pal.accent_deep : sm_draw_white(0.98)) : pal.label_primary;
        sm_settings_text_ink_centered(ctx, cap.legend, font, ink, NSMakePoint(NSMidX(r), NSMidY(r)));
        x += w + gap;
    }
    return tray.origin.x;
}

static NSString *sm_ob_login_note(SmOnboardingModel *m, BOOL *out_danger) {
    *out_danger = NO;
    if (m.loginStatus == SM_LOGIN_REQUIRES_APPROVAL && [m hasF0:SM_ONBOARDING_F0_LAUNCH_AT_LOGIN]) {
        return @"Approve Spaceman in System Settings \u203a General \u203a Login Items.";
    }
    if (m.loginStatus == SM_SETTINGS_LOGIN_FAILED) {
        *out_danger = YES;
        return m.loginError.length > 0 ? m.loginError : @"macOS didn\u2019t accept the change.";
    }
    return nil;
}

@interface SmOnboardingRootView (Draw)
- (void)drawWelcome:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale;
- (void)drawSetup:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale;
- (void)drawArrange:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale;
- (void)drawTryIt:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale;
- (void)drawFooter:(CGContextRef)ctx scale:(CGFloat)scale;
@end

@implementation SmOnboardingRootView (Draw)

/* --- Drawing: shared blocks --------------------------------------------- */

- (CGFloat)conflictCardHeight:(NSArray<SmOnboardingConflict *> *)conflicts {
    return conflicts.count == 0 ? 0.0 : (CGFloat)conflicts.count * 44.0;
}

- (void)drawConflictCard:(CGContextRef)ctx rect:(NSRect)r conflicts:(NSArray<SmOnboardingConflict *> *)conflicts
                   scale:(CGFloat)scale {
    if (conflicts.count == 0) {
        return;
    }
    SmSettingsPalette pal = self.pal;
    sm_ob_draw_card(ctx, r, pal, scale);
    for (NSUInteger i = 0; i < conflicts.count; i++) {
        SmOnboardingConflict *c = conflicts[i];
        NSRect row = NSMakeRect(r.origin.x, r.origin.y + (CGFloat)i * 44.0, r.size.width, 44.0);
        if (i > 0) {
            sm_settings_hairline(ctx, row.origin.x + SM_DS_ROW_PX, row.origin.y, row.size.width - SM_DS_ROW_PX * 2.0, pal.row_sep);
        }
        NSString *btnLabel = [c actionLabel];
        CGFloat bw = sm_settings_button_w(@"", btnLabel);
        NSRect br = NSMakeRect(NSMaxX(row) - SM_DS_ROW_PX - bw, NSMidY(row) - SM_DS_BUTTON_H / 2.0, bw, SM_DS_BUTTON_H);
        NSString *key = [NSString stringWithFormat:@"conflict.%lu", (unsigned long)i];
        sm_settings_text_line([c label], sm_settings_font(13.0, NSFontWeightRegular), pal.label_primary,
            row.origin.x + SM_DS_ROW_PX, NSMidY(row), br.origin.x - row.origin.x - SM_DS_ROW_PX - 12.0,
            SmSettingsAlignLeft);
        sm_settings_draw_button(ctx, br, @"", btnLabel, SmSettingsButtonStandard, [self interact:key], pal, scale);
        [self addHit:br key:key action:^{
            sm_ob_emit_resolve(c);
        }];
    }
}

- (void)drawLoginCheckbox:(CGContextRef)ctx origin:(NSPoint)origin key:(NSString *)key scale:(CGFloat)scale
                 outWidth:(CGFloat *)out_w {
    SmSettingsPalette pal = self.pal;
    BOOL checked = [self.model hasF0:SM_ONBOARDING_F0_LAUNCH_AT_LOGIN];
    NSString *label = @"Launch at login";
    NSFont *font = sm_settings_font(13.0, NSFontWeightRegular);
    CGFloat lw = ceil(sm_draw_text_width(label, font));
    CGFloat totalW = 15.0 + 8.0 + lw;
    if (out_w != NULL) {
        *out_w = totalW;
    }
    NSRect hit = NSMakeRect(origin.x - 2.0, origin.y - 2.0, totalW + 4.0, 22.0);
    NSRect box = NSMakeRect(origin.x, origin.y + 1.5, 15.0, 15.0);
    sm_ob_draw_checkbox(ctx, box, checked, [self interact:key], pal, scale);
    sm_settings_text_line(label, font, pal.label_primary, origin.x + 23.0, origin.y + 9.0, lw + 2.0, SmSettingsAlignLeft);
    [self addHit:hit key:key action:^{
        sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_TOGGLE_LAUNCH_AT_LOGIN);
    }];
}

/* --- Drawing: 4 steps --------------------------------------------------- */

- (void)drawWelcome:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    /* Hero (132) + gap (28) + title (32) + gap (10) + 2-line lead (44) = 246 */
    CGFloat totalH = 246.0;
    CGFloat y = round(NSMidY(area) - totalH / 2.0);

    /* Concentric halo ring around 92x92 r22 split-tile mark badge. */
    NSRect halo = NSMakeRect(cx - 62.0, y + 4.0, 124.0, 124.0);
    SmDrawColor haloStroke = pal.is_light ? sm_draw_black(0.08) : sm_draw_white(0.09);
    sm_settings_stroke_inside(ctx, halo, 38.0, sm_settings_pixel(ctx), haloStroke);

    NSRect badge = NSMakeRect(cx - 46.0, y + 20.0, 92.0, 92.0);
    sm_settings_shadow(ctx, badge, 22.0, 2.0, 4.0, sm_draw_black(pal.is_light ? 0.16 : 0.45), scale);
    sm_settings_shadow(ctx, badge, 22.0, 12.0, 28.0, sm_draw_black(pal.is_light ? 0.18 : 0.55), scale);
    sm_settings_gradient_round(ctx, badge, 22.0, sm_draw_rgb(0x1E212B, 1.0), sm_draw_rgb(0x14161D, 1.0));
    sm_settings_rim(ctx, badge, 22.0,
        pal.is_light ? sm_draw_black(0.14) : sm_draw_white(0.14),
        pal.is_light ? sm_draw_black(0.10) : sm_draw_white(0.05));

    SmDrawColor tile = sm_draw_rgb(0xF3F5FC, 1.0);
    sm_settings_fill_round(ctx, NSMakeRect(badge.origin.x + 17.0, badge.origin.y + 24.0, 34.0, 44.0), 7.0, tile);
    sm_settings_fill_round(ctx, NSMakeRect(badge.origin.x + 53.0, badge.origin.y + 24.0, 22.0, 20.5), 5.5,
        sm_settings_alpha(tile, 0.88));
    sm_settings_fill_round(ctx, NSMakeRect(badge.origin.x + 53.0, badge.origin.y + 47.5, 22.0, 20.5), 5.5,
        sm_settings_alpha(tile, 0.66));

    CGFloat ty = y + 132.0 + 28.0;
    sm_ob_draw_heading(@"Spaces, tiled.", cx, ty, pal);
    sm_ob_draw_wrapped_centered(
        @"Your windows stay put until you start. Pausing or quitting puts every window back.",
        sm_settings_font(15.0, NSFontWeightRegular), pal.label_secondary, cx, ty + 42.0, 440.0, 22.0
    );
}

- (void)drawSetup:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    CGFloat colX = round(cx - SM_OB_COL_W / 2.0);

    BOOL ready = [m hasF0:SM_ONBOARDING_F0_READY] || m.accessibility == SM_ONBOARDING_PERM_GRANTED;
    BOOL waiting = !ready && m.accessibility == SM_ONBOARDING_PERM_WAITING;
    NSString *listName = m.permissionListName.length > 0 ? m.permissionListName : @"Accessibility";
    NSString *desc = @"Needed to move windows and run your shortcuts.";
    SmDrawColor descInk = pal.label_secondary;
    if (ready) {
        desc = @"Moves windows and runs your shortcuts.";
    } else if (waiting) {
        desc = m.permissionWaitingHint.length > 0
            ? m.permissionWaitingHint
            : [NSString stringWithFormat:@"Switch Spaceman on in System Settings \u203a %@.", listName];
        descInk = pal.warning;
    }

    NSString *waitLbl = @"Waiting\u2026";
    NSFont *waitFont = sm_settings_font(12.0, NSFontWeightMedium);
    CGFloat waitLblW = 0.0;
    CGFloat btnW = 0.0;
    CGFloat trailingW = 0.0;
    if (ready) {
        trailingW = 34.0;
    } else if (waiting) {
        waitLblW = ceil(sm_draw_text_width(waitLbl, waitFont));
        btnW = sm_settings_button_w(@"", @"Open");
        trailingW = btnW + waitLblW + 42.0;
    } else {
        btnW = sm_settings_button_w(@"", @"Allow");
        trailingW = btnW + 12.0;
    }

    CGFloat tx = colX + SM_DS_ROW_PX + 20.0 + 10.0;
    CGFloat tw = fmax(colX + SM_OB_COL_W - SM_DS_ROW_PX - trailingW - tx, 40.0);
    NSFont *titleFont = sm_settings_font(13.0, NSFontWeightMedium);
    NSFont *descFont = sm_settings_font(11.5, NSFontWeightRegular);
    BOOL wrapText = waiting
        || ceil(sm_draw_text_width(listName, titleFont)) > tw
        || ceil(sm_draw_text_width(desc, descFont)) > tw;
    const CGFloat titleLineH = SM_DS_TITLE_H;
    const CGFloat descLineH = 16.0;
    const CGFloat textGap = 3.0;
    NSDictionary *titleAttrs = nil;
    NSDictionary *descAttrs = nil;
    CGFloat titleH = SM_DS_TITLE_H;
    CGFloat descH = SM_DS_DETAIL_H;
    CGFloat permH = 60.0;
    if (wrapText) {
        titleAttrs = sm_ob_wrapped_left_attrs(titleFont, pal.label_primary, titleLineH);
        descAttrs = sm_ob_wrapped_left_attrs(descFont, descInk, descLineH);
        titleH = sm_ob_measure_wrapped(listName, titleAttrs, tw, titleLineH);
        descH = sm_ob_measure_wrapped(desc, descAttrs, tw, descLineH);
        CGFloat textH = titleH + (descH > 0.0 ? textGap + descH : 0.0);
        permH = fmax(60.0, ceil(textH + 26.0));
    }

    CGFloat confH = [self conflictCardHeight:m.conflicts];
    CGFloat totalH = 32.0 + 24.0 + permH + (confH > 0.0 ? 12.0 + confH : 0.0);
    CGFloat y = fmax(area.origin.y + 8.0, round(NSMidY(area) - totalH / 2.0));

    sm_ob_draw_heading(@"Give Spaceman window access", cx, y, pal);
    y += 32.0 + 24.0;

    NSRect card = NSMakeRect(colX, y, SM_OB_COL_W, permH);
    sm_ob_draw_card(ctx, card, pal, scale);

    NSRect iconBox = NSMakeRect(card.origin.x + SM_DS_ROW_PX, NSMidY(card) - 10.0, 20.0, 20.0);
    sm_settings_symbol(ctx, ready ? @"lock.open.fill" : @"lock.fill", iconBox, 14.0, NSFontWeightMedium,
        ready ? pal.status_ok : pal.label_secondary);

    if (ready) {
        NSRect check = NSMakeRect(NSMaxX(card) - SM_DS_ROW_PX - 22.0, NSMidY(card) - 11.0, 22.0, 22.0);
        sm_settings_fill_round(ctx, check, 11.0, sm_settings_alpha(pal.status_ok, 0.18));
        sm_settings_symbol(ctx, @"checkmark", NSInsetRect(check, 4.0, 4.0), 11.0, NSFontWeightBold, pal.status_ok);
    } else if (waiting) {
        NSRect br = NSMakeRect(NSMaxX(card) - SM_DS_ROW_PX - btnW, NSMidY(card) - SM_DS_BUTTON_H / 2.0, btnW, SM_DS_BUTTON_H);
        sm_settings_draw_button(ctx, br, @"", @"Open", SmSettingsButtonStandard, [self interact:@"setup.grant"], pal, scale);
        [self addHit:br key:@"setup.grant" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_GRANT_ACCESSIBILITY);
        }];
        CGFloat lx = br.origin.x - 10.0 - waitLblW;
        sm_settings_text_line(waitLbl, waitFont, pal.label_secondary, lx, NSMidY(card), waitLblW + 2.0, SmSettingsAlignRight);
        sm_ob_draw_spinner(ctx, NSMakePoint(lx - 12.0, NSMidY(card)), 6.5, self.spinnerPhase, pal.warning);
    } else {
        NSRect br = NSMakeRect(NSMaxX(card) - SM_DS_ROW_PX - btnW, NSMidY(card) - SM_DS_BUTTON_H / 2.0, btnW, SM_DS_BUTTON_H);
        sm_settings_draw_button(ctx, br, @"", @"Allow", SmSettingsButtonAccent, [self interact:@"setup.grant"], pal, scale);
        [self addHit:br key:@"setup.grant" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_GRANT_ACCESSIBILITY);
        }];
    }

    if (wrapText) {
        CGFloat textH = titleH + (descH > 0.0 ? textGap + descH : 0.0);
        CGFloat top = round(card.origin.y + (card.size.height - textH) / 2.0);
        NSStringDrawingOptions opts = NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading;
        if (titleH <= titleLineH + 0.5) {
            sm_settings_text(listName, titleFont, pal.label_primary, NSMakeRect(tx, top, tw, titleLineH), SmSettingsAlignLeft);
        } else {
            NSRect box = NSMakeRect(tx, top, tw, titleH + 2.0);
            sm_draw_text_run(ctx, ^CGRect{ return box; }, ^(CGContextRef unused) {
                (void)unused;
                [listName drawWithRect:box options:opts attributes:titleAttrs context:nil];
            });
        }
        if (descH > 0.0) {
            NSRect box = NSMakeRect(tx, top + titleH + textGap, tw, descH + 2.0);
            sm_draw_text_run(ctx, ^CGRect{ return box; }, ^(CGContextRef unused) {
                (void)unused;
                [desc drawWithRect:box options:opts attributes:descAttrs context:nil];
            });
        }
    } else {
        sm_settings_text_block(card, tx, tw, listName, NSFontWeightMedium, pal.label_primary, desc, descInk);
    }

    if (confH > 0.0) {
        y += permH + 12.0;
        [self drawConflictCard:ctx rect:NSMakeRect(colX, y, SM_OB_COL_W, confH) conflicts:m.conflicts scale:scale];
    }
}

- (void)drawArrange:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    CGFloat boardX = round(cx - SM_OB_BOARD_W / 2.0);

    BOOL hasNotice = m.undoNotice.length > 0;
    CGFloat confH = [self conflictCardHeight:m.conflicts];
    BOOL noteDanger = NO;
    NSString *loginNote = sm_ob_login_note(m, &noteDanger);
    CGFloat loginH = 18.0 + (loginNote != nil ? 18.0 : 0.0);

    const CGFloat padY = 8.0;
    CGFloat availH = fmax(area.size.height - padY * 2.0, 60.0);
    CGFloat fullBoardH = sm_ob_board_layout(m.workspaces, 0.0, 0.0, 1.0, NULL, NULL, NULL, NULL);
    CGFloat fullTotalH = 32.0 + 18.0 + fullBoardH
        + (hasNotice ? 14.0 + 16.0 : 0.0)
        + (confH > 0.0 ? 14.0 + confH : 0.0)
        + 16.0 + loginH;

    CGFloat fit = 1.0;
    if (fullTotalH > availH) {
        CGFloat tightBoardH = sm_ob_board_layout(m.workspaces, 0.0, 0.0, 0.0, NULL, NULL, NULL, NULL);
        CGFloat tightTotalH = 32.0 + 12.0 + tightBoardH
            + (hasNotice ? 10.0 + 16.0 : 0.0)
            + (confH > 0.0 ? 10.0 + confH : 0.0)
            + 10.0 + loginH;
        if (tightTotalH >= availH || fullTotalH <= tightTotalH) {
            fit = 0.0;
        } else {
            fit = (availH - tightTotalH) / (fullTotalH - tightTotalH);
        }
    }

    CGFloat headingGap = round(12.0 + 6.0 * fit);
    CGFloat sectionGap = round(10.0 + 4.0 * fit);
    CGFloat loginGap = round(10.0 + 6.0 * fit);
    CGFloat captionH = 0.0;
    CGFloat stripGap = SM_OB_STRIP_GAP;
    CGFloat boardH = sm_ob_board_layout(m.workspaces, 0.0, 0.0, fit, NULL, NULL, &captionH, &stripGap);
    CGFloat totalH = 32.0 + headingGap + boardH
        + (hasNotice ? sectionGap + 16.0 : 0.0)
        + (confH > 0.0 ? sectionGap + confH : 0.0)
        + loginGap + loginH;

    CGFloat contentH = totalH + padY * 2.0;
    CGFloat maxScroll = fmax(0.0, ceil(contentH - area.size.height));
    self.arrangeMaxScroll = maxScroll;
    self.arrangeViewport = area;
    self.arrangeScrollY = fmax(0.0, fmin(maxScroll, self.arrangeScrollY));
    CGFloat scrollY = round(self.arrangeScrollY);
    CGFloat y = maxScroll > 0.0
        ? (area.origin.y + padY - scrollY)
        : round(NSMidY(area) - totalH / 2.0);

    /* Clip strictly to the vertical content band above the footer (leave horizontal slack for step slide). */
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(area.origin.x - 32.0, area.origin.y, area.size.width + 64.0, area.size.height));
    self.activeHitClip = area;

    sm_ob_draw_heading(@"Your workspaces", cx, y, pal);
    y += 32.0 + headingGap;

    SmObCardGeom geoms[SM_ONBOARDING_MAX_WORKSPACES];
    memset(geoms, 0, sizeof(geoms));
    NSRect strip = NSZeroRect;
    (void)sm_ob_board_layout(m.workspaces, boardX, y, fit, geoms, &strip, &captionH, &stripGap);
    self.stripDropRect = NSMakeRect(strip.origin.x, strip.origin.y - stripGap / 2.0,
        strip.size.width, strip.size.height + stripGap / 2.0);
    NSUInteger cardCount = m.workspaces.count < SM_ONBOARDING_MAX_WORKSPACES ? m.workspaces.count : SM_ONBOARDING_MAX_WORKSPACES;
    for (NSUInteger i = 0; i < cardCount; i++) {
        [self.cardDropRects addObject:[NSValue valueWithRect:geoms[i].hit]];
        [self.cardDropWs addObject:@(geoms[i].workspace)];
    }
    if (self.tileDragging) {
        self.dropTarget = [self dropTargetAt:self.dragPoint];
    }

    for (NSUInteger i = 0; i < cardCount; i++) {
        SmOnboardingWorkspaceCard *card = m.workspaces[i];
        SmObCardGeom g = geoms[i];

        if (g.caption >= 0) {
            NSString *cap = g.caption == 0 ? @"Main display" : @"Second display";
            sm_settings_text_line(cap, sm_settings_font(11.0, NSFontWeightMedium), pal.label_tertiary,
                g.head.origin.x, g.head.origin.y - captionH / 2.0 - 1.0, g.head.size.width, SmSettingsAlignLeft);
        }

        /* Header: workspace label + live shortcut keycaps. */
        NSString *lbl = card.label.length > 0 ? card.label : [NSString stringWithFormat:@"%u", (unsigned)card.workspace];
        NSFont *numFont = sm_settings_tabular_font(13.0, NSFontWeightSemibold);
        CGFloat nw = ceil(sm_draw_text_width(lbl, numFont));
        sm_settings_text_line(lbl, numFont, pal.label_primary, g.head.origin.x, NSMidY(g.head), nw + 2.0, SmSettingsAlignLeft);
        if (card.keycaps.count > 0) {
            CGFloat kw = sm_settings_keycaps_w(card.keycaps, SmSettingsKeycapMini);
            CGFloat avail = g.head.size.width - nw - 6.0;
            if (kw <= avail + 1.0) {
                (void)sm_settings_draw_keycaps(ctx, card.keycaps, NSMaxX(g.head), NSMidY(g.head),
                    SmSettingsKeycapMini, pal, scale);
            } else {
                NSString *joined = [card.keycaps componentsJoinedByString:@""];
                sm_settings_text_line(joined, sm_settings_font(11.5, NSFontWeightRegular), pal.label_secondary,
                    g.head.origin.x + nw + 6.0, NSMidY(g.head), avail, SmSettingsAlignRight);
            }
        }

        /* 1.6-aspect mini screen. */
        BOOL aimed = self.tileDragging && self.dropTarget == (NSInteger)card.workspace;
        BOOL empty = card.tiles.count == 0;
        CGFloat cardAlpha = (empty && !aimed) ? 0.55 : 1.0;
        CGContextSaveGState(ctx);
        if (cardAlpha < 0.99) {
            CGContextSetAlpha(ctx, cardAlpha);
            CGContextBeginTransparencyLayer(ctx, NULL);
        }
        sm_ob_draw_card(ctx, g.mini, pal, scale);
        if (aimed) {
            sm_settings_fill_round(ctx, g.mini, SM_DS_R_CARD, sm_settings_alpha(pal.accent, 0.08));
            sm_settings_stroke_inside(ctx, g.mini, SM_DS_R_CARD, 1.5, pal.accent);
        }
        if (cardAlpha < 0.99) {
            CGContextEndTransparencyLayer(ctx);
        }
        CGContextRestoreGState(ctx);

        /* Dwindle tiles with real app icons. */
        NSUInteger tc = card.tiles.count;
        if (tc > 0 && tc <= SM_ONBOARDING_MAX_TILES) {
            NSRect rects[SM_ONBOARDING_MAX_TILES];
            sm_ob_dwindle_rects(g.mini, tc, rects);
            CGFloat tileR = fmax(SM_DS_R_CARD - SM_OB_TILE_INSET, 3.0);
            for (NSUInteger t = 0; t < tc; t++) {
                NSString *bundle = card.tiles[t];
                NSRect tr = rects[t];
                BOOL held = self.tileDragging && self.dragFromWs == card.workspace && self.dragIndex == (uint32_t)t;
                NSString *tkey = [NSString stringWithFormat:@"tile.%u.%lu", (unsigned)card.workspace, (unsigned long)t];
                SmSettingsInteract fx = [self interact:tkey];
                CGContextSaveGState(ctx);
                if (held) {
                    CGContextSetAlpha(ctx, 0.30);
                    CGContextBeginTransparencyLayer(ctx, NULL);
                }
                SmDrawColor fill = pal.is_light ? sm_draw_rgb(0xFFFFFF, 0.92) : sm_draw_white(0.065);
                sm_settings_fill_round(ctx, tr, tileR, fill);
                if (fx != SmSettingsInteractIdle) {
                    sm_settings_fill_round(ctx, tr, tileR, sm_settings_wash(pal, fx));
                }
                sm_settings_rim(ctx, tr, tileR, pal.bezel_rim_top, pal.bezel_rim_bottom);
                CGFloat isz = sm_ob_tile_icon_size(tr.size);
                NSRect ir = NSMakeRect(NSMidX(tr) - isz / 2.0, NSMidY(tr) - isz / 2.0, isz, isz);
                sm_settings_draw_bundle_icon(ctx, bundle, ir, pal, 1.0);
                if (held) {
                    CGContextEndTransparencyLayer(ctx);
                }
                CGContextRestoreGState(ctx);

                uint8_t ws = card.workspace;
                uint32_t idx = (uint32_t)t;
                SmObHit *hit = [self addHit:tr key:tkey action:^{
                    sm_ob_emit_cycle_tile(ws, idx);
                }];
                hit.isTile = YES;
                hit.tileWorkspace = ws;
                hit.tileIndex = idx;
                hit.tileBundle = bundle;
                hit.tileSize = tr.size;
                NSString *appName = sm_settings_app_name(bundle);
                hit.tooltip = [NSString stringWithFormat:@"%@ - click to move to next workspace, or drag", appName];
            }
        }
    }

    /* Floating strip. */
    BOOL nothing = [m hasF0:SM_ONBOARDING_F0_NOTHING_TO_ARRANGE];
    BOOL starter = nothing && !self.tileDragging;
    BOOL stripAimed = self.tileDragging && self.dropTarget == SM_OB_DROP_FLOAT;
    if (m.floating.count > 0 || self.tileDragging || starter) {
        if (stripAimed) {
            sm_settings_fill_round(ctx, strip, 8.0, sm_settings_alpha(pal.accent, 0.10));
            sm_settings_stroke_inside(ctx, strip, 8.0, 1.5, pal.accent);
        } else if (self.tileDragging) {
            sm_settings_round(ctx, strip, 8.0, pal.tonal, pal.card_rim_top);
        }
        NSFont *sf = sm_settings_font(12.5, NSFontWeightRegular);
        if (starter) {
            sm_settings_text(@"Nothing to arrange yet. New windows tile on the workspace you\u2019re on.",
                sf, pal.label_secondary, strip, SmSettingsAlignCenter);
        } else if (m.floating.count == 0) {
            sm_settings_text(@"Drop here to float", sf, stripAimed ? pal.accent_ink : pal.label_tertiary,
                strip, SmSettingsAlignCenter);
        } else {
            NSString *lead = @"Floating:";
            CGFloat leadW = ceil(sm_draw_text_width(lead, sf));
            NSMutableArray<NSString *> *names = [[NSMutableArray alloc] initWithCapacity:m.floating.count];
            NSMutableArray<NSNumber *> *widths = [[NSMutableArray alloc] initWithCapacity:m.floating.count];
            CGFloat totalW = leadW + 6.0;
            NSFont *cf = sm_settings_font(12.5, NSFontWeightMedium);
            for (NSUInteger i = 0; i < m.floating.count; i++) {
                NSString *name = sm_settings_app_name(m.floating[i]);
                CGFloat cw = ceil(sm_draw_text_width(name, cf)) + 14.0 + 18.0; /* icon + pad */
                [names addObject:name];
                [widths addObject:@(cw)];
                totalW += cw + (i > 0 ? 6.0 : 0.0);
            }
            CGFloat fx = fmax(strip.origin.x + 8.0, round(NSMidX(strip) - totalW / 2.0));
            sm_settings_text_line(lead, sf, pal.label_secondary, fx, NSMidY(strip), leadW + 2.0, SmSettingsAlignLeft);
            fx += leadW + 6.0;
            for (NSUInteger i = 0; i < m.floating.count; i++) {
                CGFloat cw = (CGFloat)widths[i].doubleValue;
                if (fx + cw > NSMaxX(strip) - 4.0) {
                    break;
                }
                NSString *bundle = m.floating[i];
                NSString *name = names[i];
                NSRect chip = NSMakeRect(fx, NSMidY(strip) - 12.0, cw, 24.0);
                NSString *ckey = [NSString stringWithFormat:@"float.%lu", (unsigned long)i];
                SmSettingsInteract cfx = [self interact:ckey];
                sm_settings_fill_round(ctx, chip, 6.0, cfx != SmSettingsInteractIdle ? sm_settings_wash(pal, cfx) : pal.tonal);
                sm_settings_rim(ctx, chip, 6.0, pal.card_rim_top, pal.card_rim_bottom);
                sm_settings_draw_bundle_icon(ctx, bundle, NSMakeRect(chip.origin.x + 5.0, NSMidY(chip) - 7.5, 15.0, 15.0), pal, 1.0);
                sm_settings_text_line(name, cf, pal.label_primary, chip.origin.x + 23.0, NSMidY(chip), cw - 28.0, SmSettingsAlignLeft);
                SmObHit *hit = [self addHit:chip key:ckey action:^{
                    sm_ob_emit_set_floating(bundle, NO);
                }];
                hit.tooltip = [NSString stringWithFormat:@"Tile %@ instead", name];
                fx += cw + 6.0;
            }
        }
    }

    y += boardH;
    if (hasNotice) {
        y += sectionGap;
        sm_settings_text_line(m.undoNotice, sm_settings_font(12.0, NSFontWeightRegular), pal.warning,
            boardX, y + 8.0, SM_OB_BOARD_W, SmSettingsAlignCenter);
        y += 16.0;
    }
    if (confH > 0.0) {
        y += sectionGap;
        [self drawConflictCard:ctx rect:NSMakeRect(round(cx - SM_OB_COL_W / 2.0), y, SM_OB_COL_W, confH)
                     conflicts:m.conflicts scale:scale];
        y += confH;
    }

    y += loginGap;
    CGFloat labelW = ceil(sm_draw_text_width(@"Launch at login", sm_settings_font(13.0, NSFontWeightRegular)));
    CGFloat cbW = 15.0 + 8.0 + labelW;
    [self drawLoginCheckbox:ctx origin:NSMakePoint(round(cx - cbW / 2.0), y) key:@"arrange.login" scale:scale outWidth:NULL];
    if (loginNote != nil) {
        sm_settings_text_line(loginNote, sm_settings_font(11.5, NSFontWeightRegular),
            noteDanger ? pal.danger : pal.warning, boardX, y + 27.0, SM_OB_BOARD_W, SmSettingsAlignCenter);
    }

    self.activeHitClip = NSZeroRect;
    CGContextRestoreGState(ctx);

    if (maxScroll > 0.5) {
        const CGFloat trackInset = 6.0;
        CGFloat trackH = fmax(area.size.height - trackInset * 2.0, 24.0);
        CGFloat thumbH = fmin(trackH, fmax(28.0, round(trackH * (area.size.height / contentH))));
        CGFloat frac = scrollY / maxScroll;
        CGFloat thumbY = area.origin.y + trackInset + round((trackH - thumbH) * frac);
        NSRect thumb = NSMakeRect(NSMaxX(area) - 9.0, thumbY, 4.0, thumbH);
        SmDrawColor thumbColor = pal.is_light ? sm_draw_black(0.22) : sm_draw_white(0.22);
        sm_settings_fill_round(ctx, thumb, 2.0, thumbColor);
    }

    /* Floating drag ghost icon. */
    if (self.tileDragging && self.dragBundle.length > 0) {
        CGFloat sz = sm_ob_tile_icon_size(self.dragTileSize);
        NSRect gr = NSMakeRect(self.dragPoint.x - sz / 2.0, self.dragPoint.y - sz / 2.0, sz, sz);
        sm_settings_glow(ctx, gr, sz * 0.22, 6.0, 14.0, sm_draw_black(0.45), scale);
        sm_settings_draw_bundle_icon(ctx, self.dragBundle, gr, pal, 0.96);
    }
}

- (void)drawTryIt:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    CGFloat stageX = round(cx - SM_OB_STAGE_W / 2.0);
    BOOL noteDanger = NO;
    NSString *loginNote = sm_ob_login_note(m, &noteDanger);
    /* Heading (32 + 18) + stage (290) + 12 + prompt (56) + 12 + options (28) + optional note */
    CGFloat totalH = 32.0 + 18.0 + SM_OB_STAGE_H + 12.0 + SM_OB_PROMPT_H + 12.0 + 28.0 + (loginNote != nil ? 18.0 : 0.0);
    CGFloat y = fmax(area.origin.y + 4.0, round(NSMidY(area) - totalH / 2.0));

    sm_ob_draw_heading(@"Try it", cx, y, pal);
    y += 32.0 + 18.0;

    /* 464x290 miniature desktop stage. */
    SmOnboardingStagePose pose = self.stagePose;
    sm_onboarding_draw_stage(ctx, NSMakePoint(stageX, y), &pose, pal, scale);
    y += SM_OB_STAGE_H + 12.0;

    /* 464x56 prompt card. */
    NSRect prompt = NSMakeRect(stageX, y, SM_OB_STAGE_W, SM_OB_PROMPT_H);
    sm_settings_shadow(ctx, prompt, 12.0, 1.0, 3.0, pal.card_shadow, scale);
    sm_settings_fill_round(ctx, prompt, 12.0, pal.group_bg);
    sm_settings_rim(ctx, prompt, 12.0, pal.card_rim_top, pal.card_rim_bottom);

    BOOL ready = m.promptKind == SM_ONBOARDING_PROMPT_READY;
    BOOL learned = m.promptKind == SM_ONBOARDING_PROMPT_LESSON_LEARNED;
    CGFloat rightEdge = NSMaxX(prompt) - SM_OB_PROMPT_INSET;
    CGFloat keysLeft;
    if (ready) {
        NSRect seal = NSMakeRect(rightEdge - SM_OB_SEAL, NSMidY(prompt) - SM_OB_SEAL / 2.0, SM_OB_SEAL, SM_OB_SEAL);
        sm_settings_glow(ctx, seal, SM_OB_SEAL / 2.0, 0.0, 8.0, sm_settings_alpha(pal.status_ok, 0.35), scale);
        sm_settings_fill_round(ctx, seal, SM_OB_SEAL / 2.0, pal.status_ok);
        CGContextSaveGState(ctx);
        sm_draw_set_stroke(ctx, pal.is_light ? sm_draw_white(0.98) : pal.window_bg);
        CGContextSetLineWidth(ctx, 2.2);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextMoveToPoint(ctx, seal.origin.x + 8.5, seal.origin.y + 14.5);
        CGContextAddLineToPoint(ctx, seal.origin.x + 12.5, seal.origin.y + 18.5);
        CGContextAddLineToPoint(ctx, seal.origin.x + 19.5, seal.origin.y + 10.0);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
        keysLeft = seal.origin.x;
    } else {
        keysLeft = sm_ob_draw_prompt_keycaps(ctx, m.promptKeycaps, rightEdge, NSMidY(prompt), pal, scale);
    }

    CGFloat lx = prompt.origin.x + SM_OB_PROMPT_INSET;
    CGFloat maxTitleW = fmax(keysLeft - lx - 12.0, 40.0);
    NSString *title = ready ? @"You\u2019re ready" : (m.promptTitle.length > 0 ? m.promptTitle : @"");
    NSFont *tf = sm_settings_font(13.5, NSFontWeightSemibold);
    CGFloat titleCy = prompt.origin.y + 21.5;
    CGFloat tw = fmin(ceil(sm_draw_text_width(title, tf)), maxTitleW - (learned ? 20.0 : 0.0));
    sm_settings_text_line(title, tf, pal.label_primary, lx, titleCy, tw + 2.0, SmSettingsAlignLeft);
    if (learned) {
        sm_settings_symbol(ctx, @"checkmark", NSMakeRect(lx + tw + 6.0, titleCy - 6.5, 13.0, 13.0),
            11.0, NSFontWeightBold, pal.status_ok);
    }

    /* Progress marks (12x4 r2, gap 3). */
    CGFloat my = prompt.origin.y + 37.5;
    for (uint8_t i = 0; i < m.lessonCount; i++) {
        NSRect mr = NSMakeRect(lx + (CGFloat)i * (SM_OB_MARK_W + 3.0), my, SM_OB_MARK_W, SM_OB_MARK_H);
        BOOL done = i < m.learnedCount || ready;
        BOOL asking = !ready && !learned && i == m.promptIndex;
        SmDrawColor fill = done
            ? pal.status_ok
            : (asking ? sm_settings_alpha(pal.label_primary, pal.is_light ? 0.36 : 0.44)
                      : sm_settings_alpha(pal.label_primary, pal.is_light ? 0.12 : 0.14));
        sm_settings_fill_round(ctx, mr, SM_OB_MARK_H / 2.0, fill);
    }

    /* Options row: Modifier segmented control + Launch at login checkbox. */
    y += SM_OB_PROMPT_H + 12.0;
    NSRect opts = NSMakeRect(stageX + SM_OB_PROMPT_INSET, y, SM_OB_STAGE_W - SM_OB_PROMPT_INSET * 2.0, 28.0);
    if ([m showModifierPicker]) {
        NSString *ml = @"Modifier";
        NSFont *mf = sm_settings_font(13.0, NSFontWeightRegular);
        CGFloat mlw = ceil(sm_draw_text_width(ml, mf));
        sm_settings_text_line(ml, mf, pal.label_secondary, opts.origin.x, NSMidY(opts), mlw + 2.0, SmSettingsAlignLeft);

        NSArray<NSString *> *syms = @[ @"\u2325", @"\u2303\u2325", @"\u2303\u2325\u2318" ];
        NSArray<NSString *> *vals = @[ @"alt", @"ctrl+alt", @"ctrl+alt+cmd" ];
        NSInteger selected = -1;
        for (NSUInteger i = 0; i < vals.count; i++) {
            if ([m.shortcutModifier isEqualToString:vals[i]]) {
                selected = (NSInteger)i;
                break;
            }
        }
        const CGFloat segW[3] = { 32.0, 44.0, 56.0 };
        CGFloat totalSegW = segW[0] + segW[1] + segW[2] + 4.0;
        NSRect well = NSMakeRect(opts.origin.x + mlw + 8.0, NSMidY(opts) - SM_DS_SEG_H / 2.0, totalSegW, SM_DS_SEG_H);
        sm_settings_fill_round(ctx, well, 7.0, pal.control_well);
        sm_settings_rim(ctx, well, 7.0, pal.well_rim_top, pal.well_rim_bottom);
        CGFloat sx = well.origin.x + 2.0;
        for (NSUInteger i = 0; i < 3; i++) {
            NSRect sr = NSMakeRect(sx, well.origin.y + 2.0, segW[i], SM_DS_SEG_H - 4.0);
            NSString *skey = [NSString stringWithFormat:@"mod.%lu", (unsigned long)i];
            BOOL isSel = (NSInteger)i == selected;
            SmSettingsInteract sfx = [self interact:skey];
            if (isSel) {
                sm_settings_shadow(ctx, sr, 5.0, 0.5, 1.5, pal.control_shadow, scale);
                sm_settings_gradient_round(ctx, sr, 5.0, pal.thumb_top, pal.thumb_bottom);
                sm_settings_rim(ctx, sr, 5.0, pal.bezel_rim_top, pal.bezel_rim_bottom);
            } else if (sfx != SmSettingsInteractIdle) {
                sm_settings_fill_round(ctx, sr, 5.0, sm_settings_wash(pal, sfx));
            }
            sm_settings_text(syms[i], sm_settings_font(12.0, NSFontWeightMedium),
                isSel ? pal.label_primary : pal.label_secondary, sr, SmSettingsAlignCenter);
            NSString *val = vals[i];
            [self addHit:sr key:skey action:^{
                sm_ob_emit_modifier(val);
            }];
            sx += segW[i];
        }
    }

    CGFloat labelW = ceil(sm_draw_text_width(@"Launch at login", sm_settings_font(13.0, NSFontWeightRegular)));
    CGFloat cbW = 15.0 + 8.0 + labelW;
    [self drawLoginCheckbox:ctx origin:NSMakePoint(NSMaxX(opts) - cbW, NSMidY(opts) - 9.0)
                        key:@"try.login" scale:scale outWidth:NULL];
    if (loginNote != nil) {
        sm_settings_text_line(loginNote, sm_settings_font(11.5, NSFontWeightRegular),
            noteDanger ? pal.danger : pal.warning, stageX, NSMaxY(opts) + 9.0, SM_OB_STAGE_W, SmSettingsAlignCenter);
    }
}

/* --- Drawing: chrome & footer ------------------------------------------- */

- (void)drawFooter:(CGContextRef)ctx scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    NSSize s = self.bounds.size;
    CGFloat w = m.step == SM_ONBOARDING_STEP_ARRANGE ? SM_OB_BOARD_W : SM_OB_COL_W;
    w = fmin(w, s.width - 48.0);
    NSRect bar = NSMakeRect(round((s.width - w) / 2.0), s.height - SM_OB_FOOTER_PB - SM_OB_FOOTER_H, w, SM_OB_FOOTER_H);
    CGFloat btnH = 30.0;
    CGFloat btnY = NSMidY(bar) - btnH / 2.0;

    /* Left: Undo & restore on Try it, else Back when allowed. */
    if (m.step == SM_ONBOARDING_STEP_TRY_IT) {
        NSString *lbl = @"Undo & restore";
        CGFloat bw = sm_ob_footer_button_w(lbl, NO);
        NSRect r = NSMakeRect(bar.origin.x, btnY, bw, btnH);
        sm_ob_draw_footer_button(ctx, r, lbl, SmSettingsButtonQuiet, NO, YES, [self interact:@"footer.undo"], pal, scale);
        [self addHit:r key:@"footer.undo" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_UNDO);
        }];
    } else if ([m hasF0:SM_ONBOARDING_F0_CAN_GO_BACK]) {
        NSString *lbl = @"Back";
        CGFloat bw = sm_ob_footer_button_w(lbl, NO);
        NSRect r = NSMakeRect(bar.origin.x, btnY, bw, btnH);
        sm_ob_draw_footer_button(ctx, r, lbl, SmSettingsButtonStandard, NO, YES, [self interact:@"footer.back"], pal, scale);
        [self addHit:r key:@"footer.back" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_BACK);
        }];
    }

    /* Center: step dots (current 16x6 pill, others 6x6). */
    if (m.stepCount >= 2u) {
        CGFloat dotsW = 16.0 + (CGFloat)(m.stepCount - 1u) * 6.0 + (CGFloat)(m.stepCount - 1u) * 6.0;
        CGFloat dx = round(NSMidX(bar) - dotsW / 2.0);
        for (uint8_t i = 0; i < m.stepCount; i++) {
            BOOL cur = i == m.stepIndex;
            CGFloat dw = cur ? 16.0 : 6.0;
            NSRect dr = NSMakeRect(dx, NSMidY(bar) - 3.0, dw, 6.0);
            SmDrawColor fill = cur
                ? pal.label_primary
                : sm_settings_alpha(pal.label_primary, pal.is_light ? 0.18 : 0.22);
            sm_settings_fill_round(ctx, dr, 3.0, fill);
            dx += dw + 6.0;
        }
    }

    /* Right: optional Skip + primary accent button. */
    NSString *primary = @"Continue";
    BOOL forward = NO;
    switch (m.step) {
        case SM_ONBOARDING_STEP_WELCOME:
            primary = @"Get started";
            forward = YES;
            break;
        case SM_ONBOARDING_STEP_SETUP:
            primary = @"Continue";
            forward = YES;
            break;
        case SM_ONBOARDING_STEP_ARRANGE:
            if ([m hasF0:SM_ONBOARDING_F0_TILING]) {
                primary = @"Arrange";
            } else if ([m hasF0:SM_ONBOARDING_F0_NOTHING_TO_ARRANGE]) {
                primary = @"Start tiling";
            } else {
                primary = @"Arrange & start";
            }
            break;
        case SM_ONBOARDING_STEP_TRY_IT:
        default:
            primary = @"Done";
            break;
    }
    BOOL enabled = m.step != SM_ONBOARDING_STEP_SETUP || [m hasF0:SM_ONBOARDING_F0_READY]
        || m.accessibility == SM_ONBOARDING_PERM_GRANTED;
    CGFloat pw = sm_ob_footer_button_w(primary, forward);
    NSRect pr = NSMakeRect(NSMaxX(bar) - pw, btnY, pw, btnH);
    sm_ob_draw_footer_button(ctx, pr, primary, SmSettingsButtonAccent, forward, enabled,
        [self interact:@"footer.primary"], pal, scale);
    if (enabled) {
        [self addHit:pr key:@"footer.primary" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_CONTINUE);
        }];
    }

    if (m.step == SM_ONBOARDING_STEP_ARRANGE) {
        CGFloat sw = sm_ob_footer_button_w(@"Skip", NO);
        NSRect sr = NSMakeRect(pr.origin.x - 8.0 - sw, btnY, sw, btnH);
        sm_ob_draw_footer_button(ctx, sr, @"Skip", SmSettingsButtonStandard, NO, YES,
            [self interact:@"footer.skip"], pal, scale);
        SmObHit *hit = [self addHit:sr key:@"footer.skip" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_SKIP);
        }];
        BOOL firstRun = ![m hasF0:SM_ONBOARDING_F0_TILING] && ![m hasF0:SM_ONBOARDING_F0_MANUAL];
        hit.tooltip = firstRun
            ? @"Start tiling without moving windows across workspaces"
            : @"Leave every window where it is";
    }
}

@end

SM_OB_HIDDEN void sm_ob_draw_step(SmOnboardingRootView *view, CGContextRef ctx, NSRect area, CGFloat scale) {
    switch (view.model.step) {
        case SM_ONBOARDING_STEP_WELCOME:
            [view drawWelcome:ctx area:area scale:scale];
            break;
        case SM_ONBOARDING_STEP_SETUP:
            [view drawSetup:ctx area:area scale:scale];
            break;
        case SM_ONBOARDING_STEP_ARRANGE:
            [view drawArrange:ctx area:area scale:scale];
            break;
        case SM_ONBOARDING_STEP_TRY_IT:
        default:
            [view drawTryIt:ctx area:area scale:scale];
            break;
    }
}

SM_OB_HIDDEN void sm_ob_draw_footer(SmOnboardingRootView *view, CGContextRef ctx, CGFloat scale) {
    [view drawFooter:ctx scale:scale];
}
