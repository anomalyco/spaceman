/* Layout, palette, and CoreGraphics drawing for the native `Cmd+Tab` Desk Switcher.
 *
 * Mirrors oracle `agent/src/switcher/{look,layout,pill,cards,tiles,drag}.rs`.
 * Every coordinate is in flipped stage/canvas space (`y = 0` at the top).
 *
 * Privacy invariant: never reads, stores, or draws window titles or `AXDocument` paths.
 * Labels come strictly from `sm_icon_app_name` / `sm_icon_fallback_name` (or `"Window"`),
 * workspace badge labels (`WorkspaceId.to_str()`), and static drag-status phrases.
 */
#include "switcher_shared.h"

#include <math.h>

/* ------------------------------------------------------------------------- */
/* Model & layout value-object implementations                               */
/* ------------------------------------------------------------------------- */

@implementation SmSwitcherApp

- (NSInteger)indexOfSelection:(SmSwitcherSelection)selection {
    NSUInteger count = self.windows.count;
    for (NSUInteger i = 0; i < count; i++) {
        SmSwitcherSelection item = sm_switcher_selection_none();
        [self.windows[i] getValue:&item];
        if (sm_switcher_selection_equal(item, selection)) {
            return (NSInteger)i;
        }
    }
    return NSNotFound;
}

- (BOOL)containsSelection:(SmSwitcherSelection)selection {
    return [self indexOfSelection:selection] != NSNotFound;
}

- (BOOL)firstSelection:(SmSwitcherSelection *)outSelection {
    if (self.windows.count == 0) {
        return NO;
    }
    if (outSelection != NULL) {
        [self.windows[0] getValue:outSelection];
    }
    return YES;
}

@end

@implementation SmSwitcherTile
@end

@implementation SmSwitcherFloat
@end

@implementation SmSwitcherWorkspace
@end

@implementation SmSwitcherDisplay
@end

@implementation SmSwitcherDragState

- (CGPoint)point {
    return CGPointMake(self.press.x + self.delta.x, self.press.y + self.delta.y);
}

- (BOOL)isSourceFloating {
    return self.selection.target_kind == SM_SWITCHER_TARGET_WINDOW;
}

- (BOOL)liftsSelection:(SmSwitcherSelection)selection {
    return self.moved && sm_switcher_selection_equal(self.selection, selection);
}

- (BOOL)isFromApp:(SmSwitcherApp *)app {
    return self.moved && app != nil && [app containsSelection:self.selection];
}

- (BOOL)resolveDrop:(SmSwitcherDrop *)outDrop {
    if (self.selection.target_kind == SM_SWITCHER_TARGET_NONE) {
        return NO;
    }
    if (self.target.kind == SM_SWITCHER_DROP_TARGET_NONE) {
        return NO;
    }
    uint8_t toWs;
    uint8_t placement;
    if (self.target.kind == SM_SWITCHER_DROP_TARGET_DESK) {
        toWs = self.target.workspace;
        placement = SM_SWITCHER_PLACEMENT_TILED;
    } else if (self.target.kind == SM_SWITCHER_DROP_TARGET_FLOAT) {
        toWs = self.selection.workspace;
        placement = SM_SWITCHER_PLACEMENT_FLOATING;
    } else {
        return NO;
    }
    BOOL srcFloating = [self isSourceFloating];
    BOOL dstFloating = (placement == SM_SWITCHER_PLACEMENT_FLOATING);
    if (toWs == self.selection.workspace && srcFloating == dstFloating) {
        return NO;
    }
    if (outDrop != NULL) {
        outDrop->from_workspace = self.selection.workspace;
        outDrop->target_kind = self.selection.target_kind;
        outDrop->to_workspace = toWs;
        outDrop->placement = placement;
        outDrop->window_id = self.selection.window_id;
        outDrop->slot = self.selection.slot;
    }
    return YES;
}

@end

static NSString *sm_switcher_fallback_ws_label(uint8_t ws) {
    if (ws >= 1u && ws <= 10u) {
        return [NSString stringWithFormat:@"%u", (unsigned)ws];
    }
    if (ws >= 11u && ws <= 36u) {
        char ch = (char)('A' + (ws - 11u));
        return [NSString stringWithFormat:@"%c", ch];
    }
    if (ws >= 37u && ws <= SM_WORKSPACE_MAX) {
        unsigned num = (unsigned)(((ws - 37u) % 10u) + 1u);
        return [NSString stringWithFormat:@"%u", num];
    }
    return @"?";
}

@implementation SmSwitcherModel

- (NSString *)labelForWorkspace:(uint8_t)workspace {
    for (SmSwitcherDisplay *display in self.displays) {
        for (SmSwitcherWorkspace *ws in display.workspaces) {
            if (ws.workspace == workspace && ws.label.length > 0) {
                return ws.label;
            }
        }
    }
    return sm_switcher_fallback_ws_label(workspace);
}

- (uint8_t)currentWorkspace {
    if (self.activeWorkspace != SM_WORKSPACE_NONE) {
        return self.activeWorkspace;
    }
    if (self.focusedVisibleWorkspace != SM_WORKSPACE_NONE) {
        return self.focusedVisibleWorkspace;
    }
    if (self.displays.count > 0 && self.displays[0].visible != SM_WORKSPACE_NONE) {
        return self.displays[0].visible;
    }
    return SM_WORKSPACE_NONE;
}

@end

@implementation SmSwitcherTileBox
@end

@implementation SmSwitcherCardLayout

- (CGPoint)badgeOrigin {
    return CGPointMake(self.screen.origin.x + SM_SW_BADGE_AT, self.screen.origin.y + SM_SW_BADGE_AT);
}

@end

@implementation SmSwitcherFloatBox
@end

@implementation SmSwitcherFloatSection
@end

typedef struct SmSwitcherRingEntry {
    SmSwitcherSelection selection;
    CGRect rect;
    CGFloat radius;
} SmSwitcherRingEntry;

@interface SmSwitcherStageLayout () {
    NSMutableArray<NSValue *> *_ringEntries;
}
- (void)addRingForSelection:(SmSwitcherSelection)selection rect:(CGRect)rect radius:(CGFloat)radius;
@end

@implementation SmSwitcherStageLayout

- (instancetype)init {
    self = [super init];
    if (self) {
        _ringEntries = [[NSMutableArray alloc] init];
        _cards = @[];
    }
    return self;
}

- (void)addRingForSelection:(SmSwitcherSelection)selection rect:(CGRect)rect radius:(CGFloat)radius {
    SmSwitcherRingEntry entry = { selection, rect, radius };
    [_ringEntries addObject:[NSValue valueWithBytes:&entry objCType:@encode(SmSwitcherRingEntry)]];
}

- (SmSwitcherRingTarget)focusRingForSelection:(SmSwitcherSelection)selection {
    for (NSValue *value in _ringEntries) {
        SmSwitcherRingEntry entry;
        [value getValue:&entry];
        if (sm_switcher_selection_equal(entry.selection, selection)) {
            SmSwitcherRingTarget t = { entry.rect, entry.radius, true };
            return t;
        }
    }
    SmSwitcherRingTarget none = { CGRectZero, 0.0, false };
    return none;
}

- (SmSwitcherRingTarget)screenRingForWorkspace:(uint8_t)workspace {
    return [self focusRingForSelection:sm_switcher_selection_ws(workspace)];
}

- (SmSwitcherDropTarget)dropAtCanvasPoint:(CGPoint)point {
    static const CGFloat kSlack = 5.0;
    if (self.floats != nil) {
        CGRect z = CGRectInset(self.floats.zone, -kSlack, -kSlack);
        if (CGRectContainsPoint(z, point)) {
            SmSwitcherDropTarget t = { SM_SWITCHER_DROP_TARGET_FLOAT, 0u };
            return t;
        }
    }
    for (SmSwitcherCardLayout *card in self.cards) {
        CGRect r = CGRectInset(card.screen, -kSlack, -kSlack);
        if (CGRectContainsPoint(r, point)) {
            SmSwitcherDropTarget t = { SM_SWITCHER_DROP_TARGET_DESK, card.workspace };
            return t;
        }
    }
    SmSwitcherDropTarget none = { SM_SWITCHER_DROP_TARGET_NONE, 0u };
    return none;
}

- (CGFloat)centringLiftForRoom:(CGFloat)room {
    CGFloat want = self.height - self.pill.height;
    CGFloat avail = isfinite(room) ? (room - self.height) : want;
    return fmax(0.0, fmin(want, avail));
}

@end

/* ------------------------------------------------------------------------- */
/* Pill & stage geometry helpers                                             */
/* ------------------------------------------------------------------------- */

static SmSwitcherPillLayout sm_switcher_pill_build(NSUInteger appCount) {
    CGFloat count = (CGFloat)(appCount > 0 ? appCount : 1);
    CGFloat gaps = (count - 1.0) * SM_SW_ICON_GAP;
    CGFloat icon = fmin(SM_SW_ICON, floor((SM_SW_ROW_MAX_W - gaps) / count));
    if (icon < 24.0) {
        icon = 24.0;
    }
    SmSwitcherPillLayout p = {
        .width = 2.0 * SM_SW_PILL_PAD + count * icon + gaps,
        .pad = SM_SW_PILL_PAD,
        .height = 2.0 * SM_SW_PILL_PAD + icon,
        .icon = icon,
    };
    return p;
}

static CGFloat sm_switcher_pill_scale(SmSwitcherPillLayout pill) {
    return pill.icon / SM_SW_ICON;
}

static CGFloat sm_switcher_pill_radius(SmSwitcherPillLayout pill) {
    return SM_SW_PILL_RADIUS * sm_switcher_pill_scale(pill);
}

CGFloat sm_switcher_pill_select_radius(SmSwitcherPillLayout pill) {
    return SM_SW_SELECT_RADIUS * sm_switcher_pill_scale(pill);
}

