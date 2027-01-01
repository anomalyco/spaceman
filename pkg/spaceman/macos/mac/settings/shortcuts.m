/* Shortcuts pane: the workspace modifier card with Secure Input and previous-shortcut
 * notices, trackpad swipe settings, and click-to-record rows driven by the pane view's
 * local key monitor.
 */
#include "settings/shared.h"
#include "spaceman_mac_test.h"

#include <math.h>

static const uint8_t kSmSwipeDistances[3] = { 6u, 15u, 25u };

/* ------------------------------------------------------------------------- */
/* Shortcuts pane                                                            */
/* ------------------------------------------------------------------------- */

typedef struct SmModifierSet {
    BOOL control;
    BOOL option;
    BOOL shift;
    BOOL command;
    BOOL unknown;
} SmModifierSet;

static SmModifierSet sm_parse_modifier(NSString *mod) {
    SmModifierSet s = { NO, NO, NO, NO, NO };
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@"+- "];
    for (NSString *raw in [mod.lowercaseString componentsSeparatedByCharactersInSet:seps]) {
        if (raw.length == 0) {
            continue;
        }
        if ([raw isEqualToString:@"ctrl"] || [raw isEqualToString:@"control"]) {
            s.control = YES;
        } else if ([raw isEqualToString:@"alt"] || [raw isEqualToString:@"opt"] || [raw isEqualToString:@"option"]) {
            s.option = YES;
        } else if ([raw isEqualToString:@"shift"]) {
            s.shift = YES;
        } else if ([raw isEqualToString:@"cmd"] || [raw isEqualToString:@"command"]) {
            s.command = YES;
        } else {
            s.unknown = YES;
        }
    }
    return s;
}

static NSArray<NSString *> *sm_modifier_glyphs(SmModifierSet s) {
    NSMutableArray<NSString *> *g = [[NSMutableArray alloc] init];
    if (s.control) {
        [g addObject:@"⌃"];
    }
    if (s.option) {
        [g addObject:@"⌥"];
    }
    if (s.shift) {
        [g addObject:@"⇧"];
    }
    if (s.command) {
        [g addObject:@"⌘"];
    }
    return g;
}

static NSArray<NSString *> *sm_flags_glyphs(NSUInteger flags) {
    SmModifierSet s = {
        (flags & NSEventModifierFlagControl) != 0,
        (flags & NSEventModifierFlagOption) != 0,
        (flags & NSEventModifierFlagShift) != 0,
        (flags & NSEventModifierFlagCommand) != 0,
        NO,
    };
    return sm_modifier_glyphs(s);
}

static NSInteger sm_modifier_choice(SmModifierSet s) {
    if (s.unknown || s.shift) {
        return -1;
    }
    if (s.option && !s.control && !s.command) {
        return 0;
    }
    if (s.option && s.control && !s.command) {
        return 1;
    }
    if (s.option && s.control && s.command) {
        return 2;
    }
    return -1;
}

SM_TEST_HOOK int32_t spaceman_mac_test_settings_parse_modifier(
    const uint8_t *utf8, uint64_t len
) {
    if (utf8 == NULL && len > 0u) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSString *s = @"";
        if (len > 0u) {
            if (!sm_is_valid_utf8(utf8, (size_t)len)) {
                return SM_ERR_INVALID;
            }
            s = [[NSString alloc] initWithBytes:utf8 length:(NSUInteger)len encoding:NSUTF8StringEncoding];
            if (s == nil) {
                return SM_ERR_INVALID;
            }
        }
        SmModifierSet m = sm_parse_modifier(s);
        NSInteger choice = sm_modifier_choice(m);
        uint32_t bits = 0u;
        if (m.control) { bits |= 1u << 0; }
        if (m.option) { bits |= 1u << 1; }
        if (m.shift) { bits |= 1u << 2; }
        if (m.command) { bits |= 1u << 3; }
        if (m.unknown) { bits |= 1u << 4; }
        bits |= (uint32_t)(choice + 1) << 5;
        return (int32_t)bits;
    }
}

