/* Non-activating, click-through Ghost Slots launch-reservation overlay.
 * Mirrors oracle `agent/src/ghost_overlay.rs`, `ghost_overlay/look.rs`, and
 * `ghost_overlay/card.rs`.
 *
 * One lightweight borderless `NSPanel` per active slot at `SM_LAYER_GHOST` (-1,
 * strictly below normal and floating app windows), sized to the slot's AppKit
 * screen frame (never full-screen). Every panel is layer-hosted with
 * `NSViewLayerContentsRedrawNever` (zero full-slot `drawRect:` bitmap) and is
 * released via `sm_overlay_panel_release` once hidden, expired, or when its
 * display disconnects.
 *
 * Visual contract: a single continuous recessed squircle rim (`cornerRadius = 12`,
 * `kCACornerCurveContinuous`), subtle recessed dark/light gradient fill, centered
 * app icon + title-free app display name + muted "Launching..." status with a
 * softly breathing dot (static under Reduce Motion). No inset brackets, no dotted
 * strips, and no corner dismiss badge. Zero window titles or `AXDocument` paths.
 */
#include "internal.h"
#include "overlay_panel.h"
#include "overlay_draw.h"
#include "spaceman_mac_test.h"

#import <QuartzCore/QuartzCore.h>
#include <math.h>

static const uint32_t kSmGhostMaxDisplays = SM_OVERLAY_POOL;
static const uint32_t kSmGhostMaxSlots = 32u;

static const CGFloat kSmGhostRadius = 12.0;
static const CGFloat kSmGhostRimWidth = 1.0;
static const CGFloat kSmGhostInsetShadeHeight = 12.0;
static const CGFloat kSmGhostStatusDotSize = 5.0;
static const CGFloat kSmGhostStatusGap = 6.0;

static const double kSmGhostEnterSec = 0.14;
static const double kSmGhostLeaveFadeSec = 0.110;
static const double kSmGhostTravelSec = 0.20;
static const double kSmGhostRestScale = 0.985;

static const CFTimeInterval kSmGhostBreatheHalfSec = 1.2; /* 2.4 s full cycle */
static const float kSmGhostBreatheHigh = 0.92f;
static const float kSmGhostBreatheLow = 0.30f;
static const float kSmGhostDotStaticAlpha = 0.68f;
static const float kSmGhostDotPreviewAlpha = 0.85f;

static NSString *const kSmGhostBreatheAnimKey = @"sm_ghost_breathe";

/* ------------------------------------------------------------------------- */
/* Palette (OKLCH HUE = 255.0 converted to sRGB, matching oracle `look.rs`)  */
/* ------------------------------------------------------------------------- */

typedef struct SmGhostPalette {
    BOOL dark;
    uint32_t text_hex;
    uint32_t quiet_hex;
    uint32_t faint_hex;
    uint32_t well_top_hex;
    CGFloat well_top_alpha;
    uint32_t well_bottom_hex;
    CGFloat well_bottom_alpha;
    uint32_t lip_top_hex;
    CGFloat lip_top_alpha;
    uint32_t lip_bottom_hex;
    CGFloat lip_bottom_alpha;
    uint32_t inset_shadow_hex;
    CGFloat inset_shadow_alpha;
    float icon_opacity;
    uint32_t status_dot_hex;
    uint32_t fallback_top_hex;
    uint32_t fallback_bottom_hex;
    uint32_t fallback_rim_hex;
    CGFloat fallback_rim_alpha;
} SmGhostPalette;

static SmGhostPalette sm_ghost_palette(BOOL dark) {
    if (dark) {
        SmGhostPalette p = {
            .dark = YES,
            .text_hex = 0xe4e6e9u,
            .quiet_hex = 0xc1c4c9u,
            .faint_hex = 0x898c92u,
            .well_top_hex = 0x05070au,
            .well_top_alpha = 0.62,
            .well_bottom_hex = 0x0a0c10u,
            .well_bottom_alpha = 0.48,
            .lip_top_hex = 0xc7cbd0u,
            .lip_top_alpha = 0.11,
            .lip_bottom_hex = 0xd5d8dbu,
            .lip_bottom_alpha = 0.18,
            .inset_shadow_hex = 0x000000u,
            .inset_shadow_alpha = 0.24, /* approximates 2 pt / 10 pt inset shadow at 0.42 */
            .icon_opacity = 0.72f,
            .status_dot_hex = 0xa7abb1u,
            .fallback_top_hex = 0x22262bu,
            .fallback_bottom_hex = 0x14171bu,
            .fallback_rim_hex = 0xffffffu,
            .fallback_rim_alpha = 0.14,
        };
        return p;
    }
    SmGhostPalette p = {
        .dark = NO,
        .text_hex = 0x1a1d22u,
        .quiet_hex = 0x373b40u,
        .faint_hex = 0x5d6166u,
        .well_top_hex = 0xb6bdc5u,
        .well_top_alpha = 0.42,
        .well_bottom_hex = 0xc7cdd3u,
        .well_bottom_alpha = 0.30,
        .lip_top_hex = 0x171b20u,
        .lip_top_alpha = 0.14,
        .lip_bottom_hex = 0xffffffu,
        .lip_bottom_alpha = 0.76,
        .inset_shadow_hex = 0x12161bu,
        .inset_shadow_alpha = 0.08, /* approximates 2 pt / 10 pt inset shadow at 0.11 */
        .icon_opacity = 0.78f,
        .status_dot_hex = 0x4e5359u,
        .fallback_top_hex = 0xeaedf2u,
        .fallback_bottom_hex = 0xd5dae0u,
        .fallback_rim_hex = 0x13161bu,
        .fallback_rim_alpha = 0.12,
    };
    return p;
}

static NSColor *sm_ghost_color(uint32_t hex, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:(CGFloat)((hex >> 16) & 0xffu) / 255.0
                               green:(CGFloat)((hex >> 8) & 0xffu) / 255.0
                                blue:(CGFloat)(hex & 0xffu) / 255.0
                               alpha:alpha];
}

static BOOL sm_ghost_is_dark(NSAppearance *appearance) {
    if (appearance == nil) {
        return YES;
    }
    NSAppearanceName match = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua,
        NSAppearanceNameAqua,
    ]];
    return match == nil || [match isEqualToString:NSAppearanceNameDarkAqua];
}

static NSDictionary<NSString *, id<CAAction>> *sm_ghost_no_actions(void) {
    static NSDictionary<NSString *, id<CAAction>> *actions = nil;
    if (actions == nil) {
        id nullObj = NSNull.null;
        actions = @{
            @"position": nullObj,
            @"bounds": nullObj,
            @"frame": nullObj,
            @"opacity": nullObj,
            @"transform": nullObj,
            @"cornerRadius": nullObj,
            @"backgroundColor": nullObj,
            @"borderColor": nullObj,
            @"borderWidth": nullObj,
            @"colors": nullObj,
            @"contents": nullObj,
            @"hidden": nullObj,
        };
    }
    return actions;
}

