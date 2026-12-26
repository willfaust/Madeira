/* SPDX-License-Identifier: LGPL-2.1-or-later
 * pukey-binned3-layout host check, written for our port by camhawk. The layout
 * fix it tests is ported from Horoshik/Madeira-Pukey 81ee053 (credit Horoshik;
 * finding by Coratol-Rirris, willfaust/Madeira issue 667).
 * pukey-binned3-layout host check. With no argument: synthetic text. With a
 * path: that Win64-Shipping exe's .text (read only, never run). Build:
 * cc -I build/ntdll-unix tests/host/check-pukey-binned3.c */
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "pukey_binned3.h"

static void put_limit(unsigned char *t, size_t at) { t[at - 1] = 0xb8; memcpy(t + at, "\xff\xff\xff\x7f", 4); }

static void check_set(unsigned char *t, size_t where, unsigned mb)
{
    unsigned i;
    pukey_set_layout(t + where, mb);
    for (i = 0; i < PUKEY_LIMIT_COUNT; i++) {
        unsigned v; memcpy(&v, t + where + pukey_limit_delta[i], 4);
        assert(v == (mb << 21) - 1);   /* 2 * stride - 1 */
    }
    assert(!memcmp(t + where + PUKEY_INTMAX_DELTA, "\xff\xff\xff\x7f", 4));
}

int main(int argc, char **argv)
{
    size_t len = 0x20000, where = 0, base = 0x1234; unsigned i, n;
    unsigned char *t;
    if (argc == 2) {
        FILE *f = fopen(argv[1], "rb"); unsigned char hdr[4096]; unsigned pe, opt, raw, rs;
        assert(f && fread(hdr, 1, sizeof hdr, f) == sizeof hdr);
        memcpy(&pe, hdr + 0x3c, 4); opt = *(unsigned short *)(hdr + pe + 20);
        memcpy(&rs, hdr + pe + 24 + opt + 16, 4); memcpy(&raw, hdr + pe + 24 + opt + 20, 4);
        t = malloc(rs); fseek(f, raw, SEEK_SET); assert(fread(t, 1, rs, f) == rs); fclose(f);
        n = pukey_find_layout(t, rs, &where);
        printf("matches=%u first_rva=0x%zx\n", n, n ? where + 0x1000 : 0);
        if (n == 1) { check_set(t, where, 32); assert(pukey_find_layout(t, rs, &where) == 0); puts("PASS on file: one match, 12 limits set, INT_MAX kept, no second match"); }
        return n == 1 ? 0 : 1;
    }
    t = calloc(1, len);
    for (i = 0; i < PUKEY_LIMIT_COUNT; i++) put_limit(t, base + pukey_limit_delta[i]);
    memcpy(t + base + PUKEY_INTMAX_DELTA, "\xff\xff\xff\x7f", 4);
    assert(pukey_find_layout(t, len, &where) == 1 && where == base);
    t[base + pukey_limit_delta[5] - 1] = 0x90;          /* one operand not after a mov: no match */
    assert(pukey_find_layout(t, len, &where) == 0);
    t[base + pukey_limit_delta[5] - 1] = 0xbb;
    memcpy(t + base + 0x10000 - 1, t + base - 1, PUKEY_SPAN + 1); /* two copies: found twice, caller refuses */
    assert(pukey_find_layout(t, len, &where) == 2);
    memset(t + base + 0x10000 - 1, 0, PUKEY_SPAN + 1);
    /* pukey-binned3-auto: sizes and the pick per address map */
    assert(pukey_slot_ok(16) && pukey_slot_ok(32) && pukey_slot_ok(256) && pukey_slot_ok(512));
    assert(!pukey_slot_ok(0) && !pukey_slot_ok(8) && !pukey_slot_ok(48) && !pukey_slot_ok(1024) && !pukey_slot_ok(-1));
    assert(pukey_auto_slot(0x8000000000ull) == 512 && 512u * PUKEY_CLASS_COUNT == 24576u);
    assert(pukey_auto_slot(0x7180000000ull) == 32 && pukey_auto_slot(0xfc0000000ull) == 32);
    assert(pukey_auto_slot(0x458000000ull) == 32 && pukey_auto_slot(0) == 32);
    /* pukey-room-fit: the free ranges of player logs */
    assert(pukey_fit_slot(512, 0x7c00000000ull - 0x7600000000ull) == 512);   /* no helper before it: granted at 0x7600000000 */
    assert(pukey_fit_slot(512, 0x7a00000000ull - 0x7400004000ull) == 256);   /* window at 0x7a00000000 (iPhone17,3 306) */
    assert(pukey_fit_slot(512, 0x7900000000ull - 0x7402000000ull) == 256);   /* windows at 0x79 and 0x7a (iPad15,8 304) */
    assert(pukey_fit_slot(512, 0x100000000ull) == 64 && pukey_fit_slot(512, 0x1000) == 32);
    assert(pukey_fit_slot(512, 0) == 512 && pukey_fit_slot(32, 0x1000) == 32);
    { unsigned char c[0x6000]; unsigned mb;
      for (mb = 16; mb <= 512; mb *= 2) { memcpy(c, t + base - 1, PUKEY_SPAN + 1); check_set(c, 1, mb); } }
    check_set(t, base, 16);
    assert(pukey_find_layout(t, len, &where) == 0);      /* already changed: no match, no double patch */
    puts("PASS synthetic");
    return 0;
}
