// The guest's files, on the host (host_fs.h). GPL-3.0-or-later WITH the
// Madeira Converter Exception, version 1; see LICENSE-EXCEPTION.md.
//
// The guest kernel resolves symbolic links and ".." itself, so a path here is
// absolute, in the guest's namespace, and names the file itself. A path a
// link on the host would lead out of a mount is refused (O_NOFOLLOW, and
// realpath of the parent for what makes or removes names).
#include "host_fs.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#define MAX_MOUNTS 40
#define REMOVED_FILE ".madeira-removed"
#define ALIAS_FILE ".madeira-aliases"

// A sorted set of strings; with values, a map.
typedef struct { char **k, **v; size_t n, cap; } Set;
typedef struct { char *guest, *upper, *lower, *root; Set removed, alias; } Mount;
typedef struct { int fd; bool open, writable, lower; char *path; } Handle; // lower: still the read-only file; path: the guest's

static Mount mounts[MAX_MOUNTS];
static int nmounts;
static Handle *handles;
static size_t nhandles;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

// Darwin's error numbers are Linux's up to 34.
static int32_t lx(int e) {
  if (e <= 34) return e == EDEADLK ? -35 : -e;
  switch (e) {
  case EAGAIN: return -11;
  case ELOOP: return -40;
  case ENAMETOOLONG: return -36;
  case ENOTEMPTY: return -39;
  case EDQUOT: return -122;
  case ENOTSUP: case EOPNOTSUPP: return -95;
  case ENOSYS: return -38;
  case EOVERFLOW: return -75;
  case ESTALE: return -116;
  default: return -5;
  }
}

static size_t set_at(const Set *s, const char *k, bool *found) {
  size_t a = 0, b = s->n;
  while (a < b) {
    size_t m = (a + b) / 2;
    int c = strcmp(s->k[m], k);
    if (!c) { *found = true; return m; }
    if (c < 0) a = m + 1; else b = m;
  }
  *found = false;
  return a;
}
static bool set_has(const Set *s, const char *k) { bool f; set_at(s, k, &f); return f; }
static void set_add(Set *s, const char *k, const char *v) {
  bool f;
  size_t i = set_at(s, k, &f);
  if (f) return;
  if (s->n == s->cap) {
    s->cap = s->cap ? s->cap * 2 : 64;
    s->k = realloc(s->k, s->cap * sizeof *s->k);
    s->v = realloc(s->v, s->cap * sizeof *s->v);
  }
  memmove(s->k + i + 1, s->k + i, (s->n - i) * sizeof *s->k);
  memmove(s->v + i + 1, s->v + i, (s->n - i) * sizeof *s->v);
  s->k[i] = strdup(k);
  s->v[i] = v ? strdup(v) : NULL;
  s->n++;
}
static void set_del(Set *s, size_t i) {
  free(s->k[i]);
  free(s->v[i]);
  memmove(s->k + i, s->k + i + 1, (s->n - i - 1) * sizeof *s->k);
  memmove(s->v + i, s->v + i + 1, (s->n - i - 1) * sizeof *s->v);
  s->n--;
}
static void set_free(Set *s) {
  for (size_t i = 0; i < s->n; i++) { free(s->k[i]); free(s->v[i]); }
  free(s->k);
  free(s->v);
  memset(s, 0, sizeof *s);
}

// Lines of a file: each a key, or a key, a tab and a value.
static void set_read(Set *s, const char *path) {
  FILE *f = fopen(path, "r");
  if (!f) return;
  char *line = NULL;
  size_t cap = 0;
  ssize_t n;
  while ((n = getline(&line, &cap, f)) > 0) {
    if (line[n - 1] == '\n') line[--n] = 0;
    if (!n) continue;
    char *tab = strchr(line, '\t');
    if (tab) *tab = 0;
    set_add(s, line, tab ? tab + 1 : NULL);
  }
  free(line);
  fclose(f);
}