/* ------------------------------------------------------------------------- */
/* Responsive SlotTier & title-free display name (oracle `ghost_overlay.rs`) */
/* ------------------------------------------------------------------------- */

typedef enum SmGhostTier {
    SmGhostTierHero = 0,
    SmGhostTierRegular = 1,
    SmGhostTierCompact = 2,
    SmGhostTierMicro = 3,
} SmGhostTier;

static SmGhostTier sm_ghost_tier_classify(CGFloat width, CGFloat height) {
    if (width >= 720.0 && height >= 480.0) {
        return SmGhostTierHero;
    }
    if (width >= 210.0 && height >= 175.0) {
        return SmGhostTierRegular;
    }
    if (width >= 112.0 && height >= 96.0) {
        return SmGhostTierCompact;
    }
    return SmGhostTierMicro;
}

static CGFloat sm_ghost_tier_icon_size(SmGhostTier tier, CGFloat width, CGFloat height) {
    CGFloat shortSide = MIN(width, height);
    switch (tier) {
        case SmGhostTierHero:
            return 64.0;
        case SmGhostTierRegular:
            return shortSide >= 330.0 ? 48.0 : 40.0;
        case SmGhostTierCompact:
            return 28.0;
        case SmGhostTierMicro: {
            CGFloat scaled = shortSide * 0.44;
            if (scaled < 16.0) {
                return 16.0;
            }
            if (scaled > 24.0) {
                return 24.0;
            }
            return scaled;
        }
    }
    return 24.0;
}

static BOOL sm_ghost_tier_shows_title(SmGhostTier tier) {
    return tier != SmGhostTierMicro;
}

static BOOL sm_ghost_tier_shows_status(SmGhostTier tier) {
    return tier == SmGhostTierHero || tier == SmGhostTierRegular;
}

static NSString *sm_ghost_friendly_fallback(NSString *bundleId) {
    if ([bundleId isEqualToString:@"com.apple.Notes"]) { return @"Notes"; }
    if ([bundleId isEqualToString:@"com.brave.Browser"]) { return @"Brave"; }
    if ([bundleId isEqualToString:@"com.tinyspeck.slackmacgap"]) { return @"Slack"; }
    if ([bundleId isEqualToString:@"com.mitchellh.ghostty"]) { return @"Ghostty"; }
    if ([bundleId isEqualToString:@"com.apple.MobileSMS"]) { return @"Messages"; }
    if ([bundleId isEqualToString:@"com.apple.Safari"]) { return @"Safari"; }
    if ([bundleId isEqualToString:@"com.apple.Terminal"]) { return @"Terminal"; }
    if ([bundleId isEqualToString:@"com.apple.mail"]) { return @"Mail"; }
    if ([bundleId isEqualToString:@"com.apple.iCal"]) { return @"Calendar"; }
    if ([bundleId isEqualToString:@"com.apple.finder"]) { return @"Finder"; }
    NSString *fallback = sm_icon_fallback_name(bundleId);
    return fallback.length > 0 ? fallback : @"App";
}

static NSString *sm_ghost_display_name(NSString *bundleId) {
    if (bundleId.length == 0) {
        return @"App";
    }
    NSString *resolved = sm_icon_app_name(bundleId);
    if ([resolved isEqualToString:@"Brave Browser"]) {
        return @"Brave";
    }
    NSString *rawFallback = sm_icon_fallback_name(bundleId);
    if (resolved.length > 0 && (rawFallback == nil || ![resolved isEqualToString:rawFallback])) {
        return resolved;
    }
    return sm_ghost_friendly_fallback(bundleId);
}

static NSString *sm_ghost_initial(NSString *name) {
    if (name.length == 0) {
        return @"A";
    }
    NSRange first = [name rangeOfComposedCharacterSequenceAtIndex:0];
    return [name substringWithRange:first];
}

static bool sm_ghost_rect_equal(SmRect a, SmRect b) {
    return a.x == b.x && a.y == b.y && a.width == b.width && a.height == b.height;
}

/* ------------------------------------------------------------------------- */
/* SMW1 wire model and strict decoder (`SM_WIRE_GHOST_OVERLAY`)              */
/* ------------------------------------------------------------------------- */

@interface SmGhostSlotModel : NSObject
@property(nonatomic, assign) uint64_t key;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, assign) SmRect frame;
@property(nonatomic, assign) BOOL single;
@end

@implementation SmGhostSlotModel
@end

@interface SmGhostDisplayModel : NSObject
@property(nonatomic, copy) NSData *displayIdBytes;
@property(nonatomic, assign) SmRect screen;
@property(nonatomic, assign) uint8_t workspace;
@property(nonatomic, strong) NSArray<SmGhostSlotModel *> *slots;
@end

@implementation SmGhostDisplayModel
@end

@interface SmGhostPayload : NSObject
@property(nonatomic, assign) BOOL reduced;
@property(nonatomic, strong) NSArray<SmGhostDisplayModel *> *displays;
@property(nonatomic, assign) uint32_t totalSlots;
@property(nonatomic, assign) uint32_t singleSlots;
@end

@implementation SmGhostPayload
@end

