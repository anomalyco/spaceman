//! Keeping the layout already on screen when Spaceman starts with windows open.

use super::Engine;
use crate::{AppObservation, NativeObservation, Settings, SlotId, layout_tree::LayoutTree};

impl Engine {
    /// The next accepted observation keeps its windows where they are when they
    /// already fill the display, over an older remembered layout (#1041).
    pub(crate) fn set_keep_on_screen(&mut self, keep: bool) {
        self.keep_on_screen = keep;
    }

    /// `slots`' observed cells, when they fill the canvas and this workspace has no
    /// saved arrangement of its own (at most one tile) to keep instead.
    pub(super) fn on_screen_layout(
        &self,
        observation: &NativeObservation,
        slots: &[crate::Slot],
        settings: &Settings,
    ) -> Option<(LayoutTree, Vec<(SlotId, crate::Rect)>)> {
        if self.layout.slots().len() > 1 {
            return None;
        }
        let cells: Vec<_> = observation
            .applications
            .iter()
            .filter_map(|app| match app {
                AppObservation::Complete { windows, .. } => Some(windows),
                _ => None,
            })
            .flatten()
            .filter_map(|window| {
                let slot = slots
                    .iter()
                    .find(|slot| slot.bound_window() == Some(&window.id))?;
                Some((slot.id, settings.spacing.untile(window.frame)))
            })
            .collect();
        let tree = LayoutTree::from_cells(settings.canvas(), &cells)?;
        Some((tree, cells))
    }

    /// Replace a layout that would move the windows of `on_screen`. A saved tile
    /// whose window is missing but not yet retired joins beside them.
    pub(super) fn adopt_on_screen_layout(
        &mut self,
        on_screen: Option<(LayoutTree, Vec<(SlotId, crate::Rect)>)>,
        slots: &[crate::Slot],
        settings: &Settings,
    ) {
        let Some((mut tree, cells)) = on_screen else {
            return;
        };
        let canvas = settings.canvas();
        if self.layout.shows_cells(canvas, &cells) {
            return;
        }
        tree.sync_near(tree.root_axis(), slots, None, settings.layout, canvas);
        self.layout = tree;
        self.fit = None;
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;
    use crate::{
        AppInstanceId, Axis, BindingState, ObservedApplication, ObservedWindow, PhysicalWindowId,
        Rect, Slot, config::LayoutMode, spacing::Spacing, window_memory::RememberedTile,
    };

    const LEFT: u32 = 1;
    const TOP: u32 = 2;
    const BOTTOM: u32 = 3;
    const CLOSED: u32 = 9;
    const OUTPUT: Rect = rect(0, 0, 1000, 800);

    const fn rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
        Rect {
            x,
            y,
            width,
            height,
        }
    }

    fn window(id: u32) -> PhysicalWindowId {
        PhysicalWindowId {
            app: AppInstanceId {
                pid: id as i32,
                launched_at: 1,
            },
            window_id: id,
        }
    }

    fn slot(id: u32) -> Slot {
        Slot {
            id: SlotId(u64::from(id)),
            binding: BindingState::Bound(window(id)),
        }
    }

    fn bundle(id: u32) -> String {
        format!("com.example.App{id}")
    }

    /// Memory of an older arrangement: `TOP` full height on the left, `LEFT` above `BOTTOM`.
    fn stale_memory() -> HashMap<PhysicalWindowId, RememberedTile> {
        let mut tree = LayoutTree::default();
        let order = [slot(TOP), slot(LEFT), slot(BOTTOM)];
        for count in 1..=order.len() {
            let anchor = count.checked_sub(2).map(|last| order[last].id);
            tree.sync_near(
                Axis::Horizontal,
                &order[..count],
                anchor,
                LayoutMode::Dwindle,
                OUTPUT,
            );
        }
        let names = [LEFT, TOP, BOTTOM].map(|id| (SlotId(u64::from(id)), bundle(id)));
        let bundles = names
            .iter()
            .map(|(id, name)| (*id, name.as_str()))
            .collect();
        [LEFT, TOP, BOTTOM]
            .into_iter()
            .map(|id| {
                let tile = tree.remember_tile(SlotId(u64::from(id)), &bundles);
                (window(id), tile.unwrap())
            })
            .collect()
    }

