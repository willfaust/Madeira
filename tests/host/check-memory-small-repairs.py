#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""memory-small-repairs (virtual_ios.c): six small faults in the memory code, each run on the production functions.

[tag]    a range taken in the pool's low region kept the image tag of the record that was in its ledger slot before; a later
         load of that image then took the range as its own, with pages in it that can never be executable again.
[tail]   JIT memory given back by the translator went to the bump cursor although the request does not fit there because
         of the reserve for starting programs, so the retry failed as well.
[alias]  while an alias was cut in two, a lookup without the lock could route a store for another alias to it.
[window] 32-bit program windows not held in advance were forgotten after use when more than eight were known.
[wait]   a game's program file waited 10 seconds for a view of another file that no program owns.
[names]  low addresses of a program's DLLs were never given back when it ended, so later programs got none.
[query]  the translator's own reserve was reported to programs as free memory.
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


virt = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
switch = fn(virt, 'ios_mem_small_repairs') if 'static int ios_mem_small_repairs(void)' in virt else ''


def lines(start, count=1):
    i = virt.index(start)
    j = i
    for _ in range(count):
        j = virt.index('\n', j) + 1
    return virt[i:j]


out = run('tag', r'''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include <pthread.h>
#define IOS_POOL_LEDGER_MAX 64
#define IOS_POOL_FREE_MAX 64
#define IOS_POOL_REUSE_GRACE_SEC 3
#define IOS_POOL_IN_REACH(o) 1
struct led { size_t off,size; void *peb; uint64_t tag; } ios_pool_ledger[64];
struct ios_pool_free { size_t off,size; time_t freed_at; int advised; uint64_t tag; } ios_pool_freelist[64];
int ios_pool_ledger_count, ios_pool_free_count, ios_pool_last_alloc_reused, ios_pool_last_same_image;
pthread_mutex_t ios_pool_lock = PTHREAD_MUTEX_INITIALIZER;
static char *P=(char*)0x200000000;           /* fake pool RX; region C is below it, as on the device */
size_t ios_jit_low_size_global=64<<20, ios_jit_low_reserved, jit_pool_offset;
void *ios_jit_rx_base_global,*ios_jit_rw_base_global; uintptr_t ios_jit_low_rx_global,ios_jit_low_rw_global;
static void *cur; static void *ios_jit_current_peb(void){return cur;} static int ios_wow_base(void){return 0;}
/* model of max_prot: page (offset from region C start) that lost EXEC */
static unsigned char noexec[4096]; static size_t rel(size_t off){return (off+(uintptr_t)P-ios_jit_low_rx_global)>>14;}
static int ios_pool_range_clean(size_t off,size_t size){size_t k;for(k=0;k<size>>14;k++)if(noexec[rel(off)+k])return 0;return 1;}
static int ios_pool_live_overlap(uintptr_t a,size_t s,size_t*o,void**p){return 0;}
'''+fn(virt, 'ios_pool_low_image_range')+r'''
static void exit_reclaim(void *peb){ int i; size_t total=0; int ranges=0;
 for(i=ios_pool_ledger_count-1;i>=0;i--){ size_t off=ios_pool_ledger[i].off,size=ios_pool_ledger[i].size;
  if(ios_pool_ledger[i].peb!=peb)continue;
'''+block(virt, 'if (ios_pool_ledger[i].tag && !ios_pool_range_clean( off, size ) &&')+r'''
  ios_pool_ledger[i]=ios_pool_ledger[--ios_pool_ledger_count]; /* split route: runs, not modelled */ } }
static size_t alloc_same(size_t alloc_size,uint64_t tag){ size_t off=(size_t)-1; int i; time_t now=time(NULL)+10;
'''+block(virt, 'if (tag && off == (size_t)-1)')+r'''
 return off; }
int main(void){ size_t SZ=0x40000,b,t; int k,bad=0; void*p1=(void*)1,*p2=(void*)2;
 setenv("MADEIRA_POOL_LOW_IMAGES","1",1);
 ios_jit_rx_base_global=P; ios_jit_rw_base_global=P+0x100000000; ios_jit_low_rx_global=(uintptr_t)P-(64<<20); ios_jit_low_rw_global=1;
 /* image T (tag 0x7777) was loaded by process 1 as the last ledger record and its process ended */
 ios_pool_ledger[0]=(struct led){0x100000,SZ,p1,0x7777}; ios_pool_ledger_count=1;
 exit_reclaim(p1); 
 /* pool full: image B of process 2 goes to region C; its .data is pages 4..7 */
 cur=p2; b=ios_pool_low_image_range(SZ);
 printf("B in region C, ledger tag=%llx\n",(unsigned long long)ios_pool_ledger[0].tag);
 for(k=4;k<8;k++)noexec[rel(b)+k]=1;
 exit_reclaim(p2);
 /* T again; its .text is pages 0..11 */
 t=alloc_same(SZ,0x7777);
 if(t==(size_t)-1){puts("T: no same-image range, normal path (exec-checked): PASS");return 0;}
 for(k=0;k<12;k++)bad+=noexec[rel(t)+k];
 printf("T got B's range %d; .text pages that can never be executable: %d, exec check skipped=%d: %s\n",t==b,bad,ios_pool_last_same_image,bad?"FAIL":"PASS"); return bad!=0; }
''')
check('PASS' in out, '[tag] ' + out.strip()[-150:])

