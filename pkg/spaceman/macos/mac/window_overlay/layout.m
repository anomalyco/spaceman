/* Window Overlay card plan, control status text, and placement geometry. */
#include "window_overlay/window_overlay_shared.h"

/* ------------------------------------------------------------------------- */
/* Card plan: chips, tracks, buttons and how they flow (oracle `card::plan`)  */
/* ------------------------------------------------------------------------- */

@implementation SmWoItem
@end

@interface SmWoGroup : NSObject {
@public
    NSInteger display; /* -1 for this display's group */
    NSMutableArray<SmWoItem *> *chips;
    CGFloat labelWidth;
    NSUInteger perRow;
    CGSize size;
}
@end

@implementation SmWoGroup
@end

@implementation SmWoPlan
@end

static BOOL wo_listed(SmWoWorkspace *entry, SmWoWindow *window) {
    return entry->ws == window->ws || entry->visible || entry->windows > 0;
}

static SmWoItem *wo_chip(SmWoWorkspace *entry, uint8_t kind) {
    SmWoItem *chip = [SmWoItem new];
    chip->type = WO_ITEM_CHIP;
    chip->chipKind = kind;
    chip->text = entry->label;
    WoControl send = { WO_CONTROL_SEND, entry->ws };
    chip->control = kind == WO_CHIP_CURRENT ? kWoNoControl : send;
    return chip;
}

/* Each display's chips in one recessed track (oracle `chips::groups`). */
static NSArray<SmWoGroup *> *wo_groups(SmWoWindow *window, SmWoDisplay *display) {
    NSMutableArray<SmWoGroup *> *groups = [NSMutableArray array];
    SmWoGroup *here = [SmWoGroup new];
    here->display = -1;
    here->chips = [NSMutableArray array];
    SmWoWorkspace *empty = nil;
    for (SmWoWorkspace *entry in display->workspaces) {
        if (!entry->onThisDisplay) {
            continue;
        }
        if (wo_listed(entry, window)) {
            [here->chips addObject:wo_chip(entry, entry->ws == window->ws ? WO_CHIP_CURRENT : WO_CHIP_SEND)];
        } else if (empty == nil) {
            empty = entry;
        }
    }
    if (empty != nil) {
        [here->chips addObject:wo_chip(empty, WO_CHIP_EMPTY)];
    }
    [groups addObject:here];
    NSMutableIndexSet *others = [NSMutableIndexSet indexSet];
    for (SmWoWorkspace *entry in display->workspaces) {
        if (!entry->onThisDisplay) {
            [others addIndex:entry->display];
        }
    }
    [others enumerateIndexesUsingBlock:^(NSUInteger number, BOOL *stop) {
        (void)stop;
        SmWoGroup *group = [SmWoGroup new];
        group->display = (NSInteger)number;
        group->chips = [NSMutableArray array];
        for (SmWoWorkspace *entry in display->workspaces) {
            if (!entry->onThisDisplay && (NSUInteger)entry->display == number && wo_listed(entry, window)) {
                [group->chips addObject:wo_chip(entry, entry->ws == window->ws ? WO_CHIP_CURRENT : WO_CHIP_SEND)];
            }
        }
        [groups addObject:group];
    }];
    NSMutableArray<SmWoGroup *> *kept = [NSMutableArray array];
    for (SmWoGroup *group in groups) {
        if (group->chips.count > 0) {
            [kept addObject:group];
        }
    }
    return kept;
}

static NSString *wo_group_label(SmWoGroup *group) {
    return group->display >= 0 ? [NSString stringWithFormat:@"Display %ld", (long)group->display] : nil;
}

