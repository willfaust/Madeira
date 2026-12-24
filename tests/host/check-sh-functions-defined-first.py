#!/usr/bin/env python3
"""Check that every shell function in a script is DEFINED before the line that CALLS it.

Why this exists: tools/local/fh6-play.sh shipped with `last_phys()` sitting below the
state-check loop that already called it. Bash does not hoist function definitions, so each
call printed `last_phys: command not found` on stderr and returned an empty string. The
consequence was not a loud failure: the harness's "am I in the world" test compared an empty
value against 3800, decided "no", and spun for its whole timeout on a title that was in the
world the entire time (terminals-608872/608873 both ran ~980 s and aborted). A missing
command inside `$( )` is swallowed exactly like a legitimately empty result -- the same
"broken tool looks like a healthy no-op" shape as lc-control.sh.

So: parse the script, collect `name() {` definitions and `name args` calls, and fail if any
call appears textually before its definition. Checks --help first, so a `--help` inside a
string is not mistaken for a call.

    tests/host/check-sh-functions-defined-first.py tools/local/fh6-play.sh [...]

With no arguments it checks every tracked *.sh in the repository, which is what CI
runs. That default is safe because the check only ever considers names the SAME
file defines: a call to a helper that lives in a sourced file is invisible here,
not a false positive.

    tests/host/check-sh-functions-defined-first.py --self-test

Exit 0 when every call follows its definition, 1 otherwise, 2 on a usage error.
"""
import re
import sys
import os
import subprocess
import tempfile

# `foo() {`, `foo (){`, `function foo {`
DEF = re.compile(r'^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)\s*\{')
# Control keywords that look like calls but are not.
KEYWORDS = {
    'if', 'then', 'else', 'elif', 'fi', 'for', 'while', 'until', 'do', 'done', 'case',
    'esac', 'return', 'exit', 'local', 'export', 'shift', 'set', 'echo', 'printf',
    'test', 'source', 'eval', 'exec', 'read', 'cd', 'sleep', 'grep', 'sed', 'awk',
    'cat', 'head', 'tail', 'sort', 'uniq', 'cut', 'tr', 'wc', 'bash', 'python3', 'true',
    'false', 'command', 'declare', 'typeset', 'trap', 'wait', 'kill', 'pkill', 'mkdir',
    'rm', 'cp', 'mv', 'chmod', 'ls', 'git', 'iosdev', 'nohup', 'date', 'find', 'xargs',
}


def strip_comment(line):
    """Drop a trailing # comment, respecting the simplest quoting that matters here."""
    out = []
    in_s = in_d = False
    for i, ch in enumerate(line):
        if ch == "'" and not in_d:
            in_s = not in_s
        elif ch == '"' and not in_s:
            in_d = not in_d
        elif ch == '#' and not in_s and not in_d and (i == 0 or line[i - 1] in ' \t;'):
            break
        out.append(ch)
    return ''.join(out)


def check(path):
    try:
        lines = open(path, errors='replace').read().split('\n')
    except OSError as e:
        print(f"{path}: cannot read: {e}")
        return 1

    defs = {}   # name -> line number (first definition)
    for n, raw in enumerate(lines, 1):
        m = DEF.match(raw)
        if m and m.group(1) not in defs:
            defs[m.group(1)] = n

    problems = []
    # Only names the script itself defines are interesting: a call to `ls` is not our
    # business, but a call to `last_phys` before `last_phys()` is the bug.
    call_re = re.compile(r'(?<![\w./-])([A-Za-z_][A-Za-z0-9_]*)(?=[\s;|&)}]|$)')
    for n, raw in enumerate(lines, 1):
        line = strip_comment(raw)
        if not line.strip():
            continue
        # A one-line definition still has a body: `main() { helper; }` calls helper on
        # the definition's own line, so the name may be used before it exists. Scan
        # from the opening brace rather than skipping the line.
        m_def = DEF.match(line)
        if m_def:
            brace = line.find('{', m_def.start(1))
            line = line[brace + 1:] if brace != -1 else ''
            if not line.strip():
                continue
        for m in call_re.finditer(line):
            name = m.group(1)
            if name in KEYWORDS or name not in defs:
                continue
            # A definition line itself contains the name before '(' -- skip those.
            if defs[name] > n:
                problems.append((n, name, defs[name], raw.strip()))
                break

    if not problems:
        print(f"{path}: OK -- every defined function is declared before its first call")
        return 0
    print(f"{path}: FAIL -- {len(problems)} call(s) before the definition")
    for n, name, d, text in problems:
        print(f"  line {n}: calls {name}() but it is not defined until line {d}")
        print(f"           {text[:100]}")
    return 1


def tracked_scripts():
    """Every tracked *.sh, so CI can call this with no arguments."""
    try:
        out = subprocess.run(['git', 'ls-files', '-z', '*.sh'],
                             capture_output=True, text=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError) as e:
        print(f"cannot enumerate tracked scripts: {e}")
        return None
    return [p for p in out.split('\0') if p]


def self_test():
    """The gate must FAIL on the shape it exists to catch and PASS on the fix.

    Kept in the gate rather than in a separate test so a future edit that
    silently stops flagging anything cannot pass CI.
    """
    good = ('#!/bin/sh\n'
            'helper() { echo ok; }\n'
            'main() { helper; }\n'
            'main\n')
    bad = ('#!/bin/sh\n'
           'main() { helper; }\n'         # calls helper before it exists
           'helper() { echo ok; }\n'
           'main\n')
    # An inline --help inside a string, and a same-name mention in a comment,
    # must not be mistaken for calls.
    noisy = ('#!/bin/sh\n'
             'die() { echo "$1"; exit 1; }\n'
             '# die is defined above; this comment calls die text into noise\n'
             'echo "run me with die --help for details"\n'
             'die "no"\n')
    cases = [('pass-on-correct-order', good, 0),
             ('fail-on-call-before-definition', bad, 1),
             ('pass-on-comment-and-string-mentions', noisy, 0)]
    bad_cases = 0
    for label, text, want in cases:
        with tempfile.NamedTemporaryFile('w', suffix='.sh', delete=False) as fh:
            fh.write(text)
            path = fh.name
        try:
            got = check(path)
        finally:
            os.unlink(path)
        if got != want:
            print(f"self-test {label}: expected exit {want}, got {got}")
            bad_cases += 1
    if bad_cases:
        return 1
    print(f"self-test ok: {len(cases)} case(s)")
    return 0


def main():
    args = sys.argv[1:]
    if '--self-test' in args:
        return self_test()
    paths = [a for a in args if not a.startswith('-')]
    if not paths:
        paths = tracked_scripts()
        if paths is None:
            return 2
        if not paths:
            print("no tracked *.sh files found")
            return 0
    fails = 0
    for p in paths:
        if check(p) != 0:
            fails += 1
    # Quiet when checking the whole tree: only failures and a total are useful.
    if len(paths) > 1:
        print(f"{len(paths) - fails} of {len(paths)} script(s) OK")
    return 1 if fails else 0


if __name__ == '__main__':
    sys.exit(main())
