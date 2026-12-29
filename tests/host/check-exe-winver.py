#!/usr/bin/env python3
"""exe-winver: compiles the real parse_program_version / version tables out of wine/dlls/ntdll/version.c and runs them.
usage: check-exe-winver.py [tree]   needs x86_64-w64-mingw32-gcc and wine64"""
import re, subprocess, sys, tempfile, os, pathlib
tree = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
src = (tree/'wine/dlls/ntdll/version.c').read_text()
def cut(a, b):
    i = src.index(a); return src[i:src.index(b, i)]
tables = cut('typedef enum', 'static const char *wine_get') if 'static const char *wine_get' in src else None
i = src.index('typedef enum'); j = src.index('/* initialized to null so that we crash', i)
tables = src[i:j]
fn = cut('static BOOL parse_program_version', '\n}\n') + '\n}\n'
vi = cut('void version_init(void)', '\n}\n')
assert vi.index('parse_program_version( appname )') < vi.index('L"Software\\\\Wine"'), 'env must win over the registry'
code = r'''
#include <windows.h>
#include <winternl.h>
#include <stdio.h>
#undef ERR
#define ERR(...) (void)0
#define debugstr_w(x) ""
#define ARRAY_SIZE(a) (sizeof(a)/sizeof(a[0]))
typedef NTSTATUS (WINAPI *Q)(PVOID,UNICODE_STRING*,UNICODE_STRING*);
static NTSTATUS q(PVOID e,UNICODE_STRING*n,UNICODE_STRING*v){return ((Q)(void*)GetProcAddress(GetModuleHandleA("ntdll"),"RtlQueryEnvironmentVariable_U"))(e,n,v);}
#define RtlQueryEnvironmentVariable_U q
#define RtlInitUnicodeString(s,t) ((s)->Buffer=(WCHAR*)(t),(s)->Length=2*wcslen(t),(s)->MaximumLength=(s)->Length+2)
''' + tables + '\nstatic const RTL_OSVERSIONINFOEXW *current_version;\n' + fn + r'''
static int t(const WCHAR*env,const WCHAR*app,int want,unsigned maj,unsigned min){
 SetEnvironmentVariableW(L"MADEIRA_EXE_WINVER",env); current_version=&VersionData[WIN10]; int r=parse_program_version(app);
 int ok=r==want&&current_version->dwMajorVersion==maj&&current_version->dwMinorVersion==min;
 printf("%s  [%ls] %ls -> %d, %lu.%lu\n",ok?"ok  ":"FAIL",env?env:L"unset",app,r,current_version->dwMajorVersion,current_version->dwMinorVersion);return !ok;}
int main(void){int f=0; WCHAR big[600]; int i; for(i=0;i<599;i++)big[i]='a'; big[599]=0;
 f+=t(L"EpicWebHelper.exe=win8",L"EpicWebHelper.exe",1,6,2);
 f+=t(L"EpicWebHelper.exe=win8",L"epicwebhelper.EXE",1,6,2);
 f+=t(L"EpicWebHelper.exe=win8",L"Dungeons-Win64-Shipping.exe",0,10,0);
 f+=t(L"EpicWebHelper.exe=win8",L"NotEpicWebHelper.exe",0,10,0);
 f+=t(L"a b.exe = win7 ; EpicWebHelper.exe = win8 ",L"a b.exe",1,6,1);
 f+=t(L"a b.exe = win7 ; EpicWebHelper.exe = win8 ",L"EpicWebHelper.exe",1,6,2);
 f+=t(NULL,L"EpicWebHelper.exe",0,10,0); f+=t(L"0",L"EpicWebHelper.exe",0,10,0); f+=t(L"",L"EpicWebHelper.exe",0,10,0);
 f+=t(L"EpicWebHelper.exe=win99",L"EpicWebHelper.exe",0,10,0); f+=t(L";;=;EpicWebHelper.exe",L"EpicWebHelper.exe",0,10,0);
 f+=t(big,L"EpicWebHelper.exe",0,10,0); printf(f?"FAIL\n":"PASS\n"); return f;}
'''
d = tempfile.mkdtemp(); c = os.path.join(d,'t.c'); open(c,'w').write(code)
subprocess.check_call(['x86_64-w64-mingw32-gcc','-w','-O1','-fms-extensions',c,'-o',d+'/t.exe'])
wine = '/usr/lib/wine/wine64' if os.path.exists('/usr/lib/wine/wine64') else 'wine64'
env = {'HOME':d,'PATH':os.environ['PATH'],'WINEPREFIX':os.environ.get('TEST_PREFIX', d+'/p'),'WINEDEBUG':'-all'}
r = subprocess.run([wine,d+'/t.exe'],env=env,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True,timeout=90)
print(r.stdout); sys.exit(0 if 'PASS' in r.stdout else 1)
