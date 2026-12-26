// SPDX-License-Identifier: MIT
// Wave 2 Value-Plane Closure (`FixedArray<T, N>` & Unboxed `@value` Tagged Unions):
//   - Validates `1 <= N <= 65536` and pure-value element/variant constraints.
//   - Classifies `FixedArray<T, N>` leaf count <= 32 (`soa_scalars`) vs > 32 (`fixed_blob`, kind 11).
//   - Lowers `FixedArray<T, N>` get/set/length with explicit `0 <= i < N` trap guards.
//   - Lowers `@value` tagged unions into padding-free canonical structs with tag init,
//     tag-guarded variant extraction, exhaustive switch lowering, and active-variant `===`.
//   - Emits deterministic `.tmeta` layout metadata matching `runtime/ecs/fixed-blob-storage.zig`.
#pragma once

#include "../unified-hir.h"
#include "../unified-verify.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace tsfg::unified {

inline constexpr uint32_t kFixedBlobFieldKind = 11u;
inline constexpr uint32_t kFixedArraySoaMaxLeaves = 32u;
inline constexpr uint32_t kFixedArrayMinLen = 1u;
inline constexpr uint32_t kFixedArrayMaxLen = 65536u;

struct FixedArrayLayoutMeta {
  std::string typeStr;       // e.g. "FixedArray<i32,4>"
  std::string elementType;   // e.g. "i32"
  uint32_t count = 0;        // N in 1..65536
  uint32_t leafCount = 0;    // N * leafCount(elementType)
  uint32_t elemByteSize = 0;
  uint32_t elemAlign = 1;
  uint32_t byteSize = 0;
  uint32_t alignBytes = 16;  // Power-of-two; default >= 16 for fixed_blob
  uint32_t soaRowStride = 0; // alignUp(byteSize, min(alignBytes, 64))
  bool isFixedBlob = false;  // true iff leafCount > 32
};

struct TaggedUnionLeafSlot {
  std::string path;     // "" for direct scalar/handle, ".x" / ".c0.x" / ".sub.field" for composite leaves
  std::string leafType; // lowered leaf scalar type ("i32", "u32", "f32", "u64", etc.)
  int32_t slotIdx = -1; // slot index in synthesized `__TU_*` struct (1..M)
};

struct TaggedUnionVariantMeta {
  std::string name;
  int32_t tagValue = 0;
  std::string variantTypeId;
  std::string variantTypeName;
  uint32_t byteSize = 0;
  uint32_t alignBytes = 1;
  // Field name -> lowered slot index in synthesized `__TU_*` struct (1..M) + original field type.
  std::vector<std::pair<std::string, int32_t>> fieldToSlot;
  std::vector<std::string> fieldTypes;
  // Parallel to fieldToSlot/fieldTypes: flattened leaf slots for each variant field.
  std::vector<std::vector<TaggedUnionLeafSlot>> fieldLeaves;
};

struct TaggedUnionLayoutMeta {
  std::string unionId;
  std::string unionName;        // Original `__TaggedUnion_*`
  std::string synthTypeName;    // Lowered value struct `__TU_*`
  std::string synthTypeId;
  std::string unionTypeKey;     // Canonical sorted `A|B` string
  std::string discriminantField;
  uint16_t discriminantBits = 8; // 8 or 16
  std::string tagType;           // "u8" or "u16"
  uint32_t payloadOffset = 0;
  uint32_t payloadSize = 0;
  uint32_t payloadAlign = 1;
  uint32_t totalSize = 0;
  uint32_t soaRowStride = 0;
  bool isStringDiscriminant = false;
  std::vector<std::string> slotTypes; // index 0 = tagType, 1..M = word slot types ("u32"|"u64")
  std::vector<TaggedUnionVariantMeta> variants;
  std::map<std::string, size_t> variantByTypeId;
  std::map<std::string, size_t> variantByName;
  std::map<int32_t, size_t> variantByTag;
};

struct ValueTypesModuleInfo {
  std::map<std::string, FixedArrayLayoutMeta> fixedArrays;
  // Map `typeId.fieldName` -> FixedArrayLayoutMeta for `.tmeta` field enrichment.
  std::map<std::string, FixedArrayLayoutMeta> fieldFixedArrays;
  std::vector<TaggedUnionLayoutMeta> taggedUnions;
  std::map<std::string, size_t> unionByTypeKey;
  std::map<std::string, size_t> unionByVariantTypeId;

  bool empty() const { return fixedArrays.empty() && taggedUnions.empty(); }
};

// Fast check so modules without `FixedArray<T,N>` or `tagged_union` skip completely.
bool programHasValueTypesP0B(const HirProgram &prog);

// Validate and collect layout metadata for all `FixedArray<T, N>` and `tagged_union` types
// BEFORE `schema-codec-lower` rewrites types.
bool collectAndVerifyValueTypes(const HirProgram &prog,
                                ValueTypesModuleInfo &outInfo,
                                std::vector<HirDiagnostic> &diags);

// Lower all `FixedArray<T, N>` and unboxed `@value` tagged unions into pure HIR shared by
// Bytecode and LLVM AOT (zero new opcodes, VM === AOT).
bool lowerValueTypesInProgram(HirProgram &prog,
                              ValueTypesModuleInfo &info,
                              std::vector<HirDiagnostic> &diags);

// Helper to parse raw `FixedArray<T, N>` without clamping N (for range error reporting).
bool parseFixedArrayRaw(llvm::StringRef t, std::string &elemOut, int64_t &lenOut, bool &validInt);

// Compute scalar/value leaf size, align, and leaf count.
bool computeValueTypeMetrics(llvm::StringRef rawType, const HirProgram &prog,
                             uint32_t &byteSizeOut, uint32_t &alignOut, uint32_t &leafCountOut);

// Lookup FixedArray/fixed_blob layout metadata for a type field (survives HIR rewrite to Array<T>).
const FixedArrayLayoutMeta *findFieldFixedArray(llvm::StringRef ownerTypeId,
                                                llvm::StringRef fieldName,
                                                llvm::StringRef fieldType,
                                                const ValueTypesModuleInfo &info);

// Enrich a `.tmeta` field object with `fixed_array`/`fixed_blob` descriptors if applicable.
void enrichFieldJsonWithValueTypes(llvm::json::Object &fieldObj,
                                   llvm::StringRef ownerTypeId,
                                   llvm::StringRef fieldName,
                                   llvm::StringRef fieldType,
                                   const ValueTypesModuleInfo &info);

// Emit optional top-level `valueTypes` summary object for `.tmeta` when non-empty.
llvm::json::Object buildValueTypesJson(const ValueTypesModuleInfo &info);

} // namespace tsfg::unified
