#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""fex-trap-sibling (FEX, InvalidationTracker.cpp): code is retranslated when a neighbour in its 16 KB page was made writable.

iOS protects 16 KB at a time. Making one 4 KB page writable takes the write trap from translated code in the other three,
so a later change to that code was not seen and the old translation ran on. Runs the production tracker functions
against a small model of the page protections.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
failures = []


def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond:
        failures.append(what)


def fn(src, name):
    """The definition of `name` at the left margin, without its forward declarations."""
    for m in re.finditer(r'^[A-Za-z_][^\n;{}]*\b' + name + r'\s*\(', src, re.M):
        end = src.find('\n{', m.start())
        if end >= 0 and ';' not in re.sub(r'/\*.*?\*/', '', src[m.start():end], flags=re.S):
            return src[m.start():src.index('\n}', end) + 2] + '\n'
    raise SystemExit('FAIL ' + name + ' not found')


def block(src, start):
    """The brace-balanced statement that begins with the line holding `start`."""
    i = src.rindex('\n', 0, src.index(start)) + 1
    depth, j = 0, src.index('{', i)
    while True:
        depth += {'{': 1, '}': -1}.get(src[j], 0)
        j += 1
        if not depth:
            return src[i:j] + '\n'


def run(name, code, cc=('cc',), under=(), env=None, libs=()):
    with tempfile.TemporaryDirectory() as d:
        c, exe = Path(d, name + '.c'), str(Path(d, name))
        c.write_text(code)
        r = subprocess.run([*cc, '-w', '-O1', '-o', exe, str(c), '-lpthread', *libs], capture_output=True, text=True)
        if r.returncode:
            return 'BUILD ' + r.stderr[-1500:]
        try:
            r = subprocess.run([*under, exe], capture_output=True, text=True, timeout=60, env={**os.environ, **(env or {})})
        except subprocess.TimeoutExpired:
            return 'TIMEOUT'
        return r.stdout + ('' if r.returncode in (0, 1) else f'\nexit {r.returncode}')


src = (root / 'FEX/Source/Windows/Common/InvalidationTracker.cpp').read_text()
il = (root / 'FEX/FEXCore/include/FEXCore/Utils/IntervalList.h').read_text()
il = '\n'.join(l for l in il.split('\n') if not l.startswith(('#include <FEXCore', '#pragma')))


def grab(sig):
    i = src.index(sig)
    return src[i:src.index('\n}\n', i) + 3]


i = src.index('FEXCore::HLE::ExecutableRangeInfo InvalidationTracker::QueryExecutableRange(uint64_t Address) {')
query = src[src.rindex('#if !defined(ARCHITECTURE_arm64ec)', 0, i):src.index('void InvalidationTracker::DetectMonoBackpatcherBlock')]
names = ['static bool ProtHasExec', 'static bool ProtIsReadable', 'static bool ProtIsWritable']
if 'static bool MadeiraTrapSibling()' in src:
    names.append('static bool MadeiraTrapSibling()')
if 'bool DepRepromote()' in src:
    names.append('bool DepRepromote()')
names.append('void InvalidationTracker::HandleMemoryProtectionNotification(')
cut = ''.join(map(grab, names)) + query + ''.join(map(grab, ('ULONG InvalidationTracker::GetTrapProt', 'ULONG InvalidationTracker::GetUntrapProt',
                                                              'bool InvalidationTracker::ProtectRWXIntervalsInternal')))
