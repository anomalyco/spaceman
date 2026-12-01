use std::{
    cell::{Cell, RefCell},
    ffi::c_void,
    ptr::NonNull,
};

use objc2::rc::autoreleasepool;
use objc2_app_kit::{NSEvent, NSEventType, NSTouchPhase};
use objc2_core_foundation::{
    CFMachPort, CFRetained, CFRunLoop, CFRunLoopSource, kCFRunLoopCommonModes,
};
use objc2_core_graphics::{
    CGEvent, CGEventField, CGEventSource, CGEventSourceStateID, CGEventTapLocation,
    CGEventTapOptions, CGEventTapPlacement, CGEventTapProxy, CGEventType, CGMouseButton,
};
use objc2_foundation::{NSObject, NSObjectProtocol, NSString, NSUserDefaults};

use crate::swipe::{
    Fingers, MomentumPhase, ScrollEvent, ScrollPhase, ScrollSuppressor, SpaceSlide, Swipe,
    SwipeThreshold, SwipeTracker, TouchFilter, TouchReport,
};

/// A gap this long between gesture frames means the lift was missed (matches
/// `crate::swipe::SwipeTracker`).
const STALE_SECONDS: f64 = 0.5;
/// How often an active horizontal three- or four-finger slide refreshes the
/// Space-gesture hold while fingers remain on the trackpad (avoids 120 Hz
/// cancellations while still keeping long held slides covered).
const SPACE_GESTURE_REFRESH_SECONDS: f64 = 0.5;

/// Gates [`SwipeTracker`] and [`ScrollSuppressor`] so pointer drags (including
/// macOS Accessibility "Three Finger Drag") never trigger workspace swipes or
/// scroll suppression, while recognized workspace swipes drop their scroll and
/// post-lift momentum stream.
///
/// Any mouse button press or drag event while fingers are touching suppresses
/// the current touch sequence until every finger lifts (or the gesture goes
/// stale), even if the mouse button releases before the fingers leave the
/// trackpad.
#[derive(Debug, Default)]
struct SwipeGate {
    touches: TouchFilter,
    tracker: SwipeTracker,
    space_slide: SpaceSlide,
    scroll: ScrollSuppressor,
    touching: bool,
    suppressed: bool,
    sliding_spaces: bool,
    last_frame: Option<f64>,
    last_space_note: Option<f64>,
    space_gesture_note_due: bool,
}

impl SwipeGate {
    fn new(fingers: Fingers, threshold: SwipeThreshold) -> Self {
        Self {
            tracker: SwipeTracker::new(threshold),
            scroll: ScrollSuppressor::new(fingers),
            ..Self::default()
        }
    }

    fn set_threshold(&mut self, threshold: SwipeThreshold) {
        self.tracker.set_threshold(threshold);
    }

    fn set_fingers(&mut self, fingers: Fingers) {
        self.scroll.set_fingers(fingers);
    }

    const fn is_scroll_armed(&self) -> bool {
        self.scroll.is_armed()
    }

    fn should_suppress_scroll(&mut self, at: f64, event: ScrollEvent) -> bool {
        self.scroll.should_suppress_scroll(at, event)
    }

    fn reset(&mut self) {
        self.touches.reset();
        self.tracker.reset();
        self.scroll.reset();
        self.touching = false;
        self.suppressed = false;
        self.sliding_spaces = false;
        self.space_slide.reset();
        self.last_frame = None;
        self.last_space_note = None;
        self.space_gesture_note_due = false;
    }

    fn pointer_pressed(&mut self) {
        self.scroll.pointer_pressed();
        if self.touching {
            self.suppressed = true;
            self.sliding_spaces = false;
            self.space_slide.reset();
            self.last_space_note = None;
            self.space_gesture_note_due = false;
            self.tracker.reset();
        }
    }

    /// Feeds one gesture event as AppKit reported it. Empty and partial
    /// reports made while the fingers stay down are skipped (#781). While
    /// macOS may be sliding between desktops, a skipped report still refreshes
    /// the Space-gesture hold, as it did when it was read as a lift.
    fn report(
        &mut self,
        at: f64,
        report: TouchReport<'_>,
        pointer_down: bool,
    ) -> Option<(Swipe, Fingers)> {
        let all_new = self.touches.are_all_new(report.identities);
        self.scroll.note_raw_report(report, all_new);
        let Some(accepted) = self.touches.report(at, report) else {
            // Keep the stale timers in step: a skipped report is not a gap.
            self.last_frame = Some(at);
            self.tracker.hold(at);
            self.scroll.hold(at);
            if self.sliding_spaces {
                self.space_gesture_note_due = true;
            }
            return None;
        };
        if accepted.restart {
            // The old fingers' lift was missed: end that gesture first.
            self.frame(at, &[], pointer_down);
        }
        self.frame(at, &accepted.touches, pointer_down)
    }

