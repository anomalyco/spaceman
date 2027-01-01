/* Window Overlay (`[labs] window_overlay`): while the chord is held, one transparent,
 * non-activating panel over each display dims one window (the one under the pointer, or else
 * the one with keyboard focus) and draws that window's card beside it. Only the card takes the
 * pointer, so a click on one of its controls never activates Spaceman or moves focus, and
 * everything else passes through to the windows below. Port of oracle
 * `agent/src/window_overlay.rs` and `agent/src/window_overlay/{card,chips,dim,glyphs,look,place}.rs`.
 *
 * Live panels and the offscreen preview share top-down scene coordinates and card
 * drawing. Live panels host bottom-up layers; the preview needs no window or NSApp.
 *
 * Privacy: the card shows the app's icon and name, workspace labels and fixed control hints;
 * never a window title or document.
 */

#import "internal.h"
#import "overlay_draw.h"
#import "overlay_panel.h"
#import <QuartzCore/QuartzCore.h>
#include "spaceman_mac_test.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

/* Pool, panel fades and motion (oracle `overlay.rs`, `window_overlay/look.rs`). */
#define WO_MAX_DISPLAYS   SM_OVERLAY_POOL
#define WO_MAX_WORKSPACES SM_WORKSPACE_MAX
#define WO_MAX_WINDOWS    32u
#define WO_LEAVE_FADE     0.130
#define WO_ENTER          0.14
#define WO_EXIT           0.11
#define WO_TRAVEL         0.22
#define WO_HOVER          0.07
#define WO_HINT_IN        0.09
#define WO_HINT_OUT       0.07
#define WO_REST_SCALE     0.96
#define WO_PRESS_SCALE    0.96

/* Card (oracle `look.rs`, `card.rs`, `chips.rs`). */
#define WO_PAD            10.0
#define WO_CONTROL_RADIUS 8.0
#define WO_CARD_RADIUS    (WO_CONTROL_RADIUS + WO_PAD)
#define WO_ICON           28.0
#define WO_ICON_GAP       9.0
#define WO_HEADER_H       28.0
#define WO_NAME_GAP       8.0
#define WO_HINT_H         14.0
#define WO_HINT_DROP      1.0
#define WO_HINT_MIN       44.0
#define WO_HEADER_TEXT    150.0
#define WO_HINT_ICON      12.0
#define WO_HINT_GAP       4.0
#define WO_HINT_APPS      4u
#define WO_ROW_GAP        8.0
#define WO_ITEM_GAP       6.0
#define WO_BUTTON         28.0
#define WO_BUTTON_GAP     2.0
#define WO_MIN_ROW        (4.0 * WO_BUTTON + 3.0 * WO_BUTTON_GAP)
#define WO_CHIP           24.0
#define WO_CHIP_RADIUS    6.0
#define WO_TRACK_PAD      2.0
#define WO_LABEL_PAD_L    6.0
#define WO_LABEL_PAD_R    4.0
#define WO_GLYPH          14.0
#define WO_LINE           1.4
#define WO_TEXT_FADE      16.0

/* Dim and placement (oracle `dim.rs`, `place.rs`). */
#define WO_DIM_ALPHA      0.34
#define WO_DIM_RADIUS     12.0
#define WO_MAX_COVERS     8u
#define WO_EDGE_MARGIN    12.0
#define WO_CARD_GAP       8.0
#define WO_MAX_PARTS      8u

/* Outer shadow bounds for `drawGlass:` (largest layer: dy 40, blur 80, spread -20). */
#define WO_CARD_SHADOW_SIDE   84.0
#define WO_CARD_SHADOW_TOP    48.0
#define WO_CARD_SHADOW_BOTTOM 124.0

/* Controls on a card. */
#define WO_CONTROL_NONE       0u
#define WO_CONTROL_FLOAT      1u
#define WO_CONTROL_PIN        2u
#define WO_CONTROL_FULLSCREEN 3u
#define WO_CONTROL_SWAP       4u
#define WO_CONTROL_SEND       5u

#define WO_ITEM_TRACK  0u
#define WO_ITEM_CHIP   1u
#define WO_ITEM_BUTTON 2u

#define WO_CHIP_CURRENT 0u
#define WO_CHIP_SEND    1u
#define WO_CHIP_EMPTY   2u

typedef struct WoControl {
    uint8_t kind;
    uint8_t arg;
} WoControl;

static const WoControl kWoNoControl = { WO_CONTROL_NONE, 0 };

static inline BOOL wo_control_equal(WoControl a, WoControl b) {
    return a.kind == b.kind && a.arg == b.arg;
}

static inline NSNumber *wo_control_key(WoControl c) {
    return @((unsigned)c.kind * 256u + (unsigned)c.arg);
}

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

