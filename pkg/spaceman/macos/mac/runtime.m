/* AppKit lifecycle, main-loop pump, coalesced wakeup, 256 KiB framed event ring,
 * sticky atomic bitmask, TLS pending-reply slot (with `memset_s` wipe on exit),
 * stop-signal dispatch sources, rotating owner-only stderr log, and app launch.
 *
 * Compiled with `-std=gnu11 -fobjc-arc -O2 -Wall -Wextra -Werror`.
 */
#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#import "internal.h"
#include "spaceman_mac_test.h"
#include <Carbon/Carbon.h>

#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ------------------------------------------------------------------------- */
/* Constants                                                                 */
/* ------------------------------------------------------------------------- */

#define SM_RING_CAP              (256u * 1024u)
#define SM_RING_PRIORITY_RESERVE (32u * 1024u)
#define SM_RING_NORMAL_LIMIT     (SM_RING_CAP - SM_RING_PRIORITY_RESERVE)
#define SM_RING_SLOT_PREFIX      1u /* internal priority byte (0 or 1) */
#define SM_PUMP_MAX_EVENTS          64u
#define SM_PUMP_TIMER_DISTANT       1.0e9
/* Distinct from `SM_WAKE_EVENT_SUBTYPE` (0x534D) so timer wakes never touch `g_wake_pending`. */
#define SM_TIMER_WAKE_EVENT_SUBTYPE 0x5354 /* "ST" */
#define SM_PENDING_RETAIN_CAP    (256u * 1024u)

#define SM_LOG_LIMIT             (5ull * 1024ull * 1024ull)
#define SM_LOG_CHECK_EVERY       (64ull * 1024ull)
#define SM_LOG_STACK_BYTES       2048u
#define SM_LOG_MAX_BYTES         16384u

/* ------------------------------------------------------------------------- */
/* Main-thread guard, clock, sleep, and cancellation                         */
/* ------------------------------------------------------------------------- */

static _Atomic uint8_t g_cancelled = 0;
static _Atomic uint8_t g_stop_requested = 0;
static _Atomic bool g_app_ready = false;
static _Atomic bool g_wake_pending = false;
static _Atomic uint32_t g_sticky_bits = 0;
static _Atomic uint32_t g_own_key_window_id = 0;

uint32_t sm_own_key_window_id(void) {
    return atomic_load_explicit(&g_own_key_window_id, memory_order_acquire);
}

bool sm_is_main_thread(void) {
    return pthread_main_np() != 0;
}

uint64_t spaceman_mac_now_ns(void) {
    uint64_t ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    /* Reserve 0 to mean "never observed" in `SmSpaceTimes`. */
    return ns == 0 ? 1u : ns;
}

void spaceman_mac_sleep_ms(uint64_t ms) {
    if (ms == 0) {
        return;
    }
    uint64_t secs = ms / 1000ull;
    uint64_t rem_ms = ms % 1000ull;
    if (secs > (uint64_t)INT_MAX) {
        secs = (uint64_t)INT_MAX;
        rem_ms = 0;
    }
    struct timespec req;
    req.tv_sec = (time_t)secs;
    req.tv_nsec = (long)(rem_ms * 1000000ull);
    struct timespec rem;
    while (nanosleep(&req, &rem) != 0 && errno == EINTR) {
        req = rem;
    }
}

void spaceman_mac_cancel_set(uint8_t cancelled) {
    atomic_store_explicit(&g_cancelled, cancelled != 0 ? 1u : 0u, memory_order_release);
}

uint8_t spaceman_mac_cancel_get(void) {
    return atomic_load_explicit(&g_cancelled, memory_order_acquire);
}

/* ------------------------------------------------------------------------- */
/* Own-process identity                                                      */
/* ------------------------------------------------------------------------- */

bool sm_is_own_pid(int32_t pid) {
    return pid > 0 && pid == (int32_t)getpid();
}

static const char *sm_cached_main_bundle_id(void) {
    static dispatch_once_t once;
    static char *cached = NULL;
    dispatch_once(&once, ^{
        @autoreleasepool {
            /* `sm_enclosing_bundle_id` uses an independent `dispatch_once` that never
             * calls back into `sm_cached_main_bundle_id` or `sm_is_own_bundle_id`. */
            NSString *bid = sm_enclosing_bundle_id();
            const char *utf8 = bid.UTF8String;
            if (utf8 != NULL && utf8[0] != '\0') {
                cached = strdup(utf8);
            }
        }
    });
    return cached;
}

bool sm_is_own_bundle_id(const char *bundle_id) {
    if (bundle_id == NULL || bundle_id[0] == '\0') {
        return false;
    }
    if (strcmp(bundle_id, "anomaly.spaceman") == 0
        || strcmp(bundle_id, "anomaly.spaceman.blood-dev") == 0) {
        return true;
    }
    const char *main_id = sm_cached_main_bundle_id();
    return main_id != NULL && strcmp(bundle_id, main_id) == 0;
}

bool sm_is_valid_utf8(const uint8_t *bytes, size_t len) {
    if (bytes == NULL) {
        return len == 0;
    }
    size_t i = 0;
    while (i < len) {
        uint8_t b0 = bytes[i];
        if (b0 < 0x80u) {
            i += 1;
        } else if (b0 >= 0xC2u && b0 <= 0xDFu) {
            if (i + 1 >= len || (bytes[i + 1] & 0xC0u) != 0x80u) {
                return false;
            }
            i += 2;
        } else if (b0 >= 0xE0u && b0 <= 0xEFu) {
            if (i + 2 >= len) {
                return false;
            }
            uint8_t b1 = bytes[i + 1];
            uint8_t b2 = bytes[i + 2];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) {
                return false;
            }
            if ((b0 == 0xE0u && b1 < 0xA0u) || (b0 == 0xEDu && b1 >= 0xA0u)) {
                return false;
            }
            i += 3;
        } else if (b0 >= 0xF0u && b0 <= 0xF4u) {
            if (i + 3 >= len) {
                return false;
            }
            uint8_t b1 = bytes[i + 1];
            uint8_t b2 = bytes[i + 2];
            uint8_t b3 = bytes[i + 3];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) {
                return false;
            }
            if ((b0 == 0xF0u && b1 < 0x90u) || (b0 == 0xF4u && b1 >= 0x90u)) {
                return false;
            }
            i += 4;
        } else {
            return false;
        }
    }
    return true;
}

/* ------------------------------------------------------------------------- */
/* Per-thread pending-reply slot (`wire.h`)                                  */
/* ------------------------------------------------------------------------- */

typedef struct SmPendingSlot {
    SmBuf buf;
    bool pending;
} SmPendingSlot;

static pthread_once_t g_pending_once = PTHREAD_ONCE_INIT;
static pthread_key_t g_pending_key;
static bool g_pending_key_ok = false;
static _Thread_local SmBuf g_pending_oom_buf;

static void sm_pending_destroy(void *ptr) {
    SmPendingSlot *slot = (SmPendingSlot *)ptr;
    if (slot == NULL) {
        return;
    }
    sm_buf_free(&slot->buf);
    sm_mem_wipe(slot, sizeof(*slot));
    free(slot);
}

static void sm_pending_init_key(void) {
    g_pending_key_ok = (pthread_key_create(&g_pending_key, sm_pending_destroy) == 0);
}

static SmPendingSlot *sm_pending_slot_get(bool create) {
    pthread_once(&g_pending_once, sm_pending_init_key);
    if (!g_pending_key_ok) {
        return NULL;
    }
    SmPendingSlot *slot = (SmPendingSlot *)pthread_getspecific(g_pending_key);
    if (slot == NULL && create) {
        slot = (SmPendingSlot *)calloc(1, sizeof(SmPendingSlot));
        if (slot == NULL) {
            return NULL;
        }
        sm_buf_init(&slot->buf, false);
        slot->pending = false;
        if (pthread_setspecific(g_pending_key, slot) != 0) {
            free(slot);
            return NULL;
        }
    }
    return slot;
}

static void sm_pending_release_buf(SmBuf *b) {
    if (b->cap > SM_PENDING_RETAIN_CAP) {
        sm_buf_free(b);
        sm_buf_init(b, false);
    } else {
        sm_buf_reset(b, false);
    }
}

SmBuf *sm_pending_begin(bool sensitive) {
    SmPendingSlot *slot = sm_pending_slot_get(true);
    if (slot == NULL) {
        sm_buf_init(&g_pending_oom_buf, sensitive);
        g_pending_oom_buf.oom = true;
        return &g_pending_oom_buf;
    }
    slot->pending = false;
    if (slot->buf.cap > SM_PENDING_RETAIN_CAP) {
        sm_buf_free(&slot->buf);
        sm_buf_init(&slot->buf, sensitive);
    } else {
        sm_buf_reset(&slot->buf, sensitive);
    }
    return &slot->buf;
}

int32_t sm_pending_finish(SmBuf *b, uint8_t *out, uint64_t out_cap, uint64_t *out_len) {
    if (out_len != NULL) {
        *out_len = 0;
    }
    if (b == NULL || b == &g_pending_oom_buf || b->oom) {
        if (b != NULL && b != &g_pending_oom_buf) {
            SmPendingSlot *slot = sm_pending_slot_get(false);
            if (slot != NULL && &slot->buf == b) {
                slot->pending = false;
            }
            sm_pending_release_buf(b);
        }
        return SM_ERR_FAILED;
    }
    SmPendingSlot *slot = sm_pending_slot_get(false);
    if (out_len != NULL) {
        *out_len = (uint64_t)b->len;
    }
    if (b->len == 0) {
        if (slot != NULL && &slot->buf == b) {
            slot->pending = false;
        }
        sm_pending_release_buf(b);
        return SM_OK;
    }
    if ((uint64_t)b->len <= out_cap && out != NULL) {
        memcpy(out, b->data, b->len);
        if (slot != NULL && &slot->buf == b) {
            slot->pending = false;
        }
        sm_pending_release_buf(b);
        return SM_OK;
    }
    if (slot != NULL && &slot->buf == b) {
        slot->pending = true;
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    sm_pending_release_buf(b);
    return SM_ERR_FAILED;
}

int32_t sm_pending_return_bytes(
    const void *src, size_t len, bool sensitive,
    uint8_t *out, uint64_t out_cap, uint64_t *out_len
) {
    SmBuf *b = sm_pending_begin(sensitive);
    if (out_len != NULL) {
        *out_len = 0;
    }
    if (len == 0) {
        sm_buf_reset(b, false);
        return SM_OK;
    }
    if (src == NULL) {
        sm_buf_reset(b, false);
        return SM_ERR_INVALID;
    }
    if ((uint64_t)len <= out_cap && out != NULL) {
        memcpy(out, src, len);
        if (out_len != NULL) {
            *out_len = (uint64_t)len;
        }
        sm_buf_reset(b, false);
        return SM_OK;
    }
    sm_buf_put_bytes(b, src, len);
    return sm_pending_finish(b, out, out_cap, out_len);
}

int32_t spaceman_mac_copy_pending(uint8_t *out, uint64_t out_cap) {
    SmPendingSlot *slot = sm_pending_slot_get(false);
    if (slot == NULL || !slot->pending || slot->buf.oom) {
        return SM_ERR_NOT_FOUND;
    }
    size_t len = slot->buf.len;
    if (len > 0 && (out == NULL || out_cap < (uint64_t)len)) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (len > 0) {
        memcpy(out, slot->buf.data, len);
    }
    slot->pending = false;
    sm_pending_release_buf(&slot->buf);
    return SM_OK;
}

void spaceman_mac_discard_pending(void) {
    SmPendingSlot *slot = sm_pending_slot_get(false);
    if (slot == NULL) {
        return;
    }
    slot->pending = false;
    sm_pending_release_buf(&slot->buf);
}

/* ------------------------------------------------------------------------- */
/* Coalesced main-loop wakeup & sticky bitmask                               */
/* ------------------------------------------------------------------------- */

/* Only quit/termination sticky bits interrupt an idle pump immediately; AX, display, frontmost,
 * and Space sticky bits coalesce onto the 25 ms tick, matching the oracle's NSTimer loop. */
#define SM_STICKY_URGENT_MASK (SM_STICKY_TERMINATE | SM_STICKY_SIGNAL_QUIT | SM_STICKY_POWER_OFF)

/* Main-thread only. Posts an application-defined wake event when `NSApp` is ready. */
static bool sm_post_app_event(short subtype) {
    if (!atomic_load_explicit(&g_app_ready, memory_order_acquire)) {
        return false;
    }
    NSEvent *event = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSZeroPoint
                                   modifierFlags:0
                                       timestamp:0.0
                                    windowNumber:0
                                         context:nil
                                         subtype:subtype
                                           data1:0
                                           data2:0];
    if (event == nil) {
        return false;
    }
    [NSApp postEvent:event atStart:NO];
    return true;
}

