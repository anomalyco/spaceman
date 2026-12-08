//! Pure Rune view functions for Ghost Slots: the recessed well, concentric 12 pt corner brackets,
//! whisper-faint edge dashes, real macOS icon (with geometric reticle fallback), title-free app
//! display name, breathing `"Launching…"` indicator, and understated `esc` dismiss hint.

use std::collections::HashMap;

use rune::{
    Color, El, LineCap, Shadow, Shape, SpringPair, TextStyle, Transition, col, el, row, text,
};
use spaceman::Rect;

use super::{
    CORNER_INSET, CORNER_RADIUS, ENTER, EXIT, GhostDisplay, GhostSlot, Palette, RADIUS, REST_SCALE,
    SlotTier, TRAVEL, display_name_for, local_rect, look,
};
use crate::hud::Icons;

const CORNER_STEPS: usize = 16;
const CORNER_STROKE: f32 = 1.25;
const DASH_LEN: f32 = 5.0;
const DASH_GAP: f32 = 8.0;
const DASH_CLEARANCE: f32 = 10.0;

/// Renders the app's real macOS icon at `size` with softly muted presence, or a crisp geometric
/// squircle reticle with the app's initial when the app isn't installed locally.
#[must_use]
pub fn app_icon_el(
    icons: &Icons,
    bundle_id: &str,
    display_name: &str,
    size: f32,
    hair: f32,
    pal: Palette,
) -> El {
    let key = format!("ghost-icon-{bundle_id}");
    if let Some(pixels) = icons.get(bundle_id) {
        return el()
            .key(key)
            .size(size, size)
            .layer_opacity(pal.icon_opacity())
            .pixels(pixels)
            .a11y_hidden();
    }

    let ((bg_top, bg_bottom), (rim_top, rim_bottom), guide) = pal.fallback_squircle();
    let radius = (size * 0.225).round().max(4.0);
    let (mid, ring_r, inset) = (size / 2.0, size * 0.31, size * 0.16);
    let circle: Vec<[f32; 2]> = (0..=24)
        .map(|i| {
            let a = std::f32::consts::TAU * i as f32 / 24.0;
            [mid + ring_r * a.cos(), mid + ring_r * a.sin()]
        })
        .collect();
    let reticle = Shape::new()
        .stroke_with(circle, true, hair.max(0.75), LineCap::Round, guide)
        .line(
            [mid, inset],
            [mid, size - inset],
            hair,
            LineCap::Butt,
            guide,
        )
        .line(
            [inset, mid],
            [size - inset, mid],
            hair,
            LineCap::Butt,
            guide,
        );
    let initial = display_name
        .chars()
        .next()
        .map(String::from)
        .unwrap_or_else(|| "A".to_owned());

    el().key(key)
        .size(size, size)
        .radius(radius)
        .continuous_corners()
        .fill(bg_bottom)
        .gradient(bg_top, bg_bottom)
        .border_gradient(hair, rim_top, rim_bottom)
        .layer_opacity(pal.icon_opacity())
        .a11y_hidden()
        .child(
            el().key("reticle")
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .shape(reticle),
        )
        .child(
            row().key("initial-wrap").w_full().h_full().center().child(
                text(initial)
                    .key("initial")
                    .font(TextStyle::new((size * 0.42).max(9.0), 600.0))
                    .color(pal.quiet()),
            ),
        )
}

