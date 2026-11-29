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

fn build(displays: Vec<UiSwitcherDisplay>) -> CanvasLayout {
    CanvasLayout::build(&snapshot(displays), 0.5, false)
}

#[test]
fn split_tiles_stay_inside_their_screen_and_floats_sit_past_the_hairline_level_with_the_desks() {
    let layout = build(vec![display(
        "d1",
        false,
        vec![
            desk(1, halves(), vec![float(99)]),
            desk(2, Vec::new(), Vec::new()),
        ],
    )]);
    let card = &layout.cards[0];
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

    let floats = layout
        .floats
        .as_ref()
        .expect("a float opens the Floating section");
    assert!(!floats.is_pocket());
    let last = &layout.cards[1];
    // One straight row: the hairline after the last desk, the well level with every screen.
    assert!(floats.divider[0] > last.x + last.width);
    assert!(floats.well[0] > floats.divider[0]);
    assert_eq!(floats.well[1], sy);
    assert_eq!(floats.well[3], look::SCREEN_H);
    assert_eq!(
        layout.height,
        look::HEADER_H + look::HEADER_GAP + look::SCREEN_H
    );
    let float_ring = layout
        .focus_ring_for(UiSwitcherSelection {
            workspace: ws(1),
            target: Some(SwitchWindowTarget::Window(99)),
        })
        .expect("float 99 ring");
    assert_eq!(float_ring.radius, look::FLOAT_RADIUS);
    let [wx, wy, ww, wh] = floats.well;
    assert!(float_ring.x >= wx && float_ring.x + float_ring.w <= wx + ww);
    // A lone float sits centred in its well.
    assert!((float_ring.y - wy - (wh - float_ring.h) / 2.0).abs() < 0.01);
    assert_eq!(floats.tiles[0].workspace, ws(1));
    assert_eq!(layout.pocket_w, 0.0);
}

#[test]
fn floats_from_every_desk_share_two_rows_and_many_overlap_inside_the_well() {
    let layout = build(vec![display(
        "d1",
        false,
        vec![
            desk(1, halves(), vec![float(1), float(2)]),
            desk(2, Vec::new(), (3..=12).map(float).collect()),
        ],
    )]);
    let floats = layout.floats.as_ref().unwrap();
    assert_eq!(floats.tiles.len(), 12);
    assert_eq!(floats.tiles[2].workspace, ws(2));
    let [wx, wy, ww, wh] = floats.well;
    let rows: std::collections::BTreeSet<i32> = floats
        .tiles
        .iter()
        .map(|tile| tile.rect[1] as i32)
        .collect();
    assert_eq!(rows.len(), 2, "two rows");
    for tile in &floats.tiles {
        let [x, y, w, h] = tile.rect;
        assert!(x >= wx + look::FLOAT_PAD - 0.01 && x + w <= wx + ww - look::FLOAT_PAD + 0.01);
        assert!(y >= wy && y + h <= wy + wh);
    }
    assert!(floats.tiles[1].rect[0] > floats.tiles[0].rect[0]);
}

