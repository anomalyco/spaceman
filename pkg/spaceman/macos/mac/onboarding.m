/* Native AppKit four-step Setup Tour (Onboarding) window (`SM_WIRE_ONBOARDING`, kind 17).
 *
 * Steps: Welcome, Setup (Accessibility + conflicts), Arrange ("Your workspaces"), and Try it
 * (464x290 miniature desktop in `onboarding_stage.m` + prompt card + modifier/login options).
 *
 * Single flipped, custom-drawn `SmOnboardingRootView` built from an immutable decoded
 * `SmOnboardingModel`, so the live window and the headless 2x `preview.m` renderer draw
 * identical pixels with zero `NSWindow` or `NSApp` calls in preview mode.
 *
 * Privacy invariant: zero observed window titles, `AXDocument` paths, or `window-memory.json`
 * entries ever enter this file's models, wire payloads, logs, tooltips, or snapshots.
 */
#include "onboarding_shared.h"
#include "overlay_panel.h"
#include "spaceman_mac_test.h"

#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <string.h>

#define SM_OB_WIN_W          860.0
#define SM_OB_WIN_H          640.0
#define SM_OB_MIN_W          800.0
#define SM_OB_MIN_H          600.0
#define SM_OB_TOP_H          48.0
#define SM_OB_TRAFFIC_X      18.0
#define SM_OB_TRAFFIC_Y      18.0
#define SM_OB_COL_W          520.0
#define SM_OB_BOARD_W        640.0
#define SM_OB_FOOTER_PT      12.0
#define SM_OB_FOOTER_PB      28.0
#define SM_OB_FOOTER_H       32.0
#define SM_OB_FOOTER_TOTAL   (SM_OB_FOOTER_PT + SM_OB_FOOTER_H + SM_OB_FOOTER_PB)

/* Arrange board geometry (matches oracle `agent/src/onboarding/arrange.rs`). */
#define SM_OB_CARD_GAP       12.0
#define SM_OB_CARD_MAX_W     184.0
#define SM_OB_PER_ROW        5u
#define SM_OB_HEAD_H         20.0
#define SM_OB_HEAD_GAP       6.0
#define SM_OB_ROW_GAP        20.0
#define SM_OB_CAPTION_H      20.0
#define SM_OB_ASPECT         1.6
#define SM_OB_TILE_INSET     5.0
#define SM_OB_TILE_GAP       4.0
#define SM_OB_ICON_MIN       12.0
#define SM_OB_ICON_MAX       32.0
#define SM_OB_STRIP_GAP      16.0
#define SM_OB_STRIP_H        32.0
#define SM_OB_DRAG_SLOP      4.0

/* Try-it prompt geometry (matches oracle `agent/src/onboarding/prompt.rs`). */
#define SM_OB_PROMPT_H       56.0
#define SM_OB_PROMPT_INSET   16.0
#define SM_OB_MARK_W         12.0
#define SM_OB_MARK_H         4.0
#define SM_OB_SEAL           28.0

#define SM_OB_DROP_NONE      0
#define SM_OB_DROP_FLOAT     255

static bool g_sm_onboarding_preview_suppressed = false;

/* ------------------------------------------------------------------------- */
/* Decoded model                                                             */
/* ------------------------------------------------------------------------- */

@interface SmOnboardingConflict : NSObject
@property(nonatomic, assign) uint8_t kind;
@property(nonatomic, assign) int32_t pid;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, copy) NSString *name;
- (NSString *)label;
- (NSString *)actionLabel;
@end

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

@interface SmOnboardingWorkspaceCard : NSObject
@property(nonatomic, assign) uint8_t workspace;
@property(nonatomic, assign) uint8_t screen;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, copy) NSArray<NSString *> *keycaps;
@property(nonatomic, copy) NSArray<NSString *> *tiles;
@end

@implementation SmOnboardingWorkspaceCard
@end

@interface SmOnboardingKeycap : NSObject
@property(nonatomic, copy) NSString *legend;
@property(nonatomic, assign) BOOL down;
@end

@implementation SmOnboardingKeycap
@end

@interface SmOnboardingModel : NSObject
@property(nonatomic, assign) uint8_t op;
@property(nonatomic, assign) uint8_t appearance;
@property(nonatomic, assign) uint8_t step;
@property(nonatomic, assign) uint8_t direction;
@property(nonatomic, assign) uint8_t stepIndex;
@property(nonatomic, assign) uint8_t stepCount;
@property(nonatomic, assign) uint8_t accessibility;
@property(nonatomic, assign) uint8_t flags0;
@property(nonatomic, assign) uint8_t flags1;
@property(nonatomic, assign) uint8_t loginStatus;
@property(nonatomic, copy) NSString *loginError;
@property(nonatomic, copy) NSString *permissionListName;
@property(nonatomic, copy) NSString *permissionWaitingHint;
@property(nonatomic, copy) NSString *undoNotice;
@property(nonatomic, copy) NSArray<SmOnboardingConflict *> *conflicts;
@property(nonatomic, copy) NSArray<SmOnboardingWorkspaceCard *> *workspaces;
@property(nonatomic, copy) NSArray<NSString *> *floating;
@property(nonatomic, assign) uint8_t demoWorkspace;
@property(nonatomic, assign) SmOnboardingDemoDesk desk0;
@property(nonatomic, assign) SmOnboardingDemoDesk desk1;
@property(nonatomic, assign) uint8_t learnedCount;
@property(nonatomic, assign) uint8_t lessonCount;
@property(nonatomic, assign) uint8_t promptKind;
@property(nonatomic, assign) uint8_t promptIndex;
@property(nonatomic, copy) NSString *promptTitle;
@property(nonatomic, copy) NSArray<SmOnboardingKeycap *> *promptKeycaps;
@property(nonatomic, copy) NSString *shortcutModifier;
- (BOOL)hasF0:(uint8_t)bit;
- (BOOL)showModifierPicker;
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

static SmOnboardingModel *sm_onboarding_decode(const uint8_t *data, size_t len) {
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

static void sm_ob_buf_put_str(SmBuf *b, NSString *s) {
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
    if (!g_sm_onboarding_preview_suppressed) {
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

static void sm_ob_emit(uint8_t cmd) {
    if (g_sm_onboarding_preview_suppressed) {
        return;
    }
    (void)sm_event_push((uint16_t)SM_EVENT_ONBOARDING_ACTION, 0, &cmd, 1u, true);
}

static void sm_ob_emit_resolve(SmOnboardingConflict *c) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_RESOLVE_CONFLICT);
    sm_buf_put_u8(&b, c.kind);
    sm_buf_put_i32(&b, c.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER ? c.pid : 0);
    sm_ob_buf_put_str(&b, c.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER ? c.bundleId : @"");
    sm_ob_buf_put_str(&b, c.kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER ? c.name : @"");
    (void)sm_ob_send(&b);
}

static void sm_ob_emit_cycle_tile(uint8_t from_ws, uint32_t index) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_CYCLE_TILE);
    sm_buf_put_u8(&b, from_ws);
    sm_buf_put_u32(&b, index);
    (void)sm_ob_send(&b);
}

static void sm_ob_emit_move_tile(uint8_t from_ws, uint32_t index, uint8_t to_ws) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_MOVE_TILE);
    sm_buf_put_u8(&b, from_ws);
    sm_buf_put_u32(&b, index);
    sm_buf_put_u8(&b, to_ws);
    (void)sm_ob_send(&b);
}

static void sm_ob_emit_set_floating(NSString *bundle_id, BOOL floating) {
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

static void sm_ob_emit_modifier(NSString *modifier) {
    if (modifier.length == 0) {
        return;
    }
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_SET_SHORTCUT_MODIFIER);
    sm_ob_buf_put_str(&b, modifier);
    (void)sm_ob_send(&b);
}

static uint8_t sm_ob_mods_from_flags(NSEventModifierFlags flags) {
    uint8_t mods = 0u;
    if ((flags & NSEventModifierFlagControl) != 0) { mods |= (uint8_t)SM_SETTINGS_MOD_CONTROL; }
    if ((flags & NSEventModifierFlagOption) != 0)  { mods |= (uint8_t)SM_SETTINGS_MOD_OPTION; }
    if ((flags & NSEventModifierFlagShift) != 0)   { mods |= (uint8_t)SM_SETTINGS_MOD_SHIFT; }
    if ((flags & NSEventModifierFlagCommand) != 0) { mods |= (uint8_t)SM_SETTINGS_MOD_COMMAND; }
    return mods;
}

static void sm_ob_emit_key(uint16_t key_code, uint8_t mods, NSString *chars) {
    SmBuf b;
    sm_buf_init(&b, false);
    sm_buf_put_u8(&b, (uint8_t)SM_ONBOARDING_ACTION_KEY_PRESSED);
    sm_buf_put_u16(&b, key_code);
    sm_buf_put_u8(&b, mods);
    sm_ob_buf_put_str(&b, chars);
    (void)sm_ob_send(&b);
}

static void sm_ob_emit_mods(uint8_t mods) {
    if (g_sm_onboarding_preview_suppressed) {
        return;
    }
    const uint8_t payload[2] = { (uint8_t)SM_ONBOARDING_ACTION_MODIFIERS_CHANGED, mods };
    (void)sm_event_push((uint16_t)SM_EVENT_ONBOARDING_ACTION, 0, payload, 2u, true);
}

/* ------------------------------------------------------------------------- */
/* Known conflicting window managers (matches oracle `agent/src/apps.rs`)    */
/* ------------------------------------------------------------------------- */

typedef struct SmKnownWm {
    const char *bundle_id;
    const char *name;
} SmKnownWm;

static const SmKnownWm kSmKnownWms[] = {
    { "bobko.aerospace", "AeroSpace" },
    { "com.amethyst.Amethyst", "Amethyst" },
    { "com.knollsoft.Rectangle", "Rectangle" },
    { "com.knollsoft.Hookshot", "Rectangle Pro" },
    { "com.crowdcafe.windowmagnet", "Magnet" },
    { "com.hegenberg.BetterSnapTool", "BetterSnapTool" },
    { "com.KaiMrgn.Loop", "Loop" },
    { "co.soffes.Swish", "Swish" },
    { "com.highlyopinionated.swish", "Swish" },
};

static const int64_t kSmEdgeTilingSinceMajor = 15;

static uint8_t sm_ob_ascii_lower(uint8_t c) {
    return (c >= (uint8_t)'A' && c <= (uint8_t)'Z') ? (uint8_t)(c + 32u) : c;
}

static bool sm_ob_eq_ignore_ascii_case(const uint8_t *a, size_t a_len, const char *b) {
    size_t b_len = strlen(b);
    if (a == NULL || a_len != b_len) {
        return false;
    }
    for (size_t i = 0; i < a_len; i++) {
        if (sm_ob_ascii_lower(a[i]) != sm_ob_ascii_lower((uint8_t)b[i])) {
            return false;
        }
    }
    return true;
}

/* Matches `OnboardingConflict.window_manager_name` (strict ASCII case-insensitive). */
static const char *sm_ob_known_wm_name_for(
    const uint8_t *bundle, size_t bundle_len,
    const uint8_t *exe, size_t exe_len
) {
    if (bundle != NULL && bundle_len > 0u) {
        size_t n = sizeof(kSmKnownWms) / sizeof(kSmKnownWms[0]);
        for (size_t i = 0; i < n; i++) {
            if (sm_ob_eq_ignore_ascii_case(bundle, bundle_len, kSmKnownWms[i].bundle_id)) {
                return kSmKnownWms[i].name;
            }
        }
    }
    if (exe != NULL && exe_len > 0u && sm_ob_eq_ignore_ascii_case(exe, exe_len, "yabai")) {
        return "yabai";
    }
    return NULL;
}

static NSString *sm_ob_known_wm_name(NSRunningApplication *app) {
    if (app == nil) {
        return nil;
    }
    NSData *bundle = app.bundleIdentifier.length > 0
        ? [app.bundleIdentifier dataUsingEncoding:NSUTF8StringEncoding]
        : nil;
    NSString *exeName = app.executableURL.lastPathComponent;
    NSData *exe = exeName.length > 0
        ? [exeName dataUsingEncoding:NSUTF8StringEncoding]
        : nil;
    const char *match = sm_ob_known_wm_name_for(
        bundle != nil ? (const uint8_t *)bundle.bytes : NULL,
        bundle != nil ? (size_t)bundle.length : 0u,
        exe != nil ? (const uint8_t *)exe.bytes : NULL,
        exe != nil ? (size_t)exe.length : 0u
    );
    return match != NULL ? [NSString stringWithUTF8String:match] : nil;
}

/* Lexicographical UTF-8 byte order matching Blood `std.BTreeMap<str, ...>`. */
static NSComparisonResult sm_ob_compare_utf8(NSString *a, NSString *b) {
    NSData *da = a != nil ? [a dataUsingEncoding:NSUTF8StringEncoding] : nil;
    NSData *db = b != nil ? [b dataUsingEncoding:NSUTF8StringEncoding] : nil;
    size_t la = da != nil ? (size_t)da.length : 0u;
    size_t lb = db != nil ? (size_t)db.length : 0u;
    size_t n = la < lb ? la : lb;
    int cmp = n > 0u ? memcmp(da.bytes, db.bytes, n) : 0;
    if (cmp < 0) {
        return NSOrderedAscending;
    }
    if (cmp > 0) {
        return NSOrderedDescending;
    }
    return la < lb ? NSOrderedAscending : (la > lb ? NSOrderedDescending : NSOrderedSame);
}

/* Tristate: 0 = unset, 1 = false, 2 = true. Matches `OnboardingConflict.switch_on`. */
static bool sm_ob_switch_on(uint8_t stored, bool unset_default) {
    return stored == 0u ? unset_default : (stored == 2u);
}

static bool sm_ob_edge_tiling_on(int64_t major_version, const uint8_t stored[3]) {
    if (major_version < kSmEdgeTilingSinceMajor) {
        return false;
    }
    for (size_t i = 0; i < 3u; i++) {
        if (sm_ob_switch_on(stored[i], true)) {
            return true;
        }
    }
    return false;
}

static uint8_t sm_ob_pref_tristate(CFStringRef key) {
    Boolean exists = false;
    Boolean val = CFPreferencesGetAppBooleanValue(key, CFSTR("com.apple.WindowManager"), &exists);
    if (!exists) {
        return 0u;
    }
    return val != false ? 2u : 1u;
}

/* ------------------------------------------------------------------------- */
/* Arrange Dwindle & board geometry                                          */
/* ------------------------------------------------------------------------- */

typedef struct SmObCardGeom {
    uint8_t workspace;
    int8_t caption; /* -1 = none, 0 = Main, 1 = Secondary */
    NSRect head;
    NSRect mini;
    NSRect hit;
} SmObCardGeom;

