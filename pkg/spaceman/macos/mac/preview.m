/* Offscreen sRGB PNG preview renderer (`spaceman_mac_render_preview_png`).
 *
 * Orders ZERO windows on screen and never calls `[NSApplication sharedApplication]`
 * or constructs an `NSWindow`, so it works cleanly in headless SSH sessions
 * without a logged-in WindowServer GUI.
 */
#include "internal.h"

#import <QuartzCore/QuartzCore.h>
#include <math.h>

static const uint32_t kSmPreviewMaxDimPt = 8192u;
static const uint32_t kSmPreviewMaxScale = 4u;
static const uint64_t kSmPreviewMaxDimPx = 16384ull;

static void sm_preview_draw_backdrop(CGContextRef cg, CGColorSpaceRef srgb, CGSize size, uint32_t scene) {
    CGRect full = CGRectMake(0.0, 0.0, size.width, size.height);
    if (scene == SM_PREVIEW_STATUS_ITEM) {
        CGContextSetRGBFillColor(cg, 0.067, 0.071, 0.086, 1.0);
        CGContextFillRect(cg, full);
        return;
    }
    if (scene == SM_PREVIEW_SETTINGS || scene == SM_PREVIEW_ONBOARDING) {
        /* Matches dark `window_bg` (0x131315) in settings/theme.m; root view overpaints. */
        CGContextSetRGBFillColor(cg, 19.0 / 255.0, 19.0 / 255.0, 21.0 / 255.0, 1.0);
        CGContextFillRect(cg, full);
        return;
    }

    /* Refined dark mock-desktop gradient so dark pills, shadows, and outlines read clearly. */
    const CGFloat stops[3] = { 0.0, 0.55, 1.0 };
    const CGFloat colors[12] = {
        0.055, 0.070, 0.105, 1.0, /* bottom-left deep slate */
        0.095, 0.125, 0.185, 1.0, /* mid midnight blue */
        0.120, 0.145, 0.215, 1.0, /* top-right cool indigo */
    };
    CGGradientRef linear = CGGradientCreateWithColorComponents(srgb, colors, stops, 3);
    if (linear != NULL) {
        CGContextDrawLinearGradient(
            cg,
            linear,
            CGPointMake(0.0, 0.0),
            CGPointMake(size.width, size.height),
            kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation
        );
        CGGradientRelease(linear);
    } else {
        CGContextSetRGBFillColor(cg, 0.085, 0.105, 0.155, 1.0);
        CGContextFillRect(cg, full);
    }

    /* Soft ambient radial glows (upper-left slate-blue, lower-right muted violet). */
    const CGFloat glowStops[2] = { 0.0, 1.0 };
    const CGFloat blueGlow[8] = {
        0.20, 0.34, 0.56, 0.24,
        0.20, 0.34, 0.56, 0.0,
    };
    CGGradientRef g1 = CGGradientCreateWithColorComponents(srgb, blueGlow, glowStops, 2);
    if (g1 != NULL) {
        CGPoint c1 = CGPointMake(size.width * 0.22, size.height * 0.78);
        CGFloat r1 = MAX(size.width, size.height) * 0.65;
        CGContextDrawRadialGradient(cg, g1, c1, 0.0, c1, r1, 0);
        CGGradientRelease(g1);
    }

    const CGFloat violetGlow[8] = {
        0.30, 0.22, 0.46, 0.18,
        0.30, 0.22, 0.46, 0.0,
    };
    CGGradientRef g2 = CGGradientCreateWithColorComponents(srgb, violetGlow, glowStops, 2);
    if (g2 != NULL) {
        CGPoint c2 = CGPointMake(size.width * 0.80, size.height * 0.20);
        CGFloat r2 = MAX(size.width, size.height) * 0.60;
        CGContextDrawRadialGradient(cg, g2, c2, 0.0, c2, r2, 0);
        CGGradientRelease(g2);
    }

    /* Subtle mock menu-bar strip on desktop-scale overlay scenes. */
    if ((scene == SM_PREVIEW_WINDOW_OVERLAY
         || scene == SM_PREVIEW_DRAG_OUTLINE
         || scene == SM_PREVIEW_GHOST_SLOTS
         || scene == SM_PREVIEW_FOCUS_BORDER
         || scene == SM_PREVIEW_SWITCHER)
        && size.height >= 300.0) {
        CGFloat barH = 24.0;
        CGContextSetRGBFillColor(cg, 0.0, 0.0, 0.0, 0.28);
        CGContextFillRect(cg, CGRectMake(0.0, size.height - barH, size.width, barH));
        CGContextSetRGBFillColor(cg, 1.0, 1.0, 1.0, 0.08);
        CGContextFillRect(cg, CGRectMake(0.0, size.height - barH, size.width, 0.5));
    }
}

