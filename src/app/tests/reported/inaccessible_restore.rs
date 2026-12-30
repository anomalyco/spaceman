//! Regression tests for cross-Space inaccessible window recovery (#968),
//! unreadable WindowServer confirmation, unreachable-window park relocation,
//! and empty `known_apps` bundle-ID shadowing.

use super::super::*;

fn position_calls(calls: &[BackendCall], target: &crate::PhysicalWindowId) -> usize {
    calls
        .iter()
        .filter(|call| matches!(call, BackendCall::SetPosition(id, _) if id == target))
        .count()
}

fn restore_journal_count(events: &[crate::journal::JournalEvent]) -> usize {
    events
        .iter()
        .filter(|event| matches!(event, crate::journal::JournalEvent::Restore { .. }))
        .count()
}

#[test]
fn unavailable_and_deferred_keep_inaccessible_since_and_arm_throttle() {
    let win = window(10);
    let saved = frame(100);
    let parked_at = main_parked_frame(saved);
    let mut backend = FakeBackend::default();
    backend.server_frames.insert(win.clone(), parked_at);
    let mut rt = runtime_with_parked(backend, [(win.clone(), saved)]);

    // First write gets AX Gone while WindowServer still lists it -> marked inaccessible.
    assert_eq!(
        rt.write_recovery_frame(&win, saved),
        macos::ApplyOutcome::Unavailable
    );
    assert!(rt.inaccessible_since.contains_key(&win));
    let first_write = rt.backend.now();
    assert_eq!(rt.parked.last_write(&win), Some(first_write));

    // Transient Unavailable keeps inaccessible_since and re-arms the retry throttle.
    rt.backend.advance(Duration::from_secs(2));
    let unavailable_at = rt.backend.now();
    rt.backend.position_outcome = Some(macos::ApplyOutcome::Unavailable);
    assert_eq!(
        rt.write_recovery_frame(&win, saved),
        macos::ApplyOutcome::Unavailable
    );
    assert!(rt.inaccessible_since.contains_key(&win));
    assert_eq!(rt.parked.last_write(&win), Some(unavailable_at));

    // Deferred also keeps inaccessible_since intact.
    rt.backend.advance(Duration::from_secs(2));
    rt.backend.position_outcome = Some(macos::ApplyOutcome::Deferred);
    assert_eq!(
        rt.write_recovery_frame(&win, saved),
        macos::ApplyOutcome::Deferred
    );
    assert!(rt.inaccessible_since.contains_key(&win));

    // Constrained proves Accessibility reached the window and clears backoff state.
    rt.backend.position_outcome = Some(macos::ApplyOutcome::Constrained);
    assert_eq!(
        rt.write_recovery_frame(&win, saved),
        macos::ApplyOutcome::Constrained
    );
    assert!(!rt.inaccessible_since.contains_key(&win));
    assert!(!rt.inaccessible_restore_failures.contains_key(&win));
}