static void sm_build_modifier_card(SmSettingsPaneView *v) {
    SmSettingsModel *m = v.model;
    SmModifierSet mod = sm_parse_modifier(m.shortcutModifier);
    NSString *joined = [sm_modifier_glyphs(mod) componentsJoinedByString:@""];
    BOOL defaults = [m hasFlag1:SM_SETTINGS_F1_SHORTCUT_DEFAULTS];
    NSInteger choice = sm_modifier_choice(mod);

    sm_b_begin_card(v, @"Workspace shortcuts");
    NSRect modRow = sm_b_row(v, SM_DS_DESC_ROW_H);
    sm_b_anchor(v, @"hotkeys", modRow);
    sm_b_anchor(v, @"keybindings", modRow);
    if (defaults) {
        /* The modifier drives the default 1-10 shortcuts: show what it does with a live example. */
        NSArray<NSString *> *labels = @[ @"⌥ Option", @"⌃⌥ Control-Option", @"⌃⌥⌘ Hyper" ];
        NSString *sub = [NSString stringWithFormat:@"%@1 switches · add ⇧ to move", joined.length > 0 ? joined : @"⌥"];
        if (choice < 0) {
            sub = [NSString stringWithFormat:@"Custom: %@ in config.toml", joined.length > 0 ? joined : m.shortcutModifier];
        }
        sm_b_row_text(v, modRow, @"command", @"Modifier", sub, SmSettingsInkSecondary,
            sm_settings_segmented_w(labels, SmSettingsSegmentRegular) + 12.0);
        sm_b_segmented(v, modRow, @"shortcuts.modifier", labels, choice, ^BOOL(SmSettingsPaneView *pv, NSInteger index) {
            SM_SETTINGS_UNUSED(pv);
            NSString *value = index == 0 ? @"alt" : (index == 1 ? @"ctrl+alt" : @"ctrl+alt+cmd");
            SmBuf b;
            sm_settings_build_str(&b, (uint8_t)SM_SETTINGS_CMD_SET_SHORTCUT_MODIFIER, value);
            return sm_settings_buf_send(&b) ? YES : NO;
        });
    } else {
        sm_b_row_text(v, modRow, @"command", @"Default shortcuts are off", @"config.toml turns off the 1\u201310 workspace shortcuts",
            SmSettingsInkWarning, 0.0);
    }

    {
        NSArray<NSString *> *optLabels = @[ @"Both", @"Left", @"Right" ];
        NSInteger optKey = (NSInteger)m.shortcutOptionKey;
        NSInteger shownOpt = (NSInteger)llround([v optimisticValueForKey:@"shortcuts.option_key" fallback:(double)optKey]);
        NSString *optSub = @"Either ⌥ works for ⌥ and ⌥⇧ shortcuts";
        if (shownOpt == (NSInteger)SM_OPTION_KEY_LEFT) {
            optSub = @"Left ⌥ for ⌥ and ⌥⇧ · right ⌥ types normally";
        } else if (shownOpt == (NSInteger)SM_OPTION_KEY_RIGHT) {
            optSub = @"Right ⌥ for ⌥ and ⌥⇧ · left ⌥ types normally";
        }
        NSRect optRow = sm_b_row(v, SM_DS_DESC_ROW_H);
        sm_b_row_text(v, optRow, @"option", @"Option key", optSub, SmSettingsInkSecondary,
            sm_settings_segmented_w(optLabels, SmSettingsSegmentRegular) + 12.0);
        sm_b_segmented(v, optRow, @"shortcuts.option_key", optLabels, optKey, ^BOOL(SmSettingsPaneView *pv, NSInteger index) {
            SM_SETTINGS_UNUSED(pv);
            if (index < 0 || index > (NSInteger)SM_OPTION_KEY_RIGHT) {
                return NO;
            }
            return sm_settings_emit_u8((uint8_t)SM_SETTINGS_CMD_SET_SHORTCUT_OPTION_KEY, (uint8_t)index) ? YES : NO;
        });
        sm_b_anchor(v, @"option-key", optRow);
    }

    if (m.secureInputLabel.length > 0) {
        BOOL pauses = m.secureInputPauses;
        NSRect row = sm_b_row(v, SM_DS_DESC_ROW_H);
        NSString *app = m.secureInputLabel;
        CGFloat bw = fmin(sm_settings_badge_w(@"lock.fill", app), fmax(row.size.width * 0.42, 80.0));
        sm_b_row_text(v, row, @"lock.shield", @"Secure Input is on",
            pauses ? @"Shortcuts pause until it turns off" : @"Active during Secure Input",
            pauses ? SmSettingsInkWarning : SmSettingsInkSecondary, bw + 12.0);
        NSRect badge = sm_b_trailing(row, bw, SM_DS_BADGE_H);
        [v addNode:badge draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            SmSettingsPalette pal = pv.pal;
            sm_settings_draw_badge(ctx, badge, @"lock.fill", app, pauses ? pal.warning : pal.label_secondary,
                pauses ? pal.warning_surface : pal.tonal, pauses ? pal.warning_border : sm_settings_alpha(pal.row_sep, 0.0));
        }];
        sm_b_anchor(v, @"secure-input", row);
    }

    if ([m hasFlag1:SM_SETTINGS_F1_PREV_SHORTCUTS]) {
        /* The saved [shortcuts] table failed to register and rolled back. */
        NSRect row = sm_b_row(v, SM_DS_DESC_ROW_H);
        NSString *running = m.runningModifier.length > 0
            ? [sm_modifier_glyphs(sm_parse_modifier(m.runningModifier)) componentsJoinedByString:@""] : @"";
        NSString *sub = running.length > 0
            ? [NSString stringWithFormat:@"These rows show config.toml, which wasn't applied · Still runs %@", running]
            : @"These rows show config.toml, which wasn't applied";
        sm_b_row_text(v, row, @"exclamationmark.arrow.circlepath", @"Shortcuts in config.toml weren't applied", sub,
            SmSettingsInkWarning, 0.0);
    }

    if ([m hasFlag1:SM_SETTINGS_F1_CUSTOM_SHORTCUTS]) {
        NSRect row = sm_b_row(v, SM_DS_DESC_ROW_H);
        CGFloat bw = sm_b_row_buttons(v, row, @"shortcuts.reset", @[ @"Reset" ], @[ @"" ], SmSettingsButtonStandard,
            ^(SmSettingsPaneView *pv, NSInteger index) {
                SM_SETTINGS_UNUSED(pv);
                SM_SETTINGS_UNUSED(index);
                (void)sm_settings_emit((uint8_t)SM_SETTINGS_CMD_RESET_SHORTCUTS);
            });
        sm_b_row_text(v, row, @"arrow.counterclockwise", @"Reset to defaults", @"Removes custom bindings from config.toml",
            SmSettingsInkSecondary, bw + 12.0);
        sm_b_anchor(v, @"reset-shortcuts", row);
    }
    sm_b_end_card(v);
}

