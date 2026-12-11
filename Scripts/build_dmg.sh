#!/bin/bash
set -euo pipefail

# Build a distributable DMG for ImmiCloud.
#
# Usage: ./Scripts/build_dmg.sh [--skip-build] [--skip-tests]
#
#   --skip-build   Reuse build/Build/Products/Release/ImmiCloud.app (fails if it is
#                  older than the newest source file, so an old binary cannot ship)
#   --skip-tests   Do not run the unit tests before packaging
#
# Output: build/ImmiCloud-<version>.dmg
#
# Requires: brew install create-dmg, xcodegen

APP_NAME="ImmiCloud"
BUILD_DIR="build"
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SKIP_BUILD=false
SKIP_TESTS=false
XCODEBUILD_ARGS=(
    -project "${APP_NAME}.xcodeproj"
    -scheme "${APP_NAME}"
    -derivedDataPath "${BUILD_DIR}"
    CODE_SIGN_IDENTITY="ImmiCloud Local"
    CODE_SIGN_STYLE=Manual
    DEVELOPMENT_TEAM=""
    CODE_SIGNING_REQUIRED=YES
)

cd "$PROJECT_DIR"

for arg in "$@"; do
    case "$arg" in
        --skip-build) SKIP_BUILD=true ;;
        --skip-tests) SKIP_TESTS=true ;;
        *) echo "Unknown argument: $arg"; exit 1 ;;
    esac
done

if ! command -v create-dmg &> /dev/null; then
    echo "Error: create-dmg not found. Install with: brew install create-dmg"
    exit 1
fi

mkdir -p "$BUILD_DIR"
LOG="${BUILD_DIR}/build_dmg.log"
: > "$LOG"

step() { echo "$1"; echo "== $1 ==" >> "$LOG"; }

# Any xcodebuild failure must abort the run AND be visible in the console. The previous
# version piped every invocation through `grep … || true`, which reported success after a
# failed build and then packaged whatever stale .app happened to be lying in build/.
run_xcodebuild() {
    local label="$1"
    shift
    if ! xcodebuild "$@" >> "$LOG" 2>&1; then
        echo "Error: ${label} failed. Last errors from ${LOG}:"
        grep -E "error:|BUILD FAILED|TEST FAILED" "$LOG" | tail -20 || true
        exit 1
    fi
}

echo "============================================"
echo "  ${APP_NAME} DMG Builder"
echo "============================================"

if [ "$SKIP_BUILD" = false ]; then
    step "[1/6] Regenerating Xcode project"
    if command -v xcodegen &> /dev/null; then
        xcodegen generate >> "$LOG" 2>&1
    else
        echo "  Warning: xcodegen not found, using the existing project file"
    fi

    step "[2/6] Running tests"
    if [ "$SKIP_TESTS" = false ]; then
        run_xcodebuild "tests" "${XCODEBUILD_ARGS[@]}" -configuration Debug test
        echo "  Tests passed"
    else
        echo "  Skipped (--skip-tests)"
    fi

    step "[3/6] Building Release"
    run_xcodebuild "release build" "${XCODEBUILD_ARGS[@]}" -configuration Release build
    # The generated .icns is not produced by xcodebuild; without this the bundle keeps
    # whatever icon it had (or none).
    if [ -x "Scripts/make_icns.sh" ]; then
        Scripts/make_icns.sh >> "$LOG" 2>&1
    fi
else
    step "[1-3/6] Reusing existing build (--skip-build)"
fi

APP_PATH="${BUILD_DIR}/Build/Products/Release/${APP_NAME}.app"

if [ ! -d "$APP_PATH" ]; then
    echo "Error: app not found at ${APP_PATH}. Run without --skip-build."
    exit 1
fi

# Refuse to ship a binary older than the sources it claims to contain.
if [ "$SKIP_BUILD" = true ]; then
    newest_source=$(find ImmiCloud -name '*.swift' -newer "${APP_PATH}/Contents/MacOS/${APP_NAME}" -print -quit)
    if [ -n "$newest_source" ]; then
        echo "Error: ${APP_PATH} is older than ${newest_source}."
        echo "Rebuild without --skip-build."
        exit 1
    fi
fi

step "[4/6] Reading version"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo "0.0.0")
BUILD_NUM=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo "0")
DMG_NAME="${APP_NAME}-${VERSION}.dmg"
DMG_PATH="${BUILD_DIR}/${DMG_NAME}"
echo "  Version: ${VERSION} (build ${BUILD_NUM})"

step "[5/6] Preparing DMG assets"
rm -f "$DMG_PATH"
BACKGROUND="${PROJECT_DIR}/images/dmg-background.png"
# Use the icon that actually shipped inside the bundle — the previous script pointed at
# images/ImmiCloud.icns, which never existed, so the volume silently had no icon.
VOL_ICON="${APP_PATH}/Contents/Resources/AppIcon.icns"

CREATE_DMG_ARGS=(
    --volname "${APP_NAME}"
    --window-pos 200 120
    --window-size 640 360
    --icon-size 128
    --icon "${APP_NAME}.app" 200 170
    --app-drop-link 480 170
    --no-internet-enable
    --hide-extension "${APP_NAME}.app"
)

STYLED=true
if [ -f "$BACKGROUND" ]; then
    CREATE_DMG_ARGS+=(--background "$BACKGROUND")
else
    STYLED=false
fi
if [ -f "$VOL_ICON" ]; then
    CREATE_DMG_ARGS+=(--volicon "$VOL_ICON")
else
    STYLED=false
fi

if [ "$STYLED" = true ]; then
    step "[6/6] Creating styled DMG"
else
    step "[6/6] Creating DMG (no background image / volume icon available)"
fi

create-dmg "${CREATE_DMG_ARGS[@]}" "$DMG_PATH" "$APP_PATH"

# Set the Finder icon on the .dmg itself, when we have one.
if [ -f "$VOL_ICON" ]; then
    osascript <<APPLESCRIPT >> "$LOG" 2>&1 || true
use framework "AppKit"
use scripting additions
set iconImage to current application's NSImage's alloc()'s initWithContentsOfFile:"${VOL_ICON}"
current application's NSWorkspace's sharedWorkspace()'s setIcon:iconImage forFile:"${DMG_PATH}" options:0
APPLESCRIPT
fi

DMG_SIZE=$(du -h "$DMG_PATH" | cut -f1)
echo ""
echo "============================================"
echo "  DMG created"
echo "  Path:    ${DMG_PATH}"
echo "  Size:    ${DMG_SIZE}"
echo "  Version: ${VERSION} (build ${BUILD_NUM})"
echo "============================================"
echo "Log: ${LOG}"
