/* Static-inline little-endian SMW1 binary buffer writer/reader and sensitive-buffer
 * wiping helpers (`memset_s`) shared by the .m files in `pkg/spaceman/macos/mac/`.
 *
 * All multi-byte reads and writes are unaligned-safe and strictly bounds-checked.
 * Strings are length-prefixed (`u32 byte_len + raw UTF-8`), never NUL-terminated.
 */
#pragma once

#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#include "spaceman_mac.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct SmBuf {
    uint8_t *data;
    size_t len;
    size_t cap;
    bool sensitive;
    bool oom;
} SmBuf;

static inline void sm_mem_wipe(void *ptr, size_t len) {
    if (ptr != NULL && len > 0) {
        (void)memset_s(ptr, len, 0, len);
    }
}

static inline void sm_buf_init(SmBuf *b, bool sensitive) {
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
    b->sensitive = sensitive;
    b->oom = false;
}

static inline void sm_buf_wipe(SmBuf *b) {
    if (b->data != NULL && b->cap > 0) {
        sm_mem_wipe(b->data, b->cap);
    }
    b->len = 0;
    b->oom = false;
}

static inline void sm_buf_reset(SmBuf *b, bool sensitive) {
    if (b->sensitive) {
        sm_buf_wipe(b);
    } else {
        b->len = 0;
        b->oom = false;
    }
    b->sensitive = sensitive;
}

static inline void sm_buf_free(SmBuf *b) {
    if (b->sensitive) {
        sm_buf_wipe(b);
    }
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
    b->sensitive = false;
    b->oom = false;
}

static inline bool sm_buf_reserve(SmBuf *b, size_t extra) {
    if (b->oom) {
        return false;
    }
    if (extra > SIZE_MAX - b->len) {
        b->oom = true;
        return false;
    }
    size_t need = b->len + extra;
    if (need <= b->cap) {
        return true;
    }
    size_t next = b->cap == 0 ? 256 : b->cap;
    while (next < need) {
        if (next > SIZE_MAX / 2) {
            next = need;
            break;
        }
        next *= 2;
    }
    if (b->sensitive && b->data != NULL) {
        uint8_t *fresh = (uint8_t *)malloc(next);
        if (fresh == NULL) {
            b->oom = true;
            return false;
        }
        if (b->len > 0) {
            memcpy(fresh, b->data, b->len);
        }
        sm_mem_wipe(b->data, b->cap);
        free(b->data);
        b->data = fresh;
        b->cap = next;
        return true;
    }
    uint8_t *grown = (uint8_t *)realloc(b->data, next);
    if (grown == NULL) {
        b->oom = true;
        return false;
    }
    b->data = grown;
    b->cap = next;
    return true;
}

static inline void sm_buf_put_bytes(SmBuf *b, const void *src, size_t n) {
    if (n == 0) {
        return;
    }
    if (!sm_buf_reserve(b, n)) {
        return;
    }
    memcpy(b->data + b->len, src, n);
    b->len += n;
}

static inline void sm_buf_put_u8(SmBuf *b, uint8_t v) {
    if (!sm_buf_reserve(b, 1)) {
        return;
    }
    b->data[b->len++] = v;
}

static inline void sm_buf_put_u16(SmBuf *b, uint16_t v) {
    uint8_t raw[2] = { (uint8_t)(v & 0xffu), (uint8_t)((v >> 8) & 0xffu) };
    sm_buf_put_bytes(b, raw, 2);
}

static inline void sm_buf_put_u32(SmBuf *b, uint32_t v) {
    uint8_t raw[4] = {
        (uint8_t)(v & 0xffu),
        (uint8_t)((v >> 8) & 0xffu),
        (uint8_t)((v >> 16) & 0xffu),
        (uint8_t)((v >> 24) & 0xffu),
    };
    sm_buf_put_bytes(b, raw, 4);
}

static inline void sm_buf_patch_u32(SmBuf *b, size_t offset, uint32_t value) {
    if (b->oom || offset > b->len || b->len - offset < 4u) {
        return;
    }
    b->data[offset + 0] = (uint8_t)(value & 0xffu);
    b->data[offset + 1] = (uint8_t)((value >> 8) & 0xffu);
    b->data[offset + 2] = (uint8_t)((value >> 16) & 0xffu);
    b->data[offset + 3] = (uint8_t)((value >> 24) & 0xffu);
}

