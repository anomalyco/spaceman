/* Shared CoreGraphics color, rounded-rect, shadow, edge-fade, text, and app-icon
 * drawing helpers for `hud.m` and `window_overlay.m`.
 *
 * Shadow scale is always passed explicitly (no mutable file-scope globals), and
 * app icons are fetched straight from `icons.m` as the single cache of truth.
 */
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <AppKit/AppKit.h>
#endif

typedef struct SmDrawColor {
    CGFloat r;
    CGFloat g;
    CGFloat b;
    CGFloat a;
} SmDrawColor;

typedef struct SmDrawIconFallback {
    CGFloat fill_alpha;
    CGFloat font_ratio;
    CGFloat font_min;
    SmDrawColor ink;
} SmDrawIconFallback;

static inline SmDrawColor sm_draw_rgb(uint32_t hex, CGFloat alpha) {
    SmDrawColor c = {
        (CGFloat)((hex >> 16) & 0xffu) / 255.0,
        (CGFloat)((hex >> 8) & 0xffu) / 255.0,
        (CGFloat)(hex & 0xffu) / 255.0,
        alpha,
    };
    return c;
}

static inline SmDrawColor sm_draw_white(CGFloat alpha) {
    SmDrawColor c = { 1.0, 1.0, 1.0, alpha };
    return c;
}

static inline SmDrawColor sm_draw_black(CGFloat alpha) {
    SmDrawColor c = { 0.0, 0.0, 0.0, alpha };
    return c;
}

static inline SmDrawColor sm_draw_mix(SmDrawColor a, SmDrawColor b, CGFloat t) {
    SmDrawColor c = {
        a.r + (b.r - a.r) * t,
        a.g + (b.g - a.g) * t,
        a.b + (b.b - a.b) * t,
        a.a + (b.a - a.a) * t,
    };
    return c;
}

/* Clamps `v` into `[0, 1]`, mapping `NaN` to `0.0`. */
static inline CGFloat sm_draw_clamp01(CGFloat v) {
    return !(v > 0.0) ? 0.0 : (v > 1.0 ? 1.0 : v);
}

CGColorSpaceRef sm_draw_srgb(void);
void sm_draw_set_fill(CGContextRef ctx, SmDrawColor c);
void sm_draw_set_stroke(CGContextRef ctx, SmDrawColor c);

/* Returns a retained rounded-rect path (radius clamped to half the short side), or NULL. */
CGPathRef sm_draw_create_round_path(CGRect r, CGFloat radius);
void sm_draw_fill_round(CGContextRef ctx, CGRect r, CGFloat radius, SmDrawColor c);
/* Strokes a `width` border just inside `r`, like a CSS border. */
void sm_draw_stroke_round_inside(CGContextRef ctx, CGRect r, CGFloat radius, CGFloat width, SmDrawColor c);

/* Casts one CSS-like box shadow (`dy` points down, `blur` radius) from `path` using an
 * explicit points-to-device `shadow_scale` (1.0 in a window; bitmap scale * fit offscreen).
 * The opaque casting fill sits where the opaque surface drawn next will cover it. */
void sm_draw_cast_shadow(
    CGContextRef ctx, CGPathRef path, CGFloat dy, CGFloat blur, SmDrawColor color, CGFloat shadow_scale
);

/* Returns the integer raster scale `1..4` when `hairline` and `shadow_scale` come from an
 * integer-scale windowed or offscreen context (see `sm_draw_metrics_for_view`), or `0` for
 * fractional/sub-1x preview scales so callers fall back to direct shadow drawing. */
uint32_t sm_draw_integer_scale(CGFloat hairline, CGFloat shadow_scale);

/* Returns a retained, zeroed (when `data == NULL`), 8-bit premultiplied-first host-order sRGB
 * bitmap context in flipped point coordinates scaled by `scale`, or NULL on invalid size/OOM. */
CGContextRef sm_draw_create_shadow_bitmap(void *data, size_t width_px, size_t height_px, uint32_t scale);

/* Draws `image` upright into `dst` inside a flipped CoreGraphics context. */
void sm_draw_image_flipped(CGContextRef ctx, CGImageRef image, CGRect dst);

/* Erases a horizontal soft edge with `kCGBlendModeDestinationOut`: fully erased at the
 * outer edge (`leading == true` for left, `false` for right), untouched at the inner one. */
void sm_draw_erase_edge(CGContextRef ctx, CGRect strip, bool leading);

#ifdef __OBJC__
/* A shadow raster with fixed margins and an optional stretchable center. The center
 * is specified in flipped points on input and normalized for an unflipped CALayer on output. */
@interface SmDrawShadow : NSObject
@property(nonatomic, readonly) CGImageRef image;
@property(nonatomic, readonly) uint32_t scale;
@property(nonatomic, readonly) CGRect contentsCenter;
- (instancetype)initWithBitmap:(CGContextRef)bitmap scale:(uint32_t)scale center:(CGRect)center;
- (void)drawInContext:(CGContextRef)ctx rect:(CGRect)rect;
@end

NSColor *sm_draw_nscolor(SmDrawColor c);
CGFloat sm_draw_text_width(NSString *s, NSFont *font);

/* Only measure the run when a fractional device transform requires a scratch bitmap.
 * Both blocks use the original flipped point coordinates. */
void sm_draw_text_run(CGContextRef ctx, CGRect (^bounds)(void), void (^draw)(CGContextRef));

static inline CGFloat sm_draw_font_size(CGFloat size) {
    return round(size * 2.0) * 0.5;
}

/* Draws `s` vertically centered in a line box `[box_top, box_top + box_h]` (flipped context). */
void sm_draw_text(NSString *s, NSFont *font, SmDrawColor color, CGFloat x, CGFloat box_top, CGFloat box_h);

/* Draws `s` vertically centered in `[box_top, box_top + box_h]`, truncated with a tail ellipsis at `max_w`. */
void sm_draw_text_truncated(
    NSString *s, NSFont *font, SmDrawColor color, CGFloat x, CGFloat box_top, CGFloat box_h, CGFloat max_w
);

/* Draws an app's 64 px cached icon in `r`, or the initial of `fallback_name` in a rounded square. */
void sm_draw_app_icon(
    CGContextRef ctx, NSString *bundle, NSString *fallback_name, CGRect r, CGFloat alpha,
    SmDrawIconFallback fallback
);

/* Computes hairline width and CG shadow scale for `view` (using `sm_overlay_hairline` when windowed). */
void sm_draw_metrics_for_view(
    NSView *view, CGContextRef ctx, CGFloat fit, CGFloat *out_hairline, CGFloat *out_shadow_scale
);
#endif
