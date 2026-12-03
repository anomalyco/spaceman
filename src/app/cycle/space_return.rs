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
//!
//! A cycle that runs mid-swipe, before the swipe's hold starts, can see the
//! returning windows beside the departing desktop's still-visible tiles. It
//! tiles them together, so by the settled pass the departing layout is gone.
//! That cycle saves the departing tiles' untouched layout provisionally, and
//! the settled pass commits it when its own capture cannot (#845). Later
//! mid-swipe cycles that still see the departing tiles keep that save rather
//! than dropping it (#848), and an unrelated app's unavailable observation
//! does not skip it (#850). A cycle that already sees the departing tiles off
//! screen, with their apps not yet reported, saves the same way (#851). When
//! the arriving desktop has no saved layout, an early cycle that sees its
//! windows arrive from off screen beside the departing tiles saves the same
//! provisional layout before tiling them together (#857).
//!
//! A Control+arrow return brings the exact same windows on screen moments
//! before macOS reports the Space change, so no hold covers the cycle that
//! sees them and the previous slide no longer counts as just settled. That
//! cycle keeps the saved layout for the pass after the report instead of
//! discarding it, for at most [`PRE_REPORT_HOLD`] (#862).

use super::*;
use crate::runtime::EngineSpaceSnapshot;

/// Mission Control supports at most 16 Desktop Spaces per display.
const MAX_DEPARTED_SPACES_PER_KEY: usize = 16;

/// How long a provisional save from a cycle that saw arriving windows stays
/// the one to keep while the slide that brought them finishes (#848, #857).
const PROVISIONAL_FRESH: Duration = Duration::from_secs(4);

/// How long a saved layout whose exact windows came back on screen before
/// macOS reported the Space change waits for that report to settle (#862).
const PRE_REPORT_HOLD: Duration = Duration::from_secs(4);

#[derive(Default)]
pub(in crate::app) struct DepartedSpaces {
    by_target: HashMap<(WorkspaceId, String), Vec<DepartedSpaceSnapshot>>,
    /// The departing tiles' layout saved by a mid-swipe cycle right before it
    /// tiled them beside the returning windows (#845).
    provisional: HashMap<(WorkspaceId, String), DepartedSpaceSnapshot>,
    /// Tile positions of windows released for native fullscreen (#874).
    pub(super) fullscreen_tiles: super::fullscreen_return::FullscreenTiles,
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
    saved_at: Instant,
    /// When a cycle first saw these exact windows back on screen with no
    /// slide just settled, keeping the layout for the coming report (#862).
    awaiting_report_since: Option<Instant>,
}

impl DepartedSpaces {
    pub(in crate::app) fn clear(&mut self) {
        self.by_target.clear();
        self.provisional.clear();
        self.fullscreen_tiles.clear();
    }

    pub(in crate::app) fn forget_workspace(&mut self, workspace: WorkspaceId) {
        self.by_target.retain(|(ws, _), _| *ws != workspace);
        self.provisional.retain(|(ws, _), _| *ws != workspace);
        self.fullscreen_tiles.forget_workspace(workspace);
    }

    pub(in crate::app) fn forget_window(&mut self, window: &crate::PhysicalWindowId) {
        self.by_target.retain(|_, snapshots| {
            snapshots.retain(|snapshot| !snapshot.windows.contains(window));
            !snapshots.is_empty()
        });
        self.provisional
            .retain(|_, snapshot| !snapshot.windows.contains(window));
        self.fullscreen_tiles.forget_window(window);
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
        // A provisional layout belongs to one swipe; a display change ends it.
        self.provisional.clear();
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
        let key = (resolved.workspace, resolved.display_id.clone());
        let provisional = self
            .space_transition
            .departed_layouts
            .provisional
            .remove(&key);
        let observed_here = complete_windows(scoped_observation);
        if let Some(departure) = self.capture_settled_departure(
            resolved,
            scoped_observation,
            settings,
            &observed_here,
            server_frames,
            onscreen_frames,
        ) {
            return Some(departure);
        }
        // A mid-swipe cycle tiled the returning windows beside these tiles
        // (or retired them early) before the hold started, so the engine no
        // longer holds the departing layout alone; commit the one saved right
        // before that cycle (#845).
        let snapshot = provisional?;
        let now = self.backend.now();
        if now >= snapshot.saved_at + PROVISIONAL_FRESH {
            return None;
        }
        if !snapshot.windows.iter().all(|window| {
            eligible_for_workspace(&self.workspaces, window, resolved.workspace)
                && !self.parked.contains_key(window)
        }) {
            return None;
        }
        if snapshot.windows.iter().all(|window| {
            self.departed_off_screen(
                window,
                scoped_observation,
                &observed_here,
                server_frames,
                onscreen_frames,
            )
        }) {
            log_event!(
                "space slide: workspace {} on {} saved departing layout from before a mid-swipe cycle",
                resolved.workspace,
                resolved.display_id
            );
            return Some(PendingSpaceDeparture {
                workspace: resolved.workspace,
                display_id: resolved.display_id.clone(),
                snapshot,
            });
        }
        // Another mid-swipe cycle still sees the departing tiles; the engine
        // is already mixed, so this save cannot be redone. Keep it while those
        // tiles stay bound and fresh for the pass that sees them leave (#848).
        let bound: HashSet<_> = self
            .workspaces
            .engine(resolved.workspace)
            .bound_windows()
            .into_iter()
            .collect();
        if snapshot.windows.is_subset(&bound) {
            self.space_transition
                .departed_layouts
                .provisional
                .insert(key, snapshot);
        }
        None
    }

