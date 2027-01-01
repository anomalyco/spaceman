/* Process-wide cache of application display names and rasterized Finder icons
 * keyed by bundle identifier (64 px and 256 px buckets).
 *
 * Mirrors oracle `agent/src/apps.rs`. Never reads or stores window titles or
 * `AXDocument` values. Gracefully returns `nil` icons and capitalized fallback
 * names when an app is not installed or when running headless without an active
 * IconServices cache.
 */
#include "internal.h"
#include "spaceman_mac_test.h"

#include <string.h>

static const NSInteger kSmIconSmallPx = 64;
static const NSInteger kSmIconLargePx = 256;
static const NSUInteger kSmIconCacheMax = 256u;
static const NSUInteger kSmIconBearingMax = 128u;
static const uint64_t kSmIconMissTtlNs = 30ULL * 1000000000ULL;

static uint64_t sm_icon_retry_deadline(uint64_t now_ns) {
    return (UINT64_MAX - now_ns < kSmIconMissTtlNs) ? UINT64_MAX : (now_ns + kSmIconMissTtlNs);
}

@interface SmCachedAppEntry : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, strong) NSImage *smallIcon;
@property(nonatomic, strong) NSImage *largeIcon;
@property(nonatomic, assign) BOOL hasName;
@property(nonatomic, assign) BOOL hasSmallIcon;
@property(nonatomic, assign) BOOL hasLargeIcon;
@property(nonatomic, assign) uint64_t nameRetryAtNs;
@property(nonatomic, assign) uint64_t smallRetryAtNs;
@property(nonatomic, assign) uint64_t largeRetryAtNs;
@property(nonatomic, assign) uint64_t lastUsedNs;
@end

@implementation SmCachedAppEntry
@end

static pthread_mutex_t g_icon_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, SmCachedAppEntry *> *g_icon_cache = nil;

static inline void sm_icon_touch_locked(SmCachedAppEntry *entry, uint64_t now_ns) {
    if (now_ns > entry.lastUsedNs) {
        entry.lastUsedNs = now_ns;
    }
}

static inline BOOL sm_icon_entry_has_icon(SmCachedAppEntry *entry) {
    return entry.smallIcon != nil || entry.largeIcon != nil;
}

static inline BOOL sm_icon_entry_is_expired_negative(SmCachedAppEntry *entry, uint64_t now_ns) {
    if (entry.hasName || entry.hasSmallIcon || entry.hasLargeIcon) {
        return NO;
    }
    return entry.nameRetryAtNs <= now_ns
        && entry.smallRetryAtNs <= now_ns
        && entry.largeRetryAtNs <= now_ns;
}

static void sm_icon_prune_expired_negatives_locked(uint64_t now_ns, NSString *protected_key) {
    NSMutableArray<NSString *> *expired = nil;
    for (NSString *key in g_icon_cache) {
        if (protected_key != nil && [key isEqualToString:protected_key]) {
            continue;
        }
        if (sm_icon_entry_is_expired_negative(g_icon_cache[key], now_ns)) {
            if (expired == nil) {
                expired = [[NSMutableArray alloc] init];
            }
            [expired addObject:key];
        }
    }
    if (expired != nil) {
        [g_icon_cache removeObjectsForKeys:expired];
    }
}

static BOOL sm_icon_evict_lru_locked(BOOL icons_only, NSString *protected_key) {
    NSString *oldestKey = nil;
    uint64_t oldestNs = UINT64_MAX;
    for (NSString *key in g_icon_cache) {
        if (protected_key != nil && [key isEqualToString:protected_key]) {
            continue;
        }
        SmCachedAppEntry *candidate = g_icon_cache[key];
        if (icons_only && !sm_icon_entry_has_icon(candidate)) {
            continue;
        }
        if (oldestKey == nil || candidate.lastUsedNs < oldestNs) {
            oldestKey = key;
            oldestNs = candidate.lastUsedNs;
        }
    }
    if (oldestKey == nil) {
        return NO;
    }
    [g_icon_cache removeObjectForKey:oldestKey];
    return YES;
}

