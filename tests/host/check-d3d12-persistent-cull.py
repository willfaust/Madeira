#!/usr/bin/env python3
"""d3d12-persistent-cull (Dec 24 2026, Resident Evil Requiem): madeira_cull_rewrite() in madeira-d3d12/src/unix/madeira_ags.cpp.

1. Model of RE Engine's persistent job queue (one step = one atomic of one wave, as in the shader's DXIL), under a fair
   scheduler and under one that lets a single wave hog the core: the shader's own exit test stalls there, the rewritten one
   finishes, and no job is lost in either.
2. The switch: off unless env MADEIRA_D3D12_PERSISTENT_CULL_FIX = 1, in both shader cache keys, with a way back to the
   game's own shader.
3. With LLVM 15 installed: the pass itself on a small shader with the same wait loop, and on three it must leave alone."""
import os, random, re, struct, subprocess, sys, tempfile

RING, LANES, IDLE = 64, 4, 1024


def wave(q, jobs_of, patched):
    q['workers'] += 1; yield
    idx = q['next']; q['next'] += 1; yield
    counted, idle = True, 0
    if idx >= q['limit']:                         # no instance for this wave: the shader does not count it as a worker
        q['workers'] -= 1; counted = False
    while True:
        if idx >= q['limit']:
            live = q['live']; yield
            if patched:
                idle += 1
                if live <= 0 or idle >= IDLE: return
            elif live == 0:
                w = q['workers']; yield
                if w <= 0: return
        todo = []
        if idx < q['limit']: todo = [('inst', idx)]
        else:
            slot = q['deq']; q['deq'] += LANES; yield
            for l in range(LANES):
                s = (slot + l) % RING
                if q['ring'][s] is not None: todo.append(q['ring'][s]); q['ring'][s] = None
            yield
            if todo: q['live'] -= len(todo); yield
        while todo:
            j = todo.pop()
            q['done'].append(j); yield
            for c in jobs_of(j):
                s = q['enq'] % RING; q['enq'] += 1; yield
                if q['ring'][s] is None:
                    q['ring'][s] = c; yield         # the job is visible before it is counted
                    q['live'] += 1; yield
                else: todo.append(c)                # ring full: the wave keeps the job
        if idx < q['limit']:
            idx = q['next']; q['next'] += 1; yield
            if idx >= q['limit'] and counted: q['workers'] -= 1; counted = False; yield


def run(seed, patched, fair, groups=48, on_gpu=8, limit=20, max_steps=1000000):
    rnd = random.Random(seed)
    kids = {}
    def jobs_of(j):
        if j not in kids:
            depth = len(j)
            kids[j] = [j + (k,) for k in range(rnd.randrange(0, 5))] if depth < 6 else []
        return kids[j]
    q = dict(next=0, limit=limit, live=0, workers=0, enq=0, deq=0, ring=[None] * RING, done=[])
    waiting, active, steps, hog = groups, [], 0, None
    while waiting or active:
        while waiting and len(active) < on_gpu: active.append(wave(q, jobs_of, patched)); waiting -= 1
        steps += 1
        if steps > max_steps: return 'STALLED', q, kids
        if fair: k = rnd.randrange(len(active))
        else:                                     # one wave hogs the core; after a start-up mix it changes only when a wave ends
            if hog not in active or (steps < 3000 and rnd.random() < 0.05): hog = rnd.choice(active)
            k = active.index(hog)
        try: next(active[k])
        except StopIteration: active.pop(k)
    want = {('inst', i) for i in range(limit)}; todo = list(want)
    while todo:
        for c in kids.get(todo.pop(), []): want.add(c); todo.append(c)
    return ('ok' if sorted(map(str, want)) == sorted(map(str, q['done'])) else 'LOST JOBS'), q, kids



def model(n):
    res = {}
    for patched in (0, 1):
        for fair in (1, 0):
            c = {}
            for s in range(n):
                r = run(s, patched, fair)[0]; c[r] = c.get(r, 0) + 1
            res[patched, fair] = c
    assert res[0, 1] == {'ok': n} and res[0, 0].get('STALLED', 0) > 0 and set(res[0, 0]) <= {'ok', 'STALLED'}, res
    assert res[1, 1] == {'ok': n} and res[1, 0] == {'ok': n}, res
    print(f"PASS: job queue model: under an unfair scheduler the shader's own test stalls {res[0, 0]['STALLED']} of {n} times, the rewritten one never; no job lost")


ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..')
def src(p): return open(os.path.join(ROOT, p), encoding='utf-8').read()


