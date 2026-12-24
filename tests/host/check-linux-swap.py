#!/usr/bin/env python3
"""Exercise the actual swap selection, sparse-file allowance and isolated preferences."""
from pathlib import Path
import subprocess
import tempfile
root=Path(__file__).resolve().parents[2]
main=r'''
import Foundation
let unit: Int64 = 1_073_741_824
assert(LinuxSwapPolicy.choices == [0,1,2,4,6,8])
for size in LinuxSwapPolicy.choices {
    let policy = LinuxSwapPolicy(size)
    assert(policy.mebibytes == size * 1024)
    if size == 0 {
        assert(policy.requiredFreeBytes == 0 && policy.refusal(available: nil) == nil)
    } else {
        assert(policy.requiredFreeBytes == Int64(size+4)*unit)
        assert(policy.refusal(available: policy.requiredFreeBytes) == nil)
        assert(policy.refusal(available: policy.requiredFreeBytes-1) != nil)
        assert(policy.refusal(available: nil) != nil)
    }
}
assert(LinuxSwapPolicy(8).requiredFreeBytes == 12*unit)
assert(LinuxSwapPolicy(-1).gibibytes == 8 && LinuxSwapPolicy(999).gibibytes == 8)
let suite = "madeira-swap-test-" + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
assert(LinuxSwapSettings.selected(in: defaults).gibibytes == 8)
defaults.set(0, forKey: LinuxSwapSettings.key)
assert(LinuxSwapSettings.selected(in: defaults).mebibytes == 0)
defaults.set(6, forKey: LinuxSwapSettings.key)
assert(LinuxSwapSettings.selected(in: defaults).mebibytes == 6144)
assert(LinuxSwapSettings.freeBytes(at: FileManager.default.temporaryDirectory) != nil)
print("PASS: all swap sizes, Off/default, free-space boundary/unknown, invalid settings and preference persistence")
'''
with tempfile.TemporaryDirectory() as tmp:
    path=Path(tmp);(path/'main.swift').write_text(main)
    subprocess.run(['xcrun','swiftc',str(root/'app/Madeira/LinuxSwap.swift'),str(path/'main.swift'),'-o',str(path/'test')],check=True)
    subprocess.run([str(path/'test')],check=True)
