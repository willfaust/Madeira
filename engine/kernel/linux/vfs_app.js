// The guest's files as the app keeps them: directories of the app's
// (engine/host/fs), mounted in the guest's tree, whose names are read when
// the guest first looks in them, and whose files are read and written there,
// each request a round trip to the app of some microseconds. Everything else
// (/tmp, sockets, what no mount covers) is in memory, as in vfs_web.js.
//
// The app may change files between sessions, not during one: what a
// directory held when it was read is taken to be all, until refresh().
'use strict';

const { E, O } = require('./abi.js');
const { KError } = require('./kernel.js');
const { WebVfs } = require('./vfs_web.js');

const fail = (c) => { throw new KError(c); };
const OP = { MOUNTS: 64, READDIR: 65, OPEN: 66, READ: 67, WRITE: 68, TRUNCATE: 69, CLOSE: 70, MKDIR: 71, RMDIR: 72, UNLINK: 73, RENAME: 74, SYMLINK: 75, LINK: 76, UTIME: 77, STATFS: 78 };
const OPEN_WRITE = 1, OPEN_CREATE = 2, OPEN_EXCL = 4, OPEN_TRUNC = 8;
const BLOCK = 0x1_0000; // (what a small read brings along; the last block of each open file is kept)
const enc = new TextEncoder(), dec = new TextDecoder();
const dirname = (p) => p.slice(0, p.lastIndexOf('/')) || '/';
const basename = (p) => p.slice(p.lastIndexOf('/') + 1);
const ms = (ns) => ns / 1000000n * 1000000n; // (now() has no more: a file written at once isn't older than itself)

class AppVfs extends WebVfs {
  // host: { call(op, flags, a, b, c, bytes) -> length or -errno, resp: Uint8Array the response is in, max: the most bytes a request takes }
  constructor(host, uid, gid) {
    super([], () => fail(E.NOENT), uid, gid);
    this.host = host;
    this.calls = 0;
    this.mounts = dec.decode(this.resp(this.ask(OP.MOUNTS))).split('\0').filter(Boolean);
    for (const d of ['/tmp', '/proc', '/dev', '/sys', '/run', '/root']) this.add(d, 'd', 0o755, 0, Date.now());
    for (const m of this.mounts) this.mount(m);
  }
  mount(p) {
    const n = p === '/' ? this.nodes.get('/') : this.add(p, 'd', 0o755, 0, Date.now());
    n.live = n.lazy = true;
  }
  // -> the response's length; an error is the guest's
  ask(op, flags = 0, a = 0, b = 0, c = 0, bytes) {
    this.calls++;
    const r = this.host.call(op, flags, a, b, c, bytes);
    if (r < 0) fail(-r);
    return r;
  }
  resp(n) { return this.host.resp.slice(0, n); } // (a copy: it's shared memory)
  path1(p) { return enc.encode(p); }
  path2(a, b) { return enc.encode(a + '\0' + b); }

  at(p) {
    const n = this.nodes.get(p);
    if (n || p === '/') return n;
    const parent = this.at(dirname(p));
    if (!parent || !parent.lazy) return undefined;
    this.fill(dirname(p), parent);
    return this.nodes.get(p);
  }
  // The names in a directory of the app's.
  fill(p, n) {
    n.lazy = false;
    const b = this.resp(this.ask(OP.READDIR, 0, 0, 0, 0, this.path1(p))), dv = new DataView(b.buffer), pre = p === '/' ? '/' : p + '/';
    for (let o = 0; o < b.length;) {
      const nl = dv.getUint16(o + 4, true), tl = dv.getUint16(o + 6, true), type = String.fromCharCode(b[o]);
      const name = dec.decode(b.subarray(o + 32, o + 32 + nl)), q = pre + name;
      if (!this.nodes.has(q)) { // (a mount below, or a file in memory, stays)
        this.nodes.set(q, {
          type, mode: dv.getUint16(o + 2, true) & 0o7777, size: Number(dv.getBigUint64(o + 8, true)), ino: this.nextIno++, mtimeNs: dv.getBigInt64(o + 16, true), birthNs: ms(dv.getBigInt64(o + 24, true)),
          target: tl ? dec.decode(b.subarray(o + 32 + nl, o + 32 + nl + tl)) : undefined, data: null, remote: false, nlink: 1,
          children: type === 'd' ? new Set() : null, live: true, lazy: type === 'd',
        });
        n.children.add(name);
      }
      o += 32 + nl + tl;
    }
  }
  // The app changed files under p: what is known below it is forgotten, but for files that are open.
  refresh(p) {
    const n = this.nodes.get(p);
    if (!n || !n.live || n.type !== 'd' || n.lazy) return;
    for (const c of [...n.children]) {
      const q = (p === '/' ? '' : p) + '/' + c, k = this.nodes.get(q);
      if (this.mounts.includes(q) || !k.live || k.opens) continue;
      if (k.type === 'd') {
        this.refresh(q);
        if (k.children.size) continue; // (something below is open, or a mount)
      }
      this.nodes.delete(q);
      n.children.delete(c);
    }
    n.lazy = true;
  }

