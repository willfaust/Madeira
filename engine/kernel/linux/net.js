// AF_INET and AF_INET6 sockets for the guest kernel (AF_UNIX is kernel.js's).
//
// The guest is a machine of its own on this device's network. Its loopback
// stays in here: 127.0.0.1 and ::1 connect guest processes to each other
// without a request to the host, other apps on the device can't reach them, a
// guest port never collides with the app's own server, and they outlive the
// sockets iOS takes from an app in the background. Everything else goes to
// real sockets on the host (host/net/net_host.h has the protocol), made when
// first needed: with the options and the port the guest gave so far.
//
// host.net: {
//   req          Uint8Array, where a request's bytes go (max of them)
//   call(op, sock, a, b, len) -> errno; then flags, v0, v1, n and resp (its bytes, until the next call)
//   ctl          Int32Array over shared memory: events the host's waiter
//                (net_node.js, web/net_web.js) puts there, and rings the doorbell:
//                0 written, 1 read, 2 something to wait for, 3 session, 16... entries of 4 (NET_EV)
//   start()      before the first call
// }
// Without one there is only the loopback.
//
// Reading: the kernel takes what the host has, up to READ_AHEAD, into the
// socket's queue; so a program that reads five bytes and then the rest costs
// one request, and poll never says there is something to read when there isn't.
// Once the host has nothing more it says so (DRAINED) and promises an event:
// until that comes nothing is asked again. Writing the same way (FULL).
//
// Names: /etc/resolv.conf names the gateway as the DNS server, and what is
// sent to its port 53 is answered here, with the host's getaddrinfo: that knows
// VPNs, private DNS and IPv6-only networks, which a resolver of our own on UDP
// wouldn't, and iOS has no public way to its DNS servers.
'use strict';
const performance = globalThis.performance; // (see thread_core.js)

const K = require('./kernel.js');
const { SYS, E, O, SIG, S_IF } = require('./abi.js');
const { sys } = require('./syscalls.js');
const { Kernel, Retry, File, WaitQueue, UnixSocket, fail, BLOCK, addr, i32, u32, POLLIN, POLLPRI, POLLOUT, POLLERR, POLLHUP, POLLRDHUP } = K;

Object.assign(E, { SOCKTNOSUPPORT: 94, NETDOWN: 100, NETUNREACH: 101, HOSTUNREACH: 113 });
const OP = { HELLO: 1, SOCKET: 2, CLOSE: 3, BIND: 4, CONNECT: 5, LISTEN: 6, ACCEPT: 7, RECV: 8, RECVMSG: 9, SEND: 10, SENDTO: 11, SHUTDOWN: 12,
  SETOPT: 13, GETOPT: 14, NAME: 15, RESULT: 16, ARM: 17, INFO: 18, RESOLVE: 19, RESOLVED: 20 };
const F_DRAINED = 1, F_EOF = 2, F_FULL = 4;
const EV_IN = 1, EV_OUT = 4, EV_DNS = 0x100, EV_PATH = 0x200;
const RING = 1024;
const MSG = { OOB: 1, PEEK: 2, CTRUNC: 8, TRUNC: 0x20, DONTWAIT: 0x40, WAITALL: 0x100, NOSIGNAL: 0x4000 };
const AF_INET = 2, AF_INET6 = 10, AF_NETLINK = 16;
const STREAM = 1, DGRAM = 2;
const READ_AHEAD = 256 << 10;
const LOCAL_ROOM = 1 << 20;      // bytes on their way between two guest sockets
const DGRAM_ROOM = 1 << 20;
const PORT_LO = 32768, PORT_HI = 49151; // ports given here (Darwin gives those above)

// a socket's life
const NEW = 0, LISTENING = 1, CONNECTING = 2, CONNECTED = 3, DEAD = 4; // DEAD: reset, or its connect failed

// --- addresses: {v: 4 or 6, a: bytes, port, scope} ---------------------------------------
const V4_ANY = { v: 4, a: new Uint8Array(4), port: 0, scope: 0 }, V6_ANY = { v: 6, a: new Uint8Array(16), port: 0, scope: 0 };
const isMapped = (x) => x.v === 6 && x.a[10] === 0xff && x.a[11] === 0xff && x.a.subarray(0, 10).every((b) => !b);
const plain = (x) => (isMapped(x) ? { v: 4, a: x.a.slice(12), port: x.port, scope: 0 } : x); // (::ffff:1.2.3.4 is 1.2.3.4)
const isAny = (x) => x.a.every((b) => !b);
const isLoop = (x) => (x.v === 4 ? x.a[0] === 127 : x.a[15] === 1 && x.a.subarray(0, 15).every((b) => !b));
const sameIp = (x, y) => x.v === y.v && x.a.every((b, i) => b === y.a[i]);
const withPort = (x, port) => ({ v: x.v, a: x.a, port, scope: x.scope });
const APP_HOST = Uint8Array.of(10, 0, 2, 2); // (the device's own loopback: net_host.h net_loopback_alias)
const loopOf = (v) => ({ v, a: v === 4 ? Uint8Array.of(127, 0, 0, 1) : Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1), port: 0, scope: 0 });
// 28 bytes of Linux's sockaddr_in6 or sockaddr_in, as the host takes them
function readAddr(b) {
  const dv = new DataView(b.buffer, b.byteOffset, b.length), fam = dv.getUint16(0, true), port = dv.getUint16(2);
  if (fam === AF_INET) return { v: 4, a: b.slice(4, 8), port, scope: 0 };
  if (fam === AF_INET6) return { v: 6, a: b.slice(8, 24), port, scope: dv.getUint32(24, true) };
  return null;
}
function writeAddr(b, x) {
  const dv = new DataView(b.buffer, b.byteOffset, 28);
  b.fill(0, 0, 28);
  dv.setUint16(0, x.v === 4 ? AF_INET : AF_INET6, true);
  dv.setUint16(2, x.port);
  b.set(x.a, x.v === 4 ? 4 : 8);
  if (x.v === 6) dv.setUint32(24, x.scope, true);
}

// --- guest buffers --------------------------------------------------------------------------
// A place in a list of guest buffers [{p, n}], moving on as it's filled or read.
class Cursor {
  constructor(k, t, iov) { this.k = k; this.t = t; this.iov = iov; this.i = 0; this.o = 0; this.left = iov.reduce((s, v) => s + v.n, 0); }
  put(src) { // -> how much of src fit
    let n = 0;
    while (n < src.length && this.left) {
      const v = this.iov[this.i], m = Math.min(v.n - this.o, src.length - n);
      if (m) this.k.copyOut(this.t, v.p + this.o, src.subarray(n, n + m));
      this.step(m);
      n += m;
    }
    return n;
  }
  get(dst) { // -> how much of dst it filled
    let n = 0;
    while (n < dst.length && this.left) {
      const v = this.iov[this.i], m = Math.min(v.n - this.o, dst.length - n), p = v.p + this.o;
      if (m) {
        if (p + m > 2 ** 32) dst.set(this.k.copyIn(this.t, p, m), n); // (paged)
        else { this.k.checkRange(this.t, p, m); dst.set(new Uint8Array(this.t.proc.mm.mem.buffer, p, m), n); }
      }
      this.step(m);
      n += m;
    }
    return n;
  }
  step(m) {
    this.o += m;
    this.left -= m;
    while (this.i < this.iov.length && this.o >= this.iov[this.i].n) { this.i++; this.o = 0; }
  }
  back(n) { // (n of what get took last weren't used)
    this.left += n;
    while (n) {
      if (!this.o) { this.i--; this.o = this.iov[this.i].n; }
      const m = Math.min(n, this.o);
      this.o -= m;
      n -= m;
    }
  }
}
function iovOf(k, t, p, cnt) {
  if (cnt < 0 || cnt > 1024) fail(E.INVAL);
  const out = [];
  if (!cnt) return out;
  const raw = k.copyIn(t, p, 16 * cnt), dv = new DataView(raw.buffer, raw.byteOffset, raw.length);
  for (let i = 0; i < cnt; i++) {
    const n = Number(dv.getBigUint64(16 * i + 8, true));
    out.push({ p: n ? addr(dv.getBigUint64(16 * i, true)) : 0, n });
  }
  return out;
}

