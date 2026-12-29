/* Display discovery (`NSScreen` + CoreGraphics), AppKit <-> CG coordinate flip,
 * mutex-guarded UUID <-> `CGDirectDisplayID` cache, menu-bar strips, and atomic
 * Space / gesture / Mission Control / app-unhide monotonic timestamps.
 *
 * Compiled with `-std=gnu11 -fobjc-arc -O2 -Wall -Wextra -Werror`.
 */
#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#import "internal.h"
#include "spaceman_mac_test.h"

#include <ColorSync/ColorSync.h>
#include <dispatch/dispatch.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>

/* ------------------------------------------------------------------------- */
/* Coordinate conversion                                                     */
/* ------------------------------------------------------------------------- */

SmRect sm_rect_from_cg(CGRect r) {
    SmRect out;
    out.x = sm_round_i32((double)r.origin.x);
    out.y = sm_round_i32((double)r.origin.y);
    out.width = sm_round_i32((double)r.size.width);
    out.height = sm_round_i32((double)r.size.height);
    return out;
}

CGRect sm_cg_from_rect(SmRect r) {
    return CGRectMake((CGFloat)r.x, (CGFloat)r.y, (CGFloat)r.width, (CGFloat)r.height);
}

SmRect sm_rect_from_appkit(CGRect appkit_rect, double primary_height) {
    SmRect out;
    out.x = sm_round_i32((double)appkit_rect.origin.x);
    out.y = sm_round_i32(
        primary_height - (double)appkit_rect.origin.y - (double)appkit_rect.size.height
    );
    out.width = sm_round_i32((double)appkit_rect.size.width);
    out.height = sm_round_i32((double)appkit_rect.size.height);
    return out;
}

CGRect sm_appkit_from_rect(SmRect cg_rect, double primary_height) {
    return CGRectMake(
        (CGFloat)cg_rect.x,
        (CGFloat)(primary_height - (double)cg_rect.y - (double)cg_rect.height),
        (CGFloat)cg_rect.width,
        (CGFloat)cg_rect.height
    );
}

static NSScreen *sm_find_origin_screen(NSArray<NSScreen *> *screens) {
    for (NSScreen *screen in screens) {
        NSRect frame = screen.frame;
        if (frame.origin.x == 0.0 && frame.origin.y == 0.0) {
            return screen;
        }
    }
    return nil;
}

static bool sm_find_primary_height(NSArray<NSScreen *> *screens, double *out_height) {
    NSScreen *primary = sm_find_origin_screen(screens);
    if (primary == nil) {
        return false;
    }
    *out_height = (double)primary.frame.size.height;
    return true;
}

NSScreen *sm_primary_screen(void) {
    if (!sm_is_main_thread()) {
        return nil;
    }
    (void)[NSApplication sharedApplication];
    NSArray<NSScreen *> *screens = NSScreen.screens;
    NSScreen *primary = sm_find_origin_screen(screens);
    return primary != nil ? primary : screens.firstObject;
}

double sm_primary_screen_height(void) {
    if (sm_is_main_thread()) {
        @autoreleasepool {
            /* Initialize NSApplication before reading NSScreen (#357). */
            (void)[NSApplication sharedApplication];
            double height = 0.0;
            if (sm_find_primary_height(NSScreen.screens, &height)) {
                return height;
            }
        }
    }
    return (double)CGDisplayBounds(CGMainDisplayID()).size.height;
}

/* ------------------------------------------------------------------------- */
/* CoreGraphics online displays & UUID resolution                            */
/* ------------------------------------------------------------------------- */