#[test]
fn inaccessible_restore_backs_off_exponentially_and_resets_on_space_change() {
    let win = window(20);
    let saved = frame(100);
    let parked_at = main_parked_frame(saved);
    let mut backend = FakeBackend::default();
    backend.server_frames.insert(win.clone(), parked_at);
    let mut rt = runtime_with_parked(backend, [(win.clone(), saved)]);
    bind(&mut rt, WorkspaceId::ONE, &win);
    let outs = outputs();
    let visible = rt.visible_workspaces(&outs);
    let cancelled = AtomicBool::new(false);

    let run_visible = |rt: &mut WorkspaceRuntime<FakeBackend>| {
        let mut rescued = HashSet::new();
        let mut failed = 0;
        rt.restore_visible(&visible, &outs, &mut rescued, &cancelled, &mut failed);
    };

    // Initial attempt fires at t = 0.
    run_visible(&mut rt);
    let mut expected_calls = 1;
    assert_eq!(position_calls(&rt.backend.calls, &win), expected_calls);

    // Subsequent retries back off 1s, 2s, 4s, 8s, 16s, 32s, 32s.
    for delay_secs in [1u64, 2, 4, 8, 16, 32, 32] {
        rt.backend
            .advance(Duration::from_secs(delay_secs) - Duration::from_millis(1));
        run_visible(&mut rt);
        assert_eq!(
            position_calls(&rt.backend.calls, &win),
            expected_calls,
            "should stay throttled just before {delay_secs}s"
        );
        rt.backend.advance(Duration::from_millis(1));
        run_visible(&mut rt);
        expected_calls += 1;
        assert_eq!(
            position_calls(&rt.backend.calls, &win),
            expected_calls,
            "should retry at {delay_secs}s"
        );
    }

    // A Space change resets the backoff immediately; the next delay returns to 1s.
    rt.backend.advance(Duration::from_millis(50));
    rt.backend.space_changed_at = Some(rt.backend.now());
    rt.backend.advance(Duration::from_millis(50));
    run_visible(&mut rt);
    expected_calls += 1;
    assert_eq!(position_calls(&rt.backend.calls, &win), expected_calls);

    rt.backend.advance(Duration::from_millis(999));
    run_visible(&mut rt);
    assert_eq!(position_calls(&rt.backend.calls, &win), expected_calls);
    rt.backend.advance(Duration::from_millis(1));
    run_visible(&mut rt);
    expected_calls += 1;
    assert_eq!(position_calls(&rt.backend.calls, &win), expected_calls);

    // Unowned parked recovery uses the same backoff and resets on a Space gesture.
    let orphan = window(21);
    let mut orphan_backend = FakeBackend::default();
    orphan_backend
        .server_frames
        .insert(orphan.clone(), parked_at);
    let mut orphan_rt = runtime_with_parked(orphan_backend, [(orphan.clone(), saved)]);
    let mut rescued = HashSet::new();

    assert_eq!(orphan_rt.recover_unowned_parked(&mut rescued), Ok(1));
    assert_eq!(position_calls(&orphan_rt.backend.calls, &orphan), 1);

    for (idx, delay_secs) in [1u64, 2, 4].into_iter().enumerate() {
        orphan_rt
            .backend
            .advance(Duration::from_secs(delay_secs) - Duration::from_millis(1));
        assert_eq!(orphan_rt.recover_unowned_parked(&mut rescued), Ok(1));
        assert_eq!(position_calls(&orphan_rt.backend.calls, &orphan), idx + 1);
        orphan_rt.backend.advance(Duration::from_millis(1));
        assert_eq!(orphan_rt.recover_unowned_parked(&mut rescued), Ok(1));
        assert_eq!(position_calls(&orphan_rt.backend.calls, &orphan), idx + 2);
    }

    orphan_rt.backend.advance(Duration::from_millis(25));
    orphan_rt.backend.space_gesture_at = Some(orphan_rt.backend.now());
    orphan_rt.backend.advance(Duration::from_millis(25));
    assert_eq!(orphan_rt.recover_unowned_parked(&mut rescued), Ok(1));
    assert_eq!(position_calls(&orphan_rt.backend.calls, &orphan), 5);
}

