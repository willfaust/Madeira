#!/usr/bin/env python3
"""wndproc-pe: window-procedure pointers handed to a program lie inside a loaded module and come back as the stored pointer.
Compiles the real functions out of build/win32u-unix/class_ios.c against stubs and runs them with the switch unset, 0 and 1.
Run from the Madeira root: python3 tests/host/check-wndproc-pe.py"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
s = (root / "build/win32u-unix/class_ios.c").read_text()


def body(sig):
    i = s.index(sig)
    while s[s.index(")", i) + 1:].lstrip()[:1] == ";":   # skip a declaration
        i = s.index(sig, i + 1)
    return s[i:s.index("\n}", i) + 3]


part = s[s.index("/* wndproc-pe (rev="):s.index("/* return the window proc for a given handle, or NULL")]
part += "\n".join(body(f) for f in ("static WINDOWPROC *find_winproc(", "static WINDOWPROC *get_winproc_ptr(",
                                    "static inline WINDOWPROC *alloc_winproc_ptr(", "WNDPROC alloc_winproc(",
                                    "WNDPROC get_winproc(", "void get_winproc_params("))
assert "ios_winproc_is_class[LOWORD(wndproc)] = 1;" in s[s.index("wndproc = alloc_winproc( wc->lpfnWndProc, ansi );"):][:300], "RegisterClass marks"

MAIN = r"""#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <pthread.h>
#include <assert.h>
typedef int BOOL; typedef unsigned UINT; typedef unsigned char BYTE; typedef unsigned short WORD; typedef unsigned long ULONG_PTR, UINT_PTR; typedef long (*WNDPROC)(void); typedef void *HINSTANCE;
#define TRUE 1
#define FALSE 0
#define LOWORD(l) ((WORD)((ULONG_PTR)(l)&0xffff))
#define MAKELONG(a,b) ((UINT)((WORD)(a)|((UINT)(WORD)(b))<<16))
#define MAKE_WNDPROC(index) ((WNDPROC)(UINT_PTR)(UINT)MAKELONG(index,0xffff))
#define TRACE_(x) (void)sizeof
#define WARN_(x) (void)sizeof
#undef TRACE_
#undef WARN_
#define TRACE_(x) if(0)printf
#define WARN_(x) if(0)printf
#define MAX_WINPROCS 4096
#define WINPROC_PROC16 ((void*)1)
#define NTUSER_NB_PROCS 20
typedef struct {WNDPROC procA,procW;} WINDOWPROC;
struct win_proc_params{WNDPROC func,procA,procW;BOOL ansi,ansi_dst;};
struct teb{void*Peb;}; static __thread struct teb T; static struct teb*NtCurrentTeb(void){return &T;}
static ULONG_PTR wow; static ULONG_PTR ios_wow_base(void){return wow;}
static WINDOWPROC winproc_array[MAX_WINPROCS]; static UINT winproc_used=NTUSER_NB_PROCS; static pthread_mutex_t winproc_lock=PTHREAD_MUTEX_INITIALIZER;
struct ios_client_procs{void*peb;WINDOWPROC procs[NTUSER_NB_PROCS];HINSTANCE user32_module;};
static struct ios_client_procs reg[4]; static int nreg;
static struct ios_client_procs*ios_client_procs_for_peb(void){for(int i=0;i<nreg;i++)if(reg[i].peb==T.Peb)return &reg[i];return NULL;}
static WINDOWPROC*ios_resolve_builtin(WINDOWPROC*p){if(p&&p!=WINPROC_PROC16&&(size_t)(p-winproc_array)<NTUSER_NB_PROCS){struct ios_client_procs*e=ios_client_procs_for_peb();if(e)return &e->procs[p-winproc_array];}return p;}
static WNDPROC ios_winproc_handle_arg(WNDPROC p){return p;}
static void ios_wndproc_trace(WNDPROC a,BOOL b,WINDOWPROC*c,WINDOWPROC*d,WNDPROC e){(void)a;(void)b;(void)c;(void)d;(void)e;}
/* maps: A user32 pe 0x71f1540000 pool 0x1572fc000; B user32; C comctl32 shared */
static struct {uint64_t pe,jit,size;void*peb;} M[]={{0x71f1540000,0x1572fc000,0x240000,(void*)0xA},{0x71fb650000,0x150acc000,0x240000,(void*)0xB},{0x71f0e00000,0x157b10000,0x100000,(void*)0xA}};
uint64_t ios_jit_reverse_translate(uint64_t a,uint64_t*m){for(int i=0;i<3;i++)if(a>=M[i].jit&&a<M[i].jit+M[i].size){*m=M[i].pe;return a-M[i].jit+M[i].pe;}*m=0;return 0;}
void*ios_jit_translate_addr_for_owner(void*p,void*o){uint64_t a=(uint64_t)p;(void)o;for(int i=0;i<3;i++)if(a>=M[i].pe&&a<M[i].pe+M[i].size)return(void*)(a-M[i].pe+M[i].jit);return p;}
@PART@
static WNDPROC reg_class(WNDPROC f,BOOL ansi){WNDPROC wndproc=alloc_winproc(f,ansi);
    if (wndproc == MAKE_WNDPROC(LOWORD(wndproc)) && LOWORD(wndproc) < MAX_WINPROCS)
        ios_winproc_is_class[LOWORD(wndproc)] = 1;
 return wndproc;}
