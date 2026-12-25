// Packs of units (translator.h fexwasm_pack): code that's asked for again and
// again comes to be in one, and does so again after its pack was retired.
//   node tests/packs-test.js     (needs out/fexserve: build.sh fexserve)
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const PORT = 18200 + (process.pid % 700), BASE = 0x400000, FNS = 160, FN = 16;
const url = (route, q = '') => `http://127.0.0.1:${PORT}/xlat/${route}?linux=1&space=1${q}`;
const post = (route, body, q) => fetch(url(route, q), { method: 'POST', body });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const check = (what, ok) => { console.log(`${ok ? 'ok  ' : 'FAIL'} ${what}`); if (!ok) process.exitCode = 1; };

// FNS functions of their own: mov eax, n; ret
const code = Buffer.alloc(0x1000 * Math.ceil((FNS * FN) / 0x1000), 0xcc);
for (let n = 0; n < FNS; n++) { code[n * FN] = 0xb8; code.writeUInt32LE(1000 + n, n * FN + 1); code[n * FN + 5] = 0xc3; }

// What comes for function n: its pack's id, or null (alone)
async function ask(n) {
  const r = new DataView(await (await fetch(url('pack', `&rip=${BASE + n * FN}&mode=0`))).arrayBuffer());
  if (r.byteLength < 4) throw new Error(`nothing for function ${n}`);
  return r.getUint32(0, true) === 1 ? r.getBigUint64(8, true) : null;
}
const askAll = async (from, to) => { const ids = []; for (let n = from; n < to; n++) ids.push(await ask(n)); return ids; };
const alone = (ids) => ids.filter((x) => x === null).length;
// Asks until all of them come in a pack (it's linked on a thread of its own), a few seconds at most
async function packed(from, to) {
  for (let i = 0; i < 30; i++) {
    const ids = await askAll(from, to);
    if (!alone(ids)) return ids;
    await sleep(100);
  }
  return null;
}
const retire = (id) => post('packretire', Buffer.from(new BigUint64Array([id]).buffer));

async function session(dir, f) {
  const p = spawn(path.join(__dirname, '..', 'out', 'fexserve'), ['--linux', String(PORT), `cache=${dir}`], { stdio: ['ignore', 'ignore', 'pipe'] });
  let err = '';
  p.stderr.on('data', (d) => { err += d; });
  try {
    for (let i = 0; !err.includes('fexserve on'); i++) { if (i > 100) throw new Error(`fexserve doesn't start: ${err}`); await sleep(50); }
    await post('code', code, `&addr=${BASE.toString(16)}`);
    await f();
  } catch (e) { check(`${e.message} ${err.slice(-300)}`, false); }
  const gone = new Promise((r) => p.on('exit', r));
  p.kill();
  await gone;
}

(async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'packs-test-'));
  let first, second;
  await session(dir, async () => {
    check('the first two times each comes alone', alone(await askAll(0, 128)) === 128 && alone(await askAll(0, 128)) === 128);
    first = (await packed(0, 128) || [])[0];
    check('then in a pack', !!first);
    await retire(first);
    check('its pack retired, each comes alone', alone(await askAll(20, 128)) === 108);
    second = (await packed(20, 148) || [])[20];
    check('and, asked for again and again, in a new pack', !!second && second !== first);
    await retire(second);
    const same = (await packed(20, 148) || [])[20];
    check('the very same units again: their pack is back', same === second);
  });
  await session(dir, async () => {
    const ids = await askAll(0, 148);
    check('the next session starts with the pack that is in use', ids[60] === second && ids[147] === second);
    check('and not with the retired one', !ids.includes(first));
  });
  console.log(`(its files: ${dir})`);
})();