static bool sm_online_displays(CGDirectDisplayID **out_ids, uint32_t *out_count) {
    *out_ids = NULL;
    *out_count = 0;

    uint32_t count = 0;
    if (CGGetOnlineDisplayList(0, NULL, &count) != kCGErrorSuccess) {
        return false;
    }
    if (count == 0) {
        return true;
    }
    uint32_t cap = (count <= UINT32_MAX - 4u) ? (count + 4u) : count;
    CGDirectDisplayID *ids = (CGDirectDisplayID *)calloc((size_t)cap, sizeof(CGDirectDisplayID));
    if (ids == NULL) {
        return false;
    }
    uint32_t filled = 0;
    if (CGGetOnlineDisplayList(cap, ids, &filled) != kCGErrorSuccess) {
        free(ids);
        return false;
    }
    if (filled > cap) {
        filled = cap;
    }
    *out_ids = ids;
    *out_count = filled;
    return true;
}

static bool sm_screen_display_id(NSScreen *screen, CGDirectDisplayID *out_id) {
    id raw = screen.deviceDescription[@"NSScreenNumber"];
    if (![raw isKindOfClass:[NSNumber class]]) {
        return false;
    }
    *out_id = (CGDirectDisplayID)[(NSNumber *)raw unsignedIntValue];
    return true;
}

static void sm_format_display_uuid(CGDirectDisplayID display_id, char *buf, size_t buf_cap) {
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID((uint32_t)display_id);
    if (uuid != NULL) {
        CFStringRef str = CFUUIDCreateString(kCFAllocatorDefault, uuid);
        CFRelease(uuid);
        if (str != NULL) {
            Boolean ok = CFStringGetCString(str, buf, (CFIndex)buf_cap, kCFStringEncodingUTF8);
            CFRelease(str);
            if (ok && buf[0] != '\0') {
                return;
            }
        }
    }
    (void)snprintf(buf, buf_cap, "%u", (unsigned int)display_id);
}

typedef struct SmDisplayUuidEntry {
    char uuid[128];
    CGDirectDisplayID id;
} SmDisplayUuidEntry;

static pthread_mutex_t g_uuid_mutex = PTHREAD_MUTEX_INITIALIZER;
static SmDisplayUuidEntry *g_uuid_entries = NULL;
static size_t g_uuid_count = 0;

static void sm_uuid_cache_replace(SmDisplayUuidEntry *entries, size_t count) {
    pthread_mutex_lock(&g_uuid_mutex);
    free(g_uuid_entries);
    g_uuid_entries = entries;
    g_uuid_count = count;
    pthread_mutex_unlock(&g_uuid_mutex);
}

void sm_displays_invalidate_uuid_cache(void) {
    sm_uuid_cache_replace(NULL, 0);
}

static void sm_install_screen_change_observer(void);

static bool sm_uuid_cache_lookup_locked(
    const uint8_t *uuid, size_t uuid_len, CGDirectDisplayID *out_id
) {
    for (size_t i = 0; i < g_uuid_count; i++) {
        size_t entry_len = strlen(g_uuid_entries[i].uuid);
        if (entry_len == uuid_len && memcmp(g_uuid_entries[i].uuid, uuid, uuid_len) == 0) {
            *out_id = g_uuid_entries[i].id;
            return true;
        }
    }
    return false;
}

static void sm_uuid_cache_refresh_from_cg(void) {
    CGDirectDisplayID *ids = NULL;
    uint32_t count = 0;
    if (!sm_online_displays(&ids, &count)) {
        return;
    }
    SmDisplayUuidEntry *entries = NULL;
    if (count > 0) {
        entries = (SmDisplayUuidEntry *)calloc((size_t)count, sizeof(SmDisplayUuidEntry));
        if (entries == NULL) {
            free(ids);
            sm_uuid_cache_replace(NULL, 0);
            return;
        }
        for (uint32_t i = 0; i < count; i++) {
            entries[i].id = ids[i];
            sm_format_display_uuid(ids[i], entries[i].uuid, sizeof(entries[i].uuid));
        }
    }
    free(ids);
    sm_uuid_cache_replace(entries, (size_t)count);
}

