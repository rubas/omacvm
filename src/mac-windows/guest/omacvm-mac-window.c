// omacvm-mac-window: a simulator or an app of a Mac as a window of this desktop
// (feature mac-windows). omacvm-mac starts it.
//
//   omacvm-mac-window [--title TITLE] [--shape WIDTHxHEIGHT@SCALE] [--corner PART]
//                     [--touch 0|1] [--mac NAME] SCRIPT ARGUMENT...
//
//   --touch 0  an app, which gets the pointer, both buttons and every shortcut. It
//              has the whole window, in the window's own size.
//
//   SCRIPT --connect ARGUMENT...  connects its stdin and stdout to the helper on
//                                 the Mac. Exit status 255 is a lost connection,
//                                 and the window tries again.
//   SCRIPT --menu TITLE           lets the person pick an action, and prints it
//   SCRIPT --save TITLE           keeps the screenshot on its stdin
//   SCRIPT --failed TEXT          says why the window could not open
//
// The window opens at once and says what happens until the first picture.
//
// Set MAC_WINDOW_STATS=FILE for one line of numbers a second, and
// MAC_WINDOW_PROBE=N to tap the middle N times and time each answer.
#define _GNU_SOURCE
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <errno.h>
#include <fcntl.h>
#include <libavutil/hwcontext_drm.h>
#include <linux/input-event-codes.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/timerfd.h>
#include <sys/wait.h>
#include <unistd.h>
#include <wayland-client.h>
#include <wayland-cursor.h>
#include <wayland-egl.h>
#include <xkbcommon/xkbcommon-compose.h>
#include <xkbcommon/xkbcommon.h>
#include "fractional-scale-v1-client-protocol.h"
#include "keys.h"
#include "label.h"
#include "link.h"
#include "pointer-gestures-unstable-v1-client-protocol.h"
#include "presentation-time-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#define TEXT_TYPE "text/plain;charset=utf-8"
#define MARGIN 10 // around a phone, in logical pixels
#define EDGE 3 // of that, the phone's own edge, which a dark screen needs on a dark desktop
#define WHEEL_STEP 0.1f // of the picture, for one notch
#define SETTLE_NS 120000000u // a new size has to last this long before the Mac hears of it
#define LIMIT_NS 500000000u // a floating window has the size that it was limited to long before
#define SILENCE_NS 4000000000u // the Mac answers a ping every second
#define RETRY_NS 2000000000u
#define PATIENCE_NS 180000000000u // a busy Mac takes a minute or two to start a simulator
#define SPIN_NS 30000000u

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct wl_data_device_manager *data_manager;
static struct wl_data_device *data_device;
static struct xdg_wm_base *shell;
static struct wp_viewporter *viewporter;
static struct wp_fractional_scale_manager_v1 *scales;
static struct wp_presentation *presentation;
static struct zwp_pointer_gestures_v1 *gestures;
static struct zxdg_decoration_manager_v1 *decorations;

static struct wl_surface *surface;
static struct xdg_toplevel *toplevel;
static struct wp_viewport *viewport;
static struct wl_egl_window *egl_window;
static EGLDisplay egl;
static EGLContext context;
static EGLSurface egl_surface;
static bool see_through;

static int width = 1000, height = 750; // logical
static uint32_t scale120 = 120;
static bool configured, stale = true, closing, asked_to_close;
static uint64_t resized_at;
static bool refit; // the desktop gave it another size, maybe not of the phone's shape
static struct size_msg told;

// Until the Mac tells, so that the window opens in the right shape.
static struct hello source = { .width = 1206, .height = 2622, .scale = 3, .corner = 0.14f, .touch = 1 };
static bool connected;
static struct picture shown, before;

// Anything but LIVE has a message over the last picture.
static enum { OPENING, LIVE, LOST, ENDED } phase;
static char message[512];
static uint64_t retry_at, asked_at; // when it connects again, and when it last did

static const char *title = "Simulator", *mac = "the Mac";
static char **script; // and its arguments for --connect
static uint64_t t_start;

// Starts the script, for something that has nothing to do with the stream.
static void start_script(const char *what, const char *about, int in, int out) {
    pid_t pid = fork();
    if (pid) { if (pid > 0) waitpid(pid, NULL, 0); return; }
    // Twice, so that nobody has to wait for it.
    if (fork()) _exit(0);
    if (in >= 0) dup2(in, 0);
    if (out >= 0) dup2(out, 1);
    execlp(script[0], script[0], what, about, NULL);
    _exit(127);
}

static void die(const char *what) {
    fprintf(stderr, "omacvm-mac-window: %s\n", what);
    if (script) start_script("--failed", what, -1, -1);
    exit(1);
}

static void say(const char *format, ...) {
    va_list values;
    va_start(values, format);
    vsnprintf(message, sizeof message, format, values);
    va_end(values);
    stale = true;
}

// ---------------------------------------------------------------- numbers

static FILE *stats;
static unsigned stat_frames, stat_bytes, stat_shown;
static double latencies[256]; // picture taken on the Mac to shown here, ms
static double commits[256]; // to the picture's way to the compositor
static double decodes[256];
static unsigned latency_count, decode_count;

