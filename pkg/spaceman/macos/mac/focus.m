/* Single-window SkyLight focus and whole-app Accessibility/AppKit fallback
 * (`pkg/spaceman/macos/mac/focus.m`).
 *
 * Faithful port of oracle `src/macos/apply/focus.rs` and
 * `src/macos/apply/single_window.rs`.
 */

#include "internal.h"
#include "spaceman_mac_test.h"

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

#define SM_FRONTMOST_POLL_MS        10ull
#define SM_FRONTMOST_REASSERT_EVERY 5u
#define SM_FRONTMOST_REASSERTS      3u

#define SM_CPS_USER_GENERATED       0x200ul
#define SM_EVENT_RECORD_LENGTH      0xf8u
#define SM_EVENT_BUFFER_SIZE        0x100u
#define SM_KEY_WINDOW_EVENT_DOWN    0x01u
#define SM_KEY_WINDOW_EVENT_UP      0x02u
#define SM_OFF_CONTENT_COORDINATE   300000.0
#define SM_MIN_TESTED_MACOS_MAJOR   14u
#define SM_MAX_TESTED_MACOS_MAJOR   27u

static const char *const kSkyLightPath =
    "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight";

/* ------------------------------------------------------------------------- */
/* SkyLight single-window activation (`apply/single_window.rs`)              */
/* ------------------------------------------------------------------------- */

typedef struct SmProcessSerialNumber {
    uint32_t high_long_of_psn;
    uint32_t low_long_of_psn;
} SmProcessSerialNumber;

typedef struct __attribute__((aligned(8))) SmKeyWindowRecord {
    uint8_t bytes[SM_EVENT_BUFFER_SIZE];
} SmKeyWindowRecord;

_Static_assert(
    sizeof(SmKeyWindowRecord) == 0x100 && _Alignof(SmKeyWindowRecord) == 8,
    "SmKeyWindowRecord ABI"
);

typedef int32_t (*SmGetProcessForPidFn)(pid_t pid, SmProcessSerialNumber *psn);
typedef int32_t (*SmSetFrontProcessWithOptionsFn)(
    const SmProcessSerialNumber *psn,
    CGWindowID window_id,
    unsigned long options
);
typedef int32_t (*SmPostEventRecordToFn)(const SmProcessSerialNumber *psn, uint8_t *record);

typedef struct SmSkyLightFunctions {
    SmGetProcessForPidFn get_process_for_pid;
    SmSetFrontProcessWithOptionsFn set_front_process_with_options;
    SmPostEventRecordToFn post_event_record_to;
} SmSkyLightFunctions;

static bool sm_parse_macos_major(const char *version, uint32_t *out_major) {
    if (version == NULL) {
        return false;
    }
    while (*version == ' ' || *version == '\t' || *version == '\n' || *version == '\r') {
        version++;
    }
    if (*version < '0' || *version > '9') {
        return false;
    }
    uint64_t value = 0;
    while (*version >= '0' && *version <= '9') {
        value = value * 10ull + (uint64_t)(*version - '0');
        if (value > (uint64_t)UINT32_MAX) {
            return false;
        }
        version++;
    }
    if (*version != '.') {
        while (*version == ' ' || *version == '\t' || *version == '\n' || *version == '\r') {
            version++;
        }
        if (*version != '\0') {
            return false;
        }
    }
    *out_major = (uint32_t)value;
    return true;
}

static bool sm_is_tested_macos_major(uint32_t major) {
    return major >= SM_MIN_TESTED_MACOS_MAJOR && major <= SM_MAX_TESTED_MACOS_MAJOR;
}

static bool sm_current_macos_version(char *buf, size_t cap) {
    if (cap == 0) {
        return false;
    }
    size_t len = cap - 1;
    memset(buf, 0, cap);
    if (sysctlbyname("kern.osproductversion", buf, &len, NULL, 0) != 0 || len == 0) {
        return false;
    }
    buf[cap - 1] = '\0';
    return buf[0] != '\0';
}

static void *sm_resolve_skylight_symbol(const char *name, void **handle) {
    void *loaded = dlsym(RTLD_DEFAULT, name);
    if (loaded != NULL) {
        return loaded;
    }
    if (*handle == NULL) {
        *handle = dlopen(kSkyLightPath, RTLD_LAZY | RTLD_LOCAL);
        if (*handle == NULL) {
            return NULL;
        }
    }
    return dlsym(*handle, name);
}

static const SmSkyLightFunctions *sm_skylight_functions(void) {
    static dispatch_once_t once;
    static SmSkyLightFunctions fns;
    static bool available = false;
    dispatch_once(&once, ^{
        char version[64];
        bool have_version = sm_current_macos_version(version, sizeof(version));
        uint32_t major = 0;
        bool tested = have_version
            && sm_parse_macos_major(version, &major)
            && sm_is_tested_macos_major(major);
        if (!tested) {
            sm_log("spaceman: disabling SkyLight single-window focus on untested macOS %s "
                   "(verified %u..=%u); falling back to AXFrontmost",
                   have_version ? version : "unknown",
                   SM_MIN_TESTED_MACOS_MAJOR,
                   SM_MAX_TESTED_MACOS_MAJOR);
            return;
        }
        void *handle = NULL;
        void *s_get = sm_resolve_skylight_symbol("GetProcessForPID", &handle);
        void *s_front = sm_resolve_skylight_symbol("_SLPSSetFrontProcessWithOptions", &handle);
        void *s_post = sm_resolve_skylight_symbol("SLPSPostEventRecordTo", &handle);
        if (s_get == NULL || s_front == NULL || s_post == NULL) {
            if (handle != NULL) {
                dlclose(handle);
            }
            return;
        }
        memcpy(&fns.get_process_for_pid, &s_get, sizeof(fns.get_process_for_pid));
        memcpy(&fns.set_front_process_with_options, &s_front,
               sizeof(fns.set_front_process_with_options));
        memcpy(&fns.post_event_record_to, &s_post, sizeof(fns.post_event_record_to));
        available = true;
    });
    return available ? &fns : NULL;
}

static void sm_build_key_window_record(
    SmKeyWindowRecord *record,
    CGWindowID window_id,
    uint32_t event_type
) {
    memset(record->bytes, 0, sizeof(record->bytes));
    uint32_t length = SM_EVENT_RECORD_LENGTH;
    double coord = SM_OFF_CONTENT_COORDINATE;
    memcpy(record->bytes + 0x04, &length, sizeof(length));
    memcpy(record->bytes + 0x08, &event_type, sizeof(event_type));
    memcpy(record->bytes + 0x10, &coord, sizeof(coord));
    memcpy(record->bytes + 0x18, &coord, sizeof(coord));
    memcpy(record->bytes + 0x20, &coord, sizeof(coord));
    memcpy(record->bytes + 0x28, &coord, sizeof(coord));
    record->bytes[0x3a] = 0x10u;
    memcpy(record->bytes + 0x3c, &window_id, sizeof(window_id));
}

typedef int32_t (*SmPostRecordCallback)(SmKeyWindowRecord *record, void *context);

static bool sm_post_key_window_pair(
    CGWindowID window_id,
    SmPostRecordCallback post,
    void *context
) {
    SmKeyWindowRecord down;
    sm_build_key_window_record(&down, window_id, SM_KEY_WINDOW_EVENT_DOWN);
    if (post(&down, context) != 0) {
        return false;
    }
    SmKeyWindowRecord up;
    sm_build_key_window_record(&up, window_id, SM_KEY_WINDOW_EVENT_UP);
    return post(&up, context) == 0;
}

typedef struct SmSkyLightPostContext {
    const SmSkyLightFunctions *fns;
    const SmProcessSerialNumber *psn;
} SmSkyLightPostContext;

static int32_t sm_post_record_skylight(SmKeyWindowRecord *record, void *raw) {
    SmSkyLightPostContext *state = (SmSkyLightPostContext *)raw;
    return state->fns->post_event_record_to(state->psn, record->bytes);
}

static bool sm_activate_single_window(int32_t pid, CGWindowID window_id) {
    if (pid <= 0 || window_id == 0) {
        return false;
    }
    const SmSkyLightFunctions *fns = sm_skylight_functions();
    if (fns == NULL) {
        return false;
    }
    SmProcessSerialNumber psn = { 0, 0 };
    if (fns->get_process_for_pid((pid_t)pid, &psn) != 0) {
        return false;
    }
    if (psn.high_long_of_psn == 0 && psn.low_long_of_psn == 0) {
        return false;
    }
    if (fns->set_front_process_with_options(&psn, window_id, SM_CPS_USER_GENERATED) != 0) {
        return false;
    }
    SmSkyLightPostContext state = { fns, &psn };
    return sm_post_key_window_pair(window_id, sm_post_record_skylight, &state);
}

