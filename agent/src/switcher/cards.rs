//! The Desk Switcher's stage: the `⌘Tab` app pill on top and, [`look::PILL_GAP`] below, the
//! desk tray of miniature workspace cards (`hud::grow::scale_tile_in`), each with its Float
//! Shelf, under one critically damped springing focus ring. The tray's contents rest at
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
    layout::{CardLayout, DisplayLayout, DropTarget, RingTarget},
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
    pub tints: &'a HashMap<String, [f32; 3]>,
    pub hair: f32,
    /// Dark or Light appearance.
    pub pal: look::Palette,
    pub live: bool,
    /// The pointer is over the tray.
    pub tray_hovered: bool,
    pub drag: Option<&'a DragState>,
}

impl StageView<'_> {
    /// A drag past its slop is under way.
    fn dragging(&self) -> bool {
        self.drag.is_some_and(|drag| drag.moved)
    }

    /// Where the drag would land, while dragging.
    fn drop_target(&self) -> Option<DropTarget> {
        self.drag.filter(|drag| drag.moved)?.target
    }

    fn tray_awake(&self) -> bool {
        self.state.in_desks || self.tray_hovered || self.dragging()
    }

    /// How far the tray has lifted: what a point on its canvas needs to land where it shows.
    #[must_use]
    pub fn tray_lift(&self) -> f32 {
        if self.tray_awake() {
            look::TRAY_LIFT
        } else {
            0.0
        }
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
    let layout = StageLayout::build(view.state, view.hair);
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
        .absolute(stage.canvas_origin.0 - stage.tray[0], look::TRAY_PAD_TOP)
        .size(layout.width, layout.height);
    let current = current_workspace(view);
    for display in &layout.displays {
        if let Some(label) = display.label {
            canvas = canvas.child(display_label(view, display, label));
        }
        for card in &display.cards {
            let dim = view.state.current_only && current != Some(card.workspace);
            canvas = canvas.children(desk_card(view, card, current, dim));
        }
    }
    // Tiles and chips are the canvas's own children, keyed by window, so one that moves to
    // another desk flies there.
    for display in &layout.displays {
        for card in &display.cards {
            let dim = view.state.current_only && current != Some(card.workspace);
            canvas = canvas.children(tiles::windows(view, card, stage, dim));
        }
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

fn display_label(view: &StageView<'_>, display: &DisplayLayout, (x, y): (f32, f32)) -> El {
    let here = view
        .state
        .snapshot
        .active
        .as_ref()
        .is_some_and(|active| display.visible == Some(active.workspace));
    let shape = if display.portrait {
        "Portrait"
    } else {
        "Landscape"
    };
    row()
        .key(format!("display-label-{}", display.number))
        .absolute(x, y)
        .h(look::DISPLAY_LABEL_H)
        .gap(6.0)
        .center_y()
        .child(display_glyph(view, display.portrait, here))
        .child(
            text(format!("Display {}", display.number))
                .key(format!("display-name-{}", display.number))
                .font(look::display_label_style())
                .color(if here {
                    view.pal.quiet()
                } else {
                    view.pal.faint()
                }),
        )
        .label(format!("Display {}, {shape}", display.number))
}

/// A tiny monitor outline, on its side for a portrait display.
fn display_glyph(view: &StageView<'_>, portrait: bool, bright: bool) -> El {
    let (w, h) = if portrait { (7.0, 10.0) } else { (11.0, 7.5) };
    el().size(w, h)
        .radius(1.5)
        .border(
            view.hair.max(1.0),
            view.pal.ink(if bright { 0.62 } else { 0.38 }),
        )
        .a11y_hidden()
}

/// A desk's chrome: its header, recessed screen, Float Shelf and (while dragging) Float pill.
/// Its windows are drawn by [`tiles::windows`].
fn desk_card(
    view: &StageView<'_>,
    card: &CardLayout,
    current: Option<WorkspaceId>,
    dim: bool,
) -> Vec<El> {
    let ws = card.workspace;
    let selected_here = view.selected.is_some_and(|sel| sel.workspace == ws);
    let target = view.drop_target();
    let opacity = if dim { 0.38 } else { 1.0 };
    let mut parts = vec![header(view, card, selected_here, current).opacity(opacity)];

    let [sx, sy, sw, sh] = card.screen;
    let hot = target == Some(DropTarget::Desk(ws));
    let mut screen = look::recessed(
        el().key(format!("screen-{ws}"))
            .absolute(sx, sy)
            .size(sw, sh),
        look::SCREEN_RADIUS,
        view.hair,
        view.pal,
        selected_here || card.visible,
    )
    .opacity(opacity)
    .opacity_motion(look::HOVER);
    if hot {
        screen = screen
            .fill(view.pal.ink(0.07))
            .border(1.5, view.pal.ink(0.62))
            .outline(3.0, 1.0, view.pal.ink(0.10));
    }
    if matches!(card.content, super::layout::CardContent::Empty) {
        let selection = UiSwitcherSelection {
            workspace: ws,
            target: None,
        };
        screen = wire_press(
            screen,
            view.live,
            selection,
            format!("Switch to empty workspace {ws}"),
        )
        .child(
            el().key(format!("empty-dot-{ws}"))
                .absolute((sw - 5.0) / 2.0 - view.hair, (sh - 5.0) / 2.0 - view.hair)
                .size(5.0, 5.0)
                .radius(2.5)
                .fill(view.pal.ink(if selected_here { 0.55 } else { 0.22 })),
        );
    }
    parts.push(screen);

    if let Some([fx, fy, fw, fh]) = card.shelf {
        let hot = target == Some(DropTarget::Float(ws));
        let mut shelf = look::recessed(
            el().key(format!("shelf-{ws}"))
                .absolute(fx, fy)
                .size(fw, fh),
            look::SHELF_RADIUS,
            view.hair,
            view.pal,
            false,
        )
        .opacity(opacity)
        .a11y_hidden();
        if hot {
            shelf = shelf
                .fill(view.pal.ink(0.08))
                .border(1.5, view.pal.ink(0.62));
        }
        parts.push(shelf);
    }
    if view.dragging() {
        parts.push(float_drop(
            view,
            card,
            target == Some(DropTarget::Float(ws)),
        ));
    }
    parts
}

fn header(
    view: &StageView<'_>,
    card: &CardLayout,
    selected_here: bool,
    current: Option<WorkspaceId>,
) -> El {
    let ws = card.workspace;
    let pal = view.pal;
    // In Dark, every number sits on a dark etched chip, so it stays legible where the glass
    // greys over a bright page.
    let (fill, ink) = if selected_here {
        (pal.solid(), pal.on_solid())
    } else if card.visible {
        (pal.pick(look::black(0.36), pal.ink(0.10)), pal.text())
    } else {
        (pal.pick(look::black(0.24), pal.ink(0.0)), pal.quiet())
    };
    let rim = if card.visible && !selected_here {
        pal.pick(look::white(0.16), pal.ink(0.08))
    } else {
        look::white(0.0)
    };
    let badge = row()
        .key(format!("ws-badge-{ws}"))
        .h(18.0)
        .min_w(20.0)
        .px(6.0)
        .radius(9.0)
        .fill(fill)
        .border(view.hair, rim)
        .center()
        .child(
            text(ws.to_string())
                .key(format!("ws-num-{ws}"))
                .font(look::ws_badge_style(selected_here))
                .color(ink),
        );
    let mut cues = row().key(format!("ws-cues-{ws}")).gap(5.0).center_y();
    let filtered_here = view.state.current_only && current == Some(ws);
    if filtered_here && card.width >= 120.0 && !view.dragging() {
        cues = cues.child(
            text("Only this desk")
                .key(format!("ws-only-{ws}"))
                .font(look::whisper_style())
                .color(pal.quiet()),
        );
    }
    if card.fullscreen && !view.dragging() {
        cues = cues.child(tiles::fullscreen_glyph(view, selected_here));
    }
    row()
        .key(format!("ws-head-{ws}"))
        .absolute(card.x, card.y)
        .size(card.width, look::HEADER_H)
        .px(1.0)
        .center_y()
        .child(badge)
        .child(el().key(format!("ws-sp-{ws}")).grow(1.0))
        .child(cues)
}

/// The header's Float drop pill, only while dragging: floats the window on this desk.
fn float_drop(view: &StageView<'_>, card: &CardLayout, hot: bool) -> El {
    let [x, y, w, h] = card.float_drop;
    let pal = view.pal;
    let ink = if hot { pal.on_solid() } else { pal.quiet() };
    let mut pill = row()
        .key(format!("float-drop-{}", card.workspace))
        .absolute(x, y)
        .size(w, h)
        .radius(h / 2.0)
        .fill(if hot { pal.solid() } else { pal.well() })
        .border(
            view.hair,
            if hot {
                look::white(0.0)
            } else {
                pal.well_rim(true)
            },
        )
        .center()
        .gap(4.0)
        .transition(Transition::opacity().springs(SETTLE))
        .child(tiles::float_glyph(view.hair, ink));
    if w >= 44.0 {
        pill = pill.child(
            text("Float")
                .key(format!("float-drop-text-{}", card.workspace))
                .font(look::whisper_style())
                .color(ink),
        );
    }
    pill.label(format!("Float on workspace {}", card.workspace))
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
            blur: view.pal.pick(12.0, 6.0),
            color: view.pal.pick(look::white(0.22), look::black(0.10)),
            ..Shadow::default()
        })
        .box_shadow(Shadow {
            spread: 1.0,
            color: view.pal.pick(look::black(0.30), look::white(0.75)),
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
