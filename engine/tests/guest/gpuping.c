/* Round trips through the GPU channel (fexwasm syscall 0x46574420: the page's
 * GPU worker to the app, which answers with the request): average microseconds
 * for a few request sizes, and that the answer came back intact. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>

static double now_us(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}

int main(int argc, char **argv) {
    static unsigned char req[1 << 20], resp[1 << 20];
    int sizes[] = { 16, 4096, 65536, 1 << 20 };
    for (unsigned i = 0; i < sizeof req; i++) req[i] = (unsigned char)(i * 7 + 3);
    for (int s = 0; s < 4; s++) {
        int n = sizes[s] >= 65536 ? 50 : 1000, bad = 0;
        long r = syscall(0x46574420, req, sizes[s], resp, sizeof resp);
        if (r < 0) { printf("gpuping: the channel says %ld\n", r); return 1; }
        double t0 = now_us();
        for (int k = 0; k < n; k++) {
            r = syscall(0x46574420, req, sizes[s], resp, sizeof resp);
            if (r != sizes[s] || memcmp(req, resp, sizes[s])) bad++;
        }
        double dt = now_us() - t0;
        printf("gpuping: %7d bytes: %8.1f us per round trip (%d calls, %d bad)\n", sizes[s], dt / n, n, bad);
    }
    return 0;
}
