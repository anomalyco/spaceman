//! #862: a Control+arrow return brings the exact same windows on screen
//! moments before macOS reports the Space change, more than the arrival window
//! after the previous slide. The cycle that sees them then must keep the saved
//! layout for the pass after the report, so the tiles never swap sides.
//! Reported by @coygeek.

use super::*;

#[test]
fn keyboard_return_seen_before_report_keeps_tile_order() {
    let mut rig = setup_826();
    let displays = builtin_display();
    let cancelled = AtomicBool::new(false);
    let layout = rig.rt.workspaces.engine(WorkspaceId::ONE).layout().clone();

    swipe_to_c1(&mut rig, false);
    assert_eq!(rig.rt.backend.frames[&rig.c1], BUILTIN);
    for _ in 0..3 {
        rig.rt.backend.advance(Duration::from_secs(1));
        rig.rt.cycle(displays.clone(), &cancelled).unwrap();
    }
    assert!(!rig.rt.space_slide_just_settled());

    // The returning desktop is already on screen; macOS has not reported it.
    rig.rt.backend.ordered_out.insert(rig.c1.window_id);
    for win in [&rig.a1, &rig.a2, &rig.b1] {
        rig.rt.backend.ordered_out.remove(&win.window_id);
    }
    rig.rt.backend.focused = Some(rig.a1.clone());
    rig.rt.backend.frontmost = Some(rig.a1.app.clone());
    let frames = &rig.rt.backend.frames;
    rig.rt.backend.observation = Some(observe(vec![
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
        app_obs("com.example.AppC", &rig.c1.app, None, &[]),
    ]));
    let early = rig.rt.cycle(displays.clone(), &cancelled).unwrap();
    assert!(early.space_hold_until.is_none());
    rig.rt.backend.advance(Duration::from_millis(84));

    swipe_back_all(&mut rig, false);
    for _ in 0..3 {
        rig.rt.backend.advance(Duration::from_secs(1));
        rig.rt.cycle(displays.clone(), &cancelled).unwrap();
    }

    assert_eq!(rig.rt.backend.frames[&rig.a1], UPPER_LEFT);
    assert_eq!(rig.rt.backend.frames[&rig.a2], LOWER_LEFT);
    assert_eq!(rig.rt.backend.frames[&rig.b1], FULL_RIGHT);
    assert_eq!(rig.rt.workspaces.engine(WorkspaceId::ONE).layout(), &layout);
}
