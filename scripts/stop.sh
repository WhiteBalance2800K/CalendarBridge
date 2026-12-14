#!/bin/bash
set -euo pipefail
SERVICE="gui/$(id -u)/local.calendarbridge.agent"
# Disable future login autostart as well, preserving the installed definition.
launchctl disable "$SERVICE"
if launchctl print "$SERVICE" >/dev/null 2>&1; then
  launchctl bootout "$SERVICE"
  printf '后台服务已停止；日历、配置和执行记录均保留。\n'
else
  printf '后台服务未运行。\n'
fi