void sm_wake_main(void) {
    if (atomic_exchange_explicit(&g_wake_pending, true, memory_order_acq_rel)) {
        return;
    }
    CFRunLoopWakeUp(CFRunLoopGetMain());
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (!atomic_load_explicit(&g_app_ready, memory_order_acquire)) {
                (void)atomic_exchange_explicit(&g_wake_pending, false, memory_order_acq_rel);
                return;
            }
            if (!atomic_load_explicit(&g_wake_pending, memory_order_acquire)) {
                return;
            }
            if (!sm_post_app_event((short)SM_WAKE_EVENT_SUBTYPE)) {
                (void)atomic_exchange_explicit(&g_wake_pending, false, memory_order_acq_rel);
            }
        }
    });
}

void spaceman_mac_wake_main(void) {
    sm_wake_main();
}

void sm_sticky_set(uint32_t bits) {
    if (bits == 0) {
        return;
    }
    atomic_fetch_or_explicit(&g_sticky_bits, bits, memory_order_acq_rel);
    if ((bits & SM_STICKY_URGENT_MASK) != 0) {
        sm_wake_main();
    }
}

/* ------------------------------------------------------------------------- */
/* 256 KiB mutex-protected framed byte event ring                            */
/* ------------------------------------------------------------------------- */

static pthread_mutex_t g_ring_mutex = PTHREAD_MUTEX_INITIALIZER;
static uint8_t g_ring_data[SM_RING_CAP];
static uint8_t g_ring_scratch[SM_RING_CAP];
static size_t g_ring_head = 0;
static size_t g_ring_used = 0;
static uint32_t g_ring_dropped = 0;

static void sm_ring_inc_dropped(void) {
    if (g_ring_dropped < UINT32_MAX) {
        g_ring_dropped += 1u;
    }
}

static void sm_ring_read_at(size_t offset, uint8_t *dst, size_t n) {
    size_t pos = (g_ring_head + offset) % SM_RING_CAP;
    size_t first = SM_RING_CAP - pos;
    if (first >= n) {
        memcpy(dst, g_ring_data + pos, n);
    } else {
        memcpy(dst, g_ring_data + pos, first);
        memcpy(dst + first, g_ring_data, n - first);
    }
}

static void sm_ring_write_tail(const uint8_t *src, size_t n) {
    size_t pos = (g_ring_head + g_ring_used) % SM_RING_CAP;
    size_t first = SM_RING_CAP - pos;
    if (first >= n) {
        memcpy(g_ring_data + pos, src, n);
    } else {
        memcpy(g_ring_data + pos, src, first);
        memcpy(g_ring_data, src + first, n - first);
    }
    g_ring_used += n;
}

static uint32_t sm_decode_u32_le(const uint8_t *p) {
    return (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
}

/* Evicts oldest non-priority records until at least `need` bytes are freed
 * (or no non-priority records remain). Caller holds `g_ring_mutex`. */
static void sm_ring_evict_non_priority(size_t need) {
    size_t freed = 0;
    const size_t meta_len = SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE;

    /* Fast path: drop contiguous non-priority records from the head. */
    while (freed < need && g_ring_used >= meta_len) {
        uint8_t meta[SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE];
        sm_ring_read_at(0, meta, meta_len);
        if (meta[0] != 0) {
            break;
        }
        uint32_t payload_len = sm_decode_u32_le(meta + SM_RING_SLOT_PREFIX + 4u);
        size_t slot_len = meta_len + (size_t)payload_len;
        if (slot_len > g_ring_used) {
            g_ring_head = 0;
            g_ring_used = 0;
            return;
        }
        g_ring_head = (g_ring_head + slot_len) % SM_RING_CAP;
        g_ring_used -= slot_len;
        freed += slot_len;
        sm_ring_inc_dropped();
    }

    if (freed >= need || g_ring_used < meta_len) {
        return;
    }

    /* Slow path: compact in FIFO order while skipping oldest non-priority records. */
    size_t src_off = 0;
    size_t dst_off = 0;
    bool evicted_any = false;
    while (src_off + meta_len <= g_ring_used) {
        uint8_t meta[SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE];
        sm_ring_read_at(src_off, meta, meta_len);
        uint32_t payload_len = sm_decode_u32_le(meta + SM_RING_SLOT_PREFIX + 4u);
        size_t slot_len = meta_len + (size_t)payload_len;
        if (src_off + slot_len > g_ring_used) {
            break;
        }
        if (meta[0] == 0 && freed < need) {
            freed += slot_len;
            evicted_any = true;
            sm_ring_inc_dropped();
        } else {
            sm_ring_read_at(src_off, g_ring_scratch + dst_off, slot_len);
            dst_off += slot_len;
        }
        src_off += slot_len;
    }
    if (evicted_any) {
        if (dst_off > 0) {
            memcpy(g_ring_data, g_ring_scratch, dst_off);
        }
        g_ring_head = 0;
        g_ring_used = dst_off;
    }
}

/* Caller holds `g_ring_mutex` and has already validated `len <= SM_EVENT_MAX_PAYLOAD`
 * and `(len == 0 || payload != NULL)`. Does not wake the main loop. */
static bool sm_event_push_locked(
    uint16_t kind, uint16_t flags, const void *payload, uint32_t len, bool priority
) {
    const size_t meta_len = SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE;
    const size_t slot_len = meta_len + (size_t)len;
    const size_t limit = priority ? SM_RING_CAP : SM_RING_NORMAL_LIMIT;

    uint8_t meta[SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE];
    meta[0] = priority ? 1u : 0u;
    meta[1] = (uint8_t)(kind & 0xffu);
    meta[2] = (uint8_t)((kind >> 8) & 0xffu);
    meta[3] = (uint8_t)(flags & 0xffu);
    meta[4] = (uint8_t)((flags >> 8) & 0xffu);
    meta[5] = (uint8_t)(len & 0xffu);
    meta[6] = (uint8_t)((len >> 8) & 0xffu);
    meta[7] = (uint8_t)((len >> 16) & 0xffu);
    meta[8] = (uint8_t)((len >> 24) & 0xffu);

    if (g_ring_used + slot_len > limit) {
        size_t need = (g_ring_used + slot_len) - limit;
        sm_ring_evict_non_priority(need);
    }
    if (g_ring_used + slot_len > limit) {
        sm_ring_inc_dropped();
        return false;
    }
    sm_ring_write_tail(meta, meta_len);
    if (len > 0) {
        sm_ring_write_tail((const uint8_t *)payload, (size_t)len);
    }
    return true;
}

/* Caller holds `g_ring_mutex`. Rejects NULL non-empty payloads without counting a drop,
 * increments `g_ring_dropped` (and sets `*out_oversized`) when `len > SM_EVENT_MAX_PAYLOAD`,
 * and otherwise delegates to `sm_event_push_locked`. Does not log or wake the main loop. */
static bool sm_event_push_checked_locked(
    uint16_t kind, uint16_t flags, const void *payload, uint32_t len, bool priority,
    bool *out_oversized
) {
    if (out_oversized != NULL) {
        *out_oversized = false;
    }
    if (len > 0 && payload == NULL) {
        return false;
    }
    if (len > SM_EVENT_MAX_PAYLOAD) {
        sm_ring_inc_dropped();
        if (out_oversized != NULL) {
            *out_oversized = true;
        }
        return false;
    }
    return sm_event_push_locked(kind, flags, payload, len, priority);
}

bool sm_event_push(
    uint16_t kind, uint16_t flags, const void *payload, uint32_t len, bool priority
) {
    if (len > 0 && payload == NULL) {
        return false;
    }

    bool oversized = false;
    pthread_mutex_lock(&g_ring_mutex);
    bool pushed = sm_event_push_checked_locked(kind, flags, payload, len, priority, &oversized);
    pthread_mutex_unlock(&g_ring_mutex);
    if (oversized) {
        sm_log("spaceman: dropped oversized event kind=%u bytes=%u", (unsigned)kind, (unsigned)len);
        return false;
    }
    if (!pushed) {
        return false;
    }

    sm_wake_main();
    return true;
}

uint8_t spaceman_mac_poll_sticky_if_empty(SmPollHeader *header) {
    if (header == NULL) {
        return 0u;
    }
    if (!sm_is_main_thread()) {
        header->sticky_bits = 0u;
        header->dropped = 0u;
        header->written = 0ull;
        return 0u;
    }
    pthread_mutex_lock(&g_ring_mutex);
    if (g_ring_used > 0) {
        header->sticky_bits = 0u;
        header->dropped = 0u;
        header->written = (uint64_t)g_ring_used;
        pthread_mutex_unlock(&g_ring_mutex);
        return 0u;
    }
    uint32_t sticky = atomic_exchange_explicit(&g_sticky_bits, 0u, memory_order_acq_rel);
    uint32_t dropped = g_ring_dropped;
    g_ring_dropped = 0;
    pthread_mutex_unlock(&g_ring_mutex);

    header->sticky_bits = sticky;
    header->dropped = dropped;
    header->written = 0ull;
    return 1u;
}

int32_t spaceman_mac_poll_events(SmPollHeader *header, uint8_t *out, uint64_t out_cap) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (header == NULL) {
        return SM_ERR_INVALID;
    }
    uint32_t sticky = atomic_exchange_explicit(&g_sticky_bits, 0u, memory_order_acq_rel);
    const size_t meta_len = SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE;

    pthread_mutex_lock(&g_ring_mutex);
    uint32_t dropped = g_ring_dropped;
    g_ring_dropped = 0;

    uint64_t written = 0;
    while (g_ring_used >= meta_len && out != NULL) {
        uint8_t meta[SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE];
        sm_ring_read_at(0, meta, meta_len);
        uint32_t payload_len = sm_decode_u32_le(meta + SM_RING_SLOT_PREFIX + 4u);
        size_t frame_len = SM_EVENT_HEADER_SIZE + (size_t)payload_len;
        size_t slot_len = SM_RING_SLOT_PREFIX + frame_len;
        if (slot_len > g_ring_used) {
            g_ring_head = 0;
            g_ring_used = 0;
            break;
        }
        if ((uint64_t)frame_len > out_cap - written) {
            break;
        }
        sm_ring_read_at(SM_RING_SLOT_PREFIX, out + written, frame_len);
        written += (uint64_t)frame_len;
        g_ring_head = (g_ring_head + slot_len) % SM_RING_CAP;
        g_ring_used -= slot_len;
    }
    bool more_pending = (g_ring_used > 0);
    pthread_mutex_unlock(&g_ring_mutex);

    if (more_pending) {
        sm_wake_main();
    }

    header->sticky_bits = sticky;
    header->dropped = dropped;
    header->written = written;
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Rotating owner-only stderr log (`agent.log`) & `sm_log`                   */
/* ------------------------------------------------------------------------- */

static pthread_mutex_t g_log_mutex = PTHREAD_MUTEX_INITIALIZER;
static char *g_log_path = NULL;
static int g_log_fd = -1;
static bool g_log_tty = false;
static uint64_t g_log_unchecked = 0;

static bool sm_log_move_aside(const char *path) {
    size_t len = strlen(path);
    const char *suffix = ".prev";
    size_t suffix_len = strlen(suffix);
    char *prev = (char *)malloc(len + suffix_len + 1u);
    if (prev == NULL) {
        return false;
    }
    memcpy(prev, path, len);
    memcpy(prev + len, suffix, suffix_len + 1u);
    bool ok = (rename(path, prev) == 0);
    if (ok) {
        (void)chmod(prev, 0600);
    }
    free(prev);
    return ok;
}

static int sm_log_open(const char *path) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (fd >= 0) {
        (void)fchmod(fd, 0600);
    }
    return fd;
}

