use super::*;

/// A landscape main display with a portrait one of the same model to its left, which macOS
/// lists second.
fn portrait_left() -> macos::DisplayOutputs {
    macos::DisplayOutputs::new(vec![
        macos::DisplayOutput {
            id: "main-id".into(),
            name: "DELL U2720Q (1)".into(),
            frame: crate::Rect {
                width: 1000,
                height: 800,
                ..crate::Rect::default()
            },
            is_main: true,
        },
        macos::DisplayOutput {
            id: "left-id".into(),
            name: "DELL U2720Q (2)".into(),
            frame: crate::Rect {
                x: -800,
                width: 800,
                height: 1000,
                ..crate::Rect::default()
            },
            is_main: false,
        },
    ])
    .unwrap()
}

fn shown(status: &CycleStatus) -> Vec<(String, bool, Option<String>)> {
    status
        .layouts
        .iter()
        .map(|layout| {
            (
                layout.workspace.clone(),
                layout.portrait,
                layout.display.clone(),
            )
        })
        .collect()
}

#[test]
fn menu_bar_follows_the_physical_order_and_shape() {
    let runtime = runtime(FakeBackend::default());
    let status = runtime.status(0, &portrait_left());
    assert_eq!(
        shown(&status),
        [
            ("6".into(), true, Some("DELL U2720Q (left)".into())),
            ("1".into(), false, Some("DELL U2720Q (right)".into())),
        ]
    );
    let names: Vec<_> = status.menu.iter().map(|d| d.display.as_str()).collect();
    assert_eq!(names, ["DELL U2720Q (left)", "DELL U2720Q (right)"]);
}

#[test]
fn a_compact_menu_bar_icon_shows_only_the_focused_display() {
    let source = "version = 1\n[settings]\nmenu_bar_icon = \"compact\"\n";
    let mut runtime = runtime_with_config(FakeBackend::default(), Config::parse(source).unwrap());
    assert_eq!(
        shown(&runtime.status(0, &portrait_left())),
        [("6".into(), true, Some("DELL U2720Q (left)".into()))]
    );
    runtime.record_focused_workspace(WorkspaceId::ONE);
    let status = runtime.status(0, &portrait_left());
    assert_eq!(
        shown(&status),
        [("1".into(), false, Some("DELL U2720Q (right)".into()))]
    );
    // The menu still lists every display.
    assert_eq!(status.menu.len(), 2);
}

#[test]
fn note_outputs_detects_id_only_monitor_swap_with_identical_geometry() {
    let before = outputs();
    let mut swapped_list = before.displays().to_vec();
    let secondary_frame = swapped_list[1].frame;
    swapped_list[1].id = "replacement-secondary-id".into();
    let after = macos::DisplayOutputs::new(swapped_list).unwrap();

    let hidden = window(10);
    let mut rt = runtime_with_parked(FakeBackend::default(), [(hidden.clone(), frame(50))]);
    rt.note_outputs(&before);
    assert_eq!(rt.parked.awaiting_display().count(), 0);

    rt.note_outputs(&after);
    assert_eq!(
        rt.parked.awaiting_display().collect::<Vec<_>>(),
        vec![&hidden]
    );
    assert_eq!(rt.displays.lost_displays(), &[secondary_frame]);
}

#[test]
fn incoming_recovery_target_uses_owning_workspace_display_for_unplugged_tile() {
    let tile = window(10);
    let unplugged_frame = crate::Rect {
        x: 3000,
        y: 100,
        width: 400,
        height: 300,
    };
    let mut rt = runtime(FakeBackend::default());
    bind(&mut rt, WorkspaceId::SIX, &tile);
    rt.parked
        .insert(tile.clone(), unplugged_frame, Some("unplugged-id".into()));

    let outputs = outputs();
    let target = rt.incoming_recovery_target(&tile, &outputs).unwrap();
    assert!(outputs.secondary().unwrap().frame.contains_center(target));
}

#[test]
fn moving_parked_tile_across_displays_relocates_recovery_before_restore() {
    let tile = window(10);
    let original = frame(50);
    let mut backend = FakeBackend::default();
    backend
        .frames
        .insert(tile.clone(), main_parked_frame(original));
    let mut rt = runtime_with_parked(backend, [(tile.clone(), original)]);
    bind(&mut rt, WorkspaceId::TWO, &tile);

    let outputs = outputs();
    rt.move_window(
        tile.clone(),
        WorkspaceId::SIX,
        outputs.clone(),
        &AtomicBool::new(false),
    )
    .unwrap();

    let restored_to = rt
        .backend
        .calls
        .iter()
        .find_map(|call| match call {
            BackendCall::SetPosition(w, rect) if w == &tile => Some(*rect),
            _ => None,
        })
        .expect("parked tile should be restored before layout");
    assert!(
        outputs
            .secondary()
            .unwrap()
            .frame
            .contains_center(restored_to)
    );
}

#[test]
fn moving_tile_to_hidden_workspace_uses_actual_window_display_output() {
    let tile = window(10);
    let on_secondary = frame(1100);
    let mut backend = FakeBackend::default();
    backend.frames.insert(tile.clone(), on_secondary);
    let mut rt = runtime(backend);
    bind(&mut rt, WorkspaceId::ONE, &tile);

    let outputs = outputs();
    rt.move_window(
        tile.clone(),
        WorkspaceId::TWO,
        outputs.clone(),
        &AtomicBool::new(false),
    )
    .unwrap();

    let recovery = *rt.parked.get(&tile).unwrap();
    assert!(outputs.main().frame.contains_center(recovery));
}
