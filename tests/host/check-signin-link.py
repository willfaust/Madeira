#!/usr/bin/env python3
"""roblox-browser-signin: Roblox Studio's "Log In via Browser" and the way back.

Runs the production signin_link_valid (wine/dlls/shell32/shlexec.c) on good and bad links, and checks by text that the
app, shell32 and the log redaction agree on the scheme, the file and the off switch. Needs python3 and a C compiler."""
import os, pathlib, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
shell = (root / "wine/dlls/shell32/shlexec.c").read_text(errors="replace")
app = (root / "app/Madeira/WineProcessBridge.m").read_text()
ntdll = (root / "wine/dlls/ntdll/signal_arm64ec.c").read_text(errors="replace")
redact = (root / "build/madeira_redact.h").read_text()
catalog = (root / "app/Madeira/ConfigCatalog.generated.swift").read_text()
start = shell.index("static BOOL signin_link_valid(")
func = shell[start:shell.index("\n}\n", start) + 3]
harness = r"""
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdlib.h>
typedef int BOOL; typedef unsigned int DWORD;
#define TRUE 1
#define FALSE 0
#define _strnicmp strncasecmp
#define SIGNIN_SCHEME "roblox-studio-auth:"
""" + func + r"""
int main(void)
{
    static const struct { const char *link; BOOL want; } cases[] = {
        { "roblox-studio-auth:/?code=AbC_12-x%2Fy%3D&state=eyJwaWQiOiIyODgi", TRUE },
        { "ROBLOX-STUDIO-AUTH:/?code=a", TRUE },
        { "roblox-studio-auth:", FALSE },
        { "roblox-studio-aut", FALSE },
        { "roblox-studio-auth:/?a\" -other", FALSE },
        { "roblox-studio-auth:/? b", FALSE },
        { "roblox-studio-auth:/?\n", FALSE },
        { "roblox-studio-auth:/?\xc3\xa9", FALSE },
        { "https://www.roblox.com/", FALSE },
        { "", FALSE },
    };
    unsigned i, bad = 0;
    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++)
        if (signin_link_valid( cases[i].link, strlen( cases[i].link ) ) != cases[i].want)
        {
            printf( "FAIL %s\n", cases[i].link );
            bad++;
        }
    return bad != 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    c, exe = os.path.join(d, "h.c"), os.path.join(d, "h")
    pathlib.Path(c).write_text(harness)
    subprocess.run(["cc", "-std=gnu99", "-Wall", "-Werror", "-fsanitize=address,undefined", "-o", exe, c], check=True)
    subprocess.run([exe], check=True)

assert 'L"C:\\\\madeira-signin-link.txt"' in shell and '%s/drive_c/madeira-signin-link.txt' in app, "one file name"
assert '@"roblox-studio-auth"' in app and 'callbackURLScheme:kSignInScheme' in app
assert app.index("if (signin_is_page(target))") < app.index("static int opened;"), "before the 3-page limit"
assert 'getenv("MADEIRA_SIGNIN_LINK")' in app and 'L"MADEIRA_SIGNIN_LINK"' in shell, "one off switch"
assert '#import <AuthenticationServices/AuthenticationServices.h>' in app
execute = shell[shell.index("static UINT_PTR SHELL_ExecuteW("):]
assert execute.index("signin_link_wait( lpCmd )") < execute.index("CreateProcessAsUserW("), "the wait starts first"
assert execute.index("else if (signin)") < execute.index("else if ((retval = GetLastError()) >= 32)")
assert '"studioauth"' in redact and 'strstr( out, "roblox-studio-auth:" )' in ntdll, "the answer stays out of the log"
assert 'key: "env.MADEIRA_SIGNIN_LINK"' in catalog
print("PASS: roblox-browser-signin")
