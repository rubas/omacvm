#!/bin/bash
# Test for qemu-virtio-gpu-mapping-budget.patch (no VM):
#   test-mapping-budget.sh [QEMU_SOURCE_DIR [WORK_DIR]]
# With a patched QEMU source dir (the runtime build): extracts the budget
# helpers and mapping functions directly from hw/display/virtio-gpu.c and runs
# them against fake DMA stubs. Without (offline check): extracts the budget
# helper block from the patch file and verifies rounding, boundary, overflow,
# and release semantics.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
src=${1:-}
work=${2:-}
own_work=0
if [[ -z $work ]]; then
  work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-mapping-budget.XXXXXX")
  own_work=1
fi
cleanup() {
  if (( own_work )) && [[ -n $work ]]; then
    rm -rf -- "${work:?}"
  fi
}
trap cleanup EXIT
mkdir -p "$work"

begin='/* omacvm-mapping-budget: begin */'
end='/* omacvm-mapping-budget: end */'

if [[ -n $src ]]; then
  cfile=$src/hw/display/virtio-gpu.c
  hfile=$src/include/hw/virtio/virtio-gpu.h
  vfile=$src/hw/display/virtio-gpu-virgl.c
  awk '/^struct VirtIOGPU \{/ { on = 1 } on && /uint64_t mapping_iov_slots;/ { found = 1 } on && /^\};$/ { exit } END { exit !found }' "$hfile" || \
    { echo "FAIL: struct VirtIOGPU in $hfile lacks mapping_iov_slots"; exit 1; }
  awk '/^static void virgl_resource_attach_backing\(/ { on = 1 } on && /cmd->error = VIRTIO_GPU_RESP_ERR_UNSPEC;/ { found = 1 } on && /^\}$/ { exit } END { exit !found }' "$vfile" || \
    { echo "FAIL: virgl_resource_attach_backing in $vfile does not reply with ERR_UNSPEC"; exit 1; }
  awk '/^static int virtio_gpu_load\(/ { on = 1 } on && /g->mapping_iov_slots = 0;/ { found = 1 } on && /^\}$/ { exit } END { exit !found }' "$cfile" || \
    { echo "FAIL: virtio_gpu_load in $cfile does not reset mapping_iov_slots"; exit 1; }
  for loader in virtio_gpu_load virtio_gpu_blob_load; do
    L=$loader awk '
      index($0, "static int " ENVIRON["L"] "(") == 1 { on = 1 }
      on && /virtio_gpu_mapping_iov_fits\(g->mapping_iov_slots, res->iov_cnt\)/ && !alloc { ok = 1 }
      on && /g_try_new\(struct iovec, res->iov_cnt\)/ { alloc = 1 }
      on && /^\}$/ { exit }
      END { exit !(ok && alloc) }
    ' "$cfile" || { echo "FAIL: $loader in $cfile allocates iov before checking budget"; exit 1; }
  done
  {
    awk '/^#define VIRTIO_GPU_MAX_MAPPING_ENTRIES / { on = 1 }
         on && /^virtio_gpu_resource_attach_backing\(/ { in_attach = 1 }
         on { print }
         in_attach && /^\}$/ { exit }' "$cfile"
    awk '/^static bool virtio_gpu_load_restore_mapping\(/ { on = 1 }
         on { print }
         on && /^\}$/ { exit }' "$cfile"
  } > "$work/virtio-gpu-mapping.inc"
  grep -q 'virtio_gpu_resource_attach_backing' "$work/virtio-gpu-mapping.inc" || \
    { echo "FAIL: could not extract mapping functions from $cfile"; exit 1; }
  grep -q 'virtio_gpu_load_restore_mapping' "$work/virtio-gpu-mapping.inc" || \
    { echo "FAIL: could not extract virtio_gpu_load_restore_mapping from $cfile"; exit 1; }
  cc -std=c11 -O2 -Wall -Wextra -Werror -DWITH_QEMU_FUNCS -I"$work" \
    "$here/test-mapping-budget.c" -o "$work/test-mapping-budget"
else
  pfile=$here/../../patches/qemu-virtio-gpu-mapping-budget.patch
  B=$begin E=$end awk '
    {
      l = $0
      if (substr(l, 1, 1) != "+") {
        if (on) exit
        next
      }
      l = substr(l, 2)
    }
    l == ENVIRON["B"] { on = 1 }
    on { print l }
    on && l == ENVIRON["E"] { exit }
  ' "$pfile" > "$work/mapping-budget.inc"
  grep -qF "$end" "$work/mapping-budget.inc" || \
    { echo "FAIL: no omacvm-mapping-budget block in $pfile"; exit 1; }
  cc -std=c11 -O2 -Wall -Wextra -Werror -I"$work" \
    "$here/test-mapping-budget.c" -o "$work/test-mapping-budget"
fi

"$work/test-mapping-budget"
