// The x86 state the kernel handles beyond the general registers: segments
// (a thread that runs 32-bit code needs them: Wine's WoW64), EFLAGS and x87
// for signal frames, and the 32-bit syscall table (int 0x80).
//
// CPUState (FEXCore/Core/CoreState.h) holds each segment register's selector
// and base, and where its two descriptor tables are. Translated code loads a
// selector's base from there (mov to a segment register, far transfers,
// iret), and the runtime tells from CS whether a thread is in 32-bit code
// (runtime.js code32). The GDT is the thread's own, in its CPUState, with
// Linux's layout: 0x23 32-bit code, 0x2b data, 0x33 64-bit code, and three
// entries for TLS (set_thread_area). An LDT is the process's, made by its
// first modify_ldt; until then the LDT is the GDT, whose low entries are null.
'use strict';

const { PROT, MAP } = require('./abi.js');

const USER_CS32 = 0x23, USER_DS = 0x2b, USER_CS = 0x33, TLS_MIN = 12, TLS_MAX = 14, LDT_ENTRIES = 8192;
const COMPAT = 0x80000000; // (a syscall made with int 0x80: its number + this)

// --- segments ----------------------------------------------------------------
// A descriptor from struct user_desc { entry, base, limit, flags } at p.
function descriptor(dv, p) {
  const base = dv.getUint32(p + 4, true), limit = dv.getUint32(p + 8, true), f = dv.getUint32(p + 12, true);
  const contents = (f >> 1) & 3, readOnly = (f >> 3) & 1, notPresent = (f >> 5) & 1;
  // (all zero, or only "read, execute only, not present": the entry is cleared)
  if (!base && !limit && (f === 0 || (f & 0x7f) === 0x28)) return [0, 0];
  const lo = ((limit & 0xffff) | (base << 16)) >>> 0;
  const type = (contents << 2) | (readOnly ? 0 : 2) | 1;
  const hi = ((base >>> 16) & 0xff) | (type << 8) | (0x70 << 8) | ((notPresent ? 0 : 1) << 15) | (limit & 0xf0000) |
    (((f >> 6) & 1) << 20) | ((f & 1) << 22) | (((f >> 4) & 1) << 23) | (base & 0xff000000);
  return [lo, hi >>> 0];
}
const SEGS = ['es', 'cs', 'ss', 'ds']; // (their selectors and 32-bit bases in this order)

class Segments {
  // ctx: the thread's CPUState's address
  constructor(cfg, dv, ctx) { this.cfg = cfg; this.dv = dv; this.ctx = ctx; }
  get gdt() { return this.ctx + this.cfg.gdtOff; }
  selector(name) { return this.dv.getUint16(this.ctx + this.cfg[name + 'IdxOff'], true); }
  setSelector(name, v) { this.dv.setUint16(this.ctx + this.cfg[name + 'IdxOff'], v, true); }
  entry(sel) { return this.dv.getUint32(this.ctx + this.cfg.segTablesOff + ((sel >> 2) & 1) * 8, true) + (sel & 0xfff8); }
  // Is this code segment 32-bit? (No L in its descriptor.)
  code32(sel) { return sel > 3 && sel !== USER_CS && !(this.dv.getUint32(this.entry(sel) + 4, true) & 0x200000); }
  // Loads a segment register: its base with the selector, from the table.
  load(name, sel) {
    this.setSelector(name, sel);
    const e = this.entry(sel), lo = this.dv.getUint32(e, true), hi = this.dv.getUint32(e + 4, true);
    const base = ((lo >>> 16) | ((hi & 0xff) << 16) | (hi & 0xff000000)) >>> 0, i = SEGS.indexOf(name);
    if (i >= 0) this.dv.setUint32(this.ctx + this.cfg.esBaseOff + 4 * i, base, true);
    else this.dv.setBigUint64(this.ctx + this.cfg[name + 'Off'], BigInt(base), true);
  }
  // A thread about to start: its CPUState is a new one (host.state), another
  // thread's (clone), or a snapshot's: the tables' addresses are its own.
  bind(state) {
    const dv = this.dv, at = this.ctx + this.cfg.segTablesOff, was = dv.getUint32(at, true), ldt = dv.getUint32(at + 8, true);
    // (from a snapshot made before there were segments)
    if (!dv.getUint32(this.gdt + 8 * (USER_CS >> 3) + 4, true)) new Uint8Array(dv.buffer, this.gdt, 256).set(state.subarray(this.cfg.gdtOff, this.cfg.gdtOff + 256));
    dv.setBigUint64(at, BigInt(this.gdt), true);
    dv.setBigUint64(at + 8, BigInt(ldt && ldt !== was ? ldt : this.gdt), true);
  }
}
const segments = (k, t) => new Segments(k.cfg, t.proc.mm.dv, t.tb + k.cfg.ctx);

