/* SPDX-License-Identifier: LGPL-2.1-or-later
 *
 * pukey-binned3-layout (Madeira): in-memory slot size for the FMallocBinned3
 * allocator of PUKEY GODDESS SHOT TRICK / Drunken Goddess Reflux (UE 5.8, Win64
 * Shipping). The game reserves 48 slots x 1 GiB = 48 GiB (MEM_RESERVE |
 * MEM_TOP_DOWN) before its first frame, which iOS cannot give.
 *
 * Ported from Horoshik/Madeira-Pukey (commit 81ee053, Dec 13 2026, file
 * build/ntdll-unix/pukey_binned3.h, GPL-3.0 fork of Madeira; this file keeps
 * the LGPL-2.1-or-later notice of virtual_ios.c). Credit: Horoshik. Original
 * finding (48 x 1 GiB Binned3 slots, limit constants): Coratol-Rirris,
 * willfaust/Madeira issue 667. Port by camhawk.
 *
 * Change from Horoshik's version: instead of one fixed RVA list plus a SHA-256
 * of one game build, find the 12 limit operands by their fixed spacing, so a
 * game update that only moves the allocator (seen: +0xe0 between two builds)
 * still matches. Every check must pass or nothing is changed.
 */
#ifndef MADEIRA_PUKEY_BINNED3_H
#define MADEIRA_PUKEY_BINNED3_H

#define PUKEY_CLASS_COUNT 48u
#define PUKEY_LIMIT_COUNT 12u

/* Distance of each limit operand (the imm32 of a mov r32, 0x7fffffff) from the
 * first one. Same in both builds seen (Horoshik's RVA 0x11ad39c, and the build
 * in VertXcorporation's Dec 13 release at RVA 0x11ad47c). */
static const unsigned int pukey_limit_delta[PUKEY_LIMIT_COUNT] = {
    0x0000, 0x0159, 0x03e7, 0x0545, 0x2c28, 0x2cb5,
    0x2f11, 0x3363, 0x45cb, 0x4d51, 0x4db4, 0x51b7
};
/* An unrelated INT_MAX in the same code; it must be there and stays unchanged. */
#define PUKEY_INTMAX_DELTA 0x5714u
#define PUKEY_SPAN (PUKEY_INTMAX_DELTA + 4u)

static int pukey_is_limit( const unsigned char *p )
{
    /* imm32 0x7fffffff right after a mov r32, imm32 opcode (B8+r; REX.B 41 for r8d-r15d). */
    return p[-1] >= 0xb8 && p[-1] <= 0xbf && p[0] == 0xff && p[1] == 0xff && p[2] == 0xff && p[3] == 0x7f;
}

static int pukey_match_at( const unsigned char *text, size_t len, size_t off )
{
    unsigned int i;
    if (off < 1 || off + PUKEY_SPAN > len) return 0;
    for (i = 0; i < PUKEY_LIMIT_COUNT; i++)
        if (!pukey_is_limit( text + off + pukey_limit_delta[i] )) return 0;
    return !memcmp( text + off + PUKEY_INTMAX_DELTA, "\xff\xff\xff\x7f", 4 );
}

/* Returns the number of places where the whole pattern matches; *where gets the
 * first. The caller changes bytes only when this is exactly 1. */
static unsigned int pukey_find_layout( const unsigned char *text, size_t len, size_t *where )
{
    unsigned int found = 0;
    size_t off;
    if (len < PUKEY_SPAN + 1) return 0;
    for (off = 1; off + PUKEY_SPAN <= len; off++)
    {
        if (text[off + 3] != 0x7f || text[off] != 0xff) continue;
        if (!pukey_match_at( text, len, off )) continue;
        if (!found++) *where = off;
    }
    return found;
}

/* pukey-binned3-auto: 16, 32, 64, 128, 256 or 512 MiB per slot. */
static int pukey_slot_ok( long long mb )
{
    return mb >= 16 && mb <= 512 && !(mb & (mb - 1));
}

/* The slot size for a launch that names none. 512 is what every run with frames had
 * (a player's edited exe: "[jumbo#1] ... size=0x600000000 (24576 MB) ... st=0x0", 216-225).
 * task_max is TASK_VM_INFO.max_address: 512 GB maps end at 0x8000000000; a 454 GB, 63 GB or
 * 17 GB map has no 24 GB hole beside the rest, so it gets 32 (1536 MiB in all). */
static unsigned int pukey_auto_slot( unsigned long long task_max )
{
    return task_max >= 0x7c00000000ull ? 512 : 32;
}

/* pukey-room-fit: the auto slot, made smaller until all 48 slots fit the biggest free range. A 32-bit helper
 * (the Visual C++ installer the game starts) holds a 4 GB window at 0x7a00000000 or below for the rest of the
 * session, and 24 GB no longer fits: 0x7400014000 to 0x7a00000000 is 80 KB short. 256 MiB (12 GB) drew frames
 * on a device. room is 0 when it could not be measured: the auto slot stays. */
static unsigned int pukey_fit_slot( unsigned int mb, unsigned long long room )
{
    while (room && mb > 32 && ((unsigned long long)mb * PUKEY_CLASS_COUNT << 20) > room) mb /= 2;
    return mb;
}

/* Limit = 2 * slot - 1: 512 -> 0x3fffffff, 32 -> 0x03ffffff, 16 -> 0x01ffffff. Only the
 * operand's top byte differs from the original 0x7fffffff. */
static void pukey_set_layout( unsigned char *first, unsigned int mb )
{
    unsigned int i;
    for (i = 0; i < PUKEY_LIMIT_COUNT; i++)
        first[pukey_limit_delta[i] + 3] = (unsigned char)(((mb << 21) - 1) >> 24);
}
#endif
