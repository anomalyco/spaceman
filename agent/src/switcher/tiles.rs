//! The dock's miniature windows: plain frosted rounded rectangles with the app's icon centred,
//! no window chrome, Fullscreen stack decks, and the Floating section's tiles, each tagged with
//! its workspace. The selected window gets the focus ring and a brighter frost; the selected
//! app's other windows a soft outline. Each is keyed by its window, so a window moved to another
//! desk, or floated, flies there on the reflow spring.

use rune::{Color, Cursor, El, Shadow, el, row, text};
use spaceman::{SlotId, WorkspaceId, app::UiSwitcherSelection, window_mru::SwitchWindowTarget};

use super::{
    cards::{StageView, app_icon, app_name},
    drag::{DragSource, wire_drag},
    layout::{CardContent, CardLayout, FloatBox, FloatSection, TileBox},
    look,
    pill::StageLayout,
};

/// Tiny floating-window glyph (two overlapping rounded squares).
pub(super) fn float_glyph(hair: f32, color: Color) -> El {
    el().key("float-glyph")
        .size(10.0, 9.0)
        .child(
            el().key("float-glyph-back")
                .absolute(0.0, 0.0)
                .size(6.5, 6.0)
                .radius(1.5)
                .border(hair.max(1.0), color.alpha(color.a * 0.6)),
        )
        .child(
            el().key("float-glyph-front")
                .absolute(3.5, 3.0)
                .size(6.5, 6.0)
                .radius(1.5)
                .fill(color.alpha(color.a * 0.3))
                .border(hair.max(1.0), color),
        )
        .a11y_hidden()
}

/// How one miniature window reads against the selection.
#[derive(Clone, Copy, PartialEq)]
enum Lit {
    Selected,
    /// Another window of the selected app.
    Sibling,
    Plain,
}

/// The selected window's app, for outlining its siblings.
fn selected_bundle<'a>(view: &StageView<'a>) -> Option<&'a str> {
    let selected = view.selected?;
    view.state
        .apps
        .iter()
        .find(|app| app.windows.contains(&selected))?
        .bundle
        .as_deref()
}

fn lit(view: &StageView<'_>, selection: UiSwitcherSelection, bundle: Option<&str>) -> Lit {
    if view.selected == Some(selection) && !view.dragging() {
        Lit::Selected
    } else if bundle.is_some() && bundle == selected_bundle(view) {
        Lit::Sibling
    } else {
        Lit::Plain
    }
}

/// Every window drawn on `card`: its tiles or Fullscreen deck.
pub(super) fn windows(view: &StageView<'_>, card: &CardLayout, stage: &StageLayout) -> Vec<El> {
    let ws = card.workspace;
    match &card.content {
        CardContent::Empty => Vec::new(),
        CardContent::Split(tiles) => tiles
            .iter()
            .map(|tile| tile_el(view, ws, tile, stage, false))
            .collect(),
        CardContent::FullscreenSingle(tile) => vec![tile_el(view, ws, tile, stage, false)],
        CardContent::FullscreenDeck { hero_rect, chips } => {
            let mut out = vec![hero(view, ws, *hero_rect, chips)];
            out.extend(
                chips
                    .iter()
                    .map(|chip| tile_el(view, ws, chip, stage, true)),
            );
            out
        }
    }
}

/// Every float tile in the Floating section.
pub(super) fn floats(view: &StageView<'_>, section: &FloatSection, stage: &StageLayout) -> Vec<El> {
    section
        .tiles
        .iter()
        .map(|float| float_el(view, float, stage))
        .collect()
}

fn tile_key(ws: WorkspaceId, slot: u64, window: Option<u32>) -> String {
    window.map_or_else(
        || format!("tile-{ws}-{slot}"),
        |window| format!("win-{window}"),
    )
}

/// A window's frosted body: plain, brighter when selected, softly outlined as a sibling.
fn body(element: El, lit: Lit, pal: look::Palette, hair: f32, radius: f32) -> El {
    let element = element
        .radius(radius)
        .continuous_corners()
        .fill(pal.sheet(lit == Lit::Selected))
        .box_shadow(Shadow {
            y: hair.max(0.5),
            color: pal.sheet_light(),
            inset: true,
            ..Shadow::default()
        })
        .box_shadow(Shadow::core_animation(
            0.0,
            0.5,
            1.5,
            look::black(pal.pick(0.22, 0.08)),
        ));
    match lit {
        Lit::Sibling => element.border(1.0, pal.sibling()),
        Lit::Selected | Lit::Plain => element.border(hair, pal.sheet_rim()),
    }
}

/// The lift, dim and reflow spring every window shares, then its pointer wiring.
fn finish(
    view: &StageView<'_>,
    element: El,
    selection: UiSwitcherSelection,
    bundle: Option<String>,
    origin: (f32, f32),
    key: String,
) -> El {
    let lifted = view.drag.is_some_and(|drag| drag.lifts(selection));
    let mut element = element
        .opacity(if lifted {
            0.36
        } else if view.dims(selection.workspace) {
            0.38
        } else {
            1.0
        })
        .opacity_motion(look::HOVER);
    if !view.still && !view.fresh {
        element = element.motion(look::REFLOW);
    }
    wire_window(
        view,
        element,
        selection,
        bundle,
        view_origin(view, origin),
        key,
    )
}

/// A canvas point in stage space, the dock's lift included.
fn view_origin(view: &StageView<'_>, (x, y): (f32, f32)) -> (f32, f32) {
    (x, y - view.tray_lift())
}

