//! Preserving a workspace's tiled layout across a macOS Space round trip (#826).
//!
//! Leaving a macOS desktop orders its windows out and releases their tiles so
//! they are not laid out beside the arriving desktop's windows (#431). Without
//! remembering the released layout, returning to that desktop with the exact
//! same live windows open re-adopts them from scratch in observation order,
//! scrambling nested Dwindle splits, manual rearrangements and split weights.
//!
//! Right before a Space slide releases a workspace's tiles on a display, their
//! slot bindings, layout tree, weights, Fullscreen Layout mode and focused-tile
//! intent are saved in memory under `(workspace, display_id)`. When a Space
//! slide brings the exact same live windows back onto that workspace and
//! display with no missing or extra windows and no uncertain observations, the
//! saved layout is restored in place; if any window closed, moved to another
//! Space, floated, joined another workspace, or a new window appeared, the
//! snapshot is discarded and ordinary tiling runs.

use super::*;
use crate::runtime::EngineSpaceSnapshot;

/// Mission Control supports at most 16 Desktop Spaces per display.
const MAX_DEPARTED_SPACES_PER_KEY: usize = 16;

#[derive(Default)]
pub(in crate::app) struct DepartedSpaces {
    by_target: HashMap<(WorkspaceId, String), Vec<DepartedSpaceSnapshot>>,
}

pub(in crate::app) struct PendingSpaceDeparture {
    workspace: WorkspaceId,
    display_id: String,
    snapshot: DepartedSpaceSnapshot,
}

struct DepartedSpaceSnapshot {
    windows: HashSet<crate::PhysicalWindowId>,
    engine: EngineSpaceSnapshot,
    deck: crate::workspace::DeckMode,
    last_focused: Option<crate::SlotId>,
    spacing: crate::spacing::Spacing,
    minimum_sizes: HashMap<crate::PhysicalWindowId, (i32, i32)>,
    constrained: HashMap<crate::PhysicalWindowId, (crate::Rect, crate::Rect)>,
}

impl DepartedSpaces {
    pub(in crate::app) fn clear(&mut self) {
        self.by_target.clear();
    }

    pub(in crate::app) fn forget_workspace(&mut self, workspace: WorkspaceId) {
        self.by_target.retain(|(ws, _), _| *ws != workspace);
    }

    pub(in crate::app) fn forget_window(&mut self, window: &crate::PhysicalWindowId) {
        self.by_target.retain(|_, snapshots| {
            snapshots.retain(|snapshot| !snapshot.windows.contains(window));
            !snapshots.is_empty()
        });
    }

    pub(in crate::app) fn note_displays_changed(&mut self, outputs: &macos::DisplayOutputs) {
        self.by_target.retain(|(_, display_id), snapshots| {
            let connected = outputs
                .displays()
                .iter()
                .any(|display| display.id == *display_id);
            if connected {
                for snapshot in snapshots {
                    snapshot.minimum_sizes.clear();
                    snapshot.constrained.clear();
                }
            }
            connected
        });
    }

    fn remove_intersecting(
        &mut self,
        keep_key: Option<&(WorkspaceId, String)>,
        windows: &HashSet<crate::PhysicalWindowId>,
    ) {
        if windows.is_empty() {
            return;
        }
        self.by_target.retain(|key, snapshots| {
            if keep_key != Some(key) {
                snapshots.retain(|snapshot| snapshot.windows.is_disjoint(windows));
            }
            !snapshots.is_empty()
        });
    }
}

fn eligible_for_workspace(
    workspaces: &Workspaces,
    window: &crate::PhysicalWindowId,
    workspace: WorkspaceId,
) -> bool {
    match workspaces.residency(window) {
        None => true,
        Some(crate::workspace::Residency::Tiled { workspace: owner }) => owner == workspace,
        Some(
            crate::workspace::Residency::Floating { .. }
            | crate::workspace::Residency::Scratchpad { .. },
        ) => false,
    }
}

fn complete_windows(observation: &crate::NativeObservation) -> HashSet<crate::PhysicalWindowId> {
    observation
        .applications
        .iter()
        .flat_map(|app| match app {
            crate::AppObservation::Complete { windows, .. } => windows.as_slice(),
            crate::AppObservation::Unavailable { .. }
            | crate::AppObservation::Terminated { .. } => &[],
        })
        .map(|window| window.id.clone())
        .collect()
}