static void sm_icon_trim_icons_locked(uint64_t now_ns, NSString *protected_key) {
    if (g_icon_cache == nil || g_icon_cache.count <= kSmIconBearingMax) {
        return;
    }
    NSUInteger iconCount = 0u;
    for (SmCachedAppEntry *candidate in g_icon_cache.objectEnumerator) {
        if (sm_icon_entry_has_icon(candidate)) {
            iconCount++;
        }
    }
    if (iconCount <= kSmIconBearingMax) {
        return;
    }
    sm_icon_prune_expired_negatives_locked(now_ns, protected_key);
    while (iconCount > kSmIconBearingMax) {
        if (!sm_icon_evict_lru_locked(YES, protected_key)) {
            break;
        }
        iconCount--;
    }
}

static SmCachedAppEntry *sm_icon_entry_locked(NSString *bundle_id, uint64_t now_ns) {
    if (g_icon_cache == nil) {
        g_icon_cache = [[NSMutableDictionary alloc] init];
    }
    SmCachedAppEntry *entry = g_icon_cache[bundle_id];
    if (entry == nil) {
        if (g_icon_cache.count >= kSmIconCacheMax) {
            sm_icon_prune_expired_negatives_locked(now_ns, nil);
            while (g_icon_cache.count >= kSmIconCacheMax) {
                if (!sm_icon_evict_lru_locked(NO, nil)) {
                    break;
                }
            }
        }
        entry = [[SmCachedAppEntry alloc] init];
        entry.lastUsedNs = now_ns;
        g_icon_cache[bundle_id] = entry;
    } else {
        sm_icon_touch_locked(entry, now_ns);
    }
    return entry;
}

NSString *sm_nsstring_from_utf8(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) {
        return @"";
    }
    NSString *value = [[NSString alloc] initWithBytes:bytes
                                               length:len
                                             encoding:NSUTF8StringEncoding];
    return value != nil ? value : @"";
}

NSString *sm_icon_fallback_name(NSString *bundle_id) {
    if (bundle_id == nil || bundle_id.length == 0) {
        return @"";
    }
    NSRange dot = [bundle_id rangeOfString:@"." options:NSBackwardsSearch];
    NSString *last = (dot.location != NSNotFound)
        ? [bundle_id substringFromIndex:dot.location + 1]
        : bundle_id;
    if (last.length == 0) {
        return @"";
    }
    NSRange firstRange = [last rangeOfComposedCharacterSequenceAtIndex:0];
    NSString *first = [[last substringWithRange:firstRange] uppercaseString];
    NSString *rest = [last substringFromIndex:NSMaxRange(firstRange)];
    return [first stringByAppendingString:rest];
}

static NSString *sm_display_name_for_path(NSString *path, NSString *bundle_id) {
    if (path.length == 0) {
        return sm_icon_fallback_name(bundle_id);
    }
    NSString *name = [[NSFileManager defaultManager] displayNameAtPath:path];
    if ([name hasSuffix:@".app"] && name.length > 4) {
        name = [name substringToIndex:name.length - 4];
    }
    return name.length > 0 ? name : sm_icon_fallback_name(bundle_id);
}

static NSString *sm_app_path_for_bundle(NSString *bundle_id) {
    NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
    NSURL *url = nil;
    NSString *path = nil;
    @try {
        url = [workspace URLForApplicationWithBundleIdentifier:bundle_id];
        path = url.path;
    } @catch (NSException *exception) {
        (void)exception;
        return nil;
    }
    return path.length > 0 ? path : nil;
}