static NSFont *wo_label_font(void) {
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
/* SMW1 `SM_WIRE_WINDOW_OVERLAY` model (matches `present.blood` byte for byte) */
/* ------------------------------------------------------------------------- */

@interface SmWoWorkspace : NSObject {
@public
    uint8_t ws;
    NSString *label;
    uint16_t windows;
    BOOL onThisDisplay;
    BOOL visible;
    uint16_t display;
    NSArray<NSString *> *apps;
}
@end

@implementation SmWoWorkspace
@end

@interface SmWoWindow : NSObject {
@public
    SmWindowId window;
    NSString *bundle;
    SmRect frame;
    uint8_t ws;
    uint8_t flags;
    uint8_t swaps;
}
@end

@implementation SmWoWindow
@end

@interface SmWoDisplay : NSObject {
@public
    NSData *displayId;
    SmRect screen;
    uint8_t ws;
    BOOL fullscreen;
    NSArray<SmWoWorkspace *> *workspaces;
    /* Back to front: the last window is the frontmost. */
    NSArray<SmWoWindow *> *windows;
}
@end

@implementation SmWoDisplay
@end

@interface SmWoCommand : NSObject {
@public
    uint8_t op;
    BOOL reduced;
    NSArray<SmWoDisplay *> *displays;
}
@end

@implementation SmWoCommand
@end

static BOOL wo_valid_workspace(uint8_t ws) {
    return ws != SM_WORKSPACE_NONE && ws <= SM_WORKSPACE_MAX;
}

static SmWoDisplay *wo_parse_display(SmReader *r, bool *ok) {
    static const uint8_t kValidFlags =
        (uint8_t)(SM_OVERLAY_WIN_FLOATING | SM_OVERLAY_WIN_PINNED | SM_OVERLAY_WIN_FOCUSED);
    static const uint8_t kValidSwaps =
        (uint8_t)(SM_SWAP_MASK_LEFT | SM_SWAP_MASK_UP | SM_SWAP_MASK_DOWN | SM_SWAP_MASK_RIGHT);
    SmWoDisplay *d = [SmWoDisplay new];
    const uint8_t *bytes = NULL;
    uint32_t n = 0;
    if (*ok && sm_read_str(r, &bytes, &n)) {
        if (n == 0u) {
            d->displayId = [NSData data];
        } else if (bytes != NULL && sm_is_valid_utf8(bytes, (size_t)n)) {
            d->displayId = [NSData dataWithBytes:bytes length:n];
        } else {
            *ok = false;
        }
    } else {
        *ok = false;
    }
    d->screen = sm_read_rect_ok(r, ok);
    d->ws = sm_read_u8_ok(r, ok);
    d->fullscreen = sm_read_bool_ok(r, ok) ? YES : NO;
    uint16_t ws_n = sm_read_u16_ok(r, ok);
    if (*ok && ws_n > WO_MAX_WORKSPACES) {
        *ok = false;
    }
    NSMutableArray<SmWoWorkspace *> *workspaces = [NSMutableArray arrayWithCapacity:*ok ? ws_n : 0u];
    for (uint16_t i = 0; *ok && i < ws_n; i++) {
        SmWoWorkspace *w = [SmWoWorkspace new];
        w->ws = sm_read_u8_ok(r, ok);
        w->label = sm_read_nsstring_ok(r, ok);
        w->windows = sm_read_u16_ok(r, ok);
        w->onThisDisplay = sm_read_bool_ok(r, ok) ? YES : NO;
        w->visible = sm_read_bool_ok(r, ok) ? YES : NO;
        w->display = sm_read_u16_ok(r, ok);
        uint8_t app_n = sm_read_u8_ok(r, ok);
        if (*ok && app_n > WO_HINT_APPS) {
            *ok = false;
            break;
        }
        NSMutableArray<NSString *> *apps = [NSMutableArray arrayWithCapacity:*ok ? app_n : 0u];
        for (uint8_t k = 0; *ok && k < app_n; k++) {
            [apps addObject:sm_read_nsstring_ok(r, ok)];
        }
        w->apps = apps;
        if (*ok && !wo_valid_workspace(w->ws)) {
            *ok = false;
        }
        [workspaces addObject:w];
    }
    d->workspaces = workspaces;
    uint16_t win_n = sm_read_u16_ok(r, ok);
    if (*ok && win_n > WO_MAX_WINDOWS) {
        *ok = false;
    }
    NSMutableArray<SmWoWindow *> *windows = [NSMutableArray arrayWithCapacity:*ok ? win_n : 0u];
    for (uint16_t i = 0; *ok && i < win_n; i++) {
        SmWoWindow *w = [SmWoWindow new];
        if (!sm_read_win_id(r, &w->window)) {
            *ok = false;
            break;
        }
        NSString *bundle = sm_read_opt_nsstring_ok(r, ok);
        w->bundle = bundle.length > 0 ? bundle : nil;
        w->frame = sm_read_rect_ok(r, ok);
        w->ws = sm_read_u8_ok(r, ok);
        w->flags = sm_read_u8_ok(r, ok);
        w->swaps = sm_read_u8_ok(r, ok);
        if (*ok && (!wo_valid_workspace(w->ws)
                    || (w->flags & (uint8_t)~kValidFlags) != 0
                    || (w->swaps & (uint8_t)~kValidSwaps) != 0)) {
            *ok = false;
        }
        [windows addObject:w];
    }
    d->windows = windows;
    if (*ok && !wo_valid_workspace(d->ws)) {
        *ok = false;
    }
    return d;
}

static SmWoCommand *wo_parse(const uint8_t *payload, size_t len) {
    if (payload == NULL && len > 0u) {
        return nil;
    }
    SmReader r;
    sm_reader_init(&r, payload, len);
    if (!sm_read_header(&r, SM_WIRE_WINDOW_OVERLAY)) {
        return nil;
    }
    bool ok = true;
    SmWoCommand *c = [SmWoCommand new];
    c->op = sm_read_u8_ok(&r, &ok);
    c->reduced = sm_read_bool_ok(&r, &ok) ? YES : NO;
    uint8_t display_n = sm_read_u8_ok(&r, &ok);
    if (!ok || c->op > SM_OVERLAY_OP_SHOW || display_n > WO_MAX_DISPLAYS) {
        return nil;
    }
    if (c->op == SM_OVERLAY_OP_HIDE && display_n != 0) {
        return nil;
    }
    NSMutableArray<SmWoDisplay *> *displays = [NSMutableArray arrayWithCapacity:display_n];
    for (uint8_t i = 0; ok && i < display_n; i++) {
        [displays addObject:wo_parse_display(&r, &ok)];
    }
    c->displays = displays;
    if (!ok || sm_reader_remaining(&r) != 0) {
        return nil;
    }
    return c;
}

/* ------------------------------------------------------------------------- */
/* Card plan: chips, tracks, buttons and how they flow (oracle `card::plan`)  */
/* ------------------------------------------------------------------------- */

@interface SmWoItem : NSObject {
@public
    uint8_t type;
    WoControl control;
    CGRect rect;
    uint8_t chipKind;
    BOOL on;
    NSString *text;
}
@end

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

@interface SmWoPlan : NSObject {
@public
    CGSize size;
    CGFloat inner;
    /* Tracks first, then chips and buttons; rects relative to the card's origin. */
    NSMutableArray<SmWoItem *> *items;
}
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
    group->labelWidth = label != nil ? WO_LABEL_PAD_L + ceil(sm_draw_text_width(label, wo_label_font())) + WO_LABEL_PAD_R : 0.0;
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
static SmWoPlan *wo_plan(SmWoWindow *window, SmWoDisplay *display) {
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
static NSString *wo_status(SmWoWindow *window, SmWoDisplay *display, WoControl control, NSMutableArray<NSString *> *notes,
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

static CGRect wo_local(SmRect r, SmRect screen) {
    return CGRectMake((CGFloat)r.x - (CGFloat)screen.x, (CGFloat)r.y - (CGFloat)screen.y, (CGFloat)r.width, (CGFloat)r.height);
}

static CGFloat wo_axis(CGFloat start, CGFloat length, CGFloat screen_length, CGFloat size) {
    CGFloat low = WO_EDGE_MARGIN;
    CGFloat high = fmax(screen_length - size - WO_EDGE_MARGIN, WO_EDGE_MARGIN);
    return round(fmin(fmax(start + (length - size) / 2.0, low), high));
}

/* Where the card's top-left goes, in display-local points. */
static CGPoint wo_place(SmRect screen, SmRect window, CGSize size, NSArray<NSValue *> *fronts) {
    CGRect display = CGRectMake(0.0, 0.0, (CGFloat)screen.width, (CGFloat)screen.height);
    CGRect frame = wo_local(window, screen);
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
/* ------------------------------------------------------------------------- */
/* Scene: one card and dim per active window, springing between windows      */
/* ------------------------------------------------------------------------- */

@interface SmWoBox : NSObject {
@public
    SmSpring spring;
}
@end

@implementation SmWoBox
@end

@class SmWoContentLayer;

@interface SmWoCard : NSObject {
@public
    SmWindowId window;
    SmWoWindow *model;
    SmWoPlan *plan;
    NSString *name;
    SmSpring opacity, scale;
    SmSpring x, y, w, h;
    SmSpring dimX, dimY, dimW, dimH;
    NSArray<NSValue *> *covers;
    BOOL leaving;
    NSMutableDictionary<NSNumber *, SmWoBox *> *hot;
    WoControl hotControl;
    WoControl hintControl;
    SmSpring hint;
    WoControl pressed;
    SmSpring press;
    SmDrawShadow *shadow;
    BOOL contentDirty;
    CALayer *dimLayer;
    CALayer *poseLayer;
    CALayer *shadowLayer;
    SmWoContentLayer *contentLayer;
    CGRect lastWash;
    NSArray<NSValue *> *lastCovers;
}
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

/* The windows in front of `index` that reach it, in display-local points (oracle `dim::dim`). */
static NSArray<NSValue *> *wo_fronts(SmWoDisplay *display, NSUInteger index, BOOL reaching_only) {
    NSMutableArray<NSValue *> *fronts = [NSMutableArray array];
    CGRect frame = wo_local(display->windows[index]->frame, display->screen);
    for (NSUInteger i = index + 1; i < display->windows.count; i++) {
        CGRect r = wo_local(display->windows[i]->frame, display->screen);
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

@interface SmWoScene : NSObject {
@public
    SmWoDisplay *display;
    BOOL reduced;
    NSMutableArray<SmWoCard *> *cards;
    CGFloat hairline;
    CGFloat shadowScale;
}
@end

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
        keep->plan = wo_plan(model, display);
        keep->name = model->bundle != nil ? wo_app_name(model->bundle) : @"";
        NSArray<NSValue *> *fronts = wo_fronts(display, (NSUInteger)index, NO);
        keep->covers = wo_fronts(display, (NSUInteger)index, YES);
        CGPoint origin = wo_place(display->screen, model->frame, keep->plan->size, fronts);
        CGRect frame = wo_local(model->frame, display->screen);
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
    NSString *says = wo_status(card->model, display, card->hintControl, notes, &apps);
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
            sm_draw_text(item->text, wo_label_font(), wo_faint(), r.origin.x + WO_TRACK_PAD + WO_LABEL_PAD_L,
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
/* ------------------------------------------------------------------------- */
/* Events                                                                    */
/* ------------------------------------------------------------------------- */

/* `SM_EVENT_OVERLAY_ACTION`: u8 cmd, win_id, u8 arg (ws_raw or `SM_DIR_*`). */
static void wo_emit(WoControl control, SmWindowId window) {
    uint8_t cmd = 0;
    uint8_t arg = 0;
    switch (control.kind) {
    case WO_CONTROL_SEND:
        cmd = SM_OVERLAY_CMD_MOVE_TO;
        arg = control.arg;
        break;
    case WO_CONTROL_FLOAT:
        cmd = SM_OVERLAY_CMD_TOGGLE_FLOAT;
        break;
    case WO_CONTROL_PIN:
        cmd = SM_OVERLAY_CMD_TOGGLE_PIN;
        break;
    case WO_CONTROL_FULLSCREEN:
        cmd = SM_OVERLAY_CMD_TOGGLE_FULLSCREEN;
        break;
    case WO_CONTROL_SWAP:
        cmd = SM_OVERLAY_CMD_SWAP;
        arg = control.arg;
        break;
    default:
        return;
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, cmd);
    sm_buf_put_win_id(&b, window);
    sm_buf_put_u8(&b, arg);
    if (!b.oom) {
        (void)sm_event_push((uint16_t)SM_EVENT_OVERLAY_ACTION, 0, b.data, (uint32_t)b.len, true);
    }
    sm_buf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* View and pooled overlay panels                                            */
/* ------------------------------------------------------------------------- */

static void wo_display_watch_update(void);
static void wo_pointer_watch_update(void);
static void wo_share_pointer(uint8_t slot, BOOL here, BOOL notifyPeers);

/* The panel whose display currently has a hovered window (or held card), shared so the others
 * drop back to nothing instead of the focused window (`-1` when none). */
static NSInteger g_wo_pointing = -1;

/* Live panels host layers in AppKit's bottom-up coordinates. Only the card face
 * (plus its one-pixel outline) needs a drawing surface. Its CTM never includes the
 * opacity/scale animation applied to the parent. */
@interface SmWoContentLayer : CALayer
@property(nonatomic, weak) SmWoScene *scene;
@property(nonatomic, weak) SmWoCard *card;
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

static void wo_sync_dim(SmWoCard *card, CGPoint origin, CGFloat scale) {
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

static void wo_sync_card(SmWoScene *scene, SmWoCard *card, CGPoint origin, uint32_t scale) {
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

@class SmWoPanel;

@interface SmWoView : NSView
@property(nonatomic, strong) SmWoScene *scene;
@property(nonatomic, weak) SmWoPanel *owner;
/* Origin of this view's bounded panel inside display-local flipped coordinates. */
@property(nonatomic, assign) CGPoint contentOrigin;
@end

@interface SmWoPanel : NSObject {
@public
    uint8_t slot;
    NSPanel *panel;
    SmWoView *view;
    SmWoScene *scene;
    SmDisplayLinkDriver *driver;
    SmHitRegionTracker *tracker;
    NSData *displayId;
    __weak NSScreen *attachedScreen;
    /* Full display rect in AppKit bottom-up screen coordinates; kept while `panel == nil`. */
    NSRect screenFrame;
    /* Current `panel` bounds in display-local flipped coordinates (`CGRectNull` when none). */
    CGRect panelLocalRect;
    BOOL leaving;
    BOOL sampling;
    uint64_t generation;
    BOOL hasPointer;
    SmWindowId pointerWindow;
    BOOL cardHover;
    SmWindowId cardWindow;
    NSInteger activeIndex;
    CGRect lastHit;
    BOOL pendingHitClear;
    /* The press started on the active card; a click fires only on release over the same
     * control of the same window, and the card stays latched until `mouseUp:`. */
    BOOL hasDown;
    uint8_t releasedSamples;
    SmWindowId downWindow;
    WoControl downControl;
    BOOL pointingCursor;
}
- (instancetype)initWithSlot:(uint8_t)slotIndex;
- (void)refresh:(BOOL)instant;
- (void)sample:(NSPoint)screenPoint inside:(BOOL)inside;
- (void)releaseNowNotifyPeers:(BOOL)notifyPeers;
- (void)pressAt:(CGPoint)p;
- (void)releaseAt:(CGPoint)p;
@end

@implementation SmWoView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.layer = [CALayer layer];
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    }
    return self;
}

- (BOOL)isOpaque {
    return NO;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return NO;
}

- (void)syncLayersAtScale:(CGFloat)backingScale {
    SmWoScene *scene = self.scene;
    if (scene == nil) {
        return;
    }
    uint32_t scale = (uint32_t)fmin(4, fmax(1, round(backingScale)));
    scene->hairline = 1.0 / scale;
    scene->shadowScale = 1.0;
    CGPoint origin = self.contentOrigin;
    origin.y += self.bounds.size.height;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.contentsScale = scale;
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    SmWoCard *active = [scene activeCard];
    for (SmWoCard *card in scene->cards) {
        wo_sync_dim(card, origin, scale);
        wo_sync_card(scene, card, origin, scale);
        if (card != active) {
            [layers addObject:card->dimLayer];
        }
    }
    if (active != nil) {
        [layers addObject:active->dimLayer];
    }
    for (SmWoCard *card in scene->cards) {
        if (card != active) {
            [layers addObject:card->poseLayer];
        }
    }
    if (active != nil) {
        [layers addObject:active->poseLayer];
    }
    if (![self.layer.sublayers isEqualToArray:layers]) {
        self.layer.sublayers = layers;
    }
    [CATransaction commit];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self syncLayersAtScale:self.window.backingScaleFactor];
}

- (CGPoint)scenePointForEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    CGPoint origin = self.contentOrigin;
    return CGPointMake(p.x + origin.x, self.bounds.size.height - p.y + origin.y);
}

- (void)mouseDown:(NSEvent *)event {
    [self.owner pressAt:[self scenePointForEvent:event]];
}

- (void)mouseUp:(NSEvent *)event {
    [self.owner releaseAt:[self scenePointForEvent:event]];
}

- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
}

@end

@implementation SmWoPanel

- (instancetype)initWithSlot:(uint8_t)slotIndex {
    self = [super init];
    if (self) {
        slot = slotIndex;
        scene = [SmWoScene new];
        screenFrame = NSZeroRect;
        panelLocalRect = CGRectNull;
        activeIndex = -1;
        downControl = kWoNoControl;
        lastHit = CGRectNull;
    }
    return self;
}

- (void)createPanel:(NSRect)frame {
    NSString *title = slot == 0 ? @"Spaceman Window Overlay"
                                : [NSString stringWithFormat:@"Spaceman Window Overlay %u", (unsigned)slot + 1u];
    panel = sm_overlay_panel_create(title, frame, (NSWindowLevel)SM_LAYER_HUD);
    view = [[SmWoView alloc] initWithFrame:NSMakeRect(0.0, 0.0, frame.size.width, frame.size.height)];
    view.scene = scene;
    view.owner = self;
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    panel.contentView = view;
    __weak SmWoPanel *weakSelf = self;
    driver = [[SmDisplayLinkDriver alloc] initWithTick:^BOOL(CFTimeInterval dt) {
        SmWoPanel *strongSelf = weakSelf;
        return strongSelf != nil ? [strongSelf tick:dt] : NO;
    }];
    tracker = [[SmHitRegionTracker alloc] initWithPanel:panel
                                               onSample:^(NSPoint screenPoint, BOOL inside) {
                                                   [weakSelf sample:screenPoint inside:inside];
                                               }];
    lastHit = CGRectNull;
    pendingHitClear = NO;
}

- (void)revealPanel {
    NSPanel *p = panel;
    if (p == nil) {
        return;
    }
    p.alphaValue = 0.0;
    [p orderFrontRegardless];
    [NSAnimationContext
        runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = SM_OVERLAY_REVEAL_FADE;
            p.animator.alphaValue = 1.0;
        }
        completionHandler:nil];
}

- (void)releasePanelSurface {
    [tracker invalidate];
    tracker = nil;
    [driver invalidate];
    driver = nil;
    if (view != nil) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        view.layer.sublayers = nil;
        [CATransaction commit];
        view.scene = nil;
        view.owner = nil;
        view = nil;
    }
    if (panel != nil) {
        panel.ignoresMouseEvents = YES;
        sm_overlay_panel_release(&panel);
    }
    panelLocalRect = CGRectNull;
    lastHit = CGRectNull;
    pendingHitClear = NO;
}

- (void)orderOutEmpty {
    if (panel == nil && view == nil && driver == nil && tracker == nil) {
        return;
    }
    [self clearPress];
    [self setPointingCursor:NO];
    [self releasePanelSurface];
    wo_pointer_watch_update();
    wo_display_watch_update();
}

- (CGRect)desiredPanelLocalRect {
    if (!(screenFrame.size.width > 0.0) || !(screenFrame.size.height > 0.0)) {
        return CGRectNull;
    }
    CGRect bounds = [scene panelBounds];
    if (CGRectIsNull(bounds) || !(bounds.size.width > 0.0) || !(bounds.size.height > 0.0)) {
        return CGRectNull;
    }
    CGRect displayBounds = CGRectMake(0.0, 0.0, screenFrame.size.width, screenFrame.size.height);
    CGRect clipped = CGRectIntersection(CGRectIntegral(bounds), displayBounds);
    if (CGRectIsNull(clipped) || !(clipped.size.width > 0.0) || !(clipped.size.height > 0.0)) {
        return CGRectNull;
    }
    return clipped;
}

/* Lazily creates and sizes `panel` to the union of live cards/dims clipped to `screenFrame`.
 * Grows immediately when content exceeds `panelLocalRect`; shrinks only when `allowShrink` is
 * YES (settled or instant/fresh) to avoid resizing the panel on every spring tick. */
- (BOOL)syncPanelFrameAllowShrink:(BOOL)allowShrink {
    CGRect desired = [self desiredPanelLocalRect];
    if (CGRectIsNull(desired)) {
        [self orderOutEmpty];
        return NO;
    }
    NSRect targetScreenRect = sm_overlay_screen_rect_from_view(screenFrame, desired);
    if (panel == nil) {
        NSScreen *screen = attachedScreen;
        if (screen == nil && displayId.length > 0) {
            screen = sm_screen_for_uuid((const uint8_t *)displayId.bytes, displayId.length);
            attachedScreen = screen;
        }
        if (screen == nil) {
            return NO;
        }
        [self createPanel:targetScreenRect];
        panelLocalRect = desired;
        view.contentOrigin = desired.origin;
        [driver attachToScreen:screen];
        wo_pointer_watch_update();
        wo_display_watch_update();
        return YES;
    }
    BOOL needResize = CGRectIsNull(panelLocalRect)
        || (allowShrink ? !CGRectEqualToRect(panelLocalRect, desired)
                        : !CGRectContainsRect(panelLocalRect, desired));
    if (needResize) {
        panelLocalRect = desired;
        view.contentOrigin = desired.origin;
        if (!NSEqualRects(panel.frame, targetScreenRect)) {
            [panel setFrame:targetScreenRect display:NO];
        }
    }
    return YES;
}

- (void)kickCard {
    if (scene->cards.count == 0 || panel == nil) {
        return;
    }
    [view syncLayersAtScale:panel.backingScaleFactor];
    [driver start];
}

- (void)clearPress {
    if (hasDown || downControl.kind != WO_CONTROL_NONE) {
        hasDown = NO;
        releasedSamples = 0u;
        downControl = kWoNoControl;
        memset(&downWindow, 0, sizeof(downWindow));
        [scene setPressed:kWoNoControl];
        [tracker setCaptured:NO];
    }
}

- (void)setPointingCursor:(BOOL)pointing {
    if (pointingCursor == pointing) {
        return;
    }
    pointingCursor = pointing;
    if (pointing) {
        [NSCursor.pointingHandCursor set];
    } else {
        [NSCursor.arrowCursor set];
    }
}

- (BOOL)containsWindow:(SmWindowId)win {
    SmWoDisplay *display = scene->display;
    if (display == nil) {
        return NO;
    }
    for (SmWoWindow *window in display->windows) {
        if (sm_win_id_equal(window->window, win)) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)hasHoveredWindow {
    return !leaving && scene->display != nil && (hasPointer || cardHover);
}

- (void)syncHitRect {
    CGRect card = scene->display != nil && !leaving && panel != nil ? [scene cardRect] : CGRectNull;
    if (!pendingHitClear && CGRectEqualToRect(card, lastHit)) {
        return;
    }
    pendingHitClear = NO;
    lastHit = card;
    NSArray<NSValue *> *rects = @[];
    if (!CGRectIsNull(card) && panel != nil) {
        rects = @[ [NSValue valueWithRect:sm_overlay_screen_rect_from_view(screenFrame, card)] ];
    }
    [tracker setHitRects:rects];
}

- (BOOL)tick:(CFTimeInterval)dt {
    BOOL moving = [scene step:dt];
    if (scene->cards.count == 0) {
        if (leaving) {
            [self releaseNowNotifyPeers:YES];
        } else if (panel != nil) {
            [self orderOutEmpty];
        }
        return NO;
    }
    if (panel != nil && ![self syncPanelFrameAllowShrink:(!moving && !leaving)]) {
        if (leaving) {
            [self releaseNowNotifyPeers:YES];
        }
        return NO;
    }
    [self syncHitRect];
    [view syncLayersAtScale:panel.backingScaleFactor];
    return moving;
}

/* The window the card belongs to: the card's own while the pointer is on it (or held), else
 * the one under the pointer, else (with the pointer on no window anywhere) the focused one. */
- (NSInteger)computeActive {
    SmWoDisplay *display = scene->display;
    if (display == nil) {
        return -1;
    }
    NSArray<SmWoWindow *> *windows = display->windows;
    if (cardHover) {
        for (NSUInteger i = 0; i < windows.count; i++) {
            if (sm_win_id_equal(windows[i]->window, cardWindow)) {
                return (NSInteger)i;
            }
        }
    }
    if (hasPointer) {
        for (NSUInteger i = 0; i < windows.count; i++) {
            if (sm_win_id_equal(windows[i]->window, pointerWindow)) {
                return (NSInteger)i;
            }
        }
    }
    if (g_wo_pointing >= 0 && g_wo_pointing != (NSInteger)slot) {
        return -1;
    }
    for (NSUInteger i = 0; i < windows.count; i++) {
        if ((windows[i]->flags & SM_OVERLAY_WIN_FOCUSED) != 0) {
            return (NSInteger)i;
        }
    }
    return -1;
}

- (void)refresh:(BOOL)instant {
    NSInteger index = [self computeActive];
    activeIndex = index;
    [scene setActive:index instant:instant];
    if (hasDown) {
        SmWoCard *active = [scene activeCard];
        if (active == nil || !sm_win_id_equal(active->window, downWindow)) {
            [self clearPress];
        }
    }
    if (index < 0) {
        [self setPointingCursor:NO];
    }
    if (scene->cards.count == 0) {
        [self syncHitRect];
        if (!leaving && panel != nil) {
            [self orderOutEmpty];
        }
        return;
    }
    if (!leaving && ![self syncPanelFrameAllowShrink:instant]) {
        [self syncHitRect];
        return;
    }
    [self syncHitRect];
    if (!leaving && panel != nil && !panel.isVisible) {
        [self revealPanel];
    }
    if (!leaving && panel != nil) {
        [tracker setActive:YES];
    }
    [self kickCard];
}

/* Reads the pointer at 120 Hz (through the hit tracker or shared idle timer) and follows it
 * across windows, including on displays that do not currently have a panel allocated. */
- (void)notePointer:(NSPoint)screenPoint inside:(BOOL)inside notifyPeers:(BOOL)notifyPeers {
    SmWoDisplay *display = scene->display;
    if (display == nil || !(screenFrame.size.width > 0.0) || !(screenFrame.size.height > 0.0)) {
        return;
    }
    BOOL onDisplay = sm_overlay_screen_contains_point(screenFrame, screenPoint);
    double px = screenPoint.x;
    double py = sm_primary_screen_height() - screenPoint.y;
    hasPointer = NO;
    if (onDisplay) {
        for (NSInteger i = (NSInteger)display->windows.count - 1; i >= 0; i--) {
            SmRect f = display->windows[(NSUInteger)i]->frame;
            if (px >= (double)f.x && px < (double)f.x + (double)f.width && py >= (double)f.y
                && py < (double)f.y + (double)f.height) {
                hasPointer = YES;
                pointerWindow = display->windows[(NSUInteger)i]->window;
                break;
            }
        }
    }
    if (hasDown && [self containsWindow:downWindow]) {
        cardHover = YES;
        cardWindow = downWindow;
    } else {
        SmWoCard *active = [scene activeCard];
        cardHover = inside && active != nil;
        if (cardHover) {
            cardWindow = active->window;
        }
    }
    wo_share_pointer(slot, [self hasHoveredWindow], notifyPeers);
}

- (void)sample:(NSPoint)screenPoint inside:(BOOL)inside {
    if (sampling) {
        return;
    }
    if (leaving || scene->display == nil
        || !(screenFrame.size.width > 0.0) || !(screenFrame.size.height > 0.0)) {
        [self setPointingCursor:NO];
        return;
    }
    sampling = YES;
    if (hasDown) {
        if ((NSEvent.pressedMouseButtons & 1u) == 0u) {
            /* Wait several 120 Hz run-loop turns (~50 ms) before treating a release as swallowed,
             * so a queued `mouseUp:` NSEvent after main-thread lag is not dropped. */
            if (++releasedSamples >= 6u) {
                [self clearPress];
                [self kickCard];
            }
        } else {
            releasedSamples = 0u;
        }
    }
    [self notePointer:screenPoint inside:inside notifyPeers:YES];
    NSInteger index = [self computeActive];
    if (index != activeIndex) {
        [self refresh:NO];
    }
    /* Recompute containment against `lastHit` because `refresh:` may have created or moved the
     * card (and re-entrant `sample:` calls are suppressed while `sampling` is YES). */
    NSPoint viewPt = sm_overlay_view_point_from_screen(screenFrame, screenPoint);
    BOOL nowInside = !CGRectIsNull(lastHit) && CGRectContainsPoint(lastHit, viewPt);
    WoControl hot = nowInside ? [scene controlAt:viewPt] : kWoNoControl;
    if ([scene setHot:hot instant:NO]) {
        [self kickCard];
    }
    [self setPointingCursor:(nowInside && !leaving && hot.kind != WO_CONTROL_NONE)];
    sampling = NO;
}

- (void)pressAt:(CGPoint)p {
    SmWoCard *card = [scene activeCard];
    if (card == nil || leaving) {
        [self clearPress];
        return;
    }
    hasDown = YES;
    releasedSamples = 0u;
    downWindow = card->window;
    cardHover = YES;
    cardWindow = card->window;
    [tracker setCaptured:YES];
    wo_share_pointer(slot, YES, YES);
    WoControl control = [scene controlAt:p];
    downControl = control;
    if (control.kind == WO_CONTROL_NONE) {
        return;
    }
    [scene setPressed:control];
    [self kickCard];
}

- (void)releaseAt:(CGPoint)p {
    BOOL wasDown = hasDown;
    WoControl pressed = downControl;
    SmWindowId pressedWindow = downWindow;
    [self clearPress];
    SmWoCard *card = [scene activeCard];
    if (wasDown && card != nil && pressed.kind != WO_CONTROL_NONE) {
        WoControl control = [scene controlAt:p];
        [self kickCard];
        if (sm_win_id_equal(card->window, pressedWindow) && wo_control_equal(control, pressed)) {
            /* Stays open: the next snapshot redraws the card with the change. */
            wo_emit(control, card->window);
        }
    }
    if (!leaving && scene->display != nil
        && screenFrame.size.width > 0.0 && screenFrame.size.height > 0.0) {
        NSPoint mouse = NSEvent.mouseLocation;
        NSPoint viewPt = sm_overlay_view_point_from_screen(screenFrame, mouse);
        BOOL inside = !CGRectIsNull(lastHit) && CGRectContainsPoint(lastHit, viewPt);
        [self sample:mouse inside:inside];
    }
}

- (void)keepHover {
    SmWoDisplay *display = scene->display;
    BOOL pointerShown = NO;
    BOOL cardShown = NO;
    BOOL downShown = NO;
    for (SmWoWindow *window in display->windows) {
        if (hasPointer && sm_win_id_equal(window->window, pointerWindow)) {
            pointerShown = YES;
        }
        if (cardHover && sm_win_id_equal(window->window, cardWindow)) {
            cardShown = YES;
        }
        if (hasDown && sm_win_id_equal(window->window, downWindow)) {
            downShown = YES;
        }
    }
    if (hasDown && !downShown) {
        [self clearPress];
    }
    hasPointer = pointerShown;
    cardHover = cardShown;
    wo_share_pointer(slot, [self hasHoveredWindow], NO);
}

/* Updates panel geometry, scene snapshot, and pointer seed without calling `refresh:` or
 * `[tracker setHitRects:]` yet, so `spaceman_mac_window_overlay_apply` can seed `g_wo_pointing`
 * across every display before any panel picks its active card. */
- (BOOL)prepareShow:(SmWoDisplay *)display
            reduced:(BOOL)reduced
      mouseLocation:(NSPoint)mouseLocation
           outFresh:(BOOL *)outFresh {
    NSScreen *screen = sm_screen_for_uuid((const uint8_t *)display->displayId.bytes, display->displayId.length);
    if (screen == nil) {
        [self releaseNowNotifyPeers:NO];
        return NO;
    }
    SmRect s = display->screen;
    if (s.width <= 0 || s.height <= 0) {
        [self releaseNowNotifyPeers:NO];
        return NO;
    }
    NSRect frame = NSRectFromCGRect(sm_appkit_from_rect(s, sm_primary_screen_height()));
    BOOL displayChanged = displayId == nil || ![displayId isEqualToData:display->displayId];
    BOOL fresh = scene->display == nil || leaving || displayChanged;
    generation++;
    leaving = NO;
    displayId = display->displayId;
    attachedScreen = screen;
    if (!NSEqualRects(screenFrame, frame)) {
        /* Clear mouse capture transiently without triggering synchronous tracker sampling
         * against the old `scene->display`; `finishShow:` sizes the panel and publishes the
         * new hit rect. */
        screenFrame = frame;
        panelLocalRect = CGRectNull;
        if (panel != nil) {
            panel.ignoresMouseEvents = YES;
        }
        lastHit = CGRectNull;
        pendingHitClear = YES;
    }
    if (driver != nil) {
        [driver attachToScreen:screen];
    }
    scene->display = display;
    scene->reduced = reduced;
    if (fresh) {
        [self clearPress];
        hasPointer = NO;
        cardHover = NO;
        activeIndex = -1;
        panelLocalRect = CGRectNull;
        pendingHitClear = YES;
        [scene->cards removeAllObjects];
        [self notePointer:mouseLocation inside:NO notifyPeers:NO];
    } else {
        [self keepHover];
    }
    if (outFresh != NULL) {
        *outFresh = fresh;
    }
    return YES;
}

- (void)finishShow:(BOOL)fresh mouseLocation:(NSPoint)mouseLocation {
    if (scene->display == nil) {
        return;
    }
    if (fresh) {
        [scene setHot:kWoNoControl instant:YES];
        [self setPointingCursor:NO];
    }
    BOOL wasVisible = panel != nil && panel.isVisible;
    [self refresh:NO];
    if (!fresh) {
        NSPoint viewPt = sm_overlay_view_point_from_screen(screenFrame, mouseLocation);
        BOOL inside = !CGRectIsNull(lastHit) && CGRectContainsPoint(lastHit, viewPt);
        WoControl hot = inside ? [scene controlAt:viewPt] : kWoNoControl;
        if ([scene setHot:hot instant:NO]) {
            [self kickCard];
        }
        [self setPointingCursor:(inside && !leaving && hot.kind != WO_CONTROL_NONE)];
    }
    if (fresh) {
        if (scene->cards.count > 0 && wasVisible && panel != nil) {
            [self revealPanel];
        } else if (scene->cards.count == 0 && panel != nil) {
            [self orderOutEmpty];
        }
    }
}

/* Fades out over `WO_LEAVE_FADE`, then releases the panel. Releases immediately if no panel is
 * allocated, it is unordered/empty, or its display already disconnected so a relocated panel
 * never fades over another. */
- (void)hideNotifyPeers:(BOOL)notifyPeers {
    if (leaving || (panel == nil && scene->display == nil && displayId == nil)) {
        return;
    }
    if (panel == nil || !panel.isVisible || scene->cards.count == 0
        || (displayId.length > 0
            && sm_screen_for_uuid((const uint8_t *)displayId.bytes, displayId.length) == nil)) {
        [self releaseNowNotifyPeers:notifyPeers];
        return;
    }
    leaving = YES;
    uint64_t gen = ++generation;
    hasPointer = NO;
    cardHover = NO;
    [self clearPress];
    [self setPointingCursor:NO];
    wo_share_pointer(slot, NO, notifyPeers);
    [tracker setActive:NO];
    [tracker setHitRects:@[]];
    lastHit = CGRectNull;
    pendingHitClear = NO;
    [scene setActive:-1 instant:NO];
    [self kickCard];
    NSPanel *p = panel;
    __weak SmWoPanel *weakSelf = self;
    [NSAnimationContext
        runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = WO_LEAVE_FADE;
            p.animator.alphaValue = 0.0;
        }
        completionHandler:^{
            SmWoPanel *strongSelf = weakSelf;
            if (strongSelf != nil && strongSelf->leaving && strongSelf->generation == gen) {
                [strongSelf releaseNowNotifyPeers:YES];
            }
        }];
}

- (void)releaseNowNotifyPeers:(BOOL)notifyPeers {
    generation++;
    leaving = NO;
    hasPointer = NO;
    cardHover = NO;
    activeIndex = -1;
    [self clearPress];
    [self setPointingCursor:NO];
    wo_share_pointer(slot, NO, notifyPeers);
    [self releasePanelSurface];
    [scene->cards removeAllObjects];
    scene->display = nil;
    displayId = nil;
    attachedScreen = nil;
    screenFrame = NSZeroRect;
    wo_pointer_watch_update();
    wo_display_watch_update();
}

@end

static SmWoPanel *g_wo_panels[SM_OVERLAY_POOL];
static id g_wo_display_observer;
static NSTimer *g_wo_pointer_timer;
static const NSTimeInterval kWoPointerSampleInterval = 1.0 / 120.0;

static void wo_share_pointer(uint8_t slot, BOOL here, BOOL notifyPeers) {
    NSInteger was = g_wo_pointing;
    if (here) {
        g_wo_pointing = (NSInteger)slot;
    } else if (was == (NSInteger)slot) {
        g_wo_pointing = -1;
    }
    if (!notifyPeers || g_wo_pointing == was) {
        return;
    }
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *peer = g_wo_panels[i];
        if (i != slot && peer != nil && !peer->leaving && peer->scene->display != nil) {
            [peer refresh:NO];
        }
    }
}

static SmWoPanel *wo_panel(uint8_t slot) {
    if (slot >= SM_OVERLAY_POOL) {
        return nil;
    }
    if (g_wo_panels[slot] == nil) {
        g_wo_panels[slot] = [[SmWoPanel alloc] initWithSlot:slot];
    }
    return g_wo_panels[slot];
}

/* Single shared 120 Hz sampler for active displays that currently have no panel allocated
 * (so moving the pointer onto a window on an inactive display lazily creates and reveals it). */
static void wo_pointer_sample(void) {
    NSPoint mouse = NSEvent.mouseLocation;
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p != nil && p->panel == nil && !p->leaving
            && p->scene->display != nil && p->scene->display->windows.count > 0) {
            [p sample:mouse inside:NO];
        }
    }
    wo_pointer_watch_update();
}