// Bytes waiting to be read, in blocks used over and over: a new array for
// each piece of a download was garbage this worker's engine collects late.
const BLOCK_SIZE = 65536, spare = [];
class ByteQueue {
  constructor() { this.blocks = []; this.size = 0; }
  push(src) {
    for (let o = 0; o < src.length;) {
      let b = this.blocks[this.blocks.length - 1];
      if (!b || b.e === BLOCK_SIZE) this.blocks.push((b = spare.pop() || { d: new Uint8Array(BLOCK_SIZE), s: 0, e: 0 }));
      const m = Math.min(BLOCK_SIZE - b.e, src.length - o);
      b.d.set(src.subarray(o, o + m), b.e);
      b.e += m;
      o += m;
    }
    this.size += src.length;
  }
  take(cur, peek) { // -> into the cursor, how much
    let n = 0;
    if (peek) {
      for (const b of this.blocks) { if (!cur.left) break; n += cur.put(b.d.subarray(b.s, b.e)); }
      return n;
    }
    while (this.blocks.length && cur.left) {
      const b = this.blocks[0], m = cur.put(b.d.subarray(b.s, b.e));
      b.s += m;
      n += m;
      if (b.s === b.e) this.drop();
    }
    this.size -= n;
    return n;
  }
  // room at the end to write into: at most n bytes in one piece; added(m) then says how much came
  room(n) {
    let b = this.blocks[this.blocks.length - 1];
    if (!b || b.e === BLOCK_SIZE) this.blocks.push((b = spare.pop() || { d: new Uint8Array(BLOCK_SIZE), s: 0, e: 0 }));
    return b.d.subarray(b.e, Math.min(BLOCK_SIZE, b.e + n));
  }
  added(m) { this.blocks[this.blocks.length - 1].e += m; this.size += m; }
  drop() { const b = this.blocks.shift(); b.s = b.e = 0; if (spare.length < 64) spare.push(b); }
  clear() { while (this.blocks.length) this.drop(); this.size = 0; }
  bytes() { const out = new Uint8Array(this.size); let o = 0; for (const b of this.blocks) { out.set(b.d.subarray(b.s, b.e), o); o += b.e - b.s; } return out; }
}

// Runs step until it has a result: now, or again each time q wakes the
// thread. partial: how much is done so far, which is what a signal, a timeout or a
// nonblocking socket gets (t.partial: kernel.js kick; without it the restarted call
// would send its first bytes twice).
function until(k, t, q, step, partial, nonblock, timeo) {
  const deadline = timeo ? performance.now() + timeo : 0;
  const again = () => {
    const r = step();
    if (r !== BLOCK) { t.partial = 0; return r; }
    const done = partial ? partial() : 0;
    if (nonblock || (timeo && performance.now() >= deadline)) { t.partial = 0; return done || -E.AGAIN; }
    if (timeo && (!t.timer || t.timer.dead)) t.timer = k.addTimer(deadline - performance.now(), () => k.makeRunnable(t));
    t.partial = done;
    q.add(t);
    return BLOCK;
  };
  const r = again();
  return r === BLOCK ? new Retry(again) : r;
}

// --- a socket ---------------------------------------------------------------------------------
class NetSocket extends File {
  constructor(net, fam, type, proto) {
    super('inet');
    this.net = net;
    this.fam = fam;
    this.type = type & 0xf;
    this.proto = proto || (this.type === STREAM ? 6 : 17);
    this.flags = O.RDWR | (type & O.NONBLOCK);
    this.state = NEW;
    this.local = null;      // the address it's bound to
    this.remote = null;
    this.host = 0;          // its host socket
    this.hostBound = false;
    this.opts = new Map();  // `level:option` -> bytes, as set
    this.err = 0;           // SO_ERROR
    this.shutRd = false;
    this.shutWr = false;
    this.eof = false;       // the other side is done sending
    this.mayRead = false;   // the host may have something (else: an event will tell)
    this.mayWrite = false;
    this.rx = new ByteQueue(); // a stream's
    this.dq = [];           // datagrams: {data, from, dst, ifindex, ttl, tos}
    this.dqBytes = 0;
    this.peer = null;       // the other end, when that is a guest socket too
    this.oob = -1;
    this.backlog = [];
    this.maxBacklog = 0;
    this.rq = new WaitQueue(); // to read, to accept
    this.wq = new WaitQueue(); // to write, to be connected
    net.all.add(this);
  }
  get k() { return this.net.k; }
  opt(level, name, d) { // an integer option's value
    const v = this.opts.get(level + ':' + name);
    return !v || !v.length ? d : v.length < 4 ? v[0] : new DataView(v.buffer, v.byteOffset, v.length).getInt32(0, true);
  }
  any() { return this.fam === AF_INET ? V4_ANY : V6_ANY; }
  // An address as a program with this socket sees it.
  seen(x) {
    if (this.fam !== AF_INET6 || x.v === 6) return x;
    const a = new Uint8Array(16);
    if (!isAny(x)) { a[10] = a[11] = 0xff; a.set(x.a, 12); }
    return { v: 6, a, port: x.port, scope: 0 };
  }
  takeErr() { const e = this.err; this.err = 0; return e; }
  wake() { this.rq.wake(this.k); this.wq.wake(this.k); this.k.pollChanged(); }

  poll() {
    if (this.type !== STREAM) {
      this.fill();
      return (this.dq.length || this.err || this.shutRd ? POLLIN : 0) | (this.err ? POLLERR : 0) | (this.mayWrite || !this.host ? POLLOUT : 0);
    }
    switch (this.state) {
      case NEW: return POLLOUT | POLLHUP; // (as Linux: a closed connection)
      case LISTENING: this.accept(); return this.backlog.length ? POLLIN : 0;
      case CONNECTING: return 0;
      case DEAD: return POLLIN | POLLOUT | POLLHUP | POLLRDHUP | (this.err ? POLLERR : 0);
    }
    this.fill();
    if (this.state === DEAD) return this.poll();
    let m = 0;
    if (this.rx.size || this.eof || this.shutRd) m |= POLLIN;
    if (this.eof) m |= POLLRDHUP | (this.shutWr ? POLLHUP : 0);
    if (this.oob >= 0) m |= POLLPRI;
    if (this.shutWr || (this.peer ? this.peer.rx.size < LOCAL_ROOM : !this.host || this.mayWrite)) m |= POLLOUT;
    return m;
  }
  stat() { return { mode: S_IF.SOCK | 0o777, ino: this.ino, size: 0 }; }