static void wo_group_measure(SmWoGroup *group, CGFloat limit) {
    NSString *label = wo_group_label(group);
    group->labelWidth = label != nil ? WO_LABEL_PAD_L + ceil(sm_draw_text_width(label, sm_wo_label_font())) + WO_LABEL_PAD_R : 0.0;
    CGFloat room = limit - 2.0 * WO_TRACK_PAD - group->labelWidth;
    NSUInteger fit = (NSUInteger)fmax(floor(room / WO_CHIP), 1.0);
    if (fit == 0u) {
        fit = 1u;
    }
    NSUInteger chip_count = group->chips.count;
    NSUInteger count = chip_count > 0u ? chip_count : 1u;
    group->perRow = fit < count ? fit : count;
    NSUInteger rows = (chip_count + group->perRow - 1u) / group->perRow;
    if (rows == 0) {
        rows = 1;
    }
    group->size = CGSizeMake(2.0 * WO_TRACK_PAD + group->labelWidth + (CGFloat)group->perRow * WO_CHIP,
                             2.0 * WO_TRACK_PAD + (CGFloat)rows * WO_CHIP);
}

/* Items: a track index (>= 0), the mode buttons, or the swap arrows. */
#define WO_LINE_MODES (-1)
#define WO_LINE_SWAPS (-2)

static NSUInteger wo_mode_count(SmWoWindow *window) {
    return (window->flags & SM_OVERLAY_WIN_FLOATING) != 0 ? 2u : 3u;
}

static NSUInteger wo_swap_count(SmWoWindow *window) {
    NSUInteger n = 0;
    for (unsigned bit = 0; bit < 4u; bit++) {
        if ((window->swaps & (1u << bit)) != 0) {
            n++;
        }
    }
    return n;
}

static CGFloat wo_run(NSUInteger count) {
    return count == 0 ? 0.0 : (CGFloat)count * WO_BUTTON + (CGFloat)(count - 1) * WO_BUTTON_GAP;
}

static CGSize wo_item_size(NSInteger item, SmWoWindow *window, NSArray<SmWoGroup *> *groups) {
    if (item >= 0) {
        return groups[(NSUInteger)item]->size;
    }
    if (item == WO_LINE_MODES) {
        return CGSizeMake(wo_run(wo_mode_count(window)), WO_BUTTON);
    }
    return CGSizeMake(wo_run(wo_swap_count(window)), WO_BUTTON);
}

static CGFloat wo_gap(NSInteger before, NSInteger after) {
    return (before >= 0 && after >= 0) ? WO_ITEM_GAP : 2.0 * WO_ITEM_GAP;
}

static CGFloat wo_line_width(NSArray<NSNumber *> *line, SmWoWindow *window, NSArray<SmWoGroup *> *groups) {
    CGFloat width = 0.0;
    for (NSUInteger i = 0; i < line.count; i++) {
        NSInteger item = line[i].integerValue;
        width += wo_item_size(item, window, groups).width;
        if (i > 0) {
            width += wo_gap(line[i - 1].integerValue, item);
        }
    }
    return width;
}

static void wo_add_button(SmWoPlan *plan, uint8_t kind, uint8_t arg, BOOL on, CGFloat x, CGFloat y) {
    SmWoItem *button = [SmWoItem new];
    button->type = WO_ITEM_BUTTON;
    WoControl control = { kind, arg };
    button->control = control;
    button->on = on;
    button->rect = CGRectMake(x, y, WO_BUTTON, WO_BUTTON);
    [plan->items addObject:button];
}

