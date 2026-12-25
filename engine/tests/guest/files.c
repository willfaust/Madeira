// The guest's files as programs use them, in the directory given: made,
// written, read back, renamed over each other, removed while open, listed,
// linked, cut and grown; then what a read-only layer below shows (a file
// "lower/base.txt" and "lower/gone.txt", if they're there).
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <unistd.h>
static int bad;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s (errno %d)\n", __LINE__, #c, errno); bad++; } } while (0)
static int names(const char *d, char *out) {
  DIR *p = opendir(d);
  int n = 0;
  out[0] = 0;
  if (!p) return -1;
  for (struct dirent *e; (e = readdir(p));) if (e->d_name[0] != '.') { n++; strcat(strcat(out, e->d_name), " "); }
  closedir(p);
  return n;
}
static int put(const char *p, const char *s) {
  int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return -1;
  int r = (int)write(fd, s, strlen(s));
  close(fd);
  return r;
}
static const char *get(const char *p) {
  static char b[4096];
  int fd = open(p, O_RDONLY);
  if (fd < 0) return "(none)";
  int n = (int)read(fd, b, sizeof b - 1);
  close(fd);
  b[n < 0 ? 0 : n] = 0;
  return b;
}
int main(int argc, char **argv) {
  char list[4096], b[64];
  struct stat st;
  if (argc < 2 || chdir(argv[1])) return 2;
  CHECK(!mkdir("a", 0755));
  CHECK(mkdir("a", 0755) && errno == EEXIST);
  CHECK(put("a/one.txt", "hello") == 5);
  CHECK(!strcmp(get("a/one.txt"), "hello"));
  CHECK(open("a/one.txt", O_CREAT | O_EXCL | O_RDWR, 0644) < 0 && errno == EEXIST);
  CHECK(open("a/none", O_RDONLY) < 0 && errno == ENOENT);
  CHECK(open("a/one.txt/x", O_RDONLY) < 0 && errno == ENOTDIR);
  // appended, at places, with a hole
  int fd = open("a/one.txt", O_RDWR | O_APPEND);
  CHECK(write(fd, " world", 6) == 6);
  close(fd);
  CHECK(!strcmp(get("a/one.txt"), "hello world"));
  fd = open("a/two.bin", O_RDWR | O_CREAT, 0600);
  CHECK(pwrite(fd, "end", 3, 100000) == 3);
  CHECK(!fstat(fd, &st) && st.st_size == 100003);
  memset(b, 1, sizeof b);
  CHECK(pread(fd, b, 8, 50000) == 8 && !b[0] && !b[7]);
  CHECK(pread(fd, b, 8, 99998) == 5 && b[2] == 'e');
  CHECK(!ftruncate(fd, 10) && !fstat(fd, &st) && st.st_size == 10);
  CHECK(!ftruncate(fd, 20) && pread(fd, b, 20, 0) == 20);
  // two descriptors see each other's writes
  int f2 = open("a/two.bin", O_RDONLY);
  CHECK(pread(f2, b, 4, 0) == 4);
  CHECK(pwrite(fd, "abcd", 4, 0) == 4 && pread(f2, b, 4, 0) == 4 && !memcmp(b, "abcd", 4));
  // removed and replaced while open
  CHECK(!unlink("a/two.bin") && access("a/two.bin", F_OK) && errno == ENOENT);
  CHECK(put("a/two.bin", "new") == 3);
  CHECK(pread(f2, b, 4, 0) == 4 && !memcmp(b, "abcd", 4));
  CHECK(pwrite(fd, "WXYZ", 4, 0) == 4 && !strcmp(get("a/two.bin"), "new"));
  close(fd);
  close(f2);
  // renamed: over a file, a directory with files, and what's open in it
  CHECK(put("a/tmp", "saved") == 5 && !rename("a/tmp", "a/one.txt") && !strcmp(get("a/one.txt"), "saved"));
  fd = open("a/one.txt", O_RDWR);
  CHECK(!rename("a", "b") && access("a", F_OK));
  CHECK(pwrite(fd, "SAVED", 5, 0) == 5);
  close(fd);
  CHECK(!strcmp(get("b/one.txt"), "SAVED"));
  CHECK(rmdir("b") && errno == ENOTEMPTY);
  CHECK(rename("b", "b/c") && errno == EINVAL);
  CHECK(names("b", list) == 2 && strstr(list, "one.txt ") && strstr(list, "two.bin "));
  // links
  CHECK(!symlink("one.txt", "b/link") && !strcmp(get("b/link"), "SAVED"));
  CHECK(readlink("b/link", b, sizeof b) == 7);
  CHECK(!lstat("b/link", &st) && S_ISLNK(st.st_mode));
  CHECK(!unlink("b/link") && !strcmp(get("b/one.txt"), "SAVED"));
  // big, in one write, and mapped
  size_t big = 40 << 20;
  unsigned *m = mmap(0, big, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  for (size_t i = 0; i < big / 4; i++) m[i] = (unsigned)(i * 2654435761u);
  fd = open("b/big.bin", O_RDWR | O_CREAT | O_TRUNC, 0644);
  size_t done = 0;
  for (ssize_t k; done < big && (k = write(fd, (char *)m + done, big - done)) > 0;) done += (size_t)k;
  CHECK(done == big);
  unsigned *f = mmap(0, big, PROT_READ, MAP_PRIVATE, fd, 0);
  CHECK(f != MAP_FAILED && !memcmp(f, m, big));
  munmap(f, big);
  // (shared and written through the mapping)
  f = mmap(0, 65536, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 65536);
  CHECK(f != MAP_FAILED);
  f[1] = 0x12345678;
  CHECK(!msync(f, 65536, MS_SYNC));
  munmap(f, 65536);
  unsigned w = 0;
  CHECK(pread(fd, &w, 4, 65540) == 4 && w == 0x12345678);
  close(fd);
  struct timespec ts[2] = { { 1000000000, 0 }, { 1000000000, 0 } };
  CHECK(!utimensat(AT_FDCWD, "b/one.txt", ts, 0) && !stat("b/one.txt", &st) && st.st_mtime == 1000000000);
  struct statfs s;
  CHECK(!statfs(".", &s) && s.f_bavail > 0);
  // the read-only layer
  if (!access("lower/base.txt", F_OK)) {
    CHECK(!strcmp(get("lower/base.txt"), "base"));
    CHECK(put("lower/added.txt", "mine") == 4);
    fd = open("lower/base.txt", O_RDWR);
    CHECK(pwrite(fd, "B", 1, 0) == 1);
    close(fd);
    CHECK(!strcmp(get("lower/base.txt"), "Base"));
    CHECK(!unlink("lower/gone.txt") && access("lower/gone.txt", F_OK));
    CHECK(!strcmp(get("lower/elsewhere.txt"), "elsewhere"));
    CHECK(!rename("lower/dir", "lower/moved") && !strcmp(get("lower/moved/in.txt"), "in"));
    CHECK(names("lower", list) == 4);
    printf("lower: %s\n", list);
  }
  puts(bad ? "FAIL" : "PASS");
  return bad != 0;
}
