// A Linux kernel for x86-64 guest processes whose code runs as FEX-translated
// wasm (kernel/linux/thread.js), so that Wine can run as an ordinary x86-64
// Linux program. It runs in one worker (the "kernel worker") and is
// synchronous: guest threads post syscalls into slots of a shared buffer and
// wait; the kernel handles them in its loop. A syscall that has to wait
// (a read on an empty pipe, wait4, poll...) parks its thread and is retried
// when something it waits on changes.
//
// Processes each own a WebAssembly.Memory (their address space, below 4 GB)
// that all their threads share. fork copies it; execve starts a new one.
//
// The host (tools/linuxrun.js on Node; the app on the device) provides:
//   host.vfs                     files (kernel/linux/vfs_node.js)
//   host.spawnThread(info)       start a worker for a guest thread
//   host.killThread(tid)         stop a thread's worker
//   host.code(space, addr, u8)   guest code became executable (translator; u8 is a view of guest memory: a host that keeps it copies it)
//   host.uncode(space, addr, n)  and stopped being
//   host.dropSpace(space)        a process image is gone
//   host.write(fd, u8)           the console (fd 1 and 2 of the first process)
//   host.exit(code)              the first process exited
//   host.log(msg)
'use strict';
const performance = globalThis.performance; // (see thread_core.js)
const spinPause = typeof Atomics.pause === 'function' ? () => Atomics.pause() : null; // (the core idles a little between looks)

const { SYS, SYS_NAME, E, O, AT, PROT, MAP, CLONE, SIG, SA, S_IF, AUX } = require('./abi.js');
const ELF = require('./elf.js');
const X86 = require('./x86.js');
const { Pager, PAGED_BASE, PAGED_FIRST, PAGED_LIMIT, PPAGE, TLB, configureTLB, configureDirect, tlbSlot, tlbPut } = require('./pager.js');

const PAGE = 4096;
const WASM_PAGE = 65536;
const LOW_RESERVED = 0x10000;       // CRC and CPUID tables of the dispatcher, cmpxchg16b locks (absolute addresses)
const ADDR_LIMIT = 0xFFFF_0000;     // guest addresses stay below 4 GB (the wasm address)
const MMAP_BASE = 0x1000_0000;      // mmap placement starts here, bottom-up
const PIE_BASE = 0x0c00_0000;       // position-independent executables (above where a 32-bit Windows program's .exe goes: syscalls.js EXE32), their heap after them
const STACK_SIZE = 8 << 20;
const TB_SIZE = 0x20_0000;          // per-thread Sys area (CPUState, dispatcher tables)
const SLOT_BASE = 256, SLOT_SIZE = 128, MAX_SLOTS = 1024;
const INPUT_RING = 256;             // display input events the host can queue
const KSAB_SIZE = SLOT_BASE + SLOT_SIZE * MAX_SLOTS;
// slot state
const S_IDLE = 0, S_REQ = 1, S_DONE = 2, S_BUSY = 3;
// reply flags
const F_REDIRECT = 1, F_EXIT = 2;
// special requests from thread workers
const NR_FAULT = 0x10000;           // (signal, rip, si_code): the thread faulted
const NR_STARTED = 0x10001;         // the worker is up
const NR_SIGCHECK = 0x10002;        // (value): a futex wait in the worker saw a signal; value is its result
const NR_PAGEINFO = 0x10004;        // (): the pager's page table and frames (pager.js), table | frames << 32; 0 without one
const NR_PAGEFAULT = 0x10003;       // (address, write): a paged address's frame (pager.js), in the thread's TLB too
// slot words (int32 index from the slot base) the thread workers watch
const W_SIGPEND = 20;               // a signal is waiting for this thread
const W_FUTEX = 21;                 // the guest address the worker is futex-waiting on (0: none)
const W_OCCUPIED = 26;              // a worker may still use the slot: set here, cleared by the host when the worker is gone
const W_UNCODE = 27;                // code of its process went away: the worker drops what it translated there (codeGone)
const W_UNCODE_LO = 28, W_UNCODE_HI = 29; // (where: every range since it last looked, as one)
// syscalls that SA_RESTART restarts (Linux: -ERESTARTSYS)
const RESTARTABLE = new Set([0, 1, 16, 17, 18, 19, 20, 42, 43, 44, 45, 46, 47, 61, 72, 73, 247, 288, 295, 296]);

const BLOCK = Symbol('block');      // handler result: park the thread, retry the same call later
// Handler result: park the thread and retry with fn instead.
class Retry {
  constructor(fn) { this.fn = fn; }
}
const pageUp = (x) => Math.ceil(x / PAGE) * PAGE;
const pageDown = (x) => Math.floor(x / PAGE) * PAGE;
const big = (n) => BigInt(n);
const i32 = (b) => Number(BigInt.asIntN(32, b));
const u32 = (b) => Number(BigInt.asUintN(32, b));
// Paged guest memory (pager.js; host.paged): addresses from 4 GB up to
// PAGED_LIMIT are mappable too.
let pagedOn = false;
const PAGED_LIMIT_N = BigInt(PAGED_LIMIT);
// A guest pointer argument: guest addresses are below 4 GB (or in the paged
// range), and a pointer above that can't be anything we mapped.
const addr = (b) => {
  const v = BigInt.asUintN(64, b);
  if (v >> 32n && !(pagedOn && v < PAGED_LIMIT_N)) fail(E.FAULT);
  return Number(v);
};
// An address argument that may legitimately be anywhere (mmap hints, munmap):
// the full value, or Infinity at or above 4 GB (above the paged range).
const addr64 = (b) => {
  const v = BigInt.asUintN(64, b);
  return v >> 32n && !(pagedOn && v < PAGED_LIMIT_N) ? Infinity : Number(v);
};
const errno = (e) => -e;

class KError extends Error {
  constructor(code) {
    super('errno ' + code);
    this.code = code;
  }
}
const fail = (code) => { throw new KError(code); };

// ---------------------------------------------------------------------------
// Things threads wait on.
class WaitQueue {
  constructor() { this.threads = new Set(); }
  add(t) { this.threads.add(t); t.waitingOn.add(this); }
  wake(kernel) {
    for (const t of this.threads) kernel.makeRunnable(t);
    this.threads.clear();
  }
}

// ---------------------------------------------------------------------------
// Address space: a shared WebAssembly.Memory and its mappings.
// Memories for address spaces. The engine budgets address space over all
// of them by their maximum size (Safari on the Mac: 15 of 4 GB, 23 of 2 GB,
// 39 of 1 GB), and frees one only when it collects it; so a process gets the
// size it needs, and memories are reused: a dead image's memory goes back to
// the pool (with its record of what may be nonzero, zeroed as it is mapped
// again) once its workers are gone.
// The owner of mappings every process of a shared memory has (KUSER_SHARED_DATA).
const GLOBAL = { global: true };
const KUSER = 0x7ffe_0000;

class MemoryPool {
  constructor() { this.free = []; }
  take(maxPages, initialPages) {
    const now = performance.now();
    const i = this.free.findIndex((e) => e.maxPages === maxPages && e.readyAt <= now);
    if (i >= 0) {
      const e = this.free.splice(i, 1)[0];
      const have = e.mem.buffer.byteLength / WASM_PAGE;
      if (have < initialPages) e.mem.grow(initialPages - have);
      return e;
    }
    return { mem: new WebAssembly.Memory({ initial: initialPages, maximum: maxPages, shared: true }), dirty: [], maxPages };
  }
  give(mem, dirty, maxPages) {
    this.free.push({ mem, dirty, maxPages, readyAt: performance.now() + 1500 });
    if (this.free.length > 6) this.free.shift(); // (the oldest is left to the collector)
  }
}
const memoryPool = new MemoryPool();

class Mm {
  constructor(maxPages, initialPages) {
    this.maxPages = maxPages;
    // guest addresses: below the memory's maximum (and 4 GB)
    this.limit = Math.min(ADDR_LIMIT, maxPages * WASM_PAGE - WASM_PAGE);
    const e = memoryPool.take(maxPages, initialPages || 16);
    this.mem = e.mem;
    // sorted, non-overlapping {start, end, prot, flags, name, file?, owner}.
    // owner: the process image that mapped it; several processes can share
    // one memory (a shared address space), each changing only its own
    // mappings. GLOBAL: mapped for every process (KUSER_SHARED_DATA).
    this.vmas = [];
    this.dirty = e.dirty; // sorted intervals [start, end) that may hold nonzero bytes (a reused memory's too)
    this.users = 0; // processes using it
    this.version = 0; // changes with the mapping list
    this.sharedStamp = 0; // changes with its MAP_SHARED mappings (sharedVmas)
    this.dirtyBytes = this.dirty.reduce((n, [a, b]) => n + (b - a), 0);
    this.peakDirty = this.dirtyBytes;
    // (sorted intervals of dirty memory that must read as zero when it's next
    // accessible: remapped PROT_NONE, e.g. Wine's decommit. Zeroed then, not
    // now: reading a page the guest never touched makes it resident (see
    // zeroPages), and much of what's decommitted is never committed again.)
    this.stale = [];
    this.staleBytes = 0;
    this.peakSize = this.mem.buffer.byteLength;
    // pages mapped writable and executable, a bit each: code there can change
    // without a syscall (packers, JITs), so a thread brings the translator's
    // copy of such a page up to date before asking for a unit on it (thread_core.js),
    // and notes the page in the second half: it has translations
    this.wx = new Uint8Array(new SharedArrayBuffer(1 << 18));
  }
  setWx(start, end, on) {
    for (let p = start >>> 12, e = (end + 4095) >>> 12; p < e; p++) {
      if (on) this.wx[p >>> 3] |= 1 << (p & 7);
      else this.wx[p >>> 3] &= ~(1 << (p & 7));
    }
  }
  rebuildWx() {
    this.wx.fill(0, 0, 1 << 17);
    for (const v of this.vmas) if ((v.prot & 6) === 6) this.setWx(v.start, v.end, true);
  }
  // (views of all of it, made once and again when it has grown: runtime.js memViews)
  look() {
    const b = this.mem.buffer;
    if (b === this.viewed) return;
    this.viewed = b; this.u8all = new Uint8Array(b); this.dvall = new DataView(b); this.u32all = new Uint32Array(b); this.i32all = new Int32Array(b);
  }
  get u8() { this.look(); return this.u8all; }
  get dv() { this.look(); return this.dvall; }
  get u32() { this.look(); return this.u32all; }
  get i32() { this.look(); return this.i32all; }
  ensure(end) {
    const have = this.mem.buffer.byteLength;
    if (end <= have) return;
    const pages = Math.ceil((end - have) / WASM_PAGE);
    this.mem.grow(pages);
    this.peakSize = this.mem.buffer.byteLength;
  }
  find(a) {
    // index of the vma containing a, or -1
    let lo = 0, hi = this.vmas.length - 1;
    while (lo <= hi) {
      const m = (lo + hi) >> 1, v = this.vmas[m];
      if (a < v.start) hi = m - 1;
      else if (a >= v.end) lo = m + 1;
      else return m;
    }
    return -1;
  }
  // Paged memory: the first free [a, a + len) in the paged range (64 KB aligned), or -1.
  findFreeHigh(len) {
    let a = PAGED_FIRST;
    const vs = this.vmas;
    for (let i = this.lower(a); i < vs.length; i++) {
      if (vs[i].start >= a + len) break;
      a = Math.ceil(vs[i].end / PPAGE) * PPAGE;
    }
    return a + len <= PAGED_LIMIT ? a : -1;
  }
  // Index of the first mapping that ends after a.
  lower(a) {
    const vs = this.vmas;
    let lo = 0, hi = vs.length;
    while (lo < hi) {
      const m = (lo + hi) >> 1;
      if (vs[m].end <= a) lo = m + 1;
      else hi = m;
    }
    return lo;
  }
  isFree(start, end) {
    if (start < LOW_RESERVED || start >= end) return false;
    if (end > this.limit && !(start >= PAGED_FIRST && end <= PAGED_LIMIT)) return false;
    const i = this.lower(start);
    return i >= this.vmas.length || this.vmas[i].start >= end;
  }
  // First fit from MMAP_BASE. (Without the walk from the bottom: fits.get(n)
  // is an address below which no free [x, x + n) is left; a big level's load
  // made ~240 mmaps a second, mostly 4 KB, each walking ~24k mappings with
  // no gap, ~45 ms a second of the kernel's time. A hint is lowered
  // when a mapping goes (cut); the list replaced, they all go. Same answers.)
  findFree(len, align) {
    align = align || PAGE;
    if (this.fitOf !== this.vmas) { this.fits = new Map(); this.fitOf = this.vmas; }
    const hint = Math.max(this.fits.get(len) || 0, this.fits.get(PAGE) || 0); // (no free page below: no len either)
    let a = Math.ceil(Math.max(MMAP_BASE, hint) / align) * align;
    const vs = this.vmas;
    for (let i = this.lower(a); i < vs.length; i++) {
      const v = vs[i];
      if (v.start >= a + len) break;
      a = Math.ceil(v.end / align) * align;
    }
    if (a + len > this.limit) {
      if (hint > MMAP_BASE) { this.fits.clear(); return this.findFree(len, align); } // (a hint missed a gap: from the bottom)
      return -1;
    }
    if (align === PAGE) { // (an aligned fit says nothing of the page-aligned ones below it)
      if (this.fits.size >= 64) this.fits.clear();
      this.fits.set(len, a);
    }
    return a;
  }
  fitsFreed(start) { // (a mapping at start or above went: hints above the free gap it joined are wrong now)
    if (this.fitOf !== this.vmas || !this.fits.size) return;
    const i = this.lower(start), gap = i > 0 ? this.vmas[i - 1].end : 0;
    for (const [n, h] of this.fits) if (h > gap) this.fits.set(n, gap);
  }
  // The first free aligned [a, a + len) inside [lo, hi), going up from
  // from (step > 0) or down (step < 0); -1 if none.
  findFreeIn(lo, hi, from, len, step) {
    lo = Math.max(lo, LOW_RESERVED);
    if (lo >= PAGED_BASE) lo = Math.max(lo, PAGED_FIRST);
    hi = Math.min(hi, lo >= PAGED_BASE ? PAGED_LIMIT : this.limit); // (the paged range: pager.js)
    const vs = this.vmas, al = Math.abs(step);
    let a = from;
    if (step > 0) {
      for (let i = this.lower(a); a + len <= hi; i++) {
        if (i >= vs.length || vs[i].start >= a + len) return a >= lo ? a : -1;
        a = Math.ceil(vs[i].end / al) * al;
      }
    } else {
      while (a >= lo && a + len <= hi) {
        const i = this.lower(a);
        if (i >= vs.length || vs[i].start >= a + len) return a;
        // the lowest mapping in the way: go below it
        a = Math.floor((vs[i].start - len) / al) * al;
      }
    }
    return -1;
  }
  // Removes [start, end) from the mapping list, splitting mappings; only
  // owner's, if given.
  cut(start, end, owner) {
    const vs = this.vmas, i = this.lower(start);
    let j = i;
    const repl = [];
    for (; j < vs.length && vs[j].start < end; j++) {
      const v = vs[j];
      if (owner !== undefined && v.owner !== owner) { repl.push(v); continue; }
      if (v.shared || v.sharedPriv) this.sharedStamp++;
      if ((v.prot & 6) === 6) this.setWx(Math.max(v.start, start), Math.min(v.end, end), false);
      if (v.start < start) repl.push(Object.assign({}, v, { end: start }));
      if (v.end > end) {
        const r = Object.assign({}, v, { start: end });
        if (r.file) r.file = Object.assign({}, r.file, { offset: r.file.offset + (end - v.start) });
        repl.push(r);
      }
    }
    if (j > i) {
      vs.splice(i, j - i, ...repl);
      this.version++;
      this.fitsFreed(start);
    }
  }
  insert(v) {
    this.cut(v.start, v.end, v.owner);
    this.vmas.splice(this.lower(v.start), 0, v);
    if (v.shared || v.sharedPriv) this.sharedStamp++;
    if ((v.prot & 6) === 6) this.setWx(v.start, v.end, true); // (PROT_WRITE | PROT_EXEC)
    if (typeof process !== 'undefined' && process.env.FEXWASM_TRACECODE && (v.prot & 4)) console.error(`[mm] ${v.start.toString(16)}-${v.end.toString(16)} prot ${v.prot} ${v.name || ''}`);
    if (Mm.traceExec && (v.prot & 4) && v.name) Mm.traceExec(v); // (host.traceMaps: for profiles)
    this.version++;
  }
  // Does [start, end) hold mappings that aren't owner's (nor global)?
  foreign(start, end, owner) {
    const vs = this.vmas;
    for (let i = this.lower(start); i < vs.length && vs[i].start < end; i++) {
      if (vs[i].owner !== owner && vs[i].owner !== GLOBAL) return true;
    }
    return false;
  }
  // Removes all of owner's mappings; returns them.
  removeOwner(owner) {
    const gone = this.vmas.filter((v) => v.owner === owner);
    for (const v of gone) if ((v.prot & 6) === 6) this.setWx(v.start, v.end, false);
    if (gone.length) {
      this.vmas = this.vmas.filter((v) => v.owner !== owner);
      this.version++;
      this.sharedStamp++;
    }
    return gone;
  }
  // The MAP_SHARED mappings (kept while the list doesn't change).
  // (rebuilt only when one of them changed, or the list was replaced: on
  // every mapping change, it filtered a big game's ~18k mappings before its next
  // syscall, ~12% of the kernel's time in the menu)
  sharedVmas() {
    if (this.sharedVer !== this.sharedStamp || this.sharedOf !== this.vmas) {
      this.fileCache = this.vmas.filter((v) => v.shared || v.sharedPriv);
      this.sharedCache = this.fileCache.filter((v) => v.shared);
      this.viewsOf = new Map(); // (file -> how many mappings it has here)
      for (const v of this.fileCache) { const sf = v.shared || v.sharedPriv; this.viewsOf.set(sf, (this.viewsOf.get(sf) || 0) + 1); }
      this.sharedVer = this.sharedStamp;
      this.sharedOf = this.vmas;
    }
    return this.sharedCache;
  }
  // Is v the only mapping of its file? Then nobody has to hear of its changes
  // yet (Kernel.settle: when there's someone).
  aloneIn(v) {
    this.sharedVmas();
    return v.shared.mms.size < 2 && this.viewsOf.get(v.shared) === 1;
  }
  // The mappings of shared files, MAP_SHARED or private (pushShared)
  fileVmas() {
    this.sharedVmas();
    return this.fileCache;
  }
  // Index of the first dirty interval that ends at or after a.
  dirtyAt(a) {
    const d = this.dirty;
    let lo = 0, hi = d.length;
    while (lo < hi) {
      const m = (lo + hi) >> 1;
      if (d[m][1] < a) lo = m + 1;
      else hi = m;
    }
    return lo;
  }
  // [start, end)'s dirty parts must read as zero once accessible again (see stale).
  deferZero(start, end) {
    const d = this.dirty;
    for (let i = this.dirtyAt(start); i < d.length && d[i][0] < end; i++) {
      const a = Math.max(d[i][0], start), b = Math.min(d[i][1], end);
      if (a < b) this.addStale(a, b);
    }
  }
  // Index of the first stale interval that ends after a (at or after a, with touching).
  // (binary: Wine's decommits leave thousands, and every mmap and mprotect looked)
  staleAt(a, touching) {
    const st = this.stale;
    let lo = 0, hi = st.length;
    while (lo < hi) {
      const m = (lo + hi) >> 1;
      if (touching ? st[m][1] < a : st[m][1] <= a) lo = m + 1;
      else hi = m;
    }
    return lo;
  }
  addStale(start, end) {
    const st = this.stale;
    const i = this.staleAt(start, true);
    let j = i, s = start, e = end, removed = 0;
    for (; j < st.length && st[j][0] <= end; j++) { s = Math.min(s, st[j][0]); e = Math.max(e, st[j][1]); removed += st[j][1] - st[j][0]; }
    st.splice(i, j - i, [s, e]);
    this.staleBytes += (e - s) - removed;
  }
  // Zeroes the stale parts of [start, end) (it's becoming accessible).
  zeroStale(start, end) {
    const st = this.stale;
    if (!st.length) return;
    const parts = [];
    for (let i = this.staleAt(start); i < st.length && st[i][0] < end; i++) parts.push([Math.max(st[i][0], start), Math.min(st[i][1], end)]);
    for (const [a, b] of parts) this.zero(a, b);
  }
  dropStale(start, end) {
    const st = this.stale;
    if (!st.length) return;
    const i = this.staleAt(start), repl = [];
    let j = i;
    for (; j < st.length && st[j][0] < end; j++) {
      const [a, b] = st[j];
      this.staleBytes -= Math.min(b, end) - Math.max(a, start);
      if (a < start) repl.push([a, start]);
      if (b > end) repl.push([end, b]);
    }
    if (j > i) st.splice(i, j - i, ...repl);
  }
  // Zeroes whatever in [start, end) may be nonzero, and marks it clean.
  zero(start, end) {
    if (start >= PAGED_BASE) return; // (paged memory: the pager's)
    this.dropStale(start, end);
    const d = this.dirty, i = this.dirtyAt(start);
    let j = i, u8 = null;
    const repl = [];
    for (; j < d.length && d[j][0] < end; j++) {
      const [a, b] = d[j];
      if (b <= start) { repl.push(d[j]); continue; }
      zeroPages(u8 || (u8 = this.u8), Math.max(a, start), Math.min(b, end), this.mem);
      this.dirtyBytes -= Math.min(b, end) - Math.max(a, start);
      if (a < start) repl.push([a, start]);
      if (b > end) repl.push([end, b]);
    }
    if (j > i) d.splice(i, j - i, ...repl);
  }
  markDirty(start, end) {
    if (start >= PAGED_BASE) return; // (paged memory: the pager's)
    const d = this.dirty, i = this.dirtyAt(start);
    let j = i, s = start, e = end, removed = 0;
    for (; j < d.length && d[j][0] <= end; j++) {
      s = Math.min(s, d[j][0]);
      e = Math.max(e, d[j][1]);
      removed += d[j][1] - d[j][0];
    }
    d.splice(i, j - i, [s, e]);
    this.dirtyBytes += (e - s) - removed;
    // 64 KB chunks ever written (a wasm memory can't give pages back: these stay resident)
    const t = this.mem.touched || (this.mem.touched = { map: new Uint8Array(65536), n: 0 });
    for (let c = start >>> 16, ce = (end - 1) >>> 16; c <= ce; c++) if (!t.map[c]) { t.map[c] = 1; t.n++; }
    // (and by iOS's 16 KB pages, as they count in the footprint)
    const p = this.mem.pages || (this.mem.pages = { map: new Uint8Array(262144), n: 0 });
    for (let c = start >>> 14, ce = (end - 1) >>> 14; c <= ce; c++) if (!p.map[c]) { p.map[c] = 1; p.n++; }
    if (this.dirtyBytes > this.peakDirty) this.peakDirty = this.dirtyBytes;
  }
  // A copy for fork: the same mappings and the bytes of every mapping that may be nonzero.
  clone(owner, newOwner) {
    const m = new Mm(this.maxPages, Math.ceil(this.mem.buffer.byteLength / WASM_PAGE));
    const mine = this.vmas.filter((v) => v.owner === owner || v.owner === GLOBAL);
    m.vmas = mine.map((v) => Object.assign({}, v, { owner: v.owner === GLOBAL ? GLOBAL : newOwner }));
    // (a reused memory: what the parent has mapped but never wrote must read as zero)
    for (const v of mine) m.zero(v.start, v.end);
    const src = this.u8, dst = m.u8;
    for (const [a, b] of this.dirty) {
      for (const v of mine) {
        const lo = Math.max(a, v.start), hi = Math.min(b, v.end);
        if (lo < hi) { dst.set(src.subarray(lo, hi), lo); m.markDirty(lo, hi); }
      }
    }
    return m;
  }
  // Nothing uses this address space any more: its memory goes back to the pool.
  retire() {
    if (this.mem) memoryPool.give(this.mem, this.dirty, this.maxPages);
    this.mem = this.viewed = this.u8all = this.dvall = this.u32all = this.i32all = null;
  }
}

