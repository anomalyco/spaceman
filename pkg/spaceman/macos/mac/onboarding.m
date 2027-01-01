/* Native AppKit four-step Setup Tour (Onboarding) window (`SM_WIRE_ONBOARDING`, kind 17).
 *
 * Steps: Welcome, Setup (Accessibility + conflicts), Arrange ("Your workspaces"), and Try it
 * (464x290 miniature desktop in `onboarding_stage.m` + prompt card + modifier/login options).
 *
 * Single flipped, custom-drawn `SmOnboardingRootView` built from an immutable decoded
 * `SmOnboardingModel`, so the live window and the headless 2x `preview.m` renderer draw
 * identical pixels with zero `NSWindow` or `NSApp` calls in preview mode.
 *
 * Privacy invariant: zero observed window titles, `AXDocument` paths, or `window-memory.json`
 * entries ever enter this file's models, wire payloads, logs, tooltips, or snapshots.
 */
#include "onboarding/shared.h"

SM_OB_HIDDEN bool sm_ob_preview_suppressed = false;

/* ------------------------------------------------------------------------- */
/* Window & controller                                                       */
/* ------------------------------------------------------------------------- */

@interface SmOnboardingController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) SmOnboardingRootView *root;
@property(nonatomic, assign) BOOL pendingMakeKey;
@property(nonatomic, strong) id activeObserver;
- (int32_t)applyModel:(SmOnboardingModel *)model;
@end

static SmOnboardingController *g_onboarding_controller = nil;

SM_OB_HIDDEN void sm_ob_position_traffic_lights(NSWindow *win) {
    if (win == nil) {
        return;
    }
    const NSWindowButton kinds[3] = { NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton };
    for (int i = 0; i < 3; i++) {
        NSButton *btn = [win standardWindowButton:kinds[i]];
        NSView *superview = btn.superview;
        if (btn == nil || superview == nil) {
            continue;
        }
        NSRect f = btn.frame;
        CGFloat x = SM_OB_TRAFFIC_X + 20.0 * (CGFloat)i;
        CGFloat y = superview.isFlipped
            ? SM_OB_TRAFFIC_Y
            : (superview.bounds.size.height - SM_OB_TRAFFIC_Y - f.size.height);
        [btn setFrameOrigin:NSMakePoint(x, y)];
    }
}

@implementation SmOnboardingController

- (void)ensureWindow {
    if (self.window != nil) {
        return;
    }
    NSRect rect = NSMakeRect(0.0, 0.0, SM_OB_WIN_W, SM_OB_WIN_H);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    win.titlebarAppearsTransparent = YES;
    win.titleVisibility = NSWindowTitleHidden;
    win.title = @"Spaceman Setup";
    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"spaceman.onboarding.unified"];
    win.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    if (@available(macOS 11.0, *)) {
        win.toolbarStyle = NSWindowToolbarStyleUnified;
    }
    win.toolbar = toolbar;
    [win setContentSize:rect.size];
    win.contentMinSize = NSMakeSize(SM_OB_MIN_W, SM_OB_MIN_H);
    win.collectionBehavior |= NSWindowCollectionBehaviorMoveToActiveSpace;
    win.releasedWhenClosed = NO;
    win.movableByWindowBackground = NO;
    win.acceptsMouseMovedEvents = YES;
    win.opaque = YES;
    win.backgroundColor = sm_draw_nscolor(sm_settings_palette(NO).window_bg);
    win.delegate = self;

    SmOnboardingRootView *root = [[SmOnboardingRootView alloc] initWithFrame:rect previewMode:NO];
    root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    win.contentView = root;
    win.initialFirstResponder = root;
    [win center];
    sm_ob_position_traffic_lights(win);
    self.window = win;
    self.root = root;

    __weak SmOnboardingController *weakSelf = self;
    self.activeObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidBecomeActiveNotification
                    object:NSApp
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    SM_SETTINGS_UNUSED(note);
                    SmOnboardingController *strongSelf = weakSelf;
                    if (strongSelf == nil || !strongSelf.pendingMakeKey) {
                        return;
                    }
                    strongSelf.pendingMakeKey = NO;
                    if (strongSelf.window != nil && strongSelf.window.isVisible) {
                        [strongSelf.window makeKeyAndOrderFront:nil];
                        [strongSelf.window makeMainWindow];
                        [strongSelf.window makeFirstResponder:strongSelf.root];
                    }
                }];
}

- (void)dealloc {
    if (_activeObserver != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:_activeObserver];
    }
}

