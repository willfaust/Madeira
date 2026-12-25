// See translator.h. The configuration mirrors tools/fexrun.cpp, so a page
// running these modules sees the same layout as fexrun's dumps.
#include "translator.h"

#include "backend.h"
#include "fexhost.h"
#include "unitlink.h"

#include <FEXCore/Core/CoreState.h>
#include <FEXCore/Core/X86Enums.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <list>
#include <map>
#include <memory>
#include <mutex>
#include <span>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include <fcntl.h>
#include <pthread.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xxhash.h>

using FEXCore::Core::CPUState;

namespace {
constexpr uint32_t MEM_PAGES = 4096; // 256 MB of wasm memory
constexpr uint32_t CTX = 0x100;
constexpr uint32_t STACK_TOP = 0x0F00'0000;
constexpr uint32_t HALT = 0x0020'0000; // guest return address that stops the dispatcher
constexpr uint32_t CPUID_ADDR = 0x9000;
constexpr uint32_t MODE32 = 4; // (a unit mode's bit: 32-bit code)
constexpr uint32_t CASLOCK_ADDR = 0xFC00; // (BackendConfig::CasLockAddr: 1 KB, the last below LOW_RESERVED, js/linux/kernel.js; after the CPUID table: checked below)

double NowMs() {
  return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

#ifndef FEXWASM_BUILD_ID
#define FEXWASM_BUILD_ID "dev"
#endif

// Shared by every translator in the process (one per guest process):
// table slots by RIP, so that any process can run any unit's call inline
// caches, and translated units by the code they came from. A unit is found
// again when its entry RIP and the code ranges FEX read for it (same place,
// same bytes) match, in any process and, through CacheDir, in a later run.
// (CACHE_FORMAT 2: the build id leaves this file and unitlink out, so that an edit
// here keeps the phone's cache. Raise it when a unit's bytes, its key or the records change here)
struct CachedUnit {
  uint64_t RIP = 0, Insts = 0;
  std::vector<fexwasm::FexHost::CodeDep> Deps;
  std::vector<std::pair<uint8_t, uint64_t>> Learned; // BackendConfig::Learned
  std::vector<uint8_t> Module;
  // Where the code it came from was mapped (the mapping holding RIP): the
  // same code mapped elsewhere runs the same module, displaced (e.d), with
  // its call inline caches' targets displaced too (CompileResult::ICTargets).
  uint64_t HomeBase = 0;
  bool Relocatable = false;
  std::vector<std::pair<uint64_t, bool>> ICTargets;
};
std::unordered_map<uint32_t, uint32_t> Slots;
uint32_t NextSlot = 1;
std::unordered_multimap<uint64_t, std::shared_ptr<CachedUnit>> UnitCache;
std::unordered_set<uint64_t> LoadedKeys; // keys whose disk records have been read

// The units on disk, one pair of files for all of them: units.dat, the
// records one after another, and units.idx, an entry a record (its key, where
// it is, how long, a checksum), read whole at the start. A file a unit cost
// ~0.3 ms to open or make, as much as translating it: a big game's load spent
// 108 of its first 270 s waiting for the translator.
// Records are collected and written 256 KB at a time: what a kill loses is
// translated again. A torn or stale entry fails its checksum and is skipped.
struct UnitPack {
  struct Entry { uint64_t Key, Offset; uint32_t Size, Check; };
  std::string Dir;
  int Data = -1, Index = -1;
  bool Writable = false; // (one process writes: another, with the files open already, only reads)
  bool Kept = false; // (what's added goes to Entries as well)
  uint64_t End = 0; // (units.dat's length, what's collected included)
  std::unordered_multimap<uint64_t, Entry> Entries;
  std::string PendingData;
  std::vector<Entry> PendingIndex;

  static uint32_t Check(const char* P, size_t N) { return uint32_t(XXH3_64bits(P, N)); }
  void Open(const std::string& D, const char* Name = "units") {
    if (Dir == D) return; // (every translator of the process shares it)
    Flush();
    if (Data >= 0) close(Data);
    if (Index >= 0) close(Index);
    Dir = D;
    Entries.clear();
    Data = open((D + "/" + Name + ".dat").c_str(), O_RDWR | O_CREAT, 0644);
    Index = open((D + "/" + Name + ".idx").c_str(), O_RDWR | O_CREAT, 0644);
    if (Data < 0 || Index < 0) return;
    Writable = flock(Data, LOCK_EX | LOCK_NB) == 0;
    struct stat SD {}, SI {};
    fstat(Data, &SD);
    fstat(Index, &SI);
    End = uint64_t(SD.st_size);
    std::vector<Entry> All(size_t(SI.st_size) / sizeof(Entry));
    size_t Got = 0;
    for (char* P = reinterpret_cast<char*>(All.data()); Got < All.size() * sizeof(Entry);) {
      const ssize_t R = pread(Index, P + Got, All.size() * sizeof(Entry) - Got, off_t(Got));
      if (R <= 0) break;
      Got += size_t(R);
    }
    All.resize(Got / sizeof(Entry));
    if (Writable && off_t(All.size() * sizeof(Entry)) != SI.st_size) ftruncate(Index, off_t(All.size() * sizeof(Entry))); // (a torn last entry)
    Entries.reserve(All.size() * 2);
    for (const auto& E : All) {
      if (E.Offset + E.Size <= End) Entries.emplace(E.Key, E);
    }
  }
  // a key's records, one after another (Deserialize's input)
  std::string Read(uint64_t Key) {
    std::string Out;
    auto [B, E] = Entries.equal_range(Key);
    for (auto It = B; It != E; ++It) {
      if (It->second.Offset + It->second.Size > End - PendingData.size()) { Flush(); break; } // (still to be written)
    }
    for (auto It = B; It != E; ++It) {
      const auto& R = It->second;
      const size_t At = Out.size();
      Out.resize(At + R.Size);
      if (pread(Data, Out.data() + At, R.Size, off_t(R.Offset)) != ssize_t(R.Size) || Check(Out.data() + At, R.Size) != R.Check) Out.resize(At);
    }
    return Out;
  }
  void Add(uint64_t Key, const std::string& Rec) {
    if (!Writable) return;
    const Entry E {Key, End, uint32_t(Rec.size()), Check(Rec.data(), Rec.size())};
    PendingIndex.push_back(E);
    if (Kept) Entries.emplace(Key, E); // (to be read back this session)
    PendingData += Rec;
    End += Rec.size();
    if (PendingData.size() >= 256 << 10) Flush();
  }
  // (the records before their entries: an entry never points at nothing)
  void Flush() {
    if (PendingData.empty() || !Writable) return;
    const bool Ok = pwrite(Data, PendingData.data(), PendingData.size(), off_t(End - PendingData.size())) == ssize_t(PendingData.size());
    const size_t N = PendingIndex.size() * sizeof(Entry);
    if (Ok) {
      lseek(Index, 0, SEEK_END);
      if (write(Index, PendingIndex.data(), N) != ssize_t(N)) fprintf(stderr, "fexwasm: the unit index could not be written\n");
    }
    PendingData.clear();
    PendingIndex.clear();
  }
};
UnitPack Pack;

// The units in memory, the latest first: past MOST bytes, those nobody asked
// for in the longest time go, if the disk has them, and are read again when
// they're wanted (~20 us). All of them stayed: a big game's start and a level
// had 130,000 here, 700 MB, and a phone's app is allowed 3 to 8 GB.
struct RecentUnits {
  static constexpr size_t MOST = 48 << 20;
  std::list<std::pair<uint64_t, size_t>> Order;
  std::unordered_map<uint64_t, std::list<std::pair<uint64_t, size_t>>::iterator> At;
  size_t Bytes = 0;
  void Use(uint64_t Key) {
    if (auto It = At.find(Key); It != At.end()) {
      Order.splice(Order.begin(), Order, It->second);
      return;
    }
    if (!Pack.Entries.contains(Key)) return; // (only here: it stays)
    size_t N = 0;
    auto [B, E] = UnitCache.equal_range(Key);
    for (auto I = B; I != E; ++I) N += I->second->Module.size() + 512;
    Order.emplace_front(Key, N);
    At.emplace(Key, Order.begin());
    Bytes += N;
    while (Bytes > MOST && Order.size() > 1) {
      const auto [Old, Size] = Order.back();
      Order.pop_back();
      At.erase(Old);
      Bytes -= Size;
      UnitCache.erase(Old);
      LoadedKeys.erase(Old);
    }
  }
};
RecentUnits Recent;

uint32_t SlotFor(uint32_t Rip) {
  auto [It, New] = Slots.emplace(Rip, NextSlot);
  if (New) {
    NextSlot++;
  }
  return It->second;
}

// Disk records: u64 rip, u64 insts, u32 deps, deps x (u64 base, size, hash),
// u32 learned, learned x (u8 kind, u64 value), u32 module size, module,
// u64 home base, u8 relocatable, u32 inline caches, x (u64 target, u8 relative).
template<typename V>
void Put(std::string& Out, V X) {
  Out.append(reinterpret_cast<const char*>(&X), sizeof(X));
}
std::string Serialize(const CachedUnit& U, bool WithModule = true) {
  std::string Out;
  Put(Out, U.RIP);
  Put(Out, U.Insts);
  Put(Out, uint32_t(U.Deps.size()));
  for (const auto& D : U.Deps) {
    Put(Out, D.Base);
    Put(Out, D.Size);
    Put(Out, D.Hash);
  }
  Put(Out, uint32_t(U.Learned.size()));
  for (const auto& [K, V] : U.Learned) {
    Put(Out, K);
    Put(Out, V);
  }
  Put(Out, uint32_t(WithModule ? U.Module.size() : 0));
  if (WithModule) Out.append(reinterpret_cast<const char*>(U.Module.data()), U.Module.size());
  Put(Out, U.HomeBase);
  Put(Out, uint8_t(U.Relocatable));
  Put(Out, uint32_t(U.ICTargets.size()));
  for (const auto& [Target, Rel] : U.ICTargets) {
    Put(Out, Target);
    Put(Out, uint8_t(Rel));
  }
  return Out;
}
std::vector<std::shared_ptr<CachedUnit>> Deserialize(const std::string& In) {
  std::vector<std::shared_ptr<CachedUnit>> Out;
  size_t P = 0;
  bool Ok = true;
  auto Get = [&](auto& X) {
    if (P + sizeof(X) > In.size()) {
      Ok = false;
      return;
    }
    memcpy(&X, In.data() + P, sizeof(X));
    P += sizeof(X);
  };
  while (Ok && P < In.size()) {
    auto U = std::make_shared<CachedUnit>();
    uint32_t N = 0;
    Get(U->RIP);
    Get(U->Insts);
    Get(N);
    for (uint32_t I = 0; Ok && I < N; I++) {
      fexwasm::FexHost::CodeDep D {};
      Get(D.Base);
      Get(D.Size);
      Get(D.Hash);
      U->Deps.push_back(D);
    }
    Get(N);
    for (uint32_t I = 0; Ok && I < N; I++) {
      uint8_t K = 0;
      uint64_t V = 0;
      Get(K);
      Get(V);
      U->Learned.push_back({K, V});
    }
    Get(N);
    if (!Ok || P + N > In.size()) {
      break;
    }
    U->Module.assign(In.data() + P, In.data() + P + N);
    P += N;
    uint8_t Relocatable = 0;
    Get(U->HomeBase);
    Get(Relocatable);
    U->Relocatable = Relocatable;
    Get(N);
    for (uint32_t I = 0; Ok && I < N; I++) {
      uint64_t Target = 0;
      uint8_t Rel = 0;
      Get(Target);
      Get(Rel);
      U->ICTargets.push_back({Target, Rel != 0});
    }
    if (!Ok) {
      break;
    }
    Out.push_back(std::move(U));
  }
  return Out;
}

// Packs: units of one file's code that a thread keeps running, linked into one
// module. A module costs JSC some 20 KB beside its code, and
// every worker that compiles it pays that again, so a big game's code had to
// be dropped and fetched all the time to fit a web view's 2 GB. A pack of 128
// is compiled once, by the page, and its module shared by all workers: ~1 KB
// for each of its units a thread runs, and what was compiled for one thread
// runs in all.
// Threads say what they keep running (fexwasm_pack_kept); such a unit, and one
// that is asked for a third time, goes to its file's `Loose` list. (What ran
// once, most of what a game's start and loads run, stays out: with all of it
// in, a thread used 3 units of 128, and the web view ran out of memory.) A full list is linked on a thread of its
// own, written to packs.dat, and from then on whoever asks for one of its
// units gets them all, in later sessions too.
struct CodePack {
  uint64_t Id = 0;
  std::vector<uint64_t> Keys;
  std::vector<uint32_t> Sizes; // (of each unit's own module)
  std::vector<std::shared_ptr<CachedUnit>> Units; // (without their modules)
  std::vector<uint8_t> Module; // (empty: it's on disk)
  // What its units' call inline caches call, each once (p.s<i>), and which of
  // them each unit's caches are
  std::vector<std::pair<uint64_t, bool>> Targets;
  std::vector<std::vector<uint32_t>> Slots;
  void FindTargets() {
    std::map<std::pair<uint64_t, bool>, uint32_t> At;
    for (const auto& U : Units) {
      auto& S = Slots.emplace_back();
      for (const auto& T : U->ICTargets) {
        auto [It, New] = At.emplace(T, uint32_t(Targets.size()));
        if (New) Targets.push_back(T);
        S.push_back(It->second);
      }
    }
  }
};
struct PackStore {
  // (a list that stops growing, a small library's, makes a smaller pack: at
  // least FEW units after IDLE ms, and what a session left, the next one)
  static constexpr size_t UNITS = 128, BYTES = 1 << 20, FEW = 24, ASKED = 3;
  static constexpr double IDLE = 20000;
  // (what's left of packs hardly used any more, fexwasm_pack_kept's Again: however little, a small pack beats a big one nearly empty)
  static constexpr size_t FEW_AGAIN = 2;
  static constexpr double IDLE_AGAIN = 8000;
  struct LooseUnit { uint64_t Key; std::shared_ptr<CachedUnit> U; };
  struct LooseList { std::vector<LooseUnit> Units; size_t Bytes = 0; double At = 0; bool Again = false; }; // (At: when it last grew)
  UnitPack Files;
  std::vector<std::shared_ptr<CodePack>> Packs;
  std::unordered_map<uint64_t, uint32_t> ById;
  std::unordered_multimap<uint64_t, std::pair<uint32_t, uint32_t>> Of; // a unit's key -> its pack, and which there
  std::unordered_map<uint64_t, LooseList> Loose; // by the mapping's contents and how it's translated
  std::unordered_set<uint64_t> LooseKeys;
  std::unordered_set<uint64_t> Retired; // packs that aren't given any more (fexwasm_pack_retire)
  std::unordered_map<uint64_t, uint32_t> Asked; // how often each was given alone, this session
  uint64_t LooseAt = 0; // (changes since they were written)
  double LookedAt = 0;
  std::string LoosePath;
  // The linking thread's: whole lists in, packs out (Mutex)
  std::mutex Mutex;
  std::condition_variable Wake;
  std::deque<std::vector<LooseUnit>> Todo;
  std::vector<std::shared_ptr<CodePack>> Done;
  bool Running = false;

  void Add(std::shared_ptr<CodePack> P) {
    const uint32_t N = uint32_t(Packs.size());
    if (!ById.emplace(P->Id, N).second) return;
    for (uint32_t K = 0; K < P->Keys.size(); K++) Of.emplace(P->Keys[K], std::make_pair(N, K));
    Packs.push_back(std::move(P));
  }
  // In a pack that's given? (A retired one's units are alone again: refused
  // here for good, a level's code, in packs the menu before it hardly used,
  // was fetched and dropped 800 times a second and never came to be in one.)
  bool Packed(uint64_t Key) const {
    for (auto [I, E] = Of.equal_range(Key); I != E; ++I) if (!Retired.contains(Packs[I->second.first]->Id)) return true;
    return false;
  }
  // A record: u32 how long what comes before the module is, u32 a checksum of
  // that, u32 units, units x (u64 key, u32 module size, u32 record size, record), then the module.
  static std::string Write(const CodePack& P) {
    std::string Meta;
    Put(Meta, uint32_t(P.Keys.size()));
    for (size_t K = 0; K < P.Keys.size(); K++) {
      const std::string R = Serialize(*P.Units[K], false);
      Put(Meta, P.Keys[K]);
      Put(Meta, P.Sizes[K]);
      Put(Meta, uint32_t(R.size()));
      Meta += R;
    }
    std::string Out;
    Put(Out, uint32_t(Meta.size()));
    Put(Out, UnitPack::Check(Meta.data(), Meta.size()));
    Out += Meta;
    Out.append(reinterpret_cast<const char*>(P.Module.data()), P.Module.size());
    return Out;
  }
  std::shared_ptr<CodePack> ReadMeta(const UnitPack::Entry& E) {
    uint32_t Head[2];
    if (E.Size < 12 || pread(Files.Data, Head, 8, off_t(E.Offset)) != 8 || Head[0] > E.Size - 8) return nullptr;
    std::string M(Head[0], 0);
    if (pread(Files.Data, M.data(), M.size(), off_t(E.Offset + 8)) != ssize_t(M.size()) || UnitPack::Check(M.data(), M.size()) != Head[1]) return nullptr;
    auto P = std::make_shared<CodePack>();
    P->Id = E.Key;
    size_t At = 0;
    auto Get = [&](auto& X) {
      if (At + sizeof(X) > M.size()) return false;
      memcpy(&X, M.data() + At, sizeof(X));
      At += sizeof(X);
      return true;
    };
    uint32_t N = 0;
    if (!Get(N)) return nullptr;
    for (uint32_t K = 0; K < N; K++) {
      uint64_t Key = 0;
      uint32_t Size = 0, Rec = 0;
      if (!Get(Key) || !Get(Size) || !Get(Rec) || At + Rec > M.size()) return nullptr;
      auto U = Deserialize(M.substr(At, Rec));
      At += Rec;
      if (U.size() != 1) return nullptr;
      P->Keys.push_back(Key);
      P->Sizes.push_back(Size);
      P->Units.push_back(std::move(U[0]));
    }
    P->FindTargets();
    return P;
  }
  void Open(const std::string& D) {
    if (Files.Dir == D) return;
    Files.Open(D, "packs");
    LoosePath = D + "/packs.loose";
    Retired.clear();
    if (FILE* F = fopen((D + "/packs.retired").c_str(), "rb")) {
      uint64_t Id;
      while (fread(&Id, sizeof(Id), 1, F) == 1) if (!Retired.insert(Id).second) Retired.erase(Id); // (SaveRetired)
      fclose(F);
    }
    std::vector<UnitPack::Entry> All;
    for (const auto& [K, E] : Files.Entries) if (!Retired.contains(K)) All.push_back(E);
    std::sort(All.begin(), All.end(), [](const auto& A, const auto& B) { return A.Offset < B.Offset; });
    // (from the last: one whose units are all in later ones isn't needed)
    std::vector<std::shared_ptr<CodePack>> Read;
    std::unordered_map<uint64_t, std::pair<uint64_t, bool>> Later; // a unit's key -> where its code was mapped, whether it can move
    for (auto E = All.rbegin(); E != All.rend(); ++E) {
      auto P = ReadMeta(*E);
      if (!P) continue;
      bool Needed = false;
      for (size_t K = 0; K < P->Keys.size(); K++) {
        const auto& U = *P->Units[K];
        if (auto It = Later.find(P->Keys[K]); It != Later.end() && (It->second.second || It->second.first == U.HomeBase)) continue;
        Needed = true;
        Later[P->Keys[K]] = {U.HomeBase, U.Relocatable};
      }
      if (Needed) Read.push_back(std::move(P));
    }
    for (auto P = Read.rbegin(); P != Read.rend(); ++P) Add(std::move(*P));
    // (the lists that weren't full when the last session ended)
    if (FILE* F = fopen(LoosePath.c_str(), "rb")) {
      uint64_t E[2];
      while (fread(E, 1, sizeof(E), F) == sizeof(E) && LooseKeys.size() < 1 << 20) {
        for (auto& U : Deserialize(Pack.Read(E[1]))) Keep(E[0], E[1], std::move(U));
      }
      fclose(F);
      for (auto& [G, L] : Loose) if (L.Units.size() >= 4) Close(L);
    }
    LooseAt = 0;
  }
  // (under the caller's lock; what's to be linked goes to the other thread)
  void Keep(uint64_t Group, uint64_t Key, std::shared_ptr<CachedUnit> U, bool Again = false) {
    if (U->Module.empty() || U->Module.size() > BYTES / 4 || (!Again && Packed(Key)) || !LooseKeys.insert(Key).second) return;
    auto& L = Loose[Group ^ U->HomeBase * 0x9E3779B97F4A7C15ull]; // (one displacement for all of a pack)
    L.Bytes += U->Module.size();
    L.Units.push_back({Key, std::move(U)});
    LooseAt++;
    L.At = NowMs();
    L.Again |= Again;
    if (L.Units.size() >= UNITS || L.Bytes >= BYTES) Close(L);
  }
  void Close(LooseList& L) {
    {
      std::lock_guard Lk {Mutex};
      Todo.push_back(std::move(L.Units));
      if (!Running) {
        Running = true;
        std::thread([this] { Work(); }).detach();
      }
    }
    Wake.notify_one();
    L = {};
  }
  void Work() {
#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
#endif
    for (;;) {
      std::vector<LooseUnit> L;
      {
        std::unique_lock Lk {Mutex};
        Wake.wait(Lk, [&] { return !Todo.empty(); });
        L = std::move(Todo.front());
        Todo.pop_front();
      }
      std::vector<std::span<const uint8_t>> Mods;
      auto P = std::make_shared<CodePack>();
      for (const auto& X : L) {
        Mods.push_back(X.U->Module);
        P->Keys.push_back(X.Key);
        P->Sizes.push_back(uint32_t(X.U->Module.size()));
        P->Units.push_back(X.U);
      }
      P->FindTargets();
      std::string Err;
      P->Module = fexwasm::LinkPack(Mods, P->Slots, Err);
      if (P->Module.empty()) {
        fprintf(stderr, "fexwasm: a pack of %zu units doesn't link: %s\n", L.size(), Err.c_str());
        continue;
      }
      P->Id = XXH3_64bits(P->Module.data(), P->Module.size());
      std::lock_guard Lk {Mutex};
      Done.push_back(std::move(P));
    }
  }
  // What was linked meanwhile (under the caller's lock).
  void Collect() {
    std::vector<std::shared_ptr<CodePack>> New;
    {
      std::lock_guard Lk {Mutex};
      New.swap(Done);
    }
    std::vector<uint64_t> Back;
    for (auto& P : New) {
      if (Retired.erase(P->Id)) Back.push_back(P->Id); // (the very same units again)
      if (ById.contains(P->Id)) {
        for (const uint64_t K : P->Keys) LooseKeys.erase(K);
        continue;
      }
      if (Files.Writable) {
        const std::string Rec = Write(*P);
        const UnitPack::Entry E {P->Id, Files.End, uint32_t(Rec.size()), UnitPack::Check(Rec.data(), Rec.size())};
        Files.Add(P->Id, Rec);
        Files.Flush();
        Files.Entries.emplace(P->Id, E); // (read back when it's asked for)
        P->Module = {};
      }
      for (const uint64_t K : P->Keys) LooseKeys.erase(K);
      Add(std::move(P));
    }
    SaveRetired(Back);
    if (const double T = NowMs(); T - LookedAt > 5000) {
      LookedAt = T;
      for (auto& [G, L] : Loose) if (L.Units.size() >= (L.Again ? FEW_AGAIN : FEW) && T - L.At > (L.Again ? IDLE_AGAIN : IDLE)) Close(L);
    }
    if (LooseAt >= 256 || (LooseAt && !New.empty())) SaveLoose();
  }
  // Retired packs stay so in later sessions, which would start with 200 MB of
  // them again. In the file a second time: not retired any more.
  void SaveRetired(const std::vector<uint64_t>& Ids) {
    if (Ids.empty() || !Files.Writable) return;
    if (FILE* F = fopen((Files.Dir + "/packs.retired").c_str(), "ab")) {
      fwrite(Ids.data(), sizeof(uint64_t), Ids.size(), F);
      fclose(F);
    }
  }
  void SaveLoose() {
    LooseAt = 0;
    if (!Files.Writable) return;
    std::string Out;
    for (const auto& [G, L] : Loose) for (const auto& X : L.Units) { Put(Out, G ^ X.U->HomeBase * 0x9E3779B97F4A7C15ull); Put(Out, X.Key); }
    const std::string Tmp = LoosePath + ".new";
    if (FILE* F = fopen(Tmp.c_str(), "wb")) {
      const bool Ok = fwrite(Out.data(), 1, Out.size(), F) == Out.size();
      if (fclose(F) == 0 && Ok) rename(Tmp.c_str(), LoosePath.c_str());
    }
  }
  // A pack's module, from memory (made this session) or from disk.
  bool Module(uint64_t Id, std::vector<uint8_t>& Out) {
    auto It = ById.find(Id);
    if (It == ById.end()) return false;
    const auto& P = *Packs[It->second];
    if (!P.Module.empty()) { Out = P.Module; return true; }
    // (the same units can have been linked in two sessions: the same pack twice)
    std::string R = Files.Read(Id);
    if (auto E = Files.Entries.find(Id); E != Files.Entries.end() && R.size() > E->second.Size) R.resize(E->second.Size);
    uint32_t Meta = 0;
    if (R.size() < 8) return false;
    memcpy(&Meta, R.data(), 4);
    if (8 + size_t(Meta) >= R.size()) return false;
    Out.assign(R.begin() + 8 + Meta, R.end());
    return true;
  }
};
PackStore Packs;
} // namespace

struct fexwasm_translator {
  std::unique_ptr<fexwasm::FexHost> Host;
  fexwasm::BackendConfig Cfg;
  uint64_t Window = 0;
  uint32_t ImageLow = 0;
  bool Linux = false;
  uint32_t ThreadBase = 0;
  // The host whose units are being made: Host, or its 32-bit one (ModeScope)
  fexwasm::FexHost* Cur = nullptr;
  std::string Abi = "sysv";
  // The defaults (options abi=, localflags=), and what the code being
  // translated keeps (its mapping's ABI: fexwasm_map_code_abi): set per unit.
  fexwasm::BackendConfig::GuestABI BaseAbi = fexwasm::BackendConfig::GuestABI::SysV;
  bool BaseLocalFlags = false;
  uint8_t CurAbi = 0;
  bool X87ReducedPrecision = false;
  bool RegionAbiOnly = false;
  // x86 memory ordering (BackendConfig::TSOMode): BaseTSO for code, SelTSO
  // for mappings with ABI bit 2 (js/linux/kernel.js abiFor: tsoMods)
  uint32_t BaseTSO = 0, SelTSO = 0;
  void UseAbi(uint8_t A) {
    CurAbi = A;
    // (32-bit code: compilers make up calling conventions as they like, so
    // every register is live; the flags still aren't)
    Cfg.ABI = Cfg.Mode32 ? fexwasm::BackendConfig::GuestABI::None : A & 1 ? fexwasm::BackendConfig::GuestABI::Win64 : BaseAbi;
    Cfg.ABILocalFlags = (A & 1) || BaseLocalFlags;
    Cfg.TSOMode = A & 2 ? SelTSO : BaseTSO;
    Host->SetLocalFlags(Cfg.ABILocalFlags);
  }
  // A unit mode's (translator.h fexwasm_unit_mode) settings, for as long as
  // this lives: MODE32 the code's, the rest how paged memory is accessed
  // (BackendConfig::PagedUnit).
  struct ModeScope {
    fexwasm_translator* T;
    const bool Paged;
    ModeScope(fexwasm_translator* Tr, uint32_t Mode)
      : T(Tr)
      , Paged(Tr->Cfg.Paged) {
      auto& C = T->Cfg;
      C.Mode32 = Mode & MODE32;
      C.Paged = Paged && !C.Mode32;
      if (C.Paged) {
        C.PagedUnit = Mode == 1 || Mode == 3;
        C.PagedCareful = Mode == 3;
        C.PagedSlow = Mode == 2;
      }
      T->Cur = C.Mode32 ? T->Host->Host32() : T->Host.get();
    }
    ~ModeScope() {
      auto& C = T->Cfg;
      C.PagedUnit = C.PagedSlow = C.PagedCareful = C.Mode32 = false;
      C.Paged = Paged;
      T->Cur = T->Host.get();
    }
  };
  std::unordered_set<uint64_t> ReturnAddrs, ExitReturnAddrs, CallTargetSet;
  // The unit fexwasm_unit_mode gave last, its key, and its mapping's contents
  // (with how it's translated): what fexwasm_pack puts it in a pack by
  std::shared_ptr<CachedUnit> LastUnit;
  uint64_t LastKey = 0, LastGroup = 0;
  // The unit cache: what makes this translator's output different from
  // another's (options, build), and where entries persist (cache=<dir>).
  uint64_t Fingerprint = 0;
  std::string CacheDir;
  // The page's latest profile (from region requests).
  std::unordered_map<uint32_t, std::vector<uint32_t>> Successors, CallTargets;
  std::vector<uint8_t> CPUID, Dispatcher, Out, BundleOut, PackOut;
  bool OnlyCached = false; // (fexwasm_unit_mode: size 0 rather than translate)
  std::string Json;
  struct {
    uint64_t Units = 0, Regions = 0, Failed = 0, GuestInsts = 0, UnitBytes = 0, RegionBytes = 0, CodeBytes = 0, CacheHits = 0, DiskHits = 0, Relocated = 0, PacksGiven = 0, PackUnits = 0;
    double FexMs = 0, UnitMs = 0, RegionMs = 0, DiskMs = 0;
    // (by unit mode: 0 flat, 1 paged, 2 paged slow; units given out, cache hits included)
    uint64_t ModeUnits[3] = {}, ModeInsts[3] = {}, ModeBytes[3] = {};
  } Stats;

