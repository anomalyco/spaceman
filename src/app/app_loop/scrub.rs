//! Main-thread interactive workspace scrub session (`[labs] swipe_scrub`, #831).
//!
//! While fingers move across the trackpad, this module updates the Workspace HUD
//! directly from the cached `UiSwitcherSnapshot` without touching the worker,
//! Accessibility, or window focus. On release, it queues at most one
//! `WorkerAction::SelectWorkspace` straight to the highlighted workspace.

use super::*;
use crate::swipe::ScrubEvent;

/// Maximum visual rubber-band overshoot past the first or last workspace (in cell steps).
pub(crate) const SCRUB_MAX_OVERSHOOT: f32 = 0.28;

/// Safety net: if macOS drops the final lift event and nothing else arrives, auto-cancel
/// an open HUD scrub after this long so the HUD can never stay wedged open.
const SCRUB_IDLE_TIMEOUT: Duration = Duration::from_secs(4);

pub(super) struct ActiveScrub {
    display_id: String,
    row: UiHudDisplay,
    start_index: usize,
    start_workspace: WorkspaceId,
    last_event_at: Instant,
}

/// Maps continuous `progress` (in workspace steps) and discrete `target_offset` from
/// `start_index` within `len` workspaces into:
/// - `position`: continuous index in `[-SCRUB_MAX_OVERSHOOT, (len - 1) + SCRUB_MAX_OVERSHOOT]`
///   with C1-smooth asymptotic rubber-banding past both ends.
/// - `selected_index`: clamped discrete workspace index in `0..len`.
#[must_use]
pub(super) fn scrub_position(
    start_index: usize,
    len: usize,
    progress: f32,
    target_offset: isize,
) -> (f32, usize) {
    debug_assert!(len > 0);
    let max_idx = len.saturating_sub(1);
    let max_f = max_idx as f32;
    let raw = start_index as f32 + progress;
    let position = if raw < 0.0 {
        let over = -raw;
        -(SCRUB_MAX_OVERSHOOT * over / (over + SCRUB_MAX_OVERSHOOT))
    } else if raw > max_f {
        let over = raw - max_f;
        max_f + (SCRUB_MAX_OVERSHOOT * over / (over + SCRUB_MAX_OVERSHOOT))
    } else {
        raw
    };
    let selected_index = (start_index as isize + target_offset).clamp(0, max_idx as isize) as usize;
    (position, selected_index)
}

impl MainThreadAgent {
    pub(super) fn handle_swipe_scrub(&mut self, event: ScrubEvent, point: (i32, i32)) {
        if !self.automatic || !self.trackpad_swipe || !self.swipe_scrub || self.command_tab_open() {
            self.cancel_active_scrub();
            return;
        }
        match event {
            ScrubEvent::Update {
                progress,
                target_offset,
            } => {
                if self.active_scrub.is_none() {
                    if crate::app::input::should_ignore_swipe(
                        macos::mouse_down(),
                        self.mouse_was_down,
                        self.gesture_tracker.is_active(),
                    ) {
                        return;
                    }
                    let Ok(outputs) = macos::outputs() else {
                        return;
                    };
                    let display_id = outputs.display_for_point(point).id.clone();
                    let Some(switcher) = self.bridge.switcher() else {
                        return;
                    };
                    let Some(display) = switcher.displays.iter().find(|d| d.id == display_id)
                    else {
                        return;
                    };
                    if display.workspaces.is_empty() {
                        return;
                    }
                    let start_index = display
                        .visible
                        .and_then(|v| display.workspaces.iter().position(|w| w.workspace == v))
                        .unwrap_or(0);
                    let start_workspace = display.workspaces[start_index].workspace;
                    self.active_scrub = Some(ActiveScrub {
                        display_id,
                        row: display.to_hud_display(),
                        start_index,
                        start_workspace,
                        last_event_at: Instant::now(),
                    });
                }
                let Some(scrub) = self.active_scrub.as_mut() else {
                    return;
                };
                scrub.last_event_at = Instant::now();
                let (position, selected_index) = scrub_position(
                    scrub.start_index,
                    scrub.row.workspaces.len(),
                    progress,
                    target_offset,
                );
                let selected = scrub.row.workspaces[selected_index].workspace;
                self.bridge.publish_hud_scrub(UiHudScrub::Active {
                    row: scrub.row.clone(),
                    position,
                    selected,
                });
            }
            ScrubEvent::Commit { steps } => {
                let Some(scrub) = self.active_scrub.take() else {
                    return;
                };
                let max_idx = scrub.row.workspaces.len().saturating_sub(1);
                let target_index =
                    (scrub.start_index as isize + steps).clamp(0, max_idx as isize) as usize;
                let target = scrub.row.workspaces[target_index].workspace;
                if target != scrub.start_workspace {
                    self.bridge.publish_hud_scrub(UiHudScrub::Commit {
                        display_id: scrub.display_id,
                        target,
                    });
                    self.queue_worker_input(QueuedInput::Action(WorkerAction::SelectWorkspace(
                        target,
                    )));
                } else {
                    self.bridge.publish_hud_scrub(UiHudScrub::Cancel {
                        display_id: scrub.display_id,
                    });
                }
            }
            ScrubEvent::Cancel => self.cancel_active_scrub(),
        }
    }