- (int32_t)applyModel:(SmOnboardingModel *)model {
    switch (model.op) {
        case SM_ONBOARDING_OP_OPEN: {
            if (NSApp == nil) {
                return SM_ERR_UNAVAILABLE;
            }
            sm_install_app_main_menu();
            [self ensureWindow];
            if (NSApp.activationPolicy != NSApplicationActivationPolicyRegular) {
                [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            }
            [self.root applyModel:model opening:YES];
            [self.window makeKeyAndOrderFront:nil];
            [self.window makeFirstResponder:self.root];
            sm_ob_position_traffic_lights(self.window);
            [NSApp activate];
            if (!NSApp.isActive || !self.window.isKeyWindow) {
                self.pendingMakeKey = YES;
                NSInteger winNum = self.window.windowNumber;
                sm_focus_activate_own_window(winNum > 0 ? (CGWindowID)winNum : 0u);
                [self.window makeKeyAndOrderFront:nil];
                [self.window makeMainWindow];
                [self.window makeFirstResponder:self.root];
            } else {
                self.pendingMakeKey = NO;
            }
            return SM_OK;
        }
        case SM_ONBOARDING_OP_UPDATE: {
            if (self.window == nil || !(self.window.isVisible || self.window.isMiniaturized)) {
                return SM_OK;
            }
            [self.root applyModel:model opening:NO];
            if (model.step == SM_ONBOARDING_STEP_TRY_IT && self.window.isKeyWindow) {
                [self.window makeFirstResponder:self.root];
            }
            return SM_OK;
        }
        case SM_ONBOARDING_OP_CLOSE:
        default: {
            if (self.window != nil && (self.window.isVisible || self.window.isMiniaturized)) {
                [self.window close];
            }
            return SM_OK;
        }
    }
}

- (void)windowDidResize:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    sm_ob_position_traffic_lights(self.window);
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    sm_ob_position_traffic_lights(self.window);
    [self.window makeFirstResponder:self.root];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    sm_ob_position_traffic_lights(self.window);
    [self.root cancelInteraction];
    [self.root clearHeldModifiers];
    self.root.hoverKey = nil;
    [self.root setNeedsDisplay:YES];
}

- (void)windowWillClose:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    self.pendingMakeKey = NO;
    [self.root resetForClose];
    sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_CLOSED);
    if (!sm_settings_is_visible() && NSApp.activationPolicy != NSApplicationActivationPolicyAccessory) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
}

@end

/* ------------------------------------------------------------------------- */
/* C entry points                                                            */
/* ------------------------------------------------------------------------- */

bool sm_onboarding_is_visible(void) {
    if (!sm_is_main_thread()) {
        return false;
    }
    SmOnboardingController *c = g_onboarding_controller;
    if (c == nil || c.window == nil) {
        return false;
    }
    return c.window.isVisible || c.window.isMiniaturized;
}

int32_t spaceman_mac_onboarding_apply(const uint8_t *data, uint64_t len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (data == NULL && len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmOnboardingModel *model = sm_ob_decode(data, (size_t)len);
        if (model == nil) {
            sm_log("onboarding: ignored a malformed onboarding payload (%llu bytes)", (unsigned long long)len);
            return SM_ERR_INVALID;
        }
        if (g_onboarding_controller == nil) {
            if (model.op != SM_ONBOARDING_OP_OPEN) {
                return SM_OK;
            }
            g_onboarding_controller = [[SmOnboardingController alloc] init];
        }
        return [g_onboarding_controller applyModel:model];
    }
}

uint8_t spaceman_mac_onboarding_is_key(void) {
    if (!sm_is_main_thread()) {
        return 0u;
    }
    SmOnboardingController *c = g_onboarding_controller;
    if (c == nil || c.window == nil) {
        return 0u;
    }
    return (c.window.isVisible && c.window.isKeyWindow) ? 1u : 0u;
}

void spaceman_mac_onboarding_play_sound(uint8_t cue) {
    /* Live-window only: never plays in headless previews, tests, or when the tour is closed. */
    if (!sm_is_main_thread() || sm_ob_preview_suppressed || !sm_onboarding_is_visible()) {
        return;
    }
    NSString *name = nil;
    if (cue == SM_ONBOARDING_SOUND_TICK) {
        name = @"Tink";
    } else if (cue == SM_ONBOARDING_SOUND_CHIME) {
        name = @"Glass";
    } else {
        return;
    }
    @autoreleasepool {
        NSSound *sound = [NSSound soundNamed:name];
        if (sound != nil) {
            [sound stop];
            sound.volume = 0.3f;
            (void)[sound play];
        }
    }
}

NSView *sm_preview_build_onboarding(const uint8_t *payload, size_t len, CGSize size) {
    SmOnboardingModel *model = sm_ob_decode(payload, len);
    if (model == nil || model.op == SM_ONBOARDING_OP_CLOSE) {
        return nil;
    }
    bool previous = sm_ob_preview_suppressed;
    sm_ob_preview_suppressed = true;
    SmOnboardingRootView *root = [[SmOnboardingRootView alloc]
        initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height) previewMode:YES];
    NSAppearanceName name = model.appearance == SM_SETTINGS_APPEARANCE_LIGHT
        ? NSAppearanceNameAqua
        : NSAppearanceNameDarkAqua;
    root.appearance = [NSAppearance appearanceNamed:name];
    [root applyModel:model opening:YES];
    sm_ob_preview_suppressed = previous;
    return root;
}
