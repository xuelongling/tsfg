// SPDX-License-Identifier: MIT
#include "bc-builder.h"
#include "../ecs-v4-accumulate.h"
#include "coro-liveness.h"
#include "ecs-v3-lower.h"
#include "spirv/spirv-bindless-v3.h"
#include "value-types-lower.h"

namespace tsfg::unified::bc {

void pushU8(std::vector<uint8_t> &buf, uint8_t v) { buf.push_back(v); }
void pushU16(std::vector<uint8_t> &buf, uint16_t v) {
  buf.push_back(static_cast<uint8_t>(v & 0xFF));
  buf.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
}
void pushU32(std::vector<uint8_t> &buf, uint32_t v) {
  for (int i = 0; i < 4; ++i) buf.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
}
void pushI32(std::vector<uint8_t> &buf, int32_t v) { pushU32(buf, static_cast<uint32_t>(v)); }
void pushU64(std::vector<uint8_t> &buf, uint64_t v) {
  for (int i = 0; i < 8; ++i) buf.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
}
void pushBytes(std::vector<uint8_t> &buf, const void *p, size_t n) {
  const auto *b = static_cast<const uint8_t *>(p);
  buf.insert(buf.end(), b, b + n);
}

int32_t flatConvScalarCode(llvm::StringRef dstType, llvm::StringRef srcType, llvm::StringRef convKind) {
  // Exact flat `ConvCode` enum matching `runtime/tsfg-bytecode.zig:112-139` (0..25).
  if (convKind == "wrap") {
    if (dstType == "i8") return 10;
    if (dstType == "i16") return 11;
    if (dstType == "i32") return 12;
    if (dstType == "i64" || dstType == "isize") return 13;
    if (dstType == "u8") return 14;
    if (dstType == "u16") return 15;
    if (dstType == "u32") return 16;
    if (dstType == "u64" || dstType == "usize") return 17;
    return 12;
  }
  if (convKind == "reinterpret") {
    if (srcType == "f32" && dstType == "u32") return 18;
    if (srcType == "u32" && dstType == "f32") return 19;
    if (srcType == "f64" && dstType == "u64") return 20;
    if (srcType == "u64" && dstType == "f64") return 21;
    if (srcType == "f32" && dstType == "i32") return 22;
    if (srcType == "i32" && dstType == "f32") return 23;
    if (srcType == "f64" && dstType == "i64") return 24;
    if (srcType == "i64" && dstType == "f64") return 25;
    if (dstType == "u32") return 18;
    if (dstType == "f32") return (srcType == "i32") ? 23 : 19;
    if (dstType == "u64") return 20;
    if (dstType == "f64") return (srcType == "i64") ? 25 : 21;
    if (dstType == "i32") return 22;
    if (dstType == "i64") return 24;
    return 18;
  }
  // Checked conversions (0..9)
  if (dstType == "i8") return 0;
  if (dstType == "i16") return 1;
  if (dstType == "i32") return 2;
  if (dstType == "i64" || dstType == "isize") return 3;
  if (dstType == "u8") return 4;
  if (dstType == "u16") return 5;
  if (dstType == "u32") return 6;
  if (dstType == "u64" || dstType == "usize") return 7;
  if (dstType == "f32") return 8;
  return 9; // checked_to_f64
}

int mathUnaryId(llvm::StringRef op) {
  if (op == "abs") return 0;
  if (op == "floor") return 1;
  if (op == "ceil") return 2;
  if (op == "round") return 3;
  if (op == "trunc") return 4;
  if (op == "sqrt") return 5;
  if (op == "sin") return 6;
  if (op == "cos") return 7;
  if (op == "tan") return 8;
  if (op == "exp") return 9;
  if (op == "log") return 10;
  if (op == "clz32") return 11;
  if (op == "isNaN" || op == "Number.isNaN") return 12;
  if (op == "isFinite" || op == "Number.isFinite") return 13;
  if (op == "Number.isInteger") return 14;
  return -1;
}

int mathBinaryId(llvm::StringRef op) {
  if (op == "min") return 0;
  if (op == "max") return 1;
  if (op == "pow") return 2;
  if (op == "atan2") return 3;
  if (op == "imul") return 4;
  return -1;
}

int32_t intWrapImmForType(llvm::StringRef t) {
  if (t == "i8") return 8;
  if (t == "u8") return -8;
  if (t == "i16") return 16;
  if (t == "u16") return -16;
  return 0;
}

std::vector<llvm::StringRef> splitUnionArms(llvm::StringRef t) {
  std::vector<llvm::StringRef> out;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= t.size(); ++i) {
    if (i < t.size()) {
      char c = t[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && t[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') depth--;
      else if (c == '|' && depth == 0) {
        auto part = t.slice(start, i).trim();
        if (!part.empty()) out.push_back(part);
        start = i + 1;
      }
    } else {
      auto part = t.slice(start, i).trim();
      if (!part.empty()) out.push_back(part);
    }
  }
  return out;
}

bool isFloat32Or64Arm(llvm::StringRef t) {
  return t == "f64" || t == "number" || t == "f32" || t == "f16";
}

bool isInt32OrSubArm(llvm::StringRef t) {
  return t == "i32" || t == "i16" || t == "i8" || t == "u32" || t == "u16" || t == "u8";
}

bool isSmallNumericArm(llvm::StringRef t) {
  return isFloat32Or64Arm(t) || isInt32OrSubArm(t);
}

bool isDynamicTypeStr(llvm::StringRef t) {
  return t.empty() || t == "unknown" || t == "any";
}

bool isAllSmallNumericType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return false;
  auto arms = splitUnionArms(t);
  if (arms.empty()) return false;
  for (auto a : arms) {
    if (!isSmallNumericArm(a)) return false;
  }
  return true;
}

bool mayContainSmallNumeric(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (isSmallNumericArm(a) || isDynamicTypeStr(a)) return true;
  }
  return false;
}

bool isTupleTypeStr(llvm::StringRef t) {
  t.consume_front("ro:");
  return t.starts_with("[") && t.ends_with("]");
}

bool isArrayLikeTypeStr(llvm::StringRef t) {
  t.consume_front("ro:");
  return isArrayType(t) || isTupleTypeStr(t);
}