  // --- contents ---
  // An open file's handle in the app (a read-only one is had at the first read).
  handle(n, p, flags = 0, mode = 0) {
    if (n && n.h && !(flags & OPEN_WRITE && !n.hw)) return n.h;
    const r = this.ask(OP.OPEN, flags, mode, 0, 0, this.path1(p)), dv = new DataView(this.resp(r).buffer), h = Number(dv.getBigUint64(0, true));
    if (n) {
      if (n.h) this.host.call(OP.CLOSE, 0, n.h, 0, 0);
      n.h = h;
      n.hw = !!(flags & OPEN_WRITE);
      n.block = null;
    }
    return { h, size: Number(dv.getBigUint64(8, true)), mtimeNs: dv.getBigInt64(16, true) };
  }
  open(g, flags, mode) {
    const r = this.resolve(g, !(flags & O.NOFOLLOW)), have = this.at(r), up = have || this.at(dirname(r));
    if (!up || !up.live || (have && have.type === 'd')) return super.open(g, flags, mode); // (which finds a directory's errors too)
    const acc = flags & O.ACCMODE;
    let n = have;
    if (n) {
      if ((flags & O.CREAT) && (flags & O.EXCL)) fail(E.EXIST);
      if (n.type === 'l') fail(E.LOOP);
      if (flags & O.DIRECTORY) fail(E.NOTDIR);
      const trunc = (flags & O.TRUNC) && acc;
      if (acc) this.handle(n, r, OPEN_WRITE | (trunc ? OPEN_TRUNC : 0));
      if (trunc) { this.ask(OP.TRUNCATE, 0, n.h, 0); n.size = 0; n.block = null; n.mtimeNs = this.now(); }
    } else {
      if (!(flags & O.CREAT)) this.node(r, true); // (ENOENT or ENOTDIR)
      if (up.type !== 'd') fail(E.NOTDIR);
      const o = this.handle(null, r, OPEN_WRITE | OPEN_CREATE | OPEN_EXCL, mode & 0o777);
      n = { type: 'f', mode: mode & 0o7777, size: 0, ino: this.nextIno++, mtimeNs: o.mtimeNs, birthNs: ms(o.mtimeNs), data: null, remote: false, nlink: 1, children: null, live: true, h: o.h, hw: true };
      this.nodes.set(r, n);
      up.children.add(basename(r));
    }
    n.opens = (n.opens || 0) + 1;
    const fd = this.nextFd++;
    this.fds.set(fd, { n, path: r });
    return { fd, isDir: false, key: `web:${n.ino}`, path: r };
  }
  close(fd) {
    const f = this.fds.get(fd);
    super.close(fd);
    if (!f || !f.n.live || f.n.type === 'd' || --f.n.opens > 0) return;
    if (f.n.h) this.host.call(OP.CLOSE, 0, f.n.h, 0, 0);
    f.n.h = 0;
    f.n.hw = false;
    f.n.block = null;
  }
  now() { return BigInt(Date.now()) * 1000000n; }
  read(n, p, buf, pos) {
    const len = Math.max(0, Math.min(buf.length, n.size - pos));
    if (!len) return 0;
    this.handle(n, p);
    if (len < BLOCK) { // (small ones, a header or a line at a time, from the block they're in)
      for (let done = 0; done < len;) {
        const at = pos + done, base = at - (at % BLOCK);
        if (!n.block || n.block.base !== base) n.block = { base, data: this.resp(this.ask(OP.READ, 0, n.h, base, BLOCK)) };
        const from = n.block.data.subarray(at - base, at - base + len - done);
        if (!from.length) return done; // (shorter than it was)
        buf.set(from, done);
        done += from.length;
      }
      return len;
    }
    let done = 0;
    while (done < len) {
      const k = this.ask(OP.READ, 0, n.h, pos + done, Math.min(len - done, this.host.resp.length));
      if (!k) break;
      buf.set(this.host.resp.subarray(0, k), done);
      done += k;
    }
    this.fetched.ranges++;
    this.fetched.bytes += done;
    return done;
  }
  pread(fd, buf, pos) {
    const f = this.file(fd);
    if (!f.n.live) return super.pread(fd, buf, pos);
    if (f.n.type === 'd') fail(E.ISDIR);
    return this.read(f.n, f.path, buf, pos);
  }
  pwrite(fd, buf, pos) {
    const f = this.file(fd), n = f.n;
    if (!n.live) return super.pwrite(fd, buf, pos);
    this.handle(n, f.path, OPEN_WRITE);
    for (let done = 0; done < buf.length;) {
      const k = Math.min(buf.length - done, this.host.max);
      this.ask(OP.WRITE, 0, n.h, pos + done, 0, buf.subarray(done, done + k));
      done += k;
    }
    n.block = null;
    n.size = Math.max(n.size, pos + buf.length);
    n.mtimeNs = this.now();
    return buf.length;
  }
  resizeLive(n, len) {
    this.ask(OP.TRUNCATE, 0, n.h, len);
    n.size = len;
    n.block = null;
    n.mtimeNs = this.now();
  }
  ftruncate(fd, len) {
    const f = this.file(fd);
    if (!f.n.live) return super.ftruncate(fd, len);
    this.handle(f.n, f.path, OPEN_WRITE);
    this.resizeLive(f.n, len);
  }
  truncate(g, len) {
    const [r, n] = this.node(g, true);
    if (!n.live) return super.truncate(g, len);
    const { fd } = this.open(r, O.RDWR, 0);
    try { this.resizeLive(n, len); } finally { this.close(fd); }
  }
  readFile(g) {
    const [r, n] = this.node(g, true);
    if (!n.live) return super.readFile(g);
    if (n.type !== 'f') fail(n.type === 'd' ? E.ISDIR : E.INVAL);
    const { fd } = this.open(r, O.RDONLY, 0), b = new Uint8Array(n.size);
    try { return b.subarray(0, this.read(n, r, b, 0)); } finally { this.close(fd); }
  }