static NSImage *sm_rasterize_icon(NSImage *source, NSInteger px) {
    if (source == nil || px <= 0) {
        return nil;
    }
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:px
                      pixelsHigh:px
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSDeviceRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    if (bitmap == nil) {
        return nil;
    }
    NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
    if (context == nil) {
        return nil;
    }

    CGFloat edge = (CGFloat)px;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = context;
    context.imageInterpolation = NSImageInterpolationHigh;
    CGContextRef cg = context.CGContext;
    if (cg != NULL) {
        CGContextClearRect(cg, CGRectMake(0.0, 0.0, edge, edge));
    }
    @try {
        [source drawInRect:NSMakeRect(0.0, 0.0, edge, edge)
                  fromRect:NSZeroRect
                 operation:NSCompositingOperationSourceOver
                  fraction:1.0];
    } @catch (NSException *exception) {
        (void)exception;
        [NSGraphicsContext restoreGraphicsState];
        return nil;
    }
    [context flushGraphics];
    [NSGraphicsContext restoreGraphicsState];

    /* Headless SSH sessions without an active IconServices cache can yield an
     * all-transparent buffer or a faint translucent black placeholder squircle
     * (max alpha ~33/255 on macOS 27). Gate strictly on opacity (never
     * brightness, so dark opaque icons like Terminal still pass) and return nil
     * so callers fall back to the bundle `.icns` or an initial monogram. */
    const unsigned char *data = bitmap.bitmapData;
    NSInteger stride = bitmap.bytesPerRow;
    NSInteger rowBytes = px * 4;
    if (data == NULL || stride < rowBytes) {
        return nil;
    }
    NSInteger opaqueCount = 0;
    NSInteger minOpaque = (px * px) / 16;
    if (minOpaque < 1) {
        minOpaque = 1;
    }
    for (NSInteger y = 0; y < px && opaqueCount < minOpaque; y++) {
        const unsigned char *row = data + (size_t)y * (size_t)stride;
        for (NSInteger x = 0; x < px; x++) {
            if (row[x * 4 + 3] >= 128) {
                opaqueCount++;
                if (opaqueCount >= minOpaque) {
                    break;
                }
            }
        }
    }
    if (opaqueCount < minOpaque) {
        return nil;
    }

    NSImage *result = [[NSImage alloc] initWithSize:NSMakeSize(edge, edge)];
    [result addRepresentation:bitmap];
    return result;
}

NSString *sm_icon_app_name(NSString *bundle_id) {
    if (bundle_id == nil || bundle_id.length == 0) {
        return @"";
    }
    NSString *key = [bundle_id copy];

    uint64_t now = spaceman_mac_now_ns();
    pthread_mutex_lock(&g_icon_lock);
    SmCachedAppEntry *cached = g_icon_cache != nil ? g_icon_cache[key] : nil;
    if (cached != nil && (cached.hasName || (cached.name != nil && now < cached.nameRetryAtNs))) {
        sm_icon_touch_locked(cached, now);
        NSString *name = cached.name;
        pthread_mutex_unlock(&g_icon_lock);
        return name;
    }
    pthread_mutex_unlock(&g_icon_lock);

    NSString *resolved = nil;
    BOOL foundPath = NO;
    @autoreleasepool {
        NSString *path = sm_app_path_for_bundle(key);
        foundPath = (path != nil);
        resolved = sm_display_name_for_path(path, key);
    }

    uint64_t doneNow = spaceman_mac_now_ns();
    uint64_t retryAt = foundPath ? 0u : sm_icon_retry_deadline(doneNow);
    pthread_mutex_lock(&g_icon_lock);
    SmCachedAppEntry *entry = sm_icon_entry_locked(key, doneNow);
    if (!entry.hasName) {
        entry.name = resolved;
        if (foundPath) {
            entry.hasName = YES;
            entry.nameRetryAtNs = 0u;
        } else {
            entry.hasName = NO;
            entry.nameRetryAtNs = retryAt;
        }
    }
    NSString *out = entry.name;
    pthread_mutex_unlock(&g_icon_lock);
    return out;
}