static void wo_place_item(SmWoPlan *plan, NSInteger item, CGFloat x, CGFloat y, SmWoWindow *window,
                          SmWoDisplay *display, NSArray<SmWoGroup *> *groups) {
    if (item >= 0) {
        SmWoGroup *group = groups[(NSUInteger)item];
        SmWoItem *track = [SmWoItem new];
        track->type = WO_ITEM_TRACK;
        track->control = kWoNoControl;
        track->rect = CGRectMake(x, y, group->size.width, group->size.height);
        track->text = wo_group_label(group);
        [plan->items insertObject:track atIndex:0];
        CGFloat cx = x + WO_TRACK_PAD + group->labelWidth;
        CGFloat cy = y + WO_TRACK_PAD;
        NSUInteger index = 0;
        for (SmWoItem *chip in group->chips) {
            NSUInteger row = index / group->perRow;
            NSUInteger column = index % group->perRow;
            chip->rect = CGRectMake(cx + (CGFloat)column * WO_CHIP, cy + (CGFloat)row * WO_CHIP, WO_CHIP, WO_CHIP);
            [plan->items addObject:chip];
            index++;
        }
        return;
    }
    if (item == WO_LINE_MODES) {
        BOOL floating = (window->flags & SM_OVERLAY_WIN_FLOATING) != 0;
        BOOL pinned = (window->flags & SM_OVERLAY_WIN_PINNED) != 0;
        wo_add_button(plan, WO_CONTROL_FLOAT, 0, floating, x, y);
        wo_add_button(plan, WO_CONTROL_PIN, 0, pinned, x + WO_BUTTON + WO_BUTTON_GAP, y);
        if (!floating) {
            wo_add_button(plan, WO_CONTROL_FULLSCREEN, 0, display->fullscreen, x + 2.0 * (WO_BUTTON + WO_BUTTON_GAP), y);
        }
        return;
    }
    static const uint8_t order[4] = { SM_DIR_LEFT, SM_DIR_UP, SM_DIR_DOWN, SM_DIR_RIGHT };
    CGFloat bx = x;
    for (unsigned i = 0; i < 4u; i++) {
        if ((window->swaps & (1u << order[i])) != 0) {
            wo_add_button(plan, WO_CONTROL_SWAP, order[i], NO, bx, y);
            bx += WO_BUTTON + WO_BUTTON_GAP;
        }
    }
}

static BOOL wo_line_item_has_spring(NSInteger item, NSUInteger place, BOOL opensWithTrack) {
    if (item >= 0 || (item == WO_LINE_MODES && place == 0)) {
        return NO;
    }
    return item == WO_LINE_MODES ? YES : !opensWithTrack;
}

/* The card's size and every control's place, wrapping onto more lines on a narrow window. */
SM_WO_HIDDEN SmWoPlan *sm_wo_plan(SmWoWindow *window, SmWoDisplay *display) {
    CGFloat on_screen = (CGFloat)display->screen.width - 2.0 * WO_EDGE_MARGIN;
    CGFloat outer = fmin((CGFloat)window->frame.width - 2.0 * WO_CARD_GAP, on_screen);
    CGFloat limit = fmax(outer - 2.0 * WO_PAD, WO_MIN_ROW);
    NSArray<SmWoGroup *> *groups = wo_groups(window, display);
    for (SmWoGroup *group in groups) {
        wo_group_measure(group, limit);
    }
    NSMutableArray<NSNumber *> *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < groups.count; i++) {
        [items addObject:@((NSInteger)i)];
    }
    [items addObject:@(WO_LINE_MODES)];
    if (wo_swap_count(window) > 0) {
        [items addObject:@(WO_LINE_SWAPS)];
    }
    NSMutableArray<NSMutableArray<NSNumber *> *> *lines = [NSMutableArray array];
    for (NSNumber *item in items) {
        NSMutableArray<NSNumber *> *line = lines.lastObject;
        if (line == nil) {
            [lines addObject:[NSMutableArray arrayWithObject:item]];
            continue;
        }
        [line addObject:item];
        if (wo_line_width(line, window, groups) > limit) {
            [line removeLastObject];
            [lines addObject:[NSMutableArray arrayWithObject:item]];
        }
    }
    CGFloat widest = 0.0;
    CGFloat rows = 0.0;
    for (NSArray<NSNumber *> *line in lines) {
        widest = fmax(widest, wo_line_width(line, window, groups));
        CGFloat h = 0.0;
        for (NSNumber *item in line) {
            h = fmax(h, wo_item_size(item.integerValue, window, groups).height);
        }
        rows += WO_ROW_GAP + h;
    }
    CGFloat inner = fmax(widest, fmin(WO_ICON + WO_ICON_GAP + WO_HEADER_TEXT, limit));
    SmWoPlan *plan = [SmWoPlan new];
    plan->items = [NSMutableArray array];
    plan->size = CGSizeMake(ceil(inner + 2.0 * WO_PAD), 2.0 * WO_PAD + WO_HEADER_H + rows);
    plan->inner = plan->size.width - 2.0 * WO_PAD;

    CGFloat y = WO_PAD + WO_HEADER_H;
    for (NSArray<NSNumber *> *line in lines) {
        y += WO_ROW_GAP;
        CGFloat h = 0.0;
        for (NSNumber *item in line) {
            h = fmax(h, wo_item_size(item.integerValue, window, groups).height);
        }
        /* The buttons sit at the line's far end; on a line of their own, the modes keep the
         * near end and the arrows take the far one (oracle `card::line`). */
        BOOL opensWithTrack = line.firstObject.integerValue >= 0;
        NSUInteger springs = 0;
        CGFloat fixed = 0.0;
        NSUInteger children = 0;
        for (NSUInteger place = 0; place < line.count; place++) {
            NSInteger item = line[place].integerValue;
            BOOL spring = wo_line_item_has_spring(item, place, opensWithTrack);
            if (spring && place > 0) {
                springs++;
                children++;
            }
            if (item == WO_LINE_SWAPS && place > 0 && !spring) {
                fixed += WO_ITEM_GAP;
            }
            fixed += wo_item_size(item, window, groups).width;
            children++;
        }
        fixed += (CGFloat)(children > 0 ? children - 1 : 0) * WO_ITEM_GAP;
        CGFloat flex = springs > 0 ? fmax(plan->inner - fixed, 0.0) / (CGFloat)springs : 0.0;
        CGFloat x = WO_PAD;
        for (NSUInteger place = 0; place < line.count; place++) {
            NSInteger item = line[place].integerValue;
            BOOL spring = wo_line_item_has_spring(item, place, opensWithTrack);
            if (spring && place > 0) {
                x += flex + WO_ITEM_GAP;
            }
            if (item == WO_LINE_SWAPS && place > 0 && !spring) {
                x += WO_ITEM_GAP;
            }
            CGSize size = wo_item_size(item, window, groups);
            wo_place_item(plan, item, x, y + (h - size.height) / 2.0, window, display, groups);
            x += size.width + WO_ITEM_GAP;
        }
        y += h;
    }
    return plan;
}

