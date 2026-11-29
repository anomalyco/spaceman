//! The Desk Switcher's visual tokens: two pills of layered obsidian glass on the same cool slate
//! hue as the Window overlay, concentric radii with compile-time proofs, app tints sampled from
//! each icon, and critically damped zero-bounce springs. Never shows window titles.

use std::collections::HashMap;

use rune::{Color, El, Shadow, Spring, TextStyle, oklch};

/// Every neutral sits on this cool slate hue, matching `window_overlay::look`.
const HUE: f32 = 255.0;

// Top pill: the ⌘Tab app row.
pub const PILL_RADIUS: f32 = 30.0;
pub const PILL_PAD_X: f32 = 12.0;
/// Pill and tray widths closer than this snap to the wider one.
pub const MATCH_W: f32 = 48.0;
pub const PILL_PAD_TOP: f32 = 10.0;
pub const PILL_PAD_BOTTOM: f32 = 6.0;
/// One app's column, and the most the row may span before columns narrow.
pub const CELL_W: f32 = 76.0;
pub const PILL_MAX_W: f32 = 1000.0;
pub const ICON: f32 = 56.0;
/// The lit pedestal behind the selected app, inset so its corners run concentric with the pill.
pub const PEDESTAL_INSET_X: f32 = 4.0;
pub const PEDESTAL_H: f32 = 76.0;
pub const PEDESTAL_RADIUS: f32 = 20.0;
const _: () = assert!(PEDESTAL_RADIUS + PILL_PAD_TOP == PILL_RADIUS);
pub const ICON_TOP: f32 = 7.0;
pub const PIP: f32 = 4.0;
pub const PIP_GAP: f32 = 3.0;
pub const PIP_TOP: f32 = 66.0;
pub const MAX_PIPS: usize = 6;
pub const LABEL_H: f32 = 24.0;
pub const LABEL_W: f32 = 240.0;
/// The tray floats this far below the pill.
pub const PILL_GAP: f32 = 12.0;

// Bottom pill: the desk tray.
pub const TRAY_RADIUS: f32 = 24.0;
pub const TRAY_PAD_X: f32 = 14.0;
pub const TRAY_PAD_TOP: f32 = 10.0;
pub const TRAY_PAD_BOTTOM: f32 = 14.0;
pub const TRAY_MAX_W: f32 = 980.0;
/// Resting tray strength while Tab flicks through apps, and its lift once it wakes.
pub const TRAY_REST_OPACITY: f32 = 0.84;
pub const TRAY_LIFT: f32 = 3.0;

/// Every desk screen shares one height; its width follows its display's shape.
pub const SCREEN_H: f32 = 100.0;
pub const LANDSCAPE_W: f32 = 160.0;
pub const SCREEN_RADIUS: f32 = 12.0;
pub const SCREEN_INSET: f32 = 5.0;
pub const TILE_RADIUS: f32 = 7.0;
const _: () = assert!(TILE_RADIUS + SCREEN_INSET == SCREEN_RADIUS);
pub const TILE_GAP: f32 = 1.5;
pub const TILE_BAR_H: f32 = 7.0;
/// A tile at least this tall shows its title strip and traffic lights.
pub const TILE_BAR_MIN_H: f32 = 34.0;
pub const STACK_CHIP_H: f32 = 22.0;
pub const STACK_CHIP_W: f32 = 26.0;
pub const STACK_CHIP_GAP: f32 = 4.0;
pub const STACK_CHIP_RADIUS: f32 = 6.0;

pub const RING_OUTSET: f32 = 2.0;
pub const RING_STROKE: f32 = 2.0;

pub const HEADER_H: f32 = 20.0;
pub const HEADER_GAP: f32 = 6.0;

/// The recessed Float Shelf under a desk with floating or Scratchpad windows.
pub const SHELF_GAP: f32 = 7.0;
pub const SHELF_H: f32 = 30.0;
pub const SHELF_PAD: f32 = 3.0;
pub const SHELF_RADIUS: f32 = 10.0;
pub const CHIP: f32 = 24.0;
pub const CHIP_RADIUS: f32 = 7.0;
pub const CHIP_GAP: f32 = 4.0;
const _: () = assert!(CHIP_RADIUS + SHELF_PAD == SHELF_RADIUS);
const _: () = assert!(CHIP + 2.0 * SHELF_PAD == SHELF_H);

pub const CARD_GAP: f32 = 12.0;
pub const ROW_GAP: f32 = 14.0;
pub const DISPLAY_LABEL_H: f32 = 16.0;
pub const DISPLAY_LABEL_GAP: f32 = 6.0;
pub const DISPLAY_GAP: f32 = 26.0;
pub const MAX_CARDS_PER_ROW: usize = 5;

/// The header's Float drop pill, shown only while a window is dragged.
pub const FLOAT_DROP_W: f32 = 52.0;
pub const FLOAT_DROP_H: f32 = 18.0;

// Drag ghost.
pub const GHOST_H: f32 = 46.0;
pub const GHOST_ICON: f32 = 30.0;
pub const GHOST_RADIUS: f32 = 15.0;
/// The ghost rides this far beside the pointer, off the target it lights.
pub const GHOST_OFFSET: f32 = 14.0;
/// How far the pointer travels before a press becomes a drag.
pub const DRAG_SLOP: f32 = 4.0;

// Motion: critically damped springs (zero bounce).
pub const ENTER: Spring = Spring::new(0.11, 0.0);
pub const EXIT: Spring = Spring::new(0.085, 0.0);
pub const PEDESTAL: Spring = Spring::new(0.14, 0.0);
pub const RING: Spring = Spring::new(0.14, 0.0);
pub const RING_LEAD: Spring = Spring::new(0.115, 0.0);
pub const RING_TRAIL: Spring = Spring::new(0.155, 0.0);
pub const REFLOW: Spring = Spring::new(0.24, 0.0);
pub const WAKE: Spring = Spring::new(0.17, 0.0);
pub const HOVER: Spring = Spring::new(0.07, 0.0);
pub const REST_SCALE: f32 = 0.965;
pub const ENTER_DROP: f32 = 6.0;

