// Several translated units (each its own small wasm module) as one module:
// js/unitlink.js's linkUnits, byte for byte, in the translator, so a guest
// thread doesn't spend ~1 ms a bundle on it.
#pragma once
#include <cstdint>
#include <span>
#include <string>
#include <vector>
namespace fexwasm {
// The units' `run`s are exported as r0, r1, ... in order; unit k's own
// globals (d, s<i>) are imported from "u<k>". Empty on an error (Err says).
std::vector<uint8_t> LinkUnits(const std::vector<std::span<const uint8_t>>& Units, std::string& Err);
// A pack: the same, but the only export is place(slot, k), which puts unit k
// in the table (e.tbl) at slot; the units share one displacement, p.d, and
// unit k's inline cache i has its slot from p.s<Slots[k][i]>.
std::vector<uint8_t> LinkPack(const std::vector<std::span<const uint8_t>>& Units, const std::vector<std::vector<uint32_t>>& Slots, std::string& Err);
} // namespace fexwasm
