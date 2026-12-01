//! Workspace trackpad swipe rows in Settings › Shortcuts: the finger-count badge (or Lab switch)
//! and the 3-step `Swipe distance` picker (`Short` · `Normal` · `Long`).

use rune::{El, Tx};
use rune_kit::SegmentedControl;
use spaceman::{app::UiAction, config::LabFeature, swipe::SwipeThreshold};

use crate::{
    Ui,
    controls::{self, Paint, tray},
    rules::Doc,
};

/// Preset swipe distances offered in Settings › Shortcuts.
pub(super) const SWIPE_PRESETS: [(&str, SwipeThreshold); 3] = [
    ("Short", SwipeThreshold::SHORT),
    ("Normal", SwipeThreshold::NORMAL),
    ("Long", SwipeThreshold::LONG),
];

/// Selected preset index (`0..3`), or `None` when `config.toml` sets another percentage in `3..=40`.
pub(super) fn swipe_preset_index(threshold: SwipeThreshold) -> Option<usize> {
    SWIPE_PRESETS
        .iter()
        .position(|(_, candidate)| *candidate == threshold)
}

/// Subtitle for the `Swipe distance` row: names the preset's percentage or the custom TOML value.
pub(super) fn swipe_distance_description(threshold: SwipeThreshold) -> String {
    let percent = threshold.percent();
    if swipe_preset_index(threshold).is_some() {
        format!("{percent}% of trackpad width")
    } else {
        format!("Custom: {percent}% of trackpad width (config.toml)")
    }
}

pub(super) fn set_swipe_threshold(ui: &mut Ui, threshold: SwipeThreshold) {
    ui.edit(|doc| doc.set_trackpad_swipe_threshold(threshold));
    if ui.error.is_none() {
        ui.send_action(UiAction::SetSwipeThreshold(threshold));
    }
}

/// What the workspace swipe's row shows.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum SwipeRow {
    /// The fixed keycap tray, as always while `[labs] swipe_switch` is off.
    Fixed,
    /// With the Lab on, a switch for `settings.trackpad_swipe`.
    Switch { on: bool },
}

impl SwipeRow {
    pub(super) fn of(doc: &Doc) -> Self {
        if doc.lab(LabFeature::SwipeSwitch) {
            Self::Switch {
                on: doc.trackpad_swipe(),
            }
        } else {
            Self::Fixed
        }
    }
}

pub(super) fn rows(ui: &Ui, p: Paint) -> Vec<El> {
    let state = SwipeRow::of(&ui.doc);
    let mut out = vec![swipe_row(ui, p, state)];
    if state != (SwipeRow::Switch { on: false }) {
        out.push(swipe_distance_row(ui, p));
    }
    out
}

/// The workspace swipe's row: a fixed keycap tray, or with `[labs] swipe_switch` on, a
/// switch for `settings.trackpad_swipe` (off leaves the gesture to macOS alone). It names
/// four fingers while `[labs] four_finger_swipe` is on.
fn swipe_row(ui: &Ui, p: Paint, state: SwipeRow) -> El {
    let fingers = if ui.doc.lab(LabFeature::FourFingerSwipe) {
        4
    } else {
        3
    };
    let on = match state {
        SwipeRow::Fixed => {
            return controls::setting_row(
                p,
                "swipe-row",
                "Switch adjacent workspace",
                None,
                tray(p, "tray", &[format!("{fingers}-finger swipe")]),
            );
        }
        SwipeRow::Switch { on } => on,
    };
    let description = if on {
        format!("{fingers}-finger swipe left or right")
    } else {
        format!("Off: {fingers}-finger swipes are left to macOS")
    };
    controls::toggle_row(
        p,
        "swipe-row",
        "Swipe to switch workspace",
        Some((description, p.muted())),
        on,
        move |ui| ui.edit(|doc| doc.set_trackpad_swipe(!on)),
    )
}

fn swipe_distance_row(ui: &Ui, p: Paint) -> El {
    let threshold = ui.doc.trackpad_swipe_threshold();
    let selected = swipe_preset_index(threshold);
    let labels = SWIPE_PRESETS.map(|(label, _)| label);
    let picker = SegmentedControl::new(&labels, selected)
        .label("Swipe distance")
        .fit()
        .on_pick(|ui: &mut Ui, index: usize, _: &mut Tx| {
            if let Some((_, preset)) = SWIPE_PRESETS.get(index) {
                set_swipe_threshold(ui, *preset);
            }
        })
        .build(p.k)
        .key("swipe-distance-picker");
    controls::setting_row(
        p,
        "swipe-distance-row",
        "Swipe distance",
        Some((swipe_distance_description(threshold), p.muted())),
        picker,
    )
}
