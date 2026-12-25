// Paged guest memory (docs/WEB_ENGINE.md): guest addresses from 4 GB up
// (the paged range) are 64 KB pages, each in a frame of the pool (a stretch
// of the flat wasm memory the kernel keeps for it), or in the store (the
// app's RAM when evicted; a JS map without one), or nowhere yet (zeros).
//
// Translated code reaches a page through its thread's TLB (64 entries of
// {u32 page, u32 frame} in its thread block, backend.h TLBAddr): a miss asks
// the kernel (NR_PAGEFAULT), which brings the page into a frame. A frame is
// only reused once no TLB can point at it: its entries are cleared first,
// and an eviction runs with every thread stopped (a freeze: snapshot.js).
'use strict';
const performance = globalThis.performance; // (see thread_core.js)

const PAGED_BASE = 2 ** 32;
const PAGED_LIMIT = 2 ** 36; // (64 GB of paged addresses)
// Mappings start 1 MB above it: flat code checks a base once per block and
// then trusts base + a displacement under 1 MB (backend.cpp CheckedBases)
const PAGED_FIRST = PAGED_BASE + 0x10_0000;
const PPAGE = 0x1_0000;
// (backend.h TLBAddr, TLBBits: the translator's, set by the kernel from its config: configureTLB)
const TLB = { addr: 0x1A_0000, bits: 10, entries: 2 << 10 };
function configureTLB(addr, bits) { TLB.addr = addr; TLB.bits = bits; TLB.entries = 2 << bits; }
// A page's set in a TLB: the top TLB.bits bits of page * 0x9E3779B1 (as
// backend.cpp's GuestAddr looks it up), so no stride of pages shares one. A
// set has 2 ways, entries 2 * set and 2 * set + 1 ({u32 page, u32 frame}):
// with one way and page ^ page >> 10, two pages 1025 apart in a render loop
// evicted each other 12 million times.
const tlbSlot = (page) => Math.imul(page, 0x9E3779B1) >>> (32 - TLB.bits);
// Puts page (its frame's wasm address) in a TLB (i32 index `at`): in way 0,
// the page there moving to way 1 (way 1's goes). The one moving is copied
// first, so a scan (evictUntracked) sees it throughout. -> its entry's index.
function tlbPut(i32, at, page, frame) {
  const e = at + 4 * tlbSlot(page);
  if (Atomics.load(i32, e) === page) { Atomics.store(i32, e + 1, frame); return e; }
  if (Atomics.load(i32, e + 2) === page) { Atomics.store(i32, e + 3, frame); return e + 2; }
  const p0 = Atomics.load(i32, e);
  if (p0) {
    Atomics.store(i32, e + 2, 0);
    Atomics.store(i32, e + 3, Atomics.load(i32, e + 1));
    Atomics.store(i32, e + 2, p0);
  }
  Atomics.store(i32, e, 0);
  Atomics.store(i32, e + 1, frame);
  Atomics.store(i32, e, page);
  return e;
}
// The page table, in the flat memory for the threads to read: an i32 per page
// of the paged range, its frame + 1 (0: not in a frame). A TLB miss on a page
// that's in a frame is filled by the thread from it (thread_core.js
// pageFault), without the kernel. The order that makes that safe against an
// eviction: the thread writes its TLB entry, then reads the table again (and
// backs off if it changed); the kernel clears the table entry, then looks at
// the TLBs (and puts it back if one has the page). All with Atomics.
const TABLE_PAGES = (PAGED_LIMIT - PAGED_BASE) / PPAGE, PAGE0 = PAGED_BASE / PPAGE;
// The direct table (translator option direct=1, backend.h DirectTable), in
// place of the TLBs: at TLB.direct, a u32 for each page below 64 GB, which
// translated code reads at every access:
//   frame       the page's wasm address (low bits 0): active. Flat memory's
//               pages are always (themselves)
//   frame | 1   resting: still in its frame, but whoever wants it says so
//               (thread_core.js directFill: a compare-exchange to frame)
//   1           not in memory (and page 0, a null pointer's)
// An eviction: the page rests; if it still does after GRACE_MS, a
// compare-exchange to 1 takes it. A thread that read the entry while it was
// active uses the address in the next few instructions, never across a call
// (backend.cpp), so by then it's done with it. The wait counts this worker's
// own time in steps of at most 5 ms: a suspended app wakes with none gone by.
const GRACE_MS = 20, DIRECT_LEN = 4 << 20;
// A page's seal: 16 bytes of its contents' hash, taken when it comes in from
// the store, which keeps what it has. Out again with the same one, it needn't
// be written: most of what a big game has above 4 GB is read, not changed, and
// a level's load wrote 28 GB to the phone's flash. ~4 us a page.
//   seal(page's address, its seal's): makes the seal -> 1: not what was there | 2: not all zeros
//   (func $mix (param $a v128) (param $w v128) (result v128) ;; a = rotl(a ^ w, 13) * odd numbers: every bit counts, bit 31 too
//    (local.set $a (v128.xor (local.get $a) (local.get $w)))
//    (i32x4.mul (v128.or (i32x4.shl (local.get $a) (i32.const 13)) (i32x4.shr_u (local.get $a) (i32.const 19)))
//      (v128.const i32x4 0x9E3779B1 0x85EBCA77 0xC2B2AE3D 0x27D4EB2F)))
//   seal: a, b, c, d from 1 to 16, 64 bytes at a time a = mix(a, w0) ... d = mix(d, w3), o |= w;
//    then a = mix(mix(mix(a, b), c turned by 4 bytes), d turned by 8)
const SEAL = 'AGFzbQEAAAABDQJgAnt7AXtgAn9/AX8CDQEBZQNtZW0CAwCAgAQDAwIAAQcIAQRzZWFsAAEKzgICLwAgACAB/VEhACAAQQ39qwEgAEET/a0B/VD9DLF5N553yuuFPa6ywi/r1Cf9tQELmwICBnsBf/0MAQAAAAIAAAADAAAABAAAACEC/QwFAAAABgAAAAcAAAAIAAAAIQP9DAkAAAAKAAAACwAAAAwAAAAhBP0MDQAAAA4AAAAPAAAAEAAAACEFIABBgIAEaiEIA0AgAiAA/QAEACIHEAAhAiAGIAf9UCEGIAMgAP0ABBAiBxAAIQMgBiAH/VAhBiAEIAD9AAQgIgcQACEEIAYgB/1QIQYgBSAA/QAEMCIHEAAhBSAGIAf9UCEGIABBwABqIgAgCEcNAAsgAiADEAAgBCAE/Q0EBQYHCAkKCwwNDg8AAQIDEAAgBSAF/Q0ICQoLDA0ODwABAgMEBQYHEAAhAiACIAH9AAQA/VH9UyAG/VNBAXRyIAEgAv0LBAAL';
function sealer(mem) {
  try {
    const bytes = Uint8Array.from(atob(SEAL), (c) => c.charCodeAt(0));
    return new WebAssembly.Instance(new WebAssembly.Module(bytes), { e: { mem } }).exports.seal;
  } catch (e) { return null; } // (every page is written, then)
}
function configureDirect(at) { TLB.direct = at || 0; }

