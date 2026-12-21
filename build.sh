#!/bin/bash
# 构建并安装 WordLookup 到 ~/Applications
#
# 用法：
#   ./build.sh               构建当前架构 + 本地证书签名 + 安装到 ~/Applications
#   PACKAGE=1 ./build.sh     发布打包：通用二进制（arm64 + x86_64）+ ad-hoc 签名，
#                            只产出 build/WordLookup.app，不安装、不碰钥匙串授权
#   UNIVERSAL=1 ./build.sh   强制通用二进制（其他流程不变）
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="WordLookup"
BUILD="build/${APP_NAME}.app"
DEST="$HOME/Applications/${APP_NAME}.app"
PACKAGE="${PACKAGE:-0}"
UNIVERSAL="${UNIVERSAL:-$PACKAGE}"
MIN_MACOS="${MIN_MACOS:-11.0}"

SWIFT_FLAGS=(-O -swift-version 5 -framework Cocoa -framework AVFoundation -framework Security -framework Vision)

echo "==> 清理旧构建"
rm -rf "$BUILD"
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources"

echo "==> 编译 Swift（macOS ${MIN_MACOS}+）"
if [ "$UNIVERSAL" = "1" ]; then
  mkdir -p build/slices
  for ARCH in arm64 x86_64; do
    echo "    - ${ARCH}"
    swiftc "${SWIFT_FLAGS[@]}" -target "${ARCH}-apple-macos${MIN_MACOS}" src/main.swift \
      -o "build/slices/${APP_NAME}-${ARCH}"
  done
  lipo -create "build/slices/${APP_NAME}-arm64" "build/slices/${APP_NAME}-x86_64" \
    -output "$BUILD/Contents/MacOS/${APP_NAME}"
  rm -rf build/slices
  lipo -info "$BUILD/Contents/MacOS/${APP_NAME}"
else
  HOST_ARCH="$(uname -m)"
  echo "    - ${HOST_ARCH}"
  swiftc "${SWIFT_FLAGS[@]}" -target "${HOST_ARCH}-apple-macos${MIN_MACOS}" src/main.swift \
    -o "$BUILD/Contents/MacOS/${APP_NAME}"
fi

echo "==> 组装 bundle"
cp Info.plist "$BUILD/Contents/Info.plist"
printf 'APPL????' > "$BUILD/Contents/PkgInfo"
if [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$BUILD/Contents/Resources/AppIcon.icns"
fi

# 本地构建：用固定的自签名证书。ad-hoc 签名每次编译 CDHash 都变，macOS 会当成
# 新程序，辅助功能授权每次重编都要重新勾一遍；固定证书后授权可长期复用。
# 发布打包（PACKAGE=1）：统一用 ad-hoc，不依赖任何本机证书。
SIGN_ID="WordLookup Local"
if [ "$PACKAGE" != "1" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  echo "==> 签名（${SIGN_ID}）"
  codesign --force --sign "$SIGN_ID" --identifier com.jiang.wordlookup "$BUILD" 2>&1 \
    | grep -v "replacing existing signature" || true
else
  echo "==> 签名（ad-hoc）"
  codesign --force --deep --sign - --identifier com.jiang.wordlookup "$BUILD" 2>&1 \
    | grep -v "replacing existing signature" || true
fi

if [ "$PACKAGE" = "1" ]; then
  echo "==> 打包模式：跳过安装，产物 ${BUILD}"
  exit 0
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