    /// Whether `window`, a tile of the desktop just left, is now off screen on
    /// it: alive, unobserved, known to the window server but not on screen,
    /// and neither parked, set aside, nor in native fullscreen.
    fn departed_off_screen(
        &mut self,
        window: &crate::PhysicalWindowId,
        scoped_observation: &crate::NativeObservation,
        observed_here: &HashSet<crate::PhysicalWindowId>,
        server_frames: &HashMap<u32, crate::Rect>,
        onscreen_frames: &HashMap<u32, crate::Rect>,
    ) -> bool {
        let app_unavailable = scoped_observation.applications.iter().any(|app| {
            matches!(app, crate::AppObservation::Unavailable { app, .. } if *app == window.app)
        });
        !(app_unavailable
            || observed_here.contains(window)
            || !server_frames.contains_key(&window.window_id)
            || onscreen_frames.contains_key(&window.window_id)
            || self.parked.contains_key(window)
            || self.backend.confirms_set_aside(window)
            || self.backend.confirms_native_fullscreen(window)
            || !self.backend.is_process_running(&window.app))
    }

    fn capture_settled_departure(
        &mut self,
        resolved: &ResolvedWorkspace,
        scoped_observation: &crate::NativeObservation,
        settings: &Settings,
        observed_here: &HashSet<crate::PhysicalWindowId>,
        server_frames: &HashMap<u32, crate::Rect>,
        onscreen_frames: &HashMap<u32, crate::Rect>,
    ) -> Option<PendingSpaceDeparture> {
        let workspace = resolved.workspace;
        let engine = self.workspaces.engine(workspace).space_snapshot()?;
        for (_, window) in &engine.slots {
            if !self.departed_off_screen(
                window,
                scoped_observation,
                observed_here,
                server_frames,
                onscreen_frames,
            ) {
                return None;
            }
        }
        Some(PendingSpaceDeparture {
            workspace,
            display_id: resolved.display_id.clone(),
            snapshot: self.departure_snapshot(workspace, engine, settings),
        })
    }

