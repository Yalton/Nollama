#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 OUTPUT_DIRECTORY" >&2
  exit 64
fi

if ! command -v convert >/dev/null 2>&1; then
  echo "ImageMagick convert is required" >&2
  exit 69
fi

out_dir=$1
mkdir -p "$out_dir"

convert -size 128x128 xc:red "$out_dir/color-red.png"
convert -size 640x200 xc:white -font DejaVu-Sans -pointsize 72 \
  -fill black -gravity center -annotate +0+0 'ALPHA 42' \
  "$out_dir/ocr-alpha-42.png"
convert -size 400x220 xc:white \
  -fill red -draw 'rectangle 20,40 140,180' \
  -fill blue -draw 'rectangle 260,40 380,180' \
  "$out_dir/spatial-red-left.png"