  fexwasm_bytes Give(const std::vector<uint8_t>& V) { return {V.data(), V.size()}; }
};

extern "C" {

fexwasm_translator* fexwasm_create(const uint8_t* Image, size_t Size, uint64_t Base, const char* Options) {
  auto T = std::make_unique<fexwasm_translator>();
  std::map<std::string, std::string> Opt;
  {
    std::istringstream In(Options ? Options : "");
    std::string KV;
    while (In >> KV) {
      const auto Eq = KV.find('=');
      Opt[KV.substr(0, Eq)] = Eq == std::string::npos ? "1" : KV.substr(Eq + 1);
    }
  }
  auto Get = [&](const char* K, const char* Def) { return Opt.count(K) ? Opt[K] : std::string(Def); };
  auto& Cfg = T->Cfg;
  T->Linux = Get("linux", "0") == "1";
  if (T->Linux) {
    Opt.emplace("tb", "0");
    Opt.emplace("shared", "1");
    // Wine mixes SysV (unix side), Win64 (PE side) and hand-written calling
    // conventions (the syscall thunks pass the first argument in R10), so no
    // ABI can say which registers are dead at a call or return.
    Opt.emplace("abi", "none");
    // x87 on doubles (FEX's reduced precision): x86-64 code uses x87 only for
    // long double (musl's printf and strtold), and the backend has no 80-bit
    // arithmetic yet.
    Opt.emplace("x87", "64");
    // Guest calls nest as wasm calls; region functions have big frames, and a
    // worker's stack (set by the engine) doesn't take 256 of them.
    Opt.emplace("depth", "64");
  }
  T->Abi = Get("abi", "sysv");
  Cfg.ABI = T->Abi == "win64" ? fexwasm::BackendConfig::GuestABI::Win64
            : T->Abi == "none" ? fexwasm::BackendConfig::GuestABI::None : fexwasm::BackendConfig::GuestABI::SysV;
  Cfg.TSOMode = uint32_t(std::stoul(Get("tso", "0")));
  // (tsosel=N: mode N for the code of the files the kernel marks (ABI bit 2),
  // the base mode for the rest. FEX then makes TSO IR for all of it (a
  // mode-0 unit emits its TSO accesses plain: the same speed, measured))
  T->BaseTSO = Cfg.TSOMode;
  T->SelTSO = uint32_t(std::stoul(Get("tsosel", "0")));
  Cfg.ThreadBaseGlobal = Opt.count("tb") != 0;
  T->ThreadBase = Cfg.ThreadBaseGlobal ? uint32_t(std::stoul(Opt["tb"], nullptr, 16)) : 0;
  Cfg.SharedMemory = Get("shared", "0") == "1";
  Cfg.HotThreshold = uint32_t(std::stoul(Get("hot", "100")));
  // (Linux threads run async: misses wait for their unit where they are; missjspi=0: they unwind)
  Cfg.MissAddr = T->Linux && Get("missjspi", "1") != "0" ? 0x5C : 0;
  Cfg.ShadowBase = T->Linux && Get("shadow", "1") != "0" ? 0x1C'0000 : 0; // (in the thread's Sys area, 2 MB)
  Cfg.DispatchShiftAddr = T->Linux && Get("smallhash", "1") != "0" ? 0x1C'3F00 : 0; // (in the page the shadow stack's count is in)
  Cfg.PagedTableAddr = T->Linux && Get("ptable", "0") == "1" ? 0x1C'3F08 : 0;
  Cfg.ProfAddr = Get("profrip", "0") == "1" ? 0x1C'2000 : 0; // (profiling: see BackendConfig::ProfAddr)
  Cfg.MaxCallDepth = uint32_t(std::stoul(Get("depth", "256")));
  Cfg.TrackRIP = Get("trackrip", "0") == "1";