/* What a click on `control` would do, said beside the app's name (oracle `card::status`). */
SM_WO_HIDDEN NSString *sm_wo_status(SmWoWindow *window, SmWoDisplay *display, WoControl control, NSMutableArray<NSString *> *notes,
                           NSArray<NSString *> **apps) {
    *apps = @[];
    BOOL floating = (window->flags & SM_OVERLAY_WIN_FLOATING) != 0;
    BOOL pinned = (window->flags & SM_OVERLAY_WIN_PINNED) != 0;
    switch (control.kind) {
    case WO_CONTROL_FLOAT:
        return floating ? @"Tile it again" : @"Float above the tiles";
    case WO_CONTROL_PIN:
        return pinned ? @"Unpin" : @"Pin to every workspace";
    case WO_CONTROL_FULLSCREEN:
        return display->fullscreen ? @"Show every tile again" : @"Show one window at a time";
    case WO_CONTROL_SWAP:
        switch (control.arg) {
        case SM_DIR_LEFT:
            return @"Swap left";
        case SM_DIR_RIGHT:
            return @"Swap right";
        case SM_DIR_UP:
            return @"Swap up";
        default:
            return @"Swap down";
        }
    case WO_CONTROL_SEND: {
        SmWoWorkspace *entry = nil;
        for (SmWoWorkspace *candidate in display->workspaces) {
            if (candidate->ws == control.arg) {
                entry = candidate;
                break;
            }
        }
        if (entry == nil || entry->label.length == 0) {
            return nil;
        }
        if (!entry->onThisDisplay) {
            [notes addObject:[NSString stringWithFormat:@"Display %u", (unsigned)entry->display]];
        }
        if (entry->windows == 0) {
            [notes addObject:@"empty"];
        }
        *apps = entry->apps;
        return [NSString stringWithFormat:@"Send to %@", entry->label];
    }
    default:
        return nil;
    }
}

/* ------------------------------------------------------------------------- */
/* Placement: the largest open part of the window (oracle `place.rs`)        */
/* ------------------------------------------------------------------------- */

