//! The Desk Switcher's visual tokens: two pills of real Liquid Glass (`NSGlassEffectView`
//! through Rune's `SystemMaterial::Glass` in the live panel, a backdrop blur standing in for it
//! in Playground renders) under a whisper of frost, a specular rim and Core Animation contact and
//! ambient shadows, in both Dark and Light appearance. Etched-glass desk wells and frosted window
//! sheets on one cool slate hue, concentric radii with compile-time proofs, app tints sampled from
//! each icon, and critically damped zero-bounce springs. Never shows window titles.

use std::collections::HashMap;

use rune::{Color, El, Shadow, Spring, SystemMaterial, TextStyle, el, oklch};

/// Every neutral sits on this cool slate hue, matching `window_overlay::look`.
const HUE: f32 = 255.0;

// Top pill: the ⌘Tab app row.
pub const PILL_RADIUS: f32 = 34.0;
pub const PILL_PAD_X: f32 = 12.0;
/// Pill and tray widths closer than this snap to the wider one.
pub const MATCH_W: f32 = 48.0;
pub const PILL_PAD_TOP: f32 = 12.0;
pub const PILL_PAD_BOTTOM: f32 = 8.0;
/// One app's column, and the most the row may span before columns narrow.
pub const CELL_W: f32 = 80.0;
pub const PILL_MAX_W: f32 = 1000.0;
pub const ICON: f32 = 62.0;
/// The glass selection lens behind the selected app, inset so its corners run concentric with
/// the pill.
pub const PEDESTAL_INSET_X: f32 = 3.0;
pub const PEDESTAL_H: f32 = 84.0;
pub const PEDESTAL_RADIUS: f32 = 22.0;
const _: () = assert!(PEDESTAL_RADIUS + PILL_PAD_TOP == PILL_RADIUS);
pub const ICON_TOP: f32 = 7.0;
pub const PIP: f32 = 4.0;
pub const PIP_GAP: f32 = 3.0;
pub const PIP_TOP: f32 = 73.0;
const _: () = assert!(PIP_TOP >= ICON_TOP + ICON + 3.0 && PIP_TOP + PIP <= PEDESTAL_H - 5.0);
pub const MAX_PIPS: usize = 6;
pub const LABEL_H: f32 = 24.0;
pub const LABEL_W: f32 = 240.0;
/// The tray floats this far below the pill.
pub const PILL_GAP: f32 = 12.0;

// Bottom pill: the desk tray.
pub const TRAY_RADIUS: f32 = 26.0;
pub const TRAY_PAD_X: f32 = 14.0;
pub const TRAY_PAD_TOP: f32 = 12.0;
pub const TRAY_PAD_BOTTOM: f32 = 14.0;
pub const TRAY_MAX_W: f32 = 980.0;
/// Resting tray strength while Tab flicks through apps, and its lift once it wakes.
pub const TRAY_REST_OPACITY: f32 = 0.88;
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

/// The Playground's stand-in for Liquid Glass: how far it blurs what's behind, in points.
pub const GLASS_BLUR: f32 = 22.0;

/// Every colour the switcher paints, for Dark or Light appearance (`Cx::system_dark`). Inks
/// hold three tiers; everything else is a translucent white or black over the glass, so the
/// desktop behind keeps showing through.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Palette {
    pub dark: bool,
}

impl Palette {
    #[must_use]
    pub const fn new(dark: bool) -> Self {
        Self { dark }
    }

    /// Picks the Dark or Light value.
    #[must_use]
    pub fn pick<T>(self, dark: T, light: T) -> T {
        if self.dark { dark } else { light }
    }

    /// The appearance's ink at `alpha`: white in Dark, a cool near-black in Light.
    #[must_use]
    pub fn ink(self, alpha: f32) -> Color {
        self.pick(Color::WHITE, oklch(0.20, 0.010, HUE))
            .alpha(alpha)
    }