static SmGhostPayload *sm_ghost_decode(const uint8_t *data, size_t len) {
    if (data == NULL && len > 0) {
        return nil;
    }
    SmReader r;
    sm_reader_init(&r, data, len);
    if (!sm_read_header(&r, (uint16_t)SM_WIRE_GHOST_OVERLAY)) {
        return nil;
    }
    bool ok = true;
    uint8_t reduced = sm_read_u8_ok(&r, &ok);
    uint8_t displayCount = sm_read_u8_ok(&r, &ok);
    if (!ok || reduced > 1u || (uint32_t)displayCount > kSmGhostMaxDisplays) {
        return nil;
    }

    NSMutableArray<SmGhostDisplayModel *> *displays =
        [[NSMutableArray alloc] initWithCapacity:displayCount];
    uint32_t totalSlots = 0u;
    uint32_t singleSlots = 0u;

    for (uint32_t i = 0; i < (uint32_t)displayCount; i++) {
        const uint8_t *idPtr = NULL;
        uint32_t idLen = 0u;
        if (!sm_read_str(&r, &idPtr, &idLen)) {
            return nil;
        }
        if (idLen > 0u) {
            NSString *check = [[NSString alloc] initWithBytes:idPtr
                                                       length:idLen
                                                     encoding:NSUTF8StringEncoding];
            if (check == nil) {
                return nil;
            }
        }
        SmRect screen = sm_read_rect_ok(&r, &ok);
        uint8_t workspace = sm_read_u8_ok(&r, &ok);
        uint8_t slotCount = sm_read_u8_ok(&r, &ok);
        if (!ok || workspace > SM_WORKSPACE_MAX || (uint32_t)slotCount > kSmGhostMaxSlots) {
            return nil;
        }

        NSMutableArray<SmGhostSlotModel *> *slots =
            [[NSMutableArray alloc] initWithCapacity:slotCount];
        for (uint32_t j = 0; j < (uint32_t)slotCount; j++) {
            uint64_t key = sm_read_u64_ok(&r, &ok);
            NSString *bundleId = sm_read_nsstring_ok(&r, &ok);
            SmRect frame = sm_read_rect_ok(&r, &ok);
            uint8_t single = sm_read_u8_ok(&r, &ok);
            if (!ok || single > 1u) {
                return nil;
            }
            SmGhostSlotModel *slot = [[SmGhostSlotModel alloc] init];
            slot.key = key;
            slot.bundleId = bundleId;
            slot.frame = frame;
            slot.single = (single != 0u);
            [slots addObject:slot];
            totalSlots++;
            if (slot.single) {
                singleSlots++;
            }
        }

        SmGhostDisplayModel *display = [[SmGhostDisplayModel alloc] init];
        display.displayIdBytes = idLen > 0u ? [NSData dataWithBytes:idPtr length:idLen] : [NSData data];
        display.screen = screen;
        display.workspace = workspace;
        display.slots = slots;
        [displays addObject:display];
    }

    if (!ok || sm_reader_remaining(&r) != 0) {
        return nil;
    }

    SmGhostPayload *payload = [[SmGhostPayload alloc] init];
    payload.reduced = (reduced != 0u);
    payload.displays = displays;
    payload.totalSlots = totalSlots;
    payload.singleSlots = singleSlots;
    return payload;
}

/* ------------------------------------------------------------------------- */
/* Layer-only Ghost Slot view (zero full-slot `drawRect:` bitmap)            */
/* ------------------------------------------------------------------------- */

@interface SmGhostSlotView : NSView
- (void)configureBundleId:(NSString *)bundleId
                   single:(BOOL)single
                     dark:(BOOL)dark
             reduceMotion:(BOOL)reduceMotion
           animateBreathe:(BOOL)animateBreathe
                    scale:(CGFloat)scale;
- (void)setCardScale:(CGFloat)cardScale;
- (void)setContentsScale:(CGFloat)scale;
- (void)setDark:(BOOL)dark;
- (void)setPinnedAppearance:(BOOL)pinned;
- (void)updateLayoutForSize:(CGSize)size;
@end

@implementation SmGhostSlotView {
    CALayer *_cardLayer;
    CAGradientLayer *_wellLayer;
    CAGradientLayer *_insetShadeLayer;
    CAGradientLayer *_rimLayer;
    CALayer *_rimMaskLayer;

    CALayer *_iconLayer;
    CAGradientLayer *_fallbackLayer;
    CATextLayer *_fallbackInitialLayer;
    CATextLayer *_nameLayer;
    CALayer *_statusDotLayer;
    CATextLayer *_statusTextLayer;

    NSString *_bundleId;
    NSString *_displayName;
    BOOL _single;
    BOOL _dark;
    BOOL _pinnedAppearance;
    BOOL _reduceMotion;
    BOOL _animateBreathe;
    CGFloat _scale;
    CGFloat _cardScale;
    CGFloat _loadedIconPx;
    BOOL _hasRealIcon;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self == nil) {
        return nil;
    }
    _dark = YES;
    _scale = 2.0;
    _cardScale = 1.0;
    _bundleId = @"";
    _displayName = @"App";

    NSDictionary<NSString *, id<CAAction>> *noActions = sm_ghost_no_actions();

    CALayer *root = [CALayer layer];
    root.backgroundColor = NSColor.clearColor.CGColor;
    root.actions = noActions;
    self.layer = root;
    self.wantsLayer = YES;
    self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    self.accessibilityElement = NO;

    _cardLayer = [CALayer layer];
    _cardLayer.cornerRadius = kSmGhostRadius;
    _cardLayer.cornerCurve = kCACornerCurveContinuous;
    _cardLayer.masksToBounds = YES;
    _cardLayer.backgroundColor = NSColor.clearColor.CGColor;
    _cardLayer.actions = noActions;
    [root addSublayer:_cardLayer];

    _wellLayer = [CAGradientLayer layer];
    _wellLayer.startPoint = CGPointMake(0.5, 1.0);
    _wellLayer.endPoint = CGPointMake(0.5, 0.0);
    _wellLayer.cornerRadius = kSmGhostRadius;
    _wellLayer.cornerCurve = kCACornerCurveContinuous;
    _wellLayer.actions = noActions;
    [_cardLayer addSublayer:_wellLayer];

    _insetShadeLayer = [CAGradientLayer layer];
    _insetShadeLayer.startPoint = CGPointMake(0.5, 1.0);
    _insetShadeLayer.endPoint = CGPointMake(0.5, 0.0);
    _insetShadeLayer.actions = noActions;
    [_cardLayer addSublayer:_insetShadeLayer];

    _iconLayer = [CALayer layer];
    _iconLayer.contentsGravity = kCAGravityResizeAspect;
    _iconLayer.magnificationFilter = kCAFilterLinear;
    _iconLayer.minificationFilter = kCAFilterTrilinear;
    _iconLayer.actions = noActions;
    [_cardLayer addSublayer:_iconLayer];

    _fallbackLayer = [CAGradientLayer layer];
    _fallbackLayer.startPoint = CGPointMake(0.5, 1.0);
    _fallbackLayer.endPoint = CGPointMake(0.5, 0.0);
    _fallbackLayer.cornerCurve = kCACornerCurveContinuous;
    _fallbackLayer.borderWidth = 1.0;
    _fallbackLayer.hidden = YES;
    _fallbackLayer.actions = noActions;
    [_cardLayer addSublayer:_fallbackLayer];

    _fallbackInitialLayer = [CATextLayer layer];
    _fallbackInitialLayer.alignmentMode = kCAAlignmentCenter;
    _fallbackInitialLayer.wrapped = NO;
    _fallbackInitialLayer.actions = noActions;
    [_fallbackLayer addSublayer:_fallbackInitialLayer];

    _nameLayer = [CATextLayer layer];
    _nameLayer.alignmentMode = kCAAlignmentCenter;
    _nameLayer.truncationMode = kCATruncationEnd;
    _nameLayer.wrapped = NO;
    _nameLayer.actions = noActions;
    [_cardLayer addSublayer:_nameLayer];

    _statusDotLayer = [CALayer layer];
    _statusDotLayer.cornerRadius = kSmGhostStatusDotSize * 0.5;
    _statusDotLayer.actions = noActions;
    [_cardLayer addSublayer:_statusDotLayer];

    _statusTextLayer = [CATextLayer layer];
    _statusTextLayer.alignmentMode = kCAAlignmentLeft;
    _statusTextLayer.truncationMode = kCATruncationEnd;
    _statusTextLayer.wrapped = NO;
    _statusTextLayer.actions = noActions;
    [_cardLayer addSublayer:_statusTextLayer];

    /* Single continuous squircle rim with a vertical recessed catchlight gradient. */
    _rimLayer = [CAGradientLayer layer];
    _rimLayer.startPoint = CGPointMake(0.5, 1.0);
    _rimLayer.endPoint = CGPointMake(0.5, 0.0);
    _rimLayer.actions = noActions;

    _rimMaskLayer = [CALayer layer];
    _rimMaskLayer.cornerRadius = kSmGhostRadius;
    _rimMaskLayer.cornerCurve = kCACornerCurveContinuous;
    _rimMaskLayer.borderWidth = kSmGhostRimWidth;
    _rimMaskLayer.borderColor = NSColor.blackColor.CGColor;
    _rimMaskLayer.backgroundColor = NSColor.clearColor.CGColor;
    _rimMaskLayer.actions = noActions;
    _rimLayer.mask = _rimMaskLayer;
    [_cardLayer addSublayer:_rimLayer];

    return self;
}

