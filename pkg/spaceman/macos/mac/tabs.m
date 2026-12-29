/* Native tab detach via the focused application's "Move Tab to New Window"
 * menu command (`pkg/spaceman/macos/mac/tabs.m`).
 *
 * Faithful port of oracle `src/macos/tabs.rs`. Reads only the last 4 top-level
 * menus in reverse order and presses at most that single menu item.
 */

#include "internal.h"
#include "spaceman_mac_test.h"

#include <dispatch/dispatch.h>
#include <stdio.h>
#include <string.h>

#define SM_TRAILING_MENUS 4

static NSString *const kMoveTabSelector = @"moveTabToNewWindow:";
static NSString *const kMenuCommandsPath =
    @"/System/Library/Frameworks/AppKit.framework/Resources/MenuCommands.loctable";
static NSString *const kEnglishPrimaryTitle = @"Move Tab to New Window";
static NSString *const kEnglishTitles[3] = {
    @"Move Tab to New Window",
    @"Move Tabs to New Window",
    @"Move Tab(s) to New Window",
};

typedef enum SmTabItemMatch {
    SM_TAB_MATCH_OTHER = 0,
    SM_TAB_MATCH_TITLE = 1,
    SM_TAB_MATCH_SELECTOR = 2,
} SmTabItemMatch;

static const char *sm_tabs_ax_status(AXError err, char *scratch, size_t scratch_cap) {
    switch (err) {
        case kAXErrorSuccess: return "Success";
        case kAXErrorFailure: return "Failure";
        case kAXErrorIllegalArgument: return "IllegalArgument";
        case kAXErrorInvalidUIElement: return "InvalidUIElement";
        case kAXErrorInvalidUIElementObserver: return "InvalidUIElementObserver";
        case kAXErrorCannotComplete: return "CannotComplete";
        case kAXErrorAttributeUnsupported: return "AttributeUnsupported";
        case kAXErrorActionUnsupported: return "ActionUnsupported";
        case kAXErrorNotificationUnsupported: return "NotificationUnsupported";
        case kAXErrorNotImplemented: return "NotImplemented";
        case kAXErrorNotificationAlreadyRegistered: return "NotificationAlreadyRegistered";
        case kAXErrorNotificationNotRegistered: return "NotificationNotRegistered";
        case kAXErrorAPIDisabled: return "APIDisabled";
        case kAXErrorNoValue: return "NoValue";
        case kAXErrorParameterizedAttributeUnsupported: return "ParameterizedAttributeUnsupported";
        case kAXErrorNotEnoughPrecision: return "NotEnoughPrecision";
        default:
            snprintf(scratch, scratch_cap, "AXStatus(%d)", (int)err);
            return scratch;
    }
}

static void sm_tabs_write_message(
    const char *prefix,
    AXError err,
    uint8_t *err_out,
    uint64_t err_cap,
    uint64_t *err_len
) {
    if (err_len != NULL) {
        *err_len = 0;
    }
    if (err_out == NULL || err_cap == 0 || err_len == NULL) {
        return;
    }
    char code_buf[32];
    char msg[128];
    int n = snprintf(
        msg, sizeof(msg), "%s: %s", prefix, sm_tabs_ax_status(err, code_buf, sizeof(code_buf)));
    if (n <= 0) {
        return;
    }
    size_t len = (size_t)n;
    if (len >= sizeof(msg)) {
        len = sizeof(msg) - 1;
    }
    if (len > (size_t)err_cap) {
        len = (size_t)err_cap;
    }
    memcpy(err_out, msg, len);
    *err_len = (uint64_t)len;
}

static NSSet<NSString *> *sm_localized_move_tab_titles(void) {
    static dispatch_once_t once;
    static NSSet<NSString *> *titles = nil;
    dispatch_once(&once, ^{
        @autoreleasepool {
            NSMutableSet<NSString *> *loaded = [[NSMutableSet alloc] init];
            NSURL *url = [NSURL fileURLWithPath:kMenuCommandsPath isDirectory:NO];
            NSDictionary *table = [NSDictionary dictionaryWithContentsOfURL:url error:nil];
            if ([table isKindOfClass:[NSDictionary class]]) {
                for (id value in table.allValues) {
                    if (![value isKindOfClass:[NSDictionary class]]) {
                        continue;
                    }
                    id localized = [(NSDictionary *)value objectForKey:kEnglishPrimaryTitle];
                    if ([localized isKindOfClass:[NSString class]]) {
                        [loaded addObject:(NSString *)localized];
                    }
                }
            }
            titles = [loaded copy];
        }
    });
    return titles;
}

