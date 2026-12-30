use super::super::*;
use super::INACCESSIBLE_GRACE;

/// Outcome of checking an Accessibility `Gone` report against the process and
/// WindowServer.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum GoneCheck {
    /// Process exited, WindowServer omitted the window, or an unparked window
    /// exhausted [`INACCESSIBLE_GRACE`] while awake and unlocked.
    Confirmed,
    /// A readable WindowServer still lists the window (and for a parked window,
    /// the session is awake and unlocked, so it is in `inaccessible_since`).
    Listed,
    /// WindowServer could not be read, or (for a parked window) displays are
    /// asleep or the screen is locked.
    Unreadable,
}

impl<B: WorkspaceBackend> WorkspaceRuntime<B> {
    /// Whether an Accessibility "gone" for `window` is real: the window
    /// server no longer lists it, its process exited, or Accessibility has
    /// failed to find it for [`INACCESSIBLE_GRACE`] of continuous checks while
    /// a display is awake and the screen is unlocked. Time with every display
    /// asleep (#739) or on the lock screen never counts, and neither does a gap
    /// longer than the grace between two checks: background retiles pause
    /// while the displays sleep, so a grace started during a brief wake must
    /// not run out on the first check after the next one (#961). A parked
    /// window never times out: Accessibility cannot reach a window on another
    /// macOS desktop, and dropping its recovery frame would strand it off
    /// screen (#328), so only the window server or its process may retire it.
    pub(super) fn confirm_gone(&mut self, window: &crate::PhysicalWindowId) -> bool {
        self.confirm_gone_with(window, None)
    }

    pub(in crate::app) fn clear_inaccessible(&mut self, window: &crate::PhysicalWindowId) {
        self.inaccessible_since.remove(window);
        self.inaccessible_restore_failures.remove(window);
    }

    pub(super) fn note_inaccessible_restore_failure(
        &mut self,
        window: &crate::PhysicalWindowId,
        was_inaccessible: bool,
    ) {
        let inaccessible = &self.inaccessible_since;
        self.inaccessible_restore_failures
            .retain(|candidate, _| inaccessible.contains_key(candidate));
        if !self.inaccessible_since.contains_key(window) {
            return;
        }
        let next = if was_inaccessible {
            self.inaccessible_restore_failures
                .get(window)
                .copied()
                .unwrap_or(0)
                .saturating_add(1)
        } else {
            1
        };
        self.inaccessible_restore_failures
            .insert(window.clone(), next);
    }

    /// Whether a restore retry for `window` is still waiting on its throttle.
    /// Reachable windows wait [`RESTORE_RETRY_INTERVAL`]; `inaccessible_since`
    /// windows back off exponentially (`1s` to [`INACCESSIBLE_RESTORE_RETRY_MAX`])
    /// and reset immediately when macOS reports a Space change or swipe gesture
    /// at or after the last attempt (#968).
    pub(super) fn restore_retry_throttled(
        &mut self,
        window: &crate::PhysicalWindowId,
        now: Instant,
        space_changed_at: Option<Instant>,
        space_gesture_at: Option<Instant>,
    ) -> bool {
        let Some(attempted_at) = self.parked.last_write(window) else {
            return false;
        };
        if !self.inaccessible_since.contains_key(window) {
            return now.saturating_duration_since(attempted_at) < RESTORE_RETRY_INTERVAL;
        }
        let space_moved = space_changed_at.is_some_and(|at| at >= attempted_at)
            || space_gesture_at.is_some_and(|at| at >= attempted_at);
        if space_moved {
            self.inaccessible_restore_failures.remove(window);
            return false;
        }
        let failures = self
            .inaccessible_restore_failures
            .get(window)
            .copied()
            .unwrap_or(1)
            .max(1);
        let delay = RESTORE_RETRY_INTERVAL
            .saturating_mul(1u32 << (failures - 1).min(8))
            .min(INACCESSIBLE_RESTORE_RETRY_MAX);
        now.saturating_duration_since(attempted_at) < delay
    }

    pub(super) fn confirm_gone_with(
        &mut self,
        window: &crate::PhysicalWindowId,
        server_frames: Option<&HashMap<u32, crate::Rect>>,
    ) -> bool {
        self.confirm_gone_outcome(window, server_frames) == GoneCheck::Confirmed
    }

    pub(super) fn confirm_gone_outcome(
        &mut self,
        window: &crate::PhysicalWindowId,
        server_frames: Option<&HashMap<u32, crate::Rect>>,
    ) -> GoneCheck {
        if !self.backend.is_process_running(&window.app) {
            self.clear_inaccessible(window);
            self.inaccessible_checked.remove(window);
            return GoneCheck::Confirmed;
        }
        let mut server_unreadable = false;
        let missing_from_server = match server_frames {
            Some(frames) if !frames.is_empty() => !frames.contains_key(&window.window_id),
            // An empty map may stand in for an unreadable snapshot, so verify
            // against the live fallback before treating a window as absent.
            _ => {
                if self.backend.window_server_frame(window).is_some() {
                    false
                } else {
                    match self.backend.window_server_frames() {
                        Some(frames) => !frames.contains_key(&window.window_id),
                        None => {
                            server_unreadable = true;
                            false
                        }
                    }
                }
            }
        };
        if missing_from_server {
            self.clear_inaccessible(window);
            self.inaccessible_checked.remove(window);
            return GoneCheck::Confirmed;
        }
        if self.parked.contains_key(window) {
            if server_unreadable || self.backend.displays_asleep() || self.backend.screen_locked() {
                return GoneCheck::Unreadable;
            }
            if !self.inaccessible_since.contains_key(window) {
                log_event!(
                    "keeping recovery for {:?}: Accessibility cannot reach it but the window server lists it (another macOS desktop?); it restores once that desktop is shown",
                    window
                );
                let now = self.backend.now();
                self.inaccessible_since.insert(window.clone(), now);
            }
            return GoneCheck::Listed;
        }
        if server_unreadable {
            if let Some(since) = self.inaccessible_since.get_mut(window) {
                let now = self.backend.now();
                *since = now;
                self.inaccessible_checked.insert(window.clone(), now);
            }
            return GoneCheck::Unreadable;
        }
        let now = self.backend.now();
        let since = *self
            .inaccessible_since
            .entry(window.clone())
            .or_insert_with(|| {
                log_event!(
                    "keeping {:?}: Accessibility cannot find it but the window server still lists it",
                    window
                );
                now
            });
        let inaccessible = &self.inaccessible_since;
        self.inaccessible_checked
            .retain(|checked, _| inaccessible.contains_key(checked));
        let last_checked = self.inaccessible_checked.insert(window.clone(), now);
        let unchecked_gap =
            last_checked.is_some_and(|at| now.saturating_duration_since(at) > INACCESSIBLE_GRACE);
        if unchecked_gap || self.backend.displays_asleep() || self.backend.screen_locked() {
            // Asleep or locked, Accessibility misses windows that are still
            // there; a background wake must not run out the grace (#739), nor
            // a grace left over from a brief earlier wake (#961). It restarts
            // once a display is awake and unlocked to recheck.
            self.inaccessible_since.insert(window.clone(), now);
            return GoneCheck::Listed;
        }
        if now.saturating_duration_since(since) < INACCESSIBLE_GRACE {
            return GoneCheck::Listed;
        }
        log_event!(
            "forgetting {:?}: inaccessible for {}s although the window server lists it",
            window,
            INACCESSIBLE_GRACE.as_secs()
        );
        self.clear_inaccessible(window);
        self.inaccessible_checked.remove(window);
        GoneCheck::Confirmed
    }
}
