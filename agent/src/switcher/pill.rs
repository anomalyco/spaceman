//! The top pill, at macOS `⌘Tab`'s proportions: one big icon per app in MRU order inside clear
//! Liquid Glass, a single neutral frosted selection square that springs to the selected app, its
//! window dots tucked under the icon inside that square, and the app's name centred beneath it
//! (never a window title, nothing else on the line). Also the stage geometry that floats the
//! desk dock [`look::PILL_GAP`] below.

use rune::{Cursor, El, Shadow, el, row, text};
use spaceman::app::{UiSwitcherApp, UiSwitcherSelection, UiSwitcherState};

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
    /// The inset before the first cell: [`look::PILL_PAD_X`], more when widened to the dock.
    pub pad: f32,
    pub height: f32,
    /// One app's column, and its selection square's side.
    pub cell: f32,
    pub icon: f32,
}

impl PillLayout {
    /// The row for `apps` apps: 108 pt squares around 96 pt icon images, narrowed together only
    /// once the row would pass [`look::PILL_MAX_W`].
    #[must_use]
    pub fn build(apps: usize) -> Self {
        let count = apps.max(1) as f32;
        let cell = look::CELL
            .min((look::PILL_MAX_W - 2.0 * look::PILL_PAD_X) / count)
            .floor();
        Self {
            width: 2.0 * look::PILL_PAD_X + count * cell,
            pad: look::PILL_PAD_X,
            height: look::PILL_PAD_TOP + cell + look::LABEL_BAND + look::PILL_PAD_BOTTOM,
            cell,
            icon: (look::ICON * cell / look::CELL).round(),
        }
    }

