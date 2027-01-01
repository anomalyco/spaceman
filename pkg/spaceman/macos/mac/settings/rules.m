/* Rules and Shortcuts panes.
 *
 * Rules: a workspace map (5-column grid of tiles holding routed app icons, straight on
 * the page), drag-and-drop between tiles and the Floating tray, per-rule context menus,
 * and the Floating by default card. Rule matchers come only from user-authored
 * `config.toml` `[[rules]]` entries carried in `SM_WIRE_SETTINGS`.
 *
 * Shortcuts: the workspace modifier card with Secure Input and previous-shortcut notices,
 * trackpad swipe settings, and click-to-record rows driven by the pane view's local key
 * monitor.
 */
#include "settings/shared.h"
#include "spaceman_mac_test.h"

#include <math.h>
#include <string.h>

#define SM_RULES_TILE_H     84.0
#define SM_RULES_TILE_GAP   10.0
#define SM_RULES_TILE_PAD   12.0
#define SM_RULES_ZONE_PAD   12.0
#define SM_RULES_CHIP_H     28.0

static const uint8_t kSmSwipeDistances[3] = { 6u, 15u, 25u };

/* ------------------------------------------------------------------------- */
/* Rule helpers                                                              */
/* ------------------------------------------------------------------------- */

NSString *sm_settings_rule_app_name(SmSettingsRule *rule) {
    if (rule.bundleId.length > 0) {
        return sm_settings_app_name(rule.bundleId);
    }
    if (rule.exactTitle.length > 0) {
        return [NSString stringWithFormat:@"“%@”", rule.exactTitle];
    }
    if (rule.titleContains.length > 0) {
        return [NSString stringWithFormat:@"Title contains “%@”", rule.titleContains];
    }
    return @"Rule";
}

static BOOL sm_rule_is_filtered(SmSettingsRule *rule) {
    return rule.titleContains.length > 0 || rule.exactTitle.length > 0;
}

static NSString *sm_rule_tooltip(SmSettingsRule *rule) {
    NSString *name = rule.bundleId.length > 0 ? sm_settings_app_name(rule.bundleId) : @"Window rule";
    if (rule.exactTitle.length > 0) {
        return [NSString stringWithFormat:@"%@ · title is “%@”", name, rule.exactTitle];
    }
    if (rule.titleContains.length > 0) {
        return [NSString stringWithFormat:@"%@ · title contains “%@”", name, rule.titleContains];
    }
    return name;
}

static SmSettingsRule *sm_rule_for_index(SmSettingsModel *m, NSInteger index) {
    for (SmSettingsRule *rule in m.rules) {
        if ((NSInteger)rule.index == index) {
            return rule;
        }
    }
    return nil;
}

/* True when `bundle` has any rule (app-wide or title-filtered), matching oracle `ruled_apps`. */
static BOOL sm_has_any_rule(SmSettingsModel *m, NSString *bundle) {
    if (bundle.length == 0) {
        return NO;
    }
    for (SmSettingsRule *rule in m.rules) {
        if (rule.bundleId.length > 0 && [rule.bundleId caseInsensitiveCompare:bundle] == NSOrderedSame) {
            return YES;
        }
    }
    return NO;
}

/* `m` must be the snapshot `rule` came from, so Blood's revision check catches edits that
 * raced a `config.toml` change. */
static BOOL sm_emit_update_rule(SmSettingsModel *m, SmSettingsRule *rule, uint8_t action, uint8_t ws) {
    SmBuf b;
    sm_settings_build_update_rule(&b, rule.index, m.rulesRevision, nil, action, ws, 1u);
    return sm_settings_buf_send(&b) ? YES : NO;
}

static BOOL sm_emit_add_rule(NSString *bundle, NSString *title_contains, uint8_t action, uint8_t ws) {
    SmBuf b;
    sm_settings_build_add_rule(&b, bundle, title_contains, action, ws);
    return sm_settings_buf_send(&b) ? YES : NO;
}

static BOOL sm_emit_remove_rule(SmSettingsModel *m, SmSettingsRule *rule) {
    SmBuf b;
    sm_settings_build_remove_rule(&b, rule.index, m.rulesRevision);
    return sm_settings_buf_send(&b) ? YES : NO;
}

static NSString *sm_trimmed(NSString *value) {
    NSString *t = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return t != nil ? t : @"";
}

BOOL sm_settings_rules_duplicate(SmSettingsModel *model, SmSettingsRule *rule, NSString *bundle_id, NSString *value) {
    NSString *needle = sm_trimmed(value);
    if (bundle_id.length == 0) {
        return NO;
    }
    /* Keeping an app-wide rule app-wide (or clearing nothing) is not a collision. */
    if (needle.length == 0 && rule != nil && rule.titleContains.length == 0) {
        return NO;
    }
    for (SmSettingsRule *other in model.rules) {
        if ((rule != nil && other.index == rule.index) || other.bundleId.length == 0) {
            continue;
        }
        if ([other.bundleId caseInsensitiveCompare:bundle_id] != NSOrderedSame || other.exactTitle.length > 0) {
            continue;
        }
        if (needle.length == 0) {
            if (other.titleContains.length == 0) {
                return YES;
            }
        } else if (other.titleContains.length > 0 && [other.titleContains caseInsensitiveCompare:needle] == NSOrderedSame) {
            return YES;
        }
    }
    return NO;
}

static BOOL sm_settings_rules_build_commit_filter(
    SmBuf *b, SmSettingsModel *model, SmSettingsRule *rule, NSString *value, BOOL *out_has_action
) {
    *out_has_action = NO;
    if (rule == nil || rule.exactTitle.length > 0) {
        return YES;
    }
    NSString *trimmed = sm_trimmed(value);
    NSString *existing = rule.titleContains != nil ? rule.titleContains : @"";
    if ([trimmed isEqualToString:existing]) {
        return YES;
    }
    sm_settings_build_update_rule(
        b, rule.index, model.rulesRevision, trimmed.length > 0 ? trimmed : nil,
        rule.action, rule.workspace, 0u
    );
    *out_has_action = YES;
    return YES;
}

BOOL sm_settings_rules_commit_filter(SmSettingsModel *model, SmSettingsRule *rule, NSString *value) {
    SmBuf b;
    memset(&b, 0, sizeof(b));
    BOOL has_action = NO;
    (void)sm_settings_rules_build_commit_filter(&b, model, rule, value, &has_action);
    if (!has_action) {
        return YES;
    }
    return sm_settings_buf_send(&b) ? YES : NO;
}

