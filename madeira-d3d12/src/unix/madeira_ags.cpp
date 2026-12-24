/* ml1149: AMD AGS shader-intrinsic 64-bit atomics -> native SM6.6 64-bit atomics.
 *
 * D3D12 titles written before shader model 6.6 reached 64-bit atomics through
 * vendor extensions. AMD's (AGS) form is a sequence of 32-bit
 * InterlockedCompareExchange calls on a "magic" RWByteAddressBuffer in register
 * space 0x7FFF0ADE: the byte offset of each call is an encoded instruction, and
 * the compare/value operands carry the arguments. The driver pattern-matches the
 * sequence into one hardware 64-bit atomic. For a 2D/3D texture target
 * (ags_shader_intrinsics_dx12.hlsl, AmdExtD3DShaderIntrinsics_AtomicOp):
 *
 *   ret.x = magic.CmpXchg(instr phase 0, address.x, address.y)
 *   ret.y = magic.CmpXchg(instr phase 1, address.z, value.lo)
 *   uav[ret.x, ret.x(, ret.x)] = ret.y          <- names the target resource
 *   ret.y = magic.CmpXchg(instr phase 2, value.hi, ret.y)
 *   return ret                                  <- original 64-bit value
 *
 * Apple's converter knows none of this: it refuses such a shader outright (the
 * magic space is in no root signature), and even with it bound the sequence
 * would only scribble on a scratch buffer. This pass rewrites the DXIL module
 * itself (LLVM 15 reads DXIL bitcode and its writer's output converts) into what
 * DXC emits for a native InterlockedMax on a RWTexture2D<uint64_t>:
 *   dx.op.atomicBinOp.i64(78, target, op, x, y, z, hi << 32 | lo)
 * with the target retyped as a 64-bit atomic resource (i64 element, the
 * Atomic64Use tag), the shader flags that say so, and the magic buffer removed.
 * Handles and the declared shader model stay as they were: the converter takes
 * the i64 atomic from a 6.0 createHandle module (measured, tests/offline/atomic64).
 * The one hard rule: nothing may read the atomic's result, because Metal's
 * 64-bit texture atomics return none and the converter then rejects the
 * shader ("unsupported instruction: dx.op.atomicBinOp.i64").
 * The semantics follow vkd3d-proton's dxil-spirv (dxil_ags.cpp), which does the
 * same translation for Vulkan.
 *
 * Returns 1 and a malloc'd container when something was rewritten, 0 when the
 * shader uses no AGS intrinsics (nothing allocated), -1 when it does but the
 * pass could not translate it (note says why; the caller keeps the original). */
#include <cstdint>
#include <cstring>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <string>

#include "llvm/Bitcode/BitcodeReader.h"
#include "llvm/Bitcode/BitcodeWriter.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Metadata.h"
#include "llvm/IR/CFG.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/Support/Error.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/raw_ostream.h"

#include "../madeira_ir_abi.h"

using namespace llvm;

namespace {

constexpr uint32_t kAgsSpace = 0x7FFF0ADEu;      /* AmdExtD3DShaderIntrinsicsSpaceId */
constexpr uint32_t kAgsMagic = 0x5u;
constexpr uint32_t kAgsOpAtomicU64 = 0x18u;
constexpr unsigned kOpCreateHandle = 57, kOpTextureStore = 67, kOpAtomicBinOp = 78, kOpAtomicCmpXchg = 79;
constexpr unsigned kClassUAV = 1;
constexpr uint64_t kFlagInt64Ops = 1ull << 20, kFlagAtomicInt64Typed = 1ull << 27;   /* DXIL module flags */
constexpr uint64_t kSfi0Int64Ops = 0x8000, kSfi0AtomicInt64Typed = 0x400000;        /* SFI0 feature bits */

struct note_t { char *buf; size_t cap; };
static void say(note_t &n, const char *fmt, const char *a = "", unsigned b = 0)
{
    if (n.buf && n.cap) snprintf(n.buf, n.cap, fmt, a, b);
}

static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static void wr32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }

static bool is_dx_op(const CallInst *ci, unsigned op)
{
    const Function *f = ci->getCalledFunction();
    if (!f || !f->getName().startswith("dx.op.")) return false;
    auto *c = dyn_cast<ConstantInt>(ci->getArgOperand(0));
    return c && c->getZExtValue() == op;
}
static uint64_t cint(const Value *v, bool *ok)
{
    auto *c = dyn_cast<ConstantInt>(v);
    if (!c) { *ok = false; return 0; }
    return c->getZExtValue();
}

/* dx.resources = !{srvs, uavs, cbvs, samplers}; each entry's operand 0 is its
 * range ID (what createHandle's rangeId refers to), 3 its space, 6 its shape. */
static MDTuple *uav_list(Module &m)
{
    NamedMDNode *res = m.getNamedMetadata("dx.resources");
    if (!res || res->getNumOperands() != 1) return nullptr;
    auto *top = dyn_cast<MDTuple>(res->getOperand(0));
    if (!top || top->getNumOperands() < 2) return nullptr;
    return dyn_cast_or_null<MDTuple>(top->getOperand(1).get());
}
static uint64_t md_int(const MDOperand &o, bool *ok)
{
    auto *c = dyn_cast_or_null<ConstantAsMetadata>(o.get());
    if (!c) { *ok = false; return 0; }
    return cint(c->getValue(), ok);
}

struct seq_t { CallInst *ph[3] = {nullptr, nullptr, nullptr}; CallInst *marker = nullptr; };

static unsigned map_op(uint32_t ags_op, bool *ok)
{
    switch (ags_op) {   /* AmdExtD3DShaderIntrinsicsAtomicOp_* -> DXIL AtomicBinOpCode */
    case 0x01: return 6;   /* MinU64 -> UMin */
    case 0x02: return 7;   /* MaxU64 -> UMax */
    case 0x03: return 1;   /* AndU64 -> And */
    case 0x04: return 2;   /* OrU64 -> Or */
    case 0x05: return 3;   /* XorU64 -> Xor */
    case 0x06: return 0;   /* AddU64 -> Add */
    case 0x07: return 8;   /* XchgU64 -> Exchange */
    default: *ok = false; return 0;   /* CmpXchgU64 needs the other intrinsic shape */
    }
}

