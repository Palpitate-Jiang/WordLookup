#!/bin/bash
# 构建并安装 WordLookup 到 ~/Applications
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="WordLookup"
BUILD="build/${APP_NAME}.app"
DEST="$HOME/Applications/${APP_NAME}.app"

echo "==> 清理旧构建"
rm -rf "$BUILD"
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources"

echo "==> 编译 Swift"
swiftc -O -swift-version 5 \
  -framework Cocoa -framework AVFoundation -framework Security -framework Vision \
  src/main.swift \
  -o "$BUILD/Contents/MacOS/${APP_NAME}"

echo "==> 组装 bundle"
cp Info.plist "$BUILD/Contents/Info.plist"
printf 'APPL????' > "$BUILD/Contents/PkgInfo"
if [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$BUILD/Contents/Resources/AppIcon.icns"
fi

# 用固定的自签名证书：ad-hoc 签名每次编译 CDHash 都变，macOS 会当成新程序，
# 辅助功能授权每次重编都要重新勾一遍。固定证书后授权可长期复用。
SIGN_ID="WordLookup Local"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  echo "==> 签名（${SIGN_ID}）"
  codesign --force --sign "$SIGN_ID" --identifier com.jiang.wordlookup "$BUILD" 2>&1 \
    | grep -v "replacing existing signature" || true
else
  echo "==> 签名（ad-hoc，未找到 '${SIGN_ID}' 证书）"
  codesign --force --deep --sign - --identifier com.jiang.wordlookup "$BUILD" 2>&1 \
    | grep -v "replacing existing signature" || true
fi

echo "==> 安装到 ~/Applications"
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
cp -R "$BUILD" "$DEST"

echo "==> 注册到 LaunchServices"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREG" -f "$DEST"
/System/Library/CoreServices/pbs -flush 2>/dev/null || true
/System/Library/CoreServices/pbs -update 2>/dev/null || true

echo "==> 完成：$DEST"
