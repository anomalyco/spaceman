//! The three-finger swipe's row: the fixed tray while `[labs] swipe_switch` is off, a switch
//! for `settings.trackpad_swipe` only with it on.

use spaceman::{
    config::{Config, LabFeature},
    swipe::SwipeThreshold,
};

use super::{
    SecureInputBadge,
    swipe::{
        SWIPE_PRESETS, SwipeRow, rows as swipe_rows, set_swipe_threshold,
        swipe_distance_description, swipe_preset_index,
    },
};
use crate::{controls::Paint, rules::Doc};

#[test]
fn the_swipe_row_stays_fixed_until_its_lab_is_on() {
    let plain = Doc::parse("version = 1\n");
    assert_eq!(SwipeRow::of(&plain), SwipeRow::Fixed);
    // The setting alone changes nothing while the Lab is off.
    let off = Doc::parse("version = 1\n[settings]\ntrackpad_swipe = false\n");
    assert_eq!(SwipeRow::of(&off), SwipeRow::Fixed);

    let mut doc = Doc::parse("version = 1\n[labs]\nswipe_switch = true\n");
    assert_eq!(SwipeRow::of(&doc), SwipeRow::Switch { on: true });
    doc.set_trackpad_swipe(false);
    assert_eq!(SwipeRow::of(&doc), SwipeRow::Switch { on: false });
    assert!(!Config::parse(&doc.source()).unwrap().trackpad_swipe());

    // Turning the Lab back off brings the fixed row back, and swipes switch again.
    doc.set_lab(LabFeature::SwipeSwitch, false);
    assert_eq!(SwipeRow::of(&doc), SwipeRow::Fixed);
    assert!(Config::parse(&doc.source()).unwrap().trackpad_swipe());
}

#[test]
fn the_shortcuts_pane_draws_with_the_swipe_lab_off_and_on() {
    let p = Paint::new(true, 2.0);
    let mut ui = crate::playground::blank_fixture();
    assert_eq!(swipe_rows(&ui, p).len(), 2, "swipe row + swipe distance");
    let _ = super::pane(&ui, p);
    ui.doc.set_lab(LabFeature::SwipeSwitch, true);
    assert_eq!(swipe_rows(&ui, p).len(), 2);
    let _ = super::pane(&ui, p);
    ui.doc.set_trackpad_swipe(false);
    assert_eq!(
        swipe_rows(&ui, p).len(),
        1,
        "distance hides while swipes are off"
    );
    let _ = super::pane(&ui, p);
}

#[test]
fn swipe_distance_presets_and_custom_toml_values_round_trip() {
    let p = Paint::new(true, 2.0);
    let mut ui = crate::playground::blank_fixture();
    ui.doc = Doc::parse("version = 1\n");

    // Default is Normal (15%), selected at index 1.
    assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::NORMAL);
    assert_eq!(
        swipe_preset_index(ui.doc.trackpad_swipe_threshold()),
        Some(1)
    );
    assert_eq!(
        swipe_distance_description(ui.doc.trackpad_swipe_threshold()),
        "15% of trackpad width"
    );

    // Picking Short writes 6.
    set_swipe_threshold(&mut ui, SWIPE_PRESETS[0].1);
    assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::SHORT);
    assert_eq!(
        swipe_preset_index(ui.doc.trackpad_swipe_threshold()),
        Some(0)
    );
    assert_eq!(
        swipe_distance_description(ui.doc.trackpad_swipe_threshold()),
        "6% of trackpad width"
    );
    assert!(
        ui.doc.source().contains("trackpad_swipe_threshold = 6"),
        "{}",
        ui.doc.source()
    );
    assert_eq!(
        Config::parse(&ui.doc.source())
            .unwrap()
            .trackpad_swipe_threshold(),
        SwipeThreshold::SHORT
    );

    // Picking Long writes 25.
    set_swipe_threshold(&mut ui, SWIPE_PRESETS[2].1);
    assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::LONG);
    assert_eq!(
        swipe_preset_index(ui.doc.trackpad_swipe_threshold()),
        Some(2)
    );
    assert_eq!(
        swipe_distance_description(ui.doc.trackpad_swipe_threshold()),
        "25% of trackpad width"
    );
    assert!(
        ui.doc.source().contains("trackpad_swipe_threshold = 25"),
        "{}",
        ui.doc.source()
    );

    // Picking Normal (15%) clears the key from config.toml.
    set_swipe_threshold(&mut ui, SWIPE_PRESETS[1].1);
    assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::NORMAL);
    assert!(!ui.doc.source().contains("trackpad_swipe_threshold"));
    assert!(!ui.doc.source().contains("[settings]"));

    // A custom TOML percentage (e.g. 4%) shows None selected and names the custom value,
    // and clicking any preset switches cleanly back to it.
    ui.doc = Doc::parse("version = 1\n[settings]\ntrackpad_swipe_threshold = 4\n");
    let custom = ui.doc.trackpad_swipe_threshold();
    assert_eq!(custom.percent(), 4);
    assert_eq!(swipe_preset_index(custom), None);
    assert_eq!(
        swipe_distance_description(custom),
        "Custom: 4% of trackpad width (config.toml)"
    );
    let _ = super::pane(&ui, p);

    set_swipe_threshold(&mut ui, SWIPE_PRESETS[0].1);
    assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::SHORT);
    assert_eq!(
        swipe_preset_index(ui.doc.trackpad_swipe_threshold()),
        Some(0)
    );
    assert!(ui.doc.source().contains("trackpad_swipe_threshold = 6"));
}

