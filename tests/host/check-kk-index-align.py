#!/usr/bin/env python3
"""kk-index-align: runs KosmicKrisp's own index range function and draws the range with a model of Metal on
iOS 26, which ignores the last index when the end of the range is not 4-byte aligned (Mesa issue 16700).
Needs patch and cc.
"""
import os, pathlib, re, subprocess, sys, tempfile

PATCH = 'kosmickrisp-ios-*-index-align.patch'
# Unpatched, MIT, copyright the Mesa authors.
MESA = {
'src/kosmickrisp/vulkan/kk_cmd_draw.c': r'''
static struct kk_addr_range
kk_sanitize_index_range(struct kk_cmd_buffer *cmd, struct kk_addr_range range)
{
   /* Metal does not support an index buffer address or size of 0. Cache a pool
    * allocation of the maximum index size, filled with 0, and use it to handle
    * these cases. Robustness will handle over-reads.
    *
    * Note that we only need to do this at draw dispatch as our other draw logic
    * for unrolling, tessellation, etc. will properly handle these cases. */
   if (range.addr == 0u || range.range == 0u) {
      struct kk_graphics_state *gfx = &cmd->state.gfx;

      if (!gfx->index.null_addr) {
         struct kk_ptr null_alloc =
            kk_pool_alloc(cmd, sizeof(uint32_t), sizeof(uint32_t));
         *(uint32_t *)null_alloc.cpu = 0u;

         gfx->index.null_addr = null_alloc.gpu;
      }

      range.addr = gfx->index.null_addr;
      range.range = sizeof(uint32_t);
   }

   return range;
}
''',
}

root = pathlib.Path(__file__).resolve().parents[2]
patches = root / 'build/mesa-ios/patches'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def as_built(tmp):
    """The Mesa functions below with the repo's patch on them, as the driver build has them."""
    for name, text in MESA.items():
        f = tmp / name
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(text)
    for p in sorted(patches.glob(PATCH)):
        text = p.read_text()
        at = [m.start() for m in re.finditer(r'^diff --git ', text, re.M)] + [len(text)]
        ours = ''.join(text[a:b] for a, b in zip(at, at[1:]) if text[a:b].split()[2][2:] in MESA)
        subprocess.run(['patch', '-p1', '-s', '-d', str(tmp)], input=ours, text=True, check=True)
    return {name: (tmp / name).read_text() for name in MESA}


HARNESS = r'''
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define BITFIELD64_BIT(b) (1ull << (b))
static uint64_t align64(uint64_t v, uint64_t a) { return (v + a - 1) & ~(a - 1); }
struct kk_addr_range { uint64_t addr, range; };
struct kk_ptr { uint64_t gpu; void *cpu; };
struct kk_physical_device { struct { uint64_t disabled_workarounds; } settings; };
struct kk_graphics_state { struct { uint64_t null_addr; } index; };
struct kk_cmd_buffer { struct { struct kk_graphics_state gfx; } state; };
static struct kk_physical_device pd;
static struct kk_physical_device *kk_device_physical(void *d) { return &pd; }
static void *kk_cmd_buffer_device(struct kk_cmd_buffer *c) { return 0; }
static struct kk_ptr kk_pool_alloc(struct kk_cmd_buffer *c, unsigned s, unsigned a)
{ static uint32_t z; struct kk_ptr p = { 0x8000, &z }; return p; }
@FN@
/* indices the draw really uses; a proper Metal (27) uses all */
static unsigned drawn(uint64_t addr, unsigned count, unsigned size, bool ios26)
{
   static struct kk_cmd_buffer cmd;
   struct kk_addr_range r = { addr, (uint64_t)count * size };
   pd.settings.disabled_workarounds = ios26 ? 0 : BITFIELD64_BIT(12);
   r = kk_sanitize_index_range(&cmd, r);
   if (r.addr != (addr && count ? addr : 0x8000)) return 9999;
   if (r.range > (uint64_t)count * size + 3 && count) return 9998;      /* never more than the padding */
   unsigned n = r.range / size;
   if (ios26 && ((r.addr + r.range) & 3)) n--;
   return n < count ? n : count;
}
int main(void)
{
   printf("%u %u %u %u %u %u", drawn(0x1000, 3, 2, true), drawn(0x1002, 6, 2, true), drawn(0x1002, 3, 2, true),
          drawn(0x1000, 3, 4, true), drawn(0x1000, 3, 2, false), drawn(0, 0, 2, true));
   return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 't.c').write_text(HARNESS.replace('@FN@', as_built(d)['src/kosmickrisp/vulkan/kk_cmd_draw.c']))
    subprocess.run([os.environ.get('CC', 'cc'), '-w', '-o', d / 't', d / 't.c'], check=True)

    def run(off=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_KK_INDEX_ALIGN'}
        if off:
            env['MADEIRA_KK_INDEX_ALIGN'] = off
        return [int(x) for x in subprocess.run([d / 't'], env=env, capture_output=True, text=True, check=True).stdout.split()]

    r = run()
    check(r[0] == 3, 'iOS 26: one triangle of three 16-bit indices is drawn whole (%d indices)' % r[0])
    check(r[1] == 6, 'iOS 26: six 16-bit indices from an odd start are all drawn (%d)' % r[1])
    check(r[2:] == [3, 3, 3, 0], 'aligned ranges, 32-bit indices, iOS 27 and an empty buffer: unchanged')
    check(run('0')[:2] == [2, 5], 'MADEIRA_KK_INDEX_ALIGN=0: as before')

print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
