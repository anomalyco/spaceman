//! Pure 2D geometry for the Desk Switcher's tray: maps a `UiSwitcherSnapshot` into
//! deterministic canvas rectangles for every display section, workspace desk card, tiled window
//! (via `hud::grow::scale_tile_in`), Fullscreen stack chip, Float Shelf and floating chip, plus
//! exact targets for the springing focus ring and the drop targets a drag aims at. Every
//! rectangle is in one canvas space, so a window that moves desks can fly between them.

use spaceman::{
    SlotId, WorkspaceId,
    app::{
        UiSwitcherDisplay, UiSwitcherFloat, UiSwitcherSelection, UiSwitcherSnapshot,
        UiSwitcherTile, UiSwitcherWorkspace, hud_preview_rect,
    },
    window_mru::SwitchWindowTarget,
};

use super::look::{
    CARD_GAP, CHIP, CHIP_GAP, CHIP_RADIUS, DISPLAY_GAP, DISPLAY_LABEL_GAP, DISPLAY_LABEL_H,
    FLOAT_DROP_H, FLOAT_DROP_W, HEADER_GAP, HEADER_H, LANDSCAPE_W, MAX_CARDS_PER_ROW, ROW_GAP,
    SCREEN_H, SCREEN_INSET, SCREEN_RADIUS, SHELF_GAP, SHELF_H, SHELF_PAD, STACK_CHIP_GAP,
    STACK_CHIP_H, STACK_CHIP_RADIUS, STACK_CHIP_W, TILE_GAP, TILE_RADIUS, TRAY_MAX_W, TRAY_PAD_X,
};
use crate::hud::grow;

/// A portrait display's screen: the landscape one turned on its side at the same height.
pub const PORTRAIT_W: f32 = SCREEN_H * SCREEN_H / LANDSCAPE_W;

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
    pub active: bool,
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

/// One floating or Scratchpad window chip on a desk's Float Shelf, in canvas space.
#[derive(Clone, Debug, PartialEq)]
pub struct FloatChipBox {
    pub window_id: u32,
    pub bundle: Option<String>,
    pub active: bool,
    pub rect: [f32; 4],
}

/// One workspace desk card: its header, miniature screen and Float Shelf.
#[derive(Clone, Debug, PartialEq)]
pub struct CardLayout {
    pub workspace: WorkspaceId,
    pub visible: bool,
    pub fullscreen: bool,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub screen: [f32; 4],
    /// The recessed shelf, when the desk has floats.
    pub shelf: Option<[f32; 4]>,
    /// The header's Float drop pill, drawn only while a window is dragged.
    pub float_drop: [f32; 4],
    pub content: CardContent,
    pub floats: Vec<FloatChipBox>,
    pub total_h: f32,
}

/// One display's section of desk cards.
#[derive(Clone, Debug, PartialEq)]
pub struct DisplayLayout {
    /// 1-based display number (`Display 1`, `Display 2`, ...).
    pub number: usize,
    /// Where its `Display N` label sits, with two or more displays.
    pub label: Option<(f32, f32)>,
    pub portrait: bool,
    pub visible: Option<WorkspaceId>,
    pub cards: Vec<CardLayout>,
}

/// The laid-out tray canvas for a switcher snapshot.
#[derive(Clone, Debug, PartialEq)]
pub struct CanvasLayout {
    pub width: f32,
    pub height: f32,
    pub displays: Vec<DisplayLayout>,
    ring_targets: Vec<(UiSwitcherSelection, RingTarget)>,
}

/// Where a dragged window would land.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DropTarget {
    /// The workspace's desk: tiled there.
    Desk(WorkspaceId),
    /// Its Float Shelf or header Float pill: floating there.
    Float(WorkspaceId),
}

impl DropTarget {
    #[must_use]
    pub const fn workspace(self) -> WorkspaceId {
        match self {
            Self::Desk(workspace) | Self::Float(workspace) => workspace,
        }
    }
}

/// A display's cards before they are placed.
struct Block {
    number: usize,
    display: usize,
    width: f32,
    height: f32,
}

