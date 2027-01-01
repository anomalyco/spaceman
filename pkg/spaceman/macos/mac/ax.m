/* Accessibility primitives, process incarnation checks, WindowServer queries,
 * and cheap HID/session input reads (`pkg/spaceman/macos/mac/ax.m`).
 *
 * Faithful port of oracle `src/macos/ax.rs` and the matching helpers in
 * `src/macos.rs`. Never uses `kCGWindowListOptionIncludingWindow`.
 */

#include "internal.h"
#include "spaceman_mac_test.h"

#include <IOKit/hidsystem/IOLLEvent.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <libproc.h>
#include <limits.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* `SZOMB` from `<sys/proc.h>`: exited process awaiting parent reap. */
#define SM_ZOMBIE_PROCESS_STATUS 5u

/* A real Dock tile strip is always thinner than this along its short edge;
 * macOS 26/27's full-display Dock backdrop spans the entire screen (#729). */
#define SM_DOCK_STRIP_MAX_THICKNESS 200

/* How far outside a window's frame the pointer can grab its resize border. */
#define SM_RESIZE_BORDER_REACH 10

/* Carbon modifier bits matching `pkg/spaceman/input/hotkeys.blood`. */
#define SM_CARBON_COMMAND_KEY (1u << 8)
#define SM_CARBON_SHIFT_KEY   (1u << 9)
#define SM_CARBON_OPTION_KEY  (1u << 11)
#define SM_CARBON_CONTROL_KEY (1u << 12)

/* Device-dependent Option modifier masks and virtual key codes (kVK_Option / kVK_RightOption). */
_Static_assert(NX_DEVICELALTKEYMASK == 0x00000020, "NX_DEVICELALTKEYMASK");
_Static_assert(NX_DEVICERALTKEYMASK == 0x00000040, "NX_DEVICERALTKEYMASK");
#define SM_DEVICE_LALT_MASK ((CGEventFlags)0x00000020ULL)
#define SM_DEVICE_RALT_MASK ((CGEventFlags)0x00000040ULL)
#define SM_VK_LEFT_OPTION   ((CGKeyCode)58)
#define SM_VK_RIGHT_OPTION  ((CGKeyCode)61)

static const char *const kDockBundleId = "com.apple.dock";
static const char *const kWindowManagerBundleId = "com.apple.WindowManager";
static const char *const kLockScreenBundleId = "com.apple.loginwindow";

typedef AXError (*SmAxGetWindowFn)(AXUIElementRef element, CGWindowID *out_id);

/* ------------------------------------------------------------------------- */
/* Small numeric and geometry helpers                                         */
/* ------------------------------------------------------------------------- */

int32_t sm_round_i32(double value) {
    if (isnan(value)) {
        return 0;
    }
    double rounded = round(value);
    if (rounded <= (double)INT32_MIN) {
        return INT32_MIN;
    }
    if (rounded >= (double)INT32_MAX) {
        return INT32_MAX;
    }
    return (int32_t)rounded;
}

uint64_t sm_round_u64(double value) {
    if (isnan(value) || value <= 0.0) {
        return 0;
    }
    double rounded = round(value);
    if (rounded >= 18446744073709551616.0) {
        return UINT64_MAX;
    }
    return (uint64_t)rounded;
}

/* Intentionally avoids the words "error", "panic", and "fatal" for Recovery.swift. */
const char *sm_ax_status_name(AXError err, char *scratch, size_t scratch_cap) {
    switch (err) {
        case kAXErrorSuccess: return "Success";
        case kAXErrorFailure: return "Failure";
        case kAXErrorIllegalArgument: return "IllegalArgument";
        case kAXErrorInvalidUIElement: return "InvalidUIElement";
        case kAXErrorInvalidUIElementObserver: return "InvalidUIElementObserver";
        case kAXErrorCannotComplete: return "CannotComplete";
        case kAXErrorAttributeUnsupported: return "AttributeUnsupported";
        case kAXErrorActionUnsupported: return "ActionUnsupported";
        case kAXErrorNotificationUnsupported: return "NotificationUnsupported";
        case kAXErrorNotImplemented: return "NotImplemented";
        case kAXErrorNotificationAlreadyRegistered: return "NotificationAlreadyRegistered";
        case kAXErrorNotificationNotRegistered: return "NotificationNotRegistered";
        case kAXErrorAPIDisabled: return "APIDisabled";
        case kAXErrorNoValue: return "NoValue";
        case kAXErrorParameterizedAttributeUnsupported: return "ParameterizedAttributeUnsupported";
        case kAXErrorNotEnoughPrecision: return "NotEnoughPrecision";
        default:
            snprintf(scratch, scratch_cap, "AXStatus(%d)", (int)err);
            return scratch;
    }
}

static bool sm_rect_contains_within(SmRect rect, int32_t x, int32_t y, int32_t margin) {
    int64_t left = (int64_t)rect.x;
    int64_t top = (int64_t)rect.y;
    int64_t px = (int64_t)x;
    int64_t py = (int64_t)y;
    int64_t m = (int64_t)margin;
    return px >= left - m
        && px < left + (int64_t)rect.width + m
        && py >= top - m
        && py < top + (int64_t)rect.height + m;
}

static bool sm_cfstr_eq(CFStringRef a, CFStringRef b) {
    if (a == NULL || b == NULL) {
        return false;
    }
    return CFStringCompare(a, b, 0) == kCFCompareEqualTo;
}

bool sm_is_own_running_app(NSRunningApplication *application, int32_t pid) {
    if (sm_is_own_pid(pid)) {
        return true;
    }
    NSString *bundle = application.bundleIdentifier;
    if (bundle == nil) {
        return false;
    }
    const char *utf8 = bundle.UTF8String;
    if (utf8 == NULL) {
        return false;
    }
    return sm_is_own_bundle_id(utf8);
}

/* ------------------------------------------------------------------------- */
/* Dynamic `_AXUIElementGetWindow` and AX helpers (`internal.h`)             */
/* ------------------------------------------------------------------------- */

AXError sm_ax_get_window(AXUIElementRef element, CGWindowID *out_window_id) {
    if (element == NULL || out_window_id == NULL) {
        return kAXErrorIllegalArgument;
    }
    *out_window_id = 0;

    static dispatch_once_t once;
    static SmAxGetWindowFn fn = NULL;
    dispatch_once(&once, ^{
        void *symbol = dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
        if (symbol == NULL) {
            sm_log("spaceman: private symbol _AXUIElementGetWindow is unavailable; "
                   "Accessibility window ID matching is disabled");
            return;
        }
        memcpy(&fn, &symbol, sizeof(fn));
    });

    if (fn == NULL) {
        return kAXErrorNotImplemented;
    }
    CGWindowID wid = 0;
    AXError err = fn(element, &wid);
    if (err != kAXErrorSuccess) {
        return err;
    }
    if (wid == 0) {
        return kAXErrorNoValue;
    }
    *out_window_id = wid;
    return kAXErrorSuccess;
}

void sm_ax_set_timeout(AXUIElementRef element, float timeout_sec) {
    if (element == NULL) {
        return;
    }
    (void)AXUIElementSetMessagingTimeout(element, timeout_sec);
}

AXUIElementRef sm_ax_create_app(int32_t pid, float timeout_sec) {
    AXUIElementRef app = AXUIElementCreateApplication((pid_t)pid);
    if (app != NULL) {
        sm_ax_set_timeout(app, timeout_sec);
    }
    return app;
}

CFTypeRef sm_ax_copy_attr(AXUIElementRef element, CFStringRef attr, AXError *out_err) {
    if (element == NULL || attr == NULL) {
        if (out_err != NULL) {
            *out_err = kAXErrorIllegalArgument;
        }
        return NULL;
    }
    CFTypeRef raw = NULL;
    AXError err = AXUIElementCopyAttributeValue(element, attr, &raw);
    if (err != kAXErrorSuccess) {
        if (raw != NULL) {
            CFRelease(raw);
        }
        if (out_err != NULL) {
            *out_err = err;
        }
        return NULL;
    }
    if (raw == NULL) {
        if (out_err != NULL) {
            *out_err = kAXErrorNoValue;
        }
        return NULL;
    }
    if (out_err != NULL) {
        *out_err = kAXErrorSuccess;
    }
    return raw;
}

bool sm_ax_is_settable(AXUIElementRef element, CFStringRef attr, AXError *out_err) {
    if (element == NULL || attr == NULL) {
        if (out_err != NULL) {
            *out_err = kAXErrorIllegalArgument;
        }
        return false;
    }
    Boolean settable = false;
    AXError err = AXUIElementIsAttributeSettable(element, attr, &settable);
    if (out_err != NULL) {
        *out_err = err;
    }
    return err == kAXErrorSuccess && settable != 0;
}

