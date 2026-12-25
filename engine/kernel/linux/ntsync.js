// /dev/ntsync: Windows' synchronization objects in the kernel, as Linux's
// ntsync driver has them (include/uapi/linux/ntsync.h; build/sysroot's
// linux/ntsync.h). Wine 11 uses it for "in-process" synchronization: the
// wineserver makes an object per event, mutex and semaphore and hands each
// client a descriptor for it, and every wait, set and release after that is
// one ioctl here instead of a request to the wineserver (a round trip through
// two more threads, ~0.45 ms on the phone; games poll WaitForSingleObject(h, 0)
// every frame).
//
// A signal, release or unlock hands the object to its waiters right away, in
// the order they came (pulse included: it has to reach them before it is
// reset); a waiter that gets it is marked done, and its retried syscall only
// reports what it got.
//
// The objects' states are in memory the threads share (NtShared), changed by
// atomic operations only, here and there: a set, a reset, a release, an unlock
// and a wait that needn't wait are done by the thread itself (thread_core.js
// ntsyncHere), with no request to this worker (0.17 ms each in a big level,
// 62 a frame on its game thread). A thread that must sleep comes here; one
// that raises an object somebody sleeps on leaves the object in the ring and
// rings the bell, and goes on: the waiters are woken here (drain).
// Most sleep without coming here at all (thread_core.js ntPark): a waiter puts
// its slot's bit on each object it waits for, looks again, and sleeps on its
// own word (SEQ); who raises the object taps one of them (all, for a
// manual-reset event), and a waiter that leaves an object that is still up
// taps the next. This worker's own changes tap them too (tapThreads).
'use strict';
const performance = globalThis.performance; // (see thread_core.js)

const { File, fail, BLOCK, KError } = require('./kernel.js');
const { E } = require('./abi.js');

const EOWNERDEAD = 130;
const NTSYNC_IOC_CREATE_SEM = 0x40084e80, NTSYNC_IOC_SEM_RELEASE = 0xc0044e81, NTSYNC_IOC_WAIT_ANY = 0xc0284e82,
  NTSYNC_IOC_WAIT_ALL = 0xc0284e83, NTSYNC_IOC_CREATE_MUTEX = 0x40084e84, NTSYNC_IOC_MUTEX_UNLOCK = 0xc0084e85,
  NTSYNC_IOC_MUTEX_KILL = 0x40044e86, NTSYNC_IOC_CREATE_EVENT = 0x40084e87, NTSYNC_IOC_EVENT_SET = 0x80044e88,
  NTSYNC_IOC_EVENT_RESET = 0x80044e89, NTSYNC_IOC_EVENT_PULSE = 0x80044e8a, NTSYNC_IOC_SEM_READ = 0x80084e8b,
  NTSYNC_IOC_MUTEX_READ = 0x80084e8c, NTSYNC_IOC_EVENT_READ = 0x80084e8d;
const NTSYNC_WAIT_REALTIME = 1, NTSYNC_MAX_WAIT_COUNT = 64;
const SEM = 1, MUTEX = 2, EVENT = 3;

