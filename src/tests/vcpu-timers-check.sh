#!/bin/bash
# omacvm check's "VM timers" line (src/cmd/check.sh, ADR 0083) on made-up
# qemu.logs: on time, the default by OMACVM_VCPU_TIMERS, refused by macOS,
# nothing from an older runtime. The block is taken from check.sh as it is.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
check="$here/../cmd/check.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-vt-check.XXXXXX")
trap 'rm -rf "$T"' EXIT
awk '/^# The VM.s timers this run/ {on=1} on {print} on && /^fi$/ {exit}' "$check" > "$T/block.sh"
[[ -s $T/block.sh ]] || { echo "FAIL: no VM timers block in check.sh"; exit 1; }
fail=0
expect() {   # what, want (the start of the line, or "" for none), log line
  local got
  printf '%s\n' "$3" > "$T/qemu.log"
  got=$(
    ok() { echo "ok   | $1 | $2"; }
    warn() { echo "warn | $1 | $2"; }
    # shellcheck disable=SC2034
    TYPE=app miclog=$T/qemu.log
    # shellcheck disable=SC1090,SC1091
    source "$T/block.sh"
  )
  if [[ -n $2 && $got == "$2"* || -z $2 && -z $got ]]; then echo "ok   $1"
  else echo "FAIL $1: got '$got', want '$2'"; fail=1; fi
}
p="OmacVM-VM: info: OmacVM: vCPU timers:"
expect "on time" "ok   | VM timers | on time (macOS's latency tier 0)" "$p on time (latency tier 0)"
expect "the switch" "ok   | VM timers | macOS's own way" "$p default (OMACVM_VCPU_TIMERS)"
expect "refused: a warning" "warn | VM timers | macOS refused latency tier 0" "$p default (latency tier 0 refused)"
expect "an older runtime: nothing" "" "OmacVM: network: user"
(( fail == 0 )) && echo "vcpu-timers-check: all passed"
exit $fail