static void wo_pointer_watch_update(void) {
    BOOL need = NO;
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p != nil && p->panel == nil && !p->leaving
            && p->scene->display != nil && p->scene->display->windows.count > 0) {
            need = YES;
            break;
        }
    }
    if (need && g_wo_pointer_timer == nil) {
        g_wo_pointer_timer = [NSTimer timerWithTimeInterval:kWoPointerSampleInterval
                                                    repeats:YES
                                                      block:^(NSTimer *timer) {
            (void)timer;
            @autoreleasepool {
                wo_pointer_sample();
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:g_wo_pointer_timer forMode:NSRunLoopCommonModes];
    } else if (!need && g_wo_pointer_timer != nil) {
        [g_wo_pointer_timer invalidate];
        g_wo_pointer_timer = nil;
    }
}

/* Drops a slot whose display went away so it is never stranded on another one. */
static void wo_display_check(void) {
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p == nil || (p->panel == nil && p->scene->display == nil) || p->displayId.length == 0) {
            continue;
        }
        if (sm_screen_for_uuid((const uint8_t *)p->displayId.bytes, p->displayId.length) == nil) {
            [p releaseNowNotifyPeers:YES];
        }
    }
}

static void wo_display_watch_update(void) {
    BOOL any = NO;
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmWoPanel *p = g_wo_panels[i];
        if (p != nil && (p->panel != nil || p->scene->display != nil)) {
            any = YES;
            break;
        }
    }
    sm_overlay_screen_watch_update(&g_wo_display_observer, any, ^{
        wo_display_check();
    });
}

