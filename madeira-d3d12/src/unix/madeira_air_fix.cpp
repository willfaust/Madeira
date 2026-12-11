/* madeira_air_fix.cpp: Repair Apple Metal Shader Converter (MSC 4.0 beta 3)
 * use-before-def SSA violations in lowered Mesh Shader AIR bitcode.
 *
 * Root cause (reproduced offline on both A20 Pro iOS 27.2 and M4 Max macOS 27.0):
 * When MSC lowers scalar DXIL mesh shader outputs (dx.op.storeOutput) into a
 * vector @air.set_vertex_data_mesh.v4f32/.v3f32 call, it inserts the
 * insertelement chain and @air.set_vertex_data_mesh call at component 0's
 * original position, even when components 1..3 (e.g. half->float unpacks via
 * lshr/trunc/bitcast/@air.convert.f.f32.f.f16 or i32->float bitcasts) were
 * computed AFTER component 0 in the same basic block.
 *
 * The resulting AIR bitcode fails `opt -passes=verify` with:
 *   "Instruction does not dominate all uses!"
 * MTLCompilerService skips LLVM verification and feeds the broken SSA directly
 * into AGXCompilerCore, where llvm::RegAllocBase::allocatePhysRegs() hits a
 * NULL VNInfo* (SIGSEGV at 0x0 -> XPC_ERROR_CONNECTION_INTERRUPTED), causing
 * 30+ 6-target and 3-target G-buffer mesh pipelines to be refused by Metal.
 *
 * This pass parses the emitted AIR bitcode using the LLVM 15 BitcodeReader
 * already linked into libdxmt_combined.a (typed pointers, opaque-pointers=false),
 * detects any same-block use-before-def, hoists the post-use defining chain
 * before its earliest user in topological order, re-emits the bitcode with
 * LLVM 15 BitcodeWriter, and repacks a clean MTLB preserving the original
 * platform/OS/version header, function name, type, version, and metadata.
 *
 * Returns:
 *   0  - no SSA violations found (input untouched, nothing allocated)
 *   1  - repaired; *out_buf (malloc'd) and *out_len hold the clean MTLB
 *  -1  - error parsing or repacking (caller keeps original input)
 */

#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "llvm/Bitcode/BitcodeReader.h"
#include "llvm/Bitcode/BitcodeWriter.h"
#include "llvm/IR/BasicBlock.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instruction.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Metadata.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/raw_ostream.h"