static BOOL sm_settings_rules_build_add_filtered(
    SmBuf *b, NSString *bundle_id, NSString *value, uint8_t action, uint8_t workspace
) {
    if (bundle_id.length == 0) {
        return NO;
    }
    NSString *trimmed = sm_trimmed(value);
    sm_settings_build_add_rule(b, bundle_id, trimmed.length > 0 ? trimmed : nil, action, workspace);
    return YES;
}

BOOL sm_settings_rules_add_filtered(NSString *bundle_id, NSString *value, uint8_t action, uint8_t workspace) {
    SmBuf b;
    memset(&b, 0, sizeof(b));
    if (!sm_settings_rules_build_add_filtered(&b, bundle_id, value, action, workspace)) {
        return NO;
    }
    return sm_settings_buf_send(&b) ? YES : NO;
}

static SmSettingsRule *sm_rules_test_read_rule(SmReader *r, bool *ok) {
    SmSettingsRule *rule = [[SmSettingsRule alloc] init];
    rule.index = sm_read_u32_ok(r, ok);
    rule.bundleId = sm_read_opt_nsstring_ok(r, ok);
    rule.exactTitle = sm_read_opt_nsstring_ok(r, ok);
    rule.titleContains = sm_read_opt_nsstring_ok(r, ok);
    rule.action = sm_read_u8_ok(r, ok);
    rule.workspace = sm_read_u8_ok(r, ok);
    return rule;
}

static int32_t sm_rules_test_copy_action(SmBuf *b, uint8_t *out, uint64_t out_cap, uint64_t *out_len) {
    if (b->oom || b->len == 0u || b->len > SM_EVENT_MAX_PAYLOAD) {
        sm_buf_free(b);
        return SM_ERR_FAILED;
    }
    if (out_len != NULL) {
        *out_len = (uint64_t)b->len;
    }
    if (out == NULL || out_cap < (uint64_t)b->len) {
        sm_buf_free(b);
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (b->data != NULL && b->len > 0u) {
        memcpy(out, b->data, b->len);
    }
    sm_buf_free(b);
    return 1;
}

SM_TEST_HOOK int32_t spaceman_mac_test_settings_rules(
    uint8_t mode,
    const uint8_t *payload, uint64_t payload_len,
    uint8_t *out, uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len != NULL) {
        *out_len = 0u;
    }
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmReader r;
        sm_reader_init(&r, payload, (size_t)payload_len);
        bool ok = true;
        if (mode == 0u) {
            uint16_t count = sm_read_u16_ok(&r, &ok);
            if (!ok || count > SM_SETTINGS_MAX_RULES) {
                return SM_ERR_INVALID;
            }
            NSMutableArray<SmSettingsRule *> *rules = [[NSMutableArray alloc] initWithCapacity:count];
            for (uint16_t i = 0u; ok && i < count; i++) {
                [rules addObject:sm_rules_test_read_rule(&r, &ok)];
            }
            bool has_editing = sm_read_bool_ok(&r, &ok);
            SmSettingsRule *editing = nil;
            if (ok && has_editing) {
                uint32_t editing_index = sm_read_u32_ok(&r, &ok);
                if (ok) {
                    for (SmSettingsRule *cand in rules) {
                        if (cand.index == editing_index) {
                            editing = cand;
                            break;
                        }
                    }
                    if (editing == nil) {
                        ok = false;
                    }
                }
            }
            NSString *bundle_id = sm_read_opt_nsstring_ok(&r, &ok);
            NSString *value = sm_read_nsstring_ok(&r, &ok);
            if (!ok || sm_reader_remaining(&r) != 0u) {
                return SM_ERR_INVALID;
            }
            SmSettingsModel *model = [[SmSettingsModel alloc] init];
            model.rules = rules;
            return sm_settings_rules_duplicate(model, editing, bundle_id, value) ? 1 : 0;
        }
        if (mode == 1u) {
            uint64_t revision = sm_read_u64_ok(&r, &ok);
            bool has_rule = sm_read_bool_ok(&r, &ok);
            SmSettingsRule *rule = (ok && has_rule) ? sm_rules_test_read_rule(&r, &ok) : nil;
            NSString *value = sm_read_nsstring_ok(&r, &ok);
            if (!ok || sm_reader_remaining(&r) != 0u) {
                return SM_ERR_INVALID;
            }
            SmSettingsModel *model = [[SmSettingsModel alloc] init];
            model.rulesRevision = revision;
            SmBuf b;
            memset(&b, 0, sizeof(b));
            BOOL has_action = NO;
            (void)sm_settings_rules_build_commit_filter(&b, model, rule, value, &has_action);
            if (!has_action) {
                return 0;
            }
            return sm_rules_test_copy_action(&b, out, out_cap, out_len);
        }
        if (mode == 2u) {
            NSString *bundle_id = sm_read_nsstring_ok(&r, &ok);
            NSString *value = sm_read_nsstring_ok(&r, &ok);
            uint8_t action = sm_read_u8_ok(&r, &ok);
            uint8_t workspace = sm_read_u8_ok(&r, &ok);
            if (!ok || sm_reader_remaining(&r) != 0u) {
                return SM_ERR_INVALID;
            }
            SmBuf b;
            memset(&b, 0, sizeof(b));
            if (!sm_settings_rules_build_add_filtered(&b, bundle_id, value, action, workspace)) {
                return 0;
            }
            return sm_rules_test_copy_action(&b, out, out_cap, out_len);
        }
        return SM_ERR_INVALID;
    }
}

/* `fg` flattened over the opaque `bg`. */
static SmDrawColor sm_flatten(SmDrawColor fg, SmDrawColor bg) {
    CGFloat t = fg.a;
    fg.a = 1.0;
    return sm_draw_mix(bg, fg, t);
}

