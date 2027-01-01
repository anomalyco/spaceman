/* Native Settings window: strict `SM_WIRE_SETTINGS` decoder, `SM_EVENT_SETTINGS_ACTION`
 * emitters, the root view (matte sidebar, framed inset sheet, pane header, scrolling
 * pane, search and title-filter modals), the window controller and lifecycle, and the
 * headless preview builder used by `preview.m`.
 *
 * Privacy: the payload carries only user-authored `config.toml` matchers and display
 * metadata. Nothing here reads `config.toml`, `window-memory.json`, or live window titles,
 * and no settings content is ever logged.
 */
#include "settings/shared.h"
#include "spaceman_mac_test.h"

#include <math.h>
#include <string.h>

/* True while rendering headless previews (every emitter becomes a no-op). */
static bool g_sm_settings_preview_emit_suppressed = false;

/* ------------------------------------------------------------------------- */
/* Model                                                                     */
/* ------------------------------------------------------------------------- */

@implementation SmSettingsDisplay
@end

@implementation SmSettingsWorkspace
@end

@implementation SmSettingsRule
@end

@implementation SmSettingsDefaultFloat
@end

@implementation SmSettingsShortcut
@end

@implementation SmSettingsLab
@end

@implementation SmSettingsActivityItem
@end

@implementation SmSettingsActivity
@end

@implementation SmSettingsModel

- (BOOL)hasFlag0:(uint8_t)mask {
    return (self.flags0 & mask) != 0;
}

- (BOOL)hasFlag1:(uint8_t)mask {
    return (self.flags1 & mask) != 0;
}

- (SmSettingsWorkspace *)workspaceForRaw:(uint8_t)raw {
    for (SmSettingsWorkspace *ws in self.workspaces) {
        if (ws.raw == raw) {
            return ws;
        }
    }
    return nil;
}

- (SmSettingsDisplay *)displayForSelector:(NSString *)selector {
    if (selector.length == 0) {
        return nil;
    }
    for (SmSettingsDisplay *d in self.displays) {
        if ([d.selector isEqualToString:selector]) {
            return d;
        }
    }
    return nil;
}

- (NSString *)labelForWorkspace:(uint8_t)raw {
    SmSettingsWorkspace *ws = [self workspaceForRaw:raw];
    if (ws.label.length > 0) {
        return ws.label;
    }
    /* Mirrors `WorkspaceId`: 1..10 numbered, 11..36 named A..Z, 37.. pooled per-display
     * copies of 1..10. */
    if (raw >= 1 && raw <= 10) {
        return [NSString stringWithFormat:@"%u", (unsigned)raw];
    }
    if (raw >= 11 && raw <= 36) {
        return [NSString stringWithFormat:@"%c", (char)('A' + (raw - 11))];
    }
    if (raw >= 37 && raw <= SM_WORKSPACE_MAX) {
        return [NSString stringWithFormat:@"%u", (unsigned)(((raw - 37) % 10) + 1)];
    }
    return @"?";
}

@end

/* ------------------------------------------------------------------------- */
/* Strict decoder                                                            */
/* ------------------------------------------------------------------------- */

static BOOL sm_settings_read_bool(SmReader *r, bool *ok) {
    return sm_read_bool_ok(r, ok) ? YES : NO;
}

static uint8_t sm_settings_read_ws(SmReader *r, bool *ok) {
    uint8_t v = sm_read_u8_ok(r, ok);
    if (v < 1u || v > SM_WORKSPACE_MAX) {
        *ok = false;
    }
    return v;
}

/* Returns 0 once the reader has failed, so a rejected count never sizes an allocation. */
static uint8_t sm_settings_read_max(SmReader *r, bool *ok, uint8_t max_value) {
    uint8_t v = sm_read_u8_ok(r, ok);
    if (v > max_value) {
        *ok = false;
    }
    return *ok ? v : 0;
}

static uint16_t sm_settings_read_count(SmReader *r, bool *ok, uint16_t cap) {
    uint16_t n = sm_read_u16_ok(r, ok);
    if (n > cap) {
        *ok = false;
    }
    return *ok ? n : 0;
}

/* Strict, thread-safe decoder (touches no NSApp state). Returns nil when malformed. */
static SmSettingsModel *sm_settings_decode(const uint8_t *payload, size_t len) {
    if (payload == NULL && len > 0) {
        return nil;
    }
    SmReader r;
    sm_reader_init(&r, payload, len);
    if (!sm_read_header(&r, (uint16_t)SM_WIRE_SETTINGS)) {
        return nil;
    }
    bool ok = true;
    SmSettingsModel *m = [[SmSettingsModel alloc] init];
    m.op = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_OP_CLOSE);
    if (!ok) {
        return nil;
    }
    if (m.op == SM_SETTINGS_OP_CLOSE) {
        if (sm_reader_remaining(&r) != 0) {
            return nil;
        }
        m.pane = (uint8_t)SM_SETTINGS_PANE_KEEP;
        return m;
    }
    m.pane = sm_read_u8_ok(&r, &ok);
    if (m.pane >= SM_SETTINGS_PANE_COUNT && m.pane != SM_SETTINGS_PANE_KEEP) {
        ok = false;
    }
    m.appearance = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_APPEARANCE_LIGHT);
    m.flags0 = sm_read_u8_ok(&r, &ok);
    m.flags1 = sm_read_u8_ok(&r, &ok);
    m.previewOverlay = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_PREVIEW_RECORDING);
    m.highlightSlug = sm_read_opt_nsstring_ok(&r, &ok);
    m.version = sm_read_nsstring_ok(&r, &ok);
    m.configPath = sm_read_nsstring_ok(&r, &ok);
    m.configDisplayPath = sm_read_nsstring_ok(&r, &ok);
    m.journalDisplayPath = sm_read_nsstring_ok(&r, &ok);
    m.permissionListName = sm_read_nsstring_ok(&r, &ok);
    m.errorKind = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_ERR_AGENT);
    m.errorBanner = sm_read_opt_nsstring_ok(&r, &ok);
    if (ok && m.errorKind == SM_SETTINGS_ERR_NONE && m.errorBanner != nil) {
        ok = false;
    }
    m.loginStatus = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_LOGIN_FAILED);
    m.loginError = sm_read_opt_nsstring_ok(&r, &ok);
    m.hudStyle = sm_settings_read_max(&r, &ok, (uint8_t)SM_HUD_STYLE_LAYOUTS);
    m.hudPosition = sm_settings_read_max(&r, &ok, (uint8_t)SM_HUD_POS_TOP);
    m.menuBarIcon = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_MENU_OFF);
    m.mouseFollows = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_MFF_WINDOW);
    m.layoutMode = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_LAYOUT_COLUMNS);
    m.swipeFingers = sm_read_u8_ok(&r, &ok);
    if (m.swipeFingers != 3u && m.swipeFingers != 4u) {
        ok = false;
    }
    m.swipeThreshold = sm_read_u8_ok(&r, &ok);
    if (m.swipeThreshold < 3u || m.swipeThreshold > 40u) {
        ok = false;
    }
    m.updateStatus = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_UPDATE_SWITCH);
    m.updateChannel = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_CHANNEL_DEV);
    m.stampedChannel = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_CHANNEL_DEV);
    m.updateVersion = sm_read_opt_nsstring_ok(&r, &ok);
    m.updateDetail = sm_read_opt_nsstring_ok(&r, &ok);
    if (ok && m.updateStatus == SM_SETTINGS_UPDATE_SWITCH) {
        m.updateSwitchSha256 = sm_read_opt_nsstring_ok(&r, &ok);
    }
    if (ok) {
        bool wantsVersion = m.updateStatus == SM_SETTINGS_UPDATE_READY
            || m.updateStatus == SM_SETTINGS_UPDATE_DOWNLOAD
            || m.updateStatus == SM_SETTINGS_UPDATE_NEEDS_REOPEN
            || m.updateStatus == SM_SETTINGS_UPDATE_SWITCH;
        bool requiresDetail = m.updateStatus == SM_SETTINGS_UPDATE_SWITCH;
        bool allowsDetail = m.updateStatus == SM_SETTINGS_UPDATE_READY
            || m.updateStatus == SM_SETTINGS_UPDATE_NEEDS_REOPEN
            || m.updateStatus == SM_SETTINGS_UPDATE_FAILED
            || m.updateStatus == SM_SETTINGS_UPDATE_SWITCH;
        if ((m.updateVersion != nil) != wantsVersion
            || (requiresDetail && m.updateDetail == nil)
            || (m.updateDetail != nil && !allowsDetail)) {
            ok = false;
        }
    }
    m.gapInner = sm_read_i32_ok(&r, &ok);
    m.gapTop = sm_read_i32_ok(&r, &ok);
    m.gapBottom = sm_read_i32_ok(&r, &ok);
    m.gapLeft = sm_read_i32_ok(&r, &ok);
    m.gapRight = sm_read_i32_ok(&r, &ok);
    m.maxWidth = sm_read_i32_ok(&r, &ok);
    m.maxHeight = sm_read_i32_ok(&r, &ok);
    m.rulesRevision = sm_read_u64_ok(&r, &ok);
    m.shortcutModifier = sm_read_nsstring_ok(&r, &ok);
    m.shortcutOptionKey = sm_settings_read_max(&r, &ok, (uint8_t)SM_OPTION_KEY_RIGHT);
    m.runningModifier = sm_read_opt_nsstring_ok(&r, &ok);
    m.secureInputLabel = sm_read_opt_nsstring_ok(&r, &ok);
    m.secureInputPauses = sm_settings_read_bool(&r, &ok);
    m.recorderState = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_RECORDER_REFUSED);
    m.recorderSeq = sm_read_u32_ok(&r, &ok);
    m.recorderCommand = sm_read_opt_nsstring_ok(&r, &ok);
    m.recorderMessage = sm_read_opt_nsstring_ok(&r, &ok);
    if (!ok) {
        return nil;
    }

    uint16_t activeCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_ACTIVE_WS);
    NSMutableArray<NSNumber *> *active = [[NSMutableArray alloc] initWithCapacity:activeCount];
    for (uint16_t i = 0; ok && i < activeCount; i++) {
        uint8_t raw = sm_settings_read_ws(&r, &ok);
        [active addObject:@(raw)];
    }
    m.activeWorkspaces = active;

    uint16_t displayCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_DISPLAYS);
    NSMutableArray<SmSettingsDisplay *> *displays = [[NSMutableArray alloc] initWithCapacity:displayCount];
    for (uint16_t i = 0; ok && i < displayCount; i++) {
        SmSettingsDisplay *d = [[SmSettingsDisplay alloc] init];
        d.selector = sm_read_nsstring_ok(&r, &ok);
        d.label = sm_read_nsstring_ok(&r, &ok);
        d.title = sm_read_nsstring_ok(&r, &ok);
        d.caption = sm_read_nsstring_ok(&r, &ok);
        d.isBuiltin = sm_settings_read_bool(&r, &ok);
        d.connected = sm_settings_read_bool(&r, &ok);
        d.width = sm_read_i32_ok(&r, &ok);
        d.height = sm_read_i32_ok(&r, &ok);
        [displays addObject:d];
    }
    m.displays = displays;

    uint16_t wsCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_WORKSPACES);
    NSMutableArray<SmSettingsWorkspace *> *workspaces = [[NSMutableArray alloc] initWithCapacity:wsCount];
    bool seen_ws[SM_WORKSPACE_MAX + 1u];
    memset(seen_ws, 0, sizeof(seen_ws));
    for (uint16_t i = 0; ok && i < wsCount; i++) {
        SmSettingsWorkspace *ws = [[SmSettingsWorkspace alloc] init];
        uint8_t raw = sm_settings_read_ws(&r, &ok);
        ws.raw = raw;
        if (ok && raw <= SM_WORKSPACE_MAX) {
            if (seen_ws[raw]) {
                ok = false;
            } else {
                seen_ws[raw] = true;
            }
        }
        ws.label = sm_read_nsstring_ok(&r, &ok);
        ws.isNamed = sm_settings_read_bool(&r, &ok);
        ws.isActive = sm_settings_read_bool(&r, &ok);
        ws.assignedSelector = sm_read_nsstring_ok(&r, &ok);
        ws.defaultSelector = sm_read_nsstring_ok(&r, &ok);
        ws.assignedConnected = sm_settings_read_bool(&r, &ok);
        ws.switchHint = sm_read_opt_nsstring_ok(&r, &ok);
        uint16_t launchCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_LAUNCHES);
        NSMutableArray<NSString *> *launches = [[NSMutableArray alloc] initWithCapacity:launchCount];
        for (uint16_t k = 0; ok && k < launchCount; k++) {
            [launches addObject:sm_read_nsstring_ok(&r, &ok)];
        }
        ws.launches = launches;
        [workspaces addObject:ws];
    }
    m.workspaces = workspaces;

    uint16_t ruleCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_RULES);
    NSMutableArray<SmSettingsRule *> *rules = [[NSMutableArray alloc] initWithCapacity:ruleCount];
    NSMutableSet<NSNumber *> *seenRules = [[NSMutableSet alloc] initWithCapacity:ruleCount];
    for (uint16_t i = 0; ok && i < ruleCount; i++) {
        SmSettingsRule *rule = [[SmSettingsRule alloc] init];
        rule.index = sm_read_u32_ok(&r, &ok);
        if (ok) {
            NSNumber *key = @(rule.index);
            if ([seenRules containsObject:key]) {
                ok = false;
            } else {
                [seenRules addObject:key];
            }
        }
        rule.bundleId = sm_read_opt_nsstring_ok(&r, &ok);
        rule.exactTitle = sm_read_opt_nsstring_ok(&r, &ok);
        rule.titleContains = sm_read_opt_nsstring_ok(&r, &ok);
        rule.action = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_RULE_IGNORE);
        rule.workspace = sm_read_u8_ok(&r, &ok);
        if (rule.action == SM_SETTINGS_RULE_ROUTE) {
            if (rule.workspace < 1u || rule.workspace > SM_WORKSPACE_MAX) {
                ok = false;
            }
        } else if (rule.workspace != SM_WORKSPACE_NONE) {
            ok = false;
        }
        rule.everyWindow = sm_settings_read_bool(&r, &ok);
        [rules addObject:rule];
    }
    m.rules = rules;

    uint16_t floatCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_DEFAULT_FLOATS);
    NSMutableArray<SmSettingsDefaultFloat *> *floats = [[NSMutableArray alloc] initWithCapacity:floatCount];
    for (uint16_t i = 0; ok && i < floatCount; i++) {
        SmSettingsDefaultFloat *f = [[SmSettingsDefaultFloat alloc] init];
        f.bundleId = sm_read_nsstring_ok(&r, &ok);
        f.overrideMode = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_DEFAULT_OTHER);
        [floats addObject:f];
    }
    m.defaultFloats = floats;

    uint16_t shortcutCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_SHORTCUTS);
    NSMutableArray<SmSettingsShortcut *> *shortcuts = [[NSMutableArray alloc] initWithCapacity:shortcutCount];
    for (uint16_t i = 0; ok && i < shortcutCount; i++) {
        SmSettingsShortcut *sc = [[SmSettingsShortcut alloc] init];
        sc.section = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_SHORTCUT_SEC_TILING);
        sc.recordable = sm_settings_read_bool(&r, &ok);
        sc.isCustom = sm_settings_read_bool(&r, &ok);
        sc.isPausedSecure = sm_settings_read_bool(&r, &ok);
        sc.command = sm_read_nsstring_ok(&r, &ok);
        sc.title = sm_read_nsstring_ok(&r, &ok);
        sc.subtitle = sm_read_opt_nsstring_ok(&r, &ok);
        uint8_t capCount = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_MAX_KEYCAPS);
        NSMutableArray<NSString *> *caps = [[NSMutableArray alloc] initWithCapacity:capCount];
        for (uint8_t k = 0; ok && k < capCount; k++) {
            [caps addObject:sm_read_nsstring_ok(&r, &ok)];
        }
        sc.keycaps = caps;
        [shortcuts addObject:sc];
    }
    m.shortcuts = shortcuts;

    uint16_t labCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_LABS);
    NSMutableArray<SmSettingsLab *> *labs = [[NSMutableArray alloc] initWithCapacity:labCount];
    for (uint16_t i = 0; ok && i < labCount; i++) {
        SmSettingsLab *lab = [[SmSettingsLab alloc] init];
        lab.key = sm_read_nsstring_ok(&r, &ok);
        lab.slug = sm_read_nsstring_ok(&r, &ok);
        lab.group = sm_read_nsstring_ok(&r, &ok);
        lab.title = sm_read_nsstring_ok(&r, &ok);
        lab.subtitle = sm_read_nsstring_ok(&r, &ok);
        lab.enabled = sm_settings_read_bool(&r, &ok);
        lab.supported = sm_settings_read_bool(&r, &ok);
        [labs addObject:lab];
    }
    m.labs = labs;

    if (ok && (m.flags1 & SM_SETTINGS_F1_ACTIVITY_LOADED) != 0) {
        SmSettingsActivity *a = [[SmSettingsActivity alloc] init];
        a.readError = sm_read_opt_nsstring_ok(&r, &ok);
        a.totalEvents = sm_read_u64_ok(&r, &ok);
        a.starts = sm_read_u64_ok(&r, &ok);
        a.restores = sm_read_u64_ok(&r, &ok);
        a.restoreFailures = sm_read_u64_ok(&r, &ok);
        a.recalled = sm_read_u64_ok(&r, &ok);
        a.wrongPlacements = sm_read_u64_ok(&r, &ok);
        a.anomalyCount = sm_read_u64_ok(&r, &ok);
        a.openAnomalies = sm_read_u64_ok(&r, &ok);
        a.topAnomalyLabel = sm_read_opt_nsstring_ok(&r, &ok);
        a.topAnomalyCount = sm_read_u64_ok(&r, &ok);
        a.lastSnapshotAge = sm_read_opt_nsstring_ok(&r, &ok);
        a.previewRssBytes = sm_read_u64_ok(&r, &ok);
        a.previewFdCount = sm_read_u32_ok(&r, &ok);
        uint16_t recentCount = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_ACTIVITY);
        NSMutableArray<SmSettingsActivityItem *> *recent = [[NSMutableArray alloc] initWithCapacity:recentCount];
        for (uint16_t i = 0; ok && i < recentCount; i++) {
            SmSettingsActivityItem *item = [[SmSettingsActivityItem alloc] init];
            item.tone = sm_settings_read_max(&r, &ok, (uint8_t)SM_SETTINGS_TONE_WARNING);
            item.title = sm_read_nsstring_ok(&r, &ok);
            item.detail = sm_read_nsstring_ok(&r, &ok);
            item.age = sm_read_nsstring_ok(&r, &ok);
            [recent addObject:item];
        }
        a.recent = recent;
        m.activity = a;
    }
    if (!ok || sm_reader_remaining(&r) != 0) {
        return nil;
    }
    return m;
}

