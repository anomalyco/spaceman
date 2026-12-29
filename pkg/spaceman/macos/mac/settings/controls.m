/* Controls for the Settings window: the critically damped spring, capsule switch,
 * segmented control with a sliding thumb, push and pop-up buttons, slider, sculpted
 * keycaps, cards and modal chrome, plus the `SmSettingsPaneView` engine (draw nodes, hit
 * targets, keyed springs, hover / press / drag, menus, and the shortcut recorder).
 *
 * The pane view never creates subviews: each layout pass rebuilds immutable draw
 * nodes and hit targets from the current `SmSettingsModel`, while springs persist by
 * stable string key so motion stays continuous across live snapshot updates. The
 * 120 Hz timer stops itself as soon as everything settles (zero idle wakeups).
 */
#include "settings/shared.h"

#import <QuartzCore/QuartzCore.h>
#include <math.h>

/* ------------------------------------------------------------------------- */
/* Spring                                                                    */
/* ------------------------------------------------------------------------- */

typedef struct SmSettingsSpring {
    double x;
    double v;
    double target;
    double omega;
} SmSettingsSpring;

/* Exact closed-form critically damped step; returns true while still moving (snaps once settled). */
static bool sm_settings_spring_step(SmSettingsSpring *s, double dt) {
    if (s == NULL) {
        return false;
    }
    if (!isfinite(s->target)) {
        s->target = isfinite(s->x) ? s->x : 0.0;
    }
    if (!isfinite(dt) || dt < 0.0) {
        dt = 0.0;
    } else if (dt > 0.05) {
        dt = 0.05;
    }
    double omega = s->omega > 0.0 ? s->omega : SM_DS_OMEGA_SWITCH;
    double c1 = s->x - s->target;
    double c2 = s->v + omega * c1;
    double e = exp(-omega * dt);
    s->x = s->target + (c1 + c2 * dt) * e;
    s->v = (c2 - omega * (c1 + c2 * dt)) * e;
    if (!isfinite(s->x) || !isfinite(s->v)
        || (fabs(s->x - s->target) < 0.002 && fabs(s->v) < 0.05)) {
        s->x = s->target;
        s->v = 0.0;
        return false;
    }
    return true;
}

static CGFloat sm_clamp(CGFloat v, CGFloat lo, CGFloat hi) {
    if (!(v > lo)) {
        return lo;
    }
    return v > hi ? hi : v;
}

/* ------------------------------------------------------------------------- */
/* Measurement                                                               */
/* ------------------------------------------------------------------------- */

static NSFont *sm_control_font(void) {
    return sm_settings_font(12.0, NSFontWeightMedium);
}

static NSFont *sm_segment_font(SmSettingsSegmentStyle style) {
    return sm_settings_font(style == SmSettingsSegmentQuiet ? 11.5 : 12.0, NSFontWeightMedium);
}

typedef struct SmSegmentLayout {
    NSUInteger count;
    CGFloat w[SM_DS_SEG_MAX];
    CGFloat total;
} SmSegmentLayout;

/* Equal widths keep short controls calm; long ones fall back to content widths. */
static SmSegmentLayout sm_segment_layout(NSArray<NSString *> *labels, SmSettingsSegmentStyle style) {
    SmSegmentLayout s;
    memset(&s, 0, sizeof(s));
    s.count = labels.count > SM_DS_SEG_MAX ? SM_DS_SEG_MAX : labels.count;
    NSFont *font = sm_segment_font(style);
    CGFloat pad = style == SmSettingsSegmentQuiet ? 9.0 : SM_DS_BUTTON_PAD;
    CGFloat widest = 0.0;
    for (NSUInteger i = 0; i < s.count; i++) {
        s.w[i] = ceil(sm_draw_text_width(labels[i], font)) + pad * 2.0;
        widest = fmax(widest, s.w[i]);
        s.total += s.w[i];
    }
    if (widest * (CGFloat)s.count <= SM_DS_SEG_EQUAL_MAX) {
        for (NSUInteger i = 0; i < s.count; i++) {
            s.w[i] = widest;
        }
        s.total = widest * (CGFloat)s.count;
    }
    return s;
}

CGFloat sm_settings_segmented_w(NSArray<NSString *> *labels, SmSettingsSegmentStyle style) {
    return sm_segment_layout(labels, style).total;
}

#define SM_BUTTON_SYMBOL_W 15.0

CGFloat sm_settings_button_w(NSString *symbol, NSString *label) {
    if (label.length == 0) {
        return SM_DS_BUTTON_H;
    }
    CGFloat sym = symbol.length > 0 ? SM_BUTTON_SYMBOL_W : 0.0;
    return ceil(sym + sm_draw_text_width(label, sm_control_font()) + SM_DS_BUTTON_PAD * 2.0);
}

typedef struct SmKeycapMetrics {
    CGFloat h;
    CGFloat pad_x;
    CGFloat font;
    CGFloat word_font;
    CGFloat radius;
    CGFloat gap;
} SmKeycapMetrics;

static SmKeycapMetrics sm_keycap_metrics(SmSettingsKeycapSize size) {
    if (size == SmSettingsKeycapMini) {
        const SmKeycapMetrics mini = { 18.0, 5.0, 10.5, 9.5, 5.0, 3.0 };
        return mini;
    }
    const SmKeycapMetrics row = { 22.0, 7.0, 12.0, 11.0, 6.0, 4.0 };
    return row;
}

static BOOL sm_keycap_is_single(NSString *glyph) {
    if (glyph.length == 0) {
        return YES;
    }
    NSRange first = [glyph rangeOfComposedCharacterSequenceAtIndex:0];
    return NSMaxRange(first) >= glyph.length;
}

static CGFloat sm_settings_keycap_w(NSString *glyph, SmSettingsKeycapSize size) {
    SmKeycapMetrics m = sm_keycap_metrics(size);
    if (sm_keycap_is_single(glyph)) {
        return m.h;
    }
    CGFloat w = sm_draw_text_width(glyph, sm_settings_font(m.word_font, NSFontWeightMedium));
    return fmax(m.h, ceil(w + m.pad_x * 2.0));
}

CGFloat sm_settings_keycaps_w(NSArray<NSString *> *glyphs, SmSettingsKeycapSize size) {
    SmKeycapMetrics m = sm_keycap_metrics(size);
    CGFloat w = 0.0;
    for (NSString *g in glyphs) {
        w += sm_settings_keycap_w(g, size);
    }
    if (glyphs.count > 1) {
        w += m.gap * (CGFloat)(glyphs.count - 1);
    }
    return w;
}

/* ------------------------------------------------------------------------- */
/* Controls                                                                  */
/* ------------------------------------------------------------------------- */

static void sm_settings_draw_card(CGContextRef ctx, NSRect r, CGFloat radius, SmSettingsPalette pal, CGFloat scale) {
    sm_settings_shadow(ctx, r, radius, 1.0, 3.0, pal.card_shadow, scale);
    sm_settings_fill_round(ctx, r, radius, pal.group_bg);
    sm_settings_rim(ctx, r, radius, pal.card_rim_top, pal.card_rim_bottom);
}

void sm_settings_draw_bezel(
    CGContextRef ctx, NSRect r, CGFloat radius, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    sm_settings_shadow(ctx, r, radius, 0.5, 1.5, pal.control_shadow, scale);
    sm_settings_gradient_round(ctx, r, radius, pal.button_top, pal.button_bottom);
    sm_settings_fill_round(ctx, r, radius, sm_settings_wash(pal, fx));
    sm_settings_rim(ctx, r, radius, pal.bezel_rim_top, pal.bezel_rim_bottom);
}

