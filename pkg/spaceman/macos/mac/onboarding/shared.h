/* Private declarations shared across `onboarding.m` and `onboarding/`. */
#pragma once

#include "onboarding_shared.h"
#include "overlay_panel.h"

#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <string.h>

#define SM_OB_HIDDEN __attribute__((visibility("hidden")))

#define SM_OB_WIN_W          860.0
#define SM_OB_WIN_H          640.0
#define SM_OB_MIN_W          800.0
#define SM_OB_MIN_H          600.0
#define SM_OB_TOP_H          48.0
#define SM_OB_TRAFFIC_X      18.0
#define SM_OB_TRAFFIC_Y      18.0
#define SM_OB_COL_W          520.0
#define SM_OB_BOARD_W        640.0
#define SM_OB_FOOTER_PT      12.0
#define SM_OB_FOOTER_PB      28.0
#define SM_OB_FOOTER_H       32.0
#define SM_OB_FOOTER_TOTAL   (SM_OB_FOOTER_PT + SM_OB_FOOTER_H + SM_OB_FOOTER_PB)

/* Arrange board geometry (matches oracle `agent/src/onboarding/arrange.rs`). */
#define SM_OB_CARD_GAP       12.0
#define SM_OB_CARD_MAX_W     184.0
#define SM_OB_PER_ROW        5u
#define SM_OB_HEAD_H         20.0
#define SM_OB_HEAD_GAP       6.0
#define SM_OB_ROW_GAP        20.0
#define SM_OB_CAPTION_H      20.0
#define SM_OB_ASPECT         1.6
#define SM_OB_TILE_INSET     5.0
#define SM_OB_TILE_GAP       4.0
#define SM_OB_ICON_MIN       12.0
#define SM_OB_ICON_MAX       32.0
#define SM_OB_STRIP_GAP      16.0
#define SM_OB_STRIP_H        32.0
#define SM_OB_DRAG_SLOP      4.0

/* Try-it prompt geometry (matches oracle `agent/src/onboarding/prompt.rs`). */
#define SM_OB_PROMPT_H       56.0
#define SM_OB_PROMPT_INSET   16.0
#define SM_OB_MARK_W         12.0
#define SM_OB_MARK_H         4.0
#define SM_OB_SEAL           28.0

#define SM_OB_DROP_NONE      0
#define SM_OB_DROP_FLOAT     255

extern SM_OB_HIDDEN bool sm_ob_preview_suppressed;

/* Decoded model interfaces. */
@interface SmOnboardingConflict : NSObject
@property(nonatomic, assign) uint8_t kind;
@property(nonatomic, assign) int32_t pid;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, copy) NSString *name;
- (NSString *)label;
- (NSString *)actionLabel;
@end

@interface SmOnboardingWorkspaceCard : NSObject
@property(nonatomic, assign) uint8_t workspace;
@property(nonatomic, assign) uint8_t screen;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, copy) NSArray<NSString *> *keycaps;
@property(nonatomic, copy) NSArray<NSString *> *tiles;
@end

@interface SmOnboardingKeycap : NSObject
@property(nonatomic, copy) NSString *legend;
@property(nonatomic, assign) BOOL down;
@end

@interface SmOnboardingModel : NSObject
@property(nonatomic, assign) uint8_t op;
@property(nonatomic, assign) uint8_t appearance;
@property(nonatomic, assign) uint8_t step;
@property(nonatomic, assign) uint8_t direction;
@property(nonatomic, assign) uint8_t stepIndex;
@property(nonatomic, assign) uint8_t stepCount;
@property(nonatomic, assign) uint8_t accessibility;
@property(nonatomic, assign) uint8_t flags0;
@property(nonatomic, assign) uint8_t flags1;
@property(nonatomic, assign) uint8_t loginStatus;
@property(nonatomic, copy) NSString *loginError;
@property(nonatomic, copy) NSString *permissionListName;
@property(nonatomic, copy) NSString *permissionWaitingHint;
@property(nonatomic, copy) NSString *undoNotice;
@property(nonatomic, copy) NSArray<SmOnboardingConflict *> *conflicts;
@property(nonatomic, copy) NSArray<SmOnboardingWorkspaceCard *> *workspaces;
@property(nonatomic, copy) NSArray<NSString *> *floating;
@property(nonatomic, assign) uint8_t demoWorkspace;
@property(nonatomic, assign) SmOnboardingDemoDesk desk0;
@property(nonatomic, assign) SmOnboardingDemoDesk desk1;
@property(nonatomic, assign) uint8_t learnedCount;
@property(nonatomic, assign) uint8_t lessonCount;
@property(nonatomic, assign) uint8_t promptKind;
@property(nonatomic, assign) uint8_t promptIndex;
@property(nonatomic, copy) NSString *promptTitle;
@property(nonatomic, copy) NSArray<SmOnboardingKeycap *> *promptKeycaps;
@property(nonatomic, copy) NSString *shortcutModifier;
- (BOOL)hasF0:(uint8_t)bit;
- (BOOL)showModifierPicker;
@end

