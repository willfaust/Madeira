#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Screen effects (screen-fx): app/Madeira/ScreenEffects*.swift, ScreenEffectsEngine.m and the present hook.

1. Where the pieces are: project, launch, session end, both menus, the hook in DXMT's present path (dxmt/ when it is
   patched, and build/dxmt-patches/0056-dxmt-screen-fx.patch).
2. The shader's own text, compiled as C++ over tests/host/screen-effects/metal_shim.h and run on a small picture
   (needs clang++ or g++). --pictures DIR writes what each effect draws.
3. The screen-fx line and the .cube reader (needs swiftc; --require-swift makes its absence a failure).
"""
from pathlib import Path
import argparse, re, shutil, subprocess, sys, tempfile
from targets import main_project

args = argparse.ArgumentParser()
args.add_argument('--require-swift', action='store_true')
args.add_argument('--pictures')
args = args.parse_args()
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
here = root / 'tests/host/screen-effects'
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def read(p):
    return p.read_text(encoding='utf-8')


engine, core, ui, lib = (read(app / n) for n in ('ScreenEffectsEngine.m', 'ScreenEffects.swift', 'ScreenEffectsUI.swift', 'Library.swift'))
project = main_project(read(root / 'app/Madeira.xcodeproj/project.pbxproj'))
for name in ('ScreenEffects.swift', 'ScreenEffectsUI.swift', 'ScreenEffectsEngine.m'):
    check(sum(name in line for line in project.splitlines()) == 4, f'{name} is in the app target')
check('#include "ScreenEffectsEngine.h"' in read(app / 'Madeira-Bridging-Header.h'), 'Swift sees the engine')
check(lib.index('MadeiraConfig.applyGame(gameConfigText)') < lib.index('ScreenEffects.atLaunch(gameLines)'), "the launch reads the game's own lines first")
check('ScreenEffects.ended()' in lib, "one game's effects never reach the next")
check(lib.count('screenEffectsSection\n') == 2 and 'ScreenEffectsRows(text: entry.screenEffects)' in lib, 'Game details and both Session menus have the rows')
check('MADEIRA_SCREEN_FX' in ui and 'static var enabled: Bool { MadeiraConfig.flag("MADEIRA_SCREEN_FX") }' in ui, 'off line')
shown = re.findall(r'"([^"\n]*)"', '\n'.join(l for l in (core + ui + engine).splitlines() if not l.lstrip().startswith('//')))
check(not any('bcd' in s.lower() for s in shown), 'no text or log line names where the code came from')

patch = read(root / 'build/dxmt-patches/0056-dxmt-screen-fx.patch')
hooks = {'the plain present': 'madeira_screen_fx((id)params->handle, (id)params->arg);', 'the present after a minimum time': 'madeira_screen_fx((id)params->handle, (id)params->arg0);',
         'frame generation, both pictures': 'madeira_screen_fx(cb, extra); madeira_screen_fx(cb, drawable);', 'readable drawables': 'madeira_sfx_wanted && madeira_sfx_wanted()'}
for what, line in hooks.items():
    check(line in patch, f'hook: {what}')
source = root / 'dxmt/src/winemetal/unix/winemetal_unix.c'
if source.exists() and 'madeira_screen_fx' in read(source):
    s = read(source)
    present = s[s.index('_MTLCommandBuffer_presentDrawable(void *obj) {'):]
    check(present.index('madeira_fg_present(') < present.index('madeira_screen_fx(') < present.index('presentDrawable:'), 'the effects come after frame generation declined and before any present')
    fg = s[s.index('static int madeira_fg_present_inner0('):]
    check(fg.index('copyFromTexture:src toTexture:g_fg.hist') < fg.index('madeira_screen_fx(cb, extra)') < fg.index('[cb presentDrawable:extra]'), 'frame generation keeps clean pictures')

with tempfile.TemporaryDirectory(prefix='madeira-sfx-') as directory:
    t = Path(directory)
    a = engine.index('kScreenEffectsShader = @')
    text = '\n'.join(re.findall(r'(?m)^"(.*)\\n";?$', engine[a:engine.index('"}\\n";', a) + 6]))
    text = re.sub(r'\[\[.*?\]\]', '', text).replace('#include <metal_stdlib>', '').replace('using namespace metal;', '')
    text = re.sub(r'constexpr sampler s\(.*?\);', 'sampler s{};', text)
    fields = lambda s: re.findall(r'\w+', re.sub(r'\bfloat\b', '', s))
    check(fields(engine[engine.index('typedef struct {') + 16:engine.index('} SfxUniforms;')]) == fields(text[text.index('struct SfxUniforms {') + 20:text.index('};')]),
          'the engine and the shader agree on the order of the values')
    (t / 'shader.inc').write_text(text, encoding='utf-8')
    cxx = shutil.which('clang++') or shutil.which('g++')
    if not cxx:
        print('SKIP: no C++ compiler: the shader was not run')
    else:
        built = subprocess.run([cxx, '-std=c++17', '-O2', '-w', f'-I{t}', f'-I{here}', str(here / 'shader_test.cpp'), '-o', str(t / 'shader')]).returncode == 0
        check(built, 'the shader text compiles')
        if built:
            if args.pictures:
                Path(args.pictures).mkdir(parents=True, exist_ok=True)
            check(subprocess.run([str(t / 'shader')] + ([args.pictures] if args.pictures else [])).returncode == 0, 'every effect draws what it says')
    swiftc = shutil.which('swiftc')
    if not swiftc:
        print('SKIP: Swift compiler unavailable')
        failures += args.require_swift
    else:
        built = subprocess.run([swiftc, '-swift-version', '5', '-O', str(app / 'ScreenEffects.swift'), str(here / 'main.swift'), '-o', str(t / 'line')]).returncode == 0
        check(built, 'ScreenEffects.swift compiles on its own')
        if built:
            check(subprocess.run([str(t / 'line')]).returncode == 0, 'the screen-fx line and the .cube reader')
print(f'{failures} failure(s)')
sys.exit(bool(failures))
