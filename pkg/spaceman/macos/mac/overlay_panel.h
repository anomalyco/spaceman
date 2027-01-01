/* Shared non-activating `NSPanel` factory, closed-form critically-damped spring,
 * `CADisplayLink` driver, 120 Hz per-region hit-test tracker, and 250 ms
 * display-disconnect watcher for `hud.m`, `window_overlay.m`, and `drag_overlay.m`.
 *
 * Collection behavior is `0x40151`:
 *   CanJoinAllSpaces | Stationary | IgnoresCycle | FullScreenAuxiliary | CanJoinAllApplications
 * Never set `NSWindowCollectionBehaviorMoveToActiveSpace`.
 *
 * Screen-sized panels (`window_overlay`, `drag_overlay`) MUST be released (ordered out,
 * closed, and nilled) once hidden so macOS 27 Mission Control thumbnails stay populated.
 */
#pragma once

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __OBJC__
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#endif

#define SM_OVERLAY_COLLECTION_BEHAVIOR 0x40151UL
#define SM_OVERLAY_POOL                8u
#define SM_OVERLAY_REVEAL_FADE         0.033
#define SM_OVERLAY_DISCONNECT_POLL     0.25
#define SM_OVERLAY_EPS_POS             0.01
#define SM_OVERLAY_EPS_UNIT            0.0005

/* Closed-form critically-damped spring (mass = 1, zeta = 1, omega = 2*pi/duration).
 * Matches Rune `Spring(duration, bounce = 0)` and preserves `(value, velocity)` on retarget. */
typedef struct SmSpring {
    double value;
    double velocity;
    double target;
    double duration;
    bool initialized;
} SmSpring;

static inline void sm_spring_snap(SmSpring *s, double value, double duration) {
    double v = isfinite(value) ? value : 0.0;
    s->value = v;
    s->velocity = 0.0;
    s->target = v;
    s->duration = (isfinite(duration) && duration > 0.001) ? duration : 0.001;
    s->initialized = true;
}

static inline void sm_spring_settle(SmSpring *s) {
    if (s->initialized) {
        double v = isfinite(s->target) ? s->target : 0.0;
        s->value = v;
        s->target = v;
        s->velocity = 0.0;
    }
}

static inline void sm_spring_set_target(SmSpring *s, double target, double duration, bool instant) {
    if (!isfinite(target)) {
        target = (s->initialized && isfinite(s->target)) ? s->target : 0.0;
    }
    if (!s->initialized || instant || !isfinite(duration) || duration <= 0.001) {
        sm_spring_snap(s, target, duration);
        return;
    }
    s->target = target;
    s->duration = duration;
}

/* Advances the spring by `dt` seconds. Returns `true` if still moving beyond `epsilon`. */
static inline bool sm_spring_step(SmSpring *s, double dt, double epsilon) {
    if (!s->initialized) {
        return false;
    }
    if (!isfinite(s->value) || !isfinite(s->velocity) || !isfinite(s->target) || !isfinite(s->duration)) {
        sm_spring_settle(s);
        return false;
    }
    if (!isfinite(epsilon) || epsilon < 0.0) {
        epsilon = 0.0;
    }
    if (!isfinite(dt) || dt <= 0.0) {
        return fabs(s->value - s->target) > epsilon || fabs(s->velocity) > epsilon;
    }
    if (dt > 0.1) {
        dt = 0.1;
    }
    double omega = (2.0 * M_PI) / (s->duration > 0.001 ? s->duration : 0.001);
    double c1 = s->value - s->target;
    double c2 = s->velocity + omega * c1;
    double decay = exp(-omega * dt);
    double next_val = s->target + (c1 + c2 * dt) * decay;
    double next_vel = (c2 - omega * (c1 + c2 * dt)) * decay;
    if (!isfinite(next_val) || !isfinite(next_vel)
        || (fabs(next_val - s->target) <= epsilon && fabs(next_vel) <= epsilon * omega)) {
        s->value = s->target;
        s->velocity = 0.0;
        return false;
    }
    s->value = next_val;
    s->velocity = next_vel;
    return true;
}

#ifdef __OBJC__