static void sm_build_trackpad_card(SmSettingsPaneView *v) {
    SmSettingsModel *m = v.model;
    BOOL swipe = [m hasFlag1:SM_SETTINGS_F1_TRACKPAD_SWIPE];
    NSInteger mode = !swipe ? 0 : (m.swipeFingers == 3 ? 1 : 2);
    NSInteger shown = (NSInteger)llround([v optimisticValueForKey:@"shortcuts.swipe" fallback:(double)mode]);

    sm_b_begin_card(v, @"Trackpad");
    NSArray<NSString *> *labels = @[ @"Off", @"3 fingers", @"4 fingers" ];
    NSRect row = sm_b_row(v, SM_DS_ROW_H);
    sm_b_row_text(v, row, @"hand.draw", @"Workspace swipe", nil, SmSettingsInkSecondary, sm_settings_segmented_w(labels, SmSettingsSegmentRegular) + 12.0);
    sm_b_segmented(v, row, @"shortcuts.swipe", labels, mode, ^BOOL(SmSettingsPaneView *pv, NSInteger index) {
        SM_SETTINGS_UNUSED(pv);
        return sm_settings_emit_u8((uint8_t)SM_SETTINGS_CMD_SET_SWIPE_MODE, (uint8_t)index) ? YES : NO;
    });
    sm_b_anchor(v, @"trackpad-swipe", row);

    NSArray<NSString *> *dist = @[ @"Short", @"Normal", @"Long" ];
    NSInteger selected = -1;
    for (NSInteger i = 0; i < 3; i++) {
        if (m.swipeThreshold == kSmSwipeDistances[i]) {
            selected = i;
        }
    }
    NSString *distSub = selected < 0 ? [NSString stringWithFormat:@"Custom: %u%% in config.toml", m.swipeThreshold] : nil;
    NSRect drow = sm_b_disclose_begin(v, @"dis.shortcuts.distance", shown != 0,
        distSub != nil ? SM_DS_DESC_ROW_H : SM_DS_ROW_H);
    if (!NSIsEmptyRect(drow)) {
        sm_b_row_text(v, drow, @"arrow.left.and.right", @"Swipe distance", distSub, SmSettingsInkTertiary,
            sm_settings_segmented_w(dist, SmSettingsSegmentRegular) + 12.0);
        sm_b_segmented(v, drow, @"shortcuts.distance", dist, selected, ^BOOL(SmSettingsPaneView *pv, NSInteger index) {
            SM_SETTINGS_UNUSED(pv);
            if (index < 0 || index >= 3) {
                return NO;
            }
            return sm_settings_emit_u8((uint8_t)SM_SETTINGS_CMD_SET_SWIPE_THRESHOLD, kSmSwipeDistances[index]) ? YES : NO;
        });
        sm_b_anchor(v, @"swipe-distance", drow);
    }
    sm_b_disclose_end(v);
    sm_b_end_card(v);
}

