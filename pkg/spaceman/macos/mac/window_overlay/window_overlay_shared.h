/* Private declarations shared across `window_overlay.m` and `window_overlay/`. */
#pragma once

#import "internal.h"
#import "overlay_draw.h"
#import "overlay_panel.h"
#import <QuartzCore/QuartzCore.h>
#include "spaceman_mac_test.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define SM_WO_HIDDEN __attribute__((visibility("hidden")))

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

static const WoControl kWoNoControl __attribute__((unused)) = { WO_CONTROL_NONE, 0 };

static inline BOOL wo_control_equal(WoControl a, WoControl b) {
    return a.kind == b.kind && a.arg == b.arg;
}

static inline NSNumber *wo_control_key(WoControl c) {
    return @((unsigned)c.kind * 256u + (unsigned)c.arg);
}

/* SMW1 `SM_WIRE_WINDOW_OVERLAY` model interfaces. */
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

@interface SmWoCommand : NSObject {
@public
    uint8_t op;
    BOOL reduced;
    NSArray<SmWoDisplay *> *displays;
}
@end

/* Card plan interfaces. */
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

@interface SmWoPlan : NSObject {
@public
    CGSize size;
    CGFloat inner;
    /* Tracks first, then chips and buttons; rects relative to the card's origin. */
    NSMutableArray<SmWoItem *> *items;
}
@end

/* Scene and layer interfaces. */
@interface SmWoBox : NSObject {
@public
    SmSpring spring;
}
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

@interface SmWoScene : NSObject {
@public
    SmWoDisplay *display;
    BOOL reduced;
    NSMutableArray<SmWoCard *> *cards;
    CGFloat hairline;
    CGFloat shadowScale;
}
- (SmWoCard *)activeCard;
- (CGRect)panelBounds;
- (void)setActive:(NSInteger)index instant:(BOOL)instant;
- (BOOL)setHot:(WoControl)control instant:(BOOL)instant;
- (void)setPressed:(WoControl)control;
- (void)settleAll;
- (BOOL)step:(double)dt;
- (CGRect)cardRect;
- (WoControl)controlAt:(CGPoint)p;
- (void)drawBody:(SmWoCard *)card rect:(CGRect)rect context:(CGContextRef)ctx;
- (void)drawInContext:(CGContextRef)ctx;
@end

/* Live panels host layers in AppKit's bottom-up coordinates. Only the card face
 * (plus its one-pixel outline) needs a drawing surface. Its CTM never includes the
 * opacity/scale animation applied to the parent. */
@interface SmWoContentLayer : CALayer
@property(nonatomic, weak) SmWoScene *scene;
@property(nonatomic, weak) SmWoCard *card;
@end

/* Cross-file module functions (hidden visibility, never exported). */
SM_WO_HIDDEN SmWoCommand *sm_wo_parse(const uint8_t *payload, size_t len);
SM_WO_HIDDEN SmWoPlan *sm_wo_plan(SmWoWindow *window, SmWoDisplay *display);
SM_WO_HIDDEN NSString *sm_wo_status(SmWoWindow *window, SmWoDisplay *display, WoControl control,
                                    NSMutableArray<NSString *> *notes, NSArray<NSString *> **apps);
SM_WO_HIDDEN CGRect sm_wo_local(SmRect r, SmRect screen);
SM_WO_HIDDEN CGPoint sm_wo_place(SmRect screen, SmRect window, CGSize size, NSArray<NSValue *> *fronts);
SM_WO_HIDDEN NSArray<NSValue *> *sm_wo_fronts(SmWoDisplay *display, NSUInteger index, BOOL reaching_only);
SM_WO_HIDDEN NSFont *sm_wo_label_font(void);
SM_WO_HIDDEN void sm_wo_sync_dim(SmWoCard *card, CGPoint origin, CGFloat scale);
SM_WO_HIDDEN void sm_wo_sync_card(SmWoScene *scene, SmWoCard *card, CGPoint origin, uint32_t scale);