static int by_value(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double at_part(double *values, unsigned n, double part) {
    if (!n) return 0;
    qsort(values, n, sizeof *values, by_value);
    return values[(unsigned)(part * (n - 1))];
}

static void print_stats(void) {
    if (!stats) return;
    int64_t offset;
    uint64_t round_trip;
    link_clock(&offset, &round_trip);
    fprintf(stats, "t=%.1f frames=%u shown=%u mbit=%.2f latency_p50=%.1f latency_p95=%.1f commit_p50=%.1f decode_p50=%.1f rtt=%.2f hw=%d size=%ux%u\n",
            (double)(clock_ns() - t_start) / 1e9, stat_frames, stat_shown, stat_bytes * 8 / 1e6,
            at_part(latencies, latency_count, 0.5), at_part(latencies, latency_count, 0.95),
            at_part(commits, latency_count, 0.5), at_part(decodes, decode_count, 0.5),
            (double)round_trip / 1e6, link_hardware(), shown.head.width, shown.head.height);
    fflush(stats);
    stat_frames = stat_bytes = stat_shown = latency_count = decode_count = 0;
}

struct feedback { uint64_t captured, arrived, decoded, committed, probe_sent; };

static int probes_left, probes_done;
static uint64_t probe_sent, probe_next;
static uint8_t probe_colour[4];

static void presented(void *data, struct wp_presentation_feedback *f, uint32_t sec_hi, uint32_t sec_lo, uint32_t nsec,
                      uint32_t refresh, uint32_t seq_hi, uint32_t seq_lo, uint32_t flags) {
    (void)refresh; (void)seq_hi; (void)seq_lo; (void)flags;
    struct feedback *fb = data;
    uint64_t t = (((uint64_t)sec_hi << 32) + sec_lo) * 1000000000u + nsec;
    int64_t offset;
    uint64_t round_trip;
    if (fb->captured && link_clock(&offset, &round_trip) && latency_count < 256) {
        double captured = (double)fb->captured - (double)offset;
        commits[latency_count] = ((double)fb->committed - captured) / 1e6;
        latencies[latency_count++] = ((double)t - captured) / 1e6;
    }
    stat_shown++;
    if (fb->probe_sent && stats) {
        double captured = link_clock(&offset, &round_trip) ? ((double)fb->captured - (double)offset - (double)fb->probe_sent) / 1e6 : 0;
        fprintf(stats, "probe=%d total=%.1f captured=%.1f arrived=%.1f decoded=%.1f committed=%.1f\n", probes_done, (double)(t - fb->probe_sent) / 1e6,
                captured, (double)(fb->arrived - fb->probe_sent) / 1e6, (double)(fb->decoded - fb->probe_sent) / 1e6, (double)(fb->committed - fb->probe_sent) / 1e6);
        fflush(stats);
    }
    free(fb);
    wp_presentation_feedback_destroy(f);
}
static void presented_not(void *data, struct wp_presentation_feedback *f) { free(data); wp_presentation_feedback_destroy(f); }
static void presented_on(void *data, struct wp_presentation_feedback *f, struct wl_output *o) { (void)data; (void)f; (void)o; }
static const struct wp_presentation_feedback_listener feedback_listener = { presented_on, presented, presented_not };

// ---------------------------------------------------------------- drawing

static GLuint program, textures[3], words;
static EGLImageKHR images[3];
static PFNEGLCREATEIMAGEKHRPROC create_image;
static PFNEGLDESTROYIMAGEKHRPROC destroy_image;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC image_to_texture;
static GLint u_rect, u_view, u_kind, u_corner, u_part, u_last, u_turn, u_dim, u_time, u_grey;
enum { EMPTY, NV12, PLANES, WORDS, SPINNER }; // u_kind

static const char *vertex_source =
    "attribute vec2 at; varying vec2 uv; uniform vec4 rect; uniform vec2 view;"
    "void main() { uv = at; vec2 p = (rect.xy + at * rect.zw) / view * 2.0 - 1.0; gl_Position = vec4(p.x, -p.y, 0.0, 1.0); }";
static const char *fragment_source =
    "precision highp float; varying vec2 uv; uniform vec4 rect; uniform int kind, turn; uniform float corner, dim, time, grey; uniform vec2 part, last;"
    "uniform sampler2D plane0, plane1, plane2, words;"
    "void main() {"
    "  if (kind == 3) { gl_FragColor = texture2D(words, uv).bgra; return; }"
    "  if (kind == 4) {"
    "    vec2 p = uv * 2.0 - 1.0;"
    "    float ring = clamp((0.12 - abs(length(p) - 0.86)) * rect.z * 0.5, 0.0, 1.0);"
    "    float tail = fract(atan(p.y, p.x) / 6.2831853 - time);"
    "    gl_FragColor = vec4(ring * tail * tail * 0.92); return;"
    "  }"
    "  vec3 rgb = vec3(grey);"
    "  if (kind > 0) {"
    "    vec2 to = turn == 0 ? uv : turn == 1 ? vec2(uv.y, 1.0 - uv.x) : turn == 2 ? 1.0 - uv : vec2(1.0 - uv.y, uv.x);"
    "    vec2 at = min(to * part, last);"
    "    float y = (texture2D(plane0, at).r - 0.0627451) * 1.1643836;"
    "    vec2 c = kind == 1 ? texture2D(plane1, at).rg : vec2(texture2D(plane1, at).r, texture2D(plane2, at).r);"
    "    c -= 0.5019608;"
    "    rgb = clamp(vec3(y + 1.7927411 * c.y, y - 0.2132486 * c.x - 0.5329093 * c.y, y + 2.1124018 * c.x), 0.0, 1.0);"
    "  }"
    // Apple's corners are flatter than a circle.
    "  vec2 q = abs(uv * rect.zw - rect.zw * 0.5) - rect.zw * 0.5 + corner;"
    "  float d = pow(pow(max(q.x, 0.0), 2.4) + pow(max(q.y, 0.0), 2.4), 1.0 / 2.4) - corner;"
    "  float a = corner > 0.0 ? clamp(0.5 - d, 0.0, 1.0) : 1.0;"
    "  gl_FragColor = vec4(rgb * dim * a, a);"
    "}";

static GLuint shader(GLenum kind, const char *code) {
    GLuint s = glCreateShader(kind);
    glShaderSource(s, 1, &code, NULL);
    glCompileShader(s);
    GLint ok;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(s, sizeof log, NULL, log);
        die(log);
    }
    return s;
}

static void start_gl(void) {
    egl = eglGetPlatformDisplay(EGL_PLATFORM_WAYLAND_KHR, display, NULL);
    if (!eglInitialize(egl, NULL, NULL)) die("no EGL");
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLConfig config;
    EGLint n = 0;
    for (int alpha = 8; alpha >= 0 && !n; alpha -= 8) {
        const EGLint want[] = { EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
                                EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, alpha, EGL_NONE };
        eglChooseConfig(egl, want, &config, 1, &n);
        see_through = alpha != 0;
    }
    if (!n) die("no EGL config");
    const EGLint version[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
    context = eglCreateContext(egl, config, EGL_NO_CONTEXT, version);
    egl_window = wl_egl_window_create(surface, width, height);
    egl_surface = eglCreatePlatformWindowSurface(egl, config, egl_window, NULL);
    if (!eglMakeCurrent(egl, egl_surface, egl_surface, context)) die("no EGL surface");
    // The compositor shows the newest picture at its next refresh by itself.
    eglSwapInterval(egl, 0);
    create_image = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    destroy_image = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    image_to_texture = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");

    program = glCreateProgram();
    glAttachShader(program, shader(GL_VERTEX_SHADER, vertex_source));
    glAttachShader(program, shader(GL_FRAGMENT_SHADER, fragment_source));
    glBindAttribLocation(program, 0, "at");
    glLinkProgram(program);
    glUseProgram(program);
    u_rect = glGetUniformLocation(program, "rect");
    u_view = glGetUniformLocation(program, "view");
    u_kind = glGetUniformLocation(program, "kind");
    u_corner = glGetUniformLocation(program, "corner");
    u_part = glGetUniformLocation(program, "part"); // of the frame, that the picture takes
    u_last = glGetUniformLocation(program, "last"); // the middle of its last chroma sample
    u_turn = glGetUniformLocation(program, "turn");
    u_dim = glGetUniformLocation(program, "dim");
    u_time = glGetUniformLocation(program, "time");
    u_grey = glGetUniformLocation(program, "grey"); // of an EMPTY
    const char *names[4] = { "plane0", "plane1", "plane2", "words" };
    glGenTextures(3, textures);
    glGenTextures(1, &words);
    for (int i = 0; i < 4; i++) {
        glUniform1i(glGetUniformLocation(program, names[i]), i);
        glActiveTexture(GL_TEXTURE0 + (GLenum)i);
        glBindTexture(GL_TEXTURE_2D, i < 3 ? textures[i] : words);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    }
    static const GLfloat square[] = { 0, 0, 1, 0, 0, 1, 1, 1 };
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, square);
    glEnableVertexAttribArray(0);
}

static int buffer_size(int logical) { return (int)((uint32_t)logical * scale120 + 60) / 120; }

// Where the picture goes, in buffer pixels: as large as fits, and never larger
// than it is, as that would blur it. An app's stays at the top left until it
// comes in the window's new size.
static void picture_rect(float r[4]) {
    float w = (float)buffer_size(width), h = (float)buffer_size(height);
    if (!source.touch && !shown.frame) {
        r[0] = r[1] = 0;
        r[2] = w;
        r[3] = h;
        return;
    }
    float margin = source.touch ? (float)buffer_size(MARGIN) : 0;
    bool lying = source.turn & 1;
    float pw = (float)(lying ? source.height : source.width), ph = (float)(lying ? source.width : source.height);
    float fit = fminf(1, fminf((w - 2 * margin) / pw, (h - 2 * margin) / ph));
    r[2] = roundf(pw * fit);
    r[3] = roundf(ph * fit);
    r[0] = source.touch ? floorf((w - r[2]) / 2) : 0;
    r[1] = source.touch ? floorf((h - r[3]) / 2) : 0;
}

static void import_drm(const AVFrame *f) {
    const AVDRMFrameDescriptor *d = (const AVDRMFrameDescriptor *)f->data[0];
    // Two layers are NV12, three are I420, as the driver likes.
    for (int i = 0; i < 3 && i < d->nb_layers; i++) {
        const AVDRMPlaneDescriptor *p = &d->layers[i].planes[0];
        const AVDRMObjectDescriptor *o = &d->objects[p->object_index];
        EGLint a[32];
        int n = 0;
        a[n++] = EGL_WIDTH; a[n++] = i ? f->width / 2 : f->width;
        a[n++] = EGL_HEIGHT; a[n++] = i ? f->height / 2 : f->height;
        a[n++] = EGL_LINUX_DRM_FOURCC_EXT; a[n++] = (EGLint)d->layers[i].format;
        a[n++] = EGL_DMA_BUF_PLANE0_FD_EXT; a[n++] = o->fd;
        a[n++] = EGL_DMA_BUF_PLANE0_OFFSET_EXT; a[n++] = (EGLint)p->offset;
        a[n++] = EGL_DMA_BUF_PLANE0_PITCH_EXT; a[n++] = (EGLint)p->pitch;
        if (o->format_modifier != 0x00ffffffffffffffull) {
            a[n++] = EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT; a[n++] = (EGLint)(o->format_modifier & 0xffffffff);
            a[n++] = EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT; a[n++] = (EGLint)(o->format_modifier >> 32);
        }
        a[n] = EGL_NONE;
        EGLImageKHR image = create_image(egl, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, a);
        if (image == EGL_NO_IMAGE_KHR) die("the GPU does not take the decoder's pictures; MAC_WINDOW_SOFTWARE=1 decodes on the CPU");
        glActiveTexture(GL_TEXTURE0 + (GLenum)i);
        image_to_texture(GL_TEXTURE_2D, image);
        if (images[i]) destroy_image(egl, images[i]);
        images[i] = image;
    }
}