// ---------------------------------------------------------------------------
// Open file descriptions.
let nextIno = 1n << 40n;
class File {
  constructor(kind) {
    this.kind = kind;
    this.refs = 0;
    this.flags = 0;
    this.pos = 0;
    this.ino = nextIno++;
  }
  read() { fail(E.INVAL); }
  write() { fail(E.INVAL); }
  pread() { fail(E.SPIPE); }
  pwrite() { fail(E.SPIPE); }
  seek() { fail(E.SPIPE); }
  stat() { return { mode: S_IF.CHR | 0o666, ino: this.ino, size: 0 }; }
  poll() { return 0x5; } // POLLIN | POLLOUT
  ioctl() { fail(E.NOTTY); }
  release() {}
  ref() { this.refs++; return this; }
  unref(k) { if (--this.refs === 0) this.release(k); }
}

const POLLIN = 1, POLLPRI = 2, POLLOUT = 4, POLLERR = 8, POLLHUP = 16, POLLNVAL = 32, POLLRDHUP = 0x2000;

// (host.echoLogs: what programs write to their log files, e.g. an Unreal
// game's Saved/Logs/*.log, goes to the kernel's log too: the page's files are
// gone once its process is)
const ECHO_LOG = /\/Saved\/Logs\/[^/]*\.log$/i;
function echoLog(k, path, buf) {
  if (!k.host.echoLogs || !ECHO_LOG.test(path)) return;
  const text = new TextDecoder().decode(buf.slice()).replace(/\0/g, '').replace(/\r/g, '');
  for (const line of text.split('\n')) if (line.trim()) k.log(`[guest log] ${line.slice(0, 300)}`);
}

// Zeroes [a, b) of guest memory, 16 KB page by page, writing only pages that
// hold something: a page that was mapped writable but never written is still
// the zero page, and a write would make it resident for good (wasm memory
// can't be given back): thread stacks and heap a program freed are mostly that.
// (On Darwin a read makes a page resident as much as a write: there's no
// shared zero page for anonymous memory. So this saves nothing for a page the
// guest never touched: zeroStats counts the bytes checked that were zero,
// which reading may have made resident, and those that held data.)
// (host.zeroScan: the page-by-page check; off, a plain fill: on Darwin the
// check saves no footprint, and its JS scan was half the kernel's time when a
// game maps and unmaps memory in a loop: a big game, ~250 mmaps a second)
const zeroStats = { zero: 0, data: 0 };
let zeroScan = true, wasmFill = null;
// (memory.fill through a one-function module importing the guest memory: a
// native memset in JSC and V8, where a TypedArray fill of shared memory isn't:
// V8's was 3x slower than the scan)
function fillerFor(mem) {
  if (wasmFill && wasmFill.mem === mem) return wasmFill.fill;
  try {
    const bytes = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
      1, 7, 1, 0x60, 3, 0x7f, 0x7f, 0x7f, 0, // type: (i32, i32, i32) -> ()
      2, 13, 1, 1, 0x65, 3, 0x6d, 0x65, 0x6d, 2, 3, 0, 0x80, 0x80, 0x04, // import e.mem: memory shared 0 .. 65536
      3, 2, 1, 0, 7, 8, 1, 4, 0x66, 0x69, 0x6c, 0x6c, 0, 0, // func; export "fill"
      10, 13, 1, 11, 0, 0x20, 0, 0x20, 1, 0x20, 2, 0xfc, 0x0b, 0, 0x0b]); // memory.fill
    const fill = new WebAssembly.Instance(new WebAssembly.Module(bytes), { e: { mem } }).exports.fill;
    wasmFill = { mem, fill };
    return fill;
  } catch (e) { wasmFill = { mem, fill: null }; return null; }
}
function zeroPages(u8, a, b, mem) {
  if (!zeroScan) {
    const f = mem && fillerFor(mem);
    if (f) f(a, 0, b - a);
    else u8.fill(0, a, b);
    zeroStats.data += b - a;
    return;
  }
  const P = 16384;
  const u32 = new Uint32Array(u8.buffer, u8.byteOffset, u8.byteLength >>> 2);
  for (let p = a; p < b;) {
    const e = Math.min(b, (Math.floor(p / P) + 1) * P);
    if ((p & 3) || (e & 3)) { u8.fill(0, p, e); p = e; continue; }
    let i = p >>> 2;
    const ie = e >>> 2;
    while (i < ie && u32[i] === 0) i++;
    if (i < ie) { u32.fill(0, i, ie); zeroStats.data += e - p; } else zeroStats.zero += e - p;
    p = e;
  }
}

class HostFile extends File {
  constructor(vfs, fd, path, flags, isDir) {
    super('file');
    this.vfs = vfs;
    this.fd = fd;
    this.path = path;
    this.flags = flags;
    this.isDir = isDir;
    this.dirents = null;
  }
  read(k, t, buf) {
    if (this.isDir) fail(E.ISDIR);
    if (k && k.sharedFiles.size) k.settleFile(this);
    const n = this.vfs.pread(this.fd, buf, this.pos);
    this.pos += n;
    return n;
  }
  write(k, t, buf) {
    if (this.isDir) fail(E.ISDIR);
    if (this.flags & O.APPEND) this.pos = Number(this.vfs.fstat(this.fd).size);
    const n = this.vfs.pwrite(this.fd, buf, this.pos);
    this.pos += n;
    echoLog(k, this.path, buf);
    return n;
  }
  pread(k, t, buf, off) {
    if (k && k.sharedFiles.size) k.settleFile(this);
    return this.vfs.pread(this.fd, buf, off);
  }
  pwrite(k, t, buf, off) { echoLog(k, this.path, buf); return this.vfs.pwrite(this.fd, buf, off); }
  seek(off, whence) {
    let p = whence === 0 ? off : whence === 1 ? this.pos + off : whence === 2 ? Number(this.vfs.fstat(this.fd).size) + off : -1;
    if (p < 0) fail(E.INVAL);
    this.pos = p;
    if (this.isDir && p === 0) this.dirents = null;
    return p;
  }
  stat() { return this.vfs.fstat(this.fd); }
  release() { this.vfs.close(this.fd); }
}

// Bytes produced once (synthetic /proc files).
class BufferFile extends File {
  constructor(bytes, mode) {
    super('buffer');
    this.bytes = bytes;
    this.mode = mode || (S_IF.REG | 0o444);
  }
  read(k, t, buf) {
    const n = Math.max(0, Math.min(buf.length, this.bytes.length - this.pos));
    buf.set(this.bytes.subarray(this.pos, this.pos + n));
    this.pos += n;
    return n;
  }
  pread(k, t, buf, off) {
    const n = Math.max(0, Math.min(buf.length, this.bytes.length - off));
    buf.set(this.bytes.subarray(off, off + n));
    return n;
  }
  seek(off, whence) {
    const p = whence === 0 ? off : whence === 1 ? this.pos + off : this.bytes.length + off;
    if (p < 0) fail(E.INVAL);
    return (this.pos = p);
  }
  stat() { return { mode: this.mode, ino: this.ino, size: this.bytes.length }; }
}

class DevFile extends File {
  constructor(name) { super('dev'); this.name = name; }
  read(k, t, buf) {
    if (this.name === 'null') return 0;
    if (this.name === 'zero') { buf.fill(0); return buf.length; }
    crypto.getRandomValues(buf.length > 65536 ? buf.subarray(0, 65536) : buf);
    return Math.min(buf.length, 65536);
  }
  write(k, t, buf) { return buf.length; }
  pread(k, t, buf) { return this.read(k, t, buf); }
  pwrite(k, t, buf) { return buf.length; }
  seek() { return 0; }
  stat() { return { mode: S_IF.CHR | 0o666, ino: this.ino, rdev: this.name === 'null' ? 0x103 : 0x105 }; }
}

// The host console.
class ConsoleFile extends File {
  constructor(fd) { super('console'); this.fd = fd; }
  read() { return 0; }
  write(k, t, buf) { k.host.write(this.fd, buf.slice()); return buf.length; }
  ioctl(k, t, req, arg) {
    if (req === 0x5413) { // TIOCGWINSZ
      const dv = t.proc.mm.dv;
      dv.setUint16(arg, 50, true); dv.setUint16(arg + 2, 160, true); dv.setUint32(arg + 4, 0, true);
      return 0;
    }
    if (req === 0x5401) { // TCGETS: a terminal
      t.proc.mm.u8.fill(0, arg, arg + 60);
      return 0;
    }
    fail(E.NOTTY);
  }
  stat() { return { mode: S_IF.CHR | 0o620, ino: this.ino, rdev: 0x8800 }; }
}

class Pipe {
  constructor() {
    this.chunks = [];
    this.size = 0;
    this.readers = 0;
    this.writers = 0;
    this.rq = new WaitQueue(); // readers waiting for data
    this.wq = new WaitQueue(); // writers waiting for room
    this.capacity = 65536;
  }
  take(buf) {
    let n = 0;
    while (n < buf.length && this.chunks.length) {
      const c = this.chunks[0], m = Math.min(c.length, buf.length - n);
      buf.set(c.subarray(0, m), n);
      n += m;
      if (m === c.length) this.chunks.shift();
      else this.chunks[0] = c.subarray(m);
    }
    this.size -= n;
    return n;
  }
}

class PipeEnd extends File {
  constructor(pipe, write) {
    super('pipe');
    this.pipe = pipe;
    this.isWrite = write;
    if (write) pipe.writers++;
    else pipe.readers++;
    this.flags = write ? O.WRONLY : 0;
  }
  read(k, t, buf) {
    const p = this.pipe;
    if (this.isWrite) fail(E.BADF);
    if (p.size === 0) {
      if (p.writers === 0) return 0;
      if (this.flags & O.NONBLOCK) fail(E.AGAIN);
      p.rq.add(t);
      return BLOCK;
    }
    const n = p.take(buf);
    p.wq.wake(k);
    k.pollChanged();
    return n;
  }
  write(k, t, buf) {
    const p = this.pipe;
    if (!this.isWrite) fail(E.BADF);
    if (p.readers === 0) { k.signalThread(t, SIG.PIPE); fail(E.PIPE); }
    const room = p.capacity - p.size;
    if (room <= 0 || (buf.length <= 4096 && room < buf.length)) {
      if (this.flags & O.NONBLOCK) fail(E.AGAIN);
      p.wq.add(t);
      return BLOCK;
    }
    const n = Math.min(room, buf.length);
    p.chunks.push(buf.slice(0, n));
    p.size += n;
    p.rq.wake(k);
    k.pollChanged();
    return n;
  }
  poll() {
    const p = this.pipe;
    if (this.isWrite) return (p.readers === 0 ? POLLERR : 0) | (p.size < p.capacity ? POLLOUT : 0);
    return (p.size ? POLLIN : 0) | (p.writers === 0 ? POLLHUP : 0);
  }
  ioctl(k, t, req, arg) {
    if (req === 0x541B) { t.proc.mm.dv.setInt32(arg, this.pipe.size, true); return 0; } // FIONREAD
    fail(E.NOTTY);
  }
  stat() { return { mode: S_IF.FIFO | 0o600, ino: this.ino, size: 0 }; }
  release(k) {
    const p = this.pipe;
    if (this.isWrite) p.writers--;
    else p.readers--;
    p.rq.wake(k);
    p.wq.wake(k);
    k.pollChanged();
  }
}

// AF_UNIX stream and datagram sockets (Wine's server connection and fd passing).
class UnixSocket extends File {
  constructor(type) {
    super('socket');
    this.type = type & 0xf; // 1 stream, 2 dgram, 5 seqpacket
    this.flags = type & O.NONBLOCK;
    this.peer = null;
    this.queue = []; // {data: Uint8Array, files: File[]}
    this.queued = 0;
    this.rq = new WaitQueue();
    this.wq = new WaitQueue();
    this.listening = false;
    this.backlog = [];
    this.acceptQ = new WaitQueue();
    this.path = null;
    this.shutRd = false;
    this.shutWr = false;
    this.peerGone = false;
  }
  poll() {
    let m = 0;
    if (this.listening) return this.backlog.length ? POLLIN : 0;
    if (this.queue.length || this.peerGone || this.shutRd) m |= POLLIN;
    if (this.peerGone) m |= POLLHUP | POLLRDHUP;
    if (this.peer && !this.peerGone && this.peer.queued < 256 * 1024) m |= POLLOUT;
    return m;
  }
  // Sends data (and files) to the peer.
  send(k, t, data, files) {
    if (!this.peer || this.peerGone) {
      if (this.type === 1 || this.type === 5) { if (this.peerGone) { k.signalThread(t, SIG.PIPE); fail(E.PIPE); } fail(E.NOTCONN); }
      fail(E.DESTADDRREQ);
    }
    const p = this.peer;
    if (p.queued > 256 * 1024) {
      if (this.flags & O.NONBLOCK) fail(E.AGAIN);
      p.wq.add(t);
      return BLOCK;
    }
    for (const f of files) f.ref();
    p.queue.push({ data: data.slice(), files });
    p.queued += data.length;
    p.rq.wake(k);
    k.pollChanged();
    return data.length;
  }
  // -> {n, files} or BLOCK; fills buf.
  recv(k, t, buf, peek, nonblock) {
    if (!this.queue.length) {
      if (this.peerGone || this.shutRd) return { n: 0, files: [] };
      if ((this.flags & O.NONBLOCK) || nonblock) fail(E.AGAIN);
      this.rq.add(t);
      return BLOCK;
    }
    let n = 0;
    const files = [];
    if (this.type === 1) {
      // stream: fill from several messages, but files only come with the first
      while (n < buf.length && this.queue.length) {
        const m = this.queue[0];
        if (n > 0 && m.files.length) break;
        const c = Math.min(m.data.length, buf.length - n);
        buf.set(m.data.subarray(0, c), n);
        n += c;
        if (m.files.length) { files.push(...m.files); if (!peek) m.files = []; }
        if (peek) break;
        if (c === m.data.length) this.queue.shift();
        else m.data = m.data.subarray(c);
        this.queued -= c;
      }
    } else {
      const m = peek ? this.queue[0] : this.queue.shift();
      n = Math.min(m.data.length, buf.length);
      buf.set(m.data.subarray(0, n));
      files.push(...m.files);
      if (!peek) this.queued -= m.data.length;
    }
    if (this.peer) this.peer.wq.wake(k);
    this.wq.wake(k);
    k.pollChanged();
    return { n, files, peeked: peek };
  }
  read(k, t, buf) {
    const r = this.recv(k, t, buf, false, false);
    if (r === BLOCK) return BLOCK;
    for (const f of r.files) f.unref(k); // plain read drops passed files
    return r.n;
  }
  write(k, t, buf) { return this.send(k, t, buf, []); }
  stat() { return { mode: S_IF.SOCK | 0o777, ino: this.ino, size: 0 }; }
  release(k) {
    if (this.peer) {
      this.peer.peerGone = true;
      this.peer.rq.wake(k);
      this.peer.wq.wake(k);
      this.peer.peer = null;
    }
    for (const m of this.queue) for (const f of m.files) f.unref(k);
    this.queue = [];
    if (this.path && k.unixNames.get(this.path) === this) k.unixNames.delete(this.path);
    for (const s of this.backlog) s.unref(k);
    k.pollChanged();
  }
}

