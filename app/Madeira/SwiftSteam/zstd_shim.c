// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

#include "zstd_shim.h"

// zstddeclib.c is Zstandard 1.5.7's own single-file decoder, unmodified
// (THIRD-PARTY-NOTICES.md says how it was generated). It comes without a
// header, so the two calls used here are declared as zstd.h declares them.
size_t ZSTD_decompress(void *dst, size_t dstCapacity,
                       const void *src, size_t compressedSize);
unsigned ZSTD_isError(size_t code);

size_t zstd_safe_decompress(void *dst, size_t dst_len,
                            const void *src, size_t src_len) {
    // One-shot decoding writes straight into dst and allocates only a
    // fixed-size context, so a frame's declared window or size costs no memory.
    size_t produced = ZSTD_decompress(dst, dst_len, src, src_len);
    return ZSTD_isError(produced) ? (size_t)-1 : produced;
}
