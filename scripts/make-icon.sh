#!/usr/bin/env bash
# Renders design/icon.svg into the app's AppIcon asset at every macOS size.
# Requires rsvg-convert (brew install librsvg).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
set_dir="$root/App/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$set_dir"
images=""
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        px=$((size * scale)); name="icon_${size}x${size}@${scale}x.png"
        rsvg-convert -w "$px" -h "$px" "$root/design/icon.svg" -o "$set_dir/$name"
        images+="{\"idiom\":\"mac\",\"size\":\"${size}x${size}\",\"scale\":\"${scale}x\",\"filename\":\"$name\"},"
    done
done
printf '{"images":[%s],"info":{"author":"xcode","version":1}}\n' "${images%,}" | python3 -m json.tool >"$set_dir/Contents.json"
printf '{"info":{"author":"xcode","version":1}}\n' | python3 -m json.tool >"$root/App/Assets.xcassets/Contents.json"