bool sm_ax_optional_bool(
    AXUIElementRef element,
    CFStringRef attr,
    bool *out_val,
    AXError *out_err
) {
    if (out_val != NULL) {
        *out_val = false;
    }
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(element, attr, &err);
    if (raw == NULL) {
        if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported) {
            if (out_err != NULL) {
                *out_err = kAXErrorSuccess;
            }
            return true;
        }
        if (out_err != NULL) {
            *out_err = err;
        }
        return false;
    }
    if (CFGetTypeID(raw) != CFBooleanGetTypeID()) {
        CFRelease(raw);
        if (out_err != NULL) {
            *out_err = kAXErrorIllegalArgument;
        }
        return false;
    }
    bool value = CFBooleanGetValue((CFBooleanRef)raw) != 0;
    CFRelease(raw);
    if (out_val != NULL) {
        *out_val = value;
    }
    if (out_err != NULL) {
        *out_err = kAXErrorSuccess;
    }
    return true;
}

static bool sm_ax_get_value(
    AXUIElementRef element,
    CFStringRef attr,
    AXValueType expected,
    void *out_storage
) {
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(element, attr, &err);
    if (raw == NULL) {
        return false;
    }
    bool ok = false;
    if (CFGetTypeID(raw) == AXValueGetTypeID()) {
        ok = AXValueGetValue((AXValueRef)raw, expected, out_storage) != 0;
    }
    CFRelease(raw);
    return ok;
}

bool sm_ax_window_frame(AXUIElementRef window, SmRect *out_frame) {
    if (window == NULL || out_frame == NULL) {
        return false;
    }
    CGPoint position = CGPointZero;
    if (!sm_ax_get_value(window, CFSTR("AXPosition"), kAXValueTypeCGPoint, &position)) {
        return false;
    }
    CGSize size = CGSizeZero;
    if (!sm_ax_get_value(window, CFSTR("AXSize"), kAXValueTypeCGSize, &size)) {
        return false;
    }
    out_frame->x = sm_round_i32(position.x);
    out_frame->y = sm_round_i32(position.y);
    out_frame->width = sm_round_i32(size.width);
    out_frame->height = sm_round_i32(size.height);
    return true;
}

AXError sm_ax_set_position(AXUIElementRef window, SmRect frame) {
    if (window == NULL) {
        return kAXErrorIllegalArgument;
    }
    CGPoint point = CGPointMake((CGFloat)frame.x, (CGFloat)frame.y);
    AXValueRef value = AXValueCreate(kAXValueTypeCGPoint, &point);
    if (value == NULL) {
        return kAXErrorFailure;
    }
    AXError err = AXUIElementSetAttributeValue(window, CFSTR("AXPosition"), value);
    CFRelease(value);
    return err;
}

AXError sm_ax_set_size(AXUIElementRef window, SmRect frame) {
    if (window == NULL) {
        return kAXErrorIllegalArgument;
    }
    CGSize size = CGSizeMake((CGFloat)frame.width, (CGFloat)frame.height);
    AXValueRef value = AXValueCreate(kAXValueTypeCGSize, &size);
    if (value == NULL) {
        return kAXErrorFailure;
    }
    AXError err = AXUIElementSetAttributeValue(window, CFSTR("AXSize"), value);
    CFRelease(value);
    return err;
}

bool sm_ax_is_desktop_role(CFStringRef role, CFStringRef subrole) {
    return sm_cfstr_eq(role, CFSTR("AXDesktop")) || sm_cfstr_eq(subrole, CFSTR("AXDesktop"));
}

bool sm_ax_is_sheet_role(CFStringRef role) {
    return sm_cfstr_eq(role, CFSTR("AXSheet"));
}

AXUIElementRef sm_ax_copy_sheet_parent(AXUIElementRef element) {
    if (element == NULL) {
        return NULL;
    }
    sm_ax_set_timeout(element, SM_AX_TIMEOUT_DEFAULT_SEC);
    AXError err = kAXErrorSuccess;
    CFTypeRef role = sm_ax_copy_attr(element, CFSTR("AXRole"), &err);
    if (role == NULL) {
        return NULL;
    }
    bool is_sheet = CFGetTypeID(role) == CFStringGetTypeID()
        && sm_ax_is_sheet_role((CFStringRef)role);
    CFRelease(role);
    if (!is_sheet) {
        return NULL;
    }
    CFTypeRef parent = sm_ax_copy_attr(element, CFSTR("AXWindow"), &err);
    if (parent == NULL) {
        return NULL;
    }
    if (CFGetTypeID(parent) != AXUIElementGetTypeID()) {
        CFRelease(parent);
        return NULL;
    }
    AXUIElementRef parent_el = (AXUIElementRef)parent;
    sm_ax_set_timeout(parent_el, SM_AX_TIMEOUT_DEFAULT_SEC);
    return parent_el;
}

bool sm_ax_should_ignore_missing_window_id(CFStringRef role, CFStringRef subrole) {
    if (role == NULL) {
        return false;
    }
    if (sm_cfstr_eq(role, CFSTR("AXWindow"))) {
        return subrole != NULL && !sm_cfstr_eq(subrole, CFSTR("AXStandardWindow"));
    }
    return true;
}

/* ------------------------------------------------------------------------- */
/* Process incarnation & identity helpers (`internal.h`)                     */
/* ------------------------------------------------------------------------- */

bool sm_proc_start_ms(int32_t pid, uint64_t *out_ms, bool *out_zombie) {
    if (out_ms != NULL) {
        *out_ms = 0;
    }
    if (out_zombie != NULL) {
        *out_zombie = false;
    }
    if (pid <= 0) {
        return false;
    }
    struct proc_bsdinfo info;
    memset(&info, 0, sizeof(info));
    int size = (int)sizeof(info);
    int written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size);
    if (written != size) {
        return false;
    }
    if (info.pbi_status == SM_ZOMBIE_PROCESS_STATUS) {
        if (out_zombie != NULL) {
            *out_zombie = true;
        }
        return false;
    }
    uint64_t millis = info.pbi_start_tvsec * 1000ull + info.pbi_start_tvusec / 1000ull;
    if (millis == 0) {
        return false;
    }
    if (out_ms != NULL) {
        *out_ms = millis;
    }
    return true;
}

uint64_t sm_launch_time_for_app(NSRunningApplication *application, int32_t pid) {
    NSDate *date = application.launchDate;
    if (date != nil) {
        return sm_round_u64(date.timeIntervalSince1970 * 1000.0);
    }
    uint64_t started = 0;
    bool zombie = false;
    if (sm_proc_start_ms(pid, &started, &zombie)) {
        return started;
    }
    return 0;
}

bool sm_same_launch(uint64_t observed, uint64_t recorded) {
    return observed == recorded
        || (observed != 0
            && recorded != 0
            && sm_abs_diff_u64(observed, recorded) <= SM_LAUNCH_TOLERANCE_MS);
}

bool sm_kernel_start_matches_launch(uint64_t started, uint64_t recorded) {
    return sm_same_launch(started, recorded)
        || (recorded != 0 && started > recorded && (started - recorded) <= SM_KERNEL_START_LAG_MS);
}

NSRunningApplication *sm_running_app_for_id(SmAppId app) {
    if (app.pid <= 0) {
        return nil;
    }
    NSRunningApplication *running =
        [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)app.pid];
    if (running == nil) {
        return nil;
    }
    uint64_t observed = sm_launch_time_for_app(running, app.pid);
    return sm_same_launch(observed, app.launched_at) ? running : nil;
}

bool sm_app_id_for_pid(int32_t pid, SmAppId *out_app) {
    if (pid <= 0 || out_app == NULL) {
        return false;
    }
    @autoreleasepool {
        NSRunningApplication *application =
            [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
        if (application == nil) {
            return false;
        }
        out_app->launched_at = sm_launch_time_for_app(application, pid);
        out_app->pid = pid;
        out_app->reserved = 0;
        return true;
    }
}

bool sm_app_incarnation_matches(SmAppId app) {
    if (app.pid <= 0) {
        return false;
    }
    bool ls_matches = false;
    @autoreleasepool {
        NSRunningApplication *application =
            [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)app.pid];
        if (application != nil) {
            uint64_t observed = sm_launch_time_for_app(application, app.pid);
            ls_matches = sm_same_launch(observed, app.launched_at);
        }
    }
    if (ls_matches) {
        return true;
    }
    uint64_t started = 0;
    bool zombie = false;
    return sm_proc_start_ms(app.pid, &started, &zombie)
        && sm_kernel_start_matches_launch(started, app.launched_at);
}

bool sm_app_id_equal(SmAppId a, SmAppId b) {
    return a.pid == b.pid && a.launched_at == b.launched_at;
}

bool sm_win_id_equal(SmWindowId a, SmWindowId b) {
    return a.pid == b.pid && a.launched_at == b.launched_at && a.window_id == b.window_id;
}

bool sm_is_modal_rescue_layer(int64_t layer) {
    return layer == SM_LAYER_NORMAL || layer == SM_LAYER_FLOATING || layer == SM_LAYER_MODAL;
}

