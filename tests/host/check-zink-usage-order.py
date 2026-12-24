#!/usr/bin/env python3
"""zink-usage-order: runs Zink's own "is this still in use by the GPU" check while the submit thread hands the
batch over at every possible moment in between. It could answer no for a batch that had just been submitted, so
reading a buffer back right after a flush did not wait and returned what the GPU had not written yet.
Needs patch and c++.
"""
import os, pathlib, re, subprocess, sys, tempfile

PATCH = '0*-zink-usage-order.patch'
# Unpatched, MIT, copyright the Mesa authors.
MESA = {
'src/gallium/drivers/zink/zink_batch.h': r'''
void
debug_describe_zink_batch_state(char *buf, const struct zink_batch_state *ptr);

static ALWAYS_INLINE bool
zink_batch_usage_is_unflushed(const struct zink_batch_usage *u)
{
   return u && u->unflushed;
}

static ALWAYS_INLINE void
zink_batch_usage_unset(struct zink_batch_usage **u, struct zink_batch_state *bs)
{
   (void)p_atomic_cmpxchg((uintptr_t *)u, (uintptr_t)&bs->usage, (uintptr_t)NULL);
}

static ALWAYS_INLINE void
zink_batch_usage_set(struct zink_batch_usage **u, struct zink_batch_state *bs)
{
   *u = &bs->usage;
}

static ALWAYS_INLINE bool
zink_batch_usage_matches(const struct zink_batch_usage *u, const struct zink_batch_state *bs)
{
   return u == &bs->usage;
}

static ALWAYS_INLINE bool
zink_batch_usage_exists(const struct zink_batch_usage *u)
{
   return u && (u->usage || u->unflushed);
}

bool
''',
'src/gallium/drivers/zink/zink_batch.c': r'''
   struct zink_batch_state *bs = data;
   struct zink_context *ctx = bs->ctx;
   struct zink_screen *screen = zink_screen(ctx->base.screen);
   VkSubmitInfo si[ZINK_SUBMIT_MAX] = {0};
   VkSubmitInfo *submit = si;
   int num_si = ZINK_SUBMIT_MAX;
   while (!bs->fence.batch_id)
      bs->fence.batch_id = (uint32_t)p_atomic_inc_return(&screen->curr_batch);
   bs->usage.usage = bs->fence.batch_id;
   bs->usage.unflushed = false;

   uint64_t batch_id = bs->fence.batch_id;
   /* first submit is just for acquire waits since they have a separate array */
   for (unsigned i = 0; i < ARRAY_SIZE(si); i++)
      si[i].sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
   if (bs->sparse_semaphore)
      util_dynarray_append(&ctx->bs->acquires, VkSemaphore, bs->sparse_semaphore);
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
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#define ALWAYS_INLINE inline
static int reads, submit_at;
static void submit();
/* a field whose every read is a moment at which the submit thread can run */
template <class T> struct Field {
   T v;
   T load() const { if (reads++ == submit_at) submit(); T r = v; if (reads++ == submit_at) submit(); return r; }
   operator T() const { return load(); }
   void operator=(T n) { v = n; }
};
template <class T> static T atomic_read(const Field<T> *f) { return f->load(); }
template <class T, class U> static void atomic_set(Field<T> *f, U n) { f->v = (T)n; }
#define p_atomic_read(p) atomic_read(p)
#define p_atomic_set(p, n) atomic_set(p, n)
#define p_atomic_inc_return(p) (++*(p))
#define p_atomic_cmpxchg(p, o, n) (*(p) = (n))
struct zink_batch_usage { Field<uint32_t> usage; Field<bool> unflushed; };
struct zink_batch_state { zink_batch_usage usage; struct { uint32_t batch_id; } fence; };
@HEADER@ next_function_in_the_header();
static zink_batch_state state, *bs = &state;
static struct { uint32_t curr_batch; } screen_, *screen = &screen_;
static void submit()
{
@SUBMIT@
}
int main()
{
   for (submit_at = 0; submit_at < 5; submit_at++) {
      reads = 0; state = {}; state.usage.unflushed = true;       /* recorded, about to be submitted */
      putchar(zink_batch_usage_exists(&state.usage) ? '1' : '0');
   }
   state = {}; submit_at = -1;
   putchar(zink_batch_usage_exists(&state.usage) ? '1' : '0');   /* idle */
   putchar(zink_batch_usage_exists(nullptr) ? '1' : '0');
}
'''
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    src = as_built(d)
    body = src['src/gallium/drivers/zink/zink_batch.c']
    body = body[body.index('   while (!bs->fence.batch_id)'):body.index('   uint64_t batch_id')]
    (d / 't.cpp').write_text(HARNESS.replace('@HEADER@', src['src/gallium/drivers/zink/zink_batch.h'].rstrip()).replace('@SUBMIT@', body))
    subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++17', '-w', '-o', d / 't', d / 't.cpp'], check=True)

    def run(off=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_ZINK_USAGE_ORDER'}
        if off:
            env['MADEIRA_ZINK_USAGE_ORDER'] = off
        return subprocess.run([d / 't'], env=env, capture_output=True, text=True, check=True).stdout

    r = run()
    check(r[:5] == '11111', 'a batch submitted during the check is still seen as in use (%s)' % r[:5])
    check(r[5:] == '00', 'an idle batch and no batch at all: not in use')
    check('0' in run('0')[:5], 'MADEIRA_ZINK_USAGE_ORDER=0: as before')

print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
