/* Dedicated `spaceman-ax-events` pthread running a `CFRunLoop` with a
 * non-blocking `CFFileDescriptor` wake pipe, per-PID `AXObserver`s (500 ms..60 s
 * exponential backoff, 15 s safety sweep, 500 ms `AXTitleChanged` throttle), and
 * the 8 `NSWorkspace` notifications plus distributed screen lock/unlock.
 *
 * Compiled with `-std=gnu11 -fobjc-arc -O2 -Wall -Wextra -Werror`.
 */
#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#import "internal.h"
#include "spaceman_mac_test.h"

#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <unistd.h>

#define SM_FALLBACK_POLL_SEC    0.1
#define SM_SAFETY_SWEEP_NS      (15ull * 1000000000ull)
#define SM_RETRY_MIN_NS         (500ull * 1000000ull)
#define SM_RETRY_MAX_NS         (60ull * 1000000000ull)
#define SM_VISIBILITY_RECHECK_NS (60ull * 1000000ull)

/* ------------------------------------------------------------------------- */
/* Shared monitor state (module-lifetime so in-flight blocks never UAF)      */
/* ------------------------------------------------------------------------- */

static bool g_events_running = false; /* main thread only */
static bool g_thread_started = false; /* main thread only */
static pthread_t g_events_thread;
static NSMutableArray<id<NSObject>> *g_workspace_observers = nil; /* main thread only */

static _Atomic bool g_stopped = true;
static _Atomic bool g_sweep_requested = false;
static _Atomic bool g_reset_retries_requested = false;
static _Atomic bool g_last_known_trusted = false;
static _Atomic uint64_t g_events_generation = 0;
static _Atomic bool g_visibility_recheck_pending = false;

/* Schedules one coalesced 60 ms follow-up dirty tick after hide/unhide so an
 * immediate retile that races `NSRunningApplication.isHidden` or `CGWindowList`
 * does not wait for the 1 s fallback. */
static void sm_schedule_visibility_recheck(void) {
    if (atomic_load_explicit(&g_stopped, memory_order_acquire)) {
        return;
    }
    uint64_t gen = atomic_load_explicit(&g_events_generation, memory_order_acquire);
    if (atomic_exchange_explicit(&g_visibility_recheck_pending, true, memory_order_acq_rel)) {
        return;
    }
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)SM_VISIBILITY_RECHECK_NS),
        dispatch_get_main_queue(),
        ^{
            if (atomic_load_explicit(&g_events_generation, memory_order_acquire) != gen) {
                return;
            }
            atomic_store_explicit(&g_visibility_recheck_pending, false, memory_order_release);
            if (!atomic_load_explicit(&g_stopped, memory_order_acquire)) {
                sm_sticky_set(SM_STICKY_AX_DIRTY);
            }
        }
    );
}

static pthread_mutex_t g_wake_mutex = PTHREAD_MUTEX_INITIALIZER;
static int g_wake_write_fd = -1;
static CFRunLoopRef g_ax_run_loop = NULL; /* retained while published */

static void sm_events_wake_pipe(void) {
    pthread_mutex_lock(&g_wake_mutex);
    if (g_wake_write_fd >= 0) {
        uint8_t byte = 1u;
        ssize_t n;
        do {
            n = write(g_wake_write_fd, &byte, 1u);
        } while (n < 0 && errno == EINTR);
        /* EAGAIN/EWOULDBLOCK means an unread wake byte is already queued. */
    }
    if (g_ax_run_loop != NULL) {
        CFRunLoopWakeUp(g_ax_run_loop);
    }
    pthread_mutex_unlock(&g_wake_mutex);
}

static bool sm_set_nonblocking_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
        return false;
    }
    int fd_flags = fcntl(fd, F_GETFD);
    if (fd_flags >= 0) {
        (void)fcntl(fd, F_SETFD, fd_flags | FD_CLOEXEC);
    }
    return true;
}

static bool sm_open_wake_pipe(int *out_read_fd, int *out_write_fd) {
    int fds[2] = { -1, -1 };
    if (pipe(fds) != 0) {
        return false;
    }
    if (!sm_set_nonblocking_cloexec(fds[0]) || !sm_set_nonblocking_cloexec(fds[1])) {
        (void)close(fds[0]);
        (void)close(fds[1]);
        return false;
    }
    *out_read_fd = fds[0];
    *out_write_fd = fds[1];
    return true;
}

/* ------------------------------------------------------------------------- */
/* AX-thread-local title throttle & notifications                            */
/* ------------------------------------------------------------------------- */

typedef struct SmAxLoopContext {
    int read_fd;
} SmAxLoopContext;

static CFStringRef const kSmWindowNotifications[6] = {
    CFSTR("AXUIElementDestroyed"),
    CFSTR("AXMoved"),
    CFSTR("AXResized"),
    CFSTR("AXWindowMiniaturized"),
    CFSTR("AXWindowDeminiaturized"),
    CFSTR("AXTitleChanged"),
};

static void sm_subscribe_one_window(
    AXObserverRef observer, AXUIElementRef window, void *refcon
) {
    sm_ax_set_timeout(window, SM_AX_TIMEOUT_DEFAULT_SEC);
    for (size_t i = 0; i < 6u; i++) {
        (void)AXObserverAddNotification(observer, window, kSmWindowNotifications[i], refcon);
    }
}

static void sm_unsubscribe_one_window(AXObserverRef observer, AXUIElementRef window) {
    sm_ax_set_timeout(window, SM_AX_TIMEOUT_DEFAULT_SEC);
    for (size_t i = 0; i < 6u; i++) {
        if (AXObserverRemoveNotification(observer, window, kSmWindowNotifications[i]) == kAXErrorCannotComplete) {
            break;
        }
    }
}

static void sm_subscribe_window_notifications(
    AXObserverRef observer, AXUIElementRef application, void *refcon
) {
    CFTypeRef raw = sm_ax_copy_attr(application, CFSTR("AXWindows"), NULL);
    if (raw == NULL) {
        return;
    }
    if (CFGetTypeID(raw) == CFArrayGetTypeID()) {
        CFArrayRef windows = (CFArrayRef)raw;
        CFIndex count = CFArrayGetCount(windows);
        CFTypeID ax_type = AXUIElementGetTypeID();
        for (CFIndex i = 0; i < count; i++) {
            CFTypeRef item = CFArrayGetValueAtIndex(windows, i);
            if (item != NULL && CFGetTypeID(item) == ax_type) {
                sm_subscribe_one_window(observer, (AXUIElementRef)item, refcon);
            }
        }
    }
    CFRelease(raw);
}