// The shared words (i32): [0] the ring's head; the ring; the objects, 8 words
// each; a table a process, fd -> object + 1 (0: not one, or not here).
const NT = { RING: 16, RINGN: 1024, OBJS: 2048, NOBJ: 32768, NPROC: 16, NFD: 8192, TYPE: 0, A: 1, B: 2, DEAD: 3, WAITERS: 4, BITS: 5, NBITS: 96 };
NT.FDS = NT.OBJS + NT.NOBJ * 8;
NT.SEQ = NT.FDS + NT.NPROC * NT.NFD; // (a word a thread slot, the first NBITS: what it sleeps on)
NT.X = NT.SEQ + NT.NBITS; // (a word an object: programs share it. Raising it is a syscall: its waiter is to see what was written to shared memory before, Kernel.syncShared)
NT.WORDS = NT.X + NT.NOBJ;
// Taps the threads asleep on the object at o: one, or all
function tapThreads(w, o, all) {
  for (let i = 0; i < 3; i++) {
    for (let bits = Atomics.load(w, o + NT.BITS + i); bits; bits &= bits - 1) {
      const at = NT.SEQ + 32 * i + (31 - Math.clz32(bits & -bits));
      Atomics.add(w, at, 1);
      Atomics.notify(w, at);
      if (!all) return;
    }
  }
}
class NtShared {
  constructor() {
    this.sab = new SharedArrayBuffer(NT.WORDS * 4);
    this.w = new Int32Array(this.sab);
    this.objs = new Array(NT.NOBJ).fill(null);
    this.free = []; // (first out, first in: a slot is used again as late as can be)
    this.freeAt = 0;
    this.fresh = 0;
    this.tail = 0;
    this.procs = [];
    for (let i = 0; i < NT.NPROC; i++) this.procs.push(i);
  }
  take(o) {
    let i = -1;
    if (this.fresh < NT.NOBJ) i = this.fresh++;
    else if (this.freeAt < this.free.length) { i = this.free[this.freeAt++]; if (this.freeAt > 4096) { this.free.splice(0, this.freeAt); this.freeAt = 0; } }
    if (i >= 0) this.objs[i] = o;
    return i;
  }
  give(i) { this.w[NT.X + i] = 0; this.w.fill(0, NT.OBJS + 8 * i, NT.OBJS + 8 * i + 8); this.objs[i] = null; this.free.push(i); }
  // objects that threads raised while someone slept on them
  drain(k) {
    let any = false;
    while (this.tail !== Atomics.load(this.w, 0)) {
      const at = NT.RING + (this.tail & (NT.RINGN - 1)), v = Atomics.load(this.w, at);
      if (!v) break; // (being written: its bell comes after)
      Atomics.store(this.w, at, 0);
      this.tail = (this.tail + 1) | 0;
      const o = this.objs[v - 1];
      if (o) o.wake(k);
      any = true;
    }
    return any;
  }
}
let shared = null; // (one kernel a worker)
const ntShared = () => shared || (shared = new NtShared());

// A process's descriptors, with what its threads need to find an object by its fd
class FdMap extends Map {
  constructor() { super(); this.idx = undefined; }
  at(fd) {
    if (this.idx === undefined) { const p = ntShared().procs.shift(); this.idx = p === undefined ? -1 : p; }
    return this.idx < 0 || fd >= NT.NFD ? -1 : NT.FDS + this.idx * NT.NFD + fd;
  }
  set(fd, e) {
    const o = e.file instanceof NtsyncObj ? e.file : null, was = this.get(fd);
    if (o || (was && was.file instanceof NtsyncObj)) { const at = this.at(fd); if (at >= 0) Atomics.store(ntShared().w, at, o && o.slot >= 0 ? o.slot + 1 : 0); }
    if (o && o.slot >= 0) { // (the wineserver, which made it, has them all; then who uses it: more than one?)
      if (o.maker === undefined) o.maker = this;
      else if (o.maker !== this && o.user !== this) { if (o.user === undefined) o.user = this; else Atomics.store(ntShared().w, NT.X + o.slot, 1); }
    }
    return super.set(fd, e);
  }
  delete(fd) {
    const was = this.get(fd);
    if (was && was.file instanceof NtsyncObj) { const at = this.at(fd); if (at >= 0) Atomics.store(ntShared().w, at, 0); }
    return super.delete(fd);
  }
  index() { this.at(0); return this.idx; }
  // (the process is gone)
  release() {
    if (this.idx === undefined || this.idx < 0) return;
    const at = NT.FDS + this.idx * NT.NFD;
    ntShared().w.fill(0, at, at + NT.NFD);
    ntShared().procs.push(this.idx);
    this.idx = -1;
  }
}

// The threads waiting on an object, first come first served (the kernel's
// unblock() takes a thread out of every .threads it waits in).
class Counted extends Set { // (how many: the threads look before they ring)
  add(t) { super.add(t); if (this.w) Atomics.store(this.w, this.at, this.size); return this; }
  delete(t) { const r = super.delete(t); if (this.w) Atomics.store(this.w, this.at, this.size); return r; }
}
class Waiters {
  constructor(w, at) { this.threads = new Counted(); this.threads.w = w; this.threads.at = at; }
  add(t) { this.threads.add(t); t.waitingOn.add(this); }
}

