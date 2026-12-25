// The guest's GPU calls on a Mac: node -r engine/tools/gpuhost/preload.js
// --experimental-wasm-jspi engine/tools/linuxrun.js ... runs gpuhost (the
// app's half) beside the guest and gives each guest thread a channel to it,
// as the app's page does (kernel/linux/web/chan_file.js: the same file).
'use strict';

const { isMainThread } = require('worker_threads');
const fs = require('fs');
const os = require('os');
const path = require('path');

const REQ_MAX = 32 << 20, FILE_SIZE = 4096 + 2 * REQ_MAX;

if (isMainThread) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gpuhost-'));
  const fifo = path.join(dir, 'channels');
  require('child_process').execFileSync('/usr/bin/mkfifo', [fifo]);
  process.env.GPUHOST_DIR = dir;
  process.env.WMT_CACHE_DIR ??= path.join(os.tmpdir(), 'gpuhost-caches'); // (wmt_files.m)
  const host = require('child_process').spawn(path.join(__dirname, '..', '..', 'out', 'gpuhost'), [fifo], { stdio: ['ignore', 'inherit', 'inherit'] });
  host.on('exit', (code, signal) => { if (code || signal) console.error(`[gpuhost] ended: ${signal || code}`); });
  process.on('exit', () => {
    host.kill();
    for (const f of fs.readdirSync(dir)) fs.unlinkSync(path.join(dir, f));
    fs.rmdirSync(dir);
  });
} else if (process.env.GPUHOST_DIR) {
  const nap = new Int32Array(new SharedArrayBuffer(4));
  const gpuOpen = async (tid) => {
    const file = path.join(process.env.GPUHOST_DIR, `gpu-${process.pid}-${tid}-${Date.now()}`);
    const fd = fs.openSync(file, 'wx+');
    fs.ftruncateSync(fd, FILE_SIZE);
    fs.writeFileSync(path.join(process.env.GPUHOST_DIR, 'channels'), file + '\n', { flag: 'a' });
    const w = new Uint32Array(1), word = new Uint8Array(w.buffer), i = new Int32Array(1), iword = new Uint8Array(i.buffer);
    const read32 = (at) => { fs.readSync(fd, word, 0, 4, at); return w[0]; };
    for (let n = 0; !read32(136); n++) { if (n > 10000) throw new Error('gpuhost never said ready'); Atomics.wait(nap, 0, 0, 1); }
    let seq = 0, outstanding = false;
    const answered = () => { for (let n = 1; read32(128) !== seq; n++) if (n > 2000) Atomics.wait(nap, 0, 0, 0.1); };
    const start = (u8, req, len) => {
      if (outstanding) { outstanding = false; answered(); }
      fs.writeSync(fd, u8, req, len, 4096);
      seq = (seq + 1) >>> 0;
      w[0] = len;
      fs.writeSync(fd, word, 0, 4, 68);
      w[0] = seq;
      fs.writeSync(fd, word, 0, 4, 64);
    };
    const stats = { n: 0, ms: 0, waitMs: 0, posts: 0 };
    return {
      stats,
      board(u8, at, n) { fs.readSync(fd, u8, at, n, 1024); return n; },
      post(u8, req, len) { start(u8, req, len); outstanding = true; stats.posts++; return 0; },
      call(u8, req, len, resp, cap) {
        const t0 = performance.now();
        start(u8, req, len);
        answered();
        fs.readSync(fd, iword, 0, 4, 132);
        const r = i[0];
        if (r > cap) return -7;
        for (let o = 0; o < r;) o += fs.readSync(fd, u8, resp + o, r - o, 4096 + REQ_MAX + o);
        stats.n++;
        stats.ms += performance.now() - t0;
        return r;
      },
    };
  };
  // (thread_core.js sets it; thread.js then calls runThread)
  let threads;
  Object.defineProperty(globalThis, 'FexLinuxThread', {
    configurable: true,
    get: () => threads,
    set(v) { threads = { ...v, runThread: (env) => v.runThread({ ...env, gpuOpen }) }; },
  });
}