#[test]
fn restore_all_separates_inaccessible_from_failed_and_suppresses_repeat_journal() {
    let elsewhere = window(30);
    let reachable = window(31);
    let elsewhere_saved = frame(100);
    let reachable_saved = frame(300);
    let elsewhere_parked = main_parked_frame(elsewhere_saved);
    let reachable_parked = main_parked_frame(reachable_saved);
    let mut backend = FakeBackend::default();
    backend
        .server_frames
        .insert(elsewhere.clone(), elsewhere_parked);
    backend.frames.insert(reachable.clone(), reachable_parked);
    backend
        .server_frames
        .insert(reachable.clone(), reachable_parked);
    let mut rt = runtime_with_parked(
        backend,
        [
            (elsewhere.clone(), elsewhere_saved),
            (reachable.clone(), reachable_saved),
        ],
    );
    let outs = outputs();
    let cancelled = AtomicBool::new(false);

    // First RestoreAll restores `reachable`, keeps `elsewhere` in parked-windows.json,
    // reports it under `inaccessible`, and journals once.
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs.clone())), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 0,
            inaccessible: 1,
        })
    ));
    assert!(!rt.parked.contains_key(&reachable));
    assert_eq!(rt.parked.get(&elsewhere), Some(&elsewhere_saved));
    assert_eq!(rt.backend.persisted.get(&elsewhere), Some(&elsewhere_saved));
    assert_eq!(restore_journal_count(&rt.backend.journal), 1);

    // Repeated identical RestoreAll suppresses duplicate journal entries.
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs.clone())), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 0,
            inaccessible: 1,
        })
    ));
    assert_eq!(restore_journal_count(&rt.backend.journal), 1);

    // While displays are asleep, count the window in `failed` (not `inaccessible`).
    rt.backend.displays_asleep = true;
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs.clone())), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 1,
            inaccessible: 0,
        })
    ));
    assert_eq!(restore_journal_count(&rt.backend.journal), 2);

    // While the screen is locked, also count it in `failed`.
    rt.backend.displays_asleep = false;
    rt.backend.screen_locked = true;
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs.clone())), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 1,
            inaccessible: 0,
        })
    ));
    assert_eq!(restore_journal_count(&rt.backend.journal), 3);

    // Once awake and unlocked again, the transition journals once and repeats stay quiet.
    rt.backend.screen_locked = false;
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs.clone())), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 0,
            inaccessible: 1,
        })
    ));
    assert_eq!(restore_journal_count(&rt.backend.journal), 4);
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs.clone())), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 0,
            inaccessible: 1,
        })
    ));
    assert_eq!(restore_journal_count(&rt.backend.journal), 4);

    // A persistence rollback after native restore must stay in `failed`, not `inaccessible`.
    rt.backend
        .frames
        .insert(elsewhere.clone(), elsewhere_parked);
    rt.backend.fail_persist = true;
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs.clone())), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 1,
            inaccessible: 0,
        })
    ));
    assert_eq!(rt.parked.get(&elsewhere), Some(&elsewhere_saved));

    rt.backend.fail_persist = false;
    let res = rt.execute(WorkerCommand::RestoreAll(Some(outs)), &cancelled);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 0,
            inaccessible: 0,
        })
    ));
    assert!(rt.parked.is_empty());
}

#[test]
fn restore_all_counts_unanswering_reachable_window_as_failed_alongside_inaccessible() {
    let elsewhere = window(40);
    let busy = crate::PhysicalWindowId {
        app: AppInstanceId {
            pid: 2,
            launched_at: 2,
        },
        window_id: 41,
    };
    let saved = frame(100);
    let parked_at = main_parked_frame(saved);
    let mut backend = FakeBackend::default();
    backend.server_frames.insert(elsewhere.clone(), parked_at);
    backend.frames.insert(busy.clone(), parked_at);
    backend.server_frames.insert(busy.clone(), parked_at);
    backend.unanswering.insert(busy.app.clone());
    let mut rt = runtime_with_parked(backend, [(elsewhere.clone(), saved), (busy.clone(), saved)]);

    assert_eq!(rt.restore_all_outcome(), (1, 1));
    assert!(rt.parked.contains_key(&elsewhere));
    assert!(rt.parked.contains_key(&busy));
}

