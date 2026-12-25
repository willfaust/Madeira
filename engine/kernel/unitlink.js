// Links several translated units (each its own small wasm module: types,
// imports, a helper or two, one exported `run`) into one module, so that
// JSC keeps one module's worth of metadata for many units: per live unit
// WebContent paid ~20-40 KB (measured), most of it per module
// and per instance (research-vm/FINDINGS2-jitmem.md: 56 -> 25 KB a unit
// at 8-32 units a module).
//
// linkUnits(list) -> { bytes, names }: list is the units' module bytes. In
// the linked module:
//   - imports a unit has of its own (globals `d` and `s<i>`: where its code
//     moved, its inline caches' slots) come from module "u<k>" (k: its
//     place in the list), the rest (memory, tb, functions, the table) from
//     "e", once;
//   - types are shared;
//   - unit k's run is exported as names[k] ("r<k>").
// Every function, global, type and table index in the code is renumbered.
(function (G) {
  'use strict';

  // --- bytes in ---
  function reader(b, at = 0) {
    const r = { b, at };
    r.u8 = () => b[r.at++];
    r.u32 = () => {
      let v = 0, s = 0, x;
      do { x = b[r.at++]; v += (x & 0x7f) * 2 ** s; s += 7; } while (x & 0x80);
      return v;
    };
    r.skipLeb = () => { while (b[r.at++] & 0x80); };
    r.s33 = () => { // (a block type: a type index if non-negative)
      let v = 0n, s = 0n, x;
      do { x = b[r.at++]; v |= BigInt(x & 0x7f) << s; s += 7n; } while (x & 0x80);
      if (x & 0x40) v -= 1n << s;
      return v;
    };
    r.bytes = (n) => { const o = b.subarray(r.at, r.at + n); r.at += n; return o; };
    r.name = () => new TextDecoder().decode(r.bytes(r.u32()));
    return r;
  }
  // --- bytes out ---
  function writer() {
    let buf = new Uint8Array(1024), n = 0;
    const room = (k) => { if (n + k > buf.length) { const nb = new Uint8Array(Math.max(buf.length * 2, n + k)); nb.set(buf.subarray(0, n)); buf = nb; } };
    const w = {
      u8(x) { room(1); buf[n++] = x; },
      u32(v) { do { let x = v % 128; v = Math.floor(v / 128); if (v) x |= 0x80; w.u8(x); } while (v); },
      s33(v) { // (BigInt)
        for (;;) { const x = Number(v & 0x7fn); v >>= 7n; const done = (v === 0n && !(x & 0x40)) || (v === -1n && (x & 0x40)); w.u8(done ? x : x | 0x80); if (done) return; }
      },
      bytes(a) { room(a.length); buf.set(a, n); n += a.length; },
      name(s) { const e = new TextEncoder().encode(s); w.u32(e.length); w.bytes(e); },
      out() { return buf.slice(0, n); },
      get length() { return n; },
    };
    return w;
  }

  // A module's sections we need, by id.
  function parse(bytes) {
    if (bytes[0] !== 0 || bytes[1] !== 0x61 || bytes[2] !== 0x73 || bytes[3] !== 0x6d) throw new Error('unitlink: not a wasm module');
    const r = reader(bytes, 8), m = { types: [], imports: [], funcs: [], exports: [], code: [] };
    while (r.at < bytes.length) {
      const id = r.u8(), size = r.u32(), end = r.at + size;
      if (id === 1) {
        for (let n = r.u32(), i = 0; i < n; i++) { // (func types: kept as bytes, the form byte on)
          const s = r.at;
          if (r.u8() !== 0x60) throw new Error('unitlink: a type that is not a function');
          for (let k = 0; k < 2; k++) for (let c = r.u32(); c--;) r.u8();
          m.types.push(bytes.slice(s, r.at));
        }
      } else if (id === 2) {
        for (let n = r.u32(), i = 0; i < n; i++) {
          const mod = r.name(), field = r.name(), kind = r.u8(), s = r.at;
          let desc, type;
          if (kind === 0) type = r.u32(); // func
          else if (kind === 1) { r.u8(); const f = r.u8(); r.u32(); if (f & 1) r.u32(); } // table
          else if (kind === 2) { const f = r.u8(); r.u32(); if (f & 1) r.u32(); } // memory
          else if (kind === 3) { r.u8(); r.u8(); } // global
          else throw new Error('unitlink: import kind ' + kind);
          desc = bytes.slice(s, r.at);
          m.imports.push({ mod, field, kind, desc, type });
        }
      } else if (id === 3) {
        for (let n = r.u32(), i = 0; i < n; i++) m.funcs.push(r.u32());
      } else if (id === 7) {
        for (let n = r.u32(), i = 0; i < n; i++) { const name = r.name(), kind = r.u8(), index = r.u32(); m.exports.push({ name, kind, index }); }
      } else if (id === 10) {
        for (let n = r.u32(), i = 0; i < n; i++) { const sz = r.u32(); m.code.push(bytes.subarray(r.at, r.at + sz)); r.at += sz; }
      } else if (id !== 0) {
        throw new Error('unitlink: section ' + id + ' (units have none)');
      }
      r.at = end;
    }
    return m;
  }

  // A function body with its indices renumbered (fn, gl, ty, tb: old -> new).
  function rewrite(body, fn, gl, ty, tb) {
    const r = reader(body), w = writer();
    // locals: kept
    const nl = r.u32();
    w.u32(nl);
    for (let i = 0; i < nl; i++) { w.u32(r.u32()); w.u8(r.u8()); }
    const copy = (from) => w.bytes(body.subarray(from, r.at));
    const memarg = () => { r.skipLeb(); r.skipLeb(); };
    while (r.at < body.length) {
      const s = r.at, op = r.u8();
      switch (op) {
        case 0x02: case 0x03: case 0x04: { // block, loop, if: a block type
          const t = body[r.at];
          if (t === 0x40 || (t >= 0x6f && t <= 0x7f)) { r.at++; copy(s); }
          else { const v = r.s33(); w.u8(op); w.s33(BigInt(ty[Number(v)])); }
          break;
        }
        case 0x0c: case 0x0d: r.skipLeb(); copy(s); break;
        case 0x0e: { for (let n = r.u32(); n--;) r.skipLeb(); r.skipLeb(); copy(s); break; }
        case 0x10: case 0x12: { const f = r.u32(); w.u8(op); w.u32(fn[f]); break; } // call, return_call
        case 0x11: case 0x13: { const t = r.u32(), tab = r.u32(); w.u8(op); w.u32(ty[t]); w.u32(tb[tab]); break; }
        case 0x1c: { for (let n = r.u32(); n--;) r.u8(); copy(s); break; } // select t
        case 0x20: case 0x21: case 0x22: r.skipLeb(); copy(s); break;
        case 0x23: case 0x24: { const g = r.u32(); w.u8(op); w.u32(gl[g]); break; }
        case 0x25: case 0x26: { const t = r.u32(); w.u8(op); w.u32(tb[t]); break; }
        case 0x3f: case 0x40: r.u8(); copy(s); break;
        case 0x41: case 0x42: r.skipLeb(); copy(s); break;
        case 0x43: r.at += 4; copy(s); break;
        case 0x44: r.at += 8; copy(s); break;
        case 0xd0: r.u8(); copy(s); break;
        case 0xd2: { const f = r.u32(); w.u8(op); w.u32(fn[f]); break; }
        case 0xfc: {
          const sub = r.u32();
          if (sub <= 7) { copy(s); break; } // saturating truncations
          if (sub === 8) { r.skipLeb(); r.u8(); copy(s); break; } // memory.init
          if (sub === 9 || sub === 13) { r.skipLeb(); copy(s); break; } // data.drop, elem.drop
          if (sub === 10) { r.u8(); r.u8(); copy(s); break; } // memory.copy
          if (sub === 11) { r.u8(); copy(s); break; } // memory.fill
          if (sub === 12) { const e = r.u32(), t = r.u32(); w.u8(op); w.u32(sub); w.u32(e); w.u32(tb[t]); break; } // table.init
          if (sub === 14) { const a = r.u32(), b = r.u32(); w.u8(op); w.u32(sub); w.u32(tb[a]); w.u32(tb[b]); break; } // table.copy
          if (sub >= 15 && sub <= 17) { const t = r.u32(); w.u8(op); w.u32(sub); w.u32(tb[t]); break; } // table.grow/size/fill
          throw new Error('unitlink: 0xfc ' + sub);
        }
        case 0xfd: { // SIMD
          const sub = r.u32();
          if (sub <= 0x0b || sub === 0x5c || sub === 0x5d) memarg(); // loads, store, load_zero
          else if (sub === 0x0c || sub === 0x0d) r.at += 16; // v128.const, shuffle
          else if (sub >= 0x15 && sub <= 0x22) r.at += 1; // lanes
          else if (sub >= 0x54 && sub <= 0x5b) { memarg(); r.at += 1; } // load/store lane
          copy(s);
          break;
        }
        case 0xfe: { // atomics
          const sub = r.u32();
          if (sub === 0x03) r.u8(); else memarg();
          copy(s);
          break;
        }
        default:
          if (op >= 0x28 && op <= 0x3e) { memarg(); copy(s); break; }
          copy(s); // (no immediates)
      }
    }
    return w.out();
  }

  // Per-unit imports: the globals a unit has of its own.
  const own = (imp) => imp.kind === 3 && (imp.field === 'd' || /^s\d+$/.test(imp.field));

  function linkUnits(list) {
    const types = [], typeAt = new Map();
    const typeOf = (t) => { const k = t.join(','); let i = typeAt.get(k); if (i === undefined) { i = types.length; types.push(t); typeAt.set(k, i); } return i; };
    const mods = list.map(parse);
    // imports: functions first (their indices come before the defined ones),
    // then tables, memories, globals, each in its own index space
    const fimps = [], fimpAt = new Map(), timps = [], timpAt = new Map(), mimps = [], gimps = [], gimpAt = new Map();
    const maps = mods.map((m, k) => {
      const ty = m.types.map((t) => typeOf(t)), fn = [], gl = [], tb = [];
      for (const imp of m.imports) {
        const key = `${imp.mod}.${imp.field}`;
        if (imp.kind === 0) {
          const kk = key + ':' + ty[imp.type];
          let i = fimpAt.get(kk);
          if (i === undefined) { i = fimps.length; fimps.push({ mod: imp.mod, field: imp.field, type: ty[imp.type] }); fimpAt.set(kk, i); }
          fn.push(i);
        } else if (imp.kind === 1) {
          let i = timpAt.get(key);
          if (i === undefined) { i = timps.length; timps.push(imp); timpAt.set(key, i); }
          tb.push(i);
        } else if (imp.kind === 2) {
          if (!mimps.length) mimps.push(imp);
        } else {
          const mine = own(imp), kk = mine ? `u${k}.${imp.field}` : key;
          let i = gimpAt.get(kk);
          if (i === undefined) { i = gimps.length; gimps.push({ mod: mine ? `u${k}` : imp.mod, field: imp.field, desc: imp.desc }); gimpAt.set(kk, i); }
          gl.push(i);
        }
      }
      return { ty, fn, gl, tb };
    });
    // defined functions: each unit's own, in order (no folding of equal
    // helpers: they're small next to run, and the renumbering stays simple)
    const nf = fimps.length, defs = [], names = [];
    mods.forEach((m, k) => {
      const mp = maps[k], first = mp.fn.length; // (its imported functions came first)
      for (let i = 0; i < m.funcs.length; i++) mp.fn[first + i] = nf + defs.length + i;
      const run = m.exports.find((e) => e.kind === 0 && e.name === 'run');
      if (!run) throw new Error('unitlink: a unit without run');
      for (let i = 0; i < m.funcs.length; i++) {
        defs.push({ type: mp.ty[m.funcs[i]], body: rewrite(m.code[i], mp.fn, mp.gl, mp.ty, mp.tb) });
        if (run.index === first + i) names.push({ name: 'r' + k, index: mp.fn[first + i] });
      }
    });
    // out
    const w = writer();
    w.bytes(new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]));
    const section = (id, fill) => { const s = writer(); fill(s); const b = s.out(); w.u8(id); w.u32(b.length); w.bytes(b); };
    section(1, (s) => { s.u32(types.length); for (const t of types) s.bytes(t); });
    section(2, (s) => {
      s.u32(fimps.length + timps.length + mimps.length + gimps.length);
      for (const f of fimps) { s.name(f.mod); s.name(f.field); s.u8(0); s.u32(f.type); }
      for (const t of timps) { s.name(t.mod); s.name(t.field); s.u8(1); s.bytes(t.desc); }
      for (const mm of mimps) { s.name(mm.mod); s.name(mm.field); s.u8(2); s.bytes(mm.desc); }
      for (const g of gimps) { s.name(g.mod); s.name(g.field); s.u8(3); s.bytes(g.desc); }
    });
    section(3, (s) => { s.u32(defs.length); for (const d of defs) s.u32(d.type); });
    section(7, (s) => { s.u32(names.length); for (const e of names) { s.name(e.name); s.u8(0); s.u32(e.index); } });
    section(10, (s) => { s.u32(defs.length); for (const d of defs) { s.u32(d.body.length); s.bytes(d.body); } });
    return { bytes: w.out(), names: names.map((e) => e.name) };
  }

  const api = { linkUnits, parse, rewrite };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  G.FexUnitLink = api;
})(typeof globalThis !== 'undefined' ? globalThis : self);
