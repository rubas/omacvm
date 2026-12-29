#!/usr/bin/env python3
"""Offline test of the glide's start in the guest daemon (src/gestures/mac/test.sh):
the daemon's own handle() and Glide on a made-up clock, no VM, no uinput.
Two fingers flick at 500 mm/s and lift, macOS's momentum follows 12 ms later
at 120 Hz: the page is back at 80 % of macOS's own speed 50 ms after the lift
(67 ms with the smoothing's full time constant from the start), slows down
less on the way there, and the glide still carries macOS's distance.
"""
import importlib.machinery
import importlib.util
import math
import os
import sys
import types


class _Codes:
    def __getattr__(self, name):
        return 0


evdev = types.ModuleType("evdev")
evdev.AbsInfo = object
evdev.UInput = object
evdev.ecodes = _Codes()
sys.modules["evdev"] = evdev
os.environ["OMACVM_FEATURE_scroll_momentum"] = "on"
DAEMON = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "omacvm-gestures")
loader = importlib.machinery.SourceFileLoader("omacvm_gestures_daemon", DAEMON)
spec = importlib.util.spec_from_loader(loader.name, loader)
g = importlib.util.module_from_spec(spec)
loader.exec_module(g)

fails = 0


def check(ok, what):
    global fails
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    fails += 0 if ok else 1


now = [100.0]
g.time = types.SimpleNamespace(monotonic=lambda: now[0])
g.set_mac(1, 15600, 9600)
SPEED = 500 * 7          # macOS points a second for 500 mm/s
STEP = 0.008             # one trackpad frame, one step of macOS's momentum (s)
DECAY = 0.325            # macOS's momentum: speed after t = exp(-t / DECAY)
GAP = 0.012
FRAME = 1 / 120

events = []              # (time, line), as the Mac's helper sends them
y = 80.0
for i in range(10):
    if i:
        events.append((i * STEP, f"A 0 {-SPEED * STEP:.2f}"))
    events.append((i * STEP, f"F 2 1 0.42 {y / 96:.5f} 0.5 2 0.57 {y / 96:.5f} 0.5"))
    y -= 500 * STEP
LIFT = 10 * STEP
events.append((LIFT, "F 0"))
t = 0.0
while math.exp(-t / DECAY) > 0.01:
    left = SPEED * DECAY * (math.exp(-t / DECAY) - math.exp(-(t + STEP) / DECAY))
    events.append((LIFT + GAP + t, f"W 0 {-left:.2f}"))
    t += STEP

moves = []               # (time, y of the virtual fingers in macOS points)
pad = types.SimpleNamespace(frame=lambda c: c and moves.append((now[0] - 100, c[0][2] / g.POINT_UNITS)))
glide = g.Glide(pad)
glide.cal = 1.0
glide.calibrate = lambda: None
while now[0] - 100 < LIFT + GAP + t + 0.5:
    now[0] += 0.0021     # the wait of run()'s loop
    glide.idle()
    while events and events[0][0] <= now[0] - 100:
        g.handle(events.pop(0)[1].encode().split(), pad, None, glide)


def at(when):
    return [p for m, p in moves if m <= when][-1]


# Speed of the page over the 2 frames that end at each time, as a share of macOS's.
share = [(at(LIFT + n * FRAME - 2 * FRAME) - at(LIFT + n * FRAME)) / (2 * FRAME) / SPEED
         / math.exp(-max(0, (n - 1) * FRAME - GAP) / DECAY) for n in range(2, 30)]
print("page's speed after the lift, % of macOS's: " + " ".join(f"{100 * s:.0f}" for s in share[:12]))
rise = next(n for n, s in enumerate(share, 2) if s >= 0.8) * FRAME * 1000
check(rise < 55, f"80 % of macOS's speed {rise:.0f} ms after the lift")
check(min(share) > 0.4, f"the page keeps {100 * min(share):.0f} % of macOS's speed in between")
far = (at(LIFT) - moves[-1][1]) / (SPEED * DECAY)
check(0.95 <= far <= 1.05, f"the glide carries {100 * far:.0f} % of macOS's distance")
sys.exit(fails and 1)