static void sm_log_write_all(int fd, const char *bytes, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, bytes + off, len - off);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

int32_t spaceman_mac_redirect_stderr(const uint8_t *path, uint64_t path_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (path == NULL || path_len == 0 || path_len > PATH_MAX * 4u) {
        return SM_ERR_INVALID;
    }
    if (memchr(path, '\0', (size_t)path_len) != NULL) {
        return SM_ERR_INVALID;
    }
    if (isatty(STDERR_FILENO) != 0) {
        pthread_mutex_lock(&g_log_mutex);
        g_log_tty = true;
        pthread_mutex_unlock(&g_log_mutex);
        return SM_OK;
    }
    char *cpath = (char *)malloc((size_t)path_len + 1u);
    if (cpath == NULL) {
        return SM_ERR_FAILED;
    }
    memcpy(cpath, path, (size_t)path_len);
    cpath[path_len] = '\0';

    @autoreleasepool {
        NSString *ns_path = [[NSString alloc] initWithBytes:path
                                                     length:(NSUInteger)path_len
                                                   encoding:NSUTF8StringEncoding];
        if (ns_path != nil) {
            NSString *parent = [ns_path stringByDeletingLastPathComponent];
            if (parent.length > 0) {
                (void)[[NSFileManager defaultManager] createDirectoryAtPath:parent
                                                withIntermediateDirectories:YES
                                                                 attributes:nil
                                                                      error:nil];
            }
        }
    }

    pthread_mutex_lock(&g_log_mutex);
    struct stat st;
    if (stat(cpath, &st) == 0 && st.st_size > 0 && (uint64_t)st.st_size > SM_LOG_LIMIT) {
        (void)sm_log_move_aside(cpath);
    }
    int fd = sm_log_open(cpath);
    if (fd < 0) {
        pthread_mutex_unlock(&g_log_mutex);
        free(cpath);
        return SM_ERR_FAILED;
    }
    if (dup2(fd, STDERR_FILENO) < 0) {
        if (fd != STDERR_FILENO) {
            (void)close(fd);
        }
        pthread_mutex_unlock(&g_log_mutex);
        free(cpath);
        return SM_ERR_FAILED;
    }
    if (g_log_fd >= 0 && g_log_fd != STDERR_FILENO) {
        (void)close(g_log_fd);
    }
    free(g_log_path);
    g_log_fd = fd;
    g_log_path = cpath;
    g_log_tty = false;
    g_log_unchecked = 0;
    pthread_mutex_unlock(&g_log_mutex);
    return SM_OK;
}

typedef struct SmLogState {
    const char *path;
    int fd;
    int sink_fd;
    uint64_t unchecked;
    uint64_t limit;
    uint64_t check_every;
} SmLogState;

static void sm_log_write_state(SmLogState *state, const char *bytes, size_t len) {
    sm_log_write_all(state->sink_fd, bytes, len);
    if (state->fd < 0 || state->path == NULL) {
        return;
    }
    if (UINT64_MAX - state->unchecked < (uint64_t)len) {
        state->unchecked = UINT64_MAX;
    } else {
        state->unchecked += (uint64_t)len;
    }
    if (state->unchecked < state->check_every) {
        return;
    }
    state->unchecked = 0;
    struct stat st;
    if (fstat(state->fd, &st) != 0
        || st.st_size <= 0
        || (uint64_t)st.st_size <= state->limit) {
        return;
    }
    struct stat path_st;
    bool path_exists = (stat(state->path, &path_st) == 0);
    bool same_inode = path_exists && path_st.st_dev == st.st_dev && path_st.st_ino == st.st_ino;
    bool ready_for_fresh = !same_inode || sm_log_move_aside(state->path);
    int fresh = ready_for_fresh ? sm_log_open(state->path) : -1;
    if (ready_for_fresh && fresh >= 0 && dup2(fresh, state->sink_fd) >= 0) {
        if (state->fd != state->sink_fd) {
            (void)close(state->fd);
        }
        state->fd = fresh;
    } else {
        if (fresh >= 0 && fresh != state->sink_fd) {
            (void)close(fresh);
        }
        if (!ready_for_fresh || (uint64_t)st.st_size - state->limit > state->limit) {
            /* Truncate in place when rename failed (still `state->path`), or once a moved-aside
             * `agent.log.prev` exceeds `2 * state->limit` so a transient reopen failure keeps
             * `agent.log.prev` while a sustained failure cannot grow without bound. */
            (void)ftruncate(state->fd, 0);
        }
    }
}

static void sm_log_write_locked(const char *bytes, size_t len) {
    SmLogState state = {
        .path = g_log_path,
        .fd = g_log_fd,
        .sink_fd = STDERR_FILENO,
        .unchecked = g_log_unchecked,
        .limit = SM_LOG_LIMIT,
        .check_every = SM_LOG_CHECK_EVERY,
    };
    sm_log_write_state(&state, bytes, len);
    g_log_fd = state.fd;
    g_log_unchecked = state.unchecked;
}

uint8_t spaceman_mac_log_write(const uint8_t *bytes, uint64_t len) {
    pthread_mutex_lock(&g_log_mutex);
    if (g_log_fd < 0 && !g_log_tty) {
        pthread_mutex_unlock(&g_log_mutex);
        return 0u;
    }
    if (bytes != NULL && len > 0) {
        sm_log_write_locked((const char *)bytes, (size_t)len);
    }
    pthread_mutex_unlock(&g_log_mutex);
    return 1u;
}

void spaceman_mac_log_stamped(const uint8_t *bytes, uint64_t len) {
    if (bytes == NULL || len == 0) {
        return;
    }
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) {
        tv.tv_sec = 0;
        tv.tv_usec = 0;
    }
    long long secs = tv.tv_sec >= 0 ? (long long)tv.tv_sec : 0;
    int millis = tv.tv_usec >= 0 ? (int)(tv.tv_usec / 1000) : 0;
    char buf[SM_LOG_STACK_BYTES];
    int prefix_len = snprintf(buf, sizeof(buf), "[%lld.%03d] ", secs, millis);
    if (prefix_len < 0 || (size_t)prefix_len >= sizeof(buf)) {
        return;
    }
    pthread_mutex_lock(&g_log_mutex);
    if (g_log_fd >= 0 || g_log_tty) {
        if (len <= sizeof(buf) - (size_t)prefix_len) {
            memcpy(buf + (size_t)prefix_len, bytes, (size_t)len);
            sm_log_write_locked(buf, (size_t)prefix_len + (size_t)len);
        } else {
            sm_log_write_locked(buf, (size_t)prefix_len);
            sm_log_write_locked((const char *)bytes, (size_t)len);
        }
    }
    pthread_mutex_unlock(&g_log_mutex);
}

void sm_log(const char *fmt, ...) {
    if (fmt == NULL) {
        return;
    }
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) {
        tv.tv_sec = 0;
        tv.tv_usec = 0;
    }
    long long secs = tv.tv_sec >= 0 ? (long long)tv.tv_sec : 0;
    int millis = tv.tv_usec >= 0 ? (int)(tv.tv_usec / 1000) : 0;

    char stack_buf[SM_LOG_STACK_BYTES];
    int prefix_len = snprintf(stack_buf, sizeof(stack_buf), "[%lld.%03d] ", secs, millis);
    if (prefix_len < 0 || (size_t)prefix_len >= sizeof(stack_buf) - 2u) {
        return;
    }

    va_list args;
    va_start(args, fmt);
    va_list args_copy;
    va_copy(args_copy, args);
    int msg_len = vsnprintf(
        stack_buf + prefix_len,
        sizeof(stack_buf) - (size_t)prefix_len - 1u,
        fmt,
        args
    );
    va_end(args);

    if (msg_len < 0) {
        va_end(args_copy);
        return;
    }

    char *line = stack_buf;
    char *heap_buf = NULL;
    size_t total = (size_t)prefix_len + (size_t)msg_len;
    if (total + 1u >= sizeof(stack_buf)) {
        size_t cap = total + 2u;
        if (cap > SM_LOG_MAX_BYTES) {
            cap = SM_LOG_MAX_BYTES;
        }
        heap_buf = (char *)malloc(cap);
        if (heap_buf != NULL) {
            memcpy(heap_buf, stack_buf, (size_t)prefix_len);
            int wrote = vsnprintf(
                heap_buf + prefix_len,
                cap - (size_t)prefix_len - 1u,
                fmt,
                args_copy
            );
            if (wrote < 0) {
                free(heap_buf);
                va_end(args_copy);
                return;
            }
            size_t body = (size_t)wrote;
            size_t max_body = cap - (size_t)prefix_len - 2u;
            if (body > max_body) {
                body = max_body;
            }
            total = (size_t)prefix_len + body;
            line = heap_buf;
        } else {
            total = sizeof(stack_buf) - 2u;
        }
    }
    va_end(args_copy);

    if (total == 0 || line[total - 1u] != '\n') {
        line[total++] = '\n';
    }
    line[total] = '\0';

    pthread_mutex_lock(&g_log_mutex);
    sm_log_write_locked(line, total);
    pthread_mutex_unlock(&g_log_mutex);

    free(heap_buf);
}

/* ------------------------------------------------------------------------- */
/* Stop signals (`SIGINT` / `SIGTERM`)                                       */
/* ------------------------------------------------------------------------- */

static dispatch_source_t g_sigint_source = nil;
static dispatch_source_t g_sigterm_source = nil;
static dispatch_source_t g_sighup_source = nil;

