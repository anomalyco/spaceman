/* Native macOS `NSStatusItem`, template layout/paused glyphs, and `NSMenu`.
 *
 * Mirrors oracle `src/status_item.rs`, `src/status_item/workspaces.rs`, and
 * `src/status_item/secure_input.rs`.
 *
 * Privacy invariant: ZERO window titles or `AXDocument` values ever appear in
 * the menu, tooltips, or accessibility descriptions. Workspace row tooltips
 * contain strictly live `NSRunningApplication.localizedName` values.
 */
#include "internal.h"
#include "spaceman_mac_test.h"

#include <math.h>

static const CGFloat kSmStatusImageHeight = 16.0;
static const CGFloat kSmLayoutStartX = 0.5;
static const CGFloat kSmLabelGap = 4.0;
static const CGFloat kSmLayoutGap = 5.0;
static const CGFloat kSmTrailingPadding = 1.0;
static const CGFloat kSmGlyphLong = 15.0;
static const CGFloat kSmGlyphShort = 11.0;
static const CGFloat kSmGlyphCornerRadius = 2.5;
static const CGFloat kSmOuterStrokeWidth = 1.25;
static const CGFloat kSmTileStrokeWidth = 0.75;
static const CGFloat kSmPreviewLong = 1500.0;
static const CGFloat kSmPreviewShort = 1100.0;

static const CGFloat kSmActiveAlpha = 1.0;
static const CGFloat kSmPausedAlpha = 0.45;
static const CGFloat kSmPauseBarWidth = 2.0;
static const CGFloat kSmPauseBarHeight = 5.5;
static const CGFloat kSmPauseBarGap = 2.0;
static const CGFloat kSmPauseBarRadius = 0.75;

static const CGFloat kSmMenuIconSize = 16.0;
static const NSUInteger kSmMenuMaxIcons = 6;

static NSString *const kSmCheckForUpdatesTitle = @"Check for Updates...";
static NSString *const kSmPausedA11y = @"Spaceman paused";
static NSString *const kSmObjectReplacement = @"\uFFFC";

/* ------------------------------------------------------------------------- */
/* Decoded SM_WIRE_STATUS_ITEM model                                         */
/* ------------------------------------------------------------------------- */

@interface SmStatusLayout : NSObject
@property(nonatomic, copy) NSString *workspace;
@property(nonatomic, copy) NSString *display; /* nil when absent */
@property(nonatomic, assign) BOOL portrait;
@property(nonatomic, assign) BOOL fullscreen;
@property(nonatomic, strong) NSArray<NSValue *> *tiles; /* NSRect in preview space */
@end

@implementation SmStatusLayout
@end

@interface SmStatusMenuRow : NSObject
@property(nonatomic, assign) uint8_t wsRaw;
@property(nonatomic, assign) BOOL current;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, copy) NSString *keyEquivalent;
@property(nonatomic, strong) NSArray<NSNumber *> *pids;
@end

@implementation SmStatusMenuRow
@end

@interface SmStatusMenuSection : NSObject
@property(nonatomic, copy) NSString *display;
@property(nonatomic, assign) BOOL bindNumberShortcuts;
@property(nonatomic, strong) NSArray<SmStatusMenuRow *> *rows;
@end

@implementation SmStatusMenuSection
@end

@interface SmStatusSnapshot : NSObject
@property(nonatomic, assign) BOOL visible;
@property(nonatomic, assign) BOOL automatic;
@property(nonatomic, assign) BOOL hudEnabled;
@property(nonatomic, assign) BOOL trusted;
@property(nonatomic, assign) uint8_t loginStatus;
@property(nonatomic, assign) uint8_t contentKind;
@property(nonatomic, copy) NSString *statusLine;
@property(nonatomic, copy) NSString *secureInputLine;
@property(nonatomic, copy) NSString *updateVersion;
@property(nonatomic, strong) NSArray<NSString *> *numbers;
@property(nonatomic, strong) NSArray<SmStatusLayout *> *layouts;
@property(nonatomic, strong) NSArray<SmStatusMenuSection *> *sections;
@property(nonatomic, strong) NSData *visualKey;
@property(nonatomic, strong) NSData *menuKey;
@end

@implementation SmStatusSnapshot
@end

/* Explicit wire count caps guarding `arrayWithCapacity:` (present.blood clamps to u16::MAX, so
 * these leave generous headroom above real display/workspace/window counts while rejecting bogus
 * allocation-bomb counts alongside minimum-wire-byte checks). */
static const uint16_t kSmStatusMaxNumbers = (uint16_t)SM_WORKSPACE_MAX;
static const uint16_t kSmStatusMaxLayouts = 32u;
static const uint16_t kSmStatusMaxTiles = 256u;
static const uint16_t kSmStatusMaxSections = 32u;
static const uint16_t kSmStatusMaxRows = (uint16_t)SM_WORKSPACE_MAX;
static const uint16_t kSmStatusMaxPids = 256u;

