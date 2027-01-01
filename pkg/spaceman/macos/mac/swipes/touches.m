/* `CGEvent` scroll-wheel decoding and exception-safe AppKit `NSTouch` collection,
 * plus their hidden parity test hooks.
 */
#include "swipes/swipes_shared.h"
#include "spaceman_mac_test.h"

#include <objc/runtime.h>

__attribute__((visibility("hidden")))
SmScrollEvent sm_swp_scroll_event_from_cg(CGEventRef event) {
    bool is_cont = CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous) != 0;
    int64_t raw_phase = CGEventGetIntegerValueField(event, kCGScrollWheelEventScrollPhase);
    int64_t raw_mom = CGEventGetIntegerValueField(event, kCGScrollWheelEventMomentumPhase);
    uint32_t phase = (raw_phase >= 0 && raw_phase <= (int64_t)UINT32_MAX)
        ? (uint32_t)raw_phase
        : 0u;
    uint32_t momentum = (raw_mom >= 0 && raw_mom <= (int64_t)UINT32_MAX)
        ? (uint32_t)raw_mom
        : 0u;
    double dx = CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis2);
    double dy = CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis1);
    if (dx == 0.0 && dy == 0.0) {
        dx = CGEventGetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2);
        dy = CGEventGetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1);
    }
    return (SmScrollEvent){
        .is_continuous = is_cont,
        .phase = phase,
        .momentum = momentum,
        .delta_x = dx,
        .delta_y = dy,
    };
}

/* Reads `touch.normalizedPosition` and rejects non-finite coordinates.
 * AppKit's `-[NSTouch normalizedPosition]` asserts on an internal coordinate-space flag rather
 * than reading `touch.type` directly, so a touch reporting `NSTouchTypeIndirect` (for example
 * over Universal Control) can still raise `NSInternalInconsistencyException` (#1072). Keep zero
 * ARC-managed locals inside `@try` because `package.blood` compiles with `-fobjc-arc` without
 * `-fobjc-arc-exceptions`. */
static bool sm_swipe_read_normalized_position(NSTouch *touch, NSPoint *out_pos, bool *out_threw) {
    if (touch == nil || out_pos == NULL) {
        return false;
    }
    NSPoint pos = NSZeroPoint;
    @try {
        pos = touch.normalizedPosition;
    } @catch (NSException *exception) {
        (void)exception;
        if (out_threw != NULL) {
            *out_threw = true;
        }
        return false;
    }
    if (!isfinite((double)pos.x) || !isfinite((double)pos.y)) {
        return false;
    }
    *out_pos = pos;
    return true;
}

/* Reads `ns_event.allTouches`, skipping `NSEventTypeDirectTouch` and catching AppKit's assertion
 * if a converted gesture `CGEvent` maps to an `NSEventType` that does not carry touches. Sets
 * `*out_ok` to `false` when the caller should ignore the event without altering swipe state.
 * `touches` is declared outside `@try` (no ARC-managed locals or retained temporaries inside
 * `@try`, since `package.blood` compiles without `-fobjc-arc-exceptions`). */
__attribute__((visibility("hidden")))
NSSet<NSTouch *> *sm_swp_event_touches(
    NSEvent *ns_event,
    bool *out_ok,
    bool *out_threw
) {
    if (out_ok != NULL) {
        *out_ok = false;
    }
    if (ns_event == nil || ns_event.type == NSEventTypeDirectTouch) {
        return nil;
    }
    NSSet<NSTouch *> *touches = nil;
    @try {
        touches = ns_event.allTouches;
    } @catch (NSException *exception) {
        (void)exception;
        if (out_threw != NULL) {
            *out_threw = true;
        }
        return nil;
    }
    if (out_ok != NULL) {
        *out_ok = true;
    }
    return touches;
}

/* Collects indirect (trackpad) touches from `touches`. Skips non-indirect touches before reading
 * phase, position, or identity so they cannot raise `NSInternalInconsistencyException`, change
 * finger counts, or set `lifted` (#1072). Returns `false` when the set held only unsupported
 * touches so callers ignore the event instead of treating it as a finger lift; genuinely empty
 * sets still return `true` to preserve existing empty-frame handling. */