/* `backing` is the opaque color behind the icon: it cuts the filter dot out of the artwork. */
static void sm_draw_rule_icon(
    CGContextRef ctx, SmSettingsRule *rule, NSRect r, SmSettingsPalette pal, SmDrawColor backing, CGFloat alpha
) {
    if (rule.bundleId.length > 0) {
        sm_settings_draw_bundle_icon(ctx, rule.bundleId, r, pal, alpha);
    } else {
        NSRect body = NSInsetRect(r, r.size.width * SM_DS_ICON_MARGIN, r.size.width * SM_DS_ICON_MARGIN);
        CGFloat radius = body.size.width * 0.2237;
        sm_settings_gradient_round(ctx, body, radius, sm_settings_alpha(pal.button_top, alpha), sm_settings_alpha(pal.button_bottom, alpha));
        sm_settings_rim(ctx, body, radius, sm_settings_alpha(pal.bezel_rim_top, alpha), sm_settings_alpha(pal.bezel_rim_bottom, alpha));
        sm_settings_symbol(ctx, @"textformat", NSInsetRect(body, 2.0, 2.0), body.size.width * 0.5, NSFontWeightSemibold,
            sm_settings_alpha(pal.label_secondary, alpha));
    }
    if (sm_rule_is_filtered(rule)) {
        CGFloat d = fmax(round(r.size.width * 0.27), 5.0);
        CGFloat cx = NSMaxX(r) - d * 0.45;
        CGFloat cy = r.origin.y + d * 0.45;
        sm_settings_dot(ctx, cx, cy, d + 3.0, sm_settings_alpha(backing, alpha));
        sm_settings_dot(ctx, cx, cy, d, sm_settings_alpha(pal.accent, alpha));
    }
}

/* ------------------------------------------------------------------------- */
/* Menus                                                                     */
/* ------------------------------------------------------------------------- */

/* Every action pairs `rule` with `m`, the snapshot it came from (never a newer model). */
static NSMenu *sm_build_rule_menu(SmSettingsPaneView *v, SmSettingsModel *m, SmSettingsRule *rule) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Rule"];
    [menu addItem:sm_settings_menu_header(sm_rule_tooltip(rule))];
    if (rule.bundleId.length > 0 && rule.exactTitle.length == 0) {
        NSString *title = rule.titleContains.length > 0 ? @"Edit title filter…" : @"Title contains…";
        [menu addItem:sm_settings_menu_item(title, ^(SmSettingsPaneView *pv) {
            [pv.root openFilterForRule:rule];
        }, v)];
    }
    if (rule.action == SM_SETTINGS_RULE_FLOAT) {
        [menu addItem:sm_settings_menu_item(@"Pin on all workspaces", ^(SmSettingsPaneView *pv) {
            SM_SETTINGS_UNUSED(pv);
            (void)sm_emit_update_rule(m, rule, (uint8_t)SM_SETTINGS_RULE_PIN, 0u);
        }, v)];
    } else {
        [menu addItem:sm_settings_menu_item(@"Float", ^(SmSettingsPaneView *pv) {
            SM_SETTINGS_UNUSED(pv);
            (void)sm_emit_update_rule(m, rule, (uint8_t)SM_SETTINGS_RULE_FLOAT, 0u);
        }, v)];
    }
    NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Move to workspace"];
    for (SmSettingsWorkspace *ws in m.workspaces) {
        if (rule.action == SM_SETTINGS_RULE_ROUTE && ws.raw == rule.workspace) {
            continue;
        }
        uint8_t raw = ws.raw;
        [sub addItem:sm_settings_menu_item([NSString stringWithFormat:@"Workspace %@", ws.label], ^(SmSettingsPaneView *pv) {
            SM_SETTINGS_UNUSED(pv);
            (void)sm_emit_update_rule(m, rule, (uint8_t)SM_SETTINGS_RULE_ROUTE, raw);
        }, v)];
    }
    if (sub.numberOfItems > 0) {
        NSMenuItem *moveItem = [[NSMenuItem alloc] initWithTitle:@"Move to workspace" action:NULL keyEquivalent:@""];
        moveItem.submenu = sub;
        [menu addItem:moveItem];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:sm_settings_menu_item(@"Remove rule", ^(SmSettingsPaneView *pv) {
        SM_SETTINGS_UNUSED(pv);
        (void)sm_emit_remove_rule(m, rule);
    }, v)];
    return menu;
}

static void sm_rule_context_menu(SmSettingsPaneView *v, SmSettingsModel *m, SmSettingsRule *rule, NSRect anchor) {
    [v popUpMenu:sm_build_rule_menu(v, m, rule) inRect:anchor];
}

static void sm_rules_overflow_menu(
    SmSettingsPaneView *v, SmSettingsModel *m, NSString *ws_label, NSArray<SmSettingsRule *> *overflow, NSRect anchor
) {
    if (overflow.count == 0 || v.model.rulesRevision != m.rulesRevision) {
        return;
    }
    NSString *header = [NSString stringWithFormat:@"Workspace %@ · %lu more", ws_label, (unsigned long)overflow.count];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:header];
    [menu addItem:sm_settings_menu_header(header)];
    for (SmSettingsRule *rule in overflow) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:sm_rule_tooltip(rule) action:NULL keyEquivalent:@""];
        item.image = sm_settings_menu_icon(rule.bundleId);
        item.submenu = sm_build_rule_menu(v, m, rule);
        [menu addItem:item];
    }
    [v popUpMenu:menu inRect:anchor];
}

static NSString *sm_rules_overflow_tooltip(NSArray<SmSettingsRule *> *overflow) {
    NSMutableArray<NSString *> *names = [[NSMutableArray alloc] init];
    NSUInteger cap = MIN(overflow.count, (NSUInteger)8);
    for (NSUInteger i = 0; i < cap; i++) {
        [names addObject:sm_settings_rule_app_name(overflow[i])];
    }
    if (overflow.count > cap) {
        [names addObject:[NSString stringWithFormat:@"+%lu more", (unsigned long)(overflow.count - cap)]];
    }
    return [names componentsJoinedByString:@", "];
}