impl CanvasLayout {
    /// Builds the complete tray layout for `snapshot`.
    #[must_use]
    pub fn build(snapshot: &UiSwitcherSnapshot, hair: f32) -> Self {
        let shown: Vec<&UiSwitcherDisplay> = snapshot
            .displays
            .iter()
            .filter(|display| !display.workspaces.is_empty())
            .collect();
        let labelled = shown.len() >= 2;
        let blocks: Vec<Block> = shown
            .iter()
            .enumerate()
            .map(|(index, display)| {
                let (width, height) = block_size(display);
                let label = if labelled {
                    DISPLAY_LABEL_H + DISPLAY_LABEL_GAP
                } else {
                    0.0
                };
                Block {
                    number: index + 1,
                    display: index,
                    width,
                    height: height + label,
                }
            })
            .collect();
        let side_by_side = blocks.iter().map(|block| block.width).sum::<f32>()
            + DISPLAY_GAP * blocks.len().saturating_sub(1) as f32
            <= TRAY_MAX_W - 2.0 * TRAY_PAD_X;

        let mut layout = Self {
            width: 0.0,
            height: 0.0,
            displays: Vec::with_capacity(blocks.len()),
            ring_targets: Vec::new(),
        };
        let (mut x, mut y) = (0.0_f32, 0.0_f32);
        for (index, block) in blocks.iter().enumerate() {
            if index > 0 {
                if side_by_side {
                    x += DISPLAY_GAP;
                } else {
                    y += DISPLAY_GAP;
                }
            }
            let display = shown[block.display];
            let label = labelled.then_some((x, y));
            let top = if labelled {
                y + DISPLAY_LABEL_H + DISPLAY_LABEL_GAP
            } else {
                y
            };
            let cards = layout.place_cards(display, x, top, hair);
            layout.displays.push(DisplayLayout {
                number: block.number,
                label,
                portrait: display.portrait,
                visible: display.visible,
                cards,
            });
            if side_by_side {
                x += block.width;
                layout.height = layout.height.max(block.height);
                layout.width = x;
            } else {
                y += block.height;
                layout.width = layout.width.max(block.width);
                layout.height = y;
            }
        }
        layout.width = layout.width.max(LANDSCAPE_W);
        layout
    }