class Pager {
  // frames: how many 64 KB frames the pool has (its footprint once used)
  constructor(k, mm, frames) {
    this.k = k;
    this.mm = mm;
    this.nframes = frames;
    const len = frames * PPAGE;
    const at = mm.findFree(len, PPAGE);
    if (at < 0) throw new Error(`pager: no room for ${frames} frames`);
    this.base = at;
    mm.ensure(at + len);
    mm.insert({ start: at, end: at + len, prot: 3, flags: 0x22, name: '[paged frames]', kernel: true, owner: 0 });
    // (the table, then a byte per frame: referenced since the clock last
    // passed it; set by faults, the kernel's own accesses and threads' TLB
    // fills (thread_core.js pageFault): second chance in evictUntracked)
    // (and each frame's seal, 16 bytes)
    const tlen = TABLE_PAGES * 4 + 17 * frames + 16, tat = mm.findFree(tlen, PPAGE);
    if (tat < 0) throw new Error('pager: no room for the page table');
    mm.ensure(tat + tlen);
    mm.insert({ start: tat, end: tat + tlen, prot: 3, flags: 0x22, name: '[paged table]', kernel: true, owner: 0 });
    this.table = tat;
    this.refs = tat + TABLE_PAGES * 4;
    this.seals = (this.refs + frames + 15) & ~15;
    this.sealed = new Uint8Array(frames); // (frame: its page is in the store too, as its seal says)
    this.frameOf = new Map(); // page -> frame
    this.pageOf = new Int32Array(frames).fill(-1); // frame -> page
    this.free = [];
    for (let f = frames - 1; f >= 0; f--) this.free.push(f);
    this.direct = TLB.direct || 0;
    if (this.direct) {
      const d0 = this.direct, d1 = d0 + DIRECT_LEN;
      if (mm.vmas.some((v) => v.start < d1 && v.end > d0)) throw new Error(`pager: the page table's place 0x${d0.toString(16)} is taken`);
      mm.ensure(d1);
      mm.insert({ start: d0, end: d1, prot: 3, flags: 0x22, name: '[page table]', kernel: true, owner: 0 });
      const t = new Uint32Array(mm.mem.buffer, d0, DIRECT_LEN >>> 2);
      t.fill(1);
      for (let p = 1; p < PAGE0; p++) t[p] = p * PPAGE;
      this.resting = []; // {f, page, at}, oldest first from restHead
      this.restHead = 0;
      this.rests = new Uint8Array(frames); // (frame: in resting)
      this.grace = 0;
      this.graceAt = performance.now();
      this.low = Math.max(16, frames >> 4); // (free frames to keep ready)
      this.reserve = Math.max(8, frames >> 6); // (the last ones, for the kernel's own accesses)
    }
    this.store = (k.host && k.host.pageStore) || new MapStore();
    this.seal = this.direct && this.store.keeps && !(k.host && k.host.pagedCheck) ? sealer(mm.mem) : null;
    this.clock = 0; // (where the next eviction looks first)
    this.pinned = new Set(); // pages never evicted (futex words: kernel.js pageFault)
    // (every frame is in a running thread's TLB: each thread's is cleared at
    // its next request, and faults wait: kernel.js request, pageFault)
    this.needFrames = false;
    this.stats = { faults: 0, zeroFills: 0, pageIns: 0, evicted: 0, dropped: 0 };
  }