static void upload(const AVFrame *f) {
    static int have_width, have_height;
    bool fresh = have_width != f->width || have_height != f->height;
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    for (int i = 0; i < 3; i++) {
        int w = i ? (f->width + 1) / 2 : f->width, h = i ? (f->height + 1) / 2 : f->height;
        glActiveTexture(GL_TEXTURE0 + (GLenum)i);
        glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, f->linesize[i]);
        if (fresh) glTexImage2D(GL_TEXTURE_2D, 0, GL_LUMINANCE, w, h, 0, GL_LUMINANCE, GL_UNSIGNED_BYTE, f->data[i]);
        else glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, w, h, GL_LUMINANCE, GL_UNSIGNED_BYTE, f->data[i]);
    }
    glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, 0);
    have_width = f->width;
    have_height = f->height;
}

// The Mac may have a few frames on their way, and counts one as arrived once the
// compositor asked for the next: a window that nobody sees gets no more.
static void frame_done(void *data, struct wl_callback *callback, uint32_t t) {
    (void)t;
    uint32_t sequence = (uint32_t)(uintptr_t)data;
    link_send(M_ACK, &sequence, sizeof sequence);
    wl_callback_destroy(callback);
}
static const struct wl_callback_listener frame_listener = { frame_done };

static void spin(void *data, struct wl_callback *callback, uint32_t t) { (void)data; (void)t; stale = true; wl_callback_destroy(callback); }
static const struct wl_callback_listener spin_listener = { spin };

// The message in the middle of the picture, below a spinner while it goes on by
// itself.
static void draw_message(const float r[4]) {
    static char drawn[sizeof message];
    static int drawn_room, size[2];
    static bool drawn_ended;
    double s = scale120 / 120.0;
    bool ended = phase == ENDED;
    int room = (int)fminf(r[2] * 0.8f, (float)(420 * s));
    if (room < 16) return;
    glActiveTexture(GL_TEXTURE3);
    if (strcmp(drawn, message) || room != drawn_room || ended != drawn_ended) {
        label_draw(words, message, ended ? "Press Return or click to try again" : NULL, room, s, size);
        strcpy(drawn, message);
        drawn_room = room;
        drawn_ended = ended;
    }
    float ring = ended ? 0 : (float)(26 * s), gap = ended ? 0 : (float)(18 * s);
    float top = roundf(r[1] + (r[3] - ring - gap - (float)size[1]) / 2);
    glUniform1f(u_corner, 0);
    if (ring > 0) {
        glUniform4f(u_rect, roundf(r[0] + (r[2] - ring) / 2), top, ring, ring);
        glUniform1i(u_kind, SPINNER);
        glUniform1f(u_time, (float)(clock_ns() / 1000000 % 1100) / 1100);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    }
    glUniform4f(u_rect, roundf(r[0] + (r[2] - (float)size[0]) / 2), roundf(top + ring + gap), (float)size[0], (float)size[1]);
    glUniform1i(u_kind, WORDS);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    if (ring > 0) wl_callback_add_listener(wl_surface_frame(surface), &spin_listener, NULL);
}

static void draw(bool new_picture) {
    if (!configured) return;
    int w = buffer_size(width), h = buffer_size(height);
    static int drawn_w, drawn_h;
    if (w != drawn_w || h != drawn_h) {
        wl_egl_window_resize(egl_window, w, h, 0, 0);
        if (viewport) wp_viewport_set_destination(viewport, width, height);
        drawn_w = w;
        drawn_h = h;
    }
    float r[4];
    picture_rect(r);
    glViewport(0, 0, w, h);
    glClearColor(0, 0, 0, see_through && source.touch ? 0 : 1);
    glClear(GL_COLOR_BUFFER_BIT);
    float corner = source.corner * fminf(r[2], r[3]); // no device is wider than high
    glUniform2f(u_view, (float)w, (float)h);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    if (source.touch) {
        float edge = (float)buffer_size(EDGE);
        glUniform4f(u_rect, r[0] - edge, r[1] - edge, r[2] + 2 * edge, r[3] + 2 * edge);
        glUniform1f(u_corner, corner + edge);
        glUniform1f(u_dim, 1);
        glUniform1f(u_grey, 0.2f);
        glUniform1i(u_kind, EMPTY);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    }
    // An app fills the window: what its picture doesn't cover yet takes the
    // colours of its edge, as the shader goes no further than `last`.
    float all[4] = { 0, 0, (float)w, (float)h };
    const float *place = source.touch ? r : all;
    glUniform4fv(u_rect, 1, place);
    glUniform1f(u_corner, corner);
    glUniform1f(u_grey, 0.07f);
    bool nv12 = shown.frame && shown.frame->format == AV_PIX_FMT_DRM_PRIME && ((const AVDRMFrameDescriptor *)shown.frame->data[0])->nb_layers == 2;
    glUniform1i(u_kind, !shown.frame ? EMPTY : nv12 ? NV12 : PLANES);
    glUniform1i(u_turn, (GLint)source.turn);
    glUniform1f(u_dim, phase == LIVE || !shown.frame ? 1 : 0.2f);
    if (shown.frame) {
        float fw = (float)shown.frame->width, fh = (float)shown.frame->height;
        glUniform2f(u_part, (float)shown.head.width / fw * place[2] / r[2], (float)shown.head.height / fh * place[3] / r[3]);
        glUniform2f(u_last, ((float)shown.head.width - 1) / fw, ((float)shown.head.height - 1) / fh);
    }
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    if (phase != LIVE) draw_message(r);

    if (new_picture) wl_callback_add_listener(wl_surface_frame(surface), &frame_listener, (void *)(uintptr_t)shown.head.sequence);
    if (new_picture && stats && presentation) {
        struct feedback *fb = calloc(1, sizeof *fb);
        if (!fb) die("out of memory");
        *fb = (struct feedback){ shown.head.captured, shown.arrived, shown.decoded, clock_ns(), 0 };
        if (probes_left || probe_sent) {
            uint8_t colour[4];
            glReadPixels((GLint)(r[0] + r[2] / 2), (GLint)((float)h - r[1] - r[3] / 2), 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, colour);
            int apart = 0;
            for (int i = 0; i < 3; i++) apart += abs(colour[i] - probe_colour[i]);
            if (probe_sent && apart > 120) {
                fb->probe_sent = probe_sent;
                probe_sent = 0;
                probes_done++;
                probes_left--;
            }
            if (!probe_sent) memcpy(probe_colour, colour, 4);
        }
        if (!shown.head.changed) fb->captured = 0;
        wp_presentation_feedback_add_listener(wp_presentation_feedback(presentation, surface), &feedback_listener, fb);
    }
    eglSwapBuffers(egl, egl_surface);
    stale = false;
}

static float zoom = 1; // of a phone, where 1 is its own size in points
static int fitted[2]; // the window's size at the last look

static int phone_side(uint32_t pixels, float by) { return (int)roundf((float)pixels / source.scale * by) + 2 * MARGIN; }

static uint64_t limited_at; // 0 without limits
static int limit[2];
static void limit_size(int w, int h) {
    limit[0] = w;
    limit[1] = h;
    xdg_toplevel_set_min_size(toplevel, w, h);
    xdg_toplevel_set_max_size(toplevel, w, h);
    wl_surface_commit(surface);
}

