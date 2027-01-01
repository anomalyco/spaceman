/* Settings root view: matte sidebar, framed inset sheet, pane header, scrolling pane,
 * edge fades, and modal presentation.
 */
#include "settings/shared.h"

#include <math.h>

@class SmSettingsEdgeView;

@interface SmSettingsRootView ()
@property(nonatomic, strong) NSView *container;
@property(nonatomic, strong) SmSettingsEdgeView *edgeView;
@property(nonatomic, strong) NSView *modalView;
@property(nonatomic, copy) NSString *hoverKey;
@property(nonatomic, strong) NSTrackingArea *trackingArea;
@property(nonatomic, strong) NSImage *appIcon;
@property(nonatomic, assign) NSRect lastLayout;
@property(nonatomic, assign) CGFloat lastColumnX;
/* Deep-link target waiting for its pane's content (Activity loads after opening). */
@property(nonatomic, copy) NSString *pendingRevealSlug;
/* Retained owner string for the footer version tooltip when a long version truncates. */
@property(nonatomic, copy) NSString *versionTooltip;
@property(nonatomic, strong) id<NSObject> rulesLaunchObserver;
@property(nonatomic, strong) id<NSObject> rulesQuitObserver;
@property(nonatomic, assign) BOOL pendingRulesRefresh;
@property(nonatomic, assign) BOOL windowOpen;
- (NSRect)sheetRect;
- (CGFloat)columnXInRoot;
- (void)stopRulesObservers;
@end

/* ------------------------------------------------------------------------- */
/* Root view                                                                 */
/* ------------------------------------------------------------------------- */

@interface SmSettingsClipView : NSView
@end

@implementation SmSettingsClipView
- (BOOL)isFlipped {
    return YES;
}
@end

/* Chrome above the scrolling pane: a hairline and soft fades that appear only while content
 * continues past an edge. Never takes events. */
@interface SmSettingsEdgeView : NSView
@property(nonatomic, weak) SmSettingsRootView *root;
@property(nonatomic, assign) CGFloat topFade;
@property(nonatomic, assign) CGFloat bottomFade;
@end

@implementation SmSettingsEdgeView
- (BOOL)isFlipped {
    return YES;
}

- (NSView *)hitTest:(NSPoint)point {
    SM_SETTINGS_UNUSED(point);
    return nil;
}

- (void)drawFade:(CGContextRef)ctx width:(CGFloat)width y0:(CGFloat)y0 y1:(CGFloat)y1 alpha:(CGFloat)alpha {
    if (!(width > 0.0)) {
        return;
    }
    SmDrawColor page = self.root.pal.page_bg;
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(0.0, fmin(y0, y1), width, fabs(y1 - y0)));
    sm_settings_vertical_gradient(ctx, sm_settings_alpha(page, alpha), sm_settings_alpha(page, 0.0), y0, y1);
    CGContextRestoreGState(ctx);
}

- (void)drawRect:(NSRect)dirtyRect {
    SM_SETTINGS_UNUSED(dirtyRect);
    if (!(self.topFade > 0.0) && !(self.bottomFade > 0.0)) {
        return;
    }
    SmSettingsRootView *root = self.root;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL || root == nil) {
        return;
    }
    NSSize s = self.bounds.size;
    CGFloat px = sm_settings_pixel(ctx);
    /* Stay strictly inside the sheet's 1-px inner rim, including its rounded bottom corners. */
    NSRect sheet = NSOffsetRect([root sheetRect], -self.frame.origin.x, -self.frame.origin.y);
    CGPathRef path = sm_settings_create_round_path(NSInsetRect(sheet, px, px), fmax(SM_DS_R_BODY - px, 0.0));
    if (path == NULL) {
        return;
    }
    /* Leave the overlay scroller lane unfaded; SM_DS_PAGE_PAD keeps card content clear of it. */
    CGFloat scrollerW = 0.0;
    if (!root.previewMode && [root.container isKindOfClass:[NSScrollView class]]) {
        NSScroller *scroller = ((NSScrollView *)root.container).verticalScroller;
        if (scroller != nil && !scroller.isHidden) {
            scrollerW = fmin(scroller.frame.size.width + 1.0, SM_DS_PAGE_PAD - 2.0);
        }
    }
    CGFloat fadeW = fmax(s.width - scrollerW, 0.0);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextClip(ctx);
    if (self.topFade > 0.0) {
        [self drawFade:ctx width:fadeW y0:0.0 y1:14.0 alpha:self.topFade];
        sm_settings_hairline(ctx, 0.0, px, s.width, sm_settings_alpha(root.pal.row_sep, self.topFade));
    }
    if (self.bottomFade > 0.0) {
        CGFloat bottomY = s.height - 1.0;
        if (bottomY > 0.0) {
            [self drawFade:ctx width:fadeW y0:bottomY y1:fmax(bottomY - 28.0, 0.0) alpha:self.bottomFade];
        }
    }
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}
@end

static NSString *const kSmProductName = @"Spaceman";
static NSString *const kSmCreditLead = @"Built with ";
static NSString *const kSmCreditName = @"OpenCode";

static CGFloat sm_credit_lead_w(void) {
    return sm_draw_text_width(kSmCreditLead, sm_settings_font(10.5, NSFontWeightRegular));
}

static CGFloat sm_credit_name_w(void) {
    return sm_draw_text_width(kSmCreditName, sm_settings_font(10.5, NSFontWeightMedium));
}

@implementation SmSettingsRootView

- (instancetype)initWithFrame:(NSRect)frame {
    return [self initWithFrame:frame previewMode:NO];
}

