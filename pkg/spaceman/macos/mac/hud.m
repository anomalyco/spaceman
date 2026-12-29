/* Workspace HUD: a non-activating capsule near the bottom (or top) edge of each display that
 * shows its row of workspaces with a marker on the visible one, plus the transient status
 * toast and the per-app right-click NSMenu. Port of oracle `agent/src/hud.rs` and
 * `agent/src/hud/{pill,icons,grow,menu}.rs`.
 *
 * Every pose, capsule width/scroll, marker edge and cell springs from where it is drawn
 * (`SmSpring`, critically damped), so a second switch mid-flight turns the motion around
 * instead of restarting it. The same `SmHudScene` drawing code renders the live panels and
 * the offscreen preview (`sm_preview_build_hud`), which needs no window and no NSApp.
 *
 * Privacy: only workspace labels, bundle IDs, app icons and toast messages are drawn here;
 * never a window title or document.
 */

#import "internal.h"
#import "overlay_draw.h"
#import "overlay_panel.h"
#include "spaceman_mac_test.h"

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

/* Panel and capsule geometry (oracle `hud.rs`, `hud/pill.rs`). */
#define HUD_PANEL_W         860.0
#define HUD_PILL_H          44.0
#define HUD_INNER           42.0
#define HUD_SHADOW_REACH    48.0
#define HUD_PANEL_H         (HUD_PILL_H + 2.0 * HUD_SHADOW_REACH)
#define HUD_CAPSULE_INSET   60.0
#define HUD_PANEL_MARGIN    (HUD_CAPSULE_INSET - HUD_SHADOW_REACH)
#define HUD_SHADOW_SIDE     32.0
#define HUD_MAX_ROW         (HUD_PANEL_W - 2.0 * HUD_SHADOW_SIDE - 2.0)

/* Motion (seconds, critically damped, zero bounce). */
#define HUD_FIRST_FADE      0.100
#define HUD_ENTER           0.10
#define HUD_EXIT            0.105
#define HUD_REST_SCALE      0.96
#define HUD_DROP            6.0
#define HUD_MARKER          0.115
#define HUD_MARKER_LEAD     0.16
#define HUD_MARKER_TRAIL    0.20
#define HUD_ROW             0.12
#define HUD_GROUP           0.095
#define HUD_SETTLE_IN       0.18
#define HUD_SETTLE_OUT      0.14
#define HUD_PRESENCE_SCALE  0.9
#define HUD_CLIPPED_FADE    24.0
#define HUD_EDGE_FADE       6.0
#define HUD_SCRUB_NUDGE     14.0

/* Icons style (oracle `hud/icons.rs`). */
#define HUD_ICONS_EDGE          15.0
#define HUD_ICONS_ICON          16.0
#define HUD_ICONS_ICON_GAP      4.0
#define HUD_ICONS_NUMBER_GAP    6.0
#define HUD_ICONS_GROUP_GAP     18.0
#define HUD_ICONS_PAD           9.0
#define HUD_ICONS_MARKER_H      30.0
#define HUD_ICONS_MARKER_RADIUS 15.0
#define HUD_ICONS_NUMBER_MIN_W  10.0
#define HUD_ICONS_EMPTY_MIN_W   (HUD_ICONS_MARKER_H - 2.0 * HUD_ICONS_PAD)
#define HUD_ICONS_DIM           0.42
#define HUD_ICONS_NUMBER_LH     16.0

/* Layouts style (oracle `hud/grow.rs`). */
#define HUD_LAYOUTS_SCREEN_W       50.0
#define HUD_LAYOUTS_SCREEN_H       32.0
#define HUD_LAYOUTS_PORTRAIT_W     (HUD_LAYOUTS_SCREEN_H * 1100.0 / 1500.0)
#define HUD_LAYOUTS_SMALL          0.62
#define HUD_LAYOUTS_GAP            8.0
#define HUD_LAYOUTS_EDGE           12.0
#define HUD_LAYOUTS_PAD            3.0
#define HUD_LAYOUTS_DIM            0.5
#define HUD_LAYOUTS_INSET          3.0
#define HUD_LAYOUTS_TILE_GAP       0.8
#define HUD_LAYOUTS_ICON_MAX       18.0
#define HUD_LAYOUTS_BEHIND_SCALE   0.7
#define HUD_LAYOUTS_BEHIND_OPACITY 0.55
#define HUD_LAYOUTS_BEHIND_GAP     3.0
#define HUD_LAYOUTS_MARKER_RADIUS  9.0

/* ------------------------------------------------------------------------- */
/* Fonts and app-icon wrapper (shared drawing lives in `overlay_draw.m`)     */
/* ------------------------------------------------------------------------- */

static NSFont *hud_number_font(void) {
    return [NSFont monospacedDigitSystemFontOfSize:13.0 weight:NSFontWeightSemibold];
}

