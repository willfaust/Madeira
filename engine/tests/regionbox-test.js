// The background regions' mailbox (kernel/linux/thread_core.js regionBox) under
// contention: threads that ask and come back, threads that ask and sleep far
// past REGION_HOLD_MS, and an "app" that answers with what the request said.
// Every answer taken must be the asker's own, and the mailbox never stuck (a
// new request at the latest some time after REGION_HOLD_MS; nobody waits for
// it, so whose turn it is doesn't matter).   node tests/regionbox-test.js [seconds]
'use strict';
const { Worker, isMainThread, workerData, parentPort } = require('worker_threads');
const fs = require('fs'), path = require('path'), vm = require('vm');
const wait = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
if (isMainThread) {
  const secs = Number(process.argv[2] || 8), mailbox = new SharedArrayBuffer(64), data = new SharedArrayBuffer(8 << 20), stop = new SharedArrayBuffer(4);
  const ws = ['app', 'quick', 'quick', 'quick', 'sleepy', 'sleepy'].map((role, id) => new Worker(__filename, { workerData: { role, id, mailbox, data, stop } }));
  const sum = {};
  let left = ws.length;
  for (const w of ws) w.on('message', (m) => {
    sum[m.role] = sum[m.role] || {};
    for (const k in m.n) sum[m.role][k] = (sum[m.role][k] || 0) + m.n[k];
    if (--left) return;
    const bad = (sum.quick.wrong || 0) + (sum.sleepy.wrong || 0), ok = !bad && sum.quick.got > 100 && sum.sleepy.lost > 0 && sum.app.longest < 600;
    console.log(JSON.stringify(sum));
    console.log(ok ? 'PASS' : 'FAIL');
    process.exit(ok ? 0 : 1);
  });
  setTimeout(() => Atomics.store(new Int32Array(stop), 0, 1), secs * 1000);
} else {
  const { role, id, mailbox, data, stop } = workerData, mb = new Int32Array(mailbox), u8 = new Uint8Array(data), st = new Int32Array(stop), n = {};
  const done = () => parentPort.postMessage({ role, n });
  if (role === 'app') {
    Atomics.store(mb, 15, 1);
    n.answered = n.longest = 0;
    let at0 = 0;
    while (!Atomics.load(st, 0)) {
      if (Atomics.load(mb, 1) !== 1) { Atomics.wait(mb, 1, 0, 1); continue; }
      const now = Date.now();
      if (at0) n.longest = Math.max(n.longest, now - at0);
      at0 = now;
      const req = u8.slice(mb[2], mb[2] + mb[3]), at = mb[4];
      if (n.answered % 7 === 0) wait(3);
      const len = 32 + (req[33] << 4); // (as long as the request says)
      for (let i = 0; i < len; i++) u8[at + i] = req[32 + (i & 7)] ^ (i * 31);
      mb[6] = len;
      Atomics.store(mb, 1, 2);
      Atomics.notify(mb, 1);
      n.answered++;
    }
    done();
  } else {
    vm.runInThisContext(fs.readFileSync(path.join(__dirname, '../kernel/linux/thread_core.js'), 'utf8'));
    const box = globalThis.FexLinuxThread.regionBox(mailbox, data);
    Object.assign(n, { asked: 0, got: 0, lost: 0, wrong: 0, busy: 0, longest: 0 });
    let last = Date.now();
    wait(50);
    while (!Atomics.load(st, 0)) {
      const token = box.claim();
      if (!token) { n.busy++; if (n.busy % 64 === 0) wait(1); continue; }
      const body = new Uint8Array(8).map(() => Math.random() * 256);
      box.ask(new Uint8Array(32), body);
      n.asked++;
      if (role === 'quick') n.longest = Math.max(n.longest, Date.now() - last);
      last = Date.now();
      if (role === 'sleepy') wait(Math.random() < 0.5 ? 700 : 195 + Math.random() * 10); // (and around the moment it may be taken over)
      let b;
      while ((b = box.take(token)) === undefined && !Atomics.load(st, 0));
      if (b === null) { n.lost++; continue; }
      if (b === undefined) break;
      n.got++;
      if (b.length !== 32 + (body[1] << 4) || b.some((v, i) => v !== ((body[i & 7] ^ (i * 31)) & 255))) n.wrong++;
      if (role === 'sleepy') wait(20);
    }
    done();
  }
}
