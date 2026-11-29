//! The Desk Switcher's visual tokens, after macOS's own `⌘Tab`: two pills of clear Liquid Glass
//! (`NSGlassEffectView` through Rune's `SystemMaterial::Glass` live, a backdrop blur standing in
//! for it in Playground renders) with a specular rim and Core Animation shadows, in Dark and Light.
//! One neutral frosted selection square, no colour anywhere but the app icons, miniature desks of
//! plain frosted window rectangles, concentric radii with compile-time proofs, and critically
//! damped zero-bounce springs. Never shows window titles.

use rune::{Color, El, Shadow, Spring, SystemMaterial, TextStyle, el, oklch};

/// Every neutral sits on this cool slate hue, matching `window_overlay::look`.
const HUE: f32 = 255.0;

// Top pill: the ⌘Tab app row, at Tahoe's own `Dock.app` constants (`BezelIconListLayer`,
// `BezelIconListSelectionLayer`, `BezelIconListLabelLayer`). Every size below is at a full
// 128 pt icon; once the row would pass [`ROW_MAX_W`] the icon narrows and the radii scale with
// it, while the gap and the padding stay put.
/// One app's icon image, before many apps narrow it.
pub const ICON: f32 = 128.0;
/// The air between two icons.
pub const ICON_GAP: f32 = 6.0;
/// The same inset on all four sides: `24 + 128 + 24 = 176` pt tall, no extra bottom porch.
pub const PILL_PAD: f32 = 24.0;
/// The widest the icons and their gaps may run before the icons narrow.
pub const ROW_MAX_W: f32 = 1280.0;
/// The selection square is the icon's rect inset by `ceil(icon / SELECT_INSET_DIV)` all round:
/// 4 pt at 128, so a 120 pt square 28 pt from every pill edge.
pub const SELECT_INSET_DIV: f32 = 32.0;
/// Continuous-corner radii at a 128 pt icon, scaled by `icon / 128`. Apple tunes them
/// optically rather than strictly concentric: 33.28 + 28 overshoots 58 a little, which reads
/// as concentric against a superellipse.
pub const SELECT_RADIUS: f32 = 33.28;
pub const PILL_RADIUS: f32 = 58.0;
/// The name is set 13 pt semibold on a 16 pt line whose bottom sits this far above the pill's
/// bottom edge: inside the bottom padding, directly under the icon's rect.
pub const LABEL_BOTTOM: f32 = 8.0;
pub const LABEL_LINE: f32 = 16.0;
const _: () = assert!(LABEL_BOTTOM + LABEL_LINE <= PILL_PAD);
pub const LABEL_MAX_W: f32 = 280.0;
/// Pill and tray widths closer than this snap to the wider one.
pub const MATCH_W: f32 = 48.0;
/// Window dots, tucked inside the bottom of the selection square, this far above its edge.
pub const PIP: f32 = 3.5;
pub const PIP_GAP: f32 = 3.5;
pub const PIP_ABOVE_SQUARE: f32 = 3.0;
pub const MAX_PIPS: usize = 6;
/// Where an icon's artwork ends inside its image, from the top: the rest is grid margin.
pub const ICON_ART_BOTTOM: f32 = 0.91;
/// At full size the dots clear the icon's artwork.
const _: () =
    assert!(ICON * ICON_ART_BOTTOM <= ICON - ICON / SELECT_INSET_DIV - PIP_ABOVE_SQUARE - PIP);
/// The tray floats this far below the pill.
pub const PILL_GAP: f32 = 16.0;

// Bottom pill: the desk dock. Every corner is concentric: tray = screen + pad, screen = tile +
// inset, and the Floating well's tiles match too.
pub const TRAY_PAD: f32 = 14.0;
pub const TRAY_RADIUS: f32 = 30.0;
const _: () = assert!(SCREEN_RADIUS + TRAY_PAD == TRAY_RADIUS);
pub const TRAY_MAX_W: f32 = 1100.0;
/// Resting dock strength while Tab flicks through apps, and its lift once it wakes.
pub const TRAY_REST_OPACITY: f32 = 0.92;
pub const TRAY_LIFT: f32 = 3.0;

/// Every desk screen shares one height; its width follows its display's shape.
pub const SCREEN_H: f32 = 90.0;
pub const LANDSCAPE_W: f32 = 148.0;
pub const SCREEN_RADIUS: f32 = 16.0;
pub const SCREEN_INSET: f32 = 4.0;
pub const TILE_RADIUS: f32 = 12.0;
const _: () = assert!(TILE_RADIUS + SCREEN_INSET == SCREEN_RADIUS);
pub const TILE_GAP: f32 = 1.5;
pub const STACK_CHIP_H: f32 = 20.0;
pub const STACK_CHIP_W: f32 = 26.0;
pub const STACK_CHIP_GAP: f32 = 4.0;
pub const STACK_CHIP_RADIUS: f32 = 6.0;

pub const RING_OUTSET: f32 = 2.0;
pub const RING_STROKE: f32 = 2.0;