void sm_focus_activate_own_window(CGWindowID window_id) {
    /* Reuse `sm_activate_single_window` so SkyLight both promotes our PSN and
     * delivers the key-window record; also request AppKit activation so
     * `NSApp.isActive` and the window's key state update on the same turn. */
    (void)sm_activate_single_window((int32_t)getpid(), window_id);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (NSApp != nil) {
        [NSApp activateIgnoringOtherApps:YES];
    }
    NSRunningApplication *current = [NSRunningApplication currentApplication];
    if (current != nil) {
        (void)[current activateWithOptions:NSApplicationActivateIgnoringOtherApps];
    }
#pragma clang diagnostic pop
}

/* ------------------------------------------------------------------------- */
/* Focus orchestration (`apply/focus.rs`)                                    */
/* ------------------------------------------------------------------------- */

typedef enum SmSingleWindowFocus {
    SM_SINGLE_FOCUSED = 0,
    SM_SINGLE_UNAVAILABLE = 1,
    SM_SINGLE_WINDOW_UNAVAILABLE = 2,
    SM_SINGLE_UNANSWERED = 3,
} SmSingleWindowFocus;

typedef enum SmAppFocus {
    SM_APP_FOCUSED = 0,
    SM_APP_UNAVAILABLE = 1,
    SM_APP_WINDOW_GONE = 2,
    SM_APP_UNANSWERED = 3,
} SmAppFocus;

typedef struct SmRaiseContext {
    bool set_focus;
    bool unanswered;
} SmRaiseContext;

typedef struct SmPreflightContext {
    AXUIElementRef window;
} SmPreflightContext;

static bool sm_ax_has_frame(void *raw, bool *out_unanswered) {
    SmPreflightContext *state = (SmPreflightContext *)raw;
    SmRect frame;
    uint64_t started = spaceman_mac_now_ns();
    if (sm_ax_window_frame(state->window, &frame)) {
        *out_unanswered = false;
        return true;
    }
    *out_unanswered = sm_elapsed_unanswered(started);
    return false;
}

static int32_t sm_interpret_main_preflight(
    AXError main_err,
    bool main_unanswered,
    bool (*has_frame)(void *context, bool *out_unanswered),
    void *context
) {
    if (main_err == kAXErrorSuccess) {
        return SM_ATTEMPT_OK;
    }
    if (main_err == kAXErrorInvalidUIElement) {
        return SM_ATTEMPT_GONE;
    }
    if (main_unanswered) {
        return SM_ATTEMPT_UNANSWERED;
    }
    bool frame_unanswered = false;
    if (has_frame(context, &frame_unanswered)) {
        return SM_ATTEMPT_OK;
    }
    return frame_unanswered ? SM_ATTEMPT_UNANSWERED : SM_ATTEMPT_UNAVAILABLE;
}

static int32_t sm_prepare_single_attempt(AXUIElementRef window, void *context) {
    bool *unanswered = (bool *)context;
    uint64_t started = spaceman_mac_now_ns();
    AXError err = AXUIElementSetAttributeValue(window, CFSTR("AXMain"), kCFBooleanTrue);
    SmPreflightContext frame_state = { .window = window };
    int32_t attempt = sm_interpret_main_preflight(
        err, sm_unanswered(err, started), sm_ax_has_frame, &frame_state);
    if (attempt == SM_ATTEMPT_UNANSWERED && unanswered != NULL) {
        *unanswered = true;
    }
    return attempt;
}

static int32_t sm_raise_fronted_attempt(AXUIElementRef window, void *context) {
    bool *unanswered = (bool *)context;
    uint64_t started = spaceman_mac_now_ns();
    AXError raised = AXUIElementPerformAction(window, CFSTR("AXRaise"));
    if (sm_unanswered(raised, started)) {
        if (unanswered != NULL) {
            *unanswered = true;
        }
        return SM_ATTEMPT_UNANSWERED;
    }
    if (raised == kAXErrorInvalidUIElement) {
        return SM_ATTEMPT_GONE;
    }
    started = spaceman_mac_now_ns();
    AXError focused_err =
        AXUIElementSetAttributeValue(window, CFSTR("AXFocused"), kCFBooleanTrue);
    if (raised == kAXErrorSuccess) {
        return SM_ATTEMPT_OK;
    }
    if (sm_unanswered(focused_err, started)) {
        if (unanswered != NULL) {
            *unanswered = true;
        }
        return SM_ATTEMPT_UNANSWERED;
    }
    return SM_ATTEMPT_UNAVAILABLE;
}

typedef struct SmRaiseOps {
    AXError (*set_main)(void *context, bool *out_unanswered);
    AXError (*set_focused)(void *context, bool *out_unanswered);
    AXError (*perform_raise)(void *context, bool *out_unanswered);
    void *context;
} SmRaiseOps;

static int32_t sm_raise_with_focus_with(
    const SmRaiseOps *ops,
    bool set_focus,
    bool *out_unanswered
) {
    if (set_focus) {
        /* Best-effort attributes before `AXRaise`; some apps ignore or reject them.
         * Keep unanswered short-circuits so a hung app does not stall follow-up calls,
         * while `AXRaise` alone decides `SM_ATTEMPT_GONE` / `SM_ATTEMPT_UNAVAILABLE`. */
        bool main_unanswered = false;
        (void)ops->set_main(ops->context, &main_unanswered);
        if (main_unanswered) {
            if (out_unanswered != NULL) {
                *out_unanswered = true;
            }
            return SM_ATTEMPT_UNANSWERED;
        }
        bool focused_unanswered = false;
        (void)ops->set_focused(ops->context, &focused_unanswered);
        if (focused_unanswered) {
            if (out_unanswered != NULL) {
                *out_unanswered = true;
            }
            return SM_ATTEMPT_UNANSWERED;
        }
    }
    bool raise_unanswered = false;
    AXError raised = ops->perform_raise(ops->context, &raise_unanswered);
    if (raised == kAXErrorSuccess) {
        return SM_ATTEMPT_OK;
    }
    if (raised == kAXErrorInvalidUIElement) {
        return SM_ATTEMPT_GONE;
    }
    if (raise_unanswered) {
        if (out_unanswered != NULL) {
            *out_unanswered = true;
        }
        return SM_ATTEMPT_UNANSWERED;
    }
    return SM_ATTEMPT_UNAVAILABLE;
}

static AXError sm_ax_set_main(void *raw, bool *out_unanswered) {
    SmPreflightContext *state = (SmPreflightContext *)raw;
    uint64_t started = spaceman_mac_now_ns();
    AXError err = AXUIElementSetAttributeValue(state->window, CFSTR("AXMain"), kCFBooleanTrue);
    *out_unanswered = sm_unanswered(err, started);
    return err;
}

static AXError sm_ax_set_focused(void *raw, bool *out_unanswered) {
    SmPreflightContext *state = (SmPreflightContext *)raw;
    uint64_t started = spaceman_mac_now_ns();
    AXError err = AXUIElementSetAttributeValue(state->window, CFSTR("AXFocused"), kCFBooleanTrue);
    *out_unanswered = sm_unanswered(err, started);
    return err;
}

static AXError sm_ax_perform_raise(void *raw, bool *out_unanswered) {
    SmPreflightContext *state = (SmPreflightContext *)raw;
    uint64_t started = spaceman_mac_now_ns();
    AXError err = AXUIElementPerformAction(state->window, CFSTR("AXRaise"));
    *out_unanswered = sm_unanswered(err, started);
    return err;
}

static int32_t sm_raise_with_focus_attempt(AXUIElementRef window, void *context) {
    SmRaiseContext *args = (SmRaiseContext *)context;
    SmPreflightContext window_state = { .window = window };
    SmRaiseOps ops = {
        .set_main = sm_ax_set_main,
        .set_focused = sm_ax_set_focused,
        .perform_raise = sm_ax_perform_raise,
        .context = &window_state,
    };
    return sm_raise_with_focus_with(&ops, args->set_focus, &args->unanswered);
}

static int32_t sm_raise_window_with_focus(SmWindowId id, bool set_focus, bool *out_unanswered) {
    SmRaiseContext args = { .set_focus = set_focus, .unanswered = false };
    bool lookup_unanswered = false;
    int32_t status = sm_with_managed_window_attempt(
        id, sm_raise_with_focus_attempt, &args, &lookup_unanswered);
    if (out_unanswered != NULL) {
        *out_unanswered = args.unanswered || lookup_unanswered;
    }
    return status;
}

typedef struct SmFocusOps {
    /* Single-window sequence (`sm_single_window_sequence_with`). */
    bool (*incarnation_matches)(void *context);
    void (*evict_stale_app)(void *context);
    int32_t (*prepare_window)(void *context);
    bool (*activate_single)(void *context);
    int32_t (*raise_fronted)(void *context);
    /* Whole-app sequence (`sm_focus_sequence_with`). */
    int32_t (*raise_with_focus)(void *context);
    AXError (*bring_frontmost)(void *context, bool *out_unanswered);
    bool (*activate_app)(void *context);
    /* Top-level orchestration and polling (`sm_focus_window_with` / `sm_confirm_frontmost_with`). */
    SmSingleWindowFocus (*focus_single)(void *context);
    SmAppFocus (*focus_app)(void *context);
    bool (*is_frontmost)(void *context);
    void (*sleep_ms)(void *context, uint64_t ms);
    void *context;
} SmFocusOps;