  // localflags: flags dead across calls and returns, as the ABI has them; off
  // by default, since code written by hand needn't be (UPX's decompressor, in
  // packed DLLs, returns a bit in CF). (multiblock=0, xflags=0, localflags=1:
  // for finding a miscompile, or measuring)
  T->Host = std::make_unique<fexwasm::FexHost>(fexwasm::FexHost::Options {.TSO = Cfg.TSOMode != 0 || T->SelTSO != 0,
                                                                          .Multiblock = Get("multiblock", "1") != "0",
                                                                          .X87ReducedPrecision = Get("x87", "80") == "64",
                                                                          .ABILocalFlags = Get("localflags", "0") != "0",
                                                                          .PreciseState = T->Linux && Get("paged", "0") != "0" && Get("precise", "1") != "0", // (precise=0: measuring only)
                                                                          .CrossUnitFlags = Get("xflags", "1") != "0",
                                                                          .MixedModes = T->Linux});
  auto* FH = T->Host.get();
  T->Cur = FH;
  T->X87ReducedPrecision = Get("x87", "80") == "64";
  if (Image && !FH->MapGuest(Base, Image, Size)) {
    return nullptr;
  }
  T->Window = T->Linux ? 0 : Base & ~0xFFFF'FFFFull;
  T->ImageLow = uint32_t(Base);

