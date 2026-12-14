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

xcrun --sdk iphoneos clang \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=14.0 \
    -fobjc-arc \
    -O2 \
    -I"$ROOT_DIR/common" \
    -c "$ROOT_DIR/common/IFarmH264Server.m" \
    -o "$LIB_DIR/IFarmH264Server.o"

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

ar rcs "$LIB_DIR/libIFarmHidTouch.a" "$LIB_DIR/IFarmHidTouchCore.o" "$LIB_DIR/IFarmH264Server.o" "$LIB_DIR/FBHidTouchBootstrap.o"
ls -lh "$LIB_DIR/libIFarmHidTouch.a"

# 2. Tải Appium WebDriverAgent
echo "[WDA-HID] Cloning appium/WebDriverAgent ($WDA_REF)..."
git clone --depth 1 --branch "$WDA_REF" https://github.com/appium/WebDriverAgent.git "$WDA_DIR"

# 3. Build WebDriverAgentRunner và force-load libIFarmHidTouch.a thẳng vào WebDriverAgentLib
#    - IPHONEOS_DEPLOYMENT_TARGET=14.0: tương thích cả iOS 14.x lẫn iOS 15.x/16.x
#    - -Wl,-dead_strip_dylibs: tránh Xcode 16 link thừa libXCTestSwiftSupport.dylib (gây crash OBJC 0x1 trên iOS 14)
echo "[WDA-HID] Building WebDriverAgentRunner with embedded HID Touch 60Hz server (iOS 14.0+)..."
xcodebuild build-for-testing \
    -project "$WDA_DIR/WebDriverAgent.xcodeproj" \
    -scheme WebDriverAgentRunner \
    -destination 'generic/platform=iOS' \
    -configuration Release \
    -derivedDataPath "$DERIVED_DIR" \
    IPHONEOS_DEPLOYMENT_TARGET=14.0 \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    AD_HOC_CODE_SIGNING_ALLOWED=YES \
    OTHER_LDFLAGS="\$(inherited) -Wl,-dead_strip_dylibs -lc++ -framework UIKit -framework Foundation -framework CoreGraphics -framework Accelerate -framework VideoToolbox -framework CoreVideo -framework CoreMedia -framework MediaToolbox -framework IOSurface -framework QuartzCore -Wl,-force_load,$LIB_DIR/libIFarmHidTouch.a"

RUNNER_APP="$DERIVED_DIR/Build/Products/Release-iphoneos/WebDriverAgentRunner-Runner.app"
if [ ! -d "$RUNNER_APP" ]; then
    echo "[WDA-HID] ERROR: WebDriverAgentRunner-Runner.app not found!"
    exit 1
fi

# 3b. Dọn các framework Swift Testing của Xcode 16 gây crash (Namespace OBJC, Code 0x1) trên iOS 14.x
#     WebDriverAgentRunner là thuần Objective-C/C++ nên không cần libXCTestSwiftSupport.dylib hay Testing.framework.
echo "[WDA-HID] Stripping Xcode 16 Swift Testing artifacts for iOS 14 compatibility..."
rm -rf "$RUNNER_APP/Frameworks/libXCTestSwiftSupport.dylib" \
       "$RUNNER_APP/Frameworks/Testing.framework"

# 3c. Nhúng libswift_Concurrency.dylib (Swift Concurrency back-deployment) cho iOS 14.x
#     Trên iOS 15+, dyld tự ưu tiên bản hệ thống (/usr/lib/swift/libswift_Concurrency.dylib).
#     Trên iOS 14.x chưa có sẵn trong OS, nên XCTestCore cần bản nhúng tại @rpath/libswift_Concurrency.dylib.
DEV_DIR="$(xcode-select -p)"
SWIFT_CONC_DYLIB=""
for candidate in \
    "$DEV_DIR/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift-5.5/iphoneos/libswift_Concurrency.dylib" \
    "$DEV_DIR/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos/libswift_Concurrency.dylib"
do
    if [ -f "$candidate" ]; then
        SWIFT_CONC_DYLIB="$candidate"
        break
    fi
