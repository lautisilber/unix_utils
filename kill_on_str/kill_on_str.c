/* kill_on_str.c
 *
 * Usage:
 *   producer | kill_on_str "PATTERN" | consumer
 *
 * Streams stdin to stdout unchanged (byte for byte, as it arrives), and
 * if PATTERN (a literal string) ever appears in the stream, kills the
 * *entire* pipeline (not just itself) by sending SIGTERM to its own
 * process group.
 *
 * This relies on the shell having put every process in the pipeline into a
 * single process group, which is standard behavior for a plain `a | b | c`
 * pipeline under job control (interactive shells, `set -m`). Without job
 * control the group may also contain the shell script itself.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BUFFER_SIZE 65536

/* Write all of buf[0..len) to stdout, waiting out EAGAIN. Returns 0 on
 * success, 1 if the downstream reader is gone, -1 on any other error. */
static int write_all(const char *buf, size_t len) {
    while (len > 0) {
        ssize_t w = write(STDOUT_FILENO, buf, len);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                // stdout is non-blocking and full: wait until writable
                struct pollfd pfd = { .fd = STDOUT_FILENO, .events = POLLOUT };
                poll(&pfd, 1, -1);
                continue;
            }
            if (errno == EPIPE) return 1;
            perror("write");
            return -1;
        }
        buf += w;
        len -= (size_t)w;
    }
    return 0;
}

static void help(FILE *out, const char *prog) {
    const char *slash = strrchr(prog, '/');
    if (slash) prog = slash + 1;
    fprintf(out,
        "usage: producer | %s <pattern> | consumer\n"
        "\n"
        "Passes stdin to stdout unchanged. If <pattern> (a literal string, not a\n"
        "regex) appears in the stream, SIGTERM is sent to this process's whole\n"
        "process group, which in a normal shell pipeline is every command in it.\n"
        "Exits 0 at EOF, 1 after a match, 2 on bad usage.\n"
        "\n"
        "Tips:\n"
        "  Scan stderr too:\n"
        "    cmd 2>&1 | %s <pattern>\n"
        "  Keep terminal colors (commands drop colors when piped; some have a flag\n"
        "  such as --color=always, or run the command on a pseudo-terminal):\n"
        "    macOS:  script -q /dev/null cmd | %s <pattern>\n"
        "    Linux:  script -qec 'cmd' /dev/null | %s <pattern>\n"
        "  Use it in a script: without job control the process group can include\n"
        "  the script itself, so start the script with `set -m`.\n"
        "  Output is block-buffered by many programs when piped, so a match can be\n"
        "  seen late; `stdbuf -oL cmd` or `python -u` help.\n",
        prog, prog, prog, prog);
}

int main(int argc, char *argv[]) {
    if (argc == 2 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)) {
        help(stdout, argv[0]);
        return 0;
    }
    if (argc != 2) {
        fprintf(stderr, "usage: %s <pattern>   (see --help)\n", argv[0]);
        return 2;
    }

    const char *needle = argv[1];
    const size_t needle_len = strlen(needle);
    if (needle_len == 0) {
        fprintf(stderr, "%s: pattern must not be empty\n", argv[0]);
        return 2;
    }

    // Don't die if the downstream reader (e.g. tee) has already exited;
    // we want to detect EPIPE ourselves and handle it.
    signal(SIGPIPE, SIG_IGN);

    // New data is read at buffer + needle_len, leaving room in front for the
    // last (needle_len - 1) bytes of the previous read, so a match that
    // straddles two reads is still found.
    char *buffer = (char *)calloc(1, needle_len + BUFFER_SIZE + 1);
    if (!buffer) {
        perror("malloc");
        return 1;
    }

    // carry_len = how many REAL bytes of carried-over data currently sit
    // in buffer[needle_len - carry_len .. needle_len). Starts at 0: on the
    // first read there is no prior data, so nothing is ever matched against
    // synthetic bytes.
    size_t carry_len = 0;

    for (;;) {
        ssize_t n = read(STDIN_FILENO, buffer + needle_len, BUFFER_SIZE);
        if (n < 0) {
            if (errno == EINTR) continue;
            perror("read");
            return 1;
        }
        if (n == 0) return 0; // EOF

        // forward first, so output is never held back by scanning
        int w = write_all(buffer + needle_len, (size_t)n);
        if (w > 0) return 0; // downstream gone: exit like cat, so the producer gets SIGPIPE
        if (w < 0) return 1;

        // Only the carried bytes plus the n bytes just read are valid data.
        char *window = buffer + needle_len - carry_len;
        const size_t window_len = carry_len + (size_t)n;
        if (memmem(window, window_len, needle, needle_len) != NULL) {
            fprintf(stderr, "kill_on_str: pattern \"%s\" matched, killing pipeline\n", needle);
            usleep(100000); // let downstream (e.g. tee) drain the pipe and flush before we kill it too
            kill(0, SIGTERM); // pgid 0 => our own process group
            return 1;
        }

        // Keep the last up-to-(needle_len-1) real bytes for the next read.
        carry_len = window_len < needle_len - 1 ? window_len : needle_len - 1;
        memmove(buffer + needle_len - carry_len, window + window_len - carry_len, carry_len);
    }
}