class NtsyncObj extends File {
  // sem: a = count, b = max; mutex: a = owner (0: free), b = recursion count; event: a = manual, b = signaled
  constructor(type, a, b) {
    super('ntsync');
    this.type = type;
    this.slot = ntShared().take(this);
    this.w = this.slot >= 0 ? ntShared().w : new Int32Array(8); // (none left: known here only)
    this.o = this.slot >= 0 ? NT.OBJS + 8 * this.slot : 0;
    this.a = a >>> 0;
    this.b = b >>> 0;
    this.ownerdead = false;
    Atomics.store(this.w, this.o + NT.TYPE, type);
    this.q = new Waiters(this.w, this.o + NT.WAITERS);
  }
  get a() { return Atomics.load(this.w, this.o + NT.A) >>> 0; }
  set a(v) { Atomics.store(this.w, this.o + NT.A, v | 0); }
  get b() { return Atomics.load(this.w, this.o + NT.B) >>> 0; }
  set b(v) { Atomics.store(this.w, this.o + NT.B, v | 0); }
  get ownerdead() { return Atomics.load(this.w, this.o + NT.DEAD) !== 0; }
  set ownerdead(v) { Atomics.store(this.w, this.o + NT.DEAD, v ? 1 : 0); }
  release() { // (its last descriptor and waiter are gone)
    if (this.slot >= 0) { const s = this.slot; this.slot = -1; this.w = this.w.slice(this.o, this.o + 8); this.o = 0; this.q.threads.w = null; ntShared().give(s); }
  }
  ready(owner) {
    if (this.type === SEM) return this.a > 0;
    if (this.type === MUTEX) return this.a === 0 || this.a === owner;
    return this.b !== 0;
  }
  // (false: a thread was quicker) thread_core.js ntsyncHere does the same
  take(w) {
    const m = this.w, A = this.o + NT.A, B = this.o + NT.B;
    if (this.type === SEM) {
      for (let v = Atomics.load(m, A); v !== 0;) {
        const r = Atomics.compareExchange(m, A, v, v - 1);
        if (r === v) return true;
        v = r;
      }
      return false;
    }
    if (this.type === MUTEX) {
      const me = w.owner | 0, v = Atomics.compareExchange(m, A, 0, me);
      if (v !== 0 && v !== me) return false;
      if (v === 0 && Atomics.exchange(m, this.o + NT.DEAD, 0)) w.ownerdead = true;
      Atomics.add(m, B, 1); // (only its owner touches it)
      return true;
    }
    if (this.a) return this.b !== 0; // (a manual-reset event stays set; an auto-reset one is consumed)
    return Atomics.compareExchange(m, B, 1, 0) === 1;
  }
  untake(w) {
    if (this.type === SEM) Atomics.add(this.w, this.o + NT.A, 1);
    else if (this.type === MUTEX) { if (Atomics.sub(this.w, this.o + NT.B, 1) === 1) this.a = 0; }
    else if (!this.a) this.b = 1;
  }
  // Its state rose: its waiters get it while it lasts, in order.
  wake(k) {
    for (const t of this.q.threads) {
      const w = t.ntWait;
      if (!w || w.done || !tryWait(w)) continue;
      k.unblock(t); // (off every queue; the retry reports w)
      t.retry = w.fn;
      // (it has what it waited for: a signal now waits until its ioctl
      // returns, instead of interrupting it and losing what it took)
      t.noInterrupt = true;
      k.makeRunnable(t);
    }
    if (this.slot >= 0 && this.up()) tapThreads(this.w, this.o, this.type === EVENT && this.a !== 0);
  }
  up() { return this.type === SEM ? this.a > 0 : this.type === MUTEX ? this.a === 0 : this.b !== 0; }
  ioctl(k, t, req, p) {
    const dv = t.proc.mm.dv;
    switch (req) {
      case NTSYNC_IOC_SEM_RELEASE: {
        if (this.type !== SEM) fail(E.INVAL);
        const n = dv.getUint32(p, true);
        let prev;
        for (;;) {
          prev = this.a;
          if (prev + n > this.b) fail(E.OVERFLOW);
          if (Atomics.compareExchange(this.w, this.o + NT.A, prev | 0, (prev + n) | 0) === (prev | 0)) break;
        }
        dv.setUint32(p, prev, true);
        this.wake(k);
        return 0;
      }
      case NTSYNC_IOC_SEM_READ:
        if (this.type !== SEM) fail(E.INVAL);
        dv.setUint32(p, this.a, true);
        dv.setUint32(p + 4, this.b, true);
        return 0;
      case NTSYNC_IOC_MUTEX_UNLOCK: {
        if (this.type !== MUTEX) fail(E.INVAL);
        const owner = dv.getUint32(p, true);
        if (!owner) fail(E.INVAL);
        if (this.a !== owner) fail(E.PERM);
        dv.setUint32(p + 4, this.b, true);
        if (--this.b === 0) { this.a = 0; this.wake(k); }
        return 0;
      }
      case NTSYNC_IOC_MUTEX_KILL: {
        if (this.type !== MUTEX) fail(E.INVAL);
        const owner = dv.getUint32(p, true);
        if (!owner) fail(E.INVAL);
        if (this.a !== owner) fail(E.PERM);
        this.ownerdead = true;
        this.a = this.b = 0;
        this.wake(k);
        return 0;
      }
      case NTSYNC_IOC_MUTEX_READ:
        if (this.type !== MUTEX) fail(E.INVAL);
        dv.setUint32(p, this.a, true);
        dv.setUint32(p + 4, this.b, true);
        if (this.ownerdead) fail(EOWNERDEAD);
        return 0;
      case NTSYNC_IOC_EVENT_SET:
      case NTSYNC_IOC_EVENT_PULSE: {
        if (this.type !== EVENT) fail(E.INVAL);
        const prev = Atomics.exchange(this.w, this.o + NT.B, 1);
        this.wake(k);
        if (req === NTSYNC_IOC_EVENT_PULSE) {
          // (threads asleep on it by themselves have to see it up: for a moment, then)
          if (this.slot >= 0 && [0, 1, 2].some((i) => Atomics.load(this.w, this.o + NT.BITS + i))) k.addTimer(1, () => { if (this.slot >= 0) this.b = 0; });
          else this.b = 0;
        }
        dv.setUint32(p, prev, true);
        return 0;
      }
      case NTSYNC_IOC_EVENT_RESET: {
        if (this.type !== EVENT) fail(E.INVAL);
        const prev = Atomics.exchange(this.w, this.o + NT.B, 0);
        dv.setUint32(p, prev, true);
        return 0;
      }
      case NTSYNC_IOC_EVENT_READ:
        if (this.type !== EVENT) fail(E.INVAL);
        dv.setUint32(p, this.a, true);
        dv.setUint32(p + 4, this.b, true);
        return 0;
      default:
        fail(E.NOTTY);
    }
  }
  stat() { return { mode: 0o20666, ino: this.ino, rdev: 0 }; }
}

