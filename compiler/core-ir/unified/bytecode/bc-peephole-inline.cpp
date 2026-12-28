// SPDX-License-Identifier: MIT
// Core IR Bytecode Micro-Leaf Function Inlining, Post-Emit Peephole Optimization,
// and Default Deterministic Macro-Op Lowering (`TSFGR05B` v3 compatible).
#include "bc-peephole-inline.h"

namespace tsfg::unified::bc {

namespace {

// ============================================================================
// Part 1: Safe Private Micro-Leaf Function Inlining (HIR -> Bytecode)
// ============================================================================

struct InlineBodyMetrics {
  uint32_t stmts = 0, nonLeafExprs = 0, totalNodes = 0;
  bool eligible = true;
};

static bool isTrivialLeafExprKind(llvm::StringRef k) {
  return k == "local" || k == "this" || k == "int_lit" || k == "float_lit" ||
         k == "bool_lit" || k == "str_lit" || k == "undef" || k == "null";
}

static bool isNonFloatTypeRef(llvm::StringRef ty) {
  return ty != "f64" && ty != "number" && ty != "f32" && ty != "f16";
}

static void scanInlineExpr(const HirExpr *e, const HirProgram &prog, InlineBodyMetrics &m) {
  if (!e || !m.eligible) return;
  if (++m.totalNodes > 64 || (!isTrivialLeafExprKind(e->kind) && ++m.nonLeafExprs > 28) ||
      e->kind == "call" || e->kind == "method_call" || e->kind == "call_indirect" ||
      e->kind == "opt_call" || e->kind == "opt_prop" || e->kind == "opt_elem" ||
      e->kind == "super_ctor" || e->kind == "super_method" ||
      e->kind == "new" || e->kind == "closure" || e->kind == "fn_ref" ||
      e->kind == "env_var" || e->kind == "read_span" || e->kind == "mut_span" ||
      e->kind == "ecs_cmd" || e->kind == "byte_op" || e->kind == "non_null" ||
      e->kind == "scratch_op" || (e->kind == "seq" && e->op.rfind("console.", 0) == 0) ||
      (e->kind == "binary" && (e->op == "/" || e->op == "%") && isNonFloatTypeRef(e->type))) {
    m.eligible = false;
    return;
  }
  if (e->kind == "prop_get") {
    if (e->optional || (!e->target.empty() && prog.fnIndexById.count(e->target))) {
      m.eligible = false;
      return;
    }
  } else if (e->kind == "prop_set") {
    const bool isLogicalAssign = (e->op == "||=" || e->op == "&&=" || e->op == "??" "=");
    const bool isSetterCall = (!e->target.empty() && prog.fnIndexById.count(e->target));
    const bool isIntDivAssign = (e->op == "/=" || e->op == "%=") && isNonFloatTypeRef(e->type);
    const bool isArrayLenSet =
        (e->name == "length" && e->receiver && isArrayType(stripNullish(e->receiver->type)));
    if (e->optional || isLogicalAssign || isSetterCall || isIntDivAssign ||
        (!isArrayLenSet && e->fieldIndex < 0)) {
      m.eligible = false;
      return;
    }
  } else if (e->kind == "assign" && e->left && e->left->kind == "prop_get" &&
             (e->left->fieldIndex < 0 ||
              (!e->left->target.empty() && prog.fnIndexById.count(e->left->target)))) {
    m.eligible = false;
    return;
  } else if (e->kind == "assign" && (e->op == "/=" || e->op == "%=") && isNonFloatTypeRef(e->type)) {
    m.eligible = false;
    return;
  }
  scanInlineExpr(e->left.get(), prog, m); scanInlineExpr(e->right.get(), prog, m);
  scanInlineExpr(e->cond.get(), prog, m); scanInlineExpr(e->thenExpr.get(), prog, m);
  scanInlineExpr(e->elseExpr.get(), prog, m); scanInlineExpr(e->receiver.get(), prog, m);
  for (const auto &a : e->args) scanInlineExpr(a.get(), prog, m);
  for (const auto &p : e->props) scanInlineExpr(p.value.get(), prog, m);
}

static void scanInlineStmt(const HirStmt &s, const HirProgram &prog, InlineBodyMetrics &m) {
  if (!m.eligible) return;
  if (++m.stmts > 8 || ++m.totalNodes > 64 || s.captured ||
      s.kind == "try" || s.kind == "throw" || s.kind == "while" || s.kind == "do_while" ||
      s.kind == "for" || s.kind == "for_of" || s.kind == "ecs_for_query" ||
      s.kind == "labeled" || s.kind == "scratch_scope" || s.kind == "break" || s.kind == "continue") {
    m.eligible = false;
    return;
  }
  scanInlineExpr(s.expr.get(), prog, m); if (s.init) scanInlineStmt(*s.init, prog, m);
  scanInlineExpr(s.cond.get(), prog, m); scanInlineExpr(s.update.get(), prog, m);
  for (const auto &st : s.thenStmts) scanInlineStmt(st, prog, m);
  for (const auto &st : s.elseStmts) scanInlineStmt(st, prog, m);
  for (const auto &st : s.body) scanInlineStmt(st, prog, m);
  for (const auto &cs : s.cases) {
    scanInlineExpr(cs.test.get(), prog, m);
    for (const auto &st : cs.body) scanInlineStmt(st, prog, m);
  }
}

static bool hasUniqueClosedWorldMethodTarget(const FnCompiler &fc, const HirExpr *e,
                                             const HirFunction &callee) {
  if (!e->receiver || e->optional || callee.kind != "method") return false;
  if (e->receiver->type.empty() || e->receiver->type.find('|') != std::string::npos) return false;
  std::string recvKey = stripGenericTypeKey(e->receiver->type);
  const HirTypeDecl *rootTd = recvKey.empty() ? nullptr : fc.mc.prog.findType(recvKey);
  if (!rootTd || rootTd->isAbi) return false;

  std::set<std::string> visited;
  std::vector<const HirTypeDecl *> queue;
  auto enqueue = [&](const HirTypeDecl *td) {
    if (!td) return;
    const std::string &key = td->id.empty() ? td->name : td->id;
    if (visited.insert(key).second) queue.push_back(td);
  };
  enqueue(rootTd);
  bool sawCallee = false;
  for (size_t qi = 0; qi < queue.size(); ++qi) {
    const HirTypeDecl *cur = queue[qi];
    if (cur->isAbi) return false;
    if (cur->kind == "interface") {
      for (const auto &m : cur->methods) {
        if (m.kind != "method") continue;
        const bool matchesSlot = (e->vtableSlot >= 0 && m.vtableSlot == e->vtableSlot);
        const bool matchesName = (!e->name.empty() && m.name == e->name);
        if ((matchesSlot || matchesName) && m.functionId != callee.id) return false;
      }
    } else {
      bool foundEffective = false;
      const HirTypeDecl *anc = cur;
      for (int depth = 0; anc != nullptr && depth < 64; ++depth) {
        for (const auto &m : anc->methods) {
          if (m.kind != "method") continue;
          const bool matchesSlot = (e->vtableSlot >= 0 && m.vtableSlot == e->vtableSlot);
          const bool matchesName = (!e->name.empty() && m.name == e->name);
          if (matchesSlot || matchesName) {
            if (m.functionId != callee.id) return false;
            sawCallee = true;
            foundEffective = true;
            break;
          }
        }
        if (foundEffective) break;
        if (anc->baseClass.empty()) {
          anc = nullptr;
        } else {
          const std::string baseRaw = anc->baseClass;
          anc = fc.mc.prog.findType(baseRaw);
          if (!anc) {
            std::string baseKey = stripGenericTypeKey(baseRaw);
            if (!baseKey.empty() && baseKey != baseRaw) anc = fc.mc.prog.findType(baseKey);
          }
        }
      }
      if (!foundEffective) return false;
    }
    for (const auto &implId : cur->implementingClasses) {
      enqueue(fc.mc.prog.findType(implId));
    }
    auto sit = fc.mc.subclassesByBase.find(cur->id);
    if (sit != fc.mc.subclassesByBase.end()) {
      for (const auto &subId : sit->second) enqueue(fc.mc.prog.findType(subId));
    }
    for (const auto &cand : fc.mc.prog.types) {
      std::string candBase = stripGenericTypeKey(cand.baseClass);
      if (cand.baseClass == cur->id || candBase == cur->id ||
          (!cur->name.empty() && (cand.baseClass == cur->name || candBase == cur->name))) {
        enqueue(&cand);
        continue;
      }
      for (const auto &iface : cand.implements) {
        std::string ifaceKey = stripGenericTypeKey(iface);
        if (iface == cur->id || ifaceKey == cur->id ||
            (!cur->name.empty() && (iface == cur->name || ifaceKey == cur->name))) {
          enqueue(&cand);
          break;
        }
      }
    }
  }
  return sawCallee;
}

static bool isLocalMutatedInExpr(const HirExpr *e, llvm::StringRef name) {
  if (!e) return false;
  if (e->kind == "assign" && e->left && e->left->kind == "local" && e->left->name == name)
    return true;
  if (e->kind == "unary" && (e->op == "++" || e->op == "--") &&
      e->left && e->left->kind == "local" && e->left->name == name)
    return true;
  if (isLocalMutatedInExpr(e->left.get(), name) || isLocalMutatedInExpr(e->right.get(), name) ||
      isLocalMutatedInExpr(e->cond.get(), name) || isLocalMutatedInExpr(e->thenExpr.get(), name) ||
      isLocalMutatedInExpr(e->elseExpr.get(), name) || isLocalMutatedInExpr(e->receiver.get(), name))
    return true;
  for (const auto &a : e->args) if (isLocalMutatedInExpr(a.get(), name)) return true;
  for (const auto &p : e->props) if (isLocalMutatedInExpr(p.value.get(), name)) return true;
  return false;
}

static bool isLocalMutatedInStmt(const HirStmt &s, llvm::StringRef name) {
  if ((s.kind == "var" || s.kind == "for_of") && s.name == name) return true;
  if (isLocalMutatedInExpr(s.expr.get(), name) || isLocalMutatedInExpr(s.cond.get(), name) ||
      isLocalMutatedInExpr(s.update.get(), name)) return true;
  if (s.init && isLocalMutatedInStmt(*s.init, name)) return true;
  for (const auto &st : s.thenStmts) if (isLocalMutatedInStmt(st, name)) return true;
  for (const auto &st : s.elseStmts) if (isLocalMutatedInStmt(st, name)) return true;
  for (const auto &st : s.body) if (isLocalMutatedInStmt(st, name)) return true;
  for (const auto &cs : s.cases) {
    if (isLocalMutatedInExpr(cs.test.get(), name)) return true;
    for (const auto &st : cs.body) if (isLocalMutatedInStmt(st, name)) return true;
  }
  return false;
}

static bool isLocalMutatedInStmts(const std::vector<HirStmt> &stmts, llvm::StringRef name) {
  for (const auto &st : stmts) if (isLocalMutatedInStmt(st, name)) return true;
  return false;
}

static uint32_t countHirStmtsCapped(const std::vector<HirStmt> &stmts, uint32_t cap) {
  uint32_t total = 0;
  for (const auto &s : stmts) {
    if (++total >= cap) return total;
    if (s.init) total += 1;
    total += countHirStmtsCapped(s.thenStmts, cap - std::min(total, cap));
    if (total >= cap) return cap;
    total += countHirStmtsCapped(s.elseStmts, cap - std::min(total, cap));
    if (total >= cap) return cap;
    total += countHirStmtsCapped(s.body, cap - std::min(total, cap));
    if (total >= cap) return cap;
    for (const auto &cs : s.cases) {
      total += countHirStmtsCapped(cs.body, cap - std::min(total, cap));
      if (total >= cap) return cap;
    }
    total += countHirStmtsCapped(s.catchBody, cap - std::min(total, cap));
    if (total >= cap) return cap;
    total += countHirStmtsCapped(s.finallyBody, cap - std::min(total, cap));
    if (total >= cap) return cap;
  }
  return total;
}

static bool isCommonMicroLeafCalleeEligible(const FnCompiler &fc, const HirFunction &callee,
                                            bool enforceCallerStmtCap) {
  if (!fc.mc.isV3 || callee.exported || callee.isAbi ||
      callee.modulePath != fc.fn.modulePath || callee.id == fc.fn.id ||
      fc.fn.isInterpreted() != callee.isInterpreted() ||
      callee.needsEnv || !callee.captures.empty() || fc.mc.fnExpectsEnvParam(callee) ||
      fc.inlineFrames.size() >= 2 || fc.out.ops.size() >= 12000 || fc.nextReg >= 192 ||
      (enforceCallerStmtCap && countHirStmtsCapped(fc.fn.body, 56) >= 56)) return false;

  for (const auto &mk : callee.markers) {
    if (mk == "hot" || mk == "interpreted" || mk == "interpreted:allow_hot_loop" ||
        mk == "gpu_kernel" || mk == "ecs_system" || mk == "no_inline") return false;
  }
  for (const auto &frame : fc.inlineFrames) { if (frame.calleeId == callee.id) return false; }
  for (const auto &p : callee.params) { if (p.captured || p.defaultVal != nullptr) return false; }
  InlineBodyMetrics m;
  for (const auto &st : callee.body) { scanInlineStmt(st, fc.mc.prog, m); if (!m.eligible) return false; }
  return !fc.loopStack.empty() ? (m.stmts <= 8 && m.nonLeafExprs <= 28 && m.totalNodes <= 64)
                               : (m.stmts <= 5 && m.nonLeafExprs <= 16 && m.totalNodes <= 36);
}

static bool isMicroLeafInlineCandidate(const FnCompiler &fc, const HirFunction &callee, const HirExpr *e) {
  const bool isMethod = (e->kind == "method_call");
  if (e->kind == "call") {
    if (callee.kind != "function" || e->args.size() != callee.params.size()) return false;
  } else if (isMethod) {
    const size_t thisOff = (!callee.params.empty() && callee.params[0].name == "this") ? 1 : 0;
    if (callee.kind != "method" || e->args.size() + thisOff != callee.params.size()) return false;
    if (!hasUniqueClosedWorldMethodTarget(fc, e, callee)) return false;
  } else {
    return false;
  }
  return isCommonMicroLeafCalleeEligible(fc, callee, isMethod);
}

// ============================================================================
// Part 2: Unified Register Read/Write Classifier, CFG & Liveness Engine
// ============================================================================

enum RegReadKind : uint8_t {
  RR_NONE, RR_A, RR_A_OPT, RR_B_OPT, RR_AB, RR_A_BOPT, RR_A_DST, RR_AB_DST,
  RR_AB_DSTOPT, RR_AB_IMM, RR_IMM, RR_RANGE_AB, RR_RANGE_AB1, RR_MACRO_I32,
  RR_MACRO_BR, RR_CONSERVATIVE,
};

static RegReadKind classifyOpRegReads(uint8_t op) {
  if (isVcolOpcode(op)) return RR_A_BOPT;
  if (op >= OP_ADD_I32 && op <= OP_LT_F64) return (op == OP_NEG_I32) ? RR_A : RR_AB;
  if (op >= OP_ADD_DYN && op <= OP_GE_DYN) return RR_AB;
  if (op >= OP_ADD_I64 && op <= OP_GE_U32) return RR_AB;
  if (op >= OP_SHL_I64 && op <= OP_GE_F32) return (op == OP_NEG_F32) ? RR_A : RR_AB;
  switch (op) {
    case OP_NOP: case OP_FUEL: case OP_BR: case OP_GC_SAFEPOINT: case OP_UNREACHABLE_TRAP:
    case OP_CONST_I32: case OP_CONST_BOOL: case OP_CONST_UNDEF: case OP_CONST_NULL:
    case OP_CONST_F64: case OP_CONST_STR: case OP_CONST_I64: case OP_CONST_U32:
    case OP_CONST_U64: case OP_CONST_F32: case OP_GLOBAL_GET: case OP_NEW_OBJ:
    case OP_CATCH_TAKE: case OP_MAP_NEW: case OP_SET_NEW: case OP_SCRATCH_MARK:
      return RR_NONE;
    case OP_RET: case OP_MAKE_CLOSURE: case OP_GUARD_FN_ID: return RR_A_OPT;
    case OP_ENV_NEW: return RR_B_OPT;
    case OP_NEW_OBJ_DYN: return RR_IMM;
    case OP_MOV: case OP_BOOL_NOT: case OP_NARROW_I32: case OP_COND_BR: case OP_GLOBAL_SET:
    case OP_CLONE_OBJ: case OP_FIELD_GET: case OP_ARRAY_LEN: case OP_SPAN_RELEASE:
    case OP_THROW_EXC: case OP_BIT_NOT: case OP_NEG_F64: case OP_ASSERT_NON_NULL:
    case OP_GET_TYPE_ID: case OP_MARK_UNINIT: case OP_MARK_INIT: case OP_CHECK_INIT:
    case OP_STR_LEN: case OP_NEG_DYN: case OP_F32_ROUND: case OP_INT_WRAP:
    case OP_ENV_GET: case OP_MAP_SIZE: case OP_SET_SIZE: case OP_ARRAY_POP:
    case OP_MATH_UNARY: case OP_CONV_SCALAR: case OP_STR_VIEW: case OP_STR_TO_STRING:
    case OP_TYPEOF_OP: case OP_INSTANCEOF_OP: case OP_STR_TO_CASE: case OP_CONSOLE_LOG:
    case OP_STR_VIEW_LEN: case OP_COLLECTION_ENTRIES: case OP_F16_ROUND:
    case OP_SCRATCH_REWIND: case OP_SCRATCH_ALLOC_SPAN: case OP_SCRATCH_ALLOC_READ_SPAN:
    case OP_SCRATCH_SPAN_LEN: case OP_VEC_FIELD_GET: case OP_BYTE_VIEW_NEW:
    case OP_BYTE_VIEW_RELEASE: case OP_ECS_CHUNK_LEN: case OP_GUARD_SHAPE:
      return RR_A;
    case OP_BYTE_OP: return RR_A_BOPT;
    case OP_FIELD_SET: case OP_ENV_SET: return RR_A_DST;
    case OP_ARRAY_SET: case OP_SPAN_SET: case OP_MAP_SET: case OP_ECS_COL_SET: case OP_SCRATCH_SPAN_SET:
      return RR_AB_DST;
    case OP_ARRAY_RESIZE: return RR_AB_DSTOPT;
    case OP_SPAN_NEW: case OP_SPAN_MUT_NEW: case OP_STR_SLICE: return RR_AB_IMM;
    case OP_ARRAY_NEW: case OP_CALL_DIRECT: case OP_CALL_METHOD: case OP_CALL_HOT:
    case OP_CALL_VTABLE: case OP_CALL_HOST: case OP_VEC_OP: case OP_SCRATCH_WRITE:
      return RR_RANGE_AB;
    case OP_CALL_INDIRECT: return RR_RANGE_AB1;
    case OP_STRICT_EQ: case OP_ARRAY_GET: case OP_HOST_CALL: case OP_LE_F64: case OP_GT_F64:
    case OP_GE_F64: case OP_STR_CONCAT: case OP_STR_CHAR_CODE_AT: case OP_REM_DYN:
    case OP_MAP_GET: case OP_MAP_HAS: case OP_MAP_DELETE: case OP_SET_ADD: case OP_SET_HAS:
    case OP_SET_DELETE: case OP_ARRAY_PUSH: case OP_MATH_BINARY: case OP_ECS_COL_GET:
    case OP_STR_VIEW_BYTE_AT: case OP_SCRATCH_SPAN_GET:
      return RR_AB;
    case OP_MACRO_ARITH_I32: return RR_MACRO_I32;
    case OP_MACRO_BRANCH_LOOP: return RR_MACRO_BR;
    default: return RR_CONSERVATIVE;
  }
}

static bool opReadsReg(const RawOp &ins, uint16_t reg) {
  switch (classifyOpRegReads(ins.op)) {
    case RR_NONE: return false;
    case RR_A: return ins.a == reg;
    case RR_A_OPT: return ins.a != 0xFFFF && ins.a == reg;
    case RR_B_OPT: return ins.b != 0xFFFF && ins.b == reg;
    case RR_AB: return ins.a == reg || ins.b == reg;
    case RR_A_BOPT: return ins.a == reg || (ins.b != 0xFFFF && ins.b == reg);
    case RR_A_DST: return ins.a == reg || ins.dst == reg;
    case RR_AB_DST: return ins.a == reg || ins.b == reg || ins.dst == reg;
    case RR_AB_DSTOPT: return ins.a == reg || ins.b == reg || (ins.dst != 0xFFFF && ins.dst == reg);
    case RR_AB_IMM: return ins.a == reg || ins.b == reg || (ins.imm32 >= 0 && static_cast<uint32_t>(ins.imm32) == reg);
    case RR_IMM: return ins.imm32 >= 0 && static_cast<uint32_t>(ins.imm32) == reg;
    case RR_RANGE_AB: return reg >= ins.a && static_cast<uint32_t>(reg) < static_cast<uint32_t>(ins.a) + ins.b;
    case RR_RANGE_AB1: return reg >= ins.a && static_cast<uint32_t>(reg) < static_cast<uint32_t>(ins.a) + 1u + ins.b;
    case RR_MACRO_I32: {
      if (ins.a == reg || ins.b == reg) return true;
      uint8_t sub = unpackMacroSub(ins.imm32);
      return (sub == MACRO_MADD_I32 || sub == MACRO_MSUB_I32 ||
              sub == MACRO_SHL_ADD_I32 || sub == MACRO_CLAMP_I32) &&
             unpackMacroRegC(ins.imm32) == reg;
    }
    case RR_MACRO_BR:
      return unpackMacroSub(ins.imm32) == MACRO_BR_IF_LT_IMM_I32 ? (ins.a == reg) : (ins.a == reg || ins.b == reg);
    case RR_CONSERVATIVE: return true;
  }
  return true;
}

static bool canRewriteSingleRegReads(const RawOp &ins, uint16_t fromReg) {
  if (!opReadsReg(ins, fromReg)) return true;
  if (isVcolOpcode(ins.op) || ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE ||
      ins.op == OP_MAKE_CLOSURE || ins.op == OP_ENV_NEW) return false;
  RegReadKind k = classifyOpRegReads(ins.op);
  return k != RR_RANGE_AB && k != RR_RANGE_AB1 && k != RR_CONSERVATIVE && k != RR_B_OPT;
}

static void rewriteSingleRegReads(RawOp &ins, uint16_t fromReg, uint16_t toReg) {
  auto rep = [&](uint16_t &r) { if (r == fromReg) r = toReg; };
  switch (classifyOpRegReads(ins.op)) {
    case RR_A: rep(ins.a); break;
    case RR_A_OPT: if (ins.a != 0xFFFF) rep(ins.a); break;
    case RR_AB: rep(ins.a); rep(ins.b); break;
    case RR_A_BOPT: rep(ins.a); if (ins.b != 0xFFFF) rep(ins.b); break;
    case RR_A_DST: rep(ins.a); rep(ins.dst); break;
    case RR_AB_DST: rep(ins.a); rep(ins.b); rep(ins.dst); break;
    case RR_AB_DSTOPT: rep(ins.a); rep(ins.b); if (ins.dst != 0xFFFF) rep(ins.dst); break;
    case RR_AB_IMM:
      rep(ins.a); rep(ins.b);
      if (ins.imm32 == static_cast<int32_t>(fromReg)) ins.imm32 = static_cast<int32_t>(toReg);
      break;
    case RR_IMM: if (ins.imm32 == static_cast<int32_t>(fromReg)) ins.imm32 = static_cast<int32_t>(toReg); break;
    case RR_MACRO_I32: {
      rep(ins.a); rep(ins.b);
      uint8_t sub = unpackMacroSub(ins.imm32);
      if ((sub == MACRO_MADD_I32 || sub == MACRO_MSUB_I32 || sub == MACRO_SHL_ADD_I32 || sub == MACRO_CLAMP_I32) &&
          unpackMacroRegC(ins.imm32) == fromReg) ins.imm32 = packMacroRegs(sub, toReg);
      break;
    }
    case RR_MACRO_BR: rep(ins.a); if (unpackMacroSub(ins.imm32) != MACRO_BR_IF_LT_IMM_I32) rep(ins.b); break;
    default: break;
  }
}

static bool opCanThrow(uint8_t op) {
  return op == OP_THROW_EXC || op == OP_CALL_DIRECT || op == OP_CALL_INDIRECT ||
         op == OP_CALL_METHOD || op == OP_CALL_HOT || op == OP_CALL_VTABLE || op == OP_CALL_HOST;
}
static int32_t findHandlerForPc(const std::vector<RawHandler> &handlers, uint32_t pc) {
  for (const auto &h : handlers) { if (pc >= h.tryStart && pc < h.tryEnd) return static_cast<int32_t>(h.handlerPc); }
  return -1;
}
static bool wouldEmptyAnyHandler(const std::vector<RawHandler> &handlers, size_t pc) {
  const uint32_t p = static_cast<uint32_t>(pc);
  for (const auto &h : handlers) { if (h.tryStart == p && h.tryEnd == p + 1) return true; }
  return false;
}
static std::vector<uint8_t> buildTargetFlags(const std::vector<RawOp> &ops, const std::vector<RawHandler> &handlers) {
  const size_t n = ops.size();
  std::vector<uint8_t> isTarget(n, 0);
  if (n == 0) return isTarget;
  isTarget[0] = 1;
  for (const auto &h : handlers) {
    if (h.tryStart < n) isTarget[h.tryStart] = 1;
    if (h.tryEnd < n) isTarget[h.tryEnd] = 1;
    if (h.handlerPc < n) isTarget[h.handlerPc] = 1;
  }
  for (const auto &ins : ops) {
    if ((ins.op == OP_BR || ins.op == OP_COND_BR) && ins.imm32 >= 0 && static_cast<size_t>(ins.imm32) < n)
      isTarget[static_cast<size_t>(ins.imm32)] = 1;
    else if ((ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE || ins.op == OP_MACRO_BRANCH_LOOP) && ins.dst < n)
      isTarget[ins.dst] = 1;
  }
  return isTarget;
}
static void remapTargetsAndHandlers(std::vector<RawOp> &ops, std::vector<RawHandler> &handlers,
                                    const std::vector<uint32_t> &oldToNew) {
  for (auto &ins : ops) {
    if (ins.op == OP_BR || ins.op == OP_COND_BR) ins.imm32 = static_cast<int32_t>(oldToNew[static_cast<size_t>(ins.imm32)]);
    else if (ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE || ins.op == OP_MACRO_BRANCH_LOOP) ins.dst = static_cast<uint16_t>(oldToNew[ins.dst]);
  }
  for (auto &h : handlers) { h.tryStart = oldToNew[h.tryStart]; h.tryEnd = oldToNew[h.tryEnd]; h.handlerPc = oldToNew[h.handlerPc]; }
}

static bool opKillsRegOnNormalFlow(const RawOp &ins, uint16_t reg) {
  if (isVcolOpcode(ins.op)) return false;
  switch (ins.op) {
    case OP_NOP: case OP_FUEL: case OP_BR: case OP_COND_BR: case OP_RET:
    case OP_GLOBAL_SET: case OP_FIELD_SET: case OP_ARRAY_SET: case OP_SPAN_RELEASE:
    case OP_THROW_EXC: case OP_GC_SAFEPOINT: case OP_ARRAY_RESIZE: case OP_MARK_UNINIT:
    case OP_MARK_INIT: case OP_CHECK_INIT: case OP_UNREACHABLE_TRAP: case OP_ENV_SET:
    case OP_MAP_SET: case OP_SET_ADD: case OP_SPAN_SET: case OP_ECS_COL_SET:
    case OP_CONSOLE_LOG: case OP_SCRATCH_REWIND: case OP_SCRATCH_SPAN_SET:
    case OP_BYTE_VIEW_RELEASE: case OP_GUARD_FN_ID: case OP_GUARD_SHAPE:
    case OP_MACRO_BRANCH_LOOP: case OP_MACRO_VEC_MATH: case OP_MACRO_FIELD_IC:
    case OP_MACRO_ARRAY_SPAN: case OP_MACRO_SOA_ECS:
      return false;
    case OP_BYTE_OP: return ins.dst != 0xFFFF && ins.dst == reg;
    default: return ins.dst == reg;
  }
}

static bool isRegDeadAfter(const std::vector<RawOp> &ops, const std::vector<RawHandler> &handlers,
                           size_t startPc, uint16_t reg) {
  const size_t n = ops.size();
  if (startPc >= n) return true;
  std::vector<uint8_t> visited(n, 0);
  std::vector<size_t> work;
  work.reserve(32);
  auto push = [&](size_t tgt) {
    if (tgt < n && !visited[tgt]) { visited[tgt] = 1; work.push_back(tgt); }
  };
  push(startPc);
  while (!work.empty()) {
    size_t u = work.back();
    work.pop_back();
    const RawOp &ins = ops[u];
    if (opReadsReg(ins, reg)) return false;
    if (opCanThrow(ins.op)) {
      int32_t hpc = findHandlerForPc(handlers, static_cast<uint32_t>(u));
      if (hpc >= 0) push(static_cast<size_t>(hpc));
    }
    if (opKillsRegOnNormalFlow(ins, reg)) continue;
    if (ins.op == OP_BR) push(static_cast<size_t>(ins.imm32));
    else if (ins.op == OP_COND_BR) { push(static_cast<size_t>(ins.imm32)); push(u + 1); }
    else if (ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE || ins.op == OP_MACRO_BRANCH_LOOP) {
      push(ins.dst); push(u + 1);
    } else if (ins.op != OP_RET && ins.op != OP_THROW_EXC && ins.op != OP_UNREACHABLE_TRAP) {
      push(u + 1);
    }
  }
  return true;
}

static bool isRegDeadAtBoth(const std::vector<RawOp> &ops, const std::vector<RawHandler> &handlers,
                            size_t pcA, size_t pcB, uint16_t reg) {
  return isRegDeadAfter(ops, handlers, pcA, reg) && isRegDeadAfter(ops, handlers, pcB, reg);
}

static bool isCoalesceableSingleDstProducer(const RawOp &ins) {
  return opKillsRegOnNormalFlow(ins, ins.dst) && ins.op != OP_SPAN_NEW &&
         ins.op != OP_SPAN_MUT_NEW && ins.op != OP_BYTE_VIEW_NEW && ins.op != OP_SCRATCH_MARK;
}

static bool isReusableScalarConstOp(uint8_t op) {
  return op == OP_CONST_I32 || op == OP_CONST_U32 || op == OP_CONST_F32 || op == OP_CONST_F64 ||
         op == OP_CONST_I64 || op == OP_CONST_U64 || op == OP_CONST_BOOL ||
         op == OP_CONST_UNDEF || op == OP_CONST_NULL;
}

static std::array<bool, 512> computeProvenI32Regs(const RawFn &fn, const HirFunction &hirFn) {
  std::array<bool, 512> isI32{}, tainted{};
  uint16_t envOff = (fn.paramCount > hirFn.params.size())
                        ? static_cast<uint16_t>(fn.paramCount - hirFn.params.size()) : 0;
  for (uint16_t r = 0; r < envOff && r < 512; ++r) tainted[r] = true;
  for (size_t i = 0; i < hirFn.params.size() && envOff + i < 512; ++i) {
    llvm::StringRef ty = hirFn.params[i].type;
    if (ty == "i32" || ty == "i16" || ty == "i8") isI32[envOff + i] = true;
    else tainted[envOff + i] = true;
  }
  auto opAlwaysI32 = [](const RawOp &ins) -> bool {
    switch (ins.op) {
      case OP_CONST_I32: case OP_ADD_I32: case OP_SUB_I32: case OP_MUL_I32:
      case OP_DIV_I32: case OP_REM_I32: case OP_NEG_I32: case OP_SHL_I32:
      case OP_SHR_I32: case OP_USHR_I32: case OP_BIT_NOT: case OP_NARROW_I32:
      case OP_GET_TYPE_ID: case OP_ECS_CHUNK_LEN: case OP_MACRO_ARITH_I32: return true;
      case OP_INT_WRAP: return ins.imm32 == 8 || ins.imm32 == 16 || ins.imm32 == 32;
      case OP_CONV_SCALAR:
        return ins.imm32 == 0 || ins.imm32 == 1 || ins.imm32 == 2 ||
               ins.imm32 == 10 || ins.imm32 == 11 || ins.imm32 == 12 || ins.imm32 == 22;
      default: return false;
    }
  };
  for (const auto &ins : fn.ops) {
    if (!opKillsRegOnNormalFlow(ins, ins.dst) || ins.dst >= 512) continue;
    if (opAlwaysI32(ins)) isI32[ins.dst] = true;
    else if (ins.op != OP_MOV && ins.op != OP_BIT_AND && ins.op != OP_BIT_OR && ins.op != OP_BIT_XOR) {
      tainted[ins.dst] = true;
    }
  }
  bool changed = true;
  while (changed) {
    changed = false;
    for (const auto &ins : fn.ops) {
      if (ins.dst >= 512) continue;
      bool isBit = (ins.op == OP_BIT_AND || ins.op == OP_BIT_OR || ins.op == OP_BIT_XOR);
      if (ins.op != OP_MOV && !isBit) continue;
      bool badSrc = (ins.a >= 512 || tainted[ins.a]) || (isBit && (ins.b >= 512 || tainted[ins.b]));
      bool okSrc = !badSrc && isI32[ins.a] && (!isBit || isI32[ins.b]);
      if (badSrc && !tainted[ins.dst]) { tainted[ins.dst] = true; changed = true; }
      else if (okSrc && !isI32[ins.dst]) { isI32[ins.dst] = true; changed = true; }
    }
  }
  for (const auto &ins : fn.ops) {
    if (ins.dst >= 512) continue;
    bool isBit = (ins.op == OP_BIT_AND || ins.op == OP_BIT_OR || ins.op == OP_BIT_XOR);
    if ((ins.op == OP_MOV && (ins.a >= 512 || !isI32[ins.a] || tainted[ins.a])) ||
        (isBit && (ins.a >= 512 || ins.b >= 512 || !isI32[ins.a] || !isI32[ins.b] || tainted[ins.a] || tainted[ins.b]))) {
      tainted[ins.dst] = true;
    }
  }
  for (size_t r = 0; r < 512; ++r) {
    if (tainted[r]) isI32[r] = false;
  }
  return isI32;
}

// ============================================================================
// Part 3: Post-Emit Peephole & Deterministic Macro-Op Passes
// ============================================================================

static void emitFusedOp(std::vector<RawOp> &out, std::vector<uint32_t> &oldToNew,
                        size_t pc, size_t consumed, const RawOp &ins) {
  uint32_t newPc = static_cast<uint32_t>(out.size());
  out.push_back(ins);
  for (size_t k = 0; k < consumed; ++k) oldToNew[pc + k] = newPc;
}

static bool isBlockTerminator(uint8_t op) {
  return op == OP_BR || op == OP_COND_BR || op == OP_RET || op == OP_THROW_EXC ||
         op == OP_UNREACHABLE_TRAP || op == OP_MACRO_BRANCH_LOOP ||
         op == OP_GUARD_FN_ID || op == OP_GUARD_SHAPE;
}

static bool runPassDeadMovAndCleanup(RawFn &fn) {
  const size_t n = fn.ops.size();
  if (n <= 2) return false;
  auto isTarget = buildTargetFlags(fn.ops, fn.handlers);
  std::vector<RawOp> out;
  out.reserve(n);
  std::vector<uint32_t> oldToNew(n + 1, 0);
  bool changed = false;

  for (size_t pc = 0; pc < n;) {
    const uint32_t newPc = static_cast<uint32_t>(out.size());
    const RawOp &o0 = fn.ops[pc];

    // 1. Delete fallthrough `OP_BR(pc + 1)`, self-`OP_MOV`, or dead-store `OP_MOV`/`OP_CONST_*`.
    // Preserve `OP_CONST_*` writes to named locals so debuggers can inspect unread locals.
    if (pc + 1 < n && !wouldEmptyAnyHandler(fn.handlers, pc) &&
        ((o0.op == OP_BR && o0.imm32 == static_cast<int32_t>(pc + 1)) ||
         (o0.op == OP_MOV && o0.dst == o0.a) ||
         ((o0.op == OP_MOV ||
           (isReusableScalarConstOp(o0.op) &&
            !(o0.dst < 512 && fn.isNamedLocal[o0.dst]))) &&
          isRegDeadAfter(fn.ops, fn.handlers, pc + 1, o0.dst)))) {
      oldToNew[pc++] = newPc;
      changed = true;
      continue;
    }

    // 2. Fold `OP_MOV + OP_RET`, `OP_MOV + OP_COND_BR`, or `OP_MOV + (OP_FIELD_SET | OP_ARRAY_SET)` (dead temp).
    if (o0.op == OP_MOV && pc + 2 <= n && !isTarget[pc + 1]) {
      const RawOp &o1 = fn.ops[pc + 1];
      if ((o1.op == OP_RET && o1.a == o0.dst) ||
          (o1.op == OP_COND_BR && o1.a == o0.dst &&
           isRegDeadAtBoth(fn.ops, fn.handlers, pc + 2, static_cast<size_t>(o1.imm32), o0.dst))) {
        RawOp merged = o1;
        merged.a = o0.a;
        emitFusedOp(out, oldToNew, pc, 2, merged);
        changed = true;
        pc += 2;
        continue;
      }
      if ((o1.op == OP_FIELD_SET && o1.dst == o0.dst && o1.a != o0.dst &&
           fn.handlers.empty() && isRegDeadAfter(fn.ops, fn.handlers, pc + 2, o0.dst)) ||
          ((o1.op == OP_ARRAY_SET || o1.op == OP_SCRATCH_SPAN_SET || o1.op == OP_SPAN_SET) &&
           o1.dst == o0.dst && o1.a != o0.dst && o1.b != o0.dst &&
           fn.handlers.empty() && isRegDeadAfter(fn.ops, fn.handlers, pc + 2, o0.dst))) {
        RawOp merged = o1;
        merged.dst = o0.a;
        emitFusedOp(out, oldToNew, pc, 2, merged);
        changed = true;
        pc += 2;
        continue;
      }
      if (o1.op != OP_MOV && !isBlockTerminator(o1.op) &&
          o1.op != OP_ASSERT_NON_NULL && o1.op != OP_MARK_INIT &&
          o1.op != OP_MARK_UNINIT && o1.op != OP_CHECK_INIT &&
          o1.op != OP_MACRO_VEC_MATH && o0.dst != o0.a &&
          (fn.handlers.empty() || !opCanThrow(o1.op)) &&
          opReadsReg(o1, o0.dst) && canRewriteSingleRegReads(o1, o0.dst) &&
          isRegDeadAfter(fn.ops, fn.handlers, pc + 2, o0.dst)) {
        RawOp merged = o1;
        rewriteSingleRegReads(merged, o0.dst, o0.a);
        emitFusedOp(out, oldToNew, pc, 2, merged);
        changed = true;
        pc += 2;
        continue;
      }
    }

    // 3a. Fold `OP_BOOL_NOT + OP_BOOL_NOT + OP_BOOL_NOT` -> single `OP_BOOL_NOT` (exact for all JS values).
    if (o0.op == OP_BOOL_NOT && pc + 3 <= n && !isTarget[pc + 1] && !isTarget[pc + 2] &&
        fn.ops[pc + 1].op == OP_BOOL_NOT && fn.ops[pc + 1].a == o0.dst &&
        fn.ops[pc + 2].op == OP_BOOL_NOT && fn.ops[pc + 2].a == fn.ops[pc + 1].dst) {
      const uint16_t d0 = o0.dst, d1 = fn.ops[pc + 1].dst, d2 = fn.ops[pc + 2].dst;
      if ((d0 == d2 || isRegDeadAfter(fn.ops, fn.handlers, pc + 3, d0)) &&
          (d1 == d2 || isRegDeadAfter(fn.ops, fn.handlers, pc + 3, d1))) {
        RawOp merged = fn.ops[pc + 2];
        merged.a = o0.a;
        emitFusedOp(out, oldToNew, pc, 3, merged);
        changed = true;
        pc += 3;
        continue;
      }
    }

    // 3b. Fold `OP_BOOL_NOT + OP_BOOL_NOT + OP_COND_BR` -> `OP_COND_BR`.
    if (o0.op == OP_BOOL_NOT && pc + 3 <= n && !isTarget[pc + 1] && !isTarget[pc + 2] &&
        fn.ops[pc + 1].op == OP_BOOL_NOT && fn.ops[pc + 1].a == o0.dst &&
        fn.ops[pc + 2].op == OP_COND_BR && fn.ops[pc + 2].a == fn.ops[pc + 1].dst) {
      size_t tgt = static_cast<size_t>(fn.ops[pc + 2].imm32);
      if (isRegDeadAtBoth(fn.ops, fn.handlers, pc + 3, tgt, o0.dst) &&
          isRegDeadAtBoth(fn.ops, fn.handlers, pc + 3, tgt, fn.ops[pc + 1].dst)) {
        RawOp merged = fn.ops[pc + 2];
        merged.a = o0.a;
        emitFusedOp(out, oldToNew, pc, 3, merged);
        changed = true;
        pc += 3;
        continue;
      }
    }

    // 4a. Constant-fold `(OP_CONST_I32 | OP_CONST_U32) + OP_INT_WRAP` (8/-8/16/-16/32/-32).
    if ((o0.op == OP_CONST_I32 || o0.op == OP_CONST_U32) && pc + 2 <= n && !isTarget[pc + 1]) {
      const RawOp &o1 = fn.ops[pc + 1];
      if (o1.op == OP_INT_WRAP && o1.a == o0.dst &&
          (o1.imm32 == 8 || o1.imm32 == -8 || o1.imm32 == 16 || o1.imm32 == -16 ||
           o1.imm32 == 32 || o1.imm32 == -32)) {
        uint32_t raw = static_cast<uint32_t>(o0.imm32);
        uint8_t newOp = OP_CONST_I32;
        int32_t newImm = 0;
        switch (o1.imm32) {
          case 8:   newOp = OP_CONST_I32; newImm = static_cast<int32_t>(static_cast<int8_t>(static_cast<uint8_t>(raw))); break;
          case -8:  newOp = OP_CONST_U32; newImm = static_cast<int32_t>(static_cast<uint8_t>(raw)); break;
          case 16:  newOp = OP_CONST_I32; newImm = static_cast<int32_t>(static_cast<int16_t>(static_cast<uint16_t>(raw))); break;
          case -16: newOp = OP_CONST_U32; newImm = static_cast<int32_t>(static_cast<uint16_t>(raw)); break;
          case -32: newOp = OP_CONST_U32; newImm = static_cast<int32_t>(raw); break;
          default:  newOp = OP_CONST_I32; newImm = static_cast<int32_t>(raw); break;
        }
        RawOp folded = o1;
        folded.op = newOp;
        folded.a = 0;
        folded.b = 0;
        folded.imm32 = newImm;
        if (o1.dst == o0.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + 2, o0.dst)) {
          emitFusedOp(out, oldToNew, pc, 2, folded);
        } else {
          emitFusedOp(out, oldToNew, pc, 1, o0);
          emitFusedOp(out, oldToNew, pc + 1, 1, folded);
        }
        changed = true;
        pc += 2;
        continue;
      }
    }

    // 4b. Eliminate redundant 32-bit `OP_INT_WRAP` before wrapping `OP_CONV_SCALAR` or `OP_INT_WRAP`.
    if (o0.op == OP_INT_WRAP && (o0.imm32 == 32 || o0.imm32 == -32) && pc + 2 <= n && !isTarget[pc + 1]) {
      const RawOp &o1 = fn.ops[pc + 1];
      bool isWrapConv = (o1.op == OP_CONV_SCALAR && o1.a == o0.dst &&
                         (o1.imm32 == 10 || o1.imm32 == 11 || o1.imm32 == 12 ||
                          o1.imm32 == 14 || o1.imm32 == 15 || o1.imm32 == 16));
      bool isWrapInt = (o1.op == OP_INT_WRAP && o1.a == o0.dst &&
                        (o1.imm32 == 8 || o1.imm32 == -8 || o1.imm32 == 16 || o1.imm32 == -16 ||
                         o1.imm32 == 32 || o1.imm32 == -32));
      if ((isWrapConv || isWrapInt) &&
          (o1.dst == o0.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + 2, o0.dst))) {
        RawOp merged = o1;
        merged.a = o0.a;
        emitFusedOp(out, oldToNew, pc, 2, merged);
        changed = true;
        pc += 2;
        continue;
      }
    }