SM_TEST_HOOK int32_t spaceman_mac_test_settings_decode(
    const uint8_t *payload, uint64_t payload_len,
    uint32_t *out_counts, uint64_t out_cap
) {
    if (payload == NULL && payload_len > 0) {
        return SM_ERR_INVALID;
    }
    if (out_counts != NULL && out_cap < 10) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    @autoreleasepool {
        SmSettingsModel *m = sm_settings_decode(payload, (size_t)payload_len);
        if (m == nil) {
            return SM_ERR_INVALID;
        }
        if (out_counts != NULL) {
            for (uint64_t i = 0; i < 10; i++) {
                out_counts[i] = 0;
            }
            out_counts[0] = m.op;
            out_counts[1] = m.pane;
            if (m.op != SM_SETTINGS_OP_CLOSE) {
                out_counts[2] = (uint32_t)m.activeWorkspaces.count;
                out_counts[3] = (uint32_t)m.displays.count;
                out_counts[4] = (uint32_t)m.workspaces.count;
                out_counts[5] = (uint32_t)m.rules.count;
                out_counts[6] = (uint32_t)m.defaultFloats.count;
                out_counts[7] = (uint32_t)m.shortcuts.count;
                out_counts[8] = (uint32_t)m.labs.count;
                out_counts[9] = (uint32_t)m.activity.recent.count;
            }
        }
    }
    return SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Emitters                                                                  */
/* ------------------------------------------------------------------------- */

void sm_settings_buf_begin(SmBuf *b, uint8_t cmd) {
    sm_buf_init(b, false);
    sm_buf_put_u8(b, cmd);
}

void sm_settings_buf_put_nsstring(SmBuf *b, NSString *s) {
    NSData *data = [(s != nil ? s : @"") dataUsingEncoding:NSUTF8StringEncoding];
    if (s.length > 0 && data == nil) {
        /* Unpaired surrogates: fail closed rather than silently sending "". */
        b->oom = true;
        return;
    }
    sm_buf_put_str(b, (const char *)data.bytes, (size_t)data.length);
}

void sm_settings_buf_put_opt_nsstring(SmBuf *b, NSString *s) {
    if (s == nil) {
        sm_buf_put_u8(b, 0u);
        return;
    }
    sm_buf_put_u8(b, 1u);
    sm_settings_buf_put_nsstring(b, s);
}

void sm_settings_build_u8(SmBuf *b, uint8_t cmd, uint8_t value) {
    sm_settings_buf_begin(b, cmd);
    sm_buf_put_u8(b, value);
}

void sm_settings_build_str(SmBuf *b, uint8_t cmd, NSString *value) {
    sm_settings_buf_begin(b, cmd);
    sm_settings_buf_put_nsstring(b, value);
}

void sm_settings_build_u8_str(SmBuf *b, uint8_t cmd, uint8_t tag, NSString *value) {
    sm_settings_buf_begin(b, cmd);
    sm_buf_put_u8(b, tag);
    sm_settings_buf_put_nsstring(b, value);
}

void sm_settings_build_str_u8(SmBuf *b, uint8_t cmd, NSString *value, uint8_t tag) {
    sm_settings_buf_begin(b, cmd);
    sm_settings_buf_put_nsstring(b, value);
    sm_buf_put_u8(b, tag);
}

void sm_settings_build_toggle_ws_launch(SmBuf *b, uint8_t ws, NSString *bundle_id) {
    sm_settings_buf_begin(b, (uint8_t)SM_SETTINGS_CMD_TOGGLE_WS_LAUNCH);
    sm_buf_put_u8(b, ws);
    sm_settings_buf_put_opt_nsstring(b, bundle_id);
}

void sm_settings_build_spacing(
    SmBuf *b, int32_t inner, int32_t top, int32_t bottom, int32_t left, int32_t right,
    int32_t max_w, int32_t max_h
) {
    sm_settings_buf_begin(b, (uint8_t)SM_SETTINGS_CMD_SET_SPACING);
    sm_buf_put_i32(b, inner);
    sm_buf_put_i32(b, top);
    sm_buf_put_i32(b, bottom);
    sm_buf_put_i32(b, left);
    sm_buf_put_i32(b, right);
    sm_buf_put_i32(b, max_w);
    sm_buf_put_i32(b, max_h);
}

void sm_settings_build_record_shortcut(
    SmBuf *b, NSString *command, uint16_t key_code, uint8_t mods, NSString *chars
) {
    sm_settings_buf_begin(b, (uint8_t)SM_SETTINGS_CMD_RECORD_SHORTCUT);
    sm_settings_buf_put_nsstring(b, command);
    sm_buf_put_u16(b, key_code);
    sm_buf_put_u8(b, (uint8_t)(mods & SM_SETTINGS_MOD_ALL));
    sm_settings_buf_put_nsstring(b, chars != nil ? chars : @"");
}

void sm_settings_build_add_rule(
    SmBuf *b, NSString *bundle, NSString *title_contains, uint8_t action, uint8_t ws
) {
    sm_settings_buf_begin(b, (uint8_t)SM_SETTINGS_CMD_ADD_RULE);
    sm_settings_buf_put_nsstring(b, bundle);
    sm_settings_buf_put_opt_nsstring(b, title_contains);
    sm_buf_put_u8(b, action);
    sm_buf_put_u8(b, action == SM_SETTINGS_RULE_ROUTE ? ws : 0u);
}

void sm_settings_build_update_rule(
    SmBuf *b, uint32_t index, uint64_t revision, NSString *title_contains,
    uint8_t action, uint8_t ws, uint8_t keep_title
) {
    sm_settings_buf_begin(b, (uint8_t)SM_SETTINGS_CMD_UPDATE_RULE);
    sm_buf_put_u32(b, index);
    sm_buf_put_u64(b, revision);
    sm_settings_buf_put_opt_nsstring(b, title_contains);
    sm_buf_put_u8(b, action);
    sm_buf_put_u8(b, action == SM_SETTINGS_RULE_ROUTE ? ws : 0u);
    sm_buf_put_u8(b, keep_title);
}

void sm_settings_build_remove_rule(SmBuf *b, uint32_t index, uint64_t revision) {
    sm_settings_buf_begin(b, (uint8_t)SM_SETTINGS_CMD_REMOVE_RULE);
    sm_buf_put_u32(b, index);
    sm_buf_put_u64(b, revision);
}

bool sm_settings_buf_send(SmBuf *b) {
    bool sent = false;
    if (g_sm_settings_preview_emit_suppressed) {
        sent = false;
    } else if (!b->oom && b->len > 0 && b->len <= SM_EVENT_MAX_PAYLOAD) {
        sent = sm_event_push((uint16_t)SM_EVENT_SETTINGS_ACTION, 0, b->data, (uint32_t)b->len, true);
    } else if (!b->oom && b->len > SM_EVENT_MAX_PAYLOAD) {
        sm_log("settings: action payload of %zu bytes exceeds the event limit; dropped", b->len);
    }
    sm_buf_free(b);
    return sent;
}

bool sm_settings_emit(uint8_t cmd) {
    SmBuf b;
    sm_settings_buf_begin(&b, cmd);
    return sm_settings_buf_send(&b);
}

bool sm_settings_emit_u8(uint8_t cmd, uint8_t value) {
    SmBuf b;
    sm_settings_build_u8(&b, cmd, value);
    return sm_settings_buf_send(&b);
}

static int32_t sm_settings_test_copy_buf(
    SmBuf *b, bool enforce_event_limit, uint8_t *out, uint64_t out_cap, uint64_t *out_len
) {
    if (b->oom || (enforce_event_limit && (b->len == 0u || b->len > SM_EVENT_MAX_PAYLOAD))) {
        sm_buf_free(b);
        return SM_ERR_FAILED;
    }
    if (out_len != NULL) {
        *out_len = (uint64_t)b->len;
    }
    if (b->len > 0u && (out == NULL || out_cap < (uint64_t)b->len)) {
        sm_buf_free(b);
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (b->data != NULL && b->len > 0u) {
        memcpy(out, b->data, b->len);
    }
    sm_buf_free(b);
    return SM_OK;
}

SM_TEST_HOOK int32_t spaceman_mac_test_settings_decode_fields(
    const uint8_t *payload, uint64_t payload_len,
    uint8_t *out, uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len != NULL) {
        *out_len = 0u;
    }
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmSettingsModel *m = sm_settings_decode(payload, (size_t)payload_len);
        if (m == nil) {
            return SM_ERR_INVALID;
        }
        SmBuf b;
        sm_buf_init(&b, false);
        sm_buf_put_header(&b, (uint16_t)SM_WIRE_SETTINGS);
        sm_buf_put_u8(&b, m.op);
        if (m.op == SM_SETTINGS_OP_CLOSE) {
            return sm_settings_test_copy_buf(&b, false, out, out_cap, out_len);
        }
        sm_buf_put_u8(&b, m.pane);
        sm_buf_put_u8(&b, m.appearance);
        sm_buf_put_u8(&b, m.flags0);
        sm_buf_put_u8(&b, m.flags1);
        sm_buf_put_u8(&b, m.previewOverlay);
        sm_settings_buf_put_opt_nsstring(&b, m.highlightSlug);
        sm_settings_buf_put_nsstring(&b, m.version);
        sm_settings_buf_put_nsstring(&b, m.configPath);
        sm_settings_buf_put_nsstring(&b, m.configDisplayPath);
        sm_settings_buf_put_nsstring(&b, m.journalDisplayPath);
        sm_settings_buf_put_nsstring(&b, m.permissionListName);
        sm_buf_put_u8(&b, m.errorKind);
        sm_settings_buf_put_opt_nsstring(&b, m.errorBanner);
        sm_buf_put_u8(&b, m.loginStatus);
        sm_settings_buf_put_opt_nsstring(&b, m.loginError);
        sm_buf_put_u8(&b, m.hudStyle);
        sm_buf_put_u8(&b, m.hudPosition);
        sm_buf_put_u8(&b, m.menuBarIcon);
        sm_buf_put_u8(&b, m.mouseFollows);
        sm_buf_put_u8(&b, m.layoutMode);
        sm_buf_put_u8(&b, m.swipeFingers);
        sm_buf_put_u8(&b, m.swipeThreshold);
        sm_buf_put_u8(&b, m.updateStatus);
        sm_buf_put_u8(&b, m.updateChannel);
        sm_buf_put_u8(&b, m.stampedChannel);
        sm_settings_buf_put_opt_nsstring(&b, m.updateVersion);
        sm_settings_buf_put_opt_nsstring(&b, m.updateDetail);
        if (m.updateStatus == SM_SETTINGS_UPDATE_SWITCH) {
            sm_settings_buf_put_opt_nsstring(&b, m.updateSwitchSha256);
        }
        sm_buf_put_i32(&b, m.gapInner);
        sm_buf_put_i32(&b, m.gapTop);
        sm_buf_put_i32(&b, m.gapBottom);
        sm_buf_put_i32(&b, m.gapLeft);
        sm_buf_put_i32(&b, m.gapRight);
        sm_buf_put_i32(&b, m.maxWidth);
        sm_buf_put_i32(&b, m.maxHeight);
        sm_buf_put_u64(&b, m.rulesRevision);
        sm_settings_buf_put_nsstring(&b, m.shortcutModifier);
        sm_buf_put_u8(&b, m.shortcutOptionKey);
        sm_settings_buf_put_opt_nsstring(&b, m.runningModifier);
        sm_settings_buf_put_opt_nsstring(&b, m.secureInputLabel);
        sm_buf_put_u8(&b, m.secureInputPauses ? 1u : 0u);
        sm_buf_put_u8(&b, m.recorderState);
        sm_buf_put_u32(&b, m.recorderSeq);
        sm_settings_buf_put_opt_nsstring(&b, m.recorderCommand);
        sm_settings_buf_put_opt_nsstring(&b, m.recorderMessage);

        sm_buf_put_u16(&b, (uint16_t)m.activeWorkspaces.count);
        for (NSNumber *raw in m.activeWorkspaces) {
            sm_buf_put_u8(&b, raw.unsignedCharValue);
        }

        sm_buf_put_u16(&b, (uint16_t)m.displays.count);
        for (SmSettingsDisplay *d in m.displays) {
            sm_settings_buf_put_nsstring(&b, d.selector);
            sm_settings_buf_put_nsstring(&b, d.label);
            sm_settings_buf_put_nsstring(&b, d.title);
            sm_settings_buf_put_nsstring(&b, d.caption);
            sm_buf_put_u8(&b, d.isBuiltin ? 1u : 0u);
            sm_buf_put_u8(&b, d.connected ? 1u : 0u);
            sm_buf_put_i32(&b, d.width);
            sm_buf_put_i32(&b, d.height);
        }

        sm_buf_put_u16(&b, (uint16_t)m.workspaces.count);
        for (SmSettingsWorkspace *ws in m.workspaces) {
            sm_buf_put_u8(&b, ws.raw);
            sm_settings_buf_put_nsstring(&b, ws.label);
            sm_buf_put_u8(&b, ws.isNamed ? 1u : 0u);
            sm_buf_put_u8(&b, ws.isActive ? 1u : 0u);
            sm_settings_buf_put_nsstring(&b, ws.assignedSelector);
            sm_settings_buf_put_nsstring(&b, ws.defaultSelector);
            sm_buf_put_u8(&b, ws.assignedConnected ? 1u : 0u);
            sm_settings_buf_put_opt_nsstring(&b, ws.switchHint);
            sm_buf_put_u16(&b, (uint16_t)ws.launches.count);
            for (NSString *bid in ws.launches) {
                sm_settings_buf_put_nsstring(&b, bid);
            }
        }

        sm_buf_put_u16(&b, (uint16_t)m.rules.count);
        for (SmSettingsRule *rule in m.rules) {
            sm_buf_put_u32(&b, rule.index);
            sm_settings_buf_put_opt_nsstring(&b, rule.bundleId);
            sm_settings_buf_put_opt_nsstring(&b, rule.exactTitle);
            sm_settings_buf_put_opt_nsstring(&b, rule.titleContains);
            sm_buf_put_u8(&b, rule.action);
            sm_buf_put_u8(&b, rule.workspace);
            sm_buf_put_u8(&b, rule.everyWindow ? 1u : 0u);
        }

        sm_buf_put_u16(&b, (uint16_t)m.defaultFloats.count);
        for (SmSettingsDefaultFloat *f in m.defaultFloats) {
            sm_settings_buf_put_nsstring(&b, f.bundleId);
            sm_buf_put_u8(&b, f.overrideMode);
        }

        sm_buf_put_u16(&b, (uint16_t)m.shortcuts.count);
        for (SmSettingsShortcut *sc in m.shortcuts) {
            sm_buf_put_u8(&b, sc.section);
            sm_buf_put_u8(&b, sc.recordable ? 1u : 0u);
            sm_buf_put_u8(&b, sc.isCustom ? 1u : 0u);
            sm_buf_put_u8(&b, sc.isPausedSecure ? 1u : 0u);
            sm_settings_buf_put_nsstring(&b, sc.command);
            sm_settings_buf_put_nsstring(&b, sc.title);
            sm_settings_buf_put_opt_nsstring(&b, sc.subtitle);
            sm_buf_put_u8(&b, (uint8_t)sc.keycaps.count);
            for (NSString *cap in sc.keycaps) {
                sm_settings_buf_put_nsstring(&b, cap);
            }
        }

        sm_buf_put_u16(&b, (uint16_t)m.labs.count);
        for (SmSettingsLab *lab in m.labs) {
            sm_settings_buf_put_nsstring(&b, lab.key);
            sm_settings_buf_put_nsstring(&b, lab.slug);
            sm_settings_buf_put_nsstring(&b, lab.group);
            sm_settings_buf_put_nsstring(&b, lab.title);
            sm_settings_buf_put_nsstring(&b, lab.subtitle);
            sm_buf_put_u8(&b, lab.enabled ? 1u : 0u);
            sm_buf_put_u8(&b, lab.supported ? 1u : 0u);
        }

        if ((m.flags1 & SM_SETTINGS_F1_ACTIVITY_LOADED) != 0 && m.activity != nil) {
            SmSettingsActivity *a = m.activity;
            sm_settings_buf_put_opt_nsstring(&b, a.readError);
            sm_buf_put_u64(&b, a.totalEvents);
            sm_buf_put_u64(&b, a.starts);
            sm_buf_put_u64(&b, a.restores);
            sm_buf_put_u64(&b, a.restoreFailures);
            sm_buf_put_u64(&b, a.recalled);
            sm_buf_put_u64(&b, a.wrongPlacements);
            sm_buf_put_u64(&b, a.anomalyCount);
            sm_buf_put_u64(&b, a.openAnomalies);
            sm_settings_buf_put_opt_nsstring(&b, a.topAnomalyLabel);
            sm_buf_put_u64(&b, a.topAnomalyCount);
            sm_settings_buf_put_opt_nsstring(&b, a.lastSnapshotAge);
            sm_buf_put_u64(&b, a.previewRssBytes);
            sm_buf_put_u32(&b, a.previewFdCount);
            sm_buf_put_u16(&b, (uint16_t)a.recent.count);
            for (SmSettingsActivityItem *item in a.recent) {
                sm_buf_put_u8(&b, item.tone);
                sm_settings_buf_put_nsstring(&b, item.title);
                sm_settings_buf_put_nsstring(&b, item.detail);
                sm_settings_buf_put_nsstring(&b, item.age);
            }
        }
        return sm_settings_test_copy_buf(&b, false, out, out_cap, out_len);
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_settings_emit_action(
    uint8_t cmd,
    const uint8_t *args, uint64_t args_len,
    uint8_t *out, uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len != NULL) {
        *out_len = 0u;
    }
    if (args == NULL && args_len > 0u) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmReader r;
        sm_reader_init(&r, args, (size_t)args_len);
        bool ok = true;
        SmBuf b;
        memset(&b, 0, sizeof(b));
        bool built = false;
        switch (cmd) {
            case SM_SETTINGS_CMD_CLOSED:
            case SM_SETTINGS_CMD_TOGGLE_AUTOMATIC:
            case SM_SETTINGS_CMD_OPEN_ACCESSIBILITY:
            case SM_SETTINGS_CMD_TOGGLE_LAUNCH_AT_LOGIN:
            case SM_SETTINGS_CMD_OPEN_LOGIN_ITEMS:
            case SM_SETTINGS_CMD_OPEN_CONFIG:
            case SM_SETTINGS_CMD_REVEAL_CONFIG:
            case SM_SETTINGS_CMD_QUIT:
            case SM_SETTINGS_CMD_RESET_SHORTCUTS:
            case SM_SETTINGS_CMD_SAVE_SNAPSHOT:
            case SM_SETTINGS_CMD_REVEAL_JOURNAL:
            case SM_SETTINGS_CMD_REFRESH_ACTIVITY:
            case SM_SETTINGS_CMD_DISMISS_ERROR:
            case SM_SETTINGS_CMD_CHECK_UPDATES:
            case SM_SETTINGS_CMD_INSTALL_UPDATE:
            case SM_SETTINGS_CMD_DOWNLOAD_UPDATE:
            case SM_SETTINGS_CMD_RUN_SETUP:
                if (sm_reader_remaining(&r) == 0u) {
                    sm_settings_buf_begin(&b, cmd);
                    built = true;
                }
                break;
            case SM_SETTINGS_CMD_SELECT_PANE:
            case SM_SETTINGS_CMD_SET_PAUSE_ON_BUILTIN:
            case SM_SETTINGS_CMD_SET_HUD_MODE:
            case SM_SETTINGS_CMD_SET_HUD_POSITION:
            case SM_SETTINGS_CMD_SET_MENU_BAR_ICON:
            case SM_SETTINGS_CMD_SET_MOUSE_FOLLOWS:
            case SM_SETTINGS_CMD_SET_LAYOUT:
            case SM_SETTINGS_CMD_SET_PER_DISPLAY_WS:
            case SM_SETTINGS_CMD_SET_SWIPE_MODE:
            case SM_SETTINGS_CMD_SET_SWIPE_THRESHOLD:
            case SM_SETTINGS_CMD_SET_UPDATE_CHANNEL:
            case SM_SETTINGS_CMD_SET_SHORTCUT_OPTION_KEY: {
                uint8_t v = sm_read_u8_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_u8(&b, cmd, v);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_SET_SPACING: {
                int32_t inner = sm_read_i32_ok(&r, &ok);
                int32_t top = sm_read_i32_ok(&r, &ok);
                int32_t bottom = sm_read_i32_ok(&r, &ok);
                int32_t left = sm_read_i32_ok(&r, &ok);
                int32_t right = sm_read_i32_ok(&r, &ok);
                int32_t max_w = sm_read_i32_ok(&r, &ok);
                int32_t max_h = sm_read_i32_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_spacing(&b, inner, top, bottom, left, right, max_w, max_h);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_SET_WORKSPACE_MONITOR:
            case SM_SETTINGS_CMD_SET_RECORDING: {
                uint8_t tag = sm_read_u8_ok(&r, &ok);
                NSString *s = sm_read_nsstring_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_u8_str(&b, cmd, tag, s);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_TOGGLE_WS_LAUNCH: {
                uint8_t ws = sm_read_u8_ok(&r, &ok);
                NSString *bid = sm_read_opt_nsstring_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_toggle_ws_launch(&b, ws, bid);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_ADD_RULE: {
                NSString *bundle = sm_read_nsstring_ok(&r, &ok);
                NSString *title = sm_read_opt_nsstring_ok(&r, &ok);
                uint8_t action = sm_read_u8_ok(&r, &ok);
                uint8_t ws = sm_read_u8_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_add_rule(&b, bundle, title, action, ws);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_UPDATE_RULE: {
                uint32_t index = sm_read_u32_ok(&r, &ok);
                uint64_t rev = sm_read_u64_ok(&r, &ok);
                NSString *title = sm_read_opt_nsstring_ok(&r, &ok);
                uint8_t action = sm_read_u8_ok(&r, &ok);
                uint8_t ws = sm_read_u8_ok(&r, &ok);
                uint8_t keep = sm_read_u8_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_update_rule(&b, index, rev, title, action, ws, keep);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_REMOVE_RULE: {
                uint32_t index = sm_read_u32_ok(&r, &ok);
                uint64_t rev = sm_read_u64_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_remove_rule(&b, index, rev);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_SET_DEFAULT_FLOAT:
            case SM_SETTINGS_CMD_SET_LAB: {
                NSString *s = sm_read_nsstring_ok(&r, &ok);
                uint8_t tag = sm_read_u8_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_str_u8(&b, cmd, s, tag);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_SET_SHORTCUT_MODIFIER:
            case SM_SETTINGS_CMD_UNBIND_SHORTCUT:
            case SM_SETTINGS_CMD_CONFIRM_UPDATE_SWITCH: {
                NSString *s = sm_read_nsstring_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_str(&b, cmd, s);
                    built = true;
                }
                break;
            }
            case SM_SETTINGS_CMD_RECORD_SHORTCUT: {
                NSString *command = sm_read_nsstring_ok(&r, &ok);
                uint16_t key_code = sm_read_u16_ok(&r, &ok);
                uint8_t mods = sm_read_u8_ok(&r, &ok);
                NSString *chars = sm_read_nsstring_ok(&r, &ok);
                if (ok && sm_reader_remaining(&r) == 0u) {
                    sm_settings_build_record_shortcut(&b, command, key_code, mods, chars);
                    built = true;
                }
                break;
            }
            case 255u: {
                if (sm_reader_remaining(&r) == 0u) {
                    unichar bad = 0xD800u;
                    NSString *unpaired = [[NSString alloc] initWithCharacters:&bad length:1u];
                    sm_settings_build_str(&b, (uint8_t)SM_SETTINGS_CMD_SET_SHORTCUT_MODIFIER, unpaired);
                    built = true;
                }
                break;
            }
            default:
                break;
        }
        if (!built) {
            return SM_ERR_INVALID;
        }
        return sm_settings_test_copy_buf(&b, true, out, out_cap, out_len);
    }
}

/* ------------------------------------------------------------------------- */
/* Search catalog                                                            */
/* ------------------------------------------------------------------------- */

@interface SmSearchItem : NSObject
@property(nonatomic, assign) NSInteger pane;
@property(nonatomic, copy) NSString *slug;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *context;
@property(nonatomic, copy) NSString *haystack;
@end

@implementation SmSearchItem
@end

typedef struct SmSearchSpec {
    int pane;
    const char *slug;
    const char *title;
    const char *section;
    const char *aliases;
} SmSearchSpec;

/* Slugs are the canonical `DeepLink` features (so `spaceman://` links and search land on
 * the same anchors), plus a few search-only rows. */
static const SmSearchSpec kSmSearchSpecs[] = {
    { 0, "tiling", "Automatic tiling", "General", "tile tiling auto automatic arrange enable disable" },
    { 0, "login", "Launch at login", "General", "startup login items boot open at login" },
    { 0, "pause-on-builtin-display", "Pause on built-in display", "General", "laptop internal builtin screen pause clamshell" },
    { 0, "accessibility", "Accessibility permission", "General", "permission privacy trust allow" },
    { 0, "hud", "Workspace indicator", "Interface", "hud overlay icons layouts indicator pill" },
    { 0, "indicator-position", "Indicator position", "Interface", "hud top bottom position" },
    { 0, "menu-bar-icon", "Menu bar icon", "Interface", "status item menubar compact hide" },
    { 0, "mouse-follows-focus", "Mouse follows focus", "Navigation", "pointer cursor warp jump" },
    { 0, "updates", "Updates", "Updates", "check update version beta install restart download" },
    { 0, "config", "config.toml", "Configuration", "configuration file edit toml finder settings file" },
    { 0, "setup-tour", "Setup tour", "Configuration", "onboarding welcome setup tour arrange tutorial try it" },
    { 0, "quit", "Quit Spaceman", "Configuration", "exit close restore parked" },
    { 1, "layout", "Tiling layout", "Arrangement", "dwindle columns bsp split layout mode" },
    { 1, "gaps", "Between windows", "Window gaps", "gap gaps window gaps inner spacing padding margin" },
    { 1, "gaps-edges", "Screen edges", "Window gaps", "gap gaps outer margin edges padding top bottom left right customize separately" },
    { 1, "max-width", "Maximum width", "Lone window", "lone single ultrawide center width cap" },
    { 1, "single-window-height", "Maximum height", "Lone window", "lone single height cap" },
    { 2, "per-display-workspaces", "Separate workspaces per display", "Workspaces", "monitor screen display per display" },
    { 2, "displays", "Workspace displays", "Workspaces", "assign monitor monitors display move launch apps open" },
    { 3, "rules", "Apps by workspace", "Rules", "rules route assign app workspace map" },
    { 3, "rules-floating", "Floating apps", "Rules", "float pin ignore rules floating" },
    { 3, "rules-defaults", "Floating by default", "Rules", "default float tile pin utilities" },
    { 4, "hotkeys", "Workspace shortcuts", "Shortcuts", "modifier option hyper keys hotkeys keybindings control" },
    { 4, "option-key", "Option key", "Shortcuts", "left right both option alt altgr accents symbols option_key" },
    { 4, "reset-shortcuts", "Reset shortcuts", "Shortcuts", "defaults custom bindings reset" },
    { 4, "trackpad-swipe", "Workspace swipe", "Trackpad", "trackpad gesture fingers swipe" },
    { 4, "swipe-distance", "Swipe distance", "Trackpad", "trackpad threshold distance sensitivity" },
    { 4, "shortcuts-switch", "Switch & move shortcuts", "Shortcuts", "keyboard switch move workspace back and forth" },
    { 4, "shortcuts-tiling", "Tiling & window shortcuts", "Shortcuts", "keyboard focus resize float fullscreen swap" },
    { 5, "doctor", "Health", "Activity", "activity doctor restores anomalies memory files stats" },
    { 5, "activity-recent", "Recent activity", "Activity", "journal events log history" },
    { 5, "journal", "Journal", "Diagnostics", "log jsonl diagnostics finder" },
    { 5, "snapshot", "Diagnostic snapshot", "Diagnostics", "save snapshot diagnostics report" },
};

static const char *const kSmSearchCurated[] = {
    "tiling", "hud", "layout", "gaps", "rules", "hotkeys", "trackpad-swipe", "doctor",
};

static NSArray<SmSearchItem *> *sm_search_catalog(SmSettingsModel *m) {
    NSMutableArray<SmSearchItem *> *items = [[NSMutableArray alloc] init];
    size_t n = sizeof(kSmSearchSpecs) / sizeof(kSmSearchSpecs[0]);
    for (size_t i = 0; i < n; i++) {
        const SmSearchSpec *spec = &kSmSearchSpecs[i];
        SmSearchItem *item = [[SmSearchItem alloc] init];
        item.pane = spec->pane;
        item.slug = [NSString stringWithUTF8String:spec->slug];
        item.title = [NSString stringWithUTF8String:spec->title];
        NSString *section = [NSString stringWithUTF8String:spec->section];
        NSString *paneTitle = sm_settings_pane_title(spec->pane);
        item.context = [section isEqualToString:paneTitle] ? paneTitle
                                                           : [NSString stringWithFormat:@"%@ › %@", paneTitle, section];
        item.haystack = [[NSString stringWithFormat:@"%@ %@ %@ %s", item.title, paneTitle, section, spec->aliases]
            lowercaseString];
        [items addObject:item];
    }
    for (SmSettingsLab *lab in m.labs) {
        SmSearchItem *item = [[SmSearchItem alloc] init];
        item.pane = SM_SETTINGS_PANE_LABS;
        item.slug = lab.slug.length > 0 ? lab.slug : lab.key;
        item.title = lab.title;
        item.context = lab.group.length > 0 ? [NSString stringWithFormat:@"Labs › %@", lab.group] : @"Labs";
        item.haystack = [[NSString stringWithFormat:@"%@ labs %@ %@ %@", lab.title, lab.group, lab.subtitle, lab.key]
            lowercaseString];
        [items addObject:item];
    }
    return items;
}

static NSArray<SmSearchItem *> *sm_search_filter(SmSettingsModel *m, NSString *query) {
    NSArray<SmSearchItem *> *catalog = sm_search_catalog(m);
    NSString *q = [[query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    if (q.length == 0) {
        NSMutableArray<SmSearchItem *> *curated = [[NSMutableArray alloc] init];
        size_t n = sizeof(kSmSearchCurated) / sizeof(kSmSearchCurated[0]);
        for (size_t i = 0; i < n; i++) {
            NSString *slug = [NSString stringWithUTF8String:kSmSearchCurated[i]];
            if (slug == nil) {
                continue;
            }
            for (SmSearchItem *item in catalog) {
                if ([item.slug isEqualToString:slug]) {
                    [curated addObject:item];
                    break;
                }
            }
        }
        return curated;
    }
    NSArray<NSString *> *tokens = [q componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray<SmSearchItem *> *hits[3] = {
        [[NSMutableArray alloc] init], [[NSMutableArray alloc] init], [[NSMutableArray alloc] init],
    };
    for (SmSearchItem *item in catalog) {
        BOOL all = YES;
        for (NSString *t in tokens) {
            if (t.length > 0 && [item.haystack rangeOfString:t].location == NSNotFound) {
                all = NO;
                break;
            }
        }
        if (!all) {
            continue;
        }
        NSString *title = item.title.lowercaseString;
        NSUInteger rank = [title hasPrefix:q] ? 0 : ([title rangeOfString:q].location != NSNotFound ? 1 : 2);
        [hits[rank] addObject:item];
    }
    NSMutableArray<SmSearchItem *> *out = [[NSMutableArray alloc] init];
    for (int i = 0; i < 3; i++) {
        [out addObjectsFromArray:hits[i]];
    }
    if (out.count > 8) {
        return [out subarrayWithRange:NSMakeRange(0, 8)];
    }
    return out;
}
SM_TEST_HOOK int32_t spaceman_mac_test_settings_search(
    const uint8_t *payload, uint64_t payload_len,
    uint8_t *out, uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len != NULL) {
        *out_len = 0u;
    }
    if (payload == NULL && payload_len > 0u) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmReader r;
        sm_reader_init(&r, payload, (size_t)payload_len);
        bool ok = true;
        NSString *query = sm_read_nsstring_ok(&r, &ok);
        uint16_t lab_count = sm_settings_read_count(&r, &ok, (uint16_t)SM_SETTINGS_MAX_LABS);
        NSMutableArray<SmSettingsLab *> *labs = [[NSMutableArray alloc] initWithCapacity:lab_count];
        for (uint16_t i = 0u; ok && i < lab_count; i++) {
            SmSettingsLab *lab = [[SmSettingsLab alloc] init];
            lab.key = sm_read_nsstring_ok(&r, &ok);
            lab.slug = sm_read_nsstring_ok(&r, &ok);
            lab.group = sm_read_nsstring_ok(&r, &ok);
            lab.title = sm_read_nsstring_ok(&r, &ok);
            lab.subtitle = sm_read_nsstring_ok(&r, &ok);
            [labs addObject:lab];
        }
        if (!ok || sm_reader_remaining(&r) != 0u) {
            return SM_ERR_INVALID;
        }
        SmSettingsModel *m = [[SmSettingsModel alloc] init];
        m.labs = labs;
        NSArray<SmSearchItem *> *hits = sm_search_filter(m, query);
        SmBuf b;
        sm_buf_init(&b, false);
        sm_buf_put_u32(&b, (uint32_t)hits.count);
        for (SmSearchItem *item in hits) {
            sm_buf_put_u8(&b, (uint8_t)item.pane);
            sm_settings_buf_put_nsstring(&b, item.slug);
            sm_settings_buf_put_nsstring(&b, item.title);
        }
        return sm_settings_test_copy_buf(&b, false, out, out_cap, out_len);
    }
}

/* ------------------------------------------------------------------------- */
/* Modal view (Search and Title contains)                                    */
/* ------------------------------------------------------------------------- */

@class SmSettingsEdgeView;

@interface SmSettingsRootView ()
@property(nonatomic, strong) NSView *container;
@property(nonatomic, strong) SmSettingsEdgeView *edgeView;
@property(nonatomic, strong) NSView *modalView;
@property(nonatomic, copy) NSString *hoverKey;
@property(nonatomic, strong) NSTrackingArea *trackingArea;
@property(nonatomic, strong) NSImage *appIcon;
@property(nonatomic, assign) NSRect lastLayout;
@property(nonatomic, assign) CGFloat lastColumnX;
/* Deep-link target waiting for its pane's content (Activity loads after opening). */
@property(nonatomic, copy) NSString *pendingRevealSlug;
/* Retained owner string for the footer version tooltip when a long version truncates. */
@property(nonatomic, copy) NSString *versionTooltip;
@property(nonatomic, strong) id<NSObject> rulesLaunchObserver;
@property(nonatomic, strong) id<NSObject> rulesQuitObserver;
@property(nonatomic, assign) BOOL pendingRulesRefresh;
@property(nonatomic, assign) BOOL windowOpen;
- (instancetype)initWithFrame:(NSRect)frame previewMode:(BOOL)preview;
- (NSRect)sheetRect;
- (CGFloat)columnXInRoot;
- (void)cancelInteraction;
- (void)clearHover;
- (void)stopRulesObservers;
- (void)resetForClose;
@end

#define SM_SEARCH_ROW_H    36.0
#define SM_SEARCH_LIST_PAD 6.0
#define SM_SEARCH_EMPTY_H  56.0

@interface SmSettingsModalView : NSView <NSTextFieldDelegate>
@property(nonatomic, weak) SmSettingsRootView *root;
@property(nonatomic, assign) SmSettingsModalKind kind;
@property(nonatomic, assign) BOOL previewMode;
@property(nonatomic, copy) NSString *query;
@property(nonatomic, strong) NSArray<SmSearchItem *> *results;
@property(nonatomic, assign) NSInteger selected;
@property(nonatomic, assign) NSInteger hoverRow;
@property(nonatomic, copy) NSString *hoverKey;
@property(nonatomic, strong) NSTextField *field;
/* Edit mode: the rule whose filter changes. Add mode: nil, with the app and target below. */
@property(nonatomic, strong) SmSettingsRule *rule;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, assign) uint8_t addAction;
@property(nonatomic, assign) uint8_t addWorkspace;
@property(nonatomic, assign) BOOL duplicate;
@property(nonatomic, strong) NSTrackingArea *trackingArea;
/* Restyles the field and its live field editor (text, caret, placeholder) from `root.pal`. */
- (void)applyFieldStyle;
@end

@implementation SmSettingsModalView

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    return YES;
}

- (NSRect)cardRect {
    NSSize size = self.bounds.size;
    if (self.kind == SmSettingsModalFilter) {
        CGFloat w = fmin(440.0, size.width - 120.0);
        CGFloat h = 180.0;
        CGFloat y = fmax(96.0, floor((size.height - h) / 2.0 - 40.0));
        return NSMakeRect(floor((size.width - w) / 2.0), y, w, h);
    }
    CGFloat w = fmin(540.0, size.width - 120.0);
    NSUInteger n = self.results.count;
    CGFloat listH = n > 0 ? SM_SEARCH_ROW_H * (CGFloat)n : SM_SEARCH_EMPTY_H;
    CGFloat h = SM_DS_MODAL_HEADER_H + SM_SEARCH_LIST_PAD * 2.0 + listH + SM_DS_MODAL_FOOTER_H;
    return NSMakeRect(floor((size.width - w) / 2.0), 92.0, w, h);
}

- (NSRect)rowRect:(NSUInteger)i {
    NSRect card = [self cardRect];
    return NSMakeRect(card.origin.x + SM_SEARCH_LIST_PAD,
        card.origin.y + SM_DS_MODAL_HEADER_H + SM_SEARCH_LIST_PAD + SM_SEARCH_ROW_H * (CGFloat)i,
        card.size.width - SM_SEARCH_LIST_PAD * 2.0, SM_SEARCH_ROW_H);
}

- (NSRect)fieldWell {
    NSRect card = [self cardRect];
    return NSMakeRect(card.origin.x + 16.0, card.origin.y + 64.0, card.size.width - 32.0, 30.0);
}

- (BOOL)isAdding {
    return self.rule == nil;
}

- (NSString *)targetBundle {
    return self.rule != nil ? self.rule.bundleId : self.bundleId;
}

- (NSString *)primaryLabel {
    return [self isAdding] ? @"Add" : @"Save";
}

- (NSRect)primaryRect {
    NSRect card = [self cardRect];
    CGFloat w = fmax(sm_settings_button_w(@"", [self primaryLabel]), 64.0);
    return NSMakeRect(NSMaxX(card) - 16.0 - w, NSMaxY(card) - 16.0 - SM_DS_BUTTON_H, w, SM_DS_BUTTON_H);
}

- (NSRect)cancelRect {
    NSRect primary = [self primaryRect];
    CGFloat w = fmax(sm_settings_button_w(@"", @"Cancel"), 64.0);
    return NSMakeRect(primary.origin.x - 8.0 - w, primary.origin.y, w, SM_DS_BUTTON_H);
}

- (NSString *)currentText {
    if (self.field != nil) {
        return self.field.stringValue;
    }
    return self.query != nil ? self.query : @"";
}

- (NSString *)trimmedText {
    NSString *t = [[self currentText] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return t != nil ? t : @"";
}

- (BOOL)tooLong {
    return [[self trimmedText] lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > SM_DS_FILTER_MAX_BYTES;
}

- (BOOL)canSubmit {
    if (self.duplicate || [self tooLong] || [self targetBundle].length == 0) {
        return NO;
    }
    if (![self isAdding] && self.rule.titleContains.length == 0) {
        /* Narrowing an existing app-wide rule needs some text. */
        return [self trimmedText].length > 0;
    }
    /* Adding (when no app-wide rule exists) or editing a filtered rule: empty matches every window. */
    return YES;
}

- (void)installFieldIfNeeded {
    if (self.previewMode || self.field != nil) {
        return;
    }
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSZeroRect];
    f.bordered = NO;
    f.bezeled = NO;
    f.drawsBackground = NO;
    f.focusRingType = NSFocusRingTypeNone;
    f.usesSingleLineMode = YES;
    f.lineBreakMode = NSLineBreakByClipping;
    f.cell.scrollable = YES;
    f.cell.wraps = NO;
    f.font = [NSFont systemFontOfSize:(self.kind == SmSettingsModalSearch ? 15.0 : 13.0)];
    f.delegate = self;
    f.stringValue = self.query != nil ? self.query : @"";
    self.field = f;
    [self addSubview:f];
    [self applyFieldStyle];
}

- (void)applyFieldStyle {
    if (self.field == nil) {
        return;
    }
    SmSettingsPalette pal = self.root.pal;
    NSColor *ink = sm_draw_nscolor(pal.label_primary);
    self.field.textColor = ink;
    /* The live field editor keeps its own colors: restyle it too after a theme change. */
    NSText *editor = self.field.currentEditor;
    if ([editor isKindOfClass:NSTextView.class]) {
        NSTextView *tv = (NSTextView *)editor;
        tv.textColor = ink;
        tv.insertionPointColor = sm_draw_nscolor(pal.accent);
    }
    NSString *placeholder = self.kind == SmSettingsModalSearch ? @"Search settings" : @"Text in the window title";
    NSFont *font = self.field.font;
    if (font == nil) {
        font = [NSFont systemFontOfSize:(self.kind == SmSettingsModalSearch ? 15.0 : 13.0)];
    }
    self.field.placeholderAttributedString = [[NSAttributedString alloc]
        initWithString:placeholder
            attributes:@{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName: sm_draw_nscolor(pal.label_tertiary),
            }];
}

- (void)relayout {
    if (self.field == nil) {
        return;
    }
    NSRect card = [self cardRect];
    if (self.kind == SmSettingsModalSearch) {
        /* The cell pads its text by 2 pt and draws from the top: line both up with the query box. */
        NSRect q = sm_settings_modal_query_rect(card);
        self.field.frame = NSMakeRect(q.origin.x - 2.0, NSMidY(q) - 9.5, q.size.width + 4.0, 19.0);
    } else {
        NSRect well = [self fieldWell];
        self.field.frame = NSMakeRect(well.origin.x + 8.0, well.origin.y + 6.0, well.size.width - 16.0, 18.0);
    }
    [self applyFieldStyle];
}

- (void)refilter {
    if (self.kind != SmSettingsModalSearch) {
        self.duplicate = sm_settings_rules_duplicate(self.root.model, self.rule, [self targetBundle], [self currentText]);
        [self setNeedsDisplay:YES];
        return;
    }
    self.results = sm_search_filter(self.root.model, [self currentText]);
    if (self.selected >= (NSInteger)self.results.count) {
        self.selected = self.results.count > 0 ? (NSInteger)self.results.count - 1 : 0;
    }
    if (self.selected < 0) {
        self.selected = 0;
    }
    [self relayout];
    [self setNeedsDisplay:YES];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    self.query = self.field.stringValue;
    self.selected = 0;
    [self refilter];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)selector {
    SM_SETTINGS_UNUSED(control);
    SM_SETTINGS_UNUSED(textView);
    if (selector == @selector(cancelOperation:)) {
        [self.root closeModal];
        return YES;
    }
    if (selector == @selector(insertNewline:)) {
        [self submit];
        return YES;
    }
    if (selector == @selector(insertTab:) || selector == @selector(insertBacktab:)) {
        /* Keep focus in the field: the modal has no other key-view stops. */
        return YES;
    }
    if (self.kind == SmSettingsModalSearch) {
        if (selector == @selector(moveUp:)) {
            [self moveSelection:-1];
            return YES;
        }
        if (selector == @selector(moveDown:)) {
            [self moveSelection:1];
            return YES;
        }
    }
    return NO;
}

- (void)moveSelection:(NSInteger)delta {
    NSInteger n = (NSInteger)self.results.count;
    if (n == 0) {
        return;
    }
    self.selected = (self.selected + delta + n) % n;
    [self setNeedsDisplay:YES];
}

- (void)submit {
    if (self.kind == SmSettingsModalSearch) {
        [self chooseIndex:self.selected];
        return;
    }
    if (![self canSubmit]) {
        NSBeep();
        return;
    }
    SmSettingsRootView *root = self.root;
    BOOL queued = [self isAdding]
        ? sm_settings_rules_add_filtered(self.bundleId, [self currentText], self.addAction, self.addWorkspace)
        : sm_settings_rules_commit_filter(root.model, self.rule, [self currentText]);
    if (!queued) {
        /* Nothing was sent: keep the text so it can be retried. */
        NSBeep();
        return;
    }
    [root closeModal];
}

- (void)chooseIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.results.count) {
        return;
    }
    SmSearchItem *item = self.results[(NSUInteger)index];
    SmSettingsRootView *root = self.root;
    [root closeModal];
    [root selectPane:item.pane notify:YES];
    [root revealAnchor:item.slug];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.previewMode) {
        return;
    }
    if (self.trackingArea != nil) {
        [self removeTrackingArea:self.trackingArea];
    }
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect | NSTrackingMouseEnteredAndExited
          owner:self
       userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger row = -1;
    NSString *key = nil;
    if (self.kind == SmSettingsModalSearch) {
        for (NSUInteger i = 0; i < self.results.count; i++) {
            if (NSMouseInRect(p, [self rowRect:i], YES)) {
                row = (NSInteger)i;
                break;
            }
        }
    } else if (NSMouseInRect(p, [self primaryRect], YES)) {
        key = @"primary";
    } else if (NSMouseInRect(p, [self cancelRect], YES)) {
        key = @"cancel";
    }
    BOOL keySame = (key == nil && self.hoverKey == nil) || (key != nil && [key isEqualToString:self.hoverKey]);
    if (row != self.hoverRow || !keySame) {
        self.hoverRow = row;
        self.hoverKey = key;
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseExited:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    self.hoverRow = -1;
    self.hoverKey = nil;
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSRect card = [self cardRect];
    if (!NSMouseInRect(p, card, YES)) {
        [self.root closeModal];
        return;
    }
    if (self.kind == SmSettingsModalSearch) {
        for (NSUInteger i = 0; i < self.results.count; i++) {
            if (NSMouseInRect(p, [self rowRect:i], YES)) {
                [self chooseIndex:(NSInteger)i];
                return;
            }
        }
        [self.window makeFirstResponder:self.field];
        return;
    }
    if (NSMouseInRect(p, [self primaryRect], YES)) {
        [self submit];
        return;
    }
    if (NSMouseInRect(p, [self cancelRect], YES)) {
        [self.root closeModal];
        return;
    }
    [self.window makeFirstResponder:self.field];
}

- (void)scrollWheel:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
}

- (void)drawRect:(NSRect)dirtyRect {
    SM_SETTINGS_UNUSED(dirtyRect);
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL) {
        return;
    }
    SmSettingsPalette pal = self.root.pal;
    CGFloat scale = 1.0;
    sm_draw_metrics_for_view(self.previewMode ? nil : self, ctx, 1.0, NULL, &scale);
    NSRect card = [self cardRect];
    sm_settings_draw_modal_chrome(ctx, self.bounds, card, pal, scale);
    if (self.kind == SmSettingsModalSearch) {
        [self drawSearch:ctx card:card pal:pal];
    } else {
        [self drawFilter:ctx card:card pal:pal scale:scale];
    }
}

- (void)drawSearch:(CGContextRef)ctx card:(NSRect)card pal:(SmSettingsPalette)pal {
    sm_settings_draw_modal_header(ctx, card, @"magnifyingglass", [self currentText], @"Search settings",
        self.field == nil, pal);
    if (self.results.count == 0) {
        NSString *q = [self currentText];
        sm_settings_text([NSString stringWithFormat:@"No settings match “%@”", q], sm_settings_font(12.5, NSFontWeightRegular),
            pal.label_secondary, NSMakeRect(card.origin.x + 16.0, card.origin.y + SM_DS_MODAL_HEADER_H + SM_SEARCH_LIST_PAD,
                card.size.width - 32.0, SM_SEARCH_EMPTY_H), SmSettingsAlignCenter);
    }
    for (NSUInteger i = 0; i < self.results.count; i++) {
        SmSearchItem *item = self.results[i];
        NSRect row = [self rowRect:i];
        BOOL selected = (NSInteger)i == self.selected;
        BOOL hovered = (NSInteger)i == self.hoverRow;
        if (selected) {
            CGFloat a = pal.is_light ? 0.12 : 0.26;
            sm_settings_gradient_round(ctx, row, 8.0, sm_settings_alpha(pal.accent, a), sm_settings_alpha(pal.accent, a * 0.75));
            sm_settings_rim(ctx, row, 8.0, sm_settings_alpha(pal.accent_ink, 0.45), sm_settings_alpha(pal.accent_ink, 0.18));
        } else if (hovered) {
            sm_settings_fill_round(ctx, row, 8.0, pal.wash_hover);
        }
        sm_settings_symbol(ctx, sm_settings_pane_symbol(item.pane), NSMakeRect(row.origin.x + 10.0, NSMidY(row) - 8.0, 18.0, 16.0),
            13.0, NSFontWeightMedium, selected ? pal.accent_ink : pal.label_secondary);
        NSFont *ctxFont = sm_settings_font(11.5, NSFontWeightRegular);
        CGFloat cw = fmin(ceil(sm_draw_text_width(item.context, ctxFont)), row.size.width * 0.45);
        sm_settings_text(item.context, ctxFont, selected ? pal.label_secondary : pal.label_tertiary,
            NSMakeRect(NSMaxX(row) - 12.0 - cw, row.origin.y, cw, row.size.height), SmSettingsAlignRight);
        sm_settings_text(item.title, sm_settings_font(13.0, NSFontWeightMedium), pal.label_primary,
            NSMakeRect(row.origin.x + 38.0, row.origin.y, row.size.width - 38.0 - cw - 24.0, row.size.height),
            SmSettingsAlignLeft);
    }
    sm_settings_draw_modal_footer(ctx, card, @[ @"↑↓", @"Navigate", @"↵", @"Open", @"esc", @"Close" ], pal);
}

- (void)drawFilter:(CGContextRef)ctx card:(NSRect)card pal:(SmSettingsPalette)pal scale:(CGFloat)scale {
    SmSettingsRule *rule = self.rule;
    NSString *bundle = [self targetBundle];
    NSRect icon = NSMakeRect(card.origin.x + 16.0 - 34.0 * SM_DS_ICON_MARGIN, card.origin.y + 15.0, 34.0, 34.0);
    sm_settings_draw_bundle_icon(ctx, bundle, icon, pal, 1.0);
    CGFloat tx = NSMaxX(icon) + 7.0;
    CGFloat tw = NSMaxX(card) - 16.0 - tx;
    sm_settings_text_line([self isAdding] ? @"Add a rule for windows titled" : @"Title contains",
        sm_settings_font(14.0, NSFontWeightSemibold), pal.label_primary, tx, NSMidY(icon) - 8.5, tw, SmSettingsAlignLeft);
    NSString *appName = rule != nil ? sm_settings_rule_app_name(rule) : sm_settings_app_name(bundle);
    sm_settings_text_line(appName, sm_settings_font(11.5, NSFontWeightRegular), pal.label_secondary, tx, NSMidY(icon) + 9.0, tw,
        SmSettingsAlignLeft);
    NSRect well = [self fieldWell];
    BOOL focused = self.field == nil
        || (self.field.currentEditor != nil && self.window.firstResponder == self.field.currentEditor);
    sm_settings_fill_round(ctx, well, SM_DS_R_CONTROL, pal.field_bg);
    if (focused) {
        sm_settings_focus_ring(ctx, well, SM_DS_R_CONTROL, pal);
    } else {
        /* Recessed well; in light mode field_bg matches modal_bg, so keep the bottom edge legible. */
        sm_settings_rim(ctx, well, SM_DS_R_CONTROL, pal.well_rim_top,
            pal.is_light ? pal.well_rim_top : pal.well_rim_bottom);
    }
    if (self.field == nil) {
        NSString *text = [self currentText];
        NSFont *font = sm_settings_font(13.0, NSFontWeightRegular);
        NSRect box = NSMakeRect(well.origin.x + 10.0, well.origin.y, well.size.width - 20.0, well.size.height);
        if (text.length > 0) {
            sm_settings_text(text, font, pal.label_primary, box, SmSettingsAlignLeft);
            CGFloat caret = fmin(box.origin.x + sm_draw_text_width(text, font) + 1.5, NSMaxX(box));
            sm_settings_fill_round(ctx, NSMakeRect(caret, NSMidY(well) - 8.0, 2.0, 16.0), 1.0, pal.accent);
        } else {
            sm_settings_text(@"Text in the window title", font, pal.label_tertiary, box, SmSettingsAlignLeft);
        }
    }
    NSRect note = NSMakeRect(card.origin.x + 16.0, NSMaxY(well) + 8.0, card.size.width - 32.0, 16.0);
    NSFont *noteFont = sm_settings_font(11.5, NSFontWeightRegular);
    if (self.duplicate) {
        NSString *why = [self trimmedText].length == 0 ? @"This app already has a rule for every window"
                                                       : @"Another rule already matches this title";
        sm_settings_text(why, noteFont, pal.danger, note, SmSettingsAlignLeft);
    } else if ([self tooLong]) {
        sm_settings_text(@"That's too long for a title filter", noteFont, pal.danger, note, SmSettingsAlignLeft);
    } else {
        NSString *hint = (self.isAdding || rule.titleContains.length > 0) ? @"Leave empty to match every window of this app"
                                                                          : @"Matches windows whose title includes this text";
        sm_settings_text(hint, noteFont, pal.label_tertiary, note, SmSettingsAlignLeft);
    }
    BOOL enabled = [self canSubmit];
    SmSettingsInteract primaryFx = [self.hoverKey isEqualToString:@"primary"] && !self.previewMode
        ? SmSettingsInteractHover : SmSettingsInteractIdle;
    SmSettingsInteract cancelFx = [self.hoverKey isEqualToString:@"cancel"] && !self.previewMode
        ? SmSettingsInteractHover : SmSettingsInteractIdle;
    sm_settings_draw_button(ctx, [self cancelRect], @"", @"Cancel", SmSettingsButtonStandard, cancelFx, pal, scale);
    NSRect primary = [self primaryRect];
    CGContextSaveGState(ctx);
    if (!enabled) {
        /* Fade fill, rim and label together, bounded to the button. */
        CGContextSetAlpha(ctx, 0.45);
        CGContextBeginTransparencyLayerWithRect(ctx, NSRectToCGRect(NSInsetRect(primary, -4.0, -4.0)), NULL);
    }
    sm_settings_draw_button(ctx, primary, @"", [self primaryLabel], SmSettingsButtonAccent,
        enabled ? primaryFx : SmSettingsInteractIdle, pal, scale);
    if (!enabled) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

@end

/* ------------------------------------------------------------------------- */
/* Root view                                                                 */
/* ------------------------------------------------------------------------- */

@interface SmSettingsClipView : NSView
@end

@implementation SmSettingsClipView
- (BOOL)isFlipped {
    return YES;
}
@end

/* Chrome above the scrolling pane: a hairline and soft fades that appear only while content
 * continues past an edge. Never takes events. */
@interface SmSettingsEdgeView : NSView
@property(nonatomic, weak) SmSettingsRootView *root;
@property(nonatomic, assign) CGFloat topFade;
@property(nonatomic, assign) CGFloat bottomFade;
@end

@implementation SmSettingsEdgeView
- (BOOL)isFlipped {
    return YES;
}

- (NSView *)hitTest:(NSPoint)point {
    SM_SETTINGS_UNUSED(point);
    return nil;
}

- (void)drawFade:(CGContextRef)ctx width:(CGFloat)width y0:(CGFloat)y0 y1:(CGFloat)y1 alpha:(CGFloat)alpha {
    if (!(width > 0.0)) {
        return;
    }
    SmDrawColor page = self.root.pal.page_bg;
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(0.0, fmin(y0, y1), width, fabs(y1 - y0)));
    sm_settings_vertical_gradient(ctx, sm_settings_alpha(page, alpha), sm_settings_alpha(page, 0.0), y0, y1);
    CGContextRestoreGState(ctx);
}

- (void)drawRect:(NSRect)dirtyRect {
    SM_SETTINGS_UNUSED(dirtyRect);
    if (!(self.topFade > 0.0) && !(self.bottomFade > 0.0)) {
        return;
    }
    SmSettingsRootView *root = self.root;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL || root == nil) {
        return;
    }
    NSSize s = self.bounds.size;
    CGFloat px = sm_settings_pixel(ctx);
    /* Stay strictly inside the sheet's 1-px inner rim, including its rounded bottom corners. */
    NSRect sheet = NSOffsetRect([root sheetRect], -self.frame.origin.x, -self.frame.origin.y);
    CGPathRef path = sm_settings_create_round_path(NSInsetRect(sheet, px, px), fmax(SM_DS_R_BODY - px, 0.0));
    if (path == NULL) {
        return;
    }
    /* Leave the overlay scroller lane unfaded; SM_DS_PAGE_PAD keeps card content clear of it. */
    CGFloat scrollerW = 0.0;
    if (!root.previewMode && [root.container isKindOfClass:[NSScrollView class]]) {
        NSScroller *scroller = ((NSScrollView *)root.container).verticalScroller;
        if (scroller != nil && !scroller.isHidden) {
            scrollerW = fmin(scroller.frame.size.width + 1.0, SM_DS_PAGE_PAD - 2.0);
        }
    }
    CGFloat fadeW = fmax(s.width - scrollerW, 0.0);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextClip(ctx);
    if (self.topFade > 0.0) {
        [self drawFade:ctx width:fadeW y0:0.0 y1:14.0 alpha:self.topFade];
        sm_settings_hairline(ctx, 0.0, px, s.width, sm_settings_alpha(root.pal.row_sep, self.topFade));
    }
    if (self.bottomFade > 0.0) {
        CGFloat bottomY = s.height - 1.0;
        if (bottomY > 0.0) {
            [self drawFade:ctx width:fadeW y0:bottomY y1:fmax(bottomY - 28.0, 0.0) alpha:self.bottomFade];
        }
    }
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}
@end

static NSString *const kSmProductName = @"Spaceman";
static NSString *const kSmCreditLead = @"Built with ";
static NSString *const kSmCreditName = @"OpenCode";

static CGFloat sm_credit_lead_w(void) {
    return sm_draw_text_width(kSmCreditLead, sm_settings_font(10.5, NSFontWeightRegular));
}

static CGFloat sm_credit_name_w(void) {
    return sm_draw_text_width(kSmCreditName, sm_settings_font(10.5, NSFontWeightMedium));
}

@implementation SmSettingsRootView

- (instancetype)initWithFrame:(NSRect)frame {
    return [self initWithFrame:frame previewMode:NO];
}

- (instancetype)initWithFrame:(NSRect)frame previewMode:(BOOL)preview {
    self = [super initWithFrame:frame];
    if (self != nil) {
        _previewMode = preview;
        _pal = sm_settings_palette(NO);
        _pane = SM_SETTINGS_PANE_GENERAL;
        _modalKind = SmSettingsModalNone;
        _lastLayout = NSZeroRect;
        _appIcon = sm_settings_app_icon(preview);
        _paneView = [[SmSettingsPaneView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
        _paneView.previewMode = preview;
        _paneView.root = self;
        _paneView.pane = _pane;
        _paneView.pal = _pal;
        if (preview) {
            SmSettingsClipView *clip = [[SmSettingsClipView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
            if (@available(macOS 14.0, *)) {
                clip.clipsToBounds = YES;
            }
            [clip addSubview:_paneView];
            _container = clip;
        } else {
            NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
            scroll.drawsBackground = NO;
            scroll.borderType = NSNoBorder;
            scroll.hasVerticalScroller = YES;
            scroll.hasHorizontalScroller = NO;
            scroll.autohidesScrollers = YES;
            scroll.scrollerStyle = NSScrollerStyleOverlay;
            scroll.automaticallyAdjustsContentInsets = NO;
            scroll.contentInsets = NSEdgeInsetsMake(0.0, 0.0, 0.0, 0.0);
            scroll.scrollerInsets = NSEdgeInsetsMake(2.0, 0.0, 4.0, 0.0);
            scroll.contentView.drawsBackground = NO;
            scroll.documentView = _paneView;
            scroll.contentView.postsBoundsChangedNotifications = YES;
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(contentDidScroll:)
                                                         name:NSViewBoundsDidChangeNotification object:scroll.contentView];
            _container = scroll;
        }
        [self addSubview:_container];
        _edgeView = [[SmSettingsEdgeView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 100.0)];
        _edgeView.root = self;
        [self addSubview:_edgeView];
        [self relayoutChildren];
    }
    return self;
}

- (void)dealloc {
    [self stopRulesObservers];
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return !self.previewMode;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

/* --- Geometry ----------------------------------------------------------- */

- (NSRect)sheetRect {
    NSSize s = self.bounds.size;
    return NSMakeRect(SM_DS_SIDEBAR_W, SM_DS_BODY_INSET, fmax(s.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET, 0.0),
        fmax(s.height - SM_DS_BODY_INSET * 2.0, 0.0));
}

- (CGFloat)columnW {
    CGFloat w = self.bounds.size.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET - SM_DS_PAGE_PAD * 2.0;
    return fmin(fmax(w, 200.0), SM_DS_MAX_COL_W);
}

- (CGFloat)columnXInRoot {
    CGFloat spare = self.bounds.size.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET - SM_DS_PAGE_PAD * 2.0 - [self columnW];
    return SM_DS_SIDEBAR_W + SM_DS_PAGE_PAD + fmax(spare / 2.0, 0.0);
}

- (NSRect)searchRect {
    return NSMakeRect(SM_DS_NAV_INSET, SM_DS_NAV_SEARCH_Y, SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, SM_DS_NAV_SEARCH_H);
}

- (NSRect)navRect:(NSInteger)i {
    return NSMakeRect(SM_DS_NAV_INSET, SM_DS_NAV_TOP + (SM_DS_NAV_ROW_H + SM_DS_NAV_ROW_GAP) * (CGFloat)i,
        SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, SM_DS_NAV_ROW_H);
}

/* Footer lockup below its hairline: app icon, then the product line over the credit. */
- (CGFloat)footerTop {
    return self.bounds.size.height - 62.0;
}

- (NSRect)footerIconRect {
    return NSMakeRect(SM_DS_NAV_INSET + 2.0, [self footerTop] + 16.0, 30.0, 30.0);
}

- (NSRect)configRect {
    return NSMakeRect(SM_DS_NAV_INSET, [self footerTop] - 8.0 - SM_DS_NAV_ROW_H, SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0,
        SM_DS_NAV_ROW_H);
}

- (BOOL)configVisible {
    NSRect last = [self navRect:SM_SETTINGS_PANE_COUNT - 1];
    return [self configRect].origin.y >= NSMaxY(last) + 8.0;
}

- (NSRect)updateRect {
    NSRect cr = [self configRect];
    return NSMakeRect(SM_DS_NAV_INSET, cr.origin.y - SM_DS_NAV_ROW_GAP - SM_DS_NAV_ROW_H,
        SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, SM_DS_NAV_ROW_H);
}

typedef NS_ENUM(uint8_t, SmSidebarUpdateDot) {
    SmSidebarUpdateDotNone = 0,
    SmSidebarUpdateDotAccent = 1,
    SmSidebarUpdateDotWarning = 2,
};

typedef struct SmSidebarUpdateSpec {
    BOOL visible;
    BOOL clickable;
    BOOL select_general;
    BOOL reveal_updates;
    uint8_t emit_cmd; /* 0 when clicking emits no command */
    SmSidebarUpdateDot dot;
    NSString *__unsafe_unretained label; /* always an @"..." literal */
} SmSidebarUpdateSpec;

static SmSidebarUpdateSpec sm_sidebar_update_spec(uint8_t status, BOOL has_detail) {
    switch (status) {
        case SM_SETTINGS_UPDATE_SOURCE_BUILD:
        case SM_SETTINGS_UPDATE_UNAVAILABLE:
            return (SmSidebarUpdateSpec){ NO, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Check for updates" };
        case SM_SETTINGS_UPDATE_READY:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_INSTALL_UPDATE,
                SmSidebarUpdateDotAccent, @"Install & restart",
            };
        case SM_SETTINGS_UPDATE_DOWNLOAD:
            return (SmSidebarUpdateSpec){
                YES, YES, YES, NO, (uint8_t)SM_SETTINGS_CMD_DOWNLOAD_UPDATE,
                SmSidebarUpdateDotAccent, @"Download update",
            };
        case SM_SETTINGS_UPDATE_SWITCH:
            return (SmSidebarUpdateSpec){
                YES, YES, YES, YES, 0u, SmSidebarUpdateDotAccent, @"Review switch",
            };
        case SM_SETTINGS_UPDATE_NEEDS_REOPEN:
            return (SmSidebarUpdateSpec){
                YES, YES, YES, YES, 0u, SmSidebarUpdateDotWarning, @"Quit and reopen",
            };
        case SM_SETTINGS_UPDATE_FAILED:
            if (has_detail) {
                return (SmSidebarUpdateSpec){
                    YES, YES, YES, YES, 0u, SmSidebarUpdateDotWarning, @"Update install failed",
                };
            }
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_CHECK_UPDATES,
                SmSidebarUpdateDotNone, @"Update check failed",
            };
        case SM_SETTINGS_UPDATE_UP_TO_DATE:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_CHECK_UPDATES,
                SmSidebarUpdateDotNone, @"Up to date",
            };
        case SM_SETTINGS_UPDATE_CHECKING:
            return (SmSidebarUpdateSpec){
                YES, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Checking for updates\u2026",
            };
        case SM_SETTINGS_UPDATE_DOWNLOADING:
            return (SmSidebarUpdateSpec){
                YES, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Downloading update\u2026",
            };
        case SM_SETTINGS_UPDATE_INSTALLING:
            return (SmSidebarUpdateSpec){
                YES, NO, NO, NO, 0u, SmSidebarUpdateDotNone, @"Restarting\u2026",
            };
        case SM_SETTINGS_UPDATE_IDLE:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, (uint8_t)SM_SETTINGS_CMD_CHECK_UPDATES,
                SmSidebarUpdateDotNone, @"Check for updates",
            };
        default:
            return (SmSidebarUpdateSpec){
                YES, YES, NO, NO, 0u, SmSidebarUpdateDotNone, @"Check for updates",
            };
    }
}

- (BOOL)updateVisible {
    if (self.model == nil) {
        return NO;
    }
    SmSidebarUpdateSpec spec = sm_sidebar_update_spec(
        self.model.updateStatus, self.model.updateDetail.length > 0
    );
    if (!spec.visible) {
        return NO;
    }
    NSRect last = [self navRect:SM_SETTINGS_PANE_COUNT - 1];
    return [self updateRect].origin.y >= NSMaxY(last) + 8.0;
}

- (BOOL)updateClickable {
    if (![self updateVisible]) {
        return NO;
    }
    return sm_sidebar_update_spec(
        self.model.updateStatus, self.model.updateDetail.length > 0
    ).clickable;
}

- (NSRect)versionRect {
    NSRect icon = [self footerIconRect];
    CGFloat fx = NSMaxX(icon) + 9.0;
    CGFloat fw = SM_DS_SIDEBAR_W - fx - 8.0;
    CGFloat productW = fmin(ceil(sm_draw_text_width(kSmProductName, sm_settings_font(12.0, NSFontWeightMedium))), fw);
    CGFloat vx = fx + productW + 6.0;
    return NSMakeRect(vx, NSMidY(icon) - 7.5 - 8.0, fmax(fw - productW - 6.0, 0.0), 16.0);
}

- (void)updateVersionTooltip {
    if (self.previewMode) {
        return;
    }
    /* `addToolTipRect:owner:` does not retain its owner: drop before replacing the string. */
    [self removeAllToolTips];
    self.versionTooltip = nil;
    NSString *version = self.model.version;
    NSRect vr = [self versionRect];
    if (version.length > 0 && vr.size.width > 0.0
        && sm_draw_text_width(version, sm_settings_tabular_font(11.0, NSFontWeightRegular)) > vr.size.width + 0.5) {
        self.versionTooltip = version;
        [self addToolTipRect:vr owner:self.versionTooltip userData:NULL];
    }
}

- (NSRect)creditRect {
    NSRect icon = [self footerIconRect];
    return NSMakeRect(NSMaxX(icon) + 5.0, NSMidY(icon) - 1.0, ceil(sm_credit_lead_w() + sm_credit_name_w()) + 8.0, 18.0);
}

- (void)relayoutChildren {
    NSSize s = self.bounds.size;
    NSRect clip = NSMakeRect(SM_DS_SIDEBAR_W + 1.0, SM_DS_PAGE_CLIP_Y,
        fmax(s.width - SM_DS_SIDEBAR_W - SM_DS_BODY_INSET - 2.0, 0.0),
        fmax(s.height - SM_DS_PAGE_CLIP_Y - SM_DS_BODY_INSET - 1.0, 0.0));
    NSRect sheet = [self sheetRect];
    NSRect edgeFrame = NSMakeRect(sheet.origin.x, SM_DS_PAGE_CLIP_Y, sheet.size.width,
        fmax(NSMaxY(sheet) - SM_DS_PAGE_CLIP_Y, 0.0));
    if (!NSEqualRects(self.container.frame, clip)) {
        self.container.frame = clip;
    }
    if (!NSEqualRects(self.edgeView.frame, edgeFrame)) {
        self.edgeView.frame = edgeFrame;
        [self.edgeView setNeedsDisplay:YES];
    }
    CGFloat colX = [self columnXInRoot] - clip.origin.x;
    CGFloat colW = [self columnW];
    SmSettingsPaneView *pv = self.paneView;
    BOOL changed = !NSEqualRects(self.lastLayout, clip) || fabs(self.lastColumnX - colX) > 0.01 || fabs(pv.columnW - colW) > 0.01;
    if (changed) {
        self.lastLayout = clip;
        self.lastColumnX = colX;
        pv.columnX = colX;
        pv.columnW = colW;
        pv.viewportHeight = clip.size.height;
        NSRect f = pv.frame;
        [pv setFrame:NSMakeRect(f.origin.x, f.origin.y, clip.size.width, fmax(f.size.height, clip.size.height))];
        [pv rebuildLayout];
    }
    if (self.modalView != nil) {
        self.modalView.frame = self.bounds;
        [(SmSettingsModalView *)self.modalView relayout];
    }
    [self updateEdgeFades];
    [self updateVersionTooltip];
    [self setNeedsDisplay:YES];
}

- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    SM_SETTINGS_UNUSED(oldSize);
    [self relayoutChildren];
}

/* --- Scroll edges ------------------------------------------------------- */

- (void)updateEdgeFades {
    CGFloat offset = self.previewMode ? -self.paneView.frame.origin.y
                                      : ((NSScrollView *)self.container).contentView.bounds.origin.y;
    CGFloat below = self.paneView.frame.size.height - self.container.frame.size.height - offset;
    CGFloat top = sm_draw_clamp01(offset / 16.0);
    CGFloat bottom = sm_draw_clamp01(below / 24.0);
    SmSettingsEdgeView *edges = self.edgeView;
    if (fabs(edges.topFade - top) > 0.001 || fabs(edges.bottomFade - bottom) > 0.001) {
        edges.topFade = top;
        edges.bottomFade = bottom;
        [edges setNeedsDisplay:YES];
    }
}

- (void)contentDidScroll:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    [self updateEdgeFades];
    [self.paneView contentDidScroll];
}

/* --- Model & palette ---------------------------------------------------- */

- (void)refreshPalette {
    uint8_t appearance = self.model != nil ? self.model.appearance : (uint8_t)SM_SETTINGS_APPEARANCE_SYSTEM;
    /* Pin the window's appearance first, so `effectiveAppearance` below already reflects it. */
    if (!self.previewMode && self.window != nil) {
        NSAppearance *want = nil;
        if (appearance == SM_SETTINGS_APPEARANCE_LIGHT) {
            want = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        } else if (appearance == SM_SETTINGS_APPEARANCE_DARK) {
            want = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        }
        NSAppearanceName have = self.window.appearance.name;
        NSAppearanceName wantName = want.name;
        BOOL same = (have == nil && wantName == nil) || (have != nil && wantName != nil && [have isEqualToString:wantName]);
        if (!same) {
            self.window.appearance = want;
        }
    }
    BOOL light = NO;
    if (appearance == SM_SETTINGS_APPEARANCE_LIGHT) {
        light = YES;
    } else if (appearance == SM_SETTINGS_APPEARANCE_SYSTEM && !self.previewMode) {
        NSAppearance *effective = self.window != nil ? self.window.effectiveAppearance : NSApp.effectiveAppearance;
        NSAppearanceName best = [effective bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
        light = best != nil && [best isEqualToString:NSAppearanceNameAqua];
    }
    SmSettingsPalette pal = sm_settings_palette(light);
    self.pal = pal;
    self.paneView.pal = pal;
    if (!self.previewMode && self.window != nil) {
        self.window.backgroundColor = sm_draw_nscolor(pal.window_bg);
    }
    if (self.modalView != nil) {
        [(SmSettingsModalView *)self.modalView applyFieldStyle];
        [self.modalView setNeedsDisplay:YES];
    }
    [self.paneView setNeedsDisplay:YES];
    [self.edgeView setNeedsDisplay:YES];
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (self.model != nil && self.model.appearance == SM_SETTINGS_APPEARANCE_SYSTEM && !self.previewMode) {
        [self refreshPalette];
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window != nil && self.model != nil) {
        [self refreshPalette];
    }
}

static BOOL sm_same_text(NSString *a, NSString *b) {
    if (a.length == 0 || b.length == 0) {
        return a.length == 0 && b.length == 0;
    }
    return [a isEqualToString:b];
}

/* The entry in `model` that is still exactly `old` (same index, app, filter and target), or nil.
 * Title-exact rules never qualify: the filter modal cannot edit them. */
static SmSettingsRule *sm_settings_live_rule(SmSettingsModel *model, SmSettingsRule *old) {
    if (old == nil || old.bundleId.length == 0 || old.exactTitle.length > 0) {
        return nil;
    }
    for (SmSettingsRule *rule in model.rules) {
        if (rule.index == old.index && rule.bundleId.length > 0
            && [rule.bundleId caseInsensitiveCompare:old.bundleId] == NSOrderedSame && rule.exactTitle.length == 0
            && sm_same_text(rule.titleContains, old.titleContains) && rule.action == old.action
            && rule.workspace == old.workspace) {
            return rule;
        }
    }
    return nil;
}

- (void)cancelInteraction {
    [self.paneView cancelInteraction];
    [self setSidebarHover:nil];
}

- (void)clearHover {
    self.paneView.pointerInside = NO;
    self.paneView.hoverKey = nil;
    [self.paneView setNeedsDisplay:YES];
    [self setSidebarHover:nil];
}

- (void)stopRulesObservers {
    if (_rulesLaunchObserver != nil || _rulesQuitObserver != nil) {
        NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
        if (_rulesLaunchObserver != nil) {
            [nc removeObserver:_rulesLaunchObserver];
            _rulesLaunchObserver = nil;
        }
        if (_rulesQuitObserver != nil) {
            [nc removeObserver:_rulesQuitObserver];
            _rulesQuitObserver = nil;
        }
    }
    _pendingRulesRefresh = NO;
}

- (void)handleWorkspaceAppNotification:(NSNotification *)note {
    if (!self.windowOpen || self.previewMode || self.pane != (NSInteger)SM_SETTINGS_PANE_RULES) {
        return;
    }
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (![app isKindOfClass:NSRunningApplication.class]) {
        return;
    }
    NSString *bundle = app.bundleIdentifier.lowercaseString;
    if (bundle.length == 0) {
        return;
    }
    BOOL relevant = NO;
    for (SmSettingsDefaultFloat *d in self.model.defaultFloats) {
        if (d.overrideMode == SM_SETTINGS_DEFAULT_FLOAT
            && [d.bundleId.lowercaseString isEqualToString:bundle]) {
            relevant = YES;
            break;
        }
    }
    if (!relevant) {
        return;
    }
    self.pendingRulesRefresh = YES;
    [self flushPendingRulesRefresh];
}

- (void)flushPendingRulesRefresh {
    if (!self.pendingRulesRefresh) {
        return;
    }
    if (!self.windowOpen || self.previewMode || self.pane != (NSInteger)SM_SETTINGS_PANE_RULES) {
        self.pendingRulesRefresh = NO;
        return;
    }
    if (self.modalKind != SmSettingsModalNone || [self.paneView isInteracting]) {
        return;
    }
    self.pendingRulesRefresh = NO;
    [self.paneView rebuildLayout];
}

- (void)syncRulesObservers {
    BOOL want = self.windowOpen && !self.previewMode && self.pane == (NSInteger)SM_SETTINGS_PANE_RULES;
    if (!want) {
        [self stopRulesObservers];
        return;
    }
    if (self.rulesLaunchObserver != nil) {
        return;
    }
    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    __weak SmSettingsRootView *weakSelf = self;
    void (^handler)(NSNotification *) = ^(NSNotification *note) {
        [weakSelf handleWorkspaceAppNotification:note];
    };
    self.rulesLaunchObserver = [nc addObserverForName:NSWorkspaceDidLaunchApplicationNotification
                                               object:nil
                                                queue:NSOperationQueue.mainQueue
                                           usingBlock:handler];
    self.rulesQuitObserver = [nc addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                                             object:nil
                                              queue:NSOperationQueue.mainQueue
                                         usingBlock:handler];
}

- (void)resetForClose {
    self.windowOpen = NO;
    [self stopRulesObservers];
    self.pendingRevealSlug = nil;
    [self closeModal];
    [self cancelInteraction];
    [self.paneView clearTransientEffects];
    self.paneView.focusedSlider = nil;
    [self.paneView resetLiftSprings];
    [self clearHover];
}

- (void)applyModel:(SmSettingsModel *)model opening:(BOOL)opening {
    if (model == nil) {
        return;
    }
    if (opening && !self.previewMode) {
        self.windowOpen = YES;
    }
    self.model = model;
    if ([self.hoverKey isEqualToString:@"update"] && ![self updateClickable]) {
        self.hoverKey = nil;
    }
    [self refreshPalette];
    NSInteger target = model.pane != SM_SETTINGS_PANE_KEEP ? (NSInteger)model.pane : self.pane;
    BOOL paneChanged = target != self.pane;
    /* A pane switch or deep link replaces whatever the modal was about. */
    if (!self.previewMode && (paneChanged || (opening && model.highlightSlug.length > 0))) {
        [self closeModal];
    }
    if (paneChanged) {
        self.pendingRulesRefresh = NO;
        [self.paneView cancelInteraction];
        [self.paneView resetLiftSprings];
        self.paneView.focusedSlider = nil;
        self.pendingRevealSlug = nil;
        self.pane = target;
        self.paneView.pane = target;
    }
    [self.paneView applyModel:model];
    if (!self.paneView.dragActive) {
        self.pendingRulesRefresh = NO;
    }
    [self syncRulesObservers];
    [self updateVersionTooltip];
    if (paneChanged) {
        /* After the relayout, so the new document height bounds the scroll. */
        [self scrollToTop];
    }

    if (self.modalKind == SmSettingsModalFilter) {
        SmSettingsModalView *modal = (SmSettingsModalView *)self.modalView;
        SmSettingsRule *old = modal.rule;
        if (old == nil) {
            [modal refilter];
        } else {
            /* Rebind only to the very same rule; anything else edited underneath closes. */
            SmSettingsRule *fresh = sm_settings_live_rule(model, old);
            if (fresh == nil) {
                [self closeModal];
            } else {
                modal.rule = fresh;
                [modal refilter];
            }
        }
    } else if (self.modalKind == SmSettingsModalSearch) {
        [(SmSettingsModalView *)self.modalView refilter];
    }

    if (self.previewMode && opening) {
        [self applyPreviewOverlay:model];
    }
    if (model.highlightSlug.length > 0) {
        self.pendingRevealSlug = model.highlightSlug;
    }
    if (self.pendingRevealSlug.length > 0) {
        BOOL waiting = self.pane == SM_SETTINGS_PANE_ACTIVITY && ![model hasFlag1:SM_SETTINGS_F1_ACTIVITY_LOADED];
        if (!waiting) {
            NSString *slug = self.pendingRevealSlug;
            self.pendingRevealSlug = nil;
            [self revealAnchor:slug];
        }
    }
    [self setNeedsDisplay:YES];
}

- (void)applyPreviewOverlay:(SmSettingsModel *)model {
    switch (model.previewOverlay) {
        case SM_SETTINGS_PREVIEW_SEARCH:
            [self openSearchWithQuery:@"gap"];
            break;
        case SM_SETTINGS_PREVIEW_FILTER: {
            /* An app rule the modal can edit, preferably one that already has a filter. */
            SmSettingsRule *pick = nil;
            for (SmSettingsRule *rule in model.rules) {
                if (rule.bundleId.length == 0 || rule.exactTitle.length > 0) {
                    continue;
                }
                if (rule.titleContains.length > 0) {
                    pick = rule;
                    break;
                }
                if (pick == nil) {
                    pick = rule;
                }
            }
            if (pick != nil) {
                [self openFilterForRule:pick];
            }
            break;
        }
        case SM_SETTINGS_PREVIEW_RECORDING: {
            SmSettingsShortcut *pick = nil;
            for (SmSettingsShortcut *sc in model.shortcuts) {
                if (!sc.recordable || sc.command.length == 0) {
                    continue;
                }
                if ([sc.command isEqualToString:@"back-and-forth"] || [sc.title isEqualToString:@"Previous workspace"]) {
                    pick = sc;
                    break;
                }
                if (pick == nil) {
                    pick = sc;
                }
            }
            if (pick != nil) {
                [self.paneView startRecording:pick.command];
                [self.paneView rebuildLayout];
                /* Scrolled into view without the search highlight: the recording rim is the cue. */
                (void)[self scrollAnchorIntoView:[@"shortcut." stringByAppendingString:pick.command]];
            }
            break;
        }
        default:
            break;
    }
}

- (void)scrollToTop {
    if (self.previewMode) {
        [self.paneView setFrameOrigin:NSZeroPoint];
        [self updateEdgeFades];
        return;
    }
    NSScrollView *scroll = (NSScrollView *)self.container;
    [scroll.contentView scrollToPoint:NSZeroPoint];
    [scroll reflectScrolledClipView:scroll.contentView];
}

- (void)selectPane:(NSInteger)pane notify:(BOOL)notify {
    if (pane < 0 || pane >= (NSInteger)SM_SETTINGS_PANE_COUNT) {
        return;
    }
    BOOL changed = pane != self.pane;
    self.pendingRulesRefresh = NO;
    if (changed) {
        [self.paneView cancelInteraction];
        [self.paneView resetLiftSprings];
        self.paneView.focusedSlider = nil;
        self.pendingRevealSlug = nil;
    }
    self.pane = pane;
    self.paneView.pane = pane;
    [self syncRulesObservers];
    [self.paneView rebuildLayout];
    if (changed) {
        [self scrollToTop];
        if (notify) {
            /* Blood loads Activity on its own when that pane is selected. */
            (void)sm_settings_emit_u8((uint8_t)SM_SETTINGS_CMD_SELECT_PANE, (uint8_t)pane);
        }
    }
    if (!self.previewMode) {
        [self.window makeFirstResponder:self.paneView];
    }
    [self setNeedsDisplay:YES];
}

/* Scrolls `slug`'s anchor into view; returns NO when the pane has no such anchor. */
- (BOOL)scrollAnchorIntoView:(NSString *)slug {
    NSRect r = [self.paneView anchorRect:slug];
    if (NSIsEmptyRect(r)) {
        return NO;
    }
    if (self.previewMode) {
        CGFloat viewport = self.paneView.viewportHeight;
        CGFloat docH = self.paneView.frame.size.height;
        CGFloat off = 0.0;
        if (NSMaxY(r) + 24.0 > viewport) {
            off = fmin(r.origin.y - 24.0, fmax(docH - viewport, 0.0));
        }
        [self.paneView setFrameOrigin:NSMakePoint(0.0, -fmax(off, 0.0))];
        [self updateEdgeFades];
    } else {
        [self.paneView scrollRectToVisible:NSInsetRect(r, 0.0, -28.0)];
    }
    return YES;
}

- (void)revealAnchor:(NSString *)slug {
    if (self.pane == SM_SETTINGS_PANE_ACTIVITY && ![self.model hasFlag1:SM_SETTINGS_F1_ACTIVITY_LOADED]) {
        /* Activity anchors exist only once it loads: `applyModel:opening:` reveals it then. */
        self.pendingRevealSlug = slug;
        return;
    }
    if ([self scrollAnchorIntoView:slug]) {
        [self.paneView pulseAnchor:slug];
    }
}

/* --- Modals ------------------------------------------------------------- */

- (void)presentModal:(SmSettingsModalView *)modal {
    [self closeModal];
    [self.paneView cancelInteraction];
    self.paneView.focusedSlider = nil;
    [self clearHover];
    modal.frame = self.bounds;
    self.modalView = modal;
    self.modalKind = modal.kind;
    [modal installFieldIfNeeded];
    [modal refilter];
    [self addSubview:modal];
    [modal relayout];
    if (modal.field != nil) {
        [self.window makeFirstResponder:modal.field];
        NSText *editor = modal.field.currentEditor;
        if (editor != nil) {
            editor.selectedRange = NSMakeRange(modal.field.stringValue.length, 0);
        }
        /* The field editor exists only now: give it the caret color too. */
        [modal applyFieldStyle];
    }
    [self.paneView setNeedsDisplay:YES];
}

- (void)openSearchWithQuery:(NSString *)query {
    SmSettingsModalView *modal = [[SmSettingsModalView alloc] initWithFrame:self.bounds];
    modal.root = self;
    modal.kind = SmSettingsModalSearch;
    modal.previewMode = self.previewMode;
    modal.query = query;
    modal.selected = 0;
    modal.hoverRow = -1;
    [self presentModal:modal];
}

- (void)openSearch {
    [self openSearchWithQuery:@""];
}

- (void)openFilterForRule:(SmSettingsRule *)rule {
    /* Bind to the current model's entry: a rule from an older snapshot never pairs with a newer revision. */
    SmSettingsRule *live = sm_settings_live_rule(self.model, rule);
    if (live == nil) {
        return;
    }
    SmSettingsModalView *modal = [[SmSettingsModalView alloc] initWithFrame:self.bounds];
    modal.root = self;
    modal.kind = SmSettingsModalFilter;
    modal.previewMode = self.previewMode;
    modal.rule = live;
    modal.query = live.titleContains.length > 0 ? live.titleContains : (self.previewMode ? @"Inbox" : @"");
    modal.hoverRow = -1;
    [self presentModal:modal];
}

- (void)openFilterToAddBundle:(NSString *)bundleId action:(uint8_t)action workspace:(uint8_t)workspace {
    if (bundleId.length == 0) {
        return;
    }
    SmSettingsModalView *modal = [[SmSettingsModalView alloc] initWithFrame:self.bounds];
    modal.root = self;
    modal.kind = SmSettingsModalFilter;
    modal.previewMode = self.previewMode;
    modal.rule = nil;
    modal.bundleId = bundleId;
    modal.addAction = action;
    modal.addWorkspace = action == SM_SETTINGS_RULE_ROUTE ? workspace : 0u;
    modal.query = @"";
    modal.hoverRow = -1;
    [self presentModal:modal];
}

- (void)closeModal {
    SmSettingsModalView *modal = (SmSettingsModalView *)self.modalView;
    if (modal == nil) {
        return;
    }
    self.modalView = nil;
    self.modalKind = SmSettingsModalNone;
    NSTextField *field = modal.field;
    if (field != nil) {
        /* End editing while the field is still in the window, and drop the delegate so no
         * late callback reaches a modal that is going away. */
        field.delegate = nil;
        if (!self.previewMode && self.window != nil && field.currentEditor != nil) {
            [self.window makeFirstResponder:self.paneView];
        }
        [field abortEditing];
    }
    [modal removeFromSuperview];
    if (!self.previewMode && self.window != nil) {
        [self.window makeFirstResponder:self.paneView];
    }
    [self flushPendingRulesRefresh];
    [self setNeedsDisplay:YES];
}

/* --- Events ------------------------------------------------------------- */

- (NSString *)sidebarKeyAt:(NSPoint)p {
    if (p.x >= SM_DS_SIDEBAR_W) {
        return nil;
    }
    if (NSMouseInRect(p, [self searchRect], YES)) {
        return @"search";
    }
    for (NSInteger i = 0; i < (NSInteger)SM_SETTINGS_PANE_COUNT; i++) {
        /* Rows meet halfway, so the gap between them never goes dead. */
        if (NSMouseInRect(p, NSInsetRect([self navRect:i], 0.0, -SM_DS_NAV_ROW_GAP / 2.0), YES)) {
            return [NSString stringWithFormat:@"nav.%ld", (long)i];
        }
    }
    if ([self updateClickable] && NSMouseInRect(p, [self updateRect], YES)) {
        return @"update";
    }
    if ([self configVisible] && NSMouseInRect(p, [self configRect], YES)) {
        return @"config";
    }
    if (NSMouseInRect(p, [self creditRect], YES)) {
        return @"credit";
    }
    return nil;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.previewMode) {
        return;
    }
    if (self.trackingArea != nil) {
        [self removeTrackingArea:self.trackingArea];
    }
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
          owner:self
       userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)setSidebarHover:(NSString *)key {
    BOOL same = (key == nil && self.hoverKey == nil) || (key != nil && [key isEqualToString:self.hoverKey]);
    if (!same) {
        self.hoverKey = key;
        [self setNeedsDisplayInRect:NSMakeRect(0.0, 0.0, SM_DS_SIDEBAR_W, self.bounds.size.height)];
    }
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    [self setSidebarHover:self.modalKind == SmSettingsModalNone ? [self sidebarKeyAt:p] : nil];
}

- (void)mouseExited:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    [self setSidebarHover:nil];
}