static NSFont *hud_toast_font(void) {
    return [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
}

/* An app's icon in `r`, or its initial in a rounded square when it has none here. */
static void hud_draw_icon(CGContextRef ctx, NSString *bundle, CGRect r, CGFloat alpha) {
    NSString *name = bundle.length > 0 ? sm_icon_fallback_name(bundle) : nil;
    SmDrawIconFallback fallback = { 0.16, 0.6, 6.0, sm_draw_white(0.7) };
    sm_draw_app_icon(ctx, bundle, name, r, alpha, fallback);
}

/* ------------------------------------------------------------------------- */
/* SMW1 `SM_WIRE_HUD_COMMAND` model (matches `present.blood` byte for byte)  */
/* ------------------------------------------------------------------------- */

@interface SmHudTile : NSObject {
@public
    uint64_t key;
    SmRect rect;
    NSString *bundle;
}
@end

@implementation SmHudTile
@end

@interface SmHudEntry : NSObject {
@public
    uint8_t ws;
    NSString *label;
    BOOL fullscreen;
    BOOL hasFront;
    uint64_t frontKey;
    NSArray<SmHudTile *> *tiles;
    NSArray<NSString *> *floating;
    NSArray<NSString *> *apps;
}
- (SmHudTile *)front;
- (void)computeApps;
- (BOOL)isBehind:(NSString *)bundle current:(BOOL)current;
- (NSArray<NSString *> *)behindList;
@end

@implementation SmHudEntry

/* The tile in front of a Fullscreen Layout stack, else the first tile. */
- (SmHudTile *)front {
    if (hasFront) {
        for (SmHudTile *tile in tiles) {
            if (tile->key == frontKey) {
                return tile;
            }
        }
    }
    return tiles.firstObject;
}

/* Each app once, tiles then floating, at most 12 (oracle `icons::apps`). */
- (void)computeApps {
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    for (SmHudTile *tile in tiles) {
        if (tile->bundle != nil) {
            [all addObject:tile->bundle];
        }
    }
    [all addObjectsFromArray:floating];
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (NSString *bundle in all) {
        if (list.count == 12u) {
            break;
        }
        if (![list containsObject:bundle]) {
            [list addObject:bundle];
        }
    }
    SmHudTile *front = [self front];
    if (fullscreen && front != nil && front->bundle != nil && ![list containsObject:front->bundle] && list.count > 0) {
        list[list.count - 1] = front->bundle;
    }
    apps = list;
}

- (BOOL)isBehind:(NSString *)bundle current:(BOOL)current {
    if (!current || !fullscreen || tiles.count <= 1) {
        return NO;
    }
    SmHudTile *front = [self front];
    if (front == nil || front->bundle == nil) {
        return NO;
    }
    return ![bundle isEqualToString:front->bundle] && ![floating containsObject:bundle];
}

/* Fullscreen Layout's other apps, beside the one in front (oracle `grow::screen`). */
- (NSArray<NSString *> *)behindList {
    SmHudTile *front = [self front];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    for (SmHudTile *tile in tiles) {
        if ((front == nil || tile->key != front->key) && tile->bundle != nil) {
            [all addObject:tile->bundle];
        }
    }
    [all addObjectsFromArray:floating];
    for (NSString *bundle in all) {
        if (front != nil && front->bundle != nil && [bundle isEqualToString:front->bundle]) {
            continue;
        }
        if (![out containsObject:bundle]) {
            [out addObject:bundle];
        }
    }
    return out;
}

@end

@interface SmHudPanelUpdate : NSObject {
@public
    uint8_t slot;
    uint8_t action;
    NSData *displayId;
    BOOL shown;
    BOOL fresh;
    BOOL portrait;
    BOOL hasScrub;
    float scrub;
    uint8_t focus;
    NSArray<SmHudEntry *> *entries;
}
@end

@implementation SmHudPanelUpdate
@end

@interface SmHudMenuItem : NSObject {
@public
    uint8_t action;
    BOOL checked;
    NSString *title;
    NSString *symbol;
}
@end

@implementation SmHudMenuItem
@end

@interface SmHudCommand : NSObject {
@public
    uint8_t op;
    uint8_t style;
    uint8_t position;
    BOOL reduced;
    NSArray<SmHudPanelUpdate *> *panels;
    BOOL toastShown;
    BOOL toastPaused;
    NSString *toastMessage;
    uint8_t menuSlot;
    float menuX;
    float menuY;
    uint8_t menuWs;
    NSString *menuBundle;
    NSArray<SmHudMenuItem *> *menuItems;
}
@end

@implementation SmHudCommand
@end

static SmHudEntry *hud_parse_entry(SmReader *r, bool *ok) {
    SmHudEntry *e = [SmHudEntry new];
    e->ws = sm_read_u8_ok(r, ok);
    e->label = sm_read_nsstring_ok(r, ok);
    e->fullscreen = sm_read_u8_ok(r, ok) != 0;
    e->hasFront = sm_read_u8_ok(r, ok) != 0;
    e->frontKey = sm_read_u64_ok(r, ok);
    /* Consume unused `front_bundle` field to preserve SMW1 wire framing. */
    bool front_present = false;
    const uint8_t *front_bytes = NULL;
    uint32_t front_len = 0;
    if (*ok && !sm_read_opt_str(r, &front_present, &front_bytes, &front_len)) {
        *ok = false;
    }
    uint16_t tile_n = sm_read_u16_ok(r, ok);
    NSMutableArray<SmHudTile *> *tiles = [NSMutableArray array];
    for (uint16_t i = 0; *ok && i < tile_n; i++) {
        SmHudTile *tile = [SmHudTile new];
        tile->key = sm_read_u64_ok(r, ok);
        tile->rect = sm_read_rect_ok(r, ok);
        tile->bundle = sm_read_opt_nsstring_ok(r, ok);
        [tiles addObject:tile];
    }
    e->tiles = tiles;
    uint16_t float_n = sm_read_u16_ok(r, ok);
    NSMutableArray<NSString *> *floating = [NSMutableArray array];
    for (uint16_t i = 0; *ok && i < float_n; i++) {
        [floating addObject:sm_read_nsstring_ok(r, ok)];
    }
    e->floating = floating;
    if (*ok && (e->ws == SM_WORKSPACE_NONE || e->ws > SM_WORKSPACE_MAX)) {
        *ok = false;
    }
    if (*ok) {
        [e computeApps];
    }
    return e;
}

static SmHudPanelUpdate *hud_parse_panel(SmReader *r, bool *ok) {
    SmHudPanelUpdate *u = [SmHudPanelUpdate new];
    u->slot = sm_read_u8_ok(r, ok);
    u->action = sm_read_u8_ok(r, ok);
    const uint8_t *bytes = NULL;
    uint32_t n = 0;
    if (*ok && sm_read_str(r, &bytes, &n)) {
        u->displayId = [NSData dataWithBytes:bytes length:n];
    } else {
        *ok = false;
    }
    u->shown = sm_read_u8_ok(r, ok) != 0;
    u->fresh = sm_read_u8_ok(r, ok) != 0;
    u->portrait = sm_read_u8_ok(r, ok) != 0;
    u->hasScrub = sm_read_u8_ok(r, ok) != 0;
    u->scrub = sm_read_f32_ok(r, ok);
    u->focus = sm_read_u8_ok(r, ok);
    uint16_t ws_n = sm_read_u16_ok(r, ok);
    NSMutableArray<SmHudEntry *> *entries = [NSMutableArray array];
    for (uint16_t i = 0; *ok && i < ws_n; i++) {
        [entries addObject:hud_parse_entry(r, ok)];
    }
    u->entries = entries;
    if (*ok && (u->slot >= SM_OVERLAY_POOL || u->action > SM_HUD_PANEL_UPDATE || u->focus > SM_WORKSPACE_MAX)) {
        *ok = false;
    }
    if (*ok && !isfinite(u->scrub)) {
        u->hasScrub = NO;
    }
    return u;
}

static SmHudCommand *hud_parse(const uint8_t *payload, size_t len) {
    SmReader r;
    sm_reader_init(&r, payload, len);
    if (!sm_read_header(&r, SM_WIRE_HUD_COMMAND)) {
        return nil;
    }
    bool ok = true;
    SmHudCommand *c = [SmHudCommand new];
    c->op = sm_read_u8_ok(&r, &ok);
    c->style = sm_read_u8_ok(&r, &ok);
    c->position = sm_read_u8_ok(&r, &ok);
    c->reduced = sm_read_u8_ok(&r, &ok) != 0;
    if (!ok || c->style > SM_HUD_STYLE_LAYOUTS || c->position > SM_HUD_POS_TOP) {
        return nil;
    }
    switch (c->op) {
    case SM_HUD_OP_SYNC_DISPLAYS: {
        uint8_t panel_n = sm_read_u8_ok(&r, &ok);
        NSMutableArray<SmHudPanelUpdate *> *panels = [NSMutableArray array];
        for (uint8_t i = 0; ok && i < panel_n; i++) {
            [panels addObject:hud_parse_panel(&r, &ok)];
        }
        c->panels = panels;
        break;
    }
    case SM_HUD_OP_TOAST:
        c->toastShown = sm_read_u8_ok(&r, &ok) != 0;
        c->toastPaused = sm_read_u8_ok(&r, &ok) != 0;
        c->toastMessage = sm_read_nsstring_ok(&r, &ok);
        break;
    case SM_HUD_OP_SET_CONFIG:
        break;
    case SM_HUD_OP_SHOW_APP_MENU: {
        c->menuSlot = sm_read_u8_ok(&r, &ok);
        c->menuX = sm_read_f32_ok(&r, &ok);
        c->menuY = sm_read_f32_ok(&r, &ok);
        c->menuWs = sm_read_u8_ok(&r, &ok);
        c->menuBundle = sm_read_nsstring_ok(&r, &ok);
        uint8_t item_n = sm_read_u8_ok(&r, &ok);
        NSMutableArray<SmHudMenuItem *> *items = [NSMutableArray array];
        for (uint8_t i = 0; ok && i < item_n; i++) {
            SmHudMenuItem *item = [SmHudMenuItem new];
            item->action = sm_read_u8_ok(&r, &ok);
            item->checked = sm_read_u8_ok(&r, &ok) != 0;
            item->title = sm_read_nsstring_ok(&r, &ok);
            item->symbol = sm_read_nsstring_ok(&r, &ok);
            if (ok && item->action > SM_HUD_MENU_CLEAR_ROUTE) {
                ok = false;
            }
            [items addObject:item];
        }
        c->menuItems = items;
        if (ok && (c->menuSlot >= SM_OVERLAY_POOL
                   || c->menuWs == SM_WORKSPACE_NONE
                   || c->menuWs > SM_WORKSPACE_MAX
                   || !isfinite(c->menuX)
                   || !isfinite(c->menuY))) {
            ok = false;
        }
        break;
    }
    default:
        return nil;
    }
    if (!ok || sm_reader_remaining(&r) != 0) {
        return nil;
    }
    return c;
}
/* ------------------------------------------------------------------------- */
/* Scene: springs, layout and drawing shared by the live panels and preview  */
/* ------------------------------------------------------------------------- */

typedef struct HudShadow {
    CGFloat dy;
    CGFloat blur;
    CGFloat alpha;
} HudShadow;

/* Overlay elevation: the lowest layer's offset plus blur is `HUD_SHADOW_REACH`, its blur is
 * `HUD_SHADOW_SIDE`. */
static const HudShadow kHudShadows[4] = {
    { 0.5, 1.0, 0.30 },
    { 2.0, 4.0, 0.22 },
    { 6.0, 14.0, 0.26 },
    { 16.0, 32.0, 0.34 },
};

typedef void (^HudIconBlock)(NSString *bundle, CGRect rect, CGFloat alpha);
typedef void (^HudRectBlock)(CGRect rect);

/* Cached 4-layer capsule shadow: re-running four `CGContextSetShadowWithColor` blurs (up to
 * 32 pt) into a layer-backed `NSView` context on every display-link tick costs ~23 ms/frame.
 * A prototype pill (`2 * (22 + 48) + 4 = 144` pt wide, 48 pt margin) is rasterized once per
 * integer scale `1..4`, then stitched into a single seamless per-scene `CGImageRef` keyed on
 * `(pillWidthPx, scale)` so fractional positions and `0.96` pose scaling never show a seam. */
#define HUD_PILL_H_INT          44u
#define HUD_SHADOW_PAD          48u
#define HUD_SHADOW_CAP_PILL     70u
#define HUD_SHADOW_MID_PROTO    4u
#define HUD_SHADOW_PROTO_PILL   (2u * HUD_SHADOW_CAP_PILL + HUD_SHADOW_MID_PROTO)
#define HUD_SHADOW_MAX_PILL_PT  1024u
#define HUD_SHADOW_MAX_SCALE    4u

typedef struct {
    CGImageRef image;
    size_t pillWidthPx;
    uint32_t scale;
} HudShadowCache;

static pthread_mutex_t g_hud_shadow_mutex = PTHREAD_MUTEX_INITIALIZER;
static uint32_t *g_hud_shadow_protos[HUD_SHADOW_MAX_SCALE];

static void hud_shadow_cache_clear(HudShadowCache *cache) {
    if (cache == NULL) {
        return;
    }
    if (cache->image != NULL) {
        CGImageRelease(cache->image);
        cache->image = NULL;
    }
    cache->pillWidthPx = 0u;
    cache->scale = 0u;
}

static void hud_draw_shadows_direct(CGContextRef ctx, CGRect pill, CGFloat shadowScale) {
    CGPathRef path = sm_draw_create_round_path(pill, HUD_PILL_H / 2.0);
    if (path == NULL) {
        return;
    }
    for (size_t i = 0; i < sizeof(kHudShadows) / sizeof(kHudShadows[0]); i++) {
        sm_draw_cast_shadow(ctx, path, kHudShadows[i].dy, kHudShadows[i].blur,
                            sm_draw_black(kHudShadows[i].alpha), shadowScale);
    }
    CGPathRelease(path);
}

static const uint32_t *hud_shadow_proto(uint32_t scale) {
    if (scale == 0u || scale > HUD_SHADOW_MAX_SCALE) {
        return NULL;
    }
    size_t idx = (size_t)(scale - 1u);
    pthread_mutex_lock(&g_hud_shadow_mutex);
    uint32_t *pixels = g_hud_shadow_protos[idx];
    if (pixels == NULL) {
        size_t pw = (size_t)(HUD_SHADOW_PROTO_PILL + 2u * HUD_SHADOW_PAD) * (size_t)scale;
        size_t ph = (size_t)(HUD_PILL_H_INT + 2u * HUD_SHADOW_PAD) * (size_t)scale;
        pixels = (uint32_t *)calloc(pw * ph, sizeof(uint32_t));
        if (pixels != NULL) {
            CGContextRef ctx = sm_draw_create_shadow_bitmap(pixels, pw, ph, scale);
            if (ctx != NULL) {
                hud_draw_shadows_direct(
                    ctx,
                    CGRectMake((CGFloat)HUD_SHADOW_PAD, (CGFloat)HUD_SHADOW_PAD,
                               (CGFloat)HUD_SHADOW_PROTO_PILL, HUD_PILL_H),
                    (CGFloat)scale
                );
                CGContextRelease(ctx);
                g_hud_shadow_protos[idx] = pixels;
            } else {
                free(pixels);
                pixels = NULL;
            }
        }
    }
    pthread_mutex_unlock(&g_hud_shadow_mutex);
    return pixels;
}

static CGImageRef hud_shadow_cache_image(HudShadowCache *cache, size_t pill_w_px, uint32_t scale) {
    if (cache == NULL || pill_w_px == 0u || scale == 0u || scale > HUD_SHADOW_MAX_SCALE) {
        return NULL;
    }
    if (cache->image != NULL && cache->pillWidthPx == pill_w_px && cache->scale == scale) {
        return cache->image;
    }
    size_t pad_px = (size_t)HUD_SHADOW_PAD * (size_t)scale;
    size_t sw = pill_w_px + 2u * pad_px;
    size_t sh = (size_t)(HUD_PILL_H_INT + 2u * HUD_SHADOW_PAD) * (size_t)scale;
    size_t cap_pill_px = (size_t)HUD_SHADOW_CAP_PILL * (size_t)scale;
    CGImageRef img = NULL;
    if (pill_w_px >= 2u * cap_pill_px) {
        const uint32_t *proto = hud_shadow_proto(scale);
        if (proto != NULL) {
            CGContextRef sc = sm_draw_create_shadow_bitmap(NULL, sw, sh, scale);
            if (sc != NULL) {
                uint32_t *dst_base = (uint32_t *)CGBitmapContextGetData(sc);
                size_t stride_px = CGBitmapContextGetBytesPerRow(sc) / sizeof(uint32_t);
                if (dst_base != NULL && stride_px >= sw) {
                    size_t cap_px = pad_px + cap_pill_px;
                    size_t mid_proto_px = (size_t)HUD_SHADOW_MID_PROTO * (size_t)scale;
                    size_t proto_w = 2u * cap_px + mid_proto_px;
                    size_t mid_px = pill_w_px - 2u * cap_pill_px;
                    for (size_t y = 0u; y < sh; y++) {
                        const uint32_t *src = proto + y * proto_w;
                        uint32_t *dst = dst_base + y * stride_px;
                        memcpy(dst, src, cap_px * sizeof(uint32_t));
                        uint32_t mid = src[cap_px];
                        for (size_t k = 0u; k < mid_px; k++) {
                            dst[cap_px + k] = mid;
                        }
                        memcpy(dst + cap_px + mid_px, src + cap_px + mid_proto_px,
                               cap_px * sizeof(uint32_t));
                    }
                    img = CGBitmapContextCreateImage(sc);
                }
                CGContextRelease(sc);
            }
        }
    } else {
        CGContextRef sc = sm_draw_create_shadow_bitmap(NULL, sw, sh, scale);
        if (sc != NULL) {
            hud_draw_shadows_direct(
                sc,
                CGRectMake((CGFloat)HUD_SHADOW_PAD, (CGFloat)HUD_SHADOW_PAD,
                           (CGFloat)pill_w_px / (CGFloat)scale, HUD_PILL_H),
                (CGFloat)scale
            );
            img = CGBitmapContextCreateImage(sc);
            CGContextRelease(sc);
        }
    }
    if (img == NULL) {
        return NULL;
    }
    if (cache->image != NULL) {
        CGImageRelease(cache->image);
    }
    cache->image = img;
    cache->pillWidthPx = pill_w_px;
    cache->scale = scale;
    return img;
}

/* Draws the capsule's body: shadows, fill and hairline border. */
static void hud_draw_shell(
    CGContextRef ctx, CGRect pill, CGFloat hairline, CGFloat shadowScale, HudShadowCache *cache
) {
    CGPathRef path = sm_draw_create_round_path(pill, HUD_PILL_H / 2.0);
    if (path == NULL) {
        return;
    }
    BOOL drewShadow = NO;
    uint32_t scale = cache != NULL ? sm_draw_integer_scale(hairline, shadowScale) : 0u;
    if (scale > 0u && pill.size.width > 0.0 && pill.size.width <= (CGFloat)HUD_SHADOW_MAX_PILL_PT
        && fabs(pill.size.height - HUD_PILL_H) < 0.001) {
        long long rounded = llround(pill.size.width * (CGFloat)scale);
        if (rounded > 0) {
            size_t pill_w_px = (size_t)rounded;
            CGImageRef img = hud_shadow_cache_image(cache, pill_w_px, scale);
            if (img != NULL) {
                CGFloat img_w = (CGFloat)(pill_w_px + 2u * (size_t)HUD_SHADOW_PAD * (size_t)scale)
                    / (CGFloat)scale;
                CGFloat img_h = HUD_PILL_H + 2.0 * (CGFloat)HUD_SHADOW_PAD;
                CGRect dst = CGRectMake(CGRectGetMidX(pill) - img_w / 2.0,
                                        pill.origin.y - (CGFloat)HUD_SHADOW_PAD, img_w, img_h);
                sm_draw_image_flipped(ctx, img, dst);
                drewShadow = YES;
            }
        }
    }
    if (!drewShadow) {
        hud_draw_shadows_direct(ctx, pill, shadowScale);
    }
    sm_draw_set_fill(ctx, sm_draw_rgb(0x161618u, 1.0));
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
    sm_draw_stroke_round_inside(ctx, pill, HUD_PILL_H / 2.0, hairline, sm_draw_rgb(0x303036u, 1.0));
}

static CGFloat hud_layouts_screen_w(BOOL portrait) {
    return portrait ? HUD_LAYOUTS_PORTRAIT_W : HUD_LAYOUTS_SCREEN_W;
}

/* An icon's side inside a `w` x `h` tile, or 0 when the tile is too small for one. */
static CGFloat hud_layouts_icon_size(CGFloat w, CGFloat h) {
    CGFloat size = fmin(HUD_LAYOUTS_ICON_MAX, fmin(w, h) - 3.0);
    return size >= 6.0 ? size : 0.0;
}

/* The front app's icon, then the others smaller and fainter while they fit (oracle
 * `grow::icon_row`), centered on `center`. */
static void hud_icon_row(NSString *front, NSArray<NSString *> *behind, CGPoint center, CGFloat w, CGFloat h,
                         HudIconBlock iconBlock) {
    if (iconBlock == nil) {
        return;
    }
    CGFloat size = hud_layouts_icon_size(w, h);
    if (size <= 0.0) {
        size = 6.0;
    }
    CGFloat small = size * HUD_LAYOUTS_BEHIND_SCALE;
    CGFloat room = w - 2.0 * HUD_LAYOUTS_TILE_GAP - (front != nil ? size : -HUD_LAYOUTS_BEHIND_GAP);
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < behind.count; i++) {
        room -= HUD_LAYOUTS_BEHIND_GAP + small;
        if (room < 0.0) {
            break;
        }
        count++;
    }
    CGFloat total = front != nil ? size : 0.0;
    for (NSUInteger i = 0; i < count; i++) {
        total += (front != nil || i > 0 ? HUD_LAYOUTS_BEHIND_GAP : 0.0) + small;
    }
    CGFloat x = center.x - total / 2.0;
    if (front != nil) {
        iconBlock(front, CGRectMake(x, center.y - size / 2.0, size, size), 1.0);
        x += size;
    }
    for (NSUInteger i = 0; i < count; i++) {
        if (front != nil || i > 0) {
            x += HUD_LAYOUTS_BEHIND_GAP;
        }
        iconBlock(behind[i], CGRectMake(x, center.y - small / 2.0, small, small), HUD_LAYOUTS_BEHIND_OPACITY);
        x += small;
    }
}