  static isPaged(a) {
    return a >= PAGED_BASE;
  }

  frameAddr(f) {
    return this.base + f * PPAGE;
  }
  // (the direct table: frame f active for page; not in memory)
  activate(page, f) { Atomics.store(this.mm.u32, (this.direct >>> 2) + page, this.frameAddr(f)); }
  absent(page) { Atomics.store(this.mm.u32, (this.direct >>> 2) + page, 1); }
  // Is every thread done with what it read of the table before marks (each
  // thread's requests then)? One that has asked for something since is, and
  // one that waits, for the kernel or elsewhere (clearParkedTLBs), uses no
  // address now: so pages rested before marks needn't wait GRACE_MS.
  quiet(marks) {
    const k32 = this.k.k32;
    for (const t of this.k.threads.values()) {
      if (t.dead || t.tb === undefined || t.awaiting || !marks.has(t) || marks.get(t) !== (t.nreq || 0)) continue;
      const w = k32 && t.slot !== undefined ? Atomics.load(k32, ((256 + t.slot * 128) >> 2) + 19) : 0;
      if (w < 2 || w > 5) return false;
    }
    return true;
  }
  // Up to n frames freed: of the pages that have rested long enough, those
  // nobody woke; then as many more are put to rest as to have some ready.
  // (Like evictUntracked, for the direct table: nothing says a page is used
  // but its waking, so each goes to rest in turn, once the clock's passes have
  // counted its age down, which waking it raises)
  evictDirect(n) {
    const u32 = this.mm.u32, u8 = this.mm.u8, dt = this.direct >>> 2, now = performance.now(), h = this.k.host || {};
    this.grace += Math.min(now - this.graceAt, 5);
    this.graceAt = now;
    const out = this.store.putFrames && !h.pagedCheck && h.pagedBatch !== false ? [] : null, freed = [];
    let ok = null; // (the marks found quiet)
    while (this.restHead < this.resting.length && freed.length < n) {
      const r = this.resting[this.restHead];
      if (this.grace - r.at < GRACE_MS && r.marks !== ok) {
        if (!this.quiet(r.marks)) break;
        ok = r.marks;
      }
      this.restHead++;
      if (!this.rests[r.f] || this.pageOf[r.f] !== r.page) continue; // (dropped meanwhile)
      this.rests[r.f] = 0;
      const at = this.frameAddr(r.f);
      if (Atomics.compareExchange(u32, dt + r.page, (at | 1) >>> 0, 1) !== (at | 1) >>> 0) { this.stats.woken = (this.stats.woken || 0) + 1; continue; } // (awake again)
      const what = this.sealed[r.f] ? this.seal(at, this.seals + 16 * r.f) : this.zeros(at) ? 1 : 3;
      if (what & 2) {
        if (!(what & 1)) this.stats.clean = (this.stats.clean || 0) + 1; // (as the store has it)
        else {
          if (out) out.push(r.page, at);
          else this.putPage(r.page, u8.slice(at, at + PPAGE));
          this.stats.puts = (this.stats.puts || 0) + 1;
        }
      } else if (this.sealed[r.f]) this.store.dropRange(r.page, r.page + 1); // (zeros now: nothing to keep)
      this.sealed[r.f] = 0;
      this.frameOf.delete(r.page);
      this.pageOf[r.f] = -1;
      freed.push(r.f);
    }
    if (this.restHead > 256 && this.restHead * 2 > this.resting.length) { this.resting = this.resting.slice(this.restHead); this.restHead = 0; }
    if (out && out.length) {
      const tp = performance.now();
      this.store.putFrames(out, u8); // (before a frame is free to be used again)
      this.stats.putMs = (this.stats.putMs || 0) + performance.now() - tp;
      this.stats.batches = (this.stats.batches || 0) + 1;
    }
    for (const f of freed) this.release(f);
    const want = Math.max(this.low, 2 * n), rested = [];
    for (let tried = 0; tried < 16 * this.nframes && this.resting.length - this.restHead < want; tried++) {
      const f = this.clock, page = this.pageOf[f];
      this.clock = (this.clock + 1) % this.nframes;
      if (page < 0 || this.rests[f] || this.pinned.has(page)) continue;
      // (its age: 1 when it came in, more each time it was woken. At one bit
      // a game's busy pages went to rest every 2 s and were woken 1,250 times a
      // second in all, each an exit from the code that wanted one)
      if (u8[this.refs + f]) { u8[this.refs + f]--; continue; }
      Atomics.store(u32, dt + page, (this.frameAddr(f) | 1) >>> 0);
      this.rests[f] = 1;
      const r = { f, page, at: this.grace, marks: null };
      rested.push(r);
      this.resting.push(r);
    }
    if (rested.length) { // (after the last of them went to rest)
      const marks = new Map();
      for (const t of this.k.threads.values()) if (!t.dead && t.tb !== undefined) marks.set(t, t.nreq || 0);
      for (const r of rested) r.marks = marks;
    }
    this.stats.evicted += freed.length;
    return freed.length;
  }
  zeros(at) {
    const u32 = this.mm.u32;
    for (let j = at >>> 2, e = j + PPAGE / 4; j < e; j++) if (u32[j]) return false;
    return true;
  }
  // page's table entry: f + 1, or 0
  setEntry(page, v) {
    if (this.direct) return; // (its own table)
    Atomics.store(this.mm.i32, (this.table >>> 2) + (page - PAGE0), v);
  }
  // A frame that no page has now goes back to the free list. (host.pagedPoison:
  // it's filled with 0xAB and held back for a while first, so code still
  // using it through a stale TLB entry reads 0xABAB... and faults at it)
  release(f) {
    // (a frame freed twice would go to two pages: refused, and said)
    const isFree = this.isFree || (this.isFree = new Uint8Array(this.nframes));
    if (isFree[f]) {
      if ((this.doubleFrees = (this.doubleFrees || 0) + 1) <= 20) this.k.log(`[pager] BUG: frame ${f} freed twice (page ${this.pageOf[f]}): kept out`);
      return;
    }
    isFree[f] = 1;
    if (!this.k.host.pagedPoison) { this.free.push(f); return; }
    this.mm.u8.fill(0xAB, this.frameAddr(f), this.frameAddr(f) + PPAGE);
    (this.held || (this.held = [])).push(f);
    while (this.held.length > Math.max(16, this.nframes >> 5)) this.free.push(this.held.shift());
  }
  // Frames wanted: the page table's first word (page 0x10000, at 4 GB, which
  // nothing maps: PAGED_FIRST) counts these; a thread that sees it change at
  // its next TLB miss clears its TLB (thread_core.js pageFault). Without it a
  // running thread's TLB (2048 pages) could hold every frame, and a thread
  // needing one waited 10 s and died.
  bumpNeed() {
    Atomics.add(this.mm.i32, this.table >>> 2, 1);
  }
  // Whether some thread's TLB has page: only its set can (tlbSlot), way 0
  // or 1 (read with Atomics: see the table's order). (Not a Set of every
  // TLB's pages, as it was: 70 threads' 2048 entries for each eviction was
  // garbage by the hundred MB while a game touched a 3 GB buffer.)
  inTLB(page, i32 = this.mm.i32) {
    const s = 4 * tlbSlot(page);
    for (const t of this.k.threads.values()) {
      if (t.dead || t.tb === undefined) continue;
      const e = ((t.tb + TLB.addr) >>> 2) + s;
      if (Atomics.load(i32, e) === page || Atomics.load(i32, e + 2) === page) return true;
    }
    return false;
  }
  // The pages in some thread's TLB (read with Atomics: see the table's order)
  tlbPages() {
    const i32 = this.mm.i32, s = new Set();
    for (const t of this.k.threads.values()) {
      if (t.dead || t.tb === undefined) continue;
      const at = (t.tb + TLB.addr) >>> 2;
      for (let e = 0; e < TLB.entries; e++) {
        const tag = Atomics.load(i32, at + 2 * e);
        if (tag) s.add(tag >>> 0);
      }
    }
    return s;
  }

