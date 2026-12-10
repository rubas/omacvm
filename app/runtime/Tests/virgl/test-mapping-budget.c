/* Test for qemu-virtio-gpu-mapping-budget.patch (no VM).
 * Compiled by test-mapping-budget.sh in two modes:
 *   - default: pure budget helpers extracted from the patch file
 *   - -DWITH_QEMU_FUNCS: helpers plus virtio_gpu_create_mapping_iov,
 *     virtio_gpu_cleanup_mapping_iov, virtio_gpu_cleanup_mapping,
 *     virtio_gpu_resource_attach_backing, and virtio_gpu_load_restore_mapping
 *     extracted from the patched hw/display/virtio-gpu.c.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/uio.h>

#define MiB (INT64_C(1) << 20)

#define CHECK(cond) do {                                                \
    if (!(cond)) {                                                      \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        exit(1);                                                        \
    }                                                                   \
} while (0)

#ifdef WITH_QEMU_FUNCS

typedef uint64_t hwaddr;

enum {
    DMA_DIRECTION_TO_DEVICE = 0,
    MEMTXATTRS_UNSPECIFIED = 0,
    LOG_GUEST_ERROR = 1,
    VIRTIO_GPU_RESP_ERR_UNSPEC = 0x1200,
    VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID = 0x1202,
    VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER = 0x1203,
};

struct virtio_gpu_mem_entry {
    uint64_t addr;
    uint32_t length;
    uint32_t padding;
};

struct virtio_gpu_ctrl_hdr {
    uint32_t type;
    uint32_t flags;
    uint64_t fence_id;
    uint32_t ctx_id;
    uint8_t ring_idx;
    uint8_t padding[3];
};

struct virtio_gpu_resource_attach_backing {
    struct virtio_gpu_ctrl_hdr hdr;
    uint32_t resource_id;
    uint32_t nr_entries;
};

struct virtio_gpu_ctrl_command {
    struct {
        struct iovec *out_sg;
        unsigned out_num;
    } elem;
    uint32_t error;
};

struct virtio_gpu_simple_resource {
    uint32_t resource_id;
    uint64_t blob_size;
    uint64_t hostmem;
    struct iovec *iov;
    uint32_t iov_cnt;
    uint64_t *addrs;
    void *blob;
    void *image;
    struct {
        struct virtio_gpu_simple_resource *tqe_next;
    } next;
};

typedef struct VirtIOGPU {
    int dma_as;
    uint64_t hostmem;
    uint64_t mapping_iov_slots;
    struct virtio_gpu_simple_resource *reslist;
} VirtIOGPU;

#define VIRTIO_DEVICE(g) (g)
#define QTAILQ_INSERT_HEAD(head, elm, field) do { \
    (elm)->field.tqe_next = *(head);              \
    *(head) = (elm);                              \
} while (0)

#define qemu_log_mask(mask, fmt, ...) ((void)(mask))
#define trace_virtio_gpu_cmd_res_back_attach(id) ((void)(id))

static void *g_malloc(size_t n)
{
    void *p = n ? malloc(n) : NULL;
    CHECK(n == 0 || p != NULL);
    return p;
}

static void *g_realloc_n(void *ptr, size_t n, size_t elem_size)
{
    void *p;

    CHECK(elem_size == 0 || n <= SIZE_MAX / elem_size);
    if (n == 0 || elem_size == 0) {
        free(ptr);
        return NULL;
    }
    p = realloc(ptr, n * elem_size);
    CHECK(p != NULL);
    return p;
}

#define g_renew(type, ptr, count) ((type *)g_realloc_n((ptr), (count), sizeof(type)))
#define g_free(ptr) free(ptr)

static uint64_t le64_to_cpu(uint64_t v) { return v; }
static uint32_t le32_to_cpu(uint32_t v) { return v; }
static void virtio_gpu_bswap_32(void *ptr, size_t sz) { (void)ptr; (void)sz; }

static size_t iov_to_buf(const struct iovec *iov, unsigned iov_cnt,
                         size_t offset, void *buf, size_t bytes)
{
    size_t done = 0;

    for (unsigned i = 0; i < iov_cnt && done < bytes; i++) {
        if (offset >= iov[i].iov_len) {
            offset -= iov[i].iov_len;
            continue;
        }
        size_t take = iov[i].iov_len - offset;
        if (take > bytes - done) {
            take = bytes - done;
        }
        memcpy((uint8_t *)buf + done, (const uint8_t *)iov[i].iov_base + offset, take);
        done += take;
        offset = 0;
    }
    return done;
}

static size_t iov_size(const struct iovec *iov, unsigned iov_cnt)
{
    size_t total = 0;
    for (unsigned i = 0; i < iov_cnt; i++) {
        total += iov[i].iov_len;
    }
    return total;
}

#define VIRTIO_GPU_FILL_CMD(out) do {                                   \
    size_t s_ = iov_to_buf(cmd->elem.out_sg, cmd->elem.out_num, 0,      \
                           &(out), sizeof(out));                        \
    CHECK(s_ == sizeof(out));                                           \
} while (0)

static uint64_t fake_map_calls;
static uint64_t fake_live_maps;
static hwaddr fake_max_chunk = UINT64_MAX;
static uint64_t fake_fail_after = UINT64_MAX;
static uint8_t fake_host_page[4096];
static struct virtio_gpu_simple_resource *fake_lookup_res;

static void *dma_memory_map(int as, uint64_t addr, hwaddr *len,
                            int dir, int attrs)
{
    (void)as;
    (void)addr;
    (void)dir;
    (void)attrs;
    fake_map_calls++;
    if (fake_fail_after == 0) {
        return NULL;
    }
    if (fake_fail_after != UINT64_MAX) {
        fake_fail_after--;
    }
    if (*len > fake_max_chunk) {
        *len = fake_max_chunk;
    }
    fake_live_maps++;
    return fake_host_page;
}

static void dma_memory_unmap(int as, void *buffer, hwaddr len,
                             int dir, hwaddr access_len)
{
    (void)as;
    (void)len;
    (void)dir;
    (void)access_len;
    CHECK(buffer == fake_host_page && fake_live_maps > 0);
    fake_live_maps--;
}

static void virtio_gpu_init_udmabuf(struct virtio_gpu_simple_resource *res) { (void)res; }
static void virtio_gpu_fini_udmabuf(VirtIOGPU *g, struct virtio_gpu_simple_resource *res)
{
    (void)g;
    (void)res;
}

static struct virtio_gpu_simple_resource *
virtio_gpu_find_resource(VirtIOGPU *g, uint32_t resource_id)
{
    (void)g;
    return (fake_lookup_res && fake_lookup_res->resource_id == resource_id) ? fake_lookup_res : NULL;
}

#include "virtio-gpu-mapping.inc"

static void run_attach(VirtIOGPU *g, struct virtio_gpu_simple_resource *res,
                       struct virtio_gpu_mem_entry *ents, uint32_t nr_entries,
                       uint32_t want_error)
{
    struct virtio_gpu_resource_attach_backing ab = {
        .resource_id = res->resource_id,
        .nr_entries = nr_entries,
    };
    struct iovec sg[2] = {
        { .iov_base = &ab, .iov_len = sizeof(ab) },
        { .iov_base = ents, .iov_len = (size_t)nr_entries * sizeof(*ents) },
    };
    struct virtio_gpu_ctrl_command cmd = {
        .elem = { .out_sg = sg, .out_num = nr_entries ? 2 : 1 },
    };

    fake_lookup_res = res;
    virtio_gpu_resource_attach_backing(g, &cmd);
    CHECK(cmd.error == want_error);
}

static void test_qemu_paths(void)
{
    const uint64_t max_slots = VIRTIO_GPU_MAX_MAPPING_IOV_SLOTS;
    const uint32_t chunk = VIRTIO_GPU_MAX_MAPPING_ENTRIES;
    const uint32_t full_count = (uint32_t)(max_slots / chunk);
    struct virtio_gpu_mem_entry *ents = calloc(chunk, sizeof(*ents));
    struct virtio_gpu_simple_resource *res = calloc(full_count, sizeof(*res));
    struct virtio_gpu_simple_resource extra;
    VirtIOGPU g1 = { 0 }, g2 = { 0 };

    CHECK(ents != NULL && res != NULL && max_slots % chunk == 0 && full_count == 64);
    for (uint32_t i = 0; i < chunk; i++) {
        ents[i].addr = 0x1000;
        ents[i].length = 4096;
    }

    /* Fill g1 exactly to 256 MiB of iovec slots. */
    for (uint32_t i = 0; i < full_count; i++) {
        res[i].resource_id = i + 1;
        run_attach(&g1, &res[i], ents, chunk, 0);
        CHECK(res[i].iov != NULL && res[i].iov_cnt == chunk);
        CHECK(g1.mapping_iov_slots == (uint64_t)(i + 1) * chunk);
    }
    CHECK(g1.mapping_iov_slots == max_slots && fake_live_maps == max_slots);

    /* A second device keeps its own budget. */
    extra = (struct virtio_gpu_simple_resource){ .resource_id = 900 };
    run_attach(&g2, &extra, ents, chunk, 0);
    CHECK(g2.mapping_iov_slots == chunk);
    virtio_gpu_cleanup_mapping(&g2, &extra);
    CHECK(g2.mapping_iov_slots == 0 && fake_live_maps == max_slots);

    /* Over-budget attach returns ERR_UNSPEC without calling dma_memory_map. */
    extra = (struct virtio_gpu_simple_resource){ .resource_id = 901 };
    uint64_t calls_before = fake_map_calls;
    run_attach(&g1, &extra, ents, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    CHECK(fake_map_calls == calls_before && g1.mapping_iov_slots == max_slots);
    CHECK(extra.iov == NULL && extra.iov_cnt == 0 && extra.addrs == NULL);

    /* Zero-entry attach succeeds at the limit without changing usage. */
    extra = (struct virtio_gpu_simple_resource){ .resource_id = 902 };
    run_attach(&g1, &extra, ents, 0, 0);
    CHECK(extra.iov == NULL && extra.iov_cnt == 0 && g1.mapping_iov_slots == max_slots);

    /* Releasing one backing lets another full-size attach succeed. */
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    CHECK(g1.mapping_iov_slots == max_slots - chunk);
    run_attach(&g1, &res[full_count - 1], ents, chunk, 0);
    CHECK(g1.mapping_iov_slots == max_slots);

    /* Already-attached resource returns ERR_UNSPEC without changing budget. */
    run_attach(&g1, &res[0], ents, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    CHECK(g1.mapping_iov_slots == max_slots && fake_live_maps == max_slots);

    /* One-entry attach is charged a full 16-slot g_renew chunk. */
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    run_attach(&g1, &res[full_count - 1], ents, chunk - VIRTIO_GPU_MAPPING_IOV_CHUNK, 0);
    CHECK(g1.mapping_iov_slots == max_slots - VIRTIO_GPU_MAPPING_IOV_CHUNK);
    extra = (struct virtio_gpu_simple_resource){ .resource_id = 903 };
    run_attach(&g1, &extra, ents, 1, 0);
    CHECK(extra.iov_cnt == 1 && g1.mapping_iov_slots == max_slots);
    struct virtio_gpu_simple_resource blocked = { .resource_id = 904 };
    run_attach(&g1, &blocked, ents, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    virtio_gpu_cleanup_mapping(&g1, &extra);
    CHECK(g1.mapping_iov_slots == max_slots - VIRTIO_GPU_MAPPING_IOV_CHUNK);

    /* Entry splitting past the remaining 16-slot chunk fails mid-loop and unmaps cleanly. */
    struct virtio_gpu_mem_entry split_17 = {
        .addr = 0x1000,
        .length = (VIRTIO_GPU_MAPPING_IOV_CHUNK + 1) * 4096,
    };
    fake_max_chunk = 4096;
    extra = (struct virtio_gpu_simple_resource){ .resource_id = 905 };
    run_attach(&g1, &extra, &split_17, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    CHECK(extra.iov == NULL && extra.iov_cnt == 0 && extra.addrs == NULL);
    CHECK(g1.mapping_iov_slots == max_slots - VIRTIO_GPU_MAPPING_IOV_CHUNK);
    CHECK(fake_live_maps == max_slots - VIRTIO_GPU_MAPPING_IOV_CHUNK);

    /* Split mappings are charged by final niov, not nr_entries. */
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    uint32_t half = chunk / 2;
    for (uint32_t i = 0; i < half; i++) {
        ents[i].length = 8192;
    }
    run_attach(&g1, &res[full_count - 1], ents, half, 0);
    CHECK(res[full_count - 1].iov_cnt == chunk && g1.mapping_iov_slots == max_slots);
    run_attach(&g1, &blocked, ents, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    CHECK(g1.mapping_iov_slots == max_slots - chunk);
    fake_max_chunk = UINT64_MAX;
    for (uint32_t i = 0; i < half; i++) {
        ents[i].length = 4096;
    }

    /* Mid-loop dma_memory_map failure must not subtract uncharged slots. */
    uint64_t used_before = g1.mapping_iov_slots;
    uint64_t maps_before = fake_live_maps;
    fake_fail_after = 4;
    extra = (struct virtio_gpu_simple_resource){ .resource_id = 906 };
    run_attach(&g1, &extra, ents, 10, VIRTIO_GPU_RESP_ERR_UNSPEC);
    fake_fail_after = UINT64_MAX;
    CHECK(extra.iov == NULL && extra.iov_cnt == 0 && extra.addrs == NULL);
    CHECK(g1.mapping_iov_slots == used_before && fake_live_maps == maps_before);

    /* Early failure clears caller output slots. */
    struct iovec dummy_iov, *out_iov = &dummy_iov;
    uint64_t dummy_addr, *out_addr = &dummy_addr;
    uint32_t out_niov = 77;
    struct virtio_gpu_ctrl_command empty_cmd = { 0 };
    CHECK(virtio_gpu_create_mapping_iov(&g1, chunk + 1, 0, &empty_cmd,
                                        &out_addr, &out_iov, &out_niov) == -1);
    CHECK(out_iov == NULL && out_addr == NULL && out_niov == 0);

    for (uint32_t i = 0; i < full_count - 1; i++) {
        virtio_gpu_cleanup_mapping(&g1, &res[i]);
    }
    CHECK(g1.mapping_iov_slots == 0 && fake_live_maps == 0);

    /* Snapshot restore rounds, charges on success, and keeps prior usage on failure. */
    struct virtio_gpu_simple_resource r_ok = {
        .iov_cnt = 5,
        .iov = calloc(5, sizeof(struct iovec)),
        .addrs = calloc(5, sizeof(uint64_t)),
    };
    CHECK(r_ok.iov != NULL && r_ok.addrs != NULL);
    for (uint32_t i = 0; i < r_ok.iov_cnt; i++) {
        r_ok.iov[i].iov_len = 4096;
    }
    CHECK(virtio_gpu_load_restore_mapping(&g1, &r_ok));
    CHECK(g1.mapping_iov_slots == VIRTIO_GPU_MAPPING_IOV_CHUNK && fake_live_maps == 5);

    struct virtio_gpu_simple_resource r_fail = {
        .iov_cnt = 10,
        .iov = calloc(10, sizeof(struct iovec)),
        .addrs = calloc(10, sizeof(uint64_t)),
    };
    CHECK(r_fail.iov != NULL && r_fail.addrs != NULL);
    for (uint32_t i = 0; i < r_fail.iov_cnt; i++) {
        r_fail.iov[i].iov_len = 4096;
    }
    fake_fail_after = 4;
    CHECK(!virtio_gpu_load_restore_mapping(&g1, &r_fail));
    fake_fail_after = UINT64_MAX;
    CHECK(r_fail.iov == NULL && r_fail.iov_cnt == 0 && r_fail.addrs == NULL);
    CHECK(g1.mapping_iov_slots == VIRTIO_GPU_MAPPING_IOV_CHUNK && fake_live_maps == 5);

    struct virtio_gpu_simple_resource r_big = {
        .iov_cnt = (uint32_t)(max_slots - VIRTIO_GPU_MAPPING_IOV_CHUNK + 1),
        .iov = malloc(sizeof(struct iovec)),
        .addrs = malloc(sizeof(uint64_t)),
    };
    CHECK(r_big.iov != NULL && r_big.addrs != NULL);
    CHECK(!virtio_gpu_load_restore_mapping(&g1, &r_big));
    CHECK(r_big.iov == NULL && r_big.iov_cnt == 0 && r_big.addrs == NULL);
    CHECK(g1.mapping_iov_slots == VIRTIO_GPU_MAPPING_IOV_CHUNK && fake_live_maps == 5);

    virtio_gpu_cleanup_mapping(&g1, &r_ok);
    CHECK(g1.mapping_iov_slots == 0 && fake_live_maps == 0);

    free(res);
    free(ents);
}

#else
#include "mapping-budget.inc"
#endif

static void test_budget_math(void)
{
    const uint64_t max_slots = VIRTIO_GPU_MAX_MAPPING_IOV_SLOTS;
    uint64_t slots = 123;
    uint64_t used = 0;

    CHECK(max_slots == (UINT64_C(256) * 1024 * 1024) / sizeof(struct iovec));
    CHECK(virtio_gpu_mapping_iov_slots(0, &slots) && slots == 0);
    CHECK(virtio_gpu_mapping_iov_slots(1, &slots) && slots == 16);
    CHECK(virtio_gpu_mapping_iov_slots(16, &slots) && slots == 16);
    CHECK(virtio_gpu_mapping_iov_slots(17, &slots) && slots == 32);
    CHECK(virtio_gpu_mapping_iov_slots(17867, &slots) && slots == 17872);
    CHECK(virtio_gpu_mapping_iov_slots(UINT64_MAX - 15, &slots) && slots == UINT64_MAX - 15);
    CHECK(!virtio_gpu_mapping_iov_slots(UINT64_MAX - 14, &slots));
    CHECK(!virtio_gpu_mapping_iov_slots(UINT64_MAX, &slots));

    CHECK(virtio_gpu_mapping_iov_fits(0, max_slots));
    CHECK(!virtio_gpu_mapping_iov_fits(0, max_slots + 1));
    CHECK(!virtio_gpu_mapping_iov_fits(0, UINT64_MAX));

    CHECK(virtio_gpu_mapping_iov_charge(&used, 0) && used == 0);
    CHECK(virtio_gpu_mapping_iov_charge(&used, 1) && used == 16);
    virtio_gpu_mapping_iov_release(&used, 1);
    CHECK(used == 0);

    CHECK(virtio_gpu_mapping_iov_charge(&used, max_slots) && used == max_slots);
    CHECK(virtio_gpu_mapping_iov_charge(&used, 0));
    CHECK(!virtio_gpu_mapping_iov_charge(&used, 1) && used == max_slots);

    virtio_gpu_mapping_iov_release(&used, 262144);
    CHECK(used == max_slots - 262144);
    CHECK(!virtio_gpu_mapping_iov_charge(&used, 262145));
    CHECK(virtio_gpu_mapping_iov_charge(&used, 262144) && used == max_slots);

    /* Release clamps at zero on over-release and rounding overflow. */
    virtio_gpu_mapping_iov_release(&used, max_slots + 99);
    CHECK(used == 0);
    used = 32;
    virtio_gpu_mapping_iov_release(&used, UINT64_MAX);
    CHECK(used == 0);

    /* Already-above-limit counter rejects any charge without unsigned wrap. */
    used = max_slots + 1;
    CHECK(!virtio_gpu_mapping_iov_charge(&used, 0));
    CHECK(!virtio_gpu_mapping_iov_charge(&used, 1));
}

int main(void)
{
    test_budget_math();
#ifdef WITH_QEMU_FUNCS
    test_qemu_paths();
    printf("test-mapping-budget: all ok (helpers + qemu functions)\n");
#else
    printf("test-mapping-budget: all ok (helpers)\n");
#endif
    return 0;
}