// set_thread_area(struct user_desc *): a TLS entry of the thread's GDT, the
// first free one (and its number stored) for entry -1.
function setThreadArea(k, t, p) {
  const s = segments(k, t), dv = s.dv;
  let i = dv.getInt32(p, true);
  if (i === -1) {
    for (i = TLS_MIN; i <= TLS_MAX && dv.getUint32(s.gdt + 8 * i + 4, true); i++);
    if (i > TLS_MAX) return -3; // ESRCH
    dv.setInt32(p, i, true);
  }
  if (i < TLS_MIN || i > TLS_MAX) return -22;
  const [lo, hi] = descriptor(dv, p);
  dv.setUint32(s.gdt + 8 * i, lo, true);
  dv.setUint32(s.gdt + 8 * i + 4, hi, true);
  // (as Linux does: a register that holds the entry's selector gets the new base)
  for (const name of ['fs', 'gs', 'ds', 'es']) if (s.selector(name) >> 2 === i << 1) s.load(name, s.selector(name));
  return 0;
}
// modify_ldt(func, ptr, bytes): 1 and 0x11 write an entry, 0 reads the table.
function modifyLdt(k, t, func, p, bytes) {
  const s = segments(k, t), table = () => t.proc.mm.dv.getUint32(s.ctx + k.cfg.segTablesOff + 8, true);
  if (func === 0) {
    const n = table() === s.gdt ? 0 : Math.min(bytes, 8 * LDT_ENTRIES);
    t.proc.mm.u8.copyWithin(p, table(), table() + n);
    return n;
  }
  if (func !== 1 && func !== 0x11) return -38;
  if (bytes !== 16) return -22;
  const i = s.dv.getUint32(p, true);
  if (i >= LDT_ENTRIES) return -22;
  if (table() === s.gdt) {
    const mm = t.proc.mm, n = 8 * LDT_ENTRIES, at = mm.findFree(n, 0x10000);
    if (at < 0) return -12;
    mm.zero(at, at + n);
    mm.insert({ start: at, end: at + n, prot: PROT.READ | PROT.WRITE, flags: MAP.PRIVATE | MAP.ANONYMOUS, name: '[ldt]', owner: t.proc.image });
    mm.ensure(at + n);
    mm.markDirty(at, at + n);
    for (const o of t.proc.threads.values()) mm.dv.setBigUint64(o.tb + k.cfg.ctx + k.cfg.segTablesOff + 8, BigInt(at), true);
  }
  const dv = t.proc.mm.dv, [lo, hi] = descriptor(dv, p); // (the memory may have grown)
  dv.setUint32(table() + 8 * i, lo, true);
  dv.setUint32(table() + 8 * i + 4, hi, true);
  return 0;
}