fn shortcuts(source: &str) -> spaceman::shortcuts::Shortcuts {
    Config::parse(source).unwrap().shortcuts().clone()
}

#[test]
fn a_rejected_table_marks_the_rows_only_while_the_previous_shortcuts_run() {
    let p = Paint::new(true, 2.0);
    let mut ui = crate::playground::blank_fixture();
    let rejected = "Shortcuts not applied: no shortcut registered".to_owned();
    // Rolled back: the agent publishes the table that still runs.
    ui.agent = Some(spaceman::app::UiAgentSnapshot {
        automatic: true,
        last_error: Some(rejected.clone()),
        running_shortcuts: Some(shortcuts("version = 1\n")),
        ..Default::default()
    });
    assert!(super::running_shortcuts(&ui).is_some());
    let _ = super::pane(&ui, p);
    // The saved table turns the built-ins off, so the running workspace keys get their own rows.
    ui.doc = Doc::parse(concat!(
        "version = 1\n[shortcuts]\ndefaults = false\n",
        "[shortcuts.bindings]\n\"ctrl+alt+d\" = \"switch next\"\n",
    ));
    let _ = super::pane(&ui, p);
    // The rollback failed too, or tiling was paused: the reason stays, nothing runs.
    for automatic in [false, true] {
        ui.agent = Some(spaceman::app::UiAgentSnapshot {
            automatic,
            last_error: Some(rejected.clone()),
            running_shortcuts: None,
            ..Default::default()
        });
        assert!(super::running_shortcuts(&ui).is_none());
        let _ = super::pane(&ui, p);
    }
}

#[test]
fn a_row_names_the_chord_that_still_runs() {
    let running =
        shortcuts("version = 1\n[shortcuts.bindings]\n\"ctrl+alt+y\" = \"focus right\"\n");
    let saved = shortcuts(concat!(
        "version = 1\n[shortcuts]\ndefaults = false\n",
        "[shortcuts.bindings]\n\"ctrl+alt+y\" = \"switch next\"\n",
    ));
    let focus_right = super::catalog::find("focus-right").unwrap();
    let note = super::running_note(&running, &saved, &[], focus_right).unwrap();
    assert!(note.starts_with("Still runs"), "{note}");
    assert_eq!(super::running_note(&saved, &saved, &[], focus_right), None);
    let float = super::catalog::find("float").unwrap();
    assert!(super::running_note(&running, &saved, &[], float).is_some());
}

