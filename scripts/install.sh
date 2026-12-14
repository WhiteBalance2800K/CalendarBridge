#!/bin/bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUPPORT="$HOME/Library/Application Support/CalendarBridge"
APP="$HOME/Applications/CalendarBridge.app"
PLIST="$SUPPORT/local.calendarbridge.agent.plist"
if launchctl print "gui/$(id -u)/local.calendarbridge.agent" >/dev/null 2>&1; then
  printf '服务正在运行。先执行 bash scripts/stop.sh，再安装更新。\n' >&2
  exit 1
fi
bash "$PROJECT_ROOT/scripts/build.sh"
umask 077
mkdir -p "$HOME/Applications" "$SUPPORT/logs"
/usr/bin/ditto "$PROJECT_ROOT/dist/CalendarBridge.app" "$APP"
if [ ! -f "$SUPPORT/config.json" ]; then
  CODEX_BIN="$(command -v codex || true)"
  if [ -z "$CODEX_BIN" ]; then
    printf '找不到 codex。请先在此终端确认 command -v codex 可用。\n' >&2
    exit 1
  fi
  "$APP/Contents/MacOS/calendarbridge" init-config --codex "$CODEX_BIN"
fi
"$APP/Contents/MacOS/calendarbridge" validate-config
# plistlib escapes spaces, Unicode, XML metacharacters and paths correctly.
/usr/bin/env python3 - "$APP" "$SUPPORT" "$PLIST" <<'PY'
import os, plistlib, sys
app, support, destination = sys.argv[1:]
plist = {
    'Label': 'local.calendarbridge.agent',
    'ProgramArguments': [app + '/Contents/MacOS/calendarbridge', 'watch', '--config', support + '/config.json', '--execute'],
    'RunAtLoad': True,
    'KeepAlive': {'SuccessfulExit': False},
    'ThrottleInterval': 30,
    'ProcessType': 'Background',
    'StandardOutPath': support + '/logs/agent.log',
    'StandardErrorPath': support + '/logs/agent-error.log',
    'EnvironmentVariables': {'PATH': '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin', 'PYTHONUNBUFFERED': '1'},
}
with open(destination, 'wb') as stream:
    plistlib.dump(plist, stream)
os.chmod(destination, 0o600)
PY
/usr/bin/plutil -lint "$PLIST"
# Keep the service definition staged until the user explicitly enables it via start.sh.
# An older enabled plist is removed during an explicit reinstall after stop.sh.
if [ -f "$HOME/Library/LaunchAgents/local.calendarbridge.agent.plist" ]; then
  rm "$HOME/Library/LaunchAgents/local.calendarbridge.agent.plist"
fi
printf '已安装，尚未启动后台执行。现有配置和运行记录均已保留。\n'
printf '下一步：\n  "%s/Contents/MacOS/calendarbridge" authorize\n' "$APP"
printf '  "%s/Contents/MacOS/calendarbridge" calendars\n' "$APP"
printf '  "%s/Contents/MacOS/calendarbridge" once\n' "$APP"
printf '确认预览后启动：bash "%s/scripts/start.sh"\n' "$PROJECT_ROOT"
