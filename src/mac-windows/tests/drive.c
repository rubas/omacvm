// drive: a pointer for tests, from a script on stdin. It is a virtual pointer of
// the compositor, so clicks and scrolls take the way of a real one.
//
//   move X Y            to a point of the output, in logical pixels
//   glide X Y MS        there in that time, at 120 steps a second
//   down | up | tap     the left button
//   right               a click of the right button
//   scroll DX DY MS     two fingers on a trackpad, over that time
//   wheel N             N notches down, or up when negative
//   sleep MS
//   done                prints "done", for a script that waits
#include <linux/input-event-codes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"

static struct wl_seat *seat;
static struct zwlr_virtual_pointer_manager_v1 *manager;
static struct zwlr_virtual_pointer_v1 *pointer;
static struct wl_display *display;
static double x, y;

static void global(void *d, struct wl_registry *r, uint32_t name, const char *i, uint32_t v) {
    (void)d; (void)v;
    if (!strcmp(i, wl_seat_interface.name)) seat = wl_registry_bind(r, name, &wl_seat_interface, 1);
    if (!strcmp(i, zwlr_virtual_pointer_manager_v1_interface.name)) manager = wl_registry_bind(r, name, &zwlr_virtual_pointer_manager_v1_interface, 1);
}
static void gone(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener listener = { global, gone };

static uint32_t ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint32_t)(t.tv_sec * 1000 + t.tv_nsec / 1000000);
}
static void send(void) { zwlr_virtual_pointer_v1_frame(pointer); wl_display_roundtrip(display); }
static void to(double nx, double ny) {
    zwlr_virtual_pointer_v1_motion(pointer, ms(), wl_fixed_from_double(nx - x), wl_fixed_from_double(ny - y));
    x = nx; y = ny;
    send();
}
static void axis(uint32_t which, double by) {
    zwlr_virtual_pointer_v1_axis(pointer, ms(), which, wl_fixed_from_double(by));
    zwlr_virtual_pointer_v1_axis_source(pointer, WL_POINTER_AXIS_SOURCE_FINGER);
}
static void button(uint32_t which, int down) { zwlr_virtual_pointer_v1_button(pointer, ms(), which, (uint32_t)down); send(); }

int main(void) {
    display = wl_display_connect(NULL);
    if (!display) return 1;
    wl_registry_add_listener(wl_display_get_registry(display), &listener, NULL);
    wl_display_roundtrip(display);
    if (!manager) { fputs("drive: the compositor has no virtual pointer\n", stderr); return 1; }
    pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(manager, seat);
    // Relative moves from the corner, as an absolute one spans all outputs.
    zwlr_virtual_pointer_v1_motion(pointer, ms(), wl_fixed_from_int(-20000), wl_fixed_from_int(-20000));
    send();
    usleep(100000); // for clients that had no pointer until now
    char line[256];
    while (fgets(line, sizeof line, stdin)) {
        double a = 0, b = 0, c = 0;
        char verb[32] = "";
        sscanf(line, "%31s %lf %lf %lf", verb, &a, &b, &c);
        if (!strcmp(verb, "move")) to(a, b);
        else if (!strcmp(verb, "glide")) {
            int n = (int)(c * 0.12) + 1;
            double fx = x, fy = y;
            for (int i = 1; i <= n; i++) {
                double p = (double)i / n;
                p = p * p * (3 - 2 * p);
                to(fx + (a - fx) * p, fy + (b - fy) * p);
                usleep(8333);
            }
        } else if (!strcmp(verb, "down")) button(BTN_LEFT, 1);
        else if (!strcmp(verb, "up")) button(BTN_LEFT, 0);
        else if (!strcmp(verb, "tap")) { button(BTN_LEFT, 1); usleep(60000); button(BTN_LEFT, 0); }
        else if (!strcmp(verb, "right")) { button(BTN_RIGHT, 1); usleep(60000); button(BTN_RIGHT, 0); }
        else if (!strcmp(verb, "scroll")) {
            int n = (int)(c * 0.12) + 1;
            for (int i = 0; i < n; i++) {
                // The source comes last, as Hyprland forgets it with each new axis.
                if (a != 0) axis(WL_POINTER_AXIS_HORIZONTAL_SCROLL, a / n);
                if (b != 0) axis(WL_POINTER_AXIS_VERTICAL_SCROLL, b / n);
                send();
                usleep(8333);
            }
            zwlr_virtual_pointer_v1_axis_stop(pointer, ms(), a != 0 ? WL_POINTER_AXIS_HORIZONTAL_SCROLL : WL_POINTER_AXIS_VERTICAL_SCROLL);
            zwlr_virtual_pointer_v1_axis_source(pointer, WL_POINTER_AXIS_SOURCE_FINGER);
            send();
        } else if (!strcmp(verb, "wheel")) {
            for (int i = 0; i < abs((int)a); i++) {
                zwlr_virtual_pointer_v1_axis_source(pointer, WL_POINTER_AXIS_SOURCE_WHEEL);
                zwlr_virtual_pointer_v1_axis_discrete(pointer, ms(), WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_int(a > 0 ? 15 : -15), a > 0 ? 1 : -1);
                send();
                usleep(90000);
            }
        } else if (!strcmp(verb, "sleep")) usleep((useconds_t)(a * 1000));
        else if (!strcmp(verb, "done")) { puts("done"); fflush(stdout); }
    }
    wl_display_roundtrip(display);
    return 0;
}
