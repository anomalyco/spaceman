//! Regression tests for display-change re-park backoff when a parked window is
//! unreachable via Accessibility (for example, on another macOS Space) (#968).

use super::super::*;

fn setup() -> (
    WorkspaceRuntime<FakeBackend>,
    crate::PhysicalWindowId,
    macos::DisplayOutputs,
    macos::DisplayOutputs,
) {
    let win = window(10);
    let saved = frame(100);
    let both = outputs();
    let main_only = macos::DisplayOutputs::new(vec![both.main().clone()]).unwrap();
    let mut backend = FakeBackend::default();
    backend
        .server_frames
        .insert(win.clone(), main_parked_frame(saved));
    let mut rt = runtime_with_parked(backend, [(win.clone(), saved)]);
    bind(&mut rt, WorkspaceId::TWO, &win);
    rt.note_outputs(&both);
    (rt, win, both, main_only)
}

#[test]
fn an_unreachable_window_backs_off_after_a_display_change() {
    let (mut rt, win, _both, main_only) = setup();

    for _ in 0..120 {
        rt.follow_displays(&main_only);
        rt.backend.advance(Duration::from_millis(500));
    }

    assert!(
        rt.backend.parked_writes.len() <= 9,
        "expected backoff to cap re-park writes, got {}",
        rt.backend.parked_writes.len()
    );
    assert!(rt.parked.awaits_display(&win));
    assert!(rt.parked.contains_key(&win));
}

#[test]
fn a_window_reachable_again_is_reparked_and_starts_over() {
    let (mut rt, win, both, main_only) = setup();

    for _ in 0..20 {
        rt.follow_displays(&main_only);
        rt.backend.advance(Duration::from_millis(500));
    }
    let writes = rt.backend.parked_writes.len();
    assert!(!rt.displays.unreachable_is_empty());

    rt.backend.space_changed_at = Some(rt.backend.now());
    rt.backend
        .frames
        .insert(win.clone(), main_parked_frame(frame(100)));
    rt.follow_displays(&main_only);
    assert_eq!(rt.backend.parked_writes.len(), writes + 1);
    assert!(!rt.parked.awaits_display(&win));
    assert!(rt.displays.unreachable_is_empty());

    // Advance past space_changed_at so the next display change tests fresh backoff.
    rt.backend.advance(Duration::from_millis(500));
    rt.backend.frames.remove(&win);
    rt.follow_displays(&both);
    rt.backend.advance(Duration::from_millis(500));
    rt.follow_displays(&both);
    assert_eq!(rt.backend.parked_writes.len(), writes + 3);
}

#[test]
fn a_space_gesture_and_non_gone_outcome_clear_repark_backoff() {
    let (mut rt, win, _both, main_only) = setup();

    for _ in 0..20 {
        rt.follow_displays(&main_only);
        rt.backend.advance(Duration::from_millis(500));
    }
    let writes = rt.backend.parked_writes.len();

    rt.backend.space_gesture_at = Some(rt.backend.now());
    rt.backend.advance(Duration::from_millis(50));
    rt.follow_displays(&main_only);
    assert_eq!(rt.backend.parked_writes.len(), writes + 1);
    assert!(!rt.displays.unreachable_is_empty());

    rt.backend.advance(Duration::from_millis(500));
    rt.backend.position_outcome = Some(macos::ApplyOutcome::Unavailable);
    rt.follow_displays(&main_only);
    assert_eq!(rt.backend.parked_writes.len(), writes + 2);
    assert!(rt.displays.unreachable_is_empty());
    assert!(rt.parked.awaits_display(&win));
}
