#!/bin/sh
# Makes a macOS .icns from a 1024-pixel PNG: tools/icns.sh icon-1024.png AppIcon.icns
set -e
src=$1
out=$2
set=$(mktemp -d)/AppIcon.iconset
mkdir -p "$set"
for s in 16 32 128 256 512; do
    sips -z $s $s "$src" --out "$set/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d "$src" --out "$set/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$set" -o "$out"
rm -rf "$(dirname "$set")"