- (instancetype)initWithFrame:(NSRect)frame previewMode:(BOOL)preview {
    self = [super initWithFrame:frame];
    if (self != nil) {
        _previewMode = preview;
        _pal = sm_settings_palette(NO);
        _pane = SM_SETTINGS_PANE_GENERAL;
        _modalKind = SmSettingsModalNone;
        _lastLayout = NSZeroRect;
        _appIcon = sm_settings_app_icon(preview);
        _paneView = [[SmSettingsPaneView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
        _paneView.previewMode = preview;
        _paneView.root = self;
        _paneView.pane = _pane;
        _paneView.pal = _pal;
        if (preview) {
            SmSettingsClipView *clip = [[SmSettingsClipView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
            if (@available(macOS 14.0, *)) {
                clip.clipsToBounds = YES;
            }
            [clip addSubview:_paneView];
            _container = clip;
        } else {
            NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
            scroll.drawsBackground = NO;
            scroll.borderType = NSNoBorder;
            scroll.hasVerticalScroller = YES;
            scroll.hasHorizontalScroller = NO;
            scroll.autohidesScrollers = YES;
            scroll.scrollerStyle = NSScrollerStyleOverlay;
            scroll.automaticallyAdjustsContentInsets = NO;
            scroll.contentInsets = NSEdgeInsetsMake(0.0, 0.0, 0.0, 0.0);
            scroll.scrollerInsets = NSEdgeInsetsMake(2.0, 0.0, 4.0, 0.0);
            scroll.contentView.drawsBackground = NO;
            scroll.documentView = _paneView;
            scroll.contentView.postsBoundsChangedNotifications = YES;
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(contentDidScroll:)
                                                         name:NSViewBoundsDidChangeNotification object:scroll.contentView];
            _container = scroll;
        }
        [self addSubview:_container];
        _edgeView = [[SmSettingsEdgeView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
        _edgeView.root = self;
        [self addSubview:_edgeView];
        [self relayoutChildren];
    }
    return self;
}

- (void)dealloc {
    [self stopRulesObservers];
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return !self.previewMode;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

/* --- Geometry ----------------------------------------------------------- */

- (NSRect)sheetRect {
    NSSize s = self.bounds.size;
    return NSMakeRect(SM_DS_SIDEBAR_W, SM_DS_BODY_INSET, fmax(s.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET, 0.0),
        fmax(s.height - SM_DS_BODY_INSET * 2.0, 0.0));
}

- (CGFloat)columnW {
    CGFloat w = self.bounds.size.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET - SM_DS_PAGE_PAD * 2.0;
    return fmin(fmax(w, 200.0), SM_DS_MAX_COL_W);
}

- (CGFloat)columnXInRoot {
    CGFloat spare = self.bounds.size.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET - SM_DS_PAGE_PAD * 2.0 - [self columnW];
    return SM_DS_SIDEBAR_W + SM_DS_PAGE_PAD + fmax(spare / 2.0, 0.0);
}

- (NSRect)searchRect {
    return NSMakeRect(SM_DS_NAV_INSET, SM_DS_NAV_SEARCH_Y, SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, SM_DS_NAV_SEARCH_H);
}

- (NSRect)navRect:(NSInteger)i {
    return NSMakeRect(SM_DS_NAV_INSET, SM_DS_NAV_TOP + (SM_DS_NAV_ROW_H + SM_DS_NAV_ROW_GAP) * (CGFloat)i,
        SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, SM_DS_NAV_ROW_H);
}

/* Footer lockup below its hairline: app icon, then the product line over the credit. */
- (CGFloat)footerTop {
    return self.bounds.size.height - 62.0;
}

- (NSRect)footerIconRect {
    return NSMakeRect(SM_DS_NAV_INSET + 2.0, [self footerTop] + 16.0, 30.0, 30.0);
}

- (NSRect)configRect {
    return NSMakeRect(SM_DS_NAV_INSET, [self footerTop] - 8.0 - SM_DS_NAV_ROW_H, SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0,
        SM_DS_NAV_ROW_H);
}

- (BOOL)configVisible {
    NSRect last = [self navRect:SM_SETTINGS_PANE_COUNT - 1];
    return [self configRect].origin.y >= NSMaxY(last) + 8.0;
}

- (NSRect)updateRect {
    NSRect cr = [self configRect];
    return NSMakeRect(SM_DS_NAV_INSET, cr.origin.y - SM_DS_NAV_ROW_GAP - SM_DS_NAV_ROW_H,
        SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, SM_DS_NAV_ROW_H);
}

typedef NS_ENUM(uint8_t, SmSidebarUpdateDot) {
    SmSidebarUpdateDotNone = 0,
    SmSidebarUpdateDotAccent = 1,
    SmSidebarUpdateDotWarning = 2,
};

typedef struct SmSidebarUpdateSpec {
    BOOL visible;
    BOOL clickable;
    BOOL select_general;
    BOOL reveal_updates;
    uint8_t emit_cmd; /* 0 when clicking emits no command */
    SmSidebarUpdateDot dot;
    NSString *__unsafe_unretained label; /* always an @"..." literal */
} SmSidebarUpdateSpec;

static SmSidebarUpdateSpec sm_sidebar_update_spec(uint8_t status, BOOL has_detail) {
    switch (status) {
        case SM_SETTINGS_UPDATE_SOURCE_BUILD:
        case SM_SETTINGS_UPDATE_UNAVAILABLE:
            return (SmSidebarUpdateSpec){ NO, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Check for updates" };
        case SM_SETTINGS_UPDATE_READY:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_INSTALL_UPDATE,
                SmSidebarUpdateDotAccent, @"Install & restart",
            };
        case SM_SETTINGS_UPDATE_DOWNLOAD:
            return (SmSidebarUpdateSpec){
                YES, YES, YES, NO, (uint8_t)SM_SETTINGS_CMD_DOWNLOAD_UPDATE,
                SmSidebarUpdateDotAccent, @"Download update",
            };
        case SM_SETTINGS_UPDATE_SWITCH:
            return (SmSidebarUpdateSpec){
                YES, YES, YES, YES, 0u, SmSidebarUpdateDotAccent, @"Review switch",
            };
        case SM_SETTINGS_UPDATE_NEEDS_REOPEN:
            return (SmSidebarUpdateSpec){
                YES, YES, YES, YES, 0u, SmSidebarUpdateDotWarning, @"Quit and reopen",
            };
        case SM_SETTINGS_UPDATE_FAILED:
            if (has_detail) {
                return (SmSidebarUpdateSpec){
                    YES, YES, YES, YES, 0u, SmSidebarUpdateDotWarning, @"Update install failed",
                };
            }
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_CHECK_UPDATES,
                SmSidebarUpdateDotNone, @"Update check failed",
            };
        case SM_SETTINGS_UPDATE_UP_TO_DATE:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_CHECK_UPDATES,
                SmSidebarUpdateDotNone, @"Up to date",
            };
        case SM_SETTINGS_UPDATE_CHECKING:
            return (SmSidebarUpdateSpec){
                YES, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Checking for updates\u2026",
            };
        case SM_SETTINGS_UPDATE_DOWNLOADING:
            return (SmSidebarUpdateSpec){
                YES, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Downloading update\u2026",
            };
        case SM_SETTINGS_UPDATE_INSTALLING:
            return (SmSidebarUpdateSpec){
                YES, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Restarting\u2026",
            };
        case SM_SETTINGS_UPDATE_IDLE:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_CHECK_UPDATES,
                SmSidebarUpdateDotNone, @"Check for updates",
            };
        default:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, 0u, SmSidebarUpdateDotNone, @"Check for updates",
            };
    }
}

- (BOOL)updateVisible {
    if (self.model == nil) {
        return NO;
    }
    SmSidebarUpdateSpec spec = sm_sidebar_update_spec(
        self.model.updateStatus, self.model.updateDetail.length > 0
    );
    if (!spec.visible) {
        return NO;
    }
    NSRect last = [self navRect:SM_SETTINGS_PANE_COUNT - 1];
    return [self updateRect].origin.y >= NSMaxY(last) + 8.0;
}

- (BOOL)updateClickable {
    if (![self updateVisible]) {
        return NO;
    }
    return sm_sidebar_update_spec(
        self.model.updateStatus, self.model.updateDetail.length > 0
    ).clickable;
}

- (NSRect)versionRect {
    NSRect icon = [self footerIconRect];
    CGFloat fx = NSMaxX(icon) + 9.0;
    CGFloat fw = SM_DS_SIDEBAR_W - fx - 8.0;
    CGFloat productW = fmin(ceil(sm_draw_text_width(kSmProductName, sm_settings_font(12.0, NSFontWeightMedium))), fw);
    CGFloat vx = fx + productW + 6.0;
    return NSMakeRect(vx, NSMidY(icon) - 7.5 - 8.0, fmax(fw - productW - 6.0, 0.0), 16.0);
}

- (void)updateVersionTooltip {
    if (self.previewMode) {
        return;
    }
    /* `addToolTipRect:owner:` does not retain its owner: drop before replacing the string. */
    [self removeAllToolTips];
    self.versionTooltip = nil;
    NSString *version = self.model.version;
    NSRect vr = [self versionRect];
    if (version.length > 0 && vr.size.width > 0.0
        && sm_draw_text_width(version, sm_settings_tabular_font(11.0, NSFontWeightRegular)) > vr.size.width + 0.5) {
        self.versionTooltip = version;
        [self addToolTipRect:vr owner:self.versionTooltip userData:NULL];
    }
}

- (NSRect)creditRect {
    NSRect icon = [self footerIconRect];
    return NSMakeRect(NSMaxX(icon) + 5.0, NSMidY(icon) - 1.0, ceil(sm_credit_lead_w() + sm_credit_name_w()) + 8.0, 18.0);
}

- (void)relayoutChildren {
    NSSize s = self.bounds.size;
    NSRect clip = NSMakeRect(SM_DS_SIDEBAR_W + 1.0, SM_DS_PAGE_CLIP_Y,
        fmax(s.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET - 2.0, 0.0),
        fmax(s.height - SM_DS_PAGE_CLIP_Y - SM_DS_BODY_INSET - 1.0, 0.0));
    NSRect sheet = [self sheetRect];
    NSRect edgeFrame = NSMakeRect(sheet.origin.x, SM_DS_PAGE_CLIP_Y, sheet.size.width,
        fmax(NSMaxY(sheet) - SM_DS_PAGE_CLIP_Y, 0.0));
    if (!NSEqualRects(self.container.frame, clip)) {
        self.container.frame = clip;
    }
    if (!NSEqualRects(self.edgeView.frame, edgeFrame)) {
        self.edgeView.frame = edgeFrame;
        [self.edgeView setNeedsDisplay:YES];
    }
    CGFloat colX = [self columnXInRoot] - clip.origin.x;
    CGFloat colW = [self columnW];
    SmSettingsPaneView *pv = self.paneView;
    BOOL changed = !NSEqualRects(self.lastLayout, clip) || fabs(self.lastColumnX - colX) > 0.01 || fabs(pv.columnW - colW) > 0.01;
    if (changed) {
        self.lastLayout = clip;
        self.lastColumnX = colX;
        pv.columnX = colX;
        pv.columnW = colW;
        pv.viewportHeight = clip.size.height;
        NSRect f = pv.frame;
        [pv setFrame:NSMakeRect(f.origin.x, f.origin.y, clip.size.width, fmax(f.size.height, clip.size.height))];
        [pv rebuildLayout];
    }
    if (self.modalView != nil) {
        self.modalView.frame = self.bounds;
        [(SmSettingsModalView *)self.modalView relayout];
    }
    [self updateEdgeFades];
    [self updateVersionTooltip];
    [self setNeedsDisplay:YES];
}

- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    SM_SETTINGS_UNUSED(oldSize);
    [self relayoutChildren];
}

/* --- Scroll edges ------------------------------------------------------- */

- (void)updateEdgeFades {
    CGFloat offset = self.previewMode ? -self.paneView.frame.origin.y
                                      : ((NSScrollView *)self.container).contentView.bounds.origin.y;
    CGFloat below = self.paneView.frame.size.height - self.container.frame.size.height - offset;
    CGFloat top = sm_draw_clamp01(offset / 16.0);
    CGFloat bottom = sm_draw_clamp01(below / 24.0);
    SmSettingsEdgeView *edges = self.edgeView;
    if (fabs(edges.topFade - top) > 0.001 || fabs(edges.bottomFade - bottom) > 0.001) {
        edges.topFade = top;
        edges.bottomFade = bottom;
        [edges setNeedsDisplay:YES];
    }
}

- (void)contentDidScroll:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    [self updateEdgeFades];
    [self.paneView contentDidScroll];
}

