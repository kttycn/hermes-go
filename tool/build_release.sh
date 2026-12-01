#!/usr/bin/env bash
set -e

# 使用国内镜像获取 Flutter 依赖与构建资源。
export PUB_HOSTED_URL=https://pub.flutter-io.cn FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn

# 进入项目根目录，确保脚本可从任意工作目录调用。
cd "$(dirname "$0")/.."

TODAY="$(date +%Y%m%d)"
COUNTER_FILE="tool/.build_counter"
N=0

# 计数格式为 YYYYMMDD:n；同一天递增，跨天从 1 重新开始。
if [ -f "$COUNTER_FILE" ]; then
  IFS=':' read -r COUNTER_DATE COUNTER_N < "$COUNTER_FILE"
  if [ "$COUNTER_DATE" = "$TODAY" ]; then
    N="$COUNTER_N"
  fi
fi
N=$((N + 1))
printf '%s:%s\n' "$TODAY" "$N" > "$COUNTER_FILE"

VER="${TODAY}build${N}"
APK_DIR="build/app/outputs/flutter-apk"

# 构建 release APK，并将展示版本号注入 Dart 常量。
D:/flutter/bin/flutter.bat build apk --release --dart-define=APP_VERSION="$VER"

# 同时输出到构建目录、交付目录和项目根目录。
mkdir -p deliverables
cp "$APK_DIR/app-release.apk" "$APK_DIR/hermes-go-${VER}.apk"
cp "$APK_DIR/app-release.apk" "deliverables/hermes-go-${VER}.apk"
cp "$APK_DIR/app-release.apk" "hermes-go-${VER}.apk"

# 保留旧兼容文件名，始终覆盖为本次最新产物。
cp "$APK_DIR/app-release.apk" "hermes-go-1.0.0.apk"

echo "VERSION=$VER"
