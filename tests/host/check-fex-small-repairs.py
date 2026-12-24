#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""fex-small-repairs (FEX): three small faults and one leftover probe.

[flags]  fsin, fcos, fptan, fprem, f2xm1 and fscale changed the processor flags when their slow path ran.
[cas]    `lock cmpxchg` of a 16-bit value across 16 bytes reported success when another thread had changed the upper byte.
[cpuid]  the level 3 cache claimed 16385 sets (the field holds the number minus one).
[probe]  a trace for one address of one game read the program's memory while translating, and could crash there.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
failures = []


def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond:
        failures.append(what)


def fn(src, name):
    """The definition of `name` at the left margin, without its forward declarations."""
    for m in re.finditer(r'^[A-Za-z_][^\n;{}]*\b' + name + r'\s*\(', src, re.M):
        end = src.find('\n{', m.start())
        if end >= 0 and ';' not in re.sub(r'/\*.*?\*/', '', src[m.start():end], flags=re.S):
            return src[m.start():src.index('\n}', end) + 2] + '\n'
    raise SystemExit('FAIL ' + name + ' not found')


def block(src, start):
    """The brace-balanced statement that begins with the line holding `start`."""
    i = src.rindex('\n', 0, src.index(start)) + 1
    depth, j = 0, src.index('{', i)
    while True:
        depth += {'{': 1, '}': -1}.get(src[j], 0)
        j += 1
        if not depth:
            return src[i:j] + '\n'


def run(name, code, cc=('cc',), under=(), env=None, libs=()):
    with tempfile.TemporaryDirectory() as d:
        c, exe = Path(d, name + '.c'), str(Path(d, name))
        c.write_text(code)
        r = subprocess.run([*cc, '-w', '-O1', '-o', exe, str(c), '-lpthread', *libs], capture_output=True, text=True)
        if r.returncode:
            return 'BUILD ' + r.stderr[-1500:]
        try:
            r = subprocess.run([*under, exe], capture_output=True, text=True, timeout=60, env={**os.environ, **(env or {})})
        except subprocess.TimeoutExpired:
            return 'TIMEOUT'
        return r.stdout + ('' if r.returncode in (0, 1) else f'\nexit {r.returncode}')


import shutil

harness = os.environ.get('MADEIRA_FEX_HARNESS')      # a TestHarnessRunner built from this FEX tree for aarch64 Linux
qemu = shutil.which('qemu-aarch64') or shutil.which('qemu-aarch64-static')


def asm(path, **env):
    """Runs one FEX unit test; True when every register ends as the test says."""
    text = Path(path).read_text()
    bits = '32' if '32BIT' in text else '64'
    with tempfile.TemporaryDirectory() as d:
        src, out, cfg = (str(Path(d, n)) for n in ('t.asm', 't.bin', 't.cfg'))
        head = f'BITS {bits}\n' + ('org 10000h\nmov eax, 0x17\nmov ds, ax\nmov es, ax\n' if bits == '32' else '')
        Path(src).write_text(head + text + '\nret\n')
        subprocess.run(['nasm', '-w-all', '-i', str(root / 'FEX/unittests/ASM/Includes') + '/', src, '-o', out], check=True)
        subprocess.run([sys.executable, str(root / 'FEX/Scripts/json_asm_config_parse.py'), str(path), cfg], check=True)
        r = subprocess.run([qemu, '-cpu', 'max,pauth-impdef=on', harness, out, cfg], capture_output=True, text=True, timeout=60,
                           env={**os.environ, 'HUNT_HF': 'avx' if bits == '64' else 'afp', **env})
        return 'Passed? Yes' in r.stdout + r.stderr


core = (root / 'FEX/FEXCore/Source/Interface/Core/Core.cpp').read_text()
check('g_madeira_last_vt2 = *reinterpret_cast<uint64_t*>(vt + 0x10)' not in core, '[probe] is gone')

