//! The Desk Switcher's worker side: the cross-workspace window history
//! ([`crate::window_mru`]) kept on accepted focus, and the title-free
//! [`UiSwitcherSnapshot`] rebuilt after every worker command, so `⌘Tab` can draw and commit
//! without a round trip to the worker. Bundle IDs, slot keys, window numbers and preview
//! rects only: never a title, a document path or a native handle.

use super::*;
use crate::window_mru::{MruEntry, SwitchWindowTarget, WindowIdentity};

/// Everything the Desk Switcher draws, as of the worker's last command.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct UiSwitcherSnapshot {
    /// The most recently focused managed window, while its workspace is on screen.
    pub active: Option<UiSwitcherWindow>,
    /// Managed windows across every workspace, most recently focused first.
    pub recent: Vec<UiSwitcherWindow>,
    /// The workspaces' windows never focused yet, display by display in the cards' order: the
    /// switcher can go to them too.
    pub unvisited: Vec<UiSwitcherWindow>,
    /// Each display's row of workspaces, as the Workspace HUD lists them.
    pub displays: Vec<UiSwitcherDisplay>,
}

impl UiSwitcherSnapshot {
    /// Where a quick `⌘Tab` goes: the most recent window other than the active one.
    #[must_use]
    pub fn previous_target(&self) -> Option<&UiSwitcherWindow> {
        self.recent
            .iter()
            .find(|window| Some(*window) != self.active.as_ref())
    }
}

/// What the `⌘Tab` switcher shows now, published as it opens, moves and closes, for the switcher
/// panel to draw.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct UiSwitcherState {
    pub open: bool,
    /// Where letting go of `⌘` goes.
    pub selected: Option<UiSwitcherSelection>,
    /// The grave key's filter is on: only the current workspace's windows.
    pub current_only: bool,
    /// The keyboard moved into the desk tray (`←/→`, `↓`, a digit or a drop), so it shows at
    /// full strength.
    pub in_desks: bool,
    /// The app row: each app once, in the session's order, with its windows most recent first.
    pub apps: Vec<UiSwitcherApp>,
    /// The snapshot the session chooses from.
    pub snapshot: UiSwitcherSnapshot,
}

/// A window dropped in the open switcher: onto `to`'s desk (`float: Some(false)`, tiled there)
/// or its float shelf (`Some(true)`).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct UiSwitcherDrop {
    pub workspace: WorkspaceId,
    pub target: SwitchWindowTarget,
    pub to: WorkspaceId,
    pub float: Option<bool>,
}

/// One app in the switcher's row. Never a title.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct UiSwitcherApp {
    pub bundle: Option<String>,
    /// Its windows, most recent first.
    pub windows: Vec<UiSwitcherSelection>,
}

/// A workspace and, unless it has none, the window on it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct UiSwitcherSelection {
    pub workspace: WorkspaceId,
    pub target: Option<SwitchWindowTarget>,
}

