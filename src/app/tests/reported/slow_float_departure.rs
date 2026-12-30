//! #1036: a float whose app answered Accessibility too slowly still rolled
//! back every switch away from its workspace; #1023 only covered the
//! workspace a switch opens. The switch now goes ahead, the float keeps its
//! recovery frame and workspace, and a later cycle parks it once its app
//! answers. A slow tile still rolls the switch back. Reported by @austeane.

use super::super::*;

struct Departure {
    runtime: WorkspaceRuntime<FakeBackend>,
    tile: crate::PhysicalWindowId,
    float: crate::PhysicalWindowId,
    incoming: crate::PhysicalWindowId,
    original: crate::Rect,
}

/// Workspace 1 shows a tile and a float of another app; workspace 2 holds
/// one parked tile.
fn fixture() -> Departure {
    let tile = window(10);
    let incoming = window(40);
    let float = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 2,
            launched_at: 1,
        },
        window_id: 70,
    };
    let original = frame(300);
    let mut backend = FakeBackend::default();
    backend.frames.insert(tile.clone(), frame(50));
    backend.frames.insert(float.clone(), original);
    backend
        .frames
        .insert(incoming.clone(), main_parked_frame(frame(100)));
    let mut runtime = runtime_with_parked(backend, [(incoming.clone(), frame(100))]);
    bind(&mut runtime, WorkspaceId::ONE, &tile);
    bind(&mut runtime, WorkspaceId::TWO, &incoming);
    runtime
        .workspaces
        .own_floating(float.clone(), WorkspaceId::ONE);
    Departure {
        runtime,
        tile,
        float,
        incoming,
        original,
    }
}

fn switch_away(departure: &mut Departure) -> Result<CycleStatus, WorkerError> {
    departure
        .runtime
        .switch(WorkspaceId::TWO, outputs(), &AtomicBool::new(false))
}

fn assert_switched_keeping_float(departure: &Departure) {
    let runtime = &departure.runtime;
    assert_eq!(
        runtime.workspaces.active_for(&DisplaySelector::Main),
        Some(WorkspaceId::TWO)
    );
    assert!(runtime.parked.contains_key(&departure.tile));
    assert!(!runtime.parked.contains_key(&departure.incoming));
    assert_eq!(
        runtime.workspaces.floating_workspace_of(&departure.float),
        Some(WorkspaceId::ONE)
    );
    assert_eq!(
        runtime.parked.get(&departure.float),
        Some(&departure.original)
    );
    assert_eq!(
        runtime.backend.persisted.get(&departure.float),
        Some(&departure.original)
    );
}

fn float_shows(departure: &Departure) -> bool {
    let displays = outputs().frames().collect::<Vec<_>>();
    crate::geometry::shows_on(
        departure.runtime.backend.frames[&departure.float],
        &displays,
    )
}

/// One cycle's parking step, after the park's settle grace.
fn park_later(departure: &mut Departure) {
    let runtime = &mut departure.runtime;
    runtime.backend.advance(Duration::from_secs(3));
    let outputs = outputs();
    let server_frames = runtime.backend.window_server_frames().unwrap();
    let visible = runtime.visible_workspaces(&outputs);
    runtime.park_inactive(
        &outputs,
        &visible,
        &server_frames,
        &AtomicBool::new(false),
        &mut 0,
    );
}

#[test]
fn a_float_whose_app_is_not_answering_no_longer_holds_a_switch_away() {
    let mut departure = fixture();
    departure
        .runtime
        .backend
        .unanswering
        .insert(departure.float.app.clone());

    switch_away(&mut departure).unwrap();

    assert_switched_keeping_float(&departure);
    assert!(float_shows(&departure));

    departure.runtime.backend.answer_again(&departure.float.app);
    park_later(&mut departure);

    assert!(!float_shows(&departure), "parked once its app answered");
    assert_switched_keeping_float(&departure);
}

#[test]
fn a_float_whose_park_does_not_land_no_longer_holds_a_switch_away() {
    let mut departure = fixture();
    let float = departure.float.clone();
    departure
        .runtime
        .backend
        .refuses_parking
        .insert(float.clone());

    switch_away(&mut departure).unwrap();

    assert_switched_keeping_float(&departure);
    assert!(float_shows(&departure));

    departure.runtime.backend.refuses_parking.remove(&float);
    park_later(&mut departure);

    assert!(
        !float_shows(&departure),
        "re-parked once it accepted a park"
    );
    assert_switched_keeping_float(&departure);
}

#[test]
fn a_tile_whose_app_is_not_answering_still_rolls_back_a_switch_away() {
    let mut departure = fixture();
    departure
        .runtime
        .backend
        .unanswering
        .insert(departure.tile.app.clone());

    assert!(switch_away(&mut departure).is_err());

    let runtime = &departure.runtime;
    assert_eq!(
        runtime.workspaces.active_for(&DisplaySelector::Main),
        Some(WorkspaceId::ONE)
    );
    assert!(!runtime.parked.contains_key(&departure.tile));
    assert!(!runtime.parked.contains_key(&departure.float));
    assert!(runtime.parked.contains_key(&departure.incoming));
}
