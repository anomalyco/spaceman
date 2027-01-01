//! Bounded restoration before a quit or an AppKit termination.
//!
//! Quitting (`⌘Q`, `spaceman ctl quit`, a signal) and AppKit termination (logout, restart,
//! shutdown) restore every reachable parked window first (inaccessible ones stay saved in
//! `parked-windows.json` for the next launch). Restoration can stall: while the screen is
//! locked Accessibility reports every window gone, and an app may clamp or refuse the move.
//! Without a bound the 1 s retry runs forever and the Mac can't log out. After
//! [`QUIT_RESTORE_DEADLINE`] Spaceman stops retrying and exits anyway. Nothing is lost: a
//! parked window's record leaves `parked-windows.json` only once its restore succeeds and the
//! removal is on disk, so whatever is still parked restores at the next launch. A worker that
//! is gone can't restore at all, so the exit goes ahead at once on the same terms.
//!
//! `Restart` and `Update` stay running instead (`restart.rs`): they would relaunch into a
//! Mac with windows still off screen.

use std::time::{Duration, Instant};

use super::*;

/// How long a quit or AppKit termination retries restoring parked windows before exiting
/// with the rest left in `parked-windows.json`.
pub(super) const QUIT_RESTORE_DEADLINE: Duration = Duration::from_secs(15);
/// How much longer a restoration already in flight at the deadline may finish.
pub(super) const QUIT_IN_FLIGHT_GRACE: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct PendingQuit {
    deadline: Instant,
}

impl PendingQuit {
    pub(super) fn new(now: Instant) -> Self {
        Self {
            deadline: now + QUIT_RESTORE_DEADLINE,
        }
    }
}

/// Why a quit goes ahead with windows still parked.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum QuitExpiry {
    /// The deadline passed with no restoration in flight.
    GaveUp,
    /// A restoration still in flight outlived the grace after the deadline.
    Abandoned,
    /// The worker is gone, so nothing can restore.
    WorkerGone,
}

/// A quit or termination still exits when the worker can't restore: blocking it would leave
/// Spaceman unquittable short of `kill -9`, and `parked-windows.json` is already on disk.
pub(super) fn exits_without_worker(
    exit_intent: Option<ExitIntent>,
    worker: &WorkerDispatch,
) -> bool {
    matches!(exit_intent, Some(ExitIntent::Quit | ExitIntent::Terminate)) && worker.is_gone()
}

/// Ends `pending` and says why once a `Quit` or `Terminate` must exit without every
/// window restored. Any other intent (or none) clears `pending`: it belongs to quits only.
pub(super) fn expire_pending_quit(
    now: Instant,
    pending: &mut Option<PendingQuit>,
    exit_intent: Option<ExitIntent>,
    worker: &WorkerDispatch,
) -> Option<QuitExpiry> {
    let active = (*pending)?;
    let expiry = if !matches!(exit_intent, Some(ExitIntent::Quit | ExitIntent::Terminate)) {
        *pending = None;
        return None;
    } else if worker.is_gone() {
        QuitExpiry::WorkerGone
    } else if now < active.deadline {
        return None;
    } else if !worker.is_busy() {
        QuitExpiry::GaveUp
    } else if now >= active.deadline + QUIT_IN_FLIGHT_GRACE {
        QuitExpiry::Abandoned
    } else {
        return None;
    };
    *pending = None;
    Some(expiry)
}

impl MainThreadAgent {
    /// Exits a quit or termination whose restoration can't finish; see the module docs.
    pub(super) fn check_quit_deadline(&mut self, now: Instant) -> Option<TickOutcome> {
        let expiry =
            expire_pending_quit(now, &mut self.pending_quit, self.exit_intent, &self.worker)?;
        match expiry {
            QuitExpiry::GaveUp | QuitExpiry::Abandoned => log_event!(
                "quitting with windows still parked: restoration did not finish within {}s{}; \
                 parked-windows.json keeps them for the next launch",
                QUIT_RESTORE_DEADLINE.as_secs(),
                if expiry == QuitExpiry::Abandoned {
                    " (a restore was still running)"
                } else {
                    ""
                }
            ),
            QuitExpiry::WorkerGone => log_event!(
                "quitting without restoring: the worker is gone; parked-windows.json is kept on \
                 disk and restores at the next launch"
            ),
        }
        self.next_restore_retry = None;
        if !self.worker.is_gone() {
            // Its state flush follows whatever restore is in flight.
            self.worker.stop();
        }
        Some(if self.exit_intent == Some(ExitIntent::Terminate) {
            TickOutcome::TerminateAppKit
        } else {
            termination::allow_next();
            TickOutcome::Quit
        })
    }