out = run('tail', r'''#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <pthread.h>
#define IOS_TAIL_CARVE_MAX 256
#define IOS_POOL_FREE_MAX 64
#define IOS_POOL_REUSE_GRACE_SEC 3
'''+block(virt, 'struct ios_tail_carve\n{') + ';'+r'''
struct ios_pool_free { size_t off,size; time_t freed_at; int advised; uint64_t tag; } ios_pool_freelist[64];
static struct ios_tail_carve ios_tail_carves[256]; static unsigned ios_tail_carve_n; static int ios_pool_free_count;
static size_t ios_jit_pool_size_global=0x38000000, ios_jit_tail_reserved, jit_pool_offset, ios_jit_hole_off,ios_jit_hole_end;
static char*ios_jit_rx_base_global=(char*)0x100000000,*ios_jit_rw_base_global=(char*)0x200000000;
static int ios_pool_child_boot, ios_pool_reserve_lent;
static pthread_mutex_t ios_pool_lock=PTHREAD_MUTEX_INITIALIZER, ios_tail_carve_lock=PTHREAD_MUTEX_INITIALIZER;
static size_t ios_pool_child_reserve(void){return 8<<20;}
static int ios_tail_for_head_enabled(void){return 1;} static int ios_wow_base(void){return 0;}
static int ios_pool_recycle_range_ready(size_t a,size_t b){return 1;} static int ios_tail_carve_scan(void*a,size_t b,int c){return 0;}
static int ios_pool_live_overlap(uintptr_t a,size_t s,size_t*o,void**p){return 0;}
static int ios_pool_range_clean(size_t a,size_t b){return 1;}
static int ios_pool_free_put(struct ios_pool_free*fl,int*n,int max,size_t off,size_t size,time_t now,int(*c)(size_t,size_t))
{ fl[*n].off=off;fl[*n].size=size;fl[*n].freed_at=now;(*n)++;return 1; }
'''+switch + ''.join(fn(virt, n) for n in ('ios_pool_child_limit', 'ios_tail_carve_ready', 'ios_pool_pick_carve_for_head'))+r'''
'''+fn(virt, 'ios_pool_tail_for_head')+r'''
static int fits(size_t want){int i;for(i=0;i<ios_pool_free_count;i++)if(ios_pool_freelist[i].size>=want)return 1;
 return jit_pool_offset+want<=ios_pool_child_limit(ios_jit_pool_size_global-ios_jit_tail_reserved);}
int main(void){ size_t S=0x1000000,want=0x1000000,gap=6<<20; int r,f;
 ios_jit_tail_reserved=S; jit_pool_offset=ios_jit_pool_size_global-S-gap;
 ios_tail_carves[0].off=ios_jit_pool_size_global-S; ios_tail_carves[0].size=S; ios_tail_carves[0].free=1; ios_tail_carves[0].freed_at=time(NULL)-100; ios_tail_carve_n=1;
 printf("before: fits=%d\n",fits(want)); r=ios_pool_tail_for_head(want,"test"); f=fits(want);
 printf("tail_for_head=%d, retry fits=%d, freelist=%d: %s\n",r,f,ios_pool_free_count,f?"PASS":"FAIL"); return !f; }
''')
check('PASS' in out, '[tail] ' + out.strip()[-150:])

