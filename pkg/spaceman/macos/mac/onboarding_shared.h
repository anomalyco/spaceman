/* Shared declarations for the native Setup Tour window (`onboarding.m` + `onboarding_stage.m`).
 *
 * Reuses the matte graphite palette, continuous-corner shapes, typography, SF Symbols,
 * buttons, keycaps, and bundle-icon helpers from `settings/shared.h` (`settings/theme.m`
 * and `settings/controls.m`) so Onboarding and Settings share one visual system.
 *
 * Privacy invariant: zero observed window titles, `AXDocument` paths, or `window-memory.json`
 * entries ever enter any `SmOnboarding*` model or wire payload.
 */
#pragma once

#include "settings/shared.h"

/* `SM_WIRE_ONBOARDING` (kind 17) operation tags. */
#ifndef SM_ONBOARDING_OP_OPEN
#define SM_ONBOARDING_OP_OPEN      0u
#define SM_ONBOARDING_OP_UPDATE    1u
#define SM_ONBOARDING_OP_CLOSE     2u
#define SM_ONBOARDING_OP_CONFLICTS 3u
#endif

/* Steps. */
#define SM_ONBOARDING_STEP_WELCOME 0u
#define SM_ONBOARDING_STEP_SETUP   1u
#define SM_ONBOARDING_STEP_ARRANGE 2u
#define SM_ONBOARDING_STEP_TRY_IT  3u

/* Transition direction. */
#define SM_ONBOARDING_DIR_NONE     0u
#define SM_ONBOARDING_DIR_FORWARD  1u
#define SM_ONBOARDING_DIR_BACKWARD 2u

/* Accessibility permission control state. */
#define SM_ONBOARDING_PERM_MISSING 0u
#define SM_ONBOARDING_PERM_WAITING 1u
#define SM_ONBOARDING_PERM_GRANTED 2u

/* `flags0` and `flags1` bitmasks. */
#define SM_ONBOARDING_F0_REDUCE_MOTION      (1u << 0)
#define SM_ONBOARDING_F0_READY              (1u << 1)
#define SM_ONBOARDING_F0_TILING             (1u << 2)
#define SM_ONBOARDING_F0_CAN_GO_BACK        (1u << 3)
#define SM_ONBOARDING_F0_MANUAL             (1u << 4)
#define SM_ONBOARDING_F0_LAUNCH_AT_LOGIN    (1u << 5)
#define SM_ONBOARDING_F0_FLOAT_WINDOW       (1u << 6)
#define SM_ONBOARDING_F0_NOTHING_TO_ARRANGE (1u << 7)

#define SM_ONBOARDING_F1_SHOW_MODIFIER_PICKER (1u << 0)
#define SM_ONBOARDING_F1_ALL                  (SM_ONBOARDING_F1_SHOW_MODIFIER_PICKER)

/* Conflict kinds & probe-reply flags (shared with `spaceman_mac_onboarding_resolve_conflict`). */
#ifndef SM_ONBOARDING_CONFLICT_STAGE_MANAGER
#define SM_ONBOARDING_CONFLICT_STAGE_MANAGER  0u
#define SM_ONBOARDING_CONFLICT_EDGE_TILING    1u
#define SM_ONBOARDING_CONFLICT_WINDOW_MANAGER 2u
#endif

#define SM_ONBOARDING_CONFLICT_FLAG_STAGE_MANAGER (1u << 0)
#define SM_ONBOARDING_CONFLICT_FLAG_EDGE_TILING   (1u << 1)

/* Sound cues (shared with `spaceman_mac_onboarding_play_sound`). */
#ifndef SM_ONBOARDING_SOUND_NONE
#define SM_ONBOARDING_SOUND_NONE  0u
#define SM_ONBOARDING_SOUND_TICK  1u
#define SM_ONBOARDING_SOUND_CHIME 2u
#endif

/* Arrange screen tags. */
#define SM_ONBOARDING_SCREEN_MAIN      0u
#define SM_ONBOARDING_SCREEN_SECONDARY 1u

/* Try-it demo modes and prompt kinds. */
#define SM_ONBOARDING_DEMO_TILED      0u
#define SM_ONBOARDING_DEMO_FLOATED    1u
#define SM_ONBOARDING_DEMO_FULLSCREEN 2u

