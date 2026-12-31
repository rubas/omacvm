/* Every way a virtio-gpu texture's guest pages get used (lazy_pages of OmacVM's
 * virtio-gpu, ADR 0082), with raw ioctls and virgl commands instead of Mesa.
 * Checks the contents, the pages held (Unevictable) and that nothing hangs, with
 * the option on or off. In the VM, as root:
 *   gcc -O2 -o /tmp/lazy-pages lazy-pages.c && /tmp/lazy-pages
 *   lazy-pages [-c CGROUP] [TEST...]
 * CGROUP: an empty cgroup v2 folder with the memory controller, for the test
 * without memory (mkdir /sys/fs/cgroup/lazy-pages). modprobe vgem before it for
 * the test with another device. ROUNDS: rounds of "race" and "many" (400).
 */
#define _GNU_SOURCE
#include <drm/drm.h>
#include <drm/drm_mode.h>
#include <drm/virtgpu_drm.h>
#include <linux/dma-buf.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define CMD0(c, o, l) ((c) | ((o) << 8) | ((uint32_t)(l) << 16))
enum { CC_TRANSFER3D = 43, CC_COPY_TRANSFER3D = 45 };
enum { TO_HOST = 1, FROM_HOST = 2 };
enum { TARGET_BUFFER = 0, TARGET_2D = 2 };
enum { BIND_RT = 1 << 1, BIND_SV = 1 << 3, BIND_VB = 1 << 4, BIND_STAGING = 1 << 19, BIND_SHARED = 1 << 20 };
enum { FMT_BGRA = 1, FMT_R8 = 64 };

static int fails, lazy;
static const char *cgroup;

static void result(int good, const char *fmt, ...) {
  va_list ap;
  printf(good ? "ok   " : "FAIL ");
  va_start(ap, fmt);
  vprintf(fmt, ap);
  va_end(ap);
  printf("\n");
  fflush(stdout);
  if (!good) fails++;
}

static int xioctl(int fd, unsigned long req, void *arg) {
  int r;
  do r = ioctl(fd, req, arg);
  while (r < 0 && errno == EINTR);
  return r;
}

static long meminfo(const char *key) {
  char line[256];
  long v = -1;
  FILE *f = fopen("/proc/meminfo", "r");
  while (fgets(line, sizeof line, f))
    if (!strncmp(line, key, strlen(key)) && line[strlen(key)] == ':') v = atol(line + strlen(key) + 1);
  fclose(f);
  return v;
}
/* The pages behind GEM objects are unevictable shared memory. */
static long pinned_mb(void) { return meminfo("Unevictable") / 1024; }

/* The first node /dev/dri/PREFIX<N> of the driver WANT, or -1. */
static int open_drm(const char *prefix, const char *want) {
  char path[64], name[32];
  for (int i = 0; i < 192; i++) {
    snprintf(path, sizeof path, "/dev/dri/%s%d", prefix, i);
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) continue;
    struct drm_version v = {.name = name, .name_len = sizeof name - 1};
    memset(name, 0, sizeof name);
    if (!xioctl(fd, DRM_IOCTL_VERSION, &v) && !strcmp(name, want)) return fd;
    close(fd);
  }
  return -1;
}
static int open_gpu(void) {
  int fd = open_drm("renderD", "virtio_gpu");
  if (fd < 0) { fprintf(stderr, "no virtio_gpu render node\n"); exit(2); }
  return fd;
}

struct res {
  int fd;
  uint32_t bo, id, w, h, size;
};

