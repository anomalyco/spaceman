//! Issue #824 Part B (`[settings] per_display_workspaces = true`): independent workspaces `1–10`
//! on each connected display, scoped switching/moving/routing, HUD/menu display, cross-display
//! workspace moves (`⌥⇧Tab`), and clean recovery on secondary display disconnect.

use super::*;

fn ws(n: u8) -> WorkspaceId {
    WorkspaceId::new(n).unwrap()
}

fn sec_ws(n: u8) -> WorkspaceId {
    WorkspaceId::for_pool(1, n).unwrap()
}

fn per_display_config(extra: &str) -> Config {
    Config::parse(&format!(
        "version = 1\n[settings]\nper_display_workspaces = true\n{extra}"
    ))
    .unwrap()
}

fn act(
    rt: &mut WorkspaceRuntime<FakeBackend>,
    outputs: macos::DisplayOutputs,
    action: WorkerAction,
) -> CycleStatus {
    let Some(WorkerResult::Status { result, .. }) = rt.execute(
        WorkerCommand::Action(action, outputs),
        &AtomicBool::new(false),
    ) else {
        panic!("missing worker status");
    };
    result.unwrap()
}

#[test]
fn each_display_gets_independent_workspaces_one_through_ten() {
    let main_win = window(10);
    let sec_win = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 2,
            launched_at: 1,
        },
        window_id: 20,
    };
    let mut backend = FakeBackend {
        focused: Some(main_win.clone()),
        frontmost: Some(main_win.app.clone()),
        ..FakeBackend::default()
    };
    backend.frames.insert(main_win.clone(), frame(50));
    backend.frames.insert(sec_win.clone(), frame(1050));
    let mut rt = runtime_with_config(backend, per_display_config(""));
    rt.backend.observation = Some(crate::NativeObservation {
        cycle: 0,
        mouse_down: false,
        applications: vec![
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: main_win.app.clone(),
                    bundle_id: "com.example.Main".into(),
                },
                focused: Some(main_win.clone()),
                windows: vec![crate::ObservedWindow {
                    id: main_win.clone(),
                    frame: frame(50),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: sec_win.app.clone(),
                    bundle_id: "com.example.Sec".into(),
                },
                focused: None,
                windows: vec![crate::ObservedWindow {
                    id: sec_win.clone(),
                    frame: frame(1050),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
        ],
    });
    let status = act(&mut rt, outputs(), WorkerAction::Retile);

    // Both displays start on their own Workspace "1".
    assert_eq!(rt.workspaces.workspace_of(&main_win), Some(ws(1)));
    assert_eq!(rt.workspaces.workspace_of(&sec_win), Some(sec_ws(1)));
    assert_eq!(status.active, vec![ws(1), sec_ws(1)]);
    assert_eq!(
        status
            .layouts
            .iter()
            .map(|l| l.workspace.as_str())
            .collect::<Vec<_>>(),
        vec!["1", "1"]
    );
    assert_eq!(status.menu.len(), 2);
    assert_eq!(status.menu[0].workspaces[0].workspace.to_string(), "1");
    assert_eq!(status.menu[1].workspaces[0].workspace.to_string(), "1");
    assert_ne!(
        status.menu[0].workspaces[0].workspace.index(),
        status.menu[1].workspaces[0].workspace.index(),
        "menu tags remain distinct per display"
    );

    // Pressing ⌥2 while focused on Main switches Main to 2; Secondary stays on its 1.
    let s1 = act(&mut rt, outputs(), WorkerAction::SwitchWorkspace(ws(2)));
    assert_eq!(s1.active, vec![ws(2), sec_ws(1)]);
    assert!(rt.parked.contains_key(&main_win));
    assert!(!rt.parked.contains_key(&sec_win));

    // Focus right onto Secondary's window, then press ⌥2: Secondary switches to its 2 while Main stays on 2!
    act(&mut rt, outputs(), WorkerAction::Focus(Direction::Right));
    assert_eq!(rt.backend.focused, Some(sec_win.clone()));
    let s2 = act(&mut rt, outputs(), WorkerAction::SwitchWorkspace(ws(2)));
    assert_eq!(s2.active, vec![ws(2), sec_ws(2)]);
    assert!(rt.parked.contains_key(&sec_win));

    // Secondary's empty Workspace 2 holds focus intent: pressing ⌥1 switches Secondary back to 1!
    let s3 = act(&mut rt, outputs(), WorkerAction::SwitchWorkspace(ws(1)));
    assert_eq!(s3.active, vec![ws(2), sec_ws(1)]);
    assert!(!rt.parked.contains_key(&sec_win));

    // Clicking Main's Workspace 1 directly in the HUD / status menu (SelectWorkspace(ws(1)))
    // switches Main even while keyboard focus is on Secondary!
    let s4 = act(&mut rt, outputs(), WorkerAction::SelectWorkspace(ws(1)));
    assert_eq!(s4.active, vec![ws(1), sec_ws(1)]);
    assert!(!rt.parked.contains_key(&main_win));
}

#[test]
fn move_focused_and_move_workspace_to_display_work_in_per_display_mode() {
    let main_win = window(10);
    let sec_win = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 2,
            launched_at: 1,
        },
        window_id: 20,
    };
    let mut backend = FakeBackend {
        focused: Some(sec_win.clone()),
        frontmost: Some(sec_win.app.clone()),
        ..FakeBackend::default()
    };
    backend.frames.insert(main_win.clone(), frame(50));
    backend.frames.insert(sec_win.clone(), frame(1050));
    let mut rt = runtime_with_config(backend, per_display_config(""));
    rt.note_outputs(&outputs());
    bind(&mut rt, ws(1), &main_win);
    bind(&mut rt, sec_ws(1), &sec_win);

    // Focused on Secondary: ⌥⇧7 (MoveFocusedFollow(7)) moves sec_win to Secondary's 7, not Main's 7!
    let moved = act(&mut rt, outputs(), WorkerAction::MoveFocusedFollow(ws(7)));
    assert_eq!(rt.workspaces.workspace_of(&sec_win), Some(sec_ws(7)));
    assert_eq!(moved.active, vec![ws(1), sec_ws(7)]);

    rt.backend.parked_writes.clear();
    // ⌥⇧Tab (MoveWorkspaceToDisplay(Next)) switches Main to 7 first and moves sec_win directly
    // on-screen without park/unpark thrash or writing [[workspaces]] overrides into config.toml!
    let across = act(
        &mut rt,
        outputs(),
        WorkerAction::MoveWorkspaceToDisplay(DisplayTarget::Next),
    );
    assert_eq!(rt.workspaces.workspace_of(&sec_win), Some(ws(7)));
    assert_eq!(across.active, vec![ws(7), sec_ws(7)]);
    assert!(
        !rt.backend.parked_writes.contains(&sec_win),
        "moved window moved on-screen without park/unpark thrash"
    );
    assert!(rt.backend.persisted_monitors.is_empty());
}