/* Hit target and root view interfaces. */
@interface SmObHit : NSObject
@property(nonatomic, assign) NSRect rect;
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) void (^action)(void);
@property(nonatomic, assign) BOOL isTile;
@property(nonatomic, assign) uint8_t tileWorkspace;
@property(nonatomic, assign) uint32_t tileIndex;
@property(nonatomic, copy) NSString *tileBundle;
@property(nonatomic, assign) NSSize tileSize;
@property(nonatomic, copy) NSString *tooltip;
@end

@interface SmOnboardingRootView : NSView
@property(nonatomic, assign) BOOL previewMode;
@property(nonatomic, strong) SmOnboardingModel *model;
@property(nonatomic, assign) SmSettingsPalette pal;
@property(nonatomic, strong) NSMutableArray<SmObHit *> *hits;
@property(nonatomic, strong) NSTrackingArea *trackingArea;
@property(nonatomic, copy) NSString *hoverKey;
@property(nonatomic, copy) NSString *pressKey;
@property(nonatomic, assign) BOOL pressInside;
/* Arrange tile drag state. */
@property(nonatomic, assign) BOOL tilePressActive;
@property(nonatomic, assign) BOOL tileDragging;
@property(nonatomic, assign) uint8_t dragFromWs;
@property(nonatomic, assign) uint32_t dragIndex;
@property(nonatomic, copy) NSString *dragBundle;
@property(nonatomic, assign) NSSize dragTileSize;
@property(nonatomic, assign) NSPoint dragStart;
@property(nonatomic, assign) NSPoint dragPoint;
@property(nonatomic, assign) NSInteger dropTarget; /* 0 = none, 1..106 = ws, 255 = float */
@property(nonatomic, strong) NSMutableArray<NSValue *> *cardDropRects;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *cardDropWs;
@property(nonatomic, assign) NSRect stripDropRect;
/* Arrange vertical scroll and active hit-rect clip (prevents overflow into the footer). */
@property(nonatomic, assign) CGFloat arrangeScrollY;
@property(nonatomic, assign) CGFloat arrangeMaxScroll;
@property(nonatomic, assign) NSRect arrangeViewport;
@property(nonatomic, assign) NSRect activeHitClip;
/* Lightweight live-only animation (step slide/fade, stage pose, waiting spinner). */
@property(nonatomic, strong) NSTimer *animTimer;
@property(nonatomic, assign) CFTimeInterval lastTick;
@property(nonatomic, assign) CGFloat stepAlpha;
@property(nonatomic, assign) CGFloat stepOffsetX;
@property(nonatomic, assign) CGFloat spinnerPhase;
@property(nonatomic, assign) BOOL hasStagePose;
@property(nonatomic, assign) SmOnboardingStagePose stagePose;
@property(nonatomic, assign) SmOnboardingStagePose stageTarget;
@property(nonatomic, assign) uint8_t lastHeldMods;
@property(nonatomic, strong) NSMutableArray<NSString *> *tooltipOwners;
- (instancetype)initWithFrame:(NSRect)frame previewMode:(BOOL)preview;
- (void)applyModel:(SmOnboardingModel *)model opening:(BOOL)opening;
- (void)cancelInteraction;
- (void)resetForClose;
- (void)clearHeldModifiers;
- (SmSettingsInteract)interact:(NSString *)key;
- (SmObHit *)addHit:(NSRect)rect key:(NSString *)key action:(void (^)(void))action;
- (NSInteger)dropTargetAt:(NSPoint)p;
@end

/* Cross-file module functions (hidden visibility, never exported). */
SM_OB_HIDDEN SmOnboardingModel *sm_ob_decode(const uint8_t *data, size_t len);
SM_OB_HIDDEN void sm_ob_buf_put_str(SmBuf *b, NSString *s);
SM_OB_HIDDEN void sm_ob_emit(uint8_t cmd);
SM_OB_HIDDEN void sm_ob_emit_resolve(SmOnboardingConflict *c);
SM_OB_HIDDEN void sm_ob_emit_cycle_tile(uint8_t from_ws, uint32_t index);
SM_OB_HIDDEN void sm_ob_emit_move_tile(uint8_t from_ws, uint32_t index, uint8_t to_ws);
SM_OB_HIDDEN void sm_ob_emit_set_floating(NSString *bundle_id, BOOL floating);
SM_OB_HIDDEN void sm_ob_emit_modifier(NSString *modifier);
SM_OB_HIDDEN uint8_t sm_ob_mods_from_flags(NSEventModifierFlags flags);
SM_OB_HIDDEN void sm_ob_emit_key(uint16_t key_code, uint8_t mods, NSString *chars);
SM_OB_HIDDEN void sm_ob_emit_mods(uint8_t mods);
SM_OB_HIDDEN void sm_ob_position_traffic_lights(NSWindow *win);
SM_OB_HIDDEN void sm_ob_draw_step(SmOnboardingRootView *view, CGContextRef ctx, NSRect area, CGFloat scale);
SM_OB_HIDDEN void sm_ob_draw_footer(SmOnboardingRootView *view, CGContextRef ctx, CGFloat scale);