  // The wasm address of page's frame, bringing it in (from the store, or
  // zeros) if it has none: -1 if the pool is full (the caller evicts).
  // (host.pagedCheck: each stored page's hash, checked when it comes back:
  // what the store gives back must be what went in)
  hashOf(b) {
    const w = new Int32Array(b.buffer, b.byteOffset, b.length >> 2);
    let h = 0x811c9dc5 | 0;
    for (let i = 0; i < w.length; i++) h = Math.imul(h ^ w[i], 0x01000193);
    return h;
  }
  putPage(page, bytes) {
    this.store.put(page, bytes);
    if (this.k.host.pagedCheck) (this.sums || (this.sums = new Map())).set(page, this.hashOf(bytes));
  }
  checkBack(page, kept) {
    if (!this.sums) return;
    const want = this.sums.get(page);
    this.sums.delete(page);
    if (want === undefined) return;
    const bad = !kept ? 'is missing' : kept.length !== PPAGE ? `came back ${kept.length} bytes` : this.hashOf(kept) !== want ? 'came back different' : '';
    if (bad && (this.badSaid = (this.badSaid || 0) + 1) <= 20) this.k.log(`[pager] CHECK: page 0x${page.toString(16)} (address 0x${(page * PPAGE).toString(16)}) ${bad}`);
  }
  fault(page) {
    const f0 = this.frameOf.get(page);
    if (f0 !== undefined) {
      this.mm.u8[this.refs + f0] = 1;
      if (this.direct) this.activate(page, f0); // (woken, if it rested)
      return this.frameAddr(f0);
    }
    if (this.free.length <= (this.direct && !this.ownAccess ? this.reserve : 0)) return -1;
    const f = this.free.pop();
    if (this.isFree) this.isFree[f] = 0;
    const at = this.frameAddr(f), u8 = this.mm.u8;
    const tk = performance.now();
    let got;
    if (this.store.takeInto && !this.sums) { // (no copy in between: no garbage)
      got = this.store.takeInto(page, u8, at, !!this.seal) > 0;
      if (got && this.seal) { this.seal(at, this.seals + 16 * f); this.sealed[f] = 1; }
    }
    else {
      const kept = this.store.take(page);
      this.checkBack(page, kept);
      if (kept) u8.set(kept, at);
      got = !!kept;
    }
    this.stats.takeMs = (this.stats.takeMs || 0) + performance.now() - tk;
    if (got) {
      this.stats.pageIns++;
    } else {
      u8.fill(0, at, at + PPAGE); // (a reused frame: resident already)
      this.stats.zeroFills++;
    }
    this.frameOf.set(page, f);
    this.pageOf[f] = page;
    u8[this.refs + f] = 1;
    this.setEntry(page, f + 1);
    if (this.direct) this.activate(page, f);
    this.stats.faults++;
    return at;
  }