  Cfg.CtxAddr = CTX;
  Cfg.NZCVAddr = CTX + offsetof(CPUState, flags) + FEXCore::X86State::RFLAG_NZCV_LOC;
  Cfg.MemPages = T->Linux ? 1 : MEM_PAGES;
  Cfg.MemMaxPages = T->Linux ? 65536 : 0;
  Cfg.SyscallFullState = T->Linux;
  Cfg.SyscallWait = T->Linux && Get("syswait", "1") != "0";
  Cfg.Paged = T->Linux && Get("paged", "0") != "0";
  Cfg.NullTrap = Get("null32", "0") != "0";
  Cfg.PagedCountAddr = Cfg.Paged && Get("pagedcount", "0") == "1" ? 0x1C'3000 : 0;
  Cfg.PagedTLBCall = Get("tlbcall", "1") != "0";
  Cfg.PagedInline = Get("pinline", "1") != "0";
  Cfg.PagedMemo = uint32_t(std::stoul(Get("pmemo", "6")));
  Cfg.PagedFill = Get("pfill", "1") != "0";
  // (direct=1: the process's page table instead of TLBs; 4 MB just under where the kernel's mmaps start: pager.js)
  Cfg.DirectTable = Cfg.Paged && T->Linux && Get("direct", "0") == "1" ? 0x0FC0'0000 : 0;
  Cfg.DirectFill = Get("dfill", "0") == "1";
  Cfg.PageGroups = Get("pgroups", "1") != "0";
  Cfg.SlotCheck = Get("slotcheck", "0") != "0";
  Cfg.GroupsAcross = Get("gacross", "1") != "0";
  Cfg.GroupExit = Get("gexit", "1") != "0";
  Cfg.ExitInPlace = Get("pexit", "1") != "0";
  Cfg.OneExit = Get("oneexit", "1") != "0";
  Cfg.FlatAcross = Get("flatacross", "0") != "0";
  Cfg.DirectBit = Get("dbit", "1") != "0";
  Cfg.DirectHigh = Get("dhigh", "0") != "0";
  // (tlbbits=N: 1 << N sets of 2 ways; past 10 (16 KB) the TLB moves to Sys 0x1D0000, which has 192 KB free)
  Cfg.TLBBits = std::min(13, std::max(6, atoi(Get("tlbbits", "10").c_str())));
  if (Cfg.TLBBits > 10) Cfg.TLBAddr = 0x1D'0000;
  Cfg.FlagSpillAddr = 0x40;
  Cfg.NamedConstants = FH->NamedConstants();
  Cfg.IndexedConstantPointers = FH->IndexedConstantPointers();
  Cfg.ABILocalFlags = Get("localflags", "0") != "0";
  T->BaseAbi = Cfg.ABI;
  T->RegionAbiOnly = Get("regionabi", T->Linux ? "1" : "0") != "0";
  T->BaseLocalFlags = Cfg.ABILocalFlags;
  Cfg.SlotTagBase = 0x14'0000;
  Cfg.SlotTagCount = 0x1'0000;
  Cfg.Relocs = T->Linux; // (processes share translations of the libraries they map at different addresses)
  Cfg.UnitCounterBase = 0x18'0000;
  Cfg.UnitCounterBits = 14;
  Cfg.CPUIDAddr = CPUID_ADDR;
  Cfg.CasLockAddr = CASLOCK_ADDR;
  T->CPUID = FH->CPUIDTable(&Cfg.CPUIDCount);
  if (CPUID_ADDR + T->CPUID.size() > CASLOCK_ADDR) { // (the locks would start out taken: every cmpxchg16b spins)
    fprintf(stderr, "fexwasm: the CPUID table (%zu bytes at %#x) runs into the cmpxchg16b locks at %#x\n", T->CPUID.size(), CPUID_ADDR, CASLOCK_ADDR);
    abort();
  }
  Cfg.XCR0 = FH->XCR0();
  Cfg.ReturnAddrs = &T->ReturnAddrs;
  Cfg.ExitReturnAddrs = &T->ExitReturnAddrs;
  Cfg.CallTargetSet = &T->CallTargetSet;
  // (a callee translated another way isn't inlined: its IR, and the calls
  // and returns in it, keep its own mapping's ABI)
  Cfg.FetchIR = [T = T.get()](uint64_t RIP) -> const FEXCore::IR::IRListView* {
    const auto* H = T->Cur->MappingAt(RIP);
    if (H && H->Abi != T->CurAbi) return nullptr;
    return T->Cur->GenerateIR(RIP);
  };
  Cfg.FlagsDeadAt = [T = T.get()](uint64_t RIP) { return T->Cur->FlagsDeadAtEntry(RIP); };
  auto* TP = T.get();
  const uint64_t Window = T->Window;
  {
    std::string F = std::string(FEXWASM_BUILD_ID) + "|";
    for (const auto& [K, V] : Opt) {
      if (K != "cache") {
        F += K + "=" + V + ";";
      }
    }
    T->Fingerprint = XXH3_64bits(F.data(), F.size());
    // (a directory per build: the app deletes other builds' (fexwasm_build_id),
    // which otherwise filled the phone's disk)
    T->CacheDir = Get("cache", "");
    if (!T->CacheDir.empty()) {
      T->CacheDir += std::string("/") + FEXWASM_BUILD_ID;
      mkdir(T->CacheDir.c_str(), 0755);
      Pack.Kept = true;
      Pack.Open(T->CacheDir);
      Packs.Open(T->CacheDir);
    }
  }
  if (Cfg.HotThreshold) {
    Cfg.TableSlot = [](uint64_t RIP) -> uint32_t {
      auto It = Slots.find(uint32_t(RIP));
      return It == Slots.end() ? 0 : It->second;
    };
    Cfg.Successors = [TP, Window](uint64_t RIP) {
      std::vector<uint64_t> V;
      if (auto It = TP->Successors.find(uint32_t(RIP)); It != TP->Successors.end()) {
        for (uint32_t S : It->second) {
          V.push_back(Window | S);
        }
      }
      return V;
    };
    Cfg.CallTargets = [TP, Window](uint64_t RetAddr) {
      std::vector<uint64_t> V;
      if (auto It = TP->CallTargets.find(uint32_t(RetAddr)); It != TP->CallTargets.end()) {
        for (uint32_t S : It->second) {
          V.push_back(Window | S);
        }
      }
      return V;
    };
  }
  T->Dispatcher = fexwasm::BuildDispatcher(Cfg, T->CPUID);
  return T.release();
}