- (void)setPinnedAppearance:(BOOL)pinned {
    _pinnedAppearance = pinned;
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (_pinnedAppearance) {
        return;
    }
    BOOL nextDark = sm_ghost_is_dark(self.effectiveAppearance);
    if (nextDark != _dark) {
        [self setDark:nextDark];
    }
}

- (void)setDark:(BOOL)dark {
    _dark = dark;
    [self applyPalette];
    [self updateLayoutForSize:self.bounds.size];
}

- (void)setContentsScale:(CGFloat)scale {
    CGFloat clamped = MAX(1.0, scale);
    if (fabs(clamped - _scale) < 0.01) {
        return;
    }
    _scale = clamped;
    [self applyScale];
    [self updateLayoutForSize:self.bounds.size];
}

- (void)applyScale {
    self.layer.contentsScale = _scale;
    _cardLayer.contentsScale = _scale;
    _wellLayer.contentsScale = _scale;
    _insetShadeLayer.contentsScale = _scale;
    _rimLayer.contentsScale = _scale;
    _rimMaskLayer.contentsScale = _scale;
    _iconLayer.contentsScale = _scale;
    _fallbackLayer.contentsScale = _scale;
    _fallbackInitialLayer.contentsScale = _scale;
    _nameLayer.contentsScale = _scale;
    _statusDotLayer.contentsScale = _scale;
    _statusTextLayer.contentsScale = _scale;
}

- (void)applyPalette {
    SmGhostPalette pal = sm_ghost_palette(_dark);
    _wellLayer.colors = @[
        (__bridge id)sm_ghost_color(pal.well_top_hex, pal.well_top_alpha).CGColor,
        (__bridge id)sm_ghost_color(pal.well_bottom_hex, pal.well_bottom_alpha).CGColor,
    ];
    _insetShadeLayer.colors = @[
        (__bridge id)sm_ghost_color(pal.inset_shadow_hex, pal.inset_shadow_alpha).CGColor,
        (__bridge id)sm_ghost_color(pal.inset_shadow_hex, 0.0).CGColor,
    ];
    _rimLayer.colors = @[
        (__bridge id)sm_ghost_color(pal.lip_top_hex, pal.lip_top_alpha).CGColor,
        (__bridge id)sm_ghost_color(pal.lip_bottom_hex, pal.lip_bottom_alpha).CGColor,
    ];
    _iconLayer.opacity = pal.icon_opacity;
    _fallbackLayer.opacity = pal.icon_opacity;
    _fallbackLayer.colors = @[
        (__bridge id)sm_ghost_color(pal.fallback_top_hex, 1.0).CGColor,
        (__bridge id)sm_ghost_color(pal.fallback_bottom_hex, 1.0).CGColor,
    ];
    _fallbackLayer.borderColor =
        sm_ghost_color(pal.fallback_rim_hex, pal.fallback_rim_alpha).CGColor;
    _statusDotLayer.backgroundColor = sm_ghost_color(pal.status_dot_hex, 1.0).CGColor;
}

- (void)syncBreatheAnimation:(BOOL)statusVisible {
    if (!statusVisible || _reduceMotion || !_animateBreathe) {
        [_statusDotLayer removeAnimationForKey:kSmGhostBreatheAnimKey];
        _statusDotLayer.opacity = _reduceMotion ? kSmGhostDotStaticAlpha : kSmGhostDotPreviewAlpha;
        return;
    }
    if ([_statusDotLayer animationForKey:kSmGhostBreatheAnimKey] != nil) {
        return;
    }
    _statusDotLayer.opacity = kSmGhostBreatheHigh;
    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    anim.fromValue = @(kSmGhostBreatheHigh);
    anim.toValue = @(kSmGhostBreatheLow);
    anim.duration = kSmGhostBreatheHalfSec;
    anim.autoreverses = YES;
    anim.repeatCount = HUGE_VALF;
    anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    anim.removedOnCompletion = NO;
    [_statusDotLayer addAnimation:anim forKey:kSmGhostBreatheAnimKey];
}

- (void)refreshIconForPointSize:(CGFloat)iconSize force:(BOOL)force {
    CGFloat wantPx = (iconSize * _scale) > 64.0 ? 256.0 : 64.0;
    if (!force && fabs(wantPx - _loadedIconPx) < 0.5) {
        return;
    }
    _loadedIconPx = wantPx;
    CGImageRef cg = NULL;
    if (_bundleId.length > 0) {
        NSImage *image = sm_icon_for_bundle(_bundleId, wantPx);
        if (image != nil) {
            NSRect proposed = NSMakeRect(0.0, 0.0, wantPx, wantPx);
            cg = [image CGImageForProposedRect:&proposed context:nil hints:nil];
        }
    }
    _hasRealIcon = (cg != NULL);
    _iconLayer.contents = _hasRealIcon ? (__bridge id)cg : nil;
    _iconLayer.hidden = !_hasRealIcon;
    _fallbackLayer.hidden = _hasRealIcon;
}

