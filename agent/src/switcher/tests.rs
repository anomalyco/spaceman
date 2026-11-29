use std::collections::HashMap;

use spaceman::{
    Rect, SlotId, WorkspaceId,
    app::{
        HUD_PREVIEW_RECT, UiHudTile, UiSwitcherApp, UiSwitcherDisplay, UiSwitcherFloat,
        UiSwitcherSelection, UiSwitcherSnapshot, UiSwitcherState, UiSwitcherTile, UiSwitcherWindow,
        UiSwitcherWorkspace,
    },
    window_mru::SwitchWindowTarget,
};

use super::{
    PANEL_SIZE,
    drag::{DragSource, DragState},
    layout::{CanvasLayout, CardContent, DropTarget, PORTRAIT_W},
    look,
    pill::{PillLayout, StageLayout},
    target_display,
};

fn ws(number: u8) -> WorkspaceId {
    WorkspaceId::new(number).unwrap()
}

fn sample_tile(key: u64, x: i32, y: i32, width: i32, height: i32) -> UiSwitcherTile {
    UiSwitcherTile {
        tile: UiHudTile {
            key,
            rect: Rect {
                x,
                y,
                width,
                height,
            },
            bundle: Some(format!("com.example.app{key}")),
        },
        window: u32::try_from(key).ok(),
        rank: None,
        active: false,
    }
}

fn float(window_id: u32) -> UiSwitcherFloat {
    UiSwitcherFloat {
        window_id,
        bundle: Some("com.apple.calculator".into()),
        rank: None,
        active: false,
    }
}

fn desk(
    number: u8,
    tiles: Vec<UiSwitcherTile>,
    floating: Vec<UiSwitcherFloat>,
) -> UiSwitcherWorkspace {
    UiSwitcherWorkspace {
        workspace: ws(number),
        fullscreen: false,
        tiles,
        floating,
        rank: None,
    }
}

fn display(id: &str, portrait: bool, workspaces: Vec<UiSwitcherWorkspace>) -> UiSwitcherDisplay {
    UiSwitcherDisplay {
        id: id.into(),
        visible: workspaces.first().map(|ws| ws.workspace),
        portrait,
        workspaces,
    }
}

fn snapshot(displays: Vec<UiSwitcherDisplay>) -> UiSwitcherSnapshot {
    UiSwitcherSnapshot {
        displays,
        ..UiSwitcherSnapshot::default()
    }
}

fn halves() -> Vec<UiSwitcherTile> {
    let (w, h) = (HUD_PREVIEW_RECT.width, HUD_PREVIEW_RECT.height);
    vec![
        sample_tile(10, 0, 0, w / 2, h),
        sample_tile(20, w / 2, 0, w / 2, h),
    ]
}

#[test]
fn split_tiles_stay_inside_their_screen_and_floats_sit_on_a_shelf_below_it() {
    let layout = CanvasLayout::build(
        &snapshot(vec![display(
            "d1",
            false,
            vec![desk(1, halves(), vec![float(99)])],
        )]),
        0.5,
    );
    assert_eq!(layout.displays[0].label, None, "one display has no label");
    let card = &layout.displays[0].cards[0];
    let [sx, sy, sw, sh] = card.screen;
    assert_eq!((sw, sh), (look::LANDSCAPE_W, look::SCREEN_H));
    let CardContent::Split(tiles) = &card.content else {
        panic!("expected split content");
    };
    for tile in tiles {
        let [tx, ty, tw, th] = tile.rect;
        assert!(tx >= sx + look::SCREEN_INSET && ty >= sy + look::SCREEN_INSET);
        assert!(tx + tw <= sx + sw - look::SCREEN_INSET + 0.01);
        assert!(ty + th <= sy + sh - look::SCREEN_INSET + 0.01);
    }
    assert_eq!(tiles[1].window, Some(20), "tiles keep their window number");

    let slot_ring = layout
        .focus_ring_for(UiSwitcherSelection {
            workspace: ws(1),
            target: Some(SwitchWindowTarget::Slot(SlotId(20))),
        })
        .expect("slot 20 ring");
    assert_eq!(slot_ring.radius, look::TILE_RADIUS);

    let shelf = card.shelf.expect("a desk with a float has a shelf");
    let float_ring = layout
        .focus_ring_for(UiSwitcherSelection {
            workspace: ws(1),
            target: Some(SwitchWindowTarget::Window(99)),
        })
        .expect("float 99 ring");
    assert_eq!(float_ring.radius, look::CHIP_RADIUS);
    // The shelf clears the screen (and a ring around it) and holds its chip inside.
    assert!(shelf[1] >= sy + sh + look::RING_OUTSET + look::RING_STROKE);
    assert!(float_ring.y >= shelf[1] && float_ring.y + float_ring.h <= shelf[1] + shelf[3]);
    assert_eq!(card.total_h, layout.height);
}

