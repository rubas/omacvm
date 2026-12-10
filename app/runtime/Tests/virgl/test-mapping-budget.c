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
    uint64_t mapping_iov_bytes;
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
    void *p;

    if (n == 0) {
        return NULL;
    }
    p = malloc(n);
    CHECK(p != NULL);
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
    unsigned i;

    for (i = 0; i < iov_cnt && done < bytes; i++) {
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
    unsigned i;

    for (i = 0; i < iov_cnt; i++) {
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
    CHECK(buffer == fake_host_page);
    CHECK(fake_live_maps > 0);
    fake_live_maps--;
}

static void virtio_gpu_init_udmabuf(struct virtio_gpu_simple_resource *res)
{
    (void)res;
}

static void virtio_gpu_fini_udmabuf(VirtIOGPU *g,
                                    struct virtio_gpu_simple_resource *res)
{
    (void)g;
    (void)res;
}

static struct virtio_gpu_simple_resource *
virtio_gpu_find_resource(VirtIOGPU *g, uint32_t resource_id)
{
    (void)g;
    if (fake_lookup_res && fake_lookup_res->resource_id == resource_id) {
        return fake_lookup_res;
    }
    return NULL;
}

#include "virtio-gpu-mapping.inc"

static void run_attach(VirtIOGPU *g, struct virtio_gpu_simple_resource *res,
                       struct virtio_gpu_mem_entry *ents, uint32_t nr_entries,
                       uint32_t want_error)
{
    struct virtio_gpu_resource_attach_backing ab;
    struct iovec sg[2];
    struct virtio_gpu_ctrl_command cmd;

    memset(&ab, 0, sizeof(ab));
    ab.resource_id = res->resource_id;
    ab.nr_entries = nr_entries;
    sg[0].iov_base = &ab;
    sg[0].iov_len = sizeof(ab);
    sg[1].iov_base = ents;
    sg[1].iov_len = (size_t)nr_entries * sizeof(*ents);
    memset(&cmd, 0, sizeof(cmd));
    cmd.elem.out_sg = sg;
    cmd.elem.out_num = nr_entries ? 2 : 1;
    fake_lookup_res = res;
    virtio_gpu_resource_attach_backing(g, &cmd);
    CHECK(cmd.error == want_error);
}

static void test_qemu_paths(void)
{
    const uint64_t slot_size = sizeof(struct iovec);
    const uint64_t max_slots = VIRTIO_GPU_MAX_MAPPING_IOV_BYTES / slot_size;
    const uint32_t chunk = VIRTIO_GPU_MAX_MAPPING_ENTRIES;
    const uint32_t full_count = (uint32_t)(max_slots / chunk);
    const uint32_t rem_slots = (uint32_t)(max_slots % chunk);
    struct virtio_gpu_mem_entry *ents = calloc(chunk, sizeof(*ents));
    struct virtio_gpu_simple_resource *res = calloc(full_count + 1, sizeof(*res));
    struct virtio_gpu_simple_resource extra;
    VirtIOGPU g1, g2;
    uint32_t i;

    CHECK(ents != NULL && res != NULL);
    CHECK(rem_slots == 0 && full_count == 64);
    for (i = 0; i < chunk; i++) {
        ents[i].addr = 0x1000;
        ents[i].length = 4096;
    }
    memset(&g1, 0, sizeof(g1));
    memset(&g2, 0, sizeof(g2));

    /* Fill g1 exactly to 256 MiB. */
    for (i = 0; i < full_count; i++) {
        res[i].resource_id = i + 1;
        run_attach(&g1, &res[i], ents, chunk, 0);
        CHECK(res[i].iov != NULL);
        CHECK(res[i].iov_cnt == chunk);
        CHECK(g1.mapping_iov_bytes == (uint64_t)(i + 1) * chunk * slot_size);
    }
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES);
    CHECK(fake_live_maps == max_slots);

    /* A second device keeps its own 256 MiB budget. */
    memset(&extra, 0, sizeof(extra));
    extra.resource_id = 900;
    run_attach(&g2, &extra, ents, chunk, 0);
    CHECK(g2.mapping_iov_bytes == (uint64_t)chunk * slot_size);
    virtio_gpu_cleanup_mapping(&g2, &extra);
    CHECK(g2.mapping_iov_bytes == 0);
    CHECK(fake_live_maps == max_slots);

    /* One more entry on full g1 fails with ERR_UNSPEC without mapping. */
    memset(&extra, 0, sizeof(extra));
    extra.resource_id = 901;
    uint64_t calls_before = fake_map_calls;
    run_attach(&g1, &extra, ents, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    CHECK(fake_map_calls == calls_before);
    CHECK(extra.iov == NULL && extra.iov_cnt == 0 && extra.addrs == NULL);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES);

    /* Zero-entry attach still succeeds at the limit without changing usage. */
    memset(&extra, 0, sizeof(extra));
    extra.resource_id = 902;
    run_attach(&g1, &extra, ents, 0, 0);
    CHECK(extra.iov == NULL && extra.iov_cnt == 0);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES);

    /* Releasing one backing lets another full-size attach succeed. */
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES - (uint64_t)chunk * slot_size);
    run_attach(&g1, &res[full_count - 1], ents, chunk, 0);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES);

    /* Already-attached resource returns ERR_UNSPEC without changing budget. */
    run_attach(&g1, &res[0], ents, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES);
    CHECK(fake_live_maps == max_slots);

    /* Entry splitting past the remaining slot fails mid-loop and unmaps cleanly. */
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    run_attach(&g1, &res[full_count - 1], ents, chunk - 1, 0);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES - slot_size);
    struct virtio_gpu_mem_entry split_ent = { .addr = 0x1000, .length = 8192 };
    fake_max_chunk = 4096;
    memset(&extra, 0, sizeof(extra));
    extra.resource_id = 903;
    run_attach(&g1, &extra, &split_ent, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    CHECK(extra.iov == NULL && extra.iov_cnt == 0 && extra.addrs == NULL);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES - slot_size);
    CHECK(fake_live_maps == max_slots - 1);

    /* Split mappings are charged by final niov, not nr_entries. */
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    uint32_t half = chunk / 2;
    for (i = 0; i < half; i++) {
        ents[i].length = 8192;
    }
    run_attach(&g1, &res[full_count - 1], ents, half, 0);
    CHECK(res[full_count - 1].iov_cnt == chunk);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES);
    run_attach(&g1, &extra, &split_ent, 1, VIRTIO_GPU_RESP_ERR_UNSPEC);
    virtio_gpu_cleanup_mapping(&g1, &res[full_count - 1]);
    CHECK(g1.mapping_iov_bytes == VIRTIO_GPU_MAX_MAPPING_IOV_BYTES - (uint64_t)chunk * slot_size);
    fake_max_chunk = UINT64_MAX;
    for (i = 0; i < half; i++) {
        ents[i].length = 4096;
    }

    /* Mid-loop dma_memory_map failure must not subtract uncharged entries. */
    uint64_t used_before = g1.mapping_iov_bytes;
    uint64_t maps_before = fake_live_maps;
    fake_fail_after = 4;
    memset(&extra, 0, sizeof(extra));
    extra.resource_id = 904;
    run_attach(&g1, &extra, ents, 10, VIRTIO_GPU_RESP_ERR_UNSPEC);
    fake_fail_after = UINT64_MAX;
    CHECK(extra.iov == NULL && extra.iov_cnt == 0 && extra.addrs == NULL);
    CHECK(g1.mapping_iov_bytes == used_before);
    CHECK(fake_live_maps == maps_before);

    /* Early failure clears caller output slots. */
    struct iovec dummy_iov;
    uint64_t dummy_addr;
    struct iovec *out_iov = &dummy_iov;
    uint64_t *out_addr = &dummy_addr;
    uint32_t out_niov = 77;
    struct virtio_gpu_ctrl_command empty_cmd;
    memset(&empty_cmd, 0, sizeof(empty_cmd));
    CHECK(virtio_gpu_create_mapping_iov(&g1, chunk + 1, 0, &empty_cmd,
                                        &out_addr, &out_iov, &out_niov) == -1);
    CHECK(out_iov == NULL && out_addr == NULL && out_niov == 0);

    out_iov = &dummy_iov;
    out_addr = &dummy_addr;
    out_niov = 55;
    CHECK(virtio_gpu_create_mapping_iov(&g1, 2, 0, &empty_cmd,
                                        &out_addr, &out_iov, &out_niov) == -1);
    CHECK(out_iov == NULL && out_addr == NULL && out_niov == 0);

    /* Release all backings and confirm counter and map count return to zero. */
    for (i = 0; i < full_count - 1; i++) {
        virtio_gpu_cleanup_mapping(&g1, &res[i]);
    }
    CHECK(g1.mapping_iov_bytes == 0);
    CHECK(fake_live_maps == 0);

    /* Snapshot restore charges on success and leaves prior usage intact on failure. */
    struct virtio_gpu_simple_resource r_ok, r_fail, r_big;
    memset(&r_ok, 0, sizeof(r_ok));
    r_ok.iov_cnt = 128;
    r_ok.iov = calloc(r_ok.iov_cnt, sizeof(*r_ok.iov));
    r_ok.addrs = calloc(r_ok.iov_cnt, sizeof(*r_ok.addrs));
    CHECK(r_ok.iov != NULL && r_ok.addrs != NULL);
    for (i = 0; i < r_ok.iov_cnt; i++) {
        r_ok.iov[i].iov_len = 4096;
    }
    CHECK(virtio_gpu_load_restore_mapping(&g1, &r_ok));
    CHECK(g1.mapping_iov_bytes == 128 * slot_size);
    CHECK(fake_live_maps == 128);

    memset(&r_fail, 0, sizeof(r_fail));
    r_fail.iov_cnt = 10;
    r_fail.iov = calloc(r_fail.iov_cnt, sizeof(*r_fail.iov));
    r_fail.addrs = calloc(r_fail.iov_cnt, sizeof(*r_fail.addrs));
    CHECK(r_fail.iov != NULL && r_fail.addrs != NULL);
    for (i = 0; i < r_fail.iov_cnt; i++) {
        r_fail.iov[i].iov_len = 4096;
    }
    fake_fail_after = 4;
    CHECK(!virtio_gpu_load_restore_mapping(&g1, &r_fail));
    fake_fail_after = UINT64_MAX;
    CHECK(r_fail.iov == NULL && r_fail.iov_cnt == 0 && r_fail.addrs == NULL);
    CHECK(g1.mapping_iov_bytes == 128 * slot_size);
    CHECK(fake_live_maps == 128);

    memset(&r_big, 0, sizeof(r_big));
    r_big.iov_cnt = (uint32_t)(max_slots - 127);
    r_big.iov = malloc(sizeof(*r_big.iov));
    r_big.addrs = malloc(sizeof(*r_big.addrs));
    CHECK(r_big.iov != NULL && r_big.addrs != NULL);
    CHECK(!virtio_gpu_load_restore_mapping(&g1, &r_big));
    CHECK(r_big.iov == NULL && r_big.iov_cnt == 0 && r_big.addrs == NULL);
    CHECK(g1.mapping_iov_bytes == 128 * slot_size);
    CHECK(fake_live_maps == 128);

    virtio_gpu_cleanup_mapping(&g1, &r_ok);
    CHECK(g1.mapping_iov_bytes == 0);
    CHECK(fake_live_maps == 0);

    free(res);
    free(ents);
}