static inline void sm_buf_put_u64(SmBuf *b, uint64_t v) {
    uint8_t raw[8] = {
        (uint8_t)(v & 0xffu),
        (uint8_t)((v >> 8) & 0xffu),
        (uint8_t)((v >> 16) & 0xffu),
        (uint8_t)((v >> 24) & 0xffu),
        (uint8_t)((v >> 32) & 0xffu),
        (uint8_t)((v >> 40) & 0xffu),
        (uint8_t)((v >> 48) & 0xffu),
        (uint8_t)((v >> 56) & 0xffu),
    };
    sm_buf_put_bytes(b, raw, 8);
}

static inline void sm_buf_put_i32(SmBuf *b, int32_t v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    sm_buf_put_u32(b, bits);
}

static inline void sm_buf_put_i64(SmBuf *b, int64_t v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    sm_buf_put_u64(b, bits);
}

static inline void sm_buf_put_f32(SmBuf *b, float v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    sm_buf_put_u32(b, bits);
}

static inline void sm_buf_put_f64(SmBuf *b, double v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    sm_buf_put_u64(b, bits);
}

static inline void sm_buf_put_header(SmBuf *b, uint16_t kind) {
    sm_buf_put_u32(b, SM_WIRE_MAGIC);
    sm_buf_put_u16(b, (uint16_t)SM_WIRE_VERSION);
    sm_buf_put_u16(b, kind);
}

static inline void sm_buf_put_str(SmBuf *b, const char *utf8, size_t len) {
    if (len > UINT32_MAX || (len > 0 && utf8 == NULL)) {
        b->oom = true;
        return;
    }
    sm_buf_put_u32(b, (uint32_t)len);
    if (len > 0) {
        sm_buf_put_bytes(b, utf8, len);
    }
}

static inline void sm_buf_put_cstr(SmBuf *b, const char *utf8) {
    if (utf8 == NULL) {
        sm_buf_put_u32(b, 0);
        return;
    }
    sm_buf_put_str(b, utf8, strlen(utf8));
}

static inline void sm_buf_put_opt_str(SmBuf *b, const char *utf8, size_t len, bool present) {
    if (!present) {
        sm_buf_put_u8(b, 0);
        return;
    }
    sm_buf_put_u8(b, 1);
    sm_buf_put_str(b, utf8, len);
}

static inline void sm_buf_put_rect(SmBuf *b, SmRect r) {
    sm_buf_put_i32(b, r.x);
    sm_buf_put_i32(b, r.y);
    sm_buf_put_i32(b, r.width);
    sm_buf_put_i32(b, r.height);
}

static inline void sm_buf_put_app_id(SmBuf *b, SmAppId id) {
    sm_buf_put_u64(b, id.launched_at);
    sm_buf_put_i32(b, id.pid);
}

static inline void sm_buf_put_win_id(SmBuf *b, SmWindowId id) {
    sm_buf_put_u64(b, id.launched_at);
    sm_buf_put_i32(b, id.pid);
    sm_buf_put_u32(b, id.window_id);
}

/* ------------------------------------------------------------------------- */
/* Bounds-checked little-endian reader                                       */
/* ------------------------------------------------------------------------- */

typedef struct SmReader {
    const uint8_t *data;
    size_t len;
    size_t at;
} SmReader;

static inline void sm_reader_init(SmReader *r, const uint8_t *data, size_t len) {
    r->data = data;
    r->len = (data == NULL) ? 0 : len;
    r->at = 0;
}

static inline size_t sm_reader_remaining(const SmReader *r) {
    return r->at <= r->len ? (r->len - r->at) : 0;
}

static inline bool sm_reader_need(const SmReader *r, size_t n) {
    return sm_reader_remaining(r) >= n;
}

static inline bool sm_read_u8(SmReader *r, uint8_t *out) {
    if (!sm_reader_need(r, 1)) {
        return false;
    }
    *out = r->data[r->at++];
    return true;
}

