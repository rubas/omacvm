// The connection to the Mac helper, and the thread that reads and decodes.
#pragma once
#include <libavutil/frame.h>
#include <stdbool.h>
#include <stddef.h>
#include "wire.h"

struct picture {
    AVFrame *frame; // AV_PIX_FMT_DRM_PRIME from the GPU, or planes in memory
    struct frame_head head;
    uint64_t arrived, decoded; // ns, CLOCK_MONOTONIC
};

// What the reading thread hands to the window. `event` becomes readable.
struct link_events {
    struct hello hello;
    char *title, *clipboard, *bye;
    char *note; // the newest line that the command wrote to stderr
    struct picture picture; // the newest; older ones are gone
    void *image; // a screenshot as a PNG
    size_t image_length;
    bool has_hello, has_picture;
    bool closed; // the command ended, with this status
    int status;
    unsigned frames, bytes; // since the last call
};

uint64_t clock_ns(void);
int link_start(char **command); // returns the fd to poll
void link_again(void); // starts the command again after it ended
void link_drop(void); // ends the command
void link_finish(void); // the same, once it has sent the rest
uint64_t link_heard(void); // when the Mac last sent something
void link_take(struct link_events *events);
void link_send(enum from_guest type, const void *body, size_t length);
void link_ping(void);
// This Mac's clock minus ours in ns, and the fastest round trip; false before the first answer.
bool link_clock(int64_t *offset, uint64_t *round_trip);
bool link_hardware(void);