namespace {

#pragma pack(push, 1)
struct MTLBHeaderRaw {
    uint32_t Magic;
    uint16_t Platform;
    uint16_t VersionMajor;
    uint16_t VersionMinor;
    uint8_t  Type;
    uint8_t  OS;
    uint16_t OSVersionMajor;
    uint16_t OSVersionMinor;
    uint64_t FileSize;
    uint64_t FunctionListOffset;
    uint64_t FunctionListSize;
    uint64_t PublicMetadataOffset;
    uint64_t PublicMetadataSize;
    uint64_t PrivateMetadataOffset;
    uint64_t PrivateMetadataSize;
    uint64_t BitcodeOffset;
    uint64_t BitcodeSize;
};
#pragma pack(pop)

static_assert(sizeof(MTLBHeaderRaw) == 0x58, "MTLBHeaderRaw must be 88 bytes");

static bool repair_bb_dominance(llvm::BasicBlock &BB, int &total_moved) {
    bool changed_any = false;
    for (int iter = 0; iter < 256; iter++) {
        std::unordered_map<const llvm::Instruction *, int> pos;
        int idx = 0;
        for (llvm::Instruction &I : BB) pos[&I] = idx++;

        bool moved_this_iter = false;
        for (llvm::Instruction &U : BB) {
            if (llvm::isa<llvm::PHINode>(U)) continue;
            int u_pos = pos[&U];
            std::vector<llvm::Instruction *> to_hoist;
            std::unordered_set<llvm::Instruction *> seen;
            std::vector<llvm::Instruction *> work;
            for (llvm::Value *op : U.operands()) {
                if (auto *OI = llvm::dyn_cast<llvm::Instruction>(op)) {
                    if (OI->getParent() == &BB && pos[OI] > u_pos &&
                        !OI->isTerminator() && !llvm::isa<llvm::PHINode>(OI) &&
                        seen.insert(OI).second) {
                        work.push_back(OI);
                    }
                }
            }
            if (work.empty()) continue;
            while (!work.empty()) {
                llvm::Instruction *cur = work.back();
                work.pop_back();
                to_hoist.push_back(cur);
                for (llvm::Value *op : cur->operands()) {
                    if (auto *OI = llvm::dyn_cast<llvm::Instruction>(op)) {
                        if (OI->getParent() == &BB && pos[OI] > u_pos &&
                            !OI->isTerminator() && !llvm::isa<llvm::PHINode>(OI) &&
                            seen.insert(OI).second) {
                            work.push_back(OI);
                        }
                    }
                }
            }
            std::sort(to_hoist.begin(), to_hoist.end(),
                      [&](const llvm::Instruction *a, const llvm::Instruction *b) {
                          return pos[a] < pos[b];
                      });
            for (llvm::Instruction *H : to_hoist) {
                H->moveBefore(&U);
                total_moved++;
            }
            moved_this_iter = true;
            changed_any = true;
            break;
        }
        if (!moved_this_iter) break;
    }
    return changed_any;
}

static void append_bytes(std::vector<uint8_t> &v, const void *p, size_t n) {
    const uint8_t *b = static_cast<const uint8_t *>(p);
    v.insert(v.end(), b, b + n);
}

static bool extract_fn_tags(const uint8_t *in_buf, size_t fn_off, size_t fn_end,
                            std::string &fn_name, uint8_t &fn_type, uint8_t vers_bytes[8]) {
    fn_name = "main";
    fn_type = 7; /* Mesh */
    const uint16_t def_vers[4] = {2, 7, 3, 2};
    memcpy(vers_bytes, def_vers, 8);
    if (fn_off + 8 >= fn_end) return false;
    /* Function list starts with u32 fn_count, u32 fn_entry_size, then tags. */
    size_t p = fn_off + 8;
    while (p + 4 <= fn_end) {
        if (memcmp(in_buf + p, "ENDT", 4) == 0) break;
        if (p + 6 > fn_end) break;
        uint16_t tlen = 0;
        memcpy(&tlen, in_buf + p + 4, 2);
        if (p + 6 + tlen > fn_end) break;
        const uint8_t *payload = in_buf + p + 6;
        if (memcmp(in_buf + p, "NAME", 4) == 0 && tlen > 1) {
            size_t slen = tlen;
            while (slen > 0 && payload[slen - 1] == '\0') slen--;
            fn_name.assign(reinterpret_cast<const char *>(payload), slen);
        } else if (memcmp(in_buf + p, "TYPE", 4) == 0 && tlen == 1) {
            fn_type = payload[0];
        } else if (memcmp(in_buf + p, "VERS", 4) == 0 && tlen == 8) {
            memcpy(vers_bytes, payload, 8);
        }
        p += 6 + tlen;
    }
    return true;
}

static bool parse_mtlb_module(const uint8_t *in_buf, size_t in_len,
                              llvm::LLVMContext &ctx,
                              std::unique_ptr<llvm::Module> &out_mod,
                              MTLBHeaderRaw &out_hdr,
                              std::string &err_out) {
    if (!in_buf || in_len < sizeof(MTLBHeaderRaw) || memcmp(in_buf, "MTLB", 4) != 0) {
        err_out = "not MTLB";
        return false;
    }
    memcpy(&out_hdr, in_buf, sizeof(out_hdr));
    if (out_hdr.BitcodeOffset + out_hdr.BitcodeSize > in_len || out_hdr.BitcodeSize < 8) {
        err_out = "bad bitcode range";
        return false;
    }
    const uint8_t *bc_sec = in_buf + out_hdr.BitcodeOffset;
    size_t bc_sec_sz = static_cast<size_t>(out_hdr.BitcodeSize);
    const uint8_t *raw_bc = bc_sec;
    size_t raw_sz = bc_sec_sz;
    if (bc_sec_sz >= 20) {
        uint32_t wmagic = 0, woff = 0, wsz = 0;
        memcpy(&wmagic, bc_sec + 0, 4);
        memcpy(&woff,   bc_sec + 8, 4);
        memcpy(&wsz,    bc_sec + 12, 4);
        if (wmagic == 0x0b17c0deu && woff >= 20 && static_cast<size_t>(woff) + wsz <= bc_sec_sz) {
            raw_bc = bc_sec + woff;
            raw_sz = wsz;
        }
    }
    if (raw_sz < 4 || !(raw_bc[0] == 'B' && raw_bc[1] == 'C' && raw_bc[2] == 0xc0 && raw_bc[3] == 0xde)) {
        err_out = "not LLVM bitcode";
        return false;
    }
    auto mb = llvm::MemoryBuffer::getMemBuffer(
        llvm::StringRef(reinterpret_cast<const char *>(raw_bc), raw_sz), "", false);
    auto mod_or_err = llvm::parseBitcodeFile(mb->getMemBufferRef(), ctx);
    if (!mod_or_err) {
        err_out = llvm::toString(mod_or_err.takeError());
        return false;
    }
    out_mod = std::move(*mod_or_err);
    return true;
}

static bool repack_mtlb_module(const uint8_t *in_buf, size_t in_len,
                               const MTLBHeaderRaw &orig_hdr,
                               llvm::Module &M,
                               uint8_t **out_buf, size_t *out_len) {
    llvm::SmallVector<char, 0> new_bc;
    llvm::raw_svector_ostream bcs(new_bc);
    llvm::WriteBitcodeToFile(M, bcs, false, nullptr, true);

    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(new_bc.data(), static_cast<CC_LONG>(new_bc.size()), digest);

    std::string fn_name;
    uint8_t fn_type = 7;
    uint8_t vers_bytes[8];
    size_t fn_off = static_cast<size_t>(orig_hdr.FunctionListOffset);
    size_t fn_end = std::min(in_len, static_cast<size_t>(orig_hdr.BitcodeOffset));
    extract_fn_tags(in_buf, fn_off, fn_end, fn_name, fn_type, vers_bytes);

    std::vector<uint8_t> fn_def, pub_md, priv_md;
    uint16_t nlen = static_cast<uint16_t>(fn_name.size() + 1);
    append_bytes(fn_def, "NAME", 4);
    append_bytes(fn_def, &nlen, 2);
    append_bytes(fn_def, fn_name.c_str(), nlen);

    uint16_t t1 = 1;
    append_bytes(fn_def, "TYPE", 4);
    append_bytes(fn_def, &t1, 2);
    append_bytes(fn_def, &fn_type, 1);

    uint16_t t32 = 32;
    append_bytes(fn_def, "HASH", 4);
    append_bytes(fn_def, &t32, 2);
    append_bytes(fn_def, digest, 32);

    uint16_t t8 = 8;
    uint64_t bsz = new_bc.size();
    append_bytes(fn_def, "MDSZ", 4);
    append_bytes(fn_def, &t8, 2);
    append_bytes(fn_def, &bsz, 8);

    uint16_t t24 = 24;
    uint64_t zeros[3] = {0, 0, 0};
    append_bytes(fn_def, "OFFT", 4);
    append_bytes(fn_def, &t24, 2);
    append_bytes(fn_def, zeros, 24);

    append_bytes(fn_def, "VERS", 4);
    append_bytes(fn_def, &t8, 2);
    append_bytes(fn_def, vers_bytes, 8);

    append_bytes(fn_def, "ENDT", 4);

    if (orig_hdr.PublicMetadataOffset + orig_hdr.PublicMetadataSize <= in_len &&
        orig_hdr.PublicMetadataSize >= 8) {
        append_bytes(pub_md, in_buf + orig_hdr.PublicMetadataOffset,
                     static_cast<size_t>(orig_hdr.PublicMetadataSize));
    } else {
        uint32_t md4 = 4;
        append_bytes(pub_md, &md4, 4);
        append_bytes(pub_md, "ENDT", 4);
    }
    if (orig_hdr.PrivateMetadataOffset + orig_hdr.PrivateMetadataSize <= in_len &&
        orig_hdr.PrivateMetadataSize >= 8) {
        append_bytes(priv_md, in_buf + orig_hdr.PrivateMetadataOffset,
                     static_cast<size_t>(orig_hdr.PrivateMetadataSize));
    } else {
        uint32_t md4 = 4;
        append_bytes(priv_md, &md4, 4);
        append_bytes(priv_md, "ENDT", 4);
    }

    MTLBHeaderRaw hdr = orig_hdr;
    hdr.FunctionListOffset = sizeof(MTLBHeaderRaw);
    hdr.FunctionListSize = fn_def.size() + 4;
    hdr.PublicMetadataOffset = hdr.FunctionListOffset + hdr.FunctionListSize + 4 + 4;
    hdr.PublicMetadataSize = pub_md.size();
    hdr.PrivateMetadataOffset = hdr.PublicMetadataOffset + hdr.PublicMetadataSize;
    hdr.PrivateMetadataSize = priv_md.size();
    hdr.BitcodeOffset = hdr.PrivateMetadataOffset + hdr.PrivateMetadataSize;
    hdr.BitcodeSize = new_bc.size();
    hdr.FileSize = hdr.BitcodeOffset + hdr.BitcodeSize;

    std::vector<uint8_t> out;
    out.reserve(static_cast<size_t>(hdr.FileSize));
    append_bytes(out, &hdr, sizeof(hdr));
    uint32_t fn_count = 1;
    uint32_t fl_sz = static_cast<uint32_t>(hdr.FunctionListSize);
    append_bytes(out, &fn_count, 4);
    append_bytes(out, &fl_sz, 4);
    append_bytes(out, fn_def.data(), fn_def.size());
    append_bytes(out, "ENDT", 4);
    append_bytes(out, pub_md.data(), pub_md.size());
    append_bytes(out, priv_md.data(), priv_md.size());
    append_bytes(out, new_bc.data(), new_bc.size());

    uint8_t *heap = static_cast<uint8_t *>(malloc(out.size()));
    if (!heap) return false;
    memcpy(heap, out.data(), out.size());
    *out_buf = heap;
    *out_len = out.size();
    return true;
}

static bool get_md_string(const llvm::Metadata *M, std::string &out) {
    if (auto *S = llvm::dyn_cast_or_null<llvm::MDString>(M)) {
        out = S->getString().str();
        return true;
    }
    return false;
}

static bool get_md_u32(const llvm::Metadata *M, uint32_t &out) {
    if (auto *CM = llvm::dyn_cast_or_null<llvm::ConstantAsMetadata>(M)) {
        if (auto *CI = llvm::dyn_cast<llvm::ConstantInt>(CM->getValue())) {
            out = static_cast<uint32_t>(CI->getZExtValue());
            return true;
        }
    }
    return false;
}

static int float_vec_width(llvm::Type *Ty) {
    if (!Ty) return 0;
    if (Ty->isFloatTy()) return 1;
    if (auto *VT = llvm::dyn_cast<llvm::FixedVectorType>(Ty)) {
        if (VT->getElementType()->isFloatTy()) {
            unsigned n = VT->getNumElements();
            if (n >= 2 && n <= 4) return static_cast<int>(n);
        }
    }
    return 0;
}

static const char *float_vec_air_name(int w) {
    switch (w) {
    case 1: return "float";
    case 2: return "float2";
    case 3: return "float3";
    case 4: return "float4";
    default: return "float4";
    }
}

static const char *float_vec_intrinsic_name(int w) {
    switch (w) {
    case 1: return "air.set_vertex_data_mesh.f32";
    case 2: return "air.set_vertex_data_mesh.v2f32";
    case 3: return "air.set_vertex_data_mesh.v3f32";
    case 4: return "air.set_vertex_data_mesh.v4f32";
    default: return "air.set_vertex_data_mesh.v4f32";
    }
}

static llvm::Type *make_float_vec_ty(llvm::LLVMContext &ctx, int w) {
    llvm::Type *f32 = llvm::Type::getFloatTy(ctx);
    return (w == 1) ? f32 : llvm::FixedVectorType::get(f32, static_cast<unsigned>(w));
}

} /* namespace */