/// One window the switcher can commit to with `switch-target`.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct UiSwitcherWindow {
    pub workspace: WorkspaceId,
    pub target: SwitchWindowTarget,
    pub bundle: Option<String>,
    /// Its window number, which a move or float keeps.
    pub window: u32,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct UiSwitcherDisplay {
    /// The display's ID, as `DisplayOutput::id` gives it.
    pub id: String,
    pub visible: Option<WorkspaceId>,
    pub portrait: bool,
    pub workspaces: Vec<UiSwitcherWorkspace>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct UiSwitcherWorkspace {
    pub workspace: WorkspaceId,
    pub fullscreen: bool,
    /// The Workspace HUD's tiles, in its order and preview space.
    pub tiles: Vec<UiSwitcherTile>,
    /// The workspace's floats, one chip each.
    pub floating: Vec<UiSwitcherFloat>,
    /// The best rank of any window here: how recently the workspace was used.
    pub rank: Option<usize>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct UiSwitcherTile {
    pub tile: UiHudTile,
    /// The window number of the slot's window, when it has one.
    pub window: Option<u32>,
    /// Its place in [`UiSwitcherSnapshot::recent`], 0 being the most recent.
    pub rank: Option<usize>,
    pub active: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct UiSwitcherFloat {
    pub window_id: u32,
    pub bundle: Option<String>,
    pub rank: Option<usize>,
    pub active: bool,
}

impl<B: WorkspaceBackend> WorkspaceRuntime<B> {
    /// `window` took focus the runtime accepts (a report nothing holds back, or a focus
    /// Spaceman gave it): it leads the history. Unmanaged windows and hidden Scratchpad
    /// windows are not in it.
    pub(super) fn note_mru_focus(&mut self, window: &crate::PhysicalWindowId) {
        if let Some(entry) = self.mru_entry_for(window) {
            self.focus.mru_mut().touch(entry);
        }
    }

    /// What `window` is now: a tile's slot or a float, or nothing.
    fn mru_entry_for(&self, window: &crate::PhysicalWindowId) -> Option<MruEntry> {
        if let Some(workspace) = self.workspaces.workspace_of(window) {
            let slot = self
                .workspaces
                .engine(workspace)
                .model()
                .workspace
                .slots
                .iter()
                .find(|slot| slot.identity_window() == window)?
                .id;
            return Some(MruEntry {
                identity: WindowIdentity::Tile { workspace, slot },
                workspace,
                window: window.clone(),
            });
        }
        let workspace = self.workspaces.floating_workspace_of(window)?;
        Some(MruEntry {
            identity: WindowIdentity::Float(window.clone()),
            workspace,
            window: window.clone(),
        })
    }

    /// Brings the history up to the model: a slot keeps its place across a native-tab
    /// replacement, a window that moved or floated keeps its place under its new identity,
    /// and closed, retired and hidden Scratchpad windows leave.
    pub(super) fn reconcile_mru(&mut self) {
        let mut mru = std::mem::take(self.focus.mru_mut());
        mru.retain_resolved(|entry| self.resolve_mru_entry(entry));
        *self.focus.mru_mut() = mru;
    }

    fn resolve_mru_entry(&self, entry: &MruEntry) -> Option<MruEntry> {
        match &entry.identity {
            WindowIdentity::Tile { workspace, slot } => {
                if let Some(slot) = self.workspaces.engine(*workspace).model().slot(*slot) {
                    let window = slot.bound_window().unwrap_or(&entry.window).clone();
                    return Some(MruEntry {
                        window,
                        ..entry.clone()
                    });
                }
            }
            WindowIdentity::Float(window) => {
                if let Some(workspace) = self.workspaces.floating_workspace_of(window) {
                    return Some(MruEntry {
                        workspace,
                        ..entry.clone()
                    });
                }
            }
        }
        self.mru_entry_for(&entry.window)
    }

    /// The window `target` names on `workspace`, if it is there.
    pub(super) fn switch_target_window(
        &self,
        workspace: WorkspaceId,
        target: SwitchWindowTarget,
    ) -> Option<crate::PhysicalWindowId> {
        match target {
            SwitchWindowTarget::Slot(slot) => self
                .workspaces
                .engine(workspace)
                .model()
                .slot(slot)?
                .bound_window()
                .cloned(),
            SwitchWindowTarget::Window(window_id) => self
                .workspaces
                .windows(workspace)
                .into_iter()
                .find(|window| window.window_id == window_id),
        }
    }

    /// The `⌘Tab` switcher's `M`: moves the window `target` names on `workspace` to `to`,
    /// then shows `to` with it focused.
    pub(super) fn switcher_bring(
        &mut self,
        workspace: WorkspaceId,
        target: SwitchWindowTarget,
        to: WorkspaceId,
        outputs: macos::DisplayOutputs,
        cancelled: &AtomicBool,
        origin: super::commands::CommandOrigin,
    ) -> Result<CycleStatus, String> {
        let window = self
            .switch_target_window(workspace, target)
            .ok_or_else(|| format!("Workspace {workspace} has no {target}"))?;
        let window_id = window.window_id;
        self.move_window(window, to, outputs.clone(), cancelled)?;
        let target = Some(SwitchWindowTarget::Window(window_id));
        self.switch_target(to, target, outputs, cancelled, origin)
    }

    /// A drop in the open `⌘Tab` switcher, or its `F`: puts the window `target` names on
    /// `workspace` onto `to`, floating (`Some(true)`), tiled (`Some(false)`) or as it is,
    /// without switching. Floating and tiling happen where the window is on screen: before
    /// the move when its own workspace shows, after it otherwise, and not at all (nothing
    /// moves) when neither shows.
    pub(super) fn switcher_place(
        &mut self,
        place: UiSwitcherDrop,
        outputs: macos::DisplayOutputs,
        cancelled: &AtomicBool,
    ) -> Result<CycleStatus, String> {
        let UiSwitcherDrop {
            workspace,
            target,
            to,
            float,
        } = place;
        let window = self
            .switch_target_window(workspace, target)
            .ok_or_else(|| format!("Workspace {workspace} has no {target}"))?;
        let floating = self.workspaces.floating_workspace_of(&window).is_some();
        let toggle = float.is_some_and(|float| float != floating);
        let moves = to != workspace;
        let here = self.is_visible(workspace, &outputs);
        if toggle && !here && !self.is_visible(to, &outputs) {
            return Err(format!(
                "Workspace {to} is not on screen, so its windows cannot float or tile from here"
            ));
        }
        let mut status = None;
        if toggle && (!moves || here) {
            status = Some(self.toggle_float_window(window.clone(), outputs.clone(), cancelled)?);
            if moves {
                status = Some(self.move_window(window, to, outputs.clone(), cancelled)?);
            }
        } else {
            if moves {
                status = Some(self.move_window(window.clone(), to, outputs.clone(), cancelled)?);
            }
            if toggle {
                status = Some(self.toggle_float_window(window, outputs.clone(), cancelled)?);
            }
        }
        Ok(status.unwrap_or_else(|| self.status(0, &outputs)))
    }

    /// The Desk Switcher's snapshot: the history and every display's workspace cards.
    pub(super) fn switcher_snapshot(&self, outputs: &macos::DisplayOutputs) -> UiSwitcherSnapshot {
        let mru = self.focus.mru();
        let visible = self.visible_workspaces(outputs);
        let front = mru.front().filter(|entry| {
            visible
                .iter()
                .any(|resolved| resolved.workspace == entry.workspace)
        });
        let active = front.map(|entry| &entry.identity);
        let displays: Vec<UiSwitcherDisplay> = self
            .hud_for(WorkspaceId::ONE, UiHudKind::Workspace, None, outputs)
            .displays
            .into_iter()
            .map(|display| UiSwitcherDisplay {
                workspaces: display
                    .workspaces
                    .into_iter()
                    .map(|layout| self.switcher_workspace(layout, active))
                    .collect(),
                id: display.id,
                visible: display.visible,
                portrait: display.portrait,
            })
            .collect();
        UiSwitcherSnapshot {
            active: front.map(|entry| self.switcher_window(entry)),
            recent: mru
                .entries()
                .map(|entry| self.switcher_window(entry))
                .collect(),
            unvisited: self.unvisited_windows(&displays),
            displays,
        }
    }

    fn switcher_window(&self, entry: &MruEntry) -> UiSwitcherWindow {
        UiSwitcherWindow {
            workspace: entry.workspace,
            target: entry.identity.target(),
            bundle: self.bundle_id(&entry.window.app).map(str::to_owned),
            window: entry.window.window_id,
        }
    }

    /// Every window the cards show that the history has no place for yet.
    fn unvisited_windows(&self, displays: &[UiSwitcherDisplay]) -> Vec<UiSwitcherWindow> {
        let mut unvisited = Vec::new();
        for layout in displays.iter().flat_map(|display| &display.workspaces) {
            let workspace = layout.workspace;
            let tiles = layout
                .tiles
                .iter()
                .filter(|tile| tile.rank.is_none())
                .filter_map(|tile| {
                    let target = SwitchWindowTarget::Slot(crate::SlotId(tile.tile.key));
                    Some((target, tile.window?, tile.tile.bundle.clone()))
                });
            let floats = layout
                .floating
                .iter()
                .filter(|float| float.rank.is_none())
                .map(|float| {
                    let target = SwitchWindowTarget::Window(float.window_id);
                    (target, float.window_id, float.bundle.clone())
                });
            for (target, window, bundle) in tiles.chain(floats) {
                let seen = unvisited
                    .iter()
                    .any(|known: &UiSwitcherWindow| known.window == window);
                if !seen {
                    unvisited.push(UiSwitcherWindow {
                        workspace,
                        target,
                        bundle,
                        window,
                    });
                }
            }
        }
        unvisited
    }

    fn switcher_workspace(
        &self,
        layout: UiHudWorkspace,
        active: Option<&WindowIdentity>,
    ) -> UiSwitcherWorkspace {
        let mru = self.focus.mru();
        let workspace = layout.workspace;
        let tiles: Vec<_> = layout
            .tiles
            .into_iter()
            .map(|tile| {
                let identity = WindowIdentity::Tile {
                    workspace,
                    slot: crate::SlotId(tile.key),
                };
                let window = self
                    .switch_target_window(
                        workspace,
                        SwitchWindowTarget::Slot(crate::SlotId(tile.key)),
                    )
                    .map(|window| window.window_id);
                UiSwitcherTile {
                    rank: mru.rank(&identity),
                    active: active == Some(&identity),
                    window,
                    tile,
                }
            })
            .collect();
        let mut floats: Vec<_> = self
            .workspaces
            .floating_entries()
            .filter(|(_, owner)| *owner == workspace)
            .map(|(window, _)| window.clone())
            .collect();
        floats.sort();
        floats.truncate(HUD_MAX_FLOATING);
        let floating: Vec<_> = floats
            .into_iter()
            .map(|window| {
                let identity = WindowIdentity::Float(window.clone());
                UiSwitcherFloat {
                    window_id: window.window_id,
                    bundle: self.bundle_id(&window.app).map(str::to_owned),
                    rank: mru.rank(&identity),
                    active: active == Some(&identity),
                }
            })
            .collect();
        let rank = tiles
            .iter()
            .map(|tile| tile.rank)
            .chain(floating.iter().map(|float| float.rank))
            .flatten()
            .min();
        UiSwitcherWorkspace {
            workspace,
            fullscreen: layout.fullscreen,
            tiles,
            floating,
            rank,
        }
    }
}
