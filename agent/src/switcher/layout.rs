//! Pure 2D geometry for the Desk Switcher's dock: maps a `UiSwitcherSnapshot` into deterministic
//! canvas rectangles for every workspace desk (side by side per display, displays a wider gap
//! apart), each tiled window (via `hud::grow::scale_tile_in`) and Fullscreen stack chip, and the
//! one Floating section past a Dock-style hairline at the right end that holds every floating
//! window, plus exact targets for the springing focus ring and the drop targets a drag aims at.
//! Every rectangle is in one canvas space, so a window that moves desks, or floats, flies there.

use spaceman::{
    SlotId, WorkspaceId,
    app::{
        UiSwitcherDisplay, UiSwitcherSelection, UiSwitcherSnapshot, UiSwitcherTile,
        UiSwitcherWorkspace, hud_preview_rect,
    },
    window_mru::SwitchWindowTarget,
};

use super::look::{
    CARD_GAP, DISPLAY_GAP, FLOAT_GAP, FLOAT_MAX_COLS, FLOAT_PAD, FLOAT_RADIUS, FLOAT_SEP_GAP,
    FLOAT_TILE, HEADER_GAP, HEADER_H, LANDSCAPE_W, MAX_CARDS_PER_ROW, POCKET_W, ROW_GAP, SCREEN_H,
    SCREEN_INSET, SCREEN_RADIUS, STACK_CHIP_GAP, STACK_CHIP_H, STACK_CHIP_RADIUS, STACK_CHIP_W,
    TILE_GAP, TILE_RADIUS, TRAY_MAX_W, TRAY_PAD_X,
};
use crate::hud::grow;

/// A portrait display's screen: the landscape one turned on its side at the same height.
pub const PORTRAIT_W: f32 = SCREEN_H * SCREEN_H / LANDSCAPE_W;

/// One desk's whole height: its numeral and its screen.
const CARD_H: f32 = HEADER_H + HEADER_GAP + SCREEN_H;

/// Exact canvas rectangle and corner radius for the springing selection focus ring.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RingTarget {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub radius: f32,
}

/// One miniature window (a split tile, or a Fullscreen stack chip) in canvas space.
#[derive(Clone, Debug, PartialEq)]
pub struct TileBox {
    pub slot: u64,
    /// Its window number: the tile's identity across desks, so a moved window flies.
    pub window: Option<u32>,
    pub bundle: Option<String>,
    pub rect: [f32; 4],
}

/// What sits inside a workspace desk screen.
#[derive(Clone, Debug, PartialEq)]
pub enum CardContent {
    Split(Vec<TileBox>),
    FullscreenSingle(TileBox),
    FullscreenDeck {
        hero_rect: [f32; 4],
        chips: Vec<TileBox>,
    },
    Empty,
}

/// One workspace desk: its numeral above and its miniature screen.
#[derive(Clone, Debug, PartialEq)]
pub struct CardLayout {
    pub workspace: WorkspaceId,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub screen: [f32; 4],
    pub content: CardContent,
}

/// One floating or Scratchpad window in the Floating section, in canvas space.
#[derive(Clone, Debug, PartialEq)]
pub struct FloatBox {
    pub window_id: u32,
    pub workspace: WorkspaceId,
    pub bundle: Option<String>,
    pub rect: [f32; 4],
}

/// The Floating section at the dock's right end: a hairline, a header glyph over one well as
/// tall as a desk, and its float tiles. With nothing floating it exists only while dragging, as
/// an empty drop pocket.
#[derive(Clone, Debug, PartialEq)]
pub struct FloatSection {
    /// The vertical hairline, `[x, y, w, h]`.
    pub divider: [f32; 4],
    /// The header band over the well, for its glyph.
    pub header: [f32; 4],
    pub well: [f32; 4],
    pub tiles: Vec<FloatBox>,
}

impl FloatSection {
    /// No windows float: this is the drag's drop pocket.
    #[must_use]
    pub fn is_pocket(&self) -> bool {
        self.tiles.is_empty()
    }
}

/// The laid-out dock canvas for a switcher snapshot.
#[derive(Clone, Debug, PartialEq)]
pub struct CanvasLayout {
    pub width: f32,
    pub height: f32,
    pub cards: Vec<CardLayout>,
    pub floats: Option<FloatSection>,
    /// How much of `width` is a drag's drop pocket, so the dock grows only rightward for it.
    pub pocket_w: f32,
    ring_targets: Vec<(UiSwitcherSelection, RingTarget)>,
}

