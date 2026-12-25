// A guest thread's worker, host-neutral: runs the thread's translated code
// (kernel/runtime.js in async mode, units and regions fetched from the
// translator) against its process's memory, and takes its syscalls to the
// kernel worker (kernel/linux/kernel.js) through its slot, except the few it can
// do alone (futex waits and wakes on the shared memory, clocks).
// runThread(env): env.data (spawn info), env.post(msg), and optionally
// env.unitBroker, env.threadMap, env.dumpDir + env.dump(name, bytes). Needs
// FexRuntime. (FexLinuxThread.UnitCache: the broker's side, for hosts.)
(function (G) {
'use strict';
// (a worker's `performance` is a getter JSC can't cache: every performance.now()
// looked it up the slow way, in game about a third of a core)
const performance = globalThis.performance;

// (M:N) Waits until a[i] isn't v, or ms pass: 'ok' or 'timed-out'. The limit is
// the clock's to keep (web/clock_web.js; limit: this thread's place there),
// not a timer of waitAsync's own; without a clock (the Mac's tools) it is.
// A notify wakes an Atomics.waitAsync promptly as a rule, but once in a while
// one got lost for good (wineserver's worker, alone and idle, stayed waiting
// for a kernel reply that had come). So the words of all this worker's waits
// are looked at every LOOK_MS: one that has changed, and still is the next
// time, was lost. (A notify with no change to the word isn't seen by that,
// which futex callers tolerate: they wait while the word holds.)
const LOOK_MS = 50;
const looks = new Set();
let lookTimer = 0;
function look() {
  for (const x of looks) {
    if (Atomics.load(x.a, x.i) === x.v) { x.seen = false; continue; }
    if (!x.seen) { x.seen = true; continue; }
    looks.delete(x);
    Atomics.notify(x.a, x.i); // (or its waiter, still in the word's list, takes another's wake-up)
    x.done('ok');
  }
  if (!looks.size) { clearInterval(lookTimer); lookTimer = 0; }
}
async function waitWord(a, i, v, ms = Infinity, limit = null) {
  const until = performance.now() + ms;
  for (;;) {
    if (Atomics.load(a, i) !== v) return 'ok';
    const left = until - performance.now();
    if (left <= 0) return 'timed-out';
    const w = limit || left === Infinity ? Atomics.waitAsync(a, i, v) : Atomics.waitAsync(a, i, v, left);
    if (!w.async) continue;
    if (limit && left !== Infinity) limit.set(left, a, i); // (after the waitAsync: it may be over at once)
    const r = await new Promise((done) => {
      const x = { a, i, v, done, seen: false };
      looks.add(x);
      if (!lookTimer) lookTimer = setInterval(look, LOOK_MS);
      w.value.then((how) => { looks.delete(x); done(how); });
    });
    if (limit && left !== Infinity) limit.clear();
    if (r === 'ok') return performance.now() >= until && Atomics.load(a, i) === v ? 'timed-out' : 'ok';
  }
}

// (M:N) to the back of the worker's queue: a task, after those of its other
// threads whose waits ended (a message to itself: quicker than a timer)
const yieldQueue = [];
let yieldChannel = null;
function yieldWorker() {
  if (!yieldChannel) {
    yieldChannel = new MessageChannel();
    yieldChannel.port1.onmessage = () => { const r = yieldQueue.shift(); if (r) r(); };
  }
  return new Promise((r) => { yieldQueue.push(r); yieldChannel.port2.postMessage(0); });
}

// (how long the worker's threads ran, and each of them: web/thread_web.js)
const ran = { ms: 0, by: new Map(), add(tid, ms) { this.ms += ms; this.by.set(tid, (this.by.get(tid) || 0) + ms); } };
G.__ran = ran;

// (M:N) The dispatcher's module, compiled once for the worker's threads (it
// is the same for all; each instantiates it with its own thread base)
let dispatcherCache = null;
function dispatcherModule(bytes) {
  if (!dispatcherCache || dispatcherCache.n !== bytes.length) dispatcherCache = { n: bytes.length, module: new WebAssembly.Module(bytes) };
  return dispatcherCache.module;
}

function runThread(env) {
  const { pid, tid, tb, mem, space, slot, ksab, cfg, dispatcher, xlat, bootEpoch } = env.data;
  const gv = G.FexRuntime.memViews(env.data);
    const post = env.post;
  const SLOT_BASE = 256, SLOT_SIZE = 128;
  const S_IDLE = 0, S_REQ = 1, S_DONE = 2, F_REDIRECT = 1, F_EXIT = 2;
  const NR_FAULT = 0x10000, NR_SIGCHECK = 0x10002;
  const W_SIGPEND = 20, W_FUTEX = 21; // slot words: a signal waits for us; the address we futex-wait on
  const W_UNCODE = 27, W_UNCODE_LO = 28, W_UNCODE_HI = 29; // (kernel.js codeGone: code we may have translated went away)
  let dropRange = null; // (what to drop once the thread is back in its loop)
  let flushAll = false; // (a new code epoch: all of it)
  const codeEpoch = env.data.codeEpoch ? new Int32Array(env.data.codeEpoch) : null;
  const STOP = 2; // a RIP the guest never reaches: the dispatcher runs until a miss
  const BREAK_RIP = 4;

  const k32 = new Int32Array(ksab), k64 = new BigInt64Array(ksab);
  const s32 = (SLOT_BASE + slot * SLOT_SIZE) >> 2, s64 = s32 >> 1;
  const EXIT = { exit: true }, REDIRECT = { redirect: true };
  const stats = { kcalls: 0, local: 0, kwaitMs: 0, aliveMs: 0 };
  const bornAt = performance.now();

  // A thread that waits a while collects its garbage first (once per stretch
  // of work): its engine collects only as it allocates, and one that then
  // waits for good (most of a game's threads, most of the time) kept all it
  // made while it worked, ~10+ MB a thread. (idleGcMs 0: never)
  const idleGcMs = env.data.idleGcMs || 0; // (off by default: see runtime.js gcPressure)
  let workSinceGc = 0;
  function idleGc() {
    if (workSinceGc < 64) return;
    workSinceGc = 0;
    try { for (let i = 0; i < 8; i++) new Uint8Array(new ArrayBuffer(64 << 20))[0] = 1; } catch (e) { /* (address space: next time) */ }
    stats.idleGcs = (stats.idleGcs || 0) + 1;
  }

  const kspin = env.data.kspinMs || 0;
  // A kernel call's parts: the request (into the slot, then the doorbell);
  // a spin while the answer is microseconds away (see kernel.js spinMs); and
  // the answer (or the exit or redirect the kernel asks for).
  function kcallPost(nr, a0, a1, a2, a3, a4, a5) {
    stats.kcalls++;
    workSinceGc++;
    k64[s64 + 1] = BigInt(nr);
    k64[s64 + 2] = a0 || 0n;
    k64[s64 + 3] = a1 || 0n;
    k64[s64 + 4] = a2 || 0n;
    k64[s64 + 5] = a3 || 0n;
    k64[s64 + 6] = a4 || 0n;
    k64[s64 + 7] = a5 || 0n;
    Atomics.store(k32, s32, S_REQ);
    Atomics.add(k32, 0, 1);
    Atomics.notify(k32, 0);
  }
  function kcallSpun(w0, spin = kspin) {
    if (spin) {
      const until = w0 + spin;
      for (let n = 1; Atomics.load(k32, s32) !== S_DONE; n++) if ((n & 63) === 0 && performance.now() >= until) break;
    }
    return Atomics.load(k32, s32) === S_DONE;
  }
  function kcallFinish(nr, w0, a0, a1, a2, a3) {
    const flags = k32[s32 + 1], r = k64[s64 + 8];
    Atomics.store(k32, s32, S_IDLE);
    const waited = performance.now() - w0;
    stats.kwaitMs += waited;
    if (prof) { const e = prof.k.get(nr) || [0, 0]; e[0]++; e[1] += waited; prof.k.set(nr, e); }
    // (slowWait=MS: syscalls that took longer, to find stalls)
    if (env.data.slowWait && waited > env.data.slowWait) post({ op: 'log', m: `[tid ${tid}] syscall ${nr} (${a0}, ${a1}, ${a2}, ${a3}) took ${waited.toFixed(0)} ms -> ${r}` });
    if (flags & F_EXIT) throw EXIT;
    if (flags & F_REDIRECT) throw REDIRECT;
    return r;
  }
  // (faultSpin=MS: a page fault spins that long for the kernel's answer
  // before sleeping: a page-in from the file store is a few microseconds of
  // the kernel's time, and the sleep and the wake-up were most of it)
  const faultSpin = env.data.faultSpinMs || 0;
  // (blocking the worker: its only thread)
  function kcall(nr, a0, a1, a2, a3, a4, a5) {
    const w0 = performance.now();
    kcallPost(nr, a0, a1, a2, a3, a4, a5);
    if (!kcallSpun(w0, nr === 0x10003 && faultSpin ? faultSpin : kspin)) { // (0x10003: NR_PAGEFAULT, declared further down)
      for (let idle = !idleGcMs; ;) {
        const v = Atomics.load(k32, s32);
        if (v === S_DONE) break;
        if (idle) Atomics.wait(k32, s32, v);
        else if (Atomics.wait(k32, s32, v, idleGcMs) === 'timed-out') { idle = true; idleGc(); }
      }
    }
    return kcallFinish(nr, w0, a0, a1, a2, a3);
  }
  // M:N (env.data.mn: this worker runs several guest threads): a wait
  // suspends only this thread (JSPI; see e.syswait in runtime.js)
  const mn = !!env.data.mn;
  // (slot word 19: where this thread waits, for the kernel's thread dump;
  // 0 running, 1 kernel, 2 futex, 3 yield, 4 unit, 5 gpu)
  const W_WAITS = 19;
  // (leaving a wait: the kernel may be clearing this thread's TLB right now,
  // the word marked | 0x100 meanwhile (pager.js clearParkedTLBs): this thread
  // runs translated code again only once that's done)
  let blockedFrom = 0; // (a thread that blocks its worker: a wait inside its running time)
  const waitsAt = (w) => {
    if (solo && !waitingSince) {
      if (w) blockedFrom = blockedFrom || performance.now();
      else if (blockedFrom) { ran.add(tid, blockedFrom - performance.now()); blockedFrom = 0; }
    }
    if (w) { k32[s32 + W_WAITS] = w; return; }
    for (;;) {
      const v = Atomics.load(k32, s32 + W_WAITS);
      if (v & 0x100) continue;
      if (Atomics.compareExchange(k32, s32 + W_WAITS, v, 0) === v) return;
    }
  };
  const PENDING = -(1n << 63n); // (backend.h SyscallWait: no syscall returns it)
  // A thread with a worker of its own (env.data.solo: the page's mnSolo and
  // soloTids) has nobody to step aside for: its waits block, a futex sleep
  // and wake. Suspending (JSPI) copies the stack out and back and walks its
  // frames, and the wake is a promise's turn of the event loop: 5-8% of
  // a game's render thread, and the delay each time. The event loop still gets
  // a turn every LOOP_MS (this worker's collections run from its timers).
  const solo = mn && !!env.data.solo, LOOP_MS = 100;
  let loopAt = performance.now(); // (its last turn)
  const mayBlock = () => (solo ? loopAt + LOOP_MS - performance.now() : 0); // (how long, ms)
  let pending = null; // (mn) the rest of the syscall this thread waits in: () => Promise<result>
  // sched_yield in a spin: a game waiting for another thread polls the clock
  // and yields (a big game's load: per round 4 clock_gettime, 2 getrusage, 1
  // sched_yield, ~150k rounds a second on one thread, a core held at 100%).
  // Past yieldSpin yields in a row with only those calls between, each yield
  // sleeps yieldSleepMs instead: the thread stops holding a core the threads
  // it waits for need (and heating the phone), and still sees its condition
  // within a millisecond or so. (yieldSpin 0: never)
  const yieldSpin = env.data.yieldSpin ?? 256, yieldSleepMs = env.data.yieldSleepMs || 0.2;
  const napWord = new Int32Array(new SharedArrayBuffer(4));
  // (this thread's place in the clock: web/clock_web.js)
  const clock = env.data.clockSab ? new Int32Array(env.data.clockSab) : null, clockAt = 16 + 4 * slot;
  const clockStart = clock ? new Float64Array(env.data.clockSab, 8, 1)[0] : 0;
  const limit = clock ? {
    set(ms, a, i) { // (at most a minute: whoever waits longer sets it again)
      clock[clockAt + 1] = a === clock ? 0 : a === nt ? 1 : 2;
      clock[clockAt + 2] = i;
      const at = Math.max(1, Math.ceil((performance.timeOrigin + performance.now() - clockStart + Math.min(ms, 60000)) * 20));
      Atomics.store(clock, clockAt, at);
      if (at < Atomics.load(clock, 1)) { Atomics.add(clock, 0, 1); Atomics.notify(clock, 0); }
    },
    clear() { Atomics.store(clock, clockAt, 0); },
  } : null;
  const nap = (ms) => (clock ? waitWord(clock, clockAt + 3, clock[clockAt + 3], ms, limit) : waitWord(napWord, 0, 0, ms));
  // (this thread's signal mask and pending set, shared with the kernel: kernel.js Thread)
  const sig64 = env.data.sigSab && env.data.sigLocal !== false ? new BigUint64Array(env.data.sigSab) : null, sigAt = slot * 2; // (sigLocal=0: through the kernel)
  let yieldStreak = 0;
  async function reply() {
    waitsAt(1);
    for (;;) {
      const v = Atomics.load(k32, s32);
      if (v === S_DONE) break;
      await waitWord(k32, s32, v);
    }
    // (threadStats: how long after the kernel's answer this thread ran again,
    // waiting for its worker's other threads or for the wake itself)
    if (prof) {
      let late = ((performance.timeOrigin + performance.now()) * 1000) % 0x40000000 - k32[s32 + 31];
      if (late < 0) late += 0x40000000;
      if (late < 5e6) { prof.qn++; prof.qMs += late / 1000; if (late > 1000) prof.qLong++; if (late / 1000 > prof.qMax) prof.qMax = late / 1000; }
    }
    waitsAt(0);
  }
  async function kcallAsync(nr, a0, a1, a2, a3, a4, a5) {
    const w0 = performance.now();
    kcallPost(nr, a0, a1, a2, a3, a4, a5);
    if (!kcallSpun(w0)) await reply();
    return kcallFinish(nr, w0, a0, a1, a2, a3);
  }
  // A syscall's kernel call from guest code: its result (then(result)), now
  // if the answer comes within the spin, else PENDING and the rest for syswait
  function kcallFrom(then, nr, a0, a1, a2, a3, a4, a5) {
    if (!mn) return then(kcall(nr, a0, a1, a2, a3, a4, a5));
    const w0 = performance.now();
    kcallPost(nr, a0, a1, a2, a3, a4, a5);
    if (kcallSpun(w0)) return then(kcallFinish(nr, w0, a0, a1, a2, a3));
    if (solo) {
      waitsAt(1);
      for (let left; (left = mayBlock()) > 0;) {
        const v = Atomics.load(k32, s32);
        if (v === S_DONE) break;
        Atomics.wait(k32, s32, v, left);
      }
      waitsAt(0);
      if (Atomics.load(k32, s32) === S_DONE) { stats.blocked = (stats.blocked || 0) + 1; return then(kcallFinish(nr, w0, a0, a1, a2, a3)); }
    }
    pending = async () => { await reply(); return then(kcallFinish(nr, w0, a0, a1, a2, a3)); };
    return PENDING;
  }
  const same = (r) => r;
  // e.syswait: what's left of the pending syscall
  // (mn: since when this thread waits in syswait, 0 running: see idleFlushMs)
  let waitingSince = 0, idleFlushed = false;
  async function syswait() {
    const p = pending;
    pending = null;
    if (!p) throw new Error('syswait: no syscall pending');
    waitingSince = performance.now();
    ran.add(tid, waitingSince - sliceAt); // (the worker's threads' running time: its load, web/thread_web.js)
    idleFlushed = false;
    try {
      return await p();
    } finally {
      waitingSince = 0;
      loopAt = sliceAt = performance.now();
    }
  }

  // Clocks as the kernel sees them: realtime from the epoch, monotonic from boot.
  const absNow = () => performance.timeOrigin + performance.now();
  function clockMs(clk) {
    if (clk === 0 || clk === 5 || clk === 8) return absNow();
    return absNow() - bootEpoch;
  }
  function writeTimespec(p, ms) {
    const dv = gv.dv, s = Math.floor(ms / 1000);
    dv.setBigInt64(p, BigInt(s), true);
    dv.setBigInt64(p + 8, BigInt(Math.floor((ms - s * 1000) * 1e6)), true);
  }
  const lo = (b) => Number(b & 0xffffffffn);
  const s32v = (b) => Number(BigInt.asIntN(32, b));

  // A futex word's wasm address: paged memory's (pager.js) is in a frame, where
  // the kernel pins it (it stays there, and in the TLB), so waiters and wakers
  // all see the same one.
  function futexWord(a) {
    if (!(a >> 32n)) return lo(a);
    const r = kcall(NR_PAGEFAULT, a, 0n, 1n, 0n, 0n, 0n);
    return r < 0n ? -1 : Number(r) + Number(a & 0xffffn);
  }
  function futex(a0, a1, a2, a3, a4, a5) {
    const uaddr = futexWord(a0), opf = Number(a1 & 0xffffffffn), op = opf & 0x7f, val = s32v(a2);
    if (uaddr < 0) return -14n;
    if (uaddr & 3) return -22n;
    const m = gv.i32, idx = uaddr >>> 2;
    switch (op) {
      case 0: case 9: { // WAIT, WAIT_BITSET
        let ms = Infinity;
        const tp = lo(a3);
        if (tp) {
          const dv = gv.dv;
          ms = Number(dv.getBigInt64(tp, true)) * 1000 + Number(dv.getBigInt64(tp + 8, true)) / 1e6;
          if (op === 9) ms -= clockMs(opf & 256 ? 0 : 1); // absolute
          if (ms < 0) return -110n;
        }
        // the kernel wakes us (a notify on this address) when a signal comes
        Atomics.store(k32, s32 + W_FUTEX, uaddr);
        if (Atomics.load(k32, s32 + W_SIGPEND)) {
          Atomics.store(k32, s32 + W_FUTEX, 0);
          return kcallFrom(same, NR_SIGCHECK, -4n);
        }
        if (mn) {
          if (Atomics.load(m, idx) !== val) { Atomics.store(k32, s32 + W_FUTEX, 0); return -11n; }
          const left = mayBlock();
          if (left > 0) {
            const fw0 = performance.now();
            waitsAt(2);
            const r = Atomics.wait(m, idx, val, Math.min(ms, left));
            waitsAt(0);
            if (r !== 'timed-out' || ms <= left) {
              Atomics.store(k32, s32 + W_FUTEX, 0);
              if (prof) { prof.fw++; prof.fwMs += performance.now() - fw0; }
              const res = r === 'not-equal' ? -11n : r === 'timed-out' ? -110n : 0n;
              if (Atomics.load(k32, s32 + W_SIGPEND)) return kcallFrom(same, NR_SIGCHECK, res === 0n ? -4n : res);
              return res;
            }
            ms -= performance.now() - fw0; // (the rest of it suspended)
          }
          pending = async () => {
            const fw0 = prof ? performance.now() : 0;
            waitsAt(2);
            const r = await waitWord(m, idx, val, ms, limit);
            waitsAt(0);
            Atomics.store(k32, s32 + W_FUTEX, 0);
            if (prof) { prof.fw++; prof.fwMs += performance.now() - fw0; }
            const res = r === 'not-equal' ? -11n : r === 'timed-out' ? -110n : 0n;
            if (Atomics.load(k32, s32 + W_SIGPEND)) return kcallAsync(NR_SIGCHECK, res === 0n ? -4n : res);
            return res;
          };
          return PENDING;
        }
        const fw0 = env.data.slowWait || prof ? performance.now() : 0;
        waitsAt(2);
        let r = idleGcMs && ms > idleGcMs ? Atomics.wait(m, idx, val, idleGcMs) : 'short';
        if (r === 'timed-out' || r === 'short') {
          if (r === 'timed-out') idleGc();
          r = Atomics.wait(m, idx, val, r === 'timed-out' ? ms - idleGcMs : ms);
        }
        waitsAt(0);
        Atomics.store(k32, s32 + W_FUTEX, 0);
        if (prof) { prof.fw++; prof.fwMs += performance.now() - fw0; }
        if (env.data.slowWait && performance.now() - fw0 > env.data.slowWait)
          post({ op: 'log', m: `[tid ${tid}] futex wait ${uaddr.toString(16)} (timeout ${ms}) took ${(performance.now() - fw0).toFixed(0)} ms: ${r}` });
        const res = r === 'not-equal' ? -11n : r === 'timed-out' ? -110n : 0n;
        if (Atomics.load(k32, s32 + W_SIGPEND)) return kcall(NR_SIGCHECK, res === 0n ? -4n : res);
        return res;
      }
      case 1: case 10: // WAKE, WAKE_BITSET
        if (prof) prof.fwake++;
        return BigInt(Atomics.notify(m, idx, val < 0 ? Infinity : val));
      case 3: case 4: { // REQUEUE, CMP_REQUEUE: everyone wakes (waiters recheck)
        if (op === 4 && Atomics.load(m, idx) !== s32v(a5)) return -11n;
        return BigInt(Atomics.notify(m, idx));
      }
      case 5: { // WAKE_OP
        const uaddr2 = futexWord(a4), idx2 = uaddr2 >>> 2, v3 = s32v(a5);
        if (uaddr2 < 0) return -14n;
        const opx = (v3 >>> 28) & 7, cmp = (v3 >>> 24) & 15;
        let oparg = (v3 << 8) >> 20, cmparg = (v3 << 20) >> 20;
        if (v3 & (8 << 28)) oparg = 1 << oparg;
        let old;
        for (;;) {
          old = Atomics.load(m, idx2);
          const nv = opx === 0 ? oparg : opx === 1 ? old + oparg : opx === 2 ? old | oparg : opx === 3 ? old & ~oparg : old ^ oparg;
          if (Atomics.compareExchange(m, idx2, old, nv) === old) break;
        }
        let n = Atomics.notify(m, idx, val);
        const c = cmp === 0 ? old === cmparg : cmp === 1 ? old !== cmparg : cmp === 2 ? old < cmparg : cmp === 3 ? old <= cmparg : cmp === 4 ? old > cmparg : old >= cmparg;
        if (c) n += Atomics.notify(m, idx2, lo(a3));
        return BigInt(n);
      }
      default:
        return -38n;
    }
  }

  // Channels to the app through the page's channel workers (web/chan_web.js),
  // one request at a time each; their mailboxes come with the spawn.
  // where 0: request and response in guest memory; 1: in the mailbox's data
  // buffer, which fill() writes and take(result) reads while the mailbox is ours.
  function chanCall(mb, req, len, resp, cap, where, take, fill) {
    while (Atomics.compareExchange(mb, 0, 0, 1) !== 0) Atomics.wait(mb, 0, 1, 1);
    if (fill) fill();
    mb[2] = req; mb[3] = len; mb[4] = resp; mb[5] = cap; mb[7] = where;
    Atomics.store(mb, 1, 1);
    Atomics.notify(mb, 1);
    // (spin while the answer is microseconds away; then sleep)
    for (let t0 = 0, n = 0; Atomics.load(mb, 1) !== 2; n++) {
      if ((n & 255) === 255) {
        const t = performance.now();
        if (!t0) t0 = t;
        else if (t - t0 > 1) Atomics.wait(mb, 1, 1, 1);
      }
    }
    const r = mb[6], out = take ? take(r) : r;
    Atomics.store(mb, 1, 0);
    Atomics.store(mb, 0, 0);
    Atomics.notify(mb, 0, 1);
    return out;
  }
  // gpu(request, length, response, capacity) -> the response's length or
  // -errno (DXMT's native half, in the app): through this thread's own GPU
  // channel (env.gpuOpen), opened on the first call, which then runs again
  let gpu = null, gpuOpening = null, gpuStatsAt = 0;
  const profState = cfg.profAddr ? (tb + cfg.profAddr + 4) >> 2 : 0; // (the sampler's: 2 in a GPU call)
  // Guest [a, a + n) above 4 GB (paged) to or from buf, a page at a time
  // through the TLB (frameFor brings pages in).
  function pagedCopy(a, n, buf, toGuest) {
    for (let o = 0; o < n;) {
      const p = a + BigInt(o), off = Number(p & 0xffffn), m = Math.min(n - o, 0x1_0000 - off);
      const f = frameFor(p, toGuest) + off, u8 = gv.u8;
      if (toGuest) u8.set(buf.subarray(o, o + m), f);
      else buf.set(u8.subarray(f, f + m), o);
      o += m;
    }
  }
  let gpuTmp = null, gpuTmpN = 0, gpuTmpMB = 0; // (calls with paged memory in them, and what they'd have allocated: the tid lines)
  function gpuCall(req, len, resp, cap) {
    // (length 0: the channel's board, if it's open: wmt_guest.c wm_16)
    if (len === 0n) return gpu && gpu.board && !(resp >> 32n) ? BigInt(gpu.board(gv.u8, lo(resp), Math.min(lo(cap), 128))) : -11n;
    if (gpu) {
      // (cap's top bit: a call the guest doesn't wait for, a commit: see chan_file post)
      const posted = (lo(cap) & 0x8000_0000) !== 0;
      if (posted) cap &= 0x7fff_ffffn;
      // (winemetal's request or response in paged memory, once big maps page:
      // the call goes through a buffer of this worker's, [request | response],
      // the response copied back when it's done)
      let u8 = gv.u8, q = lo(req), rp = lo(resp), back = null;
      if ((req | resp) >> 32n) {
        // (one buffer a thread, kept: a call at a time uses it, and it's written
        // out or read back before the next. A new one each, request and the
        // whole room for an answer, hundreds of times a second in the level,
        // was garbage until the next collection)
        const n = lo(len), c = lo(cap);
        if (!gpuTmp || gpuTmp.length < n + c) gpuTmp = new Uint8Array(Math.max(n + c, 65536));
        gpuTmpN = (gpuTmpN || 0) + 1; gpuTmpMB += (n + c) / 1048576;
        const tmp = gpuTmp;
        if (req >> 32n) pagedCopy(req, n, tmp, false);
        else tmp.set(u8.subarray(q, q + n));
        back = (r) => {
          const got = Number(r);
          if (got <= 0) return;
          if (resp >> 32n) pagedCopy(resp, got, tmp.subarray(n, n + got), true);
          else gv.u8.set(tmp.subarray(n, n + got), lo(resp));
        };
        u8 = tmp;
        q = 0;
        rp = n;
      }
      if (posted && gpu.post) {
        const r = gpu.post(u8, q, lo(len));
        if (r) post({ op: 'log', m: `[tid ${tid}] a GPU call of ${lo(len)} bytes wasn't sent: ${r}` });
        return BigInt(r);
      }
      if (profState) gv.u32[profState] = 2;
      // (slot words 30, 31: the call in progress + 1, and since when (Date.now() mod 1e9): the kernel's thread dump shows them)
      k32[s32 + 31] = Date.now() % 1e9;
      k32[s32 + 30] = new DataView(u8.buffer, u8.byteOffset).getUint32(q + 4, true) + 1;
      const done = (res) => {
        if (back) back(res);
        k32[s32 + 30] = 0;
        if (profState) gv.u32[profState] = 0;
        // (gpuStats=1: every 2 s, how long this thread's calls took, and waited for the app)
        const s = gpu.stats, t = performance.now();
        if (env.data.gpuStats && s && t - gpuStatsAt > 2000) {
          if (s.n) post({ op: 'log', m: `[tid ${tid}] gpu: ${s.n} calls, ${(1000 * s.ms / s.n).toFixed(1)} us each (${(1000 * s.waitMs / s.n).toFixed(1)} waiting for the app)` });
          s.n = s.ms = s.waitMs = 0;
          gpuStatsAt = t;
        }
        return BigInt(res);
      };
      // (mn: a call the app takes long over, a drawable or a listener's run
      // loop, waits without holding up the worker's other threads)
      const r = mn && gpu.callAsync && !(mayBlock() > 0) ? gpu.callAsync(u8, q, lo(len), rp, lo(cap)) : gpu.call(u8, q, lo(len), rp, lo(cap));
      if (r instanceof Promise) {
        pending = async () => { waitsAt(5); const x = await r; waitsAt(0); return done(x); };
        return PENDING;
      }
      return done(r);
    }
    if (!env.gpuOpen) return -38n;
    gpuOpening = env.gpuOpen(tid, env.data.xlat, env.data.gpuKind, clock ? nap : null).then((c) => { gpu = c; }, (err) => {
      post({ op: 'log', m: `[tid ${tid}] no GPU channel: ${err && err.message}` });
      gpu = { call: () => -38 };
    });
    const dv = gv.dv, c = tb + cfg.ctx, g = c + cfg.gregsOff;
    dv.setBigUint64(c + cfg.ripOff, dv.getBigUint64(g + 8, true) - 2n, true); // (RCX - 2: the syscall again)
    dv.setBigUint64(g, 0x46574420n, true);
    throw REDIRECT;
  }
  // a unit's bytes from the translator (the response to /xlat/unit), or null
  const xlatMb = env.data.xlatMailbox ? new Int32Array(env.data.xlatMailbox) : null;
  const xlatData = xlatMb ? new Uint8Array(env.data.xlatData) : null;
  const xlatDv = xlatMb ? new DataView(env.data.xlatData) : null;
  // op 6: code written in place, at addr (bytes: at most the data buffer's)
  function xlatPatch(addr, bytes) {
    return chanCall(xlatMb, 0, 32 + bytes.length, 4096, 0, 1, null, () => {
      xlatDv.setUint32(0, 6, true);
      xlatDv.setUint32(4, space, true);
      xlatDv.setBigUint64(8, BigInt(addr), true);
      xlatDv.setBigUint64(16, 0n, true);
      xlatDv.setBigUint64(24, 0n, true);
      xlatData.set(bytes, 32);
    });
  }
  // Pages mapped writable and executable (kernel.js Mm.wx) may have new code
  // with no syscall to say so (a packer's, a JIT's): before a unit there, the
  // translator's copy of its page (and the next, which it may run into) is
  // brought up to date if it changed since this thread last looked, and this
  // thread's own translations from it go.
  const wx = env.data.wx ? new Uint8Array(env.data.wx) : null;
  const wxSeen = new Map(); // page -> its checksum when last sent
  if (env.data.traceCode) post({ op: 'log', m: `[tid ${tid}] wx bitmap: ${wx ? 'yes' : 'no'}` });
  async function refreshCode(rip) {
    for (let page = rip >>> 12, last = page + 1; page <= last; page++) {
      if (!(wx[page >>> 3] & (1 << (page & 7)))) continue;
      Atomics.or(wx, (1 << 17) + (page >>> 3), 1 << (page & 7)); // (syscalls.js, code changed)
      const w = new Int32Array(mem.buffer, page * 4096, 1024);
      let h = 0x811c9dc5;
      for (let i = 0; i < 1024; i++) h = Math.imul(h ^ w[i], 0x01000193);
      const was = wxSeen.get(page);
      if (was === h) continue;
      wxSeen.set(page, h);
      const bytes = new Uint8Array(mem.buffer, page * 4096, 4096).slice();
      if (xlatMb && Atomics.load(xlatMb, 15) === 1) xlatPatch(page * 4096, bytes);
      else await fetch(`${xlat}/xlat/patch?space=${space}&addr=${(page * 4096).toString(16)}`, { method: 'POST', body: bytes });
      if (was !== undefined) rt.dropCode(page * 4096, page * 4096 + 4096);
      if (env.data.traceCode) post({ op: 'log', m: `[tid ${tid}] code at ${(page * 4096).toString(16)} ${was === undefined ? 'sent' : 'changed'} (unit ${rip.toString(16)})` });
      stats.patches = (stats.patches || 0) + 1;
    }
  }

  // op 8: a unit and the rest of its bundle, by the app's plan (Translator.swift
  // plan), linked into one module: what a unit's fetch returns (runtime.js
  // openBundle), or null
  function xlatBundle(rip, mode) {
    return chanCall(xlatMb, 0, 32, 4096, xlatData.length - 4096, 1,
      (r) => (r > 0 ? xlatData.slice(4096, 4096 + r) : null),
      () => {
        xlatDv.setUint32(0, 8, true);
        xlatDv.setUint32(4, space, true);
        xlatDv.setBigUint64(8, BigInt(rip), true);
        xlatDv.setBigUint64(16, BigInt(mode || 0), true);
        xlatDv.setBigUint64(24, BigInt(tid), true);
      });
  }
  // (the response: translator.h fexwasm_bundle)
  function openBundleBytes(b, compileModule) {
    if (!b || b.length < 12) return null;
    const dv = new DataView(b.buffer, b.byteOffset, b.length), n = dv.getUint32(0, true), linked = dv.getUint32(4, true);
    const members = [], names = [];
    let o = 12;
    for (let k = 0; k < n; k++) {
      const head = dv.getUint32(o + 12, true), u = parseUnit(b.subarray(o + 16, o + 16 + head));
      members.push({ rip: dv.getUint32(o, true), mode: dv.getUint32(o + 4, true), r: { module: null, bytes: dv.getUint32(o + 8, true), slot: u.slot, reloc: u.reloc } });
      names.push('r' + k);
      o += 16 + head;
    }
    const module = compileModule(b.subarray(o, o + dv.getUint32(8, true))), r = members[0].r;
    if (!linked) { r.module = module; return r; }
    r.bundle = { module, names, members };
    tstats.bundles = (tstats.bundles || 0) + 1;
    tstats.mates = (tstats.mates || 0) + n - 1;
    return r;
  }

  // op 9: a unit, or its pack (translator.h fexwasm_pack); op 10: a pack's module
  const xlatAsk = (op, a, b) => chanCall(xlatMb, 0, 32, 4096, xlatData.length - 4096, 1,
    (r) => (r > 0 ? xlatData.slice(4096, 4096 + r) : null),
    () => {
      xlatDv.setUint32(0, op, true);
      xlatDv.setUint32(4, space, true);
      xlatDv.setBigUint64(8, a, true);
      xlatDv.setBigUint64(16, b, true);
      xlatDv.setBigUint64(24, BigInt(tid), true);
    });
  // -> { u: the unit's response }, or { P, k }: its pack (packIndex), and which there
  function parsePack(b) {
    if (!b || b.length < 4) return null;
    const dv = new DataView(b.buffer, b.byteOffset, b.length);
    if (!dv.getUint32(0, true)) return { u: b.subarray(4) };
    const n = dv.getUint32(4, true), id = dv.getBigUint64(8, true), k = dv.getUint32(16, true), t = dv.getUint32(28, true);
    const P = { id, module: null, d: dv.getBigInt64(20, true), targets: new Uint32Array(t), keys: new Float64Array(n), sizes: new Uint32Array(n), slots: new Uint32Array(n), open: 0, used: 0, uses: new Uint8Array(n), gone: false };
    let o = 32;
    for (let i = 0; i < t; i++, o += 4) P.targets[i] = dv.getUint32(o, true);
    for (let i = 0; i < n; i++, o += 16) {
      const mode = dv.getInt32(o + 4, true);
      P.keys[i] = mode < 0 ? -1 : dv.getUint32(o, true) + mode * 4294967296; // (-1: not the code that's here now)
      P.sizes[i] = dv.getUint32(o + 8, true);
      P.slots[i] = dv.getUint32(o + 12, true);
    }
    return { P, k };
  }
  const packs = env.data.packs && env.packModule ? packIndex(space, env.dropPack) : null;
  // The pack p says, compiled (by the page, for every worker) and known to this worker's threads: what a fetch of its unit k returns, or null
  async function havePack(p, bytes) {
    const name = `${p.P.id}:${p.P.d}`; // (the same file's code can be at two places)
    let P = packs.all.get(name);
    if (!P) {
      p.P.module = await env.packModule(p.P.id, bytes);
      if (!p.P.module) return null;
      P = packs.all.get(name) || p.P; // (another thread's, meanwhile)
    }
    packs.add(name, P, p.P.keys);
    tstats.units++;
    tstats.packs = (tstats.packs || 0) + 1;
    return packs.get(p.P.keys[p.k]);
  }

  // op 11: units this thread keeps running, for the app to put in packs
  // (translator.h fexwasm_pack_kept). Now and then, at a syscall.
  let kept11 = 0, keptAt = performance.now() + (env.data.packLookMs || 10000), ordersSeen = 0;
  function tellKept() {
    if (packs.orders !== ordersSeen) { // (session.js: packs that are hardly used are compacted)
      ordersSeen = packs.orders;
      if (packs.retire) { // (the first of this worker's threads to come by)
        const ids = new BigUint64Array(packs.retire);
        packs.retire = null;
        if (ids.length) sendPacks(12, 'packretire', new Uint8Array(ids.buffer));
      }
      const keys = packs.ask.size ? rt.inPacks(packs.ask) : [];
      if (keys.length) sendKept(keys, 0x8000_0000);
      rt.leaveGone();
    }
    const t = performance.now();
    if (env.packUseTick) env.packUseTick(t);
    if (t < keptAt) return;
    keptAt = t + (env.data.packLookMs || 10000);
    const keys = rt.keptRunning();
    if (!keys.length) return;
    tstats.kept = (tstats.kept || 0) + keys.length;
    sendKept(keys, 0);
  }
  function sendKept(keys, again) { // (again: in a pack already, to go in a new one)
    const body = new Uint32Array(2 * keys.length);
    keys.forEach((key, i) => { body[2 * i] = key % 4294967296; body[2 * i + 1] = Math.floor(key / 4294967296) + again; });
    sendPacks(11, 'packkept', new Uint8Array(body.buffer));
  }
  function sendPacks(op, route, bytes) {
    if (!xlatMb) { fetch(`${xlat}/xlat/${route}?space=${space}`, { method: 'POST', body: bytes }).catch(() => {}); return; }
    if (Atomics.load(xlatMb, 15) !== 1) return;
    chanCall(xlatMb, 0, 32 + bytes.length, 4096, 0, 1, null, () => {
      xlatDv.setUint32(0, op, true);
      xlatDv.setUint32(4, space, true);
      xlatDv.setBigUint64(8, 0n, true);
      xlatDv.setBigUint64(16, 0n, true);
      xlatDv.setBigUint64(24, 0n, true);
      xlatData.set(bytes, 32);
    });
  }

  function xlatUnit(rip, mode) {
    return chanCall(xlatMb, 0, 32, 4096, xlatData.length - 4096, 1,
      (r) => (r > 0 ? xlatData.slice(4096, 4096 + r) : null),
      () => { // (op 1: a unit; a: its RIP)
        xlatDv.setUint32(0, 1, true);
        xlatDv.setUint32(4, space, true);
        xlatDv.setBigUint64(8, BigInt(rip), true);
        xlatDv.setBigUint64(16, BigInt(mode || 0), true); // (paged memory: backend.h PagedUnit)
        xlatDv.setBigUint64(24, BigInt(tid), true); // (who asks: the app's --app:unittrace)
      });
  }

  // (threadStats=1) every 2 s, where this thread's time went: syscalls to the
  // kernel by number, futex waits, GPU calls, units; the rest is its own code
  const prof = env.data.threadStats ? { at: performance.now(), k: new Map(), req: new Map(), sel: new Map(), local: 0, fw: 0, fwMs: 0, fwake: 0, yMs: 0, yn: 0, qn: 0, qMs: 0, qLong: 0, qMax: 0, gpu0: 0, gpuMs0: 0, unit0: 0, unitMs0: 0, xlat0: 0, mod0: 0, fNew0: 0, fAgain0: 0, fMode0: 0, ev0: 0, ret0: 0, fl0: 0, byNr: new Map() } : null;
  // (pagedCount=1, with the translator's pagedcount=1: backend.h PagedCountAddr's
  // counters, read and cleared: paged units' paged and flat accesses, flat units')
  function pagedCounts() {
    if (!env.data.pagedCount) return '';
    const u32 = gv.u32, at = (tb + 0x1C_3000) >> 2, c = [u32[at], u32[at + 1], u32[at + 2]];
    u32[at] = u32[at + 1] = u32[at + 2] = 0;
    return `; accesses: paged units ${c[0]} paged ${c[1]} flat, flat units ${c[2]}`;
  }
  function profReport() {
    const t = performance.now(), span = t - prof.at;
    if (span < 2000) return;
    let kn = 0, kms = 0;
    for (const [, [n, ms]] of prof.k) { kn += n; kms += ms; }
    const gs = gpu && gpu.stats ? gpu.stats : null;
    const gpuN = gs ? gs.n - prof.gpu0 : 0, gpuMs = gs ? gs.ms - prof.gpuMs0 : 0;
    const uN = tstats.units - prof.unit0, uMs = tstats.fetchMs - prof.unitMs0;
    const busy = span - kms - prof.fwMs - gpuMs - uMs - prof.yMs; // (yMs: stepped aside for the worker's other threads)
    if (kn + prof.local + prof.fw + gpuN + uN > 10) {
      const top = [...prof.k].sort((a, b) => b[1][1] - a[1][1]).slice(0, 5).map(([nr, [n, ms]]) => `${nr}:${n}/${ms.toFixed(0)}ms`).join(' ');
      post({ op: 'log', m: `[tid ${tid}] ${(span / 1000).toFixed(1)} s: own code ${(100 * busy / span).toFixed(0)}%, kernel ${kn} calls ${kms.toFixed(0)} ms (${top}), syscalls ${prof.local}, ` +
        `(${[...prof.byNr].sort((a, b) => b[1] - a[1]).slice(0, 3).map(([nr, c]) => `${nr}x${c}`).join(' ')}), futex ${prof.fw} waits ${prof.fwMs.toFixed(0)} ms ${prof.fwake} wakes, gpu ${gpuN} calls ${gpuMs.toFixed(0)} ms${gpuTmpN ? ` (${gpuTmpN} of all so far through a buffer, ${gpuTmpMB.toFixed(0)} MB)` : ''}, units ${uN} ${uMs.toFixed(0)} ms (xlat ${(tstats.xlatMs - prof.xlat0).toFixed(0)}, module ${(tstats.modMs - prof.mod0).toFixed(0)}; new ${(tstats.fNew || 0) - prof.fNew0}, again ${(tstats.fAgain || 0) - prof.fAgain0}, other mode ${(tstats.fMode || 0) - prof.fMode0}; held ${packs ? `${rt.packUnits()} of ${rt.packsHere()} packs (${tstats.packs || 0} asked for) + ` : ''}${rt.liveUnits()}${tstats.bundles ? ` (bundles so far ${tstats.bundles}, ${tstats.mates} brought along, ${rt.stats.bundled || 0} in all)` : ''}, evicted ${(rt.stats.evicted || 0) - prof.ev0}, kept ${(rt.stats.retained || 0) - prof.ret0}, flushes ${rt.stats.flushes - prof.fl0}), yielded ${prof.yn} ${prof.yMs.toFixed(0)} ms, late ${prof.qMs.toFixed(0)} ms after ${prof.qn} answers (${prof.qLong} over 1 ms, max ${prof.qMax.toFixed(0)}), worker ${env.data.wid ?? '-'}` + pagedCounts() +
        (stats.bgRegions ? `; ${stats.bgRegions} regions made meanwhile, ${(stats.bgMs / stats.bgRegions).toFixed(0)} ms each, ${stats.bgLost || 0} lost` : '') +
        (rt.stats.groupCrossings ? `; ${rt.stats.groupCrossings} groups across a page so far, ${rt.stats.carefulUnits || 0} careful units` : '') +
        (solo ? `; ${stats.blocked || 0} waits blocked so far` : '') +
        (stats.ntHere ? `; ${stats.ntHere - (prof.nt0 || 0)} sync calls here, ${(stats.ntRings || 0) - (prof.ntr0 || 0)} bells, ${stats.ntTaps || 0} taps and ${stats.ntParks || 0} sleeps so far` : '') +
        (prof.req.size ? `; server requests ${[...prof.req].sort((a, b) => b[1] - a[1]).slice(0, 4).map(([c, n]) => `${c}x${n}`).join(' ')}` : '') +
        (prof.sel.size ? `; selects ${[...prof.sel].sort((a, b) => b[1] - a[1]).slice(0, 5).map(([c, n]) => `${c} x${n}`).join(', ')}` : '') });
      prof.req.clear();
      prof.sel.clear();
    }
    prof.nt0 = stats.ntHere || 0; prof.ntr0 = stats.ntRings || 0;
    prof.at = t; prof.k.clear(); prof.byNr.clear(); prof.local = prof.fw = prof.fwMs = prof.fwake = prof.yMs = prof.yn = prof.qn = prof.qMs = prof.qLong = prof.qMax = 0;
    if (gs) { prof.gpu0 = gs.n; prof.gpuMs0 = gs.ms; }
    prof.unit0 = tstats.units; prof.unitMs0 = tstats.fetchMs; prof.xlat0 = tstats.xlatMs; prof.mod0 = tstats.modMs; prof.fNew0 = tstats.fNew || 0; prof.fAgain0 = tstats.fAgain || 0; prof.fMode0 = tstats.fMode || 0;
    prof.ev0 = rt.stats.evicted || 0; prof.ret0 = rt.stats.retained || 0; prof.fl0 = rt.stats.flushes;
  }

  // (mn) A thread that has run sliceMs since it last waited lets the worker's
  // other threads run at its next syscall (they'd otherwise wait until it
  // blocks: a busy game thread, a shader compile)
  const sliceMs = env.data.sliceMs || 5;
  const yieldTimed = prof ? async () => { const y0 = performance.now(); await yieldWorker(); prof.yn++; prof.yMs += performance.now() - y0; } : yieldWorker;
  let sliceAt = performance.now();
  // (read once: a global that isn't there is looked up the slow way every
  // time, on every syscall here and every turn of the kernel's loop: ~0.35 of
  // a core in game)
  const heapTick = G.__heapProfTick || null;
  function syscall(n, a0, a1, a2, a3, a4, a5) {
    if (bg || bgDone) rt.takeRegion(); // (a region asked for: is it there?)
    if (heapTick) heapTick();
    if (packs && ((++kept11 & 255) === 0 || packs.orders !== ordersSeen)) tellKept();
    if (pageTable && !DIRECT) giveTLB(); // (a safe point too: a thread that only hits in its TLB still hears the kernel)
    const r = syscallDo(n, a0, a1, a2, a3, a4, a5);
    if (!mn || r === PENDING || (solo ? mayBlock() > 0 : performance.now() - sliceAt < sliceMs)) return r;
    pending = async () => { waitsAt(3); await yieldTimed(); waitsAt(0); return r; };
    return PENDING;
  }
  // x86 PAUSE, in a spin-wait: past its slice, the thread steps aside (the
  // one it waits for may share this worker)
  function pause() {
    if (!mn || (solo ? mayBlock() > 0 : performance.now() - sliceAt < sliceMs)) return 0;
    pending = async () => { waitsAt(3); await yieldTimed(); waitsAt(0); return 0n; };
    stats.pauseYields = (stats.pauseYields || 0) + 1;
    return 1;
  }
  // Windows' synchronization objects (ntsync.js, NT: the shared words): what
  // needs no sleep is done here, as the kernel would do it. undefined: the kernel's
  const nt = env.data.ntSab && env.data.ntProc >= 0 ? new Int32Array(env.data.ntSab) : null;
  const NT_OBJS = 2048, NT_FDS = NT_OBJS + 32768 * 8, NT_NFD = 8192, ntFds = NT_FDS + (env.data.ntProc || 0) * NT_NFD, NT_X = NT_FDS + 16 * NT_NFD + 96; // (ntsync.js NT)
  const ntOf = (fd) => { // (an object's words, or -1)
    if (fd < 0 || fd >= NT_NFD) return -1;
    const s = Atomics.load(nt, ntFds + fd);
    return s ? NT_OBJS + 8 * (s - 1) : -1;
  };
  const NT_BITS = 96, NT_SEQ = NT_FDS + 16 * NT_NFD, ntCan = nt && slot < NT_BITS && env.data.ntPark !== false, ntWord = 5 + (slot >> 5), ntBit = 1 << (slot & 31), ntSeq = NT_SEQ + slot;
  function ntTap(o, all) { // (ntsync.js tapThreads)
    for (let i = 0; i < 3; i++) {
      for (let bits = Atomics.load(nt, o + 5 + i); bits; bits &= bits - 1) {
        const at = NT_SEQ + 32 * i + (31 - Math.clz32(bits & -bits));
        if (at === ntSeq) continue;
        Atomics.add(nt, at, 1);
        Atomics.notify(nt, at);
        stats.ntTaps = (stats.ntTaps || 0) + 1;
        if (!all) return;
      }
    }
  }
  const ntUp = (o) => { const type = Atomics.load(nt, o); return type === 1 ? Atomics.load(nt, o + 1) !== 0 : type === 2 ? Atomics.load(nt, o + 1) === 0 : Atomics.load(nt, o + 2) !== 0; };
  // A wait-any that has to sleep: this thread's bit on each object, another
  // look, then asleep on its own word until somebody taps it (or the time
  // comes, or a signal: that one's wait goes on in the kernel). What it
  // leaves up, for others, it passes on.
  function ntPark(fd, p, objs, alert, owner, deadline, viaKernel) {
    const all = alert ? [...objs, alert] : objs, w0 = performance.now();
    for (const o of all) Atomics.or(nt, o + ntWord, ntBit);
    const leave = (r) => {
      for (const o of all) Atomics.and(nt, o + ntWord, ~ntBit);
      for (const o of all) if (ntUp(o)) ntTap(o, false);
      const waited = performance.now() - w0;
      if (prof) { const e = prof.k.get(16) || [0, 0]; e[0]++; e[1] += waited; prof.k.set(16, e); }
      return r;
    };
    // (undefined: not yet)
    const look = () => {
      ntFlags.dead = false;
      for (let i = 0; i < all.length; i++) {
        if (!ntTake(all[i], owner, ntFlags)) continue;
        gv.dv.setUint32(p + 20, i, true);
        return leave(ntFlags.dead ? -130n : 0n);
      }
      if (Atomics.load(k32, s32 + W_SIGPEND)) return leave(PENDING); // (the kernel's, from here)
      if (performance.now() >= deadline) return leave(-110n);
      return undefined;
    };
    stats.ntParks = (stats.ntParks || 0) + 1;
    for (;;) {
      const seq = Atomics.load(nt, ntSeq), r = look();
      if (r === PENDING) return viaKernel();
      if (r !== undefined) return r;
      if (mn && !(mayBlock() > 0)) break;
      const left = mn ? mayBlock() : Infinity;
      waitsAt(2);
      Atomics.wait(nt, ntSeq, seq, Math.min(left, deadline - performance.now()));
      waitsAt(0);
    }
    pending = async () => {
      for (;;) {
        const seq = Atomics.load(nt, ntSeq), r = look();
        if (r === PENDING) return afterKernel(await kcallAsync(16, BigInt(fd), 0xc0284e82n, BigInt(p), 0n, 0n, 0n));
        if (r !== undefined) return r;
        waitsAt(2);
        await waitWord(nt, ntSeq, seq, deadline - performance.now(), limit);
        waitsAt(0);
      }
    };
    return PENDING;
  }
  function ntRaise(o) { // (someone sleeps on it: tapped, or in the kernel, which wakes them; this thread goes on)
    ntTap(o, Atomics.load(nt, o) === 3 && Atomics.load(nt, o + 1) !== 0);
    if (Atomics.load(nt, o + 4) === 0) return;
    const at = 16 + (Atomics.add(nt, 0, 1) & 1023), v = (o - NT_OBJS) / 8 + 1;
    while (Atomics.compareExchange(nt, at, 0, v) !== 0) Atomics.wait(napWord, 0, 0, 0.05); // (the ring is full: the kernel is far behind)
    stats.ntRings = (stats.ntRings || 0) + 1;
    Atomics.add(k32, 0, 1);
    Atomics.notify(k32, 0);
  }
  function ntTake(o, owner, w) { // (NtsyncObj.take)
    const type = Atomics.load(nt, o);
    if (type === 1) {
      for (let v = Atomics.load(nt, o + 1); v !== 0;) {
        const r = Atomics.compareExchange(nt, o + 1, v, v - 1);
        if (r === v) return true;
        v = r;
      }
      return false;
    }
    if (type === 2) {
      const v = Atomics.compareExchange(nt, o + 1, 0, owner);
      if (v !== 0 && v !== owner) return false;
      if (v === 0 && Atomics.exchange(nt, o + 3, 0)) w.dead = true;
      Atomics.add(nt, o + 2, 1);
      return true;
    }
    if (Atomics.load(nt, o + 1) !== 0) return Atomics.load(nt, o + 2) !== 0;
    return Atomics.compareExchange(nt, o + 2, 1, 0) === 1;
  }
  const ntFlags = { dead: false };
  function ntsyncHere(fd, req, p) {
    const dv = gv.dv;
    if (req === 0xc0284e82) { // NTSYNC_IOC_WAIT_ANY
      const count = dv.getUint32(p + 16, true), objsHi = dv.getUint32(p + 12, true), at = dv.getUint32(p + 8, true), owner = dv.getInt32(p + 28, true), alertFd = dv.getUint32(p + 32, true);
      if (count > 64 || (count && objsHi)) return undefined;
      const alert = alertFd ? ntOf(alertFd) : 0;
      if (alert < 0) return undefined;
      for (let i = 0; i < count; i++) if (ntOf(dv.getInt32(at + 4 * i, true)) < 0) return undefined;
      ntFlags.dead = false;
      for (let i = 0; i < count; i++) {
        const o = ntOf(dv.getInt32(at + 4 * i, true));
        if (o < 0 || !ntTake(o, owner, ntFlags)) continue;
        dv.setUint32(p + 20, i, true);
        return ntFlags.dead ? -130n : 0n;
      }
      if (alert && ntTake(alert, owner, ntFlags)) { dv.setUint32(p + 20, count, true); return 0n; }
      const timeout = dv.getBigUint64(p, true);
      const deadline = timeout === 0xffffffffffffffffn ? Infinity : Number(timeout) / 1e6 + (dv.getUint32(p + 24, true) & 1 ? 0 : bootEpoch || 0) - performance.timeOrigin;
      if (performance.now() >= deadline) return -110n;
      if (!ntCan) return undefined;
      const objs = [];
      for (let i = 0; i < count; i++) { const o = ntOf(dv.getInt32(at + 4 * i, true)); if (o < 0) return undefined; if (!objs.includes(o)) objs.push(o); else return undefined; }
      return ntPark(fd, p, objs, alert, owner, deadline, () => kcallFrom(afterKernel, 16n, BigInt(fd), 0xc0284e82n, BigInt(p), 0n, 0n, 0n));
    }
    const o = ntOf(fd);
    if (o < 0) return undefined;
    const type = Atomics.load(nt, o);
    if ((req === 0x80044e88 || req === 0xc0044e81 || req === 0xc0084e85) && Atomics.load(nt, NT_X + ((o - NT_OBJS) >> 3))) return undefined; // (raised for another program: shared memory first)
    switch (req) {
      case 0x80044e88: { // EVENT_SET
        if (type !== 3) return -22n;
        const was = Atomics.exchange(nt, o + 2, 1);
        ntRaise(o);
        dv.setUint32(p, was, true);
        return 0n;
      }
      case 0x80044e89: // EVENT_RESET
        if (type !== 3) return -22n;
        dv.setUint32(p, Atomics.exchange(nt, o + 2, 0), true);
        return 0n;
      case 0xc0044e81: { // SEM_RELEASE
        if (type !== 1) return -22n;
        const n = dv.getUint32(p, true), max = Atomics.load(nt, o + 2) >>> 0;
        for (;;) {
          const v = Atomics.load(nt, o + 1);
          if ((v >>> 0) + n > max) return -75n;
          if (Atomics.compareExchange(nt, o + 1, v, (v + n) | 0) !== v) continue;
          ntRaise(o);
          dv.setUint32(p, v, true);
          return 0n;
        }
      }
      case 0xc0084e85: { // MUTEX_UNLOCK
        if (type !== 2) return -22n;
        const owner = dv.getInt32(p, true);
        if (!owner) return -22n;
        if (Atomics.load(nt, o + 1) !== owner) return -1n;
        const c = Atomics.load(nt, o + 2);
        dv.setUint32(p + 4, c, true);
        Atomics.store(nt, o + 2, c - 1);
        if (c === 1) { Atomics.store(nt, o + 1, 0); ntRaise(o); }
        return 0n;
      }
      case 0x80084e8b: case 0x80084e8d: // SEM_READ, EVENT_READ
        if (type !== (req === 0x80084e8b ? 1 : 3)) return -22n;
        dv.setUint32(p, Atomics.load(nt, o + 1), true);
        dv.setUint32(p + 4, Atomics.load(nt, o + 2), true);
        return 0n;
      default: return undefined; // (creating one, wait-all, pulse, kill, a mutex's state)
    }
  }
  function syscallDo(n, a0, a1, a2, a3, a4, a5) {
    if (prof) {
      prof.local++;
      prof.byNr.set(n, (prof.byNr.get(n) || 0) + 1); // (which calls: a spin on sched_yield or the clock shows here)
      // (a write of a Wine server request: its code, the first int of 64 bytes)
      if (n === 1n && a2 >= 64n) { const code = gv.dv.getInt32(lo(a1), true); prof.req.set(code, (prof.req.get(code) || 0) + 1); }
      // (writev, as Wine's send_request does: the header is iov[0]'s first 64 bytes)
      if (n === 20n && a2 >= 1n) {
        const dv = gv.dv, base = Number(dv.getBigUint64(lo(a1), true) & 0xffffffffn), size = Number(dv.getBigUint64(lo(a1) + 8, true));
        if (size >= 64) {
          const code = dv.getInt32(base, true);
          prof.req.set(code, (prof.req.get(code) || 0) + 1);
          if (code === 29 && a2 >= 2n) { // (select: what it waits for; its op is the last piece)
            const iv = lo(a1) + 16 * (Number(a2) - 1), p = Number(dv.getBigUint64(iv, true) & 0xffffffffn), n = Number(dv.getBigUint64(iv + 8, true));
            const t = dv.getBigInt64(base + 24, true), op = n >= 4 ? dv.getUint32(p, true) : -1;
            const hs = []; for (let o = 4; o + 4 <= n && hs.length < 4; o += 4) hs.push(dv.getUint32(p + o, true).toString(16));
            const k = `op${op} f${dv.getInt32(base + 12, true)} t${t === 0n ? '0' : t === 0x7fffffffffffffffn ? 'inf' : t < 0n ? 'rel' + Number(-t / 10n) + 'us' : 'abs'} h[${hs.join(',')}]`;
            prof.sel.set(k, (prof.sel.get(k) || 0) + 1);
          }
        }
      }
      profReport();
    }
    // (debugging) the last syscall number and first argument, and how many, in the slot;
    // word 18: the units this thread has installed (instances), for the kernel's memLog
    k32[s32 + 18] = rt.liveUnits();

    rt.maybeEvict(); // (cold units: a thread that mostly waits looks here)
    k32[s32 + 22] = Number(n);
    k32[s32 + 23]++;
    k32[s32 + 24] = Number(a1 & 0xffffffffn);
    k32[s32 + 25] = Number(a0 & 0xffffffffn);
    if (n >= 0x8000_0000n) return kcallFrom(afterCompat, n, a0, a1, a2, a3, a4, a5); // (int 0x80: x86.js)
    // the kernel waits for us (a signal, or the system freezing): even the
    // syscalls done here go to it then (futex has its own check)
    if (n !== 202n && Atomics.load(k32, s32 + W_SIGPEND)) return kcallFrom(same, n, a0, a1, a2, a3, a4, a5);
    // (a pointer into paged memory, pager.js: the kernel's copies handle it; here it would wrap to 32 bits)
    if ((n === 228n || n === 98n ? a1 : n === 96n ? a0 : 0n) >> 32n) return kcallFrom(afterKernel, n, a0, a1, a2, a3, a4, a5);
    if (n !== 24n && n !== 228n && n !== 98n && n !== 96n) yieldStreak = 0; // (only the clock between: still the spin)
    switch (Number(n)) {
      case 202: stats.local++; return futex(a0, a1, a2, a3, a4, a5);
      case 228: stats.local++; writeTimespec(lo(a1), clockMs(s32v(a0))); return 0n; // clock_gettime
      case 96: { // gettimeofday
        stats.local++;
        if (lo(a0)) {
          const ms = absNow(), dv = gv.dv, s = Math.floor(ms / 1000);
          dv.setBigInt64(lo(a0), BigInt(s), true);
          dv.setBigInt64(lo(a0) + 8, BigInt(Math.floor((ms - s * 1000) * 1000)), true);
        }
        return 0n;
      }
      case 14: { // rt_sigprocmask, here: the mask is shared with the kernel (kernel.js Thread)
        if (!sig64 || a3 !== 8n || ((a1 | a2) >> 32n)) return kcallFrom(afterKernel, n, a0, a1, a2, a3, a4, a5);
        const how = Number(BigInt.asIntN(32, a0)), set = lo(a1), oldp = lo(a2);
        if (set && how !== 0 && how !== 1 && how !== 2) return -22n;
        stats.local++;
        const old = Atomics.load(sig64, sigAt);
        let nw = old;
        if (set) {
          const sv = gv.dv.getBigUint64(set, true) & ~((1n << 8n) | (1n << 18n)); // (not KILL, STOP)
          nw = how === 0 ? old | sv : how === 1 ? old & ~sv : sv;
        }
        if (oldp) gv.dv.setBigUint64(oldp, old, true);
        if (nw === old) return 0n;
        Atomics.store(sig64, sigAt, nw);
        // (it unblocked one that is pending: the kernel delivers it now)
        if ((old & ~nw) && (Atomics.load(sig64, sigAt + 1) & ~nw)) return kcallFrom(afterKernel, NR_SIGCHECK, 0n, 0n, 0n, 0n, 0n, 0n);
        return 0n;
      }
      case 24: // sched_yield
        stats.local++;
        if (!yieldSpin || ++yieldStreak < yieldSpin) return 0n;
        stats.yieldNaps = (stats.yieldNaps || 0) + 1;
        if (!mn || mayBlock() > 0) { Atomics.wait(napWord, 0, 0, yieldSleepMs); return 0n; }
        pending = async () => { waitsAt(3); await nap(yieldSleepMs); waitsAt(0); return 0n; };
        return PENDING;
      case 0x46574420: return gpuCall(a0, a1, a2, a3); // (the GPU channel: see web/gpu_web.js)
      case 16: { // ioctl
        if (nt && !(a2 >> 32n) && (Number(a1 & 0xff00n) === 0x4e00)) {
          const r = ntsyncHere(s32v(a0), lo(a1), lo(a2));
          if (r !== undefined) { stats.local++; stats.ntHere = (stats.ntHere || 0) + 1; return r; }
        }
        return kcallFrom(afterKernel, n, a0, a1, a2, a3, a4, a5);
      }
      case 186: return BigInt(tid);
      case 158: { // arch_prctl: a segment base of its own (Wine's 64-bit side sets FS's at every call from 32-bit code)
        if (a0 !== 0x1002n && a0 !== 0x1001n) return kcallFrom(afterKernel, n, a0, a1, a2, a3, a4, a5);
        stats.local++;
        const dv = gv.dv, c = tb + cfg.ctx, fs = a0 === 0x1002n;
        dv.setUint16(c + (fs ? cfg.fsIdxOff : cfg.gsIdxOff), 0, true);
        dv.setBigUint64(c + (fs ? cfg.fsOff : cfg.gsOff), BigInt.asUintN(64, a1), true);
        return 0n;
      }
      case 98: { // getrusage: this thread's time alive as its user time (games ask each frame; the kernel's answer is no better)
        if (!lo(a1)) return -14n;
        stats.local++;
        const us = Math.round((performance.now() - bornAt) * 1000), dv = gv.dv, p = lo(a1);
        for (let o = 0; o < 144; o += 8) dv.setBigUint64(p + o, 0n, true);
        dv.setBigUint64(p, BigInt(Math.floor(us / 1e6)), true);
        dv.setBigUint64(p + 8, BigInt(us % 1e6), true);
        return 0n;
      }
      default: return kcallFrom(afterKernel, n, a0, a1, a2, a3, a4, a5);
    }
  }
  // (after a syscall the kernel did; compat: with int 0x80, which leaves RCX
  // alone and CPUState's RIP at its 2 bytes)
  const afterCompat = (r) => afterKernel(r, true);
  function afterKernel(r, compat) {
    const next = (dv, c, g) => (compat === true ? dv.getBigUint64(c + cfg.ripOff, true) + 2n : dv.getBigUint64(g + 8, true)); // (rcx: after the syscall)
    // a new code epoch (UnitCache): the syscall ends here as below, and
    // the thread drops all its units before it goes on
    if (codeEpoch && Atomics.load(codeEpoch, 0) !== rt.epochSeen()) {
      flushAll = true;
      const dv = gv.dv, c = tb + cfg.ctx, g = c + cfg.gregsOff;
      dv.setBigUint64(g, BigInt.asUintN(64, r), true);
      dv.setBigUint64(c + cfg.ripOff, next(dv, c, g), true);
      throw REDIRECT;
    }
    // code went away (kernel.js codeGone): the syscall ends here (its
    // result in rax, on from its return address), and its translations
    // go before the thread goes on (units are on the stack now)
    if (Atomics.load(k32, s32 + W_UNCODE)) {
      // (the flag first: the kernel starts a new range if it adds one after)
      Atomics.store(k32, s32 + W_UNCODE, 0);
      const lo = k32[s32 + W_UNCODE_LO] >>> 0, hi = k32[s32 + W_UNCODE_HI] >>> 0;
      // none of ours there, the usual case (a DLL being loaded): nothing to do
      if (!rt.hasCode(lo, hi)) return r;
      dropRange = dropRange ? [Math.min(dropRange[0], lo), Math.max(dropRange[1], hi)] : [lo, hi];
      const dv = gv.dv, c = tb + cfg.ctx, g = c + cfg.gregsOff;
      dv.setBigUint64(g, BigInt.asUintN(64, r), true);
      dv.setBigUint64(c + cfg.ripOff, next(dv, c, g), true);
      throw REDIRECT;
    }
    return r;
  }

  // Translation over HTTP (the app serves the same routes on the device).
  const tstats = { units: 0, regions: 0, fetchMs: 0, compileMs: 0, bytes: 0, xlatMs: 0, modMs: 0 };
  // FEXWASM_DUMP_TRAPS=dir: keep module bytes, and write out the units on a trapping stack.
  const dumpDir = env.dumpDir;
  const kept = new Map();
  // env.unitBroker(space, rip): the host fetches and compiles units, once
  // for all its workers ({module, slot, bytes} or null): workers that each
  // compiled the same code took 5x the memory (iPhone, 16 workers).
  // (the last units this thread asked for: shown when it dies)
  const lastUnits = [];
  async function unit(rip, mode = 0) {
    if (rip === BREAK_RIP) return null; // (not code: a trap, for the run loop)
    waitsAt(4);
    try { return await unitDo(rip, mode); } finally { waitsAt(0); }
  }
  // (what each fetch is: a RIP this thread never asked for, one it had (gone
  // since: evicted, or the tables flushed), or one it had in another mode
  // (paged memory): the units line)
  const fetchedModes = new Map(); // rip -> modes asked for, a bit each
  function classifyFetch(rip, mode) {
    const was = fetchedModes.get(rip) || 0, bit = 1 << mode;
    tstats[!was ? 'fNew' : was & bit ? 'fAgain' : 'fMode'] = (tstats[!was ? 'fNew' : was & bit ? 'fAgain' : 'fMode'] || 0) + 1;
    fetchedModes.set(rip, was | bit);
  }
  // A unit without waiting (runtime.js pcross): from the app's channel, its
  // module compiled here; null without the channel
  function unitNow(rip, mode) {
    const chan = xlatMb && Atomics.load(xlatMb, 15) === 1;
    if (dumpDir || (!chan && !env.fetchNow)) return null;
    const u = parseUnit((chan ? xlatUnit(rip, mode) : env.fetchNow(`${xlat}/xlat/unit?space=${space}&rip=${rip}&mode=${mode}`)) || new Uint8Array(0));
    return u && { module: new WebAssembly.Module(u.code.slice()), reloc: u.reloc };
  }
  async function unitDo(rip, mode = 0) {
    const t0 = performance.now();
    classifyFetch(rip, mode);
    workSinceGc += 16;
    lastUnits.push(rip);
    if (lastUnits.length > 32) lastUnits.shift();
    if (wx) await refreshCode(rip);
    if (xlatMb && Atomics.load(xlatMb, 15) === 1 && env.moduleFor && !dumpDir) { // (HTTP until the app has the channel)
      // the bytes through the channel, the module from the page (compiled once for every worker)
      if (env.data.bundles && env.data.localCompile && env.moduleLocal && mode !== 2) {
        const b = xlatBundle(rip, mode), t1 = performance.now(), r = openBundleBytes(b, env.moduleLocal), t2 = performance.now();
        tstats.fetchMs += t2 - t0; tstats.xlatMs += t1 - t0; tstats.modMs += t2 - t1;
        if (r) { tstats.units++; tstats.bytes += r.bytes; }
        return r;
      }
      let u;
      if (packs && mode !== 2 && mode !== 3) {
        const p = parsePack(xlatAsk(9, BigInt(rip), BigInt(mode || 0)));
        if (p && p.P) {
          const t1 = performance.now(), r = await havePack(p, () => xlatAsk(10, p.P.id, 0n)), t2 = performance.now();
          tstats.fetchMs += t2 - t0; tstats.xlatMs += t1 - t0; tstats.modMs += t2 - t1;
          if (r) return r;
        }
        u = parseUnit((p && p.u) || xlatUnit(rip, mode) || new Uint8Array(0));
      } else u = parseUnit(xlatUnit(rip, mode) || new Uint8Array(0));
      if (!u) { tstats.fetchMs += performance.now() - t0; return null; }
      let code = u.code.slice();
      const t1 = performance.now();
      const compileIt = async (c, key) => {
        if (env.data.localCompile && env.moduleLocal) return env.moduleLocal(c);
        const m = await env.moduleFor(key, c.slice()); // (a copy: the page takes the buffer)
        if (!m) throw new Error('the page could not compile it');
        return m;
      };
      // A unit that doesn't compile (seen twice: a translation that
      // compiled fine offline): what it was, then the translator again, and
      // whether its bytes came back the same (the translator or its cache) or
      // not (the channel); the second, if it compiles, goes on
      let module;
      try {
        module = await compileIt(code, u.key);
      } catch (e) {
        const hex = (b) => Array.from(b.subarray(0, 48), (x) => x.toString(16).padStart(2, '0')).join('');
        const sum = (b) => { let h = 0x811c9dc5; for (let i = 0; i < b.length; i++) h = Math.imul(h ^ b[i], 0x01000193); return (h >>> 0).toString(16); };
        post({ op: 'log', m: `[tid ${tid}] unit ${rip.toString(16)} mode ${mode} doesn't compile: ${e.message}; ${code.length} bytes, sum ${sum(code)}, key ${u.key}, slot ${u.slot}, starts ${hex(code)}` });
        const u2 = parseUnit(xlatUnit(rip, mode) || new Uint8Array(0));
        const code2 = u2 ? u2.code.slice() : new Uint8Array(0);
        post({ op: 'log', m: `[tid ${tid}] unit ${rip.toString(16)} again: ${code2.length} bytes, sum ${sum(code2)}, ${code2.length === code.length && sum(code2) === sum(code) ? 'the same' : 'different'}` });
        stats.badUnits = (stats.badUnits || 0) + 1;
        u = u2;
        code = code2;
        module = await compileIt(code, u.key);
      }
      const t2 = performance.now();
      tstats.fetchMs += t2 - t0;
      tstats.xlatMs += t1 - t0; // (the translator, through the channel)
      tstats.modMs += t2 - t1; // (the page: its cache, or a compile)
      // (slowWait=MS: units that took longer, to find stalls)
      if (env.data.slowWait && t2 - t0 > env.data.slowWait)
        post({ op: 'log', m: `[tid ${tid}] unit ${rip.toString(16)} took ${(t2 - t0).toFixed(0)} ms (translator ${(t1 - t0).toFixed(0)}, module ${(t2 - t1).toFixed(0)}; ${code.length} bytes)` });
      tstats.units++;
      tstats.bytes += code.length;
      return { module, bytes: code.length, slot: u.slot, reloc: u.reloc, code: env.data.batchK ? code : undefined }; // (code: for packing, runtime.js pack)
    }
    if (packs && !xlatMb && !dumpDir && mode !== 2 && mode !== 3) { // (the Mac's tools, over HTTP)
      const ask = async (q) => new Uint8Array(await (await fetch(`${xlat}/xlat/${q}`)).arrayBuffer());
      const p = parsePack(await ask(`pack?space=${space}&rip=${rip}&mode=${mode}`));
      const r = p && p.P && await havePack(p, () => ask(`packmodule?space=${space}&id=${p.P.id}`));
      tstats.fetchMs += performance.now() - t0;
      if (r) return r;
      const u = p && p.u && parseUnit(p.u);
      if (u) { tstats.units++; tstats.bytes += u.code.length; return { module: new WebAssembly.Module(u.code), bytes: u.code.length, slot: u.slot, reloc: u.reloc }; }
    }
    if (env.unitBroker && !dumpDir) {
      const r = await env.unitBroker(space, rip, mode);
      tstats.fetchMs += performance.now() - t0;
      if (!r) return null;
      tstats.units++;
      tstats.bytes += r.bytes;
      return r;
    }
    const r = await fetch(`${xlat}/xlat/unit?space=${space}&rip=${rip}&mode=${mode}`);
    const u = parseUnit(new Uint8Array(await r.arrayBuffer()));
    tstats.fetchMs += performance.now() - t0;
    if (!u) return null;
    if (env.bundleMates && !dumpDir && mode !== 2) {
      const list = [[rip, mode], ...env.bundleMates(rip, mode)];
      const b = new Uint8Array(await (await fetch(`${xlat}/xlat/bundle?space=${space}&units=${list.map(([r2, m2]) => r2 * 4 + (m2 & 3) + (m2 >> 2) * 2 ** 34).join(',')}`)).arrayBuffer());
      const r = openBundleBytes(b, (bytes) => {
        if (env.linkCheck) env.linkCheck(list, bytes, space, xlat); // (the linker against kernel/unitlink.js)
        return new WebAssembly.Module(bytes);
      });
      if (r) { tstats.units++; tstats.bytes += r.bytes; return r; }
    }
    const t1 = performance.now();
    const module = new WebAssembly.Module(u.code);
    if (dumpDir) kept.set('u' + rip.toString(16), u.code.slice());
    tstats.compileMs += performance.now() - t1;
    tstats.units++;
    tstats.bytes += u.code.length;
    return { module, bytes: u.code.length, slot: u.slot, reloc: u.reloc };
  }
  // A region made in the background (env.data.regionBg): asked for and not
  // waited for, one at a time a thread; the unit that got hot runs on, and
  // runtime.js puts the region in at a syscall once it's here. Waiting held
  // the thread ~15 ms each, several times a second in a big level.
  let bg = null, bgDone = null;
  const regBox = env.data.regMailbox ? regionBox(env.data.regMailbox, env.data.regData) : null;
  function regionStart(rips, profile, mode) {
    if (bg || bgDone) return false;
    if (!xlatMb) { // (no channel: the Mac's tools, over HTTP)
      const at = performance.now();
      bg = { http: true };
      const got = (b) => { bg = null; bgDone = { rips, mode, b }; stats.bgRegions = (stats.bgRegions || 0) + 1; stats.bgMs = (stats.bgMs || 0) + performance.now() - at; };
      fetch(`${xlat}/xlat/region?space=${space}`, { method: 'POST', body: regionBody(rips, profile, mode) }).then((r) => r.arrayBuffer()).then((b) => got(new Uint8Array(b)), () => got(new Uint8Array(0)));
      return true;
    }
    if (!regBox) return false;
    const token = regBox.claim();
    if (!token) return false;
    const body = regionBody(rips, profile, mode), head = new Uint8Array(32), hv = new DataView(head.buffer);
    hv.setUint32(0, 7, true);
    hv.setUint32(4, space, true);
    if (!regBox.ask(head, body)) return false;
    bg = { rips, mode, token, at: performance.now() };
    return true;
  }
  function regionFinish() {
    const b = regBox.take(bg.token);
    if (b === undefined) return; // (on its way)
    const done = bg;
    bg = null;
    bgDone = { rips: done.rips, mode: done.mode, b: b || new Uint8Array(0), lost: b === null };
    if (b === null) { stats.bgLost = (stats.bgLost || 0) + 1; return; }
    stats.bgRegions = (stats.bgRegions || 0) + 1;
    stats.bgMs = (stats.bgMs || 0) + performance.now() - done.at;
  }
  // (-> { rips, mode, r: the region, or null }, once)
  function regionPoll() {
    if (bg && !bg.http) regionFinish();
    if (!bgDone) return null;
    const d = bgDone;
    bgDone = null;
    return { rips: d.rips, mode: d.mode, lost: d.lost, r: regionModule(d.b, d.rips) };
  }
  // (in one buffer, made once: whoever gets it copies it or sends it off right away)
  let regionWords = null;
  function regionBody(rips, profile, mode) { // (translator.cpp fexwasm_region)
    const most = 2 + rips.length * (3 + profile.maxSuccessors) + profile.maxWords;
    if (!regionWords || regionWords.length < most) regionWords = new Uint32Array(most);
    const w = regionWords;
    let at = 0;
    w[at++] = rips.length | (mode || 0) << 24;
    for (const r of rips) w[at++] = r;
    w[at++] = rips.length;
    for (const r of rips) { w[at++] = r; at = profile.successors(r, w, at); }
    return new Uint8Array(w.buffer, 0, 4 * profile.callSites(w, at));
  }
  function regionModule(b, rips) {
    if (!b.length) return null;
    tstats.regions++;
    tstats.bytes += b.length;
    if (dumpDir) kept.set('r' + rips[0].toString(16), b.slice());
    if (b[0] === 0 && b[1] === 0x61 && b[2] === 0x73 && b[3] === 0x6d) return { module: new WebAssembly.Module(b), bytes: b.length };
    const u = parseUnit(b);
    return u ? { module: new WebAssembly.Module(u.code), bytes: u.code.length, reloc: u.reloc } : null;
  }
  async function region(rips, profile, mode) {
    const body = regionBody(rips, profile, mode), t0 = performance.now();
    let b = null;
    // (through the xlat channel, op 7, when it's up: not HTTP, whose POSTs
    // WebKit's networking process kept until it was killed, closing the
    // page's OPFS handles)
    const respAt = (32 + body.length + 4095) & ~4095;
    if (xlatMb && Atomics.load(xlatMb, 15) === 1 && respAt + (1 << 20) <= xlatData.length) {
      b = chanCall(xlatMb, 0, 32 + body.length, respAt, xlatData.length - respAt, 1,
        (n) => (n > 0 ? xlatData.slice(respAt, respAt + n) : new Uint8Array(0)),
        () => {
          xlatDv.setUint32(0, 7, true);
          xlatDv.setUint32(4, space, true);
          xlatDv.setBigUint64(8, 0n, true);
          xlatDv.setBigUint64(16, 0n, true);
          xlatDv.setBigUint64(24, 0n, true);
          xlatData.set(body, 32);
        });
    } else {
      const r = await fetch(`${xlat}/xlat/region?space=${space}`, { method: 'POST', body });
      b = new Uint8Array(await r.arrayBuffer());
    }
    tstats.fetchMs += performance.now() - t0;
    if (!b.length) return null;
    tstats.regions++;
    tstats.bytes += b.length;
    if (dumpDir) kept.set('r' + rips[0].toString(16), b.slice());
    // (a unit's header: its call inline caches' slots, e.s<i>, which
    // runtime.js maps to this thread's numbering (compactSlots); a raw module
    // from an older translator)
    if (b[0] === 0 && b[1] === 0x61 && b[2] === 0x73 && b[3] === 0x6d) return { module: new WebAssembly.Module(b), bytes: b.length };
    const u = parseUnit(b);
    if (!u) return null;
    return { module: new WebAssembly.Module(u.code), bytes: u.code.length, reloc: u.reloc };
  }

  // Paged memory (pager.js; backend.h PagedUnit): the kernel brings a page
  // into a frame and puts it in this thread's TLB: the frame's wasm address.
  const NR_PAGEFAULT = 0x10003, TLB = tb + (cfg.tlbAddr || 0x1A_0000), TLB_BITS = cfg.tlbBits || 10;
  const tlbSlot = (page) => Math.imul(page, 0x9E3779B1) >>> (32 - TLB_BITS); // (pager.js: a set of 2 ways)
  const tlbPut = (i32, at, page, frame) => { // (pager.js tlbPut)
    const e = at + 4 * tlbSlot(page);
    if (Atomics.load(i32, e) === page) { Atomics.store(i32, e + 1, frame); return e; }
    if (Atomics.load(i32, e + 2) === page) { Atomics.store(i32, e + 3, frame); return e + 2; }
    const p0 = Atomics.load(i32, e);
    if (p0) {
      const f0 = Atomics.load(i32, e + 1);
      Atomics.store(i32, e + 2, 0);
      Atomics.store(i32, e + 3, f0);
      Atomics.store(i32, e + 2, p0);
      // (p0 may have gone since way 0 was read: another thread's munmap or
      // decommit (pager.js drop) clears the table, then every TLB. Checked
      // like a fill, after the write: else it came back to way 1 with a
      // frame since given to another page, and this thread and the rest saw
      // two different copies of p0)
      const ok = pageTable && p0 >= 0x1_0010 && p0 < 0x10_0000 &&
        Atomics.load(i32, (pageTable.table >>> 2) + (p0 - 0x1_0000)) === (f0 - pageTable.frames) / 0x1_0000 + 1;
      if (!ok) Atomics.store(i32, e + 2, 0);
    }
    Atomics.store(i32, e, 0);
    Atomics.store(i32, e + 1, frame);
    Atomics.store(i32, e, page);
    return e;
  };
  const BOUNCE = tb + (cfg.pagedExitAddr || 0x1A_4000) + 0x100; // (after the exit's record)
  // (a page already in a frame: from the pager's page table, into the TLB,
  // without the kernel; the order against an eviction is in pager.js)
  const NR_PAGEINFO = 0x10004;
  let pageTable = null;
  const pageFaultStats = { fast: 0, kernel: 0 }; // (said with the runtime's paged exits)
  let needSeen = 0; // (pager.js bumpNeed: the kernel wants frames, this TLB goes)
  // (at a TLB miss or a syscall: between instructions, no frame address in use)
  function giveTLB() {
    const i32 = gv.i32, need = Atomics.load(i32, pageTable.table >>> 2);
    if (need === needSeen) return;
    needSeen = need;
    for (let e = TLB >>> 2, end = e + 4 * (1 << TLB_BITS); e < end; e += 2) Atomics.store(i32, e, 0);
  }
  function learnTable() {
    const r = kcall(NR_PAGEINFO, 0n, 0n, 0n, 0n, 0n, 0n);
    if (r > 0n) pageTable = { table: Number(r & 0xffffffffn), frames: Number(r >> 32n) };
    // (ptable=1, an experiment: units read the table themselves, backend.cpp TLBFunction)
    if (cfg.pagedTableAddr && pageTable) {
      const dv = gv.dv, at = tb + cfg.pagedTableAddr;
      dv.setUint32(at + 4, (pageTable.frames - 0x1_0000) >>> 0, true);
      dv.setUint32(at, (pageTable.table - 0x1_0000 * 4) >>> 0, true);
    }
  }
  // (the direct table, pager.js: a resting page wakes here, without the kernel)
  const DIRECT = cfg.directTable || 0, WAKE_AGE = env.data.wakeAge ?? 3;
  function directFill(page) {
    if (page >= 0x10_0000) return 0;
    if (!pageTable) learnTable();
    const u32 = gv.u32, at = (DIRECT >>> 2) + page;
    for (;;) {
      const v = Atomics.load(u32, at);
      if (v === 1) return 0;
      if (!(v & 1)) return v; // (active: another thread's doing, or this one's)
      if (Atomics.compareExchange(u32, at, v, v - 1) !== v) continue;
      pageFaultStats.fast++;
      if (pageTable) { // (woken: left alone for longer each time, pager.js evictDirect)
        const u8 = gv.u8, r = pageTable.table + 0xF_0000 * 4 + (v - 1 - pageTable.frames) / 0x1_0000;
        u8[r] = Math.min(u8[r] + WAKE_AGE, WAKE_AGE * 5);
      }
      return v - 1;
    }
  }
  // (a page already in a frame: into the TLB -> the frame; else 0)
  function fillFast(page) {
    if (DIRECT) return directFill(page);
    if (!pageTable) learnTable();
    if (pageTable) giveTLB();
    if (pageTable && page >= 0x1_0010 && page < 0x10_0000) { // (from PAGED_FIRST: page 0x10000's entry is bumpNeed's)
      const i32 = gv.i32, ti = (pageTable.table >>> 2) + (page - 0x1_0000);
      const f = Atomics.load(i32, ti);
      if (f > 0) {
        const frame = pageTable.frames + (f - 1) * 0x1_0000, e = tlbPut(i32, TLB >>> 2, page, frame);
        if (Atomics.load(i32, ti) === f) {
          pageFaultStats.fast++;
          gv.u8[pageTable.table + 0xF_0000 * 4 + f - 1] = 1; // (referenced: pager.js refs)
          return frame;
        }
        Atomics.store(i32, e, 0);
      }
    }
    return 0;
  }
  // A paged unit's miss, in the middle of it (runtime.js pfill): the frame,
  // or 0 for a bad address (no rip: no signal; the unit then leaves, and
  // pageFault makes it the guest's). Nothing else of the unit's holds a
  // frame's address meanwhile (backend.cpp MemoReset), so the TLB may go.
  function pageFill(a, write) {
    const f = fillFast(Number(a >> 16n));
    if (f) return f;
    pageFaultStats.kernel++;
    const r = kcall(NR_PAGEFAULT, a, write ? 1n : 0n, 0n, 0n, 0n, 0n);
    return r > 0n ? Number(r) : 0;
  }
  function pageFault(a, write, rip) {
    a = BigInt.asUintN(64, BigInt(a));
    const quick = fillFast(Number(a >> 16n));
    if (quick) return quick;
    pageFaultStats.kernel++;
    // (rip: from a paged exit, the state as before that instruction: a bad
    // address becomes the guest's SIGSEGV, and this throws REDIRECT to it)
    const r = kcall(NR_PAGEFAULT, a, write ? 1n : 0n, 0n, rip ? BigInt(rip) : 0n, 0n, 0n);
    if (r < 0n) throw new Error(`segmentation fault at 0x${BigInt.asUintN(64, BigInt(a)).toString(16)} (paged memory, ${r})`);
    return Number(r);
  }
  function frameFor(a, write) {
    if (DIRECT) return directFill(Number(a >> 16n)) || pageFault(a, write);
    const page = Number(a >> 16n), u32 = gv.u32, e = (TLB >>> 2) + 4 * tlbSlot(page);
    return u32[e] === page ? u32[e + 1] : u32[e + 2] === page ? u32[e + 3] : pageFault(a, write);
  }
  // A slow unit's access (e.pxlat): the wasm address of guest [a, a + size)
  // (flat, or through the TLB); one crossing into the next page gets a bounce
  // buffer, which e.pflush writes back for a store.
  let bounce = null;
  function pxlat(a, sizeFlags) {
    a = BigInt.asUintN(64, BigInt(a));
    if (a < 0x1_0000_0000n) return Number(a);
    const size = (sizeFlags & 0xff) || 1, write = (sizeFlags >> 8) & 1, off = Number(a & 0xffffn);
    if (off + size <= 0x1_0000) return frameFor(a, write) + off;
    const u8 = gv.u8, first = 0x1_0000 - off;
    const f0 = frameFor(a, write);
    u8.copyWithin(BOUNCE, f0 + off, f0 + 0x1_0000);
    const f1 = frameFor(a + BigInt(first), write);
    u8.copyWithin(BOUNCE + first, f1, f1 + (size - first));
    if (write) bounce = { a, size, first };
    return BOUNCE;
  }
  function pflush() {
    if (!bounce) return;
    const { a, size, first } = bounce;
    bounce = null;
    const u8 = gv.u8, off = Number(a & 0xffffn);
    const f0 = frameFor(a, 1);
    u8.copyWithin(f0 + off, BOUNCE, BOUNCE + first);
    const f1 = frameFor(a + BigInt(first), 1);
    u8.copyWithin(f1, BOUNCE + first, BOUNCE + size);
  }

  const rt = FexRuntime.createRuntime({
    mem,
    epoch: codeEpoch,
    now: () => performance.now(),
    dispatcher: dispatcherModule(dispatcher),
    translateAsync: unit,
    unitNow: xlatMb || env.fetchNow ? unitNow : null,
    packs,
    translateRegionAsync: env.data.noRegions ? null : region, // (noRegions: units only; regions take their call caches' slots like units, compactSlots or not)
    compactSlots: !!env.data.compactSlots,
    gcPressure: env.data.gcPressure || 0, // (64 MB buffers per nudge: runtime.js gcPressure)
    gcKickMs: env.data.gcKickMs || 0, // (a wasm memory per nudge instead: runtime.js gcPressure)
    regionStart: env.data.regionBg && !env.data.noRegions ? regionStart : null, regionPoll: env.data.regionBg ? regionPoll : null,
    regionAfterMs: env.data.regionAfterMs, pagedRegions: env.data.pagedRegions !== false,
    evictMs: env.data.evictMs || 0, hotIdleMs: env.data.hotIdleMs || 0, evictUnits: env.data.evictUnits || 0, retain: env.data.retain || 0, // (runtime.js retain)
    newUnits: () => (tstats.fNew || 0) + (tstats.mates || 0), // (a bundle's all: they take memory whether they run or not)
    // // (runtime.js maybeEvict's burst: units never had before)
    batchK: env.data.batchK || 0, batchAgeMs: env.data.batchAgeMs, batchKeep: !!env.data.batchKeep, // (runtime.js pack)
    exitSites: !!env.data.exitSites, victimMax: env.data.victimMax ?? 0, victimMs: env.data.victimMs ?? 15000, // (runtime.js victims)
    // (unitBudget: units all threads may hold before each evicts what has
    // been idle for 1 s instead of evictMs: a level load brings new code
    // while the last one's is still held, ~27k units in a big game, and
    // WebContent's 2 GB went. k32[8]: the kernel's total.)
    // (Under the budget: every evictMs, the page's evict=SECONDS. At 5 s that
    // threw away 300 units a second in a big level with 20k of a 40k budget
    // held, and each turn of the camera fetched ~7000 of them again: 11 to 4
    // fps, for seconds. Now evict=120 in level.sh: what the budget holds stays.
    // Over it: what was idle since the last look goes, then every 10 s; 10%
    // over: every second.)
    unitsOver: env.data.unitBudget ? () => {
      const held = Atomics.load(k32, 8), most = env.data.unitBudget;
      return held > most ? { units: held - 0.95 * most, held } : null;
    } : null,
    evictIntervalMs: env.data.unitBudget ? () => {
      const held = Atomics.load(k32, 8), most = env.data.unitBudget, ms = env.data.evictMs || 1000;
      return held > most * 1.1 ? Math.min(1000, ms) : held > most ? Math.min(10000, ms) : ms;
    } : null,
    syscall,
    syswait,
    pause,
    threadBase: tb,
    csAt: tb + cfg.ctx + cfg.csIdxOff, segTablesAt: tb + cfg.ctx + cfg.segTablesOff,
    hotAddr: cfg.hotAddr, hotThreshold: cfg.hotThreshold, missAddr: cfg.missAddr,
    dispatchBase: cfg.dispatchBase, dispatchBits: cfg.dispatchBits, dispatchShiftAddr: cfg.dispatchShiftAddr || 0,
    slotTagBase: cfg.slotTagBase, slotTagCount: cfg.slotTagCount,
    unitCounterBase: cfg.unitCounterBase, unitCounterBits: cfg.unitCounterBits,
    callSiteBase: cfg.callSiteBase, callSiteBits: cfg.callSiteBits,
    pagedExitAddr: cfg.pagedExitAddr, pagedExitRIP: cfg.pagedExitRIP, tlbAddr: cfg.tlbAddr, tlbBits: cfg.tlbBits, directTable: DIRECT,
    pageFault, pxlat, pflush, pageFill, pagedAll: !!env.data.pagedAll, regionHot: env.data.regionHot || 1,
    pagedDebug: env.data.pagedDebug, log: env.data.pagedDebug ? (m) => post({ op: 'log', m: `[tid ${tid}] ${m}` }) : undefined,
    warn: (m) => post({ op: 'log', m: `[tid ${tid}] ${m}` }),
    pageFaultStats,
    pagedTrace: env.data.pagedTrace || 0, // (the first that many retranslations as paged units, logged)
  });


  // (mn) A thread waiting idleFlushMs (env.data.idleFlushMs; 0, the page's
  // default, off: on the Mac page the churn raised the footprint) in one
  // syswait lets its code go (runtime.js idleFlush), once a wait
  let idleTimer = 0;
  const idleFlushMs = env.data.idleFlushMs || 0;
  if (mn && idleFlushMs) {
    idleTimer = setInterval(() => {
      if (!waitingSince || idleFlushed || performance.now() - waitingSince < idleFlushMs) return;
      idleFlushed = true;
      rt.idleFlush();
    }, Math.min(2000, idleFlushMs));
  }
  async function main() {
    k32[s32 + 30] = 0; // (not in a GPU call; the slot's last thread may have left it set)
    if (env.threadMap) post({ op: 'log', m: `[threadmap] tid ${tid} pid ${pid} node ${env.threadMap}` });
    const ctx = tb + cfg.ctx;
    const ripOf = () => Number(gv.dv.getBigUint64(ctx + cfg.ripOff, true) & 0xffffffffn);
    for (;;) {
      try {
        if (cfg.pagedTableAddr && cfg.paged && !pageTable) learnTable(); // (before any unit looks there)
        await rt.runAsync(ripOf(), STOP);
        throw new Error('reached the stop address');
      } catch (e) {
        if (e === REDIRECT) {
          stats.redirects = (stats.redirects || 0) + 1;
          if (dropRange) stats.redirectDrops = (stats.redirectDrops || 0) + 1;
          if (gpuOpening) { await gpuOpening; gpuOpening = null; }
          if (flushAll) {
            flushAll = false;
            rt.newEpoch();
          }
          if (dropRange) {
            const [lo, hi] = dropRange;
            dropRange = null;
            if (env.data.traceCode) post({ op: 'log', m: `[tid ${tid}] dropping its code at ${lo.toString(16)}-${hi.toString(16)}` });
            rt.dropCode(lo, hi);
          }
          continue;
        }
        if (e === EXIT) break;
        let sig = 11, rip = 0, code = 0, record = 0n;
        const m = /translation failed at 0x([0-9a-f]+)/.exec((e && e.message) || '');
        if (m) {
          rip = parseInt(m[1], 16);
          if (rip === BREAK_RIP) {
            const dv = gv.dv;
            sig = dv.getUint8(tb + cfg.faultAddr) || 5;
            code = dv.getUint8(tb + cfg.faultAddr + 2);
            record = dv.getBigUint64(tb + cfg.faultAddr, true);
            // (the guest's signal, if it has a handler: REDIRECT to it)
            try {
              if (mn) await kcallAsync(NR_FAULT, BigInt(sig), BigInt(ripOf()), BigInt(code), record);
              else kcall(NR_FAULT, BigInt(sig), BigInt(ripOf()), BigInt(code), record);
            } catch (e2) {
              if (e2 === REDIRECT) continue;
              if (e2 !== EXIT) throw e2;
              break;
            }
          } else {
            // A jump to memory that isn't code: the guest's SIGSEGV, there, as
            // a page fault (14) of an instruction fetch (0x15). A program may
            // handle it; one without a handler ends below.
            gv.dv.setBigUint64(ctx + cfg.ripOff, BigInt(rip), true);
            code = 2; // (SEGV_ACCERR)
            record = 0x15n << 32n | 14n << 8n | 11n;
          }
        } else {
          const frames = e && e.stack ? e.stack.split('\n') : [];
          post({ op: 'log', m: `[tid ${tid}] ${e && e.name}: ${e && e.message} (memory ${mem.buffer.byteLength.toString(16)}; ${frames.length} frames)\n  ${frames.slice(0, 6).join('\n  ')}` });
          // (the guest code of the unit it was in, as it is now)
          const um = /\b[ur]([0-9a-f]+)[@ ]/.exec((e && e.stack) || '');
          if (um) {
            const at = parseInt(um[1], 16), b = new Uint8Array(mem.buffer, at, Math.min(48, mem.buffer.byteLength - at));
            post({ op: 'log', m: `[tid ${tid}] code at ${at.toString(16)}: ${[...b].map((x) => x.toString(16).padStart(2, '0')).join('')}` });
          }
          code = -1;
          // (a trap in the dispatch: what it knew about the RIPs involved)
          if (e instanceof WebAssembly.RuntimeError && rt.describe) {
            const rips = [ripOf(), ...lastUnits.slice(-3)];
            for (const r of [...new Set(rips)]) post({ op: 'log', m: `[tid ${tid}] ${rt.describe(r >>> 0)}` });
          }
          if (dumpDir && e && e.stack) {
            for (const m2 of e.stack.matchAll(/at ([ur][0-9a-f]+) /g)) {
              const b = kept.get(m2[1]);
              if (b && env.dump) env.dump(`${pid}-${tid}-${m2[1]}.wasm`, b);
            }
          }
        }
        if (cfg.profAddr) {
          const u8 = gv.u8, at = gv.u32[(tb + cfg.profAddr) >> 2];
          let z = at; while (z < at + 64 && u8[z]) z++;
          let e2 = z; while (e2 < z + (64 << 20) && !u8[e2]) e2++;
          post({ op: 'log', m: `[tid ${tid}] zeros after ${at.toString(16)}: ${z.toString(16)}-${e2.toString(16)}` });
        }
        post({ op: 'log', m: `[tid ${tid}] last units: ${lastUnits.map((r) => r.toString(16)).join(' ')}` + (cfg.profAddr ? `; last entered ${gv.u32[(tb + cfg.profAddr) >> 2].toString(16)}: ${[...new Uint8Array(mem.buffer, gv.u32[(tb + cfg.profAddr) >> 2], 16)].map((x) => x.toString(16).padStart(2, '0')).join(' ')}` : '') });
        try {
          if (mn) await kcallAsync(NR_FAULT, BigInt(sig), BigInt(rip), BigInt(code), record);
          else kcall(NR_FAULT, BigInt(sig), BigInt(rip), BigInt(code), record);
        } catch (e2) {
          if (e2 === REDIRECT) continue;
          if (e2 !== EXIT) throw e2;
        }
        break;
      }
    }
    stats.aliveMs = performance.now() - bornAt;
    stats.deepExits = gv.dv.getUint32(tb + 0x6C, true); // (FEXWASM_COUNTDEEP)
    post({ op: 'threadStats', tid, pid, stats, tstats, rt: rt.stats });

  }
  return main().finally(() => { if (idleTimer) clearInterval(idleTimer); rt.closePacks(); });

}

// A unit from the translator (linux mode): u32 slot, u64 module hash, i64
// displacement, u32 n, n u32 inline cache slots, the module.
function parseUnit(b) {
  if (b.length < 24) return null;
  const dv = new DataView(b.buffer, b.byteOffset, b.length);
  const n = dv.getUint32(20, true), head = 24 + 4 * n;
  if (b.length < head) return null;
  const s = [];
  for (let i = 0; i < n; i++) s.push(dv.getUint32(24 + 4 * i, true));
  return { slot: dv.getUint32(0, true), key: dv.getUint32(4, true) + ':' + dv.getUint32(8, true), code: b.subarray(head),
    reloc: { d: dv.getBigInt64(12, true), s } };
}

// The host side of unitBroker: fetches units from the translator and
// compiles each distinct module (by the hash the translator sends) once.
// Code epochs (epochBytes): compiled code is most of WebContent's memory
// (JSC keeps ~6x a module's wasm size, and every thread's instance of it),
// and most of it runs once (Wine starting up); after epochBytes of wasm
// compiled, the cache forgets its modules and epoch[0] goes up, so each
// thread drops all its units at its next safe point (thread_core's
// syscalls, runtime.js misses) and JSC can free what nobody uses again.
function UnitCache(xlat, fetchImpl, epochBytes = 0) {
  const mods = new Map(); // module hash -> Promise<WebAssembly.Module>
  // (forgetMs: a module nobody asked for in that long leaves the cache: the
  // threads that use it hold it themselves, and let it go when it's cold)
  const lastAsked = new Map(), forgetMs = G.unitForgetMs || 0;
  let sweepAt = 0, gcAt = 0;
  function asked(key) {
    if (!forgetMs) return;
    const t = performance.now();
    lastAsked.set(key, t);
    if (t < sweepAt) return;
    sweepAt = t + forgetMs / 4;
    let gone = 0;
    for (const [k, at] of lastAsked) if (t - at > forgetMs) { lastAsked.delete(k); mods.delete(k); gone++; } // (the interpreter's stay)
    // (and a collection, for them to be freed: see runtime.js gcPressure)
    if (G.unitGcPressure && gone >= 200 && t >= gcAt) {
      gcAt = t + 10000;
      try { for (let i = 0; i < 8; i++) new Uint8Array(new ArrayBuffer(64 << 20))[0] = 1; } catch (e) { /* (address space: next time) */ }
    }
  }
  const stats = { requests: 0, compiled: 0, compiledBytes: 0, fetchMs: 0, compileMs: 0, epochs: 0, freed: 0, freedBytes: 0 };
  // (how many of the modules it compiled JSC has collected here, and their
  // wasm bytes: what's left holds memory, ~6.6x its wasm in compiled code)
  const fin = typeof FinalizationRegistry !== 'undefined' ? new FinalizationRegistry((n) => { stats.freed++; stats.freedBytes += n; }) : null;
  const track = (p, n) => { if (fin) p.then((m) => fin.register(m, n), () => {}); return p; };
  const epoch = new Int32Array(new SharedArrayBuffer(4));
  let bytesThisEpoch = 0;
  function compiled(n) {
    stats.compiled++;
    stats.compiledBytes += n;
    bytesThisEpoch += n;
    if (epochBytes && bytesThisEpoch > epochBytes) {
      bytesThisEpoch = 0;
      mods.clear();
      stats.epochs++;
      Atomics.add(epoch, 0, 1);
    }
  }
  async function get(space, rip, mode = 0) {
    stats.requests++;
    const t0 = performance.now();
    const r = await (fetchImpl || fetch)(`${xlat}/xlat/unit?space=${space}&rip=${rip}&mode=${mode}`);
    const u = parseUnit(new Uint8Array(await r.arrayBuffer()));
    const t1 = performance.now();
    stats.fetchMs += t1 - t0;
    if (!u) return null;
    let p = mods.get(u.key);
    if (!p) {
      p = track(WebAssembly.compile(u.code), u.code.length);
      mods.set(u.key, p);
      compiled(u.code.length);
    }
    asked(u.key);
    const module = await p;
    stats.compileMs += performance.now() - t1;
    return { module, slot: u.slot, bytes: u.code.length, reloc: u.reloc, code: G.unitCode ? u.code : undefined }; // (G.unitCode: for packing in the threads)
  }
  // the module for bytes the caller has (by their hash)
  function module(key, code) {
    let p = mods.get(key);
    if (!p) {
      p = track(WebAssembly.compile(code), code.length);
      mods.set(key, p);
      compiled(code.length);
    }
    asked(key);
    stats.requests++;
    return p;
  }
  return { get, module, stats, epoch, live: () => mods.size, has: (key) => mods.has(key) };
}
// The packs that this worker's threads of one process (space) have, by their
// units (rip + mode * 2^32: runtime.js mkey): one thread asks the app for a
// pack, and for the others it is there. One no thread has had an instance of
// for 15 s goes, and once no worker has it, its module and compiled code.
// Which of its units are in use goes to the page (packUse), which has what's
// left of the emptiest ones put in new packs: order(ask, leave) are its orders,
// ask: tell the app what you have of these, leave: out of these, their units
// come back in the new ones (session.js).
const packIndexes = new Map();
function packIndex(space, dropped) {
  let x = packIndexes.get(space);
  if (x) return x;
  const of = new Map(), all = new Map();
  const forget = (P) => { for (const key of P.keys) if (of.get(key) === P) of.delete(key); };
  const letGo = (P) => {
    for (const [name, Q] of all) if (Q === P) { all.delete(name); break; }
    forget(P);
    if (dropped && ![...all.values()].some((Q) => Q.id === P.id)) dropped(P.id);
  };
  x = {
    all, orders: 0, ask: new Set(), retire: null,
    order(ask, leave) {
      x.ask = new Set(ask);
      x.retire = ask;
      const out = new Set(leave);
      for (const P of all.values()) if (out.has(P.id)) { P.gone = true; forget(P); }
      x.orders++;
    },
    use: () => [...all.values()].filter((P) => P.open > 0).map((P) => { const m = new Uint32Array(4); P.uses.forEach((n, k) => { if (n) m[k >> 5] |= 1 << (k & 31); }); return [P.id, m]; }),
    get(key) {
      const P = of.get(key);
      if (!P) return null;
      const k = P.keys.indexOf(key);
      return { pack: P, k, bytes: P.sizes[k], slot: P.slots[k] };
    },
    // (keys: which of its units are the code that's here now)
    add(name, P, keys) {
      all.set(name, P);
      P.gone = false;
      P.used = performance.now();
      keys.forEach((key, k) => { if (key >= 0) { P.keys[k] = key; of.set(key, P); } });
    },
    drop(lo, hi) { for (const key of of.keys()) if (key % 4294967296 >= lo && key % 4294967296 < hi) of.delete(key); },
    has(lo, hi) { for (const key of of.keys()) if (key % 4294967296 >= lo && key % 4294967296 < hi) return true; return false; },
    opened(P, n) {
      P.open += n;
      P.used = performance.now();
      if (P.gone && P.open <= 0) letGo(P); // (compacted: at once)
    },
  };
  packIndexes.set(space, x);
  const timer = setInterval(() => {
    const t = performance.now();
    for (const P of [...all.values()]) if (P.open <= 0 && (P.gone || t - P.used >= 15000)) letGo(P);
  }, 10000);
  if (timer.unref) timer.unref();
  return x;
}
// The mailbox all threads ask for their background regions through (chan_web.js,
// kind xreg; a request at a time). Whoever asked comes for the answer when it
// next looks (regionPoll); if it doesn't (asleep, or in a long loop), the next
// thread that wants a region takes the mailbox over, and the first finds out
// by its token. Nothing here waits. (With the units' mailbox in its place, one
// sleeper stopped every thread that needed a unit.)
// Past the mailbox's own words: 8 the token, 9 when it asked.
const REGION_HOLD_MS = 200;
function regionBox(mailbox, data) {
  const mb = new Int32Array(mailbox), u8 = new Uint8Array(data), clock = () => Date.now() & 0x3fffffff;
  return {
    // -> a token, the mailbox now the caller's; 0: it's in use
    claim() {
      if (Atomics.load(mb, 15) !== 1) return 0;
      if (Atomics.compareExchange(mb, 0, 0, 1) !== 0) {
        if (Atomics.load(mb, 1) !== 2 || ((clock() - Atomics.load(mb, 9)) & 0x3fffffff) < REGION_HOLD_MS) return 0;
        if (Atomics.compareExchange(mb, 1, 2, 3) !== 2) return 0;
      }
      Atomics.store(mb, 9, clock());
      return (Atomics.add(mb, 8, 1) + 1) | 0 || (Atomics.add(mb, 8, 1) + 1) | 0;
    },
    // the claimed mailbox's request; false: too big (and it's free again)
    ask(head, body) {
      const at = (head.length + body.length + 4095) & ~4095;
      if (at + (1 << 20) > u8.length) { Atomics.store(mb, 1, 0); Atomics.store(mb, 0, 0); return false; }
      u8.set(head, 0);
      u8.set(body, head.length);
      mb[2] = 0; mb[3] = head.length + body.length; mb[4] = at; mb[5] = u8.length - at; mb[7] = 1;
      Atomics.store(mb, 1, 1);
      Atomics.notify(mb, 1);
      return true;
    },
    // -> the answer's bytes (empty: refused); undefined: not there yet; null: taken over by another
    take(token) {
      if (Atomics.load(mb, 8) !== token) return null;
      if (Atomics.compareExchange(mb, 1, 2, 3) !== 2) return undefined;
      if (Atomics.load(mb, 8) !== token) { Atomics.store(mb, 1, 2); return null; } // (another's answer: put back)
      const n = mb[6], b = n > 0 ? u8.slice(mb[4], mb[4] + n) : new Uint8Array(0);
      Atomics.store(mb, 1, 0);
      Atomics.store(mb, 0, 0);
      return b;
    },
  };
}
G.FexLinuxThread = { UnitCache, runThread, regionBox, packUse: () => [...packIndexes.values()].flatMap((x) => x.use()), packOrder: (ask, leave) => { for (const x of packIndexes.values()) x.order(ask, leave); } };
})(typeof globalThis !== 'undefined' ? globalThis : self);