    /// The worker can't take the restoration an exit waits on. A quit or termination still
    /// exits (on the next tick, through [`Self::check_quit_deadline`]) with
    /// `parked-windows.json` untouched; a restart or update stays running.
    pub(super) fn cancel_unavailable_exit(&mut self) {
        if exits_without_worker(self.exit_intent, &self.worker) {
            self.pending_quit
                .get_or_insert_with(|| PendingQuit::new(Instant::now()));
            self.ui_dirty = true;
            status_item::set_status("Quitting · parked windows restore at next launch");
            return;
        }
        self.pending_quit = None;
        self.pending_restart = None;
        self.resume_after_update = false;
        if self.exit_intent.take() == Some(ExitIntent::Terminate) {
            termination::cancel_pending();
        }
        self.last_error = Some("Exit blocked because window restoration is unavailable".into());
        self.ui_dirty = true;
        status_item::set_status("Exit blocked · restoration unavailable");
    }

    /// Quitting with an update ready installs it for the next launch. Called
    /// only once every reachable parked window is restored (inaccessible ones
    /// stay saved in `parked-windows.json` for the next launch); a failure
    /// never holds the quit.
    pub(super) fn install_update_on_quit(&self) {
        match self.updater.install_on_quit() {
            Some(Ok(version)) => log_event!("update {version} installed; it starts next launch"),
            Some(Err(error)) => log_event!("update install at quit failed: {error}"),
            None => {}
        }
    }

    /// Clears a manual pause and removes `paused-after-update` if this session
    /// recorded one (for example after `NeedsReopen`).
    pub(super) fn clear_manual_pause(&mut self) {
        self.manually_paused = false;
        if self.paused_after_update_recorded {
            self.clear_paused_after_update();
        }
    }

    fn record_paused_after_update(&mut self, version: &str) {
        let Some(directory) = self.marker_dir.as_deref() else {
            return;
        };
        match crate::config::record_paused_after_update_at(directory, version) {
            Ok(()) => self.paused_after_update_recorded = true,
            Err(error) => log_event!(
                "could not record {}: {error}",
                crate::config::PAUSED_AFTER_UPDATE_FILE
            ),
        }
    }

    pub(super) fn clear_paused_after_update(&mut self) {
        self.paused_after_update_recorded = false;
        if let Some(directory) = self.marker_dir.as_deref() {
            crate::config::clear_paused_after_update_at(directory);
        }
    }

    fn sync_paused_after_update_marker(&mut self, version: &str) {
        if self.manually_paused && !self.startup_tiling.prevents_startup() {
            self.record_paused_after_update(version);
        } else {
            self.clear_paused_after_update();
        }
    }

    /// Applies the result of `updater.install()` for `ExitIntent::Update`,
    /// recording or clearing the one-shot `paused-after-update` marker before
    /// exiting (the relaunch helper waits for this process to exit).
    pub(super) fn handle_update_install_outcome(
        &mut self,
        outcome: Result<crate::updater::InstallOutcome, String>,
        inaccessible: usize,
    ) -> Option<TickOutcome> {
        match outcome {
            Ok(crate::updater::InstallOutcome::Installed(version)) => {
                self.sync_paused_after_update_marker(&version);
                log_event!("update {version} installed; relaunching");
                self.worker.stop();
                termination::allow_next();
                Some(TickOutcome::Quit)
            }
            Ok(crate::updater::InstallOutcome::NeedsReopen { version, error }) => {
                self.sync_paused_after_update_marker(&version);
                log_event!("update {version} installed; manual reopen required: {error}");
                let message = format!(
                    "{UPDATE_REOPEN_PREFIX}Spaceman {version} is installed; quit and reopen Spaceman ({error})"
                );
                self.finish_update_without_exit(message, false, inaccessible);
                None
            }
            Err(error) => {
                self.clear_paused_after_update();
                self.update_failed(&error, inaccessible);
                None
            }
        }
    }