    /// Primary ink: the selected app's name, a bright workspace number.
    #[must_use]
    pub fn text(self) -> Color {
        self.pick(oklch(0.95, 0.004, HUE), oklch(0.22, 0.010, HUE))
    }

    /// Secondary ink: resting workspace numbers, display labels.
    #[must_use]
    pub fn quiet(self) -> Color {
        self.pick(oklch(0.80, 0.007, HUE), oklch(0.40, 0.010, HUE))
    }

    /// Tertiary ink: inactive metadata and drop hints.
    #[must_use]
    pub fn faint(self) -> Color {
        self.pick(oklch(0.64, 0.009, HUE), oklch(0.52, 0.010, HUE))
    }

    /// A solid chip (the selected workspace badge, a hot drop target) and the ink printed on it.
    #[must_use]
    pub fn solid(self) -> Color {
        self.pick(oklch(0.96, 0.003, HUE), oklch(0.27, 0.012, HUE))
    }

    #[must_use]
    pub fn on_solid(self) -> Color {
        self.pick(oklch(0.20, 0.010, HUE), oklch(0.98, 0.002, HUE))
    }

    /// The springing focus ring's stroke.
    #[must_use]
    pub fn ring(self) -> Color {
        self.pick(oklch(0.97, 0.003, HUE), oklch(0.30, 0.012, HUE).alpha(0.92))
    }

    /// The whisper of frost over the glass, top and bottom: just enough tone that the pill
    /// reads as one surface over any desktop, never a slab.
    fn frost(self) -> (Color, Color) {
        self.pick(
            (
                oklch(0.24, 0.010, HUE).alpha(0.26),
                oklch(0.20, 0.010, HUE).alpha(0.36),
            ),
            (Color::WHITE.alpha(0.40), Color::WHITE.alpha(0.52)),
        )
    }

    /// What Liquid Glass itself lays over the blur, for renders without the native view.
    fn glass_stand_in(self) -> Color {
        self.pick(
            oklch(0.26, 0.012, HUE).alpha(0.40),
            oklch(0.97, 0.004, HUE).alpha(0.40),
        )
    }

    /// The glass's specular rim (top, bottom), outer edge and top catchlight.
    fn rim(self) -> (Color, Color) {
        self.pick(
            (Color::WHITE.alpha(0.34), Color::WHITE.alpha(0.07)),
            (Color::WHITE.alpha(0.95), Color::WHITE.alpha(0.40)),
        )
    }

    fn edge(self) -> Color {
        self.pick(Color::BLACK.alpha(0.38), Color::BLACK.alpha(0.10))
    }

    fn catchlight(self) -> Color {
        self.pick(Color::WHITE.alpha(0.10), Color::WHITE.alpha(0.70))
    }

    /// An etched recess in the glass: a desk's screen, the Float Shelf.
    #[must_use]
    pub fn well(self) -> Color {
        self.pick(Color::BLACK.alpha(0.20), Color::BLACK.alpha(0.07))
    }

    #[must_use]
    pub fn well_rim(self, lit: bool) -> Color {
        match (self.dark, lit) {
            (true, true) => Color::WHITE.alpha(0.16),
            (true, false) => Color::WHITE.alpha(0.07),
            (false, true) => Color::BLACK.alpha(0.13),
            (false, false) => Color::BLACK.alpha(0.07),
        }
    }

    /// A frosted miniature window sheet, top and bottom of its gradient, and its rim.
    #[must_use]
    pub fn sheet(self) -> (Color, Color) {
        self.pick(
            (Color::WHITE.alpha(0.155), Color::WHITE.alpha(0.07)),
            (Color::WHITE.alpha(0.80), Color::WHITE.alpha(0.58)),
        )
    }

    #[must_use]
    pub fn sheet_rim(self) -> Color {
        self.pick(Color::WHITE.alpha(0.13), Color::BLACK.alpha(0.08))
    }

