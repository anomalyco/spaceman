/* Matte graphite palettes (dark + light), fonts, SF Symbol and CoreText drawing,
 * continuous-corner shapes, rims, hairlines and shadows, and the app mark for Settings.
 *
 * Every helper draws into the current flipped context (y = 0 at the top), so the live
 * window and the headless `preview.m` renderer share identical pixels.
 */
#include "settings/shared.h"

#import <CoreText/CoreText.h>
#include <math.h>

/* ------------------------------------------------------------------------- */
/* Palettes                                                                  */
/* ------------------------------------------------------------------------- */

SmSettingsPalette sm_settings_palette(BOOL light) {
    SmSettingsPalette p;
    memset(&p, 0, sizeof(p));
    if (!light) {
        p.window_bg = sm_draw_rgb(0x131315, 1.0);
        p.page_bg = sm_draw_rgb(0x1A1A1D, 1.0);
        p.group_bg = sm_draw_rgb(0x222226, 1.0);
        p.modal_bg = sm_draw_rgb(0x27272B, 1.0);
        p.field_bg = sm_draw_rgb(0x17171A, 1.0);
        p.sheet_rim = sm_draw_white(0.08);
        p.card_rim_top = sm_draw_white(0.10);
        p.card_rim_bottom = sm_draw_white(0.05);
        p.bezel_rim_top = sm_draw_white(0.17);
        p.bezel_rim_bottom = sm_draw_white(0.07);
        p.well_rim_top = sm_draw_black(0.28);
        p.well_rim_bottom = sm_draw_white(0.07);
        p.row_sep = sm_draw_white(0.07);
        p.card_shadow = sm_draw_black(0.20);
        p.control_shadow = sm_draw_black(0.32);
        p.wash_hover = sm_draw_white(0.045);
        p.wash_press = sm_draw_white(0.075);
        p.wash_selected = sm_draw_white(0.095);
        p.accent = sm_draw_rgb(0x2A8CFF, 1.0);
        p.accent_deep = sm_draw_rgb(0x0A70F2, 1.0);
        p.accent_ink = sm_draw_rgb(0x6DB2FF, 1.0);
        p.control_well = sm_draw_black(0.26);
        p.tonal = sm_draw_white(0.07);
        p.thumb_top = sm_draw_rgb(0x57575D, 1.0);
        p.thumb_bottom = sm_draw_rgb(0x4B4B51, 1.0);
        p.button_top = sm_draw_rgb(0x3B3B40, 1.0);
        p.button_bottom = sm_draw_rgb(0x343439, 1.0);
        p.switch_off = sm_draw_rgb(0x424248, 1.0);
        p.knob = sm_draw_rgb(0xFFFFFF, 1.0);
        p.knob_shade = sm_draw_rgb(0xE9E9EC, 1.0);
        p.key_rim = sm_draw_black(0.42);
        p.key_top = sm_draw_rgb(0x46464B, 1.0);
        p.key_bottom = sm_draw_rgb(0x3A3A3F, 1.0);
        p.key_skirt = sm_draw_rgb(0x1B1B1E, 1.0);
        p.key_highlight = sm_draw_white(0.18);
        p.key_shadow = sm_draw_black(0.40);
        p.label_primary = sm_draw_rgb(0xF2F2F4, 1.0);
        p.label_secondary = sm_draw_rgb(0xA4A4AB, 1.0);
        p.label_tertiary = sm_draw_rgb(0x7E7E86, 1.0);
        p.status_ok = sm_draw_rgb(0x32D158, 1.0);
        p.warning = sm_draw_rgb(0xFFB340, 1.0);
        p.warning_surface = sm_draw_rgb(0xFFB340, 0.09);
        p.warning_border = sm_draw_rgb(0xFFB340, 0.24);
        p.danger = sm_draw_rgb(0xFF7169, 1.0);
        p.danger_surface = sm_draw_rgb(0xFF5A50, 0.12);
        p.danger_border = sm_draw_rgb(0xFF7169, 0.30);
        p.modal_scrim = sm_draw_black(0.44);
        p.modal_shadow = sm_draw_black(0.50);
        p.is_light = NO;
    } else {
        p.window_bg = sm_draw_rgb(0xEEEEF1, 1.0);
        p.page_bg = sm_draw_rgb(0xF8F8FA, 1.0);
        p.group_bg = sm_draw_rgb(0xFFFFFF, 1.0);
        p.modal_bg = sm_draw_rgb(0xFFFFFF, 1.0);
        p.field_bg = sm_draw_rgb(0xFFFFFF, 1.0);
        p.sheet_rim = sm_draw_black(0.08);
        p.card_rim_top = sm_draw_black(0.06);
        p.card_rim_bottom = sm_draw_black(0.10);
        p.bezel_rim_top = sm_draw_black(0.10);
        p.bezel_rim_bottom = sm_draw_black(0.18);
        p.well_rim_top = sm_draw_black(0.10);
        p.well_rim_bottom = sm_draw_black(0.04);
        p.row_sep = sm_draw_black(0.07);
        p.card_shadow = sm_draw_black(0.05);
        p.control_shadow = sm_draw_black(0.13);
        p.wash_hover = sm_draw_black(0.035);
        p.wash_press = sm_draw_black(0.065);
        p.wash_selected = sm_draw_black(0.075);
        p.accent = sm_draw_rgb(0x1A84FF, 1.0);
        p.accent_deep = sm_draw_rgb(0x0068EC, 1.0);
        p.accent_ink = sm_draw_rgb(0x0060DB, 1.0);
        p.control_well = sm_draw_black(0.055);
        p.tonal = sm_draw_black(0.05);
        p.thumb_top = sm_draw_rgb(0xFFFFFF, 1.0);
        p.thumb_bottom = sm_draw_rgb(0xFDFDFE, 1.0);
        p.button_top = sm_draw_rgb(0xFFFFFF, 1.0);
        p.button_bottom = sm_draw_rgb(0xF8F8FA, 1.0);
        p.switch_off = sm_draw_rgb(0xD2D2D8, 1.0);
        p.knob = sm_draw_rgb(0xFFFFFF, 1.0);
        p.knob_shade = sm_draw_rgb(0xF5F5F7, 1.0);
        p.key_rim = sm_draw_black(0.15);
        p.key_top = sm_draw_rgb(0xFFFFFF, 1.0);
        p.key_bottom = sm_draw_rgb(0xF4F4F6, 1.0);
        p.key_skirt = sm_draw_rgb(0xD6D6DB, 1.0);
        p.key_highlight = sm_draw_white(0.95);
        p.key_shadow = sm_draw_black(0.12);
        p.label_primary = sm_draw_rgb(0x1C1C1F, 1.0);
        p.label_secondary = sm_draw_rgb(0x606068, 1.0);
        p.label_tertiary = sm_draw_rgb(0x82828A, 1.0);
        p.status_ok = sm_draw_rgb(0x1F9F45, 1.0);
        p.warning = sm_draw_rgb(0xB26200, 1.0);
        p.warning_surface = sm_draw_rgb(0xFF9500, 0.10);
        p.warning_border = sm_draw_rgb(0xC46F00, 0.26);
        p.danger = sm_draw_rgb(0xCF2A22, 1.0);
        p.danger_surface = sm_draw_rgb(0xFF3B30, 0.08);
        p.danger_border = sm_draw_rgb(0xCF2A22, 0.26);
        p.modal_scrim = sm_draw_black(0.22);
        p.modal_shadow = sm_draw_black(0.24);
        p.is_light = YES;
    }
    p.traffic_close = sm_draw_rgb(0xFF5F57, 1.0);
    p.traffic_min = sm_draw_rgb(0xFEBC2E, 1.0);
    p.traffic_zoom = sm_draw_rgb(0x28C840, 1.0);
    return p;
}

