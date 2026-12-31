# 0078: What a Vulkan draw costs on the Mac

Status: accepted, built (`venus-draw-speed`).

## Context

A Vulkan app in the VM has one thread on the Mac that takes each of its calls
from a ring, checks it and makes it in KosmicKrisp. In an app with many draws
that thread sets the frame rate. WebGL Aquarium with 30,000 fish (Chromium on
Vulkan in a VM with 15 CPUs and 14 GB, 2560x1440, on an M5 Max with macOS
27.3.1) ran at 47 fps, and the thread worked 17 ms on each frame.

A profile showed three costs that have nothing to do with the app's drawing:

1. KosmicKrisp copied 2240 bytes to the GPU for every draw with a changed push
   constant or descriptor set. Nearly half of it was room for dynamic buffers
   that no shader had. It also kept 33 recording buffers per command pool, so a
   frame with more draws made new Metal heaps every time.
2. vkr looks up each object a command names. It took a mutex and searched a
   hash table each time, 19 to 33 % of the thread's time.
3. The Venus threads ran at the default priority, like the vCPUs and most
   programs on the Mac. On a busy Mac the app waited for each of them.

vkr also called `setpriority(PRIO_PROCESS, 0)` with the nice value of an app's
thread. Mesa sends it when a thread that records and submits nothing makes a
pipeline, as the compile threads of games do. The call is per thread on Linux. On
macOS it changes the whole process and only root can set it back, so one such
thread slowed all of QEMU until the VM's next start.

## Options

For KosmicKrisp:

1. Take Mesa main (102f3da1866) and patch it. A draw costs the same there as at
   our pin, and the code to change is the same. main also brings geometry
   shaders and new barriers. The first is more for guests to reach that vkr has
   no checks for. The second changes how passes are split, which vkr's cap on
   Metal passes counts on (`virgl-venus-encoder-cap.patch`).
2. Patch the pinned Mesa.

For the lookups:

1. A table of the objects named last, one slot per low bits of the id, behind
   the context's dispatch lock (ADR 0065's fourth amendment).
2. Keep the hash table, but with a cheaper hash and without the mutex where the
   dispatch lock is held. Nothing can go stale. Aquarium gained 7 %, the table
   17 %.

For the threads: user-initiated, or user-interactive like QEMU's main loop. The
main loop moves the VM's input and part of its sound (ADR 0036), and an app that
draws without a pause must not take its place.

## Decision

- `mesa-kosmickrisp-draw-upload.patch` on the pinned Mesa. A draw uploads the
  dynamic buffers up to the last one that a shader bound so far in the command
  buffer has in its layouts. A command pool keeps up to 128 MB of recording
  buffers (4 MB before) and once a second frees half of those that no recording
  needed. A newer Mesa is a change of its own.
- `virgl-venus-object-cache.patch`. Ids leave the object table in one function,
  and it clears the slot too. Only a thread that holds the dispatch lock reads or
  fills the slots. The runtime's build stops when a second place takes ids out
  of the table.
- `virgl-venus-thread-qos.patch`. Every Venus thread runs at user-initiated. A
  ring that comes with a positive nice value stays at the default class. Nothing
  calls `setpriority` on macOS.

## Consequences

WebGL Aquarium in the VM (30,000 fish, no frame limit, window hidden, medians of
2 to 4 runs in turns, the Mac's load 9 to 15 before each run but one). "Busy" is
a busy loop per core of the Mac:

| | quiet | busy | the ring's thread, quiet |
|---|---|---|---|
| before | 47 fps | 38 fps | 17.1 ms a frame |
| draw upload | 87 fps | 70 fps | 8.2 ms |
| draw upload, object slots | 102 fps | 79 fps | 7.0 ms |
| draw upload, thread priority | 86 fps | 80 fps | 8.2 ms |

All three together, in a later session with a load of 14 to 31 before each run
(medians of 3 or 4 runs in turns):

| | quiet | busy | the ring's thread, quiet |
|---|---|---|---|
| before | 45 fps | 32 fps | 18.1 ms a frame |
| draw upload | 86 fps | 64 fps | 8.2 ms |
| all three | 106 fps | 87 fps | 6.6 ms |

The gain is the Mac's CPU time. Its GPU with 32 cores was 37 % busy at 45 fps
and 58 % at 106, so a smaller GPU sets the limit earlier.

- A draw natively on KosmicKrisp, with a new root table each time: 0.28 to 0.15
  us of the recording thread at 3,000 draws a frame, 0.43 to 0.14 us at 20,000
  and 0.47 to 0.14 us at 60,000 (medians of 5 runs in turns).
- Memory natively: frames of 60,000 draws hold 91 MB (149 MB before), with three
  command buffers in turn 232 MB (408 MB before). After 6 seconds of small frames
  it is 24 MB, as before. In Aquarium QEMU's GPU memory is the same as before
  (1.1 GB).
- Vulkan CTS 1.4.7.0 on KosmicKrisp, 152,313 cases of descriptors, push
  constants, dynamic buffers and state, secondary command buffers, memory, draws
  and robustness: the same result for every case before and after, no failure.
- A shader reads past the upload only if the count of its dynamic buffers is
  wrong. A driver that fills the rest with 0xaa passed 48,691 of those cases the
  same way, and one that uploads an entry too few failed 791 of 1,135.
- 99.98 % of Aquarium's lookups found their object in the 1024 slots. With 4096 it
  ran at the same frame rate.
- The `t-object-cache-` cases of `Tests/virgl/test-venus-commands.c` and
  `contexts` and `priorities` of `Tests/virgl/test-venus-threads.c` run at every
  runtime build, on MoltenVK, and on KosmicKrisp too when the runtime has it and
  the Mac runs macOS 26 or newer.
- With the VM's window hidden QEMU's main loop has the same priority as the Venus
  threads (37), although its class is higher.
- An app in the VM whose second thread makes a pipeline at nice 10 left QEMU at
  nice 10 before, and leaves it at 0 now.
- Not measured: a Mac with fewer CPU or GPU cores, macOS 26 and a VM window in
  front.
