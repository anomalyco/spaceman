//! Reading a layout back from windows that already fill the display.

use super::{Child, LayoutTree, MIN_TILE_EXTENT, Node, extent, leading, longer_axis};
use crate::{Axis, Rect, SlotId};

/// How far an edge may sit from its cell's: apps that size in character cells
/// stop a little short of the frame they were given.
const EDGE_TOLERANCE: i32 = 16;

impl LayoutTree {
    /// The layout whose tiles are `cells`, when two or more of them fill `canvas`
    /// with straight splits and no gaps or overlaps. `None` for any other arrangement.
    pub(crate) fn from_cells(canvas: Rect, cells: &[(SlotId, Rect)]) -> Option<Self> {
        (cells.len() >= 2)
            .then(|| split_region(canvas, cells.to_vec()))
            .flatten()
            .map(|root| Self { root })
    }

    /// Whether this layout already puts every one of `cells` where it is.
    pub(crate) fn shows_cells(&self, canvas: Rect, cells: &[(SlotId, Rect)]) -> bool {
        let placements = self.placements(canvas);
        cells.iter().all(|(slot, cell)| {
            placements
                .iter()
                .any(|(id, frame)| id == slot && fills(*cell, *frame))
        })
    }
}

fn split_region(region: Rect, cells: Vec<(SlotId, Rect)>) -> Option<Node> {
    if let [(slot, cell)] = cells[..] {
        return fills(cell, region).then_some(Node::Leaf(slot));
    }
    let longer = longer_axis(region);
    let other = match longer {
        Axis::Horizontal => Axis::Vertical,
        Axis::Vertical => Axis::Horizontal,
    };
    [longer, other]
        .into_iter()
        .find_map(|axis| split_along(region, axis, cells.clone()))
}

/// Cut `region` at every straight seam across `axis`.
fn split_along(region: Rect, axis: Axis, mut cells: Vec<(SlotId, Rect)>) -> Option<Node> {
    cells.sort_by_key(|(_, cell)| leading(*cell, axis));
    let mut groups: Vec<(i32, Vec<(SlotId, Rect)>)> = Vec::new();
    let mut reached = i32::MIN;
    for (slot, cell) in cells {
        let start = leading(cell, axis);
        match groups.last_mut() {
            Some((_, group)) if start < reached.saturating_sub(EDGE_TOLERANCE) => {
                group.push((slot, cell));
            }
            // A window short of its cell still starts where the cell does, so the
            // next window's start is the seam.
            Some(_) => groups.push((start, vec![(slot, cell)])),
            None => groups.push((leading(region, axis), vec![(slot, cell)])),
        }
        reached = reached.max(trailing(cell, axis)?);
    }
    if groups.len() < 2 {
        return None;
    }
    let ends: Vec<i32> = groups
        .iter()
        .skip(1)
        .map(|(start, _)| *start)
        .chain([trailing(region, axis)?])
        .collect();
    let children = groups
        .into_iter()
        .zip(ends)
        .map(|((start, group), end)| {
            let length = end.checked_sub(start)?;
            if length < MIN_TILE_EXTENT {
                return None;
            }
            let part = match axis {
                Axis::Horizontal => Rect {
                    x: start,
                    width: length,
                    ..region
                },
                Axis::Vertical => Rect {
                    y: start,
                    height: length,
                    ..region
                },
            };
            Some(Child {
                weight: u32::try_from(extent(part, axis)).ok()?,
                node: split_region(part, group)?,
            })
        })
        .collect::<Option<Vec<_>>>()?;
    Some(Node::Split {
        axis,
        auto_axis: axis == longer_axis(region),
        children,
    })
}

fn trailing(frame: Rect, axis: Axis) -> Option<i32> {
    leading(frame, axis).checked_add(extent(frame, axis))
}

fn fills(cell: Rect, region: Rect) -> bool {
    let tolerance = EDGE_TOLERANCE.unsigned_abs();
    [Axis::Horizontal, Axis::Vertical].into_iter().all(|axis| {
        let (Some(cell_end), Some(region_end)) = (trailing(cell, axis), trailing(region, axis))
        else {
            return false;
        };
        leading(cell, axis).abs_diff(leading(region, axis)) <= tolerance
            && cell_end.abs_diff(region_end) <= tolerance
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extreme_coordinates_do_not_overflow() {
        let canvas = Rect {
            x: 0,
            y: 0,
            width: 1000,
            height: 800,
        };
        let overflowing = Rect {
            x: i32::MAX - 10,
            y: 0,
            width: 500,
            height: 800,
        };
        let normal = Rect {
            x: 0,
            y: 0,
            width: 500,
            height: 800,
        };
        assert!(
            LayoutTree::from_cells(canvas, &[(SlotId(1), normal), (SlotId(2), overflowing)])
                .is_none()
        );
        assert!(
            LayoutTree::from_cells(overflowing, &[(SlotId(1), normal), (SlotId(2), normal)])
                .is_none()
        );

        // `end - start` would overflow i32 across extreme negative and positive seams.
        let wide_canvas = Rect {
            x: i32::MIN,
            y: 0,
            width: 100,
            height: 800,
        };
        let far_right = Rect {
            x: i32::MAX - 100,
            y: 0,
            width: 50,
            height: 800,
        };
        assert!(
            LayoutTree::from_cells(
                wide_canvas,
                &[(SlotId(1), wide_canvas), (SlotId(2), far_right)]
            )
            .is_none()
        );

        let right = Rect {
            x: 500,
            y: 0,
            width: 500,
            height: 800,
        };
        let tree = LayoutTree::from_cells(canvas, &[(SlotId(1), normal), (SlotId(2), right)])
            .expect("valid two-column layout");
        assert!(!tree.shows_cells(canvas, &[(SlotId(1), overflowing)]));
    }
}