NSImage *sm_icon_for_bundle(NSString *bundle_id, CGFloat pixel_size) {
    if (bundle_id == nil || bundle_id.length == 0) {
        return nil;
    }
    NSString *key = [bundle_id copy];
    BOOL wantLarge = pixel_size > (CGFloat)kSmIconSmallPx;
    NSInteger px = wantLarge ? kSmIconLargePx : kSmIconSmallPx;

    uint64_t now = spaceman_mac_now_ns();
    BOOL needName = YES;
    pthread_mutex_lock(&g_icon_lock);
    SmCachedAppEntry *cached = g_icon_cache != nil ? g_icon_cache[key] : nil;
    if (cached != nil) {
        needName = !(cached.hasName || (cached.name != nil && now < cached.nameRetryAtNs));
        if (wantLarge) {
            if (cached.hasLargeIcon) {
                sm_icon_touch_locked(cached, now);
                NSImage *icon = cached.largeIcon;
                pthread_mutex_unlock(&g_icon_lock);
                return icon;
            }
            if (now < cached.largeRetryAtNs) {
                sm_icon_touch_locked(cached, now);
                pthread_mutex_unlock(&g_icon_lock);
                return nil;
            }
        } else {
            if (cached.hasSmallIcon) {
                sm_icon_touch_locked(cached, now);
                NSImage *icon = cached.smallIcon;
                pthread_mutex_unlock(&g_icon_lock);
                return icon;
            }
            if (now < cached.smallRetryAtNs) {
                sm_icon_touch_locked(cached, now);
                pthread_mutex_unlock(&g_icon_lock);
                return nil;
            }
        }
    }
    pthread_mutex_unlock(&g_icon_lock);

    NSString *resolvedName = nil;
    NSImage *resolvedIcon = nil;
    BOOL foundPath = NO;
    @autoreleasepool {
        NSString *path = sm_app_path_for_bundle(key);
        foundPath = (path != nil);
        if (needName) {
            resolvedName = sm_display_name_for_path(path, key);
        }
        if (path != nil) {
            NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
            NSImage *raw = nil;
            @try {
                raw = [workspace iconForFile:path];
            } @catch (NSException *exception) {
                (void)exception;
                raw = nil;
            }
            if (raw != nil) {
                resolvedIcon = sm_rasterize_icon(raw, px);
            }
            if (resolvedIcon == nil) {
                NSBundle *bundle = [NSBundle bundleWithPath:path];
                id iconFile = [bundle objectForInfoDictionaryKey:@"CFBundleIconFile"];
                if ([iconFile isKindOfClass:[NSString class]] && [(NSString *)iconFile length] > 0) {
                    NSString *name = (NSString *)iconFile;
                    if (name.pathExtension.length == 0) {
                        name = [name stringByAppendingPathExtension:@"icns"];
                    }
                    NSString *iconPath = (name != nil && name.length > 0)
                        ? [bundle.resourcePath stringByAppendingPathComponent:name]
                        : nil;
                    if (iconPath.length > 0) {
                        NSImage *fileIcon = [[NSImage alloc] initWithContentsOfFile:iconPath];
                        if (fileIcon != nil) {
                            resolvedIcon = sm_rasterize_icon(fileIcon, px);
                        }
                    }
                }
            }
        }
    }

    uint64_t doneNow = spaceman_mac_now_ns();
    pthread_mutex_lock(&g_icon_lock);
    SmCachedAppEntry *entry = sm_icon_entry_locked(key, doneNow);
    BOOL storedIcon = NO;
    if (needName && !entry.hasName && resolvedName != nil) {
        entry.name = resolvedName;
        if (foundPath) {
            entry.hasName = YES;
            entry.nameRetryAtNs = 0u;
        } else {
            entry.hasName = NO;
            entry.nameRetryAtNs = sm_icon_retry_deadline(doneNow);
        }
    }
    if (wantLarge) {
        if (!entry.hasLargeIcon) {
            if (resolvedIcon != nil) {
                entry.largeIcon = resolvedIcon;
                entry.hasLargeIcon = YES;
                entry.largeRetryAtNs = 0u;
                storedIcon = YES;
            } else {
                entry.largeIcon = nil;
                entry.hasLargeIcon = NO;
                entry.largeRetryAtNs = sm_icon_retry_deadline(doneNow);
            }
        }
        resolvedIcon = entry.largeIcon;
    } else {
        if (!entry.hasSmallIcon) {
            if (resolvedIcon != nil) {
                entry.smallIcon = resolvedIcon;
                entry.hasSmallIcon = YES;
                entry.smallRetryAtNs = 0u;
                storedIcon = YES;
            } else {
                entry.smallIcon = nil;
                entry.hasSmallIcon = NO;
                entry.smallRetryAtNs = sm_icon_retry_deadline(doneNow);
            }
        }
        resolvedIcon = entry.smallIcon;
    }
    if (storedIcon) {
        sm_icon_trim_icons_locked(doneNow, key);
    }
    pthread_mutex_unlock(&g_icon_lock);
    return resolvedIcon;
}

/* The app's display name for `bundle_id` (used for HUD menu titles; never a window title).
 * Falls back to a capitalized trailing component when the app is not installed; returns
 * `SM_ERR_NOT_FOUND` only for empty or trailing-dot bundle IDs. */