// What was removed of lower, written whole next to the file and moved over it.
static int save_removed(const Mount *m) {
  char to[PATH_MAX], tmp[PATH_MAX];
  snprintf(to, sizeof to, "%s/" REMOVED_FILE, m->upper);
  snprintf(tmp, sizeof tmp, "%s/" REMOVED_FILE ".new", m->upper);
  FILE *f = fopen(tmp, "w");
  if (!f) return errno;
  for (size_t i = 0; i < m->removed.n; i++) fprintf(f, "%s\n", m->removed.k[i]);
  if (fclose(f) || rename(tmp, to)) return errno;
  return 0;
}

int madeira_fs_mount(const char *guest, const char *upper, const char *lower, const char *root) {
  pthread_mutex_lock(&lock);
  int r = 0;
  if (nmounts == MAX_MOUNTS || !guest || guest[0] != '/' || (!upper && !lower)) {
    r = -22;
  } else {
    // (a game keeps hundreds of files open, and so does the page's storage)
    struct rlimit rl;
    if (!getrlimit(RLIMIT_NOFILE, &rl) && rl.rlim_cur < 8192) {
      rl.rlim_cur = rl.rlim_max < 8192 ? rl.rlim_max : 8192;
      setrlimit(RLIMIT_NOFILE, &rl);
    }
    Mount *m = &mounts[nmounts++];
    memset(m, 0, sizeof *m);
    m->guest = strdup(guest[1] ? guest : ""); // ("/" is every path's start: find)
    m->upper = upper ? strdup(upper) : NULL;
    m->lower = lower ? strdup(lower) : NULL;
    m->root = root ? strdup(root) : NULL;
    char p[PATH_MAX];
    if (upper && lower) { snprintf(p, sizeof p, "%s/" REMOVED_FILE, upper); set_read(&m->removed, p); }
    if (lower) { snprintf(p, sizeof p, "%s/" ALIAS_FILE, lower); set_read(&m->alias, p); }
  }
  pthread_mutex_unlock(&lock);
  return r;
}

void madeira_fs_reset(void) {
  pthread_mutex_lock(&lock);
  for (int i = 0; i < nmounts; i++) {
    free(mounts[i].guest); free(mounts[i].upper); free(mounts[i].lower); free(mounts[i].root);
    set_free(&mounts[i].removed);
    set_free(&mounts[i].alias);
  }
  nmounts = 0;
  for (size_t i = 0; i < nhandles; i++) if (handles[i].open) { close(handles[i].fd); free(handles[i].path); }
  free(handles);
  handles = NULL;
  nhandles = 0;
  pthread_mutex_unlock(&lock);
}

// The mount a guest path is in (the deepest), and the path below it ("" for
// the mount itself, else without a slash at its start).
static Mount *find(const char *g, const char **rel) {
  Mount *best = NULL;
  size_t len = 0;
  if (g[0] != '/' || strstr(g, "/../") || (strlen(g) >= 3 && !strcmp(g + strlen(g) - 3, "/.."))) return NULL;
  for (int i = 0; i < nmounts; i++) {
    size_t n = strlen(mounts[i].guest);
    if (n >= len && !strncmp(g, mounts[i].guest, n) && (!g[n] || g[n] == '/')) { best = &mounts[i]; len = n; }
  }
  if (best) *rel = g[len] ? g + len + 1 : "";
  return best;
}
static bool join(char *out, const char *dir, const char *rel) {
  return snprintf(out, PATH_MAX, rel[0] ? "%s/%s" : "%s%s", dir, rel) < PATH_MAX;
}
static bool ours(const char *rel) { return !strcmp(rel, REMOVED_FILE) || !strcmp(rel, REMOVED_FILE ".new") || !strcmp(rel, ALIAS_FILE); }

// Is rel, or a directory above it, removed from lower?
static bool removed(const Mount *m, const char *rel) {
  if (!m->removed.n) return false;
  char p[PATH_MAX];
  strlcpy(p, rel, sizeof p);
  for (;;) {
    if (set_has(&m->removed, p)) return true;
    char *s = strrchr(p, '/');
    if (!s) return false;
    *s = 0;
  }
}
// The host path of a file only lower has: itself or, stored elsewhere, its alias's.
static bool lower_path(const Mount *m, const char *rel, char *out, struct stat *st) {
  if (!m->lower || removed(m, rel) || !join(out, m->lower, rel)) return false;
  if (!lstat(out, st)) return true;
  bool f;
  size_t i = set_at(&m->alias, rel, &f);
  return f && m->root && m->alias.v[i] && join(out, m->root, m->alias.v[i]) && !lstat(out, st);
}
static bool upper_path(const Mount *m, const char *rel, char *out, struct stat *st) {
  return m->upper && join(out, m->upper, rel) && !lstat(out, st);
}
// Where the guest sees rel: 2 upper, 1 lower, 0 nowhere.
static int where(const Mount *m, const char *rel, char *out, struct stat *st) {
  return upper_path(m, rel, out, st) ? 2 : lower_path(m, rel, out, st) ? 1 : 0;
}

