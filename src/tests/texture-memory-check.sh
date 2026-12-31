#!/bin/bash
# omacvm check's "Texture memory" line (src/guest/check.sh, texture_memory_line):
# ok when OmacVM's driver runs with lazy_pages=1; with the start asking
# (omacvm.lazypages=1, the app's lazyTextures) only a build that has it and did
# not load warns; no build yet, a stamp out of date, an older OmacVM's build or
# one that left it out is a skip with the reason, as when nothing asked. The
# function is taken from check.sh as it is.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
check="$here/../guest/check.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-texture-memory-check.XXXXXX")
trap 'rm -rf "$T"' EXIT
awk '/^texture_memory_line\(\) \{/ {on=1} on {print} on && /^}$/ {exit}' "$check" > "$T/fn.sh"
[[ -s $T/fn.sh ]] || { echo "FAIL: no texture_memory_line in check.sh"; exit 1; }
# shellcheck disable=SC1091
source "$T/fn.sh"
fail=0
expect() {   # what, loader word, build, asked (1/0), want status, want text in the detail
  local got; got=$(texture_memory_line "$2" "$3" "$4")
  if [[ ${got%%$'\t'*} == "$5" && $got == *"$6"* ]]; then echo "ok   $1"
  else echo "FAIL $1: got '$got', want '$5' with '$6'"; fail=1; fi
}
expect "asked, ours with lazy_pages: ok" "omacvm 8-bit lazy_pages=1" lazy 1 ok "only when a program in the VM reads or writes it"
expect "asked, with HDR and the pointer layer: ok" "omacvm cursor_plane=1 lazy_pages=1" lazy 1 ok "only when"
expect "asked, lazy_pages with another part left out: ok" "omacvm 8-bit lazy_pages=1 without damage_clips" lazy 1 ok "only when"
expect "lazyTextures off, ours for the damage fix: skip" "omacvm 8-bit" lazy 0 skip "lazyTextures is off"
expect "nothing asked, the stock driver: skip" "stock not asked for this start" lazy 0 skip "takes its full size"
expect "asked, no build yet: skip, Update VM builds it" "stock not built for 7.3.7-1" none 1 skip "(not built for 7.3.7-1; Update VM builds it"
expect "asked, no build and no loader: skip" "" none 1 skip "(no build; Update VM builds it"
expect "asked, stamp out of date after an update: skip, Update VM" "stock stamp out of date" lazy 1 skip "Update VM builds it"
expect "asked, before Update VM, the older driver for the damage fix: skip" "omacvm 8-bit" old 1 skip "Update VM"
expect "asked, before Update VM, the older loader took the stock driver: skip" "stock not asked for this start" old 1 skip "Update VM"
expect "asked, Update VM has built it since the start: skip, at the next start" "omacvm 8-bit" next 1 skip "loads when the VM starts again"
expect "asked, the first build since the start: skip, at the next start" "stock not built for 7.3.7-1" next 1 skip "loads when the VM starts again"
expect "asked, ours without it: skip, --status says why" "omacvm 8-bit without lazy_pages" old 1 skip "does not fit this kernel version"
expect "asked, only that, a build without it: skip" "stock built without lazy_pages for 7.4.1-1" old 1 skip "does not fit this kernel version"
expect "asked, built, insmod failed: warn with the loader's word" "stock insmod failed: x" lazy 1 warn "stock insmod failed: x"
expect "asked, no word from the loader: warn" "" lazy 1 warn "no word from omacvm-virtio-gpu-load"
grep -q '"Texture memory"' "$check" || { echo "FAIL: check.sh has no \"Texture memory\" line"; fail=1; }
(( fail == 0 )) && echo "texture-memory-check: all passed"
exit $fail
