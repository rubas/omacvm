// The window's connection (guest/link.c) and keys (guest/keys.c) without a window
// and without a Mac. The program is its own Mac: "client-test mac FILE" plays the
// next part, and counts the parts in FILE.
#define _GNU_SOURCE
#include <libavcodec/avcodec.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "keys.h"
#include "link.h"

static int failed;

static void expect(const char *what, bool right) {
    printf("%s %s\n", right ? "ok  " : "FAIL", what);
    failed |= !right;
}

static void say(uint32_t type, const void *body, uint32_t length) {
    struct wire_head head = { type, length };
    fwrite(&head, sizeof head, 1, stdout);
    fwrite(body, 1, length, stdout);
    fflush(stdout);
}

static int mac(const char *count) {
    FILE *f = fopen(count, "r+");
    int part = 0;
    if (!f || fscanf(f, "%d", &part) != 1) return 1;
    rewind(f);
    fprintf(f, "%d\n", part + 1);
    fclose(f);

    struct { struct hello hello; char title[4]; } __attribute__((packed)) hello = { { 1206, 2622, 3, 0.14f, 1, 1 }, { 'D', 'e', 'm', 'o' } };
    static const char gone[] = "Demo was shut down on the Mac.";
    switch (part) {
    case 0: // the connection is lost
        fputs("Warning: something of ssh\nmac-windows: Starting Demo…\n", stderr);
        say(G_HELLO, &hello, sizeof hello);
        return 255;
    case 1: say(G_BYE, gone, sizeof gone - 1); return 0;
    case 2: say(G_HELLO, &hello, sizeof hello); for (;;) pause(); // stopped, and it reads nothing
    default: { // not our stream, such as the text of a login
        struct wire_head head = { 0x20202020, 0x20202020 };
        fwrite(&head, sizeof head, 1, stdout);
        fflush(stdout);
        for (;;) pause();
    } }
}

// Everything until the command ends, or until the time is over.
static struct link_events until_closed(int fd, int ms) {
    struct link_events all = { 0 };
    uint64_t end = clock_ns() + (uint64_t)ms * 1000000;
    while (!all.closed && clock_ns() < end) {
        struct pollfd ready = { fd, POLLIN, 0 };
        if (poll(&ready, 1, 50) <= 0) continue;
        struct link_events e;
        link_take(&e);
        if (e.has_hello) { all.has_hello = true; all.hello = e.hello; }
        if (e.title) all.title = e.title;
        if (e.note) all.note = e.note;
        if (e.bye) all.bye = e.bye;
        if (e.closed) { all.closed = true; all.status = e.status; }
    }
    return all;
}

static bool is(const char *got, const char *wanted) { return got && !strcmp(got, wanted); }

static bool types(uint32_t character, int count, uint8_t usage, uint8_t mods) {
    struct stroke s[2] = { 0 };
    return keys_for(xkb_utf32_to_keysym(character), s) == count && (!count || (s[count - 1].usage == usage && s[count - 1].mods == mods));
}

int main(int argc, char **argv) {
    if (argc > 2 && !strcmp(argv[1], "mac")) return mac(argv[2]);

    char count[] = "/tmp/omacvm-client-test.XXXXXX";
    int f = mkstemp(count);
    if (f < 0 || write(f, "0\n", 2) != 2) return 1;
    close(f);
    char *command[] = { argv[0], "mac", count, NULL };
    setenv("MAC_WINDOW_SOFTWARE", "1", 1);
    av_log_set_level(AV_LOG_QUIET);
    int fd = link_start(command);
    expect("the connection starts", fd >= 0);
    if (fd < 0) return 1;

    struct link_events e = until_closed(fd, 5000);
    expect("the Mac says what it shows", e.has_hello && e.hello.width == 1206 && e.hello.turn == 1 && is(e.title, "Demo"));
    expect("the window gets our notes and nothing else of ssh", is(e.note, "Starting Demo…"));
    expect("a lost connection ends with 255", e.closed && e.status == 255);

    link_again();
    e = until_closed(fd, 5000);
    expect("the Mac says why it ends", is(e.bye, "Demo was shut down on the Mac.") && e.closed && e.status == 0);

    link_again();
    e = until_closed(fd, 1500);
    expect("a Mac that says nothing more keeps the connection, and we know since when",
           e.has_hello && !e.closed && clock_ns() - link_heard() > 1000000000);
    // More than a pipe holds. It must not stop the window for good.
    static char much[1 << 18];
    uint64_t before = clock_ns();
    link_send(M_TEXT, much, sizeof much);
    expect("a Mac that takes nothing gets the connection ended", clock_ns() - before < 4000000000);
    e = until_closed(fd, 5000);
    expect("and the window hears of it", e.closed && e.status == 255);

    link_again();
    e = until_closed(fd, 5000);
    expect("something that isn't our stream ends", e.closed && !e.has_hello);
    unlink(count);

    expect("a is the key a", types('a', 1, 0x04, 0));
    expect("Z is shift and the key z, on any layout of the VM", types('Z', 1, 0x1D, MOD_SHIFT));
    expect("ö is option u and then o", types(0xF6, 2, 0x12, 0));
    expect("€ is option, shift and 2", types(0x20AC, 1, 0x1F, MOD_ALT | MOD_SHIFT));
    expect("a character without keys goes over the clipboard", types(0x1F600, 0, 0, 0));
    return failed;
}
