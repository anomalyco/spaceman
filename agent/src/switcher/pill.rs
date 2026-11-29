//! The top pill: a native-speed `⌘Tab` Liquid Glass capsule with one icon per app in MRU order,
//! window pips under the apps with more than one, a frosted glass selection lens that springs
//! behind the selected app kissed with its icon's tint, and the app's name riding under it (never
//! a window title). Also the stage
//! geometry that floats the desk tray [`look::PILL_GAP`] below.

use rune::{Cursor, El, Shadow, el, row, text};
use spaceman::{
    app::{UiSwitcherApp, UiSwitcherSelection, UiSwitcherState},
    window_mru::SwitchWindowTarget,
};

use super::{
    SwitcherOverlay,
    cards::{StageView, app_icon, app_name},
    drag::{DragSource, wire_drag},
    layout::CanvasLayout,
    look,
};

/// The app row's geometry, in the pill's own space.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PillLayout {
    pub width: f32,
    /// The inset before the first cell: [`look::PILL_PAD_X`], more when widened to the tray.
    pub pad: f32,
    pub height: f32,
    pub cell_w: f32,
    pub icon: f32,
}

impl PillLayout {
    #[must_use]
    pub fn build(apps: usize) -> Self {
        let count = apps.max(1) as f32;
        let cell_w = look::CELL_W.min((look::PILL_MAX_W - 2.0 * look::PILL_PAD_X) / count);
        Self {
            width: 2.0 * look::PILL_PAD_X + count * cell_w,
            pad: look::PILL_PAD_X,
            height: look::PILL_PAD_TOP + look::PEDESTAL_H + look::LABEL_H + look::PILL_PAD_BOTTOM,
            cell_w,
            icon: (look::ICON * cell_w / look::CELL_W).round(),
        }
    }

    #[must_use]
    pub fn cell_x(&self, index: usize) -> f32 {
        self.pad + index as f32 * self.cell_w
    }

    /// This row widened to `width`, its cells centred.
    #[must_use]
    pub fn widened(self, width: f32) -> Self {
        Self {
            pad: self.pad + (width - self.width).max(0.0) / 2.0,
            width: width.max(self.width),
            ..self
        }
    }

    /// The pedestal behind app `index`.
    #[must_use]
    pub fn pedestal(&self, index: usize) -> [f32; 4] {
        [
            self.cell_x(index) + look::PEDESTAL_INSET_X,
            look::PILL_PAD_TOP,
            self.cell_w - 2.0 * look::PEDESTAL_INSET_X,
            look::PEDESTAL_H,
        ]
    }

    /// Where a name label `text_w` wide sits when app `index` is selected (`None`: centred):
    /// centred under the icon, slid only as far as keeps it inside the pill.
    #[must_use]
    pub fn label(&self, index: Option<usize>, text_w: f32) -> [f32; 2] {
        let w = (text_w + 12.0)
            .min(look::LABEL_W)
            .min(self.width - 2.0 * look::PILL_PAD_X);
        let centre = index.map_or(self.width / 2.0, |index| {
            self.cell_x(index) + self.cell_w / 2.0
        });
        let x = (centre - w / 2.0).clamp(look::PILL_PAD_X, self.width - look::PILL_PAD_X - w);
        [x, w]
    }
}

/// Both pills: the app row on top, the desk tray centred under it.
#[derive(Clone, Debug, PartialEq)]
pub struct StageLayout {
    pub width: f32,
    pub height: f32,
    pub pill_x: f32,
    pub pill: PillLayout,
    pub tray: [f32; 4],
    /// The tray canvas's top-left in stage space.
    pub canvas_origin: (f32, f32),
    pub canvas: CanvasLayout,
}

