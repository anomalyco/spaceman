/* Shared `CGEventTap` worker thread, passive Option/Command key tap, and active
 * cross-app Option-click guard with its pure parity hook.
 *
 * Ports oracle `src/macos/keys.rs`, `src/macos/option_click.rs`, and `src/option_click.rs`.
 * See `input.m` for the parity contract and privacy invariants.
 */
#include "input/input_shared.h"
#include "spaceman_mac_test.h"

static void *sm_tap_thread_main(void *arg) {
    SmTapThread *t = (SmTapThread *)arg;
    (void)pthread_setname_np(t->name);

    @autoreleasepool {
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        CFRetain(rl);
        CFRunLoopAddSource(rl, t->source, kCFRunLoopCommonModes);
        CGEventTapEnable(t->tap, true);

        /* Signal readiness from inside CFRunLoopRun so CFRunLoopStop can never race entry. */
        CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
            if (t->on_ready != NULL && !atomic_load_explicit(&t->stopping, memory_order_acquire)) {
                t->on_ready();
            }
            pthread_mutex_lock(&t->lock);
            t->run_loop = rl;
            t->ready = true;
            pthread_cond_broadcast(&t->cond);
            pthread_mutex_unlock(&t->lock);
        });
        CFRunLoopWakeUp(rl);

        CFRunLoopRun();

        if (t->on_exit != NULL) {
            t->on_exit();
        }

        /* Guarantee the spawner never hangs if CFRunLoopRun exited unexpectedly early. */
        pthread_mutex_lock(&t->lock);
        if (!t->ready) {
            t->ready = true;
            pthread_cond_broadcast(&t->cond);
        }
        t->run_loop = NULL;
        pthread_mutex_unlock(&t->lock);

        CGEventTapEnable(t->tap, false);
        CFRunLoopRemoveSource(rl, t->source, kCFRunLoopCommonModes);
        CFMachPortInvalidate(t->tap);
        CFRelease(rl);
    }
    return NULL;
}

__attribute__((visibility("hidden")))
void sm_in_tap_thread_stop(SmTapThread *t) {
    atomic_store_explicit(&t->stopping, true, memory_order_release);
    if (t->on_exit != NULL) {
        t->on_exit();
    }
    if (t->tap != NULL) {
        CGEventTapEnable(t->tap, false);
    }
    pthread_mutex_lock(&t->lock);
    CFRunLoopRef rl = t->run_loop;
    if (rl != NULL) {
        CFRetain(rl);
    }
    pthread_mutex_unlock(&t->lock);
    if (rl != NULL) {
        CFRunLoopStop(rl);
        CFRunLoopWakeUp(rl);
        CFRelease(rl);
    }

    (void)pthread_join(t->thread, NULL);
    if (t->on_exit != NULL) {
        t->on_exit();
    }
    if (t->source != NULL) {
        CFRelease(t->source);
        t->source = NULL;
    }
    if (t->tap != NULL) {
        CFRelease(t->tap);
        t->tap = NULL;
    }
    pthread_cond_destroy(&t->cond);
    pthread_mutex_destroy(&t->lock);
}

