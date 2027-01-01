/* Shared internal declarations for the .m files in `pkg/spaceman/macos/mac/`.
 * Never included from outside `pkg/spaceman/macos/mac/`.
 *
 * Concurrency rules:
 *   - `MANAGED_WINDOWS` AX handle cache (`apply.m`) and `fullscreen_apps` set (`observe.m`)
 *     MUST be guarded by `pthread_mutex_t` (NOT `_Thread_local`), so they stay immune to
 *     worker thread migration across `PoolTasks` slots.
 *   - `sm_pending_*` (`wire.h`) IS thread-local because a single Blood FFI call plus its
 *     immediate `copy_pending` never yields or migrates OS threads mid-function.
 *   - Log wording: the live recovery gauntlet (on the dev branch) fails if `agent.log` contains `panic`,
 *     `error`, or `fatal` (case-insensitive) on a healthy run. Never emit those words in
 *     benign/info/startup log lines.
 */
#pragma once

#include "spaceman_mac.h"
#include "wire.h"

#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __OBJC__
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#endif

/* Custom `NSEventTypeApplicationDefined` subtype used by `spaceman_mac_wake_main`. */
#define SM_WAKE_EVENT_SUBTYPE 0x534D /* "SM" */

/* Shared AX messaging timeouts (seconds) and incarnation tolerances (ms). */
#define SM_AX_TIMEOUT_DEFAULT_SEC 0.5f
#define SM_AX_TIMEOUT_FAST_SEC    0.05f
#define SM_AX_UNANSWERED_MS       350u
#define SM_LAUNCH_TOLERANCE_MS    250ull
#define SM_KERNEL_START_LAG_MS    10000ull

/* Shared window layers (matches oracle `src/macos/ax.rs`). */
#define SM_LAYER_GHOST            (-1)
#define SM_LAYER_NORMAL           0
#define SM_LAYER_FLOATING         3
#define SM_LAYER_CLICK_THROUGH    4
#define SM_LAYER_MODAL            8
#define SM_LAYER_EXPOSE_DOCK      18
#define SM_LAYER_EXPOSE_SHIELD    19
#define SM_LAYER_DOCK             20
#define SM_LAYER_MAIN_MENU        24
#define SM_LAYER_HUD              25
#define SM_LAYER_POPUP_MENU       101

/* ------------------------------------------------------------------------- */
/* `runtime.m`: main-thread guard, event ring, sticky bits, menu cancel, log */
/* ------------------------------------------------------------------------- */

bool sm_is_main_thread(void);
void sm_wake_main(void);
void sm_sticky_set(uint32_t bits);
/* Pushes a framed record into the 256 KiB ring and wakes main.
 * `priority == true` may use the reserved 32 KiB tail (control/lifecycle events);
 * `priority == false` (`TouchReport`, `Key`) is dropped/evicted first on overflow. */
bool sm_event_push(uint16_t kind, uint16_t flags, const void *payload, uint32_t len, bool priority);
void sm_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
bool sm_is_own_pid(int32_t pid);
bool sm_is_own_bundle_id(const char *bundle_id);
bool sm_valid_bundle_id(const uint8_t *bytes, uint64_t len);
/* Strict RFC 3629 UTF-8 validator (pure C, zero allocations/locks, async-signal-safe). */
bool sm_is_valid_utf8(const uint8_t *bytes, size_t len);

static inline uint64_t sm_abs_diff_u64(uint64_t a, uint64_t b) {
    return a >= b ? (a - b) : (b - a);
}

static inline bool sm_rect_equal(SmRect a, SmRect b) {
    return a.x == b.x && a.y == b.y && a.width == b.width && a.height == b.height;
}

static inline bool sm_rect_contains_center(SmRect outer, SmRect inner) {
    int64_t cx = (int64_t)inner.x + (int64_t)inner.width / 2;
    int64_t cy = (int64_t)inner.y + (int64_t)inner.height / 2;
    int64_t left = (int64_t)outer.x;
    int64_t top = (int64_t)outer.y;
    return cx >= left
        && cx < left + (int64_t)outer.width
        && cy >= top
        && cy < top + (int64_t)outer.height;
}
/* Current key NSWindow.windowNumber of Spaceman's own process (0 when none), thread-safe. */
uint32_t sm_own_key_window_id(void);
/* Current NSWindow.windowNumber of Spaceman's click-through focus border panel (0 when hidden),
 * thread-safe. The border sits at its target window's layer (0..23) rather than
 * SM_LAYER_CLICK_THROUGH (#1007), so WindowServer scans exclude it by (own PID, window ID). */
