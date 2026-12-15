#!/usr/bin/env python3
"""Compile the patched C functions with simulated Wine syscalls. No accounts or game files."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
WINE = ROOT / "wine"
PATCHES = ROOT / "build/wine-pe/dungeons"


def between(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


def run(source, *flags):
    with tempfile.TemporaryDirectory() as tmp:
        exe = Path(tmp) / "test"
        subprocess.run(["clang", "-O2", *flags, "-x", "c", "-", "-o", exe],
                       input=source, text=True, check=True)
        subprocess.run([exe], check=True)


# Test the patches against the actual Git pin in isolation, including when
# another build has already applied the patches to its own working tree.
with tempfile.TemporaryDirectory() as tmp:
    paths = ["ntdll/signal_arm64ec.c", "ntdll/ntdll_misc.h", "ntdll/thread.c", "advapi32/cred.c"]
    for name in paths:
        path = Path(tmp) / "dlls" / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(subprocess.check_output(["git", "show", "HEAD:dlls/" + name], cwd=WINE))
    subprocess.run(["git", "apply", "--whitespace=error", PATCHES / "ntdll.patch",
                    PATCHES / "advapi32.patch"], cwd=tmp, check=True)
    signal, _, thread, cred = [(Path(tmp) / "dlls" / name).read_text() for name in paths]

guard = between(signal, "BOOL mcd_enabled(", "NTSTATUS SYSCALL_API NtOpenEvent(")
guard += between(signal, "static BOOL DECLSPEC_NOINLINE mcd_guest_result(",
                 "NTSTATUS SYSCALL_API NtQuerySystemInformation(")
harness = r'''
#include <assert.h>
#include <string.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#define DECLSPEC_NOINLINE __attribute__((noinline))
#define __TRY if(1)
#define __EXCEPT_PAGE_FAULT else
#define __ENDTRY
typedef uintptr_t ULONG_PTR;
#define SYSCALL_API
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define STATUS_ACCESS_VIOLATION 0xc0000005u
#define ARRAY_SIZE(x) (sizeof(x)/sizeof(*x))
#define NtCurrentProcess() ((void*)-1)
typedef int BOOL,LONG,BOOLEAN;
typedef unsigned NTSTATUS,DWORD;
typedef size_t SIZE_T;
typedef void *HANDLE;
typedef wchar_t WCHAR;
typedef struct {unsigned Length,MaximumLength; WCHAR *Buffer;} UNICODE_STRING;
struct params {UNICODE_STRING ImagePathName; void *Environment;} params;
typedef struct {struct params *ProcessParameters; void *ImageBaseAddress;} PEB;
PEB peb={&params};
struct {PEB *Peb;} teb={&peb};
#define NtCurrentTeb() (&teb)
#define RtlInitUnicodeString(s,n) ((s)->Buffer=(WCHAR*)n)
static int disabled,copies,opens,failcopy,denied,closed,attrs;
static int RtlQueryEnvironmentVariable_U(void *e,UNICODE_STRING *n,UNICODE_STRING *v){
 if (!disabled) return 1;
 if (disabled == 2) {
  const WCHAR *want = L"MADEIRA_MCD_GUEST_RESULT", *key = n->Buffer;
  while (*key && *key == *want) { key++; want++; }
  if (*key != *want) return 1;
 }
 v->Buffer[0]='0';v->Length=sizeof(WCHAR);return 0;
}
typedef void *PVOID;
typedef unsigned ULONG;
static int protects, short_copy, protect_error;
static ULONG *native_out;
#define RtlIsCurrentProcess(h) ((h)==NtCurrentProcess())
static NTSTATUS mcd_protect_impl(HANDLE h,PVOID *base,SIZE_T *size,ULONG prot,ULONG *out){
 protects++;native_out=out;
 if(protect_error==1)return 55;
 *out=4;return protect_error?56:0;
}
static int NtReadVirtualMemory(HANDLE proc,void *src,void *dst,SIZE_T len,SIZE_T *n){
 assert(proc==NtCurrentProcess() && (len==sizeof(HANDLE)||len==sizeof(ULONG)));
 if(++copies==failcopy || !dst)return STATUS_ACCESS_VIOLATION;
 if(short_copy){*n=1;return 0;} memcpy(dst,src,len);*n=len;return 0;
}
static int syscall_NtOpenThreadTokenEx(HANDLE t,DWORD a,BOOLEAN b,DWORD flags,HANDLE *out){
 ++opens;attrs=flags;*out=denied?NULL:(HANDLE)42;return denied;
}
static int process_calls;
static int syscall_NtOpenProcessTokenEx(HANDLE p,DWORD a,DWORD flags,HANDLE *out){
 assert(p==(HANDLE)123 && a==8);++process_calls;attrs=flags;
 *out=denied?NULL:(HANDLE)42;return denied;
}
#define syscall_NtOpenProcessToken(p,a,out) syscall_NtOpenProcessTokenEx(p,a,0,out)
#define syscall_NtOpenThreadToken(t,a,b,out) syscall_NtOpenThreadTokenEx(t,a,b,0,out)
static void syscall_NtClose(HANDLE h){assert(h==(HANDLE)42);closed++;}
'''
run(harness + guard + r'''
int main(void){
 WCHAR name[]=L"C:\\games\\DUNGEONS-Win64-Shipping.exe";
 params.ImagePathName=(UNICODE_STRING){sizeof(name)-2,0,name};
 params.Environment=&params;
 HANDLE out=(HANDLE)55;
 assert(mcd_enabled(L"MADEIRA_MCD_TOKEN_GUARD"));
 assert(!NtOpenThreadTokenEx(NULL,8,1,7,&out)&&out==(HANDLE)42&&attrs==7&&copies==2);
 denied=5;assert(NtOpenThreadToken(NULL,8,0,&out)==5&&!out&&copies==3);
 denied=0;assert(NtOpenThreadToken(NULL,8,0,NULL)==STATUS_ACCESS_VIOLATION&&opens==2);
 failcopy=6;assert(NtOpenThreadToken(NULL,8,0,&out)==STATUS_ACCESS_VIOLATION&&closed==1&&!out);
 disabled=1;assert(!NtOpenThreadToken(NULL,8,0,&out)&&copies==6);
 disabled=0;name[9]='Z';assert(!mcd_enabled(L"MADEIRA_MCD_TOKEN_GUARD"));
 assert(!NtOpenThreadToken(NULL,8,0,&out)&&copies==6&&opens==5);
 HANDLE proc=(HANDLE)123;
 assert(!NtOpenProcessToken(proc,8,&out)&&copies==6&&process_calls==1);
 name[9]='D';assert(mcd_enabled(L"MADEIRA_MCD_TOKEN_GUARD"));
 disabled=1;assert(!NtOpenProcessTokenEx(proc,8,2,&out)&&copies==6&&attrs==2);
 disabled=0;failcopy=7;
 assert(NtOpenProcessToken(proc,8,&out)==STATUS_ACCESS_VIOLATION&&process_calls==2);
 failcopy=0;
 assert(!NtOpenProcessTokenEx(proc,8,9,&out)&&attrs==9&&out==(HANDLE)42&&copies==9);
 denied=5;assert(NtOpenProcessToken(proc,8,&out)==5&&!out&&copies==10);
 denied=0;failcopy=12;
 assert(NtOpenProcessToken(proc,8,&out)==STATUS_ACCESS_VIOLATION&&closed==2&&!out);
 assert(process_calls==5&&opens==5);
 ULONG val=99; PVOID base=NULL;SIZE_T size=4096;
 #define protect(h,p) NtProtectVirtualMemory(h,&base,&size,2,p)
 failcopy=0;
 assert(!protect(NtCurrentProcess(),&val)&&val==4&&native_out!=&val&&protects==1);
 failcopy=copies+1;val=33;
 assert(protect(NtCurrentProcess(),&val)==STATUS_ACCESS_VIOLATION&&val==33&&protects==2);
 short_copy=1;
 assert(protect(NtCurrentProcess(),&val)==STATUS_ACCESS_VIOLATION&&protects==3);
 short_copy=0;protect_error=1;
 int prev=copies;
 assert(protect(NtCurrentProcess(),&val)==55&&val==33&&copies==prev);
 protect_error=2;
 assert(protect(NtCurrentProcess(),&val)==56&&val==4);
 protect_error=0;
 assert(protect(NtCurrentProcess(),NULL)==STATUS_ACCESS_VIOLATION&&protects==5);
 assert(!protect(proc,&val)&&native_out==&val);
 disabled=1;assert(!protect(NtCurrentProcess(),&val)&&native_out==&val);
 disabled=0;name[9]='Z';assert(!protect(NtCurrentProcess(),&val)&&native_out==&val);
 name[9]='D';
 unsigned char target[8]={0xaa,0xbb,0xcc,0xdd,0xee,0xff,0x99,0x55};
 ULONG *unaligned=(ULONG*)(target+1);
 peb.ImageBaseAddress=(void*)((uintptr_t)unaligned-0x4f020c5);
 int before=protects;
 failcopy=copies+1;
 assert(!protect(NtCurrentProcess(),unaligned)&&protects==before+1);
 ULONG actual=0;memcpy(&actual,target+1,4);
 assert(actual==4&&target[0]==0xaa&&target[5]==0xff);
 failcopy=copies+1;
 assert(protect(NtCurrentProcess(),&val)==STATUS_ACCESS_VIOLATION);
 failcopy=copies+1;protect_error=2;
 assert(protect(NtCurrentProcess(),unaligned)==56);
 disabled=2;protect_error=0;failcopy=copies+1;
 assert(protect(NtCurrentProcess(),unaligned)==STATUS_ACCESS_VIOLATION);
 disabled=0;failcopy=0;
 WCHAR suffix[]=L"C:\\bad\\OtherDungeons-Win64-Shipping.exe";
 params.ImagePathName=(UNICODE_STRING){sizeof(suffix)-2,0,suffix};
 assert(!mcd_enabled(L"MADEIRA_MCD_TOKEN_GUARD"));
 puts("PASS unaligned result delivery, adjacent bytes, wrong slot, failed protection, no retry");
 puts("PASS protection guard, no retries, failure handling, short copy, cross-process bypass");
 puts("PASS name scope, opt-out, all four APIs, attributes, server failure, bad clear, failed result, cleanup");
}
''', '-fshort-wchar')

# Run the actual two-pass control flow with fake host and registry providers.
login_gate = between(cred, "static BOOL mcd_registry_fallback(", "\n#endif")
host = cred[cred.index("static DWORD host_enumerate_credentials("):]
missing = between(host, "    if (mgr == INVALID_HANDLE_VALUE)", "    size = FIELD_OFFSET")
enumerate_w = between(cred, "BOOL WINAPI CredEnumerateW(", "\n}") + "\n}"
run(r'''
#include <assert.h>
#include <stdlib.h>
#include <stdio.h>
#include <wchar.h>
#define MAX_PATH 260
#define ARRAY_SIZE(a) (sizeof(a)/sizeof(a[0]))
#define wcsicmp wcscasecmp
#define TRUE 1
#define FALSE 0
#define ERROR_SUCCESS 0
#define ERROR_FILE_NOT_FOUND 2
#define ERROR_NOT_SUPPORTED 50
#define ERROR_NOT_FOUND 1168
#define ERROR_INVALID_FLAGS 1004
#define ERROR_NO_SUCH_LOGON_SESSION 1312
#define ERROR_OUTOFMEMORY 14
#define INVALID_HANDLE_VALUE -1
#define KEY_SIZE 8
#define WINAPI
#define TRACE(...)
#define WARN(...)
#define RegQueryInfoKeyW(a,b,c,d,e,n,...) (*(n)=1,0)
#define open_cred_mgr_key(...) 0
#define RegCloseKey(k) ((void)0)
#define get_cred_mgr_encryption_key(...) 0
typedef int BOOL,HKEY;
typedef unsigned DWORD;
typedef unsigned char BYTE;
typedef wchar_t WCHAR,*LPWSTR;
typedef const WCHAR *LPCWSTR;
typedef void *PCREDENTIALW;
static int game=1, optout, host_error=2, calls, matches=1, registry_error, last;
#define GetModuleFileNameW(a,b,c) (wcscpy(b,game?L"C:\\DUNGEONS-Win64-Shipping.exe":L"C:\\Other.exe"),wcslen(b))
#define GetEnvironmentVariableW(a,b,c) (optout?(b[0]='0',1):0)
#define GetLastError() host_error
#define SetLastError(x) (last=(x))
#define registry_enumerate_credentials(a,b,c,d,e,f,g,h,i) (*(i)=matches,registry_error)
''' + login_gate + r'''
static DWORD host_enumerate_credentials(LPCWSTR f, PCREDENTIALW *c, char *buf,
                                         DWORD *len, DWORD *count, BOOL *missing) {
    DWORD ret;
    int mgr=host_error ? INVALID_HANDLE_VALUE : 1;
    calls++;
''' + missing + r'''
    return 0;
}
''' + enumerate_w + r'''
static void check(int expected, int expected_calls) {
    DWORD count;
    PCREDENTIALW *result=NULL;
    calls=last=0;
    int ok=CredEnumerateW(NULL,0,&count,&result);
    assert(ok==(expected==0) && calls==expected_calls && last==expected);
    if(ok) assert(count==matches);
    free(result);
}
int main(void) {
    check(0,1);
    matches=0;check(ERROR_NOT_FOUND,1);
    matches=1;registry_error=5;check(5,0);
    registry_error=0;host_error=5;check(5,1);
    host_error=2;game=0;check(2,1);
    game=1;optout=1;check(2,1);
    optout=0;host_error=0;check(0,2);
    puts("PASS registry-only enumeration, empty store, errors, opt-out, other programs, host pass");
}
''', '-D__arm64ec__=1')

# Oversized complete draw summaries must preserve every byte. Ordinary
# overflows must retain Wine's original error handling.
append = between(thread, "static int append_output(", "\n}") + "\n}"
output = between(thread, "int __cdecl __wine_dbg_output(", "\n}") + "\n}"
run(r'''
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <setjmp.h>
#define __cdecl
#define ERR_(x) ignored
#define ignored(...)
#define min(a,b) ((a)<(b)?(a):(b))
#define mcd_enabled(opt) enabled
#define RtlRaiseStatus(x) longjmp(raised,1)
static int enabled=1;
static jmp_buf raised;
struct debug_info { unsigned int str_pos,out_pos; char strings[1020],output[1020]; };
static struct debug_info buf;
#define get_info() (&buf)
static char result[4096];
static size_t n;
static void __wine_dbg_write(const char *p, unsigned int len) {
    if(enabled) assert(len<1020);
    assert(n+len<sizeof(result));memcpy(result+n,p,len);n+=len;
}
''' + append + output + r'''
int main(void) {
    char line[1130];
    memset(line,'X',1128);memcpy(line,"[draw-cost]",11);
    line[1128]='\n';line[1129]=0;
    __wine_dbg_output("prefix ");
    assert(__wine_dbg_output(line)==1129);
    assert(n==1136 && !memcmp(result,"prefix ",7) && !memcmp(result+7,line,1129));
    assert(!buf.out_pos);
    enabled=0;n=0;
    if(!setjmp(raised)){__wine_dbg_output(line);assert(0);}
    puts("PASS long draw summary and unmodified non-game overflow handling");
}
''', '-D__arm64ec__=1')
