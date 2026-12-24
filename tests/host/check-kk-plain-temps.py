#!/usr/bin/env python3
"""kk-plain-temps: runs KosmicKrisp's own function that declares a shader's temporaries and looks at the Metal
source it writes: "uint t1 = uint(0);" for each value makes Apple's compiler take over 10 minutes on a very long
shader and then crash, plain "uint t1;" about 40 seconds (Mesa 88c65221e2b). Needs patch and cc.
"""
import os, pathlib, re, subprocess, sys, tempfile

PATCH = 'kosmickrisp-ios-*-plain-temps.patch'
# Unpatched, MIT, copyright the Mesa authors.
MESA = {
'src/kosmickrisp/compiler/nir_to_msl.c': r'''
static void
predeclare_ssa_values(struct nir_to_msl_ctx *ctx, nir_function_impl *impl)
{
   nir_foreach_block(block, impl) {
      nir_foreach_instr(instr, block) {
         nir_def *def;
         switch (instr->type) {
         case nir_instr_type_alu: {
            nir_alu_instr *alu = nir_instr_as_alu(instr);
            def = &alu->def;
            break;
         }
         case nir_instr_type_intrinsic: {
            nir_intrinsic_instr *intr = nir_instr_as_intrinsic(instr);
            if (!instrinsic_needs_dest_type(intr))
               continue;
            def = &intr->def;
            break;
         }
         case nir_instr_type_tex: {
            nir_tex_instr *tex = nir_instr_as_tex(instr);
            def = &tex->def;
            break;
         }
         default:
            continue;
         }
         if (msl_def_is_texture(ctx, def)) {
            P_INDENT(ctx);
            msl_emit_texture_type(ctx, nir_instr_as_intrinsic(instr));
            P(ctx, " t%u;\n", def->index);
         } else {
            const char *type = msl_type_for_def(ctx->types, def);
            if (!type)
               continue;
            if (msl_def_is_sampler(ctx, def)) {
               P_IND(ctx, "%s t%u;\n", type, def->index);
            } else
               P_IND(ctx, "%s t%u = %s(0);\n", type, def->index, type);
         }
      }
   }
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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { nir_instr_type_alu, nir_instr_type_intrinsic, nir_instr_type_tex, nir_instr_type_jump };
enum { UINT, FLOAT4, SAMPLER, TEXTURE };
typedef struct { int index, kind; } nir_def;
typedef struct { int type; nir_def def; bool store; } nir_instr;
typedef nir_instr nir_alu_instr, nir_intrinsic_instr, nir_tex_instr;
typedef struct { nir_instr *i; int n; } nir_function_impl;
struct nir_to_msl_ctx { void *types; };
#define nir_foreach_block(b, impl) for (nir_function_impl *b = impl; b; b = 0)
#define nir_foreach_instr(ins, b) for (nir_instr *ins = b->i; ins < b->i + b->n; ins++)
#define nir_instr_as_alu(i) (i)
#define nir_instr_as_intrinsic(i) (i)
#define nir_instr_as_tex(i) (i)
static bool instrinsic_needs_dest_type(nir_intrinsic_instr *i) { return !i->store; }
static bool msl_def_is_texture(struct nir_to_msl_ctx *c, nir_def *d) { return d->kind == TEXTURE; }
static bool msl_def_is_sampler(struct nir_to_msl_ctx *c, nir_def *d) { return d->kind == SAMPLER; }
static const char *msl_type_for_def(void *t, nir_def *d) { return d->kind == UINT ? "uint" : d->kind == SAMPLER ? "sampler" : "float4"; }
#define P(ctx, ...) printf(__VA_ARGS__)
#define P_IND(ctx, ...) printf(__VA_ARGS__)
#define P_INDENT(ctx) ((void)0)
static void msl_emit_texture_type(struct nir_to_msl_ctx *c, nir_instr *i) { printf("texture2d<float>"); }
@FN@
int main(void)
{
   nir_instr ins[] = { { nir_instr_type_alu, { 1, UINT } }, { nir_instr_type_intrinsic, { 2, SAMPLER } },
                       { nir_instr_type_intrinsic, { 3, UINT }, true }, { nir_instr_type_intrinsic, { 4, TEXTURE } },
                       { nir_instr_type_tex, { 5, FLOAT4 } }, { nir_instr_type_jump } };
   nir_function_impl f = { ins, 6 };
   struct nir_to_msl_ctx ctx = { 0 };
   predeclare_ssa_values(&ctx, &f);
   return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 't.c').write_text(HARNESS.replace('@FN@', as_built(d)['src/kosmickrisp/compiler/nir_to_msl.c']))
    subprocess.run([os.environ.get('CC', 'cc'), '-w', '-o', d / 't', d / 't.c'], check=True)

    def run(off=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_KK_PLAIN_TEMPS'}
        if off:
            env['MADEIRA_KK_PLAIN_TEMPS'] = off
        return subprocess.run([d / 't'], env=env, capture_output=True, text=True, check=True).stdout.splitlines()

    same = ['sampler t2;', 'texture2d<float> t4;']
    r = run()
    check(r == ['uint t1;', *same, 'float4 t5;'], 'every temporary is declared once, without a value (%s)' % ' '.join(r))
    check(run('0') == ['uint t1 = uint(0);', *same, 'float4 t5 = float4(0);'], 'MADEIRA_KK_PLAIN_TEMPS=0: as before')

print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