fn tile_el(
    view: &StageView<'_>,
    ws: WorkspaceId,
    tile: &TileBox,
    stage: &StageLayout,
    chip: bool,
) -> El {
    let [x, y, w, h] = tile.rect;
    let selection = UiSwitcherSelection {
        workspace: ws,
        target: Some(SwitchWindowTarget::Slot(SlotId(tile.slot))),
    };
    let bundle = tile.bundle.as_deref();
    let lit = lit(view, selection, bundle);
    let radius = if chip {
        look::STACK_CHIP_RADIUS
    } else {
        look::TILE_RADIUS
    };
    let key = tile_key(ws, tile.slot, tile.window);
    let mut tile_el = body(
        el().key(key.clone()).absolute(x, y).size(w, h),
        lit,
        view.pal,
        view.hair,
        radius,
    );
    if let Some(bundle) = bundle {
        let icon = if chip {
            (w.min(h) * 0.68).clamp(11.0, 15.0)
        } else {
            (w * 0.42).min(h * 0.56).clamp(12.0, 28.0).round()
        };
        tile_el = tile_el.child(
            row()
                .key(format!("{key}-icon"))
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .center()
                .child(app_icon(view.icons, bundle, icon)),
        );
    }
    let (cx, cy) = stage.canvas_origin;
    finish(
        view,
        tile_el,
        selection,
        tile.bundle.clone(),
        (cx + x, cy + y),
        key,
    )
}

/// A Fullscreen deck's hero sheet, previewing the selected stacked window, else the front one.
fn hero(
    view: &StageView<'_>,
    ws: WorkspaceId,
    [hx, hy, hw, hh]: [f32; 4],
    chips: &[TileBox],
) -> El {
    let slot_of = |chip: &TileBox| UiSwitcherSelection {
        workspace: ws,
        target: Some(SwitchWindowTarget::Slot(SlotId(chip.slot))),
    };
    let hero_chip = chips
        .iter()
        .find(|chip| view.selected == Some(slot_of(chip)))
        .or_else(|| chips.first());
    let bundle = hero_chip.and_then(|chip| chip.bundle.as_deref());
    let lit = hero_chip.map_or(Lit::Plain, |chip| lit(view, slot_of(chip), bundle));
    let lit = if lit == Lit::Selected {
        Lit::Plain
    } else {
        lit
    };
    let mut hero = body(
        el().key(format!("fs-hero-{ws}"))
            .absolute(hx, hy)
            .size(hw, hh),
        lit,
        view.pal,
        view.hair,
        look::TILE_RADIUS,
    )
    .opacity(if view.dims(ws) { 0.38 } else { 1.0 })
    .a11y_hidden();
    if let Some(bundle) = bundle {
        hero = hero.child(
            row()
                .key(format!("fs-hero-icon-{ws}"))
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .center()
                .child(app_icon(view.icons, bundle, (hh * 0.56).clamp(16.0, 28.0))),
        );
    }
    hero
}

/// A floating window: a frosted square with its icon and, at its corner, its workspace.
fn float_el(view: &StageView<'_>, float: &FloatBox, stage: &StageLayout) -> El {
    let [x, y, w, h] = float.rect;
    let ws = float.workspace;
    let selection = UiSwitcherSelection {
        workspace: ws,
        target: Some(SwitchWindowTarget::Window(float.window_id)),
    };
    let bundle = float.bundle.as_deref();
    let lit = lit(view, selection, bundle);
    let key = format!("win-{}", float.window_id);
    let mut tile = body(
        el().key(key.clone()).absolute(x, y).size(w, h),
        lit,
        view.pal,
        view.hair,
        look::FLOAT_RADIUS,
    );
    if let Some(bundle) = bundle {
        tile = tile.child(
            row()
                .key(format!("{key}-icon"))
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .center()
                .child(app_icon(view.icons, bundle, look::FLOAT_ICON)),
        );
    }
    let (fill, ink) = view.pal.tag();
    let side = look::FLOAT_TAG;
    tile = tile.child(
        row()
            .key(format!("{key}-tag"))
            .absolute(w - side - 1.5, h - side - 1.5)
            .size(side, side)
            .radius(side / 2.0)
            .fill(fill)
            .border(view.hair, view.pal.sheet_rim())
            .center()
            .a11y_hidden()
            .child(
                text(ws.to_string())
                    .key(format!("{key}-tag-num"))
                    .font(look::tag_style())
                    .color(ink),
            ),
    );
    let (cx, cy) = stage.canvas_origin;
    finish(
        view,
        tile,
        selection,
        float.bundle.clone(),
        (cx + x, cy + y),
        key,
    )
}

/// A window target: hover selects it, a click commits, a drag moves it.
fn wire_window(
    view: &StageView<'_>,
    element: El,
    selection: UiSwitcherSelection,
    bundle: Option<String>,
    origin: (f32, f32),
    key: String,
) -> El {
    let name = app_name(view, bundle.as_deref());
    let element = element
        .role("button")
        .label(format!("{name} on workspace {}", selection.workspace))
        .help("Click to switch, or drag to another workspace or past the line to float it");
    if !view.live {
        return element;
    }
    let source = DragSource::of(view.state, selection, bundle);
    let element = element.cursor(Cursor::Grab).on_hover_change(
        move |overlay: &mut super::SwitcherOverlay, inside, _| {
            overlay.on_hover(selection, inside);
        },
    );
    wire_drag(element, source, origin, key)
}