    fn frame(
        &mut self,
        at: f64,
        touches: &[(f64, f64)],
        pointer_down: bool,
    ) -> Option<(Swipe, Fingers)> {
        if self
            .last_frame
            .is_some_and(|last| !(at >= last && at - last <= STALE_SECONDS))
        {
            self.suppressed = false;
            self.touching = false;
            self.sliding_spaces = false;
            self.space_slide.reset();
            self.scroll.reset();
            self.last_space_note = None;
            self.space_gesture_note_due = false;
        }
        self.last_frame = Some(at);
        if touches.is_empty() {
            let was_sliding = self.sliding_spaces;
            self.touching = false;
            self.suppressed = false;
            self.sliding_spaces = false;
            self.space_slide.reset();
            self.last_space_note = None;
            if was_sliding {
                self.space_gesture_note_due = true;
            }
            self.scroll.on_frame(at, touches, false);
            return self.tracker.frame(at, touches);
        }
        self.touching = true;
        if pointer_down {
            self.suppressed = true;
            self.sliding_spaces = false;
            self.space_slide.reset();
            self.scroll.pointer_pressed();
            self.last_space_note = None;
            self.space_gesture_note_due = false;
            self.tracker.reset();
            return None;
        }
        if self.suppressed {
            self.scroll.pointer_pressed();
            return None;
        }
        let swipe = self.tracker.frame(at, touches);
        let matching_swipe_fired = swipe.is_some_and(|(_, count)| count == self.scroll.fingers());
        self.scroll.on_frame(at, touches, matching_swipe_fired);
        // Tracked apart from the workspace swipe, which a finger-count change
        // spends while macOS goes on sliding between desktops (#677).
        let slid = self.space_slide.frame(touches);
        if !self.sliding_spaces && (swipe.is_some() || slid) {
            self.sliding_spaces = true;
            self.last_space_note = Some(at);
            self.space_gesture_note_due = true;
        } else if self.sliding_spaces
            && self
                .last_space_note
                .is_none_or(|last| at - last >= SPACE_GESTURE_REFRESH_SECONDS)
        {
            self.last_space_note = Some(at);
            self.space_gesture_note_due = true;
        }
        swipe
    }

    /// Whether the active touch sequence has moved horizontally with three or
    /// four fingers (and is not a pointer drag), so macOS may be sliding
    /// between desktops (#513). Stationary taps and resting palms do not arm
    /// the hold.
    #[cfg(test)]
    fn may_slide_spaces(&self) -> bool {
        self.sliding_spaces
    }

    /// Whether the frame just processed should publish a Space-gesture hold
    /// (on slide start, periodic refresh while held, and once on lift).
    fn take_space_gesture_note(&mut self) -> bool {
        std::mem::take(&mut self.space_gesture_note_due)
    }
}

/// Extracts timestamp (in seconds) and pure [`ScrollEvent`] fields from a `CGEvent`.
fn scroll_event_from_cg(cg_event: &CGEvent, raw_timestamp: u64) -> (f64, ScrollEvent) {
    let at = raw_timestamp as f64 * 1e-9;
    let is_continuous =
        CGEvent::integer_value_field(Some(cg_event), CGEventField::ScrollWheelEventIsContinuous)
            != 0;
    let phase = ScrollPhase::from_raw(
        u32::try_from(CGEvent::integer_value_field(
            Some(cg_event),
            CGEventField::ScrollWheelEventScrollPhase,
        ))
        .unwrap_or(0),
    );
    let momentum = MomentumPhase::from_raw(
        u32::try_from(CGEvent::integer_value_field(
            Some(cg_event),
            CGEventField::ScrollWheelEventMomentumPhase,
        ))
        .unwrap_or(0),
    );
    let mut delta_x = CGEvent::double_value_field(
        Some(cg_event),
        CGEventField::ScrollWheelEventPointDeltaAxis2,
    );
    let mut delta_y = CGEvent::double_value_field(
        Some(cg_event),
        CGEventField::ScrollWheelEventPointDeltaAxis1,
    );
    if delta_x == 0.0 && delta_y == 0.0 {
        delta_x = CGEvent::double_value_field(
            Some(cg_event),
            CGEventField::ScrollWheelEventFixedPtDeltaAxis2,
        );
        delta_y = CGEvent::double_value_field(
            Some(cg_event),
            CGEventField::ScrollWheelEventFixedPtDeltaAxis1,
        );
    }
    (
        at,
        ScrollEvent {
            is_continuous,
            phase,
            momentum,
            delta_x,
            delta_y,
        },
    )
}