static void sm_ob_dwindle_rects(NSRect mini, NSUInteger count, NSRect *out) {
    CGFloat rx = 0.0;
    CGFloat ry = 0.0;
    CGFloat rw = 1.0;
    CGFloat rh = 1.0;
    CGFloat innerW = fmax(mini.size.width - 2.0 * SM_OB_TILE_INSET, 1.0);
    CGFloat innerH = fmax(mini.size.height - 2.0 * SM_OB_TILE_INSET, 1.0);
    for (NSUInteger i = 0; i < count; i++) {
        CGFloat ux = rx;
        CGFloat uy = ry;
        CGFloat uw = rw;
        CGFloat uh = rh;
        if (i + 1 < count) {
            if (rw * SM_OB_ASPECT >= rh) {
                uw = rw / 2.0;
                rx += uw;
                rw = uw;
            } else {
                uh = rh / 2.0;
                ry += uh;
                rh = uh;
            }
        }
        CGFloat lx = mini.origin.x + SM_OB_TILE_INSET + ux * innerW + (ux > 0.001 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        CGFloat ex = ux + uw;
        CGFloat tx = mini.origin.x + SM_OB_TILE_INSET + ex * innerW - (ex < 0.999 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        CGFloat ly = mini.origin.y + SM_OB_TILE_INSET + uy * innerH + (uy > 0.001 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        CGFloat ey = uy + uh;
        CGFloat ty = mini.origin.y + SM_OB_TILE_INSET + ey * innerH - (ey < 0.999 ? SM_OB_TILE_GAP / 2.0 : 0.0);
        out[i] = NSMakeRect(lx, ly, fmax(tx - lx, 2.0), fmax(ty - ly, 2.0));
    }
}

/* `fit` in [0, 1]: 1.0 keeps full oracle spacing and 1.6-aspect card height;
 * lower values gently tighten vertical gaps and card height when Arrange is crowded. */
static CGFloat sm_ob_board_layout(
    NSArray<SmOnboardingWorkspaceCard *> *cards, CGFloat origin_x, CGFloat origin_y,
    CGFloat fit, SmObCardGeom *out_cards, NSRect *out_strip,
    CGFloat *out_caption_h, CGFloat *out_strip_gap
) {
    CGFloat t = fmax(0.0, fmin(1.0, fit));
    NSUInteger raw = cards.count;
    NSUInteger count = raw > 0 ? raw : 1;
    BOOL dual = NO;
    for (SmOnboardingWorkspaceCard *c in cards) {
        if (c.screen == SM_ONBOARDING_SCREEN_SECONDARY) {
            dual = YES;
            break;
        }
    }
    NSUInteger perRow = count < SM_OB_PER_ROW ? count : SM_OB_PER_ROW;
    CGFloat cardW = floor(fmin((SM_OB_BOARD_W - SM_OB_CARD_GAP * (CGFloat)(perRow - 1)) / (CGFloat)perRow, SM_OB_CARD_MAX_W));
    CGFloat baseMiniH = round(cardW / SM_OB_ASPECT);
    CGFloat miniH = round(baseMiniH * (0.76 + 0.24 * t));
    CGFloat headGap = round(4.0 + (SM_OB_HEAD_GAP - 4.0) * t);
    CGFloat rowGap = round(10.0 + (SM_OB_ROW_GAP - 10.0) * t);
    CGFloat stripGap = round(10.0 + (SM_OB_STRIP_GAP - 10.0) * t);
    CGFloat captionH = dual ? round(16.0 + (SM_OB_CAPTION_H - 16.0) * t) : 0.0;
    CGFloat rowH = captionH + SM_OB_HEAD_H + headGap + miniH;
    BOOL namedMain = NO;
    BOOL namedSecond = NO;
    if (out_cards != NULL) {
        for (NSUInteger i = 0; i < raw; i++) {
            SmOnboardingWorkspaceCard *c = cards[i];
            NSUInteger line = i / perRow;
            NSUInteger col = i % perRow;
            NSUInteger rem = count - line * perRow;
            NSUInteger inLine = rem < perRow ? rem : perRow;
            CGFloat lineW = (CGFloat)inLine * cardW + (CGFloat)(inLine - 1) * SM_OB_CARD_GAP;
            CGFloat cx = origin_x + round((SM_OB_BOARD_W - lineW) / 2.0) + (CGFloat)col * (cardW + SM_OB_CARD_GAP);
            CGFloat cy = origin_y + (CGFloat)line * (rowH + rowGap) + captionH;
            int8_t cap = -1;
            if (dual) {
                if (c.screen == SM_ONBOARDING_SCREEN_MAIN && !namedMain) {
                    namedMain = YES;
                    cap = 0;
                } else if (c.screen == SM_ONBOARDING_SCREEN_SECONDARY && !namedSecond) {
                    namedSecond = YES;
                    cap = 1;
                }
            }
            out_cards[i].workspace = c.workspace;
            out_cards[i].caption = cap;
            out_cards[i].head = NSMakeRect(cx, cy, cardW, SM_OB_HEAD_H);
            out_cards[i].mini = NSMakeRect(cx, cy + SM_OB_HEAD_H + headGap, cardW, miniH);
            out_cards[i].hit = NSMakeRect(cx, cy, cardW, SM_OB_HEAD_H + headGap + miniH);
        }
    }
    NSUInteger lines = (count + perRow - 1) / perRow;
    CGFloat stripY = (CGFloat)lines * rowH + (CGFloat)(lines - 1) * rowGap + stripGap;
    if (out_strip != NULL) {
        *out_strip = NSMakeRect(origin_x, origin_y + stripY, SM_OB_BOARD_W, SM_OB_STRIP_H);
    }
    if (out_caption_h != NULL) {
        *out_caption_h = captionH;
    }
    if (out_strip_gap != NULL) {
        *out_strip_gap = stripGap;
    }
    return stripY + SM_OB_STRIP_H;
}

static CGFloat sm_ob_tile_icon_size(NSSize s) {
    CGFloat v = fmin(s.width, s.height) - 8.0;
    return fmax(SM_OB_ICON_MIN, fmin(SM_OB_ICON_MAX, v));
}

/* ------------------------------------------------------------------------- */
/* Small drawing helpers                                                     */
/* ------------------------------------------------------------------------- */

static void sm_ob_draw_wrapped_centered(
    NSString *text, NSFont *font, SmDrawColor color, CGFloat cx, CGFloat top_y, CGFloat max_w, CGFloat line_h
) {
    if (text.length == 0 || font == nil) {
        return;
    }
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    ps.minimumLineHeight = line_h;
    ps.maximumLineHeight = line_h;
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: sm_draw_nscolor(color),
        NSParagraphStyleAttributeName: ps,
    };
    NSRect box = NSMakeRect(cx - max_w / 2.0, top_y, max_w, line_h * 4.0);
    sm_draw_text_run(NULL, ^CGRect{ return box; }, ^(CGContextRef unused) {
        (void)unused;
        [text drawWithRect:box options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
                attributes:attrs context:nil];
    });
}

static NSDictionary *sm_ob_wrapped_left_attrs(NSFont *font, SmDrawColor color, CGFloat line_h) {
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentLeft;
    ps.minimumLineHeight = line_h;
    ps.maximumLineHeight = line_h;
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    return @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: sm_draw_nscolor(color),
        NSParagraphStyleAttributeName: ps,
    };
}

static CGFloat sm_ob_measure_wrapped(NSString *text, NSDictionary *attrs, CGFloat max_w, CGFloat min_h) {
    if (text.length == 0 || attrs == nil || !(max_w > 1.0)) {
        return 0.0;
    }
    NSRect bounds = [text boundingRectWithSize:NSMakeSize(max_w, CGFLOAT_MAX)
                                       options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                    attributes:attrs
                                       context:nil];
    return fmax(min_h, ceil(bounds.size.height));
}

static void sm_ob_draw_heading(NSString *heading, CGFloat cx, CGFloat top_y, SmSettingsPalette pal) {
    NSFontWeight weight = pal.is_light ? NSFontWeightSemibold : NSFontWeightMedium;
    NSFont *font = sm_settings_font(26.0, weight);
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSKernAttributeName: @(-0.35),
        NSForegroundColorAttributeName: sm_draw_nscolor(pal.label_primary),
    };
    NSSize sz = [heading sizeWithAttributes:attrs];
    CGFloat x = round(cx - sz.width / 2.0);
    sm_settings_text_tracked(heading, font, pal.label_primary, -0.35, x, top_y + 16.0);
}

static void sm_ob_draw_card(CGContextRef ctx, NSRect r, SmSettingsPalette pal, CGFloat scale) {
    sm_settings_shadow(ctx, r, SM_DS_R_CARD, 1.0, 3.0, pal.card_shadow, scale);
    sm_settings_fill_round(ctx, r, SM_DS_R_CARD, pal.group_bg);
    sm_settings_rim(ctx, r, SM_DS_R_CARD, pal.card_rim_top, pal.card_rim_bottom);
}

static CGFloat sm_ob_footer_button_w(NSString *label, BOOL forward) {
    NSFont *font = sm_settings_font(13.0, NSFontWeightMedium);
    CGFloat w = ceil(sm_draw_text_width(label, font)) + 28.0;
    if (forward) {
        w += 13.0;
    }
    return fmax(w, 72.0);
}

static void sm_ob_draw_footer_button(
    CGContextRef ctx, NSRect r, NSString *label, SmSettingsButtonTone tone, BOOL forward,
    BOOL enabled, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    CGContextSaveGState(ctx);
    if (!enabled) {
        CGContextSetAlpha(ctx, 0.42);
        CGContextBeginTransparencyLayer(ctx, NULL);
        fx = SmSettingsInteractIdle;
    }
    if (tone == SmSettingsButtonAccent) {
        sm_settings_shadow(ctx, r, 8.0, 1.0, 3.0, pal.control_shadow, scale);
        SmDrawColor top = pal.accent;
        SmDrawColor bot = pal.accent_deep;
        if (fx == SmSettingsInteractHover) {
            top = sm_draw_mix(top, sm_draw_white(1.0), 0.08);
            bot = sm_draw_mix(bot, sm_draw_white(1.0), 0.05);
        } else if (fx == SmSettingsInteractPress) {
            top = sm_draw_mix(top, sm_draw_black(1.0), 0.08);
            bot = sm_draw_mix(bot, sm_draw_black(1.0), 0.10);
        }
        sm_settings_gradient_round(ctx, r, 8.0, top, bot);
        sm_settings_rim(ctx, r, 8.0, sm_draw_white(0.28), sm_draw_black(0.16));
    } else if (tone == SmSettingsButtonQuiet) {
        if (fx != SmSettingsInteractIdle) {
            sm_settings_fill_round(ctx, r, 8.0, sm_settings_wash(pal, fx));
        }
    } else {
        sm_settings_draw_bezel(ctx, r, 8.0, fx, pal, scale);
    }

    SmDrawColor ink = tone == SmSettingsButtonAccent
        ? sm_draw_white(0.98)
        : (tone == SmSettingsButtonQuiet && fx == SmSettingsInteractIdle ? pal.label_secondary : pal.label_primary);
    NSFont *font = sm_settings_font(13.0, tone == SmSettingsButtonAccent ? NSFontWeightSemibold : NSFontWeightMedium);
    CGFloat tw = ceil(sm_draw_text_width(label, font));
    CGFloat total = tw + (forward ? 13.0 : 0.0);
    CGFloat tx = NSMidX(r) - total / 2.0;
    sm_settings_text_line(label, font, ink, tx, NSMidY(r), tw + 2.0, SmSettingsAlignLeft);
    if (forward) {
        sm_settings_symbol(ctx, @"chevron.right", NSMakeRect(tx + tw + 4.0, NSMidY(r) - 5.0, 9.0, 10.0),
            9.5, NSFontWeightSemibold, sm_settings_alpha(ink, 0.92));
    }
    if (!enabled) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);
}

static void sm_ob_draw_spinner(CGContextRef ctx, NSPoint center, CGFloat radius, CGFloat phase, SmDrawColor color) {
    const int spokes = 8;
    CGContextSaveGState(ctx);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineWidth(ctx, 1.7);
    for (int i = 0; i < spokes; i++) {
        CGFloat angle = ((CGFloat)i / (CGFloat)spokes) * (CGFloat)(2.0 * M_PI);
        CGFloat rel = fmod((CGFloat)i / (CGFloat)spokes - phase + 10.0, 1.0);
        CGFloat alpha = 0.20 + 0.80 * (1.0 - rel);
        sm_draw_set_stroke(ctx, sm_settings_alpha(color, alpha));
        CGFloat r0 = radius * 0.48;
        CGFloat r1 = radius;
        CGContextMoveToPoint(ctx, center.x + cos(angle) * r0, center.y + sin(angle) * r0);
        CGContextAddLineToPoint(ctx, center.x + cos(angle) * r1, center.y + sin(angle) * r1);
        CGContextStrokePath(ctx);
    }
    CGContextRestoreGState(ctx);
}

static void sm_ob_draw_checkbox(
    CGContextRef ctx, NSRect box, BOOL checked, SmSettingsInteract fx, SmSettingsPalette pal, CGFloat scale
) {
    if (checked) {
        sm_settings_shadow(ctx, box, 4.0, 0.5, 1.5, pal.control_shadow, scale);
        SmDrawColor top = fx == SmSettingsInteractPress ? pal.accent_deep : pal.accent;
        sm_settings_gradient_round(ctx, box, 4.0, top, pal.accent_deep);
        sm_settings_rim(ctx, box, 4.0, sm_draw_white(0.28), sm_draw_black(0.16));
        CGContextSaveGState(ctx);
        sm_draw_set_stroke(ctx, sm_draw_white(0.98));
        CGContextSetLineWidth(ctx, 1.65);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextMoveToPoint(ctx, box.origin.x + 3.6, box.origin.y + 7.8);
        CGContextAddLineToPoint(ctx, box.origin.x + 6.3, box.origin.y + 10.5);
        CGContextAddLineToPoint(ctx, box.origin.x + 11.4, box.origin.y + 4.8);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    } else {
        sm_settings_fill_round(ctx, box, 4.0, pal.field_bg);
        if (fx != SmSettingsInteractIdle) {
            sm_settings_fill_round(ctx, box, 4.0, sm_settings_wash(pal, fx));
        }
        sm_settings_rim(ctx, box, 4.0, pal.bezel_rim_top, pal.bezel_rim_bottom);
    }
}

static CGFloat sm_ob_prompt_cap_w(NSString *legend) {
    NSFont *font = sm_settings_font(12.5, NSFontWeightMedium);
    return fmax(26.0, ceil(sm_draw_text_width(legend, font)) + 14.0);
}