def switches():
    ags, ir, pe = src('madeira-d3d12/src/unix/madeira_ags.cpp'), src('madeira-d3d12/src/unix/madeira_ir_unix.mm'), src('madeira-d3d12/src/pe/madeira_d3d12.c')
    assert f'kCullIdleRounds = {IDLE};' in ags, 'the model and the pass must use the same limit'
    assert 'getenv("MADEIRA_D3D12_PERSISTENT_CULL_FIX");\n        on = (v && v[0] == \'1\') ? 1 : 0;' in ir, 'off unless 1'
    assert '(mad_cull_fix_on() ? 4u : 0u);' in ir, 'the DXIL cache key'
    assert 'mad_env_is_1("MADEIRA_D3D12_PERSISTENT_CULL_FIX") ? ",pc" : ""' in pe, 'the shader cache identity'
    assert 'if (input && mad_cull_fix_on()) {' in ir and 'if (!output && cull_on) {' in ir, 'the way back to the original'
    assert ir.index('g_ir.IRObjectDestroy(input);', ir.index('done:')) < ir.index('free(cull_buf);'), 'the converter borrows the buffer'
    print('PASS: off by default, in both cache keys, falls back to the original shader')


SHADER = '''target datalayout = "e-m:e-p:32:32-i1:32-i8:32-i16:32-i32:32-i64:64-f16:32-f32:32-f64:64-n8:16:32:64"
target triple = "dxil-ms-dx"
%dx.types.Handle = type {{ i8* }}
define void @main() {{
  %h = call %dx.types.Handle @dx.op.createHandle(i32 57, i8 1, i32 0, i32 0, i1 false)
  br label %head
head:
  %idx = phi i32 [ 0, %0 ], [ %idx2, %latch ]
  %lw = phi i32 [ undef, %0 ], [ %w2, %latch ]
  %ll = phi i32 [ undef, %0 ], [ %l2, %latch ]
  %left = icmp ult i32 %idx, 7
  br i1 %left, label %exit, label %rl
rl:
  %p0 = call i32 @dx.op.wavePrefixOp(i32 136, i1 true)
  %f0 = icmp eq i32 %p0, 0
  br i1 %f0, label %rl1, label %tl
rl1:
  %al = call i32 @dx.op.atomicBinOp.i32(i32 78, %dx.types.Handle %h, i32 {op}, i32 2048, i32 undef, i32 undef, i32 0)
  br label %tl
tl:
  %pl = phi i32 [ %ll, %rl ], [ %al, %rl1 ]
  %vl = call i32 @dx.op.waveReadLaneFirst.i32(i32 118, i32 %pl)
  %cl = icmp eq i32 %vl, 0
  br i1 %cl, label %rw, label %exit
rw:
  %p1 = call i32 @dx.op.wavePrefixOp(i32 136, i1 true)
  %f1 = icmp eq i32 %p1, 0
  br i1 %f1, label %rw1, label %tw
rw1:
  %aw = call i32 @dx.op.atomicBinOp.i32(i32 78, %dx.types.Handle %h, i32 2, i32 {off}, i32 undef, i32 undef, i32 0)
  br label %tw
tw:
  %pw = phi i32 [ %lw, %rw ], [ %aw, %rw1 ]
  %vw = call i32 @dx.op.waveReadLaneFirst.i32(i32 118, i32 %pw)
  %cw = icmp sgt i32 %vw, 0
  br label %exit
exit:
  %w2 = phi i32 [ %lw, %head ], [ %lw, %tl ], [ %pw, %tw ]
  %l2 = phi i32 [ %ll, %head ], [ %pl, %tl ], [ %pl, %tw ]
  %go = phi i1 [ true, %head ], [ true, %tl ], [ %cw, %tw ]
  br i1 %go, label %latch, label %out
latch:
  %idx2 = add i32 %idx, 1
  br label %head
out:
  ret void
}}
declare %dx.types.Handle @dx.op.createHandle(i32, i8, i32, i32, i1)
declare i32 @dx.op.wavePrefixOp(i32, i1)
declare i32 @dx.op.waveReadLaneFirst.i32(i32, i32)
declare i32 @dx.op.atomicBinOp.i32(i32, %dx.types.Handle, i32, i32, i32, i32, i32)
'''
MAIN = '''#include <cstdio>
#include <cstdlib>
extern "C" int madeira_cull_rewrite(const void *, size_t, void **, size_t *, char *, size_t);
int main(int, char **v) {
    FILE *f = fopen(v[1], "rb"); fseek(f, 0, SEEK_END); size_t n = ftell(f); rewind(f);
    void *b = malloc(n), *o; size_t on; char t[192];
    if (fread(b, 1, n, f) != n) return 9;
    int rc = madeira_cull_rewrite(b, n, &o, &on, t, sizeof t);
    printf("%d %s", rc, t);
    if (rc == 1) { f = fopen(v[2], "wb"); fwrite(o, 1, on, f); fclose(f); }
    return 0;
}
'''


