#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for concurrent zstd_safe_decompress in SwiftSteam/zstd_edu.c.

Verifies that zstd_safe_decompress scales across threads without a process-wide
mutex while keeping longjmp error recovery isolated per thread via _Thread_local.
No wall-clock timing verdicts are used; concurrency is proven deterministically
with a mutex/condvar rendezvous inside ZSTD_decompress.

Checks:
  1. Static: Meta's BSD notice stays in the header, g_zstd_safe_lock is gone,
     and g_zstd_err_jmp is _Thread_local.
  2. Deterministic parallel entry + TLS jmp_buf isolation (ASan + UBSan):
     - 4 threads enter ZSTD_decompress simultaneously (max_in_flight >= 4);
       fails deterministically if a mutex serializes them.
     - While one thread is paused mid-decode before a corrupt second block,
       sibling threads complete both a corrupt decode (longjmp + NULL reset)
       and a valid decode (return + NULL reset); the paused thread then hits
       CORRUPTION() and must longjmp cleanly to its own jmp_buf.
  3. Concurrent stress (standalone zstd_edu.c compiled with -std=c11 -Wall
     -Wextra -Werror under ASan+UBSan, and a second build under TSan):
     - 8 threads concurrently decompress real Zstd frames (4-stream Huffman +
       FSE, 1-stream Huffman + FSE, multi-block compressed, RLE, raw) while
       sibling threads feed corrupt/truncated frames and undersized output
       buffers; every valid output matches bit-for-bit, every corrupt or
       undersized call returns (size_t)-1, with zero sanitizer findings.