class EventFd extends File {
  constructor(v, flags) {
    super('eventfd');
    this.value = BigInt(v);
    this.semaphore = !!(flags & 1);
    this.flags = flags & O.NONBLOCK;
    this.q = new WaitQueue();
  }
  read(k, t, buf) {
    if (buf.length < 8) fail(E.INVAL);
    if (this.value === 0n) {
      if (this.flags & O.NONBLOCK) fail(E.AGAIN);
      this.q.add(t);
      return BLOCK;
    }
    const v = this.semaphore ? 1n : this.value;
    this.value -= v;
    new DataView(buf.buffer, buf.byteOffset, 8).setBigUint64(0, v, true);
    this.q.wake(k);
    k.pollChanged();
    return 8;
  }
  write(k, t, buf) {
    if (buf.length < 8) fail(E.INVAL);
    this.value += new DataView(buf.buffer, buf.byteOffset, 8).getBigUint64(0, true);
    this.q.wake(k);
    k.pollChanged();
    return 8;
  }
  poll() { return (this.value > 0n ? POLLIN : 0) | POLLOUT; }
}

class EpollFile extends File {
  constructor() {
    super('epoll');
    this.watch = new Map(); // fd -> {file, events, data}
  }
}

// ---------------------------------------------------------------------------
class Thread {
  constructor(proc, tid, slot, tb) {
    this.proc = proc;
    this.tid = tid;
    this.slot = slot;
    this.tb = tb;
    this.sigmask = 0n;
    this.pending = 0n;
    this.clearTid = 0;
    this.retry = null;      // a parked syscall: () -> result | BLOCK
    this.waitingOn = new Set();
    this.timer = null;
    this.dead = false;
    this.inSyscall = false;
    this.robustList = 0;
    this.altstack = null;
  }
  // The signal mask and the pending set live in the kernel's sigSab (u64s at
  // slot * 2 and + 1) while the thread lives: its worker changes its own mask
  // (thread_core.js rt_sigprocmask, no round trip: Wine does it around every
  // server call, 0.4 ms each through the kernel, 8% of a big game's main thread),
  // and each side sees the other's. (Stored, then the other read: a signal
  // and an unblock that cross are seen by one side or the other.)
  sigs() { return !this.dead && this.proc && this.proc.k && this.proc.k.sig64 ? this.proc.k.sig64 : null; }
  get sigmask() { const s = this.sigs(); return s ? Atomics.load(s, this.slot * 2) : this._mask; }
  set sigmask(v) { this._mask = v; const s = this.sigs(); if (s) Atomics.store(s, this.slot * 2, v); }
  get pending() { const s = this.sigs(); return s ? Atomics.load(s, this.slot * 2 + 1) : this._pending; }
  set pending(v) { this._pending = v; const s = this.sigs(); if (s) Atomics.store(s, this.slot * 2 + 1, v); }
}

const ntHooks = { FdMap: Map, shared: null }; // (ntsync.js's: Windows' synchronization objects, which the threads share)
class Process {
  constructor(k, pid, ppid) {
    this.k = k;
    this.pid = pid;
    this.ppid = ppid;
    this.pgid = pid;
    this.sid = pid;
    this.mm = null;
    this.space = 0;
    this.fds = new ntHooks.FdMap(); // fd -> {file, cloexec}
    this.cwd = '/';
    this.umask = 0o22;
    this.actions = new Array(65).fill(null).map(() => ({ handler: 0n, flags: 0n, restorer: 0n, mask: 0n }));
    this.threads = new Map();
    this.children = new Set();
    this.zombie = false;
    this.exitStatus = 0;
    this.childWait = new WaitQueue();
    this.exe = '';
    this.argv = [];
    this.vforkParent = null; // the thread waiting for this vfork child to exec or exit
    this.rlimits = new Map();
  }
  allocFd(file, min, cloexec) {
    let fd = min || 0;
    while (this.fds.has(fd)) fd++;
    if (fd >= 65536) fail(E.MFILE);
    this.fds.set(fd, { file: file.ref(), cloexec: !!cloexec });
    return fd;
  }
  file(fd) {
    const e = this.fds.get(fd);
    if (!e) fail(E.BADF);
    return e.file;
  }
  closeFd(fd) {
    const e = this.fds.get(fd);
    if (!e) fail(E.BADF);
    this.fds.delete(fd);
    this.k.releaseLocks(this, e.file);
    e.file.unref(this.k);
  }
}

// ---------------------------------------------------------------------------
class Kernel {
  constructor(host, cfg) {
    this.host = host;
    if (host.paged) pagedOn = true;
    this.cfg = cfg;               // the translator's /xlat/config
    zeroScan = this.host.zeroScan ?? (typeof process !== 'undefined' && !!process.env && process.env.FEXWASM_ZEROSCAN === '1'); // (see zeroPages)
    if (cfg && cfg.tlbAddr) configureTLB(cfg.tlbAddr, cfg.tlbBits || 10); // (the threads' TLBs: pager.js)
    if (cfg) configureDirect(cfg.directTable || 0); // (or the one table instead)
    this.vfs = host.vfs;
    this.ksab = new SharedArrayBuffer(KSAB_SIZE);
    this.k32 = new Int32Array(this.ksab);
    this.k64 = new BigInt64Array(this.ksab);
    this.sigSab = new SharedArrayBuffer(MAX_SLOTS * 16); // (each slot's signal mask and pending set: Thread)
    this.sig64 = new BigUint64Array(this.sigSab);
    this.procs = new Map();
    this.threads = new Map();     // tid -> Thread
    this.slots = new Array(MAX_SLOTS).fill(null);
    this.nextPid = 100;
    this.nextSpace = 1;
    this.runnable = [];
    this.timers = [];             // {at, fn}
    this.unixNames = new Map();   // bound AF_UNIX path -> listening socket
    this.locks = new Map();       // "dev:ino" -> [{proc, start, end, type}]
    this.lockQ = new WaitQueue();
    this.pollQ = new WaitQueue(); // threads in poll/epoll/select
    this.pollDirty = false;
    this.t0 = performance.now();
    this.stats = { syscalls: 0, byNr: new Map(), msByNr: new Map(), syncMs: 0, handlerMs: 0, idleMs: 0 };
    this.trace = !!host.trace;
    this.initProc = null;
    this.spaceUsers = new Map();
    this.sharedFiles = new Map();
    // Input for the guest's display driver (syscalls.js, fexwasm display):
    // the host writes {type, x, y, flags, data} events (i32) into a ring
    // (i32 0: written, 1: read, then INPUT_RING entries) and rings the
    // doorbell; while any wait, the drivers' eventfds are readable.
    this.inputSab = new SharedArrayBuffer(8 + INPUT_RING * 20);
    this.input32 = new Int32Array(this.inputSab);
    this.inputFds = new Set();
    this.padSab = new SharedArrayBuffer(4 * 32); // (controllers: syscalls.js pad)
    this.pad32 = new Int32Array(this.padSab);
    this.displayWindows = new Map(); // hwnd -> {frame (the last message), surface {bits, sw, sh, stride}}
  }
  // New input in the ring: the display drivers' eventfds become readable.
  checkInput() {
    if (this.host.traceInput) {
      const w = Atomics.load(this.input32, 0);
      if (w !== this.inputSeen) {
        this.inputSeen = w;
        this.log(`[input] event ${w} (read ${Atomics.load(this.input32, 1)}): ${this.inputFds.size} fds ${[...this.inputFds].map((f) => `refs ${f.refs} value ${f.value}`).join(', ')}`);
      }
    }
    if (!this.inputFds.size || Atomics.load(this.input32, 0) === Atomics.load(this.input32, 1)) return;
    for (const f of this.inputFds) {
      if (f.refs <= 0) { if (this.host.traceInput) this.log('[input] fd dropped: no references'); this.inputFds.delete(f); continue; }
      if (f.value === 0n) { f.value = 1n; f.q.wake(this); this.pollChanged(); }
    }
  }

  // (host.kernGc = seconds: an untouched 128 MB buffer that often, so this
  // worker's GC runs at all: the guest memories it holds count as its heap,
  // and its garbage otherwise piled up past what the engine allows; from the
  // run loop, which never lets a timer run)
  // host.kernGc: every that many seconds this worker's engine collects. Its
  // own trigger never fires (each view of the guest memory counts 4 GB as heap,
  // so the budget is 10+ GB: research VM, this worker held 300 MB of dead
  // blocks), and nothing allocated here reaches it. Making a wasm memory does:
  // JSC starts a full collection in the VM that makes one when wasm memory is
  // tight, 1.5 x its RAM size in use (on iOS the RAM size is WebContent's
  // limit, ~2 GB; the guest memory is 4 GB) or half its fast memories taken
  // (JSC Wasm::Memory::tryCreate, BufferMemoryManager). host.gcPin: that many
  // memories kept (a big-RAM test machine: 2 + the guest's = half of 8).
  gcNudge() {
    const t = this.now();
    if (t < (this.gcNudgeAt || 0)) return;
    this.gcNudgeAt = t + 1000 * this.host.kernGc;
    try {
      if (!this.gcPinned) { this.gcPinned = []; for (let i = 0; i < (this.host.gcPin || 0); i++) this.gcPinned.push(new WebAssembly.Memory({ initial: 1, maximum: 1 })); }
      new WebAssembly.Memory({ initial: 1, maximum: 1 });
      this.gcNudges = (this.gcNudges || 0) + 1;
    } catch (e) { /* (address space: next time) */ }
  }
  // Every second, the units all threads hold (slot word 18, from each thread's
  // syscalls) in k32[8]: threads evict harder above their budget (thread_core.js unitBudget).
  unitPressure() {
    const t = this.now();
    if (t < (this.unitsAt || 0)) return;
    this.unitsAt = t + 1000;
    let n = 0;
    for (const th of this.threads.values()) if (!th.dead && th.slot !== undefined) n += Atomics.load(this.k32, ((SLOT_BASE + th.slot * SLOT_SIZE) >> 2) + 18);
    Atomics.store(this.k32, 8, n);
  }
  now() { return performance.now(); }
  log(m) { this.host.log(m); }
  // How the translator may treat code mapped from this file (see
  // fexwasm_map_code_abi), bits: 1, compiled code that keeps the Win64
  // calling convention, for the files named in host.win64 (basenames, comma
  // separated: a game's own code, DXMT's; not packed or hand-written code,
  // which may pass flags or registers across calls: CODEX's UPX stub). 2,
  // x86 memory ordering kept (the translator's tsosel), for the files in
  // host.tsoMods: code that hands data to other threads through plain loads
  // and stores (DXMT's command chunks: a weakly ordered CPU let its encoder
  // read a slot's old chunk, build/test/mp.c).
  abiFor(name) {
    if (!name || (!this.host.win64 && !this.host.tsoMods)) return 0;
    const names = (list) => new Set((list || '').toLowerCase().split(',').map((x) => x.trim()).filter(Boolean));
    if (!this.win64Names) this.win64Names = names(this.host.win64);
    if (!this.tsoNames) this.tsoNames = names(this.host.tsoMods);
    const base = name.split('/').pop().toLowerCase();
    return (this.win64Names.has(base) ? 1 : 0) | (this.tsoNames.has(base) ? 2 : 0);
  }
  abiAt(mm, addr) {
    const v = mm.vmas.find((x) => addr >= x.start && addr < x.end);
    return v ? this.abiOf(mm, v) : 0;
  }
  // A program whose sections aren't page-aligned in its file is read into
  // memory, not mapped (Wine, for most games' own files): what was read from a
  // .exe or .dll, and where, so that its code still has a name.
  readName(mm, start, n, path) {
    if (n < 4096 || !/\.(exe|dll)$/i.test(path || '')) return;
    mm.readNames = (mm.readNames || []).filter((r) => r.end <= start || r.start >= start + n);
    mm.readNames.push({ start, end: start + n, path });
  }
  abiOf(mm, v) {
    if (v.name || !mm.readNames) return this.abiFor(v.name);
    const r = mm.readNames.find((x) => v.start < x.end && v.end > x.start);
    return r ? this.abiFor(r.path) : 0;
  }
  // (host.traceMaps: every executable file mapping, to put names on a profile's addresses)
  traceMaps() { Mm.traceExec = (v) => this.log(`[mm] ${v.start.toString(16)}-${v.end.toString(16)} ${v.name}`); }
  // (after a restore: the executable mappings already there, which no mmap will log)
  logExecMaps() {
    const seen = new Set();
    for (const p of this.procs.values()) {
      const mm = p.mm;
      if (!mm || seen.has(mm)) continue;
      seen.add(mm);
      for (const v of mm.vmas) if ((v.prot & 4) && v.name) this.log(`[mm] ${v.start.toString(16)}-${v.end.toString(16)} ${v.name}`);
    }
  }

  // --- scheduling ------------------------------------------------------------
  makeRunnable(t) {
    if (t.retry && !t.queued) {
      t.queued = true;
      this.runnable.push(t);
    }
  }
  pollChanged() { this.pollDirty = true; }
  addTimer(ms, fn) {
    const tm = { at: this.now() + ms, fn, dead: false };
    this.timers.push(tm);
    return tm;
  }