def container(bc, name):
    bc += b'\0' * (-len(bc) % 4)
    dxil = struct.pack('<II4sIII', 0x50060, 6 + len(bc) // 4, b'DXIL', 0x100, 16, len(bc)) + bc
    parts = [(b'PSV0', struct.pack('<I', 0) + name.encode() + b'\0' * (4 - len(name) % 4)), (b'HASH', b'\1' * 20), (b'DXIL', dxil)]
    out, at = b'', 32 + 4 * len(parts)
    offs = []
    for cc, p in parts: offs.append(at + len(out)); out += cc + struct.pack('<I', len(p)) + p
    return b'DXBC' + b'\1' * 16 + struct.pack('<III', 1, at + len(out), len(parts)) + struct.pack(f'<{len(parts)}I', *offs) + out


def the_pass():
    llvm = os.environ.get('LLVM15', '/usr/lib/llvm-15')
    if not os.path.exists(llvm + '/bin/llvm-as') or not os.path.exists(llvm + '/include/llvm/IR/Module.h'):
        print('SKIP: the pass itself (no LLVM 15 at ' + llvm + ')'); return
    with tempfile.TemporaryDirectory() as t:
        open(t + '/main.cpp', 'w').write(MAIN)
        subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++17', '-fno-rtti', '-w', '-I' + llvm + '/include', t + '/main.cpp',
                        os.path.join(ROOT, 'madeira-d3d12/src/unix/madeira_ags.cpp'), '-L' + llvm + '/lib', '-Wl,-rpath,' + llvm + '/lib',
                        '-lLLVM-15', '-o', t + '/rw'], check=True)
        def go(name, **kw):
            open(t + '/s.ll', 'w').write(SHADER.format(**{'op': 2, 'off': 2052, **kw}))
            subprocess.run([llvm + '/bin/llvm-as', '-opaque-pointers=0', t + '/s.ll', '-o', t + '/s.bc'], check=True)
            open(t + '/s.dxbc', 'wb').write(container(open(t + '/s.bc', 'rb').read(), name))
            return subprocess.run([t + '/rw', t + '/s.dxbc', t + '/o.dxbc'], check=True, capture_output=True, text=True).stdout
        for name in ('PersistentClusterCulling', 'PersistentShadowClusterCulling'):
            r = go(name); assert r.startswith('1 '), r
            d = open(t + '/o.dxbc', 'rb').read()
            assert struct.unpack_from('<I', d, 24)[0] == len(d) and b'HASH' not in d[:200], 'container'
            at = [o for o in struct.unpack_from(f"<{struct.unpack_from('<I', d, 28)[0]}I", d, 32) if d[o:o + 4] == b'DXIL'][0] + 8
            bo, bs = struct.unpack_from('<II', d, at + 16)
            open(t + '/o.bc', 'wb').write(d[at + 8 + bo:at + 8 + bo + bs])
            ll = subprocess.run([llvm + '/bin/llvm-dis', '-opaque-pointers=0', t + '/o.bc', '-o', '-'], check=True, capture_output=True, text=True).stdout
            assert re.search(r'icmp sle i32 %\w+, 0', ll) and f'icmp uge i32 %' in ll and f', {IDLE}' in ll and 'icmp sgt' not in ll, ll
        assert go('PersistentInstanceCulling').startswith('0'), 'another entry is left alone'
        assert go('PersistentClusterCulling', off=2060).startswith('-1'), 'two unrelated counters are left alone'
        assert go('PersistentClusterCulling', op=0).startswith('-1'), 'a counter that is written is left alone'
    print('PASS: the pass rewrites the wait loop of both entries and leaves the other shapes alone')


if __name__ == '__main__':
    model(int(os.environ.get('CULL_MODEL_RUNS', '40')))
    switches()
    the_pass()