// Gives a phone's window the phone's shape, so that nothing but its margin is around
// it: in its new size after a resize, or as large as before when the phone turned.
static void fit_window(bool resized) {
    refit = false;
    if (!source.touch) return;
    uint32_t across = source.turn & 1 ? source.height : source.width, down = source.turn & 1 ? source.width : source.height;
    float most = source.scale * 120 / (float)scale120; // larger would blur it
    float by = fminf(zoom, most);
    if (resized && (abs(phone_side(across, by) - width) > 1 || abs(phone_side(down, by) - height) > 1)) {
        float by_width = (float)(width - 2 * MARGIN) / (float)across, by_height = (float)(height - 2 * MARGIN) / (float)down;
        // Omarchy's keys change one side at a time, and the other one follows.
        float fit = height == fitted[1] ? by_width : width == fitted[0] ? by_height : fminf(by_width, by_height);
        zoom = by = fmaxf(0.2f, fminf(most, fit * source.scale));
    }
    fitted[0] = width;
    fitted[1] = height;
    int w = phone_side(across, by), h = phone_side(down, by);
    if (abs(w - width) <= 1 && abs(h - height) <= 1) return;
    // A window can't ask for a size, but Hyprland keeps a floating one within its limits.
    limit_size(w, h);
    fitted[0] = w;
    fitted[1] = h;
    limited_at = clock_ns();
}

// With the limits it couldn't be tiled or resized, so they go once it has the size. A
// tile never gets it.
static void lift_limits(void) {
    if (!limited_at || ((width != limit[0] || height != limit[1]) && clock_ns() - limited_at < LIMIT_NS)) return;
    limit_size(0, 0);
    limited_at = 0;
}

static void tell_size(void) {
    float r[4];
    picture_rect(r);
    bool lying = source.turn & 1;
    struct size_msg m = { (uint32_t)r[lying ? 3 : 2], (uint32_t)r[lying ? 2 : 3], (uint32_t)buffer_size(width), (uint32_t)buffer_size(height), scale120 };
    if (!connected || !memcmp(&m, &told, sizeof m) || m.width < 64 || m.height < 64) return;
    told = m;
    link_send(M_SIZE, &m, sizeof m);
}

// ---------------------------------------------------------------- actions

static int menu_fd = -1;

static void action(const char *what) {
    if (!strcmp(what, "close")) closing = true;
    else link_send(M_ACTION, what, strlen(what));
}

// An app may still have something to save, so its window goes when the Mac says so.
// A second close, with nothing done in the app since, doesn't wait.
static void close_window(void) {
    if (source.touch || phase != LIVE || asked_to_close) { closing = true; return; }
    asked_to_close = true;
    link_send(M_ACTION, "close", 5);
}

static void ask_again(void) {
    asked_at = clock_ns();
    link_again();
}

static void try_again(void) {
    if (phase != ENDED) return;
    phase = OPENING;
    say("Connecting to %s…", mac);
    ask_again();
}

static void open_menu(void) {
    int fds[2];
    if (menu_fd >= 0 || pipe2(fds, O_CLOEXEC)) return;
    start_script("--menu", title, -1, fds[1]);
    close(fds[1]);
    menu_fd = fds[0];
}

static void read_menu(void) {
    char picked[32];
    ssize_t n = read(menu_fd, picked, sizeof picked - 1);
    close(menu_fd);
    menu_fd = -1;
    if (n < 2) return; // nothing picked
    picked[n - 1] = 0; // the newline
    action(picked);
}

static void save(const void *image, size_t length) {
    int fd = memfd_create("screenshot", MFD_CLOEXEC);
    if (fd < 0) return;
    for (size_t at = 0; at < length;) {
        ssize_t n = write(fd, (const char *)image + at, length - at);
        if (n <= 0) break;
        at += (size_t)n;
    }
    lseek(fd, 0, SEEK_SET);
    start_script("--save", title, fd, -1);
    close(fd);
}

// ---------------------------------------------------------------- pointer

static struct wl_pointer *pointer;
static struct wl_surface *cursor_surface;
static struct wl_cursor_theme *cursor_theme;
static wl_fixed_t at_x, at_y; // the pointer in the window
static float px, py; // the same in the picture as the Mac has it, 0 to 1
static bool inside, pressed, pinching, moved;
static uint32_t stamp, last_serial, buttons;
static struct { float dx, dy; int notches_x, notches_y; bool stop; uint32_t source; } axis;
static uint8_t mods;

// Before each use, as the picture also moves and turns below a pointer that rests.
static void aim(void) {
    float r[4];
    picture_rect(r);
    float s = (float)scale120 / 120.0f;
    float u = ((float)wl_fixed_to_double(at_x) * s - r[0]) / r[2];
    float v = ((float)wl_fixed_to_double(at_y) * s - r[1]) / r[3];
    inside = u >= 0 && u <= 1 && v >= 0 && v <= 1;
    switch (source.turn) {
    case 1: px = v; py = 1 - u; break;
    case 2: px = 1 - u; py = 1 - v; break;
    case 3: px = 1 - v; py = u; break;
    default: px = u; py = v;
    }
}

// The same for a distance.
static void turn_back(float *dx, float *dy) {
    float u = *dx, v = *dy;
    switch (source.turn) {
    case 1: *dx = v; *dy = -u; break;
    case 2: *dx = -u; *dy = -v; break;
    case 3: *dx = -v; *dy = u; break;
    }
}

static void send_touch(uint8_t phase) {
    struct touch_msg m = { ++stamp, px, py, phase, pinching ? 2 : 1, 1 - px, 1 - py };
    link_send(M_TOUCH, &m, sizeof m);
}

static void send_button(uint8_t which, bool down) {
    struct button_msg m = { ++stamp, px, py, which, down };
    link_send(M_BUTTON, &m, sizeof m);
}

static void set_cursor(uint32_t serial) {
    int s = (int)(scale120 + 119) / 120;
    if (!cursor_theme) {
        const char *size = getenv("XCURSOR_SIZE");
        cursor_theme = wl_cursor_theme_load(getenv("XCURSOR_THEME"), (size ? atoi(size) : 24) * s, shm);
        cursor_surface = wl_compositor_create_surface(compositor);
    }
    struct wl_cursor *cursor = cursor_theme ? wl_cursor_theme_get_cursor(cursor_theme, "default") : NULL;
    if (!cursor) return;
    struct wl_cursor_image *image = cursor->images[0];
    wl_surface_set_buffer_scale(cursor_surface, s);
    wl_surface_attach(cursor_surface, wl_cursor_image_get_buffer(image), 0, 0);
    wl_surface_damage_buffer(cursor_surface, 0, 0, INT32_MAX, INT32_MAX);
    wl_surface_commit(cursor_surface);
    wl_pointer_set_cursor(pointer, serial, cursor_surface, (int)image->hotspot_x / s, (int)image->hotspot_y / s);
}

static void pointer_enter(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)s;
    at_x = x; at_y = y;
    aim();
    set_cursor(serial);
}
static void pointer_leave(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)d; (void)p; (void)serial; (void)s;
    if (pressed && source.touch) { px = fminf(fmaxf(px, 0), 1); py = fminf(fmaxf(py, 0), 1); send_touch(2); pressed = false; }
    for (uint8_t i = 0; i < 3; i++) if (buttons & 1u << i) send_button(i, false);
    buttons = 0;
    inside = false;
}
static void pointer_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)t;
    at_x = x; at_y = y;
    moved = true;
}
static void pointer_button(void *d, struct wl_pointer *p, uint32_t serial, uint32_t t, uint32_t button, uint32_t state) {
    (void)d; (void)p; (void)t;
    last_serial = serial;
    bool down = state == WL_POINTER_BUTTON_STATE_PRESSED;
    if (phase != LIVE) { if (down && button == BTN_LEFT) try_again(); return; }
    aim();
    if (source.touch) {
        if (down && button == BTN_RIGHT) open_menu();
        if (button != BTN_LEFT || (down && !inside)) return;
        if (down) pinching = mods & MOD_ALT;
        else if (!pressed) return;
        pressed = down;
        send_touch(down ? 0 : 2);
        return;
    }
    if (button < BTN_LEFT || button > BTN_MIDDLE) return;
    uint8_t which = (uint8_t)(button - BTN_LEFT);
    if (down ? !inside : !(buttons & 1u << which)) return;
    asked_to_close = false;
    buttons = down ? buttons | 1u << which : buttons & ~(1u << which);
    send_button(which, down);
}
static void pointer_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t which, wl_fixed_t v) {
    (void)d; (void)p; (void)t;
    if (which == WL_POINTER_AXIS_HORIZONTAL_SCROLL) axis.dx += (float)wl_fixed_to_double(v);
    else axis.dy += (float)wl_fixed_to_double(v);
}
static void pointer_axis_source(void *d, struct wl_pointer *p, uint32_t s) { (void)d; (void)p; axis.source = s; }
static void pointer_axis_stop(void *d, struct wl_pointer *p, uint32_t t, uint32_t which) { (void)d; (void)p; (void)t; (void)which; axis.stop = true; }
static void pointer_axis_discrete(void *d, struct wl_pointer *p, uint32_t which, int32_t n) { (void)d; (void)p; (void)which; (void)n; }
static void pointer_axis_120(void *d, struct wl_pointer *p, uint32_t which, int32_t n) {
    (void)d; (void)p;
    if (which == WL_POINTER_AXIS_HORIZONTAL_SCROLL) axis.notches_x += n;
    else axis.notches_y += n;
}
static void pointer_axis_direction(void *d, struct wl_pointer *p, uint32_t which, uint32_t direction) { (void)d; (void)p; (void)which; (void)direction; }

