//! `focus recent`: switch between the two most recently focused windows on the
//! focused workspace. The history is the Desk Switcher's cross-workspace MRU
//! (`WindowMru`), filtered to the workspace so this action never leaves it.

use super::super::commands::CommandOrigin;
use super::super::*;

impl<B: WorkspaceBackend> WorkspaceRuntime<B> {
    /// Focus the most recently focused window on the focused workspace other
    /// than the focused one, so pressing it again comes back. A workspace with
    /// no other live window (or no focused window) does nothing.
    pub(in crate::app) fn focus_recent(
        &mut self,
        outputs: macos::DisplayOutputs,
        cancelled: &AtomicBool,
    ) -> Result<CycleStatus, WorkerError> {
        let (focused, workspace) = match self.focused_cycle_workspace(&outputs, cancelled) {
            Ok(pair) => pair,
            Err(WorkerError::Cancelled) => return Err(WorkerError::Cancelled),
            Err(WorkerError::Message(_)) => return Ok(self.status(0, &outputs)),
        };
        let Some(target) = self.recent_on_workspace(&focused, workspace, &outputs) else {
            return Ok(self.status(0, &outputs));
        };
        // Record the window we are leaving even if the user clicked it right
        // before the next observation cycle, so a second press bounces back.
        self.note_mru_focus(&focused);
        self.focus_tile(Some(focused), &target, &outputs, CommandOrigin::Explicit)?;
        Ok(self.status(0, &outputs))
    }

    /// The most recently focused live window shown on `workspace` other than
    /// `focused`. Includes pinned windows currently standing on `workspace`
    /// (excluding parked or set-aside ones) and excludes home-owned pins whose
    /// live frame moved onto another visible display.
    fn recent_on_workspace(
        &mut self,
        focused: &crate::PhysicalWindowId,
        workspace: WorkspaceId,
        outputs: &macos::DisplayOutputs,
    ) -> Option<crate::PhysicalWindowId> {
        let visible = self.visible_workspaces(outputs);
        let candidates = self.shown_focus_candidates(workspace);
        let mut live = Vec::with_capacity(candidates.len());
        for window in candidates {
            if self.workspaces.is_pinned(&window)
                && self
                    .visible_workspace_under(&window, &visible)
                    .is_some_and(|shown| shown.workspace != workspace)
            {
                continue;
            }
            live.push(window);
        }

        // A pin shows on every workspace of its display without changing its
        // home, so add unparked, non-set-aside pins standing on this workspace.
        let foreign_pins: Vec<_> = self
            .focus
            .mru()
            .entries()
            .filter(|entry| {
                !live.contains(&entry.window)
                    && self.workspaces.is_pinned(&entry.window)
                    && !self.parked.contains_key(&entry.window)
            })
            .map(|entry| entry.window.clone())
            .collect();
        if !foreign_pins.is_empty() {
            let onscreen = self.backend.onscreen_window_frames();
            for window in foreign_pins {
                let visible_or_active = onscreen
                    .as_ref()
                    .is_none_or(|frames| frames.contains_key(&window.window_id))
                    || !self.backend.confirms_set_aside(&window);
                if visible_or_active
                    && self
                        .visible_workspace_under(&window, &visible)
                        .is_some_and(|shown| shown.workspace == workspace)
                {
                    live.push(window);
                }
            }
        }

        self.focus
            .mru()
            .entries()
            .find(|entry| &entry.window != focused && live.contains(&entry.window))
            .map(|entry| entry.window.clone())
    }
}