static void sm_ax_event_callback(
    AXObserverRef observer,
    AXUIElementRef element,
    CFStringRef notification,
    void *refcon
) {
    if (notification == NULL) {
        return;
    }
    bool window_created = CFEqual(notification, CFSTR("AXWindowCreated"));
    bool title_changed = CFEqual(notification, CFSTR("AXTitleChanged"));
    bool app_hidden = CFEqual(notification, CFSTR("AXApplicationHidden"));
    bool app_shown = CFEqual(notification, CFSTR("AXApplicationShown"));
    if (title_changed) {
        /* Coalesced to 500 ms alongside all dirty sources in LoopHost.take_events_dirty. */
        sm_sticky_set(SM_STICKY_AX_TITLE_CHANGED);
    } else {
        if (app_shown) {
            sm_note_application_unhidden();
        }
        uint32_t bits = SM_STICKY_AX_DIRTY;
        if (window_created) {
            bits |= SM_STICKY_AX_WINDOW_CREATED;
        }
        sm_sticky_set(bits);
        if (app_hidden || app_shown) {
            sm_schedule_visibility_recheck();
        }
        if (CFEqual(notification, CFSTR("AXFocusedWindowChanged"))
            && element != NULL
            && sm_focus_border_window_id() != 0u) {
            pid_t pid = 0;
            if (AXUIElementGetPid(element, &pid) == kAXErrorSuccess && pid > 0) {
                sm_focus_border_note_app_focus((int32_t)pid);
            }
        }
    }

    if (window_created && observer != NULL && element != NULL) {
        sm_subscribe_one_window(observer, element, refcon);
    } else if (CFEqual(notification, CFSTR("AXUIElementDestroyed"))
               && observer != NULL && element != NULL) {
        sm_unsubscribe_one_window(observer, element);
    }
}

/* ------------------------------------------------------------------------- */
/* Per-application AXObserver subscriptions with exponential backoff         */
/* ------------------------------------------------------------------------- */

typedef struct SmAppSub {
    SmAppId app;
    AXObserverRef observer;     /* non-NULL when live-active */
    AXUIElementRef application; /* non-NULL when live-active */
    CFRunLoopSourceRef source;  /* retained; non-NULL when live-active */
    bool active;
    bool has_retry;
    uint64_t retry_at_ns;
    uint64_t retry_delay_ns;
} SmAppSub;

typedef struct SmSubList {
    SmAppSub *items;
    size_t len;
    size_t cap;
} SmSubList;

typedef struct SmAppList {
    SmAppId *items;
    size_t len;
    size_t cap;
} SmAppList;

static bool sm_app_list_contains(const SmAppList *list, SmAppId app) {
    for (size_t i = 0; i < list->len; i++) {
        if (sm_app_id_equal(list->items[i], app)) {
            return true;
        }
    }
    return false;
}

static bool sm_app_list_contains_pid(const SmAppList *list, int32_t pid) {
    for (size_t i = 0; i < list->len; i++) {
        if (list->items[i].pid == pid) {
            return true;
        }
    }
    return false;
}

static void sm_app_list_push(SmAppList *list, SmAppId app) {
    if (list->len == list->cap) {
        size_t next = list->cap == 0 ? 32u : list->cap * 2u;
        SmAppId *grown = (SmAppId *)realloc(list->items, next * sizeof(SmAppId));
        if (grown == NULL) {
            return;
        }
        list->items = grown;
        list->cap = next;
    }
    list->items[list->len++] = app;
}

static void sm_sub_release_handles(SmAppSub *sub, CFRunLoopRef run_loop) {
    if (sub->source != NULL) {
        CFRunLoopRemoveSource(run_loop, sub->source, kCFRunLoopDefaultMode);
        CFRelease(sub->source);
        sub->source = NULL;
    }
    if (sub->observer != NULL) {
        CFRelease(sub->observer);
        sub->observer = NULL;
    }
    if (sub->application != NULL) {
        CFRelease(sub->application);
        sub->application = NULL;
    }
    sub->active = false;
}