static void pointer_frame(void *d, struct wl_pointer *p) {
    (void)d; (void)p;
    aim();
    if (moved) {
        if (source.touch) {
            if (pressed) { px = fminf(fmaxf(px, 0), 1); py = fminf(fmaxf(py, 0), 1); send_touch(1); }
        } else if (inside || buttons) {
            struct motion_msg m = { ++stamp, px, py };
            link_send(M_MOTION, &m, sizeof m);
        }
        moved = false;
    }
    if (axis.dx != 0 || axis.dy != 0 || axis.stop) {
        float r[4];
        picture_rect(r);
        float s = (float)scale120 / 120.0f;
        bool wheel = axis.source == WL_POINTER_AXIS_SOURCE_WHEEL && (axis.notches_x || axis.notches_y);
        float dx = -axis.dx * s / r[2], dy = -axis.dy * s / r[3];
        if (wheel) {
            dx = -(float)axis.notches_x / 120 * WHEEL_STEP;
            dy = -(float)axis.notches_y / 120 * WHEEL_STEP;
        }
        turn_back(&dx, &dy);
        struct scroll_msg m = { ++stamp, px, py, dx, dy, wheel ? 2 : axis.stop ? 1 : 0 };
        if (inside || axis.stop) link_send(M_SCROLL, &m, sizeof m);
        memset(&axis, 0, sizeof axis);
        axis.source = WL_POINTER_AXIS_SOURCE_FINGER;
    }
}
static const struct wl_pointer_listener pointer_listener = {
    .enter = pointer_enter, .leave = pointer_leave, .motion = pointer_motion, .button = pointer_button, .axis = pointer_axis,
    .frame = pointer_frame, .axis_source = pointer_axis_source, .axis_stop = pointer_axis_stop,
    .axis_discrete = pointer_axis_discrete, .axis_value120 = pointer_axis_120, .axis_relative_direction = pointer_axis_direction,
};

// Two fingers on the trackpad pinch with two fingers on the screen, apart by a
// quarter of the width at first.
static float pinch_x, pinch_y;
static void send_pinch(uint8_t phase, float scale) {
    float half = fminf(0.125f * scale, 0.45f);
    struct touch_msg m = { ++stamp, fmaxf(pinch_x - half, 0), pinch_y, phase, 2, fminf(pinch_x + half, 1), pinch_y };
    link_send(M_TOUCH, &m, sizeof m);
}
static float pinch_scale;
static void pinch_begin(void *d, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t serial, uint32_t t, struct wl_surface *s, uint32_t fingers) {
    (void)d; (void)g; (void)serial; (void)t; (void)s; (void)fingers;
    pinch_x = fminf(fmaxf(px, 0.3f), 0.7f);
    pinch_y = py;
    pinch_scale = 1;
    if (source.touch) send_pinch(0, 1);
}
static void pinch_update(void *d, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t t, wl_fixed_t dx, wl_fixed_t dy, wl_fixed_t scale, wl_fixed_t rotation) {
    (void)d; (void)g; (void)t; (void)dx; (void)dy; (void)rotation;
    pinch_scale = (float)wl_fixed_to_double(scale);
    if (source.touch) send_pinch(1, pinch_scale);
}
static void pinch_end(void *d, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t serial, uint32_t t, int32_t cancelled) {
    (void)d; (void)g; (void)serial; (void)t; (void)cancelled;
    if (source.touch) send_pinch(2, pinch_scale);
}
static const struct zwp_pointer_gesture_pinch_v1_listener pinch_listener = { pinch_begin, pinch_update, pinch_end };

// ---------------------------------------------------------------- clipboard

static char *our_text; // what we offer: the Mac's clipboard
static char our_type[48]; // says that it is from this window
static struct wl_data_offer *offer;
static bool offer_has_text, offer_is_ours;
static int paste_fd = -1;
static char *paste;
static size_t paste_length;

static void source_target(void *d, struct wl_data_source *s, const char *type) { (void)d; (void)s; (void)type; }
struct giving { int fd; char *text; };
static void *give(void *data) {
    struct giving *g = data;
    fcntl(g->fd, F_SETFL, fcntl(g->fd, F_GETFL) & ~O_NONBLOCK);
    for (size_t at = 0, n = strlen(g->text); at < n;) {
        ssize_t wrote = write(g->fd, g->text + at, n - at);
        if (wrote <= 0) break;
        at += (size_t)wrote;
    }
    close(g->fd);
    free(g->text);
    free(g);
    return NULL;
}
// On a thread of its own, as the other app may read slowly or never.
static void source_send(void *d, struct wl_data_source *s, const char *type, int32_t fd) {
    (void)d; (void)s; (void)type;
    struct giving *g = malloc(sizeof *g);
    pthread_t thread;
    if (!g || !(g->text = strdup(our_text ? our_text : ""))) die("out of memory");
    g->fd = fd;
    if (pthread_create(&thread, NULL, give, g)) die("no thread for the clipboard");
    pthread_detach(thread);
}
static void source_cancelled(void *d, struct wl_data_source *s) { (void)d; wl_data_source_destroy(s); }
static const struct wl_data_source_listener source_listener = { .target = source_target, .send = source_send, .cancelled = source_cancelled };

static void offer_type(void *d, struct wl_data_offer *o, const char *type) {
    (void)d; (void)o;
    if (!strcmp(type, TEXT_TYPE)) offer_has_text = true;
    if (!strcmp(type, our_type)) offer_is_ours = true;
}
static const struct wl_data_offer_listener offer_listener = { .offer = offer_type };
static void device_offer(void *d, struct wl_data_device *dev, struct wl_data_offer *o) {
    (void)d; (void)dev;
    offer_has_text = offer_is_ours = false;
    wl_data_offer_add_listener(o, &offer_listener, NULL);
}
static void device_selection(void *d, struct wl_data_device *dev, struct wl_data_offer *o) {
    (void)d; (void)dev;
    if (offer) wl_data_offer_destroy(offer);
    offer = o;
    if (!o || !offer_has_text || offer_is_ours) return;
    int fds[2];
    if (pipe2(fds, O_CLOEXEC | O_NONBLOCK)) return;
    wl_data_offer_receive(o, TEXT_TYPE, fds[1]);
    close(fds[1]);
    if (paste_fd >= 0) close(paste_fd);
    paste_fd = fds[0];
    paste_length = 0;
}
static void drag_enter(void *d, struct wl_data_device *dev, uint32_t s, struct wl_surface *f, wl_fixed_t x, wl_fixed_t y, struct wl_data_offer *o) { (void)d; (void)dev; (void)s; (void)f; (void)x; (void)y; (void)o; }
static void drag_leave(void *d, struct wl_data_device *dev) { (void)d; (void)dev; }
static void drag_motion(void *d, struct wl_data_device *dev, uint32_t t, wl_fixed_t x, wl_fixed_t y) { (void)d; (void)dev; (void)t; (void)x; (void)y; }
static void drag_drop(void *d, struct wl_data_device *dev) { (void)d; (void)dev; }
static const struct wl_data_device_listener device_listener = { device_offer, drag_enter, drag_leave, drag_motion, drag_drop, device_selection };

