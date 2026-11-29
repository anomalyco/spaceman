//! The Desk Switcher's stage: the `⌘Tab` app pill on top and, [`look::PILL_GAP`] below, the
//! desk dock: one straight row of miniature workspace desks (`hud::grow::scale_tile_in`), each
//! under its numeral, then, past a Dock-style hairline, the Floating section of every floating
//! window, all under one critically damped springing focus ring. The dock's contents rest at
//! [`look::TRAY_REST_OPACITY`] while Tab flicks through apps and wake (full strength, a
//! [`look::TRAY_LIFT`] lift) under the pointer, from the arrow keys or while dragging; both pills
//! are Liquid Glass ([`look::glass`]). No footer, never a window title.
//! Shared between the live overlay and Playground scenes.

use std::collections::HashMap;

use rune::{Cursor, El, Shadow, Transition, el, row, text, tok::motion::pair::SETTLE};
use spaceman::{
    WorkspaceId,
    app::{UiSwitcherSelection, UiSwitcherState},
};

use super::{
    SwitcherOverlay,
    drag::{DragState, ghost},
    layout::{CardContent, CardLayout, DropTarget, FloatSection, RingTarget},
    look,
    pill::{StageLayout, render_pill},
    tiles,
};
use crate::{apps, hud::Icons};

/// Inputs to one build of the Desk Switcher stage.
#[derive(Clone, Copy)]
pub struct StageView<'a> {
    pub state: &'a UiSwitcherState,
    /// Effective selection (local pointer hover overrides while hovered, else session selection).
    pub selected: Option<UiSwitcherSelection>,
    /// True while visible; false during exit transition.
    pub shown: bool,
    /// True on the first frame after opening so the focus ring lands immediately where it starts.
    pub fresh: bool,
    /// Reduce Motion: fade in place, cross-fade focus ring without travel.
    pub still: bool,
    pub icons: &'a Icons,
    pub names: &'a HashMap<String, String>,
    pub hair: f32,
    /// Dark or Light appearance.
    pub pal: look::Palette,
    pub live: bool,
    /// The pointer is over the dock.
    pub tray_hovered: bool,
    pub drag: Option<&'a DragState>,
    /// How tall a box the stage is centred in: it drops so the pill sits at that box's
    /// vertical centre, as far as the dock still fits.
    pub room: f32,
}

impl StageView<'_> {
    /// A drag past its slop is under way.
    pub(super) fn dragging(&self) -> bool {
        self.drag.is_some_and(|drag| drag.moved)
    }

    /// Where the drag would land, while dragging.
    fn drop_target(&self) -> Option<DropTarget> {
        self.drag.filter(|drag| drag.moved)?.target
    }

    fn tray_awake(&self) -> bool {
        self.state.in_desks || self.tray_hovered || self.dragging()
    }

    /// How far the dock has lifted: what a point on its canvas needs to land where it shows.
    #[must_use]
    pub fn tray_lift(&self) -> f32 {
        if self.tray_awake() {
            look::TRAY_LIFT
        } else {
            0.0
        }
    }

    /// The `D` filter is on and `workspace` isn't the current one.
    pub(super) fn dims(&self, workspace: WorkspaceId) -> bool {
        self.state.current_only && current_workspace(self) != Some(workspace)
    }
}

/// Complete Desk Switcher stage wrapped in its entrance/exit motion.
pub fn render_stage(view: &StageView<'_>) -> El {
    let (spring, opacity) = if view.shown {
        (look::ENTER, 1.0)
    } else {
        (look::EXIT, 0.0)
    };
    let rest = view.shown || view.still;
    let layout = StageLayout::build(view.state, view.hair, view.dragging());
    let mut stage = el()
        .key("switcher-stage")
        .size(layout.width, layout.height)
        .child(render_pill(view, &layout))
        .child(render_tray(view, &layout));
    if let Some(drag) = view.drag.filter(|drag| drag.moved) {
        stage = stage.child(ghost(view, drag, layout.width));
    }
    if view.fresh {
        stage = stage.instant_changes();
    }
    row()
        .key("switcher-slot")
        .center()
        .pt(layout.centring_lift(view.room))
        .opacity(opacity)
        .opacity_motion(spring)
        .scale(if rest { 1.0 } else { look::REST_SCALE })
        .scale_motion(spring)
        .offset(0.0, if rest { 0.0 } else { look::ENTER_DROP })
        .offset_motion(spring)
        .child(stage)
}

