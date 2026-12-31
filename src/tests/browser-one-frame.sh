#!/bin/bash
# --double-buffer-compositing in the browsers' flags files (src/app/guest/install.sh,
# docs/experiments/key-latency.md): added once, on a line of its own; the user
# turns it off by commenting it out, and an apply leaves that alone; a linked
# file stays a link; no file is made for a browser that has none.
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
expect() { if [[ $2 == "$3" ]]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; fail=1; fi; }

awk '/^for f in chromium chrome /{on=1} on{print} on&&/^done/{exit}' "$R/src/app/guest/install.sh" > "$T/loop.sh"
grep -q double-buffer "$T/loop.sh" || { echo "FAIL install.sh has no loop over the flags files"; exit 1; }
H=$T/home U=$(id -un); C=$H/.config; mkdir -p "$C" "$T/dotfiles"
apply() { ( set -euo pipefail; source "$R/src/guest/home-files.sh"; source "$T/loop.sh" ); }

F=--double-buffer-compositing
printf -- '--ozone-platform=wayland\n' > "$C/chromium-flags.conf"
printf -- '--foo' > "$C/brave-flags.conf"
printf -- "--foo\n# $F\n" > "$C/chrome-flags.conf"
printf -- '--bar\n' > "$T/dotfiles/electron"; ln -s "$T/dotfiles/electron" "$C/electron-flags.conf"
apply; apply
expect "added once, also after a second apply" $'--ozone-platform=wayland\n'"$F" "$(< "$C/chromium-flags.conf")"
expect "a last line without its newline keeps its own line" $'--foo\n'"$F" "$(< "$C/brave-flags.conf")"
expect "commented out: left alone" $'--foo\n# '"$F" "$(< "$C/chrome-flags.conf")"
expect "a linked file gets the line" $'--bar\n'"$F" "$(< "$T/dotfiles/electron")"
expect "a linked file stays a link" "$T/dotfiles/electron" "$(readlink "$C/electron-flags.conf")"
expect "no file for a browser without one" $'brave\nchrome\nchromium\nelectron' "$(cd "$C" && ls | sed 's/-flags.conf//')"
if (( fail )); then echo FAILED; else echo "all passed"; fi
exit $fail
