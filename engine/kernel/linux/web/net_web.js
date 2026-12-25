// The network's events in the page: this worker asks the app for them
// (host/net/net_host.h net_wait), puts what comes into the kernel's ring
// (../net.js ctl) and wakes the kernel. While nothing happens it holds a request
// open (POST /net/wait), which costs nothing on either side. An answer to that
// takes a millisecond or two to get here, so for BUSY ms after an event it asks
// through a channel's file instead (kind "netev": net_events_serve), which it has
// to look at again and again; without that channel, always the first way.
//   postMessage({ origin, ctl, ksab }), once the kernel has its shared memory
'use strict';

importScripts('chan_file.js');
const RING = 1024, BUSY = 250; // (less than NET_BUSY_MS)

onmessage = async (e) => {
  const { origin, ctl, ksab } = e.data, c = new Int32Array(ctl), k32 = new Int32Array(ksab), nap = new Int32Array(new SharedArrayBuffer(4));
  const buf = new Uint8Array(16 + 4096), q = new Uint32Array(buf.buffer, 0, 3);
  let ack = 0, session = 0, gcAt = 0, busyUntil = 0, ch;
  for (;;) {
    // (JSC frees replaced code only once every engine in the process has
    // collected since, and this one does by itself only when it allocates: chan_web.js)
    if (performance.now() - gcAt > 3000) { gcAt = performance.now(); try { new WebAssembly.Memory({ initial: 1, maximum: 1 }); } catch (err) { /* next time */ } }
    if (!Atomics.load(c, 2)) { Atomics.wait(c, 2, 0, 10000); continue; } // (no socket yet)
    if (session !== Atomics.load(c, 3)) { session = Atomics.load(c, 3); ack = 0; }
    let r = null;
    if (ch === undefined) { try { ch = await openChanFile('netev-ring', 'netev', origin); } catch (err) { ch = null; } }
    if (ch && performance.now() < busyUntil) {
      q.set([session, ack, 50]);
      const n = ch.call(buf, 0, 12, 16, 4096, 200);
      if (n === -125) return; // (another page's session has begun)
      if (n < 8) busyUntil = 0;
      else r = new Uint32Array(buf.slice(16, 16 + n).buffer);
    }
    if (!r) try {
      const a = await fetch(origin + '/net/wait', { method: 'POST', body: Uint32Array.of(session, ack, 20000) });
      if (a.status === 410) return;
      if (!a.ok) throw new Error(String(a.status));
      r = new Uint32Array(await a.arrayBuffer());
    } catch (err) { // (the app was away: what was lost comes again, for the ack is the old one)
      Atomics.wait(nap, 0, 0, 200);
      continue;
    }
    ack = r[0];
    for (let i = 0; i < r[1]; i++) {
      const w = Atomics.load(c, 0);
      for (let rd; ((w - (rd = Atomics.load(c, 1))) | 0) >= RING;) Atomics.wait(c, 1, rd, 100); // (full: the kernel is busy)
      c.set(r.subarray(2 + 4 * i, 6 + 4 * i), 16 + 4 * (((w % RING) + RING) % RING));
      Atomics.store(c, 0, (w + 1) | 0);
    }
    if (r[1]) { Atomics.add(k32, 0, 1); Atomics.notify(k32, 0); busyUntil = performance.now() + BUSY; }
  }
};
