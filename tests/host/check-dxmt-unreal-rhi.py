#!/usr/bin/env python3
"""unreal-rhi: Unreal Engine's RHI thread with Direct3D 11 (dxmt/src/d3d11/d3d11_unreal_rhi.hpp). The flag is found by the
code that reads it, and only when that is exactly as expected. By Will Faust (willfaust/Madeira, app-store-target,
tests/host/check-unreal-thread.py); only the paths and the last check are ours."""
import os, pathlib, struct, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
SRC = dxmt_patched.root() / 'dxmt/src/d3d11'
HARNESS = r'''
#include "d3d11_unreal_rhi.hpp"
#include <cstdio>
#include <vector>
int main(int, char **v) {
  FILE *f = fopen(v[1], "rb");
  std::vector<uint8_t> d(1 << 20);
  d.resize(fread(d.data(), 1, d.size(), f));
  uint8_t *p = unreal::RhiThreadFlag(d.data(), 0x1000);
  printf("%lx\n", p ? (long)(p - d.data()) : 0L);
}
'''
CODE, TEXT, VARS, END = 0x1000, 0x5000, 0x8000, 0x9000
NAME = TEXT + 0x124
FLAG, USE = VARS + 0x278, VARS + 0x164


def image(before=b'', compare='imm', jump='near', store='imm', name='norhithread', uses=1, flag=FLAG, value=0, machine=0x8664, code_size=0x4000, past=0x90):
    d = bytearray(END)
    d[0:2] = b'MZ'
    struct.pack_into('<I', d, 0x3c, 0x80)
    struct.pack_into('<IHH', d, 0x80, 0x4550, machine, 3)
    struct.pack_into('<H', d, 0x94, 240)
    struct.pack_into('<HBBI', d, 0x98, 0x20b, 14, 0, code_size)
    for i, (n, va, size, flags) in enumerate(((b'.text', CODE, TEXT - CODE, 0x60000020), (b'.rdata', TEXT, VARS - TEXT, 0x40000040), (b'.data', VARS, END - VARS, 0xc0000040))):
        struct.pack_into('<8sIIII12xI', d, 0x98 + 240 + 40 * i, n, size, va, size, va, flags)
    d[CODE:TEXT] = b'\xcc' * (TEXT - CODE)
    d[NAME:NAME + 24] = name.encode('utf-16le').ljust(24, b'\0')
    d[flag] = value
    at = CODE + 0x1800

    def put(b, target=None, tail=0):
        nonlocal at
        d[at:at + len(b)] = b
        at += len(b)
        if target is not None:
            struct.pack_into('<i', d, at, target - (at + 4 + tail))
            at += 4
    put(before)
    # another flag first, as the engine has it: only the nearest counts
    put(b'\x80\x3d', VARS + 0x2a9, 1); put(b'\0'); put(b'\x74\x7b')
    if compare == 'imm': put(b'\x80\x3d', flag, 1); put(b'\0')
    elif compare == 'reg': put(b'\x44\x38\x35', flag)
    elif compare == 'one': put(b'\x80\x3d', flag, 1); put(b'\1')
    if jump == 'near': put(b'\x74' + bytes([past - 40 if past > 40 else past]))
    elif jump == 'far': put(b'\x0f\x84', at + 6 + past)
    elif jump == 'jne': put(b'\x75' + bytes([past - 40]))
    if store == 'imm': put(b'\xc6\x05', USE, 1); put(b'\1')
    elif store == 'reg': put(b'\x44\x88\x35', USE)
    elif store == 'call': put(b'\xe8\0\0\0\0')
    put(b'\xe8\x10\0\0\0\x48\x8b\xc8'); put(b'\x48\x8d\x15', TEXT + 0x100); put(b'\xe8\x20\0\0\0\x84\xc0\x74\x09')
    for _ in range(uses): put(b'\x48\x8d\x15', NAME)
    put(b'\xe8\x30\0\0\0')
    return bytes(d)


CASES = [
    ('as the engine has it', image(), FLAG),
    ('a register for the 1', image(store='reg'), FLAG),
    ('a register for the 0', image(compare='reg'), FLAG),
    ('a long jump', image(jump='far', past=0x120), FLAG),
    ('a flag that is on already', image(value=1), FLAG),
    ('no such argument', image(name='norhithreax'), 0),
    ('an argument that only begins so', image(name='norhithreads'[:11] + 's'), 0),
    ('named twice', image(uses=2), 0),
    ('never named', image(uses=0), 0),
    ('another comparison', image(compare='one'), 0),
    ('another branch', image(jump='jne'), 0),
    ('something else than a store', image(store='call'), 0),
    ('a branch that ends too soon', image(past=0x2a), 0),
    ('a flag that is no variable', image(flag=TEXT + 0x800), 0),
    ('a value that is no flag', image(value=7), 0),
    ('a 32-bit program', image(machine=0x14c), 0),
    ('a small program', image(code_size=0x800), 0),
    ('no program', b'\0' * 0x1000, 0),
]

with tempfile.TemporaryDirectory() as t:
    open(f'{t}/h.cpp', 'w').write(HARNESS)
    open(f'{t}/e.cpp', 'w').write('int main() {}')
    SANITIZE = ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']   # where the compiler has them
    if subprocess.run([os.environ.get('CXX', 'c++'), *SANITIZE, f'{t}/e.cpp', '-o', f'{t}/e'], capture_output=True).returncode:
        SANITIZE = []
    subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++20', '-O1', '-Wall', '-Werror', *SANITIZE,
                    '-I', str(SRC), f'{t}/h.cpp', '-o', f'{t}/h'], check=True)
    bad = 0
    for what, data, want in CASES:
        open(f'{t}/i', 'wb').write(data)
        r = subprocess.run([f'{t}/h', f'{t}/i'], capture_output=True, text=True)
        got = int(r.stdout, 16) if r.returncode == 0 else -1
        ok = got == want
        bad += not ok
        print(f"{'PASS' if ok else 'FAIL'}: {what}" + ('' if ok else f': {got:#x}, not {want:#x} {r.stderr[:300]}'))
header, device = (SRC / 'd3d11_unreal_rhi.hpp').read_text(), (SRC / 'd3d11.cpp').read_text()
create = device[device.index('D3D11CreateDeviceAndSwapChain('):]
ok = 'getEnvVar("MADEIRA_UNREAL_RHI_THREAD") != "1"' in header and create.count('AllowUnrealRhiThread();') == 1 and \
    create.index('hr = D3D11CoreCreateDevice(') < create.index('AllowUnrealRhiThread();') < create.index('return S_OK;')
print(f"{'PASS' if ok else 'FAIL'}: only the switch turns it on, once the device is made")
sys.exit(bool(bad or not ok))
