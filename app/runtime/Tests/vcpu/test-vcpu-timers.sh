#!/bin/bash
# The guest's timers on time (ADR 0083; qemu-hvf-vcpu-timers.patch).
#   test-vcpu-timers.sh        (CI) the patch's omacvm_vcpu_timers() on threads
#       like QEMU's vCPU threads (test-vcpu-timers.c): latency tier 0, the same
#       priority, still so in the clock saver's group and out of it again;
#       OMACVM_VCPU_TIMERS=default changes nothing.
#   test-vcpu-timers.sh HVF    (the runtime build, after the patch) also: every
#       vCPU thread calls it once it is set up and before it counts as created,
#       one says so in qemu.log, and the checks catch each piece taken out.
# HVF = accel/hvf/hvf-accel-ops.c of the patched QEMU.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
patches=$(cd "$here/../../patches" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-vcpu-timers.XXXXXX")
trap 'rm -rf "$work"' EXIT
body() { awk -v h="$1" 'index($0, h) == 1 && !/;$/ {on=1} on {print} on && /^}$/ {exit}' "$2"; }
patch -s -d "$work" -p1 -f -i "$patches/qemu-hvf-vcpu-clock-saver-logic.patch"
sed -n 's/^+//p' "$patches/qemu-hvf-vcpu-timers.patch" |
  body 'static const char *omacvm_vcpu_timers(void)' - > "$work/timers.inc"
cc -std=c11 -Wall -Wextra -Werror -I"$work" -I"$work/include" "$here/test-vcpu-timers.c" -o "$work/t"
"$work/t"

(( $# )) || exit 0
problems() {   # HVF: one line per piece of the wiring that is missing or out of order
  local fn
  fn=$(body 'static void *hvf_cpu_thread_fn(void *arg)' "$1")
  awk '/hvf_init_vcpu\(cpu\);/ {a=NR} /timers = omacvm_vcpu_timers\(\);/ {b=NR} /cpu_thread_signal_created\(cpu\);/ {c=NR}
       END {exit !(a && b && c && a < b && b < c)}' <<<"$fn" ||
    echo "a vCPU does not take its timer tier after it is set up and before it counts as created"
  awk '/if \(cpu->cpu_index == 0\) \{/ {a=NR} /info_report\("OmacVM: vCPU timers: %s", timers\);/ {b=NR} END {exit !(a && b == a + 1)}' <<<"$fn" ||
    echo "qemu.log does not say once how the timers run"
}
cut_out() {   # SED-EXPR WANT: the checks name WANT once the file is changed by SED-EXPR
  sed "$1" "$hvf" > "$work/cut.c"
  [[ $(problems "$work/cut.c") == *"$2"* ]] || { echo "test-vcpu-timers: the checks miss: $2" >&2; exit 1; }
}
hvf=$1
p=$(problems "$hvf")
[[ -z $p ]] || { echo "$p" >&2; exit 1; }
cut_out '/timers = omacvm_vcpu_timers();/d' 'does not take its timer tier'
cut_out 's/if (cpu->cpu_index == 0) {/if (cpu) {/' 'does not say once'
echo "test-vcpu-timers: wiring ok"