- (void)rightMouseDown:(NSEvent *)event {
    if (!self.previewMode && self.paneView.keyboardFocus) {
        self.paneView.keyboardFocus = NO;
        [self.paneView setNeedsDisplay:YES];
    }
    [super rightMouseDown:event];
}

- (void)mouseDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (self.paneView.keyboardFocus) {
        self.paneView.keyboardFocus = NO;
        [self.paneView setNeedsDisplay:YES];
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSString *key = [self sidebarKeyAt:p];
    if (key != nil) {
        /* Any sidebar click ends a recording (before Finder or a browser takes focus). */
        [self.paneView stopRecordingAndNotify:YES];
    }
    if ([key isEqualToString:@"search"]) {
        [self openSearch];
        return;
    }
    if ([key hasPrefix:@"nav."]) {
        [self selectPane:[key substringFromIndex:4].integerValue notify:YES];
        return;
    }
    if ([key isEqualToString:@"update"]) {
        SmSidebarUpdateSpec spec = sm_sidebar_update_spec(
            self.model.updateStatus, self.model.updateDetail.length > 0
        );
        if (spec.select_general) {
            [self selectPane:(NSInteger)SM_SETTINGS_PANE_GENERAL notify:YES];
        }
        if (spec.reveal_updates) {
            [self revealAnchor:@"updates"];
        }
        if (spec.emit_cmd != 0u) {
            (void)sm_settings_emit(spec.emit_cmd);
        }
        return;
    }
    if ([key isEqualToString:@"config"]) {
        (void)sm_settings_emit((uint8_t)SM_SETTINGS_CMD_OPEN_CONFIG);
        return;
    }
    if ([key isEqualToString:@"credit"]) {
        NSURL *url = [NSURL URLWithString:@"https://opencode.ai"];
        if (url != nil) {
            [[NSWorkspace sharedWorkspace] openURL:url];
        }
        return;
    }
    if (NSPointInRect(p, self.bounds) && (p.x < SM_DS_SIDEBAR_W || p.y < SM_DS_PAGE_CLIP_Y)) {
        [self.paneView stopRecordingAndNotify:YES];
        [self.window performWindowDragWithEvent:event];
        return;
    }
    [super mouseDown:event];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (self.previewMode || event.type != NSEventTypeKeyDown) {
        return [super performKeyEquivalent:event];
    }
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift
        | NSEventModifierFlagOption | NSEventModifierFlagControl);
    NSString *chars = event.charactersIgnoringModifiers.lowercaseString;
    BOOL cmdOnly = flags == NSEventModifierFlagCommand;
    if (cmdOnly && ([chars isEqualToString:@"k"] || [chars isEqualToString:@"f"])) {
        if (self.modalKind == SmSettingsModalSearch) {
            [self closeModal];
        } else {
            [self openSearch];
        }
        return YES;
    }
    if (self.modalKind != SmSettingsModalNone) {
        return [super performKeyEquivalent:event];
    }
    if (cmdOnly && chars.length == 1) {
        unichar c = [chars characterAtIndex:0];
        if (c >= '1' && c <= '7') {
            [self selectPane:(NSInteger)(c - '1') notify:YES];
            return YES;
        }
        if (c == '/') {
            [self selectPane:SM_SETTINGS_PANE_SHORTCUTS notify:YES];
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 53) {
        [self cancelOperation:nil];
        return;
    }
    [super keyDown:event];
}

