#!/bin/bash
# Builds one dylib from three parts: grid (LG*), switcher (LC*), updater (LCUpdater*/LCS*).
# Prefixes do not overlap, so no symbols collide.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p logs build dist

main() {
  date -u '+Build started %Y-%m-%dT%H:%M:%SZ'
  export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
  xcodebuild -version
  SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
  VERSION="$(tr -d '[:space:]' < VERSION 2>/dev/null || true)"
  [[ -n "$VERSION" ]] || { echo "BLOCKED: VERSION file is missing or empty."; exit 2; }
  NAME="LCStrengthen_v${VERSION}"
  OUTPUT="$PROJECT_DIR/build/${NAME}.dylib"
  # 切换器模块分成两个文件存放（Web 上传单文件体积受限），这里拼回一个编译单元。
  # 拼接是纯文本还原，等价于原来的 LCSwitcherKit.m。
  cat Sources/LCSwitcherKit.m Sources/LCSwitcherKit.tail.m > build/LCSwitcherKit.joined.m
  set -x
  xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -isysroot "$SDK_PATH" \
    -DLCSTRENGTHEN_VERSION="\"${VERSION}\"" \
    -dynamiclib -fobjc-arc -fblocks -O2 -g -Wall -Wextra \
    -Wno-unused-parameter -Wno-deprecated-declarations \
    -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
    -framework PhotosUI -framework LocalAuthentication -framework CoreHaptics \
    -framework ImageIO -framework AVKit -framework AVFoundation \
    -framework UniformTypeIdentifiers -lz \
    -I Sources -I Sources/Updater \
    -install_name "@rpath/${NAME}.dylib" \
    -Wl,-undefined,error \
    Sources/LCGridKit.m build/LCSwitcherKit.joined.m \
    Sources/Updater/*.m -o "$OUTPUT"
  codesign --force --sign "${LCSTRENGTHEN_SIGN_IDENTITY:--}" --timestamp=none "$OUTPUT"
  codesign --verify --strict --verbose=2 "$OUTPUT"
  file "$OUTPUT"
  xcrun lipo -archs "$OUTPUT"
  xcrun otool -L "$OUTPUT"
  xcrun otool -l "$OUTPUT" > logs/macho-load-commands.log
  python3 scripts/verify_macho.py "$OUTPUT"
  shasum -a 256 "$OUTPUT"
  cp "$OUTPUT" "dist/${NAME}.dylib"
  ln -sfn "${NAME}.dylib" dist/LCStrengthen.dylib
  set +x
  echo "BUILD VERIFIED -> dist/${NAME}.dylib"
}

main 2>&1 | tee logs/build.log