static CGFloat sm_ob_draw_prompt_keycaps(
    CGContextRef ctx, NSArray<SmOnboardingKeycap *> *caps, CGFloat right_x, CGFloat cy,
    SmSettingsPalette pal, CGFloat scale
) {
    if (caps.count == 0) {
        return right_x;
    }
    const CGFloat capH = 26.0;
    const CGFloat gap = 4.0;
    const CGFloat pad = 4.0;
    CGFloat innerW = 0.0;
    for (NSUInteger i = 0; i < caps.count; i++) {
        innerW += sm_ob_prompt_cap_w(caps[i].legend);
        if (i > 0) {
            innerW += gap;
        }
    }
    NSRect tray = NSMakeRect(right_x - innerW - pad * 2.0, cy - (capH + pad * 2.0) / 2.0,
        innerW + pad * 2.0, capH + pad * 2.0);
    sm_settings_fill_round(ctx, tray, 9.0, pal.control_well);
    sm_settings_rim(ctx, tray, 9.0, pal.well_rim_top, pal.well_rim_bottom);

    CGFloat x = tray.origin.x + pad;
    NSFont *font = sm_settings_font(12.5, NSFontWeightMedium);
    for (SmOnboardingKeycap *cap in caps) {
        CGFloat w = sm_ob_prompt_cap_w(cap.legend);
        CGFloat sink = cap.down ? 1.5 : 0.0;
        NSRect r = NSMakeRect(x, cy - capH / 2.0 + sink, w, capH - sink * 0.5);
        if (!cap.down) {
            sm_settings_shadow(ctx, r, 6.0, 1.5, 2.0, pal.key_shadow, scale);
            sm_settings_fill_round(ctx, NSMakeRect(r.origin.x, r.origin.y + 1.5, r.size.width, r.size.height - 0.5),
                6.0, pal.key_skirt);
            sm_settings_gradient_round(ctx, r, 6.0, pal.key_top, pal.key_bottom);
            sm_settings_rim(ctx, r, 6.0, pal.key_highlight, pal.key_rim);
        } else {
            SmDrawColor fill = sm_draw_mix(pal.key_bottom, pal.accent, pal.is_light ? 0.16 : 0.24);
            sm_settings_fill_round(ctx, r, 6.0, fill);
            sm_settings_stroke_inside(ctx, r, 6.0, 1.0, sm_settings_alpha(pal.accent, 0.55));
        }
        SmDrawColor ink = cap.down ? (pal.is_light ? pal.accent_deep : sm_draw_white(0.98)) : pal.label_primary;
        sm_settings_text_ink_centered(ctx, cap.legend, font, ink, NSMakePoint(NSMidX(r), NSMidY(r)));
        x += w + gap;
    }
    return tray.origin.x;
}

static NSString *sm_ob_login_note(SmOnboardingModel *m, BOOL *out_danger) {
    *out_danger = NO;
    if (m.loginStatus == SM_LOGIN_REQUIRES_APPROVAL && [m hasF0:SM_ONBOARDING_F0_LAUNCH_AT_LOGIN]) {
        return @"Approve Spaceman in System Settings \u203a General \u203a Login Items.";
    }
    if (m.loginStatus == SM_SETTINGS_LOGIN_FAILED) {
        *out_danger = YES;
        return m.loginError.length > 0 ? m.loginError : @"macOS didn\u2019t accept the change.";
    }
    return nil;
}

/* ------------------------------------------------------------------------- */
/* Hit targets                                                               */
/* ------------------------------------------------------------------------- */

@interface SmObHit : NSObject
@property(nonatomic, assign) NSRect rect;
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) void (^action)(void);
@property(nonatomic, assign) BOOL isTile;
@property(nonatomic, assign) uint8_t tileWorkspace;
@property(nonatomic, assign) uint32_t tileIndex;
@property(nonatomic, copy) NSString *tileBundle;
@property(nonatomic, assign) NSSize tileSize;
@property(nonatomic, copy) NSString *tooltip;
@end

@implementation SmObHit
@end

static void sm_ob_position_traffic_lights(NSWindow *win);

/* ------------------------------------------------------------------------- */
/* Root view                                                                 */
/* ------------------------------------------------------------------------- */

@interface SmOnboardingRootView : NSView
@property(nonatomic, assign) BOOL previewMode;
@property(nonatomic, strong) SmOnboardingModel *model;
@property(nonatomic, assign) SmSettingsPalette pal;
@property(nonatomic, strong) NSMutableArray<SmObHit *> *hits;
@property(nonatomic, strong) NSTrackingArea *trackingArea;
@property(nonatomic, copy) NSString *hoverKey;
@property(nonatomic, copy) NSString *pressKey;
@property(nonatomic, assign) BOOL pressInside;
/* Arrange tile drag state. */
@property(nonatomic, assign) BOOL tilePressActive;
@property(nonatomic, assign) BOOL tileDragging;
@property(nonatomic, assign) uint8_t dragFromWs;
@property(nonatomic, assign) uint32_t dragIndex;
@property(nonatomic, copy) NSString *dragBundle;
@property(nonatomic, assign) NSSize dragTileSize;
@property(nonatomic, assign) NSPoint dragStart;
@property(nonatomic, assign) NSPoint dragPoint;
@property(nonatomic, assign) NSInteger dropTarget; /* 0 = none, 1..106 = ws, 255 = float */
@property(nonatomic, strong) NSMutableArray<NSValue *> *cardDropRects;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *cardDropWs;
@property(nonatomic, assign) NSRect stripDropRect;
/* Arrange vertical scroll and active hit-rect clip (prevents overflow into the footer). */
@property(nonatomic, assign) CGFloat arrangeScrollY;
@property(nonatomic, assign) CGFloat arrangeMaxScroll;
@property(nonatomic, assign) NSRect arrangeViewport;
@property(nonatomic, assign) NSRect activeHitClip;
/* Lightweight live-only animation (step slide/fade, stage pose, waiting spinner). */
@property(nonatomic, strong) NSTimer *animTimer;
@property(nonatomic, assign) CFTimeInterval lastTick;
@property(nonatomic, assign) CGFloat stepAlpha;
@property(nonatomic, assign) CGFloat stepOffsetX;
@property(nonatomic, assign) CGFloat spinnerPhase;
@property(nonatomic, assign) BOOL hasStagePose;
@property(nonatomic, assign) SmOnboardingStagePose stagePose;
@property(nonatomic, assign) SmOnboardingStagePose stageTarget;
@property(nonatomic, assign) uint8_t lastHeldMods;
@property(nonatomic, strong) NSMutableArray<NSString *> *tooltipOwners;
- (instancetype)initWithFrame:(NSRect)frame previewMode:(BOOL)preview;
- (void)applyModel:(SmOnboardingModel *)model opening:(BOOL)opening;
- (void)cancelInteraction;
- (void)resetForClose;
- (void)clearHeldModifiers;
@end

@implementation SmOnboardingRootView

- (instancetype)initWithFrame:(NSRect)frame previewMode:(BOOL)preview {
    self = [super initWithFrame:frame];
    if (self != nil) {
        _previewMode = preview;
        _pal = sm_settings_palette(NO);
        _hits = [[NSMutableArray alloc] init];
        _cardDropRects = [[NSMutableArray alloc] init];
        _cardDropWs = [[NSMutableArray alloc] init];
        _tooltipOwners = [[NSMutableArray alloc] init];
        _stepAlpha = 1.0;
        _stepOffsetX = 0.0;
    }
    return self;
}

- (void)dealloc {
    [_animTimer invalidate];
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

- (BOOL)reduceMotion {
    if (self.previewMode) {
        return YES;
    }
    if (self.model != nil && [self.model hasF0:SM_ONBOARDING_F0_REDUCE_MOTION]) {
        return YES;
    }
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
}

- (void)refreshPalette {
    uint8_t appearance = self.model != nil ? self.model.appearance : (uint8_t)SM_SETTINGS_APPEARANCE_SYSTEM;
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
            sm_ob_position_traffic_lights(self.window);
        }
    }
    BOOL light = NO;
    if (appearance == SM_SETTINGS_APPEARANCE_LIGHT) {
        light = YES;
    } else if (appearance == SM_SETTINGS_APPEARANCE_SYSTEM && !self.previewMode) {
        NSAppearance *effective = self.window != nil ? self.window.effectiveAppearance : NSApp.effectiveAppearance;
        light = !sm_appearance_is_dark(effective);
    }
    self.pal = sm_settings_palette(light);
    if (!self.previewMode && self.window != nil) {
        self.window.backgroundColor = sm_draw_nscolor(self.pal.window_bg);
    }
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    if (!self.previewMode && self.model != nil && self.model.appearance == SM_SETTINGS_APPEARANCE_SYSTEM) {
        [self refreshPalette];
    }
    if (!self.previewMode && self.window != nil) {
        sm_ob_position_traffic_lights(self.window);
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window != nil && self.model != nil) {
        [self refreshPalette];
    }
}

- (void)stopAnimTimer {
    if (self.animTimer != nil) {
        [self.animTimer invalidate];
        self.animTimer = nil;
    }
}

