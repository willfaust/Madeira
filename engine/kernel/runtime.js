// Dispatcher for FEX-translated wasm units. The host provides:
//   host.mem                 WebAssembly.Memory holding guest memory and CPU state
//   host.translate(rip32)    -> Uint8Array (a wasm module exporting run() -> i32), or null
//   host.translateRegion(Uint32Array of rip32s) -> Uint8Array or null (optional)
//   host.now()               -> milliseconds
//   host.dispatcher          optional Uint8Array: the wasm dispatcher module
//   host.dispatchBase/Bits   its RIP -> table-index hash (must match the backend)
//   host.hotAddr/hotThreshold  region profiling (must match the backend; 0 = off)
//   host.unitCounterBase/Bits  the units' own entry counters (BackendConfig)
//   host.codeBudget          wasm bytes of live code before a full flush (JSC
//                            stops JIT-compiling for good past ~160 MB)
//   host.csAt, segTablesAt   optional (a guest with 32-bit and 64-bit code):
//                            CPUState's CS selector and segment tables
//   host.epoch               optional Int32Array: when [0] changes, the next
//                            miss (or newEpoch()) drops all the code
// Async mode (host.translateAsync(rip), host.translateRegionAsync(rips, profile),
// each -> Promise of { module: WebAssembly.Module, bytes: size, slot? } or
// null; profile: { successors(rip), callSites() } from the dispatcher's
// tables, slot: the table slot the translator picked for a unit): the code
// comes from elsewhere, e.g. compiled once by a translator thread and posted
// to every guest-thread worker, which then share it. Needs JSPI: the units'
// hot() import suspends the wasm stack while its region is on the way. Use
// runAsync() instead of run().
// Guest RIPs are the low 32 bits of the guest address window.
(function (G) {
  'use strict';

  const ENTRY = 64, SUCCESSORS = 12, MAX_REGION = 24;

  // Views of all of a guest memory (of.mem), made once and again when it has
  // grown. A new one at every use was garbage, some 100,000 a second in a
  // game: its engine gives the memory back late, and what iOS hasn't taken yet
  // fills the phone (1.4 GB a minute into a big game, beside 1.3 in use).
  function memViews(of) {
    let b = null, u8, dv, u32, i32;
    const look = () => {
      const now = of.mem.buffer;
      if (now === b) return;
      b = now; u8 = new Uint8Array(b); dv = new DataView(b); u32 = new Uint32Array(b); i32 = new Int32Array(b);
    };
    return { get u8() { look(); return u8; }, get dv() { look(); return dv; }, get u32() { look(); return u32; }, get i32() { look(); return i32; } };
  }

  let hashWas = null; // (rehash's copy, one for all threads of the worker: it's done with before anything else runs)
  function createRuntime(host) {
    const gv = memViews(host);
    const cache = new Map();
    const table = new WebAssembly.Table({ element: 'anyfunc', initial: 256 });
    const stats = { units: 0, wasmBytes: 0, translateMs: 0, compileMs: 0, jsDispatches: 0, misses: 0, regions: 0, regionUnits: 0, flushes: 0 };
    const codeBudget = host.codeBudget || Infinity;
    let liveBytes = 0; // wasm bytes of the code the table holds
    const unitBytes = new Map(); // rip -> its unit's wasm bytes, while that unit is live
    // The dispatcher calls hot(rip) when a unit (or a unit's call site) gets hot.
    let hotBusy = false;
    const hotQueue = [];
    const asyncMode = !!host.translateAsync;
    const hotSync = (rip) => {
      rip >>>= 0;
      if (!profiling || inRegion.has(rip)) return;
      hotQueue.push(rip);
      if (hotBusy) return; // compiling already: picked up by the loop below
      hotBusy = true;
      try {
        while (hotQueue.length) {
          const r = hotQueue.shift();
          if (!inRegion.has(r) && cache.has(r)) formRegion(r);
        }
      } finally {
        hotBusy = false;
      }
    };
    // host.regionAfterMs: a young thread (a process starting up: mostly code
    // it runs once) makes no regions yet; the unit's counter starts over, so
    // it gets another chance once the thread is older.
    const bornAt = host.now();
    const unitDelta = new Map(); // rip -> how far its (relocatable) unit's code moved
    let asked = null; // (host.regionStart: the unit whose region is being made, and its code then)
    function takeRegion() {
      const d = host.regionPoll();
      if (!d) return;
      const a = asked;
      asked = null;
      // (only if that unit is still what it was: not gone, not translated again in another mode)
      if (d.r && a && cache.get(a.rip) === a.f && !inRegion.has(a.rip) && modeOf(a.rip) <= d.mode) installRegion(d.rips, d.r.module, d.r.bytes, d.r.reloc, d.mode);
      else {
        stats.regionsLate = (stats.regionsLate || 0) + 1;
        if (d.lost && a && cache.get(a.rip) === a.f) { hotTimes.set(a.rip, (host.regionHot || 1) - 1); recount(a.rip); } // (asked for again)
      }
    }
    const hotTimes = new Map(); // rip -> how often it reached the threshold (host.regionHot)
    function recount(rip) { // (its counter starts over)
      if (!host.unitCounterBase) return;
      // the counter the unit was compiled with: picked by the RIP it was compiled at
      const orig = (rip - (unitDelta.get(rip) || 0)) >>> 0, cbits = host.unitCounterBits || 14;
      const at = host.unitCounterBase + tbOff + 4 * ((Math.imul(orig, 0x9E3779B1) >>> 0) >>> (32 - cbits));
      gv.dv.setUint32(at, 0, true);
    }
    function tooYoung(rip) {
      if (!host.regionAfterMs || host.now() - bornAt >= host.regionAfterMs) return false;
      if (unitDelta.has(rip)) recount(rip);
      return true;
    }
    // Async: the wasm stack waits (JSPI) for the region, which is then
    // installed before the unit that got hot carries on.
    const hotAsync = async (rip) => {
      rip >>>= 0;
      // (a dispatch missed: host.missAddr; 3, its entry's table slot was
      // empty: said, the entry goes, and the unit comes back like a miss)
      const miss = missAt ? gv.dv.getUint32(missAt, true) : 0;
      if (miss === 1 || miss === 3) {
        if (miss === 3) {
          stats.emptySlots = (stats.emptySlots || 0) + 1;
          if (host.warn && (stats.emptySlots <= 10 || stats.emptySlots % 1000 === 0)) {
            const dv = gv.dv, e = entryOf(dv, rip), idx = dv.getUint32(e, true) === rip ? dv.getUint32(e + 4, true) : -1;
            host.warn(`dispatch found an empty table slot for 0x${rip.toString(16)} (${stats.emptySlots} so far): entry's slot ${idx}, unit slot ${unitSlot.get(rip)}, installed ${cache.has(rip)}, mode ${modeOf(rip)}, slot tag ${idx >= 0 && idx < slotTagCount ? dv.getUint32(slotTagBase + 4 * idx, true).toString(16) : '-'}`);
          }
          removeUnits(new Set([rip]), true);
        }
        const ok = await missed(rip);
        gv.dv.setUint32(missAt, ok ? 2 : 0, true);
        return;
      }
      if (asked) takeRegion();
      if (!profiling || inRegion.has(rip) || !cache.has(rip) || !host.translateRegionAsync || tooYoung(rip)) return;
      if (!regionable(rip)) return; // (never of slow units)
      // (host.regionHot: the threshold this many times over before it gets a
      // region: at 100 runs everything a level's load runs did, and their
      // code took WebContent past its 2 GB)
      if (host.regionHot > 1) {
        const n = (hotTimes.get(rip) || 0) + 1;
        if (n < host.regionHot) { hotTimes.set(rip, n); recount(rip); return; }
        hotTimes.delete(rip);
      }
      const rips = regionRips(rip);
      // (one that has a paged unit is paged all through: its accesses go by the
      // TLB, ~8% on flat memory, and none of it leaves to be made again, which
      // took a flat region apart: see pagedExit)
      const mode = modeOf(rip) === MODE32 ? MODE32 : rips.some((x) => modeOf(x) === 1) ? 1 : 0;
      if (host.regionStart) { // (made meanwhile, installed by takeRegion; busy with another: this one gets hot again)
        if (host.regionStart(rips, profile, mode)) asked = { rip, f: cache.get(rip) };
        else { hotTimes.set(rip, (host.regionHot || 1) - 1); recount(rip); }
        return;
      }
      const t0 = host.now();
      const r = await host.translateRegionAsync(new Uint32Array(rips), profile, mode);
      stats.translateMs += host.now() - t0;
      if (r) installRegion(rips, r.module, r.bytes, r.reloc, mode);
    };
    const hot = asyncMode ? new WebAssembly.Suspending(hotAsync) : hotSync;
    // A dispatch that missed waits here for its unit, its callers' frames
    // intact (else each of their return addresses would need a unit of its
    // own); false: it unwinds instead, as when the code has to be flushed
    // first (only with no units on the stack) or can't be translated.
    const missAt = asyncMode && host.missAddr ? host.missAddr + (host.threadBase || 0) : 0;
    const why = (k) => { stats.unwound = stats.unwound || {}; stats.unwound[k] = (stats.unwound[k] || 0) + 1; return false; };
    async function missed(rip) {
      if (rip === PAGED_EXIT) return why('paged');
      if (host.epoch && Atomics.load(host.epoch, 0) !== epochSeen) return why('epoch');
      noteMode(rip);
      maybeEvict();
      let r = modules.get(mkey(rip)) || fromPack(mkey(rip));
      if (r && victims.delete(mkey(rip))) stats.victimHits = (stats.victimHits || 0) + 1;
      if (!r) {
        const t0 = host.now();
        r = await host.translateAsync(rip, modeOf(rip));
        stats.translateMs += host.now() - t0;
        if (!r) return why('untranslated');
        if (r.bundle) openBundle(r);
        if (!r.pack) modules.set(mkey(rip), r);
      }
      if (liveBytes + r.bytes > codeBudget) return why('budget');
      if (entries >= maxEntries) return why('full');
      stats.misses++;
      stats.waitedMisses = (stats.waitedMisses || 0) + 1;
      await place(rip, r);
      return true;
    }
    // What the dispatcher saw, for a translator that can't read our memory:
    // the successors recorded for a unit, and the call sites' targets.
    const callSiteBits = host.callSiteBits || 12;
    const profile = {
      // (into w, a Uint32Array, from `at` on: how many, then each -> where it ended)
      successors(rip, w, at) {
        const u32 = gv.u32, e = entryOf(gv.dv, rip) >>> 2, n = at++;
        if (u32[e] === rip) for (let k = 0; k < SUCCESSORS && u32[e + 4 + k] !== 0; k++) w[at++] = u32[e + 4 + k];
        w[n] = at - n - 1;
        return at;
      },
      // (how many sites, then each one's return address, how many targets, the targets)
      callSites(w, at) {
        const u32 = gv.u32, base = ((host.callSiteBase || 0x120000) + tbOff) >>> 2, n = at++;
        w[n] = 0;
        for (let e = base, end = base + (8 << callSiteBits); e < end; e += 8) {
          if (u32[e] === 0 || u32[e + 4] === 0) continue;
          w[n]++;
          w[at++] = u32[e];
          const m = at++;
          for (let k = 4; k < 8; k++) if (u32[e + k]) w[at++] = u32[e + k];
          w[m] = at - m - 1;
        }
        return at;
      },
      maxWords: 2 + (6 << callSiteBits), // (callSites', at most; successors': SUCCESSORS + 1)
      maxSuccessors: SUCCESSORS,
    };
    const inRegion = new Set();
    // Units call dispatch (with their register arguments); JS calls enter,
    // which moves those registers between CPUState and wasm values.
    // Threads: each thread's Sys area (CPUState, dispatcher tables) is at
    // host.threadBase, which the modules import as e.tb when built for it.
    const tb = host.threadBase === undefined ? undefined : new WebAssembly.Global({ value: 'i32', mutable: false }, host.threadBase);
    const tbOff = host.threadBase || 0;
    const getenv_paged_debug = !!host.pagedDebug;
    // rep stos / rep movs of a slow unit (paged memory): each element's
    // bytes through host.pxlat (the wasm address of a guest address, flat or
    // paged); forward runs a page at a time.
    const at8 = (a, size) => host.pxlat(a, size);
    // (an element's bytes, split where they cross into the next page)
    function putBytes(u8, a, b, n) {
      const first = Math.min(n, 0x10000 - Number(BigInt.asUintN(64, a) & 0xffffn));
      u8.set(b.subarray(0, first), at8(a, first));
      if (first < n) u8.set(b.subarray(first, n), at8(a + BigInt(first), n - first));
    }
    function getBytes(u8, a, out, n) {
      const first = Math.min(n, 0x10000 - Number(BigInt.asUintN(64, a) & 0xffffn));
      let w = at8(a, first);
      out.set(u8.subarray(w, w + first));
      if (first < n) {
        w = at8(a + BigInt(first), n - first);
        out.set(u8.subarray(w, w + n - first), first);
      }
    }
    // (a write's page: pxlat's flag for a store)
    const atW = (a) => host.pxlat(a, 0x101);
    // (the fill's bytes repeated, as far as any fill needed them so far, for
    // the last element: patLen of them)
    let fillPat = null, patLen = 0, patV = -1n, patSize = 0;
    function pagedFill(a, v, n, size, dir) {
      const u8 = gv.u8;
      v = BigInt.asUintN(8 * size, v);
      const len = n * BigInt(size);
      if (dir > 0n) {
        // forward: a page's piece at a time, a byte repeated (what nearly all
        // are: memset) by the engine's fill, else from the element pattern at
        // the right phase (an element split across two pages comes out whole).
        // (The pattern was made anew for every fill, 64 KB of it: 63 us for
        // 300 bytes)
        const byte = Number(v & 0xffn), same = size === 1 || v === BigInt.asUintN(8 * size, BigInt(byte) * 0x0101010101010101n);
        if (!same) {
          const need = Math.min(0x10000, Number(len < 0x10000n ? len : 0x10000n)) + 8;
          if (!fillPat) fillPat = new Uint8Array(0x10000 + 8);
          if (patV !== v || patSize !== size) { patLen = 0; patV = v; patSize = size; }
          if (patLen < need) {
            const bytes = new Uint8Array(8);
            new DataView(bytes.buffer).setBigUint64(0, v, true);
            for (let i = patLen; i < need; i++) fillPat[i] = bytes[i % size];
            patLen = need;
          }
        }
        for (let o = 0n; o < len;) {
          let c = len - o;
          const room = 0x10000n - ((a + o) & 0xffffn);
          if (room < c) c = room;
          const cn = Number(c), w = atW(a + o);
          if (same) u8.fill(byte, w, w + cn);
          else { const phase = Number(o % BigInt(size)); u8.set(fillPat.subarray(phase, phase + cn), w); }
          o += c;
        }
        return;
      }
      const step = -BigInt(size), bytes = new Uint8Array(8);
      new DataView(bytes.buffer).setBigUint64(0, v, true);
      for (let i = 0n; i < n; i++) putBytes(u8, a + i * step, bytes, size);
    }
    // (one buffer for every copy: a new 64 KB one for each, whatever its size,
    // was ~600 MB/s of garbage in big loads, up to 9,000 copies a second)
    const copyTmp = new Uint8Array(0x10000);
    function pagedCopy(d, s, n, size, dir) {
      if (host.log && getenv_paged_debug) host.log(`pmemcpy d=${d.toString(16)} s=${s.toString(16)} n=${n} size=${size} dir=${dir}`);
      const u8 = gv.u8, len = n * BigInt(size);
      // (forward with no overlap ahead of the source: whole pieces a page at a time)
      // (through a copy: the source's frame is only good until the next
      // translation, which may take its TLB slot)
      const tmp = copyTmp;
      if (dir > 0n && (d <= s || d >= s + len)) {
        for (let o = 0n; o < len;) {
          const room = (x) => 0x10000n - ((x + o) & 0xffffn);
          let c = len - o;
          if (room(d) < c) c = room(d);
          if (room(s) < c) c = room(s);
          const cn = Number(c), from = at8(s + o, 1);
          tmp.set(u8.subarray(from, from + cn));
          u8.set(tmp.subarray(0, cn), atW(d + o));
          o += c;
        }
        return;
      }
      const step = BigInt(size) * (dir < 0n ? -1n : 1n);
      for (let i = 0n; i < n; i++) {
        getBytes(u8, s + i * step, tmp, size);
        putBytes(u8, d + i * step, tmp, size);
      }
    }
    const dex = host.dispatcher
      ? new WebAssembly.Instance(host.dispatcher instanceof WebAssembly.Module ? host.dispatcher : new WebAssembly.Module(host.dispatcher),
        { e: tb ? { mem: host.mem, tbl: table, hot, tb } : { mem: host.mem, tbl: table, hot } }).exports : null;
    const dispatch = dex ? dex.dispatch : null, enter = dex ? dex.enter || dex.dispatch : null;
    // Units call back into the dispatcher for guest calls; without the wasm
    // dispatcher a JS version stands in.
    // The guest's syscall instruction: host.syscall(number, a0..a5) as BigInts
    // -> BigInt, falling back to a few Linux calls here (others: -ENOSYS).
    const syscall = (n, a0, a1, a2, a3, a4, a5) => {
      if (host.syscall) {
        const r = host.syscall(n, a0, a1, a2, a3, a4, a5);
        if (r !== undefined) return r;
      }
      switch (Number(n)) {
        case 1: { // write(fd, buf, len): to host.log
          const len = Number(a2), p = Number(a1 & 0xffffffffn);
          if (host.log) host.log(new TextDecoder().decode(gv.u8.slice(p, p + len)));
          return a2;
        }
        case 24: return 0n; // sched_yield
        case 39: case 186: return 1n; // getpid, gettid
        case 201: return BigInt(Math.floor(Date.now() / 1000)); // time
        default: return -38n; // ENOSYS
      }
    };
    // e.syswait: the result of a syscall that host.syscall said was pending
    // (SYSCALL_PENDING, backend.h SyscallWait): host.syswait's promise, the
    // unit suspended (JSPI) meanwhile, so its worker runs its other threads
    const syswait = host.syswait && asyncMode ? new WebAssembly.Suspending(host.syswait) : () => { throw new Error('syswait: no syscall pending'); };
    let pfill = () => 0; // (set where the TLB's place is known, below)
    const imports = {
      e: {
        syscall,
        pfill: (a, info) => pfill(a, info), // (a paged unit's TLB miss: backend.h PagedFill)
        pcross: () => pcross(), // (a group of accesses across a page: backend.h GroupExit)
        far: (rip) => farTo(rip >>> 0), // (a far transfer: 32-bit to 64-bit code, or back)
        pexit: () => pagedExit() | 0, // (a paged exit, its callers' frames kept: backend.h ExitInPlace)
        syswait,
        pause: host.pause || (() => 0), // (x86 PAUSE: 1 to let the worker's other threads run, through syswait)
        // (paged memory, backend.h Paged: the wasm address of a guest address at or above 4 GB)
        pxlat: host.pxlat || ((a) => { throw new Error(`pxlat: no pager for 0x${BigInt.asUintN(64, a).toString(16)}`); }),
        pflush: host.pflush || (() => {}),
        // (a slow unit's rep stos / rep movs over paged memory: see pagedFill, pagedCopy)
        pmemset: (a, v, n, size, dir) => { stats.pmemset = (stats.pmemset || 0) + 1; stats.pmemBytes = (stats.pmemBytes || 0) + Number(n) * size; return pagedFill(a, v, n, size, dir); },
        pmemcpy: (d, s, n, size, dir) => { stats.pmemcpy = (stats.pmemcpy || 0) + 1; stats.pmemBytes = (stats.pmemBytes || 0) + Number(n) * size; return pagedCopy(d, s, n, size, dir); },
        mem: host.mem,
        tbl: table, // for the units' call inline caches
        hot,        // units report reaching the hot threshold
        ...(tb ? { tb } : {}),
        dispatch: dispatch || jsDispatch,
        // rdtsc: nanoseconds since the runtime started; rdrand: Math.random.
        cycles: host.cycles || (() => BigInt(Math.floor(host.now() * 1e6))),
        rdrand: host.rdrand || (() => BigInt.asIntN(64, BigInt(Math.floor(Math.random() * 2 ** 32)) << 32n | BigInt(Math.floor(Math.random() * 2 ** 32)))),
        // x87 transcendentals in reduced (double) precision, as FEX's fallbacks
        sin: Math.sin,
        cos: Math.cos,
        tan: Math.tan,
        atan2: Math.atan2,
        f2xm1: (x) => Math.expm1(x * Math.LN2),
        fyl2x: (x, y) => y * Math.log2(x),
        fyl2xp1: (x, y) => y * Math.log2(1 + x),
        fscale: (x, y) => (x === 0 ? x : x * Math.pow(2, Math.trunc(y))),
        fprem: (x, y) => x % y,
        fprem1: (x, y) => {
          // IEEE remainder: quotient rounded to nearest, ties to even
          if (!Number.isFinite(y) && Number.isFinite(x)) return x;
          const q = x / y, n = Math.round(q);
          const even = Math.abs(q - Math.trunc(q)) === 0.5 ? 2 * Math.round(q / 2) : n;
          const r = x - even * y;
          return r === 0 ? x * 0 : r; // a zero keeps x's sign
        },
      },
    };
    // Region code is done being profiled: its calls skip the call-site profile.
    const regionImports = dex && dex.dispatchnp ? { e: Object.assign({}, imports.e, { dispatch: dex.dispatchnp }) } : imports;
    function jsDispatch(rip, stop) {
      rip >>>= 0; stop >>>= 0;
      while (rip !== stop) {
        const f = cache.get(rip);
        if (f === undefined) return rip; // untranslated: unwind to run()
        rip = f() >>> 0;
        stats.jsDispatches++;
      }
      return rip;
    }
    const bits = host.dispatchBits || 14, mask = (1 << bits) - 1, base = (host.dispatchBase || 0x20000) + tbOff;
    const hotAddr = host.hotAddr || 0, profiling = !!(dispatch && host.hotThreshold && (host.translateRegion || host.translateRegionAsync));
    // u32 RIP per table slot, which call inline caches check before calling the slot
    const slotTagBase = (host.slotTagBase || 0) + tbOff, slotTagCount = host.slotTagCount || 0;
    let nextIndex = 1;
    // host.compactSlots: the table is indexed by this thread's own numbering of
    // the translator's slots (the order it meets them), not by the slots, which
    // count every unit of every process: each thread's table grew to the highest
    // one, ~41 bytes an entry in JSC, 5-10 MB a thread once a game had 100k+
    // units. Units' inline caches get the local index through e.s<i>; regions
    // have slots built in, so they're off with this.
    const localOf = new Map();
    const local = (slot) => {
      if (!host.compactSlots || !slot) return slot;
      let l = localOf.get(slot);
      if (l === undefined) localOf.set(slot, (l = localOf.size + 1));
      return l;
    };
    // The hash is open addressing: a probe for a RIP it doesn't hold stops at
    // an empty entry, so it must never fill up. Past 3/4 full, the tables
    // are reset (keeping the compiled modules, in async mode, to reinstall
    // from).
    let entries = 0;
    // (host.dispatchShiftAddr: the part in use, hbits of the table's bits,
    // starts at 512 entries, 32 KB, and doubles when 3/4 full: growHash)
    const shiftAt = host.dispatchShiftAddr ? host.dispatchShiftAddr + tbOff : 0;
    let hbits = shiftAt ? Math.min(9, bits) : bits, maxEntries = ((1 << hbits) * 3) >> 2;
    const setHash = (b) => {
      hbits = b;
      maxEntries = ((1 << hbits) * 3) >> 2;
      if (shiftAt) gv.dv.setUint32(shiftAt, 32 - hbits, true);
    };
    setHash(hbits);
    const home = (rip) => Math.imul(rip, 0x9E3779B1) >>> (32 - hbits);
    // (safe where a miss is, as removeUnits' rebuilding is)
    function growHash() {
      rehash(hbits + 1, null);
      stats.hashGrown = (stats.hashGrown || 0) + 1;
    }
    // The hash made anew, 2^b entries long, without the units in `gone`: by way
    // of a copy (hashWas: an array for each entry was most of a thread's garbage
    // while a game starts). The last ones can be past the 2^hbits in use: the
    // search for a free place doesn't turn round there (entryOf).
    function rehash(b, gone) {
      const u32 = gv.u32, dv = gv.dv, W = ENTRY >>> 2, at = base >>> 2;
      let n = 1 << hbits;
      while (n <= mask && u32[at + n * W] !== 0) n++;
      n *= W;
      if (!hashWas || hashWas.length < n) hashWas = new Uint32Array(n);
      for (let i = 0; i < n; i++) hashWas[i] = u32[at + i];
      u32.fill(0, at, at + n);
      if (b !== hbits) setHash(b);
      entries = 0;
      for (let i = 0; i < n; i += W) {
        const rip = hashWas[i];
        if (!rip || !cache.has(rip) || (gone && gone.has(rip))) continue;
        const e = entryOf(dv, rip) >>> 2;
        for (let k = 0; k < W; k++) u32[e + k] = hashWas[i + k];
        entries++;
      }
    }
    // (async mode: by rip + its mode (paged memory: 0 flat, 1 paged, 2 slow) *
    // 2^32 -> { module, bytes, slot }: a unit switching mode and back, a
    // crossing's slow unit and then its paged unit again, compiles each once)
    const modules = new Map(), M32 = 4294967296;
    // (host.victimMax / victimMs: an evicted unit's module stays that long, and
    // at most that many, so a thread that needs it again only instantiates it:
    // no translator, no page round trip. A big game's main thread spent 72% of its
    // time on 1100 fetches a second, most of them code it had just evicted, run 78b)
    const victims = new Map(), victimMax = host.victimMax ?? 0, victimMs = host.victimMs ?? 15000; // module key -> when its unit went
    // (units installed per 64 KB of guest code: whether code that went away was ours)
    const blocks = new Map();
    const kept = new Set(); // (the same for modules without an installed unit: what a flush left, a bundle's others)
    const hasCode = (lo, hi) => {
      lo = Math.max(0, lo - 4096); // (a unit that starts before the range may run into it)
      let near = false;
      for (let b = lo >>> 16, e = (hi - 1) >>> 16; b <= e && !near; b++) near = blocks.has(b) || kept.has(b);
      if (!near) return false; // (the usual case; then exactly: a flush is dear)
      for (const k of cache.keys()) if (k >= lo && k < hi) return true;
      for (const k of modules.keys()) if (k % M32 >= lo && k % M32 < hi) return true;
      return !!host.packs && host.packs.has(lo, hi);
    };

    // Drops all translated code (a full flush, as QEMU does), so the engine
    // can free it. Called from run() between dispatcher runs; a unit still
    // on the wasm stack keeps its instance alive until it returns, and then
    // misses in the cleared tables. keepModules: only the tables and
    // instances go (the hash was full), not the compiled code.
    function flush(keepModules) {
      closePacks();
      if (!keepModules) { modules.clear(); victims.clear(); bundleAt.clear(); crossFns.clear(); kept.clear(); }
      else for (const b of blocks.keys()) kept.add(b);
      crossing = crossSlot = -1; // (the table starts over)
      carefulFns.clear();
      carefulNr = 0;
      crossWas = null;
      const u8 = gv.u8;
      clearEntries(u8);
      entries = 0;
      if (slotTagCount) u8.fill(0, slotTagBase, slotTagBase + 4 * slotTagCount);
      if (host.unitCounterBase) {
        const c = host.unitCounterBase + tbOff;
        u8.fill(0, c, c + 4 * (1 << (host.unitCounterBits || 14)));
      }
      if (host.callSiteBase) {
        const c = host.callSiteBase + tbOff;
        u8.fill(0, c, c + 32 * (1 << (host.callSiteBits || 12)));
      }
      for (let i = 1; i < nextIndex; i++) table.set(i, null);
      nextIndex = 1;
      cache.clear();
      rips32.clear();
      unitSlot.clear();
      counterSeen.fill(0);
      idleSince.clear();
      blocks.clear();
      unitBytes.clear();
      inRegion.clear();
      regionOf.clear();
      hotQueue.length = 0;
      liveBytes = 0;
      stats.flushes++;
      if (host.evictMs) gcPressure(); // (the instances it dropped: see gcPressure)
    }
    // Code in [lo, hi) is gone (unmapped, or changed): its compiled units go,
    // and the tables are flushed (between dispatcher runs only), so the
    // thread reinstalls the rest from their modules as it meets them again.
    function dropCode(lo, hi) {
      lo = Math.max(0, lo - 4096); // (a unit that starts before the range may run into it)
      for (const k of [...modules.keys()]) if (k % M32 >= lo && k % M32 < hi) modules.delete(k);
      if (host.packs) host.packs.drop(lo, hi);
      for (let b = (lo + 0xffff) >>> 16; b < hi >>> 16; b++) { kept.delete(b); blocks.delete(b); }
      for (const k of [...crossFns.keys()]) if (k >= lo && k < hi) crossFns.delete(k);
      flush(true);
      stats.drops = (stats.drops || 0) + 1;
    }

    // Cold units go (host.evictMs: looked for that often): a unit that hasn't
    // run since the last look (its hotness counter the same) leaves the table,
    // the hash and this thread's modules, so the engine can free its code once
    // no thread holds it (JSC keeps ~5-15 KB per unit, compiled or not). One
    // that's needed again misses and comes back. Safe wherever a miss is: a
    // unit on the wasm stack keeps its instance until it returns, and calls to
    // an evicted unit find its slot tag cleared and go through the dispatcher.
    const unitSlot = new Map(); // rip -> its table slot
    let evictedSinceGc = 0;
    // (by table slot: a unit's counter at the last look, + 1; 0: none yet)
    // (idleAge: how many looks in a row it hasn't run)
    let counterSeen = new Float64Array(1024), idleAge = new Uint8Array(1024), evictAt = host.evictMs ? host.now() + host.evictMs : Infinity;
    // (host.retain = R: a unit evicted n times must be idle for 2^min(n, R)
    // looks in a row before it goes again, so code that comes back, ~95% of
    // the game thread's fetches in game, stays instead of being
    // translated and compiled again every few seconds. 0: one idle look.)
    const retain = host.retain || 0, timesEvicted = new Map(), idleLooks = new Map();
    const hotRuns = host.hotRuns ?? 16, hotIdleMs = host.hotIdleMs || 0, idleSince = new Map(); // (see maybeEvict)
    const coldBounds = [2, 10, 100, 1000], coldUnits = [0, 0, 0, 0, 0], coldBytes = [0, 0, 0, 0, 0];
    let burstAt = 0, burstUnits = 0, bursting = false;
    function maybeEvict() {
      if (asked) takeRegion();
      pack();
      // (host.evictIntervalMs(): shorter while the threads together hold more
      // units than their budget: thread_core.js, kernel.js unitPressure; and
      // 1 s while this thread installs units fast, loading: a big menu's load
      // made ~4000 a second on its game thread, and WebContent went from
      // 1.6 GB past 2 GB between two 15 s samples)
      const tNow = host.now();
      // (new units only, host.newUnits(): units fetched again after eviction
      // counted too kept it bursting, and the 1 s eviction then made more:
      // in game 3500 of 3500 fetches every 2 s were again)
      const made = host.newUnits ? host.newUnits() : stats.units;
      if (tNow - burstAt >= 1000) { bursting = made - burstUnits > (host.burstUnits || 1000); burstUnits = made; burstAt = tNow; }
      let iv = host.evictIntervalMs ? host.evictIntervalMs() : host.evictMs;
      if (bursting) iv = Math.min(iv, 1000);
      // (host.evictUnits: also after that many new units, however little time
      // passed, and the collection right after, not at most every gcKickMs:
      // a big menu's load ran 50,000 new units in 6 s on its game thread,
      // each once, 9000 between two collections, and WebContent died.
      // New ones only: units coming back don't bring looks, or the looks
      // would send off what runs once a frame)
      const byCount = !!host.evictUnits && made - lookUnits >= host.evictUnits;
      if (!byCount && host.now() < evictAt - host.evictMs + iv) return;
      lookUnits = made;
      evictAt = host.now() + host.evictMs;
      if (byCount) { gcSoon = true; stats.countLooks = (stats.countLooks || 0) + 1; }
      else gcPressure(); // (an active thread's garbage, whatever else it did: at most every 10 s)
      try { evictLook(); } finally {
        if (gcSoon) { gcSoon = false; gcAt = 0; evictedSinceGc = 0; gcPressure(); }
      }
    }
    let lookUnits = 0, gcSoon = false;
    function evictLook() {
      if (!dispatch || !host.unitCounterBase) return;
      const u32 = gv.u32, cbits = host.unitCounterBits || 14;
      const cbase = (host.unitCounterBase + tbOff) >>> 2;
      const gone = new Set(), tLook = host.now();
      if (counterSeen.length < nextIndex) {
        const was = counterSeen, wasAge = idleAge;
        counterSeen = new Float64Array(Math.max(nextIndex, 2 * was.length));
        counterSeen.set(was);
        idleAge = new Uint8Array(counterSeen.length);
        idleAge.set(wasAge);
      }
      // Over the budget (host.unitsOver: how many units all threads hold above
      // it, of how many) a thread lets go of its share, what has been idle
      // longest first, and of packs, which count for little, what's long idle. It was
      // all that hadn't run since the last look, a second ago: once a frame
      // took longer, that was the frame's own code, which came back for the
      // next one, longer still (a big level: from 8 frames a second to 0.2).
      const over = host.unitsOver ? host.unitsOver() : null;
      const ages = over ? new Uint32Array(256) : null;
      for (const rip of cache.keys()) {
        const slot = unitSlot.get(rip);
        if (slot === undefined || inRegion.has(rip)) continue;
        if (host.batchKeep && packed.has(rip)) continue; // (see pack)
        const orig = (rip - (unitDelta.get(rip) || 0)) >>> 0;
        const c = u32[cbase + ((Math.imul(orig, 0x9E3779B1) >>> 0) >>> (32 - cbits))];
        if (counterSeen[slot] !== c + 1) { counterSeen[slot] = c + 1; idleAge[slot] = 0; if (retain) idleLooks.delete(rip); if (hotIdleMs) idleSince.delete(rip); continue; }
        // (a hot unit, its counter past hotRuns: idle hotIdleMs of wall time
        // first, however often this looks. With 1 s looks (over the budget,
        // or loading) a unit run once a frame looked idle at 1 fps, went, and
        // came back next frame: frames got slower, more of it went (bisB:
        // the game thread evicted 2200 units every 2 s at the splash, 1 fps))
        // (hotIdle=SECONDS, off by default: for the 1 s looks of unitBudget. On, a
        // load kept 35k units, not 20-26k, and WebContent died in the menu load)
        if (hotIdleMs && c >= hotRuns) {
          const since = idleSince.get(rip);
          if (since === undefined) { idleSince.set(rip, tLook); continue; }
          if (tLook - since < hotIdleMs) continue;
          idleSince.delete(rip);
        }
        if (retain) {
          const n = timesEvicted.get(rip) || 0, idle = (idleLooks.get(rip) || 0) + 1;
          if (idle < 1 << Math.min(n, retain)) { idleLooks.set(rip, idle); stats.retained = (stats.retained || 0) + 1; continue; }
          idleLooks.delete(rip);
          timesEvicted.set(rip, n + 1);
        }
        if (idleAge[slot] < 255) idleAge[slot]++;
        if (over) {
          if (packUnit.has(rip)) { // (a minute or so: they'd keep their pack from being compacted)
            if (idleAge[slot] < 60) continue;
          } else ages[idleAge[slot]]++;
        }
        gone.add(rip);
      }
      if (over) {
        let left = Math.ceil(over.units * Math.min(1, (cache.size - packUnit.size) / over.held)), from = 255;
        for (; from > 0 && left > ages[from]; from--) left -= ages[from];
        // (all older than `from` go, and `left` of that age)
        for (const rip of gone) {
          if (packUnit.has(rip)) continue;
          const age = idleAge[unitSlot.get(rip)];
          if (age < from || (age === from && left-- <= 0)) gone.delete(rip);
        }
      }
      // (how often the units going ran, by their counters: at most, since
      // units share counters; how much code a slower first tier would keep
      // out of the engine: said with the paged-exits line)
      for (const rip of gone) {
        const c = Math.max(counterSeen[unitSlot.get(rip)] - 1, 0), b = coldBounds.findIndex((x) => c < x);
        const k = b < 0 ? coldBounds.length : b;
        coldUnits[k]++;
        coldBytes[k] += unitBytes.get(rip) || 0;
      }
      // (and the modules kept for units the tables let go, in a flush when the
      // hash was full, that nothing has needed since: every one this thread
      // ever ran, otherwise)
      let unheld = 0;
      const vnow = host.now();
      for (const k of modules.keys()) if (!cache.has(k % M32)) {
        const at = victims.get(k);
        if (at !== undefined && vnow - at < victimMs) continue; // (a victim: kept a while)
        if (bundleHolds(k, vnow)) continue;
        modules.delete(k);
        victims.delete(k);
        unheld++;
      }
      for (const k of victims.keys()) { // (no more than victimMax: the oldest go)
        if (victims.size <= victimMax) break;
        victims.delete(k);
        if (!cache.has(k % M32) && !bundleHolds(k, vnow)) { modules.delete(k); unheld++; }
      }
      evictedSinceGc += unheld;
      stats.unheld = (stats.unheld || 0) + unheld;
      if (!gone.size) {
        if (!gcSoon && evictedSinceGc >= 100) {
          evictedSinceGc = 0;
          gcPressure();
        }
        return;
      }
      removeUnits(gone);
      stats.evicted = (stats.evicted || 0) + gone.size;
      evictedSinceGc += gone.size;
      if (!gcSoon && evictedSinceGc >= 100) {
        evictedSinceGc = 0;
        gcPressure();
      }
    }
    // Takes these units (a Set of RIPs) out of the table, the hash and this
    // thread's modules: whoever needs one again misses.
    // (keepModes: a unit changing mode (paged memory) keeps its compiled
    // modes, to go back to; gone for good (evicted), they go too)
    function removeUnits(gone, keepModes) {
      if (!keepModes) for (const rip of gone) { crossFns.delete(rip); dropCareful(rip); }
      for (const rip of gone) packed.delete(rip);
      const u8 = gv.u8, dv = gv.dv;
      if (gone.size <= 8) {
        // a few: each out of the hash where it is (linear probing: the later
        // entries of its run move back into the hole), not the whole 1 MB again
        for (const rip of gone) {
          let j = home(rip), r;
          while ((r = dv.getUint32(base + j * ENTRY, true)) !== rip && r !== 0) j = (j + 1) & mask;
          if (r !== rip) continue;
          for (let k = (j + 1) & mask; ; k = (k + 1) & mask) {
            const rk = dv.getUint32(base + k * ENTRY, true);
            if (!rk) break;
            const h = home(rk);
            if (j < k ? h <= j || h > k : h <= j && h > k) {
              u8.copyWithin(base + j * ENTRY, base + k * ENTRY, base + (k + 1) * ENTRY);
              j = k;
            }
          }
          u8.fill(0, base + j * ENTRY, base + (j + 1) * ENTRY);
          entries--;
        }
      } else {
        rehash(hbits, gone); // (without them: the entries left, put in again)
      }
      for (const rip of gone) {
        const idx = unitSlot.get(rip);
        if (idx !== undefined) {
          table.set(idx, null);
          if (idx < slotTagCount) dv.setUint32(slotTagBase + 4 * idx, 0, true);
        }
        cache.delete(rip);
        leavePack(rip);
        rips32.delete(rip);
        if (!keepModes) for (const m of [0, 1, 2, MODE32]) {
          const k = rip + m * M32;
          if (!modules.has(k)) continue;
          if (bundleHolds(k, host.now())) continue; // (its instance stays anyway: back with no fetch)
          if (victimMax) { victims.delete(k); victims.set(k, host.now()); } else modules.delete(k);
        }
        unitSlot.delete(rip);
        unitDelta.delete(rip);
        if (unitBytes.has(rip)) {
          liveBytes -= unitBytes.get(rip);
          unitBytes.delete(rip);
        }
        const b = rip >>> 16, n = (blocks.get(b) || 1) - 1;
        if (n) blocks.set(b, n);
        else blocks.delete(b);
      }
    }

    // Paged memory (backend.h PagedUnit, PagedSlow): run() returned
    // PAGED_EXIT, the exit's record at host.pagedExitAddr: {u32 RIP, u32 the
    // unit's entry, u64 address, u32 kind | size << 8 | write << 16}.
    //   0: a flat unit met a paged address: the unit and the instruction are
    //      translated again as paged units (mode 1), and it goes on there.
    //   1: a paged unit's TLB missed (the pager's frame goes in the thread's
    //      TLB), or the access crosses into the next page (as 2).
    //   2: a rep op on paged memory: the instruction as a slow unit (mode 2:
    //      one instruction, each access through e.pxlat).
    //   3: that slow unit is done (RIP: where it went on): it goes.
    const PAGED_EXIT = host.pagedExitRIP || 8, pagedRips = new Set(), slowRips = new Set(), pagedExitCount = new Map();
    const tlbAt = (host.tlbAddr || 0x1A0000) + tbOff;
    // (host.pagedAll: every unit paged from the start. A flat one that met a
    // paged address was made again, and from there to its end a third time:
    // in a big level nearly all of them)
    // (3, a careful unit: a paged one that looks up every access; from an
    // instruction whose group of accesses goes on into the next page:
    // backend.h GroupExit)
    const carefulRips = new Set();
    // A thread may run 32-bit and 64-bit code (Wine's WoW64, one far transfer
    // from the other): a miss is for code of the mode CPUState's CS says, and
    // its unit's mode is MODE32 if that's 32-bit (backend.h Mode32: flat
    // memory only, so no other mode ever applies).
    const MODE32 = 4, rips32 = new Set(); // (the RIPs last asked for as 32-bit code)
    const csAt = host.csAt || 0;
    function code32() {
      if (!csAt) return false;
      const dv = gv.dv, sel = dv.getUint16(csAt, true);
      if (sel === 0x33 || sel < 4) return false; // (Linux's 64-bit code; none loaded)
      if (sel === 0x23) return true;
      const table = dv.getUint32(host.segTablesAt + 2 * (sel & 4), true);
      return !(dv.getUint32(table + (sel & 0xfff8) + 4, true) & 0x200000); // (the descriptor's L)
    }
    function noteMode(rip) {
      if (code32()) rips32.add(rip);
      else rips32.delete(rip);
    }
    // e.far: a far transfer goes to rip. Its unit, if there's one, is nearly
    // always of the mode it now runs in; code that runs the same bytes both
    // ways has its unit made again each time.
    function farTo(rip) {
      stats.farTransfers = (stats.farTransfers || 0) + 1;
      if (!cache.has(rip) || rips32.has(rip) === code32()) return;
      stats.modeClashes = (stats.modeClashes || 0) + 1;
      inRegion.delete(rip);
      regionOf.delete(rip);
      removeUnits(new Set([rip]), true);
    }
    const regionable = (rip) => { const m = modeOf(rip); return m === MODE32 || m <= (host.pagedRegions ? 1 : 0); };
    const modeOf = (rip) => (rips32.has(rip) ? MODE32 : slowRips.has(rip) ? 2 : carefulRips.has(rip) ? 3 : host.pagedAll || pagedRips.has(rip) ? 1 : 0);
    function makeCareful(rip) {
      const members = regionOf.get(rip);
      if (members && inRegion.has(rip)) { // (its region goes; the others are units again)
        for (const m of members) { inRegion.delete(m); regionOf.delete(m); }
        removeUnits(new Set(members), true);
        stats.regionsUndone = (stats.regionsUndone || 0) + 1;
      }
      carefulRips.add(rip);
      pagedRips.add(rip);
      modules.delete(rip + M32);
      removeUnits(new Set([rip]), true);
    }
    // e.pcross: such a group was met. Its careful unit isn't in the hash: the
    // unit that leaves calls it by its table slot, for this one pass, so
    // whatever else runs at that RIP stays as it is (a hot function, in its
    // region: one object across a page took it out for good). -1: it couldn't
    // be had right here (no host.unitNow); it comes the way every unit does,
    // on the miss, and moves out of the hash the next time.
    const carefulFns = new Map(); // rip -> its table slot
    let carefulNr = 0;
    function pcross() {
      const dv = gv.dv, at = (host.pagedExitAddr || 0x1A4000) + tbOff, rip = dv.getUint32(at, true);
      stats.groupCrossings = (stats.groupCrossings || 0) + 1;
      const have = carefulFns.get(rip);
      if (have !== undefined) return have;
      let f = null;
      if (carefulRips.has(rip)) {
        if (cache.has(rip) && !inRegion.has(rip)) {
          f = cache.get(rip);
          carefulRips.delete(rip);
          removeUnits(new Set([rip]), true);
        }
      } else if (!asyncMode || host.unitNow) {
        const t0 = host.now(), r = asyncMode ? host.unitNow(rip, 3) : { code: host.translate(rip, 3) };
        stats.translateMs += host.now() - t0;
        if (r && (r.module || r.code)) f = new WebAssembly.Instance(r.module || moduleOf(r.code), unitImports(r.reloc)).exports.run;
      }
      if (!f) { makeCareful(rip); return -1; }
      const idx = host.compactSlots ? local(-2 - carefulNr++) : nextIndex++; // (numbered as the units' slots are)
      if (idx >= nextIndex) nextIndex = idx + 1;
      if (idx >= table.length) table.grow(Math.max(table.length, idx + 1 - table.length));
      table.set(idx, f);
      if (idx < slotTagCount) dv.setUint32(slotTagBase + 4 * idx, 0, true); // (no call cache finds it)
      carefulFns.set(rip, idx);
      stats.carefulUnits = (stats.carefulUnits || 0) + 1;
      return idx;
    }
    function dropCareful(rip) {
      const idx = carefulFns.get(rip);
      if (idx === undefined) return;
      table.set(idx, null);
      carefulFns.delete(rip);
    }
    // A paged unit's TLB miss, filled where it is (backend.h PagedFill): the
    // address's wasm address, its page in the TLB; a load across a page's end
    // gets a copy of its bytes (host.pxlat's bounce buffer); 0: the unit
    // leaves (pagedExit says what then).
    pfill = (addr, info) => {
      const a = BigInt.asUintN(64, addr), size = info & 0xff, off = Number(a & 0xffffn), vpn = Number(a >> 16n & 0xffffffffn);
      stats.pfills = (stats.pfills || 0) + 1;
      if (off + size > 0x10000) return info & 0x300 || !host.pageFill ? 0 : host.pxlat(a, size);
      const frame = host.pageFill ? host.pageFill(a, info >> 8 & 1) : 0;
      if (!frame) return 0;
      if (host.directTable) return frame + off; // (the table has it: backend.h DirectTable)
      const dv = gv.dv, e = tlbAt + tlbSlot(vpn) * 16;
      if (dv.getUint32(e, true) !== vpn && dv.getUint32(e + 8, true) !== vpn) {
        dv.setUint32(e, 0, true);
        dv.setUint32(e + 4, frame, true);
        dv.setUint32(e, vpn, true);
      }
      return frame + off;
    };
    const mkey = (rip) => rip + modeOf(rip) * M32; // (modules' key)
    // Bundles (thread_core.js unitDo): a unit fetched brings the units its
    // bundle has with it, linked into one module, instantiated once. The
    // others wait in `modules`, not installed: a miss for one installs it, no
    // fetch, no compile. One instance holds them all, so none of them leaves
    // `modules` while any is installed (or for bundleMs after they came):
    // letting a part go would free nothing.
    // (in a burst of new units, a level's load, only bundleMs / 4: holding them longer ran out of memory in a big load)
    const bundleAt = new Map(), bundleMs = host.bundleMs ?? 4000; // modules' key -> its bundle { keys, at }
    function openBundle(r) {
      const B = r.bundle, imp = { e: imports.e };
      r.bundle = null;
      B.members.forEach((m, k) => { imp['u' + k] = unitImports(m.r.reloc, imports, true).e; });
      const inst = new WebAssembly.Instance(B.module, imp);
      const keys = B.members.map((m) => m.rip + m.mode * M32), b = { keys, at: host.now() };
      B.members.forEach((m, k) => {
        m.r.batch = { inst, name: B.names[k] };
        m.r.module = m.r.code = null;
        bundleAt.set(keys[k], b);
        if (k && wants(m.rip, m.mode)) { modules.set(keys[k], m.r); kept.add(m.rip >>> 16); } // (0: the unit asked for, the caller's)
      });
      stats.bundles = (stats.bundles || 0) + 1;
      stats.bundled = (stats.bundled || 0) + keys.length;
    }
    function bundleHolds(key, now) {
      const b = bundleAt.get(key);
      if (!b) return false;
      if (now - b.at < (bursting || gcSoon ? bundleMs / 4 : bundleMs)) return true;
      for (const k of b.keys) if (cache.has(k % M32)) return true;
      for (const k of b.keys) if (bundleAt.get(k) === b) bundleAt.delete(k);
      return false;
    }
    // Packs (thread_core.js, translator.h fexwasm_pack): 128 units in a module
    // that the page compiled once for every worker. host.packs, which this
    // worker's threads of one process share, knows what is in those that came;
    // a thread has an instance of each it runs something of, for as long as
    // it does. An instance is a few KB and takes some microseconds, so units
    // of packs are evicted like others, and come back for nothing.
    const packHere = new Map(), packUnit = new Map(), packK = new Map(); // pack -> { place, n: its units installed here }; rip -> its pack here, and which there
    const fromPack = (key) => (host.packs ? host.packs.get(key) : null); // -> { pack, k, bytes, slot } or null
    function openPack(P) {
      let h = packHere.get(P);
      if (h) return h;
      const p = { d: globalD(P.d) };
      P.targets.forEach((s, i) => { p['s' + i] = globalS(s); });
      h = { place: new WebAssembly.Instance(P.module, { e: imports.e, p }).exports.place, n: 0 };
      packHere.set(P, h);
      host.packs.opened(P, 1);
      stats.packsOpened = (stats.packsOpened || 0) + 1;
      return h;
    }
    function leavePack(rip) {
      const P = packUnit.get(rip);
      if (!P) return;
      packUnit.delete(rip);
      const h = packHere.get(P);
      if (h) P.uses[packK.get(rip)]--;
      packK.delete(rip);
      if (h && --h.n === 0) { packHere.delete(P); host.packs.opened(P, -1); }
    }
    function closePacks() {
      for (const [rip, P] of packUnit) P.uses[packK.get(rip)]--;
      for (const P of packHere.keys()) host.packs.opened(P, -1);
      packHere.clear();
      packUnit.clear();
      packK.clear();
    }
    // (compacting packs, thread_core.js packIndex: what this thread has of these, as keys; and out with what it has of those that are to go)
    function inPacks(ids) {
      const out = [];
      for (const [rip, P] of packUnit) if (ids.has(P.id) && !inRegion.has(rip)) out.push(mkey(rip));
      return out;
    }
    function leaveGone() {
      const gone = new Set();
      for (const [rip, P] of packUnit) if (P.gone && !inRegion.has(rip)) gone.add(rip);
      if (gone.size) removeUnits(gone);
      return gone.size;
    }
    // Units that ran in three looks (packLookMs apart) and are in no pack: worth
    // a place in one, together with what else this thread keeps running. Each
    // is named once. Code that ran once (a start, a level's load: most of what
    // a game has) made packs of which a thread needed 3 units of 128.
    let looked = new Map();
    const named = new Set();
    function keptRunning() {
      const u32 = gv.u32, cbits = host.unitCounterBits || 14, cbase = (host.unitCounterBase + tbOff) >>> 2;
      const now = new Map(), out = [];
      for (const rip of cache.keys()) {
        const key = mkey(rip);
        if (packUnit.has(rip) || named.has(key) || inRegion.has(rip) || !unitSlot.has(rip)) continue;
        const orig = (rip - (unitDelta.get(rip) || 0)) >>> 0, c = u32[cbase + ((Math.imul(orig, 0x9E3779B1) >>> 0) >>> (32 - cbits))];
        const was = looked.get(rip), n = was ? was[1] + (was[0] !== c) : 0;
        if (n >= 3) { named.add(key); out.push(key); } else now.set(rip, [c, n]);
      }
      looked = now;
      return out;
    }
    // (would a unit brought along be of use: not here already, and in the mode it would run in)
    const wants = (rip, mode) => !cache.has(rip) && !modules.has(rip + mode * M32) && (mode === MODE32 || modeOf(rip) === mode);
    const exitsAt = new Map(), exitWin = new Map(); // rip -> paged exits there (host.warn); (rip, kind) -> this window's (host.exitSites)
    const stickySlow = new Set(), pexKinds = [0, 0, 0, 0];
    let pexAt = host.now ? host.now() : 0; // (the counts are said every 10 s: host.warn)
    let missRip = -1, missA = -1n, missB = -1n; // (the last TLB misses' instruction and pages)
    // A page's TLB entry (backend.cpp GuestAddr; kernel.js pageFault)
    const tlbBits = host.tlbBits || 10, tlbSlot = (vpn) => Math.imul(vpn, 0x9E3779B1) >>> (32 - tlbBits); // (a set of 2 ways: pager.js)
    const crossFns = new Map(); // rip -> its slow unit's function
    let dispatchSum = 0;
    let crossing = -1, crossAt = 0, crossWas = null, crossSlot = -1; // (the one in the dispatch now: its table slot, and what was there)
    function pagedExit() {
      const dv = gv.dv, at = (host.pagedExitAddr || 0x1A4000) + tbOff;
      const rip = dv.getUint32(at, true), entry = dv.getUint32(at + 4, true), addr = dv.getBigUint64(at + 8, true), info = dv.getUint32(at + 16, true);
      const kind = info & 0xff, size = (info >> 8) & 0xff, write = (info >> 16) & 1;
      if (host.log && getenv_paged_debug) host.log(`paged exit kind ${kind} at ${rip.toString(16)} (unit ${entry.toString(16)}) addr ${addr.toString(16)} size ${size} write ${write}`);
      stats.pagedExits = (stats.pagedExits || 0) + 1;
      // (an instruction leaving over and over: said once in a while, whatever the kind)
      const storm = (exitsAt.get(rip) || 0) + 1;
      exitsAt.set(rip, storm);
      if (exitsAt.size > 4096) exitsAt.clear();
      // (host.exitSites: where this 10 s's paged exits were, by instruction and kind)
      if (host.exitSites) { const k = rip * 4 + (kind & 3); exitWin.set(k, (exitWin.get(k) || 0) + 1); }
      if (host.warn && (storm === 100000 || storm % 1000000 === 0)) host.warn(`${storm} paged exits at 0x${rip.toString(16)} (unit 0x${entry.toString(16)}): kind ${kind}, address 0x${addr.toString(16)}, size ${size}${write ? ', a write' : ''}`);
      // (sticky: a rep op, or an instruction whose pages share a TLB entry,
      // keeps its slow unit, so the next time costs an exit, not two
      // translations; a crossing is one-off, often in a hot loop)
      const slow = (r, sticky) => {
        if (sticky && stickySlow.has(r)) return r; // (its slow unit is there, or comes on the miss)
        if (sticky) stickySlow.add(r);
        slowRips.add(r);
        pagedRips.add(r);
        modules.delete(r);
        removeUnits(new Set([r]), true);
        stats.slowUnits = (stats.slowUnits || 0) + 1;
        return r;
      };
      pexKinds[kind & 3]++;
      if (host.warn && host.now() - pexAt > 10000) {
        const f = host.pageFaultStats || {};
        if (coldUnits.some((n) => n)) {
          const names = ['<2', '<10', '<100', '<1000', 'more'];
          host.warn(`evicted units by runs (at most): ${names.map((n, i) => `${n} ${coldUnits[i]} (${(coldBytes[i] / 1e6).toFixed(1)} MB)`).join(', ')}`);
        }
        if (dispatch) { // (how often the dispatcher ran a unit: the entries' own counts, backend.cpp Profile)
          let sum = 0;
          for (let j = 0, n = 1 << hbits; j < n; j++) if (dv.getUint32(base + j * ENTRY, true)) sum += dv.getUint32(base + j * ENTRY + 8, true);
          const secs = (host.now() - pexAt) / 1000, d = sum - dispatchSum;
          if (dispatchSum && d > 0) host.warn(`dispatches: ${(d / secs / 1000).toFixed(0)}k a second (${entries} entries)`);
          dispatchSum = sum;
        }
        if (pexKinds.some((n) => n) || stats.pfills) host.warn(`paged exits in ${((host.now() - pexAt) / 1000).toFixed(0)} s: ${pexKinds[0]} new paged units, ${pexKinds[1]} TLB misses (${f.fast || 0} filled here, ${f.kernel || 0} by the kernel), ${pexKinds[2]} rep ops, ${pexKinds[3]} slow units run; ${stats.slowUnits || 0} slow units made, ${stickySlow.size} kept; rep ops through the pager: ${stats.pmemset || 0} stos, ${stats.pmemcpy || 0} movs, ${((stats.pmemBytes || 0) / 1e6).toFixed(1)} MB in all; ${stats.pfills || 0} misses filled in place, ${stats.regions} regions (${stats.pagedRegions || 0} paged, ${stats.regionUnits} units)`);
        if (stats.groupCrossings) host.warn(`groups across a page: ${stats.groupCrossings} so far, ${stats.carefulUnits} careful units`);
        if (exitWin.size) {
          host.warn(`paged exit sites: ${[...exitWin].sort((a, b) => b[1] - a[1]).slice(0, 12).map(([k, n]) => `${Math.floor(k / 4).toString(16)}/${k % 4}x${n}`).join(' ')}`);
          exitWin.clear();
        }
        pexKinds.fill(0);
        f.fast = f.kernel = 0;
        pexAt = host.now();
      }
      if (kind === 3) {
        if (entry === crossing) {
          crossing = -1;
          if (crossWas) { table.set(crossAt, crossWas); crossWas = null; }
          else {
            table.set(crossAt, null);
            if (crossAt < slotTagCount) dv.setUint32(slotTagBase + 4 * crossAt, 0, true); // (no call cache keeps it)
            removeUnits(new Set([entry]), true);
          }
          return rip;
        }
        if (stickySlow.has(entry)) return rip;
        if (!crossFns.has(entry) && crossFns.size < 4096 && dispatch && host.crossFns !== false && slowRips.has(entry) && cache.has(entry)) crossFns.set(entry, cache.get(entry));
        slowRips.delete(entry);
        modules.delete(entry);
        removeUnits(new Set([entry]), true);
        return rip;
      }
      if (kind === 2) return slow(rip, true);
      // A crossing: the instruction runs as a slow unit once, and the code goes
      // on in its normal units. Its slow unit is made the first time (slow());
      // from then on its function takes the instruction's place in the dispatch
      // for one pass (crossFns), and gives it back (kind 3): kept there, a loop
      // that starts at the instruction stayed in it (21 million exits);
      // made anew each time, it cost two units a crossing (Box2D: 3,362 in 100
      // steps).
      if (kind === 1 && Number(addr & 0xffffn) + size > 0x10000) {
        const f = crossFns.get(rip);
        if (!f) return slow(rip, false);
        stats.crossings = (stats.crossings || 0) + 1;
        const e = entryOf(dv, rip);
        crossing = rip;
        if (dv.getUint32(e, true) === rip) {
          crossAt = dv.getUint32(e + 4, true);
          crossWas = table.get(crossAt);
        } else {
          if (crossSlot < 0) { // (numbered as the units' slots are: nextIndex++ was one of theirs, with compactSlots)
            crossSlot = host.compactSlots ? local(-1) : nextIndex++;
            if (crossSlot >= nextIndex) nextIndex = crossSlot + 1;
            if (crossSlot >= table.length) table.grow(Math.max(table.length, crossSlot + 1 - table.length));
          }
          crossAt = crossSlot;
          crossWas = null;
          entries++;
          dv.setUint32(e + 4, crossAt, true);
          dv.setUint32(e, rip, true);
          if (crossAt < slotTagCount) dv.setUint32(slotTagBase + 4 * crossAt, rip, true);
        }
        table.set(crossAt, f);
        return rip;
      }
      if (kind === 1) {
        // (one instruction missing on page A, then B, then A again: its two
        // pages share a TLB entry, and each fill evicts the other. It runs as
        // a slow unit, which needs one page at a time.)
        const page = addr >> 16n;
        // (only pages that share the entry: a loop revisiting pages misses A, B, A too)
        if (!host.directTable && rip === missRip && page === missA && missB >= 0n && tlbSlot(Number(page & 0xffffffffn)) === tlbSlot(Number(missB & 0xffffffffn))) {
          missRip = -1;
          stats.tlbLivelocks = (stats.tlbLivelocks || 0) + 1;
          return slow(rip, true);
        }
        missA = rip === missRip ? missB : -1n;
        missB = page;
        missRip = rip;
        const frame = host.pageFault(addr, write, rip); // (rip: a bad address is the guest's SIGSEGV there)
        if (host.tlb1Addr) { // (backend.h TLB1Addr)
          const e1 = host.tlb1Addr + (host.threadBase || 0) + 16 * (Number(page & 0xffffffffn) & ((1 << host.tlb1Bits) - 1));
          dv.setBigUint64(e1, page << 16n, true);
          dv.setUint32(e1 + 8, frame, true);
        }
        if (host.directTable) { stats.tlbMisses = (stats.tlbMisses || 0) + 1; return rip; }
        // (in way 0 of its set, way 0's going to way 1, if the host's
        // pageFault didn't put it there already: pager.js tlbPut)
        // (not moving way 0's to way 1 here: only the host can tell whether
        // that page is still there (thread_core.js tlbPut); dropping it is safe)
        const vpn = Number(page & 0xffffffffn), e = tlbAt + tlbSlot(vpn) * 16;
        if (dv.getUint32(e, true) !== vpn && dv.getUint32(e + 8, true) !== vpn) {
          dv.setUint32(e, 0, true);
          dv.setUint32(e + 4, frame, true);
          dv.setUint32(e, vpn, true);
        } else dv.setUint32(dv.getUint32(e, true) === vpn ? e + 4 : e + 12, frame, true);
        stats.tlbMisses = (stats.tlbMisses || 0) + 1;
        return rip;
      }
      // A region's (kind 0, entry: the region's first unit): the region goes,
      // its units back as units (from their modules), and the instruction
      // as a paged unit; the unit it's in leaves on its own the next time,
      // and then stays out of regions (regionRips).
      const members = regionOf.get(entry);
      if (members && inRegion.has(entry)) {
        for (const m of members) { inRegion.delete(m); regionOf.delete(m); }
        removeUnits(new Set(members), true);
        stats.regionsUndone = (stats.regionsUndone || 0) + 1;
        if (host.warn && (stats.regionsUndone <= 3 || stats.regionsUndone % 100 === 0)) host.warn(`paged exit in a region at 0x${rip.toString(16)} (region 0x${entry.toString(16)}, ${members.length} units): taken apart (${stats.regionsUndone} so far)`);
        pagedRips.add(rip);
        modules.delete(rip);
        removeUnits(new Set([rip]), true);
        return rip;
      }
      // (the same instruction leaving again and again: its paged unit isn't the one running)
      // (by the unit it left from too: a small function inlined into its callers
      // leaves once from each, and 65 callers looked like a loop: the
      // instruction at 0x2efada2, the unit at 0x2f39ffb)
      const pair = `${rip}:${entry}`;
      const n = (pagedExitCount.get(pair) || 0) + 1;
      if (pagedExitCount.size > 65536) pagedExitCount.clear();
      pagedExitCount.set(pair, n);
      if (n > 64) throw new Error(`paged exit loop at 0x${rip.toString(16)} (unit 0x${entry.toString(16)})`);
      if (host.log) host.log(`paged exit at 0x${rip.toString(16)} (unit 0x${entry.toString(16)})`);
      stats.pagedUnits = (stats.pagedUnits || 0) + 1;
      if (host.warn && host.pagedTrace && stats.pagedUnits <= host.pagedTrace) host.warn(`paged unit ${stats.pagedUnits} at 0x${rip.toString(16)} (unit 0x${entry.toString(16)}): address 0x${addr.toString(16)}, size ${size}${write ? ', a write' : ''}`);
      pagedRips.add(rip);
      pagedRips.add(entry);
      modules.delete(rip);
      modules.delete(entry);
      removeUnits(new Set([rip, entry]), true);
      return rip;
    }

    // JSC frees a module or instance nobody holds only in a collection, and a
    // worker running wasm allocates almost nothing to start one: what it let go
    // stayed (Mac jsc, 27k units compiled, instantiated and dropped: 684 MB with
    // no collection, 498 MB after this). Big buffers, never touched past a byte,
    // are extra memory for its heuristics, which then collect.
    // (at most every 10 s; the buffers are never touched past a byte, so cost
    // only address space, until the collection they start)
    // host.gcKickMs: instead, at most that often, a one-page wasm memory, which
    // starts a full collection in this VM (kernel.js gcNudge): the buffers
    // never did in WebContent, whose engines count the 4 GB guest memory as
    // heap and so collect only after 10+ GB (research VM: no worker had
    // collected since it started, 50-130 MB allocated each)
    let gcAt = 0;
    function gcPressure() {
      if (!host.gcPressure && !host.gcKickMs) return; // (off by default: on the phone 8 x 64 MB took the address space a real allocation then lacked)
      const t = host.now();
      if (t < gcAt) return;
      gcAt = t + (host.gcKickMs || 10000);
      try {
        // (host.gcPressure: how many 64 MB buffers; true is the old 8)
        if (host.gcKickMs) new WebAssembly.Memory({ initial: 1, maximum: 1 });
        else for (let i = 0, n = host.gcPressure === true ? 8 : host.gcPressure; i < n; i++) new Uint8Array(new ArrayBuffer(64 << 20))[0] = 1;
        stats.gcNudges = (stats.gcNudges || 0) + 1;
      } catch (e) {
        stats.gcNudgeFailed = (stats.gcNudgeFailed || 0) + 1;
      }
    }

    // Empties the hash: the entries of the units in it (all of them are in
    // cache), not the whole 1 MB, whose untouched pages would then count in
    // WebContent's footprint for every thread, however little it ran
    // (Darwin charges a page once written, zeros or not: darwin-read-faults).
    // Past 1/8 full, the whole table is as cheap.
    function clearEntries(u8) {
      // (past the part in use too: a run at its end goes on there; as many
      // entries as it has slots at most, and only what's in use is touched)
      if (entries > (1 << hbits) >> 3 && hbits === bits) { u8.fill(0, base, base + (1 << bits) * ENTRY); return; }
      const dv = new DataView(u8.buffer), at = [];
      for (const r of cache.keys()) {
        const e = entryOf(dv, r);
        if (dv.getUint32(e, true) === r) at.push(e);
      }
      for (const e of at) u8.fill(0, e, e + ENTRY);
    }

    // Byte offset of rip's hash entry, or of the empty slot where it goes.
    function entryOf(dv, rip) {
      for (let h = home(rip); ; h = (h + 1) & mask) {
        const e = base + h * ENTRY, r = dv.getUint32(e, true);
        if (r === rip || r === 0) return e;
      }
    }

    const moduleOf = (code) => (code instanceof WebAssembly.Module ? code : new WebAssembly.Module(code));

    function compile(rip) {
      const t0 = host.now();
      noteMode(rip);
      const bytes = host.translate(rip, modeOf(rip));
      stats.translateMs += host.now() - t0;
      if (!bytes) throw new Error('translation failed at 0x' + rip.toString(16));
      return install(rip, bytes, bytes.length);
    }

    // A relocatable unit's own imports: e.d, how far its code moved from
    // where it was compiled for (i64), and e.s<i>, its call inline caches'
    // slots (the globals are shared by the units that use the same values).
    const dGlobals = new Map(), sGlobals = new Map();
    // (one object for all units, one for all regions: an instance reads its
    // imports when it's made and is done with them. A copy of all the imports
    // for each unit was 4 MB of garbage a second. apart: one to keep)
    const unitEnv = [null, null], sNames = [];
    function unitImports(reloc, base = imports, apart = false) {
      if (!reloc) return base;
      const at = base === imports ? 0 : 1, I = (!apart && unitEnv[at]) || { e: Object.assign({}, base.e) }, e = I.e;
      if (!apart) unitEnv[at] = I;
      e.d = globalD(reloc.d);
      for (let i = 0; i < reloc.s.length; i++) e[sNames[i] || (sNames[i] = 's' + i)] = globalS(reloc.s[i]);
      return I;
    }
    function globalD(v) {
      let d = dGlobals.get(v);
      if (!d) dGlobals.set(v, (d = new WebAssembly.Global({ value: 'i64' }, v)));
      return d;
    }
    function globalS(v) {
      v = local(v);
      if (v >= slotTagCount) v = 0; // (no tag for it: the cache always misses)
      let g = sGlobals.get(v);
      if (!g) sGlobals.set(v, (g = new WebAssembly.Global({ value: 'i32' }, v)));
      return g;
    }

    // A unit's translation into the table.
    async function place(rip, r) {
      if (r.pack) return install(rip, null, r.bytes, r.slot, null, r, r.pack.d);
      if (r.batch) return install(rip, null, r.bytes, r.slot, r.reloc, r.batch.inst.exports[r.batch.name]); // (packed: see pack)
      const f = install(rip, r.module, r.bytes, r.slot, r.reloc);
      queuePack(rip, r, f);
      return f;
    }
    // Packing (host.batchK = K): units installed batchAgeMs ago and still in
    // the table go, K at a time, into one module (unitlink.js), whose
    // functions take their table slots over; the units' own modules can then
    // be collected. JSC keeps metadata per module and per instance: ~20-40 KB
    // a live unit in WebContent (measured), roughly halved at
    // K = 8-32 (research VM). A unit still compiles alone the first time, so
    // nothing waits for a batch. (host.batchKeep: packed units aren't evicted
    // when idle: ~95% of the main thread's unit fetches in game were units it
    // had had before)
    const UL = host.batchK ? (G.FexUnitLink || (typeof require === 'function' ? require('./unitlink.js') : null)) : null;
    const packQ = new Map(), packed = new Set(); // rip -> { r, f, at }; RIPs of packed units
    let packAt = 0;
    function queuePack(rip, r, f) {
      if (!UL || !r.code || r.batch) return;
      packQ.set(rip, { r, f, at: host.now() });
      if (packQ.size > 2048) packQ.delete(packQ.keys().next().value); // (bounded: they hold their bytes, ~6 KB each; 8192 was ~50 MB a busy thread in a level load)
    }
    function pack() {
      if (!UL) return;
      const t = host.now();
      if (t < packAt) return;
      packAt = t + (host.batchEveryMs || 1000);
      const ripe = [], age = host.batchAgeMs ?? 5000;
      for (const [rip, q] of packQ) {
        if (cache.get(rip) !== q.f) { packQ.delete(rip); continue; } // (evicted, or replaced)
        if (t - q.at >= age) ripe.push(rip);
      }
      const K = host.batchK;
      for (let i = 0; i + K <= ripe.length; i += K) {
        const group = ripe.slice(i, i + K), t0 = host.now();
        let inst, names;
        try {
          const linked = UL.linkUnits(group.map((rip) => packQ.get(rip).r.code));
          const imp = { e: imports.e };
          group.forEach((rip, k) => { imp['u' + k] = unitImports(packQ.get(rip).r.reloc, imports, true).e; });
          inst = new WebAssembly.Instance(new WebAssembly.Module(linked.bytes), imp);
          names = linked.names;
        } catch (e) {
          stats.packFailed = (stats.packFailed || 0) + 1;
          if (host.warn && stats.packFailed <= 5) host.warn(`packing ${group.length} units failed: ${e.message}`);
          for (const rip of group) packQ.delete(rip);
          continue;
        }
        group.forEach((rip, k) => {
          const q = packQ.get(rip), f = inst.exports[names[k]];
          packQ.delete(rip);
          q.r.batch = { inst, name: names[k] };
          q.r.module = null; // (the batch has its code now)
          q.r.code = null;
          cache.set(rip, f);
          packed.add(rip);
          const idx = unitSlot.get(rip);
          if (idx !== undefined) table.set(idx, f);
        });
        stats.packed = (stats.packed || 0) + group.length;
        stats.packs = (stats.packs || 0) + 1;
        stats.packMs = (stats.packMs || 0) + host.now() - t0;
        if (host.warn && (stats.packs <= 2 || stats.packs % 500 === 0)) host.warn(`packed ${stats.packed} units in ${stats.packs} modules so far (${stats.packMs.toFixed(0)} ms), ${packed.size} packed now`);
      }
    }
    // Puts a unit's code (bytes or a compiled Module of `size` bytes) in
    // the table and the dispatcher's hash. reloc: see unitImports.
    // prebuilt: its function, or for a unit of a pack what fromPack gives (d: how far it moved).
    function install(rip, code, size, slot, reloc, prebuilt, d = reloc ? reloc.d : 0n) {
      if (dispatch && liveBytes + size > codeBudget) flush();
      else if (dispatch && entries >= maxEntries) { if (hbits < bits) growHash(); else flush(true); }
      noteMode(rip); // (a flush forgot it)
      liveBytes += size;
      unitBytes.set(rip, size);
      const t1 = host.now();
      const f = prebuilt || new WebAssembly.Instance(moduleOf(code), unitImports(reloc)).exports.run;
      unitDelta.set(rip, Number(BigInt.asIntN(32, d)));
      stats.compileMs += host.now() - t1;
      stats.units++;
      stats.wasmBytes += size;
      cache.set(rip, f);
      blocks.set(rip >>> 16, (blocks.get(rip >>> 16) || 0) + 1);
      if (dispatch) {
        // The translator's slot (the same in every thread), or the next free one.
        const idx = local(slot) || nextIndex++;
        if (idx >= table.length) table.grow(Math.max(table.length, idx + 1 - table.length));
        if (idx >= nextIndex) nextIndex = idx + 1;
        if (f.pack) {
          leavePack(rip);
          const h = openPack(f.pack);
          h.place(idx, f.k);
          h.n++;
          f.pack.uses[f.k]++;
          packK.set(rip, f.k);
          packUnit.set(rip, f.pack);
        } else table.set(idx, f);
        unitSlot.set(rip, idx);
        if (idx < counterSeen.length) { counterSeen[idx] = 0; idleAge[idx] = 0; }
        const dv = gv.dv;
        const e = entryOf(dv, rip);
        if (dv.getUint32(e, true) === 0) entries++;
        dv.setUint32(e + 4, idx, true);
        dv.setUint32(e, rip, true);
        if (idx < slotTagCount) dv.setUint32(slotTagBase + 4 * idx, rip, true);
      }
      return f;
    }

    // A unit got hot: compile it together with the translated units it was
    // seen exiting to (breadth first, transitively) into one region function,
    // which takes over the unit's table slot.
    function formRegion(rip) {
      if (!regionable(rip)) return; // (as hotAsync)
      const rips = regionRips(rip);
      const mode = modeOf(rip) === MODE32 ? MODE32 : rips.some((x) => modeOf(x) === 1) ? 1 : 0;
      const t0 = host.now();
      const bytes = host.translateRegion(new Uint32Array(rips), mode);
      stats.translateMs += host.now() - t0;
      if (bytes) installRegion(rips, bytes, bytes.length, null, mode);
    }
    function regionRips(rip) {
      const dv = gv.dv;
      const rips = [rip];
      let internal = false; // some recorded edge stays inside the region
      const is32 = modeOf(rip) === MODE32;
      for (let q = 0; q < rips.length && rips.length < MAX_REGION; q++) {
        const e = entryOf(dv, rips[q]);
        if (dv.getUint32(e, true) !== rips[q]) continue;
        for (let k = 0; k < SUCCESSORS && rips.length < MAX_REGION; k++) {
          const s = dv.getUint32(e + 16 + 4 * k, true);
          if (s === 0) break;
          if (rips.includes(s)) {
            internal = true;
          } else if (cache.has(s) && regionable(s) && (modeOf(s) === MODE32) === is32) { // (hotAsync: the region's mode)
            rips.push(s);
            internal = true;
          }
        }
      }
      if (host.log) {
        const e = entryOf(dv, rip), w = [];
        for (let k = 0; k < 16; k++) w.push(dv.getUint32(e + 4 * k, true).toString(16));
        host.log('hot 0x' + rip.toString(16) + ': region of ' + rips.map((r) => r.toString(16)).join(' ') + ' entry ' + w.join(' '));
      }
      // A unit with no edges back into the region is still recompiled: as a
      // region its hot call sites get their profiled targets inlined.
      return rips;
    }
    // (reloc: a relocatable region's (the Linux translator's, backend.cpp
    // CompileRegion) call inline cache slots, in this thread's numbering)
    const regionOf = new Map(); // rip -> its region's RIPs (pagedExit takes them apart)
    function installRegion(rips, code, size, reloc, mode) {
      const dv = gv.dv;
      if (liveBytes + size > codeBudget) return; // (over budget: the next miss flushes)
      liveBytes += size;
      const t1 = host.now();
      const ex = new WebAssembly.Instance(moduleOf(code), reloc ? unitImports(reloc, regionImports) : regionImports).exports;
      const members = [];
      stats.compileMs += host.now() - t1;
      stats.regions++; if (mode === 1) stats.pagedRegions = (stats.pagedRegions || 0) + 1;
      stats.wasmBytes += size;
      // Every unit the region kept gets its entry thunk: run for the first,
      // u<rip> for the others.
      for (const name of Object.keys(ex)) {
        const r = name === 'run' ? rips[0] : name[0] === 'u' ? parseInt(name.slice(1), 16) : -1;
        if (r < 0) continue;
        const e = entryOf(dv, r);
        if (dv.getUint32(e, true) === r) table.set(dv.getUint32(e + 4, true), ex[name]);
        // The unit's own code is dead now: drop our reference so the engine
        // can free it.
        cache.set(r, ex[name]);
        leavePack(r); // (nor its pack's)
        if (unitBytes.has(r)) {
          liveBytes -= unitBytes.get(r);
          unitBytes.delete(r);
        }
        inRegion.add(r);
        members.push(r);
        // (a paged region is never taken apart, nor is 32-bit code's, so its
        // units' own modules, and the machine code they hold, can go)
        if (mode === MODE32) modules.delete(mkey(r));
        else if (mode === 1) { modules.delete(mkey(r)); stats.pagedRegionUnits = (stats.pagedRegionUnits || 0) + 1; }
        else regionOf.set(r, members);
        stats.regionUnits++;
      }
    }

    // Runs guest code from `rip` until control reaches `stop`.
    function run(rip, stop) {
      if (dispatch) {
        for (;;) {
          rip = enter(rip, stop) >>> 0;
          if (rip === stop) return;
          if (rip === PAGED_EXIT) {
            rip = pagedExit();
            continue;
          }
          stats.misses++;
          compile(rip);
        }
      }
      while (rip !== stop) {
        let f = cache.get(rip);
        if (f === undefined) f = compile(rip);
        rip = f() >>> 0;
        if (rip === PAGED_EXIT) rip = pagedExit();
        stats.jsDispatches++;
      }
    }

    // Async mode: misses wait for their unit (the wasm stack is unwound by
    // then, so no JSPI is needed here; enter is still promising so that hot()
    // can suspend below it).
    const enterAsync = asyncMode && enter ? WebAssembly.promising(enter) : null;
    let epochSeen = host.epoch ? Atomics.load(host.epoch, 0) : 0;
    function newEpoch() {
      epochSeen = Atomics.load(host.epoch, 0);
      flush();
      stats.epochs = (stats.epochs || 0) + 1;
    }
    async function runAsync(rip, stop) {
      for (;;) {
        rip = (await enterAsync(rip, stop)) >>> 0;
        if (rip === stop) return;
        if (rip === PAGED_EXIT) {
          rip = pagedExit();
          continue;
        }
        stats.misses++;
        stats.topMisses = (stats.topMisses || 0) + 1;
        if (host.epoch && Atomics.load(host.epoch, 0) !== epochSeen) newEpoch();
        maybeEvict();
        noteMode(rip);
        let r = modules.get(mkey(rip)) || fromPack(mkey(rip));
        if (r && victims.delete(mkey(rip))) stats.victimHits = (stats.victimHits || 0) + 1;
        if (!r) {
          const t0 = host.now();
          r = await host.translateAsync(rip, modeOf(rip));
          stats.translateMs += host.now() - t0;
          if (!r) throw new Error('translation failed at 0x' + rip.toString(16));
          if (r.bundle) openBundle(r);
          if (!r.pack) modules.set(mkey(rip), r);
        }
        await place(rip, r);
      }
    }

    // (flushCode: drop all translated code; the kernel says when code went away)
    // (after a trap: what the dispatch knows about rip, to tell a stale entry
    // from a wrong module)
    function describe(rip) {
      const dv = gv.dv, e = entryOf(dv, rip), there = dv.getUint32(e, true) === rip;
      const idx = there ? dv.getUint32(e + 4, true) : -1, slot = unitSlot.get(rip);
      let entry = 'none';
      try { if (idx >= 0) entry = table.get(idx) === null ? 'null' : 'a function'; } catch (err) { entry = 'out of range'; }
      const tag = slot !== undefined && slot < slotTagCount ? dv.getUint32(slotTagBase + 4 * slot, true).toString(16) : '-';
      return `rip ${rip.toString(16)}: hash entry ${there ? 'at index ' + idx : 'none'} (table: ${entry}), unit slot ${slot}, slot tag ${tag}, mode ${modeOf(rip)}${stickySlow.has(rip) ? ' (sticky)' : ''}, ` +
        `cached modes [${[0, 1, 2, MODE32].filter((m) => modules.has(rip + m * M32)).join(',')}], installed ${cache.has(rip)}, ${entries} hash entries, table size ${table.length}`;
    }
    // A thread that has waited a while (host: thread_core.js syswait) lets
    // its code go, for the engine to free: an idle thread never misses, so
    // maybeEvict never runs for it, and what it ran once (Wine's and a game's
    // startup) stayed held. Called while its wasm stack waits in e.syswait:
    // safe as a miss is (see maybeEvict); what it runs when it wakes comes
    // back through misses. -> how many units went.
    function idleFlush() {
      const n = cache.size;
      if (!n && !modules.size) return 0;
      flush();
      stats.idleFlushes = (stats.idleFlushes || 0) + 1;
      stats.idleFlushed = (stats.idleFlushed || 0) + n;
      return n;
    }
    return { run, runAsync, compile, stats, wants, takeRegion: () => { if (asked) takeRegion(); }, dropCode, hasCode, newEpoch, idleFlush, packedNow: () => packed.size, epochSeen: () => epochSeen, liveUnits: () => cache.size - (packUnit.size - (packUnit.size >> 5)), packUnits: () => packUnit.size, packsHere: () => packHere.size, closePacks, inPacks, leaveGone, keptRunning, evicted: () => (stats.evicted || 0) + (stats.unheld || 0) + 1e6 * (stats.gcNudges || 0), maybeEvict, describe };
  }

  G.FexRuntime = { createRuntime, memViews };
})(globalThis);