#[test]
fn many_floats_overlap_evenly_and_stay_on_their_shelf() {
    let floats = (1..=9).map(float).collect();
    let layout = CanvasLayout::build(
        &snapshot(vec![display("d1", false, vec![desk(1, halves(), floats)])]),
        0.5,
    );
    let card = &layout.displays[0].cards[0];
    let [x, _, w, _] = card.shelf.unwrap();
    let last = card.floats.last().unwrap().rect;
    assert!(last[0] + last[2] <= x + w - look::SHELF_PAD + 0.01);
    assert!(card.floats[1].rect[0] > card.floats[0].rect[0]);
}

#[test]
fn fullscreen_deck_gives_every_stacked_window_a_distinct_ring_target() {
    let (w, h) = (HUD_PREVIEW_RECT.width, HUD_PREVIEW_RECT.height);
    let mut deck = desk(
        3,
        vec![
            sample_tile(1, 0, 0, w, h),
            sample_tile(2, 0, 0, w, h),
            sample_tile(3, 0, 0, w, h),
        ],
        Vec::new(),
    );
    deck.fullscreen = true;
    let layout = CanvasLayout::build(&snapshot(vec![display("d1", false, vec![deck])]), 0.5);
    let ring = |slot| {
        layout
            .focus_ring_for(UiSwitcherSelection {
                workspace: ws(3),
                target: Some(SwitchWindowTarget::Slot(SlotId(slot))),
            })
            .unwrap()
    };
    let (r1, r2, r3) = (ring(1), ring(2), ring(3));
    assert!(r1.x + r1.w < r2.x, "stack chips never overlap");
    assert!(r2.x + r2.w < r3.x, "stack chips never overlap");
}

#[test]
fn two_displays_sit_side_by_side_with_labels_and_portrait_screens_are_narrow() {
    let landscape = display(
        "d1",
        false,
        (1..=3).map(|n| desk(n, Vec::new(), Vec::new())).collect(),
    );
    let portrait = display(
        "d2",
        true,
        (4..=5).map(|n| desk(n, Vec::new(), Vec::new())).collect(),
    );
    let layout = CanvasLayout::build(&snapshot(vec![landscape, portrait]), 0.5);
    assert_eq!(layout.displays.len(), 2);
    assert_eq!(layout.displays[0].label, Some((0.0, 0.0)));
    let (x2, y2) = layout.displays[1].label.unwrap();
    assert_eq!(y2, 0.0, "side by side");
    assert!(x2 > layout.displays[0].cards[2].x + look::LANDSCAPE_W);
    assert_eq!(layout.displays[1].cards[0].screen[2], PORTRAIT_W);
    assert_eq!(layout.displays[1].cards[0].screen[3], look::SCREEN_H);
}

#[test]
fn wide_displays_stack_and_rows_wrap_beyond_five_desks() {
    let first = display(
        "d1",
        false,
        (1..=6).map(|n| desk(n, Vec::new(), Vec::new())).collect(),
    );
    let second = display(
        "d2",
        false,
        (7..=9).map(|n| desk(n, Vec::new(), Vec::new())).collect(),
    );
    let layout = CanvasLayout::build(&snapshot(vec![first, second]), 0.5);
    let cards = &layout.displays[0].cards;
    assert!(cards[5].y > cards[0].y, "the sixth desk wraps");
    assert_eq!(cards[5].x, 0.0);
    let (x2, y2) = layout.displays[1].label.unwrap();
    assert_eq!(x2, 0.0, "too wide to sit side by side: stacked");
    assert!(y2 > cards[5].y);
    assert!(layout.width <= look::TRAY_MAX_W);
}