    fn departure_snapshot(
        &self,
        workspace: WorkspaceId,
        engine: EngineSpaceSnapshot,
        settings: &Settings,
    ) -> DepartedSpaceSnapshot {
        let windows: HashSet<_> = engine
            .slots
            .iter()
            .map(|(_, window)| window.clone())
            .collect();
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
        DepartedSpaceSnapshot {
            windows,
            engine,
            deck: self.workspaces.deck(workspace),
            last_focused: self.workspaces.last_focused_tile(workspace),
            spacing: settings.spacing,
            minimum_sizes,
            constrained,
            saved_at: self.backend.now(),
            awaiting_report_since: None,
        }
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
    /// `departing` says this cycle already captured the desktop just left.
    #[expect(clippy::too_many_arguments, reason = "one cycle's Space evidence")]
    pub(super) fn try_restore_departed_space(
        &mut self,
        resolved: &ResolvedWorkspace,
        ticket: crate::CycleTicket,
        departing: bool,
        scoped_observation: &crate::NativeObservation,
        settings: &Settings,
        server_frames: Option<&HashMap<u32, crate::Rect>>,
        onscreen_frames: Option<&HashMap<u32, crate::Rect>>,
    ) -> Result<Option<(crate::Reconciliation, bool)>, String> {
        if !departing {
            self.save_departure_before_arrivals(
                resolved,
                scoped_observation,
                settings,
                onscreen_frames,
            );
        }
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
        if observed_here.is_empty() {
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
        // An unrelated app's unavailable observation must not skip this save:
        // this cycle still tiles the returning windows beside the departing
        // ones, and no later cycle can save the departing layout alone (#850).
        // It does rule out restoring here, so keep the saved layout for a
        // complete pass.
        if departing_on_screen || has_unavailable {
            // The departing tiles can also already be off screen, their apps
            // unavailable until the Space change is reported; this cycle still
            // tiles the returning windows beside them (#851).
            if departing_on_screen
                || self.departing_tiles_left(workspace, &matching, &observed_here, onscreen_frames)
            {
                self.save_provisional_departure(resolved, &matching, settings);
            }
            self.space_transition
                .departed_layouts
                .by_target
                .entry(key)
                .or_default()
                .extend(matching);
            return Ok(None);
        }
        let slide_settled = self.space_slide_just_settled();
        let Ok([mut snapshot]) = <[DepartedSpaceSnapshot; 1]>::try_from(matching) else {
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
        if !slide_settled && snapshot.windows == observed_here && no_slot_conflict {
            // The exact same windows came back before macOS reported the
            // Space change (a Control+arrow return): keep the layout for the
            // pass after the report rather than tiling them afresh (#862).
            let now = self.backend.now();
            let since = *snapshot.awaiting_report_since.get_or_insert(now);
            if now < since + PRE_REPORT_HOLD {
                log_event!(
                    "space slide: workspace {workspace} on {} kept departed Space layout until the Space change is reported",
                    resolved.display_id
                );
                self.space_transition
                    .departed_layouts
                    .by_target
                    .entry(key)
                    .or_default()
                    .push(snapshot);
                return Ok(None);
            }
        }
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

    /// Save the departing tiles' layout before this mid-swipe cycle tiles the
    /// returning windows beside them, if the engine still holds only those
    /// tiles; a later mid-swipe cycle sees them already mixed and keeps the
    /// first save (#845).
    fn save_provisional_departure(
        &mut self,
        resolved: &ResolvedWorkspace,
        returning: &[DepartedSpaceSnapshot],
        settings: &Settings,
    ) {
        let workspace = resolved.workspace;
        let Some(engine) = self.workspaces.engine(workspace).space_snapshot() else {
            return;
        };
        let departing_only = engine.slots.iter().all(|(_, window)| {
            !self.parked.contains_key(window)
                && !returning
                    .iter()
                    .any(|snapshot| snapshot.windows.contains(window))
        });
        if !departing_only {
            return;
        }
        let snapshot = self.departure_snapshot(workspace, engine, settings);
        self.space_transition
            .departed_layouts
            .provisional
            .insert((workspace, resolved.display_id.clone()), snapshot);
    }

    /// Save the departing tiles' layout before this cycle tiles windows beside
    /// them that a Space slide is bringing on screen, when the arriving
    /// desktop has no saved layout of its own to trigger the save in
    /// `try_restore_departed_space` (#857). Arrivals must be untracked windows
    /// the window server last saw off screen; a save from a few moments ago
    /// that the engine has only grown past since is kept, as #848 requires.
    fn save_departure_before_arrivals(
        &mut self,
        resolved: &ResolvedWorkspace,
        scoped_observation: &crate::NativeObservation,
        settings: &Settings,
        onscreen_frames: Option<&HashMap<u32, crate::Rect>>,
    ) {
        let Some(onscreen_frames) = onscreen_frames else {
            return;
        };
        if scoped_observation.mouse_down {
            return;
        }
        let workspace = resolved.workspace;
        let bound: HashSet<_> = self
            .workspaces
            .engine(workspace)
            .bound_windows()
            .into_iter()
            .collect();
        if bound.is_empty() {
            return;
        }
        let scratchpad = self.workspaces.scratchpad();
        let mut arrivals = complete_windows(scoped_observation)
            .into_iter()
            .filter(|window| !bound.contains(window))
            .peekable();
        if arrivals.peek().is_none() {
            return;
        }
        let from_other_space = arrivals.all(|window| {
            self.settled_offscreen(window.window_id)
                && onscreen_frames.contains_key(&window.window_id)
                && !self.parked.contains_key(&window)
                && !scratchpad.contains(&window)
                && self.workspaces.workspace_of_any(&window).is_none()
        });
        if !from_other_space {
            return;
        }
        let key = (workspace, resolved.display_id.clone());
        let now = self.backend.now();
        if self
            .space_transition
            .departed_layouts
            .provisional
            .get(&key)
            .is_some_and(|saved| {
                now < saved.saved_at + PROVISIONAL_FRESH && saved.windows.is_subset(&bound)
            })
        {
            return;
        }
        self.save_provisional_departure(resolved, &[], settings);
    }

    /// Whether every tile of `workspace` outside the `returning` layouts is
    /// neither observed nor on screen.
    fn departing_tiles_left(
        &self,
        workspace: WorkspaceId,
        returning: &[DepartedSpaceSnapshot],
        observed_here: &HashSet<crate::PhysicalWindowId>,
        onscreen_frames: Option<&HashMap<u32, crate::Rect>>,
    ) -> bool {
        let Some(onscreen_frames) = onscreen_frames else {
            return false;
        };
        self.workspaces
            .engine(workspace)
            .bound_windows()
            .iter()
            .filter(|window| {
                !returning
                    .iter()
                    .any(|snapshot| snapshot.windows.contains(*window))
            })
            .all(|window| {
                !observed_here.contains(window) && !onscreen_frames.contains_key(&window.window_id)
            })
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
