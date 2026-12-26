// SPDX-License-Identifier: MIT
// Pure-Value `@system` SoA Kernel Lowering and Dual-ISA (`x86-64-v2` + `AVX2` without FMA)
// Entry Point Emission with Proven LLVM `noalias` / `readonly` & Scoped Alias Metadata.
#include "aot-loop-simd.h"
#include "aot-module-ctx.h"

#include "llvm/ADT/SmallVector.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/Transforms/Utils/Cloning.h"

#include <cstring>
#include <map>

namespace tsfg::unified::aot {

namespace {

llvm::Type *scalarLlvmType(llvm::LLVMContext &ctx, llvm::StringRef ty, bool isWasm32) {
  if (ty == "f32") return llvm::Type::getFloatTy(ctx);
  if (ty == "f64" || ty == "number") return llvm::Type::getDoubleTy(ctx);
  if (ty == "i32" || ty == "u32") return llvm::Type::getInt32Ty(ctx);
  if (ty == "isize" || ty == "usize") {
    return isWasm32 ? llvm::Type::getInt32Ty(ctx) : llvm::Type::getInt64Ty(ctx);
  }
  if (ty == "i64" || ty == "u64") {
    return llvm::Type::getInt64Ty(ctx);
  }
  if (ty == "i16" || ty == "u16") return llvm::Type::getInt16Ty(ctx);
  if (ty == "i8" || ty == "u8" || ty == "bool" || ty == "boolean") {
    return llvm::Type::getInt8Ty(ctx);
  }
  return nullptr;
}

unsigned scalarAlignBytes(llvm::StringRef ty, bool isWasm32) {
  if (ty == "f64" || ty == "number" || ty == "i64" || ty == "u64") {
    return 8;
  }
  if (ty == "isize" || ty == "usize") {
    return isWasm32 ? 4 : 8;
  }
  if (ty == "f32" || ty == "i32" || ty == "u32") return 4;
  if (ty == "i16" || ty == "u16") return 2;
  return 1;
}

bool isUnsignedScalarType(llvm::StringRef ty) {
  return ty == "u8" || ty == "u16" || ty == "u32" || ty == "u64" ||
         ty == "usize" || ty == "bool" || ty == "boolean";
}

bool isFloatTypeName(llvm::StringRef ty) {
  return ty == "f32" || ty == "f64" || ty == "number";
}

void stampStrictIsaAttrs(llvm::Function &f, const char *cpu, const char *features, bool optNone,
                         bool isFastMath = false, bool enableFmaFeature = false) {
  f.addFnAttr("target-cpu", cpu);
  std::string featStr(features ? features : "");
  if (isFastMath && enableFmaFeature) {
    std::string cleaned;
    llvm::SmallVector<llvm::StringRef, 16> parts;
    llvm::StringRef(featStr).split(parts, ',', -1, false);
    for (auto p : parts) {
      if (p == "-fma") continue;
      if (!cleaned.empty()) cleaned += ",";
      cleaned += p.str();
    }
    if (!cleaned.empty()) cleaned += ",";
    cleaned += "+fma";
    featStr = std::move(cleaned);
  }
  f.addFnAttr("target-features", featStr);
  f.addFnAttr("no-trapping-math", "true");
  if (isFastMath) {
    f.addFnAttr("fp-contract", "fast");
    f.addFnAttr("tsfg-fast-math", "true");
  } else {
    f.addFnAttr("fp-contract", "off");
  }
  if (optNone) {
    f.addFnAttr(llvm::Attribute::OptimizeNone);
    f.addFnAttr(llvm::Attribute::NoInline);
  }
}

struct SoaColBinding {
  llvm::Argument *arg = nullptr;
  llvm::Type *elemTy = nullptr;
  unsigned align = 4;
  std::string scalarType;
  bool isWrite = false;
  llvm::MDNode *scopeList = nullptr;
  llvm::MDNode *noAliasList = nullptr;
};

struct EcsSoaLowerCtx {
  llvm::LLVMContext &ctx;
  llvm::IRBuilder<> &ir;
  llvm::Function *fn = nullptr;
  llvm::BasicBlock *trapExit = nullptr;
  llvm::Value *curRowIdx = nullptr;
  bool isWasm32 = false;
  bool canTrap = false;
  bool isFastMath = false;
  bool useLazyNanAccum = false;
  llvm::Value *curAnyNan = nullptr;
  llvm::PHINode *trapAnyNanPhi = nullptr;

  std::map<std::string, size_t> iterVarToAccessIdx;
  std::map<std::pair<size_t, std::string>, size_t> fieldToColIdx;
  std::map<std::pair<size_t, int32_t>, size_t> fieldIdxToColIdx;
  std::vector<SoaColBinding> cols;
  std::map<std::string, std::pair<llvm::Value *, std::string>> scalarEnv;
  std::map<std::string, std::pair<llvm::AllocaInst *, std::string>> localVars;

  void attachAliasMd(llvm::Instruction *memInst, const SoaColBinding &col) {
    if (col.scopeList) memInst->setMetadata(llvm::LLVMContext::MD_alias_scope, col.scopeList);
    if (col.noAliasList) memInst->setMetadata(llvm::LLVMContext::MD_noalias, col.noAliasList);
  }

