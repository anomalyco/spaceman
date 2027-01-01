/* Window Overlay SMW1 wire model and strict decoder (`SM_WIRE_WINDOW_OVERLAY`). */
#include "window_overlay/window_overlay_shared.h"

/* ------------------------------------------------------------------------- */
/* SMW1 `SM_WIRE_WINDOW_OVERLAY` model (matches `present.blood` byte for byte) */
/* ------------------------------------------------------------------------- */

@implementation SmWoWorkspace
@end

@implementation SmWoWindow
@end

@implementation SmWoDisplay
@end

@implementation SmWoCommand
@end

static BOOL wo_valid_workspace(uint8_t ws) {
    return ws != SM_WORKSPACE_NONE && ws <= SM_WORKSPACE_MAX;
}

static SmWoDisplay *wo_parse_display(SmReader *r, bool *ok) {
    static const uint8_t kValidFlags =
        (uint8_t)(SM_OVERLAY_WIN_FLOATING | SM_OVERLAY_WIN_PINNED | SM_OVERLAY_WIN_FOCUSED);
    static const uint8_t kValidSwaps =
        (uint8_t)(SM_SWAP_MASK_LEFT | SM_SWAP_MASK_UP | SM_SWAP_MASK_DOWN | SM_SWAP_MASK_RIGHT);
    SmWoDisplay *d = [SmWoDisplay new];
    const uint8_t *bytes = NULL;
    uint32_t n = 0;
    if (*ok && sm_read_str(r, &bytes, &n)) {
        if (n == 0u) {
            d->displayId = [NSData data];
        } else if (bytes != NULL && sm_is_valid_utf8(bytes, (size_t)n)) {
            d->displayId = [NSData dataWithBytes:bytes length:n];
        } else {
            *ok = false;
        }
    } else {
        *ok = false;
    }
    d->screen = sm_read_rect_ok(r, ok);
    d->ws = sm_read_u8_ok(r, ok);
    d->fullscreen = sm_read_bool_ok(r, ok) ? YES : NO;
    uint16_t ws_n = sm_read_u16_ok(r, ok);
    if (*ok && ws_n > WO_MAX_WORKSPACES) {
        *ok = false;
    }
    NSMutableArray<SmWoWorkspace *> *workspaces = [NSMutableArray arrayWithCapacity:*ok ? ws_n : 0u];
    for (uint16_t i = 0; *ok && i < ws_n; i++) {
        SmWoWorkspace *w = [SmWoWorkspace new];
        w->ws = sm_read_u8_ok(r, ok);
        w->label = sm_read_nsstring_ok(r, ok);
        w->windows = sm_read_u16_ok(r, ok);
        w->onThisDisplay = sm_read_bool_ok(r, ok) ? YES : NO;
        w->visible = sm_read_bool_ok(r, ok) ? YES : NO;
        w->display = sm_read_u16_ok(r, ok);
        uint8_t app_n = sm_read_u8_ok(r, ok);
        if (*ok && app_n > WO_HINT_APPS) {
            *ok = false;
            break;
        }
        NSMutableArray<NSString *> *apps = [NSMutableArray arrayWithCapacity:*ok ? app_n : 0u];
        for (uint8_t k = 0; *ok && k < app_n; k++) {
            [apps addObject:sm_read_nsstring_ok(r, ok)];
        }
        w->apps = apps;
        if (*ok && !wo_valid_workspace(w->ws)) {
            *ok = false;
        }
        [workspaces addObject:w];
    }
    d->workspaces = workspaces;
    uint16_t win_n = sm_read_u16_ok(r, ok);
    if (*ok && win_n > WO_MAX_WINDOWS) {
        *ok = false;
    }
    NSMutableArray<SmWoWindow *> *windows = [NSMutableArray arrayWithCapacity:*ok ? win_n : 0u];
    for (uint16_t i = 0; *ok && i < win_n; i++) {
        SmWoWindow *w = [SmWoWindow new];
        if (!sm_read_win_id(r, &w->window)) {
            *ok = false;
            break;
        }
        NSString *bundle = sm_read_opt_nsstring_ok(r, ok);
        w->bundle = bundle.length > 0 ? bundle : nil;
        w->frame = sm_read_rect_ok(r, ok);
        w->ws = sm_read_u8_ok(r, ok);
        w->flags = sm_read_u8_ok(r, ok);
        w->swaps = sm_read_u8_ok(r, ok);
        if (*ok && (!wo_valid_workspace(w->ws)
                    || (w->flags & (uint8_t)~kValidFlags) != 0
                    || (w->swaps & (uint8_t)~kValidSwaps) != 0)) {
            *ok = false;
        }
        [windows addObject:w];
    }
    d->windows = windows;
    if (*ok && !wo_valid_workspace(d->ws)) {
        *ok = false;
    }
    return d;
}

SM_WO_HIDDEN SmWoCommand *sm_wo_parse(const uint8_t *payload, size_t len) {
    if (payload == NULL && len > 0u) {
        return nil;
    }
    SmReader r;
    sm_reader_init(&r, payload, len);
    if (!sm_read_header(&r, SM_WIRE_WINDOW_OVERLAY)) {
        return nil;
    }
    bool ok = true;
    SmWoCommand *c = [SmWoCommand new];
    c->op = sm_read_u8_ok(&r, &ok);
    c->reduced = sm_read_bool_ok(&r, &ok) ? YES : NO;
    uint8_t display_n = sm_read_u8_ok(&r, &ok);
    if (!ok || c->op > SM_OVERLAY_OP_SHOW || display_n > WO_MAX_DISPLAYS) {
        return nil;
    }
    if (c->op == SM_OVERLAY_OP_HIDE && display_n != 0) {
        return nil;
    }
    NSMutableArray<SmWoDisplay *> *displays = [NSMutableArray arrayWithCapacity:display_n];
    for (uint8_t i = 0; ok && i < display_n; i++) {
        [displays addObject:wo_parse_display(&r, &ok)];
    }
    c->displays = displays;
    if (!ok || sm_reader_remaining(&r) != 0) {
        return nil;
    }
    return c;
}

SM_TEST_HOOK int32_t spaceman_mac_test_wo_decode(
    const uint8_t *payload, uint64_t payload_len,
    uint32_t *out_counts, uint64_t out_cap
) {
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    if (out_counts != NULL && out_cap < 6u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        SmWoCommand *c = sm_wo_parse(payload, (size_t)payload_len);
        if (c == nil) {
            return SM_ERR_INVALID;
        }
        if (out_counts != NULL) {
            uint32_t total_ws = 0u;
            uint32_t total_apps = 0u;
            uint32_t total_wins = 0u;
            for (SmWoDisplay *d in c->displays) {
                total_ws += (uint32_t)d->workspaces.count;
                for (SmWoWorkspace *w in d->workspaces) {
                    total_apps += (uint32_t)w->apps.count;
                }
                total_wins += (uint32_t)d->windows.count;
            }
            out_counts[0] = (uint32_t)c->op;
            out_counts[1] = c->reduced ? 1u : 0u;
            out_counts[2] = (uint32_t)c->displays.count;
            out_counts[3] = total_ws;
            out_counts[4] = total_apps;
            out_counts[5] = total_wins;
        }
        return SM_OK;
    }
}