__attribute__((visibility("hidden")))
int32_t sm_in_tap_thread_start(
    SmTapThread *t,
    const char *name,
    CGEventTapPlacement place,
    CGEventTapOptions options,
    CGEventMask mask,
    CGEventTapCallBack callback,
    void *user_info,
    void (*on_ready)(void),
    void (*on_exit)(void)
) {
    if (pthread_mutex_init(&t->lock, NULL) != 0) {
        return SM_ERR_FAILED;
    }
    if (pthread_cond_init(&t->cond, NULL) != 0) {
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_FAILED;
    }
    t->tap = NULL;
    t->source = NULL;
    t->run_loop = NULL;
    t->name = name;
    t->on_ready = on_ready;
    t->on_exit = on_exit;
    t->ready = false;
    atomic_init(&t->stopping, false);

    CFMachPortRef tap = CGEventTapCreate(
        kCGSessionEventTap, place, options, mask, callback, user_info
    );
    if (tap == NULL) {
        pthread_cond_destroy(&t->cond);
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_PERMISSION;
    }

    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (source == NULL) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        pthread_cond_destroy(&t->cond);
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_FAILED;
    }

    t->tap = tap;
    t->source = source;

    if (pthread_create(&t->thread, NULL, sm_tap_thread_main, t) != 0) {
        t->source = NULL;
        t->tap = NULL;
        CFRelease(source);
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        pthread_cond_destroy(&t->cond);
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_FAILED;
    }

    pthread_mutex_lock(&t->lock);
    while (!t->ready) {
        pthread_cond_wait(&t->cond, &t->lock);
    }
    bool running = (t->run_loop != NULL);
    pthread_mutex_unlock(&t->lock);

    if (!running) {
        sm_in_tap_thread_stop(t);
        return SM_ERR_FAILED;
    }
    return SM_OK;
}

/* ========================================================================= */
/* 3. Passive key tap (dedicated `spaceman-input-tap` thread, zero AppKit)   */
/* ========================================================================= */

typedef struct SmKeyTapState {
    SmTapThread base;
    uint32_t held;
} SmKeyTapState;

static SmKeyTapState *g_key_tap = NULL;
static _Atomic bool g_tap_flags_active = false;
static _Atomic uint32_t g_tap_held_modifiers = 0u;
static _Atomic uint64_t g_tap_flags_seq = 0ull;

static void sm_tap_flags_publish(bool active, uint32_t modifiers) {
    atomic_store_explicit(&g_tap_held_modifiers, active ? modifiers : 0u, memory_order_relaxed);
    atomic_store_explicit(&g_tap_flags_active, active, memory_order_release);
    (void)atomic_fetch_add_explicit(&g_tap_flags_seq, 1ull, memory_order_release);
}

bool sm_input_tap_held_modifiers(uint32_t *out_modifiers, uint64_t *out_seq) {
    uint64_t seq = atomic_load_explicit(&g_tap_flags_seq, memory_order_acquire);
    bool active = atomic_load_explicit(&g_tap_flags_active, memory_order_acquire);
    uint32_t modifiers = atomic_load_explicit(&g_tap_held_modifiers, memory_order_acquire);
    if (out_modifiers != NULL) {
        *out_modifiers = active ? modifiers : 0u;
    }
    if (out_seq != NULL) {
        *out_seq = seq;
    }
    return active;
}

__attribute__((visibility("hidden")))
void sm_in_flags_changed(
    uint32_t was,
    uint32_t now,
    bool *out_option_down,
    bool *out_command_up
) {
    *out_option_down = (now & SM_CARBON_OPTION) != 0u && (was & SM_CARBON_OPTION) == 0u;
    *out_command_up = (was & SM_CARBON_COMMAND) != 0u && (now & SM_CARBON_COMMAND) == 0u;
}