static int32_t sm_status_to_attempt(int32_t status, bool unanswered) {
    if (status == SM_OK) {
        return SM_ATTEMPT_OK;
    }
    if (status == SM_ERR_GONE) {
        return SM_ATTEMPT_GONE;
    }
    return unanswered ? SM_ATTEMPT_UNANSWERED : SM_ATTEMPT_UNAVAILABLE;
}

static SmSingleWindowFocus sm_single_window_sequence_with(const SmFocusOps *ops) {
    if (!ops->incarnation_matches(ops->context)) {
        ops->evict_stale_app(ops->context);
        return SM_SINGLE_WINDOW_UNAVAILABLE;
    }
    int32_t prep = ops->prepare_window(ops->context);
    if (prep == SM_ATTEMPT_GONE) {
        return SM_SINGLE_WINDOW_UNAVAILABLE;
    }
    if (prep != SM_ATTEMPT_OK) {
        return prep == SM_ATTEMPT_UNANSWERED ? SM_SINGLE_UNANSWERED : SM_SINGLE_UNAVAILABLE;
    }
    if (!ops->activate_single(ops->context)) {
        return SM_SINGLE_UNAVAILABLE;
    }
    int32_t raised = ops->raise_fronted(ops->context);
    if (raised == SM_ATTEMPT_OK) {
        return SM_SINGLE_FOCUSED;
    }
    if (raised == SM_ATTEMPT_GONE) {
        return SM_SINGLE_WINDOW_UNAVAILABLE;
    }
    return raised == SM_ATTEMPT_UNANSWERED ? SM_SINGLE_UNANSWERED : SM_SINGLE_UNAVAILABLE;
}

static SmAppFocus sm_focus_sequence_with(const SmFocusOps *ops) {
    int32_t raised = ops->raise_with_focus(ops->context);
    if (raised == SM_ATTEMPT_GONE) {
        return SM_APP_WINDOW_GONE;
    }
    if (raised != SM_ATTEMPT_OK) {
        return raised == SM_ATTEMPT_UNANSWERED ? SM_APP_UNANSWERED : SM_APP_UNAVAILABLE;
    }
    bool frontmost_unanswered = false;
    AXError frontmost_err = ops->bring_frontmost(ops->context, &frontmost_unanswered);
    bool frontmost = frontmost_err == kAXErrorSuccess;
    bool activated = ops->activate_app(ops->context);
    if (frontmost || activated) {
        return SM_APP_FOCUSED;
    }
    return frontmost_unanswered ? SM_APP_UNANSWERED : SM_APP_UNAVAILABLE;
}

static bool sm_reassert_whole_app_with(const SmFocusOps *ops, bool *window_gone) {
    SmAppFocus result = ops->focus_app(ops->context);
    if (result == SM_APP_WINDOW_GONE) {
        *window_gone = true;
        return false;
    }
    if (result == SM_APP_UNANSWERED) {
        return false;
    }
    return true;
}

static bool sm_reassert_step(const SmFocusOps *ops, bool *retried_single, bool *window_gone) {
    if (!*retried_single) {
        *retried_single = true;
        SmSingleWindowFocus single = ops->focus_single(ops->context);
        if (single == SM_SINGLE_FOCUSED) {
            return true;
        }
        if (single == SM_SINGLE_UNAVAILABLE) {
            return sm_reassert_whole_app_with(ops, window_gone);
        }
        if (single == SM_SINGLE_UNANSWERED) {
            return false;
        }
        *window_gone = true;
        return false;
    }
    return sm_reassert_whole_app_with(ops, window_gone);
}

static uint32_t sm_confirm_frontmost_with(
    const SmFocusOps *ops,
    bool retried_single,
    bool *window_gone
) {
    if (ops->is_frontmost(ops->context)) {
        return 0u;
    }
    uint32_t reasserts = 0u;
    uint32_t total_polls = SM_FRONTMOST_REASSERT_EVERY * (SM_FRONTMOST_REASSERTS + 1u);
    for (uint32_t poll = 1u; poll <= total_polls; poll++) {
        ops->sleep_ms(ops->context, SM_FRONTMOST_POLL_MS);
        if (ops->is_frontmost(ops->context)) {
            break;
        }
        if ((poll % SM_FRONTMOST_REASSERT_EVERY) == 0u && reasserts < SM_FRONTMOST_REASSERTS) {
            reasserts++;
            if (!sm_reassert_step(ops, &retried_single, window_gone)) {
                break;
            }
        }
    }
    return reasserts;
}

static bool sm_focus_window_with(const SmFocusOps *ops, uint32_t *out_reasserts) {
    if (out_reasserts != NULL) {
        *out_reasserts = 0u;
    }
    SmSingleWindowFocus single = ops->focus_single(ops->context);
    bool retried_single = false;
    if (single == SM_SINGLE_UNAVAILABLE) {
        if (ops->focus_app(ops->context) != SM_APP_FOCUSED) {
            return false;
        }
        retried_single = true;
    } else if (single != SM_SINGLE_FOCUSED) {
        return false;
    }
    bool window_gone = false;
    uint32_t count = sm_confirm_frontmost_with(ops, retried_single, &window_gone);
    if (out_reasserts != NULL) {
        *out_reasserts = count;
    }
    return !window_gone;
}

static bool sm_live_incarnation_matches(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    SmAppId app = { .launched_at = id->launched_at, .pid = id->pid, .reserved = 0 };
    return sm_app_incarnation_matches(app);
}

static void sm_live_evict_stale_app(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    SmAppId app = { .launched_at = id->launched_at, .pid = id->pid, .reserved = 0 };
    sm_managed_evict_app(app);
}

static int32_t sm_live_prepare_window(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    bool unanswered = false;
    bool lookup_unanswered = false;
    int32_t status = sm_with_managed_window_attempt(
        *id, sm_prepare_single_attempt, &unanswered, &lookup_unanswered);
    return sm_status_to_attempt(status, unanswered || lookup_unanswered);
}

static bool sm_live_activate_single(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    return sm_activate_single_window(id->pid, id->window_id);
}

static int32_t sm_live_raise_fronted(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    bool unanswered = false;
    bool lookup_unanswered = false;
    int32_t status = sm_with_managed_window_attempt(
        *id, sm_raise_fronted_attempt, &unanswered, &lookup_unanswered);
    return sm_status_to_attempt(status, unanswered || lookup_unanswered);
}

static int32_t sm_live_raise_with_focus(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    bool unanswered = false;
    int32_t status = sm_raise_window_with_focus(*id, true, &unanswered);
    return sm_status_to_attempt(status, unanswered);
}

