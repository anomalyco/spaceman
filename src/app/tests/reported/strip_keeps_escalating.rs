//! #1056: iPhone Mirroring undoes every park but leaves only a corner strip on screen. Its
//! center is on no display, so there is no workspace to re-home it to, and the re-park
//! escalation was logged again every cycle.

use super::super::*;

#[test]
fn a_window_that_keeps_a_strip_on_screen_stays_parked_after_one_escalation() {
    let main = outputs().main().clone();
    let display = macos::DisplayOutputs::new(vec![main.clone()]).unwrap();
    let clamped = window(11);
    let hidden = WorkspaceId::new(2).unwrap();
    let strip = crate::Rect {
        x: main.frame.x + main.frame.width - 18,
        y: main.frame.y + main.frame.height - 78,
        ..frame(400)
    };
    let mut backend = FakeBackend {
        // The app undoes every position write.
        frozen_server_frames: true,
        ..FakeBackend::default()
    };
    backend.frames.insert(clamped.clone(), strip);
    backend.server_frames.insert(clamped.clone(), strip);
    let mut runtime = runtime(backend);
    bind(&mut runtime, hidden, &clamped);
    runtime.parked.insert(clamped.clone(), frame(400), None);

    for _ in 0..REPARK_ATTEMPT_LIMIT + 3 {
        let server_frames = runtime.backend.window_server_frames().unwrap();
        let visible = runtime.visible_workspaces(&display);
        runtime.park_inactive(
            &display,
            &visible,
            &server_frames,
            &AtomicBool::new(false),
            &mut 0,
        );
        // The settle grace would otherwise defer the next attempt.
        runtime.backend.advance(Duration::from_secs(3));
    }

    assert_eq!(runtime.parked.get(&clamped), Some(&frame(400)));
    assert_eq!(runtime.workspaces.workspace_of(&clamped), Some(hidden));
    // One past the limit: re-parking stopped and the escalation was noted.
    assert_eq!(runtime.parked.reparks(&clamped), REPARK_ATTEMPT_LIMIT + 1);
}