    /// The update couldn't be installed after windows were restored: stay
    /// running and resume tiling as it was.
    pub(super) fn update_failed(&mut self, error: &str, inaccessible: usize) {
        log_event!("update install failed: {error}");
        self.finish_update_without_exit(
            format!("{UPDATE_FAILED_PREFIX}{error}"),
            true,
            inaccessible,
        );
    }

    /// Handles a completed `WorkerResult::Restored` for exits, paused
    /// inaccessible-only backoff (#968), and full restoration.
    pub(super) fn handle_restored(
        &mut self,
        failed: usize,
        inaccessible: usize,
    ) -> Option<TickOutcome> {
        if self.worker.is_cancelling_restore() {
            self.finish_cancelled_restore();
            return None;
        }
        if failed > 0 {
            self.inaccessible_restore_backoff = RESTORE_RETRY_INTERVAL;
            self.worker.defer_restore_retry();
            self.next_restore_retry = Some(Instant::now() + RESTORE_RETRY_INTERVAL);
            status_item::set_status(&format!("Restoring windows · {failed} failed"));
            return None;
        }
        if let Some(intent) = self.exit_intent {
            if inaccessible > 0 {
                log_event!(
                    "{inaccessible} inaccessible parked window(s) remain saved in parked-windows.json for the next launch"
                );
            }
            self.next_restore_retry = None;
            self.inaccessible_restore_backoff = RESTORE_RETRY_INTERVAL;
            return match intent {
                // Every reachable parked window is back on screen: only now may
                // the bundle be swapped and Spaceman relaunch into it.
                ExitIntent::Update => {
                    let outcome = self.updater.install();
                    self.handle_update_install_outcome(outcome, inaccessible)
                }
                // Every reachable parked window is back: a ready update may now
                // be swapped in for the next launch.
                ExitIntent::Terminate => {
                    self.install_update_on_quit();
                    self.worker.stop();
                    Some(TickOutcome::TerminateAppKit)
                }
                ExitIntent::Quit | ExitIntent::Restart => {
                    self.install_update_on_quit();
                    self.worker.stop();
                    termination::allow_next();
                    Some(TickOutcome::Quit)
                }
            };
        }
        if inaccessible > 0 {
            let delay = self.inaccessible_restore_backoff;
            self.inaccessible_restore_backoff =
                delay.saturating_mul(2).min(INACCESSIBLE_RESTORE_RETRY_MAX);
            self.worker.defer_restore_retry();
            self.next_restore_retry = Some(Instant::now() + delay);
            let status = self.paused_status();
            if status == "Paused" {
                status_item::set_status(&format!("Paused · {inaccessible} waiting to restore"));
            } else {
                status_item::set_status(status);
            }
            self.ui_dirty = true;
            return None;
        }
        self.next_restore_retry = None;
        self.inaccessible_restore_backoff = RESTORE_RETRY_INTERVAL;
        self.worker.finish_restore();
        status_item::set_status(self.paused_status());
        self.ui_dirty = true;
        None
    }

    /// Resets the paused inaccessible-restore backoff and pulls the next retry
    /// forward to at most `RESTORE_RETRY_INTERVAL` from `now`.
    pub(super) fn reset_inaccessible_restore_backoff(&mut self, now: Instant) {
        self.inaccessible_restore_backoff = RESTORE_RETRY_INTERVAL;
        let prompt = now + RESTORE_RETRY_INTERVAL;
        self.next_restore_retry = Some(
            self.next_restore_retry
                .map_or(prompt, |retry| retry.min(prompt)),
        );
    }

    /// While paused in an inaccessible-only restore backoff, a macOS Space
    /// switch or frontmost-app change may have exposed the waiting window.
    pub(super) fn maybe_reset_inaccessible_restore_backoff(&mut self) {
        if !self.automatic
            && self.exit_intent.is_none()
            && self.worker.is_restoring()
            && !self.worker.is_busy()
            && self.inaccessible_restore_backoff > RESTORE_RETRY_INTERVAL
            && (macos::take_space_signal().is_some() || self.events.take_frontmost_changed())
        {
            self.reset_inaccessible_restore_backoff(Instant::now());
        }
    }

