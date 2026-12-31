# 0083: The VM's timers on time (the vCPU threads in latency tier 0)

Status: accepted, built (`even-frame-clock`).

## Context

macOS ends the timed wait of an ordinary thread late, so that it can wake
several threads at once. How late depends on the thread's timer latency tier.
A vCPU thread has the default tier, up to a quarter of the wait and 5 ms at
most. While nobody uses the Mac macOS doubles both.

A vCPU that sleeps waits inside `hv_vcpu_run` until its guest's next timer is
due, so every timer of the guest can be that late. Linux's virtio-gpu makes its
vblank with such a timer. It stamps each frame with the time it planned, so
tools in the VM report perfect frames. A study of the frame clock found ticks
11 to 22 ms apart at 60 Hz. Its prototype gave a vCPU thread real time while
it mostly slept and brought them to 16.66 to 16.70 ms.

How late macOS 27.3.1 on an M5 Max (18 cores) ends a wait of one frame, p50,
p99 and worst in ms, with a user at the Mac. With nobody there each row but the
last is about twice as late.

| Thread | 120 Hz | 60 Hz |
|---|---|---|
| a vCPU before (default tier) | 1.4 / 2.1 / 2.1 | 1.4 / 4.2 / 4.2 |
| latency tier 0 | 0.9 / 1.0 / 1.0 | 0.7 / 1.1 / 1.2 |
| QoS user-initiated | 1.3 / 2.1 / 2.1 | 1.9 / 4.2 / 4.2 |
| the clock saver's group (ADR 0073) | 1.8 / 2.1 / 2.1 | 3.1 / 4.2 / 4.2 |
| the clock saver's group, latency tier 0 | 1.0 / 1.0 / 2.3 | 1.0 / 1.1 / 1.2 |
| real time | 0.01 / 0.01 / 0.02 | 0.01 / 0.01 / 0.02 |

## Options

1. Latency tier 0 for every vCPU thread, set once at its start. The priority
   stays, so there is nothing to take back.
2. Real time (0.1 of 0.5 ms) for a vCPU thread while it uses under 40 % of a
   core, taken back above 60 %, looked at every 20 ms. This is the study's
   prototype.
3. The same for 6 vCPUs at most, and only for one that waits right then.
4. A priority above the Mac's ordinary threads, as user-initiated gives it, so
   that builds in the VM stay fast on a busy Mac.

## Decision

Option 1. `qemu-hvf-vcpu-timers.patch` sets `THREAD_LATENCY_QOS_POLICY` to
tier 0 on each vCPU thread before it counts as created.
`OMACVM_VCPU_TIMERS=default` in the environment that starts the app keeps
macOS's own way. qemu.log says `OmacVM: vCPU timers: on time (latency tier 0)`
or `default (why)`, and `omacvm check` shows it as "VM timers".

## Numbers

A VM with 18 vCPUs on 18 cores (M5 Max, macOS 27.3.1, 5040x2676 on a virtual
display, a user simulated with `caffeinate -u`), with eglgears and a silent
sound stream in it. Other jobs used the Mac's CPU and GPU meanwhile, so the
variants took turns in one running VM.

The time between two ticks of the guest's vblank, p1 to p99:

| | 120 Hz | 60 Hz |
|---|---|---|
| before | 6.6 to 10.3 ms | 13.1 to 20.7 ms |
| latency tier 0 | 7.4 to 9.3 ms | 15.7 to 17.7 ms |
| real time (option 2) | 8.3 to 8.4 ms | 16.6 to 16.7 ms |

The time between two frames that reach QEMU, medians over 16 turns of 5 s each
at 120 Hz and 10 at 60 Hz:

| | 120 Hz, before | 120 Hz, tier 0 | 60 Hz, before | 60 Hz, tier 0 |
|---|---|---|---|---|
| mean distance from the display's own spacing | 1.5 ms | 1.1 ms | 2.9 ms | 1.7 ms |
| p10 to p90 | 6.1 to 11.1 ms | 6.8 to 10.2 ms | 12.1 to 21.7 ms | 14.3 to 19.2 ms |
| p99 | 14.7 ms | 13.9 ms | 24.7 ms | 25.6 ms |
| QEMU's power | 267 mW | 255 mW | 146 mW | 144 mW |
| QEMU's wakeups | 5542/s | 5617/s | 3613/s | 3738/s |