  llvm::Value *canonicalizeNan(llvm::Value *v) {
    if (isFastMath || !v || !v->getType()->isFloatingPointTy()) return v;
    llvm::Value *isNan = ir.CreateFCmpUNO(v, v);
    if (v->getType()->isFloatTy()) {
      llvm::Value *bits = ir.CreateBitCast(v, ir.getInt32Ty());
      llvm::Value *clean = ir.CreateSelect(isNan, ir.getInt32(0x7fc00000U), bits);
      return ir.CreateBitCast(clean, ir.getFloatTy());
    }
    if (v->getType()->isDoubleTy()) {
      llvm::Value *bits = ir.CreateBitCast(v, ir.getInt64Ty());
      llvm::Value *clean = ir.CreateSelect(isNan, ir.getInt64(0x7ff8000000000000ULL), bits);
      return ir.CreateBitCast(clean, ir.getDoubleTy());
    }
    return v;
  }

  llvm::Value *convertValue(llvm::Value *v, llvm::StringRef fromTy, llvm::StringRef toTy,
                            llvm::StringRef convKind = "") {
    if (!v || toTy.empty()) return v;
    llvm::Type *dstTy = scalarLlvmType(ctx, toTy, isWasm32);
    if (!dstTy) return nullptr;
    if (convKind == "reinterpret") {
      if (fromTy == "bool" || fromTy == "boolean" || toTy == "bool" || toTy == "boolean") {
        return nullptr;
      }
      if (v->getType()->getPrimitiveSizeInBits() != dstTy->getPrimitiveSizeInBits()) {
        return nullptr;
      }
      if (v->getType()->isFloatingPointTy()) v = canonicalizeNan(v);
      if (v->getType() == dstTy) return v;
      return ir.CreateBitCast(v, dstTy);
    }
    if (fromTy == toTy && v->getType() == dstTy) return v;
    bool srcF = v->getType()->isFloatingPointTy();
    bool dstF = dstTy->isFloatingPointTy();
    bool isChecked = (convKind == "checked");
    if (!convKind.empty() && convKind != "checked" && convKind != "wrap" && convKind != "widen") {
      return nullptr;
    }
    if (srcF && dstF) {
      if (v->getType()->getPrimitiveSizeInBits() == dstTy->getPrimitiveSizeInBits()) return v;
      if (v->getType()->getPrimitiveSizeInBits() < dstTy->getPrimitiveSizeInBits()) {
        llvm::Value *ext = ir.CreateFPExt(v, dstTy);
        return useLazyNanAccum ? ext : canonicalizeNan(ext);
      }
      // Checked f64->f32 must trap on finite overflow to +/-Inf; bail out to standard lowering.
      if (isChecked) return nullptr;
      llvm::Value *tr = ir.CreateFPTrunc(v, dstTy);
      return useLazyNanAccum ? tr : canonicalizeNan(tr);
    }
    if (!srcF && dstF) {
      return isUnsignedScalarType(fromTy) ? ir.CreateUIToFP(v, dstTy) : ir.CreateSIToFP(v, dstTy);
    }
    if (srcF && !dstF) {
      // Float-to-int requires NaN/range trap or saturation checks; bail out to standard lowering.
      return nullptr;
    }
    unsigned srcBits = v->getType()->getIntegerBitWidth();
    unsigned dstBits = dstTy->getIntegerBitWidth();
    bool srcU = isUnsignedScalarType(fromTy);
    bool dstU = isUnsignedScalarType(toTy);
    if (isChecked) {
      // Only allow guaranteed-lossless integer widening when `checked`.
      if (srcBits < dstBits && (srcU == dstU || (srcU && !dstU))) {
        return srcU ? ir.CreateZExt(v, dstTy) : ir.CreateSExt(v, dstTy);
      }
      if (srcBits == dstBits && srcU == dstU) return v;
      return nullptr;
    }
    if (srcBits < dstBits) {
      return srcU ? ir.CreateZExt(v, dstTy) : ir.CreateSExt(v, dstTy);
    }
    if (srcBits > dstBits) {
      return ir.CreateTrunc(v, dstTy);
    }
    return v;
  }

  bool lookupColForProp(const HirExpr *e, size_t &colOut) const {
    if (!e || !e->receiver || e->receiver->kind != "local") return false;
    auto ait = iterVarToAccessIdx.find(e->receiver->name);
    if (ait == iterVarToAccessIdx.end()) return false;
    if (!e->name.empty()) {
      auto fit = fieldToColIdx.find({ait->second, e->name});
      if (fit != fieldToColIdx.end()) {
        colOut = fit->second;
        return true;
      }
    }
    auto iit = fieldIdxToColIdx.find({ait->second, e->fieldIndex});
    if (iit != fieldIdxToColIdx.end()) {
      colOut = iit->second;
      return true;
    }
    return false;
  }

  llvm::Value *rowGepIndex() {
    return isWasm32 ? curRowIdx : ir.CreateSExt(curRowIdx, ir.getInt64Ty());
  }

  llvm::Value *loadColumnAtRow(size_t colIdx) {
    const auto &col = cols[colIdx];
    llvm::Value *gep = ir.CreateInBoundsGEP(col.elemTy, col.arg, rowGepIndex());
    auto *ld = ir.CreateAlignedLoad(col.elemTy, gep, llvm::Align(col.align));
    attachAliasMd(ld, col);
    return ld;
  }