static void read_paste(void) {
    for (;;) {
        char part[65536];
        ssize_t n = read(paste_fd, part, sizeof part);
        if (n < 0 && errno == EAGAIN) return;
        if (n > 0 && paste_length + (size_t)n <= 4u << 20) {
            paste = realloc(paste, paste_length + (size_t)n);
            if (!paste) die("out of memory");
            memcpy(paste + paste_length, part, (size_t)n);
            paste_length += (size_t)n;
            continue;
        }
        close(paste_fd);
        paste_fd = -1;
        if (n == 0 && paste_length) link_send(M_CLIPBOARD, paste, paste_length);
        return;
    }
}

static void offer_text(char *text) {
    free(our_text);
    our_text = text;
    if (!data_manager || !data_device) return;
    struct wl_data_source *s = wl_data_device_manager_create_data_source(data_manager);
    wl_data_source_add_listener(s, &source_listener, NULL);
    wl_data_source_offer(s, TEXT_TYPE);
    wl_data_source_offer(s, "text/plain");
    wl_data_source_offer(s, "UTF8_STRING");
    wl_data_source_offer(s, our_type);
    wl_data_device_set_selection(data_device, s, last_serial);
}

// ---------------------------------------------------------------- keyboard

static struct wl_keyboard *keyboard;
static struct xkb_context *xkb;
static struct xkb_keymap *keymap;
static struct xkb_state *state;
static struct xkb_compose_state *compose;
static struct { uint32_t code; uint8_t usage; } held[16];

static void send_key(uint8_t usage, uint8_t with, bool down) {
    struct key_msg m = { ++stamp, usage, with, down };
    link_send(M_KEY, &m, sizeof m);
}

static void keyboard_keymap(void *d, struct wl_keyboard *k, uint32_t format, int32_t fd, uint32_t size) {
    (void)d; (void)k; (void)format;
    char *map = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (map == MAP_FAILED) die("no keymap");
    xkb_state_unref(state);
    xkb_keymap_unref(keymap);
    keymap = xkb_keymap_new_from_string(xkb, map, XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
    munmap(map, size);
    if (!keymap) die("the compositor's keymap is broken");
    state = xkb_state_new(keymap);
}
// Linux says Ctrl where the Mac says Cmd.
static uint8_t mac_mods(void) {
    return (uint8_t)((mods & (MOD_SHIFT | MOD_ALT)) | (mods & (MOD_CTRL | MOD_CMD) ? MOD_CMD : 0));
}
static void keyboard_enter(void *d, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s, struct wl_array *keys) {
    (void)d; (void)k; (void)s; (void)keys;
    last_serial = serial;
}

// The key that is still down. A simulator repeats it by itself. An app would need the Mac
// to do it, which can't know when a slow connection holds back that the key went up.
static struct { uint32_t code; uint8_t usage, with; char text[8]; } again; // a key, or a text of its own
static int again_fd = -1;
static int32_t repeat_rate = 25, repeat_delay = 600; // times a second, milliseconds

static void repeat(uint32_t code, uint8_t usage, uint8_t with, const char *text) {
    again.code = code; again.usage = usage; again.with = with;
    snprintf(again.text, sizeof again.text, "%s", text);
    struct itimerspec times = { 0 };
    if (code && repeat_rate > 0) {
        times.it_value = (struct timespec){ repeat_delay / 1000, repeat_delay % 1000 * 1000000L + 1 };
        times.it_interval = (struct timespec){ repeat_rate == 1, repeat_rate == 1 ? 0 : 1000000000L / repeat_rate };
    }
    timerfd_settime(again_fd, 0, &times, NULL);
}
static void stop_repeat(void) { repeat(0, 0, 0, ""); }

static void keyboard_leave(void *d, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s) {
    (void)d; (void)k; (void)serial; (void)s;
    stop_repeat();
    for (unsigned i = 0; i < sizeof held / sizeof *held; i++)
        if (held[i].code) { send_key(held[i].usage, 0, false); held[i].code = 0; }
    uint8_t none = 0;
    link_send(M_MODIFIERS, &none, 1);
}

static void keyboard_key(void *d, struct wl_keyboard *k, uint32_t serial, uint32_t t, uint32_t key, uint32_t pressed_state) {
    (void)d; (void)k; (void)t;
    last_serial = serial;
    if (!state) return;
    if (pressed_state != WL_KEYBOARD_KEY_STATE_PRESSED) {
        if (again.code == key + 8) stop_repeat();
        for (unsigned i = 0; i < sizeof held / sizeof *held; i++)
            if (held[i].code == key + 8) { send_key(held[i].usage, 0, false); held[i].code = 0; uint8_t m = mac_mods(); link_send(M_MODIFIERS, &m, 1); }
        return;
    }
    xkb_keysym_t sym = xkb_state_key_get_one_sym(state, key + 8);
    // Not for the Super of a second Super+W.
    if (sym < XKB_KEY_Shift_L || sym > XKB_KEY_Hyper_R) asked_to_close = false;
    bool repeats = !source.touch && xkb_keymap_key_repeats(keymap, key + 8);
    if (repeats) stop_repeat(); // of the key before
    if (phase != LIVE) { if (sym == XKB_KEY_Return || sym == XKB_KEY_KP_Enter) try_again(); return; }
    bool command = mods & (MOD_CTRL | MOD_CMD);
    // Shift and other modifiers are no part of it, and would repeat what came last.
    if (!command && compose && xkb_compose_state_feed(compose, sym) == XKB_COMPOSE_FEED_ACCEPTED) {
        switch (xkb_compose_state_get_status(compose)) {
        case XKB_COMPOSE_COMPOSING: case XKB_COMPOSE_CANCELLED: return;
        case XKB_COMPOSE_COMPOSED: sym = xkb_compose_state_get_one_sym(compose); break;
        case XKB_COMPOSE_NOTHING: break;
        }
    }
    if (command && (mods & MOD_SHIFT) && source.touch) {
        static const struct { xkb_keysym_t key; const char *action; } shortcuts[] = {
            { XKB_KEY_h, "home" }, { XKB_KEY_l, "lock" }, { XKB_KEY_s, "screenshot" }, { XKB_KEY_Left, "left" }, { XKB_KEY_Right, "right" },
        };
        for (unsigned i = 0; i < sizeof shortcuts / sizeof *shortcuts; i++)
            if (xkb_keysym_to_lower(sym) == shortcuts[i].key) { action(shortcuts[i].action); return; }
    }
    // What Omarchy's universal copy, cut and paste send.
    uint8_t with = (mods & MOD_ALT) | (command ? MOD_CMD : 0);
    if (sym == XKB_KEY_Insert && (mods & MOD_CTRL)) { sym = XKB_KEY_c; with = MOD_CMD; }
    else if (sym == XKB_KEY_Insert && (mods & MOD_SHIFT)) { sym = XKB_KEY_v; with = MOD_CMD; }
    else if (sym == XKB_KEY_Delete && (mods & MOD_SHIFT)) { sym = XKB_KEY_x; with = MOD_CMD; }
    // The next tab and Xcode's completion are Control on the Mac too. With Cmd, they
    // would open its app switcher and Spotlight.
    if (!source.touch && (mods & MOD_CTRL) && (sym == XKB_KEY_Tab || sym == XKB_KEY_ISO_Left_Tab || sym == XKB_KEY_space)) with = (uint8_t)((mods & MOD_ALT) | MOD_CTRL);

    struct stroke strokes[2];
    uint32_t c = xkb_keysym_to_utf32(sym);
    // An app on the Mac takes any character as it is, and a simulator only keys.
    int n = !source.touch && !command && c >= 0x80 ? 0 : keys_for(sym, strokes);
    if (!n) {
        char utf8[8];
        int length = c >= 0x80 ? xkb_keysym_to_utf8(sym, utf8, sizeof utf8) : 0;
        if (length > 1) {
            link_send(M_TEXT, utf8, (size_t)length - 1);
            if (repeats) repeat(key + 8, 0, 0, utf8);
        }
        return;
    }
    if (n == 2) { send_key(strokes[0].usage, strokes[0].mods, true); send_key(strokes[0].usage, strokes[0].mods, false); }
    struct stroke last = strokes[n - 1];
    // A key without a character of its own, such as an arrow, takes Shift as it is held. In
    // the others it is already, as another layout may need it for another character.
    with = (uint8_t)(with | last.mods | (c > 0x20 && sym != XKB_KEY_Delete ? 0 : mods & MOD_SHIFT));
    send_key(last.usage, with, true);
    if (repeats) repeat(key + 8, last.usage, with, "");
    for (unsigned i = 0; i < sizeof held / sizeof *held; i++)
        if (!held[i].code) { held[i].code = key + 8; held[i].usage = last.usage; break; }
    if (with == MOD_CMD && (last.usage == 0x06 || last.usage == 0x1B)) action("copy");
}
static void keyboard_modifiers(void *d, struct wl_keyboard *k, uint32_t serial, uint32_t down, uint32_t latched, uint32_t locked, uint32_t group) {
    (void)d; (void)k; (void)serial;
    if (!state) return;
    xkb_state_update_mask(state, down, latched, locked, 0, 0, group);
    uint8_t m = 0;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_SHIFT, XKB_STATE_MODS_EFFECTIVE) > 0) m |= MOD_SHIFT;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_CTRL, XKB_STATE_MODS_EFFECTIVE) > 0) m |= MOD_CTRL;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_ALT, XKB_STATE_MODS_EFFECTIVE) > 0) m |= MOD_ALT;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_LOGO, XKB_STATE_MODS_EFFECTIVE) > 0) m |= MOD_CMD;
    uint8_t before_mods = mac_mods();
    mods = m;
    // For a click with Shift or Cmd, and as no key follows when one is let go.
    m = mac_mods();
    if (m != before_mods) { stop_repeat(); link_send(M_MODIFIERS, &m, 1); }
}
static void keyboard_repeat(void *d, struct wl_keyboard *k, int32_t rate, int32_t delay) { (void)d; (void)k; repeat_rate = rate; repeat_delay = delay; }
static const struct wl_keyboard_listener keyboard_listener = { keyboard_keymap, keyboard_enter, keyboard_leave, keyboard_key, keyboard_modifiers, keyboard_repeat };

