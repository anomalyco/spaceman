//! #845: the desktop just left keeps its custom split when a mid-swipe cycle
//! saw its tiles beside the returning windows before the swipe's hold started.
//! Reported by @coygeek.
//!
//! #848: a second such cycle, while the previous slide still counts as just
//! settled, must not discard the layout the first one saved.
//!
//! #850: an unrelated app's unavailable observation during the first mixed
//! cycle must not skip that save.
//!
//! #851: the early cycle can instead see the departing tiles already off
//! screen, their apps not yet reported, before macOS reports the Space change.

use super::*;

#[test]
fn departing_split_seen_mid_swipe_beside_returning_windows_survives_revisit() {
    // #845: a mid-swipe cycle before the hold tiles the returning windows
    // beside the departing desktop's two tiles. The departing desktop's custom
    // split must still come back on its next visit.
    check_departing_split(3, 1);
}

#[test]
fn departing_split_survives_two_mixed_cycles_right_after_previous_slide() {
    // #848: both mixed cycles run while the previous slide still counts as
    // just settled; the second still sees the departing tiles on screen.
    check_departing_split(1, 2);
}

#[test]
fn departing_split_survives_mixed_cycles_on_either_side_of_settle_window() {
    // #848 controls: one mixed cycle right after the previous slide, and two
    // once that slide no longer counts as just settled.
    check_departing_split(1, 1);
    check_departing_split(3, 2);
}

#[test]
fn departing_split_survives_unrelated_unavailable_app_in_first_mixed_cycle() {
    // #850: the first mixed cycle also reports an app with no tile on either
    // desktop as unavailable, alone and followed by a complete mixed cycle.
    check_departing_split_with(3, 1, true, true);
    check_departing_split_with(3, 2, true, true);
}

#[test]
fn departing_split_survives_early_cycle_after_its_tiles_left_screen() {
    // #851: the early cycle sees only the arriving windows; the departing
    // tiles are already ordered out and their apps are not observed.
    check_departing_split_with(3, 1, false, false);
}

fn check_departing_split(seconds_before_swipe: u64, mixed_cycles: usize) {
    check_departing_split_with(seconds_before_swipe, mixed_cycles, false, true);
}

fn check_departing_split_with(
    seconds_before_swipe: u64,
    mixed_cycles: usize,
    first_unavailable: bool,
    departing_seen: bool,
) {
    let mut rig = setup_826();
    let displays = builtin_display();
    let cancelled = AtomicBool::new(false);
    let c2 = app_win(4, 302);
    rig.rt.backend.frames.insert(c2.clone(), FULL_RIGHT);
    rig.rt.backend.ordered_out.insert(c2.window_id);
    let to_second = |rig: &mut Rig826| {
        let (c1, c1_f, c2_f) = (
            rig.c1.clone(),
            rig.rt.backend.frames[&rig.c1],
            rig.rt.backend.frames[&c2],
        );
        transition_to_desktop(
            &mut rig.rt,
            &[rig.a1.clone(), rig.a2.clone(), rig.b1.clone()],
            Some(&c1),
            vec![
                app_obs("com.example.AppC", &c1.app, Some(&c1), &[(&c1, c1_f)]),
                app_obs("com.example.AppD", &c2.app, None, &[(&c2, c2_f)]),
            ],
            &[c1.clone(), c2.clone()],
            true,
        );
    };
    let settle = |rig: &mut Rig826| {
        for _ in 0..3 {
            rig.rt.backend.advance(Duration::from_secs(1));
            rig.rt.cycle(displays.clone(), &cancelled).unwrap();
        }
    };

    to_second(&mut rig);
    let resized = run_action(
        &mut rig.rt,
        WorkerAction::ResizeTo(crate::Axis::Horizontal, 1400),
    );
    assert_eq!(resized.failed, 0);
    for _ in 0..seconds_before_swipe {
        rig.rt.backend.advance(Duration::from_secs(1));
        rig.rt.cycle(displays.clone(), &cancelled).unwrap();
    }
    assert_eq!(rig.rt.space_slide_just_settled(), seconds_before_swipe < 2);
    let split = (rig.rt.backend.frames[&rig.c1], rig.rt.backend.frames[&c2]);
    assert_eq!((split.0.width, split.1.width), (1400, 656));

    for cycle in 0..mixed_cycles {
        if cycle > 0 {
            rig.rt.backend.advance(Duration::from_millis(100));
        }
        for win in [&rig.a1, &rig.a2, &rig.b1] {
            rig.rt.backend.ordered_out.remove(&win.window_id);
        }
        if !departing_seen {
            rig.rt.backend.ordered_out.insert(rig.c1.window_id);
            rig.rt.backend.ordered_out.insert(c2.window_id);
        }
        mid_swipe_cycle(
            &mut rig,
            &c2,
            split,
            first_unavailable && cycle == 0,
            departing_seen,
        );
    }

    let frames = &rig.rt.backend.frames;
    let returning = vec![
        app_obs(
            "com.example.AppA",
            &rig.a1.app,
            Some(&rig.a1),
            &[(&rig.a1, frames[&rig.a1]), (&rig.a2, frames[&rig.a2])],
        ),
        app_obs(
            "com.example.AppB",
            &rig.b1.app,
            None,
            &[(&rig.b1, frames[&rig.b1])],
        ),
    ];
    transition_to_desktop(
        &mut rig.rt,
        &[rig.c1.clone(), c2.clone()],
        Some(&rig.a1),
        returning,
        &[rig.a1.clone(), rig.a2.clone(), rig.b1.clone()],
        true,
    );
    assert_eq!(rig.rt.backend.frames[&rig.a1], UPPER_LEFT);
    assert_eq!(rig.rt.backend.frames[&rig.a2], LOWER_LEFT);
    assert_eq!(rig.rt.backend.frames[&rig.b1], FULL_RIGHT);
    settle(&mut rig);

    to_second(&mut rig);
    assert_eq!(
        (rig.rt.backend.frames[&rig.c1], rig.rt.backend.frames[&c2]),
        split
    );
}

fn mid_swipe_cycle(
    rig: &mut Rig826,
    c2: &crate::PhysicalWindowId,
    split: (crate::Rect, crate::Rect),
    unrelated_unavailable: bool,
    departing_seen: bool,
) {
    let displays = builtin_display();
    let cancelled = AtomicBool::new(false);
    let frames = &rig.rt.backend.frames;
    let mut applications = vec![
        app_obs(
            "com.example.AppA",
            &rig.a1.app,
            None,
            &[(&rig.a1, frames[&rig.a1]), (&rig.a2, frames[&rig.a2])],
        ),
        app_obs(
            "com.example.AppB",
            &rig.b1.app,
            None,
            &[(&rig.b1, frames[&rig.b1])],
        ),
    ];
    if departing_seen {
        applications.extend([
            app_obs(
                "com.example.AppC",
                &rig.c1.app,
                Some(&rig.c1),
                &[(&rig.c1, split.0)],
            ),
            app_obs("com.example.AppD", &c2.app, None, &[(c2, split.1)]),
        ]);
    }
    if unrelated_unavailable {
        applications.push(crate::AppObservation::Unavailable {
            app: app_win(5, 501).app,
            error: "AXWindows timed out".into(),
        });
    }
    rig.rt.backend.observation = Some(observe(applications));
    let mid_swipe = rig.rt.cycle(displays, &cancelled).unwrap();
    assert!(mid_swipe.space_hold_until.is_none());
}
