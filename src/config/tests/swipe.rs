use super::*;

#[test]
fn trackpad_swipe_turns_off_only_with_its_lab_on() {
    let lab = "[labs]\nswipe_switch = true\n";
    let off = "[settings]\ntrackpad_swipe = false\n";
    assert!(Config::default().trackpad_swipe());
    assert!(Config::parse("version = 1").unwrap().trackpad_swipe());
    // Without the Lab, the setting is ignored and swipes behave as before.
    assert!(
        Config::parse(&format!("version = 1\n{off}"))
            .unwrap()
            .trackpad_swipe()
    );
    assert!(
        Config::parse(&format!("version = 1\n{lab}"))
            .unwrap()
            .trackpad_swipe()
    );
    assert!(
        !Config::parse(&format!("version = 1\n{off}{lab}"))
            .unwrap()
            .trackpad_swipe()
    );
    assert!(Config::parse("version = 1\n[settings]\ntrackpad_swipe = \"off\"\n").is_err());
}

#[test]
fn swipe_switch_lab_parses_and_round_trips_its_key() {
    assert_eq!(
        LabFeature::parse("swipe_switch"),
        Some(LabFeature::SwipeSwitch)
    );
    assert_eq!(LabFeature::SwipeSwitch.key(), "swipe_switch");
    for feature in LabFeature::ALL {
        assert_eq!(LabFeature::parse(feature.key()), Some(feature));
    }
    assert!(!Config::default().labs().enabled(LabFeature::SwipeSwitch));
    let on = Config::parse("version = 1\n[labs]\nswipe_switch = true\n").unwrap();
    assert!(on.labs().enabled(LabFeature::SwipeSwitch));
    assert!(!on.labs().enabled(LabFeature::Scratchpad));
    assert!(Config::parse("version = 1\n[labs]\nswipe_switch = 1\n").is_err());
}

#[test]
fn trackpad_swipe_threshold_defaults_to_fifteen_and_validates_bounds() {
    assert_eq!(
        Config::default().trackpad_swipe_threshold(),
        SwipeThreshold::NORMAL
    );
    assert_eq!(
        Config::parse("version = 1")
            .unwrap()
            .trackpad_swipe_threshold(),
        SwipeThreshold::NORMAL
    );
    for percent in [3, 6, 10, 15, 25, 40] {
        let config = Config::parse(&format!(
            "version = 1\n[settings]\ntrackpad_swipe_threshold = {percent}\n"
        ))
        .unwrap();
        assert_eq!(config.trackpad_swipe_threshold().percent(), percent as u8);
    }

    for invalid in [-1, 0, 2, 41, 100] {
        let err = Config::parse(&format!(
            "version = 1\n[settings]\ntrackpad_swipe_threshold = {invalid}\n"
        ))
        .unwrap_err();
        assert_eq!(
            err,
            format!("settings.trackpad_swipe_threshold must be between 3 and 40%, got {invalid}")
        );
    }

    for non_int in ["15.5", "\"15\"", "true", "\"short\""] {
        let source = format!("version = 1\n[settings]\ntrackpad_swipe_threshold = {non_int}\n");
        assert!(Config::parse(&source).is_err(), "{source}");
    }
}

#[test]
fn saving_a_workspace_monitor_keeps_trackpad_swipe_threshold() {
    let dir = std::env::temp_dir().join(format!(
        "spaceman-config-swipe-threshold-{}-{}",
        std::process::id(),
        now().as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("config.toml");
    std::fs::write(
        &path,
        "version = 1\n[settings]\ntrackpad_swipe_threshold = 6\n",
    )
    .unwrap();
    let saved =
        save_workspace_monitor_at(&path, WorkspaceId::TWO, &DisplaySelector::Secondary).unwrap();
    assert_eq!(saved.trackpad_swipe_threshold(), SwipeThreshold::SHORT);
    assert!(
        std::fs::read_to_string(&path)
            .unwrap()
            .contains("trackpad_swipe_threshold = 6")
    );
    drop(std::fs::remove_dir_all(dir));
}

#[test]
fn trackpad_swipe_suppress_scroll_defaults_true_and_parses_explicit_bool() {
    assert!(Config::default().trackpad_swipe_suppress_scroll());
    assert!(
        Config::parse("version = 1")
            .unwrap()
            .trackpad_swipe_suppress_scroll()
    );
    assert!(
        Config::parse("version = 1\n[settings]\ntrackpad_swipe_suppress_scroll = true\n")
            .unwrap()
            .trackpad_swipe_suppress_scroll()
    );
    assert!(
        !Config::parse("version = 1\n[settings]\ntrackpad_swipe_suppress_scroll = false\n")
            .unwrap()
            .trackpad_swipe_suppress_scroll()
    );
    assert!(
        Config::parse("version = 1\n[settings]\ntrackpad_swipe_suppress_scroll = \"no\"\n")
            .is_err()
    );
}