/* Walks one Layouts screen's contents in its own unscaled space (`0..screen_w`, `0..32`). */
static void hud_layouts_contents(SmHudEntry *e, BOOL portrait, CGFloat hair, HudRectBlock tileBlock,
                                 HudRectBlock dotBlock, HudIconBlock iconBlock) {
    CGFloat sw = hud_layouts_screen_w(portrait);
    CGFloat pw = portrait ? 1100.0 : 1500.0;
    CGFloat ph = portrait ? 1500.0 : 1100.0;
    CGFloat inner_w = sw - 2.0 * hair - 2.0 * HUD_LAYOUTS_INSET;
    CGFloat inner_h = HUD_LAYOUTS_SCREEN_H - 2.0 * hair - 2.0 * HUD_LAYOUTS_INSET;
    CGFloat gap = HUD_LAYOUTS_TILE_GAP;
    SmHudTile *front = [e front];
    if (e->fullscreen && front != nil) {
        CGRect r = CGRectMake(hair + HUD_LAYOUTS_INSET + gap, hair + HUD_LAYOUTS_INSET + gap,
                              inner_w - 2.0 * gap, inner_h - 2.0 * gap);
        if (tileBlock != nil) {
            tileBlock(r);
        }
        hud_icon_row(front->bundle, [e behindList], CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)),
                     r.size.width, r.size.height, iconBlock);
        return;
    }
    if (e->tiles.count == 0) {
        if (e->floating.count > 0) {
            hud_icon_row(nil, e->floating, CGPointMake(sw / 2.0, HUD_LAYOUTS_SCREEN_H / 2.0), inner_w, inner_h,
                         iconBlock);
            return;
        }
        if (dotBlock != nil) {
            dotBlock(CGRectMake((sw - 4.0) / 2.0, (HUD_LAYOUTS_SCREEN_H - 4.0) / 2.0, 4.0, 4.0));
        }
        return;
    }
    for (SmHudTile *tile in e->tiles) {
        CGFloat tx = hair + HUD_LAYOUTS_INSET + ((CGFloat)tile->rect.x / pw) * inner_w + gap;
        CGFloat ty = hair + HUD_LAYOUTS_INSET + ((CGFloat)tile->rect.y / ph) * inner_h + gap;
        CGFloat tw = fmax(((CGFloat)tile->rect.width / pw) * inner_w - 2.0 * gap, 2.0);
        CGFloat th = fmax(((CGFloat)tile->rect.height / ph) * inner_h - 2.0 * gap, 2.0);
        CGRect r = CGRectMake(tx, ty, tw, th);
        if (tileBlock != nil) {
            tileBlock(r);
        }
        CGFloat size = hud_layouts_icon_size(tw, th);
        if (tile->bundle != nil && size > 0.0 && iconBlock != nil) {
            iconBlock(tile->bundle, CGRectMake(CGRectGetMidX(r) - size / 2.0, CGRectGetMidY(r) - size / 2.0, size, size),
                      1.0);
        }
    }
}

@interface SmHudCell : NSObject {
@public
    SmHudEntry *entry;
    SmSpring x;
    SmSpring width;
    SmSpring scale;
    SmSpring dim;
    SmSpring presence;
    CGFloat number;
    BOOL leaving;
    BOOL current;
}
- (SmHudCell *)snapshotCopy;
@end

@implementation SmHudCell

- (SmHudCell *)snapshotCopy {
    SmHudCell *copy = [SmHudCell new];
    copy->entry = entry;
    copy->x = x;
    copy->width = width;
    copy->scale = scale;
    copy->dim = dim;
    copy->presence = presence;
    copy->number = number;
    copy->leaving = leaving;
    copy->current = current;
    return copy;
}

@end

/* Single definition of the marker rect for a cell starting at `x` with width `w`. */
static void hud_marker_rect(BOOL icons, CGFloat x, CGFloat w, CGFloat *m) {
    if (icons) {
        m[0] = x - HUD_ICONS_PAD;
        m[1] = (HUD_INNER - HUD_ICONS_MARKER_H) / 2.0;
        m[2] = w + 2.0 * HUD_ICONS_PAD;
        m[3] = HUD_ICONS_MARKER_H;
        return;
    }
    CGFloat h = HUD_LAYOUTS_SCREEN_H + 2.0 * HUD_LAYOUTS_PAD;
    m[0] = x - HUD_LAYOUTS_PAD;
    m[1] = (HUD_INNER - h) / 2.0;
    m[2] = w + 2.0 * HUD_LAYOUTS_PAD;
    m[3] = h;
}

/* Points a pose (opacity, scale, drop) at shown or hidden; Reduce Motion moves opacity only. */
static void hud_pose(SmSpring *opacity, SmSpring *scale, SmSpring *drop, BOOL up, BOOL instant, BOOL reduced,
                     CGFloat rest, CGFloat enter) {
    double d = up ? HUD_ENTER : HUD_EXIT;
    if (!opacity->initialized) {
        sm_spring_snap(opacity, 0.0, d);
        sm_spring_snap(scale, rest, d);
        sm_spring_snap(drop, enter, d);
    }
    sm_spring_set_target(opacity, up ? 1.0 : 0.0, d, instant ? true : false);
    sm_spring_set_target(scale, up ? 1.0 : rest, d, (instant || reduced) ? true : false);
    sm_spring_set_target(drop, up ? 0.0 : enter, d, (instant || reduced) ? true : false);
}

/* Computes the posed image of `r` about its center, and applies the transform when `ctx != NULL`. */
static CGRect hud_apply_pose(CGContextRef ctx, CGRect r, CGFloat s, CGFloat d) {
    CGFloat cx = CGRectGetMidX(r);
    CGFloat cy = CGRectGetMidY(r);
    if (ctx != NULL) {
        CGContextTranslateCTM(ctx, cx, cy + d);
        CGContextScaleCTM(ctx, s, s);
        CGContextTranslateCTM(ctx, -cx, -cy);
    }
    return CGRectMake(cx - r.size.width * s / 2.0, cy + d - r.size.height * s / 2.0, r.size.width * s,
                      r.size.height * s);
}

@interface SmHudScene : NSObject {
@public
    uint8_t style;
    uint8_t position;
    BOOL reduced;
    BOOL portrait;
    BOOL shown;
    BOOL hasContent;
    SmHudPanelUpdate *lastUpdate;
    uint8_t lastFocus;
    NSMutableArray<SmHudCell *> *cells;
    SmSpring opacity, scale, drop;
    SmSpring capsuleWidth, scroll, trackWidth;
    SmSpring markerLeft, markerRight, markerTop, markerHeight, markerAlpha;
    CGFloat markerRadius;
    /* Reduce Motion cross-fade state (oracle `hud/pill.rs`). */
    SmSpring rowAlpha;
    NSArray<SmHudCell *> *fadingCells;
    CGFloat fadingScroll;
    SmSpring fadingRowAlpha;
    CGRect fadingMarkerRect;
    CGFloat fadingMarkerRadius;
    SmSpring fadingMarkerAlpha;
    BOOL toastActive;
    BOOL toastShown;
    BOOL toastPaused;
    NSString *toastMessage;
    SmSpring toastOpacity, toastScale, toastDrop;
    NSInteger hoverIndex;
    CGFloat hairline;
    CGFloat shadowScale;
    HudShadowCache capsuleShadow;
    HudShadowCache toastShadow;
    /* Current capsule geometry in view space, for hit testing (computed outside `drawRect:`). */
    CGRect capsuleRect;
    CGPoint contentOrigin;
    CGFloat contentScale;
}
- (void)applyUpdate:(SmHudPanelUpdate *)u;
- (void)applyUpdate:(SmHudPanelUpdate *)u forceInstant:(BOOL)forceInstant;
- (void)updateLayoutForBounds:(CGRect)bounds;
@end

@implementation SmHudScene

- (instancetype)init {
    self = [super init];
    if (self) {
        cells = [NSMutableArray array];
        hoverIndex = -1;
        hairline = 0.5;
        shadowScale = 1.0;
        markerRadius = HUD_ICONS_MARKER_RADIUS;
        fadingMarkerRect = CGRectNull;
        fadingMarkerRadius = HUD_ICONS_MARKER_RADIUS;
        capsuleRect = CGRectNull;
        contentScale = 1.0;
        lastFocus = SM_WORKSPACE_NONE;
    }
    return self;
}

- (void)dealloc {
    hud_shadow_cache_clear(&capsuleShadow);
    hud_shadow_cache_clear(&toastShadow);
}

- (CGFloat)restScale {
    return reduced ? 1.0 : HUD_REST_SCALE;
}

- (CGFloat)enterDrop {
    if (reduced) {
        return 0.0;
    }
    return position == SM_HUD_POS_TOP ? -HUD_DROP : HUD_DROP;
}

- (void)clearCrossFade {
    fadingCells = nil;
    fadingRowAlpha.initialized = false;
    fadingMarkerRect = CGRectNull;
    fadingMarkerAlpha.initialized = false;
    sm_spring_snap(&rowAlpha, 1.0, HUD_SETTLE_IN);
}

- (void)configureStyle:(uint8_t)newStyle position:(uint8_t)newPosition reduced:(BOOL)newReduced {
    BOOL styleChanged = newStyle != style;
    style = newStyle;
    position = newPosition;
    reduced = newReduced;
    if (styleChanged) {
        [cells removeAllObjects];
        markerAlpha.initialized = false;
        [self clearCrossFade];
        if (hasContent && lastUpdate != nil) {
            [self applyUpdate:lastUpdate forceInstant:YES];
        } else {
            hasContent = NO;
            capsuleRect = CGRectNull;
        }
    }
}

