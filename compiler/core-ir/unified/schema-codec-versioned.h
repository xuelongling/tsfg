// SPDX-License-Identifier: MIT
// Wave P4-3 Self-Describing Cross-Version Save Codec `VersionedCodec<T>` ("TSFGVC01").
// Pure HIR lowering reusing existing ByteReader/ByteWriter ops (0 new disk opcodes,
// bit-exact VM === Stencil === AOT).
#pragma once

#include "../unified-hir.h"
#include "value-types-lower.h"
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

// Pre-lowering snapshot of logical field types captured BEFORE `lowerDetMathFixedPrngInProgram`
// and `lowerP4ValueContainers` erase `fx32`/`fx64`, `SmallVec<T,Cap>`, and `BitSet<N>`.
struct VersionedCodecSnapshot {
  bool captured = false;
  // typeDecl.id -> (fieldName -> original logical type string)
  std::map<std::string, std::map<std::string, std::string>> fieldLogicalTypes;
};

// Fast check so modules without `VersionedCodec` skip snapshot & lowering completely.
bool programHasVersionedCodec(const HirProgram &prog);

// Capture original logical field types before fixed-point / P4-container lowering runs.
void captureVersionedCodecSnapshot(const HirProgram &prog, VersionedCodecSnapshot &outSnap);

// Lower `builtin:VersionedCodec.{encode,decode,schemaHash}` into pure HIR.
bool lowerVersionedCodecCall(std::unique_ptr<HirExpr> &expr,
                             HirProgram &prog,
                             const ValueTypesModuleInfo &vtInfo,
                             const VersionedCodecSnapshot *snap,
                             std::set<std::string> &createdFns,
                             std::vector<HirFunction> &synthFns,
                             uint32_t &tmpSeq,
                             std::vector<HirDiagnostic> &diags,
                             const std::string &binReadUtf8FnId,
                             int32_t &nextTypeId);

} // namespace tsfg::unified