  // --- the host's socket
  // Makes it, with the options so far, bound to the port the guest's socket has.
  open() {
    const h = this.net.host();
    if (!h) fail(E.NETUNREACH);
    if (!this.host) {
      const e = h.call(OP.SOCKET, 0, this.fam, this.type | this.proto << 8, 0);
      if (e) fail(e);
      this.host = h.v0;
      this.net.socks.set(this.host, this);
      this.net.wanted();
      this.hostBound = false;
      this.mayRead = this.type !== STREAM;
      this.mayWrite = this.type !== STREAM;
      for (const [key, v] of this.opts) { const [l, n] = key.split(':'); this.hostOpt(Number(l), Number(n), v); }
    }
    if (this.local && !this.hostBound) {
      const e = this.hostBind(this.local);
      if (e && this.type === STREAM) fail(e); // (a datagram socket whose port the host has given away meanwhile: it gets another)
    }
    return h;
  }
  hostBind(x) {
    const h = this.net.host();
    writeAddr(h.req, this.seen(x));
    const e = h.call(OP.BIND, this.host, 0, 0, 28);
    if (e) return e;
    this.hostBound = true;
    const got = readAddr(h.resp);
    this.gotLocal(got ? withPort(x, got.port) : x);
    return 0;
  }
  hostOpt(level, name, v) {
    const h = this.net.host();
    h.req.set(v);
    return h.call(OP.SETOPT, this.host, level, name, v.length);
  }
  close(reset) {
    if (!this.host) return;
    this.net.socks.delete(this.host);
    this.net.host().call(OP.CLOSE, this.host, reset ? 1 : 0, 0, 0);
    this.host = 0;
    this.hostBound = this.mayRead = this.mayWrite = false;
  }
  gotLocal(x) {
    if (this.local) this.net.unregister(this);
    this.local = x;
    this.net.register(this);
  }
  died(e) { // the connection is over
    this.err = e;
    this.state = DEAD;
    this.eof = true;
    this.wake();
  }
  // What the host has for this socket comes into its queue, when that is
  // empty (more: whatever it holds).
  fill(more) {
    if (!this.mayRead || !this.host) return;
    if (this.type !== STREAM) { if (this.dqBytes < 256 << 10) this.fillDgrams(); return; }
    if (this.state !== CONNECTED || (this.rx.size && !more)) return;
    const h = this.net.host();
    const e = h.call(OP.RECV, this.host, Math.min(READ_AHEAD, h.max), 0, 0);
    if (h.n) this.rx.push(h.resp.subarray(0, h.n));
    this.after(h, e);
  }
  after(h, e) { // (what a read's answer says besides its bytes)
    if (h.flags & (F_DRAINED | F_EOF) || e) this.mayRead = false;
    if (h.flags & F_EOF) this.eof = true;
    if (e) this.died(e);
  }
  fillDgrams() {
    const h = this.net.host(), e = h.call(OP.RECVMSG, this.host, Math.min(512 << 10, h.max), 256, 0);
    const dv = new DataView(h.resp.buffer, h.resp.byteOffset, h.resp.length);
    for (let i = 0, o = 0; i < h.v0; i++) {
      const n = dv.getUint32(o, true), from = readAddr(h.resp.subarray(o + 36, o + 64)), v = from ? from.v : 4;
      const dst = { v, a: h.resp.slice(o + 20, o + 20 + (v === 4 ? 4 : 16)), port: 0, scope: 0 };
      const d = { data: h.resp.slice(o + 64, o + 64 + n), from, dst, ttl: dv.getUint32(o + 8, true), tos: dv.getUint32(o + 12, true), ifindex: dv.getUint32(o + 16, true) };
      if (!this.remote || this.proto !== 17 || (from.port === this.remote.port && sameIp(plain(from), plain(this.remote)))) { this.dq.push(d); this.dqBytes += n; }
      o += 64 + ((n + 3) & ~3);
    }
    if (h.flags & F_DRAINED || e) this.mayRead = !!e && e !== E.NOTCONN; // (an error is reported once: there may be more behind it)
    if (e) this.err = e;
  }
  event(ev) {
    if (ev & EV_OUT) {
      if (this.state === CONNECTING) this.connectDone();
      else this.mayWrite = true;
      this.wq.wake(this.k);
    }
    if (ev & EV_IN) { this.mayRead = true; this.rq.wake(this.k); }
    this.k.pollChanged();
  }
  connectDone() {
    const h = this.net.host(), e = h.call(OP.RESULT, this.host, 0, 0, 0);
    if (e === E.INPROGRESS) return;
    if (e) return this.died(e);
    this.connected(readAddr(h.resp));
  }
  connected(local) {
    this.state = CONNECTED;
    this.mayRead = this.mayWrite = true;
    if (local) {
      const mine = plain(local);
      this.local = isAny(mine) ? withPort(this.net.ownAddress(this.remote ? plain(this.remote).v : mine.v) || mine, mine.port) : mine; // (over NAT64 the host has no such address)
    }
  }

  // --- calls (t: the thread)
  bind(t, x) {
    if (this.local || this.state !== NEW) fail(E.INVAL);
    const at = plain(x), net = this.net;
    if (this.fam === AF_INET6 && this.opt(41, 26, 0) && x.v === 6 && isMapped(x)) fail(E.INVAL);
    if (at.port && net.conflict(this, at)) fail(E.ADDRINUSE);
    if (isLoop(at) || !net.host()) { this.gotLocal(at.port ? at : withPort(at, net.freePort(this, at))); return 0; }
    this.open();
    const e = this.hostBind(at);
    if (e) fail(e);
    return 0;
  }
  // A port, for a socket that uses the network before it was bound.
  autobind(at) { if (!this.local) this.gotLocal(withPort(at, this.net.freePort(this, at))); }

  listen(t, backlog) {
    if (this.type !== STREAM) fail(E.OPNOTSUPP);
    if (this.state !== NEW && this.state !== LISTENING) fail(E.INVAL);
    this.maxBacklog = Math.max(1, Math.min(backlog < 0 ? 128 : backlog, 4096));
    const net = this.net;
    if (this.local && net.conflict(this, this.local, true)) fail(E.ADDRINUSE);
    if (net.host() && !(this.local && isLoop(this.local))) {
      const h = this.open(), e = h.call(OP.LISTEN, this.host, this.maxBacklog, 0, 0);
      if (e) fail(e);
      const at = readAddr(h.resp);
      if (!this.local) { this.hostBound = true; this.gotLocal(withPort(this.any(), at.port)); }
    } else this.autobind(this.any());
    this.state = LISTENING;
    return 0;
  }
  // The host's new connections, into the backlog.
  accept() {
    if (!this.mayRead || !this.host || this.backlog.length >= this.maxBacklog) return;
    const h = this.net.host(), e = h.call(OP.ACCEPT, this.host, 16, 0, 0);
    if (e || h.flags & F_DRAINED) this.mayRead = false;
    const r = h.resp.slice(0, h.n), dv = new DataView(r.buffer);
    for (let i = 0, o = 0; i < h.v0; i++, o += 64) {
      const s = new NetSocket(this.net, this.fam, STREAM, this.proto);
      s.host = dv.getUint32(o, true);
      s.hostBound = true;
      this.net.socks.set(s.host, s);
      s.remote = readAddr(r.subarray(o + 36, o + 64));
      s.connected(readAddr(r.subarray(o + 8, o + 36)));
      this.inherit(s);
      this.backlog.push(s.ref());
    }
  }
  inherit(s) { for (const [key, v] of this.opts) s.opts.set(key, v); }

  connect(t, x) {
    const net = this.net, k = this.k, nonblock = this.flags & O.NONBLOCK;
    if (this.type !== STREAM) return this.connectDgram(x);
    if (this.state === LISTENING) fail(E.INVAL);
    if (this.state === CONNECTED) fail(E.ISCONN);
    if (this.state === CONNECTING) { if (nonblock) fail(E.ALREADY); return this.awaitConnect(t); }
    if (!x) return 0; // (AF_UNSPEC)
    if (this.state === DEAD) { // (its last connect failed: again, from the start)
      this.close();
      Object.assign(this, { state: NEW, err: 0, eof: false });
      if (this.local) { net.unregister(this); this.local = null; }
    }
    let to = plain(x);
    if (isAny(to)) to = withPort(loopOf(to.v), to.port);
    if (!to.port) fail(E.CONNREFUSED);
    if (this.fam === AF_INET6 && to.v === 4 && this.opt(41, 26, 0)) fail(E.NETUNREACH);
    const loop = isLoop(to), l = loop || net.isOwn(to) ? net.lookup(6, to) : null;
    // (host.appPorts: services of the app's own, on the device's loopback: stores' helpers for their games)
    const app = loop && !l && to.v === 4 && (k.host.appPorts || []).includes(to.port);
    if ((loop && !app) || l) {
      if (!l || l.backlog.length > l.maxBacklog) fail(E.CONNREFUSED);
      if (this.local && isAny(this.local)) { this.close(); this.gotLocal(withPort(loop ? loopOf(to.v) : to, this.local.port)); }
      else this.autobind(loop ? loopOf(to.v) : to);
      const s = new NetSocket(net, l.fam, STREAM, l.proto);
      l.inherit(s);
      s.peer = this;
      this.peer = s;
      s.state = this.state = CONNECTED;
      s.local = to;
      s.remote = this.local;
      this.remote = to;
      l.backlog.push(s.ref());
      l.rq.wake(k);
      k.pollChanged();
      return 0;
    }
    const h = this.open();
    writeAddr(h.req, this.seen(app ? { v: 4, a: APP_HOST, port: to.port, scope: 0 } : to));
    const e = h.call(OP.CONNECT, this.host, 0, 0, 28);
    if (e && e !== E.INPROGRESS) { this.close(); fail(e); }
    this.remote = to;
    const local = readAddr(h.resp);
    if (!e) { this.connected(local); return 0; }
    if (local && !this.local) { this.local = plain(local); if (isAny(this.local)) this.local = withPort(net.ownAddress(to.v) || this.local, this.local.port); }
    this.state = CONNECTING;
    if (nonblock) fail(E.INPROGRESS);
    return this.awaitConnect(t);
  }
  awaitConnect(t) {
    return until(this.k, t, this.wq, () => (this.state === CONNECTING ? BLOCK : this.err ? -this.takeErr() : 0), null, false, this.sndTimeo);
  }
  connectDgram(x) {
    const net = this.net;
    if (!x) { // (AF_UNSPEC: any sender again)
      if (this.remote && this.host) { this.close(); this.remote = null; if (this.local) this.open(); }
      this.remote = null;
      return 0;
    }
    let to = plain(x);
    if (isAny(to)) to = withPort(loopOf(to.v), to.port);
    if (this.remote && this.host && !isLoop(plain(this.remote))) this.connectDgram(null);
    if (isLoop(to) || net.isResolver(to)) {
      const me = isLoop(to) ? loopOf(to.v) : net.ownAddress(to.v) || V4_ANY;
      if (!this.local) this.autobind(me);
      else if (isAny(this.local)) this.local = withPort(me, this.local.port); // (what getsockname says of it)
      this.remote = to;
      return 0;
    }
    const h = this.open();
    writeAddr(h.req, this.seen(to));
    const e = h.call(OP.CONNECT, this.host, 0, 0, 28);
    if (e && e !== E.INPROGRESS) fail(e);
    const at = readAddr(h.resp);
    this.hostBound = true;
    this.remote = to;
    if (at) { const mine = plain(at); this.gotLocal(isAny(mine) ? withPort(net.ownAddress(to.v) || mine, mine.port) : mine); }
    return 0;
  }