/* Running apps menu: `ws == 0` floats the pick, otherwise routes it to `ws`. */
static void sm_rules_add_menu(SmSettingsPaneView *v, uint8_t ws, NSRect anchor) {
    SmSettingsModel *m = v.model;
    NSString *header = ws == 0 ? @"Float an app"
                               : [NSString stringWithFormat:@"Add to Workspace %@", [m labelForWorkspace:ws]];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:header];
    [menu addItem:sm_settings_menu_header(header)];
    NSArray<NSRunningApplication *> *apps = [v runningRegularApps];
    for (NSRunningApplication *app in apps) {
        NSString *bundle = [app.bundleIdentifier copy];
        BOOL ruled = sm_has_any_rule(m, bundle);
        NSString *name = app.localizedName.length > 0 ? app.localizedName : sm_settings_app_name(bundle);
        NSString *title = ruled ? [name stringByAppendingString:@"…"] : name;
        uint8_t action = ws == 0 ? (uint8_t)SM_SETTINGS_RULE_FLOAT : (uint8_t)SM_SETTINGS_RULE_ROUTE;
        NSMenuItem *item = sm_settings_menu_item(title, ^(SmSettingsPaneView *pv) {
            if (sm_has_any_rule(pv.model, bundle)) {
                /* Already has a rule: ask which windows this rule covers. */
                [pv.root openFilterToAddBundle:bundle action:action workspace:ws];
            } else {
                (void)sm_emit_add_rule(bundle, nil, action, ws);
            }
        }, v);
        item.image = sm_settings_menu_icon(bundle);
        if (ruled) {
            item.toolTip = @"Adds a rule for windows whose title contains some text";
        }
        [menu addItem:item];
    }
    if (apps.count == 0) {
        [menu addItem:sm_settings_menu_header(@"No apps running")];
    }
    [v popUpMenu:menu inRect:anchor];
}

/* ------------------------------------------------------------------------- */
/* Drag & drop                                                               */
/* ------------------------------------------------------------------------- */

static NSInteger sm_rules_drop_at(SmSettingsPaneView *v, NSPoint p) {
    for (NSNumber *key in v.dropRects) {
        if (NSMouseInRect(p, v.dropRects[key].rectValue, YES)) {
            return key.integerValue;
        }
    }
    return -1;
}

static SmSettingsDragBlock sm_rule_drag_block(SmSettingsModel *model, SmSettingsRule *rule, NSRect anchor) {
    NSInteger index = (NSInteger)rule.index;
    return ^(SmSettingsPaneView *pv, NSPoint p, NSInteger phase) {
        if (phase == 0) {
            pv.dragRule = index;
            pv.dragOrigin = p;
            pv.dragPoint = p;
            pv.dragging = NO;
            pv.dropTarget = -1;
            return;
        }
        if (phase == 1) {
            if (!pv.dragging && hypot(p.x - pv.dragOrigin.x, p.y - pv.dragOrigin.y) > SM_DS_DRAG_SLOP) {
                pv.dragging = YES;
            }
            if (pv.dragging) {
                pv.dragPoint = p;
                pv.dropTarget = sm_rules_drop_at(pv, p);
                NSEvent *currentEvent = [NSApp currentEvent];
                if (currentEvent != nil) {
                    [pv autoscroll:currentEvent];
                }
                [pv setNeedsDisplay:YES];
            }
            return;
        }
        BOOL wasDragging = pv.dragging;
        NSInteger target = pv.dropTarget;
        pv.dragging = NO;
        pv.dragRule = -1;
        pv.dropTarget = -1;
        [pv setNeedsDisplay:YES];
        if (phase == 3) {
            return;
        }
        SmSettingsModel *m = model;
        SmSettingsRule *current = sm_rule_for_index(m, index);
        if (current == nil) {
            return;
        }
        if (!wasDragging) {
            /* A model adopted on release may have renumbered the rules: no menu for a stale snapshot. */
            if (pv.model.rulesRevision != m.rulesRevision) {
                return;
            }
            sm_rule_context_menu(pv, m, current, anchor);
            return;
        }
        if (target == SM_SETTINGS_DROP_FLOATING) {
            /* Only routed rules become floating; Pin / Ignore / Tile chips dropped back on
             * their own card stay as they are. */
            if (current.action == SM_SETTINGS_RULE_ROUTE) {
                (void)sm_emit_update_rule(m, current, (uint8_t)SM_SETTINGS_RULE_FLOAT, 0u);
            }
        } else if (target > 0 && target <= (NSInteger)SM_WORKSPACE_MAX) {
            if (current.action != SM_SETTINGS_RULE_ROUTE || current.workspace != (uint8_t)target) {
                (void)sm_emit_update_rule(m, current, (uint8_t)SM_SETTINGS_RULE_ROUTE, (uint8_t)target);
            }
        }
    };
}

void sm_settings_rules_draw_drag(SmSettingsPaneView *v, CGContextRef ctx) {
    if (!v.dragging || v.dragRule < 0) {
        return;
    }
    SmSettingsRule *rule = sm_rule_for_index(v.model, v.dragRule);
    if (rule == nil) {
        return;
    }
    CGFloat size = 32.0;
    NSRect r = NSMakeRect(v.dragPoint.x - size / 2.0, v.dragPoint.y - size / 2.0 - 2.0, size, size);
    sm_settings_glow(ctx, NSInsetRect(r, 3.0, 3.0), 6.0, 5.0, 12.0, sm_draw_black(0.40), v.shadowScale);
    sm_draw_rule_icon(ctx, rule, r, v.pal, v.pal.page_bg, 1.0);
}

static void sm_register_rule_hit(SmSettingsPaneView *v, SmSettingsRule *rule, NSRect r) {
    NSString *key = [NSString stringWithFormat:@"rule.%u", rule.index];
    SmSettingsHit *hit = [v addHit:r key:key click:nil];
    SmSettingsModel *model = v.model;
    hit.drag = sm_rule_drag_block(model, rule, r);
    hit.tooltip = sm_rule_tooltip(rule);
    hit.rightClick = ^(SmSettingsPaneView *pv) {
        sm_rule_context_menu(pv, model, rule, r);
    };
}

/* ------------------------------------------------------------------------- */
/* Rules pane                                                                */
/* ------------------------------------------------------------------------- */

/* How one tile packs its app icons. */
typedef struct SmTileIcons {
    CGFloat size;
    CGFloat gap;
    CGFloat top;
    NSUInteger per_row;
    NSUInteger shown; /* icons drawn; the rest fold into a "+N" chip in the next slot */
} SmTileIcons;

/* Packs icons so their artwork, not its transparent border, meets the tile's padding. */
static SmTileIcons sm_tile_pack(NSUInteger count, CGFloat inner_w, CGFloat size, CGFloat gap, NSUInteger max_rows) {
    SmTileIcons icons = { size, gap, 0.0, 1u, count };
    CGFloat border = size * SM_DS_ICON_MARGIN;
    icons.per_row = (NSUInteger)fmax(1.0, floor((inner_w + border * 2.0 + gap + 0.01) / (size + gap)));
    NSUInteger slots = icons.per_row * max_rows;
    if (count > slots) {
        icons.shown = slots - 1u;
    }
    NSUInteger rows = MAX((MIN(count, slots) + icons.per_row - 1u) / icons.per_row, (NSUInteger)1);
    CGFloat top = SM_RULES_TILE_H - SM_RULES_TILE_PAD + border - (size + gap) * (CGFloat)rows + gap;
    icons.top = floor(top * 2.0) / 2.0;
    return icons;
}