SmDrawColor sm_settings_ink(SmSettingsPalette pal, SmSettingsInk ink) {
    switch (ink) {
        case SmSettingsInkTertiary:
            return pal.label_tertiary;
        case SmSettingsInkWarning:
            return pal.warning;
        case SmSettingsInkDanger:
            return pal.danger;
        case SmSettingsInkAccent:
            return pal.accent_ink;
        case SmSettingsInkSecondary:
        default:
            return pal.label_secondary;
    }
}

SmDrawColor sm_settings_alpha(SmDrawColor c, CGFloat alpha) {
    c.a = c.a * alpha;
    return c;
}

SmDrawColor sm_settings_wash(SmSettingsPalette pal, SmSettingsInteract fx) {
    switch (fx) {
        case SmSettingsInteractHover:
            return pal.wash_hover;
        case SmSettingsInteractPress:
            return pal.wash_press;
        case SmSettingsInteractIdle:
        default:
            return sm_settings_alpha(pal.wash_hover, 0.0);
    }
}

/* ------------------------------------------------------------------------- */
/* Fonts & text                                                              */
/* ------------------------------------------------------------------------- */

static NSMutableDictionary<NSString *, NSFont *> *g_settings_fonts = nil;

static NSFont *sm_settings_font_cached(CGFloat size, NSFontWeight weight, BOOL tabular) {
    if (g_settings_fonts == nil) {
        g_settings_fonts = [[NSMutableDictionary alloc] init];
    }
    NSString *key = [NSString stringWithFormat:@"%.2f|%.3f|%d", size, (double)weight, tabular ? 1 : 0];
    NSFont *font = g_settings_fonts[key];
    if (font != nil) {
        return font;
    }
    font = tabular
        ? [NSFont monospacedDigitSystemFontOfSize:size weight:weight]
        : [NSFont systemFontOfSize:size weight:weight];
    if (font == nil) {
        font = [NSFont systemFontOfSize:size];
    }
    if (font != nil) {
        g_settings_fonts[key] = font;
    }
    return font;
}

NSFont *sm_settings_font(CGFloat size, NSFontWeight weight) {
    return sm_settings_font_cached(size, weight, NO);
}

NSFont *sm_settings_tabular_font(CGFloat size, NSFontWeight weight) {
    return sm_settings_font_cached(size, weight, YES);
}

