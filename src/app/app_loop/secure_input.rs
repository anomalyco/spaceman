//! Secure Event Input pausing shortcuts: the toast when it swallows a ⌥ press, the menu bar
//! line while it lasts, keyboard tap shutdowns, and their log and journal lines. The decisions
//! are pure and live in [`crate::app::secure_input`].

use std::sync::atomic::AtomicBool;

use super::*;
use crate::{
    app::secure_input::{self as decide, Change, SecureInputWatch},
    journal::{JournalEvent, JournalLine, SecureInputState, TapDisabledReason},
    macos::{TapDisabled, secure_input::Holder},
};

/// The least time between two journaled tap shutdowns: a stalled main thread can trip the
/// timeout over and over.
const TAP_REPORT_INTERVAL: Duration = Duration::from_secs(60);

#[derive(Debug, Default)]
pub(super) struct ShortcutPause {
    watch: SecureInputWatch,
    /// The menu bar line on show.
    shown: Option<String>,
    last_tap_report: Option<Instant>,
    /// Tap shutdowns since the last report.
    unreported_taps: usize,
}

impl MainThreadAgent {
    /// Whether any registered shortcut stops working while Secure Input is held.
    fn shortcuts_pause_under_secure_input(&self) -> bool {
        self.hotkeys
            .as_ref()
            .is_some_and(Hotkeys::pause_under_secure_input)
    }

    /// Reads Secure Input (about 3 ns) and keeps the menu bar line in step with it.
    pub(super) fn tick_secure_input(&mut self) {
        let enabled = macos::secure_input::enabled();
        let change =
            self.shortcut_pause
                .watch
                .poll(Instant::now(), enabled, macos::secure_input::holder);
        match change {
            Some(Change::Long { holder, held }) => {
                log_event!(
                    "secure input: held by {} for {} ms; shortcuts without ⌃ or ⌘ are paused",
                    decide::describe(holder.as_ref()),
                    held.as_millis()
                );
                journal_secure_input(SecureInputState::Begin, holder.as_ref(), Some(held));
            }
            Some(Change::Ended { holder, held }) => {
                log_event!(
                    "secure input: released by {} after {}",
                    decide::describe(holder.as_ref()),
                    crate::journal::human_duration(duration_ms(held))
                );
                journal_secure_input(SecureInputState::End, holder.as_ref(), Some(held));
            }
            None => {}
        }
        let line = if self.shortcuts_pause_under_secure_input() {
            self.shortcut_pause
                .watch
                .long_holder()
                .map(decide::status_line)
        } else {
            None
        };
        if line != self.shortcut_pause.shown {
            status_item::set_secure_input(line.as_deref());
            self.shortcut_pause.shown = line;
        }
    }

    /// Option went down: when Secure Input swallows the shortcut it starts, say so at once.
    pub(super) fn option_down(&mut self, modifiers: u32) {
        let pause = self.shortcuts_pause_under_secure_input();
        let Some(blocked) = self.shortcut_pause.watch.option_pressed(
            Instant::now(),
            macos::secure_input::enabled(),
            modifiers,
            pause,
            macos::secure_input::holder,
        ) else {
            return;
        };
        if blocked.toast {
            let message = decide::toast_message(blocked.holder.as_ref());
            self.bridge.publish_toast(UiHudToast::paused(message));
        }
        if blocked.journal {
            log_event!(
                "secure input: a ⌥ press reached the focused app instead of a shortcut; held by {}",
                decide::describe(blocked.holder.as_ref())
            );
            journal_secure_input(SecureInputState::Blocked, blocked.holder.as_ref(), None);
        }
    }

    /// macOS turned the keyboard tap off; `KeyMonitor` already turned it back on.
    pub(super) fn key_tap_disabled(&mut self, reason: TapDisabled) {
        let reason = match reason {
            TapDisabled::Timeout => TapDisabledReason::Timeout,
            TapDisabled::UserInput => TapDisabledReason::UserInput,
        };
        // The tap missed presses while it was off, so a pending one proves nothing.
        self.hotkey_delivery.clear();
        let now = Instant::now();
        let pause = &mut self.shortcut_pause;
        if pause
            .last_tap_report
            .is_some_and(|last| now.saturating_duration_since(last) < TAP_REPORT_INTERVAL)
        {
            pause.unreported_taps += 1;
            return;
        }
        pause.last_tap_report = Some(now);
        let earlier = std::mem::take(&mut pause.unreported_taps);
        if earlier > 0 {
            log_event!(
                "key tap: macOS turned it off ({}), {earlier} more times since the last report; turned back on",
                reason.label()
            );
        } else {
            log_event!(
                "key tap: macOS turned it off ({}); turned back on",
                reason.label()
            );
        }
        journal(JournalEvent::EventTapDisabled { reason });
    }
}

fn duration_ms(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

fn journal_secure_input(state: SecureInputState, holder: Option<&Holder>, held: Option<Duration>) {
    journal(JournalEvent::SecureInput {
        state,
        pid: holder.map(|holder| holder.pid),
        app: holder.and_then(|holder| holder.name.clone()),
        duration_ms: held.map(duration_ms),
    });
}

/// Appends to the arrangement journal from the main thread; these events are rare.
fn journal(event: JournalEvent) {
    static FAILED: AtomicBool = AtomicBool::new(false);
    let line = JournalLine {
        t: crate::journal::unix_millis(),
        event,
    };
    let result = crate::journal::default_paths()
        .ok_or_else(|| "HOME is unavailable".to_owned())
        .and_then(|(path, rotated)| crate::journal::append(&path, &rotated, &line));
    match result {
        Ok(()) => FAILED.store(false, Ordering::Relaxed),
        // Log the first failure of a run, not every event.
        Err(error) if !FAILED.swap(true, Ordering::Relaxed) => {
            log_event!("arrangement journal unavailable: {error}");
        }
        Err(_) => {}
    }
}
