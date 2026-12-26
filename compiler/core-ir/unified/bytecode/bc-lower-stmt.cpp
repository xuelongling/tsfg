// SPDX-License-Identifier: MIT
#include "bc-builder.h"
#include "bc-lower-vec-scratch.h"
#include "bc-peephole-inline.h"

namespace tsfg::unified::bc {

bool FnCompiler::isPureScalarHirType(llvm::StringRef ty, const HirProgram &prog) {
  (void)prog;
  auto trimmed = ty.trim();
  if (trimmed.empty()) return false;
  auto arms = splitUnionArms(trimmed);
  if (arms.empty()) return false;
  for (auto arm : arms) {
    auto a = arm.trim();
    if (a.empty()) return false;
    if (a == "void" || a == "undefined" || a == "null" || a == "never" ||
        a == "boolean" || a == "bool" || a == "true" || a == "false" ||
        a == "i8" || a == "u8" || a == "i16" || a == "u16" ||
        a == "i32" || a == "u32" || a == "i64" || a == "u64" ||
        a == "isize" || a == "usize" ||
        a == "f16" || a == "f32" || a == "f64" || a == "number" ||
        a == "Vec2f" || a == "Vec3f" || a == "Vec4f" || a == "Quatf" || a == "Mat4f" ||
        a == "ByteReader" || a == "ByteWriter" ||
        a.starts_with("ScratchSpan<") || a.starts_with("ReadScratchSpan<") ||
        a.starts_with("EcsQuery<") || a.starts_with("Query<")) {
      continue;
    }
    // Numeric literal types (e.g., "0", "-1", "3.14") are pure scalars.
    bool isNumLit = !a.empty();
    size_t idx = (a[0] == '-' || a[0] == '+') ? 1 : 0;
    bool hasDigit = false;
    bool hasDot = false;
    for (; idx < a.size(); ++idx) {
      char ch = a[idx];
      if (ch >= '0' && ch <= '9') {
        hasDigit = true;
      } else if (ch == '.' && !hasDot) {
        hasDot = true;
      } else {
        isNumLit = false;
        break;
      }
    }
    if (isNumLit && hasDigit) continue;
    return false;
  }
  return true;
}

bool FnCompiler::opMayProduceManagedRef(uint8_t op) {
  switch (op) {
    case OP_CALL_DIRECT:
    case OP_CALL_METHOD:
    case OP_CALL_HOT:
    case OP_CALL_VTABLE:
    case OP_CALL_INDIRECT:
    case OP_CALL_HOST:
    case OP_MAKE_CLOSURE:
    case OP_GLOBAL_GET:
    case OP_NEW_OBJ:
    case OP_NEW_OBJ_DYN:
    case OP_CLONE_OBJ:
    case OP_FIELD_GET:
    case OP_ARRAY_NEW:
    case OP_ARRAY_GET:
    case OP_ARRAY_POP:
    case OP_SPAN_NEW:
    case OP_SPAN_MUT_NEW:
    case OP_CATCH_TAKE:
    case OP_CONST_STR:
    case OP_STR_CONCAT:
    case OP_STR_SLICE:
    case OP_STR_VIEW:
    case OP_STR_TO_STRING:
    case OP_STR_TO_CASE:
    case OP_TYPEOF_OP:
    case OP_ADD_DYN:
    case OP_ENV_NEW:
    case OP_ENV_GET:
    case OP_MAP_NEW:
    case OP_MAP_GET:
    case OP_SET_NEW:
    case OP_COLLECTION_ENTRIES:
      return true;
    default:
      return false;
  }
}

static bool opWritesDstReg(uint8_t op) {
  if (isVcolOpcode(op)) return false;
  switch (op) {
    case OP_NOP:
    case OP_FUEL:
    case OP_BR:
    case OP_COND_BR:
    case OP_RET:
    case OP_GLOBAL_SET:
    case OP_FIELD_SET:
    case OP_ARRAY_SET:
    case OP_SPAN_RELEASE:
    case OP_THROW_EXC:
    case OP_GC_SAFEPOINT:
    case OP_ARRAY_RESIZE:
    case OP_MARK_UNINIT:
    case OP_MARK_INIT:
    case OP_CHECK_INIT:
    case OP_UNREACHABLE_TRAP:
    case OP_ENV_SET:
    case OP_MAP_SET:
    case OP_SET_ADD:
    case OP_SPAN_SET:
    case OP_ECS_COL_SET:
    case OP_CONSOLE_LOG:
    case OP_SCRATCH_REWIND:
    case OP_SCRATCH_SPAN_SET:
    case OP_BYTE_VIEW_RELEASE:
    case OP_GUARD_FN_ID:
    case OP_GUARD_SHAPE:
    case OP_MACRO_BRANCH_LOOP:
    case OP_MACRO_SOA_ECS:
      return false;
    default:
      return true;
  }
}

static void markOpManagedRefReads(const RawOp &ins, std::array<bool, 512> &mayRef) {
  auto mark = [&](uint16_t r) {
    if (r < 512) mayRef[r] = true;
  };
  switch (ins.op) {
    case OP_CLONE_OBJ:
    case OP_FIELD_GET:
    case OP_FIELD_SET:
    case OP_CALL_VTABLE:
    case OP_CALL_INDIRECT:
    case OP_ARRAY_LEN:
    case OP_ARRAY_GET:
    case OP_ARRAY_SET:
    case OP_ARRAY_PUSH:
    case OP_ARRAY_POP:
    case OP_ARRAY_RESIZE:
    case OP_SPAN_NEW:
    case OP_SPAN_MUT_NEW:
    case OP_SPAN_SET:
    case OP_SPAN_RELEASE:
    case OP_GET_TYPE_ID:
    case OP_MARK_UNINIT:
    case OP_MARK_INIT:
    case OP_CHECK_INIT:
    case OP_STR_LEN:
    case OP_STR_SLICE:
    case OP_STR_CHAR_CODE_AT:
    case OP_STR_VIEW:
    case OP_STR_VIEW_LEN:
    case OP_STR_VIEW_BYTE_AT:
    case OP_STR_TO_CASE:
    case OP_ENV_GET:
    case OP_ENV_SET:
    case OP_MAP_GET:
    case OP_MAP_SET:
    case OP_MAP_HAS:
    case OP_MAP_DELETE:
    case OP_MAP_SIZE:
    case OP_SET_ADD:
    case OP_SET_HAS:
    case OP_SET_DELETE:
    case OP_SET_SIZE:
    case OP_COLLECTION_ENTRIES:
    case OP_INSTANCEOF_OP:
    case OP_GUARD_SHAPE:
    case OP_MACRO_FIELD_IC:
    case OP_MACRO_ARRAY_SPAN:
      mark(ins.a);
      break;
    case OP_STR_CONCAT:
      mark(ins.a);
      mark(ins.b);
      break;
    case OP_MAKE_CLOSURE:
      if (ins.a != 0xFFFF) mark(ins.a);
      break;
    case OP_ENV_NEW:
      if (ins.b != 0xFFFF) mark(ins.b);
      break;
    default:
      break;
  }
}

uint16_t FnCompiler::allocScalarReg() {
  uint16_t r = nextReg;
  while (r < 384 && regBankUsed[r] == 2) ++r;
  if (r >= 510) {
    error = "[unified-bc-regs] register limit (512) exceeded in function '" + fn.name + "'";
    return 510;
  }
  nextReg = static_cast<uint16_t>(r + 1);
  if (nextReg > maxReg) maxReg = nextReg;
  if (regBankUsed[r] == 0) regBankUsed[r] = 1;
  return r;
}

uint16_t FnCompiler::allocRefReg() {
  uint16_t r = nextReg;
  while (r < 384 && regBankUsed[r] == 1) ++r;
  if (r >= 510) {
    error = "[unified-bc-regs] register limit (512) exceeded in function '" + fn.name + "'";
    return 510;
  }
  nextReg = static_cast<uint16_t>(r + 1);
  if (nextReg > maxReg) maxReg = nextReg;
  regBankUsed[r] = 2;
  return r;
}

static uint8_t classifyHirRegTypeTag(llvm::StringRef ty, const HirProgram &prog) {
  auto t = ty.trim();
  if (t.empty()) return 10;
  if (t == "i32" || t == "i16" || t == "i8") return 1;
  if (t == "u32" || t == "u16" || t == "u8") return 2;
  if (t == "i64" || t == "isize") return 3;
  if (t == "u64" || t == "usize") return 4;
  if (t == "f32" || t == "f16") return 5;
  if (t == "f64" || t == "number") return 6;
  if (t == "bool" || t == "boolean" || t == "true" || t == "false") return 7;
  if (t == "Vec2f") return 8;
  if (!FnCompiler::isPureScalarHirType(t, prog)) return 9;
  return 10;
}

static void mergeRegTypeTag(uint8_t &slot, uint8_t incoming) {
  if (incoming == 0) return;
  if (slot == 0) slot = incoming;
  else if (slot != incoming) slot = 10;
}

static uint8_t classifyOpResultTypeTag(const RawOp &ins, const ModuleCompiler &mc) {
  switch (ins.op) {
    case OP_CONST_I32: case OP_ADD_I32: case OP_SUB_I32: case OP_MUL_I32:
    case OP_DIV_I32: case OP_REM_I32: case OP_NEG_I32: case OP_SHL_I32:
    case OP_SHR_I32: case OP_USHR_I32: case OP_NARROW_I32: case OP_GET_TYPE_ID:
    case OP_STR_LEN: case OP_STR_CHAR_CODE_AT: case OP_ECS_CHUNK_LEN: case OP_MACRO_ARITH_I32:
      return 1;
    case OP_CONST_U32: case OP_DIV_U32: case OP_REM_U32: case OP_ARRAY_LEN:
    case OP_ARRAY_PUSH: case OP_STR_VIEW_LEN: case OP_STR_VIEW_BYTE_AT:
    case OP_SCRATCH_SPAN_LEN: case OP_SCRATCH_WRITE:
      return 2;
    case OP_CONST_I64: case OP_ADD_I64: case OP_SUB_I64: case OP_MUL_I64:
    case OP_DIV_I64: case OP_REM_I64: case OP_SHL_I64: case OP_SHR_I64: case OP_USHR_I64:
      return 3;
    case OP_CONST_U64: case OP_DIV_U64: case OP_REM_U64: case OP_SCRATCH_MARK:
      return 4;
    case OP_CONST_F32: case OP_ADD_F32: case OP_SUB_F32: case OP_MUL_F32:
    case OP_DIV_F32: case OP_REM_F32: case OP_NEG_F32: case OP_F32_ROUND:
    case OP_MACRO_ARITH_F32:
      return 5;
    case OP_VEC_FIELD_GET:
      return (ins.imm32 >= 0 && ins.imm32 <= 3) ? 5 : 10;
    case OP_CONST_F64: case OP_ADD_F64: case OP_SUB_F64: case OP_MUL_F64:
    case OP_DIV_F64: case OP_NEG_F64: case OP_MACRO_ARITH_F64:
      return 6;
    case OP_CONV_SCALAR:
      switch (ins.imm32) {
        case 0: case 1: case 2: case 10: case 11: case 12: case 22: return 1;
        case 4: case 5: case 6: case 14: case 15: case 16: case 18: return 2;
        case 3: case 13: case 24: return 3;
        case 7: case 17: case 20: return 4;
        case 8: case 19: case 23: return 5;
        case 9: case 21: case 25: return 6;
        default: return 10;
      }
    case OP_CONST_BOOL: case OP_BOOL_NOT: case OP_STRICT_EQ:
    case OP_LT_I32: case OP_LE_I32: case OP_GT_I32: case OP_GE_I32:
    case OP_LT_U32: case OP_LE_U32: case OP_GT_U32: case OP_GE_U32:
    case OP_LT_I64: case OP_LE_I64: case OP_GT_I64: case OP_GE_I64:
    case OP_LT_U64: case OP_LE_U64: case OP_GT_U64: case OP_GE_U64:
    case OP_LT_F32: case OP_LE_F32: case OP_GT_F32: case OP_GE_F32:
    case OP_LT_F64: case OP_LE_F64: case OP_GT_F64: case OP_GE_F64:
    case OP_LT_DYN: case OP_LE_DYN: case OP_GT_DYN: case OP_GE_DYN:
    case OP_INSTANCEOF_OP: case OP_MAP_HAS: case OP_MAP_DELETE:
    case OP_SET_HAS: case OP_SET_DELETE:
      return 7;
    case OP_INT_WRAP:
      return (ins.imm32 == 8 || ins.imm32 == 16 || ins.imm32 == 32) ? 1
           : (ins.imm32 == -8 || ins.imm32 == -16 || ins.imm32 == -32) ? 2
           : (ins.imm32 == 64) ? 3 : (ins.imm32 == -64) ? 4 : 1;
    case OP_F16_ROUND:
      return (ins.imm32 == 1) ? 2 : 5;
    case OP_CALL_DIRECT: case OP_CALL_METHOD: case OP_CALL_HOT:
    case OP_CALL_VTABLE: case OP_CALL_INDIRECT: case OP_CALL_HOST:
    case OP_HOST_CALL: case OP_FIELD_GET: case OP_ARRAY_GET:
    case OP_SCRATCH_SPAN_GET: case OP_ECS_COL_GET: case OP_MAP_GET:
    case OP_MAP_SIZE: case OP_SET_SIZE: case OP_CATCH_TAKE:
    case OP_ARRAY_POP: case OP_MATH_UNARY: case OP_MATH_BINARY:
    case OP_ADD_DYN: case OP_SUB_DYN: case OP_MUL_DYN: case OP_DIV_DYN:
    case OP_REM_DYN: case OP_NEG_DYN: case OP_CONST_UNDEF: case OP_CONST_NULL:
      return 10;
    default:
      return FnCompiler::opMayProduceManagedRef(ins.op) ? 9 : 0;
  }
}

uint16_t FnCompiler::allocTypedReg(llvm::StringRef ty) {
  const bool pureScalar = isPureScalarHirType(ty, mc.prog);
  const uint8_t wantTag = classifyHirRegTypeTag(ty, mc.prog);
  // Keep distinct scalar/vec2f/ref temp slots while well under Inst8's <= 255 ceiling
  // so VM splitPolymorphicScalarWebs retains ample headroom in large functions.
  if (nextReg < 192 && wantTag != 10) {
    const uint8_t badBank = pureScalar ? 2 : 1;
    for (uint16_t r = nextReg; r < 192; ++r) {
      if (regBankUsed[r] == badBank) continue;
      if (regTypeTag[r] == 0 || regTypeTag[r] == wantTag) {
        nextReg = static_cast<uint16_t>(r + 1);
        if (nextReg > maxReg) maxReg = nextReg;
        if (pureScalar) {
          if (regBankUsed[r] == 0) regBankUsed[r] = 1;
        } else {
          regBankUsed[r] = 2;
        }
        if (regTypeTag[r] == 0) regTypeTag[r] = wantTag;
        return r;
      }
    }
  }
  uint16_t r = pureScalar ? allocScalarReg() : allocRefReg();
  if (r < 512) mergeRegTypeTag(regTypeTag[r], wantTag);
  return r;
}

bool FnCompiler::isExprDynInPredecode(const HirExpr *e) {
  return e && (e->kind == "call" || e->kind == "method_call" ||
               e->kind == "call_indirect" || e->kind == "opt_call" ||
               ((e->kind == "prop_get" || e->kind == "opt_prop") && e->name != "length") ||
               e->kind == "elem_get" || e->kind == "opt_elem" ||
               e->kind == "math_op" ||
               (e->kind == "map_op" && (e->op == "get" || e->op == "size" || e->op == "clear")) ||
               (e->kind == "set_op" && (e->op == "size" || e->op == "clear")) ||
               (e->kind == "arr_op" && e->op == "pop"));
}

uint16_t FnCompiler::allocDynReg(llvm::StringRef ty) {
  const bool pureScalar = !ty.empty() && isPureScalarHirType(ty, mc.prog);
  const uint8_t badBank = pureScalar ? 2 : 1;
  if (nextReg < 192) {
    for (uint16_t r = nextReg; r < 192; ++r) {
      if (regBankUsed[r] == badBank) continue;
      if (regTypeTag[r] == 0 || regTypeTag[r] == 10) {
        nextReg = static_cast<uint16_t>(r + 1);
        if (nextReg > maxReg) maxReg = nextReg;
        if (pureScalar) {
          if (regBankUsed[r] == 0) regBankUsed[r] = 1;
        } else {
          regBankUsed[r] = 2;
        }
        regTypeTag[r] = 10;
        return r;
      }
    }
  }
  uint16_t r = pureScalar ? allocScalarReg() : allocRefReg();
  if (r < 512) regTypeTag[r] = 10;
  return r;
}

void FnCompiler::rewindTempRegs(uint16_t mark) {
  if (mark >= nextReg) return;
  if (nextReg < 384) {
    uint16_t floorMark = mark;
    for (uint16_t r = mark; r < nextReg && r < 512; ++r) {
      if (regBankUsed[r] == 2) floorMark = static_cast<uint16_t>(r + 1);
    }
    nextReg = floorMark;
    return;
  }
  nextReg = mark;
}

void FnCompiler::recordEmitRegBank(uint8_t op, uint16_t dst, uint16_t a) {
  if (!opWritesDstReg(op) || dst >= 512) return;
  if (op == OP_BYTE_OP && dst == 0xFFFF) return;
  if (op == OP_MOV || op == OP_ASSERT_NON_NULL) {
    if (a < 512 && regBankUsed[a] == 2) regBankUsed[dst] = 2;
    else if (regBankUsed[dst] == 0) regBankUsed[dst] = 1;
    if (a < 512) mergeRegTypeTag(regTypeTag[dst], regTypeTag[a]);
    return;
  }
  if (!out.ops.empty()) {
    mergeRegTypeTag(regTypeTag[dst], classifyOpResultTypeTag(out.ops.back(), mc));
  }
  if (op == OP_CALL_DIRECT || op == OP_CALL_METHOD || op == OP_CALL_HOT) {
    if (!out.ops.empty()) {
      int32_t fi = out.ops.back().imm32;
      if (fi >= 0 && static_cast<size_t>(fi) < mc.prog.functions.size() &&
          isPureScalarHirType(mc.prog.functions[static_cast<size_t>(fi)].returnType, mc.prog)) {
        if (regBankUsed[dst] == 0) regBankUsed[dst] = 1;
        return;
      }
    }
    regBankUsed[dst] = 2;
    return;
  }
  if (opMayProduceManagedRef(op)) {
    regBankUsed[dst] = 2;
  } else if (regBankUsed[dst] == 0) {
    regBankUsed[dst] = 1;
  }
}

uint64_t FnCompiler::computeAccurateRefRegMask() const {
  std::array<bool, 512> mayRef{};
  if (parentEnvReg < 512) mayRef[parentEnvReg] = true;
  if (ownEnvReg < 512) mayRef[ownEnvReg] = true;
  uint16_t pReg = (parentEnvReg != 0xFFFF) ? 1 : 0;
  for (const auto &p : fn.params) {
    if (pReg < 512 && !isPureScalarHirType(p.type, mc.prog)) {
      mayRef[pReg] = true;
    }
    ++pReg;
  }
  for (const auto &ins : out.ops) {
    markOpManagedRefReads(ins, mayRef);
    if (!opWritesDstReg(ins.op) || ins.dst >= 512) continue;
    if (ins.op == OP_CALL_DIRECT || ins.op == OP_CALL_METHOD || ins.op == OP_CALL_HOT) {
      bool scalarRet = (ins.imm32 >= 0 &&
                        static_cast<size_t>(ins.imm32) < mc.prog.functions.size() &&
                        isPureScalarHirType(mc.prog.functions[static_cast<size_t>(ins.imm32)].returnType, mc.prog));
      if (!scalarRet) mayRef[ins.dst] = true;
    } else if (ins.op == OP_GLOBAL_GET) {
      bool scalarGlobal = false;
      for (const auto &g : mc.prog.globals) {
        if (g.slotIndex == ins.imm32) {
          scalarGlobal = isPureScalarHirType(g.type, mc.prog);
          break;
        }
      }
      if (!scalarGlobal) mayRef[ins.dst] = true;
    } else if (opMayProduceManagedRef(ins.op)) {
      mayRef[ins.dst] = true;
    }
  }
  bool changed = true;
  while (changed) {
    changed = false;
    for (const auto &ins : out.ops) {
      if ((ins.op == OP_MOV || ins.op == OP_ASSERT_NON_NULL) &&
          ins.a < 512 && ins.dst < 512 && mayRef[ins.a] && !mayRef[ins.dst]) {
        mayRef[ins.dst] = true;
        changed = true;
      }
    }
  }
  uint64_t mask = 0;
  uint16_t lim = std::min<uint16_t>(out.regCount, static_cast<uint16_t>(64));
  for (uint16_t r = 0; r < lim; ++r) {
    if (mayRef[r]) mask |= (1ULL << r);
  }
  return mask;
}

void FnCompiler::emitStoreToLValue(const HirExpr *lhs, uint16_t valReg, const HirSpan &sp) {
  if (!lhs) return;
  if (lhs->kind == "local") {
    uint16_t r = lookupLocal(lhs->name);
    if (r != 0xFFFF && r != valReg) emit(OP_MOV, r, valReg, 0, 0, sp);
  } else if (lhs->kind == "env_var") {
    emitEnvWrite(valReg, lhs->envDepth, lhs->envSlot, sp);
  } else if (lhs->kind == "global") {
    uint32_t slot = 0;
    if (const auto *g = mc.prog.findGlobal(lhs->target)) slot = static_cast<uint32_t>(g->slotIndex);
    else {
      auto it = mc.staticFieldGlobalSlot.find(lhs->target);
      if (it != mc.staticFieldGlobalSlot.end()) slot = it->second;
    }
    emit(OP_GLOBAL_SET, 0, valReg, 0, static_cast<int32_t>(slot), sp);
  } else if (lhs->kind == "prop_get") {
    if (mc.isV3 && lhs->receiver && lhs->receiver->kind == "local") {
      auto eit = ecsBindings.find(lhs->receiver->name);
      if (eit != ecsBindings.end()) {
        int32_t colAndField = (static_cast<int32_t>(eit->second.colIdx) << 16) | (lhs->fieldIndex & 0xFFFF);
        emit(OP_ECS_COL_SET, valReg, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
        return;
      }
    }
    uint16_t recv = compileExpr(lhs->receiver.get());
    emit(OP_FIELD_SET, valReg, recv, static_cast<uint16_t>(lhs->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
  } else if (lhs->kind == "elem_get") {
    uint16_t recv = compileExpr(lhs->receiver.get());
    uint16_t idx = compileExpr(!lhs->args.empty() ? lhs->args[0].get() : lhs->right.get());
    if (mc.isV3 && lhs->receiver && isScratchSpanType(stripNullish(lhs->receiver->type))) {
      emit(OP_SCRATCH_SPAN_SET, valReg, recv, idx, 0, sp);
    } else {
      emit(OP_ARRAY_SET, valReg, recv, idx, 0, sp);
    }
  }
}

void FnCompiler::runFinallyDownTo(size_t targetDepth, const HirSpan &sp) {
  size_t releasedDownTo = spanScopes.size();
  for (size_t i = activeFinallyStack.size(); i-- > targetDepth;) {
    const auto &af = activeFinallyStack[i];
    if (af.scopeDepthAtTry < releasedDownTo) {
      for (size_t d = releasedDownTo; d-- > af.scopeDepthAtTry;) {
        if (d < byteViewScopes.size()) emitReleaseByteViewsList(byteViewScopes[d], sp);
        emitReleaseSpansList(spanScopes[d], sp);
      }
      releasedDownTo = af.scopeDepthAtTry;
    }
    if (af.scratchMarkReg != 0xFFFF) {
      emit(OP_SCRATCH_REWIND, 0, af.scratchMarkReg, 0, 0, sp);
    }
    if (af.stmts && !af.stmts->empty()) {
      auto saved = activeFinallyStack;
      activeFinallyStack.resize(i);
      pushScope();
      FnCompiler::compileStmts(*af.stmts);
      popScope(sp);
      activeFinallyStack = std::move(saved);
    }
  }
}

bool FnCompiler::isLoopStmtKind(llvm::StringRef k) {
  return k == "while" || k == "do_while" || k == "for" || k == "for_of" || k == "ecs_for_query";
}

bool FnCompiler::wrapsLoopChain(const HirStmt &s) {
  const HirStmt *cur = &s;
  while (cur->kind == "labeled" && cur->body.size() == 1) {
    cur = &cur->body[0];
    if (isLoopStmtKind(cur->kind)) return true;
  }
  return false;
}

std::vector<std::string> FnCompiler::takeLoopLabels(const std::string &ownLabel) {
  std::vector<std::string> outLabels = std::move(pendingContinueLabels);
  pendingContinueLabels.clear();
  if (!ownLabel.empty()) {
    if (std::find(outLabels.begin(), outLabels.end(), ownLabel) == outLabels.end()) {
      outLabels.push_back(ownLabel);
    }
  }
  return outLabels;
}

void FnCompiler::compileStmt(const HirStmt &s) {
  const auto &sp = s.span;
  if (s.kind != "labeled" && !isLoopStmtKind(s.kind)) {
    pendingContinueLabels.clear();
  }
  if (s.kind == "var") {
    if (s.captured && s.envSlot >= 0) {
      uint16_t stmtMark = nextReg;
      size_t spanCnt = spanScopes.back().size();
      size_t bvCnt = byteViewScopes.back().size();
      uint16_t val = allocTypedReg(s.type);
      if (s.expr) {
        llvm::StringRef savedArrHint = pendingArrayLitTargetType;
        if (s.expr->kind == "array_lit") pendingArrayLitTargetType = s.type;
        uint16_t raw = compileExpr(s.expr.get());
        pendingArrayLitTargetType = savedArrHint;
        emitValueCloneIfNeeded(val, raw, s.type, s.expr.get(), sp);
      } else {
        emit(OP_CONST_UNDEF, val, 0, 0, 0, sp);
      }
      emitEnvWrite(val, 0, s.envSlot, sp);
      if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) rewindTempRegs(stmtMark);
    } else {
      uint16_t r = allocTypedReg(s.type);
      uint16_t stmtMark = nextReg;
      size_t spanCnt = spanScopes.back().size();
      size_t bvCnt = byteViewScopes.back().size();
      if (s.expr) {
        llvm::StringRef savedArrHint = pendingArrayLitTargetType;
        if (s.expr->kind == "array_lit") pendingArrayLitTargetType = s.type;
        uint16_t raw = compileExpr(s.expr.get());
        pendingArrayLitTargetType = savedArrHint;
        emitValueCloneIfNeeded(r, raw, s.type, s.expr.get(), sp);
      } else {
        emit(OP_CONST_UNDEF, r, 0, 0, 0, sp);
      }
      if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) rewindTempRegs(stmtMark);
      defineLocal(s.name, r, s.type);
      if (s.expr && isExprDynInPredecode(s.expr.get())) dynInitLocals.insert(s.name);
      else dynInitLocals.erase(s.name);
    }
    return;
  }
  if (s.kind == "fuel_tick") {
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    return;
  }
  if (s.kind == "expr") {
    uint16_t stmtMark = nextReg;
    size_t spanCnt = spanScopes.back().size();
    size_t bvCnt = byteViewScopes.back().size();
    compileExpr(s.expr.get());
    if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) rewindTempRegs(stmtMark);
    return;
  }
  if (s.kind == "return") {
    if (!inlineFrames.empty()) {
      auto &frame = inlineFrames.back();
      if (frame.dstReg == 0xFFFF) {
        if (s.expr && s.expr->kind != "this") {
          compileExpr(s.expr.get());
        }
      } else if (s.expr) {
        uint16_t raw = compileExpr(s.expr.get(), frame.dstReg);
        emitValueCloneIfNeeded(frame.dstReg, raw, frame.returnType, s.expr.get(), sp);
      } else {
        emit(OP_CONST_UNDEF, frame.dstReg, 0, 0, 0, sp);
      }
      frame.returnPatches.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
      return;
    }
    uint16_t retReg = 0xFFFF;
    if (s.expr) {
      retReg = isExprDynInPredecode(s.expr.get()) ? allocDynReg(fn.returnType)
                                                  : allocTypedReg(fn.returnType);
      uint16_t raw = compileExpr(s.expr.get());
      emitValueCloneIfNeeded(retReg, raw, fn.returnType, s.expr.get(), sp);
    }
    FnCompiler::runFinallyDownTo(0, sp);
    emitSpanReleases(sp);
    emit(OP_RET, 0, retReg, 0, 0, sp);
    return;
  }
  if (s.kind == "throw") {
    uint16_t v = compileExpr(s.expr.get());
    size_t targetDepth = tryScopeDepthStack.empty() ? 0 : tryScopeDepthStack.back();
    emitReleaseSpansDownTo(targetDepth, sp);
    emit(OP_THROW_EXC, 0, v, 0, 0, sp);
    return;
  }
  if (s.kind == "block" && s.label.empty()) {
    uint16_t scopeMark = nextReg;
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    if (tryOwnedSpansStack.empty()) rewindTempRegs(scopeMark);
    return;
  }
  if (s.kind == "labeled" && wrapsLoopChain(s)) {
    if (!s.label.empty()) pendingContinueLabels.push_back(s.label);
    FnCompiler::compileStmt(s.body[0]);
    pendingContinueLabels.clear();
    return;
  }
  if (s.kind == "labeled" || (s.kind == "block" && !s.label.empty())) {
    pendingContinueLabels.clear();
    std::vector<std::string> lbls;
    if (!s.label.empty()) lbls.push_back(s.label);
    loopStack.push_back({std::move(lbls), {}, {}, activeFinallyStack.size(), spanScopes.size(), false});
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t endPc = curPc();
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, endPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "if") {
    uint16_t condMark = nextReg;
    size_t spanCnt = spanScopes.back().size();
    size_t bvCnt = byteViewScopes.back().size();
    uint16_t c = compileExpr(s.cond.get());
    uint16_t notC = allocTypedReg("bool");
    emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
    size_t brElse = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) {
      rewindTempRegs(condMark);
    }
    uint16_t thenMark = nextReg;
    pushScope();
    FnCompiler::compileStmts(s.thenStmts);
    popScope(sp);
    if (tryOwnedSpansStack.empty()) rewindTempRegs(thenMark);
    if (s.elseStmts.empty()) {
      patchJump(brElse, curPc());
    } else {
      size_t brEnd = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brElse, curPc());
      uint16_t elseMark = nextReg;
      pushScope();
      FnCompiler::compileStmts(s.elseStmts);
      popScope(sp);
      if (tryOwnedSpansStack.empty()) rewindTempRegs(elseMark);
      patchJump(brEnd, curPc());
    }
    return;
  }
  if (s.kind == "while") {
    auto loopLabels = takeLoopLabels(s.label);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp); // Mandatory loop fuel!
    uint16_t c = compileExpr(s.cond.get());
    uint16_t notC = allocTypedReg("bool");
    emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, headerPc);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "do_while") {
    auto loopLabels = takeLoopLabels(s.label);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t bodyPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t condPc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, condPc);
    uint16_t c = compileExpr(s.cond.get());
    emit(OP_COND_BR, 0, c, 0, static_cast<int32_t>(bodyPc), sp);
    uint32_t exitPc = curPc();
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "for") {
    auto loopLabels = takeLoopLabels(s.label);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    if (s.init) compileStmt(*s.init);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    size_t brExit = SIZE_MAX;
    if (s.cond) {
      uint16_t c = compileExpr(s.cond.get());
      uint16_t notC = allocTypedReg("bool");
      emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
      brExit = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    }
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t updatePc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, updatePc);
    if (s.freshEnv) emitCloneOwnEnv(sp);
    if (s.update) compileExpr(s.update.get());
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    if (brExit != SIZE_MAX) patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    popScope(sp);
    return;
  }
  if (s.kind == "for_of") {
    auto loopLabels = takeLoopLabels(s.label);
    pushScope();
    uint16_t iter = compileExpr(s.expr.get());
    std::string iterTy = s.expr ? stripNullish(s.expr->type) : "";
    if (mc.isV3 && (isMapType(iterTy) || isSetType(iterTy))) {
      uint16_t snap = allocRefReg();
      emit(OP_COLLECTION_ENTRIES, snap, iter, 0, isSetType(iterTy) ? 1 : 0, sp);
      iter = snap;
    }
    uint16_t len = allocTypedReg("u32"), idx = allocTypedReg("i32"), one = allocTypedReg("i32");
    emit(OP_ARRAY_LEN, len, iter, 0, 0, sp);
    emit(OP_CONST_I32, idx, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    uint16_t cond = allocTypedReg("bool"), notCond = allocTypedReg("bool");
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    std::string elemTy = !s.type.empty() ? s.type : (s.iterTypes.empty() ? "" : s.iterTypes[0]);
    uint16_t elem = allocTypedReg(elemTy);
    emit(OP_ARRAY_GET, elem, iter, idx, 0, sp);
    if (s.captured && s.envSlot >= 0) emitEnvWrite(elem, 0, s.envSlot, sp);
    else if (!s.name.empty()) defineLocal(s.name, elem, s.type);
    else if (!s.iterVars.empty()) defineLocal(s.iterVars[0], elem, s.iterTypes.empty() ? "" : s.iterTypes[0]);
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t stepPc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, stepPc);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    popScope(sp);
    return;
  }
  if (s.kind == "ecs_for_query") {
    // Chunk iteration loop over ECS query columns!
    auto loopLabels = takeLoopLabels(s.label);
    pushScope();
    uint16_t chunkCtx = lookupLocal(fn.ecsSystem ? fn.ecsSystem->queryParam : "q");
    if (chunkCtx == 0xFFFF) chunkCtx = 0;
    if (mc.isV3 && loopLabels.empty() && tryCompileEcsForQueryVectorized(s, chunkCtx, sp)) {
      popScope(sp);
      return;
    }
    uint16_t len = allocTypedReg("i32"), row = allocTypedReg("i32"), one = allocTypedReg("i32");
    emit(mc.isV3 ? OP_ECS_CHUNK_LEN : OP_ARRAY_LEN, len, chunkCtx, 0, 0, sp);
    emit(OP_CONST_I32, row, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    uint16_t cond = allocTypedReg("bool"), notCond = allocTypedReg("bool");
    emit(OP_LT_I32, cond, row, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    auto savedEcs = ecsBindings;
    for (size_t i = 0; i < s.iterVars.size(); ++i) {
      std::string compTy = (i < s.iterTypes.size()) ? s.iterTypes[i] : "";
      ecsBindings[s.iterVars[i]] = {static_cast<uint16_t>(i), compTy, chunkCtx, row};
    }
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    ecsBindings = std::move(savedEcs);
    uint32_t stepPc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, stepPc);
    emit(OP_ADD_I32, row, row, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    popScope(sp);
    return;
  }
  if (s.kind == "switch") {
    uint16_t disc = compileExpr(s.expr.get());
    std::vector<std::string> swLabels;
    if (!s.label.empty()) swLabels.push_back(s.label);
    loopStack.push_back({std::move(swLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), false});
    std::vector<size_t> caseBr(s.cases.size(), SIZE_MAX);
    size_t defaultIdx = SIZE_MAX;
    for (size_t i = 0; i < s.cases.size(); ++i) {
      if (!s.cases[i].test) {
        defaultIdx = i;
        continue;
      }
      uint16_t tv = compileExpr(s.cases[i].test.get());
      uint16_t eq = allocScalarReg();
      emitStrictEqNumericSafe(eq, disc, tv, s.expr ? s.expr->type : "", s.cases[i].test->type,
                              false, false, s.cases[i].span);
      caseBr[i] = emit(OP_COND_BR, 0, eq, 0, 0, s.cases[i].span);
    }
    size_t brDefaultOrEnd = emit(OP_BR, 0, 0, 0, 0, sp);
    for (size_t i = 0; i < s.cases.size(); ++i) {
      uint32_t cPc = curPc();
      if (i == defaultIdx) patchJump(brDefaultOrEnd, cPc);
      else if (caseBr[i] != SIZE_MAX) patchJump(caseBr[i], cPc);
      pushScope();
      FnCompiler::compileStmts(s.cases[i].body);
      popScope(sp);
    }
    uint32_t endPc = curPc();
    if (defaultIdx == SIZE_MAX) patchJump(brDefaultOrEnd, endPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, endPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "break" || s.kind == "continue") {
    const bool isCont = (s.kind == "continue");
    size_t idx = SIZE_MAX;
    for (size_t i = loopStack.size(); i-- > 0;) {
      if (isCont && !loopStack[i].canContinue) continue;
      if (!s.label.empty()) {
        if (loopStack[i].hasLabel(s.label)) { idx = i; break; }
      } else {
        idx = i;
        break;
      }
    }
    if (idx != SIZE_MAX) {
      FnCompiler::runFinallyDownTo(loopStack[idx].finallyDepthAtEntry, sp);
      emitReleaseSpansDownTo(loopStack[idx].scopeDepthAtEntry, sp);
      size_t j = emit(OP_BR, 0, 0, 0, 0, sp);
      if (!isCont) loopStack[idx].breakPatches.push_back(j);
      else loopStack[idx].continuePatches.push_back(j);
    } else {
      error = "[unified-bc-cf] unresolved " + s.kind +
              (s.label.empty() ? " target" : (" label '" + s.label + "'"));
    }
    return;
  }
  if (s.kind == "scratch_scope") {
    compileScratchScopeStmt(*this, s);
    return;
  }
  if (s.kind == "coro_label") {
    coroLabels[s.label] = curPc();
    return;
  }
  if (s.kind == "coro_goto") {
    size_t j = emit(OP_BR, 0, 0, 0, 0, sp);
    coroGotoPatches.push_back({j, s.label});
    return;
  }
  if (s.kind == "coro_cond_br") {
    uint16_t c = compileExpr(s.cond.get());
    size_t jt = emit(OP_COND_BR, 0, c, 0, 0, sp);
    coroGotoPatches.push_back({jt, s.label});
    size_t jf = emit(OP_BR, 0, 0, 0, 0, sp);
    coroGotoPatches.push_back({jf, s.name});
    return;
  }
  if (s.kind == "coro_trap") {
    if (s.envSlot == 5) {
      // Cold borrow-conflict trigger using existing opcodes (zero new .tbc opcodes, unmodified VM).
      uint16_t arr = allocRefReg();
      uint16_t zero = allocTypedReg("i32");
      uint16_t spn = allocRefReg();
      uint16_t tmp = allocTypedReg("u32");
      emit(OP_ARRAY_NEW, arr, 0, 0, 0, sp);
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      emit(OP_SPAN_NEW, spn, arr, zero, static_cast<int32_t>(zero), sp);
      emit(OP_ARRAY_PUSH, tmp, arr, zero, 0, sp);
      emit(OP_UNREACHABLE_TRAP, 0, 0, 0, 13, sp);
    } else {
      emit(OP_UNREACHABLE_TRAP, 0, 0, 0, s.envSlot == 4 ? 4 : 13, sp);
    }
    return;
  }
  if (s.kind == "coro_env_load") {
    uint16_t loaded = compileExpr(s.expr.get());
    if (ownEnvReg == 0xFFFF) ownEnvReg = allocRefReg();
    if (loaded != ownEnvReg) emit(OP_MOV, ownEnvReg, loaded, 0, 0, sp);
    return;
  }
  if (s.kind == "coro_clone_env") {
    emitCloneOwnEnv(sp);
    return;
  }
  if (s.kind == "coro_dispatch") {
    // Emit balanced binary comparison jump tree over state id (`O(log K)` depth, acyclic).
    uint16_t disc = compileExpr(s.expr.get());
    std::vector<const HirSwitchCase *> sorted;
    sorted.reserve(s.cases.size());
    for (const auto &c : s.cases) {
      if (c.test) sorted.push_back(&c);
    }
    std::sort(sorted.begin(), sorted.end(), [](const HirSwitchCase *a, const HirSwitchCase *b) {
      return parseInt64Val(a->test->intVal) < parseInt64Val(b->test->intVal);
    });
    std::vector<size_t> endJumps;
    std::function<void(size_t, size_t)> emitTree = [&](size_t lo, size_t hi) {
      if (lo >= hi) return;
      if (hi - lo == 1) {
        const HirSwitchCase *c = sorted[lo];
        uint16_t cv = allocTypedReg("i32"), eq = allocTypedReg("bool"), neq = allocTypedReg("bool");
        emit(OP_CONST_I32, cv, 0, 0, static_cast<int32_t>(parseInt64Val(c->test->intVal)), c->span);
        emit(OP_STRICT_EQ, eq, disc, cv, 0, c->span);
        emit(OP_BOOL_NOT, neq, eq, 0, 0, c->span);
        size_t brMiss = emit(OP_COND_BR, 0, neq, 0, 0, c->span);
        pushScope();
        FnCompiler::compileStmts(c->body);
        popScope(c->span);
        if (out.ops.empty() || (out.ops.back().op != OP_BR && out.ops.back().op != OP_RET &&
                                out.ops.back().op != OP_THROW_EXC && out.ops.back().op != OP_UNREACHABLE_TRAP)) {
          endJumps.push_back(emit(OP_BR, 0, 0, 0, 0, c->span));
        }
        patchJump(brMiss, curPc());
        return;
      }
      size_t mid = lo + (hi - lo) / 2;
      int32_t pivot = static_cast<int32_t>(parseInt64Val(sorted[mid]->test->intVal));
      uint16_t pv = allocTypedReg("i32"), lt = allocTypedReg("bool");
      emit(OP_CONST_I32, pv, 0, 0, pivot, sp);
      emit(OP_LT_I32, lt, disc, pv, 0, sp);
      size_t brLeft = emit(OP_COND_BR, 0, lt, 0, 0, sp);
      emitTree(mid, hi);
      size_t brDoneRight = emit(OP_BR, 0, 0, 0, 0, sp);
      endJumps.push_back(brDoneRight);
      patchJump(brLeft, curPc());
      emitTree(lo, mid);
    };
    emitTree(0, sorted.size());
    uint32_t endPc = curPc();
    for (size_t j : endJumps) patchJump(j, endPc);
    return;
  }
  if (s.kind == "try") {
    bool hasFin = !s.finallyBody.empty();
    size_t tryScopeDepth = spanScopes.size();
    if (hasFin) activeFinallyStack.push_back({&s.finallyBody, tryScopeDepth});
    tryScopeDepthStack.push_back(tryScopeDepth);
    tryOwnedSpansStack.emplace_back();
    tryOwnedByteViewsStack.emplace_back();

    uint32_t tryStart = curPc();
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t tryEnd = curPc();

    std::vector<uint16_t> tryBodySpans = std::move(tryOwnedSpansStack.back());
    tryOwnedSpansStack.pop_back();
    std::vector<uint16_t> tryBodyByteViews = std::move(tryOwnedByteViewsStack.back());
    tryOwnedByteViewsStack.pop_back();
    tryScopeDepthStack.pop_back();
    if (hasFin) activeFinallyStack.pop_back();

    // Normal fallthrough from try -> run finally -> jump past handlers!
    if (hasFin) {
      pushScope();
      FnCompiler::compileStmts(s.finallyBody);
      popScope(sp);
    }
    size_t brAfterTry = emit(OP_BR, 0, 0, 0, 0, sp);

    if (s.hasCatch) {
      uint32_t catchPc = curPc();
      if (tryEnd > tryStart) {
        out.handlers.push_back({tryStart, tryEnd, catchPc, false});
      }
      emitReleaseByteViewsList(tryBodyByteViews, sp);
      emitReleaseSpansList(tryBodySpans, sp);
      if (hasFin) activeFinallyStack.push_back({&s.finallyBody, spanScopes.size()});
      if (hasFin) tryScopeDepthStack.push_back(spanScopes.size());
      if (hasFin) tryOwnedSpansStack.emplace_back();
      if (hasFin) tryOwnedByteViewsStack.emplace_back();
      uint32_t catchBodyStart = curPc();
      pushScope();
      uint16_t excReg = allocRefReg();
      emit(OP_CATCH_TAKE, excReg, 0, 0, 0, sp);
      if (!s.catchVar.empty()) defineLocal(s.catchVar, excReg, s.catchType);
      FnCompiler::compileStmts(s.catchBody);
      popScope(sp);
      uint32_t catchBodyEnd = curPc();
      std::vector<uint16_t> catchBodySpans;
      std::vector<uint16_t> catchBodyByteViews;
      if (hasFin) {
        catchBodySpans = std::move(tryOwnedSpansStack.back());
        tryOwnedSpansStack.pop_back();
        catchBodyByteViews = std::move(tryOwnedByteViewsStack.back());
        tryOwnedByteViewsStack.pop_back();
        tryScopeDepthStack.pop_back();
        activeFinallyStack.pop_back();
      }

      if (hasFin) {
        pushScope();
        FnCompiler::compileStmts(s.finallyBody);
        popScope(sp);
      }
      size_t brAfterCatch = emit(OP_BR, 0, 0, 0, 0, sp);

      if (hasFin && catchBodyEnd > catchBodyStart) {
        uint32_t finHandlerPc = curPc();
        out.handlers.push_back({catchBodyStart, catchBodyEnd, finHandlerPc, true});
        emitReleaseByteViewsList(catchBodyByteViews, sp);
        emitReleaseSpansList(catchBodySpans, sp);
        uint16_t savedExc = allocRefReg();
        emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
        pushScope();
        FnCompiler::compileStmts(s.finallyBody);
        popScope(sp);
        emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
      }
      uint32_t endPc = curPc();
      patchJump(brAfterTry, endPc);
      patchJump(brAfterCatch, endPc);
    } else if (hasFin) {
      uint32_t finHandlerPc = curPc();
      if (tryEnd > tryStart) {
        out.handlers.push_back({tryStart, tryEnd, finHandlerPc, true});
      }
      emitReleaseByteViewsList(tryBodyByteViews, sp);
      emitReleaseSpansList(tryBodySpans, sp);
      uint16_t savedExc = allocRefReg();
      emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
      pushScope();
      FnCompiler::compileStmts(s.finallyBody);
      popScope(sp);
      emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
      patchJump(brAfterTry, curPc());
    } else {
      patchJump(brAfterTry, curPc());
    }
    return;
  }
  error = "r05-bytecode-unsupported-stmt: unknown HIR stmt kind '" + s.kind + "'";
}

void FnCompiler::compileStmts(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) compileStmt(s);
}

bool FnCompiler::compile() {
  // 1. Assign parameter registers contiguously (`parentEnv` first if this function captures!).
  if (mc.fnExpectsEnvParam(fn)) {
    parentEnvReg = allocReg();
    if (parentEnvReg < 512) { regBankUsed[parentEnvReg] = 2; regTypeTag[parentEnvReg] = 9; }
  }
  for (const auto &p : fn.params) {
    uint16_t r = allocReg();
    if (r < 512) {
      regBankUsed[r] = isPureScalarHirType(p.type, mc.prog) ? 1 : 2;
      regTypeTag[r] = classifyHirRegTypeTag(p.type, mc.prog);
    }
    defineLocal(p.name, r, p.type);
    if (p.name == "this") thisReg = r;
  }
  out.paramCount = nextReg;

  // 2. Entry fuel MUST be at PC 0!
  emit(OP_FUEL, 0, 1, 0, 0, fn.span);

  // 3. Allocate lexical closure environment if `needsEnv` (step functions restore persisted env).
  if (fn.needsEnv) {
    ownEnvReg = allocRefReg();
    if (fn.id.rfind("coro_step:", 0) != 0) {
      uint16_t slotCount = static_cast<uint16_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
      if (mc.isV3) {
        emit(OP_ENV_NEW, ownEnvReg, slotCount, parentEnvReg, 0, fn.span);
      } else {
        emit(OP_NEW_OBJ, ownEnvReg, static_cast<uint16_t>(1 + slotCount), 0, 9999, fn.span);
        if (parentEnvReg != 0xFFFF) {
          emit(OP_FIELD_SET, parentEnvReg, ownEnvReg, 0, static_cast<int32_t>(mc.nextCacheSlot++), fn.span);
        }
      }
      for (const auto &p : fn.params) {
        if (p.captured && p.envSlot >= 0) {
          uint16_t pr = lookupLocal(p.name);
          emitEnvWrite(pr, 0, p.envSlot, p.span);
        }
      }
    }
  }

  // 4. Lower function body.
  FnCompiler::compileStmts(fn.body);

  // 4b. Patch flattened coroutine CFG label jumps.
  for (const auto &[opIdx, lbl] : coroGotoPatches) {
    auto lit = coroLabels.find(lbl);
    if (lit != coroLabels.end()) {
      patchJump(opIdx, lit->second);
    } else {
      error = "[unified-bc-coro] unresolved coroutine label '" + lbl + "' in '" + fn.name + "'";
    }
  }

  // 5. Ensure explicit terminator (also required whenever any branch targets `curPc()`!).
  bool hasBranchToEnd = false;
  const int32_t endTarget = static_cast<int32_t>(out.ops.size());
  for (const auto &ins : out.ops) {
    if (((ins.op == OP_BR || ins.op == OP_COND_BR) && ins.imm32 == endTarget) ||
        ((ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE || ins.op == OP_MACRO_BRANCH_LOOP) &&
         static_cast<int32_t>(ins.dst) == endTarget)) {
      hasBranchToEnd = true;
      break;
    }
  }
  if (hasBranchToEnd || out.ops.empty() ||
      (out.ops.back().op != OP_RET && out.ops.back().op != OP_THROW_EXC &&
       out.ops.back().op != OP_UNREACHABLE_TRAP)) {
    emitSpanReleases(fn.span);
    uint16_t retReg = (fn.kind == "constructor" && thisReg != 0xFFFF) ? thisReg : 0xFFFF;
    emit(OP_RET, 0, retReg, 0, 0, fn.span);
  }

  out.regCount = std::max<uint16_t>(maxReg, 1);
  if (error.empty()) {
    optimizeBytecodeFn(out, fn, mc.prog, mc.isV3);
  }
  // Emit accurate per-register managed-ref mask (pure-scalar functions get `0`!).
  out.refRegMask = computeAccurateRefRegMask();
  return error.empty();
}

} // namespace tsfg::unified::bc