static bool sm_ascii_case_equal(NSString *a, NSString *b) {
    const char *sa = a.UTF8String;
    const char *sb = b.UTF8String;
    if (sa == NULL || sb == NULL) {
        return false;
    }
    size_t i = 0;
    while (sa[i] != '\0' && sb[i] != '\0') {
        unsigned char ca = (unsigned char)sa[i];
        unsigned char cb = (unsigned char)sb[i];
        if (ca >= 'A' && ca <= 'Z') {
            ca = (unsigned char)(ca - 'A' + 'a');
        }
        if (cb >= 'A' && cb <= 'Z') {
            cb = (unsigned char)(cb - 'A' + 'a');
        }
        if (ca != cb) {
            return false;
        }
        i++;
    }
    return sa[i] == sb[i];
}

static SmTabItemMatch sm_classify_menu_item(
    NSString *identifier,
    NSString *title,
    NSSet<NSString *> *localized
) {
    if (identifier != nil && [identifier isEqualToString:kMoveTabSelector]) {
        return SM_TAB_MATCH_SELECTOR;
    }
    if (title == nil) {
        return SM_TAB_MATCH_OTHER;
    }
    NSString *trimmed =
        [title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        return SM_TAB_MATCH_OTHER;
    }
    for (size_t i = 0; i < 3; i++) {
        if (sm_ascii_case_equal(kEnglishTitles[i], trimmed)) {
            return SM_TAB_MATCH_TITLE;
        }
    }
    if ([localized containsObject:trimmed]) {
        return SM_TAB_MATCH_TITLE;
    }
    return SM_TAB_MATCH_OTHER;
}

static CFArrayRef sm_tabs_copy_optional_array(
    AXUIElementRef element,
    CFStringRef attr,
    AXError *out_transient
) {
    *out_transient = kAXErrorSuccess;
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(element, attr, &err);
    if (raw == NULL) {
        if (sm_is_transient_ax_error(err)) {
            *out_transient = err;
        }
        return NULL;
    }
    if (CFGetTypeID(raw) != CFArrayGetTypeID()) {
        CFRelease(raw);
        return NULL;
    }
    return (CFArrayRef)raw;
}

static NSString *sm_tabs_copy_optional_string(
    AXUIElementRef element,
    CFStringRef attr,
    AXError *out_transient
) {
    *out_transient = kAXErrorSuccess;
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(element, attr, &err);
    if (raw == NULL) {
        if (sm_is_transient_ax_error(err)) {
            *out_transient = err;
        }
        return nil;
    }
    if (CFGetTypeID(raw) != CFStringGetTypeID()) {
        CFRelease(raw);
        return nil;
    }
    return (__bridge_transfer NSString *)(CFStringRef)raw;
}