static CGFloat sm_switcher_pill_select_inset(SmSwitcherPillLayout pill) {
    return ceil(pill.icon / SM_SW_SELECT_INSET_DIV);
}

CGFloat sm_switcher_pill_cell_x(SmSwitcherPillLayout pill, NSUInteger index) {
    return pill.pad + (CGFloat)index * (pill.icon + SM_SW_ICON_GAP);
}

CGRect sm_switcher_pill_square(SmSwitcherPillLayout pill, NSUInteger index) {
    CGFloat inset = sm_switcher_pill_select_inset(pill);
    return CGRectMake(
        sm_switcher_pill_cell_x(pill, index) + inset,
        SM_SW_PILL_PAD + inset,
        fmax(1.0, pill.icon - 2.0 * inset),
        fmax(1.0, pill.icon - 2.0 * inset)
    );
}

static CGFloat sm_switcher_pill_pip_top(SmSwitcherPillLayout pill) {
    return pill.icon - sm_switcher_pill_select_inset(pill) - SM_SW_PIP_ABOVE_SQUARE - SM_SW_PIP;
}

static CGFloat sm_switcher_pill_label_top(SmSwitcherPillLayout pill) {
    return pill.height - SM_SW_LABEL_BOTTOM - SM_SW_LABEL_LINE;
}

static CGFloat sm_switcher_screen_width(BOOL portrait) {
    return portrait ? SM_SW_PORTRAIT_W : SM_SW_LANDSCAPE_W;
}

static CGSize sm_switcher_block_size(SmSwitcherDisplay *display) {
    CGFloat width = sm_switcher_screen_width(display.portrait);
    NSUInteger count = display.workspaces.count;
    NSUInteger rows = (count + SM_SW_MAX_CARDS_PER_ROW - 1u) / SM_SW_MAX_CARDS_PER_ROW;
    if (rows == 0u) {
        rows = 1u;
    }
    NSUInteger perRow = count < SM_SW_MAX_CARDS_PER_ROW ? count : SM_SW_MAX_CARDS_PER_ROW;
    CGFloat blockW = (CGFloat)perRow * width
        + (perRow > 1u ? (CGFloat)(perRow - 1u) * SM_SW_CARD_GAP : 0.0);
    CGFloat blockH = (CGFloat)rows * SM_SW_SCREEN_H
        + (rows > 1u ? (CGFloat)(rows - 1u) * SM_SW_ROW_GAP : 0.0);
    return CGSizeMake(blockW, blockH);
}

/* Exact mirror of oracle `hud::grow::scale_tile_in`. */
static CGRect sm_switcher_scale_tile_in(
    SmRect rect,
    CGFloat previewW,
    CGFloat previewH,
    CGFloat inset,
    CGFloat innerW,
    CGFloat innerH,
    CGFloat gap,
    CGFloat minSide
) {
    CGFloat pw = fmax(previewW, 1.0);
    CGFloat ph = fmax(previewH, 1.0);
    CGFloat tx = inset + ((CGFloat)rect.x / pw) * innerW + gap;
    CGFloat ty = inset + ((CGFloat)rect.y / ph) * innerH + gap;
    CGFloat tw = fmax(((CGFloat)rect.width / pw) * innerW - gap * 2.0, minSide);
    CGFloat th = fmax(((CGFloat)rect.height / ph) * innerH - gap * 2.0, minSide);
    return CGRectMake(tx, ty, tw, th);
}

static SmSwitcherTileBox *sm_switcher_make_tile_box(
    SmSwitcherStageLayout *stage,
    uint8_t workspace,
    SmSwitcherTile *tile,
    CGRect rect,
    CGFloat radius
) {
    [stage addRingForSelection:sm_switcher_selection_slot(workspace, tile.slot)
                          rect:rect
                        radius:radius];
    SmSwitcherTileBox *box = [[SmSwitcherTileBox alloc] init];
    box.slot = tile.slot;
    box.hasWindowId = tile.hasWindowId;
    box.windowId = tile.windowId;
    box.bundleId = tile.bundleId;
    box.rect = rect;
    return box;
}

static SmSwitcherCardLayout *sm_switcher_layout_card(
    SmSwitcherStageLayout *stage,
    SmSwitcherWorkspace *ws,
    BOOL portrait,
    CGFloat x,
    CGFloat y,
    CGFloat width
) {
    CGRect screen = CGRectMake(x, y, width, SM_SW_SCREEN_H);
    CGFloat innerW = width - 2.0 * SM_SW_DESK_INSET;
    CGFloat innerH = SM_SW_SCREEN_H - 2.0 * SM_SW_DESK_INSET;
    CGFloat previewW = portrait ? SM_SWITCHER_PREVIEW_H : SM_SWITCHER_PREVIEW_W;
    CGFloat previewH = portrait ? SM_SWITCHER_PREVIEW_W : SM_SWITCHER_PREVIEW_H;

    [stage addRingForSelection:sm_switcher_selection_ws(ws.workspace)
                          rect:screen
                        radius:SM_SW_DESK_RADIUS];

    SmSwitcherCardLayout *card = [[SmSwitcherCardLayout alloc] init];
    card.workspace = ws.workspace;
    card.label = ws.label.length > 0 ? ws.label : sm_switcher_fallback_ws_label(ws.workspace);
    card.screen = screen;

    NSUInteger count = ws.tiles.count;
    if (count == 0u) {
        card.kind = SmSwitcherCardEmpty;
        card.tiles = @[];
    } else if (ws.fullscreen && count == 1u) {
        card.kind = SmSwitcherCardFullscreenSingle;
        CGRect r = CGRectMake(x + SM_SW_DESK_INSET, y + SM_SW_DESK_INSET, innerW, innerH);
        card.tiles = @[sm_switcher_make_tile_box(stage, ws.workspace, ws.tiles[0], r, SM_SW_TILE_RADIUS)];
    } else if (ws.fullscreen) {
        card.kind = SmSwitcherCardFullscreenDeck;
        CGFloat heroX = x + SM_SW_DESK_INSET;
        CGFloat heroY = y + SM_SW_DESK_INSET;
        CGFloat heroW = innerW;
        CGFloat heroH = fmax(innerH - SM_SW_TILE_GAP - SM_SW_STACK_CHIP_H, 24.0);
        CGFloat chipsY = heroY + heroH + SM_SW_TILE_GAP;
        /* Compress chip width first, then inter-chip gaps, then sub-12pt width so every
         * slot up to SM_SWITCHER_MAX_TILES stays strictly inside the desk's inner box
         * and individually hit-testable in both landscape and portrait. */
        CGFloat chipGap = SM_SW_STACK_CHIP_GAP;
        CGFloat chipW = SM_SW_STACK_CHIP_W;
        CGFloat gaps = (CGFloat)(count - 1u) * chipGap;
        CGFloat natural = (CGFloat)count * chipW + gaps;
        if (natural > heroW) {
            static const CGFloat kMinComfortChipW = 12.0;
            if ((CGFloat)count * kMinComfortChipW + gaps <= heroW) {
                chipW = (heroW - gaps) / (CGFloat)count;
            } else if ((CGFloat)count * kMinComfortChipW <= heroW) {
                chipW = kMinComfortChipW;
                chipGap = (heroW - (CGFloat)count * chipW) / (CGFloat)(count - 1u);
            } else {
                chipGap = (heroW >= (CGFloat)count * 2.0 + (CGFloat)(count - 1u)) ? 1.0 : 0.0;
                chipW = fmax((heroW - (CGFloat)(count - 1u) * chipGap) / (CGFloat)count, 0.0);
            }
            gaps = (CGFloat)(count - 1u) * chipGap;
        }
        CGFloat rowW = (CGFloat)count * chipW + gaps;
        CGFloat startX = heroX + fmax((heroW - rowW) / 2.0, 0.0);
        CGFloat maxRight = heroX + heroW;

        NSMutableArray<SmSwitcherTileBox *> *chips = [[NSMutableArray alloc] initWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++) {
            CGFloat cx = startX + (CGFloat)i * (chipW + chipGap);
            CGFloat cw = fmin(chipW, fmax(0.0, maxRight - cx));
            CGRect r = CGRectMake(cx, chipsY, cw, SM_SW_STACK_CHIP_H);
            CGFloat chipRadius = fmin(SM_SW_STACK_CHIP_RADIUS, fmin(cw, SM_SW_STACK_CHIP_H) * 0.5);
            [chips addObject:sm_switcher_make_tile_box(
                stage, ws.workspace, ws.tiles[i], r, chipRadius
            )];
        }
        card.heroRect = CGRectMake(heroX, heroY, heroW, heroH);
        card.hasFrontSlot = ws.hasFrontSlot;
        card.frontSlot = ws.frontSlot;
        card.tiles = chips;
    } else {
        card.kind = SmSwitcherCardSplit;
        CGFloat half = SM_SW_TILE_GAP / 2.0;
        NSMutableArray<SmSwitcherTileBox *> *boxes = [[NSMutableArray alloc] initWithCapacity:count];
        for (SmSwitcherTile *tile in ws.tiles) {
            CGRect local = sm_switcher_scale_tile_in(
                tile.rect,
                previewW,
                previewH,
                SM_SW_DESK_INSET - half,
                innerW + SM_SW_TILE_GAP,
                innerH + SM_SW_TILE_GAP,
                half,
                12.0
            );
            /* Clamp inside the desk's inner box in case a preview rect slightly overshoots. */
            CGFloat minX = SM_SW_DESK_INSET;
            CGFloat minY = SM_SW_DESK_INSET;
            CGFloat maxX = SM_SW_DESK_INSET + innerW;
            CGFloat maxY = SM_SW_DESK_INSET + innerH;
            CGFloat lx = fmax(minX, fmin(local.origin.x, maxX - 1.0));
            CGFloat ly = fmax(minY, fmin(local.origin.y, maxY - 1.0));
            CGFloat lw = fmax(1.0, fmin(local.size.width, maxX - lx));
            CGFloat lh = fmax(1.0, fmin(local.size.height, maxY - ly));
            CGRect r = CGRectMake(x + lx, y + ly, lw, lh);
            [boxes addObject:sm_switcher_make_tile_box(
                stage, ws.workspace, tile, r, SM_SW_TILE_RADIUS
            )];
        }
        card.tiles = boxes;
    }
    return card;
}

