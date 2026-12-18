#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

bash build.sh
lipo "固定位截图.app/Contents/MacOS/FixedShot" -verify_arch arm64 x86_64
codesign --verify --strict "固定位截图.app"

APP_ZIP="FixedShot-macOS-universal.zip"
SKILL_ZIP="fixed-shot-skill.zip"
STAGE=$(mktemp -d "$PWD/.fixedshot-package.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT

ditto -c -k --sequesterRsrc --keepParent "固定位截图.app" "$STAGE/$APP_ZIP"
ditto skills/fixed-shot "$STAGE/fixed-shot"
mkdir -p "$STAGE/fixed-shot/assets"
cp "$STAGE/$APP_ZIP" "$STAGE/fixed-shot/assets/$APP_ZIP"
ditto -c -k --norsrc --keepParent "$STAGE/fixed-shot" "$STAGE/$SKILL_ZIP"

(
  cd "$STAGE"
  shasum -a 256 "$APP_ZIP" "$SKILL_ZIP" > SHA256SUMS.txt
)

mkdir -p dist
mv "$STAGE/$APP_ZIP" "$STAGE/$SKILL_ZIP" "$STAGE/SHA256SUMS.txt" dist/
printf '打包完成：dist/%s、dist/%s\n' "$APP_ZIP" "$SKILL_ZIP"
