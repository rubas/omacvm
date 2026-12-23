#define _GNU_SOURCE
#include "link.h"
#include <errno.h>
#include <fcntl.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/prctl.h>
#include <time.h>
#include <unistd.h>

static int in_fd, out_fd, event_fd;
static pthread_mutex_t out_lock = PTHREAD_MUTEX_INITIALIZER, lock = PTHREAD_MUTEX_INITIALIZER;
static struct link_events pending;
static int64_t clock_offset;
static uint64_t best_round_trip;
static AVCodecContext *decoder;
static bool hardware;

uint64_t clock_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static void *must(void *p) {
    if (!p) { fputs("omacvm-mac-window: out of memory\n", stderr); exit(1); }
    return p;
}

static void wake(void) {
    uint64_t one = 1;
    if (write(event_fd, &one, sizeof one) < 0) return;
}

void link_send(enum from_guest type, const void *body, size_t length) {
    struct wire_head head = { type, (uint32_t)length };
    char small[256];
    pthread_mutex_lock(&out_lock);
    const char *parts[2] = { (const char *)&head, body };
    size_t sizes[2] = { sizeof head, length };
    if (length + sizeof head <= sizeof small) { // one write, so one packet
        memcpy(small, &head, sizeof head);
        if (length) memcpy(small + sizeof head, body, length);
        parts[0] = small;
        sizes[0] = sizeof head + length;
        sizes[1] = 0;
    }
    for (int i = 0; i < 2; i++)
        for (size_t at = 0; at < sizes[i];) {
            ssize_t n = write(out_fd, parts[i] + at, sizes[i] - at);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break; // the reading thread sees the end of the stream
            at += (size_t)n;
        }
    pthread_mutex_unlock(&out_lock);
}

void link_ping(void) {
    uint64_t t = clock_ns();
    link_send(M_PING, &t, sizeof t);
}

bool link_clock(int64_t *offset, uint64_t *round_trip) {
    pthread_mutex_lock(&lock);
    *offset = clock_offset;
    *round_trip = best_round_trip;
    pthread_mutex_unlock(&lock);
    return *round_trip != 0;
}

bool link_hardware(void) { return hardware; }

void link_take(struct link_events *events) {
    uint64_t n;
    if (read(event_fd, &n, sizeof n) < 0) n = 0;
    pthread_mutex_lock(&lock);
    *events = pending;
    bool closed = pending.closed;
    memset(&pending, 0, sizeof pending);
    pending.closed = closed;
    pthread_mutex_unlock(&lock);
}

static bool read_all(void *to, size_t length) {
    for (size_t at = 0; at < length;) {
        ssize_t n = read(in_fd, (char *)to + at, length - at);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        at += (size_t)n;
    }
    return true;
}

static enum AVPixelFormat pick_vaapi(AVCodecContext *c, const enum AVPixelFormat *formats) {
    (void)c;
    for (const enum AVPixelFormat *f = formats; *f != AV_PIX_FMT_NONE; f++)
        if (*f == AV_PIX_FMT_VAAPI) return *f;
    return formats[0];
}

static bool open_decoder(void) {
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_HEVC);
    if (!codec) return false;
    decoder = must(avcodec_alloc_context3(codec));
    decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
    AVBufferRef *device = NULL;
    if (!getenv("MAC_WINDOW_SOFTWARE") && av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VAAPI, NULL, NULL, 0) == 0) {
        decoder->hw_device_ctx = device;
        decoder->get_format = pick_vaapi;
        decoder->extra_hw_frames = 8; // the window holds the last few
        hardware = true;
    } else {
        // Threads per frame would hold back a frame each.
        decoder->thread_type = FF_THREAD_SLICE;
        decoder->thread_count = 0;
    }
    return avcodec_open2(decoder, codec, NULL) == 0;
}