static int rewrite_module(Module &m, note_t &note, unsigned *n_rewritten, unsigned *n_used_result)
{
    LLVMContext &ctx = m.getContext();
    MDTuple *uavs = uav_list(m);
    if (!uavs) return 0;

    /* The magic buffer's range ID, and each UAV range's shape. */
    int64_t magic_id = -1;
    std::vector<std::pair<uint64_t, uint64_t>> shapes;   /* (id, shape) */
    for (const MDOperand &op : uavs->operands()) {
        auto *e = dyn_cast_or_null<MDTuple>(op.get());
        if (!e || e->getNumOperands() < 7) continue;
        bool ok = true;
        uint64_t id = md_int(e->getOperand(0), &ok), space = md_int(e->getOperand(3), &ok), shape = md_int(e->getOperand(6), &ok);
        if (!ok) continue;
        if (space == kAgsSpace) magic_id = (int64_t)id;
        shapes.push_back({id, shape});
    }
    if (magic_id < 0) return 0;

    /* Handles to the magic buffer, and the range ID behind any UAV handle. */
    auto uav_range = [&](Value *h) -> int64_t {
        auto *ci = dyn_cast<CallInst>(h);
        if (!ci || !is_dx_op(ci, kOpCreateHandle)) return -1;
        bool ok = true;
        uint64_t cls = cint(ci->getArgOperand(1), &ok), rid = cint(ci->getArgOperand(2), &ok);
        return ok && cls == kClassUAV ? (int64_t)rid : -1;
    };

    std::vector<seq_t> seqs;
    for (Function &f : m) {
        if (f.isDeclaration()) continue;
        for (BasicBlock &bb : f) {
            seq_t cur;
            int want = 0;
            for (Instruction &in : bb) {
                auto *ci = dyn_cast<CallInst>(&in);
                if (!ci) continue;
                if (is_dx_op(ci, kOpAtomicCmpXchg) && uav_range(ci->getArgOperand(1)) == magic_id) {
                    bool ok = true;
                    uint32_t code = (uint32_t)cint(ci->getArgOperand(2), &ok);
                    if (!ok || (code >> 28) != kAgsMagic) { say(note, "AGS magic write with a non-constant or foreign instruction%s", ""); return -1; }
                    uint32_t opcode = code & 0xff, phase = (code >> 24) & 3;
                    if (opcode != kAgsOpAtomicU64) { say(note, "AGS opcode %s0x%x is not translated", "", opcode); return -1; }
                    if ((int)phase != want) { say(note, "AGS AtomicU64 phases out of order (saw %sphase %u)", "", phase); return -1; }
                    cur.ph[phase] = ci;
                    want = phase + 1;
                    if (want == 3) {
                        if (!cur.marker) { say(note, "AGS AtomicU64 without a target store%s", ""); return -1; }
                        seqs.push_back(cur); cur = seq_t(); want = 0;
                    }
                } else if (want == 2 && !cur.marker && is_dx_op(ci, kOpTextureStore) && ci->getArgOperand(2) == cur.ph[0]) {
                    cur.marker = ci;
                }
            }
            if (want != 0) { say(note, "AGS AtomicU64 sequence split across blocks%s", ""); return -1; }
        }
    }
    if (seqs.empty()) { say(note, "magic AGS buffer declared but only used by other intrinsics%s", ""); return -1; }

    /* Target resources: every use of each must be one of our markers, since the
     * resource changes type from uint2 to uint64. */
    std::vector<int64_t> targets;
    for (seq_t &s : seqs) {
        int64_t rid = uav_range(s.marker->getArgOperand(1));
        if (rid < 0) { say(note, "AGS target is not a plain UAV handle%s", ""); return -1; }
        bool seen = false;
        for (int64_t t : targets) seen |= t == rid;
        if (!seen) targets.push_back(rid);
    }
    for (Function &f : m) for (BasicBlock &bb : f) for (Instruction &in : bb) {
        auto *ci = dyn_cast<CallInst>(&in);
        if (!ci || !is_dx_op(ci, kOpCreateHandle)) continue;
        int64_t rid = uav_range(ci);
        bool is_target = false;
        for (int64_t t : targets) is_target |= t == rid;
        if (!is_target) continue;
        for (User *u : ci->users()) {
            bool is_marker = false;
            for (seq_t &s : seqs) is_marker |= u == s.marker;
            if (!is_marker) { say(note, "AGS target UAV %sis also read or written directly (id %u)", "", (unsigned)rid); return -1; }
        }
    }

    /* Rewrite each sequence at its phase-2 call, where every operand dominates. */
    Type *i32 = Type::getInt32Ty(ctx), *i64 = Type::getInt64Ty(ctx);
    Type *handle_ty = seqs[0].marker->getArgOperand(1)->getType();
    FunctionCallee binop = m.getOrInsertFunction("dx.op.atomicBinOp.i64",
        FunctionType::get(i64, {i32, handle_ty, i32, i32, i32, i32, i64}, false));
    if (auto *bf = dyn_cast<Function>(binop.getCallee())) bf->addFnAttr(Attribute::NoUnwind);

    for (seq_t &s : seqs) {
        bool ok = true;
        unsigned op = map_op((uint32_t)(cast<ConstantInt>(s.ph[0]->getArgOperand(2))->getZExtValue() >> 8) & 0xffff, &ok);
        if (!ok) { say(note, "AGS AtomicU64 variant %snot translated", ""); return -1; }
        int64_t rid = uav_range(s.marker->getArgOperand(1));
        uint64_t shape = 2;
        for (auto &sh : shapes) if ((int64_t)sh.first == rid) shape = sh.second;
        Value *undef = UndefValue::get(i32);
        Value *x = s.ph[0]->getArgOperand(5), *y = s.ph[0]->getArgOperand(6), *z = s.ph[1]->getArgOperand(5);
        if (shape == 1) { y = undef; z = undef; }                  /* Texture1D */
        else if (shape == 2 || shape == 3) z = undef;              /* Texture2D(MS) */
        Value *lo = s.ph[1]->getArgOperand(6), *hi = s.ph[2]->getArgOperand(5);

        IRBuilder<> b(s.ph[2]);
        Value *v = b.CreateOr(b.CreateShl(b.CreateZExt(hi, i64), 32), b.CreateZExt(lo, i64));
        Value *r = b.CreateCall(binop, {ConstantInt::get(i32, kOpAtomicBinOp), s.marker->getArgOperand(1),
                                        ConstantInt::get(i32, op), x, y, z, v});

        /* Metal's 64-bit texture atomics return nothing, and the converter
         * refuses the whole shader if the original value is read even by dead
         * code. Nanite never reads it; only materialise it when something does. */
        s.marker->eraseFromParent();
        bool used = !s.ph[2]->use_empty() || !s.ph[0]->use_empty();
        for (User *u : s.ph[1]->users()) used |= u != s.ph[2];
        if (used) {
            Value *old_lo = b.CreateTrunc(r, i32), *old_hi = b.CreateTrunc(b.CreateLShr(r, 32), i32);
            s.ph[2]->replaceAllUsesWith(old_hi);
            s.ph[1]->replaceAllUsesWith(old_hi);   /* ret.y is overwritten by phase 2 */
            s.ph[0]->replaceAllUsesWith(old_lo);
            (*n_used_result)++;
        }
        s.ph[2]->eraseFromParent();
        s.ph[1]->eraseFromParent();
        s.ph[0]->eraseFromParent();
    }

    /* The results now come from the phase-2 point; every remaining use must be
     * dominated by it (in AGS code the results are only used afterwards). */
    for (Function &f : m) {
        if (f.isDeclaration()) continue;
        DominatorTree dt(f);
        for (BasicBlock &bb : f) for (Instruction &in : bb)
            for (Use &u : in.operands()) {
                auto *def = dyn_cast<Instruction>(u.get());
                if (def && !dt.dominates(def, u)) { say(note, "rewrite broke dominance in %s", f.getName().str().c_str()); return -1; }
            }
    }

    /* Drop the magic handles, then the magic resource, renumbering the UAV range
     * IDs above it (createHandle refers to ranges by ID). */
    std::vector<CallInst *> dead;
    for (Function &f : m) for (BasicBlock &bb : f) for (Instruction &in : bb) {
        auto *ci = dyn_cast<CallInst>(&in);
        if (ci && is_dx_op(ci, kOpCreateHandle) && uav_range(ci) == magic_id) {
            if (!ci->use_empty()) { say(note, "magic AGS buffer still used after the rewrite%s", ""); return -1; }
            dead.push_back(ci);
        }
    }
    for (CallInst *ci : dead) ci->eraseFromParent();
    for (Function &f : m) for (BasicBlock &bb : f) for (Instruction &in : bb) {
        auto *ci = dyn_cast<CallInst>(&in);
        int64_t rid = ci && is_dx_op(ci, kOpCreateHandle) ? uav_range(ci) : -1;
        if (rid > magic_id) ci->setArgOperand(2, ConstantInt::get(i32, rid - 1));
    }

    StructType *t64 = StructType::getTypeByName(ctx, "class.RWTexture2D<unsigned long long>");
    std::vector<Metadata *> kept;
    for (const MDOperand &op : uavs->operands()) {
        auto *e = dyn_cast_or_null<MDTuple>(op.get());
        if (!e) continue;
        bool ok = true;
        int64_t id = (int64_t)md_int(e->getOperand(0), &ok);
        if (id == magic_id) continue;
        std::vector<Metadata *> f(e->op_begin(), e->op_end());
        if (id > magic_id) f[0] = ConstantAsMetadata::get(ConstantInt::get(i32, id - 1));
        bool is_target = false;
        for (int64_t t : targets) is_target |= t == id;
        if (is_target) {
            /* uint64 element: DXC types it as { i64 }, element type U32 plus the
             * Atomic64Use tag (3) in the extended properties. */
            const char *nm = "class.RWTexture2D<unsigned long long>";
            uint64_t shape = 2;
            for (auto &sh : shapes) if ((int64_t)sh.first == id) shape = sh.second;
            if (shape == 4) nm = "class.RWTexture3D<unsigned long long>";
            else if (shape == 7) nm = "class.RWTexture2DArray<unsigned long long>";
            else if (shape == 1) nm = "class.RWTexture1D<unsigned long long>";
            t64 = StructType::getTypeByName(ctx, nm);
            if (!t64) t64 = StructType::create(ctx, {i64}, nm);
            f[1] = ConstantAsMetadata::get(UndefValue::get(PointerType::get(t64, 0)));
            std::vector<Metadata *> props;
            if (f.size() > 10 && f[10]) {
                auto *p = cast<MDTuple>(f[10]);
                for (unsigned i = 0; i + 1 < p->getNumOperands(); i += 2) {
                    bool ok2 = true;
                    uint64_t tag = md_int(p->getOperand(i), &ok2);
                    if (ok2 && tag == 3) continue;
                    props.push_back(p->getOperand(i)); props.push_back(p->getOperand(i + 1));
                }
            } else {
                props.push_back(ConstantAsMetadata::get(ConstantInt::get(i32, 0)));
                props.push_back(ConstantAsMetadata::get(ConstantInt::get(i32, 5)));
            }
            props.push_back(ConstantAsMetadata::get(ConstantInt::get(i32, 3)));
            props.push_back(ConstantAsMetadata::get(ConstantInt::get(i32, 1)));
            while (f.size() < 11) f.push_back(nullptr);
            f[10] = MDTuple::get(ctx, props);
        }
        kept.push_back(MDTuple::get(ctx, f));
    }
    {
        NamedMDNode *res = m.getNamedMetadata("dx.resources");
        auto *top = cast<MDTuple>(res->getOperand(0));
        std::vector<Metadata *> t(top->op_begin(), top->op_end());
        t[1] = kept.empty() ? nullptr : MDTuple::get(ctx, kept);
        MDTuple *ntop = MDTuple::get(ctx, t);
        res->setOperand(0, ntop);
        /* dx.entryPoints = !{fn, name, signatures, resources, properties}: point
         * operand 3 at the new list and OR the 64-bit atomic flags into tag 0. */
        if (NamedMDNode *eps = m.getNamedMetadata("dx.entryPoints")) {
            for (unsigned i = 0; i < eps->getNumOperands(); i++) {
                auto *ep = cast<MDTuple>(eps->getOperand(i));
                std::vector<Metadata *> e(ep->op_begin(), ep->op_end());
                if (e.size() < 5) e.resize(5, nullptr);
                if (e[3]) e[3] = ntop;
                std::vector<Metadata *> props;
                bool have_flags = false;
                if (e[4]) {
                    auto *p = cast<MDTuple>(e[4]);
                    for (unsigned k = 0; k + 1 < p->getNumOperands(); k += 2) {
                        bool ok = true;
                        uint64_t tag = md_int(p->getOperand(k), &ok);
                        Metadata *val = p->getOperand(k + 1);
                        if (ok && tag == 0) {
                            bool ok2 = true;
                            uint64_t fl = md_int(p->getOperand(k + 1), &ok2);
                            val = ConstantAsMetadata::get(ConstantInt::get(i64, fl | kFlagInt64Ops | kFlagAtomicInt64Typed));
                            have_flags = true;
                        }
                        props.push_back(p->getOperand(k)); props.push_back(val);
                    }
                }
                if (!have_flags) {
                    props.insert(props.begin(), ConstantAsMetadata::get(ConstantInt::get(i64, kFlagInt64Ops | kFlagAtomicInt64Typed)));
                    props.insert(props.begin(), ConstantAsMetadata::get(ConstantInt::get(i32, 0)));
                }
                e[4] = MDTuple::get(ctx, props);
                eps->setOperand(i, MDTuple::get(ctx, e));
            }
        }
    }
    {   /* declarations nothing calls any more (createHandle, the magic CmpXchg...) */
        std::vector<Function *> unused;
        for (Function &f : m) if (f.isDeclaration() && f.use_empty() && f.getName().startswith("dx.op.")) unused.push_back(&f);
        for (Function *f : unused) f->eraseFromParent();
    }
    *n_rewritten = (unsigned)seqs.size();
    return 1;
}

}  // namespace

