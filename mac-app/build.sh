#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$ROOT_DIR/.." && pwd)/Amkette XS Flow.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

mkdir -p /tmp/amkette-clang-cache /tmp/amkette-swift-cache
export CLANG_MODULE_CACHE_PATH="/tmp/amkette-clang-cache"
export TMPDIR="/tmp"

echo "Compiling AmketteXSFlow (arm64)..."
swiftc \
  -O \
  -swift-version 5 \
  -parse-as-library \
  -module-cache-path "/tmp/amkette-swift-cache" \
  -target arm64-apple-macos13.0 \
  -framework AppKit \
  -framework WebKit \
  -framework IOKit \
  -framework CoreGraphics \
  -framework ApplicationServices \
  "$ROOT_DIR/Sources/Models.swift" \
  "$ROOT_DIR/Sources/HIDMonitor.swift" \
  "$ROOT_DIR/Sources/EventEngine.swift" \
  "$ROOT_DIR/Sources/AppDelegate.swift" \
  "$ROOT_DIR/Sources/main.swift" \
  -o "$MACOS_DIR/AmketteXSFlow"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/index.html" "$RES_DIR/index.html"
if [ -f "$ROOT_DIR/Resources/AppIcon.icns" ]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$RES_DIR/AppIcon.icns"
fi

echo "Signing app bundle ad-hoc..."
codesign --force --deep --sign - "$APP_DIR"
echo "Built: $APP_DIR"
