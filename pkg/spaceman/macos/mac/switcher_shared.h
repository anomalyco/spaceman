/* Shared declarations for the native `Cmd+Tab` Desk Switcher overlay
 * (`switcher.m` + `switcher_draw.m`).
 *
 * Mirrors oracle `agent/src/switcher/{mod,look,layout,pill,cards,tiles,drag}.rs`.
 * Reuses `overlay_draw.h`, `overlay_panel.h`, and `sm_settings_create_round_path`
 * from `settings/shared.h` for continuous-corner squircles.
 *
 * Privacy invariant: zero observed window titles, `AXDocument` paths, or
 * `window-memory.json` entries ever enter any `SmSwitcher*` model, wire payload,
 * accessibility label, or log line.
 */
#pragma once

#include "internal.h"
#include "overlay_draw.h"
#include "overlay_panel.h"
#include "settings/shared.h"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

/* `SM_WIRE_SWITCHER` (kind 18) operation tags. */
#ifndef SM_SWITCHER_OP_SHOW
#define SM_SWITCHER_OP_SHOW   0u
#define SM_SWITCHER_OP_UPDATE 1u
#define SM_SWITCHER_OP_HIDE   2u
#endif

/* `SM_WIRE_SWITCHER` snapshot flags bitmask. */
#define SM_SWITCHER_FLAG_REDUCE_MOTION (1u << 0)
#define SM_SWITCHER_FLAG_CURRENT_ONLY  (1u << 1)
#define SM_SWITCHER_FLAG_IN_DESKS      (1u << 2)
#define SM_SWITCHER_FLAG_ALL \
    (SM_SWITCHER_FLAG_REDUCE_MOTION | SM_SWITCHER_FLAG_CURRENT_ONLY | SM_SWITCHER_FLAG_IN_DESKS)

/* `SwitchWindowTarget` wire tags. */
#define SM_SWITCHER_TARGET_NONE   0u
#define SM_SWITCHER_TARGET_SLOT   1u
#define SM_SWITCHER_TARGET_WINDOW 2u

/* `DropTarget` wire tags (preview drag). */
#define SM_SWITCHER_DROP_TARGET_NONE  0u
#define SM_SWITCHER_DROP_TARGET_DESK  1u
#define SM_SWITCHER_DROP_TARGET_FLOAT 2u

/* `DropPlacement` wire tags. */
#define SM_SWITCHER_PLACEMENT_TILED    0u
#define SM_SWITCHER_PLACEMENT_FLOATING 1u

/* `SM_EVENT_SWITCHER_ACTION` (kind 10) command tags. */
#define SM_SWITCHER_ACTION_HOVER   1u
#define SM_SWITCHER_ACTION_COMMIT  2u
#define SM_SWITCHER_ACTION_DROP    3u
#define SM_SWITCHER_ACTION_DISMISS 4u

/* Strict wire count & string caps (must match `switcher.blood`). */
#define SM_SWITCHER_MAX_DISPLAYS     8u
#define SM_SWITCHER_MAX_WORKSPACES   36u
#define SM_SWITCHER_MAX_TILES        32u
#define SM_SWITCHER_MAX_FLOATING     16u
#define SM_SWITCHER_MAX_APPS         32u
#define SM_SWITCHER_MAX_APP_WINDOWS  32u
#define SM_SWITCHER_MAX_STRING_BYTES 256u
#define SM_SWITCHER_MAX_LABEL_BYTES  16u
#define SM_SWITCHER_MAX_GLASS        64u

/* Normalized HUD preview coordinate space (matches `HUD_PREVIEW_RECT`). */
#define SM_SWITCHER_PREVIEW_W 1500.0
#define SM_SWITCHER_PREVIEW_H 1100.0

/* ------------------------------------------------------------------------- */
/* Visual & geometry tokens (mirrors oracle `agent/src/switcher/look.rs`)    */
/* ------------------------------------------------------------------------- */

#define SM_SW_PANEL_MAX_W      1440.0
#define SM_SW_PANEL_MAX_H      760.0
#define SM_SW_SHADOW_REACH     48.0