/* --- Model & palette ---------------------------------------------------- */

- (void)refreshPalette {
    uint8_t appearance = self.model != nil ? self.model.appearance : (uint8_t)SM_SETTINGS_APPEARANCE_SYSTEM;
    /* Pin the window's appearance first, so `effectiveAppearance` below already reflects it. */
    if (!self.previewMode && self.window != nil) {
        NSAppearance *want = nil;
        if (appearance == SM_SETTINGS_APPEARANCE_LIGHT) {
            want = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        } else if (appearance == SM_SETTINGS_APPEARANCE_DARK) {
            want = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        }
        NSAppearanceName have = self.window.appearance.name;
        NSAppearanceName wantName = want.name;
        BOOL same = (have == nil && wantName == nil) || (have != nil && wantName != nil && [have isEqualToString:wantName]);
        if (!same) {
            self.window.appearance = want;
        }
    }
    BOOL light = NO;
    if (appearance == SM_SETTINGS_APPEARANCE_LIGHT) {
        light = YES;
    } else if (appearance == SM_SETTINGS_APPEARANCE_SYSTEM && !self.previewMode) {
        NSAppearance *effective = self.window != nil ? self.window.effectiveAppearance : NSApp.effectiveAppearance;
        NSAppearanceName best = [effective bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
        light = best != nil && [best isEqualToString:NSAppearanceNameAqua];
    }
    SmSettingsPalette pal = sm_settings_palette(light);
    self.pal = pal;
    self.paneView.pal = pal;
    if (!self.previewMode && self.window != nil) {
        self.window.backgroundColor = sm_draw_nscolor(pal.window_bg);
    }
    if (self.modalView != nil) {
        [(SmSettingsModalView *)self.modalView applyFieldStyle];
        [self.modalView setNeedsDisplay:YES];
    }
    [self.paneView setNeedsDisplay:YES];
    [self.edgeView setNeedsDisplay:YES];
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (self.model != nil && self.model.appearance == SM_SETTINGS_APPEARANCE_SYSTEM && !self.previewMode) {
        [self refreshPalette];
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window != nil && self.model != nil) {
        [self refreshPalette];
    }
}

static BOOL sm_same_text(NSString *a, NSString *b) {
    if (a.length == 0 || b.length == 0) {
        return a.length == 0 && b.length == 0;
    }
    return [a isEqualToString:b];
}

/* The entry in `model` that is still exactly `old` (same index, app, filter and target), or nil.
 * Title-exact rules never qualify: the filter modal cannot edit them. */
static SmSettingsRule *sm_settings_live_rule(SmSettingsModel *model, SmSettingsRule *old) {
    if (old == nil || old.bundleId.length == 0 || old.exactTitle.length > 0) {
        return nil;
    }
    for (SmSettingsRule *rule in model.rules) {
        if (rule.index == old.index && rule.bundleId.length > 0
            && [rule.bundleId caseInsensitiveCompare:old.bundleId] == NSOrderedSame && rule.exactTitle.length == 0
            && sm_same_text(rule.titleContains, old.titleContains) && rule.action == old.action
            && rule.workspace == old.workspace) {
            return rule;
        }
    }
    return nil;
}

- (void)cancelInteraction {
    [self.paneView cancelInteraction];
    [self setSidebarHover:nil];
}

- (void)clearHover {
    self.paneView.pointerInside = NO;
    self.paneView.hoverKey = nil;
    [self.paneView setNeedsDisplay:YES];
    [self setSidebarHover:nil];
}

- (void)stopRulesObservers {
    if (_rulesLaunchObserver != nil || _rulesQuitObserver != nil) {
        NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
        if (_rulesLaunchObserver != nil) {
            [nc removeObserver:_rulesLaunchObserver];
            _rulesLaunchObserver = nil;
        }
        if (_rulesQuitObserver != nil) {
            [nc removeObserver:_rulesQuitObserver];
            _rulesQuitObserver = nil;
        }
    }
    _pendingRulesRefresh = NO;
}

- (void)handleWorkspaceAppNotification:(NSNotification *)note {
    if (!self.windowOpen || self.previewMode || self.pane != (NSInteger)SM_SETTINGS_PANE_RULES) {
        return;
    }
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (![app isKindOfClass:NSRunningApplication.class]) {
        return;
    }
    NSString *bundle = app.bundleIdentifier.lowercaseString;
    if (bundle.length == 0) {
        return;
    }
    BOOL relevant = NO;
    for (SmSettingsDefaultFloat *d in self.model.defaultFloats) {
        if (d.overrideMode == SM_SETTINGS_DEFAULT_FLOAT
            && [d.bundleId.lowercaseString isEqualToString:bundle]) {
            relevant = YES;
            break;
        }
    }
    if (!relevant) {
        return;
    }
    self.pendingRulesRefresh = YES;
    [self flushPendingRulesRefresh];
}

- (void)flushPendingRulesRefresh {
    if (!self.pendingRulesRefresh) {
        return;
    }
    if (!self.windowOpen || self.previewMode || self.pane != (NSInteger)SM_SETTINGS_PANE_RULES) {
        self.pendingRulesRefresh = NO;
        return;
    }
    if (self.modalKind != SmSettingsModalNone || [self.paneView isInteracting]) {
        return;
    }
    self.pendingRulesRefresh = NO;
    [self.paneView rebuildLayout];
}

- (void)syncRulesObservers {
    BOOL want = self.windowOpen && !self.previewMode && self.pane == (NSInteger)SM_SETTINGS_PANE_RULES;
    if (!want) {
        [self stopRulesObservers];
        return;
    }
    if (self.rulesLaunchObserver != nil) {
        return;
    }
    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    __weak SmSettingsRootView *weakSelf = self;
    void (^handler)(NSNotification *) = ^(NSNotification *note) {
        [weakSelf handleWorkspaceAppNotification:note];
    };
    self.rulesLaunchObserver = [nc addObserverForName:NSWorkspaceDidLaunchApplicationNotification
                                               object:nil
                                                queue:NSOperationQueue.mainQueue
                                           usingBlock:handler];
    self.rulesQuitObserver = [nc addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                                             object:nil
                                              queue:NSOperationQueue.mainQueue
                                         usingBlock:handler];
}

- (void)resetForClose {
    self.windowOpen = NO;
    [self stopRulesObservers];
    self.pendingRevealSlug = nil;
    [self closeModal];
    [self cancelInteraction];
    [self.paneView clearTransientEffects];
    self.paneView.focusedSlider = nil;
    [self.paneView resetLiftSprings];
    [self clearHover];
}

- (void)applyModel:(SmSettingsModel *)model opening:(BOOL)opening {
    if (model == nil) {
        return;
    }
    if (opening && !self.previewMode) {
        self.windowOpen = YES;
    }
    self.model = model;
    if ([self.hoverKey isEqualToString:@"update"] && ![self updateClickable]) {
        self.hoverKey = nil;
    }
    [self refreshPalette];
    NSInteger target = model.pane != SM_SETTINGS_PANE_KEEP ? (NSInteger)model.pane : self.pane;
    BOOL paneChanged = target != self.pane;
    /* A pane switch or deep link replaces whatever the modal was about. */
    if (!self.previewMode && (paneChanged || (opening && model.highlightSlug.length > 0))) {
        [self closeModal];
    }
    if (paneChanged) {
        self.pendingRulesRefresh = NO;
        [self.paneView cancelInteraction];
        [self.paneView resetLiftSprings];
        self.paneView.focusedSlider = nil;
        self.pendingRevealSlug = nil;
        self.pane = target;
        self.paneView.pane = target;
    }
    [self.paneView applyModel:model];
    if (!self.paneView.dragActive) {
        self.pendingRulesRefresh = NO;
    }
    [self syncRulesObservers];
    [self updateVersionTooltip];
    if (paneChanged) {
        /* After the relayout, so the new document height bounds the scroll. */
        [self scrollToTop];
    }

    if (self.modalKind == SmSettingsModalFilter) {
        SmSettingsModalView *modal = (SmSettingsModalView *)self.modalView;
        SmSettingsRule *old = modal.rule;
        if (old == nil) {
            [modal refilter];
        } else {
            /* Rebind only to the very same rule; anything else edited underneath closes. */
            SmSettingsRule *fresh = sm_settings_live_rule(model, old);
            if (fresh == nil) {
                [self closeModal];
            } else {
                modal.rule = fresh;
                [modal refilter];
            }
        }
    } else if (self.modalKind == SmSettingsModalSearch) {
        [(SmSettingsModalView *)self.modalView refilter];
    }

    if (self.previewMode && opening) {
        [self applyPreviewOverlay:model];
    }
    if (model.highlightSlug.length > 0) {
        self.pendingRevealSlug = model.highlightSlug;
    }
    if (self.pendingRevealSlug.length > 0) {
        BOOL waiting = self.pane == SM_SETTINGS_PANE_ACTIVITY && ![model hasFlag1:SM_SETTINGS_F1_ACTIVITY_LOADED];
        if (!waiting) {
            NSString *slug = self.pendingRevealSlug;
            self.pendingRevealSlug = nil;
            [self revealAnchor:slug];
        }
    }
    [self setNeedsDisplay:YES];
}

- (void)applyPreviewOverlay:(SmSettingsModel *)model {
    switch (model.previewOverlay) {
        case SM_SETTINGS_PREVIEW_SEARCH:
            [self openSearchWithQuery:@"gap"];
            break;
        case SM_SETTINGS_PREVIEW_FILTER: {
            /* An app rule the modal can edit, preferably one that already has a filter. */
            SmSettingsRule *pick = nil;
            for (SmSettingsRule *rule in model.rules) {
                if (rule.bundleId.length == 0 || rule.exactTitle.length > 0) {
                    continue;
                }
                if (rule.titleContains.length > 0) {
                    pick = rule;
                    break;
                }
                if (pick == nil) {
                    pick = rule;
                }
            }
            if (pick != nil) {
                [self openFilterForRule:pick];
            }
            break;
        }
        case SM_SETTINGS_PREVIEW_RECORDING: {
            SmSettingsShortcut *pick = nil;
            for (SmSettingsShortcut *sc in model.shortcuts) {
                if (!sc.recordable || sc.command.length == 0) {
                    continue;
                }
                if ([sc.command isEqualToString:@"back-and-forth"] || [sc.title isEqualToString:@"Previous workspace"]) {
                    pick = sc;
                    break;
                }
                if (pick == nil) {
                    pick = sc;
                }
            }
            if (pick != nil) {
                [self.paneView startRecording:pick.command];
                [self.paneView rebuildLayout];
                /* Scrolled into view without the search highlight: the recording rim is the cue. */
                (void)[self scrollAnchorIntoView:[@"shortcut." stringByAppendingString:pick.command]];
            }
            break;
        }
        default:
            break;
    }
}

- (void)scrollToTop {
    if (self.previewMode) {
        [self.paneView setFrameOrigin:NSZeroPoint];
        [self updateEdgeFades];
        return;
    }
    NSScrollView *scroll = (NSScrollView *)self.container;
    [scroll.contentView scrollToPoint:NSZeroPoint];
    [scroll reflectScrolledClipView:scroll.contentView];
}

- (void)selectPane:(NSInteger)pane notify:(BOOL)notify {
    if (pane < 0 || pane >= (NSInteger)SM_SETTINGS_PANE_COUNT) {
        return;
    }
    BOOL changed = pane != self.pane;
    self.pendingRulesRefresh = NO;
    if (changed) {
        [self.paneView cancelInteraction];
        [self.paneView resetLiftSprings];
        self.paneView.focusedSlider = nil;
        self.pendingRevealSlug = nil;
    }
    self.pane = pane;
    self.paneView.pane = pane;
    [self syncRulesObservers];
    [self.paneView rebuildLayout];
    if (changed) {
        [self scrollToTop];
        if (notify) {
            /* Blood loads Activity on its own when that pane is selected. */
            (void)sm_settings_emit_u8((uint8_t)SM_SETTINGS_CMD_SELECT_PANE, (uint8_t)pane);
        }
    }
    if (!self.previewMode) {
        [self.window makeFirstResponder:self.paneView];
    }
    [self setNeedsDisplay:YES];
}

/* Scrolls `slug`'s anchor into view; returns NO when the pane has no such anchor. */
- (BOOL)scrollAnchorIntoView:(NSString *)slug {
    NSRect r = [self.paneView anchorRect:slug];
    if (NSIsEmptyRect(r)) {
        return NO;
    }
    if (self.previewMode) {
        CGFloat viewport = self.paneView.viewportHeight;
        CGFloat docH = self.paneView.frame.size.height;
        CGFloat off = 0.0;
        if (NSMaxY(r) + 24.0 > viewport) {
            off = fmin(r.origin.y - 24.0, fmax(docH - viewport, 0.0));
        }
        [self.paneView setFrameOrigin:NSMakePoint(0.0, -fmax(off, 0.0))];
        [self updateEdgeFades];
    } else {
        [self.paneView scrollRectToVisible:NSInsetRect(r, 0.0, -28.0)];
    }
    return YES;
}

- (void)revealAnchor:(NSString *)slug {
    if (self.pane == SM_SETTINGS_PANE_ACTIVITY && ![self.model hasFlag1:SM_SETTINGS_F1_ACTIVITY_LOADED]) {
        /* Activity anchors exist only once it loads: `applyModel:opening:` reveals it then. */
        self.pendingRevealSlug = slug;
        return;
    }
    if ([self scrollAnchorIntoView:slug]) {
        [self.paneView pulseAnchor:slug];
    }
}

/* --- Modals ------------------------------------------------------------- */

- (void)presentModal:(SmSettingsModalView *)modal {
    [self closeModal];
    [self.paneView cancelInteraction];
    self.paneView.focusedSlider = nil;
    [self clearHover];
    modal.frame = self.bounds;
    self.modalView = modal;
    self.modalKind = modal.kind;
    [modal installFieldIfNeeded];
    [modal refilter];
    [self addSubview:modal];
    [modal relayout];
    if (modal.field != nil) {
        [self.window makeFirstResponder:modal.field];
        NSText *editor = modal.field.currentEditor;
        if (editor != nil) {
            editor.selectedRange = NSMakeRange(modal.field.stringValue.length, 0);
        }
        /* The field editor exists only now: give it the caret color too. */
        [modal applyFieldStyle];
    }
    [self.paneView setNeedsDisplay:YES];
}

- (void)openSearchWithQuery:(NSString *)query {
    SmSettingsModalView *modal = [[SmSettingsModalView alloc] initWithFrame:self.bounds];
    modal.root = self;
    modal.kind = SmSettingsModalSearch;
    modal.previewMode = self.previewMode;
    modal.query = query;
    modal.selected = 0;
    modal.hoverRow = -1;
    [self presentModal:modal];
}

- (void)openSearch {
    [self openSearchWithQuery:@""];
}

- (void)openFilterForRule:(SmSettingsRule *)rule {
    /* Bind to the current model's entry: a rule from an older snapshot never pairs with a newer revision. */
    SmSettingsRule *live = sm_settings_live_rule(self.model, rule);
    if (live == nil) {
        return;
    }
    SmSettingsModalView *modal = [[SmSettingsModalView alloc] initWithFrame:self.bounds];
    modal.root = self;
    modal.kind = SmSettingsModalFilter;
    modal.previewMode = self.previewMode;
    modal.rule = live;
    modal.query = live.titleContains.length > 0 ? live.titleContains : (self.previewMode ? @"Inbox" : @"");
    modal.hoverRow = -1;
    [self presentModal:modal];
}

- (void)openFilterToAddBundle:(NSString *)bundleId action:(uint8_t)action workspace:(uint8_t)workspace {
    if (bundleId.length == 0) {
        return;
    }
    SmSettingsModalView *modal = [[SmSettingsModalView alloc] initWithFrame:self.bounds];
    modal.root = self;
    modal.kind = SmSettingsModalFilter;
    modal.previewMode = self.previewMode;
    modal.rule = nil;
    modal.bundleId = bundleId;
    modal.addAction = action;
    modal.addWorkspace = action == SM_SETTINGS_RULE_ROUTE ? workspace : 0u;
    modal.query = @"";
    modal.hoverRow = -1;
    [self presentModal:modal];
}

- (void)closeModal {
    SmSettingsModalView *modal = (SmSettingsModalView *)self.modalView;
    if (modal == nil) {
        return;
    }
    self.modalView = nil;
    self.modalKind = SmSettingsModalNone;
    NSTextField *field = modal.field;
    if (field != nil) {
        /* End editing while the field is still in the window, and drop the delegate so no
         * late callback reaches a modal that is going away. */
        field.delegate = nil;
        if (!self.previewMode && self.window != nil && field.currentEditor != nil) {
            [self.window makeFirstResponder:self.paneView];
        }
        [field abortEditing];
    }
    [modal removeFromSuperview];
    if (!self.previewMode && self.window != nil) {
        [self.window makeFirstResponder:self.paneView];
    }
    [self flushPendingRulesRefresh];
    [self setNeedsDisplay:YES];
}

/* --- Events ------------------------------------------------------------- */

- (NSString *)sidebarKeyAt:(NSPoint)p {
    if (p.x >= SM_DS_SIDEBAR_W) {
        return nil;
    }
    if (NSMouseInRect(p, [self searchRect], YES)) {
        return @"search";
    }
    for (NSInteger i = 0; i < (NSInteger)SM_SETTINGS_PANE_COUNT; i++) {
        /* Rows meet halfway, so the gap between them never goes dead. */
        if (NSMouseInRect(p, NSInsetRect([self navRect:i], 0.0, -SM_DS_NAV_ROW_GAP / 2.0), YES)) {
            return [NSString stringWithFormat:@"nav.%ld", (long)i];
        }
    }
    if ([self updateClickable] && NSMouseInRect(p, [self updateRect], YES)) {
        return @"update";
    }
    if ([self configVisible] && NSMouseInRect(p, [self configRect], YES)) {
        return @"config";
    }
    if (NSMouseInRect(p, [self creditRect], YES)) {
        return @"credit";
    }
    return nil;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.previewMode) {
        return;
    }
    if (self.trackingArea != nil) {
        [self removeTrackingArea:self.trackingArea];
    }
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
          owner:self
       userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)setSidebarHover:(NSString *)key {
    BOOL same = (key == nil && self.hoverKey == nil) || (key != nil && [key isEqualToString:self.hoverKey]);
    if (!same) {
        self.hoverKey = key;
        [self setNeedsDisplayInRect:NSMakeRect(0.0, 0.0, SM_DS_SIDEBAR_W, self.bounds.size.height)];
    }
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    [self setSidebarHover:self.modalKind == SmSettingsModalNone ? [self sidebarKeyAt:p] : nil];
}

