/* Onboarding SMW1 model, strict decoder (`SM_WIRE_ONBOARDING`), and action emitters. */
#include "onboarding/shared.h"
#include "spaceman_mac_test.h"

/* ------------------------------------------------------------------------- */
/* Decoded model                                                             */
/* ------------------------------------------------------------------------- */

@implementation SmOnboardingConflict
- (NSString *)label {
    switch (self.kind) {
        case SM_ONBOARDING_CONFLICT_STAGE_MANAGER:
            return @"Stage Manager is on";
        case SM_ONBOARDING_CONFLICT_EDGE_TILING:
            return @"macOS edge tiling is on";
        default:
            return [NSString stringWithFormat:@"%@ is running", self.name.length > 0 ? self.name : @"Another app"];
    }
}
- (NSString *)actionLabel {
    return self.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER ? @"Quit" : @"Turn off";
}
@end

@implementation SmOnboardingWorkspaceCard
@end

@implementation SmOnboardingKeycap
@end

@implementation SmOnboardingModel
- (BOOL)hasF0:(uint8_t)bit {
    return (self.flags0 & bit) != 0u;
}
- (BOOL)showModifierPicker {
    return (self.flags1 & SM_ONBOARDING_F1_SHOW_MODIFIER_PICKER) != 0u;
}
@end

/* ------------------------------------------------------------------------- */
/* Strict SMW1 decoder (`SM_WIRE_ONBOARDING`, kind 17)                       */
/* ------------------------------------------------------------------------- */