- (void)configureBundleId:(NSString *)bundleId
                   single:(BOOL)single
                     dark:(BOOL)dark
             reduceMotion:(BOOL)reduceMotion
           animateBreathe:(BOOL)animateBreathe
                    scale:(CGFloat)scale {
    NSString *nextBundle = bundleId != nil ? bundleId : @"";
    BOOL bundleChanged = ![_bundleId isEqualToString:nextBundle];
    _bundleId = [nextBundle copy];
    if (bundleChanged || _displayName.length == 0) {
        _displayName = sm_ghost_display_name(_bundleId);
    }
    _single = single;
    _dark = dark;
    _reduceMotion = reduceMotion;
    _animateBreathe = animateBreathe;
    _scale = MAX(1.0, scale);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self applyScale];
    [self applyPalette];
    if (bundleChanged) {
        _loadedIconPx = 0.0;
    }
    [self updateLayoutForSize:self.bounds.size];
    [CATransaction commit];
}

- (void)setCardScale:(CGFloat)cardScale {
    _cardScale = cardScale;
    if (fabs(cardScale - 1.0) < 0.0005) {
        _cardLayer.transform = CATransform3DIdentity;
    } else {
        _cardLayer.transform = CATransform3DMakeScale(cardScale, cardScale, 1.0);
    }
}

- (void)layout {
    [super layout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self updateLayoutForSize:self.bounds.size];
    [CATransaction commit];
}

- (void)updateLayoutForSize:(CGSize)size {
    CGFloat w = MAX(0.0, size.width);
    CGFloat h = MAX(0.0, size.height);
    if (w <= 0.0 || h <= 0.0) {
        _cardLayer.hidden = YES;
        [self syncBreatheAnimation:NO];
        return;
    }
    _cardLayer.hidden = NO;

    CGFloat radius = MIN(kSmGhostRadius, MIN(w, h) * 0.5);
    _cardLayer.bounds = CGRectMake(0.0, 0.0, w, h);
    _cardLayer.position = CGPointMake(w * 0.5, h * 0.5);
    _cardLayer.cornerRadius = radius;
    [self setCardScale:_cardScale];

    CGRect full = CGRectMake(0.0, 0.0, w, h);
    _wellLayer.frame = full;
    _wellLayer.cornerRadius = radius;

    CGFloat shadeH = MIN(kSmGhostInsetShadeHeight, h * 0.5);
    _insetShadeLayer.frame = CGRectMake(0.0, h - shadeH, w, shadeH);

    _rimLayer.frame = full;
    _rimMaskLayer.frame = full;
    _rimMaskLayer.cornerRadius = radius;
    _rimMaskLayer.borderWidth = MIN(kSmGhostRimWidth, MIN(w, h) * 0.5);

    SmGhostPalette pal = sm_ghost_palette(_dark);
    SmGhostTier tier = sm_ghost_tier_classify(w, h);
    CGFloat iconSize = sm_ghost_tier_icon_size(tier, w, h);
    CGFloat fitLimit = MAX(0.0, MIN(w, h) - 4.0);
    if (iconSize > fitLimit) {
        iconSize = fitLimit;
    }
    [self refreshIconForPointSize:iconSize force:(_loadedIconPx <= 0.0)];

    BOOL showTitle = sm_ghost_tier_shows_title(tier);
    BOOL showStatus = sm_ghost_tier_shows_status(tier);
    BOOL hero = (tier == SmGhostTierHero) || _single;

    CGFloat titleSize = 12.0;
    CGFloat titleLh = 15.0;
    CGFloat stackGap = 0.0;
    CGFloat labelGap = 3.0;
    CGFloat statusSize = 11.0;
    CGFloat statusLh = 14.0;
    switch (tier) {
        case SmGhostTierHero:
            titleSize = 14.5;
            titleLh = 18.0;
            stackGap = 14.0;
            labelGap = 4.0;
            statusSize = 12.0;
            statusLh = 16.0;
            break;
        case SmGhostTierRegular:
            titleSize = 13.0;
            titleLh = 16.0;
            stackGap = 10.0;
            labelGap = 3.0;
            statusSize = 11.0;
            statusLh = 14.0;
            break;
        case SmGhostTierCompact:
            titleSize = 12.0;
            titleLh = 15.0;
            stackGap = 7.0;
            break;
        case SmGhostTierMicro:
            break;
    }

    CGFloat maxTextW = MAX(40.0, w - 32.0);
    if (maxTextW > w - 8.0) {
        maxTextW = MAX(0.0, w - 8.0);
    }

    CGFloat totalH = iconSize;
    if (showTitle) {
        totalH += stackGap + titleLh;
        if (showStatus) {
            totalH += labelGap + statusLh;
        }
    }

    /* Unflipped CoreAnimation layout: cursor walks downward from top of centered stack. */
    CGFloat topY = round((h + totalH) * 0.5);
    CGRect iconRect = CGRectMake(
        round((w - iconSize) * 0.5),
        round(topY - iconSize),
        iconSize,
        iconSize
    );
    _iconLayer.frame = iconRect;
    _fallbackLayer.frame = iconRect;
    if (!_hasRealIcon && iconSize > 0.0) {
        _fallbackLayer.cornerRadius = MAX(4.0, round(iconSize * 0.225));
        _fallbackLayer.borderWidth = 1.0 / MAX(1.0, _scale);
        CGFloat initFontSize = sm_draw_font_size(MAX(9.0, iconSize * 0.42));
        NSFont *initFont = [NSFont systemFontOfSize:initFontSize weight:NSFontWeightSemibold];
        NSAttributedString *initAttr = [[NSAttributedString alloc]
            initWithString:sm_ghost_initial(_displayName)
                attributes:@{
                    NSFontAttributeName: initFont,
                    NSForegroundColorAttributeName: sm_ghost_color(pal.quiet_hex, 1.0),
                }];
        CGFloat initH = ceil(initFont.ascender - initFont.descender);
        _fallbackInitialLayer.string = initAttr;
        _fallbackInitialLayer.frame = CGRectMake(
            0.0,
            round((iconSize - initH) * 0.5),
            iconSize,
            initH
        );
        [_fallbackInitialLayer setNeedsDisplay];
    }

    CGFloat cursorY = topY - iconSize;
    _nameLayer.hidden = !showTitle;
    if (showTitle) {
        cursorY -= stackGap;
        NSFontWeight weight = hero ? NSFontWeightSemibold : NSFontWeightMedium;
        NSFont *titleFont = [NSFont systemFontOfSize:titleSize weight:weight];
        NSColor *titleColor = sm_ghost_color(hero ? pal.text_hex : pal.quiet_hex, 1.0);
        NSAttributedString *nameAttr = [[NSAttributedString alloc]
            initWithString:_displayName
                attributes:@{
                    NSFontAttributeName: titleFont,
                    NSForegroundColorAttributeName: titleColor,
                }];
        CGFloat measuredW = ceil([nameAttr size].width) + 2.0;
        CGFloat nameW = MIN(maxTextW, MAX(12.0, measuredW));
        _nameLayer.string = nameAttr;
        _nameLayer.frame = CGRectMake(
            round((w - nameW) * 0.5),
            round(cursorY - titleLh),
            nameW,
            titleLh
        );
        [_nameLayer setNeedsDisplay];
        cursorY -= titleLh;
    }

    _statusDotLayer.hidden = !showStatus;
    _statusTextLayer.hidden = !showStatus;
    if (showStatus) {
        cursorY -= labelGap;
        NSFont *statusFont = [NSFont systemFontOfSize:statusSize weight:NSFontWeightRegular];
        NSAttributedString *statusAttr = [[NSAttributedString alloc]
            initWithString:@"Launching\u2026"
                attributes:@{
                    NSFontAttributeName: statusFont,
                    NSForegroundColorAttributeName: sm_ghost_color(pal.faint_hex, 1.0),
                }];
        CGFloat maxStatusW = MAX(28.0, maxTextW - 14.0);
        CGFloat textW = MIN(maxStatusW, ceil([statusAttr size].width) + 2.0);
        CGFloat rowW = kSmGhostStatusDotSize + kSmGhostStatusGap + textW;
        CGFloat rowX = round((w - rowW) * 0.5);
        CGFloat rowBottom = round(cursorY - statusLh);

        _statusDotLayer.frame = CGRectMake(
            rowX,
            round(rowBottom + (statusLh - kSmGhostStatusDotSize) * 0.5),
            kSmGhostStatusDotSize,
            kSmGhostStatusDotSize
        );
        _statusTextLayer.string = statusAttr;
        _statusTextLayer.frame = CGRectMake(
            rowX + kSmGhostStatusDotSize + kSmGhostStatusGap,
            rowBottom,
            textW,
            statusLh
        );
        [_statusTextLayer setNeedsDisplay];
    }

    [self syncBreatheAnimation:showStatus];
}