#[test]
fn drops_aim_at_shelves_header_float_pills_and_desks() {
    let layout = CanvasLayout::build(
        &snapshot(vec![display(
            "d1",
            false,
            vec![
                desk(1, halves(), vec![float(99)]),
                desk(2, Vec::new(), Vec::new()),
            ],
        )]),
        0.5,
    );
    let one = &layout.displays[0].cards[0];
    let two = &layout.displays[0].cards[1];
    let centre = |[x, y, w, h]: [f32; 4]| (x + w / 2.0, y + h / 2.0);
    let (x, y) = centre(one.screen);
    assert_eq!(layout.drop_at(x, y), Some(DropTarget::Desk(ws(1))));
    let (x, y) = centre(one.shelf.unwrap());
    assert_eq!(layout.drop_at(x, y), Some(DropTarget::Float(ws(1))));
    let (x, y) = centre(two.float_drop);
    assert_eq!(layout.drop_at(x, y), Some(DropTarget::Float(ws(2))));
    // The header's badge side still lands on the desk.
    assert_eq!(
        layout.drop_at(two.x + 8.0, two.y + 8.0),
        Some(DropTarget::Desk(ws(2)))
    );
    assert_eq!(layout.drop_at(-40.0, -40.0), None);
}

#[test]
fn the_pill_narrows_its_columns_for_many_apps_and_keeps_its_label_inside() {
    let few = PillLayout::build(3);
    assert_eq!(few.cell_w, look::CELL_W);
    assert_eq!(few.width, 2.0 * look::PILL_PAD_X + 3.0 * look::CELL_W);
    let [x, w] = few.label(Some(1), 60.0);
    assert!(
        (x + w / 2.0 - (few.cell_x(1) + few.cell_w / 2.0)).abs() < 0.01,
        "centred under its icon"
    );
    let [x, w] = few.label(Some(0), 120.0);
    assert!(x >= look::PILL_PAD_X && x + w <= few.width - look::PILL_PAD_X + 0.01);
    let many = PillLayout::build(40);
    assert!(many.width <= look::PILL_MAX_W + 0.01);
    assert!(many.icon < look::ICON);
    let [px, pw, ..] = many.pedestal(39);
    assert!(px + pw <= many.width - look::PILL_PAD_X + 0.01);
}

fn state() -> UiSwitcherState {
    let selection = |key: u64| UiSwitcherSelection {
        workspace: ws(1),
        target: Some(SwitchWindowTarget::Slot(SlotId(key))),
    };
    UiSwitcherState {
        open: true,
        selected: Some(selection(10)),
        current_only: false,
        in_desks: false,
        apps: vec![UiSwitcherApp {
            bundle: Some("com.example.app10".into()),
            windows: vec![selection(10), selection(20)],
        }],
        snapshot: UiSwitcherSnapshot {
            recent: vec![UiSwitcherWindow {
                workspace: ws(1),
                target: SwitchWindowTarget::Slot(SlotId(10)),
                bundle: Some("com.example.app10".into()),
                window: 10,
            }],
            ..snapshot(vec![display(
                "d1",
                false,
                vec![
                    desk(1, halves(), Vec::new()),
                    desk(2, Vec::new(), Vec::new()),
                ],
            )])
        },
    }
}

#[test]
fn the_tray_floats_a_gap_below_the_pill_both_centred() {
    let stage = StageLayout::build(&state(), 0.5);
    let [tx, ty, tw, _] = stage.tray;
    assert_eq!(ty, stage.pill.height + look::PILL_GAP);
    assert!((stage.pill_x + stage.pill.width / 2.0 - (tx + tw / 2.0)).abs() < 0.01);
    assert!(stage.width <= PANEL_SIZE.0 && stage.height <= PANEL_SIZE.1);
}