// --- EFLAGS --------------------------------------------------------------------
// The flags as a thread's CPUState has them: the lazy state (backend.cpp
// MaterializeFlags: kind, operands, NZCV) and FEX's raw PF, AF and DF.
const FO = { LT: 8, EQ: 6, GT: 2, UN: 3 }; // (arm64 NZCV of a float compare)
function nzcv(kind, a, b, was) {
  const pack = (n, z, c, v) => (n ? 8 : 0) | (z ? 4 : 0) | (c ? 2 : 0) | (v ? 1 : 0);
  const inv = kind & 0x10 ? 2 : 0, base = kind & 15;
  const op = base >= 7 && base <= 10 ? base - 6 : base; // (the kinds that keep the carry)
  if (op === 0) return was ^ inv;
  if (op >= 11) {
    const f = new DataView(new ArrayBuffer(16)), wide = op === 12 || op === 14;
    f.setBigUint64(0, a, true);
    f.setBigUint64(8, b, true);
    const x = wide ? f.getFloat64(0, true) : f.getFloat32(0, true), y = wide ? f.getFloat64(8, true) : f.getFloat32(8, true);
    const r = x < y ? FO.LT : x === y ? FO.EQ : x > y ? FO.GT : FO.UN;
    return (op >= 13 ? ((r & 4 || r & 1) ? 4 : 0) | (r & 2 && !(r & 1) ? 2 : 0) : r) ^ inv;
  }
  const bits = op === 5 || op === 6 ? (op === 5 ? 32 : 64) : op & 1 ? 32 : 64, sign = 1n << BigInt(bits - 1);
  const w = (v) => BigInt.asUintN(bits, v);
  a = w(a);
  b = w(b);
  const r = op <= 2 ? w(a - b) : op <= 4 ? w(a + b) : a;
  const c = op <= 2 ? a >= b : op <= 4 ? r < a : false;
  const v = op <= 2 ? ((a ^ b) & (a ^ r) & sign) !== 0n : op <= 4 ? ((a ^ r) & (b ^ r) & sign) !== 0n : false;
  const n = pack((r & sign) !== 0n, r === 0n, c, v);
  return (base === op ? n : (n & ~2) | (was & 2)) ^ inv;
}
const F_IF = 9, F_DF = 10; // (CPUState::flags, a byte each: X86Enums.h)
function eflags(k, t) {
  const cfg = k.cfg, dv = t.proc.mm.dv, u8 = t.proc.mm.u8, f = t.tb + cfg.ctx + cfg.flagsOff, lazy = t.tb + cfg.flagSpillAddr;
  const n = nzcv(dv.getUint32(lazy, true), dv.getBigUint64(lazy + 8, true), dv.getBigUint64(lazy + 16, true), dv.getUint32(t.tb + cfg.nzcvAddr, true) >>> 28);
  const pf = dv.getUint32(t.tb + cfg.ctx + cfg.pfOff, true), af = dv.getUint32(t.tb + cfg.ctx + cfg.pfOff + 4, true);
  let odd = pf & 0xff;
  odd ^= odd >> 4; odd ^= odd >> 2; odd ^= odd >> 1;
  let e = 2 | 1 << F_IF | (n & 2 ? 0 : 1) | (odd & 1 ? 0 : 4) | ((af ^ pf) & 0x10) | (n & 4 ? 0x40 : 0) | (n & 8 ? 0x80 : 0) | (n & 1 ? 0x800 : 0);
  if (u8[f + F_DF] & 0x80) e |= 1 << F_DF;
  for (const b of [14, 18, 21]) if (u8[f + b] & 1) e |= 1 << b; // NT, AC, ID
  return e;
}
// (lazy: the lazy state is these flags already: only the others)
function setEflags(k, t, e, lazy) {
  const cfg = k.cfg, dv = t.proc.mm.dv, u8 = t.proc.mm.u8, f = t.tb + cfg.ctx + cfg.flagsOff;
  if (!lazy) {
    u8.fill(0, t.tb + cfg.flagSpillAddr, t.tb + cfg.flagSpillAddr + 24);
    dv.setUint32(t.tb + cfg.nzcvAddr, ((e & 0x80 ? 8 : 0) | (e & 0x40 ? 4 : 0) | (e & 1 ? 0 : 2) | (e & 0x800 ? 1 : 0)) << 28 >>> 0, true);
  }
  dv.setUint32(t.tb + cfg.ctx + cfg.pfOff, e & 4 ? 0 : 1, true);
  dv.setUint32(t.tb + cfg.ctx + cfg.pfOff + 4, e & 0x10, true);
  u8[f + F_DF] = e & (1 << F_DF) ? 0xff : 1;
  for (const b of [14, 18, 21]) u8[f + b] = (e >> b) & 1;
}
// (a signal handler starts with DF clear)
function clearDF(k, t) { t.proc.mm.u8[t.tb + k.cfg.ctx + k.cfg.flagsOff + F_DF] = 1; }