__attribute__((visibility("hidden")))
bool sm_swp_collect_touches(NSSet<NSTouch *> *touches, SmCollectedTouches *out) {
    if (out == NULL) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->identified = true;
    for (NSTouch *touch in touches) {
        if (touch.type != NSTouchTypeIndirect) {
            out->saw_unsupported = true;
            continue;
        }
        NSTouchPhase phase = touch.phase;
        if ((phase & (NSTouchPhaseEnded | NSTouchPhaseCancelled)) != 0) {
            out->lifted = true;
            out->saw_supported = true;
        } else if ((phase & NSTouchPhaseTouching) != 0) {
            if (out->count >= SM_TOUCH_MAX_CONTACTS) {
                out->saw_supported = true;
                continue;
            }
            NSPoint pos = NSZeroPoint;
            if (!sm_swipe_read_normalized_position(touch, &pos, &out->threw)) {
                out->saw_unsupported = true;
                continue;
            }
            out->saw_supported = true;
            if ((phase & NSTouchPhaseBegan) != 0) {
                out->began += 1u;
            }
            out->pts[out->count] = (SmTouchPt){ .x = (double)pos.x, .y = (double)pos.y };
            id<NSObject, NSCopying> identity = touch.identity;
            if (identity != nil && [(id)identity isKindOfClass:[NSObject class]]) {
                out->ids[out->count] = (uint64_t)[identity hash];
            } else {
                out->ids[out->count] = 0ull;
                out->identified = false;
            }
            out->count += 1u;
        } else {
            out->saw_supported = true;
        }
    }
    return !(out->saw_unsupported && !out->saw_supported);
}

SM_TEST_HOOK int32_t spaceman_mac_test_scroll_event_from_cg(
    uint8_t pixel_units,
    int32_t wheel1,
    int32_t wheel2,
    int64_t phase,
    int64_t momentum,
    uint32_t *out_meta,
    uint64_t out_meta_cap,
    double *out_dx,
    double *out_dy
) {
    if (out_meta == NULL || out_dx == NULL || out_dy == NULL) {
        return SM_ERR_INVALID;
    }
    if (out_meta_cap < 4u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    CGEventRef ev = (pixel_units != 0u)
        ? CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2u, wheel1, wheel2)
        : CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1u, wheel1);
    if (ev == NULL) {
        return SM_ERR_FAILED;
    }
    CGEventSetIntegerValueField(ev, kCGScrollWheelEventScrollPhase, phase);
    CGEventSetIntegerValueField(ev, kCGScrollWheelEventMomentumPhase, momentum);
    SmScrollEvent parsed = sm_swp_scroll_event_from_cg(ev);
    CFRelease(ev);

    bool consts_ok = SM_SCROLL_PHASE_BEGAN == (uint32_t)kCGScrollPhaseBegan
        && SM_SCROLL_PHASE_CHANGED == (uint32_t)kCGScrollPhaseChanged
        && SM_SCROLL_PHASE_ENDED == (uint32_t)kCGScrollPhaseEnded
        && SM_SCROLL_PHASE_CANCELLED == (uint32_t)kCGScrollPhaseCancelled
        && SM_SCROLL_PHASE_MAY_BEGIN == (uint32_t)kCGScrollPhaseMayBegin
        && SM_MOMENTUM_NONE == (uint32_t)kCGMomentumScrollPhaseNone
        && SM_MOMENTUM_BEGIN == (uint32_t)kCGMomentumScrollPhaseBegin
        && SM_MOMENTUM_CONTINUE == (uint32_t)kCGMomentumScrollPhaseContinue
        && SM_MOMENTUM_END == (uint32_t)kCGMomentumScrollPhaseEnd;
    out_meta[0] = parsed.is_continuous ? 1u : 0u;
    out_meta[1] = parsed.phase;
    out_meta[2] = parsed.momentum;
    out_meta[3] = consts_ok ? 1u : 0u;
    *out_dx = parsed.delta_x;
    *out_dy = parsed.delta_y;
    return SM_OK;
}

typedef struct {
    NSTouchType type;
    NSTouchPhase phase;
    NSPoint pos;
    uint64_t identity_num;
    bool has_identity;
    bool throw_on_pos;
    uint32_t *pos_calls;
} SmTestTouchSpec;

typedef struct {
    NSEventType type;
    uint32_t *all_touches_calls;
} SmTestEventSpec;

static const char kSmTestTouchSpecKey = 0;
static const char kSmTestEventSpecKey = 0;
static const char kSmTestEventSetKey = 0;