// The directories above rel in upper, made where only lower has them.
static int make_parents(const Mount *m, const char *rel) {
  char p[PATH_MAX], h[PATH_MAX];
  strlcpy(p, rel, sizeof p);
  for (char *s = strchr(p, '/'); s; s = strchr(s + 1, '/')) {
    *s = 0;
    struct stat st;
    if (!upper_path(m, p, h, &st)) {
      if (!lower_path(m, p, h, &st)) return ENOENT;
      if (!S_ISDIR(st.st_mode)) return ENOTDIR;
      if (!join(h, m->upper, p) || (mkdir(h, 0755) && errno != EEXIST)) return errno;
    } else if (!S_ISDIR(st.st_mode)) return ENOTDIR;
    *s = '/';
  }
  return 0;
}
// lower's file, copied to upper (complete before it has its name there).
static int copy_up(const Mount *m, const char *rel, bool contents) {
  char from[PATH_MAX], to[PATH_MAX], tmp[PATH_MAX];
  struct stat st;
  if (!lower_path(m, rel, from, &st)) return ENOENT;
  int e = make_parents(m, rel);
  if (e) return e;
  if (!join(to, m->upper, rel) || snprintf(tmp, sizeof tmp, "%s.madeira-copy", to) >= (int)sizeof tmp) return ENAMETOOLONG;
  int in = open(from, O_RDONLY), out = in < 0 ? -1 : open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
  if (out < 0) { e = errno; if (in >= 0) close(in); return e; }
  if (contents) {
    static uint8_t buf[1 << 20]; // (under the lock)
    for (ssize_t n; (n = read(in, buf, sizeof buf)) != 0;) {
      if (n < 0 || write(out, buf, (size_t)n) != n) { e = errno ? errno : EIO; break; }
    }
    struct timeval tv[2] = { { st.st_mtimespec.tv_sec, 0 }, { st.st_mtimespec.tv_sec, 0 } };
    futimes(out, tv);
  }
  close(in);
  if (close(out) && !e) e = errno;
  if (!e && rename(tmp, to)) e = errno;
  if (e) unlink(tmp);
  return e;
}
// lower's rel is no longer seen (and what lower has below it).
static int hide_lower(Mount *m, const char *rel) {
  char p[PATH_MAX];
  struct stat st;
  if (!lower_path(m, rel, p, &st)) return 0;
  size_t n = strlen(rel);
  for (size_t i = m->removed.n; i-- > 0;) if (!strncmp(m->removed.k[i], rel, n) && m->removed.k[i][n] == '/') set_del(&m->removed, i);
  set_add(&m->removed, rel, NULL);
  return save_removed(m);
}