extern "C" int madeira_ags_rewrite(const void *bc, size_t len, void **out, size_t *out_len,
                                   char *note_buf, size_t note_cap)
{
    note_t note{note_buf, note_cap};
    const uint8_t *d = (const uint8_t *)bc;
    *out = nullptr; *out_len = 0;
    if (note_buf && note_cap) note_buf[0] = 0;
    if (len < 32 || memcmp(d, "DXBC", 4)) return 0;
    uint32_t nparts = rd32(d + 28);
    if (32 + 4ull * nparts > len) return 0;

    /* Cheap reject: the magic space never appears in the bytes of a shader that
     * does not declare it (the bitcode stores it as a plain 32-bit literal in a
     * VBR, so scan PSV0's resource table instead: space is a raw uint32 there). */
    const uint8_t *dxil = nullptr; uint32_t dxil_size = 0;
    bool magic = false;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i);
        if (off + 8ull > len) return 0;   /* ml-erE218: 64-bit sum; off near 4 GB wrapped the 32-bit one and passed */
        uint32_t sz = rd32(d + off + 4);
        if (off + 8ull + sz > len) return 0;
        if (!memcmp(d + off, "DXIL", 4)) { dxil = d + off + 8; dxil_size = sz; }
        if (!memcmp(d + off, "PSV0", 4))
            for (uint32_t k = 0; k + 4 <= sz; k += 4) magic |= rd32(d + off + 8 + k) == kAgsSpace;
    }
    if (getenv("MADEIRA_AGS_ROUNDTRIP_ONLY")) magic = true;
    if (!dxil || !magic || dxil_size < 24) return 0;
    uint32_t bc_off = rd32(dxil + 16), bc_size = rd32(dxil + 20);
    if (8ull + bc_off + bc_size > dxil_size) return 0;

    LLVMContext ctx;
    ctx.setOpaquePointers(false);   /* DXIL is typed-pointer IR; keep it that way on the way out */
    auto mb = MemoryBuffer::getMemBuffer(StringRef((const char *)dxil + 8 + bc_off, bc_size), "dxil", false);
    auto mod = parseBitcodeFile(mb->getMemBufferRef(), ctx);
    if (!mod) {
        std::string err = toString(mod.takeError());
        say(note, "bitcode reader: %s", err.c_str());
        return -1;
    }
    unsigned n = 0, n_used = 0;
    int rc = getenv("MADEIRA_AGS_ROUNDTRIP_ONLY") ? 1 : rewrite_module(**mod, note, &n, &n_used);   /* offline control */
    if (rc <= 0) return rc;

    SmallVector<char, 0> nb;
    { raw_svector_ostream os(nb); WriteBitcodeToFile(**mod, os); }
    while (nb.size() & 3) nb.push_back(0);

    /* Rebuild the container: the new DXIL part, SFI0 with the 64-bit atomic
     * feature bits, PSV0 with the magic resource dropped from its bind table,
     * everything else as it was except HASH (stale) and the debug/statistics
     * copies of the old bitcode (ILDB, STAT). */
    std::vector<std::pair<uint32_t, std::vector<uint8_t>>> parts;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i), sz = rd32(d + off + 4);
        uint32_t cc; memcpy(&cc, d + off, 4);
        std::vector<uint8_t> p(d + off + 8, d + off + 8 + sz);
        if (!memcmp(&cc, "HASH", 4) || !memcmp(&cc, "ILDB", 4) || !memcmp(&cc, "STAT", 4)) continue;
        if (!memcmp(&cc, "DXIL", 4)) {
            std::vector<uint8_t> q(24 + nb.size());
            memcpy(q.data(), p.data(), 16);                         /* program version, size, 'DXIL', dxil version */
            wr32(q.data() + 4, (uint32_t)(q.size() / 4));
            wr32(q.data() + 16, 16);
            wr32(q.data() + 20, (uint32_t)nb.size());
            memcpy(q.data() + 24, nb.data(), nb.size());
            p.swap(q);
        } else if (!memcmp(&cc, "SFI0", 4) && p.size() >= 8) {
            uint64_t fl; memcpy(&fl, p.data(), 8); fl |= kSfi0Int64Ops | kSfi0AtomicInt64Typed; memcpy(p.data(), &fl, 8);
        } else if (!memcmp(&cc, "PSV0", 4) && p.size() >= 4) {
            /* PSV0: u32 runtime-info size, runtime info, u32 resource count,
             * [u32 bind-info size], bind infos {type, space, lower, upper[, kind, flags]}. */
            uint32_t ri = rd32(p.data());
            size_t at = 4 + ri;
            if (at + 4 <= p.size()) {
                uint32_t cnt = rd32(p.data() + at);
                if (cnt && at + 8 <= p.size()) {
                    uint32_t bsz = rd32(p.data() + at + 4);
                    size_t base = at + 8;
                    if (bsz >= 16 && base + (size_t)cnt * bsz <= p.size()) {
                        for (uint32_t k = 0; k < cnt; k++) {
                            uint8_t *b = p.data() + base + (size_t)k * bsz;
                            if (rd32(b + 4) == kAgsSpace) {
                                memmove(b, b + bsz, p.size() - (size_t)(b + bsz - p.data()));
                                p.resize(p.size() - bsz);
                                wr32(p.data() + at, cnt - 1);
                                break;
                            }
                        }
                    }
                }
            }
        }
        parts.push_back({cc, std::move(p)});
    }
    size_t total = 32 + 4 * parts.size();
    for (auto &p : parts) total += 8 + p.second.size();
    uint8_t *o = (uint8_t *)malloc(total);
    if (!o) return -1;
    memcpy(o, d, 24);
    memset(o + 4, 0, 16);                     /* digest: the converter does not check it */
    wr32(o + 24, (uint32_t)total);
    wr32(o + 28, (uint32_t)parts.size());
    size_t w = 32 + 4 * parts.size();
    for (size_t i = 0; i < parts.size(); i++) {
        wr32(o + 32 + 4 * i, (uint32_t)w);
        memcpy(o + w, &parts[i].first, 4);
        wr32(o + w + 4, (uint32_t)parts[i].second.size());
        memcpy(o + w + 8, parts[i].second.data(), parts[i].second.size());
        w += 8 + parts[i].second.size();
    }
    *out = o; *out_len = total;
    if (n_used) snprintf(note_buf, note_cap, "rewrote %u AGS 64-bit atomic(s); %u read the old value (Metal cannot return it)", n, n_used);
    else say(note, "rewrote %s%u AGS 64-bit atomic(s)", "", n);
    return 1;
}

