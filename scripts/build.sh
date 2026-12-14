#!/bin/bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"
# SwiftUI macros and XCTest are bundled with full Xcode, which may differ from
# the global xcode-select choice. Reuse it without changing global settings.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
APP="$PROJECT_ROOT/dist/CalendarBridge.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/calendarbridge" "$APP/Contents/MacOS/calendarbridge"
if [ -f "$PROJECT_ROOT/Assets/AppIcon.png" ]; then
  bash "$PROJECT_ROOT/scripts/make-icon.sh" "$PROJECT_ROOT/Assets/AppIcon.png" "$APP/Contents/Resources/AppIcon.icns"
fi
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.calendarbridge.agent</string>
<key>CFBundleName</key><string>CalendarBridge</string>
<key>CFBundleDisplayName</key><string>CalendarBridge</string>
<key>CFBundleExecutable</key><string>calendarbridge</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.8.3</string>
<key>CFBundleVersion</key><string>13</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSCalendarsFullAccessUsageDescription</key><string>读取专用 AI 任务日历，执行你提交的任务并回写执行状态。</string>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/codesign --verify --strict "$APP"
printf '已构建：%s\n' "$APP"