- (void)snapHidden {
    sm_spring_snap(&opacity, 0.0, HUD_EXIT);
    sm_spring_snap(&scale, [self restScale], HUD_EXIT);
    sm_spring_snap(&drop, [self enterDrop], HUD_EXIT);
    sm_spring_snap(&toastOpacity, 0.0, HUD_EXIT);
    sm_spring_snap(&toastScale, [self restScale], HUD_EXIT);
    sm_spring_snap(&toastDrop, [self enterDrop], HUD_EXIT);
    [self clearCrossFade];
    toastActive = NO;
    toastShown = NO;
    shown = NO;
    hoverIndex = -1;
    capsuleRect = CGRectNull;
    hud_shadow_cache_clear(&capsuleShadow);
    hud_shadow_cache_clear(&toastShadow);
}

- (void)setShown:(BOOL)up instant:(BOOL)instant {
    shown = up;
    hud_pose(&opacity, &scale, &drop, up, instant, reduced, [self restScale], [self enterDrop]);
}

- (void)setToastShown:(BOOL)up instant:(BOOL)instant {
    toastShown = up;
    hud_pose(&toastOpacity, &toastScale, &toastDrop, up, instant, reduced, [self restScale], [self enterDrop]);
}

- (SmHudCell *)cellForWorkspace:(uint8_t)ws {
    for (SmHudCell *cell in cells) {
        if (cell->entry->ws == ws) {
            return cell;
        }
    }
    return nil;
}

- (NSInteger)indexForWorkspace:(uint8_t)ws {
    if (ws == SM_WORKSPACE_NONE) {
        return -1;
    }
    for (NSUInteger i = 0; i < cells.count; i++) {
        SmHudCell *cell = cells[i];
        if (!cell->leaving && cell->entry->ws == ws) {
            return (NSInteger)i;
        }
    }
    return -1;
}

/* Where the marker sits on entry `index` at rest (oracle `icons::track`, `grow::focused_marker`). */
- (void)candidate:(NSArray<SmHudCell *> *)row index:(NSUInteger)index into:(CGFloat *)m {
    if (style == SM_HUD_STYLE_ICONS) {
        SmHudCell *cell = row[index];
        hud_marker_rect(YES, cell->x.target, cell->width.target, m);
        return;
    }
    CGFloat sw = hud_layouts_screen_w(portrait);
    CGFloat x = HUD_LAYOUTS_EDGE + (CGFloat)index * (sw * HUD_LAYOUTS_SMALL + HUD_LAYOUTS_GAP);
    hud_marker_rect(NO, x, sw, m);
}

- (void)applyUpdate:(SmHudPanelUpdate *)u {
    [self applyUpdate:u forceInstant:NO];
}

- (void)applyUpdate:(SmHudPanelUpdate *)u forceInstant:(BOOL)forceInstant {
    BOOL snapAll = u->fresh || forceInstant;
    BOOL snapMotion = snapAll || reduced;
    BOOL crossFade = reduced && !snapAll && hasContent && cells.count > 0 && u->focus != lastFocus;
    uint8_t hoveredWs = (hoverIndex >= 0 && hoverIndex < (NSInteger)cells.count)
        ? cells[(NSUInteger)hoverIndex]->entry->ws
        : SM_WORKSPACE_NONE;

    if (crossFade) {
        NSMutableArray<SmHudCell *> *snap = [NSMutableArray arrayWithCapacity:cells.count];
        for (SmHudCell *cell in cells) {
            [snap addObject:[cell snapshotCopy]];
        }
        fadingCells = snap;
        fadingScroll = scroll.initialized ? scroll.value : 0.0;
        CGFloat fromAlpha = rowAlpha.initialized ? sm_draw_clamp01(rowAlpha.value) : 1.0;
        sm_spring_snap(&fadingRowAlpha, fromAlpha, HUD_SETTLE_OUT);
        sm_spring_set_target(&fadingRowAlpha, 0.0, HUD_SETTLE_OUT, false);
        if (markerAlpha.initialized && markerAlpha.value > 0.002) {
            fadingMarkerRect = CGRectMake(markerLeft.value, markerTop.value,
                                          fmax(markerRight.value - markerLeft.value, 0.0), markerHeight.value);
            fadingMarkerRadius = markerRadius;
            sm_spring_snap(&fadingMarkerAlpha, sm_draw_clamp01(markerAlpha.value), HUD_SETTLE_OUT);
            sm_spring_set_target(&fadingMarkerAlpha, 0.0, HUD_SETTLE_OUT, false);
        } else {
            fadingMarkerRect = CGRectNull;
            fadingMarkerAlpha.initialized = false;
        }
        sm_spring_snap(&rowAlpha, 0.0, HUD_SETTLE_IN);
        sm_spring_set_target(&rowAlpha, 1.0, HUD_SETTLE_IN, false);
    } else if (snapAll || !rowAlpha.initialized) {
        [self clearCrossFade];
    }

    lastUpdate = u;
    lastFocus = u->focus;
    BOOL icons = style == SM_HUD_STYLE_ICONS;
    double cellSpring = icons ? HUD_GROUP : HUD_ROW;
    portrait = u->portrait;
    hasContent = YES;
    CGFloat sw = hud_layouts_screen_w(portrait);
    CGFloat x = icons ? HUD_ICONS_EDGE : HUD_LAYOUTS_EDGE;
    CGFloat gap = icons ? HUD_ICONS_GROUP_GAP : HUD_LAYOUTS_GAP;
    BOOL haveMarker = NO;
    CGFloat mk[4] = { 0.0, 0.0, 0.0, 0.0 };
    NSMutableArray<SmHudCell *> *next = [NSMutableArray arrayWithCapacity:u->entries.count];
    for (SmHudEntry *e in u->entries) {
        SmHudCell *cell = [self cellForWorkspace:e->ws];
        BOOL fresh_cell = cell == nil;
        if (fresh_cell) {
            cell = [SmHudCell new];
        }
        cell->entry = e;
        cell->leaving = NO;
        BOOL current = u->focus != SM_WORKSPACE_NONE && e->ws == u->focus;
        cell->current = current;
        CGFloat cw = sw;
        CGFloat cs = 1.0;
        CGFloat advance = 0.0;
        if (icons) {
            CGFloat number = fmax(ceil(sm_draw_text_width(e->label, hud_number_font())), HUD_ICONS_NUMBER_MIN_W);
            NSUInteger apps = e->apps.count;
            cw = apps == 0 ? fmax(number, HUD_ICONS_EMPTY_MIN_W)
                           : number + HUD_ICONS_NUMBER_GAP + (CGFloat)apps * HUD_ICONS_ICON
                                 + (CGFloat)(apps - 1) * HUD_ICONS_ICON_GAP;
            cell->number = number;
            if (current) {
                hud_marker_rect(YES, x, cw, mk);
                haveMarker = YES;
            }
            advance = cw + gap;
        } else {
            cs = current ? 1.0 : HUD_LAYOUTS_SMALL;
            if (current) {
                hud_marker_rect(NO, x, sw, mk);
                haveMarker = YES;
            }
            advance = sw * cs + gap;
        }
        CGFloat dimTarget = current ? 1.0 : (icons ? HUD_ICONS_DIM : HUD_LAYOUTS_DIM);
        bool snapGeom = (snapMotion || fresh_cell) ? true : false;
        bool snapFade = (snapAll || crossFade || fresh_cell) ? true : false;
        sm_spring_set_target(&cell->x, x, cellSpring, snapGeom);
        sm_spring_set_target(&cell->width, cw, cellSpring, snapGeom);
        sm_spring_set_target(&cell->scale, cs, cellSpring, snapGeom);
        sm_spring_set_target(&cell->dim, dimTarget, cellSpring, snapFade);
        if (fresh_cell && !snapAll && !crossFade) {
            sm_spring_snap(&cell->presence, 0.0, HUD_SETTLE_IN);
        }
        sm_spring_set_target(&cell->presence, 1.0, HUD_SETTLE_IN, (snapAll || crossFade) ? true : false);
        [next addObject:cell];
        x += advance;
    }
    NSUInteger live = next.count;
    CGFloat track = live == 0 ? 2.0 * (icons ? HUD_ICONS_EDGE : HUD_LAYOUTS_EDGE)
                              : x - gap + (icons ? HUD_ICONS_EDGE : HUD_LAYOUTS_EDGE);
    BOOL scrubbing = u->hasScrub && !reduced && live > 0;
    if (scrubbing) {
        CGFloat p = (CGFloat)u->scrub;
        CGFloat max_f = (CGFloat)(live - 1);
        if (p <= 0.0) {
            [self candidate:next index:0 into:mk];
            mk[0] += p * HUD_SCRUB_NUDGE;
        } else if (p >= max_f) {
            [self candidate:next index:live - 1 into:mk];
            mk[0] += (p - max_f) * HUD_SCRUB_NUDGE;
        } else {
            NSUInteger lo = (NSUInteger)floor(p);
            if (lo > live - 1) {
                lo = live - 1;
            }
            NSUInteger hi = lo + 1 < live ? lo + 1 : live - 1;
            CGFloat t = sm_draw_clamp01(p - (CGFloat)lo);
            CGFloat a[4];
            CGFloat b[4];
            [self candidate:next index:lo into:a];
            [self candidate:next index:hi into:b];
            for (int i = 0; i < 4; i++) {
                mk[i] = a[i] + (b[i] - a[i]) * t;
            }
        }
        haveMarker = YES;
    }
    BOOL dropLeavingNow = snapAll || crossFade;
    for (SmHudCell *cell in cells) {
        if (![next containsObject:cell]) {
            cell->leaving = YES;
            cell->current = NO;
            sm_spring_set_target(&cell->presence, 0.0, HUD_SETTLE_OUT, dropLeavingNow ? true : false);
            if (!(dropLeavingNow && cell->presence.value <= 0.0)) {
                [next addObject:cell];
            }
        }
    }
    cells = next;
    hoverIndex = [self indexForWorkspace:hoveredWs];

    CGFloat width = fmin(track, HUD_MAX_ROW);
    CGFloat overflow = fmax(track - width, 0.0);
    CGFloat scrollTarget = 0.0;
    if (haveMarker) {
        scrollTarget = fmin(fmax(mk[0] + mk[2] / 2.0 - width / 2.0, 0.0), overflow);
    }
    bool snapRow = snapMotion ? true : false;
    sm_spring_set_target(&capsuleWidth, width + 2.0, HUD_ROW, snapRow);
    sm_spring_set_target(&trackWidth, track, HUD_ROW, snapRow);
    sm_spring_set_target(&scroll, scrollTarget, HUD_ROW, snapRow);

    markerRadius = icons ? HUD_ICONS_MARKER_RADIUS : HUD_LAYOUTS_MARKER_RADIUS;
    if (haveMarker) {
        BOOL appear = !markerAlpha.initialized || markerAlpha.value < 0.01 || crossFade;
        bool snapMarker = (snapMotion || scrubbing || appear) ? true : false;
        double leftDuration = HUD_MARKER;
        double rightDuration = HUD_MARKER;
        if (markerLeft.initialized && !snapMarker) {
            CGFloat was = (markerLeft.target + markerRight.target) / 2.0;
            CGFloat now = mk[0] + mk[2] / 2.0;
            if (now > was + 0.5) {
                leftDuration = HUD_MARKER_TRAIL;
                rightDuration = HUD_MARKER_LEAD;
            } else if (now < was - 0.5) {
                leftDuration = HUD_MARKER_LEAD;
                rightDuration = HUD_MARKER_TRAIL;
            }
        }
        sm_spring_set_target(&markerLeft, mk[0], leftDuration, snapMarker);
        sm_spring_set_target(&markerRight, mk[0] + mk[2], rightDuration, snapMarker);
        sm_spring_set_target(&markerTop, mk[1], HUD_MARKER, snapMarker);
        sm_spring_set_target(&markerHeight, mk[3], HUD_MARKER, snapMarker);
        if (appear && !snapAll) {
            sm_spring_snap(&markerAlpha, 0.0, HUD_SETTLE_IN);
        }
        sm_spring_set_target(&markerAlpha, 1.0, HUD_SETTLE_IN, snapAll ? true : false);
    } else if (markerAlpha.initialized) {
        sm_spring_set_target(&markerAlpha, 0.0, HUD_SETTLE_OUT, (snapAll || crossFade) ? true : false);
    }
}