/* d3d12-wavesize (Dec 18 2026, TEKKEN 8 on build 212): Apple's converter
 * refuses some compute shaders that carry an HLSL [WaveSize] attribute with
 * IRErrorCodeUnsupportedWaveSize (code 6), so the pipeline is never made.
 * An Apple GPU always runs 32-wide SIMD groups, and madeira-d3d12 reports
 * WaveLaneCountMin = Max = 32 (OPTIONS1), so a shader whose WaveSize allows 32
 * runs exactly as written without the attribute. This pass removes the tag
 * from dx.entryPoints (kDxilWaveSizeTag 11, SM 6.6; kDxilRangedWaveSizeTag 23,
 * SM 6.8) and resets PSV0's expected wave lane counts to "any". A WaveSize
 * that does not allow 32 is left alone (the shader would compute wrong
 * results 32-wide); the note says what it asked for.
 * Only called after the converter has already refused a shader with code 6
 * and env MADEIRA_D3D12_WAVESIZE_FIX = 1, so no other shader is touched.
 * Returns 1 + malloc'd container, 0 when no WaveSize tag was found, -1 when it
 * was found but not removed or the module could not be read (note says why). */
extern "C" int madeira_wavesize_rewrite(const void *bc, size_t len, unsigned simd, void **out, size_t *out_len,
                                        char *note_buf, size_t note_cap)
{
    constexpr uint64_t kWaveSizeTag = 11, kRangedWaveSizeTag = 23;
    note_t note{note_buf, note_cap};
    const uint8_t *d = (const uint8_t *)bc;
    *out = nullptr; *out_len = 0;
    if (note_buf && note_cap) note_buf[0] = 0;
    if (len < 32 || memcmp(d, "DXBC", 4)) { say(note, "not a DXIL container%s"); return 0; }
    uint32_t nparts = rd32(d + 28);
    if (32 + 4ull * nparts > len) return 0;
    const uint8_t *dxil = nullptr; uint32_t dxil_size = 0;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i);
        if (off + 8ull > len) return 0;
        uint32_t sz = rd32(d + off + 4);
        if (off + 8ull + sz > len) return 0;
        if (!memcmp(d + off, "DXIL", 4)) { dxil = d + off + 8; dxil_size = sz; }
    }
    if (!dxil || dxil_size < 24) { say(note, "no DXIL part%s"); return 0; }
    uint32_t bc_off = rd32(dxil + 16), bc_size = rd32(dxil + 20);
    if (8ull + bc_off + bc_size > dxil_size) return 0;

    LLVMContext ctx;
    ctx.setOpaquePointers(false);   /* DXIL is typed-pointer IR; keep it that way on the way out */
    auto mb = MemoryBuffer::getMemBuffer(StringRef((const char *)dxil + 8 + bc_off, bc_size), "dxil", false);
    auto mod = parseBitcodeFile(mb->getMemBufferRef(), ctx);
    if (!mod) {
        std::string err = toString(mod.takeError());
        say(note, "bitcode reader: %s", err.c_str());
        return -1;
    }
    NamedMDNode *eps = (*mod)->getNamedMetadata("dx.entryPoints");
    if (!eps) { say(note, "no dx.entryPoints%s"); return 0; }
    unsigned removed = 0, kept = 0, asked_min = 0, asked_max = 0;
    for (unsigned e = 0; e < eps->getNumOperands(); e++) {
        MDNode *ep = eps->getOperand(e);
        if (!ep || ep->getNumOperands() < 5) continue;
        auto *props = dyn_cast_or_null<MDTuple>(ep->getOperand(4).get());
        if (!props) continue;
        SmallVector<Metadata *, 16> keep;
        bool changed = false;
        for (unsigned i = 0; i + 1 < props->getNumOperands(); i += 2) {
            bool ok = true;
            uint64_t tag = md_int(props->getOperand(i), &ok);
            if (ok && (tag == kWaveSizeTag || tag == kRangedWaveSizeTag)) {
                /* value: an i32, or a tuple {min[, max[, preferred]]} (max 0 = min only) */
                uint64_t mn = 0, mx = 0;
                const MDOperand &v = props->getOperand(i + 1);
                if (auto *t = dyn_cast_or_null<MDTuple>(v.get())) {
                    if (t->getNumOperands() > 0) mn = md_int(t->getOperand(0), &ok);
                    if (t->getNumOperands() > 1) mx = md_int(t->getOperand(1), &ok);
                } else {
                    mn = md_int(v, &ok);
                }
                if (!mx) mx = mn;
                asked_min = (unsigned)mn; asked_max = (unsigned)mx;
                if (ok && mn && mn <= simd && simd <= mx) { changed = true; removed++; continue; }
                kept++;
            }
            keep.push_back(props->getOperand(i).get());
            keep.push_back(props->getOperand(i + 1).get());
        }
        if (changed) ep->replaceOperandWith(4, keep.empty() ? nullptr : MDTuple::get(ctx, keep));
    }
    if (!removed && !kept) { say(note, "no WaveSize tag found%s"); return 0; }
    if (!removed) {
        if (note_buf && note_cap)
            snprintf(note_buf, note_cap, "shader asks WaveSize %u..%u, Apple GPUs run %u-wide: left as is",
                     asked_min, asked_max, simd);
        return -1;
    }

    SmallVector<char, 0> nb;
    { raw_svector_ostream os(nb); WriteBitcodeToFile(**mod, os); }
    while (nb.size() & 3) nb.push_back(0);

    /* Same container rebuild as the AGS pass: new DXIL part, PSV0 wave lane
     * counts reset, HASH and the debug/statistics copies (ILDB, STAT) dropped. */
    std::vector<std::pair<uint32_t, std::vector<uint8_t>>> parts;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i), sz = rd32(d + off + 4);
        uint32_t cc; memcpy(&cc, d + off, 4);
        std::vector<uint8_t> p(d + off + 8, d + off + 8 + sz);
        if (!memcmp(&cc, "HASH", 4) || !memcmp(&cc, "ILDB", 4) || !memcmp(&cc, "STAT", 4)) continue;
        if (!memcmp(&cc, "DXIL", 4)) {
            std::vector<uint8_t> q(24 + nb.size());
            memcpy(q.data(), p.data(), 16);
            wr32(q.data() + 4, (uint32_t)(q.size() / 4));
            wr32(q.data() + 16, 16);
            wr32(q.data() + 20, (uint32_t)nb.size());
            memcpy(q.data() + 24, nb.data(), nb.size());
            p.swap(q);
        } else if (!memcmp(&cc, "PSV0", 4) && p.size() >= 4 + 24 && rd32(p.data()) >= 24) {
            /* PSVRuntimeInfo0: 16-byte stage union, then Minimum/MaximumExpectedWaveLaneCount */
            wr32(p.data() + 4 + 16, 0);
            wr32(p.data() + 4 + 20, 0xffffffffu);
        }
        parts.push_back({cc, std::move(p)});
    }
    size_t total = 32 + 4 * parts.size();
    for (auto &p : parts) total += 8 + p.second.size();
    uint8_t *o = (uint8_t *)malloc(total);
    if (!o) return -1;
    memcpy(o, d, 24);
    memset(o + 4, 0, 16);                     /* digest: the converter does not check it */
    wr32(o + 24, (uint32_t)total);
    wr32(o + 28, (uint32_t)parts.size());
    size_t w = 32 + 4 * parts.size();
    for (size_t i = 0; i < parts.size(); i++) {
        wr32(o + 32 + 4 * i, (uint32_t)w);
        memcpy(o + w, &parts[i].first, 4);
        wr32(o + w + 4, (uint32_t)parts[i].second.size());
        memcpy(o + w + 8, parts[i].second.data(), parts[i].second.size());
        w += 8 + parts[i].second.size();
    }
    *out = o; *out_len = total;
    if (note_buf && note_cap)
        snprintf(note_buf, note_cap, "removed WaveSize %u..%u (Apple GPUs run %u-wide)%s", asked_min, asked_max, simd,
                 kept ? "; another entry kept its WaveSize" : "");
    return 1;
}