@end

/* ------------------------------------------------------------------------- */
/* Per-slot panel entry and main-thread controller                           */
/* ------------------------------------------------------------------------- */

@interface SmGhostSlotEntry : NSObject {
@public
    uint64_t key;
    NSPanel *panel;
    SmGhostSlotView *view;
    CGDirectDisplayID displayId;
    NSString *bundleId;
    SmRect cgFrame;
    BOOL single;
    BOOL hiding;
    BOOL reduceMotion;
    CGFloat scale;

    SmSpring springX;
    SmSpring springY;
    SmSpring springW;
    SmSpring springH;
    SmSpring springScale;

    double alpha;
    double alphaTarget;
    double alphaRate;
}
- (void)releasePanel;
- (void)commitVisuals;
@end

@implementation SmGhostSlotEntry

- (void)releasePanel {
    view = nil;
    sm_overlay_panel_release(&panel);
    hiding = NO;
    alpha = 0.0;
    alphaTarget = 0.0;
    alphaRate = 0.0;
}

- (void)commitVisuals {
    if (panel == nil || view == nil) {
        return;
    }
    CGFloat w = (CGFloat)MAX(1.0, springW.value);
    CGFloat h = (CGFloat)MAX(1.0, springH.value);
    NSRect frame = NSMakeRect((CGFloat)springX.value, (CGFloat)springY.value, w, h);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!NSEqualRects(panel.frame, frame)) {
        [panel setFrame:frame display:NO];
        view.frame = NSMakeRect(0.0, 0.0, w, h);
        [view updateLayoutForSize:CGSizeMake(w, h)];
    }
    [view setCardScale:(CGFloat)springScale.value];
    [CATransaction commit];

    panel.alphaValue = (CGFloat)MIN(MAX(alpha, 0.0), 1.0);
}

@end

@interface SmGhostOverlayController : NSObject
- (void)applyPayload:(SmGhostPayload *)payload;
@end

