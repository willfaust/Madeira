// A channel file: requests to the app through a file in the origin's private
// file system (OPFS) that the app maps. The requester writes a request into
// it, rings, and waits for the answer, with synchronous access (a round trip
// is some microseconds; a request to the app's loopback server costs
// hundreds). Used by the channel workers (chan_web.js) and by guest threads
// for their own GPU channels (thread_web.js).
//
// The file: 0 magic (text, 64 bytes); 64 u32 request seq, 68 u32 length;
// 128 u32 response seq, 132 i32 length (or -errno), 136 u32 ready (set by
// the app once it has mapped the file); 4096 the request; REQ_MAX + 4096
// the response. 1024: the board, 8 of {u64 shared event, u64 its value}.
'use strict';

const CHAN_REQ_MAX = 32 << 20, CHAN_RESP_MAX = 32 << 20, CHAN_FILE_SIZE = 4096 + CHAN_REQ_MAX + CHAN_RESP_MAX;

// -> {call(u8, req, len, resp, cap)} once the app has the file, or throws
// (sleep: how callAsync naps, ms -> a promise; its own timer otherwise)
async function openChanFile(name, kind, origin, sleep = null) {
  const performance = self.performance; // (see thread_core.js)
  const root = await navigator.storage.getDirectory();
  const h = await (await root.getFileHandle(name, { create: true })).createSyncAccessHandle();
  h.truncate(CHAN_FILE_SIZE);
  const magic = `FEXWASM-CHAN-${kind}-${crypto.randomUUID()}`;
  const hdr = new Uint8Array(64);
  hdr.set(new TextEncoder().encode(magic));
  h.write(hdr, { at: 0 });
  h.write(new Uint8Array(96), { at: 64 }); // (seqs, lengths, ready: 0)
  h.write(new Uint8Array(128), { at: 1024 }); // (the board: wmt_app.c)
  h.flush();
  // the app finds the file by its magic and maps it
  let r;
  for (let tries = 40; !r; tries--) { // (the app's server is gone for a moment when the app comes back from the background)
    try { r = await fetch(`${origin}/chan/attach?kind=${kind}&magic=${encodeURIComponent(magic)}`); }
    catch (e) { if (!tries) throw e; await new Promise((done) => setTimeout(done, 250)); }
  }
  if (!r.ok) throw new Error(`the app didn't map the channel: ${r.status} ${await r.text()}`);
  const w = new Uint32Array(1), word = new Uint8Array(w.buffer), i = new Int32Array(1), iword = new Uint8Array(i.buffer);
  const read32 = (at) => { h.read(word, { at }); return w[0]; };
  for (let n = 0; !read32(136); n++) if (n > 1e6) throw new Error('the app never said ready');

  const nap = new Int32Array(new SharedArrayBuffer(4));
  let seq = 0, tmp = new Uint8Array(1 << 20);
  // (a write that fails ("InvalidStateError: Failed to write to file", seen twice in
  // ~90 long runs, each one fatal to the guest thread) goes again a few times)
  let writeRetries = 0;
  const hwrite = (buf, at) => {
    for (let k = 0; ; k++) {
      try { return h.write(buf, { at }); } catch (e) {
        if (k >= 8) throw e;
        if (writeRetries++ < 20) console.log(`[chan] ${name}: write at ${at} failed (${e && e.message}); again (${k + 1})`);
        Atomics.wait(nap, 0, 0, 1 << k);
      }
    }
  };
  const copyOut = (src, at) => { // (a view of shared memory can't go to the file directly)
    for (let o = 0; o < src.length; o += tmp.length) {
      const n = Math.min(tmp.length, src.length - o);
      tmp.set(src.subarray(o, o + n));
      hwrite(tmp.subarray(0, n), at + o);
    }
  };
  const copyIn = (dst, at) => {
    for (let o = 0; o < dst.length; o += tmp.length) {
      const n = Math.min(tmp.length, dst.length - o);
      h.read(tmp.subarray(0, n), { at: at + o });
      dst.set(tmp.subarray(0, n), o);
    }
  };
  const stats = { n: 0, ms: 0, waitMs: 0, posts: 0 };
  // (a posted call, post(): its answer not waited for; the next call waits
  // for it first, so the app sees this thread's calls in order)
  let outstanding = false;
  const settle = () => {
    if (!outstanding) return;
    outstanding = false;
    let t0 = 0, napMs = 0.05;
    for (let n = 1; read32(128) !== seq; n++) {
      if ((n & 15) !== 0) continue;
      const t = performance.now();
      if (!t0) t0 = t;
      else if (t - t0 > 0.05) { Atomics.wait(nap, 0, 0, napMs); napMs = Math.min(0.5, napMs * 1.5); }
    }
  };
  // (a call's parts: the request and the doorbell; the answer)
  const start = (u8, req, len) => {
    settle();
    copyOut(u8.subarray(req, req + len), 4096);
    seq = (seq + 1) >>> 0;
    w[0] = len;
    hwrite(word, 68);
    w[0] = seq;
    hwrite(word, 64); // (the doorbell, after the request)
  };
  const finish = (u8, resp, cap, c0, w0) => {
    const w1 = performance.now();
    h.read(iword, { at: 132 });
    const result = i[0];
    if (result > cap) return -7; // (E2BIG: more than the requester has room for; not cut short silently)
    if (result > 0) copyIn(u8.subarray(resp, resp + result), 4096 + CHAN_REQ_MAX);
    stats.n++;
    stats.ms += performance.now() - c0;
    stats.waitMs += w1 - w0;
    return result;
  };
  return {
    stats, // (calls, ms in them, ms of that waiting for the app)
    // The board (wmt_app.c: shared events and their values, kept up to date by the app): a read, not a call.
    board(u8, at, n) {
      h.read(tmp.subarray(0, n), { at: 1024 });
      u8.set(tmp.subarray(0, n), at);
      return n;
    },
    // A call whose answer the caller doesn't need (a commit): sent, not waited for.
    post(u8, req, len) {
      if (len > CHAN_REQ_MAX) return -7;
      start(u8, req, len);
      outstanding = true;
      stats.posts++;
      return 0;
    },
    // request [req, req + len) of u8 -> the response at resp (up to cap): its
    // length, or -errno. timeoutMs: -110 (ETIMEDOUT) after (0: never).
    call(u8, req, len, resp, cap, timeoutMs = 0) {
      if (len > CHAN_REQ_MAX) return -7; // E2BIG
      const c0 = performance.now();
      start(u8, req, len);
      // the app answers with the same seq, in microseconds; calls that wait
      // (for the GPU, for a drawable) take longer: nap after 50 us, longer
      // the longer it takes (spinning heats the phone, which then slows down)
      let t0 = 0, napMs = 0.05;
      const w0 = performance.now();
      for (let n = 1; read32(128) !== seq; n++) {
        if ((n & 15) !== 0) continue;
        const t = performance.now();
        if (!t0) t0 = t;
        else if (t - t0 > 0.05) {
          if (timeoutMs && t - t0 > timeoutMs) return -110;
          Atomics.wait(nap, 0, 0, napMs);
          napMs = Math.min(0.5, napMs * 1.5);
        }
      }
      return finish(u8, resp, cap, c0, w0);
    },
    // The same for a caller that mustn't block its worker (several guest
    // threads share it): the answer if it comes within spinMs, else a promise
    // of it, napping without blocking while the app works.
    callAsync(u8, req, len, resp, cap, spinMs = 0.05) {
      if (len > CHAN_REQ_MAX) return -7; // E2BIG
      const c0 = performance.now();
      start(u8, req, len);
      for (let n = 1; read32(128) !== seq; n++) {
        if ((n & 15) === 0 && performance.now() - c0 > spinMs) {
          return (async () => {
            for (let napMs = 0.05; read32(128) !== seq; napMs = Math.min(1, napMs * 1.5)) {
              if (sleep) { await sleep(napMs); continue; }
              const r = Atomics.waitAsync(nap, 0, 0, napMs);
              if (r.async) await r.value;
            }
            return finish(u8, resp, cap, c0, c0);
          })();
        }
      }
      return finish(u8, resp, cap, c0, c0);
    },
  };
}
