#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
model_dir="$HOME/Library/Application Support/OpenMacLive/models/Qwen3-ASR-1.7B-4bit"
revision='78a389c776a5483b2d0d4ea5494e11012e0d6159'
mkdir -p "$model_dir"
while read -r checksum name; do
  model="$model_dir/$name"
  if [ -f "$model" ] && printf '%s  %s\n' "$checksum" "$model" | shasum -a 256 -c - >/dev/null 2>&1; then
    printf '%s 已通过校验。\n' "$name"
    continue
  fi
  curl --fail --location --retry 3 --continue-at -     "https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-4bit/resolve/$revision/$name" --output "$model.partial"
  printf '%s  %s\n' "$checksum" "$model.partial" | shasum -a 256 -c -
  mv "$model.partial" "$model"
done < scripts/qwen-model.sha256
printf 'Qwen3-ASR 1.7B 4bit（约 1.6GB）已就绪。运行 bash scripts/install-live.sh 安装原生识别进程。\n'