static CGEventRef sm_key_tap_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *user_info
) {
    (void)proxy;
    SmKeyTapState *state = (SmKeyTapState *)user_info;
    if (state == NULL || atomic_load_explicit(&state->base.stopping, memory_order_acquire)) {
        return event;
    }
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        sm_tap_flags_publish(false, 0u);
        if (state->base.tap != NULL
            && !atomic_load_explicit(&state->base.stopping, memory_order_acquire)) {
            CGEventTapEnable(state->base.tap, true);
        }
        state->held = 0;
        uint8_t sub = (type == kCGEventTapDisabledByTimeout)
            ? SM_KEY_SUB_TAP_DISABLED_TIMEOUT
            : SM_KEY_SUB_TAP_DISABLED_USER;
        sm_in_push_key_event(sub, 0u, 0u, (uint8_t)SM_OPTION_SIDE_NONE);
        return event;
    }
    if (event == NULL) {
        return event;
    }
    CGEventFlags raw_flags = CGEventGetFlags(event);
    uint32_t modifiers = sm_in_carbon_modifiers(raw_flags);
    uint8_t option_side = sm_in_option_side_from_flags(raw_flags);
    if (type == kCGEventFlagsChanged) {
        sm_tap_flags_publish(true, modifiers);
        uint32_t was = state->held;
        state->held = modifiers;
        bool option_down = false;
        bool command_up = false;
        sm_in_flags_changed(was, modifiers, &option_down, &command_up);
        if (option_down) {
            sm_in_push_key_event(SM_KEY_SUB_OPTION_DOWN, 0u, modifiers, option_side);
        }
        if (command_up) {
            sm_in_push_key_event(SM_KEY_SUB_COMMAND_UP, 0u, 0u, (uint8_t)SM_OPTION_SIDE_NONE);
        }
    } else if (type == kCGEventKeyDown
               && (modifiers & SM_CARBON_OPTION) != 0
               && CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0) {
        int64_t raw_code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (raw_code >= 0 && raw_code <= (int64_t)UINT32_MAX) {
            sm_in_push_key_event(SM_KEY_SUB_OPTION_CHORD, (uint32_t)raw_code, modifiers, option_side);
        }
    }
    return event;
}

static void sm_key_tap_on_ready(void) {
    CGEventFlags initial = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState)
        | CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    sm_tap_flags_publish(true, sm_in_carbon_modifiers(initial));
}

static void sm_key_tap_on_exit(void) {
    sm_tap_flags_publish(false, 0u);
}

static void sm_key_tap_stop(void) {
    SmKeyTapState *state = g_key_tap;
    if (state == NULL) {
        return;
    }
    g_key_tap = NULL;
    sm_in_tap_thread_stop(&state->base);
    free(state);
}

int32_t spaceman_mac_keys_set_enabled(uint8_t enabled) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (enabled == 0) {
        sm_key_tap_stop();
        return SM_OK;
    }
    if (g_key_tap != NULL) {
        return SM_OK;
    }

    SmKeyTapState *state = (SmKeyTapState *)calloc(1, sizeof(SmKeyTapState));
    if (state == NULL) {
        return SM_ERR_FAILED;
    }

    CGEventMask mask = (1ULL << kCGEventKeyDown) | (1ULL << kCGEventFlagsChanged);
    int32_t rc = sm_in_tap_thread_start(
        &state->base,
        "spaceman-input-tap",
        kCGTailAppendEventTap,
        kCGEventTapOptionListenOnly,
        mask,
        sm_key_tap_callback,
        state,
        sm_key_tap_on_ready,
        sm_key_tap_on_exit
    );
    if (rc != SM_OK) {
        free(state);
        return rc;
    }
    g_key_tap = state;
    return SM_OK;
}

/* ========================================================================= */
/* 4. Active cross-app Option-click guard + pure parity hook                 */
/* ========================================================================= */

static const char *const kSmSystemChromeOwners[11] = {
    "Dock",
    "Control Center",
    "ControlCenter",
    "SystemUIServer",
    "Notification Center",
    "NotificationCenter",
    "Window Server",
    "WindowServer",
    "Wallpaper",
    "Spotlight",
    "loginwindow",
};

static const char *const kSmSystemChromeBundles[7] = {
    "com.apple.dock",
    "com.apple.controlcenter",
    "com.apple.systemuiserver",
    "com.apple.notificationcenterui",
    "com.apple.Spotlight",
    "com.apple.wallpaper.agent",
    "com.apple.loginwindow",
};

typedef struct SmHitWindow {
    int32_t owner_pid;
    int64_t layer;
    double alpha;
    SmRect frame;
    bool ignores_mouse_events;
    bool has_owner_name;
    const uint8_t *owner_name;
    size_t owner_name_len;
    bool has_bundle_id;
    const uint8_t *bundle_id;
    size_t bundle_id_len;
} SmHitWindow;

