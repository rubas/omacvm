#!/bin/bash
# Offline checks for qemu-virtio-gpu-mapping-budget.patch (no VM, no QEMU build):
# verifies the patch header, SHA256SUMS pin, ordering right after
# qemu-virtio-gpu-mapping-entries.patch in build-qemu-gpu-runtime.sh, key wiring,
# and runs app/runtime/Tests/virgl/test-mapping-budget.sh.
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
P=$R/app/runtime/patches/qemu-virtio-gpu-mapping-budget.patch
B=$R/app/runtime/build-qemu-gpu-runtime.sh
S=$R/app/runtime/patches/SHA256SUMS
FAIL=0; N=0
ok() { N=$((N + 1)); printf '  ok    %s\n' "$1"; }
bad() { N=$((N + 1)); FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }

sum=$(shasum -a 256 "$P" | cut -d' ' -f1)
check "patch is pinned in SHA256SUMS" grep -q "^$sum  qemu-virtio-gpu-mapping-budget.patch$" "$S"
check "mapping-entries patch is unchanged" \
  grep -q "^05d9666d962a0190e1c11d4ea7d6d4272dd41d81eb7b1d2cb70783ba6b9148a6  qemu-virtio-gpu-mapping-entries.patch$" "$S"
for field in What Why Upstream Test; do
  check "patch header has $field:" grep -q "^$field: " "$P"
done
order=$(grep -n -e 'patches/qemu-virtio-gpu-mapping-entries.patch"' -e 'patches/qemu-virtio-gpu-mapping-budget.patch"' "$B" |
  cut -d: -f1 | tr '\n' ' ')
check "runtime build applies mapping-budget after mapping-entries" \
  awk -v o="$order" 'BEGIN { n = split(o, a, " "); exit !(n == 2 && a[1] < a[2]) }'
check "runtime build runs test-mapping-budget.sh on the patched source" \
  grep -q 'Tests/virgl/test-mapping-budget.sh" "$source_dir"' "$B"
for line in \
  '+    uint64_t mapping_iov_bytes;' \
  '+#define VIRTIO_GPU_MAX_MAPPING_IOV_BYTES (UINT64_C(256) * MiB)' \
  '+    if (!virtio_gpu_mapping_iov_fits(g->mapping_iov_bytes, nr_entries)) {' \
  '+            if (!virtio_gpu_mapping_iov_fits(g->mapping_iov_bytes,' \
  '+    if (!virtio_gpu_mapping_iov_charge(&g->mapping_iov_bytes, v)) {' \
  '+    virtio_gpu_unmap_iov(g, *iov, v);' \
  '+    virtio_gpu_mapping_iov_release(&g->mapping_iov_bytes, count);'; do
  check "patch includes '$line'" grep -qF -- "$line" "$P"
done
check "test-mapping-budget.sh passes" "$R/app/runtime/Tests/virgl/test-mapping-budget.sh"
echo "virtio-gpu-mapping-budget: $((N - FAIL)) of $N ok"
(( FAIL == 0 ))
