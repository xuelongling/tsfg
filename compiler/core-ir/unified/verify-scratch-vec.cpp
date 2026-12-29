// SPDX-License-Identifier: MIT
#include "verify-scratch-vec.h"
#include "llvm/IR/DerivedTypes.h"

namespace tsfg::unified {

int32_t scratchElemKindFromType(llvm::StringRef raw) {
  llvm::StringRef t = raw.trim();
  if (t == "bool" || t == "boolean") return SCRATCH_ELEM_BOOL;
  if (t == "i8") return SCRATCH_ELEM_I8;
  if (t == "u8") return SCRATCH_ELEM_U8;
  if (t == "i16") return SCRATCH_ELEM_I16;
  if (t == "u16") return SCRATCH_ELEM_U16;
  if (t == "f16") return SCRATCH_ELEM_F16;
  if (t == "i32") return SCRATCH_ELEM_I32;
  if (t == "u32") return SCRATCH_ELEM_U32;
  if (t == "f32") return SCRATCH_ELEM_F32;
  if (t == "i64") return SCRATCH_ELEM_I64;
  if (t == "u64") return SCRATCH_ELEM_U64;
  if (t == "isize") return SCRATCH_ELEM_ISIZE;
  if (t == "usize") return SCRATCH_ELEM_USIZE;
  if (t == "f64" || t == "number") return SCRATCH_ELEM_F64;
  return -1;
}

int32_t scratchWriteOpCodeFromHir(llvm::StringRef op) {
  if (op == "write_u8") return 0;
  if (op == "write_u16_le") return 1;
  if (op == "write_u32_le") return 2;
  if (op == "write_u64_le") return 3;
  if (op == "write_f32_le") return 4;
  if (op == "write_f64_le") return 5;
  if (op == "write_utf8") return 6;
  if (op == "fmt_i64") return 7;
  if (op == "fmt_u64") return 8;
  if (op == "fmt_f64") return 9;
  if (op == "fmt_f32") return 10;
  if (op == "fmt_fx32") return 11;
  if (op == "fmt_fx64") return 12;
  if (op == "fmt_bool") return 13;
  if (op == "fmt_str_view") return 14;
  if (op == "fmt_finalize") return 15;
  return -1;
}

int32_t vecKindFromType(llvm::StringRef raw) {
  llvm::StringRef t = raw.trim();
  if (t == "Vec2f") return VEC_KIND_VEC2F;
  if (t == "Vec3f") return VEC_KIND_VEC3F;
  if (t == "Vec4f") return VEC_KIND_VEC4F;
  if (t == "Quatf") return VEC_KIND_QUATF;
  if (t == "Mat4f") return VEC_KIND_MAT4F;
  return -1;
}

int32_t vecOpCodeFromHir(llvm::StringRef op, llvm::StringRef ownerType) {
  int32_t base = -1;
  if (op == "vec2f") base = 0;
  else if (op == "vec3f") base = 1;
  else if (op == "vec4f") base = 2;
  else if (op == "quatfIdentity") base = 3;
  else if (op == "quatfFromAxisAngle") base = 4;
  else if (op == "mat4fIdentity") base = 5;
  else if (op == "mat4fPerspective") base = 6;
  else if (op == "mat4fTRS") base = 7;
  else if (op == "vecAdd") base = 8;
  else if (op == "vecSub") base = 9;
  else if (op == "vecMul") base = 10;
  else if (op == "vecScale") base = 11;
  else if (op == "vecDot") base = 12;
  else if (op == "vecCross") base = 13;
  else if (op == "vecLength") base = 14;
  else if (op == "vecLengthSq") base = 15;
  else if (op == "vecNormalize") base = 16;
  else if (op == "vecLerp") base = 17;
  else if (op == "vecClamp") base = 18;
  else if (op == "quatMul") base = 19;
  else if (op == "quatSlerp") base = 20;
  else if (op == "quatRotateVec3") base = 21;
  else if (op == "mat4Mul") base = 22;
  else if (op == "mat4Transpose") base = 23;
  else if (op == "mat4TransformVec4") base = 24;
  else if (op == "vecDiv") base = 25;
  else if (op == "vecMin") base = 26;
  else if (op == "vecMax") base = 27;
  else if (op == "quatNormalize") base = 28;
  else if (op == "quatLerp") base = 29;
  else if (op == "mat4TransformPoint3") base = 30;
  if (base < 0) return -1;

  int32_t kind = vecKindFromType(ownerType);
  if (kind < 0) {
    if (base == 0) kind = VEC_KIND_VEC2F;
    else if (base == 1 || base == 13) kind = VEC_KIND_VEC3F;
    else if (base == 2) kind = VEC_KIND_VEC4F;
    else if (base == 3 || base == 4 || base == 19 || base == 20 || base == 21 || base == 28 || base == 29) kind = VEC_KIND_QUATF;
    else if (base == 5 || base == 6 || base == 7 || base == 22 || base == 23 || base == 24 || base == 30) kind = VEC_KIND_MAT4F;
    else return -1;
  }
  return (kind << 8) | base;
}

int32_t byteOpCodeFromHir(llvm::StringRef op) {
  if (op == "offset") return 0;
  if (op == "remaining") return 1;
  if (op == "seek") return 2;
  if (op == "readU8") return 3;
  if (op == "readI8") return 4;
  if (op == "readU16LE") return 5;
  if (op == "readU16BE") return 6;
  if (op == "readI16LE") return 7;
  if (op == "readI16BE") return 8;
  if (op == "readI32LE") return 9;
  if (op == "readI32BE") return 10;
  if (op == "readU32LE") return 11;
  if (op == "readU32BE") return 12;
  if (op == "readI64LE") return 13;
  if (op == "readI64BE") return 14;
  if (op == "readU64LE") return 15;
  if (op == "readU64BE") return 16;
  if (op == "readF32LE") return 17;
  if (op == "readF32BE") return 18;
  if (op == "readF64LE") return 19;
  if (op == "readF64BE") return 20;
  if (op == "writeU8") return 21;
  if (op == "writeI8") return 22;
  if (op == "writeU16LE") return 23;
  if (op == "writeU16BE") return 24;
  if (op == "writeI16LE") return 25;
  if (op == "writeI16BE") return 26;
  if (op == "writeI32LE") return 27;
  if (op == "writeI32BE") return 28;
  if (op == "writeU32LE") return 29;
  if (op == "writeU32BE") return 30;
  if (op == "writeI64LE") return 31;
  if (op == "writeI64BE") return 32;
  if (op == "writeU64LE") return 33;
  if (op == "writeU64BE") return 34;
  if (op == "writeF32LE") return 35;
  if (op == "writeF32BE") return 36;
  if (op == "writeF64LE") return 37;
  if (op == "writeF64BE") return 38;
  if (op == "writeUtf8") return 39;
  if (op == "reset") return 40;
  return -1;
}

bool byteOpHasReturnVal(int32_t code) {
  return code == 0 || code == 1 || (code >= 3 && code <= 20) || code == 39;
}

bool byteOpTakesArg(int32_t code) {
  return code == 2 || (code >= 21 && code <= 39);
}

llvm::Type *mapVecMathToLlvmType(llvm::StringRef raw, llvm::LLVMContext &ctx) {
  llvm::StringRef t = raw.trim();
  auto *f32 = llvm::Type::getFloatTy(ctx);
  if (t == "Vec2f") {
    return llvm::StructType::get(ctx, {f32, f32}, false);
  }
  if (t == "Vec3f") {
    return llvm::StructType::get(ctx, {f32, f32, f32, f32}, false);
  }
  if (t == "Vec4f" || t == "Quatf") {
    return llvm::FixedVectorType::get(f32, 4);
  }
  if (t == "Mat4f") {
    return llvm::ArrayType::get(llvm::FixedVectorType::get(f32, 4), 4);
  }
  return nullptr;
}

namespace {

void pushDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code, llvm::StringRef ruleId,
              std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = ruleId.str();
  d.phase = "borrow";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

bool isScratchNonEscaping(llvm::StringRef t) {
  std::string base = stripNullish(t);
  return isScratchSpanType(base) || isScratchArenaType(base) || isByteViewType(base);
}

void verifyExpr(const HirExpr *e, std::vector<HirDiagnostic> &diags) {
  if (!e) return;
  if (e->kind == "scratch_op") {
    if (e->op == "alloc_span" || e->op == "alloc_read_span") {
      if (scratchElemKindFromType(e->ownerType) < 0) {
        pushDiag(diags, "r01-scratch-managed-elem", "r01-scratch",
                 "ScratchSpan element type '" + e->ownerType + "' must be a fixed-width scalar",
                 e->span);
      }
    } else if (e->op == "with_scratch_expr" || e->op == "with_scratch_call") {
      if (isScratchNonEscaping(e->type)) {
        pushDiag(diags, "r03-scratch-escape", "r01-scratch",
                 "withScratch callback cannot return non-escaping scratch or byte view type '" +
                     e->type + "'",
                 e->span);
      }
    } else if (e->op == "scope_mark" || e->op == "scope_restore" || e->op == "format") {
      // Validated and lowered by `p4-value-containers.cpp` (zero new disk bytecode opcodes).
    } else if (scratchWriteOpCodeFromHir(e->op) >= 0) {
      if (e->receiver && isReadScratchSpanType(stripNullish(e->receiver->type))) {
        pushDiag(diags, "r03-readspan-write", "r01-scratch",
                 "cannot write through immutable ReadScratchSpan", e->span);
      }
    } else {
      pushDiag(diags, "r01-scratch-invalid-op", "r01-scratch",
               "unknown scratch_op '" + e->op + "'", e->span);
    }
  } else if (e->kind == "vec_op") {
    if (vecOpCodeFromHir(e->op, e->ownerType) < 0) {
      pushDiag(diags, "r01-vec-invalid-op", "r01-vec",
               "invalid vec_op '" + e->op + "' for ownerType '" + e->ownerType + "'", e->span);
    }
  } else if (e->kind == "byte_op") {
    if (e->op != "reader_new" && e->op != "writer_new" && byteOpCodeFromHir(e->op) < 0) {
      pushDiag(diags, "r01-binary-invalid-op", "r01-binary",
               "invalid byte_op '" + e->op + "'", e->span);
    }
  } else if (e->kind == "call" && llvm::StringRef(e->target).starts_with("extern:")) {
    // Passing ScratchSpan<T> / ReadScratchSpan<T> into synchronous `declare function` host calls
    // is non-escaping (matching frontend `scratch_escape.go`), while returning a scratch/byte view
    // or passing the lexical ScratchArena token directly remains forbidden.
    const bool isBuiltinSpatialScratchQuery =
        e->target == "extern:__tsfg_p4_g2_query_radius" ||
        e->target == "extern:__tsfg_p4_g3_query_radius" ||
        e->target == "extern:__tsfg_p4_bvh_raycast";
    if (!isBuiltinSpatialScratchQuery && isScratchNonEscaping(e->type)) {
      pushDiag(diags, "r03-scratch-escape", "r01-scratch",
               "extern host function '" + (e->name.empty() ? e->target : e->name) +
                   "' cannot return non-escaping scratch or byte view type '" + e->type + "'",
               e->span);
    }
    for (const auto &a : e->args) {
      if (a && isScratchArenaType(stripNullish(a->type))) {
        pushDiag(diags, "r03-scratch-escape", "r01-scratch",
                 "cannot pass lexical ScratchArena token to extern host function '" +
                     (e->name.empty() ? e->target : e->name) + "'",
                 a->span);
      }
    }
  } else if (e->kind == "elem_set" && e->receiver &&
             isReadScratchSpanType(stripNullish(e->receiver->type))) {
    pushDiag(diags, "r03-readspan-write", "r01-scratch",
             "cannot write through immutable ReadScratchSpan", e->span);
  }

  verifyExpr(e->left.get(), diags);
  verifyExpr(e->right.get(), diags);
  verifyExpr(e->cond.get(), diags);
  verifyExpr(e->thenExpr.get(), diags);
  verifyExpr(e->elseExpr.get(), diags);
  verifyExpr(e->receiver.get(), diags);
  for (const auto &a : e->args) verifyExpr(a.get(), diags);
  for (const auto &p : e->props) verifyExpr(p.value.get(), diags);
}

void verifyStmt(const HirStmt &s, std::vector<HirDiagnostic> &diags) {
  if (s.kind == "scratch_scope") {
    if (isScratchNonEscaping(s.type)) {
      pushDiag(diags, "r03-scratch-escape", "r01-scratch",
               "withScratch scope cannot yield non-escaping scratch or byte view type '" +
                   s.type + "'",
               s.span);
    }
  }
  verifyExpr(s.expr.get(), diags);
  if (s.init) verifyStmt(*s.init, diags);
  verifyExpr(s.cond.get(), diags);
  verifyExpr(s.update.get(), diags);
  for (const auto &st : s.thenStmts) verifyStmt(st, diags);
  for (const auto &st : s.elseStmts) verifyStmt(st, diags);
  for (const auto &st : s.body) verifyStmt(st, diags);
  for (const auto &c : s.cases) {
    verifyExpr(c.test.get(), diags);
    for (const auto &st : c.body) verifyStmt(st, diags);
  }
  for (const auto &st : s.catchBody) verifyStmt(st, diags);
  for (const auto &st : s.finallyBody) verifyStmt(st, diags);
}

} // namespace

void verifyScratchVecProgram(const HirProgram &prog, std::vector<HirDiagnostic> &diags) {
  for (const auto &fn : prog.functions) {
    for (const auto &st : fn.body) verifyStmt(st, diags);
  }
}

} // namespace tsfg::unified
