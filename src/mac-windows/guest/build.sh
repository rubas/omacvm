#!/bin/bash
# Builds omacvm-mac-window in the VM (gcc, wayland-protocols, ffmpeg, mesa, pango).
#   build.sh [OUTDIR]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
out=${1:-$here/build}
mkdir -p "$out"
t=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-mac-window.XXXXXX")
trap 'rm -rf -- "${t:?}"' EXIT
xml=$(pkg-config --variable=pkgdatadir wayland-protocols)
for p in stable/xdg-shell/xdg-shell stable/viewporter/viewporter stable/presentation-time/presentation-time \
  staging/fractional-scale/fractional-scale-v1 unstable/pointer-gestures/pointer-gestures-unstable-v1 \
  unstable/xdg-decoration/xdg-decoration-unstable-v1; do
  wayland-scanner client-header "$xml/$p.xml" "$t/${p##*/}-client-protocol.h"
  wayland-scanner private-code "$xml/$p.xml" "$t/${p##*/}-protocol.c"
done
# shellcheck disable=SC2046
cc -O2 -Wall -Wextra -Werror -I"$t" -I"$here" -o "$out/omacvm-mac-window" "$here"/*.c "$t"/*-protocol.c \
  $(pkg-config --cflags --libs wayland-client wayland-egl wayland-cursor egl glesv2 xkbcommon libavcodec libavutil libdrm pangocairo) -lm
echo "$out/omacvm-mac-window"