static AXError sm_live_bring_frontmost(void *raw, bool *out_unanswered) {
    *out_unanswered = false;
    const SmWindowId *id = (const SmWindowId *)raw;
    AXUIElementRef app_el = sm_ax_create_app(id->pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    if (app_el == NULL) {
        return kAXErrorFailure;
    }
    uint64_t started = spaceman_mac_now_ns();
    AXError err = AXUIElementSetAttributeValue(app_el, CFSTR("AXFrontmost"), kCFBooleanTrue);
    *out_unanswered = sm_unanswered(err, started);
    CFRelease(app_el);
    return err;
}

static bool sm_live_activate_app(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    SmAppId app = { .launched_at = id->launched_at, .pid = id->pid, .reserved = 0 };
    NSRunningApplication *running = sm_running_app_for_id(app);
    if (running == nil) {
        return false;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [running activateWithOptions:NSApplicationActivateIgnoringOtherApps] != NO;
#pragma clang diagnostic pop
}

static SmSingleWindowFocus sm_live_focus_single(void *raw) {
    @autoreleasepool {
        SmFocusOps ops;
        memset(&ops, 0, sizeof(ops));
        ops.incarnation_matches = sm_live_incarnation_matches;
        ops.evict_stale_app = sm_live_evict_stale_app;
        ops.prepare_window = sm_live_prepare_window;
        ops.activate_single = sm_live_activate_single;
        ops.raise_fronted = sm_live_raise_fronted;
        ops.context = raw;
        return sm_single_window_sequence_with(&ops);
    }
}

static SmAppFocus sm_live_focus_app(void *raw) {
    @autoreleasepool {
        SmFocusOps ops;
        memset(&ops, 0, sizeof(ops));
        ops.raise_with_focus = sm_live_raise_with_focus;
        ops.bring_frontmost = sm_live_bring_frontmost;
        ops.activate_app = sm_live_activate_app;
        ops.context = raw;
        return sm_focus_sequence_with(&ops);
    }
}

static bool sm_live_is_frontmost(void *raw) {
    const SmWindowId *id = (const SmWindowId *)raw;
    SmAppId front = { 0, 0, 0 };
    if (spaceman_mac_frontmost_app(&front) != SM_OK || front.pid != id->pid) {
        return false;
    }
    return sm_same_launch(front.launched_at, id->launched_at)
        || sm_app_incarnation_matches(
            (SmAppId){ .launched_at = id->launched_at, .pid = id->pid, .reserved = 0 });
}

static void sm_live_sleep_ms(void *raw, uint64_t ms) {
    (void)raw;
    spaceman_mac_sleep_ms(ms);
}

uint8_t spaceman_mac_raise_window(const SmWindowId *window) {
    if (window == NULL) {
        return 0u;
    }
    @autoreleasepool {
        bool ok = sm_raise_window_with_focus(*window, false, NULL) == SM_OK;
        /* Notify even on failure: a partial raise can still change z-order. */
        sm_focus_border_note_window_raised(window->window_id);
        return ok ? 1u : 0u;
    }
}

uint8_t spaceman_mac_focus_window(const SmWindowId *window) {
    if (window == NULL) {
        return 0u;
    }
    SmWindowId id = *window;
    SmFocusOps ops;
    memset(&ops, 0, sizeof(ops));
    ops.focus_single = sm_live_focus_single;
    ops.focus_app = sm_live_focus_app;
    ops.is_frontmost = sm_live_is_frontmost;
    ops.sleep_ms = sm_live_sleep_ms;
    ops.context = &id;
    bool ok = sm_focus_window_with(&ops, NULL);
    /* Notify even on failure: a partial raise or activation can still change z-order. */
    sm_focus_border_note_window_raised(id.window_id);
    return ok ? 1u : 0u;
}

/* ------------------------------------------------------------------------- */
/* Finder desktop focus handoff (`apply/desktop.rs`, #1098)                  */
/* ------------------------------------------------------------------------- */

/* Minimum width and height (points) for a Finder-owned layer-0 WindowServer
 * entry to count as a real window on another Space. Idle Finder registers
 * small/strip layer-0 surfaces (e.g. 64x64 and menu-bar-height strips) even
 * with zero open windows; on the active Space `AXWindows` already catches
 * Finder windows of any size. */
#define SM_FINDER_MIN_WINDOW_EXTENT 100.0

static NSRunningApplication *sm_running_finder(void) {
    return [NSRunningApplication
        runningApplicationsWithBundleIdentifier:@"com.apple.finder"].firstObject;
}

/* Finder lists its desktop as an `AXScrollArea`, not always with the
 * `AXDesktop` subrole. An entry whose role is unreadable may be a window. */
static bool sm_is_finder_desktop_entry(CFStringRef role, CFStringRef subrole) {
    if (role != NULL
        && CFStringCompare(role, CFSTR("AXScrollArea"), 0) == kCFCompareEqualTo) {
        return true;
    }
    return sm_ax_is_desktop_role(role, subrole);
}

/* Whether a `CGWindowListCopyWindowInfo` dictionary (never reading
 * `kCGWindowName`) represents a Finder-owned window that should block desktop
 * activation. Fails closed on Finder-owned entries with missing or malformed
 * layer or bounds, and treats missing alpha as 1.0 via `sm_ws_alpha`. */
static bool sm_finder_window_blocks_desktop(CFDictionaryRef entry, int32_t finder_pid) {
    if (entry == NULL || finder_pid <= 0) {
        return false;
    }
    int64_t owner_pid = 0;
    if (!sm_dict_i64(entry, kCGWindowOwnerPID, &owner_pid)
        || owner_pid != (int64_t)finder_pid) {
        return false;
    }
    int64_t layer = 0;
    if (!sm_dict_i64(entry, kCGWindowLayer, &layer)) {
        return true;
    }
    if (layer != SM_LAYER_NORMAL) {
        return false;
    }
    double alpha = sm_ws_alpha(entry);
    if (!isfinite(alpha) || alpha < 0.0) {
        return true;
    }
    if (alpha == 0.0) {
        return false;
    }
    const void *bounds_raw = CFDictionaryGetValue(entry, kCGWindowBounds);
    if (bounds_raw == NULL || CFGetTypeID((CFTypeRef)bounds_raw) != CFDictionaryGetTypeID()) {
        return true;
    }
    CGRect rect = CGRectZero;
    if (!CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)bounds_raw, &rect)) {
        return true;
    }
    if (!isfinite(rect.origin.x) || !isfinite(rect.origin.y)
        || !isfinite(rect.size.width) || !isfinite(rect.size.height)
        || rect.size.width < 0.0 || rect.size.height < 0.0) {
        return true;
    }
    return rect.size.width >= SM_FINDER_MIN_WINDOW_EXTENT
        && rect.size.height >= SM_FINDER_MIN_WINDOW_EXTENT;
}

/* Returns true (fail closed) when `list` is NULL or contains any blocking
 * Finder-owned window across any Space (onscreen or offscreen). */
static bool sm_finder_cg_list_has_blocking_window(CFArrayRef list, int32_t finder_pid) {
    if (list == NULL) {
        return true;
    }
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        if (sm_finder_window_blocks_desktop((CFDictionaryRef)raw, finder_pid)) {
            return true;
        }
    }
    return false;
}

/* Whether Finder answers `AXWindows` and every entry is its desktop. An empty
 * `AXWindows` array with `kAXErrorSuccess` counts as desktop-only; any failure
 * or unexpected element fails closed. */
static bool sm_finder_lists_only_desktop(AXUIElementRef finder_el) {
    if (finder_el == NULL) {
        return false;
    }
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(finder_el, CFSTR("AXWindows"), &err);
    if (err != kAXErrorSuccess || raw == NULL || CFGetTypeID(raw) != CFArrayGetTypeID()) {
        if (raw != NULL) {
            CFRelease(raw);
        }
        return false;
    }
    CFArrayRef windows = (CFArrayRef)raw;
    CFIndex count = CFArrayGetCount(windows);
    bool only_desktop = true;
    for (CFIndex i = 0; i < count; i++) {
        const void *item = CFArrayGetValueAtIndex(windows, i);
        if (item == NULL || CFGetTypeID((CFTypeRef)item) != AXUIElementGetTypeID()) {
            only_desktop = false;
            break;
        }
        AXUIElementRef entry = (AXUIElementRef)item;
        sm_ax_set_timeout(entry, SM_AX_TIMEOUT_DEFAULT_SEC);
        AXError role_err = kAXErrorSuccess;
        CFTypeRef role_raw = sm_ax_copy_attr(entry, CFSTR("AXRole"), &role_err);
        AXError sub_err = kAXErrorSuccess;
        CFTypeRef sub_raw = sm_ax_copy_attr(entry, CFSTR("AXSubrole"), &sub_err);
        CFStringRef role = (role_err == kAXErrorSuccess
            && role_raw != NULL
            && CFGetTypeID(role_raw) == CFStringGetTypeID())
            ? (CFStringRef)role_raw
            : NULL;
        CFStringRef subrole = (sub_err == kAXErrorSuccess
            && sub_raw != NULL
            && CFGetTypeID(sub_raw) == CFStringGetTypeID())
            ? (CFStringRef)sub_raw
            : NULL;
        bool is_desktop = sm_is_finder_desktop_entry(role, subrole);
        if (role_raw != NULL) {
            CFRelease(role_raw);
        }
        if (sub_raw != NULL) {
            CFRelease(sub_raw);
        }
        if (!is_desktop) {
            only_desktop = false;
            break;
        }
    }
    CFRelease(windows);
    return only_desktop;
}

typedef struct SmDesktopFocusOps {
    bool (*finder_ready)(void *context, int32_t *out_pid);
    bool (*ax_lists_only_desktop)(void *context);
    bool (*cg_has_no_blocking_window)(void *context, int32_t finder_pid);
    bool (*focused_window)(void *context, SmWindowId *out_window);
    bool (*finder_still_ready)(void *context);
    bool (*set_frontmost)(void *context);
    bool (*activate_app)(void *context);
    void *context;
} SmDesktopFocusOps;

static bool sm_focus_desktop_with(
    const SmWindowId *holder,
    int32_t own_pid,
    const SmDesktopFocusOps *ops
) {
    if (holder == NULL || ops == NULL
        || holder->pid <= 0 || holder->window_id == 0u
        || (own_pid > 0 && holder->pid == own_pid)) {
        return false;
    }
    int32_t finder_pid = 0;
    if (!ops->finder_ready(ops->context, &finder_pid)
        || finder_pid <= 0
        || finder_pid == holder->pid
        || (own_pid > 0 && finder_pid == own_pid)) {
        return false;
    }
    if (!ops->ax_lists_only_desktop(ops->context)) {
        return false;
    }
    if (!ops->cg_has_no_blocking_window(ops->context, finder_pid)) {
        return false;
    }
    SmWindowId current = { 0, 0, 0 };
    if (!ops->focused_window(ops->context, &current) || !sm_win_id_equal(current, *holder)) {
        return false;
    }
    if (!ops->finder_still_ready(ops->context)) {
        return false;
    }
    /* Both ways, as for a window: macOS 14+ honors `AXFrontmost`, and AppKit
     * activation with empty options avoids raising or reopening windows. */
    bool frontmost = ops->set_frontmost(ops->context);
    bool activated = ops->activate_app(ops->context);
    return frontmost || activated;
}