bool isStaticPureArrayType(llvm::StringRef t) {
  if (isDynamicTypeStr(t) || isUnionType(t)) return false;
  return isArrayLikeTypeStr(t);
}

bool mayContainArrayType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (isArrayLikeTypeStr(a) || isDynamicTypeStr(a)) return true;
  }
  return false;
}

bool mayBeUndefinedType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (a == "undefined" || a == "void" || isDynamicTypeStr(a)) return true;
  }
  return false;
}

bool mayBeNullishType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (a == "undefined" || a == "null" || a == "void" || isDynamicTypeStr(a)) return true;
  }
  return false;
}

static llvm::StringRef stripBalancedOuterParensBc(llvm::StringRef x) {
  x = x.trim();
  while (x.size() >= 2 && x.front() == '(' && x.back() == ')') {
    int d = 0;
    bool wrapsAll = true;
    for (size_t i = 0; i + 1 < x.size(); ++i) {
      if (x[i] == '(') d++;
      else if (x[i] == ')') {
        d--;
        if (d == 0) { wrapsAll = false; break; }
      }
    }
    if (!wrapsAll || d != 1) break;
    x = x.slice(1, x.size() - 1).trim();
  }
  return x;
}

std::string unwrapArrayElemType(llvm::StringRef rawType) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = stripBalancedOuterParensBc(s);
  t.consume_front("ro:");
  t = stripBalancedOuterParensBc(t);
  if (t.starts_with("Array<") && t.ends_with(">")) return stripBalancedOuterParensBc(t.slice(6, t.size() - 1)).str();
  if (t.starts_with("ReadonlyArray<") && t.ends_with(">")) return stripBalancedOuterParensBc(t.slice(14, t.size() - 1)).str();
  if (t.ends_with("[]")) return stripBalancedOuterParensBc(t.drop_back(2)).str();
  return "";
}

int32_t arrayFastKindForElemTypeBc(llvm::StringRef elemTy, const HirProgram &prog) {
  llvm::StringRef t = stripBalancedOuterParensBc(elemTy);
  int32_t pk = packedArrayKindForElemType(t);
  if (pk != 0) return pk;
  if (t.empty() || isDynamicTypeStr(t)) return 0;
  bool sawClassRef = false;
  for (auto arm : splitUnionArms(t)) {
    arm = stripBalancedOuterParensBc(arm);
    if (arm.empty() || isDynamicTypeStr(arm)) return 0;
    if (arm == "null") continue;
    if (arm == "undefined" || arm == "void" || arm == "string" || arm == "bool" || arm == "boolean" ||
        arm == "number" || arm == "f64" || arm == "f32" || arm == "f16" ||
        arm == "i32" || arm == "u32" || arm == "i64" || arm == "u64" ||
        arm == "i16" || arm == "u16" || arm == "i8" || arm == "u8" ||
        arm == "isize" || arm == "usize" || arm == "Vec2f" || arm == "Vec3f" ||
        arm == "Vec4f" || arm == "Quatf" || arm == "Mat4f" ||
        arm == "ByteReader" || arm == "ByteWriter" ||
        isArrayLikeTypeStr(arm) || isMapType(arm) || isSetType(arm) ||
        isSpanType(arm) || isScratchSpanType(arm) || isFunctionType(arm)) {
      return 0;
    }
    const HirTypeDecl *td = prog.findType(arm);
    if (!td) {
      size_t lt = arm.find('<');
      if (lt != llvm::StringRef::npos && arm.ends_with(">")) {
        td = prog.findType(arm.slice(0, lt).trim());
      }
    }
    if (!td) return 0;
    if (td->kind == "class") {
      sawClassRef = true;
      continue;
    }
    if (td->kind == "interface" && !td->implementingClasses.empty()) {
      bool allClass = true;
      for (const auto &implId : td->implementingClasses) {
        const HirTypeDecl *implTd = prog.findType(implId);
        if (!implTd || implTd->kind != "class") { allClass = false; break; }
      }
      if (allClass) {
        sawClassRef = true;
        continue;
      }
    }
    return 0;
  }
  return sawClassRef ? 12 : 0;
}

int numericTagBucket(llvm::StringRef t) {
  if (t == "i32" || t == "i16" || t == "i8") return 1;
  if (t == "u32" || t == "u16" || t == "u8") return 2;
  if (t == "f32" || t == "f16") return 3;
  if (t == "f64" || t == "number") return 4;
  return 0;
}

bool needsMixedNumericEq(llvm::StringRef lhsTy, llvm::StringRef rhsTy) {
  if (!mayContainSmallNumeric(lhsTy) || !mayContainSmallNumeric(rhsTy)) return false;
  if (!isDynamicTypeStr(lhsTy) && !isUnionType(lhsTy) &&
      !isDynamicTypeStr(rhsTy) && !isUnionType(rhsTy)) {
    int lb = numericTagBucket(lhsTy);
    int rb = numericTagBucket(rhsTy);
    if (lb != 0 && lb == rb) return false;
  }
  return true;
}