/* Large icons while they fit one row, then up to two rows of smaller ones. */
static SmTileIcons sm_tile_icons(NSUInteger count, CGFloat inner_w) {
    SmTileIcons large = sm_tile_pack(count, inner_w, 28.0, 2.0, 1u);
    return count <= large.per_row ? large : sm_tile_pack(count, inner_w, 22.0, 0.0, 2u);
}

static NSRect sm_tile_icon_rect(NSRect tile, SmTileIcons icons, NSUInteger slot) {
    CGFloat step = icons.size + icons.gap;
    CGFloat x = tile.origin.x + SM_RULES_TILE_PAD - icons.size * SM_DS_ICON_MARGIN;
    return NSMakeRect(x + step * (CGFloat)(slot % icons.per_row), tile.origin.y + icons.top + step * (CGFloat)(slot / icons.per_row),
        icons.size, icons.size);
}

static NSFont *sm_tile_overflow_font(NSString *extra) {
    return sm_settings_tabular_font(extra.length >= 3 ? 8.0 : 9.5, NSFontWeightSemibold);
}

static NSRect sm_tile_overflow_rect(NSRect tile, SmTileIcons icons, NSUInteger slot, NSString *extra) {
    CGFloat border = icons.size * SM_DS_ICON_MARGIN;
    NSRect chip = NSInsetRect(sm_tile_icon_rect(tile, icons, slot), border, border);
    CGFloat needW = ceil(sm_draw_text_width(extra, sm_tile_overflow_font(extra))) + 4.0;
    CGFloat maxW = fmax(chip.size.width, NSMaxX(tile) - 6.0 - chip.origin.x);
    chip.size.width = fmin(fmax(chip.size.width, needW), maxW);
    return chip;
}