int32_t spaceman_mac_app_name(
    const uint8_t *bundle_id, uint64_t bundle_id_len,
    uint8_t *out, uint64_t out_cap, uint64_t *out_len
) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_len == NULL || (bundle_id == NULL && bundle_id_len > 0)) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    if (bundle_id_len == 0) {
        return SM_ERR_NOT_FOUND;
    }
    @autoreleasepool {
        NSString *bundle = sm_nsstring_from_utf8(bundle_id, (size_t)bundle_id_len);
        if (bundle.length == 0) {
            return SM_ERR_INVALID;
        }
        NSString *name = sm_icon_app_name(bundle);
        if (name.length == 0) {
            return SM_ERR_NOT_FOUND;
        }
        const char *utf8 = name.UTF8String;
        if (utf8 == NULL || utf8[0] == '\0') {
            return SM_ERR_NOT_FOUND;
        }
        return sm_pending_return_bytes(utf8, strlen(utf8), false, out, out_cap, out_len);
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_icon_cache(void) {
    int32_t fail = SM_OK;
    @autoreleasepool {
        NSImage *dummy = [[NSImage alloc] initWithSize:NSMakeSize(1.0, 1.0)];
        if (dummy == nil) {
            return 1;
        }
        pthread_mutex_lock(&g_icon_lock);
        NSMutableDictionary<NSString *, SmCachedAppEntry *> *saved = g_icon_cache;
        g_icon_cache = [[NSMutableDictionary alloc] init];

        do {
            /* 1. Constants, 30 s miss TTL, saturation, and monotonic touch. */
            const uint64_t t0 = 1000ULL;
            const uint64_t deadline = sm_icon_retry_deadline(t0);
            if (kSmIconCacheMax != 256u
                || kSmIconBearingMax != 128u
                || kSmIconMissTtlNs != 30ULL * 1000000000ULL
                || deadline != t0 + kSmIconMissTtlNs
                || sm_icon_retry_deadline(UINT64_MAX - 10ULL) != UINT64_MAX) {
                fail = 2;
                break;
            }
            SmCachedAppEntry *neg = sm_icon_entry_locked(@"neg.a", t0);
            neg.nameRetryAtNs = deadline;
            neg.smallRetryAtNs = deadline;
            neg.largeRetryAtNs = deadline;
            sm_icon_touch_locked(neg, t0 - 1ULL);
            if (neg.lastUsedNs != t0
                || sm_icon_entry_is_expired_negative(neg, deadline - 1ULL)
                || !sm_icon_entry_is_expired_negative(neg, deadline)) {
                fail = 3;
                break;
            }
            sm_icon_prune_expired_negatives_locked(deadline - 1ULL, nil);
            if (g_icon_cache[@"neg.a"] == nil) {
                fail = 4;
                break;
            }
            sm_icon_prune_expired_negatives_locked(deadline, @"neg.a");
            if (g_icon_cache[@"neg.a"] == nil) {
                fail = 5;
                break;
            }
            sm_icon_prune_expired_negatives_locked(deadline, nil);
            if (g_icon_cache[@"neg.a"] != nil) {
                fail = 6;
                break;
            }
            SmCachedAppEntry *pos = sm_icon_entry_locked(@"pos.a", t0);
            pos.hasName = YES;
            if (sm_icon_entry_is_expired_negative(pos, UINT64_MAX)) {
                fail = 7;
                break;
            }

            /* 2. 256-entry cap, LRU eviction, and expired-negative pruning before LRU. */
            [g_icon_cache removeAllObjects];
            for (NSUInteger i = 0; i < kSmIconCacheMax; i++) {
                NSString *key = [NSString stringWithFormat:@"n.%lu", (unsigned long)i];
                SmCachedAppEntry *e = sm_icon_entry_locked(key, 1000ULL + (uint64_t)i);
                e.hasName = YES;
            }
            if (g_icon_cache.count != kSmIconCacheMax) {
                fail = 8;
                break;
            }
            (void)sm_icon_entry_locked(@"n.0", 2000ULL);
            SmCachedAppEntry *n256 = sm_icon_entry_locked(@"n.256", 2001ULL);
            n256.hasName = YES;
            if (g_icon_cache.count != kSmIconCacheMax
                || g_icon_cache[@"n.1"] != nil
                || g_icon_cache[@"n.0"] == nil
                || g_icon_cache[@"n.256"] == nil) {
                fail = 9;
                break;
            }
            /* Newer expired negative is pruned before older positive `n.3`. */
            SmCachedAppEntry *n2 = g_icon_cache[@"n.2"];
            n2.hasName = NO;
            n2.lastUsedNs = 2500ULL;
            n2.nameRetryAtNs = 2000ULL;
            n2.smallRetryAtNs = 2000ULL;
            n2.largeRetryAtNs = 2000ULL;
            SmCachedAppEntry *n257 = sm_icon_entry_locked(@"n.257", 3000ULL);
            n257.hasName = NO;
            n257.nameRetryAtNs = sm_icon_retry_deadline(3000ULL);
            if (g_icon_cache.count != kSmIconCacheMax
                || g_icon_cache[@"n.2"] != nil
                || g_icon_cache[@"n.3"] == nil
                || g_icon_cache[@"n.257"] == nil) {
                fail = 10;
                break;
            }
            /* Unexpired negative `n.257` survives at `deadline - 1`; oldest `n.3` is evicted. */
            const uint64_t before_exp = 3000ULL + kSmIconMissTtlNs - 1ULL;
            SmCachedAppEntry *n258 = sm_icon_entry_locked(@"n.258", before_exp);
            n258.hasName = YES;
            if (g_icon_cache.count != kSmIconCacheMax
                || g_icon_cache[@"n.257"] == nil
                || g_icon_cache[@"n.3"] != nil) {
                fail = 11;
                break;
            }

            /* 3. 128 icon-bearing cap, icon-only LRU eviction, and `protected_key`. */
            [g_icon_cache removeAllObjects];
            for (NSUInteger i = 0; i < 10u; i++) {
                NSString *key = [NSString stringWithFormat:@"txt.%lu", (unsigned long)i];
                SmCachedAppEntry *e = sm_icon_entry_locked(key, 10ULL + (uint64_t)i);
                e.hasName = YES;
            }
            for (NSUInteger i = 0; i < kSmIconBearingMax; i++) {
                NSString *key = [NSString stringWithFormat:@"ic.%lu", (unsigned long)i];
                SmCachedAppEntry *e = sm_icon_entry_locked(key, 1000ULL + (uint64_t)i);
                if ((i & 1u) == 0u) {
                    e.smallIcon = dummy;
                    e.hasSmallIcon = YES;
                } else {
                    e.largeIcon = dummy;
                    e.hasLargeIcon = YES;
                }
            }
            sm_icon_trim_icons_locked(2000ULL, nil);
            if (g_icon_cache.count != 10u + kSmIconBearingMax) {
                fail = 12;
                break;
            }
            (void)sm_icon_entry_locked(@"ic.0", 2000ULL);
            SmCachedAppEntry *ic128 = sm_icon_entry_locked(@"ic.128", 2001ULL);
            ic128.smallIcon = dummy;
            ic128.hasSmallIcon = YES;
            sm_icon_trim_icons_locked(2001ULL, @"ic.128");
            if (g_icon_cache.count != 10u + kSmIconBearingMax
                || g_icon_cache[@"ic.1"] != nil
                || g_icon_cache[@"ic.0"] == nil
                || g_icon_cache[@"ic.128"] == nil
                || g_icon_cache[@"txt.0"] == nil) {
                fail = 13;
                break;
            }
            /* Protected oldest icon-bearing entry is skipped in favor of `ic.2`. */
            SmCachedAppEntry *ic129 = sm_icon_entry_locked(@"ic.129", 500ULL);
            ic129.smallIcon = dummy;
            ic129.hasSmallIcon = YES;
            sm_icon_trim_icons_locked(2002ULL, @"ic.129");
            if (g_icon_cache[@"ic.129"] == nil || g_icon_cache[@"ic.2"] != nil) {
                fail = 14;
                break;
            }
            /* Trimming also prunes expired negatives and keeps icon count at 128. */
            SmCachedAppEntry *negExp = sm_icon_entry_locked(@"neg.exp", 1500ULL);
            negExp.smallRetryAtNs = 2003ULL;
            SmCachedAppEntry *ic130 = sm_icon_entry_locked(@"ic.130", 2003ULL);
            ic130.largeIcon = dummy;
            ic130.hasLargeIcon = YES;
            sm_icon_trim_icons_locked(2003ULL, @"ic.130");
            NSUInteger iconCount = 0u;
            for (SmCachedAppEntry *candidate in g_icon_cache.objectEnumerator) {
                if (sm_icon_entry_has_icon(candidate)) {
                    iconCount++;
                }
            }
            if (iconCount != kSmIconBearingMax
                || g_icon_cache[@"neg.exp"] != nil
                || g_icon_cache[@"ic.129"] != nil
                || g_icon_cache[@"ic.130"] == nil
                || g_icon_cache[@"txt.0"] == nil) {
                fail = 15;
                break;
            }
        } while (0);

        g_icon_cache = saved;
        pthread_mutex_unlock(&g_icon_lock);
    }
    return fail;
}
