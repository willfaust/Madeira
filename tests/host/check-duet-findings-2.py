#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The fixes from the second round of open reports (duet-findings-2): every switch is read where it acts, is in the settings
catalog with the right default, and the riskier ones are on only for their own games. Also runs two pieces of the code:
the OpenGL thread-pointer trampoline's branch and Far Cry 3's window limit. Exit 1 on any FAIL."""
from pathlib import Path
import re, sys

root = Path(__file__).resolve().parents[2]
bad = 0


def read(p):
    return (root / p).read_text(encoding='utf-8', errors='replace')


def check(ok, what):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + what)
    bad += not ok


catalog = read('build/tools/gen-config-catalog.py')
defaults = read('app/Madeira/TestDefaults.swift')
more = defaults[defaults.index('static let moreGames'):defaults.index('static let unrealMovies')]


def overlay_default(name):
    m = re.search(r"OVERLAY\['env\." + name + r"'\] = \{.*?'default': '(\d*)'", catalog)
    return m and m.group(1)


SWITCHES = {   # name: (file that reads it, default)
    'MADEIRA_BUS_SYSCALL_RET': ('build/ntdll-unix/signal_arm64_ios.c', '1'),
    'MADEIRA_SYSCALL_OUT_GUARD': ('wine/dlls/ntdll/signal_arm64ec.c', '0'),
    'MADEIRA_FEXLOCK_WALK_BOUND': ('FEX/FEXCore/include/FEXCore/Utils/WritePriorityMutex.h', '1'),
    'MADEIRA_X18_STORE_RECHECK': ('build/ntdll-unix/virtual_ios.c', '1'),
    'MADEIRA_GETCTX_X18': ('wine/dlls/ntdll/signal_arm64ec.c', '0'),
    'MADEIRA_ISOS_DOMAIN_MEMBER': ('wine/dlls/shcore/main.c', '0'),
    'MADEIRA_HEAP_TAIL_KEEP': ('wine/dlls/ntdll/heap.c', '0'),
    'MADEIRA_LATE_WINRT_CLASSES': ('wine/dlls/combase/roapi.c', '0'),
    'MADEIRA_STACK_LOW_ALIAS': ('build/ntdll-unix/virtual_ios.c', '0'),
    'MADEIRA_IMAGE_ABOVE_CEILING': ('build/ntdll-unix/virtual_ios.c', '1'),
    'MADEIRA_WOW_WINDOWS': ('build/ntdll-unix/virtual_ios.c', '16'),
    'MADEIRA_D3D12_BUNDLES': ('madeira-d3d12/src/pe/madeira_d3d12.c', '0'),
    'MADEIRA_FEX_KUSER_INLINE': ('FEX/FEXCore/Source/Interface/Core/OpcodeDispatcher.cpp', '0'),
    'MADEIRA_TRACKPAD_AUTO_LOOK': ('app/Madeira/HardwareInput.swift', '0'),
    'MADEIRA_REPORT_TRACE': ('wine/dlls/ntdll/heap.c', '0'),
}
for name, (path, default) in SWITCHES.items():
    check('"' + name + '"' in read(path) and overlay_default(name) == default, f'{name}: read in {path}, default {default}')
    if default == '0' and name != 'MADEIRA_ISOS_DOMAIN_MEMBER':
        check(re.search(r'\("' + name + r'", "1", "[^"]*(exe:|steam:)', more) is not None, f'{name}: on for its own games')
    else:
        check('("' + name + '"' not in more, f'{name}: no per-game row')
names = re.findall(r'^\s*\("(MADEIRA_\w+|FEX_\w+)", "', more, re.M)
check(len(names) == len(set(names)), 'one row per switch in moreGames (the first row of a name wins)')

virt = read('build/ntdll-unix/virtual_ios.c')
word = 0xB4000000 | ((-4 & 0x7FFFF) << 5) | 18
check('0xB4000000 | ((-4 & 0x7FFFF) << 5) | 18' in virt, 'the trampoline ends with that branch')
offset = (word >> 5) & 0x7FFFF
offset -= (offset >> 18) << 19
check(word & 31 == 18 and offset * 4 == -16, 'it is "cbz x18, -16": back to the first of the four instructions')
role = virt[virt.index('static int ios_insn_x18_role('):]
role = role[:role.index('\n}\n')]
forms = re.findall(r'== (0x[0-9A-F]{8})\b[^;]*return X18_ROLE_RT;', role)
check(sorted(forms) == ['0xA9000000', '0xF8000000', '0xF9000000'],
      'only STR, STUR and STP without write-back are stored twice')
check('#define IOS_WOW_MAX_PLACEHOLDERS 8' in virt and 'want = IOS_WOW_MAX_PLACEHOLDERS;' in virt,
      'windows held in advance stay at 8')
patches = root / 'build/fex-patches'
for name in ('0095-getctx-x18', '0096-smc-plain-store', '0097-kuser-inline'):
    added = [l[1:] for l in (patches / (name + '.patch')).read_text().split('\n') if l.startswith('+') and not l.startswith('+++')]
    target = re.search(r'^\+\+\+ b/(\S+)', (patches / (name + '.patch')).read_text(), re.M).group(1)
    have = read('FEX/' + target)
    check(added and added[1] in have, f'{name}: in the FEX tree')
sys.exit(1 if bad else 0)