static void sm_settings_draw_switch(
    CGContextRef ctx, NSRect r, CGFloat t, CGFloat vel, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    CGFloat k = sm_clamp(t, 0.0, 1.0);
    CGFloat radius = r.size.height / 2.0;
    sm_settings_gradient_round(ctx, r, radius, sm_draw_mix(pal.switch_off, pal.accent, k),
        sm_draw_mix(pal.switch_off, pal.accent_deep, k));
    sm_settings_fill_round(ctx, r, radius, sm_settings_wash(pal, fx));
    sm_settings_rim(ctx, r, radius, sm_draw_black(pal.is_light ? 0.08 : 0.16), sm_draw_white(pal.is_light ? 0.0 : 0.08));
    CGFloat kh = r.size.height - 4.0;
    CGFloat kw = SM_DS_KNOB_W + fmin(fabs(vel) * 0.4, 2.5) + (fx == SmSettingsInteractPress ? 2.0 : 0.0);
    CGFloat kx = r.origin.x + 2.0 + k * (r.size.width - 4.0 - kw);
    NSRect knob = NSMakeRect(kx, r.origin.y + 2.0, kw, kh);
    /* Ambient lift, then a tight contact shadow. */
    sm_settings_shadow(ctx, knob, kh / 2.0, 1.5, 4.0, sm_draw_black(pal.is_light ? 0.12 : 0.22), scale);
    sm_settings_shadow(ctx, knob, kh / 2.0, 0.5, 1.0, sm_draw_black(pal.is_light ? 0.14 : 0.24), scale);
    sm_settings_gradient_round(ctx, knob, kh / 2.0, pal.knob, pal.knob_shade);
}

/* `lift` raises a quiet control to full chrome (always 1 for the regular style). */
static void sm_settings_draw_segmented(
    CGContextRef ctx, NSRect r, NSArray<NSString *> *labels, SmSettingsSegmentStyle style, CGFloat thumb, BOOL has_thumb,
    NSInteger hover, CGFloat lift, SmSettingsPalette pal, CGFloat scale
) {
    SmSegmentLayout s = sm_segment_layout(labels, style);
    if (s.count == 0) {
        return;
    }
    CGFloat radius = SM_DS_R_CONTROL;
    sm_settings_fill_round(ctx, r, radius, sm_settings_alpha(pal.control_well, 0.45 + 0.55 * lift));
    sm_settings_rim(ctx, r, radius, sm_settings_alpha(pal.well_rim_top, lift), sm_settings_alpha(pal.well_rim_bottom, lift));
    CGFloat xs[SM_DS_SEG_MAX];
    CGFloat x = r.origin.x;
    for (NSUInteger i = 0; i < s.count; i++) {
        xs[i] = x;
        x += s.w[i];
    }
    CGFloat t = sm_clamp(thumb, 0.0, (CGFloat)(s.count - 1));
    for (NSUInteger i = 1; i < s.count; i++) {
        /* Dividers only separate segments the thumb touches on neither side. */
        CGFloat away = has_thumb ? fmin(fabs(t - (CGFloat)(i - 1)), fabs(t - (CGFloat)i)) : 1.0;
        CGFloat h = floor(r.size.height * 0.5);
        sm_settings_vline(ctx, xs[i], NSMidY(r) - h / 2.0, h, sm_settings_alpha(pal.row_sep, 1.4 * sm_clamp(away, 0.0, 1.0)));
    }
    if (has_thumb) {
        NSUInteger i0 = (NSUInteger)floor(t);
        NSUInteger i1 = i0 + 1 < s.count ? i0 + 1 : i0;
        CGFloat f = t - (CGFloat)i0;
        CGFloat tx = xs[i0] + (xs[i1] - xs[i0]) * f;
        CGFloat tw = s.w[i0] + (s.w[i1] - s.w[i0]) * f;
        NSRect face = NSMakeRect(tx + 2.0, r.origin.y + 2.0, tw - 4.0, r.size.height - 4.0);
        CGFloat fr = radius - 2.0;
        if (lift > 0.001) {
            sm_settings_glow(ctx, face, fr, 1.0, 2.5, sm_settings_alpha(pal.control_shadow, lift), scale);
        }
        /* Keep the resting fill at full alpha under the opaque thumb so mid-hover never dips. */
        if (lift < 0.999) {
            sm_settings_fill_round(ctx, face, fr, pal.is_light ? pal.thumb_top : pal.wash_selected);
        }
        if (lift > 0.001) {
            sm_settings_gradient_round(ctx, face, fr, sm_settings_alpha(pal.thumb_top, lift), sm_settings_alpha(pal.thumb_bottom, lift));
        }
        sm_settings_rim(ctx, face, fr, sm_settings_alpha(pal.bezel_rim_top, 0.35 + 0.65 * lift),
            sm_settings_alpha(pal.bezel_rim_bottom, 0.35 + 0.65 * lift));
    }
    NSFont *font = sm_segment_font(style);
    SmDrawColor rest = sm_draw_mix(pal.label_tertiary, pal.label_secondary, lift);
    SmDrawColor chosen = sm_draw_mix(pal.label_secondary, pal.label_primary, 0.45 + 0.55 * lift);
    for (NSUInteger i = 0; i < s.count; i++) {
        CGFloat lit = has_thumb ? sm_clamp(1.0 - fabs(t - (CGFloat)i), 0.0, 1.0) : 0.0;
        CGFloat hot = (hover >= 0 && (NSUInteger)hover == i) ? 0.6 : 0.0;
        sm_settings_text(labels[i], font, sm_draw_mix(rest, chosen, fmax(lit, hot)),
            NSMakeRect(xs[i], r.origin.y, s.w[i], r.size.height), SmSettingsAlignCenter);
    }
}

void sm_settings_draw_button(
    CGContextRef ctx, NSRect r, NSString *symbol, NSString *label, SmSettingsButtonTone tone,
    SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    CGFloat radius = SM_DS_R_CONTROL;
    BOOL hot = fx != SmSettingsInteractIdle;
    SmDrawColor ink = pal.label_primary;
    if (tone == SmSettingsButtonAccent) {
        sm_settings_shadow(ctx, r, radius, 0.5, 1.5, pal.control_shadow, scale);
        sm_settings_gradient_round(ctx, r, radius, pal.accent, pal.accent_deep);
        sm_settings_fill_round(ctx, r, radius,
            fx == SmSettingsInteractPress ? sm_draw_black(0.14) : sm_draw_white(hot ? 0.10 : 0.0));
        sm_settings_rim(ctx, r, radius, sm_draw_white(0.32), sm_draw_white(0.06));
        ink = sm_draw_white(1.0);
    } else if (tone == SmSettingsButtonQuiet) {
        sm_settings_fill_round(ctx, r, radius, sm_settings_wash(pal, fx));
        ink = hot ? pal.label_primary : pal.label_secondary;
    } else {
        sm_settings_draw_bezel(ctx, r, radius, fx, pal, scale);
        if (tone == SmSettingsButtonDanger && hot) {
            sm_settings_round(ctx, r, radius, pal.danger_surface, pal.danger_border);
            ink = pal.danger;
        }
    }
    if (label.length == 0) {
        sm_settings_symbol(ctx, symbol, NSInsetRect(r, 5.0, 5.0), 10.5, NSFontWeightSemibold, ink);
        return;
    }
    NSFont *font = sm_control_font();
    if (symbol.length == 0) {
        sm_settings_text(label, font, ink, NSInsetRect(r, 4.0, 0.0), SmSettingsAlignCenter);
        return;
    }
    CGFloat contentW = SM_BUTTON_SYMBOL_W + sm_draw_text_width(label, font);
    CGFloat x0 = r.origin.x + fmax((r.size.width - contentW) / 2.0, 6.0);
    sm_settings_symbol(ctx, symbol, NSMakeRect(x0, NSMidY(r) - 5.5, 11.0, 11.0), 10.0, NSFontWeightSemibold, ink);
    CGFloat tx = x0 + SM_BUTTON_SYMBOL_W;
    sm_settings_text(label, font, ink, NSMakeRect(tx, r.origin.y, fmax(NSMaxX(r) - tx - 4.0, 0.0), r.size.height),
        SmSettingsAlignLeft);
}