NSString *sm_settings_count(uint64_t n) {
    static NSNumberFormatter *formatter = nil;
    if (formatter == nil) {
        formatter = [[NSNumberFormatter alloc] init];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
        formatter.usesGroupingSeparator = YES;
    }
    NSString *s = [formatter stringFromNumber:@(n)];
    return s != nil ? s : [NSString stringWithFormat:@"%llu", (unsigned long long)n];
}

/* Draws one line of `s` inside `[x, x + box_w]` with its capitals centered on `cy` and its
 * baseline on a device pixel (AppKit string drawing rounds the ascent up, so its text lands
 * low in small controls). Newlines flatten to spaces, text wider than `max_w` ends in an
 * ellipsis, and alignment uses the final CoreText line width in one pass. */
static void sm_settings_draw_line(
    NSString *s, NSFont *font, SmDrawColor color, CGFloat kern, CGFloat x, CGFloat cy,
    CGFloat box_w, CGFloat max_w, SmSettingsAlign align
) {
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL || s.length == 0 || font == nil || !(color.a > 0.0005)) {
        return;
    }
    NSString *flat = s;
    NSCharacterSet *breaks = NSCharacterSet.newlineCharacterSet;
    if ([s rangeOfCharacterFromSet:breaks].location != NSNotFound) {
        flat = [[s componentsSeparatedByCharactersInSet:breaks] componentsJoinedByString:@" "];
    }
    NSMutableDictionary<NSString *, id> *attrs = [[NSMutableDictionary alloc] init];
    attrs[NSFontAttributeName] = font;
    attrs[(__bridge NSString *)kCTForegroundColorFromContextAttributeName] = @YES;
    if (fabs(kern) > 0.0001) {
        attrs[NSKernAttributeName] = @(kern);
    }
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:flat attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    if (line == NULL) {
        return;
    }
    double width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    if (width > (double)max_w) {
        NSAttributedString *more = [[NSAttributedString alloc] initWithString:@"\u2026" attributes:attrs];
        CTLineRef token = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)more);
        CTLineRef cut = token != NULL ? CTLineCreateTruncatedLine(line, (double)max_w, kCTLineTruncationEnd, token) : NULL;
        if (token != NULL) {
            CFRelease(token);
        }
        CFRelease(line);
        if (cut == NULL) {
            return;
        }
        line = cut;
        width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    }
    CGFloat drawX = x;
    if (align != SmSettingsAlignLeft && isfinite(box_w)) {
        CGFloat spare = fmax(box_w - (CGFloat)width, 0.0);
        drawX += align == SmSettingsAlignCenter ? spare / 2.0 : spare;
    }
    CGFloat px = sm_settings_pixel(ctx);
    CGFloat baseline = round((cy + font.capHeight / 2.0) / px) * px;
    sm_draw_text_run(ctx, ^CGRect{
        CGFloat ascent = 0.0, descent = 0.0;
        CTLineGetTypographicBounds(line, &ascent, &descent, NULL);
        ascent = fmax(ascent, font.ascender);
        descent = fmax(descent, -font.descender);
        return CGRectMake(drawX, baseline - ascent, width, ascent + descent);
    }, ^(CGContextRef target) {
        /* SaveGState does not save the text matrix (which also holds the text position). */
        CGAffineTransform savedTextMatrix = CGContextGetTextMatrix(target);
        CGContextSaveGState(target);
        CGContextSetTextMatrix(target, CGAffineTransformMakeScale(1.0, -1.0));
        sm_draw_set_fill(target, color);
        CGContextSetTextPosition(target, drawX, baseline);
        CTLineDraw(line, target);
        CGContextRestoreGState(target);
        CGContextSetTextMatrix(target, savedTextMatrix);
    });
    CFRelease(line);
}

void sm_settings_text(NSString *s, NSFont *font, SmDrawColor color, NSRect box, SmSettingsAlign align) {
    if (s.length == 0 || font == nil || !(box.size.width > 0.5)) {
        return;
    }
    sm_settings_draw_line(s, font, color, 0.0, box.origin.x, NSMidY(box), box.size.width, box.size.width + 0.5, align);
}

void sm_settings_text_line(
    NSString *s, NSFont *font, SmDrawColor color, CGFloat x, CGFloat cy, CGFloat w, SmSettingsAlign align
) {
    if (font == nil) {
        return;
    }
    CGFloat h = font.pointSize * SM_DS_LINE;
    sm_settings_text(s, font, color, NSMakeRect(x, cy - h / 2.0, w, h), align);
}

void sm_settings_text_tracked(NSString *s, NSFont *font, SmDrawColor color, CGFloat kern, CGFloat x, CGFloat cy) {
    sm_settings_draw_line(s, font, color, kern, x, cy, CGFLOAT_MAX, CGFLOAT_MAX, SmSettingsAlignLeft);
}

