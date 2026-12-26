// SPDX-License-Identifier: MIT
#include "aot-module-ctx.h"

namespace tsfg::unified::aot {

BoxedVal FnLowerer::emitBinary(llvm::StringRef op, llvm::StringRef resTy, llvm::StringRef lhsTy,
                    llvm::StringRef rhsTy, BoxedVal l, BoxedVal r, bool elideShiftCheck,
                    const HirExpr *lhsExpr, const HirExpr *rhsExpr) {
  // Equality (`===`, `!==`)
  if (op == "===" || op == "==" || op == "!==" || op == "!=") {
    mlir::Value eqBool;
    bool pureL = !isDynamicTypeAot(lhsTy) && !isUnionType(lhsTy);
    bool pureR = !isDynamicTypeAot(rhsTy) && !isUnionType(rhsTy);
    auto isIdentityEqOnlyType = [&](llvm::StringRef rawTy) -> bool {
      if (rawTy.empty()) return false;
      bool sawAny = false;
      llvm::StringRef rest = rawTy;
      while (!rest.empty()) {
        auto [head, tail] = rest.split('|');
        rest = tail;
        llvm::StringRef p = head.trim();
        if (p.empty()) continue;
        sawAny = true;
        if (p == "null" || p == "undefined" || p == "bool" || p == "boolean") continue;
        if (isDynamicTypeAot(p)) return false;
        if (isArrayType(p) || isSpanType(p)) continue;
        const auto *td = mb.prog.findType(p);
        if (td && td->kind == "class") continue;
        return false;
      }
      return sawAny;
    };
    auto isPureRefOrNullType = [&](llvm::StringRef rawTy) -> bool {
      if (rawTy.empty()) return false;
      bool sawAny = false;
      llvm::StringRef rest = rawTy;
      while (!rest.empty()) {
        auto [head, tail] = rest.split('|');
        rest = tail;
        llvm::StringRef p = head.trim();
        if (p.empty()) continue;
        sawAny = true;
        if (p == "null") continue;
        if (isDynamicTypeAot(p)) return false;
        if (isArrayType(p) || isSpanType(p)) continue;
        const auto *td = mb.prog.findType(p);
        if (td && td->kind == "class") continue;
        return false;
      }
      return sawAny;
    };
    const bool strictEqOp = (op == "===" || op == "!==");
    const bool nullCmpL = (lhsTy.trim() == "null" && isPureRefOrNullType(rhsTy));
    const bool nullCmpR = (rhsTy.trim() == "null" && isPureRefOrNullType(lhsTy));
    auto collectUninitRefVars = [&](auto &&self, const HirStmt &s, std::set<std::string> &out) -> void {
      if (s.kind == "var" && !s.expr && !s.name.empty()) {
        llvm::StringRef st = llvm::StringRef(s.type).trim();
        const bool isPrim =
            st == "i32" || st == "i16" || st == "i8" || st == "u32" || st == "u16" || st == "u8" ||
            st == "i64" || st == "u64" || st == "isize" || st == "usize" ||
            st == "f64" || st == "f32" || st == "f16" || st == "number" ||
            st == "bool" || st == "boolean" || st == "void" || st == "never";
        if (!isPrim) out.insert(s.name);
      }
      if (s.init) self(self, *s.init, out);
      for (const HirStmt &x : s.thenStmts) self(self, x, out);
      for (const HirStmt &x : s.elseStmts) self(self, x, out);
      for (const HirStmt &x : s.body) self(self, x, out);
      for (const HirStmt &x : s.catchBody) self(self, x, out);
      for (const HirStmt &x : s.finallyBody) self(self, x, out);
      for (const auto &cs : s.cases) {
        for (const HirStmt &x : cs.body) self(self, x, out);
      }
    };
    auto exprMayReadUninitVar = [&](auto &&self, const HirExpr *ex,
                                    const std::set<std::string> &uninitVars) -> bool {
      if (!ex) return true;
      llvm::StringRef k = ex->kind;
      if (k == "var_ref") return uninitVars.count(ex->name) != 0;
      if (k == "cond") {
        return self(self, ex->thenExpr.get(), uninitVars) ||
               self(self, ex->elseExpr.get(), uninitVars);
      }
      if (k == "assign") return self(self, ex->right.get(), uninitVars);
      if (k == "prop_get" || k == "elem_get" || k == "call" || k == "method_call" ||
          k == "new" || k == "this" || k == "lit" || k == "null" ||
          k == "array_lit" || k == "obj_lit") {
        return false;
      }
      return true;
    };
    auto cmpOperandMayBeUninitRefVar = [&](const HirExpr *cmpExpr) -> bool {
      std::set<std::string> uninitVars;
      for (const HirStmt &s : fn.body) {
        collectUninitRefVars(collectUninitRefVars, s, uninitVars);
      }
      if (uninitVars.empty()) return false;
      return exprMayReadUninitVar(exprMayReadUninitVar, cmpExpr, uninitVars);
    };
    if (pureL && pureR && (lhsTy == "f64" || lhsTy == "number") && (rhsTy == "f64" || rhsTy == "number")) {
      auto lf = mb.payToF64(l.pay, lhsTy);
      auto rf = mb.payToF64(r.pay, rhsTy);
      eqBool = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, lf, rf);
    } else if (pureL && pureR && (lhsTy == "f32" || lhsTy == "f16") && (rhsTy == "f32" || rhsTy == "f16")) {
      auto lf = mb.payToF32(l.pay, lhsTy);
      auto rf = mb.payToF32(r.pay, rhsTy);
      eqBool = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, lf, rf);
    } else if (strictEqOp && (nullCmpL || nullCmpR)) {
      if (cmpOperandMayBeUninitRefVar(nullCmpL ? rhsExpr : lhsExpr)) {
        mlir::Value objTag = nullCmpL ? r.tag : l.tag;
        eqBool = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, objTag, mb.cI16(TAG_NULL));
      } else {
        mlir::Value objPay = nullCmpL ? r.pay : l.pay;
        eqBool = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, objPay, mb.cI64(0));
      }
    } else if ((pureL && pureR &&
                (((lhsTy == "i32" || lhsTy == "i16" || lhsTy == "i8") &&
                  (rhsTy == "i32" || rhsTy == "i16" || rhsTy == "i8")) ||
                 ((lhsTy == "u32" || lhsTy == "u16" || lhsTy == "u8") &&
                  (rhsTy == "u32" || rhsTy == "u16" || rhsTy == "u8")) ||
                 ((lhsTy == "i64" || lhsTy == "isize") && (rhsTy == "i64" || rhsTy == "isize")) ||
                 ((lhsTy == "u64" || lhsTy == "usize") && (rhsTy == "u64" || rhsTy == "usize")) ||
                 ((lhsTy == "bool" || lhsTy == "boolean") && (rhsTy == "bool" || rhsTy == "boolean")))) ||
               (strictEqOp && isIdentityEqOnlyType(lhsTy) && isIdentityEqOnlyType(rhsTy))) {
      auto eqTag = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.tag, r.tag);
      auto eqPay = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.pay, r.pay);
      eqBool = mlir::arith::AndIOp::create(mb.b, loc(), eqTag, eqPay);
    } else {
      eqBool = mb.callFuncRet("tsfg_strict_eq_helper", mb.i1Ty,
                              {engArg, l.tag, l.pay, r.tag, r.pay, mb.cI1(false)});
    }
    if (op == "!==" || op == "!=") {
      eqBool = mlir::arith::XOrIOp::create(mb.b, loc(), eqBool, mb.cI1(true));
    }
    return {mb.cI16(TAG_BOOL), mb.boolToPay(eqBool)};
  }

  // String concat
  if (op == "+" && (resTy == "string" || lhsTy == "string" || rhsTy == "string")) {
    auto res = mb.callRet("tsfg_rt_string_concat", mb.ptrTy, {engArg, mb.payToPtr(l.pay), mb.payToPtr(r.pay)});
    return {mb.cI16(TAG_STRING), mb.ptrToPay(res)};
  }

  llvm::StringRef opTy = (op == "<" || op == "<=" || op == ">" || op == ">=") ? lhsTy : resTy;
  if (opTy.empty() || isUnionType(opTy)) opTy = lhsTy;

  // Strict IEEE f16 (compute in f32 then round to binary16 via runtime helper; zero double-rounding)
  if (opTy == "f16") {
    auto lf = mb.payToF32(l.pay, lhsTy);
    auto rf = mb.payToF32(r.pay, rhsTy);
    auto roundF16 = [&](mlir::Value f32Val) -> BoxedVal {
      auto d = mlir::arith::ExtFOp::create(mb.b, loc(), mb.f64Ty, f32Val, mlir::arith::FastMathFlagsAttr{}).getResult();
      auto r = mb.callRet("tsfg_rt_round_f16", mb.f32Ty, {d});
      return {mb.cI16(TAG_F32), mb.canonF32(r)};
    };
    if (op == "+") return roundF16(mlir::arith::AddFOp::create(mb.b, loc(), lf, rf));
    if (op == "-") return roundF16(mlir::arith::SubFOp::create(mb.b, loc(), lf, rf));
    if (op == "*") return roundF16(mlir::arith::MulFOp::create(mb.b, loc(), lf, rf));
    if (op == "/") return roundF16(mlir::arith::DivFOp::create(mb.b, loc(), lf, rf));
    if (op == "%") {
      if (mb.isWasm32) {
        mb.declareExtern("tsfg_rt_det_fmod_f32", mb.f32Ty, {mb.f32Ty, mb.f32Ty});
        return roundF16(mb.callRet("tsfg_rt_det_fmod_f32", mb.f32Ty, {lf, rf}));
      }
      return roundF16(mlir::arith::RemFOp::create(mb.b, loc(), lf, rf));
    }
    if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, lf, rf))};
    if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLE, lf, rf))};
    if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, lf, rf))};
    if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, lf, rf))};
  }

  // Strict IEEE f32 (NO FMA, canonical quiet NaN)
  if (opTy == "f32") {
    auto lf = mb.payToF32(l.pay, lhsTy);
    auto rf = mb.payToF32(r.pay, rhsTy);
    if (op == "+") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::AddFOp::create(mb.b, loc(), lf, rf))};
    if (op == "-") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::SubFOp::create(mb.b, loc(), lf, rf))};
    if (op == "*") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::MulFOp::create(mb.b, loc(), lf, rf))};
    if (op == "/") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::DivFOp::create(mb.b, loc(), lf, rf))};
    if (op == "%") {
      if (mb.isWasm32) {
        mb.declareExtern("tsfg_rt_det_fmod_f32", mb.f32Ty, {mb.f32Ty, mb.f32Ty});
        return {mb.cI16(TAG_F32), mb.canonF32(mb.callRet("tsfg_rt_det_fmod_f32", mb.f32Ty, {lf, rf}))};
      }
      return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::RemFOp::create(mb.b, loc(), lf, rf))};
    }
    if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, lf, rf))};
    if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLE, lf, rf))};
    if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, lf, rf))};
    if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, lf, rf))};
  }

  // Strict IEEE f64 (NO FMA, canonical quiet NaN)
  if (opTy == "f64" || opTy == "number") {
    auto lf = mb.payToF64(l.pay, lhsTy);
    auto rf = mb.payToF64(r.pay, rhsTy);
    if (op == "+") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::AddFOp::create(mb.b, loc(), lf, rf))};
    if (op == "-") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::SubFOp::create(mb.b, loc(), lf, rf))};
    if (op == "*") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::MulFOp::create(mb.b, loc(), lf, rf))};
    if (op == "/") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::DivFOp::create(mb.b, loc(), lf, rf))};
    if (op == "%") {
      if (mb.isWasm32) {
        mb.declareExtern("tsfg_rt_det_fmod_f64", mb.f64Ty, {mb.f64Ty, mb.f64Ty});
        return {mb.cI16(TAG_F64), mb.canonF64(mb.callRet("tsfg_rt_det_fmod_f64", mb.f64Ty, {lf, rf}))};
      }
      return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::RemFOp::create(mb.b, loc(), lf, rf))};
    }
    if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, lf, rf))};
    if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLE, lf, rf))};
    if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, lf, rf))};
    if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, lf, rf))};
  }

  // i64 / u64 / isize / usize
  if (opTy == "i64" || opTy == "isize" || opTy == "u64" || opTy == "usize") {
    bool isU = (opTy == "u64" || opTy == "usize");
    uint16_t tag = isU ? TAG_U64 : TAG_I64;
    if (op == "+") return {mb.cI16(tag), mlir::arith::AddIOp::create(mb.b, loc(), l.pay, r.pay)};
    if (op == "-") return {mb.cI16(tag), mlir::arith::SubIOp::create(mb.b, loc(), l.pay, r.pay)};
    if (op == "*") return {mb.cI16(tag), mlir::arith::MulIOp::create(mb.b, loc(), l.pay, r.pay)};
    if (op == "&") return {mb.cI16(tag), mlir::arith::AndIOp::create(mb.b, loc(), l.pay, r.pay)};
    if (op == "|") return {mb.cI16(tag), mlir::arith::OrIOp::create(mb.b, loc(), l.pay, r.pay)};
    if (op == "^") return {mb.cI16(tag), mlir::arith::XOrIOp::create(mb.b, loc(), l.pay, r.pay)};
    if (op == "/" || op == "%") {
      auto isZero = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, r.pay, mb.cI64(0));
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isZero, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap((op == "/" ? RT_TRAP_DIVIDE_ZERO : RT_TRAP_REMAINDER_ZERO));
      mb.b.setInsertionPointToStart(okB);
      if (isU) {
        auto res = (op == "/") ? mlir::arith::DivUIOp::create(mb.b, loc(), l.pay, r.pay).getResult()
                               : mlir::arith::RemUIOp::create(mb.b, loc(), l.pay, r.pay).getResult();
        return {mb.cI16(tag), res};
      }
      // Exact R01 wrapping signed MIN/-1 semantics (`INT64_MIN / -1 == INT64_MIN`, `INT64_MIN % -1 == 0`)
      auto isMin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.pay, mb.cI64(INT64_MIN));
      auto isNeg1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, r.pay, mb.cI64(-1));
      auto isOv = mlir::arith::AndIOp::create(mb.b, loc(), isMin, isNeg1);
      auto safeR = mlir::arith::SelectOp::create(mb.b, loc(), isOv, mb.cI64(1), r.pay);
      if (op == "/") {
        return {mb.cI16(tag), mlir::arith::DivSIOp::create(mb.b, loc(), l.pay, safeR)};
      }
      return {mb.cI16(tag), mlir::arith::RemSIOp::create(mb.b, loc(), l.pay, safeR)};
    }
    if (op == "<<" || op == ">>" || op == ">>>") {
      mlir::Value cnt64 = r.pay;
      if (rhsTy != "i64" && rhsTy != "isize" && rhsTy != "u64" && rhsTy != "usize") {
        auto r32 = mb.payToI32(r.pay);
        cnt64 = (rhsTy == "u32" || rhsTy == "u16" || rhsTy == "u8")
                    ? mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, r32).getResult()
                    : mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, r32).getResult();
      }
      if (!elideShiftCheck) {
        // `tsfg_rt_shift_check` returns 1 if valid, 0 + sets TRAP_SHIFT_COUNT(15) if invalid!
        auto chk = mb.callRet("tsfg_rt_shift_check", mb.i32Ty, {engArg, cnt64, mb.cI32(64)});
        auto bad = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, chk, mb.cI32(0));
        auto *okB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapExitBlk ? trapExitBlk : exitBlk, okB);
        mb.b.setInsertionPointToStart(okB);
      }
      auto amt64 = mlir::arith::AndIOp::create(mb.b, loc(), cnt64, mb.cI64(63));
      if (op == "<<") return {mb.cI16(tag), mlir::arith::ShLIOp::create(mb.b, loc(), l.pay, amt64)};
      if (op == ">>>" || isU) return {mb.cI16(tag), mlir::arith::ShRUIOp::create(mb.b, loc(), l.pay, amt64)};
      return {mb.cI16(tag), mlir::arith::ShRSIOp::create(mb.b, loc(), l.pay, amt64)};
    }
    if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::ult : mlir::arith::CmpIPredicate::slt, l.pay, r.pay))};
    if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::ule : mlir::arith::CmpIPredicate::sle, l.pay, r.pay))};
    if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::ugt : mlir::arith::CmpIPredicate::sgt, l.pay, r.pay))};
    if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::uge : mlir::arith::CmpIPredicate::sge, l.pay, r.pay))};
  }

  // 32-bit and sub-32 integers (i32, u32, i16, u16, i8, u8)
  bool isU32 = (opTy == "u32" || opTy == "u16" || opTy == "u8");
  uint16_t resTag = isU32 ? TAG_U32 : TAG_I32;
  auto li = mb.payToI32(l.pay);
  auto ri = mb.payToI32(r.pay);

  if (op == "+") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), li, ri))}, opTy);
  if (op == "-") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), li, ri))}, opTy);
  if (op == "*") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::MulIOp::create(mb.b, loc(), li, ri))}, opTy);
  if (op == "&") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::AndIOp::create(mb.b, loc(), li, ri))}, opTy);
  if (op == "|") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::OrIOp::create(mb.b, loc(), li, ri))}, opTy);
  if (op == "^") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::XOrIOp::create(mb.b, loc(), li, ri))}, opTy);

  if (op == "/" || op == "%") {
    auto isZero = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, ri, mb.cI32(0));
    auto *trapB = createBlock();
    auto *okB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), isZero, trapB, okB);
    mb.b.setInsertionPointToStart(trapB);
    emitSetTrap((op == "/" ? RT_TRAP_DIVIDE_ZERO : RT_TRAP_REMAINDER_ZERO));
    mb.b.setInsertionPointToStart(okB);
    if (isU32) {
      auto res = (op == "/") ? mlir::arith::DivUIOp::create(mb.b, loc(), li, ri).getResult()
                             : mlir::arith::RemUIOp::create(mb.b, loc(), li, ri).getResult();
      return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(res)}, opTy);
    }
    // Exact R01 wrapping signed MIN/-1 semantics (`INT32_MIN / -1 == INT32_MIN`, `INT32_MIN % -1 == 0`)
    auto isMin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, li, mb.cI32(INT32_MIN));
    auto isNeg1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, ri, mb.cI32(-1));
    auto isOv = mlir::arith::AndIOp::create(mb.b, loc(), isMin, isNeg1);
    auto safeR = mlir::arith::SelectOp::create(mb.b, loc(), isOv, mb.cI32(1), ri);
    if (op == "/") {
      return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::DivSIOp::create(mb.b, loc(), li, safeR))}, opTy);
    }
    return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::RemSIOp::create(mb.b, loc(), li, safeR))}, opTy);
  }

  if (op == "<<" || op == ">>" || op == ">>>") {
    int32_t shiftWidth = (opTy == "i8" || opTy == "u8") ? 8
                       : (opTy == "i16" || opTy == "u16") ? 16 : 32;
    if (!elideShiftCheck) {
      mlir::Value cnt64;
      if (rhsTy == "i64" || rhsTy == "isize" || rhsTy == "u64" || rhsTy == "usize") {
        cnt64 = r.pay;
      } else if (rhsTy == "u32" || rhsTy == "u16" || rhsTy == "u8") {
        cnt64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, ri).getResult();
      } else {
        cnt64 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, ri).getResult();
      }
      // `tsfg_rt_shift_check` returns 1 on valid, 0 + TRAP_SHIFT_COUNT(15) on invalid!
      auto chk = mb.callRet("tsfg_rt_shift_check", mb.i32Ty, {engArg, cnt64, mb.cI32(shiftWidth)});
      auto bad = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, chk, mb.cI32(0));
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapExitBlk ? trapExitBlk : exitBlk, okB);
      mb.b.setInsertionPointToStart(okB);
    }
    auto sh32 = mlir::arith::AndIOp::create(mb.b, loc(), ri, mb.cI32(31));
    if (op == "<<") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::ShLIOp::create(mb.b, loc(), li, sh32))}, opTy);
    if (op == ">>>" || isU32) return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::ShRUIOp::create(mb.b, loc(), li, sh32))}, opTy);
    return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::ShRSIOp::create(mb.b, loc(), li, sh32))}, opTy);
  }

  if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::ult : mlir::arith::CmpIPredicate::slt, li, ri))};
  if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::ule : mlir::arith::CmpIPredicate::sle, li, ri))};
  if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::ugt : mlir::arith::CmpIPredicate::sgt, li, ri))};
  if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::uge : mlir::arith::CmpIPredicate::sge, li, ri))};

  return {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), li, ri))};
}