/// The workspace numeral over each desk.
pub const HEADER_H: f32 = 14.0;
pub const HEADER_GAP: f32 = 6.0;

pub const CARD_GAP: f32 = 12.0;
pub const ROW_GAP: f32 = 12.0;
pub const DISPLAY_GAP: f32 = 28.0;
/// Displays group apart from each other more than desks do.
const _: () = assert!(DISPLAY_GAP > CARD_GAP);
pub const MAX_CARDS_PER_ROW: usize = 5;

/// The Floating section past the dock's hairline: this much air either side of it, then one
/// well of float tiles in two rows, as tall as a desk.
pub const FLOAT_SEP_GAP: f32 = 14.0;
pub const FLOAT_PAD: f32 = 6.0;
pub const FLOAT_GAP: f32 = 4.0;
pub const FLOAT_TILE: f32 = (SCREEN_H - 2.0 * FLOAT_PAD - FLOAT_GAP) / 2.0;
pub const FLOAT_RADIUS: f32 = 10.0;
const _: () = assert!(FLOAT_RADIUS + FLOAT_PAD == SCREEN_RADIUS);
pub const FLOAT_ICON: f32 = 24.0;
/// Columns before float tiles start to overlap.
pub const FLOAT_MAX_COLS: usize = 5;
pub const FLOAT_TAG: f32 = 13.0;
/// The drop pocket that opens past the hairline while dragging, when nothing floats yet.
pub const POCKET_W: f32 = 52.0;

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
pub const SELECT: Spring = Spring::new(0.14, 0.0);
pub const RING: Spring = Spring::new(0.14, 0.0);
pub const RING_LEAD: Spring = Spring::new(0.115, 0.0);
pub const RING_TRAIL: Spring = Spring::new(0.155, 0.0);
pub const REFLOW: Spring = Spring::new(0.24, 0.0);
pub const WAKE: Spring = Spring::new(0.17, 0.0);
pub const HOVER: Spring = Spring::new(0.07, 0.0);
pub const REST_SCALE: f32 = 0.965;
pub const ENTER_DROP: f32 = 6.0;

/// The Playground's stand-in for Liquid Glass: how far it blurs what's behind, in points.
pub const GLASS_BLUR: f32 = 28.0;

