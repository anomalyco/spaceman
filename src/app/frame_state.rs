//! Per-workspace frame-application tracking: constrained frames, freshly applied frames
//! awaiting bounce readback, per-target attempt counts, and transient-unavailability
//! backoff. Keeping them in one table guarantees every window removal, workspace clear,
//! and slot prune updates them together.

use std::collections::{HashMap, HashSet};
use std::time::Instant;

use crate::{PhysicalWindowId, Rect};

use super::cycle::{AppliedFrame, UnavailableRetry};

#[derive(Default)]
pub(super) struct WorkspaceFrameState {
    pub(super) constrained: HashMap<PhysicalWindowId, (Rect, Rect)>,
    /// Target frames reported as `Applied` on the latest layout pass, awaiting
    /// observation readback. Electron apps accept `AXSize` writes synchronously
    /// and clamp to their aspect-ratio or size limits asynchronously afterward.
    pub(super) applied: HashMap<PhysicalWindowId, AppliedFrame>,
    /// Consecutive bounced or rejected applications per window for the same
    /// target frame; past `APPLY_ATTEMPT_LIMIT` the target is frozen.
    pub(super) apply_attempts: HashMap<PhysicalWindowId, (Rect, u8)>,
    /// Bounded exponential backoff after transient `ApplyOutcome::Unavailable`
    /// results so a briefly busy app is retried instead of permanently frozen.
    pub(super) unavailable_retry: HashMap<PhysicalWindowId, UnavailableRetry>,
}

impl WorkspaceFrameState {
    pub(super) fn remove_window(&mut self, window: &PhysicalWindowId) {
        self.constrained.remove(window);
        self.applied.remove(window);
        self.apply_attempts.remove(window);
        self.unavailable_retry.remove(window);
    }

    pub(super) fn retain_windows(&mut self, bound: &HashSet<PhysicalWindowId>) {
        self.constrained.retain(|window, _| bound.contains(window));
        self.applied.retain(|window, _| bound.contains(window));
        self.apply_attempts
            .retain(|window, _| bound.contains(window));
        self.unavailable_retry
            .retain(|window, _| bound.contains(window));
    }

    pub(super) fn clear(&mut self) {
        self.constrained.clear();
        self.applied.clear();
        self.apply_attempts.clear();
        self.unavailable_retry.clear();
    }

    pub(super) fn clear_applied(&mut self) {
        self.applied.clear();
    }

    pub(super) fn clear_stale_target(&mut self, window: &PhysicalWindowId, target: Rect) {
        if self
            .constrained
            .get(window)
            .is_some_and(|(existing, _)| *existing != target)
        {
            self.constrained.remove(window);
        }
        if self
            .apply_attempts
            .get(window)
            .is_some_and(|(existing, _)| *existing != target)
        {
            self.apply_attempts.remove(window);
        }
        if self
            .unavailable_retry
            .get(window)
            .is_some_and(|retry| retry.target != target)
        {
            self.unavailable_retry.remove(window);
        }
    }

    pub(super) fn next_unavailable_retry(&self, now: Instant) -> Option<Instant> {
        self.unavailable_retry
            .values()
            .filter(|retry| now < retry.retry_at)
            .map(|retry| retry.retry_at)
            .min()
    }
}