- (void)settleAll {
    sm_spring_settle(&opacity);
    sm_spring_settle(&scale);
    sm_spring_settle(&drop);
    sm_spring_settle(&capsuleWidth);
    sm_spring_settle(&scroll);
    sm_spring_settle(&trackWidth);
    sm_spring_settle(&markerLeft);
    sm_spring_settle(&markerRight);
    sm_spring_settle(&markerTop);
    sm_spring_settle(&markerHeight);
    sm_spring_settle(&markerAlpha);
    sm_spring_settle(&rowAlpha);
    sm_spring_settle(&fadingRowAlpha);
    sm_spring_settle(&fadingMarkerAlpha);
    fadingCells = nil;
    fadingMarkerRect = CGRectNull;
    sm_spring_settle(&toastOpacity);
    sm_spring_settle(&toastScale);
    sm_spring_settle(&toastDrop);
    if (toastActive && !toastShown && toastOpacity.value <= 0.0) {
        toastActive = NO;
    }
    NSMutableArray<SmHudCell *> *kept = [NSMutableArray arrayWithCapacity:cells.count];
    for (SmHudCell *cell in cells) {
        sm_spring_settle(&cell->x);
        sm_spring_settle(&cell->width);
        sm_spring_settle(&cell->scale);
        sm_spring_settle(&cell->dim);
        sm_spring_settle(&cell->presence);
        if (!cell->leaving) {
            [kept addObject:cell];
        }
    }
    cells = kept;
}

#define HUD_STEP(spring, eps) \
    do { \
        if (sm_spring_step(&(spring), dt, (eps))) { \
            moving = YES; \
        } \
    } while (0)

- (BOOL)step:(double)dt {
    BOOL moving = NO;
    HUD_STEP(opacity, SM_OVERLAY_EPS_UNIT);
    HUD_STEP(scale, SM_OVERLAY_EPS_UNIT);
    HUD_STEP(drop, SM_OVERLAY_EPS_POS);
    HUD_STEP(capsuleWidth, SM_OVERLAY_EPS_POS);
    HUD_STEP(scroll, SM_OVERLAY_EPS_POS);
    HUD_STEP(trackWidth, SM_OVERLAY_EPS_POS);
    HUD_STEP(markerLeft, SM_OVERLAY_EPS_POS);
    HUD_STEP(markerRight, SM_OVERLAY_EPS_POS);
    HUD_STEP(markerTop, SM_OVERLAY_EPS_POS);
    HUD_STEP(markerHeight, SM_OVERLAY_EPS_POS);
    HUD_STEP(markerAlpha, SM_OVERLAY_EPS_UNIT);
    HUD_STEP(rowAlpha, SM_OVERLAY_EPS_UNIT);
    HUD_STEP(fadingRowAlpha, SM_OVERLAY_EPS_UNIT);
    HUD_STEP(fadingMarkerAlpha, SM_OVERLAY_EPS_UNIT);
    if (fadingCells != nil && fadingRowAlpha.initialized
        && fadingRowAlpha.target <= 0.0 && fadingRowAlpha.value <= 0.0) {
        fadingCells = nil;
        fadingMarkerRect = CGRectNull;
        fadingMarkerAlpha.initialized = false;
    }
    HUD_STEP(toastOpacity, SM_OVERLAY_EPS_UNIT);
    HUD_STEP(toastScale, SM_OVERLAY_EPS_UNIT);
    HUD_STEP(toastDrop, SM_OVERLAY_EPS_POS);
    if (toastActive && !toastShown && toastOpacity.initialized
        && toastOpacity.target <= 0.0 && toastOpacity.value <= 0.0) {
        toastActive = NO;
    }
    NSMutableArray<SmHudCell *> *gone = nil;
    for (SmHudCell *cell in cells) {
        HUD_STEP(cell->x, SM_OVERLAY_EPS_POS);
        HUD_STEP(cell->width, SM_OVERLAY_EPS_POS);
        HUD_STEP(cell->scale, SM_OVERLAY_EPS_UNIT);
        HUD_STEP(cell->dim, SM_OVERLAY_EPS_UNIT);
        HUD_STEP(cell->presence, SM_OVERLAY_EPS_UNIT);
        if (cell->leaving && cell->presence.value <= 0.0 && cell->presence.target <= 0.0) {
            if (gone == nil) {
                gone = [NSMutableArray array];
            }
            [gone addObject:cell];
        }
    }
    if (gone != nil) {
        uint8_t hoveredWs = (hoverIndex >= 0 && hoverIndex < (NSInteger)cells.count)
            ? cells[(NSUInteger)hoverIndex]->entry->ws
            : SM_WORKSPACE_NONE;
        [cells removeObjectsInArray:gone];
        hoverIndex = [self indexForWorkspace:hoveredWs];
    }
    return moving;
}

/* Both the capsule and the toast have finished leaving. */
- (BOOL)isGone {
    BOOL capsuleGone = !opacity.initialized || (opacity.target <= 0.0 && opacity.value <= 0.002);
    BOOL toastGone = !toastActive || !toastOpacity.initialized
        || (toastOpacity.target <= 0.0 && toastOpacity.value <= 0.002);
    return capsuleGone && toastGone;
}

- (void)updateLayoutForBounds:(CGRect)bounds {
    if (!hasContent || !capsuleWidth.initialized || !(bounds.size.width > 0.0) || !(bounds.size.height > 0.0)) {
        capsuleRect = CGRectNull;
        return;
    }
    if (!shown && (!opacity.initialized || opacity.value <= 0.002)) {
        capsuleRect = CGRectNull;
        return;
    }
    CGFloat top = floor((bounds.size.height - HUD_PILL_H) / 2.0);
    CGFloat w = fmax(capsuleWidth.value, 2.0);
    CGRect pill = CGRectMake((bounds.size.width - w) / 2.0, top, w, HUD_PILL_H);
    CGFloat s = scale.initialized ? scale.value : 1.0;
    CGFloat d = drop.initialized ? drop.value : 0.0;
    capsuleRect = hud_apply_pose(NULL, pill, s, d);
    CGFloat ox = pill.origin.x + 1.0 - (scroll.initialized ? scroll.value : 0.0);
    CGFloat oy = top + 1.0;
    CGFloat pcx = CGRectGetMidX(pill);
    CGFloat pcy = CGRectGetMidY(pill);
    contentOrigin = CGPointMake(pcx + (ox - pcx) * s, pcy + d + (oy - pcy) * s);
    contentScale = s > 0.01 ? s : 1.0;
}

- (void)enumerateIconsOfCell:(SmHudCell *)cell block:(HudIconBlock)block {
    SmHudEntry *e = cell->entry;
    if (style == SM_HUD_STYLE_ICONS) {
        CGFloat ix = cell->number + HUD_ICONS_NUMBER_GAP;
        CGFloat iy = (HUD_INNER - HUD_ICONS_ICON) / 2.0;
        for (NSString *bundle in e->apps) {
            CGFloat alpha = [e isBehind:bundle current:cell->current] ? HUD_ICONS_DIM : 1.0;
            block(bundle, CGRectMake(ix, iy, HUD_ICONS_ICON, HUD_ICONS_ICON), alpha);
            ix += HUD_ICONS_ICON + HUD_ICONS_ICON_GAP;
        }
        return;
    }
    hud_layouts_contents(e, portrait, hairline, nil, nil, block);
}

- (void)drawIconsCell:(SmHudCell *)cell hovered:(BOOL)hovered context:(CGContextRef)ctx {
    CGFloat cx0 = cell->x.value;
    CGFloat cw = cell->width.value;
    if (hovered && !cell->current) {
        sm_draw_fill_round(ctx,
                           CGRectMake(cx0 - HUD_ICONS_PAD, (HUD_INNER - HUD_ICONS_MARKER_H) / 2.0,
                                      cw + 2.0 * HUD_ICONS_PAD, HUD_ICONS_MARKER_H),
                           HUD_ICONS_MARKER_RADIUS, sm_draw_white(0.08));
    }
    SmHudEntry *e = cell->entry;
    NSFont *font = hud_number_font();
    CGFloat digitW = e->apps.count == 0 ? cw : cell->number;
    CGFloat tw = sm_draw_text_width(e->label, font);
    sm_draw_text(e->label, font, sm_draw_rgb(0xf4f4f6u, 1.0), cx0 + (digitW - tw) / 2.0,
                 (HUD_INNER - HUD_ICONS_NUMBER_LH) / 2.0, HUD_ICONS_NUMBER_LH);
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, cx0, 0.0);
    [self enumerateIconsOfCell:cell
                         block:^(NSString *bundle, CGRect rect, CGFloat alpha) {
                             hud_draw_icon(ctx, bundle, rect, alpha);
                         }];
    CGContextRestoreGState(ctx);
}

- (void)drawLayoutsCell:(SmHudCell *)cell hovered:(BOOL)hovered context:(CGContextRef)ctx {
    CGFloat sw = hud_layouts_screen_w(portrait);
    CGFloat presenceScale = reduced
        ? 1.0
        : (HUD_PRESENCE_SCALE + (1.0 - HUD_PRESENCE_SCALE) * sm_draw_clamp01(cell->presence.value));
    CGFloat s = cell->scale.value * presenceScale;
    CGFloat cx = cell->x.value + sw * cell->scale.value / 2.0;
    CGFloat cy = HUD_INNER / 2.0;
    CGFloat hair = hairline;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, cx, cy);
    CGContextScaleCTM(ctx, s, s);
    CGContextTranslateCTM(ctx, -sw / 2.0, -HUD_LAYOUTS_SCREEN_H / 2.0);
    CGRect base = CGRectMake(0.0, 0.0, sw, HUD_LAYOUTS_SCREEN_H);
    sm_draw_fill_round(ctx, base, 5.0, sm_draw_white(hovered ? 0.10 : 0.05));
    sm_draw_stroke_round_inside(ctx, base, 5.0, hair, sm_draw_white(0.22));
    hud_layouts_contents(
        cell->entry, portrait, hair,
        ^(CGRect r) {
            sm_draw_fill_round(ctx, r, 3.0, sm_draw_white(0.11));
        },
        ^(CGRect r) {
            sm_draw_fill_round(ctx, r, 2.0, sm_draw_white(0.28));
        },
        ^(NSString *bundle, CGRect rect, CGFloat alpha) {
            hud_draw_icon(ctx, bundle, rect, alpha);
        });
    CGContextRestoreGState(ctx);
}