  // --- names ---
  readdir(g) {
    const [r, n] = this.node(g, true);
    if (n.lazy) this.fill(r, n);
    return super.readdir(g);
  }
  mkdir(g, mode) {
    const r = this.resolve(g, false), up = this.at(dirname(r));
    if (!up || !up.live) return super.mkdir(g, mode);
    if (this.at(r)) fail(E.EXIST);
    if (up.type !== 'd') fail(E.NOTDIR);
    this.ask(OP.MKDIR, 0, mode & 0o777, 0, 0, this.path1(r));
    this.add(r, 'd', mode, 0, Date.now());
    this.nodes.get(r).live = true;
  }
  rmdir(g) {
    const [r, n] = this.node(g, false);
    if (n.live) {
      if (n.type !== 'd') fail(E.NOTDIR);
      if (this.mounts.includes(r)) fail(E.BUSY);
      if (n.lazy) this.fill(r, n);
      if (n.children.size) fail(E.NOTEMPTY);
      this.ask(OP.RMDIR, 0, 0, 0, 0, this.path1(r));
    }
    super.rmdir(g);
  }
  unlink(g) {
    const [r, n] = this.node(g, false);
    if (n.live && n.type !== 'd') {
      if (n.opens) this.handle(n, r); // (still to be read, without its name)
      this.ask(OP.UNLINK, 0, 0, 0, 0, this.path1(r));
    }
    super.unlink(g);
  }
  rename(a, b) {
    const [ra, na] = this.node(a, false), rb = this.resolve(b, false), nb = this.at(rb), up = this.at(dirname(rb));
    if (ra === rb || na === nb) return;
    if (!up || up.type !== 'd') fail(up ? E.NOTDIR : E.NOENT);
    if (!!na.live !== !!up.live) fail(E.XDEV); // (whoever moves it copies it then)
    if (na.live) {
      if (na.type === 'd' && (rb + '/').startsWith(ra + '/')) fail(E.INVAL);
      if (nb && nb.type === 'd' && nb.lazy) this.fill(rb, nb);
      if (nb && nb.type !== 'd' && nb.opens) this.handle(nb, rb);
      this.ask(OP.RENAME, 0, 0, 0, 0, this.path2(ra, rb));
      for (const f of this.fds.values()) if (f.path && (f.path === ra || f.path.startsWith(ra + '/'))) f.path = rb + f.path.slice(ra.length);
    }
    super.rename(a, b);
  }
  link(a, b) {
    const [ra, na] = this.node(a, true), rb = this.resolve(b, false), up = this.at(dirname(rb));
    if (!na.live && !(up && up.live)) return super.link(a, b);
    if (!up || !na.live !== !up.live) fail(E.XDEV);
    if (this.at(rb)) fail(E.EXIST);
    this.ask(OP.LINK, 0, 0, 0, 0, this.path2(ra, rb));
    na.nlink++;
    this.nodes.set(rb, na); // (one file: one node)
    up.children.add(basename(rb));
  }
  symlink(target, g) {
    const r = this.resolve(g, false), up = this.at(dirname(r));
    if (!up || !up.live) return super.symlink(target, g);
    if (this.at(r)) fail(E.EXIST);
    this.ask(OP.SYMLINK, 0, 0, 0, 0, this.path2(target, r));
    this.add(r, 'l', 0o777, target.length, Date.now(), target);
    this.nodes.get(r).live = true;
  }
  utimes(g, at, mt) {
    const [r, n] = this.node(g, true);
    super.utimes(g, at, mt);
    if (n.live && mt !== null && mt !== undefined) this.ask(OP.UTIME, 0, n.mtimeNs, 0, 0, this.path1(r));
  }
  // -> [block size, blocks, free, files, files free], or null (memory)
  statfs(g) {
    const [r, n] = this.node(g, true);
    if (!n.live) return null;
    const dv = new DataView(this.resp(this.ask(OP.STATFS, 0, 0, 0, 0, this.path1(r))).buffer);
    return [0, 8, 16, 24, 32].map((o) => dv.getBigUint64(o, true));
  }
}

module.exports = { AppVfs, OP };
