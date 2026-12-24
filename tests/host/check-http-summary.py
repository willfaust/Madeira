#!/usr/bin/env python3
"""Always-on [http] response summary (winhttp read_reply); no Wine runs.

Forza Horizon 6 resolves every Xbox Live / Horizon Life hostname
(xsts.auth.xboxlive.com, achievements.xboxlive.com, userpresence, peoplehub,
rta, gameservices.fh6.forzamotorsport.net, playfabapi) but the only evidence in
a WINEDEBUG=-all log is the ws2_32 [dns] lines. DNS proves the title TRIES to
sign in; it says nothing about whether the exchange succeeded. That gap is why
"Xbox Live verified" was never actually established.

The fix is one line per completed response, printed from read_reply() -- the
single function every HTTP response for every handle passes through. This check
pins the ways that can silently degrade into uselessness:

1. the print must live in read_reply(), not in a caller, or it covers only the
   paths somebody remembered to instrument;
2. the host and verb must come from the request/connect structs, or the line
   cannot be attributed to a service;
3. the query string must be stripped. The sign-in paths carry OAuth/XSTS
   material in the query, and a diagnostic that writes live tokens into a
   user's log is worse than no diagnostic at all.

The change reaches the tree as a patch, so this validates whichever form is
present: the applied source when the hunk is in the Wine checkout, otherwise the
patch text itself. Both paths assert the same invariants, so the check is
meaningful in a checkout that has not applied the patch and strictly stronger in
one that has.
"""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[2]
WINE_SRC = root / 'wine/dlls/winhttp/request.c'
PATCHES = [
    root / 'patches/wine-http-response-summary.patch',
    root / 'build/wine-patches/0003-winhttp-http-response-summary.patch',
]

MARKER = '[http] #'
failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


def body_of(src, signature):
    """Brace-balanced body of the function DEFINITION (not the prototype)."""
    m = re.search(re.escape(signature) + r'\s*\{', src)
    if not m:
        raise AssertionError(f"no definition found for {signature}")
    brace = m.end() - 1
    depth = 0
    for i in range(brace, len(src)):
        if src[i] == '{':
            depth += 1
        elif src[i] == '}':
            depth -= 1
            if depth == 0:
                return src[brace:i]
    raise AssertionError(f"unbalanced braces for {signature}")


def run_checks(region, label):
    """Assert the invariants against a code region (function body or patch additions)."""
    print(f"-- validating {label}")

    check("summary line is present", MARKER in region)
    check("summary is emitted in exactly one place", region.count(MARKER) == 1,
          f"found {region.count(MARKER)} occurrences")
    check("host is taken from the connect hostname",
          'request->connect->hostname' in region)
    check("verb is taken from the request", 'request->verb' in region)
    check("status is the parsed status_code", 'debugstr_w( status_code )' in region)

    # No credential material may reach the log.
    check("query string is stripped before printing",
          "strchr( path_a, '?' )" in region)
    if MARKER in region and "strchr( path_a, '?' )" in region:
        check("query strip precedes the print",
              region.index("strchr( path_a, '?' )") < region.index(MARKER))

    # Truncated conversions must not run past their buffers.
    check("conversion buffers are force-terminated",
          'host_a[sizeof(host_a) - 1] = 0' in region and
          'path_a[sizeof(path_a) - 1] = 0' in region)

    # read_reply can run on several threads at once.
    check("request counter is interlocked",
          'InterlockedIncrement( &http_resp_total )' in region)

    # Must not disturb the protocol: printed after the 100-Continue loop so
    # interim responses are not reported as real ones. A missing loop is itself
    # a failure - that is the mutant that reports "100" as a final status.
    _loop = 'while (!wcscmp( status_code, L"100" ))'
    check("the 100-Continue loop still exists", _loop in region)
    if _loop in region and MARKER in region:
        check("printed after the 100-Continue loop",
              region.index(_loop) < region.index(MARKER))
    if MARKER in region:
        check("process_header still follows the print",
              'process_header( request, L"Status"' in region and
              region.index(MARKER) < region.index('process_header( request, L"Status"'))


def find_patch():
    for p in PATCHES:
        if p.is_file():
            return p
    return None


src = WINE_SRC.read_text() if WINE_SRC.is_file() else ""
if MARKER in src:
    # Applied: assert against the real function body.
    run_checks(body_of(src, 'static DWORD read_reply( struct request *request )'),
               'the applied read_reply() in the Wine checkout')
else:
    # Not applied: assert the patch will introduce the same invariants.
    patch = find_patch()
    check("a patch carrying the summary exists", patch is not None,
          "looked for " + ", ".join(str(p.relative_to(root)) for p in PATCHES))
    if patch is not None:
        text = patch.read_text()
        # Reconstruct the hunk's post-image: additions plus context, dropping
        # only removed lines. Validating additions alone would miss the context
        # the print has to stay after (the 100-Continue loop, process_header).
        added = [l[1:] for l in text.splitlines()
                 if (l.startswith('+') and not l.startswith('+++'))
                 or (l.startswith(' ') and not l.startswith('---'))]
        region = "\n".join(added)

        # The hunk must land inside read_reply(); git writes the enclosing
        # function into the @@ header, so this is the choke-point claim itself,
        # checkable without applying anything.
        hunk_headers = re.findall(r'^@@[^@]*@@(.*)$', text, re.M)
        check("hunk is anchored inside read_reply()",
              any('read_reply' in h for h in hunk_headers),
              f"headers: {hunk_headers}")
        check("patch touches only winhttp/request.c",
              set(re.findall(r'^\+\+\+ b/(\S+)', text, re.M)) == {'dlls/winhttp/request.c'})

        run_checks(region, str(patch.relative_to(root)))

if failures:
    print(f"\n{len(failures)} check(s) failed")
    raise SystemExit(1)
print("\nall checks passed")