    // 5. Coalesce `producer(dst=tmp); OP_MOV(dst=real, a=tmp)` -> `producer(dst=real)`.
    if (isCoalesceableSingleDstProducer(o0) && pc + 2 <= n && !isTarget[pc + 1]) {
      const RawOp &o1 = fn.ops[pc + 1];
      if (o1.op == OP_MOV && o1.a == o0.dst &&
          (o1.dst == o0.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + 2, o0.dst))) {
        RawOp merged = o0;
        merged.dst = o1.dst;
        emitFusedOp(out, oldToNew, pc, 2, merged);
        changed = true;
        pc += 2;
        continue;
      }
    }

    emitFusedOp(out, oldToNew, pc, 1, o0);
    pc += 1;
  }
  oldToNew[n] = static_cast<uint32_t>(out.size());
  if (changed) { remapTargetsAndHandlers(out, fn.handlers, oldToNew); fn.ops = std::move(out); }
  return changed;
}

static void coalesceOptTrailingMov(const RawFn &fn, const std::vector<uint8_t> &isTarget,
                                   size_t movPc, uint16_t resReg, size_t &consumed, uint16_t &finalDst) {
  finalDst = resReg;
  if (movPc < fn.ops.size() && !isTarget[movPc]) {
    const RawOp &m = fn.ops[movPc];
    if (m.op == OP_MOV && m.a == resReg &&
        (m.dst == resReg || isRegDeadAfter(fn.ops, fn.handlers, movPc + 1, resReg))) {
      consumed += 1;
      finalDst = m.dst;
    }
  }
}