bool sm_is_visible_alpha(double alpha) {
    return !isnan(alpha) && alpha > 0.0;
}

/* ------------------------------------------------------------------------- */
/* WindowServer dictionary helpers                                           */
/* ------------------------------------------------------------------------- */

bool sm_dict_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    const void *raw = CFDictionaryGetValue(dict, key);
    if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFNumberGetTypeID()) {
        return false;
    }
    return CFNumberGetValue((CFNumberRef)raw, kCFNumberSInt64Type, out) != 0;
}

static bool sm_ws_entry(
    CFDictionaryRef entry,
    int32_t *out_pid,
    uint32_t *out_id,
    int64_t *out_layer
) {
    int64_t layer = 0;
    int64_t wid = 0;
    int64_t pid = 0;
    if (!sm_dict_i64(entry, kCGWindowLayer, &layer)
        || !sm_dict_i64(entry, kCGWindowNumber, &wid)
        || !sm_dict_i64(entry, kCGWindowOwnerPID, &pid)) {
        return false;
    }
    if (wid < 0 || wid > (int64_t)UINT32_MAX || pid < (int64_t)INT32_MIN || pid > (int64_t)INT32_MAX) {
        return false;
    }
    *out_pid = (int32_t)pid;
    *out_id = (uint32_t)wid;
    *out_layer = layer;
    return true;
}

static bool sm_ws_ordinary_entry_with(
    CFDictionaryRef entry,
    int32_t own_pid,
    uint32_t focus_border_wid,
    int32_t *out_pid,
    uint32_t *out_id,
    int64_t *out_layer
) {
    if (!sm_ws_entry(entry, out_pid, out_id, out_layer)
        || (*out_layer != SM_LAYER_NORMAL && *out_layer != SM_LAYER_FLOATING)) {
        return false;
    }
    /* Exclude Spaceman's behind-window focus border panel (#1007), which lives at its target
     * window's layer instead of SM_LAYER_CLICK_THROUGH and must not hijack gestures or order. */
    if (focus_border_wid != 0u && *out_pid == own_pid && *out_id == focus_border_wid) {
        return false;
    }
    return true;
}

static bool sm_ws_ordinary_entry(
    CFDictionaryRef entry,
    int32_t *out_pid,
    uint32_t *out_id,
    int64_t *out_layer
) {
    return sm_ws_ordinary_entry_with(
        entry, (int32_t)getpid(), sm_focus_border_window_id(), out_pid, out_id, out_layer);
}

bool sm_ws_bounds(CFDictionaryRef entry, SmRect *out_frame) {
    const void *raw = CFDictionaryGetValue(entry, kCGWindowBounds);
    if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
        return false;
    }
    CGRect rect = CGRectZero;
    if (!CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)raw, &rect)) {
        return false;
    }
    out_frame->x = sm_round_i32(rect.origin.x);
    out_frame->y = sm_round_i32(rect.origin.y);
    out_frame->width = sm_round_i32(rect.size.width);
    out_frame->height = sm_round_i32(rect.size.height);
    return true;
}

double sm_ws_alpha(CFDictionaryRef entry) {
    const void *raw = CFDictionaryGetValue(entry, kCGWindowAlpha);
    if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFNumberGetTypeID()) {
        return 1.0;
    }
    double alpha = 1.0;
    if (!CFNumberGetValue((CFNumberRef)raw, kCFNumberDoubleType, &alpha)) {
        return 1.0;
    }
    return alpha;
}

static NSString *sm_ws_owner_name(CFDictionaryRef entry) {
    const void *raw = CFDictionaryGetValue(entry, kCGWindowOwnerName);
    if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFStringGetTypeID()) {
        return nil;
    }
    return (__bridge NSString *)(CFStringRef)raw;
}

static NSString *sm_owner_bundle_for_pid(int32_t pid) {
    if (pid <= 0) {
        return nil;
    }
    NSRunningApplication *app =
        [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
    return app.bundleIdentifier;
}

static bool sm_is_dock_owner(NSString *bundle, NSString *owner_name) {
    if (bundle != nil) {
        const char *utf8 = bundle.UTF8String;
        return utf8 != NULL && strcmp(utf8, kDockBundleId) == 0;
    }
    return owner_name != nil && [owner_name isEqualToString:@"Dock"];
}

static bool sm_is_window_manager_owner(NSString *bundle, NSString *owner_name) {
    if (bundle != nil) {
        const char *utf8 = bundle.UTF8String;
        return utf8 != NULL && strcmp(utf8, kWindowManagerBundleId) == 0;
    }
    return owner_name != nil && [owner_name isEqualToString:@"WindowManager"];
}

static bool sm_covers_any_screen(SmRect frame, const SmRect *screens, uint64_t screens_len) {
    if (frame.width <= 0 || frame.height <= 0 || screens == NULL || screens_len == 0) {
        return false;
    }
    int64_t fx0 = (int64_t)frame.x;
    int64_t fy0 = (int64_t)frame.y;
    int64_t fx1 = fx0 + (int64_t)frame.width;
    int64_t fy1 = fy0 + (int64_t)frame.height;
    for (uint64_t i = 0; i < screens_len; i++) {
        SmRect screen = screens[i];
        if (screen.width <= 0 || screen.height <= 0) {
            continue;
        }
        int64_t sx0 = (int64_t)screen.x;
        int64_t sy0 = (int64_t)screen.y;
        int64_t sx1 = sx0 + (int64_t)screen.width;
        int64_t sy1 = sy0 + (int64_t)screen.height;
        if (fx0 <= sx0 + 1 && fy0 <= sy0 + 1 && fx1 + 1 >= sx1 && fy1 + 1 >= sy1) {
            return true;
        }
    }
    return false;
}

static bool sm_is_expose_overlay_surface(
    int64_t layer,
    SmRect frame,
    const SmRect *screens,
    uint64_t screens_len,
    NSString *owner_bundle,
    NSString *owner_name
) {
    if (!sm_covers_any_screen(frame, screens, screens_len)) {
        return false;
    }
    if (layer == SM_LAYER_EXPOSE_DOCK) {
        return sm_is_dock_owner(owner_bundle, owner_name)
            || sm_is_window_manager_owner(owner_bundle, owner_name);
    }
    if (layer == SM_LAYER_EXPOSE_SHIELD) {
        return sm_is_window_manager_owner(owner_bundle, owner_name);
    }
    return false;
}

/* ------------------------------------------------------------------------- */
/* Exported C ABI (`spaceman_mac.h`)                                         */
/* ------------------------------------------------------------------------- */

uint8_t spaceman_mac_accessibility_trusted(void) {
    return AXIsProcessTrusted() ? 1u : 0u;
}

static bool sm_session_dict_bool(CFDictionaryRef session, CFStringRef key, bool *out) {
    if (session == NULL || key == NULL || out == NULL) {
        return false;
    }
    CFTypeRef raw = CFDictionaryGetValue(session, key);
    if (raw == NULL) {
        return false;
    }
    CFTypeID type = CFGetTypeID(raw);
    if (type == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)raw) != 0;
        return true;
    }
    if (type == CFNumberGetTypeID()) {
        int64_t value = 0;
        if (CFNumberGetValue((CFNumberRef)raw, kCFNumberSInt64Type, &value) != 0) {
            *out = value != 0;
            return true;
        }
    }
    return false;
}

static bool sm_session_dict_is_locked(CFDictionaryRef session) {
    bool on_console = true;
    if (sm_session_dict_bool(session, CFSTR("kCGSSessionOnConsoleKey"), &on_console)
        && !on_console) {
        return true;
    }
    bool locked = false;
    return sm_session_dict_bool(session, CFSTR("CGSSessionScreenIsLocked"), &locked) && locked;
}

/* When a CGSession dictionary is readable, trust it directly: `loginwindow` is also frontmost
 * during an unlocked `Apple -> Shut Down` / restart / logout prompt (#963), while a locked or
 * off-console session can report locked before `frontmostApplication` flips to `loginwindow`.
 * When `CGSessionCopyCurrentDictionary()` returns NULL, fail closed only if `loginwindow` is
 * frontmost so headless non-loginwindow sessions stay unlocked. */
static bool sm_screen_locked_from(bool loginwindow_frontmost, bool has_session, bool session_locked) {
    return has_session ? session_locked : loginwindow_frontmost;
}

uint8_t spaceman_mac_screen_locked(void) {
    @autoreleasepool {
        bool loginwindow_frontmost = false;
        NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
        NSString *bundle = front.bundleIdentifier;
        if (bundle != nil) {
            const char *utf8 = bundle.UTF8String;
            if (utf8 != NULL && strcmp(utf8, kLockScreenBundleId) == 0) {
                loginwindow_frontmost = true;
            }
        }
        CFDictionaryRef session = CGSessionCopyCurrentDictionary();
        bool has_session = session != NULL;
        bool session_locked = false;
        if (session != NULL) {
            session_locked = sm_session_dict_is_locked(session);
            CFRelease(session);
        }
        return sm_screen_locked_from(loginwindow_frontmost, has_session, session_locked) ? 1u : 0u;
    }
}