  // The kernel loop: runs until the first process exits and nothing is left.
  // host.memLog: every that many seconds, log how much guest memory is in use
  // (from run(): a booted system's and a restored one's)
  startMemLog() {
    if (this.host.memLog && !this.memLogOn) {
      this.memLogOn = true;
      const tick = () => {
        let procs = 0, threads = 0;
        for (const p of this.procs.values()) if (!p.zombie) { procs++; threads += p.threads.size; }
        this.log(`[mem] ${((performance.now() - this.t0) / 1000).toFixed(0)}s guest ${this.memInfo()}; ${procs} processes, ${threads} threads`);
        if (this.busyBy && this.busyBy.size) { // (this worker's time in syscalls since the last report, the top ones)
          const span = performance.now() - this.busyFrom;
          let ms = 0, n = 0;
          for (const [, [c, d]] of this.busyBy) { n += c; ms += d; }
          const top = [...this.busyBy].sort((x, y) => y[1][1] - x[1][1]).slice(0, 6).map(([nr, [c, d]]) => `${nr}:${c}/${d.toFixed(0)}ms`).join(' ');
          this.log(`[mem]   kernel busy ${(100 * ms / span).toFixed(0)}%: ${n} calls ${ms.toFixed(0)} ms in ${(span / 1000).toFixed(0)} s (${top}); units held ${Atomics.load(this.k32, 8)}`);
          this.busyBy.clear();
          this.busyFrom = performance.now();
        }
        if (this.kstep && this.kstep.size) { // (the mapping calls' steps: syscalls.js stepper)
          const mm = this.sharedMm || this.lastSharedMm;
          const top = [...this.kstep].sort((x, y) => y[1][1] - x[1][1]).slice(0, 12).map(([k, [c, d]]) => `${k} ${c}/${d.toFixed(0)}ms`).join(', ');
          const sync = this.stats.syncMs - (this.syncMs0 || 0);
          this.syncMs0 = this.stats.syncMs;
          this.log(`[mem]   mapping calls in 20 s: ${top}; shared-memory sync before syscalls ${sync.toFixed(0)} ms; ${mm ? `${mm.vmas.length} mappings, ${mm.stale.length} stale and ${mm.dirty.length} dirty intervals` : ''}`);
          this.kstep.clear();
        }
        if (this.mapSites && this.mapSites.size) {
          const top = [...this.mapSites].sort((x, y) => y[1] - x[1]).slice(0, 10);
          this.log(`[mem]   mapping call sites in 20 s (1 in 4):\n${top.map(([k, c]) => `        ${c}x ${k}`).join('\n')}`);
          this.mapSites.clear();
        }
        if (this.dirtyBy && this.dirtyBy.size) {
          const top = [...this.dirtyBy].sort((x, y) => Math.abs(y[1][1]) - Math.abs(x[1][1])).slice(0, 8).map(([k, [c, b]]) => `pid ${k.replace(':', ' nr ')} ${(b / 1048576).toFixed(1)} MB in ${c}`).join(', ');
          this.log(`[mem]   flat memory growth by syscall in 20 s: ${top}`);
          this.dirtyBy.clear();
        }
        if (this.mapStats && this.mapStats.n) {
          const st = this.mapStats, top = [...st.bySize].sort((x, y) => y[1] - x[1]).slice(0, 8).map(([l, c]) => `${l >= 1048576 ? (l / 1048576).toFixed(1) + 'M' : (l >> 10) + 'K'}x${c}`).join(' ');
          this.log(`[mem]   anonymous mmaps: ${st.n} in 20 s, ${st.reuse} (${(100 * st.reuse / st.n).toFixed(0)}%) of a size unmapped in the last second; sizes ${top}`);
          st.n = st.reuse = 0;
          st.bySize.clear();
        }
        // (unit instances the threads hold, each its own: slot word 18)
        let inst = 0, ev = 0, nudges = 0;
        for (const q of this.procs.values()) for (const t of q.threads.values()) {
          const sb = (SLOT_BASE + t.slot * SLOT_SIZE) >> 2;
          inst += this.k32[sb + 18] || 0;
        }
        this.log(`[mem]   unit instances in threads: ${inst}`);
        // (file contents the kernel holds: the web VFS keeps a file it read whole)
        if (this.vfs && this.vfs.nodes) {
          let held = 0, n = 0, big = [];
          for (const [path, nd] of this.vfs.nodes) if (nd.data && nd.data.length) { held += nd.data.length; n++; if (nd.data.length > (1 << 20)) big.push(`${path.split('/').pop()} ${(nd.data.length / 1e6).toFixed(1)}`); }
          const f = this.vfs.fetched;
          this.log(`[mem]   files held ${(held / 1e6).toFixed(0)} MB in ${n} (${big.slice(0, 8).join(', ')}); fetched ${f.files} whole, ${f.ranges} ranges, ${(f.bytes / 1e6).toFixed(0)} MB`);
        }
        // (and by process: what each has mapped, anonymous or from which files;
        // PROT_NONE left out. The memory is shared: a mapping's owner says whose)
        const mm = this.sharedMm || this.lastSharedMm, by = new Map();
        if (mm) for (const v of mm.vmas) {
          if (!v.prot) continue;
          let e = by.get(v.owner);
          if (!e) by.set(v.owner, (e = { anon: 0, high: 0, files: new Map(), big: [] }));
          const n = v.end - v.start, path = (v.file && v.file.path) || v.name, f = path ? String(path).split('/').pop() : null;
          if (f) e.files.set(f, (e.files.get(f) || 0) + n);
          else {
            e.anon += n;
            const cl = Math.min(7, Math.max(0, Math.ceil(Math.log2(n / 65536)))), h = e.sizes || (e.sizes = { flat: new Array(8).fill(0), high: new Array(8).fill(0) });
            if (v.prot) h[v.start >= PAGED_BASE ? 'high' : 'flat'][cl] += n;
            if (v.start >= PAGED_BASE) e.high += n;
            else if (n >= 1 << 20) e.big.push(n); // (the biggest flat ones: what fills the flat memory)
          }
        }
        for (const [owner, e] of by) {
          const p = [...this.procs.values()].find((q) => q.image === owner && !q.zombie);
          const who = p ? `pid ${p.pid} ${String((p.argv && (p.argv[1] || p.argv[0])) || '').split(/[\\/]/).pop().slice(0, 30)}` : owner === undefined ? 'global' : 'gone';
          const fileSum = [...e.files.values()].reduce((a, b) => a + b, 0);
          const top = [...e.files].sort((a, b) => b[1] - a[1]).slice(0, 5).map(([f, n]) => `${f} ${(n / 1e6).toFixed(0)}`).join(', ');
          const hi = e.high ? ` (${(e.high / 1e6).toFixed(0)} above 4 GB)` : '';
          const bigs = e.big.length > 3 ? `; flat anon of 1 MB+: ${e.big.length} mappings, ${(e.big.reduce((a, b) => a + b, 0) / 1e6).toFixed(0)} MB, biggest ${e.big.sort((a, b) => b - a).slice(0, 5).map((n) => (n / 1e6).toFixed(1)).join(' ')}` : '';
          if (e.anon > 200e6 && e.sizes) { // (the mappings by size, 64 KB to 8 MB and more, and the allocations so far)
            const L = ['64K', '128K', '256K', '512K', '1M', '2M', '4M', 'more'], mb = (x) => (x / 1048576).toFixed(0);
            this.log(`[mem]   ${who} mapped by size, flat/above 4 GB in MB: ${L.map((l, k) => `${l} ${mb(e.sizes.flat[k])}/${mb(e.sizes.high[k])}`).join(', ')}` +
              (p && p.wineAllocs ? `; allocated so far (n, MB) flat | above: ${p.wineAllocs.map((c, k) => `${64 * 2 ** k}K ${c[0]}, ${mb(c[1])} | ${c[2]}, ${mb(c[3])}`).join('; ')}` : ''));
          }
          this.log(`[mem]   ${who}: anon ${(e.anon / 1e6).toFixed(0)} MB${hi}, files ${(fileSum / 1e6).toFixed(0)} MB (${top})${bigs}`);
        }
        if (this.pager) this.log(`[mem]   ${this.pager.info()}`);
        // Threads' stacks (the mapping around RSP): how deep they have been,
        // from 64 bytes every 512 KB up from the bottom (whole scans make
        // untouched pages resident: darwin read faults). A stack used down to
        // its bottom may have overflowed: flat memory has no guard.
        {
          const deep = [];
          for (const t of this.threads.values()) {
            if (t.dead || !t.proc || !t.proc.mm || t.tb === undefined) continue;
            const mm = t.proc.mm, rsp = Number(this.cpu(t).get(4) & 0xffffffffn), i = mm.find(rsp);
            if (i < 0) continue;
            const v = mm.vmas[i], size = v.end - v.start;
            if (size < 1 << 20 || v.start >= PAGED_BASE) continue;
            const u32 = mm.u32;
            let low = rsp;
            for (let a = v.start + 0x1000; a < rsp; a += 0x8_0000) {
              let nz = false;
              for (let w = a >>> 2, e = w + 16; w < e; w++) if (u32[w]) { nz = true; break; }
              if (nz) { low = a; break; }
            }
            const used = v.end - low;
            if (used >= size - 0x8_1000) deep.push(`tid ${t.tid} ALL of ${(size / 1048576).toFixed(1)} MB`);
            else if (used >= 1 << 20) deep.push(`tid ${t.tid} ${(used / 1048576).toFixed(1)}/${(size / 1048576).toFixed(1)} MB`);
          }
          if (deep.length) this.log(`[mem]   stacks used 1 MB+ deep: ${deep.join(', ')}`);
        }
        if (!this.done) this.addTimer(this.host.memLog * 1000, tick);
      };
      this.addTimer(this.host.memLog * 1000, tick);
    }
  }

  // host.yieldMs: every that many ms the loop gives the worker's event loop a
  // turn (a MessageChannel hop), then goes on. JSC collects this worker's
  // garbage only from timers on that loop: its allocation trigger never fires
  // here, since each view of the guest memory counts its 4 GB as heap and puts
  // the budget at 10+ GB (research VM, desktop + notepad: this worker's heap
  // held 300 MB of dead 16 KB blocks, 403 MB allocated since its last
  // collection, the next one due after 9.6 GB). onError: for the slices after
  // a yield, which the caller's try doesn't cover.
  run(onError) {
    if (!this.runStarted) { this.runStarted = true; this.busyBy = new Map(); this.busyFrom = performance.now(); this.startMemLog(); }
    const k32 = this.k32, yieldMs = this.host.yieldMs || 0;
    const heapTick = globalThis.__heapProfTick || null; // (once: see thread_core.js)
    if (yieldMs && !this.resumeChan) {
      this.resumeChan = new MessageChannel();
      this.resumeChan.port1.onmessage = () => {
        try { this.run(onError); } catch (e) { if (onError) onError(e); else throw e; }
      };
      this.yieldAt = this.now();
    }
    for (;;) {
      const seen = Atomics.load(k32, 0);
      let did = ntHooks.shared ? ntHooks.shared().drain(this) : false;
      for (let i = 0; i < MAX_SLOTS; i++) {
        const t = this.slots[i];
        if (!t) continue;
        const base = (SLOT_BASE + i * SLOT_SIZE) >> 2;
        if (Atomics.load(k32, base) === S_REQ) {
          Atomics.store(k32, base, S_BUSY);
          // (this worker's own time per syscall: whether it is the bottleneck, the [mem] report)
          const r0 = performance.now(), nr = Number(this.k64[((SLOT_BASE + i * SLOT_SIZE) >> 3) + 1]);
          const mm0 = t.proc && t.proc.mm, d0 = mm0 ? mm0.dirtyBytes : 0;
          // (host.mapSites: who makes the mapping calls, 1 in 4 sampled: memLog)
          if (this.host.mapSites && mm0 && (nr === 9 || nr === 11 || nr === 10) && ((this.siteN = (this.siteN || 0) + 1) & 3) === 0) this.mapSite(t, nr);
          this.request(t);
          const dt = performance.now() - r0, e = this.busyBy.get(nr);
          if (e) { e[0]++; e[1] += dt; } else this.busyBy.set(nr, [1, dt]);
          // (flat memory's growth by the syscall that made it: what grows past pagedFlat, memLog)
          if (mm0 && mm0.dirtyBytes !== d0) {
            const g = this.dirtyBy || (this.dirtyBy = new Map()), k = `${t.proc.pid}:${nr}`, x = g.get(k) || [0, 0];
            x[0]++; x[1] += mm0.dirtyBytes - d0; g.set(k, x);
          }
          did = true;
        }
      }
      this.checkInput();
      if (this.net) this.netEvents(); // (net.js)
      this.unitPressure();
      if (heapTick) heapTick();
      if (this.host.kernGc) this.gcNudge();
      // parked syscalls whose wait may be over
      while (this.runnable.length || this.pollDirty) {
        if (this.pollDirty) {
          this.pollDirty = false;
          this.pollQ.wake(this);
        }
        const r = this.runnable;
        this.runnable = [];
        for (const t of r) {
          t.queued = false;
          if (t.retry && !t.dead) this.attempt(t, t.retry);
        }
        did = true;
      }
      // timers
      const now = this.now();
      let next = Infinity;
      if (this.timers.length) {
        const due = [];
        this.timers = this.timers.filter((tm) => {
          if (tm.dead) return false;
          if (tm.at <= now) { due.push(tm); return false; }
          next = Math.min(next, tm.at);
          return true;
        });
        for (const tm of due) tm.fn();
        if (due.length) continue;
      }
      if (this.done) return this.exitCode;
      if (yieldMs && now - this.yieldAt >= yieldMs) {
        this.yieldAt = now;
        this.stats.yields = (this.stats.yields || 0) + 1;
        this.resumeChan.port2.postMessage(0);
        return undefined;
      }
      if (this.dumpFlag && Atomics.exchange(this.dumpFlag, 0, 0)) this.dump();
      if (this.stopFlag && Atomics.exchange(this.stopFlag, 0, 0)) this.stopSession();
      if (did) { this.lastWork = now; continue; }
      const w0 = performance.now();
      // (host.spinMs: soon after work, watch for the next request instead of
      // sleeping: a thread's syscalls and the wineserver's come in bursts, and
      // waking a sleeping worker costs tens of microseconds on the phone)
      const spin = this.host.spinMs || 0;
      if (spin && w0 - (this.lastWork || 0) < 50 * spin) {
        const until = Math.min(w0 + spin, next);
        // (the clock once in 64 looks: reading it each time was most of the spin)
        for (let n = 1; Atomics.load(k32, 0) === seen; n++) { if (spinPause) spinPause(); if ((n & 63) === 0 && performance.now() >= until) break; }
        if (Atomics.load(k32, 0) !== seen) { this.stats.idleMs += performance.now() - w0; continue; }
      }
      Atomics.wait(k32, 0, seen, next === Infinity ? 1000 : Math.max(0, next - now));
      this.stats.idleMs += performance.now() - w0;
    }
  }

  // --- MAP_SHARED file mappings --------------------------------------------------
  // Processes have separate memories, so a shared mapping is a copy in each
  // mapper, kept coherent through the kernel: the canonical bytes live here
  // (and in the file); when a process that has shared mappings writable makes
  // a syscall, the pages it changed go to the file and to every other mapping.
  // (Wine: the wineserver writes KUSER_SHARED_DATA and the session memory;
  // clients map them read-only.)
  // (Linux also shows file changes to MAP_PRIVATE mappings in the pages the
  // process hasn't written, and Wine counts on it: it maps read-only views of
  // sections, the session memory included, MAP_PRIVATE. Private mappings of a
  // file that has shared ones get the updates while they are read-only.)
  sharedFile(file, lookupOnly) {
    if (!(file instanceof HostFile)) return null;
    const st = file.stat();
    const key = `${st.dev}:${st.ino}`;
    let sf = this.sharedFiles.get(key);
    if (!sf && lookupOnly) return null;
    if (!sf) {
      sf = { key, file: file.ref(), data: new Uint8Array(0), mms: new Set(), place: null, temp: Number(st.nlink) === 0 };
      this.sharedFiles.set(key, sf);
    }
    return sf;
  }
  // Canonical bytes [off, off + len) of sf, loaded from the file as needed.
  sharedBytes(sf, off, len) {
    if (sf.data.length < off + len) {
      const d = new Uint8Array(pageUp(off + len));
      d.set(sf.data);
      const tmp = new Uint8Array(d.length - sf.data.length);
      const n = sf.file.vfs.pread(sf.file.fd, tmp, sf.data.length);
      d.set(tmp.subarray(0, n), sf.data.length);
      sf.data = d;
    }
    return sf.data.subarray(off, off + len);
  }
  // A new shared mapping of sf at [start, start + len) (file offset off) in mm.
  mapShared(mm, sf, start, len, off) {
    if (this.host.traceShm) this.log(`[shm] map ${sf.key} off ${off.toString(16)} len ${len.toString(16)} at ${start.toString(16)}`);
    this.settle(sf);
    mm.u8.set(this.sharedBytes(sf, off, len), start);
    sf.mms.add(mm);
    mm.shared = true;
  }
  // Memory programs share, in one place (syscalls.js share_view): with one
  // address space for all, a view of a section can be the same memory in each
  // of them, as on Windows, instead of a copy for each that has to follow the
  // others. sf.place = { v, users }: the mapping, which is its owner's own
  // ({ shm: users }), and the images (processes) that have it.
  // -> the address of file offset off, or 0: map it as ever (a second view
  // in one process, another part of a big section, a file)
  shareView(proc, file, off, size, write, find) {
    const mm = proc.mm, st = file.stat();
    // (sections of the page file, whose file has no name. A view of one that has
    // may be anything, a library to look at: private, as ever)
    if (mm !== this.sharedMm || off % 0x1_0000 || Number(st.nlink) !== 0) return 0;
    const sf = this.sharedFile(file);
    if (!sf.place) {
      const all = pageUp(Number(st.size)), whole = all <= 32 << 20 && off + size <= all; // (all of a small one: later views are inside)
      const from = whole ? 0 : off, len = whole ? all : size, a = find(len);
      if (a <= 0) return 0;
      const owner = { image: 'shared memory', shm: new Set() };
      const v = { start: a, end: a + len, prot: PROT.READ, flags: MAP.SHARED, name: file.path || '', file: { path: file.path, offset: from }, shared: sf, owner };
      mm.zero(a, a + len);
      if (!sf.data.length && !sf.mms.size && file.vfs.blank && file.vfs.blank(file.fd)) { sf.mms.add(mm); mm.shared = true; } // (all zeros: no bytes to bring)
      else this.mapShared(mm, sf, a, len, from);
      mm.markDirty(a, a + len);
      mm.insert(v);
      sf.place = { v, users: owner.shm };
    }
    const { v, users } = sf.place;
    if (users.has(proc.image) || off < v.file.offset || off + size > v.file.offset + (v.end - v.start)) return 0;
    users.add(proc.image);
    if (write && !(v.prot & PROT.WRITE)) { v.prot |= PROT.WRITE; mm.version++; mm.sharedStamp++; }
    return v.start + (off - v.file.offset);
  }
  // A process lets go of the shared places in [lo, hi) (unmapped, or it's gone)
  leaveShared(mm, image, lo, hi) {
    if (!mm || !mm.shared) return;
    for (const v of mm.sharedVmas()) {
      if (!v.owner || !v.owner.shm || v.end <= lo || v.start >= hi || !v.owner.shm.delete(image) || v.owner.shm.size) continue;
      // (the last: what's in it goes to the file, if someone may still look there)
      const sf = v.shared, others = sf.file.refs > 1 || !sf.temp || !mm.aloneIn(v);
      if (others && v.prot & PROT.WRITE) this.compareShared(mm, v);
      mm.cut(v.start, v.end, v.owner);
      sf.place = null;
      if (!others) { this.sharedFiles.delete(sf.key); sf.file.unref(this); }
      else if (sf.temp) sf.data = new Uint8Array(0); // (the file has it all)
    }
  }
  // The file sf as its mappings have it: before there's another one, and
  // before someone reads the file (settleFile).
  settle(sf) {
    for (const mm of sf.mms) {
      for (const v of mm.sharedVmas()) if (v.shared === sf && v.prot & PROT.WRITE && mm.aloneIn(v)) this.compareShared(mm, v);
    }
  }
  settleFile(file) {
    if (file.sharedKey === undefined) { const st = file.stat(); file.sharedKey = `${st.dev}:${st.ino}`; }
    const sf = this.sharedFiles.get(file.sharedKey);
    if (sf) this.settle(sf);
  }
  // What mm changed in its shared mapping v, page by page, to everyone (pushShared).
  compareShared(mm, v) {
    const len = v.end - v.start, canon = this.sharedBytes(v.shared, v.file.offset, len);
    const mine = new Int32Array(mm.mem.buffer, v.start, len >> 2), theirs = new Int32Array(canon.buffer, canon.byteOffset, len >> 2);
    for (let pg = 0; pg < len; pg += PAGE) {
      let diff = false;
      for (let i = pg >> 2, e = (pg + PAGE) >> 2; i < e; i++) if (mine[i] !== theirs[i]) { diff = true; break; }
      if (diff) this.pushShared(mm, v, v.start + pg, PAGE, true);
    }
  }
  // Sends what mm changed in [a, a + n) (inside shared mapping v) to the
  // canonical bytes, the file and every other mapping of it: only the 32-bit
  // words that differ from the canonical bytes, so that two processes
  // writing different fields of one page don't undo each other's writes.
  pushShared(mm, v, a, n, toFile) {
    const sf = v.shared;
    const lo = a - (a % 4), hi = a + n + ((4 - ((a + n) % 4)) % 4); // (past 2 GB: no signed bit operations)
    const off = v.file.offset + (lo - v.start);
    const canon = this.sharedBytes(sf, off, hi - lo);
    const mine = new Int32Array(mm.mem.buffer, lo, (hi - lo) >> 2), theirs = new Int32Array(canon.buffer, canon.byteOffset, (hi - lo) >> 2);
    for (let i = 0; i < mine.length; i++) {
      if (mine[i] === theirs[i]) continue;
      let j = i + 1;
      while (j < mine.length && mine[j] !== theirs[j]) j++;
      const ra = lo + 4 * i, fo = off + 4 * i, bytes = mm.u8.slice(ra, lo + 4 * j);
      canon.set(bytes, 4 * i);
      if (toFile) sf.file.vfs.pwrite(sf.file.fd, bytes, fo);
      for (const om of sf.mms) {
        if (typeof process !== 'undefined' && process.env.FEXWASM_SYNCCHECK) {
          const want = om.vmas.filter((x) => x.shared || x.sharedPriv), got = om.fileVmas();
          if (want.length !== got.length || want.some((x, k) => x !== got[k])) console.error(`[synccheck] mismatch: ${want.length} mappings, cached ${got.length}`);
        }
        for (const w of om.fileVmas()) { // (not every mapping: ~18k in a big game, for each change the wineserver made, ~12% of the kernel's time)
          if ((w.shared !== sf && (w.sharedPriv !== sf || w.prot & PROT.WRITE)) || (om === mm && w === v)) continue;
          const l2 = Math.max(w.file.offset, fo), h2 = Math.min(w.file.offset + (w.end - w.start), fo + bytes.length);
          if (l2 < h2) om.u8.set(bytes.subarray(l2 - fo, h2 - fo), w.start + (l2 - w.file.offset));
        }
      }
      if (this.host.traceShm) this.log(`[shm] ${mm === this.initProc?.mm ? 'init' : 'pid'} wrote ${sf.key} off ${fo.toString(16)} (${bytes.length} bytes)`);
      i = j;
    }
  }
  // Before each of a process's syscalls: the others see what it wrote. A
  // mapping nobody else has isn't compared then, but every 2 s, and when it
  // goes or the process ends (all, a range): a program with a game store's client had
  // 22 MB of them, which took 95% of this worker's time.
  syncShared(proc, all) {
    const mm = proc.mm;
    if (!mm || !mm.shared) return;
    // A process that logs its writes (the wineserver, patched: see
    // shared_mark_dirty) needs only those copied; a full comparison now and
    // then catches anything unlogged.
    const log = proc.dirtyLog;
    if (log) {
      const dv = mm.dv, count = dv.getUint32(log.addr, true), overflow = dv.getUint32(log.addr + 4, true);
      const now = performance.now();
      dv.setUint32(log.addr, 0, true);
      dv.setUint32(log.addr + 4, 0, true);
      if (!overflow && now - (proc.lastFullSync || 0) < 2000) {
        for (let i = 0; i < Math.min(count, log.cap); i++) {
          const a = Number(dv.getBigUint64(log.addr + 8 + 16 * i, true) & 0xffffffffn), n = Number(dv.getBigUint64(log.addr + 16 + 16 * i, true));
          for (const v of mm.sharedVmas()) {
            if (v.owner !== proc.image || v.end <= a || v.start >= a + n) continue;
            const lo = Math.max(v.start, a), hi = Math.min(v.end, a + n);
            this.pushShared(mm, v, lo, hi - lo);
          }
        }
        return;
      }
      proc.lastFullSync = now;
    }
    let any = false, due = false;
    if (!all && proc.aloneSync !== undefined) {
      const now = performance.now();
      if (now - proc.aloneSync > 2000) { due = true; proc.aloneSync = now; }
    }
    for (const v of mm.sharedVmas()) {
      if (v.owner !== proc.image && !(v.owner && v.owner.shm && v.owner.shm.has(proc.image))) continue;
      any = true;
      if (!(v.prot & PROT.WRITE)) continue;
      // (all: a range, [lo, hi). A file without a name has no other readers)
      if (!(all && v.start < all[1] && v.end > all[0]) && !(due && !v.shared.temp) && mm.aloneIn(v)) {
        if (proc.aloneSync === undefined) proc.aloneSync = performance.now();
        continue;
      }
      const sf = v.shared, len = v.end - v.start;
      if (typeof process !== 'undefined' && process.env.FEXWASM_SYNCSTATS) { const g = this.syncStats || (this.syncStats = new Map()), k = `${(proc.argv[1] || proc.argv[0] || '').split('/').pop()} ${sf.key} ${len}`; g.set(k, (g.get(k) || 0) + 1); }
      this.compareShared(mm, v);
    }
    if (!any && mm !== this.sharedMm) mm.shared = false;
  }

