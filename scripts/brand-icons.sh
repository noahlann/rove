#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
src=design/assets/rove-mark.svg
mobile=apps/mobile

# System masks own the launcher corners. Flutter tints the same transparent glyph.
gdk-pixbuf-thumbnailer -s 1024 "$src" "$tmp/mark.png"
convert "$tmp/mark.png" -background '#F1F2EF' -alpha remove -alpha off -strip "$tmp/tile.png"
convert "$tmp/tile.png" -resize 512x512 -strip design/assets/rove-icon.png
convert "$tmp/tile.png" -resize 216x216 -strip "$mobile/ohos/AppScope/resources/base/media/app_icon.png"
convert "$tmp/tile.png" -resize 216x216 -strip "$mobile/ohos/entry/src/main/resources/base/media/icon.png"
for density in mdpi:48 hdpi:72 xhdpi:96 xxhdpi:144 xxxhdpi:192; do
  convert "$tmp/mark.png" -resize "${density#*:}" -strip "$mobile/android/app/src/main/res/mipmap-${density%:*}/ic_launcher.png"
done
xmllint --xpath '/*/*[local-name()="path"]' "$src" |
  sed '1s@^@<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">@; $s@$@</svg>@' |
  gdk-pixbuf-thumbnailer -s 512 /dev/stdin "$tmp/glyph.png"
convert "$tmp/glyph.png" -strip "$mobile/assets/rove.png"
