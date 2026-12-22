#!/usr/bin/env bash
# 构建未签名 IPA（需 macOS + Xcode）。产物 build/SignKeeper-unsigned.ipa
set -euo pipefail
cd "$(dirname "$0")"
PROJECT="SignKeeper.xcodeproj"
SCHEME="SignKeeper"
BUILD_DIR="${BUILD_DIR:-./build}"
DERIVED="${BUILD_DIR}/DerivedData"
IPA_PATH="${BUILD_DIR}/SignKeeper-unsigned.ipa"
command -v xcodebuild >/dev/null 2>&1 || { echo "需要 macOS + Xcode" >&2; exit 1; }
xcodebuild -version
mkdir -p "$BUILD_DIR"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -sdk iphoneos -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO OTHER_SWIFT_FLAGS="-file-prefix-map $PWD=. -debug-prefix-map $PWD=." OTHER_CFLAGS="-ffile-prefix-map=$PWD=."
APP="$DERIVED/Build/Products/Release-iphoneos/$SCHEME.app"
[ -d "$APP" ] || { echo "产物不存在: $APP" >&2; exit 1; }
# strip 调试符号，去掉构建机路径等痕迹（未签名包，签名时由签名工具处理）
strip -S "$APP/$SCHEME" 2>/dev/null || true
PAYLOAD_DIR="$(mktemp -d)"; trap 'rm -rf "$PAYLOAD_DIR"' EXIT
mkdir -p "$PAYLOAD_DIR/Payload"; cp -R "$APP" "$PAYLOAD_DIR/Payload/"
rm -f "$IPA_PATH"
(cd "$PAYLOAD_DIR" && zip -qr "$OLDPWD/$IPA_PATH" Payload)
echo "已生成: $IPA_PATH"; ls -lh "$IPA_PATH"