static SmStatusSnapshot *sm_status_decode(const uint8_t *payload, size_t len) {
    if (payload == NULL || len < SM_WIRE_HEADER_SIZE) {
        return nil;
    }
    SmReader r;
    sm_reader_init(&r, payload, len);
    if (!sm_read_header(&r, (uint16_t)SM_WIRE_STATUS_ITEM)) {
        return nil;
    }

    bool ok = true;
    bool visible = sm_read_bool_ok(&r, &ok);
    bool automatic = sm_read_bool_ok(&r, &ok);
    bool hudEnabled = sm_read_bool_ok(&r, &ok);
    bool trusted = sm_read_bool_ok(&r, &ok);
    uint8_t login = sm_read_u8_ok(&r, &ok);
    uint8_t contentKind = sm_read_u8_ok(&r, &ok);
    if (!ok || login > SM_LOGIN_REQUIRES_APPROVAL) {
        return nil;
    }

    NSString *statusLine = sm_read_opt_nsstring_ok(&r, &ok);
    NSString *secureInputLine = sm_read_opt_nsstring_ok(&r, &ok);
    NSString *updateVersion = sm_read_opt_nsstring_ok(&r, &ok);
    if (!ok) {
        return nil;
    }

    size_t contentStart = r.at;
    NSMutableArray<NSString *> *numbers = nil;
    NSMutableArray<SmStatusLayout *> *layouts = nil;

    if (contentKind == SM_STATUS_CONTENT_PAUSED) {
        /* No content body. */
    } else if (contentKind == SM_STATUS_CONTENT_NUMBERS) {
        uint16_t count = sm_read_u16_ok(&r, &ok);
        if (!ok || count > kSmStatusMaxNumbers || (size_t)count > sm_reader_remaining(&r) / 4u) {
            return nil;
        }
        numbers = [NSMutableArray arrayWithCapacity:count];
        for (uint16_t i = 0; i < count; i++) {
            NSString *label = sm_read_nsstring_ok(&r, &ok);
            if (!ok) {
                return nil;
            }
            [numbers addObject:label];
        }
    } else if (contentKind == SM_STATUS_CONTENT_LAYOUTS) {
        uint16_t count = sm_read_u16_ok(&r, &ok);
        if (!ok || count > kSmStatusMaxLayouts || (size_t)count > sm_reader_remaining(&r) / 9u) {
            return nil;
        }
        layouts = [NSMutableArray arrayWithCapacity:count];
        for (uint16_t i = 0; i < count; i++) {
            NSString *workspace = sm_read_nsstring_ok(&r, &ok);
            NSString *display = sm_read_opt_nsstring_ok(&r, &ok);
            bool portrait = sm_read_bool_ok(&r, &ok);
            bool isFullscreen = sm_read_bool_ok(&r, &ok);
            uint16_t tileCount = sm_read_u16_ok(&r, &ok);
            if (!ok
                || tileCount > kSmStatusMaxTiles
                || (size_t)tileCount > sm_reader_remaining(&r) / 16u) {
                return nil;
            }
            NSMutableArray<NSValue *> *tiles = [NSMutableArray arrayWithCapacity:tileCount];
            for (uint16_t j = 0; j < tileCount; j++) {
                SmRect rect = sm_read_rect_ok(&r, &ok);
                if (!ok) {
                    return nil;
                }
                NSRect nsr = NSMakeRect(
                    (CGFloat)rect.x,
                    (CGFloat)rect.y,
                    (CGFloat)rect.width,
                    (CGFloat)rect.height
                );
                [tiles addObject:[NSValue valueWithRect:nsr]];
            }
            SmStatusLayout *item = [[SmStatusLayout alloc] init];
            item.workspace = workspace;
            item.display = display;
            item.portrait = portrait ? YES : NO;
            item.fullscreen = isFullscreen ? YES : NO;
            item.tiles = tiles;
            [layouts addObject:item];
        }
    } else {
        return nil;
    }
    size_t contentEnd = r.at;

    size_t menuStart = r.at;
    uint16_t sectionCount = sm_read_u16_ok(&r, &ok);
    if (!ok
        || sectionCount > kSmStatusMaxSections
        || (size_t)sectionCount > sm_reader_remaining(&r) / 7u) {
        return nil;
    }
    NSMutableArray<SmStatusMenuSection *> *sections =
        [NSMutableArray arrayWithCapacity:sectionCount];
    for (uint16_t i = 0; i < sectionCount; i++) {
        NSString *display = sm_read_nsstring_ok(&r, &ok);
        bool bindNumbers = sm_read_bool_ok(&r, &ok);
        uint16_t rowCount = sm_read_u16_ok(&r, &ok);
        if (!ok
            || rowCount > kSmStatusMaxRows
            || (size_t)rowCount > sm_reader_remaining(&r) / 12u) {
            return nil;
        }
        NSMutableArray<SmStatusMenuRow *> *rows = [NSMutableArray arrayWithCapacity:rowCount];
        for (uint16_t j = 0; j < rowCount; j++) {
            uint8_t wsRaw = sm_read_u8_ok(&r, &ok);
            bool current = sm_read_bool_ok(&r, &ok);
            NSString *label = sm_read_nsstring_ok(&r, &ok);
            NSString *keyEq = sm_read_nsstring_ok(&r, &ok);
            uint16_t pidCount = sm_read_u16_ok(&r, &ok);
            if (!ok
                || wsRaw == SM_WORKSPACE_NONE
                || wsRaw > SM_WORKSPACE_MAX
                || pidCount > kSmStatusMaxPids
                || (size_t)pidCount > sm_reader_remaining(&r) / 4u) {
                return nil;
            }
            NSMutableArray<NSNumber *> *pids = [NSMutableArray arrayWithCapacity:pidCount];
            for (uint16_t k = 0; k < pidCount; k++) {
                int32_t pid = sm_read_i32_ok(&r, &ok);
                if (!ok) {
                    return nil;
                }
                [pids addObject:@(pid)];
            }
            SmStatusMenuRow *row = [[SmStatusMenuRow alloc] init];
            row.wsRaw = wsRaw;
            row.current = current ? YES : NO;
            row.label = label;
            row.keyEquivalent = keyEq;
            row.pids = pids;
            [rows addObject:row];
        }
        SmStatusMenuSection *section = [[SmStatusMenuSection alloc] init];
        section.display = display;
        section.bindNumberShortcuts = bindNumbers ? YES : NO;
        section.rows = rows;
        [sections addObject:section];
    }
    size_t menuEnd = r.at;

    if (!ok || sm_reader_remaining(&r) != 0) {
        return nil;
    }

    SmStatusSnapshot *snap = [[SmStatusSnapshot alloc] init];
    snap.visible = visible ? YES : NO;
    snap.automatic = automatic ? YES : NO;
    snap.hudEnabled = hudEnabled ? YES : NO;
    snap.trusted = trusted ? YES : NO;
    snap.loginStatus = login;
    snap.contentKind = snap.automatic ? contentKind : (uint8_t)SM_STATUS_CONTENT_PAUSED;
    snap.statusLine = statusLine;
    snap.secureInputLine = secureInputLine;
    snap.updateVersion = updateVersion;
    snap.numbers = numbers != nil ? numbers : @[];
    snap.layouts = layouts != nil ? layouts : @[];
    snap.sections = snap.automatic ? sections : @[];

    NSMutableData *visualKey = [NSMutableData dataWithCapacity:2 + (contentEnd - contentStart)];
    uint8_t header[2] = { snap.automatic ? 1u : 0u, snap.contentKind };
    [visualKey appendBytes:header length:sizeof(header)];
    if (snap.contentKind != SM_STATUS_CONTENT_PAUSED && contentEnd > contentStart) {
        [visualKey appendBytes:payload + contentStart length:contentEnd - contentStart];
    }
    snap.visualKey = visualKey;

    if (snap.automatic && menuEnd > menuStart) {
        snap.menuKey = [NSData dataWithBytes:payload + menuStart length:menuEnd - menuStart];
    } else {
        snap.menuKey = [NSData data];
    }
    return snap;
}