- (BOOL)needsAnimation {
    if (self.previewMode || self.model == nil) {
        return NO;
    }
    if (self.model.step == SM_ONBOARDING_STEP_SETUP && self.model.accessibility == SM_ONBOARDING_PERM_WAITING) {
        return YES;
    }
    if (self.stepAlpha < 0.999 || fabs(self.stepOffsetX) > 0.1) {
        return YES;
    }
    if (self.hasStagePose && self.model.step == SM_ONBOARDING_STEP_TRY_IT && ![self reduceMotion]) {
        if (fabs(self.stagePose.workspace_pos - self.stageTarget.workspace_pos) > 0.002) {
            return YES;
        }
        for (int i = 0; i < 2; i++) {
            for (int s = 0; s < 2; s++) {
                NSRect a = self.stagePose.rects[i][s];
                NSRect b = self.stageTarget.rects[i][s];
                if (fabs(a.origin.x - b.origin.x) > 0.15 || fabs(a.origin.y - b.origin.y) > 0.15
                    || fabs(a.size.width - b.size.width) > 0.15 || fabs(a.size.height - b.size.height) > 0.15
                    || fabs(self.stagePose.lift[i][s] - self.stageTarget.lift[i][s]) > 0.005
                    || fabs(self.stagePose.behind[i][s] - self.stageTarget.behind[i][s]) > 0.005) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

- (void)ensureAnimTimer {
    if (![self needsAnimation]) {
        [self stopAnimTimer];
        return;
    }
    if (self.animTimer != nil) {
        return;
    }
    self.lastTick = CACurrentMediaTime();
    __weak SmOnboardingRootView *weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:(1.0 / 60.0) repeats:YES block:^(NSTimer *t) {
        SM_SETTINGS_UNUSED(t);
        [weakSelf tickAnimation];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.animTimer = timer;
}

static CGFloat sm_ob_lerp(CGFloat a, CGFloat b, CGFloat k) {
    return a + (b - a) * k;
}

- (void)tickAnimation {
    CFTimeInterval now = CACurrentMediaTime();
    CGFloat dt = (CGFloat)fmin(fmax(now - self.lastTick, 0.001), 0.05);
    self.lastTick = now;

    CGFloat kStep = 1.0 - exp(-16.0 * dt);
    self.stepAlpha = sm_ob_lerp(self.stepAlpha, 1.0, kStep);
    self.stepOffsetX = sm_ob_lerp(self.stepOffsetX, 0.0, kStep);
    if (self.stepAlpha > 0.995) { self.stepAlpha = 1.0; }
    if (fabs(self.stepOffsetX) < 0.15) { self.stepOffsetX = 0.0; }

    if (self.model != nil && self.model.step == SM_ONBOARDING_STEP_SETUP
        && self.model.accessibility == SM_ONBOARDING_PERM_WAITING) {
        self.spinnerPhase = fmod(self.spinnerPhase + dt * 1.15, 1.0);
    }

    if (self.hasStagePose && self.model != nil && self.model.step == SM_ONBOARDING_STEP_TRY_IT) {
        CGFloat kStage = 1.0 - exp(-14.0 * dt);
        SmOnboardingStagePose p = self.stagePose;
        SmOnboardingStagePose tgt = self.stageTarget;
        p.workspace = tgt.workspace;
        p.desks[0] = tgt.desks[0];
        p.desks[1] = tgt.desks[1];
        p.reduce_motion = tgt.reduce_motion;
        p.workspace_pos = sm_ob_lerp(p.workspace_pos, tgt.workspace_pos, kStage);
        for (int i = 0; i < 2; i++) {
            for (int s = 0; s < 2; s++) {
                NSRect a = p.rects[i][s];
                NSRect b = tgt.rects[i][s];
                p.rects[i][s] = NSMakeRect(
                    sm_ob_lerp(a.origin.x, b.origin.x, kStage),
                    sm_ob_lerp(a.origin.y, b.origin.y, kStage),
                    sm_ob_lerp(a.size.width, b.size.width, kStage),
                    sm_ob_lerp(a.size.height, b.size.height, kStage)
                );
                p.lift[i][s] = sm_ob_lerp(p.lift[i][s], tgt.lift[i][s], kStage);
                p.behind[i][s] = sm_ob_lerp(p.behind[i][s], tgt.behind[i][s], kStage);
            }
        }
        self.stagePose = p;
        if (![self needsAnimation]) {
            self.stagePose = tgt;
        }
    }

    [self setNeedsDisplay:YES];
    if (![self needsAnimation]) {
        [self stopAnimTimer];
    }
}

- (void)applyModel:(SmOnboardingModel *)model opening:(BOOL)opening {
    if (model == nil) {
        return;
    }
    BOOL stepChanged = self.model != nil && self.model.step != model.step;
    self.model = model;
    [self refreshPalette];

    BOOL still = [self reduceMotion];
    if (stepChanged || opening) {
        self.arrangeScrollY = 0.0;
        self.arrangeMaxScroll = 0.0;
    }
    if (stepChanged) {
        [self cancelInteraction];
        [self clearHeldModifiers];
        if (!still && !opening) {
            self.stepAlpha = 0.0;
            if (model.direction == SM_ONBOARDING_DIR_FORWARD) {
                self.stepOffsetX = 24.0;
            } else if (model.direction == SM_ONBOARDING_DIR_BACKWARD) {
                self.stepOffsetX = -24.0;
            } else {
                self.stepOffsetX = 0.0;
            }
        } else {
            self.stepAlpha = 1.0;
            self.stepOffsetX = 0.0;
        }
    } else if (opening || still) {
        self.stepAlpha = 1.0;
        self.stepOffsetX = 0.0;
    }

    SmOnboardingDemoDesk desks[2] = { model.desk0, model.desk1 };
    SmOnboardingStagePose tgt;
    sm_onboarding_stage_target(model.demoWorkspace, desks, still, &tgt);
    self.stageTarget = tgt;
    if (!self.hasStagePose || opening || still || stepChanged) {
        self.stagePose = tgt;
        self.hasStagePose = YES;
    }

    if (!self.previewMode && self.window != nil) {
        NSWindowLevel want = [model hasF0:SM_ONBOARDING_F0_FLOAT_WINDOW] ? NSFloatingWindowLevel : NSNormalWindowLevel;
        if (self.window.level != want) {
            self.window.level = want;
        }
    }
    [self ensureAnimTimer];
    [self setNeedsDisplay:YES];
}

- (void)cancelInteraction {
    self.pressKey = nil;
    self.pressInside = NO;
    self.tilePressActive = NO;
    self.tileDragging = NO;
    self.dragBundle = nil;
    self.dropTarget = SM_OB_DROP_NONE;
    [self setNeedsDisplay:YES];
}

- (void)clearHeldModifiers {
    if (!self.previewMode && self.lastHeldMods != 0u) {
        self.lastHeldMods = 0u;
        sm_ob_emit_mods(0u);
    }
}

- (void)resetForClose {
    [self stopAnimTimer];
    [self cancelInteraction];
    [self clearHeldModifiers];
    self.hoverKey = nil;
    self.hasStagePose = NO;
    self.arrangeScrollY = 0.0;
    self.arrangeMaxScroll = 0.0;
    self.arrangeViewport = NSZeroRect;
    self.activeHitClip = NSZeroRect;
}

- (SmSettingsInteract)interact:(NSString *)key {
    if (self.previewMode || key == nil) {
        return SmSettingsInteractIdle;
    }
    if (self.pressKey != nil && [self.pressKey isEqualToString:key] && self.pressInside) {
        return SmSettingsInteractPress;
    }
    if (self.hoverKey != nil && [self.hoverKey isEqualToString:key] && !self.tileDragging) {
        return SmSettingsInteractHover;
    }
    return SmSettingsInteractIdle;
}

- (SmObHit *)addHit:(NSRect)rect key:(NSString *)key action:(void (^)(void))action {
    NSRect clipped = NSIsEmptyRect(self.activeHitClip) ? rect : NSIntersectionRect(rect, self.activeHitClip);
    SmObHit *h = [[SmObHit alloc] init];
    h.rect = clipped;
    h.key = key;
    h.action = action;
    if (!NSIsEmptyRect(clipped)) {
        [self.hits addObject:h];
    }
    return h;
}

- (SmObHit *)hitAt:(NSPoint)p {
    for (NSInteger i = (NSInteger)self.hits.count - 1; i >= 0; i--) {
        SmObHit *h = self.hits[(NSUInteger)i];
        if (NSMouseInRect(p, h.rect, YES)) {
            return h;
        }
    }
    return nil;
}

- (void)syncTooltips {
    if (self.previewMode) {
        return;
    }
    [self removeAllToolTips];
    [self.tooltipOwners removeAllObjects];
    for (SmObHit *h in self.hits) {
        if (h.tooltip.length > 0) {
            [self.tooltipOwners addObject:h.tooltip];
            [self addToolTipRect:h.rect owner:h.tooltip userData:NULL];
        }
    }
}

/* --- Drawing: shared blocks --------------------------------------------- */

- (CGFloat)conflictCardHeight:(NSArray<SmOnboardingConflict *> *)conflicts {
    return conflicts.count == 0 ? 0.0 : (CGFloat)conflicts.count * 44.0;
}

- (void)drawConflictCard:(CGContextRef)ctx rect:(NSRect)r conflicts:(NSArray<SmOnboardingConflict *> *)conflicts
                   scale:(CGFloat)scale {
    if (conflicts.count == 0) {
        return;
    }
    SmSettingsPalette pal = self.pal;
    sm_ob_draw_card(ctx, r, pal, scale);
    for (NSUInteger i = 0; i < conflicts.count; i++) {
        SmOnboardingConflict *c = conflicts[i];
        NSRect row = NSMakeRect(r.origin.x, r.origin.y + (CGFloat)i * 44.0, r.size.width, 44.0);
        if (i > 0) {
            sm_settings_hairline(ctx, row.origin.x + SM_DS_ROW_PX, row.origin.y, row.size.width - SM_DS_ROW_PX * 2.0, pal.row_sep);
        }
        NSString *btnLabel = [c actionLabel];
        CGFloat bw = sm_settings_button_w(@"", btnLabel);
        NSRect br = NSMakeRect(NSMaxX(row) - SM_DS_ROW_PX - bw, NSMidY(row) - SM_DS_BUTTON_H / 2.0, bw, SM_DS_BUTTON_H);
        NSString *key = [NSString stringWithFormat:@"conflict.%lu", (unsigned long)i];
        sm_settings_text_line([c label], sm_settings_font(13.0, NSFontWeightRegular), pal.label_primary,
            row.origin.x + SM_DS_ROW_PX, NSMidY(row), br.origin.x - row.origin.x - SM_DS_ROW_PX - 12.0,
            SmSettingsAlignLeft);
        sm_settings_draw_button(ctx, br, @"", btnLabel, SmSettingsButtonStandard, [self interact:key], pal, scale);
        [self addHit:br key:key action:^{
            sm_ob_emit_resolve(c);
        }];
    }
}

- (void)drawLoginCheckbox:(CGContextRef)ctx origin:(NSPoint)origin key:(NSString *)key scale:(CGFloat)scale
                 outWidth:(CGFloat *)out_w {
    SmSettingsPalette pal = self.pal;
    BOOL checked = [self.model hasF0:SM_ONBOARDING_F0_LAUNCH_AT_LOGIN];
    NSString *label = @"Launch at login";
    NSFont *font = sm_settings_font(13.0, NSFontWeightRegular);
    CGFloat lw = ceil(sm_draw_text_width(label, font));
    CGFloat totalW = 15.0 + 8.0 + lw;
    if (out_w != NULL) {
        *out_w = totalW;
    }
    NSRect hit = NSMakeRect(origin.x - 2.0, origin.y - 2.0, totalW + 4.0, 22.0);
    NSRect box = NSMakeRect(origin.x, origin.y + 1.5, 15.0, 15.0);
    sm_ob_draw_checkbox(ctx, box, checked, [self interact:key], pal, scale);
    sm_settings_text_line(label, font, pal.label_primary, origin.x + 23.0, origin.y + 9.0, lw + 2.0, SmSettingsAlignLeft);
    [self addHit:hit key:key action:^{
        sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_TOGGLE_LAUNCH_AT_LOGIN);
    }];
}

/* --- Drawing: 4 steps --------------------------------------------------- */

- (void)drawWelcome:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    /* Hero (132) + gap (28) + title (32) + gap (10) + 2-line lead (44) = 246 */
    CGFloat totalH = 246.0;
    CGFloat y = round(NSMidY(area) - totalH / 2.0);

    /* Concentric halo ring around 92x92 r22 split-tile mark badge. */
    NSRect halo = NSMakeRect(cx - 62.0, y + 4.0, 124.0, 124.0);
    SmDrawColor haloStroke = pal.is_light ? sm_draw_black(0.08) : sm_draw_white(0.09);
    sm_settings_stroke_inside(ctx, halo, 38.0, sm_settings_pixel(ctx), haloStroke);

    NSRect badge = NSMakeRect(cx - 46.0, y + 20.0, 92.0, 92.0);
    sm_settings_shadow(ctx, badge, 22.0, 2.0, 4.0, sm_draw_black(pal.is_light ? 0.16 : 0.45), scale);
    sm_settings_shadow(ctx, badge, 22.0, 12.0, 28.0, sm_draw_black(pal.is_light ? 0.18 : 0.55), scale);
    sm_settings_gradient_round(ctx, badge, 22.0, sm_draw_rgb(0x1E212B, 1.0), sm_draw_rgb(0x14161D, 1.0));
    sm_settings_rim(ctx, badge, 22.0,
        pal.is_light ? sm_draw_black(0.14) : sm_draw_white(0.14),
        pal.is_light ? sm_draw_black(0.10) : sm_draw_white(0.05));

    SmDrawColor tile = sm_draw_rgb(0xF3F5FC, 1.0);
    sm_settings_fill_round(ctx, NSMakeRect(badge.origin.x + 17.0, badge.origin.y + 24.0, 34.0, 44.0), 7.0, tile);
    sm_settings_fill_round(ctx, NSMakeRect(badge.origin.x + 53.0, badge.origin.y + 24.0, 22.0, 20.5), 5.5,
        sm_settings_alpha(tile, 0.88));
    sm_settings_fill_round(ctx, NSMakeRect(badge.origin.x + 53.0, badge.origin.y + 47.5, 22.0, 20.5), 5.5,
        sm_settings_alpha(tile, 0.66));

    CGFloat ty = y + 132.0 + 28.0;
    sm_ob_draw_heading(@"Spaces, tiled.", cx, ty, pal);
    sm_ob_draw_wrapped_centered(
        @"Your windows stay put until you start. Pausing or quitting puts every window back.",
        sm_settings_font(15.0, NSFontWeightRegular), pal.label_secondary, cx, ty + 42.0, 440.0, 22.0
    );
}

- (void)drawSetup:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    CGFloat colX = round(cx - SM_OB_COL_W / 2.0);

    BOOL ready = [m hasF0:SM_ONBOARDING_F0_READY] || m.accessibility == SM_ONBOARDING_PERM_GRANTED;
    BOOL waiting = !ready && m.accessibility == SM_ONBOARDING_PERM_WAITING;
    NSString *listName = m.permissionListName.length > 0 ? m.permissionListName : @"Accessibility";
    NSString *desc = @"Needed to move windows and run your shortcuts.";
    SmDrawColor descInk = pal.label_secondary;
    if (ready) {
        desc = @"Moves windows and runs your shortcuts.";
    } else if (waiting) {
        desc = m.permissionWaitingHint.length > 0
            ? m.permissionWaitingHint
            : [NSString stringWithFormat:@"Switch Spaceman on in System Settings \u203a %@.", listName];
        descInk = pal.warning;
    }

    NSString *waitLbl = @"Waiting\u2026";
    NSFont *waitFont = sm_settings_font(12.0, NSFontWeightMedium);
    CGFloat waitLblW = 0.0;
    CGFloat btnW = 0.0;
    CGFloat trailingW = 0.0;
    if (ready) {
        trailingW = 34.0;
    } else if (waiting) {
        waitLblW = ceil(sm_draw_text_width(waitLbl, waitFont));
        btnW = sm_settings_button_w(@"", @"Open");
        trailingW = btnW + waitLblW + 42.0;
    } else {
        btnW = sm_settings_button_w(@"", @"Allow");
        trailingW = btnW + 12.0;
    }

    CGFloat tx = colX + SM_DS_ROW_PX + 20.0 + 10.0;
    CGFloat tw = fmax(colX + SM_OB_COL_W - SM_DS_ROW_PX - trailingW - tx, 40.0);
    NSFont *titleFont = sm_settings_font(13.0, NSFontWeightMedium);
    NSFont *descFont = sm_settings_font(11.5, NSFontWeightRegular);
    BOOL wrapText = waiting
        || ceil(sm_draw_text_width(listName, titleFont)) > tw
        || ceil(sm_draw_text_width(desc, descFont)) > tw;
    const CGFloat titleLineH = SM_DS_TITLE_H;
    const CGFloat descLineH = 16.0;
    const CGFloat textGap = 3.0;
    NSDictionary *titleAttrs = nil;
    NSDictionary *descAttrs = nil;
    CGFloat titleH = SM_DS_TITLE_H;
    CGFloat descH = SM_DS_DETAIL_H;
    CGFloat permH = 60.0;
    if (wrapText) {
        titleAttrs = sm_ob_wrapped_left_attrs(titleFont, pal.label_primary, titleLineH);
        descAttrs = sm_ob_wrapped_left_attrs(descFont, descInk, descLineH);
        titleH = sm_ob_measure_wrapped(listName, titleAttrs, tw, titleLineH);
        descH = sm_ob_measure_wrapped(desc, descAttrs, tw, descLineH);
        CGFloat textH = titleH + (descH > 0.0 ? textGap + descH : 0.0);
        permH = fmax(60.0, ceil(textH + 26.0));
    }

    CGFloat confH = [self conflictCardHeight:m.conflicts];
    CGFloat totalH = 32.0 + 24.0 + permH + (confH > 0.0 ? 12.0 + confH : 0.0);
    CGFloat y = fmax(area.origin.y + 8.0, round(NSMidY(area) - totalH / 2.0));

    sm_ob_draw_heading(@"Give Spaceman window access", cx, y, pal);
    y += 32.0 + 24.0;

    NSRect card = NSMakeRect(colX, y, SM_OB_COL_W, permH);
    sm_ob_draw_card(ctx, card, pal, scale);

    NSRect iconBox = NSMakeRect(card.origin.x + SM_DS_ROW_PX, NSMidY(card) - 10.0, 20.0, 20.0);
    sm_settings_symbol(ctx, ready ? @"lock.open.fill" : @"lock.fill", iconBox, 14.0, NSFontWeightMedium,
        ready ? pal.status_ok : pal.label_secondary);

    if (ready) {
        NSRect check = NSMakeRect(NSMaxX(card) - SM_DS_ROW_PX - 22.0, NSMidY(card) - 11.0, 22.0, 22.0);
        sm_settings_fill_round(ctx, check, 11.0, sm_settings_alpha(pal.status_ok, 0.18));
        sm_settings_symbol(ctx, @"checkmark", NSInsetRect(check, 4.0, 4.0), 11.0, NSFontWeightBold, pal.status_ok);
    } else if (waiting) {
        NSRect br = NSMakeRect(NSMaxX(card) - SM_DS_ROW_PX - btnW, NSMidY(card) - SM_DS_BUTTON_H / 2.0, btnW, SM_DS_BUTTON_H);
        sm_settings_draw_button(ctx, br, @"", @"Open", SmSettingsButtonStandard, [self interact:@"setup.grant"], pal, scale);
        [self addHit:br key:@"setup.grant" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_GRANT_ACCESSIBILITY);
        }];
        CGFloat lx = br.origin.x - 10.0 - waitLblW;
        sm_settings_text_line(waitLbl, waitFont, pal.label_secondary, lx, NSMidY(card), waitLblW + 2.0, SmSettingsAlignRight);
        sm_ob_draw_spinner(ctx, NSMakePoint(lx - 12.0, NSMidY(card)), 6.5, self.spinnerPhase, pal.warning);
    } else {
        NSRect br = NSMakeRect(NSMaxX(card) - SM_DS_ROW_PX - btnW, NSMidY(card) - SM_DS_BUTTON_H / 2.0, btnW, SM_DS_BUTTON_H);
        sm_settings_draw_button(ctx, br, @"", @"Allow", SmSettingsButtonAccent, [self interact:@"setup.grant"], pal, scale);
        [self addHit:br key:@"setup.grant" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_GRANT_ACCESSIBILITY);
        }];
    }

    if (wrapText) {
        CGFloat textH = titleH + (descH > 0.0 ? textGap + descH : 0.0);
        CGFloat top = round(card.origin.y + (card.size.height - textH) / 2.0);
        NSStringDrawingOptions opts = NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading;
        if (titleH <= titleLineH + 0.5) {
            sm_settings_text(listName, titleFont, pal.label_primary, NSMakeRect(tx, top, tw, titleLineH), SmSettingsAlignLeft);
        } else {
            NSRect box = NSMakeRect(tx, top, tw, titleH + 2.0);
            sm_draw_text_run(ctx, ^CGRect{ return box; }, ^(CGContextRef unused) {
                (void)unused;
                [listName drawWithRect:box options:opts attributes:titleAttrs context:nil];
            });
        }
        if (descH > 0.0) {
            NSRect box = NSMakeRect(tx, top + titleH + textGap, tw, descH + 2.0);
            sm_draw_text_run(ctx, ^CGRect{ return box; }, ^(CGContextRef unused) {
                (void)unused;
                [desc drawWithRect:box options:opts attributes:descAttrs context:nil];
            });
        }
    } else {
        sm_settings_text_block(card, tx, tw, listName, NSFontWeightMedium, pal.label_primary, desc, descInk);
    }

    if (confH > 0.0) {
        y += permH + 12.0;
        [self drawConflictCard:ctx rect:NSMakeRect(colX, y, SM_OB_COL_W, confH) conflicts:m.conflicts scale:scale];
    }
}