// The last mouse or keyboard can go, and another one come.
static void seat_can(void *d, struct wl_seat *s, uint32_t can) {
    (void)d;
    static struct zwp_pointer_gesture_pinch_v1 *pinch;
    bool has_pointer = can & WL_SEAT_CAPABILITY_POINTER, has_keyboard = can & WL_SEAT_CAPABILITY_KEYBOARD;
    if (has_pointer && !pointer) {
        pointer = wl_seat_get_pointer(s);
        wl_pointer_add_listener(pointer, &pointer_listener, NULL);
        if (gestures) {
            pinch = zwp_pointer_gestures_v1_get_pinch_gesture(gestures, pointer);
            zwp_pointer_gesture_pinch_v1_add_listener(pinch, &pinch_listener, NULL);
        }
    } else if (!has_pointer && pointer) {
        pointer_leave(NULL, pointer, 0, surface);
        if (pinch) zwp_pointer_gesture_pinch_v1_destroy(pinch);
        pinch = NULL;
        wl_pointer_release(pointer);
        pointer = NULL;
    }
    if (has_keyboard && !keyboard) {
        keyboard = wl_seat_get_keyboard(s);
        wl_keyboard_add_listener(keyboard, &keyboard_listener, NULL);
    } else if (!has_keyboard && keyboard) {
        keyboard_leave(NULL, keyboard, 0, surface);
        wl_keyboard_release(keyboard);
        keyboard = NULL;
    }
}
static void seat_name(void *d, struct wl_seat *s, const char *name) { (void)d; (void)s; (void)name; }
static const struct wl_seat_listener seat_listener = { seat_can, seat_name };

// ---------------------------------------------------------------- window