/// Where a dragged window would land.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DropTarget {
    /// The workspace's desk: tiled there.
    Desk(WorkspaceId),
    /// The Floating section: floating, on its own workspace.
    Float,
}

impl CanvasLayout {
    /// Builds the dock for `snapshot`; `pocket` opens an empty Floating section to drop on
    /// (while dragging) when no window floats.
    #[must_use]
    pub fn build(snapshot: &UiSwitcherSnapshot, hair: f32, pocket: bool) -> Self {
        let shown: Vec<&UiSwitcherDisplay> = snapshot
            .displays
            .iter()
            .filter(|display| !display.workspaces.is_empty())
            .collect();
        let sizes: Vec<(f32, f32)> = shown.iter().map(|display| block_size(display)).collect();
        let side_by_side = sizes.iter().map(|(w, _)| w).sum::<f32>()
            + DISPLAY_GAP * sizes.len().saturating_sub(1) as f32
            <= TRAY_MAX_W - 2.0 * TRAY_PAD_X;

        let mut layout = Self {
            width: 0.0,
            height: 0.0,
            cards: Vec::new(),
            floats: None,
            pocket_w: 0.0,
            ring_targets: Vec::new(),
        };
        let (mut x, mut y) = (0.0_f32, 0.0_f32);
        for (index, (display, (block_w, block_h))) in shown.iter().zip(&sizes).enumerate() {
            if index > 0 {
                if side_by_side {
                    x += DISPLAY_GAP;
                } else {
                    y += DISPLAY_GAP;
                }
            }
            layout.place_cards(display, x, y, hair);
            if side_by_side {
                x += block_w;
                layout.height = layout.height.max(*block_h);
                layout.width = x;
            } else {
                y += block_h;
                layout.width = layout.width.max(*block_w);
                layout.height = y;
            }
        }
        layout.width = layout.width.max(LANDSCAPE_W);
        layout.height = layout.height.max(CARD_H);

        let floating: Vec<FloatBox> = shown
            .iter()
            .flat_map(|display| &display.workspaces)
            .flat_map(|ws| {
                ws.floating.iter().map(|float| FloatBox {
                    window_id: float.window_id,
                    workspace: ws.workspace,
                    bundle: float.bundle.clone(),
                    rect: [0.0; 4],
                })
            })
            .collect();
        if !floating.is_empty() || pocket {
            let before = layout.width;
            layout.float_section(floating, hair);
            if layout.floats.as_ref().is_some_and(FloatSection::is_pocket) {
                layout.pocket_w = layout.width - before;
            }
        }
        layout
    }

    fn place_cards(&mut self, display: &UiSwitcherDisplay, x0: f32, y0: f32, hair: f32) {
        let width = screen_width(display.portrait);
        let mut y = y0;
        for (row, chunk) in display.workspaces.chunks(MAX_CARDS_PER_ROW).enumerate() {
            if row > 0 {
                y += CARD_H + ROW_GAP;
            }
            let mut x = x0;
            for workspace in chunk {
                let card = self.layout_card(workspace, display.portrait, x, y, width, hair);
                x += width + CARD_GAP;
                self.cards.push(card);
            }
        }
    }