static void sm_cancel_open_menus_on_main(void) {
    if (!atomic_load_explicit(&g_app_ready, memory_order_acquire)) {
        return;
    }
    if (sm_is_main_thread()) {
        sm_status_item_cancel_tracking();
        sm_hud_cancel_menu_tracking();
        sm_settings_cancel_tracking();
        return;
    }
    CFRunLoopRef main_rl = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main_rl, kCFRunLoopCommonModes, ^{
        @autoreleasepool {
            sm_status_item_cancel_tracking();
            sm_hud_cancel_menu_tracking();
            sm_settings_cancel_tracking();
        }
    });
    CFRunLoopWakeUp(main_rl);
}

void spaceman_mac_cancel_open_menus(void) {
    sm_cancel_open_menus_on_main();
}

static dispatch_source_t sm_make_stop_signal_source(int sig) {
    /* Run on a global concurrent queue so CLI callers polling `stop_requested`
     * without pumping the main run loop still observe SIGINT/SIGTERM/SIGHUP immediately. */
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_source_t source = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, queue
    );
    if (source == nil) {
        return nil;
    }
    dispatch_source_set_event_handler(source, ^{
        atomic_store_explicit(&g_stop_requested, 1u, memory_order_release);
        sm_cancel_open_menus_on_main();
        sm_sticky_set(SM_STICKY_SIGNAL_QUIT);
    });
    (void)signal(sig, SIG_IGN);
    dispatch_resume(source);
    return source;
}

void spaceman_mac_install_stop_signals(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_sigint_source = sm_make_stop_signal_source(SIGINT);
        g_sigterm_source = sm_make_stop_signal_source(SIGTERM);
        g_sighup_source = sm_make_stop_signal_source(SIGHUP);
    });
}

uint8_t spaceman_mac_stop_requested(void) {
    return atomic_load_explicit(&g_stop_requested, memory_order_acquire);
}

/* ------------------------------------------------------------------------- */
/* `SpacemanAppDelegate` & termination gate (no swizzling)                   */
/* ------------------------------------------------------------------------- */

typedef enum SmTermGate {
    SM_TERM_IDLE = 0,
    SM_TERM_PENDING = 1,
    SM_TERM_ALLOWED = 2,
} SmTermGate;

static SmTermGate g_term_gate = SM_TERM_IDLE;
static NSAppleEventManagerSuspensionID g_quit_suspensions[8];
static size_t g_quit_suspension_count = 0;

static bool sm_term_gate_request(SmTermGate *gate) {
    if (*gate == SM_TERM_IDLE) {
        *gate = SM_TERM_PENDING;
        return true;
    }
    return false;
}

static void sm_term_gate_reply(SmTermGate *gate, bool allow) {
    if (allow) {
        *gate = SM_TERM_ALLOWED;
    } else if (*gate == SM_TERM_PENDING) {
        *gate = SM_TERM_IDLE;
    }
}

static bool sm_term_gate_cancel(SmTermGate *gate) {
    if (*gate == SM_TERM_PENDING) {
        *gate = SM_TERM_IDLE;
        return true;
    }
    return false;
}

static void sm_request_terminate_on_main(void) {
    sm_status_item_cancel_tracking();
    sm_hud_cancel_menu_tracking();
    sm_settings_cancel_tracking();
    if (sm_term_gate_request(&g_term_gate)) {
        sm_sticky_set(SM_STICKY_TERMINATE);
    }
}

static void sm_resume_quit_apple_events(bool allow) {
    NSAppleEventManager *mgr = [NSAppleEventManager sharedAppleEventManager];
    size_t count = g_quit_suspension_count;
    g_quit_suspension_count = 0;
    for (size_t i = 0; i < count; i++) {
        NSAppleEventManagerSuspensionID sid = g_quit_suspensions[i];
        g_quit_suspensions[i] = NULL;
        if (sid == NULL) {
            continue;
        }
        if (!allow) {
            NSAppleEventDescriptor *reply = [mgr replyAppleEventForSuspensionID:sid];
            NSAppleEventDescriptor *code =
                [NSAppleEventDescriptor descriptorWithInt32:(SInt32)userCanceledErr];
            [reply setParamDescriptor:code forKeyword:keyErrorNumber];
        }
        [mgr resumeWithSuspensionID:sid];
    }
}

@interface SpacemanAppDelegate : NSObject <NSApplicationDelegate>
- (void)handleQuitAppleEvent:(NSAppleEventDescriptor *)event
              withReplyEvent:(NSAppleEventDescriptor *)replyEvent;
@end

@implementation SpacemanAppDelegate

/* Suspend `kAEQuitApplication` (Dock Quit, Cmd+Tab+Q, AppleScript, logout)
 * instead of letting AppKit enter `-[NSApplication terminate:]` with
 * `NSTerminateLater`, whose nested `NSModalPanelRunLoopMode` loop would
 * deadlock the zero-callback Blood pull loop before `spaceman_mac_pump` can
 * return. `spaceman_mac_terminate_reply` / `_cancel` resumes the reply. */
- (void)handleQuitAppleEvent:(NSAppleEventDescriptor *)event
              withReplyEvent:(NSAppleEventDescriptor *)replyEvent {
    (void)event;
    if (g_term_gate == SM_TERM_ALLOWED) {
        return;
    }
    if (g_quit_suspension_count < (sizeof(g_quit_suspensions) / sizeof(g_quit_suspensions[0]))) {
        NSAppleEventManagerSuspensionID sid =
            [[NSAppleEventManager sharedAppleEventManager] suspendCurrentAppleEvent];
        if (sid != NULL) {
            g_quit_suspensions[g_quit_suspension_count++] = sid;
        }
    } else if (replyEvent != nil) {
        NSAppleEventDescriptor *code =
            [NSAppleEventDescriptor descriptorWithInt32:(SInt32)userCanceledErr];
        [replyEvent setParamDescriptor:code forKeyword:keyErrorNumber];
    }
    sm_request_terminate_on_main();
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    if (g_term_gate == SM_TERM_ALLOWED) {
        return NSTerminateNow;
    }
    /* Return `NSTerminateCancel` (never `NSTerminateLater`) so a direct
     * `-[NSApplication terminate:]` call unwinds back to `spaceman_mac_pump`
     * and Blood restores parked windows before exiting. */
    sm_request_terminate_on_main();
    return NSTerminateCancel;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    uint8_t payload[2] = { (uint8_t)SM_STATUS_CMD_OPEN_SETTINGS, (uint8_t)SM_WORKSPACE_NONE };
    (void)sm_event_push(SM_EVENT_STATUS_ACTION, 0, payload, sizeof(payload), true);
    return YES;
}

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    (void)application;
    @autoreleasepool {
        for (NSURL *url in urls) {
            NSString *raw = url.absoluteString;
            if (raw == nil) {
                continue;
            }
            const char *utf8 = raw.UTF8String;
            if (utf8 == NULL) {
                continue;
            }
            size_t len = strlen(utf8);
            if (len > SM_EVENT_MAX_PAYLOAD - 4u) {
                pthread_mutex_lock(&g_ring_mutex);
                sm_ring_inc_dropped();
                pthread_mutex_unlock(&g_ring_mutex);
                sm_log("spaceman: dropped oversized open-url event bytes=%zu", len);
                continue;
            }
            uint8_t payload[SM_EVENT_MAX_PAYLOAD];
            uint32_t ulen = (uint32_t)len;
            payload[0] = (uint8_t)(ulen & 0xffu);
            payload[1] = (uint8_t)((ulen >> 8) & 0xffu);
            payload[2] = (uint8_t)((ulen >> 16) & 0xffu);
            payload[3] = (uint8_t)((ulen >> 24) & 0xffu);
            if (len > 0) {
                memcpy(payload + 4u, utf8, len);
            }
            (void)sm_event_push(SM_EVENT_OPEN_URL, 0, payload, 4u + ulen, true);
        }
    }
}

@end

static SpacemanAppDelegate *g_app_delegate = nil;
static id g_key_win_become_observer = nil;
static id g_key_win_resign_observer = nil;
static id g_key_win_close_observer = nil;

static void sm_clear_own_key_window(NSNotification *note) {
    id obj = note.object;
    if (![obj isKindOfClass:[NSWindow class]]) {
        return;
    }
    NSInteger num = ((NSWindow *)obj).windowNumber;
    if (num <= 0 || num > (NSInteger)UINT32_MAX) {
        return;
    }
    uint32_t expected = (uint32_t)num;
    (void)atomic_compare_exchange_strong_explicit(
        &g_own_key_window_id, &expected, 0u, memory_order_acq_rel, memory_order_relaxed
    );
}

int32_t spaceman_mac_app_init(void) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (atomic_load_explicit(&g_app_ready, memory_order_acquire)) {
        return SM_OK;
    }
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        /* Set Accessory policy before `finishLaunching` so the Dock never flashes. */
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_app_delegate = [[SpacemanAppDelegate alloc] init];
        [app setDelegate:g_app_delegate];
        g_term_gate = SM_TERM_IDLE;
        (void)sm_cached_main_bundle_id();
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        g_key_win_become_observer = [nc addObserverForName:NSWindowDidBecomeKeyNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(NSNotification *note) {
            id obj = note.object;
            if (![obj isKindOfClass:[NSWindow class]]) {
                return;
            }
            NSInteger num = ((NSWindow *)obj).windowNumber;
            if (num > 0 && num <= (NSInteger)UINT32_MAX) {
                atomic_store_explicit(&g_own_key_window_id, (uint32_t)num, memory_order_release);
            }
        }];
        g_key_win_resign_observer = [nc addObserverForName:NSWindowDidResignKeyNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(NSNotification *note) {
            sm_clear_own_key_window(note);
        }];
        g_key_win_close_observer = [nc addObserverForName:NSWindowWillCloseNotification
                                                   object:nil
                                                    queue:nil
                                               usingBlock:^(NSNotification *note) {
            sm_clear_own_key_window(note);
        }];
        atomic_store_explicit(&g_app_ready, true, memory_order_release);
        spaceman_mac_install_stop_signals();
        [app finishLaunching];
        /* Install after `finishLaunching` so we replace AppKit's default quit handler. */
        [[NSAppleEventManager sharedAppleEventManager]
            setEventHandler:g_app_delegate
                andSelector:@selector(handleQuitAppleEvent:withReplyEvent:)
              forEventClass:kCoreEventClass
                 andEventID:kAEQuitApplication];
    }
    return SM_OK;
}

void spaceman_mac_app_set_dock_icon(uint8_t visible) {
    if (!sm_is_main_thread()) {
        return;
    }
    @autoreleasepool {
        NSApplicationActivationPolicy policy = (visible != 0)
            ? NSApplicationActivationPolicyRegular
            : NSApplicationActivationPolicyAccessory;
        [[NSApplication sharedApplication] setActivationPolicy:policy];
    }
}

/* Returns true when `event` was a pure pump-timer wake. */
static bool sm_dispatch_app_event(NSEvent *event) {
    if (event.type == NSEventTypeApplicationDefined) {
        if (event.subtype == (short)SM_TIMER_WAKE_EVENT_SUBTYPE) {
            return true;
        }
        if (event.subtype == (short)SM_WAKE_EVENT_SUBTYPE) {
            (void)atomic_exchange_explicit(&g_wake_pending, false, memory_order_acq_rel);
            return false;
        }
    }
    [NSApp sendEvent:event];
    [NSApp updateWindows];
    return false;
}

