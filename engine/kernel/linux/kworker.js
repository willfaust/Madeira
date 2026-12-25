// The kernel worker on Node (tools/linuxrun.js starts it): the kernel's loop,
// with the host services it needs from the main thread (thread workers,
// translator requests, the console) passed as messages. Translator requests
// that must finish before the syscall returns wait on a shared word.
'use strict';

const { workerData, parentPort } = require('worker_threads');
const { Kernel } = require('./kernel.js');
require('./syscalls.js');
require('./snapshot.js');
const { NodeVfs } = require('./vfs_node.js');
const { WebVfs } = require('./vfs_web.js');
const { writeSnapshot, readSnapshot } = require('./snapshot.js');
const fs = require('fs');
const linuxMounts = require('../../tools/linuxmounts.js');
const { nodeNet } = require('./net_node.js');
// FEXWASM_WEBVFS=1: the page's in-memory file system (writes stay in memory),
// as snapshots need; FEXWASM_SNAPSHOT=file with FEXWASM_SNAPSHOT_AT=seconds:
// save the system then (FEXWASM_SNAPSHOT_EXIT=1: and stop); FEXWASM_RESTORE=file:
// start from a saved system instead of argv.
// FEXWASM_APPFS="guest=upper:lower:root;...": the files as the app has them
// (vfs_app.js, host/fs through out/hostd); the other mounts read-only.
const E = process.env;
function appVfs() {
  const { execFileSync, spawn } = require('child_process'), path = require('path'), { AppVfs } = require('./vfs_app.js');
  const dir = fs.mkdtempSync(path.join(require('os').tmpdir(), 'hostd-')), fifo = [path.join(dir, 'in'), path.join(dir, 'out')];
  execFileSync('/usr/bin/mkfifo', fifo);
  const mine = E.FEXWASM_APPFS.split(';').filter(Boolean).map((m) => { const [g, r] = m.split('='); return [g, ...r.split(':').map((x) => x || '-'), '-', '-'].slice(0, 4); });
  const rest = mounts.filter(([g]) => g !== '/' && g !== '/tmp' && g !== '/home' && !mine.some((m) => m[0] === g)).map(([g, h]) => [g, '-', h, h]);
  spawn(path.join(__dirname, '..', '..', 'out', 'hostd'), [...fifo, ...[...mine, ...rest].flat()], { stdio: ['ignore', 'inherit', 'inherit'] });
  const to = fs.openSync(fifo[0], 'w'), from = fs.openSync(fifo[1], 'r'), MAX = 8 << 20, resp = new Uint8Array(MAX), h = Buffer.alloc(4);
  fs.rmSync(dir, { recursive: true });
  const all = (b, n) => { for (let o = 0; o < n;) { const k = fs.readSync(from, b, o, n - o, null); if (!k) throw new Error('hostd ended'); o += k; } };
  const put = (b) => { for (let o = 0; o < b.length;) o += fs.writeSync(to, b, o, b.length - o); };
  return new AppVfs({
    resp, max: MAX - 64,
    call(op, flags, a, b, c, bytes) {
      const n = bytes ? bytes.length : 0, r = Buffer.alloc(36 + n);
      r.writeUInt32LE(32 + n, 0); r.writeUInt32LE(op, 4); r.writeUInt32LE(flags, 8);
      r.writeBigUInt64LE(BigInt(a), 12); r.writeBigUInt64LE(BigInt(b), 20); r.writeBigUInt64LE(BigInt(c), 28);
      if (n) r.set(bytes, 36);
      put(r);
      all(h, 4);
      const got = h.readInt32LE(0);
      if (got > 0) all(resp, got);
      return got;
    },
  }, process.getuid(), process.getgid());
}
const webVfs = () => new WebVfs(linuxMounts.index(mounts).entries, (p) => new Uint8Array(fs.readFileSync(linuxMounts.hostOf(mounts, p))),
  process.getuid(), process.getgid());