/* Sculpted keycap: contact shadow, a 1.5-point lip under a lit face, and a centered glyph. */
static void sm_settings_draw_keycap(
    CGContextRef ctx, NSRect r, NSString *glyph, SmSettingsKeycapSize size, SmSettingsPalette pal, CGFloat scale
) {
    SmKeycapMetrics m = sm_keycap_metrics(size);
    sm_settings_shadow(ctx, r, m.radius, 0.5, 1.5, pal.key_shadow, scale);
    sm_settings_fill_round(ctx, r, m.radius, pal.key_skirt);
    NSRect face = NSMakeRect(r.origin.x, r.origin.y, r.size.width, r.size.height - 1.5);
    sm_settings_gradient_round(ctx, face, m.radius, pal.key_top, pal.key_bottom);
    sm_settings_rim(ctx, face, m.radius, pal.key_highlight, sm_settings_alpha(pal.key_highlight, 0.2));
    CGFloat px = sm_settings_pixel(ctx);
    sm_settings_stroke_inside(ctx, NSInsetRect(r, -px, -px), m.radius + px, px, pal.key_rim);
    if (glyph.length == 0) {
        return;
    }
    SmDrawColor ink = sm_draw_mix(pal.label_primary, pal.label_secondary, 0.12);
    if (sm_keycap_is_single(glyph)) {
        sm_settings_text_ink_centered(ctx, glyph, sm_settings_font(m.font, NSFontWeightMedium), ink,
            NSMakePoint(NSMidX(face), NSMidY(face)));
    } else {
        /* Words center on their capitals, so a comma never lifts a key range. */
        sm_settings_text(glyph, sm_settings_font(m.word_font, NSFontWeightMedium), ink, face, SmSettingsAlignCenter);
    }
}

CGFloat sm_settings_draw_keycaps(
    CGContextRef ctx, NSArray<NSString *> *glyphs, CGFloat right_x, CGFloat cy, SmSettingsKeycapSize size,
    SmSettingsPalette pal, CGFloat scale
) {
    SmKeycapMetrics m = sm_keycap_metrics(size);
    CGFloat x = right_x;
    NSUInteger n = glyphs.count;
    for (NSUInteger k = n; k > 0; k--) {
        NSString *g = glyphs[k - 1];
        CGFloat w = sm_settings_keycap_w(g, size);
        x -= w;
        sm_settings_draw_keycap(ctx, NSMakeRect(x, cy - m.h / 2.0, w, m.h), g, size, pal, scale);
        if (k > 1) {
            x -= m.gap;
        }
    }
    return x;
}

#define SM_SLIDER_KNOB 16.0

static void sm_settings_draw_slider(
    CGContextRef ctx, NSRect track, CGFloat fraction, SmSettingsInteract fx, BOOL focused,
    SmSettingsPalette pal, CGFloat scale
) {
    CGFloat cy = NSMidY(track);
    CGFloat radius = SM_SLIDER_KNOB / 2.0;
    NSRect bar = NSMakeRect(track.origin.x, cy - 2.0, track.size.width, 4.0);
    sm_settings_fill_round(ctx, bar, 2.0, pal.wash_selected);
    CGFloat kx = track.origin.x + (track.size.width - SM_SLIDER_KNOB) * sm_clamp(fraction, 0.0, 1.0);
    NSRect fill = NSMakeRect(bar.origin.x, bar.origin.y, kx + radius - bar.origin.x, bar.size.height);
    if (fraction > 0.0001) {
        sm_settings_gradient_round(ctx, fill, 2.0, pal.accent, pal.accent_deep);
    }
    NSRect knob = NSMakeRect(kx, cy - radius, SM_SLIDER_KNOB, SM_SLIDER_KNOB);
    if (fx == SmSettingsInteractPress) {
        sm_settings_fill_round(ctx, NSInsetRect(knob, -4.0, -4.0), radius + 4.0, sm_settings_alpha(pal.accent, 0.20));
    }
    sm_settings_shadow(ctx, knob, radius, 1.5, 4.0, sm_draw_black(pal.is_light ? 0.14 : 0.26), scale);
    sm_settings_shadow(ctx, knob, radius, 0.5, 1.0, sm_draw_black(pal.is_light ? 0.18 : 0.28), scale);
    sm_settings_gradient_round(ctx, knob, radius, pal.knob, pal.knob_shade);
    sm_settings_stroke_inside(ctx, knob, radius, sm_settings_pixel(ctx), sm_draw_black(pal.is_light ? 0.12 : 0.18));
    if (focused) {
        sm_settings_focus_ring(ctx, knob, radius, pal);
    }
}

static void sm_settings_draw_hover_pill(CGContextRef ctx, NSRect row, SmSettingsInteract fx, SmSettingsPalette pal) {
    sm_settings_fill_round(ctx, NSInsetRect(row, SM_DS_HOVER_INSET, SM_DS_HOVER_INSET), SM_DS_R_CARD - SM_DS_HOVER_INSET,
        sm_settings_wash(pal, fx));
}

NSFont *sm_settings_section_font(void) {
    return sm_settings_font(12.0, NSFontWeightSemibold);
}

static void sm_settings_draw_section_label(NSRect block, NSString *title, SmSettingsPalette pal) {
    sm_settings_text_line(
        title, sm_settings_section_font(), pal.label_secondary, block.origin.x, block.origin.y - SM_DS_SECTION_DY,
        block.size.width * 0.7, SmSettingsAlignLeft
    );
}

static void sm_settings_draw_row_text(
    CGContextRef ctx, NSRect row, CGFloat text_w, NSString *symbol, NSString *title, NSString *subtitle,
    SmDrawColor subtitle_color, SmSettingsPalette pal
) {
    CGFloat lead = symbol.length > 0 ? SM_DS_ROW_ICON_W : 0.0;
    CGFloat x = row.origin.x + SM_DS_ROW_PX;
    if (symbol.length > 0) {
        sm_settings_symbol(ctx, symbol, NSMakeRect(x - 1.0, NSMidY(row) - 8.0, 18.0, 16.0), 13.0, NSFontWeightRegular,
            pal.label_secondary);
    }
    sm_settings_text_block(row, x + lead, fmax(text_w - lead, 40.0), title, NSFontWeightMedium, pal.label_primary,
        subtitle, subtitle_color);
}

#define SM_BADGE_PAD 7.0
#define SM_BADGE_SYMBOL_W 14.0

CGFloat sm_settings_badge_w(NSString *symbol, NSString *label) {
    NSFont *font = sm_settings_tabular_font(11.0, NSFontWeightMedium);
    CGFloat sym = symbol.length > 0 ? SM_BADGE_SYMBOL_W : 0.0;
    return ceil(SM_BADGE_PAD * 2.0 + sym + sm_draw_text_width(label, font));
}