- (void)drawCell:(SmHudCell *)cell hovered:(BOOL)hovered context:(CGContextRef)ctx {
    CGFloat presence = sm_draw_clamp01(cell->presence.value);
    CGFloat alpha = sm_draw_clamp01(cell->dim.value) * presence;
    if (alpha <= 0.002) {
        return;
    }
    CGContextSaveGState(ctx);
    BOOL layer = alpha < 0.999;
    if (layer) {
        CGRect cellBox;
        if (style == SM_HUD_STYLE_ICONS) {
            CGFloat cw = fmax(fmax(cell->width.value, cell->width.target), cell->number);
            SmHudEntry *e = cell->entry;
            if (e != nil && e->apps.count > 0) {
                CGFloat natW = cell->number + HUD_ICONS_NUMBER_GAP
                    + (CGFloat)e->apps.count * (HUD_ICONS_ICON + HUD_ICONS_ICON_GAP);
                cw = fmax(cw, natW);
            }
            cellBox = CGRectMake(cell->x.value - HUD_ICONS_PAD - 4.0, -2.0,
                                 cw + 2.0 * HUD_ICONS_PAD + 8.0, HUD_INNER + 4.0);
        } else {
            CGFloat sw = hud_layouts_screen_w(portrait);
            CGFloat cs = fmax(cell->scale.value, 1.0);
            CGFloat cx = cell->x.value + sw * cell->scale.value / 2.0;
            cellBox = CGRectMake(cx - sw * cs / 2.0 - 4.0, -2.0, sw * cs + 8.0, HUD_INNER + 4.0);
        }
        CGContextSetAlpha(ctx, alpha);
        CGContextBeginTransparencyLayerWithRect(ctx, cellBox, NULL);
    }
    if (style == SM_HUD_STYLE_ICONS) {
        if (!reduced) {
            CGFloat s = HUD_PRESENCE_SCALE + (1.0 - HUD_PRESENCE_SCALE) * presence;
            CGFloat cx = cell->x.value + cell->width.value / 2.0;
            CGContextTranslateCTM(ctx, cx, HUD_INNER / 2.0);
            CGContextScaleCTM(ctx, s, s);
            CGContextTranslateCTM(ctx, -cx, -HUD_INNER / 2.0);
        }
        [self drawIconsCell:cell hovered:hovered context:ctx];
    } else {
        [self drawLayoutsCell:cell hovered:hovered context:ctx];
    }
    if (layer) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

- (void)drawRow:(NSArray<SmHudCell *> *)rowCells
     allowHover:(BOOL)allowHover
         origin:(CGPoint)origin
       viewport:(CGRect)viewport
          alpha:(CGFloat)alpha
     markerRect:(CGRect)mRect
   markerRadius:(CGFloat)mRadius
    markerAlpha:(CGFloat)mAlpha
        context:(CGContextRef)ctx {
    if (alpha <= 0.002) {
        return;
    }
    CGContextSaveGState(ctx);
    BOOL layer = alpha < 0.999;
    if (layer) {
        CGContextSetAlpha(ctx, alpha);
        CGContextBeginTransparencyLayerWithRect(ctx, viewport, NULL);
    }
    CGContextTranslateCTM(ctx, origin.x, origin.y);
    if (!CGRectIsNull(mRect) && mAlpha > 0.002) {
        sm_draw_fill_round(ctx, mRect, mRadius, sm_draw_white(0.10 * mAlpha));
        sm_draw_stroke_round_inside(ctx, mRect, mRadius, hairline, sm_draw_white(0.16 * mAlpha));
    }
    NSUInteger index = 0;
    for (SmHudCell *cell in rowCells) {
        BOOL hovered = allowHover && (NSInteger)index == hoverIndex;
        [self drawCell:cell hovered:hovered context:ctx];
        index++;
    }
    if (layer) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

- (void)drawCapsule:(CGContextRef)ctx bounds:(CGRect)bounds top:(CGFloat)top {
    CGFloat w = fmax(capsuleWidth.value, 2.0);
    CGRect pill = CGRectMake((bounds.size.width - w) / 2.0, top, w, HUD_PILL_H);
    CGFloat s = scale.value;
    CGFloat d = drop.value;
    CGFloat alpha = sm_draw_clamp01(opacity.value);
    BOOL useLayer = alpha < 0.999;
    CGContextSaveGState(ctx);
    if (useLayer) {
        CGRect posed = hud_apply_pose(NULL, pill, s, d);
        CGFloat reach = HUD_SHADOW_REACH * fmax(s, 1.0) + 2.0;
        CGContextSetAlpha(ctx, alpha);
        CGContextBeginTransparencyLayerWithRect(ctx, CGRectInset(posed, -reach, -reach), NULL);
    }
    (void)hud_apply_pose(ctx, pill, s, d);
    hud_draw_shell(ctx, pill, hairline, shadowScale, &capsuleShadow);

    CGRect viewport = CGRectMake(pill.origin.x + 1.0, top + 1.0, w - 2.0, HUD_INNER);
    CGFloat sc = scroll.value;
    CGFloat overflow = trackWidth.value - viewport.size.width;
    CGFloat oy = viewport.origin.y;

    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, viewport);
    CGContextBeginTransparencyLayerWithRect(ctx, viewport, NULL);
    if (fadingCells != nil && fadingRowAlpha.initialized && fadingRowAlpha.value > 0.002) {
        CGFloat fmAlpha = fadingMarkerAlpha.initialized ? sm_draw_clamp01(fadingMarkerAlpha.value) : 0.0;
        [self drawRow:fadingCells
           allowHover:NO
               origin:CGPointMake(viewport.origin.x - fadingScroll, oy)
             viewport:viewport
                alpha:sm_draw_clamp01(fadingRowAlpha.value)
           markerRect:fadingMarkerRect
         markerRadius:fadingMarkerRadius
          markerAlpha:fmAlpha
              context:ctx];
    }
    CGRect curMarker = CGRectNull;
    CGFloat curMarkerAlpha = 0.0;
    if (markerAlpha.initialized && markerAlpha.value > 0.002) {
        curMarkerAlpha = sm_draw_clamp01(markerAlpha.value);
        curMarker = CGRectMake(markerLeft.value, markerTop.value,
                               fmax(markerRight.value - markerLeft.value, 0.0), markerHeight.value);
    }
    CGFloat curRowAlpha = rowAlpha.initialized ? sm_draw_clamp01(rowAlpha.value) : 1.0;
    [self drawRow:cells
       allowHover:YES
           origin:CGPointMake(viewport.origin.x - sc, oy)
         viewport:viewport
            alpha:curRowAlpha
       markerRect:curMarker
     markerRadius:markerRadius
      markerAlpha:curMarkerAlpha
          context:ctx];
    CGFloat fadeL = sc > 0.5 ? HUD_CLIPPED_FADE : HUD_EDGE_FADE;
    CGFloat fadeR = sc < overflow - 0.5 ? HUD_CLIPPED_FADE : HUD_EDGE_FADE;
    sm_draw_erase_edge(ctx, CGRectMake(viewport.origin.x, viewport.origin.y, fadeL, viewport.size.height), true);
    sm_draw_erase_edge(ctx, CGRectMake(CGRectGetMaxX(viewport) - fadeR, viewport.origin.y, fadeR, viewport.size.height),
                       false);
    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);

    if (useLayer) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

- (void)drawToast:(CGContextRef)ctx bounds:(CGRect)bounds top:(CGFloat)top {
    NSString *message = toastMessage != nil ? toastMessage : @"";
    NSFont *font = hud_toast_font();
    CGFloat tw = ceil(sm_draw_text_width(message, font));
    CGFloat indicatorW = toastPaused ? 2.5 * 3.0 : 7.0;
    CGFloat chrome = 16.0 + indicatorW + (tw > 0.0 ? 10.0 : 0.0) + 16.0;
    CGFloat maxW = fmax(bounds.size.width - 2.0 * HUD_SHADOW_SIDE, chrome);
    CGFloat w = fmin(chrome + tw, maxW);
    CGFloat textMaxW = fmax(w - chrome, 0.0);
    CGRect pill = CGRectMake(round((bounds.size.width - w) / 2.0), top, w, HUD_PILL_H);
    CGFloat alpha = sm_draw_clamp01(toastOpacity.value);
    BOOL useLayer = alpha < 0.999;
    CGContextSaveGState(ctx);
    if (useLayer) {
        CGRect posed = hud_apply_pose(NULL, pill, toastScale.value, toastDrop.value);
        CGFloat reach = HUD_SHADOW_REACH * fmax(toastScale.value, 1.0) + 2.0;
        CGContextSetAlpha(ctx, alpha);
        CGContextBeginTransparencyLayerWithRect(ctx, CGRectInset(posed, -reach, -reach), NULL);
    }
    (void)hud_apply_pose(ctx, pill, toastScale.value, toastDrop.value);
    hud_draw_shell(ctx, pill, hairline, shadowScale, &toastShadow);
    CGFloat x = pill.origin.x + 16.0;
    CGFloat cy = CGRectGetMidY(pill);
    if (toastPaused) {
        sm_draw_fill_round(ctx, CGRectMake(x, cy - 5.0, 2.5, 10.0), 1.0, sm_draw_white(0.55));
        sm_draw_fill_round(ctx, CGRectMake(x + 5.0, cy - 5.0, 2.5, 10.0), 1.0, sm_draw_white(0.55));
    } else {
        sm_draw_fill_round(ctx, CGRectMake(x, cy - 3.5, 7.0, 7.0), 3.5, sm_draw_rgb(0x6bd586u, 1.0));
    }
    if (tw > 0.0 && textMaxW > 0.0) {
        sm_draw_text_truncated(message, font, sm_draw_white(0.92), x + indicatorW + 10.0, top, HUD_PILL_H, textMaxW);
    }
    if (useLayer) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

- (void)drawInContext:(CGContextRef)ctx bounds:(CGRect)bounds {
    CGFloat top = floor((bounds.size.height - HUD_PILL_H) / 2.0);
    [self updateLayoutForBounds:bounds];
    if (hasContent && opacity.initialized && opacity.value > 0.002) {
        [self drawCapsule:ctx bounds:bounds top:top];
    }
    if (toastActive && toastOpacity.initialized && toastOpacity.value > 0.002) {
        [self drawToast:ctx bounds:bounds top:top];
    }
}

/* The point in row space (before scroll and pose), from view space. */
- (CGPoint)contentPoint:(CGPoint)p {
    return CGPointMake((p.x - contentOrigin.x) / contentScale, (p.y - contentOrigin.y) / contentScale);
}

- (NSInteger)cellIndexAt:(CGPoint)p {
    if (CGRectIsNull(capsuleRect) || !CGRectContainsPoint(capsuleRect, p)) {
        return -1;
    }
    CGPoint c = [self contentPoint:p];
    CGFloat sw = hud_layouts_screen_w(portrait);
    NSInteger index = 0;
    for (SmHudCell *cell in cells) {
        if (!cell->leaving) {
            CGFloat lo;
            CGFloat hi;
            CGFloat y0;
            CGFloat y1;
            if (style == SM_HUD_STYLE_ICONS) {
                lo = cell->x.value - HUD_ICONS_PAD;
                hi = cell->x.value + cell->width.value + HUD_ICONS_PAD;
                y0 = 0.0;
                y1 = HUD_INNER;
            } else {
                lo = cell->x.value;
                hi = cell->x.value + sw * cell->scale.value;
                CGFloat sh = HUD_LAYOUTS_SCREEN_H * cell->scale.value;
                y0 = (HUD_INNER - sh) / 2.0;
                y1 = y0 + sh;
            }
            if (c.x >= lo && c.x < hi && c.y >= y0 && c.y <= y1) {
                return index;
            }
        }
        index++;
    }
    return -1;
}

/* The app whose icon is under `p` in cell `index`. */
- (NSString *)bundleAt:(CGPoint)p index:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)cells.count) {
        return nil;
    }
    SmHudCell *cell = cells[(NSUInteger)index];
    CGPoint c = [self contentPoint:p];
    __block NSString *found = nil;
    if (style == SM_HUD_STYLE_ICONS) {
        CGPoint local = CGPointMake(c.x - cell->x.value, c.y);
        [self enumerateIconsOfCell:cell
                             block:^(NSString *bundle, CGRect rect, CGFloat alpha) {
                                 (void)alpha;
                                 if (found == nil && CGRectContainsPoint(CGRectInset(rect, -2.0, -2.0), local)) {
                                     found = bundle;
                                 }
                             }];
        return found;
    }
    CGFloat sw = hud_layouts_screen_w(portrait);
    CGFloat s = cell->scale.value > 0.01 ? cell->scale.value : 1.0;
    CGFloat cx = cell->x.value + sw * cell->scale.value / 2.0;
    CGPoint local = CGPointMake((c.x - cx) / s + sw / 2.0, (c.y - HUD_INNER / 2.0) / s + HUD_LAYOUTS_SCREEN_H / 2.0);
    hud_layouts_contents(
        cell->entry, portrait, hairline, nil, nil,
        ^(NSString *bundle, CGRect rect, CGFloat alpha) {
            (void)alpha;
            if (found == nil && CGRectContainsPoint(CGRectInset(rect, -1.0, -1.0), local)) {
                found = bundle;
            }
        });
    return found;
}

@end
/* ------------------------------------------------------------------------- */
/* Events                                                                    */
/* ------------------------------------------------------------------------- */