static bool sm_rect_contains_i64(SmRect rect, int32_t x, int32_t y) {
    int64_t px = (int64_t)x;
    int64_t py = (int64_t)y;
    int64_t left = (int64_t)rect.x;
    int64_t top = (int64_t)rect.y;
    return px >= left
        && px < left + (int64_t)rect.width
        && py >= top
        && py < top + (int64_t)rect.height;
}

static bool sm_slice_eq_cstr(const uint8_t *bytes, size_t len, const char *lit) {
    size_t lit_len = strlen(lit);
    if (len != lit_len) {
        return false;
    }
    return len == 0 || (bytes != NULL && memcmp(bytes, lit, len) == 0);
}

static bool sm_is_system_chrome(const SmHitWindow *w) {
    if (w->has_owner_name) {
        for (size_t i = 0; i < sizeof(kSmSystemChromeOwners) / sizeof(kSmSystemChromeOwners[0]); i++) {
            if (sm_slice_eq_cstr(w->owner_name, w->owner_name_len, kSmSystemChromeOwners[i])) {
                return true;
            }
        }
    }
    if (w->has_bundle_id) {
        for (size_t i = 0; i < sizeof(kSmSystemChromeBundles) / sizeof(kSmSystemChromeBundles[0]); i++) {
            if (sm_slice_eq_cstr(w->bundle_id, w->bundle_id_len, kSmSystemChromeBundles[i])) {
                return true;
            }
        }
    }
    return false;
}

/* Evaluates one front-to-back window for `OptionClickContext.should_strip_option`.
 * Returns: -1 = keep scanning (continue), 0 = do not strip, 1 = strip Option. */
static int sm_option_click_eval_window(
    const SmHitWindow *w,
    int32_t px,
    int32_t py,
    int32_t frontmost_pid,
    int32_t self_pid
) {
    if (!sm_rect_contains_i64(w->frame, px, py)) {
        return -1;
    }
    if (isnan(w->alpha) || w->alpha <= 0.0) {
        return -1;
    }
    if (w->layer >= SM_LAYER_POPUP_MENU) {
        return 0;
    }
    if (w->owner_pid == self_pid && w->ignores_mouse_events) {
        return -1;
    }
    if (w->layer < 0 || w->layer >= SM_LAYER_DOCK) {
        return 0;
    }
    if (sm_is_system_chrome(w)) {
        return 0;
    }
    return (w->owner_pid > 0 && w->owner_pid != frontmost_pid) ? 1 : 0;
}

/* Payload schema (little-endian, no SMW1 header):
 *   u8 enabled, u8 option_held, u8 option_key (0..2), u8 option_side (0..4),
 *   i32 px, i32 py, u8 has_frontmost, i32 frontmost_pid,
 *   i32 self_pid, u32 strip_count, SmRect strips[strip_count],
 *   u32 win_count, { i32 owner_pid, i64 layer, f64 alpha, SmRect frame,
 *                    u8 ignores_mouse_events, opt_str owner_name, opt_str bundle_id }[]
 * Returns 1 (strip), 0 (keep), or 0xFF on malformed payload. */
