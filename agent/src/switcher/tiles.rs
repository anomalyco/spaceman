//! The tray's miniature windows: frosted translucent window sheets (a top-edge highlight, a title
//! strip with traffic lights when there's room, a soft drop shadow), Fullscreen stack decks,
//! and Float Shelf chips. The selected window lights up in its app's tint and the app's other
//! windows glow softly, so every place the app lives reads at a glance. Each is keyed by its
//! window, so a window moved to another desk flies there on the reflow spring.

use rune::{Color, Cursor, El, Shadow, el, oklch, row};
use spaceman::{SlotId, WorkspaceId, app::UiSwitcherSelection, window_mru::SwitchWindowTarget};

use super::{
    cards::{StageView, app_icon, app_name},
    drag::{DragSource, wire_drag},
    layout::{CardContent, CardLayout, FloatChipBox, TileBox},
    look,
    pill::StageLayout,
};

/// Minimal geometric icon representing Fullscreen Layout (stacked outer + inner frame).
pub(super) fn fullscreen_glyph(view: &StageView<'_>, bright: bool) -> El {
    let hair = view.hair;
    let color = view.pal.ink(if bright { 0.72 } else { 0.42 });
    el().key("fs-glyph")
        .size(11.0, 8.0)
        .radius(2.0)
        .border(hair.max(1.0), color)
        .child(
            el().key("fs-glyph-inner")
                .absolute(2.0, 2.0)
                .size(7.0, 4.0)
                .radius(1.0)
                .fill(color.alpha(if bright { 0.45 } else { 0.25 })),
        )
}