const { cfg, state, mounts, argv, env, bridge, cwd, trace, bootEpoch, traceExec, display } = workerData;
const b32 = new Int32Array(bridge);
function call(msg, transfer) {
  Atomics.store(b32, 0, 0);
  parentPort.postMessage(msg, transfer || []);
  while (Atomics.load(b32, 0) === 0) Atomics.wait(b32, 0, 0);
  return b32[1];
}

let kernel;
const host = {
  vfs: E.FEXWASM_RESTORE ? null : E.FEXWASM_APPFS ? appVfs() : E.FEXWASM_WEBVFS || E.FEXWASM_SNAPSHOT ? webVfs() : new NodeVfs(mounts),
  loadVfs: (state, blob) => WebVfs.load(state, blob, (p) => new Uint8Array(fs.readFileSync(linuxMounts.hostOf(mounts, p))), process.getuid(),
    process.getgid(), linuxMounts.index(mounts).entries), // (with the host's files as they are now)
  state: new Uint8Array(state),
  uid: process.getuid(),
  gid: process.getgid(),
  cpus: 4,
  // the network (net.js), through out/nethost; FEXWASM_NET=0: the guest's loopback only.
  // FEXWASM_NET_ALIAS: the address at which the guest finds this Mac's own 127.0.0.1
  net: E.FEXWASM_NET === '0' ? null : nodeNet(E.FEXWASM_NET_ALIAS || '10.0.2.2', () => kernel.ksab),
  cwd,
  trace,
  traceExec,
  peek: process.env.FEXWASM_PEEK,
  dumpStacks: !!process.env.FEXWASM_DUMPSTACKS,
  traceSig: !!process.env.FEXWASM_TRACESIG,
  win64: process.env.FEXWASM_WIN64,
  tsoMods: process.env.FEXWASM_TSO_MODS, // (kernel.js abiFor)
  traceShm: !!process.env.FEXWASM_SHMTRACE,
  sharedSpace: !process.env.FEXWASM_SEPARATE, // every process in one memory
  memLog: Number(process.env.FEXWASM_MEMLOG || 0),
  // paged memory (pager.js): FEXWASM_PAGED=1, the frame pool (MB), how big a mapping goes above 4 GB (MB)
  paged: process.env.FEXWASM_PAGED === '1',
  verbose: process.env.FEXWASM_VERBOSE === '1',
  pagedFramesMB: Number(process.env.FEXWASM_PAGED_FRAMES_MB || 256),
  pagedMinMB: Number(process.env.FEXWASM_PAGED_MIN_MB ?? 64),
  pagedFullMinMB: Number(process.env.FEXWASM_PAGED_FULL_MIN_MB ?? 4),
  pagedCheck: process.env.FEXWASM_PAGED_CHECK === '1',
  pagedPoison: process.env.FEXWASM_PAGED_POISON === '1',
  // (Wine's allocations go there from this big (MB), and all once this much flat memory is in use: fexwasm_paged)
  pagedBigMB: Number(process.env.FEXWASM_PAGED_BIG_MB ?? 16),
  pagedFlatMB: Number(process.env.FEXWASM_PAGED_FLAT_MB ?? 1024),
  pagedTightMB: Number(process.env.FEXWASM_PAGED_TIGHT_MB ?? 900),
  echoLogs: !!process.env.FEXWASM_ECHOLOGS,
  freezeTest: Number(process.env.FEXWASM_FREEZETEST || 0),
  // (display: the guest's windows go to the main thread's compositor)
  display: display ? (msg, transfer) => parentPort.postMessage({ op: 'display', msg }, transfer || []) : null,
  displaySize: display,
  processes: (e) => { if (e.event === 'steam') parentPort.postMessage({ op: 'log', m: `[host] a program asks Steam to start app ${e.app}` }); },
  traceInput: !!process.env.FEXWASM_TRACEINPUT,
  spawnThread: (info) => parentPort.postMessage(Object.assign({ op: 'spawn' }, info)),
  killThread: (tid) => parentPort.postMessage({ op: 'kill', tid }),
  code: (space, addr, view, abi = 0) => { const bytes = view.slice(); return call({ op: 'code', space, addr, bytes, abi }, [bytes.buffer]); },
  uncode: (space, addr, size) => call({ op: 'uncode', space, addr, size }),
  dropSpace: (space) => call({ op: 'drop', space }),
  write: (fd, bytes) => parentPort.postMessage({ op: 'write', fd, bytes }, [bytes.buffer]),
  exit: (code, k) => {
    k.done = true;
    const byNr = [...k.stats.byNr].sort((a, b) => b[1] - a[1]).slice(0, 12);
    const msByNr = [...k.stats.msByNr].sort((a, b) => b[1] - a[1]).slice(0, 8).map(([n, ms]) => [n, Math.round(ms)]);
    if (k.syncStats) for (const [key, n] of [...k.syncStats].sort((a, b) => b[1] - a[1]).slice(0, 12)) console.error(`[sync] ${n}x ${key}`);
    parentPort.postMessage({ op: 'exit', code, memInfo: k.memInfo(), syscalls: k.stats.syscalls, byNr, msByNr, syncMs: Math.round(k.stats.syncMs), handlerMs: Math.round(k.stats.handlerMs), idleMs: Math.round(k.stats.idleMs) });
  },
  log: (m) => parentPort.postMessage({ op: 'log', m }),
};
function snapshotLater(k) {
  k.addTimer(Number(E.FEXWASM_SNAPSHOT_AT || 30) * 1000, () => {
    const t0 = performance.now();
    k.freeze(5000, (err) => {
      if (err) return k.log(`[snapshot] no: ${err}`);
      const t1 = performance.now();
      const snap = k.snapshot();
      const fd = fs.openSync(E.FEXWASM_SNAPSHOT, 'w');
      const bytes = writeSnapshot(snap, (b) => fs.writeSync(fd, b));
      fs.closeSync(fd);
      k.log(`[snapshot] ${k.threads.size} threads frozen in ${(t1 - t0).toFixed(0)} ms; saved ${(fs.statSync(E.FEXWASM_SNAPSHOT).size / 1e6).toFixed(1)} MB ` +
        `(${snap.header.memory.pages} memory pages, ${(bytes / 1e6).toFixed(1)} MB of data) in ${(performance.now() - t1).toFixed(0)} ms`);
      if (E.FEXWASM_SNAPSHOT_EXIT) return host.exit(0, k);
      k.thaw();
    });
  });
}
function restore() {
  const t0 = performance.now();
  const fd = fs.openSync(E.FEXWASM_RESTORE, 'r');
  let pos = 0;
  const read = (n, into) => {
    const b = into || new Uint8Array(n);
    for (let o = 0; o < n;) o += fs.readSync(fd, b, o, n - o, pos + o);
    pos += n;
    return b;
  };
  const snap = readSnapshot(read);
  const k = Kernel.restore(host, cfg, snap);
  fs.closeSync(fd);
  k.log(`[restore] ${k.procs.size} processes, ${k.threads.size} threads in ${(performance.now() - t0).toFixed(0)} ms`);
  // FEXWASM_RESTORE_RUN='["prog", "arg", ...]': a program to start in the restored system (with argv's environment)
  if (E.FEXWASM_RESTORE_RUN) {
    const run = JSON.parse(E.FEXWASM_RESTORE_RUN);
    k.spawnInit(run[0], run, k.wineEnv(env));
  }
  return k;
}
try {
  if (E.FEXWASM_RESTORE) {
    kernel = restore();
  } else {
    kernel = new Kernel(host, cfg);
    kernel.bootEpoch = bootEpoch;
    if (E.FEXWASM_SNAPSHOT) snapshotLater(kernel);
    kernel.boot(argv, env);
  }
  // the main thread asks for a dump of all threads through a flag (the loop can't take messages)
  kernel.dumpFlag = new Int32Array(bridge, 8, 1);
  parentPort.postMessage({ op: 'input', ksab: kernel.ksab, inputSab: kernel.inputSab, padSab: kernel.padSab }); // (for the display's input, and a controller's)
  kernel.run();
} catch (e) {
  parentPort.postMessage({ op: 'log', m: 'kernel: ' + (e.stack || e) });
  parentPort.postMessage({ op: 'exit', code: 127 });
}
