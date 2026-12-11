#!/bin/bash
set -euo pipefail

# CFBundleShortVersionString = <base>-<date>-<time>, e.g. 1.0.1-20261211-1302.
# CFBundleVersion stays a plain incrementing integer, so the UI never shows the
# timestamp twice.
#
# Usage: ./Scripts/stamp_version.sh [<base-version>]
#
#   base-version  defaults to the numeric part already in project.yml (e.g. 1.0.1)

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_YML="${PROJECT_DIR}/project.yml"

CURRENT="$(grep "MARKETING_VERSION:" "$PROJECT_YML" | head -1 | sed 's/.*: *"//; s/".*//')"
BASE="${1:-$(printf '%s' "$CURRENT" | sed 's/[^0-9.].*//')}"
BASE="${BASE:-1.0.0}"

PREV_BUILD="$(grep "CURRENT_PROJECT_VERSION:" "$PROJECT_YML" | head -1 | sed 's/.*: *"//; s/".*//')"
if [[ "$PREV_BUILD" =~ ^[0-9]+$ ]]; then
    BUILD=$((PREV_BUILD + 1))
else
    BUILD=2
fi

VERSION="${BASE}-$(date +%Y%m%d)-$(date +%H%M)"

cd "$PROJECT_DIR"
sed -i '' "s/MARKETING_VERSION: \".*\"/MARKETING_VERSION: \"${VERSION}\"/" "$PROJECT_YML"
sed -i '' "s/CURRENT_PROJECT_VERSION: \".*\"/CURRENT_PROJECT_VERSION: \"${BUILD}\"/" "$PROJECT_YML"

if command -v xcodegen &> /dev/null; then
    xcodegen generate > /dev/null 2>&1
fi

echo "Version: ${VERSION} (build ${BUILD})"