out = run('alias', r'''#include <stdio.h>
#include <stdint.h>
#include <stddef.h>
#include <pthread.h>
struct ios_jit_anon_alias{uintptr_t user_va,user_va_end,jit_rw_alias,jit_rx_alias;};
#define IOS_JIT_MAX_ANON_ALIASES 16
static struct ios_jit_anon_alias ios_jit_anon_aliases[16];
static int ios_jit_anon_alias_count,ios_jit_anon_alias_live,ios_jit_anon_alias_hiwater,ios_jit_anon_alias_tombstones;
static pthread_mutex_t ios_pool_lock=PTHREAD_MUTEX_INITIALIZER;
#define PP_FIX_ON(x) 1
static int ios_pool_anon_return_on(void){return 0;} static void ios_pool_put_anon_locked(uintptr_t a){}
static void ios_mono_alias_retire(uintptr_t a){} static void ios_mono_alias_publish(uintptr_t a,uintptr_t b,size_t c){}
'''+fn(virt, 'ios_jit_anon_alias_lookup') + fn(virt, 'ios_jit_anon_alias_free_slot_locked')+r'''
static int bad; 
static void probe(void){ uintptr_t v=ios_jit_anon_alias_lookup(0x5001000); /* another live alias */
 if(v!=0x9001000){ if(!bad++)printf("store to 0x5001000 routed to %#lx, want 0x9001000\n",(unsigned long)v);} }
#define __sync_synchronize() probe()   /* a reader on another core at each barrier */
'''+fn(virt, 'ios_jit_anon_alias_release')+r'''
int main(void){ /* slot 0: retired; slot 1: the alias being partly released; slot 2: an unrelated alias */
 ios_jit_anon_aliases[1]=(struct ios_jit_anon_alias){0x7000000,0x7010000,0x8000000,0};
 ios_jit_anon_aliases[2]=(struct ios_jit_anon_alias){0x5000000,0x5010000,0x9000000,0}; ios_jit_anon_alias_count=3;ios_jit_anon_alias_live=2;
 ios_jit_anon_alias_release((void*)0x7008000,0x8000); puts(bad?"FAIL":"PASS"); return !!bad; }
''')
check('PASS' in out, '[alias] ' + out.strip()[-150:])

