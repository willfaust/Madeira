// The kernel worker in the engine's page (session.js starts it): the guest
// kernel's loop, its files the app's (../vfs_app.js), its display and what
// programs do with it told to the app, both through channels (chan_web.js).
'use strict';

importScripts('linux-kernel.js', 'net_chan.js');
const { Kernel } = LinuxBundle.require('./kernel.js');
LinuxBundle.require('./syscalls.js');
const { AppVfs } = LinuxBundle.require('./vfs_app.js');

// A channel to the app of this worker's own (web/chan_web.js): kcall(op, space, a, b, c, bytes) sends the 32-byte header and
// bytes, and waits (the app answers in microseconds) -> the result: the
// response's length (at data + 4096) or -errno.
function channel(ch) {
  const mb = new Int32Array(ch.mailbox), u8 = new Uint8Array(ch.data), dv = new DataView(ch.data);
  let ok = null;
  const call = (op, space, a, b, c, bytes) => {
    dv.setUint32(0, op, true);
    dv.setUint32(4, space, true);
    dv.setBigUint64(8, BigInt(a), true);
    dv.setBigUint64(16, BigInt(b), true);
    dv.setBigUint64(24, BigInt(c), true);
    if (bytes) u8.set(bytes, 32);
    mb[2] = 0; mb[3] = 32 + (bytes ? bytes.length : 0); mb[4] = 4096; mb[5] = u8.length - 4096; mb[7] = 1;
    Atomics.store(mb, 1, 1);
    Atomics.notify(mb, 1);
    for (let n = 0; Atomics.load(mb, 1) !== 2; n++) if ((n & 1023) === 1023) Atomics.wait(mb, 1, 1, 1);
    const r = mb[6];
    Atomics.store(mb, 1, 0);
    return r;
  };
  // (the request's bytes already at u8[32...]: written there by the caller, no copy)
  const callPlaced = (op, space, a, b, c, len) => {
    dv.setUint32(0, op, true);
    dv.setUint32(4, space, true);
    dv.setBigUint64(8, BigInt(a), true);
    dv.setBigUint64(16, BigInt(b), true);
    dv.setBigUint64(24, BigInt(c), true);
    mb[2] = 0; mb[3] = 32 + len; mb[4] = 4096; mb[5] = u8.length - 4096; mb[7] = 1;
    Atomics.store(mb, 1, 1);
    Atomics.notify(mb, 1);
    for (let n = 0; Atomics.load(mb, 1) !== 2; n++) if ((n & 1023) === 1023) Atomics.wait(mb, 1, 1, 1);
    const r = mb[6];
    Atomics.store(mb, 1, 0);
    return r;
  };
  return {
    u8, dv, max: u8.length - 4096 - 32, callPlaced,
    // (waits for the app to map the file the first time, up to 5 s; after
    // that, looks again each time until it's there: the app has taken 13 s)
    ready() {
      if (ok) return true;
      if (ok === null && Atomics.load(mb, 15) === 0) Atomics.wait(mb, 15, 0, 5000);
      ok = Atomics.load(mb, 15) === 1;
      return ok;
    },
    call,
  };
}

// Paged memory's store (pager.js MapStore's interface): evicted pages go to a
// file of the origin's file system, read and written by this worker straight
// into and out of the frames: ~3 us a 64 KB read and ~6 us a write on an
// iPhone, and the file's cache isn't counted as this process's memory. Slots of
// 64 KB, reused in place (a page written again goes back to its slot: the
// system can fold the writes before they reach the flash).
function fileStore(h) {
  const P = 0x1_0000, slotOf = new Map(), free = [];
  let next = 0, writes = 0, reads = 0;
  const slot = (page) => {
    let s = slotOf.get(page);
    if (s === undefined) { s = free.length ? free.pop() : next++; slotOf.set(page, s); }
    return s;
  };
  const forget = (page) => { const s = slotOf.get(page); if (s !== undefined) { slotOf.delete(page); free.push(s); } };
  return {
    put(page, bytes) { h.write(bytes, { at: slot(page) * P }); writes++; },
    putFrames(list, mem8) {
      for (let i = 0; i < list.length; i += 2) { h.write(mem8.subarray(list[i + 1], list[i + 1] + P), { at: slot(list[i]) * P }); writes++; }
    },
    keeps: true, // (takeInto's keep: the page stays in its slot as well, until it's put again or dropped)
    takeInto(page, mem8, at, keep) {
      const s = slotOf.get(page);
      if (s === undefined) return 0;
      const n = h.read(mem8.subarray(at, at + P), { at: s * P });
      if (!keep) forget(page);
      reads++;
      return n;
    },
    take(page) {
      const s = slotOf.get(page);
      if (s === undefined) return null;
      const b = new Uint8Array(P);
      h.read(b, { at: s * P });
      forget(page);
      reads++;
      return b;
    },
    dropRange(p0, p1) {
      if (p1 - p0 < slotOf.size) { for (let p = p0; p < p1; p++) forget(p); }
      else for (const p of [...slotOf.keys()]) if (p >= p0 && p < p1) forget(p);
    },
    has(page) { return slotOf.has(page); },
    size() { return slotOf.size; },
    info: () => `file store: ${slotOf.size} pages, file ${(next * P / 1048576).toFixed(0)} MB, ${writes} writes, ${reads} reads`,
  };
}