  // Pages of [lo, hi) (byte addresses in the paged range) are gone: unmapped,
  // or to read as zeros again (a new mapping, MADV_DONTNEED).
  // Only the whole pages inside go: of a page the range covers part of, just
  // those bytes are zeroed. (Wine decommits and unmaps 4 KB at a time: going
  // by whole 64 KB pages took the heap's live neighbours with them, and
  // a game's heap read garbage free-list pointers.)
  drop(lo, hi) {
    if (hi <= lo) return;
    const h0 = Math.floor(lo / PPAGE), t0 = Math.floor((hi - 1) / PPAGE);
    if (lo % PPAGE) this.zeroPart(lo, Math.min(hi, (h0 + 1) * PPAGE));
    if (hi % PPAGE && (t0 !== h0 || !(lo % PPAGE))) this.zeroPart(Math.max(lo, t0 * PPAGE), hi);
    const p0 = Math.ceil(lo / PPAGE), p1 = Math.floor(hi / PPAGE);
    if (p1 > p0) this.dropPages(p0, p1);
  }
  // [s, e), inside one page, reads as zeros (the page's other bytes stay)
  zeroPart(s, e) {
    const page = Math.floor(s / PPAGE), o0 = s - page * PPAGE, o1 = e - page * PPAGE;
    const f = this.frameOf.get(page);
    if (f !== undefined) {
      this.mm.u8.fill(0, this.frameAddr(f) + o0, this.frameAddr(f) + o1);
      return;
    }
    if (!this.store.has(page)) return; // (never written, or all zeros: nothing kept)
    const kept = this.store.take(page); // (in the store: changed there)
    this.checkBack(page, kept);
    if (!kept) return;
    kept.fill(0, o0, o1);
    this.putPage(page, kept);
  }
  dropPages(p0, p1) {
    const gone = [];
    // (a big range with few pages in it: go by what's there)
    if (p1 - p0 > this.frameOf.size) {
      for (const [page, f] of this.frameOf) if (page >= p0 && page < p1) gone.push([page, f]);
    } else {
      for (let page = p0; page < p1; page++) {
        const f = this.frameOf.get(page);
        if (f !== undefined) gone.push([page, f]);
      }
    }
    for (const [page] of gone) this.setEntry(page, 0); // (before the TLBs: see the table)
    if (this.direct) for (const [page, f] of gone) { this.absent(page); this.rests[f] = 0; }
    else if (gone.length) this.clearTLBs(new Set(gone.map(([page]) => page)));
    for (const [page, f] of gone) {
      this.pinned.delete(page);
      this.frameOf.delete(page);
      this.pageOf[f] = -1;
      this.sealed[f] = 0;
      this.release(f);
    }
    this.store.dropRange(p0, p1);
    if (this.sums) for (const p of [...this.sums.keys()]) if (p >= p0 && p < p1) this.sums.delete(p);
    this.stats.dropped += gone.length;
  }