static inline bool sm_read_u16(SmReader *r, uint16_t *out) {
    if (!sm_reader_need(r, 2)) {
        return false;
    }
    const uint8_t *p = r->data + r->at;
    *out = (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
    r->at += 2;
    return true;
}

static inline bool sm_read_u32(SmReader *r, uint32_t *out) {
    if (!sm_reader_need(r, 4)) {
        return false;
    }
    const uint8_t *p = r->data + r->at;
    *out = (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
    r->at += 4;
    return true;
}

static inline bool sm_read_u64(SmReader *r, uint64_t *out) {
    if (!sm_reader_need(r, 8)) {
        return false;
    }
    const uint8_t *p = r->data + r->at;
    *out = (uint64_t)p[0]
        | ((uint64_t)p[1] << 8)
        | ((uint64_t)p[2] << 16)
        | ((uint64_t)p[3] << 24)
        | ((uint64_t)p[4] << 32)
        | ((uint64_t)p[5] << 40)
        | ((uint64_t)p[6] << 48)
        | ((uint64_t)p[7] << 56);
    r->at += 8;
    return true;
}

static inline bool sm_read_i32(SmReader *r, int32_t *out) {
    uint32_t bits = 0;
    if (!sm_read_u32(r, &bits)) {
        return false;
    }
    memcpy(out, &bits, sizeof(*out));
    return true;
}

static inline bool sm_read_i64(SmReader *r, int64_t *out) {
    uint64_t bits = 0;
    if (!sm_read_u64(r, &bits)) {
        return false;
    }
    memcpy(out, &bits, sizeof(*out));
    return true;
}

static inline bool sm_read_f32(SmReader *r, float *out) {
    uint32_t bits = 0;
    if (!sm_read_u32(r, &bits)) {
        return false;
    }
    memcpy(out, &bits, sizeof(*out));
    return true;
}

static inline bool sm_read_f64(SmReader *r, double *out) {
    uint64_t bits = 0;
    if (!sm_read_u64(r, &bits)) {
        return false;
    }
    memcpy(out, &bits, sizeof(*out));
    return true;
}

static inline bool sm_read_header(SmReader *r, uint16_t expected_kind) {
    uint32_t magic = 0;
    uint16_t version = 0;
    uint16_t kind = 0;
    if (!sm_read_u32(r, &magic) || !sm_read_u16(r, &version) || !sm_read_u16(r, &kind)) {
        return false;
    }
    return magic == SM_WIRE_MAGIC && version == SM_WIRE_VERSION && kind == expected_kind;
}

static inline bool sm_read_str(SmReader *r, const uint8_t **out_ptr, uint32_t *out_len) {
    uint32_t n = 0;
    if (!sm_read_u32(r, &n) || !sm_reader_need(r, (size_t)n)) {
        return false;
    }
    *out_ptr = r->data + r->at;
    *out_len = n;
    r->at += (size_t)n;
    return true;
}

static inline bool sm_read_opt_str(
    SmReader *r, bool *out_present, const uint8_t **out_ptr, uint32_t *out_len
) {
    uint8_t tag = 0;
    if (!sm_read_u8(r, &tag)) {
        return false;
    }
    if (tag == 0) {
        *out_present = false;
        *out_ptr = NULL;
        *out_len = 0;
        return true;
    }
    if (tag != 1) {
        return false;
    }
    *out_present = true;
    return sm_read_str(r, out_ptr, out_len);
}

static inline bool sm_read_rect(SmReader *r, SmRect *out) {
    return sm_read_i32(r, &out->x)
        && sm_read_i32(r, &out->y)
        && sm_read_i32(r, &out->width)
        && sm_read_i32(r, &out->height);
}

static inline bool sm_read_app_id(SmReader *r, SmAppId *out) {
    out->reserved = 0;
    return sm_read_u64(r, &out->launched_at) && sm_read_i32(r, &out->pid);
}

static inline bool sm_read_win_id(SmReader *r, SmWindowId *out) {
    return sm_read_u64(r, &out->launched_at)
        && sm_read_i32(r, &out->pid)
        && sm_read_u32(r, &out->window_id);
}

/* ------------------------------------------------------------------------- */
/* Sticky-error reader wrappers (set `*ok = false` on first failure)         */
/* ------------------------------------------------------------------------- */

static inline uint8_t sm_read_u8_ok(SmReader *r, bool *ok) {
    uint8_t v = 0;
    if (!*ok || !sm_read_u8(r, &v)) {
        *ok = false;
    }
    return v;
}

static inline bool sm_read_bool_ok(SmReader *r, bool *ok) {
    uint8_t v = sm_read_u8_ok(r, ok);
    if (*ok && v > 1u) {
        *ok = false;
        return false;
    }
    return *ok && v == 1u;
}

static inline uint16_t sm_read_u16_ok(SmReader *r, bool *ok) {
    uint16_t v = 0;
    if (!*ok || !sm_read_u16(r, &v)) {
        *ok = false;
    }
    return v;
}

static inline uint32_t sm_read_u32_ok(SmReader *r, bool *ok) {
    uint32_t v = 0;
    if (!*ok || !sm_read_u32(r, &v)) {
        *ok = false;
    }
    return v;
}

static inline int32_t sm_read_i32_ok(SmReader *r, bool *ok) {
    int32_t v = 0;
    if (!*ok || !sm_read_i32(r, &v)) {
        *ok = false;
    }
    return v;
}

static inline uint64_t sm_read_u64_ok(SmReader *r, bool *ok) {
    uint64_t v = 0;
    if (!*ok || !sm_read_u64(r, &v)) {
        *ok = false;
    }
    return v;
}

static inline float sm_read_f32_ok(SmReader *r, bool *ok) {
    float v = 0.0f;
    if (!*ok || !sm_read_f32(r, &v)) {
        *ok = false;
    }
    return v;
}

static inline SmRect sm_read_rect_ok(SmReader *r, bool *ok) {
    SmRect v = { 0, 0, 0, 0 };
    if (!*ok || !sm_read_rect(r, &v)) {
        *ok = false;
    }
    return v;
}

#ifdef __OBJC__
#import <Foundation/Foundation.h>

static inline NSString *sm_read_nsstring_ok(SmReader *r, bool *ok) {
    const uint8_t *bytes = NULL;
    uint32_t n = 0;
    if (!*ok || !sm_read_str(r, &bytes, &n)) {
        *ok = false;
        return @"";
    }
    if (n == 0) {
        return @"";
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding];
    if (s == nil) {
        *ok = false;
        return @"";
    }
    return s;
}

static inline NSString *sm_read_opt_nsstring_ok(SmReader *r, bool *ok) {
    bool present = false;
    const uint8_t *bytes = NULL;
    uint32_t n = 0;
    if (!*ok || !sm_read_opt_str(r, &present, &bytes, &n)) {
        *ok = false;
        return nil;
    }
    if (!present) {
        return nil;
    }
    if (n == 0) {
        return @"";
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding];
    if (s == nil) {
        *ok = false;
    }
    return s;
}
#endif

/* ------------------------------------------------------------------------- */
/* Per-thread pending-reply slot (implemented in `runtime.m`)                */
/* ------------------------------------------------------------------------- */

/* Returns the calling thread's scratch `SmBuf`, reset with `sensitive`. Registered with
 * a `pthread_key_create` destructor that wipes sensitive contents before freeing. */
SmBuf *sm_pending_begin(bool sensitive);

/* Finishes a variable-length C->Blood reply stored in `b` (from `sm_pending_begin`).
 * If `b->oom`, wipes and returns `SM_ERR_FAILED`. If `b->len <= out_cap` (and `out != NULL`
 * when `b->len > 0`), copies into `out`, sets `*out_len = b->len`, wipes if sensitive, and
 * returns `SM_OK`. Otherwise retains `b` in the TLS slot, sets `*out_len = b->len`, and
 * returns `SM_ERR_BUFFER_TOO_SMALL` for an immediate `spaceman_mac_copy_pending`. */
int32_t sm_pending_finish(SmBuf *b, uint8_t *out, uint64_t out_cap, uint64_t *out_len);

/* Copies a plain UTF-8 slice into `out` (or returns `SM_ERR_BUFFER_TOO_SMALL` via TLS). */
int32_t sm_pending_return_bytes(
    const void *src, size_t len, bool sensitive,
    uint8_t *out, uint64_t out_cap, uint64_t *out_len
);