fn render_tray(view: &StageView<'_>, stage: &StageLayout) -> El {
    let [x, y, w, h] = stage.tray;
    let awake = view.tray_awake();
    let mut tray = look::glass(
        el().key("switcher-tray").absolute(x, y).size(w, h),
        look::TRAY_RADIUS,
        view.hair,
        view.pal,
        view.live,
    )
    .offset(0.0, -view.tray_lift())
    .offset_motion(look::WAKE);
    if !view.still && !view.fresh {
        // The drag's drop pocket opens the dock rightward.
        tray = tray.motion(look::WAKE);
    }
    if view.live {
        tray = tray
            .hit()
            .on_background_press(|_: &mut SwitcherOverlay| {})
            .on_hover_change(|overlay: &mut SwitcherOverlay, inside, _| {
                overlay.on_tray_hover(inside);
            });
    }
    tray.child(
        canvas(view, stage)
            .opacity(if awake { 1.0 } else { look::TRAY_REST_OPACITY })
            .opacity_motion(look::WAKE),
    )
}

fn canvas(view: &StageView<'_>, stage: &StageLayout) -> El {
    let layout = &stage.canvas;
    let mut canvas = el()
        .key("switcher-canvas")
        .absolute(stage.canvas_origin.0 - stage.tray[0], look::TRAY_PAD)
        .size(layout.width, layout.height);
    for card in &layout.cards {
        canvas = canvas.children(desk_card(view, card));
    }
    if let Some(floats) = &layout.floats {
        canvas = canvas.children(float_section(view, floats));
    }
    // Tiles are the canvas's own children, keyed by window, so one that moves to another desk,
    // or floats, flies there.
    for card in &layout.cards {
        canvas = canvas.children(tiles::windows(view, card, stage));
    }
    if let Some(floats) = &layout.floats {
        canvas = canvas.children(tiles::floats(view, floats, stage));
    }
    if let Some(selection) = view.selected
        && let Some(ring) = layout
            .focus_ring_for(selection)
            .or_else(|| layout.screen_ring_for(selection.workspace))
    {
        canvas = canvas.child(focus_ring(view, ring, selection));
    }
    canvas
}

/// A desk's chrome: its numeral and its screen. Its windows are drawn by [`tiles::windows`].
fn desk_card(view: &StageView<'_>, card: &CardLayout) -> Vec<El> {
    let ws = card.workspace;
    let pal = view.pal;
    let selected_here = view.selected.is_some_and(|sel| sel.workspace == ws);
    let opacity = if view.dims(ws) { 0.38 } else { 1.0 };
    let ink = if selected_here {
        pal.text()
    } else {
        pal.quiet()
    };
    let numeral = row()
        .key(format!("ws-head-{ws}"))
        .absolute(card.x, card.y)
        .size(card.width, look::HEADER_H)
        .center()
        .opacity(opacity)
        .child(
            text(ws.to_string())
                .key(format!("ws-num-{ws}"))
                .font(look::ws_numeral_style(selected_here))
                .color(ink),
        );

    let [sx, sy, sw, sh] = card.screen;
    let empty = matches!(card.content, CardContent::Empty);
    let mut screen = el()
        .key(format!("screen-{ws}"))
        .absolute(sx, sy)
        .size(sw, sh)
        .radius(look::SCREEN_RADIUS)
        .continuous_corners()
        .fill(if empty { look::white(0.0) } else { pal.well() })
        .border(view.hair, pal.well_rim(selected_here))
        .opacity(opacity)
        .opacity_motion(look::HOVER);
    if view.drop_target() == Some(DropTarget::Desk(ws)) {
        let (fill, stroke) = pal.hot();
        screen = screen.fill(fill).border(1.5, stroke);
    }
    if empty {
        let selection = UiSwitcherSelection {
            workspace: ws,
            target: None,
        };
        screen = wire_press(
            screen,
            view.live,
            selection,
            format!("Switch to empty workspace {ws}"),
        );
    }
    vec![numeral, screen]
}