#[test]
fn a_pill_and_tray_a_few_points_apart_square_up_with_their_contents_centred() {
    let pill = PillLayout::build(9);
    let wide = pill.widened(pill.width + 20.0);
    assert_eq!(wide.width, pill.width + 20.0);
    assert!((wide.cell_x(0) - (pill.cell_x(0) + 10.0)).abs() < 0.01);
    let mut state = state();
    state.apps = (0..9).map(|_| state.apps[0].clone()).collect();
    let desks = (1..=4).map(|n| desk(n, Vec::new(), Vec::new())).collect();
    state.snapshot.displays = vec![display("d1", false, desks)];
    let stage = StageLayout::build(&state, 0.5);
    assert!((stage.pill.width - stage.tray[2]).abs() < 0.01, "{stage:?}");
    let centre = stage.canvas_origin.0 + stage.canvas.width / 2.0;
    assert!((centre - (stage.tray[0] + stage.tray[2] / 2.0)).abs() < 0.01);
}

#[test]
fn a_drop_says_where_it_lands_and_skips_what_changes_nothing() {
    let state = state();
    let tile = UiSwitcherSelection {
        workspace: ws(1),
        target: Some(SwitchWindowTarget::Slot(SlotId(20))),
    };
    let source = DragSource::of(&state, tile, None);
    let at = |target| DragState::fixture(source.clone(), (0.0, 0.0), target);
    assert_eq!(at(None).label(), "Drop on a workspace");
    assert_eq!(at(None).drop(), None);
    let home = at(Some(DropTarget::Desk(ws(1))));
    assert_eq!(home.label(), "Already on Workspace 1");
    assert_eq!(home.drop(), None, "its own desk changes nothing");
    let moved = at(Some(DropTarget::Desk(ws(2))));
    assert_eq!(moved.label(), "Move to Workspace 2");
    let drop = moved.drop().unwrap();
    assert_eq!((drop.to, drop.float), (ws(2), Some(false)));
    let floated = at(Some(DropTarget::Float(ws(1))));
    assert_eq!(floated.label(), "Float on Workspace 1");
    assert_eq!(floated.drop().unwrap().float, Some(true));

    let chip = UiSwitcherSelection {
        workspace: ws(1),
        target: Some(SwitchWindowTarget::Window(99)),
    };
    let float = |target| DragState::fixture(DragSource::of(&state, chip, None), (0.0, 0.0), target);
    assert_eq!(float(Some(DropTarget::Float(ws(1)))).drop(), None);
    assert_eq!(
        float(Some(DropTarget::Desk(ws(1)))).label(),
        "Tile on Workspace 1"
    );
}

#[test]
fn target_display_centers_panel_on_the_active_windows_display() {
    let snapshot = UiSwitcherSnapshot {
        active: Some(UiSwitcherWindow {
            workspace: ws(4),
            target: SwitchWindowTarget::Slot(SlotId(1)),
            bundle: None,
            window: 1,
        }),
        displays: vec![
            UiSwitcherDisplay {
                id: "d1".into(),
                visible: Some(ws(1)),
                portrait: false,
                workspaces: Vec::new(),
            },
            UiSwitcherDisplay {
                id: "d2".into(),
                visible: Some(ws(4)),
                portrait: false,
                workspaces: Vec::new(),
            },
        ],
        ..UiSwitcherSnapshot::default()
    };
    let mut sizes = HashMap::new();
    sizes.insert("d1".to_owned(), (10, (1440.0, 900.0)));
    sizes.insert("d2".to_owned(), (20, (2560.0, 1440.0)));

    let placement = target_display(&snapshot, &sizes);
    assert_eq!(placement.id.as_deref(), Some("d2"));
    assert_eq!(
        placement.target,
        rune::DisplayTarget::Native(rune::NativeDisplayId::MacOS(20))
    );
    assert_eq!(placement.top_margin, (1440.0 - PANEL_SIZE.1) / 2.0);
}