/// Whether any pointer button is down in the login session, including synthetic
/// left-button drags generated by macOS Accessibility "Three Finger Drag".
fn pointer_button_down() -> bool {
    NSEvent::pressedMouseButtons() != 0
        || CGEventSource::button_state(
            CGEventSourceStateID::CombinedSessionState,
            CGMouseButton::Left,
        )
        || CGEventSource::button_state(CGEventSourceStateID::HIDSystemState, CGMouseButton::Left)
}

/// Whether macOS Natural scrolling is on (`com.apple.swipescrolldirection` in the
/// global domain). A missing value is the macOS default, on. Read on every swipe,
/// so toggling the setting applies to the next one.
fn natural_scrolling() -> bool {
    let defaults = NSUserDefaults::standardUserDefaults();
    let key = NSString::from_str("com.apple.swipescrolldirection");
    defaults
        .objectForKey(&key)
        .is_none_or(|_| defaults.boolForKey(&key))
}

/// Watches three- and four-finger trackpad swipes while automatic tiling runs and
/// reports each with the pointer's position. When `suppress_scroll` is on, the tap
/// also drops `ScrollWheel` events belonging to recognized workspace swipes and
/// their bounded inertial momentum tail; otherwise it runs `ListenOnly`.
pub struct SwipeMonitor {
    tap: CFRetained<CFMachPort>,
    source: CFRetained<CFRunLoopSource>,
    suppress_scroll: bool,
    context: Box<Context>,
}

/// Each swipe with the number of fingers and where the pointer was, in window-server
/// coordinates.
type SwipeReporter = Box<dyn Fn(Swipe, Fingers, (i32, i32))>;

struct Context {
    report: SwipeReporter,
    gate: RefCell<SwipeGate>,
    left_button_down: Cell<bool>,
    suppress_scroll: bool,
    active: Cell<bool>,
    tap: RefCell<Option<CFRetained<CFMachPort>>>,
}

impl SwipeMonitor {
    /// Installs on the main run loop. Fails without Accessibility.
    pub fn install(
        fingers: Fingers,
        threshold: SwipeThreshold,
        suppress_scroll: bool,
        report: impl Fn(Swipe, Fingers, (i32, i32)) + 'static,
    ) -> Result<Self, String> {
        let context = Box::new(Context {
            report: Box::new(report),
            gate: RefCell::new(SwipeGate::new(fingers, threshold)),
            left_button_down: Cell::new(false),
            suppress_scroll,
            active: Cell::new(true),
            tap: RefCell::default(),
        });
        let gesture = NSEventType::Gesture.0 as u32;
        let mut mask = (1u64 << gesture)
            | (1u64 << CGEventType::LeftMouseDown.0)
            | (1u64 << CGEventType::LeftMouseDragged.0)
            | (1u64 << CGEventType::LeftMouseUp.0);
        let options = if suppress_scroll {
            mask |= (1u64 << CGEventType::RightMouseDown.0)
                | (1u64 << CGEventType::OtherMouseDown.0)
                | (1u64 << CGEventType::ScrollWheel.0);
            CGEventTapOptions::Default
        } else {
            CGEventTapOptions::ListenOnly
        };
        // SAFETY: `tap_callback` matches `CGEventTapCallBack`, and `context` stays
        // heap-pinned in the monitor until `Drop` invalidates the tap.
        let tap = unsafe {
            CGEvent::tap_create(
                CGEventTapLocation::SessionEventTap,
                CGEventTapPlacement::HeadInsertEventTap,
                options,
                mask,
                Some(tap_callback),
                (&raw const *context).cast_mut().cast(),
            )
        }
        .ok_or("trackpad swipes need Accessibility")?;
        let source = CFMachPort::new_run_loop_source(None, Some(&tap), 0)
            .ok_or("could not listen for trackpad swipes")?;
        let main = CFRunLoop::main().ok_or("the main run loop is unavailable")?;
        // SAFETY: `kCFRunLoopCommonModes` is a static Core Foundation mode constant.
        main.add_source(Some(&source), unsafe { kCFRunLoopCommonModes });
        context.tap.replace(Some(tap.clone()));
        CGEvent::tap_enable(&tap, true);
        Ok(Self {
            tap,
            source,
            suppress_scroll,
            context,
        })
    }

