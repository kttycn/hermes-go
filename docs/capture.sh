#!/usr/bin/env bash
# 雷电模拟器截图并拉取到 docs/screenshots/
# 用法: bash docs/capture.sh <截图名>
set -e
ADB="D:/leidian/LDPlayer14/adb.exe"
OUT="D:/projects/hermes-go/docs/screenshots"
NAME="${1:-screen}"
mkdir -p "$OUT"
"$ADB" shell screencap -p "/sdcard/hg_${NAME}.png"
"$ADB" pull "/sdcard/hg_${NAME}.png" "$OUT/${NAME}.png"
"$ADB" shell rm "/sdcard/hg_${NAME}.png"
echo "saved: $OUT/${NAME}.png"