#define P(x) ((WNDPROC)(uintptr_t)(x))
static int bad; 
#define EQ(a,b) do{ if((uint64_t)(a)!=(uint64_t)(b)){bad++;printf("FAIL %d %#lx != %#lx\n",__LINE__,(long)(a),(long)(b));} }while(0)
int main(int c,char**v){int on=c>1&&!strcmp(v[1],"on"); if(on)setenv("MADEIRA_WNDPROC_PE","1",1); else if(c>1) setenv("MADEIRA_WNDPROC_PE",v[1],1);
 nreg=2; for(int k=0;k<2;k++){reg[k].peb=(void*)(uintptr_t)(0xA+k);for(int i=0;i<NTUSER_NB_PROCS;i++){reg[k].procs[i].procA=P(M[k].jit+0x1000+i*32);reg[k].procs[i].procW=P(M[k].jit+0x1010+i*32);}}
 memcpy(winproc_array,reg[1].procs,sizeof reg[1].procs);
 T.Peb=(void*)0xA; uint64_t J=M[0].jit,E=M[0].pe,CJ=M[2].jit,CE=M[2].pe;
 WNDPROC h3=MAKE_WNDPROC(3);
 EQ(get_winproc(h3,0),(on?E:J)+0x1070); EQ(get_winproc(h3,1),(on?E:J)+0x1060);
 T.Peb=(void*)0xB; EQ(get_winproc(h3,0),(on?M[1].pe:M[1].jit)+0x1070); T.Peb=(void*)0xA;
 /* round trip: put back what was handed out */
 EQ(alloc_winproc(get_winproc(h3,0),0),h3); EQ(alloc_winproc(get_winproc(h3,1),1),h3); EQ(alloc_winproc(get_winproc(h3,1),0),h3);
 struct win_proc_params p={.func=get_winproc(h3,0)}; get_winproc_params(&p,FALSE); EQ(p.func,J+0x1070);EQ(p.procW,J+0x1070);EQ(p.procA,J+0x1070);
 /* comctl32 subclass set by SetWindowLongPtr only: unchanged */
 WNDPROC s=alloc_winproc(P(CJ+0x500),0); EQ(get_winproc(s,0),CJ+0x500);
 /* class registered by a native dll */
 WNDPROC k=reg_class(P(CJ+0x900),0); EQ(get_winproc(k,0),(on?CE:CJ)+0x900); EQ(alloc_winproc(get_winproc(k,0),0),k); EQ(get_winproc(k,1),k);
 /* the game's own x86 class and an unknown module address: unchanged */
 WNDPROC g=reg_class(P(0x140012340),0); EQ(get_winproc(g,0),0x140012340); 
 struct win_proc_params q={.func=P(CE+0x777)}; get_winproc_params(&q,FALSE); EQ(q.func,CE+0x777);
 struct win_proc_params r={.func=h3}; get_winproc_params(&r,TRUE); EQ(r.procW,J+0x1070); EQ(r.func,h3);
 EQ(alloc_winproc(NULL,0),0); EQ(get_winproc(P(0xffff2000),0),0xffff2000);
 /* superclass: register new class with handed-out proc */
 EQ(reg_class(get_winproc(h3,0),0),h3);
 /* 32-bit program: nothing changes */
 wow=0x7000000000; EQ(get_winproc(h3,0),J+0x1070); wow=0;
 printf("%s: %d failures\n",c>1?v[1]:"unset",bad); return bad;}
"""

cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if not cc:
    print("SKIP: no C compiler"); sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    (Path(d) / "t.c").write_text(MAIN.replace("@PART@", part))
    subprocess.run([cc, "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-o", d + "/t", d + "/t.c", "-lpthread"], check=True)
    env = {k: v for k, v in os.environ.items() if k != "MADEIRA_WNDPROC_PE"}
    for arg in ([], ["0"], ["on"]):
        r = subprocess.run([d + "/t"] + arg, env=env, capture_output=True, text=True)
        assert r.returncode == 0, (arg, r.stdout)
        assert ("[wndproc-pe]" in r.stderr) == (arg == ["on"]), (arg, r.stderr)
print("PASS: window-procedure pointers are module addresses and map back (on: MADEIRA_WNDPROC_PE=1; unset / 0: unchanged)")
