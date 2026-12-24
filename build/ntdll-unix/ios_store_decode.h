/* ios_store_decode.h - generic AArch64 store decoder (rev=gen-store-1).
 *
 * Pure C, no Mach or Wine types, so it is host-testable (tests/store_decode_test.c).
 * One decoder for every AArch64 store form that can fault on a guest write into a JIT/alias
 * page, replacing the add-one-form-at-a-time chain (ml629 STP Q, ml350 STRB-reg, bo3 STP D ...).
 * Used by signal_arm64_ios.c only AFTER the existing per-form emulators declined, and only
 * when env.MADEIRA_GEN_STORE != 0.
 *
 * Covered: STR/STRB/STRH/STR (GPR) and STR B/H/S/D/Q (SIMD&FP) in unsigned-offset, unscaled
 * (STUR), pre-index, post-index, register-offset and unprivileged (STTR) forms; STP/STNP of
 * W/X/S/D/Q; ST1 (1-4 regs), ST2, ST3, ST4 multiple structures (no-offset, post-index imm/reg);
 * ST1-ST4 single structure (lane), all sizes, no-offset and post-index.
 * Not covered (other code paths own them): STLR/STLUR, STXR, CAS*, atomics, STGP, SVE, SME.
 */
#ifndef IOS_STORE_DECODE_H
#define IOS_STORE_DECODE_H
#include <stdint.h>
#include <string.h>

struct ios_gen_store
{
    uint64_t ea;        /* lowest byte written */
    unsigned size;      /* bytes written, <= 64 */
    unsigned char data[64];
    int      wb;        /* base register writeback needed */
    unsigned rn;        /* base register number (31 = SP) */
    uint64_t base_new;  /* value for Rn when wb */
    const char *kind;
};

#define IOS_GS_X(x, r) ((r) == 31 ? 0ULL : (x)[r])   /* Rt/Rm 31 = XZR */

/* x[0..30] = X0..X30, x[31] = SP.  v[i] = 16 bytes of Vi.  Returns 1 if insn is a covered store. */
static inline int ios_gen_store_decode( uint32_t insn, const uint64_t *x, const unsigned char (*v)[16],
                                        struct ios_gen_store *o )
{
    memset( o, 0, sizeof(*o) );
    const unsigned rt = insn & 31, rn = (insn >> 5) & 31;
    const uint64_t base = x[rn];   /* rn 31 = SP */
    o->rn = rn;

    /* ---- load/store pair: bits 29:27 = 101, L (22) = 0 ---- */
    if ((insn & 0x3A000000u) == 0x28000000u && !(insn & 0x00400000u))
    {
        const unsigned opc = insn >> 30, V = (insn >> 26) & 1, mode = (insn >> 23) & 3, rt2 = (insn >> 10) & 31;
        unsigned sz;
        int64_t imm = (int64_t)((insn >> 15) & 0x7f);
        if (imm & 0x40) imm -= 0x80;
        if (V) { if (opc == 3) return 0; sz = 4u << opc; }
        else   { if (opc == 0) sz = 4; else if (opc == 2) sz = 8; else return 0; }   /* opc 1 = STGP */
        imm *= sz;
        o->size = sz * 2;
        o->ea = mode == 1 ? base : base + (uint64_t)imm;
        if (V) { memcpy( o->data, v[rt], sz ); memcpy( o->data + sz, v[rt2], sz ); }
        else { uint64_t a = IOS_GS_X(x, rt), b = IOS_GS_X(x, rt2);
               memcpy( o->data, &a, sz ); memcpy( o->data + sz, &b, sz ); }
        if (mode == 1 || mode == 3) { o->wb = 1; o->base_new = base + (uint64_t)imm; }
        o->kind = mode == 0 ? "stnp" : "stp";
        return 1;
    }