/* Top `Cmd+Tab` app pill (Tahoe proportions). */
#define SM_SW_ICON             128.0
#define SM_SW_ICON_GAP         6.0
#define SM_SW_PILL_PAD         24.0
#define SM_SW_ROW_MAX_W        1280.0
#define SM_SW_SELECT_INSET_DIV 32.0
#define SM_SW_SELECT_RADIUS    33.28
#define SM_SW_PILL_RADIUS      58.0
#define SM_SW_LABEL_BOTTOM     8.0
#define SM_SW_LABEL_LINE       16.0
#define SM_SW_LABEL_MAX_W      280.0
#define SM_SW_PIP              3.5
#define SM_SW_PIP_GAP          3.5
#define SM_SW_PIP_ABOVE_SQUARE 3.0
#define SM_SW_MAX_PIPS         6u
#define SM_SW_PILL_GAP         18.0

/* Desk row: 22 / 15 / 7 concentric system. */
#define SM_SW_SCREEN_H          98.0
#define SM_SW_LANDSCAPE_W       160.0
#define SM_SW_PORTRAIT_W        (SM_SW_SCREEN_H * SM_SW_SCREEN_H / SM_SW_LANDSCAPE_W)
#define SM_SW_DESK_RADIUS       22.0
#define SM_SW_DESK_INSET        7.0
#define SM_SW_TILE_RADIUS       15.0
#define SM_SW_TILE_GAP          4.0
#define SM_SW_STACK_CHIP_H      20.0
#define SM_SW_STACK_CHIP_W      26.0
#define SM_SW_STACK_CHIP_GAP    4.0
#define SM_SW_STACK_CHIP_RADIUS 6.0
#define SM_SW_DOCK_MAX_W        1000.0
#define SM_SW_DOCK_REST_OPACITY 0.92
#define SM_SW_DOCK_LIFT         3.0

/* Corner workspace badge centred on the desk's (22, 22) arc centre. */
#define SM_SW_BADGE_D     20.0
#define SM_SW_BADGE_R     (SM_SW_BADGE_D / 2.0)
#define SM_SW_BADGE_AT    (SM_SW_DESK_RADIUS - SM_SW_BADGE_R)
#define SM_SW_BADGE_PAD_X 6.0

/* Focus ring and grid spacing. */
#define SM_SW_RING_STROKE       1.5
#define SM_SW_CARD_GAP          12.0
#define SM_SW_ROW_GAP           12.0
#define SM_SW_DISPLAY_GAP       24.0
#define SM_SW_MAX_CARDS_PER_ROW 5u

/* Floating window orbs. */
#define SM_SW_FLOAT_BREATH 20.0
#define SM_SW_ORB_SIZE     44.0
#define SM_SW_ORB_RADIUS   (SM_SW_ORB_SIZE / 2.0)
#define SM_SW_ORB_ICON     30.0
#define SM_SW_ORB_GAP      8.0
#define SM_SW_ORB_ONE_ROW  3u
#define SM_SW_ORB_MAX_COLS 5u
#define SM_SW_FLOAT_GLYPH  18.0

/* Drag ghost and slop. */
#define SM_SW_GHOST_H      46.0
#define SM_SW_GHOST_ICON   30.0
#define SM_SW_GHOST_RADIUS 15.0
#define SM_SW_GHOST_OFFSET 14.0
#define SM_SW_DRAG_SLOP    4.0

/* Critically damped spring durations (seconds, zero bounce). */
#define SM_SW_SPRING_ENTER      0.11
#define SM_SW_SPRING_EXIT       0.085
#define SM_SW_SPRING_SELECT     0.14
#define SM_SW_SPRING_RING       0.14
#define SM_SW_SPRING_RING_LEAD  0.115
#define SM_SW_SPRING_RING_TRAIL 0.155
#define SM_SW_SPRING_WAKE       0.17
#define SM_SW_SPRING_HOVER      0.07
#define SM_SW_REST_SCALE        0.965
#define SM_SW_ENTER_DROP        6.0
#define SM_SW_LEAVE_FADE_SEC    0.11

/* ------------------------------------------------------------------------- */
/* Value types & immutable decoded model                                     */
/* ------------------------------------------------------------------------- */

typedef struct SmSwitcherSelection {
    uint8_t workspace;   /* 1..=106, or 0 when absent */
    uint8_t target_kind; /* SM_SWITCHER_TARGET_* */
    uint16_t pad;
    uint32_t window_id;  /* valid when target_kind == WINDOW */
    uint64_t slot;       /* valid when target_kind == SLOT */
} SmSwitcherSelection;