#define SM_ONBOARDING_PROMPT_LESSON         0u
#define SM_ONBOARDING_PROMPT_LESSON_LEARNED 1u
#define SM_ONBOARDING_PROMPT_READY          2u

/* Strict wire count caps. */
#define SM_ONBOARDING_MAX_CONFLICTS  16u
#define SM_ONBOARDING_MAX_WORKSPACES 16u
#define SM_ONBOARDING_MAX_TILES      32u
#define SM_ONBOARDING_MAX_FLOATING   32u
#define SM_ONBOARDING_MAX_KEYCAPS    8u
#define SM_ONBOARDING_MAX_LESSONS    12u

/* `SM_EVENT_ONBOARDING_ACTION` (kind 9) command tags. */
#define SM_ONBOARDING_ACTION_CLOSED                 1u
#define SM_ONBOARDING_ACTION_DISMISS                2u
#define SM_ONBOARDING_ACTION_CONTINUE               3u
#define SM_ONBOARDING_ACTION_BACK                   4u
#define SM_ONBOARDING_ACTION_SKIP                   5u
#define SM_ONBOARDING_ACTION_UNDO                   6u
#define SM_ONBOARDING_ACTION_GRANT_ACCESSIBILITY    7u
#define SM_ONBOARDING_ACTION_TOGGLE_LAUNCH_AT_LOGIN 8u
#define SM_ONBOARDING_ACTION_RESOLVE_CONFLICT       9u
#define SM_ONBOARDING_ACTION_CYCLE_TILE             10u
#define SM_ONBOARDING_ACTION_MOVE_TILE              11u
#define SM_ONBOARDING_ACTION_SET_FLOATING           12u
#define SM_ONBOARDING_ACTION_SET_SHORTCUT_MODIFIER  13u
#define SM_ONBOARDING_ACTION_KEY_PRESSED            14u
#define SM_ONBOARDING_ACTION_MODIFIERS_CHANGED      15u

/* Try-it miniature desktop geometry (points, matches oracle `stage.rs`). */
#define SM_OB_STAGE_W        464.0
#define SM_OB_STAGE_H        290.0
#define SM_OB_STAGE_BEZEL    6.0
#define SM_OB_STAGE_RADIUS   16.0
#define SM_OB_SCREEN_W       (SM_OB_STAGE_W - 2.0 * SM_OB_STAGE_BEZEL)
#define SM_OB_SCREEN_H       (SM_OB_STAGE_H - 2.0 * SM_OB_STAGE_BEZEL)
#define SM_OB_SCREEN_RADIUS  (SM_OB_STAGE_RADIUS - SM_OB_STAGE_BEZEL)

typedef struct SmOnboardingDemoDesk {
    uint8_t mode;  /* SM_ONBOARDING_DEMO_* */
    uint8_t focus; /* 0 or 1 */
} SmOnboardingDemoDesk;

typedef struct SmOnboardingStagePose {
    /* Continuous workspace index in [0, 1] for smooth slide (snapped in preview/Reduce Motion). */
    CGFloat workspace_pos;
    /* Discrete active workspace (0 or 1) for the menu bar and HUD focus. */
    uint8_t workspace;
    SmOnboardingDemoDesk desks[2];
    /* Interpolated screen-local window rects (2 workspaces x 2 slots) and lift/behind blends. */
    NSRect rects[2][2];
    CGFloat lift[2][2];
    CGFloat behind[2][2];
    BOOL reduce_motion;
} SmOnboardingStagePose;

/* Computes the resting screen-local pose for `workspace` and `desks`. */
void sm_onboarding_stage_target(
    uint8_t workspace, const SmOnboardingDemoDesk desks[2], BOOL reduce_motion,
    SmOnboardingStagePose *out
);

/* Draws the 464x290 miniature desktop stage anchored at `origin` in a flipped CGContext. */
void sm_onboarding_draw_stage(
    CGContextRef ctx, NSPoint origin, const SmOnboardingStagePose *pose,
    SmSettingsPalette pal, CGFloat shadow_scale
);