void sm_settings_draw_badge(
    CGContextRef ctx, NSRect r, NSString *symbol, NSString *label, SmDrawColor ink, SmDrawColor fill, SmDrawColor border
) {
    if (ctx == NULL) {
        return;
    }
    CGFloat h = r.size.height;
    sm_settings_round(ctx, r, h / 2.0, fill, border);
    CGFloat x = r.origin.x + SM_BADGE_PAD;
    if (symbol.length > 0) {
        sm_settings_symbol(ctx, symbol, NSMakeRect(x, NSMidY(r) - 5.0, 10.0, 10.0), 9.0, NSFontWeightSemibold, ink);
        x += SM_BADGE_SYMBOL_W;
    }
    sm_settings_text(label, sm_settings_tabular_font(11.0, NSFontWeightMedium), ink,
        NSMakeRect(x, r.origin.y, NSMaxX(r) - x - SM_BADGE_PAD + 1.0, h), SmSettingsAlignLeft);
}

#define SM_POPUP_CHEVRON_W 21.0

CGFloat sm_settings_popup_w(NSString *label) {
    return ceil(sm_draw_text_width(label, sm_control_font()) + SM_DS_BUTTON_PAD + SM_POPUP_CHEVRON_W);
}

void sm_settings_draw_popup(
    CGContextRef ctx, NSRect pop, NSString *label, SmDrawColor label_ink, SmSettingsInteract fx, CGFloat lift,
    SmSettingsPalette pal, CGFloat scale
) {
    if (lift > 0.001) {
        CGContextSaveGState(ctx);
        if (lift < 0.999) {
            CGContextSetAlpha(ctx, lift);
            CGContextBeginTransparencyLayerWithRect(ctx, NSRectToCGRect(NSInsetRect(pop, -4.0, -4.0)), NULL);
        }
        sm_settings_draw_bezel(ctx, pop, SM_DS_R_CONTROL, fx, pal, scale);
        if (lift < 0.999) {
            CGContextEndTransparencyLayer(ctx);
        }
        CGContextRestoreGState(ctx);
    }
    sm_settings_text(label, sm_control_font(), label_ink, NSMakeRect(pop.origin.x + SM_DS_BUTTON_PAD, pop.origin.y,
        pop.size.width - SM_DS_BUTTON_PAD - SM_POPUP_CHEVRON_W, pop.size.height), SmSettingsAlignLeft);
    sm_settings_symbol(ctx, @"chevron.up.chevron.down", NSMakeRect(NSMaxX(pop) - 17.0, NSMidY(pop) - 5.5, 10.0, 11.0),
        8.5, NSFontWeightSemibold, sm_draw_mix(pal.label_tertiary, pal.label_secondary, lift));
}

static NSFont *sm_key_hint_font(void) {
    return sm_settings_font(10.5, NSFontWeightMedium);
}

CGFloat sm_settings_key_hint_w(NSString *key) {
    return fmax(SM_DS_KEY_HINT_H, ceil(sm_draw_text_width(key, sm_key_hint_font()) + 10.0));
}

void sm_settings_draw_key_hint(CGContextRef ctx, NSRect r, NSString *key, SmSettingsPalette pal) {
    sm_settings_round(ctx, r, 5.0, pal.tonal, pal.row_sep);
    sm_settings_text_ink_centered(ctx, key, sm_key_hint_font(), pal.label_secondary, NSMakePoint(NSMidX(r), NSMidY(r)));
}

void sm_settings_draw_modal_chrome(CGContextRef ctx, NSRect full, NSRect card, SmSettingsPalette pal, CGFloat scale) {
    sm_draw_set_fill(ctx, pal.modal_scrim);
    CGContextFillRect(ctx, NSRectToCGRect(full));
    sm_settings_shadow(ctx, card, SM_DS_R_MODAL, 20.0, 48.0, pal.modal_shadow, scale);
    sm_settings_shadow(ctx, card, SM_DS_R_MODAL, 2.0, 8.0, sm_settings_alpha(pal.modal_shadow, 0.5), scale);
    sm_settings_fill_round(ctx, card, SM_DS_R_MODAL, pal.modal_bg);
    sm_settings_rim(ctx, card, SM_DS_R_MODAL, pal.bezel_rim_top, pal.bezel_rim_bottom);
}

NSRect sm_settings_modal_query_rect(NSRect card) {
    return NSMakeRect(card.origin.x + 44.0, card.origin.y + (SM_DS_MODAL_HEADER_H - 22.0) / 2.0, card.size.width - 104.0, 22.0);
}

void sm_settings_draw_modal_header(
    CGContextRef ctx, NSRect card, NSString *symbol, NSString *query, NSString *placeholder, BOOL draw_query,
    SmSettingsPalette pal
) {
    CGFloat cy = card.origin.y + SM_DS_MODAL_HEADER_H / 2.0;
    sm_settings_symbol(ctx, symbol, NSMakeRect(card.origin.x + 16.0, cy - 9.0, 18.0, 18.0), 15.0, NSFontWeightMedium,
        pal.label_secondary);
    if (draw_query) {
        NSRect q = sm_settings_modal_query_rect(card);
        NSFont *font = sm_settings_font(15.0, NSFontWeightRegular);
        if (query.length == 0) {
            sm_settings_text(placeholder, font, pal.label_tertiary, q, SmSettingsAlignLeft);
        } else {
            sm_settings_text(query, font, pal.label_primary, q, SmSettingsAlignLeft);
            CGFloat caret = fmin(q.origin.x + sm_draw_text_width(query, font) + 1.5, NSMaxX(q));
            sm_settings_fill_round(ctx, NSMakeRect(caret, NSMidY(q) - 9.0, 2.0, 18.0), 1.0, pal.accent);
        }
    }
    CGFloat w = sm_settings_key_hint_w(@"esc");
    sm_settings_draw_key_hint(ctx, NSMakeRect(NSMaxX(card) - 16.0 - w, cy - SM_DS_KEY_HINT_H / 2.0, w, SM_DS_KEY_HINT_H), @"esc", pal);
    sm_settings_hairline(ctx, card.origin.x, card.origin.y + SM_DS_MODAL_HEADER_H, card.size.width, pal.row_sep);
}

void sm_settings_draw_modal_footer(CGContextRef ctx, NSRect card, NSArray<NSString *> *hints, SmSettingsPalette pal) {
    CGFloat top = NSMaxY(card) - SM_DS_MODAL_FOOTER_H;
    CGFloat cy = top + SM_DS_MODAL_FOOTER_H / 2.0;
    sm_settings_hairline(ctx, card.origin.x, top, card.size.width, pal.row_sep);
    NSFont *font = sm_settings_font(11.0, NSFontWeightRegular);
    CGFloat x = card.origin.x + 16.0;
    for (NSUInteger i = 0; i + 1 < hints.count; i += 2) {
        CGFloat kw = sm_settings_key_hint_w(hints[i]);
        sm_settings_draw_key_hint(ctx, NSMakeRect(x, cy - SM_DS_KEY_HINT_H / 2.0, kw, SM_DS_KEY_HINT_H), hints[i], pal);
        x += kw + 6.0;
        CGFloat tw = ceil(sm_draw_text_width(hints[i + 1], font));
        sm_settings_text_line(hints[i + 1], font, pal.label_tertiary, x, cy, tw + 1.0, SmSettingsAlignLeft);
        x += tw + 16.0;
    }
}