static bool matchCmpBranchSeq(const RawFn &fn, const std::vector<uint8_t> &isTarget, size_t pc,
                              bool &invOut, size_t &consumedOut, size_t &tgtOut) {
  const size_t n = fn.ops.size();
  const RawOp &o0 = fn.ops[pc];
  if (pc + 3 <= n && !isTarget[pc + 1] && !isTarget[pc + 2] &&
      fn.ops[pc + 1].op == OP_BOOL_NOT && fn.ops[pc + 1].a == o0.dst &&
      fn.ops[pc + 2].op == OP_COND_BR && fn.ops[pc + 2].a == fn.ops[pc + 1].dst) {
    invOut = true; consumedOut = 3; tgtOut = static_cast<size_t>(fn.ops[pc + 2].imm32);
    return isRegDeadAtBoth(fn.ops, fn.handlers, pc + 3, tgtOut, o0.dst) &&
           isRegDeadAtBoth(fn.ops, fn.handlers, pc + 3, tgtOut, fn.ops[pc + 1].dst);
  }
  if (pc + 2 <= n && !isTarget[pc + 1] &&
      fn.ops[pc + 1].op == OP_COND_BR && fn.ops[pc + 1].a == o0.dst) {
    invOut = false; consumedOut = 2; tgtOut = static_cast<size_t>(fn.ops[pc + 1].imm32);
    return isRegDeadAtBoth(fn.ops, fn.handlers, pc + 2, tgtOut, o0.dst);
  }
  return false;
}

static uint8_t invertIntCmpOp(uint8_t op) {
  switch (op) {
    case OP_LT_U32: return OP_GE_U32; case OP_LE_U32: return OP_GT_U32;
    case OP_GT_U32: return OP_LE_U32; case OP_GE_U32: return OP_LT_U32;
    case OP_LT_I64: return OP_GE_I64; case OP_LE_I64: return OP_GT_I64;
    case OP_GT_I64: return OP_LE_I64; case OP_GE_I64: return OP_LT_I64;
    case OP_LT_U64: return OP_GE_U64; case OP_LE_U64: return OP_GT_U64;
    case OP_GT_U64: return OP_LE_U64; case OP_GE_U64: return OP_LT_U64;
    default: return 0;
  }
}

static bool runPassDeterministicMacrosAndBranches(RawFn &fn, const HirFunction &hirFn, bool isV3) {
  const size_t n = fn.ops.size();
  if (n <= 2) return false;
  auto isTarget = buildTargetFlags(fn.ops, fn.handlers);
  auto provenI32 = computeProvenI32Regs(fn, hirFn);
  std::vector<RawOp> out;
  out.reserve(n);
  std::vector<uint32_t> oldToNew(n + 1, 0);
  bool changed = false;

  auto emitMacro = [&](size_t &curPc, size_t consumed, RawOp ins, uint8_t newOp,
                       uint16_t dst, uint16_t a, uint16_t b, int32_t imm32) {
    ins.op = newOp; ins.dst = dst; ins.a = a; ins.b = b; ins.imm32 = imm32;
    emitFusedOp(out, oldToNew, curPc, consumed, ins);
    changed = true;
    curPc += consumed;
  };
  auto emitInvCmpBr = [&](size_t &curPc, RawOp cmpIns, uint8_t newOp, int32_t newImm) {
    uint32_t newPc = static_cast<uint32_t>(out.size());
    cmpIns.op = newOp; cmpIns.imm32 = newImm;
    RawOp condIns = fn.ops[curPc + 2]; condIns.a = cmpIns.dst;
    out.push_back(cmpIns); out.push_back(condIns);
    oldToNew[curPc] = oldToNew[curPc + 1] = newPc; oldToNew[curPc + 2] = newPc + 1;
    changed = true; curPc += 3;
  };
  auto pickOther = [](const RawOp &op, uint16_t reg) -> uint16_t {
    return (op.a == reg && op.b != reg) ? op.b : (op.b == reg && op.a != reg) ? op.a : 0xFFFF;
  };

  for (size_t pc = 0; pc < n;) {
    const RawOp &o0 = fn.ops[pc];
    const bool afterLoopFuel = (pc > 0 && fn.ops[pc - 1].op == OP_FUEL && fn.ops[pc - 1].a == 2);

    if (isV3) {
      // M1: `const_i32(imm29) + mul_i32 + (add_i32 | sub_i32)` [+ mov] -> `scale_add/sub_i32`
      if (o0.op == OP_CONST_I32 && o0.imm32 >= kMacroImm29Min && o0.imm32 <= kMacroImm29Max &&
          pc + 3 <= n && !isTarget[pc + 1] && !isTarget[pc + 2]) {
        const RawOp &o1 = fn.ops[pc + 1], &o2 = fn.ops[pc + 2];
        if (o1.op == OP_MUL_I32 && (o2.op == OP_ADD_I32 || o2.op == OP_SUB_I32)) {
          uint16_t aReg = pickOther(o1, o0.dst);
          uint16_t bReg = (o2.op == OP_ADD_I32) ? pickOther(o2, o1.dst)
                                                : ((o2.a == o1.dst && o2.b != o1.dst) ? o2.b : 0xFFFF);
          if (aReg != 0xFFFF && bReg != 0xFFFF && bReg != o0.dst) {
            size_t consumed = 3; uint16_t finalDst = 0;
            coalesceOptTrailingMov(fn, isTarget, pc + 3, o2.dst, consumed, finalDst);
            if ((finalDst == o0.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + consumed, o0.dst)) &&
                (finalDst == o1.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + consumed, o1.dst))) {
              uint8_t sub = (o2.op == OP_ADD_I32) ? MACRO_SCALE_ADD_I32 : MACRO_SCALE_SUB_I32;
              emitMacro(pc, consumed, o0, OP_MACRO_ARITH_I32, finalDst, aReg, bReg, packMacroImm29(sub, o0.imm32));
              continue;
            }
          }
        }
      }

      // M2/M3: `(add|mul)_i32 + const_i32(imm29) + (mul|add)_i32` [+ mov] -> `add_mul_imm` / `mul_add_imm`
      if ((o0.op == OP_ADD_I32 || o0.op == OP_MUL_I32) &&
          pc + 3 <= n && !isTarget[pc + 1] && !isTarget[pc + 2]) {
        const RawOp &o1 = fn.ops[pc + 1], &o2 = fn.ops[pc + 2];
        bool isAddMul = (o0.op == OP_ADD_I32 && o2.op == OP_MUL_I32);
        bool isMulAdd = (o0.op == OP_MUL_I32 && o2.op == OP_ADD_I32);
        if ((isAddMul || isMulAdd) && o1.op == OP_CONST_I32 && o1.dst != o0.dst &&
            o1.imm32 >= kMacroImm29Min && o1.imm32 <= kMacroImm29Max &&
            ((o2.a == o0.dst && o2.b == o1.dst) || (o2.b == o0.dst && o2.a == o1.dst))) {
          size_t consumed = 3; uint16_t finalDst = 0;
          coalesceOptTrailingMov(fn, isTarget, pc + 3, o2.dst, consumed, finalDst);
          if ((finalDst == o0.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + consumed, o0.dst)) &&
              (finalDst == o1.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + consumed, o1.dst))) {
            uint8_t sub = isAddMul ? MACRO_ADD_MUL_IMM_I32 : MACRO_MUL_ADD_IMM_I32;
            emitMacro(pc, consumed, o0, OP_MACRO_ARITH_I32, finalDst, o0.a, o0.b, packMacroImm29(sub, o1.imm32));
            continue;
          }
        }
      }

      // M4/M5: `mul_i32 + (add|sub)_i32` -> `madd/msub_i32`; `shl_i32 + add_i32` -> `shl_add_i32`
      if ((o0.op == OP_MUL_I32 || (o0.op == OP_SHL_I32 && (o0.imm32 == 0 || o0.imm32 == 32))) &&
          pc + 2 <= n && !isTarget[pc + 1]) {
        const RawOp &o1 = fn.ops[pc + 1];
        uint16_t cReg = 0xFFFF; uint8_t sub = 0;
        if (o1.op == OP_ADD_I32) {
          sub = (o0.op == OP_MUL_I32) ? MACRO_MADD_I32 : MACRO_SHL_ADD_I32;
          cReg = pickOther(o1, o0.dst);
        } else if (o0.op == OP_MUL_I32 && o1.op == OP_SUB_I32 && o1.a == o0.dst && o1.b != o0.dst) {
          sub = MACRO_MSUB_I32; cReg = o1.b;
        }
        if (cReg != 0xFFFF) {
          size_t consumed = 2; uint16_t finalDst = 0;
          coalesceOptTrailingMov(fn, isTarget, pc + 2, o1.dst, consumed, finalDst);
          if (finalDst == o0.dst || isRegDeadAfter(fn.ops, fn.handlers, pc + consumed, o0.dst)) {
            emitMacro(pc, consumed, o0, OP_MACRO_ARITH_I32, finalDst, o0.a, o0.b, packMacroRegs(sub, cReg));
            continue;
          }
        }
      }

      // M6: Non-header `const_i32(imm29) + (lt_i32 + cond_br | ge_i32 + bool_not + cond_br)` -> `br_if_lt_imm_i32`
      if (o0.op == OP_CONST_I32 && !afterLoopFuel &&
          o0.imm32 >= kMacroImm29Min && o0.imm32 <= kMacroImm29Max && pc + 3 <= n && !isTarget[pc + 1]) {
        const RawOp &o1 = fn.ops[pc + 1];
        bool inv = false; size_t cmpConsumed = 0, tgt = 0;
        if ((o1.op == OP_LT_I32 || o1.op == OP_GE_I32) && o1.b == o0.dst && o1.a != o0.dst &&
            matchCmpBranchSeq(fn, isTarget, pc + 1, inv, cmpConsumed, tgt) &&
            ((o1.op == OP_LT_I32 && !inv) || (o1.op == OP_GE_I32 && inv)) && tgt <= 0xFFFF &&
            isRegDeadAtBoth(fn.ops, fn.handlers, pc + 1 + cmpConsumed, tgt, o0.dst)) {
          emitMacro(pc, 1 + cmpConsumed, o1, OP_MACRO_BRANCH_LOOP, static_cast<uint16_t>(tgt), o1.a, 0,
                    packMacroImm29(MACRO_BR_IF_LT_IMM_I32, o0.imm32));
          continue;
        }
      }

      // M7: Non-header `(lt|le|gt|ge)_i32 + [bool_not +] cond_br` -> inverted `cmp + cond_br`
      // (keeps adjacent `cmp + cond_br` so VM superinstructions fuse into sidecar-free `brIfCmp`).
      if ((o0.op >= OP_LT_I32 && o0.op <= OP_GE_I32) && !afterLoopFuel) {
        bool inv = false; size_t consumed = 0, tgt = 0;
        if (matchCmpBranchSeq(fn, isTarget, pc, inv, consumed, tgt) && inv) {
          static constexpr uint8_t kInv[4] = {OP_GE_I32, OP_GT_I32, OP_LE_I32, OP_LT_I32};
          emitInvCmpBr(pc, o0, kInv[static_cast<uint8_t>(o0.op - OP_LT_I32)], o0.imm32);
          continue;
        }
      }
    }

    // M8: `OP_STRICT_EQ + [OP_BOOL_NOT +] OP_COND_BR` -> inverted `strict_eq + cond_br`
    // (preserves VM sidecar-free `brIfCmp` fusion instead of cold `OP_MACRO_BRANCH_LOOP`).
    if (o0.op == OP_STRICT_EQ && (o0.imm32 == 0 || o0.imm32 == 1)) {
      bool inv = false; size_t consumed = 0, tgt = 0;
      if (matchCmpBranchSeq(fn, isTarget, pc, inv, consumed, tgt) && inv) {
        bool isNe = (o0.imm32 == 0);
        emitInvCmpBr(pc, o0, OP_STRICT_EQ, isNe ? 1 : 0);
        continue;
      }
    }

    // M9: Non-header integer `(lt|le|gt|ge)_{u32|i64|u64} + bool_not + cond_br` -> inverted `cmp + cond_br`
    if (uint8_t invOp = invertIntCmpOp(o0.op)) {
      bool inv = false; size_t consumed = 0, tgt = 0;
      if (!((o0.op >= OP_LT_U32 && o0.op <= OP_GE_U32) && afterLoopFuel) &&
          matchCmpBranchSeq(fn, isTarget, pc, inv, consumed, tgt) && inv) {
        emitInvCmpBr(pc, o0, invOp, o0.imm32);
        continue;
      }
    }

    emitFusedOp(out, oldToNew, pc, 1, o0);
    pc += 1;
  }
  oldToNew[n] = static_cast<uint32_t>(out.size());
  if (changed) { remapTargetsAndHandlers(out, fn.handlers, oldToNew); fn.ops = std::move(out); }
  return changed;
}