extern "C" int madeira_air_repair_ssa(const uint8_t *in_buf, size_t in_len,
                                      uint8_t **out_buf, size_t *out_len,
                                      char *note, size_t note_cap) {
    if (out_buf) *out_buf = nullptr;
    if (out_len) *out_len = 0;
    if (note && note_cap) note[0] = '\0';
    if (!in_buf || in_len < sizeof(MTLBHeaderRaw) || memcmp(in_buf, "MTLB", 4) != 0)
        return 0;

    llvm::LLVMContext ctx;
    ctx.setOpaquePointers(false);
    std::unique_ptr<llvm::Module> M;
    MTLBHeaderRaw orig_hdr{};
    std::string perr;
    if (!parse_mtlb_module(in_buf, in_len, ctx, M, orig_hdr, perr)) {
        if (note && note_cap) snprintf(note, note_cap, "AIR parse failed: %s", perr.c_str());
        return -1;
    }

    int total_moved = 0;
    for (llvm::Function &F : *M) {
        for (llvm::BasicBlock &BB : F) {
            repair_bb_dominance(BB, total_moved);
        }
    }
    if (total_moved == 0)
        return 0;

    uint8_t *heap = nullptr;
    size_t hlen = 0;
    if (!repack_mtlb_module(in_buf, in_len, orig_hdr, *M, &heap, &hlen))
        return -1;
    if (out_buf) *out_buf = heap;
    else free(heap);
    if (out_len) *out_len = hlen;
    if (note && note_cap)
        snprintf(note, note_cap, "hoisted %d use-before-def inst(s) (%zu -> %zu B)",
                 total_moved, in_len, hlen);
    return 1;
}

/* Pack mesh->fragment vertex outputs tightly into float4 buckets and strip
 * fragment-unused vertex outputs + trailing constant-zero clip distances.
 * Fixes Metal's "Total mesh size (34816..38400) exceeds maximum (32768)" error
 * caused by MSC 4.0 beta 3 splitting DXIL float3+float packed rows into separate
 * air.mesh_vertex_data slots and duplicating unused SV_ClipDistance / varyings.
 *
 * Returns:
 *   1  - packed; *ms_out and *ms_out_len (and *ps_out / *ps_out_len when ps_in != NULL)
 *        hold malloc'd MTLBs
 *   0  - nothing could be packed/dropped
 *  -1  - parse/verify error
 */