/* ------------------------------------------------------------------------- */
/* Menu helpers                                                              */
/* ------------------------------------------------------------------------- */

@interface SmSettingsMenuAction : NSObject
@property(nonatomic, weak) SmSettingsPaneView *view;
@property(nonatomic, copy) SmSettingsActionBlock action;
@end

@implementation SmSettingsMenuAction
@end

@interface SmSettingsMenuTarget : NSObject
+ (instancetype)shared;
- (void)fire:(NSMenuItem *)item;
@end

@implementation SmSettingsMenuTarget
+ (instancetype)shared {
    static SmSettingsMenuTarget *target = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        target = [[SmSettingsMenuTarget alloc] init];
    });
    return target;
}

- (void)fire:(NSMenuItem *)item {
    id holder = item.representedObject;
    if (![holder isKindOfClass:[SmSettingsMenuAction class]]) {
        return;
    }
    SmSettingsMenuAction *action = (SmSettingsMenuAction *)holder;
    SmSettingsPaneView *view = action.view;
    SmSettingsActionBlock block = action.action;
    if (view != nil && block != nil) {
        block(view);
    }
}
@end

NSMenuItem *sm_settings_menu_item(NSString *title, SmSettingsActionBlock action, SmSettingsPaneView *v) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(fire:) keyEquivalent:@""];
    item.target = [SmSettingsMenuTarget shared];
    SmSettingsMenuAction *holder = [[SmSettingsMenuAction alloc] init];
    holder.view = v;
    holder.action = action;
    item.representedObject = holder;
    return item;
}

NSMenuItem *sm_settings_menu_header(NSString *title) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:NULL keyEquivalent:@""];
    item.enabled = NO;
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
    };
    item.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:attrs];
    return item;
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
    SmSettingsSpring spring;
    BOOL moving;
}
@end

@implementation SmSettingsSpringBox
@end

@interface SmSettingsSliderSpec : NSObject
@property(nonatomic, assign) SmSettingsSliderRange range;
@property(nonatomic, copy) SmSettingsCommitBlock commit;
@end

@implementation SmSettingsSliderSpec
@end

@interface SmSettingsPaneView ()
@property(nonatomic, strong) NSMutableDictionary<NSString *, SmSettingsSpringBox *> *springs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSValue *> *liftRows;
@property(nonatomic, strong) NSMutableDictionary<NSString *, SmSettingsSliderSpec *> *sliderSpecs;
@property(nonatomic, strong) NSTimer *tickTimer;
@property(nonatomic, strong) NSTimer *wakeTimer;
@property(nonatomic, assign) CFTimeInterval lastTick;
@property(nonatomic, strong) NSTrackingArea *trackingArea;
@property(nonatomic, strong) SmSettingsHit *activeHit;
@property(nonatomic, strong) NSMenu *activeMenu;
@property(nonatomic, strong) id recordMonitor;
@property(nonatomic, assign) BOOL hasRecorderSeq;
@property(nonatomic, assign) CGFloat cardTop;
@property(nonatomic, assign) NSUInteger cardNodeIndex;
@property(nonatomic, assign) NSInteger cardRowCount;
@property(nonatomic, copy) NSString *cardTitle;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *cardSeparators;
@property(nonatomic, assign) NSRect buildClip;
@property(nonatomic, assign) CGFloat buildAlpha;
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
    SmSettingsSpringBox *box = self.springs[key];
    if (box == nil) {
        box = [[SmSettingsSpringBox alloc] init];
        box->spring.x = target;
        box->spring.v = 0.0;
        box->spring.target = target;
        box->spring.omega = omega;
        box->moving = NO;
        self.springs[key] = box;
        return target;
    }
    box->spring.omega = omega;
    BOOL retarget = fabs(box->spring.target - target) > 1e-9;
    box->spring.target = target;
    if (self.reduceMotion || self.previewMode) {
        /* Snap, including springs already in flight when Reduce Motion turns on. */
        box->spring.x = target;
        box->spring.v = 0.0;
        box->moving = NO;
    } else if (retarget) {
        box->moving = YES;
        [self ensureTicking];
    }
    return box->spring.x;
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
    return sm_clamp([self anim:liftKey target:target omega:SM_DS_OMEGA_SWITCH], 0.0, 1.0);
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
    return box != nil ? box->spring.v : 0.0;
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
        box->moving = sm_settings_spring_step(&box->spring, dt) ? YES : NO;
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
    sm_settings_buf_begin(&b, (uint8_t)SM_SETTINGS_CMD_SET_RECORDING);
    sm_buf_put_u8(&b, 1u);
    sm_settings_buf_put_nsstring(&b, command);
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
    sm_settings_buf_begin(&b, (uint8_t)SM_SETTINGS_CMD_RECORD_SHORTCUT);
    sm_settings_buf_put_nsstring(&b, self.recordingCommand);
    sm_buf_put_u16(&b, (uint16_t)code);
    sm_buf_put_u8(&b, (uint8_t)(m & SM_SETTINGS_MOD_ALL));
    sm_settings_buf_put_nsstring(&b, chars != nil ? chars : @"");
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
        sm_settings_buf_begin(&b, (uint8_t)SM_SETTINGS_CMD_SET_RECORDING);
        sm_buf_put_u8(&b, 0u);
        sm_settings_buf_put_nsstring(&b, @"");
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
        env = sm_clamp(env, 0.0, 1.0);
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
            CGContextSetAlpha(ctx, sm_clamp(node.alpha, 0.0, 1.0));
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

/* ------------------------------------------------------------------------- */
/* Builder helpers                                                           */
/* ------------------------------------------------------------------------- */

CGFloat sm_b_begin_card(SmSettingsPaneView *v, NSString *title) {
    CGFloat y = v.cursorY;
    BOOL titled = title.length > 0;
    if (v.blockCount > 0) {
        y += titled ? SM_DS_SECTION_GAP : SM_DS_PLAIN_GAP;
    } else if (titled) {
        y += SM_DS_FIRST_LABEL_H;
    }
    v.cursorY = y;
    v.cardTop = y;
    v.cardNodeIndex = v.nodes.count;
    v.cardRowCount = 0;
    v.cardTitle = title;
    v.separatorInset = SM_DS_ROW_PX + SM_DS_ROW_ICON_W;
    [v.cardSeparators removeAllObjects];
    return y;
}

NSRect sm_b_row(SmSettingsPaneView *v, CGFloat h) {
    if (h >= 0.5 && v.cardRowCount > 0) {
        [v.cardSeparators addObject:@(v.cursorY)];
    }
    NSRect r = NSMakeRect(v.columnX, v.cursorY, v.columnW, h);
    v.cursorY += h;
    if (h >= 0.5) {
        v.cardRowCount += 1;
    }
    return r;
}

