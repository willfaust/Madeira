// Input, from the app to the guest: this worker asks the app for what there
// is (kind "input": engine/host/ui/host_ui.m answers when there is something,
// or after a while), puts it where the kernel looks, and wakes the kernel.
//   the answer: u32 events, u32 controllers changed (a bit each), the events
//   {u32 type, i32 x, y, u32 flags, data} (Wine's wasmdrv.c), then for each
//   controller that changed its 24 bytes (../syscalls.js pad)
'use strict';

importScripts('chan_file.js');

onmessage = async (e) => {
  const { origin, ksab, inputSab, padSab } = e.data, RING = 256;
  const k32 = new Int32Array(ksab), ring = new Int32Array(inputSab), pads = new Int32Array(padSab);
  const buf = new Uint8Array(64 << 10), dv = new DataView(buf.buffer), nap = new Int32Array(new SharedArrayBuffer(4));
  const ch = await openChanFile('input-ring', 'input', origin);
  let gcAt = performance.now();
  for (;;) {
    // (its engine collects now and then: see chan_web.js)
    if (performance.now() - gcAt > 3000) { gcAt = performance.now(); try { new WebAssembly.Memory({ initial: 1, maximum: 1 }); } catch (err) { /* next time */ } }
    const n = ch.call(buf, 0, 4, 8, buf.length - 8);
    if (n < 8) { Atomics.wait(nap, 0, 0, 50); continue; }
    const events = dv.getUint32(8, true), changed = dv.getUint32(12, true);
    let p = 16;
    for (let i = 0; i < events; i++, p += 20) {
      let w = Atomics.load(ring, 0);
      while (w - Atomics.load(ring, 1) >= RING - 1) Atomics.wait(nap, 0, 0, 2); // (full: the desktop's thread is busy)
      const at = 2 + (((w % RING) + RING) % RING) * 5;
      for (let j = 0; j < 5; j++) ring[at + j] = dv.getInt32(p + 4 * j, true);
      Atomics.store(ring, 0, (w + 1) | 0);
    }
    for (let i = 0; i < 4; i++) if (changed >> i & 1) {
      Atomics.add(pads, i * 8 + 7, 1); // (odd: being written)
      for (let j = 0; j < 6; j++, p += 4) Atomics.store(pads, i * 8 + j, dv.getInt32(p, true));
      Atomics.add(pads, i * 8 + 7, 1);
    }
    if (events) { Atomics.add(k32, 0, 1); Atomics.notify(k32, 0); }
  }
};