- (void)drawArrange:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    CGFloat boardX = round(cx - SM_OB_BOARD_W / 2.0);

    BOOL hasNotice = m.undoNotice.length > 0;
    CGFloat confH = [self conflictCardHeight:m.conflicts];
    BOOL noteDanger = NO;
    NSString *loginNote = sm_ob_login_note(m, &noteDanger);
    CGFloat loginH = 18.0 + (loginNote != nil ? 18.0 : 0.0);

    const CGFloat padY = 8.0;
    CGFloat availH = fmax(area.size.height - padY * 2.0, 60.0);
    CGFloat fullBoardH = sm_ob_board_layout(m.workspaces, 0.0, 0.0, 1.0, NULL, NULL, NULL, NULL);
    CGFloat fullTotalH = 32.0 + 18.0 + fullBoardH
        + (hasNotice ? 14.0 + 16.0 : 0.0)
        + (confH > 0.0 ? 14.0 + confH : 0.0)
        + 16.0 + loginH;

    CGFloat fit = 1.0;
    if (fullTotalH > availH) {
        CGFloat tightBoardH = sm_ob_board_layout(m.workspaces, 0.0, 0.0, 0.0, NULL, NULL, NULL, NULL);
        CGFloat tightTotalH = 32.0 + 12.0 + tightBoardH
            + (hasNotice ? 10.0 + 16.0 : 0.0)
            + (confH > 0.0 ? 10.0 + confH : 0.0)
            + 10.0 + loginH;
        if (tightTotalH >= availH || fullTotalH <= tightTotalH) {
            fit = 0.0;
        } else {
            fit = (availH - tightTotalH) / (fullTotalH - tightTotalH);
        }
    }

    CGFloat headingGap = round(12.0 + 6.0 * fit);
    CGFloat sectionGap = round(10.0 + 4.0 * fit);
    CGFloat loginGap = round(10.0 + 6.0 * fit);
    CGFloat captionH = 0.0;
    CGFloat stripGap = SM_OB_STRIP_GAP;
    CGFloat boardH = sm_ob_board_layout(m.workspaces, 0.0, 0.0, fit, NULL, NULL, &captionH, &stripGap);
    CGFloat totalH = 32.0 + headingGap + boardH
        + (hasNotice ? sectionGap + 16.0 : 0.0)
        + (confH > 0.0 ? sectionGap + confH : 0.0)
        + loginGap + loginH;

    CGFloat contentH = totalH + padY * 2.0;
    CGFloat maxScroll = fmax(0.0, ceil(contentH - area.size.height));
    self.arrangeMaxScroll = maxScroll;
    self.arrangeViewport = area;
    self.arrangeScrollY = fmax(0.0, fmin(maxScroll, self.arrangeScrollY));
    CGFloat scrollY = round(self.arrangeScrollY);
    CGFloat y = maxScroll > 0.0
        ? (area.origin.y + padY - scrollY)
        : round(NSMidY(area) - totalH / 2.0);

    /* Clip strictly to the vertical content band above the footer (leave horizontal slack for step slide). */
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(area.origin.x - 32.0, area.origin.y, area.size.width + 64.0, area.size.height));
    self.activeHitClip = area;

    sm_ob_draw_heading(@"Your workspaces", cx, y, pal);
    y += 32.0 + headingGap;

    SmObCardGeom geoms[SM_ONBOARDING_MAX_WORKSPACES];
    memset(geoms, 0, sizeof(geoms));
    NSRect strip = NSZeroRect;
    (void)sm_ob_board_layout(m.workspaces, boardX, y, fit, geoms, &strip, &captionH, &stripGap);
    self.stripDropRect = NSMakeRect(strip.origin.x, strip.origin.y - stripGap / 2.0,
        strip.size.width, strip.size.height + stripGap / 2.0);
    NSUInteger cardCount = m.workspaces.count < SM_ONBOARDING_MAX_WORKSPACES ? m.workspaces.count : SM_ONBOARDING_MAX_WORKSPACES;
    for (NSUInteger i = 0; i < cardCount; i++) {
        [self.cardDropRects addObject:[NSValue valueWithRect:geoms[i].hit]];
        [self.cardDropWs addObject:@(geoms[i].workspace)];
    }
    if (self.tileDragging) {
        self.dropTarget = [self dropTargetAt:self.dragPoint];
    }

    for (NSUInteger i = 0; i < cardCount; i++) {
        SmOnboardingWorkspaceCard *card = m.workspaces[i];
        SmObCardGeom g = geoms[i];

        if (g.caption >= 0) {
            NSString *cap = g.caption == 0 ? @"Main display" : @"Second display";
            sm_settings_text_line(cap, sm_settings_font(11.0, NSFontWeightMedium), pal.label_tertiary,
                g.head.origin.x, g.head.origin.y - captionH / 2.0 - 1.0, g.head.size.width, SmSettingsAlignLeft);
        }

        /* Header: workspace label + live shortcut keycaps. */
        NSString *lbl = card.label.length > 0 ? card.label : [NSString stringWithFormat:@"%u", (unsigned)card.workspace];
        NSFont *numFont = sm_settings_tabular_font(13.0, NSFontWeightSemibold);
        CGFloat nw = ceil(sm_draw_text_width(lbl, numFont));
        sm_settings_text_line(lbl, numFont, pal.label_primary, g.head.origin.x, NSMidY(g.head), nw + 2.0, SmSettingsAlignLeft);
        if (card.keycaps.count > 0) {
            CGFloat kw = sm_settings_keycaps_w(card.keycaps, SmSettingsKeycapMini);
            CGFloat avail = g.head.size.width - nw - 6.0;
            if (kw <= avail + 1.0) {
                (void)sm_settings_draw_keycaps(ctx, card.keycaps, NSMaxX(g.head), NSMidY(g.head),
                    SmSettingsKeycapMini, pal, scale);
            } else {
                NSString *joined = [card.keycaps componentsJoinedByString:@""];
                sm_settings_text_line(joined, sm_settings_font(11.5, NSFontWeightRegular), pal.label_secondary,
                    g.head.origin.x + nw + 6.0, NSMidY(g.head), avail, SmSettingsAlignRight);
            }
        }

        /* 1.6-aspect mini screen. */
        BOOL aimed = self.tileDragging && self.dropTarget == (NSInteger)card.workspace;
        BOOL empty = card.tiles.count == 0;
        CGFloat cardAlpha = (empty && !aimed) ? 0.55 : 1.0;
        CGContextSaveGState(ctx);
        if (cardAlpha < 0.99) {
            CGContextSetAlpha(ctx, cardAlpha);
            CGContextBeginTransparencyLayer(ctx, NULL);
        }
        sm_ob_draw_card(ctx, g.mini, pal, scale);
        if (aimed) {
            sm_settings_fill_round(ctx, g.mini, SM_DS_R_CARD, sm_settings_alpha(pal.accent, 0.08));
            sm_settings_stroke_inside(ctx, g.mini, SM_DS_R_CARD, 1.5, pal.accent);
        }
        if (cardAlpha < 0.99) {
            CGContextEndTransparencyLayer(ctx);
        }
        CGContextRestoreGState(ctx);

        /* Dwindle tiles with real app icons. */
        NSUInteger tc = card.tiles.count;
        if (tc > 0 && tc <= SM_ONBOARDING_MAX_TILES) {
            NSRect rects[SM_ONBOARDING_MAX_TILES];
            sm_ob_dwindle_rects(g.mini, tc, rects);
            CGFloat tileR = fmax(SM_DS_R_CARD - SM_OB_TILE_INSET, 3.0);
            for (NSUInteger t = 0; t < tc; t++) {
                NSString *bundle = card.tiles[t];
                NSRect tr = rects[t];
                BOOL held = self.tileDragging && self.dragFromWs == card.workspace && self.dragIndex == (uint32_t)t;
                NSString *tkey = [NSString stringWithFormat:@"tile.%u.%lu", (unsigned)card.workspace, (unsigned long)t];
                SmSettingsInteract fx = [self interact:tkey];
                CGContextSaveGState(ctx);
                if (held) {
                    CGContextSetAlpha(ctx, 0.30);
                    CGContextBeginTransparencyLayer(ctx, NULL);
                }
                SmDrawColor fill = pal.is_light ? sm_draw_rgb(0xFFFFFF, 0.92) : sm_draw_white(0.065);
                sm_settings_fill_round(ctx, tr, tileR, fill);
                if (fx != SmSettingsInteractIdle) {
                    sm_settings_fill_round(ctx, tr, tileR, sm_settings_wash(pal, fx));
                }
                sm_settings_rim(ctx, tr, tileR, pal.bezel_rim_top, pal.bezel_rim_bottom);
                CGFloat isz = sm_ob_tile_icon_size(tr.size);
                NSRect ir = NSMakeRect(NSMidX(tr) - isz / 2.0, NSMidY(tr) - isz / 2.0, isz, isz);
                sm_settings_draw_bundle_icon(ctx, bundle, ir, pal, 1.0);
                if (held) {
                    CGContextEndTransparencyLayer(ctx);
                }
                CGContextRestoreGState(ctx);

                uint8_t ws = card.workspace;
                uint32_t idx = (uint32_t)t;
                SmObHit *hit = [self addHit:tr key:tkey action:^{
                    sm_ob_emit_cycle_tile(ws, idx);
                }];
                hit.isTile = YES;
                hit.tileWorkspace = ws;
                hit.tileIndex = idx;
                hit.tileBundle = bundle;
                hit.tileSize = tr.size;
                NSString *appName = sm_settings_app_name(bundle);
                hit.tooltip = [NSString stringWithFormat:@"%@ - click to move to next workspace, or drag", appName];
            }
        }
    }

    /* Floating strip. */
    BOOL nothing = [m hasF0:SM_ONBOARDING_F0_NOTHING_TO_ARRANGE];
    BOOL starter = nothing && !self.tileDragging;
    BOOL stripAimed = self.tileDragging && self.dropTarget == SM_OB_DROP_FLOAT;
    if (m.floating.count > 0 || self.tileDragging || starter) {
        if (stripAimed) {
            sm_settings_fill_round(ctx, strip, 8.0, sm_settings_alpha(pal.accent, 0.10));
            sm_settings_stroke_inside(ctx, strip, 8.0, 1.5, pal.accent);
        } else if (self.tileDragging) {
            sm_settings_round(ctx, strip, 8.0, pal.tonal, pal.card_rim_top);
        }
        NSFont *sf = sm_settings_font(12.5, NSFontWeightRegular);
        if (starter) {
            sm_settings_text(@"Nothing to arrange yet. New windows tile on the workspace you\u2019re on.",
                sf, pal.label_secondary, strip, SmSettingsAlignCenter);
        } else if (m.floating.count == 0) {
            sm_settings_text(@"Drop here to float", sf, stripAimed ? pal.accent_ink : pal.label_tertiary,
                strip, SmSettingsAlignCenter);
        } else {
            NSString *lead = @"Floating:";
            CGFloat leadW = ceil(sm_draw_text_width(lead, sf));
            NSMutableArray<NSString *> *names = [[NSMutableArray alloc] initWithCapacity:m.floating.count];
            NSMutableArray<NSNumber *> *widths = [[NSMutableArray alloc] initWithCapacity:m.floating.count];
            CGFloat totalW = leadW + 6.0;
            NSFont *cf = sm_settings_font(12.5, NSFontWeightMedium);
            for (NSUInteger i = 0; i < m.floating.count; i++) {
                NSString *name = sm_settings_app_name(m.floating[i]);
                CGFloat cw = ceil(sm_draw_text_width(name, cf)) + 14.0 + 18.0; /* icon + pad */
                [names addObject:name];
                [widths addObject:@(cw)];
                totalW += cw + (i > 0 ? 6.0 : 0.0);
            }
            CGFloat fx = fmax(strip.origin.x + 8.0, round(NSMidX(strip) - totalW / 2.0));
            sm_settings_text_line(lead, sf, pal.label_secondary, fx, NSMidY(strip), leadW + 2.0, SmSettingsAlignLeft);
            fx += leadW + 6.0;
            for (NSUInteger i = 0; i < m.floating.count; i++) {
                CGFloat cw = (CGFloat)widths[i].doubleValue;
                if (fx + cw > NSMaxX(strip) - 4.0) {
                    break;
                }
                NSString *bundle = m.floating[i];
                NSString *name = names[i];
                NSRect chip = NSMakeRect(fx, NSMidY(strip) - 12.0, cw, 24.0);
                NSString *ckey = [NSString stringWithFormat:@"float.%lu", (unsigned long)i];
                SmSettingsInteract cfx = [self interact:ckey];
                sm_settings_fill_round(ctx, chip, 6.0, cfx != SmSettingsInteractIdle ? sm_settings_wash(pal, cfx) : pal.tonal);
                sm_settings_rim(ctx, chip, 6.0, pal.card_rim_top, pal.card_rim_bottom);
                sm_settings_draw_bundle_icon(ctx, bundle, NSMakeRect(chip.origin.x + 5.0, NSMidY(chip) - 7.5, 15.0, 15.0), pal, 1.0);
                sm_settings_text_line(name, cf, pal.label_primary, chip.origin.x + 23.0, NSMidY(chip), cw - 28.0, SmSettingsAlignLeft);
                SmObHit *hit = [self addHit:chip key:ckey action:^{
                    sm_ob_emit_set_floating(bundle, NO);
                }];
                hit.tooltip = [NSString stringWithFormat:@"Tile %@ instead", name];
                fx += cw + 6.0;
            }
        }
    }

    y += boardH;
    if (hasNotice) {
        y += sectionGap;
        sm_settings_text_line(m.undoNotice, sm_settings_font(12.0, NSFontWeightRegular), pal.warning,
            boardX, y + 8.0, SM_OB_BOARD_W, SmSettingsAlignCenter);
        y += 16.0;
    }
    if (confH > 0.0) {
        y += sectionGap;
        [self drawConflictCard:ctx rect:NSMakeRect(round(cx - SM_OB_COL_W / 2.0), y, SM_OB_COL_W, confH)
                     conflicts:m.conflicts scale:scale];
        y += confH;
    }

    y += loginGap;
    CGFloat labelW = ceil(sm_draw_text_width(@"Launch at login", sm_settings_font(13.0, NSFontWeightRegular)));
    CGFloat cbW = 15.0 + 8.0 + labelW;
    [self drawLoginCheckbox:ctx origin:NSMakePoint(round(cx - cbW / 2.0), y) key:@"arrange.login" scale:scale outWidth:NULL];
    if (loginNote != nil) {
        sm_settings_text_line(loginNote, sm_settings_font(11.5, NSFontWeightRegular),
            noteDanger ? pal.danger : pal.warning, boardX, y + 27.0, SM_OB_BOARD_W, SmSettingsAlignCenter);
    }

    self.activeHitClip = NSZeroRect;
    CGContextRestoreGState(ctx);

    if (maxScroll > 0.5) {
        const CGFloat trackInset = 6.0;
        CGFloat trackH = fmax(area.size.height - trackInset * 2.0, 24.0);
        CGFloat thumbH = fmin(trackH, fmax(28.0, round(trackH * (area.size.height / contentH))));
        CGFloat frac = scrollY / maxScroll;
        CGFloat thumbY = area.origin.y + trackInset + round((trackH - thumbH) * frac);
        NSRect thumb = NSMakeRect(NSMaxX(area) - 9.0, thumbY, 4.0, thumbH);
        SmDrawColor thumbColor = pal.is_light ? sm_draw_black(0.22) : sm_draw_white(0.22);
        sm_settings_fill_round(ctx, thumb, 2.0, thumbColor);
    }

    /* Floating drag ghost icon. */
    if (self.tileDragging && self.dragBundle.length > 0) {
        CGFloat sz = sm_ob_tile_icon_size(self.dragTileSize);
        NSRect gr = NSMakeRect(self.dragPoint.x - sz / 2.0, self.dragPoint.y - sz / 2.0, sz, sz);
        sm_settings_glow(ctx, gr, sz * 0.22, 6.0, 14.0, sm_draw_black(0.45), scale);
        sm_settings_draw_bundle_icon(ctx, self.dragBundle, gr, pal, 0.96);
    }
}

