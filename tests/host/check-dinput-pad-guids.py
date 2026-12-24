#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DINPUT_PAD_GUIDS: DirectInput opens the pad by GUID_Joystick and by its product GUID too."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s, d = read('wine/dlls/dinput/joystick_ios.c'), read('wine/dlls/dinput/dinput.c')
new = 'BOOL ios_joystick_matches(' in s
code = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL, HRESULT; typedef unsigned DWORD;
typedef struct { unsigned Data1; unsigned short Data2, Data3; unsigned char Data4[8]; } GUID;
typedef struct { DWORD dwSize; GUID guidInstance, guidProduct; } DIDEVICEINSTANCEW;
#define TRUE 1
#define FALSE 0
#define SUCCEEDED(h) ((h) >= 0)
#define DIERR_DEVICENOTREG ((HRESULT)0x80040154)
#define MAKELONG(a, b) (((a) & 0xffff) | ((unsigned)(b) << 16))
#define IsEqualGUID(a, b) (!memcmp( a, b, sizeof(GUID) ))
""" + between(s, '#define IOS_JOYSTICK_VID', '\n\n') + r"""
static const GUID ios_joystick_guid = { 0x9e573edc, 0x7734, 0x11d2 }, dinput_pidvid_guid = { 0, 0, 0, { 0, 0, 'P', 'I', 'D', 'V', 'I', 'D' } }, GUID_Joystick = { 0x6F1D2B70, 0xD5A0, 0x11CF };
static int shown; static HRESULT ios_joystick_enum_device( DWORD t, DWORD f, DIDEVICEINSTANCEW *i, DWORD v, int n ) { return shown ? 0 : DIERR_DEVICENOTREG; }
static void *impl; typedef void *DEV;
static HRESULT ios_joystick_create_device( void *i, const GUID *g, DEV *out ) { return IsEqualGUID( &ios_joystick_guid, g ) ? 1 : DIERR_DEVICENOTREG; }
static HRESULT hid_joystick_refresh_devices(void) { return DIERR_DEVICENOTREG; }
static HRESULT hid_joystick_create_device( void *i, const GUID *g, DEV *out ) { return DIERR_DEVICENOTREG; }
""" + (func(s, 'BOOL ios_joystick_matches( const GUID *guid )') if new else '') + r"""
static int create( const GUID *guid )
{
    HRESULT hr; DEV device; if (0) ;
""" + between(d, '    else if (IsEqualGUID( &ios_joystick_guid, guid ))' if not new else '    else if (ios_joystick_matches( guid ))', '\n    if (FAILED(hr)) return hr;') + r"""
    return hr == 1;
}
int main(void)
{
    GUID product = dinput_pidvid_guid, other = { 5 }; product.Data1 = MAKELONG( IOS_JOYSTICK_VID, IOS_JOYSTICK_PID );
    for (shown = 1; shown >= 0; shown--) printf( "%d%d%d%d ", create( &ios_joystick_guid ), create( &GUID_Joystick ), create( &product ), create( &other ) );
    puts( "" ); return 0;
}
"""
run(code, ((None, '', '1110 1000', 'unset: the pad opens by instance, by GUID_Joystick and by product; a hidden pad and another device do not'),
           ('0', '', '1000 1000', '0: by instance only, as before')), 'MADEIRA_DINPUT_PAD_GUIDS')
sys.exit(bool(bad))