    /// The top-edge highlight on a sheet.
    #[must_use]
    pub fn sheet_light(self) -> Color {
        self.pick(Color::WHITE.alpha(0.14), Color::WHITE.alpha(0.90))
    }

    /// The lift under a sheet or chip.
    #[must_use]
    pub fn sheet_drop(self) -> Shadow {
        Shadow::core_animation(0.0, 0.5, 1.5, Color::BLACK.alpha(self.pick(0.30, 0.12)))
    }

    /// The selected app's tint as a coloured glass wash, top and bottom, and its bright rim.
    #[must_use]
    pub fn lit(self, tint: Color) -> (Color, Color, Color) {
        if self.dark {
            (
                tint.alpha(0.54),
                tint.alpha(0.26),
                tint.mix(Color::WHITE, 0.6).alpha(0.9),
            )
        } else {
            (
                tint.alpha(0.50),
                tint.alpha(0.28),
                tint.mix(Color::BLACK, 0.30).alpha(0.80),
            )
        }
    }

    /// The soft glow on the selected app's other windows: wash top and bottom, and rim.
    #[must_use]
    pub fn sibling(self, tint: Color) -> (Color, Color, Color) {
        if self.dark {
            (tint.alpha(0.18), tint.alpha(0.08), tint.alpha(0.70))
        } else {
            (
                tint.alpha(0.30),
                tint.alpha(0.16),
                tint.mix(Color::BLACK, 0.25).alpha(0.60),
            )
        }
    }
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

/// Liquid Glass: `SystemMaterial::Glass` (`NSGlassEffectView`) in the live panel, or a
/// backdrop blur over the Playground's desktop where native views never draw; a whisper of
/// frost with a specular rim, an outer hairline that holds the edge over bright pages and a top
/// catchlight; and Core Animation's contact and ambient shadow pair. Children added after this
/// draw over the frost.
pub fn glass(surface: El, radius: f32, hair: f32, pal: Palette, live: bool) -> El {
    let (top, bottom) = pal.frost();
    let (rim_top, rim_bottom) = pal.rim();
    let surface = surface
        .radius(radius)
        .continuous_corners()
        .box_shadow(Shadow::core_animation(
            0.0,
            0.5,
            1.5,
            black(pal.pick(0.30, 0.12)),
        ))
        .box_shadow(Shadow::core_animation(
            0.0,
            12.0,
            26.0,
            black(pal.pick(0.40, 0.18)),
        ));
    let surface = if live {
        surface.system_material(SystemMaterial::Glass)
    } else {
        surface.backdrop_blur(GLASS_BLUR).fill(pal.glass_stand_in())
    };
    surface.child(
        el().key("glass-frost")
            .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
            .radius(radius)
            .continuous_corners()
            .fill(bottom)
            .gradient(top, bottom)
            .border_gradient(hair, rim_top, rim_bottom)
            .outline(hair, 0.0, pal.edge())
            .box_shadow(Shadow {
                y: 1.0,
                color: pal.catchlight(),
                inset: true,
                ..Shadow::default()
            })
            // Light bending back in at the bottom edge, as Liquid Glass's lens does.
            .box_shadow(Shadow {
                y: -1.0,
                color: white(pal.pick(0.05, 0.45)),
                inset: true,
                ..Shadow::default()
            })
            .a11y_hidden(),
    )
}

/// An etched recess (a desk's screen, the Float Shelf): a translucent well shaded from above
/// with a crisp hairline, so the glass reads as carved, never a dark slab.
pub fn recessed(surface: El, radius: f32, hair: f32, pal: Palette, lit: bool) -> El {
    surface
        .radius(radius)
        .continuous_corners()
        .fill(pal.well())
        .border(hair, pal.well_rim(lit))
        .box_shadow(Shadow {
            y: 1.0,
            blur: 2.5,
            color: black(pal.pick(0.30, 0.08)),
            inset: true,
            ..Shadow::default()
        })
}
