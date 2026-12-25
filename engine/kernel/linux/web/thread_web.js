// A Web Worker for guest threads (kernel/linux/thread_core.js): one, or with M:N
// (the page's mn), several of one process, whose waits suspend (JSPI) so the
// others run meanwhile. Each start message starts a thread; 'done' says
// which one ended.
'use strict';

importScripts('../../unitlink.js', '../../runtime.js', '../thread_core.js', 'chan_file.js');

// This thread's GPU channel (DXMT's calls), opened on its first: a file of
// its own, since calls block (for the GPU, a drawable) and some belong to
// their native thread, which the app gives each file.
const gpuOpen = (tid, origin, kind, nap) => openChanFile(`gpu-${tid}`, kind || 'gpu', origin, nap);

// Units come from the page, compiled once for every worker (see UnitCache).
const pending = new Map();
let nextId = 1;
const unitBroker = (space, rip, mode) => new Promise((res) => {
  const id = nextId++;
  pending.set(id, res);
  postMessage({ op: 'unit', id, space, rip, mode });
});
// (with the translator's channel: the worker has the bytes, the page the module)
// (a timer runs while a reply is due: the page's reply otherwise sometimes
// waited a second to be seen, though here in time -- the worker's run loop
// sleeping until its next timer)
let waiting = 0, nudge = null;
const due = (on) => {
  waiting += on ? 1 : -1;
  if (waiting && !nudge) nudge = setInterval(() => {}, 4);
  else if (!waiting && nudge) { clearInterval(nudge); nudge = null; }
};
// (how many modules this worker got, and how many of those JSC has collected
// here: every 10 s to the page, for its units line)
const mods = { got: 0, freed: 0, told: '' };
const modFin = typeof FinalizationRegistry !== 'undefined' ? new FinalizationRegistry(() => mods.freed++) : null;
setInterval(() => {
  const now = mods.got + ':' + mods.freed;
  if (now !== mods.told) { mods.told = now; postMessage({ op: 'mods', got: mods.got, freed: mods.freed }); }
}, 10000);
// (this worker's load, every second, the share of it its threads ran, and each
// thread's: a new thread goes to the least busy worker, and the busiest get
// one of their own the next session, session.js)
let ranWas = 0, ranBy = new Map(), ranAt = performance.now();
setInterval(() => {
  const ran = self.__ran, t = performance.now(), dt = Math.max(1, t - ranAt), share = (now, was) => Math.max(0, Math.min(1, (now - was) / dt));
  if (!ran) return;
  postMessage({ op: 'load', load: share(ran.ms, ranWas), threads: [...ran.by].map(([tid, ms]) => [tid, share(ms, ranBy.get(tid) || 0)]) });
  ranWas = ran.ms; ranBy = new Map(ran.by); ranAt = t;
}, 1000);
const moduleFor = (key, code) => new Promise((res) => {
  const id = nextId++;
  due(true);
  pending.set(id, (m) => {
    due(false);
    if (m && m.module) { mods.got++; if (modFin) modFin.register(m.module, 0); }
    res(m && m.module);
  });
  postMessage({ op: 'module', id, key, code, sent: performance.timeOrigin + performance.now() }, [code.buffer]);
});
// (localCompile: the worker compiles its units itself, no round trip through
// the page: its reply took ~0.9 ms to get back, ~1.1 ms a unit in all, while
// the page took 0.15 ms to compile; measured in a big game. Most units are one
// thread's own: 80% of the page's requests were for a module nobody had)
const moduleLocal = (code) => {
  const m = new WebAssembly.Module(code);
  mods.got++;
  if (modFin) modFin.register(m, 0);
  return m;
};
// (packs: units many to a module, compiled once by the page for every worker.
// A worker asks the page for one by its number; the first to need it brings
// the bytes. This worker's threads share what it got)
const packMods = new Map(); // number -> Promise<Module or null>
const packModule = (id, bytes) => {
  let p = packMods.get(id);
  if (!p) {
    const ask = (code) => new Promise((res) => {
      const n = nextId++;
      due(true);
      pending.set(n, (m) => { due(false); res(m); });
      postMessage({ op: 'pack', id: n, key: id, code }, code ? [code.buffer] : []);
    });
    p = ask().then((m) => {
      if (m && m.module) return m;
      const code = bytes();
      return code && ask(code);
    }).then((m) => (m && m.module) || null);
    packMods.set(id, p);
    p.then((m) => { if (!m) packMods.delete(id); });
  }
  return p;
};
// Every 5 s, which units of each pack this worker's threads use, for the page
// (session.js). By a timer, and by the threads as they go by: a busy thread
// with a worker of its own leaves timers no time, 10 s and more, and it's
// the one whose units matter most.
let packUseTimer = 0, packUseAt = 0;
const packUseTick = (now) => {
  if (now - packUseAt < 4900) return;
  packUseAt = now;
  postMessage({ op: 'packuse', use: FexLinuxThread.packUse() });
};
const dropPack = (id) => { packMods.delete(id); postMessage({ op: 'packdrop', key: id }); };
onmessage = (e) => {
  if (e.data.op === 'packs') { FexLinuxThread.packOrder(e.data.ask, e.data.leave); return; }
  if (e.data.op === 'unit') {
    // (a reply that took long to get here)
    if (e.data.replied && performance.timeOrigin + performance.now() - e.data.replied > 100)
      postMessage({ op: 'log', m: `[worker] a module's reply took ${(performance.timeOrigin + performance.now() - e.data.replied).toFixed(0)} ms to arrive` });
    const res = pending.get(e.data.id);
    pending.delete(e.data.id);
    res(e.data.module ? e.data : null);
    return;
  }
  const tid = e.data.tid;
  // (gcKickMs: this worker's engine collects that often, also while its threads
  // wait: a one-page wasm memory starts a full collection; see runtime.js gcPressure)
  // (gcIdleMs: adaptive, every gcKickMs only while this worker gets new modules
  // (a level load's code, then garbage), else every gcIdleMs: a full collection
  // costs its threads time, ~10% of the splash's frame rate at 1 s)
  if (e.data.gcKickMs && !self.gcKickTimer) {
    let gotAt = -1, kickedAt = 0;
    self.gcKickTimer = setInterval(() => {
      const t = performance.now();
      // (gcMods: new modules since the last one that make it worth it. One
      // was enough, and a big level brings ~10 a second to each worker: a
      // collection a second in each, 0.43 of a core)
      if (e.data.gcIdleMs && mods.got - gotAt < (e.data.gcMods || 1) && t - kickedAt < e.data.gcIdleMs) return;
      gotAt = mods.got;
      kickedAt = t;
      try { new WebAssembly.Memory({ initial: 1, maximum: 1 }); } catch (err) { /* next time */ }
    }, e.data.gcKickMs);
  }
  if (!packUseTimer) packUseTimer = setInterval(() => packUseTick(performance.now()), 5000);
  FexLinuxThread.runThread({ data: e.data, post: (m) => postMessage(m), unitBroker, moduleFor, moduleLocal, packModule, dropPack, packUseTick, gpuOpen }).then(
    () => postMessage({ op: 'done', tid }),
    (err) => { postMessage({ op: 'log', m: `[tid ${tid}] ${err}\n${err && err.stack ? err.stack : ''}` }); postMessage({ op: 'done', tid }); });
};
