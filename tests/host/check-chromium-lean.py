#!/usr/bin/env python3
"""chromium-lean: env.MADEIRA_CHROMIUM_LEAN = 1 refuses a Chromium game's crash reporter processes and adds
--in-process-gpu to an NW.js game's own command line; unset, empty or 0 changes nothing.

Command lines as in Tunnel Escape's 0.2.221 player log. Compiles the production functions from
build/ntdll-unix/process_ios.c (ios_webhelper_crashpad_allowed too, which shares the matcher), and checks the
call site and the app's half by text. No Wine runs. Needs python3 and a C compiler (AddressSanitizer/UBSan).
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
gate = create.index('chromium_lean_refuses( getenv( "MADEIRA_CHROMIUM_LEAN" )')
assert create.rindex('"steamwebhelper.exe"', 0, gate) > gate - 250, "Steam's web helper keeps its own rules"
assert gate < create.index('create_startup_info( attr.ObjectName'), 'refused before anything of the child exists'
assert 'return STATUS_ACCESS_DENIED;' in create[gate:gate + 600]

library = (root / 'app/Madeira/Library.swift').read_text()
lean = library[library.index('    var chromiumLean: Bool {'):]
lean = lean[:lean.index('\n    }\n')]
assert '"nw.dll"' in lean and '"env.MADEIRA_CHROMIUM_LEAN"' in lean and '== "1"' in lean
arguments = library[library.index('    var programArguments: String {'):]
arguments = arguments[:arguments.index('\n    }\n')]
assert 'if chromiumLean, !own.lowercased().contains("--in-process-gpu") {' in arguments

code = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned short WCHAR;
'''
for name in ('static int ios_cmdline_is_crashpad(', 'static int ios_webhelper_crashpad_allowed(',
             'static int chromium_lean_refuses('):
    code += function(source, name)
code += r'''
static int is( int lean, const char *env, const char *s )   /* exact size, no NUL: a read past the end is an ASan error */
{
    int i, r, n = (int)strlen( s );
    WCHAR *w = malloc( n * 2 + !n );
    for (i = 0; i < n; i++) w[i] = (unsigned char)s[i];
    if (env) setenv( "MADEIRA_STEAM_ALLOW_CRASHPAD", env, 1 ); else unsetenv( "MADEIRA_STEAM_ALLOW_CRASHPAD" );
    r = lean ? chromium_lean_refuses( env, w, n ) : ios_webhelper_crashpad_allowed( w, n );
    free( w );
    return r;
}
#define EXE "\"C:\\itch\\TUNNEL ESCAPE FE.exe\""
int main( void )
{
    static const char * const no[] = {
        "", EXE, "--type=", EXE " --in-process-gpu", EXE " --type=gpu-process --no-sandbox",
        EXE " --type=utility --utility-sub-type=network.mojom.NetworkService", EXE " --type=renderer --no-sandbox",
        EXE " --type=crashpad-handler2", EXE " --type=crashpad", EXE " x--type=crashpad-handler",
        EXE " --type=renderer --type=crashpad-handler",
    };
    static const char * const yes[] = {
        EXE " --type=crashpad-handler \"--user-data-dir=C:\\users\\x\" --monitor-self --monitor-self-argument=--type",
        EXE " --type=crashpad-handler --no-periodic-tasks", EXE " \"--type=crashpad-handler\"",
        EXE " --type=crashpad-handler",
    };
    unsigned int i;
    int lean;
    for (lean = 0; lean < 2; lean++)
    {
        for (i = 0; i < sizeof(no) / sizeof(*no); i++) assert( !is( lean, "1", no[i] ) );
        for (i = 0; i < sizeof(yes) / sizeof(*yes); i++)
            assert( is( lean, "1", yes[i] ) && !is( lean, NULL, yes[i] ) && !is( lean, "", yes[i] ) && !is( lean, "0", yes[i] ) );
    }
    puts( "PASS: chromium-lean" );
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    c, exe = Path(d) / 'lean.c', Path(d) / 'lean'
    c.write_text(code)
    subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-Wall', '-Wextra', '-Werror',
                    '-fsanitize=address,undefined', '-g', str(c), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
