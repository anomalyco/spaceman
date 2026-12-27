//! Main-thread `SwipeMonitor` lifecycle and live config updates (#832).
//!
//! No trackpad tap is installed while tiling is paused or Spaceman is exiting.
//! While automatic tiling runs, `SwipeMonitor` filters workspace-swipe scroll
//! and momentum events iff both `Config::trackpad_swipe` and
//! `Config::trackpad_swipe_suppress_scroll` are enabled; otherwise it runs
//! `ListenOnly` (without `ScrollWheel` in its event mask) so Space-slide layout
//! holds still work with zero scroll interception.
//!
//! macOS can invalidate or disable the tap without telling it (seen across
//! long sessions with sleep and unlock), so a running session checks the tap
//! every [`SWIPE_HEALTH_INTERVAL`] and replaces an unhealthy one, also retrying
//! a failed install (#1033).

use super::*;

/// How often a running tiling session checks the trackpad tap (#1033).
pub(super) const SWIPE_HEALTH_INTERVAL: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum SwipeMonitorMode {
    /// Tiling is paused or Spaceman is exiting: drop any installed tap.
    Off,
    /// Tiling is active, without scroll filtering (`ListenOnly`, no `ScrollWheel`).
    ListenOnly,
    /// Tiling is active with workspace swipes and scroll suppression enabled.
    SuppressScroll,
}

#[must_use]
pub(super) const fn desired_swipe_monitor_mode(
    automatic: bool,
    exiting: bool,
    trackpad_swipe: bool,
    suppress_scroll: bool,
) -> SwipeMonitorMode {
    if !automatic || exiting {
        SwipeMonitorMode::Off
    } else if trackpad_swipe && suppress_scroll {
        SwipeMonitorMode::SuppressScroll
    } else {
        SwipeMonitorMode::ListenOnly
    }
}

/// Whether an installed monitor (`Some((suppresses_scroll, healthy))`) can stay
/// as it is; otherwise it is replaced or, when missing, installed again.
#[must_use]
pub(super) const fn keeps_swipe_monitor(
    installed: Option<(bool, bool)>,
    want_suppress: bool,
) -> bool {
    match installed {
        Some((suppresses, healthy)) => healthy && suppresses == want_suppress,
        None => false,
    }
}

impl MainThreadAgent {
    /// While tiling: periodically replaces a trackpad tap macOS stopped
    /// delivering to and retries an install that failed (#1033).
    pub(super) fn tick_swipe_health(&mut self, now: Instant) {
        if now < self.swipe_health_at {
            return;
        }
        self.swipe_health_at = now + SWIPE_HEALTH_INTERVAL;
        self.sync_swipe_monitor();
    }

    pub(super) fn sync_swipe_monitor(&mut self) {
        let mode = desired_swipe_monitor_mode(
            self.automatic,
            self.exit_intent.is_some(),
            self.trackpad_swipe,
            self.trackpad_swipe_suppress_scroll,
        );
        let want_suppress = match mode {
            SwipeMonitorMode::Off => {
                self.cancel_active_scrub();
                self.swipes = None;
                return;
            }
            SwipeMonitorMode::ListenOnly => false,
            SwipeMonitorMode::SuppressScroll => true,
        };
        let want_scrub = self.trackpad_swipe && self.swipe_scrub;
        if !want_scrub {
            self.cancel_active_scrub();
        }
        let installed = self
            .swipes
            .as_ref()
            .map(|monitor| (monitor.suppresses_scroll(), monitor.is_healthy()));
        if keeps_swipe_monitor(installed, want_suppress)
            && let Some(monitor) = &self.swipes
        {
            monitor.set_fingers(self.swipe_fingers);
            monitor.set_threshold(self.swipe_threshold);
            monitor.set_scrub_mode(want_scrub);
            return;
        }
        if installed.is_some_and(|(suppresses, healthy)| suppresses == want_suppress && !healthy) {
            log_event!("trackpad swipe listener stopped; reinstalling");
        }
        // Drop any previous tap before creating the replacement so WindowServer
        // never holds two Spaceman trackpad taps at once.
        self.cancel_active_scrub();
        self.swipes = None;
        let sender = self.actions_sender.clone();
        let wake = Arc::clone(&self.hotkey_wake);
        match macos::SwipeMonitor::install(
            self.swipe_fingers,
            self.swipe_threshold,
            want_scrub,
            want_suppress,
            move |event| dispatch_swipe_event(event, &sender, &*wake),
        ) {
            Ok(monitor) => {
                self.swipes = Some(monitor);
                self.swipe_install_failed = false;
            }
            Err(error) => {
                // Retried every health check; log only the first failure in a row.
                if !self.swipe_install_failed {
                    log_event!("trackpad swipes unavailable: {error}");
                }
                self.swipe_install_failed = true;
            }
        }
    }