void fexwasm_destroy(fexwasm_translator* T) {
  if (!T->CacheDir.empty()) { // (a process, or the session, is over)
    Packs.Collect();
    if (Packs.LooseAt) Packs.SaveLoose();
  }
  delete T;
}

void fexwasm_map_code(fexwasm_translator* T, uint64_t Addr, const uint8_t* Bytes, size_t Size) {
  fexwasm_map_code_abi(T, Addr, Bytes, Size, 0);
}

void fexwasm_map_code_abi(fexwasm_translator* T, uint64_t Addr, const uint8_t* Bytes, size_t Size, uint32_t Abi) {
  if (const auto* Home = T->Host->MappingAt(Addr); Home && Home->Size > Size && Home->Abi == uint8_t(Abi) && Addr + Size <= Home->Base + Home->Size) {
    fexwasm_patch_code(T, Addr, Bytes, Size); // (part of a mapping, sent again since it changed)
    return;
  }
  fexwasm_unmap_code(T, Addr, Size);
  T->Host->MapGuest(Addr, Bytes, Size, uint8_t(Abi));
  T->Stats.CodeBytes += Size;
}

void fexwasm_unmap_code(fexwasm_translator* T, uint64_t Addr, uint64_t Size) {
  T->Host->UnmapGuest(Addr, Size);
  // What the backend learned about code there no longer holds.
  for (auto* Set : {&T->ReturnAddrs, &T->ExitReturnAddrs, &T->CallTargetSet}) {
    for (auto It = Set->begin(); It != Set->end();) {
      It = *It >= Addr && *It - Addr < Size ? Set->erase(It) : std::next(It);
    }
  }
  T->Stats.CodeBytes -= std::min<uint64_t>(T->Stats.CodeBytes, Size);
}