uint8_t spaceman_mac_is_process_running(const SmAppId *app) {
    if (app == NULL) {
        return 0u;
    }
    bool running = sm_app_incarnation_matches(*app);
    if (!running) {
        sm_managed_evict_app(*app);
    }
    return running ? 1u : 0u;
}

int32_t spaceman_mac_app_bundle_id(
    const SmAppId *app,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    if (app == NULL || app->pid <= 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        if (!sm_app_incarnation_matches(*app)) {
            return SM_ERR_GONE;
        }
        NSRunningApplication *running =
            [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)app->pid];
        NSString *bundle = running.bundleIdentifier;
        const char *utf8 = bundle.UTF8String;
        if (utf8 == NULL || utf8[0] == '\0') {
            return SM_ERR_GONE;
        }
        size_t len = strlen(utf8);
        if (!sm_app_incarnation_matches(*app)) {
            return SM_ERR_GONE;
        }
        if ((uint64_t)len > out_cap) {
            *out_len = (uint64_t)len;
            return SM_ERR_BUFFER_TOO_SMALL;
        }
        if (out == NULL) {
            return SM_ERR_INVALID;
        }
        memcpy(out, utf8, len);
        *out_len = (uint64_t)len;
        return SM_OK;
    }
}

int32_t spaceman_mac_window_server_frame(
    const SmWindowId *window,
    SmRect *out_frame,
    int64_t *out_layer
) {
    if (window == NULL || out_frame == NULL) {
        return SM_ERR_INVALID;
    }
    /* Match `spaceman_mac_modal_window_frame`: verify process incarnation so a
     * recycled `(pid, window_id)` (for example from persisted state after reboot)
     * cannot report another process's bounds. */
    SmAppId app = { .launched_at = window->launched_at, .pid = window->pid, .reserved = 0 };
    if (!sm_app_incarnation_matches(app)) {
        return SM_ERR_NOT_FOUND;
    }
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    CFIndex count = CFArrayGetCount(list);
    int32_t status = SM_ERR_NOT_FOUND;
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef entry = (CFDictionaryRef)raw;
        int32_t pid = 0;
        uint32_t wid = 0;
        int64_t layer = 0;
        if (!sm_ws_ordinary_entry(entry, &pid, &wid, &layer)) {
            continue;
        }
        if (wid == window->window_id && pid == window->pid) {
            SmRect frame;
            if (sm_ws_bounds(entry, &frame)) {
                *out_frame = frame;
                if (out_layer != NULL) {
                    *out_layer = layer;
                }
                status = SM_OK;
            }
            break;
        }
    }
    CFRelease(list);
    return status;
}

int32_t spaceman_mac_modal_window_frame(
    const SmWindowId *window,
    SmRect *out_frame,
    int64_t *out_layer
) {
    if (window == NULL || out_frame == NULL) {
        return SM_ERR_INVALID;
    }
    SmAppId app = { .launched_at = window->launched_at, .pid = window->pid, .reserved = 0 };
    if (!sm_app_incarnation_matches(app)) {
        return SM_ERR_NOT_FOUND;
    }
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    CFIndex count = CFArrayGetCount(list);
    int32_t status = SM_ERR_NOT_FOUND;
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef entry = (CFDictionaryRef)raw;
        int32_t pid = 0;
        uint32_t wid = 0;
        int64_t layer = 0;
        if (!sm_ws_entry(entry, &pid, &wid, &layer)) {
            continue;
        }
        if (pid == window->pid && wid == window->window_id) {
            if (sm_is_modal_rescue_layer(layer) && sm_is_visible_alpha(sm_ws_alpha(entry))) {
                SmRect frame;
                if (sm_ws_bounds(entry, &frame)) {
                    *out_frame = frame;
                    if (out_layer != NULL) {
                        *out_layer = layer;
                    }
                    status = SM_OK;
                }
            }
            break;
        }
    }
    CFRelease(list);
    return status;
}

int32_t spaceman_mac_window_server_frames(
    uint8_t onscreen_only,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    CGWindowListOption option = onscreen_only != 0
        ? kCGWindowListOptionOnScreenOnly
        : kCGWindowListOptionAll;
    CFArrayRef list = CGWindowListCopyWindowInfo(
        option | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    SmBuf *buf = sm_pending_begin(false);
    if (buf == NULL) {
        CFRelease(list);
        return SM_ERR_FAILED;
    }
    sm_buf_put_header(buf, SM_WIRE_WINDOW_FRAMES);
    size_t count_offset = buf->len;
    sm_buf_put_u32(buf, 0);

    uint32_t written = 0;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef entry = (CFDictionaryRef)raw;
        int32_t pid = 0;
        uint32_t wid = 0;
        int64_t layer = 0;
        SmRect frame;
        if (!sm_ws_ordinary_entry(entry, &pid, &wid, &layer) || !sm_ws_bounds(entry, &frame)) {
            continue;
        }
        if (written == UINT32_MAX) {
            break;
        }
        sm_buf_put_u32(buf, wid);
        sm_buf_put_i32(buf, (int32_t)layer);
        sm_buf_put_rect(buf, frame);
        written++;
    }
    CFRelease(list);
    sm_buf_patch_u32(buf, count_offset, written);
    return sm_pending_finish(buf, out, out_cap, out_len);
}

int32_t spaceman_mac_onscreen_window_order(
    uint32_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    uint64_t total = 0;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef entry = (CFDictionaryRef)raw;
        int32_t pid = 0;
        uint32_t wid = 0;
        int64_t layer = 0;
        SmRect frame;
        if (!sm_ws_ordinary_entry(entry, &pid, &wid, &layer) || !sm_ws_bounds(entry, &frame)) {
            continue;
        }
        if (out != NULL && total < out_cap) {
            out[total] = wid;
        }
        total++;
    }
    CFRelease(list);
    *out_len = total;
    if (total > out_cap || (total > 0 && out == NULL)) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    return SM_OK;
}

static bool sm_u32_slice_contains(const uint32_t *ids, uint64_t len, uint32_t needle) {
    for (uint64_t i = 0; i < len; i++) {
        if (ids[i] == needle) {
            return true;
        }
    }
    return false;
}

typedef struct SmPidAppCacheEntry {
    int32_t pid;
    bool valid;
    SmAppId app;
} SmPidAppCacheEntry;

int32_t spaceman_mac_window_owners(
    const uint32_t *ids,
    uint64_t ids_len,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL || (ids_len > 0 && ids == NULL)) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    @autoreleasepool {
        SmBuf *buf = sm_pending_begin(false);
        if (buf == NULL) {
            return SM_ERR_FAILED;
        }
        sm_buf_put_header(buf, SM_WIRE_WINDOW_OWNERS);
        size_t count_offset = buf->len;
        sm_buf_put_u32(buf, 0);
        if (ids_len == 0) {
            sm_buf_put_u32(buf, 0);
            return sm_pending_finish(buf, out, out_cap, out_len);
        }

        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (list == NULL) {
            spaceman_mac_discard_pending();
            return SM_ERR_UNAVAILABLE;
        }

        uint32_t written = 0;
        uint32_t *unresolved = NULL;
        size_t unresolved_len = 0;
        size_t unresolved_cap = 0;
        CFIndex count = CFArrayGetCount(list);
        for (CFIndex i = 0; i < count; i++) {
            const void *raw = CFArrayGetValueAtIndex(list, i);
            if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
                continue;
            }
            CFDictionaryRef entry = (CFDictionaryRef)raw;
            int32_t pid = 0;
            uint32_t wid = 0;
            int64_t layer = 0;
            SmRect frame;
            if (!sm_ws_ordinary_entry(entry, &pid, &wid, &layer) || !sm_ws_bounds(entry, &frame)) {
                continue;
            }
            if (pid <= 0 || layer != SM_LAYER_NORMAL || !sm_u32_slice_contains(ids, ids_len, wid)) {
                continue;
            }
            NSRunningApplication *application =
                [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
            if (application == nil) {
                if (!sm_is_own_pid(pid)) {
                    uint64_t started = 0;
                    bool zombie = false;
                    (void)sm_proc_start_ms(pid, &started, &zombie);
                    if (!zombie && kill((pid_t)pid, 0) == 0) {
                        if (unresolved != NULL
                            && sm_u32_slice_contains(unresolved, (uint64_t)unresolved_len, wid)) {
                            continue;
                        }
                        if (unresolved_len >= (size_t)UINT32_MAX
                            || (uint64_t)unresolved_len >= ids_len) {
                            continue;
                        }
                        if (unresolved == NULL) {
                            if (ids_len > (uint64_t)(SIZE_MAX / sizeof(uint32_t))) {
                                free(unresolved);
                                CFRelease(list);
                                spaceman_mac_discard_pending();
                                return SM_ERR_FAILED;
                            }
                            unresolved_cap = (size_t)ids_len;
                            unresolved = (uint32_t *)malloc(unresolved_cap * sizeof(uint32_t));
                            if (unresolved == NULL) {
                                CFRelease(list);
                                spaceman_mac_discard_pending();
                                return SM_ERR_FAILED;
                            }
                        }
                        if (unresolved_len < unresolved_cap) {
                            unresolved[unresolved_len++] = wid;
                        }
                    }
                }
                continue;
            }
            if (application.activationPolicy == NSApplicationActivationPolicyProhibited
                || sm_is_own_running_app(application, pid)) {
                continue;
            }
            if (written == UINT32_MAX) {
                break;
            }
            SmAppId app = {
                .launched_at = sm_launch_time_for_app(application, pid),
                .pid = pid,
                .reserved = 0,
            };
            sm_buf_put_u32(buf, wid);
            sm_buf_put_app_id(buf, app);
            written++;
        }
        CFRelease(list);
        sm_buf_patch_u32(buf, count_offset, written);
        sm_buf_put_u32(buf, (uint32_t)unresolved_len);
        if (unresolved != NULL) {
            for (size_t i = 0; i < unresolved_len; i++) {
                sm_buf_put_u32(buf, unresolved[i]);
            }
            free(unresolved);
        }
        return sm_pending_finish(buf, out, out_cap, out_len);
    }
}