common = r'''#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <time.h>
#include <assert.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/mman.h>
typedef uintptr_t ULONG_PTR, UINT_PTR; typedef size_t SIZE_T; typedef unsigned ULONG;
typedef int kern_return_t; 
#define KERN_SUCCESS 0
#define mach_task_self() 0
#define vm_address_t uintptr_t
#define vm_size_t size_t
#define vm_deallocate(t,a,s) munmap((void*)(a),(s))
#define ERR(...) dprintf(2,__VA_ARGS__)
#define ROUND_SIZE(a,s,m) (((s)+(m))&~(size_t)(m))
static const size_t host_page_mask=0x3fff;
static void ios_va_release_note(void){}
'''
code = common + r'''
#define IOS_WOW_WINDOW_SIZE ((ULONG_PTR)0x100000000)
static void *tryfix(void*b,size_t s){return mmap(b,s,PROT_NONE,MAP_FIXED_NOREPLACE|MAP_PRIVATE|MAP_ANON|MAP_NORESERVE,-1,0);}
#define anon_mmap_tryfixed(b,s,p,f) tryfix((void*)(b),s)
static void mmap_add_reserved_area(void*a,size_t s){}
#define ios_wow_add_reserved mmap_add_reserved_area
static ULONG_PTR ios_wow_guard_size(void){return 0x4000;}
static int ios_wow_guard_inside(void){return 1;}
static int ios_wow_window_try_separate_guard(ULONG_PTR b,ULONG_PTR g){return 0;}
static int ios_wow_guard_neighbour_blocked(ULONG_PTR b,ULONG_PTR g){return 0;}
static void ios_va_describe_range(void*a,size_t s,char*o,size_t n){snprintf(o,n,"mapped");}
static const char *ios_wow_hold_for="";
static int ios_wow_child_in_hold_folder(const char**i){*i="";return 1;}
void d3d9_native_window_teardown(unsigned long b){}
int ios_thread_registry_range_busy(uintptr_t b,uintptr_t s){return 0;}
'''
code += lines('#define IOS_WOW_MAX_WINDOWS', 4) + block(virt, 'struct ios_wow_window\n{') + ';\n' + lines('static struct ios_wow_window ios_wow_windows[', 3)
code += block(virt, 'struct ios_wow_placeholder\n{') + ';\n' + lines('static struct ios_wow_placeholder ios_wow_placeholders[', 2)
code += fn(virt, 'ios_wow_placeholder_find') + fn(virt, 'ios_wow_slot_at_base') + lines('static int ios_wow_spill_walk;', 2)
code += fn(virt, 'ios_wow_band_ok') + fn(virt, 'ios_wow_window_try')
code += r'''static int ios_wow_window_teardown(ULONG_PTR b,void*p,unsigned g){return mmap((void*)b,IOS_WOW_WINDOW_SIZE,PROT_NONE,MAP_FIXED|MAP_PRIVATE|MAP_ANON|MAP_NORESERVE,-1,0)!=MAP_FAILED;}
#define IOS_WOW_SETTLE_SEC 3
''' + fn(virt, 'ios_wow_reclaim_dead_windows') + r'''
static int take(void){ /* the slots ios_wow_window_pick walks: 0x71..0x73, then the spill range 0x7a..0x74 */
  int n=0; ULONG_PTR c; 
  for(int k=0;k<10;k++){ unsigned g; c=k<3?0x7100000000+k*IOS_WOW_WINDOW_SIZE:0x7a00000000-(k-3)*IOS_WOW_WINDOW_SIZE;
    ios_wow_spill_walk=k>=3;
    if(!ios_wow_window_try(c,&g))continue;
    for(int i=0;i<IOS_WOW_MAX_WINDOWS;i++) if(!ios_wow_windows[i].base){ios_wow_windows[i].base=c;ios_wow_windows[i].dead=0;n++;break;} }
  ios_wow_window_count=16; return n;}
int main(void){ for(int r=1;r<=3;r++){int n=take();printf("round %d: %d windows\n",r,n);
  for(int i=0;i<16;i++)if(ios_wow_windows[i].base){ios_wow_windows[i].dead=1;} ios_wow_reclaim_dead_windows();}}
'''
out = run('window', code)
rounds = re.findall(r'round \d: (\d+) windows', out)
check(len(rounds) == 3 and len(set(rounds)) == 1 and int(rounds[0]) >= 9, '[window] windows available in three rounds: ' + ' '.join(rounds) + ('' if rounds else out[-300:]))