typedef struct { uint8_t *p, *end; bool full; } Out;
static void put_entry(Out *o, const char *name, const struct stat *st, const char *target) {
  size_t nl = strlen(name), tl = target ? strlen(target) : 0;
  if (o->p + 32 + nl + tl > o->end) { o->full = true; return; }
  uint16_t mode = st->st_mode & 07777, a = (uint16_t)nl, b = (uint16_t)tl;
  uint64_t size = (uint64_t)st->st_size;
  int64_t t = (int64_t)st->st_mtimespec.tv_sec * 1000000000 + st->st_mtimespec.tv_nsec, born = (int64_t)st->st_birthtimespec.tv_sec * 1000000000 + st->st_birthtimespec.tv_nsec;
  o->p[0] = S_ISDIR(st->st_mode) ? 'd' : S_ISLNK(st->st_mode) ? 'l' : 'f';
  o->p[1] = 0;
  memcpy(o->p + 2, &mode, 2); memcpy(o->p + 4, &a, 2); memcpy(o->p + 6, &b, 2);
  memcpy(o->p + 8, &size, 8); memcpy(o->p + 16, &t, 8); memcpy(o->p + 24, &born, 8);
  memcpy(o->p + 32, name, nl);
  if (tl) memcpy(o->p + 32 + nl, target, tl);
  o->p += 32 + nl + tl;
}
static void put_dir(Out *o, const Mount *m, const char *rel, const char *host, bool upper, Set *seen) {
  DIR *d = opendir(host);
  if (!d) return;
  char h[PATH_MAX], sub[PATH_MAX], target[PATH_MAX];
  for (struct dirent *e; (e = readdir(d));) {
    if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || set_has(seen, e->d_name)) continue;
    snprintf(sub, sizeof sub, rel[0] ? "%s/%s" : "%s%s", rel, e->d_name);
    if (ours(sub) || (!upper && set_has(&m->removed, sub))) continue;
    struct stat st;
    if (!join(h, host, e->d_name) || lstat(h, &st)) continue;
    if (!S_ISDIR(st.st_mode) && !S_ISREG(st.st_mode) && !S_ISLNK(st.st_mode)) continue;
    ssize_t n = S_ISLNK(st.st_mode) ? readlink(h, target, sizeof target - 1) : 0;
    target[n > 0 ? n : 0] = 0;
    put_entry(o, e->d_name, &st, n > 0 ? target : NULL);
    set_add(seen, e->d_name, NULL);
  }
  closedir(d);
}
static int32_t do_readdir(const char *g, uint8_t *resp, uint32_t cap) {
  const char *rel;
  Mount *m = find(g, &rel);
  if (!m) return -2;
  char h[PATH_MAX];
  struct stat st;
  int w = where(m, rel, h, &st);
  if (!w) return -2;
  if (!S_ISDIR(st.st_mode)) return -20;
  Out o = { resp, resp + cap, false };
  Set seen = { 0 };
  if (w == 2) put_dir(&o, m, rel, h, true, &seen);
  if (m->lower && !removed(m, rel)) {
    if (join(h, m->lower, rel)) put_dir(&o, m, rel, h, false, &seen);
    // (its files stored elsewhere)
    char pre[PATH_MAX];
    snprintf(pre, sizeof pre, rel[0] ? "%s/" : "%s", rel);
    size_t n = strlen(pre);
    bool f;
    for (size_t i = set_at(&m->alias, pre, &f); i < m->alias.n && !strncmp(m->alias.k[i], pre, n); i++) {
      const char *name = m->alias.k[i] + n;
      if (strchr(name, '/') || set_has(&seen, name) || set_has(&m->removed, m->alias.k[i])) continue;
      if (!m->root || !m->alias.v[i] || !join(h, m->root, m->alias.v[i]) || lstat(h, &st)) continue;
      put_entry(&o, name, &st, NULL);
      set_add(&seen, name, NULL);
    }
  }
  set_free(&seen);
  return o.full ? -75 : (int32_t)(o.p - resp);
}