/* ------------------------------------------------------------------------- */
/* Template glyph geometry and drawing                                       */
/* ------------------------------------------------------------------------- */

typedef struct SmPausedGlyphGeometry {
    CGFloat imageWidth;
    NSRect frame;
    NSRect leftBar;
    NSRect rightBar;
} SmPausedGlyphGeometry;

static NSSize sm_status_glyph_size(BOOL portrait) {
    return portrait
        ? NSMakeSize(kSmGlyphShort, kSmGlyphLong)
        : NSMakeSize(kSmGlyphLong, kSmGlyphShort);
}

static SmPausedGlyphGeometry sm_status_paused_geometry(void) {
    NSSize size = sm_status_glyph_size(NO);
    NSRect frame = NSMakeRect(
        kSmLayoutStartX,
        (kSmStatusImageHeight - size.height) / 2.0,
        size.width,
        size.height
    );
    CGFloat barsTotalW = kSmPauseBarWidth * 2.0 + kSmPauseBarGap;
    CGFloat barsX = frame.origin.x + (size.width - barsTotalW) / 2.0;
    CGFloat barsY = frame.origin.y + (size.height - kSmPauseBarHeight) / 2.0;
    return (SmPausedGlyphGeometry){
        .imageWidth = kSmLayoutStartX + size.width + kSmTrailingPadding,
        .frame = frame,
        .leftBar = NSMakeRect(barsX, barsY, kSmPauseBarWidth, kSmPauseBarHeight),
        .rightBar = NSMakeRect(
            barsX + kSmPauseBarWidth + kSmPauseBarGap,
            barsY,
            kSmPauseBarWidth,
            kSmPauseBarHeight
        ),
    };
}

static void sm_status_draw_paused(SmPausedGlyphGeometry g, NSColor *ink) {
    [ink setStroke];
    [ink setFill];
    NSBezierPath *outline = [NSBezierPath bezierPathWithRoundedRect:g.frame
                                                            xRadius:kSmGlyphCornerRadius
                                                            yRadius:kSmGlyphCornerRadius];
    outline.lineWidth = kSmOuterStrokeWidth;
    [outline stroke];
    [[NSBezierPath bezierPathWithRoundedRect:g.leftBar
                                     xRadius:kSmPauseBarRadius
                                     yRadius:kSmPauseBarRadius] fill];
    [[NSBezierPath bezierPathWithRoundedRect:g.rightBar
                                     xRadius:kSmPauseBarRadius
                                     yRadius:kSmPauseBarRadius] fill];
}

static NSFont *sm_status_label_font(void) {
    return [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightRegular];
}

static NSFont *sm_status_numbers_font(void) {
    CGFloat size = [NSFont menuBarFontOfSize:0.0].pointSize;
    return [NSFont monospacedSystemFontOfSize:size weight:NSFontWeightRegular];
}

static NSArray<NSNumber *> *sm_status_measure_labels(NSArray<SmStatusLayout *> *layouts) {
    NSDictionary *attrs = @{ NSFontAttributeName: sm_status_label_font() };
    NSMutableArray<NSNumber *> *widths = [NSMutableArray arrayWithCapacity:layouts.count];
    for (SmStatusLayout *layout in layouts) {
        CGFloat w = ceil([layout.workspace sizeWithAttributes:attrs].width);
        [widths addObject:@(w)];
    }
    return widths;
}

static CGFloat sm_status_layout_width(
    NSArray<SmStatusLayout *> *layouts,
    NSArray<NSNumber *> *labelWidths
) {
    if (layouts.count == 0) {
        return 0.0;
    }
    CGFloat total = kSmLayoutStartX + kSmTrailingPadding;
    for (NSUInteger i = 0; i < layouts.count; i++) {
        NSSize glyph = sm_status_glyph_size(layouts[i].portrait);
        total += glyph.width + kSmLabelGap + (CGFloat)labelWidths[i].doubleValue;
    }
    total += (CGFloat)(layouts.count - 1) * kSmLayoutGap;
    return total;
}

static void sm_status_draw_layouts(
    NSArray<SmStatusLayout *> *layouts,
    NSArray<NSNumber *> *labelWidths,
    NSColor *ink,
    BOOL explicitTextColor
) {
    [ink setStroke];
    [ink setFill];
    NSFont *labelFont = sm_status_label_font();
    NSDictionary *textAttrs = explicitTextColor
        ? @{ NSFontAttributeName: labelFont, NSForegroundColorAttributeName: ink }
        : @{ NSFontAttributeName: labelFont };
    CGFloat x = kSmLayoutStartX;
    for (NSUInteger i = 0; i < layouts.count; i++) {
        SmStatusLayout *layout = layouts[i];
        CGFloat labelW = (CGFloat)labelWidths[i].doubleValue;
        NSSize size = sm_status_glyph_size(layout.portrait);
        NSRect frame = NSMakeRect(
            x,
            (kSmStatusImageHeight - size.height) / 2.0,
            size.width,
            size.height
        );
        NSBezierPath *outline = [NSBezierPath bezierPathWithRoundedRect:frame
                                                                xRadius:kSmGlyphCornerRadius
                                                                yRadius:kSmGlyphCornerRadius];
        if (layout.fullscreen) {
            [outline fill];
        } else {
            outline.lineWidth = kSmOuterStrokeWidth;
            [outline stroke];
            CGFloat previewW = layout.portrait ? kSmPreviewShort : kSmPreviewLong;
            CGFloat previewH = layout.portrait ? kSmPreviewLong : kSmPreviewShort;
            /* Intentional visual polish over the oracle's unclipped tile stroke. */
            [NSGraphicsContext saveGraphicsState];
            CGFloat clipInset = kSmOuterStrokeWidth * 0.5;
            CGFloat clipRadius = fmax(0.0, kSmGlyphCornerRadius - clipInset);
            [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(frame, clipInset, clipInset)
                                             xRadius:clipRadius
                                             yRadius:clipRadius] addClip];
            for (NSValue *value in layout.tiles) {
                NSRect tile = value.rectValue;
                /* Preview frames are top-down; the template image is unflipped. */
                NSRect mapped = NSMakeRect(
                    x + (tile.origin.x / previewW) * size.width,
                    frame.origin.y
                        + ((previewH - tile.origin.y - tile.size.height) / previewH) * size.height,
                    (tile.size.width / previewW) * size.width,
                    (tile.size.height / previewH) * size.height
                );
                NSBezierPath *tilePath = [NSBezierPath bezierPathWithRect:mapped];
                tilePath.lineWidth = kSmTileStrokeWidth;
                [tilePath stroke];
            }
            [NSGraphicsContext restoreGraphicsState];
        }
        CGFloat labelH = [layout.workspace sizeWithAttributes:textAttrs].height;
        CGFloat labelY = round((kSmStatusImageHeight - labelH) * 0.5 * 2.0) * 0.5;
        [layout.workspace drawAtPoint:NSMakePoint(x + size.width + kSmLabelGap, labelY)
                       withAttributes:textAttrs];
        x += size.width + kSmLabelGap + kSmLayoutGap + labelW;
    }
}