- (void)cancelOperation:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    if (self.modalKind != SmSettingsModalNone) {
        [self closeModal];
        return;
    }
    if (self.paneView.dragActive || self.paneView.pressKey != nil) {
        /* Esc mid-drag drops the chip back where it was. */
        [self.paneView cancelInteraction];
        return;
    }
    if (self.paneView.recordingCommand != nil) {
        [self.paneView stopRecordingAndNotify:YES];
        return;
    }
    if (self.paneView.focusedSlider != nil) {
        self.paneView.focusedSlider = nil;
        [self.paneView setNeedsDisplay:YES];
    }
}

/* --- Drawing ------------------------------------------------------------ */

- (void)drawNavRow:(CGContextRef)ctx rect:(NSRect)r symbol:(NSString *)symbol title:(NSString *)title
          selected:(BOOL)selected hot:(BOOL)hot {
    SmSettingsPalette pal = self.pal;
    if (selected) {
        sm_settings_fill_round(ctx, r, SM_DS_R_NAV, pal.wash_selected);
        sm_settings_rim(ctx, r, SM_DS_R_NAV, pal.card_rim_top, sm_settings_alpha(pal.card_rim_bottom, 0.5));
    } else if (hot) {
        sm_settings_fill_round(ctx, r, SM_DS_R_NAV, pal.wash_hover);
    }
    NSRect glyph = NSMakeRect(r.origin.x + 8.0, NSMidY(r) - SM_DS_NAV_TILE / 2.0, SM_DS_NAV_TILE, SM_DS_NAV_TILE);
    sm_settings_symbol(ctx, symbol, glyph, 13.0, NSFontWeightMedium,
        selected ? pal.accent_ink : (hot ? pal.label_primary : pal.label_secondary));
    CGFloat tx = NSMaxX(glyph) + 8.0;
    sm_settings_text_line(title, sm_settings_font(13.0, NSFontWeightMedium),
        (selected || hot) ? pal.label_primary : sm_draw_mix(pal.label_secondary, pal.label_primary, 0.35), tx, NSMidY(r),
        NSMaxX(r) - tx - 6.0, SmSettingsAlignLeft);
}