SmSwitcherStageLayout *sm_switcher_build_layout(SmSwitcherModel *model, BOOL dragging) {
    SmSwitcherStageLayout *stage = [[SmSwitcherStageLayout alloc] init];
    SmSwitcherPillLayout pill = sm_switcher_pill_build(model.apps.count);

    NSMutableArray<SmSwitcherDisplay *> *shown = [[NSMutableArray alloc] init];
    for (SmSwitcherDisplay *display in model.displays) {
        if (display.workspaces.count > 0u) {
            [shown addObject:display];
        }
    }

    NSUInteger shownCount = shown.count;
    CGFloat totalW = 0.0;
    CGSize sizes[SM_SWITCHER_MAX_DISPLAYS];
    for (NSUInteger i = 0; i < shownCount && i < SM_SWITCHER_MAX_DISPLAYS; i++) {
        sizes[i] = sm_switcher_block_size(shown[i]);
        totalW += sizes[i].width;
    }
    if (shownCount > 1u) {
        totalW += SM_SW_DISPLAY_GAP * (CGFloat)(shownCount - 1u);
    }
    BOOL sideBySide = totalW <= SM_SW_DOCK_MAX_W;

    NSMutableArray<SmSwitcherCardLayout *> *cards = [[NSMutableArray alloc] init];
    CGFloat canvasW = 0.0;
    CGFloat canvasH = 0.0;
    CGFloat x = 0.0;
    CGFloat y = 0.0;
    for (NSUInteger i = 0; i < shownCount && i < SM_SWITCHER_MAX_DISPLAYS; i++) {
        if (i > 0u) {
            if (sideBySide) {
                x += SM_SW_DISPLAY_GAP;
            } else {
                y += SM_SW_DISPLAY_GAP;
            }
        }
        SmSwitcherDisplay *display = shown[i];
        CGFloat cardW = sm_switcher_screen_width(display.portrait);
        NSUInteger wsCount = display.workspaces.count;
        for (NSUInteger j = 0; j < wsCount; j++) {
            NSUInteger row = j / SM_SW_MAX_CARDS_PER_ROW;
            NSUInteger col = j % SM_SW_MAX_CARDS_PER_ROW;
            CGFloat cx = x + (CGFloat)col * (cardW + SM_SW_CARD_GAP);
            CGFloat cy = y + (CGFloat)row * (SM_SW_SCREEN_H + SM_SW_ROW_GAP);
            [cards addObject:sm_switcher_layout_card(
                stage, display.workspaces[j], display.portrait, cx, cy, cardW
            )];
        }
        if (sideBySide) {
            x += sizes[i].width;
            canvasH = fmax(canvasH, sizes[i].height);
            canvasW = x;
        } else {
            y += sizes[i].height;
            canvasW = fmax(canvasW, sizes[i].width);
            canvasH = y;
        }
    }
    canvasW = fmax(canvasW, SM_SW_LANDSCAPE_W);
    canvasH = fmax(canvasH, SM_SW_SCREEN_H);

    NSMutableArray<SmSwitcherFloatBox *> *allFloats = [[NSMutableArray alloc] init];
    for (SmSwitcherDisplay *display in shown) {
        for (SmSwitcherWorkspace *ws in display.workspaces) {
            for (SmSwitcherFloat *item in ws.floating) {
                SmSwitcherFloatBox *box = [[SmSwitcherFloatBox alloc] init];
                box.windowId = item.windowId;
                box.workspace = ws.workspace;
                box.bundleId = item.bundleId;
                [allFloats addObject:box];
            }
        }
    }

    CGFloat pocketW = 0.0;
    SmSwitcherFloatSection *floatSection = nil;
    if (allFloats.count > 0u || dragging) {
        CGFloat before = canvasW;
        CGFloat x0 = canvasW + SM_SW_FLOAT_BREATH;
        CGFloat cell = SM_SW_ORB_SIZE + SM_SW_ORB_GAP;
        NSUInteger capacity = 2u * SM_SW_ORB_MAX_COLS;
        NSArray<SmSwitcherFloatBox *> *hidden = @[];
        NSMutableArray<SmSwitcherFloatBox *> *visible = allFloats;
        if (allFloats.count > capacity) {
            NSRange tail = NSMakeRange(capacity - 1u, allFloats.count - (capacity - 1u));
            hidden = [allFloats subarrayWithRange:tail];
            [visible removeObjectsInRange:tail];
        }
        NSUInteger slots = visible.count + (hidden.count > 0u ? 1u : 0u);
        if (slots == 0u) {
            slots = 1u;
        }
        NSUInteger rows = slots <= SM_SW_ORB_ONE_ROW ? 1u : 2u;
        NSUInteger cols = (slots + rows - 1u) / rows;
        CGFloat blockH = (CGFloat)rows * SM_SW_ORB_SIZE + (CGFloat)(rows - 1u) * SM_SW_ORB_GAP;
        CGFloat top = (canvasH - blockH) / 2.0;

        for (NSUInteger i = 0; i < visible.count; i++) {
            SmSwitcherFloatBox *orb = visible[i];
            orb.rect = CGRectMake(
                x0 + (CGFloat)(i % cols) * cell,
                top + (CGFloat)(i / cols) * cell,
                SM_SW_ORB_SIZE,
                SM_SW_ORB_SIZE
            );
            [stage addRingForSelection:sm_switcher_selection_window(orb.workspace, orb.windowId)
                                  rect:orb.rect
                                radius:SM_SW_ORB_RADIUS];
        }

        floatSection = [[SmSwitcherFloatSection alloc] init];
        floatSection.orbs = visible;
        if (hidden.count > 0u) {
            NSUInteger idx = visible.count;
            CGRect moreRect = CGRectMake(
                x0 + (CGFloat)(idx % cols) * cell,
                top + (CGFloat)(idx / cols) * cell,
                SM_SW_ORB_SIZE,
                SM_SW_ORB_SIZE
            );
            floatSection.hasMore = YES;
            floatSection.moreRect = moreRect;
            floatSection.moreCount = hidden.count;
            for (SmSwitcherFloatBox *orb in hidden) {
                [stage addRingForSelection:sm_switcher_selection_window(orb.workspace, orb.windowId)
                                      rect:moreRect
                                    radius:SM_SW_ORB_RADIUS];
            }
        }
        if (visible.count == 0u) {
            floatSection.hasPocket = YES;
            floatSection.pocketRect = CGRectMake(x0, top, SM_SW_ORB_SIZE, SM_SW_ORB_SIZE);
        }
        CGFloat right = x0 + (CGFloat)cols * SM_SW_ORB_SIZE + (CGFloat)(cols - 1u) * SM_SW_ORB_GAP;
        CGFloat left = x0 - SM_SW_FLOAT_BREATH / 2.0;
        floatSection.zone = CGRectMake(left, 0.0, right - left, canvasH);
        canvasW = right;
        if (floatSection.hasPocket) {
            pocketW = canvasW - before;
        }
    }

    CGFloat restW = canvasW - pocketW;
    CGFloat stageW = fmax(pill.width, restW);
    CGFloat dockX = (stageW - restW) / 2.0;
    CGFloat dockY = pill.height + SM_SW_PILL_GAP;

    stage.width = stageW;
    stage.height = dockY + canvasH;
    stage.pillX = (stageW - pill.width) / 2.0;
    stage.pill = pill;
    stage.dock = CGRectMake(dockX, dockY, canvasW, canvasH);
    stage.canvasOrigin = CGPointMake(dockX, dockY);
    stage.canvasWidth = canvasW;
    stage.canvasHeight = canvasH;
    stage.pocketWidth = pocketW;
    stage.cards = cards;
    stage.floats = floatSection;
    return stage;
}

/* ------------------------------------------------------------------------- */
/* Selection, names, and drag labels                                         */
/* ------------------------------------------------------------------------- */

NSInteger sm_switcher_selected_app_index(
    SmSwitcherModel *model, BOOL hasSelected, SmSwitcherSelection selected
) {
    if (!hasSelected || selected.target_kind == SM_SWITCHER_TARGET_NONE || model == nil) {
        return NSNotFound;
    }
    NSUInteger count = model.apps.count;
    for (NSUInteger i = 0; i < count; i++) {
        if ([model.apps[i] containsSelection:selected]) {
            return (NSInteger)i;
        }
    }
    return NSNotFound;
}

static NSString *sm_switcher_app_display_name(NSString *bundleId) {
    if (bundleId.length == 0) {
        return @"Window";
    }
    NSString *name = sm_icon_app_name(bundleId);
    if (name.length > 0) {
        return name;
    }
    NSString *fallback = sm_icon_fallback_name(bundleId);
    return fallback.length > 0 ? fallback : @"Window";
}

static NSString *sm_switcher_drag_label(SmSwitcherModel *model, SmSwitcherDragState *drag) {
    if (drag == nil) {
        return @"";
    }
    BOOL floating = [drag isSourceFloating];
    uint8_t from = drag.selection.workspace;
    if (drag.target.kind == SM_SWITCHER_DROP_TARGET_NONE) {
        return @"Drop on a workspace";
    }
    if (drag.target.kind == SM_SWITCHER_DROP_TARGET_DESK) {
        uint8_t ws = drag.target.workspace;
        NSString *wsLabel = [model labelForWorkspace:ws];
        if (ws == from && !floating) {
            return [NSString stringWithFormat:@"Already on Workspace %@", wsLabel];
        }
        if (floating) {
            return [NSString stringWithFormat:@"Tile on Workspace %@", wsLabel];
        }
        return [NSString stringWithFormat:@"Move to Workspace %@", wsLabel];
    }
    if (floating) {
        return @"Already floating";
    }
    return [NSString stringWithFormat:@"Float on Workspace %@", [model labelForWorkspace:from]];
}