static bool isLoopBackedgeIncConst(const std::vector<RawOp> &ops, const std::vector<uint8_t> &isTarget, size_t pc) {
  const size_t n = ops.size();
  if (pc + 3 > n || isTarget[pc + 1]) return false;
  const RawOp &c0 = ops[pc], &c1 = ops[pc + 1];
  bool isInc = (c0.op == OP_CONST_I32 && c1.op == OP_ADD_I32) || (c0.op == OP_CONST_U32 && c1.op == OP_ADD_DYN);
  if (!isInc || (c1.a != c0.dst && c1.b != c0.dst)) return false;
  if (!isTarget[pc + 2] && ops[pc + 2].op == OP_BR) return true;
  return pc + 4 <= n && !isTarget[pc + 2] && !isTarget[pc + 3] && ops[pc + 2].op == OP_MOV && ops[pc + 3].op == OP_BR;
}

static bool runPassBasicBlockConstReuse(RawFn &fn) {
  const size_t n = fn.ops.size();
  if (n <= 3) return false;
  auto isTarget = buildTargetFlags(fn.ops, fn.handlers);
  std::vector<uint8_t> deleted(n, 0);
  bool anyDeleted = false;
  struct ConstEntry { uint8_t op; int32_t imm32; uint16_t reg; };
  std::vector<ConstEntry> liveConsts;
  auto invalidateReg = [&](uint16_t r) {
    liveConsts.erase(std::remove_if(liveConsts.begin(), liveConsts.end(),
                                    [r](const ConstEntry &e) { return e.reg == r; }),
                     liveConsts.end());
  };

  for (size_t pc = 0; pc < n; ++pc) {
    if (isTarget[pc]) liveConsts.clear();
    const RawOp &ins = fn.ops[pc];
    if (isReusableScalarConstOp(ins.op) && pc + 1 < n &&
        !wouldEmptyAnyHandler(fn.handlers, pc) && !isLoopBackedgeIncConst(fn.ops, isTarget, pc)) {
      uint16_t cachedReg = 0xFFFF;
      for (const auto &ce : liveConsts) {
        if (ce.op == ins.op && ce.imm32 == ins.imm32 && ce.reg != ins.dst) { cachedReg = ce.reg; break; }
      }
      if (cachedReg != 0xFFFF) {
        uint16_t tmp = ins.dst;
        size_t j = pc + 1, endJ = pc + 1;
        bool canReplace = false;
        while (j < n && !isTarget[j]) {
          const RawOp &u = fn.ops[j];
          bool readsTmp = opReadsReg(u, tmp);
          if (readsTmp && !canRewriteSingleRegReads(u, tmp)) break;
          bool killsTmp = opKillsRegOnNormalFlow(u, tmp);
          bool killsCached = opKillsRegOnNormalFlow(u, cachedReg) ||
                             (u.op == OP_MACRO_VEC_MATH && cachedReg >= u.dst && cachedReg < u.dst + 3);
          if (killsTmp && !readsTmp) { endJ = j; canReplace = true; break; }
          if (isBlockTerminator(u.op)) {
            endJ = j + 1;
            if (u.op == OP_COND_BR) canReplace = isRegDeadAtBoth(fn.ops, fn.handlers, j + 1, static_cast<size_t>(u.imm32), tmp);
            else if (u.op == OP_MACRO_BRANCH_LOOP || u.op == OP_GUARD_FN_ID || u.op == OP_GUARD_SHAPE)
              canReplace = isRegDeadAtBoth(fn.ops, fn.handlers, j + 1, u.dst, tmp);
            else if (u.op == OP_BR) canReplace = isRegDeadAfter(fn.ops, fn.handlers, static_cast<size_t>(u.imm32), tmp);
            else canReplace = true;
            break;
          }
          if (killsTmp || (readsTmp && isRegDeadAfter(fn.ops, fn.handlers, j + 1, tmp))) { endJ = j + 1; canReplace = true; break; }
          if (killsCached) { endJ = j + 1; canReplace = isRegDeadAfter(fn.ops, fn.handlers, j + 1, tmp); break; }
          ++j;
        }
        if (canReplace) {
          for (size_t k = pc + 1; k < endJ; ++k) {
            if (opReadsReg(fn.ops[k], tmp)) rewriteSingleRegReads(fn.ops[k], tmp, cachedReg);
          }
          deleted[pc] = 1; anyDeleted = true; continue;
        }
      }
      invalidateReg(ins.dst);
      liveConsts.push_back({ins.op, ins.imm32, ins.dst});
      continue;
    }
    if (ins.op == OP_MACRO_VEC_MATH) { for (uint16_t k = 0; k < 3; ++k) invalidateReg(static_cast<uint16_t>(ins.dst + k)); }
    else if (ins.op == OP_MACRO_BRANCH_LOOP && unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32) invalidateReg(ins.a);
    else if (opKillsRegOnNormalFlow(ins, ins.dst)) invalidateReg(ins.dst);
    if (isBlockTerminator(ins.op)) liveConsts.clear();
  }

  if (!anyDeleted) return false;
  std::vector<RawOp> out; out.reserve(n);
  std::vector<uint32_t> oldToNew(n + 1, 0);
  for (size_t pc = 0; pc < n; ++pc) {
    oldToNew[pc] = static_cast<uint32_t>(out.size());
    if (!deleted[pc]) out.push_back(fn.ops[pc]);
  }
  oldToNew[n] = static_cast<uint32_t>(out.size());
  remapTargetsAndHandlers(out, fn.handlers, oldToNew);
  fn.ops = std::move(out);
  return true;
}

} // namespace

// ============================================================================
// Public Entry Points
// ============================================================================

static void emitGuardedHotFallback(FnCompiler &fc, uint16_t dst, uint16_t argBase,
                                   uint16_t callArgc, uint32_t calleeFnIdx,
                                   int32_t vtableSlot, llvm::StringRef retType,
                                   const HirSpan &callSpan) {
  const uint8_t fallbackOp = (vtableSlot >= 0) ? OP_CALL_VTABLE : OP_CALL_HOT;
  const int32_t fallbackImm = (vtableSlot >= 0) ? vtableSlot : static_cast<int32_t>(calleeFnIdx);
  llvm::StringRef rt = retType.trim();
  const bool isI8 = (rt == "i8"), isI16 = (rt == "i16"), isI32 = (rt == "i32");
  const bool isU8 = (rt == "u8"), isU16 = (rt == "u16"), isU32 = (rt == "u32");
  const bool isI64 = (rt == "i64" || rt == "isize");
  const bool isU64 = (rt == "u64" || rt == "usize");
  const bool isF32 = (rt == "f32"), isF16 = (rt == "f16");
  const bool isF64 = (rt == "f64" || rt == "number");
  const bool isBool = (rt == "bool" || rt == "boolean");
  const bool isScalar = isI8 || isI16 || isI32 || isU8 || isU16 || isU32 ||
                        isI64 || isU64 || isF32 || isF16 || isF64 || isBool;
  if (!isScalar) {
    fc.emit(fallbackOp, dst, argBase, callArgc, fallbackImm, callSpan);
    return;
  }
  // Keep cold fallback OP_CALL_HOT / OP_CALL_VTABLE off `dst` and re-tag via a fixed-scalar
  // op so predecode static-scalar inference preserves `_SS` promotion and avoids
  // VM_POLYMORPHIC_REG_WEB regressions (relies on tag-checked OP_INT_WRAP on the VM side).
  uint16_t hotRet = fc.allocRefReg();
  fc.emit(fallbackOp, hotRet, argBase, callArgc, fallbackImm, callSpan);
  if (isI8) fc.emit(OP_INT_WRAP, dst, hotRet, 0, 8, callSpan);
  else if (isI16) fc.emit(OP_INT_WRAP, dst, hotRet, 0, 16, callSpan);
  else if (isI32) fc.emit(OP_INT_WRAP, dst, hotRet, 0, 32, callSpan);
  else if (isU8) fc.emit(OP_INT_WRAP, dst, hotRet, 0, -8, callSpan);
  else if (isU16) fc.emit(OP_INT_WRAP, dst, hotRet, 0, -16, callSpan);
  else if (isU32) fc.emit(OP_INT_WRAP, dst, hotRet, 0, -32, callSpan);
  else if (isI64) fc.emit(OP_INT_WRAP, dst, hotRet, 0, 64, callSpan);
  else if (isU64) fc.emit(OP_INT_WRAP, dst, hotRet, 0, -64, callSpan);
  else if (isF16) fc.emit(OP_F16_ROUND, dst, hotRet, 0, 0, callSpan);
  else if (isF32) fc.emit(OP_F32_ROUND, dst, hotRet, 0, 0, callSpan);
  else if (isF64) fc.emit(OP_CONV_SCALAR, dst, hotRet, 0, 9, callSpan);
  else {
    uint16_t nb = fc.allocTypedReg("bool");
    fc.emit(OP_BOOL_NOT, nb, hotRet, 0, 0, callSpan);
    fc.emit(OP_BOOL_NOT, dst, nb, 0, 0, callSpan);
  }
}

enum ThisDerefStatus : uint8_t {
  TDS_NONE = 0,
  TDS_DEREFED = 1,
  TDS_BLOCKED = 2,
};

static ThisDerefStatus checkThisDerefExpr(const HirExpr *e) {
  if (!e) return TDS_NONE;
  if (isTrivialLeafExprKind(e->kind)) return TDS_NONE;
  if (e->kind == "prop_get") {
    ThisDerefStatus rs = checkThisDerefExpr(e->receiver.get());
    if (rs != TDS_NONE) return rs;
    if (e->receiver && e->receiver->kind == "this" && !e->optional) return TDS_DEREFED;
    return TDS_BLOCKED;
  }
  if (e->kind == "prop_set") {
    ThisDerefStatus rs = checkThisDerefExpr(e->receiver.get());
    if (rs != TDS_NONE) return rs;
    ThisDerefStatus vs = checkThisDerefExpr(e->right.get());
    if (vs == TDS_DEREFED) return TDS_DEREFED;
    if (vs == TDS_BLOCKED) return TDS_BLOCKED;
    if (e->receiver && e->receiver->kind == "this" && !e->optional) return TDS_DEREFED;
    return TDS_BLOCKED;
  }
  if (e->kind == "assign") {
    if (e->left && e->left->kind == "local") return checkThisDerefExpr(e->right.get());
    if (e->left && e->left->kind == "prop_get" && e->op == "=") {
      ThisDerefStatus rs = checkThisDerefExpr(e->left->receiver.get());
      if (rs != TDS_NONE) return rs;
      ThisDerefStatus vs = checkThisDerefExpr(e->right.get());
      if (vs == TDS_DEREFED) return TDS_DEREFED;
      if (vs == TDS_BLOCKED) return TDS_BLOCKED;
      if (e->left->receiver && e->left->receiver->kind == "this" && !e->left->optional) return TDS_DEREFED;
    }
    return TDS_BLOCKED;
  }
  if (e->kind == "binary" || e->kind == "compare") {
    ThisDerefStatus ls = checkThisDerefExpr(e->left.get());
    if (ls != TDS_NONE) return ls;
    if (e->op == "&&" || e->op == "||" || e->op == "<<" || e->op == ">>" || e->op == ">>>") {
      return TDS_BLOCKED;
    }
    return checkThisDerefExpr(e->right.get());
  }
  if (e->kind == "unary") {
    ThisDerefStatus ls = checkThisDerefExpr(e->left.get());
    if (ls != TDS_NONE) return ls;
    return (e->op == "++" || e->op == "--") ? TDS_BLOCKED : TDS_NONE;
  }
  if (e->kind == "ternary") {
    ThisDerefStatus cs = checkThisDerefExpr(e->cond.get());
    if (cs != TDS_NONE) return cs;
    return (checkThisDerefExpr(e->thenExpr.get()) == TDS_DEREFED &&
            checkThisDerefExpr(e->elseExpr.get()) == TDS_DEREFED)
               ? TDS_DEREFED
               : TDS_BLOCKED;
  }
  return TDS_BLOCKED;
}

static ThisDerefStatus checkThisDerefStmts(const std::vector<HirStmt> &stmts);

static ThisDerefStatus checkThisDerefStmt(const HirStmt &s) {
  if (s.kind == "var") return s.expr ? checkThisDerefExpr(s.expr.get()) : TDS_NONE;
  if (s.kind == "expr") return checkThisDerefExpr(s.expr.get());
  if (s.kind == "return") {
    return (s.expr && checkThisDerefExpr(s.expr.get()) == TDS_DEREFED) ? TDS_DEREFED : TDS_BLOCKED;
  }
  if (s.kind == "if") {
    ThisDerefStatus cs = checkThisDerefExpr(s.cond.get());
    if (cs != TDS_NONE) return cs;
    return (checkThisDerefStmts(s.thenStmts) == TDS_DEREFED &&
            checkThisDerefStmts(s.elseStmts) == TDS_DEREFED)
               ? TDS_DEREFED
               : TDS_BLOCKED;
  }
  if (s.kind == "block") return checkThisDerefStmts(s.body);
  return TDS_BLOCKED;
}

static ThisDerefStatus checkThisDerefStmts(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    ThisDerefStatus st = checkThisDerefStmt(s);
    if (st != TDS_NONE) return st;
  }
  return TDS_NONE;
}

struct InlineFcStateSnapshot {
  std::vector<std::map<std::string, uint16_t>> scopes;
  std::map<std::string, std::string> localTypes;
  std::set<std::string> dynInitLocals;
  std::map<std::string, FnCompiler::EcsVarBinding> ecsBindings;
  uint16_t thisReg = 0xFFFF;
  uint16_t lastDebugFileId = 0xFFFF;
  uint32_t lastDebugLine = 0;
  uint32_t lastDebugCol = 0;

  explicit InlineFcStateSnapshot(FnCompiler &fc)
      : scopes(std::move(fc.scopes)),
        localTypes(std::move(fc.localTypes)),
        dynInitLocals(std::move(fc.dynInitLocals)),
        ecsBindings(std::move(fc.ecsBindings)),
        thisReg(fc.thisReg),
        lastDebugFileId(fc.lastDebugFileId),
        lastDebugLine(fc.lastDebugLine),
        lastDebugCol(fc.lastDebugCol) {
    fc.scopes.clear();
    fc.scopes.emplace_back();
    fc.localTypes.clear();
    fc.dynInitLocals.clear();
    fc.ecsBindings.clear();
    fc.thisReg = 0xFFFF;
  }

