// The stream between the window in the VM and the helper on the Mac; the same
// list as in mac/Wire.swift, which describes each payload.
#pragma once
#include <stdint.h>

enum to_guest { G_HELLO = 1, G_FRAME, G_CLIPBOARD, G_PONG, G_BYE, G_IMAGE };
enum from_guest {
    M_SIZE = 1, M_ACK, M_TOUCH, M_BUTTON, M_MOTION, M_SCROLL, M_KEY, M_MODIFIERS,
    M_TEXT, M_CLIPBOARD, M_PING, M_REFRESH, M_ACTION,
};
enum { MOD_SHIFT = 1, MOD_CTRL = 2, MOD_ALT = 4, MOD_CMD = 8 };

#define LONGEST_MESSAGE (64u << 20)

struct wire_head { uint32_t type, length; };

struct hello { // the title follows
    uint32_t width, height; // pixels of the source
    float scale, corner; // pixels per point; the corners' radius as a part of the width
    uint32_t touch;
    uint32_t turn; // quarter turns to the right that the window shows it with
} __attribute__((packed));

struct frame_head { // the HEVC access unit follows
    uint32_t sequence, stamp;
    uint64_t captured, sent;
    uint32_t width, height; // of the picture, at the top left of the decoded frame
    uint32_t key, changed;
} __attribute__((packed));

// The pixels that the picture gets, the window around it, and 120 times its scale.
struct size_msg { uint32_t width, height, window_width, window_height, scale; } __attribute__((packed));
struct touch_msg { uint32_t stamp; float x, y; uint8_t phase, fingers; float x2, y2; } __attribute__((packed));
struct button_msg { uint32_t stamp; float x, y; uint8_t button, down; } __attribute__((packed));
struct motion_msg { uint32_t stamp; float x, y; } __attribute__((packed));
struct scroll_msg { uint32_t stamp; float x, y, dx, dy; uint8_t phase; } __attribute__((packed));
struct key_msg { uint32_t stamp, usage; uint8_t mods, down; } __attribute__((packed));