/* ------------------------------------------------------------------------- */
/* C ABI                                                                     */
/* ------------------------------------------------------------------------- */

int32_t spaceman_mac_window_overlay_apply(const uint8_t *payload, uint64_t payload_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (payload == NULL && payload_len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmWoCommand *c = wo_parse(payload, (size_t)payload_len);
        if (c == nil) {
            return SM_ERR_INVALID;
        }
        SmWoDisplay *assigned[SM_OVERLAY_POOL] = { nil };
        BOOL used[SM_OVERLAY_POOL] = { NO };
        if (c->op == SM_OVERLAY_OP_SHOW) {
            NSUInteger count = c->displays.count;
            /* Match active panels by `displayId` first (oracle `overlay::assign_panels`). */
            for (NSUInteger i = 0; i < count; i++) {
                SmWoDisplay *d = c->displays[i];
                for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                    SmWoPanel *p = g_wo_panels[s];
                    if (assigned[s] == nil && p != nil && p->scene->display != nil && !p->leaving
                        && p->displayId != nil && [p->displayId isEqualToData:d->displayId]) {
                        assigned[s] = d;
                        used[i] = YES;
                        break;
                    }
                }
            }
            /* Reuse leaving panels with the same `displayId` before arbitrary free slots. */
            for (NSUInteger i = 0; i < count; i++) {
                if (used[i]) {
                    continue;
                }
                SmWoDisplay *d = c->displays[i];
                for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                    SmWoPanel *p = g_wo_panels[s];
                    if (assigned[s] == nil && p != nil && p->displayId != nil
                        && [p->displayId isEqualToData:d->displayId]) {
                        assigned[s] = d;
                        used[i] = YES;
                        break;
                    }
                }
            }
            /* Place remaining displays in free or leaving slots, else any unassigned slot. */
            for (NSUInteger i = 0; i < count; i++) {
                if (used[i]) {
                    continue;
                }
                SmWoDisplay *d = c->displays[i];
                NSInteger pick = -1;
                for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                    SmWoPanel *p = g_wo_panels[s];
                    if (assigned[s] == nil && (p == nil || p->scene->display == nil || p->leaving)) {
                        pick = (NSInteger)s;
                        break;
                    }
                }
                if (pick < 0) {
                    for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
                        if (assigned[s] == nil) {
                            pick = (NSInteger)s;
                            break;
                        }
                    }
                }
                if (pick >= 0) {
                    assigned[pick] = d;
                    used[i] = YES;
                }
            }
        }
        for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
            if (assigned[s] == nil) {
                [g_wo_panels[s] hideNotifyPeers:NO];
            }
        }
        NSPoint mouse = NSEvent.mouseLocation;
        BOOL prepared[SM_OVERLAY_POOL] = { NO };
        BOOL fresh[SM_OVERLAY_POOL] = { NO };
        for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
            if (assigned[s] != nil) {
                prepared[s] = [wo_panel(s) prepareShow:assigned[s]
                                               reduced:c->reduced
                                         mouseLocation:mouse
                                              outFresh:&fresh[s]];
            }
        }
        for (uint8_t s = 0; s < SM_OVERLAY_POOL; s++) {
            if (prepared[s]) {
                [g_wo_panels[s] finishShow:fresh[s] mouseLocation:mouse];
            }
        }
        wo_pointer_watch_update();
        wo_display_watch_update();
    }
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Headless preview wrapper (kept separate from production `SmWoView`)       */
/* ------------------------------------------------------------------------- */