  // How much guest memory there is: the shared memory's size, and the most
  // of it that has held data (the rest was never touched).
  memInfo() {
    const mm = this.sharedMm || this.lastSharedMm;
    if (!mm) return '';
    const touched = mm.mem && mm.mem.touched ? mm.mem.touched.n * 65536 : 0;
    // (host.memScan: how much of it holds data, 16 KB pages with a nonzero word. Off
    // by default: reading a page the guest never touched makes it resident, so
    // the scan made everything in use cost memory: see zeroPages)
    let nz = -1;
    if (this.host.memScan) {
      nz = 0;
      const u32 = mm.u32, seen = new Uint8Array(Math.ceil(u32.length / 4096));
      for (const [s, e] of mm.dirty) {
        for (let pg = Math.floor(s / 16384), pe = Math.min(seen.length, Math.ceil(e / 16384)); pg < pe; pg++) {
          if (seen[pg]) continue;
          seen[pg] = 1;
          for (let i = pg * 4096, end = i + 4096; i < end; i++) if (u32[i]) { nz++; break; }
        }
      }
    }
    return `${(mm.dirtyBytes / 1e6).toFixed(0)} MB in use (at most ${(mm.peakDirty / 1e6).toFixed(0)}), ${(touched / 1e6).toFixed(0)} MB mapped writable ever (${((mm.mem && mm.mem.pages ? mm.mem.pages.n : 0) * 16384 / 1e6).toFixed(0)} by 16 KB pages)` +
      (nz >= 0 ? `, ${(nz * 16384 / 1e6).toFixed(0)} MB holding data` : '') +
      `; zeroing read ${(zeroStats.zero / 1e6).toFixed(0)} MB of zero pages, cleared ${(zeroStats.data / 1e6).toFixed(0)} MB; ${(mm.staleBytes / 1e6).toFixed(0)} MB decommitted, not zeroed yet`;
  }
  // A mapping call's caller (host.mapSites): the module+offset of its syscall
  // and of the first code addresses on its stack, counted by that chain
  // (a big game's main thread spent 60% of its time in ~500 mmap/munmap a second)
  mapSite(t, nr) {
    const mm = t.proc.mm;
    if (mm.execVer !== mm.version) { mm.execList = mm.vmas.filter((v) => v.prot & 4 && v.name); mm.execVer = mm.version; mm.baseCache = new Map(); }
    const ex = mm.execList;
    const find = (a) => {
      let lo = 0, hi = ex.length - 1;
      while (lo <= hi) {
        const m = (lo + hi) >> 1;
        if (a < ex[m].start) hi = m - 1;
        else if (a >= ex[m].end) lo = m + 1;
        else return ex[m];
      }
      return null;
    };
    const name = (a) => {
      const v = find(a);
      if (!v) return null;
      let b = mm.baseCache.get(v);
      if (b === undefined) {
        b = v.start;
        for (const x of mm.vmas) if (x.name === v.name && x.owner === v.owner && x.start < b && v.start - x.start < 0x4000000) b = x.start;
        mm.baseCache.set(v, b);
      }
      return `${v.name.split('/').pop()}+${(a - b).toString(16)}`;
    };
    const cpu = this.cpu(t), rip = Number(cpu.rip() & 0xffffffffn), sp = Number(cpu.get(4));
    const out = [name(rip) || 'rip?'];
    if (sp < mm.limit - 0x800) {
      const dv = mm.dv;
      for (let o = 0; o < 0x800 && out.length < 6; o += 8) {
        const a = dv.getBigUint64(sp + o, true);
        if (a >> 32n) continue;
        const n = name(Number(a));
        if (n && n !== out[out.length - 1]) out.push(n);
      }
    } else out.push('(stack above 4 GB)');
    const key = `${nr === 9 ? 'mmap' : nr === 11 ? 'munmap' : 'mprotect'} ${out.join(' < ')}`;
    const m = this.mapSites || (this.mapSites = new Map());
    m.set(key, (m.get(key) || 0) + 1);
  }
  // Every process and thread, and the syscall each is parked in (debugging).
  // With trackrip, threads running guest code get their RIP sampled.
  dump() {
    const running = [];
    for (const p of this.procs.values()) for (const t of p.threads.values()) if (!t.retry && !t.inSyscall && p.mm) running.push(t);
    const hist = new Map();
    for (let i = 0; i < 400; i++) {
      for (const t of running) {
        const r = this.cpu(t).rip();
        const h = hist.get(t) || new Map();
        h.set(r, (h.get(r) || 0) + 1);
        hist.set(t, h);
      }
      const until = performance.now() + 2;
      while (performance.now() < until);
    }
    for (const p of this.procs.values()) {
      if (!p.mm) continue;
      const sh = p.mm.vmas.filter((v) => v.shared || v.sharedPriv).map((v) => `${v.start.toString(16)}-${v.end.toString(16)} prot ${v.prot} ${v.shared ? 'shared' : 'private'} ${(v.shared || v.sharedPriv).key}`);
      if (sh.length) this.log(`  pid ${p.pid} shared file mappings: ${sh.join('; ')}`);
    }
    for (const [t, h] of hist) {
      // replay the dispatcher's probe for the RIP it is stuck on
      const [rip] = [...h].sort((a, b) => b[1] - a[1])[0];
      const dv = t.proc.mm.dv, bits = this.cfg.dispatchBits, mask = (1 << bits) - 1, base = t.tb + this.cfg.dispatchBase;
      const r32 = Number(rip & 0xffffffffn);
      let hh = Math.imul(r32, 0x9E3779B1) >>> (32 - bits), steps = 0, found = 'none';
      for (; steps < (1 << bits); steps++, hh = (hh + 1) & mask) {
        const r = dv.getUint32(base + 64 * hh, true);
        if (r === r32) { found = `hit idx ${dv.getUint32(base + 64 * hh + 4, true)} count ${dv.getUint32(base + 64 * hh + 8, true)}`; break; }
        if (r === 0) { found = 'empty'; break; }
      }
      this.log(`  tid ${t.tid} probe for 0x${r32.toString(16)}: ${found} after ${steps} steps`);
      const top = [...h].sort((a, b) => b[1] - a[1]).slice(0, 12).map(([r, n]) => `0x${r.toString(16)}:${n}`).join(' ');
      this.log(`  tid ${t.tid} rip samples: ${top}`);
    }
    for (const p of this.procs.values()) {
      this.log(`  pid ${p.pid} ppid ${p.ppid} ${p.zombie ? 'zombie' : ''} ${p.argv.join(' ').slice(0, 120)}`);
      for (const t of p.threads.values()) {
        const call = `${SYS_NAME[t.nr] || t.nr}(${(t.args || []).slice(0, 4).map((x) => '0x' + BigInt.asUintN(64, x).toString(16)).join(', ')})`;
        let what = t.retry ? `blocked in ${call}` : t.inSyscall ? 'in a syscall' : `running guest code (last syscall ${call})`;
        // (an ntsync wait: on what, and how each stands; see ntsync.js)
        const w = t.ntWait;
        if (w) {
          const st = (o) => `${o.type === 1 ? 'sem' : o.type === 2 ? 'mutex' : 'event'}#${o.ino}(${o.a},${o.b}${o.ownerdead ? ',dead' : ''})`;
          what += `; ntsync wait-${w.all ? 'all' : 'any'} owner ${w.owner} on ${w.objs.map(st).join(' ')}${w.alert ? ' alert ' + st(w.alert) : ''}${w.done ? ' DONE' : ''} deadline ${w.deadline === Infinity ? 'none' : (w.deadline - performance.now()).toFixed(0) + ' ms'}`;
        }
        // (a futex wait: the address)
        const fw = Atomics.load(this.k32, ((SLOT_BASE + t.slot * SLOT_SIZE) >> 2) + W_FUTEX);
        if (fw) what += `; futex wait on 0x${(fw >>> 0).toString(16)}`;
        // (dumpStacks: what on its stack points into code, as module+offset)
        if (this.host.dumpStacks && p.mm && (w || fw || t.retry)) {
          const dv = p.mm.dv, sp = Number(this.cpu(t).get(4) & 0xffffffffn), exec = p.mm.vmas.filter((v) => v.prot & 4 && v.name);
          // (a module's base: the lowest mapping of the same file by the same owner below it)
          const baseOf = (v) => p.mm.vmas.reduce((m, x) => (x.name === v.name && x.owner === v.owner && x.start <= v.start && v.start - x.start < 0x4000000 ? Math.min(m, x.start) : m), v.start);
          const hits = [];
          for (let o = 0; o < 0x2000 && hits.length < 24 && sp + o + 8 <= p.mm.limit; o += 8) {
            const a = Number(dv.getBigUint64(sp + o, true));
            const v = exec.find((x) => a >= x.start && a < x.end);
            if (v) hits.push(`${v.name.split('/').pop()}+${(a - baseOf(v)).toString(16)}`);
          }
          what += `\n        stack: ${hits.join(' ')}`;
        }
        let used = 0, zeroRip = 0;
        if (p.mm) {
          const dv = p.mm.dv, base = t.tb + this.cfg.dispatchBase;
          for (let h = 0; h < 1 << this.cfg.dispatchBits; h++) {
            const r = dv.getUint32(base + 64 * h, true);
            if (r) used++;
          }
        }
        const rip = p.mm ? this.cpu(t).rip() : 0n;
        const sb = (SLOT_BASE + t.slot * SLOT_SIZE) >> 2;
        this.log(`      worker: last syscall ${this.k32[sb + 22]} (a0 0x${(this.k32[sb + 25] >>> 0).toString(16)}, a1 0x${(this.k32[sb + 24] >>> 0).toString(16)}), ${this.k32[sb + 23]} in all; mask 0x${t.sigmask.toString(16)} pending 0x${t.pending.toString(16)}`);
        if (this.k32[sb + 30]) what += `; in GPU call ${this.k32[sb + 30] - 1} for ${((Date.now() % 1e9) - this.k32[sb + 31] + 1e9) % 1e9} ms`;
        const js = this.k32[sb + 19];
        if (js) what += `; its worker has it waiting for ${['?', 'the kernel', 'a futex', 'its turn (yield)', 'a unit', 'the GPU'][js] || js}`;
        this.log(`    tid ${t.tid}: ${what}; ${t.nsys || 0} syscalls; dispatch table ${used}/${1 << this.cfg.dispatchBits}; rip 0x${rip.toString(16)}`);
        if (p.mm && t.retry) this.backtrace(t);
      }
    }
  }

  // (debugging, the thread dump) the return addresses on a blocked thread's
  // stacks, found by scanning them: values in executable memory just after a
  // call. The unix side's from its rsp; a Wine thread in a syscall also has
  // the PE side's, from its syscall frame (TEB = gs base; TEB+0x378 the
  // frame, whose rip is at +0x70 and rsp at +0x88). A file mapping shows as
  // file+offset; an image Wine read into memory (a game's exe) as the address.
  backtrace(t) {
    const mm = t.proc.mm, dv = mm.dv, u8 = mm.u8, c = t.tb + this.cfg.ctx;
    const execs = mm.vmas.filter((v) => v.prot & PROT.EXEC);
    const execAt = (a) => execs.find((v) => a >= v.start && a < v.end);
    const callBefore = (a) => {
      if (u8[a - 5] === 0xe8) return true;
      for (let k = 2; k <= 7; k++) if (u8[a - k] === 0xff && ((u8[a - k + 1] >> 3) & 7) === 2) return true;
      return false;
    };
    const name = (x, v) => (v.file ? `${v.file.path.split('/').pop()}+${(x - v.start + v.file.offset).toString(16)}` : x.toString(16));
    const scan = (sp, max) => {
      const out = [];
      for (let o = 0; o < (64 << 10) && out.length < max; o += 8) {
        const a = sp + o;
        if (a + 8 > u8.length || a < 0x10000) break;
        if (dv.getUint32(a + 4, true)) continue;
        const x = dv.getUint32(a, true), v = x > 0x10000 ? execAt(x) : null;
        if (v && callBefore(x)) out.push(name(x, v));
      }
      return out.join(' ');
    };
    const sp = Number(dv.getBigUint64(c + this.cfg.gregsOff + 8 * 4, true) & 0xffffffffn);
    this.log(`      unix stack: ${scan(sp, 24)}`);
    const teb = Number(dv.getBigUint64(c + this.cfg.gsOff, true) & 0xffffffffn);
    if (teb > 0x10000 && teb + 0x380 < u8.length) {
      const f = Number(dv.getBigUint64(teb + 0x378, true) & 0xffffffffn);
      if (f > 0x10000 && f + 0xb0 < u8.length) {
        const prip = Number(dv.getBigUint64(f + 0x70, true) & 0xffffffffn), psp = Number(dv.getBigUint64(f + 0x88, true) & 0xffffffffn);
        const v = execAt(prip);
        this.log(`      PE side: rip ${v ? name(prip, v) : prip.toString(16)}; stack: ${scan(psp, 32)}`);
      }
    }
  }

  // Code of proc was unmapped: its threads drop their translations (the
  // same addresses may hold other code next: a DLL unloaded and another
  // loaded where it was), each when a syscall of its returns.
  codeGone(proc, lo, hi) {
    if (typeof process !== 'undefined' && process.env.FEXWASM_NOCODEGONE) return; // (debugging)
    const who = [];
    for (const t of this.threads.values()) {
      if (t.proc !== proc || t.slot === undefined) continue;
      const w = (SLOT_BASE + t.slot * SLOT_SIZE) >> 2, k = this.k32;
      if (!Atomics.load(k, w + W_UNCODE)) { k[w + W_UNCODE_LO] = lo; k[w + W_UNCODE_HI] = hi; }
      else { k[w + W_UNCODE_LO] = Math.min(k[w + W_UNCODE_LO] >>> 0, lo); k[w + W_UNCODE_HI] = Math.max(k[w + W_UNCODE_HI] >>> 0, hi); }
      Atomics.store(k, w + W_UNCODE, 1);
      who.push(t.tid);
    }
    if (this.host.traceCode || (typeof process !== 'undefined' && process.env.FEXWASM_TRACECODE))
      this.log(`[kernel] code gone in pid ${proc.pid} at ${lo.toString(16)}-${hi.toString(16)}: threads ${who.join(' ')}`);
  }