- (void)drawSidebar:(CGContextRef)ctx {
    SmSettingsPalette pal = self.pal;
    BOOL live = !self.previewMode;

    NSRect sr = [self searchRect];
    BOOL srHot = live && [self.hoverKey isEqualToString:@"search"];
    sm_settings_fill_round(ctx, sr, SM_DS_R_NAV, pal.is_light ? pal.control_well : pal.tonal);
    if (srHot) {
        sm_settings_fill_round(ctx, sr, SM_DS_R_NAV, pal.wash_hover);
    }
    sm_settings_rim(ctx, sr, SM_DS_R_NAV, pal.well_rim_top, pal.well_rim_bottom);
    CGFloat scy = NSMidY(sr);
    sm_settings_symbol(ctx, @"magnifyingglass", NSMakeRect(sr.origin.x + 9.0, scy - 6.5, 13.0, 13.0), 11.5, NSFontWeightMedium,
        pal.label_secondary);
    sm_settings_text_line(@"Search", sm_settings_font(12.5, NSFontWeightRegular), srHot ? pal.label_primary : pal.label_secondary,
        sr.origin.x + 29.0, scy, sr.size.width - 70.0, SmSettingsAlignLeft);
    CGFloat kw = sm_settings_key_hint_w(@"⌘K");
    sm_settings_draw_key_hint(ctx, NSMakeRect(NSMaxX(sr) - 5.5 - kw, scy - SM_DS_KEY_HINT_H / 2.0, kw, SM_DS_KEY_HINT_H), @"⌘K", pal);

    for (NSInteger i = 0; i < (NSInteger)SM_SETTINGS_PANE_COUNT; i++) {
        BOOL hot = live && [self.hoverKey isEqualToString:[NSString stringWithFormat:@"nav.%ld", (long)i]];
        [self drawNavRow:ctx rect:[self navRect:i] symbol:sm_settings_pane_symbol(i) title:sm_settings_pane_title(i)
                selected:i == self.pane hot:hot];
    }

    if ([self updateVisible]) {
        NSRect ur = [self updateRect];
        BOOL clickable = [self updateClickable];
        BOOL hot = live && clickable && [self.hoverKey isEqualToString:@"update"];
        if (hot) {
            sm_settings_fill_round(ctx, ur, SM_DS_R_NAV, pal.wash_hover);
        }
        SmSidebarUpdateSpec spec = sm_sidebar_update_spec(
            self.model.updateStatus, self.model.updateDetail.length > 0
        );
        NSString *label = spec.label;
        BOOL hasDot = spec.dot != SmSidebarUpdateDotNone;
        SmDrawColor dotColor = spec.dot == SmSidebarUpdateDotWarning ? pal.warning : pal.accent;
        CGFloat ucy = NSMidY(ur);
        NSRect tile = NSMakeRect(ur.origin.x + 8.0, ucy - SM_DS_NAV_TILE / 2.0, SM_DS_NAV_TILE, SM_DS_NAV_TILE);
        if (hasDot) {
            sm_settings_dot(ctx, NSMidX(tile), ucy, SM_DS_DOT, dotColor);
        } else {
            sm_settings_symbol(ctx, @"arrow.triangle.2.circlepath", tile, 12.0, NSFontWeightRegular,
                hot ? pal.label_primary : pal.label_tertiary);
        }
        SmDrawColor labelInk = !clickable ? pal.label_tertiary : (hot ? pal.label_primary : pal.label_secondary);
        CGFloat textX = ur.origin.x + 8.0 + SM_DS_NAV_TILE + 8.0;
        sm_settings_text_line(label, sm_settings_font(12.0, NSFontWeightRegular), labelInk,
            textX, ucy, NSMaxX(ur) - 8.0 - textX, SmSettingsAlignLeft);
    }

    if ([self configVisible]) {
        NSRect cr = [self configRect];
        BOOL hot = live && [self.hoverKey isEqualToString:@"config"];
        if (hot) {
            sm_settings_fill_round(ctx, cr, SM_DS_R_NAV, pal.wash_hover);
        }
        CGFloat ccy = NSMidY(cr);
        sm_settings_symbol(ctx, @"doc.text", NSMakeRect(cr.origin.x + 8.0, ccy - SM_DS_NAV_TILE / 2.0, SM_DS_NAV_TILE, SM_DS_NAV_TILE),
            12.0, NSFontWeightRegular, hot ? pal.label_primary : pal.label_tertiary);
        sm_settings_text_line(@"Open config.toml", sm_settings_font(12.0, NSFontWeightRegular),
            hot ? pal.label_primary : pal.label_secondary, cr.origin.x + 8.0 + SM_DS_NAV_TILE + 8.0, ccy, cr.size.width - 64.0,
            SmSettingsAlignLeft);
        sm_settings_symbol(ctx, @"arrow.up.right", NSMakeRect(NSMaxX(cr) - 20.0, ccy - 5.0, 10.0, 10.0), 8.5, NSFontWeightSemibold,
            sm_settings_alpha(pal.label_tertiary, hot ? 1.0 : 0.7));
    }

    sm_settings_hairline(ctx, SM_DS_NAV_INSET, [self footerTop], SM_DS_SIDEBAR_W - SM_DS_NAV_INSET * 2.0, pal.row_sep);
    NSRect icon = [self footerIconRect];
    sm_settings_draw_app_mark(ctx, icon, self.appIcon);
    CGFloat fx = NSMaxX(icon) + 9.0;
    CGFloat fw = SM_DS_SIDEBAR_W - fx - 8.0;
    CGFloat productY = NSMidY(icon) - 7.5;
    NSFont *productFont = sm_settings_font(12.0, NSFontWeightMedium);
    CGFloat productW = fmin(ceil(sm_draw_text_width(kSmProductName, productFont)), fw);
    sm_settings_text_line(kSmProductName, productFont, pal.label_primary, fx, productY, productW + 1.0, SmSettingsAlignLeft);
    NSRect vr = [self versionRect];
    sm_settings_text_line(self.model.version, sm_settings_tabular_font(11.0, NSFontWeightRegular), pal.label_tertiary,
        vr.origin.x, productY + 0.35, vr.size.width, SmSettingsAlignLeft);
    NSRect credit = [self creditRect];
    BOOL creditHot = live && [self.hoverKey isEqualToString:@"credit"];
    if (creditHot) {
        sm_settings_fill_round(ctx, credit, 5.0, pal.wash_hover);
    }
    SmDrawColor creditInk = creditHot ? pal.label_primary : pal.label_tertiary;
    CGFloat leadW = sm_credit_lead_w();
    sm_settings_text_line(kSmCreditLead, sm_settings_font(10.5, NSFontWeightRegular), creditInk, fx, NSMidY(credit), fw,
        SmSettingsAlignLeft);
    sm_settings_text_line(kSmCreditName, sm_settings_font(10.5, NSFontWeightMedium), creditInk, fx + leadW, NSMidY(credit),
        fw - leadW, SmSettingsAlignLeft);

    if (self.previewMode) {
        /* Where macOS 27 puts the real buttons for this window style. */
        const SmDrawColor lights[3] = { pal.traffic_close, pal.traffic_min, pal.traffic_zoom };
        for (int i = 0; i < 3; i++) {
            CGFloat cx = 26.0 + 23.0 * (CGFloat)i;
            sm_settings_dot(ctx, cx, SM_DS_HEADER_CY, 14.0, lights[i]);
            sm_settings_stroke_inside(ctx, NSMakeRect(cx - 7.0, SM_DS_HEADER_CY - 7.0, 14.0, 14.0), 7.0, sm_settings_pixel(ctx),
                sm_draw_black(0.12));
        }
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    SM_SETTINGS_UNUSED(dirtyRect);
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL) {
        return;
    }
    SmSettingsPalette pal = self.pal;
    CGFloat scale = 1.0;
    sm_draw_metrics_for_view(self.previewMode ? nil : self, ctx, 1.0, NULL, &scale);
    NSSize s = self.bounds.size;
    sm_draw_set_fill(ctx, pal.window_bg);
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, s.width, s.height));
    NSRect sheet = [self sheetRect];
    sm_settings_shadow(ctx, sheet, SM_DS_R_BODY, 1.0, 4.0, pal.card_shadow, scale);
    sm_settings_fill_round(ctx, sheet, SM_DS_R_BODY, pal.page_bg);
    sm_settings_rim(ctx, sheet, SM_DS_R_BODY, pal.sheet_rim, sm_settings_alpha(pal.sheet_rim, 0.7));
    sm_settings_text_tracked(sm_settings_pane_title(self.pane), sm_settings_font(18.0, NSFontWeightSemibold), pal.label_primary,
        -0.25, [self columnXInRoot], SM_DS_HEADER_CY);
    [self drawSidebar:ctx];
}