SmSwitcherTileBox *sm_switcher_hero_chip(
    SmSwitcherCardLayout *card, BOOL hasSelected, SmSwitcherSelection selected
) {
    if (card.tiles.count == 0u) {
        return nil;
    }
    if (hasSelected) {
        for (SmSwitcherTileBox *chip in card.tiles) {
            SmSwitcherSelection sel = sm_switcher_selection_slot(card.workspace, chip.slot);
            if (sm_switcher_selection_equal(sel, selected)) {
                return chip;
            }
        }
    }
    if (card.hasFrontSlot) {
        for (SmSwitcherTileBox *chip in card.tiles) {
            if (chip.slot == card.frontSlot) {
                return chip;
            }
        }
    }
    return card.tiles[0];
}

static BOOL sm_switcher_dims_workspace(SmSwitcherModel *model, uint8_t ws) {
    if (!model.currentOnly) {
        return NO;
    }
    uint8_t current = [model currentWorkspace];
    return current != ws;
}

static NSString *sm_switcher_selected_bundle(
    SmSwitcherModel *model, BOOL hasSelected, SmSwitcherSelection selected
) {
    if (!hasSelected || selected.target_kind == SM_SWITCHER_TARGET_NONE || model == nil) {
        return nil;
    }
    NSInteger idx = sm_switcher_selected_app_index(model, hasSelected, selected);
    if (idx != NSNotFound) {
        return model.apps[(NSUInteger)idx].bundleId;
    }
    /* When `current_only` omits another desk's app from the pill row, hovering
     * its tile or float still resolves the bundle for the label and siblings. */
    for (SmSwitcherDisplay *display in model.displays) {
        for (SmSwitcherWorkspace *ws in display.workspaces) {
            if (ws.workspace != selected.workspace) {
                continue;
            }
            if (selected.target_kind == SM_SWITCHER_TARGET_SLOT) {
                for (SmSwitcherTile *tile in ws.tiles) {
                    if (tile.slot == selected.slot) {
                        return tile.bundleId;
                    }
                }
            } else if (selected.target_kind == SM_SWITCHER_TARGET_WINDOW) {
                for (SmSwitcherFloat *fl in ws.floating) {
                    if (fl.windowId == selected.window_id) {
                        return fl.bundleId;
                    }
                }
                for (SmSwitcherTile *tile in ws.tiles) {
                    if (tile.hasWindowId && tile.windowId == selected.window_id) {
                        return tile.bundleId;
                    }
                }
            }
        }
    }
    return nil;
}

/* ------------------------------------------------------------------------- */
/* Palette (mirrors oracle `look::Palette` in sRGB)                          */
/* ------------------------------------------------------------------------- */

static SmDrawColor sm_sw_ink(BOOL dark, CGFloat alpha) {
    return dark ? sm_draw_white(alpha) : sm_draw_rgb(0x15161au, alpha);
}

static SmDrawColor sm_sw_text(BOOL dark) {
    return dark ? sm_draw_rgb(0xf4f5f7u, 1.0) : sm_draw_rgb(0x15161au, 1.0);
}

static SmDrawColor sm_sw_quiet(BOOL dark) {
    return dark ? sm_draw_rgb(0xc9cdd2u, 1.0) : sm_draw_rgb(0x3c3e44u, 1.0);
}

static SmDrawColor sm_sw_accent(CGFloat alpha) {
    return sm_draw_rgb(0x247af5u, alpha);
}

static SmDrawColor sm_sw_ring(BOOL dark, CGFloat alpha) {
    return dark ? sm_draw_white(0.78 * alpha) : sm_sw_accent(alpha);
}

static SmDrawColor sm_sw_select(BOOL dark, CGFloat alpha) {
    return dark
        ? sm_draw_white((30.0 / 255.0) * alpha)
        : sm_draw_black((36.0 / 255.0) * alpha);
}

static SmDrawColor sm_sw_sheet(BOOL dark, BOOL selected) {
    if (dark) {
        return sm_draw_white(selected ? 0.20 : 0.09);
    }
    return selected ? sm_draw_white(0.84) : sm_draw_black(0.055);
}

static SmDrawColor sm_sw_desk_tint(BOOL dark) {
    return sm_draw_white(dark ? 0.05 : 0.16);
}

static void sm_sw_badge_colors(BOOL dark, BOOL active, SmDrawColor *outFill, SmDrawColor *outInk) {
    if (dark && active) {
        *outFill = sm_draw_white(0.92);
        *outInk = sm_draw_rgb(0x15161au, 1.0);
    } else if (dark) {
        *outFill = sm_draw_black(0.28);
        *outInk = sm_draw_white(0.78);
    } else if (active) {
        *outFill = sm_draw_black(0.84);
        *outInk = sm_draw_white(1.0);
    } else {
        *outFill = sm_draw_white(0.58);
        *outInk = sm_draw_black(0.68);
    }
}

static SmDrawColor sm_sw_empty_numeral(BOOL dark) {
    return dark ? sm_draw_white(0.24) : sm_draw_black(0.22);
}

static SmDrawColor sm_sw_sibling(BOOL dark) {
    return dark ? sm_draw_white(0.46) : sm_sw_accent(0.50);
}

/* ------------------------------------------------------------------------- */
/* Continuous-corner drawing & glass surface                                 */
/* ------------------------------------------------------------------------- */

static void sm_sw_fill_squircle(CGContextRef ctx, CGRect r, CGFloat radius, SmDrawColor c) {
    if (!(c.a > 0.0005) || !(r.size.width > 0.0) || !(r.size.height > 0.0)) {
        return;
    }
    CGPathRef path = sm_settings_create_round_path(r, radius);
    if (path == NULL) {
        return;
    }
    sm_draw_set_fill(ctx, c);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

static void sm_sw_stroke_squircle_inside(
    CGContextRef ctx, CGRect r, CGFloat radius, CGFloat width, SmDrawColor c
) {
    if (!(c.a > 0.0005) || !(width > 0.0)) {
        return;
    }
    CGRect inset = CGRectInset(r, width / 2.0, width / 2.0);
    if (!(inset.size.width > 0.0) || !(inset.size.height > 0.0)) {
        return;
    }
    CGPathRef path = sm_settings_create_round_path(inset, fmax(0.0, radius - width / 2.0));
    if (path == NULL) {
        return;
    }
    sm_draw_set_stroke(ctx, c);
    CGContextSetLineWidth(ctx, width);
    CGContextAddPath(ctx, path);
    CGContextStrokePath(ctx);
    CGPathRelease(path);
}

/* Casts a shadow strictly outside `path` so translucent glass interiors remain clear. */
static void sm_sw_draw_outer_shadow(
    CGContextRef ctx,
    CGPathRef path,
    CGRect rect,
    CGFloat dy,
    CGFloat blur,
    SmDrawColor color,
    CGFloat shadowScale
) {
    if (ctx == NULL || path == NULL || !(color.a > 0.0005)) {
        return;
    }
    CGFloat pad = ceil(blur * 3.0 + fabs(dy) + 8.0);
    CGRect outer = CGRectInset(rect, -pad, -pad);
    CGContextSaveGState(ctx);
    CGContextAddRect(ctx, outer);
    CGContextAddPath(ctx, path);
    CGContextEOClip(ctx);
    sm_draw_cast_shadow(ctx, path, dy, blur, color, shadowScale);
    CGContextRestoreGState(ctx);
}

static void sm_sw_draw_glass(
    CGContextRef ctx,
    CGRect rect,
    CGFloat radius,
    BOOL dark,
    SmSwitcherGlassMode mode,
    CGFloat hairline,
    CGFloat shadowScale,
    CGFloat alpha,
    BOOL elevatedFill
) {
    if (!(alpha > 0.002) || !(rect.size.width > 0.0) || !(rect.size.height > 0.0)) {
        return;
    }
    CGPathRef path = sm_settings_create_round_path(rect, radius);
    if (path == NULL) {
        return;
    }

    BOOL usedLayer = alpha < 0.999;
    if (usedLayer) {
        CGContextSaveGState(ctx);
        CGContextSetAlpha(ctx, alpha);
        CGContextBeginTransparencyLayer(ctx, NULL);
    }

    /* Contact + ambient Core Animation shadow pair (strictly outside the glass). */
    sm_sw_draw_outer_shadow(
        ctx, path, rect, 0.5, 1.5, sm_draw_black(dark ? 0.26 : 0.10), shadowScale
    );
    sm_sw_draw_outer_shadow(
        ctx, path, rect, 14.0, 32.0, sm_draw_black(dark ? 0.32 : 0.14), shadowScale
    );

    if (mode == SmSwitcherGlassStandIn) {
        /* Frosted stand-in fill with a subtle vertical luminance sheen. */
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, path);
        CGContextClip(ctx);
        CGFloat topA = dark ? (elevatedFill ? 0.88 : 0.72) : (elevatedFill ? 0.90 : 0.78);
        CGFloat botA = dark ? (elevatedFill ? 0.82 : 0.62) : (elevatedFill ? 0.84 : 0.68);
        SmDrawColor topC = dark ? sm_draw_rgb(0x232632u, topA) : sm_draw_rgb(0xfcfdffu, topA);
        SmDrawColor botC = dark ? sm_draw_rgb(0x181a22u, botA) : sm_draw_rgb(0xf0f2f7u, botA);
        const CGFloat stops[2] = { 0.0, 1.0 };
        const CGFloat comps[8] = {
            topC.r, topC.g, topC.b, topC.a,
            botC.r, botC.g, botC.b, botC.a,
        };
        CGGradientRef grad = CGGradientCreateWithColorComponents(sm_draw_srgb(), comps, stops, 2);
        if (grad != NULL) {
            CGContextDrawLinearGradient(
                ctx,
                grad,
                CGPointMake(rect.origin.x, CGRectGetMinY(rect)),
                CGPointMake(rect.origin.x, CGRectGetMaxY(rect)),
                0
            );
            CGGradientRelease(grad);
        } else {
            sm_draw_set_fill(ctx, topC);
            CGContextFillRect(ctx, rect);
        }
        CGContextRestoreGState(ctx);
    }

    if (mode != SmSwitcherGlassNative) {
        CGFloat h = fmax(hairline, 0.5);
        /* Outer hairline holding the edge over bright pages. */
        CGRect outerR = CGRectInset(rect, -h / 2.0, -h / 2.0);
        CGPathRef outerEdge = sm_settings_create_round_path(outerR, radius + h / 2.0);
        if (outerEdge != NULL) {
            sm_draw_set_stroke(ctx, sm_draw_black(dark ? 0.30 : 0.08));
            CGContextSetLineWidth(ctx, h);
            CGContextAddPath(ctx, outerEdge);
            CGContextStrokePath(ctx);
            CGPathRelease(outerEdge);
        }

        /* Specular vertical gradient rim just inside `rect`. */
        CGRect innerR = CGRectInset(rect, h, h);
        CGPathRef innerPath = (innerR.size.width > 0.0 && innerR.size.height > 0.0)
            ? sm_settings_create_round_path(innerR, fmax(0.0, radius - h))
            : NULL;
        if (innerPath != NULL) {
            CGContextSaveGState(ctx);
            CGContextAddPath(ctx, path);
            CGContextAddPath(ctx, innerPath);
            CGContextEOClip(ctx);
            SmDrawColor rimTop = sm_draw_white(dark ? 0.36 : 0.95);
            SmDrawColor rimBot = sm_draw_white(dark ? 0.08 : 0.45);
            const CGFloat stops[2] = { 0.0, 1.0 };
            const CGFloat comps[8] = {
                rimTop.r, rimTop.g, rimTop.b, rimTop.a,
                rimBot.r, rimBot.g, rimBot.b, rimBot.a,
            };
            CGGradientRef rimGrad = CGGradientCreateWithColorComponents(
                sm_draw_srgb(), comps, stops, 2
            );
            if (rimGrad != NULL) {
                CGContextDrawLinearGradient(
                    ctx,
                    rimGrad,
                    CGPointMake(rect.origin.x, CGRectGetMinY(rect)),
                    CGPointMake(rect.origin.x, CGRectGetMaxY(rect)),
                    0
                );
                CGGradientRelease(rimGrad);
            }
            CGContextRestoreGState(ctx);

            /* 1 pt inset top catchlight. */
            CGRect shiftedR = CGRectOffset(innerR, 0.0, 1.0);
            CGPathRef shifted = sm_settings_create_round_path(shiftedR, fmax(0.0, radius - h));
            if (shifted != NULL) {
                CGContextSaveGState(ctx);
                CGContextAddPath(ctx, innerPath);
                CGContextClip(ctx);
                CGContextAddRect(ctx, CGRectInset(rect, -2.0, -2.0));
                CGContextAddPath(ctx, shifted);
                CGContextEOClip(ctx);
                sm_draw_set_fill(ctx, sm_draw_white(dark ? 0.16 : 0.85));
                CGContextFillRect(ctx, rect);
                CGContextRestoreGState(ctx);
                CGPathRelease(shifted);
            }
            CGPathRelease(innerPath);
        }
    }

    if (usedLayer) {
        CGContextEndTransparencyLayer(ctx);
        CGContextRestoreGState(ctx);
    }
    CGPathRelease(path);
}