- (void)drawTryIt:(CGContextRef)ctx area:(NSRect)area scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    CGFloat cx = NSMidX(area);
    CGFloat stageX = round(cx - SM_OB_STAGE_W / 2.0);
    BOOL noteDanger = NO;
    NSString *loginNote = sm_ob_login_note(m, &noteDanger);
    /* Heading (32 + 18) + stage (290) + 12 + prompt (56) + 12 + options (28) + optional note */
    CGFloat totalH = 32.0 + 18.0 + SM_OB_STAGE_H + 12.0 + SM_OB_PROMPT_H + 12.0 + 28.0 + (loginNote != nil ? 18.0 : 0.0);
    CGFloat y = fmax(area.origin.y + 4.0, round(NSMidY(area) - totalH / 2.0));

    sm_ob_draw_heading(@"Try it", cx, y, pal);
    y += 32.0 + 18.0;

    /* 464x290 miniature desktop stage. */
    SmOnboardingStagePose pose = self.stagePose;
    sm_onboarding_draw_stage(ctx, NSMakePoint(stageX, y), &pose, pal, scale);
    y += SM_OB_STAGE_H + 12.0;

    /* 464x56 prompt card. */
    NSRect prompt = NSMakeRect(stageX, y, SM_OB_STAGE_W, SM_OB_PROMPT_H);
    sm_settings_shadow(ctx, prompt, 12.0, 1.0, 3.0, pal.card_shadow, scale);
    sm_settings_fill_round(ctx, prompt, 12.0, pal.group_bg);
    sm_settings_rim(ctx, prompt, 12.0, pal.card_rim_top, pal.card_rim_bottom);

    BOOL ready = m.promptKind == SM_ONBOARDING_PROMPT_READY;
    BOOL learned = m.promptKind == SM_ONBOARDING_PROMPT_LESSON_LEARNED;
    CGFloat rightEdge = NSMaxX(prompt) - SM_OB_PROMPT_INSET;
    CGFloat keysLeft;
    if (ready) {
        NSRect seal = NSMakeRect(rightEdge - SM_OB_SEAL, NSMidY(prompt) - SM_OB_SEAL / 2.0, SM_OB_SEAL, SM_OB_SEAL);
        sm_settings_glow(ctx, seal, SM_OB_SEAL / 2.0, 0.0, 8.0, sm_settings_alpha(pal.status_ok, 0.35), scale);
        sm_settings_fill_round(ctx, seal, SM_OB_SEAL / 2.0, pal.status_ok);
        CGContextSaveGState(ctx);
        sm_draw_set_stroke(ctx, pal.is_light ? sm_draw_white(0.98) : pal.window_bg);
        CGContextSetLineWidth(ctx, 2.2);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextMoveToPoint(ctx, seal.origin.x + 8.5, seal.origin.y + 14.5);
        CGContextAddLineToPoint(ctx, seal.origin.x + 12.5, seal.origin.y + 18.5);
        CGContextAddLineToPoint(ctx, seal.origin.x + 19.5, seal.origin.y + 10.0);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
        keysLeft = seal.origin.x;
    } else {
        keysLeft = sm_ob_draw_prompt_keycaps(ctx, m.promptKeycaps, rightEdge, NSMidY(prompt), pal, scale);
    }

    CGFloat lx = prompt.origin.x + SM_OB_PROMPT_INSET;
    CGFloat maxTitleW = fmax(keysLeft - lx - 12.0, 40.0);
    NSString *title = ready ? @"You\u2019re ready" : (m.promptTitle.length > 0 ? m.promptTitle : @"");
    NSFont *tf = sm_settings_font(13.5, NSFontWeightSemibold);
    CGFloat titleCy = prompt.origin.y + 21.5;
    CGFloat tw = fmin(ceil(sm_draw_text_width(title, tf)), maxTitleW - (learned ? 20.0 : 0.0));
    sm_settings_text_line(title, tf, pal.label_primary, lx, titleCy, tw + 2.0, SmSettingsAlignLeft);
    if (learned) {
        sm_settings_symbol(ctx, @"checkmark", NSMakeRect(lx + tw + 6.0, titleCy - 6.5, 13.0, 13.0),
            11.0, NSFontWeightBold, pal.status_ok);
    }

    /* Progress marks (12x4 r2, gap 3). */
    CGFloat my = prompt.origin.y + 37.5;
    for (uint8_t i = 0; i < m.lessonCount; i++) {
        NSRect mr = NSMakeRect(lx + (CGFloat)i * (SM_OB_MARK_W + 3.0), my, SM_OB_MARK_W, SM_OB_MARK_H);
        BOOL done = i < m.learnedCount || ready;
        BOOL asking = !ready && !learned && i == m.promptIndex;
        SmDrawColor fill = done
            ? pal.status_ok
            : (asking ? sm_settings_alpha(pal.label_primary, pal.is_light ? 0.36 : 0.44)
                      : sm_settings_alpha(pal.label_primary, pal.is_light ? 0.12 : 0.14));
        sm_settings_fill_round(ctx, mr, SM_OB_MARK_H / 2.0, fill);
    }

    /* Options row: Modifier segmented control + Launch at login checkbox. */
    y += SM_OB_PROMPT_H + 12.0;
    NSRect opts = NSMakeRect(stageX + SM_OB_PROMPT_INSET, y, SM_OB_STAGE_W - SM_OB_PROMPT_INSET * 2.0, 28.0);
    if ([m showModifierPicker]) {
        NSString *ml = @"Modifier";
        NSFont *mf = sm_settings_font(13.0, NSFontWeightRegular);
        CGFloat mlw = ceil(sm_draw_text_width(ml, mf));
        sm_settings_text_line(ml, mf, pal.label_secondary, opts.origin.x, NSMidY(opts), mlw + 2.0, SmSettingsAlignLeft);

        NSArray<NSString *> *syms = @[ @"\u2325", @"\u2303\u2325", @"\u2303\u2325\u2318" ];
        NSArray<NSString *> *vals = @[ @"alt", @"ctrl+alt", @"ctrl+alt+cmd" ];
        NSInteger selected = -1;
        for (NSUInteger i = 0; i < vals.count; i++) {
            if ([m.shortcutModifier isEqualToString:vals[i]]) {
                selected = (NSInteger)i;
                break;
            }
        }
        const CGFloat segW[3] = { 32.0, 44.0, 56.0 };
        CGFloat totalSegW = segW[0] + segW[1] + segW[2] + 4.0;
        NSRect well = NSMakeRect(opts.origin.x + mlw + 8.0, NSMidY(opts) - SM_DS_SEG_H / 2.0, totalSegW, SM_DS_SEG_H);
        sm_settings_fill_round(ctx, well, 7.0, pal.control_well);
        sm_settings_rim(ctx, well, 7.0, pal.well_rim_top, pal.well_rim_bottom);
        CGFloat sx = well.origin.x + 2.0;
        for (NSUInteger i = 0; i < 3; i++) {
            NSRect sr = NSMakeRect(sx, well.origin.y + 2.0, segW[i], SM_DS_SEG_H - 4.0);
            NSString *skey = [NSString stringWithFormat:@"mod.%lu", (unsigned long)i];
            BOOL isSel = (NSInteger)i == selected;
            SmSettingsInteract sfx = [self interact:skey];
            if (isSel) {
                sm_settings_shadow(ctx, sr, 5.0, 0.5, 1.5, pal.control_shadow, scale);
                sm_settings_gradient_round(ctx, sr, 5.0, pal.thumb_top, pal.thumb_bottom);
                sm_settings_rim(ctx, sr, 5.0, pal.bezel_rim_top, pal.bezel_rim_bottom);
            } else if (sfx != SmSettingsInteractIdle) {
                sm_settings_fill_round(ctx, sr, 5.0, sm_settings_wash(pal, sfx));
            }
            sm_settings_text(syms[i], sm_settings_font(12.0, NSFontWeightMedium),
                isSel ? pal.label_primary : pal.label_secondary, sr, SmSettingsAlignCenter);
            NSString *val = vals[i];
            [self addHit:sr key:skey action:^{
                sm_ob_emit_modifier(val);
            }];
            sx += segW[i];
        }
    }

    CGFloat labelW = ceil(sm_draw_text_width(@"Launch at login", sm_settings_font(13.0, NSFontWeightRegular)));
    CGFloat cbW = 15.0 + 8.0 + labelW;
    [self drawLoginCheckbox:ctx origin:NSMakePoint(NSMaxX(opts) - cbW, NSMidY(opts) - 9.0)
                        key:@"try.login" scale:scale outWidth:NULL];
    if (loginNote != nil) {
        sm_settings_text_line(loginNote, sm_settings_font(11.5, NSFontWeightRegular),
            noteDanger ? pal.danger : pal.warning, stageX, NSMaxY(opts) + 9.0, SM_OB_STAGE_W, SmSettingsAlignCenter);
    }
}

/* --- Drawing: chrome & footer ------------------------------------------- */