- (void)mouseExited:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    [self setSidebarHover:nil];
}

- (void)rightMouseDown:(NSEvent *)event {
    if (!self.previewMode && self.paneView.keyboardFocus) {
        self.paneView.keyboardFocus = NO;
        [self.paneView setNeedsDisplay:YES];
    }
    [super rightMouseDown:event];
}

- (void)mouseDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (self.paneView.keyboardFocus) {
        self.paneView.keyboardFocus = NO;
        [self.paneView setNeedsDisplay:YES];
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSString *key = [self sidebarKeyAt:p];
    if (key != nil) {
        /* Any sidebar click ends a recording (before Finder or a browser takes focus). */
        [self.paneView stopRecordingAndNotify:YES];
    }
    if ([key isEqualToString:@"search"]) {
        [self openSearch];
        return;
    }
    if ([key hasPrefix:@"nav."]) {
        [self selectPane:[key substringFromIndex:4].integerValue notify:YES];
        return;
    }
    if ([key isEqualToString:@"update"]) {
        SmSidebarUpdateSpec spec = sm_sidebar_update_spec(
            self.model.updateStatus, self.model.updateDetail.length > 0
        );
        if (spec.select_general) {
            [self selectPane:(NSInteger)SM_SETTINGS_PANE_GENERAL notify:YES];
        }
        if (spec.reveal_updates) {
            [self revealAnchor:@"updates"];
        }
        if (spec.emit_cmd != 0u) {
            (void)sm_settings_emit(spec.emit_cmd);
        }
        return;
    }
    if ([key isEqualToString:@"config"]) {
        (void)sm_settings_emit((uint8_t)SM_SETTINGS_CMD_OPEN_CONFIG);
        return;
    }
    if ([key isEqualToString:@"credit"]) {
        NSURL *url = [NSURL URLWithString:@"https://opencode.ai"];
        if (url != nil) {
            [[NSWorkspace sharedWorkspace] openURL:url];
        }
        return;
    }
    if (NSPointInRect(p, self.bounds) && (p.x < SM_DS_SIDEBAR_W || p.y < SM_DS_PAGE_CLIP_Y)) {
        [self.paneView stopRecordingAndNotify:YES];
        [self.window performWindowDragWithEvent:event];
        return;
    }
    [super mouseDown:event];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (self.previewMode || event.type != NSEventTypeKeyDown) {
        return [super performKeyEquivalent:event];
    }
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift
        | NSEventModifierFlagOption | NSEventModifierFlagControl);
    NSString *chars = event.charactersIgnoringModifiers.lowercaseString;
    BOOL cmdOnly = flags == NSEventModifierFlagCommand;
    if (cmdOnly && ([chars isEqualToString:@"k"] || [chars isEqualToString:@"f"])) {
        if (self.modalKind == SmSettingsModalSearch) {
            [self closeModal];
        } else {
            [self openSearch];
        }
        return YES;
    }
    if (self.modalKind != SmSettingsModalNone) {
        return [super performKeyEquivalent:event];
    }
    if (cmdOnly && chars.length == 1) {
        unichar c = [chars characterAtIndex:0];
        if (c >= '1' && c <= '7') {
            [self selectPane:(NSInteger)(c - '1') notify:YES];
            return YES;
        }
        if (c == '/') {
            [self selectPane:SM_SETTINGS_PANE_SHORTCUTS notify:YES];
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 53) {
        [self cancelOperation:nil];
        return;
    }
    [super keyDown:event];
}