static void sm_sw_draw_icon(
    CGContextRef ctx, NSString *bundleId, CGRect rect, CGFloat pixelBucket, CGFloat alpha
) {
    if (!(alpha > 0.002) || !(rect.size.width > 0.5) || bundleId.length == 0) {
        return;
    }
    NSImage *image = sm_icon_for_bundle(bundleId, pixelBucket);
    if (image != nil) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        [image drawInRect:rect
                 fromRect:NSZeroRect
                operation:NSCompositingOperationSourceOver
                 fraction:alpha
           respectFlipped:YES
                    hints:@{ NSImageHintInterpolation: @(NSImageInterpolationHigh) }];
        return;
    }
    CGFloat size = rect.size.width;
    /* Inset slightly to sit on the macOS icon grid when large, matching Finder icons. */
    CGRect body = size >= 48.0 ? CGRectInset(rect, size * 0.09, size * 0.09) : rect;
    CGFloat bs = body.size.width;
    sm_sw_fill_squircle(ctx, body, bs * 0.24, sm_draw_rgb(0x828a96u, alpha));
    NSString *fallback = sm_icon_fallback_name(bundleId);
    if (fallback.length == 0) {
        return;
    }
    NSString *initial = [fallback substringWithRange:[fallback rangeOfComposedCharacterSequenceAtIndex:0]];
    NSFont *font = [NSFont systemFontOfSize:sm_draw_font_size(fmax(bs * 0.56, 7.0)) weight:NSFontWeightSemibold];
    CGFloat tw = sm_draw_text_width(initial, font);
    sm_draw_text(
        initial,
        font,
        sm_draw_white(0.95 * alpha),
        body.origin.x + (bs - tw) / 2.0,
        body.origin.y,
        bs
    );
}

/* Two overlapping rounded sheets (mirrors oracle `tiles::float_glyph`). */
static void sm_sw_draw_float_glyph(CGContextRef ctx, CGRect orbRect, CGFloat size, SmDrawColor color) {
    CGFloat unit = size / 10.0;
    CGFloat totalH = 9.0 * unit;
    CGFloat ox = orbRect.origin.x + (orbRect.size.width - size) / 2.0;
    CGFloat oy = orbRect.origin.y + (orbRect.size.height - totalH) / 2.0;
    CGFloat w = 6.5 * unit;
    CGFloat h = 6.0 * unit;
    CGFloat r = 1.5 * unit;
    CGFloat stroke = fmax(unit * 1.1, 1.0);

    SmDrawColor backStroke = color;
    backStroke.a *= 0.6;
    sm_draw_stroke_round_inside(ctx, CGRectMake(ox, oy, w, h), r, stroke, backStroke);

    CGRect front = CGRectMake(ox + 3.5 * unit, oy + 3.0 * unit, w, h);
    SmDrawColor frontFill = color;
    frontFill.a *= 0.3;
    sm_draw_fill_round(ctx, front, r, frontFill);
    sm_draw_stroke_round_inside(ctx, front, r, stroke, color);
}

/* Exact mirror of oracle `tiles::icon_spot`: keeps tile icons clear of the corner badge. */
static CGRect sm_sw_icon_spot(CGRect tileRect, CGFloat want, SmSwitcherCardLayout *card) {
    static const CGFloat kClear = 2.0;
    CGFloat w = tileRect.size.width;
    CGFloat h = tileRect.size.height;
    CGRect centred = CGRectMake(
        tileRect.origin.x + (w - want) / 2.0,
        tileRect.origin.y + (h - want) / 2.0,
        want,
        want
    );
    if (card.kind == SmSwitcherCardEmpty) {
        return centred;
    }
    CGPoint bo = [card badgeOrigin];
    CGFloat bx = bo.x - tileRect.origin.x;
    CGFloat by = bo.y - tileRect.origin.y;
    CGFloat ix = (w - want) / 2.0;
    CGFloat iy = (h - want) / 2.0;
    CGFloat endX = bx + SM_SW_BADGE_D + kClear;
    CGFloat endY = by + SM_SW_BADGE_D + kClear;
    if (ix >= endX || iy >= endY || ix + want <= bx || iy + want <= by) {
        return centred;
    }
    CGFloat rx = fmax(endX, 0.0);
    CGFloat rw = w - rx;
    CGFloat rSize = floor(fmin(want, fmin(rw - 2.0 * kClear, h - 2.0 * kClear)));

    CGFloat dy = fmax(endY, 0.0);
    CGFloat dh = h - dy;
    CGFloat dSize = floor(fmin(want, fmin(w - 2.0 * kClear, dh - 2.0 * kClear)));

    if (rSize >= dSize && rSize > 0.0) {
        return CGRectMake(
            tileRect.origin.x + rx + (rw - rSize) / 2.0,
            tileRect.origin.y + (h - rSize) / 2.0,
            rSize,
            rSize
        );
    }
    if (dSize > 0.0) {
        return CGRectMake(
            tileRect.origin.x + (w - dSize) / 2.0,
            tileRect.origin.y + dy + (dh - dSize) / 2.0,
            dSize,
            dSize
        );
    }
    return CGRectZero;
}

/* ------------------------------------------------------------------------- */
/* Glass spec collection (for live `NSGlassEffectView` / `NSVisualEffectView`) */
/* ------------------------------------------------------------------------- */

