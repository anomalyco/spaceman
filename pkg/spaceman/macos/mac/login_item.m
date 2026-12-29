/* Launch-at-login bridge over `SMAppService.mainAppService` (matches oracle
 * `src/login_item.rs`).
 *
 * Compiled with `-std=gnu11 -fobjc-arc -O2 -Wall -Wextra -Werror`.
 */
#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#import "internal.h"
#include "spaceman_mac_test.h"
#import <ServiceManagement/ServiceManagement.h>

static void sm_login_write_message(
    const char *msg, uint8_t *err_out, uint64_t err_cap, uint64_t *err_len
) {
    if (err_len != NULL) {
        *err_len = 0;
    }
    if (msg == NULL || err_out == NULL || err_cap == 0) {
        return;
    }
    size_t len = strlen(msg);
    if ((uint64_t)len > err_cap) {
        len = (size_t)err_cap;
        /* Back up to a valid UTF-8 character boundary. */
        while (len > 0 && (((uint8_t)msg[len] & 0xC0u) == 0x80u)) {
            len -= 1u;
        }
    }
    if (len > 0) {
        memcpy(err_out, msg, len);
    }
    if (err_len != NULL) {
        *err_len = (uint64_t)len;
    }
}

static void sm_login_write_nserror(
    NSError *err, uint8_t *err_out, uint64_t err_cap, uint64_t *err_len
) {
    const char *msg = err.localizedDescription.UTF8String;
    if (msg == NULL || msg[0] == '\0') {
        msg = err.description.UTF8String;
    }
    if (msg == NULL || msg[0] == '\0') {
        msg = "could not update login item";
    }
    sm_login_write_message(msg, err_out, err_cap, err_len);
}

static int32_t sm_login_status_raw(
    uint8_t *err_out, uint64_t err_cap, uint64_t *err_len
) {
    SMAppServiceStatus status = [SMAppService mainAppService].status;
    switch (status) {
        case SMAppServiceStatusNotRegistered:
        case SMAppServiceStatusNotFound:
            return (int32_t)SM_LOGIN_DISABLED;
        case SMAppServiceStatusEnabled:
            return (int32_t)SM_LOGIN_ENABLED;
        case SMAppServiceStatusRequiresApproval:
            return (int32_t)SM_LOGIN_REQUIRES_APPROVAL;
        default:
            sm_login_write_message(
                "macOS returned an unknown login item status",
                err_out, err_cap, err_len
            );
            return SM_ERR_FAILED;
    }
}

int32_t spaceman_mac_login_item_status(void) {
    @autoreleasepool {
        return sm_login_status_raw(NULL, 0, NULL);
    }
}

typedef enum SmLoginAction {
    SM_LOGIN_ACT_NOOP = 0,
    SM_LOGIN_ACT_REGISTER = 1,
    SM_LOGIN_ACT_UNREGISTER = 2,
    SM_LOGIN_ACT_OPEN_SETTINGS = 3,
} SmLoginAction;

static int32_t sm_login_action_for(uint8_t op, int32_t current) {
    switch (op) {
        case SM_LOGIN_OP_TOGGLE:
            if (current == (int32_t)SM_LOGIN_DISABLED) {
                return SM_LOGIN_ACT_REGISTER;
            }
            if (current == (int32_t)SM_LOGIN_ENABLED) {
                return SM_LOGIN_ACT_UNREGISTER;
            }
            return SM_LOGIN_ACT_OPEN_SETTINGS;
        case SM_LOGIN_OP_ENABLE:
            return (current == (int32_t)SM_LOGIN_DISABLED)
                ? SM_LOGIN_ACT_REGISTER
                : SM_LOGIN_ACT_NOOP;
        case SM_LOGIN_OP_DISABLE:
            return (current == (int32_t)SM_LOGIN_ENABLED
                    || current == (int32_t)SM_LOGIN_REQUIRES_APPROVAL)
                ? SM_LOGIN_ACT_UNREGISTER
                : SM_LOGIN_ACT_NOOP;
        default:
            return SM_ERR_INVALID;
    }
}

int32_t spaceman_mac_login_item_set(
    uint8_t op,
    uint8_t *err_out, uint64_t err_cap, uint64_t *err_len
) {
    if (err_len != NULL) {
        *err_len = 0;
    }
    @autoreleasepool {
        if (op == SM_LOGIN_OP_OPEN_SETTINGS) {
            [SMAppService openSystemSettingsLoginItems];
            return sm_login_status_raw(err_out, err_cap, err_len);
        }

        int32_t current = sm_login_status_raw(err_out, err_cap, err_len);
        if (current < 0) {
            return current;
        }

        int32_t action = sm_login_action_for(op, current);
        if (action < 0) {
            sm_login_write_message(
                "unknown login item operation", err_out, err_cap, err_len
            );
            return action;
        }

        if (action == (int32_t)SM_LOGIN_ACT_NOOP) {
            return current;
        }
        if (action == (int32_t)SM_LOGIN_ACT_OPEN_SETTINGS) {
            [SMAppService openSystemSettingsLoginItems];
            return current;
        }

        SMAppService *service = [SMAppService mainAppService];
        NSError *err = nil;
        BOOL ok = (action == (int32_t)SM_LOGIN_ACT_REGISTER)
            ? [service registerAndReturnError:&err]
            : [service unregisterAndReturnError:&err];
        if (!ok) {
            sm_login_write_nserror(err, err_out, err_cap, err_len);
            return SM_ERR_FAILED;
        }
        return sm_login_status_raw(err_out, err_cap, err_len);
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_login_action(uint8_t op, int32_t current_status) {
    if (current_status < (int32_t)SM_LOGIN_DISABLED
        || current_status > (int32_t)SM_LOGIN_REQUIRES_APPROVAL) {
        return SM_ERR_INVALID;
    }
    return sm_login_action_for(op, current_status);
}
