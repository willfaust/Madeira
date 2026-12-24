#!/usr/bin/env python3
"""dxmt-vd-leak: in winemetal_unix.c (compiled without ARC) a call that builds a pipeline has to free every descriptor
it allocates, and has to run in the pool that drains what Metal autoreleases. Reads the source. Run from anywhere."""
import pathlib, re, sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
text = (root / 'dxmt/src/winemetal/unix/winemetal_unix.c').read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


found = 0
for m in re.finditer(r'^static NTSTATUS\n(CREATES\()?(_\w*(?:PipelineState\w*|newSamplerState|newDepthStencilState|newTexture\w*|newHeap|newPlacementHeap))'
                     r'\)?\(void \*obj\) \{\n(.*?)^\}\n', text, re.M | re.S):
    pooled, name, body = bool(m[1]), m[2], m[3]
    if not re.search(r'_new', name) or name.endswith('32'):
        continue
    allocated = re.findall(r'(\w+) = \[\[\w+ alloc\] init\w*[^;]*\];', body)
    leaked = [v for v in allocated if not re.search(r'\[%s (auto)?release\]' % v, body)]
    if allocated:
        found += 1
        check(not leaked, f'{name}: frees {", ".join(allocated)}' if not leaked else f'{name}: never frees {", ".join(leaked)}')
    if 'RenderPipelineState' in name:
        check(pooled or '@autoreleasepool' in body, f'{name}: runs in a pool')
check(found >= 6, f'{found} creating calls read')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
