#!/bin/bash
# Rebuild a complete AppIcon.icns (16 → 1024) after a Release build.
#
# actool only emits 16/16@2x/128/128@2x into AppIcon.icns for this project,
# which makes the large icons (Get Info, Dock magnification) upscale from 256px.
# This script assembles all ten renditions with iconutil, drops the result into
# the built bundle and re-signs it so the signature stays valid.
#
# Usage: Scripts/make_icns.sh [path/to/ImmiCloud.app]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/build/Build/Products/Release/ImmiCloud.app}"
SRC="$ROOT/ImmiCloud/Assets.xcassets/AppIcon.appiconset"
WORK="$(mktemp -d)/AppIcon.iconset"
IDENTITY="ImmiCloud Local"

mkdir -p "$WORK"
for f in icon_16x16.png icon_16x16@2x.png icon_32x32.png icon_32x32@2x.png \
         icon_128x128.png icon_128x128@2x.png icon_256x256.png icon_256x256@2x.png \
         icon_512x512.png icon_512x512@2x.png; do
    cp "$SRC/$f" "$WORK/$f"
done

iconutil -c icns "$WORK" -o "$WORK/AppIcon.icns"
cp "$WORK/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign "$IDENTITY" \
    --entitlements "$ROOT/ImmiCloud/ImmiCloud.entitlements" "$APP"
codesign --verify --strict "$APP"

echo "AppIcon.icns replaced ($(ls -l "$APP/Contents/Resources/AppIcon.icns" | awk '{print $5}') bytes) and bundle re-signed."