    pub(super) fn set_swipe_threshold(&mut self, threshold: SwipeThreshold) {
        self.swipe_threshold = threshold;
        if let Some(swipes) = &self.swipes {
            swipes.set_threshold(threshold);
        }
    }
}

fn dispatch_swipe_event(
    event: macos::SwipeEvent,
    sender: &std::sync::mpsc::Sender<Action>,
    wake: impl FnOnce(),
) {
    let action = match event {
        macos::SwipeEvent::Step(swipe, fingers, point) => {
            Action::Worker(WorkerAction::Swipe(swipe, fingers, point))
        }
        macos::SwipeEvent::Scrub(scrub, point) => Action::SwipeScrub(scrub, point),
    };
    drop(sender.send(action));
    wake();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn monitor_is_off_whenever_paused_or_exiting_and_filters_only_when_swipes_and_suppression_run()
    {
        for trackpad_swipe in [false, true] {
            for suppress_scroll in [false, true] {
                assert_eq!(
                    desired_swipe_monitor_mode(false, false, trackpad_swipe, suppress_scroll),
                    SwipeMonitorMode::Off,
                    "paused must never install a swipe tap"
                );
                assert_eq!(
                    desired_swipe_monitor_mode(true, true, trackpad_swipe, suppress_scroll),
                    SwipeMonitorMode::Off,
                    "exiting must never keep a swipe tap"
                );
            }
        }

        assert_eq!(
            desired_swipe_monitor_mode(true, false, true, true),
            SwipeMonitorMode::SuppressScroll
        );
        assert_eq!(
            desired_swipe_monitor_mode(true, false, true, false),
            SwipeMonitorMode::ListenOnly
        );
        assert_eq!(
            desired_swipe_monitor_mode(true, false, false, true),
            SwipeMonitorMode::ListenOnly
        );
        assert_eq!(
            desired_swipe_monitor_mode(true, false, false, false),
            SwipeMonitorMode::ListenOnly
        );
    }

    #[test]
    fn an_unhealthy_or_missing_monitor_is_replaced_even_when_the_mode_is_unchanged() {
        for want_suppress in [false, true] {
            assert!(keeps_swipe_monitor(
                Some((want_suppress, true)),
                want_suppress
            ));
            assert!(
                !keeps_swipe_monitor(Some((want_suppress, false)), want_suppress),
                "a tap macOS disabled or invalidated must be replaced (#1033)"
            );
            assert!(
                !keeps_swipe_monitor(None, want_suppress),
                "a failed install must be retried"
            );
            assert!(!keeps_swipe_monitor(
                Some((!want_suppress, true)),
                want_suppress
            ));
        }
    }

    #[test]
    fn both_step_and_scrub_swipe_events_wake_the_run_loop() {
        let (tx, rx) = std::sync::mpsc::channel();
        let mut wakes = 0usize;
        dispatch_swipe_event(
            macos::SwipeEvent::Step(
                crate::swipe::Swipe::Left,
                crate::swipe::Fingers::Three,
                (100, 200),
            ),
            &tx,
            || wakes += 1,
        );
        assert_eq!(wakes, 1);
        assert!(matches!(
            rx.try_recv(),
            Ok(Action::Worker(WorkerAction::Swipe(
                crate::swipe::Swipe::Left,
                crate::swipe::Fingers::Three,
                (100, 200),
            )))
        ));

        dispatch_swipe_event(
            macos::SwipeEvent::Scrub(crate::swipe::ScrubEvent::Cancel, (100, 200)),
            &tx,
            || wakes += 1,
        );
        assert_eq!(wakes, 2);
        assert!(matches!(
            rx.try_recv(),
            Ok(Action::SwipeScrub(
                crate::swipe::ScrubEvent::Cancel,
                (100, 200)
            ))
        ));
    }
}