static inline SmSwitcherSelection sm_switcher_selection_none(void) {
    SmSwitcherSelection s = { 0u, SM_SWITCHER_TARGET_NONE, 0u, 0u, 0ull };
    return s;
}

static inline SmSwitcherSelection sm_switcher_selection_ws(uint8_t ws) {
    SmSwitcherSelection s = { ws, SM_SWITCHER_TARGET_NONE, 0u, 0u, 0ull };
    return s;
}

static inline SmSwitcherSelection sm_switcher_selection_slot(uint8_t ws, uint64_t slot) {
    SmSwitcherSelection s = { ws, SM_SWITCHER_TARGET_SLOT, 0u, 0u, slot };
    return s;
}

static inline SmSwitcherSelection sm_switcher_selection_window(uint8_t ws, uint32_t window_id) {
    SmSwitcherSelection s = { ws, SM_SWITCHER_TARGET_WINDOW, 0u, window_id, 0ull };
    return s;
}

static inline bool sm_switcher_selection_equal(SmSwitcherSelection a, SmSwitcherSelection b) {
    if (a.workspace != b.workspace || a.target_kind != b.target_kind) {
        return false;
    }
    if (a.target_kind == SM_SWITCHER_TARGET_SLOT) {
        return a.slot == b.slot;
    }
    if (a.target_kind == SM_SWITCHER_TARGET_WINDOW) {
        return a.window_id == b.window_id;
    }
    return true;
}

typedef struct SmSwitcherDropTarget {
    uint8_t kind;      /* SM_SWITCHER_DROP_TARGET_* */
    uint8_t workspace; /* 1..=106 when kind == DESK, else 0 */
} SmSwitcherDropTarget;

typedef struct SmSwitcherDrop {
    uint8_t from_workspace;
    uint8_t target_kind; /* SLOT or WINDOW */
    uint8_t to_workspace;
    uint8_t placement;   /* SM_SWITCHER_PLACEMENT_* */
    uint32_t window_id;
    uint64_t slot;
} SmSwitcherDrop;

typedef struct SmSwitcherRingTarget {
    CGRect rect;
    CGFloat radius;
    bool valid;
} SmSwitcherRingTarget;

typedef struct SmSwitcherPillLayout {
    CGFloat width;
    CGFloat pad;
    CGFloat height;
    CGFloat icon;
} SmSwitcherPillLayout;

typedef NS_ENUM(uint8_t, SmSwitcherCardKind) {
    SmSwitcherCardEmpty = 0,
    SmSwitcherCardSplit = 1,
    SmSwitcherCardFullscreenSingle = 2,
    SmSwitcherCardFullscreenDeck = 3,
};

typedef NS_ENUM(uint8_t, SmSwitcherGlassMode) {
    /* Offscreen preview (or fallback): CG draws outer shadows, frosted fill, rim & catchlight. */
    SmSwitcherGlassStandIn = 0,
    /* Live macOS 15 `NSVisualEffectView`: CG draws outer shadows, specular rim & catchlight. */
    SmSwitcherGlassVisualEffect = 1,
    /* Live macOS 26+ `NSGlassEffectView`: CG draws only outer shadows; OS draws glass & rim. */
    SmSwitcherGlassNative = 2,
};

@interface SmSwitcherApp : NSObject
@property(nonatomic, copy) NSString *bundleId; /* nil when unknown */
@property(nonatomic, copy) NSArray<NSValue *> *windows; /* boxed SmSwitcherSelection */
- (BOOL)containsSelection:(SmSwitcherSelection)selection;
- (NSInteger)indexOfSelection:(SmSwitcherSelection)selection;
- (BOOL)firstSelection:(SmSwitcherSelection *)outSelection;
@end

@interface SmSwitcherTile : NSObject
@property(nonatomic, assign) uint64_t slot;
@property(nonatomic, assign) SmRect rect;
@property(nonatomic, assign) BOOL hasWindowId;
@property(nonatomic, assign) uint32_t windowId;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, assign) BOOL active;
@end

@interface SmSwitcherFloat : NSObject
@property(nonatomic, assign) uint32_t windowId;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, assign) BOOL active;
@end