  void restore(FnCompiler &fc) {
    fc.scopes = std::move(scopes);
    fc.localTypes = std::move(localTypes);
    fc.dynInitLocals = std::move(dynInitLocals);
    fc.ecsBindings = std::move(ecsBindings);
    fc.thisReg = thisReg;
    fc.lastDebugFileId = lastDebugFileId;
    fc.lastDebugLine = lastDebugLine;
    fc.lastDebugCol = lastDebugCol;
  }
};

static std::vector<uint16_t> emitInlinedArgs(FnCompiler &fc, const HirExpr *e,
                                             const HirFunction &calleeFn, size_t thisOff,
                                             uint16_t argBase, bool needGuard,
                                             const HirSpan &callSpan) {
  const uint16_t userArgc = static_cast<uint16_t>(e->args.size());
  const uint16_t argSlotOff = static_cast<uint16_t>(thisOff > 0 || e->kind == "method_call" || e->kind == "new" ? 1 : 0);
  std::vector<uint16_t> evalArgRegs;
  evalArgRegs.reserve(userArgc);
  const llvm::StringRef targetRef(e->target);
  const bool isP4Method = targetRef.starts_with("p4:m_");
  const bool isP4BsBin = isP4Method && (targetRef.ends_with("_union_with") ||
                                        targetRef.ends_with("_intersect_with") ||
                                        targetRef.ends_with("_difference_with"));
  for (uint16_t i = 0; i < userArgc; ++i) {
    const auto &cp = calleeFn.params[thisOff + i];
    uint16_t target = needGuard ? static_cast<uint16_t>(argBase + argSlotOff + i)
                                : fc.allocTypedReg(cp.type);
    uint16_t v = fc.compileExpr(e->args[i].get());
    if ((isP4Method && i == 0) || (isP4BsBin && i == 1)) {
      if (target != v) fc.emit(OP_MOV, target, v, 0, 0, callSpan);
    } else {
      fc.emitValueCloneIfNeeded(target, v, e->args[i] ? e->args[i]->type : "", e->args[i].get(), callSpan);
    }
    evalArgRegs.push_back(target);
  }
  return evalArgRegs;
}

static bool emitInlinedBodyAndFinish(FnCompiler &fc, const HirFunction &calleeFn,
                                     uint32_t calleeFnIdx, size_t thisOff,
                                     const std::vector<uint16_t> &evalArgRegs,
                                     uint16_t boundThisReg, const std::string &thisTy,
                                     uint16_t frameDstReg, const std::string &frameRetTy,
                                     bool emitFallbackUndef, bool needGuard,
                                     size_t guardIdx, uint16_t argBase, uint16_t callArgc,
                                     int32_t fallbackVtableSlot, uint16_t callDst,
                                     uint16_t inlineMark, size_t spanCnt, size_t bvCnt,
                                     const HirSpan &callSpan) {
  InlineFcStateSnapshot snap(fc);
  if (boundThisReg != 0xFFFF) {
    fc.thisReg = boundThisReg;
    fc.defineLocal("this", boundThisReg, thisTy);
  }
  const uint16_t userArgc = static_cast<uint16_t>(evalArgRegs.size());
  for (uint16_t i = 0; i < userArgc; ++i) {
    uint16_t paramReg = evalArgRegs[i];
    const auto &cp = calleeFn.params[thisOff + i];
    // Skip copy when `cp.name` is never mutated inside `calleeFn.body`: `evalArgRegs[i]`
    // is a dedicated slot past `inlineMark` and the guarded fallback is unreachable once
    // `OP_GUARD_FN_ID` succeeds.
    if (needGuard && isLocalMutatedInStmts(calleeFn.body, cp.name)) {
      paramReg = fc.allocTypedReg(cp.type);
      fc.emit(OP_MOV, paramReg, evalArgRegs[i], 0, 0, cp.span);
    }
    fc.defineLocal(cp.name, paramReg, cp.type);
  }
  fc.inlineFrames.push_back({calleeFn.id, frameRetTy, frameDstReg, {}});
  fc.compileStmts(calleeFn.body);
  auto retPatches = std::move(fc.inlineFrames.back().returnPatches);
  fc.inlineFrames.pop_back();
  const bool endedWithRetBr = !retPatches.empty() && retPatches.back() + 1 == fc.out.ops.size();
  if (emitFallbackUndef && !endedWithRetBr) {
    fc.emit(OP_CONST_UNDEF, callDst, 0, 0, 0, callSpan);
  }
  snap.restore(fc);

  if (needGuard) {
    size_t brAfterInline = endedWithRetBr ? SIZE_MAX : fc.emit(OP_BR, 0, 0, 0, 0, callSpan);
    fc.out.ops[guardIdx].dst = static_cast<uint16_t>(fc.curPc());
    if (frameDstReg == 0xFFFF) {
      uint16_t tmpRet = fc.allocRefReg();
      fc.emit(OP_CALL_HOT, tmpRet, argBase, callArgc, static_cast<int32_t>(calleeFnIdx), callSpan);
    } else {
      emitGuardedHotFallback(fc, callDst, argBase, callArgc, calleeFnIdx,
                             fallbackVtableSlot, calleeFn.returnType, callSpan);
    }
    uint32_t joinPc = fc.curPc();
    if (brAfterInline != SIZE_MAX) fc.patchJump(brAfterInline, joinPc);
    for (size_t rp : retPatches) fc.patchJump(rp, joinPc);
  } else {
    uint32_t joinPc = fc.curPc();
    for (size_t rp : retPatches) fc.patchJump(rp, joinPc);
  }
  if (fc.spanScopes.back().size() == spanCnt && fc.byteViewScopes.back().size() == bvCnt) {
    fc.rewindTempRegs(inlineMark);
  }
  return true;
}

static bool hasValueReturnStmt(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    if (s.kind == "return" && s.expr != nullptr && s.expr->kind != "this") return true;
    if (hasValueReturnStmt(s.thenStmts) || hasValueReturnStmt(s.elseStmts) || hasValueReturnStmt(s.body)) return true;
    for (const auto &cs : s.cases) {
      if (hasValueReturnStmt(cs.body)) return true;
    }
  }
  return false;
}

bool tryInlineMicroLeafCtor(FnCompiler &fc, const HirExpr *e, const HirTypeDecl *td,
                            const HirFunction &ctorFn, uint32_t ctorFnIdx,
                            uint16_t objDst, const HirSpan &newSpan) {
  if (!td || td->isAbi || !td->baseClass.empty() || ctorFn.kind != "constructor") return false;
  const size_t thisOff =
      (!ctorFn.params.empty() && ctorFn.params[0].name == "this") ? 1 : 0;
  if (e->args.size() + thisOff != ctorFn.params.size() ||
      hasValueReturnStmt(ctorFn.body) ||
      !isCommonMicroLeafCalleeEligible(fc, ctorFn, /*enforceCallerStmtCap=*/true)) {
    return false;
  }

  const uint16_t callArgc = static_cast<uint16_t>(1 + e->args.size());
  const bool needGuard = fc.mc.opts.useHotCalls;
  const uint16_t inlineMark = fc.nextReg;
  const size_t spanCnt = fc.spanScopes.back().size();
  const size_t bvCnt = fc.byteViewScopes.back().size();

  uint16_t argBase = needGuard ? fc.allocContig(callArgc) : 0;
  if (needGuard) fc.emit(OP_MOV, argBase, objDst, 0, 0, newSpan);
  auto evalArgRegs = emitInlinedArgs(fc, e, ctorFn, thisOff, argBase, needGuard, newSpan);

  size_t guardIdx = SIZE_MAX;
  if (needGuard) {
    guardIdx = fc.emit(OP_GUARD_FN_ID, 0, 0xFFFF, GUARD_DIRECT_FN_UNPATCHED,
                       static_cast<int32_t>(ctorFnIdx), newSpan);
  }
  fc.emit(OP_FUEL, 0, 1, 0, 0, ctorFn.span);
  std::string thisTy = (thisOff == 1) ? ctorFn.params[0].type : td->id;
  // Pass 0xFFFF as dstReg so bare `return;` / `return this;` never overwrites `objDst`.
  return emitInlinedBodyAndFinish(fc, ctorFn, ctorFnIdx, thisOff, evalArgRegs,
                                  objDst, thisTy, 0xFFFF, "void", /*emitFallbackUndef=*/false,
                                  needGuard, guardIdx, argBase, callArgc, -1, objDst,
                                  inlineMark, spanCnt, bvCnt, newSpan);
}

bool tryInlineMicroLeafCall(FnCompiler &fc, const HirExpr *e, const HirFunction &calleeFn,
                            uint32_t calleeFnIdx, uint16_t dst, const HirSpan &callSpan) {
  if (!isMicroLeafInlineCandidate(fc, calleeFn, e)) return false;

  const bool isMethod = (e->kind == "method_call");
  const bool isVirtual = (isMethod && e->vtableSlot >= 0);
  const bool needGuard = fc.mc.opts.useHotCalls;
  int32_t concreteTypeId = -1;
  if (isVirtual) {
    if (checkThisDerefStmts(calleeFn.body) != TDS_DEREFED) return false;
    std::string recvKey = stripGenericTypeKey(e->receiver->type);
    const HirTypeDecl *recvTd = recvKey.empty() ? nullptr : fc.mc.prog.findType(recvKey);
    if (recvTd && recvTd->kind != "interface" && !recvTd->isAbi && recvTd->numericTypeId >= 0) {
      concreteTypeId = recvTd->numericTypeId;
    } else if (needGuard) {
      return false;
    }
  }

  const size_t thisOff =
      (isMethod && !calleeFn.params.empty() && calleeFn.params[0].name == "this") ? 1 : 0;
  const uint16_t callArgc = static_cast<uint16_t>((isMethod ? 1 : 0) + e->args.size());
  const uint16_t inlineMark = fc.nextReg;
  const size_t spanCnt = fc.spanScopes.back().size();
  const size_t bvCnt = fc.byteViewScopes.back().size();

  uint16_t argBase = needGuard && callArgc > 0 ? fc.allocContig(callArgc) : 0;
  uint16_t recvReg = 0xFFFF;
  if (isMethod) {
    recvReg = needGuard ? argBase : fc.allocRefReg();
    fc.compileExpr(e->receiver.get(), recvReg);
  }
  auto evalArgRegs = emitInlinedArgs(fc, e, calleeFn, thisOff, argBase, needGuard, callSpan);

  size_t guardIdx = SIZE_MAX;
  if (needGuard) {
    if (isVirtual) {
      guardIdx = fc.emit(OP_GUARD_FN_ID, 0, recvReg, GUARD_VTABLE_TYPE_ID,
                         concreteTypeId, callSpan);
    } else {
      guardIdx = fc.emit(OP_GUARD_FN_ID, 0, 0xFFFF, GUARD_DIRECT_FN_UNPATCHED,
                         static_cast<int32_t>(calleeFnIdx), callSpan);
    }
  }
  // Omit synthetic pre-fuel OP_ASSERT_NON_NULL so OP_FUEL(1) runs first and `this`
  // dereference traps naturally (virtual calls already guard via GUARD_VTABLE_TYPE_ID).
  fc.emit(OP_FUEL, 0, 1, 0, 0, calleeFn.span);
  std::string thisTy;
  if (isMethod) {
    thisTy = (thisOff == 1)
                 ? calleeFn.params[0].type
                 : (!e->ownerType.empty() ? e->ownerType : e->receiver->type);
  }
  return emitInlinedBodyAndFinish(fc, calleeFn, calleeFnIdx, thisOff, evalArgRegs,
                                  isMethod ? recvReg : 0xFFFF, thisTy,
                                  dst, calleeFn.returnType, /*emitFallbackUndef=*/true,
                                  needGuard, guardIdx, argBase, callArgc,
                                  isVirtual ? e->vtableSlot : -1, dst,
                                  inlineMark, spanCnt, bvCnt, callSpan);
}

static void shrinkRegCount(RawFn &fn) {
  uint16_t maxReg = std::max<uint16_t>(fn.paramCount, 1);
  auto note = [&](uint16_t r) {
    if (r != 0xFFFF && r < 512 && static_cast<uint16_t>(r + 1) > maxReg) maxReg = static_cast<uint16_t>(r + 1);
  };
  for (auto &ins : fn.ops) {
    if (opKillsRegOnNormalFlow(ins, ins.dst)) note(ins.dst);
    switch (classifyOpRegReads(ins.op)) {
      case RR_NONE: break;
      case RR_A: case RR_A_OPT: note(ins.a); break;
      case RR_B_OPT: note(ins.b); break;
      case RR_AB: case RR_A_BOPT: note(ins.a); note(ins.b); break;
      case RR_A_DST: note(ins.a); note(ins.dst); break;
      case RR_AB_DST: case RR_AB_DSTOPT: note(ins.a); note(ins.b); note(ins.dst); break;
      case RR_AB_IMM: note(ins.a); note(ins.b); if (ins.imm32 >= 0) note(static_cast<uint16_t>(ins.imm32)); break;
      case RR_IMM: if (ins.imm32 >= 0) note(static_cast<uint16_t>(ins.imm32)); break;
      case RR_RANGE_AB:
        if (ins.b == 0) ins.a = 0;
        else note(static_cast<uint16_t>(ins.a + ins.b - 1));
        break;
      case RR_RANGE_AB1: note(static_cast<uint16_t>(ins.a + ins.b)); break;
      case RR_MACRO_I32: {
        note(ins.a); note(ins.b);
        uint8_t sub = unpackMacroSub(ins.imm32);
        if (sub == MACRO_MADD_I32 || sub == MACRO_MSUB_I32 || sub == MACRO_SHL_ADD_I32 || sub == MACRO_CLAMP_I32)
          note(unpackMacroRegC(ins.imm32));
        break;
      }
      case RR_MACRO_BR: note(ins.a); if (unpackMacroSub(ins.imm32) != MACRO_BR_IF_LT_IMM_I32) note(ins.b); break;
      case RR_CONSERVATIVE: return;
    }
  }
  fn.regCount = std::min(fn.regCount, maxReg);
}

// ============================================================================
// Part 3b: Sound Forward-DAG Vec2f Scalarization (Exact IEEE-754 f32, Zero FMA)
// ============================================================================

static bool isScalarizableVec2Op(const RawOp &ins) {
  return ins.op == OP_VEC_OP && ins.b == 2 &&
         (ins.imm32 == 0 || ins.imm32 == 8 || ins.imm32 == 9 ||
          ins.imm32 == 10 || ins.imm32 == 11);
}

static bool opMayWriteMacroDst(const RawOp &ins) {
  return (ins.op == OP_MACRO_FIELD_IC || ins.op == OP_MACRO_ARRAY_SPAN ||
          ins.op == OP_MACRO_SOA_ECS) && ins.dst != 0xFFFF;
}