NSUInteger sm_switcher_collect_glass_specs(
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    CGFloat dockLift,
    SmSwitcherGlassSpec *outSpecs,
    NSUInteger cap
) {
    if (model == nil || layout == nil || outSpecs == NULL || cap == 0u) {
        return 0u;
    }
    NSUInteger n = 0u;
    /* 1. Top app pill. */
    outSpecs[n++] = (SmSwitcherGlassSpec){
        .rect = CGRectMake(layout.pillX, 0.0, layout.pill.width, layout.pill.height),
        .radius = sm_switcher_pill_radius(layout.pill),
        .alpha = 1.0,
    };

    CGFloat ox = layout.canvasOrigin.x;
    CGFloat oy = layout.canvasOrigin.y - dockLift;

    /* 2. Desk capsules. */
    for (SmSwitcherCardLayout *card in layout.cards) {
        if (n >= cap) {
            return n;
        }
        outSpecs[n++] = (SmSwitcherGlassSpec){
            .rect = CGRectOffset(card.screen, ox, oy),
            .radius = SM_SW_DESK_RADIUS,
            .alpha = sm_switcher_dims_workspace(model, card.workspace) ? 0.38 : 1.0,
        };
    }

    /* 3. Float orbs, `+N` orb, and drag drop pocket. */
    SmSwitcherFloatSection *floats = layout.floats;
    if (floats != nil) {
        for (SmSwitcherFloatBox *orb in floats.orbs) {
            if (n >= cap) {
                return n;
            }
            outSpecs[n++] = (SmSwitcherGlassSpec){
                .rect = CGRectOffset(orb.rect, ox, oy),
                .radius = SM_SW_ORB_RADIUS,
                .alpha = sm_switcher_dims_workspace(model, orb.workspace) ? 0.38 : 1.0,
            };
        }
        if (floats.hasMore && n < cap) {
            outSpecs[n++] = (SmSwitcherGlassSpec){
                .rect = CGRectOffset(floats.moreRect, ox, oy),
                .radius = SM_SW_ORB_RADIUS,
                .alpha = 1.0,
            };
        }
        if (floats.hasPocket && n < cap) {
            outSpecs[n++] = (SmSwitcherGlassSpec){
                .rect = CGRectOffset(floats.pocketRect, ox, oy),
                .radius = SM_SW_ORB_RADIUS,
                .alpha = 1.0,
            };
        }
    }
    return n;
}

/* ------------------------------------------------------------------------- */
/* Settled draw state & full stage rendering                                 */
/* ------------------------------------------------------------------------- */

SmSwitcherDrawState sm_switcher_settled_draw_state(
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    BOOL dark,
    SmSwitcherGlassMode glassMode,
    CGFloat hairline,
    CGFloat shadowScale,
    BOOL dockHovered,
    SmSwitcherDragState *drag
) {
    SmSwitcherDrawState s;
    memset(&s, 0, sizeof(s));
    s.dark = dark;
    s.glassMode = glassMode;
    s.hairline = hairline;
    s.shadowScale = shadowScale;
    s.hasSelected = model.hasSelected;
    s.selected = model.selected;

    BOOL dragging = (drag != nil && drag.moved);
    NSInteger appIdx = sm_switcher_selected_app_index(model, s.hasSelected, s.selected);
    NSUInteger sqIdx = appIdx != NSNotFound ? (NSUInteger)appIdx : 0u;
    s.selectRect = sm_switcher_pill_square(layout.pill, sqIdx);
    s.selectRadius = sm_switcher_pill_select_radius(layout.pill);
    if (appIdx == NSNotFound) {
        s.selectAlpha = 0.0;
        s.labelCenterX = layout.pill.width / 2.0;
    } else {
        s.selectAlpha = dragging ? 0.4 : 1.0;
        s.labelCenterX = sm_switcher_pill_cell_x(layout.pill, sqIdx) + layout.pill.icon / 2.0;
    }

    BOOL awake = model.inDesks || dockHovered || dragging;
    s.dockLift = awake ? SM_SW_DOCK_LIFT : 0.0;
    s.dockOpacity = awake ? 1.0 : SM_SW_DOCK_REST_OPACITY;

    if (s.hasSelected) {
        SmSwitcherRingTarget ring = [layout focusRingForSelection:s.selected];
        if (!ring.valid) {
            ring = [layout screenRingForWorkspace:s.selected.workspace];
        }
        if (ring.valid) {
            s.ringRect = ring.rect;
            s.ringRadius = ring.radius;
            s.ringAlpha = dragging ? 0.0 : 1.0;
        }
    }
    return s;
}

static NSString *sm_sw_pill_label_text(
    SmSwitcherModel *model, BOOL hasSelected, SmSwitcherSelection selected
) {
    if (!hasSelected) {
        return @"No open windows";
    }
    if (selected.target_kind == SM_SWITCHER_TARGET_NONE) {
        return [NSString stringWithFormat:@"Workspace %@", [model labelForWorkspace:selected.workspace]];
    }
    NSString *bundle = sm_switcher_selected_bundle(model, hasSelected, selected);
    return sm_switcher_app_display_name(bundle);
}

static void sm_sw_draw_pill(
    CGContextRef ctx,
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    const SmSwitcherDrawState *state,
    SmSwitcherDragState *drag
) {
    SmSwitcherPillLayout pill = layout.pill;
    CGRect pillRect = CGRectMake(layout.pillX, 0.0, pill.width, pill.height);
    sm_sw_draw_glass(
        ctx,
        pillRect,
        sm_switcher_pill_radius(pill),
        state->dark,
        state->glassMode,
        state->hairline,
        state->shadowScale,
        1.0,
        NO
    );

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, layout.pillX, 0.0);

    /* Springing flat selection square (Tahoe style: no rim or glow). */
    if (state->selectAlpha > 0.002) {
        sm_sw_fill_squircle(
            ctx,
            state->selectRect,
            state->selectRadius,
            sm_sw_select(state->dark, state->selectAlpha)
        );
    }

    NSInteger selectedIdx = sm_switcher_selected_app_index(
        model, state->hasSelected, state->selected
    );

    /* App icons and multi-window pips. */
    NSUInteger appCount = model.apps.count;
    for (NSUInteger i = 0; i < appCount; i++) {
        SmSwitcherApp *app = model.apps[i];
        CGFloat x = sm_switcher_pill_cell_x(pill, i);
        CGRect iconRect = CGRectMake(x, SM_SW_PILL_PAD, pill.icon, pill.icon);
        CGFloat alpha = (drag != nil && [drag isFromApp:app]) ? 0.36 : 1.0;
        if (app.bundleId.length > 0) {
            sm_sw_draw_icon(ctx, app.bundleId, iconRect, 256.0, alpha);
        }

        NSUInteger winCount = app.windows.count;
        if (winCount >= 2u) {
            NSUInteger pips = winCount < SM_SW_MAX_PIPS ? winCount : SM_SW_MAX_PIPS;
            NSInteger litPip = NSNotFound;
            if ((NSInteger)i == selectedIdx && state->hasSelected) {
                NSInteger pos = [app indexOfSelection:state->selected];
                if (pos != NSNotFound) {
                    litPip = pos < (NSInteger)pips ? pos : (NSInteger)(pips - 1u);
                }
            }
            CGFloat total = (CGFloat)pips * SM_SW_PIP + (CGFloat)(pips - 1u) * SM_SW_PIP_GAP;
            CGFloat startX = x + (pill.icon - total) / 2.0;
            CGFloat pipY = SM_SW_PILL_PAD + sm_switcher_pill_pip_top(pill);
            for (NSUInteger p = 0; p < pips; p++) {
                CGFloat pa = ((NSInteger)p == litPip)
                    ? (state->dark ? 0.95 : 0.80)
                    : (state->dark ? 0.42 : 0.32);
                CGRect dot = CGRectMake(
                    startX + (CGFloat)p * (SM_SW_PIP + SM_SW_PIP_GAP),
                    pipY,
                    SM_SW_PIP,
                    SM_SW_PIP
                );
                sm_draw_fill_round(ctx, dot, SM_SW_PIP / 2.0, sm_sw_ink(state->dark, pa));
            }
        }
    }

    /* Selected app display name (never a window title). */
    NSString *name = sm_sw_pill_label_text(model, state->hasSelected, state->selected);
    NSFont *font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    CGFloat textW = sm_draw_text_width(name, font);
    CGFloat maxInner = fmax(1.0, pill.width - 2.0 * SM_SW_PILL_PAD);
    CGFloat boxW = fmin(fmin(textW + 8.0, SM_SW_LABEL_MAX_W), maxInner);
    CGFloat boxX = fmax(
        SM_SW_PILL_PAD,
        fmin(state->labelCenterX - boxW / 2.0, pill.width - SM_SW_PILL_PAD - boxW)
    );
    CGFloat labelTop = sm_switcher_pill_label_top(pill);
    if (textW <= boxW) {
        sm_draw_text(
            name, font, sm_sw_text(state->dark), boxX + (boxW - textW) / 2.0, labelTop, SM_SW_LABEL_LINE
        );
    } else {
        sm_draw_text_truncated(
            name, font, sm_sw_text(state->dark), boxX, labelTop, SM_SW_LABEL_LINE, boxW
        );
    }

    CGContextRestoreGState(ctx);
}

typedef NS_ENUM(uint8_t, SmSwLit) {
    SmSwLitPlain = 0,
    SmSwLitSibling = 1,
    SmSwLitSelected = 2,
};

static SmSwLit sm_sw_lit_for(
    const SmSwitcherDrawState *state,
    NSString *selectedBundle,
    BOOL dragging,
    SmSwitcherSelection selection,
    NSString *bundleId
) {
    if (!dragging && state->hasSelected && sm_switcher_selection_equal(state->selected, selection)) {
        return SmSwLitSelected;
    }
    if (bundleId.length > 0 && selectedBundle.length > 0 && [bundleId isEqualToString:selectedBundle]) {
        return SmSwLitSibling;
    }
    return SmSwLitPlain;
}