@interface SmSwitcherWorkspace : NSObject
@property(nonatomic, assign) uint8_t workspace;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, assign) BOOL fullscreen;
@property(nonatomic, assign) BOOL hasFrontSlot;
@property(nonatomic, assign) uint64_t frontSlot;
@property(nonatomic, copy) NSArray<SmSwitcherTile *> *tiles;
@property(nonatomic, copy) NSArray<SmSwitcherFloat *> *floating;
@end

@interface SmSwitcherDisplay : NSObject
@property(nonatomic, copy) NSString *displayId;
@property(nonatomic, assign) uint8_t visible; /* 0 = none */
@property(nonatomic, assign) BOOL portrait;
@property(nonatomic, copy) NSArray<SmSwitcherWorkspace *> *workspaces;
@end

@interface SmSwitcherDragState : NSObject
@property(nonatomic, assign) SmSwitcherSelection selection;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, assign) CGPoint press; /* stage space */
@property(nonatomic, assign) CGPoint delta;
@property(nonatomic, assign) BOOL moved;
@property(nonatomic, assign) SmSwitcherDropTarget target;
- (CGPoint)point;
- (BOOL)isSourceFloating;
- (BOOL)liftsSelection:(SmSwitcherSelection)selection;
- (BOOL)isFromApp:(SmSwitcherApp *)app;
- (BOOL)resolveDrop:(SmSwitcherDrop *)outDrop;
@end

@interface SmSwitcherModel : NSObject
@property(nonatomic, assign) uint8_t op;
@property(nonatomic, assign) uint8_t appearance;
@property(nonatomic, assign) BOOL reduceMotion;
@property(nonatomic, assign) BOOL currentOnly;
@property(nonatomic, assign) BOOL inDesks;
@property(nonatomic, assign) uint8_t activeWorkspace;
@property(nonatomic, assign) uint8_t focusedVisibleWorkspace;
@property(nonatomic, assign) BOOL hasSelected;
@property(nonatomic, assign) SmSwitcherSelection selected;
@property(nonatomic, copy) NSArray<SmSwitcherApp *> *apps;
@property(nonatomic, copy) NSArray<SmSwitcherDisplay *> *displays;
@property(nonatomic, strong) SmSwitcherDragState *previewDrag;
- (NSString *)labelForWorkspace:(uint8_t)workspace;
- (uint8_t)currentWorkspace;
@end

/* ------------------------------------------------------------------------- */
/* Computed 2D layout (flipped stage/canvas coordinates, y = 0 at top)       */
/* ------------------------------------------------------------------------- */

@interface SmSwitcherTileBox : NSObject
@property(nonatomic, assign) uint64_t slot;
@property(nonatomic, assign) BOOL hasWindowId;
@property(nonatomic, assign) uint32_t windowId;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, assign) CGRect rect; /* canvas space */
@end

@interface SmSwitcherCardLayout : NSObject
@property(nonatomic, assign) uint8_t workspace;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, assign) CGRect screen; /* canvas space */
@property(nonatomic, assign) SmSwitcherCardKind kind;
@property(nonatomic, assign) CGRect heroRect; /* FullscreenDeck only */
@property(nonatomic, assign) BOOL hasFrontSlot;
@property(nonatomic, assign) uint64_t frontSlot;
@property(nonatomic, copy) NSArray<SmSwitcherTileBox *> *tiles; /* split, single, or deck chips */
- (CGPoint)badgeOrigin;
@end

@interface SmSwitcherFloatBox : NSObject
@property(nonatomic, assign) uint32_t windowId;
@property(nonatomic, assign) uint8_t workspace;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, assign) CGRect rect; /* canvas space */
@end

@interface SmSwitcherFloatSection : NSObject
@property(nonatomic, assign) CGRect zone; /* canvas space */
@property(nonatomic, copy) NSArray<SmSwitcherFloatBox *> *orbs;
@property(nonatomic, assign) BOOL hasMore;
@property(nonatomic, assign) CGRect moreRect;
@property(nonatomic, assign) NSUInteger moreCount;
@property(nonatomic, assign) BOOL hasPocket;
@property(nonatomic, assign) CGRect pocketRect;
@end

