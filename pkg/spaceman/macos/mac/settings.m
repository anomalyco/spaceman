/* Native Settings window: controller, app main menu, lifecycle, C entry points, and the
 * headless preview builder used by `preview.m`. Model/wire code, search, modals, and the
 * root view live under `settings/`.
 *
 * Privacy: the payload carries only user-authored `config.toml` matchers and display
 * metadata. Nothing here reads `config.toml`, `window-memory.json`, or live window titles,
 * and no settings content is ever logged.
 */
#include "settings/shared.h"

/* ------------------------------------------------------------------------- */
/* Window & controller                                                       */
/* ------------------------------------------------------------------------- */

@interface SmSettingsController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) SmSettingsRootView *root;
@property(nonatomic, assign) BOOL pendingMakeKey;
@property(nonatomic, strong) id activeObserver;
- (int32_t)applyModel:(SmSettingsModel *)model;
@end

static SmSettingsController *g_settings_controller = nil;

/* Dedicated singleton target for the shared app menu so Cmd+, and Cmd+Q work even
 * when the Setup Tour opens before `SmSettingsController` has been created. */
@interface SmAppMenuTarget : NSObject
- (void)showSettingsFromMenu:(id)sender;
- (void)quitFromMenu:(id)sender;
@end

@implementation SmAppMenuTarget

- (void)showSettingsFromMenu:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    SmSettingsController *controller = g_settings_controller;
    NSWindow *win = controller != nil ? controller.window : nil;
    if (win == nil || !(win.isVisible || win.isMiniaturized)) {
        /* Closed or not yet created: ask Blood to open Settings so the window gets a fresh model. */
        const uint8_t payload[2] = { (uint8_t)SM_STATUS_CMD_OPEN_SETTINGS, (uint8_t)SM_WORKSPACE_NONE };
        (void)sm_event_push((uint16_t)SM_EVENT_STATUS_ACTION, 0, payload, (uint32_t)sizeof payload, true);
        return;
    }
    [win makeKeyAndOrderFront:nil];
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    }
}

- (void)quitFromMenu:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    (void)sm_settings_emit((uint8_t)SM_SETTINGS_CMD_QUIT);
}

@end

void sm_install_app_main_menu(void) {
    static BOOL installed = NO;
    static SmAppMenuTarget *target = nil;
    NSApplication *app = NSApp;
    if (installed || app == nil) {
        return;
    }
    installed = YES;
    if (app.mainMenu != nil && app.mainMenu.numberOfItems > 0) {
        return;
    }
    if (target == nil) {
        target = [[SmAppMenuTarget alloc] init];
    }
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@"Main"];

    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"Spaceman" action:NULL keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Spaceman"];
    [appMenu addItemWithTitle:@"About Spaceman" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *settings = [appMenu addItemWithTitle:@"Settings…" action:@selector(showSettingsFromMenu:) keyEquivalent:@","];
    settings.target = target;
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Hide Spaceman" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    /* Blood owns shutdown (it restores parked windows first), so Quit asks it instead of
     * calling `terminate:`, which the app delegate cancels. */
    NSMenuItem *quit = [appMenu addItemWithTitle:@"Quit Spaceman" action:@selector(quitFromMenu:) keyEquivalent:@"q"];
    quit.target = target;
    appItem.submenu = appMenu;
    [mainMenu addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:NULL keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:NSSelectorFromString(@"undo:") keyEquivalent:@"z"];
    NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:NSSelectorFromString(@"redo:") keyEquivalent:@"z"];
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;
    [mainMenu addItem:editItem];

    NSMenuItem *windowItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:NULL keyEquivalent:@""];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [windowMenu addItem:[NSMenuItem separatorItem]];
    [windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    windowItem.submenu = windowMenu;
    [mainMenu addItem:windowItem];

    app.mainMenu = mainMenu;
    app.windowsMenu = windowMenu;
}

@implementation SmSettingsController

- (void)ensureWindow {
    if (self.window != nil) {
        return;
    }
    NSRect rect = NSMakeRect(0.0, 0.0, SM_DS_WINDOW_W, SM_DS_WINDOW_H);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    win.titlebarAppearsTransparent = YES;
    win.titleVisibility = NSWindowTitleHidden;
    win.title = @"Spaceman";
    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"spaceman.unified"];
    win.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    if (@available(macOS 11.0, *)) {
        win.toolbarStyle = NSWindowToolbarStyleUnified;
    }
    win.toolbar = toolbar;
    [win setContentSize:rect.size];
    win.contentMinSize = NSMakeSize(SM_DS_MIN_W, SM_DS_MIN_H);
    win.collectionBehavior |= NSWindowCollectionBehaviorMoveToActiveSpace;
    win.releasedWhenClosed = NO;
    win.movableByWindowBackground = NO;
    win.acceptsMouseMovedEvents = YES;
    win.opaque = YES;
    win.backgroundColor = sm_draw_nscolor(sm_settings_palette(NO).window_bg);
    win.delegate = self;

    SmSettingsRootView *root = [[SmSettingsRootView alloc] initWithFrame:rect previewMode:NO];
    root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    win.contentView = root;
    win.initialFirstResponder = root.paneView;
    [win center];
    [win setFrameAutosaveName:@"SpacemanSettings"];
    self.window = win;
    self.root = root;
    __weak SmSettingsController *weakSelf = self;
    self.activeObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidBecomeActiveNotification
                    object:NSApp
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    SM_SETTINGS_UNUSED(note);
                    SmSettingsController *strongSelf = weakSelf;
                    if (strongSelf == nil || !strongSelf.pendingMakeKey) {
                        return;
                    }
                    strongSelf.pendingMakeKey = NO;
                    if (strongSelf.window != nil && strongSelf.window.isVisible) {
                        [strongSelf.window makeKeyAndOrderFront:nil];
                        [strongSelf.window makeMainWindow];
                    }
                }];
}