- (void)drawFooter:(CGContextRef)ctx scale:(CGFloat)scale {
    SmOnboardingModel *m = self.model;
    SmSettingsPalette pal = self.pal;
    NSSize s = self.bounds.size;
    CGFloat w = m.step == SM_ONBOARDING_STEP_ARRANGE ? SM_OB_BOARD_W : SM_OB_COL_W;
    w = fmin(w, s.width - 48.0);
    NSRect bar = NSMakeRect(round((s.width - w) / 2.0), s.height - SM_OB_FOOTER_PB - SM_OB_FOOTER_H, w, SM_OB_FOOTER_H);
    CGFloat btnH = 30.0;
    CGFloat btnY = NSMidY(bar) - btnH / 2.0;

    /* Left: Undo & restore on Try it, else Back when allowed. */
    if (m.step == SM_ONBOARDING_STEP_TRY_IT) {
        NSString *lbl = @"Undo & restore";
        CGFloat bw = sm_ob_footer_button_w(lbl, NO);
        NSRect r = NSMakeRect(bar.origin.x, btnY, bw, btnH);
        sm_ob_draw_footer_button(ctx, r, lbl, SmSettingsButtonQuiet, NO, YES, [self interact:@"footer.undo"], pal, scale);
        [self addHit:r key:@"footer.undo" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_UNDO);
        }];
    } else if ([m hasF0:SM_ONBOARDING_F0_CAN_GO_BACK]) {
        NSString *lbl = @"Back";
        CGFloat bw = sm_ob_footer_button_w(lbl, NO);
        NSRect r = NSMakeRect(bar.origin.x, btnY, bw, btnH);
        sm_ob_draw_footer_button(ctx, r, lbl, SmSettingsButtonStandard, NO, YES, [self interact:@"footer.back"], pal, scale);
        [self addHit:r key:@"footer.back" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_BACK);
        }];
    }

    /* Center: step dots (current 16x6 pill, others 6x6). */
    if (m.stepCount >= 2u) {
        CGFloat dotsW = 16.0 + (CGFloat)(m.stepCount - 1u) * 6.0 + (CGFloat)(m.stepCount - 1u) * 6.0;
        CGFloat dx = round(NSMidX(bar) - dotsW / 2.0);
        for (uint8_t i = 0; i < m.stepCount; i++) {
            BOOL cur = i == m.stepIndex;
            CGFloat dw = cur ? 16.0 : 6.0;
            NSRect dr = NSMakeRect(dx, NSMidY(bar) - 3.0, dw, 6.0);
            SmDrawColor fill = cur
                ? pal.label_primary
                : sm_settings_alpha(pal.label_primary, pal.is_light ? 0.18 : 0.22);
            sm_settings_fill_round(ctx, dr, 3.0, fill);
            dx += dw + 6.0;
        }
    }

    /* Right: optional Skip + primary accent button. */
    NSString *primary = @"Continue";
    BOOL forward = NO;
    switch (m.step) {
        case SM_ONBOARDING_STEP_WELCOME:
            primary = @"Get started";
            forward = YES;
            break;
        case SM_ONBOARDING_STEP_SETUP:
            primary = @"Continue";
            forward = YES;
            break;
        case SM_ONBOARDING_STEP_ARRANGE:
            if ([m hasF0:SM_ONBOARDING_F0_TILING]) {
                primary = @"Arrange";
            } else if ([m hasF0:SM_ONBOARDING_F0_NOTHING_TO_ARRANGE]) {
                primary = @"Start tiling";
            } else {
                primary = @"Arrange & start";
            }
            break;
        case SM_ONBOARDING_STEP_TRY_IT:
        default:
            primary = @"Done";
            break;
    }
    BOOL enabled = m.step != SM_ONBOARDING_STEP_SETUP || [m hasF0:SM_ONBOARDING_F0_READY]
        || m.accessibility == SM_ONBOARDING_PERM_GRANTED;
    CGFloat pw = sm_ob_footer_button_w(primary, forward);
    NSRect pr = NSMakeRect(NSMaxX(bar) - pw, btnY, pw, btnH);
    sm_ob_draw_footer_button(ctx, pr, primary, SmSettingsButtonAccent, forward, enabled,
        [self interact:@"footer.primary"], pal, scale);
    if (enabled) {
        [self addHit:pr key:@"footer.primary" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_CONTINUE);
        }];
    }

    if (m.step == SM_ONBOARDING_STEP_ARRANGE) {
        CGFloat sw = sm_ob_footer_button_w(@"Skip", NO);
        NSRect sr = NSMakeRect(pr.origin.x - 8.0 - sw, btnY, sw, btnH);
        sm_ob_draw_footer_button(ctx, sr, @"Skip", SmSettingsButtonStandard, NO, YES,
            [self interact:@"footer.skip"], pal, scale);
        SmObHit *hit = [self addHit:sr key:@"footer.skip" action:^{
            sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_SKIP);
        }];
        BOOL firstRun = ![m hasF0:SM_ONBOARDING_F0_TILING] && ![m hasF0:SM_ONBOARDING_F0_MANUAL];
        hit.tooltip = firstRun
            ? @"Start tiling without moving windows across workspaces"
            : @"Leave every window where it is";
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    SM_SETTINGS_UNUSED(dirtyRect);
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL) {
        return;
    }
    [self.hits removeAllObjects];
    [self.cardDropRects removeAllObjects];
    [self.cardDropWs removeAllObjects];
    self.stripDropRect = NSZeroRect;
    self.arrangeViewport = NSZeroRect;
    self.arrangeMaxScroll = 0.0;
    self.activeHitClip = NSZeroRect;

    SmSettingsPalette pal = self.pal;
    CGFloat scale = 1.0;
    sm_draw_metrics_for_view(self.previewMode ? nil : self, ctx, 1.0, NULL, &scale);
    NSSize s = self.bounds.size;

    sm_draw_set_fill(ctx, pal.window_bg);
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, s.width, s.height));

    /* Preview-only traffic lights at (18, 18). */
    if (self.previewMode) {
        const SmDrawColor lights[3] = { pal.traffic_close, pal.traffic_min, pal.traffic_zoom };
        for (int i = 0; i < 3; i++) {
            CGFloat lx = SM_OB_TRAFFIC_X + 20.0 * (CGFloat)i;
            NSRect lr = NSMakeRect(lx, SM_OB_TRAFFIC_Y, 12.0, 12.0);
            sm_settings_dot(ctx, NSMidX(lr), NSMidY(lr), 12.0, lights[i]);
            sm_settings_stroke_inside(ctx, lr, 6.0, sm_settings_pixel(ctx), sm_draw_black(0.14));
        }
    }

    /* Subtle top-right close/dismiss button inside the 48pt draggable strip. */
    NSRect closeR = NSMakeRect(s.width - 20.0 - 28.0, (SM_OB_TOP_H - 28.0) / 2.0, 28.0, 28.0);
    SmSettingsInteract cfx = [self interact:@"top.close"];
    if (cfx != SmSettingsInteractIdle) {
        sm_settings_fill_round(ctx, closeR, 7.0, sm_settings_wash(pal, cfx));
    }
    sm_settings_symbol(ctx, @"xmark", NSInsetRect(closeR, 7.0, 7.0), 11.5, NSFontWeightMedium,
        cfx != SmSettingsInteractIdle ? pal.label_primary : pal.label_tertiary);
    SmObHit *closeHit = [self addHit:closeR key:@"top.close" action:^{
        sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_DISMISS);
    }];
    closeHit.tooltip = @"Close setup tour";

    if (self.model == nil) {
        return;
    }

    NSRect area = NSMakeRect(0.0, SM_OB_TOP_H, s.width, fmax(s.height - SM_OB_TOP_H - SM_OB_FOOTER_TOTAL, 100.0));
    CGContextSaveGState(ctx);
    BOOL fading = self.stepAlpha < 0.999;
    if (fabs(self.stepOffsetX) > 0.05) {
        CGContextTranslateCTM(ctx, self.stepOffsetX, 0.0);
    }
    if (fading) {
        CGContextSetAlpha(ctx, sm_draw_clamp01(self.stepAlpha));
        CGContextBeginTransparencyLayer(ctx, NULL);
    }
    switch (self.model.step) {
        case SM_ONBOARDING_STEP_WELCOME:
            [self drawWelcome:ctx area:area scale:scale];
            break;
        case SM_ONBOARDING_STEP_SETUP:
            [self drawSetup:ctx area:area scale:scale];
            break;
        case SM_ONBOARDING_STEP_ARRANGE:
            [self drawArrange:ctx area:area scale:scale];
            break;
        case SM_ONBOARDING_STEP_TRY_IT:
        default:
            [self drawTryIt:ctx area:area scale:scale];
            break;
    }
    if (fading) {
        CGContextEndTransparencyLayer(ctx);
    }
    CGContextRestoreGState(ctx);

    [self drawFooter:ctx scale:scale];
    [self syncTooltips];
}

/* --- Pointer & keyboard events ------------------------------------------ */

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

- (void)mouseMoved:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSString *key = [self hitAt:p].key;
    BOOL same = (key == nil && self.hoverKey == nil) || (key != nil && [key isEqualToString:self.hoverKey]);
    if (!same) {
        self.hoverKey = key;
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseExited:(NSEvent *)event {
    SM_SETTINGS_UNUSED(event);
    if (self.hoverKey != nil) {
        self.hoverKey = nil;
        [self setNeedsDisplay:YES];
    }
}

- (void)scrollWheel:(NSEvent *)event {
    if (self.previewMode || self.model == nil || self.model.step != SM_ONBOARDING_STEP_ARRANGE
        || !(self.arrangeMaxScroll > 0.0)) {
        [super scrollWheel:event];
        return;
    }
    CGFloat dy = event.scrollingDeltaY;
    if (!event.hasPreciseScrollingDeltas) {
        dy *= 24.0;
    }
    CGFloat next = fmax(0.0, fmin(self.arrangeMaxScroll, self.arrangeScrollY - dy));
    if (fabs(next - self.arrangeScrollY) > 0.01) {
        self.arrangeScrollY = next;
        if (self.tileDragging) {
            self.dragPoint = [self convertPoint:event.locationInWindow fromView:nil];
        }
        [self setNeedsDisplay:YES];
    }
}

- (NSInteger)dropTargetAt:(NSPoint)p {
    if (!NSIsEmptyRect(self.arrangeViewport) && !NSMouseInRect(p, self.arrangeViewport, YES)) {
        return SM_OB_DROP_NONE;
    }
    for (NSUInteger i = 0; i < self.cardDropRects.count; i++) {
        if (NSMouseInRect(p, self.cardDropRects[i].rectValue, YES)) {
            return self.cardDropWs[i].integerValue;
        }
    }
    if (!NSIsEmptyRect(self.stripDropRect) && NSMouseInRect(p, self.stripDropRect, YES)) {
        return SM_OB_DROP_FLOAT;
    }
    return SM_OB_DROP_NONE;
}

- (void)mouseDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    SmObHit *hit = [self hitAt:p];
    if (hit != nil) {
        self.pressKey = hit.key;
        self.pressInside = YES;
        if (hit.isTile) {
            self.tilePressActive = YES;
            self.tileDragging = NO;
            self.dragFromWs = hit.tileWorkspace;
            self.dragIndex = hit.tileIndex;
            self.dragBundle = hit.tileBundle;
            self.dragTileSize = (hit.tileSize.width > 0.0 && hit.tileSize.height > 0.0) ? hit.tileSize : hit.rect.size;
            self.dragStart = p;
            self.dragPoint = p;
            self.dropTarget = SM_OB_DROP_NONE;
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (p.y < SM_OB_TOP_H && self.window != nil) {
        [self.window performWindowDragWithEvent:event];
        return;
    }
    [super mouseDown:event];
}

- (void)mouseDragged:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.tilePressActive) {
        self.dragPoint = p;
        CGFloat dx = fabs(p.x - self.dragStart.x);
        CGFloat dy = fabs(p.y - self.dragStart.y);
        if (!self.tileDragging && fmax(dx, dy) >= SM_OB_DRAG_SLOP) {
            self.tileDragging = YES;
            self.pressInside = NO;
        }
        if (self.tileDragging) {
            self.dropTarget = [self dropTargetAt:p];
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (self.pressKey != nil) {
        SmObHit *hit = [self hitAt:p];
        BOOL inside = hit != nil && [hit.key isEqualToString:self.pressKey];
        if (inside != self.pressInside) {
            self.pressInside = inside;
            [self setNeedsDisplay:YES];
        }
    }
}

- (void)mouseUp:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.tilePressActive && self.tileDragging) {
        NSInteger target = [self dropTargetAt:p];
        uint8_t from = self.dragFromWs;
        uint32_t idx = self.dragIndex;
        NSString *bundle = self.dragBundle;
        [self cancelInteraction];
        if (target == SM_OB_DROP_FLOAT) {
            sm_ob_emit_set_floating(bundle, YES);
        } else if (target >= 1 && target <= (NSInteger)SM_WORKSPACE_MAX && (uint8_t)target != from) {
            sm_ob_emit_move_tile(from, idx, (uint8_t)target);
        }
        return;
    }
    NSString *pressed = self.pressKey;
    [self cancelInteraction];
    if (pressed != nil) {
        SmObHit *hit = [self hitAt:p];
        if (hit != nil && [hit.key isEqualToString:pressed] && hit.action != nil) {
            hit.action();
        }
    }
}

- (void)keyDown:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (event.keyCode == 53) { /* Escape */
        [self cancelOperation:nil];
        return;
    }
    if (self.model != nil && self.model.step == SM_ONBOARDING_STEP_TRY_IT) {
        if (!event.isARepeat) {
            uint8_t mods = sm_ob_mods_from_flags(event.modifierFlags);
            NSString *chars = event.charactersIgnoringModifiers;
            sm_ob_emit_key((uint16_t)event.keyCode, mods, chars != nil ? chars : @"");
        }
        return;
    }
    [super keyDown:event];
}

- (void)flagsChanged:(NSEvent *)event {
    if (self.previewMode) {
        return;
    }
    if (self.model != nil && self.model.step == SM_ONBOARDING_STEP_TRY_IT) {
        uint8_t mods = sm_ob_mods_from_flags(event.modifierFlags);
        if (mods != self.lastHeldMods) {
            self.lastHeldMods = mods;
            sm_ob_emit_mods(mods);
        }
        return;
    }
    [super flagsChanged:event];
}

- (void)cancelOperation:(id)sender {
    SM_SETTINGS_UNUSED(sender);
    if (self.tileDragging || self.tilePressActive) {
        [self cancelInteraction];
        return;
    }
    sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_DISMISS);
}

@end

/* ------------------------------------------------------------------------- */
/* Window & controller                                                       */
/* ------------------------------------------------------------------------- */

@interface SmOnboardingController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) SmOnboardingRootView *root;
@property(nonatomic, assign) BOOL pendingMakeKey;
@property(nonatomic, strong) id activeObserver;
- (int32_t)applyModel:(SmOnboardingModel *)model;
@end

static SmOnboardingController *g_onboarding_controller = nil;

static void sm_ob_position_traffic_lights(NSWindow *win) {
    if (win == nil) {
        return;
    }
    const NSWindowButton kinds[3] = { NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton };
    for (int i = 0; i < 3; i++) {
        NSButton *btn = [win standardWindowButton:kinds[i]];
        NSView *superview = btn.superview;
        if (btn == nil || superview == nil) {
            continue;
        }
        NSRect f = btn.frame;
        CGFloat x = SM_OB_TRAFFIC_X + 20.0 * (CGFloat)i;
        CGFloat y = superview.isFlipped
            ? SM_OB_TRAFFIC_Y
            : (superview.bounds.size.height - SM_OB_TRAFFIC_Y - f.size.height);
        [btn setFrameOrigin:NSMakePoint(x, y)];
    }
}

@implementation SmOnboardingController

- (void)ensureWindow {
    if (self.window != nil) {
        return;
    }
    NSRect rect = NSMakeRect(0.0, 0.0, SM_OB_WIN_W, SM_OB_WIN_H);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    win.titlebarAppearsTransparent = YES;
    win.titleVisibility = NSWindowTitleHidden;
    win.title = @"Spaceman Setup";
    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"spaceman.onboarding.unified"];
    win.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    if (@available(macOS 11.0, *)) {
        win.toolbarStyle = NSWindowToolbarStyleUnified;
    }
    win.toolbar = toolbar;
    [win setContentSize:rect.size];
    win.contentMinSize = NSMakeSize(SM_OB_MIN_W, SM_OB_MIN_H);
    win.collectionBehavior |= NSWindowCollectionBehaviorMoveToActiveSpace;
    win.releasedWhenClosed = NO;
    win.movableByWindowBackground = NO;
    win.acceptsMouseMovedEvents = YES;
    win.opaque = YES;
    win.backgroundColor = sm_draw_nscolor(sm_settings_palette(NO).window_bg);
    win.delegate = self;

    SmOnboardingRootView *root = [[SmOnboardingRootView alloc] initWithFrame:rect previewMode:NO];
    root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    win.contentView = root;
    win.initialFirstResponder = root;
    [win center];
    sm_ob_position_traffic_lights(win);
    self.window = win;
    self.root = root;

    __weak SmOnboardingController *weakSelf = self;
    self.activeObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidBecomeActiveNotification
                    object:NSApp
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    SM_SETTINGS_UNUSED(note);
                    SmOnboardingController *strongSelf = weakSelf;
                    if (strongSelf == nil || !strongSelf.pendingMakeKey) {
                        return;
                    }
                    strongSelf.pendingMakeKey = NO;
                    if (strongSelf.window != nil && strongSelf.window.isVisible) {
                        [strongSelf.window makeKeyAndOrderFront:nil];
                        [strongSelf.window makeMainWindow];
                        [strongSelf.window makeFirstResponder:strongSelf.root];
                    }
                }];
}

