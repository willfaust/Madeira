// The app's side of the guest's files (host/fs) as a program, for running the
// engine on a Mac: requests from one fifo, answers to another, each with its
// length (or -errno) in 4 bytes before it. (tools/linuxrun.js, FEXWASM_APPFS)
//   hostd IN OUT guest upper lower root [guest upper lower root ...]   (- for none)
#include "../host/fs/host_fs.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static int all(int fd, uint8_t *p, size_t n, int wr) {
  while (n) {
    ssize_t k = wr ? write(fd, p, n) : read(fd, p, n);
    if (k <= 0) return 0;
    p += k;
    n -= (size_t)k;
  }
  return 1;
}
int main(int argc, char **argv) {
  if (argc < 7) return 2;
  int in = open(argv[1], O_RDONLY), out = open(argv[2], O_WRONLY);
#define OPT(i) (strcmp(argv[i], "-") ? argv[i] : NULL)
  for (int i = 3; i + 3 < argc; i += 4) if (madeira_fs_mount(argv[i], OPT(i + 1), OPT(i + 2), OPT(i + 3))) return 3;
  uint32_t cap = 16 << 20;
  uint8_t *req = malloc(cap), *resp = malloc(cap);
  for (uint32_t n; all(in, (uint8_t *)&n, 4, 0) && n <= cap && all(in, req, n, 0);) {
    int32_t r = madeira_fs_call(req, n, resp, cap);
    if (!all(out, (uint8_t *)&r, 4, 1) || (r > 0 && !all(out, resp, (size_t)r, 1))) break;
  }
  return 0;
}
