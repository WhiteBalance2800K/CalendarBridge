#!/bin/bash
set -euo pipefail
SOURCE="${1:?需要原始 PNG 路径}"
DESTINATION="${2:?需要输出 ICNS 路径}"
ICON_TEMP="$(mktemp -d "${TMPDIR:-/tmp}/calendarbridge-icon.XXXXXX")"
trap 'rm -rf "$ICON_TEMP"' EXIT
ICONSET="$ICON_TEMP/AppIcon.iconset"
mkdir -p "$ICONSET"
# Preserve the original image. These are only standard platform packaging sizes.
for SIZE in 16 32 128 256 512; do
  /usr/bin/sips -z "$SIZE" "$SIZE" "$SOURCE" --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
  DOUBLE=$((SIZE * 2))
  /usr/bin/sips -z "$DOUBLE" "$DOUBLE" "$SOURCE" --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$ICONSET" -o "$DESTINATION"