Needs cc (clang or gcc with ASan/UBSan/TSan) and python3.
"""
from pathlib import Path
import base64
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
zstd_c = root / 'app/Madeira/SwiftSteam/zstd_edu.c'
steam = zstd_c.parent
CC = os.environ.get('CC') or shutil.which('cc') or 'cc'
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


# ---------------------------------------------------------------- Part A: static
source = zstd_c.read_text()
require('Copyright (c) Meta Platforms, Inc. and affiliates.' in source[:600]
        and 'BSD-style license' in source[:600],
        "zstd_edu.c keeps Meta's BSD notice in the first 600 bytes")
require('g_zstd_safe_lock' not in source and 'pthread_mutex' not in source,
        'zstd_edu.c has no process-wide g_zstd_safe_lock mutex')
require(re.search(r'\bstatic\s+_Thread_local\s+jmp_buf\s*\*\s*g_zstd_err_jmp\b', source) is not None,
        'g_zstd_err_jmp is declared static _Thread_local')


# ---------------------------------------------------------------- Zstd fixtures
ZSTD_MAGIC = 0xFD2FB528


def make_huf4_payload():
    rng = random.Random(101)
    phrases = [
        b'Madeira parallel zstd decode test payload: ',
        b'steam_depot_chunk_0123456789_abcdef ',
        b'textures/skybox/cloud_layer_04.dds\n',
        b'shaders/dxbc/shadow_cascade_cs.cso\n',
    ]
    out = bytearray()
    for i in range(250):
        out.extend(phrases[i % len(phrases)])
        out.extend(f'idx={i:04d} val={rng.randrange(10000):04d}\n'.encode())
    return bytes(out[:8192])


def make_huf1_payload():
    return (b'The quick brown fox jumps over the lazy dog. '
            b'Madeira decodes Steam depot chunks in parallel! '
            b'0123456789 ABCDEFGHIJKLMNOPQRSTUVWXYZ abcdefghijklmnopqrstuvwxyz. '
            b'Repeated match: The quick brown fox jumps over the lazy dog. '
            b'Another match: Madeira decodes Steam depot chunks in parallel!')


# Real Zstd frames (zstd -3 --no-check) for make_huf4_payload (4-stream Huffman + FSE)
# and make_huf1_payload (1-stream Huffman + FSE) so the test needs no external zstd tool.
EMBEDDED_HUF4_ZST = base64.b64decode(
    'KLUv/QBYzRkAJvmBHlBr0wbbZjCEYCJMptv6V13VgmPJzhS5OUJ9Zo6znqQAawBtAIlnVXNii4VH'
    'LbvlT56rDfPql0g2Hy9xPLZGowA0CsIsidIkCuLQWBKDZqEQPCyLxsEsiUGTODunEs2yABwhDgYi'
    'YSALQ4OhLB4aBBAIzaJhHAyPB+aRoKy1gFkUggTJg/dZlRAEBQYDBXk0FpgFSUiYR5NoOQUYSYOC'
    'iEjgYTlQBCxJgwGRLCgeDfNQMEtDYRbF8mgiFAyGwUgcyYIicRwwSzIQ5iO9fGxU029y7eb9eM6R'
    'bXhG/51KPvv87tRvd1yty8r3jEZXT/v9WKIdWh3zzT215c/OfPLMXoZHWCOjklUv6zR/CvtjVdNe'
    'PdcpxKu0mtURvcronNZlIZV9zR57nf41bE/vLbeusXg1WwNOan2JvrK0VlbTNaTE50nKspOVhSer'
    'bvTJZt6pzLSDl3V+hT1lPHT8O7F2efDKhEiHekS0GjGJDitveJ5VSFQX63YIT96FdX4Q8VaWv13a'
    'J/vvhFd2RGqd7L6eRT9M/6ZjFxqv8rass106N48DP9Sm77S99ZB7+vt0+7stvDZbRj14/esW8RSL'
    'SVkqawuxx7sipbVql3rKslgX7y2qnixV75wqpq9t6ZpVbtOnp63ne9bb+6RauZrH13Otub6v1l5S'
    'f4w9dF8qnjyZx6STxbzrn2R2gSmoITiV2ep/NAZhZyRJ2xIoZUhF8AjB/ydwsw8u2EKAmFWlDPYY'
    'K9J7uFaYnPHQEnZsomJbL01rA8U7YaSia++mvVzZBucL42LAkMTGHcJZwKxaEIxq1M0OjJI1e1KI'
    'WfXYpQAPacyYVTu7dMf8iMucAAmKUNrgcGCWOnxpRksIGyJaJGqNOB6IXwCzhnolpjxrArB9S64/'
    'HQy/Skw0GPxwV4879gWC3/B/2bkyAprexdgHs2V1/TBku64vlWd1iK6oNDpFbp9KlWx4d0l6l4Ny'
    'YTilwRQAs31l7tHvUf9hFdLG+jZU/iBZlyhUF6Lasbi6qcYkIA+Xlg98GtTSuOz+aFsY8317EBOv'
    'HkxBpWmRrx+lCryrCGciASgIDsAGhySux69vgItCGIBZc1YB'
)

EMBEDDED_HUF1_ZST = base64.b64decode(
    'KLUv/QBYlQUAYssoJfCSVgeAKtnqFVJNyRhCUlKukvAsV1XV/fVfVcIWl16yiWwiJQSSGW34XIEp'
    'uu+L6XLk6M5Gk8FcKp3SEhs+N1Uao0x4Kcn+w6ODY0MjIkUZGBcWUAXFhEQExINDA8PC8wSEA4MC'
    'ggGBAIBDHDu3cuNh+5xgZeq0I6+/ZSp98mrF6ysbr4XuUHpds1l3ZvSSL/0ZX60805NDTEvJJ9Wq'
    '5cwiAQMABE0EXwnzUmYaKQ=='
)


def try_compress_zstd(data):
    """Return a Zstd frame using stdlib compression.zstd or the zstd CLI if available."""
    try:
        from compression import zstd
        return zstd.compress(data)
    except Exception:
        pass
    zstd_bin = shutil.which('zstd')
    if zstd_bin:
        res = subprocess.run([zstd_bin, '-3', '-q', '--no-check', '-c'],
                             input=data, capture_output=True)
        if res.returncode == 0:
            return res.stdout
    return None


def make_raw_frame(payload):
    """Build a valid single-segment Zstd frame with one Raw block (type 0)."""
    assert len(payload) <= 128 * 1024
    # FHD: single_segment=1 (0x20), fcs_flag=2 (4-byte FCS, 0x80) -> 0xA0
    block_hdr = (1 | (0 << 1) | (len(payload) << 3))
    return (struct.pack('<IBI', ZSTD_MAGIC, 0xA0, len(payload))
            + block_hdr.to_bytes(3, 'little') + payload)


def make_rle_frame(byte_val, count):
    """Build a valid single-segment Zstd frame with one RLE block (type 1)."""
    assert count <= 128 * 1024
    block_hdr = (1 | (1 << 1) | (count << 3))
    return (struct.pack('<IBI', ZSTD_MAGIC, 0xA0, count)
            + block_hdr.to_bytes(3, 'little') + bytes([byte_val]))


def extract_first_block(frame):
    """Return (block_type, block_payload_bytes) from a single-block Zstd frame."""
    assert struct.unpack_from('<I', frame, 0)[0] == ZSTD_MAGIC
    fhd = frame[4]
    fcs_flag = fhd >> 6
    ss_flag = (fhd >> 5) & 1
    did_flag = fhd & 3
    pos = 5 + (0 if ss_flag else 1) + [0, 1, 2, 4][did_flag]
    if ss_flag or fcs_flag:
        pos += [1, 2, 4, 8][fcs_flag]
    hdr = frame[pos] | (frame[pos + 1] << 8) | (frame[pos + 2] << 16)
    btype = (hdr >> 1) & 3
    bsize = hdr >> 3
    return btype, frame[pos + 3:pos + 3 + bsize]


def make_valid_then_corrupt_2block_frame():
    """Frame whose block 1 is valid compressed (allocates via malloc) and block 2 is reserved (CORRUPTION)."""
    btype, body = extract_first_block(EMBEDDED_HUF4_ZST)
    assert btype == 2
    # FHD=0x00 (not single segment, no FCS), Window_Descriptor=0x40 (256 KiB)
    blk1_hdr = (0 | (2 << 1) | (len(body) << 3)).to_bytes(3, 'little')
    blk2_hdr = (1 | (3 << 1) | (0 << 3)).to_bytes(3, 'little')  # block_type=3 -> CORRUPTION()
    return struct.pack('<IBB', ZSTD_MAGIC, 0x00, 0x40) + blk1_hdr + body + blk2_hdr


def make_multiblock_fixture():
    """Return (raw, comp) for a 2-block compressed frame."""
    huf4_raw = make_huf4_payload()
    rng = random.Random(202)
    big = bytearray()
    for i in range(20):
        big.extend(huf4_raw)
        big.extend(struct.pack('<I', i) * 32)
        big.extend(bytes(rng.choices(b'abcdef0123456789 \n', k=256)))
    big_raw = bytes(big[:160 * 1024])
    big_comp = try_compress_zstd(big_raw)
    if big_comp is not None:
        return big_raw, big_comp
    # Fallback without zstd tool: 2 valid compressed blocks in one frame.
    _, body = extract_first_block(EMBEDDED_HUF4_ZST)
    blk1 = (0 | (2 << 1) | (len(body) << 3)).to_bytes(3, 'little') + body
    blk2 = (1 | (2 << 1) | (len(body) << 3)).to_bytes(3, 'little') + body
    return huf4_raw + huf4_raw, struct.pack('<IBB', ZSTD_MAGIC, 0x00, 0x40) + blk1 + blk2


def make_corrupt_fixtures():
    """Return inputs guaranteed to trigger ERROR()/longjmp in zstd_edu.c."""
    hdr_noseg = struct.pack('<IBB', ZSTD_MAGIC, 0x00, 0x40)
    # Repeat-Huffman literals without a prior table (lit_type=3, size_fmt=0 -> 1-stream)
    repeat_huf_blk = (1 | (2 << 1) | (5 << 3)).to_bytes(3, 'little') + bytes([0x03, 0x00, 0x01, 0x00, 0x00])
    # Compressed block with reserved compression_modes bits set (raw 0-byte literals + 1 sequence + mode=0x03)
    bad_seq_mode_blk = (1 | (2 << 1) | (3 << 3)).to_bytes(3, 'little') + bytes([0x00, 0x01, 0x03])
    return [
        b'',                                                      # empty input
        b'\x28\xb5\x2f',                                          # truncated magic
        b'\xde\xad\xbe\xef\x00\x00\x00\x00',                      # non-Zstd magic
        struct.pack('<IB', ZSTD_MAGIC, 0x08),                     # reserved FHD bit set
        hdr_noseg + (1 | (3 << 1) | (0 << 3)).to_bytes(3, 'little'),  # reserved block type 3
        EMBEDDED_HUF4_ZST[:len(EMBEDDED_HUF4_ZST) // 3],          # truncated mid-block
        hdr_noseg + repeat_huf_blk,                               # repeat HUF table with no prior table
        hdr_noseg + bad_seq_mode_blk,                             # reserved sequence mode bits
    ]


# ---------------------------------------------------------------- C harnesses
BARRIER_HARNESS_C = r'''
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static void *zstd_test_malloc(size_t n);
#define malloc(n) zstd_test_malloc(n)
#include "zstd_edu.c"
#undef malloc

enum {
    MODE_OFF = 0,
    MODE_PARALLEL_ENTRY = 1,
    MODE_TLS_ISOLATION = 2,
};

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;
static int g_mode = MODE_OFF;

static int g_target = 0;
static int g_in_flight = 0;
static int g_max_in_flight = 0;
static int g_barrier_reached = 0;
static int g_timed_out = 0;

static int g_victim_paused = 0;
static int g_siblings_done = 0;
static int g_siblings_before_resume = -1;
static int g_iso_timed_out = 0;

static _Thread_local int tls_hook_seen = 0;
static _Thread_local int tls_is_victim = 0;

static struct timespec deadline_ms(long ms) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += ms / 1000;
    ts.tv_nsec += (ms % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    return ts;
}

static void *zstd_test_malloc(size_t n) {
    if (g_mode == MODE_PARALLEL_ENTRY && !tls_hook_seen) {
        tls_hook_seen = 1;
        pthread_mutex_lock(&g_mu);
        g_in_flight++;
        if (g_in_flight > g_max_in_flight) {
            g_max_in_flight = g_in_flight;
        }
        if (g_in_flight >= g_target) {
            g_barrier_reached = 1;
            pthread_cond_broadcast(&g_cv);
        } else {
            struct timespec ts = deadline_ms(2000);
            while (!g_barrier_reached && !g_timed_out) {
                if (pthread_cond_timedwait(&g_cv, &g_mu, &ts) == ETIMEDOUT) {
                    g_timed_out = 1;
                    pthread_cond_broadcast(&g_cv);
                    break;
                }
            }
        }
        g_in_flight--;
        pthread_mutex_unlock(&g_mu);
    } else if (g_mode == MODE_TLS_ISOLATION && tls_is_victim && !tls_hook_seen) {
        tls_hook_seen = 1;
        pthread_mutex_lock(&g_mu);
        g_victim_paused = 1;
        pthread_cond_broadcast(&g_cv);
        struct timespec ts = deadline_ms(2000);
        while (g_siblings_done < 2 && !g_iso_timed_out) {
            if (pthread_cond_timedwait(&g_cv, &g_mu, &ts) == ETIMEDOUT) {
                g_iso_timed_out = 1;
                break;
            }
        }
        g_siblings_before_resume = g_siblings_done;
        pthread_mutex_unlock(&g_mu);
    }
    return malloc(n);
}

static uint8_t *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(2); }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *buf = malloc((size_t)(sz > 0 ? sz : 1));
    if (!buf) { exit(2); }
    if (sz > 0 && fread(buf, 1, (size_t)sz, f) != (size_t)sz) { exit(2); }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

typedef struct {
    const uint8_t *comp;
    size_t comp_len;
    const uint8_t *expected;
    size_t expected_len;
    int ok;
} parallel_arg_t;

static void *parallel_worker(void *p) {
    parallel_arg_t *a = (parallel_arg_t *)p;
    tls_hook_seen = 0;
    uint8_t *dst = malloc(a->expected_len);
    size_t n = zstd_safe_decompress(dst, a->expected_len, a->comp, a->comp_len);
    a->ok = (n == a->expected_len && memcmp(dst, a->expected, a->expected_len) == 0);
    free(dst);
    return NULL;
}

typedef struct {
    const uint8_t *frame;
    size_t frame_len;
    size_t dst_cap;
    size_t ret;
} victim_arg_t;

static void *victim_worker(void *p) {
    victim_arg_t *a = (victim_arg_t *)p;
    tls_hook_seen = 0;
    tls_is_victim = 1;
    uint8_t *dst = malloc(a->dst_cap);
    a->ret = zstd_safe_decompress(dst, a->dst_cap, a->frame, a->frame_len);
    free(dst);
    tls_is_victim = 0;
    return NULL;
}

static void *sibling_corrupt_worker(void *p) {
    (void)p;
    uint8_t bad[8] = {0xde, 0xad, 0xbe, 0xef, 0, 0, 0, 0};
    uint8_t dst[64];
    size_t n = zstd_safe_decompress(dst, sizeof(dst), bad, sizeof(bad));
    if (n != (size_t)-1) {
        fprintf(stderr, "sibling corrupt expected -1 got %zu\n", n);
        exit(10);
    }
    pthread_mutex_lock(&g_mu);
    g_siblings_done++;
    pthread_cond_broadcast(&g_cv);
    pthread_mutex_unlock(&g_mu);
    return NULL;
}

static void *sibling_valid_worker(void *p) {
    parallel_arg_t *a = (parallel_arg_t *)p;
    uint8_t *dst = malloc(a->expected_len);
    size_t n = zstd_safe_decompress(dst, a->expected_len, a->comp, a->comp_len);
    a->ok = (n == a->expected_len && memcmp(dst, a->expected, a->expected_len) == 0);
    free(dst);
    pthread_mutex_lock(&g_mu);
    g_siblings_done++;
    pthread_cond_broadcast(&g_cv);
    pthread_mutex_unlock(&g_mu);
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 6) {
        fprintf(stderr, "usage: barrier <huf4.zst> <huf4.raw> <huf1.zst> <huf1.raw> <2blk_corrupt.zst>\n");
        return 2;
    }
    size_t h4_clen, h4_rlen, h1_clen, h1_rlen, v2_len;
    uint8_t *h4_comp = read_file(argv[1], &h4_clen);
    uint8_t *h4_raw  = read_file(argv[2], &h4_rlen);
    uint8_t *h1_comp = read_file(argv[3], &h1_clen);
    uint8_t *h1_raw  = read_file(argv[4], &h1_rlen);
    uint8_t *v2_comp = read_file(argv[5], &v2_len);

    int fails = 0;

    /* Phase 1: 4 threads simultaneously inside ZSTD_decompress */
    g_mode = MODE_PARALLEL_ENTRY;
    g_target = 4;
    g_in_flight = 0;
    g_max_in_flight = 0;
    g_barrier_reached = 0;
    g_timed_out = 0;

    pthread_t p_tids[4];
    parallel_arg_t p_args[4];
    for (int i = 0; i < 4; i++) {
        p_args[i] = (parallel_arg_t){ h4_comp, h4_clen, h4_raw, h4_rlen, 0 };
        pthread_create(&p_tids[i], NULL, parallel_worker, &p_args[i]);
    }
    int all_ok = 1;
    for (int i = 0; i < 4; i++) {
        pthread_join(p_tids[i], NULL);
        if (!p_args[i].ok) all_ok = 0;
    }
    g_mode = MODE_OFF;
    printf("PARALLEL max_in_flight=%d barrier_reached=%d outputs_ok=%d\n",
           g_max_in_flight, g_barrier_reached, all_ok);
    if (!(g_barrier_reached == 1 && g_max_in_flight >= 4 && all_ok == 1)) {
        fails++;
    }

    /* Phase 2: paused thread retains its own _Thread_local jmp_buf across sibling longjmp + valid return */
    g_mode = MODE_TLS_ISOLATION;
    g_victim_paused = 0;
    g_siblings_done = 0;
    g_siblings_before_resume = -1;
    g_iso_timed_out = 0;

    pthread_t t_victim, t_sib_corrupt, t_sib_valid;
    victim_arg_t v_arg = { v2_comp, v2_len, h4_rlen * 2, 0 };
    parallel_arg_t s_arg = { h1_comp, h1_clen, h1_raw, h1_rlen, 0 };
    pthread_create(&t_victim, NULL, victim_worker, &v_arg);

    pthread_mutex_lock(&g_mu);
    while (!g_victim_paused) {
        pthread_cond_wait(&g_cv, &g_mu);
    }
    pthread_mutex_unlock(&g_mu);

    pthread_create(&t_sib_corrupt, NULL, sibling_corrupt_worker, NULL);
    pthread_create(&t_sib_valid, NULL, sibling_valid_worker, &s_arg);

    pthread_join(t_victim, NULL);
    pthread_join(t_sib_corrupt, NULL);
    pthread_join(t_sib_valid, NULL);
    g_mode = MODE_OFF;

    int victim_recovered = (v_arg.ret == (size_t)-1);
    printf("TLS_ISOLATION siblings_before_resume=%d victim_recovered=%d sibling_valid_ok=%d\n",
           g_siblings_before_resume, victim_recovered, s_arg.ok);
    if (!(g_siblings_before_resume == 2 && victim_recovered == 1 && s_arg.ok == 1)) {
        fails++;
    }

    free(h4_comp); free(h4_raw); free(h1_comp); free(h1_raw); free(v2_comp);
    return fails ? 1 : 0;
}
'''

STRESS_HARNESS_C = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "zstd_edu.h"

typedef struct {
    uint8_t *comp;
    size_t comp_len;
    uint8_t *raw;
    size_t raw_len;
} valid_vec_t;

typedef struct {
    uint8_t *data;
    size_t len;
} bad_vec_t;

static valid_vec_t g_valid[5];
static int g_num_valid = 5;
static bad_vec_t g_bad[8];
static int g_num_bad = 8;

static pthread_mutex_t g_start_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_start_cv = PTHREAD_COND_INITIALIZER;
static int g_ready = 0;
static int g_go = 0;

static void sync_start(int total_threads) {
    pthread_mutex_lock(&g_start_mu);
    g_ready++;
    if (g_ready == total_threads) {
        g_go = 1;
        pthread_cond_broadcast(&g_start_cv);
    } else {
        while (!g_go) {
            pthread_cond_wait(&g_start_cv, &g_start_mu);
        }
    }
    pthread_mutex_unlock(&g_start_mu);
}

static uint8_t *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(2); }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *buf = malloc((size_t)(sz > 0 ? sz : 1));
    if (!buf) { exit(2); }
    if (sz > 0 && fread(buf, 1, (size_t)sz, f) != (size_t)sz) { exit(2); }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

typedef struct {
    int tid;
    int role; /* 0 = valid, 1 = corrupt, 2 = undersized */
    int ok;
    int ops;
} worker_t;

static void *stress_worker(void *p) {
    worker_t *w = (worker_t *)p;
    sync_start(8);

    if (w->role == 0) {
        size_t max_raw = 0;
        for (int i = 0; i < g_num_valid; i++) {
            if (g_valid[i].raw_len > max_raw) max_raw = g_valid[i].raw_len;
        }
        uint8_t *dst = malloc(max_raw);
        if (!dst) { w->ok = 0; return NULL; }
        int ok = 1;
        for (int iter = 0; iter < 40; iter++) {
            const valid_vec_t *v = &g_valid[(w->tid + iter) % g_num_valid];
            size_t n = zstd_safe_decompress(dst, v->raw_len, v->comp, v->comp_len);
            if (n != v->raw_len || memcmp(dst, v->raw, v->raw_len) != 0) {
                fprintf(stderr, "thread %d iter %d valid decode mismatch: got %zu expected %zu\n",
                        w->tid, iter, n, v->raw_len);
                ok = 0;
                break;
            }
            w->ops++;
        }
        free(dst);
        w->ok = ok;
    } else if (w->role == 1) {
        uint8_t dst[16384];
        int ok = 1;
        for (int iter = 0; iter < 80; iter++) {
            const bad_vec_t *b = &g_bad[iter % g_num_bad];
            size_t n = zstd_safe_decompress(dst, sizeof(dst), b->data, b->len);
            if (n != (size_t)-1) {
                fprintf(stderr, "thread %d iter %d corrupt vec %d returned %zu (expected -1)\n",
                        w->tid, iter, iter % g_num_bad, n);
                ok = 0;
                break;
            }
            w->ops++;
        }
        w->ok = ok;
    } else {
        int ok = 1;
        for (int iter = 0; iter < 80; iter++) {
            const valid_vec_t *v = &g_valid[iter % g_num_valid];
            size_t caps[4] = { 0, 1, v->raw_len / 2, v->raw_len - 1 };
            size_t cap = caps[(iter / g_num_valid) % 4];
            /* Exact allocation lets ASan catch any 1-byte overflow past dst_len. */
            uint8_t *dst = malloc(cap > 0 ? cap : 1);
            size_t n = zstd_safe_decompress(dst, cap, v->comp, v->comp_len);
            free(dst);
            if (n != (size_t)-1) {
                fprintf(stderr, "thread %d iter %d undersized cap=%zu (need %zu) returned %zu\n",
                        w->tid, iter, cap, v->raw_len, n);
                ok = 0;
                break;
            }
            w->ops++;
        }
        w->ok = ok;
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: stress <fixture_dir>\n");
        return 2;
    }
    const char *dir = argv[1];
    char path[1024];
    for (int i = 0; i < g_num_valid; i++) {
        snprintf(path, sizeof(path), "%s/valid_%d.zst", dir, i);
        g_valid[i].comp = read_file(path, &g_valid[i].comp_len);
        snprintf(path, sizeof(path), "%s/valid_%d.raw", dir, i);
        g_valid[i].raw = read_file(path, &g_valid[i].raw_len);
    }
    for (int i = 0; i < g_num_bad; i++) {
        snprintf(path, sizeof(path), "%s/bad_%d.zst", dir, i);
        g_bad[i].data = read_file(path, &g_bad[i].len);
    }

    pthread_t tids[8];
    worker_t workers[8];
    for (int t = 0; t < 8; t++) {
        int role = (t < 6) ? 0 : (t == 6 ? 1 : 2);
        workers[t] = (worker_t){ t, role, 0, 0 };
        pthread_create(&tids[t], NULL, stress_worker, &workers[t]);
    }

    int ok = 1;
    int total_ops = 0;
    for (int t = 0; t < 8; t++) {
        pthread_join(tids[t], NULL);
        if (!workers[t].ok) ok = 0;
        total_ops += workers[t].ops;
    }

    for (int i = 0; i < g_num_valid; i++) { free(g_valid[i].comp); free(g_valid[i].raw); }
    for (int i = 0; i < g_num_bad; i++) { free(g_bad[i].data); }

    printf("STRESS ok=%d total_ops=%d\n", ok, total_ops);
    return ok ? 0 : 1;
}
'''


# ---------------------------------------------------------------- Part B: build & run
with tempfile.TemporaryDirectory(prefix='madeira-zstd-parallel-') as tmp:
    work = Path(tmp)
    fixtures = work / 'fixtures'
    fixtures.mkdir()

    huf4_raw = make_huf4_payload()
    huf1_raw = make_huf1_payload()
    multi_raw, multi_comp = make_multiblock_fixture()
    rle_raw = bytes([0x5A]) * 16384
    rle_comp = make_rle_frame(0x5A, len(rle_raw))
    raw_payload = bytes((i * 37 + 13) & 0xFF for i in range(4096))
    raw_comp = make_raw_frame(raw_payload)

    valid_vectors = [
        (EMBEDDED_HUF4_ZST, huf4_raw),
        (EMBEDDED_HUF1_ZST, huf1_raw),
        (multi_comp, multi_raw),
        (rle_comp, rle_raw),
        (raw_comp, raw_payload),
    ]
    for i, (comp, raw) in enumerate(valid_vectors):
        (fixtures / f'valid_{i}.zst').write_bytes(comp)
        (fixtures / f'valid_{i}.raw').write_bytes(raw)
    for i, bad in enumerate(make_corrupt_fixtures()):
        (fixtures / f'bad_{i}.zst').write_bytes(bad)

    two_blk_corrupt = fixtures / 'two_blk_corrupt.zst'
    two_blk_corrupt.write_bytes(make_valid_then_corrupt_2block_frame())

    (work / 'barrier_harness.c').write_text(BARRIER_HARNESS_C)
    (work / 'stress_harness.c').write_text(STRESS_HARNESS_C)

    # LeakSanitizer is off because zstd_edu.c intentionally leaves pre-error heap
    # allocations unclaimed on corrupt-input longjmp (documented in zstd_edu.c).
    san_env = dict(os.environ,
                   ASAN_OPTIONS='detect_leaks=0',
                   UBSAN_OPTIONS='print_stacktrace=1:halt_on_error=1',
                   TSAN_OPTIONS='halt_on_error=1')

    # 1. Deterministic concurrency & TLS jmp_buf isolation proof (ASan + UBSan)
    barrier_exe = work / 'barrier_check'
    b_compile = subprocess.run(
        [CC, '-std=c11', '-Wall', '-Wextra', '-Werror', '-g', '-O1',
         '-fsanitize=address,undefined', '-pthread', f'-I{steam}',
         str(work / 'barrier_harness.c'), '-o', str(barrier_exe)],
        capture_output=True, text=True,
    )
    require(b_compile.returncode == 0,
            'barrier harness compiles with -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined')
    if b_compile.returncode != 0:
        sys.stdout.write(b_compile.stderr[-3000:])
    else:
        b_run = subprocess.run(
            [str(barrier_exe),
             str(fixtures / 'valid_0.zst'), str(fixtures / 'valid_0.raw'),
             str(fixtures / 'valid_1.zst'), str(fixtures / 'valid_1.raw'),
             str(two_blk_corrupt)],
            env=san_env, capture_output=True, text=True, timeout=30,
        )
        out = b_run.stdout
        m_par = re.search(r'PARALLEL max_in_flight=(\d+) barrier_reached=(\d+) outputs_ok=(\d+)', out)
        par_ok = bool(m_par and int(m_par.group(1)) >= 4 and m_par.group(2) == '1' and m_par.group(3) == '1')
        require(par_ok,
                f'4 threads enter ZSTD_decompress concurrently ({m_par.group(0) if m_par else out.strip()})')

        m_iso = re.search(r'TLS_ISOLATION siblings_before_resume=(\d+) victim_recovered=(\d+) sibling_valid_ok=(\d+)', out)
        iso_ok = bool(m_iso and m_iso.group(1) == '2' and m_iso.group(2) == '1' and m_iso.group(3) == '1')
        require(iso_ok,
                f'paused thread preserves its own _Thread_local jmp_buf across sibling longjmp and valid return '
                f'({m_iso.group(0) if m_iso else out.strip()})')
        require(b_run.returncode == 0, 'deterministic concurrency & TLS isolation harness exits clean under ASan+UBSan')
        if b_run.returncode != 0 and b_run.stderr:
            sys.stdout.write(b_run.stderr[-3000:])

    # 2. Standalone zstd_edu.c builds + 8-thread stress under ASan+UBSan and TSan
    for label, san_flag in [('ASan+UBSan', '-fsanitize=address,undefined'),
                            ('TSan', '-fsanitize=thread')]:
        obj = work / f'zstd_edu_{label}.o'
        exe = work / f'stress_{label}'
        c_obj = subprocess.run(
            [CC, '-c', '-std=c11', '-Wall', '-Wextra', '-Werror', '-g', '-O1',
             san_flag, str(zstd_c), '-o', str(obj)],
            capture_output=True, text=True,
        )
        require(c_obj.returncode == 0,
                f'zstd_edu.c compiles clean with -std=c11 -Wall -Wextra -Werror {san_flag}')
        if c_obj.returncode != 0:
            sys.stdout.write(c_obj.stderr[-3000:])
            continue

        c_link = subprocess.run(
            [CC, '-std=c11', '-Wall', '-Wextra', '-Werror', '-g', '-O1',
             san_flag, '-pthread', f'-I{steam}',
             str(work / 'stress_harness.c'), str(obj), '-o', str(exe)],
            capture_output=True, text=True,
        )
        require(c_link.returncode == 0, f'8-thread stress harness links with {label}')
        if c_link.returncode != 0:
            sys.stdout.write(c_link.stderr[-3000:])
            continue

        s_run = subprocess.run(
            [str(exe), str(fixtures)],
            env=san_env, capture_output=True, text=True, timeout=60,
        )
        m_st = re.search(r'STRESS ok=(\d+) total_ops=(\d+)', s_run.stdout)
        require(s_run.returncode == 0 and bool(m_st and m_st.group(1) == '1' and int(m_st.group(2)) == 400),
                f'8-thread valid/corrupt/undersized stress passes clean under {label} '
                f'({m_st.group(0) if m_st else s_run.stdout.strip()})')
        if s_run.returncode != 0 and s_run.stderr:
            sys.stdout.write(s_run.stderr[-3000:])

if failures:
    print(f'check-zstd-parallel: {failures} FAILED')
    sys.exit(1)
print('check-zstd-parallel: PASS')