static void shell_ping(void *d, struct xdg_wm_base *b, uint32_t serial) { (void)d; xdg_wm_base_pong(b, serial); }
static const struct xdg_wm_base_listener shell_listener = { shell_ping };
static void surface_configure(void *d, struct xdg_surface *s, uint32_t serial) {
    (void)d;
    xdg_surface_ack_configure(s, serial);
    configured = stale = true;
}
static const struct xdg_surface_listener surface_listener = { surface_configure };
static void toplevel_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states) {
    (void)d; (void)t; (void)states;
    if (w > 0 && h > 0 && (w != width || h != height)) { width = w; height = h; resized_at = clock_ns(); refit = true; }
}
static void toplevel_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; close_window(); }
static void toplevel_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) {
    (void)d; (void)t;
    if (h > 0 && !configured && height > h) { width = width * h / height; height = h; }
    (void)w;
}
static void toplevel_can(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener toplevel_listener = { toplevel_configure, toplevel_close, toplevel_bounds, toplevel_can };
static void preferred_scale(void *d, struct wp_fractional_scale_v1 *f, uint32_t s) {
    (void)d; (void)f;
    if (s != scale120) { scale120 = s; stale = refit = true; resized_at = clock_ns(); }
}
static const struct wp_fractional_scale_v1_listener scale_listener = { preferred_scale };

static void global(void *d, struct wl_registry *r, uint32_t name, const char *interface, uint32_t version) {
    (void)d;
#define BIND(variable, type, most) if (!strcmp(interface, type##_interface.name)) variable = wl_registry_bind(r, name, &type##_interface, version < most ? version : most)
    BIND(compositor, wl_compositor, 4);
    BIND(shm, wl_shm, 1);
    BIND(seat, wl_seat, 9);
    BIND(data_manager, wl_data_device_manager, 1); // later versions only add drag and drop
    BIND(shell, xdg_wm_base, 5);
    BIND(viewporter, wp_viewporter, 1);
    BIND(scales, wp_fractional_scale_manager_v1, 1);
    BIND(presentation, wp_presentation, 1);
    BIND(gestures, zwp_pointer_gestures_v1, 1);
    BIND(decorations, zxdg_decoration_manager_v1, 1);
}
static void global_gone(void *d, struct wl_registry *r, uint32_t name) { (void)d; (void)r; (void)name; }
static const struct wl_registry_listener registry_listener = { global, global_gone };

static void open_window(void) {
    display = wl_display_connect(NULL);
    if (!display) die("no Wayland desktop");
    wl_registry_add_listener(wl_display_get_registry(display), &registry_listener, NULL);
    wl_display_roundtrip(display);
    if (!compositor || !shm || !shell) die("the compositor lacks a protocol");
    xkb = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    const char *locale = getenv("LC_ALL") ?: getenv("LC_CTYPE") ?: getenv("LANG") ?: "C.UTF-8";
    struct xkb_compose_table *table = xkb_compose_table_new_from_locale(xkb, locale, XKB_COMPOSE_COMPILE_NO_FLAGS);
    if (table) compose = xkb_compose_state_new(table, XKB_COMPOSE_STATE_NO_FLAGS);
    xdg_wm_base_add_listener(shell, &shell_listener, NULL);
    if (seat) wl_seat_add_listener(seat, &seat_listener, NULL);
    if (seat && data_manager) {
        data_device = wl_data_device_manager_get_data_device(data_manager, seat);
        wl_data_device_add_listener(data_device, &device_listener, NULL);
    }
    surface = wl_compositor_create_surface(compositor);
    if (viewporter && scales) {
        viewport = wp_viewporter_get_viewport(viewporter, surface);
        wp_fractional_scale_v1_add_listener(wp_fractional_scale_manager_v1_get_fractional_scale(scales, surface), &scale_listener, NULL);
    }
    struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(shell, surface);
    xdg_surface_add_listener(xs, &surface_listener, NULL);
    toplevel = xdg_surface_get_toplevel(xs);
    xdg_toplevel_add_listener(toplevel, &toplevel_listener, NULL);
    xdg_toplevel_set_app_id(toplevel, source.touch ? "omacvm-simulator" : "omacvm-mac-app");
    xdg_toplevel_set_title(toplevel, title);
    if (decorations)
        zxdg_toplevel_decoration_v1_set_mode(zxdg_decoration_manager_v1_get_toplevel_decoration(decorations, toplevel), ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    wl_surface_commit(surface);
    while (!configured && wl_display_dispatch(display) >= 0) {}
    start_gl();
}

static void lose(void) {
    connected = false;
    phase = LOST;
    asked_at = clock_ns();
    say("%s does not answer. Trying again…", mac);
}

static void give_up(const char *why) {
    phase = ENDED;
    say("%s", why);
}

static void take_events(void) {
    static char *reason; // the last thing that the helper said
    struct link_events e;
    link_take(&e);
    if (e.note) {
        free(reason);
        reason = e.note;
        if (phase == OPENING || phase == LOST) say("%s", reason);
    }
    if (e.has_hello) {
        if (refit) fit_window(true); // to the shape so far
        source = e.hello;
        source.turn &= 3;
        fit_window(false);
        // The Mac let go of everything when it lost the connection.
        if (!connected) { pressed = false; buttons = 0; }
        connected = true;
        // Until its picture comes, the one from before would be drawn in the wrong shape.
        if (phase != LIVE) stale = true;
        free(reason);
        reason = NULL;
        memset(&told, 0, sizeof told);
        link_ping();
    }
    if (e.title) { xdg_toplevel_set_title(toplevel, e.title); free(e.title); }
    if (e.clipboard) offer_text(e.clipboard);
    if (e.image) { save(e.image, e.image_length); free(e.image); }
    if (e.has_picture) {
        // The GPU may still read the picture before this one.
        av_frame_free(&before.frame);
        before = shown;
        shown = e.picture;
        if (shown.frame->format == AV_PIX_FMT_DRM_PRIME) import_drm(shown.frame);
        else upload(shown.frame);
        stat_frames += e.frames;
        stat_bytes += e.bytes;
        if (decode_count < 256) decodes[decode_count++] = (double)(shown.decoded - shown.arrived) / 1e6;
        phase = LIVE;
        draw(true);
    }
    if (e.bye) { // without a reason, the app closed its last window
        if (*e.bye) give_up(e.bye);
        else closing = true;
        free(e.bye);
    }
    if (e.closed) {
        connected = false;
        if (phase == ENDED) return;
        if (e.status == 255) {
            lose();
            retry_at = clock_ns() + RETRY_NS;
        } else give_up(reason ? reason : "The helper on the Mac stopped.");
    }
}

// Every second.
static void look_after_link(void) {
    if (phase == LOST && retry_at && clock_ns() > retry_at) { retry_at = 0; ask_again(); }
    if (!connected) {
        if (phase != ENDED && !retry_at && clock_ns() - asked_at > PATIENCE_NS) {
            give_up("The Mac took too long to answer. It may be busy.");
            link_drop();
        }
        return;
    }
    if (clock_ns() - link_heard() > SILENCE_NS) {
        lose();
        link_drop();
    } else link_ping();
}

static void probe(void) {
    uint64_t t = clock_ns();
    if (!probes_left || !shown.frame || t < probe_next) return;
    if (probe_sent && t - probe_sent < 2000000000u) return;
    px = py = 0.5f;
    probe_sent = t;
    probe_next = t + 350000000u + (uint64_t)(rand() % 60) * 1000000u;
    if (source.touch) { send_touch(0); send_touch(2); }
    else { send_button(0, true); send_button(0, false); }
}

int main(int argc, char **argv) {
    int i = 1;
    for (; i + 1 < argc && argv[i][0] == '-'; i += 2) {
        const char *value = argv[i + 1];
        if (!strcmp(argv[i], "--title")) title = value;
        else if (!strcmp(argv[i], "--mac")) mac = value;
        else if (!strcmp(argv[i], "--corner")) source.corner = strtof(value, NULL);
        else if (!strcmp(argv[i], "--touch")) source.touch = (uint32_t)atoi(value);
        else if (!strcmp(argv[i], "--shape") && sscanf(value, "%ux%u@%f", &source.width, &source.height, &source.scale) == 3) continue;
        else break;
    }
    if (i >= argc || argv[i][0] == '-' || !source.width || !source.height || !(source.scale > 0)) {
        fputs("usage: omacvm-mac-window [--title TITLE] [--shape WIDTHxHEIGHT@SCALE] [--corner PART] [--touch 0|1] [--mac NAME] SCRIPT ARGUMENT...\n", stderr);
        return 2;
    }
    int around = source.touch ? 2 * MARGIN : 0;
    width = (int)((float)source.width / source.scale) + around;
    height = (int)((float)source.height / source.scale) + around;
    const char *stats_file = getenv("MAC_WINDOW_STATS"), *probe_count = getenv("MAC_WINDOW_PROBE");
    if (stats_file) stats = fopen(stats_file, "a");
    if (probe_count && stats) probes_left = atoi(probe_count);
    axis.source = WL_POINTER_AXIS_SOURCE_FINGER;
    t_start = clock_ns();
    say("Connecting to %s…", mac);

    // SCRIPT --connect ARGUMENT...
    script = argv + i;
    char **command = calloc((size_t)(argc - i) + 2, sizeof *command);
    if (!command) die("out of memory");
    command[0] = script[0];
    command[1] = "--connect";
    memcpy(command + 2, script + 1, (size_t)(argc - i - 1) * sizeof *command);
    asked_at = clock_ns();
    snprintf(our_type, sizeof our_type, "application/x-omacvm-mac-window-%d", (int)getpid());
    int events = link_start(command);
    if (events < 0) die("there is no HEVC decoder here");
    again_fd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK);
    open_window();

    int second = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK);
    struct itimerspec every = { { 1, 0 }, { 1, 0 } };
    timerfd_settime(second, 0, &every, NULL);

    uint64_t drawn_at = 0;
    while (!closing) {
        // A spinner needs no more than 30 pictures a second.
        uint64_t since = clock_ns() - drawn_at;
        bool early = phase != LIVE && since < SPIN_NS && drawn_at > resized_at;
        if (stale && !early) { draw(false); drawn_at = clock_ns(); }
        if (clock_ns() - resized_at >= SETTLE_NS) {
            if (refit) fit_window(true);
            tell_size();
        }
        lift_limits();
        probe();
        while (wl_display_prepare_read(display) != 0) wl_display_dispatch_pending(display);
        wl_display_flush(display);
        struct pollfd fds[] = {
            { wl_display_get_fd(display), POLLIN, 0 }, { events, POLLIN, 0 }, { second, POLLIN, 0 }, { paste_fd, POLLIN, 0 }, { menu_fd, POLLIN, 0 }, { again_fd, POLLIN, 0 },
        };
        int wait = clock_ns() - resized_at < SETTLE_NS ? 20 : probes_left ? 5 : stale ? (int)(SPIN_NS / 1000000) : -1;
        if (poll(fds, 6, wait) < 0 && errno != EINTR) break;
        if (fds[0].revents & POLLIN) wl_display_read_events(display);
        else wl_display_cancel_read(display);
        if (fds[0].revents & (POLLHUP | POLLERR) || wl_display_dispatch_pending(display) < 0) break;
        if (fds[1].revents) take_events();
        if (fds[2].revents) {
            uint64_t n;
            if (read(second, &n, sizeof n) > 0) { print_stats(); look_after_link(); }
        }
        if (fds[3].revents) read_paste();
        if (fds[4].revents) read_menu();
        if (fds[5].revents) {
            uint64_t n;
            if (read(again_fd, &n, sizeof n) <= 0 || phase != LIVE) continue;
            if (*again.text) link_send(M_TEXT, again.text, strlen(again.text));
            else send_key(again.usage, again.with, true);
        }
    }
    print_stats();
    // The window is gone at once, and the Mac still hears that it was closed.
    xdg_toplevel_destroy(toplevel);
    wl_surface_destroy(surface);
    wl_display_flush(display);
    if (connected) {
        if (!asked_to_close) link_send(M_ACTION, "close", 5);
        link_finish();
        struct pollfd end = { events, POLLIN, 0 };
        for (bool over = false; !over && poll(&end, 1, 1500) > 0;) {
            struct link_events e;
            link_take(&e);
            over = e.closed;
        }
    }
    return 0;
}
