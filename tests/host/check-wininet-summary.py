#!/usr/bin/env python3
"""Always-on [http-inet] response summary (wininet HTTP_GetResponseHeaders); no Wine runs.

The winhttp summary (ml1438) was live on device with the right SizeOfImage and
still printed ZERO lines for a full Forza Horizon 6 session. The reason is not a
broken instrument, it is the wrong module: Wine's wininet has its OWN HTTP
implementation (dlls/wininet/http.c) and never calls into winhttp. FH6 loads
wininet.dll -- and resolves gameservices.fh6.forzamotorsport.net and
achievements.xboxlive.com -- while producing no winhttp response at all. So
"is online working" needed a second instrument at wininet's own choke point.

That choke point is HTTP_GetResponseHeaders(), the single function every HTTP
response for every handle passes through. This check pins the ways the print can
silently degrade into uselessness, and the ways it can make the log worse than
no log:

1. it must live in HTTP_GetResponseHeaders(), not in a caller, or it covers only
   the paths somebody remembered to instrument;
2. host, verb and path must come from the request/session structs, or the line
   cannot be attributed to a service;
3. the query string must be stripped. Sign-in paths carry OAuth/XSTS material in
   the query, and a diagnostic that writes live tokens into a user's log is
   worse than no diagnostic at all;
4. it must come AFTER the 100-Continue loop. That loop re-enters for an interim
   response, so a print inside it reports "100" as if it were the answer -- the
   exact failure mode that would make a working sign-in look broken.

The change reaches the tree as a patch, so this validates whichever form is
present: the applied source when the hunk is in the Wine checkout, otherwise the
patch text itself. Both paths assert the same invariants.
"""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[2]
WINE_SRC = root / 'wine/dlls/wininet/http.c'
PATCHES = [
    root / 'build/wine-patches/0004-wininet-http-response-summary.patch',
    root / 'patches/wine-wininet-response-summary.patch',
]

MARKER = '[http-inet] #'
SIGNATURE = 'static DWORD HTTP_GetResponseHeaders(http_request_t *request, INT *len)'
CONTINUE_LOOP = 'while (codeHundred);'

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
    check("host is taken from the session host name",
          'request->session->hostName' in region)
    check("verb is taken from the request", 'request->verb' in region)
    check("path is taken from the request", 'request->path' in region)
    # wininet keeps status_code as a DWORD, not the three-character string
    # winhttp parses. Printing a stale string here would report nothing useful.
    check("status is the parsed numeric status_code",
          '(long)request->status_code' in region)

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

    # The response headers can be parsed on more than one thread.
    check("request counter is interlocked",
          'InterlockedIncrement( &http_resp_total )' in region)

    # Must not disturb the protocol: printed after the 100-Continue loop so
    # interim responses are not reported as real ones. A missing loop is itself
    # a failure - that is the mutant that reports "100" as a final status.
    check("the 100-Continue loop still exists", CONTINUE_LOOP in region)
    if CONTINUE_LOOP in region and MARKER in region:
        check("printed after the 100-Continue loop",
              region.rindex(CONTINUE_LOOP) < region.index(MARKER))
    if MARKER in region:
        check("status header processing still follows the print",
              'HTTP_ProcessHeader(request, L"Status", status_code,' in region and
              region.index(MARKER) < region.index('HTTP_ProcessHeader(request, L"Status", status_code,'))


def find_patch():
    for p in PATCHES:
        if p.is_file():
            return p
    return None


src = WINE_SRC.read_text() if WINE_SRC.is_file() else ""
if MARKER in src:
    # Applied: assert against the real function body.
    run_checks(body_of(src, SIGNATURE),
               'the applied HTTP_GetResponseHeaders() in the Wine checkout')
else:
    # Not applied: assert the patch will introduce the same invariants.
    patch = find_patch()
    check("a patch carrying the summary exists", patch is not None,
          "looked for " + ", ".join(str(p.relative_to(root)) for p in PATCHES))
    if patch is not None:
        text = patch.read_text()
        # Reconstruct the hunk's post-image: additions plus context, dropping
        # only removed lines. Validating additions alone would miss the context
        # the print has to stay after (the 100-Continue loop, the header
        # processing that must still run).
        added = [l[1:] for l in text.splitlines()
                 if (l.startswith('+') and not l.startswith('+++'))
                 or (l.startswith(' ') and not l.startswith('---'))]
        region = "\n".join(added)

        # The hunk must land inside HTTP_GetResponseHeaders(); git writes the
        # enclosing function into the @@ header, so this is the choke-point
        # claim itself, checkable without applying anything.
        hunk_headers = re.findall(r'^@@[^@]*@@(.*)$', text, re.M)
        check("hunk is anchored inside HTTP_GetResponseHeaders()",
              any('HTTP_GetResponseHeaders' in h for h in hunk_headers),
              f"headers: {hunk_headers}")
        check("patch touches only wininet/http.c",
              set(re.findall(r'^\+\+\+ b/(\S+)', text, re.M)) == {'dlls/wininet/http.c'})
        # The whole point of the second instrument: it must not be the winhttp
        # file (ml1438) wearing a new tag. A log must be able to say which
        # module produced a line, so the tag has to differ from winhttp's.
        check("the emitted tag is wininet's own, not winhttp's",
              '"[http-inet] #%ld' in text and 'fprintf( stderr, "[http] #' not in text)

        run_checks(region, str(patch.relative_to(root)))

if failures:
    print(f"\n{len(failures)} check(s) failed")
    raise SystemExit(1)
print("\nall checks passed")
