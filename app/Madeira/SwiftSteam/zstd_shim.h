// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

#ifndef zstd_shim_h
#define zstd_shim_h

#include <stddef.h>

/// Decodes a whole zstd payload (a Steam "VSZa" chunk's frame) into `dst`.
/// Returns the bytes written, or (size_t)-1 for a corrupt or truncated frame
/// or one that does not fit in `dst_len`. Safe to call from several threads.
size_t zstd_safe_decompress(void *dst, size_t dst_len,
                            const void *src, size_t src_len);

/// The educational decoder used before (zstd_edu.c), same contract:
/// env.MADEIRA_STEAM_ZSTD_LIB = 0 brings it back.
size_t zstd_edu_safe_decompress(void *dst, size_t dst_len,
                                const void *src, size_t src_len);

#endif