@interface SmSwitcherStageLayout : NSObject
@property(nonatomic, assign) CGFloat width;
@property(nonatomic, assign) CGFloat height;
@property(nonatomic, assign) CGFloat pillX;
@property(nonatomic, assign) SmSwitcherPillLayout pill;
@property(nonatomic, assign) CGRect dock; /* stage space */
@property(nonatomic, assign) CGPoint canvasOrigin;
@property(nonatomic, assign) CGFloat canvasWidth;
@property(nonatomic, assign) CGFloat canvasHeight;
@property(nonatomic, assign) CGFloat pocketWidth;
@property(nonatomic, copy) NSArray<SmSwitcherCardLayout *> *cards;
@property(nonatomic, strong) SmSwitcherFloatSection *floats;
- (SmSwitcherRingTarget)focusRingForSelection:(SmSwitcherSelection)selection;
- (SmSwitcherRingTarget)screenRingForWorkspace:(uint8_t)workspace;
- (SmSwitcherDropTarget)dropAtCanvasPoint:(CGPoint)point;
- (CGFloat)centringLiftForRoom:(CGFloat)room;
@end

/* One glass surface descriptor in stage coordinates (used to sync live native glass views). */
typedef struct SmSwitcherGlassSpec {
    CGRect rect;
    CGFloat radius;
    CGFloat alpha;
} SmSwitcherGlassSpec;

/* Animated visual parameters passed to `sm_switcher_draw_stage`. */
typedef struct SmSwitcherDrawState {
    BOOL dark;
    SmSwitcherGlassMode glassMode;
    CGFloat hairline;
    CGFloat shadowScale;
    BOOL hasSelected;
    SmSwitcherSelection selected;
    /* Animated pill selection square (in pill-local coordinates). */
    CGRect selectRect;
    CGFloat selectRadius;
    CGFloat selectAlpha;
    /* Animated pill label center X (in pill-local coordinates). */
    CGFloat labelCenterX;
    /* Animated desk-row wake (0..1). */
    CGFloat dockLift;
    CGFloat dockOpacity;
    /* Animated focus ring (in canvas coordinates). */
    CGRect ringRect;
    CGFloat ringRadius;
    CGFloat ringAlpha;
} SmSwitcherDrawState;

/* ------------------------------------------------------------------------- */
/* `switcher_draw.m` functions                                               */
/* ------------------------------------------------------------------------- */

CGFloat sm_switcher_pill_scale(SmSwitcherPillLayout pill);
CGFloat sm_switcher_pill_radius(SmSwitcherPillLayout pill);
CGFloat sm_switcher_pill_select_radius(SmSwitcherPillLayout pill);
CGFloat sm_switcher_pill_cell_x(SmSwitcherPillLayout pill, NSUInteger index);
CGRect sm_switcher_pill_square(SmSwitcherPillLayout pill, NSUInteger index);

NSInteger sm_switcher_selected_app_index(
    SmSwitcherModel *model, BOOL hasSelected, SmSwitcherSelection selected
);
NSString *sm_switcher_app_display_name(NSString *bundleId);
NSString *sm_switcher_drag_label(SmSwitcherModel *model, SmSwitcherDragState *drag);
SmSwitcherTileBox *sm_switcher_hero_chip(
    SmSwitcherCardLayout *card, BOOL hasSelected, SmSwitcherSelection selected
);

SmSwitcherStageLayout *sm_switcher_build_layout(SmSwitcherModel *model, BOOL dragging);

/* Populates up to `cap` glass surface descriptors in stage space (with `dockLift` applied). */
NSUInteger sm_switcher_collect_glass_specs(
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    CGFloat dockLift,
    SmSwitcherGlassSpec *outSpecs,
    NSUInteger cap
);

/* Draws the entire Desk Switcher stage with its top-left at `(0, 0)` in a flipped CGContext. */
void sm_switcher_draw_stage(
    CGContextRef ctx,
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    const SmSwitcherDrawState *state,
    SmSwitcherDragState *drag
);

/* Draws a subtle preview-only backdrop (daylight gradient in Light, subtle scrim in Dark). */
void sm_switcher_draw_preview_backdrop(CGContextRef ctx, CGSize size, BOOL dark);

/* Computes the resting (settled) `SmSwitcherDrawState` for a model and layout. */
SmSwitcherDrawState sm_switcher_settled_draw_state(
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    BOOL dark,
    SmSwitcherGlassMode glassMode,
    CGFloat hairline,
    CGFloat shadowScale,
    BOOL dockHovered,
    SmSwitcherDragState *drag
);