/* Closes the current block, drawing its label and (for cards) the surface behind its rows. */
static NSRect sm_b_end_block(SmSettingsPaneView *v, BOOL surface) {
    NSRect block = NSMakeRect(v.columnX, v.cardTop, v.columnW, fmax(v.cursorY - v.cardTop, 0.0));
    NSArray<NSNumber *> *seps = [v.cardSeparators copy];
    NSString *title = [v.cardTitle copy];
    CGFloat inset = v.separatorInset;
    CGFloat label = title.length > 0 ? 26.0 : 0.0;
    SmSettingsNode *node = [[SmSettingsNode alloc] init];
    node.frame = NSMakeRect(block.origin.x, block.origin.y - label, block.size.width, block.size.height + label);
    node.clip = NSZeroRect;
    node.alpha = 1.0;
    node.draw = ^(SmSettingsPaneView *pv, CGContextRef ctx) {
        SmSettingsPalette pal = pv.pal;
        sm_settings_draw_section_label(block, title, pal);
        if (!surface) {
            return;
        }
        sm_settings_draw_card(ctx, block, SM_DS_R_CARD, pal, pv.shadowScale);
        for (NSNumber *y in seps) {
            sm_settings_hairline(ctx, block.origin.x + inset, y.doubleValue, block.size.width - inset - SM_DS_ROW_PX, pal.row_sep);
        }
    };
    NSUInteger idx = v.cardNodeIndex <= v.nodes.count ? v.cardNodeIndex : v.nodes.count;
    [v.nodes insertObject:node atIndex:idx];
    v.blockCount += 1;
    v.cardTitle = nil;
    [v.cardSeparators removeAllObjects];
    return block;
}

NSRect sm_b_end_card(SmSettingsPaneView *v) {
    return sm_b_end_block(v, YES);
}

NSRect sm_b_end_plain(SmSettingsPaneView *v) {
    return sm_b_end_block(v, NO);
}

NSRect sm_b_disclose_begin(SmSettingsPaneView *v, NSString *key, BOOL visible, CGFloat h) {
    CGFloat t = [v anim:key target:visible ? 1.0 : 0.0 omega:SM_DS_OMEGA_DISCLOSE];
    t = sm_clamp(t, 0.0, 1.0);
    if (t < 0.01) {
        return NSZeroRect;
    }
    NSRect shown = sm_b_row(v, h * t);
    NSRect full = shown;
    full.size.height = h;
    if (t < 0.999) {
        v.buildClip = shown;
        v.buildAlpha = t * t;
    }
    return full;
}

void sm_b_disclose_end(SmSettingsPaneView *v) {
    v.buildClip = NSZeroRect;
    v.buildAlpha = 1.0;
}

void sm_b_anchor(SmSettingsPaneView *v, NSString *slug, NSRect rect) {
    if (slug.length > 0 && !NSIsEmptyRect(rect)) {
        v.anchors[slug] = [NSValue valueWithRect:rect];
    }
}

NSRect sm_b_trailing(NSRect row, CGFloat w, CGFloat h) {
    return NSMakeRect(NSMaxX(row) - SM_DS_ROW_PX - w, row.origin.y + (row.size.height - h) / 2.0, w, h);
}

void sm_b_row_text(
    SmSettingsPaneView *v, NSRect row, NSString *symbol, NSString *title, NSString *subtitle,
    SmSettingsInk ink, CGFloat trailing_w
) {
    CGFloat textW = row.size.width - SM_DS_ROW_PX * 2.0 - trailing_w;
    NSString *sym = [symbol copy];
    NSString *t = [title copy];
    NSString *s = [subtitle copy];
    [v addNode:row draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        SmSettingsPalette pal = pv.pal;
        sm_settings_draw_row_text(ctx, row, textW, sym, t, s, sm_settings_ink(pal, ink), pal);
    }];
}

void sm_b_hover(SmSettingsPaneView *v, NSRect row, NSString *key) {
    NSString *k = [key copy];
    [v addNode:row draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        sm_settings_draw_hover_pill(ctx, row, [pv interact:k], pv.pal);
    }];
}

void sm_b_switch(SmSettingsPaneView *v, NSRect row, NSString *key, BOOL on, SmSettingsToggleBlock toggle) {
    NSString *k = [key copy];
    double shown = [v optimisticValueForKey:k fallback:on ? 1.0 : 0.0];
    BOOL isOn = shown > 0.5;
    CGFloat target = isOn ? 1.0 : 0.0;
    NSString *springKey = [@"sw." stringByAppendingString:k];
    [v anim:springKey target:target omega:SM_DS_OMEGA_SWITCH];
    NSRect sw = sm_b_trailing(row, SM_DS_SWITCH_W, SM_DS_SWITCH_H);
    [v addNode:sw draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        CGFloat t = [pv anim:springKey target:target omega:SM_DS_OMEGA_SWITCH];
        sm_settings_draw_switch(ctx, sw, t, [pv animVelocity:springKey], [pv interact:k], pv.pal, pv.shadowScale);
    }];
    SmSettingsToggleBlock action = [toggle copy];
    [v addHit:row key:k click:^(SmSettingsPaneView *pv) {
        /* The displayed state (optimistic included) decides the next value, so quick
         * repeated clicks alternate instead of resending a stale model value. */
        BOOL next = !isOn;
        if (action != nil && action(pv, next)) {
            [pv setOptimisticValue:(next ? 1.0 : 0.0) forKey:k];
        }
        [pv rebuildLayout];
    }];
}

void sm_b_switch_row(
    SmSettingsPaneView *v, NSRect row, NSString *key, NSString *symbol, NSString *title, NSString *subtitle,
    SmSettingsInk ink, BOOL on, SmSettingsToggleBlock toggle
) {
    sm_b_hover(v, row, key);
    sm_b_row_text(v, row, symbol, title, subtitle, ink, SM_DS_SWITCH_W + 12.0);
    sm_b_switch(v, row, key, on, toggle);
}

NSRect sm_b_segmented_in(
    SmSettingsPaneView *v, NSRect rect, NSRect row, NSString *key, NSArray<NSString *> *labels,
    SmSettingsSegmentStyle style, NSInteger selected, SmSettingsChooseBlock choose
) {
    NSString *k = [key copy];
    NSArray<NSString *> *items = labels.count > SM_DS_SEG_MAX
        ? [labels subarrayWithRange:NSMakeRange(0, SM_DS_SEG_MAX)] : [labels copy];
    NSInteger count = (NSInteger)items.count;
    NSInteger shown = (NSInteger)llround([v optimisticValueForKey:k fallback:(double)selected]);
    BOOL hasThumb = shown >= 0 && shown < count;
    NSString *springKey = [@"seg." stringByAppendingString:k];
    if (hasThumb) {
        [v anim:springKey target:(CGFloat)shown omega:SM_DS_OMEGA_THUMB];
    }
    if (style == SmSettingsSegmentQuiet) {
        [v trackLiftRow:k row:row];
    }
    NSString *prefix = [k stringByAppendingString:@"#"];
    [v addNode:rect draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        CGFloat thumb = hasThumb ? [pv anim:springKey target:(CGFloat)shown omega:SM_DS_OMEGA_THUMB] : 0.0;
        /* Keep an unselected quiet control (such as an orphan workspace picker) lifted at rest. */
        CGFloat lift = style == SmSettingsSegmentQuiet ? [pv rowLift:k row:row forced:!hasThumb] : 1.0;
        sm_settings_draw_segmented(ctx, rect, items, style, thumb, hasThumb, [pv hoverIndexForPrefix:prefix], lift, pv.pal,
            pv.shadowScale);
    }];
    SmSettingsChooseBlock action = [choose copy];
    SmSegmentLayout layout = sm_segment_layout(items, style);
    CGFloat x = rect.origin.x;
    for (NSInteger i = 0; i < count; i++) {
        CGFloat w = layout.w[i];
        NSRect hr = NSMakeRect(x, rect.origin.y - 4.0, w, rect.size.height + 8.0);
        x += w;
        NSInteger index = i;
        NSString *hitKey = [NSString stringWithFormat:@"%@%ld", prefix, (long)i];
        [v addHit:hr key:hitKey click:^(SmSettingsPaneView *pv) {
            if (index == shown) {
                return;
            }
            if (action != nil && action(pv, index)) {
                [pv setOptimisticValue:(double)index forKey:k];
            }
            [pv rebuildLayout];
        }];
    }
    return rect;
}