static struct res create(int fd, uint32_t target, uint32_t fmt, uint32_t bind, uint32_t w, uint32_t h, uint32_t size) {
  struct drm_virtgpu_resource_create c = {.target = target, .format = fmt, .bind = bind, .width = w, .height = h,
                                          .depth = 1, .array_size = 1, .size = size, .stride = target ? w * 4 : 0};
  if (xioctl(fd, DRM_IOCTL_VIRTGPU_RESOURCE_CREATE, &c)) {
    printf("create %ux%u: %s\n", w, h, strerror(errno));
    return (struct res){.fd = fd};
  }
  return (struct res){fd, c.bo_handle, c.res_handle, w, h, size};
}
static struct res texture(int fd, uint32_t w, uint32_t h) {
  return create(fd, TARGET_2D, FMT_BGRA, BIND_RT | BIND_SV | BIND_SHARED, w, h, w * h * 4);
}
static struct res buffer(int fd, uint32_t size) {
  return create(fd, TARGET_BUFFER, FMT_R8, BIND_STAGING, size, 1, size);
}
static void drop(struct res *r) {
  struct drm_gem_close c = {.handle = r->bo};
  if (r->bo) xioctl(r->fd, DRM_IOCTL_GEM_CLOSE, &c);
  r->bo = 0;
}
static void *map(struct res *r) {
  struct drm_virtgpu_map m = {.handle = r->bo};
  if (xioctl(r->fd, DRM_IOCTL_VIRTGPU_MAP, &m)) return MAP_FAILED;
  return mmap(NULL, r->size, PROT_READ | PROT_WRITE, MAP_SHARED, r->fd, m.offset);
}
static void wait_idle(struct res *r) {
  struct drm_virtgpu_3d_wait w = {.handle = r->bo};
  while (xioctl(r->fd, DRM_IOCTL_VIRTGPU_WAIT, &w) && errno == EBUSY) usleep(100);
}
static int exec(int fd, uint32_t *cmd, uint32_t dwords, uint32_t *bos, uint32_t n) {
  struct drm_virtgpu_execbuffer e = {.size = dwords * 4, .command = (uintptr_t)cmd, .bo_handles = (uintptr_t)bos,
                                     .num_bo_handles = n, .fence_fd = -1};
  return xioctl(fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, &e);
}
/* What Mesa does for textures: a copy through a staging buffer. */
static int copy(struct res *tex, struct res *stage, int from_host) {
  uint32_t c[15] = {CMD0(CC_COPY_TRANSFER3D, 0, 14), tex->id, 0, 0, tex->w * 4, 0, 0, 0, 0, tex->w, tex->h, 1,
                    stage->id, 0, 1 | (from_host ? 2 : 0)};
  uint32_t bos[2] = {tex->bo, stage->bo};
  return exec(tex->fd, c, 15, bos, 2);
}
/* The transfer in the command stream, on the resource's own backing. */
static int stream_transfer(struct res *tex, int dir) {
  uint32_t c[14] = {CMD0(CC_TRANSFER3D, 0, 13), tex->id, 0, 0, 0, 0, 0, 0, 0, tex->w, tex->h, 1, 0, dir};
  return exec(tex->fd, c, 14, &tex->bo, 1);
}
static int transfer(struct res *r, int dir) {
  struct drm_virtgpu_3d_transfer_to_host t = {.bo_handle = r->bo, .box = {.w = r->w, .h = r->h, .d = 1}};
  _Static_assert(sizeof t == sizeof(struct drm_virtgpu_3d_transfer_from_host), "same layout");
  return xioctl(r->fd, dir == TO_HOST ? DRM_IOCTL_VIRTGPU_TRANSFER_TO_HOST : DRM_IOCTL_VIRTGPU_TRANSFER_FROM_HOST, &t);
}

static void fill(uint32_t *p, struct res *r, uint32_t seed) {
  for (uint32_t i = 0; i < r->size / 4; i++) p[i] = (i * 2654435761u) ^ seed;
}
static long wrong(const uint32_t *p, struct res *r, uint32_t seed) {
  long n = 0;
  for (uint32_t i = 0; i < r->size / 4; i++) n += p[i] != ((i * 2654435761u) ^ seed);
  return n;
}
static long nonzero(const uint32_t *p, struct res *r) {
  long n = 0;
  for (uint32_t i = 0; i < r->size / 4; i++) n += p[i] != 0;
  return n;
}

