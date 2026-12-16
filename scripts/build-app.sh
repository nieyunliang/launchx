#!/bin/bash
# 构建并组装 dist/LaunchX.app
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP="$REPO/dist/LaunchX.app"
CONTENTS="$APP/Contents"

cd "$REPO"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BIN_DIR/LaunchX" "$CONTENTS/MacOS/LaunchX"
cp "$REPO/resources/Info.plist" "$CONTENTS/Info.plist"
xcrun actool "$REPO/resources/AppIcon.icon" --compile "$CONTENTS/Resources" \
    --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
    --output-partial-info-plist "$BIN_DIR/AppIcon-Info.plist" --output-format human-readable-text

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}' || true)"
codesign --force --sign "${IDENTITY:--}" "$APP"

echo "产出: $APP"
