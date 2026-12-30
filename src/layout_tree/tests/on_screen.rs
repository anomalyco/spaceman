use crate::{Rect, SlotId};

use super::LayoutTree;

const CANVAS: Rect = rect(0, 0, 1200, 800);

const fn rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}

#[test]
fn cells_that_fill_the_canvas_read_back_as_their_layout() {
    // Uneven columns, a nested stack, and a window 9 px short of its cell.
    let cells = [
        (SlotId(3), rect(300, 500, 500, 300)),
        (SlotId(1), rect(0, 0, 291, 800)),
        (SlotId(4), rect(800, 0, 400, 800)),
        (SlotId(2), rect(300, 0, 500, 500)),
    ];
    let tree = LayoutTree::from_cells(CANVAS, &cells).unwrap();
    assert_eq!(
        tree.placements(CANVAS),
        vec![
            (SlotId(1), rect(0, 0, 300, 800)),
            (SlotId(2), rect(300, 0, 500, 500)),
            (SlotId(3), rect(300, 500, 500, 300)),
            (SlotId(4), rect(800, 0, 400, 800)),
        ]
    );
    assert!(tree.shows_cells(CANVAS, &cells));
}

#[test]
fn other_arrangements_are_not_a_layout() {
    let left = (SlotId(1), rect(0, 0, 600, 800));
    let right = rect(600, 0, 600, 800);
    for cells in [
        vec![],
        vec![(SlotId(1), CANVAS)],
        vec![(SlotId(1), CANVAS), (SlotId(2), CANVAS)],
        // A hole, an overlap, and an overhang.
        vec![left, (SlotId(2), rect(600, 0, 600, 600))],
        vec![left, (SlotId(2), rect(500, 0, 700, 800))],
        vec![
            left,
            (
                SlotId(2),
                Rect {
                    width: 700,
                    ..right
                },
            ),
        ],
        // A pinwheel has no straight seam.
        vec![
            (SlotId(1), rect(0, 0, 800, 200)),
            (SlotId(2), rect(800, 0, 400, 600)),
            (SlotId(3), rect(400, 600, 800, 200)),
            (SlotId(4), rect(0, 200, 400, 600)),
            (SlotId(5), rect(400, 200, 400, 400)),
        ],
    ] {
        assert_eq!(LayoutTree::from_cells(CANVAS, &cells), None, "{cells:?}");
    }
}
