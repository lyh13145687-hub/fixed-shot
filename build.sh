#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP_DIR="固定位截图.app"
VERSION="1.3.1"
SIGN_IDENTITY="${FIXEDSHOT_SIGN_IDENTITY:--}"
FINGERPRINT=$(
  {
    shasum -a 256 FixedShot.swift build.sh icon.png render-icon.swift
    swiftc --version 2>&1
    printf '%s\n' "$SIGN_IDENTITY"
  } | shasum -a 256 | cut -d ' ' -f 1
)

CURRENT_FINGERPRINT=$(/usr/libexec/PlistBuddy -c 'Print :FixedShotBuildFingerprint' "$APP_DIR/Contents/Info.plist" 2>/dev/null || true)
if [[ "$CURRENT_FINGERPRINT" == "$FINGERPRINT" ]] && codesign --verify --strict "$APP_DIR" 2>/dev/null; then
  echo "应用已是当前版本：$APP_DIR"
  exit 0
fi

STAGE=$(mktemp -d "$PWD/.fixedshot-build.XXXXXX")
NEW_APP="$STAGE/$APP_DIR"
cleanup() {
  if [[ -d "$STAGE/previous.app" && ! -e "$APP_DIR" ]]; then
    mv "$STAGE/previous.app" "$APP_DIR"
  fi
  rm -rf "$STAGE"
}
trap cleanup EXIT
ICONSET="$STAGE/AppIcon.iconset"
ICON_PNG="$STAGE/AppIcon.png"
MODULE_CACHE="${TMPDIR:-/tmp/}/fixedshot-swift-module-cache"
mkdir -p "$NEW_APP/Contents/MacOS" "$NEW_APP/Contents/Resources" "$ICONSET"

swift -module-cache-path "$MODULE_CACHE" render-icon.swift icon.png "$ICON_PNG"

for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ICON_PNG" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  retina_size=$((size * 2))
  sips -z "$retina_size" "$retina_size" "$ICON_PNG" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$NEW_APP/Contents/Resources/AppIcon.icns"

cat > "$NEW_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>固定位截图</string>
	<key>CFBundleDisplayName</key>
	<string>固定位截图</string>
	<key>CFBundleIdentifier</key>
	<string>local.fixedshot.app</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleExecutable</key>
	<string>FixedShot</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon.icns</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSScreenCaptureUsageDescription</key>
	<string>需要屏幕录制权限，才能截取你设定的固定区域。</string>
	<key>FixedShotBuildFingerprint</key>
	<string>$FINGERPRINT</string>
</dict>
</plist>
PLIST

for arch in arm64 x86_64; do
  printf '正在编译 %s…\n' "$arch"
  swiftc -O -parse-as-library FixedShot.swift \
    -target "${arch}-apple-macosx14.0" \
    -module-cache-path "$MODULE_CACHE" \
    -o "$STAGE/FixedShot-$arch" \
    -framework AppKit \
    -framework Carbon \
    -framework ColorSync \
    -framework ScreenCaptureKit \
    -framework CoreGraphics \
    -framework ImageIO \
    -framework VideoToolbox
done
lipo -create "$STAGE/FixedShot-arm64" "$STAGE/FixedShot-x86_64" -output "$NEW_APP/Contents/MacOS/FixedShot"

codesign --force --sign "$SIGN_IDENTITY" "$NEW_APP"
codesign --verify --strict "$NEW_APP"
if [[ -e "$APP_DIR" ]]; then
  mv "$APP_DIR" "$STAGE/previous.app"
fi
mv "$NEW_APP" "$APP_DIR"

echo "完成：$APP_DIR"
