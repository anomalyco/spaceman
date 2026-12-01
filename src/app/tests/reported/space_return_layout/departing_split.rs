//! #845: the desktop just left keeps its custom split when a mid-swipe cycle
//! saw its tiles beside the returning windows before the swipe's hold started.
//! Reported by @coygeek.

use super::*;

#[test]
fn departing_split_seen_mid_swipe_beside_returning_windows_survives_revisit() {
    // #845: a mid-swipe cycle before the hold tiles the returning windows
    // beside the departing desktop's two tiles. The departing desktop's custom
    // split must still come back on its next visit.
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
    settle(&mut rig);
    let split = (rig.rt.backend.frames[&rig.c1], rig.rt.backend.frames[&c2]);
    assert_eq!((split.0.width, split.1.width), (1400, 656));

    for win in [&rig.a1, &rig.a2, &rig.b1] {
        rig.rt.backend.ordered_out.remove(&win.window_id);
    }
    let frames = &rig.rt.backend.frames;
    rig.rt.backend.observation = Some(observe(vec![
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
        app_obs(
            "com.example.AppC",
            &rig.c1.app,
            Some(&rig.c1),
            &[(&rig.c1, split.0)],
        ),
        app_obs("com.example.AppD", &c2.app, None, &[(&c2, split.1)]),
    ]));
    let mid_swipe = rig.rt.cycle(displays.clone(), &cancelled).unwrap();
    assert!(mid_swipe.space_hold_until.is_none());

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
