// See unitlink.h; js/unitlink.js explains the format and is the reference
// (tools/linkcheck.js compares the two).
#include "unitlink.h"

#include <cstdlib>
#include <cstring>
#include <map>

namespace fexwasm {
namespace {
using Bytes = std::span<const uint8_t>;
struct Reader {
  Bytes B;
  size_t At = 0;
  bool Bad = false;
  uint8_t U8() {
    if (At >= B.size()) { Bad = true; return 0; }
    return B[At++];
  }
  uint32_t U32() {
    uint64_t V = 0;
    uint32_t S = 0;
    uint8_t X;
    do { X = U8(); V |= uint64_t(X & 0x7f) << S; S += 7; } while ((X & 0x80) && S < 35 && !Bad);
    return uint32_t(V);
  }
  void SkipLeb() { while ((U8() & 0x80) && !Bad); }
  int64_t S33() {
    int64_t V = 0;
    uint32_t S = 0;
    uint8_t X;
    do { X = U8(); V |= int64_t(X & 0x7f) << S; S += 7; } while ((X & 0x80) && S < 63 && !Bad);
    if (X & 0x40) V -= int64_t(1) << S;
    return V;
  }
  Bytes Take(size_t N) {
    if (At + N > B.size()) { Bad = true; return {}; }
    auto R = B.subspan(At, N);
    At += N;
    return R;
  }
  std::string Name() { auto S = Take(U32()); return {reinterpret_cast<const char*>(S.data()), S.size()}; }
};
struct Writer {
  std::vector<uint8_t> O;
  void U8(uint8_t X) { O.push_back(X); }
  void U32(uint32_t V) { do { uint8_t X = V & 0x7f; V >>= 7; O.push_back(V ? X | 0x80 : X); } while (V); }
  void S33(int64_t V) {
    for (;;) {
      const uint8_t X = V & 0x7f;
      V >>= 7;
      const bool Done = (V == 0 && !(X & 0x40)) || (V == -1 && (X & 0x40));
      O.push_back(Done ? X : X | 0x80);
      if (Done) return;
    }
  }
  void Put(Bytes A) { O.insert(O.end(), A.begin(), A.end()); }
  void Name(const std::string& S) { U32(uint32_t(S.size())); O.insert(O.end(), S.begin(), S.end()); }
};
struct Import { std::string Mod, Field; uint8_t Kind = 0; Bytes Desc; uint32_t Type = 0; };
struct Module {
  std::vector<Bytes> Types, Code;
  std::vector<Import> Imports;
  std::vector<uint32_t> Funcs;
  uint32_t Run = UINT32_MAX;
};

bool Parse(Bytes B, Module& M, std::string& Err) {
  if (B.size() < 8 || memcmp(B.data(), "\0asm", 4)) { Err = "not a wasm module"; return false; }
  Reader R {B, 8};
  while (R.At < B.size() && !R.Bad) {
    const uint8_t Id = R.U8();
    const uint32_t Size = R.U32();
    const size_t End = R.At + Size;
    if (Id == 1) {
      for (uint32_t N = R.U32(); N-- && !R.Bad;) {
        const size_t S = R.At;
        if (R.U8() != 0x60) { Err = "a type that is not a function"; return false; }
        for (int K = 0; K < 2; K++) for (uint32_t C = R.U32(); C-- && !R.Bad;) R.U8();
        M.Types.push_back(B.subspan(S, R.At - S));
      }
    } else if (Id == 2) {
      for (uint32_t N = R.U32(); N-- && !R.Bad;) {
        Import I;
        I.Mod = R.Name();
        I.Field = R.Name();
        I.Kind = R.U8();
        const size_t S = R.At;
        if (I.Kind == 0) I.Type = R.U32();
        else if (I.Kind == 1) { R.U8(); const uint8_t F = R.U8(); R.U32(); if (F & 1) R.U32(); }
        else if (I.Kind == 2) { const uint8_t F = R.U8(); R.U32(); if (F & 1) R.U32(); }
        else if (I.Kind == 3) { R.U8(); R.U8(); }
        else { Err = "an unknown import kind"; return false; }
        I.Desc = B.subspan(S, R.At - S);
        M.Imports.push_back(std::move(I));
      }
    } else if (Id == 3) {
      for (uint32_t N = R.U32(); N-- && !R.Bad;) M.Funcs.push_back(R.U32());
    } else if (Id == 7) {
      for (uint32_t N = R.U32(); N-- && !R.Bad;) {
        const auto Name = R.Name();
        const uint8_t Kind = R.U8();
        const uint32_t Index = R.U32();
        if (Kind == 0 && Name == "run") M.Run = Index;
      }
    } else if (Id == 10) {
      for (uint32_t N = R.U32(); N-- && !R.Bad;) M.Code.push_back(R.Take(R.U32()));
    } else if (Id != 0) {
      Err = "section " + std::to_string(Id) + " (units have none)";
      return false;
    }
    R.At = End;
  }
  if (R.Bad || M.Funcs.size() != M.Code.size() || M.Run == UINT32_MAX) { Err = "a damaged unit"; return false; }
  return true;
}

struct Maps { std::vector<uint32_t> Ty, Fn, Gl, Tb; };

bool Rewrite(Bytes Body, const Maps& M, Writer& W, std::string& Err) {
  Reader R {Body};
  bool Range = true;
  auto To = [&](const std::vector<uint32_t>& V, uint32_t I) { if (I >= V.size()) { Range = false; return 0u; } return V[I]; };
  const uint32_t NL = R.U32();
  W.U32(NL);
  for (uint32_t I = 0; I < NL && !R.Bad; I++) { W.U32(R.U32()); W.U8(R.U8()); }
  while (R.At < Body.size() && !R.Bad && Range) {
    const size_t S = R.At;
    const uint8_t Op = R.U8();
    auto Copy = [&] { W.Put(Body.subspan(S, std::min(R.At, Body.size()) - S)); };
    auto MemArg = [&] { R.SkipLeb(); R.SkipLeb(); };
    switch (Op) {
    case 0x02: case 0x03: case 0x04: {
      const uint8_t T = R.At < Body.size() ? Body[R.At] : 0;
      if (T == 0x40 || (T >= 0x6f && T <= 0x7f)) { R.At++; Copy(); }
      else { const int64_t V = R.S33(); W.U8(Op); W.S33(To(M.Ty, uint32_t(V))); }
      break;
    }
    case 0x0c: case 0x0d: R.SkipLeb(); Copy(); break;
    case 0x0e: for (uint32_t N = R.U32(); N-- && !R.Bad;) R.SkipLeb(); R.SkipLeb(); Copy(); break;
    case 0x10: case 0x12: { const uint32_t F = R.U32(); W.U8(Op); W.U32(To(M.Fn, F)); break; }
    case 0x11: case 0x13: { const uint32_t T = R.U32(), Tab = R.U32(); W.U8(Op); W.U32(To(M.Ty, T)); W.U32(To(M.Tb, Tab)); break; }
    case 0x1c: for (uint32_t N = R.U32(); N-- && !R.Bad;) R.U8(); Copy(); break;
    case 0x20: case 0x21: case 0x22: R.SkipLeb(); Copy(); break;
    case 0x23: case 0x24: { const uint32_t G = R.U32(); W.U8(Op); W.U32(To(M.Gl, G)); break; }
    case 0x25: case 0x26: { const uint32_t T = R.U32(); W.U8(Op); W.U32(To(M.Tb, T)); break; }
    case 0x3f: case 0x40: R.U8(); Copy(); break;
    case 0x41: case 0x42: R.SkipLeb(); Copy(); break;
    case 0x43: R.Take(4); Copy(); break;
    case 0x44: R.Take(8); Copy(); break;
    case 0xd0: R.U8(); Copy(); break;
    case 0xd2: { const uint32_t F = R.U32(); W.U8(Op); W.U32(To(M.Fn, F)); break; }
    case 0xfc: {
      const uint32_t Sub = R.U32();
      if (Sub <= 7) Copy();
      else if (Sub == 8) { R.SkipLeb(); R.U8(); Copy(); }
      else if (Sub == 9 || Sub == 13) { R.SkipLeb(); Copy(); }
      else if (Sub == 10) { R.U8(); R.U8(); Copy(); }
      else if (Sub == 11) { R.U8(); Copy(); }
      else if (Sub == 12) { const uint32_t E = R.U32(), T = R.U32(); W.U8(Op); W.U32(Sub); W.U32(E); W.U32(To(M.Tb, T)); }
      else if (Sub == 14) { const uint32_t A = R.U32(), B = R.U32(); W.U8(Op); W.U32(Sub); W.U32(To(M.Tb, A)); W.U32(To(M.Tb, B)); }
      else if (Sub >= 15 && Sub <= 17) { const uint32_t T = R.U32(); W.U8(Op); W.U32(Sub); W.U32(To(M.Tb, T)); }
      else { Err = "0xfc " + std::to_string(Sub); return false; }
      break;
    }
    case 0xfd: {
      const uint32_t Sub = R.U32();
      if (Sub <= 0x0b || Sub == 0x5c || Sub == 0x5d) MemArg();
      else if (Sub == 0x0c || Sub == 0x0d) R.Take(16);
      else if (Sub >= 0x15 && Sub <= 0x22) R.Take(1);
      else if (Sub >= 0x54 && Sub <= 0x5b) { MemArg(); R.Take(1); }
      Copy();
      break;
    }
    case 0xfe: { const uint32_t Sub = R.U32(); if (Sub == 0x03) R.U8(); else MemArg(); Copy(); break; }
    default: if (Op >= 0x28 && Op <= 0x3e) MemArg(); Copy(); break;
    }
  }
  if (R.Bad || !Range) { Err = "a damaged function"; return false; }
  return true;
}

// Per-unit imports: the globals a unit has of its own (d, s<i>).
bool Own(const Import& I) {
  if (I.Kind != 3) return false;
  if (I.Field == "d") return true;
  if (I.Field.size() < 2 || I.Field[0] != 's') return false;
  for (size_t K = 1; K < I.Field.size(); K++) if (I.Field[K] < '0' || I.Field[K] > '9') return false;
  return true;
}
} // namespace

static std::vector<uint8_t> Link(const std::vector<Bytes>& Units, const std::vector<std::vector<uint32_t>>* Slots, std::string& Err) {
  std::vector<Module> Mods(Units.size());
  for (size_t K = 0; K < Units.size(); K++) if (!Parse(Units[K], Mods[K], Err)) return {};
  std::vector<Bytes> Types;
  std::map<std::string, uint32_t> TypeAt, FAt, TAt, GAt;
  auto TypeOf = [&](Bytes T) {
    auto [It, New] = TypeAt.emplace(std::string(reinterpret_cast<const char*>(T.data()), T.size()), uint32_t(Types.size()));
    if (New) Types.push_back(T);
    return It->second;
  };
  struct Imp { std::string Mod, Field; Bytes Desc; uint32_t Type; };
  std::vector<Imp> F, T, Me, G;
  std::vector<Maps> Map(Units.size());
  for (size_t K = 0; K < Mods.size(); K++) {
    auto& Mp = Map[K];
    for (auto& Ty : Mods[K].Types) Mp.Ty.push_back(TypeOf(Ty));
    for (auto& I : Mods[K].Imports) {
      const std::string Key = I.Mod + "." + I.Field;
      if (I.Kind == 0) {
        if (I.Type >= Mp.Ty.size()) { Err = "a damaged import"; return {}; }
        auto [It, New] = FAt.emplace(Key + ":" + std::to_string(Mp.Ty[I.Type]), uint32_t(F.size()));
        if (New) F.push_back({I.Mod, I.Field, {}, Mp.Ty[I.Type]});
        Mp.Fn.push_back(It->second);
      } else if (I.Kind == 1) {
        auto [It, New] = TAt.emplace(Key, uint32_t(T.size()));
        if (New) T.push_back({I.Mod, I.Field, I.Desc, 0});
        Mp.Tb.push_back(It->second);
      } else if (I.Kind == 2) {
        if (Me.empty()) Me.push_back({I.Mod, I.Field, I.Desc, 0});
      } else {
        const bool Mine = Own(I);
        std::string U = "u" + std::to_string(K), Field = I.Field;
        if (Mine && Slots) { // (a pack: one displacement, and each slot once)
          U = "p";
          if (Field[0] == 's') {
            const size_t N = size_t(atoi(Field.c_str() + 1));
            if (N >= (*Slots)[K].size()) { Err = "an inline cache too many"; return {}; }
            Field = "s" + std::to_string((*Slots)[K][N]);
          }
        }
        auto [It, New] = GAt.emplace(Mine ? U + "." + Field : Key, uint32_t(G.size()));
        if (New) G.push_back({Mine ? U : I.Mod, Field, I.Desc, 0});
        Mp.Gl.push_back(It->second);
      }
    }
  }
  // (a pack's `place`, below)
  const uint8_t PlaceType[] = {0x60, 2, 0x7f, 0x7f, 0}, AnyTable[] = {0x70, 0, 0};
  const uint32_t PlaceTy = Slots ? TypeOf(PlaceType) : 0;
  if (Slots && T.empty()) T.push_back({"e", "tbl", AnyTable, 0});
  struct Def { uint32_t Type; std::vector<uint8_t> Body; };
  std::vector<Def> Defs;
  std::vector<std::pair<std::string, uint32_t>> Names;
  for (size_t K = 0; K < Mods.size(); K++) {
    auto& M = Mods[K];
    auto& Mp = Map[K];
    const uint32_t First = uint32_t(Mp.Fn.size());
    for (size_t I = 0; I < M.Funcs.size(); I++) Mp.Fn.push_back(uint32_t(F.size() + Defs.size() + I));
    for (size_t I = 0; I < M.Funcs.size(); I++) {
      if (M.Funcs[I] >= Mp.Ty.size()) { Err = "a damaged function type"; return {}; }
      Writer W;
      W.O.reserve(M.Code[I].size() + 64);
      if (!Rewrite(M.Code[I], Mp, W, Err)) return {};
      Defs.push_back({Mp.Ty[M.Funcs[I]], std::move(W.O)});
      if (M.Run == First + I) Names.push_back({"r" + std::to_string(K), Mp.Fn[First + I]});
    }
  }
  // place(slot, k): unit k into the table at slot. JSC makes an object for every
  // function a module exports, ~0.8 KB, in each thread's instance; this way
  // only for those a thread runs.
  const uint8_t PlaceBody[] = {0, 0x20, 0, 0x20, 1, 0x41, 1, 0xfc, 12, 0, 0, 0x0b}; // table.init(slot, k, 1)
  if (Slots) Defs.push_back({PlaceTy, {std::begin(PlaceBody), std::end(PlaceBody)}});
  Writer W;
  size_t Total = 4096;
  for (auto& D : Defs) Total += D.Body.size() + 5;
  W.O.reserve(Total);
  const uint8_t Magic[] = {0, 0x61, 0x73, 0x6d, 1, 0, 0, 0};
  W.Put(Magic);
  auto Section = [&](uint8_t Id, auto&& Fill) { Writer S; Fill(S); W.U8(Id); W.U32(uint32_t(S.O.size())); W.Put(S.O); };
  Section(1, [&](Writer& S) { S.U32(uint32_t(Types.size())); for (auto& X : Types) S.Put(X); });
  Section(2, [&](Writer& S) {
    S.U32(uint32_t(F.size() + T.size() + Me.size() + G.size()));
    for (auto& X : F) { S.Name(X.Mod); S.Name(X.Field); S.U8(0); S.U32(X.Type); }
    for (auto& X : T) { S.Name(X.Mod); S.Name(X.Field); S.U8(1); S.Put(X.Desc); }
    for (auto& X : Me) { S.Name(X.Mod); S.Name(X.Field); S.U8(2); S.Put(X.Desc); }
    for (auto& X : G) { S.Name(X.Mod); S.Name(X.Field); S.U8(3); S.Put(X.Desc); }
  });
  Section(3, [&](Writer& S) { S.U32(uint32_t(Defs.size())); for (auto& D : Defs) S.U32(D.Type); });
  if (Slots) {
    Section(7, [&](Writer& S) { S.U32(1); S.Name("place"); S.U8(0); S.U32(uint32_t(F.size() + Defs.size() - 1)); });
    Section(9, [&](Writer& S) { S.U32(1); S.U8(1); S.U8(0); S.U32(uint32_t(Names.size())); for (auto& [N, I] : Names) S.U32(I); }); // (passive)
    Section(12, [&](Writer& S) { S.U32(0); });
  } else Section(7, [&](Writer& S) { S.U32(uint32_t(Names.size())); for (auto& [N, I] : Names) { S.Name(N); S.U8(0); S.U32(I); } });
  Section(10, [&](Writer& S) { S.U32(uint32_t(Defs.size())); for (auto& D : Defs) { S.U32(uint32_t(D.Body.size())); S.Put(D.Body); } });
  return std::move(W.O);
}
std::vector<uint8_t> LinkUnits(const std::vector<Bytes>& Units, std::string& Err) { return Link(Units, nullptr, Err); }
std::vector<uint8_t> LinkPack(const std::vector<Bytes>& Units, const std::vector<std::vector<uint32_t>>& Slots, std::string& Err) { return Link(Units, &Slots, Err); }
} // namespace fexwasm