#[test]
fn unreadable_window_server_never_confirms_gone_or_advances_grace() {
    let parked_win = window(50);
    let saved = frame(100);
    let backend = FakeBackend {
        server_snapshot_unavailable: true,
        ..FakeBackend::default()
    };
    let mut rt = runtime_with_parked(backend, [(parked_win.clone(), saved)]);
    bind(&mut rt, WorkspaceId::TWO, &parked_win);

    // Neither `None` nor an empty snapshot may retire a parked window or mark it inaccessible
    // while WindowServer cannot be read.
    assert!(!rt.retire_confirmed_gone_window(WorkspaceId::TWO, &parked_win));
    assert!(!rt.retire_confirmed_gone_window_with(
        WorkspaceId::TWO,
        &parked_win,
        Some(&HashMap::new()),
    ));
    assert_eq!(rt.parked.get(&parked_win), Some(&saved));
    assert!(!rt.inaccessible_since.contains_key(&parked_win));

    // Once WindowServer is readable and confirms absence, the window retires.
    rt.backend.server_snapshot_unavailable = false;
    assert!(rt.retire_confirmed_gone_window(WorkspaceId::TWO, &parked_win));
    assert!(!rt.parked.contains_key(&parked_win));

    // Unparked window: unreadable WindowServer neither starts nor expires its grace.
    let live = window(51);
    bind(&mut rt, WorkspaceId::TWO, &live);
    rt.backend.server_snapshot_unavailable = true;
    assert!(!rt.retire_confirmed_gone_window(WorkspaceId::TWO, &live));
    assert!(!rt.inaccessible_since.contains_key(&live));

    rt.backend.server_snapshot_unavailable = false;
    rt.backend.server_frames.insert(live.clone(), saved);
    assert!(!rt.retire_confirmed_gone_window(WorkspaceId::TWO, &live));
    assert!(rt.inaccessible_since.contains_key(&live));

    rt.backend.server_frames.remove(&live);
    rt.backend.server_snapshot_unavailable = true;
    rt.backend.advance(crate::app::parking::INACCESSIBLE_GRACE);
    let unreadable_at = rt.backend.now();
    assert!(!rt.retire_confirmed_gone_window(WorkspaceId::TWO, &live));
    assert_eq!(rt.inaccessible_since.get(&live), Some(&unreadable_at));

    rt.backend.server_frames.insert(live.clone(), saved);
    rt.backend.server_snapshot_unavailable = false;
    rt.backend.advance(Duration::from_secs(1));
    assert!(!rt.retire_confirmed_gone_window(WorkspaceId::TWO, &live));
    assert_eq!(rt.workspaces.workspace_of(&live), Some(WorkspaceId::TWO));
}

#[test]
fn plan_park_relocates_already_parked_unreachable_window() {
    let win = window(60);
    let original = frame(100);
    let outs = outputs();
    let main = outs.displays()[0].frame;
    let secondary = outs.displays()[1].frame;
    let mut backend = FakeBackend::default();
    backend
        .server_frames
        .insert(win.clone(), main_parked_frame(original));
    let mut rt = runtime_with_parked(backend, [(win.clone(), original)]);
    rt.note_outputs(&outs);

    let expected_across =
        crate::app::move_workspace::translate_frame_to_output(original, main, secondary);
    let planned = rt.plan_park(
        &win,
        main,
        crate::app::parking::Relocate::Across(main, secondary),
        &outs,
        None,
    );
    assert!(matches!(planned, Ok(None)));
    assert_eq!(rt.parked.get(&win), Some(&expected_across));
    assert_eq!(rt.backend.persisted.get(&win), Some(&expected_across));

    let remembered = frame(1250);
    let planned = rt.plan_park(
        &win,
        secondary,
        crate::app::parking::Relocate::At(remembered),
        &outs,
        None,
    );
    assert!(matches!(planned, Ok(None)));
    assert_eq!(rt.parked.get(&win), Some(&remembered));
    assert_eq!(rt.backend.persisted.get(&win), Some(&remembered));

    // Persistence failure rolls back in memory and reports Unavailable.
    rt.backend.fail_persist = true;
    let planned = rt.plan_park(
        &win,
        secondary,
        crate::app::parking::Relocate::At(frame(1300)),
        &outs,
        None,
    );
    assert!(matches!(planned, Err(macos::ApplyOutcome::Unavailable)));
    assert_eq!(rt.parked.get(&win), Some(&remembered));
}