  // Every thread's TLB entries for these pages (a Set), or all (null).
  clearTLBs(pages) {
    if (this.direct) return;
    const i32 = this.mm.i32;
    // (a few pages: only their sets, both ways; scanning every entry of every
    // thread's TLB for each munmap cost the kernel ~1 ms a time)
    if (pages && pages.size <= 64) {
      for (const t of this.k.threads.values()) {
        if (t.dead || t.tb === undefined) continue;
        const at = (t.tb + TLB.addr) >>> 2;
        for (const page of pages) {
          const e = at + 4 * tlbSlot(page);
          if (Atomics.load(i32, e) >>> 0 === page) Atomics.store(i32, e, 0);
          if (Atomics.load(i32, e + 2) >>> 0 === page) Atomics.store(i32, e + 2, 0);
        }
      }
      return;
    }
    for (const t of this.k.threads.values()) {
      if (t.dead || t.tb === undefined) continue;
      const at = (t.tb + TLB.addr) >>> 2;
      for (let e = 0; e < TLB.entries; e++) {
        const tag = Atomics.load(i32, at + 2 * e) >>> 0;
        if (tag && (!pages || pages.has(tag))) Atomics.store(i32, at + 2 * e, 0);
      }
    }
  }

  // Evicts up to n frames' pages to the store (every thread stopped: no TLB
  // entry may be in use), frames in no TLB first; all TLBs are cleared.
  evict(n) {
    if (this.direct) return this.evictDirect(n);
    const u32 = this.mm.u32, u8 = this.mm.u8;
    const inTLB = new Set();
    for (const t of this.k.threads.values()) {
      if (t.dead || t.tb === undefined) continue;
      const at = (t.tb + TLB.addr) >>> 2;
      for (let e = 0; e < TLB.entries; e++) if (u32[at + 2 * e]) inTLB.add(u32[at + 2 * e]);
    }
    let done = 0;
    for (let pass = 0; pass < 2 && done < n; pass++) {
      for (let i = 0; i < this.nframes && done < n; i++) {
        const f = (this.clock + i) % this.nframes, page = this.pageOf[f];
        if (page < 0 || this.pinned.has(page) || (pass === 0 && inTLB.has(page))) continue;
        const at = this.frameAddr(f);
        const w = new Uint32Array(this.mm.mem.buffer, at, PPAGE / 4);
        let nz = false;
        for (let j = 0; j < w.length; j++) if (w[j]) { nz = true; break; }
        if (nz) this.putPage(page, u8.slice(at, at + PPAGE)); // (all zero: nothing to keep)
        this.setEntry(page, 0);
        this.frameOf.delete(page);
        this.pageOf[f] = -1;
        this.release(f);
        done++;
      }
      this.clock = (this.clock + this.nframes / 4) % this.nframes;
    }
    this.clearTLBs(null);
    this.stats.evicted += done;
    return done;
  }