int32_t spaceman_mac_modal_window_candidates(
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (list == NULL) {
            return SM_ERR_UNAVAILABLE;
        }
        SmBuf *buf = sm_pending_begin(false);
        if (buf == NULL) {
            CFRelease(list);
            return SM_ERR_FAILED;
        }
        sm_buf_put_header(buf, SM_WIRE_MODAL_CANDIDATES);
        size_t count_offset = buf->len;
        sm_buf_put_u32(buf, 0);

        SmPidAppCacheEntry *cache = NULL;
        size_t cache_len = 0;
        size_t cache_cap = 0;
        uint32_t written = 0;

        CFIndex count = CFArrayGetCount(list);
        for (CFIndex i = 0; i < count; i++) {
            const void *raw = CFArrayGetValueAtIndex(list, i);
            if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
                continue;
            }
            CFDictionaryRef entry = (CFDictionaryRef)raw;
            int32_t pid = 0;
            uint32_t wid = 0;
            int64_t layer = 0;
            if (!sm_ws_entry(entry, &pid, &wid, &layer) || pid <= 0) {
                continue;
            }
            if (!sm_is_modal_rescue_layer(layer) || !sm_is_visible_alpha(sm_ws_alpha(entry))) {
                continue;
            }
            SmRect frame;
            if (!sm_ws_bounds(entry, &frame)) {
                continue;
            }

            bool found = false;
            bool valid = false;
            SmAppId app = { 0, 0, 0 };
            for (size_t c = 0; c < cache_len; c++) {
                if (cache[c].pid == pid) {
                    found = true;
                    valid = cache[c].valid;
                    app = cache[c].app;
                    break;
                }
            }
            if (!found) {
                NSRunningApplication *application =
                    [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
                if (application != nil
                    && application.activationPolicy != NSApplicationActivationPolicyProhibited
                    && !sm_is_own_running_app(application, pid)) {
                    valid = true;
                    app.launched_at = sm_launch_time_for_app(application, pid);
                    app.pid = pid;
                    app.reserved = 0;
                }
                if (cache_len == cache_cap) {
                    size_t next = cache_cap == 0 ? 16 : cache_cap * 2;
                    SmPidAppCacheEntry *grown =
                        (SmPidAppCacheEntry *)realloc(cache, next * sizeof(*cache));
                    if (grown != NULL) {
                        cache = grown;
                        cache_cap = next;
                    }
                }
                if (cache_len < cache_cap) {
                    cache[cache_len++] = (SmPidAppCacheEntry){
                        .pid = pid,
                        .valid = valid,
                        .app = app,
                    };
                }
            }
            if (!valid) {
                continue;
            }
            if (written == UINT32_MAX) {
                break;
            }
            SmWindowId win = {
                .launched_at = app.launched_at,
                .pid = app.pid,
                .window_id = wid,
            };
            sm_buf_put_win_id(buf, win);
            sm_buf_put_rect(buf, frame);
            sm_buf_put_i64(buf, layer);
            written++;
        }
        free(cache);
        CFRelease(list);
        sm_buf_patch_u32(buf, count_offset, written);
        return sm_pending_finish(buf, out, out_cap, out_len);
    }
}

int32_t spaceman_mac_windows_at_point(
    const SmPoint *point,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (point == NULL || out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    @autoreleasepool {
        SmBuf *buf = sm_pending_begin(false);
        if (buf == NULL) {
            return SM_ERR_FAILED;
        }
        sm_buf_put_header(buf, SM_WIRE_WINDOWS_AT_POINT);
        size_t count_offset = buf->len;
        sm_buf_put_u32(buf, 0);

        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (list == NULL) {
            return sm_pending_finish(buf, out, out_cap, out_len);
        }

        uint32_t written = 0;
        CFIndex count = CFArrayGetCount(list);
        for (CFIndex i = 0; i < count; i++) {
            const void *raw = CFArrayGetValueAtIndex(list, i);
            if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
                continue;
            }
            CFDictionaryRef entry = (CFDictionaryRef)raw;
            int32_t pid = 0;
            uint32_t wid = 0;
            int64_t layer = 0;
            SmRect frame;
            if (!sm_ws_ordinary_entry(entry, &pid, &wid, &layer) || !sm_ws_bounds(entry, &frame)) {
                continue;
            }
            if (!sm_rect_contains_within(frame, point->x, point->y, SM_RESIZE_BORDER_REACH)) {
                continue;
            }
            NSRunningApplication *application =
                [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
            if (application == nil) {
                continue;
            }
            uint64_t launched_at = sm_launch_time_for_app(application, pid);
            if (launched_at == 0) {
                continue;
            }
            if (written == UINT32_MAX) {
                break;
            }
            SmWindowId win = {
                .launched_at = launched_at,
                .pid = pid,
                .window_id = wid,
            };
            sm_buf_put_win_id(buf, win);
            sm_buf_put_rect(buf, frame);
            written++;
        }
        CFRelease(list);
        sm_buf_patch_u32(buf, count_offset, written);
        return sm_pending_finish(buf, out, out_cap, out_len);
    }
}

uint8_t spaceman_mac_mission_control_active(const SmRect *screens, uint64_t screens_len) {
    if (screens == NULL || screens_len == 0) {
        return 0u;
    }
    bool active = false;
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (list != NULL) {
            CFIndex count = CFArrayGetCount(list);
            for (CFIndex i = 0; i < count; i++) {
                const void *raw = CFArrayGetValueAtIndex(list, i);
                if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
                    continue;
                }
                CFDictionaryRef entry = (CFDictionaryRef)raw;
                int32_t pid = 0;
                uint32_t wid = 0;
                int64_t layer = 0;
                if (!sm_ws_entry(entry, &pid, &wid, &layer)) {
                    continue;
                }
                if ((layer != SM_LAYER_EXPOSE_DOCK && layer != SM_LAYER_EXPOSE_SHIELD) || pid <= 0) {
                    continue;
                }
                SmRect frame;
                if (!sm_ws_bounds(entry, &frame)
                    || !sm_covers_any_screen(frame, screens, screens_len)) {
                    continue;
                }
                NSString *bundle = sm_owner_bundle_for_pid(pid);
                NSString *owner_name = sm_ws_owner_name(entry);
                if (sm_is_expose_overlay_surface(
                        layer, frame, screens, screens_len, bundle, owner_name)) {
                    active = true;
                    break;
                }
            }
            CFRelease(list);
        }
    }
    if (active) {
        sm_note_mission_control();
    }
    return active ? 1u : 0u;
}

typedef struct SmHoverScan {
    bool has_expose;
    bool has_popup_menu;
    bool found_front;
    bool front_eligible;
    uint32_t front_id;
    uint32_t focus_border_wid;
} SmHoverScan;

typedef struct SmHoverScanContext {
    SmPoint point;
    int32_t own_pid;
    const SmRect *screens;
    uint64_t screens_len;
} SmHoverScanContext;

typedef struct SmHoverWindow {
    int32_t pid;
    uint32_t wid;
    int64_t layer;
    double alpha;
    SmRect frame;
} SmHoverWindow;