@end

/* ------------------------------------------------------------------------- */
/* Window & controller                                                       */
/* ------------------------------------------------------------------------- */

@interface SmSettingsController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) SmSettingsRootView *root;
@property(nonatomic, assign) BOOL pendingMakeKey;
@property(nonatomic, strong) id activeObserver;
- (int32_t)applyModel:(SmSettingsModel *)model;
@end

static SmSettingsController *g_settings_controller = nil;

/* Dedicated singleton target for the shared app menu so Cmd+, and Cmd+Q work even
 * when the Setup Tour opens before `SmSettingsController` has been created. */
@interface SmAppMenuTarget : NSObject
- (void)showSettingsFromMenu:(id)sender;
- (void)quitFromMenu:(id)sender;
@end

@implementation SmAppMenuTarget

- (void)showSettingsFromMenu:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    SmSettingsController *controller = g_settings_controller;
    NSWindow *win = controller != nil ? controller.window : nil;
    if (win == nil || !(win.isVisible || win.isMiniaturized)) {
        /* Closed or not yet created: ask Blood to open Settings so the window gets a fresh model. */
        const uint8_t payload[2] = { (uint8_t)SM_STATUS_CMD_OPEN_SETTINGS, (uint8_t)SM_WORKSPACE_NONE };
        (void)sm_event_push((uint16_t)SM_EVENT_STATUS_ACTION, 0, payload, (uint32_t)sizeof payload, true);
        return;
    }
    [win makeKeyAndOrderFront:nil];
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    }
}