static Handle *handle(uint64_t h) { return h && h <= nhandles && handles[h - 1].open ? &handles[h - 1] : NULL; }
static int32_t do_open(const char *g, uint32_t flags, uint32_t mode, uint8_t *resp, uint32_t cap) {
  const char *rel;
  Mount *m = find(g, &rel);
  if (!m) return -2;
  if (ours(rel)) return -13;
  if (cap < 24) return -75;
  char h[PATH_MAX];
  struct stat st;
  int w = where(m, rel, h, &st);
  bool wr = flags & MADEIRA_FS_OPEN_WRITE;
  if (w && S_ISDIR(st.st_mode)) return -21;
  if (w && S_ISLNK(st.st_mode)) return -40;
  if (w && (flags & MADEIRA_FS_OPEN_CREATE) && (flags & MADEIRA_FS_OPEN_EXCL)) return -17;
  if (!w && !(flags & MADEIRA_FS_OPEN_CREATE)) return -2;
  if ((wr || !w) && !m->upper) return -30;
  int fd = -1, e = 0;
  if (!w) {
    if ((e = make_parents(m, rel))) return lx(e);
    if (!join(h, m->upper, rel)) return -36;
    fd = open(h, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, (mode & 0777) | 0600);
    wr = true;
  } else {
    if (w == 1 && wr && (flags & MADEIRA_FS_OPEN_TRUNC)) { // (nothing of it is kept: no copy)
      if ((e = copy_up(m, rel, false))) return lx(e);
      w = 2;
      join(h, m->upper, rel);
    }
    fd = open(h, (wr && w == 2 ? O_RDWR : O_RDONLY) | O_NOFOLLOW);
    // (a file made read-only by the guest or a download is still its owner's)
    if (fd < 0 && errno == EACCES && wr && w == 2 && !chmod(h, (st.st_mode & 0777) | 0600)) fd = open(h, O_RDWR | O_NOFOLLOW);
    if (fd >= 0 && wr && w == 2 && (flags & MADEIRA_FS_OPEN_TRUNC) && ftruncate(fd, 0)) { e = errno; close(fd); return lx(e); }
  }
  if (fd < 0 || fstat(fd, &st)) { e = errno; if (fd >= 0) close(fd); return lx(e); }
  size_t i = 0;
  while (i < nhandles && handles[i].open) i++;
  if (i == nhandles) {
    handles = realloc(handles, (nhandles += 64) * sizeof *handles);
    memset(handles + i, 0, 64 * sizeof *handles);
  }
  handles[i] = (Handle) { fd, true, wr, w == 1, strdup(g) };
  uint64_t out[3] = { i + 1, (uint64_t)st.st_size, (uint64_t)st.st_mtimespec.tv_sec * 1000000000 + (uint64_t)st.st_mtimespec.tv_nsec };
  memcpy(resp, out, 24);
  return 24;
}
// A handle about to be written: a lower file's becomes upper's copy.
static int writable(Handle *h) {
  if (!h->writable) return EBADF;
  if (!h->lower) return 0;
  const char *rel;
  Mount *m = find(h->path, &rel);
  if (!m) return ENOENT;
  char p[PATH_MAX];
  struct stat st;
  int e = 0;
  if (!upper_path(m, rel, p, &st) && (e = copy_up(m, rel, true))) return e;
  int fd = join(p, m->upper, rel) ? open(p, O_RDWR | O_NOFOLLOW) : -1;
  if (fd < 0) return errno;
  dup2(fd, h->fd);
  close(fd);
  h->lower = false;
  return 0;
}