/* d3d12-persistent-cull (Dec 24 2026, Resident Evil Requiem): RE Engine culls its meshlets with a persistent job queue.
 * Every wave of PersistentClusterCulling / PersistentShadowClusterCulling takes instances, puts child jobs in a 512-slot
 * ring and then stays in its loop
 *     while (instances left || jobs.live != 0 || jobs.workers > 0)
 * so a wave with nothing to do SPINS on two atomics until every other wave has finished. That ends only if the GPU keeps
 * running the waves it is waiting for. vkd3d-proton marks the same two entries of re9.exe ENABLE_FAIR_SCHEDULING (and
 * CLAMP_WAVE_SIZE_TO_THREAD_GROUP32: Apple GPUs already run 32-wide). Metal has no such request, and an iPhone run ended
 * these pipelines with command buffer error 2 (timeout) three times.
 *
 * The wait is not needed for a complete result. A wave that adds jobs goes round its own loop again after adding them, so
 * the last wave to add always sees them: an idle wave may leave. This pass turns the exit test into
 *     while (instances left || (jobs.live > 0 && idle rounds < 1024))
 * - `workers > 0` becomes false: nobody waits for a wave that is still culling an instance;
 * - `live == 0` becomes `live <= 0`: the counter is below zero while a job was taken before its producer counted it, and
 *   that producer counts it and then looks again itself;
 * - the limit of idle rounds is the net: a wave leaves in any case (at worst some meshlets are missing for one frame).
 *
 * Only a shader with exactly this shape is touched: `icmp sgt (WaveReadLaneFirst(phi(.., jobs.Or(N + 4, 0)))), 0` reached
 * from `icmp eq (WaveReadLaneFirst(phi(.., jobs.Or(N, 0)))), 0` on the same buffer, inside a loop, once in the module.
 * Off unless env MADEIRA_D3D12_PERSISTENT_CULL_FIX = 1.
 * Returns 1 + malloc'd container, 0 when the shader is not one of these, -1 when it is but does not have the shape
 * (note says why; the caller keeps the original). */