static bool runPassScalarizeVec2f(RawFn &fn, const HirFunction &hirFn, bool isV3) {
  if (!isV3 || !fn.handlers.empty() || fn.ops.size() < 3 || fn.regCount >= 230) return false;
  bool anyVec2 = false;
  for (const auto &ins : fn.ops) {
    if (isScalarizableVec2Op(ins)) { anyVec2 = true; break; }
  }
  if (!anyVec2) return false;

  const size_t n = fn.ops.size();
  const uint16_t R = fn.regCount;
  constexpr uint16_t kScalarVecRegCap = 240;

  // Compute full CFG reachability (forward + backward edges) before building
  // forward DAG predecessors and loop headers (any target <= src).
  auto forEachCfgSucc = [&](size_t u, auto &&fnSucc) {
    const RawOp &ins = fn.ops[u];
    if (ins.op == OP_BR) {
      fnSucc(static_cast<int64_t>(ins.imm32));
    } else if (ins.op == OP_COND_BR) {
      fnSucc(static_cast<int64_t>(ins.imm32));
      fnSucc(static_cast<int64_t>(u + 1));
    } else if (ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE || ins.op == OP_MACRO_BRANCH_LOOP) {
      fnSucc(static_cast<int64_t>(ins.dst));
      fnSucc(static_cast<int64_t>(u + 1));
    } else if (ins.op != OP_RET && ins.op != OP_THROW_EXC && ins.op != OP_UNREACHABLE_TRAP) {
      fnSucc(static_cast<int64_t>(u + 1));
    }
  };
  std::vector<uint8_t> reachable(n, 0);
  std::vector<size_t> reachWork;
  reachWork.reserve(n);
  auto enqueueReach = [&](int64_t v) {
    if (v < 0 || static_cast<size_t>(v) >= n) return;
    size_t vs = static_cast<size_t>(v);
    if (!reachable[vs]) {
      reachable[vs] = 1;
      reachWork.push_back(vs);
    }
  };
  enqueueReach(0);
  while (!reachWork.empty()) {
    size_t u = reachWork.back();
    reachWork.pop_back();
    forEachCfgSucc(u, enqueueReach);
  }
  std::vector<uint8_t> isLoopHeader(n, 0);
  std::vector<std::vector<uint32_t>> fwdPreds(n);
  for (size_t pc = 0; pc < n; ++pc) {
    if (!reachable[pc]) continue;
    forEachCfgSucc(pc, [&](int64_t v) {
      if (v < 0 || static_cast<size_t>(v) >= n) return;
      size_t vs = static_cast<size_t>(v);
      if (vs <= pc) isLoopHeader[vs] = 1;
      else fwdPreds[vs].push_back(static_cast<uint32_t>(pc));
    });
  }

  // Identify immutable Vec2f / f32 / ReadScratchSpan<f32> / ScratchSpan<f32> params
  // (only for non-exported, non-ABI functions with entry OP_FUEL to preserve traps).
  std::vector<int32_t> paramVecSrc(R, -1);
  std::vector<uint8_t> paramIsF32(R, 0);
  std::vector<uint8_t> isF32ScratchSpan(R, 0);
  if (!hirFn.exported && !hirFn.isAbi && fn.ops[0].op == OP_FUEL) {
    uint16_t envOff = (fn.paramCount > hirFn.params.size())
                          ? static_cast<uint16_t>(fn.paramCount - hirFn.params.size()) : 0;
    for (size_t i = 0; i < hirFn.params.size() && envOff + i < R; ++i) {
      llvm::StringRef ty = hirFn.params[i].type;
      uint16_t pReg = static_cast<uint16_t>(envOff + i);
      bool mutated = false;
      if (ty == "Vec2f" || ty == "f32" ||
          ty == "ReadScratchSpan<f32>" || ty == "ScratchSpan<f32>") {
        for (const auto &ins : fn.ops) {
          if (opKillsRegOnNormalFlow(ins, pReg) ||
              (opMayWriteMacroDst(ins) && ins.dst == pReg) ||
              (ins.op == OP_MACRO_VEC_MATH && pReg >= ins.dst && pReg < ins.dst + 3) ||
              (ins.op == OP_MACRO_BRANCH_LOOP && unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32 && ins.a == pReg)) {
            mutated = true;
            break;
          }
        }
        if (!mutated) {
          if (ty == "Vec2f") paramVecSrc[pReg] = -static_cast<int32_t>(pReg) - 2;
          else if (ty == "f32") paramIsF32[pReg] = 1;
          else isF32ScratchSpan[pReg] = 1;
        }
      }
    }
    // Only hoist entry OP_VEC_FIELD_GET for a Vec2f param when the unique definitely-taken
    // entry path (including constant-true loop entry like `for (i = 0; i < 512; ...)`)
    // unconditionally reads it via OP_VEC_FIELD_GET, OP_VEC_OP, or OP_MACRO_VEC_MATH
    // before any non-constant branch, return, guard, or throw.
    std::vector<int32_t> entryAlias(R, -1);
    std::vector<uint8_t> constKind(R, 0); // 0=unknown, 1=i32, 2=u32, 3=bool
    std::vector<uint32_t> constVal(R, 0);
    std::vector<uint8_t> paramReadInBlock0(R, 0);
    std::vector<uint8_t> visitedEntry(n, 0);
    for (uint16_t r = 0; r < R; ++r) {
      if (paramVecSrc[r] <= -2) entryAlias[r] = static_cast<int32_t>(r);
    }
    auto markAliasRead = [&](uint16_t r) {
      if (r < R && entryAlias[r] >= 0) paramReadInBlock0[static_cast<size_t>(entryAlias[r])] = 1;
    };
    size_t pc = 0;
    while (pc < n && !visitedEntry[pc]) {
      visitedEntry[pc] = 1;
      const RawOp &ins = fn.ops[pc];
      if (ins.op == OP_VEC_FIELD_GET && (ins.imm32 == 0 || ins.imm32 == 1)) {
        markAliasRead(ins.a);
      } else if (ins.op == OP_VEC_OP) {
        for (uint16_t k = 0; k < ins.b && static_cast<uint32_t>(ins.a) + k < R; ++k) {
          markAliasRead(static_cast<uint16_t>(ins.a + k));
        }
      } else if (ins.op == OP_MACRO_VEC_MATH) {
        markAliasRead(ins.a);
        markAliasRead(ins.b);
        markAliasRead(unpackMacroRegC(ins.imm32));
      }
      if (ins.op == OP_BR) {
        if (ins.imm32 < 0 || static_cast<size_t>(ins.imm32) >= n) break;
        pc = static_cast<size_t>(ins.imm32);
        continue;
      }
      if (ins.op == OP_COND_BR) {
        if (ins.a < R && constKind[ins.a] == 3) {
          if (constVal[ins.a] != 0) {
            if (ins.imm32 < 0 || static_cast<size_t>(ins.imm32) >= n) break;
            pc = static_cast<size_t>(ins.imm32);
          } else {
            pc += 1;
          }
          continue;
        }
        break;
      }
      if (ins.op == OP_MACRO_BRANCH_LOOP) {
        if (unpackMacroSub(ins.imm32) == MACRO_BR_IF_LT_IMM_I32 &&
            ins.a < R && constKind[ins.a] == 1) {
          int32_t lhs = static_cast<int32_t>(constVal[ins.a]);
          int32_t rhs = ins.imm32 >> 3;
          pc = (lhs < rhs) ? static_cast<size_t>(ins.dst) : (pc + 1);
          continue;
        }
        break;
      }
      if (isBlockTerminator(ins.op) || opCanThrow(ins.op)) break;
      if (ins.op == OP_CONST_I32 && ins.dst < R) {
        entryAlias[ins.dst] = -1; constKind[ins.dst] = 1; constVal[ins.dst] = static_cast<uint32_t>(ins.imm32);
      } else if (ins.op == OP_CONST_U32 && ins.dst < R) {
        entryAlias[ins.dst] = -1; constKind[ins.dst] = 2; constVal[ins.dst] = static_cast<uint32_t>(ins.imm32);
      } else if (ins.op == OP_CONST_BOOL && ins.dst < R) {
        entryAlias[ins.dst] = -1; constKind[ins.dst] = 3; constVal[ins.dst] = ins.imm32 != 0 ? 1u : 0u;
      } else if (ins.op == OP_MOV && ins.dst < R && ins.a < R) {
        entryAlias[ins.dst] = entryAlias[ins.a];
        constKind[ins.dst] = constKind[ins.a];
        constVal[ins.dst] = constVal[ins.a];
      } else if (ins.op == OP_BOOL_NOT && ins.dst < R && ins.a < R && constKind[ins.a] == 3) {
        entryAlias[ins.dst] = -1; constKind[ins.dst] = 3; constVal[ins.dst] = constVal[ins.a] == 0 ? 1u : 0u;
      } else if ((ins.op == OP_LT_I32 || ins.op == OP_LE_I32 || ins.op == OP_GT_I32 || ins.op == OP_GE_I32) &&
                 ins.dst < R && ins.a < R && ins.b < R && constKind[ins.a] == 1 && constKind[ins.b] == 1) {
        int32_t av = static_cast<int32_t>(constVal[ins.a]), bv = static_cast<int32_t>(constVal[ins.b]);
        bool res = (ins.op == OP_LT_I32) ? (av < bv) : (ins.op == OP_LE_I32) ? (av <= bv) : (ins.op == OP_GT_I32) ? (av > bv) : (av >= bv);
        entryAlias[ins.dst] = -1; constKind[ins.dst] = 3; constVal[ins.dst] = res ? 1u : 0u;
      } else if ((ins.op == OP_LT_U32 || ins.op == OP_LE_U32 || ins.op == OP_GT_U32 || ins.op == OP_GE_U32) &&
                 ins.dst < R && ins.a < R && ins.b < R && constKind[ins.a] == 2 && constKind[ins.b] == 2) {
        uint32_t av = constVal[ins.a], bv = constVal[ins.b];
        bool res = (ins.op == OP_LT_U32) ? (av < bv) : (ins.op == OP_LE_U32) ? (av <= bv) : (ins.op == OP_GT_U32) ? (av > bv) : (av >= bv);
        entryAlias[ins.dst] = -1; constKind[ins.dst] = 3; constVal[ins.dst] = res ? 1u : 0u;
      } else if (ins.op == OP_MACRO_VEC_MATH) {
        for (uint16_t k = 0; k < 3 && ins.dst + k < R; ++k) {
          entryAlias[ins.dst + k] = -1; constKind[ins.dst + k] = 0;
        }
      } else if ((opKillsRegOnNormalFlow(ins, ins.dst) || opMayWriteMacroDst(ins)) && ins.dst < R) {
        entryAlias[ins.dst] = -1; constKind[ins.dst] = 0;
      }
      pc += 1;
    }
    for (uint16_t r = 0; r < R; ++r) {
      if (paramVecSrc[r] <= -2 && !paramReadInBlock0[r]) paramVecSrc[r] = -1;
    }
  }
  auto opProducesF32 = [&](const RawOp &ins) -> bool {
    switch (ins.op) {
      case OP_CONST_F32: case OP_F32_ROUND: case OP_ADD_F32: case OP_SUB_F32:
      case OP_MUL_F32: case OP_DIV_F32: case OP_REM_F32: case OP_NEG_F32:
      case OP_MACRO_ARITH_F32:
        return true;
      case OP_VEC_FIELD_GET: return ins.imm32 >= 0 && ins.imm32 <= 3;
      case OP_F16_ROUND: return ins.imm32 == 0;
      case OP_CONV_SCALAR: return ins.imm32 == 8 || ins.imm32 == 19 || ins.imm32 == 23;
      case OP_SCRATCH_SPAN_GET: return ins.a < R && isF32ScratchSpan[ins.a];
      default: return false;
    }
  };

  struct State {
    std::vector<int32_t> vec;   // -1 none; >=0 defPc; <=-2 immutable param pReg=(-v-2)
    std::vector<uint16_t> copy; // 0xFFFF none; else scalar source reg
    std::vector<uint8_t> isF32; // 1 iff flow-sensitive proven tagged .f32
  };
  auto seedEntryState = [&](State &s) {
    s.vec.assign(R, -1);
    s.copy.assign(R, 0xFFFF);
    s.isF32.assign(R, 0);
    for (uint16_t r = 0; r < R; ++r) {
      if (paramVecSrc[r] <= -2) s.vec[r] = paramVecSrc[r];
      if (paramIsF32[r]) s.isF32[r] = 1;
    }
  };
  auto invalidateStateReg = [&](State &s, uint16_t r) {
    if (r >= R) return;
    s.vec[r] = -1;
    s.copy[r] = 0xFFFF;
    s.isF32[r] = 0;
    for (uint16_t k = 0; k < R; ++k) {
      if (s.copy[k] == r) s.copy[k] = 0xFFFF;
    }
  };
  auto resolveCopy = [&](const State &s, uint16_t r) -> uint16_t {
    uint16_t cur = r;
    for (int hop = 0; hop < 8 && cur < R && s.copy[cur] != 0xFFFF; ++hop) cur = s.copy[cur];
    return cur;
  };

  struct VecInfo {
    bool eligible = false;
    bool packedEscaped = false;
    bool directFieldRead = false;
    bool scalarUseful = false;
    bool rewrite = false;
    int32_t kind = -1;
    uint16_t sx = 0xFFFF, sy = 0xFFFF; // scalar regs for kind==0 (sx,sy) or kind==11 (sy=scale)
    int32_t lp = -1, rp = -1;          // VecSrc ids for kind==8/9/10/11
    uint16_t nx = 0xFFFF, ny = 0xFFFF;
  };
  std::vector<VecInfo> vecInfo(n);
  std::vector<int32_t> fieldReadSrc(n, -1);
  std::vector<uint8_t> skipMov(n, 0);
  std::vector<State> outStates(n);
  std::vector<uint8_t> hasOut(n, 0);

  auto escapeIfVec = [&](int32_t src) {
    if (src >= 0 && static_cast<size_t>(src) < n) vecInfo[static_cast<size_t>(src)].packedEscaped = true;
  };
  auto markAllReadsEscaped = [&](const State &s, const RawOp &ins) {
    for (uint16_t r = 0; r < R; ++r) {
      if (s.vec[r] >= 0 && opReadsReg(ins, r)) escapeIfVec(s.vec[r]);
    }
  };

  // Pass 1: Forward DAG must-dataflow + demand/escape tracking.
  for (size_t pc = 0; pc < n; ++pc) {
    if (!reachable[pc]) continue;
    State st;
    if (pc == 0 || isLoopHeader[pc]) {
      if (isLoopHeader[pc]) {
        for (uint32_t p : fwdPreds[pc]) {
          if (!hasOut[p]) continue;
          for (uint16_t r = 0; r < R; ++r) {
            if (outStates[p].vec[r] >= 0 && !isRegDeadAfter(fn.ops, fn.handlers, pc, r)) {
              escapeIfVec(outStates[p].vec[r]);
            }
          }
        }
      }
      seedEntryState(st);
    } else if (fwdPreds[pc].empty()) {
      seedEntryState(st);
    } else {
      bool first = true;
      for (uint32_t p : fwdPreds[pc]) {
        if (!hasOut[p]) continue;
        if (first) { st = outStates[p]; first = false; continue; }
        for (uint16_t r = 0; r < R; ++r) {
          if (st.vec[r] != outStates[p].vec[r]) {
            if ((st.vec[r] >= 0 || outStates[p].vec[r] >= 0) &&
                !isRegDeadAfter(fn.ops, fn.handlers, pc, r)) {
              escapeIfVec(st.vec[r]);
              escapeIfVec(outStates[p].vec[r]);
            }
            st.vec[r] = -1;
          }
          if (st.copy[r] != outStates[p].copy[r]) st.copy[r] = 0xFFFF;
          st.isF32[r] &= outStates[p].isF32[r];
        }
      }
      if (first) seedEntryState(st);
    }

    const RawOp &ins = fn.ops[pc];
    // Any live non-param Vec2f carried across a backedge escapes.
    int64_t backTgt = -1;
    if (ins.op == OP_BR || ins.op == OP_COND_BR) backTgt = ins.imm32;
    else if (ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE || ins.op == OP_MACRO_BRANCH_LOOP)
      backTgt = ins.dst;
    if (backTgt >= 0 && static_cast<size_t>(backTgt) <= pc) {
      size_t bt = static_cast<size_t>(backTgt);
      for (uint16_t r = 0; r < R; ++r) {
        if (st.vec[r] >= 0 && !isRegDeadAfter(fn.ops, fn.handlers, bt, r)) {
          escapeIfVec(st.vec[r]);
        }
      }
    }

    if (ins.op == OP_MOV && ins.dst < R && ins.a < R) {
      int32_t srcV = st.vec[ins.a];
      uint16_t srcC = resolveCopy(st, ins.a);
      uint8_t srcF32 = st.isF32[ins.a];
      invalidateStateReg(st, ins.dst);
      st.vec[ins.dst] = srcV;
      if (srcC != ins.dst) st.copy[ins.dst] = srcC;
      st.isF32[ins.dst] = srcF32;
      // Record candidate mov skip when srcV is a scalarizable OP_VEC_OP def.
      if (srcV >= 0) fieldReadSrc[pc] = srcV;
    } else if (ins.op == OP_VEC_FIELD_GET && ins.imm32 == 0 &&
               (ins.b == 0 || ins.b == 1) && ins.dst < R && ins.a < R &&
               st.vec[ins.a] != -1) {
      int32_t srcV = st.vec[ins.a];
      fieldReadSrc[pc] = srcV;
      if (srcV >= 0) vecInfo[static_cast<size_t>(srcV)].directFieldRead = true;
      invalidateStateReg(st, ins.dst);
      st.isF32[ins.dst] = 1;
    } else if (isScalarizableVec2Op(ins) && ins.dst < R && ins.a + 1 < R) {
      VecInfo vi;
      if (ins.imm32 == 0 && st.vec[ins.a] < 0 && st.vec[ins.a + 1] < 0 &&
          st.isF32[ins.a] && st.isF32[ins.a + 1]) {
        vi.eligible = true;
        vi.kind = 0;
        vi.sx = resolveCopy(st, ins.a);
        vi.sy = resolveCopy(st, static_cast<uint16_t>(ins.a + 1));
      } else if ((ins.imm32 == 8 || ins.imm32 == 9 || ins.imm32 == 10) &&
                 st.vec[ins.a] != -1 && st.vec[ins.a + 1] != -1) {
        vi.eligible = true;
        vi.kind = ins.imm32;
        vi.lp = st.vec[ins.a];
        vi.rp = st.vec[ins.a + 1];
      } else if (ins.imm32 == 11 && st.vec[ins.a] != -1 && st.vec[ins.a + 1] < 0 &&
                 st.isF32[ins.a + 1]) {
        vi.eligible = true;
        vi.kind = 11;
        vi.lp = st.vec[ins.a];
        vi.sy = resolveCopy(st, static_cast<uint16_t>(ins.a + 1));
      }
      if (vi.eligible) {
        vecInfo[pc] = vi;
        invalidateStateReg(st, ins.dst);
        st.vec[ins.dst] = static_cast<int32_t>(pc);
      } else {
        markAllReadsEscaped(st, ins);
        invalidateStateReg(st, ins.dst);
      }
    } else {
      markAllReadsEscaped(st, ins);
      if (ins.op == OP_MACRO_VEC_MATH) {
        for (uint16_t k = 0; k < 3; ++k) invalidateStateReg(st, static_cast<uint16_t>(ins.dst + k));
      } else if (ins.op == OP_MACRO_BRANCH_LOOP &&
                 unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32) {
        invalidateStateReg(st, ins.a);
      } else if (opKillsRegOnNormalFlow(ins, ins.dst) || opMayWriteMacroDst(ins)) {
        invalidateStateReg(st, ins.dst);
        if (ins.dst < R && opProducesF32(ins)) st.isF32[ins.dst] = 1;
      }
    }

    outStates[pc] = std::move(st);
    hasOut[pc] = 1;
  }

  // Keep makeVec2f(x, y) packed when read directly by vec_field_get (preserves canonF32).
  for (size_t pc = 0; pc < n; ++pc) {
    if (vecInfo[pc].eligible && vecInfo[pc].kind == 0 && vecInfo[pc].directFieldRead) {
      vecInfo[pc].packedEscaped = true;
    }
  }
  // Bidirectional fixpoint: if a consumer escapes as packed, its Vec2f inputs must stay
  // packed; if an input is packed/non-eligible, consumers cannot scalarize from missing pairs.
  auto isPackedOrIneligible = [&](int32_t src) -> bool {
    return src >= 0 && (!vecInfo[static_cast<size_t>(src)].eligible ||
                        vecInfo[static_cast<size_t>(src)].packedEscaped);
  };
  bool escChanged = true;
  while (escChanged) {
    escChanged = false;
    for (size_t pc = 0; pc < n; ++pc) {
      auto &vi = vecInfo[pc];
      if (!vi.eligible) continue;
      if (!vi.packedEscaped && (isPackedOrIneligible(vi.lp) || isPackedOrIneligible(vi.rp))) {
        vi.packedEscaped = true;
        escChanged = true;
      }
      if (!vi.packedEscaped) continue;
      if (vi.lp >= 0 && !vecInfo[static_cast<size_t>(vi.lp)].packedEscaped) {
        vecInfo[static_cast<size_t>(vi.lp)].packedEscaped = true;
        escChanged = true;
      }
      if (vi.rp >= 0 && !vecInfo[static_cast<size_t>(vi.rp)].packedEscaped) {
        vecInfo[static_cast<size_t>(vi.rp)].packedEscaped = true;
        escChanged = true;
      }
    }
  }

  // Demand propagation: scalarize only defs feeding at least one rewritten vec_field_get.
  std::vector<uint8_t> paramScalarUsed(R, 0);
  for (size_t pc = 0; pc < n; ++pc) {
    if (fn.ops[pc].op != OP_VEC_FIELD_GET || fieldReadSrc[pc] == -1) continue;
    int32_t src = fieldReadSrc[pc];
    if (src <= -2) {
      paramScalarUsed[static_cast<size_t>(-src - 2)] = 1;
    } else if (vecInfo[static_cast<size_t>(src)].eligible &&
               !vecInfo[static_cast<size_t>(src)].packedEscaped) {
      vecInfo[static_cast<size_t>(src)].scalarUseful = true;
    }
  }
  bool useChanged = true;
  while (useChanged) {
    useChanged = false;
    for (size_t pc = 0; pc < n; ++pc) {
      const auto &vi = vecInfo[pc];
      if (!vi.eligible || vi.packedEscaped || !vi.scalarUseful) continue;
      auto markSrc = [&](int32_t src) {
        if (src <= -2) {
          paramScalarUsed[static_cast<size_t>(-src - 2)] = 1;
        } else if (src >= 0 && !vecInfo[static_cast<size_t>(src)].scalarUseful) {
          vecInfo[static_cast<size_t>(src)].scalarUseful = true;
          useChanged = true;
        }
      };
      markSrc(vi.lp);
      markSrc(vi.rp);
    }
  }

  // Reserve dedicated scalar register pairs under kScalarVecRegCap (all-or-nothing).
  uint16_t neededRegs = 0;
  for (uint16_t p = 0; p < R; ++p) if (paramScalarUsed[p]) neededRegs += 2;
  for (size_t pc = 0; pc < n; ++pc) {
    if (vecInfo[pc].eligible && !vecInfo[pc].packedEscaped && vecInfo[pc].scalarUseful) neededRegs += 2;
  }
  if (neededRegs == 0 || static_cast<uint32_t>(fn.regCount) + neededRegs > kScalarVecRegCap) return false;

  uint16_t nextNewReg = fn.regCount;
  struct RegPair { uint16_t x = 0xFFFF, y = 0xFFFF; bool valid = false; };
  std::vector<RegPair> paramParts(R);
  std::vector<RawOp> hoistedOps;
  for (uint16_t p = 0; p < R; ++p) {
    if (!paramScalarUsed[p]) continue;
    uint16_t px = nextNewReg++, py = nextNewReg++;
    paramParts[p] = {px, py, true};
    RawOp gx = fn.ops[0]; gx.op = OP_VEC_FIELD_GET; gx.dst = px; gx.a = p; gx.b = 0; gx.imm32 = 0;
    RawOp gy = fn.ops[0]; gy.op = OP_VEC_FIELD_GET; gy.dst = py; gy.a = p; gy.b = 1; gy.imm32 = 0;
    hoistedOps.push_back(gx);
    hoistedOps.push_back(gy);
  }
  for (size_t pc = 0; pc < n; ++pc) {
    auto &vi = vecInfo[pc];
    if (vi.eligible && !vi.packedEscaped && vi.scalarUseful) {
      vi.rewrite = true;
      vi.nx = nextNewReg++;
      vi.ny = nextNewReg++;
    }
  }
  auto lookupPair = [&](int32_t src) -> RegPair {
    if (src <= -2) return paramParts[static_cast<size_t>(-src - 2)];
    if (src >= 0 && vecInfo[static_cast<size_t>(src)].rewrite) {
      return {vecInfo[static_cast<size_t>(src)].nx, vecInfo[static_cast<size_t>(src)].ny, true};
    }
    return {};
  };

  for (size_t pc = 0; pc < n; ++pc) {
    if (fn.ops[pc].op == OP_MOV && fieldReadSrc[pc] >= 0 &&
        vecInfo[static_cast<size_t>(fieldReadSrc[pc])].rewrite) {
      skipMov[pc] = 1;
    }
  }

  // Pass 2: Emit rewritten bytecode.
  std::vector<RawOp> out;
  out.reserve(n + hoistedOps.size() + neededRegs);
  std::vector<uint32_t> oldToNew(n + 1, 0);
  for (size_t pc = 0; pc < n; ++pc) {
    oldToNew[pc] = static_cast<uint32_t>(out.size());
    const RawOp &ins = fn.ops[pc];
    if (pc == 0 && !hoistedOps.empty()) {
      out.push_back(ins);
      for (const auto &h : hoistedOps) out.push_back(h);
      continue;
    }
    if (skipMov[pc]) continue;
    if (vecInfo[pc].rewrite) {
      const auto &vi = vecInfo[pc];
      if (vi.kind == 0) {
        RawOp mx = ins; mx.op = OP_MOV; mx.dst = vi.nx; mx.a = vi.sx; mx.b = 0; mx.imm32 = 0;
        RawOp my = ins; my.op = OP_MOV; my.dst = vi.ny; my.a = vi.sy; my.b = 0; my.imm32 = 0;
        out.push_back(mx);
        out.push_back(my);
      } else {
        uint8_t sOp = (vi.kind == 8) ? OP_ADD_F32 : (vi.kind == 9) ? OP_SUB_F32 : OP_MUL_F32;
        RegPair lp = lookupPair(vi.lp);
        RegPair rp = (vi.kind == 11) ? RegPair{vi.sy, vi.sy, true} : lookupPair(vi.rp);
        RawOp ox = ins; ox.op = sOp; ox.dst = vi.nx; ox.a = lp.x; ox.b = rp.x; ox.imm32 = 0;
        RawOp oy = ins; oy.op = sOp; oy.dst = vi.ny; oy.a = lp.y; oy.b = rp.y; oy.imm32 = 0;
        out.push_back(ox);
        out.push_back(oy);
      }
      continue;
    }
    if (ins.op == OP_VEC_FIELD_GET && fieldReadSrc[pc] != -1) {
      RegPair vp = lookupPair(fieldReadSrc[pc]);
      if (vp.valid) {
        RawOp mv = ins;
        mv.op = OP_MOV;
        mv.a = (ins.b == 0) ? vp.x : vp.y;
        mv.b = 0;
        mv.imm32 = 0;
        out.push_back(mv);
        continue;
      }
    }
    out.push_back(ins);
  }
  oldToNew[n] = static_cast<uint32_t>(out.size());
  remapTargetsAndHandlers(out, fn.handlers, oldToNew);
  fn.ops = std::move(out);
  fn.regCount = std::max(fn.regCount, nextNewReg);

  for (int iter = 0; iter < 6; ++iter) {
    if (!runPassDeadMovAndCleanup(fn)) break;
  }
  return true;
}