    pub(super) fn cancel_active_scrub(&mut self) {
        if let Some(scrub) = self.active_scrub.take() {
            self.bridge.publish_hud_scrub(UiHudScrub::Cancel {
                display_id: scrub.display_id,
            });
        }
    }

    pub(super) fn tick_scrub(&mut self) {
        if self
            .active_scrub
            .as_ref()
            .is_some_and(|scrub| scrub.last_event_at.elapsed() >= SCRUB_IDLE_TIMEOUT)
        {
            self.cancel_active_scrub();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scrub_position_maps_interior_linearly_and_rubber_bands_both_ends() {
        // Interior travel from index 1 across 4 workspaces [0, 1, 2, 3].
        let (pos, sel) = scrub_position(1, 4, 0.35, 0);
        assert!((pos - 1.35).abs() < 1e-5);
        assert_eq!(sel, 1);

        let (pos, sel) = scrub_position(1, 4, 1.60, 2);
        assert!((pos - 2.60).abs() < 1e-5);
        assert_eq!(sel, 3);

        // Past right boundary: selected clamps to 3, visual position rubber-bands strictly
        // inside (3.0, 3.0 + SCRUB_MAX_OVERSHOOT).
        let (pos_small, sel_small) = scrub_position(3, 4, SCRUB_MAX_OVERSHOOT, 0);
        assert_eq!(sel_small, 3);
        let expected_half = 3.0 + SCRUB_MAX_OVERSHOOT / 2.0;
        assert!(
            (pos_small - expected_half).abs() < 1e-4,
            "pos={pos_small}, expected={expected_half}"
        );

        let (pos_huge, sel_huge) = scrub_position(3, 4, 50.0, 50);
        assert_eq!(sel_huge, 3);
        assert!(pos_huge > 3.25 && pos_huge < 3.0 + SCRUB_MAX_OVERSHOOT);

        // Past left boundary: selected clamps to 0, visual position rubber-bands strictly
        // inside (-SCRUB_MAX_OVERSHOOT, 0.0).
        let (pos_left, sel_left) = scrub_position(0, 4, -50.0, -50);
        assert_eq!(sel_left, 0);
        assert!(pos_left < -0.25 && pos_left > -SCRUB_MAX_OVERSHOOT);
    }

    #[test]
    fn single_workspace_display_stays_clamped_at_zero() {
        let (pos, sel) = scrub_position(0, 1, 1.0, 1);
        assert_eq!(sel, 0);
        assert!(pos > 0.0 && pos < SCRUB_MAX_OVERSHOOT);
    }
}