uint32_t sm_focus_border_window_id(void);
void sm_status_item_cancel_tracking(void);
void sm_hud_cancel_menu_tracking(void);
void sm_settings_cancel_tracking(void);
void sm_install_app_main_menu(void);
bool sm_settings_is_visible(void);
bool sm_onboarding_is_visible(void);
void sm_focus_activate_own_window(CGWindowID window_id);

/* ------------------------------------------------------------------------- */
/* `displays.m`: coordinate flip, UUID <-> CGDirectDisplayID, space times    */
/* ------------------------------------------------------------------------- */

double sm_primary_screen_height(void);
SmRect sm_rect_from_cg(CGRect r);
CGRect sm_cg_from_rect(SmRect r);
/* Converts an AppKit bottom-left global rect to CG top-left global `SmRect`. */
SmRect sm_rect_from_appkit(CGRect appkit_rect, double primary_height);
/* Converts a CG top-left global `SmRect` to AppKit bottom-left global `CGRect`. */
CGRect sm_appkit_from_rect(SmRect cg_rect, double primary_height);
/* Resolves a `DisplayOutput.id` UUID string (UTF-8, not NUL-terminated) to its
 * `CGDirectDisplayID` (populated on `displays_snapshot` and refreshed on miss). */
bool sm_display_id_for_uuid(const uint8_t *uuid, size_t uuid_len, CGDirectDisplayID *out_id);
void sm_displays_invalidate_uuid_cache(void);
void sm_note_active_space_changed(void);
void sm_note_application_unhidden(void);
void sm_note_mission_control(void);

#ifdef __OBJC__
NSScreen *sm_primary_screen(void);
NSScreen *sm_screen_for_display_id(CGDirectDisplayID display_id);
NSScreen *sm_screen_for_uuid(const uint8_t *uuid, size_t uuid_len);
NSArray<NSValue *> *sm_menu_bar_strips(void);
#endif

/* ------------------------------------------------------------------------- */
/* `ax.m`: dynamic `_AXUIElementGetWindow`, AX helpers, process incarnation  */
/* ------------------------------------------------------------------------- */

/* Shared AX attempt status codes (apply.m, focus.m, observe.m). */
#define SM_ATTEMPT_OK          0
#define SM_ATTEMPT_GONE        1
#define SM_ATTEMPT_UNAVAILABLE 2
#define SM_ATTEMPT_UNANSWERED  3

/* Rounds `value` to i32 with Rust `as i32` saturation (NaN -> 0, +-inf -> INT32_MAX/MIN). */
int32_t sm_round_i32(double value);
/* Rounds `value` to u64 with saturation (NaN / <= 0 -> 0, >= 2^64 -> UINT64_MAX). */
uint64_t sm_round_u64(double value);
/* Formats an `AXError` without emitting "error", "panic", or "fatal". */
const char *sm_ax_status_name(AXError err, char *scratch, size_t scratch_cap);
bool sm_dict_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out);
bool sm_ws_bounds(CFDictionaryRef entry, SmRect *out_frame);
double sm_ws_alpha(CFDictionaryRef entry);
bool sm_unanswered(AXError err, uint64_t started_ns);
AXError sm_ax_get_window(AXUIElementRef element, CGWindowID *out_window_id);
AXUIElementRef sm_ax_create_app(int32_t pid, float timeout_sec);
void sm_ax_set_timeout(AXUIElementRef element, float timeout_sec);
bool sm_ax_window_frame(AXUIElementRef window, SmRect *out_frame);
AXError sm_ax_set_position(AXUIElementRef window, SmRect frame);
AXError sm_ax_set_size(AXUIElementRef window, SmRect frame);
bool sm_ax_is_settable(AXUIElementRef element, CFStringRef attr, AXError *out_err);
bool sm_ax_optional_bool(AXUIElementRef element, CFStringRef attr, bool *out_val, AXError *out_err);
CFTypeRef sm_ax_copy_attr(AXUIElementRef element, CFStringRef attr, AXError *out_err);
bool sm_ax_is_desktop_role(CFStringRef role, CFStringRef subrole);
bool sm_ax_is_sheet_role(CFStringRef role);
AXUIElementRef sm_ax_copy_sheet_parent(AXUIElementRef element);
bool sm_ax_should_ignore_missing_window_id(CFStringRef role, CFStringRef subrole);