  bool storeColumnAtRow(size_t colIdx, llvm::Value *val, llvm::StringRef valTy) {
    const auto &col = cols[colIdx];
    if (!col.isWrite) return false;
    llvm::Value *casted = convertValue(val, valTy, col.scalarType);
    if (!casted || casted->getType() != col.elemTy) return false;
    if (casted->getType()->isFloatingPointTy() && !isFastMath) {
      if (useLazyNanAccum && curAnyNan) {
        llvm::Value *isNan = ir.CreateFCmpUNO(casted, casted);
        curAnyNan = ir.CreateOr(curAnyNan, ir.CreateZExt(isNan, ir.getInt32Ty()), "any.nan.or");
      } else {
        casted = canonicalizeNan(casted);
      }
    }
    llvm::Value *gep = ir.CreateInBoundsGEP(col.elemTy, col.arg, rowGepIndex());
    auto *st = ir.CreateAlignedStore(casted, gep, llvm::Align(col.align));
    attachAliasMd(st, col);
    return true;
  }

  bool lowerExpr(const HirExpr *e, llvm::Value *&valOut, std::string &tyOut) {
    if (!e) return false;
    tyOut = e->type;
    if (e->kind == "float_lit") {
      if (e->type == "f32") {
        uint32_t bits = parseFloat32Bits(*e);
        float fv = 0.0f;
        std::memcpy(&fv, &bits, sizeof(fv));
        valOut = llvm::ConstantFP::get(ir.getFloatTy(), fv);
        tyOut = "f32";
        return true;
      }
      uint64_t bits = parseFloat64Bits(*e);
      double dv = 0.0;
      std::memcpy(&dv, &bits, sizeof(dv));
      valOut = llvm::ConstantFP::get(ir.getDoubleTy(), dv);
      tyOut = "f64";
      return true;
    }
    if (e->kind == "int_lit") {
      std::string t = e->type.empty() ? "i32" : e->type;
      llvm::Type *lt = scalarLlvmType(ctx, t, isWasm32);
      if (!lt) return false;
      if (lt->isFloatingPointTy()) {
        double dv = static_cast<double>(parseInt64Val(e->intVal));
        valOut = (t == "f32") ? llvm::ConstantFP::get(ir.getFloatTy(), static_cast<float>(dv))
                              : llvm::ConstantFP::get(ir.getDoubleTy(), dv);
      } else {
        uint64_t u = isUnsignedScalarType(t) ? parseUint64Val(e->intVal)
                                             : static_cast<uint64_t>(parseInt64Val(e->intVal));
        valOut = llvm::ConstantInt::get(lt, u, !isUnsignedScalarType(t));
      }
      tyOut = t;
      return true;
    }
    if (e->kind == "bool_lit") {
      valOut = llvm::ConstantInt::get(ir.getInt8Ty(), e->boolVal ? 1 : 0);
      tyOut = "bool";
      return true;
    }
    if (e->kind == "local") {
      auto lit = localVars.find(e->name);
      if (lit != localVars.end()) {
        valOut = ir.CreateLoad(lit->second.first->getAllocatedType(), lit->second.first);
        tyOut = lit->second.second;
        return true;
      }
      auto sit = scalarEnv.find(e->name);
      if (sit != scalarEnv.end()) {
        valOut = sit->second.first;
        tyOut = sit->second.second;
        return true;
      }
      return false;
    }
    if (e->kind == "prop_get") {
      size_t colIdx = 0;
      if (!lookupColForProp(e, colIdx)) return false;
      valOut = loadColumnAtRow(colIdx);
      tyOut = cols[colIdx].scalarType;
      return true;
    }
    if (e->kind == "prop_set") {
      size_t colIdx = 0;
      if (!lookupColForProp(e, colIdx)) return false;
      llvm::Value *rv = nullptr;
      std::string rTy;
      if (!lowerExpr(e->right.get(), rv, rTy)) return false;
      llvm::Value *finalV = rv;
      std::string finalTy = cols[colIdx].scalarType;
      if (!e->op.empty() && e->op != "=") {
        llvm::Value *curV = loadColumnAtRow(colIdx);
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        if (!emitBinaryScalar(binOp, finalTy, curV, finalTy, rv, rTy, finalV)) return false;
      }
      if (!storeColumnAtRow(colIdx, finalV, finalTy)) return false;
      valOut = convertValue(finalV, finalTy, cols[colIdx].scalarType);
      tyOut = cols[colIdx].scalarType;
      return true;
    }
    if (e->kind == "assign" && e->left && e->left->kind == "local") {
      auto lit = localVars.find(e->left->name);
      if (lit == localVars.end()) return false;
      llvm::Value *rv = nullptr;
      std::string rTy;
      if (!lowerExpr(e->right.get(), rv, rTy)) return false;
      llvm::Value *finalV = rv;
      if (!e->op.empty() && e->op != "=") {
        llvm::Value *curV = ir.CreateLoad(lit->second.first->getAllocatedType(), lit->second.first);
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        if (!emitBinaryScalar(binOp, lit->second.second, curV, lit->second.second, rv, rTy, finalV)) {
          return false;
        }
      }
      llvm::Value *casted = convertValue(finalV, rTy, lit->second.second);
      if (!casted) return false;
      ir.CreateStore(casted, lit->second.first);
      valOut = casted;
      tyOut = lit->second.second;
      return true;
    }
    if (e->kind == "unary") {
      llvm::Value *lv = nullptr;
      std::string lTy;
      if (!lowerExpr(e->left.get(), lv, lTy)) return false;
      if (e->op == "+") { valOut = lv; tyOut = lTy; return true; }
      if (e->op == "-") {
        valOut = lv->getType()->isFloatingPointTy() ? ir.CreateFNeg(lv)
                                                    : ir.CreateNeg(lv);
        tyOut = lTy;
        return true;
      }
      if (e->op == "~" && lv->getType()->isIntegerTy()) {
        valOut = ir.CreateNot(lv);
        tyOut = lTy;
        return true;
      }
      if (e->op == "!") {
        llvm::Value *isZero = lv->getType()->isFloatingPointTy()
                                  ? ir.CreateFCmpUEQ(lv, llvm::ConstantFP::get(lv->getType(), 0.0))
                                  : ir.CreateICmpEQ(lv, llvm::ConstantInt::get(lv->getType(), 0));
        valOut = ir.CreateZExt(isZero, ir.getInt8Ty());
        tyOut = "bool";
        return true;
      }
      return false;
    }
    if (e->kind == "convert" || e->kind == "cast") {
      llvm::Value *lv = nullptr;
      std::string lTy;
      if (!lowerExpr(e->left.get(), lv, lTy)) return false;
      llvm::Value *cv = convertValue(lv, lTy, e->type, e->convKind);
      if (!cv) return false;
      valOut = cv;
      tyOut = e->type;
      return true;
    }
    if (e->kind == "binary") {
      llvm::Value *lv = nullptr;
      llvm::Value *rv = nullptr;
      std::string lTy, rTy;
      if (!lowerExpr(e->left.get(), lv, lTy) || !lowerExpr(e->right.get(), rv, rTy)) return false;
      bool isCmp = (e->op == "<" || e->op == "<=" || e->op == ">" || e->op == ">=" ||
                    e->op == "===" || e->op == "!==");
      std::string opTy = e->type;
      if (isCmp) {
        opTy = isFloatTypeName(lTy) || isFloatTypeName(rTy)
                   ? ((lTy == "f64" || rTy == "f64") ? "f64" : "f32")
                   : lTy;
      }
      if (!emitBinaryScalar(e->op, opTy, lv, lTy, rv, rTy, valOut)) return false;
      tyOut = isCmp ? "bool" : opTy;
      return true;
    }
    if (e->kind == "ternary" && e->cond && e->thenExpr && e->elseExpr) {
      llvm::Value *cv = nullptr;
      llvm::Value *tv = nullptr;
      llvm::Value *fv = nullptr;
      std::string cTy, tTy, fTy;
      if (!lowerExpr(e->cond.get(), cv, cTy) || !lowerExpr(e->thenExpr.get(), tv, tTy) ||
          !lowerExpr(e->elseExpr.get(), fv, fTy)) {
        return false;
      }
      llvm::Value *condI1 = nullptr;
      if (cv->getType()->isIntegerTy(1)) {
        condI1 = cv;
      } else if (cv->getType()->isFloatingPointTy()) {
        condI1 = ir.CreateFCmpONE(cv, llvm::ConstantFP::get(cv->getType(), 0.0));
      } else if (cv->getType()->isIntegerTy()) {
        condI1 = ir.CreateICmpNE(cv, llvm::ConstantInt::get(cv->getType(), 0));
      } else {
        return false;
      }
      std::string resTy = e->type.empty() ? tTy : e->type;
      llvm::Value *tc = convertValue(tv, tTy, resTy);
      llvm::Value *fc = convertValue(fv, fTy, resTy);
      if (!tc || !fc || tc->getType() != fc->getType()) return false;
      valOut = ir.CreateSelect(condI1, tc, fc);
      tyOut = resTy;
      return true;
    }
    return false;
  }