typedef struct SmLiveDesktopContext {
    __unsafe_unretained NSRunningApplication *finder;
    AXUIElementRef app_el;
    int32_t pid;
} SmLiveDesktopContext;

static bool sm_live_desktop_finder_ready(void *raw, int32_t *out_pid) {
    SmLiveDesktopContext *state = (SmLiveDesktopContext *)raw;
    NSRunningApplication *finder = state->finder;
    if (finder == nil || finder.hidden || finder.terminated) {
        return false;
    }
    int32_t pid = (int32_t)finder.processIdentifier;
    if (pid <= 0 || sm_is_own_pid(pid)) {
        return false;
    }
    state->pid = pid;
    *out_pid = pid;
    return true;
}

static bool sm_live_desktop_ax_only(void *raw) {
    SmLiveDesktopContext *state = (SmLiveDesktopContext *)raw;
    if (state->app_el == NULL) {
        state->app_el = sm_ax_create_app(state->pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    }
    return sm_finder_lists_only_desktop(state->app_el);
}

static bool sm_live_desktop_cg_clear(void *raw, int32_t finder_pid) {
    (void)raw;
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    bool blocked = sm_finder_cg_list_has_blocking_window(list, finder_pid);
    if (list != NULL) {
        CFRelease(list);
    }
    return !blocked;
}

static bool sm_live_desktop_focused_window(void *raw, SmWindowId *out_window) {
    (void)raw;
    return spaceman_mac_focused_window(out_window) == SM_OK;
}

static bool sm_live_desktop_finder_still_ready(void *raw) {
    SmLiveDesktopContext *state = (SmLiveDesktopContext *)raw;
    NSRunningApplication *finder = state->finder;
    return finder != nil && !finder.hidden && !finder.terminated;
}

static bool sm_live_desktop_set_frontmost(void *raw) {
    SmLiveDesktopContext *state = (SmLiveDesktopContext *)raw;
    if (state->app_el == NULL) {
        return false;
    }
    return AXUIElementSetAttributeValue(state->app_el, CFSTR("AXFrontmost"), kCFBooleanTrue)
        == kAXErrorSuccess;
}

static bool sm_live_desktop_activate_app(void *raw) {
    SmLiveDesktopContext *state = (SmLiveDesktopContext *)raw;
    if (state->finder == nil) {
        return false;
    }
    return [state->finder activateWithOptions:(NSApplicationActivationOptions)0] != NO;
}

int32_t spaceman_mac_desktop_app(SmAppId *out_app) {
    if (out_app == NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSRunningApplication *finder = sm_running_finder();
        if (finder == nil || finder.terminated) {
            return SM_ERR_NOT_FOUND;
        }
        int32_t pid = (int32_t)finder.processIdentifier;
        if (pid <= 0 || sm_is_own_pid(pid)) {
            return SM_ERR_NOT_FOUND;
        }
        out_app->launched_at = sm_launch_time_for_app(finder, pid);
        out_app->pid = pid;
        out_app->reserved = 0;
        return SM_OK;
    }
}

uint8_t spaceman_mac_focus_desktop(const SmWindowId *holder) {
    if (holder == NULL || holder->pid <= 0 || holder->window_id == 0u
        || sm_is_own_pid(holder->pid)) {
        return 0u;
    }
    @autoreleasepool {
        __attribute__((objc_precise_lifetime)) NSRunningApplication *finder = sm_running_finder();
        SmLiveDesktopContext state = {
            .finder = finder,
            .app_el = NULL,
            .pid = 0,
        };
        SmDesktopFocusOps ops = {
            .finder_ready = sm_live_desktop_finder_ready,
            .ax_lists_only_desktop = sm_live_desktop_ax_only,
            .cg_has_no_blocking_window = sm_live_desktop_cg_clear,
            .focused_window = sm_live_desktop_focused_window,
            .finder_still_ready = sm_live_desktop_finder_still_ready,
            .set_frontmost = sm_live_desktop_set_frontmost,
            .activate_app = sm_live_desktop_activate_app,
            .context = &state,
        };
        bool ok = sm_focus_desktop_with(holder, (int32_t)getpid(), &ops);
        if (state.app_el != NULL) {
            CFRelease(state.app_el);
        }
        return ok ? 1u : 0u;
    }
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hooks (`focus.m`)                                        */
/* ------------------------------------------------------------------------- */

typedef struct SmMockPostState {
    uint32_t fail_edge;
    uint32_t count;
    uint32_t edges[2];
} SmMockPostState;

static int32_t sm_mock_post_record(SmKeyWindowRecord *record, void *raw) {
    SmMockPostState *state = (SmMockPostState *)raw;
    uint32_t edge = 0;
    memcpy(&edge, record->bytes + 0x08, sizeof(edge));
    if (state->count < 2u) {
        state->edges[state->count] = edge;
    }
    state->count++;
    return (state->fail_edge != 0u && edge == state->fail_edge) ? 1 : 0;
}

static uint32_t sm_pack_mock_edges(const SmMockPostState *state) {
    return (state->count & 0xffu)
        | ((state->edges[0] & 0xffu) << 8)
        | ((state->edges[1] & 0xffu) << 16);
}

static uint32_t sm_test_independent_host_macos_major(void) {
    @autoreleasepool {
        NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
        return (os.majorVersion > 0 && os.majorVersion <= 1000) ? (uint32_t)os.majorVersion : 0u;
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_key_window_record(
    uint32_t window_id,
    uint32_t event_type,
    uint8_t *out_record,
    uint64_t out_record_cap,
    uint32_t *out_info,
    uint64_t out_info_cap
) {
    if (out_record == NULL || out_info == NULL) {
        return SM_ERR_INVALID;
    }
    if (out_record_cap < sizeof(SmKeyWindowRecord) || out_info_cap < 9u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    SmKeyWindowRecord record;
    sm_build_key_window_record(&record, (CGWindowID)window_id, event_type);
    memcpy(out_record, record.bytes, sizeof(record.bytes));

    uint32_t reject_mask = 0u;
    if (!sm_activate_single_window(-1, 1u)) {
        reject_mask |= 1u;
    }
    if (!sm_activate_single_window(0, 1u)) {
        reject_mask |= 2u;
    }
    if (!sm_activate_single_window(1, 0u)) {
        reject_mask |= 4u;
    }

    SmMockPostState run_ok = { 0u, 0u, { 0u, 0u } };
    SmMockPostState run_fail_down = { SM_KEY_WINDOW_EVENT_DOWN, 0u, { 0u, 0u } };
    SmMockPostState run_fail_up = { SM_KEY_WINDOW_EVENT_UP, 0u, { 0u, 0u } };
    bool ok0 = sm_post_key_window_pair(42u, sm_mock_post_record, &run_ok);
    bool ok1 = sm_post_key_window_pair(42u, sm_mock_post_record, &run_fail_down);
    bool ok2 = sm_post_key_window_pair(42u, sm_mock_post_record, &run_fail_up);
    uint32_t pair_mask = (ok0 ? 1u : 0u) | (!ok1 ? 2u : 0u) | (!ok2 ? 4u : 0u);

    out_info[0] = (uint32_t)sizeof(SmKeyWindowRecord);
    out_info[1] = (uint32_t)_Alignof(SmKeyWindowRecord);
    out_info[2] = sm_skylight_functions() != NULL ? 1u : 0u;
    out_info[3] = reject_mask;
    out_info[4] = pair_mask;
    out_info[5] = sm_pack_mock_edges(&run_ok);
    out_info[6] = sm_pack_mock_edges(&run_fail_down);
    out_info[7] = sm_pack_mock_edges(&run_fail_up);
    out_info[8] = sm_test_independent_host_macos_major();
    return SM_OK;
}

SM_TEST_HOOK uint8_t spaceman_mac_test_macos_major(
    const uint8_t *version,
    uint64_t version_len,
    uint32_t *out_major
) {
    if (out_major == NULL) {
        return 0u;
    }
    *out_major = 0u;
    char buf[128];
    if (version_len >= sizeof(buf) || (version_len > 0 && version == NULL)) {
        return 0u;
    }
    if (version_len > 0) {
        if (memchr(version, 0, (size_t)version_len) != NULL) {
            return 0u;
        }
        memcpy(buf, version, (size_t)version_len);
    }
    buf[version_len] = '\0';
    uint32_t major = 0u;
    if (!sm_parse_macos_major(buf, &major)) {
        return 0u;
    }
    *out_major = major;
    return sm_is_tested_macos_major(major) ? 2u : 1u;
}

typedef struct SmMockFocusState {
    bool incarnation;
    int32_t prepare_attempt;
    bool skylight_ok;
    int32_t raise_attempt;
    bool frontmost_ok;
    bool frontmost_unanswered;
    bool activate_ok;
    bool has_frame;
    bool frame_unanswered;
    uint8_t frontmost_rule;
    uint32_t frontmost_param;
    uint8_t single_results[8];
    uint8_t single_count;
    uint8_t app_results[8];
    uint8_t app_count;
    uint32_t single_calls;
    uint32_t app_calls;
    uint32_t polls;
    uint32_t sleeps;
    uint32_t total_slept_ms;
    bool all_sleeps_equal_poll;
    uint8_t calls[32];
    size_t call_count;
} SmMockFocusState;

static void sm_mock_focus_push(SmMockFocusState *state, uint8_t tag) {
    if (state->call_count < sizeof(state->calls)) {
        state->calls[state->call_count] = tag;
    }
    state->call_count++;
}

static bool sm_mock_incarnation(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'I');
    return state->incarnation;
}

static void sm_mock_evict(void *raw) {
    sm_mock_focus_push((SmMockFocusState *)raw, (uint8_t)'E');
}

static int32_t sm_mock_prepare(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'P');
    return state->prepare_attempt;
}

static bool sm_mock_activate_single(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'K');
    return state->skylight_ok;
}

static int32_t sm_mock_raise(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'R');
    return state->raise_attempt;
}

static AXError sm_mock_bring_frontmost(void *raw, bool *out_unanswered) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'F');
    *out_unanswered = state->frontmost_unanswered;
    return state->frontmost_ok ? kAXErrorSuccess : kAXErrorCannotComplete;
}