/* Converts an AppKit bottom-up screen point into a flipped panel-local view point. */
static inline NSPoint sm_overlay_view_point_from_screen(NSRect panel_frame, NSPoint screen_point) {
    return NSMakePoint(
        screen_point.x - panel_frame.origin.x,
        panel_frame.size.height - (screen_point.y - panel_frame.origin.y)
    );
}

/* Converts a flipped panel-local view rect into an AppKit bottom-up screen rect. */
static inline NSRect sm_overlay_screen_rect_from_view(NSRect panel_frame, CGRect view_rect) {
    return NSMakeRect(
        panel_frame.origin.x + view_rect.origin.x,
        panel_frame.origin.y + panel_frame.size.height - CGRectGetMaxY(view_rect),
        view_rect.size.width,
        view_rect.size.height
    );
}

/* Half-open containment for AppKit bottom-up screen rects matching top-down CG `[x, x+w) x [y, y+h)`,
 * so the topmost scanline (`y == maxY`, CG `y == 0`) is included. */
static inline BOOL sm_overlay_screen_contains_point(NSRect frame, NSPoint point) {
    return point.x >= NSMinX(frame) && point.x < NSMaxX(frame)
        && point.y > NSMinY(frame) && point.y <= NSMaxY(frame);
}

/* Creates a borderless, non-activating, transparent `NSPanel` at `level` with
 * `SM_OVERLAY_COLLECTION_BEHAVIOR` and `ignoresMouseEvents = YES`. */
NSPanel *sm_overlay_panel_create(NSString *title, NSRect frame, NSWindowLevel level);

/* Orders out and closes a panel so its backing store is released (macOS 27 MC fix). */
void sm_overlay_panel_release(NSPanel * __strong *panel_slot);

/* Returns `NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion`. */
bool sm_overlay_reduce_motion(void);

/* Returns `1.0 / MAX(1.0, screen.backingScaleFactor)`. */
CGFloat sm_overlay_hairline(NSScreen *screen);

/* Returns YES when `appearance` resolves to Dark Aqua (or when `appearance` / match is nil). */
BOOL sm_appearance_is_dark(NSAppearance *appearance);

/* Shared `CALayer.actions` dictionary suppressing implicit animations for overlay layers. */
NSDictionary<NSString *, id<CAAction>> *sm_overlay_no_actions(void);

/* Starts or stops a repeating `SM_OVERLAY_DISCONNECT_POLL` timer on `NSRunLoopCommonModes`.
 * Retained solely for `hud.m`; other overlays use `sm_overlay_screen_watch_update` (#1007). */
void sm_overlay_disconnect_watch_update(NSTimer * __strong *timer_slot, BOOL active, void (^on_check)(void));

/* Registers or removes an `NSApplicationDidChangeScreenParametersNotification` observer on
 * `[NSOperationQueue mainQueue]`, invalidating the display UUID cache before invoking `on_change`. */
void sm_overlay_screen_watch_update(id __strong *observer_slot, BOOL active, void (^on_change)(void));

/* Drives a per-screen `CADisplayLink` on `NSRunLoopCommonModes`, automatically paused
 * whenever `onTick(dt)` returns `NO` (all springs settled). */
@interface SmDisplayLinkDriver : NSObject
- (instancetype)initWithTick:(BOOL (^)(CFTimeInterval dt))onTick;
- (void)attachToScreen:(NSScreen *)screen;
- (void)start;
- (void)pause;
- (void)invalidate;
@end

/* 120 Hz `NSRunLoopCommonModes` tracker flipping `panel.ignoresMouseEvents` based on
 * whether `[NSEvent mouseLocation]` lies inside any registered screen-space hit rect
 * (or while `captured` is `YES` during an active mouse press). */
@interface SmHitRegionTracker : NSObject
- (instancetype)initWithPanel:(NSPanel *)panel
                     onSample:(void (^)(NSPoint screenPoint, BOOL inside))onSample;
- (void)setHitRects:(NSArray<NSValue *> *)screenRects;
- (void)setCaptured:(BOOL)captured;
- (void)setActive:(BOOL)active;
- (void)invalidate;
@end

#endif