#[test]
fn route_rules_target_focused_display_workspace_in_per_display_mode() {
    let main_win = window(10);
    let routed_win = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 3,
            launched_at: 1,
        },
        window_id: 30,
    };
    let mut backend = FakeBackend {
        focused: Some(main_win.clone()),
        frontmost: Some(main_win.app.clone()),
        ..FakeBackend::default()
    };
    backend.frames.insert(main_win.clone(), frame(50));
    let config = per_display_config(
        "[[rules]]\nbundle_id = \"com.example.Routed\"\naction = \"route\"\nworkspace = 3\n",
    );
    let mut rt = runtime_with_config(backend, config);
    rt.note_outputs(&outputs());
    bind(&mut rt, ws(1), &main_win);

    // Focus empty Secondary via ⌥L, then open com.example.Routed (even with frame on Main):
    // route workspace = 3 resolves to Secondary's Workspace 3!
    act(&mut rt, outputs(), WorkerAction::Focus(Direction::Right));
    assert_eq!(rt.focus.history().current, Some(sec_ws(1)));

    rt.backend.frames.insert(routed_win.clone(), frame(100));
    rt.backend.observation = Some(crate::NativeObservation {
        cycle: 0,
        mouse_down: false,
        applications: vec![
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: main_win.app.clone(),
                    bundle_id: "com.example.Main".into(),
                },
                focused: Some(main_win.clone()),
                windows: vec![crate::ObservedWindow {
                    id: main_win.clone(),
                    frame: frame(50),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: routed_win.app.clone(),
                    bundle_id: "com.example.Routed".into(),
                },
                focused: None,
                windows: vec![crate::ObservedWindow {
                    id: routed_win.clone(),
                    frame: frame(100),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
        ],
    });
    act(&mut rt, outputs(), WorkerAction::Retile);

    assert_eq!(rt.workspaces.workspace_of(&routed_win), Some(sec_ws(3)));
    assert!(rt.parked.contains_key(&routed_win));
}

#[test]
fn disconnecting_secondary_display_rehomes_visible_and_parked_windows_onto_main() {
    let main_win = window(10);
    let sec_vis = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 2,
            launched_at: 1,
        },
        window_id: 20,
    };
    let sec_hidden = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 3,
            launched_at: 1,
        },
        window_id: 30,
    };
    let mut backend = FakeBackend {
        focused: Some(main_win.clone()),
        frontmost: Some(main_win.app.clone()),
        ..FakeBackend::default()
    };
    backend.frames.insert(main_win.clone(), frame(50));
    backend.frames.insert(sec_vis.clone(), frame(1050));
    backend.frames.insert(sec_hidden.clone(), frame(1100));
    let mut rt = runtime_with_config(backend, per_display_config(""));
    rt.note_outputs(&outputs());
    bind(&mut rt, ws(1), &main_win);
    bind(&mut rt, sec_ws(1), &sec_vis);
    bind(&mut rt, sec_ws(2), &sec_hidden);

    // Park sec_hidden onto Secondary's Workspace 2.
    rt.backend.observation = Some(crate::NativeObservation {
        cycle: 0,
        mouse_down: false,
        applications: vec![
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: main_win.app.clone(),
                    bundle_id: "com.example.Main".into(),
                },
                focused: Some(main_win.clone()),
                windows: vec![crate::ObservedWindow {
                    id: main_win.clone(),
                    frame: frame(50),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: sec_vis.app.clone(),
                    bundle_id: "com.example.SecVis".into(),
                },
                focused: None,
                windows: vec![crate::ObservedWindow {
                    id: sec_vis.clone(),
                    frame: frame(1050),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: sec_hidden.app.clone(),
                    bundle_id: "com.example.SecHidden".into(),
                },
                focused: None,
                windows: Vec::new(),
            },
        ],
    });
    act(&mut rt, outputs(), WorkerAction::Retile);
    assert!(rt.parked.contains_key(&sec_hidden));

    // Unplug Secondary: only Main remains.
    let single = macos::DisplayOutputs::new(vec![outputs().main().clone()]).unwrap();
    rt.backend.observation = Some(crate::NativeObservation {
        cycle: 0,
        mouse_down: false,
        applications: vec![
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: main_win.app.clone(),
                    bundle_id: "com.example.Main".into(),
                },
                focused: Some(main_win.clone()),
                windows: vec![crate::ObservedWindow {
                    id: main_win.clone(),
                    frame: rt.backend.frames[&main_win],
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: sec_vis.app.clone(),
                    bundle_id: "com.example.SecVis".into(),
                },
                focused: None,
                windows: vec![crate::ObservedWindow {
                    id: sec_vis.clone(),
                    frame: rt.backend.frames[&sec_vis],
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
        ],
    });
    let status = act(&mut rt, single.clone(), WorkerAction::Retile);

    assert_eq!(status.active, vec![ws(1)]);
    assert_eq!(rt.workspaces.workspace_of(&main_win), Some(ws(1)));
    assert_eq!(rt.workspaces.workspace_of(&sec_vis), Some(ws(1)));
    assert_eq!(rt.workspaces.workspace_of(&sec_hidden), Some(ws(2)));
    // Recovery frame for parked sec_hidden was clamped onto Main (0..1000), never stranded on Secondary!
    let recovery = rt.parked.get(&sec_hidden).copied().unwrap();
    assert!(
        single.main().frame.contains_center(recovery),
        "clamped recovery onto Main: {recovery:?}"
    );
    rt.workspaces.state().validate().unwrap();
}

#[test]
fn clamshell_and_primary_display_swap_rehome_extra_pool_without_duplicate_main_pools() {
    let main_win = window(10);
    let sec_vis = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 2,
            launched_at: 1,
        },
        window_id: 20,
    };
    let sec_hidden = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 3,
            launched_at: 1,
        },
        window_id: 30,
    };
    let mut backend = FakeBackend {
        focused: Some(main_win.clone()),
        frontmost: Some(main_win.app.clone()),
        ..FakeBackend::default()
    };
    backend.frames.insert(main_win.clone(), frame(50));
    backend.frames.insert(sec_vis.clone(), frame(1050));
    backend.frames.insert(sec_hidden.clone(), frame(1100));
    let mut rt = runtime_with_config(backend, per_display_config(""));
    rt.note_outputs(&outputs());
    bind(&mut rt, ws(1), &main_win);
    bind(&mut rt, sec_ws(1), &sec_vis);
    bind(&mut rt, sec_ws(2), &sec_hidden);

    // Park sec_hidden on Secondary's Workspace 2.
    rt.backend.observation = Some(crate::NativeObservation {
        cycle: 0,
        mouse_down: false,
        applications: vec![
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: main_win.app.clone(),
                    bundle_id: "com.example.Main".into(),
                },
                focused: Some(main_win.clone()),
                windows: vec![crate::ObservedWindow {
                    id: main_win.clone(),
                    frame: frame(50),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: sec_vis.app.clone(),
                    bundle_id: "com.example.SecVis".into(),
                },
                focused: None,
                windows: vec![crate::ObservedWindow {
                    id: sec_vis.clone(),
                    frame: frame(1050),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: sec_hidden.app.clone(),
                    bundle_id: "com.example.SecHidden".into(),
                },
                focused: None,
                windows: Vec::new(),
            },
        ],
    });
    act(&mut rt, outputs(), WorkerAction::Retile);
    assert!(rt.parked.contains_key(&sec_hidden));

    // Close laptop lid (clamshell mode): "secondary-id" is still connected, now as is_main = true!
    let clamshell = macos::DisplayOutputs::new(vec![macos::DisplayOutput {
        id: "secondary-id".into(),
        name: "Secondary".into(),
        frame: crate::Rect {
            x: 0,
            y: 0,
            width: 1000,
            height: 800,
        },
        is_main: true,
    }])
    .unwrap();
    rt.backend.observation = Some(crate::NativeObservation {
        cycle: 0,
        mouse_down: false,
        applications: vec![
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: main_win.app.clone(),
                    bundle_id: "com.example.Main".into(),
                },
                focused: Some(main_win.clone()),
                windows: vec![crate::ObservedWindow {
                    id: main_win.clone(),
                    frame: rt.backend.frames[&main_win],
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: sec_vis.app.clone(),
                    bundle_id: "com.example.SecVis".into(),
                },
                focused: None,
                windows: vec![crate::ObservedWindow {
                    id: sec_vis.clone(),
                    frame: rt.backend.frames[&sec_vis],
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
        ],
    });
    let status = act(&mut rt, clamshell.clone(), WorkerAction::Retile);

    assert_eq!(status.active, vec![ws(1)]);
    assert!(!rt.workspaces.is_enabled(sec_ws(1)));
    assert_eq!(rt.workspaces.workspace_of(&main_win), Some(ws(1)));
    assert_eq!(rt.workspaces.workspace_of(&sec_vis), Some(ws(1)));
    assert_eq!(rt.workspaces.workspace_of(&sec_hidden), Some(ws(2)));
    let recovery = rt.parked.get(&sec_hidden).copied().unwrap();
    assert!(clamshell.main().frame.contains_center(recovery));
    rt.workspaces.state().validate().unwrap();
}

#[test]
fn launch_on_switch_works_per_display_and_routes_arriving_window_to_secondary_pool() {
    let main_win = window(10);
    let launched_win = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 9,
            launched_at: 1,
        },
        window_id: 90,
    };
    let mut backend = FakeBackend {
        focused: Some(main_win.clone()),
        frontmost: Some(main_win.app.clone()),
        ..FakeBackend::default()
    };
    backend.frames.insert(main_win.clone(), frame(50));
    let config =
        per_display_config("[[workspaces]]\nworkspace = 2\nlaunch = \"com.example.Notes\"\n");
    let mut rt = runtime_with_config(backend, config);
    rt.note_outputs(&outputs());
    bind(&mut rt, ws(1), &main_win);

    // Focus empty Secondary (sec_ws(1)), then press ⌥2: switches Secondary to sec_ws(2) and launches Notes!
    act(&mut rt, outputs(), WorkerAction::Focus(Direction::Right));
    let switched = act(&mut rt, outputs(), WorkerAction::SwitchWorkspace(ws(2)));
    assert_eq!(switched.active, vec![ws(1), sec_ws(2)]);
    assert!(
        rt.backend
            .calls
            .contains(&BackendCall::LaunchApplication("com.example.Notes".into()))
    );

    // Notes opens its initial window on Main's coordinates while Secondary shows sec_ws(2):
    // pending launch routes it straight onto sec_ws(2) on Secondary!
    rt.backend.frames.insert(launched_win.clone(), frame(100));
    rt.backend.observation = Some(crate::NativeObservation {
        cycle: 0,
        mouse_down: false,
        applications: vec![
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: main_win.app.clone(),
                    bundle_id: "com.example.Main".into(),
                },
                focused: Some(main_win.clone()),
                windows: vec![crate::ObservedWindow {
                    id: main_win.clone(),
                    frame: frame(50),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
            crate::AppObservation::Complete {
                app: crate::ObservedApplication {
                    id: launched_win.app.clone(),
                    bundle_id: "com.example.Notes".into(),
                },
                focused: None,
                windows: vec![crate::ObservedWindow {
                    id: launched_win.clone(),
                    frame: frame(100),
                    resizable: true,
                    title: None,
                    document: None,
                }],
            },
        ],
    });
    act(&mut rt, outputs(), WorkerAction::Retile);
    assert_eq!(rt.workspaces.workspace_of(&launched_win), Some(sec_ws(2)));
    assert!(rt.backend.frames[&launched_win].x >= 1000);
}