#[test]
fn a_drag_opens_an_empty_float_pocket_that_only_widens_the_dock() {
    let displays = vec![display(
        "d1",
        false,
        vec![
            desk(1, halves(), Vec::new()),
            desk(2, Vec::new(), Vec::new()),
        ],
    )];
    let rest = build(displays.clone());
    assert_eq!(rest.floats, None, "no floats, no section");
    let dragging = CanvasLayout::build(&snapshot(displays), 0.5, true);
    let pocket = dragging.floats.as_ref().expect("the pocket opens");
    assert!(pocket.is_pocket());
    assert_eq!(dragging.cards, rest.cards, "the desks never move");
    assert!((dragging.width - dragging.pocket_w - rest.width).abs() < 0.01);
    let [x, y, w, h] = pocket.well;
    assert_eq!(
        dragging.drop_at(x + w / 2.0, y + h / 2.0),
        Some(DropTarget::Float)
    );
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
    let layout = build(vec![display("d1", false, vec![deck])]);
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
fn two_displays_sit_side_by_side_a_wider_gap_apart_and_portrait_screens_are_narrow() {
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
    let layout = build(vec![landscape, portrait]);
    let cards = &layout.cards;
    assert_eq!(cards.len(), 5);
    assert_eq!(cards[3].y, 0.0, "side by side");
    let gap = cards[3].x - (cards[2].x + look::LANDSCAPE_W);
    assert_eq!(gap, look::DISPLAY_GAP);
    assert_eq!(cards[3].screen[2], PORTRAIT_W);
    assert_eq!(cards[3].screen[3], look::SCREEN_H);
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
    let layout = build(vec![first, second]);
    let cards = &layout.cards;
    assert!(cards[5].y > cards[0].y, "the sixth desk wraps");
    assert_eq!(cards[5].x, 0.0);
    assert_eq!(cards[6].x, 0.0, "too wide to sit side by side: stacked");
    assert!(cards[6].y > cards[5].y);
    assert!(layout.width <= look::TRAY_MAX_W);
}

#[test]
fn drops_aim_at_the_floating_section_and_desks() {
    let layout = build(vec![display(
        "d1",
        false,
        vec![
            desk(1, halves(), vec![float(99)]),
            desk(2, Vec::new(), Vec::new()),
        ],
    )]);
    let one = &layout.cards[0];
    let two = &layout.cards[1];
    let centre = |[x, y, w, h]: [f32; 4]| (x + w / 2.0, y + h / 2.0);
    let (x, y) = centre(one.screen);
    assert_eq!(layout.drop_at(x, y), Some(DropTarget::Desk(ws(1))));
    let floats = layout.floats.as_ref().unwrap();
    let (x, y) = centre(floats.well);
    assert_eq!(layout.drop_at(x, y), Some(DropTarget::Float));
    let (x, y) = centre(floats.header);
    assert_eq!(
        layout.drop_at(x, y),
        Some(DropTarget::Float),
        "its glyph band too"
    );
    // The numeral over a desk still lands on the desk.
    assert_eq!(
        layout.drop_at(two.x + 8.0, two.y + 6.0),
        Some(DropTarget::Desk(ws(2)))
    );
    assert_eq!(layout.drop_at(-40.0, -40.0), None);
}

#[test]
fn the_pill_matches_tahoe_cmd_tab_geometry_narrows_for_many_apps_and_centres_its_label() {
    let few = PillLayout::build(3);
    assert_eq!(few.icon, 128.0);
    assert_eq!(few.width, 24.0 + 3.0 * 128.0 + 2.0 * 6.0 + 24.0);
    assert_eq!(
        few.height, 176.0,
        "24 pt on all four sides, no bottom porch"
    );
    assert_eq!((few.radius(), few.select_radius()), (58.0, 33.28));
    // The selection square: the icon's rect inset 4 pt, so 120 pt, 28 pt from every edge.
    let [sx, sy, side, side_h] = few.square(0);
    assert_eq!((sx, sy, side, side_h), (28.0, 28.0, 120.0, 120.0));
    assert_eq!(few.height - (sy + side_h), 28.0);
    let [lx, ..] = few.square(1);
    assert_eq!(lx, 24.0 + 128.0 + 6.0 + 4.0);
    // The dots sit inside the square's bottom, clear of the icon's artwork.
    assert_eq!(few.pip_top() + look::PIP, 128.0 - 4.0 - 3.0);
    assert!(few.pip_top() >= few.icon * look::ICON_ART_BOTTOM);
    // The name's line ends 8 pt above the pill's bottom, inside its padding.
    assert_eq!(few.label_top(), 176.0 - 8.0 - 16.0);
    assert!(few.label_top() >= look::PILL_PAD + few.icon);
    let [x, w] = few.label(Some(1), 60.0);
    assert!(
        (x + w / 2.0 - (few.cell_x(1) + few.icon / 2.0)).abs() < 0.01,
        "centred under its icon"
    );
    let [x, w] = few.label(Some(0), 160.0);
    assert!(x >= look::PILL_PAD && x + w <= few.width - look::PILL_PAD + 0.01);
    let nine = PillLayout::build(9);
    assert_eq!(nine.icon, 128.0, "nine apps keep full size");
    assert!(
        PillLayout::build(10).icon < 128.0,
        "ten would pass 1,280 pt"
    );
    assert!(nine.width <= PANEL_SIZE.0);
    let many = PillLayout::build(40);
    assert!(many.width <= look::ROW_MAX_W + 2.0 * look::PILL_PAD + 0.01);
    assert!(many.icon < look::ICON);
    assert!((many.radius() / many.select_radius() - 58.0 / 33.28).abs() < 1e-4);
    let [px, pw, ..] = many.square(39);
    assert!(px + pw <= many.width - look::PILL_PAD + 0.01);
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
    let stage = StageLayout::build(&state(), 0.5, false);
    let [tx, ty, tw, _] = stage.tray;
    assert_eq!(ty, stage.pill.height + look::PILL_GAP);
    assert!((stage.pill_x + stage.pill.width / 2.0 - (tx + tw / 2.0)).abs() < 0.01);
    assert!(stage.width <= PANEL_SIZE.0 && stage.height <= PANEL_SIZE.1);
    // Centred in the panel, the pill lands at its exact vertical centre, the dock below.
    let room = PANEL_SIZE.1 - 2.0 * 48.0;
    let lift = stage.centring_lift(room);
    let top = (PANEL_SIZE.1 - (lift + stage.height)) / 2.0 + lift;
    assert!((top + stage.pill.height / 2.0 - PANEL_SIZE.1 / 2.0).abs() < 0.01);
    // Short of room, it rises only as far as keeps the dock inside.
    assert_eq!(stage.centring_lift(stage.height), 0.0);
    // A drag's drop pocket grows the dock rightward only: nothing on screen moves.
    let dragging = StageLayout::build(&state(), 0.5, true);
    assert_eq!(dragging.canvas_origin, stage.canvas_origin);
    assert_eq!(
        (dragging.width, dragging.pill_x),
        (stage.width, stage.pill_x)
    );
    assert_eq!(dragging.tray[0], tx);
    assert!(dragging.tray[2] > tw);
}

#[test]
fn a_pill_and_tray_a_few_points_apart_square_up_with_their_contents_centred() {
    let pill = PillLayout::build(6);
    let wide = pill.widened(pill.width + 20.0);
    assert_eq!(wide.width, pill.width + 20.0);
    assert!((wide.cell_x(0) - (pill.cell_x(0) + 10.0)).abs() < 0.01);
    let mut state = state();
    state.apps = (0..6).map(|_| state.apps[0].clone()).collect();
    let desks = (1..=5).map(|n| desk(n, Vec::new(), Vec::new())).collect();
    state.snapshot.displays = vec![display("d1", false, desks)];
    let stage = StageLayout::build(&state, 0.5, false);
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
    let floated = at(Some(DropTarget::Float));
    assert_eq!(floated.label(), "Float on Workspace 1");
    let drop = floated.drop().unwrap();
    assert_eq!(
        (drop.to, drop.float),
        (ws(1), Some(true)),
        "floats in place"
    );

    let chip = UiSwitcherSelection {
        workspace: ws(1),
        target: Some(SwitchWindowTarget::Window(99)),
    };
    let float = |target| DragState::fixture(DragSource::of(&state, chip, None), (0.0, 0.0), target);
    assert_eq!(float(Some(DropTarget::Float)).drop(), None);
    assert_eq!(float(Some(DropTarget::Float)).label(), "Already floating");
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