void fexwasm_patch_code(fexwasm_translator* T, uint64_t Addr, const uint8_t* Bytes, size_t Size) {
  T->Host->PatchGuest(Addr, Bytes, Size);
  // what the backend learned about code there no longer holds
  for (auto* Set : {&T->ReturnAddrs, &T->ExitReturnAddrs, &T->CallTargetSet}) {
    for (auto It = Set->begin(); It != Set->end();) {
      It = *It >= Addr && *It - Addr < Size ? Set->erase(It) : std::next(It);
    }
  }
}

const char* fexwasm_config_json(fexwasm_translator* T) {
  const auto& Cfg = T->Cfg;
  char B[4096];
  snprintf(B, sizeof(B),
           "{\"memPages\":%u,\"ctx\":%u,\"stateSize\":%zu,\"imageLow\":%u,\"stackTop\":%u,\"halt\":%u,\"windowHi\":%u,"
           "\"gregsOff\":%zu,\"dispatchBase\":%u,\"dispatchBits\":%u,\"hotAddr\":%u,\"hotThreshold\":%u,\"slotTagBase\":%u,"
           "\"slotTagCount\":%u,\"unitCounterBase\":%u,\"unitCounterBits\":%u,\"threadBase\":%d,\"shared\":%s,\"guestAbi\":\"%s\","
           "\"tso\":%u,\"callSiteBase\":%u,\"callSiteBits\":%u,\"linux\":%s,\"memMaxPages\":%u,\"cpuidAddr\":%u,\"cpuidCount\":%u,"
           "\"flagSpillAddr\":%u,\"stopAddr\":%u,\"depthAddr\":%u,\"faultAddr\":%u,\"missAddr\":%u,\"profAddr\":%u,\"xmmOff\":%zu,\"ripOff\":%zu,"
           "\"fsOff\":%zu,\"gsOff\":%zu,\"esIdxOff\":%zu,\"csIdxOff\":%zu,\"ssIdxOff\":%zu,\"dsIdxOff\":%zu,\"gsIdxOff\":%zu,\"fsIdxOff\":%zu,\"esBaseOff\":%zu,"
           "\"segTablesOff\":%zu,\"gdtOff\":%zu,\"flagsOff\":%zu,\"mmOff\":%zu,\"fcwOff\":%zu,\"pfOff\":%zu,\"x87\":%u,"
           "\"mxcsrOff\":%zu,\"nzcvAddr\":%u,\"paged\":%s,\"pagedExitAddr\":%u,\"pagedExitRIP\":%u,\"tlbAddr\":%u,\"tlbBits\":%u,\"directTable\":%u,\"dispatchShiftAddr\":%u,\"pagedTableAddr\":%u}",
           Cfg.MemPages, CTX, sizeof(CPUState), T->ImageLow, STACK_TOP, HALT, uint32_t(T->Window >> 32), offsetof(CPUState, gregs),
           Cfg.DispatchBase, Cfg.DispatchBits, Cfg.HotAddr, Cfg.HotThreshold, Cfg.SlotTagBase, Cfg.SlotTagCount, Cfg.UnitCounterBase,
           Cfg.UnitCounterBits, Cfg.ThreadBaseGlobal ? int(T->ThreadBase) : -1, Cfg.SharedMemory ? "true" : "false", T->Abi.c_str(),
           Cfg.TSOMode, Cfg.CallSiteBase, Cfg.CallSiteBits, T->Linux ? "true" : "false", Cfg.MemMaxPages, Cfg.CPUIDAddr,
           Cfg.CPUIDCount, Cfg.FlagSpillAddr, Cfg.StopAddr, Cfg.DepthAddr, Cfg.FaultAddr, Cfg.MissAddr, Cfg.ProfAddr, offsetof(CPUState, xmm),
           offsetof(CPUState, rip), offsetof(CPUState, fs_cached), offsetof(CPUState, gs_cached), offsetof(CPUState, es_idx),
           offsetof(CPUState, cs_idx), offsetof(CPUState, ss_idx), offsetof(CPUState, ds_idx), offsetof(CPUState, gs_idx), offsetof(CPUState, fs_idx),
           offsetof(CPUState, es_cached), offsetof(CPUState, segment_arrays), offsetof(CPUState, private_gdt), offsetof(CPUState, flags),
           offsetof(CPUState, mm), offsetof(CPUState, FCW), offsetof(CPUState, pf_raw), T->X87ReducedPrecision ? 64 : 80, offsetof(CPUState, mxcsr),
           Cfg.NZCVAddr, Cfg.Paged ? "true" : "false", Cfg.PagedExitAddr, Cfg.PagedExitRIP, Cfg.TLBAddr, Cfg.TLBBits, Cfg.DirectTable, Cfg.DispatchShiftAddr, Cfg.PagedTableAddr);
  T->Json = B;
  return T->Json.c_str();
}

fexwasm_bytes fexwasm_dispatcher(fexwasm_translator* T) {
  return T->Give(T->Dispatcher);
}

fexwasm_bytes fexwasm_state(fexwasm_translator* T) {
  CPUState Default {};
  if (T->Linux) {
    // Linux's user segments: 32-bit code (0x23), data and stack (0x2b),
    // 64-bit code (0x33). (The tables' addresses are the thread's: the kernel
    // sets them; its TLS segments go in the same table.)
    auto Set = [&](uint32_t I, uint16_t Type, bool L, bool D) {
      auto& G = Default.private_gdt[I];
      G.Limit0 = 0xFFFF;
      G.Limit1 = 0xF;
      G.Type = Type;
      G.S = G.P = G.G = 1;
      G.DPL = 3;
      G.L = L;
      G.D = D;
    };
    Set(4, 0xB, false, true);
    Set(5, 0x3, false, true);
    Set(6, 0xB, true, false);
    Default.cs_idx = 0x33;
    Default.ss_idx = 0x2B;
  }
  T->Out.assign(reinterpret_cast<const uint8_t*>(&Default), reinterpret_cast<const uint8_t*>(&Default) + sizeof(Default));
  return T->Give(T->Out);
}

fexwasm_bytes fexwasm_unit(fexwasm_translator* T, uint32_t Rip32) {
  return fexwasm_unit_mode(T, Rip32, 0);
}