- (void)cancelOperation:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    if (self.modalKind != SmSettingsModalNone) {
        [self closeModal];
        return;
    }
    if (self.paneView.dragActive || self.paneView.pressKey != nil) {
        /* Esc mid-drag drops the chip back where it was. */
        [self.paneView cancelInteraction];
        return;
    }
    if (self.paneView.recordingCommand != nil) {
        [self.paneView stopRecordingAndNotify:YES];
        return;
    }
    if (self.paneView.focusedSlider != nil) {
        self.paneView.focusedSlider = nil;
        [self.paneView setNeedsDisplay:YES];
    }
}

/* --- Drawing ------------------------------------------------------------ */

- (void)drawNavRow:(CGContextRef)ctx rect:(NSRect)r symbol:(NSString *)symbol title:(NSString *)title
          selected:(BOOL)selected hot:(BOOL)hot {
    SmSettingsPalette pal = self.pal;
    if (selected) {
        sm_settings_fill_round(ctx, r, SM_DS_R_NAV, pal.wash_selected);
        sm_settings_rim(ctx, r, SM_DS_R_NAV, pal.card_rim_top, sm_settings_alpha(pal.card_rim_bottom, 0.5));
    } else if (hot) {
        sm_settings_fill_round(ctx, r, SM_DS_R_NAV, pal.wash_hover);
    }
    NSRect glyph = NSMakeRect(r.origin.x + 8.0, NSMidY(r) - SM_DS_NAV_TILE / 2.0, SM_DS_NAV_TILE, SM_DS_NAV_TILE);
    sm_settings_symbol(ctx, symbol, glyph, 13.0, NSFontWeightMedium,
        selected ? pal.accent_ink : (hot ? pal.label_primary : pal.label_secondary));
    CGFloat tx = NSMaxX(glyph) + 8.0;
    sm_settings_text_line(title, sm_settings_font(13.0, NSFontWeightMedium),
        (selected || hot) ? pal.label_primary : sm_draw_mix(pal.label_secondary, pal.label_primary, 0.35), tx, NSMidY(r),
        NSMaxX(r) - tx - 6.0, SmSettingsAlignLeft);
}