Tier 0 was closer to the display's spacing in 9 of 10 pairs at 60 Hz and in 10
of 16 at 120 Hz. The same number of frames came. p99 is the desktop's drawing
and not the tick, so tier 0 does not change it.

With nothing moving on the desktop QEMU took 40 to 71 mW and about 1200 wakeups
a second with tier 0, and 39 to 82 mW and about 1240 without.

The longest a thread of the Mac waited to run in 8 s, with a load in the VM
that works for 60 of every 200 ms on all vCPUs:

| | an app's main thread | its input | an audio thread | a thread of the default class |
|---|---|---|---|---|
| before | 0.07 ms | 0.08 ms | 0.07 ms | 0.9 ms |
| latency tier 0 | 0.04 ms | 0.04 ms | 0.05 ms | 0.7 ms |
| real time (option 2) | 9.9 ms | 18.0 ms | 0.04 ms | 18.0 ms |
| real time for 6 (option 3) | 0.1 ms | 0.5 ms | 0.7 ms | 2.4 ms |

A build of a small Linux kernel on all 18 vCPUs, medians over pairs in turns:

| | before | latency tier 0 | tier 0 was faster |
|---|---|---|---|
| the VM's own kernel, 42 pairs | 12.9 s | 13.2 s | in 20 |
| Linux 7.4 with a test-and-set spinlock, 10 pairs | 23.0 s | 22.8 s | in 5 |

The VM's own kernel sometimes stalls in its queued spinlocks, which wait for
vCPUs that macOS isn't running. Such a build takes over 18 s, and 245 s or more of
CPU time instead of about 165. That happened in 15 of 44 builds with tier 0 and in
10 of 44 before, a gap that chance alone gives one time in three. Two of the 44
pairs are not in the medians, because one or both of their builds were stopped at
60 s.

The second row ran beside more work of others, half of it also with 8 busy
threads on the Mac, so its builds took longer. They used 160 to 220 s of CPU time
in both variants, so none of them stalled.

## Why not real time

- It can stall the Mac. A vCPU that slept a moment ago and starts to work keeps
  real time until the next look. With the load above all 18 held it at once and
  an app's main thread waited 9.9 ms. With 18 vCPUs in a loop and real time
  never taken back it waited 19.5 ms.
- macOS doesn't take it back in time. In xnu's source (macOS 26, 27's isn't
  public) a real-time thread that has used its 0.1 ms goes behind the other
  real-time threads, so sound is safe. It stays above every ordinary thread,
  also the ones that draw and take input. Only after about 1 s without a sleep
  does the kernel take the priority away.
- With 6 at most the Mac stayed smooth in these tests, but the frames that
  reached QEMU were not measurably more even than with tier 0. They come 3 to 6
  ms after the tick, when the desktop has drawn, and that time varies by more
  than the 1 ms that tier 0 allows. It isn't worth a supervisor thread that must
  never be wrong.

## Why not a higher priority

A build on all vCPUs at priority 37 (user-initiated) made threads of the default
class wait up to 129 ms, and 8 to 33 % of their wakes came more than 4 ms late.
QEMU's own Vulkan threads and disk workers are in that class and so is most work
on the Mac. The first table shows that it does nothing for the timers either.

## Consequences

- macOS allows itself 1 ms for a vCPU's timer instead of 5, and 2 ms instead of
  10 while nobody uses the Mac. This holds for all timers of the guest, not only
  for vblank. It is no guarantee. A busy Mac can still be later, and the worst
  wait in the first table was 2.3 ms late.
- The clock saver (ADR 0073) keeps the tier when a vCPU joins its group and
  when it leaves (`test-vcpu-timers.c`).
- macOS wakes the vCPUs a little more often, 2 to 3 % with an animation running.
- Not measured: sleep and wake of the Mac, a Mac with fewer cores, a real 5K
  display, and macOS 26.
