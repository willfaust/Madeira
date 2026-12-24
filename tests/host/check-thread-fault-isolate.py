#!/usr/bin/env python3
"""thread-fault-isolate: the name list rule, where the check sits, and that it is off without a line."""
import re, subprocess, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
s = (root / 'wine/dlls/kernelbase/debug.c').read_text()
fn = s[s.index('/* thread-fault-isolate-pure-begin */'):s.index('/* thread-fault-isolate-pure-end */')]
C = '''#include <wchar.h>
#include <assert.h>
typedef int BOOL; typedef wchar_t WCHAR;
#define TRUE 1
#define FALSE 0
''' + fn + '''
static BOOL t(const wchar_t *l, const wchar_t *n) { return isolate_name_listed(l, n, wcslen(n)); }
int main(void) {
    assert(t(L"GfeSDK.dll", L"gfesdk.DLL")); assert(t(L"a.dll, GfeSDK.dll ,b.dll", L"GfeSDK.dll")); assert(t(L",,b.dll", L"b.dll"));
    assert(!t(L"GfeSDK.dll", L"GfeSDK")); assert(!t(L"GfeSDK.dll", L"xGfeSDK.dll")); assert(!t(L"", L"GfeSDK.dll")); assert(!t(L" , ", L""));
    assert(!t(L"GfeSDK.dll", L"TekkenGame-Win64-Shipping.exe"));
    return 0;
}'''
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(C)
    subprocess.run(['cc', '-Wall', '-Werror', d + '/t.c', '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True)
body = s[s.index('static void isolate_faulting_thread('):]
body = body[:body.index('\n}\n')]
assert body.index("!isolate_list[0]") < body.index('RtlExitUserThread')
for guard in ('STATUS_STACK_OVERFLOW', 'OwningThread', 'LDR_IMAGE_IS_DLL'):
    assert guard in body, guard
ueh = s[s.index('LONG WINAPI UnhandledExceptionFilter('):]
assert ueh.index('if (!debug_port)') < ueh.index('isolate_faulting_thread( rec )') < ueh.index('CONTROL_C_EXIT')
print('PASS: only a listed DLL\'s own thread is ended, and nothing without a line')