  bool emitBinaryScalar(llvm::StringRef op, llvm::StringRef opTy, llvm::Value *lv,
                        llvm::StringRef lTy, llvm::Value *rv, llvm::StringRef rTy,
                        llvm::Value *&out) {
    llvm::Value *l = convertValue(lv, lTy, opTy);
    llvm::Value *r = convertValue(rv, rTy, opTy);
    if (!l || !r || l->getType() != r->getType()) return false;
    if (l->getType()->isFloatingPointTy()) {
      if (op == "+") { out = ir.CreateFAdd(l, r); return true; }
      if (op == "-") { out = ir.CreateFSub(l, r); return true; }
      if (op == "*") { out = ir.CreateFMul(l, r); return true; }
      if (op == "/") { out = ir.CreateFDiv(l, r); return true; }
      if (op == "<") { out = ir.CreateZExt(ir.CreateFCmpOLT(l, r), ir.getInt8Ty()); return true; }
      if (op == "<=") { out = ir.CreateZExt(ir.CreateFCmpOLE(l, r), ir.getInt8Ty()); return true; }
      if (op == ">") { out = ir.CreateZExt(ir.CreateFCmpOGT(l, r), ir.getInt8Ty()); return true; }
      if (op == ">=") { out = ir.CreateZExt(ir.CreateFCmpOGE(l, r), ir.getInt8Ty()); return true; }
      if (op == "===") { out = ir.CreateZExt(ir.CreateFCmpOEQ(l, r), ir.getInt8Ty()); return true; }
      if (op == "!==") { out = ir.CreateZExt(ir.CreateFCmpUNE(l, r), ir.getInt8Ty()); return true; }
      return false;
    }
    bool isU = isUnsignedScalarType(opTy);
    if (op == "+") { out = ir.CreateAdd(l, r); return true; }
    if (op == "-") { out = ir.CreateSub(l, r); return true; }
    if (op == "*") { out = ir.CreateMul(l, r); return true; }
    if (op == "&") { out = ir.CreateAnd(l, r); return true; }
    if (op == "|") { out = ir.CreateOr(l, r); return true; }
    if (op == "^") { out = ir.CreateXor(l, r); return true; }
    if (op == "<<" || op == ">>" || op == ">>>") {
      unsigned bits = l->getType()->getIntegerBitWidth();
      llvm::Value *amt = ir.CreateAnd(r, llvm::ConstantInt::get(l->getType(), bits - 1));
      if (op == "<<") { out = ir.CreateShl(l, amt); return true; }
      if (op == ">>>" || isU) { out = ir.CreateLShr(l, amt); return true; }
      out = ir.CreateAShr(l, amt);
      return true;
    }
    if (op == "/" || op == "%") {
      canTrap = true;
      llvm::Value *zero = llvm::ConstantInt::get(l->getType(), 0);
      llvm::Value *isZero = ir.CreateICmpEQ(r, zero);
      llvm::Value *minVal = nullptr;
      llvm::Value *isOv = nullptr;
      if (!isU) {
        minVal = llvm::ConstantInt::get(
            l->getType(), llvm::APInt::getSignedMinValue(l->getType()->getIntegerBitWidth()));
        llvm::Value *neg1 = llvm::ConstantInt::getSigned(l->getType(), -1);
        isOv = ir.CreateAnd(ir.CreateICmpEQ(l, minVal), ir.CreateICmpEQ(r, neg1));
      }
      auto *okB = llvm::BasicBlock::Create(ctx, "div.ok", fn);
      if (trapAnyNanPhi && curAnyNan) {
        trapAnyNanPhi->addIncoming(curAnyNan, ir.GetInsertBlock());
      }
      ir.CreateCondBr(isZero, trapExit, okB);
      ir.SetInsertPoint(okB);
      if (op == "/") {
        if (!isU && isOv) {
          llvm::Value *safeR = ir.CreateSelect(isOv, llvm::ConstantInt::get(l->getType(), 1), r);
          out = ir.CreateSelect(isOv, minVal, ir.CreateSDiv(l, safeR));
        } else {
          out = isU ? ir.CreateUDiv(l, r) : ir.CreateSDiv(l, r);
        }
      } else if (!isU && isOv) {
        llvm::Value *safeR = ir.CreateSelect(isOv, llvm::ConstantInt::get(l->getType(), 1), r);
        out = ir.CreateSelect(isOv, zero, ir.CreateSRem(l, safeR));
      } else {
        out = isU ? ir.CreateURem(l, r) : ir.CreateSRem(l, r);
      }
      return true;
    }
    if (op == "<") { out = ir.CreateZExt(isU ? ir.CreateICmpULT(l, r) : ir.CreateICmpSLT(l, r), ir.getInt8Ty()); return true; }
    if (op == "<=") { out = ir.CreateZExt(isU ? ir.CreateICmpULE(l, r) : ir.CreateICmpSLE(l, r), ir.getInt8Ty()); return true; }
    if (op == ">") { out = ir.CreateZExt(isU ? ir.CreateICmpUGT(l, r) : ir.CreateICmpSGT(l, r), ir.getInt8Ty()); return true; }
    if (op == ">=") { out = ir.CreateZExt(isU ? ir.CreateICmpUGE(l, r) : ir.CreateICmpSGE(l, r), ir.getInt8Ty()); return true; }
    if (op == "===") { out = ir.CreateZExt(ir.CreateICmpEQ(l, r), ir.getInt8Ty()); return true; }
    if (op == "!==") { out = ir.CreateZExt(ir.CreateICmpNE(l, r), ir.getInt8Ty()); return true; }
    return false;
  }