static NSString *sm_status_accessibility_description(NSArray<SmStatusLayout *> *layouts) {
    BOOL anyDisplay = NO;
    for (SmStatusLayout *layout in layouts) {
        if (layout.display != nil) {
            anyDisplay = YES;
            break;
        }
    }
    if (!anyDisplay) {
        return nil;
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:layouts.count];
    for (SmStatusLayout *layout in layouts) {
        if (layout.display != nil) {
            [parts addObject:[NSString stringWithFormat:@"workspace %@ on %@",
                              layout.workspace, layout.display]];
        } else {
            [parts addObject:[NSString stringWithFormat:@"workspace %@", layout.workspace]];
        }
    }
    NSString *spoken = [parts componentsJoinedByString:@", "];
    if (spoken.length == 0) {
        return nil;
    }
    NSRange firstRange = [spoken rangeOfComposedCharacterSequenceAtIndex:0];
    NSString *first = [[spoken substringWithRange:firstRange] uppercaseString];
    return [first stringByAppendingString:[spoken substringFromIndex:NSMaxRange(firstRange)]];
}

static NSString *sm_status_format_numbers(NSArray<NSString *> *labels) {
    if (labels.count == 0) {
        return @"";
    }
    return [@" " stringByAppendingString:[labels componentsJoinedByString:@" \u00b7 "]];
}

static NSImage *sm_status_paused_image(void) {
    SmPausedGlyphGeometry g = sm_status_paused_geometry();
    NSImage *image = [NSImage imageWithSize:NSMakeSize(g.imageWidth, kSmStatusImageHeight)
                                    flipped:NO
                             drawingHandler:^BOOL(NSRect dstRect) {
        (void)dstRect;
        sm_status_draw_paused(g, NSColor.blackColor);
        return YES;
    }];
    image.template = YES;
    image.accessibilityDescription = kSmPausedA11y;
    return image;
}

static NSImage *sm_status_layout_image(NSArray<SmStatusLayout *> *layouts) {
    if (layouts.count == 0) {
        return nil;
    }
    NSArray<SmStatusLayout *> *copied = [layouts copy];
    NSArray<NSNumber *> *widths = sm_status_measure_labels(copied);
    CGFloat width = sm_status_layout_width(copied, widths);
    if (width <= 0.0) {
        return nil;
    }
    NSString *description = sm_status_accessibility_description(copied);
    NSImage *image = [NSImage imageWithSize:NSMakeSize(width, kSmStatusImageHeight)
                                    flipped:NO
                             drawingHandler:^BOOL(NSRect dstRect) {
        (void)dstRect;
        sm_status_draw_layouts(copied, widths, NSColor.blackColor, NO);
        return YES;
    }];
    image.template = YES;
    if (description != nil) {
        image.accessibilityDescription = description;
    }
    return image;
}

/* ------------------------------------------------------------------------- */
/* Menu helpers and workspace rows                                           */
/* ------------------------------------------------------------------------- */

static void sm_status_emit(uint8_t cmd, uint8_t ws_raw) {
    uint8_t payload[2] = { cmd, ws_raw };
    (void)sm_event_push((uint16_t)SM_EVENT_STATUS_ACTION, 0, payload, sizeof(payload), true);
}

static NSMenuItem *sm_status_plain_item(NSString *title) {
    return [[NSMenuItem alloc] initWithTitle:title action:NULL keyEquivalent:@""];
}

static NSMenuItem *sm_status_action_item(
    NSString *title,
    id target,
    SEL action,
    NSString *keyEquivalent
) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                  action:action
                                           keyEquivalent:keyEquivalent != nil ? keyEquivalent : @""];
    item.target = target;
    return item;
}

static NSAttributedString *sm_status_row_title_empty(NSString *label) {
    NSFont *font = [NSFont menuFontOfSize:0.0];
    NSDictionary *labelAttrs = @{ NSFontAttributeName: font };
    NSDictionary *emptyAttrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
    };
    NSMutableAttributedString *title = [[NSMutableAttributedString alloc]
        initWithString:[NSString stringWithFormat:@"%@   ", label]
            attributes:labelAttrs];
    NSAttributedString *empty = [[NSAttributedString alloc] initWithString:@"Empty"
                                                                attributes:emptyAttrs];
    [title appendAttributedString:empty];
    return title;
}

static NSAttributedString *sm_status_row_title_icons(
    NSString *label,
    NSArray<NSImage *> *icons
) {
    NSFont *font = [NSFont menuFontOfSize:0.0];
    NSDictionary *textAttrs = @{ NSFontAttributeName: font };
    NSMutableAttributedString *title = [[NSMutableAttributedString alloc]
        initWithString:[NSString stringWithFormat:@"%@   ", label]
            attributes:textAttrs];
    CGFloat y = (font.capHeight - kSmMenuIconSize) / 2.0;
    for (NSUInteger i = 0; i < icons.count; i++) {
        if (i > 0) {
            NSAttributedString *gap = [[NSAttributedString alloc] initWithString:@"\u2009"
                                                                      attributes:textAttrs];
            [title appendAttributedString:gap];
        }
        NSTextAttachment *attachment = [[NSTextAttachment alloc] init];
        attachment.image = icons[i];
        attachment.bounds = NSMakeRect(0.0, y, kSmMenuIconSize, kSmMenuIconSize);
        NSDictionary *iconAttrs = @{
            NSFontAttributeName: font,
            NSAttachmentAttributeName: attachment,
        };
        NSAttributedString *iconStr = [[NSAttributedString alloc]
            initWithString:kSmObjectReplacement
                attributes:iconAttrs];
        [title appendAttributedString:iconStr];
    }
    return title;
}