bool sm_display_id_for_uuid(const uint8_t *uuid, size_t uuid_len, CGDirectDisplayID *out_id) {
    if (uuid == NULL || uuid_len == 0 || out_id == NULL) {
        return false;
    }
    pthread_mutex_lock(&g_uuid_mutex);
    bool hit = sm_uuid_cache_lookup_locked(uuid, uuid_len, out_id);
    pthread_mutex_unlock(&g_uuid_mutex);
    if (hit) {
        return true;
    }

    sm_uuid_cache_refresh_from_cg();

    pthread_mutex_lock(&g_uuid_mutex);
    hit = sm_uuid_cache_lookup_locked(uuid, uuid_len, out_id);
    pthread_mutex_unlock(&g_uuid_mutex);
    return hit;
}

NSScreen *sm_screen_for_display_id(CGDirectDisplayID display_id) {
    if (!sm_is_main_thread()) {
        return nil;
    }
    (void)[NSApplication sharedApplication];
    for (NSScreen *screen in NSScreen.screens) {
        CGDirectDisplayID candidate = 0;
        if (sm_screen_display_id(screen, &candidate) && candidate == display_id) {
            return screen;
        }
    }
    return nil;
}

NSScreen *sm_screen_for_uuid(const uint8_t *uuid, size_t uuid_len) {
    if (!sm_is_main_thread() || uuid == NULL || uuid_len == 0) {
        return nil;
    }
    sm_install_screen_change_observer();
    CGDirectDisplayID display_id = 0;
    if (!sm_display_id_for_uuid(uuid, uuid_len, &display_id)) {
        return nil;
    }
    NSScreen *screen = sm_screen_for_display_id(display_id);
    if (screen != nil) {
        return screen;
    }
    sm_displays_invalidate_uuid_cache();
    if (!sm_display_id_for_uuid(uuid, uuid_len, &display_id)) {
        return nil;
    }
    return sm_screen_for_display_id(display_id);
}

static bool sm_menu_bar_strip(SmRect full, SmRect visible, SmRect *out_strip) {
    int32_t height = visible.y - full.y;
    if (height <= 0) {
        return false;
    }
    *out_strip = (SmRect){ full.x, full.y, full.width, height };
    return true;
}

NSArray<NSValue *> *sm_menu_bar_strips(void) {
    if (!sm_is_main_thread()) {
        return @[];
    }
    (void)[NSApplication sharedApplication];
    NSArray<NSScreen *> *screens = NSScreen.screens;
    double primary_height = 0.0;
    if (!sm_find_primary_height(screens, &primary_height)) {
        return @[];
    }
    NSMutableArray<NSValue *> *strips = [NSMutableArray arrayWithCapacity:screens.count];
    for (NSScreen *screen in screens) {
        SmRect full = sm_rect_from_appkit(screen.frame, primary_height);
        SmRect visible = sm_rect_from_appkit(screen.visibleFrame, primary_height);
        SmRect strip;
        if (sm_menu_bar_strip(full, visible, &strip)) {
            [strips addObject:[NSValue valueWithRect:sm_cg_from_rect(strip)]];
        }
    }
    return strips;
}

/* ------------------------------------------------------------------------- */
/* Display-change observer & `SM_WIRE_DISPLAYS` snapshot                     */
/* ------------------------------------------------------------------------- */

static id<NSObject> g_screen_params_observer = nil;

static void sm_install_screen_change_observer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_screen_params_observer = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationDidChangeScreenParametersNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        sm_displays_invalidate_uuid_cache();
                        sm_sticky_set(SM_STICKY_DISPLAYS_CHANGED);
                    }];
    });
}