namespace {
constexpr unsigned kOpWaveReadLaneFirst = 118, kAtomicOr = 2, kCullIdleRounds = 1024;

static bool dx_const(const CallInst *c, unsigned i, uint64_t *v)
{
    auto *k = c && i < c->arg_size() ? dyn_cast<ConstantInt>(c->getArgOperand(i)) : nullptr;
    if (!k) return false;
    *v = k->getZExtValue();
    return true;
}

/* v = WaveReadLaneFirst(phi(.., handle.InterlockedOr(offset, 0), ..)): the atomic that reads the counter, or null. */
static CallInst *cull_counter_read(Value *v, uint64_t *offset)
{
    auto *c = dyn_cast<CallInst>(v);
    uint64_t k;
    if (!c || !dx_const(c, 0, &k) || k != kOpWaveReadLaneFirst || c->arg_size() < 2) return nullptr;
    auto *p = dyn_cast<PHINode>(c->getArgOperand(1));
    if (!p) return nullptr;
    CallInst *hit = nullptr;
    for (Value *in : p->incoming_values()) {
        auto *a = dyn_cast<CallInst>(in);
        uint64_t op, off, val;
        if (!a || !dx_const(a, 0, &k) || k != kOpAtomicBinOp || a->arg_size() < 7) continue;
        if (!dx_const(a, 2, &op) || op != kAtomicOr || !dx_const(a, 3, &off) || !dx_const(a, 6, &val) || val) continue;
        if (hit) return nullptr;
        hit = a; *offset = off;
    }
    return hit;
}

static bool is_zero(Value *v) { auto *k = dyn_cast<ConstantInt>(v); return k && k->isZero(); }

/* The outermost loop header around `inner` that `inner` can get back to: it dominates `inner` and one of its predecessors
 * is dominated by it (a back edge). */
static BasicBlock *cull_loop_header(DominatorTree &dt, BasicBlock *inner)
{
    BasicBlock *found = nullptr;
    for (auto *n = dt.getNode(inner); n; n = n->getIDom()) {
        BasicBlock *b = n->getBlock();
        bool back = false;
        for (BasicBlock *p : predecessors(b)) back |= dt.dominates(b, p);
        if (back) found = b;
    }
    return found;
}

static int cull_rewrite(Module &m, note_t &note)
{
    ICmpInst *workers = nullptr, *live = nullptr;
    unsigned hits = 0;
    for (Function &f : m)
        for (BasicBlock &b : f)
            for (Instruction &i : b) {
                auto *w = dyn_cast<ICmpInst>(&i);
                uint64_t ow = 0, ol = 0;
                if (!w || w->getPredicate() != ICmpInst::ICMP_SGT || !is_zero(w->getOperand(1))) continue;
                CallInst *aw = cull_counter_read(w->getOperand(0), &ow);
                if (!aw) continue;
                for (BasicBlock &lb : f) {
                    auto *br = dyn_cast<BranchInst>(lb.getTerminator());
                    auto *l = br && br->isConditional() ? dyn_cast<ICmpInst>(br->getCondition()) : nullptr;
                    if (!l || l->getPredicate() != ICmpInst::ICMP_EQ || !is_zero(l->getOperand(1)) || !l->hasOneUse()) continue;
                    CallInst *al = cull_counter_read(l->getOperand(0), &ol);
                    if (!al || al->getArgOperand(1) != aw->getArgOperand(1) || ow != ol + 4) continue;
                    DominatorTree dt(f);
                    if (!dt.dominates(br->getSuccessor(0), w->getParent())) continue;   /* workers is read only when live is 0 */
                    workers = w; live = l; hits++;
                }
            }
    if (hits != 1) { say(note, hits ? "the wait loop was found %s%u times" : "the wait loop was not found%s", "", hits); return -1; }

    Function &f = *workers->getFunction();
    DominatorTree dt(f);
    BasicBlock *head = cull_loop_header(dt, workers->getParent());
    if (!head || head == live->getParent()) { say(note, "the wait is not inside a loop%s"); return -1; }

    /* idle = rounds that got as far as the live test; a round that still had an instance does not count. */
    LLVMContext &ctx = m.getContext();
    Type *i32 = Type::getInt32Ty(ctx);
    PHINode *idle = PHINode::Create(i32, pred_size(head), "", &head->front());
    BasicBlock *test = live->getParent();
    IRBuilder<> bt(live);
    Value *one_more = bt.CreateAdd(idle, ConstantInt::get(i32, 1));
    Value *none = bt.CreateICmpSLE(live->getOperand(0), ConstantInt::get(i32, 0));
    Value *enough = bt.CreateICmpUGE(one_more, ConstantInt::get(i32, kCullIdleRounds));
    live->replaceAllUsesWith(bt.CreateOr(none, enough));
    live->eraseFromParent();
    workers->replaceAllUsesWith(ConstantInt::getFalse(ctx));
    workers->eraseFromParent();

    /* Carry the count to the latches: a phi where the paths with and without the test meet. The test's block and the
     * path around it join in one block (the loop's exit test), which dominates every latch. */
    BasicBlock *join = nullptr;
    for (auto *n = dt.getNode(test)->getIDom(); n && !join; n = n->getBlock() == head ? nullptr : n->getIDom())
        for (auto *c : *n) {
            BasicBlock *b = c->getBlock();
            if (b == test || pred_size(b) < 2) continue;
            bool all = true, any = false;
            for (BasicBlock *p : predecessors(head))
                if (dt.dominates(head, p)) { any = true; all &= dt.dominates(b, p); }
            if (any && all) { join = b; break; }
        }
    if (!join) { say(note, "the loop has no single exit test%s"); return -1; }
    PHINode *next = PHINode::Create(i32, pred_size(join), "", &join->front());
    for (BasicBlock *p : predecessors(join)) next->addIncoming(dt.dominates(test, p) ? one_more : (Value *)idle, p);
    for (BasicBlock *p : predecessors(head))
        idle->addIncoming(dt.dominates(head, p) ? (Value *)next : ConstantInt::get(i32, 0), p);
    std::string bad;
    raw_string_ostream os(bad);
    if (verifyFunction(f, &os)) { os.flush(); say(note, "the rewritten shader is not valid: %s", bad.c_str()); return -1; }
    return 1;
}

static bool has_text(const uint8_t *d, size_t len, const char *s)
{
    size_t n = strlen(s);
    for (size_t i = 0; i + n <= len; i++) if (d[i] == (uint8_t)s[0] && !memcmp(d + i, s, n)) return true;
    return false;
}
}  // namespace

