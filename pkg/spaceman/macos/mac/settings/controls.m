/* Controls for the Settings window: measurement, capsule switch, segmented control with
 * a sliding thumb, push and pop-up buttons, slider, sculpted keycaps, cards, modal
 * chrome, and menu item helpers. The pane view engine lives in `pane_view.m` and the
 * row/card builders live in `builders.m`.
 */
#include "settings/shared.h"

#include <math.h>
#include <string.h>

SM_SETTINGS_HIDDEN CGFloat sm_settings_clamp(CGFloat v, CGFloat lo, CGFloat hi) {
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


/* Equal widths keep short controls calm; long ones fall back to content widths. */
SM_SETTINGS_HIDDEN SmSettingsSegmentLayout sm_settings_segment_layout(NSArray<NSString *> *labels, SmSettingsSegmentStyle style) {
    SmSettingsSegmentLayout s;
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
    return sm_settings_segment_layout(labels, style).total;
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

SM_SETTINGS_HIDDEN void sm_settings_draw_card(CGContextRef ctx, NSRect r, CGFloat radius, SmSettingsPalette pal, CGFloat scale) {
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

SM_SETTINGS_HIDDEN void sm_settings_draw_switch(
    CGContextRef ctx, NSRect r, CGFloat t, CGFloat vel, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    CGFloat k = sm_settings_clamp(t, 0.0, 1.0);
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
SM_SETTINGS_HIDDEN void sm_settings_draw_segmented(
    CGContextRef ctx, NSRect r, NSArray<NSString *> *labels, SmSettingsSegmentStyle style, CGFloat thumb, BOOL has_thumb,
    NSInteger hover, CGFloat lift, SmSettingsPalette pal, CGFloat scale
) {
    SmSettingsSegmentLayout s = sm_settings_segment_layout(labels, style);
    if (s.count == 0 || s.count > SM_DS_SEG_MAX) {
        return;
    }
    CGFloat radius = SM_DS_R_CONTROL;
    sm_settings_fill_round(ctx, r, radius, sm_settings_alpha(pal.control_well, 0.45 + 0.55 * lift));
    sm_settings_rim(ctx, r, radius, sm_settings_alpha(pal.well_rim_top, lift), sm_settings_alpha(pal.well_rim_bottom, lift));
    CGFloat xs[SM_DS_SEG_MAX] = { 0 };
    CGFloat x = r.origin.x;
    for (NSUInteger i = 0; i < s.count; i++) {
        xs[i] = x;
        x += s.w[i];
    }
    CGFloat t = sm_settings_clamp(thumb, 0.0, (CGFloat)(s.count - 1));
    for (NSUInteger i = 1; i < s.count; i++) {
        /* Dividers only separate segments the thumb touches on neither side. */
        CGFloat away = has_thumb ? fmin(fabs(t - (CGFloat)(i - 1)), fabs(t - (CGFloat)i)) : 1.0;
        CGFloat h = floor(r.size.height * 0.5);
        sm_settings_vline(ctx, xs[i], NSMidY(r) - h / 2.0, h, sm_settings_alpha(pal.row_sep, 1.4 * sm_settings_clamp(away, 0.0, 1.0)));
    }
    if (has_thumb) {
        NSUInteger i0 = (NSUInteger)floor(t);
        if (i0 >= s.count) {
            i0 = s.count - 1;
        }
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
        CGFloat lit = has_thumb ? sm_settings_clamp(1.0 - fabs(t - (CGFloat)i), 0.0, 1.0) : 0.0;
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

SM_SETTINGS_HIDDEN void sm_settings_draw_slider(
    CGContextRef ctx, NSRect track, CGFloat fraction, SmSettingsInteract fx, BOOL focused,
    SmSettingsPalette pal, CGFloat scale
) {
    CGFloat cy = NSMidY(track);
    CGFloat radius = SM_SETTINGS_SLIDER_KNOB / 2.0;
    NSRect bar = NSMakeRect(track.origin.x, cy - 2.0, track.size.width, 4.0);
    sm_settings_fill_round(ctx, bar, 2.0, pal.wash_selected);
    CGFloat kx = track.origin.x + (track.size.width - SM_SETTINGS_SLIDER_KNOB) * sm_settings_clamp(fraction, 0.0, 1.0);
    NSRect fill = NSMakeRect(bar.origin.x, bar.origin.y, kx + radius - bar.origin.x, bar.size.height);
    if (fraction > 0.0001) {
        sm_settings_gradient_round(ctx, fill, 2.0, pal.accent, pal.accent_deep);
    }
    NSRect knob = NSMakeRect(kx, cy - radius, SM_SETTINGS_SLIDER_KNOB, SM_SETTINGS_SLIDER_KNOB);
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

SM_SETTINGS_HIDDEN void sm_settings_draw_hover_pill(CGContextRef ctx, NSRect row, SmSettingsInteract fx, SmSettingsPalette pal) {
    sm_settings_fill_round(ctx, NSInsetRect(row, SM_DS_HOVER_INSET, SM_DS_HOVER_INSET), SM_DS_R_CARD - SM_DS_HOVER_INSET,
        sm_settings_wash(pal, fx));
}

NSFont *sm_settings_section_font(void) {
    return sm_settings_font(12.0, NSFontWeightSemibold);
}

SM_SETTINGS_HIDDEN void sm_settings_draw_section_label(NSRect block, NSString *title, SmSettingsPalette pal) {
    sm_settings_text_line(
        title, sm_settings_section_font(), pal.label_secondary, block.origin.x, block.origin.y - SM_DS_SECTION_DY,
        block.size.width * 0.7, SmSettingsAlignLeft
    );
}

SM_SETTINGS_HIDDEN void sm_settings_draw_row_text(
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
