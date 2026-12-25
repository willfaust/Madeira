// The guest's files, on the host: what the guest kernel (engine/kernel/linux/
// vfs_app.js) asks for through its channel. GPL-3.0-or-later WITH the Madeira
// Converter Exception, version 1; see LICENSE-EXCEPTION.md.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// A guest directory and what is behind it. upper: a host directory the guest
// reads and writes (null: none, the mount is read-only). lower: a read-only
// host directory seen under it (null: none), as Wine's own files are under a
// prefix: a file only there is copied to upper when the guest first writes to
// it, and one the guest deletes is remembered in upper/.madeira-removed.
// lower may have a file .madeira-aliases, lines of "path<TAB>path in root":
// files it has that are stored once, elsewhere under `root`.
// Mounts are set before the guest starts. 0, or -errno (Linux's).
int madeira_fs_mount(const char *guest, const char *upper, const char *lower, const char *root);
// No mounts, every file closed (a session is over).
void madeira_fs_reset(void);

// One request: { u32 op, u32 flags, u64 a, u64 b, u64 c } and its bytes ->
// the response's length, or -errno (Linux's). One thread at a time.
enum {
  MADEIRA_FS_MOUNTS = 64, // -> the mounts' guest paths, '\0' after each
  MADEIRA_FS_READDIR,     // path -> entries: { u8 type (d f l), u8 0, u16 mode, u16 name length, u16 target length, u64 size, i64 mtime ns, name, target }
  MADEIRA_FS_OPEN,        // path; flags: OPEN_*; a: mode -> { u64 handle, u64 size, i64 mtime ns }
  MADEIRA_FS_READ,        // a: handle, b: offset, c: length -> the bytes
  MADEIRA_FS_WRITE,       // a: handle, b: offset; the bytes -> nothing
  MADEIRA_FS_TRUNCATE,    // a: handle, b: size
  MADEIRA_FS_CLOSE,       // a: handle
  MADEIRA_FS_MKDIR,       // path; a: mode
  MADEIRA_FS_RMDIR,       // path
  MADEIRA_FS_UNLINK,      // path
  MADEIRA_FS_RENAME,      // path '\0' path
  MADEIRA_FS_SYMLINK,     // target '\0' path
  MADEIRA_FS_LINK,        // path '\0' path
  MADEIRA_FS_UTIME,       // path; a: mtime ns
  MADEIRA_FS_STATFS,      // path -> { u64 block size, u64 blocks, u64 free, u64 files, u64 files free }
  MADEIRA_FS_END
};
enum { MADEIRA_FS_OPEN_WRITE = 1, MADEIRA_FS_OPEN_CREATE = 2, MADEIRA_FS_OPEN_EXCL = 4, MADEIRA_FS_OPEN_TRUNC = 8 };
int32_t madeira_fs_call(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);

#ifdef __cplusplus
}
#endif
