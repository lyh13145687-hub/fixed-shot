#!/bin/bash
cd "$(dirname "$0")"

APP="固定位截图.app"

if [ ! -x "$APP/Contents/MacOS/FixedShot" ]; then
  echo "未找到应用，正在编译..."
  bash build.sh || {
    echo "编译失败。"
    read -n 1 -s -r -p "按任意键退出..."
    exit 1
  }
fi

open "$APP"