fexwasm_bytes fexwasm_unit_mode(fexwasm_translator* T, uint32_t Rip32, uint32_t Mode) {
  Mode = Mode & MODE32 ? MODE32 : T->Cfg.Paged ? Mode : 0;
  const fexwasm_translator::ModeScope Scope {T, Mode};
  const uint64_t RIP = T->Window | Rip32;
  T->Out.clear();
  const auto* Home = T->Host->MappingAt(RIP);
  if (!Home) {
    T->Stats.Failed++;
    fprintf(stderr, "fexwasm: no code mapped at %#llx\n", (unsigned long long)RIP);
    return T->Give(T->Out);
  }
  // (the key doesn't say where the code is: the same code mapped elsewhere,
  // as a library in another process, reuses the unit, patched)
  T->UseAbi(Home->Abi);
  const uint64_t KeyIn[5] = {RIP - Home->Base, T->Fingerprint ^ (uint64_t(Mode) << 56), Home->Size, Home->Hash, Home->Abi};
  const uint64_t Key = XXH3_64bits(KeyIn, sizeof(KeyIn));
  T->LastUnit = nullptr;
  T->LastKey = Key;
  T->LastGroup = XXH3_64bits(KeyIn + 2, 3 * sizeof(uint64_t));
  auto Emit = [&](const CachedUnit& U, int64_t Delta) {
    const uint32_t Slot = SlotFor(Rip32);
    // Linux mode: u32 slot, u64 hash of the module (the page compiles each
    // distinct module once for all its workers), i64 displacement (e.d), u32
    // count and the slots of the call inline caches (e.s<i>), the module.
    // Else: slot, module.
    std::vector<uint32_t> ICSlots;
    for (const auto& [Target, Rel] : U.ICTargets) {
      // (slot 0 is never installed: its tag never matches, so the cache just misses)
      const uint32_t S = SlotFor(uint32_t(Rel ? Target + uint64_t(Delta) : Target));
      ICSlots.push_back(T->Linux || S < T->Cfg.SlotTagCount ? S : 0); // (Linux: runtime.js numbers them anew)
    }
    const size_t Head = T->Linux ? 24 + 4 * ICSlots.size() : 4;
    T->Out.resize(Head + U.Module.size());
    uint8_t* O = T->Out.data();
    memcpy(O, &Slot, 4);
    if (T->Linux) {
      const uint64_t Hash = XXH3_64bits(U.Module.data(), U.Module.size());
      const uint32_t N = uint32_t(ICSlots.size());
      memcpy(O + 4, &Hash, 8);
      memcpy(O + 12, &Delta, 8);
      memcpy(O + 20, &N, 4);
      memcpy(O + 24, ICSlots.data(), 4 * N);
    }
    memcpy(O + Head, U.Module.data(), U.Module.size());
    T->Stats.Units++;
    T->Stats.GuestInsts += U.Insts;
    T->Stats.UnitBytes += U.Module.size();
    const uint32_t MI = Mode == 3 ? 1 : Mode & 3; // (3: a careful paged unit)
    T->Stats.ModeUnits[MI]++;
    T->Stats.ModeInsts[MI] += U.Insts;
    T->Stats.ModeBytes[MI] += U.Module.size();
    return T->Give(T->Out);
  };
  for (int Pass = 0; Pass < 2; Pass++) {
    auto [B, E] = UnitCache.equal_range(Key);
    for (auto It = B; It != E; ++It) {
      const auto& U = *It->second;
      const int64_t Delta = int64_t(Home->Base - U.HomeBase);
      if (U.RIP - U.HomeBase != RIP - Home->Base || (Delta && !U.Relocatable) || !T->Host->DepsMatch(U.Deps, Delta)) {
        continue;
      }
      // what compiling it taught the backend about this code
      for (const auto& [K, V] : U.Learned) {
        const uint8_t Kind = K & ~fexwasm::LEARNED_ABS;
        (Kind == 0 ? T->ReturnAddrs : Kind == 1 ? T->ExitReturnAddrs : T->CallTargetSet).insert(K & fexwasm::LEARNED_ABS ? V : V + Delta);
      }
      T->Stats.CacheHits++;
      T->Stats.DiskHits += Pass;
      T->Stats.Relocated += Delta != 0;
      T->LastUnit = It->second; // (Emit's U, whatever Use lets go)
      const auto R = Emit(U, Delta);
      Recent.Use(Key);
      return R;
    }
    if (Pass || T->CacheDir.empty() || !LoadedKeys.insert(Key).second) {
      break;
    }
    const double D0 = NowMs();
    const std::string Recs = Pack.Read(Key);
    T->Stats.DiskMs += NowMs() - D0;
    if (Recs.empty()) {
      break;
    }
    for (auto& U : Deserialize(Recs)) {
      UnitCache.emplace(Key, std::move(U));
    }
  }

  if (T->OnlyCached) { // (fexwasm_bundle: what comes along must be code seen before)
    return T->Give(T->Out);
  }
  auto U = std::make_shared<CachedUnit>();
  U->RIP = RIP;
  T->Cur->RecordDeps(&U->Deps);
  T->Cfg.Learned = &U->Learned;
  const double T0 = NowMs();
  auto* IR = Mode == 2 ? T->Cur->GenerateIRLimited(RIP, 1) : T->Cur->GenerateIR(RIP, &U->Insts); // (a slow unit: one instruction)
  const double T1 = NowMs();
  T->Stats.FexMs += T1 - T0;
  if (!IR) {
    T->Cur->StopRecording();
    T->Cfg.Learned = nullptr;
    T->Stats.Failed++;
    fprintf(stderr, "fexwasm: no IR at %#llx\n", (unsigned long long)RIP);
    return T->Give(T->Out);
  }
  auto R = fexwasm::Compile(*IR, RIP, T->Cfg);
  T->Cur->StopRecording();
  T->Cfg.Learned = nullptr;
  T->Host->Release();
  T->Stats.UnitMs += NowMs() - T1;
  if (!R.Error.empty()) {
    T->Stats.Failed++;
    fprintf(stderr, "fexwasm: %s (unit %#llx)\n", R.Error.c_str(), (unsigned long long)RIP);
    return T->Give(T->Out);
  }
  U->Module = std::move(R.Module);
  U->HomeBase = Home->Base;
  U->Relocatable = R.Relocatable;
  U->ICTargets = std::move(R.ICTargets);
  UnitCache.emplace(Key, U);
  if (!T->CacheDir.empty()) {
    const double D0 = NowMs();
    Pack.Add(Key, Serialize(*U));
    T->Stats.DiskMs += NowMs() - D0;
  }
  T->LastUnit = U;
  const auto Given = Emit(*U, 0);
  Recent.Use(Key);
  return Given;
}

fexwasm_bytes fexwasm_pack(fexwasm_translator* T, uint32_t Rip32, uint32_t Mode) {
  auto& O = T->PackOut;
  O.clear();
  auto U32 = [&](uint64_t V) { const uint32_t X = uint32_t(V); O.insert(O.end(), reinterpret_cast<const uint8_t*>(&X), reinterpret_cast<const uint8_t*>(&X) + 4); };
  Packs.Collect();
  const uint32_t M = Mode & MODE32 ? MODE32 : T->Cfg.Paged ? Mode : 0;
  const auto* Home = T->Host->MappingAt(T->Window | Rip32);
  if (Home && (M == 0 || M == 1 || M == MODE32)) {
    const uint64_t Off = (T->Window | Rip32) - Home->Base;
    const uint64_t KeyIn[5] = {Off, T->Fingerprint ^ (uint64_t(M) << 56), Home->Size, Home->Hash, Home->Abi};
    // (as fexwasm_unit_mode finds a unit: the same code, here or moved)
    auto Fits = [&](const CachedUnit& U) {
      const int64_t Delta = int64_t(Home->Base - U.HomeBase);
      return (!Delta || U.Relocatable) && T->Host->DepsMatch(U.Deps, Delta);
    };
    // (of several, the last made: what's used at the same time now, see fexwasm_pack_kept)
    auto [B, E] = Packs.Of.equal_range(XXH3_64bits(KeyIn, sizeof(KeyIn)));
    auto It = E;
    for (auto I = B; I != E; ++I) {
      if (It != E && I->second.first < It->second.first) continue;
      const auto& P = *Packs.Packs[I->second.first];
      const auto& U = *P.Units[I->second.second];
      if (Packs.Retired.contains(P.Id)) continue; // (one unit would bring all of a pack that's hardly used)
      if (U.RIP - U.HomeBase == Off && Fits(U)) It = I;
    }
    if (It != E) {
      const auto& P = *Packs.Packs[It->second.first];
      const auto& Asked = *P.Units[It->second.second];
      const uint64_t Delta = Home->Base - Asked.HomeBase;
      U32(1);
      U32(P.Units.size());
      U32(P.Id);
      U32(P.Id >> 32);
      U32(It->second.second);
      U32(Delta);
      U32(Delta >> 32);
      U32(P.Targets.size());
      for (const auto& [Target, Rel] : P.Targets) U32(SlotFor(uint32_t(Rel ? Target + Delta : Target)));
      for (size_t K = 0; K < P.Units.size(); K++) {
        const auto& U = *P.Units[K];
        const uint32_t Rip = uint32_t(U.RIP + Delta);
        // (its mode: what its key was made with)
        uint32_t UM = MODE32 + 1;
        for (const uint32_t X : {0u, 1u, uint32_t(MODE32)}) {
          const uint64_t In[5] = {U.RIP - U.HomeBase, T->Fingerprint ^ (uint64_t(X) << 56), Home->Size, Home->Hash, Home->Abi};
          if (XXH3_64bits(In, sizeof(In)) == P.Keys[K]) UM = X;
        }
        const bool Ok = UM <= MODE32 && U.HomeBase == Asked.HomeBase && Fits(U);
        if (Ok) {
          for (const auto& [L, V] : U.Learned) {
            const uint8_t Kind = L & ~fexwasm::LEARNED_ABS;
            (Kind == 0 ? T->ReturnAddrs : Kind == 1 ? T->ExitReturnAddrs : T->CallTargetSet).insert(L & fexwasm::LEARNED_ABS ? V : V + Delta);
          }
          T->Stats.PackUnits++;
        }
        U32(Rip);
        U32(Ok ? UM : ~0u);
        U32(P.Sizes[K]);
        U32(Ok ? SlotFor(Rip) : 0);
      }
      T->Stats.PacksGiven++;
      return T->Give(O);
    }
  }
  const auto R = fexwasm_unit_mode(T, Rip32, Mode);
  if (!R.size) return T->Give(O);
  U32(0);
  O.insert(O.end(), R.data, R.data + R.size);
  // (one that's asked for again and again, by other threads or after it was dropped, belongs in a pack too)
  if (T->LastUnit && (M == 0 || M == 1 || M == MODE32) && !T->CacheDir.empty() && ++Packs.Asked[T->LastKey] >= PackStore::ASKED) {
    Packs.Keep(T->LastGroup, T->LastKey, T->LastUnit);
  }
  return T->Give(O);
}

void fexwasm_pack_kept(fexwasm_translator* T, const uint8_t* List, size_t Size) {
  if (T->CacheDir.empty()) return;
  for (size_t I = 0; I + 8 <= Size; I += 8) {
    uint32_t E[2];
    memcpy(E, List + I, 8);
    const bool Again = E[1] >> 31;
    E[1] &= 0x7fffffff;
    if (E[1] != 0 && E[1] != 1 && E[1] != MODE32) continue;
    if (!T->Host->MappingAt(T->Window | E[0])) continue;
    T->OnlyCached = true; // (it was translated before, or it's other code now)
    fexwasm_unit_mode(T, E[0], E[1]);
    T->OnlyCached = false;
    if (T->LastUnit) Packs.Keep(T->LastGroup, T->LastKey, T->LastUnit, Again);
  }
  Packs.Collect();
}

