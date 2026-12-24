#!/usr/bin/env python3
"""webview2-no-sandbox: env.MADEIRA_WEBVIEW2_NO_SANDBOX=1 adds --no-sandbox to every
msedgewebview2.exe start that lacks it; any other value adds nothing; no Wine runs.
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
call = 'webview2_wants_no_sandbox( getenv( "MADEIRA_WEBVIEW2_NO_SANDBOX" ),'
assert create.index(call) < startup
assert '[webview2-no-sandbox] env.MADEIRA_WEBVIEW2_NO_SANDBOX=1: appended --no-sandbox' in create

code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned short WCHAR;
'''
code += function(source, 'static int ios_image_name_is(')
code += function(source, 'static int sc_switch_end(')
code += function(source, 'static int webview2_wants_no_sandbox(')
code += r'''
static WCHAR in[2][300];
static int w( int slot, const char *s )
{
    int i;
    for (i = 0; s[i]; i++) in[slot][i] = (unsigned char)s[i];
    in[slot][i] = 0;
    return i;
}
static int wv2( const char *env, const char *image, const char *cl )
{
    int il = w( 0, image ), cll = w( 1, cl );
    return webview2_wants_no_sandbox( env, in[0], il, in[1], cll );
}
#define FAIL(m) do { fprintf( stderr, "%s\n", m ); return 1; } while (0)
int main( void )
{
    static const char helper[] = "C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win64\\steamwebhelper.exe";
    static const char browser[] = "\"steamwebhelper.exe\" -lang=en_US -cachedir=x --single-process";
    static const char edge[] = "C:\\Program Files (x86)\\Microsoft\\EdgeWebView\\Application\\153.0.4234.46\\msedgewebview2.exe";

    if (wv2( NULL, edge, "msedgewebview2.exe --embedded-browser-webview=1" )) FAIL( "unset MADEIRA_WEBVIEW2_NO_SANDBOX added --no-sandbox" );
    if (wv2( "0", edge, "msedgewebview2.exe" ) || wv2( "", edge, "msedgewebview2.exe" ) || wv2( "10", edge, "msedgewebview2.exe" ) ||
        wv2( "yes", edge, "msedgewebview2.exe" ))
        FAIL( "a value other than 1 added --no-sandbox" );
    if (!wv2( "1", edge, "\"msedgewebview2.exe\" --embedded-browser-webview=1" )) FAIL( "the browser did not get --no-sandbox" );
    if (!wv2( "1", edge, "\"msedgewebview2.exe\" --type=renderer --lang=en-US" )) FAIL( "a child did not get --no-sandbox" );
    if (!wv2( "1", "C:\\X\\MSEDGEWEBVIEW2.EXE", "x" )) FAIL( "upper-case image not handled" );
    if (wv2( "1", edge, "msedgewebview2.exe --no-sandbox --type=gpu-process" )) FAIL( "--no-sandbox added twice" );
    if (!wv2( "1", edge, "msedgewebview2.exe --no-sandboxing" )) FAIL( "--no-sandboxing taken for --no-sandbox" );
    if (wv2( "1", "C:\\x\\msedge.exe", "msedge.exe" ) || wv2( "1", "C:\\Battle.net\\Battle.net.exe", "Battle.net.exe" ) ||
        wv2( "1", helper, browser ))
        FAIL( "another image got --no-sandbox" );
    return 0;
}
'''

with tempfile.TemporaryDirectory(prefix='madeira-webview2-no-sandbox-') as directory:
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
print('PASS: MADEIRA_WEBVIEW2_NO_SANDBOX=1 adds --no-sandbox only to msedgewebview2.exe starts that lack it; off by default')