static void sm_sw_draw_tile_box(
    CGContextRef ctx,
    SmSwitcherModel *model,
    SmSwitcherCardLayout *card,
    SmSwitcherTileBox *tile,
    const SmSwitcherDrawState *state,
    NSString *selectedBundle,
    SmSwitcherDragState *drag,
    BOOL isChip
) {
    BOOL dragging = (drag != nil && drag.moved);
    SmSwitcherSelection sel = sm_switcher_selection_slot(card.workspace, tile.slot);
    SmSwLit lit = sm_sw_lit_for(state, selectedBundle, dragging, sel, tile.bundleId);
    CGFloat radius = isChip
        ? fmin(SM_SW_STACK_CHIP_RADIUS, fmin(tile.rect.size.width, tile.rect.size.height) * 0.5)
        : SM_SW_TILE_RADIUS;
    CGFloat alpha = (drag != nil && [drag liftsSelection:sel])
        ? 0.36
        : (sm_switcher_dims_workspace(model, card.workspace) ? 0.38 : 1.0);

    BOOL usedLayer = alpha < 0.999;
    if (usedLayer) {
        CGContextSaveGState(ctx);
        CGContextSetAlpha(ctx, alpha);
        CGContextBeginTransparencyLayer(ctx, NULL);
    }

    sm_sw_fill_squircle(ctx, tile.rect, radius, sm_sw_sheet(state->dark, lit == SmSwLitSelected));
    if (lit == SmSwLitSibling) {
        sm_sw_stroke_squircle_inside(ctx, tile.rect, radius, 1.0, sm_sw_sibling(state->dark));
    }
    if (tile.bundleId.length > 0) {
        CGFloat w = tile.rect.size.width;
        CGFloat h = tile.rect.size.height;
        CGFloat iconSize = isChip
            ? (w >= 8.0 ? fmin(fmax(11.0, fmin(fmin(w, h) * 0.68, 15.0)), fmax(0.0, w - 1.0)) : 0.0)
            : round(fmax(12.0, fmin(fmin(w * 0.42, h * 0.56), 28.0)));
        if (iconSize > 0.5) {
            CGRect spot = sm_sw_icon_spot(tile.rect, iconSize, card);
            if (spot.size.width > 0.5) {
                sm_sw_draw_icon(ctx, tile.bundleId, spot, 64.0, 1.0);
            }
        }
    }

    if (usedLayer) {
        CGContextEndTransparencyLayer(ctx);
        CGContextRestoreGState(ctx);
    }
}

static void sm_sw_draw_dock(
    CGContextRef ctx,
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    const SmSwitcherDrawState *state,
    SmSwitcherDragState *drag
) {
    BOOL dragging = (drag != nil && drag.moved);
    SmSwitcherDropTarget dropTarget = dragging
        ? drag.target
        : (SmSwitcherDropTarget){ SM_SWITCHER_DROP_TARGET_NONE, 0u };
    NSString *selectedBundle = sm_switcher_selected_bundle(
        model, state->hasSelected, state->selected
    );

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, layout.canvasOrigin.x, layout.canvasOrigin.y - state->dockLift);

    /* 1. Glass capsules and float orbs (shadows + stand-in/rim). */
    NSUInteger glassCount = 1u; /* pill already took slot 0 */
    for (SmSwitcherCardLayout *card in layout.cards) {
        SmSwitcherGlassMode mode = (glassCount < SM_SWITCHER_MAX_GLASS)
            ? state->glassMode
            : SmSwitcherGlassStandIn;
        glassCount++;
        CGFloat alpha = sm_switcher_dims_workspace(model, card.workspace) ? 0.38 : 1.0;
        sm_sw_draw_glass(
            ctx, card.screen, SM_SW_DESK_RADIUS, state->dark, mode,
            state->hairline, state->shadowScale, alpha, NO
        );
    }
    SmSwitcherFloatSection *floats = layout.floats;
    if (floats != nil) {
        for (SmSwitcherFloatBox *orb in floats.orbs) {
            SmSwitcherGlassMode mode = (glassCount < SM_SWITCHER_MAX_GLASS)
                ? state->glassMode
                : SmSwitcherGlassStandIn;
            glassCount++;
            CGFloat alpha = sm_switcher_dims_workspace(model, orb.workspace) ? 0.38 : 1.0;
            sm_sw_draw_glass(
                ctx, orb.rect, SM_SW_ORB_RADIUS, state->dark, mode,
                state->hairline, state->shadowScale, alpha, NO
            );
        }
        if (floats.hasMore) {
            SmSwitcherGlassMode mode = (glassCount < SM_SWITCHER_MAX_GLASS)
                ? state->glassMode
                : SmSwitcherGlassStandIn;
            glassCount++;
            sm_sw_draw_glass(
                ctx, floats.moreRect, SM_SW_ORB_RADIUS, state->dark, mode,
                state->hairline, state->shadowScale, 1.0, NO
            );
        }
        if (floats.hasPocket) {
            SmSwitcherGlassMode mode = (glassCount < SM_SWITCHER_MAX_GLASS)
                ? state->glassMode
                : SmSwitcherGlassStandIn;
            sm_sw_draw_glass(
                ctx, floats.pocketRect, SM_SW_ORB_RADIUS, state->dark, mode,
                state->hairline, state->shadowScale, 1.0, NO
            );
        }
    }

    /* 2. Ink layer drawn over the glass, at `dockOpacity`. */
    BOOL usedInkLayer = state->dockOpacity < 0.999;
    if (usedInkLayer) {
        CGContextSaveGState(ctx);
        CGContextSetAlpha(ctx, sm_draw_clamp01(state->dockOpacity));
        CGContextBeginTransparencyLayer(ctx, NULL);
    }

    /* Desk tints, hot drop highlights, and empty-desk numerals. */
    NSFont *emptyFont = [NSFont monospacedDigitSystemFontOfSize:18.0 weight:NSFontWeightMedium];
    for (SmSwitcherCardLayout *card in layout.cards) {
        BOOL hot = (dropTarget.kind == SM_SWITCHER_DROP_TARGET_DESK
                    && dropTarget.workspace == card.workspace);
        BOOL holdsSel = state->hasSelected && state->selected.workspace == card.workspace;
        if (hot) {
            sm_sw_fill_squircle(ctx, card.screen, SM_SW_DESK_RADIUS, sm_sw_ink(state->dark, 0.08));
            sm_sw_stroke_squircle_inside(
                ctx, card.screen, SM_SW_DESK_RADIUS, 1.5, sm_sw_ink(state->dark, 0.62)
            );
        } else if (holdsSel && !dragging) {
            sm_sw_fill_squircle(ctx, card.screen, SM_SW_DESK_RADIUS, sm_sw_desk_tint(state->dark));
        }
        if (card.kind == SmSwitcherCardEmpty) {
            SmDrawColor c = sm_sw_empty_numeral(state->dark);
            if (sm_switcher_dims_workspace(model, card.workspace)) {
                c.a *= 0.38;
            }
            CGFloat tw = sm_draw_text_width(card.label, emptyFont);
            sm_draw_text(
                card.label,
                emptyFont,
                c,
                card.screen.origin.x + (card.screen.size.width - tw) / 2.0,
                card.screen.origin.y,
                card.screen.size.height
            );
        }
    }

    /* Float orb ink: hot drop highlight, `+N`, and drop-pocket glyph. */
    if (floats != nil) {
        BOOL floatHot = (dropTarget.kind == SM_SWITCHER_DROP_TARGET_FLOAT);
        if (floatHot) {
            SmDrawColor fill = sm_sw_ink(state->dark, 0.08);
            SmDrawColor stroke = sm_sw_ink(state->dark, 0.62);
            for (SmSwitcherFloatBox *orb in floats.orbs) {
                sm_draw_fill_round(ctx, orb.rect, SM_SW_ORB_RADIUS, fill);
                sm_draw_stroke_round_inside(ctx, orb.rect, SM_SW_ORB_RADIUS, 1.5, stroke);
            }
            if (floats.hasMore) {
                sm_draw_fill_round(ctx, floats.moreRect, SM_SW_ORB_RADIUS, fill);
                sm_draw_stroke_round_inside(ctx, floats.moreRect, SM_SW_ORB_RADIUS, 1.5, stroke);
            }
            if (floats.hasPocket) {
                sm_draw_fill_round(ctx, floats.pocketRect, SM_SW_ORB_RADIUS, fill);
                sm_draw_stroke_round_inside(ctx, floats.pocketRect, SM_SW_ORB_RADIUS, 1.5, stroke);
            }
        }
        if (floats.hasMore) {
            NSString *moreText = [NSString stringWithFormat:@"+%lu", (unsigned long)floats.moreCount];
            NSFont *moreFont = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightSemibold];
            CGFloat tw = sm_draw_text_width(moreText, moreFont);
            sm_draw_text(
                moreText,
                moreFont,
                sm_sw_quiet(state->dark),
                floats.moreRect.origin.x + (floats.moreRect.size.width - tw) / 2.0,
                floats.moreRect.origin.y,
                floats.moreRect.size.height
            );
        }
        if (floats.hasPocket) {
            SmDrawColor glyphInk = floatHot ? sm_sw_text(state->dark) : sm_sw_quiet(state->dark);
            sm_sw_draw_float_glyph(ctx, floats.pocketRect, SM_SW_FLOAT_GLYPH, glyphInk);
        }
    }

    /* Miniature tiled windows and Fullscreen decks. */
    for (SmSwitcherCardLayout *card in layout.cards) {
        if (card.kind == SmSwitcherCardEmpty) {
            continue;
        }
        if (card.kind == SmSwitcherCardFullscreenDeck) {
            SmSwitcherTileBox *heroChip = sm_switcher_hero_chip(
                card, state->hasSelected, state->selected
            );
            SmSwLit heroLit = SmSwLitPlain;
            if (heroChip != nil) {
                SmSwitcherSelection hsel = sm_switcher_selection_slot(card.workspace, heroChip.slot);
                heroLit = sm_sw_lit_for(state, selectedBundle, dragging, hsel, heroChip.bundleId);
                if (heroLit == SmSwLitSelected) {
                    heroLit = SmSwLitPlain;
                }
            }
            CGFloat alpha = sm_switcher_dims_workspace(model, card.workspace) ? 0.38 : 1.0;
            BOOL usedHeroLayer = alpha < 0.999;
            if (usedHeroLayer) {
                CGContextSaveGState(ctx);
                CGContextSetAlpha(ctx, alpha);
                CGContextBeginTransparencyLayer(ctx, NULL);
            }
            sm_sw_fill_squircle(ctx, card.heroRect, SM_SW_TILE_RADIUS, sm_sw_sheet(state->dark, NO));
            if (heroLit == SmSwLitSibling) {
                sm_sw_stroke_squircle_inside(
                    ctx, card.heroRect, SM_SW_TILE_RADIUS, 1.0, sm_sw_sibling(state->dark)
                );
            }
            if (heroChip != nil && heroChip.bundleId.length > 0) {
                CGFloat iconSize = round(fmax(16.0, fmin(card.heroRect.size.height * 0.56, 28.0)));
                CGRect spot = sm_sw_icon_spot(card.heroRect, iconSize, card);
                if (spot.size.width > 0.5) {
                    sm_sw_draw_icon(ctx, heroChip.bundleId, spot, 64.0, 1.0);
                }
            }
            if (usedHeroLayer) {
                CGContextEndTransparencyLayer(ctx);
                CGContextRestoreGState(ctx);
            }
            for (SmSwitcherTileBox *chip in card.tiles) {
                sm_sw_draw_tile_box(ctx, model, card, chip, state, selectedBundle, drag, YES);
            }
        } else {
            for (SmSwitcherTileBox *tile in card.tiles) {
                sm_sw_draw_tile_box(ctx, model, card, tile, state, selectedBundle, drag, NO);
            }
        }
    }

    /* Floating window icons centered inside their orbs. */
    if (floats != nil) {
        for (SmSwitcherFloatBox *orb in floats.orbs) {
            SmSwitcherSelection sel = sm_switcher_selection_window(orb.workspace, orb.windowId);
            SmSwLit lit = sm_sw_lit_for(state, selectedBundle, dragging, sel, orb.bundleId);
            CGFloat alpha = (drag != nil && [drag liftsSelection:sel])
                ? 0.36
                : (sm_switcher_dims_workspace(model, orb.workspace) ? 0.38 : 1.0);
            if (lit == SmSwLitSibling) {
                SmDrawColor sc = sm_sw_sibling(state->dark);
                sc.a *= alpha;
                sm_draw_stroke_round_inside(ctx, orb.rect, SM_SW_ORB_RADIUS, 1.0, sc);
            }
            if (orb.bundleId.length > 0) {
                CGRect iconRect = CGRectMake(
                    orb.rect.origin.x + (orb.rect.size.width - SM_SW_ORB_ICON) / 2.0,
                    orb.rect.origin.y + (orb.rect.size.height - SM_SW_ORB_ICON) / 2.0,
                    SM_SW_ORB_ICON,
                    SM_SW_ORB_ICON
                );
                sm_sw_draw_icon(ctx, orb.bundleId, iconRect, 64.0, alpha);
            }
        }
    }

    /* Concentric corner workspace badges on occupied desks. */
    NSFont *badgeActiveFont = [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightBold];
    NSFont *badgeIdleFont = [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightSemibold];
    for (SmSwitcherCardLayout *card in layout.cards) {
        if (card.kind == SmSwitcherCardEmpty) {
            continue;
        }
        BOOL active = state->hasSelected && state->selected.workspace == card.workspace;
        SmDrawColor fill, ink;
        sm_sw_badge_colors(state->dark, active, &fill, &ink);
        CGFloat dim = sm_switcher_dims_workspace(model, card.workspace) ? 0.38 : 1.0;
        fill.a *= dim;
        ink.a *= dim;

        NSFont *font = active ? badgeActiveFont : badgeIdleFont;
        CGFloat tw = sm_draw_text_width(card.label, font);
        CGFloat bw = card.label.length > 1u
            ? fmax(tw + 2.0 * SM_SW_BADGE_PAD_X, SM_SW_BADGE_D)
            : SM_SW_BADGE_D;
        CGPoint bo = [card badgeOrigin];
        CGRect br = CGRectMake(bo.x, bo.y, bw, SM_SW_BADGE_D);
        sm_draw_fill_round(ctx, br, SM_SW_BADGE_R, fill);
        sm_draw_text(card.label, font, ink, bo.x + (bw - tw) / 2.0, bo.y, SM_SW_BADGE_D);
    }

    /* Single springing selection focus ring above tiles and badges. */
    if (state->ringAlpha > 0.002
        && state->ringRect.size.width > 0.5
        && state->ringRect.size.height > 0.5) {
        sm_sw_stroke_squircle_inside(
            ctx,
            state->ringRect,
            state->ringRadius,
            SM_SW_RING_STROKE,
            sm_sw_ring(state->dark, state->ringAlpha)
        );
    }

    if (usedInkLayer) {
        CGContextEndTransparencyLayer(ctx);
        CGContextRestoreGState(ctx);
    }
    CGContextRestoreGState(ctx);
}