- (void)quitFromMenu:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    (void)sm_settings_emit((uint8_t)SM_SETTINGS_CMD_QUIT);
}

@end

void sm_install_app_main_menu(void) {
    static BOOL installed = NO;
    static SmAppMenuTarget *target = nil;
    NSApplication *app = NSApp;
    if (installed || app == nil) {
        return;
    }
    installed = YES;
    if (app.mainMenu != nil && app.mainMenu.numberOfItems > 0) {
        return;
    }
    if (target == nil) {
        target = [[SmAppMenuTarget alloc] init];
    }
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@"Main"];

    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"Spaceman" action:NULL keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Spaceman"];
    [appMenu addItemWithTitle:@"About Spaceman" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *settings = [appMenu addItemWithTitle:@"Settings…" action:@selector(showSettingsFromMenu:) keyEquivalent:@","];
    settings.target = target;
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Hide Spaceman" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    /* Blood owns shutdown (it restores parked windows first), so Quit asks it instead of
     * calling `terminate:`, which the app delegate cancels. */
    NSMenuItem *quit = [appMenu addItemWithTitle:@"Quit Spaceman" action:@selector(quitFromMenu:) keyEquivalent:@"q"];
    quit.target = target;
    appItem.submenu = appMenu;
    [mainMenu addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:NULL keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:NSSelectorFromString(@"undo:") keyEquivalent:@"z"];
    NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:NSSelectorFromString(@"redo:") keyEquivalent:@"z"];
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;
    [mainMenu addItem:editItem];

    NSMenuItem *windowItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:NULL keyEquivalent:@""];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [windowMenu addItem:[NSMenuItem separatorItem]];
    [windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    windowItem.submenu = windowMenu;
    [mainMenu addItem:windowItem];

    app.mainMenu = mainMenu;
    app.windowsMenu = windowMenu;
}

