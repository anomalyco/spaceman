/* Private shared declarations for `apply.m` and `apply/`.
 *
 * All promoted cross-file helpers carry the `sm_apply_` prefix and hidden
 * visibility so they are never exported from the binary.
 */
#pragma once

#include "internal.h"

#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

/* `apply.m` */
__attribute__((visibility("hidden")))
extern SmAppId sm_apply_win_app(SmWindowId id);
__attribute__((visibility("hidden")))
extern SmApplyResult sm_apply_make_result(
    SmWindowId window,
    SmRect target,
    bool has_actual,
    SmRect actual,
    uint32_t outcome
);

/* `apply/cache.m` */
__attribute__((visibility("hidden")))
extern bool sm_apply_animation_guard_begin(
    SmAppId app,
    AXUIElementRef app_element,
    bool *out_unanswered
);
__attribute__((visibility("hidden")))
extern void sm_apply_animation_guard_end(AXUIElementRef app_element, bool restore);
__attribute__((visibility("hidden")))
extern bool sm_apply_is_app_ax_blocked_checked(
    const SmAppId *app,
    bool trusted,
    bool check_incarnation
);

/* `apply/frames.m` */
__attribute__((visibility("hidden")))
extern SmApplyResult sm_apply_element(
    SmWindowId id,
    AXUIElementRef window,
    SmRect target,
    SmRect output,
    int32_t tolerance,
    bool *out_unanswered
);
