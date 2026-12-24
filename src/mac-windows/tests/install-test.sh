#!/bin/bash
# The VM step (guest/install.sh) with every path under a scratch folder.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d)
trap 'rm -rf -- "${t:?}"' EXIT
mkdir -p "$t/bin"
printf '#!/bin/bash\necho "$*" >>"%s/packages"\n' "$t" >"$t/pkg-add"; chmod +x "$t/pkg-add"
export OMACVM_MAC_WINDOWS_ROOT=$t/root OMACVM_PKG_ADD=$t/pkg-add
I=$here/../guest/install.sh
W=$t/root/usr/local/lib/omacvm/omacvm-mac-window
fail=0
expect() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: wanted [$2], got [$3]"; fail=1; fi; }
state() { "$I" --status | cut -d' ' -f1; }
expect "status before: off" off "$(state)"
"$I" on >"$t/out" 2>&1 || cat "$t/out"
expect "on: everything is there" ok "$(state)"
expect "on: the short name too" omacvm-mac "$(readlink "$t/root/usr/local/bin/mac")"
if command -v desktop-file-validate >/dev/null; then
  expect "the launcher's entry is valid" "" "$(desktop-file-validate "$t/root/usr/local/share/applications/omacvm-simulator.desktop" 2>&1)"
fi
before=$(stat -c %Y "$W"); sleep 1; "$I" on >/dev/null
expect "on again: not built again" "$before" "$(stat -c %Y "$W")"
echo 0000 >"$W.build"
expect "an older window: needed" needed "$(state)"
"$I" on >/dev/null
expect "and built again" ok "$(state)"
# A window that is open while an update replaces its program.
cp "$W" "$t/window"; rm "$W"; cp "$(type -P sleep)" "$W"; "$W" 60 & open=$!
mv "$t/window" "$W"
mkdir -p "$t/root/etc/omacvm/mac-windows"; echo key >"$t/root/etc/omacvm/mac-windows/key"
"$I" off
expect "off: status off" off "$(state)"
rc=0; wait "$open" 2>/dev/null || rc=$?
expect "off: an open window ends, also one from before an update" 143 "$rc"
expect "off: nothing left, the key neither" "" "$(find "$t/root" ! -type d)"
expect "off again: silent" "" "$("$I" off 2>&1)"
printf '#!/bin/sh\n' >"$t/bin/mac"; chmod +x "$t/bin/mac"
PATH=$t/bin:$PATH "$I" on >/dev/null
expect "a mac command of somebody else stays the only one" no "$([[ -e $t/root/usr/local/bin/mac ]] && echo yes || echo no)"
exit $fail