SM_TEST_HOOK uint8_t spaceman_mac_test_should_strip_option(const uint8_t *payload, uint64_t payload_len) {
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    uint8_t enabled = 0;
    uint8_t option_held = 0;
    uint8_t option_key = 0;
    uint8_t option_side = 0;
    int32_t px = 0;
    int32_t py = 0;
    uint8_t has_frontmost = 0;
    int32_t frontmost_pid = 0;
    int32_t self_pid = 0;
    uint32_t strip_count = 0;
    if (!sm_read_u8(&r, &enabled)
        || !sm_read_u8(&r, &option_held)
        || !sm_read_u8(&r, &option_key)
        || !sm_read_u8(&r, &option_side)
        || option_key > SM_OPTION_KEY_RIGHT
        || option_side > SM_OPTION_SIDE_UNKNOWN
        || !sm_read_i32(&r, &px)
        || !sm_read_i32(&r, &py)
        || !sm_read_u8(&r, &has_frontmost)
        || !sm_read_i32(&r, &frontmost_pid)
        || !sm_read_i32(&r, &self_pid)
        || !sm_read_u32(&r, &strip_count)) {
        return 0xFFu;
    }
    if (strip_count > sm_reader_remaining(&r) / 16u) {
        return 0xFFu;
    }
    bool in_menu_bar = false;
    for (uint32_t i = 0; i < strip_count; i++) {
        SmRect strip = { 0, 0, 0, 0 };
        if (!sm_read_rect(&r, &strip)) {
            return 0xFFu;
        }
        if (sm_rect_contains_i64(strip, px, py)) {
            in_menu_bar = true;
        }
    }

    uint32_t win_count = 0;
    if (!sm_read_u32(&r, &win_count)) {
        return 0xFFu;
    }
    /* Minimum window record is 4 + 8 + 8 + 16 + 1 + 1 + 1 = 39 bytes. */
    if (win_count > sm_reader_remaining(&r) / 39u) {
        return 0xFFu;
    }

    bool side_ok = (option_key == SM_OPTION_KEY_BOTH)
        || sm_in_option_key_matches(option_key, option_side);
    int decision = (enabled != 0 && option_held != 0 && side_ok && !in_menu_bar && has_frontmost != 0)
        ? -1
        : 0;
    for (uint32_t i = 0; i < win_count; i++) {
        SmHitWindow w;
        memset(&w, 0, sizeof(w));
        uint8_t ignores = 0;
        uint32_t owner_len = 0;
        uint32_t bundle_len = 0;
        if (!sm_read_i32(&r, &w.owner_pid)
            || !sm_read_i64(&r, &w.layer)
            || !sm_read_f64(&r, &w.alpha)
            || !sm_read_rect(&r, &w.frame)
            || !sm_read_u8(&r, &ignores)
            || !sm_read_opt_str(&r, &w.has_owner_name, &w.owner_name, &owner_len)
            || !sm_read_opt_str(&r, &w.has_bundle_id, &w.bundle_id, &bundle_len)) {
            return 0xFFu;
        }
        w.ignores_mouse_events = (ignores != 0);
        w.owner_name_len = (size_t)owner_len;
        w.bundle_id_len = (size_t)bundle_len;
        if (decision < 0) {
            decision = sm_option_click_eval_window(&w, px, py, frontmost_pid, self_pid);
        }
    }
    if (sm_reader_remaining(&r) != 0) {
        return 0xFFu;
    }
    return (decision == 1) ? 1u : 0u;
}

__attribute__((visibility("hidden")))
bool sm_in_cf_dict_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (val == NULL || CFGetTypeID(val) != CFNumberGetTypeID()) {
        return false;
    }
    return CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, out);
}

static double sm_cf_dict_alpha(CFDictionaryRef dict) {
    CFTypeRef val = CFDictionaryGetValue(dict, kCGWindowAlpha);
    if (val == NULL || CFGetTypeID(val) != CFNumberGetTypeID()) {
        return 1.0;
    }
    double alpha = 1.0;
    if (!CFNumberGetValue((CFNumberRef)val, kCFNumberDoubleType, &alpha)) {
        return 1.0;
    }
    return alpha;
}

static bool sm_point_in_menu_bar(int32_t px, int32_t py) {
    NSArray<NSValue *> *strips = sm_menu_bar_strips();
    for (NSValue *value in strips) {
        const char *type = value.objCType;
        if (type == NULL) {
            continue;
        }
        SmRect rect = { 0, 0, 0, 0 };
        if (strcmp(type, @encode(SmRect)) == 0) {
            [value getValue:&rect size:sizeof(rect)];
        } else if (strcmp(type, @encode(NSRect)) == 0 || strcmp(type, @encode(CGRect)) == 0) {
            rect = sm_rect_from_cg(value.rectValue);
        } else {
            continue;
        }
        if (sm_rect_contains_i64(rect, px, py)) {
            return true;
        }
    }
    return false;
}