    /// The hairline, then one well of float tiles in two rows (one tile alone sits centred),
    /// overlapping evenly past [`FLOAT_MAX_COLS`] columns.
    fn float_section(&mut self, mut tiles: Vec<FloatBox>, hair: f32) {
        let line_x = self.width + FLOAT_SEP_GAP;
        let x = line_x + hair + FLOAT_SEP_GAP;
        let screen_y = HEADER_H + HEADER_GAP;
        let count = tiles.len();
        let cols = count.div_ceil(2).max(1);
        let natural = cols as f32 * FLOAT_TILE + (cols - 1) as f32 * FLOAT_GAP;
        let max_w = FLOAT_MAX_COLS as f32 * FLOAT_TILE + (FLOAT_MAX_COLS - 1) as f32 * FLOAT_GAP;
        let row_w = natural.min(max_w);
        let step = if cols > FLOAT_MAX_COLS {
            (row_w - FLOAT_TILE) / (cols - 1) as f32
        } else {
            FLOAT_TILE + FLOAT_GAP
        };
        let well_w = if count == 0 {
            POCKET_W
        } else {
            row_w + 2.0 * FLOAT_PAD
        };
        let top_row = count.div_ceil(2);
        for (index, tile) in tiles.iter_mut().enumerate() {
            let (row, col, in_row) = if index < top_row {
                (0, index, top_row)
            } else {
                (1, index - top_row, count - top_row)
            };
            let span = (in_row as f32 - 1.0) * step + FLOAT_TILE;
            let tx = x + (well_w - span) / 2.0 + col as f32 * step;
            let ty = if count == 1 {
                screen_y + (SCREEN_H - FLOAT_TILE) / 2.0
            } else {
                screen_y + FLOAT_PAD + row as f32 * (FLOAT_TILE + FLOAT_GAP)
            };
            tile.rect = [tx, ty, FLOAT_TILE, FLOAT_TILE];
            self.ring(
                tile.workspace,
                Some(SwitchWindowTarget::Window(tile.window_id)),
                ring_of(tile.rect, FLOAT_RADIUS),
            );
        }
        self.floats = Some(FloatSection {
            divider: [line_x, screen_y + 6.0, hair.max(0.5), SCREEN_H - 12.0],
            header: [x, 0.0, well_w, HEADER_H],
            well: [x, screen_y, well_w, SCREEN_H],
            tiles,
        });
        self.width = x + well_w;
    }

    /// Exact canvas rectangle and corner radius for `selection`, if present.
    #[must_use]
    pub fn focus_ring_for(&self, selection: UiSwitcherSelection) -> Option<RingTarget> {
        self.ring_targets
            .iter()
            .find(|(candidate, _)| *candidate == selection)
            .map(|(_, rect)| *rect)
    }

    /// The workspace's whole screen, for a selection with no window of its own listed.
    #[must_use]
    pub fn screen_ring_for(&self, workspace: WorkspaceId) -> Option<RingTarget> {
        self.focus_ring_for(UiSwitcherSelection {
            workspace,
            target: None,
        })
    }

    /// What a drag at canvas point `(x, y)` aims at: the Floating section floats the window,
    /// a desk screen (or its numeral) tiles it there. A miss by a few points still counts, so a
    /// drop on an edge isn't lost.
    #[must_use]
    pub fn drop_at(&self, x: f32, y: f32) -> Option<DropTarget> {
        const SLACK: f32 = 5.0;
        let inside = |[rx, ry, rw, rh]: [f32; 4]| {
            x >= rx - SLACK && x <= rx + rw + SLACK && y >= ry - SLACK && y <= ry + rh + SLACK
        };
        if let Some(floats) = &self.floats {
            let [wx, wy, ww, wh] = floats.well;
            // From the hairline rightward, numeral band included.
            let zone = [floats.divider[0], 0.0, wx + ww - floats.divider[0], wy + wh];
            if inside(zone) {
                return Some(DropTarget::Float);
            }
        }
        self.cards
            .iter()
            .find(|card| {
                let [sx, sy, sw, sh] = card.screen;
                inside([sx, card.y, sw, sy + sh - card.y])
            })
            .map(|card| DropTarget::Desk(card.workspace))
    }

    fn layout_card(
        &mut self,
        ws: &UiSwitcherWorkspace,
        portrait: bool,
        x: f32,
        y: f32,
        width: f32,
        hair: f32,
    ) -> CardLayout {
        let screen_y = y + HEADER_H + HEADER_GAP;
        let screen = [x, screen_y, width, SCREEN_H];
        let inner_w = width - 2.0 * hair - 2.0 * SCREEN_INSET;
        let inner_h = SCREEN_H - 2.0 * hair - 2.0 * SCREEN_INSET;
        let preview = hud_preview_rect(portrait);
        let workspace = ws.workspace;
        self.ring(
            workspace,
            None,
            RingTarget {
                x,
                y: screen_y,
                w: width,
                h: SCREEN_H,
                radius: SCREEN_RADIUS,
            },
        );

        let content = if ws.tiles.is_empty() {
            CardContent::Empty
        } else if ws.fullscreen && ws.tiles.len() == 1 {
            let rect = [
                x + SCREEN_INSET + TILE_GAP,
                screen_y + SCREEN_INSET + TILE_GAP,
                inner_w - 2.0 * TILE_GAP,
                inner_h - 2.0 * TILE_GAP,
            ];
            CardContent::FullscreenSingle(self.tile(workspace, &ws.tiles[0], rect, TILE_RADIUS))
        } else if ws.fullscreen {
            self.fullscreen_deck(ws, x, screen_y, inner_w, inner_h)
        } else {
            CardContent::Split(
                ws.tiles
                    .iter()
                    .map(|tile| {
                        let (tx, ty, tw, th) = grow::scale_tile_in(
                            tile.tile.rect,
                            preview,
                            SCREEN_INSET,
                            inner_w,
                            inner_h,
                            TILE_GAP,
                            12.0,
                        );
                        let rect = [x + tx, screen_y + ty, tw, th];
                        self.tile(workspace, tile, rect, TILE_RADIUS)
                    })
                    .collect(),
            )
        };
        CardLayout {
            workspace,
            x,
            y,
            width,
            screen,
            content,
        }
    }

