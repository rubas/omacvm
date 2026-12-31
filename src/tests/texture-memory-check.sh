#!/bin/bash
# omacvm check's "Texture memory" line (src/guest/check.sh, texture_memory_line):
# ok when OmacVM's driver runs with lazy_pages=1; with the start asking
# (omacvm.lazypages=1, the app's lazyTextures) only a build that has it and did
# not load warns; no build yet, a stamp out of date or a build without it is a
# skip with the reason, as when nothing asked. The function is taken from check.sh as it is.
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
expect() {   # what, loader word, asked (1/0), want status, want text in the detail
  local got; got=$(texture_memory_line "$2" "$3")
  if [[ ${got%%$'\t'*} == "$4" && $got == *"$5"* ]]; then echo "ok   $1"
  else echo "FAIL $1: got '$got', want '$4' with '$5'"; fail=1; fi
}
expect "asked, ours with lazy_pages: ok" "omacvm 8-bit lazy_pages=1" 1 ok "only when a program in the VM reads or writes it"
expect "asked, with HDR and the pointer layer: ok" "omacvm cursor_plane=1 lazy_pages=1" 1 ok "only when"
expect "asked, lazy_pages with another part left out: ok" "omacvm 8-bit lazy_pages=1 without damage_clips" 1 ok "only when"
expect "lazyTextures off, ours for the damage fix: skip" "omacvm 8-bit" 0 skip "lazyTextures is off"
expect "nothing asked, the stock driver: skip" "stock not asked for this start" 0 skip "takes its full size"
expect "asked, no build yet: skip, Update VM builds it" "stock not built for 7.3.7-1" 1 skip "(not built for 7.3.7-1; Update VM builds it"
expect "asked, stamp out of date after an update: skip, Update VM" "stock stamp out of date" 1 skip "Update VM builds it"
expect "asked, ours without it: skip, --status says why" "omacvm 8-bit without lazy_pages" 1 skip "does not fit this kernel version"
expect "asked, only that, a build without it: skip" "stock built without lazy_pages for 7.4.1-1" 1 skip "does not fit this kernel version"
expect "asked, built, insmod failed: warn with the loader's word" "stock insmod failed: x" 1 warn "stock insmod failed: x"
expect "asked, no word from the loader: warn" "" 1 warn "no word from omacvm-virtio-gpu-load"
grep -q '"Texture memory"' "$check" || { echo "FAIL: check.sh has no \"Texture memory\" line"; fail=1; }
(( fail == 0 )) && echo "texture-memory-check: all passed"
exit $fail