// --- FXSAVE ----------------------------------------------------------------------
// The x87 registers are doubles in CPUState when the translator runs x87 so
// (cfg.x87 64: FEX's reduced precision), 80-bit in the FXSAVE image, which
// has them from the top of the stack.
const M64 = 0xffffffffffffffffn;
function toF80(bits) { // -> [mantissa, sign and exponent]
  const s = Number(bits >> 63n) << 15, e = Number(bits >> 52n) & 0x7ff, m = bits & 0xfffffffffffffn;
  if (e === 0x7ff) return [1n << 63n | m << 11n, s | 0x7fff];
  if (e) return [1n << 63n | m << 11n, s | (e + 15360)];
  if (!m) return [0n, s];
  const z = 52 - (m.toString(2).length - 1); // (a denormal: normal in 80 bits)
  return [(m << BigInt(11 + z)) & M64, s | (15361 - z)];
}
function fromF80(m, se) {
  const dv = new DataView(new ArrayBuffer(8)), e = se & 0x7fff;
  let v = 0;
  if (e === 0x7fff) v = (m << 1n) & M64 ? NaN : Infinity;
  else if (m) { const x = Math.max(-2000, e - 16383 - 63), h = Math.trunc(x / 2); v = Number(m) * 2 ** h * 2 ** (x - h); }
  dv.setFloat64(0, v, true);
  if (se & 0x8000) dv.setUint8(7, dv.getUint8(7) | 0x80);
  return dv.getBigUint64(0, true);
}
const FSW_BITS = [32, 40, 41, 42, 46], TOP = 43; // (IE, C0, C1, C2, C3 in CPUState::flags, and their place + 32 in the status word)
function saveFx(k, t, fp) {
  const cfg = k.cfg, dv = t.proc.mm.dv, u8 = t.proc.mm.u8, c = t.tb + cfg.ctx, f = c + cfg.flagsOff, top = u8[f + TOP] & 7;
  u8.fill(0, fp, fp + 512);
  dv.setUint16(fp, dv.getUint16(c + cfg.fcwOff, true), true);
  dv.setUint16(fp + 2, FSW_BITS.reduce((w, b) => w | (u8[f + b] & 1) << (b - 32), top << 11), true);
  u8[fp + 4] = u8[c + cfg.fcwOff + 2];
  dv.setUint32(fp + 24, dv.getUint32(c + cfg.mxcsrOff, true), true);
  dv.setUint32(fp + 28, 0xffff, true);
  for (let i = 0; i < 8; i++) {
    const r = c + cfg.mmOff + 16 * ((top + i) & 7), o = fp + 32 + 16 * i;
    if (cfg.x87 === 64) {
      const [m, se] = toF80(dv.getBigUint64(r, true));
      dv.setBigUint64(o, m, true);
      dv.setUint16(o + 8, se, true);
    } else u8.copyWithin(o, r, r + 10);
  }
  u8.copyWithin(fp + 160, c + cfg.xmmOff, c + cfg.xmmOff + 256);
}
function loadFx(k, t, fp) {
  const cfg = k.cfg, dv = t.proc.mm.dv, u8 = t.proc.mm.u8, c = t.tb + cfg.ctx, f = c + cfg.flagsOff;
  const sw = dv.getUint16(fp + 2, true), top = (sw >> 11) & 7;
  dv.setUint16(c + cfg.fcwOff, dv.getUint16(fp, true), true);
  for (const b of FSW_BITS) u8[f + b] = (sw >> (b - 32)) & 1;
  u8[f + TOP] = top;
  u8[c + cfg.fcwOff + 2] = u8[fp + 4];
  dv.setUint32(c + cfg.mxcsrOff, dv.getUint32(fp + 24, true), true);
  for (let i = 0; i < 8; i++) {
    const r = c + cfg.mmOff + 16 * ((top + i) & 7), o = fp + 32 + 16 * i;
    if (cfg.x87 !== 64) { u8.copyWithin(r, o, o + 10); continue; }
    // (one that went out as it is comes back as it was: a NaN's bits)
    const now = toF80(dv.getBigUint64(r, true)), m = dv.getBigUint64(o, true), se = dv.getUint16(o + 8, true);
    if (now[0] !== m || now[1] !== se) dv.setBigUint64(r, fromF80(m, se), true);
  }
  u8.copyWithin(c + cfg.xmmOff, fp + 160, fp + 416);
}

// --- the 32-bit syscall table ------------------------------------------------------
// What's called with int 0x80: from Wine's 64-bit code only the segment
// calls, whose arguments have to be below 4 GB; the rest, for 32-bit Linux
// code, only the calls that are the same with 32-bit arguments.
const SAME = { 1: 'exit', 3: 'read', 4: 'write', 6: 'close', 20: 'getpid', 158: 'sched_yield', 224: 'gettid', 252: 'exit_group', 355: 'getrandom' };
function compatSyscall(k, t, nr, a, SYS) {
  const n = (i) => Number(BigInt.asUintN(32, a[i])), s = (i) => Number(BigInt.asIntN(32, a[i]));
  if (nr === 243) return setThreadArea(k, t, n(0));
  if (nr === 123) return modifyLdt(k, t, s(0), n(1), n(2));
  const same = SAME[nr];
  return same && k.sys[SYS[same]] ? k.sys[SYS[same]].call(k, t, ...a) : undefined;
}

module.exports = { USER_CS32, USER_DS, USER_CS, COMPAT, Segments, segments, eflags, setEflags, clearDF, saveFx, loadFx, compatSyscall };