static bool sm_option_click_frontmost_pid(int32_t *out_pid) {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (app == nil) {
        return false;
    }
    NSString *bundle = app.bundleIdentifier;
    if (bundle != nil && [bundle isEqualToString:@"com.apple.loginwindow"]) {
        return false;
    }
    pid_t pid = app.processIdentifier;
    if (pid <= 0) {
        return false;
    }
    *out_pid = (int32_t)pid;
    return true;
}

static bool sm_own_window_is_interactive(uint32_t window_id, NSArray<NSWindow *> *windows) {
    for (NSWindow *window in windows) {
        if (window.isVisible && !window.ignoresMouseEvents) {
            NSInteger num = window.windowNumber;
            if (num >= 0 && (uint64_t)num == (uint64_t)window_id) {
                return true;
            }
        }
    }
    return false;
}

static bool sm_option_click_should_strip_live(int32_t px, int32_t py, int32_t self_pid) {
    if (sm_point_in_menu_bar(px, py)) {
        return false;
    }
    int32_t frontmost_pid = 0;
    if (!sm_option_click_frontmost_pid(&frontmost_pid)) {
        return false;
    }
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return false;
    }

    NSArray<NSWindow *> *own_windows = nil;
    bool loaded_own = false;
    int decision = -1;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count && decision < 0; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(list, i);
        if (item == NULL || CFGetTypeID(item) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef dict = (CFDictionaryRef)item;
        CFTypeRef bounds_raw = CFDictionaryGetValue(dict, kCGWindowBounds);
        if (bounds_raw == NULL || CFGetTypeID(bounds_raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CGRect cg_frame = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)bounds_raw, &cg_frame)) {
            continue;
        }
        SmRect frame = sm_rect_from_cg(cg_frame);
        if (!sm_rect_contains_i64(frame, px, py)) {
            continue;
        }
        double alpha = sm_cf_dict_alpha(dict);
        if (isnan(alpha) || alpha <= 0.0) {
            continue;
        }
        int64_t layer = 0;
        int64_t raw_id = 0;
        int64_t raw_pid = 0;
        if (!sm_in_cf_dict_i64(dict, kCGWindowLayer, &layer)
            || !sm_in_cf_dict_i64(dict, kCGWindowNumber, &raw_id)
            || !sm_in_cf_dict_i64(dict, kCGWindowOwnerPID, &raw_pid)) {
            continue;
        }
        if (raw_id < 0 || raw_id > (int64_t)UINT32_MAX
            || raw_pid < (int64_t)INT32_MIN || raw_pid > (int64_t)INT32_MAX) {
            continue;
        }
        int32_t owner_pid = (int32_t)raw_pid;
        uint32_t window_id = (uint32_t)raw_id;

        bool ignores_mouse = false;
        if (owner_pid == self_pid) {
            if (!loaded_own) {
                own_windows = NSApplication.sharedApplication.windows;
                loaded_own = true;
            }
            ignores_mouse = !sm_own_window_is_interactive(window_id, own_windows);
        }

        const char *owner_cstr = NULL;
        CFTypeRef owner_raw = CFDictionaryGetValue(dict, kCGWindowOwnerName);
        if (owner_raw != NULL && CFGetTypeID(owner_raw) == CFStringGetTypeID()) {
            owner_cstr = ((__bridge NSString *)owner_raw).UTF8String;
        }

        const char *bundle_cstr = NULL;
        if (owner_pid > 0 && owner_pid != self_pid && layer >= 0 && layer < SM_LAYER_DOCK) {
            NSRunningApplication *owner_app =
                [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)owner_pid];
            NSString *bundle_id = owner_app.bundleIdentifier;
            if (bundle_id != nil) {
                bundle_cstr = bundle_id.UTF8String;
            }
        }

        SmHitWindow w = {
            .owner_pid = owner_pid,
            .layer = layer,
            .alpha = alpha,
            .frame = frame,
            .ignores_mouse_events = ignores_mouse,
            .has_owner_name = (owner_cstr != NULL),
            .owner_name = (const uint8_t *)owner_cstr,
            .owner_name_len = (owner_cstr != NULL) ? strlen(owner_cstr) : 0,
            .has_bundle_id = (bundle_cstr != NULL),
            .bundle_id = (const uint8_t *)bundle_cstr,
            .bundle_id_len = (bundle_cstr != NULL) ? strlen(bundle_cstr) : 0,
        };
        decision = sm_option_click_eval_window(&w, px, py, frontmost_pid, self_pid);
    }

    CFRelease(list);
    return decision == 1;
}