  // A request from thread t's slot.
  request(t) {
    t.awaiting = true; // exactly one reply per request
    if (this.pager && this.pager.needFrames) this.pager.clearTLB(t); // (pager.js tryFault)
    t.nreq = (t.nreq || 0) + 1; // (pager.js quiet)
    const base = (SLOT_BASE + t.slot * SLOT_SIZE) >> 3;
    const nr = Number(this.k64[base + 1]);
    const a = [];
    for (let i = 0; i < 6; i++) a.push(this.k64[base + 2 + i]);
    t.args = a; // (for the log of a kernel error: attempt)
    this.stats.syscalls++;
    this.stats.byNr.set(nr, (this.stats.byNr.get(nr) || 0) + 1);
    if (nr >= X86.COMPAT && nr < 2 * X86.COMPAT) { // (int 0x80)
      t.nr = nr;
      t.traceName = `int 0x80 ${nr - X86.COMPAT}`;
      return this.attempt(t, () => X86.compatSyscall(this, t, nr - X86.COMPAT, a, SYS) ?? big(-E.NOSYS));
    }
    if (this.freezing && this.freezeRequest(t, nr)) return; // (snapshot.js)
    if (nr === NR_STARTED) return this.reply(t, 0n);
    if (nr === NR_PAGEFAULT) return this.pageFault(t, a);
    if (nr === NR_PAGEINFO) return this.reply(t, this.pager ? BigInt(this.pager.table) | (BigInt(this.pager.base) << 32n) : 0n);
    if (nr === NR_SIGCHECK) return this.attempt(t, () => a[0]);
    if (nr === NR_FAULT) {
      if (this.trap(t, a)) return;
      this.log(`[pid ${t.proc.pid} tid ${t.tid}] fatal: signal ${Number(a[0])} at rip 0x${a[1].toString(16)} (${Number(a[2])})`);
      // (its registers, and the stack around rsp: text shows as text)
      if (t.proc.mm) {
        const c = this.cpu(t), names = ['rax', 'rcx', 'rdx', 'rbx', 'rsp', 'rbp', 'rsi', 'rdi', 'r8', 'r9', 'r10', 'r11', 'r12', 'r13', 'r14', 'r15'];
        this.log('  ' + names.map((n, i) => `${n} ${c.get(i).toString(16)}`).join(' '));
        const sp = Number(c.get(4) & 0xffffffffn), u8 = t.proc.mm.u8;
        for (let o = -64; o < 192; o += 32) {
          const b = u8.subarray(sp + o, sp + o + 32);
          this.log(`  ${(sp + o).toString(16)}: ${[...b].map((x) => x.toString(16).padStart(2, '0')).join('')}  ${[...b].map((x) => (x >= 32 && x < 127 ? String.fromCharCode(x) : '.')).join('')}`);
        }
      }
      // FEXWASM_PEEK=addr:len,...: dump guest memory of a dying process (debugging)
      for (const spec of (this.host.peek || '').split(',').filter(Boolean)) {
        const [pa, pl] = spec.split(':').map((x) => parseInt(x, 16));
        const b = t.proc.mm.u8.subarray(pa, pa + (pl || 64));
        let line = '';
        for (let i = 0; i < b.length; i++) line += (i % 16 ? ' ' : `\n  ${(pa + i).toString(16)}:`) + b[i].toString(16).padStart(2, '0');
        this.log(`[pid ${t.proc.pid}] peek ${spec}${line}`);
      }
      this.killProcess(t.proc, Number(a[0]));
      return;
    }
    if (t.proc.mm && t.proc.mm.shared) {
      const s0 = performance.now();
      this.syncShared(t.proc);
      this.stats.syncMs += performance.now() - s0;
      if (typeof process !== 'undefined' && process.env.FEXWASM_SYNCSTATS) { const g = this.syncStats || (this.syncStats = new Map()), k = `ms ${(t.proc.argv[1] || t.proc.argv[0] || '').split('/').pop()}${t.proc.dirtyLog ? ' (logged)' : ''}`; g.set(k, (g.get(k) || 0) + performance.now() - s0); }
    }
    t.nr = nr;
    t.args = a;
    t.nsys = (t.nsys || 0) + 1;
    const h = this.sys[nr];
    if (!h) {
      if (this.trace || !this.warned?.has(nr)) {
        (this.warned || (this.warned = new Set())).add(nr);
        this.log(`[pid ${t.proc.pid}] unimplemented syscall ${nr} (${SYS_NAME[nr] || '?'})`);
      }
      return this.reply(t, big(-E.NOSYS));
    }
    t.inSyscall = true;
    const fn = () => h.call(this, t, ...a);
    const h0 = performance.now();
    if (this.trace) t.traceName = `${SYS_NAME[nr] || nr}(${a.slice(0, h.length - 1).map((x) => '0x' + BigInt.asUintN(64, x).toString(16)).join(', ')})`;
    this.attempt(t, fn);
    const dt = performance.now() - h0;
    this.stats.handlerMs += dt;
    this.stats.msByNr.set(nr, (this.stats.msByNr.get(nr) || 0) + dt);
  }

  attempt(t, fn) {
    let r;
    t.pagedCopies = null;
    try {
      r = fn();
      // (what the syscall wrote into copies of paged guest memory: see bytes)
      if (t.pagedCopies && r !== BLOCK && !(r instanceof Retry)) for (const [p, b, was] of t.pagedCopies) this.writeChanged(p, b, was);
      t.pagedCopies = null;
    } catch (e) {
      t.pagedCopies = null;
      if (e instanceof KError) r = big(-e.code);
      else if (e === EXIT_THREAD) return;
      else {
        const args = t.args ? ` (${t.args.map((x) => '0x' + BigInt.asUintN(64, x).toString(16)).join(', ')})` : '';
        this.log(`[pid ${t.proc.pid} tid ${t.tid}] kernel error in ${t.traceName || SYS_NAME[t.nr] || 'syscall ' + t.nr}${args}: ${e.stack || e}`);
        r = big(-E.INVAL);
      }
    }
    if (r === BLOCK || r instanceof Retry) {
      t.retry = r === BLOCK ? fn : r.fn;
      // A signal that came while it ran guest code, before this syscall (its
      // kick found nothing parked): Linux doesn't go to sleep with one to
      // deliver, and nothing else would interrupt this wait for it. (Wine's
      // SIGUSR1 carries system APCs: an ntsync wait that parked on top of one
      // waited forever for an I/O completion only the APC brings.)
      if (!t.noInterrupt && this.pendingActive(t)) this.kick(t);
      return;
    }
    if (r === EXIT_THREAD) return;
    this.unblock(t);
    if (r === REDIRECTED) {
      if (this.pendingFor(t)) return this.deliver(t, null, false);
      return this.reply(t, 0n, F_REDIRECT);
    }
    if (typeof r === 'number') r = big(r);
    if (this.trace) this.log(`[${t.tid}] ${t.traceName} = ${r < 0n && r > -4096n ? 'E' + -r : '0x' + BigInt.asUintN(64, r).toString(16)}`);
    if (this.pendingFor(t)) return this.deliver(t, r, false);
    this.reply(t, r);
  }

  // Takes a parked thread off whatever it waits on.
  unblock(t) {
    t.retry = null;
    t.noInterrupt = false;
    for (const q of t.waitingOn) q.threads.delete(t);
    t.waitingOn.clear();
    if (t.timer) { t.timer.dead = true; t.timer = null; }
    t.sleepUntil = undefined;
    t.pollDeadline = undefined;
  }

  reply(t, result, flags) {
    if (t.dead) return;
    if (!t.awaiting) {
      this.log(`[kernel] BUG: a second reply to tid ${t.tid} (${SYS_NAME[t.nr] || t.nr}): ${new Error().stack.split('\n').slice(2, 6).join(' <- ')}`);
      return;
    }
    t.awaiting = false;
    t.inSyscall = false;
    const b64 = (SLOT_BASE + t.slot * SLOT_SIZE) >> 3, b32 = (SLOT_BASE + t.slot * SLOT_SIZE) >> 2;
    this.k64[b64 + 8] = result;
    this.k32[b32 + 1] = flags || 0;
    // the worker's "signal waiting" flag: deliverable ones only (pending and
    // not blocked); while the system freezes, always (snapshot.js)
    Atomics.store(this.k32, b32 + W_SIGPEND, this.freezing || this.pendingFor(t) ? 1 : 0);
    this.k32[b32 + 31] = ((performance.timeOrigin + performance.now()) * 1000) % 0x40000000; // (when: the thread's time queued for its worker, thread_core.js replyAt; the word is the GPU call's time otherwise)
    Atomics.store(this.k32, b32, S_DONE);
    Atomics.notify(this.k32, b32);
  }

  // --- guest memory helpers ----------------------------------------------------
  str(t, p, max) {
    if (p >= PAGED_BASE && this.pager) { // (paged: a page at a time up to the NUL)
      const parts = [];
      let n = 0;
      for (;;) {
        const c = PPAGE - (p + n) % PPAGE, b = this.pager.read(p + n, c), z = b.indexOf(0);
        if (z >= 0) { parts.push(b.subarray(0, z)); break; }
        parts.push(b);
        n += c;
        if (n > (max || 4096)) fail(E.NAMETOOLONG);
      }
      const all = new Uint8Array(parts.reduce((x, b) => x + b.length, 0));
      let o = 0;
      for (const b of parts) { all.set(b, o); o += b.length; }
      return new TextDecoder().decode(all);
    }
    const u8 = t.proc.mm.u8;
    let e = p;
    const lim = Math.min(u8.length, p + (max || 4096));
    while (e < lim && u8[e]) e++;
    if (e >= lim) fail(p >= u8.length ? E.FAULT : E.NAMETOOLONG);
    return new TextDecoder().decode(u8.subarray(p, e));
  }
  strArray(t, p) {
    const out = [];
    if (!p) return out;
    const dv = t.proc.mm.dv;
    for (let i = 0; ; i++) {
      const q = Number(dv.getBigUint64(p + 8 * i, true));
      if (!q) break;
      out.push(this.str(t, q, 1 << 20));
    }
    return out;
  }
  checkRange(t, p, n) {
    if (p + n > t.proc.mm.mem.buffer.byteLength) fail(E.FAULT);
  }
  // A copy of guest [p, p + n) for a syscall that only reads it (write, send):
  // one copy, nothing written back. (bytes(...).slice() was three for paged
  // memory, the write-back's copy and its byte-wise compare included: a big game's
  // writes from paged buffers kept the kernel 83% busy)
  copyIn(t, p, n) {
    if (p >= PAGED_BASE && this.pager) return this.pager.read(p, n);
    this.checkRange(t, p, n);
    return new Uint8Array(t.proc.mm.mem.buffer, p, n).slice();
  }
  // Writes b into guest memory at p, flat or paged.
  copyOut(t, p, b) {
    if (p >= PAGED_BASE && this.pager) { this.pager.write(p, b); return; }
    this.checkRange(t, p, b.length);
    t.proc.mm.u8.set(b, p);
  }
  bytes(t, p, n) {
    // (paged memory: a copy, what the syscall changed in it written back
    // when it completes: attempt, writeChanged)
    if (p >= PAGED_BASE && this.pager) {
      const b = this.pager.read(p, n);
      (t.pagedCopies || (t.pagedCopies = [])).push([p, b, b.slice()]);
      return b;
    }
    this.checkRange(t, p, n);
    return new Uint8Array(t.proc.mm.mem.buffer, p, n);
  }
  // The bytes of b (a copy of paged guest memory at p) that differ from
  // was (the copy as read) go back. Only those: the rest, written back too,
  // would undo other threads' stores since the read (a write(2) from a
  // buffer another thread fills next to it).
  writeChanged(p, b, was) {
    // (equal words skipped four bytes at a time: both copies start at offset 0)
    const n = b.length, w = n >> 2, bw = new Uint32Array(b.buffer, b.byteOffset, w), ww = new Uint32Array(was.buffer, was.byteOffset, w);
    for (let i = 0; i < n;) {
      if ((i & 3) === 0) {
        let j = i >> 2;
        while (j < w && bw[j] === ww[j]) j++;
        i = j << 2;
        if (i >= n) break;
      }
      if (b[i] === was[i]) { i++; continue; }
      let e = i + 1;
      while (e < n && b[e] !== was[e]) e++;
      this.pager.write(p + i, b.subarray(i, e));
      i = e;
    }
  }
  // Paged memory (pager.js): the thread's TLB missed at address a[0] (a[1]:
  // a write): the page's frame goes into its TLB (here, so an eviction always
  // sees it), and back as the answer; -EFAULT where nothing is mapped. a[2]
  // bit 0: pin the page there for good (a futex word: thread_core.js).
  pageFault(t, a) {
    const addr = Number(BigInt.asUintN(64, a[0])), write = Number(a[1]), pin = Number(a[2]) & 1;
    const mm = t.proc.mm, i = this.pager && mm ? mm.find(addr) : -1, v = i >= 0 ? mm.vmas[i] : null;
    if (!v || !v.prot || (write && !(v.prot & PROT.WRITE)) || addr < PAGED_BASE) {
      // (from a paged exit, a[3] its instruction's RIP, the registers as
      // they were before it: a SIGSEGV for the guest's handler, which Wine
      // makes an access violation for the program's SEH: a DLL probing the
      // address space. Flat memory reads zeros where nothing is mapped)
      const rip = a[3], act = t.proc.actions[SIG.SEGV];
      if (rip && act && act.handler > 1n) {
        // (said: the first 20, then how many every 10 s)
        const sv = this.segvSaid || (this.segvSaid = { n: 0, at: 0, since: 0 });
        sv.n++;
        sv.since++;
        if (sv.n <= 20) {
          this.log(`[pager] tid ${t.tid}: SIGSEGV for ${write ? 'a write to' : 'a read of'} 0x${addr.toString(16)} at rip 0x${rip.toString(16)}${v ? ' (not writable)' : ' (nothing mapped)'}`);
          if (sv.n <= 3) { // (its registers and code, to see where the address came from)
            const c = this.cpu(t), names = ['rax', 'rcx', 'rdx', 'rbx', 'rsp', 'rbp', 'rsi', 'rdi', 'r8', 'r9', 'r10', 'r11', 'r12', 'r13', 'r14', 'r15'];
            this.log('  ' + names.map((n, i) => `${n} ${c.get(i).toString(16)}`).join(' '));
            const r = Number(rip & 0xffffffffn), u8 = t.proc.mm.u8;
            if (r >= 256 && r + 64 < u8.length) this.log(`  code at ${(r - 192).toString(16)}: ${[...u8.subarray(r - 192, r + 64)].map((x) => x.toString(16).padStart(2, '0')).join('')}`);
          }
        }
        else if (Date.now() - sv.at > 10000) { this.log(`[pager] ${sv.since} SIGSEGVs in 10 s (${sv.n} in all); the last for 0x${addr.toString(16)} at rip 0x${rip.toString(16)}`); sv.at = Date.now(); sv.since = 0; }
        this.cpu(t).setRip(rip);
        t.pending |= 1n << BigInt(SIG.SEGV - 1);
        t.sigmask &= ~(1n << BigInt(SIG.SEGV - 1)); // (a fault's signal isn't blocked)
        (t.sigInfo || (t.sigInfo = new Map())).set(SIG.SEGV, { code: v && v.prot ? 2 : 1, pid: 0, addr: BigInt(addr), write: !!write });
        return this.deliver(t, null, false);
      }
      return this.reply(t, big(-E.FAULT));
    }
    const page = Math.floor(addr / PPAGE);
    const at = this.pager.tryFault(page);
    if (at < 0) {
      // (every frame is in the TLB of a running thread: each gives its TLB
      // up at its next request; this one waits for that, a while)
      const pg = this.pager;
      if (!pg.needFrames && !pg.direct) this.log(`[pager] every frame is in a running thread's TLB: waiting; ${pg.info()}`);
      pg.needFrames = true;
      if (!pg.direct) pg.bumpNeed(); // (running threads give their TLBs up at their next miss)
      t.frameWait = (t.frameWait || 0) + 1;
      if (t.frameWait > 5000) {
        this.log(`[pager] no frame for tid ${t.tid} after 10 s; ${pg.info()}`);
        t.frameWait = 0;
        return this.reply(t, big(-E.NOMEM));
      }
      this.addTimer(2, () => { if (!t.dead && t.awaiting) this.pageFault(t, a); });
      return;
    }
    t.frameWait = 0;
    if (this.pager.needFrames && this.pager.free.length > this.pager.nframes >> 6) this.pager.needFrames = false;
    if (pin) this.pager.pinned.add(page);
    if (t.tb !== undefined && !this.pager.direct) {
      tlbPut(mm.i32, (t.tb + TLB.addr) >>> 2, page, at);
    }
    return this.reply(t, big(at));
  }
  // An instruction that traps (int3, ud2, a privileged one; in 32-bit code a
  // division by zero, a null pointer), the registers complete: the guest's
  // signal, if it has a handler. a: the signal, its RIP, si_code (-1: a wasm
  // trap, whose registers are lost), the fault's record (backend.h FaultAddr).
  trap(t, a) {
    const sig = Number(a[0]), act = t.proc.actions[sig], bit = 1n << BigInt(sig - 1);
    if (a[2] < 0n || !act || act.handler <= 1n || !t.proc.mm) return false;
    const rip = this.cpu(t).rip(), trapno = Number(a[3] >> 8n & 0xffn), access = Number(a[3] >> 24n & 0xffn), hi = a[3] >> 32n & 0xffffffffn;
    if (this.host.traceSig) this.log(`[sig] tid ${t.tid} trapped (${trapno}) at 0x${rip.toString(16)}`);
    t.pending |= bit;
    t.sigmask &= ~bit; // (a fault's signal isn't blocked)
    (t.sigInfo || (t.sigInfo = new Map())).set(sig, access ? { code: Number(a[2]), pid: 0, addr: hi, write: !!(access & 2) }
      : { code: Number(a[2]), pid: 0, trapno, err: Number(hi), addr: sig === SIG.ILL || sig === SIG.FPE || trapno === 14 ? rip : undefined });
    if (trapno === 14 && (t.proc.badJumps = (t.proc.badJumps || 0) + 1) <= 8) { // (a jump to what isn't code)
      const at = Number(rip), v = t.proc.mm.vmas.find((x) => x.start <= at && at < x.end);
      this.log(`[pid ${t.proc.pid} tid ${t.tid}] jumped to 0x${at.toString(16)}: ${v ? `${v.start.toString(16)}-${v.end.toString(16)} prot ${v.prot}${v.owner === t.proc.image ? '' : ', another process'} ${v.name || (v.file && v.file.path) || ''}, bytes ${[...t.proc.mm.u8.subarray(at, at + 16)].map((x) => x.toString(16).padStart(2, '0')).join('')}` : 'nothing mapped'}`);
    }
    this.deliver(t, null, false);
    return true;
  }
  // The pager, made with the shared memory once paging is on (host.paged).
  pagerFor(mm) {
    if (!this.pager && this.host.paged && mm) {
      const frames = Math.max(64, Math.round((this.host.pagedFramesMB || 256) * 16)); // (16 frames a MB)
      this.pager = new Pager(this, mm, frames);
      this.log(`[pager] ${frames} frames (${(frames * PPAGE / 1048576).toFixed(0)} MB) at ${this.pager.base.toString(16)}`);
    }
    return this.pager;
  }
  path(t, dirfd, p) {
    const s = this.str(t, p);
    return this.resolvePath(t.proc, dirfd, s);
  }
  resolvePath(proc, dirfd, s) {
    if (s.startsWith('/')) return normPath(s);
    let base = proc.cwd;
    if (dirfd !== AT.FDCWD) {
      const f = proc.file(dirfd);
      if (!f.path) fail(E.NOTDIR);
      base = f.path;
    }
    return normPath(base + '/' + s);
  }

  // --- CPU state -----------------------------------------------------------------
  cpu(t) {
    const dv = t.proc.mm.dv, c = t.tb + this.cfg.ctx, g = c + this.cfg.gregsOff;
    return {
      get: (r) => dv.getBigUint64(g + 8 * r, true),
      set: (r, v) => dv.setBigUint64(g + 8 * r, BigInt.asUintN(64, BigInt(v)), true),
      rip: () => dv.getBigUint64(c + this.cfg.ripOff, true),
      setRip: (v) => dv.setBigUint64(c + this.cfg.ripOff, BigInt(v), true),
      // (a base of its own: no selector with it)
      setFs: (v) => { dv.setUint16(c + this.cfg.fsIdxOff, 0, true); dv.setBigUint64(c + this.cfg.fsOff, BigInt(v), true); },
      fs: () => dv.getBigUint64(c + this.cfg.fsOff, true),
      setGs: (v) => { dv.setUint16(c + this.cfg.gsIdxOff, 0, true); dv.setBigUint64(c + this.cfg.gsOff, BigInt(v), true); },
    };
  }
  // GPR indices (FEX order = x86 encoding order)
  static get R() { return { RAX: 0, RCX: 1, RDX: 2, RBX: 3, RSP: 4, RBP: 5, RSI: 6, RDI: 7, R8: 8, R9: 9, R10: 10, R11: 11 }; }