static SmTestTouchSpec sm_test_touch_spec(id obj) {
    SmTestTouchSpec spec;
    memset(&spec, 0, sizeof(spec));
    NSValue *val = objc_getAssociatedObject(obj, &kSmTestTouchSpecKey);
    if (val != nil) {
        [val getValue:&spec size:sizeof(spec)];
    }
    return spec;
}

static NSTouchType sm_test_touch_type(id self, SEL _cmd) {
    (void)_cmd;
    return sm_test_touch_spec(self).type;
}

static NSTouchPhase sm_test_touch_phase(id self, SEL _cmd) {
    (void)_cmd;
    return sm_test_touch_spec(self).phase;
}

static NSPoint sm_test_touch_normalized_position(id self, SEL _cmd) {
    (void)_cmd;
    SmTestTouchSpec spec = sm_test_touch_spec(self);
    if (spec.pos_calls != NULL) {
        *spec.pos_calls += 1u;
    }
    if (spec.throw_on_pos) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Cannot get normalizedPosition for this type of NSTouch"];
    }
    return spec.pos;
}

static id sm_test_touch_identity(id self, SEL _cmd) {
    (void)_cmd;
    SmTestTouchSpec spec = sm_test_touch_spec(self);
    return spec.has_identity ? @(spec.identity_num) : nil;
}

static NSEventType sm_test_event_type(id self, SEL _cmd) {
    (void)_cmd;
    SmTestEventSpec spec;
    memset(&spec, 0, sizeof(spec));
    NSValue *val = objc_getAssociatedObject(self, &kSmTestEventSpecKey);
    if (val != nil) {
        [val getValue:&spec size:sizeof(spec)];
    }
    return spec.type;
}

static NSSet *sm_test_event_all_touches(id self, SEL _cmd) {
    (void)_cmd;
    SmTestEventSpec spec;
    memset(&spec, 0, sizeof(spec));
    NSValue *val = objc_getAssociatedObject(self, &kSmTestEventSpecKey);
    if (val != nil) {
        [val getValue:&spec size:sizeof(spec)];
    }
    if (spec.all_touches_calls != NULL) {
        *spec.all_touches_calls += 1u;
    }
    NSSet *set = objc_getAssociatedObject(self, &kSmTestEventSetKey);
    return set != nil ? set : [NSSet set];
}