  // Copies guest bytes [a, a + n) of the paged range out (to) or in (from).
  read(a, n) {
    const out = new Uint8Array(n), u8 = this.mm.u8;
    for (let o = 0; o < n;) {
      const addr = a + o, off = addr % PPAGE, c = Math.min(n - o, PPAGE - off), page = Math.floor(addr / PPAGE);
      // (a page never written, neither here nor stored: zeros, and no frame
      // for it: the kernel reading a buffer the game hadn't touched took one,
      // evicting another, and dropped it again; ~6k zero fills a second in
      // a big game)
      if (!this.frameOf.has(page) && !this.store.has(page)) { this.stats.zeroReads = (this.stats.zeroReads || 0) + 1; o += c; continue; }
      const at = this.faultOrEvict(page);
      out.set(u8.subarray(at + off, at + off + c), o);
      o += c;
    }
    return out;
  }
  write(a, bytes) {
    const u8 = this.mm.u8, n = bytes.length;
    for (let o = 0; o < n;) {
      const addr = a + o, off = addr % PPAGE, c = Math.min(n - o, PPAGE - off);
      const at = this.faultOrEvict(Math.floor(addr / PPAGE));
      u8.set(bytes.subarray(o, o + c), at + off);
      o += c;
    }
  }
  // (inside a syscall: nothing runs translated code meanwhile on this
  // thread, but others may: an eviction here only takes frames no TLB has,
  // or only the TLBs of threads waiting on the kernel have)
  faultOrEvict(page) {
    if (this.direct) { // (may use the reserve; and if even that is gone, the grace passes here)
      this.ownAccess = true;
      try {
        let at = this.tryFault(page);
        for (const t0 = performance.now(); at < 0 && performance.now() - t0 < 1000;) at = this.tryFault(page);
        if (at < 0) throw new Error('pager: no frame free');
        return at;
      } finally { this.ownAccess = false; }
    }
    let at = this.tryFault(page);
    if (at < 0) throw new Error('pager: no frame free');
    return at;
  }
  // The same, -1 when every frame is in the TLB of a thread that's running
  // (the caller waits for them: needFrames, kernel.js pageFault).
  tryFault(page) {
    let at = this.fault(page);
    if (this.direct) {
      if (at >= 0 && this.free.length >= this.low) return at;
      this.evictDirect(Math.max(4, this.nframes >> 6));
      return at >= 0 ? at : this.fault(page);
    }
    if (at >= 0) return at;
    const n = Math.max(1, this.nframes >> 5);
    if (!this.evictUntracked(n)) {
      this.clearWaitingTLBs();
      this.evictUntracked(n);
    }
    return this.fault(page);
  }
  // A thread waiting for the kernel's answer runs no translated code until
  // it gets it: its TLB can go without a race (its next accesses miss).
  clearTLB(t) {
    if (this.direct) return;
    if (t.dead || t.tb === undefined) return;
    const i32 = this.mm.i32, at = (t.tb + TLB.addr) >>> 2;
    for (let e = 0; e < TLB.entries; e++) Atomics.store(i32, at + 2 * e, 0);
  }
  clearWaitingTLBs() {
    for (const t of this.k.threads.values()) if (t.awaiting) this.clearTLB(t);
    this.clearParkedTLBs();
  }
  // Threads waiting outside the kernel (a futex, a GPU call, a unit, a yield:
  // slot word 19, thread_core.js waitsAt) run no translated code until they're
  // back, so their TLBs can go too: blocked there, they held every frame and a
  // fault waited 10 s, then SIGSEGV. The word is marked | 0x100 while
  // this clears; back, the thread waits for the mark to go before it runs on.
  clearParkedTLBs() {
    const k32 = this.k.k32;
    if (!k32) return;
    for (const t of this.k.threads.values()) {
      if (t.dead || t.slot === undefined || t.tb === undefined || t.awaiting) continue;
      const at = ((256 + t.slot * 128) >> 2) + 19; // (kernel.js SLOT_BASE, SLOT_SIZE; thread_core.js W_WAITS)
      const w = Atomics.load(k32, at);
      if (w < 2 || w > 5) continue;
      if (Atomics.compareExchange(k32, at, w, w | 0x100) !== w) continue;
      this.clearTLB(t);
      Atomics.store(k32, at, w);
    }
  }
  // Evicts frames no thread's TLB has (so no translated code can be using
  // them, running or not): safe without stopping anyone. A candidate's table
  // entry goes first, then the TLBs are read (see the table's order).
  evictUntracked(n) {
    const h = this.k.host || {}, u8 = this.mm.u8, refs = this.refs, out = this.store.putFrames && !h.pagedCheck && h.pagedBatch !== false ? [] : null, second = h.pagedSecondChance !== false;
    let done = 0, tried = 0;
    // (a frame already taken as a candidate in this call: the scan can go
    // round twice, and the frame keeps its page till the candidates are
    // done with; taken again, it was released twice and then given to two
    // pages, which overwrote each other: "2106 of 2048 frames used" and
    // and 97, where hashing every GPU buffer kept nearly every frame referenced)
    const taken = this.candMark || (this.candMark = new Uint8Array(this.nframes));
    const marked = [];
    // (twice round at most: the first pass may only clear referenced bits)
    while (tried < 2 * this.nframes && !done) {
      const cands = [];
      for (; tried < 2 * this.nframes && cands.length < n; tried++) {
        const f = (this.clock + tried) % this.nframes, page = this.pageOf[f];
        if (page < 0 || this.pinned.has(page) || taken[f]) continue;
        if (second && u8[refs + f]) { u8[refs + f] = 0; this.stats.secondChances = (this.stats.secondChances || 0) + 1; continue; } // (used lately: next time round)
        this.setEntry(page, 0);
        cands.push(f);
        taken[f] = 1;
        marked.push(f);
      }
      const i32 = this.mm.i32;
      for (const f of cands) {
        const page = this.pageOf[f];
        if (this.inTLB(page, i32)) {
          this.setEntry(page, f + 1);
          continue;
        }
        const at = this.frameAddr(f);
        const w = new Uint32Array(this.mm.mem.buffer, at, PPAGE / 4);
        const ts = performance.now();
        let nz = false;
        for (let j = 0; j < w.length; j++) if (w[j]) { nz = true; break; }
        const tp = performance.now();
        if (nz) {
          if (out) out.push(page, at); // (sent together below, from the frame: it isn't reused before)
          else this.putPage(page, u8.slice(at, at + PPAGE));
          this.stats.puts = (this.stats.puts || 0) + 1;
        }
        this.stats.scanMs = (this.stats.scanMs || 0) + tp - ts;
        this.stats.putMs = (this.stats.putMs || 0) + performance.now() - tp;
        this.frameOf.delete(page);
        this.pageOf[f] = -1;
        this.release(f);
        done++;
      }
    }
    for (const f of marked) taken[f] = 0;
    if (out && out.length) { // (one request for the lot: each costs a round trip to the app)
      const tp = performance.now();
      this.store.putFrames(out, u8);
      this.stats.putMs = (this.stats.putMs || 0) + performance.now() - tp;
      this.stats.batches = (this.stats.batches || 0) + 1;
    }
    // (by the evicted count, not past every frame looked at: so the next scan
    // goes over frames whose referenced bits this one just cleared, and second
    // chances count for little. Going on from the
    // last frame looked at livelocked build/test/pagedchase (4 threads, 16 MB
    // of frames: every frame in some thread's TLB), which this finishes in
    // 38 s: see the handoff before changing it)
    this.clock = (this.clock + done + 1) % this.nframes;
    this.stats.evicted += done;
    return done;
  }

