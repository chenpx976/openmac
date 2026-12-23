#!/bin/bash
# 构建独立的 Apple Silicon 发布包，不替换本机已安装应用。
set -euo pipefail
cd "$(dirname "$0")/.."
# 在 Intel 和 Apple Silicon 主机上均明确构建 arm64，避免按宿主机架构打包。
target=(-destination 'generic/platform=macOS' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO)
version=$(<version.txt)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
name="OpenMac-Live-$version-arm64"
output="$PWD/.build/dist"
mkdir -p "$output"
tmp=$(mktemp -d "$PWD/.build/package.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
stage="$tmp/stage"
app="$stage/OpenMac Live.app"
helpers="$app/Contents/Helpers"
licenses="$app/Contents/Resources/Licenses"

xcodebuild -project openmac.xcodeproj -scheme openmac -configuration Release \
  "${target[@]}" -derivedDataPath .build/live \
  CODE_SIGNING_ALLOWED=NO build
(
  cd Packages/QwenRuntime
  xcodebuild -scheme OpenMacQwenWorker -configuration Release \
    "${target[@]}" -derivedDataPath ../../.build/qwen \
    -clonedSourcePackagesDirPath .build -onlyUsePackageVersionsFromResolvedFile \
    -jobs 4 CODE_SIGNING_ALLOWED=NO build
)
qwen=.build/qwen/Build/Products/Release
ditto .build/live/Build/Products/Release/openmac.app "$app"
mkdir -p "$helpers" "$licenses"
ditto "$qwen/openmac-qwen-worker" "$helpers/openmac-qwen-worker"
for bundle in "$qwen"/*.bundle; do ditto "$bundle" "$helpers/$(basename "$bundle")"; done
metal=$(find "$qwen/mlx-swift_Cmlx.bundle" -name default.metallib -print -quit)
test -s "$metal"
ditto "$metal" "$helpers/mlx.metallib"
cp LICENSE "$licenses/OpenMac.txt"
cp ThirdParty/whisper-LICENSE.txt "$licenses/whisper.txt"
for dep in Packages/QwenRuntime/.build/checkouts/*; do
  for file in "$dep"/LICENSE* "$dep"/NOTICE*; do
    if [[ -f $file ]]; then cp "$file" "$licenses/$(basename "$dep")-$(basename "$file")"; fi
  done
done
codesign --force --deep --sign - --identifier com.chenpx976.openmac.live \
  --requirements '=designated => identifier "com.chenpx976.openmac.live"' "$app"
verify_app() {
  local bundle="$1/Contents"
  codesign --verify --deep --strict "$1"
  [[ $(plutil -extract CFBundleShortVersionString raw "$bundle/Info.plist") == "$version" ]]
  [[ $(plutil -extract CFBundleIdentifier raw "$bundle/Info.plist") == com.chenpx976.openmac.live ]]
  test -x "$bundle/MacOS/openmac"
  test -x "$bundle/Helpers/openmac-qwen-worker"
  test -s "$bundle/Helpers/mlx.metallib"
  test -s "$bundle/Frameworks/whisper.framework/whisper"
  for binary in "$bundle/MacOS/openmac" "$bundle/Helpers/openmac-qwen-worker"; do
    lipo "$binary" -verify_arch arm64
  done
  if find "$bundle" \( -name '*.safetensors' -o -name '*.caf' -o -name 'ggml-*.bin' -o -name 'config.json' -o -name 'queue.json' \) | grep .; then
    echo '检测到模型或本地数据，停止打包' >&2; exit 1
  fi
}
verify_app "$app"
ditto -c -k --keepParent "$app" "$tmp/$name.zip"
ditto -x -k "$tmp/$name.zip" "$tmp/unpacked"
verify_app "$tmp/unpacked/OpenMac Live.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "OpenMac Live $version" -srcfolder "$stage" -format UDZO "$tmp/$name.dmg"
hdiutil verify "$tmp/$name.dmg"
mv "$tmp/$name.zip" "$tmp/$name.dmg" "$output/"
cd "$output"
shasum -a 256 "$name.zip" "$name.dmg" > SHA256SUMS
shasum -a 256 -c SHA256SUMS
