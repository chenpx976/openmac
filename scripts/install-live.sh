#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
xcodebuild -project openmac.xcodeproj -scheme openmac -configuration Debug \
  -derivedDataPath .build/live CODE_SIGNING_ALLOWED=NO build
# 已安装中文识别模型时，同时构建独立 MLX 进程；失败时保留正在运行的旧版应用。
qwen_build=""
if [ "$(uname -m)" = arm64 ] && [ -f "$HOME/Library/Application Support/OpenMacLive/models/Qwen3-ASR-1.7B-4bit/model.safetensors" ]; then
  (cd Packages/QwenRuntime && xcodebuild -scheme OpenMacQwenWorker -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath ../../.build/qwen \
    -clonedSourcePackagesDirPath .build -jobs 4 CODE_SIGNING_ALLOWED=NO build)
  qwen_build="$PWD/.build/qwen/Build/Products/Release"
fi
app="$HOME/Applications/OpenMac Live.app"
if pgrep -f "$app/Contents/MacOS/openmac" >/dev/null; then
  osascript -e 'tell application id "com.chenpx976.openmac.live" to quit'
  for attempt in {1..30}; do
    if ! pgrep -f "$app/Contents/MacOS/openmac" >/dev/null; then break; fi
    sleep 0.2
  done
  if pgrep -f "$app/Contents/MacOS/openmac" >/dev/null; then
    printf '应用尚未退出，请退出后重试。\n' >&2
    exit 1
  fi
fi
mkdir -p "$HOME/Applications"
ditto .build/live/Build/Products/Debug/openmac.app "$app"
if [ -n "$qwen_build" ]; then
  mkdir -p "$app/Contents/Helpers"
  ditto "$qwen_build/openmac-qwen-worker" "$app/Contents/Helpers/openmac-qwen-worker"
  for resource in "$qwen_build"/*.bundle; do
    if [ -d "$resource" ]; then
      ditto "$resource" "$app/Contents/Helpers/$(basename "$resource")"
    fi
  done
  # MLX 首先查找与辅助进程同目录的 mlx.metallib，避免依赖开发机的构建路径。
  metallib="$(find "$qwen_build/mlx-swift_Cmlx.bundle" -name default.metallib -print -quit)"
  test -n "$metallib"
  ditto "$metallib" "$app/Contents/Helpers/mlx.metallib"
fi
# 固定本机开发版本的 designated requirement，避免每次重编译改变 cdhash 而丢失隐私授权。
codesign --force --deep --sign - --identifier com.chenpx976.openmac.live \
  --requirements '=designated => identifier "com.chenpx976.openmac.live"' "$app"
open "$app"
printf '已安装：%s\n首次使用：在消息转发页授权语音识别，并在 Config 中开启 Launch at Login。\n' "$app"