@implementation SmSettingsController

- (void)ensureWindow {
    if (self.window != nil) {
        return;
    }
    NSRect rect = NSMakeRect(0.0, 0.0, SM_DS_WINDOW_W, SM_DS_WINDOW_H);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    win.titlebarAppearsTransparent = YES;
    win.titleVisibility = NSWindowTitleHidden;
    win.title = @"Spaceman";
    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"spaceman.unified"];
    win.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    if (@available(macOS 11.0, *)) {
        win.toolbarStyle = NSWindowToolbarStyleUnified;
    }
    win.toolbar = toolbar;
    [win setContentSize:rect.size];
    win.contentMinSize = NSMakeSize(SM_DS_MIN_W, SM_DS_MIN_H);
    win.collectionBehavior |= NSWindowCollectionBehaviorMoveToActiveSpace;
    win.releasedWhenClosed = NO;
    win.movableByWindowBackground = NO;
    win.acceptsMouseMovedEvents = YES;
    win.opaque = YES;
    win.backgroundColor = sm_draw_nscolor(sm_settings_palette(NO).window_bg);
    win.delegate = self;

    SmSettingsRootView *root = [[SmSettingsRootView alloc] initWithFrame:rect previewMode:NO];
    root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    win.contentView = root;
    win.initialFirstResponder = root.paneView;
    [win center];
    [win setFrameAutosaveName:@"SpacemanSettings"];
    self.window = win;
    self.root = root;
    __weak SmSettingsController *weakSelf = self;
    self.activeObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidBecomeActiveNotification
                    object:NSApp
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    SM_SETTINGS_UNUSED(note);
                    SmSettingsController *strongSelf = weakSelf;
                    if (strongSelf == nil || !strongSelf.pendingMakeKey) {
                        return;
                    }
                    strongSelf.pendingMakeKey = NO;
                    if (strongSelf.window != nil && strongSelf.window.isVisible) {
                        [strongSelf.window makeKeyAndOrderFront:nil];
                        [strongSelf.window makeMainWindow];
                    }
                }];
}

- (void)dealloc {
    if (_activeObserver != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:_activeObserver];
    }
}

- (int32_t)applyModel:(SmSettingsModel *)model {
    switch (model.op) {
        case SM_SETTINGS_OP_OPEN: {
            if (NSApp == nil) {
                return SM_ERR_UNAVAILABLE;
            }
            sm_install_app_main_menu();
            [self ensureWindow];
            if (NSApp.activationPolicy != NSApplicationActivationPolicyRegular) {
                [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            }
            [self.root applyModel:model opening:YES];
            [self.window makeKeyAndOrderFront:nil];
            [NSApp activate];
            if (!NSApp.isActive || !self.window.isKeyWindow) {
                /* Cooperative `-[NSApplication activate]` is declined when a deep link
                 * arrives over `control.sock` without the caller yielding activation. */
                self.pendingMakeKey = YES;
                NSInteger winNum = self.window.windowNumber;
                sm_focus_activate_own_window(winNum > 0 ? (CGWindowID)winNum : 0u);
                [self.window makeKeyAndOrderFront:nil];
                [self.window makeMainWindow];
            } else {
                self.pendingMakeKey = NO;
            }
            return SM_OK;
        }
        case SM_SETTINGS_OP_UPDATE: {
            if (self.window == nil || !(self.window.isVisible || self.window.isMiniaturized)) {
                return SM_OK;
            }
            [self.root applyModel:model opening:NO];
            return SM_OK;
        }
        case SM_SETTINGS_OP_CLOSE:
        default: {
            if (self.window != nil && (self.window.isVisible || self.window.isMiniaturized)) {
                [self.window close];
            }
            return SM_OK;
        }
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    self.pendingMakeKey = NO;
    [self.root resetForClose];
    (void)sm_settings_emit((uint8_t)SM_SETTINGS_CMD_CLOSED);
    if (!sm_onboarding_is_visible() && NSApp.activationPolicy != NSApplicationActivationPolicyAccessory) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    [self.root cancelInteraction];
    [self.root clearHover];
}

@end

/* ------------------------------------------------------------------------- */
/* C entry points                                                            */
/* ------------------------------------------------------------------------- */

int32_t spaceman_mac_settings_apply(const uint8_t *payload, uint64_t payload_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (payload == NULL && payload_len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmSettingsModel *model = sm_settings_decode(payload, (size_t)payload_len);
        if (model == nil) {
            sm_log("settings: ignored a malformed settings payload (%llu bytes)", (unsigned long long)payload_len);
            return SM_ERR_INVALID;
        }
        if (g_settings_controller == nil) {
            if (model.op != SM_SETTINGS_OP_OPEN) {
                return SM_OK;
            }
            g_settings_controller = [[SmSettingsController alloc] init];
        }
        return [g_settings_controller applyModel:model];
    }
}

bool sm_settings_is_visible(void) {
    if (!sm_is_main_thread()) {
        return false;
    }
    SmSettingsController *controller = g_settings_controller;
    if (controller == nil || controller.window == nil) {
        return false;
    }
    return controller.window.isVisible || controller.window.isMiniaturized;
}

void sm_settings_cancel_tracking(void) {
    if (!sm_is_main_thread()) {
        /* Common modes, so it also runs while a menu or drag is tracking (where a plain
         * main-queue dispatch would wait until tracking ends). */
        CFRunLoopRef main = CFRunLoopGetMain();
        CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
            @autoreleasepool {
                sm_settings_cancel_tracking();
            }
        });
        CFRunLoopWakeUp(main);
        return;
    }
    SmSettingsController *controller = g_settings_controller;
    if (controller == nil || controller.root == nil) {
        return;
    }
    [controller.root cancelInteraction];
}

NSView *sm_preview_build_settings(const uint8_t *payload, size_t len, CGSize size) {
    SmSettingsModel *model = sm_settings_decode(payload, len);
    if (model == nil || model.op == SM_SETTINGS_OP_CLOSE) {
        return nil;
    }
    bool previous = g_sm_settings_preview_emit_suppressed;
    g_sm_settings_preview_emit_suppressed = true;
    SmSettingsRootView *root = [[SmSettingsRootView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)
                                                             previewMode:YES];
    NSAppearanceName name = model.appearance == SM_SETTINGS_APPEARANCE_LIGHT ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua;
    root.appearance = [NSAppearance appearanceNamed:name];
    [root applyModel:model opening:YES];
    [root relayoutChildren];
    g_sm_settings_preview_emit_suppressed = previous;
    return root;
}
