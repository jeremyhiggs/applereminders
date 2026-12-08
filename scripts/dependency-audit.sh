#!/usr/bin/env bash
# ABOUTME: Audits the committed SwiftPM dependencies against vulnerability advisories.
set -euo pipefail
cd "$(dirname "$0")/.."
exec trivy fs --scanners vuln --pkg-types library --exit-code 1 Package.resolved