/* `CFRunLoopStop` does not exit `nextEventMatchingMask:untilDate:`, so coalescing via
 * `g_pump_timer` must post a synthetic `NSEvent` (converted to a `CGEvent` and routed through
 * HIToolbox). At 40 Hz with 5-12 ms awake tolerance that costs ~40% more CPU and more interrupt
 * wakeups than passing `untilDate` directly; reserve `g_pump_timer` for coarse sleep/lock pacing
 * (e.g. 100 ms tolerance at 250 ms). */
#define SM_PUMP_TIMER_MIN_TOLERANCE_MS 50u

static CFRunLoopTimerRef g_pump_timer = NULL;
static bool g_pump_timer_fired = false;
/* Matches `CFRunLoopTimerCreate`'s initial 0.0 tolerance; only used when `g_pump_timer` is armed. */
static uint32_t g_pump_timer_tolerance_ms = 0u;

static void sm_pump_timer_fired(CFRunLoopTimerRef timer, void *info) {
    (void)timer;
    (void)info;
    if (sm_is_main_thread()) {
        g_pump_timer_fired = true;
        @autoreleasepool {
            if (!sm_post_app_event((short)SM_TIMER_WAKE_EVENT_SUBTYPE)) {
                CFRunLoopStop(CFRunLoopGetMain());
            }
        }
        return;
    }
    sm_wake_main();
}

typedef enum SmPumpWait {
    SM_PUMP_WAIT_IMMEDIATE = 0,
    SM_PUMP_WAIT_DIRECT = 1,
    SM_PUMP_WAIT_COALESCED = 2,
} SmPumpWait;

static SmPumpWait sm_pump_wait_mode(
    bool was_woken,
    uint32_t timeout_ms,
    uint32_t tolerance_ms,
    uint32_t sticky
) {
    if (was_woken || timeout_ms == 0 || (sticky & SM_STICKY_URGENT_MASK) != 0) {
        return SM_PUMP_WAIT_IMMEDIATE;
    }
    if (tolerance_ms >= SM_PUMP_TIMER_MIN_TOLERANCE_MS) {
        return SM_PUMP_WAIT_COALESCED;
    }
    return SM_PUMP_WAIT_DIRECT;
}

int32_t spaceman_mac_pump(uint32_t timeout_ms, uint32_t tolerance_ms) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (!atomic_load_explicit(&g_app_ready, memory_order_acquire)) {
        return SM_ERR_UNAVAILABLE;
    }
    @autoreleasepool {
        bool was_woken = atomic_exchange_explicit(&g_wake_pending, false, memory_order_acq_rel);
        uint32_t sticky = atomic_load_explicit(&g_sticky_bits, memory_order_acquire);
        SmPumpWait wait_mode = sm_pump_wait_mode(was_woken, timeout_ms, tolerance_ms, sticky);
        bool armed_timer = false;
        NSDate *until = nil;
        if (wait_mode == SM_PUMP_WAIT_IMMEDIATE) {
            until = [NSDate distantPast];
        } else if (wait_mode == SM_PUMP_WAIT_COALESCED) {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (g_pump_timer == NULL) {
                g_pump_timer = CFRunLoopTimerCreate(
                    kCFAllocatorDefault,
                    now + SM_PUMP_TIMER_DISTANT,
                    SM_PUMP_TIMER_DISTANT,
                    0,
                    0,
                    sm_pump_timer_fired,
                    NULL
                );
                if (g_pump_timer != NULL) {
                    CFRunLoopAddTimer(CFRunLoopGetMain(), g_pump_timer, kCFRunLoopDefaultMode);
                    g_pump_timer_tolerance_ms = 0u;
                }
            }
            if (g_pump_timer != NULL) {
                if (tolerance_ms != g_pump_timer_tolerance_ms) {
                    CFRunLoopTimerSetTolerance(
                        g_pump_timer, (CFTimeInterval)tolerance_ms / 1000.0
                    );
                    g_pump_timer_tolerance_ms = tolerance_ms;
                }
                g_pump_timer_fired = false;
                CFRunLoopTimerSetNextFireDate(
                    g_pump_timer, now + (CFTimeInterval)timeout_ms / 1000.0
                );
                armed_timer = true;
                until = [NSDate distantFuture];
            } else {
                until = [NSDate dateWithTimeIntervalSinceNow:
                    ((double)timeout_ms + (double)tolerance_ms) / 1000.0];
            }
        } else {
            until = [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)timeout_ms / 1000.0];
        }
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                            untilDate:until
                                               inMode:NSDefaultRunLoopMode
                                              dequeue:YES];
        if (armed_timer && !g_pump_timer_fired) {
            CFRunLoopTimerSetNextFireDate(
                g_pump_timer, CFAbsoluteTimeGetCurrent() + SM_PUMP_TIMER_DISTANT
            );
        }
        if (event != nil) {
            bool is_timer_wake = sm_dispatch_app_event(event);
            if (!is_timer_wake) {
                NSDate *past = [NSDate distantPast];
                for (uint32_t drained = 1u; drained < SM_PUMP_MAX_EVENTS; drained++) {
                    @autoreleasepool {
                        NSEvent *next = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                           untilDate:past
                                                              inMode:NSDefaultRunLoopMode
                                                             dequeue:YES];
                        if (next == nil) {
                            break;
                        }
                        (void)sm_dispatch_app_event(next);
                    }
                }
            }
        }
        /* The caller polls all event queues and ready flags immediately on return, so consume any
         * wake that arrived during this pump (acq_rel synchronizes with `sm_wake_main`) instead of
         * causing a redundant 0 ms pump on the next iteration. */
        (void)atomic_exchange_explicit(&g_wake_pending, false, memory_order_acq_rel);
    }
    return SM_OK;
}

void spaceman_mac_terminate_allow_next(void) {
    if (!sm_is_main_thread()) {
        return;
    }
    g_term_gate = SM_TERM_ALLOWED;
    @autoreleasepool {
        sm_resume_quit_apple_events(true);
    }
}

void spaceman_mac_terminate_reply(uint8_t should_terminate) {
    if (!sm_is_main_thread()) {
        return;
    }
    @autoreleasepool {
        bool allow = (should_terminate != 0);
        sm_term_gate_reply(&g_term_gate, allow);
        sm_resume_quit_apple_events(allow);
    }
}

void spaceman_mac_terminate_cancel(void) {
    if (!sm_is_main_thread()) {
        return;
    }
    if (sm_term_gate_cancel(&g_term_gate)) {
        @autoreleasepool {
            sm_resume_quit_apple_events(false);
        }
    }
}

void spaceman_mac_force_exit(int32_t code) {
    _exit((int)code);
}

uint8_t spaceman_mac_process_alive(uint32_t pid) {
    if (pid == 0u || pid > (uint32_t)INT32_MAX) {
        return 0u;
    }
    return kill((pid_t)pid, 0) == 0 ? 1u : 0u;
}

/* ------------------------------------------------------------------------- */
/* Bundle info, URL/file opening, Reduce Motion, and application launch      */
/* ------------------------------------------------------------------------- */

/* Resolve the enclosing .app bundle from the realpath of the running executable
 * so symlinked binaries (for example a CLI symlinked onto PATH) still report
 * their enclosing bundle's identifier, path, and Info.plist keys. */
static NSBundle *sm_enclosing_bundle(void) {
    char stack_buf[PATH_MAX];
    uint32_t size = (uint32_t)sizeof(stack_buf);
    char *raw = stack_buf;
    char *heap_buf = NULL;
    if (_NSGetExecutablePath(raw, &size) != 0) {
        heap_buf = malloc((size_t)size);
        if (heap_buf == NULL || _NSGetExecutablePath(heap_buf, &size) != 0) {
            free(heap_buf);
            return NSBundle.mainBundle;
        }
        raw = heap_buf;
    }
    char resolved[PATH_MAX];
    char *ok = realpath(raw, resolved);
    free(heap_buf);
    if (ok != NULL) {
        NSString *exe = [NSFileManager.defaultManager stringWithFileSystemRepresentation:resolved
                                                                                 length:strlen(resolved)];
        NSString *macosDir = exe.stringByDeletingLastPathComponent;
        NSString *contentsDir = macosDir.stringByDeletingLastPathComponent;
        if ([macosDir.lastPathComponent isEqualToString:@"MacOS"]
            && [contentsDir.lastPathComponent isEqualToString:@"Contents"]) {
            NSString *appRoot = contentsDir.stringByDeletingLastPathComponent;
            NSBundle *bundle = [NSBundle bundleWithPath:appRoot];
            if (bundle != nil && bundle.bundleIdentifier.length > 0) {
                return bundle;
            }
        }
    }
    return NSBundle.mainBundle;
}

NSString *sm_enclosing_bundle_id(void) {
    static dispatch_once_t once;
    static NSString *cached = nil;
    dispatch_once(&once, ^{
        @autoreleasepool {
            NSString *bid = sm_enclosing_bundle().bundleIdentifier;
            if (bid.length > 0) {
                cached = [bid copy];
            }
        }
    });
    return cached;
}

int32_t spaceman_mac_bundle_id(uint8_t *out, uint64_t out_cap, uint64_t *out_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_len != NULL) {
        *out_len = 0;
    }
    @autoreleasepool {
        NSString *bid = sm_enclosing_bundle().bundleIdentifier;
        const char *utf8 = bid.UTF8String;
        if (utf8 == NULL || utf8[0] == '\0') {
            return SM_ERR_NOT_FOUND;
        }
        return sm_pending_return_bytes(utf8, strlen(utf8), false, out, out_cap, out_len);
    }
}

int32_t spaceman_mac_bundle_path(uint8_t *out, uint64_t out_cap, uint64_t *out_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_len != NULL) {
        *out_len = 0;
    }
    @autoreleasepool {
        NSBundle *bundle = sm_enclosing_bundle();
        NSString *bid = bundle.bundleIdentifier;
        if (bid == nil || bid.length == 0) {
            return SM_ERR_NOT_FOUND;
        }
        const char *utf8 = bundle.bundlePath.UTF8String;
        if (utf8 == NULL || utf8[0] == '\0') {
            return SM_ERR_NOT_FOUND;
        }
        return sm_pending_return_bytes(utf8, strlen(utf8), false, out, out_cap, out_len);
    }
}

int32_t spaceman_mac_bundle_info_string(
    const uint8_t *key, uint64_t key_len,
    uint8_t *out, uint64_t out_cap, uint64_t *out_len
) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_len != NULL) {
        *out_len = 0;
    }
    if (key == NULL || key_len == 0 || memchr(key, '\0', (size_t)key_len) != NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSString *nsKey = [[NSString alloc] initWithBytes:key
                                                   length:(NSUInteger)key_len
                                                 encoding:NSUTF8StringEncoding];
        if (nsKey == nil || nsKey.length == 0) {
            return SM_ERR_INVALID;
        }
        id val = sm_enclosing_bundle().infoDictionary[nsKey];
        if (![val isKindOfClass:[NSString class]]) {
            return SM_ERR_NOT_FOUND;
        }
        const char *utf8 = ((NSString *)val).UTF8String;
        if (utf8 == NULL || utf8[0] == '\0') {
            return SM_ERR_NOT_FOUND;
        }
        return sm_pending_return_bytes(utf8, strlen(utf8), false, out, out_cap, out_len);
    }
}

