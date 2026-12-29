# Security Policy

## Project Status

Spaceman is an experimental public preview without a guaranteed security maintenance window.

## Reporting A Vulnerability

Do not file a public issue for a suspected vulnerability or include private window/state data in a
report. Contact the repository owner privately; if GitHub private vulnerability reporting is enabled,
use the repository's **Security > Report a vulnerability** flow.

Include the affected revision, macOS version and architecture, impact, minimal reproduction, and any
suggested mitigation. Redact window titles, document paths, bundle IDs where sensitive, local paths
beyond those needed to explain the issue, and the contents of `parked-windows.json`,
`workspace-state.json`, or `window-memory.json`.

The maintainer will acknowledge the report, assess scope, and coordinate disclosure when practical.
No response-time guarantee applies while the project remains experimental.

## Scope Notes

Spaceman has broad Accessibility permission and uses private `_AXUIElementGetWindow`. The local
control socket and lock are mode `0600`, and `window-memory.json` is mode `0600`. There is no
telemetry; stamped release builds check Anomaly's release service (`anoma.ly/release/spaceman`) for
updates and install only archives whose SHA-256 and notarized Developer ID signature check out. See
[Package boundaries and contracts](docs/interface.md) and the
[security and privacy guide](https://github.com/anomalyco/spaceman/blob/dev/docs/security-and-privacy.md)
for the current data model.