SM_OB_HIDDEN SmOnboardingModel *sm_ob_decode(const uint8_t *data, size_t len) {
    if (data == NULL || len < SM_WIRE_HEADER_SIZE + 1u) {
        return nil;
    }
    SmReader r;
    sm_reader_init(&r, data, len);
    if (!sm_read_header(&r, (uint16_t)SM_WIRE_ONBOARDING)) {
        return nil;
    }
    bool ok = true;
    uint8_t op = sm_read_u8_ok(&r, &ok);
    if (!ok) {
        return nil;
    }
    SmOnboardingModel *m = [[SmOnboardingModel alloc] init];
    m.op = op;
    if (op == SM_ONBOARDING_OP_CLOSE) {
        return sm_reader_remaining(&r) == 0 ? m : nil;
    }
    if (op != SM_ONBOARDING_OP_OPEN && op != SM_ONBOARDING_OP_UPDATE) {
        return nil;
    }

    m.appearance = sm_read_u8_ok(&r, &ok);
    m.step = sm_read_u8_ok(&r, &ok);
    m.direction = sm_read_u8_ok(&r, &ok);
    m.stepIndex = sm_read_u8_ok(&r, &ok);
    m.stepCount = sm_read_u8_ok(&r, &ok);
    m.accessibility = sm_read_u8_ok(&r, &ok);
    m.flags0 = sm_read_u8_ok(&r, &ok);
    m.flags1 = sm_read_u8_ok(&r, &ok);
    m.loginStatus = sm_read_u8_ok(&r, &ok);
    m.loginError = sm_read_opt_nsstring_ok(&r, &ok);
    if (!ok
        || m.appearance > SM_SETTINGS_APPEARANCE_LIGHT
        || m.step > SM_ONBOARDING_STEP_TRY_IT
        || m.direction > SM_ONBOARDING_DIR_BACKWARD
        || m.stepCount > 4u
        || (m.stepCount == 0u ? m.stepIndex != 0u : m.stepIndex >= m.stepCount)
        || m.accessibility > SM_ONBOARDING_PERM_GRANTED
        || (m.flags1 & (uint8_t)~SM_ONBOARDING_F1_ALL) != 0u
        || m.loginStatus > SM_SETTINGS_LOGIN_FAILED) {
        return nil;
    }
    if (m.loginStatus != SM_SETTINGS_LOGIN_FAILED) {
        m.loginError = nil;
    }

    m.permissionListName = sm_read_nsstring_ok(&r, &ok);
    m.permissionWaitingHint = sm_read_nsstring_ok(&r, &ok);
    m.undoNotice = sm_read_opt_nsstring_ok(&r, &ok);

    uint16_t conflictCount = sm_read_u16_ok(&r, &ok);
    if (!ok || conflictCount > SM_ONBOARDING_MAX_CONFLICTS) {
        return nil;
    }
    NSMutableArray<SmOnboardingConflict *> *conflicts = [[NSMutableArray alloc] initWithCapacity:conflictCount];
    for (uint16_t i = 0; i < conflictCount; i++) {
        SmOnboardingConflict *c = [[SmOnboardingConflict alloc] init];
        c.kind = sm_read_u8_ok(&r, &ok);
        c.pid = sm_read_i32_ok(&r, &ok);
        c.bundleId = sm_read_nsstring_ok(&r, &ok);
        c.name = sm_read_nsstring_ok(&r, &ok);
        if (!ok || c.kind > SM_ONBOARDING_CONFLICT_WINDOW_MANAGER || c.pid < 0) {
            return nil;
        }
        if (c.kind != SM_ONBOARDING_CONFLICT_WINDOW_MANAGER
            && (c.pid != 0 || c.bundleId.length > 0 || c.name.length > 0)) {
            return nil;
        }
        if (c.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER && (c.pid <= 1 || c.name.length == 0)) {
            return nil;
        }
        [conflicts addObject:c];
    }
    m.conflicts = conflicts;

    uint16_t wsCount = sm_read_u16_ok(&r, &ok);
    if (!ok || wsCount > SM_ONBOARDING_MAX_WORKSPACES) {
        return nil;
    }
    NSMutableArray<SmOnboardingWorkspaceCard *> *workspaces = [[NSMutableArray alloc] initWithCapacity:wsCount];
    for (uint16_t i = 0; i < wsCount; i++) {
        SmOnboardingWorkspaceCard *card = [[SmOnboardingWorkspaceCard alloc] init];
        card.workspace = sm_read_u8_ok(&r, &ok);
        card.screen = sm_read_u8_ok(&r, &ok);
        card.label = sm_read_nsstring_ok(&r, &ok);
        uint8_t capCount = sm_read_u8_ok(&r, &ok);
        if (!ok
            || card.workspace == SM_WORKSPACE_NONE || card.workspace > SM_WORKSPACE_MAX
            || card.screen > SM_ONBOARDING_SCREEN_SECONDARY
            || capCount > SM_ONBOARDING_MAX_KEYCAPS) {
            return nil;
        }
        NSMutableArray<NSString *> *caps = [[NSMutableArray alloc] initWithCapacity:capCount];
        for (uint8_t j = 0; j < capCount; j++) {
            [caps addObject:sm_read_nsstring_ok(&r, &ok)];
        }
        uint16_t tileCount = sm_read_u16_ok(&r, &ok);
        if (!ok || tileCount > SM_ONBOARDING_MAX_TILES) {
            return nil;
        }
        NSMutableArray<NSString *> *tiles = [[NSMutableArray alloc] initWithCapacity:tileCount];
        for (uint16_t j = 0; j < tileCount; j++) {
            [tiles addObject:sm_read_nsstring_ok(&r, &ok)];
        }
        if (!ok) {
            return nil;
        }
        card.keycaps = caps;
        card.tiles = tiles;
        [workspaces addObject:card];
    }
    m.workspaces = workspaces;

    uint16_t floatCount = sm_read_u16_ok(&r, &ok);
    if (!ok || floatCount > SM_ONBOARDING_MAX_FLOATING) {
        return nil;
    }
    NSMutableArray<NSString *> *floating = [[NSMutableArray alloc] initWithCapacity:floatCount];
    for (uint16_t i = 0; i < floatCount; i++) {
        [floating addObject:sm_read_nsstring_ok(&r, &ok)];
    }
    m.floating = floating;

    m.demoWorkspace = sm_read_u8_ok(&r, &ok);
    SmOnboardingDemoDesk d0 = { 0u, 0u };
    d0.mode = sm_read_u8_ok(&r, &ok);
    d0.focus = sm_read_u8_ok(&r, &ok);
    SmOnboardingDemoDesk d1 = { 0u, 0u };
    d1.mode = sm_read_u8_ok(&r, &ok);
    d1.focus = sm_read_u8_ok(&r, &ok);
    m.desk0 = d0;
    m.desk1 = d1;
    m.learnedCount = sm_read_u8_ok(&r, &ok);
    m.lessonCount = sm_read_u8_ok(&r, &ok);
    m.promptKind = sm_read_u8_ok(&r, &ok);
    m.promptIndex = sm_read_u8_ok(&r, &ok);
    m.promptTitle = sm_read_nsstring_ok(&r, &ok);
    uint8_t promptCapCount = sm_read_u8_ok(&r, &ok);
    if (!ok
        || m.demoWorkspace > 1u
        || d0.mode > SM_ONBOARDING_DEMO_FULLSCREEN || d0.focus > 1u
        || d1.mode > SM_ONBOARDING_DEMO_FULLSCREEN || d1.focus > 1u
        || m.lessonCount > SM_ONBOARDING_MAX_LESSONS
        || m.learnedCount > m.lessonCount
        || m.promptKind > SM_ONBOARDING_PROMPT_READY
        || m.promptIndex > m.lessonCount
        || promptCapCount > SM_ONBOARDING_MAX_KEYCAPS) {
        return nil;
    }
    NSMutableArray<SmOnboardingKeycap *> *promptCaps = [[NSMutableArray alloc] initWithCapacity:promptCapCount];
    for (uint8_t i = 0; i < promptCapCount; i++) {
        SmOnboardingKeycap *cap = [[SmOnboardingKeycap alloc] init];
        cap.legend = sm_read_nsstring_ok(&r, &ok);
        bool down = sm_read_bool_ok(&r, &ok);
        if (!ok) {
            return nil;
        }
        cap.down = down ? YES : NO;
        [promptCaps addObject:cap];
    }
    m.promptKeycaps = promptCaps;
    m.shortcutModifier = sm_read_nsstring_ok(&r, &ok);

    if (!ok || sm_reader_remaining(&r) != 0) {
        return nil;
    }
    return m;
}

