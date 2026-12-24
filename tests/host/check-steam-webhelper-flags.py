#!/usr/bin/env python3
"""steam-webhelper-flags: env.MADEIRA_STEAM_CEF_FLAGS adds its switches to Steam's web
helper browser process only (not --type= children, not other images); unset, empty
or 0 adds nothing; no Wine runs.
Compiles the production function from build/ntdll-unix/process_ios.c and checks the
call site textually (before the child's startup info is built).
Needs python3 and a C compiler (AddressSanitizer/UBSan when available).
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'build/ntdll-unix/process_ios.c').read_text()


def function(text, signature):
    start = text.index(signature)
    return text[start:text.index('\n}', start) + 2] + '\n'


create = function(source, 'NTSTATUS WINAPI NtCreateUserProcess(')
startup = create.index('create_startup_info( attr.ObjectName')
call = 'steam_webhelper_extra_flags( getenv( "MADEIRA_STEAM_CEF_FLAGS" ),'
# after Steam's own --single-process injection, before the startup info copies the command line
assert create.index('steamwebhelper: injected --single-process') < create.index(call) < startup
assert '[steam-cef-flags] env.MADEIRA_STEAM_CEF_FLAGS: appended' in create

code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned short WCHAR;
'''
code += function(source, 'static int ios_image_name_is(')
code += function(source, 'static int sc_switch_end(')
code += function(source, 'static const char *steam_webhelper_extra_flags(')
code += r'''
static WCHAR in[2][300];
static int w( int slot, const char *s )
{
    int i;
    for (i = 0; s[i]; i++) in[slot][i] = (unsigned char)s[i];
    in[slot][i] = 0;
    return i;
}
static const char *steam( const char *env, const char *image, const char *cl )
{
    int il = w( 0, image ), cll = w( 1, cl );
    return steam_webhelper_extra_flags( env, in[0], il, in[1], cll );
}
#define FAIL(m) do { fprintf( stderr, "%s\n", m ); return 1; } while (0)
int main( void )
{
    static const char helper[] = "C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win64\\steamwebhelper.exe";
    static const char browser[] = "\"steamwebhelper.exe\" -lang=en_US -cachedir=x --single-process";
    static const char gpu_off[] = "--disable-gpu --disable-gpu-compositing";
    const char *r;

    if (steam( NULL, helper, browser )) FAIL( "unset MADEIRA_STEAM_CEF_FLAGS added switches" );
    if (steam( "", helper, browser ) || steam( "   ", helper, browser )) FAIL( "empty MADEIRA_STEAM_CEF_FLAGS added switches" );
    if (steam( "0", helper, browser ) || steam( " 0", helper, browser )) FAIL( "MADEIRA_STEAM_CEF_FLAGS=0 added switches" );
    r = steam( gpu_off, helper, browser );
    if (!r || strcmp( r, gpu_off )) FAIL( "browser process did not get the switches" );
    r = steam( "  --disable-gpu", "\\??\\C:\\STEAM\\STEAMWEBHELPER.EXE", browser );
    if (!r || strcmp( r, "--disable-gpu" )) FAIL( "upper-case image / leading blanks not handled" );
    if (steam( gpu_off, helper, "\"steamwebhelper.exe\" --type=renderer --lang=en" )) FAIL( "a --type= child got the switches" );
    if (steam( gpu_off, helper, "\"steamwebhelper.exe\" --type=crashpad-handler" )) FAIL( "the crashpad handler got the switches" );
    if (!steam( gpu_off, helper, "\"steamwebhelper.exe\" --prototype=1" )) FAIL( "--prototype= taken for --type=" );
    if (steam( gpu_off, "C:\\x\\notsteamwebhelper.exe", browser ) || steam( gpu_off, "C:\\Steam\\steam.exe", browser ) ||
        steam( gpu_off, "C:\\x\\steamwebhelper.exe.bak", browser ))
        FAIL( "another image got the switches" );
    return 0;
}
'''

with tempfile.TemporaryDirectory(prefix='madeira-steam-webhelper-flags-') as directory:
    folder = Path(directory)
    src = folder / 'check.c'
    src.write_text(code)
    exe = folder / 'check'
    cc = os.environ.get('CC', 'cc')
    flags = [cc, '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-g', str(src), '-o', str(exe)]
    sanitize = ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
    if subprocess.run(flags[:1] + sanitize + flags[1:], capture_output=True).returncode != 0:
        r = subprocess.run(flags, capture_output=True, text=True)
        assert r.returncode == 0, r.stderr
    r = subprocess.run([str(exe)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
print('PASS: MADEIRA_STEAM_CEF_FLAGS reaches only the web helper browser process; unset, empty or 0 adds nothing')