static bool sm_mock_activate_app(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'A');
    return state->activate_ok;
}

static bool sm_mock_has_frame(void *raw, bool *out_unanswered) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'G');
    *out_unanswered = state->frame_unanswered;
    return state->has_frame;
}

static SmSingleWindowFocus sm_mock_focus_single(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'S');
    uint32_t idx = state->single_calls < state->single_count
        ? state->single_calls
        : (uint32_t)(state->single_count - 1u);
    state->single_calls++;
    return (SmSingleWindowFocus)state->single_results[idx];
}

static SmAppFocus sm_mock_focus_app(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    sm_mock_focus_push(state, (uint8_t)'A');
    uint32_t idx = state->app_calls < state->app_count
        ? state->app_calls
        : (uint32_t)(state->app_count - 1u);
    state->app_calls++;
    return (SmAppFocus)state->app_results[idx];
}

static bool sm_mock_is_frontmost(void *raw) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    state->polls++;
    switch (state->frontmost_rule) {
        case 0u: return false;
        case 1u: return true;
        case 2u: return state->polls >= state->frontmost_param;
        case 3u: return state->single_calls >= state->frontmost_param;
        case 4u: return state->app_calls >= state->frontmost_param;
        default: return false;
    }
}

static void sm_mock_sleep_ms(void *raw, uint64_t ms) {
    SmMockFocusState *state = (SmMockFocusState *)raw;
    state->sleeps++;
    if (ms != SM_FRONTMOST_POLL_MS) {
        state->all_sleeps_equal_poll = false;
    }
    uint64_t next = (uint64_t)state->total_slept_ms + ms;
    state->total_slept_ms = next > (uint64_t)UINT32_MAX ? UINT32_MAX : (uint32_t)next;
}

typedef struct SmMockRaiseState {
    SmMockFocusState *trace;
    AXError main_err;
    bool main_unanswered;
    AXError focused_err;
    bool focused_unanswered;
    AXError raise_err;
    bool raise_unanswered;
} SmMockRaiseState;

static AXError sm_mock_set_main(void *raw, bool *out_unanswered) {
    SmMockRaiseState *state = (SmMockRaiseState *)raw;
    sm_mock_focus_push(state->trace, (uint8_t)'M');
    *out_unanswered = state->main_unanswered;
    return state->main_err;
}

static AXError sm_mock_set_focused(void *raw, bool *out_unanswered) {
    SmMockRaiseState *state = (SmMockRaiseState *)raw;
    sm_mock_focus_push(state->trace, (uint8_t)'F');
    *out_unanswered = state->focused_unanswered;
    return state->focused_err;
}

static AXError sm_mock_perform_raise(void *raw, bool *out_unanswered) {
    SmMockRaiseState *state = (SmMockRaiseState *)raw;
    sm_mock_focus_push(state->trace, (uint8_t)'R');
    *out_unanswered = state->raise_unanswered;
    return state->raise_err;
}

SM_TEST_HOOK int32_t spaceman_mac_test_focus_sequence(
    const uint8_t *payload,
    uint64_t payload_len,
    uint8_t *out_calls,
    uint64_t out_calls_cap,
    uint32_t *out_info,
    uint64_t out_info_cap
) {
    if (out_info == NULL || (payload_len > 0u && payload == NULL) || payload_len == 0u) {
        return SM_ERR_INVALID;
    }
    if (out_info_cap < 6u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);
    bool ok = true;
    uint8_t mode = sm_read_u8_ok(&r, &ok);

    SmMockFocusState state;
    memset(&state, 0, sizeof(state));
    state.all_sleeps_equal_poll = true;

    SmFocusOps ops;
    memset(&ops, 0, sizeof(ops));
    ops.incarnation_matches = sm_mock_incarnation;
    ops.evict_stale_app = sm_mock_evict;
    ops.prepare_window = sm_mock_prepare;
    ops.activate_single = sm_mock_activate_single;
    ops.raise_fronted = sm_mock_raise;
    ops.raise_with_focus = sm_mock_raise;
    ops.bring_frontmost = sm_mock_bring_frontmost;
    ops.activate_app = sm_mock_activate_app;
    ops.focus_single = sm_mock_focus_single;
    ops.focus_app = sm_mock_focus_app;
    ops.is_frontmost = sm_mock_is_frontmost;
    ops.sleep_ms = sm_mock_sleep_ms;
    ops.context = &state;

    uint32_t result = 0u;
    uint32_t reasserts = 0u;
    if (mode == 0u) {
        uint8_t raise_a = sm_read_u8_ok(&r, &ok);
        uint8_t front_state = sm_read_u8_ok(&r, &ok);
        uint8_t act_ok = sm_read_u8_ok(&r, &ok);
        if (!ok || sm_reader_remaining(&r) != 0u
            || raise_a > 3u || front_state > 2u || act_ok > 1u) {
            return SM_ERR_INVALID;
        }
        state.raise_attempt = (int32_t)raise_a;
        state.frontmost_ok = (front_state == 1u);
        state.frontmost_unanswered = (front_state == 2u);
        state.activate_ok = (act_ok != 0u);
        result = (uint32_t)sm_focus_sequence_with(&ops);
    } else if (mode == 1u) {
        uint8_t inc = sm_read_u8_ok(&r, &ok);
        uint8_t prep_a = sm_read_u8_ok(&r, &ok);
        uint8_t sky = sm_read_u8_ok(&r, &ok);
        uint8_t raise_a = sm_read_u8_ok(&r, &ok);
        if (!ok || sm_reader_remaining(&r) != 0u
            || inc > 1u || prep_a > 3u || sky > 1u || raise_a > 3u) {
            return SM_ERR_INVALID;
        }
        state.incarnation = (inc != 0u);
        state.prepare_attempt = (int32_t)prep_a;
        state.skylight_ok = (sky != 0u);
        state.raise_attempt = (int32_t)raise_a;
        result = (uint32_t)sm_single_window_sequence_with(&ops);
    } else if (mode == 2u) {
        uint8_t err_code = sm_read_u8_ok(&r, &ok);
        uint8_t unans = sm_read_u8_ok(&r, &ok);
        uint8_t frame_state = sm_read_u8_ok(&r, &ok);
        if (!ok || sm_reader_remaining(&r) != 0u || err_code > 3u || unans > 1u || frame_state > 2u) {
            return SM_ERR_INVALID;
        }
        static const AXError kErrors[4] = {
            kAXErrorSuccess,
            kAXErrorInvalidUIElement,
            kAXErrorAttributeUnsupported,
            kAXErrorCannotComplete,
        };
        state.has_frame = (frame_state == 1u);
        state.frame_unanswered = (frame_state == 2u);
        result = (uint32_t)sm_interpret_main_preflight(
            kErrors[err_code], unans != 0u, sm_mock_has_frame, &state);
    } else if (mode == 3u) {
        uint8_t rule = sm_read_u8_ok(&r, &ok);
        uint32_t param = sm_read_u32_ok(&r, &ok);
        uint8_t sc = sm_read_u8_ok(&r, &ok);
        if (!ok || rule > 4u || sc == 0u || sc > 8u) {
            return SM_ERR_INVALID;
        }
        for (uint8_t i = 0u; i < sc; i++) {
            uint8_t v = sm_read_u8_ok(&r, &ok);
            if (!ok || v > 3u) {
                return SM_ERR_INVALID;
            }
            state.single_results[i] = v;
        }
        uint8_t ac = sm_read_u8_ok(&r, &ok);
        if (!ok || ac == 0u || ac > 8u) {
            return SM_ERR_INVALID;
        }
        for (uint8_t i = 0u; i < ac; i++) {
            uint8_t v = sm_read_u8_ok(&r, &ok);
            if (!ok || v > 3u) {
                return SM_ERR_INVALID;
            }
            state.app_results[i] = v;
        }
        if (sm_reader_remaining(&r) != 0u) {
            return SM_ERR_INVALID;
        }
        state.frontmost_rule = rule;
        state.frontmost_param = param;
        state.single_count = sc;
        state.app_count = ac;
        result = sm_focus_window_with(&ops, &reasserts) ? 1u : 0u;
    } else if (mode == 4u) {
        uint8_t set_focus = sm_read_u8_ok(&r, &ok);
        uint8_t main_code = sm_read_u8_ok(&r, &ok);
        uint8_t main_unans = sm_read_u8_ok(&r, &ok);
        uint8_t focused_code = sm_read_u8_ok(&r, &ok);
        uint8_t focused_unans = sm_read_u8_ok(&r, &ok);
        uint8_t raise_code = sm_read_u8_ok(&r, &ok);
        uint8_t raise_unans = sm_read_u8_ok(&r, &ok);
        if (!ok || sm_reader_remaining(&r) != 0u
            || set_focus > 1u
            || main_code > 3u || main_unans > 1u
            || focused_code > 3u || focused_unans > 1u
            || raise_code > 3u || raise_unans > 1u) {
            return SM_ERR_INVALID;
        }
        static const AXError kErrors[4] = {
            kAXErrorSuccess,
            kAXErrorInvalidUIElement,
            kAXErrorAttributeUnsupported,
            kAXErrorCannotComplete,
        };
        SmMockRaiseState raise_state = {
            .trace = &state,
            .main_err = kErrors[main_code],
            .main_unanswered = (main_unans != 0u),
            .focused_err = kErrors[focused_code],
            .focused_unanswered = (focused_unans != 0u),
            .raise_err = kErrors[raise_code],
            .raise_unanswered = (raise_unans != 0u),
        };
        SmRaiseOps raise_ops = {
            .set_main = sm_mock_set_main,
            .set_focused = sm_mock_set_focused,
            .perform_raise = sm_mock_perform_raise,
            .context = &raise_state,
        };
        bool unanswered = false;
        int32_t attempt = sm_raise_with_focus_with(&raise_ops, set_focus != 0u, &unanswered);
        if ((attempt == SM_ATTEMPT_UNANSWERED) != unanswered) {
            return SM_ERR_FAILED;
        }
        result = (uint32_t)attempt;
    } else {
        return SM_ERR_INVALID;
    }

    if (state.call_count > sizeof(state.calls) || (uint64_t)state.call_count > out_calls_cap) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (state.call_count > 0u) {
        if (out_calls == NULL) {
            return SM_ERR_INVALID;
        }
        memcpy(out_calls, state.calls, state.call_count);
    }
    out_info[0] = result;
    out_info[1] = state.polls;
    out_info[2] = state.sleeps;
    out_info[3] = state.total_slept_ms;
    out_info[4] = state.all_sleeps_equal_poll ? 1u : 0u;
    out_info[5] = reasserts;
    return (int32_t)state.call_count;
}