static CGFloat wo_area(CGRect r) {
    return fmax(r.size.width, 0.0) * fmax(r.size.height, 0.0);
}

static CGRect wo_within(CGRect a, CGRect b) {
    CGFloat x = fmax(a.origin.x, b.origin.x);
    CGFloat y = fmax(a.origin.y, b.origin.y);
    return CGRectMake(x, y, fmax(fmin(CGRectGetMaxX(a), CGRectGetMaxX(b)) - x, 0.0),
                      fmax(fmin(CGRectGetMaxY(a), CGRectGetMaxY(b)) - y, 0.0));
}

SM_WO_HIDDEN CGRect sm_wo_local(SmRect r, SmRect screen) {
    return CGRectMake((CGFloat)r.x - (CGFloat)screen.x, (CGFloat)r.y - (CGFloat)screen.y, (CGFloat)r.width, (CGFloat)r.height);
}

static CGFloat wo_axis(CGFloat start, CGFloat length, CGFloat screen_length, CGFloat size) {
    CGFloat low = WO_EDGE_MARGIN;
    CGFloat high = fmax(screen_length - size - WO_EDGE_MARGIN, WO_EDGE_MARGIN);
    return round(fmin(fmax(start + (length - size) / 2.0, low), high));
}

/* Where the card's top-left goes, in display-local points. */
SM_WO_HIDDEN CGPoint sm_wo_place(SmRect screen, SmRect window, CGSize size, NSArray<NSValue *> *fronts) {
    CGRect display = CGRectMake(0.0, 0.0, (CGFloat)screen.width, (CGFloat)screen.height);
    CGRect frame = sm_wo_local(window, screen);
    CGRect shown = wo_within(frame, display);
    if (wo_area(shown) <= 0.0) {
        shown = frame;
    }
    CGRect parts[WO_MAX_PARTS];
    size_t count = 1;
    parts[0] = shown;
    for (NSValue *value in fronts) {
        CGRect cut = wo_within(value.rectValue, display);
        CGRect next[WO_MAX_PARTS * 4u];
        const size_t next_cap = sizeof(next) / sizeof(next[0]);
        size_t n = 0;
        for (size_t i = 0; i < count; i++) {
            CGRect part = parts[i];
            if (wo_area(wo_within(part, cut)) == 0.0) {
                if (n < next_cap) {
                    next[n++] = part;
                }
                continue;
            }
            CGRect strips[4] = {
                CGRectMake(part.origin.x, part.origin.y, cut.origin.x - part.origin.x, part.size.height),
                CGRectMake(CGRectGetMaxX(cut), part.origin.y, CGRectGetMaxX(part) - CGRectGetMaxX(cut), part.size.height),
                CGRectMake(part.origin.x, part.origin.y, part.size.width, cut.origin.y - part.origin.y),
                CGRectMake(part.origin.x, CGRectGetMaxY(cut), part.size.width, CGRectGetMaxY(part) - CGRectGetMaxY(cut)),
            };
            for (int k = 0; k < 4 && n < next_cap; k++) {
                if (strips[k].size.width > 0.0 && strips[k].size.height > 0.0) {
                    next[n++] = strips[k];
                }
            }
        }
        /* Largest first, duplicates dropped, at most `WO_MAX_PARTS` kept. */
        for (size_t i = 1; i < n; i++) {
            CGRect key = next[i];
            size_t j = i;
            while (j > 0 && wo_area(next[j - 1]) < wo_area(key)) {
                next[j] = next[j - 1];
                j--;
            }
            next[j] = key;
        }
        count = 0;
        for (size_t i = 0; i < n && count < WO_MAX_PARTS; i++) {
            if (count > 0 && CGRectEqualToRect(parts[count - 1], next[i])) {
                continue;
            }
            parts[count++] = next[i];
        }
        if (count == 0) {
            break;
        }
    }
    CGRect area = shown;
    for (size_t i = 0; i < count; i++) {
        if (parts[i].size.width >= size.width + 2.0 * WO_CARD_GAP && parts[i].size.height >= size.height + 2.0 * WO_CARD_GAP) {
            area = parts[i];
            break;
        }
    }
    return CGPointMake(wo_axis(area.origin.x, area.size.width, display.size.width, size.width),
                       wo_axis(area.origin.y, area.size.height, display.size.height, size.height));
}