    /// Whether this monitor filters workspace-swipe `ScrollWheel` events.
    #[must_use]
    pub const fn suppresses_scroll(&self) -> bool {
        self.suppress_scroll
    }

    /// Updates the configured workspace-swipe finger count live without reinstalling.
    pub fn set_fingers(&self, fingers: Fingers) {
        if let Ok(mut gate) = self.context.gate.try_borrow_mut() {
            gate.set_fingers(fingers);
        }
    }

    /// Updates the horizontal travel threshold live without reinstalling the tap.
    pub fn set_threshold(&self, threshold: SwipeThreshold) {
        if let Ok(mut gate) = self.context.gate.try_borrow_mut() {
            gate.set_threshold(threshold);
        }
    }
}

impl Drop for SwipeMonitor {
    fn drop(&mut self) {
        self.context.active.set(false);
        CGEvent::tap_enable(&self.tap, false);
        if let Some(main) = CFRunLoop::main() {
            // SAFETY: `kCFRunLoopCommonModes` is a static Core Foundation mode constant.
            main.remove_source(Some(&self.source), unsafe { kCFRunLoopCommonModes });
        }
        self.tap.invalidate();
    }
}

unsafe extern "C-unwind" fn tap_callback(
    _: CGEventTapProxy,
    event_type: CGEventType,
    event: NonNull<CGEvent>,
    user_info: *mut c_void,
) -> *mut CGEvent {
    // SAFETY: `user_info` points to the `Context` boxed in `SwipeMonitor::install`, which
    // outlives the tap, and the tap calls back only on the main thread.
    let context = unsafe { &*user_info.cast::<Context>() };
    // SAFETY: the tap passes a live event for the duration of the callback.
    let cg_event = unsafe { event.as_ref() };
    match event_type {
        CGEventType::TapDisabledByTimeout | CGEventType::TapDisabledByUserInput => {
            if !context.active.get() {
                return event.as_ptr();
            }
            context.left_button_down.set(false);
            if let Ok(mut gate) = context.gate.try_borrow_mut() {
                gate.reset();
            }
            if let Ok(tap) = context.tap.try_borrow()
                && let Some(tap) = tap.as_ref()
            {
                CGEvent::tap_enable(tap, true);
            }
            return event.as_ptr();
        }
        CGEventType::LeftMouseDown | CGEventType::LeftMouseDragged => {
            context.left_button_down.set(true);
            if let Ok(mut gate) = context.gate.try_borrow_mut() {
                gate.pointer_pressed();
            }
            return event.as_ptr();
        }
        CGEventType::LeftMouseUp => {
            context.left_button_down.set(false);
            return event.as_ptr();
        }
        CGEventType::RightMouseDown | CGEventType::OtherMouseDown => {
            if let Ok(mut gate) = context.gate.try_borrow_mut() {
                gate.pointer_pressed();
            }
            return event.as_ptr();
        }
        CGEventType::ScrollWheel => {
            if !context.suppress_scroll || !context.active.get() {
                return event.as_ptr();
            }
            let Ok(mut gate) = context.gate.try_borrow_mut() else {
                return event.as_ptr();
            };
            if !gate.is_scroll_armed() {
                return event.as_ptr();
            }
            let raw_timestamp = CGEvent::timestamp(Some(cg_event));
            if raw_timestamp == 0 {
                return event.as_ptr();
            }
            let (at, scroll) = scroll_event_from_cg(cg_event, raw_timestamp);
            return if gate.should_suppress_scroll(at, scroll) {
                std::ptr::null_mut()
            } else {
                event.as_ptr()
            };
        }
        _ => {}
    }
    autoreleasepool(|_| {
        let Some(ns_event) = NSEvent::eventWithCGEvent(cg_event) else {
            return;
        };
        let at = ns_event.timestamp();
        let mut touching = Vec::new();
        let mut identities = Vec::new();
        let mut identified = true;
        let mut began = 0;
        let mut lifted = false;
        for touch in ns_event.allTouches().iter() {
            let phase = touch.phase();
            if phase.intersects(NSTouchPhase::Ended | NSTouchPhase::Cancelled) {
                lifted = true;
            } else if phase.intersects(NSTouchPhase::Touching) {
                if phase.intersects(NSTouchPhase::Began) {
                    began += 1;
                }
                let point = touch.normalizedPosition();
                touching.push((point.x, point.y));
                // AppKit compares touch identities with `isEqual:`, so equal
                // identities share a hash (#820).
                match touch.identity().downcast_ref::<NSObject>() {
                    Some(identity) => identities.push(identity.hash()),
                    None => identified = false,
                }
            }
        }
        if !identified {
            identities.clear();
        }
        let live_button_down = pointer_button_down();
        if touching.is_empty() && !live_button_down {
            // Self-heal in case a LeftMouseUp was missed outside the tap.
            context.left_button_down.set(false);
        }
        let button_down = context.left_button_down.get() || live_button_down;
        let Ok(mut gate) = context.gate.try_borrow_mut() else {
            return;
        };
        let report = TouchReport {
            touching: &touching,
            began,
            lifted,
            identities: &identities,
        };
        let swipe = gate.report(at, report, button_down);
        let note_space_gesture = gate.take_space_gesture_note();
        drop(gate);
        if note_space_gesture {
            super::spaces::note_space_gesture();
        }
        if let Some((swipe, fingers)) = swipe {
            let point = CGEvent::location(Some(cg_event));
            let point = (point.x.round() as i32, point.y.round() as i32);
            (context.report)(
                swipe.for_scroll_direction(natural_scrolling()),
                fingers,
                point,
            );
        }
    });
    event.as_ptr()
}

