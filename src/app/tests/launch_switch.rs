use super::super::switching::{LAUNCH_DEBOUNCE, LAUNCH_ROUTE_TIMEOUT};
use super::*;

fn press(runtime: &mut WorkspaceRuntime<FakeBackend>, action: WorkerAction) -> CycleStatus {
    let cancelled = AtomicBool::new(false);
    let Some(WorkerResult::Status { result, .. }) =
        runtime.execute(WorkerCommand::Action(action, outputs()), &cancelled)
    else {
        panic!("an action reports status");
    };
    result.unwrap()
}

fn observe_cycle(runtime: &mut WorkspaceRuntime<FakeBackend>) -> CycleStatus {
    let cancelled = AtomicBool::new(false);
    runtime.cycle(outputs(), &cancelled).unwrap()
}

fn launch_calls(runtime: &WorkspaceRuntime<FakeBackend>) -> Vec<String> {
    runtime
        .backend
        .calls
        .iter()
        .filter_map(|call| match call {
            BackendCall::LaunchApplication(bundle_id) => Some(bundle_id.clone()),
            _ => None,
        })
        .collect()
}

fn app_window(pid: i32, window_id: u32) -> crate::PhysicalWindowId {
    crate::PhysicalWindowId {
        app: AppInstanceId {
            pid,
            launched_at: pid as u64,
        },
        window_id,
    }
}

#[test]
fn switch_launches_closed_app_debounces_repeats_and_routes_arriving_window() {
    let config = Config::parse(
        r#"
version = 1
[[workspaces]]
workspace = 2
launch = "com.tinyspeck.slackmacgap"
"#,
    )
    .unwrap();
    let mut rt = runtime_with_config(FakeBackend::default(), config);
    let two = WorkspaceId::TWO;

    // First press switches to workspace 2 immediately and launches Slack once.
    press(&mut rt, WorkerAction::SwitchWorkspace(two));
    assert_eq!(rt.workspaces.active_for(&DisplaySelector::Main), Some(two));
    assert_eq!(launch_calls(&rt), vec!["com.tinyspeck.slackmacgap"]);

    // Rapid repeat presses within LAUNCH_DEBOUNCE do not re-spawn open(1).
    rt.backend.advance(Duration::from_millis(400));
    press(&mut rt, WorkerAction::SwitchWorkspace(two));
    assert_eq!(launch_calls(&rt), vec!["com.tinyspeck.slackmacgap"]);

    // Even if the user switches back to workspace 1 before Slack finishes starting,
    // the arriving initial window routes onto workspace 2 without a [[rules]] entry.
    press(&mut rt, WorkerAction::SwitchWorkspace(WorkspaceId::ONE));
    let slack = app_window(42, 200);
    let slack_frame = frame(80);
    rt.backend.frames.insert(slack.clone(), slack_frame);
    rt.backend.server_frames.insert(slack.clone(), slack_frame);
    rt.backend.observation = Some(observation_for(
        "com.tinyspeck.slackmacgap",
        &slack,
        slack_frame,
    ));
    observe_cycle(&mut rt);
    assert_eq!(rt.workspaces.workspace_of(&slack), Some(two));
    assert!(rt.parked.contains_key(&slack));

    // A second Slack window opened later adopts on the active workspace (1), not 2.
    let slack_second = app_window(42, 201);
    let second_frame = frame(240);
    rt.backend.frames.insert(slack_second.clone(), second_frame);
    rt.backend
        .server_frames
        .insert(slack_second.clone(), second_frame);
    rt.backend.observation = Some(observation_for_windows(
        "com.tinyspeck.slackmacgap",
        &slack_second,
        &[(slack_second.clone(), second_frame)],
    ));
    observe_cycle(&mut rt);
    assert_eq!(
        rt.workspaces.workspace_of(&slack_second),
        Some(WorkspaceId::ONE)
    );
}

