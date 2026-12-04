#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/dist}"
WDA_REF="${WDA_REF:-master}"
WORK_DIR="$SCRIPT_DIR/work"
LIB_DIR="$WORK_DIR/lib"
WDA_DIR="$WORK_DIR/WebDriverAgent"
DERIVED_DIR="$WORK_DIR/DerivedData"

rm -rf "$WORK_DIR"
mkdir -p "$LIB_DIR" "$OUT_DIR"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "[WDA-HID] iOS SDK: $SDK_PATH"

# 1. Biên dịch lõi IFarmHidTouch thành static library ARM64
echo "[WDA-HID] Compiling libIFarmHidTouch.a..."
xcrun --sdk iphoneos clang++ \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=14.0 \
    -std=c++17 \
    -fobjc-arc \
    -O2 \
    -I"$ROOT_DIR/common" \
    -c "$ROOT_DIR/common/IFarmHidTouchCore.mm" \
    -o "$LIB_DIR/IFarmHidTouchCore.o"

xcrun --sdk iphoneos clang++ \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=14.0 \
    -std=c++17 \
    -fobjc-arc \
    -O2 \
    -I"$ROOT_DIR/common" \
    -c "$SCRIPT_DIR/FBHidTouchBootstrap.mm" \
    -o "$LIB_DIR/FBHidTouchBootstrap.o"

ar rcs "$LIB_DIR/libIFarmHidTouch.a" "$LIB_DIR/IFarmHidTouchCore.o" "$LIB_DIR/FBHidTouchBootstrap.o"
ls -lh "$LIB_DIR/libIFarmHidTouch.a"

# 2. Tải Appium WebDriverAgent
echo "[WDA-HID] Cloning appium/WebDriverAgent ($WDA_REF)..."
git clone --depth 1 --branch "$WDA_REF" https://github.com/appium/WebDriverAgent.git "$WDA_DIR"

# 3. Build WebDriverAgentRunner và force-load libIFarmHidTouch.a thẳng vào WebDriverAgentLib
echo "[WDA-HID] Building WebDriverAgentRunner with embedded HID Touch 60Hz server..."
xcodebuild build-for-testing \
    -project "$WDA_DIR/WebDriverAgent.xcodeproj" \
    -scheme WebDriverAgentRunner \
    -destination 'generic/platform=iOS' \
    -configuration Release \
    -derivedDataPath "$DERIVED_DIR" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    AD_HOC_CODE_SIGNING_ALLOWED=YES \
    OTHER_LDFLAGS="\$(inherited) -lc++ -framework UIKit -framework Foundation -Wl,-force_load,$LIB_DIR/libIFarmHidTouch.a"

RUNNER_APP="$DERIVED_DIR/Build/Products/Release-iphoneos/WebDriverAgentRunner-Runner.app"
if [ ! -d "$RUNNER_APP" ]; then
    echo "[WDA-HID] ERROR: WebDriverAgentRunner-Runner.app not found!"
    exit 1
fi

# Kiểm tra chắc chắn symbol IFarmHidTouchServer đã được nhúng vào WebDriverAgentLib
WDA_LIB="$RUNNER_APP/PlugIns/WebDriverAgentRunner.xctest/Frameworks/WebDriverAgentLib.framework/WebDriverAgentLib"
if [ -f "$WDA_LIB" ]; then
    echo "[WDA-HID] Verifying embedded HID symbols in WebDriverAgentLib..."
    nm -gU "$WDA_LIB" | grep -E "IFarmHidTouchServer|IFarmWdaHidAutoStart" | head -n 10 || true
fi

# 4. Đóng gói bản Unsigned IPA (dùng ký chứng chỉ thường nếu cần)
PKG_UNSIGNED="$WORK_DIR/pkg-unsigned"
mkdir -p "$PKG_UNSIGNED/Payload"
cp -R "$RUNNER_APP" "$PKG_UNSIGNED/Payload/"
rm -f "$OUT_DIR/WDA-HID-Unsigned.ipa"
(cd "$PKG_UNSIGNED" && zip -qr "$OUT_DIR/WDA-HID-Unsigned.ipa" Payload)

# 5. Ký TrollStore entitlements bằng ldid và đóng gói WDA-HID-TrollStore.tipa
PKG_TIPA="$WORK_DIR/pkg-tipa"
mkdir -p "$PKG_TIPA/Payload"
cp -R "$RUNNER_APP" "$PKG_TIPA/Payload/"

TIPA_APP="$PKG_TIPA/Payload/WebDriverAgentRunner-Runner.app"
if command -v ldid >/dev/null 2>&1; then
    echo "[WDA-HID] Signing Runner + Frameworks + XCTest with ldid + TrollStore entitlements..."
    find "$TIPA_APP" -type f \( -name "*.dylib" -o -perm +111 \) | while read -r bin; do
        if file "$bin" | grep -q "Mach-O"; then
            ldid -S"$SCRIPT_DIR/wda-entitlements.plist" "$bin"
        fi
    done
else
    echo "[WDA-HID] WARNING: ldid not found; TrollStore package needs ldid on macOS."
fi

rm -f "$OUT_DIR/WDA-HID-TrollStore.tipa"
(cd "$PKG_TIPA" && zip -qr "$OUT_DIR/WDA-HID-TrollStore.tipa" Payload)

echo "[OK] Built packages:"
ls -lh "$OUT_DIR/WDA-HID-TrollStore.tipa" "$OUT_DIR/WDA-HID-Unsigned.ipa"