code = common + r'''
typedef struct{void*Peb;}TEB; static __thread TEB teb_; static TEB*NtCurrentTeb(void){return &teb_;}
#define IMAGE_FILE_RELOCS_STRIPPED 1
#define IMAGE_FILE_DLL 0x2000
struct pe_image_info{unsigned image_charact;unsigned machine;uint64_t map_addr,base,map_size;};
#define is_machine_64bit(m) 1
#define wine_server_get_ptr(x) ((void*)(uintptr_t)(x))
''' + switch
code += virt[virt.index('static uint64_t ios_exe_win_base, ios_exe_win_size;'):virt.index('static unsigned ios_exe_win_generation;')] + 'static unsigned ios_exe_win_generation;\n'
i = virt.index('enum ios_exewin_state\n{')
code += virt[i:virt.index('static void *anon_mmap_tryfixed( void *start, size_t size, int prot, int flags );', i)]
code += 'static void *anon_mmap_tryfixed( void *start, size_t size, int prot, int flags );\nstatic void ios_exe_win_note_pending( const void *addr, size_t size );\n'
code += 'static void ios_exe_win_init(void){ios_exe_win_base=0x140000000;ios_exe_win_size=0x10000000;ios_exe_win_state=1;}\n'
code += lines('static __thread int ios_exe_win_stripped_request;') + lines('static __thread int ios_exe_win_small_main_request;') + fn(virt, 'ios_exe_win_small_fixed') + fn(virt, 'ios_exe_win_handoff_enabled')
code += lines('static volatile int ios_exewin_waiters;', 2) + lines('static __thread int ios_exe_win_resource_request;')
if 'static int ios_exe_win_img_resource;' in virt:
    code += lines('static int ios_exe_win_img_resource;')
code += fn(virt, 'ios_fixed_base_guard') + lines('static __thread int ios_exe_win_near_request;')
code += ''.join(fn(virt, n) for n in ('ios_exe_win_near_alloc', 'ios_exe_win_claim', 'ios_exe_win_note_pending'))
code += r'''static void *anon_mmap_tryfixed(void*s,size_t n,int p,int f){ios_exe_win_claim(s,n);return mmap(s,n,p,MAP_FIXED_NOREPLACE|MAP_PRIVATE|MAP_ANON|f,-1,0);}
''' + ''.join(fn(virt, n) for n in ('ios_exe_win_commit_claim', 'ios_exe_win_note_owner', 'ios_exe_win_wait_for_handoff')) + r'''
#include <sys/time.h>
static double now(void){struct timeval t;gettimeofday(&t,0);return t.tv_sec+t.tv_usec/1e6;}
int main(void){ void*b=(void*)0x140000000; mmap(b,0x10000000,PROT_NONE,MAP_FIXED|MAP_PRIVATE|MAP_ANON,-1,0);
 /* launcher reads a 0x7a7d000 setup exe's version: resource view, then unmap */
 teb_.Peb=(void*)0x1000; ios_exe_win_resource_request=1; void*r=anon_mmap_tryfixed(b,0x7a80000,PROT_READ,0); ios_exe_win_commit_claim(b,0x7a7d000,r==b); ios_exe_win_resource_request=0; munmap(b,0x7a80000);
 /* the game's stripped main image, size 0x7528000, in a new process */
 teb_.Peb=(void*)0x2000; struct pe_image_info in={1,0x8664,0,0x140000000,0x7528000}; double t=now(); ios_exe_win_wait_for_handoff(&in);
 printf("waited %.1f s with nothing mapped at the base\n",now()-t);
 r=anon_mmap_tryfixed(b,0x7528000,PROT_READ,0); ios_exe_win_commit_claim(b,0x7528000,r==b); ios_exe_win_note_owner(b,(void*)0x2000);
 printf("mapped=%d state=%s owner=%p recorded size=%zx (real 7528000)\n",r==b,ios_exewin_state_name(ios_exewin_st),ios_exe_win_img_peb,ios_exe_win_img_size);}
'''
out = run('wait', code)
m = re.search(r'waited ([\d.]+) s', out)
check(m and float(m[1]) < 1, '[wait] the program file ' + (out.strip()[:200] if m else out[-400:]))