int32_t spaceman_mac_displays_snapshot(uint8_t *out, uint64_t out_cap, uint64_t *out_len) {
    if (out_len != NULL) {
        *out_len = 0;
    }
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    @autoreleasepool {
        /* Without an initialized NSApplication (e.g. standalone `spaceman displays`),
         * AppKit reports `screensHaveSeparateSpaces == NO` and includes secondary
         * displays' menu bars inside `NSScreen.visibleFrame` (#357). */
        (void)[NSApplication sharedApplication];
        sm_install_screen_change_observer();

        NSArray<NSScreen *> *screens = NSScreen.screens;
        NSUInteger count = screens.count;
        if (count == 0 || count > UINT32_MAX) {
            if (count == 0) {
                sm_uuid_cache_replace(NULL, 0);
            }
            return SM_ERR_UNAVAILABLE;
        }
        double primary_height = 0.0;
        if (!sm_find_primary_height(screens, &primary_height)) {
            return SM_ERR_UNAVAILABLE;
        }

        SmDisplayUuidEntry *entries = (SmDisplayUuidEntry *)calloc(
            (size_t)count, sizeof(SmDisplayUuidEntry)
        );
        SmBuf *b = sm_pending_begin(false);
        sm_buf_put_header(b, (uint16_t)SM_WIRE_DISPLAYS);
        sm_buf_put_u32(b, (uint32_t)count);

        for (NSUInteger i = 0; i < count; i++) {
            NSScreen *screen = screens[i];
            NSRect frame = screen.frame;
            CGDirectDisplayID cg_id = 0;
            if (!sm_screen_display_id(screen, &cg_id)) {
                free(entries);
                sm_buf_reset(b, false);
                return SM_ERR_UNAVAILABLE;
            }
            uint8_t is_main = (frame.origin.x == 0.0 && frame.origin.y == 0.0) ? 1u : 0u;
            uint8_t is_builtin = (CGDisplayIsBuiltin(cg_id) != 0) ? 1u : 0u;
            SmRect visible = sm_rect_from_appkit(screen.visibleFrame, primary_height);
            SmRect full = sm_rect_from_appkit(frame, primary_height);

            char uuid[128] = { 0 };
            sm_format_display_uuid(cg_id, uuid, sizeof(uuid));
            if (entries != NULL) {
                entries[i].id = cg_id;
                memcpy(entries[i].uuid, uuid, sizeof(uuid));
            }

            const char *name = screen.localizedName.UTF8String;
            if (name == NULL) {
                name = "";
            }

            sm_buf_put_u32(b, (uint32_t)cg_id);
            sm_buf_put_u8(b, is_main);
            sm_buf_put_u8(b, is_builtin);
            sm_buf_put_u16(b, 0u);
            sm_buf_put_rect(b, visible);
            sm_buf_put_rect(b, full);
            sm_buf_put_cstr(b, uuid);
            sm_buf_put_cstr(b, name);
        }

        if (entries != NULL) {
            sm_uuid_cache_replace(entries, (size_t)count);
        } else {
            sm_uuid_cache_replace(NULL, 0);
        }
        return sm_pending_finish(b, out, out_cap, out_len);
    }
}

static bool sm_all_displays_asleep(
    bool has_online,
    const CGDirectDisplayID *ids,
    uint32_t count,
    bool (*is_asleep)(CGDirectDisplayID display_id, void *context),
    void *context
) {
    if (!has_online) {
        /* Fail awake so fallback refreshes are not suppressed (#739). */
        return false;
    }
    for (uint32_t i = 0; i < count; i++) {
        if (!is_asleep(ids[i], context)) {
            return false;
        }
    }
    return true;
}

static bool sm_cg_display_is_asleep(CGDirectDisplayID display_id, void *context) {
    (void)context;
    return CGDisplayIsAsleep(display_id) != 0;
}

uint8_t spaceman_mac_displays_asleep(void) {
    CGDirectDisplayID *ids = NULL;
    uint32_t count = 0;
    bool has_online = sm_online_displays(&ids, &count);
    bool all_asleep = sm_all_displays_asleep(has_online, ids, count, sm_cg_display_is_asleep, NULL);
    free(ids);
    return all_asleep ? 1u : 0u;
}