/* Mock desktop for the headless preview only: light and dark window slabs at each frame. */
static void wo_draw_mock_windows(CGContextRef ctx, SmWoDisplay *display, CGFloat shadowScale) {
    NSUInteger index = 0;
    for (SmWoWindow *window in display->windows) {
        CGRect r = wo_local(window->frame, display->screen);
        BOOL light = (index % 2u) == 0u;
        CGPathRef path = sm_draw_create_round_path(r, 10.0);
        sm_draw_cast_shadow(ctx, path, 8.0, 24.0, sm_draw_black(0.30), shadowScale);
        sm_draw_fill_round(ctx, r, 10.0, light ? sm_draw_rgb(0xf4f4f6u, 1.0) : sm_draw_rgb(0x26282cu, 1.0));
        CGRect bar = CGRectMake(r.origin.x, r.origin.y, r.size.width, fmin(28.0, r.size.height));
        CGContextSaveGState(ctx);
        if (path != NULL) {
            CGContextAddPath(ctx, path);
            CGContextClip(ctx);
        }
        sm_draw_fill_round(ctx, bar, 0.0, light ? sm_draw_rgb(0xe6e6eau, 1.0) : sm_draw_rgb(0x1d1f22u, 1.0));
        for (int k = 0; k < 3; k++) {
            sm_draw_fill_round(ctx, CGRectMake(r.origin.x + 12.0 + 20.0 * k, r.origin.y + 8.0, 12.0, 12.0), 6.0,
                               light ? sm_draw_black(0.14) : sm_draw_white(0.16));
        }
        CGContextRestoreGState(ctx);
        sm_draw_stroke_round_inside(ctx, r, 10.0, 0.5, light ? sm_draw_black(0.12) : sm_draw_white(0.12));
        if (path != NULL) {
            CGPathRelease(path);
        }
        index++;
    }
}