@implementation SmGhostOverlayController {
    NSMutableDictionary<NSNumber *, SmGhostSlotEntry *> *_entries;
    SmDisplayLinkDriver *_driver;
    NSTimer *_disconnectTimer;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _entries = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (void)ensureDriver {
    if (_driver != nil) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    _driver = [[SmDisplayLinkDriver alloc] initWithTick:^BOOL(CFTimeInterval dt) {
        SmGhostOverlayController *strongSelf = weakSelf;
        return strongSelf != nil ? [strongSelf step:dt] : NO;
    }];
}

- (void)syncDisconnectWatch {
    BOOL active = _entries.count > 0;
    if (!active) {
        sm_overlay_disconnect_watch_update(&_disconnectTimer, NO, nil);
        [_driver pause];
        [_driver attachToScreen:nil];
        return;
    }
    __weak typeof(self) weakSelf = self;
    sm_overlay_disconnect_watch_update(&_disconnectTimer, YES, ^{
        [weakSelf checkDisplaysConnected];
    });
}

- (void)checkDisplaysConnected {
    if (_entries.count == 0) {
        [self syncDisconnectWatch];
        return;
    }
    NSMutableArray<NSNumber *> *dead = nil;
    for (NSNumber *k in _entries) {
        SmGhostSlotEntry *entry = _entries[k];
        if (sm_screen_for_display_id(entry->displayId) == nil) {
            [entry releasePanel];
            if (dead == nil) {
                dead = [[NSMutableArray alloc] init];
            }
            [dead addObject:k];
        }
    }
    if (dead != nil) {
        [_entries removeObjectsForKeys:dead];
        [self syncDisconnectWatch];
    }
}

- (BOOL)step:(CFTimeInterval)dt {
    if (_entries.count == 0) {
        return NO;
    }
    BOOL anyMoving = NO;
    NSMutableArray<NSNumber *> *finished = nil;

    for (NSNumber *k in _entries) {
        SmGhostSlotEntry *e = _entries[k];
        if (e->panel == nil) {
            if (finished == nil) {
                finished = [[NSMutableArray alloc] init];
            }
            [finished addObject:k];
            continue;
        }
        double posEps = 0.25 / (double)MAX(1.0, e->scale);
        bool moving = false;
        moving = sm_spring_step(&e->springX, dt, posEps) || moving;
        moving = sm_spring_step(&e->springY, dt, posEps) || moving;
        moving = sm_spring_step(&e->springW, dt, posEps) || moving;
        moving = sm_spring_step(&e->springH, dt, posEps) || moving;
        moving = sm_spring_step(&e->springScale, dt, SM_OVERLAY_EPS_UNIT) || moving;

        if (fabs(e->alpha - e->alphaTarget) > 0.001) {
            double delta = e->alphaRate * dt;
            if (e->alpha < e->alphaTarget) {
                e->alpha = MIN(e->alphaTarget, e->alpha + delta);
            } else {
                e->alpha = MAX(e->alphaTarget, e->alpha - delta);
            }
            if (fabs(e->alpha - e->alphaTarget) > 0.001) {
                moving = true;
            } else {
                e->alpha = e->alphaTarget;
            }
        } else {
            e->alpha = e->alphaTarget;
        }

        [e commitVisuals];

        if (e->hiding && e->alpha <= 0.001) {
            [e releasePanel];
            if (finished == nil) {
                finished = [[NSMutableArray alloc] init];
            }
            [finished addObject:k];
            continue;
        }
        if (moving) {
            anyMoving = YES;
        }
    }

    if (finished != nil) {
        [_entries removeObjectsForKeys:finished];
        if (_entries.count == 0) {
            [self syncDisconnectWatch];
            return NO;
        }
    }
    return anyMoving;
}

- (void)applyPayload:(SmGhostPayload *)payload {
    BOOL reduceMotion = payload.reduced || sm_overlay_reduce_motion();
    BOOL dark = sm_ghost_is_dark(NSApp != nil ? NSApp.effectiveAppearance : nil);
    double primaryHeight = sm_primary_screen_height();

    NSMutableSet<NSNumber *> *seenKeys = [[NSMutableSet alloc] init];
    NSMutableSet<NSNumber *> *seenDisplays = [[NSMutableSet alloc] init];
    NSScreen *driverScreen = nil;
    BOOL needsTick = NO;

    for (SmGhostDisplayModel *display in payload.displays) {
        if (display.slots.count == 0 || display.displayIdBytes.length == 0
            || display.screen.width <= 0 || display.screen.height <= 0) {
            continue;
        }
        NSScreen *screen = sm_screen_for_uuid(
            (const uint8_t *)display.displayIdBytes.bytes,
            display.displayIdBytes.length
        );
        if (screen == nil) {
            continue;
        }
        id rawScreenNumber = screen.deviceDescription[@"NSScreenNumber"];
        if (![rawScreenNumber isKindOfClass:[NSNumber class]]) {
            continue;
        }
        CGDirectDisplayID nativeId = (CGDirectDisplayID)[(NSNumber *)rawScreenNumber unsignedIntValue];
        NSNumber *dispKey = @(nativeId);
        if ([seenDisplays containsObject:dispKey]) {
            continue;
        }
        [seenDisplays addObject:dispKey];
        if (driverScreen == nil) {
            driverScreen = screen;
        }
        CGFloat scale = MAX(1.0, screen.backingScaleFactor);

        for (SmGhostSlotModel *slot in display.slots) {
            if (slot.frame.width <= 0 || slot.frame.height <= 0) {
                continue;
            }
            NSNumber *keyObj = @(slot.key);
            if ([seenKeys containsObject:keyObj]) {
                continue;
            }
            [seenKeys addObject:keyObj];

            NSRect targetFrame = NSRectFromCGRect(sm_appkit_from_rect(slot.frame, primaryHeight));
            SmGhostSlotEntry *entry = _entries[keyObj];
            BOOL isNew = (entry == nil || entry->panel == nil);
            if (isNew) {
                entry = [[SmGhostSlotEntry alloc] init];
                entry->key = slot.key;
                entry->displayId = nativeId;
                entry->bundleId = [slot.bundleId copy];
                entry->cgFrame = slot.frame;
                entry->single = slot.single;
                entry->hiding = NO;
                entry->reduceMotion = reduceMotion;
                entry->scale = scale;

                entry->panel = sm_overlay_panel_create(
                    @"Spaceman Ghost Slot",
                    targetFrame,
                    (NSWindowLevel)SM_LAYER_GHOST
                );
                entry->panel.ignoresMouseEvents = YES;
                entry->panel.acceptsMouseMovedEvents = NO;
                entry->panel.alphaValue = reduceMotion ? 1.0 : 0.0;

                entry->view = [[SmGhostSlotView alloc]
                    initWithFrame:NSMakeRect(0.0, 0.0, targetFrame.size.width, targetFrame.size.height)];
                [entry->view configureBundleId:slot.bundleId
                                        single:slot.single
                                          dark:dark
                                  reduceMotion:reduceMotion
                                animateBreathe:YES
                                         scale:scale];
                entry->panel.contentView = entry->view;

                sm_spring_snap(&entry->springX, targetFrame.origin.x, kSmGhostTravelSec);
                sm_spring_snap(&entry->springY, targetFrame.origin.y, kSmGhostTravelSec);
                sm_spring_snap(&entry->springW, targetFrame.size.width, kSmGhostTravelSec);
                sm_spring_snap(&entry->springH, targetFrame.size.height, kSmGhostTravelSec);
                if (reduceMotion) {
                    sm_spring_snap(&entry->springScale, 1.0, kSmGhostEnterSec);
                    entry->alpha = 1.0;
                    entry->alphaTarget = 1.0;
                    entry->alphaRate = 0.0;
                } else {
                    sm_spring_snap(&entry->springScale, kSmGhostRestScale, kSmGhostEnterSec);
                    sm_spring_set_target(&entry->springScale, 1.0, kSmGhostEnterSec, false);
                    entry->alpha = 0.0;
                    entry->alphaTarget = 1.0;
                    entry->alphaRate = 1.0 / kSmGhostEnterSec;
                    needsTick = YES;
                }

                _entries[keyObj] = entry;
                [entry commitVisuals];
                [entry->panel orderFrontRegardless];
                continue;
            }

            BOOL displayChanged = (entry->displayId != nativeId);
            BOOL frameChanged = !sm_ghost_rect_equal(entry->cgFrame, slot.frame);
            BOOL contentChanged = ![entry->bundleId isEqualToString:slot.bundleId]
                || entry->single != slot.single
                || entry->reduceMotion != reduceMotion
                || fabs(entry->scale - scale) >= 0.01;
            BOOL wasHiding = entry->hiding;

            if (!displayChanged && !frameChanged && !contentChanged && !wasHiding) {
                continue;
            }

            entry->displayId = nativeId;
            entry->bundleId = [slot.bundleId copy];
            entry->cgFrame = slot.frame;
            entry->single = slot.single;
            entry->hiding = NO;
            entry->reduceMotion = reduceMotion;
            entry->scale = scale;

            if (contentChanged) {
                [entry->view configureBundleId:slot.bundleId
                                        single:slot.single
                                          dark:dark
                                  reduceMotion:reduceMotion
                                animateBreathe:YES
                                         scale:scale];
            }

            bool instant = (displayChanged || reduceMotion);
            sm_spring_set_target(&entry->springX, targetFrame.origin.x, kSmGhostTravelSec, instant);
            sm_spring_set_target(&entry->springY, targetFrame.origin.y, kSmGhostTravelSec, instant);
            sm_spring_set_target(&entry->springW, targetFrame.size.width, kSmGhostTravelSec, instant);
            sm_spring_set_target(&entry->springH, targetFrame.size.height, kSmGhostTravelSec, instant);
            sm_spring_set_target(&entry->springScale, 1.0, kSmGhostEnterSec, instant);

            if (reduceMotion) {
                entry->alpha = 1.0;
                entry->alphaTarget = 1.0;
                entry->alphaRate = 0.0;
            } else {
                entry->alphaTarget = 1.0;
                entry->alphaRate = 1.0 / kSmGhostEnterSec;
            }

            [entry commitVisuals];
            [entry->panel orderFrontRegardless];

            if (!instant || fabs(entry->alpha - entry->alphaTarget) > 0.001) {
                needsTick = YES;
            }
        }
    }

    /* Hide or immediately release slots no longer present. */
    NSMutableArray<NSNumber *> *removeNow = nil;
    for (NSNumber *k in _entries) {
        if ([seenKeys containsObject:k]) {
            continue;
        }
        SmGhostSlotEntry *entry = _entries[k];
        BOOL disconnected = (sm_screen_for_display_id(entry->displayId) == nil);
        if (entry->panel == nil || disconnected || reduceMotion) {
            [entry releasePanel];
            if (removeNow == nil) {
                removeNow = [[NSMutableArray alloc] init];
            }
            [removeNow addObject:k];
            continue;
        }
        if (!entry->hiding) {
            entry->hiding = YES;
            entry->alphaTarget = 0.0;
            entry->alphaRate = 1.0 / kSmGhostLeaveFadeSec;
        }
        if (driverScreen == nil) {
            driverScreen = sm_screen_for_display_id(entry->displayId);
        }
        needsTick = YES;
    }
    if (removeNow != nil) {
        [_entries removeObjectsForKeys:removeNow];
    }

    [self syncDisconnectWatch];
    if (needsTick && _entries.count > 0) {
        [self ensureDriver];
        [_driver attachToScreen:driverScreen];
        [_driver start];
    }
}

@end

static SmGhostOverlayController *g_ghost_overlay = nil;

int32_t spaceman_mac_ghost_overlay_apply(const uint8_t *data, uint64_t len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (data == NULL && len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmGhostPayload *payload = sm_ghost_decode(data, (size_t)len);
        if (payload == nil) {
            return SM_ERR_INVALID;
        }
        if (g_ghost_overlay == nil) {
            if (payload.totalSlots == 0u) {
                return SM_OK;
            }
            g_ghost_overlay = [[SmGhostOverlayController alloc] init];
        }
        [g_ghost_overlay applyPayload:payload];
    }
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Offscreen preview builder (`SM_PREVIEW_GHOST_SLOTS`)                      */
/* ------------------------------------------------------------------------- */

NSView *sm_preview_build_ghost_slots(const uint8_t *payload, size_t len, CGSize size) {
    if ((payload == NULL && len > 0) || !(size.width > 0.0) || !(size.height > 0.0)) {
        return nil;
    }
    SmGhostPayload *decoded = sm_ghost_decode(payload, len);
    if (decoded == nil) {
        return nil;
    }

    NSView *host = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    host.layer = [CALayer layer];
    host.wantsLayer = YES;
    host.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    host.layer.backgroundColor = NSColor.clearColor.CGColor;
    host.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    SmGhostDisplayModel *display = decoded.displays.firstObject;
    if (display == nil || display.screen.width <= 0 || display.screen.height <= 0) {
        return host;
    }

    CGFloat sx = size.width / (CGFloat)display.screen.width;
    CGFloat sy = size.height / (CGFloat)display.screen.height;
    for (SmGhostSlotModel *slot in display.slots) {
        if (slot.frame.width <= 0 || slot.frame.height <= 0) {
            continue;
        }
        CGFloat localX = ((CGFloat)slot.frame.x - (CGFloat)display.screen.x) * sx;
        CGFloat localTop = ((CGFloat)slot.frame.y - (CGFloat)display.screen.y) * sy;
        CGFloat localW = MAX(1.0, (CGFloat)slot.frame.width * sx);
        CGFloat localH = MAX(1.0, (CGFloat)slot.frame.height * sy);
        CGFloat localY = size.height - localTop - localH;

        SmGhostSlotView *slotView = [[SmGhostSlotView alloc]
            initWithFrame:NSMakeRect(localX, localY, localW, localH)];
        [slotView setPinnedAppearance:YES];
        [slotView configureBundleId:slot.bundleId
                             single:slot.single
                               dark:YES
                       reduceMotion:decoded.reduced
                     animateBreathe:NO
                              scale:2.0];
        [host addSubview:slotView];
    }
    return host;
}

/* ------------------------------------------------------------------------- */
/* Pure test hooks (zero windows, zero NSApp)                                */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_ghost_overlay_decode(
    const uint8_t *payload, uint64_t payload_len,
    uint32_t *out_counts, uint64_t out_cap
) {
    if (payload == NULL && payload_len > 0) {
        return SM_ERR_INVALID;
    }
    if (out_counts != NULL && out_cap < 4u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        SmGhostPayload *decoded = sm_ghost_decode(payload, (size_t)payload_len);
        if (decoded == nil) {
            return SM_ERR_INVALID;
        }
        if (out_counts != NULL) {
            out_counts[0] = decoded.reduced ? 1u : 0u;
            out_counts[1] = (uint32_t)decoded.displays.count;
            out_counts[2] = decoded.totalSlots;
            out_counts[3] = decoded.singleSlots;
        }
        return SM_OK;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_ghost_slot_tier(
    double width, double height,
    uint32_t *out_info, uint64_t out_cap
) {
    if (out_info == NULL || out_cap < 4u || !isfinite(width) || !isfinite(height)) {
        return SM_ERR_INVALID;
    }
    SmGhostTier tier = sm_ghost_tier_classify((CGFloat)width, (CGFloat)height);
    CGFloat iconSize = sm_ghost_tier_icon_size(tier, (CGFloat)width, (CGFloat)height);
    out_info[0] = (uint32_t)tier;
    out_info[1] = sm_ghost_tier_shows_title(tier) ? 1u : 0u;
    out_info[2] = sm_ghost_tier_shows_status(tier) ? 1u : 0u;
    out_info[3] = (uint32_t)llround((double)iconSize * 100.0);
    return SM_OK;
}