static void sm_sw_draw_drag_ghost(
    CGContextRef ctx,
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    const SmSwitcherDrawState *state,
    SmSwitcherDragState *drag
) {
    if (drag == nil || !drag.moved) {
        return;
    }
    CGPoint pt = [drag point];
    NSString *name = sm_switcher_app_display_name(drag.bundleId);
    NSString *label = sm_switcher_drag_label(model, drag);
    NSFont *nameFont = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    NSFont *metaFont = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    CGFloat textW = fmax(sm_draw_text_width(name, nameFont), sm_draw_text_width(label, metaFont));
    CGFloat width = 8.0 + SM_SW_GHOST_ICON + 10.0 + textW + 16.0;
    CGFloat gx = (pt.x + SM_SW_GHOST_OFFSET + width > layout.width + SM_SW_GHOST_OFFSET * 3.0)
        ? (pt.x - SM_SW_GHOST_OFFSET - width)
        : (pt.x + SM_SW_GHOST_OFFSET);
    CGFloat gy = pt.y + SM_SW_GHOST_OFFSET * 0.6;
    CGRect rect = CGRectMake(gx, gy, width, SM_SW_GHOST_H);

    /* Always draw the ghost with an elevated frosted stand-in so it floats cleanly above ink. */
    sm_sw_draw_glass(
        ctx,
        rect,
        SM_SW_GHOST_RADIUS,
        state->dark,
        SmSwitcherGlassStandIn,
        state->hairline,
        state->shadowScale,
        1.0,
        YES
    );

    if (drag.bundleId.length > 0) {
        CGRect iconRect = CGRectMake(
            gx + 8.0,
            gy + (SM_SW_GHOST_H - SM_SW_GHOST_ICON) / 2.0,
            SM_SW_GHOST_ICON,
            SM_SW_GHOST_ICON
        );
        sm_sw_draw_icon(ctx, drag.bundleId, iconRect, 64.0, 1.0);
    }

    CGFloat tx = gx + 8.0 + SM_SW_GHOST_ICON + 10.0;
    CGFloat blockH = 16.0 + 3.0 + 14.0;
    CGFloat ty = gy + (SM_SW_GHOST_H - blockH) / 2.0;
    BOOL hot = (drag.target.kind != SM_SWITCHER_DROP_TARGET_NONE) && [drag resolveDrop:NULL];
    sm_draw_text(name, nameFont, sm_sw_text(state->dark), tx, ty, 16.0);
    sm_draw_text(
        label,
        metaFont,
        hot ? sm_sw_text(state->dark) : sm_sw_quiet(state->dark),
        tx,
        ty + 19.0,
        14.0
    );
}

void sm_switcher_draw_stage(
    CGContextRef ctx,
    SmSwitcherModel *model,
    SmSwitcherStageLayout *layout,
    const SmSwitcherDrawState *state,
    SmSwitcherDragState *drag
) {
    if (ctx == NULL || model == nil || layout == nil || state == NULL) {
        return;
    }
    sm_sw_draw_pill(ctx, model, layout, state, drag);
    sm_sw_draw_dock(ctx, model, layout, state, drag);
    if (drag != nil && drag.moved) {
        sm_sw_draw_drag_ghost(ctx, model, layout, state, drag);
    }
}

void sm_switcher_draw_preview_backdrop(CGContextRef ctx, CGSize size, BOOL dark) {
    CGRect full = CGRectMake(0.0, 0.0, size.width, size.height);
    if (!dark) {
        /* Refined daylight macOS-style wallpaper gradient so Light glass and shadows read crisply. */
        const CGFloat stops[3] = { 0.0, 0.55, 1.0 };
        const CGFloat colors[12] = {
            0.70, 0.79, 0.92, 1.0,
            0.80, 0.84, 0.91, 1.0,
            0.89, 0.84, 0.88, 1.0,
        };
        CGGradientRef grad = CGGradientCreateWithColorComponents(sm_draw_srgb(), colors, stops, 3);
        if (grad != NULL) {
            CGContextDrawLinearGradient(
                ctx,
                grad,
                CGPointMake(0.0, 0.0),
                CGPointMake(size.width, size.height),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation
            );
            CGGradientRelease(grad);
        } else {
            sm_draw_set_fill(ctx, sm_draw_rgb(0xcbd6e6u, 1.0));
            CGContextFillRect(ctx, full);
        }
        /* Subtle mock menu bar at top (flipped coordinates). */
        if (size.height >= 300.0) {
            sm_draw_set_fill(ctx, sm_draw_white(0.35));
            CGContextFillRect(ctx, CGRectMake(0.0, 0.0, size.width, 24.0));
            sm_draw_set_fill(ctx, sm_draw_black(0.08));
            CGContextFillRect(ctx, CGRectMake(0.0, 23.5, size.width, 0.5));
        }
        sm_draw_set_fill(ctx, sm_draw_black(0.08));
        CGContextFillRect(ctx, full);
    } else {
        /* Subtle dim scrim over `preview.m`'s dark mock-desktop gradient, matching live backdrop. */
        sm_draw_set_fill(ctx, sm_draw_black(0.14));
        CGContextFillRect(ctx, full);
    }
}