    /// Pauses tiling and starts restoring parked windows when macOS posts
    /// `NSWorkspaceWillPowerOffNotification` (#963). Leaves `exit_intent` unset
    /// so Spaceman stays alive if the user cancels shutdown; if shutdown
    /// continues, `applicationShouldTerminate:` exits normally.
    pub(super) fn handle_power_off(&mut self) {
        log_event!("system power-off requested; pausing to restore parked windows");
        if self.exit_intent.is_some() {
            return;
        }
        self.pending_automatic_start = false;
        if self.automatic || (self.worker.is_restoring() && !self.worker.is_busy()) {
            self.pause_and_restore();
        } else if self.worker.is_restoring() {
            self.awaiting_accessibility = false;
            self.inaccessible_restore_backoff = RESTORE_RETRY_INTERVAL;
            self.next_restore_retry = Some(Instant::now());
        }
    }
}

#[cfg(test)]
pub(super) fn retrying_worker() -> (WorkerDispatch, std::sync::mpsc::Receiver<WorkerCommand>) {
    let (tx, rx) = std::sync::mpsc::channel();
    let mut worker = WorkerDispatch::new(tx);
    worker.request_restore(RestoreKind::Restore);
    worker.defer_restore_retry();
    (worker, rx)
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc;

    use super::*;

    #[test]
    fn a_stalled_quit_or_terminate_exits_at_the_deadline() {
        for intent in [ExitIntent::Quit, ExitIntent::Terminate] {
            let (worker, _rx) = retrying_worker();
            let start = Instant::now();
            let mut pending = Some(PendingQuit::new(start));
            let before = start + QUIT_RESTORE_DEADLINE - Duration::from_millis(1);
            assert_eq!(
                expire_pending_quit(before, &mut pending, Some(intent), &worker),
                None
            );
            assert!(pending.is_some());
            assert_eq!(
                expire_pending_quit(
                    start + QUIT_RESTORE_DEADLINE,
                    &mut pending,
                    Some(intent),
                    &worker
                ),
                Some(QuitExpiry::GaveUp)
            );
            assert_eq!(pending, None);
        }
    }

    #[test]
    fn a_restore_in_flight_at_the_deadline_gets_a_bounded_grace() {
        let (tx, _rx) = mpsc::channel();
        let mut worker = WorkerDispatch::new(tx);
        worker.request_restore(RestoreKind::Restore);
        assert!(worker.is_busy());
        let start = Instant::now();
        let mut pending = Some(PendingQuit::new(start));
        let deadline = start + QUIT_RESTORE_DEADLINE;
        let intent = Some(ExitIntent::Quit);
        assert_eq!(
            expire_pending_quit(deadline, &mut pending, intent, &worker),
            None
        );
        let late = deadline + QUIT_IN_FLIGHT_GRACE - Duration::from_millis(1);
        assert_eq!(
            expire_pending_quit(late, &mut pending, intent, &worker),
            None
        );
        // The result arrives with windows still parked: exit now rather than retry.
        let (finished, _finished_rx) = retrying_worker();
        assert_eq!(
            expire_pending_quit(late, &mut pending, intent, &finished),
            Some(QuitExpiry::GaveUp)
        );
        // A restore that never returns is abandoned once the grace ends.
        let mut pending = Some(PendingQuit::new(start));
        assert_eq!(
            expire_pending_quit(
                deadline + QUIT_IN_FLIGHT_GRACE,
                &mut pending,
                intent,
                &worker
            ),
            Some(QuitExpiry::Abandoned)
        );
        assert_eq!(pending, None);
    }

    #[test]
    fn a_gone_worker_lets_quit_and_terminate_exit_immediately() {
        for intent in [ExitIntent::Quit, ExitIntent::Terminate] {
            let (tx, rx) = mpsc::channel();
            drop(rx);
            let mut worker = WorkerDispatch::new(tx);
            worker.request_restore(RestoreKind::Restore);
            assert!(worker.is_gone());
            assert!(!worker.is_busy());
            let start = Instant::now();
            let mut pending = Some(PendingQuit::new(start));
            assert_eq!(
                expire_pending_quit(start, &mut pending, Some(intent), &worker),
                Some(QuitExpiry::WorkerGone)
            );
            assert_eq!(pending, None);
        }
    }

    #[test]
    fn only_quit_and_terminate_exit_past_a_gone_worker() {
        let (tx, rx) = mpsc::channel();
        drop(rx);
        let mut gone = WorkerDispatch::new(tx);
        assert!(!gone.send_restore());
        assert!(gone.is_gone());
        let (alive, _rx) = retrying_worker();
        for intent in [ExitIntent::Quit, ExitIntent::Terminate] {
            assert!(exits_without_worker(Some(intent), &gone));
            assert!(!exits_without_worker(Some(intent), &alive));
        }
        // A restart or update would relaunch with windows still parked: it stays blocked.
        for intent in [Some(ExitIntent::Restart), Some(ExitIntent::Update), None] {
            assert!(!exits_without_worker(intent, &gone));
        }
    }

    #[test]
    fn restart_and_update_never_take_the_quit_deadline() {
        for intent in [Some(ExitIntent::Restart), Some(ExitIntent::Update), None] {
            let (worker, _rx) = retrying_worker();
            let start = Instant::now();
            let mut pending = Some(PendingQuit::new(start));
            assert_eq!(
                expire_pending_quit(
                    start + QUIT_RESTORE_DEADLINE + QUIT_IN_FLIGHT_GRACE,
                    &mut pending,
                    intent,
                    &worker
                ),
                None
            );
            assert_eq!(pending, None);
        }
    }

    #[test]
    fn the_quit_deadline_is_well_inside_logouts_patience() {
        // macOS cancels a logout an app holds for long; restart's 45 s is the outer bound.
        assert!(QUIT_RESTORE_DEADLINE + QUIT_IN_FLIGHT_GRACE < restart::RESTART_RESTORE_DEADLINE);
    }

    struct TempMarkerDir(std::path::PathBuf);

    impl TempMarkerDir {
        fn new(label: &str) -> Self {
            use std::sync::atomic::{AtomicU64, Ordering};
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let dir = std::env::temp_dir().join(format!(
                "spaceman-exit-{label}-{}-{}-{}",
                std::process::id(),
                crate::config::now().as_nanos(),
                NEXT.fetch_add(1, Ordering::Relaxed),
            ));
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }

        fn update_marker(&self) -> std::path::PathBuf {
            self.0.join(crate::config::PAUSED_AFTER_UPDATE_FILE)
        }
    }

    impl Drop for TempMarkerDir {
        fn drop(&mut self) {
            drop(std::fs::remove_dir_all(&self.0));
        }
    }

    #[test]
    fn startup_pause_prioritizes_setup_then_manual_update_pause_over_builtin_auto_pause() {
        use builtin_display::{BuiltinDisplayAction, BuiltinDisplayPolicy};
        use setup::StartupPause;

        let builtin_only = macos::DisplayTopology {
            builtin: 1,
            external: 0,
        };
        let docked = macos::DisplayTopology {
            builtin: 1,
            external: 1,
        };

        // Manual pause across update beats built-in auto-pause and does not auto-resume when docked.
        let mut policy = BuiltinDisplayPolicy::default();
        let normal = TilingStartup::new(false, false);
        let decision =
            StartupPause::decide(true, normal, true, true, Some(builtin_only), &mut policy);
        assert_eq!(
            decision,
            StartupPause {
                paused_after_update: true,
                auto_paused_for_builtin: false,
                start_hotkeys: false,
            }
        );
        assert!(!policy.auto_paused_for_builtin);
        assert!(!decision.automatic(true, normal));
        assert_eq!(
            policy.evaluate(true, false, true, false, docked),
            BuiltinDisplayAction::None
        );

        // Untrusted startup still carries paused_after_update without starting hotkeys.
        let mut policy = BuiltinDisplayPolicy::default();
        let untrusted = StartupPause::decide(false, normal, true, false, None, &mut policy);
        assert_eq!(
            untrusted,
            StartupPause {
                paused_after_update: true,
                auto_paused_for_builtin: false,
                start_hotkeys: false,
            }
        );
        assert!(!untrusted.automatic(true, normal));

        // Setup tour and paused-after-skip take precedence over paused-after-update.
        let tour = TilingStartup::new(true, false);
        let mut policy = BuiltinDisplayPolicy::default();
        let tour_decision = StartupPause::decide(true, tour, true, false, None, &mut policy);
        assert_eq!(
            tour_decision,
            StartupPause {
                paused_after_update: false,
                auto_paused_for_builtin: false,
                start_hotkeys: true,
            }
        );
        assert!(!tour_decision.automatic(true, tour));

        let skipped = TilingStartup::new(false, true);
        let mut policy = BuiltinDisplayPolicy::default();
        let skip_decision = StartupPause::decide(true, skipped, true, false, None, &mut policy);
        assert_eq!(
            skip_decision,
            StartupPause {
                paused_after_update: false,
                auto_paused_for_builtin: false,
                start_hotkeys: false,
            }
        );
        assert!(!skip_decision.automatic(true, skipped));

        // Without paused_after_update, built-in auto-pause and normal startup are unchanged.
        let mut policy = BuiltinDisplayPolicy::default();
        let auto_paused =
            StartupPause::decide(true, normal, false, true, Some(builtin_only), &mut policy);
        assert_eq!(
            auto_paused,
            StartupPause {
                paused_after_update: false,
                auto_paused_for_builtin: true,
                start_hotkeys: false,
            }
        );
        assert!(policy.auto_paused_for_builtin);

        let mut policy = BuiltinDisplayPolicy::default();
        let active = StartupPause::decide(true, normal, false, false, None, &mut policy);
        assert_eq!(
            active,
            StartupPause {
                paused_after_update: false,
                auto_paused_for_builtin: false,
                start_hotkeys: true,
            }
        );
        assert!(active.automatic(true, normal));
        assert!(!active.automatic(false, normal));
    }

    #[test]
    fn update_install_records_marker_only_for_manual_pause_and_supports_chained_updates() {
        use crate::updater::InstallOutcome;

        let dir = TempMarkerDir::new("installed");
        let (mut agent, actions_tx, _results_tx, _commands_rx) = super::super::tests::test_agent();
        agent.marker_dir = Some(dir.0.clone());
        agent.automatic = true;

        // Manual pause via ToggleAutomatic sets manually_paused.
        actions_tx
            .send(Action::Ui(UiAction::ToggleAutomatic))
            .unwrap();
        agent.drain_actions();
        assert!(!agent.automatic);
        assert!(agent.manually_paused);

        // Installed records the target version and exits.
        agent.exit_intent = Some(ExitIntent::Update);
        let outcome = agent.handle_update_install_outcome(
            Ok(InstallOutcome::Installed("0.0.0-dev-458".into())),
            0,
        );
        assert_eq!(outcome, Some(TickOutcome::Quit));
        assert!(crate::config::take_paused_after_update_at(
            &dir.0,
            "0.0.0-dev-458"
        ));

        // Second update in a row after relaunching with manually_paused = true stays paused.
        let (mut second, _tx, _rx, _cmd) = super::super::tests::test_agent();
        second.marker_dir = Some(dir.0.clone());
        second.manually_paused = true;
        second.exit_intent = Some(ExitIntent::Update);
        let outcome =
            second.handle_update_install_outcome(Ok(InstallOutcome::Installed("0.3.12".into())), 0);
        assert_eq!(outcome, Some(TickOutcome::Quit));
        assert!(crate::config::take_paused_after_update_at(&dir.0, "0.3.12"));

        // Non-manual pauses (automatic, built-in auto-pause, setup tour, paused-after-skip)
        // clear any stale marker instead of recording one.
        for (manually_paused, tour, skipped, auto_builtin) in [
            (false, false, false, false),
            (false, false, false, true),
            (true, true, false, false),
            (true, false, true, false),
        ] {
            crate::config::record_paused_after_update_at(&dir.0, "0.3.11").unwrap();
            let (mut other, _tx, _rx, _cmd) = super::super::tests::test_agent();
            other.marker_dir = Some(dir.0.clone());
            other.manually_paused = manually_paused;
            other.startup_tiling = TilingStartup::new(tour, skipped);
            other.builtin_display.auto_paused_for_builtin = auto_builtin;
            other.exit_intent = Some(ExitIntent::Update);
            let outcome = other
                .handle_update_install_outcome(Ok(InstallOutcome::Installed("0.3.12".into())), 0);
            assert_eq!(outcome, Some(TickOutcome::Quit));
            assert!(!dir.update_marker().exists());
        }
    }

    #[test]
    fn update_needs_reopen_records_marker_and_resume_clears_it_without_arrange_preview() {
        use crate::updater::InstallOutcome;
        use std::sync::atomic::{AtomicBool, Ordering};

        let dir = TempMarkerDir::new("reopen");
        let (mut agent, actions_tx, _results_tx, commands_rx) = super::super::tests::test_agent();
        agent.marker_dir = Some(dir.0.clone());
        agent.manually_paused = true;
        agent.exit_intent = Some(ExitIntent::Update);
        agent.worker.request_restore(RestoreKind::Restore);

        let opened_arrange = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&opened_arrange);
        agent.callbacks.open_arrange = Box::new(move || {
            flag.store(true, Ordering::Relaxed);
            Ok(())
        });

        let outcome = agent.handle_update_install_outcome(
            Ok(InstallOutcome::NeedsReopen {
                version: "0.4.0-beta.2".into(),
                error: "EAGAIN".into(),
            }),
            0,
        );
        assert_eq!(outcome, None);
        assert!(agent.manually_paused);
        assert!(agent.paused_after_update_recorded);
        assert_eq!(
            std::fs::read_to_string(dir.update_marker()).unwrap(),
            "0.4.0-beta.2\n"
        );

        // Drop the worker so resume returns before touching host Accessibility/Carbon hotkeys,
        // while still exercising ToggleAutomatic -> resume_ending_pause_retries -> start_automatic.
        drop(commands_rx);
        assert!(!agent.worker.send_restore());
        assert!(agent.worker.is_gone());
        actions_tx
            .send(Action::Ui(UiAction::ToggleAutomatic))
            .unwrap();
        agent.drain_actions();

        assert!(!opened_arrange.load(Ordering::Relaxed));
        assert!(!agent.manually_paused);
        assert!(!agent.paused_after_update_recorded);
        assert!(!dir.update_marker().exists());

        // NeedsReopen from automatic does not set manually_paused or write a marker.
        let (mut from_auto, _tx, _rx, _cmd) = super::super::tests::test_agent();
        from_auto.marker_dir = Some(dir.0.clone());
        from_auto.resume_after_update = true;
        from_auto.exit_intent = Some(ExitIntent::Update);
        from_auto.worker.request_restore(RestoreKind::Restore);
        assert_eq!(
            from_auto.handle_update_install_outcome(
                Ok(InstallOutcome::NeedsReopen {
                    version: "0.4.0-beta.2".into(),
                    error: "EAGAIN".into(),
                }),
                0,
            ),
            None
        );
        assert!(!from_auto.manually_paused);
        assert!(!from_auto.paused_after_update_recorded);
        assert!(!dir.update_marker().exists());
    }

    #[test]
    fn update_error_clears_marker_and_keeps_manual_pause_for_retry() {
        use crate::updater::InstallOutcome;

        let dir = TempMarkerDir::new("err-retry");
        crate::config::record_paused_after_update_at(&dir.0, "0.3.11").unwrap();
        let (mut agent, _tx, _rx, _cmd) = super::super::tests::test_agent();
        agent.marker_dir = Some(dir.0.clone());
        agent.manually_paused = true;
        agent.resume_after_update = false;
        agent.exit_intent = Some(ExitIntent::Update);
        agent.worker.request_restore(RestoreKind::Restore);

        let outcome = agent.handle_update_install_outcome(Err("swap refused".into()), 0);
        assert_eq!(outcome, None);
        assert!(!dir.update_marker().exists());
        assert!(agent.manually_paused);
        assert!(!agent.pending_automatic_start);

        // Retrying the update later still records the marker.
        agent.exit_intent = Some(ExitIntent::Update);
        let retry =
            agent.handle_update_install_outcome(Ok(InstallOutcome::Installed("0.3.12".into())), 0);
        assert_eq!(retry, Some(TickOutcome::Quit));
        assert!(crate::config::take_paused_after_update_at(&dir.0, "0.3.12"));
    }

    #[test]
    fn quit_restart_terminate_and_superseded_update_never_record_marker() {
        let dir = TempMarkerDir::new("other-exits");
        for (intent, expected) in [
            (ExitIntent::Quit, TickOutcome::Quit),
            (ExitIntent::Restart, TickOutcome::Quit),
            (ExitIntent::Terminate, TickOutcome::TerminateAppKit),
        ] {
            let (mut agent, _tx, results_tx, _cmd) = super::super::tests::test_agent();
            agent.marker_dir = Some(dir.0.clone());
            agent.manually_paused = true;
            agent.exit_intent = Some(intent);
            agent.worker.request_restore(RestoreKind::Restore);
            results_tx
                .send(WorkerResult::Restored {
                    failed: 0,
                    inaccessible: 0,
                })
                .unwrap();
            assert_eq!(agent.drain_results(), Some(expected));
            assert!(!dir.update_marker().exists());
        }

        // Terminate superseding an in-flight Update while manually paused must not record a marker.
        let (mut agent, actions_tx, results_tx, _cmd) = super::super::tests::test_agent();
        agent.marker_dir = Some(dir.0.clone());
        agent.manually_paused = true;
        agent.exit_intent = Some(ExitIntent::Update);
        agent.pending_restart = Some(restart::PendingRestart::new(Instant::now(), false));
        agent.worker.request_restore(RestoreKind::Restore);
        actions_tx.send(Action::Terminate).unwrap();
        results_tx
            .send(WorkerResult::Restored {
                failed: 0,
                inaccessible: 0,
            })
            .unwrap();
        assert_eq!(agent.tick(), TickOutcome::TerminateAppKit);
        assert!(!dir.update_marker().exists());
    }

    #[test]
    fn manual_pause_transitions_cover_power_off_undo_setup_and_accessibility_grant() {
        let dir = TempMarkerDir::new("transitions");

        // Power-off pause is not a manual pause, and preserves an existing manual pause.
        let (mut agent, _tx, _rx, _cmd) = super::super::tests::test_agent();
        agent.automatic = true;
        agent.handle_power_off();
        assert!(!agent.automatic);
        assert!(!agent.manually_paused);

        agent.manually_paused = true;
        agent.worker.defer_restore_retry();
        agent.handle_power_off();
        assert!(agent.manually_paused);

        // undo_arrangement sets manually_paused unless startup_tiling prevents startup.
        let (mut agent, _tx, _rx, _cmd) = super::super::tests::test_agent();
        agent.automatic = true;
        agent.undo_arrangement();
        assert!(agent.manually_paused);

        let (mut held, _tx, _rx, _cmd) = super::super::tests::test_agent();
        held.startup_tiling = TilingStartup::new(true, false);
        held.undo_arrangement();
        assert!(!held.manually_paused);

        // Accessibility grant while manually_paused stays paused and drops pending manual start.
        let (mut agent, _tx, _rx, _cmd) = super::super::tests::test_agent();
        agent.accessibility = false;
        agent.awaiting_accessibility = true;
        agent.manually_paused = true;
        agent.last_error = Some(permission_guide::required_error());
        agent.setup.note_pending_manual_start(true);
        agent.set_accessibility(true);
        assert_eq!(agent.take_accessibility_start(true), None);
        assert!(!agent.awaiting_accessibility);
        assert!(agent.manually_paused);
        assert!(!agent.setup.take_pending_manual_start());
        assert_eq!(agent.paused_status(), "Paused");

        // Deferred FinishSetup and arrange clear manually_paused (and any recorded marker)
        // so tiling starts once restoration completes.
        for use_arrange in [false, true] {
            let (mut agent, actions_tx, _rx, _cmd) = super::super::tests::test_agent();
            agent.marker_dir = Some(dir.0.clone());
            agent.manually_paused = true;
            agent.record_paused_after_update("0.3.12");
            assert!(dir.update_marker().exists());
            agent.worker.request_restore(RestoreKind::Restore);

            if use_arrange {
                agent.arrange(crate::onboarding_plan::Arrangement::default());
            } else {
                actions_tx.send(Action::Ui(UiAction::FinishSetup)).unwrap();
                agent.drain_actions();
            }
            assert!(!agent.manually_paused);
            assert!(!agent.paused_after_update_recorded);
            assert!(!dir.update_marker().exists());
            assert!(agent.awaiting_accessibility);

            agent.worker.finish_restore();
            assert_eq!(agent.take_accessibility_start(true), Some(false));
        }

        // skip_setup clears manually_paused and hands off to paused-after-skip.
        let (mut agent, _tx, _rx, _cmd) = super::super::tests::test_agent();
        agent.marker_dir = Some(dir.0.clone());
        agent.manually_paused = true;
        agent.record_paused_after_update("0.3.12");
        agent.skip_setup();
        assert!(!agent.manually_paused);
        assert!(!dir.update_marker().exists());
        assert!(agent.startup_tiling.paused_after_skip());
        assert!(crate::config::paused_after_skip_at(&dir.0));

        // start_automatic clears manually_paused before the worker_gone early return.
        let (mut agent, _tx, _rx, commands_rx) = super::super::tests::test_agent();
        agent.marker_dir = Some(dir.0.clone());
        agent.manually_paused = true;
        agent.record_paused_after_update("0.3.12");
        drop(commands_rx);
        assert!(!agent.worker.send_restore());
        agent.start_automatic(true);
        assert!(!agent.manually_paused);
        assert!(!dir.update_marker().exists());
    }
}
