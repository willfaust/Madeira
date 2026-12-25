// Runs an x86-64 Linux program (static, or dynamic against musl) under the
// guest kernel (kernel/linux/) with its code translated live by fexserve --linux:
//   node --experimental-wasm-jspi tools/linuxrun.js [options] <program> [args...]
// Options:
//   --mount /guest=/host   add a mount (defaults below)
//   --env K=V              environment (defaults: HOME, PATH, USER, LANG)
//   --cwd /dir             working directory
//   --xlat http://...      a running translator (default: start out/fexserve)
//   --trace                log every syscall
//   --xopts "k=v ..."      translator options (src/translator.h), e.g. hot=0
//   --timeout S            after S seconds, show what every thread is doing and stop
//   --region-after S       threads make regions (hot code compiled together) once S seconds old (default 30)
//   --screenshot file.png  a display for Wine (dlls/win32u/wasmdrv.c): the screen as it ends up
// Default mounts: / = build/linuxroot/root, /lib = the musl sysroot's lib,
// /opt/wine = build/wine-install/opt/wine, /tmp and /home under
// build/linuxroot, /test = build/test.
'use strict';

const { Worker } = require('worker_threads');
const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');

const HERE = __dirname;
const linuxMounts = require('./linuxmounts.js');

async function main() {
  const args = process.argv.slice(2);
  let mounts = [];
  const env = {};
  let cwd = null, xlat = null, trace = false, traceExec = false, xopts = '', timeout = 0, regionAfterMs = 30000, screenshot = null;
  while (args.length && args[0].startsWith('--')) {
    const a = args.shift();
    if (a === '--mount') { const [g, h] = args.shift().split('='); mounts.push([g, h]); }
    else if (a === '--env') { const kv = args.shift(), i = kv.indexOf('='); env[kv.slice(0, i)] = kv.slice(i + 1); }
    else if (a === '--cwd') cwd = args.shift();
    else if (a === '--xlat') xlat = args.shift();
    else if (a === '--trace') trace = true;
    else if (a === '--trace-exec') traceExec = true;
    else if (a === '--xopts') xopts = args.shift();
    else if (a === '--timeout') timeout = Number(args.shift());
    else if (a === '--region-after') regionAfterMs = 1000 * Number(args.shift());
    else if (a === '--screenshot') screenshot = args.shift();
    else throw new Error('unknown option ' + a);
  }
  if (!args.length && !process.env.FEXWASM_RESTORE) {
    console.error('usage: node --experimental-wasm-jspi tools/linuxrun.js [options] <program> [args...]');
    process.exit(2);
  }
  mounts = linuxMounts.mounts(mounts);
  // LD_LIBRARY_PATH: musl's dynamic linker finds a library's NEEDED entries
  // (Wine's unix libraries need "ntdll.so") by search, not by the soname of
  // what is already loaded; found again this way, the loaded copy is reused.
  const envv = Object.assign({ HOME: '/home/user', USER: 'user', PATH: '/opt/wine/bin:/usr/bin:/bin', LANG: 'en_US.UTF-8',
    LD_LIBRARY_PATH: '/opt/wine/lib/wine/x86_64-unix' }, env);

  let server = null;
  if (!xlat) {
    // (a port that's free: runs beside each other must not share a translator)
    const port = await new Promise((ok) => { const n = require('net').createServer().listen(0, '127.0.0.1', () => { const p = n.address().port; n.close(() => ok(p)); }); });
    xlat = `http://127.0.0.1:${port}`;
    // (memory paged by the kernel moves: the code has to look it up, as the app's does, engine/host/Translator.swift)
    if (process.env.FEXWASM_PAGED === '1' && !/\bpaged=/.test(xopts)) xopts = 'paged=1 tsosel=3 tlbbits=12 direct=1 ' + xopts;
    server = spawn(path.join(HERE, '..', 'out', 'fexserve'), ['--linux', String(port), xopts], { stdio: ['ignore', 'inherit', 'pipe'] });
    server.stderr.on('data', (d) => {
      const s = d.toString();
      if (!/^fexserve on/.test(s)) process.stderr.write(s.split('\n').filter(Boolean).map((l) => '[fexserve] ' + l + '\n').join(''));
    });
    for (let i = 0; ; i++) {
      try { await fetch(xlat + '/xlat/stats?space=0'); break; } catch (e) { if (i > 100) throw e; await new Promise((r) => setTimeout(r, 20)); }
    }
  }
  const get = async (p) => { const r = await fetch(xlat + p); if (!r.ok) throw new Error(p + ' ' + r.status); return r; };
  const cfg = await (await get('/xlat/config?space=0')).json();
  const dispatcher = new Uint8Array(await (await get('/xlat/dispatcher?space=0')).arrayBuffer());
  const state = new Uint8Array(await (await get('/xlat/state?space=0')).arrayBuffer());
  await get('/xlat/drop?space=0');

  const bridge = new SharedArrayBuffer(16); // [0] call done, [1] result, [2] dump request
  const b32 = new Int32Array(bridge);
  const done = (v) => { b32[1] = v || 0; Atomics.store(b32, 0, 1); Atomics.notify(b32, 0); };
  const bootEpoch = performance.timeOrigin + performance.now() - 1e6;
  const t0 = performance.now();
  const threads = new Map();
  const threadStats = [];
  const kernel = new Worker(path.join(HERE, '..', 'kernel', 'linux', 'kworker.js'), {
    workerData: { cfg, state, mounts, argv: args, env: Object.entries(envv).map(([k, v]) => `${k}=${v}`), bridge, cwd: cwd || '/', trace, traceExec, bootEpoch,
      display: screenshot ? '1024x768' : null },
  });
  const { Compositor, png } = require('../kernel/linux/compositor.js');
  const screen = screenshot ? new Compositor(1024, 768) : null;
  const finish = (code) => {
    const ms = performance.now() - t0;
    if (screen) {
      const zlib = require('zlib');
      fs.writeFileSync(screenshot, png(screen.compose(), screen.width, screen.height, zlib.deflateSync, zlib.crc32));
      console.error(`[linuxrun] screenshot ${screenshot}: ${screen.windows.size} windows, ${screen.frame} updates`);
    }
    if (code === 124) console.error(`[linuxrun] units: ${units.stats.requests} requests, ${units.stats.compiled} modules compiled; translator ${Math.round(units.stats.fetchMs)} ms, compile waits ${Math.round(units.stats.compileMs)} ms`);
    console.error(`[linuxrun] exit ${code} after ${ms.toFixed(0)} ms`);
    for (const w of threads.values()) w.terminate();
    kernel.terminate();
    if (server) server.kill();
    process.exit(code);
  };
  // units, compiled once for all the thread workers
  require('vm').runInThisContext(fs.readFileSync(path.join(HERE, '..', 'kernel', 'linux', 'thread_core.js'), 'utf8'));
  if (process.env.FEXWASM_BATCH) globalThis.unitCode = true; // (the threads pack units: they need their bytes)
  const units = globalThis.FexLinuxThread.UnitCache(xlat, undefined, Number(process.env.FEXWASM_CODE_EPOCH_MB || 0) * (1 << 20)); // (code epochs: see UnitCache)
  // FEXWASM_HEAPSTATS=S: every S seconds, the JS heaps (the kernel's and the threads' biggest)
  if (process.env.FEXWASM_HEAPSTATS) {
    const mb = (x) => (x / 1e6).toFixed(0);
    setInterval(async () => {
      try {
        const k = await kernel.getHeapStatistics();
        const ts = [];
        for (const [tid, w] of threads) { try { ts.push([tid, await w.getHeapStatistics()]); } catch (e) { /* gone */ } }
        ts.sort((a, b) => b[1].used_heap_size - a[1].used_heap_size);
        const sum = ts.reduce((a, [, h]) => a + h.used_heap_size, 0), ext = ts.reduce((a, [, h]) => a + h.external_memory, 0);
        // FEXWASM_HEAPSNAP=tid: that thread's heap, once it's past 60 MB, to /tmp/fexwasm-<tid>.heapsnapshot
        const snapTid = Number(process.env.FEXWASM_HEAPSNAP || 0), sw = snapTid && threads.get(snapTid);
        if (sw && !globalThis.snapDone && (ts.find(([t]) => t === snapTid) || [0, {}])[1].used_heap_size > 60e6) {
          globalThis.snapDone = true;
          const st = await sw.getHeapSnapshot();
          st.pipe(fs.createWriteStream(`/tmp/fexwasm-${snapTid}.heapsnapshot`)).on('finish', () => console.error('[heap] snapshot written'));
        }
        console.error(`[heap] kernel ${mb(k.used_heap_size)} MB (external ${mb(k.external_memory)}); ${ts.length} threads ${mb(sum)} MB (external ${mb(ext)}); biggest ${ts.slice(0, 4).map(([t, h]) => `${t}:${mb(h.used_heap_size)}`).join(' ')}; main ${mb(process.memoryUsage().heapUsed)}`);
      } catch (e) { console.error('[heap] ' + e.message); }
    }, 1000 * Number(process.env.FEXWASM_HEAPSTATS));
  }
  kernel.on('message', async (m) => {
    switch (m.op) {
      case 'spawn': {
        const w = new Worker(path.join(HERE, '..', 'kernel', 'linux', 'thread.js'), {
          workerData: { regionBg: process.env.FEXWASM_REGIONBG === '1', mn: process.env.FEXWASM_MN === '1', solo: process.env.FEXWASM_SOLO === '1', threadStats: process.env.FEXWASM_TSTATS === '1', packs: process.env.FEXWASM_PACKS === '1', packLookMs: Number(process.env.FEXWASM_PACKLOOK || 0), ntSab: m.ntSab, ntProc: m.ntProc, pid: m.pid, tid: m.tid, tb: m.tb, it: m.it, itSize: m.itSize, mem: m.mem, wx: m.wx, space: m.space, slot: m.slot, ksab: m.ksab, cfg, dispatcher, xlat, traceCode: !!process.env.FEXWASM_TRACECODE, codeEpoch: units.epoch.buffer,
            bootEpoch: m.bootEpoch ?? bootEpoch,
            regionAfterMs: regionAfterMs, noRegions: !!process.env.FEXWASM_NOREGIONS, compactSlots: process.env.FEXWASM_COMPACT !== '0', evictMs: 1000 * Number(process.env.FEXWASM_EVICT || 0), retain: Number(process.env.FEXWASM_RETAIN || 0), evictUnits: Number(process.env.FEXWASM_EVICT_UNITS || 0), pagedDebug: !!process.env.FEXWASM_PAGED_DEBUG, batchK: Number(process.env.FEXWASM_BATCH || 0), batchAgeMs: process.env.FEXWASM_BATCH_AGE_MS ? Number(process.env.FEXWASM_BATCH_AGE_MS) : undefined, batchKeep: !!process.env.FEXWASM_BATCH_KEEP },
          resourceLimits: { stackSizeMb: 8 },
        });
        threads.set(m.tid, w);
        // the slot is free again only once this worker is gone
        w.on('exit', () => {
          const k32 = new Int32Array(m.ksab);
          Atomics.store(k32, ((256 + m.slot * 128) >> 2) + 26, 0);
          if (threads.get(m.tid) === w) threads.delete(m.tid);
        });
        w.on('message', (x) => {
          if (x.op === 'unit') {
            units.get(x.space, x.rip, x.mode).then((r) => w.postMessage(Object.assign({ op: 'unit', id: x.id }, r)),
              (e) => { console.error(`[linuxrun] unit 0x${x.rip.toString(16)}: ${e}`); w.postMessage({ op: 'unit', id: x.id }); });
          } else if (x.op === 'log') console.error(x.m);
          else if (x.op === 'threadStats') threadStats.push(x);
        });
        w.on('error', (e) => console.error(`[tid ${m.tid}] worker error:`, e));
        break;
      }
      case 'kill': {
        const w = threads.get(m.tid);
        if (w) { threads.delete(m.tid); w.terminate(); }
        break;
      }
      case 'code': {
        if (process.env.FEXWASM_LOGCODE) console.error(`[linuxrun] code space ${m.space} ${m.addr.toString(16)}+${m.bytes.length.toString(16)} abi ${m.abi || 0}`);
        const r = await fetch(`${xlat}/xlat/code?space=${m.space}&addr=${m.addr.toString(16)}&abi=${m.abi || 0}`, { method: 'POST', body: m.bytes });
        done(r.ok ? 0 : 1);
        break;
      }
      case 'uncode':
        if (process.env.FEXWASM_LOGCODE) console.error(`[linuxrun] uncode space ${m.space} ${m.addr.toString(16)}+${m.size.toString(16)}`);
        await fetch(`${xlat}/xlat/uncode?space=${m.space}&addr=${m.addr.toString(16)}&size=${m.size.toString(16)}`);
        done(0);
        break;
      case 'drop':
        await fetch(`${xlat}/xlat/drop?space=${m.space}`);
        done(0);
        break;
      case 'write':
        (m.fd === 2 ? process.stderr : process.stdout).write(Buffer.from(m.bytes));
        break;
      case 'display':
        if (screen) screen.message(m.msg);
        break;
      case 'input': {
        // FEXWASM_PAD='buttons lt rt lx ly rx ry': a controller, as XInput has it, held so and let go in turn (3 s each)
        if (process.env.FEXWASM_PAD) {
          const p = process.env.FEXWASM_PAD.trim().split(/\s+/).map(Number), dv = new DataView(m.padSab);
          let n = 0;
          const set = () => {
            const held = n++ & 1;
            Atomics.add(new Int32Array(m.padSab), 7, 1); // (odd: being written)
            dv.setUint32(0, n, true); dv.setUint32(4, 1, true); dv.setUint16(8, held * p[0], true); dv.setUint8(10, held * p[1]); dv.setUint8(11, held * p[2]);
            for (let i = 0; i < 4; i++) dv.setInt16(12 + 2 * i, held * p[3 + i], true);
            Atomics.add(new Int32Array(m.padSab), 7, 1);
          };
          set();
          setInterval(set, 3000).unref();
        }
        // FEXWASM_CLICKS=x.y.ms|...: taps on the display (testing input)
        const in32 = new Int32Array(m.inputSab), k32 = new Int32Array(m.ksab);
        const send = (type, x, y, flags, data) => {
          const w = Atomics.load(in32, 0), e = 2 + (((w % 256) + 256) % 256) * 5;
          in32.set([type, x, y, flags, data], e);
          Atomics.store(in32, 0, (w + 1) | 0);
          Atomics.add(k32, 0, 1);
          Atomics.notify(k32, 0);
        };
        for (const c of (process.env.FEXWASM_CLICKS || '').split('|').filter(Boolean)) {
          const [x, y, ms] = c.split('.').map(Number);
          setTimeout(() => { send(0, x, y, 0x8001, 0); send(0, x, y, 0x8003, 0); setTimeout(() => send(0, x, y, 0x8005, 0), 80); console.error(`[linuxrun] tap ${x},${y}`); }, ms);
        }
        // FEXWASM_MOVES='dx dy ms n': n relative moves, 16 ms apart, from ms on
        if (process.env.FEXWASM_MOVES) {
          const [dx, dy, ms, n] = process.env.FEXWASM_MOVES.trim().split(/\s+/).map(Number);
          for (let i = 0; i < n; i++) setTimeout(() => send(0, dx, dy, 1, 0), ms + 16 * i);
        }
        break;
      }
      case 'log':
        console.error(m.m);
        break;
      case 'exit':
        if (m.byNr) console.error(`[linuxrun] ${m.syscalls} kernel syscalls; top: ${m.byNr.map(([n, c]) => n + ':' + c).join(' ')}`);
        if (m.msByNr) console.error(`[linuxrun] kernel: handlers ${m.handlerMs} ms (top ${m.msByNr.map(([n, ms]) => n + ':' + ms).join(' ')}), shared-memory sync ${m.syncMs} ms, idle ${m.idleMs} ms`);
        (async () => {
          // the translator's work, all spaces
          const tot = await (await fetch(`${xlat}/xlat/totals`)).json();
          console.error(`[linuxrun] units: ${units.stats.requests} requests, ${units.stats.compiled} modules compiled (${(units.stats.compiledBytes / 1e6).toFixed(1)} MB); translator ${Math.round(units.stats.fetchMs)} ms, compile waits ${Math.round(units.stats.compileMs)} ms`);
          console.error(`[linuxrun] translator: ${tot.units} units ${tot.regions} regions (${tot.cacheHits} from memory, ${tot.diskHits} from disk), fex ${Math.round(tot.fexMs)} ms, units ${Math.round(tot.unitMs)} ms, regions ${Math.round(tot.regionMs)} ms; ` +
            `${tot.guestInsts} guest instructions, ${(tot.unitBytes / 1e6).toFixed(1)} MB of units (${(tot.unitBytes / tot.guestInsts).toFixed(1)} bytes each)`);
        })().finally(() => setTimeout(() => {
          const sum = { top: 0, waited: 0, redirects: 0, drops: 0, unwound: {} };
          for (const s of threadStats) {
            sum.top += s.rt.topMisses || 0; sum.waited += s.rt.waitedMisses || 0;
            sum.deep = (sum.deep || 0) + (s.stats.deepExits || 0);
            sum.redirects += s.stats.redirects || 0; sum.drops += s.stats.redirectDrops || 0;
            for (const [k, v] of Object.entries(s.rt.unwound || {})) sum.unwound[k] = (sum.unwound[k] || 0) + v;
          }
          console.error(`[linuxrun] misses: ${sum.top} unwound to the top, ${sum.waited} waited (JSPI); miss unwinds by cause ${JSON.stringify(sum.unwound)}; redirects ${sum.redirects} (${sum.drops} code drops); ${sum.deep} calls too deep`);
          for (const s of threadStats) {
            const t = s.tstats;
            console.error(`[linuxrun] tid ${s.tid}: ${s.stats.kcalls} kernel calls, ${s.stats.local} local; ${t.units} units ${t.regions} regions, fetch ${t.fetchMs.toFixed(0)} ms, compile ${t.compileMs.toFixed(0)} ms, kernel wait ${s.stats.kwaitMs.toFixed(0)} ms, alive ${s.stats.aliveMs.toFixed(0)} ms`);
            if (s.rt && (s.rt.packed || s.rt.packFailed)) console.error(`[linuxrun] tid ${s.tid}: packed ${s.rt.packed || 0} units in ${s.rt.packs || 0} modules (${(s.rt.packMs || 0).toFixed(0)} ms), ${s.rt.packFailed || 0} packs failed`);
          }
          const all = threadStats.reduce((a, s) => a + (s.tstats.bytes || 0), 0);
          console.error(`[linuxrun] ${threadStats.length} threads compiled ${(all / 1e6).toFixed(1)} MB of wasm; guest memory ${m.memInfo || '?'}`);
          finish(m.code);
        }, 100));
        break;
    }
  });
  kernel.on('error', (e) => { console.error('kernel worker error:', e); finish(126); });
  if (timeout) {
    setTimeout(() => {
      console.error(`[linuxrun] timeout after ${timeout} s; threads:`);
      Atomics.store(b32, 2, 1);
      setTimeout(() => finish(124), 1500);
    }, timeout * 1000);
  }
}

main().catch((e) => { console.error(e); process.exit(1); });
