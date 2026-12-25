// A session: the engine's page (engine.html) asks the app what to run
// (/session), starts the kernel's worker, and gives each guest thread the
// kernel starts a Web Worker, its own or a shared one. The app draws the
// screen and takes input itself (kworker_web.js, input_web.js), so the page
// shows nothing.
//
// The app hears of the session on /event: {event: 'up'}, {event: 'process', ...}
// when a Windows program starts or ends, {event: 'busy', tids} (the threads
// that need a worker of their own, by their number after the program's pid:
// the same each run, so the next session starts them so), {event: 'end', code}.
(function () {
  'use strict';

  const origin = location.origin;
  const get = async (p) => { const r = await fetch(origin + p); if (!r.ok) throw new Error(`${p}: ${r.status}`); return r; };
  // (a request that fails is sent again: the app's server is gone for a moment when the app comes back from the background)
  const post = async (path, body, tries = 20) => {
    for (; tries > 0; tries--) {
      try { await fetch(origin + path, { method: 'POST', body }); return; } catch (e) { await new Promise((r) => setTimeout(r, 250)); }
    }
  };
  const tell = (event) => post('/event', JSON.stringify(event));
  let pending = [];
  const log = (s) => pending.push(s.endsWith('\n') ? s : s + '\n');
  const flushLog = () => {
    if (!pending.length) return;
    const body = pending.join('');
    pending = [];
    post('/log', body, 4);
  };
  setInterval(flushLog, 250);

  // How the engine is tuned: what held 40 fps in a big Direct3D 11 game
  // within a web view's 2 GB. The session's `tune` changes any of it.
  const TUNE = {
    // the kernel's (../kernel.js): guest memory below 4 GB stays in place up to flatMB, after that new memory is paged through frames
    kernel: { pagedFramesMB: 192, pagedFlatMB: 300, pagedTightMB: 850, pagedBigMB: 16, pagedMinMB: 64, pagedFullMinMB: 0, spinMs: 0.05, kernGc: 1, ntLocal: true,
      win64: 'd3d11.dll,dxgi.dll', tsoMods: 'd3d11.dll,dxgi.dll,d3d10core.dll,d3d12.dll,winemetal.dll,winemetal.so' },
    // each guest thread's (../thread_core.js): how long code is kept, when regions are made
    thread: { unitBudget: 30000, evictMs: 120000, idleFlushMs: 10000, evictUnits: 0, victimMax: 0, victimMs: 15000, regionHot: 20, regionAfterMs: 30000,
      noRegions: false, pagedRegions: true, compactSlots: true, localCompile: true, gcKickMs: 1000, gcIdleMs: 10000, gcMods: 200, wakeAge: 3,
      kspinMs: 0.02, sliceMs: 5, sigLocal: true, yieldSpin: 256, packs: true, packSparse: 48, // (a pack with that many units in use or fewer, of 128, is compacted; 0: never)
      threadStats: false }, // (every 2 s, where each thread's time went, in the log: with diagnostics on, always)
    // workers: at most `shared` for a process's threads that share, the next one once each runs `pack`; `solo`: how many busy ones may have their own
    workers: { shared: 4, pack: 2, solo: 3, soloLoad: 0.35 },
  };

  async function main() {
    if (!self.crossOriginIsolated) throw new Error('not cross-origin isolated: no shared memory');
    if (!WebAssembly.Suspending || !Atomics.waitAsync) { tell({ event: 'end', code: 127, why: 'unsupported' }); return; } // (threads that wait inside wasm)
    const s = await (await get('/session')).json(), t = s.tune || {};
    const K = { ...TUNE.kernel, ...t.kernel }, T = { ...TUNE.thread, ...t.thread }, W = { ...TUNE.workers, ...t.workers };
    const cfg = await (await get('/xlat/config?space=0')).json();
    const dispatcher = new Uint8Array(await (await get('/xlat/dispatcher?space=0')).arrayBuffer());
    const state = await (await get('/xlat/state?space=0')).arrayBuffer();
    await get('/xlat/drop?space=0');

    // A channel to the app (chan_web.js), through a worker of its own.
    const chan = (name, kind, dataSize = 8 << 20) => {
      const mailbox = new SharedArrayBuffer(64), data = new SharedArrayBuffer(dataSize), w = new Worker('chan_web.js');
      w.onmessage = (e) => { if (e.data.op === 'log') log(e.data.m); };
      w.postMessage({ mailbox, data, origin, name: `${name}-ring`, kind });
      return { mailbox, data };
    };
    const xlat = chan('xlat', 'xlat'), kern = chan('kern', 'kern', 16 << 20), ui = chan('ui', 'ui', 16 << 20);
    const netCtl = new SharedArrayBuffer(4 * (16 + 4 * 1024)); // (net_chan.js NET_CTL)
    const bridge = new SharedArrayBuffer(16), bootEpoch = performance.timeOrigin + performance.now() - 1e6;
    // (the kernel's list of threads and what each waits for, in the log: for a session that hangs)
    self.madeiraDump = () => { Atomics.store(new Int32Array(bridge), 0, 1); };
    // The app ends the session: the registry is saved, then 'end' comes.
    self.madeiraStop = () => { if (kernel) Atomics.store(new Int32Array(bridge), 1, 1); else end(0); };

    // JSC frees code that was replaced only once every engine in the process
    // has collected since, and one that allocates little doesn't by itself: a
    // one-page wasm memory starts a collection. Often while code is being
    // compiled, else now and then.
    const units = FexLinuxThread.UnitCache(origin, undefined, 0);
    self.unitForgetMs = 2 * T.evictMs;
    let compiled = -1, kickedAt = 0;
    setInterval(() => {
      const now = performance.now(), c = units.stats.compiled;
      if (c === compiled && now - kickedAt < T.gcIdleMs) return;
      compiled = c;
      kickedAt = now;
      try { new WebAssembly.Memory({ initial: 1, maximum: 1 }); } catch (e) { /* next time */ }
    }, T.gcKickMs);

    // --- workers ---
    // A process's main thread and those the last sessions found busy
    // (s.solo) have a worker each; the rest share, a new one going to the
    // least busy. A thread stays where it starts: its wasm stack is there.
    const threads = new Map(), pools = new Map(), solo = new Set(s.solo || []); // (tid -> worker; pid -> its workers)
    let nextWid = 1, ending = false;
    let kernel = null, input = null, net = null, clock = null;
    const SLOTS = 1024, clockSab = new SharedArrayBuffer(64 + 16 * SLOTS); // (the kernel's MAX_SLOTS; clock_web.js)
    function workerFor(m) {
      const alone = m.tid === m.pid || solo.has(m.tid - m.pid), pool = pools.get(m.pid) || [], open = pool.filter((w) => !w.solo);
      pools.set(m.pid, pool);
      const cost = (w) => w.load + 0.02 * w.gts.size + 0.15 * w.placed;
      const least = !alone && open.length ? open.reduce((a, b) => (cost(b) < cost(a) ? b : a)) : null;
      if (least && (open.length >= W.shared || least.gts.size < W.pack)) { least.placed++; return least; }
      const w = new Worker('thread_web.js');
      Object.assign(w, { wid: nextWid++, pid: m.pid, solo: alone, gts: new Map(), load: 0, placed: 0, packs: new Set() }); // (gts: tid -> { free, killed })
      w.onmessage = (e) => fromWorker(w, e.data);
      w.onerror = (e) => log(`[worker of pid ${m.pid}] error: ${e.message}`);
      pool.push(w);
      return w;
    }
    function retire(w) {
      w.terminate();
      for (const key of [...w.packs]) letPack(w, key);
      for (const [tid, g] of w.gts) {
        g.free();
        if (threads.get(tid) === w) threads.delete(tid);
      }
      w.gts.clear();
      const pool = pools.get(w.pid);
      if (pool && pool.includes(w)) pool.splice(pool.indexOf(w), 1);
    }
    // a pack's number -> { module: Promise, held: by how many workers, ... } (thread_web.js packModule), or { come, wake } on its way
    const packs = new Map();
    const letPack = (w, key) => { const p = packs.get(key); if (w.packs.delete(key) && p && p.module) { p.held--; p.at = performance.now(); } };
    const ran = new Map(); // tid - pid -> { pid, load } of the busiest process's threads (thread_core.js says each one's share)
    function fromWorker(w, d) {
      switch (d.op) {
        case 'module':
          units.module(d.key, d.code).then((module) => w.postMessage({ op: 'unit', id: d.id, module }),
            (err) => { log(`[page] module: ${err}`); w.postMessage({ op: 'unit', id: d.id }); });
          break;
        case 'unit':
          units.get(d.space, d.rip, d.mode).then((r) => w.postMessage(Object.assign({ op: 'unit', id: d.id }, r)),
            (err) => { log(`[page] unit 0x${d.rip.toString(16)}: ${err}`); w.postMessage({ op: 'unit', id: d.id }); });
          break;
        case 'pack': { // (without the bytes: is it here? With them: compile it)
          const give = (p) => p.module.then((module) => { if (!w.packs.has(d.key)) { w.packs.add(d.key); p.held++; } w.postMessage({ op: 'unit', id: d.id, module }); }, none);
          const none = () => w.postMessage({ op: 'unit', id: d.id });
          let p = packs.get(d.key);
          if (d.code && !(p && p.module)) {
            const wake = p && p.wake;
            packs.set(d.key, p = { module: WebAssembly.compile(d.code), held: 0, bytes: d.code.length, at: performance.now(), born: performance.now(), askedAt: 0 });
            p.module.catch((err) => { log(`[page] pack ${d.key}: ${err}`); packs.delete(d.key); });
            if (wake) wake();
          }
          if (p && p.module) { give(p); break; }
          // (the first to ask brings it; others wait for that, not for long: it may have ended)
          if (!p) { packs.set(d.key, p = {}); p.come = new Promise((res) => { p.wake = res; setTimeout(res, 2000); }); none(); break; }
          p.come.then(() => { const q = packs.get(d.key); if (q && q.module) give(q); else { if (q === p) packs.delete(d.key); none(); } });
          break;
        }
        case 'packdrop': letPack(w, d.key); break;
        case 'packuse': w.packUse = d.use; w.heardAt = performance.now(); break;
        case 'log': log(d.m); break;
        case 'load': // (this worker's, and its threads' shares of it)
          w.load = 0.6 * w.load + 0.4 * d.load;
          w.placed *= 0.7;
          for (const [tid, share] of d.threads || []) {
            const r = ran.get(tid) || { pid: w.pid, load: 0 };
            r.load = 0.95 * r.load + 0.05 * share;
            ran.set(tid, r);
          }
          break;
        case 'done': {
          const g = w.gts.get(d.tid);
          if (!g) break;
          w.gts.delete(d.tid);
          if (threads.get(d.tid) === w) threads.delete(d.tid);
          g.free();
          if (!w.gts.size) retire(w);
          break;
        }
      }
    }
    // The threads busy enough, over the last minute or so, for a worker of
    // their own the next time (the main thread has one anyway).
    let told = '';
    setInterval(() => {
      const main = [...ran].filter(([tid, r]) => tid === r.pid).sort((a, b) => b[1].load - a[1].load)[0];
      if (!main || main[1].load < 0.2) return;
      const tids = [...ran].filter(([tid, r]) => r.pid === main[0] && tid !== r.pid && r.load > W.soloLoad).sort((a, b) => b[1].load - a[1].load)
        .slice(0, W.solo).map(([tid, r]) => tid - r.pid).sort((a, b) => a - b);
      if (tids.join() === told || !tids.length) return;
      told = tids.join();
      tell({ event: 'busy', tids });
    }, 30000);

    // (a pack no worker has goes, and with it its compiled code)
    // Packs are made of what ran at the same time once, and a big game moves
    // on: in its menu 600 of 800 had nine or fewer of their 128 units in use,
    // 120 of 200 MB. So those with the least go: their threads say what they
    // have of them (thread_core.js packIndex), the app links that in new
    // packs, and 30 s later it's left where it was and comes back from there.
    const compacted = new Map(); // a pack -> when it was left: one that comes back (too little of its file for a new one) stays, for a while
    function compactPacks(t) {
      const workers = new Set(threads.values()), use = new Map(), ask = [], leave = [];
      for (const w of workers) for (const [id, m] of w.packUse || []) { const u = use.get(id); if (u) for (let i = 0; i < 4; i++) u[i] |= m[i]; else use.set(id, m.slice()); }
      const bits = (m) => { let n = 0; for (let x of m) for (; x; x &= x - 1) n++; return n; };
      let used = 0;
      for (const [key, p] of packs) {
        if (!p.module || !p.held) continue;
        if (p.askedAt) {
          if (use.has(key)) used += bits(use.get(key));
          if (t - p.askedAt > 30000) { leave.push(key); p.askedAt = 0; compacted.set(key, t); }
          continue;
        }
        const n = use.has(key) ? bits(use.get(key)) : 0;
        used += n;
        if (n && n <= T.packSparse && t - p.born > 15000 && ask.length < 150 && !(t - compacted.get(key) < 300000)) { ask.push(key); p.askedAt = t; }
      }
      if (ask.length || leave.length) for (const w of workers) w.postMessage({ op: 'packs', ask, leave });
      let still = 0;
      for (const key of compacted.keys()) if (packs.has(key)) still++;
      return `${used} units of theirs in use; ${ask.length} to compact, ${leave.length} left, ${still} of those left are here`;
    }
    // A worker that says nothing (its threads take turns by themselves: one
    // that spins or blocks holds up the others for good): which, and who's on it
    setInterval(() => {
      const t = performance.now(), on = new Map();
      for (const [tid, w] of threads) { const l = on.get(w); if (l) l.push(tid); else on.set(w, [tid]); }
      for (const [w, l] of on) {
        if (!w.heardAt || t - w.heardAt < 10000 || w.stuckTold === w.heardAt) continue;
        w.stuckTold = w.heardAt;
        const says = { 1: 'the kernel', 2: 'a wait', 3: 'its turn', 4: 'code' };
        log(`[page] a worker says nothing for ${((t - w.heardAt) / 1000).toFixed(0)} s: ` + l.map((tid) => `${tid} ${says[w.gts.get(tid)?.waits()] || 'runs'}`).join(', '));
      }
    }, 5000);
    let packsTold = '';
    setInterval(() => {
      let n = 0, bytes = 0;
      const t = performance.now();
      for (const [key, p] of packs) {
        if (!p.module) continue;
        if (!p.held && (t - p.at > 5000 || compacted.has(key))) { packs.delete(key); continue; }
        n++;
        bytes += p.bytes;
      }
      const now = `${n} packs, ${(bytes / 1048576).toFixed(0)} MB` + (T.packSparse ? `; ${compactPacks(t)}` : '');
      if (now !== packsTold) log(`[page] ${packsTold = now}`);
    }, 10000);

    function end(code) {
      if (ending) return;
      ending = true;
      for (const w of new Set(threads.values())) w.terminate();
      if (input) input.terminate();
      if (clock) clock.terminate();
      if (net) net.terminate();
      if (kernel) kernel.terminate();
      flushLog();
      tell({ event: 'end', code });
    }
    kernel = new Worker('kworker_web.js');
    kernel.onerror = (e) => { log('kernel worker: ' + e.message); end(126); };
    kernel.onmessage = (e) => {
      const m = e.data;
      switch (m.op) {
        case 'ready':
          input = new Worker('input_web.js');
          input.onerror = (x) => log('input worker: ' + x.message);
          input.postMessage({ origin, ksab: m.ksab, inputSab: m.inputSab, padSab: m.padSab });
          net = new Worker('net_web.js');
          net.onerror = (x) => log('network worker: ' + x.message);
          net.postMessage({ origin, ctl: netCtl, ksab: m.ksab });
          tell({ event: 'up' });
          break;
        case 'spawn': {
          const w = workerFor(m);
          threads.set(m.tid, w);
          if (!clock) {
            new Float64Array(clockSab, 8, 1)[0] = performance.timeOrigin + performance.now();
            clock = new Worker('clock_web.js');
            clock.onerror = (x) => log('clock worker: ' + x.message);
            clock.postMessage({ clockSab, ntSab: m.ntSab, mem: m.mem, slots: SLOTS });
          }
          // (the slot is free again once its thread can't touch it)
          const free = () => setTimeout(() => Atomics.store(new Int32Array(m.ksab), ((256 + m.slot * 128) >> 2) + 26, 0), 200);
          w.gts.set(m.tid, { free, killed: false, waits: () => Atomics.load(new Int32Array(m.ksab), ((256 + m.slot * 128) >> 2) + 19) });
          w.postMessage({ ...m, ...T, clockSab, solo: w.solo, wid: w.wid, cfg, dispatcher, xlat: origin, mn: true, codeEpoch: units.epoch.buffer,
            xlatMailbox: xlat.mailbox, xlatData: xlat.data, bootEpoch: m.bootEpoch ?? bootEpoch, threadStats: !!(s.verbose || T.threadStats) });
          break;
        }
        case 'kill': {
          // (its worker goes if all it runs are killed; a thread running guest
          // code in a shared one ends at its next syscall, the kernel having
          // told its slot to exit)
          const w = threads.get(m.tid), g = w && w.gts.get(m.tid);
          if (!g) break;
          g.killed = true;
          if ([...w.gts.values()].every((x) => x.killed)) retire(w);
          break;
        }
        case 'write': log(new TextDecoder().decode(m.bytes)); break;
        case 'log': log(m.m); break;
        case 'process': { const { op, ...event } = m; tell({ ...event, event: 'process', what: m.event }); break; }
        case 'exit': end(m.code); break;
      }
    };
    kernel.postMessage({ cfg, state, kernChan: kern, uiChan: ui, netCtl, uid: s.uid, gid: s.gid, argv: s.argv, cwd: s.cwd, cpus: s.cpus || 4, display: s.display,
      env: Object.entries(s.env).map(([k, v]) => `${k}=${v}`), bridge, bootEpoch, tune: { ...K, verbose: !!s.verbose, appPorts: s.appPorts || [] } });
  }
  main().catch((e) => { log('[page] ' + (e.stack || e)); flushLog(); tell({ event: 'end', code: 127 }); });
})();