/// Primary ink: selected app name, bright workspace badge.
#[must_use]
pub fn text() -> Color {
    oklch(0.94, 0.004, HUE)
}

/// Secondary ink: resting workspace numbers, display labels.
#[must_use]
pub fn quiet() -> Color {
    oklch(0.78, 0.007, HUE)
}

/// Tertiary ink: inactive metadata and drop hints.
#[must_use]
pub fn faint() -> Color {
    oklch(0.60, 0.009, HUE)
}

/// Dark ink printed on a bright white pill (selected workspace badge, a hot drop target).
#[must_use]
pub fn ink_on_bright() -> Color {
    oklch(0.19, 0.010, HUE)
}

/// Crisp luminous cool-white stroke for the springing selection focus ring.
#[must_use]
pub fn ring_stroke() -> Color {
    oklch(0.965, 0.003, HUE)
}

/// A miniature window's body, top and bottom of its gradient.
#[must_use]
pub fn tile_top() -> Color {
    oklch(0.355, 0.008, HUE)
}

#[must_use]
pub fn tile_bottom() -> Color {
    oklch(0.285, 0.008, HUE)
}

/// A desk screen's recessed well.
#[must_use]
pub fn well() -> Color {
    oklch(0.13, 0.008, HUE).alpha(0.55)
}

#[must_use]
pub fn white(alpha: f32) -> Color {
    Color::WHITE.alpha(alpha)
}

#[must_use]
pub fn black(alpha: f32) -> Color {
    Color::BLACK.alpha(alpha)
}

/// The glow an app casts: its icon's colour at one shared lightness and at most a calm
/// chroma, so every app glows equally bright; a cool white for an app without one.
#[must_use]
pub fn tint(tints: &HashMap<String, [f32; 3]>, bundle: Option<&str>) -> Color {
    let Some(&[r, g, b]) = bundle.and_then(|bundle| tints.get(bundle)) else {
        return oklch(0.86, 0.02, HUE);
    };
    let decode = |c: f32| {
        if c <= 0.040_45 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    };
    let [_, a, b, _] = Color {
        r: decode(r),
        g: decode(g),
        b: decode(b),
        a: 1.0,
    }
    .to_oklab();
    let chroma = a.hypot(b).max(1e-4);
    let scale = chroma.min(0.15) / chroma;
    Color::from_oklab([0.76, a * scale, b * scale, 1.0])
}

#[must_use]
pub fn app_label_style() -> TextStyle {
    TextStyle::new(13.0, 600.0).lh(16.0)
}

#[must_use]
pub fn app_label_meta_style() -> TextStyle {
    TextStyle::new(13.0, 460.0).lh(16.0)
}

#[must_use]
pub fn ws_badge_style(selected: bool) -> TextStyle {
    TextStyle {
        features: "'tnum' 1",
        ..TextStyle::new(11.5, if selected { 650.0 } else { 560.0 }).lh(15.0)
    }
}

#[must_use]
pub fn display_label_style() -> TextStyle {
    TextStyle::new(11.0, 540.0).lh(14.0)
}

#[must_use]
pub fn whisper_style() -> TextStyle {
    TextStyle::new(10.5, 560.0).lh(13.0)
}

#[must_use]
pub fn ghost_title_style() -> TextStyle {
    TextStyle::new(13.0, 600.0).lh(16.0)
}

#[must_use]
pub fn ghost_meta_style() -> TextStyle {
    TextStyle::new(11.5, 500.0).lh(14.0)
}

fn shadow(y: f32, blur: f32, spread: f32, alpha: f32) -> Shadow {
    Shadow {
        y,
        blur,
        spread,
        color: black(alpha),
        ..Shadow::default()
    }
}

/// Layered obsidian glass: top-lit cool obsidian fill, a specular top-to-bottom hairline rim,
/// a catchlight along the top, an outer dark hairline so it holds its edge over bright white
/// pages, and layered elevation shadows.
pub fn glass(surface: El, radius: f32, hair: f32) -> El {
    surface
        .radius(radius)
        .continuous_corners()
        .fill(oklch(0.185, 0.008, HUE))
        .gradient(oklch(0.228, 0.008, HUE), oklch(0.172, 0.008, HUE))
        .border_gradient(hair, white(0.32), white(0.07))
        .outline(hair, 0.0, black(0.62))
        .box_shadow(Shadow {
            y: 1.0,
            color: white(0.08),
            inset: true,
            ..Shadow::default()
        })
        .box_shadow(shadow(1.0, 2.0, 0.0, 0.24))
        .box_shadow(shadow(10.0, 24.0, -6.0, 0.32))
        .box_shadow(shadow(30.0, 64.0, -16.0, 0.42))
}

/// A recessed surface (a desk's screen, the Float Shelf): darker than the glass and shaded
/// from above, so it reads as sunk into it.
pub fn recessed(surface: El, radius: f32, hair: f32, lit: bool) -> El {
    surface
        .radius(radius)
        .continuous_corners()
        .fill(well())
        .border(hair, white(if lit { 0.17 } else { 0.075 }))
        .box_shadow(Shadow {
            y: 1.0,
            blur: 3.0,
            color: black(0.45),
            inset: true,
            ..Shadow::default()
        })
}

/// The lift under a miniature window or chip.
#[must_use]
pub fn tile_drop() -> Shadow {
    shadow(1.0, 3.0, 0.0, 0.34)
}
