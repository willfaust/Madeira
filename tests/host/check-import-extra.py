#!/usr/bin/env python3
"""import-extra: a DLL of the extras folder is found for an import (and for a forward from such a DLL), never by LoadLibrary."""
import pathlib, re, sys
R = pathlib.Path(__file__).resolve().parents[2]
L = (R / 'wine/dlls/ntdll/loader.c').read_text(errors='replace')
A = (R / 'app/Madeira/WineProcessBridge.m').read_text(errors='replace')
bad = []
def ok(c, what):
    print(('ok   ' if c else 'FAIL ') + what)
    if not c: bad.append(what)
fn = L[L.index('static NTSTATUS import_extra( const WCHAR *libname, LPCWSTR load_path, WINE_MODREF **pwm, BOOL system )\n{'):]
fn = fn[:fn.index('\n}\n')]
ok('default_load_path ? default_load_path' in fn, "a program's own imports pass no path: the default one is used")
ok('__arm64ec__' in fn and 'return STATUS_DLL_NOT_FOUND;' in fn, 'only 64-bit x86 programs')
calls = [m.start() for m in re.finditer(r'(?<!NTSTATUS )(?<!is_)import_extra\( ', L)]
ok(len(calls) == 2, 'called from two places only: an import and a forward')
imp = L[L.index('static BOOL import_dll( WINE_MODREF *wm'):]
ok(imp.index('load_dll( load_path, buffer') < imp.index('ios_import_miss( wm') < imp.index('import_extra( buffer'), 'the last thing tried for an import')
fwd = L[L.index('static NTSTATUS find_forwarded_export('):]
ok('is_import_extra( imp ) || import_extra( mod_name' in fwd[:3000], 'a forward only when the DLL itself came from the folder')
ok(L.count('windows\\\\extradll') >= 2 and 'drive_c/windows/extradll' in A, 'the same folder in the loader and in the app')
app = A[A.index('static void madeira_link_import_extra('):]; app = app[:app.index('\n}\n')]
ok('extra_on ||' in app and 'madeira_cfg_off_word(e)' in app and 'removeItemAtPath:dir' in app, 'off line, or all extras on: the folder goes')
ok(A.count('madeira_link_import_extra(') == 2 and A.index('madeira_link_extra_modules(fm, prefix, bundlePath') < A.index('madeira_link_import_extra(fm, prefix, bundlePath'), 'linked once a session')
names = (R / 'build/wine-pe/extra-modules.txt').read_text()
ok('\nicuuc.dll' in names and '\nicu.dll' in names, 'icuuc.dll and icu.dll are extras')
ok('icu.ucnv_open' in (R / 'wine/dlls/icuuc/icuuc.spec').read_text(), 'icuuc.dll forwards to icu.dll')
print('PASS' if not bad else 'FAILED: %d' % len(bad)); sys.exit(bool(bad))