#[test]
fn switch_focuses_live_app_on_target_workspace_without_launching_and_still_cycles_on_repeat() {
    let config = Config::parse(
        r#"
version = 1
[[workspaces]]
workspace = 2
launch = "com.tinyspeck.slackmacgap"
"#,
    )
    .unwrap();
    let editor_on_one = app_window(10, 10);
    let notes_on_two = app_window(20, 20);
    let slack_on_two = app_window(30, 30);
    let mut backend = FakeBackend {
        focused: Some(editor_on_one.clone()),
        frontmost: Some(editor_on_one.app.clone()),
        ..FakeBackend::default()
    };
    for (idx, win) in [&editor_on_one, &notes_on_two, &slack_on_two]
        .into_iter()
        .enumerate()
    {
        let rect = frame(40 + idx as i32 * 250);
        backend.frames.insert(win.clone(), rect);
        backend.server_frames.insert(win.clone(), rect);
    }
    let mut rt = runtime_with_config(backend, config);
    rt.memory
        .bundles
        .insert(editor_on_one.app.clone(), "com.apple.dt.Xcode".into());
    rt.memory
        .bundles
        .insert(notes_on_two.app.clone(), "com.apple.Notes".into());
    rt.memory
        .bundles
        .insert(slack_on_two.app.clone(), "com.tinyspeck.slackmacgap".into());
    bind(&mut rt, WorkspaceId::ONE, &editor_on_one);
    bind(&mut rt, WorkspaceId::TWO, &notes_on_two);
    bind(&mut rt, WorkspaceId::TWO, &slack_on_two);
    // Even though Notes was remembered last on workspace 2, switching to 2
    // focuses workspace 2's configured launch app (Slack) without launching.
    rt.workspaces
        .remember_focus(WorkspaceId::TWO, &notes_on_two);

    press(&mut rt, WorkerAction::SwitchWorkspace(WorkspaceId::TWO));
    assert!(launch_calls(&rt).is_empty());
    assert_eq!(rt.backend.focused, Some(slack_on_two.clone()));

    // Pressing Option+2 again while already focused on workspace 2 still cycles tiles.
    press(&mut rt, WorkerAction::SwitchWorkspace(WorkspaceId::TWO));
    assert!(launch_calls(&rt).is_empty());
    assert_eq!(rt.backend.focused, Some(notes_on_two));
}

#[test]
fn switch_does_not_launch_or_steal_when_app_is_already_open_on_another_workspace() {
    let config = Config::parse(
        r#"
version = 1
[[workspaces]]
workspace = 2
launch = "com.tinyspeck.slackmacgap"
"#,
    )
    .unwrap();
    let slack_on_three = app_window(30, 30);
    let mut backend = FakeBackend::default();
    backend.frames.insert(slack_on_three.clone(), frame(60));
    backend
        .server_frames
        .insert(slack_on_three.clone(), frame(60));
    let mut rt = runtime_with_config(backend, config);
    rt.memory.bundles.insert(
        slack_on_three.app.clone(),
        "com.tinyspeck.slackmacgap".into(),
    );
    bind(&mut rt, WorkspaceId::THREE, &slack_on_three);

    press(&mut rt, WorkerAction::SwitchWorkspace(WorkspaceId::TWO));
    assert_eq!(
        rt.workspaces.active_for(&DisplaySelector::Main),
        Some(WorkspaceId::TWO)
    );
    assert!(launch_calls(&rt).is_empty());
    assert_eq!(
        rt.workspaces.workspace_of(&slack_on_three),
        Some(WorkspaceId::THREE)
    );
}

#[test]
fn named_workspace_enabled_solely_by_launch_switches_relaunches_after_debounce_and_beats_recall() {
    let m = WorkspaceId::named('M').unwrap();
    let config = Config::parse(
        r#"
version = 1
[[workspaces]]
workspace = "M"
launch = "com.apple.Music"
"#,
    )
    .unwrap();
    let mut rt = runtime_with_config(FakeBackend::default(), config);
    assert!(rt.workspaces.is_enabled(m));

    // Seed window memory on workspace 3 during the startup recall window to ensure
    // a workspace-triggered launch routes to M rather than recalling workspace 3.
    let mut memory = crate::window_memory::WindowMemory::default();
    memory.record(
        "com.apple.Music",
        vec![crate::window_memory::RememberedWindow {
            workspace: WorkspaceId::THREE,
            frame: frame(100),
            floating: false,
            title: None,
            document: None,
        }],
        1,
    );
    rt.memory.memory = memory;

    press(&mut rt, WorkerAction::SwitchWorkspace(m));
    assert_eq!(launch_calls(&rt), vec!["com.apple.Music"]);

    // After LAUNCH_DEBOUNCE elapses while still closed, pressing again retries.
    rt.backend.advance(LAUNCH_DEBOUNCE);
    press(&mut rt, WorkerAction::SwitchWorkspace(m));
    assert_eq!(
        launch_calls(&rt),
        vec!["com.apple.Music", "com.apple.Music"]
    );

    // Switch back to 1; Music opens within LAUNCH_ROUTE_TIMEOUT and lands on M, not 3.
    press(&mut rt, WorkerAction::SwitchWorkspace(WorkspaceId::ONE));
    let music = app_window(77, 700);
    let music_frame = frame(100);
    rt.backend.frames.insert(music.clone(), music_frame);
    rt.backend.server_frames.insert(music.clone(), music_frame);
    rt.backend.observation = Some(observation_for("com.apple.Music", &music, music_frame));
    observe_cycle(&mut rt);
    assert_eq!(rt.workspaces.workspace_of(&music), Some(m));

    // Past LAUNCH_ROUTE_TIMEOUT, stale pending entries expire cleanly.
    rt.backend.advance(LAUNCH_ROUTE_TIMEOUT);
    observe_cycle(&mut rt);
    assert!(rt.pending_launch_workspace("com.apple.Music").is_none());
}
