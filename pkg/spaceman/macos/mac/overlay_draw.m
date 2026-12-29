/* Shared CoreGraphics drawing helpers for `hud.m` and `window_overlay.m`. */
#import "overlay_draw.h"
#import "internal.h"
#import "overlay_panel.h"

#include <dispatch/dispatch.h>
#include <math.h>

CGColorSpaceRef sm_draw_srgb(void) {
    static CGColorSpaceRef space = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    });
    return space;
}

void sm_draw_set_fill(CGContextRef ctx, SmDrawColor c) {
    CGFloat comps[4] = { c.r, c.g, c.b, c.a };
    CGContextSetFillColorSpace(ctx, sm_draw_srgb());
    CGContextSetFillColor(ctx, comps);
}

void sm_draw_set_stroke(CGContextRef ctx, SmDrawColor c) {
    CGFloat comps[4] = { c.r, c.g, c.b, c.a };
    CGContextSetStrokeColorSpace(ctx, sm_draw_srgb());
    CGContextSetStrokeColor(ctx, comps);
}

NSColor *sm_draw_nscolor(SmDrawColor c) {
    return [NSColor colorWithSRGBRed:c.r green:c.g blue:c.b alpha:c.a];
}

CGPathRef sm_draw_create_round_path(CGRect r, CGFloat radius) {
    if (!(r.size.width > 0.0) || !(r.size.height > 0.0)) {
        return NULL;
    }
    CGFloat rr = fmin(radius, fmin(r.size.width, r.size.height) / 2.0);
    if (!(rr > 0.0)) {
        rr = 0.0;
    }
    return CGPathCreateWithRoundedRect(r, rr, rr, NULL);
}

void sm_draw_fill_round(CGContextRef ctx, CGRect r, CGFloat radius, SmDrawColor c) {
    if (!(c.a > 0.0005)) {
        return;
    }
    CGPathRef path = sm_draw_create_round_path(r, radius);
    if (path == NULL) {
        return;
    }
    sm_draw_set_fill(ctx, c);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

void sm_draw_stroke_round_inside(CGContextRef ctx, CGRect r, CGFloat radius, CGFloat width, SmDrawColor c) {
    if (!(c.a > 0.0005) || !(width > 0.0)) {
        return;
    }
    CGRect inset = CGRectInset(r, width / 2.0, width / 2.0);
    CGPathRef path = sm_draw_create_round_path(inset, radius - width / 2.0);
    if (path == NULL) {
        return;
    }
    sm_draw_set_stroke(ctx, c);
    CGContextSetLineWidth(ctx, width);
    CGContextAddPath(ctx, path);
    CGContextStrokePath(ctx);
    CGPathRelease(path);
}

void sm_draw_cast_shadow(
    CGContextRef ctx, CGPathRef path, CGFloat dy, CGFloat blur, SmDrawColor color, CGFloat shadow_scale
) {
    if (ctx == NULL || path == NULL) {
        return;
    }
    CGFloat s = (isfinite(shadow_scale) && shadow_scale > 0.0) ? shadow_scale : 1.0;
    CGContextSaveGState(ctx);
    CGFloat comps[4] = { color.r, color.g, color.b, color.a };
    CGColorRef shadow = CGColorCreate(sm_draw_srgb(), comps);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0, -dy * s), blur * s, shadow);
    if (shadow != NULL) {
        CGColorRelease(shadow);
    }
    sm_draw_set_fill(ctx, sm_draw_black(1.0));
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);
}

uint32_t sm_draw_integer_scale(CGFloat hairline, CGFloat shadow_scale) {
    if (!isfinite(hairline) || !(hairline > 0.0) || !isfinite(shadow_scale) || !(shadow_scale > 0.0)) {
        return 0u;
    }
    CGFloat inv = 1.0 / hairline;
    CGFloat rounded = round(inv);
    if (rounded < 1.0 || rounded > 4.0 || fabs(inv - rounded) > 0.001) {
        return 0u;
    }
    /* Windowed views report `shadow_scale == 1.0`; offscreen previews report `device` (which can
     * be `< 1.0` while `hairline` is clamped to `1.0`). */
    if (fabs(shadow_scale - 1.0) > 0.001 && fabs(shadow_scale - rounded) > 0.001) {
        return 0u;
    }
    return (uint32_t)rounded;
}

CGContextRef sm_draw_create_shadow_bitmap(void *data, size_t width_px, size_t height_px, uint32_t scale) {
    if (width_px == 0u || height_px == 0u || scale == 0u || width_px > SIZE_MAX / 4u) {
        return NULL;
    }
    CGColorSpaceRef space = sm_draw_srgb();
    if (space == NULL) {
        return NULL;
    }
    uint32_t info = (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Host;
    CGContextRef ctx = CGBitmapContextCreate(data, width_px, height_px, 8u, width_px * 4u, space, info);
    if (ctx == NULL) {
        return NULL;
    }
    if (data == NULL) {
        CGContextClearRect(ctx, CGRectMake(0.0, 0.0, (CGFloat)width_px, (CGFloat)height_px));
    }
    CGContextTranslateCTM(ctx, 0.0, (CGFloat)height_px);
    CGContextScaleCTM(ctx, (CGFloat)scale, -(CGFloat)scale);
    return ctx;
}

void sm_draw_image_flipped(CGContextRef ctx, CGImageRef image, CGRect dst) {
    if (ctx == NULL || image == NULL || !(dst.size.width > 0.0) || !(dst.size.height > 0.0)) {
        return;
    }
    CGContextSaveGState(ctx);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextTranslateCTM(ctx, dst.origin.x, dst.origin.y + dst.size.height);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, dst.size.width, dst.size.height), image);
    CGContextRestoreGState(ctx);
}