/// Concentric corner-arc brackets and ultra-faint edge dashes inside a slot of `(width, height)`.
fn perimeter_marks_el(width: f32, height: f32, hair: f32, pal: Palette) -> El {
    let inset = CORNER_INSET;
    let r = CORNER_RADIUS
        .min((width / 2.0 - inset).max(1.0))
        .min((height / 2.0 - inset).max(1.0));
    let arm = 11.0_f32.min((width.min(height) * 0.14).max(3.0));
    let tick_color = pal.corner_tick();

    let arc_pts = |cx: f32, cy: f32, start_deg: f32, end_deg: f32| -> Vec<[f32; 2]> {
        (0..=CORNER_STEPS)
            .map(|step| {
                let t = step as f32 / CORNER_STEPS as f32;
                let a = (start_deg + (end_deg - start_deg) * t).to_radians();
                [cx + r * a.cos(), cy + r * a.sin()]
            })
            .collect()
    };

    let mut shape = Shape::new();
    for (start_pt, (cx, cy, s_deg, e_deg), end_pt) in [
        (
            [inset, inset + r + arm],
            (inset + r, inset + r, 180.0, 270.0),
            [inset + r + arm, inset],
        ),
        (
            [width - inset - r - arm, inset],
            (width - inset - r, inset + r, 270.0, 360.0),
            [width - inset, inset + r + arm],
        ),
        (
            [width - inset, height - inset - r - arm],
            (width - inset - r, height - inset - r, 0.0, 90.0),
            [width - inset - r - arm, height - inset],
        ),
        (
            [inset + r + arm, height - inset],
            (inset + r, height - inset - r, 90.0, 180.0),
            [inset, height - inset - r - arm],
        ),
    ] {
        let mut pts = vec![start_pt];
        pts.extend(arc_pts(cx, cy, s_deg, e_deg));
        pts.push(end_pt);
        shape = shape.stroke_with(pts, false, CORNER_STROKE, LineCap::Round, tick_color);
    }

    let (dash_color, dash_stroke) = (pal.perimeter_dash(), hair.max(0.8));
    let h_start = inset + r + arm + DASH_CLEARANCE;
    if width - 2.0 * h_start >= 24.0 {
        for y in [inset, height - inset] {
            shape = add_centered_dashes(
                shape,
                h_start,
                width - h_start,
                y,
                true,
                dash_stroke,
                dash_color,
            );
        }
    }
    let v_start = inset + r + arm + DASH_CLEARANCE;
    if height - 2.0 * v_start >= 24.0 {
        for x in [inset, width - inset] {
            shape = add_centered_dashes(
                shape,
                v_start,
                height - v_start,
                x,
                false,
                dash_stroke,
                dash_color,
            );
        }
    }

    el().key("perimeter-marks")
        .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
        .shape(shape)
        .a11y_hidden()
}

fn add_centered_dashes(
    mut shape: Shape,
    start: f32,
    end: f32,
    fixed: f32,
    horizontal: bool,
    stroke: f32,
    color: Color,
) -> Shape {
    let (span, step) = (end - start, DASH_LEN + DASH_GAP);
    let count = ((span + DASH_GAP) / step).floor() as usize;
    if count == 0 {
        return shape;
    }
    let used = count as f32 * DASH_LEN + count.saturating_sub(1) as f32 * DASH_GAP;
    let mut cursor = start + (span - used) / 2.0;
    for _ in 0..count {
        let (a, b) = if horizontal {
            ([cursor, fixed], [cursor + DASH_LEN, fixed])
        } else {
            ([fixed, cursor], [fixed, cursor + DASH_LEN])
        };
        shape = shape.line(a, b, stroke, LineCap::Round, color);
        cursor += step;
    }
    shape
}

fn dismiss_hint_el(width: f32, hair: f32, pal: Palette) -> El {
    let (badge_fill, badge_rim) = pal.esc_badge();
    let cap = row()
        .key("esc-cap")
        .h(18.0)
        .px(6.0)
        .center()
        .radius(5.0)
        .continuous_corners()
        .fill(badge_fill)
        .border(hair, badge_rim)
        .child(
            text("esc")
                .key("esc-legend")
                .font(TextStyle::new(10.0, 530.0).lh(12.0))
                .color(pal.faint()),
        );
    let mut hint = row()
        .key("dismiss-hint")
        .pin(None, Some(13.0), Some(15.0), None)
        .gap(6.0)
        .center_y()
        .opacity(0.84)
        .child(cap);
    if width >= 360.0 {
        hint = hint.child(
            text("Dismiss")
                .key("dismiss-label")
                .font(TextStyle::new(10.5, 450.0).lh(13.0))
                .color(pal.faint()),
        );
    }
    hint
}