  shutdown(t, how) {
    if (how < 0 || how > 2) fail(E.INVAL);
    if (this.type !== STREAM) { if (!this.remote) fail(E.NOTCONN); if (how !== 1) this.shutRd = true; if (how) this.shutWr = true; this.wake(); return 0; }
    if (this.state !== CONNECTED) fail(E.NOTCONN);
    if (how !== 1) this.shutRd = true;
    if (how && !this.shutWr) {
      this.shutWr = true;
      if (this.peer) { this.peer.eof = true; this.peer.wake(); } else if (this.host) this.net.host().call(OP.SHUTDOWN, this.host, 1, 0, 0);
    }
    this.wake();
    return 0;
  }

  // Sends what cur has, or to: a datagram.
  send(t, cur, flags, to) {
    const k = this.k, nonblock = this.flags & O.NONBLOCK || flags & MSG.DONTWAIT;
    if (this.type !== STREAM) return this.sendDgram(t, cur, nonblock, to);
    const broken = () => { if (!(flags & MSG.NOSIGNAL)) k.signalThread(t, SIG.PIPE); return -E.PIPE; };
    let done = 0;
    const step = () => {
      if (this.err) return done || -this.takeErr();
      if (this.state === CONNECTING) return BLOCK;
      if (this.state !== CONNECTED || this.shutWr) return done || broken();
      if (!this.host && !this.peer) return done || broken(); // (the guest socket at the other end is closed)
      if (this.peer) {
        const p = this.peer;
        if (flags & MSG.OOB) { const b = new Uint8Array(1); while (cur.left) done += cur.get(b); p.urgent(b[0]); return done; }
        while (cur.left && p.rx.size < LOCAL_ROOM) { const n = cur.get(p.rx.room(cur.left)); p.rx.added(n); done += n; }
        if (done) { p.rq.wake(k); k.pollChanged(); }
        return cur.left ? BLOCK : done;
      }
      const h = this.net.host();
      while (cur.left && this.mayWrite) {
        const n = cur.get(h.req.subarray(0, h.max));
        const e = h.call(OP.SEND, this.host, 0, flags & MSG.OOB ? 1 : 0, n);
        if (h.v0 < n) cur.back(n - h.v0);
        done += h.v0;
        if (h.flags & F_FULL) this.mayWrite = false;
        if (e) {
          if (e === E.PIPE) { this.state = DEAD; this.eof = true; return done || broken(); }
          this.died(e);
          return done || -this.takeErr();
        }
      }
      return cur.left ? BLOCK : done;
    };
    return until(k, t, this.wq, step, () => done, nonblock, this.sndTimeo);
  }
  urgent(b) {
    if (this.opt(1, 10, 0)) this.rx.push(Uint8Array.of(b)); // (SO_OOBINLINE)
    else this.oob = b;
    this.wake();
  }
  sendDgram(t, cur, nonblock, x) {
    const net = this.net, k = this.k;
    if (this.err) return -this.takeErr();
    if (this.shutWr) return -E.PIPE;
    if (!x && !this.remote) fail(E.DESTADDRREQ);
    let to = x ? plain(x) : this.remote;
    if (isAny(to)) to = withPort(loopOf(to.v), to.port);
    if (this.proto === 17 && !to.port) fail(E.INVAL);
    if (this.fam === AF_INET && to.v !== 4) fail(E.AFNOSUPPORT);
    if (cur.left > 65507) fail(E.MSGSIZE);
    const loop = isLoop(to), size = cur.left;
    if (this.proto === 17) {
      if (net.isResolver(to)) {
        const q = new Uint8Array(size);
        cur.get(q);
        this.autobind(this.any());
        net.answer(this, q, to);
        return size;
      }
      const s = loop || net.isOwn(to) ? net.lookup(17, to, this) : null;
      if (loop || s) {
        this.autobind(this.any());
        if (!s) { if (this.remote) this.err = E.CONNREFUSED; return size; }
        const data = new Uint8Array(size);
        cur.get(data);
        const mine = plain(this.local), from = isAny(mine) ? withPort(loop ? loopOf(to.v) : to, mine.port) : mine;
        s.deliver({ data, from, dst: to, ifindex: 1, ttl: this.opt(0, 2, 64), tos: this.opt(0, 1, 0) });
        return size;
      }
      if (to.v === 4 && to.a.every((b) => b === 255) && !this.opt(1, 6, 0)) fail(E.ACCES);
    } else if (loop) fail(E.NETUNREACH);
    const h = this.open();
    if (!this.local) { const e = this.hostBind(this.any()); if (e) fail(e); }
    const o = x ? 28 : 0, bytes = new Uint8Array(size);
    cur.get(bytes);
    return until(k, t, this.wq, () => {
      if (!this.mayWrite) return BLOCK;
      if (o) writeAddr(h.req, this.seen(to));
      h.req.set(bytes, o);
      const e = h.call(OP.SENDTO, this.host, x ? 1 : 0, 0, o + size);
      if (h.flags & F_FULL) { this.mayWrite = false; return BLOCK; }
      return e ? -e : size;
    }, null, nonblock, this.sndTimeo);
  }
  deliver(d) {
    if (this.dqBytes > DGRAM_ROOM || this.shutRd) return; // (as a full socket buffer: lost)
    this.dq.push(d);
    this.dqBytes += d.data.length;
    this.rq.wake(this.k);
    this.k.pollChanged();
  }

  // Receives into cur. info: filled in with a datagram's {d, flags}.
  recv(t, cur, flags, info) {
    const nonblock = this.flags & O.NONBLOCK || flags & MSG.DONTWAIT, peek = !!(flags & MSG.PEEK);
    if (this.type !== STREAM) return until(this.k, t, this.rq, () => this.recvDgram(cur, peek, flags, info), null, nonblock, this.rcvTimeo);
    if (this.state === NEW || this.state === LISTENING) fail(E.NOTCONN);
    if (flags & MSG.OOB) return this.recvOob(cur, peek);
    let done = 0;
    const step = () => {
      if (this.state === CONNECTING) return BLOCK;
      for (;;) {
        if (this.rx.size) {
          if (peek) { if (this.rx.size < cur.left) this.fill(true); return this.rx.take(cur, true); }
          const n = this.rx.take(cur);
          done += n;
          // (the sender goes on once there is room worth waking it for)
          if (this.peer && this.rx.size < LOCAL_ROOM / 2 && this.rx.size + n >= LOCAL_ROOM / 2) { this.peer.wq.wake(this.k); this.k.pollChanged(); }
        }
        if (!cur.left || this.eof || !this.mayRead || !this.host || this.state !== CONNECTED) break;
        // the rest straight from the host, what doesn't fit into the queue
        const h = this.net.host(), e = h.call(OP.RECV, this.host, Math.min(Math.max(cur.left, READ_AHEAD), h.max), 0, 0);
        const n = peek ? 0 : cur.put(h.resp.subarray(0, h.n));
        done += n;
        if (h.n > n) this.rx.push(h.resp.subarray(n, h.n));
        this.after(h, e);
      }
      if (!cur.left || (done && !(flags & MSG.WAITALL))) return done;
      if (this.err) return done || -this.takeErr();
      if (this.eof || this.shutRd) return done;
      return BLOCK;
    };
    return cur.left ? until(this.k, t, this.rq, step, () => done, nonblock, this.rcvTimeo) : 0;
  }
  recvOob(cur, peek) {
    if (this.peer || !this.host) {
      if (this.oob < 0) return -E.INVAL;
      const n = cur.put(Uint8Array.of(this.oob));
      if (!peek) this.oob = -1;
      return n;
    }
    const h = this.net.host(), e = h.call(OP.RECV, this.host, 1, 1, 0);
    return e ? -e : cur.put(h.resp.subarray(0, h.n));
  }
  recvDgram(cur, peek, flags, info) {
    this.fill();
    if (this.err) return -this.takeErr();
    const d = this.dq[0];
    if (!d) return this.shutRd ? 0 : BLOCK;
    const n = cur.put(d.data);
    if (!peek) { this.dq.shift(); this.dqBytes -= d.data.length; }
    if (info) { info.d = d; info.flags = n < d.data.length ? MSG.TRUNC : 0; }
    return flags & MSG.TRUNC ? d.data.length : n;
  }