#[cfg(test)]
mod tests {
    use objc2_core_graphics::{CGMomentumScrollPhase, CGScrollEventUnit, CGScrollPhase};

    use super::*;

    fn fingers(x: f64, y: f64, count: usize) -> Vec<(f64, f64)> {
        (0..count)
            .map(|finger| (x + finger as f64 * 0.05, y))
            .collect()
    }

    fn sweep(
        gate: &mut SwipeGate,
        start: f64,
        from: (f64, f64),
        to: (f64, f64),
        pointer_down: impl Fn(u32) -> bool,
    ) -> Vec<(Swipe, Fingers)> {
        (0..=20)
            .filter_map(|step| {
                let t = f64::from(step) / 20.0;
                let x = from.0 + (to.0 - from.0) * t;
                let y = from.1 + (to.1 - from.1) * t;
                gate.frame(
                    start + f64::from(step) * 0.01,
                    &fingers(x, y, 3),
                    pointer_down(step),
                )
            })
            .collect()
    }

    #[test]
    fn three_finger_drag_with_left_button_down_never_fires_a_swipe() {
        let mut gate = SwipeGate::default();
        // macOS Three Finger Drag starts with 3 touching fingers and posts
        // LeftMouseDown / LeftMouseDragged once horizontal motion begins.
        let swipes = sweep(&mut gate, 0.0, (0.2, 0.5), (0.6, 0.5), |step| step >= 2);
        assert!(swipes.is_empty());
        assert!(!gate.is_scroll_armed());

        // Lifting during macOS's drag-lock window, then continuing the drag,
        // still suppresses workspace swipes.
        assert_eq!(gate.frame(0.25, &[], true), None);
        let continued = sweep(&mut gate, 0.30, (0.2, 0.5), (0.6, 0.5), |_| true);
        assert!(continued.is_empty());
        assert!(!gate.is_scroll_armed());

        // Once the drag ends and fingers lift, normal three-finger swipes work.
        assert_eq!(gate.frame(0.55, &[], false), None);
        assert_eq!(
            sweep(&mut gate, 0.65, (0.2, 0.5), (0.6, 0.5), |_| false),
            [(Swipe::Right, Fingers::Three)]
        );
    }

    #[test]
    fn mouse_release_before_fingers_lift_keeps_current_gesture_suppressed() {
        let mut gate = SwipeGate::default();
        assert_eq!(gate.frame(0.0, &fingers(0.2, 0.5, 3), false), None);
        gate.pointer_pressed();
        assert!(!gate.is_scroll_armed());
        // Button released while the same three fingers keep sliding.
        let swipes = sweep(&mut gate, 0.02, (0.25, 0.5), (0.7, 0.5), |_| false);
        assert!(swipes.is_empty());
        assert!(!gate.is_scroll_armed());

        // Lifting all fingers re-arms the next normal swipe.
        assert_eq!(gate.frame(0.3, &[], false), None);
        assert_eq!(
            sweep(&mut gate, 0.4, (0.6, 0.5), (0.2, 0.5), |_| false),
            [(Swipe::Left, Fingers::Three)]
        );
    }

    #[test]
    fn an_ordinary_click_before_a_swipe_does_not_suppress_the_swipe() {
        let mut gate = SwipeGate::default();
        // Click with no trackpad fingers touching.
        gate.pointer_pressed();
        assert_eq!(
            sweep(&mut gate, 0.1, (0.6, 0.5), (0.2, 0.5), |_| false),
            [(Swipe::Left, Fingers::Three)]
        );
    }

