//! Visual tokens for Ghost Slots: cool-slate OKLCH neutrals (`HUE = 255.0`), a recessed well in
//! Dark and Light that feels carved into the desktop rather than pasted over it, concentric
//! rounded corner brackets, and critically damped zero-bounce springs. Zero gaudy colour.

use std::time::Duration;

use rune::{Color, LoopSpec, Spring, oklch};

/// Every neutral sits on Spaceman's cool slate hue (`window_overlay::look`, `switcher::look`),
/// so no grey reads warm beside another.
pub const HUE: f32 = 255.0;

/// Matches macOS window corners (`window_overlay::dim::RADIUS` and `drag_overlay::RADIUS`).
pub const RADIUS: f32 = 12.0;
/// Corner-tick and guide inset from the slot's outer edge: clears the superellipse clip at 45°
/// while staying strictly concentric with [`RADIUS`].
pub const CORNER_INSET: f32 = 1.5;
pub const CORNER_RADIUS: f32 = RADIUS - CORNER_INSET;
const _: () = assert!(CORNER_RADIUS + CORNER_INSET == RADIUS);

pub const ENTER: Spring = Spring::new(0.14, 0.0);
pub const EXIT: Spring = Spring::new(0.11, 0.0);
pub const TRAVEL: Spring = Spring::new(0.20, 0.0);
pub const REST_SCALE: f32 = 0.985;

pub const LEAVE_FADE: Duration = Duration::from_millis(110);
pub const BREATHE: LoopSpec = LoopSpec::opacity(2.4, 0.0, 0.92, 0.30);

/// Cool-slate OKLCH palette for Dark and Light desktop appearances.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Palette {
    pub dark: bool,
}

impl Palette {
    #[must_use]
    pub const fn new(dark: bool) -> Self {
        Self { dark }
    }

    #[must_use]
    pub fn pick<T>(self, dark: T, light: T) -> T {
        if self.dark { dark } else { light }
    }

    /// Primary ink: single-launch app name.
    #[must_use]
    pub fn text(self) -> Color {
        self.pick(oklch(0.925, 0.005, HUE), oklch(0.23, 0.010, HUE))
    }

    /// Secondary ink: tiled ghost slot app name.
    #[must_use]
    pub fn quiet(self) -> Color {
        self.pick(oklch(0.82, 0.007, HUE), oklch(0.35, 0.010, HUE))
    }

    /// Tertiary ink: `"Launching…"` status and `esc` dismiss hint.
    #[must_use]
    pub fn faint(self) -> Color {
        self.pick(oklch(0.64, 0.009, HUE), oklch(0.49, 0.010, HUE))
    }

    /// Backdrop blur radius (in points) softening wallpaper noise behind the carved well.
    #[must_use]
    pub fn blur(self) -> f32 {
        self.pick(16.0, 18.0)
    }

    /// Top of the recessed well: deeper than the surrounding wallpaper in both Dark and Light so
    /// the slot reads physically carved into the desktop.
    #[must_use]
    pub fn well_top(self) -> Color {
        self.pick(
            oklch(0.125, 0.010, HUE).alpha(0.62),
            oklch(0.795, 0.014, HUE).alpha(0.42),
        )
    }

    /// Bottom of the recessed well: opens slightly toward the lower catchlight lip.
    #[must_use]
    pub fn well_bottom(self) -> Color {
        self.pick(
            oklch(0.155, 0.009, HUE).alpha(0.48),
            oklch(0.845, 0.011, HUE).alpha(0.30),
        )
    }

    /// Top and bottom edge of the carved rim: shadowed along the upper crease, catching light
    /// along the lower lip (the optical inverse of an elevated live window).
    #[must_use]
    pub fn well_lip(self) -> (Color, Color) {
        self.pick(
            (Color::BLACK.alpha(0.34), Color::WHITE.alpha(0.13)),
            (
                oklch(0.20, 0.012, HUE).alpha(0.15),
                Color::WHITE.alpha(0.82),
            ),
        )
    }

    /// Subtle inner shadow along the upper crease of the carved slot.
    #[must_use]
    pub fn inset_shadow(self) -> Color {
        self.pick(
            Color::BLACK.alpha(0.40),
            oklch(0.20, 0.012, HUE).alpha(0.10),
        )
    }

    /// Crisp low-contrast rounded corner ticks marking the incoming window's four corners.
    #[must_use]
    pub fn corner_tick(self) -> Color {
        self.pick(
            oklch(0.82, 0.007, HUE).alpha(0.34),
            oklch(0.28, 0.012, HUE).alpha(0.32),
        )
    }

    /// Whisper-quiet hairline dashes connecting the corner brackets on long edges.
    #[must_use]
    pub fn perimeter_dash(self) -> Color {
        self.pick(
            Color::WHITE.alpha(0.085),
            oklch(0.24, 0.012, HUE).alpha(0.10),
        )
    }

    /// Muted layer opacity for the real macOS app icon so live windows always dominate.
    #[must_use]
    pub fn icon_opacity(self) -> f32 {
        self.pick(0.72, 0.78)
    }

    /// Breathing status dot ink.
    #[must_use]
    pub fn status_dot(self) -> Color {
        self.pick(oklch(0.74, 0.010, HUE), oklch(0.44, 0.012, HUE))
    }

    /// Mini `esc` keycap fill and border.
    #[must_use]
    pub fn esc_badge(self) -> (Color, Color) {
        self.pick(
            (Color::WHITE.alpha(0.05), Color::WHITE.alpha(0.11)),
            (
                oklch(0.20, 0.010, HUE).alpha(0.05),
                oklch(0.20, 0.010, HUE).alpha(0.13),
            ),
        )
    }

    /// Geometric fallback squircle gradient `(top, bottom)` and rim `(top, bottom)`.
    #[must_use]
    pub fn fallback_squircle(self) -> ((Color, Color), (Color, Color), Color) {
        self.pick(
            (
                (oklch(0.265, 0.011, HUE), oklch(0.205, 0.009, HUE)),
                (Color::WHITE.alpha(0.20), Color::WHITE.alpha(0.07)),
                Color::WHITE.alpha(0.10),
            ),
            (
                (oklch(0.945, 0.007, HUE), oklch(0.885, 0.010, HUE)),
                (
                    Color::WHITE.alpha(0.85),
                    oklch(0.20, 0.010, HUE).alpha(0.12),
                ),
                oklch(0.25, 0.010, HUE).alpha(0.10),
            ),
        )
    }
}