- (void)drawSidebar:(CGContextRef)ctx {
    SmSettingsPalette pal = self.pal;
    BOOL live = !self.previewMode;

    NSRect sr = [self searchRect];
    BOOL srHot = live && [self.hoverKey isEqualToString:@"search"];
    sm_settings_fill_round(ctx, sr, SM_DS_R_NAV, pal.is_light ? pal.control_well : pal.tonal);
    if (srHot) {
        sm_settings_fill_round(ctx, sr, SM_DS_R_NAV, pal.wash_hover);
    }
    sm_settings_rim(ctx, sr, SM_DS_R_NAV, pal.well_rim_top, pal.well_rim_bottom);
    CGFloat scy = NSMidY(sr);
    sm_settings_symbol(ctx, @"magnifyingglass", NSMakeRect(sr.origin.x + 9.0, scy - 6.5, 13.0, 13.0), 11.5, NSFontWeightMedium,
        pal.label_secondary);
    sm_settings_text_line(@"Search", sm_settings_font(12.5, NSFontWeightRegular), srHot ? pal.label_primary : pal.label_secondary,
        sr.origin.x + 29.0, scy, sr.size.width - 70.0, SmSettingsAlignLeft);
    CGFloat kw = sm_settings_key_hint_w(@"⌘K");
    sm_settings_draw_key_hint(ctx, NSMakeRect(NSMaxX(sr) - 5.5 - kw, scy - SM_DS_KEY_HINT_H / 2.0, kw, SM_DS_KEY_HINT_H), @"⌘K", pal);

    for (NSInteger i = 0; i < (NSInteger)SM_SETTINGS_PANE_COUNT; i++) {
        BOOL hot = live && [self.hoverKey isEqualToString:[NSString stringWithFormat:@"nav.%ld", (long)i]];
        [self drawNavRow:ctx rect:[self navRect:i] symbol:sm_settings_pane_symbol(i) title:sm_settings_pane_title(i)
                selected:i == self.pane hot:hot];
    }

    if ([self updateVisible]) {
        NSRect ur = [self updateRect];
        BOOL clickable = [self updateClickable];
        BOOL hot = live && clickable && [self.hoverKey isEqualToString:@"update"];
        if (hot) {
            sm_settings_fill_round(ctx, ur, SM_DS_R_NAV, pal.wash_hover);
        }
        SmSidebarUpdateSpec spec = sm_sidebar_update_spec(
            self.model.updateStatus, self.model.updateDetail.length > 0
        );
        NSString *label = spec.label;
        BOOL hasDot = spec.dot != SmSidebarUpdateDotNone;
        SmDrawColor dotColor = spec.dot == SmSidebarUpdateDotWarning ? pal.warning : pal.accent;
        CGFloat ucy = NSMidY(ur);
        NSRect tile = NSMakeRect(ur.origin.x + 8.0, ucy - SM_DS_NAV_TILE / 2.0, SM_DS_NAV_TILE, SM_DS_NAV_TILE);
        if (hasDot) {
            sm_settings_dot(ctx, NSMidX(tile), ucy, SM_DS_DOT, dotColor);
        } else {
            sm_settings_symbol(ctx, @"arrow.triangle.2.circlepath", tile, 12.0, NSFontWeightRegular,
                hot ? pal.label_primary : pal.label_tertiary);
        }
        SmDrawColor labelInk = !clickable ? pal.label_tertiary : (hot ? pal.label_primary : pal.label_secondary);
        CGFloat textX = ur.origin.x + 8.0 + SM_DS_NAV_TILE + 8.0;
        sm_settings_text_line(label, sm_settings_font(12.0, NSFontWeightRegular), labelInk,
            textX, ucy, NSMaxX(ur) - 8.0 - textX, SmSettingsAlignLeft);
    }

    if ([self configVisible]) {
        NSRect cr = [self configRect];
        BOOL hot = live && [self.hoverKey isEqualToString:@"config"];
        if (hot) {
            sm_settings_fill_round(ctx, cr, SM_DS_R_NAV, pal.wash_hover);
        }
        CGFloat ccy = NSMidY(cr);
        sm_settings_symbol(ctx, @"doc.text", NSMakeRect(cr.origin.x + 8.0, ccy - SM_DS_NAV_TILE / 2.0, SM_DS_NAV_TILE, SM_DS_NAV_TILE),
            12.0, NSFontWeightRegular, hot ? pal.label_primary : pal.label_tertiary);
        sm_settings_text_line(@"Open config.toml", sm_settings_font(12.0, NSFontWeightRegular),
            hot ? pal.label_primary : pal.label_secondary, cr.origin.x + 8.0 + SM_DS_NAV_TILE + 8.0, ccy, cr.size.width - 64.0,
            SmSettingsAlignLeft);
        sm_settings_symbol(ctx, @"arrow.up.right", NSMakeRect(NSMaxX(cr) - 20.0, ccy - 5.0, 10.0, 10.0), 8.5, NSFontWeightSemibold,
            sm_settings_alpha(pal.label_tertiary, hot ? 1.0 : 0.7));
    }

    sm_settings_hairline(ctx, SM_DS_NAV_INSET, [self footerTop], SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, pal.row_sep);
    NSRect icon = [self footerIconRect];
    sm_settings_draw_app_mark(ctx, icon, self.appIcon);
    CGFloat fx = NSMaxX(icon) + 9.0;
    CGFloat fw = SM_DS_SIDEBAR_W - fx - 8.0;
    CGFloat productY = NSMidY(icon) - 7.5;
    NSFont *productFont = sm_settings_font(12.0, NSFontWeightMedium);
    CGFloat productW = fmin(ceil(sm_draw_text_width(kSmProductName, productFont)), fw);
    sm_settings_text_line(kSmProductName, productFont, pal.label_primary, fx, productY, productW + 1.0, SmSettingsAlignLeft);
    NSRect vr = [self versionRect];
    sm_settings_text_line(self.model.version, sm_settings_tabular_font(11.0, NSFontWeightRegular), pal.label_tertiary,
        vr.origin.x, productY + 0.35, vr.size.width, SmSettingsAlignLeft);
    NSRect credit = [self creditRect];
    BOOL creditHot = live && [self.hoverKey isEqualToString:@"credit"];
    if (creditHot) {
        sm_settings_fill_round(ctx, credit, 5.0, pal.wash_hover);
    }
    SmDrawColor creditInk = creditHot ? pal.label_primary : pal.label_tertiary;
    CGFloat leadW = sm_credit_lead_w();
    sm_settings_text_line(kSmCreditLead, sm_settings_font(10.5, NSFontWeightRegular), creditInk, fx, NSMidY(credit), fw,
        SmSettingsAlignLeft);
    sm_settings_text_line(kSmCreditName, sm_settings_font(10.5, NSFontWeightMedium), creditInk, fx + leadW, NSMidY(credit),
        fw - leadW, SmSettingsAlignLeft);

    if (self.previewMode) {
        /* Where macOS 27 puts the real buttons for this window style. */
        const SmDrawColor lights[3] = { pal.traffic_close, pal.traffic_min, pal.traffic_zoom };
        for (int i = 0; i < 3; i++) {
            CGFloat cx = 26.0 + 23.0 * (CGFloat)i;
            sm_settings_dot(ctx, cx, SM_DS_HEADER_CY, 14.0, lights[i]);
            sm_settings_stroke_inside(ctx, NSMakeRect(cx - 7.0, SM_DS_HEADER_CY - 7.0, 14.0, 14.0), 7.0, sm_settings_pixel(ctx),
                sm_draw_black(0.12));
        }
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    SM_SETTINGS_UNUSED(dirtyRect);
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL) {
        return;
    }
    SmSettingsPalette pal = self.pal;
    CGFloat scale = 1.0;
    sm_draw_metrics_for_view(self.previewMode ? nil : self, ctx, 1.0, NULL, &scale);
    NSSize s = self.bounds.size;
    sm_draw_set_fill(ctx, pal.window_bg);
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, s.width, s.height));
    NSRect sheet = [self sheetRect];
    sm_settings_shadow(ctx, sheet, SM_DS_R_BODY, 1.0, 4.0, pal.card_shadow, scale);
    sm_settings_fill_round(ctx, sheet, SM_DS_R_BODY, pal.page_bg);
    sm_settings_rim(ctx, sheet, SM_DS_R_BODY, pal.sheet_rim, sm_settings_alpha(pal.sheet_rim, 0.7));
    sm_settings_text_tracked(sm_settings_pane_title(self.pane), sm_settings_font(18.0, NSFontWeightSemibold), pal.label_primary,
        -0.25, [self columnXInRoot], SM_DS_HEADER_CY);
    [self drawSidebar:ctx];
}

@end
