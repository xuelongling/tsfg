// SPDX-License-Identifier: MIT
// Shared E1 (ScratchArena/ScratchSpan) and E2 (Vec2f..Mat4f, ByteReader/ByteWriter)
// opcode encoding tables, HIR verifier, and LLVM DataLayout ABI type mapper.
#pragma once

#include "../unified-hir.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Type.h"
#include <cstdint>
#include <vector>

namespace tsfg::unified {

// Fixed-width scalar element kinds for ScratchSpan<T> / ReadScratchSpan<T> (matches `values.zig`).
enum ScratchElemKind : int32_t {
  SCRATCH_ELEM_BOOL = 0,
  SCRATCH_ELEM_I8 = 1,
  SCRATCH_ELEM_U8 = 2,
  SCRATCH_ELEM_I16 = 3,
  SCRATCH_ELEM_U16 = 4,
  SCRATCH_ELEM_F16 = 5,
  SCRATCH_ELEM_I32 = 6,
  SCRATCH_ELEM_U32 = 7,
  SCRATCH_ELEM_F32 = 8,
  SCRATCH_ELEM_I64 = 9,
  SCRATCH_ELEM_U64 = 10,
  SCRATCH_ELEM_ISIZE = 11,
  SCRATCH_ELEM_USIZE = 12,
  SCRATCH_ELEM_F64 = 13,
};

// Vec math kinds (matches `vec-math.zig`).
enum VecKind : int32_t {
  VEC_KIND_VEC2F = 0,
  VEC_KIND_VEC3F = 1,
  VEC_KIND_VEC4F = 2,
  VEC_KIND_QUATF = 3,
  VEC_KIND_MAT4F = 4,
};

int32_t scratchElemKindFromType(llvm::StringRef t);
int32_t scratchWriteOpCodeFromHir(llvm::StringRef op);
int32_t vecKindFromType(llvm::StringRef t);
int32_t vecOpCodeFromHir(llvm::StringRef op, llvm::StringRef ownerType);
int32_t byteOpCodeFromHir(llvm::StringRef op);
bool byteOpHasReturnVal(int32_t code);
bool byteOpTakesArg(int32_t code);

// Map `Vec2f`, `Vec3f`, `Vec4f`, `Quatf`, `Mat4f` to exact LLVM ABI struct/vector layouts.
llvm::Type *mapVecMathToLlvmType(llvm::StringRef name, llvm::LLVMContext &ctx);

// Verify E1/E2 HIR invariants (scalar-only ScratchSpan elems, non-escaping scratch/byte views,
// valid vec_op / byte_op codes). Appends structured diagnostics on violation.
void verifyScratchVecProgram(const HirProgram &prog, std::vector<HirDiagnostic> &diags);

} // namespace tsfg::unified