static bool runPassTernaryJoinCoalesce(RawFn &fn) {
  const size_t n = fn.ops.size();
  if (!fn.handlers.empty() || n < 5) return false;
  auto isTarget = buildTargetFlags(fn.ops, fn.handlers);
  std::vector<uint32_t> targetCount(n, 0);
  for (const auto &ins : fn.ops) {
    if ((ins.op == OP_BR || ins.op == OP_COND_BR) && ins.imm32 >= 0 &&
        static_cast<size_t>(ins.imm32) < n) {
      targetCount[static_cast<size_t>(ins.imm32)]++;
    } else if ((ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE ||
                ins.op == OP_MACRO_BRANCH_LOOP) && ins.dst < n) {
      targetCount[ins.dst]++;
    }
  }
  std::vector<uint8_t> del(n, 0);
  bool changed = false;
  for (size_t pc = 0; pc + 4 < n; ++pc) {
    const RawOp &brCond = fn.ops[pc];
    const RawOp &opT = fn.ops[pc + 1];
    const RawOp &brJoin = fn.ops[pc + 2];
    const RawOp &opE = fn.ops[pc + 3];
    const RawOp &mvJoin = fn.ops[pc + 4];
    if (brCond.op != OP_COND_BR || static_cast<size_t>(brCond.imm32) != pc + 3 ||
        brJoin.op != OP_BR || static_cast<size_t>(brJoin.imm32) != pc + 4 ||
        mvJoin.op != OP_MOV || isTarget[pc + 1] || isTarget[pc + 2] ||
        targetCount[pc + 3] != 1 || targetCount[pc + 4] != 1) {
      continue;
    }
    const uint16_t tmp = mvJoin.a;
    const uint16_t real = mvJoin.dst;
    if (tmp == real || !isCoalesceableSingleDstProducer(opT) ||
        !isCoalesceableSingleDstProducer(opE) || opT.dst != tmp || opE.dst != tmp ||
        !isRegDeadAfter(fn.ops, fn.handlers, pc + 5, tmp)) {
      continue;
    }
    fn.ops[pc + 1].dst = real;
    fn.ops[pc + 3].dst = real;
    del[pc + 4] = 1;
    changed = true;
    pc += 4;
  }
  if (!changed) return false;
  std::vector<RawOp> out;
  out.reserve(n);
  std::vector<uint32_t> oldToNew(n + 1, 0);
  for (size_t pc = 0; pc < n; ++pc) {
    oldToNew[pc] = static_cast<uint32_t>(out.size());
    if (!del[pc]) out.push_back(fn.ops[pc]);
  }
  oldToNew[n] = static_cast<uint32_t>(out.size());
  remapTargetsAndHandlers(out, fn.handlers, oldToNew);
  fn.ops = std::move(out);
  return true;
}

static bool runPassBasicBlockCopyProp(RawFn &fn) {
  const size_t n = fn.ops.size();
  if (!fn.handlers.empty() || n < 3) return false;
  auto isTarget = buildTargetFlags(fn.ops, fn.handlers);
  std::array<uint16_t, 512> copySrc;
  copySrc.fill(0xFFFF);
  auto invalidateReg = [&](uint16_t r) {
    if (r >= 512) return;
    copySrc[r] = 0xFFFF;
    for (size_t k = 0; k < 512; ++k) {
      if (copySrc[k] == r) copySrc[k] = 0xFFFF;
    }
  };
  auto resolveCopy = [&](uint16_t r) -> uint16_t {
    uint16_t cur = r;
    for (int hop = 0; hop < 8 && cur < 512 && copySrc[cur] != 0xFFFF; ++hop) cur = copySrc[cur];
    return cur;
  };
  bool changed = false;
  for (size_t pc = 0; pc < n; ++pc) {
    if (isTarget[pc]) copySrc.fill(0xFFFF);
    RawOp &ins = fn.ops[pc];
    if (ins.op == OP_MOV && ins.dst < 512 && ins.a < 512) {
      uint16_t src = resolveCopy(ins.a);
      invalidateReg(ins.dst);
      if (src != ins.dst) {
        if (src != ins.a) { ins.a = src; changed = true; }
        copySrc[ins.dst] = src;
      }
      continue;
    }
    if (ins.op != OP_ASSERT_NON_NULL && ins.op != OP_MARK_INIT &&
        ins.op != OP_MARK_UNINIT && ins.op != OP_CHECK_INIT &&
        ins.op != OP_MACRO_VEC_MATH && !isBlockTerminator(ins.op)) {
      // Rewrite reads using cached copy sources (only for single-reg-read opcodes).
      auto tryRep = [&](uint16_t r) {
        if (r < 512 && copySrc[r] != 0xFFFF && opReadsReg(ins, r) && canRewriteSingleRegReads(ins, r)) {
          uint16_t src = resolveCopy(r);
          if (src != r) { rewriteSingleRegReads(ins, r, src); changed = true; }
        }
      };
      switch (classifyOpRegReads(ins.op)) {
        case RR_A: case RR_A_OPT: tryRep(ins.a); break;
        case RR_AB: case RR_A_BOPT: tryRep(ins.a); tryRep(ins.b); break;
        case RR_A_DST: tryRep(ins.a); tryRep(ins.dst); break;
        case RR_AB_DST: case RR_AB_DSTOPT: tryRep(ins.a); tryRep(ins.b); tryRep(ins.dst); break;
        case RR_AB_IMM:
          tryRep(ins.a); tryRep(ins.b);
          if (ins.imm32 >= 0 && ins.imm32 < 512) tryRep(static_cast<uint16_t>(ins.imm32));
          break;
        case RR_MACRO_I32: {
          tryRep(ins.a); tryRep(ins.b);
          uint8_t sub = unpackMacroSub(ins.imm32);
          if (sub == MACRO_MADD_I32 || sub == MACRO_MSUB_I32 ||
              sub == MACRO_SHL_ADD_I32 || sub == MACRO_CLAMP_I32) {
            tryRep(unpackMacroRegC(ins.imm32));
          }
          break;
        }
        default: break;
      }
    }
    if (ins.op == OP_MACRO_VEC_MATH) {
      for (uint16_t k = 0; k < 3; ++k) invalidateReg(static_cast<uint16_t>(ins.dst + k));
    } else if (ins.op == OP_MACRO_BRANCH_LOOP &&
               unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32) {
      invalidateReg(ins.a);
    } else if (opKillsRegOnNormalFlow(ins, ins.dst) || opMayWriteMacroDst(ins)) {
      invalidateReg(ins.dst);
    }
    if (isBlockTerminator(ins.op)) copySrc.fill(0xFFFF);
  }
  return changed;
}

static bool runPassRedundantAssertAndWrap(RawFn &fn) {
  const size_t n = fn.ops.size();
  if (!fn.handlers.empty() || n < 2) return false;
  auto isTarget = buildTargetFlags(fn.ops, fn.handlers);
  std::array<uint8_t, 512> nonNull{}, exactI32{}, exactU32{};
  auto clearState = [&]() {
    nonNull.fill(0);
    exactI32.fill(0);
    exactU32.fill(0);
  };
  auto clearReg = [&](uint16_t r) {
    if (r < 512) { nonNull[r] = 0; exactI32[r] = 0; exactU32[r] = 0; }
  };
  bool changed = false;
  for (size_t pc = 0; pc < n; ++pc) {
    if (isTarget[pc]) clearState();
    RawOp &ins = fn.ops[pc];
    if (ins.op == OP_ASSERT_NON_NULL && ins.a < 512 && nonNull[ins.a]) {
      ins.op = OP_MOV;
      ins.b = 0;
      ins.imm32 = 0;
      changed = true;
    } else if (ins.op == OP_INT_WRAP && ins.a < 512 &&
               ((ins.imm32 == 32 && exactI32[ins.a]) ||
                (ins.imm32 == -32 && exactU32[ins.a]))) {
      ins.op = OP_MOV;
      ins.b = 0;
      ins.imm32 = 0;
      changed = true;
    }

    if (ins.op == OP_MOV && ins.dst < 512 && ins.a < 512) {
      uint8_t nn = nonNull[ins.a], i32 = exactI32[ins.a], u32 = exactU32[ins.a];
      nonNull[ins.dst] = nn;
      exactI32[ins.dst] = i32;
      exactU32[ins.dst] = u32;
    } else if (ins.op == OP_ASSERT_NON_NULL && ins.dst < 512) {
      uint8_t i32 = (ins.a < 512) ? exactI32[ins.a] : 0;
      uint8_t u32 = (ins.a < 512) ? exactU32[ins.a] : 0;
      nonNull[ins.dst] = 1;
      exactI32[ins.dst] = i32;
      exactU32[ins.dst] = u32;
      if (ins.a < 512) nonNull[ins.a] = 1;
    } else if (ins.op == OP_MACRO_VEC_MATH) {
      for (uint16_t k = 0; k < 3; ++k) clearReg(static_cast<uint16_t>(ins.dst + k));
    } else if (ins.op == OP_MACRO_BRANCH_LOOP &&
               unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32) {
      clearReg(ins.a);
    } else if (opKillsRegOnNormalFlow(ins, ins.dst) || opMayWriteMacroDst(ins)) {
      clearReg(ins.dst);
      if (ins.dst < 512) {
        switch (ins.op) {
          case OP_NEW_OBJ: case OP_NEW_OBJ_DYN: case OP_ARRAY_NEW:
          case OP_MAP_NEW: case OP_SET_NEW: case OP_MAKE_CLOSURE: case OP_CONST_STR:
            nonNull[ins.dst] = 1; break;
          case OP_CONST_I32: case OP_ADD_I32: case OP_SUB_I32: case OP_MUL_I32:
          case OP_DIV_I32: case OP_REM_I32: case OP_NEG_I32: case OP_BIT_NOT:
          case OP_NARROW_I32:
            exactI32[ins.dst] = 1; break;
          case OP_CONST_U32: case OP_DIV_U32: case OP_REM_U32:
            exactU32[ins.dst] = 1; break;
          case OP_INT_WRAP:
            if (ins.imm32 == 8 || ins.imm32 == 16 || ins.imm32 == 32) exactI32[ins.dst] = 1;
            else if (ins.imm32 == -8 || ins.imm32 == -16 || ins.imm32 == -32) exactU32[ins.dst] = 1;
            break;
          default: break;
        }
      }
    }
    if (isBlockTerminator(ins.op)) clearState();
  }
  return changed;
}

