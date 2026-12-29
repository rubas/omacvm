#!/usr/bin/env python3
"""Offline test of the glide's start in the guest daemon (src/gestures/mac/test.sh):
the daemon's own handle() and Glide on a made-up clock, no VM, no uinput.
Two fingers flick at 500 mm/s and lift, macOS's momentum follows 12 ms later
at 120 Hz: 40 ms into it the page has come 70 % of macOS's way (51 % when the
smoothing starts with GLIDE_TAU), and the whole glide is as long as macOS's.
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


now = 0.0
g.time = types.SimpleNamespace(monotonic=lambda: now)
g.set_mac(1, 15600, 9600)
SPEED = 500 * 7          # macOS points a second for 500 mm/s
STEP = 0.008             # one trackpad frame, one step of macOS's momentum (s)
DECAY = 0.325            # macOS's momentum: speed after t = exp(-t / DECAY)
GAP = 0.012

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


class Pad(g.Touchpad):
    def _write(self, contacts):
        super()._write(contacts)
        if contacts:
            moves.append((now, contacts[0][2] / g.POINT_UNITS))


pad = Pad(types.SimpleNamespace(write=lambda *event: None, syn=lambda: None))
glide = g.Glide(pad)
glide.cal = 1.0
glide.calibrate = lambda: None
while now < LIFT + GAP + t + 0.5:
    now += 0.0021        # the wait of run()'s loop
    pad.flush()
    glide.idle()
    while events and events[0][0] <= now:
        g.handle(events.pop(0)[1].encode().split(), pad, None, glide)


def at(when):
    return [p for m, p in moves if m <= when][-1]


def way(ms):
    """How far the page came in the glide's first `ms`, as a share of macOS's way."""
    return (at(LIFT) - at(LIFT + GAP + ms / 1000)) / (SPEED * DECAY * (1 - math.exp(-ms / 1000 / DECAY)))


check(way(40) > 0.6, f"40 ms into the glide the page is {way(40):.0%} of macOS's way")
check(0.95 < way(2000) < 1.05, f"the whole glide is {way(2000):.0%} of macOS's")
sys.exit(fails and 1)
