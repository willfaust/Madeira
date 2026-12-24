#!/usr/bin/env python3
"""short-map-slot-arena: the arena size rule, and where the fallback step sits."""
import re, subprocess, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
fn = re.search(r'static unsigned long long ios_short_map_arena_size\(.*?\n}\n', src, re.S).group(0)
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 'slot_arena_size.inc').write_text(fn)
    subprocess.run(['cc', '-Wall', '-Werror', '-I', d, str(root / 'tests/host/check-short-map-slot-arena.c'), '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True)
plan = re.search(r'plan\[\] = \{(.*?)\n    \};', src, re.S).group(1)
steps = re.findall(r'"([^"]+)"\s*\},', re.sub(r'/\*.*?\*/', '', plan, flags=re.S))
assert steps[-2:] == ['2GB anywhere low', 'beside the held 32-bit slot'], steps
body = src[src.index('if (!size)   /* short-map-slot-arena */'):]
assert body.index('!hold') < body.index('mach_vm_map(')
print('PASS: short-map-slot-arena is the last step and only with the slot held')