extern "C" int madeira_air_pack_mesh_pair(const uint8_t *ms_in, size_t ms_len,
                                          const uint8_t *ps_in, size_t ps_len,
                                          uint8_t **ms_out, size_t *ms_out_len,
                                          uint8_t **ps_out, size_t *ps_out_len,
                                          char *note, size_t note_cap) {
    if (ms_out) *ms_out = nullptr;
    if (ms_out_len) *ms_out_len = 0;
    if (ps_out) *ps_out = nullptr;
    if (ps_out_len) *ps_out_len = 0;
    if (note && note_cap) note[0] = '\0';
    if (!ms_in || !ms_len) return -1;

    llvm::LLVMContext ms_ctx, ps_ctx;
    ms_ctx.setOpaquePointers(false);
    ps_ctx.setOpaquePointers(false);
    std::unique_ptr<llvm::Module> MS, PS;
    MTLBHeaderRaw ms_hdr{}, ps_hdr{};
    std::string perr;
    if (!parse_mtlb_module(ms_in, ms_len, ms_ctx, MS, ms_hdr, perr)) {
        if (note && note_cap) snprintf(note, note_cap, "MS parse failed: %s", perr.c_str());
        return -1;
    }
    bool has_ps = (ps_in != nullptr && ps_len > 0);
    if (has_ps && !parse_mtlb_module(ps_in, ps_len, ps_ctx, PS, ps_hdr, perr)) {
        if (note && note_cap) snprintf(note, note_cap, "PS parse failed: %s", perr.c_str());
        return -1;
    }

    /* 1. Locate MS !air.mesh -> mesh_type_info -> vertex_outputs */
    llvm::NamedMDNode *meshNMD = MS->getNamedMetadata("air.mesh");
    if (!meshNMD || meshNMD->getNumOperands() < 1) return 0;
    llvm::MDNode *meshEntryMD = meshNMD->getOperand(0);
    if (!meshEntryMD || meshEntryMD->getNumOperands() < 3) return 0;
    auto *msFnVal = llvm::dyn_cast_or_null<llvm::ValueAsMetadata>(meshEntryMD->getOperand(0).get());
    llvm::Function *msMain = msFnVal ? llvm::dyn_cast_or_null<llvm::Function>(msFnVal->getValue()) : nullptr;
    auto *msArgsMD = llvm::dyn_cast_or_null<llvm::MDNode>(meshEntryMD->getOperand(2).get());
    if (!msMain || !msArgsMD) return 0;

    int meshArgMDIdx = -1;
    llvm::MDNode *meshArgMD = nullptr;
    llvm::MDNode *meshTypeInfoMD = nullptr;
    llvm::MDNode *vtxOutsMD = nullptr;
    for (unsigned i = 0; i < msArgsMD->getNumOperands(); i++) {
        auto *AMD = llvm::dyn_cast_or_null<llvm::MDNode>(msArgsMD->getOperand(i).get());
        if (!AMD || AMD->getNumOperands() < 3) continue;
        std::string tag;
        if (get_md_string(AMD->getOperand(1).get(), tag) && tag == "air.mesh") {
            auto *MTI = llvm::dyn_cast_or_null<llvm::MDNode>(AMD->getOperand(2).get());
            if (MTI && MTI->getNumOperands() >= 5) {
                std::string mti_tag;
                if (get_md_string(MTI->getOperand(0).get(), mti_tag) && mti_tag == "air.mesh_type_info") {
                    meshArgMDIdx = static_cast<int>(i);
                    meshArgMD = AMD;
                    meshTypeInfoMD = MTI;
                    vtxOutsMD = llvm::dyn_cast_or_null<llvm::MDNode>(MTI->getOperand(1).get());
                    break;
                }
            }
        }
    }
    if (!vtxOutsMD) return 0;

    /* 2. Locate PS !air.fragment -> fragment inputs */
    struct PSInputInfo {
        uint32_t old_arg_idx = 0;
        unsigned md_idx = 0;
        std::string user_name;
        std::vector<std::string> interp_tags;
        std::string interp_key;
        int float_w = 0;
        bool is_used = false;
    };
    llvm::NamedMDNode *fragNMD = has_ps ? PS->getNamedMetadata("air.fragment") : nullptr;
    llvm::MDNode *fragEntryMD = (fragNMD && fragNMD->getNumOperands() >= 1) ? fragNMD->getOperand(0) : nullptr;
    llvm::Function *psMain = nullptr;
    llvm::MDNode *psArgsMD = nullptr;
    std::unordered_map<std::string, PSInputInfo> ps_inputs;
    if (fragEntryMD && fragEntryMD->getNumOperands() >= 3) {
        if (auto *V = llvm::dyn_cast_or_null<llvm::ValueAsMetadata>(fragEntryMD->getOperand(0).get()))
            psMain = llvm::dyn_cast_or_null<llvm::Function>(V->getValue());
        psArgsMD = llvm::dyn_cast_or_null<llvm::MDNode>(fragEntryMD->getOperand(2).get());
    }
    if (has_ps && (!psMain || !psArgsMD)) return 0;

    if (psMain && psArgsMD) {
        for (unsigned i = 0; i < psArgsMD->getNumOperands(); i++) {
            auto *AMD = llvm::dyn_cast_or_null<llvm::MDNode>(psArgsMD->getOperand(i).get());
            if (!AMD || AMD->getNumOperands() < 3) continue;
            uint32_t aidx = 0;
            std::string tag, uname;
            if (!get_md_u32(AMD->getOperand(0).get(), aidx)) continue;
            if (!get_md_string(AMD->getOperand(1).get(), tag) || tag != "air.fragment_input") continue;
            if (!get_md_string(AMD->getOperand(2).get(), uname)) continue;
            if (aidx >= psMain->arg_size()) continue;
            PSInputInfo info;
            info.old_arg_idx = aidx;
            info.md_idx = i;
            info.user_name = uname;
            bool marked_unused = false;
            for (unsigned j = 3; j < AMD->getNumOperands(); j++) {
                std::string s;
                if (!get_md_string(AMD->getOperand(j).get(), s)) continue;
                if (s == "air.arg_type_name") break;
                info.interp_tags.push_back(s);
                if (!info.interp_key.empty()) info.interp_key += "|";
                info.interp_key += s;
            }
            for (unsigned j = 3; j < AMD->getNumOperands(); j++) {
                std::string s;
                if (get_md_string(AMD->getOperand(j).get(), s) && s == "air.arg_unused") {
                    marked_unused = true;
                    break;
                }
            }
            llvm::Argument *arg = psMain->getArg(aidx);
            info.float_w = float_vec_width(arg->getType());
            info.is_used = (!marked_unused && !arg->use_empty());
            ps_inputs[uname] = std::move(info);
        }
    }

    /* 3. Inspect MS clip distances and set_vertex_data_mesh calls */
    std::vector<llvm::CallInst *> clip_calls;
    std::unordered_map<uint32_t, std::vector<llvm::CallInst *>> slot_calls;
    llvm::Value *mesh_ptr_val = nullptr;
    for (llvm::BasicBlock &BB : *msMain) {
        for (llvm::Instruction &I : BB) {
            auto *CI = llvm::dyn_cast<llvm::CallInst>(&I);
            if (!CI || !CI->getCalledFunction()) continue;
            llvm::StringRef fn = CI->getCalledFunction()->getName();
            if (fn == "air.set_clip_distance_mesh" && CI->arg_size() >= 4) {
                clip_calls.push_back(CI);
            } else if (fn.startswith("air.set_vertex_data_mesh.") && CI->arg_size() >= 4) {
                mesh_ptr_val = CI->getArgOperand(0);
                if (auto *SC = llvm::dyn_cast<llvm::ConstantInt>(CI->getArgOperand(1))) {
                    slot_calls[static_cast<uint32_t>(SC->getZExtValue())].push_back(CI);
                }
            }
        }
    }

    /* Shrink air.clip_distance array if trailing indices are always constant >= 0.0 */
    int clip_orig_n = 0, clip_new_n = 0;
    bool clip_changed = false;
    for (unsigned i = 0; i < vtxOutsMD->getNumOperands(); i++) {
        auto *OMD = llvm::dyn_cast_or_null<llvm::MDNode>(vtxOutsMD->getOperand(i).get());
        if (!OMD || OMD->getNumOperands() < 3) continue;
        std::string tag, tag2;
        uint32_t arr_n = 0;
        if (get_md_string(OMD->getOperand(0).get(), tag) && tag == "air.clip_distance" &&
            get_md_string(OMD->getOperand(1).get(), tag2) && tag2 == "air.clip_distance_array_size" &&
            get_md_u32(OMD->getOperand(2).get(), arr_n) && arr_n > 1) {
            clip_orig_n = static_cast<int>(arr_n);
            int max_active = -1;
            bool dynamic_idx = false;
            for (llvm::CallInst *CC : clip_calls) {
                auto *IdxC = llvm::dyn_cast<llvm::ConstantInt>(CC->getArgOperand(1));
                if (!IdxC) { dynamic_idx = true; break; }
                int idx = static_cast<int>(IdxC->getZExtValue());
                llvm::Value *val = CC->getArgOperand(3);
                bool const_nonneg = false;
                if (auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(val)) {
                    double dv = CFP->getValueAPF().convertToDouble();
                    if (dv >= 0.0 && dv == dv) const_nonneg = true;
                }
                if (!const_nonneg && idx > max_active) max_active = idx;
            }
            if (!dynamic_idx) {
                clip_new_n = (max_active < 0) ? 0 : (max_active + 1);
                if (clip_new_n < clip_orig_n) clip_changed = true;
            } else {
                clip_new_n = clip_orig_n;
            }
            break;
        }
    }

    /* 4. Classify every MS air.mesh_vertex_data slot */
    struct MSSlot {
        unsigned vtx_md_idx = 0;
        uint32_t old_slot = 0;
        std::string user_name;
        llvm::MDNode *orig_md = nullptr;
        int float_w = 0;
        std::string interp_key;
        std::vector<std::string> interp_tags;
        llvm::BasicBlock *single_bb = nullptr;
        llvm::Value *single_vtx = nullptr;
        llvm::CallInst *single_call = nullptr;
        enum Action { KEEP, DROP, PACK } action = KEEP;
        uint32_t new_slot = 0;
    };
    std::vector<MSSlot> ms_slots;
    int dropped_slots = 0, dropped_scalars = 0;
    for (unsigned i = 0; i < vtxOutsMD->getNumOperands(); i++) {
        auto *OMD = llvm::dyn_cast_or_null<llvm::MDNode>(vtxOutsMD->getOperand(i).get());
        if (!OMD || OMD->getNumOperands() < 3) continue;
        std::string tag, uname;
        uint32_t sidx = 0;
        if (!get_md_string(OMD->getOperand(0).get(), tag) || tag != "air.mesh_vertex_data") continue;
        if (!get_md_u32(OMD->getOperand(1).get(), sidx)) continue;
        if (!get_md_string(OMD->getOperand(2).get(), uname)) continue;

        MSSlot sl;
        sl.vtx_md_idx = i;
        sl.old_slot = sidx;
        sl.user_name = uname;
        sl.orig_md = OMD;

        auto it_calls = slot_calls.find(sidx);
        if (it_calls != slot_calls.end() && it_calls->second.size() == 1) {
            sl.single_call = it_calls->second[0];
            sl.single_bb = sl.single_call->getParent();
            sl.single_vtx = sl.single_call->getArgOperand(2);
            sl.float_w = float_vec_width(sl.single_call->getArgOperand(3)->getType());
        }

        if (has_ps) {
            auto pit = ps_inputs.find(uname);
            if (pit == ps_inputs.end() || !pit->second.is_used) {
                sl.action = MSSlot::DROP;
                dropped_slots++;
                dropped_scalars += (sl.float_w > 0 ? sl.float_w : 4);
            } else {
                const PSInputInfo &pi = pit->second;
                /* Pack any <4-wide float slot with matching single call + matching PS float width */
                if (sl.single_call && sl.float_w >= 1 && sl.float_w <= 3 &&
                    pi.float_w == sl.float_w &&
                    pi.interp_key.find("air.flat") == std::string::npos) {
                    sl.action = MSSlot::PACK;
                    sl.interp_key = pi.interp_key;
                    sl.interp_tags = pi.interp_tags;
                }
            }
        } else {
            /* No PS (depth-only): all vertex_data slots are unused! */
            sl.action = MSSlot::DROP;
            dropped_slots++;
        }
        ms_slots.push_back(std::move(sl));
    }

    /* 5. Group PACK slots by (BB, vtx_idx, interp_key) and pack scalars into float4 buckets */
    struct ScalarSrc {
        size_t ms_slot_idx;
        int comp; /* 0..2 */
    };
    struct Bucket {
        llvm::BasicBlock *bb = nullptr;
        llvm::Value *vtx = nullptr;
        std::string interp_key;
        std::vector<std::string> interp_tags;
        std::vector<ScalarSrc> lanes; /* 1..4 */
        uint32_t new_slot = 0;
        std::string user_name;
        std::string arg_name;
    };
    std::vector<Bucket> buckets;
    struct GroupKey {
        llvm::BasicBlock *bb;
        llvm::Value *vtx;
        std::string ikey;
        bool operator==(const GroupKey &o) const { return bb == o.bb && vtx == o.vtx && ikey == o.ikey; }
    };
    std::vector<std::pair<GroupKey, std::vector<size_t>>> groups;
    for (size_t i = 0; i < ms_slots.size(); i++) {
        if (ms_slots[i].action != MSSlot::PACK) continue;
        GroupKey gk{ms_slots[i].single_bb, ms_slots[i].single_vtx, ms_slots[i].interp_key};
        size_t gidx = groups.size();
        for (size_t g = 0; g < groups.size(); g++) {
            if (groups[g].first == gk) { gidx = g; break; }
        }
        if (gidx == groups.size()) groups.push_back({gk, {}});
        groups[gidx].second.push_back(i);
    }

    /* Only pack a group if it actually reduces slot count! */
    for (auto &gp : groups) {
        int total_sc = 0;
        for (size_t si : gp.second) total_sc += ms_slots[si].float_w;
        int needed_buckets = (total_sc + 3) / 4;
        if (needed_buckets >= static_cast<int>(gp.second.size())) {
            for (size_t si : gp.second) ms_slots[si].action = MSSlot::KEEP;
            continue;
        }
        /* Sort slots descending by width (3, 2, 1) to minimize split vectors, then fill 4-wide buckets. */
        std::vector<size_t> order = gp.second;
        std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
            return ms_slots[a].float_w > ms_slots[b].float_w;
        });
        /* First pass: try whole-slot placement into existing buckets with room; if none, split across buckets. */
        size_t first_b = buckets.size();
        std::vector<size_t> leftovers;
        for (size_t si : order) {
            int w = ms_slots[si].float_w;
            bool placed = false;
            for (size_t b = first_b; b < buckets.size(); b++) {
                if (static_cast<int>(buckets[b].lanes.size()) + w <= 4) {
                    for (int c = 0; c < w; c++) buckets[b].lanes.push_back({si, c});
                    placed = true;
                    break;
                }
            }
            if (!placed) {
                if (static_cast<int>(buckets.size() - first_b) < needed_buckets) {
                    Bucket nb;
                    nb.bb = gp.first.bb;
                    nb.vtx = gp.first.vtx;
                    nb.interp_key = gp.first.ikey;
                    nb.interp_tags = ms_slots[si].interp_tags;
                    for (int c = 0; c < w; c++) nb.lanes.push_back({si, c});
                    buckets.push_back(std::move(nb));
                } else {
                    leftovers.push_back(si);
                }
            }
        }
        /* Fill remaining lanes of the existing `needed_buckets` buckets with leftover components. */
        for (size_t si : leftovers) {
            int w = ms_slots[si].float_w;
            for (int c = 0; c < w; c++) {
                bool placed = false;
                for (size_t b = first_b; b < buckets.size(); b++) {
                    if (buckets[b].lanes.size() < 4) {
                        buckets[b].lanes.push_back({si, c});
                        placed = true;
                        break;
                    }
                }
                if (!placed) {
                    Bucket nb;
                    nb.bb = gp.first.bb;
                    nb.vtx = gp.first.vtx;
                    nb.interp_key = gp.first.ikey;
                    nb.interp_tags = ms_slots[si].interp_tags;
                    nb.lanes.push_back({si, c});
                    buckets.push_back(std::move(nb));
                }
            }
        }
    }

    int packed_old_slots = 0;
    for (const auto &sl : ms_slots) if (sl.action == MSSlot::PACK) packed_old_slots++;
    if (!clip_changed && dropped_slots == 0 && buckets.empty())
        return 0;

    /* Assign sequential new slot indices for MS: KEPT slots first, then PACKED buckets */
    uint32_t next_slot = 0;
    for (auto &sl : ms_slots) {
        if (sl.action == MSSlot::KEEP) sl.new_slot = next_slot++;
    }
    for (size_t bi = 0; bi < buckets.size(); bi++) {
        buckets[bi].new_slot = next_slot++;
        char nbuf[64], ubuf[80];
        snprintf(nbuf, sizeof nbuf, "mad_pack_%zu", bi);
        snprintf(ubuf, sizeof ubuf, "user(%s)", nbuf);
        buckets[bi].arg_name = nbuf;
        buckets[bi].user_name = ubuf;
    }

    /* 6. Rewrite MS instructions */
    llvm::Type *i32Ty = llvm::Type::getInt32Ty(ms_ctx);
    llvm::Type *voidTy = llvm::Type::getVoidTy(ms_ctx);

    if (clip_changed) {
        for (llvm::CallInst *CC : clip_calls) {
            auto *IdxC = llvm::dyn_cast<llvm::ConstantInt>(CC->getArgOperand(1));
            if (IdxC && static_cast<int>(IdxC->getZExtValue()) >= clip_new_n) {
                CC->eraseFromParent();
            }
        }
    }

    /* Update slot index on KEPT calls */
    for (const auto &sl : ms_slots) {
        if (sl.action == MSSlot::KEEP && sl.new_slot != sl.old_slot) {
            auto it = slot_calls.find(sl.old_slot);
            if (it != slot_calls.end()) {
                for (llvm::CallInst *CI : it->second)
                    CI->setArgOperand(1, llvm::ConstantInt::get(i32Ty, sl.new_slot));
            }
        }
    }

    /* Emit packed set_vertex_data_mesh calls right after the latest contributing call in BB */
    if (!buckets.empty() && mesh_ptr_val) {
        llvm::Type *meshPtrTy = mesh_ptr_val->getType();
        for (const auto &bk : buckets) {
            std::unordered_map<const llvm::Instruction *, int> pos;
            int idx = 0;
            for (llvm::Instruction &I : *bk.bb) pos[&I] = idx++;

            llvm::CallInst *latest_call = nullptr;
            int latest_pos = -1;
            for (const auto &ln : bk.lanes) {
                llvm::CallInst *c = ms_slots[ln.ms_slot_idx].single_call;
                if (pos[c] > latest_pos) {
                    latest_pos = pos[c];
                    latest_call = c;
                }
            }
            llvm::IRBuilder<> B(latest_call->getNextNode());
            int W = static_cast<int>(bk.lanes.size());
            llvm::Type *vecTy = make_float_vec_ty(ms_ctx, W);
            llvm::Value *packed = (W == 1) ? nullptr : llvm::UndefValue::get(vecTy);
            for (int lane = 0; lane < W; lane++) {
                const auto &src = bk.lanes[lane];
                llvm::Value *srcVal = ms_slots[src.ms_slot_idx].single_call->getArgOperand(3);
                llvm::Value *scalar = srcVal;
                if (ms_slots[src.ms_slot_idx].float_w > 1)
                    scalar = B.CreateExtractElement(srcVal, llvm::ConstantInt::get(i32Ty, src.comp));
                if (W == 1) packed = scalar;
                else packed = B.CreateInsertElement(packed, scalar, llvm::ConstantInt::get(i32Ty, lane));
            }
            llvm::FunctionType *FTy = llvm::FunctionType::get(
                voidTy, {meshPtrTy, i32Ty, i32Ty, vecTy}, false);
            llvm::FunctionCallee callee = MS->getOrInsertFunction(float_vec_intrinsic_name(W), FTy);
            B.CreateCall(callee, {mesh_ptr_val, llvm::ConstantInt::get(i32Ty, bk.new_slot), bk.vtx, packed});
        }
    }

    /* Erase old calls for DROP and PACK slots */
    for (const auto &sl : ms_slots) {
        if (sl.action == MSSlot::DROP || sl.action == MSSlot::PACK) {
            auto it = slot_calls.find(sl.old_slot);
            if (it != slot_calls.end()) {
                for (llvm::CallInst *CI : it->second) CI->eraseFromParent();
            }
        }
    }

    /* 7. Rebuild MS !vtx_outs metadata */
    std::vector<llvm::Metadata *> new_vtx_outs;
    for (unsigned i = 0; i < vtxOutsMD->getNumOperands(); i++) {
        auto *OMD = llvm::dyn_cast_or_null<llvm::MDNode>(vtxOutsMD->getOperand(i).get());
        if (!OMD || OMD->getNumOperands() < 1) { new_vtx_outs.push_back(OMD); continue; }
        std::string tag;
        get_md_string(OMD->getOperand(0).get(), tag);
        if (tag == "air.clip_distance") {
            if (clip_changed) {
                if (clip_new_n == 0) continue;
                std::vector<llvm::Metadata *> ops;
                for (unsigned j = 0; j < OMD->getNumOperands(); j++) {
                    if (j == 2) ops.push_back(llvm::ConstantAsMetadata::get(llvm::ConstantInt::get(i32Ty, clip_new_n)));
                    else ops.push_back(OMD->getOperand(j).get());
                }
                new_vtx_outs.push_back(llvm::MDNode::get(ms_ctx, ops));
            } else {
                new_vtx_outs.push_back(OMD);
            }
        } else if (tag == "air.mesh_vertex_data") {
            /* Emitted below in clean slot order */
        } else {
            new_vtx_outs.push_back(OMD);
        }
    }
    for (const auto &sl : ms_slots) {
        if (sl.action != MSSlot::KEEP) continue;
        std::vector<llvm::Metadata *> ops;
        for (unsigned j = 0; j < sl.orig_md->getNumOperands(); j++) {
            if (j == 1) ops.push_back(llvm::ConstantAsMetadata::get(llvm::ConstantInt::get(i32Ty, sl.new_slot)));
            else ops.push_back(sl.orig_md->getOperand(j).get());
        }
        new_vtx_outs.push_back(llvm::MDNode::get(ms_ctx, ops));
    }
    for (const auto &bk : buckets) {
        int W = static_cast<int>(bk.lanes.size());
        std::vector<llvm::Metadata *> ops = {
            llvm::MDString::get(ms_ctx, "air.mesh_vertex_data"),
            llvm::ConstantAsMetadata::get(llvm::ConstantInt::get(i32Ty, bk.new_slot)),
            llvm::MDString::get(ms_ctx, bk.user_name),
            llvm::MDString::get(ms_ctx, "air.arg_type_name"),
            llvm::MDString::get(ms_ctx, float_vec_air_name(W)),
            llvm::MDString::get(ms_ctx, "air.arg_name"),
            llvm::MDString::get(ms_ctx, bk.arg_name),
        };
        new_vtx_outs.push_back(llvm::MDNode::get(ms_ctx, ops));
    }
    llvm::MDNode *newVtxOutsMD = llvm::MDNode::get(ms_ctx, new_vtx_outs);
    std::vector<llvm::Metadata *> new_mti_ops;
    for (unsigned j = 0; j < meshTypeInfoMD->getNumOperands(); j++) {
        new_mti_ops.push_back(j == 1 ? newVtxOutsMD : meshTypeInfoMD->getOperand(j).get());
    }
    llvm::MDNode *newMTI = llvm::MDNode::get(ms_ctx, new_mti_ops);
    std::vector<llvm::Metadata *> new_marg_ops;
    for (unsigned j = 0; j < meshArgMD->getNumOperands(); j++) {
        new_marg_ops.push_back(j == 2 ? newMTI : meshArgMD->getOperand(j).get());
    }
    llvm::MDNode *newMeshArgMD = llvm::MDNode::get(ms_ctx, new_marg_ops);
    std::vector<llvm::Metadata *> new_margs_ops;
    for (unsigned j = 0; j < msArgsMD->getNumOperands(); j++) {
        new_margs_ops.push_back(static_cast<int>(j) == meshArgMDIdx ? newMeshArgMD : msArgsMD->getOperand(j).get());
    }
    llvm::MDNode *newMSArgsMD = llvm::MDNode::get(ms_ctx, new_margs_ops);
    std::vector<llvm::Metadata *> new_mentry_ops;
    for (unsigned j = 0; j < meshEntryMD->getNumOperands(); j++) {
        new_mentry_ops.push_back(j == 2 ? newMSArgsMD : meshEntryMD->getOperand(j).get());
    }
    meshNMD->setOperand(0, llvm::MDNode::get(ms_ctx, new_mentry_ops));

    /* Run SSA repair pass on MS just in case */
    int moved_ms = 0;
    for (llvm::Function &F : *MS)
        for (llvm::BasicBlock &BB : F)
            repair_bb_dominance(BB, moved_ms);

    if (llvm::verifyModule(*MS, nullptr)) {
        if (note && note_cap) snprintf(note, note_cap, "packed MS failed LLVM verifyModule");
        return -1;
    }

    /* 8. Rewrite PS (if present and any PS inputs were dropped or packed) */
    bool ps_changed = false;
    if (has_ps && psMain && psArgsMD && (dropped_slots > 0 || !buckets.empty())) {
        /* Map old PS arg_idx -> action */
        std::unordered_map<uint32_t, MSSlot::Action> ps_arg_action;
        std::unordered_map<uint32_t, size_t> ps_arg_to_ms_slot;
        for (size_t i = 0; i < ms_slots.size(); i++) {
            auto pit = ps_inputs.find(ms_slots[i].user_name);
            if (pit != ps_inputs.end()) {
                ps_arg_action[pit->second.old_arg_idx] = ms_slots[i].action;
                ps_arg_to_ms_slot[pit->second.old_arg_idx] = i;
            }
        }

        /* Build new PS arg types & metadata mapping */
        llvm::Type *psI32 = llvm::Type::getInt32Ty(ps_ctx);
        std::vector<llvm::Type *> newParamTys;
        std::vector<int> old_to_new_arg(psMain->arg_size(), -1);
        std::vector<llvm::Metadata *> newPSArgsMD;
        std::vector<uint32_t> old_arg_order;

        /* Map old_arg_idx -> MDNode in psArgsMD */
        std::unordered_map<uint32_t, llvm::MDNode *> oldArgMDMap;
        for (unsigned i = 0; i < psArgsMD->getNumOperands(); i++) {
            auto *AMD = llvm::dyn_cast_or_null<llvm::MDNode>(psArgsMD->getOperand(i).get());
            uint32_t aidx = 0;
            if (AMD && AMD->getNumOperands() >= 2 && get_md_u32(AMD->getOperand(0).get(), aidx))
                oldArgMDMap[aidx] = AMD;
        }

        for (uint32_t old_i = 0; old_i < psMain->arg_size(); old_i++) {
            auto ait = ps_arg_action.find(old_i);
            if (ait != ps_arg_action.end() && (ait->second == MSSlot::DROP || ait->second == MSSlot::PACK)) {
                ps_changed = true;
                continue;
            }
            uint32_t new_i = static_cast<uint32_t>(newParamTys.size());
            old_to_new_arg[old_i] = static_cast<int>(new_i);
            old_arg_order.push_back(old_i);
            newParamTys.push_back(psMain->getArg(old_i)->getType());
            if (auto *AMD = oldArgMDMap[old_i]) {
                std::vector<llvm::Metadata *> ops;
                for (unsigned j = 0; j < AMD->getNumOperands(); j++) {
                    if (j == 0) ops.push_back(llvm::ConstantAsMetadata::get(llvm::ConstantInt::get(psI32, new_i)));
                    else ops.push_back(AMD->getOperand(j).get());
                }
                newPSArgsMD.push_back(llvm::MDNode::get(ps_ctx, ops));
            }
        }

        /* Append new packed bucket parameters */
        std::vector<uint32_t> bucket_ps_arg_idx(buckets.size(), 0);
        for (size_t bi = 0; bi < buckets.size(); bi++) {
            const auto &bk = buckets[bi];
            int W = static_cast<int>(bk.lanes.size());
            uint32_t new_i = static_cast<uint32_t>(newParamTys.size());
            bucket_ps_arg_idx[bi] = new_i;
            newParamTys.push_back(make_float_vec_ty(ps_ctx, W));
            std::vector<llvm::Metadata *> ops = {
                llvm::ConstantAsMetadata::get(llvm::ConstantInt::get(psI32, new_i)),
                llvm::MDString::get(ps_ctx, "air.fragment_input"),
                llvm::MDString::get(ps_ctx, bk.user_name),
            };
            for (const auto &t : bk.interp_tags)
                ops.push_back(llvm::MDString::get(ps_ctx, t));
            ops.push_back(llvm::MDString::get(ps_ctx, "air.arg_type_name"));
            ops.push_back(llvm::MDString::get(ps_ctx, float_vec_air_name(W)));
            ops.push_back(llvm::MDString::get(ps_ctx, "air.arg_name"));
            ops.push_back(llvm::MDString::get(ps_ctx, bk.arg_name));
            newPSArgsMD.push_back(llvm::MDNode::get(ps_ctx, ops));
            ps_changed = true;
        }

        if (ps_changed) {
            llvm::FunctionType *newFTy = llvm::FunctionType::get(
                psMain->getReturnType(), newParamTys, psMain->isVarArg());
            llvm::Function *newPSMain = llvm::Function::Create(
                newFTy, psMain->getLinkage(), psMain->getAddressSpace(), "", PS.get());
            newPSMain->takeName(psMain);
            newPSMain->setCallingConv(psMain->getCallingConv());
            newPSMain->setUnnamedAddr(psMain->getUnnamedAddr());

            /* Copy function/return attributes and mapped parameter attributes */
            llvm::AttributeList oldAL = psMain->getAttributes();
            llvm::AttributeList newAL;
            newAL = newAL.addFnAttributes(ps_ctx, llvm::AttrBuilder(ps_ctx, oldAL.getFnAttrs()));
            newAL = newAL.addRetAttributes(ps_ctx, llvm::AttrBuilder(ps_ctx, oldAL.getRetAttrs()));
            for (size_t ni = 0; ni < old_arg_order.size(); ni++) {
                uint32_t oi = old_arg_order[ni];
                llvm::AttributeSet pa = oldAL.getParamAttrs(oi);
                if (pa.hasAttributes())
                    newAL = newAL.addParamAttributes(ps_ctx, static_cast<unsigned>(ni), llvm::AttrBuilder(ps_ctx, pa));
            }
            newPSMain->setAttributes(newAL);
            newPSMain->copyMetadata(psMain, 0);

            /* Splice function body */
            newPSMain->getBasicBlockList().splice(newPSMain->begin(), psMain->getBasicBlockList());

            /* Replace kept arguments */
            for (uint32_t oi = 0; oi < psMain->arg_size(); oi++) {
                if (old_to_new_arg[oi] >= 0) {
                    llvm::Argument *oldA = psMain->getArg(oi);
                    llvm::Argument *newA = newPSMain->getArg(static_cast<unsigned>(old_to_new_arg[oi]));
                    newA->setName(oldA->getName());
                    oldA->replaceAllUsesWith(newA);
                }
            }

            /* Reconstruct packed arguments at the start of entry BB */
            if (!buckets.empty()) {
                llvm::BasicBlock &entryBB = newPSMain->getEntryBlock();
                llvm::IRBuilder<> B(&entryBB, entryBB.getFirstInsertionPt());
                /* Map (ms_slot_idx, comp) -> (bucket_idx, lane) */
                struct LaneLoc { size_t bi; int lane; };
                std::unordered_map<size_t, std::vector<LaneLoc>> slot_locs;
                for (size_t bi = 0; bi < buckets.size(); bi++) {
                    for (int ln = 0; ln < static_cast<int>(buckets[bi].lanes.size()); ln++) {
                        const auto &src = buckets[bi].lanes[ln];
                        auto &v = slot_locs[src.ms_slot_idx];
                        if (v.size() <= static_cast<size_t>(src.comp)) v.resize(src.comp + 1);
                        v[src.comp] = {bi, ln};
                    }
                }
                for (const auto &kv : ps_arg_to_ms_slot) {
                    uint32_t old_arg_i = kv.first;
                    size_t si = kv.second;
                    if (ms_slots[si].action != MSSlot::PACK) continue;
                    llvm::Argument *oldA = psMain->getArg(old_arg_i);
                    int W = ms_slots[si].float_w;
                    const auto &locs = slot_locs[si];
                    llvm::Value *recon = (W == 1) ? nullptr : llvm::UndefValue::get(oldA->getType());
                    for (int c = 0; c < W; c++) {
                        size_t bi = locs[c].bi;
                        int lane = locs[c].lane;
                        llvm::Value *bArg = newPSMain->getArg(bucket_ps_arg_idx[bi]);
                        llvm::Value *sc = bArg;
                        if (buckets[bi].lanes.size() > 1)
                            sc = B.CreateExtractElement(bArg, llvm::ConstantInt::get(psI32, lane));
                        if (W == 1) recon = sc;
                        else recon = B.CreateInsertElement(recon, sc, llvm::ConstantInt::get(psI32, c));
                    }
                    oldA->replaceAllUsesWith(recon);
                }
            }

            /* Update !air.fragment metadata to point to newPSMain and newPSArgsMD */
            std::vector<llvm::Metadata *> new_fentry_ops;
            for (unsigned j = 0; j < fragEntryMD->getNumOperands(); j++) {
                if (j == 0) new_fentry_ops.push_back(llvm::ValueAsMetadata::get(newPSMain));
                else if (j == 2) new_fentry_ops.push_back(llvm::MDNode::get(ps_ctx, newPSArgsMD));
                else new_fentry_ops.push_back(fragEntryMD->getOperand(j).get());
            }
            fragNMD->setOperand(0, llvm::MDNode::get(ps_ctx, new_fentry_ops));

            psMain->eraseFromParent();

            if (llvm::verifyModule(*PS, nullptr)) {
                if (note && note_cap) snprintf(note, note_cap, "packed PS failed LLVM verifyModule");
                return -1;
            }
        }
    }

    /* 9. Repack MS (and PS if modified) */
    uint8_t *ms_heap = nullptr, *ps_heap = nullptr;
    size_t ms_hlen = 0, ps_hlen = 0;
    if (!repack_mtlb_module(ms_in, ms_len, ms_hdr, *MS, &ms_heap, &ms_hlen))
        return -1;
    if (has_ps) {
        if (ps_changed) {
            if (!repack_mtlb_module(ps_in, ps_len, ps_hdr, *PS, &ps_heap, &ps_hlen)) {
                free(ms_heap);
                return -1;
            }
        } else {
            ps_heap = static_cast<uint8_t *>(malloc(ps_len));
            if (!ps_heap) { free(ms_heap); return -1; }
            memcpy(ps_heap, ps_in, ps_len);
            ps_hlen = ps_len;
        }
    }

    if (ms_out) *ms_out = ms_heap; else free(ms_heap);
    if (ms_out_len) *ms_out_len = ms_hlen;
    if (ps_out) *ps_out = ps_heap; else free(ps_heap);
    if (ps_out_len) *ps_out_len = ps_hlen;
    if (note && note_cap)
        snprintf(note, note_cap, "dropped=%d packed=%d->%zu clip=%d->%d",
                 dropped_slots, packed_old_slots, buckets.size(), clip_orig_n, clip_new_n);
    return 1;
}