static bool sm_sub_register(
    SmAppSub *sub, CFRunLoopRef run_loop, SmAxLoopContext *loop
) {
    AXUIElementRef application = sm_ax_create_app(sub->app.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    if (application == NULL) {
        return false;
    }
    AXObserverRef observer = NULL;
    if (AXObserverCreate((pid_t)sub->app.pid, sm_ax_event_callback, &observer) != kAXErrorSuccess
        || observer == NULL) {
        CFRelease(application);
        return false;
    }
    AXError created = AXObserverAddNotification(
        observer, application, CFSTR("AXWindowCreated"), loop
    );
    if (created != kAXErrorSuccess && created != kAXErrorNotificationAlreadyRegistered) {
        CFRelease(observer);
        CFRelease(application);
        return false;
    }
    (void)AXObserverAddNotification(
        observer, application, CFSTR("AXFocusedWindowChanged"), loop
    );
    (void)AXObserverAddNotification(
        observer, application, CFSTR("AXApplicationHidden"), loop
    );
    (void)AXObserverAddNotification(
        observer, application, CFSTR("AXApplicationShown"), loop
    );
    sm_subscribe_window_notifications(observer, application, loop);

    CFRunLoopSourceRef source = AXObserverGetRunLoopSource(observer);
    if (source == NULL) {
        CFRelease(observer);
        CFRelease(application);
        return false;
    }
    CFRetain(source);
    CFRunLoopAddSource(run_loop, source, kCFRunLoopDefaultMode);

    sub->observer = observer;
    sub->application = application;
    sub->source = source;
    return true;
}

typedef struct SmSubOps {
    bool (*register_app)(SmAppSub *sub, void *context);
    void (*release_app)(SmAppSub *sub, void *context);
    bool (*is_stopped)(void *context);
    void *context;
} SmSubOps;

typedef struct SmAxSubContext {
    CFRunLoopRef run_loop;
    SmAxLoopContext *loop;
} SmAxSubContext;

static bool sm_live_sub_register(SmAppSub *sub, void *raw) {
    SmAxSubContext *state = (SmAxSubContext *)raw;
    return sm_sub_register(sub, state->run_loop, state->loop);
}

static void sm_live_sub_release(SmAppSub *sub, void *raw) {
    SmAxSubContext *state = (SmAxSubContext *)raw;
    sm_sub_release_handles(sub, state->run_loop);
}

static bool sm_live_sub_is_stopped(void *raw) {
    (void)raw;
    return atomic_load_explicit(&g_stopped, memory_order_acquire);
}

static void sm_retry_after(
    bool has_previous,
    uint64_t previous_delay_ns,
    uint64_t now_ns,
    uint64_t *out_at_ns,
    uint64_t *out_delay_ns
) {
    uint64_t delay = SM_RETRY_MIN_NS;
    if (has_previous && previous_delay_ns > 0u) {
        delay = (previous_delay_ns > SM_RETRY_MAX_NS / 2u)
            ? SM_RETRY_MAX_NS
            : previous_delay_ns * 2u;
    }
    *out_delay_ns = delay;
    *out_at_ns = (UINT64_MAX - now_ns < delay) ? UINT64_MAX : (now_ns + delay);
}

static void sm_sub_attempt_with(SmAppSub *sub, uint64_t now_ns, const SmSubOps *ops) {
    if (ops->register_app(sub, ops->context)) {
        sub->active = true;
        sub->has_retry = false;
        sub->retry_at_ns = 0;
        sub->retry_delay_ns = 0;
        return;
    }
    uint64_t at_ns = 0;
    uint64_t delay_ns = 0;
    sm_retry_after(sub->has_retry, sub->retry_delay_ns, now_ns, &at_ns, &delay_ns);
    sub->has_retry = true;
    sub->retry_delay_ns = delay_ns;
    sub->retry_at_ns = at_ns;
}

static ssize_t sm_sub_find(const SmSubList *subs, SmAppId app) {
    for (size_t i = 0; i < subs->len; i++) {
        if (sm_app_id_equal(subs->items[i].app, app)) {
            return (ssize_t)i;
        }
    }
    return -1;
}

static SmAppSub *sm_sub_push(SmSubList *subs, SmAppId app) {
    if (subs->len == subs->cap) {
        size_t next = subs->cap == 0 ? 32u : subs->cap * 2u;
        SmAppSub *grown = (SmAppSub *)realloc(subs->items, next * sizeof(SmAppSub));
        if (grown == NULL) {
            return NULL;
        }
        subs->items = grown;
        subs->cap = next;
    }
    SmAppSub *entry = &subs->items[subs->len++];
    memset(entry, 0, sizeof(*entry));
    entry->app = app;
    return entry;
}

static bool sm_subs_sync_with(
    SmSubList *subs,
    const SmAppList *desired,
    uint64_t now_ns,
    const SmSubOps *ops
) {
    bool changed = false;

    /* Remove exited applications. */
    size_t i = 0;
    while (i < subs->len) {
        if (!sm_app_list_contains(desired, subs->items[i].app)) {
            if (subs->items[i].active) {
                ops->release_app(&subs->items[i], ops->context);
            }
            subs->items[i] = subs->items[subs->len - 1u];
            subs->len -= 1u;
            changed = true;
        } else {
            i += 1u;
        }
    }

    /* Add newly launched applications and attempt registration. */
    for (size_t j = 0; j < desired->len; j++) {
        SmAppId app = desired->items[j];
        if (sm_sub_find(subs, app) >= 0) {
            continue;
        }
        changed = true;
        if (ops->is_stopped(ops->context)) {
            break;
        }
        SmAppSub *entry = sm_sub_push(subs, app);
        if (entry != NULL) {
            sm_sub_attempt_with(entry, now_ns, ops);
        }
    }
    return changed;
}

static bool sm_subs_sync(
    SmSubList *subs,
    const SmAppList *desired,
    CFRunLoopRef run_loop,
    SmAxLoopContext *loop
) {
    SmAxSubContext state = { .run_loop = run_loop, .loop = loop };
    SmSubOps ops = {
        .register_app = sm_live_sub_register,
        .release_app = sm_live_sub_release,
        .is_stopped = sm_live_sub_is_stopped,
        .context = &state,
    };
    return sm_subs_sync_with(subs, desired, spaceman_mac_now_ns(), &ops);
}

static void sm_subs_reset_retries(SmSubList *subs, uint64_t now_ns) {
    for (size_t i = 0; i < subs->len; i++) {
        SmAppSub *sub = &subs->items[i];
        if (!sub->active) {
            sub->has_retry = true;
            sub->retry_delay_ns = 0;
            sub->retry_at_ns = now_ns;
        }
    }
}

static void sm_subs_retry_due_with(SmSubList *subs, uint64_t now_ns, const SmSubOps *ops) {
    for (size_t i = 0; i < subs->len; i++) {
        if (ops->is_stopped(ops->context)) {
            break;
        }
        SmAppSub *sub = &subs->items[i];
        if (!sub->active && sub->has_retry && sub->retry_at_ns <= now_ns) {
            sm_sub_attempt_with(sub, now_ns, ops);
        }
    }
}

static void sm_subs_retry_due(
    SmSubList *subs, uint64_t now_ns, CFRunLoopRef run_loop, SmAxLoopContext *loop
) {
    SmAxSubContext state = { .run_loop = run_loop, .loop = loop };
    SmSubOps ops = {
        .register_app = sm_live_sub_register,
        .release_app = sm_live_sub_release,
        .is_stopped = sm_live_sub_is_stopped,
        .context = &state,
    };
    sm_subs_retry_due_with(subs, now_ns, &ops);
}

static bool sm_subs_next_retry(const SmSubList *subs, uint64_t *out_ns) {
    bool found = false;
    uint64_t best = UINT64_MAX;
    for (size_t i = 0; i < subs->len; i++) {
        const SmAppSub *sub = &subs->items[i];
        if (!sub->active && sub->has_retry && (!found || sub->retry_at_ns < best)) {
            best = sub->retry_at_ns;
            found = true;
        }
    }
    if (found) {
        *out_ns = best;
    }
    return found;
}

static void sm_subs_release_all_with(SmSubList *subs, const SmSubOps *ops) {
    for (size_t i = 0; i < subs->len; i++) {
        if (subs->items[i].active) {
            ops->release_app(&subs->items[i], ops->context);
        }
    }
    free(subs->items);
    subs->items = NULL;
    subs->len = 0;
    subs->cap = 0;
}

static void sm_subs_release_all(SmSubList *subs, CFRunLoopRef run_loop) {
    SmAxSubContext state = { .run_loop = run_loop, .loop = NULL };
    SmSubOps ops = {
        .register_app = sm_live_sub_register,
        .release_app = sm_live_sub_release,
        .is_stopped = sm_live_sub_is_stopped,
        .context = &state,
    };
    sm_subs_release_all_with(subs, &ops);
}

/* ------------------------------------------------------------------------- */
/* Running application enumeration (matches oracle `events.rs`)              */
/* ------------------------------------------------------------------------- */

static SmAppId sm_app_id_for_running_app(NSRunningApplication *app, int32_t pid) {
    SmAppId id = {
        .launched_at = sm_launch_time_for_app(app, pid),
        .pid = pid,
        .reserved = 0,
    };
    return id;
}

static SmAppList sm_running_application_instances(void) {
    SmAppList list = { NULL, 0, 0 };
    @autoreleasepool {
        NSArray<NSRunningApplication *> *apps = NSWorkspace.sharedWorkspace.runningApplications;
        for (NSRunningApplication *app in apps) {
            int32_t pid = (int32_t)app.processIdentifier;
            if (pid <= 0 || sm_is_own_pid(pid)) {
                continue;
            }
            if (app.activationPolicy == NSApplicationActivationPolicyProhibited) {
                continue;
            }
            if (sm_is_own_running_app(app, pid)) {
                continue;
            }
            if (sm_app_list_contains_pid(&list, pid)) {
                continue;
            }
            sm_app_list_push(&list, sm_app_id_for_running_app(app, pid));
        }

        /* Also catch trampoline-launched processes that own normal/floating windows. */
        CFArrayRef windows = CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (windows != NULL) {
            CFIndex count = CFArrayGetCount(windows);
            CFTypeID dict_type = CFDictionaryGetTypeID();
            for (CFIndex i = 0; i < count; i++) {
                CFTypeRef raw = CFArrayGetValueAtIndex(windows, i);
                if (raw == NULL || CFGetTypeID(raw) != dict_type) {
                    continue;
                }
                CFDictionaryRef entry = (CFDictionaryRef)raw;
                int64_t layer = 0;
                int64_t win_id = 0;
                int64_t owner_pid = 0;
                if (!sm_dict_i64(entry, kCGWindowLayer, &layer)
                    || (layer != SM_LAYER_NORMAL && layer != SM_LAYER_FLOATING)) {
                    continue;
                }
                if (!sm_dict_i64(entry, kCGWindowNumber, &win_id)
                    || win_id < 0 || win_id > (int64_t)UINT32_MAX) {
                    continue;
                }
                if (!sm_dict_i64(entry, kCGWindowOwnerPID, &owner_pid)
                    || owner_pid <= 0 || owner_pid > (int64_t)INT32_MAX) {
                    continue;
                }
                CFTypeRef bounds_raw = CFDictionaryGetValue(entry, kCGWindowBounds);
                CGRect bounds = CGRectZero;
                if (bounds_raw == NULL
                    || CFGetTypeID(bounds_raw) != dict_type
                    || !CGRectMakeWithDictionaryRepresentation(
                        (CFDictionaryRef)bounds_raw, &bounds
                    )) {
                    continue;
                }
                int32_t pid = (int32_t)owner_pid;
                if (sm_is_own_pid(pid) || sm_app_list_contains_pid(&list, pid)) {
                    continue;
                }
                NSRunningApplication *app =
                    [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
                if (app != nil && !sm_is_own_running_app(app, pid)) {
                    sm_app_list_push(&list, sm_app_id_for_running_app(app, pid));
                }
            }
            CFRelease(windows);
        }
    }
    return list;
}

/* ------------------------------------------------------------------------- */
/* Wake pipe `CFFileDescriptor` & AX event-loop thread                       */
/* ------------------------------------------------------------------------- */

static void sm_wake_pipe_callback(
    CFFileDescriptorRef fdref, CFOptionFlags callback_types, void *info
) {
    (void)fdref;
    (void)callback_types;
    (void)info;
}

static bool sm_wake_drain_and_arm(int read_fd, CFFileDescriptorRef desc) {
    uint8_t buf[64];
    for (;;) {
        ssize_t n = read(read_fd, buf, sizeof(buf));
        if (n == 0) {
            return false; /* EOF: write end closed by `events_stop`. */
        }
        if (n > 0) {
            continue;
        }
        if (errno == EINTR) {
            continue;
        }
        break;
    }
    CFFileDescriptorEnableCallBacks(desc, kCFFileDescriptorReadCallBack);
    return true;
}

static void *sm_events_thread_main(void *arg) {
    SmAxLoopContext *loop = (SmAxLoopContext *)arg;
    (void)pthread_setname_np("spaceman-ax-events");

    CFRunLoopRef run_loop = CFRunLoopGetCurrent();
    if (run_loop == NULL) {
        if (loop->read_fd >= 0) {
            (void)close(loop->read_fd);
        }
        free(loop);
        return NULL;
    }

    pthread_mutex_lock(&g_wake_mutex);
    g_ax_run_loop = (CFRunLoopRef)CFRetain(run_loop);
    pthread_mutex_unlock(&g_wake_mutex);

    CFFileDescriptorRef wake_desc = NULL;
    CFRunLoopSourceRef wake_source = NULL;
    if (loop->read_fd >= 0) {
        wake_desc = CFFileDescriptorCreate(
            kCFAllocatorDefault, loop->read_fd, false, sm_wake_pipe_callback, NULL
        );
        if (wake_desc != NULL) {
            wake_source = CFFileDescriptorCreateRunLoopSource(kCFAllocatorDefault, wake_desc, 0);
            if (wake_source != NULL) {
                CFRunLoopAddSource(run_loop, wake_source, kCFRunLoopDefaultMode);
            } else {
                CFFileDescriptorInvalidate(wake_desc);
                CFRelease(wake_desc);
                wake_desc = NULL;
            }
        }
    }

    SmSubList subs = { NULL, 0, 0 };
    uint64_t next_sweep_ns = spaceman_mac_now_ns();
    bool was_trusted = (AXIsProcessTrusted() != 0);
    atomic_store_explicit(&g_last_known_trusted, was_trusted, memory_order_release);

    while (!atomic_load_explicit(&g_stopped, memory_order_acquire)) {
        bool keep_running = true;
        @autoreleasepool {
            if (wake_desc != NULL && !sm_wake_drain_and_arm(loop->read_fd, wake_desc)) {
                keep_running = false;
            } else if (atomic_load_explicit(&g_stopped, memory_order_acquire)) {
                keep_running = false;
            } else {
                uint64_t now_ns = spaceman_mac_now_ns();

                bool sweep = atomic_exchange_explicit(
                    &g_sweep_requested, false, memory_order_acq_rel
                );
                bool reset_retries = atomic_exchange_explicit(
                    &g_reset_retries_requested, false, memory_order_acq_rel
                );
                if (!was_trusted || sweep || now_ns >= next_sweep_ns || reset_retries) {
                    bool trusted = (AXIsProcessTrusted() != 0);
                    if (trusted && !was_trusted) {
                        reset_retries = true;
                    }
                    was_trusted = trusted;
                    atomic_store_explicit(&g_last_known_trusted, trusted, memory_order_release);
                }
                if (reset_retries) {
                    sm_subs_reset_retries(&subs, now_ns);
                }
                if (sweep || now_ns >= next_sweep_ns) {
                    SmAppList apps = sm_running_application_instances();
                    if (sm_subs_sync(&subs, &apps, run_loop, loop)) {
                        sm_sticky_set(SM_STICKY_AX_DIRTY);
                    }
                    free(apps.items);
                    next_sweep_ns = spaceman_mac_now_ns() + SM_SAFETY_SWEEP_NS;
                }

                sm_subs_retry_due(&subs, spaceman_mac_now_ns(), run_loop, loop);

                uint64_t deadline_ns = next_sweep_ns;
                uint64_t retry_ns = 0;
                if (sm_subs_next_retry(&subs, &retry_ns) && retry_ns < deadline_ns) {
                    deadline_ns = retry_ns;
                }

                uint64_t after_ns = spaceman_mac_now_ns();
                double timeout = (deadline_ns > after_ns)
                    ? (double)(deadline_ns - after_ns) / 1e9
                    : 0.0;
                if (wake_desc == NULL && timeout > SM_FALLBACK_POLL_SEC) {
                    timeout = SM_FALLBACK_POLL_SEC;
                }

                if (atomic_load_explicit(&g_stopped, memory_order_acquire)) {
                    keep_running = false;
                } else {
                    (void)CFRunLoopRunInMode(kCFRunLoopDefaultMode, timeout, true);
                }
            }
        }
        if (!keep_running) {
            break;
        }
    }

    @autoreleasepool {
        if (wake_source != NULL) {
            CFRunLoopRemoveSource(run_loop, wake_source, kCFRunLoopDefaultMode);
            CFRelease(wake_source);
        }
        if (wake_desc != NULL) {
            CFFileDescriptorInvalidate(wake_desc);
            CFRelease(wake_desc);
        }
        if (loop->read_fd >= 0) {
            (void)close(loop->read_fd);
            loop->read_fd = -1;
        }
        sm_subs_release_all(&subs, run_loop);
    }

    pthread_mutex_lock(&g_wake_mutex);
    if (g_ax_run_loop != NULL) {
        CFRelease(g_ax_run_loop);
        g_ax_run_loop = NULL;
    }
    pthread_mutex_unlock(&g_wake_mutex);

    free(loop);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* 9 `NSWorkspace` notifications, session lock/unlock & public C ABI         */
/* ------------------------------------------------------------------------- */

@interface SmSessionLockObserver : NSObject
- (void)handleScreenLocked:(NSNotification *)note;
- (void)handleScreenUnlocked:(NSNotification *)note;
@end

@implementation SmSessionLockObserver
- (void)handleScreenLocked:(NSNotification *)note {
    (void)note;
    sm_sticky_set(SM_STICKY_SESSION_LOCKED);
    sm_wake_main();
}

- (void)handleScreenUnlocked:(NSNotification *)note {
    (void)note;
    sm_sticky_set(SM_STICKY_AX_DIRTY);
    sm_wake_main();
}
@end

static SmSessionLockObserver *g_session_lock_observer = nil; /* main thread only */

static void sm_install_workspace_observers(void) {
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    NSMutableArray<id<NSObject>> *tokens = [NSMutableArray arrayWithCapacity:9];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceDidActivateApplicationNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    sm_sticky_set(SM_STICKY_FRONTMOST_CHANGED);
                    if (sm_focus_border_window_id() != 0u) {
                        id raw = note.userInfo[NSWorkspaceApplicationKey];
                        if ([raw isKindOfClass:[NSRunningApplication class]]) {
                            sm_focus_border_note_app_focus(
                                (int32_t)((NSRunningApplication *)raw).processIdentifier);
                        }
                    }
                }]];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sm_note_active_space_changed();
                }]];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceScreensDidSleepNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sm_sticky_set(SM_STICKY_SESSION_LOCKED);
                    sm_wake_main();
                }]];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceScreensDidWakeNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sm_displays_invalidate_uuid_cache();
                    sm_sticky_set(SM_STICKY_AX_DIRTY);
                    sm_wake_main();
                }]];

    /* Shutdown, restart, and logout post before apps finish quitting so the
     * runtime can restore/rescue parked windows before a modal stalls (#963). */
    [tokens addObject:[center
        addObserverForName:NSWorkspaceWillPowerOffNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sm_sticky_set(SM_STICKY_POWER_OFF | SM_STICKY_AX_DIRTY);
                }]];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceDidHideApplicationNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sm_sticky_set(SM_STICKY_AX_DIRTY);
                    sm_schedule_visibility_recheck();
                }]];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceDidUnhideApplicationNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sm_note_application_unhidden();
                    sm_sticky_set(SM_STICKY_AX_DIRTY);
                    sm_schedule_visibility_recheck();
                }]];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceDidLaunchApplicationNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    atomic_store_explicit(&g_sweep_requested, true, memory_order_release);
                    sm_events_wake_pipe();
                }]];

    [tokens addObject:[center
        addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    atomic_store_explicit(&g_sweep_requested, true, memory_order_release);
                    sm_events_wake_pipe();
                }]];

    g_workspace_observers = tokens;

    SmSessionLockObserver *lock_observer = [[SmSessionLockObserver alloc] init];
    NSDistributedNotificationCenter *dist = NSDistributedNotificationCenter.defaultCenter;
    [dist addObserver:lock_observer
             selector:@selector(handleScreenLocked:)
                 name:@"com.apple.screenIsLocked"
               object:nil
   suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [dist addObserver:lock_observer
             selector:@selector(handleScreenUnlocked:)
                 name:@"com.apple.screenIsUnlocked"
               object:nil
   suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    g_session_lock_observer = lock_observer;
}

int32_t spaceman_mac_events_start(void) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (g_events_running) {
        return SM_OK;
    }

    SmAxLoopContext *loop = (SmAxLoopContext *)calloc(1, sizeof(SmAxLoopContext));
    if (loop == NULL) {
        return SM_ERR_FAILED;
    }
    loop->read_fd = -1;

    int read_fd = -1;
    int write_fd = -1;
    if (sm_open_wake_pipe(&read_fd, &write_fd)) {
        loop->read_fd = read_fd;
    }

    pthread_mutex_lock(&g_wake_mutex);
    g_wake_write_fd = write_fd;
    pthread_mutex_unlock(&g_wake_mutex);

    (void)atomic_fetch_add_explicit(&g_events_generation, 1u, memory_order_acq_rel);
    atomic_store_explicit(&g_visibility_recheck_pending, false, memory_order_release);
    atomic_store_explicit(&g_stopped, false, memory_order_release);
    atomic_store_explicit(&g_reset_retries_requested, false, memory_order_release);
    atomic_store_explicit(&g_last_known_trusted, AXIsProcessTrusted() != 0, memory_order_release);
    atomic_store_explicit(&g_sweep_requested, true, memory_order_release);
    sm_sticky_set(SM_STICKY_AX_DIRTY);

    if (pthread_create(&g_events_thread, NULL, sm_events_thread_main, loop) != 0) {
        atomic_store_explicit(&g_stopped, true, memory_order_release);
        pthread_mutex_lock(&g_wake_mutex);
        if (g_wake_write_fd >= 0) {
            (void)close(g_wake_write_fd);
            g_wake_write_fd = -1;
        }
        pthread_mutex_unlock(&g_wake_mutex);
        if (loop->read_fd >= 0) {
            (void)close(loop->read_fd);
        }
        free(loop);
        return SM_ERR_FAILED;
    }

    g_thread_started = true;
    @autoreleasepool {
        sm_install_workspace_observers();
    }
    g_events_running = true;
    return SM_OK;
}