    /// #513: macOS shows the arriving desktop once three or four fingers move
    /// horizontally, so horizontal slides arm the hold (and stay latched until
    /// lift), while a pointer drag, a two-finger scroll, a vertical swipe and
    /// lifted fingers do not.
    #[test]
    fn horizontal_three_or_four_finger_slides_arm_space_hold_until_lift() {
        let mut gate = SwipeGate::default();
        gate.frame(0.0, &fingers(0.3, 0.5, 3), false);
        assert!(!gate.may_slide_spaces());
        assert!(!gate.take_space_gesture_note());

        // Horizontal movement >= 0.015 latches sliding_spaces and notes once.
        gate.frame(0.01, &fingers(0.32, 0.5, 3), false);
        assert!(gate.may_slide_spaces());
        assert!(gate.take_space_gesture_note());

        // Subsequent 120 Hz frames stay latched without re-emitting every frame.
        gate.frame(0.02, &fingers(0.34, 0.5, 3), false);
        assert!(gate.may_slide_spaces());
        assert!(!gate.take_space_gesture_note());

        // Refresh fires only after SPACE_GESTURE_REFRESH_SECONDS.
        gate.frame(0.52, &fingers(0.35, 0.5, 3), false);
        assert!(gate.may_slide_spaces());
        assert!(gate.take_space_gesture_note());

        // Lifting emits one final note to anchor the post-lift settle and clears.
        gate.frame(0.55, &[], false);
        assert!(!gate.may_slide_spaces());
        assert!(gate.take_space_gesture_note());

        // Four-finger horizontal slide works the same way.
        gate.frame(1.0, &fingers(0.3, 0.5, 4), false);
        assert!(!gate.may_slide_spaces());
        gate.frame(1.01, &fingers(0.28, 0.5, 4), false);
        assert!(gate.may_slide_spaces());
        assert!(gate.take_space_gesture_note());
        gate.frame(1.02, &[], false);
        assert!(!gate.may_slide_spaces());
        assert!(gate.take_space_gesture_note());

        // Two-finger scroll and pointer drag never arm the hold.
        gate.frame(1.1, &fingers(0.3, 0.5, 2), false);
        gate.frame(1.11, &fingers(0.4, 0.5, 2), false);
        assert!(!gate.may_slide_spaces());
        assert!(!gate.take_space_gesture_note());

        gate.frame(1.2, &[], false);
        gate.frame(1.3, &fingers(0.3, 0.5, 3), true);
        gate.frame(1.31, &fingers(0.4, 0.5, 3), false);
        assert!(!gate.may_slide_spaces());
        assert!(!gate.take_space_gesture_note());
    }

    #[test]
    fn stationary_three_finger_touch_and_vertical_swipe_never_freeze_layout() {
        let mut gate = SwipeGate::default();
        // Resting three fingers or palm with small jitter for 120 frames (~1 s).
        for step in 0..120 {
            let jitter = if step % 2 == 0 { 0.0 } else { 0.004 };
            let touches = fingers(0.4 + jitter, 0.5 + jitter, 3);
            assert_eq!(gate.frame(f64::from(step) * 0.008, &touches, false), None);
            assert!(!gate.may_slide_spaces());
            assert!(!gate.take_space_gesture_note());
        }
        gate.frame(1.0, &[], false);
        assert!(!gate.take_space_gesture_note());

        // Upward three-finger Mission Control swipe with small horizontal drift.
        gate.frame(1.5, &fingers(0.5, 0.3, 3), false);
        for step in 1..=20 {
            let t = f64::from(step) / 20.0;
            let touches = fingers(0.5 + 0.02 * t, 0.3 + 0.3 * t, 3);
            assert_eq!(
                gate.frame(1.5 + f64::from(step) * 0.01, &touches, false),
                None
            );
            assert!(!gate.may_slide_spaces());
            assert!(!gate.take_space_gesture_note());
        }
        gate.frame(1.75, &[], false);
        assert!(!gate.take_space_gesture_note());
    }

    /// #677: a resting thumb that lifts mid-swipe (four fingers to three)
    /// spends the workspace swipe, but macOS still slides between desktops,
    /// so the remaining three fingers' horizontal slide arms the hold.
    #[test]
    fn a_thumb_lifting_mid_swipe_still_arms_space_hold() {
        let mut gate = SwipeGate::default();
        gate.frame(0.0, &fingers(0.5, 0.5, 4), false);
        gate.frame(0.01, &fingers(0.5, 0.5, 3), false);
        assert!(!gate.may_slide_spaces());
        assert!(!gate.take_space_gesture_note());

        gate.frame(0.02, &fingers(0.47, 0.5, 3), false);
        assert!(gate.may_slide_spaces());
        assert!(gate.take_space_gesture_note());

        gate.frame(0.03, &[], false);
        assert!(gate.take_space_gesture_note());
    }