void sm_settings_text_block(
    NSRect row, CGFloat x, CGFloat w, NSString *title, NSFontWeight weight, SmDrawColor title_ink, NSString *detail,
    SmDrawColor detail_ink
) {
    NSFont *font = sm_settings_font(13.0, weight);
    if (detail.length == 0) {
        sm_settings_text(title, font, title_ink, NSMakeRect(x, row.origin.y, w, row.size.height), SmSettingsAlignLeft);
        return;
    }
    CGFloat top = row.origin.y + (row.size.height - SM_DS_TEXT_H) / 2.0;
    sm_settings_text(title, font, title_ink, NSMakeRect(x, top, w, SM_DS_TITLE_H), SmSettingsAlignLeft);
    sm_settings_text(detail, sm_settings_font(11.5, NSFontWeightRegular), detail_ink,
        NSMakeRect(x, top + SM_DS_DETAIL_DY, w, SM_DS_DETAIL_H), SmSettingsAlignLeft);
}

void sm_settings_text_ink_centered(CGContextRef ctx, NSString *s, NSFont *font, SmDrawColor color, NSPoint center) {
    if (ctx == NULL || s.length == 0 || font == nil) {
        return;
    }
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        (__bridge id)kCTForegroundColorFromContextAttributeName: @YES,
    };
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:s attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    if (line == NULL) {
        return;
    }
    sm_draw_text_run(ctx, ^CGRect{
        CGFloat ascent = 0.0, descent = 0.0;
        CGFloat w = CTLineGetTypographicBounds(line, &ascent, &descent, NULL);
        CGFloat h = fmax(ascent, font.ascender) + fmax(descent, -font.descender);
        return CGRectMake(center.x - w / 2.0, center.y - h / 2.0, w, h);
    }, ^(CGContextRef target) {
        CGContextSaveGState(target);
        /* CoreGraphics does not save the text matrix inside the graphics state. */
        CGAffineTransform prevMatrix = CGContextGetTextMatrix(target);
        CGContextSetTextMatrix(target, CGAffineTransformIdentity);
        CGRect ink = CTLineGetImageBounds(line, target);
        if (CGRectIsNull(ink) || !(ink.size.width > 0.0) || !(ink.size.height > 0.0)) {
            double width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
            ink = CGRectMake(0.0, 0.0, (CGFloat)width, font.capHeight);
        }
        CGFloat baseline = center.y + (ink.origin.y + ink.size.height / 2.0);
        CGFloat textX = center.x - (ink.origin.x + ink.size.width / 2.0);
        CGContextSetTextMatrix(target, CGAffineTransformMakeScale(1.0, -1.0));
        sm_draw_set_fill(target, color);
        CGContextSetTextPosition(target, textX, baseline);
        CTLineDraw(line, target);
        CGContextSetTextMatrix(target, prevMatrix);
        CGContextRestoreGState(target);
    });
    CFRelease(line);
}

/* ------------------------------------------------------------------------- */
/* SF Symbols                                                                */
/* ------------------------------------------------------------------------- */

static NSMutableDictionary<NSString *, id> *g_settings_symbols = nil;

static NSImage *sm_settings_symbol_image(NSString *name, CGFloat point_size, NSFontWeight weight) {
    if (g_settings_symbols == nil) {
        g_settings_symbols = [[NSMutableDictionary alloc] init];
    }
    NSString *key = [NSString stringWithFormat:@"%@|%.2f|%.3f", name, point_size, (double)weight];
    id cached = g_settings_symbols[key];
    if (cached != nil) {
        return [cached isKindOfClass:[NSImage class]] ? (NSImage *)cached : nil;
    }
    NSImage *image = nil;
    if (@available(macOS 11.0, *)) {
        NSImage *base = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
        if (base != nil) {
            NSImageSymbolConfiguration *config =
                [NSImageSymbolConfiguration configurationWithPointSize:point_size weight:weight];
            image = [base imageWithSymbolConfiguration:config];
        }
    }
    if (g_settings_symbols.count > 768) {
        [g_settings_symbols removeAllObjects];
    }
    g_settings_symbols[key] = image != nil ? (id)image : (id)[NSNull null];
    return image;
}

BOOL sm_settings_symbol(
    CGContextRef ctx, NSString *name, NSRect box, CGFloat point_size, NSFontWeight weight, SmDrawColor color
) {
    if (ctx == NULL || name.length == 0 || !(box.size.width > 0.0) || !(box.size.height > 0.0) || !(color.a > 0.002)) {
        return NO;
    }
    NSImage *image = sm_settings_symbol_image(name, point_size, weight);
    if (image == nil) {
        return NO;
    }
    NSSize natural = image.size;
    if (!(natural.width > 0.0) || !(natural.height > 0.0)) {
        return NO;
    }
    CGFloat k = fmin(1.0, fmin(box.size.width / natural.width, box.size.height / natural.height));
    CGFloat w = natural.width * k;
    CGFloat h = natural.height * k;
    NSRect dst = NSMakeRect(NSMidX(box) - w / 2.0, NSMidY(box) - h / 2.0, w, h);
    CGRect layer = NSRectToCGRect(NSInsetRect(dst, -1.0, -1.0));
    CGContextSaveGState(ctx);
    CGContextBeginTransparencyLayerWithRect(ctx, layer, NULL);
    [image drawInRect:dst
             fromRect:NSZeroRect
            operation:NSCompositingOperationSourceOver
             fraction:1.0
       respectFlipped:YES
                hints:@{ NSImageHintInterpolation: @(NSImageInterpolationHigh) }];
    CGContextSetBlendMode(ctx, kCGBlendModeSourceIn);
    sm_draw_set_fill(ctx, color);
    CGContextFillRect(ctx, layer);
    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
    return YES;
}

