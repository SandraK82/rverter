#!/bin/bash
set -e

APP_NAME="rverter"
BUILD_DIR=".build"
APP_BUNDLE="$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

echo "Building $APP_NAME..."
swift build -c release 2>&1

echo "Creating app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS" "$RESOURCES"

# Copy binary
cp "$BUILD_DIR/release/$APP_NAME" "$MACOS/$APP_NAME"

# Copy Info.plist
cp Info.plist "$CONTENTS/Info.plist"

# Create PkgInfo
echo -n "APPL????" > "$CONTENTS/PkgInfo"

# Copy Python tools
cp -r tools "$RESOURCES/tools" 2>/dev/null || true

echo ""
echo "Built: $(pwd)/$APP_BUNDLE"
echo "Run:   open $APP_BUNDLE"