#else
#include "mapping-budget.inc"
#endif

static void test_budget_math(void)
{
    const uint64_t slot_size = sizeof(struct iovec);
    const uint64_t max_slots = VIRTIO_GPU_MAX_MAPPING_IOV_BYTES / slot_size;
    const uint64_t max_no_overflow = UINT64_MAX / slot_size;
    uint64_t bytes = 123;
    uint64_t used = 0;

    CHECK(VIRTIO_GPU_MAX_MAPPING_IOV_BYTES == UINT64_C(256) * 1024 * 1024);
    CHECK(virtio_gpu_mapping_iov_size(0, &bytes) && bytes == 0);
    CHECK(virtio_gpu_mapping_iov_size(17867, &bytes) && bytes == 17867 * slot_size);
    CHECK(virtio_gpu_mapping_iov_size(max_no_overflow, &bytes));
    CHECK(!virtio_gpu_mapping_iov_size(max_no_overflow + 1, &bytes));
    CHECK(!virtio_gpu_mapping_iov_size(UINT64_MAX, &bytes));

    CHECK(!virtio_gpu_mapping_iov_fits(0, max_no_overflow));
    CHECK(!virtio_gpu_mapping_iov_fits(0, max_no_overflow + 1));
    CHECK(!virtio_gpu_mapping_iov_fits(0, UINT64_MAX));
    CHECK(virtio_gpu_mapping_iov_fits(0, max_slots));
    CHECK(!virtio_gpu_mapping_iov_fits(0, max_slots + 1));

    CHECK(virtio_gpu_mapping_iov_charge(&used, 0) && used == 0);
    CHECK(virtio_gpu_mapping_iov_charge(&used, max_slots));
    CHECK(used == max_slots * slot_size);
    CHECK(virtio_gpu_mapping_iov_charge(&used, 0));
    CHECK(!virtio_gpu_mapping_iov_charge(&used, 1));
    CHECK(used == max_slots * slot_size);

    virtio_gpu_mapping_iov_release(&used, 262144);
    CHECK(used == (max_slots - 262144) * slot_size);
    CHECK(!virtio_gpu_mapping_iov_charge(&used, 262145));
    CHECK(virtio_gpu_mapping_iov_charge(&used, 262144));
    CHECK(used == max_slots * slot_size);

    /* Release clamps at zero on over-release and multiplication overflow. */
    virtio_gpu_mapping_iov_release(&used, max_slots + 99);
    CHECK(used == 0);
    used = 4096;
    virtio_gpu_mapping_iov_release(&used, UINT64_MAX);
    CHECK(used == 0);

    /* Already-above-limit counter rejects any charge without unsigned wrap. */
    used = VIRTIO_GPU_MAX_MAPPING_IOV_BYTES + 1;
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
