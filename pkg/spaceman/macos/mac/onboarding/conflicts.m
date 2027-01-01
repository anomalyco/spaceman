/* Onboarding conflicting window-manager and macOS tiling-preference probes. */
#include "onboarding/shared.h"
#include "spaceman_mac_test.h"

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