code = r'''#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <pthread.h>
int ios_slot_reuse_on(void) { return 1; }
int ios_subfloor_enum( int i, unsigned long long *a, unsigned long long *b, unsigned long long *c, void **d ) { return 0; }
''' + switch + lines('#define IOS_LOWALLOC_MAX').split('/*')[0] + '\n'
code += ''.join(lines('#define ' + n).split('/*')[0] + '\n' for n in ('IOS_LOWALLOC_BASE', 'IOS_LOWALLOC_LIMIT', 'IOS_LOWALLOC_GRAN', 'IOS_LA_ALIAS', 'IOS_LOWALLOC_QUAL_MAX'))
code += block(virt, 'struct ios_lowalloc_ent\n{').rstrip() + ';\nstatic struct ios_lowalloc_ent ios_lowalloc[IOS_LOWALLOC_MAX];\nstatic int ios_lowalloc_count;\n'
code += 'static pthread_mutex_t ios_lowalloc_lock = PTHREAD_MUTEX_INITIALIZER;\nstatic void *ios_lowalloc_qual_peb[IOS_LOWALLOC_QUAL_MAX];\nstatic int ios_lowalloc_qual_count;\n'
code += ''.join(fn(virt, n) for n in ('ios_lowalloc_take_slot', 'ios_lowalias_would_collide', 'ios_lowalias_register'))
code += fn(virt, 'ios_lowalloc_release_owner') if 'void ios_lowalloc_release_owner' in virt else 'void ios_lowalloc_release_owner( void *peb ) {}\n'
out = run('names', code + r'''
int main(void)
{
    int p, i, one = 0, refused = 0;
    for (i = 0; i < 76; i++) one += ios_lowalias_register( 0x7140000000ull + i * 0x200000ull, 0x120000, (void *)0x1000 ) != 0;   /* one program, 76 DLLs */
    ios_lowalloc_release_owner( (void *)0x1000 );
    for (p = 2; p < 300; p++)
    {
        for (i = 0; i < 3; i++) if (!ios_lowalias_register( 0x7140000000ull + i * 0x200000ull, 0x120000, (void *)(uintptr_t)(p * 0x1000) )) refused++;
        ios_lowalloc_release_owner( (void *)(uintptr_t)(p * 0x1000) );
    }
    printf( "one program %d of 76, later programs refused %d", one, refused );
    return 0;
}
''')
check('one program 76 of 76, later programs refused 0' in out, '[names] ' + out.strip()[-300:])
server = (root / 'build/ntdll-unix/server_ios.c').read_text()
check(server.count('ios_lowalloc_release_owner(') == 4, '[names] both ways a program can end give them back')

out = run('query', r'''#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
struct reserved_area { void *base; size_t size; int fex_only, thin_only; } areas[2] = {{ (void *)0x7c00000000, 0x400000000, 1, 0 }};
#define LIST_FOR_EACH_ENTRY(c,l,t,f) for ((c) = areas; (c) < areas + 1; (c)++)
static int ios_arena_guard_enabled(void) { return 1; }
''' + switch + fn(virt, 'ios_query_first_blocked') + r'''
int main(void)
{
    char *s = 0, *e = 0; int a, b;
    a = ios_query_first_blocked( (char *)0x7d00000000, (char *)0x7e00000000, &s, &e );
    areas[0].fex_only = 0;
    b = ios_query_first_blocked( (char *)0x7d00000000, (char *)0x7e00000000, &s, &e );
    printf( "translator reserve blocked %d, ordinary reserve blocked %d", a, b );
    return 0;
}
''')
check('translator reserve blocked 1, ordinary reserve blocked 0' in out, '[query] ' + out.strip()[-300:])

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