static NSArray<NSMenuItem *> *sm_status_build_workspace_items(
    NSArray<SmStatusMenuSection *> *sections,
    id target,
    SEL switchSelector
) {
    NSMutableArray<NSMenuItem *> *items = [[NSMutableArray alloc] init];
    BOOL headed = sections.count > 1;
    for (SmStatusMenuSection *section in sections) {
        if (headed) {
            if (@available(macOS 14.0, *)) {
                [items addObject:[NSMenuItem sectionHeaderWithTitle:section.display]];
            } else {
                NSMenuItem *header = sm_status_plain_item(section.display);
                header.enabled = NO;
                [items addObject:header];
            }
        }
        for (SmStatusMenuRow *row in section.rows) {
            NSMenuItem *item = sm_status_action_item(
                row.label,
                target,
                switchSelector,
                row.keyEquivalent
            );
            if (row.keyEquivalent.length > 0) {
                item.keyEquivalentModifierMask = NSEventModifierFlagOption;
            }
            item.tag = (NSInteger)row.wsRaw;
            if (row.current) {
                item.state = NSControlStateValueOn;
            }

            NSUInteger liveCount = 0;
            NSMutableArray<NSImage *> *icons =
                [NSMutableArray arrayWithCapacity:kSmMenuMaxIcons];
            NSMutableArray<NSString *> *names =
                [NSMutableArray arrayWithCapacity:row.pids.count];
            for (NSNumber *pidNum in row.pids) {
                pid_t pid = (pid_t)pidNum.intValue;
                if (pid <= 0) {
                    continue;
                }
                NSRunningApplication *app =
                    [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (app == nil) {
                    continue;
                }
                liveCount += 1;
                if (icons.count < kSmMenuMaxIcons) {
                    NSImage *icon = app.icon;
                    if (icon != nil) {
                        [icons addObject:icon];
                    }
                }
                NSString *name = app.localizedName;
                if (name.length > 0) {
                    [names addObject:name];
                }
            }

            if (liveCount == 0) {
                item.attributedTitle = sm_status_row_title_empty(row.label);
            } else if (icons.count > 0) {
                item.attributedTitle = sm_status_row_title_icons(row.label, icons);
            }
            if (names.count > 0) {
                item.toolTip = [names componentsJoinedByString:@", "];
            }
            [items addObject:item];
        }
    }
    if (items.count > 0) {
        [items addObject:[NSMenuItem separatorItem]];
    }
    return items;
}

static BOOL sm_status_opt_str_equal(NSString *a, NSString *b) {
    if (a == b) {
        return YES;
    }
    if (a == nil || b == nil) {
        return NO;
    }
    return [a isEqualToString:b];
}

/* ------------------------------------------------------------------------- */
/* Target & Controller                                                       */
/* ------------------------------------------------------------------------- */

@interface SmStatusTarget : NSObject
- (void)openSetup:(id)sender;
- (void)toggleAutomatic:(id)sender;
- (void)toggleHud:(id)sender;
- (void)openSettings:(id)sender;
- (void)openShortcuts:(id)sender;
- (void)checkForUpdates:(id)sender;
- (void)installUpdate:(id)sender;
- (void)toggleLaunchAtLogin:(id)sender;
- (void)switchWorkspace:(NSMenuItem *)sender;
- (void)quit:(id)sender;
@end

@implementation SmStatusTarget
- (void)openSetup:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_OPEN_SETUP, 0); }
- (void)toggleAutomatic:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_TOGGLE_AUTO, 0); }
- (void)toggleHud:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_TOGGLE_HUD, 0); }
- (void)openSettings:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_OPEN_SETTINGS, 0); }
- (void)openShortcuts:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_OPEN_SHORTCUTS, 0); }
- (void)checkForUpdates:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_CHECK_UPDATES, 0); }
- (void)installUpdate:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_INSTALL_UPDATE, 0); }
- (void)toggleLaunchAtLogin:(id)sender {
    (void)sender;
    sm_status_emit(SM_STATUS_CMD_TOGGLE_LOGIN, 0);
}
- (void)switchWorkspace:(NSMenuItem *)sender {
    NSInteger tag = sender.tag;
    if (tag >= 1 && tag <= (NSInteger)SM_WORKSPACE_MAX) {
        sm_status_emit(SM_STATUS_CMD_SWITCH_WORKSPACE, (uint8_t)tag);
    }
}
- (void)quit:(id)sender { (void)sender; sm_status_emit(SM_STATUS_CMD_QUIT, 0); }
@end

@interface SmStatusController : NSObject
- (BOOL)install;
- (void)applySnapshot:(SmStatusSnapshot *)snap;
- (void)cancelTracking;
@end

@implementation SmStatusController {
    NSStatusItem *_item;
    NSStatusBarButton *_button;
    NSMenu *_menu;
    SmStatusTarget *_target;

    NSMenuItem *_statusItem;
    NSMenuItem *_secureLineItem;
    NSMenuItem *_secureChangeItem;
    NSMenuItem *_setupItem;
    NSMenuItem *_setupSeparator;
    NSMenuItem *_automaticItem;
    NSMenuItem *_hudItem;
    NSMenuItem *_loginItem;
    NSMenuItem *_updateItem;

    NSArray<NSMenuItem *> *_workspaceItems;
    NSData *_lastVisualKey;
    NSData *_lastMenuKey;
    NSString *_lastStatusLine;
    NSString *_lastSecureInputLine;
    NSString *_lastUpdateVersion;
    BOOL _hasApplied;
    BOOL _lastAutomatic;
    BOOL _lastTrusted;
    BOOL _lastHudEnabled;
    uint8_t _lastLoginStatus;
}