  // --- processes and threads ---------------------------------------------------------
  // A slot no thread and no worker uses. (A dead thread's worker can still
  // wake up for a moment; its slot stays taken until the host says the
  // worker is gone.)
  allocSlot() {
    for (let i = 0; i < MAX_SLOTS; i++) {
      if (!this.slots[i] && !Atomics.load(this.k32, ((SLOT_BASE + i * SLOT_SIZE) >> 2) + W_OCCUPIED)) return i;
    }
    fail(E.AGAIN);
  }
  newTid() { return this.nextPid++; }

  // A thread block (Sys area + CPUState) in mm.
  allocTb(mm, owner) {
    const a = mm.findFree(TB_SIZE, 0x10000);
    if (a < 0) fail(E.NOMEM);
    mm.zero(a, a + TB_SIZE);
    mm.insert({ start: a, end: a + TB_SIZE, prot: PROT.READ | PROT.WRITE, flags: MAP.PRIVATE | MAP.ANONYMOUS, name: '[fexwasm thread]', kernel: true, owner });
    mm.ensure(a + TB_SIZE);
    // all of it: the dispatcher writes its tables here too, and a reused
    // memory must not show the next thread another thread's tables
    mm.markDirty(a, a + TB_SIZE);
    return a;
  }

  // Starts a thread's worker. The CPUState at tb must be ready (rip included).
  startThread(proc, tid, tb) {
    const slot = this.allocSlot();
    const t = new Thread(proc, tid, slot, tb);
    X86.segments(this, t).bind(this.host.state);
    this.slots[slot] = t;
    this.threads.set(tid, t);
    proc.threads.set(tid, t);
    const b32 = (SLOT_BASE + slot * SLOT_SIZE) >> 2;
    new Int32Array(this.ksab, SLOT_BASE + slot * SLOT_SIZE, SLOT_SIZE >> 2).fill(0);
    Atomics.store(this.k32, b32, S_IDLE);
    Atomics.store(this.k32, b32 + W_OCCUPIED, 1);
    this.host.spawnThread({ pid: proc.pid, tid, tb, mem: proc.mm.mem, wx: proc.mm.wx.buffer, space: proc.space, slot, ksab: this.ksab, sigSab: this.sigSab, bootEpoch: this.bootEpoch,
      ntSab: ntHooks.shared && this.host.ntLocal !== false ? ntHooks.shared().sab : null, ntProc: ntHooks.shared ? proc.fds.index() : -1 });
    return t;
  }

  // Starts the run: argv with envp. Wine, in a shared address space, gets
  // its wineserver started first (in the foreground: no fork), and starts
  // once the server listens; a Wine process started by a client (fork
  // and exec, or posix_spawn) needs no reservations of the address space
  // that others would get in the way of (WINE_SHARED_ADDRESS_SPACE).
  // What Wine processes get besides their environment: one address space
  // (host.sharedSpace), and a display driver (host.display: its size).
  wineEnv(envp) {
    const add = [];
    if (this.host.sharedSpace && !envp.some((e) => e.startsWith('WINE_SHARED_ADDRESS_SPACE='))) add.push('WINE_SHARED_ADDRESS_SPACE=1');
    if (this.host.display && !envp.some((e) => e.startsWith('WINE_WASM_DISPLAY='))) add.push(`WINE_WASM_DISPLAY=${this.host.displaySize || '1024x768'}`);
    return envp.concat(add);
  }
  boot(argv, envp) {
    // host.freezeTest: freeze the system that many seconds in, and thaw it a second later (snapshot.js)
    if (this.host.freezeTest) {
      this.addTimer(this.host.freezeTest * 1000, () => {
        const t0 = this.now();
        this.freeze(5000, (err) => {
          const n = [...this.threads.values()].filter((t) => t.frozen).length;
          this.log(`[freeze] ${err ? 'failed: ' + err : `${n} threads frozen in ${(this.now() - t0).toFixed(0)} ms`}`);
          if (!err) this.addTimer(1000, () => { this.thaw(); this.log('[freeze] thawed'); });
        });
      });
    }
    // host.gcNudgeMs: this worker's engine collects that often (see runtime.js
    // gcPressure: the buffers it allocates and drops start a collection; a
    // worker that mostly waits on Atomics otherwise holds its garbage)
    if (this.host.gcNudgeMs) {
      const nudge = () => {
        try { for (let i = 0; i < 8; i++) new Uint8Array(new ArrayBuffer(64 << 20))[0] = 1; } catch (e) { /* (address space: next time) */ }
        if (!this.done) this.addTimer(this.host.gcNudgeMs, nudge);
      };
      this.addTimer(this.host.gcNudgeMs, nudge);
    }
    envp = this.wineEnv(envp);
    if (this.host.sharedSpace && /\/wine(64)?$/.test(argv[0]) && !envp.some((e) => e.startsWith('WINE_NOSERVERFIRST='))) {
      const server = argv[0].replace(/(lib\/wine\/[^/]+|bin)\/wine(64)?$/, 'bin/wineserver'); // (the loader's own path, or a link to it in bin)
      this.onListen = () => {
        this.onListen = null;
        this.spawnInit(argv[0], argv, envp);
      };
      this.spawnInit(server, [server, '-f'], envp);
      return;
    }
    this.spawnInit(argv[0], argv, envp);
  }
  // An initial process: execs path with argv/envp. (The run ends when the
  // last one started this way, and all the rest, are gone.)
  spawnInit(path, argv, envp) {
    const p = new Process(this, this.nextPid++, 1);
    this.procs.set(p.pid, p);
    this.initProc = p;
    const con = [new ConsoleFile(0), new ConsoleFile(1), new ConsoleFile(2)];
    for (let i = 0; i < 3; i++) p.fds.set(i, { file: con[i].ref(), cloexec: false });
    p.cwd = this.host.cwd || '/';
    const img = this.loadImage(p, path, argv, envp);
    this.installImage(p, img, null);
    return p;
  }

  // Reads an executable (following #! scripts) and builds its new address space.
  // -> {mm, rip, rsp, space, exe, argv}
  loadImage(proc, path, argv, envp, depth) {
    const st = this.vfs.stat(path); // throws ENOENT etc.
    if ((st.mode & S_IF.MT) !== S_IF.REG) fail(E.ACCES);
    const bytes = this.vfs.readFile(path);
    if (bytes[0] === 0x23 && bytes[1] === 0x21) { // #!
      if ((depth || 0) > 4) fail(E.LOOP);
      let e = 2;
      while (e < bytes.length && bytes[e] !== 10) e++;
      const line = new TextDecoder().decode(bytes.subarray(2, e)).trim();
      const sp = line.search(/\s/);
      const interp = sp < 0 ? line : line.slice(0, sp), arg = sp < 0 ? null : line.slice(sp).trim();
      return this.loadImage(proc, interp, [interp, ...(arg ? [arg] : []), path, ...argv.slice(1)], envp, (depth || 0) + 1);
    }
    const elf = ELF.parse(bytes);
    if (!elf) fail(E.NOEXEC);
    // Shared address space (host.sharedSpace): every image goes into one
    // memory (the engine allows only a few large ones: iOS WebContent 3 of
    // 4 GB, 4 of 2 GB), owned by a token of its own.
    const owner = { image: path };
    let mm, space;
    if (this.host.sharedSpace) {
      if (!this.sharedMm) {
        const m = this.sharedMm = new Mm(65536, 256);
        m.space = this.nextSpace++;
        // KUSER_SHARED_DATA's page and the one after it (Wine's syscall
        // dispatcher pointer), the same for everyone (see mapKuser)
        m.ensure(KUSER + 2 * PAGE);
        m.zero(KUSER, KUSER + 2 * PAGE);
        m.insert({ start: KUSER, end: KUSER + PAGE, prot: PROT.READ, flags: MAP.PRIVATE | MAP.ANONYMOUS, name: '[kuser]', owner: GLOBAL });
        m.insert({ start: KUSER + PAGE, end: KUSER + 2 * PAGE, prot: PROT.READ | PROT.WRITE, flags: MAP.PRIVATE | MAP.ANONYMOUS, name: '[kuser+1]', owner: GLOBAL });
      }
      mm = this.sharedMm;
      space = mm.space;
    } else {
      mm = new Mm(this.memPagesFor(path, elf), 256);
      space = this.nextSpace++;
    }
    try {
      return this.loadInto(mm, owner, space, path, bytes, elf, argv, envp);
    } catch (e) {
      mm.removeOwner(owner); // (a shared memory keeps everyone else's mappings)
      throw e;
    }
  }
  loadInto(mm, owner, space, path, bytes, elf, argv, envp) {
    const exec = []; // executable segments to hand to the translator: [addr, Uint8Array]
    const mapElf = (e, fileBytes, base) => {
      for (const ph of e.phdrs) {
        if (ph.type !== ELF.PT_LOAD) continue;
        const va = base + ph.vaddr, start = pageDown(va), end = pageUp(va + ph.memsz);
        const prot = (ph.flags & 4 ? PROT.READ : 0) | (ph.flags & 2 ? PROT.WRITE : 0) | (ph.flags & 1 ? PROT.EXEC : 0);
        if (start < LOW_RESERVED || end > mm.limit || mm.foreign(start, end, owner)) fail(E.NOMEM);
        mm.ensure(end);
        mm.zero(start, end);
        const u8 = mm.u8;
        u8.set(fileBytes.subarray(ph.offset, ph.offset + ph.filesz), va);
        mm.insert({ start, end, prot, flags: MAP.PRIVATE, name: path, file: { path, offset: ph.offset - (va - start) }, owner });
        mm.markDirty(start, end);
        if (prot & PROT.EXEC) exec.push([start, end]);
      }
    };
    let base = 0;
    if (elf.type === 'dyn') {
      const span = pageUp(elf.maxVaddr) - pageDown(elf.minVaddr);
      const at = mm.isFree(PIE_BASE, PIE_BASE + span) ? PIE_BASE : mm.findFree(span, 0x10000);
      if (at < 0) fail(E.NOMEM);
      base = at - pageDown(elf.minVaddr);
    }
    mapElf(elf, bytes, base);
    let phdr = 0;
    for (const ph of elf.phdrs) if (ph.type === ELF.PT_PHDR) phdr = base + ph.vaddr;
    if (!phdr) {
      for (const ph of elf.phdrs) {
        if (ph.type === ELF.PT_LOAD && elf.phoff >= ph.offset && elf.phoff < ph.offset + ph.filesz) phdr = base + ph.vaddr + (elf.phoff - ph.offset);
      }
    }
    const brk = pageUp(base + elf.maxVaddr);
    let entry = base + elf.entry, interpBase = 0;
    if (elf.interp) {
      const ib = this.vfs.readFile(elf.interp);
      const ie = ELF.parse(ib);
      if (!ie || ie.type !== 'dyn') fail(E.NOEXEC);
      const span = pageUp(ie.maxVaddr) - pageDown(ie.minVaddr);
      interpBase = mm.findFree(span, 0x10000);
      if (interpBase < 0) fail(E.NOMEM);
      interpBase -= pageDown(ie.minVaddr);
      mapElf(ie, ib, interpBase);
      entry = interpBase + ie.entry;
    }
    // stack
    const stackLo = mm.findFree(STACK_SIZE + PAGE, 0x10000);
    if (stackLo < 0) fail(E.NOMEM);
    const stackHi = stackLo + PAGE + STACK_SIZE;
    mm.ensure(stackHi);
    mm.zero(stackLo, stackHi);
    mm.insert({ start: stackLo, end: stackLo + PAGE, prot: 0, flags: MAP.PRIVATE | MAP.ANONYMOUS, name: '[stack guard]', owner });
    mm.insert({ start: stackLo + PAGE, end: stackHi, prot: PROT.READ | PROT.WRITE, flags: MAP.PRIVATE | MAP.ANONYMOUS | MAP.GROWSDOWN, name: '[stack]', owner });
    mm.markDirty(stackLo + PAGE, stackHi);
    const rsp = this.buildStack(mm, stackHi, argv, envp, path, {
      [AUX.PHDR]: phdr, [AUX.PHENT]: elf.phentsize, [AUX.PHNUM]: elf.phnum, [AUX.PAGESZ]: PAGE, [AUX.BASE]: interpBase,
      [AUX.FLAGS]: 0, [AUX.ENTRY]: base + elf.entry, [AUX.UID]: this.uid(), [AUX.EUID]: this.uid(), [AUX.GID]: this.gid(),
      // (HWCAP2's bit 1: rdfsbase, wrfsbase and the like work)
      [AUX.EGID]: this.gid(), [AUX.HWCAP]: 0x178bfbff, [AUX.HWCAP2]: 2, [AUX.CLKTCK]: 100, [AUX.SECURE]: 0, [AUX.MINSIGSTKSZ]: 4096,
    });
    return { mm, owner, brk, rip: entry, rsp, space, exec, exe: this.vfs.resolve ? this.vfs.resolve(path, true) : path, argv };
  }

  // Wasm pages of address space for a program: Windows processes need 2 GB
  // (KUSER_SHARED_DATA is at 0x7ffe0000), the wineserver and other Linux
  // programs less. host.memPolicy: [[regexp, pages], ...] first.
  memPagesFor(path, elf) {
    for (const [re, pages] of this.host.memPolicy || []) if (new RegExp(re).test(path)) return pages;
    if (/\/wineserver$/.test(path)) return 8192; // 512 MB
    if (/\/wine(64)?$|\/x86_64-unix\/wine$/.test(path)) return 32768; // 2 GB
    return 16384; // 1 GB
  }

  buildStack(mm, top, argv, envp, execfn, aux) {
    const u8 = mm.u8, dv = mm.dv, enc = new TextEncoder();
    let sp = top;
    const put = (s) => {
      const b = enc.encode(s + '\0');
      sp -= b.length;
      u8.set(b, sp);
      return sp;
    };
    const execfnP = put(execfn);
    const platP = put('x86_64');
    const envP = envp.map(put).reverse().reverse();
    const argP = argv.map(put);
    sp -= 16;
    const randP = sp;
    u8.set(crypto.getRandomValues(new Uint8Array(16)), randP); // (not on shared memory: JavaScriptCore refuses)
    sp &= ~15;
    const auxv = Object.entries(aux).map(([k, v]) => [Number(k), v]);
    auxv.push([AUX.RANDOM, randP], [AUX.EXECFN, execfnP], [AUX.PLATFORM, platP], [AUX.NULL, 0]);
    const words = 1 + argP.length + 1 + envP.length + 1 + 2 * auxv.length;
    sp -= 8 * words;
    sp &= ~15;
    let p = sp;
    const w = (v) => { dv.setBigUint64(p, BigInt(v), true); p += 8; };
    w(argP.length);
    for (const a of argP) w(a);
    w(0);
    for (const e of envP) w(e);
    w(0);
    for (const [k, v] of auxv) { w(k); w(v); }
    return sp;
  }

  // Makes img the process's image and starts its first thread (with tid, or a new one).
  installImage(proc, img, tid) {
    proc.mm = img.mm;
    proc.mm.users++;
    proc.image = img.owner;
    proc.ownsImage = true;
    proc.brkStart = proc.brk = img.brk;
    proc.space = img.space;
    this.spaceRef(img.space, 1);
    proc.exe = img.exe;
    proc.argv = img.argv;
    for (const [a, b] of img.exec) this.host.code(proc.space, a, proc.mm.u8.subarray(a, b), this.abiAt(proc.mm, a));
    const tb = this.allocTb(proc.mm, proc.image);
    const u8 = proc.mm.u8;
    u8.set(this.host.state, tb + this.cfg.ctx);
    tid = tid || proc.pid;
    const t = { proc, tb };
    const c = this.cpu(t);
    c.set(Kernel.R.RSP, img.rsp);
    c.setRip(img.rip);
    return this.startThread(proc, tid, tb);
  }

  exitThread(t, status) {
    if (t.dead) return;
    t.dead = true;
    const proc = t.proc;
    if (t.clearTid) {
      const mm = proc.mm;
      if (mm && t.clearTid + 4 <= mm.mem.buffer.byteLength) {
        const a32 = mm.i32;
        Atomics.store(a32, t.clearTid >>> 2, 0);
        Atomics.notify(a32, t.clearTid >>> 2, 1);
      }
    }
    for (const q of t.waitingOn) q.threads.delete(t);
    t.waitingOn.clear();
    t.retry = null;
    if (t.timer) t.timer.dead = true;
    this.slots[t.slot] = null;
    this.threads.delete(t.tid);
    proc.threads.delete(t.tid);
    this.freeTb(t);
    // its worker: stop it (it may be running guest code, or waiting on its slot)
    const b32 = (SLOT_BASE + t.slot * SLOT_SIZE) >> 2;
    this.k32[b32 + 1] = F_EXIT;
    Atomics.store(this.k32, b32, S_DONE);
    Atomics.notify(this.k32, b32);
    this.host.killThread(t.tid);
    if (proc.threads.size === 0 && !proc.zombie) this.exitProcess(proc, status);
  }