/* ------------------------------------------------------------------------- */
/* Shapes                                                                    */
/* ------------------------------------------------------------------------- */

CGFloat sm_settings_pixel(CGContextRef ctx) {
    if (ctx == NULL) {
        return 1.0;
    }
    CGSize basis = CGContextConvertSizeToDeviceSpace(ctx, CGSizeMake(0.0, 1.0));
    CGFloat device = hypot(basis.width, basis.height);
    if (!isfinite(device) || device < 1.0) {
        return 1.0;
    }
    return 1.0 / device;
}

/* How far a corner's curvature ramps along its edges (0 = circular arc). */
#define SM_CORNER_SMOOTHING 0.6

/* Appends one corner: `k` is its vertex, `ahead` / `turn` the travel directions around it, and
 * `(s, t)` below run along them from the point where the straight edge ends. The curve
 * eases in, follows a shortened circular arc, and eases out. */
static void sm_corner_add(
    CGMutablePathRef path, CGPoint k, CGPoint ahead, CGPoint turn, CGFloat reach, CGFloat radius
) {
    CGFloat beta = (reach / radius - 1.0) * M_PI_4;
    CGFloat sb = sin(beta);
    CGFloat cb = cos(beta);
    CGFloat d = radius * (1.0 - cb);
    CGFloat c = radius * tan(beta / 2.0) * cb;
    CGFloat arc = radius * (cb - sb);
    CGFloat b = (reach - arc - c - d) / 3.0;
    CGFloat h = radius * (4.0 / 3.0) * tan((M_PI_2 - beta * 2.0) / 4.0);
    CGFloat s1 = b * 3.0 + c;
    const CGPoint local[10] = {
        { 0.0, 0.0 },
        { b * 2.0, 0.0 }, { b * 3.0, 0.0 }, { s1, d },
        { s1 + h * cb, d + h * sb }, { s1 + arc - h * sb, d + arc - h * cb }, { s1 + arc, d + arc },
        { reach, d + arc + c }, { reach, d + arc + c + b }, { reach, reach },
    };
    CGPoint p[10];
    for (int i = 0; i < 10; i++) {
        CGFloat s = local[i].x - reach;
        CGFloat t = local[i].y;
        p[i] = CGPointMake(k.x + ahead.x * s + turn.x * t, k.y + ahead.y * s + turn.y * t);
    }
    if (CGPathIsEmpty(path)) {
        CGPathMoveToPoint(path, NULL, p[0].x, p[0].y);
    } else {
        CGPathAddLineToPoint(path, NULL, p[0].x, p[0].y);
    }
    for (int i = 1; i < 10; i += 3) {
        CGPathAddCurveToPoint(path, NULL, p[i].x, p[i].y, p[i + 1].x, p[i + 1].y, p[i + 2].x, p[i + 2].y);
    }
}

CGPathRef sm_settings_create_round_path(NSRect r, CGFloat radius) {
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) || !isfinite(r.size.width) || !isfinite(r.size.height)
        || !(r.size.width > 0.0) || !(r.size.height > 0.0)) {
        return NULL;
    }
    if (!isfinite(radius) || !(radius > 0.05)) {
        return CGPathCreateWithRect(NSRectToCGRect(r), NULL);
    }
    CGFloat half = fmin(r.size.width, r.size.height) / 2.0;
    CGFloat rr = fmin(radius, half);
    if (!(rr > 0.05)) {
        return CGPathCreateWithRect(NSRectToCGRect(r), NULL);
    }
    CGFloat reach = fmin(rr * (1.0 + SM_CORNER_SMOOTHING), half);
    if (reach <= rr + 1e-4) {
        /* Full capsule/circle: skip degenerate zero-length ramp cubics. */
        return CGPathCreateWithRoundedRect(NSRectToCGRect(r), rr, rr, NULL);
    }
    CGMutablePathRef path = CGPathCreateMutable();
    if (path == NULL) {
        return NULL;
    }
    const CGPoint right = { 1.0, 0.0 };
    const CGPoint down = { 0.0, 1.0 };
    const CGPoint left = { -1.0, 0.0 };
    const CGPoint up = { 0.0, -1.0 };
    sm_corner_add(path, CGPointMake(NSMaxX(r), NSMinY(r)), right, down, reach, rr);
    sm_corner_add(path, CGPointMake(NSMaxX(r), NSMaxY(r)), down, left, reach, rr);
    sm_corner_add(path, CGPointMake(NSMinX(r), NSMaxY(r)), left, up, reach, rr);
    sm_corner_add(path, CGPointMake(NSMinX(r), NSMinY(r)), up, right, reach, rr);
    CGPathCloseSubpath(path);
    return path;
}