/// The Floating section's chrome: the hairline, a float glyph where a desk has its numeral,
/// and its well, which reads `Float` as an empty drop pocket while dragging.
fn float_section(view: &StageView<'_>, floats: &FloatSection) -> Vec<El> {
    let pal = view.pal;
    let [lx, ly, lw, lh] = floats.divider;
    let divider = el()
        .key("float-divider")
        .absolute(lx, ly)
        .size(lw, lh)
        .fill(pal.divider())
        .a11y_hidden();
    let [hx, hy, hw, hh] = floats.header;
    let header = row()
        .key("float-head")
        .absolute(hx, hy)
        .size(hw, hh)
        .center()
        .child(tiles::float_glyph(view.hair, pal.faint()));
    let [wx, wy, ww, wh] = floats.well;
    let hot = view.drop_target() == Some(DropTarget::Float);
    let pocket = floats.is_pocket();
    let mut well = el()
        .key("float-well")
        .absolute(wx, wy)
        .size(ww, wh)
        .radius(look::SCREEN_RADIUS)
        .continuous_corners()
        .fill(pal.well())
        .border(view.hair.max(1.0), pal.well_rim(pocket))
        .label("Floating windows");
    if hot {
        let (fill, stroke) = pal.hot();
        well = well.fill(fill).border(1.5, stroke);
    }
    if pocket {
        let ink = if hot { pal.text() } else { pal.quiet() };
        well = well.child(
            row()
                .key("float-pocket")
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .center()
                .child(
                    text("Float")
                        .key("float-pocket-text")
                        .font(look::whisper_style())
                        .color(ink),
                ),
        );
    }
    let mut parts = vec![divider, header, well];
    if pocket {
        parts = parts
            .into_iter()
            .map(|part| part.transition(Transition::opacity().springs(SETTLE)))
            .collect();
    }
    parts
}

/// The single springing selection focus ring, above the tiles, never taking the pointer.
fn focus_ring(view: &StageView<'_>, ring: RingTarget, selection: UiSwitcherSelection) -> El {
    let key = if view.still {
        format!(
            "switcher-ring-{}-{:?}",
            selection.workspace, selection.target
        )
    } else {
        "switcher-focus-ring".to_owned()
    };
    let outset = look::RING_OUTSET;
    let mut ring_el = el()
        .key(key)
        .absolute(ring.x - outset, ring.y - outset)
        .size(ring.w + 2.0 * outset, ring.h + 2.0 * outset)
        .radius(ring.radius + outset)
        .continuous_corners()
        .border(look::RING_STROKE, view.pal.ring())
        .box_shadow(Shadow {
            spread: 1.0,
            color: view.pal.ring_halo(),
            ..Shadow::default()
        })
        .opacity(if view.dragging() { 0.0 } else { 1.0 })
        .opacity_motion(look::HOVER)
        .transition(Transition::opacity().springs(SETTLE))
        .a11y_hidden();
    if !view.still && !view.fresh {
        ring_el = ring_el
            .motion(look::RING)
            .lead(look::RING_LEAD, look::RING_TRAIL);
    }
    ring_el
}

/// The workspace the user is on.
pub(super) fn current_workspace(view: &StageView<'_>) -> Option<WorkspaceId> {
    view.state
        .snapshot
        .active
        .as_ref()
        .map(|w| w.workspace)
        .or_else(|| view.state.snapshot.displays.first().and_then(|d| d.visible))
}

/// A target that only hovers and presses: an empty desk.
pub(super) fn wire_press(
    element: El,
    live: bool,
    selection: UiSwitcherSelection,
    label: String,
) -> El {
    let element = element.role("button").label(label);
    if !live {
        return element;
    }
    element
        .cursor(Cursor::Pointer)
        .on_hover_change(move |overlay: &mut SwitcherOverlay, inside, _| {
            overlay.on_hover(selection, inside);
        })
        .on_press_tx(move |overlay: &mut SwitcherOverlay, _| {
            overlay.on_click(selection);
        })
}

/// The app's display name (never a window title).
pub(super) fn app_name(view: &StageView<'_>, bundle: Option<&str>) -> String {
    bundle.map_or_else(
        || "Window".to_owned(),
        |bundle| {
            view.names
                .get(bundle)
                .cloned()
                .unwrap_or_else(|| apps::fallback_name(bundle))
        },
    )
}

pub(super) fn app_icon(icons: &Icons, bundle: &str, size: f32) -> El {
    let base = el().key(format!("icon-{bundle}")).size(size, size);
    match icons.get(bundle) {
        Some(pixels) => base.pixels(pixels),
        None => {
            let initial = apps::fallback_name(bundle)
                .chars()
                .next()
                .map(String::from)
                .unwrap_or_default();
            base.radius(size * 0.24)
                .continuous_corners()
                .fill(rune::oklch(0.62, 0.02, 255.0))
                .center()
                .child(
                    text(initial)
                        .font(rune::TextStyle::new((size * 0.58).max(7.0), 600.0))
                        .color(look::white(0.95)),
                )
        }
    }
}