// Can the wait be satisfied now? Then it takes what it waits for.
function tryWait(w) {
  if (w.done) return true;
  if (w.all) {
    if (w.objs.length && w.objs.every((o) => o.ready(w.owner))) {
      // (the same object twice in a wait-all is refused when the wait starts)
      let i = 0;
      while (i < w.objs.length && w.objs[i].take(w)) i++;
      if (i === w.objs.length) { w.index = 0; w.done = true; return true; }
      while (i-- > 0) w.objs[i].untake(w); // (a thread took one of them meanwhile: not all, so none)
    }
  } else {
    for (let i = 0; i < w.objs.length; i++) {
      if (w.objs[i].take(w)) {
        w.index = i;
        w.done = true;
        return true;
      }
    }
  }
  if (w.alert && w.alert.take(w)) {
    w.index = w.objs.length;
    w.done = true;
    return true;
  }
  return false;
}

class NtsyncDevice extends File {
  constructor() { super('ntsync-device'); }
  ioctl(k, t, req, p) {
    const dv = t.proc.mm.dv;
    k.stats.ntsync = (k.stats.ntsync || 0) + 1;
    switch (req) {
      case NTSYNC_IOC_CREATE_SEM: {
        const count = dv.getUint32(p, true), max = dv.getUint32(p + 4, true);
        if (count > max) fail(E.INVAL);
        return t.proc.allocFd(new NtsyncObj(SEM, count, max), 0, true);
      }
      case NTSYNC_IOC_CREATE_MUTEX: {
        const owner = dv.getUint32(p, true), count = dv.getUint32(p + 4, true);
        if (!owner !== !count) fail(E.INVAL);
        return t.proc.allocFd(new NtsyncObj(MUTEX, owner, count), 0, true);
      }
      case NTSYNC_IOC_CREATE_EVENT:
        return t.proc.allocFd(new NtsyncObj(EVENT, dv.getUint32(p, true) ? 1 : 0, dv.getUint32(p + 4, true) ? 1 : 0), 0, true);
      case NTSYNC_IOC_WAIT_ANY:
      case NTSYNC_IOC_WAIT_ALL:
        return wait(k, t, p, req === NTSYNC_IOC_WAIT_ALL);
      default:
        fail(E.NOTTY);
    }
  }
  stat() { return { mode: 0o20666, ino: this.ino, rdev: 0x0a7d }; }
}