static void sm_preview_prepare_layer(CALayer *layer, CGFloat scale) {
    if (layer == nil) {
        return;
    }
    layer.contentsScale = scale;
    layer.rasterizationScale = scale;
    [layer layoutIfNeeded];
    if (layer.delegate != nil || [layer needsDisplay]) {
        [layer displayIfNeeded];
    }
    if (layer.mask != nil) {
        sm_preview_prepare_layer(layer.mask, scale);
    }
    for (CALayer *sub in layer.sublayers) {
        sm_preview_prepare_layer(sub, scale);
    }
}

static BOOL sm_preview_overrides_draw_rect(NSView *view) {
    IMP baseImp = [NSView instanceMethodForSelector:@selector(drawRect:)];
    IMP viewImp = [view methodForSelector:@selector(drawRect:)];
    return viewImp != NULL && viewImp != baseImp;
}

static void sm_preview_call_draw_rect(NSView *view, CGContextRef cg) {
    NSRect bounds = view.bounds;
    BOOL flipped = view.isFlipped;
    CGContextSaveGState(cg);
    if (flipped) {
        CGContextTranslateCTM(cg, 0.0, bounds.size.height);
        CGContextScaleCTM(cg, 1.0, -1.0);
    }
    NSGraphicsContext *prev = NSGraphicsContext.currentContext;
    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithCGContext:cg flipped:flipped];
    ctx.imageInterpolation = NSImageInterpolationHigh;
    NSGraphicsContext.currentContext = ctx;
    [view drawRect:bounds];
    [ctx flushGraphics];
    NSGraphicsContext.currentContext = prev;
    CGContextRestoreGState(cg);
}

/* Renders `view` into `cg`, whose origin is `view`'s bottom-left corner in
 * unflipped point coordinates. Handles both `CALayer`-based and `drawRect:`-based
 * windowless `NSView` trees without double-drawing subviews. */
static void sm_preview_render_view(NSView *view, CGContextRef cg, CGFloat scale) {
    if (view == nil || view.hidden || view.alphaValue <= 0.001) {
        return;
    }
    NSRect bounds = view.bounds;
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) {
        return;
    }

    CGContextSaveGState(cg);
    BOOL usedAlphaLayer = NO;
    if (view.alphaValue < 0.999) {
        CGContextSetAlpha(cg, view.alphaValue);
        CGContextBeginTransparencyLayer(cg, NULL);
        usedAlphaLayer = YES;
    }

    CALayer *layer = view.layer;
    NSArray<NSView *> *subviews = view.subviews;
    BOOL overridesDraw = sm_preview_overrides_draw_rect(view);

    if (layer != nil) {
        sm_preview_prepare_layer(layer, scale);

        /* Temporarily hide subview-owned sublayers so each subview is rendered
         * exactly once in the recursive pass below (even when windowless). */
        NSMutableArray<CALayer *> *temporarilyHidden = nil;
        for (NSView *sub in subviews) {
            CALayer *subLayer = sub.layer;
            if (subLayer != nil && subLayer.superlayer == layer && !subLayer.hidden) {
                if (temporarilyHidden == nil) {
                    temporarilyHidden = [[NSMutableArray alloc] init];
                }
                subLayer.hidden = YES;
                [temporarilyHidden addObject:subLayer];
            }
        }

        BOOL needDirectDraw = overridesDraw && (layer.contents == nil);
        BOOL drawBeforeLayer = needDirectDraw
            && layer.backgroundColor == NULL
            && layer.shadowOpacity <= 0.0f
            && layer.sublayers.count > 0;

        if (drawBeforeLayer) {
            sm_preview_call_draw_rect(view, cg);
        }

        CGContextSaveGState(cg);
        if (layer.geometryFlipped) {
            CGContextTranslateCTM(cg, 0.0, bounds.size.height);
            CGContextScaleCTM(cg, 1.0, -1.0);
        }
        [layer renderInContext:cg];
        CGContextRestoreGState(cg);

        if (needDirectDraw && !drawBeforeLayer) {
            sm_preview_call_draw_rect(view, cg);
        }

        for (CALayer *subLayer in temporarilyHidden) {
            subLayer.hidden = NO;
        }

        if (layer.masksToBounds && subviews.count > 0) {
            CGFloat radius = MIN(layer.cornerRadius,
                                 MIN(bounds.size.width, bounds.size.height) * 0.5);
            if (radius > 0.0) {
                CGPathRef clip = CGPathCreateWithRoundedRect(
                    CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height),
                    radius,
                    radius,
                    NULL
                );
                if (clip != NULL) {
                    CGContextAddPath(cg, clip);
                    CGContextClip(cg);
                    CGPathRelease(clip);
                }
            } else {
                CGContextClipToRect(cg, CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height));
            }
        }
    } else {
        if (overridesDraw) {
            sm_preview_call_draw_rect(view, cg);
        }
        if (@available(macOS 14.0, *)) {
            if (view.clipsToBounds && subviews.count > 0) {
                CGContextClipToRect(cg, CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height));
            }
        }
    }

    BOOL parentFlipped = view.isFlipped;
    for (NSView *sub in subviews) {
        NSRect sf = sub.frame;
        CGFloat cy = parentFlipped
            ? (bounds.size.height - sf.origin.y - sf.size.height)
            : sf.origin.y;
        CGContextSaveGState(cg);
        CGContextTranslateCTM(cg, sf.origin.x, cy);
        sm_preview_render_view(sub, cg, scale);
        CGContextRestoreGState(cg);
    }

    if (usedAlphaLayer) {
        CGContextEndTransparencyLayer(cg);
    }
    CGContextRestoreGState(cg);
}