extern "C" int madeira_cull_rewrite(const void *bc, size_t len, void **out, size_t *out_len, char *note_buf, size_t note_cap)
{
    note_t note{note_buf, note_cap};
    const uint8_t *d = (const uint8_t *)bc;
    *out = nullptr; *out_len = 0;
    if (note_buf && note_cap) note_buf[0] = 0;
    if (len < 32 || memcmp(d, "DXBC", 4)) return 0;
    uint32_t nparts = rd32(d + 28);
    if (32 + 4ull * nparts > len) return 0;
    const uint8_t *dxil = nullptr; uint32_t dxil_size = 0;
    bool named = false;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i);
        if (off + 8ull > len) return 0;
        uint32_t sz = rd32(d + off + 4);
        if (off + 8ull + sz > len) return 0;
        if (!memcmp(d + off, "DXIL", 4)) { dxil = d + off + 8; dxil_size = sz; }
        /* the entry's name is plain text in PSV0's string table */
        if (!memcmp(d + off, "PSV0", 4))
            named = has_text(d + off + 8, sz, "PersistentClusterCulling") || has_text(d + off + 8, sz, "PersistentShadowClusterCulling");
    }
    if (!named || !dxil || dxil_size < 24) return 0;
    uint32_t bc_off = rd32(dxil + 16), bc_size = rd32(dxil + 20);
    if (8ull + bc_off + bc_size > dxil_size) return 0;

    LLVMContext ctx;
    ctx.setOpaquePointers(false);   /* DXIL is typed-pointer IR; keep it that way on the way out */
    auto mb = MemoryBuffer::getMemBuffer(StringRef((const char *)dxil + 8 + bc_off, bc_size), "dxil", false);
    auto mod = parseBitcodeFile(mb->getMemBufferRef(), ctx);
    if (!mod) {
        std::string err = toString(mod.takeError());
        say(note, "bitcode reader: %s", err.c_str());
        return -1;
    }
    int rc = cull_rewrite(**mod, note);
    if (rc <= 0) return rc;
    SmallVector<char, 0> nb;
    { raw_svector_ostream os(nb); WriteBitcodeToFile(**mod, os); }
    while (nb.size() & 3) nb.push_back(0);

    /* Same container rebuild as above: new DXIL part; HASH and the copies of the old bitcode (ILDB, STAT) dropped. */
    std::vector<std::pair<uint32_t, std::vector<uint8_t>>> parts;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i), sz = rd32(d + off + 4), cc = rd32(d + off);
        if (!memcmp(&cc, "HASH", 4) || !memcmp(&cc, "ILDB", 4) || !memcmp(&cc, "STAT", 4)) continue;
        std::vector<uint8_t> p(d + off + 8, d + off + 8 + sz);
        if (!memcmp(&cc, "DXIL", 4)) {
            std::vector<uint8_t> q(24 + nb.size());
            memcpy(q.data(), p.data(), 16);
            wr32(q.data() + 4, (uint32_t)(q.size() / 4));
            wr32(q.data() + 16, 16);
            wr32(q.data() + 20, (uint32_t)nb.size());
            memcpy(q.data() + 24, nb.data(), nb.size());
            p.swap(q);
        }
        parts.push_back({cc, std::move(p)});
    }
    size_t total = 32 + 4 * parts.size();
    for (auto &p : parts) total += 8 + p.second.size();
    uint8_t *o = (uint8_t *)malloc(total);
    if (!o) return -1;
    memcpy(o, d, 24);
    memset(o + 4, 0, 16);                     /* digest: the converter does not check it */
    wr32(o + 24, (uint32_t)total);
    wr32(o + 28, (uint32_t)parts.size());
    size_t w = 32 + 4 * parts.size();
    for (size_t i = 0; i < parts.size(); i++) {
        wr32(o + 32 + 4 * i, (uint32_t)w);
        memcpy(o + w, &parts[i].first, 4);
        wr32(o + w + 4, (uint32_t)parts[i].second.size());
        memcpy(o + w + 8, parts[i].second.data(), parts[i].second.size());
        w += 8 + parts[i].second.size();
    }
    *out = o; *out_len = total;
    say(note, "an idle wave leaves the job loop instead of waiting for the others%s");
    return 1;
}

/* d3d12-rgb10a2-uint (Dec 24 2026, PRAGMATA): Metal has no vertex format for DXGI_FORMAT_R10G10B10A2_UINT; its only
 * 10:10:10:2 format is normalized. RE Engine packs the bone numbers of its 8-bone meshes that way (INDEX0, INDEX1), so Metal
 * refused VS_SkinningMesh8* ("Cannot convert attribute from MTLAttributeFormatUInt1010102Normalized to int4 or uint4") and
 * the draws were skipped. This pass lets the shader unpack: every dx.op.loadInput of such an input reads component 0, which
 * the vertex descriptor fills with the raw 32 bits (MTLVertexFormatUInt), and takes its own 10 or 2 bits out of it.
 * Off unless env MADEIRA_D3D12_RGB10A2_UINT = 1.
 * Returns 1 + malloc'd container, 0 when the shader reads no such input, -1 when it does but cannot be rewritten (note says
 * why; the caller keeps the original). */