static void sm_build_workspace_map(SmSettingsPaneView *v) {
    SmSettingsModel *m = v.model;
    NSArray<SmSettingsWorkspace *> *workspaces = m.workspaces;
    if (workspaces.count == 0) {
        return;
    }
    NSUInteger cols = 5;
    NSUInteger rows = (workspaces.count + cols - 1) / cols;
    CGFloat tileW = floor((v.columnW - SM_RULES_TILE_GAP * (CGFloat)(cols - 1)) / (CGFloat)cols);
    CGFloat gridH = SM_RULES_TILE_H * (CGFloat)rows + SM_RULES_TILE_GAP * (CGFloat)(rows - 1);

    NSString *title = @"Apps by workspace";
    CGFloat top = sm_b_begin_card(v, title);
    sm_b_section_caption(v, top, title, @"Drag to move · right-click for options");
    NSRect grid = sm_b_row(v, gridH);
    sm_b_anchor(v, @"rules", NSMakeRect(grid.origin.x, grid.origin.y, grid.size.width, SM_RULES_TILE_H));

    for (NSUInteger i = 0; i < workspaces.count; i++) {
        SmSettingsWorkspace *ws = workspaces[i];
        NSRect tile = NSMakeRect(
            grid.origin.x + (tileW + SM_RULES_TILE_GAP) * (CGFloat)(i % cols),
            grid.origin.y + (SM_RULES_TILE_H + SM_RULES_TILE_GAP) * (CGFloat)(i / cols), tileW, SM_RULES_TILE_H
        );
        uint8_t raw = ws.raw;
        v.dropRects[@(raw)] = [NSValue valueWithRect:tile];
        NSMutableArray<SmSettingsRule *> *routed = [[NSMutableArray alloc] init];
        for (SmSettingsRule *rule in m.rules) {
            if (rule.action == SM_SETTINGS_RULE_ROUTE && rule.workspace == raw) {
                [routed addObject:rule];
            }
        }
        SmTileIcons icons = sm_tile_icons(routed.count, tileW - SM_RULES_TILE_PAD * 2.0);
        NSArray<SmSettingsRule *> *shown = [routed subarrayWithRange:NSMakeRange(0, icons.shown)];
        NSUInteger hidden = routed.count > icons.shown ? routed.count - icons.shown : 0u;
        NSArray<SmSettingsRule *> *overflow = hidden == 0u
            ? nil
            : [routed subarrayWithRange:NSMakeRange(icons.shown, hidden)];
        NSString *extra = hidden == 0u ? nil
            : (hidden > 99u ? @"99+" : [NSString stringWithFormat:@"+%lu", (unsigned long)hidden]);
        NSRect extraChip = extra != nil ? sm_tile_overflow_rect(tile, icons, shown.count, extra) : NSZeroRect;
        NSString *tileKey = [NSString stringWithFormat:@"tile.%u", raw];
        NSString *extraKey = [NSString stringWithFormat:@"tilemore.%u", raw];
        NSString *addKey = [NSString stringWithFormat:@"tileadd.%u", raw];
        NSString *label = ws.label;
        NSString *hint = ws.switchHint;
        BOOL active = ws.isActive;
        NSRect plus = NSMakeRect(NSMaxX(tile) - 27.0, tile.origin.y + 5.0, 22.0, 22.0);

        [v addHit:tile key:tileKey click:nil];
        [v addNode:tile draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            SmSettingsPalette pal = pv.pal;
            BOOL isDrop = pv.dragging && pv.dropTarget == (NSInteger)raw;
            BOOL hovered = [pv pointerIn:tile];
            /* Occupied tiles are raised cards; empty ones stay close to the page. */
            BOOL quiet = shown.count == 0 && !active && !isDrop;
            SmDrawColor fill = quiet ? sm_draw_mix(pal.page_bg, pal.group_bg, 0.45) : pal.group_bg;
            if (active) {
                fill = sm_flatten(sm_settings_alpha(pal.accent, pal.is_light ? 0.07 : 0.13), fill);
            }
            if (isDrop) {
                fill = sm_flatten(sm_settings_alpha(pal.accent, pal.is_light ? 0.12 : 0.20), fill);
            } else if (hovered) {
                fill = sm_flatten(pal.wash_hover, fill);
            }
            if (!quiet) {
                sm_settings_shadow(ctx, tile, SM_DS_R_CARD, 1.0, 3.0, pal.card_shadow, pv.shadowScale);
            }
            sm_settings_fill_round(ctx, tile, SM_DS_R_CARD, fill);
            if (isDrop) {
                sm_settings_stroke_inside(ctx, tile, SM_DS_R_CARD, 1.5, pal.accent);
            } else if (active) {
                sm_settings_rim(ctx, tile, SM_DS_R_CARD, sm_settings_alpha(pal.accent_ink, 0.55), sm_settings_alpha(pal.accent_ink, 0.28));
            } else {
                CGFloat a = quiet ? 0.7 : 1.0;
                sm_settings_rim(ctx, tile, SM_DS_R_CARD, sm_settings_alpha(pal.card_rim_top, a), sm_settings_alpha(pal.card_rim_bottom, a));
            }
            NSFont *numberFont = sm_settings_tabular_font(13.0, NSFontWeightSemibold);
            NSRect head = NSMakeRect(tile.origin.x + SM_RULES_TILE_PAD, tile.origin.y + 7.0, tile.size.width - SM_RULES_TILE_PAD * 2.0, 18.0);
            CGFloat labelMaxW = hovered ? fmax(plus.origin.x - 4.0 - head.origin.x, 0.0) : head.size.width;
            CGFloat labelW = fmin(ceil(sm_draw_text_width(label, numberFont)), labelMaxW);
            sm_settings_text(label, numberFont, active ? pal.accent_ink : (quiet ? pal.label_secondary : pal.label_primary),
                NSMakeRect(head.origin.x, head.origin.y, labelMaxW, head.size.height), SmSettingsAlignLeft);
            CGFloat leftEnd = head.origin.x + labelW;
            if (active && leftEnd + 10.0 <= head.origin.x + labelMaxW) {
                sm_settings_dot(ctx, leftEnd + 7.5, NSMidY(head), 5.0, pal.accent_ink);
                leftEnd += 10.0;
            }
            if (hovered) {
                sm_settings_draw_button(ctx, plus, @"plus", @"", SmSettingsButtonStandard, [pv interact:addKey], pal, pv.shadowScale);
            } else {
                CGFloat hintX = leftEnd + 6.0;
                CGFloat hintW = NSMaxX(head) - hintX;
                if (hintW >= 12.0) {
                    sm_settings_text(hint, sm_settings_tabular_font(11.0, NSFontWeightRegular), pal.label_tertiary,
                        NSMakeRect(hintX, head.origin.y, hintW, head.size.height), SmSettingsAlignRight);
                }
            }
            for (NSUInteger s = 0; s < shown.count; s++) {
                BOOL lifted = pv.dragging && pv.dragRule == (NSInteger)shown[s].index;
                sm_draw_rule_icon(ctx, shown[s], sm_tile_icon_rect(tile, icons, s), pal, fill, lifted ? 0.3 : 1.0);
            }
            if (extra != nil) {
                SmSettingsInteract fx = [pv interact:extraKey];
                SmDrawColor chipFill = sm_flatten(sm_settings_wash(pal, fx), sm_flatten(pal.tonal, fill));
                SmDrawColor chipInk = fx == SmSettingsInteractIdle ? pal.label_secondary : pal.label_primary;
                sm_settings_round(ctx, extraChip, 5.0, chipFill, pal.row_sep);
                sm_settings_text(extra, sm_tile_overflow_font(extra), chipInk, NSInsetRect(extraChip, 1.5, 0.0),
                    SmSettingsAlignCenter);
            }
        }];
        for (NSUInteger s = 0; s < shown.count; s++) {
            sm_register_rule_hit(v, shown[s], sm_tile_icon_rect(tile, icons, s));
        }
        if (overflow != nil) {
            SmSettingsModel *snapshot = m;
            SmSettingsHit *extraHit = [v addHit:NSInsetRect(extraChip, -1.5, -1.5) key:extraKey click:^(SmSettingsPaneView *pv) {
                sm_rules_overflow_menu(pv, snapshot, label, overflow, extraChip);
            }];
            extraHit.rightClick = ^(SmSettingsPaneView *pv) {
                sm_rules_overflow_menu(pv, snapshot, label, overflow, extraChip);
            };
            extraHit.tooltip = sm_rules_overflow_tooltip(overflow);
        }
        SmSettingsHit *addHit = [v addHit:plus key:addKey click:^(SmSettingsPaneView *pv) {
            /* The + only shows on hover: ignore a first-mouse click that lands on it unseen. */
            if (!pv.pointerWasInside) {
                return;
            }
            sm_rules_add_menu(pv, raw, plus);
        }];
        addHit.tooltip = @"Add an app";
    }
    sm_b_end_plain(v);
}

static NSString *sm_rule_tag(SmSettingsRule *rule) {
    switch (rule.action) {
        case SM_SETTINGS_RULE_PIN:
            return @"Pinned";
        case SM_SETTINGS_RULE_IGNORE:
            return @"Ignored";
        default:
            return nil;
    }
}

/* Secondary chip text: the action tag plus the title matcher that tells rules apart. */
static NSString *sm_chip_tag(SmSettingsRule *rule) {
    NSString *tag = sm_rule_tag(rule);
    if (rule.bundleId.length > 0) {
        NSString *matcher = nil;
        if (rule.exactTitle.length > 0) {
            matcher = [NSString stringWithFormat:@"= “%@”", rule.exactTitle];
        } else if (rule.titleContains.length > 0) {
            matcher = [NSString stringWithFormat:@"“%@”", rule.titleContains];
        }
        if (matcher != nil) {
            tag = tag != nil ? [NSString stringWithFormat:@"%@ · %@", tag, matcher] : matcher;
        }
    }
    return tag;
}

#define SM_CHIP_PAD   5.0
#define SM_CHIP_ICON  18.0
#define SM_CHIP_GAP   6.0

