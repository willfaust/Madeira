#!/usr/bin/env python3
"""window-no-fade: walks through the main-thread block of winios_surface_present (app/Madeira/Winios/Winios.m) that puts
a window's new picture on its layer. Each such layer stands alone (no view), so Core Animation animates every change
over 0.25 s unless actions are off; without that a window's repaints fade into each other. No compiler needed."""
import pathlib, re, sys

root = pathlib.Path(__file__).resolve().parents[2]
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


src = (root / 'app/Madeira/Winios/Winios.m').read_text()
src = re.sub(r'/\*.*?\*/', lambda m: '\n' * m.group().count('\n'), src, flags=re.S)
layer = src[src.index('static CALayer *winios_layer_for('):]
layer = layer[:layer.index('\n}\n')]
check('l.actions' not in layer and '.delegate' not in layer and '[CALayer layer]' in layer,
      'the layers stand alone and have default actions, so changes animate by default')
fn = src[re.search(r'^int winios_surface_present\([^;{]*\{', src, re.M).start():]
fn = fn[:fn.index('\n}\n')]
block = fn[fn.rindex('dispatch_async(dispatch_get_main_queue(), ^{'):]


def walk(no_fade):
    """Changes to the layer made while actions are on, and the nesting left at every way out."""
    depth, off, animated, leaks = 0, False, [], []
    for line in block.splitlines():
        if '[CATransaction begin]' in line:
            depth += 1
        if '[CATransaction setDisableActions:YES]' in line and (no_fade or 'if (no_fade)' not in line):
            off = depth > 0
        animated += [m.group(1) for m in re.finditer(r'\bl\.(\w+) = ', line) if not off]
        if 'winios_apply_contents_rect(' in line and not off:
            animated.append('contentsRect')
        if '[CATransaction commit]' in line:
            depth, off = depth - 1, False
        if re.search(r'\breturn\b', line) and depth:
            leaks.append(line.strip())
    return animated, leaks, depth


animated, leaks, depth = walk(True)
check(not animated, 'a new picture is shown at once, nothing fades (animated: %s)' % (', '.join(animated) or 'none'))
check(not leaks and depth == 0, 'every way out leaves the transaction closed')
check('contents' in walk(False)[0], 'MADEIRA_WINDOW_NO_FADE=0: as before')
print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
