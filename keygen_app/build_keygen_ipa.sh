#!/usr/bin/env bash
# 在 macOS + Xcode 27.2 上把 SwiftUI 源码编译成未签名的 iOS IPA（Bundle ID 可覆盖）。
# 不需要 .xcodeproj：直接用 swiftc 产出 arm64 可执行文件 + Info.plist 打包。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$HERE/build"
APP="$BUILD/Payload/Keygen.app"
IPA="$HERE/BotW_Keygen_iOS.ipa"
BID="${BUNDLE_ID:-org.nxnative.botwkeygen}"
VERSION="${APP_VERSION:-1.0.0}"
DISPLAY_NAME="${APP_DISPLAY_NAME:-BotW 授权码}"

echo "== 0) 清理"
rm -rf "$BUILD" "$IPA"
mkdir -p "$APP"

echo "== 1) 检查私钥是否注入"
if grep -q 'xorMaskHex = ""' "$HERE/Sources/EmbeddedKey.swift"; then
  echo "ERROR: EmbeddedKey.swift 里没有私钥掩码（构建时未提供 KEYGEN_PRIV_HEX 吗？）"
  exit 1
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "== 2) swiftc iphoneos arm64 (sdk=$SDK)"
xcrun --sdk iphoneos swiftc \
  -target arm64-apple-ios16.0 \
  -sdk "$SDK" \
  -O -whole-module-optimization -parse-as-library \
  "$HERE/Sources/EmbeddedKey.swift" \
  "$HERE/Sources/KeygenSigner.swift" \
  "$HERE/Sources/KeygenApp.swift" \
  -o "$APP/Keygen" \
  -framework SwiftUI -framework UIKit -framework CryptoKit -framework Foundation

echo "== 3) Info.plist"
cp "$HERE/Info.plist" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BID" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $DISPLAY_NAME" "$APP/Info.plist"

echo "== 4) 打包 IPA"
( cd "$BUILD" && /usr/bin/zip -qry -X "$IPA" Payload )

echo "== 5) 结果"
ls -l "$IPA"
/usr/bin/unzip -l "$IPA"
shasum -a 256 "$IPA"
/usr/bin/otool -l "$APP/Keygen" | grep -A3 LC_BUILD_VERSION | head -20 || true
echo "IPA path: $IPA"
