#!/usr/bin/env python3
"""short-map-room: the decision (cut out of StikJITHelper.swift and run), and the arena it leaves (the rule in virtual_ios.c)."""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
swift = (root / 'app/Madeira/StikJITHelper.swift').read_text()
view = (root / 'app/Madeira/ContentView.swift').read_text()
c = (root / 'build/ntdll-unix/virtual_ios.c').read_text()

# 1. The arena beside the held slot, with the size rule Wine really uses. The largest hole in 40 player logs with an
#    896 MB pool (892 made) was 1149 to 1167 MB; it grows by what the pool gives up.
pool = int(re.search(r'static let shortMapPoolMB = (\d+)', swift).group(1))
fn = re.search(r'static unsigned long long ios_short_map_arena_size\(.*?\n}\n', c, re.S).group(0)
with tempfile.TemporaryDirectory() as d:
    src = Path(d) / 't.c'
    src.write_text('#include <stdio.h>\n#include <stdlib.h>\n' + fn + 'int main(int n,char**v){for(int i=1;i<n;i++)'
                   'printf("%llu\\n",ios_short_map_arena_size((unsigned long long)atoi(v[i])<<20)>>20);}')
    subprocess.run(['cc', '-Wall', '-Werror', str(src), '-o', d + '/t'], check=True)
    holes = [1149, 1167, 1149 + 892 - pool, 1167 + 892 - pool]
    got = [int(x) for x in subprocess.run([d + '/t', *map(str, holes)], check=True, capture_output=True, text=True).stdout.split()]
assert got[:2] == [640, 704], got      # what the logs say
assert min(got[2:]) >= 1152, got
print(f'PASS: arena {got[0]} to {got[1]} MB with an 896 MB pool, {got[2]} to {got[3]} MB with {pool}')

# 2. The call happens before the pool is asked for.
assert view.index('StikJITHelper.shortMapRoom(') < view.index('StikJITHelper.allocatePool(poolSize: poolSizeMB')
print('PASS: the size is chosen before the pool is made')

# 3. The decision.
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no swiftc'); sys.exit(0)
cut = swift[swift.index('    static func shortMapWowAuto('):swift.index('    private static func takeShortMapWowHold()')]
test = '''import Foundation
var top: UInt64 = 0x7180000000
func jit_task_map_range(_ l: inout UInt64, _ h: inout UInt64) -> Bool { l = 0x100000000; h = top; return true }
struct MadeiraConfig {
    static var game: [String: String] = [:], global: [String: String] = [:]
    static func gameValue(_ k: String) -> String? { game[k] }
    static func get(_ k: String) -> String? { global[k] }
    static func flag(_ n: String, fallback: Bool = true) -> Bool { (game["env." + n] ?? global["env." + n]).map { $0 != "0" } ?? fallback }
}
class LogStore { static let shared = LogStore(); func log(_ s: String) {} }
enum H {
    static var scHoldTaken = false
''' + cut + '''}
let key = "MADEIRA_FEX_CALLRET_RESERVE_KB"
func reserve() -> String? { getenv(key).map { String(cString: $0) } }
var bad = 0
func check(_ name: String, _ ok: Bool) { print(ok ? "PASS: " + name : "FAIL: " + name); if !ok { bad += 1 } }
func reset() { MadeiraConfig.game = [:]; MadeiraConfig.global = [:]; top = 0x7180000000
    for k in ["MADEIRA_LAUNCH_32BIT", "MADEIRA_SWAP_X64_TITLE", "MADEIRA_WOW_HOLD_WINDOWS", "MADEIRA_SHORT_MAP_WOW_SLOT", key] { unsetenv(k) } }
reset(); setenv("MADEIRA_WOW_HOLD_WINDOWS", "1", 1)
check("32-bit Steam game, 454 GB: small pool and call tables", H.shortMapRoom(poolMB: 896, ownSize: false) == H.shortMapPoolMB && reserve() == "64")
unsetenv("MADEIRA_WOW_HOLD_WINDOWS")
check("next start, 64-bit: both are back", H.shortMapRoom(poolMB: 896, ownSize: false) == 896 && reserve() == nil)
setenv("MADEIRA_LAUNCH_32BIT", "1", 1); top = 0x8000000000
check("512 GB map: nothing changes", H.shortMapRoom(poolMB: 896, ownSize: false) == 896 && reserve() == nil)
top = 0xfc0000000
check("63 GB map: nothing changes", H.shortMapRoom(poolMB: 896, ownSize: false) == 896 && reserve() == nil)
top = 0x7180000000
check("own pool size kept", H.shortMapRoom(poolMB: 1152, ownSize: true) == 1152 && reserve() == "64")
check("a pool already smaller stays", H.shortMapRoom(poolMB: 256, ownSize: false) == 256)
_ = { MadeiraConfig.game["env.MADEIRA_SHORT_MAP_ROOM"] = "0" }()
check("off line", H.shortMapRoom(poolMB: 896, ownSize: false) == 896 && reserve() == nil)
reset(); setenv("MADEIRA_LAUNCH_32BIT", "1", 1); MadeiraConfig.game["env.MADEIRA_SHORT_MAP_WOW_SLOT"] = "0"
check("slot off for the game: nothing changes", H.shortMapRoom(poolMB: 896, ownSize: false) == 896 && reserve() == nil)
reset(); setenv("MADEIRA_LAUNCH_32BIT", "1", 1); setenv(key, "128", 1)
check("a call table size set for the game is kept", H.shortMapRoom(poolMB: 896, ownSize: false) == H.shortMapPoolMB && reserve() == "128")
_ = H.shortMapRoom(poolMB: 896, ownSize: false)
check("and still there on the next start", reserve() == "128")
reset(); setenv("MADEIRA_WOW_HOLD_WINDOWS", "1", 1); setenv("MADEIRA_SWAP_X64_TITLE", "1", 1)
check("64-bit game with 32-bit helpers: nothing changes", H.shortMapRoom(poolMB: 896, ownSize: false) == 896 && reserve() == nil)
exit(bad == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as d:
    f = Path(d) / 'main.swift'
    f.write_text(test)
    subprocess.run([swiftc, '-swift-version', '5', str(f), '-o', d + '/t'], check=True)
    sys.exit(subprocess.run([d + '/t']).returncode)