static CGGradientRef sm_draw_fade_gradient(void) {
    static CGGradientRef gradient = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGFloat comps[8] = { 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0 };
        CGFloat locs[2] = { 0.0, 1.0 };
        gradient = CGGradientCreateWithColorComponents(sm_draw_srgb(), comps, locs, 2);
    });
    return gradient;
}

void sm_draw_erase_edge(CGContextRef ctx, CGRect strip, bool leading) {
    if (!(strip.size.width > 0.01) || !(strip.size.height > 0.0)) {
        return;
    }
    CGGradientRef gradient = sm_draw_fade_gradient();
    if (gradient == NULL) {
        return;
    }
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, strip);
    CGContextSetBlendMode(ctx, kCGBlendModeDestinationOut);
    CGPoint clear = CGPointMake(leading ? CGRectGetMaxX(strip) : CGRectGetMinX(strip), strip.origin.y);
    CGPoint solid = CGPointMake(leading ? CGRectGetMinX(strip) : CGRectGetMaxX(strip), strip.origin.y);
    CGContextDrawLinearGradient(ctx, gradient, clear, solid, kCGGradientDrawsAfterEndLocation);
    CGContextRestoreGState(ctx);
}

CGFloat sm_draw_text_width(NSString *s, NSFont *font) {
    if (s.length == 0 || font == nil) {
        return 0.0;
    }
    return [s sizeWithAttributes:@{ NSFontAttributeName: font }].width;
}

void sm_draw_text(NSString *s, NSFont *font, SmDrawColor color, CGFloat x, CGFloat box_top, CGFloat box_h) {
    if (s.length == 0 || font == nil || !(color.a > 0.0005)) {
        return;
    }
    CGFloat natural = font.ascender - font.descender;
    CGFloat top = box_top + (box_h - natural) / 2.0;
    [s drawAtPoint:NSMakePoint(x, top)
        withAttributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: sm_draw_nscolor(color) }];
}

void sm_draw_text_truncated(
    NSString *s, NSFont *font, SmDrawColor color, CGFloat x, CGFloat box_top, CGFloat box_h, CGFloat max_w
) {
    if (s.length == 0 || font == nil || !(color.a > 0.0005) || !(max_w > 0.0)) {
        return;
    }
    if ([s rangeOfString:@"\n"].location == NSNotFound && sm_draw_text_width(s, font) <= max_w + 0.01) {
        sm_draw_text(s, font, color, x, box_top, box_h);
        return;
    }
    static NSParagraphStyle *truncStyle = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableParagraphStyle *p = [[NSMutableParagraphStyle alloc] init];
        p.lineBreakMode = NSLineBreakByTruncatingTail;
        truncStyle = [p copy];
    });
    CGFloat natural = font.ascender - font.descender;
    CGFloat lineH = ceil(natural + fmax(font.leading, 0.0)) + 2.0;
    CGFloat top = box_top + (box_h - natural) / 2.0;
    [s drawWithRect:NSMakeRect(x, top, max_w, lineH)
            options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
         attributes:@{
             NSFontAttributeName: font,
             NSForegroundColorAttributeName: sm_draw_nscolor(color),
             NSParagraphStyleAttributeName: truncStyle,
         }
            context:nil];
}

void sm_draw_app_icon(
    CGContextRef ctx, NSString *bundle, NSString *fallback_name, CGRect r, CGFloat alpha,
    SmDrawIconFallback fallback
) {
    if (!(alpha > 0.002) || !(r.size.width > 0.5)) {
        return;
    }
    NSImage *image = bundle.length > 0 ? sm_icon_for_bundle(bundle, 64.0) : nil;
    if (image != nil) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        [image drawInRect:r
                 fromRect:NSZeroRect
                operation:NSCompositingOperationSourceOver
                 fraction:alpha
           respectFlipped:YES
                    hints:@{ NSImageHintInterpolation: @(NSImageInterpolationHigh) }];
        return;
    }
    CGFloat size = r.size.width;
    sm_draw_fill_round(ctx, r, size * 0.25, sm_draw_white(fallback.fill_alpha * alpha));
    if (fallback_name.length == 0) {
        return;
    }
    NSString *initial = [fallback_name substringWithRange:[fallback_name rangeOfComposedCharacterSequenceAtIndex:0]];
    NSFont *font = [NSFont systemFontOfSize:fmax(size * fallback.font_ratio, fallback.font_min)
                                     weight:NSFontWeightSemibold];
    SmDrawColor ink = fallback.ink;
    ink.a *= alpha;
    CGFloat w = sm_draw_text_width(initial, font);
    sm_draw_text(initial, font, ink, r.origin.x + (size - w) / 2.0, r.origin.y, size);
}

void sm_draw_metrics_for_view(
    NSView *view, CGContextRef ctx, CGFloat fit, CGFloat *out_hairline, CGFloat *out_shadow_scale
) {
    CGFloat hairline = 1.0;
    CGFloat shadowScale = 1.0;
    if (view != nil && view.window != nil) {
        hairline = sm_overlay_hairline(view.window.screen);
        shadowScale = 1.0;
    } else {
        CGFloat scale = (isfinite(fit) && fit > 0.0) ? fit : 1.0;
        CGFloat bitmap = fabs(CGContextConvertSizeToDeviceSpace(ctx, CGSizeMake(1.0, 1.0)).width);
        CGFloat device = bitmap * scale;
        hairline = 1.0 / fmax(device, 1.0);
        shadowScale = fmax(device, 0.01);
    }
    if (out_hairline != NULL) {
        *out_hairline = hairline;
    }
    if (out_shadow_scale != NULL) {
        *out_shadow_scale = shadowScale;
    }
}