/* Recessed tray with a dashed edge; lights up while a dragged app can land in it. */
static void sm_draw_drop_zone(CGContextRef ctx, NSRect box, BOOL lit, SmSettingsPalette pal) {
    SmDrawColor fill = lit ? sm_settings_alpha(pal.accent, pal.is_light ? 0.08 : 0.14) : sm_settings_alpha(pal.control_well, 0.5);
    sm_settings_fill_round(ctx, box, SM_DS_R_CARD, fill);
    CGPathRef path = sm_settings_create_round_path(NSInsetRect(box, 0.5, 0.5), SM_DS_R_CARD - 0.5);
    if (path == NULL) {
        return;
    }
    const CGFloat dash[2] = { 4.0, 3.5 };
    CGContextSaveGState(ctx);
    CGContextSetLineDash(ctx, 0.0, dash, 2);
    CGContextSetLineWidth(ctx, lit ? 1.5 : 1.0);
    sm_draw_set_stroke(ctx, lit ? pal.accent : sm_settings_alpha(pal.row_sep, 1.8));
    CGContextAddPath(ctx, path);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}

static void sm_draw_rule_chip(
    CGContextRef ctx, SmSettingsRule *rule, NSRect f, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    sm_settings_draw_bezel(ctx, f, f.size.height / 2.0, fx, pal, scale);
    NSRect icon = NSMakeRect(f.origin.x + SM_CHIP_PAD, NSMidY(f) - SM_CHIP_ICON / 2.0, SM_CHIP_ICON, SM_CHIP_ICON);
    sm_draw_rule_icon(ctx, rule, icon, pal, sm_draw_mix(pal.button_top, pal.button_bottom, 0.3), 1.0);
    NSString *name = sm_settings_rule_app_name(rule);
    NSFont *font = sm_settings_font(12.0, NSFontWeightMedium);
    CGFloat x = NSMaxX(icon) + SM_CHIP_GAP;
    CGFloat w = fmin(ceil(sm_draw_text_width(name, font)), NSMaxX(f) - 10.0 - x);
    sm_settings_text(name, font, pal.label_primary, NSMakeRect(x, f.origin.y, w + 1.0, f.size.height), SmSettingsAlignLeft);
    x += w + SM_CHIP_GAP;
    NSString *tag = sm_chip_tag(rule);
    NSRect pill = NSMakeRect(x, NSMidY(f) - SM_DS_BADGE_H / 2.0, NSMaxX(f) - SM_CHIP_PAD - x, SM_DS_BADGE_H);
    if (tag.length > 0 && pill.size.width + 0.5 >= fmin(sm_settings_badge_w(nil, tag), 28.0)) {
        sm_settings_draw_badge(ctx, pill, nil, tag, pal.label_secondary, pal.tonal, sm_settings_alpha(pal.row_sep, 0.0));
    }
}

static void sm_build_floating_card(SmSettingsPaneView *v) {
    SmSettingsModel *m = v.model;
    NSMutableArray<SmSettingsRule *> *chips = [[NSMutableArray alloc] init];
    for (SmSettingsRule *rule in m.rules) {
        /* Tiling is the default, so tile rules stay off the map; an app-wide Tile override
         * for a default-float app shows in the Floating by default card below. */
        if (rule.action == SM_SETTINGS_RULE_ROUTE || rule.action == SM_SETTINGS_RULE_TILE) {
            continue;
        }
        [chips addObject:rule];
    }

    CGFloat top = sm_b_begin_card(v, @"Floating");
    CGFloat innerX = v.columnX + SM_RULES_ZONE_PAD;
    CGFloat innerW = v.columnW - SM_RULES_ZONE_PAD * 2.0;
    NSFont *nameFont = sm_settings_font(12.0, NSFontWeightMedium);

    /* Flow layout for chips plus a trailing Add button. */
    NSMutableArray<NSValue *> *frames = [[NSMutableArray alloc] init];
    CGFloat x = innerX;
    CGFloat y = top + SM_RULES_ZONE_PAD;
    for (SmSettingsRule *rule in chips) {
        NSString *tag = sm_chip_tag(rule);
        CGFloat w = SM_CHIP_PAD + SM_CHIP_ICON + SM_CHIP_GAP + ceil(sm_draw_text_width(sm_settings_rule_app_name(rule), nameFont)) + 10.0;
        if (tag.length > 0) {
            /* The tag pill hugs the chip's rounded end. */
            w += SM_CHIP_GAP + sm_settings_badge_w(nil, tag) - 10.0 + SM_CHIP_PAD;
        }
        w = fmin(ceil(w), innerW);
        if (x + w > innerX + innerW + 0.5 && x > innerX) {
            x = innerX;
            y += SM_RULES_CHIP_H + 8.0;
        }
        [frames addObject:[NSValue valueWithRect:NSMakeRect(x, y, w, SM_RULES_CHIP_H)]];
        x += w + 8.0;
    }
    BOOL empty = chips.count == 0;
    CGFloat addW = sm_settings_button_w(@"plus", @"Add app");
    if (x + addW > innerX + innerW + 0.5 && x > innerX) {
        x = innerX;
        y += SM_RULES_CHIP_H + 8.0;
    }
    NSRect box = sm_b_row(v, y + SM_RULES_CHIP_H + SM_RULES_ZONE_PAD - top);
    v.dropRects[@(SM_SETTINGS_DROP_FLOATING)] = [NSValue valueWithRect:box];
    sm_b_anchor(v, @"rules-floating", box);
    /* With no chips the Add button sits on the right, leaving room for its hover wash inside the dashed edge. */
    NSRect add = NSMakeRect(empty ? innerX + innerW - addW + 4.0 : x, y + (SM_RULES_CHIP_H - SM_DS_BUTTON_H) / 2.0, addW, SM_DS_BUTTON_H);

    NSArray<SmSettingsRule *> *chipRules = [chips copy];
    NSArray<NSValue *> *chipFrames = [frames copy];
    [v addNode:box draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
        SmSettingsPalette pal = pv.pal;
        BOOL isDrop = pv.dragging && pv.dropTarget == SM_SETTINGS_DROP_FLOATING;
        sm_draw_drop_zone(ctx, box, isDrop, pal);
        for (NSUInteger i = 0; i < chipRules.count; i++) {
            SmSettingsRule *rule = chipRules[i];
            NSRect f = chipFrames[i].rectValue;
            BOOL lifted = pv.dragging && pv.dragRule == (NSInteger)rule.index;
            CGContextSaveGState(ctx);
            if (lifted) {
                /* Fade the chip as one layer so its fill, icon and text don't show through. */
                CGContextSetAlpha(ctx, 0.35);
                CGContextBeginTransparencyLayerWithRect(ctx, NSRectToCGRect(NSInsetRect(f, -4.0, -4.0)), NULL);
            }
            sm_draw_rule_chip(ctx, rule, f, [pv interact:[NSString stringWithFormat:@"rule.%u", rule.index]], pal, pv.shadowScale);
            if (lifted) {
                CGContextEndTransparencyLayer(ctx);
            }
            CGContextRestoreGState(ctx);
        }
        if (empty) {
            sm_settings_text(isDrop ? @"Drop to float" : @"Drag an app here to float it", sm_settings_font(12.0, NSFontWeightRegular),
                isDrop ? pal.accent_ink : pal.label_secondary,
                NSMakeRect(innerX + 2.0, box.origin.y, add.origin.x - innerX - 14.0, box.size.height), SmSettingsAlignLeft);
        }
    }];
    for (NSUInteger i = 0; i < chipRules.count; i++) {
        sm_register_rule_hit(v, chipRules[i], chipFrames[i].rectValue);
    }
    sm_b_button(v, add, @"rules.float.add", @"plus", @"Add app", SmSettingsButtonQuiet, ^(SmSettingsPaneView *pv) {
        sm_rules_add_menu(pv, 0u, add);
    });
    sm_b_end_plain(v);
}