static NSTouch *sm_test_make_touch(Class cls, SmTestTouchSpec spec) {
    id obj = [[cls alloc] init];
    NSValue *val = [NSValue valueWithBytes:&spec objCType:@encode(SmTestTouchSpec)];
    objc_setAssociatedObject(obj, &kSmTestTouchSpecKey, val, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return (NSTouch *)obj;
}

static NSEvent *sm_test_make_event(Class cls, SmTestEventSpec spec, NSSet *touches) {
    id obj = [[cls alloc] init];
    NSValue *val = [NSValue valueWithBytes:&spec objCType:@encode(SmTestEventSpec)];
    objc_setAssociatedObject(obj, &kSmTestEventSpecKey, val, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (touches != nil) {
        objc_setAssociatedObject(obj, &kSmTestEventSetKey, touches, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return (NSEvent *)obj;
}

SM_TEST_HOOK int32_t spaceman_mac_test_swipe_collect_touches(void) {
    static Class touch_cls = Nil;
    static Class event_cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        touch_cls = objc_allocateClassPair([NSObject class], "SmTestFakeTouch", 0u);
        if (touch_cls != Nil) {
            class_addMethod(touch_cls, @selector(type), (IMP)sm_test_touch_type, "q@:");
            class_addMethod(touch_cls, @selector(phase), (IMP)sm_test_touch_phase, "Q@:");
            class_addMethod(
                touch_cls, @selector(normalizedPosition),
                (IMP)sm_test_touch_normalized_position, "{CGPoint=dd}@:"
            );
            class_addMethod(touch_cls, @selector(identity), (IMP)sm_test_touch_identity, "@@:");
            objc_registerClassPair(touch_cls);
        }
        event_cls = objc_allocateClassPair([NSObject class], "SmTestFakeEvent", 0u);
        if (event_cls != Nil) {
            class_addMethod(event_cls, @selector(type), (IMP)sm_test_event_type, "Q@:");
            class_addMethod(
                event_cls, @selector(allTouches), (IMP)sm_test_event_all_touches, "@@:"
            );
            objc_registerClassPair(event_cls);
        }
    });
    if (touch_cls == Nil || event_cls == Nil) {
        return 1;
    }

    @autoreleasepool {
        SmCollectedTouches out;

        /* 1. NULL output is rejected; empty set still returns true (preserves empty frames). */
        if (sm_swp_collect_touches([NSSet set], NULL)) {
            return 2;
        }
        if (!sm_swp_collect_touches([NSSet set], &out)
            || out.count != 0u || out.began != 0u || out.lifted || !out.identified
            || out.saw_supported || out.saw_unsupported || out.threw) {
            return 3;
        }

        /* 2. Direct-only Began touch is skipped without calling normalizedPosition. */
        uint32_t direct_calls = 0u;
        NSTouch *d_began = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeDirect,
            .phase = NSTouchPhaseBegan,
            .pos = NSMakePoint(0.5, 0.5),
            .identity_num = 1ull,
            .has_identity = true,
            .throw_on_pos = true,
            .pos_calls = &direct_calls,
        });
        if (sm_swp_collect_touches([NSSet setWithObject:d_began], &out)
            || direct_calls != 0u || out.count != 0u || out.began != 0u || out.lifted
            || out.saw_supported || !out.saw_unsupported || out.threw) {
            return 4;
        }

        /* 3. Direct-only Ended/Cancelled touches do not report a trackpad lift. */
        NSTouch *d_ended = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeDirect,
            .phase = NSTouchPhaseEnded,
            .throw_on_pos = true,
            .pos_calls = &direct_calls,
        });
        NSTouch *d_cancelled = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeDirect,
            .phase = NSTouchPhaseCancelled,
            .throw_on_pos = true,
            .pos_calls = &direct_calls,
        });
        if (sm_swp_collect_touches([NSSet setWithObjects:d_ended, d_cancelled, nil], &out)
            || direct_calls != 0u || out.lifted || out.count != 0u || out.threw) {
            return 5;
        }

        /* 4. Unknown future NSTouchType is skipped without calling normalizedPosition. */
        uint32_t unknown_calls = 0u;
        NSTouch *u_moved = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = (NSTouchType)99,
            .phase = NSTouchPhaseMoved,
            .throw_on_pos = true,
            .pos_calls = &unknown_calls,
        });
        if (sm_swp_collect_touches([NSSet setWithObject:u_moved], &out)
            || unknown_calls != 0u || out.count != 0u || out.threw) {
            return 6;
        }

        /* 5. Mixed indirect + direct touches keep only the indirect contacts and flags. */
        uint32_t ind_calls = 0u;
        NSTouch *i1 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseBegan,
            .pos = NSMakePoint(0.25, 0.5),
            .identity_num = 11ull,
            .has_identity = true,
            .pos_calls = &ind_calls,
        });
        NSTouch *i2 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .pos = NSMakePoint(0.5, 0.5),
            .identity_num = 12ull,
            .has_identity = true,
            .pos_calls = &ind_calls,
        });
        NSTouch *i3 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseStationary,
            .pos = NSMakePoint(0.75, 0.25),
            .identity_num = 13ull,
            .has_identity = true,
            .pos_calls = &ind_calls,
        });
        NSSet *mixed = [NSSet setWithObjects:i1, i2, i3, d_began, d_ended, nil];
        if (!sm_swp_collect_touches(mixed, &out)
            || direct_calls != 0u || ind_calls != 3u
            || out.count != 3u || out.began != 1u || out.lifted || !out.identified
            || !out.saw_supported || !out.saw_unsupported || out.threw) {
            return 7;
        }
        double sum_x = out.pts[0].x + out.pts[1].x + out.pts[2].x;
        double sum_y = out.pts[0].y + out.pts[1].y + out.pts[2].y;
        if (fabs(sum_x - 1.5) > 1e-9 || fabs(sum_y - 1.25) > 1e-9) {
            return 8;
        }

        /* 6. Indirect-only touches whose normalizedPosition throws are caught and ignored. */
        uint32_t throw_calls = 0u;
        NSTouch *t1 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseBegan,
            .throw_on_pos = true,
            .pos_calls = &throw_calls,
        });
        NSTouch *t2 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .throw_on_pos = true,
            .pos_calls = &throw_calls,
        });
        if (sm_swp_collect_touches([NSSet setWithObjects:t1, t2, nil], &out)
            || throw_calls != 2u || out.count != 0u || out.began != 0u || out.lifted
            || out.saw_supported || !out.saw_unsupported || !out.threw) {
            return 9;
        }

        /* 7. Mixed valid indirect + throwing indirect Began keeps valid touches and began <= count. */
        if (!sm_swp_collect_touches([NSSet setWithObjects:i2, i3, t1, nil], &out)
            || out.count != 2u || out.began != 0u || out.lifted || !out.identified
            || !out.saw_supported || !out.saw_unsupported || !out.threw) {
            return 10;
        }

        /* 8. Non-finite indirect coordinates are ignored without setting threw. */
        NSTouch *nan_touch = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseBegan,
            .pos = NSMakePoint((CGFloat)NAN, 0.5),
        });
        NSTouch *inf_touch = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .pos = NSMakePoint(0.5, (CGFloat)INFINITY),
        });
        if (sm_swp_collect_touches([NSSet setWithObjects:nan_touch, inf_touch, nil], &out)
            || out.count != 0u || out.began != 0u || out.threw) {
            return 11;
        }

        /* 9. Indirect Ended reports lifted without reading normalizedPosition. */
        uint32_t end_calls = 0u;
        NSTouch *i_ended = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseEnded,
            .throw_on_pos = true,
            .pos_calls = &end_calls,
        });
        if (!sm_swp_collect_touches([NSSet setWithObject:i_ended], &out)
            || end_calls != 0u || out.count != 0u || !out.lifted || out.threw) {
            return 12;
        }

        /* 10. Indirect touch with nil identity clears identified. */
        NSTouch *no_id = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .pos = NSMakePoint(0.1, 0.2),
            .has_identity = false,
        });
        if (!sm_swp_collect_touches([NSSet setWithObject:no_id], &out)
            || out.count != 1u || out.identified || out.ids[0] != 0ull) {
            return 13;
        }

        /* 11. More than SM_TOUCH_MAX_CONTACTS indirect touches are capped cleanly. */
        uint32_t cap_calls = 0u;
        NSMutableSet *many = [NSMutableSet setWithCapacity:SM_TOUCH_MAX_CONTACTS + 2u];
        for (size_t k = 0u; k < SM_TOUCH_MAX_CONTACTS + 2u; k += 1u) {
            [many addObject:sm_test_make_touch(touch_cls, (SmTestTouchSpec){
                .type = NSTouchTypeIndirect,
                .phase = NSTouchPhaseMoved,
                .pos = NSMakePoint(0.2, 0.3),
                .identity_num = (uint64_t)(100u + k),
                .has_identity = true,
                .pos_calls = &cap_calls,
            })];
        }
        if (!sm_swp_collect_touches(many, &out)
            || out.count != SM_TOUCH_MAX_CONTACTS || cap_calls != SM_TOUCH_MAX_CONTACTS) {
            return 14;
        }

        /* 12. sm_swp_event_touches skips nil and DirectTouch, catches real AppKit assertions on
         * non-gesture NSEvents, and returns touches for NSEventTypeGesture. */
        bool ok = true;
        bool threw = false;
        if (sm_swp_event_touches(nil, &ok, &threw) != nil || ok || threw) {
            return 15;
        }
        uint32_t ev_calls = 0u;
        NSEvent *direct_ev = sm_test_make_event(
            event_cls,
            (SmTestEventSpec){ .type = NSEventTypeDirectTouch, .all_touches_calls = &ev_calls },
            [NSSet setWithObject:d_began]
        );
        if (sm_swp_event_touches(direct_ev, &ok, &threw) != nil
            || ok || threw || ev_calls != 0u) {
            return 16;
        }
        NSEvent *other_ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                               location:NSZeroPoint
                                          modifierFlags:0
                                              timestamp:1.0
                                           windowNumber:0
                                                context:nil
                                                subtype:0
                                                  data1:0
                                                  data2:0];
        if (other_ev == nil
            || sm_swp_event_touches(other_ev, &ok, &threw) != nil
            || ok || !threw) {
            return 17;
        }
        threw = false;
        NSEvent *gesture_ev = sm_test_make_event(
            event_cls,
            (SmTestEventSpec){ .type = NSEventTypeGesture, .all_touches_calls = &ev_calls },
            [NSSet setWithObject:i1]
        );
        NSSet<NSTouch *> *got = sm_swp_event_touches(gesture_ev, &ok, &threw);
        if (!ok || threw || ev_calls != 1u || got == nil || got.count != 1u) {
            return 18;
        }
    }
    return 0;
}