static CFMachPortRef g_option_click_tap = NULL;
static CFRunLoopSourceRef g_option_click_source = NULL;
static int32_t g_option_click_self_pid = 0;
static _Atomic uint8_t g_option_click_key = (uint8_t)SM_OPTION_KEY_BOTH;

__attribute__((visibility("hidden")))
CGEventFlags sm_in_strip_option_flag(CGEventFlags flags) {
    return flags & ~(kCGEventFlagMaskAlternate | SM_DEVICE_LALT_MASK | SM_DEVICE_RALT_MASK);
}

static CGEventRef sm_option_click_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *user_info
) {
    (void)proxy;
    (void)user_info;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_option_click_tap != NULL) {
            CGEventTapEnable(g_option_click_tap, true);
        }
        return event;
    }
    if (type != kCGEventLeftMouseDown || event == NULL) {
        return event;
    }
    CGEventFlags flags = CGEventGetFlags(event);
    if ((flags & kCGEventFlagMaskAlternate) == 0) {
        return event;
    }
    uint8_t option_key = atomic_load_explicit(&g_option_click_key, memory_order_acquire);
    if (!sm_in_option_key_matches(option_key, sm_in_option_side_from_flags(flags))) {
        return event;
    }
    @autoreleasepool {
        CGPoint raw = CGEventGetLocation(event);
        int32_t px = sm_round_i32(raw.x);
        int32_t py = sm_round_i32(raw.y);
        if (sm_option_click_should_strip_live(px, py, g_option_click_self_pid)) {
            CGEventSetFlags(event, sm_in_strip_option_flag(flags));
        }
    }
    return event;
}

static void sm_option_click_stop(void) {
    if (g_option_click_tap != NULL) {
        CGEventTapEnable(g_option_click_tap, false);
    }
    if (g_option_click_source != NULL) {
        CFRunLoopRef main_rl = CFRunLoopGetMain();
        if (main_rl != NULL) {
            CFRunLoopRemoveSource(main_rl, g_option_click_source, kCFRunLoopCommonModes);
        }
        CFRelease(g_option_click_source);
        g_option_click_source = NULL;
    }
    if (g_option_click_tap != NULL) {
        CFMachPortInvalidate(g_option_click_tap);
        CFRelease(g_option_click_tap);
        g_option_click_tap = NULL;
    }
}

int32_t spaceman_mac_option_click_set_enabled(uint8_t enabled, uint8_t option_key) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (option_key > SM_OPTION_KEY_RIGHT) {
        return SM_ERR_INVALID;
    }
    atomic_store_explicit(&g_option_click_key, option_key, memory_order_release);
    if (enabled == 0) {
        sm_option_click_stop();
        return SM_OK;
    }
    if (g_option_click_tap != NULL) {
        return SM_OK;
    }

    CFRunLoopRef main_rl = CFRunLoopGetMain();
    if (main_rl == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    g_option_click_self_pid = (int32_t)getpid();

    CFMachPortRef tap = CGEventTapCreate(
        kCGSessionEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        1ULL << kCGEventLeftMouseDown,
        sm_option_click_callback,
        NULL
    );
    if (tap == NULL) {
        return SM_ERR_PERMISSION;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (source == NULL) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        return SM_ERR_FAILED;
    }

    g_option_click_tap = tap;
    g_option_click_source = source;
    CFRunLoopAddSource(main_rl, source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    return SM_OK;
}