  // (read and write on it without the hooks below: sendfile and such)
  read(k, t, buf) { return this.simple(this.recv(t, bufCursor(buf), MSG.DONTWAIT), t, this.rq); }
  write(k, t, buf) { return this.simple(this.send(t, bufCursor(buf), MSG.DONTWAIT), t, this.wq); }
  simple(r, t, q) {
    if (r !== -E.AGAIN) { if (r < 0) fail(-r); return r; }
    if (this.flags & O.NONBLOCK) fail(E.AGAIN);
    q.add(t);
    return BLOCK;
  }
  ioctl(k, t, req, p) {
    const put = (v) => { k.copyOut(t, p, new Uint8Array(Int32Array.of(v).buffer)); return 0; };
    if (req === 0x541B) { // FIONREAD
      if (this.type !== STREAM) { this.fill(); return put(this.dq.length ? this.dq[0].data.length : 0); }
      this.fill(true);
      return put(this.rx.size);
    }
    if (req === 0x5411) return put(this.peer ? this.peer.rx.size : 0); // SIOCOUTQ
    if (req === 0x8905) return put(0); // SIOCATMARK
    return this.net.cfg.ioctl(t, req, p);
  }
  release(k) {
    const net = this.net, unread = this.rx.size > 0;
    net.all.delete(this);
    if (this.local) net.unregister(this);
    if (this.peer) {
      const p = this.peer;
      p.peer = null;
      if (unread) p.died(E.CONNRESET);
      else { p.eof = true; p.wake(); }
      this.peer = null;
    }
    this.close(unread);
    for (const s of this.backlog) s.unref(k);
    this.backlog = [];
    this.rx.clear();
    this.state = DEAD;
    k.pollChanged();
  }
}
const bufCursor = (buf) => ({ left: buf.length, o: 0,
  put(src) { const n = Math.min(src.length, this.left); buf.set(src.subarray(0, n), this.o); this.o += n; this.left -= n; return n; },
  get(dst) { const n = Math.min(dst.length, this.left); dst.set(buf.subarray(this.o, this.o + n)); this.o += n; this.left -= n; return n; },
  back(n) { this.o -= n; this.left += n; } });

// --- the kernel's network --------------------------------------------------------------------------
class Net {
  constructor(k) {
    this.k = k;
    this.all = new Set();
    this.socks = new Map();  // host socket -> NetSocket
    this.ports = { 6: new Map(), 17: new Map() }; // protocol -> port -> the sockets bound to it
    this.nextPort = PORT_LO + Math.floor(Math.random() * (PORT_HI - PORT_LO));
    this.names = new Map();  // name and type -> {at, answer} or {waiting}
    this.lookups = new Map();
    this.nextLookup = 0;
    this.lost = [];          // a restored system's sockets the host must have again (reopen)
    this.resolvers = new Set(); // every address /etc/resolv.conf has named
    this.cfg = new (require('./netcfg.js').NetConfig)(this);
  }
  host() {
    if (this.h !== undefined) return this.h;
    const h = this.k.host.net || null;
    this.h = null;
    if (!h) return null;
    try {
      h.start();
      const session = 1 + Math.floor(Math.random() * 0x7ffffffe);
      const e = h.call(OP.HELLO, 0, session, 0, 0);
      if (e) throw new Error('errno ' + e);
      Atomics.store(h.ctl, 3, session);
      this.h = h;
    } catch (err) { this.k.log(`[net] no network: ${(err && err.message) || err}`); }
    return this.h;
  }
  // There is something to hear about: the host's waiter starts (web/net_web.js).
  wanted() {
    if (!this.h || Atomics.load(this.h.ctl, 2)) return;
    Atomics.store(this.h.ctl, 2, 1);
    Atomics.notify(this.h.ctl, 2);
  }
  // From the kernel's loop: the host's news.
  drain() {
    if (!this.h) return;
    const c = this.h.ctl;
    let r = Atomics.load(c, 1);
    if (r === Atomics.load(c, 0)) return;
    for (; r !== Atomics.load(c, 0); r = (r + 1) | 0) {
      const e = 16 + 4 * (((r % RING) + RING) % RING), id = c[e] >>> 0, ev = c[e + 1];
      if (ev & EV_PATH) this.cfg.changed();
      if (ev & EV_DNS) this.resolved(id);
      if (ev & (EV_IN | EV_OUT)) { const s = this.socks.get(id); if (s) s.event(ev); }
      Atomics.store(c, 1, (r + 1) | 0);
    }
    Atomics.notify(c, 1); // (the waiter, if the ring was full)
  }

  // --- ports
  register(s) {
    const m = this.ports[s.proto];
    if (!m) return;
    const l = m.get(s.local.port);
    if (l) l.push(s);
    else m.set(s.local.port, [s]);
  }
  unregister(s) {
    const m = this.ports[s.proto], l = m && m.get(s.local.port), i = l ? l.indexOf(s) : -1;
    if (i < 0) return;
    l.splice(i, 1);
    if (!l.length) m.delete(s.local.port);
  }
  covers(s, at) { // does a socket bound as s get what's for this address?
    const l = s.local;
    if (isAny(l)) return s.fam === AF_INET ? at.v === 4 : at.v === 6 || !s.opt(41, 26, 0);
    return sameIp(plain(l), at);
  }
  conflict(s, at, listening) {
    const m = this.ports[s.proto];
    for (const x of (m && m.get(at.port)) || []) {
      if (x === s || x.state === CONNECTED) continue;
      if (listening && x.state !== LISTENING) continue;
      if (!this.covers(x, at) && !(isAny(at) && (s.fam === AF_INET ? plain(x.local).v === 4 : plain(x.local).v === 6 || !s.opt(41, 26, 0)))) continue;
      if (!listening && s.opt(1, 2, 0) && x.opt(1, 2, 0) && x.state !== LISTENING) continue; // (SO_REUSEADDR on both)
      if (s.opt(1, 15, 0) && x.opt(1, 15, 0)) continue;
      return true;
    }
    return false;
  }
  freePort(s, at) {
    for (let i = 0; i <= PORT_HI - PORT_LO; i++) {
      this.nextPort = this.nextPort >= PORT_HI ? PORT_LO : this.nextPort + 1;
      if (!this.ports[s.proto] || !this.ports[s.proto].has(this.nextPort)) return this.nextPort;
    }
    return fail(E.ADDRINUSE);
  }
  // The guest socket that gets what is sent to `to`: a listener, or a datagram socket (from: the sender).
  lookup(proto, to, from) {
    let best = null, score = -1;
    for (const s of this.ports[proto].get(to.port) || []) {
      if (proto === 6 ? s.state !== LISTENING : false) continue;
      let n = 0;
      if (s.remote && proto === 17) {
        const r = plain(s.remote), me = from && from.local ? from.local.port : 0;
        if (r.port !== me || !(isLoop(r) || this.isOwn(r))) continue;
        n = 4;
      }
      // (one connected over the loopback still counts as bound to any address)
      if (!this.covers(s, to) && !(proto === 17 && s.remote && isLoop(plain(s.local)) && isLoop(to))) continue;
      if (!isAny(s.local)) n += 1;
      if (n > score) { best = s; score = n; }
    }
    return best;
  }
  ownAddress(v) { return this.cfg.own(v); }
  isOwn(x) { return this.cfg.isOwn(x); }