void sm_settings_fill_round(CGContextRef ctx, NSRect r, CGFloat radius, SmDrawColor fill) {
    if (ctx == NULL || !(fill.a > 0.0005)) {
        return;
    }
    CGPathRef path = sm_settings_create_round_path(r, radius);
    if (path == NULL) {
        return;
    }
    sm_draw_set_fill(ctx, fill);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

void sm_settings_stroke_inside(CGContextRef ctx, NSRect r, CGFloat radius, CGFloat width, SmDrawColor color) {
    if (ctx == NULL || !(width > 0.0) || !(color.a > 0.0005)) {
        return;
    }
    CGPathRef path = sm_settings_create_round_path(NSInsetRect(r, width / 2.0, width / 2.0), radius - width / 2.0);
    if (path == NULL) {
        return;
    }
    sm_draw_set_stroke(ctx, color);
    CGContextSetLineWidth(ctx, width);
    CGContextAddPath(ctx, path);
    CGContextStrokePath(ctx);
    CGPathRelease(path);
}

void sm_settings_round(CGContextRef ctx, NSRect r, CGFloat radius, SmDrawColor fill, SmDrawColor border) {
    if (ctx == NULL) {
        return;
    }
    sm_settings_fill_round(ctx, r, radius, fill);
    sm_settings_stroke_inside(ctx, r, radius, sm_settings_pixel(ctx), border);
}

void sm_settings_vertical_gradient(CGContextRef ctx, SmDrawColor top, SmDrawColor bottom, CGFloat y0, CGFloat y1) {
    if (ctx == NULL) {
        return;
    }
    const CGFloat comps[8] = { top.r, top.g, top.b, top.a, bottom.r, bottom.g, bottom.b, bottom.a };
    const CGFloat locs[2] = { 0.0, 1.0 };
    CGGradientRef gradient = CGGradientCreateWithColorComponents(sm_draw_srgb(), comps, locs, 2);
    if (gradient == NULL) {
        return;
    }
    CGContextDrawLinearGradient(
        ctx, gradient, CGPointMake(0.0, y0), CGPointMake(0.0, y1),
        kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation
    );
    CGGradientRelease(gradient);
}

void sm_settings_gradient_round(CGContextRef ctx, NSRect r, CGFloat radius, SmDrawColor top, SmDrawColor bottom) {
    if (ctx == NULL) {
        return;
    }
    CGPathRef path = sm_settings_create_round_path(r, radius);
    if (path == NULL) {
        return;
    }
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextClip(ctx);
    sm_settings_vertical_gradient(ctx, top, bottom, NSMinY(r), NSMaxY(r));
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}

void sm_settings_rim(CGContextRef ctx, NSRect r, CGFloat radius, SmDrawColor top, SmDrawColor bottom) {
    if (ctx == NULL || (!(top.a > 0.0005) && !(bottom.a > 0.0005))) {
        return;
    }
    CGFloat px = sm_settings_pixel(ctx);
    CGPathRef outer = sm_settings_create_round_path(r, radius);
    CGPathRef inner = sm_settings_create_round_path(NSInsetRect(r, px, px), radius - px);
    if (outer != NULL && inner != NULL) {
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, outer);
        CGContextAddPath(ctx, inner);
        CGContextEOClip(ctx);
        sm_settings_vertical_gradient(ctx, top, bottom, NSMinY(r), NSMaxY(r));
        CGContextRestoreGState(ctx);
    }
    CGPathRelease(outer);
    CGPathRelease(inner);
}

void sm_settings_hairline(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, SmDrawColor color) {
    if (ctx == NULL || !(w > 0.0) || !(color.a > 0.0005)) {
        return;
    }
    CGFloat px = sm_settings_pixel(ctx);
    sm_draw_set_fill(ctx, color);
    CGContextFillRect(ctx, CGRectMake(x, round(y / px) * px - px, w, px));
}

void sm_settings_vline(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat h, SmDrawColor color) {
    if (ctx == NULL || !(h > 0.0) || !(color.a > 0.0005)) {
        return;
    }
    CGFloat px = sm_settings_pixel(ctx);
    sm_draw_set_fill(ctx, color);
    CGContextFillRect(ctx, CGRectMake(round(x / px) * px - px, y, px, h));
}

/* Shadows are cast by an opaque black fill. Holding it one pixel inside the surface keeps it
 * from showing as a dark fringe through the surface's antialiased corners. */
static CGPathRef sm_settings_create_cast_path(CGContextRef ctx, NSRect r, CGFloat radius) {
    CGFloat px = sm_settings_pixel(ctx);
    return sm_settings_create_round_path(NSInsetRect(r, px, px), radius - px);
}

void sm_settings_shadow(
    CGContextRef ctx, NSRect r, CGFloat radius, CGFloat dy, CGFloat blur, SmDrawColor color, CGFloat scale
) {
    if (ctx == NULL || !(color.a > 0.002)) {
        return;
    }
    CGPathRef path = sm_settings_create_cast_path(ctx, r, radius);
    if (path == NULL) {
        return;
    }
    sm_draw_cast_shadow(ctx, path, dy, blur, color, scale);
    CGPathRelease(path);
}