namespace {
constexpr unsigned kOpLoadInput = 4, kDxgiRgb10a2Uint = 25;

static bool packed_semantic(const madeira_ir_input_layout *L, StringRef name, uint64_t index)
{
    for (uint32_t i = 0; i < L->n && i < 31; i++) {
        const madeira_ir_input_element &e = L->el[i];
        if (e.format == kDxgiRgb10a2Uint && e.semantic_index == index &&
            name.equals_insensitive(StringRef(e.semantic, strnlen(e.semantic, sizeof e.semantic)))) return true;
    }
    return false;
}

static int rgb10a2_rewrite(Module &m, const madeira_ir_input_layout *L, note_t &note)
{
    /* The input signature: dx.entryPoints[0][2][0] = { {id, name, comp type, kind, {semantic index per row}, ..}, .. } */
    NamedMDNode *eps = m.getNamedMetadata("dx.entryPoints");
    MDNode *ep = eps && eps->getNumOperands() == 1 ? eps->getOperand(0) : nullptr;
    auto *sigs = ep && ep->getNumOperands() > 2 ? dyn_cast_or_null<MDTuple>(ep->getOperand(2).get()) : nullptr;
    auto *in = sigs && sigs->getNumOperands() ? dyn_cast_or_null<MDTuple>(sigs->getOperand(0).get()) : nullptr;
    if (!in) return 0;
    std::vector<std::pair<uint64_t, std::vector<bool>>> packed;   /* signature id, packed? per row */
    for (const MDOperand &o : in->operands()) {
        auto *e = dyn_cast_or_null<MDTuple>(o.get());
        auto *nm = e && e->getNumOperands() > 4 ? dyn_cast_or_null<MDString>(e->getOperand(1).get()) : nullptr;
        auto *ix = nm ? dyn_cast_or_null<MDTuple>(e->getOperand(4).get()) : nullptr;
        if (!ix) continue;
        bool ok = true, any = false;
        uint64_t id = md_int(e->getOperand(0), &ok);
        std::vector<bool> rows;
        for (const MDOperand &r : ix->operands()) { rows.push_back(packed_semantic(L, nm->getString(), md_int(r, &ok))); any = any || rows.back(); }
        if (ok && any) packed.push_back({id, rows});
    }
    if (packed.empty()) return 0;

    std::vector<CallInst *> loads;
    for (Function &f : m)
        for (BasicBlock &b : f)
            for (Instruction &i : b) {
                auto *c = dyn_cast<CallInst>(&i);
                if (!c || !is_dx_op(c, kOpLoadInput)) continue;
                bool ok = c->arg_size() >= 4;
                uint64_t id = ok ? cint(c->getArgOperand(1), &ok) : 0;
                if (!ok) { say(note, "an input is read with a computed id%s"); return -1; }
                for (auto &p : packed) {
                    if (p.first != id) continue;
                    bool row_ok = true;
                    uint64_t row = cint(c->getArgOperand(2), &row_ok);
                    size_t n = 0;
                    for (bool r : p.second) n += r;
                    if (!row_ok && n != p.second.size()) { say(note, "a computed row mixes packed and other inputs%s"); return -1; }
                    if (row_ok && (row >= p.second.size() || !p.second[row])) continue;
                    if (!c->getType()->isIntegerTy(32) || !isa<ConstantInt>(c->getArgOperand(3))) {
                        say(note, "a packed input is not read as 32-bit integers%s"); return -1;
                    }
                    loads.push_back(c);
                }
            }
    if (loads.empty()) return 0;
    for (CallInst *c : loads) {
        unsigned col = (unsigned)cast<ConstantInt>(c->getArgOperand(3))->getZExtValue();
        IRBuilder<> b(c->getNextNode());
        c->setArgOperand(3, ConstantInt::get(c->getArgOperand(3)->getType(), 0));
        Value *s = b.CreateLShr(c, ConstantInt::get(c->getType(), 10 * (col & 3)));
        Value *v = (col & 3) == 3 ? s : b.CreateAnd(s, ConstantInt::get(c->getType(), 1023));
        c->replaceUsesWithIf(v, [&](Use &u) { return u.getUser() != s && u.getUser() != v; });
    }
    say(note, "%s%u read(s) of 10:10:10:2 integer inputs unpacked in the shader", "", (unsigned)loads.size());
    return 1;
}
}  // namespace

extern "C" int madeira_rgb10a2_rewrite(const void *bc, size_t len, const struct madeira_ir_input_layout *L, void **out,
                                       size_t *out_len, char *note_buf, size_t note_cap)
{
    note_t note{note_buf, note_cap};
    const uint8_t *d = (const uint8_t *)bc;
    *out = nullptr; *out_len = 0;
    if (note_buf && note_cap) note_buf[0] = 0;
    if (!L || len < 32 || memcmp(d, "DXBC", 4)) return 0;
    uint32_t nparts = rd32(d + 28);
    if (32 + 4ull * nparts > len) return 0;
    const uint8_t *dxil = nullptr; uint32_t dxil_size = 0;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i);
        if (off + 8ull > len) return 0;
        uint32_t sz = rd32(d + off + 4);
        if (off + 8ull + sz > len) return 0;
        if (!memcmp(d + off, "DXIL", 4)) { dxil = d + off + 8; dxil_size = sz; }
    }
    if (!dxil || dxil_size < 24) return 0;
    uint32_t bc_off = rd32(dxil + 16), bc_size = rd32(dxil + 20);
    if (8ull + bc_off + bc_size > dxil_size) return 0;

    LLVMContext ctx;
    ctx.setOpaquePointers(false);   /* DXIL is typed-pointer IR; keep it that way on the way out */
    auto mb = MemoryBuffer::getMemBuffer(StringRef((const char *)dxil + 8 + bc_off, bc_size), "dxil", false);
    auto mod = parseBitcodeFile(mb->getMemBufferRef(), ctx);
    if (!mod) {
        std::string err = toString(mod.takeError());
        say(note, "bitcode reader: %s", err.c_str());
        return -1;
    }
    int rc = rgb10a2_rewrite(**mod, L, note);
    if (rc <= 0) return rc;
    SmallVector<char, 0> nb;
    { raw_svector_ostream os(nb); WriteBitcodeToFile(**mod, os); }
    while (nb.size() & 3) nb.push_back(0);

    /* Same container rebuild as above: new DXIL part; HASH and the copies of the old bitcode (ILDB, STAT) dropped. */
    std::vector<std::pair<uint32_t, std::vector<uint8_t>>> parts;
    size_t total = 32;
    for (uint32_t i = 0; i < nparts; i++) {
        uint32_t off = rd32(d + 32 + 4 * i), sz = rd32(d + off + 4), cc = rd32(d + off);
        if (!memcmp(&cc, "HASH", 4) || !memcmp(&cc, "ILDB", 4) || !memcmp(&cc, "STAT", 4)) continue;
        std::vector<uint8_t> p(d + off + 8, d + off + 8 + sz);
        if (!memcmp(&cc, "DXIL", 4)) {
            std::vector<uint8_t> q(24 + nb.size());
            memcpy(q.data(), p.data(), 16);
            wr32(q.data() + 4, (uint32_t)(q.size() / 4));
            wr32(q.data() + 16, 16);
            wr32(q.data() + 20, (uint32_t)nb.size());
            memcpy(q.data() + 24, nb.data(), nb.size());
            p.swap(q);
        }
        total += 12 + p.size();
        parts.push_back({cc, std::move(p)});
    }
    uint8_t *o = (uint8_t *)malloc(total);
    if (!o) return -1;
    memcpy(o, d, 24);
    memset(o + 4, 0, 16);                     /* digest: the converter does not check it */
    wr32(o + 24, (uint32_t)total);
    wr32(o + 28, (uint32_t)parts.size());
    size_t w = 32 + 4 * parts.size();
    for (size_t i = 0; i < parts.size(); i++) {
        wr32(o + 32 + 4 * i, (uint32_t)w);
        memcpy(o + w, &parts[i].first, 4);
        wr32(o + w + 4, (uint32_t)parts[i].second.size());
        memcpy(o + w + 8, parts[i].second.data(), parts[i].second.size());
        w += 8 + parts[i].second.size();
    }
    *out = o; *out_len = total;
    return 1;
}
