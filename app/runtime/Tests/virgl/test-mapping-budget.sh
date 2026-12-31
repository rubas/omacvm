#!/bin/bash
# The limit on a virtio-gpu device's mapping lists (qemu-virtio-gpu-mapping-budget.patch):
# the two functions that make and free them, cut from SOURCE (the patched
# hw/display/virtio-gpu.c of the runtime build), run in test-mapping-budget.c.
#   test-mapping-budget.sh hw/display/virtio-gpu.c
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-mapping-budget.XXXXXX")
trap 'rm -rf "$work"' EXIT

awk '/^#define VIRTIO_GPU_MAX_MAPPING_/ {print}
     /^(int virtio_gpu_create|void virtio_gpu_cleanup)_mapping_iov\(/ {on=1}
     on {print}
     /^}/ {on=0}' "$1" > "$work/mapping.inc"
cc -std=c11 -Wall -Werror -I"$work" "$here/test-mapping-budget.c" -o "$work/t"
"$work/t"