/* A texture with a pattern on the host, never mapped or transferred itself. */
struct stage { struct res r; uint32_t *p; };
static struct stage stage(int fd, uint32_t size) {
  struct stage s = {.r = buffer(fd, size)};
  s.p = map(&s.r);
  if (s.p == MAP_FAILED) { perror("map staging buffer"); exit(2); }
  memset(s.p, 0, size);
  return s;
}
static void unstage(struct stage *s) { munmap(s->p, s->r.size); drop(&s->r); }
static struct res pattern_texture(int fd, uint32_t w, uint32_t h, struct stage *s, uint32_t seed) {
  struct res t = texture(fd, w, h);
  fill(s->p, &s->r, seed);
  if (copy(&t, &s->r, 0)) perror("copy to host");
  wait_idle(&s->r);
  return t;
}
static long host_wrong(struct res *t, struct stage *s, uint32_t seed) {
  memset(s->p, 0xee, s->r.size);
  if (copy(t, &s->r, 1)) return -1;
  wait_idle(&s->r);
  return wrong(s->p, &s->r, seed);
}
static long host_nonzero(struct res *t, struct stage *s) {
  memset(s->p, 0xee, s->r.size);
  if (copy(t, &s->r, 1)) return -1;
  wait_idle(&s->r);
  return nonzero(s->p, &s->r);
}

enum { W = 4096, H = 2048, MB = W * H * 4 / 1048576 };   /* 32 MB: far above the noise of Unevictable */

static void expect_pages(const char *what, long before, int want) {
  long got = pinned_mb() - before;
  /* A closed resource gives its pages back once the host has answered. */
  for (int i = 0; !want && got >= 4 && i < 20; i++) {
    usleep(100000);
    got = pinned_mb() - before;
  }
  if (want) result(got > MB - 4 && got < MB + 8, "%s: the texture has its pages (%ld of %d MB)", what, got, MB);
  else result(got < 4, "%s: no pages (%ld of %d MB)", what, got, MB);
}