/* The windows in front of `index` that reach it, in display-local points (oracle `dim::dim`). */
SM_WO_HIDDEN NSArray<NSValue *> *sm_wo_fronts(SmWoDisplay *display, NSUInteger index, BOOL reaching_only) {
    NSMutableArray<NSValue *> *fronts = [NSMutableArray array];
    CGRect frame = sm_wo_local(display->windows[index]->frame, display->screen);
    for (NSUInteger i = index + 1; i < display->windows.count; i++) {
        CGRect r = sm_wo_local(display->windows[i]->frame, display->screen);
        if (reaching_only) {
            if (!CGRectIntersectsRect(r, frame)) {
                continue;
            }
            if (fronts.count == WO_MAX_COVERS) {
                break;
            }
        }
        [fronts addObject:[NSValue valueWithRect:NSRectFromCGRect(r)]];
    }
    return fronts;
}

static SmWoWorkspace *wo_test_make_ws(
    uint8_t ws, uint16_t windows, BOOL on_this, BOOL visible, uint16_t display
) {
    SmWoWorkspace *w = [SmWoWorkspace new];
    w->ws = ws;
    w->label = [NSString stringWithFormat:@"%u", (unsigned)ws];
    w->windows = windows;
    w->onThisDisplay = on_this;
    w->visible = visible;
    w->display = display;
    w->apps = @[];
    return w;
}

static SmWoWindow *wo_test_make_win(
    uint32_t wid, SmRect frame, uint8_t ws, uint8_t flags, uint8_t swaps
) {
    SmWoWindow *w = [SmWoWindow new];
    memset(&w->window, 0, sizeof(w->window));
    w->window.pid = 100;
    w->window.window_id = wid;
    w->frame = frame;
    w->ws = ws;
    w->flags = flags;
    w->swaps = swaps;
    return w;
}

static BOOL wo_test_plan_valid(
    SmWoPlan *plan, NSUInteger *out_tracks, NSUInteger *out_chips, NSUInteger *out_buttons
) {
    if (plan == nil || !isfinite(plan->size.width) || !isfinite(plan->size.height)
        || plan->size.width + 0.01 < WO_MIN_ROW + 2.0 * WO_PAD
        || plan->size.height <= WO_HEADER_H + 2.0 * WO_PAD) {
        return NO;
    }
    CGRect bounds = CGRectMake(-0.5, -0.5, plan->size.width + 1.0, plan->size.height + 1.0);
    NSUInteger tracks = 0u;
    NSUInteger chips = 0u;
    NSUInteger buttons = 0u;
    NSUInteger n = plan->items.count;
    for (NSUInteger i = 0u; i < n; i++) {
        SmWoItem *item = plan->items[i];
        CGRect r = item->rect;
        if (!isfinite(r.origin.x) || !isfinite(r.origin.y)
            || !isfinite(r.size.width) || !isfinite(r.size.height)
            || r.size.width <= 0.0 || r.size.height <= 0.0
            || !CGRectContainsRect(bounds, r)) {
            return NO;
        }
        if (item->type == WO_ITEM_TRACK) {
            tracks++;
            continue;
        }
        if (item->type == WO_ITEM_CHIP) {
            chips++;
        } else if (item->type == WO_ITEM_BUTTON) {
            buttons++;
        } else {
            return NO;
        }
        CGRect ri = CGRectInset(r, 0.01, 0.01);
        for (NSUInteger j = i + 1u; j < n; j++) {
            SmWoItem *other = plan->items[j];
            if (other->type == WO_ITEM_TRACK) {
                continue;
            }
            if (CGRectIntersectsRect(ri, CGRectInset(other->rect, 0.01, 0.01))) {
                return NO;
            }
        }
    }
    if (out_tracks != NULL) { *out_tracks = tracks; }
    if (out_chips != NULL) { *out_chips = chips; }
    if (out_buttons != NULL) { *out_buttons = buttons; }
    return YES;
}

