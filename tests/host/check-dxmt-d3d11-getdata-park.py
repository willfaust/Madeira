#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify DXMT D3D11 GetData bounded cooperative park
(build/dxmt-patches/0003-d3d11-getdata-bounded-park.patch).

Checks:
1. The patch file exists, is documented in build/dxmt-patches/README.md, touches
   only src/d3d11/d3d11_context_imm.cpp, src/d3d11/d3d11_query.cpp, and
   src/d3d11/d3d11_query.hpp, and all dxmt patches apply cleanly in order and
   reverse-apply back to HEAD in a temp checkout built from
   `git -C dxmt show HEAD:<file>` (idempotent even if the dxmt working tree is
   dirty).
2. Source invariants:
   - Opt-out kill switch MADEIRA_D3D11_GETDATA_PARK defaults ON (`!= "0"`).
   - GetData() calls cmd_queue.WaitCPUFenceBounded(...) without holding mutex.
   - Event, timestamp, timestamp-disjoint, occlusion, and occlusion-predicate
     queries all route through the bounded park path (including deferred
     ExecuteCommandList -> DoDeferredQuery).
3. Compiles and runs the real patched MTLD3D11EventQueryImpl, OcculusionQuery,
   GetData/End/Commit helpers, and CommandQueue::WaitCPUFenceBounded under
   -Wall -Wextra -Werror (and ASan+UBSan when available) to prove:
   - Tight S_FALSE spin polls drop dramatically when parking is enabled vs
     MADEIRA_D3D11_GETDATA_PARK=0, while wake latency stays < 5 ms.
   - D3D11_QUERY_EVENT, D3D11_QUERY_TIMESTAMP, D3D11_QUERY_TIMESTAMP_DISJOINT,
     D3D11_QUERY_OCCLUSION, D3D11_QUERY_OCCLUSION_PREDICATE, and deferred
     DoDeferredQuery all park, suppress redundant Flush() once submitted, and
     return S_OK with expected payloads.
   - D3D11_ASYNC_GETDATA_DONOTFLUSH is preserved on early polls and spaced
     non-burst polls, and flushes once after a tight burst on an unsubmitted chunk.
   - No context mutex is held while WaitCPUFenceBounded executes.