void spaceman_mac_events_stop(void) {
    if (!sm_is_main_thread() || !g_events_running) {
        return;
    }
    @autoreleasepool {
        if (g_workspace_observers != nil) {
            NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
            for (id<NSObject> token in g_workspace_observers) {
                [center removeObserver:token];
            }
            g_workspace_observers = nil;
        }
        if (g_session_lock_observer != nil) {
            [NSDistributedNotificationCenter.defaultCenter removeObserver:g_session_lock_observer];
            g_session_lock_observer = nil;
        }
    }

    atomic_store_explicit(&g_stopped, true, memory_order_release);
    (void)atomic_fetch_add_explicit(&g_events_generation, 1u, memory_order_acq_rel);

    /* Closing the write end wakes `CFFileDescriptor` immediately with EOF. */
    pthread_mutex_lock(&g_wake_mutex);
    if (g_wake_write_fd >= 0) {
        (void)close(g_wake_write_fd);
        g_wake_write_fd = -1;
    }
    if (g_ax_run_loop != NULL) {
        CFRunLoopWakeUp(g_ax_run_loop);
    }
    pthread_mutex_unlock(&g_wake_mutex);

    if (g_thread_started) {
        (void)pthread_join(g_events_thread, NULL);
        g_thread_started = false;
    }
    atomic_store_explicit(&g_visibility_recheck_pending, false, memory_order_release);
    g_events_running = false;
}