  // All threads gone: the process becomes a zombie for its parent.
  exitProcess(proc, status) {
    if (proc.zombie) return;
    this.syncShared(proc, [0, Infinity]);
    this.leaveShared(proc.mm, proc.image, 0, Infinity);
    if (this.host.traceExec) this.log(`[${((performance.now() - this.t0) / 1000).toFixed(2)}s] [pid ${proc.pid}] exit ${status} (${(proc.argv[1] || proc.argv[0] || '').slice(0, 60)})`);
    proc.zombie = true;
    proc.exitStatus = status;
    // (a program the host was told of: its own exit code, or the signal that ended it)
    if (proc.win && this.host.processes) this.host.processes({ event: 'exit', pid: proc.win.pid, path: proc.win.path, status: proc.win.status ?? (status >> 8 & 0xff), signal: status & 0x7f });
    for (const t of [...proc.threads.values()]) this.exitThread(t, status);
    for (const fd of [...proc.fds.keys()]) proc.closeFd(fd);
    if (proc.fds.release) proc.fds.release();
    this.releaseImage(proc);
    if (proc.endsSession) { this.host.exit(0, this); return; } // (stopSession)
    if (proc.vforkParent) { this.makeRunnable(proc.vforkParent); proc.vforkParent = null; }
    // orphans go to init
    for (const c of proc.children) {
      const cp = this.procs.get(c);
      if (cp) cp.ppid = 1;
    }
    const parent = this.procs.get(proc.ppid);
    if (parent && !parent.zombie) {
      parent.childWait.wake(this);
      this.signalProcess(parent, SIG.CHLD);
    } else {
      this.procs.delete(proc.pid);
    }
    if (proc === this.initProc) {
      const code = status & 0x7f ? 128 + (status & 0x7f) : (status >> 8) & 0xff;
      this.log(`[pid ${proc.pid}] exited with ${status & 0x7f ? 'signal ' + (status & 0x7f) : 'status ' + code}`);
      this.exitCode = code;
      this.initExited = this.now();
    }
    // the run ends when the first process and everything else it started are gone
    // (the wineserver saves the registry as it exits), or 30 s after the first
    if (this.initExited !== undefined && !this.done) {
      const live = [...this.procs.values()].filter((p) => !p.zombie);
      if (!live.length) this.host.exit(this.exitCode, this);
      else if (!this.exitTimer) this.exitTimer = this.addTimer(30000, () => {
        this.log(`[kernel] still running 30 s after the first process: ${live.map((p) => p.pid + ' ' + (p.argv[1] || p.argv[0])).join(', ')}`);
        this.host.exit(this.exitCode, this);
      });
    }
  }
  // Address ranges given up in a memory others still use stay taken for a
  // moment: a worker being stopped may still be writing to them.
  // (busy(): the ranges stay set aside while it says so, checked every 1.5 s)
  quarantine(mm, vmas, busy) {
    if (!vmas.length) return;
    const q = { quarantine: true };
    for (const v of vmas) mm.insert({ start: v.start, end: v.end, prot: 0, flags: MAP.PRIVATE | MAP.ANONYMOUS, name: '[released]', owner: q });
    const check = () => { if (busy && busy()) this.addTimer(1500, check); else mm.removeOwner(q); };
    this.addTimer(1500, check);
  }
  // A thread's Sys area goes when the thread does.
  freeTb(t) {
    const mm = t.proc.mm;
    if (!mm || !t.tb) return;
    const v = mm.vmas.find((x) => x.start === t.tb && x.kernel);
    if (!v) return;
    mm.cut(v.start, v.end, v.owner);
    const vi = t.it ? mm.vmas.find((x) => x.start === t.it && x.kernel) : null;
    if (vi) mm.cut(vi.start, vi.end, vi.owner);
    // (until the thread's worker has let go of its slot: with M:N a killed
    // thread in a worker others share runs on to its next syscall, using its
    // Sys area; a new thread's there would be overwritten)
    const occ = ((SLOT_BASE + t.slot * SLOT_SIZE) >> 2) + W_OCCUPIED;
    // (a slot given to a new thread was let go first)
    this.quarantine(mm, vi ? [v, vi] : [v], () => !this.slots[t.slot] && Atomics.load(this.k32, occ) !== 0);
  }
  // Translator spaces are shared by a forked child until it maps code of its own.
  spaceRef(space, d) {
    const n = (this.spaceUsers.get(space) || 0) + d;
    if (n > 0) this.spaceUsers.set(space, n);
    else {
      this.spaceUsers.delete(space);
      this.host.dropSpace(space);
    }
  }
  // The process lets go of its address space and translator space (exit, execve).
  // proc: a process, or what a process that execs had ({mm, image, ownsImage, space}).
  releaseImage(proc) {
    const mm = proc.mm;
    if (mm) {
      // the image's own mappings go (a shared memory keeps everyone else's;
      // a vfork child's image is its parent's)
      const gone = proc.ownsImage ? mm.removeOwner(proc.image) : [];
      if (--mm.users === 0) {
        for (const sf of this.sharedFiles.values()) sf.mms.delete(mm);
        if (mm === this.sharedMm) { this.sharedMm = null; this.lastSharedMm = mm; }
        mm.retire();
      } else {
        if (typeof process !== 'undefined' && process.env.FEXWASM_LOGCODE) this.log(`[pid ${proc.pid}] releases its image: ${gone.length} mappings`);
        if (proc.space) for (const v of gone) if (v.prot & PROT.EXEC) this.host.uncode(proc.space, v.start, v.end - v.start);
        this.quarantine(mm, gone);
      }
      proc.mm = null;
      proc.image = null;
    }
    if (proc.space) {
      this.spaceRef(proc.space, -1);
      proc.space = 0;
    }
  }
  killProcess(proc, sig) {
    this.exitProcess(proc, sig & 0x7f);
  }

  // --- signals ---------------------------------------------------------------------
  // Delivered as Linux does on the way back from a syscall: a thread parked in
  // one is interrupted (the syscall restarts or fails with EINTR); a thread
  // running guest code takes it at its next syscall, and one waiting on a
  // futex in its worker is woken to ask (NR_SIGCHECK).
  sigAction(proc, sig) { return proc.actions[sig]; }
  sigIgnored(proc, sig) {
    const h = proc.actions[sig].handler;
    return h === 1n || (h === 0n && (sig === SIG.CHLD || sig === SIG.WINCH || sig === SIG.CONT || sig === SIG.URG || sig === SIG.STOP || sig === SIG.TSTP || sig === 21 || sig === 22));
  }
  // Is a signal pending for t that its handler (or default action) acts on?
  pendingActive(t) {
    let p = this.pendingFor(t);
    for (let sig = 1; p; sig++, p >>= 1n) if ((p & 1n) && !this.sigIgnored(t.proc, sig)) return true;
    return false;
  }
  pendingFor(t) {
    const p = t.pending & ~t.sigmask;
    return p ? p : 0n;
  }
  // The host ends the session: the wineserver saves the registry and exits
  // when it's told to (SIGTERM), and with it every program goes.
  stopSession() {
    const servers = [...this.procs.values()].filter((p) => !p.zombie && /(^|\/)wineserver$/.test(p.exe));
    if (!servers.length) { this.host.exit(0, this); return; }
    for (const p of servers) { p.endsSession = true; this.signalProcess(p, SIG.TERM); }
  }
  signalProcess(proc, sig, info) {
    if (proc.zombie || !sig) return;
    if (this.sigIgnored(proc, sig)) return;
    if (proc.actions[sig].handler === 0n || sig === SIG.KILL) {
      this.log(`[pid ${proc.pid}] killed by signal ${sig}`);
      this.killProcess(proc, sig);
      return;
    }
    const bit = 1n << BigInt(sig - 1);
    const ts = [...proc.threads.values()];
    const t = ts.find((x) => !(x.sigmask & bit) && x.retry) || ts.find((x) => !(x.sigmask & bit)) || ts[0];
    if (t) this.signalThread(t, sig, info);
  }
  signalThread(t, sig, info) {
    const proc = t.proc;
    if (proc.zombie || !sig || this.sigIgnored(proc, sig)) return;
    if (proc.actions[sig].handler === 0n || sig === SIG.KILL) {
      this.log(`[pid ${proc.pid}] killed by signal ${sig}`);
      this.killProcess(proc, sig);
      return;
    }
    const bit = 1n << BigInt(sig - 1);
    t.pending |= bit;
    (t.sigInfo || (t.sigInfo = new Map())).set(sig, info || { code: 0, pid: 0 });
    if (this.host.traceSig) this.log(`[sig] ${sig} -> tid ${t.tid}: ${t.sigmask & bit ? 'masked' : t.retry ? (t.noInterrupt ? 'parked, not interruptible' : 'parked: interrupt') : 'running: flag'} (in ${SYS_NAME[t.nr] || t.nr}${t.ntWait ? ', ntsync wait' + (t.ntWait.done ? ' done' : '') : ''})`);
    if (t.sigmask & bit) return;
    this.kick(t);
  }
  // Tells t there is a signal: interrupts its syscall, or flags its worker.
  kick(t) {
    const b32 = (SLOT_BASE + t.slot * SLOT_SIZE) >> 2;
    Atomics.store(this.k32, b32 + W_SIGPEND, 1);
    const fa = Atomics.load(this.k32, b32 + W_FUTEX);
    if (fa && t.proc.mm) Atomics.notify(new Int32Array(t.proc.mm.mem.buffer), fa >>> 2);
    if (ntHooks.shared) ntHooks.tap(t.slot); // (or asleep on Windows' objects: ntsync.js)
    if (t.retry && !t.dead && !t.noInterrupt) {
      const sig = lowestSig(this.pendingFor(t));
      const restart = RESTARTABLE.has(t.nr) && (t.proc.actions[sig].flags & BigInt(SA.RESTART)) !== 0n;
      const done = t.partial || 0; // (bytes a blocked send or receive has moved already: its result, net.js until)
      t.partial = 0;
      this.unblock(t);
      if (done) return this.deliver(t, big(done), false);
      this.deliver(t, restart ? null : big(-E.INTR), restart);
    }
  }
  // Builds a signal frame for the lowest deliverable signal and sends t to its
  // handler. result: the interrupted syscall's result (null: restart it, or
  // for REDIRECTED: the context in CPUState is already where to resume).
  deliver(t, result, restart) {
    const proc = t.proc, mm = proc.mm, dv = mm.dv, c = this.cpu(t), R = Kernel.R;
    const b32 = (SLOT_BASE + t.slot * SLOT_SIZE) >> 2;
    let sig;
    for (;;) {
      const p = this.pendingFor(t);
      if (!p) { Atomics.store(this.k32, b32 + W_SIGPEND, 0); return result === null && !restart ? this.reply(t, 0n, F_REDIRECT) : this.reply(t, result ?? 0n); }
      sig = lowestSig(p);
      t.pending &= ~(1n << BigInt(sig - 1));
      if (!this.sigIgnored(proc, sig)) break;
    }
    const act = proc.actions[sig], flags = Number(act.flags);
    const info = (t.sigInfo && t.sigInfo.get(sig)) || { code: 0, pid: 0 };
    if (this.host.traceSig) this.log(`[sig] ${sig} delivered to tid ${t.tid} (${restart ? 'restart ' : ''}${SYS_NAME[t.nr] || t.nr}, result ${result}), handler 0x${act.handler.toString(16)} flags 0x${act.flags.toString(16)}`);
    // the context to return to
    // (the RIP after the syscall is in RCX; int 0x80, 2 bytes too, leaves RCX alone)
    const rcx = t.nr >= X86.COMPAT ? c.rip() + 2n : c.get(R.RCX);
    let rip, rax;
    if (restart) { rip = rcx - 2n; rax = BigInt(t.nr); } // back to the syscall instruction, number in RAX
    else if (result === null) { rip = c.rip(); rax = c.get(R.RAX); } // a context set up already (rt_sigreturn, execve)
    else { rip = rcx; rax = BigInt.asUintN(64, result); }
    const oldMask = t.suspendMask !== undefined ? t.suspendMask : t.sigmask;
    t.suspendMask = undefined;
    // stack: below the red zone, or the alternate stack
    let sp = Number(c.get(R.RSP) & 0xffffffffn) - 128;
    const alt = t.altstack;
    if ((flags & SA.ONSTACK) && alt && !(alt.flags & 2)) {
      const lo = Number(alt.sp), hi = lo + Number(alt.size);
      if (!(sp > lo && sp <= hi)) sp = hi;
    }
    sp = (sp - 512) & ~63;
    const fp = sp; // FXSAVE area
    X86.saveFx(this, t, fp);
    const seg = X86.segments(this, t), efl = X86.eflags(this, t);
    sp = (sp - 128) & ~15;
    const si = sp;
    new Uint8Array(dv.buffer, si, 128).fill(0);
    dv.setInt32(si, sig, true);
    dv.setInt32(si + 8, info.code || 0, true);
    dv.setInt32(si + 16, info.pid || 0, true);
    dv.setInt32(si + 20, this.uid(), true);
    if (info.addr !== undefined) dv.setBigUint64(si + 16, info.addr, true); // (a fault: si_addr)
    sp = (sp - 936) & ~15;
    const uc = sp;
    new Uint8Array(dv.buffer, uc, 936).fill(0);
    if (alt) { dv.setBigUint64(uc + 16, alt.sp, true); dv.setInt32(uc + 24, alt.flags, true); dv.setBigUint64(uc + 32, alt.size, true); }
    const g = uc + 40;
    const order = [8, 9, 10, 11, 12, 13, 14, 15, R.RDI, R.RSI, R.RBP, R.RBX, R.RDX, R.RAX, R.RCX, R.RSP];
    order.forEach((r, i) => dv.setBigUint64(g + 8 * i, r === R.RAX ? rax : c.get(r), true));
    dv.setBigUint64(g + 8 * 16, rip, true);
    dv.setBigUint64(g + 8 * 17, BigInt(efl), true);
    dv.setUint16(g + 8 * 18, seg.selector('cs') || X86.USER_CS, true); // csgsfs: cs, gs, fs, ss
    dv.setUint16(g + 8 * 18 + 6, seg.selector('ss'), true);
    dv.setBigUint64(g + 8 * 23, BigInt(fp), true); // fpregs
    if (info.trapno !== undefined) { // (an instruction that trapped)
      dv.setBigUint64(g + 8 * 19, BigInt(info.err), true);
      dv.setBigUint64(g + 8 * 20, BigInt(info.trapno), true);
      if (info.trapno === 14) dv.setBigUint64(g + 8 * 22, info.addr, true); // (cr2)
    } else if (info.addr !== undefined) { // (a page fault: err (user, write), trapno 14, cr2)
      dv.setBigUint64(g + 8 * 19, info.write ? 6n : 4n, true);
      dv.setBigUint64(g + 8 * 20, 14n, true);
      dv.setBigUint64(g + 8 * 22, info.addr, true);
    }
    // the lazy flag state and NZCV in reserved1, so rt_sigreturn gives them back
    new Uint8Array(dv.buffer, uc + 232, 24).set(new Uint8Array(dv.buffer, t.tb + 0x40, 24));
    dv.setUint32(uc + 256, dv.getUint32(t.tb + this.cfg.nzcvAddr, true), true);
    dv.setUint32(uc + 260, efl, true); // (they're good as long as the handler leaves EFLAGS as it is)
    dv.setBigUint64(uc + 296, oldMask, true);
    // return address: the restorer (SA_RESTORER; musl always gives one)
    sp -= 8;
    if ((sp + 8) % 16) sp -= 8; // entry as after a call: (rsp + 8) % 16 == 0
    dv.setBigUint64(sp, act.restorer, true);
    t.sigmask = oldMask | act.mask | ((flags & SA.NODEFER) ? 0n : 1n << BigInt(sig - 1));
    t.sigmask &= ~((1n << 8n) | (1n << 18n));
    if (flags & SA.RESETHAND) proc.actions[sig] = { handler: 0n, flags: 0n, restorer: 0n, mask: 0n };
    c.set(R.RSP, sp);
    c.set(R.RDI, sig);
    c.set(R.RSI, si);
    c.set(R.RDX, uc);
    c.set(R.RAX, 0);
    c.setRip(act.handler);
    X86.clearDF(this, t);
    if (seg.selector('cs')) { // (the handler is 64-bit code; the other segments stay, as on Linux)
      seg.load('cs', X86.USER_CS);
      seg.load('ss', X86.USER_DS);
    }
    Atomics.store(this.k32, b32 + W_SIGPEND, this.pendingFor(t) ? 1 : 0);
    if (this.trace) this.log(`[${t.tid}] signal ${sig} -> handler 0x${act.handler.toString(16)} (resume 0x${rip.toString(16)})`);
    this.reply(t, 0n, F_REDIRECT);
  }
  // rt_sigreturn: the context at RSP (the restorer runs with RSP just past the return address).
  sigreturn(t) {
    const mm = t.proc.mm, dv = mm.dv, c = this.cpu(t), R = Kernel.R;
    const uc = Number(c.get(R.RSP) & 0xffffffffn);
    const g = uc + 40;
    const order = [8, 9, 10, 11, 12, 13, 14, 15, R.RDI, R.RSI, R.RBP, R.RBX, R.RDX, R.RAX, R.RCX, R.RSP];
    order.forEach((r, i) => c.set(r, dv.getBigUint64(g + 8 * i, true)));
    c.setRip(dv.getBigUint64(g + 8 * 16, true));
    const fp = Number(dv.getBigUint64(g + 8 * 23, true) & 0xffffffffn);
    if (fp) X86.loadFx(this, t, fp);
    new Uint8Array(dv.buffer, t.tb + 0x40, 24).set(new Uint8Array(dv.buffer, uc + 232, 24));
    dv.setUint32(t.tb + this.cfg.nzcvAddr, dv.getUint32(uc + 256, true), true);
    const efl = dv.getUint32(g + 8 * 17, true), seg = X86.segments(this, t), cs = dv.getUint16(g + 8 * 18, true);
    X86.setEflags(this, t, efl, efl === dv.getUint32(uc + 260, true)); // (not the same: the handler changed them)
    if (seg.selector('cs')) {
      seg.load('cs', cs | 3);
      seg.load('ss', dv.getUint16(g + 8 * 18 + 6, true) | 3);
      if (seg.code32(cs | 3)) for (let r = 0; r <= 8; r++) { // (back in 32-bit code: its registers' upper halves are clear, as in its units)
        if (r < 8) c.set(r, c.get(r) & 0xffffffffn);
        else c.setRip(c.rip() & 0xffffffffn);
      }
    }
    t.sigmask = dv.getBigUint64(uc + 296, true) & ~((1n << 8n) | (1n << 18n));
    return REDIRECTED;
  }

  uid() { return this.host.uid ?? 1000; }
  gid() { return this.host.gid ?? 1000; }

  // Advisory record locks (fcntl F_SETLK), per file.
  releaseLocks(proc, file) {
    if (!file.lockKey) return;
    const l = this.locks.get(file.lockKey);
    if (!l) return;
    const rest = l.filter((x) => x.proc !== proc);
    if (rest.length !== l.length) {
      this.locks.set(file.lockKey, rest);
      this.lockQ.wake(this);
    }
  }
}

const EXIT_THREAD = Symbol('exit thread');
const lowestSig = (m) => { let s = 1; while (!(m & 1n)) { m >>= 1n; s++; } return s; };
const REDIRECTED = Symbol('redirected');

function normPath(p) {
  const out = [];
  for (const s of p.split('/')) {
    if (!s || s === '.') continue;
    if (s === '..') out.pop();
    else out.push(s);
  }
  return '/' + out.join('/');
}

module.exports = { Kernel, Retry, Mm, GLOBAL, KUSER, File, HostFile, BufferFile, DevFile, ConsoleFile, PipeEnd, Pipe, UnixSocket, EventFd, EpollFile, WaitQueue,
  Thread, Process, KError, fail, BLOCK, EXIT_THREAD, REDIRECTED, normPath, pageUp, pageDown, addr, i32, u32, big,
  addr64, POLLIN, POLLOUT, POLLERR, POLLHUP, POLLNVAL, POLLPRI, POLLRDHUP, PAGE, LOW_RESERVED, ADDR_LIMIT, MMAP_BASE, TB_SIZE,
  ntHooks, SLOT_BASE, SLOT_SIZE, INPUT_RING, S_IDLE, S_REQ, S_DONE, S_BUSY, F_REDIRECT, F_EXIT, NR_FAULT, NR_STARTED, NR_SIGCHECK, W_SIGPEND, W_FUTEX, W_OCCUPIED };