    fn place_cards(
        &mut self,
        display: &UiSwitcherDisplay,
        x0: f32,
        y0: f32,
        hair: f32,
    ) -> Vec<CardLayout> {
        let width = screen_width(display.portrait);
        let mut cards = Vec::with_capacity(display.workspaces.len());
        let mut y = y0;
        for (row, chunk) in display.workspaces.chunks(MAX_CARDS_PER_ROW).enumerate() {
            if row > 0 {
                y += ROW_GAP;
            }
            let mut x = x0;
            let mut row_h = 0.0_f32;
            for workspace in chunk {
                let card = self.layout_card(
                    workspace,
                    display.visible == Some(workspace.workspace),
                    display.portrait,
                    x,
                    y,
                    width,
                    hair,
                );
                row_h = row_h.max(card.total_h);
                x += width + CARD_GAP;
                cards.push(card);
            }
            y += row_h;
        }
        cards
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

    /// Every card, display by display.
    pub fn cards(&self) -> impl Iterator<Item = &CardLayout> {
        self.displays.iter().flat_map(|display| &display.cards)
    }

    /// What a drag at canvas point `(x, y)` aims at: a shelf or header Float pill floats
    /// the window there, a desk screen (or its header) tiles it there. A miss by a few
    /// points still counts, so a drop on a card's edge isn't lost.
    #[must_use]
    pub fn drop_at(&self, x: f32, y: f32) -> Option<DropTarget> {
        const SLACK: f32 = 5.0;
        let inside = |[rx, ry, rw, rh]: [f32; 4], slack: f32| {
            x >= rx - slack && x <= rx + rw + slack && y >= ry - slack && y <= ry + rh + slack
        };
        for card in self.cards() {
            let float = card.shelf.is_some_and(|shelf| inside(shelf, SLACK))
                || inside(card.float_drop, 2.0);
            if float {
                return Some(DropTarget::Float(card.workspace));
            }
        }
        self.cards()
            .find(|card| {
                let [sx, sy, sw, sh] = card.screen;
                inside([sx, card.y, sw, sy + sh - card.y], SLACK)
            })
            .map(|card| DropTarget::Desk(card.workspace))
    }

    #[allow(clippy::too_many_arguments)]
    fn layout_card(
        &mut self,
        ws: &UiSwitcherWorkspace,
        visible: bool,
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

        let shelf_y = screen_y + SCREEN_H + SHELF_GAP;
        let shelf = (!ws.floating.is_empty()).then_some([x, shelf_y, width, SHELF_H]);
        let floats = self.shelf_chips(&ws.floating, workspace, x, shelf_y, width);
        let drop_w = FLOAT_DROP_W.min(width - 26.0).max(FLOAT_DROP_H);
        let float_drop = [
            x + width - drop_w - 1.0,
            y + (HEADER_H - FLOAT_DROP_H) / 2.0,
            drop_w,
            FLOAT_DROP_H,
        ];
        let total_h = HEADER_H
            + HEADER_GAP
            + SCREEN_H
            + if shelf.is_some() {
                SHELF_GAP + SHELF_H
            } else {
                0.0
            };
        CardLayout {
            workspace,
            visible,
            fullscreen: ws.fullscreen,
            x,
            y,
            width,
            screen,
            shelf,
            float_drop,
            content,
            floats,
            total_h,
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
        const DECK_GAP: f32 = 5.0;
        const TOP_LEDGE: f32 = 3.0;
        let hero_x = card_x + SCREEN_INSET + TILE_GAP;
        let hero_y = screen_y + SCREEN_INSET + TOP_LEDGE + TILE_GAP;
        let hero_w = inner_w - 2.0 * TILE_GAP;
        let hero_h = (inner_h - TOP_LEDGE - 2.0 * TILE_GAP - DECK_GAP - STACK_CHIP_H).max(24.0);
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

    /// Chips sit left to right on the shelf, overlapping evenly once there are more than fit.
    fn shelf_chips(
        &mut self,
        floating: &[UiSwitcherFloat],
        workspace: WorkspaceId,
        x: f32,
        shelf_y: f32,
        width: f32,
    ) -> Vec<FloatChipBox> {
        let count = floating.len();
        let room = width - 2.0 * SHELF_PAD;
        let step = if count > 1 && count as f32 * (CHIP + CHIP_GAP) - CHIP_GAP > room {
            (room - CHIP) / (count - 1) as f32
        } else {
            CHIP + CHIP_GAP
        };
        floating
            .iter()
            .enumerate()
            .map(|(index, float)| {
                let rect = [
                    x + SHELF_PAD + index as f32 * step,
                    shelf_y + SHELF_PAD,
                    CHIP,
                    CHIP,
                ];
                self.ring(
                    workspace,
                    Some(SwitchWindowTarget::Window(float.window_id)),
                    ring_of(rect, CHIP_RADIUS),
                );
                FloatChipBox {
                    window_id: float.window_id,
                    bundle: float.bundle.clone(),
                    active: float.active,
                    rect,
                }
            })
            .collect()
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
            active: tile.active,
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

/// A display's cards, rows of at most [`MAX_CARDS_PER_ROW`], as one block.
fn block_size(display: &UiSwitcherDisplay) -> (f32, f32) {
    let width = screen_width(display.portrait);
    let mut block_w = 0.0_f32;
    let mut block_h = 0.0_f32;
    for (row, chunk) in display.workspaces.chunks(MAX_CARDS_PER_ROW).enumerate() {
        let row_w = chunk.len() as f32 * width + chunk.len().saturating_sub(1) as f32 * CARD_GAP;
        let shelf = chunk.iter().any(|ws| !ws.floating.is_empty());
        let row_h =
            HEADER_H + HEADER_GAP + SCREEN_H + if shelf { SHELF_GAP + SHELF_H } else { 0.0 };
        block_w = block_w.max(row_w);
        block_h += row_h + if row > 0 { ROW_GAP } else { 0.0 };
    }
    (block_w, block_h)
}