- (void)dealloc {
    if (_activeObserver != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:_activeObserver];
    }
}

- (int32_t)applyModel:(SmSettingsModel *)model {
    switch (model.op) {
        case SM_SETTINGS_OP_OPEN: {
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
            [NSApp activate];
            if (!NSApp.isActive || !self.window.isKeyWindow) {
                /* Cooperative `-[NSApplication activate]` is declined when a deep link
                 * arrives over `control.sock` without the caller yielding activation. */
                self.pendingMakeKey = YES;
                NSInteger winNum = self.window.windowNumber;
                sm_focus_activate_own_window(winNum > 0 ? (CGWindowID)winNum : 0u);
                [self.window makeKeyAndOrderFront:nil];
                [self.window makeMainWindow];
            } else {
                self.pendingMakeKey = NO;
            }
            return SM_OK;
        }
        case SM_SETTINGS_OP_UPDATE: {
            if (self.window == nil || !(self.window.isVisible || self.window.isMiniaturized)) {
                return SM_OK;
            }
            [self.root applyModel:model opening:NO];
            return SM_OK;
        }
        case SM_SETTINGS_OP_CLOSE:
        default: {
            if (self.window != nil && (self.window.isVisible || self.window.isMiniaturized)) {
                [self.window close];
            }
            return SM_OK;
        }
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    self.pendingMakeKey = NO;
    [self.root resetForClose];
    (void)sm_settings_emit((uint8_t)SM_SETTINGS_CMD_CLOSED);
    if (!sm_onboarding_is_visible() && NSApp.activationPolicy != NSApplicationActivationPolicyAccessory) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    [self.root cancelInteraction];
    [self.root clearHover];
}

@end

/* ------------------------------------------------------------------------- */
/* C entry points                                                            */
/* ------------------------------------------------------------------------- */

int32_t spaceman_mac_settings_apply(const uint8_t *payload, uint64_t payload_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (payload == NULL && payload_len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmSettingsModel *model = sm_settings_decode(payload, (size_t)payload_len);
        if (model == nil) {
            sm_log("settings: ignored a malformed settings payload (%llu bytes)", (unsigned long long)payload_len);
            return SM_ERR_INVALID;
        }
        if (g_settings_controller == nil) {
            if (model.op != SM_SETTINGS_OP_OPEN) {
                return SM_OK;
            }
            g_settings_controller = [[SmSettingsController alloc] init];
        }
        return [g_settings_controller applyModel:model];
    }
}

bool sm_settings_is_visible(void) {
    if (!sm_is_main_thread()) {
        return false;
    }
    SmSettingsController *controller = g_settings_controller;
    if (controller == nil || controller.window == nil) {
        return false;
    }
    return controller.window.isVisible || controller.window.isMiniaturized;
}

void sm_settings_cancel_tracking(void) {
    if (!sm_is_main_thread()) {
        /* Common modes, so it also runs while a menu or drag is tracking (where a plain
         * main-queue dispatch would wait until tracking ends). */
        CFRunLoopRef main = CFRunLoopGetMain();
        CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
            @autoreleasepool {
                sm_settings_cancel_tracking();
            }
        });
        CFRunLoopWakeUp(main);
        return;
    }
    SmSettingsController *controller = g_settings_controller;
    if (controller == nil || controller.root == nil) {
        return;
    }
    [controller.root cancelInteraction];
}

NSView *sm_preview_build_settings(const uint8_t *payload, size_t len, CGSize size) {
    SmSettingsModel *model = sm_settings_decode(payload, len);
    if (model == nil || model.op == SM_SETTINGS_OP_CLOSE) {
        return nil;
    }
    bool previous = sm_settings_preview_emit_suppressed;
    sm_settings_preview_emit_suppressed = true;
    SmSettingsRootView *root = [[SmSettingsRootView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)
                                                             previewMode:YES];
    NSAppearanceName name = model.appearance == SM_SETTINGS_APPEARANCE_LIGHT ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua;
    root.appearance = [NSAppearance appearanceNamed:name];
    [root applyModel:model opening:YES];
    [root relayoutChildren];
    sm_settings_preview_emit_suppressed = previous;
    return root;
}