- (void)dealloc {
    if (_activeObserver != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:_activeObserver];
    }
}

- (int32_t)applyModel:(SmOnboardingModel *)model {
    switch (model.op) {
        case SM_ONBOARDING_OP_OPEN: {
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
            [self.window makeFirstResponder:self.root];
            sm_ob_position_traffic_lights(self.window);
            [NSApp activate];
            if (!NSApp.isActive || !self.window.isKeyWindow) {
                self.pendingMakeKey = YES;
                NSInteger winNum = self.window.windowNumber;
                sm_focus_activate_own_window(winNum > 0 ? (CGWindowID)winNum : 0u);
                [self.window makeKeyAndOrderFront:nil];
                [self.window makeMainWindow];
                [self.window makeFirstResponder:self.root];
            } else {
                self.pendingMakeKey = NO;
            }
            return SM_OK;
        }
        case SM_ONBOARDING_OP_UPDATE: {
            if (self.window == nil || !(self.window.isVisible || self.window.isMiniaturized)) {
                return SM_OK;
            }
            [self.root applyModel:model opening:NO];
            if (model.step == SM_ONBOARDING_STEP_TRY_IT && self.window.isKeyWindow) {
                [self.window makeFirstResponder:self.root];
            }
            return SM_OK;
        }
        case SM_ONBOARDING_OP_CLOSE:
        default: {
            if (self.window != nil && (self.window.isVisible || self.window.isMiniaturized)) {
                [self.window close];
            }
            return SM_OK;
        }
    }
}

- (void)windowDidResize:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    sm_ob_position_traffic_lights(self.window);
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    sm_ob_position_traffic_lights(self.window);
    [self.window makeFirstResponder:self.root];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    sm_ob_position_traffic_lights(self.window);
    [self.root cancelInteraction];
    [self.root clearHeldModifiers];
    self.root.hoverKey = nil;
    [self.root setNeedsDisplay:YES];
}

- (void)windowWillClose:(NSNotification *)notification {
    SM_SETTINGS_UNUSED(notification);
    self.pendingMakeKey = NO;
    [self.root resetForClose];
    sm_ob_emit((uint8_t)SM_ONBOARDING_ACTION_CLOSED);
    if (!sm_settings_is_visible() && NSApp.activationPolicy != NSApplicationActivationPolicyAccessory) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
}

@end

/* ------------------------------------------------------------------------- */
/* C entry points                                                            */
/* ------------------------------------------------------------------------- */

bool sm_onboarding_is_visible(void) {
    if (!sm_is_main_thread()) {
        return false;
    }
    SmOnboardingController *c = g_onboarding_controller;
    if (c == nil || c.window == nil) {
        return false;
    }
    return c.window.isVisible || c.window.isMiniaturized;
}

int32_t spaceman_mac_onboarding_apply(const uint8_t *data, uint64_t len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (data == NULL && len > 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmOnboardingModel *model = sm_onboarding_decode(data, (size_t)len);
        if (model == nil) {
            sm_log("onboarding: ignored a malformed onboarding payload (%llu bytes)", (unsigned long long)len);
            return SM_ERR_INVALID;
        }
        if (g_onboarding_controller == nil) {
            if (model.op != SM_ONBOARDING_OP_OPEN) {
                return SM_OK;
            }
            g_onboarding_controller = [[SmOnboardingController alloc] init];
        }
        return [g_onboarding_controller applyModel:model];
    }
}

uint8_t spaceman_mac_onboarding_is_key(void) {
    if (!sm_is_main_thread()) {
        return 0u;
    }
    SmOnboardingController *c = g_onboarding_controller;
    if (c == nil || c.window == nil) {
        return 0u;
    }
    return (c.window.isVisible && c.window.isKeyWindow) ? 1u : 0u;
}

int32_t spaceman_mac_onboarding_read_conflicts(uint8_t *out, uint64_t out_cap, uint64_t *out_len) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_len == NULL || (out_cap > 0 && out == NULL)) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        (void)CFPreferencesAppSynchronize(CFSTR("com.apple.WindowManager"));
        uint8_t flags = 0u;
        NSUInteger flagCount = 0u;
        if (sm_ob_switch_on(sm_ob_pref_tristate(CFSTR("GloballyEnabled")), false)) {
            flags |= (uint8_t)SM_ONBOARDING_CONFLICT_FLAG_STAGE_MANAGER;
            flagCount++;
        }
        uint8_t edgeStored[3] = {
            sm_ob_pref_tristate(CFSTR("EnableTilingByEdgeDrag")),
            sm_ob_pref_tristate(CFSTR("EnableTopTilingByEdgeDrag")),
            sm_ob_pref_tristate(CFSTR("EnableTilingOptionAccelerator")),
        };
        int64_t major = (int64_t)NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
        if (sm_ob_edge_tiling_on(major, edgeStored)) {
            flags |= (uint8_t)SM_ONBOARDING_CONFLICT_FLAG_EDGE_TILING;
            flagCount++;
        }

        NSMutableDictionary<NSString *, SmOnboardingConflict *> *byName = [[NSMutableDictionary alloc] init];
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            int32_t pid = (int32_t)app.processIdentifier;
            if (pid <= 1 || sm_is_own_pid(pid) || app.isTerminated) {
                continue;
            }
            NSString *name = sm_ob_known_wm_name(app);
            if (name == nil || byName[name] != nil) {
                continue;
            }
            SmOnboardingConflict *c = [[SmOnboardingConflict alloc] init];
            c.kind = (uint8_t)SM_ONBOARDING_CONFLICT_WINDOW_MANAGER;
            c.pid = pid;
            c.bundleId = app.bundleIdentifier != nil ? app.bundleIdentifier : @"";
            c.name = name;
            byName[name] = c;
        }
        NSArray<NSString *> *sorted = [byName.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return sm_ob_compare_utf8(a, b);
        }];
        NSUInteger wmCap = (NSUInteger)SM_ONBOARDING_MAX_CONFLICTS - flagCount;
        NSUInteger count = sorted.count > wmCap ? wmCap : sorted.count;

        SmBuf *b = sm_pending_begin(false);
        sm_buf_put_header(b, (uint16_t)SM_WIRE_ONBOARDING);
        sm_buf_put_u8(b, (uint8_t)SM_ONBOARDING_OP_CONFLICTS);
        sm_buf_put_u8(b, flags);
        sm_buf_put_u16(b, (uint16_t)count);
        for (NSUInteger i = 0; i < count; i++) {
            SmOnboardingConflict *c = byName[sorted[i]];
            sm_buf_put_i32(b, c.pid);
            sm_ob_buf_put_str(b, c.bundleId);
            sm_ob_buf_put_str(b, c.name);
        }
        return sm_pending_finish(b, out, out_cap, out_len);
    }
}

int32_t spaceman_mac_onboarding_resolve_conflict(uint8_t kind, int32_t pid) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    CFStringRef domain = CFSTR("com.apple.WindowManager");
    if (kind == SM_ONBOARDING_CONFLICT_STAGE_MANAGER) {
        CFPreferencesSetAppValue(CFSTR("GloballyEnabled"), kCFBooleanFalse, domain);
        return CFPreferencesAppSynchronize(domain) ? SM_OK : SM_ERR_FAILED;
    }
    if (kind == SM_ONBOARDING_CONFLICT_EDGE_TILING) {
        CFPreferencesSetAppValue(CFSTR("EnableTilingByEdgeDrag"), kCFBooleanFalse, domain);
        CFPreferencesSetAppValue(CFSTR("EnableTopTilingByEdgeDrag"), kCFBooleanFalse, domain);
        CFPreferencesSetAppValue(CFSTR("EnableTilingOptionAccelerator"), kCFBooleanFalse, domain);
        return CFPreferencesAppSynchronize(domain) ? SM_OK : SM_ERR_FAILED;
    }
    if (kind == SM_ONBOARDING_CONFLICT_WINDOW_MANAGER) {
        if (pid <= 1 || sm_is_own_pid(pid)) {
            return SM_ERR_INVALID;
        }
        @autoreleasepool {
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
            if (app == nil || app.isTerminated || sm_ob_known_wm_name(app) == nil) {
                return SM_ERR_NOT_FOUND;
            }
            return [app terminate] ? SM_OK : SM_ERR_FAILED;
        }
    }
    return SM_ERR_INVALID;
}

void spaceman_mac_onboarding_play_sound(uint8_t cue) {
    /* Live-window only: never plays in headless previews, tests, or when the tour is closed. */
    if (!sm_is_main_thread() || g_sm_onboarding_preview_suppressed || !sm_onboarding_is_visible()) {
        return;
    }
    NSString *name = nil;
    if (cue == SM_ONBOARDING_SOUND_TICK) {
        name = @"Tink";
    } else if (cue == SM_ONBOARDING_SOUND_CHIME) {
        name = @"Glass";
    } else {
        return;
    }
    @autoreleasepool {
        NSSound *sound = [NSSound soundNamed:name];
        if (sound != nil) {
            [sound stop];
            sound.volume = 0.3f;
            (void)[sound play];
        }
    }
}

NSView *sm_preview_build_onboarding(const uint8_t *payload, size_t len, CGSize size) {
    SmOnboardingModel *model = sm_onboarding_decode(payload, len);
    if (model == nil || model.op == SM_ONBOARDING_OP_CLOSE) {
        return nil;
    }
    bool previous = g_sm_onboarding_preview_suppressed;
    g_sm_onboarding_preview_suppressed = true;
    SmOnboardingRootView *root = [[SmOnboardingRootView alloc]
        initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height) previewMode:YES];
    NSAppearanceName name = model.appearance == SM_SETTINGS_APPEARANCE_LIGHT
        ? NSAppearanceNameAqua
        : NSAppearanceNameDarkAqua;
    root.appearance = [NSAppearance appearanceNamed:name];
    [root applyModel:model opening:YES];
    g_sm_onboarding_preview_suppressed = previous;
    return root;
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
        SmOnboardingModel *model = sm_onboarding_decode(payload, (size_t)payload_len);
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

SM_TEST_HOOK int32_t spaceman_mac_test_onboarding_conflicts(
    uint8_t mode,
    const uint8_t *payload, uint64_t payload_len,
    uint8_t *out, uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL || (payload == NULL && payload_len > 0u) || (out == NULL && out_cap > 0u)) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmReader r;
        sm_reader_init(&r, payload, (size_t)payload_len);
        SmBuf b;
        sm_buf_init(&b, false);

        if (mode == 0u) {
            if (payload_len != 0u) {
                sm_buf_free(&b);
                return SM_ERR_INVALID;
            }
            size_t n = sizeof(kSmKnownWms) / sizeof(kSmKnownWms[0]);
            sm_buf_put_u32(&b, (uint32_t)n);
            for (size_t i = 0; i < n; i++) {
                sm_buf_put_cstr(&b, kSmKnownWms[i].bundle_id);
                sm_buf_put_cstr(&b, kSmKnownWms[i].name);
            }
        } else if (mode == 1u) {
            bool hasBundle = false;
            const uint8_t *bundle = NULL;
            uint32_t bundleLen = 0u;
            bool hasExe = false;
            const uint8_t *exe = NULL;
            uint32_t exeLen = 0u;
            if (!sm_read_opt_str(&r, &hasBundle, &bundle, &bundleLen)
                || !sm_read_opt_str(&r, &hasExe, &exe, &exeLen)
                || sm_reader_remaining(&r) != 0u) {
                sm_buf_free(&b);
                return SM_ERR_INVALID;
            }
            const char *match = sm_ob_known_wm_name_for(
                hasBundle ? bundle : NULL, hasBundle ? (size_t)bundleLen : 0u,
                hasExe ? exe : NULL, hasExe ? (size_t)exeLen : 0u
            );
            sm_buf_put_opt_str(&b, match, match != NULL ? strlen(match) : 0u, match != NULL);
        } else if (mode == 2u) {
            bool ok = true;
            uint8_t kind = sm_read_u8_ok(&r, &ok);
            NSString *name = sm_read_nsstring_ok(&r, &ok);
            if (!ok || kind > SM_ONBOARDING_CONFLICT_WINDOW_MANAGER || sm_reader_remaining(&r) != 0u) {
                sm_buf_free(&b);
                return SM_ERR_INVALID;
            }
            SmOnboardingConflict *c = [[SmOnboardingConflict alloc] init];
            c.kind = kind;
            c.name = name;
            sm_ob_buf_put_str(&b, [c label]);
            sm_ob_buf_put_str(&b, [c actionLabel]);
        } else if (mode == 3u) {
            int64_t major = 0;
            uint8_t stage = 0u;
            uint8_t edge[3] = { 0u, 0u, 0u };
            if (!sm_read_i64(&r, &major)
                || !sm_read_u8(&r, &stage)
                || !sm_read_u8(&r, &edge[0])
                || !sm_read_u8(&r, &edge[1])
                || !sm_read_u8(&r, &edge[2])
                || stage > 2u || edge[0] > 2u || edge[1] > 2u || edge[2] > 2u
                || sm_reader_remaining(&r) != 0u) {
                sm_buf_free(&b);
                return SM_ERR_INVALID;
            }
            uint8_t flags = 0u;
            if (sm_ob_switch_on(stage, false)) {
                flags |= (uint8_t)SM_ONBOARDING_CONFLICT_FLAG_STAGE_MANAGER;
            }
            if (sm_ob_edge_tiling_on(major, edge)) {
                flags |= (uint8_t)SM_ONBOARDING_CONFLICT_FLAG_EDGE_TILING;
            }
            sm_buf_put_u8(&b, flags);
            sm_buf_put_i64(&b, kSmEdgeTilingSinceMajor);
        } else if (mode == 4u) {
            bool ok = true;
            NSString *sa = sm_read_nsstring_ok(&r, &ok);
            NSString *sb = sm_read_nsstring_ok(&r, &ok);
            if (!ok || sm_reader_remaining(&r) != 0u) {
                sm_buf_free(&b);
                return SM_ERR_INVALID;
            }
            NSComparisonResult ord = sm_ob_compare_utf8(sa, sb);
            uint8_t code = ord == NSOrderedAscending ? 0u : (ord == NSOrderedSame ? 1u : 2u);
            sm_buf_put_u8(&b, code);
        } else {
            sm_buf_free(&b);
            return SM_ERR_INVALID;
        }

        if (b.oom) {
            sm_buf_free(&b);
            return SM_ERR_FAILED;
        }
        *out_len = (uint64_t)b.len;
        if ((uint64_t)b.len > out_cap) {
            sm_buf_free(&b);
            return SM_ERR_BUFFER_TOO_SMALL;
        }
        if (b.len > 0u) {
            memcpy(out, b.data, b.len);
        }
        sm_buf_free(&b);
        return SM_OK;
    }
}