uint16_t parseFnSigParamCount(llvm::StringRef sig, uint16_t fallback) {
  sig = sig.trim();
  if (sig.starts_with("fn(")) {
    int depth = 0;
    size_t closeIdx = llvm::StringRef::npos;
    for (size_t i = 2; i < sig.size(); ++i) {
      char c = sig[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && sig[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') {
        depth--;
        if (depth == 0 && c == ')') {
          closeIdx = i;
          break;
        }
      }
    }
    if (closeIdx != llvm::StringRef::npos) {
      llvm::StringRef inner = sig.slice(3, closeIdx).trim();
      if (inner.empty()) return 0;
      uint16_t count = 1;
      int d = 0;
      for (size_t i = 0; i < inner.size(); ++i) {
        char c = inner[i];
        if (c == '<' || c == '(' || c == '[') d++;
        else if (c == '>') {
          if (!(i > 0 && inner[i - 1] == '-')) d--;
        } else if (c == ')' || c == ']') d--;
        else if (c == ',' && d == 0) count++;
      }
      return count;
    }
  }
  return fallback;
}

uint16_t resolveCallbackArity(const HirExpr *cbExpr, const HirProgram &prog,
                              uint16_t defaultArity, uint16_t maxArity) {
  uint16_t arity = defaultArity;
  if (cbExpr) {
    if ((cbExpr->kind == "closure" || cbExpr->kind == "fn_ref") && !cbExpr->target.empty()) {
      if (const auto *tfn = prog.findFunction(cbExpr->target)) {
        arity = static_cast<uint16_t>(tfn->params.size());
      }
    } else if (!cbExpr->type.empty()) {
      std::string stripped = stripNullish(cbExpr->type);
      arity = parseFnSigParamCount(stripped, defaultArity);
    }
  }
  return std::min<uint16_t>(arity, maxArity);
}

// Strict fuel-stripped CFG verifier matching `tsfg-bytecode.zig` soundness rules!
bool verifyCompiledFn(const RawFn &fn, uint32_t wireVer, uint32_t totalFns, uint32_t strPoolSize, std::string &errOut) {
  if (fn.ops.empty()) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' has zero instructions";
    return false;
  }
  if (fn.ops[0].op != OP_FUEL || fn.ops[0].a != 1) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' missing entry fuel at PC 0";
    return false;
  }
  if (fn.regCount == 0 || fn.regCount > 512) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' register count out of bounds: " + std::to_string(fn.regCount);
    return false;
  }
  const uint8_t maxOp = (wireVer >= 3) ? 195 : 105;
  const uint32_t n = static_cast<uint32_t>(fn.ops.size());
  for (uint32_t pc = 0; pc < n; ++pc) {
    const auto &ins = fn.ops[pc];
    if (ins.op > maxOp || ins.op == 8 || ins.op == 9) {
      errOut = "[unified-bc-verify] function '" + fn.name + "' opcode " + std::to_string(ins.op) +
               " exceeds wire version " + std::to_string(wireVer);
      return false;
    }
    if (ins.op == OP_ECS_CHUNK_LEN) {
      if (ins.dst >= fn.regCount || ins.a >= fn.regCount || ins.b != 0 || ins.imm32 != 0) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid ecs_chunk_len at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (isVcolOpcode(ins.op)) {
      const uint32_t immU = static_cast<uint32_t>(ins.imm32);
      if (ins.a >= fn.regCount || (ins.dst & kVcolDstReservedMask) != 0 || (immU & kVcolImmReservedMask) != 0) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid vcol_* operands at pc=" + std::to_string(pc);
        return false;
      }
      if (ins.op == OP_VCOL_SCALE_ADD_F32) {
        if (ins.b >= fn.regCount) {
          errOut = "[unified-bc-verify] function '" + fn.name + "' invalid vcol_scale_add_f32 scalar reg at pc=" + std::to_string(pc);
          return false;
        }
      } else if (ins.op == OP_VCOL_MUL_ADD_F32) {
        if (ins.b != 0xFFFF) {
          errOut = "[unified-bc-verify] function '" + fn.name + "' invalid vcol_mul_add_f32 b operand at pc=" + std::to_string(pc);
          return false;
        }
      } else if (ins.b != 0xFFFF) {
        if (ins.b >= fn.regCount || (immU >> 16) != 0) {
          errOut = "[unified-bc-verify] function '" + fn.name + "' invalid vcol_* scalar operand at pc=" + std::to_string(pc);
          return false;
        }
      }
    }
    if (ins.op == OP_CONV_SCALAR && (ins.imm32 < 0 || ins.imm32 > 25)) {
      errOut = "[unified-bc-verify] function '" + fn.name + "' conv_scalar ConvCode out of 0..25 range: " +
               std::to_string(ins.imm32);
      return false;
    }
    if (ins.op == OP_BR || ins.op == OP_COND_BR) {
      if (ins.imm32 < 0 || static_cast<uint32_t>(ins.imm32) >= n) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid jump target at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_GUARD_FN_ID) {
      if (ins.dst >= n || ins.b > 3) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid guard_fn_id at pc=" + std::to_string(pc);
        return false;
      }
      if ((ins.b == GUARD_CLOSURE_FN_ID || ins.b == GUARD_DIRECT_FN_UNPATCHED) &&
          (ins.imm32 < 0 || static_cast<uint32_t>(ins.imm32) >= totalFns)) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid guard_fn_id target fn at pc=" + std::to_string(pc);
        return false;
      }
      if (ins.a != 0xFFFF && ins.a >= fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid guard_fn_id reg at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_GUARD_SHAPE) {
      if (ins.dst >= n || ins.a >= fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid guard_shape at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_MACRO_ARITH_I32) {
      if (ins.dst >= fn.regCount || ins.a >= fn.regCount || ins.b >= fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid macro_arith_i32 reg at pc=" + std::to_string(pc);
        return false;
      }
      uint8_t sub = unpackMacroSub(ins.imm32);
      if ((sub == MACRO_MADD_I32 || sub == MACRO_MSUB_I32 ||
           sub == MACRO_SHL_ADD_I32 || sub == MACRO_CLAMP_I32) &&
          unpackMacroRegC(ins.imm32) >= fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid macro_arith_i32 regC at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_MACRO_BRANCH_LOOP) {
      if (ins.dst >= n || ins.a >= fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid macro_branch_loop at pc=" + std::to_string(pc);
        return false;
      }
      if (unpackMacroSub(ins.imm32) != MACRO_BR_IF_LT_IMM_I32 && ins.b >= fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid macro_branch_loop regB at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_CALL_DIRECT || ins.op == OP_CALL_METHOD || ins.op == OP_CALL_HOT) {
      if (ins.imm32 < 0 || static_cast<uint32_t>(ins.imm32) >= totalFns) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid call target at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_CALL_HOST) {
      if (ins.imm32 < 0 || static_cast<uint32_t>(ins.imm32) >= strPoolSize) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid call_host string index at pc=" + std::to_string(pc);
        return false;
      }
      if (static_cast<uint32_t>(ins.a) + static_cast<uint32_t>(ins.b) > fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' call_host arg range exceeds regCount at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_SCRATCH_WRITE) {
      if (ins.imm32 < 0 || ins.imm32 > 15 || ins.b != 3 ||
          static_cast<uint32_t>(ins.a) + 3u > fn.regCount) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid scratch_write at pc=" + std::to_string(pc);
        return false;
      }
    }
  }
  uint8_t lastOp = fn.ops.back().op;
  if (lastOp != OP_RET && lastOp != OP_THROW_EXC && lastOp != OP_UNREACHABLE_TRAP && lastOp != OP_BR) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' is unterminated";
    return false;
  }
  for (const auto &h : fn.handlers) {
    if (h.tryStart >= h.tryEnd || h.tryEnd > n || h.handlerPc >= n) {
      errOut = "[unified-bc-verify] function '" + fn.name + "' invalid exception handler bounds";
      return false;
    }
  }

  // Fuel-stripped 3-color DFS cycle check (rejects ANY cycle lacking a loop OP_FUEL instruction!).
  auto isLoopFuelCut = [](const RawOp &op) {
    return (op.op == OP_FUEL && op.a == 2) ||
           (op.op == OP_MACRO_BRANCH_LOOP && unpackMacroSub(op.imm32) == MACRO_FUEL_INC_LT_BR_I32);
  };
  std::vector<uint8_t> color(n, 0); // 0=unvisited, 1=visiting, 2=done
  std::vector<std::pair<uint32_t, uint32_t>> stack;
  for (uint32_t start = 0; start < n; ++start) {
    if (color[start] != 0 || isLoopFuelCut(fn.ops[start])) continue;
    stack.push_back({start, 0});
    color[start] = 1;
    while (!stack.empty()) {
      auto &[u, step] = stack.back();
      const auto &ins = fn.ops[u];
      uint32_t succs[2];
      uint32_t sc = 0;
      if (ins.op == OP_RET || ins.op == OP_THROW_EXC || ins.op == OP_UNREACHABLE_TRAP) {
        sc = 0;
      } else if (ins.op == OP_BR) {
        succs[sc++] = static_cast<uint32_t>(ins.imm32);
      } else if (ins.op == OP_COND_BR) {
        succs[sc++] = static_cast<uint32_t>(ins.imm32);
        if (u + 1 < n) succs[sc++] = u + 1;
      } else if (ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE || ins.op == OP_MACRO_BRANCH_LOOP) {
        succs[sc++] = static_cast<uint32_t>(ins.dst);
        if (u + 1 < n) succs[sc++] = u + 1;
      } else {
        if (u + 1 < n) succs[sc++] = u + 1;
      }
      if (step < sc) {
        uint32_t v = succs[step++];
        if (isLoopFuelCut(fn.ops[v])) continue; // loop fuel edge cuts cycles!
        if (color[v] == 1) {
          errOut = "[unified-bc-verify] function '" + fn.name + "' contains unmetered CFG cycle at pc=" + std::to_string(v);
          return false;
        }
        if (color[v] == 0) {
          color[v] = 1;
          stack.push_back({v, 0});
        }
      } else {
        color[u] = 2;
        stack.pop_back();
      }
    }
  }
  return true;
}