- (BOOL)install {
    _target = [[SmStatusTarget alloc] init];
    _menu = [[NSMenu alloc] initWithTitle:@"Spaceman"];

    /* (1) Status line (disabled, hidden when empty). */
    _statusItem = sm_status_plain_item(@"Starting...");
    _statusItem.enabled = NO;
    _statusItem.hidden = YES;
    [_menu addItem:_statusItem];

    /* (2) Secure Input line (disabled, hidden) + (3) Change Shortcut Modifier. */
    _secureLineItem = sm_status_plain_item(@"");
    _secureLineItem.enabled = NO;
    _secureLineItem.hidden = YES;
    [_menu addItem:_secureLineItem];

    _secureChangeItem = sm_status_action_item(
        @"Change Shortcut Modifier\u2026",
        _target,
        @selector(openShortcuts:),
        @""
    );
    _secureChangeItem.hidden = YES;
    [_menu addItem:_secureChangeItem];

    /* (4) Separator. */
    [_menu addItem:[NSMenuItem separatorItem]];

    /* (5) Setup Tour (shown iff !trusted) + (6) Separator. */
    _setupItem = sm_status_action_item(
        @"Setup Tour\u2026",
        _target,
        @selector(openSetup:),
        @""
    );
    _setupItem.hidden = YES;
    [_menu addItem:_setupItem];

    _setupSeparator = [NSMenuItem separatorItem];
    _setupSeparator.hidden = YES;
    [_menu addItem:_setupSeparator];

    /* (7) Workspace rows are inserted dynamically immediately before (8). */

    /* (8) Pause / Resume Tiling. */
    _automaticItem = sm_status_action_item(
        @"Pause Tiling",
        _target,
        @selector(toggleAutomatic:),
        @""
    );
    [_menu addItem:_automaticItem];

    /* (9) Separator. */
    [_menu addItem:[NSMenuItem separatorItem]];

    /* (10) Workspace HUD. */
    _hudItem = sm_status_action_item(
        @"Workspace HUD",
        _target,
        @selector(toggleHud:),
        @""
    );
    _hudItem.state = NSControlStateValueOn;
    [_menu addItem:_hudItem];

    /* (11) Launch at Login. */
    _loginItem = sm_status_action_item(
        @"Launch at Login",
        _target,
        @selector(toggleLaunchAtLogin:),
        @""
    );
    [_menu addItem:_loginItem];

    /* (12) Separator. */
    [_menu addItem:[NSMenuItem separatorItem]];

    /* (13) Settings... (Cmd+,). */
    [_menu addItem:sm_status_action_item(
        @"Settings...",
        _target,
        @selector(openSettings:),
        @","
    )];

    /* (14) Check for Updates... / Install Spaceman {v} and Restart. */
    _updateItem = sm_status_action_item(
        kSmCheckForUpdatesTitle,
        _target,
        @selector(checkForUpdates:),
        @""
    );
    [_menu addItem:_updateItem];

    /* (15) Separator. */
    [_menu addItem:[NSMenuItem separatorItem]];

    /* (16) Quit Spaceman (Cmd+Q). */
    [_menu addItem:sm_status_action_item(
        @"Quit Spaceman",
        _target,
        @selector(quit:),
        @"q"
    )];

    _item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _button = _item.button;
    if (_item == nil || _button == nil) {
        _item = nil;
        _button = nil;
        return NO;
    }
    _item.menu = _menu;
    _workspaceItems = @[];
    return YES;
}

- (void)applySnapshot:(SmStatusSnapshot *)snap {
    if (_item.visible != snap.visible) {
        _item.visible = snap.visible;
    }

    NSString *effectiveStatus = snap.statusLine;
    if (!_hasApplied || !sm_status_opt_str_equal(_lastStatusLine, effectiveStatus)) {
        if (effectiveStatus != nil) {
            _statusItem.title = effectiveStatus;
            _statusItem.hidden = NO;
        } else {
            _statusItem.hidden = YES;
        }
        _lastStatusLine = [effectiveStatus copy];
    }

    if (!_hasApplied || !sm_status_opt_str_equal(_lastSecureInputLine, snap.secureInputLine)) {
        BOOL hasSecure = snap.secureInputLine != nil;
        if (hasSecure) {
            _secureLineItem.title = snap.secureInputLine;
        }
        _secureLineItem.hidden = !hasSecure;
        _secureChangeItem.hidden = !hasSecure;
        _button.toolTip = snap.secureInputLine;
        _lastSecureInputLine = [snap.secureInputLine copy];
    }

    if (!_hasApplied || _lastTrusted != snap.trusted) {
        _setupItem.hidden = snap.trusted;
        _setupSeparator.hidden = snap.trusted;
        _lastTrusted = snap.trusted;
    }

    if (!_hasApplied || _lastAutomatic != snap.automatic) {
        _automaticItem.title = snap.automatic ? @"Pause Tiling" : @"Resume Tiling";
        _lastAutomatic = snap.automatic;
    }

    if (!_hasApplied || _lastHudEnabled != snap.hudEnabled) {
        _hudItem.state = snap.hudEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        _lastHudEnabled = snap.hudEnabled;
    }

    if (!_hasApplied || _lastLoginStatus != snap.loginStatus) {
        if (snap.loginStatus == SM_LOGIN_ENABLED) {
            _loginItem.title = @"Launch at Login";
            _loginItem.state = NSControlStateValueOn;
        } else if (snap.loginStatus == SM_LOGIN_REQUIRES_APPROVAL) {
            _loginItem.title = @"Launch at Login (Approval Required...)";
            _loginItem.state = NSControlStateValueOff;
        } else {
            _loginItem.title = @"Launch at Login";
            _loginItem.state = NSControlStateValueOff;
        }
        _lastLoginStatus = snap.loginStatus;
    }

    if (!_hasApplied || !sm_status_opt_str_equal(_lastUpdateVersion, snap.updateVersion)) {
        if (snap.updateVersion != nil) {
            _updateItem.title = [NSString stringWithFormat:@"Install Spaceman %@ and Restart",
                                 snap.updateVersion];
            _updateItem.action = @selector(installUpdate:);
        } else {
            _updateItem.title = kSmCheckForUpdatesTitle;
            _updateItem.action = @selector(checkForUpdates:);
        }
        _lastUpdateVersion = [snap.updateVersion copy];
    }

    if (!_hasApplied || ![_lastMenuKey isEqualToData:snap.menuKey]) {
        if ([_menu indexOfItem:_automaticItem] >= 0) {
            for (NSMenuItem *old in _workspaceItems) {
                [_menu removeItem:old];
            }
            NSInteger start = [_menu indexOfItem:_automaticItem];
            NSArray<NSMenuItem *> *fresh = snap.sections.count > 0
                ? sm_status_build_workspace_items(snap.sections, _target, @selector(switchWorkspace:))
                : @[];
            for (NSUInteger i = 0; i < fresh.count; i++) {
                [_menu insertItem:fresh[i] atIndex:start + (NSInteger)i];
            }
            _workspaceItems = fresh;
            _lastMenuKey = snap.menuKey;
        }
    }

    if (!_hasApplied || ![_lastVisualKey isEqualToData:snap.visualKey]) {
        if (snap.contentKind == SM_STATUS_CONTENT_PAUSED) {
            _button.alphaValue = kSmPausedAlpha;
            _button.title = @"";
            _button.image = sm_status_paused_image();
        } else if (snap.contentKind == SM_STATUS_CONTENT_LAYOUTS) {
            _button.alphaValue = kSmActiveAlpha;
            _button.title = @"";
            _button.image = sm_status_layout_image(snap.layouts);
        } else {
            _button.alphaValue = kSmActiveAlpha;
            _button.image = nil;
            _button.font = sm_status_numbers_font();
            _button.title = sm_status_format_numbers(snap.numbers);
        }
        _lastVisualKey = snap.visualKey;
    }

    _hasApplied = YES;
}