impl StageLayout {
    #[must_use]
    pub fn build(state: &UiSwitcherState, hair: f32) -> Self {
        let mut pill = PillLayout::build(state.apps.len());
        let canvas = CanvasLayout::build(&state.snapshot, hair);
        let mut tray_w = canvas.width + 2.0 * look::TRAY_PAD_X;
        // Two pills a few points apart read as a mistake: square them up.
        if (pill.width - tray_w).abs() <= look::MATCH_W {
            tray_w = tray_w.max(pill.width);
            pill = pill.widened(tray_w);
        }
        let tray_h = canvas.height + look::TRAY_PAD_TOP + look::TRAY_PAD_BOTTOM;
        let width = pill.width.max(tray_w);
        let tray_x = (width - tray_w) / 2.0;
        let tray_y = pill.height + look::PILL_GAP;
        Self {
            width,
            height: tray_y + tray_h,
            pill_x: (width - pill.width) / 2.0,
            pill,
            tray: [tray_x, tray_y, tray_w, tray_h],
            canvas_origin: (
                tray_x + (tray_w - canvas.width) / 2.0,
                tray_y + look::TRAY_PAD_TOP,
            ),
            canvas,
        }
    }
}

/// The app holding the selection, by its place in the row.
#[must_use]
pub fn selected_app(
    state: &UiSwitcherState,
    selected: Option<UiSwitcherSelection>,
) -> Option<usize> {
    let selected = selected?;
    selected.target?;
    state
        .apps
        .iter()
        .position(|app| app.windows.contains(&selected))
}

pub fn render_pill(view: &StageView<'_>, stage: &StageLayout) -> El {
    let layout = stage.pill;
    let selected = selected_app(view.state, view.selected);
    let mut pill = look::glass(
        el().key("switcher-pill")
            .absolute(stage.pill_x, 0.0)
            .size(layout.width, layout.height),
        look::PILL_RADIUS,
        view.hair,
        view.pal,
        view.live,
    );
    if view.live {
        pill = pill.hit();
    }
    pill = pill.child(pedestal(view, &layout, selected));
    for (index, app) in view.state.apps.iter().enumerate() {
        pill = pill.child(cell(view, stage, index, app, selected == Some(index)));
    }
    pill.children(label(view, &layout, selected))
}

fn pedestal(view: &StageView<'_>, layout: &PillLayout, selected: Option<usize>) -> El {
    let index = selected.unwrap_or(0);
    let [x, y, w, h] = layout.pedestal(index);
    let bundle = selected
        .and_then(|index| view.state.apps.get(index))
        .and_then(|app| app.bundle.as_deref());
    let tint = look::tint(view.tints, bundle);
    let lit = selected.is_some();
    let pal = view.pal;
    let (top, bottom) = pal.pick(
        (look::white(0.24), look::white(0.10)),
        (look::white(0.80), look::white(0.46)),
    );
    let mut pedestal = el()
        .key("switcher-pedestal")
        .absolute(x, y)
        .size(w, h)
        .radius(look::PEDESTAL_RADIUS)
        .continuous_corners()
        .fill(bottom)
        .gradient(top, bottom)
        .radial_gradient(
            [0.5, 1.1],
            [w * 0.66, h * 0.6],
            [
                (0.0, tint.alpha(pal.pick(0.34, 0.30))),
                (1.0, tint.alpha(0.0)),
            ],
        )
        .border_gradient(
            view.hair,
            pal.pick(look::white(0.58), look::white(1.0)),
            pal.pick(look::white(0.12), look::black(0.06)),
        )
        .box_shadow(Shadow {
            y: 1.0,
            color: pal.pick(look::white(0.30), look::white(0.95)),
            inset: true,
            ..Shadow::default()
        })
        .box_shadow(Shadow {
            y: 8.0,
            blur: 22.0,
            spread: -6.0,
            color: tint.alpha(pal.pick(0.34, 0.26)),
            ..Shadow::default()
        })
        .box_shadow(Shadow::core_animation(
            0.0,
            1.0,
            2.5,
            look::black(pal.pick(0.22, 0.10)),
        ))
        .opacity(match (lit, view.drag.is_some()) {
            (false, _) => 0.0,
            (true, true) => 0.4,
            (true, false) => 1.0,
        })
        .opacity_motion(look::HOVER)
        .a11y_hidden();
    if !view.still && !view.fresh {
        pedestal = pedestal.motion(look::PEDESTAL);
    }
    pedestal
}