arch = (root / 'FEX/FEXCore/Source/Utils/ArchHelpers/Arm64.cpp').read_text()
at = arch.index('static uint16_t DoCAS16(')
cas = arch[arch.rindex('template', 0, at):arch.index('\n}\n', at) + 3]
code = r'''#include <atomic>
#include <cstdint>
#include <cstdio>
#include <optional>
#define FEXCORE_TELEMETRY_SET(a, b)
static bool MadeiraSmallRepairs() { return true; }
namespace FEXCore::Utils::SpinWaitLock { template<class T> struct UniqueSpinMutex { UniqueSpinMutex(T*) {} }; }
template<typename T> using CASExpectedFn = T (*)(T, T);
template<typename T> using CASDesiredFn = T (*)(T, T);
static uint64_t RaceAddr; static uint8_t RaceVal; static bool Race;
static uint8_t LoadAcquire8(uint64_t A) { return reinterpret_cast<std::atomic<uint8_t>*>(A)->load(); }
static bool StoreCAS8(uint8_t& E, uint8_t V, uint64_t A) {
  if (Race) { Race = false; *(uint8_t*)RaceAddr = RaceVal; }   // another thread's store lands here
  return reinterpret_cast<std::atomic<uint8_t>*>(A)->compare_exchange_strong(E, V);
}
'''
stubs = [s for s in ('LoadAcquire16', 'LoadAcquire32', 'LoadAcquire64', 'StoreCAS16', 'StoreCAS32', 'StoreCAS64') if s in cas]
for s in stubs:
    t = f'uint{s[-2:]}_t'
    code += f'static {t} {s}(uint64_t A) {{ return reinterpret_cast<std::atomic<{t}>*>(A)->load(); }}\n' if s[0] == 'L' else \
            f'static bool {s}({t}& E, {t} V, uint64_t A) {{ return reinterpret_cast<std::atomic<{t}>*>(A)->compare_exchange_strong(E, V); }}\n'
code += cas + r'''
int main() {
  alignas(64) uint8_t m[64] {};
  auto Expected = [](uint16_t, uint16_t e) { return e; };
  auto Desired = [](uint16_t, uint16_t d) { return d; };
  uint64_t a = (uint64_t)(m + 15);
  RaceAddr = a + 1; RaceVal = 0x7f; Race = true;
  uint16_t r = DoCAS16<false>(1, 0, a, Expected, Desired, nullptr), mem = m[15] | m[16] << 8;
  printf("raced: seen %x memory %x\\n", r, mem);
  m[15] = m[16] = 0;
  r = DoCAS16<false>(0x1234, 0, a, Expected, Desired, nullptr);
  printf("alone: seen %x memory %x\\n", r, m[15] | m[16] << 8);
}
'''.replace('\\\\', '\\')
out = run('cas', code, cc=('c++', '-std=c++20', '-x', 'c++'), libs=('-latomic',))
check('raced: seen 0' not in out and 'raced: seen' in out and 'alone: seen 0 memory 1234' in out, '[cas] ' + out.strip()[-300:])

cpuid = (root / 'FEX/FEXCore/Source/Interface/Core/CPUID.cpp').read_text()
sets = re.findall(r'Res\.ecx = ([^;]*0x4000[^;]*);', cpuid)
check(len(sets) == 2 and all('0x3FFF' in s for s in sets), '[cpuid] the sets field is 0x3FFF: ' + ', '.join(sets))
disp = (root / 'FEX/FEXCore/Source/Interface/Core/Dispatcher/Dispatcher.cpp').read_text()
check(disp.count('  RestoreGuestNZCVForFallback();') == 7, '[flags] all seven slow paths put the flags back first')
if not (harness and qemu and shutil.which('nasm')):
    print('skip the runs: set MADEIRA_FEX_HARNESS to a TestHarnessRunner of this tree (aarch64 Linux); needs qemu-aarch64 and nasm')
else:
    t, env = root / 'tests/host/fex/fex-small-repairs-flags.asm', {'FEX_X87REDUCEDPRECISION': '1'}
    check(asm(t, **env), '[flags] stay')
    check(not asm(t, MADEIRA_FEX_SMALL_REPAIRS='0', **env), '[flags] are lost with MADEIRA_FEX_SMALL_REPAIRS=0 (the old way)')

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