impl<B: WorkspaceBackend> WorkspaceRuntime<B> {
    /// Snapshot `resolved`'s settled tiles right before a macOS Space slide
    /// releases them onto the desktop just left.
    pub(super) fn capture_departing_space(
        &mut self,
        resolved: &ResolvedWorkspace,
        scoped_observation: &crate::NativeObservation,
        settings: &Settings,
        server_frames: Option<&HashMap<u32, crate::Rect>>,
        onscreen_frames: Option<&HashMap<u32, crate::Rect>>,
    ) -> Option<PendingSpaceDeparture> {
        if scoped_observation.mouse_down || !self.space_slide_just_settled() {
            return None;
        }
        let (server_frames, onscreen_frames) = (server_frames?, onscreen_frames?);
        let workspace = resolved.workspace;
        let engine = self.workspaces.engine(workspace).space_snapshot()?;
        let observed_here = complete_windows(scoped_observation);
        let unavailable_apps: HashSet<_> = scoped_observation
            .applications
            .iter()
            .filter_map(|app| match app {
                crate::AppObservation::Unavailable { app, .. } => Some(app),
                _ => None,
            })
            .collect();
        let mut windows = HashSet::with_capacity(engine.slots.len());
        for (_, window) in &engine.slots {
            if unavailable_apps.contains(&window.app)
                || observed_here.contains(window)
                || !server_frames.contains_key(&window.window_id)
                || onscreen_frames.contains_key(&window.window_id)
                || self.parked.contains_key(window)
                || self.backend.confirms_set_aside(window)
                || self.backend.confirms_native_fullscreen(window)
                || !self.backend.is_process_running(&window.app)
            {
                return None;
            }
            windows.insert(window.clone());
        }
        let minimum_sizes = windows
            .iter()
            .filter_map(|window| {
                self.minimum_sizes
                    .get(window)
                    .copied()
                    .map(|min| (window.clone(), min))
            })
            .collect();
        let constrained_table = &self.constrained[workspace.index()];
        let constrained = windows
            .iter()
            .filter_map(|window| {
                constrained_table
                    .get(window)
                    .copied()
                    .map(|pair| (window.clone(), pair))
            })
            .collect();
        Some(PendingSpaceDeparture {
            workspace,
            display_id: resolved.display_id.clone(),
            snapshot: DepartedSpaceSnapshot {
                windows,
                engine,
                deck: self.workspaces.deck(workspace),
                last_focused: self.workspaces.last_focused_tile(workspace),
                spacing: settings.spacing,
                minimum_sizes,
                constrained,
            },
        })
    }

    fn prune_departed_spaces(&mut self, server_frames: Option<&HashMap<u32, crate::Rect>>) {
        let backend = &mut self.backend;
        let workspaces = &self.workspaces;
        let parked = &self.parked;
        self.space_transition
            .departed_layouts
            .by_target
            .retain(|(workspace, _), snapshots| {
                snapshots.retain(|snapshot| {
                    snapshot.windows.iter().all(|window| {
                        backend.is_process_running(&window.app)
                            && server_frames
                                .is_none_or(|frames| frames.contains_key(&window.window_id))
                            && eligible_for_workspace(workspaces, window, *workspace)
                            && !parked.contains_key(window)
                    })
                });
                !snapshots.is_empty()
            });
    }