static void t_staging(void) {
  int fd = open_gpu();
  struct stage s = stage(fd, W * H * 4);
  long m = pinned_mb();
  struct res t = pattern_texture(fd, W, H, &s, 1);
  long w = host_wrong(&t, &s, 1);
  result(w == 0, "staging: copies to and from the host, never mapped (%ld wrong)", w);
  expect_pages("staging", m, !lazy);
  drop(&t);
  unstage(&s);
  close(fd);
}
static void t_get_then_map(void) {
  int fd = open_gpu();
  struct stage s = stage(fd, W * H * 4);
  long m = pinned_mb();
  struct res t = pattern_texture(fd, W, H, &s, 2);
  int r = transfer(&t, FROM_HOST);
  wait_idle(&t);
  expect_pages("transfer from host, then map", m, 1);
  uint32_t *p = map(&t);
  long w = p == MAP_FAILED ? -1 : wrong(p, &t, 2);
  result(!r && w == 0, "transfer from host, then map (%ld wrong)", w);
  munmap(p, t.size);
  drop(&t);
  expect_pages("transfer from host, closed", m, 0);
  unstage(&s);
  close(fd);
}
static void t_map_then_get(void) {
  int fd = open_gpu();
  struct stage s = stage(fd, W * H * 4);
  long m = pinned_mb();
  struct res t = pattern_texture(fd, W, H, &s, 3);
  uint32_t *p = map(&t);
  long z = p == MAP_FAILED ? -1 : nonzero(p, &t);
  result(z == 0, "map: a new texture's pages are zeros (%ld are not)", z);
  expect_pages("map", m, 1);
  int r = transfer(&t, FROM_HOST);
  wait_idle(&t);
  long w = wrong(p, &t, 3);
  result(!r && w == 0, "map, then transfer from host (%ld wrong)", w);
  fill(p, &t, 4);
  r = transfer(&t, TO_HOST);
  w = host_wrong(&t, &s, 4);
  result(!r && w == 0, "write through the map, transfer to host (%ld wrong)", w);
  fill(p, &t, 5);
  r = stream_transfer(&t, TO_HOST);
  w = host_wrong(&t, &s, 5);
  result(!r && w == 0, "write through the map, transfer in the command stream (%ld wrong)", w);
  munmap(p, t.size);
  drop(&t);
  unstage(&s);
  close(fd);
}
static void t_put_unmapped(void) {
  int fd = open_gpu();
  struct stage s = stage(fd, W * H * 4);
  struct res t = pattern_texture(fd, W, H, &s, 6);
  int r = transfer(&t, TO_HOST);
  long z = host_nonzero(&t, &s);
  result(!r && z == 0, "transfer to host before any map: its zeros (%ld are not)", z);
  drop(&t);
  unstage(&s);
  close(fd);
}
static int export_fd(struct res *r) {
  struct drm_prime_handle p = {.handle = r->bo, .flags = DRM_CLOEXEC | DRM_RDWR};
  return xioctl(r->fd, DRM_IOCTL_PRIME_HANDLE_TO_FD, &p) ? -1 : p.fd;
}
static uint32_t import_fd(int fd, int dmabuf) {
  struct drm_prime_handle p = {.fd = dmabuf};
  return xioctl(fd, DRM_IOCTL_PRIME_FD_TO_HANDLE, &p) ? 0 : p.handle;
}
static void t_dmabuf_mmap(void) {
  int fd = open_gpu(), fd2 = open_gpu();
  struct stage s = stage(fd, W * H * 4), s2 = stage(fd2, W * H * 4);   /* s2 first: it makes the client's context */
  long m = pinned_mb();
  struct res t = pattern_texture(fd, W, H, &s, 7);
  int db = export_fd(&t);
  struct res t2 = t;
  t2.fd = fd2;
  t2.bo = import_fd(fd2, db);
  long w = host_wrong(&t2, &s2, 7);
  result(t2.bo && w == 0, "dma-buf: another client reads it on the host (%ld wrong)", w);
  expect_pages("dma-buf export and import into virtio-gpu", m, !lazy);
  uint32_t *p = mmap(NULL, t.size, PROT_READ | PROT_WRITE, MAP_SHARED, db, 0);
  expect_pages("dma-buf mmap", m, 1);
  int r = transfer(&t2, FROM_HOST);
  wait_idle(&t);
  w = p == MAP_FAILED ? -1 : wrong(p, &t, 7);
  result(!r && w == 0, "dma-buf mmap, then the other client's transfer (%ld wrong)", w);
  munmap(p, t.size);
  close(db);
  drop(&t2);
  drop(&t);
  unstage(&s2);
  unstage(&s);
  close(fd2);
  close(fd);
}
static void hung(int sig) {
  (void)sig;
  static const char msg[] = "FAIL hung: a call did not come back within 20 s\n";
  if (write(1, msg, sizeof msg - 1)) {}
  _exit(3);
}
/* Another driver attaches (pins) and maps the pages. */
static void t_other_device(void) {
  int fd = open_gpu(), o = open_drm("card", "vgem");
  if (o < 0) o = open_drm("card", "vkms");
  if (o < 0) { printf("skip other device: neither vgem nor vkms\n"); close(fd); return; }
  struct stage s = stage(fd, W * H * 4);
  long m = pinned_mb();
  struct res t = pattern_texture(fd, W, H, &s, 8);
  int db = export_fd(&t);
  signal(SIGALRM, hung);
  alarm(20);
  struct res i = {.fd = o, .bo = import_fd(o, db), .size = t.size};
  alarm(0);
  result(i.bo != 0, "another device attaches the dma-buf: %s", i.bo ? "it returns" : strerror(errno));
  expect_pages("another device attached", m, 1);
  int r = transfer(&t, FROM_HOST);
  wait_idle(&t);
  struct drm_mode_map_dumb d = {.handle = i.bo};
  uint32_t *p = MAP_FAILED;
  if (!xioctl(o, DRM_IOCTL_MODE_MAP_DUMB, &d)) p = mmap(NULL, t.size, PROT_READ | PROT_WRITE, MAP_SHARED, o, d.offset);
  if (p == MAP_FAILED) printf("skip: no CPU map through the other device (%s)\n", strerror(errno));
  else {
    long w = wrong(p, &t, 8);
    result(!r && w == 0, "the other device's view of the pages (%ld wrong)", w);
    munmap(p, t.size);
  }
  close(db);
  drop(&i);
  drop(&t);
  unstage(&s);
  close(o);
  close(fd);
}
/* vkms composes a frame buffer through dma_buf_vmap: nothing else asks for the pages. */
static void t_vmap(void) {
  int fd = open_gpu(), o = open_drm("card", "vkms");
  if (o < 0) { printf("skip kernel map: no vkms\n"); close(fd); return; }
  uint32_t crtc[8], conn[8], w = 1024, h = 768;
  struct drm_mode_card_res cr = {.crtc_id_ptr = (uintptr_t)crtc, .connector_id_ptr = (uintptr_t)conn, .count_crtcs = 8, .count_connectors = 8};
  if (xioctl(o, DRM_IOCTL_MODE_GETRESOURCES, &cr) || !cr.count_crtcs || !cr.count_connectors) { perror("vkms resources"); fails++; return; }
  struct drm_mode_modeinfo modes[64];
  struct drm_mode_get_connector gc = {.connector_id = conn[0], .modes_ptr = (uintptr_t)modes, };
  xioctl(o, DRM_IOCTL_MODE_GETCONNECTOR, &gc);
  gc.count_props = gc.count_encoders = 0;
  if (gc.count_modes > 64) gc.count_modes = 64;
  xioctl(o, DRM_IOCTL_MODE_GETCONNECTOR, &gc);
  int mi = -1;
  for (uint32_t k = 0; k < gc.count_modes; k++) if (modes[k].hdisplay == w && modes[k].vdisplay == h) { mi = k; break; }
  if (mi < 0) { printf("skip kernel map: vkms has no 1024x768\n"); return; }
  struct stage s = stage(fd, w * h * 4);
  struct res t = pattern_texture(fd, w, h, &s, 9);
  int db = export_fd(&t);
  signal(SIGALRM, hung);
  alarm(20);
  uint32_t ih = import_fd(o, db);
  struct drm_mode_fb_cmd2 fb = {.width = w, .height = h, .pixel_format = 0x34325258 /* XR24 */, .handles = {ih}, .pitches = {w * 4}};
  int r = xioctl(o, DRM_IOCTL_MODE_ADDFB2, &fb);
  struct drm_mode_crtc c = {.crtc_id = crtc[0], .fb_id = fb.fb_id, .set_connectors_ptr = (uintptr_t)conn, .count_connectors = 1, .mode_valid = 1, .mode = modes[mi]};
  if (!r) r = xioctl(o, DRM_IOCTL_MODE_SETCRTC, &c);
  alarm(0);
  result(!r, "a kernel driver maps the dma-buf (vkms shows it): %s", r ? strerror(errno) : "ok");
  if (stream_transfer(&t, TO_HOST)) perror("exec");
  long z = host_nonzero(&t, &s);
  result(z == 0, "after the kernel map the host uses the same pages (%ld are not its zeros)", z);
  struct drm_mode_crtc off = {.crtc_id = crtc[0]};
  xioctl(o, DRM_IOCTL_MODE_SETCRTC, &off);
  xioctl(o, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
  struct drm_gem_close gcl = {.handle = ih};
  xioctl(o, DRM_IOCTL_GEM_CLOSE, &gcl);
  close(db);
  drop(&t);
  unstage(&s);
  close(o);
  close(fd);
}

/* One client copies from a texture while another one maps it for the first time. */
struct racer { struct res t; struct stage s; _Atomic int go, done; uint32_t seed; long bad; };
static void *race_copies(void *arg) {
  struct racer *r = arg;
  while (!r->go) ;
  while (!r->done) if (host_wrong(&r->t, &r->s, r->seed)) { r->bad++; break; }
  if (host_wrong(&r->t, &r->s, r->seed)) r->bad++;
  return NULL;
}
static void t_race(void) {
  enum { RW = 512, RH = 512 };
  int rounds = getenv("ROUNDS") ? atoi(getenv("ROUNDS")) : 400;
  int fd = open_gpu(), fd2 = open_gpu();
  struct stage s = stage(fd, RW * RH * 4), s2 = stage(fd2, RW * RH * 4);
  long bad = 0, mapped_bad = 0;
  for (int i = 0; i < rounds; i++) {
    uint32_t seed = 100 + i;
    struct res t = pattern_texture(fd, RW, RH, &s, seed);
    int db = export_fd(&t);
    struct racer r = {.t = t, .s = s2, .seed = seed};
    r.t.fd = fd2;
    r.t.bo = import_fd(fd2, db);
    pthread_t th;
    pthread_create(&th, NULL, race_copies, &r);
    r.go = 1;
    usleep(rand() % 1500);
    uint32_t *p = map(&t);
    transfer(&t, FROM_HOST);
    wait_idle(&t);
    if (p == MAP_FAILED || wrong(p, &t, seed)) mapped_bad++;
    r.done = 1;
    pthread_join(th, NULL);
    bad += r.bad;
    munmap(p, t.size);
    close(db);
    drop(&r.t);
    drop(&t);
  }
  result(!bad && !mapped_bad, "a first map during another client's copies: %d rounds, %ld with wrong copies, %ld with a wrong map", rounds, bad, mapped_bad);
  unstage(&s2);
  unstage(&s);
  close(fd2);
  close(fd);
}
/* Two threads map the same texture first. */
static void *race_map(void *arg) {
  struct racer *r = arg;
  while (!r->go) ;
  uint32_t *p = map(&r->t);
  if (p == MAP_FAILED) { r->bad = 1; return NULL; }
  p[r->seed] = r->seed;
  munmap(p, r->t.size);
  return NULL;
}
static void t_race_maps(void) {
  int fd = open_gpu();
  long bad = 0;
  for (int i = 0; i < 200; i++) {
    struct racer r = {.t = texture(fd, 512, 512)};
    struct racer a = r, b = r;
    a.seed = 1; b.seed = 2;
    pthread_t x, y;
    pthread_create(&x, NULL, race_map, &a);
    pthread_create(&y, NULL, race_map, &b);
    a.go = b.go = 1;
    transfer(&r.t, TO_HOST);
    pthread_join(x, NULL);
    pthread_join(y, NULL);
    uint32_t *p = map(&r.t);
    bad += a.bad || b.bad || p == MAP_FAILED || p[1] != 1 || p[2] != 2;
    munmap(p, r.t.size);
    drop(&r.t);
  }
  result(!bad, "two threads map a new texture at once, a third transfers: 200 rounds, %ld wrong", bad);
  close(fd);
}
static void t_many(void) {
  int fd = open_gpu(), rounds = getenv("ROUNDS") ? atoi(getenv("ROUNDS")) : 400;
  long m = pinned_mb(), peak = 0;
  int failed = 0;
  for (int i = 0; i < 4 * rounds; i++) {
    struct res t[4];
    for (int k = 0; k < 4; k++) { t[k] = texture(fd, 1024, 1024); failed += !t[k].bo; }
    if (i % 5 == 0) {
      void *p = map(&t[i % 4]);
      if (p == MAP_FAILED) failed++;
      else { memset(p, 1, 4096); munmap(p, t[i % 4].size); }
    }
    long now = pinned_mb() - m;
    if (now > peak) peak = now;
    for (int k = 0; k < 4; k++) drop(&t[k]);
  }
  close(fd);
  sleep(1);
  long left = pinned_mb() - m;
  result(!failed && left < 4, "%d textures, one in 20 mapped: %d failed, %ld MB pinned at most, %ld MB left over", 16 * rounds, failed, peak, left);
}
static void cg(const char *f, const char *v) {
  char p[512];
  snprintf(p, sizeof p, "%s/%s", cgroup, f);
  int fd = open(p, O_WRONLY);
  if (fd < 0 || write(fd, v, strlen(v)) < 0) printf("cgroup %s: %s\n", f, strerror(errno));
  if (fd >= 0) close(fd);
}
static long cg_shmem_kb(void) {
  char p[512], line[128];
  long v = -1;
  snprintf(p, sizeof p, "%s/memory.stat", cgroup);
  FILE *f = fopen(p, "r");
  while (f && fgets(line, sizeof line, f)) if (!strncmp(line, "shmem ", 6)) v = atol(line + 6) / 1024;
  if (f) fclose(f);
  return v;
}
static void t_nomem(void) {
  if (!cgroup || !lazy) { printf("skip no memory: %s\n", cgroup ? "every texture has its pages already" : "no -c CGROUP"); return; }
  int fd = open_gpu();
  struct stage s = stage(fd, W * H * 4);
  struct res t = pattern_texture(fd, W, H, &s, 10);
  char pid[32];
  snprintf(pid, sizeof pid, "%d", getpid());
  cg("memory.swap.max", "0");
  cg("memory.max", "20M");
  cg("cgroup.procs", pid);
  void *p = map(&t);
  int e = errno;
  result(p == MAP_FAILED && e == ENOMEM, "map without memory: %s", p == MAP_FAILED ? strerror(e) : "it worked");
  long kb = cg_shmem_kb();
  result(kb >= 0 && kb < 1024, "it gave back the pages it got (%ld KB left)", kb);
  int r = transfer(&t, FROM_HOST);
  e = errno;
  result(r && e == ENOMEM, "transfer from host without memory: %s", r ? strerror(e) : "it worked");
  r = transfer(&t, TO_HOST);
  e = errno;
  result(r && e == ENOMEM, "transfer to host without memory: %s", r ? strerror(e) : "it worked");
  long w = host_wrong(&t, &s, 10);
  result(w == 0, "after it the texture still copies on the host (%ld wrong)", w);
  cg("memory.max", "max");
  p = map(&t);
  r = transfer(&t, FROM_HOST);
  wait_idle(&t);
  w = p == MAP_FAILED ? -1 : wrong(p, &t, 10);
  result(!r && w == 0, "with memory again the same texture maps (%ld wrong)", w);
  if (p != MAP_FAILED) munmap(p, t.size);
  drop(&t);
  unstage(&s);
  close(fd);
}

static const struct { const char *name; void (*run)(void); } tests[] = {
  {"staging", t_staging}, {"get", t_get_then_map}, {"map", t_map_then_get}, {"put", t_put_unmapped},
  {"dmabuf", t_dmabuf_mmap}, {"maps", t_race_maps}, {"race", t_race}, {"many", t_many},
  {"nomem", t_nomem}, {"vmap", t_vmap}, {"device", t_other_device},
};
int main(int argc, char **argv) {
  char v = 'N';
  int f = open("/sys/module/virtio_gpu/parameters/lazy_pages", O_RDONLY);
  if (f >= 0 && read(f, &v, 1) == 1) close(f);
  lazy = v == 'Y';
  printf("lazy_pages: %s\n", f < 0 ? "no such option" : lazy ? "on" : "off");
  if (argc > 2 && !strcmp(argv[1], "-c")) { cgroup = argv[2]; argv += 2; argc -= 2; }
  for (int a = 1; a < argc; a++) {
    size_t i = 0;
    while (i < sizeof tests / sizeof *tests && strcmp(argv[a], tests[i].name)) i++;
    if (i == sizeof tests / sizeof *tests) { printf("lazy-pages: no test %s\n", argv[a]); return 2; }
  }
  for (size_t i = 0; i < sizeof tests / sizeof *tests; i++) {
    int run = argc < 2;
    for (int a = 1; a < argc; a++) run |= !strcmp(argv[a], tests[i].name);
    if (run) tests[i].run();
  }
  printf(fails ? "lazy-pages: %d failed\n" : "lazy-pages: all passed\n", fails);
  return fails != 0;
}