    fn touching(touches: &[(f64, f64)], began: usize) -> TouchReport<'_> {
        TouchReport {
            touching: touches,
            began,
            lifted: false,
            identities: &[],
        }
    }

    /// #781: an empty report mid-swipe is not a lift, but it keeps a desktop
    /// slide's hold fresh the way the lift it used to be read as did.
    #[test]
    fn an_empty_report_mid_slide_refreshes_the_space_hold_without_lifting() {
        let mut gate = SwipeGate::default();
        let landed = fingers(0.3, 0.5, 3);
        assert_eq!(gate.report(0.0, touching(&landed, 3), false), None);
        let moved = fingers(0.33, 0.5, 3);
        assert_eq!(gate.report(0.01, touching(&moved, 0), false), None);
        assert!(gate.take_space_gesture_note());

        assert_eq!(gate.report(0.02, touching(&[], 0), false), None);
        assert!(gate.may_slide_spaces());
        assert!(gate.take_space_gesture_note());
    }

    #[test]
    fn custom_threshold_survives_drag_suppression_tap_reset_and_live_reload() {
        let mut gate = SwipeGate::new(Fingers::Three, SwipeThreshold::MIN);

        // At 3%, pointer drags remain suppressed throughout the touch sequence.
        assert!(
            sweep(&mut gate, 0.0, (0.5, 0.5), (0.58, 0.5), |step| step >= 1).is_empty(),
            "pointer drag must stay suppressed even at 3% threshold"
        );
        assert_eq!(gate.frame(0.25, &[], false), None);

        // A 4% swipe still fires after pointer suppression and after tap reset().
        assert_eq!(
            sweep(&mut gate, 0.35, (0.5, 0.5), (0.46, 0.5), |_| false),
            [(Swipe::Left, Fingers::Three)]
        );
        gate.reset();
        assert_eq!(
            sweep(&mut gate, 0.65, (0.5, 0.5), (0.54, 0.5), |_| false),
            [(Swipe::Right, Fingers::Three)]
        );
        assert_eq!(gate.frame(0.9, &[], false), None);

        // Live threshold update to Long (25%) requires 25% travel immediately.
        gate.set_threshold(SwipeThreshold::LONG);
        assert!(sweep(&mut gate, 1.0, (0.5, 0.5), (0.35, 0.5), |_| false).is_empty());
        assert_eq!(gate.frame(1.25, &[], false), None);
        assert_eq!(
            sweep(&mut gate, 1.35, (0.6, 0.5), (0.3, 0.5), |_| false),
            [(Swipe::Left, Fingers::Three)]
        );
    }

    #[test]
    fn cg_scroll_event_fields_and_phase_constants_map_accurately() {
        assert_eq!(ScrollPhase::from_raw(0), ScrollPhase::None);
        assert_eq!(
            ScrollPhase::from_raw(CGScrollPhase::Began.0),
            ScrollPhase::Began
        );
        assert_eq!(
            ScrollPhase::from_raw(CGScrollPhase::Changed.0),
            ScrollPhase::Changed
        );
        assert_eq!(
            ScrollPhase::from_raw(CGScrollPhase::Ended.0),
            ScrollPhase::Ended
        );
        assert_eq!(
            ScrollPhase::from_raw(CGScrollPhase::Cancelled.0),
            ScrollPhase::Cancelled
        );
        assert_eq!(
            ScrollPhase::from_raw(CGScrollPhase::MayBegin.0),
            ScrollPhase::MayBegin
        );

        assert_eq!(
            MomentumPhase::from_raw(CGMomentumScrollPhase::None.0),
            MomentumPhase::None
        );
        assert_eq!(
            MomentumPhase::from_raw(CGMomentumScrollPhase::Begin.0),
            MomentumPhase::Begin
        );
        assert_eq!(
            MomentumPhase::from_raw(CGMomentumScrollPhase::Continue.0),
            MomentumPhase::Continue
        );
        assert_eq!(
            MomentumPhase::from_raw(CGMomentumScrollPhase::End.0),
            MomentumPhase::End
        );

        let pixel = CGEvent::new_scroll_wheel_event2(None, CGScrollEventUnit::Pixel, 2, 10, -24, 0)
            .unwrap();
        CGEvent::set_integer_value_field(
            Some(&pixel),
            CGEventField::ScrollWheelEventScrollPhase,
            i64::from(CGScrollPhase::Changed.0),
        );
        CGEvent::set_integer_value_field(
            Some(&pixel),
            CGEventField::ScrollWheelEventMomentumPhase,
            i64::from(CGMomentumScrollPhase::Begin.0),
        );
        let (at, extracted) = scroll_event_from_cg(&pixel, 2_500_000_000);
        assert!((at - 2.5).abs() < 1e-9);
        assert_eq!(
            extracted,
            ScrollEvent {
                is_continuous: true,
                phase: ScrollPhase::Changed,
                momentum: MomentumPhase::Begin,
                delta_x: -24.0,
                delta_y: 10.0,
            }
        );

        let discrete =
            CGEvent::new_scroll_wheel_event2(None, CGScrollEventUnit::Line, 1, -3, 0, 0).unwrap();
        let (_, discrete_event) = scroll_event_from_cg(&discrete, 3_000_000_000);
        assert!(!discrete_event.is_continuous);
    }

    #[test]
    fn swipe_gate_suppresses_filtered_swipe_and_momentum_and_respects_live_finger_switch() {
        let mut gate = SwipeGate::new(Fingers::Three, SwipeThreshold::NORMAL);
        assert!(!gate.is_scroll_armed());

        let landed = fingers(0.6, 0.5, 3);
        assert_eq!(gate.report(0.0, touching(&landed, 3), false), None);
        let partial_slide = fingers(0.56, 0.5, 3);
        assert_eq!(gate.report(0.01, touching(&partial_slide, 0), false), None);
        assert!(gate.should_suppress_scroll(
            0.012,
            ScrollEvent {
                is_continuous: true,
                phase: ScrollPhase::Began,
                momentum: MomentumPhase::None,
                delta_x: -14.0,
                delta_y: 1.0,
            }
        ));

        // Partial empty report mid-swipe (#781) preserves scroll suppression!
        assert_eq!(gate.report(0.02, touching(&[], 0), false), None);
        assert!(gate.should_suppress_scroll(
            0.025,
            ScrollEvent {
                is_continuous: true,
                phase: ScrollPhase::Changed,
                momentum: MomentumPhase::None,
                delta_x: -18.0,
                delta_y: 2.0,
            }
        ));

        // Crossing 15% fires swipe, lifting arms momentum, and MomentumPhase::End clears it.
        let crossed = fingers(0.42, 0.5, 3);
        assert_eq!(
            gate.report(0.04, touching(&crossed, 0), false),
            Some((Swipe::Left, Fingers::Three))
        );
        assert_eq!(
            gate.report(
                0.06,
                TouchReport {
                    touching: &[],
                    began: 0,
                    lifted: true,
                    identities: &[],
                },
                false,
            ),
            None
        );
        assert!(gate.should_suppress_scroll(
            0.10,
            ScrollEvent {
                is_continuous: true,
                phase: ScrollPhase::None,
                momentum: MomentumPhase::Continue,
                delta_x: -9.0,
                delta_y: 0.0,
            }
        ));
        assert!(gate.should_suppress_scroll(
            0.30,
            ScrollEvent {
                is_continuous: true,
                phase: ScrollPhase::None,
                momentum: MomentumPhase::End,
                delta_x: 0.0,
                delta_y: 0.0,
            }
        ));
        assert!(!gate.is_scroll_armed());

        // All-new two-finger identities after a missed lift & landing disarm at 0 ms.
        assert_eq!(
            gate.report(
                0.50,
                TouchReport {
                    touching: &fingers(0.6, 0.5, 3),
                    began: 3,
                    lifted: false,
                    identities: &[1, 2, 3],
                },
                false,
            ),
            None
        );
        assert_eq!(
            gate.report(
                0.53,
                TouchReport {
                    touching: &fingers(0.4, 0.5, 3),
                    began: 0,
                    lifted: false,
                    identities: &[1, 2, 3],
                },
                false,
            ),
            Some((Swipe::Left, Fingers::Three))
        );
        assert!(gate.is_scroll_armed());
        assert_eq!(
            gate.report(
                0.56,
                TouchReport {
                    touching: &fingers(0.5, 0.5, 2),
                    began: 0,
                    lifted: false,
                    identities: &[4, 5],
                },
                false,
            ),
            None
        );
        assert!(!gate.is_scroll_armed());

        // Switching live to four-finger mode disarms three-finger scroll suppression.
        gate.set_fingers(Fingers::Four);
        assert_eq!(
            sweep(&mut gate, 1.2, (0.6, 0.5), (0.3, 0.5), |_| false),
            [(Swipe::Left, Fingers::Three)]
        );
        assert!(!gate.is_scroll_armed());
    }
}
