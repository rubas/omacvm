#!/bin/bash
# Mac windows (feature mac-windows, docs/mac-windows.md), as root in the VM:
#   install.sh on         builds the window (C, against the VM's own libraries) when
#                         it is missing, older or no longer starts, and puts in the
#                         command omacvm-mac, the app launcher's entries and their icons
#   install.sh off        takes all of that away again (silent when nothing is there)
#   install.sh --status   one line: STATE DETAIL, STATE one of ok | off | needed
# How the VM gets into its own Mac comes from omacvm apply (/etc/omacvm/mac-windows).
# Tests: src/mac-windows/tests/run.sh (OMACVM_MAC_WINDOWS_ROOT puts every path under
# a scratch folder).
set -euo pipefail
cd "$(dirname "$0")"
PKG_ADD=${OMACVM_PKG_ADD:-$PWD/../../guest/pkg-add}
ROOT=${OMACVM_MAC_WINDOWS_ROOT:-}
BIN=$ROOT/usr/local/bin
LIB=$ROOT/usr/local/lib/omacvm
WINDOW=$LIB/omacvm-mac-window
INFO=$WINDOW.build
NAMES=(omacvm-simulator omacvm-mac-app)
ENTRIES=("${NAMES[@]/#/$ROOT/usr/local/share/applications/}"); ENTRIES=("${ENTRIES[@]/%/.desktop}")
THEME=$ROOT/usr/local/share/icons/hicolor
ICONS=("${NAMES[@]/#/$THEME/scalable/apps/}"); ICONS=("${ICONS[@]/%/.svg}")
HOOK=$ROOT/etc/pacman.d/hooks/zz-omacvm-mac-windows.hook
OWN=$ROOT/etc/omacvm/mac-windows

digest() { LC_ALL=C; cat ./*.c ./*.h build.sh | sha256sum | cut -c1-16; }
current() { [[ -x $WINDOW && $(cat "$INFO" 2>/dev/null) == "$(digest)" ]]; } # $( ) keeps the language to itself
# FFmpeg gets another library name with each big version.
starts() { [[ $(ldd "$WINDOW" 2>&1) != *"not found"* ]]; }

complete() {
  local part
  for part in "$BIN/omacvm-mac" "$HOOK" "${ENTRIES[@]}" "${ICONS[@]}"; do [[ -f $part ]] || return; done
}

status() {
  if [[ ! -x $WINDOW && ! -e $BIN/omacvm-mac ]]; then echo "off Mac windows is not set up"
  elif ! current; then echo "needed the window is missing or older than this OmacVM: omacvm apply"
  elif ! starts; then echo "needed the window was built for other libraries than the VM has now: omacvm apply"
  elif ! complete; then echo "needed a part of it is missing: omacvm apply"
  else echo "ok window, command and launcher entries"; fi
}

icons() {
  if command -v gtk-update-icon-cache >/dev/null && [[ -d $THEME ]]; then gtk-update-icon-cache -qtf "$THEME" || true; fi
}

case ${1:-} in
  --status) status ;;
  on)
    if ! current || ! starts; then
      echo "Mac windows: building the window"
      "$PKG_ADD" ffmpeg jq openssh pango wayland-protocols base-devel
      t=$(mktemp -d)
      trap 'rm -rf -- "${t:?}"' EXIT
      ./build.sh "$t" >/dev/null || { echo "Mac windows: the window did not build" >&2; exit 1; }
      install -Dm755 "$t/omacvm-mac-window" "$WINDOW"
      (digest) | install -Dm644 /dev/stdin "$INFO"
    fi
    install -Dm755 omacvm-mac "$BIN/omacvm-mac"
    # The short name, unless the VM has another command called mac.
    [[ -e $BIN/mac || -n $(type -P mac) ]] || ln -s omacvm-mac "$BIN/mac"
    install -Dm644 zz-omacvm-mac-windows.hook "$HOOK"
    new=""
    for i in "${!NAMES[@]}"; do
      install -Dm644 "${NAMES[i]}.desktop" "${ENTRIES[i]}"
      cmp -s "${NAMES[i]}.svg" "${ICONS[i]}" || { install -Dm644 "${NAMES[i]}.svg" "${ICONS[i]}"; new=yes; }
    done
    [[ -z $new ]] || icons ;;
  off)
    [[ $(readlink "$BIN/mac" 2>/dev/null) != omacvm-mac ]] || rm -f "$BIN/mac"
    had=$([[ -f ${ICONS[0]} ]] && echo yes || true)
    # An open window would stay connected to the Mac.
    for process in /proc/[0-9]*; do
      exe=$(readlink "$process/exe" 2>/dev/null) || continue
      # The kernel adds that when an update replaced the file.
      [[ ${exe% (deleted)} != "$WINDOW" ]] || kill "${process#/proc/}" 2>/dev/null || true
    done
    rm -f "$WINDOW" "$INFO" "$BIN/omacvm-mac" "${ENTRIES[@]}" "${ICONS[@]}" "$HOOK"
    rm -rf -- "${OWN:?}"
    [[ -z $had ]] || icons ;;
  *) echo "usage: install.sh on|off|--status" >&2; exit 2 ;;
esac