/// Every colour the switcher paints, for Dark or Light appearance (`Cx::system_dark`): three
/// inks, and translucent whites and blacks over the glass so the desktop keeps showing through.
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

    /// Primary ink: the selected app's name, the selected desk's numeral.
    #[must_use]
    pub fn text(self) -> Color {
        self.pick(oklch(0.97, 0.003, HUE), oklch(0.20, 0.010, HUE))
    }

    /// Secondary ink: every other desk's numeral.
    #[must_use]
    pub fn quiet(self) -> Color {
        self.pick(oklch(0.84, 0.006, HUE), oklch(0.36, 0.010, HUE))
    }

    /// Tertiary ink: the Floating glyph, drop hints.
    #[must_use]
    pub fn faint(self) -> Color {
        self.pick(oklch(0.70, 0.008, HUE), oklch(0.50, 0.010, HUE))
    }

    /// macOS's accent blue, for the Light focus ring and a sibling window's outline.
    fn accent(self) -> Color {
        oklch(0.60, 0.20, 258.0)
    }

    /// The springing focus ring's stroke: white in Dark, the accent in Light.
    #[must_use]
    pub fn ring(self) -> Color {
        self.pick(Color::WHITE.alpha(0.96), self.accent())
    }

    /// The hairline that keeps the ring crisp over a pale tile.
    #[must_use]
    pub fn ring_halo(self) -> Color {
        self.pick(Color::BLACK.alpha(0.28), Color::WHITE.alpha(0.70))
    }

    /// The selection square behind the selected app: Tahoe's flat fill, no rim or light
    /// (white at 30/255 in Dark, black at 36/255 in Light).
    #[must_use]
    pub fn select(self) -> Color {
        self.pick(
            Color::WHITE.alpha(30.0 / 255.0),
            Color::BLACK.alpha(36.0 / 255.0),
        )
    }

    /// What Liquid Glass lays over its blur, for renders without the native view.
    fn glass_stand_in(self) -> Color {
        self.pick(
            // sRGB (28, 30, 38).
            oklch(0.235, 0.013, 272.0).alpha(0.42),
            Color::WHITE.alpha(0.56),
        )
    }

    /// The glass's specular rim (top, bottom), outer edge and top catchlight.
    fn rim(self) -> (Color, Color) {
        self.pick(
            (Color::WHITE.alpha(0.36), Color::WHITE.alpha(0.08)),
            (Color::WHITE.alpha(0.95), Color::WHITE.alpha(0.45)),
        )
    }

    fn edge(self) -> Color {
        self.pick(Color::BLACK.alpha(0.30), Color::BLACK.alpha(0.08))
    }

    fn catchlight(self) -> Color {
        self.pick(Color::WHITE.alpha(0.16), Color::WHITE.alpha(0.85))
    }

    /// A desk's screen: a faint plate with a crisp hairline, brighter when it holds the
    /// selection.
    #[must_use]
    pub fn well(self) -> Color {
        self.pick(Color::WHITE.alpha(0.045), Color::BLACK.alpha(0.04))
    }

    #[must_use]
    pub fn well_rim(self, lit: bool) -> Color {
        match (self.dark, lit) {
            (true, true) => Color::WHITE.alpha(0.24),
            (true, false) => Color::WHITE.alpha(0.10),
            (false, true) => Color::BLACK.alpha(0.16),
            (false, false) => Color::BLACK.alpha(0.07),
        }
    }

    /// A miniature window: its frosted fill, brighter when selected, and its rim.
    #[must_use]
    pub fn sheet(self, selected: bool) -> Color {
        match (self.dark, selected) {
            (true, false) => Color::WHITE.alpha(0.14),
            (true, true) => Color::WHITE.alpha(0.24),
            (false, false) => Color::WHITE.alpha(0.65),
            (false, true) => Color::WHITE.alpha(0.92),
        }
    }

    #[must_use]
    pub fn sheet_rim(self) -> Color {
        self.pick(Color::WHITE.alpha(0.10), Color::BLACK.alpha(0.06))
    }

    /// The top-edge light on a sheet.
    #[must_use]
    pub fn sheet_light(self) -> Color {
        self.pick(Color::WHITE.alpha(0.10), Color::WHITE.alpha(0.90))
    }

    /// The soft outline on the selected app's other windows.
    #[must_use]
    pub fn sibling(self) -> Color {
        self.pick(Color::WHITE.alpha(0.46), self.accent().alpha(0.50))
    }

    /// A float tile's workspace tag, and the numeral printed on it.
    #[must_use]
    pub fn tag(self) -> (Color, Color) {
        self.pick(
            (
                oklch(0.34, 0.008, HUE).alpha(0.94),
                Color::WHITE.alpha(0.92),
            ),
            (Color::WHITE.alpha(0.96), oklch(0.30, 0.010, HUE)),
        )
    }

    /// The dock's vertical hairline before the Floating section.
    #[must_use]
    pub fn divider(self) -> Color {
        self.pick(Color::WHITE.alpha(0.18), Color::BLACK.alpha(0.12))
    }

    /// A lit drop target's fill and stroke.
    #[must_use]
    pub fn hot(self) -> (Color, Color) {
        (self.ink(0.08), self.ink(0.62))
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

#[must_use]
pub fn app_label_style() -> TextStyle {
    TextStyle::new(13.0, 600.0).lh(LABEL_LINE)
}

#[must_use]
pub fn ws_numeral_style(selected: bool) -> TextStyle {
    TextStyle {
        features: "'tnum' 1",
        ..TextStyle::new(11.0, if selected { 680.0 } else { 560.0 }).lh(HEADER_H)
    }
}

#[must_use]
pub fn tag_style() -> TextStyle {
    TextStyle {
        features: "'tnum' 1",
        ..TextStyle::new(8.5, 700.0).lh(10.0)
    }
}

#[must_use]
pub fn whisper_style() -> TextStyle {
    TextStyle::new(10.0, 600.0).lh(12.0)
}

#[must_use]
pub fn ghost_title_style() -> TextStyle {
    TextStyle::new(13.0, 600.0).lh(16.0)
}

#[must_use]
pub fn ghost_meta_style() -> TextStyle {
    TextStyle::new(11.5, 500.0).lh(14.0)
}

/// Liquid Glass: `SystemMaterial::Glass` (`NSGlassEffectView`) under a whisper of tint in the
/// live panel, or a backdrop blur with a frosted fill over the Playground's desktop where native
/// views never draw; a specular rim, an outer hairline that holds the edge over bright pages and
/// a top catchlight; and Core Animation's contact and ambient shadow pair. Children added after
/// this draw over the glass.
pub fn glass(surface: El, radius: f32, hair: f32, pal: Palette, live: bool) -> El {
    let (rim_top, rim_bottom) = pal.rim();
    let surface = surface
        .radius(radius)
        .continuous_corners()
        .box_shadow(Shadow::core_animation(
            0.0,
            0.5,
            1.5,
            black(pal.pick(0.26, 0.10)),
        ))
        .box_shadow(Shadow::core_animation(
            0.0,
            14.0,
            32.0,
            black(pal.pick(0.32, 0.14)),
        ));
    if live {
        // Let macOS's native NSGlassEffectView draw its own refractive rim, specular edge, and
        // vibrancy without a synthetic border or tint fighting it.
        return surface.system_material(SystemMaterial::Glass);
    }
    surface
        .backdrop_blur(GLASS_BLUR)
        .fill(pal.glass_stand_in())
        .child(
            el().key("glass-rim")
                .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
                .radius(radius)
                .continuous_corners()
                .border_gradient(hair, rim_top, rim_bottom)
                .outline(hair, 0.0, pal.edge())
                .box_shadow(Shadow {
                    y: 1.0,
                    color: pal.catchlight(),
                    inset: true,
                    ..Shadow::default()
                })
                .a11y_hidden(),
        )
}