code = r'''// Model test: tracker functions are the verbatim text of InvalidationTracker.cpp; OS + code cache are mocks.
#include <cstdint>
#include <cstdio>
#include <atomic>
#include <cstdlib>
#include <functional>
#include <type_traits>
#include <mutex>
#include <shared_mutex>
#include <set>
#include <map>
#include <vector>
#include <algorithm>
#define FEX_IOS_HOST 1
namespace fextl { template<class T> using vector=std::vector<T>; }
''' + il + r'''
typedef unsigned ULONG; typedef size_t SIZE_T; typedef const void* LPCVOID;
enum:ULONG{PAGE_NOACCESS=1,PAGE_READONLY=2,PAGE_READWRITE=4,PAGE_WRITECOPY=8,PAGE_EXECUTE=0x10,PAGE_EXECUTE_READ=0x20,PAGE_EXECUTE_READWRITE=0x40,PAGE_EXECUTE_WRITECOPY=0x80,PAGE_GUARD=0x100,MEM_COMMIT=0x1000};
struct MEMORY_BASIC_INFORMATION{void*BaseAddress;SIZE_T RegionSize;ULONG State,Protect;};
namespace LogMan::Msg{template<class...A>void EFmt(A&&...){}template<class...A>void DFmt(A&&...){}}
namespace FEXCore::Utils{constexpr uint64_t FEX_PAGE_SIZE=4096,FEX_PAGE_MASK=~4095ull;}
namespace FEXCore::HLE{struct ExecutableRangeInfo{uint64_t Base{},Size{};bool Writable{};};}
static constexpr uint64_t MADEIRA_TRAP_PAGE_SIZE=0x4000,MADEIRA_TRAP_PAGE_MASK=~(MADEIRA_TRAP_PAGE_SIZE-1);
std::map<uint64_t,ULONG> Vprot; // Wine's per-4K table (committed pages)
bool HostWritable(uint64_t a){a&=MADEIRA_TRAP_PAGE_MASK;for(int i=0;i<4;i++){auto it=Vprot.find(a+i*4096);if(it!=Vprot.end()&&(it->second&(PAGE_READWRITE|PAGE_EXECUTE_READWRITE)))return true;}return false;} // get_host_page_vprot union
void SetV(uint64_t b,uint64_t s,ULONG p){for(;s;s-=4096,b+=4096)Vprot[b]=p;}
void*NtCurrentProcess(){return nullptr;}
int NtProtectVirtualMemory(void*,void**a,SIZE_T*s,ULONG p,ULONG*o){*o=0;SetV((uint64_t)*a,*s,p);return 0;}
SIZE_T VirtualQuery(LPCVOID a,MEMORY_BASIC_INFORMATION*i,size_t){uint64_t p=(uint64_t)a&~4095ull;auto it=Vprot.find(p);if(it==Vprot.end())return 0;*i={(void*)p,4096,MEM_COMMIT,it->second};return 1;}
std::set<uint64_t> Blocks; // 4K pages with a translated block (CodePages)
static std::atomic<uint64_t> NestedNotificationSkips,OwnInvalidationSkips;
static bool IsFexInternalRange(uint64_t,uint64_t){return false;}
struct Mx:std::shared_mutex{bool HeldByThisThread(){return false;}};
struct InvalidationTracker{
  Mx IntervalsLock;uint64_t GuestBase=0x400000000ull;bool DEPDisabled=false,SMCDetectionDisabled=false;std::atomic<int>HotPagesUsed{0};
  FEXCore::IntervalList<uint64_t> XIntervals,RWXIntervals,DEPPromotedIntervals;
  bool InsideOwnInvalidation(){return false;} bool IsHotSMCPage(uint64_t){return false;}
  void InvalidateIntervalInternal(uint64_t b,uint64_t s){InvalidateIntervalInternalLocked(b,s);}
  void InvalidateIntervalInternalLocked(uint64_t b,uint64_t s){Blocks.erase(Blocks.lower_bound(b&~4095ull),Blocks.lower_bound(b+s));}
  void HandleMemoryProtectionNotification(uint64_t,uint64_t,ULONG);
  FEXCore::HLE::ExecutableRangeInfo QueryExecutableRange(uint64_t),QueryExecutableRangeLocked(uint64_t);
  FEXCore::IntervalList<uint64_t>::Interval PromoteDEPRegionLocked(uint64_t);
  ULONG GetTrapProt(uint64_t)const,GetUntrapProt(uint64_t)const;bool ProtectRWXIntervalsInternal(uint64_t,uint64_t,bool);
};
static std::atomic<int8_t> DepRepromoteCached{-1};
[[maybe_unused]] static bool EnvSwitchOn(std::atomic<int8_t>&,const char*n){const char*e=getenv(n);return !(e&&e[0]=='0');}
''' + cut + r'''
InvalidationTracker T;
void GuestProtect(uint64_t b,uint64_t s,ULONG p){SetV(b,s,p);T.HandleMemoryProtectionNotification(b,s,p);}
bool Compile(uint64_t a){ if(!T.QueryExecutableRange(a).Size)return false; a&=~4095ull; if(!Blocks.count(a)){Blocks.insert(a);T.ProtectRWXIntervalsInternal(a,4096,false);} return true;}
// returns true if a stale block survives the write
bool GuestWrite(uint64_t a){ if(!HostWritable(a)){ uint64_t h=a&MADEIRA_TRAP_PAGE_MASK;T.InvalidateIntervalInternal(h,0x4000);T.ProtectRWXIntervalsInternal(h,0x4000,true);} return Blocks.count(a&~4095ull);}
int bad=0;void R(const char*n,bool ok){printf("%s  %s\n",ok?"PASS":"FAIL",n);bad+=!ok;}
void Reset(){Vprot.clear();Blocks.clear();T.XIntervals.Clear();T.RWXIntervals.Clear();T.DEPPromotedIntervals.Clear();T.DEPDisabled=false;}
int main(){const uint64_t H=0x410000000ull;
 Reset();GuestProtect(H+0x1000,0x1000,PAGE_EXECUTE_READWRITE);Compile(H+0x1000);
 R("control: a write to a page with translated code drops the code",!GuestWrite(H+0x1010));
 Reset();GuestProtect(H+0x1000,0x1000,PAGE_EXECUTE_READWRITE);Compile(H+0x1000);
 GuestProtect(H+0x2000,0x1000,PAGE_EXECUTE_READWRITE);
 R("the next 4 KB is made writable, then the old code is changed",!GuestWrite(H+0x1010));
 Reset();GuestProtect(H+0x1000,0x1000,PAGE_EXECUTE_READWRITE);Compile(H+0x1000);
 GuestProtect(H+0x5000,0x1000,PAGE_EXECUTE_READWRITE);
 R("control: code in another 16 KB page stays translated",Blocks.count(H+0x1000));
 Reset();GuestProtect(H+0x1000,0x1000,PAGE_EXECUTE_READWRITE);Compile(H+0x1000);
 GuestProtect(H+0x2000,0x1000,PAGE_EXECUTE_READ);
 R("control: a read-only change next to it does not drop it",Blocks.count(H+0x1000));
 return bad!=0;}
'''
out = run('tracker', code, cc=('c++', '-std=c++20', '-x', 'c++'))
print(out.rstrip())
check(out.count('PASS') == 4, 'all four cases')
off = run('tracker', code, cc=('c++', '-std=c++20', '-x', 'c++'), env={'MADEIRA_FEX_TRAP_SIBLING': '0'})
check(off.count('PASS') == 3, 'MADEIRA_FEX_TRAP_SIBLING=0 brings the old way back')

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