/* Process incarnation (`proc_pidinfo(PROC_PIDTBSDINFO)` + zombie rejection `pbi_status == 5`). */
bool sm_proc_start_ms(int32_t pid, uint64_t *out_ms, bool *out_zombie);
bool sm_same_launch(uint64_t observed, uint64_t recorded);
bool sm_kernel_start_matches_launch(uint64_t started, uint64_t recorded);
bool sm_app_id_for_pid(int32_t pid, SmAppId *out_app);
bool sm_app_incarnation_matches(SmAppId app);
bool sm_app_id_equal(SmAppId a, SmAppId b);
bool sm_win_id_equal(SmWindowId a, SmWindowId b);
bool sm_is_modal_rescue_layer(int64_t layer);
bool sm_is_visible_alpha(double alpha);

#ifdef __OBJC__
bool sm_is_own_running_app(NSRunningApplication *application, int32_t pid);
uint64_t sm_launch_time_for_app(NSRunningApplication *application, int32_t pid);
NSRunningApplication *sm_running_app_for_id(SmAppId app);
#endif

/* ------------------------------------------------------------------------- */
/* `observe.m`: mutex-guarded `fullscreen_apps` set & classification helpers */
/* ------------------------------------------------------------------------- */

/* Guarded by an internal `pthread_mutex_t` in `observe.m` (never TLS). */
bool sm_observed_app_has_fullscreen(SmAppId app);
bool sm_is_transient_ax_error(AXError err);
bool sm_is_rescuable_window_element(
    SmWindowId id, const char *bundle_id, bool accessory, int64_t layer,
    bool is_focused, AXUIElementRef window, AXError *out_err
);

/* ------------------------------------------------------------------------- */
/* `apply.m`: mutex-guarded `MANAGED_WINDOWS` AX handle cache                */
/* ------------------------------------------------------------------------- */

/* All functions below lock an internal `pthread_mutex_t` in `apply.m` (never TLS).
 * Callers receive a retained `AXUIElementRef` from `sm_managed_copy_window` and must
 * `CFRelease` it when done. */
typedef int32_t (*SmWindowAttemptFn)(AXUIElementRef window, void *context);
__attribute__((visibility("hidden")))
int32_t sm_with_managed_window_attempt(
    SmWindowId id,
    SmWindowAttemptFn operation,
    void *context,
    bool *out_unanswered
);
void sm_managed_cache_window(SmWindowId id, AXUIElementRef window);
AXUIElementRef sm_managed_copy_window(SmWindowId id);
void sm_managed_evict_window(SmWindowId id);
void sm_managed_evict_app(SmAppId app);
void sm_managed_prune_app(
    SmAppId app,
    const SmWindowId *keep,
    size_t keep_len,
    const uint32_t *server_ids,
    size_t server_ids_len,
    bool server_known
);
bool sm_managed_window_is_minimized(SmWindowId id);
bool sm_managed_window_is_fullscreen(SmWindowId id);
bool sm_managed_app_has_fullscreen(SmAppId app);
/* Per-app `kAXErrorAPIDisabled` tracking (mutex-guarded fixed-capacity set, never TLS).
 * Any non-`kAXErrorAPIDisabled` result clears the app immediately. */
void sm_note_app_ax_status(SmAppId app, AXError err);
void sm_clear_app_ax_blocked(SmAppId app);

/* ------------------------------------------------------------------------- */
/* `input.m`: passive key-tap modifier tracking (thread-safe, atomic)        */
/* ------------------------------------------------------------------------- */

/* Returns true while the passive key tap is running and tracking modifier flags,
 * writing the latest Carbon modifier mask to `*out_modifiers` and a monotonic
 * change counter to `*out_seq`. Clears on tap disable, timeout, or teardown. */
bool sm_input_tap_held_modifiers(uint32_t *out_modifiers, uint64_t *out_seq);

/* ------------------------------------------------------------------------- */
/* `icons.m` & preview render hooks (Obj-C only, main thread)                */
/* ------------------------------------------------------------------------- */

#ifdef __OBJC__
/* Cached bundle identifier of the enclosing `.app` (resolving symlinks), or `nil` when unbundled. */
NSString *sm_enclosing_bundle_id(void);
NSString *sm_nsstring_from_utf8(const uint8_t *bytes, size_t len);
NSString *sm_icon_app_name(NSString *bundle_id);
NSImage *sm_icon_for_bundle(NSString *bundle_id, CGFloat pixel_size);
NSString *sm_icon_fallback_name(NSString *bundle_id);

/* Offscreen view builders called by `preview.m` (zero windows ordered on screen). */
NSView *sm_preview_build_status_item(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_hud(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_window_overlay(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_drag_outline(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_permission_guide(bool protected_mode, CGSize size);
NSView *sm_preview_build_settings(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_onboarding(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_switcher(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_ghost_slots(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_focus_border(const uint8_t *payload, size_t len, CGSize size);
NSView *sm_preview_build_focus_dim(const uint8_t *payload, size_t len, CGSize size);
#endif
