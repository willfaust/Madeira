#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_DXMT_TEMP_REGS: a Direct3D 10/11 shader's own small array (up to 8 registers) is kept in registers.
1. The switch, the limit and the separate cache file, by their place in the source.
2. With AIRCONV=<a built airconv command line tool> and LLI=<LLVM 15's lli>: hand-made shaders (dxmt-temp-regs/gen.py)
   go through the whole translator with and without the switch, and the small one is run for every index: same answers."""
import os, re, subprocess, sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src'
bad = 0
def check(what, ok, got=''):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what + (f' ({got})' if got and not ok else '')); bad += not ok
base = (src / 'airconv/nt/dxbc_converter_base.cpp').read_text(encoding='utf-8')
cache = (src / 'dxmt/dxmt_shader_cache.cpp').read_text(encoding='utf-8')
check('off unless the switch is 1', "getenv(\"MADEIRA_DXMT_TEMP_REGS\")" in base and "mode = (e && e[0] == '1') ? 1 : 0;" in base)
check('arrays of up to 8 registers only', 'kMaxSelectLoweredIndexableTempRegisters = 8;' in base and '<= kMaxSelectLoweredIndexableTempRegisters && madeira_temp_regs()' in base)
check('reads and writes both ask it', base.count('UseSelectLowering(Index, TyHandle, VecSize)') == 2)
check('its shaders go to a cache file of their own', '"MADEIRA_DXMT_TEMP_REGS") == "1" ? "_tregs"' in cache)
tool, lli = os.environ.get('AIRCONV'), os.environ.get('LLI')
if tool:
    with tempfile.TemporaryDirectory() as t:
        subprocess.run([sys.executable, str(Path(__file__).resolve().parent / 'dxmt-temp-regs/gen.py')], cwd=t, check=True)
        def ll(name, on):
            env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_TEMP_REGS'}
            if on: env['MADEIRA_DXMT_TEMP_REGS'] = on
            r = subprocess.run([tool, '-S', '-o', f'{t}/{name}.ll', f'{t}/{name}.dxbc'], env=env, capture_output=True, text=True)
            return Path(t, name + '.ll').read_text() if r.returncode == 0 else 'failed', r.stderr
        off, log = ll('small', None); on, log1 = ll('small', '1'); big, _ = ll('large', '1'); big0, _ = ll('large', None)
        check('without the switch the small array stays in memory', off.count(' alloca ') == 1 and '[temp-regs]' in log and 'kept in memory' in log)
        check('with it there is no array in memory', ' alloca ' not in on and ' load ' not in on and 'define' in on and 'kept in registers' in log1)
        check('a 16-register array is left alone', big == big0 and ' alloca ' in big)
        if lli:
            def values(text):
                out = []
                body = text[text.index('define'):].split('\n}\n')[0] + '\n}\n'
                calls = ''.join(f'''
  %r{n} = call <{{ <4 x i32> }}> @shader_main(<4 x i32> <i32 {x}, i32 {y}, i32 7000, i32 9>)
  %v{n} = extractvalue <{{ <4 x i32> }}> %r{n}, 0
''' + ''.join(f'  %e{n}_{c} = extractelement <4 x i32> %v{n}, i32 {c}\n  call i32 (i8*, ...) @printf(i8* getelementptr ([4 x i8], [4 x i8]* @f, i32 0, i32 0), i32 %e{n}_{c})\n' for c in range(4))
                    for n, (x, y) in enumerate((a, b) for a in range(4) for b in range(4)))
                body = re.sub(r' #\d+|, ![\w.]+ !\d+| local_unnamed_addr', '', body)
                Path(t, 'run.ll').write_text('@f = private constant [4 x i8] c"%d \\00"\ndeclare i32 @printf(i8*, ...)\n' + body + 'define i32 @main() {' + calls + '  ret i32 0\n}\n')
                r = subprocess.run([lli, f'{t}/run.ll'], capture_output=True, text=True)
                return r.stdout.split() or [r.stderr[:300]]
            want = []
            for x in range(4):
                for y in range(4):
                    want += [str(v) for v in ((x if x == y else 100 * x), 100 * x + 1, (7000 if x == y else 100 * x + 2), 100 * x + 3)]
            a, b = values(off), values(on)
            check('run for every index: right answers without it', a == want, ' '.join(a[:12]))
            check('run for every index: the same answers with it', b == want, ' '.join(b[:12]))
        else: print('NOTE LLI is not set: the shaders were not run')
else: print('NOTE AIRCONV is not set: the whole translator was not run')
sys.exit(bool(bad))
