//! #1098: closing the only window on a workspace left the keyboard in a window parked on a
//! hidden one. An app that quits with its last window makes macOS activate another app, which
//! focus follow also switched to. Reported by @gshahbazian.

use super::super::*;

const PARKED_APP: i32 = 3;

fn win(pid: i32, id: u32) -> crate::PhysicalWindowId {
    crate::PhysicalWindowId {
        app: AppInstanceId {
            pid,
            launched_at: 1,
        },
        window_id: id,
    }
}

fn observe(windows: &[&crate::PhysicalWindowId]) -> crate::NativeObservation {
    let mut observation = observation(&win(99, 99), frame(0));
    observation.applications = windows
        .iter()
        .flat_map(|window| {
            observation_for(
                &format!("com.example.App{}", window.app.pid),
                window,
                frame(0),
            )
            .applications
        })
        .collect();
    observation
}

fn cycle(rt: &mut WorkspaceRuntime<FakeBackend>) {
    rt.cycle(outputs(), &AtomicBool::new(false)).unwrap();
}

fn report(rt: &mut WorkspaceRuntime<FakeBackend>, window: &crate::PhysicalWindowId) {
    rt.backend.focused = Some(window.clone());
    rt.backend.frontmost = Some(window.app.clone());
}

fn last_input(rt: &mut WorkspaceRuntime<FakeBackend>, seconds_ago: f64) {
    rt.backend.recent_input = Some(macos::RecentInput {
        key_down: seconds_ago,
        mouse_down: 60.0,
        modifiers_changed: seconds_ago,
        command_held: false,
    });
}

fn desktop_focuses(rt: &WorkspaceRuntime<FakeBackend>) -> Vec<&crate::PhysicalWindowId> {
    rt.backend
        .calls
        .iter()
        .filter_map(|call| match call {
            BackendCall::FocusDesktop(holder) => Some(holder),
            _ => None,
        })
        .collect()
}

fn shows(rt: &WorkspaceRuntime<FakeBackend>, number: u8) -> bool {
    rt.is_visible(WorkspaceId::new(number).unwrap(), &outputs())
}

/// `closing` focused on workspace 1 (beside `neighbor`, if any), `parked` hidden on workspace 2.
fn rig(
    closing: &crate::PhysicalWindowId,
    neighbor: Option<&crate::PhysicalWindowId>,
    parked: &crate::PhysicalWindowId,
) -> WorkspaceRuntime<FakeBackend> {
    let shown: Vec<_> = std::iter::once(closing).chain(neighbor).collect();
    let mut backend = FakeBackend {
        observation: Some(observe(&shown)),
        ..FakeBackend::default()
    };
    backend
        .frames
        .insert(parked.clone(), main_parked_frame(frame(50)));
    for window in &shown {
        backend.frames.insert((*window).clone(), frame(50));
    }
    let mut rt = runtime_with_parked(backend, [(parked.clone(), frame(50))]);
    for window in &shown {
        bind(&mut rt, WorkspaceId::ONE, window);
    }
    bind(&mut rt, WorkspaceId::new(2).unwrap(), parked);
    report(&mut rt, closing);
    last_input(&mut rt, 60.0);
    cycle(&mut rt);
    assert!(shows(&rt, 1));
    rt
}

/// `closing` closes on a key press 50 ms ago; its app quits with it unless `app_runs`.
fn close(
    rt: &mut WorkspaceRuntime<FakeBackend>,
    closing: &crate::PhysicalWindowId,
    app_runs: bool,
) {
    rt.backend.advance(Duration::from_secs(5));
    last_input(rt, 0.05);
    rt.backend.frames.remove(closing);
    let mut running: HashSet<_> = rt.backend.frames.keys().map(|w| w.app.clone()).collect();
    if app_runs {
        running.insert(closing.app.clone());
    }
    rt.backend.running_apps = Some(running);
    if let Some(observation) = &mut rt.backend.observation {
        observation
            .applications
            .retain(|app| app.app_id() != &closing.app);
    }
}

#[test]
fn quitting_with_the_last_window_gives_the_keyboard_to_the_desktop() {
    let (closing, parked) = (win(1, 10), win(PARKED_APP, 30));
    let mut rt = rig(&closing, None, &parked);
    close(&mut rt, &closing, false);
    report(&mut rt, &parked);

    cycle(&mut rt);
    cycle(&mut rt);
    assert!(shows(&rt, 1));
    assert!(rt.parked.contains_key(&parked));
    assert_eq!(desktop_focuses(&rt), [&parked]);

    // The desktop has focus; choosing the hidden window later still shows it.
    rt.backend.focused = None;
    rt.backend.frontmost = Some(win(9, 0).app);
    rt.backend.focus_on_desktop = true;
    cycle(&mut rt);
    assert!(shows(&rt, 1));
    rt.backend.focus_on_desktop = false;
    report(&mut rt, &parked);
    cycle(&mut rt);
    assert!(shows(&rt, 2));
}

#[test]
fn a_hidden_window_reported_only_after_its_app_activates_is_held_too() {
    let (closing, parked) = (win(1, 10), win(PARKED_APP, 30));
    let mut rt = rig(&closing, None, &parked);
    close(&mut rt, &closing, false);
    rt.backend.focused = None;
    // The app is still in front for a moment, then the next one is, then its window.
    cycle(&mut rt);
    rt.backend.advance(Duration::from_millis(50));
    last_input(&mut rt, 0.1);
    rt.backend.frontmost = Some(parked.app.clone());
    cycle(&mut rt);
    assert!(shows(&rt, 1));
    assert!(desktop_focuses(&rt).is_empty());
    report(&mut rt, &parked);
    cycle(&mut rt);
    assert!(shows(&rt, 1));
    assert_eq!(desktop_focuses(&rt), [&parked]);
}

#[test]
fn quitting_beside_another_window_focuses_it() {
    let (closing, neighbor, parked) = (win(1, 10), win(2, 20), win(PARKED_APP, 30));
    let mut rt = rig(&closing, Some(&neighbor), &parked);
    close(&mut rt, &closing, false);
    report(&mut rt, &parked);
    cycle(&mut rt);
    assert!(shows(&rt, 1));
    assert_eq!(rt.backend.focused.as_ref(), Some(&neighbor));
    assert!(desktop_focuses(&rt).is_empty());
}

#[test]
fn closing_the_last_window_beside_a_hidden_sibling_gives_the_keyboard_to_the_desktop() {
    let (closing, parked) = (win(1, 10), win(1, 11));
    let mut rt = rig(&closing, None, &parked);
    close(&mut rt, &closing, true);
    report(&mut rt, &parked);
    cycle(&mut rt);
    assert!(shows(&rt, 1));
    assert_eq!(desktop_focuses(&rt), [&parked]);
}

/// A click or key press after the close, or an app that is still running (a launcher that
/// closed its own window), means the user chose the app in front.
#[test]
fn an_app_the_user_chose_after_a_close_is_followed() {
    for app_runs in [false, true] {
        let (closing, parked) = (win(1, 10), win(PARKED_APP, 30));
        let mut rt = rig(&closing, None, &parked);
        close(&mut rt, &closing, app_runs);
        if !app_runs {
            rt.backend.focused = None;
            cycle(&mut rt);
            rt.backend.advance(Duration::from_secs(1));
            last_input(&mut rt, 0.05);
        }
        report(&mut rt, &parked);
        cycle(&mut rt);
        assert!(shows(&rt, 2), "app_runs: {app_runs}");
        assert!(desktop_focuses(&rt).is_empty());
    }
}