typedef struct SmMockDesktopState {
    bool finder_present;
    bool finder_hidden;
    bool finder_terminated;
    int32_t finder_pid;
    bool ax_only_desktop;
    bool cg_clear;
    bool has_focused;
    SmWindowId focused;
    bool finder_still_ready;
    bool frontmost_ok;
    bool activate_ok;
    uint32_t frontmost_calls;
    uint32_t activate_calls;
    uint32_t ax_calls;
    uint32_t cg_calls;
} SmMockDesktopState;

static bool sm_mock_desktop_finder_ready(void *raw, int32_t *out_pid) {
    SmMockDesktopState *s = (SmMockDesktopState *)raw;
    if (!s->finder_present || s->finder_hidden || s->finder_terminated) {
        return false;
    }
    *out_pid = s->finder_pid;
    return true;
}

static bool sm_mock_desktop_ax_only(void *raw) {
    SmMockDesktopState *s = (SmMockDesktopState *)raw;
    s->ax_calls++;
    return s->ax_only_desktop;
}

static bool sm_mock_desktop_cg_clear(void *raw, int32_t finder_pid) {
    SmMockDesktopState *s = (SmMockDesktopState *)raw;
    (void)finder_pid;
    s->cg_calls++;
    return s->cg_clear;
}

static bool sm_mock_desktop_focused(void *raw, SmWindowId *out_window) {
    SmMockDesktopState *s = (SmMockDesktopState *)raw;
    if (!s->has_focused) {
        return false;
    }
    *out_window = s->focused;
    return true;
}

static bool sm_mock_desktop_still_ready(void *raw) {
    SmMockDesktopState *s = (SmMockDesktopState *)raw;
    return s->finder_still_ready;
}

static bool sm_mock_desktop_set_frontmost(void *raw) {
    SmMockDesktopState *s = (SmMockDesktopState *)raw;
    s->frontmost_calls++;
    return s->frontmost_ok;
}

static bool sm_mock_desktop_activate(void *raw) {
    SmMockDesktopState *s = (SmMockDesktopState *)raw;
    s->activate_calls++;
    return s->activate_ok;
}

static SmMockDesktopState sm_mock_desktop_default(SmWindowId holder) {
    SmMockDesktopState s;
    memset(&s, 0, sizeof(s));
    s.finder_present = true;
    s.finder_pid = 500;
    s.ax_only_desktop = true;
    s.cg_clear = true;
    s.has_focused = true;
    s.focused = holder;
    s.finder_still_ready = true;
    s.frontmost_ok = true;
    s.activate_ok = true;
    return s;
}

static NSDictionary *sm_mock_cg_window(
    int32_t pid,
    int64_t layer,
    double alpha,
    double width,
    double height,
    NSNumber *onscreen
) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[(id)kCGWindowOwnerPID] = @(pid);
    d[(id)kCGWindowLayer] = @(layer);
    d[(id)kCGWindowAlpha] = @(alpha);
    d[(id)kCGWindowBounds] = @{
        @"X": @(0.0),
        @"Y": @(0.0),
        @"Width": @(width),
        @"Height": @(height),
    };
    if (onscreen != nil) {
        d[(id)kCGWindowIsOnscreen] = onscreen;
    }
    return d;
}