int32_t spaceman_mac_render_preview_png(
    uint32_t scene,
    const uint8_t *payload, uint64_t payload_len,
    uint32_t width_pt, uint32_t height_pt, uint32_t scale,
    uint8_t *out, uint64_t out_cap, uint64_t *out_len
) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    if (width_pt == 0 || height_pt == 0
        || width_pt > kSmPreviewMaxDimPt || height_pt > kSmPreviewMaxDimPt
        || scale == 0 || scale > kSmPreviewMaxScale) {
        return SM_ERR_INVALID;
    }
    uint64_t pxW = (uint64_t)width_pt * (uint64_t)scale;
    uint64_t pxH = (uint64_t)height_pt * (uint64_t)scale;
    if (pxW > kSmPreviewMaxDimPx || pxH > kSmPreviewMaxDimPx) {
        return SM_ERR_INVALID;
    }
    if (payload_len > 0 && payload == NULL) {
        return SM_ERR_INVALID;
    }

    @autoreleasepool {
        CGSize size = CGSizeMake((CGFloat)width_pt, (CGFloat)height_pt);
        NSView *sceneView = nil;
        switch (scene) {
            case SM_PREVIEW_STATUS_ITEM:
                sceneView = sm_preview_build_status_item(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_HUD:
                sceneView = sm_preview_build_hud(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_WINDOW_OVERLAY:
                sceneView = sm_preview_build_window_overlay(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_DRAG_OUTLINE:
                sceneView = sm_preview_build_drag_outline(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_GUIDE_LEGACY:
                sceneView = sm_preview_build_permission_guide(false, size);
                break;
            case SM_PREVIEW_GUIDE_PROTECTED:
                sceneView = sm_preview_build_permission_guide(true, size);
                break;
            case SM_PREVIEW_SETTINGS:
                sceneView = sm_preview_build_settings(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_ONBOARDING:
                sceneView = sm_preview_build_onboarding(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_SWITCHER:
                sceneView = sm_preview_build_switcher(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_GHOST_SLOTS:
                sceneView = sm_preview_build_ghost_slots(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_FOCUS_BORDER:
                sceneView = sm_preview_build_focus_border(payload, (size_t)payload_len, size);
                break;
            case SM_PREVIEW_FOCUS_DIM:
                sceneView = sm_preview_build_focus_dim(payload, (size_t)payload_len, size);
                break;
            default:
                return SM_ERR_INVALID;
        }
        if (sceneView == nil) {
            return SM_ERR_INVALID;
        }

        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (srgb == NULL) {
            return SM_ERR_FAILED;
        }
        CGBitmapInfo bitmapInfo = (CGBitmapInfo)kCGImageAlphaPremultipliedLast
            | (CGBitmapInfo)kCGBitmapByteOrder32Big;
        CGContextRef cg = CGBitmapContextCreate(
            NULL,
            (size_t)pxW,
            (size_t)pxH,
            8,
            0,
            srgb,
            bitmapInfo
        );
        if (cg == NULL) {
            CGColorSpaceRelease(srgb);
            return SM_ERR_FAILED;
        }

        CGContextScaleCTM(cg, (CGFloat)scale, (CGFloat)scale);
        CGContextSetAllowsAntialiasing(cg, true);
        CGContextSetShouldAntialias(cg, true);
        CGContextSetInterpolationQuality(cg, kCGInterpolationHigh);

        sm_preview_draw_backdrop(cg, srgb, size, scene);

        if (!NSEqualSizes(sceneView.frame.size, NSSizeFromCGSize(size))) {
            sceneView.frame = NSMakeRect(0.0, 0.0, size.width, size.height);
        }
        NSAppearance *dark = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        if (sceneView.appearance == nil && dark != nil) {
            sceneView.appearance = dark;
        }

        void (^renderBlock)(void) = ^{
            [sceneView layoutSubtreeIfNeeded];
            sm_preview_render_view(sceneView, cg, (CGFloat)scale);
        };
        NSAppearance *drawAppearance = sceneView.appearance != nil ? sceneView.appearance : dark;
        if (drawAppearance != nil) {
            [drawAppearance performAsCurrentDrawingAppearance:renderBlock];
        } else {
            renderBlock();
        }

        CGImageRef image = CGBitmapContextCreateImage(cg);
        CGContextRelease(cg);
        CGColorSpaceRelease(srgb);
        if (image == NULL) {
            return SM_ERR_FAILED;
        }

        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
        CGImageRelease(image);
        if (rep == nil) {
            return SM_ERR_FAILED;
        }

        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png == nil || png.length == 0) {
            return SM_ERR_FAILED;
        }
        return sm_pending_return_bytes(png.bytes, (size_t)png.length, false, out, out_cap, out_len);
    }
}