// Display messages (../syscalls.js, Wine's wasmdrv.c) and sound, as the app takes them
// (engine/host/ui/host_ui.m): u32 op, then its fields, 32 bits each.
const UI = { present: 1, frame: 2, destroy: 3, visible: 4, geometry: 5, cursor: 6, cursorpos: 7, process: 8, screen: 9, rumble: 10, audio: 11 };
function tellApp(ui) {
  const tell = (op, fields, bytes) => {
    const n = 4 * fields.length;
    for (let i = 0; i < fields.length; i++) ui.dv.setInt32(32 + 4 * i, fields[i], true);
    if (bytes) ui.u8.set(bytes, 32 + n);
    ui.callPlaced(UI[op], 0, 0, 0, 0, n + (bytes ? bytes.length : 0));
  };
  const audio = (dev, bytes) => { if (ui.ready()) tell('audio', [dev.stream, dev.fmt, dev.channels, dev.rate], bytes); }; // (../oss.js; no bytes: closed)
  const display = (m) => {
    if (!ui.ready()) return;
    switch (m.op) {
      case 'present': { // (in strips, if it's more than a request holds)
        const rows = Math.max(1, Math.floor((ui.max - 64) / (m.w * 4)));
        for (let r = 0; r < m.h; r += rows) {
          const h = Math.min(rows, m.h - r);
          tell('present', [m.hwnd, m.x, m.y + r, m.w, h, m.sw, m.sh, r + h >= m.h ? 1 : 0], m.px.subarray(r * m.w * 4, (r + h) * m.w * 4));
        }
        break;
      }
      case 'frame': case 'geometry':
        tell(m.op, [m.hwnd, ...m.v, ...m.c, m.visible ? 1 : 0, m.swp, m.after, m.pid, m.style, m.root, m.depth]);
        break;
      case 'destroy': tell(m.op, [m.hwnd]); break;
      case 'visible': tell(m.op, [m.hwnd, m.visible ? 1 : 0]); break;
      case 'cursor': tell(m.op, [m.id, m.w, m.h, m.hx, m.hy, m.shown ? 1 : 0], m.px); break;
      case 'cursorpos': tell(m.op, [m.x, m.y]); break;
      case 'process': tell(m.op, [m.pid, m.path.length], m.path); break;
      case 'screen': tell(m.op, [m.w, m.h]); break;
      case 'rumble': tell(m.op, [m.index, m.left, m.right]); break;
    }
  };
  return { display, audio };
}

// The kernel's requests: 2 code (in pieces), 4 uncode, 5 drop a space (the
// translator's: engine/host/Translator.swift), 48 the network's (host/net),
// 64 on the files' (host/fs).
onmessage = async (e) => {
  const d = e.data, post = (m, t) => postMessage(m, t || []), log = (m) => post({ op: 'log', m });
  const kern = channel(d.kernChan), ui = channel(d.uiChan);
  try {
    if (!kern.ready()) throw new Error('no channel to the app');
    // Files of the last session's: each guest thread's GPU channel is 64 MB
    // here, and past the origin's quota a channel's next write would fail.
    const root = await navigator.storage.getDirectory();
    for await (const name of root.keys()) if (/^gpu-\d+$/.test(name) || name === 'pagestore') try { await root.removeEntry(name); } catch (err) { /* (in use) */ }
    const pages = await (await root.getFileHandle('pagestore', { create: true })).createSyncAccessHandle();

    const host = Object.assign({}, d.tune, {
      vfs: new AppVfs({ call: kern.call, resp: kern.u8.subarray(4096), max: kern.max }, d.uid, d.gid),
      state: new Uint8Array(d.state),
      uid: d.uid,
      gid: d.gid,
      cpus: d.cpus,
      cwd: d.cwd,
      sharedSpace: true, // (every process in one memory: an engine allows few of 4 GB)
      paged: true,
      pageStore: fileStore(pages),
      ...tellApp(ui),
      net: channelNet(kern, d.netCtl),
      displaySize: d.display,
      spawnThread: (info) => post(Object.assign({ op: 'spawn' }, info)),
      killThread: (tid) => post({ op: 'kill', tid }),
      code: (space, addr, bytes, abi = 0) => {
        for (let off = 0; off < bytes.length || off === 0; off += kern.max) {
          const r = kern.call(2, space | (abi << 24), addr, bytes.length, off, bytes.subarray(off, off + kern.max));
          if (r < 0) throw new Error(`code ${addr.toString(16)}: ${r}`);
          if (!bytes.length) break;
        }
        return 0;
      },
      uncode: (space, addr, size) => { kern.call(4, space, addr, size, 0); return 0; },
      dropSpace: (space) => { kern.call(5, space, 0, 0, 0); return 0; },
      write: (fd, bytes) => post({ op: 'write', fd, bytes }, [bytes.buffer]),
      processes: (event) => post(Object.assign({ op: 'process' }, event)),
      exit: (code, k) => { k.done = true; post({ op: 'exit', code }); },
      log,
    });
    const kernel = new Kernel(host, d.cfg);
    kernel.bootEpoch = d.bootEpoch;
    kernel.dumpFlag = new Int32Array(d.bridge, 0, 1);
    kernel.stopFlag = new Int32Array(d.bridge, 4, 1);
    post({ op: 'ready', ksab: kernel.ksab, inputSab: kernel.inputSab, padSab: kernel.padSab });
    kernel.boot(d.argv, d.env);
    kernel.run((err) => {
      log('kernel: ' + err + '\n' + (err && err.stack));
      post({ op: 'exit', code: 127 });
    });
  } catch (err) {
    log('kernel: ' + err + '\n' + (err && err.stack));
    post({ op: 'exit', code: 127 });
  }
};