- (void)cancelTracking {
    [_menu cancelTracking];
}

@end

static SmStatusController *g_status_controller = nil;

void sm_status_item_cancel_tracking(void) {
    if (sm_is_main_thread()) {
        [g_status_controller cancelTracking];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                [g_status_controller cancelTracking];
            }
        });
    }
}

int32_t spaceman_mac_status_item_apply(const uint8_t *payload, uint64_t payload_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (payload == NULL || payload_len < SM_WIRE_HEADER_SIZE) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmStatusSnapshot *snap = sm_status_decode(payload, (size_t)payload_len);
        if (snap == nil) {
            return SM_ERR_INVALID;
        }
        if (g_status_controller == nil) {
            SmStatusController *controller = [[SmStatusController alloc] init];
            if (![controller install]) {
                return SM_ERR_UNAVAILABLE;
            }
            g_status_controller = controller;
        }
        [g_status_controller applySnapshot:snap];
    }
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Offscreen headless preview (dark + light menu-bar strips)                 */
/* ------------------------------------------------------------------------- */

@interface SmStatusItemPreviewView : NSView
@property(nonatomic, strong) SmStatusSnapshot *snapshot;
@end

@implementation SmStatusItemPreviewView

- (void)drawStripInRect:(NSRect)strip dark:(BOOL)dark {
    NSColor *bg = dark
        ? [NSColor colorWithSRGBRed:0.11 green:0.12 blue:0.145 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.91 green:0.92 blue:0.94 alpha:1.0];
    NSColor *border = dark
        ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.12]
        : [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.12];
    NSColor *tagColor = dark
        ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.42]
        : [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.42];

    NSBezierPath *bar = [NSBezierPath bezierPathWithRoundedRect:strip xRadius:6.0 yRadius:6.0];
    [bg setFill];
    [bar fill];
    [border setStroke];
    bar.lineWidth = 1.0;
    [bar stroke];

    SmStatusSnapshot *snap = self.snapshot;
    CGFloat alpha = (snap.contentKind == SM_STATUS_CONTENT_PAUSED) ? kSmPausedAlpha : kSmActiveAlpha;
    NSColor *ink = dark
        ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.92 * alpha]
        : [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.88 * alpha];

    CGFloat contentW = 0.0;
    NSArray<NSNumber *> *widths = nil;
    NSString *numbersText = nil;
    NSDictionary *numbersAttrs = nil;
    if (!snap.visible) {
        numbersText = @"(hidden)";
        numbersAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: tagColor,
        };
        contentW = ceil([numbersText sizeWithAttributes:numbersAttrs].width);
    } else if (snap.contentKind == SM_STATUS_CONTENT_PAUSED) {
        contentW = sm_status_paused_geometry().imageWidth;
    } else if (snap.contentKind == SM_STATUS_CONTENT_LAYOUTS) {
        widths = sm_status_measure_labels(snap.layouts);
        contentW = sm_status_layout_width(snap.layouts, widths);
    } else {
        numbersText = sm_status_format_numbers(snap.numbers);
        numbersAttrs = @{
            NSFontAttributeName: sm_status_numbers_font(),
            NSForegroundColorAttributeName: ink,
        };
        contentW = ceil([numbersText sizeWithAttributes:numbersAttrs].width);
    }

    NSString *tag = dark ? @"DARK" : @"LIGHT";
    NSDictionary *tagAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:9.5 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: tagColor,
    };
    NSSize tagSize = [tag sizeWithAttributes:tagAttrs];
    if (strip.size.width >= contentW + tagSize.width * 2.0 + 36.0) {
        [tag drawAtPoint:NSMakePoint(
            strip.origin.x + 12.0,
            strip.origin.y + (strip.size.height - tagSize.height) / 2.0
        ) withAttributes:tagAttrs];
    }

    CGFloat drawX = round(strip.origin.x + (strip.size.width - contentW) / 2.0);
    CGFloat drawY = round(strip.origin.y + (strip.size.height - kSmStatusImageHeight) / 2.0);

    if (!snap.visible || snap.contentKind == SM_STATUS_CONTENT_NUMBERS) {
        if (numbersText.length > 0) {
            NSSize ts = [numbersText sizeWithAttributes:numbersAttrs];
            [numbersText drawAtPoint:NSMakePoint(
                drawX,
                strip.origin.y + (strip.size.height - ts.height) / 2.0
            ) withAttributes:numbersAttrs];
        }
        return;
    }

    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *tx = [NSAffineTransform transform];
    [tx translateXBy:drawX yBy:drawY];
    [tx concat];
    if (snap.contentKind == SM_STATUS_CONTENT_PAUSED) {
        sm_status_draw_paused(sm_status_paused_geometry(), ink);
    } else {
        sm_status_draw_layouts(snap.layouts, widths, ink, YES);
    }
    [NSGraphicsContext restoreGraphicsState];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGFloat padX = MIN(16.0, bounds.size.width * 0.06);
    CGFloat gap = 12.0;
    CGFloat stripH = MIN(30.0, MAX(22.0, floor((bounds.size.height - 32.0 - gap) / 2.0)));
    CGFloat stripW = MAX(40.0, bounds.size.width - padX * 2.0);

    NSString *caption = nil;
    if (self.snapshot.secureInputLine.length > 0) {
        caption = self.snapshot.secureInputLine;
    } else if (self.snapshot.statusLine.length > 0) {
        caption = self.snapshot.statusLine;
    } else if (self.snapshot.contentKind == SM_STATUS_CONTENT_LAYOUTS) {
        caption = sm_status_accessibility_description(self.snapshot.layouts);
    } else if (self.snapshot.contentKind == SM_STATUS_CONTENT_PAUSED) {
        caption = kSmPausedA11y;
    }

    CGFloat captionH = (caption.length > 0 && bounds.size.height >= stripH * 2.0 + gap + 36.0)
        ? 18.0
        : 0.0;
    CGFloat groupH = stripH * 2.0 + gap + (captionH > 0.0 ? captionH + 8.0 : 0.0);
    CGFloat baseY = round((bounds.size.height - groupH) / 2.0);

    if (captionH > 0.0) {
        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.alignment = NSTextAlignmentCenter;
        para.lineBreakMode = NSLineBreakByTruncatingTail;
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.55],
            NSParagraphStyleAttributeName: para,
        };
        [caption drawInRect:NSMakeRect(padX, baseY, stripW, captionH) withAttributes:attrs];
        baseY += captionH + 8.0;
    }

    NSRect lightStrip = NSMakeRect(padX, baseY, stripW, stripH);
    NSRect darkStrip = NSMakeRect(padX, baseY + stripH + gap, stripW, stripH);
    [self drawStripInRect:darkStrip dark:YES];
    [self drawStripInRect:lightStrip dark:NO];
}