// struct ntsync_wait_args: u64 timeout (ns, absolute; ~0: none), u64 objs (an
// array of int fds), u32 count, u32 index (out), u32 flags, u32 owner, u32 alert, u32 pad
function wait(k, t, p, all) {
  const dv = t.proc.mm.dv;
  let w = t.ntWait;
  if (!w || w.nsys !== t.nsys) {
    // a new wait (not the retry of a parked one)
    const count = dv.getUint32(p + 16, true);
    if (count > NTSYNC_MAX_WAIT_COUNT) fail(E.INVAL);
    const objsAt = Number(dv.getBigUint64(p + 8, true) & 0xffffffffn), objs = [];
    for (let i = 0; i < count; i++) {
      const f = t.proc.file(dv.getInt32(objsAt + 4 * i, true));
      if (!(f instanceof NtsyncObj)) fail(E.INVAL);
      if (all && objs.includes(f)) fail(E.INVAL);
      objs.push(f);
    }
    const alertFd = dv.getUint32(p + 32, true);
    let alert = null;
    if (alertFd) {
      alert = t.proc.file(alertFd);
      if (!(alert instanceof NtsyncObj)) fail(E.INVAL);
    }
    const timeout = dv.getBigUint64(p, true), flags = dv.getUint32(p + 24, true);
    // (the deadline on this worker's clock: monotonic time counts from the boot epoch, as the threads' clock_gettime has it)
    const deadline = timeout === 0xffffffffffffffffn ? Infinity
      : Number(timeout) / 1e6 + (flags & NTSYNC_WAIT_REALTIME ? 0 : k.bootEpoch || 0) - performance.timeOrigin;
    w = t.ntWait = { nsys: t.nsys, objs, all, alert, owner: dv.getUint32(p + 28, true), deadline, done: false, index: -1, ownerdead: false, fn: null };
    w.fn = () => wait(k, t, p, all);
    for (const o of objs) o.refs++; // (they outlive a close during the wait)
    if (alert) alert.refs++;
  }
  if (!w.done) tryWait(w);
  if (!w.done && performance.now() < w.deadline) {
    for (const o of w.objs) o.q.add(t);
    if (w.alert) w.alert.q.add(t);
    // (raised between the look and the sleep, by a thread that saw nobody waiting: it counts now, so look again)
    if (tryWait(w)) {
      k.unblock(t);
      return wait(k, t, p, all);
    }
    if (w.deadline !== Infinity && (!t.timer || t.timer.dead)) t.timer = k.addTimer(w.deadline - performance.now(), () => k.makeRunnable(t));
    return BLOCK;
  }
  // over: what it got, or the time ran out
  t.ntWait = null;
  for (const o of w.objs) o.unref(k);
  if (w.alert) w.alert.unref(k);
  if (!w.done) fail(E.TIMEDOUT);
  dv.setUint32(p + 20, w.index, true);
  if (w.ownerdead) fail(EOWNERDEAD);
  return 0;
}

Object.assign(require('./kernel.js').ntHooks, { FdMap, shared: ntShared, tap: (slot) => { if (slot < NT.NBITS) { const w = ntShared().w; Atomics.add(w, NT.SEQ + slot, 1); Atomics.notify(w, NT.SEQ + slot); } } }); // (this file needs that one first)
module.exports = { NtsyncDevice, NtsyncObj, FdMap, ntShared, NT, tapThreads };