int32_t spaceman_mac_display_topology(SmTopology *out) {
    if (out == NULL) {
        return SM_ERR_INVALID;
    }
    CGDirectDisplayID *ids = NULL;
    uint32_t count = 0;
    if (!sm_online_displays(&ids, &count) || count == 0) {
        free(ids);
        return SM_ERR_UNAVAILABLE;
    }
    uint32_t builtin = 0;
    uint32_t external = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayIsBuiltin(ids[i]) != 0) {
            builtin += 1u;
        } else {
            external += 1u;
        }
    }
    free(ids);
    out->builtin = builtin;
    out->external = external;
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Atomic Space / gesture / Mission Control / app-unhide timestamps          */
/* ------------------------------------------------------------------------- */

static _Atomic uint64_t g_space_changed_ns = 0;
static _Atomic uint64_t g_space_gesture_ns = 0;
static _Atomic uint64_t g_mission_control_ns = 0;
static _Atomic uint64_t g_app_unhidden_ns = 0;

void sm_note_active_space_changed(void) {
    atomic_store_explicit(&g_space_changed_ns, spaceman_mac_now_ns(), memory_order_release);
    sm_sticky_set(SM_STICKY_ACTIVE_SPACE_CHANGED);
}

void spaceman_mac_note_space_gesture(void) {
    atomic_store_explicit(&g_space_gesture_ns, spaceman_mac_now_ns(), memory_order_release);
    sm_sticky_set(SM_STICKY_ACTIVE_SPACE_CHANGED);
}

void sm_note_application_unhidden(void) {
    atomic_store_explicit(&g_app_unhidden_ns, spaceman_mac_now_ns(), memory_order_release);
}

void sm_note_mission_control(void) {
    atomic_store_explicit(&g_mission_control_ns, spaceman_mac_now_ns(), memory_order_release);
}

void spaceman_mac_space_times(SmSpaceTimes *out) {
    if (out == NULL) {
        return;
    }
    out->changed_ns = atomic_load_explicit(&g_space_changed_ns, memory_order_acquire);
    out->gesture_ns = atomic_load_explicit(&g_space_gesture_ns, memory_order_acquire);
    out->mission_control_ns = atomic_load_explicit(&g_mission_control_ns, memory_order_acquire);
    out->unhidden_ns = atomic_load_explicit(&g_app_unhidden_ns, memory_order_acquire);
    /* Sample `now_ns` last so `now_ns >= event_ns` for every loaded field. */
    out->now_ns = spaceman_mac_now_ns();
}

static bool sm_mock_display_is_asleep(CGDirectDisplayID display_id, void *raw) {
    const uint32_t *mask = (const uint32_t *)raw;
    if (display_id == 0u || display_id > 32u) {
        return false;
    }
    return ((*mask >> (display_id - 1u)) & 1u) != 0u;
}

SM_TEST_HOOK int32_t spaceman_mac_test_display_logic(
    uint8_t mode,
    const SmRect *a,
    const SmRect *b,
    double primary_height,
    uint32_t mask,
    SmRect *out_rect
) {
    if (a == NULL || b == NULL || out_rect == NULL) {
        return SM_ERR_INVALID;
    }
    if (mode == 0u) {
        *out_rect = sm_rect_from_appkit(sm_cg_from_rect(*a), primary_height);
        return 1;
    }
    if (mode == 1u) {
        return sm_menu_bar_strip(*a, *b, out_rect) ? 1 : 0;
    }
    if (mode == 2u) {
        if ((a->x != 0 && a->x != 1) || a->y < 0 || a->y > 32) {
            return SM_ERR_INVALID;
        }
        CGDirectDisplayID ids[32];
        uint32_t count = (uint32_t)a->y;
        for (uint32_t i = 0u; i < count; i++) {
            ids[i] = i + 1u;
        }
        return sm_all_displays_asleep(
            a->x != 0, ids, count, sm_mock_display_is_asleep, &mask) ? 1 : 0;
    }
    return SM_ERR_INVALID;
}