uint8_t spaceman_mac_path_writable(const uint8_t *path, uint64_t path_len) {
    if (!sm_is_main_thread()) {
        return 0u;
    }
    if (path == NULL || path_len == 0 || path_len >= (uint64_t)PATH_MAX) {
        return 0u;
    }
    if (memchr(path, '\0', (size_t)path_len) != NULL) {
        return 0u;
    }
    char buf[PATH_MAX];
    memcpy(buf, path, (size_t)path_len);
    buf[path_len] = '\0';
    return access(buf, W_OK) == 0 ? 1u : 0u;
}

static uint32_t sm_clamp_os_version_part(NSInteger value) {
    if (value <= 0) {
        return 0u;
    }
    if ((uint64_t)value > (uint64_t)UINT32_MAX) {
        return UINT32_MAX;
    }
    return (uint32_t)value;
}

void spaceman_mac_os_version(SmOsVersion *out) {
    if (out == NULL) {
        return;
    }
    @autoreleasepool {
        NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
        out->major = sm_clamp_os_version_part(version.majorVersion);
        out->minor = sm_clamp_os_version_part(version.minorVersion);
        out->patch = sm_clamp_os_version_part(version.patchVersion);
    }
}

int32_t spaceman_mac_open_url(const uint8_t *url, uint64_t url_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (url == NULL || url_len == 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:url
                                                 length:(NSUInteger)url_len
                                               encoding:NSUTF8StringEncoding];
        if (str == nil || str.length == 0) {
            return SM_ERR_INVALID;
        }
        NSURL *parsed = [NSURL URLWithString:str];
        if (parsed == nil) {
            return SM_ERR_INVALID;
        }
        BOOL ok = [[NSWorkspace sharedWorkspace] openURL:parsed];
        return ok ? SM_OK : SM_ERR_FAILED;
    }
}

int32_t spaceman_mac_open_file(const uint8_t *path, uint64_t path_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (path == NULL || path_len == 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:path
                                                 length:(NSUInteger)path_len
                                               encoding:NSUTF8StringEncoding];
        if (str == nil || str.length == 0) {
            return SM_ERR_INVALID;
        }
        NSURL *file_url = [NSURL fileURLWithPath:str];
        if (file_url == nil) {
            return SM_ERR_INVALID;
        }
        BOOL ok = [[NSWorkspace sharedWorkspace] openURL:file_url];
        return ok ? SM_OK : SM_ERR_FAILED;
    }
}

int32_t spaceman_mac_reveal_file(const uint8_t *path, uint64_t path_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (path == NULL || path_len == 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:path
                                                 length:(NSUInteger)path_len
                                               encoding:NSUTF8StringEncoding];
        if (str == nil) {
            return SM_ERR_INVALID;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([fm fileExistsAtPath:str]) {
            NSURL *file_url = [NSURL fileURLWithPath:str];
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[file_url]];
            return SM_OK;
        }
        NSString *parent = [str stringByDeletingLastPathComponent];
        if (parent.length == 0 || ![fm fileExistsAtPath:parent]) {
            return SM_ERR_NOT_FOUND;
        }
        NSURL *dir_url = [NSURL fileURLWithPath:parent isDirectory:YES];
        BOOL ok = [[NSWorkspace sharedWorkspace] openURL:dir_url];
        return ok ? SM_OK : SM_ERR_FAILED;
    }
}

uint8_t spaceman_mac_reduce_motion(void) {
    if (!sm_is_main_thread()) {
        return 0u;
    }
    @autoreleasepool {
        return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? 1u : 0u;
    }
}

static bool sm_is_ascii_alnum(uint8_t c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
}

/* Matches oracle `config::validate_bundle_id`. */
bool sm_valid_bundle_id(const uint8_t *bytes, uint64_t len) {
    if (bytes == NULL || len == 0 || len > 255u) {
        return false;
    }
    size_t core_len = (size_t)len;
    if (bytes[core_len - 1u] == '/') {
        core_len -= 1u;
    }
    if (core_len == 0 || !sm_is_ascii_alnum(bytes[0])) {
        return false;
    }
    bool saw_dot = false;
    size_t seg_len = 0;
    for (size_t i = 0; i < core_len; i++) {
        uint8_t c = bytes[i];
        if (c == '.') {
            if (seg_len == 0) {
                return false;
            }
            saw_dot = true;
            seg_len = 0;
        } else if (sm_is_ascii_alnum(c) || c == '-' || c == '_') {
            seg_len += 1u;
        } else {
            return false;
        }
    }
    return saw_dot && seg_len > 0;
}

uint8_t spaceman_mac_launch_application(const uint8_t *bundle_id, uint64_t bundle_id_len) {
    if (!sm_valid_bundle_id(bundle_id, bundle_id_len)) {
        return 0u;
    }
    char bid[256];
    memcpy(bid, bundle_id, (size_t)bundle_id_len);
    bid[bundle_id_len] = '\0';

    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        return 0u;
    }
    int fa_rc = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (fa_rc == 0) {
        fa_rc = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    }
    if (fa_rc == 0) {
        fa_rc = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    }
    if (fa_rc != 0) {
        (void)posix_spawn_file_actions_destroy(&actions);
        return 0u;
    }

    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) {
        (void)posix_spawn_file_actions_destroy(&actions);
        return 0u;
    }
    sigset_t sigdef;
    sigemptyset(&sigdef);
    sigaddset(&sigdef, SIGINT);
    sigaddset(&sigdef, SIGTERM);
    sigaddset(&sigdef, SIGHUP);
    sigaddset(&sigdef, SIGPIPE);
    short flags = (short)(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT);
    int attr_rc = posix_spawnattr_setsigdefault(&attr, &sigdef);
    if (attr_rc == 0) {
        attr_rc = posix_spawnattr_setflags(&attr, flags);
    }
    if (attr_rc != 0) {
        (void)posix_spawnattr_destroy(&attr);
        (void)posix_spawn_file_actions_destroy(&actions);
        return 0u;
    }

    char arg0[] = "/usr/bin/open";
    char arg1[] = "-b";
    char *argv[] = { arg0, arg1, bid, NULL };
    char **envp = *_NSGetEnviron();
    pid_t child = 0;
    int rc = posix_spawn(&child, "/usr/bin/open", &actions, &attr, argv, envp);
    (void)posix_spawnattr_destroy(&attr);
    (void)posix_spawn_file_actions_destroy(&actions);
    if (rc != 0 || child <= 0) {
        return 0u;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int status = 0;
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
        }
    });
    return 1u;
}

/* ------------------------------------------------------------------------- */
/* Test hooks (`runtime.m`)                                                  */
/* ------------------------------------------------------------------------- */

static bool sm_test_bytes_all_zero(const uint8_t *data, size_t len) {
    const volatile uint8_t *p = (const volatile uint8_t *)data;
    for (size_t i = 0; i < len; i++) {
        if (p[i] != 0u) {
            return false;
        }
    }
    return true;
}

static bool sm_test_ring_slot_matches(
    size_t offset, uint8_t expect_prio, uint16_t expect_kind, uint8_t expect_first_byte
) {
    const size_t meta_len = SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE;
    if (offset + meta_len + 1u > g_ring_used) {
        return false;
    }
    uint8_t head[SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE + 1u];
    sm_ring_read_at(offset, head, sizeof(head));
    uint16_t kind = (uint16_t)head[1] | (uint16_t)((uint16_t)head[2] << 8);
    return head[0] == expect_prio && kind == expect_kind && head[meta_len] == expect_first_byte;
}