void spaceman_mac_events_refresh_apps(void) {
    if (!atomic_load_explicit(&g_last_known_trusted, memory_order_acquire)
        && AXIsProcessTrusted() != 0) {
        atomic_store_explicit(&g_reset_retries_requested, true, memory_order_release);
    }
    atomic_store_explicit(&g_sweep_requested, true, memory_order_release);
    sm_events_wake_pipe();
}

void spaceman_mac_events_invalidate(void) {
    if (!atomic_load_explicit(&g_last_known_trusted, memory_order_acquire)
        && AXIsProcessTrusted() != 0) {
        atomic_store_explicit(&g_reset_retries_requested, true, memory_order_release);
        atomic_store_explicit(&g_sweep_requested, true, memory_order_release);
        sm_events_wake_pipe();
    }
    sm_sticky_set(SM_STICKY_AX_DIRTY);
}

/* ------------------------------------------------------------------------- */
/* Distributed workspace-change notification (#1076)                         */
/* ------------------------------------------------------------------------- */

#define SM_WORKSPACE_NOTIFICATION_MAX_BYTES 16384ull
#define SM_WORKSPACE_NOTIFICATION_MAX_DEPTH 4u

static NSString *sm_workspace_notification_name(NSString *bundle_id) {
    if (bundle_id != nil && [bundle_id isEqualToString:@"anomaly.spaceman"]) {
        return @"anomaly.spaceman.workspace-changed";
    }
    return @"anomaly.spaceman.blood-dev.workspace-changed";
}