done
if [ -z "$SWIFT_CONC_DYLIB" ]; then
    SWIFT_CONC_DYLIB="$(find "$DEV_DIR" -name "libswift_Concurrency.dylib" -path "*/iphoneos/*" 2>/dev/null | head -n 1 || true)"
fi
if [ -n "$SWIFT_CONC_DYLIB" ] && [ -f "$SWIFT_CONC_DYLIB" ]; then
    echo "[WDA-HID] Embedding iOS 14 Swift Concurrency back-deploy dylib: $SWIFT_CONC_DYLIB"
    mkdir -p "$RUNNER_APP/Frameworks"
    cp -f "$SWIFT_CONC_DYLIB" "$RUNNER_APP/Frameworks/libswift_Concurrency.dylib"
    ls -lh "$RUNNER_APP/Frameworks/libswift_Concurrency.dylib"
else
    echo "[WDA-HID] ERROR: Could not find iphoneos libswift_Concurrency.dylib in $DEV_DIR!"
    exit 1
fi

# Đảm bảo WebDriverAgentRunner không còn LC_LOAD_DYLIB cứng tới libXCTestSwiftSupport.dylib
RUNNER_XCTEST_BIN="$RUNNER_APP/PlugIns/WebDriverAgentRunner.xctest/WebDriverAgentRunner"
if [ -f "$RUNNER_XCTEST_BIN" ]; then
    if otool -L "$RUNNER_XCTEST_BIN" | grep -q "libXCTestSwiftSupport.dylib"; then
        echo "[WDA-HID] Converting remaining libXCTestSwiftSupport.dylib load command to LC_LOAD_WEAK_DYLIB..."
        python3 - "$RUNNER_XCTEST_BIN" <<'PYEOF'
import struct, sys
p = sys.argv[1]
data = bytearray(open(p, "rb").read())
assert struct.unpack_from("<I", data, 0)[0] == 0xFEEDFACF, "Expected arm64 Mach-O"
ncmds = struct.unpack_from("<I", data, 16)[0]
off = 32
patched = 0
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from("<II", data, off)
    if cmd == 0xC:  # LC_LOAD_DYLIB
        name_off = struct.unpack_from("<I", data, off + 8)[0]
        raw = bytes(data[off + name_off:off + cmdsize]).split(b"\x00", 1)[0]
        if b"libXCTestSwiftSupport.dylib" in raw or b"Testing.framework" in raw:
            struct.pack_into("<I", data, off, 0x80000018)  # LC_LOAD_WEAK_DYLIB
            patched += 1
    off += cmdsize
open(p, "wb").write(data)
print(f"[WDA-HID] Patched {patched} load command(s) to LC_LOAD_WEAK_DYLIB")
PYEOF
    fi
    echo "[WDA-HID] Verifying WebDriverAgentRunner linked dylibs & minOS:"
    otool -L "$RUNNER_XCTEST_BIN"
    vtool -show-build "$RUNNER_XCTEST_BIN" || true
fi

# Kiểm tra chắc chắn symbol IFarmHidTouchServer đã được nhúng vào WebDriverAgentLib
WDA_LIB="$RUNNER_APP/PlugIns/WebDriverAgentRunner.xctest/Frameworks/WebDriverAgentLib.framework/WebDriverAgentLib"
if [ -f "$WDA_LIB" ]; then
    echo "[WDA-HID] Verifying embedded HID & H264 symbols in WebDriverAgentLib..."
    nm -gU "$WDA_LIB" | grep -E "IFarmHidTouchServer|IFarmH264Server|IFarmWdaHidAutoStart" | head -n 12 || true
    vtool -show-build "$WDA_LIB" || true
fi

# 4. Đóng gói bản Unsigned IPA (dọn sạch .dSYM & _CodeSignature để TrollStore / Sideloadly ký mượt)
PKG_UNSIGNED="$WORK_DIR/pkg-unsigned"
mkdir -p "$PKG_UNSIGNED/Payload"
cp -R "$RUNNER_APP" "$PKG_UNSIGNED/Payload/"
find "$PKG_UNSIGNED/Payload" -name "*.dSYM" -exec rm -rf {} + 2>/dev/null || true
find "$PKG_UNSIGNED/Payload" -name "_CodeSignature" -exec rm -rf {} + 2>/dev/null || true
rm -f "$OUT_DIR/WDA-HID-Unsigned.ipa"
(cd "$PKG_UNSIGNED" && zip -qr "$OUT_DIR/WDA-HID-Unsigned.ipa" Payload)

# 5. Ký TrollStore entitlements bằng ldid lên binary của WDA và đóng gói WDA-HID-TrollStore.tipa
PKG_TIPA="$WORK_DIR/pkg-tipa"
mkdir -p "$PKG_TIPA/Payload"
cp -R "$RUNNER_APP" "$PKG_TIPA/Payload/"
find "$PKG_TIPA/Payload" -name "*.dSYM" -exec rm -rf {} + 2>/dev/null || true
find "$PKG_TIPA/Payload" -name "_CodeSignature" -exec rm -rf {} + 2>/dev/null || true

TIPA_APP="$PKG_TIPA/Payload/WebDriverAgentRunner-Runner.app"
if command -v ldid >/dev/null 2>&1; then
    echo "[WDA-HID] Signing Runner + XCTest + WebDriverAgentLib with ldid + TrollStore entitlements..."
    for target in \
        "$TIPA_APP/WebDriverAgentRunner-Runner" \
        "$TIPA_APP/PlugIns/WebDriverAgentRunner.xctest/WebDriverAgentRunner" \
        "$TIPA_APP/PlugIns/WebDriverAgentRunner.xctest/Frameworks/WebDriverAgentLib.framework/WebDriverAgentLib"
    do
        if [ -f "$target" ]; then
            ldid -S"$SCRIPT_DIR/wda-entitlements.plist" "$target"
        fi
    done
else
    echo "[WDA-HID] WARNING: ldid not found; TrollStore package needs ldid on macOS."
fi

rm -f "$OUT_DIR/WDA-HID-TrollStore.tipa"
(cd "$PKG_TIPA" && zip -qr "$OUT_DIR/WDA-HID-TrollStore.tipa" Payload)

echo "[OK] Built packages:"
ls -lh "$OUT_DIR/WDA-HID-TrollStore.tipa" "$OUT_DIR/WDA-HID-Unsigned.ipa"