    /// Restore a saved Space layout on `(resolved.workspace, resolved.display_id)`
    /// when a settled Space return presents the exact same set of live windows;
    /// discard any saved layout whose windows reappeared with changes.
    pub(super) fn try_restore_departed_space(
        &mut self,
        resolved: &ResolvedWorkspace,
        ticket: crate::CycleTicket,
        scoped_observation: &crate::NativeObservation,
        settings: &Settings,
        server_frames: Option<&HashMap<u32, crate::Rect>>,
        onscreen_frames: Option<&HashMap<u32, crate::Rect>>,
    ) -> Result<Option<(crate::Reconciliation, bool)>, String> {
        if scoped_observation.mouse_down
            || self.space_transition.departed_layouts.by_target.is_empty()
        {
            return Ok(None);
        }
        self.prune_departed_spaces(server_frames);
        let key = (resolved.workspace, resolved.display_id.clone());
        let observed_here = complete_windows(scoped_observation);
        self.space_transition
            .departed_layouts
            .remove_intersecting(Some(&key), &observed_here);
        let has_unavailable = scoped_observation
            .applications
            .iter()
            .any(|app| matches!(app, crate::AppObservation::Unavailable { .. }));
        if has_unavailable || observed_here.is_empty() {
            return Ok(None);
        }
        let Some(snapshots) = self
            .space_transition
            .departed_layouts
            .by_target
            .get_mut(&key)
        else {
            return Ok(None);
        };
        let matching: Vec<_> = snapshots
            .extract_if(.., |snapshot| !snapshot.windows.is_disjoint(&observed_here))
            .collect();
        if snapshots.is_empty() {
            self.space_transition
                .departed_layouts
                .by_target
                .remove(&key);
        }
        if matching.is_empty() {
            return Ok(None);
        }
        let workspace = resolved.workspace;
        // A desktop swipe shows the returning windows before the tiles of the
        // desktop being left go off screen, and a cycle can run then before
        // the swipe's hold starts. That mix is not a changed window set: keep
        // the saved layout for the settled pass instead of discarding it and
        // tiling the returning windows afresh in observation order (#842).
        let departing_on_screen = self
            .workspaces
            .engine(workspace)
            .model()
            .workspace
            .slots
            .iter()
            .any(|slot| {
                let existing = slot.identity_window();
                !matching
                    .iter()
                    .any(|snapshot| snapshot.windows.contains(existing))
                    && !self.parked.contains_key(existing)
                    && (observed_here.contains(existing)
                        || onscreen_frames
                            .is_some_and(|onscreen| onscreen.contains_key(&existing.window_id)))
            });
        if departing_on_screen {
            self.space_transition
                .departed_layouts
                .by_target
                .entry(key)
                .or_default()
                .extend(matching);
            return Ok(None);
        }
        let slide_settled = self.space_slide_just_settled();
        let Ok([snapshot]) = <[DepartedSpaceSnapshot; 1]>::try_from(matching) else {
            log_event!(
                "space slide: workspace {workspace} on {} discarded departed Space layouts (merged windows)",
                resolved.display_id
            );
            return Ok(None);
        };
        let no_slot_conflict = self
            .workspaces
            .engine(workspace)
            .model()
            .workspace
            .slots
            .iter()
            .all(|slot| {
                let existing = slot.identity_window();
                snapshot.windows.contains(existing)
                    || (!self.parked.contains_key(existing)
                        && !observed_here.contains(existing)
                        && onscreen_frames
                            .is_some_and(|onscreen| !onscreen.contains_key(&existing.window_id)))
            });
        if !slide_settled || snapshot.windows != observed_here || !no_slot_conflict {
            log_event!(
                "space slide: workspace {workspace} on {} discarded departed Space layout (windows changed)",
                resolved.display_id
            );
            return Ok(None);
        }

        let count = snapshot.windows.len();
        let spacing_changed = snapshot.spacing != settings.spacing;
        let reconciliation = self
            .workspaces
            .engine_mut(workspace)
            .accept_space_restore(ticket, scoped_observation, settings, snapshot.engine)
            .map_err(|error| format!("stale workspace cycle: {error:?}"))?;
        self.workspaces
            .restore_last_focused_tile(workspace, snapshot.last_focused);
        self.workspaces.set_deck(workspace, snapshot.deck);
        self.fullscreen_set_aside.remove(&workspace);
        self.clear_fullscreen_restore_if_inactive(workspace);
        for (window, min) in snapshot.minimum_sizes {
            self.minimum_sizes.entry(window).or_insert(min);
        }
        for (window, pair) in snapshot.constrained {
            self.constrained[workspace.index()]
                .entry(window)
                .or_insert(pair);
        }
        log_event!(
            "space slide: workspace {workspace} on {} restored {count} tile(s)",
            resolved.display_id
        );
        Ok(Some((reconciliation, spacing_changed)))
    }

    pub(super) fn commit_departing_space(&mut self, departing: Option<PendingSpaceDeparture>) {
        let Some(PendingSpaceDeparture {
            workspace,
            display_id,
            snapshot,
        }) = departing
        else {
            return;
        };
        let bound_now: HashSet<_> = self
            .workspaces
            .engine(workspace)
            .bound_windows()
            .into_iter()
            .collect();
        if !snapshot.windows.is_disjoint(&bound_now) {
            return;
        }
        self.space_transition
            .departed_layouts
            .remove_intersecting(None, &snapshot.windows);
        let snapshots = self
            .space_transition
            .departed_layouts
            .by_target
            .entry((workspace, display_id))
            .or_default();
        snapshots.push(snapshot);
        if snapshots.len() > MAX_DEPARTED_SPACES_PER_KEY {
            snapshots.remove(0);
        }
    }
}