  info() {
    const s = this.stats;
    return (this.needFrames ? '(waiting for frames) ' : '') + `paged: ${this.frameOf.size} of ${this.nframes} frames used (${this.pinned.size} pinned), ${this.store.size()} pages stored; ${s.faults} faults (${s.zeroFills} zero, ${s.pageIns} in), ${s.evicted} evicted, ${s.dropped} dropped; store take ${(s.takeMs || 0).toFixed(0)} ms, put ${s.puts || 0} (${s.clean || 0} more as they were) ${(s.putMs || 0).toFixed(0)} ms, zero scans ${(s.scanMs || 0).toFixed(0)} ms; ${s.batches || 0} batches, ${s.secondChances || 0} second chances,${this.direct ? ` ${this.free.length} free, ${this.resting.length - this.restHead} resting, ${s.woken || 0} woken,` : ''} ${s.zeroReads || 0} zero pages read without a frame` + (this.store.info ? `; ${this.store.info()}` : '');
  }
}

// The store without the app: evicted pages in this worker's memory (for
// tests; on the phone the app keeps them, where WebContent's limit isn't).
class MapStore {
  constructor() {
    this.m = new Map();
  }
  put(page, bytes) {
    this.m.set(page, bytes);
  }
  take(page) {
    const b = this.m.get(page);
    if (b) this.m.delete(page);
    return b || null;
  }
  putFrames(list, mem8) {
    for (let i = 0; i < list.length; i += 2) this.m.set(list[i], mem8.slice(list[i + 1], list[i + 1] + 0x1_0000));
  }
  // (keep: the page stays here as well, until it's put again or dropped)
  get keeps() { return true; }
  takeInto(page, mem8, at, keep) {
    const b = keep ? this.m.get(page) : this.take(page);
    if (b) mem8.set(b, at);
    return b ? b.length : 0;
  }
  has(page) {
    return this.m.has(page);
  }
  dropRange(p0, p1) {
    if (p1 - p0 > this.m.size) {
      for (const k of [...this.m.keys()]) if (k >= p0 && k < p1) this.m.delete(k);
    } else {
      for (let p = p0; p < p1; p++) this.m.delete(p);
    }
  }
  size() {
    return this.m.size;
  }
}

module.exports = { Pager, MapStore, PAGED_BASE, PAGED_FIRST, PAGED_LIMIT, PPAGE, TLB, configureTLB, configureDirect, tlbSlot, tlbPut };