void sm_settings_glow(
    CGContextRef ctx, NSRect r, CGFloat radius, CGFloat dy, CGFloat blur, SmDrawColor color, CGFloat scale
) {
    if (ctx == NULL || !(color.a > 0.002)) {
        return;
    }
    CGPathRef edge = sm_settings_create_round_path(r, radius);
    CGPathRef cast = sm_settings_create_cast_path(ctx, r, radius);
    if (edge != NULL && cast != NULL) {
        CGFloat reach = -(blur * 2.0 + fabs(dy) + 4.0);
        CGContextSaveGState(ctx);
        CGContextAddRect(ctx, NSRectToCGRect(NSInsetRect(r, reach, reach)));
        CGContextAddPath(ctx, edge);
        CGContextEOClip(ctx);
        sm_draw_cast_shadow(ctx, cast, dy, blur, color, scale);
        CGContextRestoreGState(ctx);
    }
    CGPathRelease(edge);
    CGPathRelease(cast);
}

void sm_settings_focus_ring(CGContextRef ctx, NSRect r, CGFloat radius, SmSettingsPalette pal) {
    sm_settings_stroke_inside(ctx, NSInsetRect(r, -3.0, -3.0), radius + 3.0, 3.0,
        sm_settings_alpha(pal.accent, pal.is_light ? 0.24 : 0.30));
    sm_settings_stroke_inside(ctx, r, radius, 1.0, sm_settings_alpha(pal.accent, 0.95));
}

void sm_settings_dot(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat d, SmDrawColor color) {
    if (ctx == NULL || !(d > 0.0)) {
        return;
    }
    sm_draw_set_fill(ctx, color);
    CGContextFillEllipseInRect(ctx, CGRectMake(cx - d / 2.0, cy - d / 2.0, d, d));
}

/* ------------------------------------------------------------------------- */
/* App mark                                                                  */
/* ------------------------------------------------------------------------- */

NSImage *sm_settings_app_icon(BOOL preview_mode) {
    static NSImage *previewIcon = nil;
    static BOOL previewLoaded = NO;
    static NSImage *liveIcon = nil;
    static BOOL liveLoaded = NO;
    if (preview_mode) {
        if (!previewLoaded) {
            previewLoaded = YES;
            NSString *path = [[NSBundle mainBundle] pathForResource:@"AppIcon" ofType:@"icns"];
            if (path.length > 0) {
                previewIcon = [[NSImage alloc] initWithContentsOfFile:path];
            }
        }
        return previewIcon;
    }
    if (!liveLoaded) {
        liveLoaded = YES;
        NSBundle *bundle = [NSBundle mainBundle];
        NSString *path = [bundle pathForResource:@"AppIcon" ofType:@"icns"];
        if (path.length > 0) {
            liveIcon = [[NSImage alloc] initWithContentsOfFile:path];
        }
        if (liveIcon == nil) {
            id iconName = [bundle objectForInfoDictionaryKey:@"CFBundleIconName"];
            id iconFile = [bundle objectForInfoDictionaryKey:@"CFBundleIconFile"];
            if (iconName != nil || iconFile != nil) {
                liveIcon = [NSApp applicationIconImage];
            }
        }
    }
    return liveIcon;
}

static void sm_settings_draw_vector_mark(CGContextRef ctx, NSRect r) {
    /* macOS icon grid: the body fills 824 / 1024 of the canvas. */
    CGFloat inset = r.size.width * SM_DS_ICON_MARGIN;
    NSRect body = NSInsetRect(r, inset, inset);
    CGFloat radius = body.size.width * 0.2237;
    sm_settings_gradient_round(ctx, body, radius, sm_draw_rgb(0x07122E, 1.0), sm_draw_rgb(0x020306, 1.0));
    sm_settings_rim(ctx, body, radius, sm_draw_white(0.28), sm_draw_white(0.08));

    CGFloat k = body.size.width / 1024.0;
    const CGFloat tiles[3][5] = {
        { 190.0, 270.0, 374.0, 484.0, 76.0 },
        { 590.0, 270.0, 244.0, 229.0, 62.0 },
        { 590.0, 525.0, 244.0, 229.0, 62.0 },
    };
    CGMutablePathRef path = CGPathCreateMutable();
    if (path == NULL) {
        return;
    }
    for (int i = 0; i < 3; i++) {
        CGRect tile = CGRectMake(
            body.origin.x + tiles[i][0] * k, body.origin.y + tiles[i][1] * k, tiles[i][2] * k, tiles[i][3] * k
        );
        CGFloat rr = fmin(tiles[i][4] * k, fmin(tile.size.width, tile.size.height) / 2.0);
        CGPathAddRoundedRect(path, NULL, tile, rr, rr);
    }
    CGFloat comps[8] = { 0.31, 0.58, 1.0, 1.0, 0.0, 0.53, 1.0, 1.0 };
    CGFloat locs[2] = { 0.0, 1.0 };
    CGGradientRef gradient = CGGradientCreateWithColorComponents(sm_draw_srgb(), comps, locs, 2);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextClip(ctx);
    if (gradient != NULL) {
        CGPoint start = CGPointMake(body.origin.x + body.size.width * 0.405, body.origin.y);
        CGPoint stop = CGPointMake(body.origin.x + body.size.width * 0.292, body.origin.y + body.size.height * 0.919);
        CGContextDrawLinearGradient(
            ctx, gradient, start, stop, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation
        );
        CGGradientRelease(gradient);
    }
    /* Glass sheen: a soft white lift across the upper half of the tiles. */
    CGFloat sheen[8] = { 1.0, 1.0, 1.0, 0.30, 1.0, 1.0, 1.0, 0.0 };
    CGGradientRef gloss = CGGradientCreateWithColorComponents(sm_draw_srgb(), sheen, locs, 2);
    if (gloss != NULL) {
        CGContextDrawLinearGradient(
            ctx, gloss, CGPointMake(0.0, body.origin.y + body.size.height * 0.26),
            CGPointMake(0.0, body.origin.y + body.size.height * 0.62), 0
        );
        CGGradientRelease(gloss);
    }
    CGContextRestoreGState(ctx);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    sm_draw_set_stroke(ctx, sm_draw_white(0.35));
    CGContextSetLineWidth(ctx, 0.5);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}