/* Returns true once an Expose/Mission Control overlay is seen so live callers can stop early. */
static bool sm_hover_scan_step(
    SmHoverScan *scan,
    const SmHoverScanContext *context,
    const SmHoverWindow *window,
    NSString *owner_bundle,
    NSString *owner_name
) {
    if (sm_is_expose_overlay_surface(
            window->layer, window->frame, context->screens, context->screens_len,
            owner_bundle, owner_name)) {
        scan->has_expose = true;
        return true;
    }
    if (window->layer == SM_LAYER_POPUP_MENU && sm_is_visible_alpha(window->alpha)) {
        scan->has_popup_menu = true;
        /* Keep scanning only to detect Mission Control and call sm_note_mission_control. */
        return false;
    }
    if (scan->found_front || scan->has_popup_menu) {
        return false;
    }
    if (!sm_rect_contains_within(window->frame, context->point.x, context->point.y, 0)) {
        return false;
    }
    /* Skip transparent overlays, Spaceman's click-through/ghost overlays, and
     * macOS 26/27's full-display layer-20 Dock backdrop (#729, #886). */
    if (!sm_is_visible_alpha(window->alpha)) {
        return false;
    }
    if (window->pid == context->own_pid
        && (window->layer == SM_LAYER_CLICK_THROUGH
            || window->layer == SM_LAYER_GHOST
            || (scan->focus_border_wid != 0u && window->wid == scan->focus_border_wid))) {
        return false;
    }
    if (window->layer == SM_LAYER_DOCK
        && sm_is_dock_owner(owner_bundle, owner_name)
        && window->frame.width > SM_DOCK_STRIP_MAX_THICKNESS
        && window->frame.height > SM_DOCK_STRIP_MAX_THICKNESS) {
        return false;
    }
    scan->found_front = true;
    if (window->layer == SM_LAYER_NORMAL && window->pid != context->own_pid) {
        scan->front_eligible = true;
        scan->front_id = window->wid;
    }
    return false;
}

int32_t spaceman_mac_hover_window_at(
    const SmPoint *point,
    const SmRect *screens,
    uint64_t screens_len,
    uint32_t *out_window_id
) {
    if (point == NULL || out_window_id == NULL || (screens_len > 0 && screens == NULL)) {
        return SM_ERR_INVALID;
    }
    *out_window_id = 0;
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (list == NULL) {
            return SM_ERR_UNAVAILABLE;
        }
        const SmHoverScanContext context = {
            .point = *point,
            .own_pid = (int32_t)getpid(),
            .screens = screens,
            .screens_len = screens_len,
        };
        SmHoverScan scan = { false, false, false, false, 0, sm_focus_border_window_id() };

        CFIndex count = CFArrayGetCount(list);
        for (CFIndex i = 0; i < count; i++) {
            const void *raw = CFArrayGetValueAtIndex(list, i);
            if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
                continue;
            }
            CFDictionaryRef entry = (CFDictionaryRef)raw;
            SmHoverWindow window = { 0, 0u, 0, 0.0, { 0, 0, 0, 0 } };
            if (!sm_ws_entry(entry, &window.pid, &window.wid, &window.layer)
                || !sm_ws_bounds(entry, &window.frame)) {
                continue;
            }
            window.alpha = sm_ws_alpha(entry);
            NSString *owner_name = sm_ws_owner_name(entry);
            NSString *owner_bundle = nil;
            if (window.layer == SM_LAYER_EXPOSE_DOCK
                || window.layer == SM_LAYER_EXPOSE_SHIELD
                || window.layer == SM_LAYER_DOCK) {
                owner_bundle = sm_owner_bundle_for_pid(window.pid);
            }
            if (sm_hover_scan_step(&scan, &context, &window, owner_bundle, owner_name)) {
                break;
            }
        }
        CFRelease(list);

        if (scan.has_expose) {
            sm_note_mission_control();
            return SM_ERR_NOT_FOUND;
        }
        if (scan.has_popup_menu || !scan.found_front || !scan.front_eligible) {
            return SM_ERR_NOT_FOUND;
        }
        *out_window_id = scan.front_id;
        return SM_OK;
    }
}

/* Short main-thread caches so repeated reads inside one 25 ms foreground tick
 * share a single WindowServer/AppKit sample while the next tick reads fresh.
 * Worker threads bypass these caches and query CoreGraphics directly. */
#define SM_INPUT_TICK_CACHE_NS     (8ull * 1000000ull)
#define SM_MOUSE_BUTTONS_MASK      (SM_MOUSE_LEFT | SM_MOUSE_RIGHT | SM_MOUSE_CENTER)

static uint64_t g_main_pointer_at_ns = 0ull;
static SmPoint g_main_pointer = { 0, 0 };

static uint64_t g_main_buttons_at_ns = 0ull;
static uint32_t g_main_buttons_mask = 0u;

static uint64_t g_main_mods_at_ns = 0ull;
static uint32_t g_main_mods_bits = 0u;
static uint64_t g_main_mods_tap_seq = 0ull;

static uint32_t sm_query_mouse_buttons_cg(void) {
    uint32_t mask = 0u;
    if (CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft)) {
        mask |= SM_MOUSE_LEFT;
    }
    if (CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonRight)) {
        mask |= SM_MOUSE_RIGHT;
    }
    if (CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonCenter)) {
        mask |= SM_MOUSE_CENTER;
    }
    return mask;
}

static uint32_t sm_main_mouse_buttons(void) {
    uint64_t now = spaceman_mac_now_ns();
    if (g_main_buttons_at_ns != 0ull && now >= g_main_buttons_at_ns
        && (now - g_main_buttons_at_ns) < SM_INPUT_TICK_CACHE_NS) {
        return g_main_buttons_mask;
    }
    /* `NSEvent.pressedMouseButtons` returns bits 0/1/2 for left/right/middle in one
     * call (combined session state, including synthetic drags); fall back to CG when
     * `NSApp` is not initialized (CLI or headless callers). */
    uint32_t mask = (NSApp != nil)
        ? (uint32_t)(NSEvent.pressedMouseButtons & (NSUInteger)SM_MOUSE_BUTTONS_MASK)
        : sm_query_mouse_buttons_cg();
    g_main_buttons_mask = mask;
    g_main_buttons_at_ns = now;
    return mask;
}

static uint32_t sm_query_held_modifiers_cg(void) {
    CGEventFlags hid = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState);
    CGEventFlags session = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    CGEventFlags flags = hid | session;
    uint32_t bits = 0u;
    if ((flags & kCGEventFlagMaskCommand) != 0) {
        bits |= SM_CARBON_COMMAND_KEY;
    }
    if ((flags & kCGEventFlagMaskControl) != 0) {
        bits |= SM_CARBON_CONTROL_KEY;
    }
    if ((flags & kCGEventFlagMaskAlternate) != 0) {
        bits |= SM_CARBON_OPTION_KEY;
        bool left = (flags & SM_DEVICE_LALT_MASK) != 0;
        bool right = (flags & SM_DEVICE_RALT_MASK) != 0;
        if (!left && !right) {
            left = CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, SM_VK_LEFT_OPTION);
            right = CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, SM_VK_RIGHT_OPTION);
        }
        if (left) {
            bits |= SM_HELD_OPTION_LEFT;
        }
        if (right) {
            bits |= SM_HELD_OPTION_RIGHT;
        }
    }
    if ((flags & kCGEventFlagMaskShift) != 0) {
        bits |= SM_CARBON_SHIFT_KEY;
    }
    return bits;
}

int32_t spaceman_mac_pointer_location(SmPoint *out_point) {
    if (out_point == NULL) {
        return SM_ERR_INVALID;
    }
    bool on_main = sm_is_main_thread();
    uint64_t now = 0ull;
    if (on_main) {
        now = spaceman_mac_now_ns();
        if (g_main_pointer_at_ns != 0ull && now >= g_main_pointer_at_ns
            && (now - g_main_pointer_at_ns) < SM_INPUT_TICK_CACHE_NS) {
            *out_point = g_main_pointer;
            return SM_OK;
        }
    }
    CGEventRef event = CGEventCreate(NULL);
    if (event == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    CGPoint location = CGEventGetLocation(event);
    CFRelease(event);
    SmPoint point = {
        .x = sm_round_i32(location.x),
        .y = sm_round_i32(location.y),
    };
    if (on_main) {
        g_main_pointer = point;
        g_main_pointer_at_ns = now;
    }
    *out_point = point;
    return SM_OK;
}

uint8_t spaceman_mac_left_mouse_down(void) {
    if (sm_is_main_thread()) {
        return (sm_main_mouse_buttons() & SM_MOUSE_LEFT) != 0u ? 1u : 0u;
    }
    return CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft)
        ? 1u
        : 0u;
}

uint32_t spaceman_mac_mouse_buttons(void) {
    if (sm_is_main_thread()) {
        return sm_main_mouse_buttons();
    }
    return sm_query_mouse_buttons_cg();
}