/* Rejects `NSNull`, non-string dictionary keys, non-finite numbers, and excessive nesting so the
 * decoded JSON object is always valid for both `NSDistributedNotificationCenter` (binary plist)
 * and JSON-serializing observers such as SketchyBar's `$INFO`. */
static bool sm_is_plist_json_value(id value, uint32_t depth) {
    if (value == nil || depth > SM_WORKSPACE_NOTIFICATION_MAX_DEPTH) {
        return false;
    }
    if ([value isKindOfClass:[NSString class]]) {
        return true;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        return isfinite([(NSNumber *)value doubleValue]);
    }
    if ([value isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)value) {
            if (!sm_is_plist_json_value(item, depth + 1u)) {
                return false;
            }
        }
        return true;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)value;
        for (id key in dict) {
            if (![key isKindOfClass:[NSString class]]) {
                return false;
            }
            if (!sm_is_plist_json_value(dict[key], depth + 1u)) {
                return false;
            }
        }
        return true;
    }
    return false;
}

static NSDictionary *sm_workspace_notification_user_info(const uint8_t *json, uint64_t json_len) {
    if (json == NULL || json_len == 0u || json_len > SM_WORKSPACE_NOTIFICATION_MAX_BYTES) {
        return nil;
    }
    NSData *data = [NSData dataWithBytes:json length:(NSUInteger)json_len];
    NSError *error = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (error != nil || ![parsed isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSDictionary *dict = (NSDictionary *)parsed;
    if (!sm_is_plist_json_value(dict, 0u)) {
        return nil;
    }
    if (![NSPropertyListSerialization propertyList:dict
                                  isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
        return nil;
    }
    return dict;
}

/* Posts inside the current user login session (never `NSNotificationPostToAllSessions`). Keeps
 * zero ARC-managed locals inside `@try` because `package.blood` compiles with `-fobjc-arc` without
 * `-fobjc-arc-exceptions`. */
static bool sm_post_distributed_notification(NSString *name, NSDictionary *user_info) {
    NSDistributedNotificationCenter *center = NSDistributedNotificationCenter.defaultCenter;
    if (center == nil || name.length == 0 || user_info == nil) {
        return false;
    }
    @try {
        [center postNotificationName:name
                              object:nil
                            userInfo:user_info
                  deliverImmediately:YES];
        return true;
    } @catch (NSException *exception) {
        (void)exception;
        return false;
    }
}

int32_t spaceman_mac_post_workspace_changed(const uint8_t *json, uint64_t json_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    @autoreleasepool {
        NSDictionary *user_info = sm_workspace_notification_user_info(json, json_len);
        if (user_info == nil) {
            return SM_ERR_INVALID;
        }
        NSString *name = sm_workspace_notification_name(sm_enclosing_bundle_id());
        if (!sm_post_distributed_notification(name, user_info)) {
            return SM_ERR_FAILED;
        }
        return SM_OK;
    }
}

typedef struct SmMockSubState {
    int32_t fail_pid;
    int32_t attempts[8];
    uint32_t attempt_count;
    int32_t released[8];
    uint32_t released_count;
} SmMockSubState;

static bool sm_mock_sub_register(SmAppSub *sub, void *raw) {
    SmMockSubState *state = (SmMockSubState *)raw;
    if (state->attempt_count < 8u) {
        state->attempts[state->attempt_count] = sub->app.pid;
    }
    state->attempt_count++;
    return sub->app.pid != state->fail_pid;
}

static void sm_mock_sub_release(SmAppSub *sub, void *raw) {
    SmMockSubState *state = (SmMockSubState *)raw;
    if (state->released_count < 8u) {
        state->released[state->released_count] = sub->app.pid;
    }
    state->released_count++;
    sub->active = false;
}

static bool sm_mock_sub_is_stopped(void *raw) {
    (void)raw;
    return false;
}

SM_TEST_HOOK int32_t spaceman_mac_test_event_schedule(
    uint64_t *out_info,
    uint64_t out_info_cap
) {
    if (out_info == NULL) {
        return SM_ERR_INVALID;
    }
    if (out_info_cap < 12u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    const uint64_t now = 1000000000ull;

    /* 1. failed_observers_back_off_and_cap */
    uint64_t first_at = 0u, first_delay = 0u;
    sm_retry_after(false, 0u, now, &first_at, &first_delay);
    uint64_t second_at = 0u, second_delay = 0u;
    sm_retry_after(true, first_delay, now, &second_at, &second_delay);
    uint64_t capped_at = first_at, capped_delay = first_delay;
    for (uint32_t i = 0u; i < 20u; i++) {
        sm_retry_after(true, capped_delay, now, &capped_at, &capped_delay);
    }

    /* 2. sweeps_do_not_retry_failed_observers_before_their_backoff */
    SmAppId two_items[2] = {
        { .launched_at = 1u, .pid = 1, .reserved = 0 },
        { .launched_at = 1u, .pid = 2, .reserved = 0 },
    };
    SmAppList two = { .items = two_items, .len = 2u, .cap = 2u };
    SmAppList empty = { .items = NULL, .len = 0u, .cap = 0u };

    SmMockSubState s1;
    memset(&s1, 0, sizeof(s1));
    s1.fail_pid = 2;
    SmSubOps ops1 = {
        .register_app = sm_mock_sub_register,
        .release_app = sm_mock_sub_release,
        .is_stopped = sm_mock_sub_is_stopped,
        .context = &s1,
    };
    SmSubList subs1 = { NULL, 0u, 0u };
    bool sync1 = sm_subs_sync_with(&subs1, &two, now, &ops1);
    bool sync2 = sm_subs_sync_with(&subs1, &two, now + 1000ull, &ops1);
    sm_subs_retry_due_with(&subs1, now + 1000ull, &ops1);
    uint64_t retry_at_1 = 0u;
    bool has_retry_1 = sm_subs_next_retry(&subs1, &retry_at_1);
    if (has_retry_1) {
        sm_subs_retry_due_with(&subs1, retry_at_1, &ops1);
    }
    uint64_t retry_at_2 = 0u;
    bool has_retry_2 = sm_subs_next_retry(&subs1, &retry_at_2);
    sm_subs_release_all_with(&subs1, &ops1);

    uint32_t sort_n = s1.attempt_count < 8u ? s1.attempt_count : 8u;
    for (uint32_t i = 0u; i < sort_n; i++) {
        for (uint32_t j = i + 1u; j < sort_n; j++) {
            if (s1.attempts[j] < s1.attempts[i]) {
                int32_t tmp = s1.attempts[i];
                s1.attempts[i] = s1.attempts[j];
                s1.attempts[j] = tmp;
            }
        }
    }
    uint64_t packed_attempts = 0u;
    for (uint32_t i = 0u; i < sort_n; i++) {
        packed_attempts |= ((uint64_t)((uint32_t)s1.attempts[i] & 0xffu)) << (i * 8u);
    }

    /* 3. exited_applications_release_observers_and_forget_failures */
    SmMockSubState s2;
    memset(&s2, 0, sizeof(s2));
    s2.fail_pid = 2;
    SmSubOps ops2 = {
        .register_app = sm_mock_sub_register,
        .release_app = sm_mock_sub_release,
        .is_stopped = sm_mock_sub_is_stopped,
        .context = &s2,
    };
    SmSubList subs2 = { NULL, 0u, 0u };
    (void)sm_subs_sync_with(&subs2, &two, now, &ops2);
    bool exit_changed = sm_subs_sync_with(&subs2, &empty, now + 1000ull, &ops2);
    uint64_t ignored_retry = 0u;
    bool exit_has_retry = sm_subs_next_retry(&subs2, &ignored_retry);
    sm_subs_release_all_with(&subs2, &ops2);

    out_info[0] = first_delay;
    out_info[1] = second_delay;
    out_info[2] = capped_delay;
    out_info[3] = (sync1 ? 1ull : 0ull) | (sync2 ? 2ull : 0ull);
    out_info[4] = (has_retry_1 ? 1ull : 0ull) | (has_retry_2 ? 2ull : 0ull);
    out_info[5] = retry_at_1;
    out_info[6] = retry_at_2;
    out_info[7] = (uint64_t)s1.attempt_count;
    out_info[8] = packed_attempts;
    out_info[9] = (exit_changed ? 1ull : 0ull) | (exit_has_retry ? 2ull : 0ull);
    out_info[10] = (uint64_t)s2.released_count;
    out_info[11] = s2.released_count > 0u ? (uint64_t)(uint32_t)s2.released[0] : 0ull;
    return SM_OK;
}

SM_TEST_HOOK int32_t spaceman_mac_test_workspace_notification(
    const uint8_t *full_json,
    uint64_t full_json_len,
    const uint8_t *minimal_json,
    uint64_t minimal_json_len
) {
    @autoreleasepool {
        /* 1. Notification name isolates dev and unbundled binaries from live `anomaly.spaceman`. */
        if (![sm_workspace_notification_name(@"anomaly.spaceman")
                isEqualToString:@"anomaly.spaceman.workspace-changed"]) {
            return 1;
        }
        NSString *dev_name = @"anomaly.spaceman.blood-dev.workspace-changed";
        if (![sm_workspace_notification_name(@"anomaly.spaceman.blood-dev") isEqualToString:dev_name]
            || ![sm_workspace_notification_name(@"") isEqualToString:dev_name]
            || ![sm_workspace_notification_name(nil) isEqualToString:dev_name]
            || ![sm_workspace_notification_name(@"com.example.other") isEqualToString:dev_name]) {
            return 2;
        }

        /* 2. Rejects NULL, empty, oversized, malformed, non-object, invalid UTF-8, null, and deep. */
        const uint8_t sample = '{';
        if (sm_workspace_notification_user_info(NULL, 4u) != nil
            || sm_workspace_notification_user_info(&sample, 0u) != nil
            || sm_workspace_notification_user_info(
                   &sample, SM_WORKSPACE_NOTIFICATION_MAX_BYTES + 1ull
               ) != nil) {
            return 3;
        }
        const char *bad_cases[] = {
            "{not json",
            "[]",
            "\"hello\"",
            "1",
            "{\"version\":1,\"workspace\":null}",
            "{\"version\":1,\"displays\":[{\"id\":\"main\",\"workspace\":null}]}",
            "{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":1}}}}}",
        };
        for (size_t i = 0u; i < sizeof(bad_cases) / sizeof(bad_cases[0]); i++) {
            const char *raw = bad_cases[i];
            if (sm_workspace_notification_user_info((const uint8_t *)raw, strlen(raw)) != nil) {
                return 4 + (int32_t)i;
            }
        }
        const uint8_t bad_utf8[] = { '{', '"', 'a', '"', ':', '"', 0xffu, '"', '}' };
        if (sm_workspace_notification_user_info(bad_utf8, sizeof(bad_utf8)) != nil) {
            return 12;
        }

        /* 3. Exact Blood-encoded full payload round-trips through binary plist and JSON. */
        NSDictionary *full = sm_workspace_notification_user_info(full_json, full_json_len);
        if (full == nil
            || ![full[@"version"] isEqual:@1]
            || ![full[@"reason"] isEqualToString:@"switch"]
            || ![full[@"workspace"] isEqualToString:@"2"]
            || ![full[@"display"] isEqualToString:@"main"]
            || ![full[@"previous_workspace"] isEqualToString:@"M"]
            || ![full[@"previous_display"] isEqualToString:@"secondary"]) {
            return 13;
        }
        NSArray *displays = full[@"displays"];
        if (![displays isKindOfClass:[NSArray class]] || displays.count != 2u
            || ![displays[0][@"id"] isEqualToString:@"main"]
            || ![displays[0][@"workspace"] isEqualToString:@"2"]
            || ![displays[1][@"id"] isEqualToString:@"secondary"]
            || ![displays[1][@"workspace"] isEqualToString:@"6"]) {
            return 14;
        }
        NSError *plist_err = nil;
        NSData *plist_data = [NSPropertyListSerialization
            dataWithPropertyList:full
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0
                           error:&plist_err];
        if (plist_data == nil || plist_err != nil) {
            return 15;
        }
        id plist_back = [NSPropertyListSerialization propertyListWithData:plist_data
                                                                  options:NSPropertyListImmutable
                                                                   format:NULL
                                                                    error:&plist_err];
        if (plist_err != nil || ![plist_back isEqual:full]) {
            return 16;
        }
        NSError *json_err = nil;
        if (![NSJSONSerialization isValidJSONObject:plist_back]
            || [NSJSONSerialization dataWithJSONObject:plist_back options:0 error:&json_err] == nil
            || json_err != nil) {
            return 17;
        }

        /* 4. Minimal Blood-encoded payload omits optional keys and serializes as binary plist. */
        NSDictionary *minimal = sm_workspace_notification_user_info(minimal_json, minimal_json_len);
        if (minimal == nil || minimal.count != 3u
            || minimal[@"workspace"] != nil
            || minimal[@"display"] != nil
            || minimal[@"previous_workspace"] != nil
            || minimal[@"previous_display"] != nil
            || ![minimal[@"reason"] isEqualToString:@"initial"]) {
            return 18;
        }
        if ([NSPropertyListSerialization dataWithPropertyList:minimal
                                                       format:NSPropertyListBinaryFormat_v1_0
                                                      options:0
                                                        error:NULL] == nil) {
            return 19;
        }

        /* 5. Entry point enforces main-thread and invalid-payload guards without posting. */
        if (sm_is_main_thread()
            && spaceman_mac_post_workspace_changed(NULL, 0u) != SM_ERR_INVALID) {
            return 20;
        }
        __block int32_t bg_rc = SM_OK;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            bg_rc = spaceman_mac_post_workspace_changed(NULL, 0u);
            dispatch_semaphore_signal(done);
        });
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (bg_rc != SM_ERR_MAIN_THREAD) {
            return 21;
        }
    }
    return 0;
}
