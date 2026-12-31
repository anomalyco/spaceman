#import <AppKit/AppKit.h>
#include <math.h>
#include <stdbool.h>

/* Reads `event.allTouches`, skipping `NSEventTypeDirectTouch` and catching AppKit's assertion if a
 * converted gesture `CGEvent` maps to an `NSEventType` without touches (#1072). Returns a +1
 * retained `NSSet<NSTouch *>` (or NULL on nil, `NSEventTypeDirectTouch`, or exception).
 * `touches` is assigned only after `allTouches` returns, and nothing after it can throw, so an
 * unwind leaks no ARC-managed local under `-fobjc-arc` without `-fobjc-arc-exceptions`. */
const void *spaceman_swipe_event_all_touches(
    const void *event_ptr,
    bool *out_ok,
    bool *out_threw
) {
    if (out_ok != NULL) {
        *out_ok = false;
    }
    if (event_ptr == NULL) {
        return NULL;
    }
    NSEvent *event = (__bridge NSEvent *)event_ptr;
    if (event.type == NSEventTypeDirectTouch) {
        return NULL;
    }
    @try {
        NSSet<NSTouch *> *touches = event.allTouches;
        if (out_ok != NULL) {
            *out_ok = true;
        }
        return touches != nil ? CFBridgingRetain(touches) : NULL;
    } @catch (NSException *exception) {
        (void)exception;
        if (out_threw != NULL) {
            *out_threw = true;
        }
        return NULL;
    }
}

/* Reads `touch.normalizedPosition` and rejects non-finite coordinates. AppKit asserts on an
 * internal coordinate-space flag rather than `touch.type`, so an `NSTouchTypeIndirect` touch (for
 * example over Universal Control) can still raise `NSInternalInconsistencyException` (#1072).
 * Keep zero ARC-managed locals inside `@try`. */
bool spaceman_swipe_touch_normalized_position(
    const void *touch_ptr,
    double *out_x,
    double *out_y,
    bool *out_threw
) {
    if (touch_ptr == NULL || out_x == NULL || out_y == NULL) {
        return false;
    }
    NSTouch *touch = (__bridge NSTouch *)touch_ptr;
    @try {
        NSPoint pos = touch.normalizedPosition;
        double x = (double)pos.x;
        double y = (double)pos.y;
        if (!isfinite(x) || !isfinite(y)) {
            return false;
        }
        *out_x = x;
        *out_y = y;
        return true;
    } @catch (NSException *exception) {
        (void)exception;
        if (out_threw != NULL) {
            *out_threw = true;
        }
        return false;
    }
}
