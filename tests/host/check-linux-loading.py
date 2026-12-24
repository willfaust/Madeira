#!/usr/bin/env python3
"""Compile the production marker parser and replay split, reordered and redacted logs."""
from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[2]
main = r'''
import Foundation
var progress = LinuxLaunchProgress()
assert(progress.observed.isEmpty)
progress.mark(.runtime); progress.mark(.prefix)
let lines = [
    "[obelisk-hello] arène JIT RX 0x148000000, 768 Mio ; LKD_SWAP_MB=8192\n",
    "[linux-game] stage=game\n",
    "EasyAntiCheat launcher observed\n",
    "[wsd-ios] client 42 : fenêtre 1 1280x720\n",
    "neptune: guest swapchain: created 1280x720\n"
]
// Split every log into individual bytes, including the UTF-8 accent.
for line in lines { for byte in line.utf8 { _ = progress.consume(Data([byte])) } }
assert(progress.observed == [.runtime,.prefix,.arena,.program,.antiCheat,.window,.renderer])
assert(progress.current == .renderer)
progress.consumeLine("[linux-game] stage=game")
assert(progress.current == .renderer && progress.observed.count == 7)
assert(!progress.observed.contains(.frames)) // Time/logs alone cannot confirm an image.
assert(!progress.confirmRenderedFrames(0)) // EAC and renderer creation still wait.
assert(progress.current == .renderer)
assert(progress.confirmRenderedFrames(1)); assert(progress.current == .frames)
assert(!progress.confirmRenderedFrames(10)) // Completion is published once.
var launcher = LinuxLaunchProgress()
launcher.consumeLine("[wsd-ios] client 42 : fenêtre 1 800x450 Rocket League")
assert(launcher.current == .window && !launcher.observed.contains(.frames))
assert(!launcher.confirmRenderedFrames(0))
assert(launcher.confirmRenderedFrames(1)) // Native confirmation also works without a log marker.
assert(launcher.observed == [.window,.renderer,.frames])
var privateLog = LinuxLaunchProgress()
let privateLine = "AUTH_" + "PASSWORD=synthetic neptune: guest swapchain: created\n"
assert(!privateLog.consume(Data(privateLine.utf8)))
assert(privateLog.observed.isEmpty)
var oversized = LinuxLaunchProgress()
oversized.consume(Data(repeating: 65, count: 70000))
oversized.consume(Data("neptune: guest swapchain: created\n".utf8))
assert(oversized.observed.isEmpty)
oversized.consume(Data("[linux-game] stage=game\n".utf8))
assert(oversized.current == .program)
assert(!oversized.consumeLine("arène JIT épuisée (768 Mio)"))
print("PASS: observed markers, UTF-8/chunk boundaries, no fake frames, no regression, private/oversized lines")
'''
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp)
    (path / 'main.swift').write_text(main)
    subprocess.run(['xcrun','swiftc',str(root/'app/Madeira/LinuxLaunchProgress.swift'),str(path/'main.swift'),'-o',str(path/'test')],check=True)
    subprocess.run([str(path/'test')],check=True)
