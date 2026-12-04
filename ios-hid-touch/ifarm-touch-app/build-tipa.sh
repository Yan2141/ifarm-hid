#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/dist}"
BUILD_DIR="$SCRIPT_DIR/build"
APP_DIR="$BUILD_DIR/Payload/iFarmTouch.app"

rm -rf "$BUILD_DIR"
mkdir -p "$APP_DIR" "$OUT_DIR"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "[iFarmTouch] Using iOS SDK: $SDK_PATH"

xcrun --sdk iphoneos clang++ \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=14.0 \
    -std=c++17 \
    -fobjc-arc \
    -O2 \
    -I"$ROOT_DIR/common" \
    -framework Foundation \
    -framework UIKit \
    -framework CoreGraphics \
    -framework AVFoundation \
    "$ROOT_DIR/common/IFarmHidTouchCore.mm" \
    "$SCRIPT_DIR/main.mm" \
    -o "$APP_DIR/iFarmTouch"

cp "$SCRIPT_DIR/Info.plist" "$APP_DIR/Info.plist"

if command -v ldid >/dev/null 2>&1; then
    echo "[iFarmTouch] Signing with ldid + TrollStore entitlements..."
    ldid -S"$SCRIPT_DIR/entitlements.plist" "$APP_DIR/iFarmTouch"
else
    echo "[iFarmTouch] WARNING: ldid not found, falling back to codesign ad-hoc"
    codesign --force --sign - --entitlements "$SCRIPT_DIR/entitlements.plist" "$APP_DIR/iFarmTouch"
fi

rm -f "$OUT_DIR/iFarmTouch.tipa"
(cd "$BUILD_DIR" && zip -qr "$OUT_DIR/iFarmTouch.tipa" Payload)

echo "[OK] Built TrollStore package: $OUT_DIR/iFarmTouch.tipa"
ls -lh "$OUT_DIR/iFarmTouch.tipa"