BoxedVal FnLowerer::lowerCastConvertExpr(const HirExpr *e) {
  BoxedVal v = lowerExpr(e->left.get());
  llvm::StringRef srcTy = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
  llvm::StringRef dstTy = e->type;
  bool isChecked = (e->kind == "convert" && e->convKind == "checked");
  bool isReinterpret = (e->kind == "convert" && e->convKind == "reinterpret");
  int32_t narrowTrap = RT_TRAP_NARROW;

  // 1. Exact bit-preserving reinterpretations (NO NaN canonicalization per R01 §4.3!).
  if (isReinterpret) {
    if (srcTy == "f16" && dstTy == "u16") {
      auto bits = mb.callRet("tsfg_rt_f16_to_u16_bits",
                             mb.i32Ty, {mb.payToF32(v.pay, "f16")});
      return {mb.cI16(TAG_U32), mb.i32ToPay(bits)};
    }
    if (dstTy == "f16") {
      auto f = mb.callRet("tsfg_rt_u16_bits_to_f16",
                          mb.f32Ty, {mb.payToI32(v.pay)});
      return {mb.cI16(TAG_F32), mb.canonF32(f)};
    }
    if (dstTy == "u32") return {mb.cI16(TAG_U32), mb.i32ToPay(mb.payToI32(v.pay))};
    if (dstTy == "i32") return {mb.cI16(TAG_I32), mb.i32ToPay(mb.payToI32(v.pay))};
    if (dstTy == "f32") return {mb.cI16(TAG_F32), mb.i32ToPay(mb.payToI32(v.pay))};
    if (dstTy == "u64" || dstTy == "usize") return {mb.cI16(TAG_U64), v.pay};
    if (dstTy == "i64" || dstTy == "isize") return {mb.cI16(TAG_I64), v.pay};
    if (dstTy == "f64" || dstTy == "number") return {mb.cI16(TAG_F64), v.pay};
    return v;
  }

  // Dynamic helper extracting any boxed scalar to f64 (handles f64, f32, i32, u32, i64, u64).
  // Note: TS `typeof e === "number"` narrows `unknown` to HIR `"f64"`/`"number"`, so runtime
  // values typed `"f64"`/`"number"` may carry any numeric `ValTag` (e.g. `throw 40` -> TAG_I32).
  bool dynSrc = srcTy.empty() || srcTy == "unknown" || srcTy == "any" || srcTy == "number" ||
                srcTy == "f64" || isUnionType(srcTy);
  auto extractAnyToF64 = [&](BoxedVal bv) -> mlir::Value {
    if (!dynSrc) return mb.payToF64(bv.pay, srcTy);
    auto fromI32 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
    auto fromU32 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
    auto fromI64 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
    auto fromU64 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
    auto fromF32 = mb.payToF64(bv.pay, "f32");
    auto asF64 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
    mlir::Value d = fromI32;
    d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U32)), fromU32, d);
    d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_I64)), fromI64, d);
    d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U64)), fromU64, d);
    d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F32)), fromF32, d);
    d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F64)), asF64, d);
    return d;
  };

  if (dstTy == "f64" || dstTy == "number") {
    auto d = extractAnyToF64(v);
    return {mb.cI16(TAG_F64), mb.canonF64(d)};
  }

  if (dstTy == "f16") {
    auto d = extractAnyToF64(v);
    auto f = mb.callRet("tsfg_rt_round_f16", mb.f32Ty, {d});
    if (isChecked) {
      auto dBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, d);
      auto dAbs = mlir::arith::AndIOp::create(mb.b, loc(), dBits, mb.cI64(0x7fffffffffffffffLL));
      auto dIsFinite = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, dAbs, mb.cI64(0x7ff0000000000000LL));
      auto fBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i32Ty, f);
      auto fAbs = mlir::arith::AndIOp::create(mb.b, loc(), fBits, mb.cI32(0x7fffffff));
      auto fIsInf = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fAbs, mb.cI32(0x7f800000));
      auto bad = mlir::arith::AndIOp::create(mb.b, loc(), dIsFinite, fIsInf);
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(narrowTrap);
      mb.b.setInsertionPointToStart(okB);
    }
    return {mb.cI16(TAG_F32), mb.canonF32(f)};
  }

  if (dstTy == "f32") {
    if (!dynSrc && srcTy == "f32") {
      return {mb.cI16(TAG_F32), mb.canonF32(mb.payToF32(v.pay, "f32"))};
    }
    if (!dynSrc && (srcTy == "i8" || srcTy == "i16" || srcTy == "i32")) {
      auto f = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f32Ty, mb.payToI32(v.pay)).getResult();
      auto bits32 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i32Ty, f).getResult();
      return {mb.cI16(TAG_F32), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, bits32).getResult()};
    }
    if (!dynSrc && (srcTy == "u8" || srcTy == "u16" || srcTy == "u32" || srcTy == "bool" || srcTy == "boolean")) {
      auto f = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f32Ty, mb.payToI32(v.pay)).getResult();
      auto bits32 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i32Ty, f).getResult();
      return {mb.cI16(TAG_F32), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, bits32).getResult()};
    }
    auto d = extractAnyToF64(v);
    auto f = mlir::arith::TruncFOp::create(mb.b, loc(), mb.f32Ty, d,
                                           mlir::arith::RoundingModeAttr{},
                                           mlir::arith::FastMathFlagsAttr{}).getResult();
    if (isChecked) {
      // Single-branch finite fast path: if `|f| < +Inf`, `f` is finite (not NaN, not Inf)!
      auto fBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i32Ty, f).getResult();
      auto fAbs = mlir::arith::AndIOp::create(mb.b, loc(), fBits, mb.cI32(0x7fffffff));
      auto fFinite = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, fAbs, mb.cI32(0x7f800000));
      auto resSlot = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i64Ty, mb.cI32(1), 8);
      auto *fastB = createBlock();
      auto *slowB = createBlock();
      auto *trapB = createBlock();
      auto *canonB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), fFinite, fastB, slowB);
      mb.b.setInsertionPointToStart(fastB);
      mlir::LLVM::StoreOp::create(
          mb.b, loc(), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, fBits).getResult(), resSlot);
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(slowB);
      auto dBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, d);
      auto dAbs = mlir::arith::AndIOp::create(mb.b, loc(), dBits, mb.cI64(0x7fffffffffffffffLL));
      auto dIsFinite = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, dAbs, mb.cI64(0x7ff0000000000000LL));
      auto fIsInf = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fAbs, mb.cI32(0x7f800000));
      auto bad = mlir::arith::AndIOp::create(mb.b, loc(), dIsFinite, fIsInf);
      mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapB, canonB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(narrowTrap);
      mb.b.setInsertionPointToStart(canonB);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.canonF32(f), resSlot);
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return {mb.cI16(TAG_F32), mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, resSlot).getResult()};
    }
    return {mb.cI16(TAG_F32), mb.canonF32(f)};
  }

  // 2. Checked integer conversions (`toI8`..`toU64`) matching `tsfg-vm.zig:1547-1658` bit-for-bit!
  if (isChecked && (dstTy == "i8" || dstTy == "i16" || dstTy == "i32" || dstTy == "i64" || dstTy == "isize" ||
                    dstTy == "u8" || dstTy == "u16" || dstTy == "u32" || dstTy == "u64" || dstTy == "usize")) {
    auto emitTrapIf = [&](mlir::Value cond) {
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), cond, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(narrowTrap);
      mb.b.setInsertionPointToStart(okB);
    };
    auto cF64 = [&](double dv) -> mlir::Value {
      return mlir::arith::ConstantFloatOp::create(mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f64Ty), llvm::APFloat(dv)).getResult();
    };
    auto emitFloatChecked = [&](mlir::Value f) -> BoxedVal {
      auto fBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, f);
      auto fAbs = mlir::arith::AndIOp::create(mb.b, loc(), fBits, mb.cI64(0x7fffffffffffffffLL));
      auto nanOrInf = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, fAbs, mb.cI64(0x7ff0000000000000LL));
      emitTrapIf(nanOrInf);
      if (dstTy == "i8" || dstTy == "i16" || dstTy == "i32") {
        double loExc = (dstTy == "i8") ? -129.0 : (dstTy == "i16" ? -32769.0 : -2147483649.0);
        double hiExc = (dstTy == "i8") ? 128.0 : (dstTy == "i16" ? 32768.0 : 2147483648.0);
        auto badLo = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::ULE, f, cF64(loExc));
        auto badHi = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UGE, f, cF64(hiExc));
        emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
        auto iv = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, f);
        return {mb.cI16(TAG_I32), mb.i32ToPay(iv)};
      }
      if (dstTy == "i64" || dstTy == "isize") {
        auto badLo = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::ULT, f, cF64(-9223372036854775808.0));
        auto badHi = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UGE, f, cF64(9223372036854775808.0));
        emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
        return {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, f)};
      }
      // Unsigned targets: trunc(f) >= 0.0 <=> f > -1.0; clamp (-1, 0) to 0.0 before FPToUI!
      double hiExc = (dstTy == "u8") ? 256.0 : (dstTy == "u16" ? 65536.0 : (dstTy == "u32" ? 4294967296.0 : 18446744073709551616.0));
      auto badLo = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::ULE, f, cF64(-1.0));
      auto badHi = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UGE, f, cF64(hiExc));
      emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
      auto isSubZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, f, cF64(0.0));
      auto safeF = mlir::arith::SelectOp::create(mb.b, loc(), isSubZero, cF64(0.0), f);
      if (dstTy == "u64" || dstTy == "usize") {
        return {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, safeF)};
      }
      auto uv = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, safeF);
      return {mb.cI16(TAG_U32), mb.i32ToPay(uv)};
    };
    auto emitU64Checked = [&](mlir::Value u) -> BoxedVal {
      if (dstTy == "u64" || dstTy == "usize") return {mb.cI16(TAG_U64), u};
      uint64_t hi = (dstTy == "i8") ? 127ULL : (dstTy == "i16") ? 32767ULL : (dstTy == "i32") ? 2147483647ULL
                  : (dstTy == "i64" || dstTy == "isize") ? static_cast<uint64_t>(INT64_MAX)
                  : (dstTy == "u8") ? 255ULL : (dstTy == "u16") ? 65535ULL : 4294967295ULL;
      emitTrapIf(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ugt, u, mb.cI64(static_cast<int64_t>(hi))));
      if (dstTy == "i64" || dstTy == "isize") return {mb.cI16(TAG_I64), u};
      uint16_t tag = (dstTy == "u8" || dstTy == "u16" || dstTy == "u32") ? TAG_U32 : TAG_I32;
      return {mb.cI16(tag), mb.i32ToPay(mb.payToI32(u))};
    };
    auto emitI64Checked = [&](mlir::Value iv) -> BoxedVal {
      if (dstTy == "i64" || dstTy == "isize") return {mb.cI16(TAG_I64), iv};
      if (dstTy == "u64" || dstTy == "usize") {
        emitTrapIf(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, iv, mb.cI64(0)));
        return {mb.cI16(TAG_U64), iv};
      }
      int64_t lo = (dstTy == "i8") ? -128LL : (dstTy == "i16") ? -32768LL : (dstTy == "i32") ? static_cast<int64_t>(INT32_MIN) : 0LL;
      int64_t hi = (dstTy == "i8") ? 127LL : (dstTy == "i16") ? 32767LL : (dstTy == "i32") ? static_cast<int64_t>(INT32_MAX)
                 : (dstTy == "u8") ? 255LL : (dstTy == "u16") ? 65535LL : 4294967295LL;
      auto badLo = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, iv, mb.cI64(lo));
      auto badHi = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, iv, mb.cI64(hi));
      emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
      uint16_t tag = (dstTy == "u8" || dstTy == "u16" || dstTy == "u32") ? TAG_U32 : TAG_I32;
      return {mb.cI16(tag), mb.i32ToPay(mb.payToI32(iv))};
    };

    if (!dynSrc) {
      if (srcTy == "f32" && dstTy == "i32") {
        auto f = mb.payToF32(v.pay, "f32");
        auto cF32 = [&](float fv) -> mlir::Value {
          return mlir::arith::ConstantFloatOp::create(
                     mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(fv))
              .getResult();
        };
        auto geLo = mlir::arith::CmpFOp::create(
            mb.b, loc(), mlir::arith::CmpFPredicate::OGE, f, cF32(-2147483648.0f));
        auto ltHi = mlir::arith::CmpFOp::create(
            mb.b, loc(), mlir::arith::CmpFPredicate::OLT, f, cF32(2147483648.0f));
        auto inRange = mlir::arith::AndIOp::create(mb.b, loc(), geLo, ltHi);
        emitTrapIf(mlir::arith::XOrIOp::create(mb.b, loc(), inRange, mb.cI1(true)));
        auto iv = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, f);
        return {mb.cI16(TAG_I32), mb.i32ToPay(iv)};
      }
      if (srcTy == "f64" || srcTy == "number" || srcTy == "f32" || srcTy == "f16") {
        return emitFloatChecked(mb.payToF64(v.pay, srcTy));
      }
      if (srcTy == "u64" || srcTy == "usize") {
        return emitU64Checked(v.pay);
      }
      mlir::Value iv = v.pay;
      if (srcTy == "i32" || srcTy == "i16" || srcTy == "i8") {
        iv = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
      } else if (srcTy == "u32" || srcTy == "u16" || srcTy == "u8" || srcTy == "bool" || srcTy == "boolean") {
        iv = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
      }
      return emitI64Checked(iv);
    }

    // Dynamic runtime tag dispatch (unknown / any / union)
    auto resSlot = allocLocalSlot(dstTy.str());
    auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
    auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
    auto isU64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64));
    auto *f64B = createBlock();
    auto *chkF32 = createBlock();
    auto *f32B = createBlock();
    auto *chkU64 = createBlock();
    auto *u64B = createBlock();
    auto *intB = createBlock();
    auto *doneB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);

    mb.b.setInsertionPointToStart(f64B);
    storeSlot(resSlot, emitFloatChecked(mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay)));
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);

    mb.b.setInsertionPointToStart(chkF32);
    mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, chkU64);

    mb.b.setInsertionPointToStart(f32B);
    storeSlot(resSlot, emitFloatChecked(mb.payToF64(v.pay, "f32")));
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);

    mb.b.setInsertionPointToStart(chkU64);
    mlir::cf::CondBranchOp::create(mb.b, loc(), isU64, u64B, intB);

    mb.b.setInsertionPointToStart(u64B);
    storeSlot(resSlot, emitU64Checked(v.pay));
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);

    mb.b.setInsertionPointToStart(intB);
    auto isI64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64));
    auto isU32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U32));
    auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
    auto u32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
    mlir::Value iv = mlir::arith::SelectOp::create(mb.b, loc(), isU32, u32, s32);
    iv = mlir::arith::SelectOp::create(mb.b, loc(), isI64, v.pay, iv);
    storeSlot(resSlot, emitI64Checked(iv));
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);

    mb.b.setInsertionPointToStart(doneB);
    return loadSlot(resSlot);
  }

  // 3. Wrapping conversions (`wrapI8`..`wrapU64`) and unchecked `cast` narrowing!
  if (dstTy == "i64" || dstTy == "isize") {
    if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
      auto d = mb.payToF64(v.pay, srcTy);
      return {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, d)};
    }
    if (dynSrc) {
      auto resSlot = allocLocalSlot("i64");
      auto isI64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64));
      auto isU64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64));
      auto isU32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U32));
      auto is64 = mlir::arith::OrIOp::create(mb.b, loc(), isI64, isU64);
      auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
      auto u32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
      mlir::Value iv = mlir::arith::SelectOp::create(mb.b, loc(), isU32, u32, s32);
      storeSlot(resSlot, {mb.cI16(TAG_I64), mlir::arith::SelectOp::create(mb.b, loc(), is64, v.pay, iv)});
      auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
      auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
      auto *f64B = createBlock();
      auto *chkF32 = createBlock();
      auto *f32B = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
      mb.b.setInsertionPointToStart(f64B);
      auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
      storeSlot(resSlot, {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, d)});
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(chkF32);
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
      mb.b.setInsertionPointToStart(f32B);
      auto f = mb.payToF32(v.pay, "f32");
      storeSlot(resSlot, {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, f)});
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (srcTy == "i64" || srcTy == "u64" || srcTy == "isize" || srcTy == "usize") {
      return {mb.cI16(TAG_I64), v.pay};
    }
    if (srcTy == "u32" || srcTy == "u16" || srcTy == "u8") {
      return {mb.cI16(TAG_I64), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay))};
    }
    return {mb.cI16(TAG_I64), mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay))};
  }
  if (dstTy == "u64" || dstTy == "usize") {
    if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
      auto d = mb.payToF64(v.pay, srcTy);
      return {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, d)};
    }
    if (dynSrc) {
      auto resSlot = allocLocalSlot("u64");
      auto isI64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64));
      auto isU64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64));
      auto isI32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I32));
      auto is64 = mlir::arith::OrIOp::create(mb.b, loc(), isI64, isU64);
      auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
      auto u32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
      mlir::Value iv = mlir::arith::SelectOp::create(mb.b, loc(), isI32, s32, u32);
      storeSlot(resSlot, {mb.cI16(TAG_U64), mlir::arith::SelectOp::create(mb.b, loc(), is64, v.pay, iv)});
      auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
      auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
      auto *f64B = createBlock();
      auto *chkF32 = createBlock();
      auto *f32B = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
      mb.b.setInsertionPointToStart(f64B);
      auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
      storeSlot(resSlot, {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, d)});
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(chkF32);
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
      mb.b.setInsertionPointToStart(f32B);
      auto f = mb.payToF32(v.pay, "f32");
      storeSlot(resSlot, {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, f)});
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (srcTy == "i64" || srcTy == "u64" || srcTy == "isize" || srcTy == "usize") {
      return {mb.cI16(TAG_U64), v.pay};
    }
    if (srcTy == "i32" || srcTy == "i16" || srcTy == "i8") {
      return {mb.cI16(TAG_U64), mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay))};
    }
    return {mb.cI16(TAG_U64), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay))};
  }
  if (dstTy == "i32" || dstTy == "i8" || dstTy == "i16") {
    if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
      auto d = mb.payToF64(v.pay, srcTy);
      auto iv = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, d);
      return emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(iv)}, dstTy);
    }
    if (dynSrc) {
      auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
      auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
      auto raw32 = mb.payToI32(v.pay);
      auto resSlot = allocLocalSlot(dstTy.str());
      storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(raw32)}, dstTy));
      auto *f64B = createBlock();
      auto *chkF32 = createBlock();
      auto *f32B = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
      mb.b.setInsertionPointToStart(f64B);
      auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
      auto iv = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, d);
      storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(iv)}, dstTy));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(chkF32);
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
      mb.b.setInsertionPointToStart(f32B);
      auto f = mb.payToF32(v.pay, "f32");
      auto ivf = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, f);
      storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(ivf)}, dstTy));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    return emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(mb.payToI32(v.pay))}, dstTy);
  }
  if (dstTy == "u32" || dstTy == "u8" || dstTy == "u16") {
    if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
      auto d = mb.payToF64(v.pay, srcTy);
      auto iv = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, d);
      return emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(iv)}, dstTy);
    }
    if (dynSrc) {
      auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
      auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
      auto raw32 = mb.payToI32(v.pay);
      auto resSlot = allocLocalSlot(dstTy.str());
      storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(raw32)}, dstTy));
      auto *f64B = createBlock();
      auto *chkF32 = createBlock();
      auto *f32B = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
      mb.b.setInsertionPointToStart(f64B);
      auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
      auto iv = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, d);
      storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(iv)}, dstTy));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(chkF32);
      mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
      mb.b.setInsertionPointToStart(f32B);
      auto f = mb.payToF32(v.pay, "f32");
      auto ivf = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, f);
      storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(ivf)}, dstTy));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    return emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(mb.payToI32(v.pay))}, dstTy);
  }
  return v;
}

} // namespace tsfg::unified::aot