    fn accept(
        engine: &mut Engine,
        frames: &[(u32, Rect)],
        closed_gone: bool,
        settings: &Settings,
    ) -> HashMap<u32, Rect> {
        let mut applications: Vec<_> = frames
            .iter()
            .map(|&(id, frame)| AppObservation::Complete {
                app: ObservedApplication {
                    id: window(id).app,
                    bundle_id: bundle(id),
                },
                focused: None,
                windows: vec![ObservedWindow {
                    id: window(id),
                    frame,
                    resizable: true,
                    document: None,
                    title: None,
                }],
            })
            .collect();
        if closed_gone {
            applications.push(AppObservation::Terminated {
                app: window(CLOSED).app,
            });
        }
        let ticket = engine.begin_cycle();
        engine.set_recalled_tiles(stale_memory(), HashMap::new());
        engine.set_keep_on_screen(true);
        let observation = NativeObservation {
            cycle: ticket.cycle,
            mouse_down: false,
            applications,
        };
        engine
            .accept(ticket, &observation, settings)
            .unwrap()
            .placements
            .into_iter()
            .filter_map(|placement| Some((placement.window?.window_id, placement.frame)))
            .filter(|(id, _)| *id != CLOSED)
            .collect()
    }

    /// #1041: the saved state held one closed window and memory an older arrangement.
    #[test]
    fn open_windows_that_fill_the_display_stay_put_over_older_memory() {
        let gaps = Spacing {
            inner: 11,
            ..Spacing::NONE.with_edges(8)
        };
        for spacing in [Spacing::NONE, gaps] {
            let settings = Settings::for_output(OUTPUT).spaced(spacing);
            let canvas = settings.canvas();
            let (half, middle) = (canvas.width / 2, canvas.height / 2);
            let right = canvas.x + half;
            let cells = [
                (LEFT, rect(canvas.x, canvas.y, half, canvas.height)),
                (TOP, rect(right, canvas.y, canvas.width - half, middle)),
                (
                    BOTTOM,
                    rect(
                        right,
                        canvas.y + middle,
                        canvas.width - half,
                        canvas.height - middle,
                    ),
                ),
            ];
            let frames = cells.map(|(id, cell)| (id, spacing.tile(cell)));
            for order in [[0, 1, 2], [2, 1, 0], [1, 2, 0]] {
                let shown = order.map(|index| frames[index]);
                for retired_late in [false, true] {
                    let mut engine = Engine::default();
                    engine.insert_slot(slot(CLOSED));
                    if retired_late {
                        accept(&mut engine, &shown, false, &settings);
                    }
                    let placed = accept(&mut engine, &shown, true, &settings);
                    assert_eq!(placed, HashMap::from(frames), "{order:?} {retired_late}");
                }
            }
        }
    }

    #[test]
    fn windows_that_do_not_fill_the_display_return_to_their_remembered_tiles() {
        let settings = Settings::for_output(OUTPUT);
        let frames = [
            (LEFT, rect(0, 0, 500, 800)),
            (TOP, rect(400, 100, 500, 400)),
            (BOTTOM, rect(500, 400, 500, 400)),
        ];
        let placed = accept(&mut Engine::default(), &frames, false, &settings);
        assert_eq!(placed[&TOP], rect(0, 0, 500, 800));
        assert_eq!(placed[&LEFT], rect(500, 0, 500, 400));
    }

    #[test]
    fn a_saved_arrangement_wins_over_the_screen() {
        let settings = Settings::for_output(OUTPUT);
        let mut engine = Engine::default();
        for id in [TOP, LEFT] {
            engine.insert_slot(slot(id));
        }
        let frames = [(LEFT, rect(0, 0, 500, 800)), (TOP, rect(500, 0, 500, 800))];
        let placed = accept(&mut engine, &frames, false, &settings);
        assert_eq!(placed[&TOP], rect(0, 0, 500, 800));
    }
}
