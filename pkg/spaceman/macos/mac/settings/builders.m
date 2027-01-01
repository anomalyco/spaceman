/* Card, row, disclosure, banner, and slider builders for `SmSettingsPaneView` (plus the
 * pure slider-snap test hook).
 */
#include "settings/shared.h"
#include "spaceman_mac_test.h"

#include <math.h>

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
    t = sm_settings_clamp(t, 0.0, 1.0);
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
    SmSettingsSegmentLayout layout = sm_settings_segment_layout(items, style);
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

SM_TEST_HOOK int32_t spaceman_mac_test_settings_slider_snap(
    double raw, int32_t min_value, int32_t max_value, int32_t step, uint8_t format
) {
    SmSettingsSliderRange range = {
        .value = min_value,
        .min_value = min_value,
        .max_value = max_value,
        .step = step,
        .default_value = min_value,
        .format = (format == 1u) ? SmSettingsSliderPointsOrOff : SmSettingsSliderPoints,
        .mixed = NO,
    };
    return sm_slider_snap((CGFloat)raw, range);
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
    NSRect track = NSMakeRect(readout.origin.x - 6.0 - trackW, NSMidY(row) - SM_SETTINGS_SLIDER_KNOB / 2.0, trackW, SM_SETTINGS_SLIDER_KNOB);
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
        CGFloat f = (p.x - track.origin.x - SM_SETTINGS_SLIDER_KNOB / 2.0) / fmax(track.size.width - SM_SETTINGS_SLIDER_KNOB, 1.0);
        f = sm_settings_clamp(f, 0.0, 1.0);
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