fn cell(
    view: &StageView<'_>,
    stage: &StageLayout,
    index: usize,
    app: &UiSwitcherApp,
    on: bool,
) -> El {
    let layout = &stage.pill;
    let x = layout.cell_x(index);
    let key = app
        .bundle
        .clone()
        .unwrap_or_else(|| format!("window-{index}"));
    let lifted = on && view.drag.is_none();
    let icon_x = (layout.cell_w - layout.icon) / 2.0;
    let icon_y = look::ICON_TOP * layout.icon / look::ICON;
    let mut icon = app.bundle.as_deref().map_or_else(
        || el().size(layout.icon, layout.icon),
        |bundle| app_icon(view.icons, bundle, layout.icon),
    );
    icon = icon
        .key(format!("app-icon-{key}"))
        .absolute(icon_x, icon_y)
        .offset(0.0, if lifted { -2.0 } else { 0.0 })
        .offset_motion(look::PEDESTAL)
        .scale(if lifted { 1.04 } else { 1.0 })
        .scale_motion(look::PEDESTAL);
    if view.drag.as_ref().is_some_and(|drag| drag.is_from_app(app)) {
        icon = icon.opacity(0.36);
    }
    let mut cell = el()
        .key(format!("app-{key}"))
        .absolute(x, look::PILL_PAD_TOP)
        .size(layout.cell_w, look::PEDESTAL_H)
        .child(icon)
        .children(pips(view, layout, app, on));

    let selection = if on {
        view.selected
            .filter(|selected| app.windows.contains(selected))
    } else {
        None
    }
    .or_else(|| app.windows.first().copied());
    if let Some(selection) = selection {
        let name = app_name(view, app.bundle.as_deref());
        cell = cell
            .role("button")
            .label(format!("Switch to {name}"))
            .a11y_value(format!("{} windows", app.windows.len()));
        if view.live {
            let source = DragSource::of(view.state, selection, app.bundle.clone());
            cell = cell.cursor(Cursor::Grab).on_hover_change(
                move |overlay: &mut SwitcherOverlay, inside, _| {
                    overlay.on_app_hover(index, inside);
                },
            );
            cell = wire_drag(
                cell,
                source,
                (stage.pill_x + x, look::PILL_PAD_TOP),
                format!("app-{key}"),
            );
        }
    }
    cell
}

fn pips(view: &StageView<'_>, layout: &PillLayout, app: &UiSwitcherApp, on: bool) -> Vec<El> {
    let count = app.windows.len().min(look::MAX_PIPS);
    if count < 2 {
        return Vec::new();
    }
    let lit = if on {
        view.selected
            .and_then(|selected| app.windows.iter().position(|window| *window == selected))
            .map(|at| at.min(count - 1))
    } else {
        None
    };
    let total = count as f32 * look::PIP + (count - 1) as f32 * look::PIP_GAP;
    let start = (layout.cell_w - total) / 2.0;
    (0..count)
        .map(|at| {
            let bright = lit == Some(at);
            el().key(format!("pip-{at}"))
                .absolute(
                    start + at as f32 * (look::PIP + look::PIP_GAP),
                    look::PIP_TOP,
                )
                .size(look::PIP, look::PIP)
                .radius(look::PIP / 2.0)
                .fill(view.pal.ink(if bright {
                    view.pal.pick(1.0, 0.85)
                } else if on {
                    0.55
                } else {
                    0.36
                }))
                .scale(if bright { 1.25 } else { 1.0 })
                .scale_motion(look::HOVER)
                .a11y_hidden()
        })
        .collect()
}