namespace {

struct FieldLayoutMetrics {
  uint64_t size = 8;
  uint64_t align = 8;
};

FieldLayoutMetrics computeTypeSizeAlign(llvm::StringRef rawType, const HirProgram &prog,
                                        std::set<std::string> &visiting) {
  std::string stripped = stripNullish(rawType);
  llvm::StringRef t = llvm::StringRef(stripped).trim();
  if (!t.consume_front("ro:deep:")) t.consume_front("ro:");
  t = t.trim();
  if (t == "bool" || t == "boolean" || t == "i8" || t == "u8") return {1, 1};
  if (t == "i16" || t == "u16" || t == "f16") return {2, 2};
  if (t == "i32" || t == "u32" || t == "f32" || t == "fx32") return {4, 4};
  if (t == "i64" || t == "u64" || t == "f64" || t == "number" || t == "isize" || t == "usize" || t == "fx64") return {8, 8};
  if (t == "Vec2f" || t == "Vec2fx") return {8, 4};
  if (t == "Vec3f" || t == "Vec3fx") return {12, 4};
  if (t == "Vec4f" || t == "Quatf") return {16, 4};
  if (t == "Pcg32" || t == "Xoroshiro128Plus") return {16, 8};
  if (t == "Mat4f") return {64, 4};
  if (isHandleType(t)) return {8, 4};
  if (isSpanType(t) || isStringViewType(t)) return {16, 8};
  {
    std::string faElem;
    int64_t faLen = 0;
    bool faValid = false;
    if (parseFixedArrayRaw(t, faElem, faLen, faValid) && faValid && faLen >= 1 && faLen <= 65536) {
      auto em = computeTypeSizeAlign(faElem, prog, visiting);
      return {alignUpU64(em.size, em.align) * static_cast<uint64_t>(faLen), em.align};
    }
  }

  if (const HirTypeDecl *nested = prog.findType(t)) {
    const bool isStructLike = (nested->kind == "component" || nested->kind == "value" ||
                               nested->kind == "struct" || nested->kind == "struct_lit" ||
                               nested->kind == "interface" || nested->isAbi);
    if (isStructLike) {
      std::string key = !nested->id.empty() ? nested->id : nested->name;
      if (!key.empty() && !visiting.count(key)) {
        visiting.insert(key);
        uint64_t cursor = 0;
        uint64_t maxAlign = 1;
        for (const auto &f : nested->fields) {
          if (f.isStatic) continue;
          auto fm = computeTypeSizeAlign(f.type, prog, visiting);
          cursor = alignUpU64(cursor, fm.align);
          cursor += fm.size;
          if (fm.align > maxAlign) maxAlign = fm.align;
        }
        visiting.erase(key);
        return {alignUpU64(cursor, maxAlign), maxAlign};
      }
    }
  }
  return {8, 8};
}

std::optional<llvm::json::Value> extractConstDefaultJson(const HirExpr *expr, llvm::StringRef fieldType,
                                                         bool negate = false) {
  if (!expr) return std::nullopt;
  if (expr->kind == "convert" || expr->kind == "cast" || expr->kind == "non_null") {
    return extractConstDefaultJson(expr->left.get(), fieldType, negate);
  }
  if (expr->kind == "unary" && expr->op == "-") {
    return extractConstDefaultJson(expr->left.get(), fieldType, !negate);
  }
  if (expr->kind == "unary" && expr->op == "+") {
    return extractConstDefaultJson(expr->left.get(), fieldType, negate);
  }
  if (expr->kind == "bool_lit") {
    if (negate) return std::nullopt;
    return llvm::json::Value(expr->boolVal);
  }
  if (expr->kind == "int_lit") {
    llvm::StringRef raw = llvm::StringRef(expr->intVal).trim();
    bool litNeg = false;
    if (raw.consume_front("-")) litNeg = true;
    else raw.consume_front("+");
    const bool effNeg = (litNeg != negate);
    uint64_t mag = 0;
    if (raw.empty() || raw.getAsInteger(0, mag)) {
      mag = parseUint64Val(raw);
    }
    if (effNeg) {
      if (mag > (1ULL << 63)) return std::nullopt;
      if (mag == (1ULL << 63)) return llvm::json::Value(static_cast<int64_t>(INT64_MIN));
      return llvm::json::Value(-static_cast<int64_t>(mag));
    }
    if (mag <= static_cast<uint64_t>(INT64_MAX)) {
      return llvm::json::Value(static_cast<int64_t>(mag));
    }
    // Emit canonical lossless decimal string for u64 defaults > INT64_MAX (avoids IEEE-754 double rounding).
    return llvm::json::Value(std::to_string(mag));
  }
  if (expr->kind == "float_lit") {
    double d = 0.0;
    if (expr->type == "f32" && expr->floatBits.size() == 8) {
      const uint32_t bits = parseFloat32Bits(*expr);
      float fv = 0.0f;
      std::memcpy(&fv, &bits, sizeof(fv));
      d = static_cast<double>(fv);
    } else {
      const uint64_t bits = parseFloat64Bits(*expr);
      std::memcpy(&d, &bits, sizeof(d));
    }
    if (negate) d = -d;
    if (!std::isfinite(d)) return std::nullopt;
    if (d == 0.0) return llvm::json::Value(static_cast<int64_t>(0));
    if (std::trunc(d) == d && std::abs(d) <= 9007199254740991.0) {
      return llvm::json::Value(static_cast<int64_t>(d));
    }
    return llvm::json::Value(d);
  }
  if (expr->kind == "string_lit") {
    if (negate) return std::nullopt;
    return llvm::json::Value(expr->strVal);
  }
  return std::nullopt;
}

llvm::json::Object buildTypeDescriptorObj(const HirTypeDecl &td, const HirProgram &prog,
                                           const ValueTypesModuleInfo *vtInfo,
                                           DodLayoutSummary *dodOut = nullptr) {
  std::set<std::string> visiting;
  const std::string effectiveId = !td.id.empty() ? td.id : td.name;
  if (!effectiveId.empty()) visiting.insert(effectiveId);

  llvm::json::Array fieldsArr;
  llvm::json::Array hashFieldsArr;
  uint64_t cursor = 0;
  uint64_t rawBytes = 0;
  uint64_t maxAlign = 1;
  int64_t fieldIdx = 0;

  for (const auto &f : td.fields) {
    if (f.isStatic) continue;
    const FixedArrayLayoutMeta *faMeta = (vtInfo && !vtInfo->empty())
                                             ? findFieldFixedArray(effectiveId, f.name, f.type, *vtInfo)
                                             : nullptr;
    uint64_t fSize = 0;
    uint64_t fAlign = 1;
    std::string emittedType = f.type;
    if (faMeta) {
      fSize = faMeta->byteSize;
      fAlign = std::min<uint32_t>(std::max<uint32_t>(faMeta->alignBytes, 1u), 16u);
      emittedType = "fixed_blob";
    } else {
      const auto fm = computeTypeSizeAlign(f.type, prog, visiting);
      fSize = fm.size;
      fAlign = fm.align;
    }
    cursor = alignUpU64(cursor, fAlign);
    const uint64_t off = cursor;
    cursor += fSize;
    rawBytes += fSize;
    if (fAlign > maxAlign) maxAlign = fAlign;

    llvm::json::Object fobj{
        {"align", static_cast<int64_t>(fAlign)},
        {"fieldIndex", fieldIdx},
        {"name", f.name},
        {"offset", static_cast<int64_t>(off)},
        {"optional", f.optional},
        {"readonly", f.readonly},
        {"size", static_cast<int64_t>(fSize)},
        {"type", emittedType},
    };
    if (faMeta) {
      enrichFieldJsonWithValueTypes(fobj, effectiveId, f.name, f.type, *vtInfo);
    }
    if (f.netSync || f.hasNetBits || f.hasNetQuantize) {
      fobj["netSync"] = true;
      if (f.hasNetBits) fobj["netBits"] = static_cast<int64_t>(f.netBits);
      if (f.hasNetQuantize) {
        fobj["quantMin"] = f.quantMin;
        fobj["quantMax"] = f.quantMax;
        fobj["quantStep"] = f.quantStep;
      }
    }
    llvm::json::Object hfobj{
        {"align", static_cast<int64_t>(fAlign)},
        {"name", f.name},
        {"offset", static_cast<int64_t>(off)},
        {"optional", f.optional},
        {"size", static_cast<int64_t>(fSize)},
        {"type", emittedType},
    };
    if (!faMeta) {
      if (auto defv = extractConstDefaultJson(f.defaultVal.get(), f.type)) {
        if (auto defvCopy = extractConstDefaultJson(f.defaultVal.get(), f.type)) {
          hfobj["defaultVal"] = std::move(*defvCopy);
        }
        fobj["defaultVal"] = std::move(*defv);
      }
    }
    fieldsArr.push_back(std::move(fobj));
    hashFieldsArr.push_back(std::move(hfobj));
    ++fieldIdx;
  }

  const uint64_t stride = alignUpU64(cursor, maxAlign);
  const bool isComponent = (td.kind == "component");
  const llvm::json::Value schemaBasis = llvm::json::Object{
      {"align", static_cast<int64_t>(maxAlign)},
      {"fields", std::move(hashFieldsArr)},
      {"isComponent", isComponent},
      {"kind", td.kind},
      {"name", td.name},
      {"size", static_cast<int64_t>(stride)},
      {"stride", static_cast<int64_t>(stride)},
  };
  const std::string schemaHash = sha256Prefixed(canonicalJson(schemaBasis));
  const std::string effectiveLayoutHash = !td.layoutHash.empty() ? td.layoutHash : schemaHash;

  llvm::json::Object obj{
      {"align", static_cast<int64_t>(maxAlign)},
      {"fields", std::move(fieldsArr)},
      {"id", effectiveId},
      {"isAbi", td.isAbi},
      {"isComponent", isComponent},
      {"kind", td.kind},
      {"layoutHash", effectiveLayoutHash},
      {"name", td.name},
      {"numericTypeId", static_cast<int64_t>(td.numericTypeId)},
      {"schemaHash", schemaHash},
      {"size", static_cast<int64_t>(stride)},
      {"stride", static_cast<int64_t>(stride)},
  };
  if (isComponent) {
    obj["componentId"] = effectiveId;
  }
  if (dodOut) {
    dodOut->byteSize = stride;
    dodOut->alignment = maxAlign;
    dodOut->paddingBytes = stride >= rawBytes ? (stride - rawBytes) : 0;
    dodOut->soaCols = static_cast<uint64_t>(fieldIdx);
  }
  return obj;
}

} // namespace

