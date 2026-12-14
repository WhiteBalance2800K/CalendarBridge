#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Reuse full Xcode for XCTest when the system selection points to Command Line Tools.
# This changes only this process and its children, never xcode-select globally.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
for script in scripts/*.sh; do bash -n "$script"; done
swift test
mkdir -p .build/ui-check
xcrun swiftc -parse-as-library -sdk "$(xcrun --show-sdk-path)" -target "$(uname -m)-apple-macos14.0" \
  Sources/CalendarBridge/LogTextView.swift Tests/Fixtures/LogAppearanceCheck.swift -o .build/ui-check/log-appearance
.build/ui-check/log-appearance
bash scripts/build.sh
dist/CalendarBridge.app/Contents/MacOS/calendarbridge --help
