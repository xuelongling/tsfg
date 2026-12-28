// SPDX-License-Identifier: MIT
// Wave 2 Schema Codec (`JsonCodec.decode<T>`, `BinaryCodec.encode/decode<T>`)
// and zero-copy typed array views (`Uint8ArrayView`, `Int32ArrayView`, `Float32ArrayView`).
#pragma once

#include "../unified-hir.h"
#include "schema-codec-versioned.h"
#include "value-types-lower.h"
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

// Fast check so non-P0B modules skip this pass completely.
bool programHasSchemaCodecOrViews(const HirProgram &prog);

// Validate and lower `JsonCodec.decode<T>`, `BinaryCodec.encode<T>`, `BinaryCodec.decode<T>`,
// `VersionedCodec.encode/decode/schemaHash<T>`, and `Uint8ArrayView`/`Int32ArrayView`/`Float32ArrayView`
// into pure HIR shared identically by Bytecode and LLVM AOT (zero new `.tbc` opcodes, VM === AOT).
bool verifyAndLowerSchemaCodecAndViews(HirProgram &prog,
                                       const ValueTypesModuleInfo &vtInfo,
                                       std::vector<HirDiagnostic> &diags,
                                       const VersionedCodecSnapshot *vcSnap = nullptr);

// Internal helpers implemented in `schema-codec-json.cpp`.
std::string ensureJsonU16CharHelper(const HirSpan &sp,
                                    std::set<std::string> &createdFns,
                                    std::vector<HirFunction> &synthFns);

std::string synthesizeJsonDecoderFn(const HirProgram &prog,
                                    const HirTypeDecl &td,
                                    const std::string &resTypeId,
                                    bool isStrView,
                                    const HirSpan &sp,
                                    std::set<std::string> &createdFns,
                                    std::vector<HirTypeDecl> &synthTypes,
                                    std::vector<HirFunction> &synthFns,
                                    int32_t &nextTypeId,
                                    std::vector<HirDiagnostic> &diags);

} // namespace tsfg::unified
