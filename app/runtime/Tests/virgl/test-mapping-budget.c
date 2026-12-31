/*
 * How much a guest can make QEMU keep in mapping lists (qemu-virtio-gpu-mapping-budget.patch).
 * virtio_gpu_create_mapping_iov and virtio_gpu_cleanup_mapping_iov come from
 * the patched hw/display/virtio-gpu.c (test-mapping-budget.sh cuts them into
 * mapping.inc); here they map one guest page, again and again, with stand-ins.
 */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/uio.h>

#define MiB (INT64_C(1) << 20)
#define ROUND_UP(n, d) (((n) + (d) - 1) / (d) * (d))
#define DMA_DIRECTION_TO_DEVICE 0
#define MEMTXATTRS_UNSPECIFIED 0
#define VIRTIO_DEVICE(g) (g)
#define qemu_log_mask(mask, ...) ((void)0)
#define g_malloc malloc
#define g_free free
#define g_renew(type, p, n) realloc(p, sizeof(type) * (n))
#define le64_to_cpu(v) (v)
#define le32_to_cpu(v) (v)

typedef uint64_t hwaddr;
typedef struct { int dma_as; uint64_t mapping_iov; } VirtIOGPU;
struct virtio_gpu_mem_entry { uint64_t addr; uint32_t length, padding; };
struct virtio_gpu_ctrl_command { struct { void *out_sg; unsigned out_num; } elem; };

static char page[4096];
static long mapped, map_fails_at = -1;

static void *dma_memory_map(int as, hwaddr a, hwaddr *len, int dir, int attrs)
{
    if (mapped == map_fails_at)
        return NULL;
    mapped++;
    return page;
}

static void dma_memory_unmap(int as, void *p, hwaddr len, int dir, hwaddr used)
{
    mapped--;
}

/* every entry is the same guest page */
static size_t iov_to_buf(void *sg, unsigned n, size_t offset, void *buf, size_t bytes)
{
    struct virtio_gpu_mem_entry *ents = buf;
    for (size_t i = 0; i < bytes / sizeof(*ents); i++)
        ents[i] = (struct virtio_gpu_mem_entry){ 0x1000, sizeof(page), 0 };
    return bytes;
}

void virtio_gpu_cleanup_mapping_iov(VirtIOGPU *g, struct iovec *iov, uint32_t count);
#include "mapping.inc"

static int fails;
static void expect(const char *what, bool ok)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    fails += !ok;
}

static VirtIOGPU gpu;
struct backing { struct iovec *iov; uint32_t n; };

static bool attach(struct backing *b, uint32_t entries)
{
    struct virtio_gpu_ctrl_command cmd = { 0 };
    return virtio_gpu_create_mapping_iov(&gpu, entries, 0, &cmd, NULL, &b->iov, &b->n) == 0;
}

static void detach(struct backing *b)
{
    virtio_gpu_cleanup_mapping_iov(&gpu, b->iov, b->n);
}

int main(void)
{
    enum { FULL = 64 };   /* 64 lists of 262144 entries, 16 bytes each: 256 MiB */
    const uint32_t most = VIRTIO_GPU_MAX_MAPPING_ENTRIES;
    struct backing b[FULL], more;
    long before;
    int made = 0;

    while (made < FULL && attach(&b[made], most))
        made++;
    expect("64 of the longest lists fit", made == FULL);
    if (fails)
        return 1;
    before = mapped;
    expect("one more entry does not", !attach(&more, 1) && mapped == before);

    detach(&b[0]);
    expect("a freed list makes room again", attach(&b[0], most));

    detach(&b[0]);
    expect("a shorter list fits too", attach(&b[0], most - 16));
    before = mapped;
    expect("a list that ends past the limit is refused as a whole",
           !attach(&more, 17) && mapped == before);
    expect("... and leaves the room it found", attach(&more, 16));
    detach(&more);

    detach(&b[0]);
    before = mapped;
    map_fails_at = mapped + 20;
    expect("a page that cannot be mapped fails the attach", !attach(&more, 40) && mapped == before);
    map_fails_at = -1;
    expect("... and takes no room", attach(&b[0], most));

    for (int i = 0; i < FULL; i++)
        detach(&b[i]);
    expect("nothing is left once all are freed", gpu.mapping_iov == 0 && mapped == 0);
    return fails ? 1 : 0;
}
