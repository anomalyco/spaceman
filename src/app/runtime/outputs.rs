use super::super::*;

pub(in crate::app) fn output_for(
    workspaces: &Workspaces,
    workspace: WorkspaceId,
    outputs: &macos::DisplayOutputs,
) -> crate::Rect {
    outputs.resolve(workspaces.assignment(workspace)).frame
}

pub(super) fn selector_available(
    selector: &DisplaySelector,
    outputs: &macos::DisplayOutputs,
) -> bool {
    outputs.resolve_exact(selector).is_some()
}

pub(in crate::app) fn failed_results(results: &[macos::ApplyResult]) -> usize {
    results
        .iter()
        .filter(|r| r.outcome != macos::ApplyOutcome::Applied)
        .count()
}

impl LayoutStatus {
    /// Summarize a managed layout that expected `expected` results.
    pub(super) fn from_results(results: &[macos::ApplyResult], expected: usize) -> Self {
        let with = |outcome: macos::ApplyOutcome| -> Vec<_> {
            results
                .iter()
                .filter(|result| result.outcome == outcome)
                .map(|result| result.window.clone())
                .collect()
        };
        let gone = with(macos::ApplyOutcome::Gone);
        let unavailable = with(macos::ApplyOutcome::Unavailable);
        // Deferred means a drag is in progress and layout retries next cycle;
        // it must not be treated as a failure that rolls back a switch.
        let cut_short = results.len() != expected;
        Self {
            failed: failed_results(results),
            blocked: cut_short || !gone.is_empty() || !unavailable.is_empty(),
            cut_short,
            gone,
            unavailable,
        }
    }
}