@end

NSView *sm_preview_build_status_item(const uint8_t *payload, size_t len, CGSize size) {
    if (size.width <= 0.0 || size.height <= 0.0) {
        return nil;
    }
    SmStatusSnapshot *snap = sm_status_decode(payload, len);
    if (snap == nil) {
        return nil;
    }
    SmStatusItemPreviewView *view = [[SmStatusItemPreviewView alloc]
        initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    view.snapshot = snap;
    return view;
}

SM_TEST_HOOK int32_t spaceman_mac_test_status_decode(
    const uint8_t *payload, uint64_t payload_len,
    uint32_t *out_counts, uint64_t out_cap
) {
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    if (out_counts != NULL && out_cap < 9u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        SmStatusSnapshot *snap = sm_status_decode(payload, (size_t)payload_len);
        if (snap == nil) {
            return SM_ERR_INVALID;
        }
        if (out_counts != NULL) {
            uint32_t flags = 0u;
            if (snap.visible) { flags |= 1u << 0; }
            if (snap.automatic) { flags |= 1u << 1; }
            if (snap.hudEnabled) { flags |= 1u << 2; }
            if (snap.trusted) { flags |= 1u << 3; }
            if (snap.statusLine != nil) { flags |= 1u << 4; }
            if (snap.secureInputLine != nil) { flags |= 1u << 5; }
            if (snap.updateVersion != nil) { flags |= 1u << 6; }
            uint32_t totalTiles = 0u;
            for (SmStatusLayout *layout in snap.layouts) {
                totalTiles += (uint32_t)layout.tiles.count;
            }
            uint32_t totalRows = 0u;
            uint32_t totalPids = 0u;
            for (SmStatusMenuSection *section in snap.sections) {
                totalRows += (uint32_t)section.rows.count;
                for (SmStatusMenuRow *row in section.rows) {
                    totalPids += (uint32_t)row.pids.count;
                }
            }
            out_counts[0] = flags;
            out_counts[1] = (uint32_t)snap.loginStatus;
            out_counts[2] = (uint32_t)snap.contentKind;
            out_counts[3] = (uint32_t)snap.numbers.count;
            out_counts[4] = (uint32_t)snap.layouts.count;
            out_counts[5] = totalTiles;
            out_counts[6] = (uint32_t)snap.sections.count;
            out_counts[7] = totalRows;
            out_counts[8] = totalPids;
        }
        return SM_OK;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_status_label_widths(
    uint32_t *out_info, uint64_t out_cap
) {
    if (![NSThread isMainThread]) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_info == NULL) {
        return SM_ERR_INVALID;
    }
    if (out_cap < 6u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        NSDictionary *labelAttrs = @{ NSFontAttributeName: sm_status_label_font() };
        NSDictionary *numbersAttrs = @{ NSFontAttributeName: sm_status_numbers_font() };
        NSArray<NSString *> *samples = @[
            @"A", @"S", @"D", @"F", @"G", @"I", @"W",
            @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9",
        ];

        NSSize firstLabel = [samples[0] sizeWithAttributes:labelAttrs];
        CGFloat labelW = ceil(firstLabel.width);
        CGFloat numbersW = ceil([samples[0] sizeWithAttributes:numbersAttrs].width);
        BOOL labelEqual = labelW > 0.0;
        BOOL numbersEqual = numbersW > 0.0;
        for (NSString *s in samples) {
            if (ceil([s sizeWithAttributes:labelAttrs].width) != labelW) {
                labelEqual = NO;
            }
            if (ceil([s sizeWithAttributes:numbersAttrs].width) != numbersW) {
                numbersEqual = NO;
            }
        }

        CGFloat labelTenW = ceil([@"10" sizeWithAttributes:labelAttrs].width);
        CGFloat numbersTenW = ceil([@"10" sizeWithAttributes:numbersAttrs].width);
        BOOL tenWider = (labelTenW > labelW) && (numbersTenW > numbersW);

        NSArray<NSString *> *layoutSamples = @[ @"A", @"F", @"G", @"W", @"I" ];
        CGFloat expectedLayoutW = -1.0;
        BOOL layoutEqual = YES;
        for (NSString *s in layoutSamples) {
            SmStatusLayout *layout = [[SmStatusLayout alloc] init];
            layout.workspace = s;
            layout.portrait = NO;
            NSArray<SmStatusLayout *> *one = @[ layout ];
            NSArray<NSNumber *> *widths = sm_status_measure_labels(one);
            CGFloat w = sm_status_layout_width(one, widths);
            if (expectedLayoutW < 0.0) {
                expectedLayoutW = w;
            } else if (fabs(w - expectedLayoutW) > 1e-6) {
                layoutEqual = NO;
            }
        }

        uint32_t bits = 0u;
        if (labelEqual) {
            bits |= 1u;
        }
        if (numbersEqual) {
            bits |= 2u;
        }
        if (tenWider) {
            bits |= 4u;
        }
        if (layoutEqual && expectedLayoutW > 0.0) {
            bits |= 8u;
        }

        out_info[0] = bits;
        out_info[1] = (uint32_t)llround(labelW);
        out_info[2] = (uint32_t)llround(labelTenW);
        out_info[3] = (uint32_t)llround(numbersW);
        out_info[4] = (uint32_t)llround(numbersTenW);
        out_info[5] = (uint32_t)llround(firstLabel.height * 100.0);
        return SM_OK;
    }
}