  // --- names
  resolver() { // what /etc/resolv.conf says
    const r = this.cfg.resolver();
    this.resolvers.add(r.a.join('.'));
    return r;
  }
  isResolver(x) { return x.port === 53 && x.v === 4 && this.resolvers.has(x.a.join('.')); }
  // A DNS query q that s sent to our server: the answer goes to s, now or
  // when the host has it.
  answer(s, q, server) {
    if (q.length < 17 || q[2] & 0x80) return;
    const labels = [];
    let o = 12;
    while (o < q.length && q[o]) { if (q[o] > 63) return; labels.push(new TextDecoder().decode(q.subarray(o + 1, o + 1 + q[o]))); o += 1 + q[o]; }
    if (o + 5 > q.length) return;
    const type = q[o + 1] << 8 | q[o + 2], question = q.slice(12, o + 5), name = labels.join('.').toLowerCase();
    this.resolve(name, type, (rcode, records) => {
      if (s.refs <= 0) return;
      const want = records.filter((r) => r.type === type || r.type === 5 || type === 255);
      const out = [];
      let len = 12 + question.length, n = 0;
      for (const r of want) {
        if (len + 12 + r.data.length > 4096 || n === 60) break;
        out.push(0xc0, 12, r.type >> 8, r.type & 255, 0, 1, r.ttl >>> 24, r.ttl >> 16 & 255, r.ttl >> 8 & 255, r.ttl & 255, r.data.length >> 8, r.data.length & 255, ...r.data);
        len += 12 + r.data.length;
        n++;
      }
      const data = new Uint8Array(len);
      data.set([q[0], q[1], 0x80 | (q[2] & 0x79), 0x80 | rcode, 0, 1, n >> 8, n & 255, 0, 0, 0, 0]);
      data.set(question, 12);
      data.set(out, 12 + question.length);
      s.deliver({ data, from: server, dst: this.ownAddress(4) || V4_ANY, ifindex: 2, ttl: 64, tos: 0 });
    });
  }
  // cb(rcode, [{type, ttl, data}]): both A and AAAA for either.
  resolve(name, type, cb) {
    const A = (a) => ({ type: 1, ttl: 60, data: a }), AAAA = (a) => ({ type: 28, ttl: 60, data: a });
    const six = this.cfg.has6();
    if (name === 'localhost' || name.endsWith('.localhost')) return cb(0, [A(loopOf(4).a), AAAA(loopOf(6).a)]);
    if (name === this.cfg.hostname().toLowerCase()) { const me = this.ownAddress(4), me6 = six && this.ownAddress(6); return cb(0, [A((me || loopOf(4)).a), ...(me6 ? [AAAA(me6.a)] : [])]); }
    const both = type === 1 || type === 28, key = `${both ? 'A' : type} ${name}`, now = performance.now();
    let e = this.names.get(key);
    if (e && !e.waiting && e.until < now) { this.names.delete(key); e = null; }
    if (e) { if (e.waiting) e.waiting.push(cb); else cb(e.rcode, e.records); return undefined; }
    const h = this.host(), b = new TextEncoder().encode(name);
    if (!h || !b.length || b.length > 253) return cb(h ? 3 : 2, []);
    this.nextLookup = (this.nextLookup + 1) & 0x7fffffff;
    const id = (this.nextLookup | 0x80000000) >>> 0;
    h.req.set(b);
    if (h.call(OP.RESOLVE, id, both ? 1 : type, 0, b.length)) return cb(2, []);
    if (this.names.size > 500) for (const [n, x] of this.names) if (!x.waiting) this.names.delete(n);
    this.names.set(key, { waiting: [cb] });
    this.lookups.set(id, key);
    this.wanted();
    return undefined;
  }
  resolved(id) {
    const key = this.lookups.get(id), h = this.h;
    if (!key) return;
    this.lookups.delete(id);
    const e = h.call(OP.RESOLVED, id, 0, 0, 0), rcode = e ? 2 : h.v0, records = [];
    if (!e) {
      const dv = new DataView(h.resp.buffer, h.resp.byteOffset, h.resp.length);
      for (let i = 0, o = 0; i < h.v1; i++) {
        const n = dv.getUint16(o + 2, true);
        records.push({ type: dv.getUint16(o, true), ttl: dv.getUint32(o + 4, true), data: h.resp.slice(o + 8, o + 8 + n) });
        o += 8 + ((n + 3) & ~3);
      }
    }
    const { waiting } = this.names.get(key) || { waiting: [] };
    if (rcode === 2) this.names.delete(key); // (no answer: asked again next time)
    else this.names.set(key, { rcode, records, until: performance.now() + 1000 * (records.length ? Math.min(60, ...records.map((r) => Math.max(1, r.ttl))) : 5) });
    for (const cb of waiting) cb(rcode, records);
  }
}
const netOf = (k) => k.net || (k.net = new Net(k));

// --- options ------------------------------------------------------------------------------------------
// What an option is when nobody set it (level:option -> integer).
const DEFAULTS = { '1:1': 0, '1:2': 0, '1:5': 0, '1:6': 0, '1:9': 0, '1:10': 0, '1:12': 0, '1:15': 0, '1:18': 1, '1:19': 1, '1:29': 0,
  '0:1': 0, '0:2': 64, '0:3': 0, '0:8': 0, '0:10': 1, '0:11': 0, '0:12': 0, '0:13': 0, '0:32': 0, '0:33': 1, '0:34': 1, '0:50': 0,
  '41:16': 64, '41:17': 0, '41:18': 1, '41:19': 1, '41:23': 1, '41:25': 0, '41:26': 0, '41:49': 0, '41:51': 0, '41:62': 0, '41:66': 0, '41:67': 0, '41:76': 0,
  '6:1': 0, '6:2': 1448, '6:3': 0, '6:4': 7200, '6:5': 75, '6:6': 9, '6:7': 6, '6:8': 60, '6:9': 0, '6:12': 1, '6:18': 0, '6:23': 0 };
// options that do something at once, and whose failure the program must hear of
const NOW = new Set(['0:32', '0:35', '0:36', '0:37', '0:38', '0:39', '0:40', '41:17', '41:20', '41:21']);
// (taken and forgotten: there is one adapter; and filters, which nothing here runs)
const IGNORED = new Set(['1:25', '1:26', '1:27', '0:50', '41:76']);

function setOption(s, level, name, v) {
  const key = level + ':' + name;
  if (IGNORED.has(key)) return 0;
  if (level === 1 && (name === 20 || name === 21 || name === 66 || name === 67)) { // SO_RCVTIMEO, SO_SNDTIMEO
    if (v.length < 16) fail(E.INVAL);
    const dv = new DataView(v.buffer, v.byteOffset, 16), ms = Number(dv.getBigInt64(0, true)) * 1000 + Number(dv.getBigInt64(8, true)) / 1000;
    s[name & 1 && name < 60 || name === 67 ? 'sndTimeo' : 'rcvTimeo'] = ms;
    return 0;
  }
  if (level === 1 && (name === 7 || name === 8 || name === 32 || name === 33)) { // SO_SNDBUF, SO_RCVBUF: Linux doubles them; Darwin sizes its own better
    const n = new DataView(v.buffer, v.byteOffset, v.length).getInt32(0, true);
    s.opts.set(`1:${name === 7 || name === 32 ? 7 : 8}`, new Uint8Array(Int32Array.of(Math.max(2304, Math.min(2 * n, 1 << 24))).buffer));
    return 0;
  }
  if (level === 1 && (name === 3 || name === 4 || name === 30 || name === 38 || name === 39)) fail(E.NOPROTOOPT);
  const memberships = NOW.has(key) && name !== 32 && name !== 17;
  if (!(key in DEFAULTS) && key !== '1:13' && !memberships) fail(E.NOPROTOOPT);
  if (level === 6 && s.type !== STREAM) fail(E.OPNOTSUPP);
  if (level === 41 && s.fam !== AF_INET6) fail(E.NOPROTOOPT);
  if (memberships) { s.open(); const e = s.hostOpt(level, name, v); if (e) fail(e); return 0; }
  if (level === 41 && name === 26 && s.local) fail(E.INVAL);
  s.opts.set(key, v);
  if (s.host) { const e = s.hostOpt(level, name, v); if (e && NOW.has(key)) fail(e); }
  return 0;
}
// -> its value's bytes
function getOption(s, level, name) {
  const int = (v) => new Uint8Array(Int32Array.of(v).buffer), key = level + ':' + name;
  if (level === 1) {
    switch (name) {
      case 3: return int(s.type);
      case 4: return int(s.takeErr());
      case 7: return s.opts.get(key) || int(s.type === STREAM ? 87040 : 212992);
      case 8: return s.opts.get(key) || int(s.type === STREAM ? 131072 : 212992);
      case 13: return s.opts.get(key) || new Uint8Array(8);
      case 20: case 21: { const ms = (name === 20 ? s.rcvTimeo : s.sndTimeo) || 0; return new Uint8Array(BigInt64Array.of(BigInt(Math.floor(ms / 1000)), BigInt(Math.floor((ms % 1000) * 1000))).buffer); }
      case 30: return int(s.state === LISTENING ? 1 : 0);
      case 38: return int(s.proto);
      case 39: return int(s.fam);
    }
  }
  if (key === '0:14' || key === '41:24') return int(s.net.cfg.info().mtu);
  if (key === '6:11') { // TCP_INFO
    const h = s.host && s.net.host();
    if (h && !h.call(OP.GETOPT, s.host, 6, 11, 0)) return h.resp.slice(0, h.n);
    const b = new Uint8Array(104);
    b[0] = s.state === LISTENING ? 10 : s.state === CONNECTING ? 2 : s.state !== CONNECTED ? 7 : s.eof ? (s.shutWr ? 9 : 8) : s.shutWr ? 5 : 1;
    return b;
  }
  if (s.opts.has(key)) return s.opts.get(key);
  if (!(key in DEFAULTS) || (level === 41 && s.fam !== AF_INET6)) fail(E.NOPROTOOPT);
  return int(DEFAULTS[key]);
}