#[test]
fn bundle_id_skips_empty_known_apps_entry_on_earlier_workspace() {
    let app = AppInstanceId {
        pid: 70,
        launched_at: 70,
    };
    let mut rt = runtime(FakeBackend::default());
    rt.known_apps[WorkspaceId::ONE.index()].insert(app.clone(), String::new());
    rt.known_apps[WorkspaceId::TWO.index()].insert(app.clone(), "com.example.Real".into());
    assert_eq!(rt.bundle_id(&app), Some("com.example.Real"));

    rt.memory.bundles.insert(app.clone(), String::new());
    assert_eq!(rt.bundle_id(&app), Some("com.example.Real"));
}

#[test]
fn restore_all_counts_unavailable_on_previously_inaccessible_window_as_failed() {
    let win = window(80);
    let saved = frame(100);
    let parked_at = main_parked_frame(saved);
    let mut backend = FakeBackend::default();
    backend.server_frames.insert(win.clone(), parked_at);
    backend.position_outcome = Some(macos::ApplyOutcome::Unavailable);
    let mut rt = runtime_with_parked(backend, [(win.clone(), saved)]);
    let now = rt.backend.now();
    rt.inaccessible_since.insert(win.clone(), now);

    let res = rt.execute(
        WorkerCommand::RestoreAll(Some(outputs())),
        &AtomicBool::new(false),
    );
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 1,
            inaccessible: 0,
        })
    ));
    assert!(rt.parked.contains_key(&win));
    assert!(rt.inaccessible_since.contains_key(&win));
}

#[test]
fn restore_all_counts_gone_with_unreadable_window_server_as_failed() {
    let win = window(81);
    let saved = frame(100);
    let backend = FakeBackend {
        server_snapshot_unavailable: true,
        ..FakeBackend::default()
    };
    let mut rt = runtime_with_parked(backend, [(win.clone(), saved)]);
    let now = rt.backend.now();
    rt.inaccessible_since.insert(win.clone(), now);

    let res = rt.execute(
        WorkerCommand::RestoreAll(Some(outputs())),
        &AtomicBool::new(false),
    );
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 1,
            inaccessible: 0,
        })
    ));
    assert!(rt.parked.contains_key(&win));
    assert!(rt.inaccessible_since.contains_key(&win));
}

#[test]
fn restore_all_counts_gone_as_failed_when_screen_unlocks_mid_pass() {
    let win = window(82);
    let saved = frame(100);
    let parked_at = main_parked_frame(saved);
    let mut backend = FakeBackend {
        screen_locked: true,
        unlock_on_restore: true,
        ..FakeBackend::default()
    };
    backend.server_frames.insert(win.clone(), parked_at);
    let mut rt = runtime_with_parked(backend, [(win.clone(), saved)]);

    let res = rt.execute(
        WorkerCommand::RestoreAll(Some(outputs())),
        &AtomicBool::new(false),
    );
    assert!(!rt.backend.screen_locked);
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 1,
            inaccessible: 0,
        })
    ));
    assert!(rt.parked.contains_key(&win));
}

#[test]
fn restore_all_while_locked_does_not_mark_listed_parked_window_inaccessible() {
    let win = window(83);
    let saved = frame(100);
    let parked_at = main_parked_frame(saved);
    let mut backend = FakeBackend {
        screen_locked: true,
        ..FakeBackend::default()
    };
    backend.server_frames.insert(win.clone(), parked_at);
    let mut rt = runtime_with_parked(backend, [(win.clone(), saved)]);

    let res = rt.execute(
        WorkerCommand::RestoreAll(Some(outputs())),
        &AtomicBool::new(false),
    );
    assert!(matches!(
        res,
        Some(WorkerResult::Restored {
            failed: 1,
            inaccessible: 0,
        })
    ));
    assert!(rt.parked.contains_key(&win));
    assert!(!rt.inaccessible_since.contains_key(&win));
}