SM_TEST_HOOK int32_t spaceman_mac_test_focus_desktop(void) {
    @autoreleasepool {
        /* 1..7: sm_is_finder_desktop_entry */
        if (!sm_is_finder_desktop_entry(CFSTR("AXScrollArea"), CFSTR("AXDesktop"))) return 1;
        if (!sm_is_finder_desktop_entry(CFSTR("AXScrollArea"), NULL)) return 2;
        if (!sm_is_finder_desktop_entry(CFSTR("AXDesktop"), NULL)) return 3;
        if (sm_is_finder_desktop_entry(CFSTR("AXWindow"), CFSTR("AXStandardWindow"))) return 4;
        if (sm_is_finder_desktop_entry(NULL, NULL)) return 5;
        if (!sm_is_finder_desktop_entry(CFSTR("AXWindow"), CFSTR("AXDesktop"))) return 6;
        if (sm_is_finder_desktop_entry(CFSTR("AXWindow"), NULL)) return 7;

        /* 10..28, 51..57: sm_finder_window_blocks_desktop & CG list helper */
        const int32_t fpid = 500;
        NSDictionary *on_real = sm_mock_cg_window(fpid, 0, 1.0, 800.0, 600.0, @YES);
        NSDictionary *off_real = sm_mock_cg_window(fpid, 0, 1.0, 100.0, 100.0, nil);
        NSDictionary *off_false = sm_mock_cg_window(fpid, 0, 0.5, 400.0, 300.0, @NO);
        NSDictionary *other_layer = sm_mock_cg_window(fpid, 25, 1.0, 800.0, 600.0, @YES);
        NSDictionary *zero_alpha = sm_mock_cg_window(fpid, 0, 0.0, 800.0, 600.0, @YES);
        NSDictionary *tiny_square = sm_mock_cg_window(fpid, 0, 1.0, 64.0, 64.0, nil);
        NSDictionary *menubar_strip = sm_mock_cg_window(fpid, 0, 1.0, 1728.0, 33.0, nil);
        NSDictionary *narrow_strip = sm_mock_cg_window(fpid, 0, 1.0, 99.0, 600.0, @YES);
        NSDictionary *other_pid = sm_mock_cg_window(501, 0, 1.0, 800.0, 600.0, @YES);
        NSDictionary *missing_pid = @{ (id)kCGWindowLayer: @0 };
        NSDictionary *missing_layer = @{ (id)kCGWindowOwnerPID: @(fpid) };
        NSDictionary *missing_bounds = @{
            (id)kCGWindowOwnerPID: @(fpid),
            (id)kCGWindowLayer: @0,
            (id)kCGWindowAlpha: @1.0,
        };
        NSDictionary *bad_bounds = @{
            (id)kCGWindowOwnerPID: @(fpid),
            (id)kCGWindowLayer: @0,
            (id)kCGWindowBounds: @"not-a-dict",
        };
        NSDictionary *missing_alpha = @{
            (id)kCGWindowOwnerPID: @(fpid),
            (id)kCGWindowLayer: @0,
            (id)kCGWindowBounds: @{ @"X": @0, @"Y": @0, @"Width": @200, @"Height": @200 },
        };
        NSDictionary *nan_bounds = sm_mock_cg_window(fpid, 0, 1.0, NAN, 200.0, nil);

        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)on_real, fpid)) return 10;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)off_real, fpid)) return 11;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)off_false, fpid)) return 12;
        if (sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)other_layer, fpid)) return 13;
        if (sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)zero_alpha, fpid)) return 14;
        if (sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)tiny_square, fpid)) return 15;
        if (sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)menubar_strip, fpid)) return 16;
        if (sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)narrow_strip, fpid)) return 17;
        if (sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)other_pid, fpid)) return 18;
        if (sm_finder_window_blocks_desktop(NULL, fpid)) return 19;
        if (sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)missing_pid, fpid)) return 20;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)missing_layer, fpid)) return 21;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)missing_bounds, fpid)) return 22;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)bad_bounds, fpid)) return 23;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)missing_alpha, fpid)) return 24;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)nan_bounds, fpid)) return 25;

        if (!sm_finder_cg_list_has_blocking_window(NULL, fpid)) return 26;
        NSArray *idle_list = @[ tiny_square, menubar_strip, other_pid, other_layer, zero_alpha ];
        if (sm_finder_cg_list_has_blocking_window((__bridge CFArrayRef)idle_list, fpid)) return 27;
        NSArray *blocked_list = @[ tiny_square, off_real ];
        if (!sm_finder_cg_list_has_blocking_window((__bridge CFArrayRef)blocked_list, fpid)) return 28;

        NSDictionary *nan_alpha = sm_mock_cg_window(fpid, 0, NAN, 200.0, 200.0, nil);
        NSDictionary *neg_inf_alpha = sm_mock_cg_window(fpid, 0, -INFINITY, 200.0, 200.0, nil);
        NSDictionary *pos_inf_alpha = sm_mock_cg_window(fpid, 0, INFINITY, 200.0, 200.0, nil);
        NSDictionary *neg_alpha = sm_mock_cg_window(fpid, 0, -0.25, 200.0, 200.0, nil);
        NSDictionary *neg_width = sm_mock_cg_window(fpid, 0, 1.0, -200.0, 200.0, nil);
        NSDictionary *neg_height = sm_mock_cg_window(fpid, 0, 1.0, 200.0, -200.0, nil);
        NSDictionary *null_rect = @{
            (id)kCGWindowOwnerPID: @(fpid),
            (id)kCGWindowLayer: @0,
            (id)kCGWindowAlpha: @1.0,
            (id)kCGWindowBounds: @{
                @"X": @(INFINITY), @"Y": @(INFINITY), @"Width": @0, @"Height": @0,
            },
        };
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)nan_alpha, fpid)) return 51;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)neg_inf_alpha, fpid)) return 52;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)pos_inf_alpha, fpid)) return 53;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)neg_alpha, fpid)) return 54;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)neg_width, fpid)) return 55;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)neg_height, fpid)) return 56;
        if (!sm_finder_window_blocks_desktop((__bridge CFDictionaryRef)null_rect, fpid)) return 57;

        /* 30..50: sm_focus_desktop_with */
        const int32_t own_pid = 999;
        const SmWindowId holder = { .launched_at = 1234ull, .pid = 42, .window_id = 77u };
        SmMockDesktopState s = sm_mock_desktop_default(holder);
        SmDesktopFocusOps ops = {
            .finder_ready = sm_mock_desktop_finder_ready,
            .ax_lists_only_desktop = sm_mock_desktop_ax_only,
            .cg_has_no_blocking_window = sm_mock_desktop_cg_clear,
            .focused_window = sm_mock_desktop_focused,
            .finder_still_ready = sm_mock_desktop_still_ready,
            .set_frontmost = sm_mock_desktop_set_frontmost,
            .activate_app = sm_mock_desktop_activate,
            .context = &s,
        };

        /* Invalid holders */
        if (sm_focus_desktop_with(NULL, own_pid, &ops)) return 30;
        SmWindowId bad_pid = { .launched_at = 1ull, .pid = 0, .window_id = 77u };
        if (sm_focus_desktop_with(&bad_pid, own_pid, &ops)) return 31;
        SmWindowId bad_wid = { .launched_at = 1ull, .pid = 42, .window_id = 0u };
        if (sm_focus_desktop_with(&bad_wid, own_pid, &ops)) return 32;
        SmWindowId own_holder = { .launched_at = 1ull, .pid = own_pid, .window_id = 77u };
        if (sm_focus_desktop_with(&own_holder, own_pid, &ops)) return 33;
        if (s.ax_calls != 0u || s.frontmost_calls != 0u || s.activate_calls != 0u) return 34;

        /* Missing / hidden / terminated / own-pid Finder */
        s = sm_mock_desktop_default(holder);
        s.finder_present = false;
        if (sm_focus_desktop_with(&holder, own_pid, &ops) || s.frontmost_calls != 0u) return 35;
        s = sm_mock_desktop_default(holder);
        s.finder_hidden = true;
        if (sm_focus_desktop_with(&holder, own_pid, &ops) || s.frontmost_calls != 0u) return 36;
        s = sm_mock_desktop_default(holder);
        s.finder_terminated = true;
        if (sm_focus_desktop_with(&holder, own_pid, &ops) || s.frontmost_calls != 0u) return 37;
        s = sm_mock_desktop_default(holder);
        s.finder_pid = own_pid;
        if (sm_focus_desktop_with(&holder, own_pid, &ops) || s.frontmost_calls != 0u) return 38;
        s = sm_mock_desktop_default(holder);
        s.finder_pid = holder.pid;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.ax_calls != 0u || s.frontmost_calls != 0u || s.activate_calls != 0u) return 50;

        /* AXWindows failure / non-desktop entry */
        s = sm_mock_desktop_default(holder);
        s.ax_only_desktop = false;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.cg_calls != 0u || s.frontmost_calls != 0u || s.activate_calls != 0u) return 39;

        /* Cross-Space CG window present or NULL list */
        s = sm_mock_desktop_default(holder);
        s.cg_clear = false;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 0u || s.activate_calls != 0u) return 40;

        /* Holder changed before activation (missing, window_id, pid, launched_at) */
        s = sm_mock_desktop_default(holder);
        s.has_focused = false;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 0u || s.activate_calls != 0u) return 41;
        s = sm_mock_desktop_default(holder);
        s.focused.window_id = 78u;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 0u || s.activate_calls != 0u) return 42;
        s = sm_mock_desktop_default(holder);
        s.focused.pid = 43;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 0u || s.activate_calls != 0u) return 43;
        s = sm_mock_desktop_default(holder);
        s.focused.launched_at = 9999ull;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 0u || s.activate_calls != 0u) return 44;

        /* Finder hid/terminated between checks */
        s = sm_mock_desktop_default(holder);
        s.finder_still_ready = false;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 0u || s.activate_calls != 0u) return 45;

        /* Both activation paths run once when all guards pass */
        s = sm_mock_desktop_default(holder);
        s.frontmost_ok = true;
        s.activate_ok = false;
        if (!sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 1u || s.activate_calls != 1u) return 46;

        s = sm_mock_desktop_default(holder);
        s.frontmost_ok = false;
        s.activate_ok = true;
        if (!sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 1u || s.activate_calls != 1u) return 47;

        s = sm_mock_desktop_default(holder);
        s.frontmost_ok = false;
        s.activate_ok = false;
        if (sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 1u || s.activate_calls != 1u) return 48;

        s = sm_mock_desktop_default(holder);
        if (!sm_focus_desktop_with(&holder, own_pid, &ops)
            || s.frontmost_calls != 1u || s.activate_calls != 1u) return 49;

        return 0;
    }
}