/// About how wide `text` sets in SF Pro at `size` and `weight`: the label only needs it to
/// centre under its icon, so an estimate a few points off is fine.
#[must_use]
pub fn text_width(text: &str, size: f32, weight: f32) -> f32 {
    let em: f32 = text
        .chars()
        .map(|c| match c {
            'i' | 'l' | 'j' | 't' | 'f' | 'r' | '.' | ',' | '·' | ' ' | '\'' | '|' | 'I' => 0.30,
            'm' | 'w' | 'M' | 'W' => 0.86,
            c if c.is_uppercase() || c.is_ascii_digit() => 0.64,
            _ => 0.54,
        })
        .sum();
    em * size * (1.0 + (weight - 500.0).max(0.0) / 2000.0)
}

fn label(view: &StageView<'_>, layout: &PillLayout, selected: Option<usize>) -> Vec<El> {
    let (name, meta) = label_text(view);
    let mut text_w = text_width(&name, 13.0, 600.0);
    if let Some(meta) = meta {
        text_w += 5.0 + text_width(&format!("· {meta}"), 13.0, 460.0);
    }
    let [x, w] = layout.label(selected, text_w);
    // A feathered backing under the name: dark in Dark, light in Light, invisible where the
    // glass already contrasts and just enough where it greys over the opposite extreme.
    let (sw, sh) = (w + 36.0, look::LABEL_H + 10.0);
    let backing = view.pal.pick(look::black(0.34), look::white(0.42));
    let mut scrim = el()
        .key("switcher-name-scrim")
        .absolute(x - 18.0, look::PILL_PAD_TOP + look::PEDESTAL_H - 5.0)
        .size(sw, sh)
        .radial_gradient(
            [0.5, 0.5],
            [sw / 2.0, sh / 2.0],
            [
                (0.0, backing),
                (0.55, backing.alpha(backing.a * 0.6)),
                (1.0, backing.alpha(0.0)),
            ],
        )
        .a11y_hidden();
    let mut line = row()
        .key("switcher-name")
        .absolute(x, look::PILL_PAD_TOP + look::PEDESTAL_H)
        .size(w, look::LABEL_H)
        .center()
        .gap(5.0)
        .child(
            text(name)
                .key("switcher-name-app")
                .font(look::app_label_style())
                .color(view.pal.text())
                .shrink()
                .truncate(),
        );
    if let Some(meta) = meta {
        line = line.child(
            text(format!("· {meta}"))
                .key("switcher-name-meta")
                .font(look::app_label_meta_style())
                .color(view.pal.quiet()),
        );
    }
    if !view.still && !view.fresh {
        line = line.motion(look::PEDESTAL);
        scrim = scrim.motion(look::PEDESTAL);
    }
    vec![scrim, line]
}

/// The app's name and what kind of window is selected (`Floating`, `Fullscreen`), or the
/// workspace when the selection is an empty desk.
fn label_text(view: &StageView<'_>) -> (String, Option<&'static str>) {
    let Some(selection) = view.selected else {
        return ("No open windows".to_owned(), None);
    };
    let workspace = selection.workspace;
    let Some(target) = selection.target else {
        return (format!("Workspace {workspace}"), Some("Empty"));
    };
    let bundle = view
        .state
        .apps
        .iter()
        .find(|app| app.windows.contains(&selection))
        .and_then(|app| app.bundle.as_deref());
    let kind = match target {
        SwitchWindowTarget::Window(_) => Some("Floating"),
        SwitchWindowTarget::Slot(_) => view
            .state
            .snapshot
            .displays
            .iter()
            .flat_map(|display| &display.workspaces)
            .any(|ws| ws.workspace == workspace && ws.fullscreen && ws.tiles.len() > 1)
            .then_some("Fullscreen"),
    };
    (app_name(view, bundle), kind)
}