void sm_settings_draw_app_mark(CGContextRef ctx, NSRect r, NSImage *icon) {
    if (ctx == NULL || !(r.size.width > 1.0) || !(r.size.height > 1.0)) {
        return;
    }
    if (icon != nil) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        [icon drawInRect:r
                fromRect:NSZeroRect
               operation:NSCompositingOperationSourceOver
                fraction:1.0
          respectFlipped:YES
                   hints:@{ NSImageHintInterpolation: @(NSImageInterpolationHigh) }];
        return;
    }
    sm_settings_draw_vector_mark(ctx, r);
}

NSString *sm_settings_app_name(NSString *bundle_id) {
    if (bundle_id.length == 0) {
        return @"App";
    }
    NSString *name = sm_icon_app_name(bundle_id);
    return name.length > 0 ? name : bundle_id;
}

/* Quiet, stable hue per app, mixed into a neutral squircle. */
static SmDrawColor sm_settings_monogram_tint(NSString *bundle_id) {
    static const uint32_t tints[6] = { 0x6F8DF7, 0x9D7BEA, 0x4FB8B0, 0xE0A050, 0xE57F92, 0x9A9AA4 };
    uint32_t hash = 2166136261u;
    NSData *data = [bundle_id dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        hash = (hash ^ bytes[i]) * 16777619u;
    }
    return sm_draw_rgb(tints[hash % 6u], 1.0);
}

void sm_settings_draw_bundle_icon(CGContextRef ctx, NSString *bundle_id, NSRect r, SmSettingsPalette pal, CGFloat alpha) {
    if (ctx == NULL || !(r.size.width > 1.0) || !(r.size.height > 1.0) || !(alpha > 0.002)) {
        return;
    }
    NSImage *image = bundle_id.length > 0 ? sm_icon_for_bundle(bundle_id, r.size.width > 32.0 ? 256.0 : 64.0) : nil;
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
    /* Monogram on the macOS icon grid: inset body, continuous corners, muted tint. */
    CGFloat inset = r.size.width * SM_DS_ICON_MARGIN;
    NSRect body = NSInsetRect(r, inset, inset);
    CGFloat radius = body.size.width * 0.2237;
    SmDrawColor tint = sm_settings_monogram_tint(bundle_id);
    BOOL light = pal.is_light;
    SmDrawColor top = sm_draw_mix(sm_draw_rgb(light ? 0xF1F1F4 : 0x48484F, 1.0), tint, light ? 0.20 : 0.24);
    SmDrawColor bottom = sm_draw_mix(sm_draw_rgb(light ? 0xE2E2E7 : 0x36363C, 1.0), tint, light ? 0.24 : 0.20);
    sm_settings_gradient_round(ctx, body, radius, sm_settings_alpha(top, alpha), sm_settings_alpha(bottom, alpha));
    sm_settings_rim(ctx, body, radius, sm_settings_alpha(pal.bezel_rim_top, alpha), sm_settings_alpha(pal.bezel_rim_bottom, alpha));
    NSString *name = sm_settings_app_name(bundle_id);
    if (name.length == 0) {
        return;
    }
    NSString *initial = [[name substringWithRange:[name rangeOfComposedCharacterSequenceAtIndex:0]] uppercaseString];
    NSFont *font = sm_settings_font(sm_draw_font_size(fmax(body.size.width * 0.50, 7.0)), NSFontWeightSemibold);
    SmDrawColor ink = sm_draw_mix(light ? sm_draw_rgb(0x3A3A40, 1.0) : sm_draw_rgb(0xF2F2F4, 1.0), tint, 0.35);
    sm_settings_text_ink_centered(ctx, initial, font, sm_settings_alpha(ink, alpha), NSMakePoint(NSMidX(body), NSMidY(body)));
}

NSImage *sm_settings_menu_icon(NSString *bundle_id) {
    if (bundle_id.length == 0) {
        return nil;
    }
    NSImage *image = sm_icon_for_bundle(bundle_id, 64.0);
    if (image == nil) {
        return nil;
    }
    NSImage *copy = [image copy];
    copy.size = NSMakeSize(16.0, 16.0);
    return copy;
}