NSRect sm_b_segmented(
    SmSettingsPaneView *v, NSRect row, NSString *key, NSArray<NSString *> *labels, NSInteger selected,
    SmSettingsChooseBlock choose
) {
    SmSettingsSegmentStyle style = SmSettingsSegmentRegular;
    NSRect rect = sm_b_trailing(row, sm_settings_segmented_w(labels, style), SM_DS_SEG_H);
    return sm_b_segmented_in(v, rect, row, key, labels, style, selected, choose);
}

NSRect sm_b_button(
    SmSettingsPaneView *v, NSRect rect, NSString *key, NSString *symbol, NSString *label,
    SmSettingsButtonTone tone, SmSettingsActionBlock click
) {
    NSString *k = [key copy];
    NSString *sym = [symbol copy];
    NSString *text = [label copy];
    [v addNode:rect draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        sm_settings_draw_button(ctx, rect, sym, text, tone, [pv interact:k], pv.pal, pv.shadowScale);
    }];
    [v addHit:NSInsetRect(rect, -2.0, -3.0) key:k click:click];
    return rect;
}

CGFloat sm_b_row_buttons(
    SmSettingsPaneView *v, NSRect row, NSString *key, NSArray<NSString *> *labels,
    NSArray<NSString *> *symbols, SmSettingsButtonTone tone, SmSettingsIndexBlock click
) {
    CGFloat right = NSMaxX(row) - SM_DS_ROW_PX;
    CGFloat used = 0.0;
    SmSettingsIndexBlock action = [click copy];
    NSUInteger n = labels.count;
    for (NSUInteger k = n; k > 0; k--) {
        NSUInteger i = k - 1;
        NSString *label = labels[i];
        NSString *symbol = i < symbols.count ? symbols[i] : @"";
        CGFloat w = sm_settings_button_w(symbol, label);
        NSRect r = NSMakeRect(right - w, row.origin.y + (row.size.height - SM_DS_BUTTON_H) / 2.0, w, SM_DS_BUTTON_H);
        NSInteger index = (NSInteger)i;
        sm_b_button(v, r, [NSString stringWithFormat:@"%@#%lu", key, (unsigned long)i], symbol, label, tone,
            ^(SmSettingsPaneView *pv) {
                if (action != nil) {
                    action(pv, index);
                }
            });
        right -= w + 8.0;
        used += w + (k > 1 ? 8.0 : 0.0);
    }
    return used;
}

void sm_b_banner(
    SmSettingsPaneView *v, SmSettingsInk tone, NSString *symbol, NSString *title, NSString *subtitle,
    NSString *button, SmSettingsActionBlock action, SmSettingsActionBlock dismiss
) {
    CGFloat y = v.cursorY + (v.blockCount > 0 ? SM_DS_PLAIN_GAP : 0.0);
    NSRect r = NSMakeRect(v.columnX, y, v.columnW, SM_DS_BANNER_H);
    v.cursorY = NSMaxY(r);
    v.blockCount += 1;
    CGFloat right = NSMaxX(r) - SM_DS_ROW_PX;
    BOOL hasButton = button.length > 0 && action != nil;
    CGFloat buttonW = hasButton ? sm_settings_button_w(@"", button) : 0.0;
    CGFloat dismissW = dismiss != nil ? SM_DS_BUTTON_H + 6.0 : 0.0;
    NSRect icon = NSMakeRect(r.origin.x + SM_DS_ROW_PX, NSMidY(r) - 16.0, 32.0, 32.0);
    CGFloat textX = NSMaxX(icon) + 12.0;
    CGFloat textW = right - dismissW - (hasButton ? buttonW + 12.0 : 0.0) - textX;
    NSString *sym = [symbol copy];
    NSString *t = [title copy];
    NSString *s = [subtitle copy];
    [v addNode:r draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        SmSettingsPalette pal = pv.pal;
        SmDrawColor wash = pal.tonal;
        SmDrawColor border = pal.row_sep;
        if (tone == SmSettingsInkDanger) {
            wash = pal.danger_surface;
            border = pal.danger_border;
        } else if (tone == SmSettingsInkWarning) {
            wash = pal.warning_surface;
            border = pal.warning_border;
        }
        sm_settings_round(ctx, r, SM_DS_R_CARD, wash, border);
        sm_settings_round(ctx, icon, 8.0, sm_settings_alpha(wash, 1.6), border);
        sm_settings_symbol(ctx, sym, NSInsetRect(icon, 6.0, 6.0), 15.0, NSFontWeightMedium, sm_settings_ink(pal, tone));
        sm_settings_text_block(r, textX, textW, t, NSFontWeightSemibold, pal.label_primary, s, pal.label_secondary);
    }];
    if (dismiss != nil) {
        NSRect x = NSMakeRect(right - SM_DS_BUTTON_H, NSMidY(r) - SM_DS_BUTTON_H / 2.0, SM_DS_BUTTON_H, SM_DS_BUTTON_H);
        sm_b_button(v, x, [NSString stringWithFormat:@"banner.dismiss.%ld.%ld", (long)tone, (long)v.blockCount], @"xmark", @"",
            SmSettingsButtonQuiet, dismiss);
    }
    if (hasButton) {
        NSRect b = NSMakeRect(right - dismissW - buttonW, NSMidY(r) - SM_DS_BUTTON_H / 2.0, buttonW, SM_DS_BUTTON_H);
        sm_b_button(v, b, [NSString stringWithFormat:@"banner.action.%ld.%ld", (long)tone, (long)v.blockCount], @"", button,
            SmSettingsButtonStandard, action);
    }
}

void sm_b_note(SmSettingsPaneView *v, NSString *text, SmSettingsInk ink) {
    if (text.length == 0) {
        return;
    }
    NSRect r = NSMakeRect(v.columnX, v.cursorY + 8.0, v.columnW, 16.0);
    v.cursorY = NSMaxY(r);
    NSString *t = [text copy];
    [v addNode:r draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        SM_SETTINGS_UNUSED(ctx);
        sm_settings_text(t, sm_settings_font(11.5, NSFontWeightRegular), sm_settings_ink(pv.pal, ink), r, SmSettingsAlignLeft);
    }];
}

void sm_b_section_caption(SmSettingsPaneView *v, CGFloat card_top, NSString *title, NSString *caption) {
    if (caption.length == 0) {
        return;
    }
    CGFloat titleW = title.length > 0 ? sm_draw_text_width(title, sm_settings_section_font()) : 0.0;
    CGFloat left = v.columnX + (titleW > 0.0 ? titleW + 16.0 : 0.0);
    CGFloat w = v.columnX + v.columnW - left;
    if (w < 24.0) {
        return;
    }
    NSRect box = NSMakeRect(left, card_top - SM_DS_SECTION_DY - 9.0, w, 18.0);
    NSString *text = [caption copy];
    [v addNode:box draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        SM_SETTINGS_UNUSED(ctx);
        sm_settings_text(text, sm_settings_font(11.5, NSFontWeightRegular), pv.pal.label_tertiary, box, SmSettingsAlignRight);
    }];
}

/* Splits a slider value into its number ("1,680") and unit (" pt"; empty for "Off"). */
static NSString *sm_slider_number(int32_t value, SmSettingsSliderFormat format) {
    if (format == SmSettingsSliderPointsOrOff && value == 0) {
        return @"Off";
    }
    NSString *digits = sm_settings_count((uint64_t)llabs((long long)value));
    return value < 0 ? [@"-" stringByAppendingString:digits] : digits;
}