uint32_t spaceman_mac_held_modifiers(void) {
    if (!sm_is_main_thread()) {
        return sm_query_held_modifiers_cg();
    }
    uint64_t now = spaceman_mac_now_ns();
    uint64_t tap_seq = 0ull;
    (void)sm_input_tap_held_modifiers(NULL, &tap_seq);

    /* Reuse only within the same 8 ms tick window (and invalidate immediately on
     * any passive-tap flagsChanged) so every 25 ms tick samples CG and a chord
     * starting right as Secure Input engages can never be missed. */
    if (g_main_mods_at_ns != 0ull && now >= g_main_mods_at_ns
        && tap_seq == g_main_mods_tap_seq
        && (now - g_main_mods_at_ns) < SM_INPUT_TICK_CACHE_NS) {
        return g_main_mods_bits;
    }

    /* Record `tap_seq` captured before the CG query so a concurrent flagsChanged
     * event invalidates this entry on the next call. */
    uint32_t bits = sm_query_held_modifiers_cg();
    g_main_mods_bits = bits;
    g_main_mods_at_ns = now;
    g_main_mods_tap_seq = tap_seq;
    return bits;
}

int32_t spaceman_mac_recent_input(SmRecentInput *out) {
    if (out == NULL) {
        return SM_ERR_INVALID;
    }
    CGEventSourceStateID state = kCGEventSourceStateHIDSystemState;
    double left = CGEventSourceSecondsSinceLastEventType(state, kCGEventLeftMouseDown);
    double right = CGEventSourceSecondsSinceLastEventType(state, kCGEventRightMouseDown);
    out->key_down = CGEventSourceSecondsSinceLastEventType(state, kCGEventKeyDown);
    out->mouse_down = fmin(left, right);
    out->modifiers_changed = CGEventSourceSecondsSinceLastEventType(state, kCGEventFlagsChanged);
    CGEventFlags flags = CGEventSourceFlagsState(state);
    out->flags = (flags & kCGEventFlagMaskCommand) != 0 ? SM_RECENT_INPUT_COMMAND_HELD : 0ull;
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hooks (`ax.m`)                                           */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_hover_target(
    const uint8_t *payload,
    uint64_t payload_len,
    uint32_t *out_window_id
) {
    if (out_window_id == NULL || (payload_len > 0 && payload == NULL)) {
        return SM_ERR_INVALID;
    }
    *out_window_id = 0;
    @autoreleasepool {
        SmReader r;
        sm_reader_init(&r, payload, (size_t)payload_len);
        SmPoint point = { 0, 0 };
        int32_t own_pid = 0;
        uint32_t screen_count = 0;
        if (!sm_read_i32(&r, &point.x)
            || !sm_read_i32(&r, &point.y)
            || !sm_read_i32(&r, &own_pid)
            || !sm_read_u32(&r, &screen_count)
            || screen_count > 64u) {
            return SM_ERR_INVALID;
        }
        SmRect *screens = NULL;
        if (screen_count > 0) {
            screens = (SmRect *)calloc((size_t)screen_count, sizeof(*screens));
            if (screens == NULL) {
                return SM_ERR_FAILED;
            }
            for (uint32_t i = 0; i < screen_count; i++) {
                if (!sm_read_rect(&r, &screens[i])) {
                    free(screens);
                    return SM_ERR_INVALID;
                }
            }
        }
        uint32_t window_count = 0;
        if (!sm_read_u32(&r, &window_count) || window_count > 1024u) {
            free(screens);
            return SM_ERR_INVALID;
        }
        const SmHoverScanContext context = {
            .point = point,
            .own_pid = own_pid,
            .screens = screens,
            .screens_len = (uint64_t)screen_count,
        };
        SmHoverScan scan = { false, false, false, false, 0, 0u };
        for (uint32_t i = 0; i < window_count; i++) {
            SmHoverWindow window = { 0, 0u, 0, 0.0, { 0, 0, 0, 0 } };
            bool ok = sm_read_i32(&r, &window.pid)
                && sm_read_u32(&r, &window.wid)
                && sm_read_i64(&r, &window.layer)
                && sm_read_f64(&r, &window.alpha)
                && sm_read_rect(&r, &window.frame);
            NSString *owner_name = sm_read_opt_nsstring_ok(&r, &ok);
            NSString *owner_bundle = sm_read_opt_nsstring_ok(&r, &ok);
            if (!ok) {
                free(screens);
                return SM_ERR_INVALID;
            }
            if (!scan.has_expose) {
                (void)sm_hover_scan_step(&scan, &context, &window, owner_bundle, owner_name);
            }
        }
        free(screens);
        if (sm_reader_remaining(&r) != 0) {
            return SM_ERR_INVALID;
        }
        if (scan.has_expose || scan.has_popup_menu || !scan.found_front || !scan.front_eligible) {
            return SM_ERR_NOT_FOUND;
        }
        *out_window_id = scan.front_id;
        return SM_OK;
    }
}

SM_TEST_HOOK uint32_t spaceman_mac_test_focus_border_exclusion(void) {
    @autoreleasepool {
        uint32_t bits = 0u;
        const int32_t own_pid = 100;
        const uint32_t border_wid = 777u;
        const SmRect screen = { 0, 0, 1440, 900 };
        const SmPoint pt = { 200, 200 };

        const SmHoverScanContext context = {
            .point = pt,
            .own_pid = own_pid,
            .screens = &screen,
            .screens_len = 1u,
        };
        const SmHoverWindow editor = { 200, 42u, SM_LAYER_NORMAL, 1.0, screen };

        /* Bit 0: hover skips own focus border at layers 0, 3, and 8 and reaches the tile behind. */
        bool hover_skipped = true;
        const int64_t layers[3] = { SM_LAYER_NORMAL, SM_LAYER_FLOATING, 8 };
        for (size_t i = 0; i < 3u; i++) {
            SmHoverScan scan = { false, false, false, false, 0u, border_wid };
            const SmHoverWindow border = { own_pid, border_wid, layers[i], 0.5, screen };
            (void)sm_hover_scan_step(&scan, &context, &border, nil, @"Spaceman");
            (void)sm_hover_scan_step(&scan, &context, &editor, nil, @"Editor");
            if (!scan.found_front || !scan.front_eligible || scan.front_id != 42u) {
                hover_skipped = false;
            }
        }
        if (hover_skipped) {
            bits |= 1u;
        }

        /* Bit 1: other own-PID layer-0 windows (Settings/Onboarding) still block hover. */
        SmHoverScan own_ui = { false, false, false, false, 0u, border_wid };
        const SmHoverWindow settings = { own_pid, 778u, SM_LAYER_NORMAL, 1.0, screen };
        (void)sm_hover_scan_step(&own_ui, &context, &settings, nil, @"Spaceman");
        (void)sm_hover_scan_step(&own_ui, &context, &editor, nil, @"Editor");
        if (own_ui.found_front && !own_ui.front_eligible) {
            bits |= 2u;
        }

        /* Bit 2: sm_ws_ordinary_entry_with skips own focus border at layers 0 and 3. */
        int32_t out_pid = 0;
        uint32_t out_id = 0u;
        int64_t out_layer = 0;
        NSDictionary *border0 = @{
            (__bridge NSString *)kCGWindowOwnerPID: @(own_pid),
            (__bridge NSString *)kCGWindowNumber: @(border_wid),
            (__bridge NSString *)kCGWindowLayer: @(SM_LAYER_NORMAL),
        };
        NSDictionary *border3 = @{
            (__bridge NSString *)kCGWindowOwnerPID: @(own_pid),
            (__bridge NSString *)kCGWindowNumber: @(border_wid),
            (__bridge NSString *)kCGWindowLayer: @(SM_LAYER_FLOATING),
        };
        if (!sm_ws_ordinary_entry_with((__bridge CFDictionaryRef)border0, own_pid, border_wid,
                &out_pid, &out_id, &out_layer)
            && !sm_ws_ordinary_entry_with((__bridge CFDictionaryRef)border3, own_pid, border_wid,
                &out_pid, &out_id, &out_layer)) {
            bits |= 4u;
        }

        /* Bit 3: keeps other own-PID windows, foreign-PID windows, and zero border_wid. */
        NSDictionary *otherOwn = @{
            (__bridge NSString *)kCGWindowOwnerPID: @(own_pid),
            (__bridge NSString *)kCGWindowNumber: @(778u),
            (__bridge NSString *)kCGWindowLayer: @(SM_LAYER_NORMAL),
        };
        NSDictionary *foreign = @{
            (__bridge NSString *)kCGWindowOwnerPID: @(200),
            (__bridge NSString *)kCGWindowNumber: @(border_wid),
            (__bridge NSString *)kCGWindowLayer: @(SM_LAYER_NORMAL),
        };
        if (sm_ws_ordinary_entry_with((__bridge CFDictionaryRef)otherOwn, own_pid, border_wid,
                &out_pid, &out_id, &out_layer)
            && sm_ws_ordinary_entry_with((__bridge CFDictionaryRef)foreign, own_pid, border_wid,
                &out_pid, &out_id, &out_layer)
            && sm_ws_ordinary_entry_with((__bridge CFDictionaryRef)border0, own_pid, 0u,
                &out_pid, &out_id, &out_layer)) {
            bits |= 8u;
        }
        return bits;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_expose_overlay(const uint8_t *payload, uint64_t payload_len) {
    if (payload_len > 0 && payload == NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmReader r;
        sm_reader_init(&r, payload, (size_t)payload_len);
        int64_t layer = 0;
        SmRect frame = { 0, 0, 0, 0 };
        uint32_t screen_count = 0;
        if (!sm_read_i64(&r, &layer)
            || !sm_read_rect(&r, &frame)
            || !sm_read_u32(&r, &screen_count)
            || screen_count > 64u) {
            return SM_ERR_INVALID;
        }
        SmRect *screens = NULL;
        if (screen_count > 0) {
            screens = (SmRect *)calloc((size_t)screen_count, sizeof(*screens));
            if (screens == NULL) {
                return SM_ERR_FAILED;
            }
            for (uint32_t i = 0; i < screen_count; i++) {
                if (!sm_read_rect(&r, &screens[i])) {
                    free(screens);
                    return SM_ERR_INVALID;
                }
            }
        }
        bool ok = true;
        NSString *owner_bundle = sm_read_opt_nsstring_ok(&r, &ok);
        NSString *owner_name = sm_read_opt_nsstring_ok(&r, &ok);
        if (!ok || sm_reader_remaining(&r) != 0) {
            free(screens);
            return SM_ERR_INVALID;
        }
        bool matched = sm_is_expose_overlay_surface(
            layer, frame, screens, (uint64_t)screen_count, owner_bundle, owner_name);
        free(screens);
        return matched ? 1 : 0;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_round_i32(double value) {
    return sm_round_i32(value);
}

SM_TEST_HOOK int32_t spaceman_mac_test_screen_lock(void) {
    /* All 6 (loginwindow_frontmost, Option<session_locked>) combinations. */
    if (sm_screen_locked_from(false, true, false)) { return 1; }
    if (!sm_screen_locked_from(false, true, true)) { return 2; }
    if (sm_screen_locked_from(false, false, false)) { return 3; }
    if (sm_screen_locked_from(true, true, false)) { return 4; }
    if (!sm_screen_locked_from(true, true, true)) { return 5; }
    if (!sm_screen_locked_from(true, false, false)) { return 6; }

    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (dict == NULL) {
        return 7;
    }
    int64_t zero_val = 0;
    int64_t one_val = 1;
    CFNumberRef num_zero = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &zero_val);
    CFNumberRef num_one = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &one_val);
    int32_t fail = 0;
    if (num_zero == NULL || num_one == NULL) {
        fail = 8;
        goto done;
    }

    /* Empty dict -> unlocked. */
    if (sm_session_dict_is_locked(dict)) { fail = 9; goto done; }

    /* CFBoolean CGSSessionScreenIsLocked. */
    CFDictionarySetValue(dict, CFSTR("CGSSessionScreenIsLocked"), kCFBooleanTrue);
    if (!sm_session_dict_is_locked(dict)) { fail = 10; goto done; }
    CFDictionarySetValue(dict, CFSTR("CGSSessionScreenIsLocked"), kCFBooleanFalse);
    if (sm_session_dict_is_locked(dict)) { fail = 11; goto done; }

    /* CFNumber CGSSessionScreenIsLocked (0 / 1). */
    CFDictionarySetValue(dict, CFSTR("CGSSessionScreenIsLocked"), num_one);
    if (!sm_session_dict_is_locked(dict)) { fail = 12; goto done; }
    CFDictionarySetValue(dict, CFSTR("CGSSessionScreenIsLocked"), num_zero);
    if (sm_session_dict_is_locked(dict)) { fail = 13; goto done; }

    /* Wrong CF type (CFString) is ignored -> defaults to unlocked. */
    CFDictionarySetValue(dict, CFSTR("CGSSessionScreenIsLocked"), CFSTR("true"));
    if (sm_session_dict_is_locked(dict)) { fail = 14; goto done; }

    /* kCGSSessionOnConsoleKey false / 0 -> locked even when screen-locked is false/absent. */
    CFDictionaryRemoveAllValues(dict);
    CFDictionarySetValue(dict, CFSTR("kCGSSessionOnConsoleKey"), kCFBooleanFalse);
    if (!sm_session_dict_is_locked(dict)) { fail = 15; goto done; }
    CFDictionarySetValue(dict, CFSTR("kCGSSessionOnConsoleKey"), num_zero);
    CFDictionarySetValue(dict, CFSTR("CGSSessionScreenIsLocked"), kCFBooleanFalse);
    if (!sm_session_dict_is_locked(dict)) { fail = 16; goto done; }

    /* kCGSSessionOnConsoleKey true -> defers to CGSSessionScreenIsLocked. */
    CFDictionarySetValue(dict, CFSTR("kCGSSessionOnConsoleKey"), kCFBooleanTrue);
    if (sm_session_dict_is_locked(dict)) { fail = 17; goto done; }
    CFDictionarySetValue(dict, CFSTR("CGSSessionScreenIsLocked"), kCFBooleanTrue);
    if (!sm_session_dict_is_locked(dict)) { fail = 18; goto done; }

    /* Wrong CF type on kCGSSessionOnConsoleKey is ignored. */
    CFDictionaryRemoveAllValues(dict);
    CFDictionarySetValue(dict, CFSTR("kCGSSessionOnConsoleKey"), CFSTR("false"));
    if (sm_session_dict_is_locked(dict)) { fail = 19; goto done; }

done:
    if (num_zero != NULL) { CFRelease(num_zero); }
    if (num_one != NULL) { CFRelease(num_one); }
    CFRelease(dict);
    return fail;
}

SM_TEST_HOOK uint8_t spaceman_mac_test_launch_match(uint64_t observed, uint64_t recorded) {
    uint8_t mask = 0u;
    if (sm_same_launch(observed, recorded)) {
        mask |= 1u;
    }
    if (sm_kernel_start_matches_launch(observed, recorded)) {
        mask |= 2u;
    }
    return mask;
}

SM_TEST_HOOK uint8_t spaceman_mac_test_rect_reaches_point(const SmRect *rect, const SmPoint *point) {
    if (rect == NULL || point == NULL) {
        return 0u;
    }
    return sm_rect_contains_within(*rect, point->x, point->y, SM_RESIZE_BORDER_REACH) ? 1u : 0u;
}

SM_TEST_HOOK uint8_t spaceman_mac_test_self_proc_start(int32_t *out_pid, uint64_t *out_started_ms) {
    if (out_pid == NULL || out_started_ms == NULL) {
        return 0u;
    }
    int32_t pid = (int32_t)getpid();
    uint64_t started = 0;
    bool zombie = false;
    bool ok = sm_proc_start_ms(pid, &started, &zombie);
    uint64_t zero_started = 0;
    bool zero_zombie = false;
    bool zero_ok = sm_proc_start_ms(0, &zero_started, &zero_zombie);
    *out_pid = pid;
    *out_started_ms = started;
    return (ok && !zombie && started > 0 && !zero_ok) ? 1u : 0u;
}

SM_TEST_HOOK int32_t spaceman_mac_test_sample_bundled_app(
    SmAppId *out_app,
    uint8_t *out_bundle,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    if (out_app == NULL) {
        return SM_ERR_INVALID;
    }
    *out_app = (SmAppId){ 0, 0, 0 };
    @autoreleasepool {
        bool found = false;
        SmAppId best_app = { 0, 0, 0 };
        NSString *best_bundle = nil;
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            if (app.terminated) {
                continue;
            }
            int32_t pid = (int32_t)app.processIdentifier;
            if (pid <= 0) {
                continue;
            }
            NSString *bundle = app.bundleIdentifier;
            const char *utf8 = bundle.UTF8String;
            if (utf8 == NULL || utf8[0] == '\0') {
                continue;
            }
            uint64_t started = 0;
            bool zombie = false;
            if (!sm_proc_start_ms(pid, &started, &zombie) || zombie || started == 0) {
                continue;
            }
            uint64_t launched_at = sm_launch_time_for_app(app, pid);
            if (launched_at == 0 || !sm_kernel_start_matches_launch(started, launched_at)) {
                launched_at = started;
            }
            if (!found || launched_at < best_app.launched_at) {
                found = true;
                best_app = (SmAppId){ .launched_at = launched_at, .pid = pid, .reserved = 0 };
                best_bundle = [bundle copy];
            }
        }
        if (!found || best_bundle == nil) {
            return SM_ERR_NOT_FOUND;
        }
        const char *utf8 = best_bundle.UTF8String;
        if (utf8 == NULL || utf8[0] == '\0') {
            return SM_ERR_NOT_FOUND;
        }
        size_t len = strlen(utf8);
        if ((uint64_t)len > out_cap) {
            *out_len = (uint64_t)len;
            return SM_ERR_BUFFER_TOO_SMALL;
        }
        if (out_bundle == NULL) {
            return SM_ERR_INVALID;
        }
        memcpy(out_bundle, utf8, len);
        *out_app = best_app;
        *out_len = (uint64_t)len;
        return SM_OK;
    }
}