SM_TEST_HOOK int32_t spaceman_mac_test_wo_layout(void) {
    @autoreleasepool {
        const uint8_t all_swaps = (uint8_t)(
            SM_SWAP_MASK_LEFT | SM_SWAP_MASK_UP | SM_SWAP_MASK_DOWN | SM_SWAP_MASK_RIGHT
        );
        SmRect screen = { 0, 0, 1440, 900 };

        /* 1. Wide single-display window: one empty chip kept, single control row. */
        SmWoDisplay *d1 = [SmWoDisplay new];
        d1->screen = screen;
        d1->ws = 1u;
        d1->workspaces = @[
            wo_test_make_ws(1u, 2u, YES, YES, 1u),
            wo_test_make_ws(2u, 1u, YES, NO, 1u),
            wo_test_make_ws(3u, 0u, YES, NO, 1u),
            wo_test_make_ws(4u, 0u, YES, NO, 1u),
        ];
        SmWoWindow *wide_win = wo_test_make_win(
            1u, (SmRect){ 120, 50, 1200, 800 }, 1u, SM_OVERLAY_WIN_FOCUSED, all_swaps
        );
        SmWoPlan *wide = sm_wo_plan(wide_win, d1);
        NSUInteger tracks = 0u, chips = 0u, buttons = 0u;
        CGFloat one_row_h = 2.0 * WO_PAD + WO_HEADER_H + WO_ROW_GAP + WO_BUTTON;
        if (!wo_test_plan_valid(wide, &tracks, &chips, &buttons)
            || tracks != 1u || chips != 3u || buttons != 7u
            || fabs(wide->size.height - one_row_h) > 0.01) {
            return 1;
        }

        /* 2. Narrow window wraps onto multiple rows; floating window omits fullscreen button. */
        SmWoDisplay *d2 = [SmWoDisplay new];
        d2->screen = screen;
        d2->ws = 1u;
        NSMutableArray<SmWoWorkspace *> *six = [NSMutableArray arrayWithCapacity:6u];
        for (uint8_t i = 1u; i <= 6u; i++) {
            [six addObject:wo_test_make_ws(i, 1u, YES, i == 1u, 1u)];
        }
        d2->workspaces = six;
        SmWoWindow *narrow_win = wo_test_make_win(
            2u, (SmRect){ 20, 20, 160, 400 }, 1u, 0u, all_swaps
        );
        SmWoPlan *narrow = sm_wo_plan(narrow_win, d2);
        if (!wo_test_plan_valid(narrow, &tracks, &chips, &buttons)
            || tracks != 1u || chips != 6u || buttons != 7u
            || !(narrow->size.height > wide->size.height)
            || !(narrow->size.width < wide->size.width)) {
            return 2;
        }
        SmWoWindow *float_win = wo_test_make_win(
            3u, (SmRect){ 20, 20, 500, 400 }, 1u, SM_OVERLAY_WIN_FLOATING, 0u
        );
        SmWoPlan *floating = sm_wo_plan(float_win, d1);
        if (!wo_test_plan_valid(floating, &tracks, &chips, &buttons)
            || tracks != 1u || chips != 3u || buttons != 2u) {
            return 3;
        }

        /* 4. Multi-display grouping: remote empty+hidden workspace omitted; remote visible kept. */
        SmWoDisplay *dm = [SmWoDisplay new];
        dm->screen = screen;
        dm->ws = 1u;
        dm->workspaces = @[
            wo_test_make_ws(1u, 1u, YES, YES, 1u),
            wo_test_make_ws(2u, 0u, YES, NO, 1u),
            wo_test_make_ws(3u, 2u, NO, NO, 2u),
            wo_test_make_ws(4u, 0u, NO, NO, 2u),
            wo_test_make_ws(5u, 0u, NO, YES, 3u),
        ];
        SmWoPlan *multi = sm_wo_plan(wide_win, dm);
        BOOL saw_d2 = NO;
        BOOL saw_d3 = NO;
        if (multi != nil) {
            for (SmWoItem *item in multi->items) {
                if (item->type == WO_ITEM_TRACK) {
                    if ([item->text isEqualToString:@"Display 2"]) { saw_d2 = YES; }
                    if ([item->text isEqualToString:@"Display 3"]) { saw_d3 = YES; }
                }
            }
        }
        if (!wo_test_plan_valid(multi, &tracks, &chips, &buttons)
            || tracks != 3u || chips != 4u || !saw_d2 || !saw_d3) {
            return 4;
        }

        /* 5. Placement: centered, edge-clamped, and translated for a secondary display origin. */
        CGSize card = CGSizeMake(220.0, 84.0);
        CGPoint centered = sm_wo_place(screen, (SmRect){ 320, 150, 800, 600 }, card, @[]);
        CGPoint top_left = sm_wo_place(screen, (SmRect){ -100, -50, 200, 100 }, card, @[]);
        CGPoint bot_right = sm_wo_place(screen, (SmRect){ 1350, 850, 300, 200 }, card, @[]);
        SmRect second = { 1440, 0, 1440, 900 };
        CGPoint on_second = sm_wo_place(second, (SmRect){ 1760, 150, 800, 600 }, card, @[]);
        if (fabs(centered.x - 610.0) > 0.5 || fabs(centered.y - 408.0) > 0.5
            || top_left.x != WO_EDGE_MARGIN || top_left.y != WO_EDGE_MARGIN
            || bot_right.x != 1440.0 - card.width - WO_EDGE_MARGIN
            || bot_right.y != 900.0 - card.height - WO_EDGE_MARGIN
            || fabs(on_second.x - centered.x) > 0.5 || fabs(on_second.y - centered.y) > 0.5) {
            return 5;
        }

        /* 6. Overlapping cover shifts card into the uncovered strip; full cover stays clamped;
         *    `sm_wo_fronts(..., YES)` caps at WO_MAX_COVERS. */
        SmRect back = { 100, 100, 1000, 600 };
        CGRect left_cover = CGRectMake(100.0, 100.0, 500.0, 600.0);
        CGPoint shifted = sm_wo_place(
            screen, back, card, @[ [NSValue valueWithRect:NSRectFromCGRect(left_cover)] ]
        );
        CGRect placed = CGRectMake(shifted.x, shifted.y, card.width, card.height);
        if (CGRectIntersectsRect(placed, left_cover)
            || shifted.x < 600.0 || CGRectGetMaxX(placed) > 1440.0 - WO_EDGE_MARGIN
            || shifted.y < WO_EDGE_MARGIN || CGRectGetMaxY(placed) > 900.0 - WO_EDGE_MARGIN) {
            return 6;
        }
        CGRect full_cover = CGRectMake(0.0, 0.0, 1440.0, 900.0);
        CGPoint buried = sm_wo_place(
            screen, back, card, @[ [NSValue valueWithRect:NSRectFromCGRect(full_cover)] ]
        );
        if (!isfinite(buried.x) || !isfinite(buried.y)
            || buried.x < WO_EDGE_MARGIN || buried.x + card.width > 1440.0 - WO_EDGE_MARGIN
            || buried.y < WO_EDGE_MARGIN || buried.y + card.height > 900.0 - WO_EDGE_MARGIN) {
            return 7;
        }
        NSMutableArray<SmWoWindow *> *stack = [NSMutableArray arrayWithCapacity:11u];
        [stack addObject:wo_test_make_win(10u, back, 1u, 0u, 0u)];
        for (uint32_t i = 0u; i < 10u; i++) {
            [stack addObject:wo_test_make_win(
                11u + i, (SmRect){ 120 + (int32_t)i * 10, 120, 200, 200 }, 1u, 0u, 0u
            )];
        }
        d1->windows = stack;
        NSArray<NSValue *> *covers = sm_wo_fronts(d1, 0u, YES);
        NSArray<NSValue *> *all_fronts = sm_wo_fronts(d1, 0u, NO);
        if (covers.count != WO_MAX_COVERS || all_fronts.count != 10u) {
            return 8;
        }
        return 0;
    }
}