static void frame_arrived(const uint8_t *body, uint32_t length) {
    struct picture picture = { .arrived = clock_ns(), .bytes = length };
    memcpy(&picture.head, body, sizeof picture.head);
    AVPacket *packet = must(av_packet_alloc());
    uint32_t size = length - (uint32_t)sizeof picture.head;
    if (av_new_packet(packet, (int)size) < 0) exit(1);
    memcpy(packet->data, body + sizeof picture.head, size);
    int status = avcodec_send_packet(decoder, packet);
    av_packet_free(&packet);
    AVFrame *frame = must(av_frame_alloc());
    if (status == 0) status = avcodec_receive_frame(decoder, frame);
    if (status == 0 && frame->format == AV_PIX_FMT_VAAPI) {
        AVFrame *mapped = must(av_frame_alloc());
        mapped->format = AV_PIX_FMT_DRM_PRIME;
        // This also waits until the picture is ready.
        status = av_hwframe_map(mapped, frame, AV_HWFRAME_MAP_READ | AV_HWFRAME_MAP_DIRECT);
        av_frame_free(&frame);
        frame = mapped;
    }
    if (status != 0) {
        fprintf(stderr, "omacvm-mac-window: could not decode a frame: %s\n", av_err2str(status));
        av_frame_free(&frame);
        link_send(M_ACK, &picture.head.sequence, 4);
        link_send(M_REFRESH, NULL, 0);
        return;
    }
    picture.frame = frame;
    picture.decoded = clock_ns();
    pthread_mutex_lock(&lock);
    if (pending.has_picture) {
        // The newer picture stands for both, also in what it says about them.
        picture.head.changed |= pending.picture.head.changed;
        av_frame_free(&pending.picture.frame);
    }
    pending.picture = picture;
    pending.has_picture = true;
    pending.frames++;
    pending.bytes += length;
    pthread_mutex_unlock(&lock);
}

static char *text(const uint8_t *body, uint32_t length) {
    char *copy = must(malloc((size_t)length + 1));
    memcpy(copy, body, length);
    copy[length] = 0;
    return copy;
}

static void swap(char **slot, char *value) {
    pthread_mutex_lock(&lock);
    free(*slot);
    *slot = value;
    pthread_mutex_unlock(&lock);
}

static void *reader(void *unused) {
    (void)unused;
    uint8_t *body = NULL;
    size_t room = 0;
    struct wire_head head;
    while (read_all(&head, sizeof head) && head.length <= LONGEST_MESSAGE) {
        if (head.length > room) body = must(realloc(body, room = head.length));
        if (!read_all(body, head.length)) break;
        switch (head.type) {
        case G_HELLO:
            if (head.length < sizeof(struct hello)) break;
            pthread_mutex_lock(&lock);
            memcpy(&pending.hello, body, sizeof pending.hello);
            pending.has_hello = true;
            pthread_mutex_unlock(&lock);
            swap(&pending.title, text(body + sizeof(struct hello), head.length - (uint32_t)sizeof(struct hello)));
            break;
        case G_FRAME: if (head.length > sizeof(struct frame_head)) frame_arrived(body, head.length); break;
        case G_TITLE: swap(&pending.title, text(body, head.length)); break;
        case G_CLIPBOARD: swap(&pending.clipboard, text(body, head.length)); break;
        case G_BYE: swap(&pending.bye, text(body, head.length)); break;
        case G_PONG:
            if (head.length == 16) {
                uint64_t sent, theirs, t = clock_ns();
                memcpy(&sent, body, 8);
                memcpy(&theirs, body + 8, 8);
                pthread_mutex_lock(&lock);
                if (!best_round_trip || t - sent < best_round_trip) {
                    best_round_trip = t - sent;
                    clock_offset = (int64_t)theirs - (int64_t)(sent + (t - sent) / 2);
                }
                pthread_mutex_unlock(&lock);
            }
            continue;
        }
        wake();
    }
    pthread_mutex_lock(&lock);
    pending.closed = true;
    pthread_mutex_unlock(&lock);
    wake();
    return NULL;
}

int link_start(char **command) {
    int to[2], from[2];
    if (pipe2(to, O_CLOEXEC) || pipe2(from, O_CLOEXEC)) return -1;
    pid_t child = fork();
    if (child < 0) return -1;
    if (child == 0) {
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        dup2(to[0], 0);
        dup2(from[1], 1);
        execvp(command[0], command);
        perror(command[0]);
        _exit(127);
    }
    close(to[0]);
    close(from[1]);
    out_fd = to[1];
    in_fd = from[0];
    fcntl(in_fd, F_SETPIPE_SZ, 1 << 20);
    signal(SIGPIPE, SIG_IGN);
    event_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (!open_decoder()) { fputs("omacvm-mac-window: no HEVC decoder\n", stderr); return -1; }
    pthread_t thread;
    if (pthread_create(&thread, NULL, reader, NULL)) return -1;
    return event_fd;
}