  bool lowerStmts(const std::vector<HirStmt> &stmts) {
    for (const auto &s : stmts) {
      if (s.kind == "block") {
        if (!lowerStmts(s.body)) return false;
      } else if (s.kind == "expr") {
        llvm::Value *v = nullptr;
        std::string t;
        if (!lowerExpr(s.expr.get(), v, t)) return false;
      } else if (s.kind == "var") {
        llvm::Type *lt = scalarLlvmType(ctx, s.type, isWasm32);
        if (!lt) return false;
        llvm::IRBuilder<> entryB(&fn->getEntryBlock(), fn->getEntryBlock().begin());
        auto *slot = entryB.CreateAlloca(lt, nullptr, s.name);
        llvm::Value *initV = llvm::Constant::getNullValue(lt);
        if (s.expr) {
          std::string initTy;
          if (!lowerExpr(s.expr.get(), initV, initTy)) return false;
          initV = convertValue(initV, initTy, s.type);
          if (!initV) return false;
        }
        ir.CreateStore(initV, slot);
        localVars[s.name] = {slot, s.type};
      } else {
        return false;
      }
    }
    return true;
  }
};

} // namespace

bool emitDualIsaEcsSoaKernels(const HirProgram &prog, const AotEmitOptions &opts,
                              llvm::Module &llvmMod,
                              std::vector<EcsSoaKernelMeta> &outKernels,
                              std::string &errorOut) {
  (void)errorOut;
  llvm::LLVMContext &ctx = llvmMod.getContext();
  llvm::MDBuilder mdb(ctx);
  const bool isWasm32 = isWasm32Triple(opts.targetTriple);
  const bool isAArch64 = isAArch64Triple(opts.targetTriple);
  const bool singleIsa = isWasm32 || isAArch64;

  for (const auto &fn : prog.functions) {
    if (fn.kind != "ecs_system" || !fn.ecsSystem.has_value() || fn.isInterpreted()) continue;
    const auto &es = *fn.ecsSystem;
    if (es.accesses.empty()) continue;

    const std::vector<HirStmt> *bodyStmts = &fn.body;
    while (bodyStmts->size() == 1 && (*bodyStmts)[0].kind == "block") {
      bodyStmts = &(*bodyStmts)[0].body;
    }
    if (bodyStmts->size() != 1 || (*bodyStmts)[0].kind != "ecs_for_query") continue;
    const HirStmt *queryLoop = &(*bodyStmts)[0];
    if (queryLoop->iterVars.size() != es.accesses.size()) continue;

    std::vector<EcsSoaColumnSpec> colSpecs;
    std::vector<llvm::Type *> paramTys;
    bool allValid = true;
    for (size_t ai = 0; ai < es.accesses.size(); ++ai) {
      const auto &acc = es.accesses[ai];
      const HirTypeDecl *td = !acc.componentId.empty() ? prog.findType(acc.componentId) : nullptr;
      if (!td) td = prog.findType(acc.component);
      if (!td || td->fields.empty()) {
        allValid = false;
        break;
      }
      for (const auto &f : td->fields) {
        if (!scalarLlvmType(ctx, f.type, isWasm32)) {
          allValid = false;
          break;
        }
        colSpecs.push_back({
            static_cast<int32_t>(ai), f.index, td->name, f.name, f.type, acc.access == "write",
        });
        paramTys.push_back(llvm::PointerType::getUnqual(ctx));
      }
      if (!allValid) break;
    }
    if (!allValid || colSpecs.empty()) continue;

    const size_t countParamIdx = paramTys.size();
    paramTys.push_back(llvm::Type::getInt32Ty(ctx));
    std::vector<std::string> scalarParamTypes;
    for (const auto &sp : es.scalarParams) {
      llvm::Type *st = scalarLlvmType(ctx, sp.type, isWasm32);
      if (!st) {
        allValid = false;
        break;
      }
      paramTys.push_back(st);
      scalarParamTypes.push_back(sp.type);
    }
    if (!allValid) continue;

    std::string baseSym = opts.staticModulePrefix.empty()
                              ? ("tsfg_sys_" + sanitizeSym(fn.name))
                              : (opts.staticModulePrefix + "sys_" + sanitizeSym(fn.name));
    std::string primarySym =
        isWasm32 ? baseSym : (isAArch64 ? (baseSym + "_neon") : (baseSym + "_v2"));
    std::string symAvx2 = singleIsa ? "" : (baseSym + "_avx2");
    if (llvmMod.getFunction(primarySym) || (!symAvx2.empty() && llvmMod.getFunction(symAvx2))) continue;

    auto *fnTy = llvm::FunctionType::get(llvm::Type::getInt32Ty(ctx), paramTys, false);
    auto *primaryFn = llvm::Function::Create(fnTy, llvm::GlobalValue::ExternalLinkage, primarySym, llvmMod);

    llvm::MDNode *domain = mdb.createAnonymousAliasScopeDomain(baseSym + ".soa");
    std::vector<llvm::Metadata *> allScopes;
    allScopes.reserve(colSpecs.size());
    for (size_t ci = 0; ci < colSpecs.size(); ++ci) {
      std::string colName = colSpecs[ci].componentName + "." + colSpecs[ci].fieldName;
      primaryFn->getArg(static_cast<unsigned>(ci))->setName("col_" + sanitizeSym(colName));
      primaryFn->addParamAttr(static_cast<unsigned>(ci), llvm::Attribute::NoAlias);
      // All DynamicColumn SoA `field_buffers` (and stack test buffers) are strictly >= 16-byte aligned.
      primaryFn->addParamAttr(static_cast<unsigned>(ci),
                              llvm::Attribute::getWithAlignment(ctx, llvm::Align(16)));
      if (!colSpecs[ci].isWrite) {
        primaryFn->addParamAttr(static_cast<unsigned>(ci), llvm::Attribute::ReadOnly);
      }
      allScopes.push_back(mdb.createAnonymousAliasScope(domain, colName));
    }
    primaryFn->getArg(static_cast<unsigned>(countParamIdx))->setName("count");
    for (size_t si = 0; si < es.scalarParams.size(); ++si) {
      primaryFn->getArg(static_cast<unsigned>(countParamIdx + 1 + si))->setName(es.scalarParams[si].name);
    }

    auto *entryBB = llvm::BasicBlock::Create(ctx, "entry", primaryFn);
    auto *prehdrBB = llvm::BasicBlock::Create(ctx, "loop.ph", primaryFn);
    auto *bodyBB = llvm::BasicBlock::Create(ctx, "loop.body", primaryFn);
    auto *exitBB = llvm::BasicBlock::Create(ctx, "exit", primaryFn);
    auto *trapBB = llvm::BasicBlock::Create(ctx, "trap.exit", primaryFn);

    const bool fnFastMath = fn.isFastMath();
    bool hasWrittenFpCol = false;
    for (const auto &cs : colSpecs) {
      if (cs.isWrite && isFloatTypeName(cs.scalarType)) { hasWrittenFpCol = true; break; }
    }

    (void)hasWrittenFpCol;
    const bool useLazyNan = false;
    llvm::IRBuilder<> ir(entryBB);
    llvm::Value *countArg = primaryFn->getArg(static_cast<unsigned>(countParamIdx));
    ir.CreateCondBr(ir.CreateICmpSGT(countArg, ir.getInt32(0)), prehdrBB, exitBB);

    ir.SetInsertPoint(prehdrBB);
    ir.CreateBr(bodyBB);

    llvm::PHINode *trapNanPhi = nullptr;
    if (useLazyNan) {
      ir.SetInsertPoint(trapBB);
      trapNanPhi = ir.CreatePHI(ir.getInt32Ty(), 4, "trap.any.nan");
    }

    ir.SetInsertPoint(bodyBB);
    auto *rowPhi = ir.CreatePHI(ir.getInt32Ty(), 2, "row");
    rowPhi->addIncoming(ir.getInt32(0), prehdrBB);
    llvm::PHINode *anyNanPhi = nullptr;
    if (useLazyNan) {
      anyNanPhi = ir.CreatePHI(ir.getInt32Ty(), 2, "any.nan");
      anyNanPhi->addIncoming(ir.getInt32(0), prehdrBB);
    }

    llvm::FastMathFlags ecsFmf;
    if (fnFastMath) {
      ecsFmf.setAllowContract(true);
      ecsFmf.setAllowReassoc(true);
      ecsFmf.setNoNaNs(true);
      ecsFmf.setNoSignedZeros(true);
      ir.setFastMathFlags(ecsFmf);
    }
    EcsSoaLowerCtx lctx{ctx, ir, primaryFn, trapBB, rowPhi, isWasm32, false, fnFastMath, useLazyNan, anyNanPhi, trapNanPhi, {}, {}, {}, {}, {}, {}};
    for (size_t ai = 0; ai < queryLoop->iterVars.size(); ++ai) {
      lctx.iterVarToAccessIdx[queryLoop->iterVars[ai]] = ai;
    }
    lctx.cols.resize(colSpecs.size());
    for (size_t ci = 0; ci < colSpecs.size(); ++ci) {
      auto &cb = lctx.cols[ci];
      cb.arg = primaryFn->getArg(static_cast<unsigned>(ci));
      cb.elemTy = scalarLlvmType(ctx, colSpecs[ci].scalarType, isWasm32);
      cb.align = scalarAlignBytes(colSpecs[ci].scalarType, isWasm32);
      cb.scalarType = colSpecs[ci].scalarType;
      cb.isWrite = colSpecs[ci].isWrite;
      cb.scopeList = llvm::MDNode::get(ctx, {allScopes[ci]});
      llvm::SmallVector<llvm::Metadata *, 16> others;
      for (size_t oj = 0; oj < colSpecs.size(); ++oj) {
        if (oj != ci) others.push_back(allScopes[oj]);
      }
      cb.noAliasList = others.empty() ? nullptr : llvm::MDNode::get(ctx, others);
      lctx.fieldToColIdx[{static_cast<size_t>(colSpecs[ci].accessIndex), colSpecs[ci].fieldName}] = ci;
      lctx.fieldIdxToColIdx[{static_cast<size_t>(colSpecs[ci].accessIndex), colSpecs[ci].fieldIndex}] = ci;
    }
    for (size_t si = 0; si < es.scalarParams.size(); ++si) {
      lctx.scalarEnv[es.scalarParams[si].name] = {
          primaryFn->getArg(static_cast<unsigned>(countParamIdx + 1 + si)),
          es.scalarParams[si].type,
      };
    }

    if (!lctx.lowerStmts(queryLoop->body)) {
      primaryFn->eraseFromParent();
      continue;
    }

    llvm::BasicBlock *latchB = ir.GetInsertBlock();
    llvm::Value *nextRow = ir.CreateAdd(rowPhi, ir.getInt32(1), "row.next", true, true);
    rowPhi->addIncoming(nextRow, latchB);
    if (anyNanPhi) {
      anyNanPhi->addIncoming(lctx.curAnyNan, latchB);
    }
    ir.CreateCondBr(ir.CreateICmpSLT(nextRow, countArg, "row.cont"), bodyBB, exitBB);

    ir.SetInsertPoint(exitBB);
    if (useLazyNan) {
      auto *sawNan = ir.CreatePHI(ir.getInt32Ty(), 2, "exit.any.nan");
      sawNan->addIncoming(ir.getInt32(0), entryBB);
      sawNan->addIncoming(lctx.curAnyNan, latchB);
      auto *fixChkB = llvm::BasicBlock::Create(ctx, "nan.cold.loop", primaryFn);
      auto *retDoneB = llvm::BasicBlock::Create(ctx, "exit.ret", primaryFn);
      ir.CreateCondBr(ir.CreateICmpNE(sawNan, ir.getInt32(0)), fixChkB, retDoneB, mdb.createBranchWeights(1, 2000));

      ir.SetInsertPoint(fixChkB);
      auto *fixRow = ir.CreatePHI(ir.getInt32Ty(), 2, "fix.row");
      fixRow->addIncoming(ir.getInt32(0), exitBB);
      llvm::Value *fixIdx = isWasm32 ? static_cast<llvm::Value *>(fixRow)
                                     : ir.CreateSExt(fixRow, ir.getInt64Ty());
      for (size_t ci = 0; ci < lctx.cols.size(); ++ci) {
        const auto &cb = lctx.cols[ci];
        if (!cb.isWrite || !cb.elemTy->isFloatingPointTy()) continue;
        llvm::Value *gep = ir.CreateInBoundsGEP(cb.elemTy, cb.arg, fixIdx);
        llvm::Value *cur = ir.CreateAlignedLoad(cb.elemTy, gep, llvm::Align(cb.align));
        llvm::Value *clean = lctx.canonicalizeNan(cur);
        ir.CreateAlignedStore(clean, gep, llvm::Align(cb.align));
      }
      llvm::Value *fixNext = ir.CreateAdd(fixRow, ir.getInt32(1), "fix.next", true, true);
      fixRow->addIncoming(fixNext, fixChkB);
      ir.CreateCondBr(ir.CreateICmpSLT(fixNext, countArg), fixChkB, retDoneB);

      ir.SetInsertPoint(retDoneB);
    }
    llvm::Value *safeCount = ir.CreateSelect(
        ir.CreateICmpSGT(countArg, ir.getInt32(0)), countArg, ir.getInt32(0));
    ir.CreateRet(safeCount);

    if (trapBB->hasNPredecessors(0)) {
      trapBB->eraseFromParent();
    } else {
      ir.SetInsertPoint(trapBB);
      if (useLazyNan && trapNanPhi) {
        auto *trapFixChkB = llvm::BasicBlock::Create(ctx, "nan.cold.trap.loop", primaryFn);
        auto *trapRetB = llvm::BasicBlock::Create(ctx, "trap.ret", primaryFn);
        ir.CreateCondBr(ir.CreateICmpNE(trapNanPhi, ir.getInt32(0)), trapFixChkB, trapRetB,
                        mdb.createBranchWeights(1, 2000));

        ir.SetInsertPoint(trapFixChkB);
        auto *tRow = ir.CreatePHI(ir.getInt32Ty(), 2, "tfix.row");
        tRow->addIncoming(ir.getInt32(0), trapBB);
        llvm::Value *tIdx = isWasm32 ? static_cast<llvm::Value *>(tRow)
                                     : ir.CreateSExt(tRow, ir.getInt64Ty());
        for (size_t ci = 0; ci < lctx.cols.size(); ++ci) {
          const auto &cb = lctx.cols[ci];
          if (!cb.isWrite || !cb.elemTy->isFloatingPointTy()) continue;
          llvm::Value *gep = ir.CreateInBoundsGEP(cb.elemTy, cb.arg, tIdx);
          llvm::Value *cur = ir.CreateAlignedLoad(cb.elemTy, gep, llvm::Align(cb.align));
          llvm::Value *clean = lctx.canonicalizeNan(cur);
          ir.CreateAlignedStore(clean, gep, llvm::Align(cb.align));
        }
        llvm::Value *tNext = ir.CreateAdd(tRow, ir.getInt32(1), "tfix.next", true, true);
        tRow->addIncoming(tNext, trapFixChkB);
        ir.CreateCondBr(ir.CreateICmpSLE(tNext, rowPhi), trapFixChkB, trapRetB);

        ir.SetInsertPoint(trapRetB);
      }
      ir.CreateRet(ir.CreateSub(ir.getInt32(-1), rowPhi));
    }

    const bool isO0 = (opts.optLevel == 0);
    if (isWasm32) {
      // Single-ISA +simd128,-relaxed-simd kernel on wasm32 — no x86 _v2/_avx2 CPUID dispatch!
      std::string wasmFeatures(kIsaFeaturesWasm32);
      if (opts.wasmAtomics) wasmFeatures += ",+atomics";
      stampStrictIsaAttrs(*primaryFn, kIsaCpuWasm32, wasmFeatures.c_str(), isO0, fnFastMath, false);
      EcsSoaKernelMeta meta;
      meta.systemName = fn.name;
      meta.functionId = fn.id;
      meta.baseSym = baseSym;
      meta.symWasmSimd128 = primarySym;
      meta.columns = std::move(colSpecs);
      meta.scalarParamTypes = std::move(scalarParamTypes);
      meta.canTrap = lctx.canTrap;
      outKernels.push_back(std::move(meta));
    } else if (isAArch64) {
      // Single-ISA 128-bit NEON (+neon, strict no-FMA unless @fast_math) kernel on aarch64!
      stampStrictIsaAttrs(*primaryFn, kIsaCpuAArch64, kIsaFeaturesAArch64, isO0, fnFastMath, false);
      EcsSoaKernelMeta meta;
      meta.systemName = fn.name;
      meta.functionId = fn.id;
      meta.baseSym = baseSym;
      meta.symNeon = primarySym;
      meta.columns = std::move(colSpecs);
      meta.scalarParamTypes = std::move(scalarParamTypes);
      meta.canTrap = lctx.canTrap;
      outKernels.push_back(std::move(meta));
    } else {
      llvm::ValueToValueMapTy vmap;
      auto *avx2Fn = llvm::Function::Create(fnTy, llvm::GlobalValue::ExternalLinkage, symAvx2, llvmMod);
      for (auto argIt = primaryFn->arg_begin(), dstIt = avx2Fn->arg_begin();
           argIt != primaryFn->arg_end(); ++argIt, ++dstIt) {
        dstIt->setName(argIt->getName());
        vmap[&*argIt] = &*dstIt;
      }
      llvm::SmallVector<llvm::ReturnInst *, 4> clonedRets;
      llvm::CloneFunctionInto(avx2Fn, primaryFn, vmap, llvm::CloneFunctionChangeType::LocalChangesOnly, clonedRets);

      stampStrictIsaAttrs(*primaryFn, kIsaCpuBaseline, kIsaFeaturesV2, isO0, fnFastMath, false);
      stampStrictIsaAttrs(*avx2Fn, kIsaCpuAvx2, kIsaFeaturesAvx2, isO0, fnFastMath, true);

      EcsSoaKernelMeta meta;
      meta.systemName = fn.name;
      meta.functionId = fn.id;
      meta.baseSym = baseSym;
      meta.symV2 = primarySym;
      meta.symAvx2 = symAvx2;
      meta.columns = std::move(colSpecs);
      meta.scalarParamTypes = std::move(scalarParamTypes);
      meta.canTrap = lctx.canTrap;
      outKernels.push_back(std::move(meta));
    }
  }
  return true;
}

} // namespace tsfg::unified::aot