"""
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / 'build/dxmt-patches'
patch_path = patches_dir / '0003-d3d11-getdata-bounded-park.patch'
readme_path = patches_dir / 'README.md'
dxmt_dir = root / 'dxmt'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


def extract_brace_block(src, start_marker):
    idx = src.index(start_marker)
    open_brace = src.index('{', idx)
    depth = 0
    for i in range(open_brace, len(src)):
        ch = src[i]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return src[idx:i + 1]
    raise RuntimeError(f'unclosed brace block for {start_marker}')


def compile_with_sanitizer_fallback(cxx, cpp_path, exe_path):
    base_flags = ['-std=c++20', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-pthread']
    san_flags = ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
    if sys.platform != 'win32':
        comp = subprocess.run(
            [cxx, *base_flags, *san_flags, str(cpp_path), '-o', str(exe_path)],
            capture_output=True,
            text=True,
        )
        if comp.returncode == 0:
            return comp, True
        # Fall back only if the sanitizer runtime is unavailable on this host.
        if any(tok in comp.stderr for tok in ('libasan', 'libubsan', 'fsanitize', 'sanitizer')):
            comp_fallback = subprocess.run(
                [cxx, *base_flags, str(cpp_path), '-o', str(exe_path)],
                capture_output=True,
                text=True,
            )
            return comp_fallback, False
        return comp, True
    comp = subprocess.run(
        [cxx, *base_flags, str(cpp_path), '-o', str(exe_path)],
        capture_output=True,
        text=True,
    )
    return comp, False


check(patch_path.is_file(), '0003-d3d11-getdata-bounded-park.patch exists')
check(
    readme_path.is_file() and patch_path.name in readme_path.read_text(encoding='utf-8'),
    'build/dxmt-patches/README.md documents 0003-d3d11-getdata-bounded-park.patch',
)

if not patch_path.is_file():
    print(f'FAIL ({failures})')
    sys.exit(1)

patch_text = patch_path.read_text(encoding='utf-8')
touched = sorted(
    line.split(' b/')[-1]
    for line in patch_text.splitlines()
    if line.startswith('diff --git ')
)
check(
    touched == [
        'src/d3d11/d3d11_context_imm.cpp',
        'src/d3d11/d3d11_query.cpp',
        'src/d3d11/d3d11_query.hpp',
    ],
    f'patch touches only d3d11_context_imm.cpp, d3d11_query.cpp, and d3d11_query.hpp (got {touched})',
)

all_patches = sorted(patches_dir.glob('*.patch'))
all_touched_files = sorted({
    line.split(' b/')[-1]
    for p in all_patches
    for line in p.read_text(encoding='utf-8').splitlines()
    if line.startswith('diff --git ')
})
extra_files = ['src/dxmt/dxmt_command_queue.cpp']

with tempfile.TemporaryDirectory(prefix='madeira-d3d11-park-') as tmp:
    tmp_path = Path(tmp)
    stage = tmp_path / 'dxmt_stage'
    stage.mkdir()

    originals = {}
    for rel in sorted(set(all_touched_files + extra_files)):
        blob = subprocess.run(
            ['git', '-C', str(dxmt_dir), 'show', f'HEAD:{rel}'],
            capture_output=True,
            check=True,
        ).stdout
        dst = stage / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(blob)
        originals[rel] = blob

    subprocess.run(['git', '-C', str(stage), 'init', '-q'], check=True)

    apply_ok = True
    for p in all_patches:
        res = subprocess.run(
            ['git', '-C', str(stage), 'apply', '--check', str(p)],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            print(f'  apply --check failed for {p.name}: {res.stderr.strip()}')
            apply_ok = False
            break
        subprocess.run(['git', '-C', str(stage), 'apply', str(p)], check=True)
    check(apply_ok, f'all {len(all_patches)} dxmt patches apply cleanly in order from HEAD')

    if not apply_ok:
        print(f'FAIL ({failures})')
        sys.exit(1)

    query_hpp = (stage / 'src/d3d11/d3d11_query.hpp').read_text(encoding='utf-8')
    query_cpp = (stage / 'src/d3d11/d3d11_query.cpp').read_text(encoding='utf-8')
    imm_cpp = (stage / 'src/d3d11/d3d11_context_imm.cpp').read_text(encoding='utf-8')
    queue_cpp = (stage / 'src/dxmt/dxmt_command_queue.cpp').read_text(encoding='utf-8')

    revert_ok = True
    for p in reversed(all_patches):
        res = subprocess.run(
            ['git', '-C', str(stage), 'apply', '--reverse', '--check', str(p)],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            print(f'  apply --reverse --check failed for {p.name}: {res.stderr.strip()}')
            revert_ok = False
            break
        subprocess.run(['git', '-C', str(stage), 'apply', '--reverse', str(p)], check=True)

    restored_ok = revert_ok and all(
        (stage / rel).read_bytes() == orig for rel, orig in originals.items()
    )
    check(restored_ok, f'all {len(all_patches)} dxmt patches reverse-apply cleanly back to HEAD')

    # Source invariants
    fn_park_enabled = extract_brace_block(imm_cpp, 'static bool\nd3d11GetDataParkEnabled()')
    fn_steady_now = extract_brace_block(imm_cpp, 'static uint64_t\nd3d11SteadyNowNs()')
    fn_end = extract_brace_block(imm_cpp, '  void\n  STDMETHODCALLTYPE\n  End(ID3D11Asynchronous *pAsync) override')
    fn_getdata = extract_brace_block(imm_cpp, '  HRESULT\n  STDMETHODCALLTYPE\n  GetData(ID3D11Asynchronous *pAsync, void *pData, UINT DataSize, UINT GetDataFlags) override')
    fn_commit = extract_brace_block(imm_cpp, '  void\n  Commit() override')
    fn_wait_bounded = extract_brace_block(queue_cpp, 'bool\nCommandQueue::WaitCPUFenceBounded(uint64_t seq, uint64_t timeout_ns)')

    check(
        'env::getEnvVar("MADEIRA_D3D11_GETDATA_PARK") != "0"' in fn_park_enabled,
        'MADEIRA_D3D11_GETDATA_PARK kill switch defaults ON and disables on "0"',
    )
    check(
        'lock_guard' not in fn_getdata and 'WaitCPUFenceBounded' in fn_getdata,
        'GetData calls WaitCPUFenceBounded without holding the immediate context lock',
    )
    check(
        'D3D11_QUERY_EVENT' in fn_getdata
        and 'D3D11_QUERY_TIMESTAMP' in fn_getdata
        and 'D3D11_QUERY_TIMESTAMP_DISJOINT' in fn_getdata
        and 'D3D11_QUERY_OCCLUSION' in fn_getdata
        and 'D3D11_QUERY_OCCLUSION_PREDICATE' in fn_getdata,
        'GetData routes EVENT, TIMESTAMP, TIMESTAMP_DISJOINT, OCCLUSION, and OCCLUSION_PREDICATE through bounded park',
    )
    check(
        'DoDeferredQuery(query_list[index], seq_id)' in imm_cpp,
        'ExecuteCommandList forwards seq_id into DoDeferredQuery for deferred occlusion queries',
    )

    # Extract event query types and constants from patched d3d11_query.hpp
    q_start = query_hpp.index('enum class QueryState {')
    q_end = query_hpp.index('HRESULT CreateOcculusionQuery(')
    query_block = query_hpp[q_start:q_end]
    # Extract OcculusionQuery class from patched d3d11_query.cpp
    occ_start = query_cpp.index('class OcculusionQuery :')
    occ_end = query_cpp.index('HRESULT\nCreateOcculusionQuery(')
    occ_block = query_cpp[occ_start:occ_end]

    harness = r'''
#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

#define STDMETHODCALLTYPE
#define D3D11_ASSERT(x) assert(x)
template <typename... Args> static inline void err_sink(const Args &...) {}
#define ERR(...) err_sink(__VA_ARGS__)

using HRESULT = int32_t;
using UINT = uint32_t;
using UINT64 = uint64_t;
using BOOL = int32_t;
constexpr HRESULT S_OK = 0;
constexpr HRESULT S_FALSE = 1;
constexpr HRESULT E_INVALIDARG = -2147024809;
constexpr HRESULT E_FAIL = -2147467259;
constexpr HRESULT DXGI_ERROR_INVALID_CALL = -2005270527;
constexpr BOOL FALSE = 0;
constexpr BOOL TRUE = 1;

constexpr UINT D3D11_ASYNC_GETDATA_DONOTFLUSH = 0x1;

enum D3D11_QUERY {
  D3D11_QUERY_EVENT = 0,
  D3D11_QUERY_OCCLUSION = 1,
  D3D11_QUERY_TIMESTAMP = 2,
  D3D11_QUERY_TIMESTAMP_DISJOINT = 3,
  D3D11_QUERY_PIPELINE_STATISTICS = 4,
  D3D11_QUERY_OCCLUSION_PREDICATE = 5,
};

struct D3D11_QUERY_DESC {
  D3D11_QUERY Query;
  UINT MiscFlags;
};

struct D3D11_QUERY_DATA_TIMESTAMP_DISJOINT {
  UINT64 Frequency;
  BOOL Disjoint;
};

struct D3D11_QUERY_DATA_PIPELINE_STATISTICS {
  UINT64 Dummy;
};

struct ID3D11Asynchronous {
  virtual ~ID3D11Asynchronous() = default;
  virtual UINT STDMETHODCALLTYPE GetDataSize() = 0;
};

struct ID3D11Query : public ID3D11Asynchronous {
  virtual void STDMETHODCALLTYPE GetDesc(D3D11_QUERY_DESC *pDesc) = 0;
};

namespace dxmt {
struct VisibilityResultQuery {
  std::atomic<bool> ready{false};
  std::atomic<uint64_t> value{0};
  std::atomic<uint64_t> get_value_calls{0};
  bool getValue(uint64_t *out) {
    get_value_calls.fetch_add(1, std::memory_order_relaxed);
    if (!ready.load(std::memory_order_acquire))
      return false;
    *out = value.load(std::memory_order_acquire);
    return true;
  }
  void complete(uint64_t v) {
    value.store(v, std::memory_order_release);
    ready.store(true, std::memory_order_release);
  }
};

template <typename T>
struct Rc {
  T *ptr = nullptr;
  Rc() = default;
  Rc(T *p) : ptr(p) {}
  T *operator->() const { return ptr; }
  T *get() const { return ptr; }
};
} // namespace dxmt

struct IMTLD3DOcclusionQuery : public ID3D11Query {
  virtual HRESULT GetData(void *data) = 0;
  virtual bool Begin() = 0;
  virtual bool End(uint64_t chunk_seq_id = 0) = 0;
  virtual void DoDeferredQuery(dxmt::Rc<dxmt::VisibilityResultQuery> &deferred_query, uint64_t chunk_seq_id = 0) = 0;
  virtual uint64_t TargetChunkSeqId() const = 0;
  virtual uint32_t RecordPendingPoll(uint64_t now_ns) = 0;
  virtual void NoteParkReturn(uint64_t now_ns) = 0;
  virtual dxmt::Rc<dxmt::VisibilityResultQuery> __query() = 0;
};

namespace dxmt {

using clock = std::chrono::steady_clock;
namespace this_thread {
inline void yield() { std::this_thread::yield(); }
}

namespace env {
inline std::string getEnvVar(const char *name) {
  const char *v = std::getenv(name);
  return v ? std::string(v) : std::string();
}
}

struct Logger {
  static void info(const std::string &) {}
};

struct MTLD3D11Device {};

template <typename Query>
class MTLD3DQueryBase : public Query {
public:
  MTLD3DQueryBase(MTLD3D11Device *, const D3D11_QUERY_DESC *desc) : desc_(*desc) {}
  void STDMETHODCALLTYPE GetDesc(D3D11_QUERY_DESC *pDesc) override {
    if (pDesc) *pDesc = desc_;
  }
protected:
  D3D11_QUERY_DESC desc_;
};

''' + query_block + '\n' + occ_block + r'''

struct PerfCounters {
  std::atomic<uint64_t> polls_event{0}, polls_other{0};
};
static PerfCounters g_perf;

struct FrameStatistics {
  std::atomic<uint64_t> event_stall{0};
};

struct CpuFence {
  std::atomic<uint64_t> value{0};
  uint64_t signaledValue() const { return value.load(std::memory_order_acquire); }
  void signal(uint64_t v) { value.store(v, std::memory_order_release); }
};

struct TrackedMutex {
  std::mutex m;
  std::atomic<int> held_depth{0};
  void lock() {
    m.lock();
    held_depth.fetch_add(1, std::memory_order_relaxed);
  }
  void unlock() {
    held_depth.fetch_sub(1, std::memory_order_relaxed);
    m.unlock();
  }
};

using d3d11_device_mutex = TrackedMutex;

struct ArgumentEncodingContext {
  void signalEvent(uint64_t) {}
  void endVisibilityResultQuery(Rc<VisibilityResultQuery>) {}
};

enum class CommandBufferState { Idle };

class CommandQueue {
public:
  CpuFence cpu_coherent;
  std::atomic<uint64_t> ready_for_encode{1};
  std::atomic<uint64_t> current_event_seq_id{0};
  std::atomic<uint64_t> signaled_event_seq_id{0};
  FrameStatistics stats;

  // Test instrumentation
  std::atomic<uint64_t> signaled_event_queries{0};
  std::atomic<uint64_t> park_calls{0};
  std::atomic<uint64_t> park_with_mutex_held{0};
  std::atomic<uint64_t> commit_calls{0};
  TrackedMutex *ctx_mutex = nullptr;

  uint64_t CurrentSeqId() const { return ready_for_encode.load(std::memory_order_acquire); }
  uint64_t CoherentSeqId() const { return cpu_coherent.signaledValue(); }
  uint64_t GetNextEventSeqId() { return current_event_seq_id.fetch_add(1, std::memory_order_acq_rel) + 1; }
  uint64_t GetCurrentEventSeqId() const { return current_event_seq_id.load(std::memory_order_acquire); }
  uint64_t SignaledEventSeqId() {
    signaled_event_queries.fetch_add(1, std::memory_order_relaxed);
    return signaled_event_seq_id.load(std::memory_order_acquire);
  }
  FrameStatistics &CurrentFrameStatistics() { return stats; }

  void CommitCurrentChunk() {
    commit_calls.fetch_add(1, std::memory_order_relaxed);
    GetNextEventSeqId();
    ready_for_encode.fetch_add(1, std::memory_order_release);
  }

  bool WaitCPUFenceBounded(uint64_t seq, uint64_t timeout_ns);
};

// Real production WaitCPUFenceBounded wrapped with lock-held & call-count probe:
static bool waitCPUFenceBoundedImpl(CommandQueue &q, uint64_t seq, uint64_t timeout_ns);

bool CommandQueue::WaitCPUFenceBounded(uint64_t seq, uint64_t timeout_ns) {
  park_calls.fetch_add(1, std::memory_order_relaxed);
  if (ctx_mutex && ctx_mutex->held_depth.load(std::memory_order_relaxed) != 0) {
    park_with_mutex_held.fetch_add(1, std::memory_order_relaxed);
  }
  return waitCPUFenceBoundedImpl(*this, seq, timeout_ns);
}

''' + fn_wait_bounded.replace(
    'bool\nCommandQueue::WaitCPUFenceBounded(uint64_t seq, uint64_t timeout_ns)',
    'static bool\nwaitCPUFenceBoundedImpl(CommandQueue &self, uint64_t seq, uint64_t timeout_ns)',
    1,
).replace('cpu_coherent', 'self.cpu_coherent') + r'''

struct ContextInternalState {
  CommandQueue &cmd_queue;
  bool has_dirty_op_since_last_event = false;
};

''' + fn_park_enabled + '\n\n' + fn_steady_now + r'''

struct MockContextBase {
  virtual ~MockContextBase() = default;
  virtual void STDMETHODCALLTYPE End(ID3D11Asynchronous *pAsync) = 0;
  virtual HRESULT STDMETHODCALLTYPE GetData(ID3D11Asynchronous *pAsync, void *pData, UINT DataSize, UINT GetDataFlags) = 0;
  virtual void Commit() = 0;
  virtual void Flush() = 0;
};

class MTLD3D11ImmediateContext : public MockContextBase {
public:
  MTLD3D11ImmediateContext(CommandQueue &q) : cmd_queue(q), ctx_state{q, false} {
    cmd_queue.ctx_mutex = &mutex;
  }

  void RecordDraw() {
    std::lock_guard<d3d11_device_mutex> lock(mutex);
    ctx_state.has_dirty_op_since_last_event = true;
  }

  template <typename F>
  void EmitOP(F &&) { ctx_state.has_dirty_op_since_last_event = true; }
  template <typename F>
  void EmitST(F &&) {}

  bool InvalidateCurrentPass(bool defer_commit = false) {
    if (promote_flush && !defer_commit) {
      Commit();
      return true;
    }
    return false;
  }

  void Flush() override {
    std::lock_guard<d3d11_device_mutex> lock(mutex);
    flush_calls.fetch_add(1, std::memory_order_relaxed);
    if (!ctx_state.has_dirty_op_since_last_event && !promote_flush)
      return;
    promote_flush = true;
    InvalidateCurrentPass();
  }

''' + fn_end + '\n\n' + fn_getdata + '\n\n' + fn_commit + r'''

  d3d11_device_mutex mutex;
  CommandQueue &cmd_queue;
  ContextInternalState ctx_state;
  CommandBufferState cmdbuf_state = CommandBufferState::Idle;
  bool promote_flush = false;
  uint64_t last_event_chunk_seq_ = 0;
  std::atomic<uint64_t> flush_calls{0};
};

} // namespace dxmt

using namespace dxmt;

static void run_query_wait_case(
    MTLD3D11ImmediateContext &ctx,
    CommandQueue &q,
    D3D11_QUERY qtype,
    uint64_t &out_event_polls,
    uint64_t &out_parks,
    double &out_wake_ms) {
  MTLD3D11Device dev;
  D3D11_QUERY_DESC desc{qtype, 0};

  MTLD3D11EventQueryImpl<BOOL> q_ev(&dev, &desc);
  MTLD3D11EventQueryImpl<UINT64> q_ts(&dev, &desc);
  MTLD3D11EventQueryImpl<D3D11_QUERY_DATA_TIMESTAMP_DISJOINT> q_dj(&dev, &desc);

  ID3D11Asynchronous *async_q = nullptr;
  UINT data_size = 0;
  if (qtype == D3D11_QUERY_EVENT) {
    async_q = &q_ev;
    data_size = sizeof(BOOL);
  } else if (qtype == D3D11_QUERY_TIMESTAMP) {
    async_q = &q_ts;
    data_size = sizeof(UINT64);
  } else {
    async_q = &q_dj;
    data_size = sizeof(D3D11_QUERY_DATA_TIMESTAMP_DISJOINT);
  }

  ctx.RecordDraw();
  ctx.End(async_q);
  const uint64_t target_chunk = q.CurrentSeqId();
  ctx.Flush();
  const uint64_t target_event = q.GetCurrentEventSeqId();

  const uint64_t polls_before = q.signaled_event_queries.load();
  const uint64_t parks_before = q.park_calls.load();

  std::atomic<int64_t> gpu_done_ns{0};
  std::thread gpu_thread([&]() {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
    // Signal SharedEvent before cpu_coherent, matching real Metal command buffer retirement.
    q.signaled_event_seq_id.store(target_event, std::memory_order_release);
    gpu_done_ns.store(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            clock::now().time_since_epoch()).count(),
        std::memory_order_release);
    q.cpu_coherent.signal(target_chunk);
  });

  BOOL ev_val = FALSE;
  UINT64 ts_val = 12345;
  D3D11_QUERY_DATA_TIMESTAMP_DISJOINT dj_val{0, TRUE};
  void *data_ptr = (qtype == D3D11_QUERY_EVENT)
                       ? static_cast<void *>(&ev_val)
                       : (qtype == D3D11_QUERY_TIMESTAMP ? static_cast<void *>(&ts_val)
                                                         : static_cast<void *>(&dj_val));

  HRESULT hr = S_FALSE;
  while ((hr = ctx.GetData(async_q, data_ptr, data_size, 0)) == S_FALSE) {
  }
  const int64_t wake_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
      clock::now().time_since_epoch()).count();
  gpu_thread.join();

  assert(hr == S_OK);
  if (qtype == D3D11_QUERY_EVENT) assert(ev_val == TRUE);
  if (qtype == D3D11_QUERY_TIMESTAMP) assert(ts_val == 0);
  if (qtype == D3D11_QUERY_TIMESTAMP_DISJOINT) {
    assert(dj_val.Frequency == 1'000'000'000ULL && dj_val.Disjoint == FALSE);
  }

  out_event_polls = q.signaled_event_queries.load() - polls_before;
  out_parks = q.park_calls.load() - parks_before;
  const int64_t done_ns = gpu_done_ns.load(std::memory_order_acquire);
  out_wake_ms = wake_ns > done_ns ? double(wake_ns - done_ns) / 1e6 : 0.0;
}

static void run_occlusion_wait_case(
    MTLD3D11ImmediateContext &ctx,
    CommandQueue &q,
    D3D11_QUERY qtype,
    bool deferred,
    uint64_t gpu_result,
    uint64_t &out_polls,
    uint64_t &out_parks,
    uint64_t &out_extra_flushes,
    double &out_wake_ms) {
  MTLD3D11Device dev;
  D3D11_QUERY_DESC desc{qtype, 0};
  OcculusionQuery occ(&dev, &desc);
  IMTLD3DOcclusionQuery *iface = &occ;

  uint64_t target_chunk = 0;
  Rc<VisibilityResultQuery> vis_q;
  if (deferred) {
    vis_q = new VisibilityResultQuery();
    target_chunk = q.CurrentSeqId();
    iface->DoDeferredQuery(vis_q, target_chunk);
    ctx.RecordDraw();
    ctx.Flush();
  } else {
    assert(iface->Begin());
    ctx.RecordDraw();
    target_chunk = q.CurrentSeqId();
    ctx.End(iface);
    vis_q = iface->__query();
    ctx.Flush();
  }

  const uint64_t polls_before = g_perf.polls_other.load();
  const uint64_t parks_before = q.park_calls.load();
  const uint64_t flushes_before = ctx.flush_calls.load();

  std::atomic<int64_t> gpu_done_ns{0};
  std::thread gpu_thread([&]() {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
    vis_q->complete(gpu_result);
    gpu_done_ns.store(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            clock::now().time_since_epoch()).count(),
        std::memory_order_release);
    q.cpu_coherent.signal(target_chunk);
  });

  UINT64 occ_val = 0xdeadbeefULL;
  BOOL pred_val = (gpu_result == 0) ? TRUE : FALSE;
  void *data_ptr = (qtype == D3D11_QUERY_OCCLUSION_PREDICATE)
                       ? static_cast<void *>(&pred_val)
                       : static_cast<void *>(&occ_val);
  UINT data_size = (qtype == D3D11_QUERY_OCCLUSION_PREDICATE) ? sizeof(BOOL) : sizeof(UINT64);

  HRESULT hr = S_FALSE;
  while ((hr = ctx.GetData(iface, data_ptr, data_size, 0)) == S_FALSE) {
  }
  const int64_t wake_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
      clock::now().time_since_epoch()).count();
  gpu_thread.join();

  assert(hr == S_OK);
  if (qtype == D3D11_QUERY_OCCLUSION_PREDICATE) {
    assert(pred_val == (gpu_result != 0 ? TRUE : FALSE));
  } else {
    assert(occ_val == gpu_result);
  }
  assert(iface->TargetChunkSeqId() == 0);

  out_polls = g_perf.polls_other.load() - polls_before;
  out_parks = q.park_calls.load() - parks_before;
  out_extra_flushes = ctx.flush_calls.load() - flushes_before;
  const int64_t done_ns = gpu_done_ns.load(std::memory_order_acquire);
  out_wake_ms = wake_ns > done_ns ? double(wake_ns - done_ns) / 1e6 : 0.0;
}

int main() {
  const bool park_expected = env::getEnvVar("MADEIRA_D3D11_GETDATA_PARK") != "0";
  CommandQueue q;
  MTLD3D11ImmediateContext ctx(q);

  uint64_t ev_polls = 0, ev_parks = 0;
  double ev_wake_ms = 0.0;
  run_query_wait_case(ctx, q, D3D11_QUERY_EVENT, ev_polls, ev_parks, ev_wake_ms);

  uint64_t occ_polls = 0, occ_parks = 0, occ_flushes = 0;
  double occ_wake_ms = 0.0;
  run_occlusion_wait_case(ctx, q, D3D11_QUERY_OCCLUSION, false, 4242ULL, occ_polls, occ_parks, occ_flushes, occ_wake_ms);

  std::printf(
      "MODE=%s EVENT_POLLS=%llu PARKS=%llu WAKE_MS=%.3f OCC_POLLS=%llu OCC_PARKS=%llu OCC_FLUSHES=%llu OCC_WAKE_MS=%.3f MUTEX_HELD=%llu\n",
      park_expected ? "PARK_ON" : "PARK_OFF",
      (unsigned long long)ev_polls,
      (unsigned long long)ev_parks,
      ev_wake_ms,
      (unsigned long long)occ_polls,
      (unsigned long long)occ_parks,
      (unsigned long long)occ_flushes,
      occ_wake_ms,
      (unsigned long long)q.park_with_mutex_held.load());

  assert(q.park_with_mutex_held.load() == 0);
  if (park_expected) {
    assert(ev_parks > 0);
    assert(ev_polls < 500);
    assert(ev_wake_ms < 5.0);
    assert(occ_parks > 0);
    assert(occ_polls < 500);
    assert(occ_flushes == 0);
    assert(occ_wake_ms < 5.0);

    // Also verify OCCLUSION_PREDICATE (TRUE & FALSE) and deferred DoDeferredQuery
    uint64_t p_polls = 0, p_parks = 0, p_flushes = 0;
    double p_wake_ms = 0.0;
    run_occlusion_wait_case(ctx, q, D3D11_QUERY_OCCLUSION_PREDICATE, false, 7ULL, p_polls, p_parks, p_flushes, p_wake_ms);
    assert(p_parks > 0 && p_polls < 500 && p_flushes == 0 && p_wake_ms < 5.0);
    run_occlusion_wait_case(ctx, q, D3D11_QUERY_OCCLUSION_PREDICATE, true, 0ULL, p_polls, p_parks, p_flushes, p_wake_ms);
    assert(p_parks > 0 && p_polls < 500 && p_flushes == 0 && p_wake_ms < 5.0);
    run_occlusion_wait_case(ctx, q, D3D11_QUERY_OCCLUSION, true, 999ULL, p_polls, p_parks, p_flushes, p_wake_ms);
    assert(p_parks > 0 && p_polls < 500 && p_flushes == 0 && p_wake_ms < 5.0);

    // Also verify TIMESTAMP and TIMESTAMP_DISJOINT
    uint64_t ts_polls = 0, ts_parks = 0;
    double ts_wake_ms = 0.0;
    run_query_wait_case(ctx, q, D3D11_QUERY_TIMESTAMP, ts_polls, ts_parks, ts_wake_ms);
    assert(ts_parks > 0 && ts_polls < 500 && ts_wake_ms < 5.0);

    uint64_t dj_polls = 0, dj_parks = 0;
    double dj_wake_ms = 0.0;
    run_query_wait_case(ctx, q, D3D11_QUERY_TIMESTAMP_DISJOINT, dj_polls, dj_parks, dj_wake_ms);
    assert(dj_parks > 0 && dj_polls < 500 && dj_wake_ms < 5.0);

    // Verify D3D11_ASYNC_GETDATA_DONOTFLUSH semantics on early polls and spaced polls
    MTLD3D11Device dev;
    D3D11_QUERY_DESC desc{D3D11_QUERY_EVENT, 0};
    MTLD3D11EventQueryImpl<BOOL> q_dn(&dev, &desc);
    ctx.RecordDraw();
    ctx.End(&q_dn); // unsubmitted chunk!
    const uint64_t target_chunk = q.CurrentSeqId();
    const uint64_t commits_before = q.commit_calls.load();
    const uint64_t parks_before = q.park_calls.load();

    BOOL done = TRUE;
    // Early polls (< kEventPollsBeforePark) must neither flush nor park
    for (uint32_t i = 0; i < 8; ++i) {
      HRESULT hr = ctx.GetData(&q_dn, &done, sizeof(done), D3D11_ASYNC_GETDATA_DONOTFLUSH);
      assert(hr == S_FALSE && done == FALSE);
    }
    assert(q.commit_calls.load() == commits_before);
    assert(q.park_calls.load() == parks_before);

    // Spaced async polls (> 250us gap) reset burst and preserve DONOTFLUSH
    for (int i = 0; i < 4; ++i) {
      std::this_thread::sleep_for(std::chrono::microseconds(600));
      HRESULT hr = ctx.GetData(&q_dn, &done, sizeof(done), D3D11_ASYNC_GETDATA_DONOTFLUSH);
      assert(hr == S_FALSE && done == FALSE);
    }
    assert(q.commit_calls.load() == commits_before);
    assert(q.park_calls.load() == parks_before);

    // Tight burst on unsubmitted query flushes once after kEventPollsBeforePark and completes
    std::thread gpu_completer([&]() {
      while (q.commit_calls.load(std::memory_order_acquire) == commits_before) {
        std::this_thread::sleep_for(std::chrono::microseconds(200));
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(3));
      q.signaled_event_seq_id.store(q.GetCurrentEventSeqId(), std::memory_order_release);
      q.cpu_coherent.signal(target_chunk);
    });

    HRESULT hr = S_FALSE;
    while ((hr = ctx.GetData(&q_dn, &done, sizeof(done), D3D11_ASYNC_GETDATA_DONOTFLUSH)) == S_FALSE) {
    }
    gpu_completer.join();
    assert(hr == S_OK && done == TRUE);
    assert(q.commit_calls.load() == commits_before + 1);
    assert(q.park_calls.load() > parks_before);
    assert(q.park_with_mutex_held.load() == 0);
  } else {
    assert(ev_parks == 0);
  }
  return 0;
}
'''

    cpp_path = tmp_path / 'test_getdata_park.cpp'
    exe_path = tmp_path / 'test_getdata_park'
    cpp_path.write_text(harness, encoding='utf-8')

    cxx = os.environ.get('CXX', 'c++')
    comp, used_san = compile_with_sanitizer_fallback(cxx, cpp_path, exe_path)
    if comp.returncode != 0:
        print('FAIL: harness compile failed:\n' + comp.stderr)
        failures += 1
    else:
        check(True, f'harness compiled cleanly with -Wall -Wextra -Werror (ASan+UBSan={used_san})')

        env_on = dict(os.environ)
        env_on.pop('MADEIRA_D3D11_GETDATA_PARK', None)
        run_on = subprocess.run([str(exe_path)], env=env_on, capture_output=True, text=True)
        print('  ' + run_on.stdout.strip())
        if run_on.returncode != 0:
            print('FAIL: PARK_ON run failed:\n' + run_on.stderr)
            failures += 1

        env_off = dict(os.environ)
        env_off['MADEIRA_D3D11_GETDATA_PARK'] = '0'
        run_off = subprocess.run([str(exe_path)], env=env_off, capture_output=True, text=True)
        print('  ' + run_off.stdout.strip())
        if run_off.returncode != 0:
            print('FAIL: PARK_OFF run failed:\n' + run_off.stderr)
            failures += 1

        if run_on.returncode == 0 and run_off.returncode == 0:
            m_on = re.search(
                r'EVENT_POLLS=(\d+)\s+PARKS=(\d+)\s+WAKE_MS=([0-9.]+)\s+'
                r'OCC_POLLS=(\d+)\s+OCC_PARKS=(\d+)\s+OCC_FLUSHES=(\d+)\s+OCC_WAKE_MS=([0-9.]+)',
                run_on.stdout,
            )
            m_off = re.search(
                r'EVENT_POLLS=(\d+)\s+PARKS=(\d+)\s+WAKE_MS=([0-9.]+)\s+'
                r'OCC_POLLS=(\d+)\s+OCC_PARKS=(\d+)\s+OCC_FLUSHES=(\d+)\s+OCC_WAKE_MS=([0-9.]+)',
                run_off.stdout,
            )
            assert m_on and m_off
            polls_on, parks_on, wake_on = int(m_on.group(1)), int(m_on.group(2)), float(m_on.group(3))
            occ_polls_on, occ_parks_on, occ_flushes_on, occ_wake_on = (
                int(m_on.group(4)), int(m_on.group(5)), int(m_on.group(6)), float(m_on.group(7))
            )
            polls_off, parks_off = int(m_off.group(1)), int(m_off.group(2))
            occ_polls_off, occ_parks_off, occ_flushes_off = (
                int(m_off.group(4)), int(m_off.group(5)), int(m_off.group(6))
            )
            check(parks_on > 0 and parks_off == 0, f'event park enabled ({parks_on} parks) vs disabled via MADEIRA_D3D11_GETDATA_PARK=0 ({parks_off} parks)')
            check(wake_on < 5.0, f'event parked wake latency < 5 ms (got {wake_on:.3f} ms)')
            check(
                polls_off > polls_on * 20,
                f'event poll count dropped dramatically ({polls_on} parked vs {polls_off} unparked, {polls_off / max(polls_on, 1):.1f}x reduction)',
            )
            check(occ_parks_on > 0 and occ_parks_off == 0, f'occlusion park enabled ({occ_parks_on} parks) vs disabled ({occ_parks_off} parks)')
            check(occ_wake_on < 5.0, f'occlusion parked wake latency < 5 ms (got {occ_wake_on:.3f} ms)')
            check(
                occ_flushes_on == 0 and occ_flushes_off > 100,
                f'occlusion redundant Flush() eliminated ({occ_flushes_on} parked vs {occ_flushes_off} unparked)',
            )
            check(
                occ_polls_off > occ_polls_on * 20,
                f'occlusion poll count dropped dramatically ({occ_polls_on} parked vs {occ_polls_off} unparked, {occ_polls_off / max(occ_polls_on, 1):.1f}x reduction)',
            )

print('PASS' if failures == 0 else f'FAIL ({failures})')
sys.exit(1 if failures else 0)
