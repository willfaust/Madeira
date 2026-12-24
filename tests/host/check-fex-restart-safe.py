#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""[fex-restart-safe] FEX's code emission restarts with its locals intact when env.MADEIRA_FEX_RESTART_SAFE = 1.

Reads build/fex-patches/0085-fex-restart-safe.patch (FEX itself is not changed in the repository). With a compiled
JIT.cpp.obj as the argument (arm64ec or aarch64, llvm-objdump on PATH) it also looks at the machine code: in the copy
behind the switch no stack slot written before SetJump may be written again later and then read after a restart.
"""
from pathlib import Path
import re, subprocess, sys

root = Path(__file__).resolve().parents[2]
patch = (root / 'build/fex-patches/0085-fex-restart-safe.patch').read_text()
added = '\n'.join(l[1:] for l in patch.split('\n') if l.startswith('+') and not l.startswith('+++'))
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)


check('the new entry is declared returns_twice', re.search(r'returns_twice\)\).*uint64_t SetJumpReturnsTwice\(JumpBuf& Buffer\);', added))
check('it is a plain branch to SetJump on ARM64 and x86',
      '__asm volatile("b %0" ::"S"(&SetJump));' in added and '__asm volatile("jmp %P0" ::"i"(&SetJump));' in added)
check('off unless MADEIRA_FEX_RESTART_SAFE is exactly 1',
      'getenv("MADEIRA_FEX_RESTART_SAFE")' in added and "Env && Env[0] == '1' && Env[1] == '\\0'" in added)
check('the two copies are chosen by the switch', re.search(
    r'return FexRestartSafeEnabled\(\) \? EmitJITCodeImpl<true>\(.*\) :\n\s*EmitJITCodeImpl<false>\(', added))
check('without the switch plain SetJump is used, as before', re.search(
    r'if constexpr \(RestartSafe\) \{\n\s*Restart = \S*SetJumpReturnsTwice\(ThreadState->RestartJump\);\n\s*\} else \{\n'
    r'\s*Restart = \S*::SetJump\(ThreadState->RestartJump\);\n\s*\}', added))
gen = (root / 'build/tools/gen-config-catalog.py').read_text()
check('the catalog has it, off', re.search(r"OVERLAY\['env.MADEIRA_FEX_RESTART_SAFE'\] = .*'default': '0'", gen))

if len(sys.argv) > 1:
    asm = subprocess.run(['llvm-objdump', '-dr', '--no-show-raw-insn', sys.argv[1]], capture_output=True, text=True, check=True).stdout
    seen = False
    for func in re.split(r'\n(?=[0-9a-f]+ <)', asm):
        if 'EmitJITCodeImplILb1E' not in func.split('\n', 1)[0]:
            continue
        lines = func.split('\n')
        call = next((i for i, l in enumerate(lines) if 'SetJumpReturnsTwice' in l), None)
        if call is None:
            continue
        seen = True
        # The saves of the caller's registers come before the frame is made; they are not locals.
        frame = next((i for i, l in enumerate(lines) if re.search(r'sub\tsp, sp', l)), 0)
        slots = {}
        for i, line in enumerate(lines):
            m = re.match(r'\s*[0-9a-f]+:\s+(ld|st)\S*\s+(.*?)\[sp(?:, #(0x[0-9a-f]+))?\]\s*$', line)
            if m and i > frame:
                regs = [r for r in re.split(r',\s*', m[2]) if r]
                width = 4 if regs[0][0] in 'ws' else 16 if regs[0][0] == 'q' else 8
                for n in range(len(regs)):
                    slots.setdefault(int(m[3] or '0', 16) + n * width, []).append((i, m[1]))
        bad = [hex(o) for o, u in slots.items()
               if any(i < call and k == 'st' for i, k in u) and any(i > call and k == 'st' for i, k in u)
               and any(i > call and k == 'ld' for i, k in u)]
        check('no stack slot is reused across a restart' + (': ' + ', '.join(bad) if bad else ''), not bad)
    check('the copy behind the switch is in the object', seen)
sys.exit(0 if ok else 1)
