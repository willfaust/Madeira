// The kernel's way to the host's network on Node (net.js host.net): a helper
// process (host/net/nethost.c, built to out/nethost) and four named pipes, two
// for the kernel's requests, read and written synchronously by the kernel
// worker, two for a worker of this file's own that waits for events.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');
const { Worker, isMainThread, workerData } = require('worker_threads');

const HELPER = path.join(__dirname, '..', '..', 'out', 'nethost');
const RING = 1024, MAX = 1 << 20;

function readAll(fd, buf, n) {
  for (let o = 0; o < n;) {
    const k = fs.readSync(fd, buf, o, n - o, null);
    if (!k) throw new Error('the network helper is gone');
    o += k;
  }
}
function writeAll(fd, buf, n) { for (let o = 0; o < n;) o += fs.writeSync(fd, buf, o, n - o, null); }

// (both ends open: the pipes need no names any more)
function tidy(files, i) {
  fs.unlinkSync(files[i]);
  fs.unlinkSync(files[i + 1]);
  try { fs.rmdirSync(path.dirname(files[i])); } catch (e) { /* the other two are still there */ }
}

// The waiter (web/net_web.js is the page's): events from the host into the
// ring, then the kernel's doorbell. Asleep until there is something to wait for.
function waiter({ files, ctl, ksab }) {
  const c = new Int32Array(ctl), k32 = new Int32Array(ksab);
  const out = fs.openSync(files[2], 'w'), into = fs.openSync(files[3], 'r');
  tidy(files, 2);
  const req = new Uint8Array(16), q = new Uint32Array(req.buffer), head = new Uint8Array(4), h = new Int32Array(head.buffer), resp = new Uint8Array(65536), r = new Uint32Array(resp.buffer);
  let ack = 0;
  for (;;) {
    while (!Atomics.load(c, 2)) Atomics.wait(c, 2, 0);
    q.set([12, Atomics.load(c, 3), ack, 20000]);
    writeAll(out, req, 16);
    readAll(into, head, 4);
    if (h[0] < 0) return;
    readAll(into, resp, h[0]);
    ack = r[0];
    for (let i = 0; i < r[1]; i++) {
      const w = Atomics.load(c, 0);
      for (let rd; ((w - (rd = Atomics.load(c, 1))) | 0) >= RING;) Atomics.wait(c, 1, rd);
      c.set(r.subarray(2 + 4 * i, 6 + 4 * i), 16 + 4 * (((w % RING) + RING) % RING));
      Atomics.store(c, 0, (w + 1) | 0);
    }
    if (r[1]) { Atomics.add(k32, 0, 1); Atomics.notify(k32, 0); }
  }
}

function nodeNet(alias, ksab) {
  if (!fs.existsSync(HELPER)) return null;
  const buf = new Uint8Array(20 + MAX), dv = new DataView(buf.buffer), head = new Uint8Array(4), hv = new DataView(head.buffer);
  const resp = new Uint8Array(16 + MAX), rv = new DataView(resp.buffer);
  let out, into;
  return {
    req: buf.subarray(20), max: MAX - 64, ctl: new Int32Array(new SharedArrayBuffer(4 * (16 + 4 * RING))),
    flags: 0, v0: 0, v1: 0, n: 0, resp: resp.subarray(16),
    start() {
      const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'nethost-')), files = [0, 1, 2, 3].map((i) => path.join(dir, String(i)));
      spawnSync('/usr/bin/mkfifo', files);
      spawn(HELPER, files, { stdio: ['ignore', 'inherit', 'inherit'], env: Object.assign({ NET_LOOPBACK_ALIAS: alias }, process.env) });
      new Worker(__filename, { workerData: { netWaiter: true, files, ctl: this.ctl.buffer, ksab: ksab() } });
      out = fs.openSync(files[0], 'w');
      into = fs.openSync(files[1], 'r');
      tidy(files, 0);
    },
    call(op, sock, a, b, len) {
      dv.setUint32(0, 16 + len, true);
      dv.setUint32(4, op, true);
      dv.setUint32(8, sock, true);
      dv.setUint32(12, a, true);
      dv.setUint32(16, b, true);
      writeAll(out, buf, 20 + len);
      readAll(into, head, 4);
      const n = hv.getInt32(0, true);
      if (n < 0) { this.n = this.v0 = this.v1 = this.flags = 0; return -n; }
      readAll(into, resp, n);
      this.flags = rv.getUint32(4, true);
      this.v0 = rv.getUint32(8, true);
      this.v1 = rv.getUint32(12, true);
      this.n = n - 16;
      return rv.getInt32(0, true);
    },
  };
}

if (!isMainThread && workerData && workerData.netWaiter) waiter(workerData);
module.exports = { nodeNet };