/* ------------------------------------------------------------------------- */
/* Event emitters (`SM_EVENT_ONBOARDING_ACTION`, kind 9)                     */
/* ------------------------------------------------------------------------- */

SM_OB_HIDDEN void sm_ob_buf_put_str(SmBuf *b, NSString *s) {
    if (s.length == 0) {
        sm_buf_put_u32(b, 0u);
        return;
    }
    NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8 == nil) {
        sm_buf_put_u32(b, 0u);
        return;
    }
    sm_buf_put_str(b, (const char *)utf8.bytes, (size_t)utf8.length);
}

static bool sm_ob_send(SmBuf *b) {
    bool sent = false;
    if (!sm_ob_preview_suppressed) {
        if (b->oom) {
            sm_log("spaceman: dropped onboarding action after allocation failure");
        } else if (b->len > 0u) {
            /* Pass oversized buffers to `sm_event_push` so the ring counts and logs the drop. */
            uint32_t len = b->len > (size_t)UINT32_MAX ? UINT32_MAX : (uint32_t)b->len;
            sent = sm_event_push((uint16_t)SM_EVENT_ONBOARDING_ACTION, 0, b->data, len, true);
        }
    }
    sm_buf_free(b);
    return sent;
}

SM_OB_HIDDEN void sm_ob_emit(uint8_t cmd) {
    if (sm_ob_preview_suppressed) {
        return;
    }
    (void)sm_event_push((uint16_t)SM_EVENT_ONBOARDING_ACTION, 0, &cmd, 1u, true);
}

SM_OB_HIDDEN void sm_ob_emit_resolve(SmOnboardingConflict *c) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_RESOLVE_CONFLICT);
    sm_buf_put_u8(&b, c.kind);
    sm_buf_put_i32(&b, c.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER ? c.pid : 0);
    sm_ob_buf_put_str(&b, c.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER ? c.bundleId : @"");
    sm_ob_buf_put_str(&b, c.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER ? c.name : @"");
    (void)sm_ob_send(&b);
}