/* Returns `kAXErrorSuccess` (with `*out_item` retained or `NULL`) or a fatal/transient AXError. */
static AXError sm_find_move_tab_item(AXUIElementRef application, AXUIElementRef *out_item) {
    *out_item = NULL;
    AXError err = kAXErrorSuccess;
    CFTypeRef bar_raw = sm_ax_copy_attr(application, CFSTR("AXMenuBar"), &err);
    if (bar_raw == NULL) {
        return err;
    }
    if (CFGetTypeID(bar_raw) != AXUIElementGetTypeID()) {
        CFRelease(bar_raw);
        return kAXErrorIllegalArgument;
    }
    AXUIElementRef bar = (AXUIElementRef)bar_raw;
    sm_ax_set_timeout(bar, SM_AX_TIMEOUT_DEFAULT_SEC);

    CFTypeRef bar_items_raw = sm_ax_copy_attr(bar, CFSTR("AXChildren"), &err);
    CFRelease(bar);
    if (bar_items_raw == NULL) {
        return err;
    }
    if (CFGetTypeID(bar_items_raw) != CFArrayGetTypeID()) {
        CFRelease(bar_items_raw);
        return kAXErrorIllegalArgument;
    }
    CFArrayRef bar_items = (CFArrayRef)bar_items_raw;

    NSSet<NSString *> *localized = sm_localized_move_tab_titles();
    AXUIElementRef by_title = NULL;
    AXError result_err = kAXErrorSuccess;
    CFIndex bar_count = CFArrayGetCount(bar_items);
    int visited = 0;

    for (CFIndex bi = bar_count - 1; bi >= 0 && visited < SM_TRAILING_MENUS; bi--) {
        const void *bi_raw = CFArrayGetValueAtIndex(bar_items, bi);
        if (bi_raw == NULL || CFGetTypeID((CFTypeRef)bi_raw) != AXUIElementGetTypeID()) {
            continue;
        }
        visited++;
        AXUIElementRef bar_item = (AXUIElementRef)bi_raw;
        sm_ax_set_timeout(bar_item, SM_AX_TIMEOUT_DEFAULT_SEC);

        AXError transient = kAXErrorSuccess;
        CFArrayRef menus = sm_tabs_copy_optional_array(bar_item, CFSTR("AXChildren"), &transient);
        if (transient != kAXErrorSuccess) {
            result_err = transient;
            goto done;
        }
        if (menus == NULL) {
            continue;
        }

        CFIndex menu_count = CFArrayGetCount(menus);
        for (CFIndex mi = 0; mi < menu_count; mi++) {
            const void *m_raw = CFArrayGetValueAtIndex(menus, mi);
            if (m_raw == NULL || CFGetTypeID((CFTypeRef)m_raw) != AXUIElementGetTypeID()) {
                continue;
            }
            AXUIElementRef menu = (AXUIElementRef)m_raw;
            sm_ax_set_timeout(menu, SM_AX_TIMEOUT_DEFAULT_SEC);

            CFArrayRef items = sm_tabs_copy_optional_array(menu, CFSTR("AXChildren"), &transient);
            if (transient != kAXErrorSuccess) {
                CFRelease(menus);
                result_err = transient;
                goto done;
            }
            if (items == NULL) {
                continue;
            }

            CFIndex item_count = CFArrayGetCount(items);
            for (CFIndex ii = 0; ii < item_count; ii++) {
                const void *it_raw = CFArrayGetValueAtIndex(items, ii);
                if (it_raw == NULL || CFGetTypeID((CFTypeRef)it_raw) != AXUIElementGetTypeID()) {
                    continue;
                }
                AXUIElementRef item = (AXUIElementRef)it_raw;
                sm_ax_set_timeout(item, SM_AX_TIMEOUT_DEFAULT_SEC);

                NSString *identifier =
                    sm_tabs_copy_optional_string(item, CFSTR("AXIdentifier"), &transient);
                if (transient != kAXErrorSuccess) {
                    CFRelease(items);
                    CFRelease(menus);
                    result_err = transient;
                    goto done;
                }
                NSString *title = nil;
                if (by_title == NULL) {
                    title = sm_tabs_copy_optional_string(item, CFSTR("AXTitle"), &transient);
                    if (transient != kAXErrorSuccess) {
                        CFRelease(items);
                        CFRelease(menus);
                        result_err = transient;
                        goto done;
                    }
                }
                SmTabItemMatch match = sm_classify_menu_item(identifier, title, localized);
                if (match == SM_TAB_MATCH_SELECTOR) {
                    if (by_title != NULL) {
                        CFRelease(by_title);
                        by_title = NULL;
                    }
                    *out_item = (AXUIElementRef)CFRetain(item);
                    CFRelease(items);
                    CFRelease(menus);
                    CFRelease(bar_items);
                    return kAXErrorSuccess;
                }
                if (match == SM_TAB_MATCH_TITLE && by_title == NULL) {
                    by_title = (AXUIElementRef)CFRetain(item);
                }
            }
            CFRelease(items);
        }
        CFRelease(menus);
    }

done:
    CFRelease(bar_items);
    if (result_err != kAXErrorSuccess) {
        if (by_title != NULL) {
            CFRelease(by_title);
        }
        return result_err;
    }
    *out_item = by_title;
    return kAXErrorSuccess;
}

uint8_t spaceman_mac_window_has_multiple_tabs(const SmWindowId *window) {
    if (window == NULL || window->pid <= 0) {
        return 0u;
    }
    @autoreleasepool {
        AXUIElementRef application = sm_ax_create_app(window->pid, SM_AX_TIMEOUT_DEFAULT_SEC);
        if (application == NULL) {
            return 0u;
        }
        AXUIElementRef item = NULL;
        AXError err = sm_find_move_tab_item(application, &item);
        CFRelease(application);
        if (err != kAXErrorSuccess || item == NULL) {
            return 0u;
        }
        AXError enabled_err = kAXErrorSuccess;
        CFTypeRef raw = sm_ax_copy_attr(item, CFSTR("AXEnabled"), &enabled_err);
        CFRelease(item);
        if (raw == NULL) {
            return 0u;
        }
        bool enabled = CFGetTypeID(raw) == CFBooleanGetTypeID()
            && CFBooleanGetValue((CFBooleanRef)raw) != 0;
        CFRelease(raw);
        return enabled ? 1u : 0u;
    }
}

