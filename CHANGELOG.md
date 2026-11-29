# Changelog

## 0.2.0

- Install the native LaunchAgent executable in a separate release directory so rebuilding the checkout leaves the running service intact.
- Preserve LaunchAgent server options during upgrades. Verify Reminders access with an authenticated MCP read and restore the prior registration if verification fails.
- Build locally from immutable source-only GitHub releases. Use mise for Swift checks and LaunchAgent commands.
- Make the MCP due-date regression test verify local midnight across time zones.