static int32_t do_remove(const char *g, bool dir) {
  const char *rel;
  Mount *m = find(g, &rel);
  if (!m) return -2;
  if (!rel[0]) return -16;
  if (!m->upper) return -30;
  char h[PATH_MAX];
  struct stat st;
  int w = where(m, rel, h, &st), e;
  if (!w) return -2;
  if (dir != S_ISDIR(st.st_mode)) return dir ? -20 : -21;
  if (dir) { // (empty, as the guest sees it)
    static uint8_t buf[1 << 16];
    int32_t n = do_readdir(g, buf, sizeof buf);
    if (n) return n > 0 || n == -75 ? -39 : n;
  }
  if (w == 2 && (dir ? rmdir(h) : unlink(h))) return lx(errno);
  return (e = hide_lower(m, rel)) ? lx(e) : 0;
}
// All of lower's directory rel into upper, before it moves.
static int copy_tree(const Mount *m, const char *rel) {
  char h[PATH_MAX], sub[PATH_MAX];
  struct stat st;
  int e = 0;
  if (!lower_path(m, rel, h, &st)) return 0;
  if (!S_ISDIR(st.st_mode)) return upper_path(m, rel, h, &st) ? 0 : copy_up(m, rel, true);
  char u[PATH_MAX];
  if ((e = make_parents(m, rel)) || !join(u, m->upper, rel) || (mkdir(u, 0755) && errno != EEXIST)) return e ? e : errno;
  uint8_t *buf = malloc(1 << 20);
  char g[PATH_MAX];
  snprintf(g, sizeof g, "%s/%s", m->guest, rel);
  int32_t n = do_readdir(g, buf, 1 << 20);
  for (uint8_t *p = buf; !e && n > 0 && p < buf + n;) {
    uint16_t nl, tl;
    memcpy(&nl, p + 4, 2);
    memcpy(&tl, p + 6, 2);
    snprintf(sub, sizeof sub, "%s/%.*s", rel, nl, (char *)p + 24);
    e = copy_tree(m, sub);
    p += 24 + nl + tl;
  }
  free(buf);
  return n < 0 ? EOVERFLOW : e;
}
static int32_t do_rename(const char *a, const char *b) {
  const char *ra, *rb;
  Mount *m = find(a, &ra), *mb = find(b, &rb);
  if (!m || !mb) return -2;
  if (m != mb) return -18;
  if (!ra[0] || !rb[0]) return -16;
  if (!m->upper) return -30;
  if (ours(ra) || ours(rb)) return -13;
  char ha[PATH_MAX], hb[PATH_MAX];
  struct stat sa, sb;
  int wa = where(m, ra, ha, &sa), wb = where(m, rb, hb, &sb), e;
  if (!wa) return -2;
  if (wb && S_ISDIR(sb.st_mode)) {
    if (!S_ISDIR(sa.st_mode)) return -21;
    int32_t r = do_remove(b, true); // (only over an empty one)
    if (r) return r;
  }
  if (m->lower && (e = copy_tree(m, ra))) return lx(e);
  if ((e = make_parents(m, rb))) return lx(e);
  if (!join(ha, m->upper, ra) || !join(hb, m->upper, rb)) return -36;
  if (rename(ha, hb)) return lx(errno);
  for (size_t i = 0, n = strlen(a); i < nhandles; i++) { // (what's open has moved too: a later copy-up goes to its new name)
    Handle *h = &handles[i];
    if (!h->open || strncmp(h->path, a, n) || (h->path[n] && h->path[n] != '/')) continue;
    char p[PATH_MAX];
    snprintf(p, sizeof p, "%s%s", b, h->path + n);
    free(h->path);
    h->path = strdup(p);
  }
  return (e = hide_lower(m, ra)) ? lx(e) : 0;
}