std::pair<uint64_t, uint64_t> computeTypeSizeAlignPair(llvm::StringRef rawType, const HirProgram &prog,
                                                       std::set<std::string> &visiting) {
  auto fm = computeTypeSizeAlign(rawType, prog, visiting);
  return {fm.size, fm.align};
}

bool emitUnifiedBytecodeImpl(const HirProgram &prog, const VerifiedEffects &effects,
                         const BytecodeEmitOptions &opts, BytecodeEmitResult &out,
                         std::string &errorOut) {
  (void)effects;
  ModuleCompiler mc(prog, opts);
  if (mc.totalGlobals > 65535u) {
    errorOut = "[unified-bc-globals] module global slot count " + std::to_string(mc.totalGlobals) +
               " exceeds 16-bit limit (65535)";
    return false;
  }
  const uint32_t wireVer = (opts.wireVersion == 2) ? 2u : 3u;

  std::vector<RawFn> compiledFns;
  compiledFns.reserve(prog.functions.size());
  for (const auto &fn : prog.functions) {
    FnCompiler fc(mc, fn);
    if (!fc.compile()) {
      errorOut = fc.error;
      return false;
    }
    compiledFns.push_back(std::move(fc.out));
  }

  for (const auto &rf : compiledFns) {
    if (!verifyCompiledFn(rf, wireVer, static_cast<uint32_t>(compiledFns.size()),
                          static_cast<uint32_t>(mc.strPool.size()), errorOut)) {
      return false;
    }
  }

  // Compute canonical hashes
  std::array<uint8_t, 32> modId = digestOrHash32(opts.moduleIdOverride.empty() ? prog.rootFile : opts.moduleIdOverride);
  std::array<uint8_t, 32> abiH = digestOrHash32(opts.abiHashOverride.empty() ? prog.abiHash : opts.abiHashOverride);
  std::array<uint8_t, 32> schemaH =
      digestOrHash32(opts.staticSchemaHashOverride.empty() ? prog.staticSchemaHash : opts.staticSchemaHashOverride);

  // Serialize payload
  std::vector<uint8_t> payload;
  payload.reserve(4096);
  pushBytes(payload, modId.data(), 32);
  pushBytes(payload, abiH.data(), 32);
  pushBytes(payload, schemaH.data(), 32);
  pushU64(payload, opts.codeVersion);
  pushU16(payload, static_cast<uint16_t>(mc.totalGlobals));
  pushU16(payload, 0); // required_capabilities_count

  // const_pool_f64
  pushU16(payload, static_cast<uint16_t>(mc.f64Pool.size()));
  for (uint64_t bits : mc.f64Pool) pushU64(payload, bits);

  // const_pool_str (present in v2 and v3)
  pushU16(payload, static_cast<uint16_t>(mc.strPool.size()));
  for (const auto &s : mc.strPool) {
    pushU32(payload, static_cast<uint32_t>(s.size()));
    for (uint16_t cu : s) pushU16(payload, cu);
  }

  // v3 extension: type_table before functions (frozen contract §2)
  if (wireVer >= 3) {
    pushU16(payload, static_cast<uint16_t>(mc.typeTable.size()));
    for (const auto &te : mc.typeTable) {
      pushU32(payload, te.numericTypeId);
      pushU8(payload, te.kind);
      pushU16(payload, te.scalarFields);
      pushU16(payload, te.refFields);
      pushU16(payload, static_cast<uint16_t>(te.vtableFnIndices.size()));
      for (uint32_t idx : te.vtableFnIndices) pushU32(payload, idx);
    }
  }

  // functions (exact wire layout matching `runtime/tsfg-bytecode.zig:565-577`)
  pushU16(payload, static_cast<uint16_t>(compiledFns.size()));
  for (const auto &f : compiledFns) {
    pushBytes(payload, f.functionId.data(), 32);
    pushU16(payload, f.paramCount);
    pushU16(payload, f.regCount);
    pushU64(payload, f.refRegMask);
    if (wireVer >= 3) {
      pushU8(payload, f.isExported ? 1 : 0);
      pushU16(payload, static_cast<uint16_t>(f.name.size()));
      pushBytes(payload, f.name.data(), f.name.size());
      pushBytes(payload, f.sigHash.data(), 32);
      pushBytes(payload, f.effectHash.data(), 32);
      pushBytes(payload, f.captureLayoutHash.data(), 32);
    }
    pushU16(payload, static_cast<uint16_t>(f.handlers.size()));
    for (const auto &h : f.handlers) {
      pushU32(payload, h.tryStart);
      pushU32(payload, h.tryEnd);
      pushU32(payload, h.handlerPc);
      pushU8(payload, h.isFinally ? 1 : 0);
    }
    pushU32(payload, static_cast<uint32_t>(f.ops.size()));
    for (const auto &op : f.ops) {
      pushU8(payload, op.op);
      pushU8(payload, 0);
      pushU16(payload, op.dst);
      pushU16(payload, op.a);
      pushU16(payload, op.b);
      pushI32(payload, op.imm32);
      pushU32(payload, op.start);
      pushU32(payload, op.end);
    }
  }

  // Optional trailing v3 debug line table section (`TSFGDBG1`, backward-compatible with v3).
  if (wireVer >= 3 && !mc.debugFiles.empty()) {
    pushBytes(payload, "TSFGDBG1", 8);
    pushU16(payload, static_cast<uint16_t>(mc.debugFiles.size()));
    for (const auto &df : mc.debugFiles) {
      uint16_t flen = static_cast<uint16_t>(std::min<size_t>(df.size(), 65535u));
      pushU16(payload, flen);
      pushBytes(payload, df.data(), flen);
    }
    pushU16(payload, static_cast<uint16_t>(compiledFns.size()));
    struct DbgEntry {
      uint32_t pc;
      uint16_t fileId;
      uint32_t line;
      uint32_t col;
    };
    std::vector<DbgEntry> entries;
    for (const auto &f : compiledFns) {
      entries.clear();
      uint16_t prevFid = 0xFFFF;
      uint32_t prevLine = 0;
      uint32_t prevCol = 0;
      for (uint32_t pc = 0; pc < static_cast<uint32_t>(f.ops.size()); ++pc) {
        const auto &op = f.ops[pc];
        if (op.debugFileId == 0xFFFF || op.debugLine == 0) continue;
        if (entries.empty() || op.debugFileId != prevFid || op.debugLine != prevLine || op.debugCol != prevCol) {
          entries.push_back({pc, op.debugFileId, op.debugLine, op.debugCol});
          prevFid = op.debugFileId;
          prevLine = op.debugLine;
          prevCol = op.debugCol;
        }
      }
      pushU32(payload, static_cast<uint32_t>(entries.size()));
      for (const auto &e : entries) {
        pushU32(payload, e.pc);
        pushU16(payload, e.fileId);
        pushU32(payload, e.line);
        pushU32(payload, e.col);
      }
    }
  }

  auto digest = sha256RawBytes(payload.data(), payload.size());
  uint32_t totalLen = static_cast<uint32_t>(48 + payload.size());

  out.bytes.clear();
  out.bytes.reserve(totalLen);
  pushBytes(out.bytes, "TSFGR05B", 8);
  pushU32(out.bytes, wireVer);
  pushU32(out.bytes, totalLen);
  pushBytes(out.bytes, digest.data(), 32);
  pushBytes(out.bytes, payload.data(), payload.size());
  out.wireVersion = wireVer;

  // Build `.tmeta` JSON sidecar
  llvm::json::Object exportsObj;
  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit != prog.fnIndexById.end()) {
      const auto &hf = prog.functions[fit->second];
      llvm::json::Array pTypes;
      for (const auto &p : hf.params) pTypes.push_back(p.type);
      exportsObj[expName] = llvm::json::Object{
          {"fnIdx", static_cast<int64_t>(fit->second)},
          {"functionId", hf.id},
          {"name", hf.name},
          {"kind", hf.kind},
          {"paramCount", static_cast<int64_t>(hf.params.size())},
          {"paramTypes", std::move(pTypes)},
          {"returnType", hf.returnType},
          {"signatureKey", hf.signatureKey},
          {"signatureHash", hf.signatureHash},
          {"effectHash", hf.effectHash},
          {"captureLayoutHash", hf.captureLayoutHash},
      };
    }
  }

  llvm::json::Array initIndices;
  for (const auto &initId : prog.initOrder) {
    auto fit = prog.fnIndexById.find(initId);
    if (fit != prog.fnIndexById.end()) {
      const auto &cf = compiledFns[fit->second];
      bool isEmptyStub = (cf.ops.size() == 2 && cf.ops[0].op == OP_FUEL && cf.ops[1].op == OP_RET) ||
                         (cf.ops.size() == 3 && cf.ops[0].op == OP_FUEL && cf.ops[1].op == OP_CONST_UNDEF &&
                          cf.ops[2].op == OP_RET);
      if (isEmptyStub) continue;
      initIndices.push_back(static_cast<int64_t>(fit->second));
    }
  }

  llvm::json::Array fnsArr;
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    llvm::json::Array pTypes;
    for (const auto &p : hf.params) pTypes.push_back(p.type);
    llvm::json::Array effs;
    for (const auto &e : hf.effects) effs.push_back(e);
    llvm::json::Array markersArr;
    for (const auto &mk : hf.markers) markersArr.push_back(mk);
    fnsArr.push_back(llvm::json::Object{
        {"index", static_cast<int64_t>(i)},
        {"id", hf.id},
        {"name", hf.name},
        {"kind", hf.kind},
        {"exported", hf.exported},
        {"isAbi", hf.isAbi},
        {"executionTier", hf.isInterpreted() ? "vm" : "aot"},
        {"markers", std::move(markersArr)},
        {"paramCount", static_cast<int64_t>(compiledFns[i].paramCount)},
        {"paramTypes", std::move(pTypes)},
        {"returnType", hf.returnType},
        {"signatureHash", hf.signatureHash},
        {"effectHash", hf.effectHash},
        {"captureLayoutHash", hf.captureLayoutHash},
        {"effects", std::move(effs)},
    });
  }

  llvm::json::Array compArr;
  llvm::json::Array typesArr;
  llvm::json::Array ecsArr;
  llvm::json::Array gpuArr;
  std::vector<const HirTypeDecl *> sortedTypes;
  sortedTypes.reserve(prog.types.size());
  for (const auto &td : prog.types) {
    const bool isEmittedType = (td.kind == "component" || td.kind == "value" ||
                                td.kind == "struct" || td.kind == "struct_lit" || td.isAbi);
    if (isEmittedType) sortedTypes.push_back(&td);
  }
  std::sort(sortedTypes.begin(), sortedTypes.end(), [](const HirTypeDecl *a, const HirTypeDecl *b) {
    if (a->name != b->name) return a->name < b->name;
    return a->id < b->id;
  });
  std::vector<DodLayoutEntry> dodEntries;
  dodEntries.reserve(sortedTypes.size());
  for (const HirTypeDecl *td : sortedTypes) {
    DodLayoutSummary dodSum;
    typesArr.push_back(buildTypeDescriptorObj(*td, prog, opts.valueTypesInfo, &dodSum));
    const char *dodKind = td->isAbi ? "abi_struct"
                          : (td->kind == "component" ? "component"
                             : (td->kind == "value" ? "value" : "struct"));
    dodEntries.push_back({td->name, dodKind, dodSum});
    if (td->kind == "component") {
      compArr.push_back(buildTypeDescriptorObj(*td, prog, opts.valueTypesInfo));
    }
  }
  for (const auto &hf : prog.functions) {
    if (hf.ecsSystem) {
      llvm::json::Array acc;
      for (const auto &a : hf.ecsSystem->accesses) {
        acc.push_back(llvm::json::Object{
            {"component", a.component},
            {"componentId", a.componentId},
            {"access", a.access},
        });
      }
      auto encodeFilters = [](const std::vector<HirEcsFilterComponent> &fs) {
        llvm::json::Array outArr;
        for (const auto &f : fs) {
          llvm::json::Object fo{{"component", f.component}};
          if (!f.componentId.empty()) fo["componentId"] = f.componentId;
          outArr.push_back(std::move(fo));
        }
        return outArr;
      };
      llvm::json::Object sysObj{
          {"name", hf.ecsSystem->name},
          {"functionId", hf.id},
          {"accesses", std::move(acc)},
      };
      if (!hf.ecsSystem->commandParam.empty()) {
        sysObj["commandParam"] = hf.ecsSystem->commandParam;
      }
      if (!hf.ecsSystem->withComponents.empty()) {
        sysObj["withComponents"] = encodeFilters(hf.ecsSystem->withComponents);
      }
      if (!hf.ecsSystem->withoutComponents.empty()) {
        sysObj["withoutComponents"] = encodeFilters(hf.ecsSystem->withoutComponents);
      }
      if (!hf.ecsSystem->changedComponents.empty()) {
        sysObj["changedComponents"] = encodeFilters(hf.ecsSystem->changedComponents);
      }
      if (opts.ecsV3Info && !opts.ecsV3Info->empty()) {
        enrichEcsSystemJson(sysObj, hf.id, *opts.ecsV3Info);
      }
      ecsArr.push_back(std::move(sysObj));
    }
    if (hf.gpuKernel) {
      GpuKernelV3Analysis gkAna;
      std::vector<HirDiagnostic> gkDiags;
      (void)analyzeGpuKernelV3(prog, hf, /*wantWgslTarget=*/false, gkAna, gkDiags);
      gpuArr.push_back(buildTmetaGpuKernelV3Json(hf, *hf.gpuKernel, gkAna));
    }
  }

  llvm::json::Array globalsArr;
  for (const auto &g : prog.globals) {
    globalsArr.push_back(llvm::json::Object{
        {"id", g.id},
        {"name", g.name},
        {"slot", static_cast<int64_t>(g.slotIndex)},
        {"type", g.type},
    });
  }

  llvm::json::Array corosArr;
  if (opts.coroInfo && !opts.coroInfo->empty()) {
    for (const auto &c : opts.coroInfo->coroutines) {
      llvm::json::Array spsArr;
      for (const auto &spMeta : c.suspendPoints) {
        llvm::json::Array lsArr;
        for (const auto &ls : spMeta.liveSlots) {
          lsArr.push_back(llvm::json::Object{
              {"name", ls.name},
              {"slotOffset", static_cast<int64_t>(ls.slotOffset)},
              {"type", ls.type},
          });
        }
        spsArr.push_back(llvm::json::Object{
            {"anchorKey", spMeta.anchorKey},
            {"liveSlots", std::move(lsArr)},
            {"stateId", static_cast<int64_t>(spMeta.stateId)},
        });
      }
      corosArr.push_back(llvm::json::Object{
          {"coroLayoutHash", c.coroLayoutHash},
          {"isValueCoroutine", c.isValueCoroutine},
          {"stateCount", static_cast<int64_t>(c.stateCount)},
          {"stepFnId", c.stepFnId},
          {"suspendPoints", std::move(spsArr)},
      });
    }
  }

  llvm::json::Array functionHashesArr =
      buildFunctionHashesJson(prog, mc.fnNeedsEnvParam, "");

  llvm::json::Object tmetaObj{
      {"family", "tsfg.unified-tmeta"},
      {"schemaVersion", "tsfg.hir.v1"},
      {"bytecodeVersion", static_cast<int64_t>(wireVer)},
      {"bytecodeBytes", static_cast<int64_t>(out.bytes.size())},
      {"bytecodeSha256", sha256Prefixed(llvm::StringRef(reinterpret_cast<const char *>(out.bytes.data()), out.bytes.size()))},
      {"rootFile", prog.rootFile},
      {"target", prog.target},
      {"abiHash", prog.abiHash},
      {"staticSchemaHash", prog.staticSchemaHash},
      {"codeVersion", static_cast<int64_t>(opts.codeVersion)},
      {"globalCount", static_cast<int64_t>(mc.totalGlobals)},
      {"globals", std::move(globalsArr)},
      {"initFnIndices", std::move(initIndices)},
      {"exports", std::move(exportsObj)},
      {"functions", std::move(fnsArr)},
      {"functionHashes", std::move(functionHashesArr)},
      {"components", std::move(compArr)},
      {"types", std::move(typesArr)},
      {"ecsSystems", std::move(ecsArr)},
      {"gpuKernels", std::move(gpuArr)},
  };
  if (!corosArr.empty()) {
    tmetaObj["coroutines"] = std::move(corosArr);
  }
  llvm::json::Array dodLayoutsArr = finalizeDodLayoutsJson(dodEntries, prog, opts.coroInfo);
  if (!dodLayoutsArr.empty()) {
    tmetaObj["dodLayouts"] = std::move(dodLayoutsArr);
  }
  if (opts.ecsV3Info && !opts.ecsV3Info->empty()) {
    tmetaObj["ecsSchedule"] = buildEcsV3ScheduleJson(*opts.ecsV3Info);
  }
  if (opts.ecsV4AccInfo && !opts.ecsV4AccInfo->empty()) {
    tmetaObj["accumulateQueries"] = buildAccumulateQueriesJson(*opts.ecsV4AccInfo);
  }
  if (opts.valueTypesInfo && !opts.valueTypesInfo->empty()) {
    tmetaObj["valueTypes"] = buildValueTypesJson(*opts.valueTypesInfo);
  }
  out.tmetaJson = std::move(tmetaObj);
  return true;
}

} // namespace tsfg::unified::bc
