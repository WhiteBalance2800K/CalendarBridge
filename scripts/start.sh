#!/bin/bash
set -euo pipefail
STAGED="$HOME/Library/Application Support/CalendarBridge/local.calendarbridge.agent.plist"
PLIST="$HOME/Library/LaunchAgents/local.calendarbridge.agent.plist"
APP="$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge"
if [ ! -f "$STAGED" ]; then
  printf '请先执行 bash scripts/install.sh。\n' >&2
  exit 1
fi
"$APP" validate-config
if launchctl print "gui/$(id -u)/local.calendarbridge.agent" >/dev/null 2>&1; then
  printf '后台服务已经运行。\n'
else
  mkdir -p "$HOME/Library/LaunchAgents"
  cp "$STAGED" "$PLIST"
  chmod 600 "$PLIST"
  launchctl enable "gui/$(id -u)/local.calendarbridge.agent"
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  printf '已启动后台任务执行。日志：~/Library/Application Support/CalendarBridge/logs/\n'
fi