/* `SM_EVENT_HUD`: u8 sub, u8 slot, u8 ws_raw, u8 val, f32 x, f32 y, opt_str bundle_id. */
static void hud_emit(uint8_t sub, uint8_t slot, uint8_t ws, uint8_t val, float x, float y, NSString *bundle) {
    NSData *utf8 = nil;
    if (bundle != nil) {
        utf8 = [bundle dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil) {
            return;
        }
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, sub);
    sm_buf_put_u8(&b, slot);
    sm_buf_put_u8(&b, ws);
    sm_buf_put_u8(&b, val);
    sm_buf_put_f32(&b, x);
    sm_buf_put_f32(&b, y);
    if (utf8 != nil) {
        sm_buf_put_opt_str(&b, (const char *)utf8.bytes, (size_t)utf8.length, true);
    } else {
        sm_buf_put_u8(&b, 0);
    }
    if (!b.oom && b.len <= SM_EVENT_MAX_PAYLOAD) {
        (void)sm_event_push((uint16_t)SM_EVENT_HUD, 0, b.data, (uint32_t)b.len, true);
    }
    sm_buf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* View and pooled panels                                                    */
/* ------------------------------------------------------------------------- */

static uint8_t g_hud_style = SM_HUD_STYLE_ICONS;
static uint8_t g_hud_position = SM_HUD_POS_BOTTOM;
static BOOL g_hud_reduced = NO;

static void hud_display_watch_update(void);
static void hud_cancel_menu_for_slot(uint8_t slot);

@class SmHudPanel;

@interface SmHudView : NSView
@property(nonatomic, strong) SmHudScene *scene;
@property(nonatomic, weak) SmHudPanel *owner;
@end

@interface SmHudPanel : NSObject {
@public
    uint8_t slot;
    BOOL isToast;
    NSPanel *panel;
    SmHudView *view;
    SmHudScene *scene;
    SmDisplayLinkDriver *driver;
    SmHitRegionTracker *tracker;
    NSData *displayId;
    BOOL ordered;
    BOOL primed;
    BOOL hovered;
    BOOL pendingDrawn;
    CGRect lastHit;
}
- (instancetype)initWithSlot:(uint8_t)slotIndex isToast:(BOOL)toast;
- (void)didDraw;
- (void)syncHitRect;
- (void)clickAt:(CGPoint)p secondary:(BOOL)secondary;
@end

@implementation SmHudView

- (BOOL)isFlipped {
    return YES;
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

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    SmHudScene *scene = self.scene;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL || scene == nil) {
        return;
    }
    sm_draw_metrics_for_view(self, ctx, 1.0, &scene->hairline, &scene->shadowScale);
    [scene drawInContext:ctx bounds:self.bounds];
    [self.owner didDraw];
}

- (void)mouseDown:(NSEvent *)event {
    BOOL control = (event.modifierFlags & NSEventModifierFlagControl) != 0;
    [self.owner clickAt:[self convertPoint:event.locationInWindow fromView:nil] secondary:control];
}

- (void)rightMouseDown:(NSEvent *)event {
    [self.owner clickAt:[self convertPoint:event.locationInWindow fromView:nil] secondary:YES];
}

@end

@implementation SmHudPanel

- (instancetype)initWithSlot:(uint8_t)slotIndex isToast:(BOOL)toast {
    self = [super init];
    if (self) {
        slot = slotIndex;
        isToast = toast;
        scene = [SmHudScene new];
        lastHit = CGRectNull;
    }
    return self;
}

- (void)ensurePanel {
    if (panel != nil) {
        return;
    }
    NSString *title;
    if (isToast) {
        title = @"Spaceman HUD Toast";
    } else if (slot == 0) {
        title = @"Spaceman HUD";
    } else {
        title = [NSString stringWithFormat:@"Spaceman HUD %u", (unsigned)slot + 1u];
    }
    NSRect frame = NSMakeRect(0.0, 0.0, HUD_PANEL_W, HUD_PANEL_H);
    panel = sm_overlay_panel_create(title, frame, (NSWindowLevel)SM_LAYER_HUD);
    view = [[SmHudView alloc] initWithFrame:frame];
    view.scene = scene;
    view.owner = self;
    view.wantsLayer = YES;
    view.layerContentsRedrawPolicy = NSViewLayerContentsRedrawOnSetNeedsDisplay;
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    panel.contentView = view;
    __weak SmHudPanel *weakSelf = self;
    driver = [[SmDisplayLinkDriver alloc] initWithTick:^BOOL(CFTimeInterval dt) {
        SmHudPanel *strongSelf = weakSelf;
        return strongSelf != nil ? [strongSelf tick:dt] : NO;
    }];
    if (!isToast) {
        tracker = [[SmHitRegionTracker alloc] initWithPanel:panel
                                                   onSample:^(NSPoint screenPoint, BOOL inside) {
                                                       [weakSelf sample:screenPoint inside:inside];
                                                   }];
    }
}

- (NSScreen *)screen {
    if (isToast) {
        return sm_primary_screen();
    }
    if (displayId.length > 0) {
        return sm_screen_for_uuid((const uint8_t *)displayId.bytes, displayId.length);
    }
    return slot == 0 ? sm_primary_screen() : nil;
}

- (void)syncConfig {
    [scene configureStyle:g_hud_style position:g_hud_position reduced:g_hud_reduced];
}

/* True while a workspace capsule is Shown or Leaving (not yet gone or ordered out),
 * so hovering or clicking mid-exit can catch and resurrect it like the oracle. */
- (BOOL)isCapsuleUp {
    return !isToast && ordered && scene->hasContent && ![scene isGone];
}

- (void)syncHitRect {
    if (isToast || panel == nil || tracker == nil || view == nil) {
        return;
    }
    [scene updateLayoutForBounds:view.bounds];
    BOOL up = [self isCapsuleUp];
    CGRect r = up ? scene->capsuleRect : CGRectNull;
    if (!up && hovered) {
        hovered = NO;
        scene->hoverIndex = -1;
        hud_emit(SM_HUD_EV_HOVER_CAPSULE, slot, SM_WORKSPACE_NONE, 0u, 0.0f, 0.0f, nil);
    }
    if (CGRectEqualToRect(r, lastHit)) {
        return;
    }
    lastHit = r;
    NSArray<NSValue *> *rects = @[];
    if (!CGRectIsNull(r)) {
        NSRect screenRect = sm_overlay_screen_rect_from_view(panel.frame, r);
        rects = @[ [NSValue valueWithRect:screenRect] ];
    }
    [tracker setHitRects:rects];
}

- (BOOL)placeOn:(NSScreen *)screen {
    if (screen == nil || panel == nil) {
        return NO;
    }
    NSRect sf = screen.frame;
    CGFloat margin = HUD_PANEL_MARGIN;
    CGFloat y = g_hud_position == SM_HUD_POS_TOP ? NSMaxY(sf) - margin - HUD_PANEL_H : NSMinY(sf) + margin;
    NSRect frame = NSMakeRect(round(NSMidX(sf) - HUD_PANEL_W / 2.0), round(y), HUD_PANEL_W, HUD_PANEL_H);
    if (!NSEqualRects(panel.frame, frame)) {
        [panel setFrame:frame display:NO];
        lastHit = CGRectNull;
        [self syncHitRect];
        if (CGRectIsNull(lastHit) && tracker != nil) {
            [tracker setHitRects:@[]];
        }
    }
    [driver attachToScreen:screen];
    return YES;
}

- (void)kick {
    view.needsDisplay = YES;
    [driver start];
}

- (void)orderIn {
    if (ordered) {
        return;
    }
    ordered = YES;
    NSPanel *p = panel;
    p.alphaValue = 0.0;
    [p orderFrontRegardless];
    NSTimeInterval fade = primed ? SM_OVERLAY_REVEAL_FADE : HUD_FIRST_FADE;
    primed = YES;
    [NSAnimationContext
        runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = fade;
            p.animator.alphaValue = 1.0;
        }
        completionHandler:nil];
    if (tracker != nil) {
        [tracker setActive:YES];
    }
    if (!isToast) {
        hud_display_watch_update();
    }
}

- (void)orderOutNow {
    if (!isToast) {
        hud_cancel_menu_for_slot(slot);
    }
    [scene snapHidden];
    [driver pause];
    if (!ordered) {
        return;
    }
    ordered = NO;
    if (hovered) {
        hovered = NO;
        if (!isToast) {
            hud_emit(SM_HUD_EV_HOVER_CAPSULE, slot, SM_WORKSPACE_NONE, 0u, 0.0f, 0.0f, nil);
        }
    }
    pendingDrawn = NO;
    lastHit = CGRectNull;
    [tracker setActive:NO];
    [tracker setHitRects:@[]];
    [panel orderOut:nil];
    panel.alphaValue = 1.0;
    if (!isToast) {
        hud_display_watch_update();
    }
}

- (BOOL)tick:(CFTimeInterval)dt {
    BOOL moving = [scene step:dt];
    [self syncHitRect];
    view.needsDisplay = YES;
    if (!moving && [scene isGone]) {
        [self orderOutNow];
        return NO;
    }
    return moving;
}

- (void)sample:(NSPoint)screenPoint inside:(BOOL)inside {
    if (isToast || panel == nil) {
        return;
    }
    BOOL over = inside && [self isCapsuleUp];
    if (over != hovered) {
        hovered = over;
        hud_emit(SM_HUD_EV_HOVER_CAPSULE, slot, SM_WORKSPACE_NONE, over ? 1u : 0u, 0.0f, 0.0f, nil);
    }
    NSInteger index = over
        ? [scene cellIndexAt:sm_overlay_view_point_from_screen(panel.frame, screenPoint)]
        : -1;
    if (index != scene->hoverIndex) {
        scene->hoverIndex = index;
        view.needsDisplay = YES;
    }
}

- (void)didDraw {
    if (pendingDrawn && !isToast) {
        pendingDrawn = NO;
        hud_emit(SM_HUD_EV_DRAWN, slot, SM_WORKSPACE_NONE, 0, 0.0f, 0.0f, nil);
    }
}

- (void)clickAt:(CGPoint)p secondary:(BOOL)secondary {
    if (![self isCapsuleUp]) {
        return;
    }
    NSInteger index = [scene cellIndexAt:p];
    if (index < 0 || index >= (NSInteger)scene->cells.count) {
        return;
    }
    SmHudCell *cell = scene->cells[(NSUInteger)index];
    uint8_t ws = cell->entry->ws;
    if (secondary) {
        NSString *bundle = [scene bundleAt:p index:index];
        if (bundle.length == 0 && cell->entry->apps.count == 1u) {
            bundle = cell->entry->apps.firstObject;
        }
        if (bundle.length == 0) {
            return;
        }
        hud_emit(SM_HUD_EV_SECONDARY_CLICK, slot, ws, 0, (float)p.x, (float)p.y, bundle);
        return;
    }
    hud_emit(SM_HUD_EV_SWITCH_WORKSPACE, slot, ws, 0, 0.0f, 0.0f, nil);
}

- (void)applyUpdate:(SmHudPanelUpdate *)u {
    if (u->action == SM_HUD_PANEL_HIDE_INSTANT) {
        displayId = u->displayId;
        [self orderOutNow];
        return;
    }
    if (u->action == SM_HUD_PANEL_HIDE) {
        /* Keep `displayId` during the exit fade so display checks and config updates stay on screen. */
        if (!isToast) {
            hud_cancel_menu_for_slot(slot);
        }
        if (ordered) {
            [self syncConfig];
            [scene setShown:NO instant:NO];
            [self syncHitRect];
            [self kick];
        }
        return;
    }
    displayId = u->displayId;
    NSScreen *screen = [self screen];
    if (screen == nil) {
        BOOL was = ordered;
        [self orderOutNow];
        if (was || u->shown) {
            hud_emit(SM_HUD_EV_DISPLAY_DISCONNECTED, slot, SM_WORKSPACE_NONE, 0, 0.0f, 0.0f, nil);
        }
        return;
    }
    if (!u->shown && !isToast) {
        hud_cancel_menu_for_slot(slot);
    }
    BOOL wasOrdered = ordered;
    if (!wasOrdered && !u->shown) {
        return;
    }
    [self ensurePanel];
    [self syncConfig];
    if (!wasOrdered) {
        [scene snapHidden];
    }
    [scene applyUpdate:u];
    [scene setShown:u->shown instant:NO];
    [self placeOn:screen];
    if (u->fresh || !wasOrdered) {
        pendingDrawn = YES;
    }
    if (!wasOrdered) {
        [self orderIn];
    }
    [self syncHitRect];
    if (hovered && [self isCapsuleUp] && panel != nil) {
        scene->hoverIndex = [scene cellIndexAt:sm_overlay_view_point_from_screen(panel.frame, NSEvent.mouseLocation)];
    }
    [self kick];
}

- (void)showToast:(SmHudCommand *)c {
    if (!c->toastShown) {
        if (panel != nil && scene->toastActive) {
            [self syncConfig];
            [scene setToastShown:NO instant:NO];
            [self kick];
        }
        return;
    }
    NSScreen *screen = sm_primary_screen();
    if (screen == nil) {
        return;
    }
    [self ensurePanel];
    [self syncConfig];
    BOOL wasOrdered = ordered;
    if (!wasOrdered) {
        [scene snapHidden];
    }
    [self placeOn:screen];
    if (!scene->toastActive) {
        sm_spring_snap(&scene->toastOpacity, 0.0, HUD_ENTER);
        sm_spring_snap(&scene->toastScale, [scene restScale], HUD_ENTER);
        sm_spring_snap(&scene->toastDrop, [scene enterDrop], HUD_ENTER);
    }
    scene->toastActive = YES;
    scene->toastPaused = c->toastPaused;
    scene->toastMessage = c->toastMessage;
    [scene setToastShown:YES instant:NO];
    if (!wasOrdered) {
        [self orderIn];
    }
    [self kick];
}

