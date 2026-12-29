#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Copyright 2026 thebcd69 (BCD): the frame harness, the pacing table and the Swift checks. Modified for Madeira in December 2026.
# BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
"""Lossless Scaling frame generation (lossless-scaling): the passes in DXMT's Direct3D 11 swap chain, the bridge for Direct3D 12, the
frame-rate limit and the app side. No file of Lossless Scaling is used or needed; no Metal device, no Wine, no iPhone.

1. DXMT, the patch (0113) and the tree when it is patched: where the pieces are, and that nothing runs without the app's variable.
2. The frame-rate limit's mapping, and the Direct3D 12 side with stand-ins for Metal, both run on the host (needs a C compiler).
3. Both sides of the bridge agree on the frame structure.
4. With MINGW=<llvm-mingw>/bin: the changed DXMT files and madeira_d3d12.c compile for Windows.
5. The app: launch, end, one frame generator at a time, Steam only, the rows; and LosslessScaling.swift run on the host (needs swiftc;
   --require-swift makes its absence a failure).
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app, here, dx = root / 'app/Madeira', root / 'tests/host/lossless-scaling', root / 'dxmt/src'
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok
    return ok


def read(p):
    return p.read_text(encoding='utf-8')


def order(text, *parts):
    at = 0
    for p in parts:
        at = text.find(p, at)
        if at < 0:
            print('  not found in order: ' + p[:100])
            return False
        at += len(p)
    return True


# ---- 1. DXMT
patch = read(root / 'build/dxmt-patches/0113-dxmt-lossless-scaling.patch')
added = '\n'.join(l[1:] for l in patch.splitlines() if l.startswith('+') and not l.startswith('+++'))
for f in ('d3d11/d3d11_lsfg.hpp', 'd3d11/d3d11_lsfg_bridge.cpp', 'd3d11/d3d11_swapchain.cpp', 'd3d11/d3d11_fence.cpp', 'd3d11/d3d11_fence.hpp',
          'd3d11/d3d11.def', 'd3d11/meson.build', 'winemetal/unix/winemetal_unix.c'):
    check(f'+++ b/src/{f}\n' in patch, f'the patch has {f}')
check('| `0113-dxmt-lossless-scaling.patch` |' in read(root / 'build/dxmt-patches/README.md'), 'the patch list has it')
check('The Porthole authors' in added and 'Copyright (c) 2025 lsfg-vk' in added and 'Permission is hereby granted' in added, 'the notices of Porthole and lsfg-vk (MIT) are in the source')
check('if (!ctl.available || !lsfg::processAllowed()' in added and 'available = envOn_ || !ctlPath.empty();' in added, "nothing runs without the app's variable")
ids = lambda name: re.findall(r'\d+', re.search(name + r'\{([^;]*)\};', added).group(1))
wanted = set(ids('kQuality')) | set(ids('kPerformance'))
check(wanted == {str(i) for i in range(255, 303)}, 'the engine asks for the 48 shaders 255 to 302')
check("'d3d11_lsfg_bridge.cpp'," in added and all(f'    {n}\n' in added + '\n' for n in ('DXMTLsfgBegin', 'DXMTLsfgRun', 'DXMTLsfgAbort')), 'the bridge is built and exported')
patched = (dx / 'd3d11/d3d11_lsfg.hpp').exists()
wm = read(dx / 'winemetal/unix/winemetal_unix.c') if patched else added
if patched:
    sc = read(dx / 'd3d11/d3d11_swapchain.cpp')
    base = sc[sc.index('PresentFlags & DXGI_PRESENT_TEST'):]
    check(order(base, 'return hr;', 'LsfgBeforePresent(lsfg_frames);', 'std::unique_lock<d3d11_device_mutex> lock(device_->mutex);', 'lsfg_state.emplace(presenter->synchronizeLayerProperties());',
                'device_context_->Commit();', 'chunk->signal_frame_latency_fence_ = cmd_queue.CurrentFrameSeq();'), 'the made frames go out before the game\'s own, each from a commit of its own')
    check(sc.count('state = lsfg_state ? std::move(*lsfg_state) : presenter->synchronizeLayerProperties()') == 2, 'a frame without made ones takes its present state where it always did')
    check('lsfg_.reset();' in sc[sc.index('backbuffer_->AddRefPrivate();'):][:400], 'a new back buffer builds the passes again')
    present = wm[wm.index('\n_MTLCommandBuffer_presentDrawable(void *obj) {'):].split('\nstatic NTSTATUS', 1)[0]
    check(present.count('int mode = madeira_lsfg_present_mode(g_madeira_vsync_mode,') == 1, "the present call takes the game's own mode through one function")
else:
    print('SKIP: dxmt/ is not patched, its order of calls is not checked')

# ---- 2, 3 and 4
d12 = read(root / 'madeira-d3d12/src/pe/madeira_d3d12.c')
a = d12.index('/* madeira-bcd: Lossless Scaling frame generation for Direct3D 12 games')
block = d12[a:d12.index('static ULONG STDMETHODCALLTYPE swap_Release(IDXGISwapChain4 *T) {')]
check(order(d12, 'mad_present_run(struct mad_swapchain *s, UINT idx)', 'mad_swap_apply_layer(s);', 'mad_lsfg_before(s, src, &lf);', 'drawable = MetalLayer_nextDrawable(s->layer);'), "Direct3D 12: the made frames go out before the game's own drawable is taken")
check('if (g_lsfg.sc == (const void *)s) g_lsfg.sc = NULL;' in d12[d12.index(block) + len(block):][:2500], 'Direct3D 12: a released swap chain is given up')
with tempfile.TemporaryDirectory(prefix='madeira-lsfg-') as directory:
    t = Path(directory)
    (t / 'bridge.inc').write_text(block, encoding='utf-8')
    (t / 'pacing.inc').write_text(wm[wm.index('/* lsfgp-pure-begin'):wm.index('/* lsfgp-pure-end */')], encoding='utf-8')
    fields = ['size', 'width', 'height', 'dxgi_format', 'input_texture', 'input_event', 'input_value', 'count', 'reserved', 'out_texture', 'out_event', 'out_value', 'done_event', 'done_value']
    dump = lambda ty: 'int main(void) {\n' + ''.join(f'  printf("{f} %zu %zu\\n", offsetof({ty}, {f}), sizeof((({ty} *)0)->{f}));\n' for f in fields) + f'  printf("total %zu\\n", sizeof({ty}));\n  return 0;\n}}\n'
    one = lambda text, start: text[text.index(start):text.index('};', text.index(start)) + 2] + '\n'
    inc = '#include <stdio.h>\n#include <stddef.h>\n#include <stdint.h>\n'
    (t / 'a.c').write_text(inc + 'typedef uint32_t UINT; typedef uint64_t UINT64;\n' + one(block, 'struct lsfg_bridge_frame {') + dump('struct lsfg_bridge_frame'))
    (t / 'b.c').write_text(inc + one(added, 'struct DXMTLsfgFrame {') + dump('struct DXMTLsfgFrame'))
    cc = next(filter(None, map(shutil.which, ('clang', 'gcc', 'cc'))), None)
    if not cc:
        print('SKIP: no C compiler')
    else:
        build = lambda source, out: subprocess.run([cc, '-std=gnu11', '-O1', '-w', f'-I{t}', str(source), '-o', str(t / out)]).returncode == 0
        if check(build(here / 'pacing_test.c', 'p'), 'the frame-rate limit: compiles'):
            check(subprocess.run([str(t / 'p')]).returncode == 0, 'the frame-rate limit counts every frame shown')
        if check(build(here / 'd3d12_harness.c', 'h'), 'Direct3D 12: compiles with stand-ins for Metal'):
            for phase, what in enumerate(('without the variable', 'without the bridge', 'at work')):
                check(subprocess.run([str(t / 'h'), str(phase)]).returncode == 0, 'Direct3D 12: ' + what)
        if check(build(t / 'a.c', 'a') and build(t / 'b.c', 'b'), "the bridge's structure: compiles"):
            out = [subprocess.run([str(t / n)], capture_output=True, text=True).stdout for n in 'ab']
            check(out[0] == out[1] and 'total' in out[0], "the bridge's structure is the same on both sides")
    mingw = Path(os.environ.get('MINGW') or '/nonexistent')
    if not (mingw / 'arm64ec-w64-mingw32-clang++').exists() or not patched:
        print('SKIP: no MINGW, or dxmt/ is not patched: the Windows compile')
    else:
        (t / 'version.h').write_text('#define DXMT_VERSION "check"\n')
        jobs = []
        for arch in ('arm64ec', 'aarch64', 'i686'):
            for f in ('d3d11_swapchain', 'd3d11_lsfg_bridge', 'd3d11_fence'):
                jobs.append((f'{f}.cpp for {arch}', [str(mingw / f'{arch}-w64-mingw32-clang++'), '-std=c++20', '-w', '-fblocks', '-DNOMINMAX', '-D_WIN32_WINNT=0xa00', '-DDXMT_IOS=1', '-DDXMT_PAGE_SIZE=4096',
                             *(f'-I{dx / d}' for d in ('d3d11', 'dxgi', 'dxmt', 'airconv', 'winemetal', 'util')), f'-I{root}/dxmt/include', f'-I{root}/dxmt/libs', f'-I{t}', '-fsyntax-only', str(dx / f'd3d11/{f}.cpp')]))
        jobs.append(('madeira_d3d12.c for arm64ec', [str(mingw / 'arm64ec-w64-mingw32-clang'), '-w', f'-I{root}/madeira-d3d12/src/pe', f'-I{root}/madeira-d3d12/src', f'-I{dx}/winemetal', '-fsyntax-only', str(root / 'madeira-d3d12/src/pe/madeira_d3d12.c')]))
        for name, cmd in jobs:
            check(subprocess.run(cmd).returncode == 0, 'compiles: ' + name)

# ---- 5. the app
pure, live, lib, steam = (read(app / n) for n in ('LosslessScaling.swift', 'LosslessScalingLive.swift', 'Library.swift', 'SteamOwnedLibrary.swift'))
project = read(root / 'app/Madeira.xcodeproj/project.pbxproj')
for name in ('LosslessScaling.swift', 'LosslessScalingLive.swift'):
    check(sum(f'/* {name} ' in line for line in project.splitlines()) == 4, f'{name} is in the app target')
launch = live[live.index('    static func atLaunch('):live.index('    /// Session menu, main thread: at once.')]
check(order(launch, 'removeSessionFiles()', 'unsetenv("MADEIRA_LSFG_CTL")', 'unsetenv("MADEIRA_LSFG_SHADERS")', 'else { return }', 'prepareForGame()', 'return\n', 'setenv("MADEIRA_LSFG_CTL"', 'madeira_fgl_set(0)'),
      "a start without the game's line exports nothing; with it, only when the purchase check is valid")
check(order(lib, 'MadeiraConfig.applyGame(gameConfigText)', 'LosslessScaling.atLaunch(gameLines, linux: runsOnWineLinux)', 'VideoFrames.atLaunch(gameLines)') and 'LosslessScaling.live ?' in read(app / 'VideoFrames.swift'), 'the launch: its own lines first, and Smooth motion stays off beside it')
check('        LosslessScaling.ended()\n' in lib and 'removeSessionFiles()' in live[live.index('    static func ended() {'):][:500], 'the shaders do not stay after the session')
check(lib.count('entry.losslessScaling = LosslessScaling.kept(nil)') == 3 and 'if $0 != nil { entry.frameGeneration = nil; entry.videoFrames = VideoFrames.kept(0) }' in lib, 'never two frame generators')
check(live.count('MadeiraConfig.flag("MADEIRA_LOSSLESS")') == 1 and lib.count('if LosslessScaling.enabled && ') == 1 and 'if LosslessScaling.enabled { LosslessSettingsSection() }' in read(app / 'SettingsPages.swift'), 'off line')
check('await refreshPlaytime()\n            LosslessSetupModel.shared.renewIfDue()\n' in steam, 'the weekly check runs by itself after the Steam library was read')
check('if LosslessScaling.running { return panelMaxFPS }' in read(app / 'FPSOverlay.swift'), 'the panel has room for the frames')
header = read(app / 'Madeira-Bridging-Header.h')
check('void madeira_lsfg_set_shown(int' in header and 'int madeira_fgl_set(int on);' in header, 'Swift sees the engine')
check(order(live, 'private func verify() async', 'licenceNow(appID: UInt32(LosslessLicence.appID))', 'LosslessLicence.issue(', 'private func download() async', 'guard await verify()', 'downloadForApp(appID: UInt32(LosslessLicence.appID)')
      and not re.search(r'UIDocumentPicker|fileImporter|URLSession|https?://(?!github\.com)', live + pure), 'the file comes from Steam, after the check of the purchase, and from nowhere else')
check(sorted(re.findall(r'(\w+(?:\.text\(hz: hz\))?)\.write\(to: ([\w.]+)', live)) == [('box', 'shaderFileURL'), ('control.text(hz: hz)', 'controlFileURL'), ('data', 'receiptURL'), ('sealed', 'LosslessFiles.sealedURL')],
      'what is written: the shaders for the session, the control file, the receipt and the sealed DLL')
check('return try await fetcher.ownedAppIDs().contains(appID)' in steam and 'guard active == nil, !ownDownload, !inSession, !queue.isEmpty else { return }' in steam, 'Steam: the licence is asked for now, and one download at a time')
shown = re.findall(r'"([^"\n]*)"', '\n'.join(l for l in (pure + live).splitlines() if not l.lstrip().startswith('//')))
check(not any('bcd' in s.lower() for s in shown), 'no text or log line names where the code came from')
check((root / 'LICENSES/MIT-lsfg-vk.txt').exists() and (app / 'legal/LICENSES/MIT-lsfg-vk.txt').exists() and all('LICENSES/MIT-lsfg-vk.txt' in read(p) for p in (root / 'THIRD-PARTY-NOTICES.md', app / 'legal/THIRD-PARTY-NOTICES.md')), 'the licence texts are in the repository and in the app')
catalog = read(app / 'ConfigCatalog.generated.swift')
check(all(f'ConfigOption(key: "{k}"' in catalog for k in ('lossless-scaling', 'lossless-flow', 'lossless-quality', 'env.MADEIRA_LOSSLESS')), 'All settings knows the lines')
swiftc = shutil.which('swiftc')
if not swiftc:
    check('--require-swift' not in sys.argv, 'SKIP: no swiftc for the Swift half')
else:
    with tempfile.TemporaryDirectory(prefix='madeira-ls-') as directory:
        t = Path(directory)
        text = pure
        extra = []
        if sys.platform != 'darwin':
            text = text.replace('import CryptoKit\n', '')
            extra = [str(here / 'crypto_stand_in.swift')]
        (t / 'LosslessScaling.swift').write_text(text, encoding='utf-8')
        built = subprocess.run([swiftc, '-swift-version', '5', '-o', str(t / 'run'), str(here / 'main.swift'), str(t / 'LosslessScaling.swift'), *extra], capture_output=True, text=True)
        if check(built.returncode == 0, 'LosslessScaling.swift compiles on the host'):
            out = subprocess.run([str(t / 'run')], capture_output=True, text=True)
            print('\n'.join(l for l in out.stdout.splitlines() if l.startswith('FAIL')))
            check(out.returncode == 0 and 'ALL PASS' in out.stdout, f"the receipt, the sealed file, the shader reader, the control file and the words: {out.stdout.count('PASS: ')} checks")
        else:
            print(built.stderr[-3000:])

print('FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