static NSString *sm_default_mode_label(uint8_t mode) {
    switch (mode) {
        case SM_SETTINGS_DEFAULT_TILE:
            return @"Tile";
        case SM_SETTINGS_DEFAULT_PIN:
            return @"Pin on all workspaces";
        case SM_SETTINGS_DEFAULT_OTHER:
            return @"Custom rule";
        case SM_SETTINGS_DEFAULT_FLOAT:
        default:
            return @"Float";
    }
}

static void sm_default_float_menu(SmSettingsPaneView *v, SmSettingsDefaultFloat *entry, NSRect anchor) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Default"];
    NSString *bundle = [entry.bundleId copy];
    const uint8_t modes[3] = { SM_SETTINGS_DEFAULT_FLOAT, SM_SETTINGS_DEFAULT_TILE, SM_SETTINGS_DEFAULT_PIN };
    for (int i = 0; i < 3; i++) {
        uint8_t mode = modes[i];
        NSMenuItem *item = sm_settings_menu_item(sm_default_mode_label(mode), ^(SmSettingsPaneView *pv) {
            SM_SETTINGS_UNUSED(pv);
            SmBuf b;
            sm_settings_build_str_u8(&b, (uint8_t)SM_SETTINGS_CMD_SET_DEFAULT_FLOAT, bundle, mode);
            sm_settings_buf_send(&b);
        }, v);
        item.state = entry.overrideMode == mode ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:item];
    }
    [v popUpMenu:menu inRect:anchor];
}

static void sm_build_default_floats(SmSettingsPaneView *v) {
    SmSettingsModel *m = v.model;
    NSMutableArray<SmSettingsDefaultFloat *> *rows = [[NSMutableArray alloc] init];
    if (v.previewMode) {
        for (SmSettingsDefaultFloat *d in m.defaultFloats) {
            if (d.overrideMode != SM_SETTINGS_DEFAULT_FLOAT && d.overrideMode != SM_SETTINGS_DEFAULT_OTHER && rows.count < 4) {
                [rows addObject:d];
            }
        }
        NSUInteger plain = 0;
        for (SmSettingsDefaultFloat *d in m.defaultFloats) {
            if (rows.count >= 4 || plain >= 3) {
                break;
            }
            if (d.overrideMode == SM_SETTINGS_DEFAULT_FLOAT) {
                [rows addObject:d];
                plain++;
            }
        }
    } else {
        NSMutableSet<NSString *> *running = [[NSMutableSet alloc] init];
        for (NSRunningApplication *app in [v runningRegularApps]) {
            [running addObject:app.bundleIdentifier.lowercaseString];
        }
        for (SmSettingsDefaultFloat *d in m.defaultFloats) {
            /* `Other` means a custom rule already owns the app: it shows in the map or
             * the Floating card, not here. */
            if (d.overrideMode == SM_SETTINGS_DEFAULT_OTHER) {
                continue;
            }
            if (d.overrideMode != SM_SETTINGS_DEFAULT_FLOAT || [running containsObject:d.bundleId.lowercaseString]) {
                [rows addObject:d];
            }
        }
    }
    if (rows.count == 0) {
        return;
    }
    sm_b_begin_card(v, @"Floating by default");
    BOOL anchored = NO;
    for (SmSettingsDefaultFloat *d in rows) {
        NSRect row = sm_b_row(v, SM_DS_ROW_H);
        if (!anchored) {
            sm_b_anchor(v, @"rules-defaults", row);
            anchored = YES;
        }
        NSString *label = sm_default_mode_label(d.overrideMode);
        NSRect pop = sm_b_trailing(row, sm_settings_popup_w(label), SM_DS_BUTTON_H);
        NSString *key = [NSString stringWithFormat:@"default.%@", d.bundleId];
        NSString *bundle = d.bundleId;
        NSString *name = sm_settings_app_name(bundle);
        BOOL overridden = d.overrideMode != SM_SETTINGS_DEFAULT_FLOAT;
        sm_b_hover(v, row, key);
        [v addNode:row draw:^(SmSettingsPaneView *pv, CGContextRef ctx) {
            SmSettingsPalette pal = pv.pal;
            sm_settings_draw_bundle_icon(ctx, bundle, NSMakeRect(row.origin.x + SM_DS_ROW_PX - 2.0, NSMidY(row) - 10.0, 20.0, 20.0), pal, 1.0);
            CGFloat x = row.origin.x + SM_DS_ROW_PX + SM_DS_ROW_ICON_W;
            sm_settings_text(name, sm_settings_font(13.0, NSFontWeightMedium), pal.label_primary,
                NSMakeRect(x, row.origin.y, pop.origin.x - 12.0 - x, row.size.height), SmSettingsAlignLeft);
            sm_settings_draw_popup(ctx, pop, label, overridden ? pal.accent_ink : pal.label_primary, [pv interact:key], 1.0, pal,
                pv.shadowScale);
        }];
        SmSettingsDefaultFloat *entry = d;
        [v addHit:row key:key click:^(SmSettingsPaneView *pv) {
            sm_default_float_menu(pv, entry, pop);
        }];
    }
    sm_b_end_card(v);
}

void sm_settings_build_rules(SmSettingsPaneView *v) {
    sm_build_workspace_map(v);
    sm_build_floating_card(v);
    sm_build_default_floats(v);
}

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
