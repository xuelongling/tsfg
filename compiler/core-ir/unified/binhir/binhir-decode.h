// SPDX-License-Identifier: MIT
// TSFGHIR2 Compact Deterministic Binary HIR Decoder.
#pragma once

#include "unified-hir.h"
#include "unified/binhir/binhir-format.h"
#include "llvm/ADT/StringRef.h"
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>

namespace tsfg::unified::binhir {

inline bool isBinaryHirMagic(const uint8_t *data, size_t len) {
  return data != nullptr && len >= 8 && std::memcmp(data, kMagic, 8) == 0;
}

inline bool isBinaryHirMagic(llvm::StringRef bytes) {
  return isBinaryHirMagic(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size());
}

// Decode a `TSFGHIR2` binary buffer into `tsfg::unified::HirProgram`.
// Performs strict header, version, SHA-256, non-overlapping section bounds,
// cardinality cap, RFC-3629 UTF-8, single-ownership tree acyclicity, and depth checks.
// Guaranteed crash-free and UB-free on arbitrary untrusted / fuzzed byte inputs.
bool decodeHirProgramBin(const uint8_t *data, size_t len, HirProgram &out, std::string &errorOut);

inline bool decodeHirProgramBin(llvm::StringRef bytes, HirProgram &out, std::string &errorOut) {
  return decodeHirProgramBin(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), out, errorOut);
}

} // namespace tsfg::unified::binhir