    /* ---- single register: bits 29:27 = 111 ---- */
    if ((insn & 0x3A000000u) == 0x38000000u)
    {
        const unsigned size = insn >> 30, V = (insn >> 26) & 1, opc = (insn >> 22) & 3, b24 = (insn >> 24) & 1;
        unsigned sz;
        if (!V) { if (opc != 0) return 0; sz = 1u << size; }
        else if (opc == 0) sz = 1u << size;
        else if (opc == 2 && size == 0) sz = 16;
        else return 0;
        if (b24)   /* unsigned scaled offset */
        {
            o->ea = base + ((uint64_t)((insn >> 10) & 0xfff) * sz);
        }
        else if (insn & 0x00200000u)   /* register offset: bits 11:10 = 10 */
        {
            if (((insn >> 10) & 3) != 2) return 0;   /* atomics etc. */
            const unsigned opt = (insn >> 13) & 7, rm = (insn >> 16) & 31, S = (insn >> 12) & 1;
            uint64_t off = IOS_GS_X(x, rm);
            if (opt == 2) off = (uint32_t)off;
            else if (opt == 6) off = (uint64_t)(int64_t)(int32_t)off;
            else if (opt != 3 && opt != 7) return 0;
            if (S) { unsigned sh = sz == 16 ? 4 : size; off <<= sh; }
            o->ea = base + off;
        }
        else
        {
            const unsigned m = (insn >> 10) & 3;
            int64_t imm = (int64_t)((insn >> 12) & 0x1ff);
            if (imm & 0x100) imm -= 0x200;
            if (m == 2 && V) return 0;   /* STTR is GPR only */
            o->ea = m == 1 ? base : base + (uint64_t)imm;
            if (m == 1 || m == 3) { o->wb = 1; o->base_new = base + (uint64_t)imm; }
        }
        o->size = sz;
        if (V) memcpy( o->data, v[rt], sz );
        else { uint64_t a = IOS_GS_X(x, rt); memcpy( o->data, &a, sz ); }
        o->kind = "str";
        return 1;
    }

    /* ---- AdvSIMD load/store multiple structures: 0 Q 0011000 L=0 ... / post 0011001 ---- */
    if (((insn & 0xBFFF0000u) == 0x0C000000u || (insn & 0xBFA00000u) == 0x0C800000u) && !(insn & 0x00400000u))
    {
        const unsigned Q = (insn >> 30) & 1, opcode = (insn >> 12) & 15, size = (insn >> 10) & 3;
        const int post = (insn >> 23) & 1;
        unsigned nreg, interleave;
        switch (opcode)
        {
        case 7:  nreg = 1; interleave = 1; break;
        case 10: nreg = 2; interleave = 0; break;
        case 6:  nreg = 3; interleave = 0; break;
        case 2:  nreg = 4; interleave = 0; break;
        case 8:  nreg = 2; interleave = 1; break;
        case 4:  nreg = 3; interleave = 1; break;
        case 0:  nreg = 4; interleave = 1; break;
        default: return 0;
        }
        const unsigned rb = Q ? 16 : 8, esz = 1u << size;
        if (interleave && nreg > 1 && size == 3 && !Q) return 0;
        o->size = rb * nreg;
        o->ea = base;
        if (!interleave || nreg == 1)
            for (unsigned r = 0; r < nreg; r++) memcpy( o->data + r * rb, v[(rt + r) & 31], rb );
        else
            for (unsigned i = 0; i < rb / esz; i++)
                for (unsigned r = 0; r < nreg; r++)
                    memcpy( o->data + (i * nreg + r) * esz, &v[(rt + r) & 31][i * esz], esz );
        if (post)
        {
            const unsigned rm = (insn >> 16) & 31;
            o->wb = 1; o->base_new = base + (rm == 31 ? (uint64_t)o->size : x[rm]);
        }
        o->kind = nreg == 1 || !interleave ? "st1-multi" : "st234-multi";
        return 1;
    }

    /* ---- AdvSIMD load/store single structure: 0 Q 0011010 L=0 R ... / post 0011011 ---- */
    if ((insn & 0xBF000000u) == 0x0D000000u)
    {
        if (insn & 0x00400000u) return 0;   /* L=1 */
        const unsigned Q = (insn >> 30) & 1, R = (insn >> 21) & 1, opcode = (insn >> 13) & 7,
                       S = (insn >> 12) & 1, size = (insn >> 10) & 3;
        const int post = (insn >> 23) & 1;
        unsigned esz, idx;
        if (!post && ((insn >> 16) & 31)) return 0;
        if (opcode >= 6) return 0;                  /* replicate forms are loads */
        const unsigned selem = (((opcode & 1) << 1) | R) + 1;
        switch (opcode >> 1)
        {
        case 0: esz = 1; idx = (Q << 3) | (S << 2) | size; break;
        case 1: if (size & 1) return 0; esz = 2; idx = (Q << 2) | (S << 1) | (size >> 1); break;
        default:
            if (size == 0) { esz = 4; idx = (Q << 1) | S; }
            else if (size == 1 && !S) { esz = 8; idx = Q; }
            else return 0;
        }
        o->size = esz * selem;
        o->ea = base;
        for (unsigned r = 0; r < selem; r++) memcpy( o->data + r * esz, &v[(rt + r) & 31][idx * esz], esz );
        if (post)
        {
            const unsigned rm = (insn >> 16) & 31;
            o->wb = 1; o->base_new = base + (rm == 31 ? (uint64_t)o->size : x[rm]);
        }
        o->kind = "st-single";
        return 1;
    }
    return 0;
}
#endif