@end

static SmHudPanel *g_hud_panels[SM_OVERLAY_POOL];
static SmHudPanel *g_hud_toast_panel;
static NSTimer *g_hud_display_timer;

static SmHudPanel *hud_panel(uint8_t slot) {
    if (slot >= SM_OVERLAY_POOL) {
        return nil;
    }
    if (g_hud_panels[slot] == nil) {
        g_hud_panels[slot] = [[SmHudPanel alloc] initWithSlot:slot isToast:NO];
    }
    return g_hud_panels[slot];
}

static SmHudPanel *hud_toast_panel(void) {
    if (g_hud_toast_panel == nil) {
        g_hud_toast_panel = [[SmHudPanel alloc] initWithSlot:0 isToast:YES];
    }
    return g_hud_toast_panel;
}

/* Hides a panel whose display went away so it is never stranded on another one. */
static void hud_display_check(void) {
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        SmHudPanel *p = g_hud_panels[i];
        if (p == nil || !p->ordered || p->displayId.length == 0) {
            continue;
        }
        if (sm_screen_for_uuid((const uint8_t *)p->displayId.bytes, p->displayId.length) == nil) {
            [p orderOutNow];
            p->displayId = nil;
            hud_emit(SM_HUD_EV_DISPLAY_DISCONNECTED, i, SM_WORKSPACE_NONE, 0, 0.0f, 0.0f, nil);
        }
    }
}

static void hud_display_watch_update(void) {
    BOOL any = NO;
    for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
        if (g_hud_panels[i] != nil && g_hud_panels[i]->ordered) {
            any = YES;
            break;
        }
    }
    sm_overlay_disconnect_watch_update(&g_hud_display_timer, any, ^{
        hud_display_check();
    });
}

/* ------------------------------------------------------------------------- */
/* Per-app context menu                                                      */
/* ------------------------------------------------------------------------- */

@interface SmHudMenuTarget : NSObject {
@public
    uint8_t slot;
    uint8_t ws;
    NSString *bundle;
}
- (void)pick:(NSMenuItem *)item;
@end

@implementation SmHudMenuTarget

- (void)pick:(NSMenuItem *)item {
    NSInteger tag = item.tag;
    if (tag <= (NSInteger)SM_HUD_MENU_SEPARATOR || tag > (NSInteger)SM_HUD_MENU_CLEAR_ROUTE) {
        return;
    }
    hud_emit(SM_HUD_EV_MENU_PICK, slot, ws, (uint8_t)tag, 0.0f, 0.0f, bundle);
}

@end

static NSMenu *g_hud_menu;
/* Bumped by every cancel and every new menu, so a queued menu that was cancelled (or
 * replaced) before it opened never opens. `g_hud_menu_slot_gen[slot]` records the latest
 * menu queued on that slot so a superseded menu never emits `MENU_CLOSED` for a newer one. */
static uint64_t g_hud_menu_generation;
static uint64_t g_hud_menu_slot_gen[SM_OVERLAY_POOL];
static NSInteger g_hud_menu_slot = -1;

void sm_hud_cancel_menu_tracking(void) {
    if (!sm_is_main_thread()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            sm_hud_cancel_menu_tracking();
        });
        return;
    }
    g_hud_menu_generation++;
    g_hud_menu_slot = -1;
    NSMenu *menu = g_hud_menu;
    if (menu != nil) {
        [menu cancelTrackingWithoutAnimation];
    }
}

static void hud_cancel_menu_for_slot(uint8_t slot) {
    if (g_hud_menu_slot == (NSInteger)slot) {
        sm_hud_cancel_menu_tracking();
    }
}

static void hud_show_menu(SmHudCommand *c) {
    if (c->menuSlot >= SM_OVERLAY_POOL) {
        return;
    }
    if (c->menuBundle.length == 0) {
        if (g_hud_menu_slot_gen[c->menuSlot] == 0) {
            hud_emit(SM_HUD_EV_MENU_CLOSED, c->menuSlot, SM_WORKSPACE_NONE, 0, 0.0f, 0.0f, nil);
        }
        return;
    }
    SmHudMenuTarget *target = [SmHudMenuTarget new];
    target->slot = c->menuSlot;
    target->ws = c->menuWs;
    target->bundle = c->menuBundle;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    for (SmHudMenuItem *spec in c->menuItems) {
        if (spec->action == SM_HUD_MENU_SEPARATOR) {
            [menu addItem:[NSMenuItem separatorItem]];
            continue;
        }
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:spec->title action:@selector(pick:) keyEquivalent:@""];
        item.target = target;
        item.tag = (NSInteger)spec->action;
        item.enabled = YES;
        item.state = spec->checked ? NSControlStateValueOn : NSControlStateValueOff;
        if (spec->symbol.length > 0) {
            if (@available(macOS 11.0, *)) {
                NSImage *image = [NSImage imageWithSystemSymbolName:spec->symbol accessibilityDescription:nil];
                if (image != nil) {
                    image.template = YES;
                    item.image = image;
                }
            }
        }
        [menu addItem:item];
    }
    NSMenu *previous = g_hud_menu;
    if (previous != nil) {
        [previous cancelTrackingWithoutAnimation];
    }
    SmHudPanel *p = g_hud_panels[c->menuSlot];
    NSView *anchor = (p != nil && p->ordered) ? p->view : nil;
    uint8_t slot = c->menuSlot;
    uint64_t generation = ++g_hud_menu_generation;
    g_hud_menu_slot = (NSInteger)slot;
    g_hud_menu_slot_gen[slot] = generation;
    NSPoint at = NSMakePoint((CGFloat)c->menuX, (CGFloat)c->menuY);
    /* Tracks after `hud_apply` returns, so the caller's loop is never re-entered mid-call. */
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (generation == g_hud_menu_generation
                && anchor != nil && anchor.window != nil && anchor.window.visible) {
                g_hud_menu = menu;
                [menu popUpMenuPositioningItem:nil atLocation:at inView:anchor];
                if (g_hud_menu == menu) {
                    g_hud_menu = nil;
                }
            }
            (void)target;
            if (g_hud_menu_slot_gen[slot] == generation) {
                g_hud_menu_slot_gen[slot] = 0;
                if (g_hud_menu_slot == (NSInteger)slot) {
                    g_hud_menu_slot = -1;
                }
                hud_emit(SM_HUD_EV_MENU_CLOSED, slot, SM_WORKSPACE_NONE, 0, 0.0f, 0.0f, nil);
            }
        }
    });
}

static void hud_sync_panel_config(SmHudPanel *p, BOOL moved) {
    if (p == nil) {
        return;
    }
    [p syncConfig];
    if (p->ordered && moved) {
        [p placeOn:[p screen]];
    }
    if (p->ordered) {
        [p syncHitRect];
        [p kick];
    }
}

/* ------------------------------------------------------------------------- */
/* C ABI                                                                     */
/* ------------------------------------------------------------------------- */

int32_t spaceman_mac_hud_apply(const uint8_t *payload, uint64_t payload_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (payload == NULL && payload_len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmHudCommand *c = hud_parse(payload, (size_t)payload_len);
        if (c == nil) {
            return SM_ERR_INVALID;
        }
        BOOL moved = c->position != g_hud_position;
        g_hud_style = c->style;
        g_hud_position = c->position;
        g_hud_reduced = c->reduced;
        switch (c->op) {
        case SM_HUD_OP_SYNC_DISPLAYS: {
            BOOL anyShown = NO;
            for (SmHudPanelUpdate *u in c->panels) {
                if (u->shown && u->action != SM_HUD_PANEL_HIDE && u->action != SM_HUD_PANEL_HIDE_INSTANT) {
                    anyShown = YES;
                    break;
                }
            }
            if (anyShown && g_hud_toast_panel != nil) {
                [g_hud_toast_panel orderOutNow];
            }
            for (SmHudPanelUpdate *u in c->panels) {
                [hud_panel(u->slot) applyUpdate:u];
            }
            break;
        }
        case SM_HUD_OP_TOAST:
            if (c->toastShown) {
                for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
                    [g_hud_panels[i] orderOutNow];
                }
                [hud_toast_panel() showToast:c];
            } else if (g_hud_toast_panel != nil) {
                [g_hud_toast_panel showToast:c];
            }
            break;
        case SM_HUD_OP_SET_CONFIG:
            for (uint8_t i = 0; i < SM_OVERLAY_POOL; i++) {
                hud_sync_panel_config(g_hud_panels[i], moved);
            }
            hud_sync_panel_config(g_hud_toast_panel, moved);
            break;
        case SM_HUD_OP_SHOW_APP_MENU:
            hud_show_menu(c);
            break;
        default:
            return SM_ERR_INVALID;
        }
        hud_display_watch_update();
    }
    return SM_OK;
}

/* Headless capsule for `spaceman_mac_render_preview_png`: no window, no NSApp, settled pose. */
NSView *sm_preview_build_hud(const uint8_t *payload, size_t len, CGSize size) {
    if (payload == NULL || !(size.width > 0.0) || !(size.height > 0.0)) {
        return nil;
    }
    SmHudCommand *c = hud_parse(payload, len);
    if (c == nil) {
        return nil;
    }
    SmHudScene *scene = [SmHudScene new];
    [scene configureStyle:c->style position:c->position reduced:c->reduced];
    [scene snapHidden];
    if (c->op == SM_HUD_OP_SYNC_DISPLAYS && c->panels.count > 0) {
        SmHudPanelUpdate *pick = c->panels.firstObject;
        for (SmHudPanelUpdate *u in c->panels) {
            if (u->shown && u->action != SM_HUD_PANEL_HIDE && u->action != SM_HUD_PANEL_HIDE_INSTANT) {
                pick = u;
                break;
            }
        }
        [scene applyUpdate:pick];
        BOOL up = pick->shown && pick->action != SM_HUD_PANEL_HIDE && pick->action != SM_HUD_PANEL_HIDE_INSTANT;
        [scene setShown:up instant:YES];
    } else if (c->op == SM_HUD_OP_TOAST) {
        scene->toastActive = YES;
        scene->toastPaused = c->toastPaused;
        scene->toastMessage = c->toastMessage;
        [scene setToastShown:c->toastShown instant:YES];
    }
    [scene settleAll];
    SmHudView *view = [[SmHudView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    view.scene = scene;
    return view;
}

SM_TEST_HOOK int32_t spaceman_mac_test_hud_shadow_cache(
    uint32_t scale, uint32_t pill_width_pt, uint32_t *out_info, uint64_t out_info_cap
) {
    if (scale == 0u || scale > HUD_SHADOW_MAX_SCALE || pill_width_pt == 0u
        || pill_width_pt > HUD_SHADOW_MAX_PILL_PT || out_info == NULL || out_info_cap < 4u) {
        return SM_ERR_INVALID;
    }
    size_t bw = (size_t)(pill_width_pt + 2u * HUD_SHADOW_PAD) * (size_t)scale;
    size_t bh = (size_t)(HUD_PILL_H_INT + 2u * HUD_SHADOW_PAD) * (size_t)scale;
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
    CGRect pill = CGRectMake((CGFloat)HUD_SHADOW_PAD, (CGFloat)HUD_SHADOW_PAD,
                             (CGFloat)pill_width_pt, HUD_PILL_H);
    CGFloat hairline = 1.0 / (CGFloat)scale;
    HudShadowCache cache = { NULL, 0u, 0u };
    hud_draw_shell(ca, pill, hairline, (CGFloat)scale, NULL);
    hud_draw_shell(cb, pill, hairline, (CGFloat)scale, &cache);
    CGImageRef first = cache.image;
    CGImageRef second = hud_shadow_cache_image(&cache, (size_t)pill_width_pt * (size_t)scale, scale);
    uint32_t reused = (first != NULL && first == second) ? 1u : 0u;
    hud_shadow_cache_clear(&cache);
    uint32_t cleared = (cache.image == NULL && cache.pillWidthPx == 0u && cache.scale == 0u) ? 1u : 0u;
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
    out_info[0] = max_diff;
    out_info[1] = max_edge;
    out_info[2] = reused;
    out_info[3] = cleared;
    return SM_OK;
}