int32_t madeira_fs_call(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap) {
  if (len < 32) return -22;
  uint32_t op, flags;
  uint64_t a, b, c;
  memcpy(&op, req, 4); memcpy(&flags, req + 4, 4);
  memcpy(&a, req + 8, 8); memcpy(&b, req + 16, 8); memcpy(&c, req + 24, 8);
  const uint8_t *body = req + 32;
  uint32_t n = len - 32;
  // (paths: NUL-terminated copies)
  char p[PATH_MAX], q[PATH_MAX];
  p[0] = q[0] = 0;
  if (op != MADEIRA_FS_WRITE && n) {
    size_t l = strnlen((const char *)body, n);
    if (l >= sizeof p) return -36;
    memcpy(p, body, l);
    p[l] = 0;
    if (l + 1 < n) {
      size_t l2 = strnlen((const char *)body + l + 1, n - l - 1);
      if (l2 >= sizeof q) return -36;
      memcpy(q, body + l + 1, l2);
      q[l2] = 0;
    }
  }
  char h[PATH_MAX];
  const char *rel;
  struct stat st;
  Mount *m;
  Handle *f;
  int32_t r = 0;
  int e;
  pthread_mutex_lock(&lock);
  switch (op) {
  case MADEIRA_FS_MOUNTS: {
    uint32_t at = 0;
    for (int i = 0; i < nmounts; i++) {
      const char *g = mounts[i].guest[0] ? mounts[i].guest : "/";
      uint32_t l = (uint32_t)strlen(g) + 1;
      if (at + l > cap) { r = -75; goto out; }
      memcpy(resp + at, g, l);
      at += l;
    }
    r = (int32_t)at;
    break;
  }
  case MADEIRA_FS_READDIR: r = do_readdir(p, resp, cap); break;
  case MADEIRA_FS_OPEN: r = do_open(p, flags, (uint32_t)a, resp, cap); break;
  case MADEIRA_FS_READ: {
    if (!(f = handle(a))) { r = -9; break; }
    size_t want = c < cap ? (size_t)c : cap, got = 0;
    while (got < want) {
      ssize_t k = pread(f->fd, resp + got, want - got, (off_t)(b + got));
      if (k < 0 && errno == EINTR) continue;
      if (k < 0) { r = lx(errno); break; }
      if (!k) break;
      got += (size_t)k;
    }
    if (!r) r = (int32_t)got;
    break;
  }
  case MADEIRA_FS_WRITE: {
    if (!(f = handle(a))) { r = -9; break; }
    if ((e = writable(f))) { r = lx(e); break; }
    for (uint32_t done = 0; done < n;) {
      ssize_t k = pwrite(f->fd, body + done, n - done, (off_t)(b + done));
      if (k < 0 && errno == EINTR) continue;
      if (k <= 0) { r = k ? lx(errno) : -28; break; }
      done += (uint32_t)k;
    }
    break;
  }
  case MADEIRA_FS_TRUNCATE:
    if (!(f = handle(a))) r = -9;
    else if ((e = writable(f))) r = lx(e);
    else if (ftruncate(f->fd, (off_t)b)) r = lx(errno);
    break;
  case MADEIRA_FS_CLOSE:
    if (!(f = handle(a))) { r = -9; break; }
    close(f->fd);
    free(f->path);
    memset(f, 0, sizeof *f);
    break;
  case MADEIRA_FS_MKDIR:
    if (!(m = find(p, &rel))) r = -2;
    else if (where(m, rel, h, &st)) r = -17;
    else if (!m->upper) r = -30;
    else if ((e = make_parents(m, rel))) r = lx(e);
    else if (!join(h, m->upper, rel) || mkdir(h, ((mode_t)a & 0777) | 0700)) r = lx(errno);
    break;
  case MADEIRA_FS_RMDIR: r = do_remove(p, true); break;
  case MADEIRA_FS_UNLINK: r = do_remove(p, false); break;
  case MADEIRA_FS_RENAME: r = do_rename(p, q); break;
  case MADEIRA_FS_SYMLINK: // (p: the target, as the guest means it; q: the link)
    if (!(m = find(q, &rel))) r = -2;
    else if (where(m, rel, h, &st)) r = -17;
    else if (!m->upper) r = -30;
    else if ((e = make_parents(m, rel))) r = lx(e);
    else if (!join(h, m->upper, rel) || symlink(p, h)) r = lx(errno);
    break;
  case MADEIRA_FS_LINK: {
    const char *rq;
    Mount *mq;
    char hq[PATH_MAX];
    if (!(m = find(p, &rel)) || !(mq = find(q, &rq))) r = -2;
    else if (m != mq) r = -18;
    else if (!m->upper) r = -30;
    else if (where(m, rq, hq, &st)) r = -17;
    else if (!(e = where(m, rel, h, &st))) r = -2;
    else if (e == 1 && (e = copy_up(m, rel, true))) r = lx(e);
    else if ((e = make_parents(m, rq))) r = lx(e);
    else if (!join(h, m->upper, rel) || !join(hq, m->upper, rq) || link(h, hq)) r = lx(errno);
    break;
  }
  case MADEIRA_FS_UTIME: {
    if (!(m = find(p, &rel))) { r = -2; break; }
    int w = where(m, rel, h, &st);
    if (!w) { r = -2; break; }
    if (w == 1) break; // (lower's times stay; the guest remembers its own)
    struct timeval tv[2] = { { (time_t)(a / 1000000000), (suseconds_t)(a % 1000000000 / 1000) } };
    tv[1] = tv[0];
    if (lutimes(h, tv)) r = lx(errno);
    break;
  }
  case MADEIRA_FS_STATFS: {
    struct statfs s;
    if (!(m = find(p, &rel))) { r = -2; break; }
    if (statfs(m->upper ? m->upper : m->lower, &s)) { r = lx(errno); break; }
    uint64_t o[5] = { s.f_bsize, s.f_blocks, s.f_bavail, s.f_files, s.f_ffree };
    if (cap < sizeof o) { r = -75; break; }
    memcpy(resp, o, sizeof o);
    r = sizeof o;
    break;
  }
  default: r = -38;
  }
out:
  pthread_mutex_unlock(&lock);
  return r;
}