SM_OB_HIDDEN void sm_ob_emit_cycle_tile(uint8_t from_ws, uint32_t index) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_CYCLE_TILE);
    sm_buf_put_u8(&b, from_ws);
    sm_buf_put_u32(&b, index);
    (void)sm_ob_send(&b);
}

SM_OB_HIDDEN void sm_ob_emit_move_tile(uint8_t from_ws, uint32_t index, uint8_t to_ws) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_MOVE_TILE);
    sm_buf_put_u8(&b, from_ws);
    sm_buf_put_u32(&b, index);
    sm_buf_put_u8(&b, to_ws);
    (void)sm_ob_send(&b);
}

SM_OB_HIDDEN void sm_ob_emit_set_floating(NSString *bundle_id, BOOL floating) {
    if (bundle_id.length == 0) {
        return;
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_SET_FLOATING);
    sm_ob_buf_put_str(&b, bundle_id);
    sm_buf_put_u8(&b, floating ? 1u : 0u);
    (void)sm_ob_send(&b);
}

SM_OB_HIDDEN void sm_ob_emit_modifier(NSString *modifier) {
    if (modifier.length == 0) {
        return;
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_SET_SHORTCUT_MODIFIER);
    sm_ob_buf_put_str(&b, modifier);
    (void)sm_ob_send(&b);
}

SM_OB_HIDDEN uint8_t sm_ob_mods_from_flags(NSEventModifierFlags flags) {
    uint8_t mods = 0u;
    if ((flags & NSEventModifierFlagControl) != 0) { mods |= (uint8_t)SM_SETTINGS_MOD_CONTROL; }
    if ((flags & NSEventModifierFlagOption) != 0)  { mods |= (uint8_t)SM_SETTINGS_MOD_OPTION; }
    if ((flags & NSEventModifierFlagShift) != 0)   { mods |= (uint8_t)SM_SETTINGS_MOD_SHIFT; }
    if ((flags & NSEventModifierFlagCommand) != 0) { mods |= (uint8_t)SM_SETTINGS_MOD_COMMAND; }
    return mods;
}

SM_OB_HIDDEN void sm_ob_emit_key(uint16_t key_code, uint8_t mods, NSString *chars) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_KEY_PRESSED);
    sm_buf_put_u16(&b, key_code);
    sm_buf_put_u8(&b, mods);
    sm_ob_buf_put_str(&b, chars);
    (void)sm_ob_send(&b);
}

SM_OB_HIDDEN void sm_ob_emit_mods(uint8_t mods) {
    if (sm_ob_preview_suppressed) {
        return;
    }
    const uint8_t payload[2] = { (uint8_t)SM_ONBOARDING_ACTION_MODIFIERS_CHANGED, mods };
    (void)sm_event_push((uint16_t)SM_EVENT_ONBOARDING_ACTION, 0, payload, 2u, true);
}

/* ------------------------------------------------------------------------- */
/* Pure test hooks (zero windows, zero NSApp, zero CFPreferences/NSWorkspace)*/
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_onboarding_decode(
    const uint8_t *payload, uint64_t payload_len,
    uint32_t *out_counts, uint64_t out_cap
) {
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    if (out_counts != NULL && out_cap < 8u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        SmOnboardingModel *model = sm_ob_decode(payload, (size_t)payload_len);
        if (model == nil) {
            return SM_ERR_INVALID;
        }
        if (out_counts != NULL) {
            uint32_t totalTiles = 0u;
            for (SmOnboardingWorkspaceCard *card in model.workspaces) {
                totalTiles += (uint32_t)card.tiles.count;
            }
            out_counts[0] = (uint32_t)model.op;
            out_counts[1] = (uint32_t)model.step;
            out_counts[2] = (uint32_t)model.conflicts.count;
            out_counts[3] = (uint32_t)model.workspaces.count;
            out_counts[4] = totalTiles;
            out_counts[5] = (uint32_t)model.floating.count;
            out_counts[6] = (uint32_t)model.promptKeycaps.count;
            out_counts[7] = (uint32_t)model.flags0
                | ((uint32_t)model.flags1 << 8)
                | ((uint32_t)model.accessibility << 16)
                | ((uint32_t)model.loginStatus << 24);
        }
        return SM_OK;
    }
}
