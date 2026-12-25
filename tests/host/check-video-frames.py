#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Smooth motion (video-frames): app/Madeira/VideoFrames.* and the hooks in DXMT's present path.

1. Where the pieces are: project, launch, session end, both menus, the hooks (dxmt/ when it is patched, and
   build/dxmt-patches/0057-dxmt-video-frames.patch).
2. The plain C rules (how many pictures, when they are shown, formats), and the color conversion shaders compiled as C++
   over tests/host/screen-effects/metal_shim.h.
3. What a `video-frames` line means (needs swiftc; --require-swift makes its absence a failure).
Apple's model itself runs only on a device with iOS 26.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
from targets import main_project

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
here = root / 'tests/host/video-frames'
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def read(p):
    return p.read_text(encoding='utf-8')


engine, header, swift, lib = (read(app / n) for n in ('VideoFrames.m', 'VideoFrames.h', 'VideoFrames.swift', 'Library.swift'))
project = main_project(read(root / 'app/Madeira.xcodeproj/project.pbxproj'))
for name in ('VideoFrames.swift', 'VideoFrames.m'):
    check(sum(f'/* {name} ' in line for line in project.splitlines()) == 4, f'{name} is in the app target')
check(all(f'{n}.framework in Frameworks' in project for n in ('VideoToolbox', 'CoreMedia', 'CoreVideo', 'IOSurface')), 'the frameworks are linked')
check('#include "VideoFrames.h"' in read(app / 'Madeira-Bridging-Header.h'), 'Swift sees the engine')
check(lib.index('MadeiraConfig.applyGame(gameConfigText)') < lib.index('VideoFrames.atLaunch(gameLines)'), "the launch reads the game's own lines first")
check('VideoFrames.ended()' in lib, "one game's setting never reaches the next")
check(lib.count('        videoFramesSection\n') == 2 and 'VideoFramesRows(pictures: entry.frameGeneration == true ? entry.videoFrames ?? 0 : VideoFrames.shown(entry.videoFrames))' in lib, 'Game details and both Session menus have the row')
check(lib.count('entry.videoFrames = nil }') == 2 and 'if $0 > 0 { entry.frameGeneration = nil }' in lib and 'MADEIRA_FRAMEGEN' in swift, 'never two frame generators')
check('MadeiraConfig.flag("MADEIRA_VIDEO_FRAMES")' in swift, 'off line')
check('if VideoFrames.running > 0 { return panelMaxFPS }' in read(app / 'FPSOverlay.swift'), 'the panel has room for the pictures')
check(engine.count('@available(iOS 26.0, *)') == 4 and all(engine.rfind('@available(iOS 26.0, *)', 0, m.start()) > engine.rfind('\n}\n', 0, m.start())
      for m in re.finditer(r'\bVT(?:LowLatency|FrameProcessor)\w*', engine) if not engine[engine.rfind('\n', 0, m.start()):m.start()].count('/*')), 'iOS 26 names only behind the iOS 26 check')
shown = re.findall(r'"([^"\n]*)"', '\n'.join(l for l in (engine + swift).splitlines() if not l.lstrip().startswith('//')))
check(not any('bcd' in s.lower() for s in shown), 'no text or log line names where the code came from')

patch = read(root / 'build/dxmt-patches/0057-dxmt-video-frames.patch')
for name in ('next', 'present', 'committed'):
    check(re.search(rf'madeira_vframes_{name}\([^)]*\) __attribute__\(\(weak\)\)', patch) is not None and f'madeira_vframes_{name}(' in header, f'hook: madeira_vframes_{name}')
source = root / 'dxmt/src/winemetal/unix/winemetal_unix.c'
if source.exists() and 'madeira_vframes_next' in read(source):
    s = read(source)
    part = lambda name: s[s.index(f'\n{name}(void *obj) {{'):].split('\nstatic NTSTATUS', 1)[0]
    p = part('_MTLCommandBuffer_presentDrawable')
    check(p.index('madeira_vframes_present(') < p.index('madeira_fg_present(') and p.index('madeira_vframes_present(') < p.index('madeira_screen_fx('), 'a stand-in never reaches frame generation, the effects or a real present')
    p = part('_MTLCommandBuffer_presentDrawableAfterMinimumDuration')
    check(p.index('madeira_vframes_present(') < p.index('presentDrawable:'), 'nor the present after a minimum time')
    p = part('_MetalLayer_nextDrawable')
    check(p.index('g_madeira_vsync_mode == 2)') < p.index('madeira_vframes_next(') < p.index(' nextDrawable];'), 'RAW mode skips first, then the stand-in, then the real drawable')
    p = part('_MTLCommandBuffer_commit')
    check(p.index('handle commit];') < p.index('madeira_vframes_committed('), 'the worker hears of a frame after its commit')

with tempfile.TemporaryDirectory(prefix='madeira-vf-') as directory:
    t = Path(directory)
    (t / 'pure.inc').write_text(engine[engine.index('/* vf-pure-begin'):engine.index('/* vf-pure-end */')], encoding='utf-8')
    a = engine.index('kVideoFramesShader = @')
    text = '\n'.join(re.findall(r'(?m)^"(.*)\\n";?$', engine[a:engine.index('"}\\n";', a) + 6]))
    text = re.sub(r'\[\[.*?\]\]', '', text).replace('#include <metal_stdlib>', '').replace('using namespace metal;', '')
    text = re.sub(r'constexpr sampler vf_s\(.*?\);', 'sampler vf_s{};', text).replace('tc.sample(vf_s, in.uv).rg', 'rg(tc.sample(vf_s, in.uv))')
    (t / 'shader.inc').write_text(text, encoding='utf-8')
    for tool, std, name, label in ((('clang', 'gcc'), '-std=c11', 'rules_test.c', 'the rules'), (('clang++', 'g++'), '-std=c++17', 'color_test.cpp', 'the color conversion')):
        compiler = next(filter(None, map(shutil.which, tool)), None)
        if not compiler:
            print(f'SKIP: no compiler for {label}')
            continue
        built = subprocess.run([compiler, std, '-O1', '-w', f'-I{t}', f'-I{here}', str(here / name), '-o', str(t / 'run'), '-lm']).returncode == 0
        check(built, f'{label}: compiles')
        if built:
            check(subprocess.run([str(t / 'run')]).returncode == 0, label)
    swiftc = shutil.which('swiftc')
    if not swiftc:
        print('SKIP: Swift compiler unavailable')
        failures += '--require-swift' in sys.argv
    else:
        body = swift[swift.index('    static func pictures('):swift.index('    /// The app-wide switch')]
        (t / 'main.swift').write_text('import Foundation\nenum V {\n' + body + '}\nlet got = [nil, "", "0", "1", " 3 ", "2", "4", "-1", "on"].map(V.pictures)\n'
                                      'print(got == [0, 0, 0, 1, 3, 1, 0, 0, 0] ? "PASS: what a line means" : "FAIL: what a line means \\(got)")\n'
                                      'exit(got == [0, 0, 0, 1, 3, 1, 0, 0, 0] ? 0 : 1)\n', encoding='utf-8')
        check(subprocess.run([swiftc, '-swift-version', '5', str(t / 'main.swift'), '-o', str(t / 'line')]).returncode == 0 and subprocess.run([str(t / 'line')]).returncode == 0, 'the video-frames line')
print(f'{failures} failure(s)')
sys.exit(bool(failures))