/// Renders one Ghost Slot as a pure Rune element positioned inside `screen`.
#[must_use]
pub fn ghost_slot_el(
    slot: &GhostSlot,
    screen: Rect,
    icons: &Icons,
    names: &HashMap<String, String>,
    hair: f32,
    pal: Palette,
    reduce_motion: bool,
) -> El {
    let (x, y, width, height) = local_rect(slot, screen);
    let tier = SlotTier::classify(width, height);
    let icon_size = tier.icon_size(width, height);
    let app_name = display_name_for(&slot.bundle_id, names);
    let (lip_top, lip_bottom) = pal.well_lip();

    let max_text_w = (width - 32.0).max(40.0);
    let hero = matches!(tier, SlotTier::Hero) || slot.status.is_hero_launch();
    let title_weight = match (pal.dark, hero) {
        (true, true) => 560.0,
        (true, false) => 540.0,
        (false, true) => 580.0,
        (false, false) => 560.0,
    };
    let (title_size, title_lh, stack_gap) = match tier {
        SlotTier::Hero => (14.5, 18.0, 14.0),
        SlotTier::Regular => (13.0, 16.0, 10.0),
        SlotTier::Compact => (12.0, 15.0, 7.0),
        SlotTier::Micro => (12.0, 15.0, 0.0),
    };
    let title_color = if hero { pal.text() } else { pal.quiet() };

    let mut center_stack = col()
        .key("slot-center")
        .w_full()
        .h_full()
        .center()
        .gap(stack_gap)
        .child(app_icon_el(
            icons,
            &slot.bundle_id,
            &app_name,
            icon_size,
            hair,
            pal,
        ));

    if tier.shows_title() {
        let mut label_block = col()
            .key("slot-labels")
            .center()
            .gap(if matches!(tier, SlotTier::Hero) {
                4.0
            } else {
                3.0
            })
            .child(
                text(app_name)
                    .key("app-name")
                    .font(TextStyle::new(title_size, title_weight).lh(title_lh))
                    .color(title_color)
                    .max_w(max_text_w)
                    .truncate(),
            );

        if tier.shows_status() {
            let dot = el()
                .key("status-dot")
                .size(5.0, 5.0)
                .radius(2.5)
                .fill(pal.status_dot());
            let dot = if reduce_motion {
                dot.opacity(0.68)
            } else {
                dot.looping(look::BREATHE)
            };
            let (s_size, s_lh) = if matches!(tier, SlotTier::Hero) {
                (12.0, 16.0)
            } else {
                (11.0, 14.0)
            };
            label_block = label_block.child(
                row()
                    .key("status-row")
                    .gap(6.0)
                    .center_y()
                    .child(dot)
                    .child(
                        text(slot.status.label())
                            .key("status-text")
                            .font(TextStyle::new(s_size, 450.0).lh(s_lh))
                            .color(pal.faint())
                            .max_w((max_text_w - 14.0).max(28.0))
                            .truncate(),
                    ),
            );
        }
        center_stack = center_stack.child(label_block);
    }

    let springs = SpringPair::new(ENTER, EXIT);
    let transition = if reduce_motion {
        Transition::opacity().springs(springs)
    } else {
        Transition::scale(REST_SCALE).springs(springs)
    };

    let mut card = el()
        .key(format!("ghost-slot-{}", slot.key))
        .absolute(x, y)
        .size(width, height)
        .radius(RADIUS)
        .continuous_corners()
        .clip_rounded(RADIUS)
        .backdrop_blur(pal.blur())
        .fill(pal.well_bottom())
        .gradient(pal.well_top(), pal.well_bottom())
        .border_gradient(hair, lip_top, lip_bottom)
        .box_shadow(Shadow {
            y: 1.5,
            blur: 6.0,
            color: pal.inset_shadow(),
            inset: true,
            ..Shadow::default()
        })
        .transition(transition)
        .a11y_hidden()
        .child(perimeter_marks_el(width, height, hair, pal))
        .child(center_stack);

    if !reduce_motion {
        card = card.motion(TRAVEL);
    }
    if slot.dismiss_hint && tier.shows_dismiss_hint(width, height) {
        card = card.child(dismiss_hint_el(width, hair, pal));
    }
    card
}

/// Renders every Ghost Slot on `display` inside a display-sized click-through container.
#[must_use]
pub fn ghost_display_el(
    display: &GhostDisplay,
    icons: &Icons,
    names: &HashMap<String, String>,
    hair: f32,
    pal: Palette,
    reduce_motion: bool,
) -> El {
    el().key(format!("ghost-display-{}", display.display_id))
        .w_full()
        .h_full()
        .a11y_hidden()
        .children(display.slots.iter().map(|slot| {
            ghost_slot_el(slot, display.screen, icons, names, hair, pal, reduce_motion)
        }))
}
