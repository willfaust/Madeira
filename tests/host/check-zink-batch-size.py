#!/usr/bin/env python3
"""zink-batch-size: runs Zink's own function that adds a buffer or texture to a batch, with 4000 small buffers
that share 2 MiB slabs. Each was counted as a whole slab, so the batch looked like 8 GB, and Zink cut the frame there
and waited for the GPU. Needs patch and cc.
"""
import os, pathlib, re, subprocess, sys, tempfile

PATCH = '0*-zink-batch-size.patch'
# Unpatched, MIT, copyright the Mesa authors.
MESA = {
'src/gallium/drivers/zink/zink_batch.c': r'''
bool
zink_batch_reference_resource_move(struct zink_context *ctx, struct zink_resource *res)
{
   struct zink_batch_state *bs = ctx->bs;

   simple_mtx_lock(&bs->ref_lock);
   /* swapchains are special */
   if (zink_is_swapchain(res)) {
      struct zink_resource_object **swapchains = bs->swapchain_obj.data;
      unsigned count = util_dynarray_num_elements(&bs->swapchain_obj, struct zink_resource_object*);
      for (unsigned i = 0; i < count; i++) {
         if (swapchains[i] == res->obj) {
            simple_mtx_unlock(&bs->ref_lock);
            return true;
         }
      }
      util_dynarray_append(&bs->swapchain_obj, struct zink_resource_object*, res->obj);
      simple_mtx_unlock(&bs->ref_lock);
      return false;
   }
   /* Fast exit for no-op calls.
    * This is very effective with suballocators and linear uploaders that
    * are outside of the winsys.
    */
   if (res->obj == bs->last_added_obj) {
      simple_mtx_unlock(&bs->ref_lock);
      return true;
   }

   struct zink_bo *bo = res->obj->bo;
   struct zink_batch_obj_list *list;
   if (!(res->base.b.flags & PIPE_RESOURCE_FLAG_SPARSE)) {
      if (!bo->mem) {
         list = &bs->slab_objs;
      } else {
         list = &bs->real_objs;
      }
   } else {
      list = &bs->sparse_objs;
   }
   int idx = batch_find_resource(bs, res->obj, list);
   if (idx >= 0) {
      simple_mtx_unlock(&bs->ref_lock);
      return true;
   }

   if (list->num_buffers >= list->max_buffers) {
      unsigned new_max = MAX2(list->max_buffers + 16, (unsigned)(list->max_buffers * 1.3));
      struct zink_resource_object **objs = realloc(list->objs, new_max * sizeof(void*));
      if (!objs) {
         /* things are about to go dramatically wrong anyway */
         mesa_loge("zink: buffer list realloc failed due to oom!\n");
         abort();
      }
      list->objs = objs;
      list->max_buffers = new_max;
   }
   idx = list->num_buffers++;
   list->objs[idx] = res->obj;
   unsigned hash = bo->unique_id & (BUFFER_HASHLIST_SIZE-1);
   bs->buffer_indices_hashlist[hash] = idx & 0x7fff;
   batch_hashlist_update(bs, hash);
   bs->last_added_obj = res->obj;
   if (!(res->base.b.flags & PIPE_RESOURCE_FLAG_SPARSE)) {
      bs->resource_size += res->obj->size;
   } else {
      /* Sparse backing pages are not directly referenced by the batch as
       * there can be a lot of them.
       * Instead, they are kept referenced in one of two ways:
       * - While they are committed, they are directly referenced from the
       *   resource's state.
       * - Upon de-commit, they are added to the freed_sparse_backing_bos
       *   list, which will defer destroying the resource until the batch
       *   performing unbind finishes.
       */
   }
   check_oom_flush(bs->ctx);
   simple_mtx_unlock(&bs->ref_lock);
   return false;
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
#define MAX2(a, b) ((a) > (b) ? (a) : (b))
#define BUFFER_HASHLIST_SIZE 32768
#define PIPE_RESOURCE_FLAG_SPARSE 1
#define mesa_loge(...) abort()
#define simple_mtx_lock(m) ((void)0)
#define simple_mtx_unlock(m) ((void)0)
#define util_dynarray_num_elements(b, t) 0u
#define util_dynarray_append(b, t, v) ((void)0)
struct pb_buffer_lean { uint64_t size; };
struct pb_buffer { struct pb_buffer_lean base; };
struct zink_bo { struct pb_buffer base; void *mem; union { struct { struct zink_bo *real; } slab; } u; uint32_t unique_id; };
struct zink_resource_object { struct zink_bo *bo; uint64_t size; };
struct zink_resource { struct { struct { unsigned flags; } b; } base; struct zink_resource_object *obj; };
struct zink_batch_obj_list { unsigned max_buffers, num_buffers; struct zink_resource_object **objs; };
struct zink_context;
struct zink_batch_state { struct zink_context *ctx; struct { void *data; } swapchain_obj; int ref_lock;
   struct zink_resource_object *last_added_obj; struct zink_batch_obj_list slab_objs, real_objs, sparse_objs;
   int16_t buffer_indices_hashlist[BUFFER_HASHLIST_SIZE]; uint64_t resource_size; };
struct zink_context { struct zink_batch_state *bs; };
static bool zink_is_swapchain(struct zink_resource *r) { return false; }
static int batch_find_resource(struct zink_batch_state *bs, struct zink_resource_object *o, struct zink_batch_obj_list *l)
{ for (unsigned i = 0; i < l->num_buffers; i++) if (l->objs[i] == o) return i; return -1; }
static void batch_hashlist_update(struct zink_batch_state *bs, unsigned h) {}
static bool flushed;
static void check_oom_flush(struct zink_context *ctx) { if (ctx->bs->resource_size >= (uint64_t)(0.8 * (4ull << 30))) flushed = true; }
@FN@
int main(void)
{
   static struct zink_batch_state bs; static struct zink_context ctx; ctx.bs = &bs; bs.ctx = &ctx;
   static struct zink_bo slab = { { { 2 << 20 } }, &slab }, bo[4000]; static struct zink_resource_object obj[4000];
   static struct zink_resource res[4000];
   for (int i = 0; i < 4000; i++) {
      bo[i].base.base.size = 1024; bo[i].u.slab.real = &slab; bo[i].unique_id = i;
      obj[i].bo = &bo[i]; obj[i].size = slab.base.base.size;           /* zink_bo_get_size() */
      res[i].obj = &obj[i];
      zink_batch_reference_resource_move(&ctx, &res[i]);
   }
   zink_batch_reference_resource_move(&ctx, &res[7]);                  /* again: not counted twice */
   printf("%d %llu ", flushed, (unsigned long long)bs.resource_size);
   static struct zink_bo big = { { { 64 << 20 } }, &big, }; static struct zink_resource_object bo2 = { &big, 64 << 20 };
   static struct zink_resource r2 = { .obj = &bo2 };
   uint64_t was = bs.resource_size;
   zink_batch_reference_resource_move(&ctx, &r2);
   printf("%llu", (unsigned long long)(bs.resource_size - was));
   return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 't.c').write_text(HARNESS.replace('@FN@', as_built(d)['src/gallium/drivers/zink/zink_batch.c']))
    subprocess.run([os.environ.get('CC', 'cc'), '-w', '-o', d / 't', d / 't.c'], check=True)

    def run(off=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_ZINK_BATCH_SIZE'}
        if off:
            env['MADEIRA_ZINK_BATCH_SIZE'] = off
        return [int(x) for x in subprocess.run([d / 't'], env=env, capture_output=True, text=True, check=True).stdout.split()]

    r = run()
    check(not r[0], '4000 buffers of 1 KiB in one batch: no early flush and GPU wait')
    check(r[1] == 4000 * 1024, 'they count as what they take (%d MB)' % (r[1] >> 20))
    check(r[2] == 64 << 20, 'a buffer with its own memory counts in full, as before')
    check(run('0')[0] == 1, 'MADEIRA_ZINK_BATCH_SIZE=0: as before')

print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
