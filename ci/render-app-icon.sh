#!/bin/sh
# Renders the AppIcon.icon artwork (navy fill, loop layer, nodes layer, in that order) to a
# 1024 px PNG with macOS Quick Look. No effects are applied. Usage: ci/render-app-icon.sh <out.png>
set -eu
out="$1"
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
{
  echo '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
  echo '<rect width="1024" height="1024" fill="#0D1736"/>'
  for layer in loop nodes; do
    sed -e '/^<svg/d' -e '/^<\/svg>/d' "$here/AppIcon.icon/Assets/$layer.svg"
  done
  echo '</svg>'
} > "$work/icon.svg"
qlmanage -t -s 1024 -o "$work" "$work/icon.svg" >/dev/null 2>&1
cp "$work/icon.svg.png" "$out"
