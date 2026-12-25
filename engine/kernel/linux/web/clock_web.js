// The clock: ends the waits of guest threads that have a time limit
// (../thread_core.js waitWord). A limit of Atomics.waitAsync's own is a timer
// of WebKit's in that worker, and those make its event loop dear (it lists
// them all for its log every time around) and late: with a few dozen, 40% of
// wake-ups took more than 20 ms, without any 97% less than 5.
//   the buffer, Int32: 0 goes up when a limit earlier than word 1 was set,
//   1 the earliest this waits for, 2-3 a Float64: when it starts (ms since the epoch);
//   from 16, for each thread's slot: its limit (0 none; from the start, in
//   units of 50 us), the word to wake (where: 0 the next one, 1 Windows'
//   synchronization objects, 2 the guest's memory; its index), a word of its own.
'use strict';

onmessage = (e) => {
  const { clockSab, ntSab, mem, slots } = e.data, performance = self.performance, MAX = 0x7fffffff;
  const c = new Int32Array(clockSab), start = new Float64Array(clockSab, 8, 1)[0], nt = ntSab ? new Int32Array(ntSab) : null;
  let m32 = new Int32Array(mem.buffer), gcAt = performance.now();
  for (;;) {
    // (its engine collects now and then: see chan_web.js)
    if (performance.now() - gcAt > 3000) { gcAt = performance.now(); try { new WebAssembly.Memory({ initial: 1, maximum: 1 }); } catch (err) { /* next time */ } }
    const seq = Atomics.load(c, 0);
    Atomics.store(c, 1, MAX); // (whoever sets one from here on says so: this may be past its slot)
    const now = Math.floor((performance.timeOrigin + performance.now() - start) * 20);
    let next = now + 20 * 1000;
    for (let s = 0, at = 16; s < slots; s++, at += 4) {
      const t = Atomics.load(c, at);
      if (!t) continue;
      if (t > now) { if (t < next) next = t; continue; }
      if (Atomics.compareExchange(c, at, t, 0) !== t) continue;
      const where = c[at + 1], i = c[at + 2];
      if (where === 1) { if (nt) Atomics.notify(nt, i); } else if (where === 2) {
        if (i >= m32.length) m32 = new Int32Array(mem.buffer);
        Atomics.notify(m32, i); // (whoever else waits there looks again, as after any futex wake)
      } else Atomics.notify(c, at + 3);
    }
    Atomics.store(c, 1, next);
    if (Atomics.load(c, 0) !== seq) continue;
    Atomics.wait(c, 0, seq, Math.max(0.05, (next - now) / 20));
  }
};