static NSString *sm_slider_unit(int32_t value, SmSettingsSliderFormat format) {
    return format == SmSettingsSliderPointsOrOff && value == 0 ? @"" : @" pt";
}

static int32_t sm_slider_snap(CGFloat raw, SmSettingsSliderRange range) {
    int32_t st = range.step > 0 ? range.step : 1;
    double snapped = round(raw / (double)st) * (double)st;
    if (!isfinite(snapped)) {
        snapped = range.min_value;
    }
    snapped = fmin(fmax(snapped, (double)range.min_value), (double)range.max_value);
    int32_t value = (int32_t)snapped;
    if (range.format == SmSettingsSliderPointsOrOff && value > 0 && value < 320) {
        value = value < 160 ? 0 : 320;
    }
    return value;
}

void sm_b_slider_row(
    SmSettingsPaneView *v, NSRect row, NSString *key, NSString *symbol, NSString *title, NSString *detail,
    SmSettingsSliderRange range, SmSettingsCommitBlock commit
) {
    NSString *k = [@"slider." stringByAppendingString:key];
    int32_t value = range.value;
    int32_t min_v = range.min_value;
    int32_t max_v = range.max_value;
    NSNumber *draftNum = v.drafts[k];
    int32_t draft = draftNum != nil ? draftNum.intValue : value;
    BOOL outOfRange = draftNum == nil && !range.mixed && (value > max_v || value < min_v);
    CGFloat span = (CGFloat)max_v - (CGFloat)min_v;
    CGFloat fraction = span > 0.0 ? ((CGFloat)draft - (CGFloat)min_v) / span : 0.0;
    SmSettingsCommitBlock commitBlock = [commit copy];
    SmSettingsSliderFormat format = range.format;

    CGFloat readoutW = 62.0;
    CGFloat trackW = fmin(184.0, fmax(row.size.width * 0.31, 120.0));
    NSRect readout = NSMakeRect(NSMaxX(row) - SM_DS_ROW_PX - readoutW, row.origin.y, readoutW, row.size.height);
    NSRect track = NSMakeRect(readout.origin.x - 6.0 - trackW, NSMidY(row) - SM_SLIDER_KNOB / 2.0, trackW, SM_SLIDER_KNOB);
    /* The reset slot stays reserved, so titles never reflow while dragging; 10 pt keeps
     * resetHit (-2) and sliderHit (-6) from overlapping. */
    NSRect reset = NSMakeRect(track.origin.x - 10.0 - 22.0, NSMidY(row) - 11.0, 22.0, 22.0);
    BOOL showReset = draft != range.default_value || (range.mixed && draftNum == nil);
    NSString *subtitle = detail;
    SmSettingsInk ink = SmSettingsInkSecondary;
    if (outOfRange) {
        subtitle = [NSString stringWithFormat:@"%@%@ in config.toml", sm_slider_number(value, format), sm_slider_unit(value, format)];
        ink = SmSettingsInkWarning;
    }
    sm_b_row_text(v, row, symbol, title, subtitle, ink, NSMaxX(row) - SM_DS_ROW_PX - reset.origin.x + 8.0);

    if (showReset) {
        int32_t def = range.default_value;
        NSString *resetKey = [k stringByAppendingString:@".reset"];
        [v addNode:reset draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            SmSettingsInteract fx = [pv interact:resetKey];
            SmSettingsPalette pal = pv.pal;
            sm_settings_fill_round(ctx, reset, SM_DS_R_CONTROL - 1.0, sm_settings_wash(pal, fx));
            sm_settings_symbol(ctx, @"arrow.counterclockwise", NSInsetRect(reset, 5.0, 5.0), 10.0, NSFontWeightSemibold,
                fx == SmSettingsInteractIdle ? pal.label_tertiary : pal.label_primary);
        }];
        SmSettingsHit *resetHit = [v addHit:NSInsetRect(reset, -2.0, -4.0) key:resetKey click:^(SmSettingsPaneView *pv) {
            pv.drafts[k] = @(def);
            if (commitBlock != nil && !commitBlock(pv, def)) {
                [pv.drafts removeObjectForKey:k];
            }
            [pv rebuildLayout];
        }];
        resetHit.tooltip = [NSString stringWithFormat:@"Reset to %@%@", sm_slider_number(def, format), sm_slider_unit(def, format)];
    }

    [v addNode:track draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        BOOL active = pv.window == nil || (pv.window.isKeyWindow && pv.window.firstResponder == pv);
        BOOL focused = active && pv.keyboardFocus && pv.focusedSlider != nil && [pv.focusedSlider isEqualToString:k];
        sm_settings_draw_slider(ctx, track, fraction, [pv interact:k], focused, pv.pal, pv.shadowScale);
    }];
    NSString *number = sm_slider_number(draft, format);
    NSString *unit = sm_slider_unit(draft, format);
    BOOL isDefault = !showReset;
    [v addNode:readout draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        SM_SETTINGS_UNUSED(ctx);
        SmSettingsPalette pal = pv.pal;
        BOOL live = pv.pressKey != nil && [pv.pressKey isEqualToString:k];
        NSFont *font = sm_settings_tabular_font(12.0, NSFontWeightMedium);
        CGFloat unitW = sm_draw_text_width(unit, font);
        sm_settings_text(unit, font, pal.label_tertiary, readout, SmSettingsAlignRight);
        NSRect digits = readout;
        digits.size.width -= unitW;
        sm_settings_text(number, font, live || !isDefault ? pal.label_primary : pal.label_secondary, digits, SmSettingsAlignRight);
    }];

    SmSettingsSliderSpec *spec = [[SmSettingsSliderSpec alloc] init];
    SmSettingsSliderRange current = range;
    current.value = draft;
    spec.range = current;
    spec.commit = commitBlock;
    v.sliderSpecs[k] = spec;

    int32_t original = value;
    BOOL mixed = range.mixed;
    SmSettingsHit *hit = [v addHit:NSInsetRect(track, -6.0, -8.0) key:k click:nil];
    hit.drag = ^(SmSettingsPaneView *pv, NSPoint p, NSInteger phase) {
        CGFloat f = (p.x - track.origin.x - SM_SLIDER_KNOB / 2.0) / fmax(track.size.width - SM_SLIDER_KNOB, 1.0);
        f = sm_clamp(f, 0.0, 1.0);
        int32_t next = sm_slider_snap((CGFloat)min_v + f * span, range);
        if (phase == 0) {
            pv.focusedSlider = k;
            pv.drafts[k] = @(next);
            [pv rebuildLayout];
        } else if (phase == 1) {
            NSNumber *cur = pv.drafts[k];
            if (cur == nil || cur.intValue != next) {
                pv.drafts[k] = @(next);
                [pv rebuildLayout];
            }
        } else if (phase == 2) {
            NSNumber *cur = pv.drafts[k];
            int32_t finalValue = cur != nil ? cur.intValue : next;
            /* Uneven edges still commit on an unchanged value: releasing evens them out. */
            if ((finalValue != original || mixed) && commitBlock != nil) {
                if (!commitBlock(pv, finalValue)) {
                    [pv.drafts removeObjectForKey:k];
                }
            } else {
                [pv.drafts removeObjectForKey:k];
            }
            [pv rebuildLayout];
        } else {
            [pv.drafts removeObjectForKey:k];
            [pv rebuildLayout];
        }
    };
}