int32_t spaceman_mac_detach_tab(
    const SmWindowId *window,
    uint8_t *err_out,
    uint64_t err_cap,
    uint64_t *err_len
) {
    if (err_len != NULL) {
        *err_len = 0;
    }
    if (window == NULL || window->pid <= 0) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        AXUIElementRef application = sm_ax_create_app(window->pid, SM_AX_TIMEOUT_DEFAULT_SEC);
        if (application == NULL) {
            sm_tabs_write_message("AXMenuBar", kAXErrorFailure, err_out, err_cap, err_len);
            return SM_ERR_FAILED;
        }
        AXUIElementRef item = NULL;
        AXError err = sm_find_move_tab_item(application, &item);
        CFRelease(application);
        if (err != kAXErrorSuccess) {
            sm_tabs_write_message("AXMenuBar", err, err_out, err_cap, err_len);
            return err == kAXErrorAPIDisabled ? SM_ERR_PERMISSION : SM_ERR_UNAVAILABLE;
        }
        if (item == NULL) {
            return SM_TAB_SINGLE_OR_UNSUPPORTED;
        }

        AXError enabled_err = kAXErrorSuccess;
        CFTypeRef raw = sm_ax_copy_attr(item, CFSTR("AXEnabled"), &enabled_err);
        if (raw != NULL) {
            if (CFGetTypeID(raw) != CFBooleanGetTypeID()) {
                CFRelease(raw);
                CFRelease(item);
                sm_tabs_write_message(
                    "AXEnabled", kAXErrorIllegalArgument, err_out, err_cap, err_len);
                return SM_ERR_FAILED;
            }
            bool enabled = CFBooleanGetValue((CFBooleanRef)raw) != 0;
            CFRelease(raw);
            if (!enabled) {
                CFRelease(item);
                return SM_TAB_SINGLE_OR_UNSUPPORTED;
            }
        } else if (enabled_err != kAXErrorNoValue && enabled_err != kAXErrorAttributeUnsupported) {
            CFRelease(item);
            sm_tabs_write_message("AXEnabled", enabled_err, err_out, err_cap, err_len);
            return enabled_err == kAXErrorAPIDisabled ? SM_ERR_PERMISSION : SM_ERR_UNAVAILABLE;
        }

        AXError press_err = AXUIElementPerformAction(item, CFSTR("AXPress"));
        CFRelease(item);
        if (press_err == kAXErrorSuccess) {
            return SM_TAB_DETACHED;
        }
        sm_tabs_write_message("AXPress", press_err, err_out, err_cap, err_len);
        return press_err == kAXErrorAPIDisabled ? SM_ERR_PERMISSION : SM_ERR_FAILED;
    }
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hooks (`tabs.m`)                                         */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_tabs_classify(const uint8_t *payload, uint64_t payload_len) {
    if (payload_len > 0 && payload == NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        SmReader r;
        sm_reader_init(&r, payload, (size_t)payload_len);
        bool ok = true;
        NSString *identifier = sm_read_opt_nsstring_ok(&r, &ok);
        NSString *title = sm_read_opt_nsstring_ok(&r, &ok);
        uint8_t use_system = 0;
        uint32_t extra_count = 0;
        if (!ok
            || !sm_read_u8(&r, &use_system)
            || use_system > 1u
            || !sm_read_u32(&r, &extra_count)
            || extra_count > 256u) {
            return SM_ERR_INVALID;
        }
        NSMutableSet<NSString *> *localized = [[NSMutableSet alloc] init];
        if (use_system != 0) {
            [localized unionSet:sm_localized_move_tab_titles()];
        }
        for (uint32_t i = 0; i < extra_count; i++) {
            NSString *entry = sm_read_nsstring_ok(&r, &ok);
            if (!ok) {
                return SM_ERR_INVALID;
            }
            [localized addObject:entry];
        }
        if (sm_reader_remaining(&r) != 0) {
            return SM_ERR_INVALID;
        }
        return (int32_t)sm_classify_menu_item(identifier, title, localized);
    }
}

SM_TEST_HOOK uint32_t spaceman_mac_test_tabs_loctable_count(uint8_t *out_has_english) {
    @autoreleasepool {
        NSSet<NSString *> *titles = sm_localized_move_tab_titles();
        if (out_has_english != NULL) {
            *out_has_english = [titles containsObject:kEnglishPrimaryTitle] ? 1u : 0u;
        }
        return (uint32_t)titles.count;
    }
}

SM_TEST_HOOK uint8_t spaceman_mac_test_tabs_transient_mask(void) {
    uint8_t mask = 0u;
    if (sm_is_transient_ax_error(kAXErrorCannotComplete)) {
        mask |= (1u << 0);
    }
    if (sm_is_transient_ax_error(kAXErrorAPIDisabled)) {
        mask |= (1u << 1);
    }
    if (sm_is_transient_ax_error(kAXErrorNoValue)) {
        mask |= (1u << 2);
    }
    if (sm_is_transient_ax_error(kAXErrorAttributeUnsupported)) {
        mask |= (1u << 3);
    }
    if (sm_is_transient_ax_error(kAXErrorFailure)) {
        mask |= (1u << 4);
    }
    if (sm_is_transient_ax_error(kAXErrorInvalidUIElement)) {
        mask |= (1u << 5);
    }
    return mask;
}
