# Changelog

## 0.2.1

- Update SwiftNIO HTTP/2 to 1.45.0.
- Audit the SwiftPM lockfile on pull requests, pushes to `main`, and a weekly schedule. Install Trivy before checking out source and disable credential persistence during installer checkout.
- Pin workflow checkouts to the Node 24 release of `actions/checkout`.

## 0.2.0

- Install the native LaunchAgent executable in a separate release directory so rebuilding the checkout leaves the running service intact.
- Preserve LaunchAgent server options during upgrades. Verify Reminders access with an authenticated MCP read and restore the prior registration if verification fails.
- Build locally from immutable source-only GitHub releases.
- Make the MCP due-date regression test verify local midnight across time zones.