    fn fullscreen_deck(
        &mut self,
        ws: &UiSwitcherWorkspace,
        card_x: f32,
        screen_y: f32,
        inner_w: f32,
        inner_h: f32,
    ) -> CardContent {
        const DECK_GAP: f32 = 4.0;
        let hero_x = card_x + SCREEN_INSET + TILE_GAP;
        let hero_y = screen_y + SCREEN_INSET + TILE_GAP;
        let hero_w = inner_w - 2.0 * TILE_GAP;
        let hero_h = (inner_h - 2.0 * TILE_GAP - DECK_GAP - STACK_CHIP_H).max(24.0);
        let chips_y = hero_y + hero_h + DECK_GAP;
        let count = ws.tiles.len();
        let gaps = count.saturating_sub(1) as f32 * STACK_CHIP_GAP;
        let natural = count as f32 * STACK_CHIP_W + gaps;
        let chip_w = if natural <= hero_w {
            STACK_CHIP_W
        } else {
            ((hero_w - gaps) / count.max(1) as f32).max(12.0)
        };
        let row_w = count as f32 * chip_w + gaps;
        let start_x = hero_x + ((hero_w - row_w) / 2.0).max(0.0);
        let chips = ws
            .tiles
            .iter()
            .enumerate()
            .map(|(index, tile)| {
                let rect = [
                    start_x + index as f32 * (chip_w + STACK_CHIP_GAP),
                    chips_y,
                    chip_w,
                    STACK_CHIP_H,
                ];
                self.tile(ws.workspace, tile, rect, STACK_CHIP_RADIUS)
            })
            .collect();
        CardContent::FullscreenDeck {
            hero_rect: [hero_x, hero_y, hero_w, hero_h],
            chips,
        }
    }

    fn tile(
        &mut self,
        workspace: WorkspaceId,
        tile: &UiSwitcherTile,
        rect: [f32; 4],
        radius: f32,
    ) -> TileBox {
        self.ring(
            workspace,
            Some(SwitchWindowTarget::Slot(SlotId(tile.tile.key))),
            ring_of(rect, radius),
        );
        TileBox {
            slot: tile.tile.key,
            window: tile.window,
            bundle: tile.tile.bundle.clone(),
            rect,
        }
    }

    fn ring(
        &mut self,
        workspace: WorkspaceId,
        target: Option<SwitchWindowTarget>,
        ring: RingTarget,
    ) {
        self.ring_targets
            .push((UiSwitcherSelection { workspace, target }, ring));
    }
}

const fn ring_of([x, y, w, h]: [f32; 4], radius: f32) -> RingTarget {
    RingTarget { x, y, w, h, radius }
}

#[must_use]
pub const fn screen_width(portrait: bool) -> f32 {
    if portrait { PORTRAIT_W } else { LANDSCAPE_W }
}

/// A display's desks, rows of at most [`MAX_CARDS_PER_ROW`], as one block.
fn block_size(display: &UiSwitcherDisplay) -> (f32, f32) {
    let width = screen_width(display.portrait);
    let rows = display.workspaces.len().div_ceil(MAX_CARDS_PER_ROW).max(1);
    let per_row = display.workspaces.len().min(MAX_CARDS_PER_ROW);
    let block_w = per_row as f32 * width + per_row.saturating_sub(1) as f32 * CARD_GAP;
    let block_h = rows as f32 * CARD_H + (rows - 1) as f32 * ROW_GAP;
    (block_w, block_h)
}
