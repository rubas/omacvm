# 0082: Textures start with one page and get VM memory only when needed

Status: proposed, built, on by default.

## Context

A window's picture in Omarchy is a texture. Its pixels live on the Mac in a
Metal texture that virglrenderer creates inside QEMU. When the VM creates
one, Linux's `virtio-gpu` driver still allocates and pins its full size in
the VM's memory as guest pages, the resource's backing.

Mesa's virgl driver moves pixels through its own staging buffers, so nothing
in the VM reads those backing pages. About 95 % of them stay zeros. A study
on 2026-12-30 found 440 to 870 MB of them pinned at 5120x2880. The Mac's
memory compressor shrinks zero pages to almost nothing once the Mac is under
pressure, yet the VM never gets that memory back because the pages are pinned
and cannot be swapped.

## Options

1. Leave it as it is. The VM loses that memory to unused backing pages.
2. Create textures without any backing. `check_copy_transfer3d_handles` in
   virglrenderer refuses a copy from a resource without backing. The app
   loses its GL context, which happened in the first prototype.
3. Change Mesa to ask for one page for shared textures too, the way it
   already does for unshared ones it can read back through staging. Other
   processes and the kernel check against the buffer's size. The VM also runs
   Arch's Mesa package, which OmacVM does not replace for OpenGL.
4. Give each texture one placeholder page as its backing and allocate the
   real pages only when something needs them. Chosen.

Upstream Linux had a similar idea in Dmitry Osipenko's 2023 patch
"drm/virtio: Attach shmem BOs dynamically", v15 21/23, at
<https://lists.freedesktop.org/archives/dri-devel/2023-August/420211.html>.
It is not in Linux 7.4.

## Decision

Option 4 is built as a fifth patch for OmacVM's `virtio-gpu` driver,
`src/app/guest/virtio-gpu/linux-virtio-gpu-lazy-pages.patch`, behind the
module option `lazy_pages=1`. The option is off by default in the driver. It
covers 3D resources that are not buffers and are larger than one page. Each
starts with one zeroed page of its own as backing. That page is never shared
between textures, so nothing from one program can turn up in another.

The driver allocates the texture's real pages before anything in the VM can
look at them. That covers the two transfer ioctls, `mmap` of the resource or
of its dma-buf, another driver attaching the dma-buf via `pin` and a kernel
map via `vmap`, for example by V4L2 or a USB display. While holding the
object's reservation lock, the driver detaches the placeholder and attaches
the new pages. Every command stream naming the texture needs that lock too,
so none reaches the Mac while the texture has no backing. If no memory is
free at that moment, the caller gets `ENOMEM`, so an `mmap`, a transfer or an
attach fails. Any pages already allocated go back, the texture stays as it
was and the next try can work. Before this change, creating the texture
failed in the same situation.

Some resources stay eager as before. Buffers keep their full backing because
the Mac reads and writes staging buffers, video bitstreams and query results
directly. Blob resources for Vulkan stay eager too, as do dumb buffers
including mouse cursors and the text console. A VM whose device sits behind
the DMA API also stays eager.

OmacVM.app asks for lazy pages at each start with the SMBIOS string
`omacvm.lazypages=1`. The VM's loader `omacvm-virtio-gpu-load` passes
`lazy_pages=1`. To turn it off, set the hidden `lazyTextures` setting with
`defaults write org.omacvm.app lazyTextures -bool false`, then shut the VM
down and start it again. GPU safe mode in ADR [0018](0018-gpu-safe-mode.md)
also turns it off. `omacvm check` shows the state in its "Texture memory"
line. `omacvm-virtio-gpu-build` tries this patch last. If it does not fit a
kernel, that kernel's driver builds without it and the other patches stay.

## Consequences

On 2026-12-31 we tested a VM with 12 vCPUs and 8 GB on an M5 Max with 36 GB,
running Omarchy 4.6.3, Linux 7.3.7 and Mesa 26.3.1 at 5120x2880, scale 2,
with the window hidden. Starts ran in the order on, off, off, on at Mac load
5 to 8. The table shows pinned graphics pages in the VM in MB, with zero
pages in brackets. Both starts of a kind agreed within 1 MB.

| | off | on |
| --- | ---: | ---: |
| Idle desktop, 25 s after the start | 812 (638) | 350 (176) |
| Chromium with 8 sites and 4 terminals | 453 (381) | 98 (27) |
| After closing them | 422 (364) | 77 (19) |