// --- the syscalls ----------------------------------------------------------------------------------------
// Each of syscalls.js's goes on as it was for other files; one of ours takes
// its own way. (So nothing there needs to know of these sockets.)
function hook(names, fn) {
  for (const name of [].concat(names)) {
    const nr = SYS[name], was = sys[nr];
    sys[nr] = function (t, a0, a1, a2, a3, a4, a5) {
      const e = t.proc.fds.get(i32(a0));
      if (e && e.file.net) return fn.call(this, t, e.file, a1, a2, a3, a4, a5, a0);
      if (!was) fail(e ? E.NOTSOCK : E.BADF);
      return was.call(this, t, a0, a1, a2, a3, a4, a5);
    };
  }
}
const socketWas = sys[SYS.socket];
sys[SYS.socket] = function (t, a0, a1, a2) {
  const fam = i32(a0), type = i32(a1), proto = i32(a2), kind = type & 0xf;
  if (fam !== AF_INET && fam !== AF_INET6 && fam !== AF_NETLINK) return socketWas.call(this, t, a0, a1, a2);
  const net = netOf(this);
  if (fam === AF_NETLINK) {
    if (kind !== 3 && kind !== DGRAM) fail(E.SOCKTNOSUPPORT);
    if (proto) fail(E.PROTONOSUPPORT); // (NETLINK_ROUTE only)
    return t.proc.allocFd(net.cfg.netlink(type), 0, type & O.CLOEXEC);
  }
  if (kind === 3) fail(E.PERM); // (raw: for root; Wine then asks for ICMP datagrams)
  if (kind !== STREAM && kind !== DGRAM) fail(E.SOCKTNOSUPPORT);
  if (proto && proto !== (kind === STREAM ? 6 : 17) && !(kind === DGRAM && proto === (fam === AF_INET ? 1 : 58))) fail(E.PROTONOSUPPORT);
  return t.proc.allocFd(new NetSocket(net, fam, type, proto), 0, type & O.CLOEXEC);
};

// A sockaddr argument; null: AF_UNSPEC.
function addrArg(k, t, s, p, len) {
  if (len < 2) fail(E.INVAL);
  const b = new Uint8Array(28), n = Math.min(len, 28);
  b.set(k.copyIn(t, p, n));
  const fam = b[0] | b[1] << 8;
  if (fam === 0) return null;
  if (fam !== s.fam) fail(E.AFNOSUPPORT);
  if (len < (fam === AF_INET ? 16 : 24)) fail(E.INVAL);
  return readAddr(b);
}
// Writes an address and its length the way Linux does: cut to the room there is, the length whole.
function putAddr(k, t, s, x, p, lp) {
  if (!lp) return;
  const b = s.sockaddr ? s.sockaddr(x) : new Uint8Array(28);
  if (!s.sockaddr) writeAddr(b, s.seen(x));
  const len = s.sockaddr ? b.length : s.fam === AF_INET ? 16 : 28, lb = k.copyIn(t, lp, 4), room = new DataView(lb.buffer, lb.byteOffset, 4).getInt32(0, true);
  if (room < 0) fail(E.INVAL);
  if (p) k.copyOut(t, p, b.subarray(0, Math.min(len, room)));
  k.copyOut(t, lp, new Uint8Array(Int32Array.of(len).buffer));
}
hook('bind', function (t, s, a1, a2) { return s.bindTo ? s.bindTo(this, t, addr(a1), i32(a2)) : s.bind(t, addrArg(this, t, s, addr(a1), i32(a2)) || fail(E.AFNOSUPPORT)); });
hook('listen', function (t, s, a1) { if (s.bindTo) fail(E.OPNOTSUPP); return s.listen(t, i32(a1)); });
hook('connect', function (t, s, a1, a2) { return s.bindTo ? 0 : s.connect(t, addrArg(this, t, s, addr(a1), i32(a2))); });
hook('shutdown', function (t, s, a1) { if (s.bindTo) fail(E.OPNOTSUPP); return s.shutdown(t, i32(a1)); });
hook(['accept', 'accept4'], function (t, s, a1, a2, a3) {
  if (s.bindTo || s.type !== STREAM) fail(E.OPNOTSUPP);
  if (s.state !== LISTENING) fail(E.INVAL);
  const p = addr(a1), lp = addr(a2), flags = t.nr === SYS.accept4 ? i32(a3) : 0;
  return until(this, t, s.rq, () => {
    if (!s.backlog.length) s.accept();
    const c = s.backlog.shift();
    if (!c) return BLOCK;
    c.flags = O.RDWR | (flags & O.NONBLOCK);
    const fd = t.proc.allocFd(c, 0, flags & O.CLOEXEC);
    c.unref(this); // (the backlog's reference)
    if (p) putAddr(this, t, c, c.remote, p, lp);
    this.pollChanged();
    return fd;
  }, null, s.flags & O.NONBLOCK, s.rcvTimeo);
});
hook('getsockname', function (t, s, a1, a2) { putAddr(this, t, s, s.sockaddr ? null : s.local || s.any(), addr(a1), addr(a2)); return 0; });
hook('getpeername', function (t, s, a1, a2) {
  if (s.sockaddr || !s.remote || (s.type === STREAM && s.state !== CONNECTED)) fail(E.NOTCONN);
  putAddr(this, t, s, s.remote, addr(a1), addr(a2));
  return 0;
});
hook('setsockopt', function (t, s, a1, a2, a3, a4) {
  if (s.bindTo) return 0;
  const n = i32(a4);
  if (n < 0 || n > 4096) fail(E.INVAL);
  return setOption(s, i32(a1), i32(a2), n ? this.copyIn(t, addr(a3), n) : new Uint8Array(4));
});
hook('getsockopt', function (t, s, a1, a2, a3, a4) {
  const lb = this.copyIn(t, addr(a4), 4), room = new DataView(lb.buffer, lb.byteOffset, 4).getInt32(0, true);
  if (room < 0) fail(E.INVAL);
  const v = s.bindTo ? new Uint8Array(4) : getOption(s, i32(a1), i32(a2)), n = Math.min(room, v.length);
  this.copyOut(t, addr(a3), v.subarray(0, n));
  this.copyOut(t, addr(a4), new Uint8Array(Int32Array.of(n).buffer));
  return 0;
});
hook('sendto', function (t, s, a1, a2, a3, a4, a5) {
  const cur = new Cursor(this, t, [{ p: addr(a1), n: Number(a2) }]), to = addr(a4) && !s.bindTo ? addrArg(this, t, s, addr(a4), i32(a5)) : null;
  return s.send(t, cur, i32(a3), to);
});
hook('recvfrom', function (t, s, a1, a2, a3, a4, a5) {
  const cur = new Cursor(this, t, [{ p: addr(a1), n: Number(a2) }]), p = addr(a4), lp = addr(a5), info = {};
  return then(s.recv(t, cur, i32(a3), info), () => {
    if (p && info.d) putAddr(this, t, s, info.d.from, p, lp);
    else if (p && lp) this.copyOut(t, lp, new Uint8Array(4)); // (a stream's: none)
  });
});
hook('read', function (t, s, a1, a2) { return s.recv(t, new Cursor(this, t, [{ p: addr(a1), n: Number(a2) }]), 0); });
hook('readv', function (t, s, a1, a2) { return s.recv(t, new Cursor(this, t, iovOf(this, t, addr(a1), i32(a2))), 0); });
hook('write', function (t, s, a1, a2) { return s.send(t, new Cursor(this, t, [{ p: addr(a1), n: Number(a2) }]), 0); });
hook('writev', function (t, s, a1, a2) { return s.send(t, new Cursor(this, t, iovOf(this, t, addr(a1), i32(a2))), 0); });
// fn once a call has its (good) result, now or after waiting
function then(r, fn) {
  if (r instanceof Retry) return new Retry(() => { const x = r.fn(); return x === BLOCK ? x : then(x, fn); });
  if (r >= 0) fn(r);
  return r;
}
// struct msghdr { void* name; u32 namelen; iovec* iov; size_t iovlen; void* control; size_t controllen; int flags; }
hook('sendmsg', function (t, s, a1, a2) {
  const h = this.copyIn(t, addr(a1), 56), hv = new DataView(h.buffer, h.byteOffset, 56), name = addr(hv.getBigUint64(0, true)), len = hv.getUint32(8, true);
  const cur = new Cursor(this, t, iovOf(this, t, addr(hv.getBigUint64(16, true)), Number(hv.getBigUint64(24, true))));
  return s.send(t, cur, i32(a2), name && len && !s.bindTo && s.type !== STREAM ? addrArg(this, t, s, name, len) : null);
});
hook('recvmsg', function (t, s, a1, a2) {
  const m = addr(a1), h = this.copyIn(t, m, 56), hv = new DataView(h.buffer, h.byteOffset, 56);
  const name = addr(hv.getBigUint64(0, true)), ctl = addr(hv.getBigUint64(32, true)), room = ctl ? Number(hv.getBigUint64(40, true)) : 0;
  const cur = new Cursor(this, t, iovOf(this, t, addr(hv.getBigUint64(16, true)), Number(hv.getBigUint64(24, true)))), info = {};
  return then(s.recv(t, cur, i32(a2), info), () => {
    let flags = info.flags || 0, used = 0;
    if (info.d && s.type === DGRAM && s.opt) {
      for (const [level, type, data] of ancillary(s, info.d)) {
        const need = 16 + data.length;
        if (used + need > room) { flags |= MSG.CTRUNC; break; }
        const c = new Uint8Array((need + 7) & ~7), cv = new DataView(c.buffer);
        cv.setBigUint64(0, BigInt(need), true);
        cv.setInt32(8, level, true);
        cv.setInt32(12, type, true);
        c.set(data, 16);
        const n = Math.min(c.length, room - used);
        this.copyOut(t, ctl + used, c.subarray(0, n));
        used += n;
      }
    }
    if (name && info.d) {
      const nb = hv.getUint32(8, true), b = s.sockaddr ? s.sockaddr(info.d.from) : new Uint8Array(28);
      if (!s.sockaddr) writeAddr(b, s.seen(info.d.from));
      const n = s.sockaddr ? b.length : s.fam === AF_INET ? 16 : 28;
      this.copyOut(t, name, b.subarray(0, Math.min(n, nb)));
      hv.setUint32(8, n, true);
    } else hv.setUint32(8, 0, true);
    hv.setBigUint64(40, BigInt(used), true);
    hv.setInt32(48, flags, true);
    this.copyOut(t, m + 8, h.subarray(8, 12));
    this.copyOut(t, m + 40, h.subarray(40, 52));
  });
});
// The control messages a datagram comes with, as far as asked for.
function ancillary(s, d) {
  const out = [], int = (v) => new Uint8Array(Int32Array.of(v).buffer);
  if (s.fam === AF_INET) {
    if (s.opt(0, 8, 0)) { const b = new Uint8Array(12); b.set(int(d.ifindex)); b.set(d.dst.a, 4); b.set(d.dst.a, 8); out.push([0, 8, b]); }
    if (s.opt(0, 12, 0)) out.push([0, 2, int(d.ttl)]);
    if (s.opt(0, 13, 0)) out.push([0, 1, Uint8Array.of(d.tos)]);
  } else {
    if (s.opt(41, 49, 0)) { const b = new Uint8Array(20); b.set(s.seen(d.dst).a); b.set(int(d.ifindex), 16); out.push([41, 50, b]); }
    if (s.opt(41, 51, 0)) out.push([41, 52, int(d.ttl)]);
    if (s.opt(41, 66, 0)) out.push([41, 67, int(d.tos)]);
  }
  return out;
}
// (musl asks for an interface's index on an AF_UNIX socket)
UnixSocket.prototype.ioctl = function (k, t, req, p) { return netOf(k).cfg.ioctl(t, req, p); };