static void sm_shortcut_row_menu(SmSettingsPaneView *v, SmSettingsShortcut *sc, NSRect anchor) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:sc.title];
    NSString *command = [sc.command copy];
    [menu addItem:sm_settings_menu_item(@"Record shortcut", ^(SmSettingsPaneView *pv) {
        [pv startRecording:command];
    }, v)];
    if (sc.keycaps.count > 0) {
        [menu addItem:sm_settings_menu_item(@"Clear shortcut", ^(SmSettingsPaneView *pv) {
            SM_SETTINGS_UNUSED(pv);
            SmBuf b;
            sm_settings_build_str(&b, (uint8_t)SM_SETTINGS_CMD_UNBIND_SHORTCUT, command);
            (void)sm_settings_buf_send(&b);
        }, v)];
    }
    [v popUpMenu:menu inRect:anchor];
}

static void sm_build_shortcut_row(SmSettingsPaneView *v, SmSettingsShortcut *sc) {
    NSString *command = sc.command;
    BOOL recordable = sc.recordable && command.length > 0;
    BOOL recording = recordable && v.recordingCommand != nil && [v.recordingCommand isEqualToString:command];
    BOOL refused = recordable && v.refusalCommand != nil && [v.refusalCommand isEqualToString:command]
        && v.refusalMessage.length > 0;
    BOOL saved = recordable && v.savedCommand != nil && [v.savedCommand isEqualToString:command];

    NSString *sub = sc.subtitle;
    SmSettingsInk ink = SmSettingsInkSecondary;
    if (refused) {
        sub = v.refusalMessage;
        ink = SmSettingsInkDanger;
    } else if (recording) {
        sub = @"Esc cancels · ⌫ clears";
        ink = SmSettingsInkAccent;
    } else if (sc.isPausedSecure && v.model.secureInputLabel.length > 0) {
        /* Only while Secure Input is actually on. */
        sub = @"Paused while Secure Input is on";
        ink = SmSettingsInkWarning;
    }
    NSRect row = sm_b_row(v, sub.length > 0 ? SM_DS_DESC_ROW_H : SM_DS_ROW_H);
    NSString *rowKey = [@"rec.row." stringByAppendingString:command.length > 0 ? command : sc.title];

    CGFloat right = NSMaxX(row) - SM_DS_ROW_PX;
    CGFloat trailing = 0.0;
    NSArray<NSString *> *caps = [sc.keycaps copy];

    if (recordable) {
        sm_b_hover(v, row, rowKey);
        /* Row hit first: the cancel button added below stays above it. */
        SmSettingsShortcut *entry = sc;
        NSString *cmd = [command copy];
        SmSettingsHit *hit = [v addHit:row key:rowKey click:^(SmSettingsPaneView *pv) {
            if (pv.recordingCommand != nil && [pv.recordingCommand isEqualToString:cmd]) {
                return;
            }
            [pv startRecording:cmd];
        }];
        hit.rightClick = ^(SmSettingsPaneView *pv) {
            NSPoint p = pv.pointer;
            sm_shortcut_row_menu(pv, entry, NSMakeRect(p.x, p.y - 4.0, 1.0, 1.0));
        };
        sm_b_anchor(v, [@"shortcut." stringByAppendingString:command], row);
    }
    if (recording) {
        NSRect cancel = NSMakeRect(right - 20.0, NSMidY(row) - 12.0, 24.0, 24.0);
        right = cancel.origin.x - 6.0;
        NSArray<NSString *> *held = sm_flags_glyphs(v.heldModifiers);
        NSString *prompt = @"Press shortcut\u2026";
        NSFont *font = sm_settings_font(12.0, NSFontWeightMedium);
        CGFloat heldW = held.count > 0 ? sm_settings_keycaps_w(held, SmSettingsKeycapMini) + 7.0 : 0.0;
        CGFloat pillW = ceil(sm_draw_text_width(prompt, font)) + 26.0 + heldW;
        NSRect pill = NSMakeRect(right - pillW, NSMidY(row) - 13.0, pillW, 26.0);
        /* The row takes a flat accent wash; only the capsule breathes. Both go below the
         * cancel button, which draws (and hits) above them. */
        [v addNode:row draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            SmSettingsPalette pal = pv.pal;
            CGFloat pulse = [pv recordPulse];
            CGFloat radius = pill.size.height / 2.0;
            sm_settings_fill_round(ctx, NSInsetRect(row, SM_DS_HOVER_INSET, SM_DS_HOVER_INSET), SM_DS_R_CARD - SM_DS_HOVER_INSET,
                sm_settings_alpha(pal.accent, pal.is_light ? 0.07 : 0.10));
            CGFloat grow = 1.5 + 2.0 * pulse;
            sm_settings_stroke_inside(ctx, NSInsetRect(pill, -grow, -grow), radius + grow, grow, sm_settings_alpha(pal.accent, 0.12 + 0.18 * pulse));
            sm_settings_fill_round(ctx, pill, radius, pal.field_bg);
            sm_settings_stroke_inside(ctx, pill, radius, 1.0, pal.accent);
            CGFloat tx = pill.origin.x + 13.0;
            if (held.count > 0) {
                sm_settings_draw_keycaps(ctx, held, tx + heldW - 7.0, NSMidY(pill), SmSettingsKeycapMini, pal, pv.shadowScale);
                tx += heldW;
            }
            sm_settings_text(prompt, font, held.count > 0 ? pal.label_tertiary : pal.accent_ink,
                NSMakeRect(tx, pill.origin.y, NSMaxX(pill) - tx - 8.0, pill.size.height), SmSettingsAlignLeft);
        }];
        sm_b_button(v, cancel, [@"rec.cancel." stringByAppendingString:command], @"xmark", @"", SmSettingsButtonQuiet,
            ^(SmSettingsPaneView *pv) {
                [pv stopRecordingAndNotify:YES];
            });
        right -= pillW;
        trailing = NSMaxX(row) - SM_DS_ROW_PX - right;
    } else if (caps.count > 0) {
        CGFloat capsW = sm_settings_keycaps_w(caps, SmSettingsKeycapRow);
        CGFloat capsRight = right;
        CGFloat cy = NSMidY(row);
        [v addNode:NSMakeRect(capsRight - capsW - 4.0, cy - 14.0, capsW + 8.0, 28.0) draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            sm_settings_draw_keycaps(ctx, caps, capsRight, cy, SmSettingsKeycapRow, pv.pal, pv.shadowScale);
        }];
        right -= capsW;
        trailing = capsW;
    } else {
        NSFont *font = sm_settings_font(12.0, NSFontWeightRegular);
        CGFloat w = sm_draw_text_width(@"Not set", font);
        NSRect box = NSMakeRect(right - w, row.origin.y, w, row.size.height);
        [v addNode:box draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            SM_SETTINGS_UNUSED(ctx);
            sm_settings_text(@"Not set", font, pv.pal.label_tertiary, box, SmSettingsAlignRight);
        }];
        right -= w;
        trailing = w;
    }
    if (saved && !recording) {
        NSRect check = NSMakeRect(right - 8.0 - 16.0, NSMidY(row) - 8.0, 16.0, 16.0);
        [v addNode:check draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            sm_settings_symbol(ctx, @"checkmark.circle.fill", check, 13.0, NSFontWeightSemibold, pv.pal.status_ok);
        }];
        trailing += 24.0;
    }
    sm_b_row_text(v, row, nil, sc.title, sub, ink, trailing + 12.0);
}

void sm_settings_build_shortcuts(SmSettingsPaneView *v) {
    SmSettingsModel *m = v.model;
    sm_build_modifier_card(v);
    sm_build_trackpad_card(v);
    NSArray<NSString *> *titles = @[ @"Switch & move", @"Tiling & windows" ];
    NSArray<NSString *> *slugs = @[ @"shortcuts-switch", @"shortcuts-tiling" ];
    for (uint8_t section = 0; section < 2; section++) {
        NSMutableArray<SmSettingsShortcut *> *rows = [[NSMutableArray alloc] init];
        for (SmSettingsShortcut *sc in m.shortcuts) {
            if (sc.section == section) {
                [rows addObject:sc];
            }
        }
        if (rows.count == 0) {
            continue;
        }
        CGFloat top = sm_b_begin_card(v, titles[section]);
        v.separatorInset = SM_DS_ROW_PX;
        sm_b_anchor(v, slugs[section], NSMakeRect(v.columnX, top, v.columnW, SM_DS_ROW_H));
        for (SmSettingsShortcut *sc in rows) {
            sm_build_shortcut_row(v, sc);
        }
        sm_b_end_card(v);
    }
}
