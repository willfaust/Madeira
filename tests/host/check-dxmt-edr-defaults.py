#!/usr/bin/env python3
"""dxmt-edr-defaults: runs the real iOS branch of the two display queries of winemetal_unix.c on memory filled with
junk, as an uninitialised stack is, and feeds the answer to the presenter's own formula. Run from anywhere."""
import os, pathlib, re, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
wm = root / 'dxmt/src/winemetal'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def cut(text, start, end='\n}\n'):
    i = text.index(start)
    return text[i:text.index(end, i) + len(end)]


unix = (wm / 'unix/winemetal_unix.c').read_text(encoding='utf-8')
head = (wm / 'winemetal.h').read_text(encoding='utf-8')
thunks = (wm / 'winemetal_thunks.h').read_text(encoding='utf-8')
presenter = (root / 'dxmt/src/dxmt/dxmt_presenter.cpp').read_text(encoding='utf-8')
# the formula the answer goes into; the test below repeats it
check(re.search(r'metadata\.edr_scale = display_edr_value_\.maximum_edr_color_component_value /\s*'
                r'display_edr_value_\.maximum_potential_edr_color_component_value;', presenter) is not None,
      'the presenter scales an HDR picture by maximum / potential')

code = '''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define TARGET_OS_IOS 1
#define STATUS_SUCCESS 0
typedef int NTSTATUS;
typedef uint64_t obj_handle_t;
typedef void CAMetalLayer;
struct WMTMemoryPointer { void *ptr; };
struct WMTHDRMetadata { uint16_t v[16]; };
static int madeira_frame_hooks_on(void) { return 0; }
static void ios_frame_game_tick(void) {}
''' + cut(head, 'enum WMTColorSpace : uint64_t', '};\n') + cut(head, 'struct WMTDisplayDescription {', '};\n') + \
    cut(head, 'struct WMTEDRValue {', '};\n') + cut(thunks, 'struct unixcall_generic_obj_ptr_noret {', '};\n') + \
    cut(thunks, 'struct unixcall_query_display_setting_for_layer {', '};\n') + \
    (cut(unix, 'static int\nmadeira_edr_defaults(void) {') if 'madeira_edr_defaults(void) {' in unix else '') + \
    cut(unix, 'static NTSTATUS\n_WMTGetDisplayDescription(void *obj) {') + \
    cut(unix, 'static NTSTATUS\n_WMTQueryDisplaySettingForLayer(void *obj) {') + '''
int main(void) {
  struct unixcall_query_display_setting_for_layer q;
  struct WMTHDRMetadata md;
  struct WMTDisplayDescription desc;
  struct unixcall_generic_obj_ptr_noret d;
  memset(&q, 0x5a, sizeof q); memset(&desc, 0x5a, sizeof desc);
  q.edr_value.maximum_edr_color_component_value = 0;   /* a zero left on the stack: the screen goes black */
  q.hdr_metadata.ptr = &md;
  _WMTQueryDisplaySettingForLayer(&q);
  printf("scale %g\\n", q.edr_value.maximum_edr_color_component_value / q.edr_value.maximum_potential_edr_color_component_value);
  printf("space %d %d\\n", q.version == 0, q.colorspace == WMTColorSpaceSRGB);
  d.arg.ptr = &desc;
  _WMTGetDisplayDescription(&d);
  printf("prim %g %g %g %g %g %g %g %g\\n", desc.red_primaries[0], desc.red_primaries[1], desc.green_primaries[0],
         desc.green_primaries[1], desc.blue_primaries[0], desc.blue_primaries[1], desc.white_points[0], desc.white_points[1]);
  printf("edr %g %g\\n", desc.maximum_edr_color_component_value, desc.maximum_potential_edr_color_component_value);
  return 0;
}
'''
cc = os.environ.get('CC') or shutil.which('clang') or shutil.which('gcc')
if not cc:
    print('SKIP: no C compiler')
    sys.exit(1 if failures else 0)
with tempfile.TemporaryDirectory() as t:
    t = pathlib.Path(t)
    (t / 'm.c').write_text(code)
    r = subprocess.run([cc, '-std=gnu2x', '-w', '-O1', str(t / 'm.c'), '-o', str(t / 'm')], capture_output=True, text=True)
    if r.returncode:
        print('FAIL: does not compile\n' + r.stderr[-3000:])
        sys.exit(1)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_EDR_DEFAULTS'}
    out = {}
    for value in (None, '0'):
        e = dict(env, **({} if value is None else {'MADEIRA_DXMT_EDR_DEFAULTS': value}))
        out[value] = dict(l.split(' ', 1) for l in subprocess.run([str(t / 'm')], env=e, capture_output=True, text=True, check=True).stdout.splitlines())
    on, off = out[None], out['0']
    check(on['scale'] == '1', f'an HDR10 picture is not scaled on a display without headroom: x{on["scale"]}')
    check(on['space'] == '1 1', 'no display override, and its colour space is written')
    check(on['prim'] == '0.64 0.33 0.3 0.6 0.15 0.06 0.3127 0.329', f'primaries are BT.709 / D65: {on["prim"]}')
    check(on['edr'] == '1 1' and off['edr'] == '1 1', 'the display still reports no HDR headroom')
    check(off['scale'] == '0' and off['prim'].startswith('1.5'), 'switch 0 leaves the memory as it was')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