void fexwasm_pack_retire(fexwasm_translator*, const uint8_t* List, size_t Size) {
  std::vector<uint64_t> New;
  for (size_t I = 0; I + 8 <= Size; I += 8) {
    uint64_t Id;
    memcpy(&Id, List + I, 8);
    if (Packs.Retired.insert(Id).second) New.push_back(Id);
  }
  Packs.SaveRetired(New);
}

fexwasm_bytes fexwasm_pack_module(fexwasm_translator* T, uint64_t Id) {
  if (!Packs.Module(Id, T->PackOut)) T->PackOut.clear();
  return T->Give(T->PackOut);
}

fexwasm_bytes fexwasm_bundle(fexwasm_translator* T, const uint64_t* List, size_t N) {
  struct Part { uint32_t Rip, Mode; std::vector<uint8_t> Unit; size_t Head; };
  std::vector<Part> Parts;
  auto& O = T->BundleOut;
  O.clear();
  for (size_t I = 0; I < N; I++) {
    const uint32_t Rip = uint32_t(List[I] >> 2), Mode = uint32_t(List[I] & 3) | uint32_t(List[I] >> 34 << 2);
    // (one brought along: only from the cache, whose key is the code's bytes.
    // The list is addresses of an earlier run, and this one may have something
    // else there: translating that ran FEX's decoder off the code, and the app
    // crashed)
    if (I && !T->Host->MappingAt(T->Window | Rip)) continue;
    T->OnlyCached = I != 0;
    const auto U = fexwasm_unit_mode(T, Rip, Mode);
    T->OnlyCached = false;
    if (U.size < 24) {
      if (!I) return T->Give(O);
      continue;
    }
    uint32_t IC;
    memcpy(&IC, U.data + 20, 4);
    Parts.push_back({Rip, Mode, {U.data, U.data + U.size}, 24 + 4 * size_t(IC)});
  }
  std::vector<uint8_t> Module;
  if (Parts.size() > 1) {
    std::vector<std::span<const uint8_t>> Mods;
    for (const auto& P : Parts) Mods.push_back({P.Unit.data() + P.Head, P.Unit.size() - P.Head});
    std::string Err;
    Module = fexwasm::LinkUnits(Mods, Err);
    if (Module.empty()) {
      fprintf(stderr, "fexwasm: a bundle at %#x doesn't link: %s\n", Parts[0].Rip, Err.c_str());
      Parts.resize(1);
    }
  }
  const bool Linked = !Module.empty();
  if (!Linked) Module.assign(Parts[0].Unit.begin() + Parts[0].Head, Parts[0].Unit.end());
  auto U32 = [&](size_t V) { const uint32_t X = uint32_t(V); O.insert(O.end(), reinterpret_cast<const uint8_t*>(&X), reinterpret_cast<const uint8_t*>(&X) + 4); };
  U32(Parts.size());
  U32(Linked);
  U32(Module.size());
  for (const auto& P : Parts) {
    U32(P.Rip);
    U32(P.Mode);
    U32(P.Unit.size() - P.Head);
    U32(P.Head);
    O.insert(O.end(), P.Unit.begin(), P.Unit.begin() + P.Head);
  }
  O.insert(O.end(), Module.begin(), Module.end());
  return T->Give(O);
}

fexwasm_bytes fexwasm_region(fexwasm_translator* T, const uint8_t* Req, size_t Size) {
  T->Out.clear();
  size_t Pos = 0;
  bool Ok = true;
  auto U32 = [&]() -> uint32_t {
    if (Pos + 4 > Size) {
      Ok = false;
      return 0;
    }
    uint32_t V;
    memcpy(&V, Req + Pos, 4);
    Pos += 4;
    return V;
  };
  std::vector<uint64_t> RIPs;
  // (the count, and at << 24 the units' mode: 1, all of them paged units; MODE32)
  const uint32_t Head = U32(), Mode = Head >> 24;
  for (uint32_t N = Head & 0xffffff; Ok && N--;) {
    RIPs.push_back(T->Window | U32());
  }
  for (uint32_t M = U32(); Ok && M--;) {
    const uint32_t Rip = U32();
    auto& V = T->Successors[Rip];
    V.clear();
    for (uint32_t K = U32(); Ok && K--;) {
      V.push_back(U32());
    }
  }
  for (uint32_t C = U32(); Ok && C--;) {
    const uint32_t Ret = U32();
    auto& V = T->CallTargets[Ret];
    V.clear();
    for (uint32_t K = U32(); Ok && K--;) {
      V.push_back(U32());
    }
  }
  if (!Ok || RIPs.empty()) {
    return T->Give(T->Out);
  }
  // (paged memory: regions of flat units, with paged exits like a unit's
  // (backend.cpp PagedExitBlock): the runtime takes the region apart when one
  // leaves, and leaves units that met paged memory out. FEXWASM_NOPAGEDREGIONS=1: none)
  if (T->Cfg.Paged && getenv("FEXWASM_NOPAGEDREGIONS")) {
    return T->Give(T->Out);
  }
  const fexwasm_translator::ModeScope Scope {T, Mode & MODE32 ? MODE32 : Mode == 1 ? 1u : 0u};
  {
    const auto* Home = T->Host->MappingAt(RIPs[0]);
    // (regionabi=1: regions only for compiled code, where a game's time goes:
    // each worker compiles its own, and Wine's processes forming them for
    // their startup code took WebContent past its 2 GB)
    if (T->RegionAbiOnly && (!Home || !(Home->Abi & 1))) {
      return T->Give(T->Out);
    }
    T->UseAbi(Home ? Home->Abi : 0);
  }
  const double T0 = NowMs();
  auto R = fexwasm::CompileRegion(RIPs, T->Cfg);
  T->Host->Release();
  T->Stats.RegionMs += NowMs() - T0;
  if (!R.Error.empty()) {
    fprintf(stderr, "fexwasm region: %s\n", R.Error.c_str());
    return T->Give(T->Out);
  }
  T->Stats.Regions++;
  T->Stats.RegionBytes += R.Module.size();
  if (!T->Linux) {
    T->Out = std::move(R.Module);
    return T->Give(T->Out);
  }
  // Linux mode: a unit's header (slot 0, hash 0, e.d 0: a region is this
  // process's, never moved), then the slots of its call inline caches
  // (e.s<i>), then the module
  std::vector<uint32_t> ICSlots;
  for (const auto& [Target, Rel] : R.ICTargets) {
    const uint32_t S = SlotFor(uint32_t(Target));
    ICSlots.push_back(S);
  }
  const uint32_t N = uint32_t(ICSlots.size());
  T->Out.assign(24 + 4 * N + R.Module.size(), 0);
  memcpy(T->Out.data() + 20, &N, 4);
  memcpy(T->Out.data() + 24, ICSlots.data(), 4 * N);
  memcpy(T->Out.data() + 24 + 4 * N, R.Module.data(), R.Module.size());
  return T->Give(T->Out);
}

const char* fexwasm_build_id(void) {
  return FEXWASM_BUILD_ID;
}

const char* fexwasm_stats_json(fexwasm_translator* T) {
  const auto& S = T->Stats;
  char B[1024];
  auto U = [](uint64_t V) { return (unsigned long long)V; };
  snprintf(B, sizeof(B),
           "{\"units\":%llu,\"regions\":%llu,\"failed\":%llu,\"guestInsts\":%llu,\"unitBytes\":%llu,\"regionBytes\":%llu,"
           "\"fexMs\":%.1f,\"unitMs\":%.1f,\"regionMs\":%.1f,\"diskMs\":%.1f,\"codeBytes\":%llu,\"cacheHits\":%llu,\"diskHits\":%llu,\"relocated\":%llu,"
           "\"modeUnits\":[%llu,%llu,%llu],\"modeInsts\":[%llu,%llu,%llu],\"modeBytes\":[%llu,%llu,%llu]}",
           U(S.Units), U(S.Regions), U(S.Failed), U(S.GuestInsts), U(S.UnitBytes), U(S.RegionBytes), S.FexMs, S.UnitMs, S.RegionMs, S.DiskMs,
           U(S.CodeBytes), U(S.CacheHits), U(S.DiskHits), U(S.Relocated), U(S.ModeUnits[0]), U(S.ModeUnits[1]), U(S.ModeUnits[2]),
           U(S.ModeInsts[0]), U(S.ModeInsts[1]), U(S.ModeInsts[2]), U(S.ModeBytes[0]), U(S.ModeBytes[1]), U(S.ModeBytes[2]));
  T->Json = B;
  return T->Json.c_str();
}

} // extern "C"
