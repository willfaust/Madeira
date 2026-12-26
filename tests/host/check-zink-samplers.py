#!/usr/bin/env python3
"""zink-samplers: runs the answer Zink gives for "how many textures may one shader stage use" with MoltenVK's numbers.
Godot's particle shader in Slay the Spire 2 has 26; at 16 it does not link. Needs patch and cc."""
import os, pathlib, subprocess, sys, tempfile

# Mesa 25.0.7, zink_screen.c, lines around zink_get_shader_param. MIT, copyright the Mesa authors.
MESA = r'''   case PIPE_SHADER_CAP_TGSI_SQRT_SUPPORTED:
      return 0; /* not implemented */

   case PIPE_SHADER_CAP_MAX_TEXTURE_SAMPLERS:
   case PIPE_SHADER_CAP_MAX_SAMPLER_VIEWS:
      return MIN2(MIN2(screen->info.props.limits.maxPerStageDescriptorSamplers,
                       screen->info.props.limits.maxPerStageDescriptorSampledImages),
                  PIPE_MAX_SAMPLERS);

   case PIPE_SHADER_CAP_TGSI_ANY_INOUT_DECL_RANGE:
      return 0; /* no idea */

'''
HARNESS = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define MIN2(a, b) ((a) < (b) ? (a) : (b))
#define PIPE_MAX_SAMPLERS 32
#define mesa_loge(...) (fprintf(stderr, __VA_ARGS__), fputc('\n', stderr))
enum { PIPE_SHADER_CAP_TGSI_SQRT_SUPPORTED, PIPE_SHADER_CAP_MAX_TEXTURE_SAMPLERS, PIPE_SHADER_CAP_MAX_SAMPLER_VIEWS, PIPE_SHADER_CAP_TGSI_ANY_INOUT_DECL_RANGE };
enum { MESA_SHADER_VERTEX, MESA_SHADER_FRAGMENT = 4 };
enum { VK_DRIVER_ID_MOLTENVK = 14, OTHER = 13 };
struct zink_screen { struct { struct { struct { uint32_t maxPerStageDescriptorSamplers, maxPerStageDescriptorSampledImages; } limits; } props;
   struct { int driverID; } driver_props; int have_vulkan12; struct { uint32_t maxPerStageDescriptorUpdateAfterBindSamplers; } props12; } info; };
static int ask(struct zink_screen *screen, int shader, int param)
{
   switch (param) {
@FN@   }
   return -1;
}
int main(void)
{
   struct zink_screen tier2 = { { { { 16, 256 } }, { VK_DRIVER_ID_MOLTENVK }, 1, { 1024 } } }, tier1 = tier2, other = tier2;
   tier1.info.props12.maxPerStageDescriptorUpdateAfterBindSamplers = 16;
   other.info.driver_props.driverID = OTHER;
   for (int c = PIPE_SHADER_CAP_MAX_TEXTURE_SAMPLERS; c <= PIPE_SHADER_CAP_MAX_SAMPLER_VIEWS; c++)
      printf("%d %d %d %d ", ask(&tier2, MESA_SHADER_VERTEX, c), ask(&tier2, MESA_SHADER_FRAGMENT, c), ask(&tier1, MESA_SHADER_VERTEX, c), ask(&other, MESA_SHADER_VERTEX, c));
}
'''
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


root = pathlib.Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    f = d / 'src/gallium/drivers/zink/zink_screen.c'
    f.parent.mkdir(parents=True)
    f.write_text(MESA)
    for p in (root / 'build/mesa-ios/patches').glob('0*-zink-samplers.patch'):
        subprocess.run(['patch', '-p1', '-s', '-d', str(d)], input=p.read_text(), text=True, check=True)
    (d / 't.c').write_text(HARNESS.replace('@FN@', f.read_text()))
    subprocess.run([os.environ.get('CC', 'cc'), '-w', '-o', d / 't', d / 't.c'], check=True)

    def run(value=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_ZINK_SAMPLERS_32'}
        if value is not None:
            env['MADEIRA_ZINK_SAMPLERS_32'] = value
        r = subprocess.run([d / 't'], env=env, capture_output=True, text=True, check=True)
        return [int(x) for x in r.stdout.split()], r.stderr

    on, log = run('1')
    check(on[0] == on[1] == on[4] == on[5] == 32, 'switched on: 32 in every stage, so a program with 26 links')
    check(on[2] == on[6] == 16, 'a GPU without argument buffers of tier 2 stays at 16')
    check(on[3] == on[7] == 16, 'another Vulkan driver keeps its own number')
    check(log.count('[zink-samplers]') == 1, 'the log says so')
    check(run()[0] == run('0')[0] == [16] * 8, 'unset or 0: 16, as before')
print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