// Kept enabled on exported functions (e.g., `main(inner: i32)`) to preserve 22/22
// opt-goals (0/0/0/0); relies on paired VM-side tag-checked `OP_INT_WRAP` so
// non-integer runtime inputs never leak raw pointer bits.
static bool runPassNarrowParamTernaryMov(RawFn &fn, const HirFunction &hirFn) {
  if (fn.paramCount == 0 || fn.ops.empty()) return false;
  uint16_t envOff = (fn.paramCount > hirFn.params.size())
                        ? static_cast<uint16_t>(fn.paramCount - hirFn.params.size()) : 0;
  std::array<int8_t, 512> paramIntWrap{}; // 0=none, 32=i32, -32=u32
  for (size_t i = 0; i < hirFn.params.size() && envOff + i < fn.paramCount && envOff + i < 512; ++i) {
    llvm::StringRef ty = hirFn.params[i].type;
    if (ty != "i32" && ty != "u32") continue;
    uint16_t pReg = static_cast<uint16_t>(envOff + i);
    bool mutated = false;
    for (const auto &ins : fn.ops) {
      if (opKillsRegOnNormalFlow(ins, pReg) ||
          (opMayWriteMacroDst(ins) && ins.dst == pReg) ||
          (ins.op == OP_MACRO_VEC_MATH && pReg >= ins.dst && pReg < ins.dst + 3) ||
          (ins.op == OP_MACRO_BRANCH_LOOP && unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32 && ins.a == pReg)) {
        mutated = true;
        break;
      }
    }
    if (!mutated) paramIntWrap[pReg] = (ty == "i32") ? 32 : -32;
  }

  auto opFixedIntKind = [](const RawOp &ins) -> int8_t {
    switch (ins.op) {
      case OP_CONST_I32: case OP_ADD_I32: case OP_SUB_I32: case OP_MUL_I32:
      case OP_DIV_I32: case OP_REM_I32: case OP_NEG_I32: case OP_SHL_I32:
      case OP_SHR_I32: case OP_USHR_I32: case OP_BIT_NOT: case OP_NARROW_I32:
      case OP_GET_TYPE_ID: case OP_ECS_CHUNK_LEN: case OP_MACRO_ARITH_I32:
        return 32;
      case OP_CONST_U32: case OP_DIV_U32: case OP_REM_U32: case OP_ARRAY_LEN:
      case OP_ARRAY_PUSH: case OP_STR_VIEW_LEN: case OP_STR_VIEW_BYTE_AT:
      case OP_SCRATCH_SPAN_LEN:
        return -32;
      case OP_INT_WRAP:
        if (ins.imm32 == 8 || ins.imm32 == 16 || ins.imm32 == 32) return 32;
        if (ins.imm32 == -8 || ins.imm32 == -16 || ins.imm32 == -32) return -32;
        return 0;
      case OP_CONV_SCALAR:
        if (ins.imm32 == 0 || ins.imm32 == 1 || ins.imm32 == 2 ||
            ins.imm32 == 10 || ins.imm32 == 11 || ins.imm32 == 12 || ins.imm32 == 22) return 32;
        if (ins.imm32 == 4 || ins.imm32 == 5 || ins.imm32 == 6 ||
            ins.imm32 == 14 || ins.imm32 == 15 || ins.imm32 == 16 || ins.imm32 == 18) return -32;
        return 0;
      default: return 0;
    }
  };

  // For each non-param reg dst, track whether all non-param-mov writes agree on a single int kind.
  std::array<int8_t, 512> dstKind{}; // 0=unseen, 32=i32, -32=u32, 127=mixed/unsafe
  std::array<uint8_t, 512> hasParamMov{}, hasOtherWrite{};
  for (const auto &ins : fn.ops) {
    if (ins.op == OP_MACRO_VEC_MATH) {
      for (uint16_t k = 0; k < 3; ++k) if (ins.dst + k < 512) dstKind[ins.dst + k] = 127;
      continue;
    }
    if (ins.op == OP_MACRO_BRANCH_LOOP && unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32) {
      if (ins.a < 512) dstKind[ins.a] = 127;
      continue;
    }
    if (opMayWriteMacroDst(ins)) {
      if (ins.dst < 512) dstKind[ins.dst] = 127;
      continue;
    }
    if (!opKillsRegOnNormalFlow(ins, ins.dst) || ins.dst >= 512 || ins.dst < fn.paramCount) continue;
    if (ins.op == OP_MOV && ins.a < fn.paramCount && ins.a < 512 && paramIntWrap[ins.a] != 0) {
      int8_t pk = paramIntWrap[ins.a];
      hasParamMov[ins.dst] = 1;
      if (dstKind[ins.dst] == 0) dstKind[ins.dst] = pk;
      else if (dstKind[ins.dst] != pk) dstKind[ins.dst] = 127;
      continue;
    }
    hasOtherWrite[ins.dst] = 1;
    int8_t k = opFixedIntKind(ins);
    if (k == 0) dstKind[ins.dst] = 127;
    else if (dstKind[ins.dst] == 0) dstKind[ins.dst] = k;
    else if (dstKind[ins.dst] != k) dstKind[ins.dst] = 127;
  }

  bool changed = false;
  const size_t n = fn.ops.size();
  for (size_t pc = 0; pc < n; ++pc) {
    auto &ins = fn.ops[pc];
    if (ins.op != OP_MOV || ins.dst < fn.paramCount || ins.dst >= 512 ||
        ins.a >= fn.paramCount || ins.a >= 512 || paramIntWrap[ins.a] == 0) {
      continue;
    }
    const int8_t pk = paramIntWrap[ins.a];
    const uint8_t matchConst = (pk == 32) ? OP_CONST_I32 : OP_CONST_U32;
    const bool wholeFnOk = hasParamMov[ins.dst] && hasOtherWrite[ins.dst] && dstKind[ins.dst] == pk;
    // Case A: 4-op ternary diamond paired with matching OP_CONST_I32 / OP_CONST_U32 arm
    // (handles `const iters: i32 = inner > 0 ? inner : 1` even when `dst` is later reused).
    const bool diamondThen =
        (pc + 2 < n && fn.ops[pc + 1].op == OP_BR &&
         static_cast<size_t>(fn.ops[pc + 1].imm32) == pc + 3 &&
         fn.ops[pc + 2].op == matchConst && fn.ops[pc + 2].dst == ins.dst);
    const bool diamondElse =
        (pc >= 2 && fn.ops[pc - 1].op == OP_BR &&
         static_cast<size_t>(fn.ops[pc - 1].imm32) == pc + 1 &&
         fn.ops[pc - 2].op == matchConst && fn.ops[pc - 2].dst == ins.dst);
    if (wholeFnOk || diamondThen || diamondElse) {
      ins.op = OP_INT_WRAP;
      ins.b = 0;
      ins.imm32 = pk;
      changed = true;
    }
  }
  return changed;
}

static bool runPassBasicBlockFieldGetCse(RawFn &fn) {
  const size_t n = fn.ops.size();
  if (n < 2) return false;
  auto isTarget = buildTargetFlags(fn.ops, fn.handlers);
  struct Entry { uint16_t obj; uint16_t fieldIdx; uint16_t reg; };
  std::vector<Entry> cache;
  cache.reserve(8);
  auto invReg = [&](uint16_t r) {
    cache.erase(std::remove_if(cache.begin(), cache.end(),
                               [r](const Entry &e) { return e.obj == r || e.reg == r; }),
                cache.end());
  };
  auto invField = [&](uint16_t fIdx) {
    cache.erase(std::remove_if(cache.begin(), cache.end(),
                               [fIdx](const Entry &e) { return e.fieldIdx == fIdx; }),
                cache.end());
  };
  bool changed = false;
  for (size_t pc = 0; pc < n; ++pc) {
    if (isTarget[pc]) cache.clear();
    RawOp &ins = fn.ops[pc];
    if (ins.op == OP_FIELD_GET) {
      // Preserve adjacent `field_get` inside `array_get .. array_set` swap patterns until VM
      // predecode propagates `local_arr_kinds` across `field_get` (otherwise Pattern 13 emits
      // `OP_COLD_SIDECAR` when the array kind is unknown).
      const bool inArrSwapWindow =
          (pc > 0 && (fn.ops[pc - 1].op == OP_ARRAY_GET || fn.ops[pc - 1].op == OP_ARRAY_SET)) ||
          (pc + 1 < n && (fn.ops[pc + 1].op == OP_ARRAY_SET ||
                          (fn.ops[pc + 1].op == OP_ARRAY_GET && pc + 2 < n &&
                           fn.ops[pc + 2].op == OP_ARRAY_SET) ||
                          (fn.ops[pc + 1].op == OP_FIELD_GET && pc + 2 < n &&
                           fn.ops[pc + 2].op == OP_ARRAY_GET)));
      uint16_t hit = 0xFFFF;
      if (!inArrSwapWindow) {
        for (const auto &e : cache) {
          if (e.obj == ins.a && e.fieldIdx == ins.b) { hit = e.reg; break; }
        }
      }
      if (hit != 0xFFFF) {
        if (hit != ins.dst) {
          ins.op = OP_MOV;
          ins.a = hit;
          ins.b = 0;
          ins.imm32 = 0;
          changed = true;
          invReg(ins.dst);
        }
        continue;
      }
      invReg(ins.dst);
      // Do not cache self-overwriting `r = r.f`: `ins.a` no longer holds the base object.
      if (ins.dst != ins.a) {
        cache.push_back({ins.a, ins.b, ins.dst});
      }
      continue;
    }
    if (ins.op == OP_FIELD_SET) {
      invField(ins.b);
      continue;
    }
    if (isBlockTerminator(ins.op) || opCanThrow(ins.op) || ins.op == OP_CLONE_OBJ ||
        ins.op == OP_ECS_COL_SET || ins.op == OP_MACRO_FIELD_IC ||
        ins.op == OP_MACRO_SOA_ECS || ins.op == OP_MACRO_VEC_MATH) {
      cache.clear();
      continue;
    }
    if (ins.op == OP_MACRO_BRANCH_LOOP &&
        unpackMacroSub(ins.imm32) == MACRO_FUEL_INC_LT_BR_I32) {
      invReg(ins.a);
    } else if (opKillsRegOnNormalFlow(ins, ins.dst)) {
      invReg(ins.dst);
    }
  }
  return changed;
}

static bool compactUnusedHighRegs(RawFn &fn) {
  if (fn.regCount <= 220 || fn.regCount <= fn.paramCount || fn.ops.empty()) return false;
  const uint16_t R = std::min<uint16_t>(fn.regCount, 512);
  std::array<uint8_t, 512> used{}, pinned{};
  for (uint16_t r = 0; r < fn.paramCount && r < 512; ++r) { used[r] = 1; pinned[r] = 1; }
  for (const auto &ins : fn.ops) {
    RegReadKind k = classifyOpRegReads(ins.op);
    if (k == RR_CONSERVATIVE) return false;
    if (ins.op == OP_MACRO_VEC_MATH) {
      for (uint16_t j = 0; j < 3 && ins.dst + j < 512; ++j) { used[ins.dst + j] = 1; pinned[ins.dst + j] = 1; }
      continue;
    }
    if (isVcolOpcode(ins.op) || ins.op == OP_GUARD_FN_ID || ins.op == OP_GUARD_SHAPE ||
        ins.op == OP_MAKE_CLOSURE || ins.op == OP_ENV_NEW) {
      if (ins.dst < 512 && opKillsRegOnNormalFlow(ins, ins.dst)) { used[ins.dst] = 1; pinned[ins.dst] = 1; }
      if (ins.a < 512 && ins.a != 0xFFFF) { used[ins.a] = 1; pinned[ins.a] = 1; }
      if (ins.b < 512 && ins.b != 0xFFFF) { used[ins.b] = 1; pinned[ins.b] = 1; }
      continue;
    }
    if (k == RR_RANGE_AB) {
      if (opKillsRegOnNormalFlow(ins, ins.dst) && ins.dst < 512) used[ins.dst] = 1;
      for (uint32_t j = 0; j < ins.b; ++j) {
        if (ins.a + j < 512) { used[ins.a + j] = 1; pinned[ins.a + j] = 1; }
      }
      continue;
    }
    if (k == RR_RANGE_AB1) {
      if (opKillsRegOnNormalFlow(ins, ins.dst) && ins.dst < 512) used[ins.dst] = 1;
      for (uint32_t j = 0; j <= ins.b; ++j) {
        if (ins.a + j < 512) { used[ins.a + j] = 1; pinned[ins.a + j] = 1; }
      }
      continue;
    }
    if (opKillsRegOnNormalFlow(ins, ins.dst) && ins.dst < 512) used[ins.dst] = 1;
    switch (k) {
      case RR_A: if (ins.a < 512) used[ins.a] = 1; break;
      case RR_A_OPT: if (ins.a < 512) used[ins.a] = 1; break;
      case RR_B_OPT: if (ins.b < 512) used[ins.b] = 1; break;
      case RR_AB: case RR_A_BOPT:
        if (ins.a < 512) used[ins.a] = 1;
        if (ins.b < 512) used[ins.b] = 1;
        break;
      case RR_A_DST:
        if (ins.a < 512) used[ins.a] = 1;
        if (ins.dst < 512) used[ins.dst] = 1;
        break;
      case RR_AB_DST: case RR_AB_DSTOPT:
        if (ins.a < 512) used[ins.a] = 1;
        if (ins.b < 512) used[ins.b] = 1;
        if (ins.dst < 512) used[ins.dst] = 1;
        break;
      case RR_AB_IMM:
        if (ins.a < 512) used[ins.a] = 1;
        if (ins.b < 512) used[ins.b] = 1;
        if (ins.imm32 >= 0 && ins.imm32 < 512) used[static_cast<uint16_t>(ins.imm32)] = 1;
        break;
      case RR_IMM:
        if (ins.imm32 >= 0 && ins.imm32 < 512) used[static_cast<uint16_t>(ins.imm32)] = 1;
        break;
      case RR_MACRO_I32: {
        if (ins.a < 512) used[ins.a] = 1;
        if (ins.b < 512) used[ins.b] = 1;
        uint8_t sub = unpackMacroSub(ins.imm32);
        if (sub == MACRO_MADD_I32 || sub == MACRO_MSUB_I32 ||
            sub == MACRO_SHL_ADD_I32 || sub == MACRO_CLAMP_I32) {
          uint16_t rc = unpackMacroRegC(ins.imm32);
          if (rc < 512) used[rc] = 1;
        }
        break;
      }
      case RR_MACRO_BR:
        if (ins.a < 512) used[ins.a] = 1;
        if (unpackMacroSub(ins.imm32) != MACRO_BR_IF_LT_IMM_I32 && ins.b < 512) used[ins.b] = 1;
        break;
      default: break;
    }
  }
  std::array<uint16_t, 512> remap{};
  for (uint16_t r = 0; r < 512; ++r) remap[r] = r;
  std::vector<uint16_t> freeSlots;
  for (uint16_t r = fn.paramCount; r < R; ++r) {
    if (!used[r]) freeSlots.push_back(r);
  }
  if (freeSlots.empty()) return false;
  size_t fi = 0;
  bool changed = false;
  for (uint16_t r = R; r-- > fn.paramCount && fi < freeSlots.size();) {
    if (used[r] && !pinned[r] && freeSlots[fi] < r) {
      remap[r] = freeSlots[fi++];
      changed = true;
    }
  }
  if (!changed) return false;
  std::array<uint8_t, 512> newNamed{};
  for (uint16_t r = 0; r < 512; ++r) {
    if (fn.isNamedLocal[r]) newNamed[remap[r]] = 1;
  }
  fn.isNamedLocal = newNamed;
  for (auto &ins : fn.ops) {
    if (opKillsRegOnNormalFlow(ins, ins.dst) && ins.dst < 512) ins.dst = remap[ins.dst];
    RegReadKind k = classifyOpRegReads(ins.op);
    if (k == RR_RANGE_AB || k == RR_RANGE_AB1 || isVcolOpcode(ins.op) ||
        ins.op == OP_MACRO_VEC_MATH || ins.op == OP_GUARD_FN_ID ||
        ins.op == OP_GUARD_SHAPE || ins.op == OP_MAKE_CLOSURE || ins.op == OP_ENV_NEW) {
      continue;
    }
    switch (k) {
      case RR_A: if (ins.a < 512) ins.a = remap[ins.a]; break;
      case RR_A_OPT: if (ins.a != 0xFFFF && ins.a < 512) ins.a = remap[ins.a]; break;
      case RR_B_OPT: if (ins.b != 0xFFFF && ins.b < 512) ins.b = remap[ins.b]; break;
      case RR_AB:
        if (ins.a < 512) ins.a = remap[ins.a];
        if (ins.b < 512) ins.b = remap[ins.b];
        break;
      case RR_A_BOPT:
        if (ins.a < 512) ins.a = remap[ins.a];
        if (ins.b != 0xFFFF && ins.b < 512) ins.b = remap[ins.b];
        break;
      case RR_A_DST:
        if (ins.a < 512) ins.a = remap[ins.a];
        if (ins.dst < 512) ins.dst = remap[ins.dst];
        break;
      case RR_AB_DST:
        if (ins.a < 512) ins.a = remap[ins.a];
        if (ins.b < 512) ins.b = remap[ins.b];
        if (ins.dst < 512) ins.dst = remap[ins.dst];
        break;
      case RR_AB_DSTOPT:
        if (ins.a < 512) ins.a = remap[ins.a];
        if (ins.b < 512) ins.b = remap[ins.b];
        if (ins.dst != 0xFFFF && ins.dst < 512) ins.dst = remap[ins.dst];
        break;
      case RR_AB_IMM:
        if (ins.a < 512) ins.a = remap[ins.a];
        if (ins.b < 512) ins.b = remap[ins.b];
        if (ins.imm32 >= 0 && ins.imm32 < 512) ins.imm32 = remap[static_cast<uint16_t>(ins.imm32)];
        break;
      case RR_IMM:
        if (ins.imm32 >= 0 && ins.imm32 < 512) ins.imm32 = remap[static_cast<uint16_t>(ins.imm32)];
        break;
      case RR_MACRO_I32: {
        if (ins.a < 512) ins.a = remap[ins.a];
        if (ins.b < 512) ins.b = remap[ins.b];
        uint8_t sub = unpackMacroSub(ins.imm32);
        if (sub == MACRO_MADD_I32 || sub == MACRO_MSUB_I32 ||
            sub == MACRO_SHL_ADD_I32 || sub == MACRO_CLAMP_I32) {
          uint16_t rc = unpackMacroRegC(ins.imm32);
          if (rc < 512) ins.imm32 = packMacroRegs(sub, remap[rc]);
        }
        break;
      }
      case RR_MACRO_BR:
        if (ins.a < 512) ins.a = remap[ins.a];
        if (unpackMacroSub(ins.imm32) != MACRO_BR_IF_LT_IMM_I32 && ins.b < 512) ins.b = remap[ins.b];
        break;
      default: break;
    }
  }
  return true;
}

void optimizeBytecodeFn(RawFn &fn, const HirFunction &hirFn, const HirProgram &prog, bool isV3) {
  (void)prog;
  if (fn.ops.size() > 2) {
    if (runPassRedundantAssertAndWrap(fn)) {
      for (int iter = 0; iter < 3; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    }
    for (int iter = 0; iter < 4; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    runPassScalarizeVec2f(fn, hirFn, isV3);
    if (runPassBasicBlockFieldGetCse(fn)) {
      for (int iter = 0; iter < 3; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    }
    if (runPassBasicBlockCopyProp(fn)) {
      for (int iter = 0; iter < 4; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    }
    if (runPassTernaryJoinCoalesce(fn)) {
      for (int iter = 0; iter < 3; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    }
    if (runPassDeterministicMacrosAndBranches(fn, hirFn, isV3)) {
      for (int iter = 0; iter < 3; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    }
    if (runPassBasicBlockConstReuse(fn)) {
      for (int iter = 0; iter < 3; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    }
    if (runPassRedundantAssertAndWrap(fn)) {
      for (int iter = 0; iter < 3; ++iter) { if (!runPassDeadMovAndCleanup(fn)) break; }
    }
    runPassNarrowParamTernaryMov(fn, hirFn);
    compactUnusedHighRegs(fn);
  }
  shrinkRegCount(fn);
}

} // namespace tsfg::unified::bc