#[test]
fn option_click_keep_visible_toggle_round_trips_and_draws_both_states() {
    let p = Paint::new(true, 2.0);
    let mut ui = crate::playground::blank_fixture();
    assert!(ui.doc.shortcuts().option_click_keep_visible);
    let _ = super::pane(&ui, p);

    super::set_option_click_keep_visible(&mut ui, false);
    assert!(!ui.doc.shortcuts().option_click_keep_visible);
    assert!(
        ui.doc
            .source()
            .contains("option_click_keep_visible = false"),
        "{}",
        ui.doc.source()
    );
    assert!(
        !Config::parse(&ui.doc.source())
            .unwrap()
            .shortcuts()
            .option_click_keep_visible
    );
    let _ = super::pane(&ui, p);

    super::set_option_click_keep_visible(&mut ui, true);
    assert!(ui.doc.shortcuts().option_click_keep_visible);
    assert!(
        !ui.doc.source().contains("option_click_keep_visible"),
        "{}",
        ui.doc.source()
    );
    assert!(
        Config::parse(&ui.doc.source())
            .unwrap()
            .shortcuts()
            .option_click_keep_visible
    );
}

#[test]
fn secure_input_badge_reflects_windowserver_modifier_rule() {
    let option = shortcuts("version = 1\n");
    assert_eq!(
        SecureInputBadge::of(&option),
        SecureInputBadge {
            active: false,
            label: "Pauses during Secure Input".to_owned(),
        }
    );

    for modifier in ["ctrl+alt", "cmd+alt", "ctrl+alt+cmd"] {
        let immune = shortcuts(&format!(
            "version = 1\n[shortcuts]\nmodifier = \"{modifier}\"\n"
        ));
        assert_eq!(
            SecureInputBadge::of(&immune),
            SecureInputBadge {
                active: true,
                label: "Active during Secure Input".to_owned(),
            },
            "{modifier}"
        );
    }

    let custom_immune = shortcuts(concat!(
        "version = 1\n[shortcuts]\ndefaults = false\n",
        "[shortcuts.bindings]\n\"ctrl+alt+1\" = \"switch 1\"\n",
    ));
    assert_eq!(
        SecureInputBadge::of(&custom_immune),
        SecureInputBadge {
            active: true,
            label: "Active during Secure Input".to_owned(),
        }
    );

    let custom_one = shortcuts(concat!(
        "version = 1\n[shortcuts]\ndefaults = false\n",
        "[shortcuts.bindings]\n\"alt+1\" = \"switch 1\"\n\"ctrl+alt+2\" = \"switch 2\"\n",
    ));
    assert_eq!(
        SecureInputBadge::of(&custom_one),
        SecureInputBadge {
            active: false,
            label: "1 shortcut pauses during Secure Input".to_owned(),
        }
    );

    let custom_two = shortcuts(concat!(
        "version = 1\n[shortcuts]\ndefaults = false\n",
        "[shortcuts.bindings]\n\"alt+1\" = \"switch 1\"\n\"alt+2\" = \"switch 2\"\n",
    ));
    assert_eq!(
        SecureInputBadge::of(&custom_two),
        SecureInputBadge {
            active: false,
            label: "2 shortcuts pause during Secure Input".to_owned(),
        }
    );
}

#[test]
fn clicking_swipe_distance_segments_switches_from_custom_and_clears_default() {
    use rune::motion_gate::Run;

    let mut ui = crate::playground::blank_fixture();
    crate::playground::reset_fixture(&mut ui, crate::Pane::Shortcuts);
    ui.doc = Doc::parse("version = 1\n[settings]\ntrackpad_swipe_threshold = 4\n");

    let rt = rune::Runtime::new(
        ui,
        crate::view::view,
        (1200.0, 840.0),
        rune::Env::new(true, 2.0),
    );
    let mut run = Run::new(rt, 60.0);
    run.step();

    run.act("short", |rt| Run::tap(rt, "swipe-distance-picker/segment0"));
    run.rt.update_if(|ui, _| {
        assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::SHORT);
        assert!(ui.doc.source().contains("trackpad_swipe_threshold = 6"));
        false
    });

    run.act("long", |rt| Run::tap(rt, "swipe-distance-picker/segment2"));
    run.rt.update_if(|ui, _| {
        assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::LONG);
        assert!(ui.doc.source().contains("trackpad_swipe_threshold = 25"));
        false
    });

    run.act("normal", |rt| {
        Run::tap(rt, "swipe-distance-picker/segment1");
    });
    run.rt.update_if(|ui, _| {
        assert_eq!(ui.doc.trackpad_swipe_threshold(), SwipeThreshold::NORMAL);
        assert!(!ui.doc.source().contains("trackpad_swipe_threshold"));
        false
    });
}