Memory in use in the VM with the 8 sites open was 4249 and 4195 MB off
against 3867 and 3832 MB on. Each of those four sessions made about 1270 to
1570 textures and none ever needed its pages. In a session with every kind of
screenshot, recording, sharing and video, one of 1549 textures did. While
most of the VM's memory was locked away, 72 windows were opened and closed in
both settings. At least 253 MB stayed available with the option off and at
least 199 MB with it on. All 72 opened. The most their textures pinned was
about 1020 MB off against 300 MB on.

We repeated the tests on the same Mac in the same 8 GB VM with 18 vCPUs
instead of 12, one for each of the Mac's cores. Pinned pages stayed the same.
At idle they were 811 and 812 MB off against 350 MB on. With the browser they
were 453 MB off against 98 and 99 MB on. All 72 windows opened again in both
settings. Available memory dropped to 292 MB with the option off and to 2 MB
with it on. A first map of a texture during another program's copies worked in
all 4000 rounds in both settings. Eighteen test programs ran at once, each
doing 300 of those rounds while a video played. All 18 passed with the option
off and with it on.

- A texture that needs its pages gets them late, so the first map or transfer
  pays the time to allocate them. That happens about once in a session.
- The VM's memory is no longer the main limit on how many textures a program
  can make, though each texture still costs one 4 KiB page in the VM. The
  limits in ADR [0034](0034-gpu-memory-budget-for-runaway-vms.md) take over.
  `virgl-resource-memory-budget.patch` sets a graphics memory budget of three
  quarters of the Mac's memory. ADR 0034 also keeps a reserve for the desktop
  and checks the Mac's memory pressure, so a program can lose its graphics
  context before the budget is reached.
- Whoever adds a path that touches guest pages, in the driver or in
  virglrenderer, has to give the texture its pages first via
  `virtio_gpu_object_populate_locked`.
- A program that asks the Mac for a texture's pixels in its own command
  stream with `VIRGL_CCMD_TRANSFER3D` from the host without ever mapping it
  gets nothing. Mesa does not do that.
- OmacVM runs virglrenderer on desktop OpenGL. If it ever runs on OpenGL ES,
  virglrenderer copies some textures through their guest pages in
  `vrend_resource_copy_fallback`. The option has to stay off then.
- OmacVM's `virtio-gpu` driver now builds on Linux 7.4 as well. Because 7.4
  already has the fix that OmacVM's driver was loaded for on older kernels, a
  normal start there used the kernel's own driver until now, while turning
  `lazy_pages` on loads OmacVM's driver. On 2026-12-31 we ran the
  memory-optimized build of Linux 7.4 in a VM with 12 vCPUs and 8 GB on the
  same Mac at 5120x2880 with the window hidden, where 508 MB were pinned at
  idle with `lazy_pages` off and 265 MB with it on (one start each). With
  `lazy_pages` on, every test in `lazy-pages.c` except the one that needs vkms
  passed, as did 4000 rounds of a first map during another program's copies. A
  window in a screenshot showed the right picture. The browser, video, screen
  sharing and low memory tests ran on 7.3.7 only.
- The patch has not been sent upstream to Linux yet.

`src/tests/e2e/lazy-pages.c` goes through every path with raw ioctls and
checks contents and pages. It includes 400 rounds of a first map during
another program's copies and the out-of-memory case. On a 7.3.7 kernel with
KASAN, lockdep and kmemleak, all eleven tests ran with the option on and ten
with it off. The out-of-memory test only makes sense with it on. In the VM
above, ten of the eleven ran with the option on. The eleventh, a map by the
kernel, needs Linux's test display driver vkms. The VM's kernel doesn't have
it, so that test ran on the debug kernel only. With the option off in the VM,
only seven ran.

In the VM at 5K with the option on, captured pictures matched a known pattern
across `grim` for the whole output and a region, `gpu-screen-recorder` of the
screen and through the desktop portal, Chromium's screen sharing through the
portal, hardware video in Chromium, 60 window resizes, the display off and on,
a new display size and the Vulkan windows `vkcube` and `mpv` on Venus. The
same screenshots, recordings, sharing, video and resizes also ran with the
option off and gave the same results. Firefox starts hardware H.264 decoding
in this VM, gets no surface for the first picture and falls back to software.
Its log says "failed to get VideoFrameSurface". It does the same with the
option off, so it has nothing to do with this change. Its picture is right in
both cases.

We also paused and continued QEMU three times in a row, several times over,
which is what OmacVM.app does when the Mac sleeps. Windows opened before and
after showed the right picture and `lazy-pages.c` passed afterwards. We did
not check the Mac itself or its display going to sleep, an HDR screen or a
DisplayLink USB display that takes the VM's picture.