    #[must_use]
    pub fn cell_x(&self, index: usize) -> f32 {
        self.pad + index as f32 * self.cell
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

    /// The selection square behind app `index`.
    #[must_use]
    pub fn square(&self, index: usize) -> [f32; 4] {
        [self.cell_x(index), look::PILL_PAD_TOP, self.cell, self.cell]
    }

    /// The icon's inset inside its square, both ways.
    #[must_use]
    pub fn icon_inset(&self) -> f32 {
        ((self.cell - self.icon) / 2.0).round()
    }

    /// The top of the window dots, inside the square just under the icon's artwork.
    #[must_use]
    pub fn pip_top(&self) -> f32 {
        (self.icon_inset() + self.icon * look::ICON_ART_BOTTOM + look::PIP_BELOW_ICON).round()
    }

    /// The top of the name's line.
    #[must_use]
    pub fn label_top(&self) -> f32 {
        look::PILL_PAD_TOP + self.cell + look::LABEL_GAP
    }

    /// Where a name `text_w` wide sits when app `index` is selected (`None`: centred in the
    /// pill): centred on the icon, slid only as far as keeps it inside the pill.
    #[must_use]
    pub fn label(&self, index: Option<usize>, text_w: f32) -> [f32; 2] {
        let w = (text_w + 8.0)
            .min(look::LABEL_MAX_W)
            .min(self.width - 2.0 * look::PILL_PAD_X);
        let centre = index.map_or(self.width / 2.0, |index| {
            self.cell_x(index) + self.cell / 2.0
        });
        let x = (centre - w / 2.0).clamp(look::PILL_PAD_X, self.width - look::PILL_PAD_X - w);
        [x, w]
    }
}

/// Both pills: the app row on top, the desk dock centred under it.
#[derive(Clone, Debug, PartialEq)]
pub struct StageLayout {
    pub width: f32,
    pub height: f32,
    pub pill_x: f32,
    pub pill: PillLayout,
    /// The dock, `[x, y, w, h]`; while a drag opens its drop pocket it grows rightward only,
    /// so nothing already on screen moves.
    pub tray: [f32; 4],
    /// The dock canvas's top-left in stage space.
    pub canvas_origin: (f32, f32),
    pub canvas: CanvasLayout,
}

impl StageLayout {
    /// The stage, with the Floating drop pocket open when `dragging`.
    #[must_use]
    pub fn build(state: &UiSwitcherState, hair: f32, dragging: bool) -> Self {
        let mut pill = PillLayout::build(state.apps.len());
        let canvas = CanvasLayout::build(&state.snapshot, hair, dragging);
        let rest_w = canvas.width - canvas.pocket_w;
        let mut tray_w = rest_w + 2.0 * look::TRAY_PAD_X;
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
            tray: [tray_x, tray_y, tray_w + canvas.pocket_w, tray_h],
            canvas_origin: (
                tray_x + (tray_w - rest_w) / 2.0,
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
    pill = pill.child(square(view, &layout, selected));
    for (index, app) in view.state.apps.iter().enumerate() {
        pill = pill.child(cell(view, stage, index, app, selected == Some(index)));
    }
    pill.child(label(view, &layout, selected))
}

/// The one neutral frosted square behind the selected app, as macOS draws it: no colour, no
/// glow, a hairline and a top light.
fn square(view: &StageView<'_>, layout: &PillLayout, selected: Option<usize>) -> El {
    let [x, y, w, h] = layout.square(selected.unwrap_or(0));
    let (fill, rim_top, rim_bottom, light) = view.pal.select();
    let mut square = el()
        .key("switcher-select")
        .absolute(x, y)
        .size(w, h)
        .radius(look::SELECT_RADIUS)
        .continuous_corners()
        .fill(fill)
        .border_gradient(view.hair, rim_top, rim_bottom)
        .box_shadow(Shadow {
            y: 1.0,
            color: light,
            inset: true,
            ..Shadow::default()
        })
        .opacity(match (selected.is_some(), view.drag.is_some()) {
            (false, _) => 0.0,
            (true, true) => 0.4,
            (true, false) => 1.0,
        })
        .opacity_motion(look::HOVER)
        .a11y_hidden();
    if !view.still && !view.fresh {
        square = square.motion(look::SELECT);
    }
    square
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
    let inset = layout.icon_inset();
    let mut icon = app.bundle.as_deref().map_or_else(
        || el().size(layout.icon, layout.icon),
        |bundle| app_icon(view.icons, bundle, layout.icon),
    );
    icon = icon.key(format!("app-icon-{key}")).absolute(inset, inset);
    if view.drag.as_ref().is_some_and(|drag| drag.is_from_app(app)) {
        icon = icon.opacity(0.36);
    }
    let mut cell = el()
        .key(format!("app-{key}"))
        .absolute(x, look::PILL_PAD_TOP)
        .size(layout.cell, layout.cell)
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

/// Delicate dots under an app with more than one window, inside its square; the selected
/// window's dot is brighter.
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
    let start = (layout.cell - total) / 2.0;
    (0..count)
        .map(|at| {
            let alpha = if lit == Some(at) {
                view.pal.pick(0.95, 0.80)
            } else {
                view.pal.pick(0.42, 0.32)
            };
            el().key(format!("pip-{at}"))
                .absolute(
                    start + at as f32 * (look::PIP + look::PIP_GAP),
                    layout.pip_top(),
                )
                .size(look::PIP, look::PIP)
                .radius(look::PIP / 2.0)
                .fill(view.pal.ink(alpha))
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

/// The selected app's name alone, centred on its icon.
fn label(view: &StageView<'_>, layout: &PillLayout, selected: Option<usize>) -> El {
    let name = label_text(view);
    let [x, w] = layout.label(selected, text_width(&name, 13.0, 600.0));
    let mut line = row()
        .key("switcher-name")
        .absolute(x, layout.label_top())
        .size(w, look::LABEL_LINE)
        .center()
        .child(
            text(name)
                .key("switcher-name-app")
                .font(look::app_label_style())
                .color(view.pal.text())
                .shrink()
                .truncate(),
        );
    if !view.still && !view.fresh {
        line = line.motion(look::SELECT);
    }
    line
}

/// The app's name, or the workspace when the selection is an empty desk.
fn label_text(view: &StageView<'_>) -> String {
    let Some(selection) = view.selected else {
        return "No open windows".to_owned();
    };
    if selection.target.is_none() {
        return format!("Workspace {}", selection.workspace);
    }
    let bundle = view
        .state
        .apps
        .iter()
        .find(|app| app.windows.contains(&selection))
        .and_then(|app| app.bundle.as_deref());
    app_name(view, bundle)
}