/// Tiny floating-window indicator (two overlapping rounded squares).
pub(super) fn float_glyph(hair: f32, color: Color) -> El {
    el().key("float-glyph")
        .size(10.0, 9.0)
        .child(
            el().key("float-glyph-back")
                .absolute(0.0, 0.0)
                .size(6.5, 6.0)
                .radius(1.5)
                .border(hair.max(1.0), color.alpha(0.6)),
        )
        .child(
            el().key("float-glyph-front")
                .absolute(3.5, 3.0)
                .size(6.5, 6.0)
                .radius(1.5)
                .fill(color.alpha(0.3))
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

/// The selected window's app, for lighting its siblings.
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
    if view.selected == Some(selection) && !view.drag.is_some_and(|drag| drag.moved) {
        Lit::Selected
    } else if bundle.is_some() && bundle == selected_bundle(view) {
        Lit::Sibling
    } else {
        Lit::Plain
    }
}

/// Every window drawn on `card`: its tiles or Fullscreen deck, and its shelf's chips.
pub(super) fn windows(
    view: &StageView<'_>,
    card: &CardLayout,
    stage: &StageLayout,
    dim: bool,
) -> Vec<El> {
    let ws = card.workspace;
    let mut out = Vec::new();
    match &card.content {
        CardContent::Empty => {}
        CardContent::Split(tiles) => {
            out.extend(
                tiles
                    .iter()
                    .map(|tile| tile_el(view, ws, tile, stage, dim, false)),
            );
        }
        CardContent::FullscreenSingle(tile) => out.push(tile_el(view, ws, tile, stage, dim, false)),
        CardContent::FullscreenDeck { hero_rect, chips } => {
            out.extend(deck(view, ws, *hero_rect, chips, dim));
            out.extend(
                chips
                    .iter()
                    .map(|chip| tile_el(view, ws, chip, stage, dim, true)),
            );
        }
    }
    out.extend(
        card.floats
            .iter()
            .map(|float| chip_el(view, ws, float, stage, dim)),
    );
    out
}

fn tile_key(ws: WorkspaceId, slot: u64, window: Option<u32>) -> String {
    window.map_or_else(
        || format!("tile-{ws}-{slot}"),
        |window| format!("win-{window}"),
    )
}

/// The paint for a window's body: neutral, its app's tint lit, or a sibling's soft glow.
fn body(element: El, lit: Lit, tint: Color, pal: look::Palette, hair: f32, radius: f32) -> El {
    let (top, bottom) = pal.sheet();
    let element = element
        .radius(radius)
        .continuous_corners()
        .fill(bottom)
        .box_shadow(Shadow {
            y: hair.max(0.5),
            color: pal.sheet_light(),
            inset: true,
            ..Shadow::default()
        })
        .box_shadow(pal.sheet_drop());
    match lit {
        Lit::Selected => {
            let (wash_top, wash_bottom, rim) = pal.lit(tint);
            element
                .gradient(wash_top, wash_bottom)
                .border(hair.max(1.0), rim)
                .box_shadow(Shadow {
                    y: 3.0,
                    blur: 16.0,
                    spread: -2.0,
                    color: tint.alpha(pal.pick(0.50, 0.38)),
                    ..Shadow::default()
                })
        }
        Lit::Sibling => {
            let (wash_top, wash_bottom, rim) = pal.sibling(tint);
            element
                .gradient(wash_top, wash_bottom)
                .border(1.25, rim)
                .box_shadow(Shadow {
                    blur: 12.0,
                    spread: -3.0,
                    color: tint.alpha(pal.pick(0.40, 0.30)),
                    ..Shadow::default()
                })
        }
        Lit::Plain => element.gradient(top, bottom).border(hair, pal.sheet_rim()),
    }
}

fn tile_el(
    view: &StageView<'_>,
    ws: WorkspaceId,
    tile: &TileBox,
    stage: &StageLayout,
    dim: bool,
    chip: bool,
) -> El {
    let [x, y, w, h] = tile.rect;
    let selection = UiSwitcherSelection {
        workspace: ws,
        target: Some(SwitchWindowTarget::Slot(SlotId(tile.slot))),
    };
    let bundle = tile.bundle.as_deref();
    let lit = lit(view, selection, bundle);
    let tint = look::tint(view.tints, bundle);
    let radius = if chip {
        look::STACK_CHIP_RADIUS
    } else {
        look::TILE_RADIUS
    };
    let key = tile_key(ws, tile.slot, tile.window);
    let mut tile_el = body(
        el().key(key.clone()).absolute(x, y).size(w, h),
        lit,
        tint,
        view.pal,
        view.hair,
        radius,
    );
    let bar = !chip && h >= look::TILE_BAR_MIN_H && w >= 30.0;
    if bar {
        tile_el = tile_el.child(title_strip(view.pal, &key, w, lit == Lit::Selected));
    }
    if let Some(bundle) = bundle {
        let room = if bar { h - look::TILE_BAR_H } else { h };
        let icon = if chip {
            (w.min(h) * 0.68).clamp(11.0, 15.0)
        } else {
            (w * 0.42).min(room * 0.56).clamp(12.0, 30.0).round()
        };
        tile_el = tile_el.child(
            row()
                .key(format!("{key}-icon"))
                .absolute(0.0, if bar { look::TILE_BAR_H } else { 0.0 })
                .size(w, room)
                .center()
                .opacity(if lit == Lit::Plain && !tile.active {
                    0.9
                } else {
                    1.0
                })
                .scale(if lit == Lit::Selected { 1.06 } else { 1.0 })
                .scale_motion(look::HOVER)
                .child(app_icon(view.icons, bundle, icon)),
        );
    }
    if tile.active && !chip && h >= 24.0 {
        tile_el = tile_el.child(
            el().key(format!("{key}-active"))
                .absolute((w - 4.0) / 2.0, h - 7.0)
                .size(4.0, 4.0)
                .radius(2.0)
                .fill(view.pal.ink(0.70)),
        );
    }
    let lifted = view.drag.is_some_and(|drag| drag.lifts(selection));
    tile_el = tile_el
        .opacity(if lifted {
            0.36
        } else if dim {
            0.38
        } else {
            1.0
        })
        .opacity_motion(look::HOVER);
    if !view.still && !view.fresh {
        tile_el = tile_el.motion(look::REFLOW);
    }
    let (cx, cy) = (
        stage.canvas_origin.0,
        stage.canvas_origin.1 - view.tray_lift(),
    );
    wire_window(
        view,
        tile_el,
        selection,
        tile.bundle.clone(),
        (cx + x, cy + y),
        key,
    )
}

/// A miniature title bar: a lit strip with three traffic lights, coloured when selected.
fn title_strip(pal: look::Palette, key: &str, w: f32, selected: bool) -> El {
    let lights = [
        oklch(0.68, 0.19, 25.0),
        oklch(0.83, 0.16, 85.0),
        oklch(0.74, 0.18, 145.0),
    ];
    el().key(format!("{key}-bar"))
        .absolute(0.0, 0.0)
        .size(w, look::TILE_BAR_H)
        .fill(pal.pick(look::white(0.05), look::white(0.50)))
        .box_shadow(Shadow {
            y: 0.5,
            color: look::black(pal.pick(0.24, 0.07)),
            ..Shadow::default()
        })
        .children(lights.into_iter().enumerate().map(|(index, color)| {
            el().key(format!("{key}-light-{index}"))
                .absolute(4.0 + index as f32 * 4.5, 2.25)
                .size(2.5, 2.5)
                .radius(1.25)
                .fill(if selected { color } else { pal.ink(0.22) })
        }))
        .a11y_hidden()
}

/// A Fullscreen deck's hero card (previewing the selected stacked window, else the front one)
/// and the ledge of pages behind it.
fn deck(
    view: &StageView<'_>,
    ws: WorkspaceId,
    [hx, hy, hw, hh]: [f32; 4],
    chips: &[TileBox],
    dim: bool,
) -> Vec<El> {
    let slot_of = |chip: &TileBox| UiSwitcherSelection {
        workspace: ws,
        target: Some(SwitchWindowTarget::Slot(SlotId(chip.slot))),
    };
    let hero_chip = chips
        .iter()
        .find(|chip| view.selected == Some(slot_of(chip)))
        .or_else(|| chips.first());
    let opacity = if dim { 0.38 } else { 1.0 };
    let ledge = el()
        .key(format!("fs-ledge-{ws}"))
        .absolute(hx + 10.0, hy - 3.5)
        .size((hw - 20.0).max(16.0), 2.0)
        .radius(1.0)
        .fill(view.pal.ink(0.16))
        .opacity(opacity);
    let bundle = hero_chip.and_then(|chip| chip.bundle.as_deref());
    let lit = hero_chip.map_or(Lit::Plain, |chip| lit(view, slot_of(chip), bundle));
    let mut hero = body(
        el().key(format!("fs-hero-{ws}"))
            .absolute(hx, hy)
            .size(hw, hh),
        lit,
        look::tint(view.tints, bundle),
        view.pal,
        view.hair,
        look::TILE_RADIUS,
    )
    .opacity(opacity)
    .a11y_hidden();
    if let Some(bundle) = bundle {
        hero = hero.child(
            row()
                .key(format!("fs-hero-icon-{ws}"))
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .center()
                .child(app_icon(view.icons, bundle, (hh * 0.52).clamp(16.0, 28.0))),
        );
    }
    vec![ledge, hero]
}

fn chip_el(
    view: &StageView<'_>,
    ws: WorkspaceId,
    float: &FloatChipBox,
    stage: &StageLayout,
    dim: bool,
) -> El {
    let [x, y, w, h] = float.rect;
    let selection = UiSwitcherSelection {
        workspace: ws,
        target: Some(SwitchWindowTarget::Window(float.window_id)),
    };
    let bundle = float.bundle.as_deref();
    let lit = lit(view, selection, bundle);
    let key = format!("win-{}", float.window_id);
    let mut chip = body(
        el().key(key.clone()).absolute(x, y).size(w, h),
        lit,
        look::tint(view.tints, bundle),
        view.pal,
        view.hair,
        look::CHIP_RADIUS,
    );
    if let Some(bundle) = bundle {
        chip = chip.child(
            row()
                .key(format!("{key}-icon"))
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .center()
                .child(app_icon(view.icons, bundle, 16.0)),
        );
    }
    if float.active {
        chip = chip.child(
            el().key(format!("{key}-active"))
                .absolute(w - 6.0, 2.5)
                .size(3.5, 3.5)
                .radius(1.75)
                .fill(view.pal.ink(0.75)),
        );
    }
    let lifted = view.drag.is_some_and(|drag| drag.lifts(selection));
    chip = chip
        .offset(0.0, if lit == Lit::Selected { -1.0 } else { 0.0 })
        .offset_motion(look::HOVER)
        .opacity(if lifted {
            0.36
        } else if dim {
            0.38
        } else {
            1.0
        })
        .opacity_motion(look::HOVER);
    if !view.still && !view.fresh {
        chip = chip.motion(look::REFLOW);
    }
    let (cx, cy) = (
        stage.canvas_origin.0,
        stage.canvas_origin.1 - view.tray_lift(),
    );
    wire_window(
        view,
        chip,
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
        .help("Click to switch, or drag to another workspace");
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