@interface SmWoPreviewView : NSView
@property(nonatomic, strong) SmWoScene *scene;
@property(nonatomic, assign) CGFloat fit;
@end

@implementation SmWoPreviewView

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)isOpaque {
    return NO;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    SmWoScene *scene = self.scene;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL || scene == nil) {
        return;
    }
    CGFloat fit = self.fit > 0.0 ? self.fit : 1.0;
    sm_draw_metrics_for_view(self, ctx, fit, &scene->hairline, &scene->shadowScale);
    CGContextSaveGState(ctx);
    if (fit != 1.0) {
        CGContextScaleCTM(ctx, fit, fit);
    }
    if (scene->display != nil) {
        wo_draw_mock_windows(ctx, scene->display, scene->shadowScale);
    }
    [scene drawInContext:ctx];
    CGContextRestoreGState(ctx);
}

@end

/* Headless overlay for `spaceman_mac_render_preview_png`: the first display's mock desktop
 * under the real dim and card, settled, fitted into `size`. No window, no NSApp. */
NSView *sm_preview_build_window_overlay(const uint8_t *payload, size_t len, CGSize size) {
    if (payload == NULL || !(size.width > 0.0) || !(size.height > 0.0)) {
        return nil;
    }
    SmWoCommand *c = wo_parse(payload, len);
    if (c == nil) {
        return nil;
    }
    SmWoScene *scene = [SmWoScene new];
    scene->reduced = c->reduced;
    CGFloat fit = 1.0;
    if (c->op == SM_OVERLAY_OP_SHOW && c->displays.count > 0) {
        SmWoDisplay *display = c->displays.firstObject;
        scene->display = display;
        if (display->screen.width > 0 && display->screen.height > 0) {
            fit = fmin(size.width / (CGFloat)display->screen.width, size.height / (CGFloat)display->screen.height);
        }
        NSInteger active = -1;
        for (NSUInteger i = 0; i < display->windows.count; i++) {
            if ((display->windows[i]->flags & SM_OVERLAY_WIN_FOCUSED) != 0) {
                active = (NSInteger)i;
                break;
            }
        }
        [scene setActive:active instant:YES];
        [scene settleAll];
    }
    SmWoPreviewView *view = [[SmWoPreviewView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    view.scene = scene;
    view.fit = fit > 0.0 ? fit : 1.0;
    return view;
}

/* A flipped input with a green stretch row and a red mirror row makes an inverted
 * contentsCenter visible even if the source and destination are both upright. */
static BOOL wo_test_shadow_center(void) {
    CGContextRef bitmap = sm_draw_create_shadow_bitmap(NULL, 4, 10, 1);
    if (bitmap == NULL) {
        return NO;
    }
    CGRect center = CGRectMake(0, 2, 4, 1);
    CGContextSetRGBFillColor(bitmap, 0, 1, 0, 1);
    CGContextFillRect(bitmap, center);
    CGContextSetRGBFillColor(bitmap, 1, 0, 0, 1);
    CGContextFillRect(bitmap, CGRectMake(0, 7, 4, 1));
    SmDrawShadow *shadow = [[SmDrawShadow alloc] initWithBitmap:bitmap scale:1 center:center];
    CGContextRelease(bitmap);
    if (fabs(shadow.contentsCenter.origin.y - 0.7) > 1e-6) {
        return NO;
    }
    CALayer *layer = [CALayer layer];
    layer.frame = CGRectMake(0, 0, 4, 20);
    layer.contents = (__bridge id)shadow.image;
    layer.contentsCenter = shadow.contentsCenter;
    uint32_t pixels[20][4] = {0};
    CGContextRef output = sm_draw_create_shadow_bitmap(pixels, 4, 20, 1);
    if (output == NULL) {
        return NO;
    }
    [layer renderInContext:output];
    CGContextRelease(output);
    /* Linear filtering can reduce alpha at the midpoint of a one-pixel strip. */
    uint32_t pixel = pixels[10][2];
    return ((pixel >> 8) & 0xffu) > 127u && ((pixel >> 16) & 0xffu) < 128u;
}

SM_TEST_HOOK uint32_t spaceman_mac_test_wo_layers(void) {
    @autoreleasepool {
        uint32_t bits = wo_test_shadow_center() ? 1u : 0u;
        SmWoContentLayer *content = [SmWoContentLayer layer];
        /* A detached layer can return nil by default. Supply an action to suppress. */
        content.actions = @{ @"contents": [CABasicAnimation animationWithKeyPath:@"contents"] };
        if ([content actionForKey:@"contents"] == nil) {
            bits |= 2u;
        }
        if (![NSThread isMainThread]) {
            return bits;
        }
        NSRect frame = NSMakeRect(0, 0, 200, 200);
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered defer:YES];
        SmWoView *view = [[SmWoView alloc] initWithFrame:frame];
        panel.contentView = view;
        [view.layer addSublayer:content];
        [panel displayIfNeeded];
        if (panel != nil && view.layer != nil && !view.layer.geometryFlipped && !content.contentsAreFlipped) {
            bits |= 4u;
        }
        [panel setFrame:NSMakeRect(10, 10, 240, 220) display:NO];
        if (content.superlayer == view.layer && !view.layer.geometryFlipped && !content.contentsAreFlipped) {
            bits |= 8u;
        }
        return bits;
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
SM_TEST_HOOK int32_t spaceman_mac_test_wo_decode(
    const uint8_t *payload, uint64_t payload_len,
    uint32_t *out_counts, uint64_t out_cap
) {
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    if (out_counts != NULL && out_cap < 6u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        SmWoCommand *c = wo_parse(payload, (size_t)payload_len);
        if (c == nil) {
            return SM_ERR_INVALID;
        }
        if (out_counts != NULL) {
            uint32_t total_ws = 0u;
            uint32_t total_apps = 0u;
            uint32_t total_wins = 0u;
            for (SmWoDisplay *d in c->displays) {
                total_ws += (uint32_t)d->workspaces.count;
                for (SmWoWorkspace *w in d->workspaces) {
                    total_apps += (uint32_t)w->apps.count;
                }
                total_wins += (uint32_t)d->windows.count;
            }
            out_counts[0] = (uint32_t)c->op;
            out_counts[1] = c->reduced ? 1u : 0u;
            out_counts[2] = (uint32_t)c->displays.count;
            out_counts[3] = total_ws;
            out_counts[4] = total_apps;
            out_counts[5] = total_wins;
        }
        return SM_OK;
    }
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
        SmWoPlan *wide = wo_plan(wide_win, d1);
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
        SmWoPlan *narrow = wo_plan(narrow_win, d2);
        if (!wo_test_plan_valid(narrow, &tracks, &chips, &buttons)
            || tracks != 1u || chips != 6u || buttons != 7u
            || !(narrow->size.height > wide->size.height)
            || !(narrow->size.width < wide->size.width)) {
            return 2;
        }
        SmWoWindow *float_win = wo_test_make_win(
            3u, (SmRect){ 20, 20, 500, 400 }, 1u, SM_OVERLAY_WIN_FLOATING, 0u
        );
        SmWoPlan *floating = wo_plan(float_win, d1);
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
        SmWoPlan *multi = wo_plan(wide_win, dm);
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
        CGPoint centered = wo_place(screen, (SmRect){ 320, 150, 800, 600 }, card, @[]);
        CGPoint top_left = wo_place(screen, (SmRect){ -100, -50, 200, 100 }, card, @[]);
        CGPoint bot_right = wo_place(screen, (SmRect){ 1350, 850, 300, 200 }, card, @[]);
        SmRect second = { 1440, 0, 1440, 900 };
        CGPoint on_second = wo_place(second, (SmRect){ 1760, 150, 800, 600 }, card, @[]);
        if (fabs(centered.x - 610.0) > 0.5 || fabs(centered.y - 408.0) > 0.5
            || top_left.x != WO_EDGE_MARGIN || top_left.y != WO_EDGE_MARGIN
            || bot_right.x != 1440.0 - card.width - WO_EDGE_MARGIN
            || bot_right.y != 900.0 - card.height - WO_EDGE_MARGIN
            || fabs(on_second.x - centered.x) > 0.5 || fabs(on_second.y - centered.y) > 0.5) {
            return 5;
        }

        /* 6. Overlapping cover shifts card into the uncovered strip; full cover stays clamped;
         *    `wo_fronts(..., YES)` caps at WO_MAX_COVERS. */
        SmRect back = { 100, 100, 1000, 600 };
        CGRect left_cover = CGRectMake(100.0, 100.0, 500.0, 600.0);
        CGPoint shifted = wo_place(
            screen, back, card, @[ [NSValue valueWithRect:NSRectFromCGRect(left_cover)] ]
        );
        CGRect placed = CGRectMake(shifted.x, shifted.y, card.width, card.height);
        if (CGRectIntersectsRect(placed, left_cover)
            || shifted.x < 600.0 || CGRectGetMaxX(placed) > 1440.0 - WO_EDGE_MARGIN
            || shifted.y < WO_EDGE_MARGIN || CGRectGetMaxY(placed) > 900.0 - WO_EDGE_MARGIN) {
            return 6;
        }
        CGRect full_cover = CGRectMake(0.0, 0.0, 1440.0, 900.0);
        CGPoint buried = wo_place(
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
        NSArray<NSValue *> *covers = wo_fronts(d1, 0u, YES);
        NSArray<NSValue *> *all_fronts = wo_fronts(d1, 0u, NO);
        if (covers.count != WO_MAX_COVERS || all_fronts.count != 10u) {
            return 8;
        }
        return 0;
    }
}