// --- files and snapshots ------------------------------------------------------------------------------------
// The files about the network (netcfg.js), for openFile and statPath: a File, or null.
function netFile(k, path) {
  return /^\/(etc\/(resolv\.conf|hosts|services|host\.conf)$|proc\/(self\/)?net\/|proc\/sys\/net\/|sys\/class\/net\/)/.test(path) ? netOf(k).cfg.file(path) : null;
}
// A saved system's sockets: those between guest processes go on where they
// were; the host's are gone (a page later, a day later): a connection reads as
// reset, a bound or listening socket is made again when it's next used.
function saveSocket(s, addBlob) {
  if (s.bindTo) return { type: 'netlink', stype: s.type, groups: s.groups };
  const at = (x) => (x ? { v: x.v, a: [...x.a], port: x.port, scope: x.scope } : null);
  return { type: 'inet', fam: s.fam, stype: s.type, proto: s.proto, state: s.state, local: at(s.local), remote: at(s.remote),
    opts: [...s.opts].map(([key, v]) => [key, [...v]]), err: s.err, shutRd: s.shutRd, shutWr: s.shutWr, eof: s.eof, hosted: !!s.host,
    rx: addBlob(s.rx.bytes()), dq: s.dq.map((d) => ({ data: addBlob(d.data), from: at(d.from), dst: at(d.dst), ifindex: d.ifindex, ttl: d.ttl, tos: d.tos })),
    peer: null, backlog: [], maxBacklog: s.maxBacklog, rcvTimeo: s.rcvTimeo, sndTimeo: s.sndTimeo };
}
function loadSocket(k, r) {
  const net = netOf(k);
  if (r.type === 'netlink') { const s = net.cfg.netlink(r.stype); s.groups = r.groups; if (s.groups) net.cfg.listeners.add(s); return s; }
  return new NetSocket(net, r.fam, r.stype, r.proto);
}
function linkSocket(k, s, r, files, blob) { // (once every file exists)
  const at = (x) => (x ? { v: x.v, a: Uint8Array.from(x.a), port: x.port, scope: x.scope } : null);
  Object.assign(s, { state: r.state, remote: at(r.remote), err: r.err, shutRd: r.shutRd, shutWr: r.shutWr, eof: r.eof, maxBacklog: r.maxBacklog,
    rcvTimeo: r.rcvTimeo, sndTimeo: r.sndTimeo, peer: r.peer === null ? null : files[r.peer], backlog: r.backlog.map((x) => files[x]) });
  for (const [key, v] of r.opts) s.opts.set(key, Uint8Array.from(v));
  s.rx.push(blob(r.rx));
  s.dq = r.dq.map((d) => ({ data: blob(d.data), from: at(d.from), dst: at(d.dst), ifindex: d.ifindex, ttl: d.ttl, tos: d.tos }));
  s.dqBytes = s.dq.reduce((n, d) => n + d.data.length, 0);
  if (r.local) { s.local = at(r.local); if (s.type !== STREAM || s.state === NEW || s.state === LISTENING) s.net.register(s); }
  if (!r.hosted) return;
  if (s.type === STREAM && (s.state === CONNECTED || s.state === CONNECTING)) { s.err = E.CONNRESET; s.state = DEAD; s.eof = true; return; }
  s.net.lost.push(s);
}
// (after a restore, from the kernel's loop: what listened or was bound does again)
Net.prototype.reopen = function () {
  for (const s of this.lost.splice(0)) {
    if (s.refs <= 0) continue;
    try {
      const h = s.open();
      if (s.state === LISTENING) h.call(OP.LISTEN, s.host, s.maxBacklog, 0, 0);
    } catch (e) { this.k.log(`[net] port ${s.local ? s.local.port : 0} isn't free any more`); }
  }
};

// (from the kernel's loop, each time around)
Kernel.prototype.netEvents = function () {
  if (this.net.lost.length) this.net.reopen();
  this.net.drain();
};

Object.assign(module.exports, { Net, NetSocket, netOf, netFile, saveSocket, loadSocket, linkSocket, until }); // (syscalls.js has this object already)