SM_TEST_HOOK int32_t spaceman_mac_test_runtime_ring_and_pending(void) {
    const size_t meta_len = SM_RING_SLOT_PREFIX + SM_EVENT_HEADER_SIZE;
    const size_t slot_len = 4096u;
    const uint32_t payload_len = (uint32_t)(slot_len - meta_len);
    const size_t normal_slots = SM_RING_NORMAL_LIMIT / slot_len;
    const size_t reserve_slots = SM_RING_PRIORITY_RESERVE / slot_len;
    const size_t total_slots = SM_RING_CAP / slot_len;

    if (payload_len > SM_EVENT_MAX_PAYLOAD
        || normal_slots * slot_len != SM_RING_NORMAL_LIMIT
        || reserve_slots * slot_len != SM_RING_PRIORITY_RESERVE
        || total_slots != normal_slots + reserve_slots
        || reserve_slots != 8u) {
        return 1;
    }

    uint8_t *saved_data = (uint8_t *)malloc(SM_RING_CAP);
    uint8_t *fill = (uint8_t *)malloc((size_t)SM_EVENT_MAX_PAYLOAD + 1u);
    if (saved_data == NULL || fill == NULL) {
        free(saved_data);
        free(fill);
        return 2;
    }
    memset(fill, 0x5Au, (size_t)SM_EVENT_MAX_PAYLOAD + 1u);

    int32_t fail = 0;
    pthread_mutex_lock(&g_ring_mutex);
    size_t saved_head = g_ring_head;
    size_t saved_used = g_ring_used;
    uint32_t saved_dropped = g_ring_dropped;
    memcpy(saved_data, g_ring_data, SM_RING_CAP);

    /* A. Normal fill up to SM_RING_NORMAL_LIMIT + fast-path FIFO eviction. */
    g_ring_head = 0;
    g_ring_used = 0;
    g_ring_dropped = 0;
    for (size_t i = 0; i < normal_slots; i++) {
        fill[0] = (uint8_t)(i & 0xffu);
        if (!sm_event_push_locked((uint16_t)(100u + i), 0u, fill, payload_len, false)) {
            fail = 3;
            goto restore_ring;
        }
    }
    if (g_ring_used != SM_RING_NORMAL_LIMIT || g_ring_dropped != 0u) {
        fail = 4;
        goto restore_ring;
    }
    fill[0] = 0xEEu;
    if (!sm_event_push_locked(200u, 0u, fill, payload_len, false)
        || g_ring_used != SM_RING_NORMAL_LIMIT
        || g_ring_dropped != 1u
        || g_ring_head != slot_len
        || !sm_test_ring_slot_matches(0u, 0u, 101u, 1u)
        || !sm_test_ring_slot_matches((normal_slots - 1u) * slot_len, 0u, 200u, 0xEEu)) {
        fail = 5;
        goto restore_ring;
    }

    /* B. 32 KiB priority reserve accepts priority records without evicting normal ones,
     * and rejects normal records once priority records fill SM_RING_NORMAL_LIMIT. */
    for (size_t i = 0; i < reserve_slots; i++) {
        fill[0] = (uint8_t)(0x80u + i);
        if (!sm_event_push_locked((uint16_t)(300u + i), 0u, fill, payload_len, true)) {
            fail = 6;
            goto restore_ring;
        }
    }
    if (g_ring_used != SM_RING_CAP || g_ring_dropped != 1u) {
        fail = 7;
        goto restore_ring;
    }

    g_ring_head = 0;
    g_ring_used = 0;
    g_ring_dropped = 0;
    for (size_t i = 0; i < normal_slots; i++) {
        fill[0] = 0x11u;
        if (!sm_event_push_locked((uint16_t)(400u + i), 0u, fill, payload_len, true)) {
            fail = 8;
            goto restore_ring;
        }
    }
    if (sm_event_push_locked(500u, 0u, fill, payload_len, false)
        || g_ring_used != SM_RING_NORMAL_LIMIT
        || g_ring_dropped != 1u) {
        fail = 9;
        goto restore_ring;
    }
    for (size_t i = 0; i < reserve_slots; i++) {
        if (!sm_event_push_locked((uint16_t)(400u + normal_slots + i), 0u, fill, payload_len, true)) {
            fail = 10;
            goto restore_ring;
        }
    }
    if (sm_event_push_locked(501u, 0u, fill, payload_len, true)
        || g_ring_used != SM_RING_CAP
        || g_ring_dropped != 2u) {
        fail = 11;
        goto restore_ring;
    }

    /* C. Slow-path compaction with wrapped head: priority at head, two normal records behind. */
    g_ring_head = slot_len;
    g_ring_used = 0;
    g_ring_dropped = 0;
    fill[0] = 0xA1u;
    if (!sm_event_push_locked(600u, 0u, fill, payload_len, true)) {
        fail = 12;
        goto restore_ring;
    }
    fill[0] = 0xB1u;
    if (!sm_event_push_locked(601u, 0u, fill, payload_len, false)) {
        fail = 13;
        goto restore_ring;
    }
    fill[0] = 0xB2u;
    if (!sm_event_push_locked(602u, 0u, fill, payload_len, false)) {
        fail = 14;
        goto restore_ring;
    }
    for (size_t i = 0; i < total_slots - 3u; i++) {
        fill[0] = 0xC0u;
        if (!sm_event_push_locked((uint16_t)(603u + i), 0u, fill, payload_len, true)) {
            fail = 15;
            goto restore_ring;
        }
    }
    fill[0] = 0xD1u;
    if (!sm_event_push_locked(700u, 0u, fill, payload_len, true)
        || g_ring_dropped != 1u
        || g_ring_head != 0u
        || g_ring_used != SM_RING_CAP
        || !sm_test_ring_slot_matches(0u, 1u, 600u, 0xA1u)
        || !sm_test_ring_slot_matches(slot_len, 0u, 602u, 0xB2u)
        || !sm_test_ring_slot_matches(2u * slot_len, 1u, 603u, 0xC0u)
        || !sm_test_ring_slot_matches((total_slots - 1u) * slot_len, 1u, 700u, 0xD1u)) {
        fail = 16;
        goto restore_ring;
    }
    fill[0] = 0xD2u;
    if (!sm_event_push_locked(701u, 0u, fill, payload_len, true)
        || g_ring_dropped != 2u
        || g_ring_head != 0u
        || g_ring_used != SM_RING_CAP
        || !sm_test_ring_slot_matches(0u, 1u, 600u, 0xA1u)
        || !sm_test_ring_slot_matches(slot_len, 1u, 603u, 0xC0u)
        || !sm_test_ring_slot_matches((total_slots - 1u) * slot_len, 1u, 701u, 0xD2u)) {
        fail = 17;
        goto restore_ring;
    }

    /* D. Oversized event increments `g_ring_dropped`; NULL non-empty payload is rejected
     * without counting a drop (checked under `g_ring_mutex` so the ring stays isolated and
     * no stray line is written to stderr). */
    g_ring_head = 0;
    g_ring_used = 0;
    g_ring_dropped = 0;
    bool was_oversized = false;
    bool null_oversized = true;
    bool null_big_oversized = true;
    bool oversized_ok = sm_event_push_checked_locked(
        999u, 0u, fill, SM_EVENT_MAX_PAYLOAD + 1u, true, &was_oversized
    );
    bool null_ok = sm_event_push_checked_locked(998u, 0u, NULL, 16u, false, &null_oversized);
    bool null_big_ok = sm_event_push_checked_locked(
        997u, 0u, NULL, SM_EVENT_MAX_PAYLOAD + 1u, true, &null_big_oversized
    );
    if (oversized_ok || !was_oversized
        || null_ok || null_oversized
        || null_big_ok || null_big_oversized
        || g_ring_dropped != 1u || g_ring_used != 0u) {
        fail = 18;
    }

restore_ring:
    memcpy(g_ring_data, saved_data, SM_RING_CAP);
    g_ring_head = saved_head;
    g_ring_used = saved_used;
    g_ring_dropped = saved_dropped;
    pthread_mutex_unlock(&g_ring_mutex);
    free(saved_data);
    free(fill);
    if (fail != 0) {
        return fail;
    }

    /* E. TLS sensitive pending-buffer zeroing on copy, discard, overwrite, and direct fit. */
    uint8_t secret[64];
    for (size_t i = 0; i < sizeof(secret); i++) {
        secret[i] = (uint8_t)(0xA0u + (i & 0x3fu));
    }
    uint8_t small_out[8];
    uint8_t big_out[64];
    uint64_t out_len = 0;

    spaceman_mac_discard_pending();
    if (sm_pending_return_bytes(secret, sizeof(secret), true, small_out, sizeof(small_out), &out_len)
            != SM_ERR_BUFFER_TOO_SMALL
        || out_len != sizeof(secret)) {
        fail = 19;
        goto cleanup_pending;
    }
    SmPendingSlot *slot = sm_pending_slot_get(false);
    if (slot == NULL || !slot->pending || !slot->buf.sensitive
        || slot->buf.data == NULL || slot->buf.cap < sizeof(secret)
        || slot->buf.cap > SM_PENDING_RETAIN_CAP) {
        fail = 20;
        goto cleanup_pending;
    }
    const uint8_t *raw = slot->buf.data;
    size_t cap = slot->buf.cap;

    if (spaceman_mac_copy_pending(small_out, sizeof(small_out)) != SM_ERR_BUFFER_TOO_SMALL
        || !slot->pending) {
        fail = 21;
        goto cleanup_pending;
    }
    memset(big_out, 0, sizeof(big_out));
    if (spaceman_mac_copy_pending(big_out, sizeof(big_out)) != SM_OK
        || memcmp(big_out, secret, sizeof(secret)) != 0
        || slot->pending || slot->buf.sensitive || slot->buf.len != 0u
        || slot->buf.data != raw || slot->buf.cap != cap
        || !sm_test_bytes_all_zero(slot->buf.data, slot->buf.cap)) {
        fail = 22;
        goto cleanup_pending;
    }

    if (sm_pending_return_bytes(secret, sizeof(secret), true, NULL, 0u, &out_len)
            != SM_ERR_BUFFER_TOO_SMALL
        || out_len != sizeof(secret)) {
        fail = 23;
        goto cleanup_pending;
    }
    spaceman_mac_discard_pending();
    if (slot->pending || slot->buf.sensitive || slot->buf.len != 0u
        || slot->buf.data != raw || slot->buf.cap != cap
        || !sm_test_bytes_all_zero(slot->buf.data, slot->buf.cap)) {
        fail = 24;
        goto cleanup_pending;
    }

    if (sm_pending_return_bytes(secret, sizeof(secret), true, NULL, 0u, &out_len)
            != SM_ERR_BUFFER_TOO_SMALL) {
        fail = 25;
        goto cleanup_pending;
    }
    SmBuf *b = sm_pending_begin(false);
    if (b != &slot->buf || slot->pending || slot->buf.sensitive || slot->buf.len != 0u
        || slot->buf.data != raw || slot->buf.cap != cap
        || !sm_test_bytes_all_zero(slot->buf.data, slot->buf.cap)) {
        fail = 26;
        goto cleanup_pending;
    }

    b = sm_pending_begin(true);
    sm_buf_put_bytes(b, secret, sizeof(secret));
    memset(big_out, 0, sizeof(big_out));
    if (sm_pending_finish(b, big_out, sizeof(big_out), &out_len) != SM_OK
        || out_len != sizeof(secret)
        || memcmp(big_out, secret, sizeof(secret)) != 0
        || slot->pending || slot->buf.sensitive || slot->buf.len != 0u
        || slot->buf.data != raw || slot->buf.cap != cap
        || !sm_test_bytes_all_zero(slot->buf.data, slot->buf.cap)) {
        fail = 27;
        goto cleanup_pending;
    }

cleanup_pending:
    sm_mem_wipe(secret, sizeof(secret));
    sm_mem_wipe(big_out, sizeof(big_out));
    spaceman_mac_discard_pending();
    return fail;
}

