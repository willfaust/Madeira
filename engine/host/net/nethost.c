/* The guest's network for tools/linuxrun.js and tools/webserve.js on a Mac:
 * net_host.c in a process of its own, spoken to through four named pipes
 * (Node reads and writes those synchronously, as the kernel worker must).
 *   nethost requests answers waits events
 * On each a u32 length, then that many bytes; a negative length is an errno.
 * Ends when the first pipe closes. */
#include "net_host.h"
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define SIZE (1u << 20 | 16u)

static int get(int fd, void *p, size_t n) {
    for (size_t o = 0; o < n;) {
        ssize_t k = read(fd, (char *)p + o, n - o);
        if (k <= 0) return -1;
        o += (size_t)k;
    }
    return 0;
}
static int put(int fd, const void *p, size_t n) {
    for (size_t o = 0; o < n;) {
        ssize_t k = write(fd, (const char *)p + o, n - o);
        if (k <= 0) return -1;
        o += (size_t)k;
    }
    return 0;
}

struct side { const char *in, *out; int32_t (*f)(const uint8_t *, uint32_t, uint8_t *, uint32_t); };
static void *serve(void *arg) {
    const struct side *s = arg;
    int in = open(s->in, O_RDONLY), out = open(s->out, O_WRONLY);
    uint8_t *req = malloc(SIZE), *resp = malloc(SIZE + 4);
    uint32_t len;
    while (!get(in, &len, 4) && len <= SIZE && !get(in, req, len)) {
        *(int32_t *)(void *)resp = s->f(req, len, resp + 4, SIZE);
        int32_t n = *(int32_t *)(void *)resp;
        if (put(out, resp, 4 + (size_t)(n > 0 ? n : 0))) break;
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 5) { fprintf(stderr, "usage: nethost requests answers waits events (named pipes)\n"); return 2; }
    const char *alias = getenv("NET_LOOPBACK_ALIAS");
    if (alias) net_loopback_alias(alias);
    struct side waits = { argv[3], argv[4], net_wait }, requests = { argv[1], argv[2], net_request };
    pthread_t t;
    pthread_create(&t, NULL, serve, &waits);
    serve(&requests);
    return 0;
}
