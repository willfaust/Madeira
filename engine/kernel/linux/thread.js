// A guest thread's worker on Node (tools/linuxrun.js): kernel/linux/thread_core.js.
'use strict';

const { workerData, parentPort, threadId } = require('worker_threads');
const fs = require('fs');
const path = require('path');
const vm = require('vm');
for (const f of ['../unitlink.js', '../runtime.js', 'thread_core.js']) vm.runInThisContext(fs.readFileSync(path.join(__dirname, f), 'utf8'));

// Units come from the main thread, compiled once for every worker (see UnitCache).
const pending = new Map();
let nextId = 1;
parentPort.on('message', (m) => {
  if (m.op !== 'unit') return;
  const res = pending.get(m.id);
  pending.delete(m.id);
  res(m.module ? m : null);
});
// (testing bundles, thread_core.js linkBundle: FEXWASM_UNITLOG=file writes every
// unit asked for, "tid rip mode"; FEXWASM_PLAN=that file, in another run:
// each unit brings the 7 around it in its thread's order, over HTTP)
const unitLog = process.env.FEXWASM_UNITLOG;
let bundleMates;
if (process.env.FEXWASM_PLAN) {
  const by = new Map(), seen = new Set(), chunk = new Map();
  for (const l of fs.readFileSync(process.env.FEXWASM_PLAN, 'utf8').split('\n')) {
    const [t, r, m] = l.split(' ').map(Number), k = r + m * 4294967296;
    if (!l || m === 2 || seen.has(k)) continue;
    seen.add(k);
    if (!by.has(t)) by.set(t, []);
    by.get(t).push([r, m]);
  }
  for (const v of by.values()) for (let i = 0; i < v.length; i += 8) { const c = v.slice(i, i + 8); for (const [r, m] of c) chunk.set(r + m * 4294967296, c); }
  bundleMates = (rip, mode) => (chunk.get(rip + mode * 4294967296) || []).filter(([r, m]) => r !== rip || m !== mode);
}
// (FEXWASM_LINKCHECK=1: each bundle's module against the one kernel/unitlink.js makes of the same units)
const linkStats = { ok: 0, bad: 0 };
const linkCheck = process.env.FEXWASM_LINKCHECK ? async (list, bytes, space, xlat) => {
  const mine = Buffer.from(bytes), mods = [];
  for (const [r, m] of list) {
    const b = Buffer.from(await (await fetch(`${xlat}/xlat/unit?space=${space}&rip=${r}&mode=${m}`)).arrayBuffer());
    if (b.length > 24) mods.push(new Uint8Array(b.subarray(24 + 4 * b.readUInt32LE(20))));
  }
  const want = mods.length > 1 ? Buffer.from(FexUnitLink.linkUnits(mods).bytes) : Buffer.from(mods[0]);
  linkStats[want.equals(mine) ? 'ok' : 'bad']++;
  if (linkStats.bad === 1 || linkStats.ok % 25 === 1) fs.appendFileSync(process.env.FEXWASM_LINKCHECK, `tid ${workerData.tid} ok ${linkStats.ok} bad ${linkStats.bad} (last ${mods.length} units, ${want.length} / ${mine.length} bytes)\n`);
} : undefined;
// (FEXWASM_PACKS=1: units come in packs, translator.h fexwasm_pack; each thread compiles its own here)
const packMods = new Map();
const packModule = (id, bytes) => {
  if (!packMods.has(id)) packMods.set(id, bytes().then((b) => (b.length ? new WebAssembly.Module(b) : null)));
  return packMods.get(id);
};
FexLinuxThread.runThread({
  packModule,
  // (a unit without waiting, as the app's channel gives them: runtime.js pcross; FEXWASM_NOUNITNOW: without)
  fetchNow: process.env.FEXWASM_NOUNITNOW ? null : (url) => {
    const r = require('child_process').spawnSync('/usr/bin/curl', ['-s', '-f', url], { maxBuffer: 1 << 26 });
    return r.status === 0 ? new Uint8Array(r.stdout) : null;
  },
  bundleMates,
  linkCheck,
  data: workerData,
  post: (m) => parentPort.postMessage(m),
  unitBroker: bundleMates ? undefined : (space, rip, mode) => new Promise((res) => {
    if (unitLog) fs.appendFileSync(unitLog, `${workerData.tid} ${rip} ${mode}\n`);
    const id = nextId++;
    pending.set(id, res);
    parentPort.postMessage({ op: 'unit', id, space, rip, mode });
  }),
  threadMap: process.env.FEXWASM_THREADMAP ? threadId : 0,
  dumpDir: process.env.FEXWASM_DUMP_TRAPS,
  dump: (name, b) => fs.writeFileSync(path.join(process.env.FEXWASM_DUMP_TRAPS, name), b),
});