SM_TEST_HOOK int32_t spaceman_mac_test_runtime_log_and_bundle(void) {
    /* 1. `sm_valid_bundle_id` valid, boundary, dot, control-char, and overlong cases. */
    static const char *const valid_ids[] = {
        "com.apple.Safari",
        "a.b",
        "A0.b-c_d.9",
        "com.example.app/",
    };
    for (size_t i = 0; i < sizeof(valid_ids) / sizeof(valid_ids[0]); i++) {
        const char *s = valid_ids[i];
        if (!sm_valid_bundle_id((const uint8_t *)s, (uint64_t)strlen(s))) {
            return 1;
        }
    }
    if (sm_valid_bundle_id(NULL, 0u) || sm_valid_bundle_id(NULL, 3u)) {
        return 2;
    }
    static const char *const invalid_ids[] = {
        "",
        "/",
        "com",
        ".com.app",
        "com.app.",
        "com..app",
        "com.app./",
        "com.app//",
        "-com.app",
        "_com.app",
        "com.app ",
        "com.app\n",
        "com.\x01" "app",
        "com.\x7f" "app",
        "com.app\x80",
        "com.app:1",
    };
    for (size_t i = 0; i < sizeof(invalid_ids) / sizeof(invalid_ids[0]); i++) {
        const char *s = invalid_ids[i];
        if (sm_valid_bundle_id((const uint8_t *)s, (uint64_t)strlen(s))) {
            return 3;
        }
    }
    const uint8_t nul_id[] = { 'a', '.', 'b', '\0', 'c' };
    if (sm_valid_bundle_id(nul_id, sizeof(nul_id))) {
        return 4;
    }
    uint8_t long_id[256];
    long_id[0] = 'a';
    long_id[1] = '.';
    memset(long_id + 2, 'b', sizeof(long_id) - 2u);
    if (!sm_valid_bundle_id(long_id, 255u) || sm_valid_bundle_id(long_id, 256u)) {
        return 5;
    }

    /* 2. Pure pump-coalescing wait-mode selection (zero NSApplication calls). */
    const uint32_t non_urgent = SM_STICKY_AX_DIRTY
        | SM_STICKY_FRONTMOST_CHANGED
        | SM_STICKY_ACTIVE_SPACE_CHANGED
        | SM_STICKY_SPACE_GESTURE
        | SM_STICKY_DISPLAYS_CHANGED;
    if (sm_pump_wait_mode(true, 250u, 100u, 0u) != SM_PUMP_WAIT_IMMEDIATE
        || sm_pump_wait_mode(false, 0u, 100u, 0u) != SM_PUMP_WAIT_IMMEDIATE
        || sm_pump_wait_mode(false, 250u, 100u, SM_STICKY_TERMINATE) != SM_PUMP_WAIT_IMMEDIATE
        || sm_pump_wait_mode(false, 250u, 100u, SM_STICKY_SIGNAL_QUIT) != SM_PUMP_WAIT_IMMEDIATE
        || sm_pump_wait_mode(false, 250u, 100u, SM_STICKY_POWER_OFF) != SM_PUMP_WAIT_IMMEDIATE) {
        return 6;
    }
    if (sm_pump_wait_mode(false, 25u, 0u, non_urgent) != SM_PUMP_WAIT_DIRECT
        || sm_pump_wait_mode(false, 25u, SM_PUMP_TIMER_MIN_TOLERANCE_MS - 1u, non_urgent)
            != SM_PUMP_WAIT_DIRECT
        || sm_pump_wait_mode(false, 250u, SM_PUMP_TIMER_MIN_TOLERANCE_MS, non_urgent)
            != SM_PUMP_WAIT_COALESCED
        || sm_pump_wait_mode(false, 250u, 100u, 0u) != SM_PUMP_WAIT_COALESCED) {
        return 7;
    }

    /* 3. Pure termination-gate state transitions (zero NSApplication/AppleEvent calls). */
    SmTermGate gate = SM_TERM_IDLE;
    if (!sm_term_gate_request(&gate) || gate != SM_TERM_PENDING
        || sm_term_gate_request(&gate) || gate != SM_TERM_PENDING
        || !sm_term_gate_cancel(&gate) || gate != SM_TERM_IDLE
        || sm_term_gate_cancel(&gate) || gate != SM_TERM_IDLE) {
        return 8;
    }
    if (!sm_term_gate_request(&gate)) {
        return 9;
    }
    sm_term_gate_reply(&gate, false);
    if (gate != SM_TERM_IDLE) {
        return 9;
    }
    sm_term_gate_reply(&gate, true);
    if (gate != SM_TERM_ALLOWED
        || sm_term_gate_request(&gate) || gate != SM_TERM_ALLOWED
        || sm_term_gate_cancel(&gate) || gate != SM_TERM_ALLOWED) {
        return 10;
    }
    sm_term_gate_reply(&gate, false);
    if (gate != SM_TERM_ALLOWED) {
        return 10;
    }

    /* 4. Isolated log rotation, inode mismatch, rename failure, and 2x-limit truncation. */
    const char *base = getenv("TMPDIR");
    if (base == NULL || base[0] != '/') {
        base = "/private/tmp";
    }
    size_t blen = strlen(base);
    while (blen > 1u && base[blen - 1u] == '/') {
        blen -= 1u;
    }
    char dir_tmpl[PATH_MAX] = { 0 };
    if (blen >= sizeof(dir_tmpl)) {
        return 11;
    }
    int dn = snprintf(dir_tmpl, sizeof(dir_tmpl), "%.*s/sm-rt-log-XXXXXX", (int)blen, base);
    if (dn <= 0 || (size_t)dn >= sizeof(dir_tmpl) || mkdtemp(dir_tmpl) == NULL) {
        return 11;
    }
    char log_path[PATH_MAX] = { 0 };
    char prev_path[PATH_MAX] = { 0 };
    int n1 = snprintf(NULL, 0, "%s/agent.log", dir_tmpl);
    int n2 = snprintf(NULL, 0, "%s/agent.log.prev", dir_tmpl);
    if (n1 > 0 && (size_t)n1 < sizeof(log_path)
        && n2 > 0 && (size_t)n2 < sizeof(prev_path)) {
        (void)snprintf(log_path, sizeof(log_path), "%s/agent.log", dir_tmpl);
        (void)snprintf(prev_path, sizeof(prev_path), "%s/agent.log.prev", dir_tmpl);
    }
    int32_t fail = SM_OK;
    SmLogState state = {
        .path = log_path,
        .fd = -1,
        .sink_fd = -1,
        .unchecked = 0u,
        .limit = 64u,
        .check_every = 16u,
    };
    char chunk[128];
    memset(chunk, 'x', sizeof(chunk));

    do {
        if (log_path[0] == '\0' || prev_path[0] == '\0') {
            fail = 12;
            break;
        }
        state.fd = sm_log_open(log_path);
        if (state.fd < 0) {
            fail = 13;
            break;
        }
        state.sink_fd = dup(state.fd);
        if (state.sink_fd < 0) {
            fail = 14;
            break;
        }
        struct stat orig_st;
        if (fstat(state.fd, &orig_st) != 0 || (orig_st.st_mode & 0777) != 0600) {
            fail = 15;
            break;
        }

        /* Below `check_every`: 70 > 64 bytes does not rotate yet. */
        sm_log_write_all(state.sink_fd, chunk, 60u);
        sm_log_write_state(&state, chunk, 10u);
        struct stat prev_st;
        if (state.unchecked != 10u || stat(prev_path, &prev_st) == 0) {
            fail = 16;
            break;
        }

        /* Crossing `check_every` rotates to `.prev` (mode 0600) and redirects `sink_fd`. */
        sm_log_write_state(&state, chunk, 10u);
        struct stat cur_st;
        if (state.unchecked != 0u
            || stat(prev_path, &prev_st) != 0
            || prev_st.st_ino != orig_st.st_ino
            || prev_st.st_size != 80
            || (prev_st.st_mode & 0777) != 0600
            || fstat(state.fd, &cur_st) != 0
            || cur_st.st_ino == orig_st.st_ino
            || cur_st.st_size != 0
            || (cur_st.st_mode & 0777) != 0600) {
            fail = 17;
            break;
        }
        sm_log_write_state(&state, chunk, 8u);
        if (fstat(state.fd, &cur_st) != 0 || cur_st.st_size != 8
            || stat(prev_path, &prev_st) != 0 || prev_st.st_size != 80) {
            fail = 18;
            break;
        }

        /* Different inode at `log_path`: reopens without clobbering `.prev`. */
        sm_log_write_all(state.sink_fd, chunk, 70u);
        if (unlink(log_path) != 0) {
            fail = 19;
            break;
        }
        int ext_fd = sm_log_open(log_path);
        if (ext_fd < 0) {
            fail = 19;
            break;
        }
        sm_log_write_all(ext_fd, "ext", 3u);
        struct stat ext_st;
        bool ext_ok = (fstat(ext_fd, &ext_st) == 0);
        (void)close(ext_fd);
        if (!ext_ok) {
            fail = 19;
            break;
        }
        sm_log_write_state(&state, chunk, 16u);
        if (fstat(state.fd, &cur_st) != 0
            || cur_st.st_ino != ext_st.st_ino
            || cur_st.st_size != 3
            || stat(prev_path, &prev_st) != 0
            || prev_st.st_ino != orig_st.st_ino
            || prev_st.st_size != 80) {
            fail = 20;
            break;
        }

        /* Rename failure (`EISDIR` on `.prev` directory): truncates in place immediately. */
        if (unlink(prev_path) != 0 || mkdir(prev_path, 0700) != 0) {
            fail = 21;
            break;
        }
        sm_log_write_all(state.sink_fd, chunk, 80u);
        sm_log_write_state(&state, chunk, 16u);
        if (fstat(state.fd, &cur_st) != 0 || cur_st.st_size != 0) {
            fail = 22;
            break;
        }
        if (rmdir(prev_path) != 0) {
            fail = 22;
            break;
        }

        /* Reopen failure after move-aside (`EISDIR` on `log_path` directory): keeps file up to
         * `2 * limit` (128), truncates once strictly past `2 * limit`. */
        if (unlink(log_path) != 0 || mkdir(log_path, 0700) != 0) {
            fail = 23;
            break;
        }
        sm_log_write_all(state.sink_fd, chunk, 84u);
        sm_log_write_state(&state, chunk, 16u);
        if (fstat(state.fd, &cur_st) != 0 || cur_st.st_size != 100) {
            fail = 24;
            break;
        }
        sm_log_write_state(&state, chunk, 28u);
        if (fstat(state.fd, &cur_st) != 0 || cur_st.st_size != 128) {
            fail = 25;
            break;
        }
        /* Also exercise saturating `unchecked` addition. */
        state.unchecked = UINT64_MAX - 2u;
        sm_log_write_state(&state, chunk, 16u);
        if (state.unchecked != 0u || fstat(state.fd, &cur_st) != 0 || cur_st.st_size != 0) {
            fail = 26;
            break;
        }
    } while (0);

    if (state.sink_fd >= 0 && state.sink_fd != state.fd) {
        (void)close(state.sink_fd);
    }
    if (state.fd >= 0) {
        (void)close(state.fd);
    }
    if (log_path[0] != '\0') {
        (void)rmdir(log_path);
        (void)unlink(log_path);
    }
    if (prev_path[0] != '\0') {
        (void)rmdir(prev_path);
        (void)unlink(prev_path);
    }
    (void)rmdir(dir_tmpl);
    if (fail != 0) {
        return fail;
    }

    /* 5. Space-gesture vs active-Space-change sticky bits and timestamps (#1097).
     * Neither bit is in `SM_STICKY_URGENT_MASK`, so `sm_sticky_set` never calls `sm_wake_main`. */
    const uint32_t space_mask = SM_STICKY_SPACE_GESTURE | SM_STICKY_ACTIVE_SPACE_CHANGED;
    const uint32_t saved_space_sticky =
        atomic_fetch_and_explicit(&g_sticky_bits, ~space_mask, memory_order_acq_rel) & space_mask;
    do {
        SmSpaceTimes before = { 0 };
        spaceman_mac_space_times(&before);
        spaceman_mac_note_space_gesture();
        spaceman_mac_note_space_gesture();
        uint32_t got =
            atomic_fetch_and_explicit(&g_sticky_bits, ~space_mask, memory_order_acq_rel)
            & space_mask;
        SmSpaceTimes after_gesture = { 0 };
        spaceman_mac_space_times(&after_gesture);
        if (got != SM_STICKY_SPACE_GESTURE
            || after_gesture.gesture_ns < before.now_ns
            || after_gesture.changed_ns != before.changed_ns) {
            fail = 27;
            break;
        }

        spaceman_mac_note_space_gesture();
        sm_note_active_space_changed();
        got = atomic_fetch_and_explicit(&g_sticky_bits, ~space_mask, memory_order_acq_rel)
            & space_mask;
        SmSpaceTimes after_both = { 0 };
        spaceman_mac_space_times(&after_both);
        if (got != space_mask
            || after_both.gesture_ns < after_gesture.now_ns
            || after_both.changed_ns < after_gesture.now_ns) {
            fail = 28;
            break;
        }

        sm_note_active_space_changed();
        spaceman_mac_note_space_gesture();
        got = atomic_fetch_and_explicit(&g_sticky_bits, ~space_mask, memory_order_acq_rel)
            & space_mask;
        if (got != space_mask) {
            fail = 29;
            break;
        }

        SmSpaceTimes before_change = { 0 };
        spaceman_mac_space_times(&before_change);
        sm_note_active_space_changed();
        got = atomic_fetch_and_explicit(&g_sticky_bits, ~space_mask, memory_order_acq_rel)
            & space_mask;
        SmSpaceTimes after_change = { 0 };
        spaceman_mac_space_times(&after_change);
        if (got != SM_STICKY_ACTIVE_SPACE_CHANGED
            || after_change.changed_ns < before_change.now_ns
            || after_change.gesture_ns != before_change.gesture_ns) {
            fail = 30;
            break;
        }
    } while (0);
    if (saved_space_sticky != 0u) {
        atomic_fetch_or_explicit(&g_sticky_bits, saved_space_sticky, memory_order_acq_rel);
    }
    return fail;
}
