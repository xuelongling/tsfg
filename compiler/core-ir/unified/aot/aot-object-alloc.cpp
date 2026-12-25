// SPDX-License-Identifier: MIT
// Unified AOT Object/Value-Box Allocation (`object_lit`, `new`) & Mixed-Tier VM/AOT Split
// (`isFunctionVmTier`, Caller-Tier Monomorphization, and thin cross-tier AOT call stubs).
#include "aot-module-ctx.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Local.h"
#include <algorithm>

namespace tsfg::unified {

namespace {

std::string normalizeModulePathSlashes(llvm::StringRef p) {
  std::string out = p.str();
  std::replace(out.begin(), out.end(), '\\', '/');
  return out;
}

std::string normalizeRelPkgPath(llvm::StringRef p) {
  std::string out = normalizeModulePathSlashes(p);
  llvm::StringRef ref(out);
  while (ref.consume_front("./") || ref.consume_front("/")) {}
  return ref.str();
}

bool matchesConcreteVmFnEntry(llvm::StringRef entry, llvm::StringRef pkgTag,
                              llvm::StringRef normRelPath, llvm::StringRef fnName) {
  if (!entry.starts_with(pkgTag)) return false;
  llvm::StringRef rest = entry.drop_front(pkgTag.size());
  size_t lastColon = rest.rfind(':');
  if (lastColon != llvm::StringRef::npos) {
    llvm::StringRef entryRel = rest.slice(0, lastColon);
    llvm::StringRef entryFn = rest.drop_front(lastColon + 1);
    return entryFn == fnName && normalizeRelPkgPath(entryRel) == normRelPath;
  }
  return rest == fnName;
}

bool isFunctionVmTierDepth(const HirProgram &prog, uint32_t idx,
                           const std::vector<std::string> &vmTierPackagePrefixes,
                           const std::set<std::string> &vmTierConcreteFns,
                           int recursionDepth) {
  if (idx >= prog.functions.size() || recursionDepth > 32) return false;
  const auto &hf = prog.functions[idx];
  if (hf.kind == "gpu_kernel") return false;

  // 1. Explicit `@interpreted` decorator (propagated onto monomorphized generics by frontend).
  if (hf.isInterpreted()) return true;

  // 2. Nested closure / inner function enclosed by an `@interpreted` parent stays in VM tier.
  if (!hf.parentFnId.empty()) {
    std::string cur = hf.parentFnId;
    for (int hop = 0; hop < 32 && !cur.empty(); ++hop) {
      auto pit = prog.fnIndexById.find(cur);
      if (pit == prog.fnIndexById.end()) break;
      const auto &pf = prog.functions[pit->second];
      if (pf.isInterpreted()) return true;
      cur = pf.parentFnId;
    }
  }

  // 3. Concrete non-generic functions belonging to an imported `"vm"` `.tpkg` package.
  //    Non-`@interpreted` generic templates imported from a `"vm"` package follow
  //    Caller-Tier Monomorphization and compile into the caller's AOT tier!
  if (!vmTierPackagePrefixes.empty() && !hf.modulePath.empty()) {
    const std::string normPath = normalizeModulePathSlashes(hf.modulePath);
    for (const auto &rawPfx : vmTierPackagePrefixes) {
      if (rawPfx.empty()) continue;
      const std::string pfx = normalizeModulePathSlashes(rawPfx);
      if (normPath.rfind(pfx, 0) != 0) continue;
      if (pfx.back() != '/' && normPath.size() > pfx.size() && normPath[pfx.size()] != '/') {
        continue;
      }

      // Skip non-`@interpreted` monomorphized generic specializations (`__` suffix from
      // `monomorphize.go`) regardless of whether a concrete list is present!
      // (`@interpreted` generics and their closures already returned `true` in steps 1-2.)
      if (hf.kind != "module_init" && hf.kind != "closure") {
        const bool isMonoGeneric = (hf.name.find("__") != std::string::npos) ||
                                   (hf.ownerClass.find("__") != std::string::npos);
        if (isMonoGeneric) return false;
      }

      const std::string pkgTag = pfx + ":";
      const std::string normRelPath = normalizeRelPkgPath(llvm::StringRef(normPath).drop_front(pfx.size()));
      bool hasConcreteListForPkg = false;
      bool matchedConcrete = false;
      for (const auto &entry : vmTierConcreteFns) {
        if (entry.rfind(pkgTag, 0) == 0) {
          hasConcreteListForPkg = true;
          if (matchesConcreteVmFnEntry(entry, pkgTag, normRelPath, hf.name)) {
            matchedConcrete = true;
            break;
          }
        }
      }
      if (hasConcreteListForPkg) {
        if (hf.kind == "module_init" || matchedConcrete) return true;
        if (!hf.parentFnId.empty()) {
          auto pit = prog.fnIndexById.find(hf.parentFnId);
          if (pit != prog.fnIndexById.end() &&
              isFunctionVmTierDepth(prog, static_cast<uint32_t>(pit->second),
                                    vmTierPackagePrefixes, vmTierConcreteFns, recursionDepth + 1)) {
            return true;
          }
        }
        return false;
      }

      if (hf.kind == "closure" && !hf.parentFnId.empty()) {
        auto pit = prog.fnIndexById.find(hf.parentFnId);
        if (pit != prog.fnIndexById.end()) {
          return isFunctionVmTierDepth(prog, static_cast<uint32_t>(pit->second),
                                       vmTierPackagePrefixes, vmTierConcreteFns, recursionDepth + 1);
        }
      }
      return true;
    }
  }

  return false;
}

} // namespace

bool isFunctionVmTier(const HirProgram &prog, uint32_t idx,
                      const std::vector<std::string> &vmTierPackagePrefixes,
                      const std::set<std::string> &vmTierConcreteFns) {
  return isFunctionVmTierDepth(prog, idx, vmTierPackagePrefixes, vmTierConcreteFns, 0);
}

bool programHasVmTierFunctions(const HirProgram &prog,
                               const std::vector<std::string> &vmTierPackagePrefixes,
                               const std::set<std::string> &vmTierConcreteFns) {
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    if (isFunctionVmTier(prog, static_cast<uint32_t>(i), vmTierPackagePrefixes, vmTierConcreteFns)) {
      return true;
    }
  }
  return false;
}

namespace aot {

namespace {

constexpr uint64_t kValueBoxTypeIdFlag = (1ULL << 63);
constexpr uint64_t kCompact16TypeIdFlag = (1ULL << 62);
constexpr uint64_t kCompact8TypeIdFlag = (1ULL << 61);

bool isValueBoxTypeDecl(const HirTypeDecl *td, bool defaultValueBoxWhenMissing) {
  if (!td) return defaultValueBoxWhenMissing;
  return td->kind == "value" || td->kind == "struct_lit" || td->kind == "tuple";
}

} // namespace

void MlirModuleBuilder::emitVmTierCrossStub(uint32_t fnIdx) {
  if (fnIdx >= prog.functions.size()) return;
  const auto &hf = prog.functions[fnIdx];
  auto sit = fnSymById.find(hf.id);
  if (sit == fnSymById.end()) return;
  if (module->lookupSymbol(sit->second)) return;

  mlir::OpBuilder::InsertionGuard g(b);
  b.setInsertionPointToEnd(module->getBody());
  auto hotTy = b.getFunctionType({ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, {i32Ty});
  auto stubFn = mlir::func::FuncOp::create(b, loc, sit->second, hotTy);
  auto *entry = stubFn.addEntryBlock();
  b.setInsertionPointToStart(entry);

  auto callOp = TsfgCallHotOp::create(
      b, loc, mlir::TypeRange{i32Ty},
      mlir::ValueRange{entry->getArgument(0), entry->getArgument(1), entry->getArgument(2),
                       entry->getArgument(3), entry->getArgument(4)});
  callOp->setAttr("fn_id", b.getI32IntegerAttr(static_cast<int32_t>(fnIdx)));
  callOp->setAttr("target_sym", b.getStringAttr(sit->second));
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{callOp->getResult(0)});
}

BoxedVal FnLowerer::lowerObjectLitExpr(const HirExpr *e) {
  const auto *td = mb.prog.findType(e->type);
  const uint64_t rawTid = static_cast<uint64_t>(td ? td->numericTypeId : 1);
  const uint64_t taggedTid = isValueBoxTypeDecl(td, /*defaultValueBoxWhenMissing=*/true)
                                 ? (rawTid | kValueBoxTypeIdFlag)
                                 : rawTid;
  uint32_t nFields = static_cast<uint32_t>(std::max<size_t>(e->props.size(), 1));
  if (td) {
    nFields = std::max<uint32_t>(nFields, static_cast<uint32_t>(td->fields.size()));
    for (const auto &f : td->fields) {
      if (static_cast<uint32_t>(f.index + 1) > nFields) nFields = static_cast<uint32_t>(f.index + 1);
    }
  }
  const uint32_t nEdges = mb.isPureScalarZeroEdgesType(td) ? 0u : nFields;
  const bool useC8 = (td && mb.isCompact8Type(td->id)) &&
                     (1u + 2u * nFields <= 15u) && (nEdges <= 15u) && (rawTid >= 1ULL && rawTid <= 0xFFFFULL);
  const bool useC16 = !useC8 && (mb.allObjectsCompact16 || (td && mb.isCompact16Type(td->id))) &&
                      (1u + 2u * nFields <= 250u) && (nEdges <= 250u) && (rawTid <= 0x7FFFFFFFULL);
  const uint64_t effTid = useC8 ? (taggedTid | kCompact8TypeIdFlag)
                                : (useC16 ? (taggedTid | kCompact16TypeIdFlag) : taggedTid);
  const char *allocSym = (useC8 || useC16) ? "__tsfg_rt_alloc_compact_obj" : "tsfg_rt_alloc_obj";
  LocalSlot objSlot;
  {
    auto p0 = mb.callRet(allocSym, mb.ptrTy,
                         {engArg, mb.cI64(static_cast<int64_t>(effTid)),
                          mb.cI32(1 + 2 * nFields), mb.cI32(nEdges)});
    objSlot = rootVal({mb.cI16(TAG_REF), mb.ptrToPay(p0)}, e->type);
  }
  auto storeObjField = [&](int32_t fIdx, llvm::StringRef fName, llvm::StringRef fTy, BoxedVal fv) {
    auto p = mb.payToPtr(loadSlot(objSlot).pay);
    emitOptimizedObjFieldSet(p, fIdx, e->type, fName, fTy, fv);
  };
  auto copyFieldsFromDecl = [&](const LocalSlot &srcSlot, const HirTypeDecl *srcTd) {
    if (!srcTd || !td) return;
    for (const auto &sf : srcTd->fields) {
      if (!sf.name.empty() && sf.name[0] == '#') continue;
      int32_t dstIdx = -1;
      for (const auto &df : td->fields) {
        if (df.name == sf.name) {
          dstIdx = df.index;
          break;
        }
      }
      if (dstIdx < 0) continue;
      BoxedVal fv;
      {
        auto spPtr = mb.payToPtr(loadSlot(srcSlot).pay);
        auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(1 + 2 * sf.index)});
        auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(1 + 2 * sf.index + 1)});
        auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
        auto isRef = mb.isGcPtrTag(tag);
        auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {spPtr, mb.cI32(sf.index)});
        auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
        fv = {tag, finalPay};
      }
      fv = emitObjCloneIfValue(fv, sf.type, nullptr);
      storeObjField(dstIdx, sf.name, sf.type, fv);
    }
  };
  for (size_t i = 0; i < e->props.size(); ++i) {
    if (e->props[i].spread) {
      BoxedVal srcV = lowerExpr(e->props[i].value.get());
      auto srcSlot = rootVal(srcV, e->props[i].value ? e->props[i].value->type : "");
      std::string rawSrcTy = e->props[i].value ? e->props[i].value->type : "";
      std::string nonNullSrcTy = stripNullish(rawSrcTy);
      auto arms = splitUnionArmsAot(nonNullSrcTy);
      std::vector<const HirTypeDecl *> srcDecls;
      for (auto arm : arms) {
        if (const auto *stdDecl = mb.prog.findType(arm)) srcDecls.push_back(stdDecl);
      }
      if (srcDecls.empty()) continue;
      bool checkNull = mayBeNullishAot(rawSrcTy);
      mlir::Block *skipB = nullptr;
      if (checkNull) {
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcV.tag, mb.cI16(TAG_UNDEF));
        auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcV.tag, mb.cI16(TAG_NULL));
        auto isNullish = mlir::arith::OrIOp::create(mb.b, loc(), isU, isN);
        auto *copyB = createBlock();
        skipB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isNullish, skipB, copyB);
        mb.b.setInsertionPointToStart(copyB);
      }
      if (srcDecls.size() == 1) {
        copyFieldsFromDecl(srcSlot, srcDecls[0]);
      } else {
        BoxedVal liveSrc = loadSlot(srcSlot);
        auto srcTid = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(liveSrc.pay)});
        auto *doneDispatchB = createBlock();
        for (size_t ai = 0; ai < srcDecls.size(); ++ai) {
          auto *armB = createBlock();
          auto *nextB = (ai + 1 < srcDecls.size()) ? createBlock() : armB;
          if (ai + 1 < srcDecls.size()) {
            auto m = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcTid,
                                                 mb.cI64(srcDecls[ai]->numericTypeId));
            mlir::cf::CondBranchOp::create(mb.b, loc(), m, armB, nextB);
          } else {
            mlir::cf::BranchOp::create(mb.b, loc(), armB);
          }
          mb.b.setInsertionPointToStart(armB);
          copyFieldsFromDecl(srcSlot, srcDecls[ai]);
          if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneDispatchB);
          if (ai + 1 < srcDecls.size()) mb.b.setInsertionPointToStart(nextB);
        }
        mb.b.setInsertionPointToStart(doneDispatchB);
      }
      if (checkNull) {
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), skipB);
        mb.b.setInsertionPointToStart(skipB);
      }
      continue;
    }
    int32_t fIdx = static_cast<int32_t>(i);
    std::string fieldTy;
    if (td) {
      for (const auto &f : td->fields) {
        if (f.name == e->props[i].key) {
          fIdx = f.index;
          fieldTy = f.type;
          break;
        }
      }
    }
    BoxedVal pv = lowerExpr(e->props[i].value.get());
    if (!fieldTy.empty()) pv = emitObjCloneIfValue(pv, fieldTy, e->props[i].value.get());
    storeObjField(fIdx, e->props[i].key, fieldTy, pv);
  }
  return loadSlot(objSlot);
}

BoxedVal FnLowerer::lowerNewExpr(const HirExpr *e) {
  const std::string typeName = e->ownerType.empty() ? e->type : e->ownerType;
  const auto *td = mb.prog.findType(typeName);
  const uint64_t rawTid = static_cast<uint64_t>(td ? td->numericTypeId : 1);
  const uint64_t taggedTid = isValueBoxTypeDecl(td, /*defaultValueBoxWhenMissing=*/false)
                                 ? (rawTid | kValueBoxTypeIdFlag)
                                 : rawTid;
  uint32_t nFields = td ? static_cast<uint32_t>(std::max<size_t>(td->fields.size(), 1)) : 1;
  if (td) {
    for (const auto &f : td->fields) {
      if (static_cast<uint32_t>(f.index + 1) > nFields) nFields = static_cast<uint32_t>(f.index + 1);
    }
  }
  const auto *cl = mb.findCompactClassLayout(typeName);
  const uint32_t nScalars = cl ? cl->numScalars : (1u + 2u * nFields);
  const uint32_t nEdges = cl ? cl->numEdges : (mb.isPureScalarZeroEdgesType(td) ? 0u : nFields);
  std::string ctorId = e->target.empty() && td ? td->constructorId : e->target;
  auto fit = mb.fnIdxById.find(ctorId);

  struct EvalArg { bool rooted; LocalSlot slot; BoxedVal val; };
  std::vector<EvalArg> evals;
  if (fit != mb.fnIdxById.end()) {
    evals.reserve(e->args.size());
    for (const auto &a : e->args) {
      std::string aTy = a ? a->type : "";
      BoxedVal av = lowerExpr(a.get());
      if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      const bool isNullLit = a && (a->kind == "null" || a->kind == "undef");
      if (!isNullLit && mayHoldGcPtrTypeAot(aTy)) {
        evals.push_back({true, rootVal(av, aTy), {}});
      } else {
        evals.push_back({false, {}, av});
      }
    }
  }

  const bool useC8 = mb.isCompact8Type(typeName) &&
                     (nScalars <= 15u) && (nEdges <= 15u) && (rawTid >= 1ULL && rawTid <= 0xFFFFULL);
  const bool useC16 = !useC8 && mb.isCompact16Type(typeName) &&
                      (nScalars <= 250u) && (nEdges <= 250u) && (rawTid <= 0x7FFFFFFFULL);
  const uint64_t effTid = useC8 ? (taggedTid | kCompact8TypeIdFlag)
                                : (useC16 ? (taggedTid | kCompact16TypeIdFlag) : taggedTid);
  const char *allocSym = (useC8 || useC16) ? "__tsfg_rt_alloc_compact_obj" : "tsfg_rt_alloc_obj";
  auto p = mb.callRet(allocSym, mb.ptrTy,
                      {engArg, mb.cI64(static_cast<int64_t>(effTid)),
                       mb.cI32(nScalars), mb.cI32(nEdges)});
  BoxedVal obj{mb.cI16(TAG_REF), mb.ptrToPay(p)};
  if (fit == mb.fnIdxById.end()) {
    return obj;
  }
  const bool ctorNoGc = !mb.opts.useHotCalls && mb.shouldEmitFn(fit->second) &&
                        !mb.hasPatchRedirectSlot(fit->second) && mb.isNoGcTriggerFn(fit->second);
  LocalSlot objSlot;
  if (!ctorNoGc) {
    objSlot = rootVal(obj, typeName);
  }
  std::vector<BoxedVal> cargs;
  cargs.reserve(1 + evals.size());
  cargs.push_back(ctorNoGc ? obj : loadSlot(objSlot));
  for (const auto &ea : evals) {
    cargs.push_back(ea.rooted ? loadSlot(ea.slot) : ea.val);
  }
  emitCallToFunction(fit->second, ctorId, nullptr, cargs, true);
  return ctorNoGc ? obj : loadSlot(objSlot);
}

// ============================================================================
// Wave 1 (R16): Lexical Region Arena & Interprocedural Factory Cloning Pass
// Uses FastAotHeader offsets +256 (region_cur_ptr), +264 (region_end_ptr),
// +272 (region_mark_ptr). Never touches +232/+240/+248 (Block-0 globals).
// ============================================================================
namespace {

constexpr uint64_t kRegionC8TagBit = (1ULL << 61);
constexpr uint64_t kRegionFlagsOldBlackRemSingle = 0x01ULL | 0x04ULL | 0x08ULL | 0x10ULL;

struct RegionAllocSpec {
  llvm::CallInst *ci = nullptr;
  uint64_t rawTid = 0;
  uint64_t sc = 0;
  uint64_t ec = 0;
  uint64_t totalBytes = 0;
  bool isC8 = false;
  uint64_t c8RegWord0 = 0;
  uint64_t c16RegWord1 = 0;
};

bool parseConstCompactAlloc(llvm::CallInst *ci, RegionAllocSpec &out) {
  if (!ci || !ci->getCalledFunction() ||
      ci->getCalledFunction()->getName() != "__tsfg_rt_alloc_compact_obj" ||
      ci->arg_size() != 4) {
    return false;
  }
  auto *tidC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
  auto *scC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
  auto *ecC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
  if (!tidC || !scC || !ecC) return false;
  const uint64_t rawTid = tidC->getZExtValue();
  const uint64_t scV = scC->getZExtValue();
  const uint64_t ecV = ecC->getZExtValue();
  if (scV > 250ULL || ecV > 250ULL) return false;
  const uint64_t kw = std::max<uint64_t>(1ULL, scV + ecV);
  if (kw > 16ULL) return false;

  const uint64_t cleanTidFull = rawTid & ~(0xE000000000000000ULL);
  const bool isC8 = ((rawTid & kRegionC8TagBit) != 0ULL) && scV <= 15ULL && ecV <= 15ULL &&
                    cleanTidFull >= 1ULL && cleanTidFull <= 0xFFFFULL;
  const uint64_t vboxFlag = (static_cast<int64_t>(rawTid) < 0) ? 0x20ULL : 0x00ULL;
  const uint64_t regFlags = kRegionFlagsOldBlackRemSingle | vboxFlag;
  const uint64_t hdrBytes = isC8 ? 8ULL : 16ULL;

  out.ci = ci;
  out.rawTid = rawTid;
  out.sc = scV;
  out.ec = ecV;
  out.totalBytes = hdrBytes + (kw << 3);
  out.isC8 = isC8;
  if (isC8) {
    const uint64_t c8Shape = ((ecV & 0x0FULL) << 4) | (scV & 0x0FULL);
    out.c8RegWord0 = (cleanTidFull & 0xFFFFULL) | (regFlags << 16) | (c8Shape << 24) |
                     (0xC0000000ULL << 32);
  } else {
    const uint64_t cleanTid32 = rawTid & 0xFFFFFFFFULL;
    out.c16RegWord1 = cleanTid32 | ((scV & 0xFFULL) << 32) | ((ecV & 0xFFULL) << 40) |
                      (regFlags << 48);
  }
  return true;
}

bool isReadOnlyObjAccessor(llvm::StringRef name) {
  return name == "__tsfg_rt_obj_get_scalar_compact8" ||
         name == "__tsfg_rt_obj_get_scalar_compact16" ||
         name == "__tsfg_rt_obj_get_scalar_direct" ||
         name == "__tsfg_rt_obj_get_scalar_gc112" ||
         name == "__tsfg_rt_obj_get_ref_compact8" ||
         name == "__tsfg_rt_obj_get_ref_compact16" ||
         name == "__tsfg_rt_obj_get_ref_direct" ||
         name == "__tsfg_rt_obj_get_ref_gc112" ||
         name == "tsfg_rt_obj_get_scalar" ||
         name == "tsfg_rt_obj_get_ref" ||
         name == "tsfg_rt_obj_type_id";
}

bool isObjScalarSetter(llvm::StringRef name) {
  return name == "__tsfg_rt_obj_set_scalar_compact8" ||
         name == "__tsfg_rt_obj_set_scalar_compact16" ||
         name == "__tsfg_rt_obj_set_scalar_direct" ||
         name == "__tsfg_rt_obj_set_scalar_gc112" ||
         name == "tsfg_rt_obj_set_scalar";
}

bool isObjRefSetter(llvm::StringRef name, unsigned &parentArgIdx, unsigned &childArgIdx) {
  if (name == "__tsfg_rt_obj_set_ref_compact8" ||
      name == "__tsfg_rt_obj_set_ref_compact16" ||
      name == "__tsfg_rt_obj_set_ref_direct") {
    parentArgIdx = 1;
    childArgIdx = 4;
    return true;
  }
  if (name == "tsfg_rt_obj_set_ref" ||
      name == "__tsfg_rt_obj_set_ref_gc112") {
    parentArgIdx = 1;
    childArgIdx = 3;
    return true;
  }
  return false;
}

bool isArrayReceiverCall(llvm::StringRef name, unsigned argIdx, unsigned numArgs,
                         bool &isElemReadOut) {
  isElemReadOut = false;
  if (name.starts_with("__tsfg_w64_slow_")) {
    name = name.drop_front(sizeof("__tsfg_w64_slow_") - 1);
  }
  if (name == "tsfg_rt_array_len") return argIdx == 0;
  if (name == "tsfg_rt_array_get") {
    isElemReadOut = true;
    return argIdx == (numArgs == 4 ? 2u : 1u);
  }
  if (name == "tsfg_rt_array_pop") {
    isElemReadOut = true;
    return argIdx == (numArgs == 3 ? 2u : 1u);
  }
  if (name == "tsfg_rt_array_set" || name == "tsfg_rt_array_push" ||
      name == "tsfg_rt_array_resize") {
    return argIdx == 1;
  }
  if (name == "__tsfg_rt_packed_arr_get" || name == "__tsfg_rt_packed_arr_pop") {
    isElemReadOut = true;
    return argIdx == 1;
  }
  if (name == "__tsfg_rt_packed_arr_set" || name == "__tsfg_rt_packed_arr_push") {
    return argIdx == 1;
  }
  return false;
}

bool isArrayElemWrite(llvm::StringRef name, unsigned argIdx, unsigned numArgs,
                      unsigned &arrArgIdxOut) {
  if (name.starts_with("__tsfg_w64_slow_")) {
    name = name.drop_front(sizeof("__tsfg_w64_slow_") - 1);
  }
  arrArgIdxOut = 1;
  if (name == "__tsfg_rt_packed_arr_push" && numArgs == 5) return argIdx == 3 || argIdx == 4;
  if (name == "__tsfg_rt_packed_arr_set" && numArgs == 6) return argIdx == 4 || argIdx == 5;
  if (name == "tsfg_rt_array_push" && numArgs == 4) return argIdx == 2 || argIdx == 3;
  if (name == "tsfg_rt_array_set" && numArgs == 5) return argIdx == 3 || argIdx == 4;
  return false;
}

bool parseConstPackedArrayAlloc(llvm::CallInst *ci, uint32_t &elemKindOut) {
  if (!ci || !ci->getCalledFunction()) return false;
  llvm::StringRef cn = ci->getCalledFunction()->getName();
  if (cn == "tsfg_rt_alloc_array" && ci->arg_size() == 2) {
    auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
    if (!lenC || lenC->getZExtValue() != 0) return false;
    elemKindOut = 0u;
    return true;
  }
  if (cn != "tsfg_rt_alloc_packed_array" || ci->arg_size() != 3) {
    return false;
  }
  auto *kindC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
  auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
  if (!kindC || !lenC || lenC->getZExtValue() != 0) return false;
  const uint64_t k = kindC->getZExtValue();
  if (k < 1 || k > 12) return false;
  elemKindOut = static_cast<uint32_t>(k);
  return true;
}

bool isBenignShadowOrLifetime(llvm::StringRef name) {
  return name == "tsfg_rt_push_shadow_frame" || name == "tsfg_rt_pop_shadow_frame" ||
         name.starts_with("llvm.lifetime.");
}

bool isShadowFrameMemStore(llvm::StoreInst *pst, const llvm::DataLayout &DL) {
  llvm::APInt sfOff(64, 0);
  auto *sfAi = llvm::dyn_cast<llvm::AllocaInst>(
      pst->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, sfOff, true));
  if (!sfAi || !sfAi->isStaticAlloca() || sfOff.getSExtValue() != 16) return false;
  llvm::SmallVector<llvm::Value *, 8> swl{sfAi};
  llvm::SmallPtrSet<const llvm::Value *, 16> sseen{sfAi};
  while (!swl.empty()) {
    llvm::Value *sv = swl.pop_back_val();
    for (llvm::Use &su : sv->uses()) {
      auto *sui = llvm::dyn_cast<llvm::Instruction>(su.getUser());
      if (!sui) return false;
      if (llvm::isa<llvm::GetElementPtrInst>(sui) || llvm::isa<llvm::BitCastInst>(sui)) {
        if (sseen.insert(sui).second) swl.push_back(sui);
        continue;
      }
      if (auto *sst = llvm::dyn_cast<llvm::StoreInst>(sui)) {
        if (su.getOperandNo() == 1) continue;
        return false;
      }
      if (auto *scb = llvm::dyn_cast<llvm::CallBase>(sui); scb && scb->getCalledFunction()) {
        if (isBenignShadowOrLifetime(scb->getCalledFunction()->getName())) continue;
      }
      return false;
    }
  }
  return true;
}

// Checks whether a value (allocation or function parameter) can escape `F`.
// When `allowReturn` is true, direct `ret` of the value is permitted (for Region-Safe Factories).
// `safeParents`: optional set of values already known to live in the same/inner region.
// `nonEscapingCalleeArg`: predicate returning true if passing a value as arg `k` of callee `C`
// never lets the value escape `C` (unless returned by `C` when `calleeReturnsArg` reports it).
bool isRfFuelReturnPair(const llvm::Value *agg, unsigned depth = 0) {
  if (!agg || depth > 4) return false;
  if (auto *cb = llvm::dyn_cast<llvm::CallBase>(agg)) {
    if (!cb->getCalledFunction()) return false;
    llvm::StringRef n = cb->getCalledFunction()->getName();
    return n.ends_with(".rf") || n.ends_with(".nofuel") ||
           n.ends_with(".rf.reg") || n.ends_with(".nofuel.reg");
  }
  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(agg)) {
    if (pn->getNumIncomingValues() == 0) return false;
    bool anyRf = false;
    for (unsigned i = 0; i < pn->getNumIncomingValues(); ++i) {
      llvm::Value *inc = pn->getIncomingValue(i);
      if (llvm::isa<llvm::UndefValue>(inc) || llvm::isa<llvm::ConstantAggregateZero>(inc)) continue;
      if (!isRfFuelReturnPair(inc, depth + 1)) return false;
      anyRf = true;
    }
    return anyRf;
  }
  if (auto *si = llvm::dyn_cast<llvm::SelectInst>(agg)) {
    return isRfFuelReturnPair(si->getTrueValue(), depth + 1) &&
           isRfFuelReturnPair(si->getFalseValue(), depth + 1);
  }
  return false;
}

bool isGetRefAccessor(llvm::StringRef name) {
  return name == "__tsfg_rt_obj_get_ref_compact8" ||
         name == "__tsfg_rt_obj_get_ref_compact16" ||
         name == "__tsfg_rt_obj_get_ref_direct" ||
         name == "__tsfg_rt_obj_get_ref_gc112" ||
         name == "tsfg_rt_obj_get_ref";
}

bool isWriteOnlySretHelperName(llvm::StringRef name) {
  return name == "tsfg_rt_array_get" || name == "tsfg_rt_array_pop" ||
         name == "tsfg_rt_span_get" || name == "tsfg_rt_span_get_unchecked" ||
         name == "tsfg_rt_map_get" || name == "tsfg_rt_map_get_i32" ||
         name == "tsfg_rt_map_get_ref" || name == "tsfg_rt_take_exc" ||
         name == "tsfg_rt_global_get";
}

bool isReadOnlyTsfgValueBufArg(llvm::StringRef name, unsigned argSize, unsigned opNo) {
  return (name == "tsfg_rt_array_push" && argSize == 3 && opNo == 2) ||
         (name == "tsfg_rt_array_set" && argSize == 4 && opNo == 3) ||
         (name == "tsfg_rt_global_set" && argSize == 3 && opNo == 2) ||
         ((name == "tsfg_rt_map_set" || name == "tsfg_rt_map_has" ||
           name == "tsfg_rt_set_add" || name == "tsfg_rt_set_has") &&
          opNo >= 2);
}

const llvm::Value *resolveConstOffsetBase(const llvm::Value *p, const llvm::DataLayout &DL,
                                          int64_t &offOut, unsigned depth = 0) {
  llvm::APInt apOff(64, 0);
  const llvm::Value *base = p->stripAndAccumulateConstantOffsets(DL, apOff, true);
  int64_t curOff = apOff.getSExtValue();
  if (depth < 6) {
    if (const auto *pn = llvm::dyn_cast<llvm::PHINode>(base)) {
      const unsigned n = pn->getNumIncomingValues();
      if (n > 0) {
        int64_t commonOff = 0;
        const llvm::Value *commonBase =
            resolveConstOffsetBase(pn->getIncomingValue(0), DL, commonOff, depth + 1);
        if (commonBase && commonBase != pn) {
          bool allSame = true;
          for (unsigned i = 1; i < n; ++i) {
            int64_t armOff = 0;
            const llvm::Value *armBase =
                resolveConstOffsetBase(pn->getIncomingValue(i), DL, armOff, depth + 1);
            if (armBase != commonBase || armOff != commonOff) {
              allSame = false;
              break;
            }
          }
          if (allSame) {
            offOut = curOff + commonOff;
            return commonBase;
          }
        }
      }
    } else if (const auto *si = llvm::dyn_cast<llvm::SelectInst>(base)) {
      int64_t tOff = 0, fOff = 0;
      const llvm::Value *tBase = resolveConstOffsetBase(si->getTrueValue(), DL, tOff, depth + 1);
      const llvm::Value *fBase = resolveConstOffsetBase(si->getFalseValue(), DL, fOff, depth + 1);
      if (tBase && tBase != si && tBase == fBase && tOff == fOff) {
        offOut = curOff + tOff;
        return tBase;
      }
    }
  }
  offOut = curOff;
  return base;
}

llvm::Value *resolveConstOffsetBase(llvm::Value *p, const llvm::DataLayout &DL,
                                    int64_t &offOut, unsigned depth = 0) {
  return const_cast<llvm::Value *>(
      resolveConstOffsetBase(static_cast<const llvm::Value *>(p), DL, offOut, depth));
}

// Returns true when `pcb` operand `opNo` referencing `ai` cannot modify or alias
// `[slotOff, slotOff + slotSz)`.
bool isDisjointCallUseOfAllocaSlot(const llvm::CallBase *pcb, unsigned opNo,
                                  const llvm::AllocaInst *ai, int64_t slotOff, int64_t slotSz,
                                  const llvm::DataLayout &DL, bool allowZeroMemset = true) {
  if (!pcb || !pcb->getCalledFunction()) return false;
  llvm::StringRef pcn = pcb->getCalledFunction()->getName();
  if (isBenignShadowOrLifetime(pcn)) return true;
  if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(pcb)) {
    int64_t mOff = 0;
    if (resolveConstOffsetBase(msi->getRawDest(), DL, mOff) != ai) return false;
    auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength());
    if (!lenC) return false;
    const int64_t mSz = static_cast<int64_t>(lenC->getZExtValue());
    if (mOff + mSz <= slotOff || slotOff + slotSz <= mOff) return true;
    if (allowZeroMemset) {
      auto *valC = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
      return valC && valC->isZero();
    }
    return false;
  }
  if (auto *mti = llvm::dyn_cast<llvm::MemTransferInst>(pcb)) {
    auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(mti->getLength());
    if (!lenC) return false;
    const int64_t mSz = static_cast<int64_t>(lenC->getZExtValue());
    if (opNo == 1) return true; // read-only source
    if (opNo == 0) {
      int64_t mOff = 0;
      if (resolveConstOffsetBase(mti->getRawDest(), DL, mOff) != ai) return false;
      return mOff + mSz <= slotOff || slotOff + slotSz <= mOff;
    }
    return false;
  }
  if (opNo == 0 && pcb->getType()->isVoidTy() && isWriteOnlySretHelperName(pcn)) {
    int64_t pOff = 0;
    if (resolveConstOffsetBase(pcb->getArgOperand(0), DL, pOff) != ai) return false;
    return pOff + 16 <= slotOff || slotOff + slotSz <= pOff;
  }
  if (isReadOnlyTsfgValueBufArg(pcn, pcb->arg_size(), opNo)) {
    int64_t pOff = 0;
    if (resolveConstOffsetBase(pcb->getArgOperand(opNo), DL, pOff) != ai) {
      return false;
    }
    return pOff + 16 <= slotOff || slotOff + slotSz <= pOff;
  }
  return false;
}

bool isPairPayloadAlwaysZero(llvm::Value *rv, llvm::SmallPtrSetImpl<const llvm::Value *> &vis,
                             unsigned depth = 0) {
  if (!rv || depth > 8) return false;
  if (llvm::isa<llvm::ConstantAggregateZero>(rv) || llvm::isa<llvm::UndefValue>(rv)) return true;
  if (!vis.insert(rv).second) return true;
  if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(rv)) {
    if (cs->getType()->getNumElements() != 2) return false;
    auto *e1 = llvm::dyn_cast<llvm::ConstantInt>(cs->getAggregateElement(1u));
    return e1 && e1->isZero();
  }
  if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(rv)) {
    if (iv->getIndices().size() == 1 && iv->getIndices()[0] == 1u) {
      auto *e1 = llvm::dyn_cast<llvm::ConstantInt>(iv->getInsertedValueOperand());
      return e1 && e1->isZero();
    }
    if (iv->getIndices().size() == 1 && iv->getIndices()[0] == 0u) {
      return isPairPayloadAlwaysZero(iv->getAggregateOperand(), vis, depth + 1);
    }
    return false;
  }
  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(rv)) {
    if (pn->getNumIncomingValues() == 0) return false;
    for (unsigned i = 0; i < pn->getNumIncomingValues(); ++i) {
      if (!isPairPayloadAlwaysZero(pn->getIncomingValue(i), vis, depth + 1)) return false;
    }
    return true;
  }
  if (auto *si = llvm::dyn_cast<llvm::SelectInst>(rv)) {
    return isPairPayloadAlwaysZero(si->getTrueValue(), vis, depth + 1) &&
           isPairPayloadAlwaysZero(si->getFalseValue(), vis, depth + 1);
  }
  return false;
}

// Bounded flow-sensitive reachability inside `F`: returns true if `defSt` storing to
// `(ai, slotOff, slotSz)` can reach `useInst` without an intervening exact-covering overwrite.
bool canStoreReachLoad(llvm::StoreInst *defSt, llvm::Instruction *useInst,
                       const llvm::AllocaInst *ai, int64_t slotOff, int64_t slotSz,
                       const llvm::DataLayout &DL) {
  auto isCoveringKill = [&](llvm::Instruction &I) -> bool {
    if (&I == defSt) return true;
    if (auto *ks = llvm::dyn_cast<llvm::StoreInst>(&I)) {
      int64_t kOff = 0;
      if (resolveConstOffsetBase(ks->getPointerOperand(), DL, kOff) != ai) {
        return false;
      }
      const int64_t kSz = static_cast<int64_t>(DL.getTypeStoreSize(ks->getValueOperand()->getType()));
      return kOff == slotOff && kSz == slotSz;
    }
    if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I); msi && !msi->isVolatile()) {
      int64_t mOff = 0;
      if (resolveConstOffsetBase(msi->getRawDest(), DL, mOff) != ai) {
        return false;
      }
      auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength());
      if (!lenC) return false;
      const int64_t mSz = static_cast<int64_t>(lenC->getZExtValue());
      return mOff <= slotOff && slotOff + slotSz <= mOff + mSz;
    }
    if (auto *kci = llvm::dyn_cast<llvm::CallInst>(&I);
        kci && kci->getType()->isVoidTy() && kci->arg_size() >= 2 && kci->getCalledFunction() &&
        isWriteOnlySretHelperName(kci->getCalledFunction()->getName())) {
      int64_t kOff = 0;
      if (resolveConstOffsetBase(kci->getArgOperand(0), DL, kOff) != ai) {
        return false;
      }
      return kOff <= slotOff && slotOff + slotSz <= kOff + 16;
    }
    return false;
  };
  llvm::BasicBlock *startBB = defSt->getParent();
  llvm::BasicBlock *targetBB = useInst->getParent();
  for (llvm::Instruction *cur = defSt->getNextNode(); cur; cur = cur->getNextNode()) {
    if (cur == useInst) return true;
    if (isCoveringKill(*cur)) return false;
  }
  llvm::SmallVector<llvm::BasicBlock *, 32> q;
  llvm::SmallPtrSet<const llvm::BasicBlock *, 32> vis;
  for (llvm::BasicBlock *succ : llvm::successors(startBB)) {
    if (vis.insert(succ).second) q.push_back(succ);
  }
  unsigned steps = 0;
  while (!q.empty()) {
    if (++steps > 1024) return true;
    llvm::BasicBlock *bb = q.pop_back_val();
    bool killed = false;
    for (llvm::Instruction &I : *bb) {
      if (&I == useInst) return true;
      if (isCoveringKill(I)) { killed = true; break; }
    }
    if (killed) continue;
    for (llvm::BasicBlock *succ : llvm::successors(bb)) {
      if (vis.insert(succ).second) q.push_back(succ);
    }
  }
  (void)targetBB;
  return false;
}

llvm::Value *stripPtrAndIntCasts(llvm::Value *v) {
  while (v) {
    v = v->stripPointerCasts();
    if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(v)) { v = itp->getOperand(0); continue; }
    if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(v)) { v = pti->getOperand(0); continue; }
    break;
  }
  return v;
}

bool isReadOnlyNonEscapingParam(llvm::Function *G, unsigned argIdx, bool &mayReturnArg,
                                llvm::SmallPtrSetImpl<llvm::Function *> &visiting,
                                bool traceGetRefLoads = false);
void expandSafeParentsThroughLocalAllocas(
    llvm::Function &F,
    llvm::SmallPtrSetImpl<const llvm::Value *> &safeSet);
void expandSafeParentsWithPureInternalRefs(
    llvm::Function &F,
    llvm::SmallPtrSetImpl<const llvm::Value *> &safeSet,
    const std::function<void(llvm::Function *, llvm::SmallDenseSet<uint64_t, 8> &, bool &)>
        &collectMutatorExtOffs = nullptr,
    const llvm::Value *extraAllowedChild = nullptr);

bool valueEscapesFn(
    llvm::Value *root,
    llvm::Function &F,
    bool allowReturn,
    const llvm::SmallPtrSetImpl<const llvm::Value *> *safeParents,
    const std::function<bool(llvm::Function *, unsigned, bool &)> &calleeArgSafe,
    llvm::SmallVectorImpl<llvm::Value *> *escapeOutValues = nullptr,
    bool traceGetRefLoads = false,
    unsigned ctxDepth = 0) {
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::SmallVector<llvm::Value *, 32> wl{root};
  llvm::SmallPtrSet<const llvm::Value *, 32> seen{root};
  llvm::SmallPtrSet<const llvm::AllocaInst *, 8> safeAllocas;
  llvm::SmallPtrSet<const llvm::StoreInst *, 16> checkedStores;
  llvm::DenseMap<const llvm::AllocaInst *, llvm::SmallVector<llvm::LoadInst *, 8>> allocaLoads;
  llvm::DenseMap<const llvm::AllocaInst *, llvm::SmallVector<llvm::StoreInst *, 8>> allocaStores;
  llvm::DenseMap<const llvm::AllocaInst *, llvm::SmallVector<llvm::CallInst *, 4>> allocaElemWriteCalls;
  llvm::DenseMap<const llvm::AllocaInst *, llvm::SmallVector<llvm::MemTransferInst *, 4>> allocaMemTransfers;
  llvm::DenseMap<const llvm::AllocaInst *, llvm::SmallVector<std::pair<llvm::CallBase *, unsigned>, 4>>
      allocaOtherValBufCalls;

  auto isAggOnlyExtracted = [](const llvm::Value *agg, auto &self, unsigned depth) -> bool {
    if (depth > 4 || agg->use_empty()) return false;
    for (const llvm::Use &au : agg->uses()) {
      if (llvm::isa<llvm::ExtractValueInst>(au.getUser())) continue;
      if (auto *civ = llvm::dyn_cast<llvm::InsertValueInst>(au.getUser());
          civ && au.getOperandNo() == 0 && self(civ, self, depth + 1)) {
        continue;
      }
      return false;
    }
    return true;
  };
  while (!wl.empty()) {
    llvm::Value *v = wl.pop_back_val();
    for (llvm::Use &u : v->uses()) {
      auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
      if (!ui) return true;
      if (llvm::isa<llvm::BitCastInst>(ui) || llvm::isa<llvm::PtrToIntInst>(ui) ||
          llvm::isa<llvm::IntToPtrInst>(ui) || llvm::isa<llvm::PHINode>(ui) ||
          llvm::isa<llvm::SelectInst>(ui)) {
        if (seen.insert(ui).second) wl.push_back(ui);
        continue;
      }
      if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(ui)) {
        if (u.getOperandNo() > 1) return true;
        if (!allowReturn) {
          if (u.getOperandNo() == 1) {
            const unsigned skippedIdx = isRfFuelReturnPair(iv) ? 1u : 0u;
            if (iv->getIndices().size() != 1 || iv->getIndices()[0] == skippedIdx) return true;
          }
          if (!isAggOnlyExtracted(iv, isAggOnlyExtracted, 0)) return true;
        }
        if (seen.insert(iv).second) wl.push_back(iv);
        continue;
      }
      if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(ui)) {
        // `.rf`/`.nofuel` return `{i64 obj_ptr, i64 rem_fuel}` (index 1 is integer fuel);
        // `BoxedVal` returns `{i64 tag, i64 pay}` (index 0 is integer tag).
        if (ev->getIndices().size() == 1) {
          const unsigned intIdx = isRfFuelReturnPair(ev->getAggregateOperand()) ? 1u : 0u;
          if (ev->getIndices()[0] == intIdx) continue;
        }
        if (seen.insert(ev).second) wl.push_back(ev);
        continue;
      }
      if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(ui)) {
        llvm::Value *other = ic->getOperand(1u - u.getOperandNo());
        const bool isNullOther = llvm::isa<llvm::ConstantPointerNull>(other) ||
                                 (llvm::isa<llvm::ConstantInt>(other) &&
                                  llvm::cast<llvm::ConstantInt>(other)->isZero());
        const bool isSafePeer =
            safeParents && safeParents->count(stripPtrAndIntCasts(other)) != 0;
        const bool isPtrEq =
            (ic->getOperand(0)->getType()->isPointerTy() ||
             llvm::isa<llvm::PtrToIntInst>(v) || llvm::isa<llvm::PtrToIntInst>(other)) &&
            !llvm::isa<llvm::ConstantInt>(other);
        if (ic->isEquality() && (isNullOther || other == v || isSafePeer || isPtrEq)) continue;
        return true;
      }
      if (auto *ret = llvm::dyn_cast<llvm::ReturnInst>(ui)) {
        (void)ret;
        if (!allowReturn) return true;
        continue;
      }
      if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(ui)) {
        llvm::APInt goff(64, 0);
        if (gep->accumulateConstantOffset(DL, goff) &&
            goff.getSExtValue() >= 0 && goff.getSExtValue() < 256) {
          const bool canWriteField = goff.getSExtValue() >= 8;
          bool gepSafe = true;
          for (llvm::Use &gu : gep->uses()) {
            auto *gui = llvm::dyn_cast<llvm::Instruction>(gu.getUser());
            if (canWriteField) {
              if (auto *gst = llvm::dyn_cast_or_null<llvm::StoreInst>(gui)) {
                if (!gst->isVolatile() && !gst->isAtomic() && gu.getOperandNo() == 1) continue;
              }
            }
            if (auto *gld = llvm::dyn_cast_or_null<llvm::LoadInst>(gui)) {
              if (!gld->isVolatile() && !gld->isAtomic()) {
                const bool mayCarryPtr =
                    gld->getType()->isPointerTy() ||
                    (goff.getSExtValue() >= 112 && gld->getType()->isIntegerTy(64));
                bool hasPtrLikeUser = false;
                if (mayCarryPtr && !gld->getType()->isPointerTy()) {
                  for (const llvm::User *lu : gld->users()) {
                    if (llvm::isa<llvm::IntToPtrInst>(lu) || llvm::isa<llvm::StoreInst>(lu) ||
                        llvm::isa<llvm::CallBase>(lu) || llvm::isa<llvm::ReturnInst>(lu) ||
                        llvm::isa<llvm::InsertValueInst>(lu) || llvm::isa<llvm::PHINode>(lu) ||
                        llvm::isa<llvm::SelectInst>(lu)) {
                      hasPtrLikeUser = true;
                      break;
                    }
                  }
                } else {
                  hasPtrLikeUser = mayCarryPtr;
                }
                if (!traceGetRefLoads || !canWriteField || !hasPtrLikeUser) continue;
                if (seen.insert(gld).second) {
                  wl.push_back(gld);
                  continue;
                }
              }
            }
            gepSafe = false;
            break;
          }
          if (gepSafe) continue;
        }
        return true;
      }
      if (auto *st = llvm::dyn_cast<llvm::StoreInst>(ui)) {
        if (st->isVolatile() || st->isAtomic() || u.getOperandNo() != 0) return true;
        int64_t slotOff = 0;
        llvm::Value *baseObj = resolveConstOffsetBase(st->getPointerOperand(), DL, slotOff);
        if (safeParents && slotOff >= 8 && slotOff < 256 &&
            safeParents->count(stripPtrAndIntCasts(baseObj))) {
          continue;
        }
        auto *ai = llvm::dyn_cast<llvm::AllocaInst>(baseObj);
        if (!ai || ai->getParent() != &F.getEntryBlock() || !ai->isStaticAlloca()) return true;
        const int64_t slotSz = static_cast<int64_t>(DL.getTypeStoreSize(st->getValueOperand()->getType()));
        if (!safeAllocas.count(ai)) {
          llvm::SmallVector<llvm::LoadInst *, 8> loads;
          llvm::SmallVector<llvm::StoreInst *, 8> stores;
          llvm::SmallVector<llvm::CallInst *, 4> elemWrites;
          llvm::SmallVector<llvm::MemTransferInst *, 4> memTransfers;
          llvm::SmallVector<std::pair<llvm::CallBase *, unsigned>, 4> otherValBufCalls;
          llvm::SmallVector<llvm::Value *, 16> pwl{ai};
          llvm::SmallPtrSet<const llvm::Value *, 32> pseen{ai};
          while (!pwl.empty()) {
            llvm::Value *pv = pwl.pop_back_val();
            for (llvm::Use &pu : pv->uses()) {
              auto *pui = llvm::dyn_cast<llvm::Instruction>(pu.getUser());
              if (!pui) return true;
              if (llvm::isa<llvm::GetElementPtrInst>(pui) || llvm::isa<llvm::BitCastInst>(pui)) {
                if (pseen.insert(pui).second) pwl.push_back(pui);
                continue;
              }
              if (llvm::isa<llvm::PHINode>(pui) || llvm::isa<llvm::SelectInst>(pui)) {
                int64_t tmpOff = 0;
                if (resolveConstOffsetBase(pui, DL, tmpOff) == ai) {
                  if (pseen.insert(pui).second) pwl.push_back(pui);
                  continue;
                }
              }
              if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(pui)) {
                int64_t lOff = 0;
                if (resolveConstOffsetBase(ld->getPointerOperand(), DL, lOff) != ai) {
                  return true;
                }
                loads.push_back(ld);
                continue;
              }
              if (auto *pst = llvm::dyn_cast<llvm::StoreInst>(pui)) {
                if (pu.getOperandNo() == 0) {
                  if (isShadowFrameMemStore(pst, DL)) continue;
                  return true;
                }
                int64_t pOff = 0;
                if (resolveConstOffsetBase(pst->getPointerOperand(), DL, pOff) != ai) {
                  return true;
                }
                stores.push_back(pst);
                continue;
              }
              if (auto *pcb = llvm::dyn_cast<llvm::CallBase>(pui); pcb && pcb->getCalledFunction()) {
                llvm::StringRef pcn = pcb->getCalledFunction()->getName();
                if (isBenignShadowOrLifetime(pcn)) continue;
                if (pcn.starts_with("llvm.memset.")) continue;
                if (auto *mti = llvm::dyn_cast<llvm::MemTransferInst>(pcb)) {
                  auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(mti->getLength());
                  int64_t mOff = 0;
                  if (!lenC ||
                      resolveConstOffsetBase(mti->getOperand(pu.getOperandNo()), DL, mOff) != ai) {
                    return true;
                  }
                  memTransfers.push_back(mti);
                  continue;
                }
                if (auto *pci = llvm::dyn_cast<llvm::CallInst>(pcb)) {
                  int64_t pOff = 0;
                  if (pu.getOperandNo() == 0 && pci->getType()->isVoidTy() &&
                      isWriteOnlySretHelperName(pcn) &&
                      resolveConstOffsetBase(pci->getArgOperand(0), DL, pOff) == ai) {
                    continue;
                  }
                  if (((pcn == "tsfg_rt_array_push" && pci->arg_size() == 3 && pu.getOperandNo() == 2) ||
                       (pcn == "tsfg_rt_array_set" && pci->arg_size() == 4 && pu.getOperandNo() == 3)) &&
                      resolveConstOffsetBase(pci->getArgOperand(pu.getOperandNo()), DL, pOff) == ai) {
                    elemWrites.push_back(pci);
                    continue;
                  }
                  if (isReadOnlyTsfgValueBufArg(pcn, pci->arg_size(), pu.getOperandNo()) &&
                      resolveConstOffsetBase(pci->getArgOperand(pu.getOperandNo()), DL, pOff) == ai) {
                    otherValBufCalls.push_back({pci, pu.getOperandNo()});
                    continue;
                  }
                }
              }
              return true;
            }
          }
          safeAllocas.insert(ai);
          allocaLoads[ai] = std::move(loads);
          allocaStores[ai] = std::move(stores);
          allocaElemWriteCalls[ai] = std::move(elemWrites);
          allocaMemTransfers[ai] = std::move(memTransfers);
          allocaOtherValBufCalls[ai] = std::move(otherValBufCalls);
        }
        if (checkedStores.insert(st).second) {
          for (llvm::StoreInst *pst : allocaStores[ai]) {
            int64_t pOff = 0;
            resolveConstOffsetBase(pst->getPointerOperand(), DL, pOff);
            const int64_t pSz = static_cast<int64_t>(DL.getTypeStoreSize(pst->getValueOperand()->getType()));
            if (pOff + pSz <= slotOff || slotOff + slotSz <= pOff) continue;
            if (pOff == slotOff && pSz == slotSz) continue;
            if (auto *c = llvm::dyn_cast<llvm::Constant>(pst->getValueOperand()); c && c->isNullValue()) {
              continue;
            }
            return true;
          }
          for (llvm::LoadInst *ld : allocaLoads[ai]) {
            int64_t lOff = 0;
            resolveConstOffsetBase(ld->getPointerOperand(), DL, lOff);
            const int64_t lSz = static_cast<int64_t>(DL.getTypeStoreSize(ld->getType()));
            if (lOff + lSz <= slotOff || slotOff + slotSz <= lOff) continue;
            if (!canStoreReachLoad(st, ld, ai, slotOff, slotSz, DL)) continue;
            if (lOff != slotOff || lSz != slotSz) return true;
            if (seen.insert(ld).second) wl.push_back(ld);
          }
          for (llvm::CallInst *wci : allocaElemWriteCalls[ai]) {
            const unsigned bufIdx = (wci->arg_size() == 3) ? 2u : 3u;
            int64_t wOff = 0;
            resolveConstOffsetBase(wci->getArgOperand(bufIdx), DL, wOff);
            const int64_t payOff = wOff + 8;
            if (payOff + 8 <= slotOff || slotOff + slotSz <= payOff) continue;
            if (!canStoreReachLoad(st, wci, ai, slotOff, slotSz, DL)) continue;
            llvm::Value *arrV = stripPtrAndIntCasts(wci->getArgOperand(1));
            if (safeParents && safeParents->count(arrV)) continue;
            if (escapeOutValues) escapeOutValues->push_back(arrV);
            return true;
          }
          for (llvm::MemTransferInst *mti : allocaMemTransfers[ai]) {
            auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(mti->getLength());
            if (!lenC) return true;
            const int64_t mSz = static_cast<int64_t>(lenC->getZExtValue());
            int64_t sOff = 0;
            if (resolveConstOffsetBase(mti->getRawSource(), DL, sOff) == ai) {
              if (!(sOff + mSz <= slotOff || slotOff + slotSz <= sOff)) {
                if (canStoreReachLoad(st, mti, ai, slotOff, slotSz, DL)) return true;
              }
            }
          }
          for (const auto &[ovc, opNo] : allocaOtherValBufCalls[ai]) {
            int64_t pOff = 0;
            resolveConstOffsetBase(ovc->getArgOperand(opNo), DL, pOff);
            if (pOff + 16 <= slotOff || slotOff + slotSz <= pOff) continue;
            if (canStoreReachLoad(st, ovc, ai, slotOff, slotSz, DL)) return true;
          }
        }
        continue;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(ui); ci && ci->getCalledFunction()) {
        llvm::Function *callee = ci->getCalledFunction();
        llvm::StringRef cn = callee->getName();
        const unsigned argIdx = u.getOperandNo();
        if (argIdx >= ci->arg_size()) return true;
        if (isBenignShadowOrLifetime(cn)) continue;
        if (isReadOnlyObjAccessor(cn) && argIdx == 0) {
          if (traceGetRefLoads && isGetRefAccessor(cn) && seen.insert(ci).second) {
            wl.push_back(ci);
          }
          continue;
        }
        if (isObjScalarSetter(cn) && argIdx == 0) continue;
        bool isArrElemRead = false;
        if (isArrayReceiverCall(cn, argIdx, ci->arg_size(), isArrElemRead)) {
          if (traceGetRefLoads && isArrElemRead) {
            if (ci->getType()->isVoidTy() && ci->arg_size() >= 3) {
              llvm::APInt ciOffAp(64, 0);
              llvm::Value *sretRoot = ci->getArgOperand(0)->stripAndAccumulateConstantOffsets(DL, ciOffAp, true);
              if (!sretRoot) return true;
              const int64_t ciOff = ciOffAp.getSExtValue();
              const int64_t payOff = ciOff + 8;
              auto checkPayAlias = [&](llvm::Value *p, int64_t sz, bool &exactOut, int64_t &offOut) -> bool {
                llvm::APInt offAp(64, 0);
                llvm::Value *root = p->stripAndAccumulateConstantOffsets(DL, offAp, true);
                if (root == sretRoot) {
                  exactOut = true;
                  offOut = offAp.getSExtValue();
                  if (sz < 0) return true;
                  return !(offOut + sz <= payOff || payOff + 8 <= offOut);
                }
                llvm::Value *u = root;
                while (auto *g = llvm::dyn_cast<llvm::GetElementPtrInst>(u)) {
                  u = g->getPointerOperand()->stripPointerCasts();
                }
                if (u == sretRoot) {
                  exactOut = false;
                  offOut = 0;
                  return true;
                }
                return false;
              };
              auto inspectSretInst = [&](llvm::Instruction &inst, bool &killedOut) -> bool {
                if (auto *sld = llvm::dyn_cast<llvm::LoadInst>(&inst)) {
                  bool exact = false;
                  int64_t lOff = 0;
                  const int64_t lSz = static_cast<int64_t>(DL.getTypeStoreSize(sld->getType()));
                  if (!checkPayAlias(sld->getPointerOperand(), lSz, exact, lOff)) return true;
                  if (!exact || sld->isVolatile() || sld->isAtomic() ||
                      lOff != payOff || lSz != 8) {
                    return false;
                  }
                  if (seen.insert(sld).second) wl.push_back(sld);
                  return true;
                }
                if (auto *sst = llvm::dyn_cast<llvm::StoreInst>(&inst)) {
                  bool exact = false;
                  int64_t vOff = 0;
                  if (checkPayAlias(sst->getValueOperand(), -1, exact, vOff)) {
                    if (!(llvm::isa<llvm::AllocaInst>(sretRoot) && isShadowFrameMemStore(sst, DL))) {
                      return false;
                    }
                  }
                  int64_t sOff = 0;
                  const int64_t sSz =
                      static_cast<int64_t>(DL.getTypeStoreSize(sst->getValueOperand()->getType()));
                  if (!checkPayAlias(sst->getPointerOperand(), sSz, exact, sOff)) return true;
                  if (!exact) return false;
                  if (!sst->isVolatile() && !sst->isAtomic() &&
                      sOff <= payOff && payOff + 8 <= sOff + sSz) {
                    killedOut = true;
                    return true;
                  }
                  return false;
                }
                if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&inst)) {
                  bool exact = false;
                  int64_t mOff = 0;
                  int64_t mSz = -1;
                  if (auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength())) {
                    mSz = static_cast<int64_t>(lenC->getZExtValue());
                  }
                  if (!checkPayAlias(msi->getRawDest(), mSz, exact, mOff)) return true;
                  if (!exact || mSz < 0) return false;
                  if (!msi->isVolatile() && mOff <= payOff && payOff + 8 <= mOff + mSz) {
                    killedOut = true;
                    return true;
                  }
                  return false;
                }
                if (auto *mti = llvm::dyn_cast<llvm::MemTransferInst>(&inst)) {
                  bool exact = false;
                  int64_t off = 0;
                  int64_t mSz = -1;
                  if (auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(mti->getLength())) {
                    mSz = static_cast<int64_t>(lenC->getZExtValue());
                  }
                  if (checkPayAlias(mti->getRawSource(), mSz, exact, off)) return false;
                  if (checkPayAlias(mti->getRawDest(), mSz, exact, off)) {
                    if (!exact || mSz < 0) return false;
                    if (!mti->isVolatile() && off <= payOff && payOff + 8 <= off + mSz) {
                      killedOut = true;
                      return true;
                    }
                    return false;
                  }
                  return true;
                }
                if (auto *scb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
                  llvm::StringRef scn =
                      scb->getCalledFunction() ? scb->getCalledFunction()->getName() : llvm::StringRef();
                  if (!scn.empty() && isBenignShadowOrLifetime(scn)) return true;
                  bool callKills = false;
                  for (unsigned ai = 0; ai < scb->arg_size(); ++ai) {
                    bool exact = false;
                    int64_t aOff = 0;
                    if (!checkPayAlias(scb->getArgOperand(ai), -1, exact, aOff)) continue;
                    if (ai == 0 && exact && scb->getType()->isVoidTy() &&
                        isWriteOnlySretHelperName(scn)) {
                      if (aOff + 16 <= payOff || payOff + 8 <= aOff) continue;
                      if (aOff <= payOff && payOff + 8 <= aOff + 16) {
                        callKills = true;
                        continue;
                      }
                      return false;
                    }
                    if (exact && isReadOnlyTsfgValueBufArg(scn, scb->arg_size(), ai)) {
                      if (aOff + 16 <= payOff || payOff + 8 <= aOff) continue;
                      if (aOff == ciOff &&
                          ((scn == "tsfg_rt_array_push" && scb->arg_size() == 3 && ai == 2) ||
                           (scn == "tsfg_rt_array_set" && scb->arg_size() == 4 && ai == 3))) {
                        llvm::Value *arrV = stripPtrAndIntCasts(scb->getArgOperand(1));
                        if (safeParents && safeParents->count(arrV)) continue;
                        if (escapeOutValues) escapeOutValues->push_back(arrV);
                      }
                      return false;
                    }
                    return false;
                  }
                  if (callKills) killedOut = true;
                  return true;
                }
                return true;
              };
              bool entryKilled = false;
              for (llvm::Instruction *inst = ci->getNextNode(); inst; inst = inst->getNextNode()) {
                if (!inspectSretInst(*inst, entryKilled)) return true;
                if (entryKilled) break;
              }
              if (!entryKilled) {
                llvm::SmallVector<llvm::BasicBlock *, 32> bbQueue;
                llvm::SmallPtrSet<const llvm::BasicBlock *, 32> visitedBBs;
                if (llvm::Instruction *term = ci->getParent()->getTerminator()) {
                  for (unsigned si = 0; si < term->getNumSuccessors(); ++si) {
                    llvm::BasicBlock *succ = term->getSuccessor(si);
                    if (visitedBBs.insert(succ).second) bbQueue.push_back(succ);
                  }
                }
                while (!bbQueue.empty()) {
                  llvm::BasicBlock *bb = bbQueue.pop_back_val();
                  bool killed = false;
                  for (llvm::Instruction &inst : *bb) {
                    if (&inst == ci) { killed = true; break; }
                    if (!inspectSretInst(inst, killed)) return true;
                    if (killed) break;
                  }
                  if (!killed) {
                    if (llvm::Instruction *term = bb->getTerminator()) {
                      for (unsigned si = 0; si < term->getNumSuccessors(); ++si) {
                        llvm::BasicBlock *succ = term->getSuccessor(si);
                        if (visitedBBs.insert(succ).second) bbQueue.push_back(succ);
                      }
                    }
                  }
                }
              }
            } else if (seen.insert(ci).second) {
              wl.push_back(ci);
            }
          }
          continue;
        }
        unsigned arrArgIdx = 0;
        if (isArrayElemWrite(cn, argIdx, ci->arg_size(), arrArgIdx)) {
          llvm::Value *arrV = stripPtrAndIntCasts(ci->getArgOperand(arrArgIdx));
          if (safeParents && safeParents->count(arrV)) continue;
          if (escapeOutValues) escapeOutValues->push_back(arrV);
          return true;
        }
        unsigned pIdx = 0, cIdx = 0;
        if (isObjRefSetter(cn, pIdx, cIdx)) {
          if (argIdx == pIdx) continue;
          if (argIdx == cIdx) {
            llvm::Value *parentV = stripPtrAndIntCasts(ci->getArgOperand(pIdx));
            if (safeParents && safeParents->count(parentV)) continue;
            if (escapeOutValues) escapeOutValues->push_back(parentV);
            return true;
          }
          return true;
        }
        if (callee->isDeclaration()) return true;
        bool mayReturnArg = false;
        if (calleeArgSafe(callee, argIdx, mayReturnArg)) {
          if (mayReturnArg && seen.insert(ci).second) wl.push_back(ci);
          continue;
        }
        // Bounded inter-argument `safeParents` + fresh-local-container propagation so helpers
        // storing into a caller-owned/fresh local container (`collectMultiMotions(voxelMap, result)`,
        // `reduceCollisionSet(motions)`) prove zero escape outside that container graph.
        if (ctxDepth < 3 && !callee->isDeclaration() && !callee->empty() &&
            callee->arg_size() == ci->arg_size() && argIdx >= 1 && argIdx < 32 &&
            ci->arg_size() > 0 && ci->getArgOperand(0) == F.getArg(0)) {
          uint32_t callSafeMask = 0;
          if (safeParents) {
            const unsigned maxA = std::min<unsigned>(ci->arg_size(), 32u);
            for (unsigned m = 1; m < maxA; ++m) {
              if (safeParents->count(stripPtrAndIntCasts(ci->getArgOperand(m)))) {
                callSafeMask |= (1u << m);
              }
            }
          }
          struct InterArgKey {
            const llvm::Function *callee;
            unsigned argIdx;
            uint32_t safeMask;
          };
          thread_local llvm::SmallVector<InterArgKey, 16> activeInterArg;
          bool inCycle = false;
          for (const auto &k : activeInterArg) {
            if (k.callee == callee && k.argIdx == argIdx && k.safeMask == callSafeMask) {
              inCycle = true;
              break;
            }
          }
          if (!inCycle && activeInterArg.size() < 12) {
            activeInterArg.push_back({callee, argIdx, callSafeMask});
            struct PopActive {
              llvm::SmallVectorImpl<InterArgKey> &vec;
              ~PopActive() { vec.pop_back(); }
            } popAct{activeInterArg};

            llvm::SmallVector<llvm::CallInst *, 8> calleeLocalAllocs;
            for (auto &CBB : *callee) {
              for (auto &CI : CBB) {
                auto *lac = llvm::dyn_cast<llvm::CallInst>(&CI);
                if (!lac || !lac->getCalledFunction() || lac->arg_size() == 0 ||
                    lac->getArgOperand(0) != callee->getArg(0)) {
                  continue;
                }
                llvm::StringRef lcn = lac->getCalledFunction()->getName();
                if (lcn == "__tsfg_rt_alloc_compact_obj" ||
                    lcn == "tsfg_rt_alloc_packed_array" ||
                    lcn == "tsfg_rt_alloc_array") {
                  calleeLocalAllocs.push_back(lac);
                }
              }
            }
            if (callSafeMask != 0 || !calleeLocalAllocs.empty()) {
              llvm::SmallPtrSet<const llvm::Value *, 32> liveLocalAllocs;
              for (llvm::CallInst *lac : calleeLocalAllocs) liveLocalAllocs.insert(lac);
              llvm::SmallPtrSet<const llvm::Value *, 32> calleeSafeSet;
              auto buildSafeSet = [&]() {
                calleeSafeSet.clear();
                for (unsigned m = 1; m < 32; ++m) {
                  if ((callSafeMask & (1u << m)) != 0) calleeSafeSet.insert(callee->getArg(m));
                }
                for (const llvm::Value *lv : liveLocalAllocs) calleeSafeSet.insert(lv);
                expandSafeParentsWithPureInternalRefs(*callee, calleeSafeSet, nullptr,
                                                      callee->getArg(argIdx));
              };
              llvm::SmallPtrSet<llvm::Function *, 8> subVis;
              auto subCalleeSafe = [&](llvm::Function *sc, unsigned sk, bool &sRet) -> bool {
                if (sc == callee) {
                  for (auto &CBB : *callee) {
                    for (auto &CI : CBB) {
                      auto *sci = llvm::dyn_cast<llvm::CallInst>(&CI);
                      if (!sci || sci->getCalledFunction() != callee) continue;
                      for (unsigned m = 1; m < 32; ++m) {
                        if ((callSafeMask & (1u << m)) == 0) continue;
                        if (sci->arg_size() <= m ||
                            !calleeSafeSet.count(stripPtrAndIntCasts(sci->getArgOperand(m)))) {
                          return false;
                        }
                      }
                    }
                  }
                  if (sk == argIdx || (sk < 32 && (callSafeMask & (1u << sk)) != 0)) {
                    sRet = !callee->getReturnType()->isVoidTy();
                    return true;
                  }
                  return false;
                }
                return isReadOnlyNonEscapingParam(sc, sk, sRet, subVis, traceGetRefLoads);
              };
              bool lacPruned = true;
              while (lacPruned) {
                lacPruned = false;
                buildSafeSet();
                llvm::SmallVector<const llvm::Value *, 8> dropLac;
                for (const llvm::Value *lv : liveLocalAllocs) {
                  if (valueEscapesFn(const_cast<llvm::Value *>(lv), *callee, /*allowReturn=*/true,
                                     &calleeSafeSet, subCalleeSafe, nullptr, traceGetRefLoads,
                                     ctxDepth + 1)) {
                    dropLac.push_back(lv);
                  }
                }
                for (const llvm::Value *dv : dropLac) {
                  liveLocalAllocs.erase(dv);
                  lacPruned = true;
                }
              }
              buildSafeSet();
              if (!calleeSafeSet.empty() &&
                  !valueEscapesFn(callee->getArg(argIdx), *callee, /*allowReturn=*/true,
                                  &calleeSafeSet, subCalleeSafe, nullptr, traceGetRefLoads,
                                  ctxDepth + 1)) {
                bool hasNonVoidPayloadRet = !callee->getReturnType()->isVoidTy();
                if (hasNonVoidPayloadRet) {
                  auto *rst = llvm::dyn_cast<llvm::StructType>(callee->getReturnType());
                  if (rst && rst->getNumElements() == 2 &&
                      rst->getElementType(0)->isIntegerTy(64) &&
                      rst->getElementType(1)->isIntegerTy(64)) {
                    bool anyNonZero = false;
                    for (auto &CBB : *callee) {
                      auto *cri = llvm::dyn_cast<llvm::ReturnInst>(CBB.getTerminator());
                      if (!cri || !cri->getReturnValue()) continue;
                      llvm::SmallPtrSet<const llvm::Value *, 16> zvis;
                      if (!isPairPayloadAlwaysZero(cri->getReturnValue(), zvis)) {
                        anyNonZero = true;
                        break;
                      }
                    }
                    hasNonVoidPayloadRet = anyNonZero;
                  }
                }
                if (hasNonVoidPayloadRet && seen.insert(ci).second) wl.push_back(ci);
                continue;
              }
            }
          }
        }
        return true;
      }
      return true;
    }
  }
  return false;
}

llvm::Value *loadRegHdrPtr(llvm::IRBuilder<> &b, llvm::Type *ptrTy, llvm::Type *i8Ty,
                           llvm::Value *eng, uint64_t off) {
  auto *slot = b.CreateInBoundsGEP(i8Ty, eng, b.getInt64(off));
  return b.CreateLoad(ptrTy, slot);
}

llvm::Value *emitInlineRegionAllocCall(llvm::Module &M, llvm::IRBuilder<> &insB,
                                       const RegionAllocSpec &spec, llvm::Value *eng,
                                       const char *targetCpu, const char *defaultFeatures,
                                       llvm::FunctionCallee slowFn) {
  llvm::LLVMContext &ctx = M.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *vec2i64Ty = llvm::FixedVectorType::get(i64Ty, 2);
  auto *vec2Zero = llvm::Constant::getNullValue(vec2i64Ty);

  std::string hName = spec.isC8
                          ? ("__tsfg_reg_c8_" + std::to_string(spec.totalBytes) + "_" +
                             std::to_string(spec.c8RegWord0))
                          : ("__tsfg_reg_c16_" + std::to_string(spec.totalBytes) + "_" +
                             std::to_string(spec.c16RegWord1));
  llvm::Function *w = M.getFunction(hName);
  if (!w) {
    w = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {ptrTy}, false),
                               llvm::GlobalValue::InternalLinkage, hName, &M);
    w->addFnAttr("target-cpu", targetCpu);
    w->addFnAttr("target-features", defaultFeatures);
    w->addFnAttr("no-trapping-math", "true");
    w->addFnAttr("fp-contract", "off");
    w->addFnAttr(llvm::Attribute::NoUnwind);
    w->addFnAttr(llvm::Attribute::AlwaysInline);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *fast = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slow = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eArg = w->getArg(0);
    auto *tcPtr = loadRegHdrPtr(b, ptrTy, i8Ty, eArg, 16);
    auto *tc = b.CreateLoad(i32Ty, tcPtr);
    auto *curPtrAddr = loadRegHdrPtr(b, ptrTy, i8Ty, eArg, 256);
    auto *endPtrAddr = loadRegHdrPtr(b, ptrTy, i8Ty, eArg, 264);
    auto *cur = b.CreateLoad(ptrTy, curPtrAddr);
    auto *end = b.CreateLoad(ptrTy, endPtrAddr);
    auto *avail = b.CreateSub(b.CreatePtrToInt(end, i64Ty), b.CreatePtrToInt(cur, i64Ty));
    auto *fits = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                             b.CreateICmpUGE(avail, b.getInt64(spec.totalBytes)));
    b.CreateCondBr(fits, fast, slow);

    b.SetInsertPoint(fast);
    auto *next = b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(spec.totalBytes));
    b.CreateStore(next, curPtrAddr);
    const uint64_t hdrBytes = spec.isC8 ? 8ULL : 16ULL;
    const uint64_t payWords = (spec.totalBytes - hdrBytes) >> 3;
    auto *pay = b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(hdrBytes));
    for (uint64_t p = 0; p < payWords / 2ULL; ++p) {
      b.CreateAlignedStore(vec2Zero, b.CreateInBoundsGEP(i8Ty, pay, b.getInt64(p * 16ULL)),
                           llvm::Align(8));
    }
    if ((payWords & 1ULL) != 0ULL) {
      b.CreateAlignedStore(b.getInt64(0),
                           b.CreateInBoundsGEP(i8Ty, pay, b.getInt64((payWords / 2ULL) * 16ULL)),
                           llvm::Align(8));
    }
    if (spec.isC8) {
      b.CreateAlignedStore(b.getInt64(spec.c8RegWord0), cur, llvm::Align(8));
    } else {
      auto *nextIdPtr = loadRegHdrPtr(b, ptrTy, i8Ty, eArg, 152);
      auto *nextId = b.CreateLoad(i64Ty, nextIdPtr);
      b.CreateStore(b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr);
      b.CreateAlignedStore(b.CreateOr(nextId, b.getInt64(0x8000000000000000ULL)), cur,
                           llvm::Align(8));
      b.CreateAlignedStore(b.getInt64(spec.c16RegWord1),
                           b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(8)), llvm::Align(8));
    }
    b.CreateRet(cur);

    b.SetInsertPoint(slow);
    auto *sc = b.CreateCall(slowFn, {eArg, b.getInt64(spec.rawTid),
                                     b.getInt32(static_cast<uint32_t>(spec.sc)),
                                     b.getInt32(static_cast<uint32_t>(spec.ec))});
    sc->addFnAttr(llvm::Attribute::NoInline);
    sc->addFnAttr(llvm::Attribute::Cold);
    b.CreateRet(sc);
  }
  return insB.CreateCall(w, {eng});
}

llvm::Value *emitInlineRegionPackedArrayCall(llvm::Module &M, llvm::IRBuilder<> &insB,
                                             uint32_t elemKind, llvm::Value *eng,
                                             const char *targetCpu, const char *defaultFeatures,
                                             llvm::FunctionCallee slowFn,
                                             llvm::FunctionCallee arrSlowFn) {
  llvm::LLVMContext &ctx = M.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
  auto *vec2i64Ty = llvm::FixedVectorType::get(i64Ty, 2);
  auto *vec2Zero = llvm::Constant::getNullValue(vec2i64Ty);

  const bool isGeneric = (elemKind == 0u);
  const bool isRef12 = (elemKind == 12u);
  const uint64_t totalBytes = isGeneric ? 352ULL : (isRef12 ? 192ULL : 176ULL);
  const uint64_t scalarsLen = isGeneric ? 20ULL : 0ULL;
  const uint64_t edgesOff = isGeneric ? 272ULL : 112ULL;
  const uint64_t edgesLen = isGeneric ? 10ULL : (isRef12 ? 10ULL : 0ULL);
  const uint64_t bytesOff = isGeneric ? 352ULL : (isRef12 ? 192ULL : 112ULL);
  const uint64_t bytesLen = (isGeneric || isRef12) ? 0ULL : 64ULL;
  std::string hName = isGeneric ? "__tsfg_reg_arr_0" : ("__tsfg_reg_pa_" + std::to_string(elemKind));
  llvm::Function *w = M.getFunction(hName);
  if (!w) {
    w = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {ptrTy}, false),
                               llvm::GlobalValue::InternalLinkage, hName, &M);
    w->addFnAttr("target-cpu", targetCpu);
    w->addFnAttr("target-features", defaultFeatures);
    w->addFnAttr("no-trapping-math", "true");
    w->addFnAttr("fp-contract", "off");
    w->addFnAttr(llvm::Attribute::NoUnwind);
    w->addFnAttr(llvm::Attribute::AlwaysInline);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *fast = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slow = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eArg = w->getArg(0);
    auto *tcPtr = loadRegHdrPtr(b, ptrTy, i8Ty, eArg, 16);
    auto *tc = b.CreateLoad(i32Ty, tcPtr);
    auto *curPtrAddr = loadRegHdrPtr(b, ptrTy, i8Ty, eArg, 256);
    auto *endPtrAddr = loadRegHdrPtr(b, ptrTy, i8Ty, eArg, 264);
    auto *cur = b.CreateLoad(ptrTy, curPtrAddr);
    auto *end = b.CreateLoad(ptrTy, endPtrAddr);
    auto *avail = b.CreateSub(b.CreatePtrToInt(end, i64Ty), b.CreatePtrToInt(cur, i64Ty));
    auto *fits = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                             b.CreateICmpUGE(avail, b.getInt64(totalBytes)));
    b.CreateCondBr(fits, fast, slow);

    b.SetInsertPoint(fast);
    auto *next = b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(totalBytes));
    b.CreateStore(next, curPtrAddr);
    auto *pay = b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(112));
    const uint64_t zeroEnd = isGeneric ? 240ULL : (isRef12 ? 80ULL : 64ULL);
    for (uint64_t off = 0; off < zeroEnd; off += 16ULL) {
      b.CreateAlignedStore(vec2Zero, b.CreateInBoundsGEP(i8Ty, pay, b.getInt64(off)),
                           llvm::Align(8));
    }
    auto *edgesPtr = b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(edgesOff));
    auto *bytesPtr = b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(bytesOff));
    b.CreateStore(b.getInt64(0), cur);                                                 // 0: id
    b.CreateStore(b.getInt64(0), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(8)));         // 8: type_id
    b.CreateStore(pay, b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(16)));                  // 16: scalars.ptr
    b.CreateStore(b.getInt64(scalarsLen), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(24))); // 24: scalars.len
    b.CreateStore(edgesPtr, b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(32)));             // 32: edges.ptr
    b.CreateStore(b.getInt64(edgesLen), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(40))); // 40: edges.len
    b.CreateStore(bytesPtr, b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(48)));             // 48: bytes.ptr
    b.CreateStore(b.getInt64(bytesLen), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(56))); // 56: bytes.len
    b.CreateStore(b.getInt64(elemKind), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(64))); // 64: aux_u64
    b.CreateStore(b.getInt64(totalBytes), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(72))); // 72: approx_bytes
    b.CreateStore(b.getInt64(totalBytes), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(80))); // 80: block_bytes
    b.CreateStore(nullPtr, b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(88)));              // 88: forward_ptr
    b.CreateStore(b.getInt64(0), b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(96)));        // 96..103: len=0, borrows=0
    // 104..111: kind=2 (.array_backing), gen=1 (.old), age=0, color=2 (.black), in_rem=1, mode=1 (.single_block)
    b.CreateStore(b.getInt64(0x0000010102000102ULL),
                  b.CreateInBoundsGEP(i8Ty, cur, b.getInt64(104)));
    b.CreateRet(cur);

    b.SetInsertPoint(slow);
    auto *sc = isGeneric ? b.CreateCall(arrSlowFn, {eArg, b.getInt32(0)})
                         : b.CreateCall(slowFn, {eArg, b.getInt32(elemKind)});
    sc->addFnAttr(llvm::Attribute::NoInline);
    sc->addFnAttr(llvm::Attribute::Cold);
    b.CreateRet(sc);
  }
  return insB.CreateCall(w, {eng});
}

void emitRegionEnterAndRewinds(llvm::Module &M, llvm::Function &F, llvm::Value *engVal,
                               llvm::Instruction *insertBeforeEnter,
                               llvm::ArrayRef<llvm::Instruction *> rewindBeforeList,
                               llvm::FunctionCallee rewindSlowFn) {
  llvm::LLVMContext &ctx = M.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);

  llvm::IRBuilder<> eb(insertBeforeEnter);
  auto *rcurP = loadRegHdrPtr(eb, ptrTy, i8Ty, engVal, 256);
  auto *rendP = loadRegHdrPtr(eb, ptrTy, i8Ty, engVal, 264);
  auto *rmrkP = loadRegHdrPtr(eb, ptrTy, i8Ty, engVal, 272);
  auto *savedCur = eb.CreateLoad(ptrTy, rcurP, "reg.saved.cur");
  auto *savedEnd = eb.CreateLoad(ptrTy, rendP, "reg.saved.end");
  auto *savedMrk = eb.CreateLoad(ptrTy, rmrkP, "reg.saved.mrk");
  eb.CreateStore(savedCur, rmrkP);

  for (llvm::Instruction *rwPt : rewindBeforeList) {
    llvm::BasicBlock *curBB = rwPt->getParent();
    llvm::BasicBlock *contBB = curBB->splitBasicBlock(rwPt, "reg.rw.cont");
    llvm::BasicBlock *fastBB = llvm::BasicBlock::Create(ctx, "reg.rw.fast", &F, contBB);
    llvm::BasicBlock *slowBB = llvm::BasicBlock::Create(ctx, "reg.rw.slow", &F, contBB);
    curBB->getTerminator()->eraseFromParent();
    llvm::IRBuilder<> cb(curBB);
    auto *nowEnd = cb.CreateLoad(ptrTy, rendP);
    cb.CreateCondBr(cb.CreateICmpEQ(nowEnd, savedEnd), fastBB, slowBB);

    llvm::IRBuilder<> fb(fastBB);
    fb.CreateStore(savedCur, rcurP);
    fb.CreateStore(savedMrk, rmrkP);
    fb.CreateBr(contBB);

    llvm::IRBuilder<> sb(slowBB);
    auto *rc = sb.CreateCall(rewindSlowFn, {engVal, savedCur, savedMrk});
    rc->addFnAttr(llvm::Attribute::NoInline);
    rc->addFnAttr(llvm::Attribute::Cold);
    sb.CreateBr(contBB);
  }
}

bool isRfStylePairFn(const llvm::Function &f) {
  llvm::StringRef n = f.getName();
  return n.ends_with(".rf") || n.ends_with(".nofuel") ||
         n.ends_with(".rf.reg") || n.ends_with(".nofuel.reg");
}

bool fnMayReturnManagedPtrImpl(const llvm::Function &fn,
                               llvm::SmallPtrSetImpl<const llvm::Function *> &vis) {
  llvm::Type *retTy = fn.getReturnType();
  if (retTy->isVoidTy() || retTy->isFloatingPointTy()) return false;
  if (auto *it = llvm::dyn_cast<llvm::IntegerType>(retTy)) {
    return it->getBitWidth() > 32;
  }
  auto *st = llvm::dyn_cast<llvm::StructType>(retTy);
  if (!st || st->getNumElements() != 2 ||
      !st->getElementType(0)->isIntegerTy(64) ||
      !st->getElementType(1)->isIntegerTy(64)) {
    return true;
  }
  if (!vis.insert(&fn).second) return false;
  const bool isRf = isRfStylePairFn(fn);
  const unsigned payIdx = isRf ? 0u : 1u;
  auto isAbnormalW0 = [](const llvm::Value *w0) -> bool {
    if (!w0) return false;
    if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(w0)) {
      return (ci->getZExtValue() >> 32) != 0;
    }
    if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(w0);
        bo && bo->getOpcode() == llvm::Instruction::Shl) {
      if (auto *sh = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1))) {
        return sh->getZExtValue() >= 32;
      }
    }
    return false;
  };
  auto isRfTrapW1 = [](const llvm::Value *w1) -> bool {
    auto *ci = llvm::dyn_cast_or_null<llvm::ConstantInt>(w1);
    return ci && ci->getZExtValue() == ~0ULL;
  };
  llvm::SmallVector<const llvm::Value *, 16> payWl;
  llvm::SmallPtrSet<const llvm::Value *, 32> paySeen;
  auto enqueuePay = [&](const llvm::Value *v) {
    if (v && paySeen.insert(v).second) payWl.push_back(v);
  };
  llvm::SmallVector<const llvm::Value *, 16> aggWl;
  llvm::SmallPtrSet<const llvm::Value *, 32> aggSeen;
  for (const llvm::BasicBlock &bb : fn) {
    if (const auto *ri = llvm::dyn_cast<llvm::ReturnInst>(bb.getTerminator())) {
      const llvm::Value *rv = ri->getReturnValue();
      if (!rv) return true;
      if (aggSeen.insert(rv).second) aggWl.push_back(rv);
    }
  }
  while (!aggWl.empty()) {
    const llvm::Value *cur = aggWl.pop_back_val();
    if (llvm::isa<llvm::ConstantAggregateZero>(cur) || llvm::isa<llvm::UndefValue>(cur)) continue;
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(cur)) {
      const llvm::Function *cal = ci->getCalledFunction();
      if (cal && !cal->isDeclaration() && !cal->empty() &&
          cal->getReturnType() == retTy && isRfStylePairFn(*cal) == isRf) {
        if (fnMayReturnManagedPtrImpl(*cal, vis)) return true;
        continue;
      }
      return true;
    }
    if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(cur)) {
      const llvm::Value *e0 = cs->getAggregateElement(0u);
      const llvm::Value *e1 = cs->getAggregateElement(1u);
      if (isRf ? isRfTrapW1(e1) : isAbnormalW0(e0)) continue;
      enqueuePay(isRf ? e0 : e1);
      continue;
    }
    if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(cur)) {
      const llvm::Value *curAgg = iv;
      const llvm::Value *found0 = nullptr;
      const llvm::Value *found1 = nullptr;
      while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(curAgg)) {
        if (ins->getNumIndices() == 1) {
          if (ins->getIndices()[0] == 0u && !found0) found0 = ins->getInsertedValueOperand();
          else if (ins->getIndices()[0] == 1u && !found1) found1 = ins->getInsertedValueOperand();
        }
        curAgg = ins->getAggregateOperand();
      }
      if (isRf ? isRfTrapW1(found1) : isAbnormalW0(found0)) continue;
      const llvm::Value *pay = isRf ? found0 : found1;
      if (!pay) {
        if (auto *c = llvm::dyn_cast<llvm::Constant>(curAgg)) {
          pay = c->getAggregateElement(payIdx);
        } else if (llvm::isa<llvm::UndefValue>(curAgg)) {
          continue;
        }
      }
      if (!pay) return true;
      enqueuePay(pay);
      continue;
    }
    if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
      for (const llvm::Value *inc : pn->incoming_values()) {
        if (inc && aggSeen.insert(inc).second) aggWl.push_back(inc);
      }
      continue;
    }
    if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
      if (aggSeen.insert(sel->getTrueValue()).second) aggWl.push_back(sel->getTrueValue());
      if (aggSeen.insert(sel->getFalseValue()).second) aggWl.push_back(sel->getFalseValue());
      continue;
    }
    return true;
  }
  while (!payWl.empty()) {
    const llvm::Value *pv = payWl.pop_back_val();
    if (llvm::isa<llvm::ConstantInt>(pv) || llvm::isa<llvm::UndefValue>(pv)) continue;
    if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(pv)) {
      if (!ze->getSrcTy()->isIntegerTy()) return true;
      if (ze->getSrcTy()->getIntegerBitWidth() <= 32) continue;
      enqueuePay(ze->getOperand(0));
      continue;
    }
    if (auto *se = llvm::dyn_cast<llvm::SExtInst>(pv)) {
      if (!se->getSrcTy()->isIntegerTy()) return true;
      if (se->getSrcTy()->getIntegerBitWidth() <= 32) continue;
      enqueuePay(se->getOperand(0));
      continue;
    }
    if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(pv)) {
      if (!tr->getSrcTy()->isIntegerTy()) return true;
      enqueuePay(tr->getOperand(0));
      continue;
    }
    if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(pv)) {
      if (bc->getSrcTy()->isFloatingPointTy()) continue;
      return true;
    }
    if (llvm::isa<llvm::FPToSIInst>(pv) || llvm::isa<llvm::FPToUIInst>(pv)) continue;
    if (auto *fi = llvm::dyn_cast<llvm::FreezeInst>(pv)) {
      enqueuePay(fi->getOperand(0));
      continue;
    }
    if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(pv)) {
      enqueuePay(bo->getOperand(0));
      enqueuePay(bo->getOperand(1));
      continue;
    }
    if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(pv)) {
      switch (ii->getIntrinsicID()) {
        case llvm::Intrinsic::smax:
        case llvm::Intrinsic::smin:
        case llvm::Intrinsic::umax:
        case llvm::Intrinsic::umin:
        case llvm::Intrinsic::abs:
        case llvm::Intrinsic::uadd_sat:
        case llvm::Intrinsic::usub_sat:
        case llvm::Intrinsic::sadd_sat:
        case llvm::Intrinsic::ssub_sat:
        case llvm::Intrinsic::fshl:
        case llvm::Intrinsic::fshr:
        case llvm::Intrinsic::bswap:
        case llvm::Intrinsic::ctpop:
        case llvm::Intrinsic::ctlz:
        case llvm::Intrinsic::cttz:
          for (const llvm::Value *arg : ii->args()) enqueuePay(arg);
          continue;
        default:
          return true;
      }
    }
    if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(pv);
        ev && ev->getNumIndices() == 1) {
      const unsigned wantIdx = ev->getIndices()[0];
      if (wantIdx > 1u) return true;
      llvm::SmallVector<const llvm::Value *, 8> evWl{ev->getAggregateOperand()};
      llvm::SmallPtrSet<const llvm::Value *, 16> evSeen{ev->getAggregateOperand()};
      while (!evWl.empty()) {
        const llvm::Value *ag = evWl.pop_back_val();
        auto *ast = ag ? llvm::dyn_cast<llvm::StructType>(ag->getType()) : nullptr;
        if (!ast || ast->getNumElements() != 2 ||
            !ast->getElementType(0)->isIntegerTy(64) ||
            !ast->getElementType(1)->isIntegerTy(64)) {
          return true;
        }
        if (llvm::isa<llvm::ConstantAggregateZero>(ag) || llvm::isa<llvm::UndefValue>(ag)) {
          continue;
        }
        if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(ag)) {
          if (wantIdx == 1u && isAbnormalW0(cs->getAggregateElement(0u))) continue;
          enqueuePay(cs->getAggregateElement(wantIdx));
          continue;
        }
        if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(ag)) {
          const llvm::Value *curAgg = iv;
          bool resolved = false;
          bool bad = false;
          while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(curAgg)) {
            if (ins->getNumIndices() != 1) { bad = true; break; }
            if (ins->getIndices()[0] == wantIdx) {
              enqueuePay(ins->getInsertedValueOperand());
              resolved = true;
              break;
            }
            if (wantIdx == 1u && ins->getIndices()[0] == 0u &&
                isAbnormalW0(ins->getInsertedValueOperand())) {
              resolved = true;
              break;
            }
            curAgg = ins->getAggregateOperand();
          }
          if (bad) return true;
          if (!resolved && curAgg && evSeen.insert(curAgg).second) evWl.push_back(curAgg);
          continue;
        }
        if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ag)) {
          for (const llvm::Value *inc : pn->incoming_values()) {
            if (inc && evSeen.insert(inc).second) evWl.push_back(inc);
          }
          continue;
        }
        if (auto *si = llvm::dyn_cast<llvm::SelectInst>(ag)) {
          if (evSeen.insert(si->getTrueValue()).second) evWl.push_back(si->getTrueValue());
          if (evSeen.insert(si->getFalseValue()).second) evWl.push_back(si->getFalseValue());
          continue;
        }
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(ag)) {
          const llvm::Function *cal = ci->getCalledFunction();
          if (cal && !cal->isDeclaration() && !cal->empty() &&
              cal->getReturnType() == ast) {
            const unsigned calPayIdx = isRfStylePairFn(*cal) ? 0u : 1u;
            if (wantIdx == calPayIdx && fnMayReturnManagedPtrImpl(*cal, vis)) return true;
            continue;
          }
        }
        return true;
      }
      continue;
    }
    if (auto *pn = llvm::dyn_cast<llvm::PHINode>(pv)) {
      for (const llvm::Value *inc : pn->incoming_values()) enqueuePay(inc);
      continue;
    }
    if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(pv)) {
      enqueuePay(sel->getTrueValue());
      enqueuePay(sel->getFalseValue());
      continue;
    }
    return true;
  }
  return false;
}

bool fnMayReturnManagedPtr(const llvm::Function &fn) {
  llvm::SmallPtrSet<const llvm::Function *, 8> vis;
  return fnMayReturnManagedPtrImpl(fn, vis);
}

bool isReadOnlyNonEscapingParam(llvm::Function *G, unsigned argIdx, bool &mayReturnArg,
                                llvm::SmallPtrSetImpl<llvm::Function *> &visiting,
                                bool traceGetRefLoads) {
  mayReturnArg = false;
  if (!G || G->isDeclaration() || G->empty() || argIdx >= G->arg_size()) return false;
  if (!visiting.insert(G).second) {
    mayReturnArg = fnMayReturnManagedPtr(*G);
    return true;
  }
  struct PopGuard {
    llvm::SmallPtrSetImpl<llvm::Function *> &s;
    llvm::Function *f;
    ~PopGuard() { s.erase(f); }
  } guard{visiting, G};

  llvm::Argument *a = G->getArg(argIdx);
  auto rec = [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
    if (c == G) {
      retArg = fnMayReturnManagedPtr(*G);
      return true;
    }
    return isReadOnlyNonEscapingParam(c, k, retArg, visiting, traceGetRefLoads);
  };
  if (!valueEscapesFn(a, *G, /*allowReturn=*/false, nullptr, rec, nullptr, traceGetRefLoads)) {
    mayReturnArg = false;
    return true;
  }
  if (!valueEscapesFn(a, *G, /*allowReturn=*/true, nullptr, rec, nullptr, traceGetRefLoads)) {
    mayReturnArg = true;
    return true;
  }
  return false;
}

// Expands `safeSet` through pure copies (`bitcast`/`ptrtoint`/`inttoptr`/`extractvalue` idx!=0,
// `phi`/`select` whose arms are all null or in `safeSet`, and `load` from static entry-block
// allocas whose every overlapping non-null store originates from `safeSet`).
bool isValueNullOrInSet(const llvm::Value *v, const llvm::SmallPtrSetImpl<const llvm::Value *> &safeSet) {
  if (llvm::isa<llvm::ConstantPointerNull>(v)) return true;
  if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(v)) return c->isZero();
  return safeSet.count(v->stripPointerCasts()) != 0;
}

bool isLoadFromAllocaSlotStrictlyInSet(
    llvm::LoadInst *ld,
    llvm::Function &F,
    const llvm::DataLayout &DL,
    const llvm::SmallPtrSetImpl<const llvm::Value *> &safeSet) {
  if (ld->isVolatile() || ld->isAtomic()) return false;
  int64_t lOff = 0;
  auto *ai = llvm::dyn_cast<llvm::AllocaInst>(
      resolveConstOffsetBase(ld->getPointerOperand(), DL, lOff));
  if (!ai || ai->getParent() != &F.getEntryBlock() || !ai->isStaticAlloca()) return false;
  const int64_t lSz = static_cast<int64_t>(DL.getTypeStoreSize(ld->getType()));
  bool sawSafeStore = false;
  llvm::SmallVector<llvm::Value *, 16> pwl{ai};
  llvm::SmallPtrSet<const llvm::Value *, 32> pseen{ai};
  while (!pwl.empty()) {
    llvm::Value *pv = pwl.pop_back_val();
    for (llvm::Use &pu : pv->uses()) {
      auto *pui = llvm::dyn_cast<llvm::Instruction>(pu.getUser());
      if (!pui) return false;
      if (llvm::isa<llvm::GetElementPtrInst>(pui) || llvm::isa<llvm::BitCastInst>(pui)) {
        if (pseen.insert(pui).second) pwl.push_back(pui);
        continue;
      }
      if (llvm::isa<llvm::PHINode>(pui) || llvm::isa<llvm::SelectInst>(pui)) {
        int64_t tmpOff = 0;
        if (resolveConstOffsetBase(pui, DL, tmpOff) == ai) {
          if (pseen.insert(pui).second) pwl.push_back(pui);
          continue;
        }
      }
      if (llvm::isa<llvm::LoadInst>(pui)) continue;
      if (auto *pst = llvm::dyn_cast<llvm::StoreInst>(pui)) {
        if (pst->isVolatile() || pst->isAtomic()) return false;
        if (pu.getOperandNo() == 0) {
          if (isShadowFrameMemStore(pst, DL)) continue;
          return false;
        }
        int64_t pOff = 0;
        if (resolveConstOffsetBase(pst->getPointerOperand(), DL, pOff) != ai) {
          return false;
        }
        const int64_t pSz = static_cast<int64_t>(DL.getTypeStoreSize(pst->getValueOperand()->getType()));
        if (pOff + pSz <= lOff || lOff + lSz <= pOff) continue;
        if (auto *c = llvm::dyn_cast<llvm::Constant>(pst->getValueOperand()); c && c->isNullValue()) {
          continue;
        }
        if (!canStoreReachLoad(pst, ld, ai, lOff, lSz, DL)) continue;
        if (pOff != lOff || pSz != lSz) return false;
        if (!safeSet.count(pst->getValueOperand()->stripPointerCasts())) return false;
        sawSafeStore = true;
        continue;
      }
      if (auto *pcb = llvm::dyn_cast<llvm::CallBase>(pui)) {
        if (isDisjointCallUseOfAllocaSlot(pcb, pu.getOperandNo(), ai, lOff, lSz, DL)) continue;
      }
      return false;
    }
  }
  return sawSafeStore;
}

void expandSafeParentsThroughLocalAllocas(
    llvm::Function &F,
    llvm::SmallPtrSetImpl<const llvm::Value *> &safeSet) {
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  bool grew = true;
  for (unsigned iter = 0; iter < 8 && grew; ++iter) {
    grew = false;
    for (auto &BB : F) {
      for (auto &I : BB) {
        if (safeSet.count(&I)) continue;
        if (llvm::isa<llvm::BitCastInst>(&I) || llvm::isa<llvm::PtrToIntInst>(&I) ||
            llvm::isa<llvm::IntToPtrInst>(&I)) {
          if (safeSet.count(I.getOperand(0)->stripPointerCasts())) {
            if (safeSet.insert(&I).second) grew = true;
          }
          continue;
        }
        if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(&I)) {
          const unsigned ptrIdx = isRfFuelReturnPair(ev->getAggregateOperand()) ? 0u : 1u;
          if (ev->getIndices().size() == 1 && ev->getIndices()[0] == ptrIdx &&
              safeSet.count(ev->getAggregateOperand()->stripPointerCasts())) {
            if (safeSet.insert(ev).second) grew = true;
          }
          continue;
        }
        if (auto *pn = llvm::dyn_cast<llvm::PHINode>(&I)) {
          if (pn->getNumIncomingValues() == 0) continue;
          bool allOk = true, anySafe = false;
          for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
            llvm::Value *inc = pn->getIncomingValue(k);
            if (!isValueNullOrInSet(inc, safeSet)) { allOk = false; break; }
            if (safeSet.count(inc->stripPointerCasts())) anySafe = true;
          }
          if (allOk && anySafe && safeSet.insert(pn).second) { grew = true; continue; }
          // Optimistic tail-loop self-cycle: `pn = phi [safe, entry], [load S, backedge]` where
          // every overlapping non-null store to slot `S` stores `pn` itself or a value in `safeSet`.
          const llvm::AllocaInst *cycAi = nullptr;
          int64_t cycOff = 0, cycSz = 0;
          bool cycOk = true, cycHasSafe = false;
          for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
            llvm::Value *inc = pn->getIncomingValue(k)->stripPointerCasts();
            if (isValueNullOrInSet(inc, safeSet)) {
              if (safeSet.count(inc)) cycHasSafe = true;
              continue;
            }
            auto *incLd = llvm::dyn_cast<llvm::LoadInst>(inc);
            if (!incLd || incLd->isVolatile() || incLd->isAtomic()) { cycOk = false; break; }
            int64_t loV = 0;
            auto *lai = llvm::dyn_cast<llvm::AllocaInst>(
                resolveConstOffsetBase(incLd->getPointerOperand(), DL, loV));
            if (!lai || lai->getParent() != &F.getEntryBlock() || !lai->isStaticAlloca()) {
              cycOk = false; break;
            }
            const int64_t lsV = static_cast<int64_t>(DL.getTypeStoreSize(incLd->getType()));
            if (!cycAi) { cycAi = lai; cycOff = loV; cycSz = lsV; }
            else if (cycAi != lai || cycOff != loV || cycSz != lsV) { cycOk = false; break; }
          }
          if (cycOk && cycAi && cycHasSafe) {
            bool slotPure = true;
            llvm::SmallVector<llvm::Value *, 16> pwl{const_cast<llvm::AllocaInst *>(cycAi)};
            llvm::SmallPtrSet<const llvm::Value *, 32> pseen{cycAi};
            while (!pwl.empty() && slotPure) {
              llvm::Value *pv = pwl.pop_back_val();
              for (llvm::Use &pu : pv->uses()) {
                auto *pui = llvm::dyn_cast<llvm::Instruction>(pu.getUser());
                if (!pui) { slotPure = false; break; }
                if (llvm::isa<llvm::GetElementPtrInst>(pui) || llvm::isa<llvm::BitCastInst>(pui)) {
                  if (pseen.insert(pui).second) pwl.push_back(pui);
                  continue;
                }
                if (llvm::isa<llvm::PHINode>(pui) || llvm::isa<llvm::SelectInst>(pui)) {
                  int64_t tmpOff = 0;
                  if (resolveConstOffsetBase(pui, DL, tmpOff) == cycAi) {
                    if (pseen.insert(pui).second) pwl.push_back(pui);
                    continue;
                  }
                }
                if (llvm::isa<llvm::LoadInst>(pui)) continue;
                if (auto *pst = llvm::dyn_cast<llvm::StoreInst>(pui)) {
                  if (pst->isVolatile() || pst->isAtomic()) { slotPure = false; break; }
                  if (pu.getOperandNo() == 0) {
                    if (isShadowFrameMemStore(pst, DL)) continue;
                    slotPure = false; break;
                  }
                  int64_t poV = 0;
                  if (resolveConstOffsetBase(pst->getPointerOperand(), DL, poV) != cycAi) {
                    slotPure = false; break;
                  }
                  const int64_t psV = static_cast<int64_t>(DL.getTypeStoreSize(pst->getValueOperand()->getType()));
                  if (poV + psV <= cycOff || cycOff + cycSz <= poV) continue;
                  if (auto *c = llvm::dyn_cast<llvm::Constant>(pst->getValueOperand()); c && c->isNullValue()) {
                    continue;
                  }
                  llvm::Value *sv = pst->getValueOperand()->stripPointerCasts();
                  if (poV != cycOff || psV != cycSz || (sv != pn && !safeSet.count(sv))) {
                    slotPure = false; break;
                  }
                  continue;
                }
                if (auto *pcb = llvm::dyn_cast<llvm::CallBase>(pui)) {
                  if (isDisjointCallUseOfAllocaSlot(pcb, pu.getOperandNo(), cycAi, cycOff, cycSz,
                                                    DL)) {
                    continue;
                  }
                }
                slotPure = false; break;
              }
            }
            if (slotPure && safeSet.insert(pn).second) grew = true;
          }
          continue;
        }
        if (auto *si = llvm::dyn_cast<llvm::SelectInst>(&I)) {
          if (isValueNullOrInSet(si->getTrueValue(), safeSet) &&
              isValueNullOrInSet(si->getFalseValue(), safeSet) &&
              (safeSet.count(si->getTrueValue()->stripPointerCasts()) ||
               safeSet.count(si->getFalseValue()->stripPointerCasts()))) {
            if (safeSet.insert(si).second) grew = true;
          }
          continue;
        }
        if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
          if (isLoadFromAllocaSlotStrictlyInSet(ld, F, DL, safeSet)) {
            if (safeSet.insert(ld).second) grew = true;
          }
          continue;
        }
      }
    }
  }
}

void expandSafeParentsWithPureInternalRefs(
    llvm::Function &F,
    llvm::SmallPtrSetImpl<const llvm::Value *> &safeSet,
    const std::function<void(llvm::Function *, llvm::SmallDenseSet<uint64_t, 8> &, bool &)>
        &collectMutatorExtOffs,
    const llvm::Value *extraAllowedChild) {
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::SmallPtrSet<const llvm::Value *, 32> baseSafe;
  for (const llvm::Value *v : safeSet) baseSafe.insert(v);
  auto getStaticAllocaSlot = [&](llvm::Value *ptr, const llvm::AllocaInst *&aiOut,
                                 int64_t &offOut) -> bool {
    int64_t off = 0;
    auto *ai = llvm::dyn_cast<llvm::AllocaInst>(resolveConstOffsetBase(ptr, DL, off));
    if (!ai || ai->getParent() != &F.getEntryBlock() || !ai->isStaticAlloca()) return false;
    aiOut = ai;
    offOut = off;
    return true;
  };
  auto slotKey = [](int64_t off, int64_t sz) -> uint64_t {
    return (static_cast<uint64_t>(off) << 16) ^ static_cast<uint64_t>(sz & 0xFFFF);
  };

  llvm::SmallDenseSet<uint64_t, 8> taintedOffs;
  bool taintAll = false;
  llvm::SmallPtrSet<const llvm::Value *, 32> bestCand;
  for (unsigned outer = 0; outer < 12; ++outer) {
    llvm::SmallPtrSet<const llvm::Value *, 32> cand = baseSafe;
    llvm::SmallDenseSet<std::pair<const llvm::AllocaInst *, uint64_t>, 16> touchedSlots;
    // Phase A: optimistic forward reachability (enters cyclic RBTree PHIs and alloca slots).
    bool aGrew = true;
    for (unsigned iter = 0; iter < 16 && aGrew; ++iter) {
      aGrew = false;
      for (auto &BB : F) {
        for (auto &I : BB) {
          if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
            if (st->isVolatile() || st->isAtomic()) continue;
            if (!cand.count(st->getValueOperand()->stripPointerCasts())) continue;
            const llvm::AllocaInst *ai = nullptr;
            int64_t offV = 0;
            if (getStaticAllocaSlot(st->getPointerOperand(), ai, offV)) {
              const int64_t szV =
                  static_cast<int64_t>(DL.getTypeStoreSize(st->getValueOperand()->getType()));
              if (touchedSlots.insert({ai, slotKey(offV, szV)}).second) aGrew = true;
            }
            continue;
          }
          if (cand.count(&I)) continue;
          if (llvm::isa<llvm::BitCastInst>(&I) || llvm::isa<llvm::PtrToIntInst>(&I) ||
              llvm::isa<llvm::IntToPtrInst>(&I)) {
            if (cand.count(I.getOperand(0)->stripPointerCasts())) {
              cand.insert(&I);
              aGrew = true;
            }
          } else if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(&I)) {
            const unsigned ptrIdx = isRfFuelReturnPair(ev->getAggregateOperand()) ? 0u : 1u;
            if (ev->getIndices().size() == 1 && ev->getIndices()[0] == ptrIdx &&
                cand.count(ev->getAggregateOperand()->stripPointerCasts())) {
              cand.insert(ev);
              aGrew = true;
            }
          } else if (auto *gci = llvm::dyn_cast<llvm::CallInst>(&I);
                     !taintAll && gci && gci->getCalledFunction() && gci->arg_size() == 2 &&
                     isGetRefAccessor(gci->getCalledFunction()->getName())) {
            auto *oc = llvm::dyn_cast<llvm::ConstantInt>(gci->getArgOperand(1));
            if (oc && !taintedOffs.count(oc->getZExtValue()) &&
                cand.count(stripPtrAndIntCasts(gci->getArgOperand(0)))) {
              cand.insert(gci);
              aGrew = true;
            }
          } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(&I)) {
            if (cand.count(si->getTrueValue()->stripPointerCasts()) ||
                cand.count(si->getFalseValue()->stripPointerCasts())) {
              cand.insert(si);
              aGrew = true;
            }
          } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(&I)) {
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              if (cand.count(pn->getIncomingValue(k)->stripPointerCasts())) {
                cand.insert(pn);
                aGrew = true;
                break;
              }
            }
          } else if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
            if (ld->isVolatile() || ld->isAtomic()) continue;
            const llvm::AllocaInst *ai = nullptr;
            int64_t offV = 0;
            if (getStaticAllocaSlot(ld->getPointerOperand(), ai, offV)) {
              const int64_t szV = static_cast<int64_t>(DL.getTypeStoreSize(ld->getType()));
              if (touchedSlots.count({ai, slotKey(offV, szV)})) {
                cand.insert(ld);
                aGrew = true;
              }
            }
          }
        }
      }
    }
    // Phase B: strict coinductive pruning (every non-base member must remain closed inside `cand`).
    auto stillValid = [&](const llvm::Value *v) -> bool {
      if (baseSafe.count(v)) return true;
      const auto *I = llvm::dyn_cast<llvm::Instruction>(v);
      if (!I) return false;
      if (llvm::isa<llvm::BitCastInst>(I) || llvm::isa<llvm::PtrToIntInst>(I) ||
          llvm::isa<llvm::IntToPtrInst>(I)) {
        return isValueNullOrInSet(I->getOperand(0), cand);
      }
      if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(I)) {
        const unsigned ptrIdx = isRfFuelReturnPair(ev->getAggregateOperand()) ? 0u : 1u;
        return ev->getIndices().size() == 1 && ev->getIndices()[0] == ptrIdx &&
               cand.count(ev->getAggregateOperand()->stripPointerCasts()) != 0;
      }
      if (auto *gci = llvm::dyn_cast<llvm::CallInst>(I);
          gci && gci->getCalledFunction() && gci->arg_size() == 2 &&
          isGetRefAccessor(gci->getCalledFunction()->getName())) {
        if (taintAll) return false;
        auto *oc = llvm::dyn_cast<llvm::ConstantInt>(gci->getArgOperand(1));
        return oc && !taintedOffs.count(oc->getZExtValue()) &&
               cand.count(stripPtrAndIntCasts(gci->getArgOperand(0))) != 0;
      }
      if (auto *si = llvm::dyn_cast<llvm::SelectInst>(I)) {
        return isValueNullOrInSet(si->getTrueValue(), cand) &&
               isValueNullOrInSet(si->getFalseValue(), cand);
      }
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(I)) {
        if (pn->getNumIncomingValues() == 0) return false;
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          if (!isValueNullOrInSet(pn->getIncomingValue(k), cand)) return false;
        }
        return true;
      }
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(I)) {
        return isLoadFromAllocaSlotStrictlyInSet(const_cast<llvm::LoadInst *>(ld), F, DL, cand);
      }
      return false;
    };
    bool pruned = true;
    while (pruned) {
      pruned = false;
      llvm::SmallVector<const llvm::Value *, 16> toDrop;
      for (const llvm::Value *v : cand) {
        if (!stillValid(v)) toDrop.push_back(v);
      }
      for (const llvm::Value *v : toDrop) {
        cand.erase(v);
        pruned = true;
      }
    }
    const size_t prevTainted = taintedOffs.size();
    const bool prevTaintAll = taintAll;
    for (auto &BB : F) {
      for (auto &I : BB) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        if (!ci || !ci->getCalledFunction()) continue;
        llvm::Function *cal = ci->getCalledFunction();
        llvm::StringRef cn = cal->getName();
        unsigned pIdx = 0, cIdx = 0;
        if (isObjRefSetter(cn, pIdx, cIdx) && ci->arg_size() > cIdx &&
            cand.count(stripPtrAndIntCasts(ci->getArgOperand(pIdx)))) {
          llvm::Value *cv = stripPtrAndIntCasts(ci->getArgOperand(cIdx));
          const bool okChild =
              llvm::isa<llvm::ConstantPointerNull>(cv) ||
              (llvm::isa<llvm::Constant>(cv) && llvm::cast<llvm::Constant>(cv)->isNullValue()) ||
              cand.count(cv) || (extraAllowedChild && cv == extraAllowedChild);
          if (!okChild) {
            if (ci->arg_size() == 5) {
              if (auto *oc = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3))) {
                taintedOffs.insert(oc->getZExtValue());
              } else {
                taintAll = true;
              }
            } else {
              taintAll = true;
            }
          }
        } else if (collectMutatorExtOffs && !cal->isDeclaration()) {
          for (unsigned ai = 1; ai < ci->arg_size(); ++ai) {
            if (cand.count(stripPtrAndIntCasts(ci->getArgOperand(ai)))) {
              collectMutatorExtOffs(cal, taintedOffs, taintAll);
              break;
            }
          }
        }
      }
    }
    bestCand = std::move(cand);
    if (taintAll == prevTaintAll && taintedOffs.size() == prevTainted) break;
  }
  safeSet.clear();
  for (const llvm::Value *v : bestCand) safeSet.insert(v);
}

bool isRegionSafeFactory(
    llvm::Function &F,
    const llvm::SmallPtrSetImpl<llvm::Function *> &knownFactories,
    const std::function<uint32_t(llvm::Function *)> &getMutatorMask,
    const std::function<bool(llvm::Function *, const llvm::SmallPtrSetImpl<const llvm::Value *> &)> &verifyMutOffs,
    const std::function<void(llvm::Function *, llvm::SmallDenseSet<uint64_t, 8> &, bool &)> &collectMutatorExtOffs,
    llvm::SmallVectorImpl<RegionAllocSpec> &allocsOut,
    llvm::SmallVectorImpl<std::pair<llvm::CallInst *, uint32_t>> &packedAllocsOut,
    llvm::SmallVectorImpl<llvm::CallInst *> &factoryCallsOut) {
  if (F.isDeclaration() || F.empty() || !F.hasLocalLinkage() || F.isVarArg() ||
      F.arg_size() == 0 || !F.getArg(0)->getType()->isPointerTy()) {
    return false;
  }
  allocsOut.clear();
  packedAllocsOut.clear();
  factoryCallsOut.clear();
  bool hasAllocatingCallee = false;
  llvm::SmallPtrSet<const llvm::Value *, 32> factoryValues;
  llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> pendingMutCalls;
  for (auto &BB : F) {
    for (auto &I : BB) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction()) {
        llvm::Function *cal = ci->getCalledFunction();
        if (cal->getName() == "__tsfg_rt_alloc_compact_obj") {
          RegionAllocSpec sp;
          if (!parseConstCompactAlloc(ci, sp)) return false;
          if (ci->getArgOperand(0) != F.getArg(0)) return false;
          allocsOut.push_back(sp);
          factoryValues.insert(ci);
        } else if (cal->getName() == "tsfg_rt_alloc_packed_array" ||
                   cal->getName() == "tsfg_rt_alloc_array") {
          uint32_t paKind = 0;
          if (!parseConstPackedArrayAlloc(ci, paKind)) return false;
          if (ci->getArgOperand(0) != F.getArg(0)) return false;
          packedAllocsOut.push_back({ci, paKind});
          factoryValues.insert(ci);
        } else if (cal == &F || knownFactories.count(cal)) {
          if (ci->arg_size() == 0 || ci->getArgOperand(0) != F.getArg(0)) return false;
          if (cal != &F) hasAllocatingCallee = true;
          factoryCallsOut.push_back(ci);
          factoryValues.insert(ci);
        } else if (uint32_t mm = getMutatorMask(cal); mm != 0) {
          if (ci->arg_size() == 0 || ci->getArgOperand(0) != F.getArg(0)) continue;
          pendingMutCalls.push_back({ci, mm});
        }
      }
    }
  }
  if (allocsOut.empty() && packedAllocsOut.empty() && !hasAllocatingCallee &&
      pendingMutCalls.empty()) {
    return false;
  }
  expandSafeParentsThroughLocalAllocas(F, factoryValues);
  llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> activeMutCalls;
  for (auto &[mci, mm] : pendingMutCalls) {
    bool allIn = true;
    for (unsigned k = 1; k < 32; ++k) {
      if ((mm & (1u << k)) == 0) continue;
      if (mci->arg_size() <= k ||
          !factoryValues.count(stripPtrAndIntCasts(mci->getArgOperand(k)))) {
        allIn = false;
        break;
      }
    }
    if (!allIn) return false;
    if (!verifyMutOffs(mci->getCalledFunction(), factoryValues)) return false;
    activeMutCalls.push_back({mci, mm});
    hasAllocatingCallee = true;
    factoryValues.insert(mci);
  }
  if (allocsOut.empty() && packedAllocsOut.empty() && !hasAllocatingCallee) return false;
  expandSafeParentsWithPureInternalRefs(F, factoryValues, collectMutatorExtOffs);
  // Require every factory allocation and recursive/sub-factory call return to only link with
  // other factory values or return directly (never escape to globals, params, or unknown calls).
  llvm::SmallPtrSet<llvm::Function *, 8> visiting;
  auto calleeSafe = [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
    if (c == &F || knownFactories.count(c)) return false; // cannot pass fresh obj as arg into factory
    if (uint32_t mm = getMutatorMask(c); mm != 0 && k < 32 && (mm & (1u << k)) != 0) {
      retArg = !c->getReturnType()->isVoidTy();
      return true;
    }
    return isReadOnlyNonEscapingParam(c, k, retArg, visiting, /*traceGetRefLoads=*/true);
  };
  for (const auto &sp : allocsOut) {
    if (valueEscapesFn(sp.ci, F, /*allowReturn=*/true, &factoryValues, calleeSafe, nullptr, /*traceGetRefLoads=*/true)) return false;
  }
  for (const auto &[pac, _] : packedAllocsOut) {
    if (valueEscapesFn(pac, F, /*allowReturn=*/true, &factoryValues, calleeSafe, nullptr, /*traceGetRefLoads=*/true)) return false;
  }
  for (llvm::CallInst *sc : factoryCallsOut) {
    if (valueEscapesFn(sc, F, /*allowReturn=*/true, &factoryValues, calleeSafe, nullptr, /*traceGetRefLoads=*/true)) return false;
  }
  for (const auto &[mci, _] : activeMutCalls) {
    if (valueEscapesFn(mci, F, /*allowReturn=*/true, &factoryValues, calleeSafe, nullptr, /*traceGetRefLoads=*/true)) return false;
  }
  return true;
}

} // namespace

// Computes whether all transitive uses of `root` stay strictly inside `root`'s own BasicBlock
// (excluding benign entry-block shadow-frame stores/loads that are zeroed at rewind).
// If true, populates `lastUseOut` and `shadowStoresOut` for tight per-iteration rewind.
bool canScopeInSameBasicBlock(
    llvm::Value *root,
    llvm::BasicBlock *homeBB,
    const llvm::DataLayout &DL,
    const std::function<bool(llvm::Function *, unsigned, bool &)> &calleeSafe,
    llvm::Instruction *&lastUseOut,
    llvm::SmallVectorImpl<std::pair<llvm::Value *, llvm::Type *>> &shadowStoresOut,
    bool traceInternalRefs = false) {
  auto *rootInst = llvm::dyn_cast<llvm::Instruction>(root);
  if (!rootInst || rootInst->getParent() != homeBB) return false;
  lastUseOut = rootInst;
  shadowStoresOut.clear();
  llvm::SmallVector<llvm::Value *, 16> wl{root};
  llvm::SmallPtrSet<const llvm::Value *, 32> seen{root};
  llvm::SmallPtrSet<const llvm::Value *, 8> seenStorePtrs;

  auto bumpLast = [&](llvm::Instruction *cand) {
    if (cand && cand->getParent() == homeBB && lastUseOut->comesBefore(cand)) {
      lastUseOut = cand;
    }
  };

  while (!wl.empty()) {
    llvm::Value *v = wl.pop_back_val();
    for (llvm::Use &u : v->uses()) {
      auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
      if (!ui || ui->getParent() != homeBB) return false;
      if (llvm::isa<llvm::PHINode>(ui) || ui->isTerminator()) return false;
      bumpLast(ui);
      if (llvm::isa<llvm::BitCastInst>(ui) || llvm::isa<llvm::PtrToIntInst>(ui) ||
          llvm::isa<llvm::IntToPtrInst>(ui) || llvm::isa<llvm::SelectInst>(ui)) {
        if (seen.insert(ui).second) wl.push_back(ui);
        continue;
      }
      if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(ui)) {
        if (ev->getIndices().size() == 1) {
          const unsigned intIdx = isRfFuelReturnPair(ev->getAggregateOperand()) ? 1u : 0u;
          if (ev->getIndices()[0] == intIdx) continue;
        }
        if (seen.insert(ev).second) wl.push_back(ev);
        continue;
      }
      if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(ui)) {
        llvm::Value *other = ic->getOperand(1u - u.getOperandNo());
        const bool isNullOther = llvm::isa<llvm::ConstantPointerNull>(other) ||
                                 (llvm::isa<llvm::ConstantInt>(other) &&
                                  llvm::cast<llvm::ConstantInt>(other)->isZero());
        if (ic->isEquality() && (isNullOther || other == v)) continue;
        return false;
      }
      if (auto *st = llvm::dyn_cast<llvm::StoreInst>(ui)) {
        if (st->isVolatile() || st->isAtomic() || u.getOperandNo() != 0) return false;
        int64_t slotOff = 0;
        auto *ai = llvm::dyn_cast<llvm::AllocaInst>(
            resolveConstOffsetBase(st->getPointerOperand(), DL, slotOff));
        if (!ai || !ai->isStaticAlloca()) return false;
        if (seenStorePtrs.insert(st->getPointerOperand()).second) {
          shadowStoresOut.push_back({st->getPointerOperand(), st->getValueOperand()->getType()});
        }
        const int64_t slotSz = static_cast<int64_t>(DL.getTypeStoreSize(st->getValueOperand()->getType()));
        llvm::SmallVector<llvm::Value *, 16> pwl{ai};
        llvm::SmallPtrSet<const llvm::Value *, 32> pseen{ai};
        while (!pwl.empty()) {
          llvm::Value *pv = pwl.pop_back_val();
          for (llvm::Use &pu : pv->uses()) {
            auto *pui = llvm::dyn_cast<llvm::Instruction>(pu.getUser());
            if (!pui) return false;
            if (llvm::isa<llvm::GetElementPtrInst>(pui) || llvm::isa<llvm::BitCastInst>(pui)) {
              if (pseen.insert(pui).second) pwl.push_back(pui);
              continue;
            }
            if (llvm::isa<llvm::PHINode>(pui) || llvm::isa<llvm::SelectInst>(pui)) {
              int64_t tmpOff = 0;
              if (resolveConstOffsetBase(pui, DL, tmpOff) == ai) {
                if (pseen.insert(pui).second) pwl.push_back(pui);
                continue;
              }
            }
            if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(pui)) {
              int64_t lOff = 0;
              if (resolveConstOffsetBase(ld->getPointerOperand(), DL, lOff) != ai) {
                return false;
              }
              const int64_t lSz = static_cast<int64_t>(DL.getTypeStoreSize(ld->getType()));
              if (lOff + lSz <= slotOff || slotOff + slotSz <= lOff) continue;
              if (lOff != slotOff || lSz != slotSz) return false;
              if (ld->getParent() != homeBB || ld->comesBefore(rootInst)) return false;
              bumpLast(ld);
              if (seen.insert(ld).second) wl.push_back(ld);
              continue;
            }
            if (auto *pst = llvm::dyn_cast<llvm::StoreInst>(pui)) {
              if (pu.getOperandNo() == 0) {
                if (isShadowFrameMemStore(pst, DL)) continue;
                return false;
              }
              int64_t pOff = 0;
              if (resolveConstOffsetBase(pst->getPointerOperand(), DL, pOff) != ai) {
                return false;
              }
              const int64_t pSz = static_cast<int64_t>(DL.getTypeStoreSize(pst->getValueOperand()->getType()));
              if (pOff + pSz <= slotOff || slotOff + slotSz <= pOff) continue;
              if (pst == st) continue;
              // Allow zeroing stores or stores strictly before rootInst; reject overlapping live
              // stores after rootInst so zeroing `sp` at rewind cannot clobber a subsequent store.
              if (pOff == slotOff && pSz == slotSz &&
                  (pst->getParent() != homeBB || pst->comesBefore(rootInst))) {
                continue;
              }
              if (llvm::isa<llvm::Constant>(pst->getValueOperand()) &&
                  llvm::cast<llvm::Constant>(pst->getValueOperand())->isNullValue() &&
                  (pst->getParent() != homeBB || pst->comesBefore(rootInst))) {
                continue;
              }
              return false;
            }
            if (auto *pcb = llvm::dyn_cast<llvm::CallBase>(pui)) {
              if (isDisjointCallUseOfAllocaSlot(pcb, pu.getOperandNo(), ai, slotOff, slotSz, DL)) {
                continue;
              }
            }
            return false;
          }
        }
        continue;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(ui); ci && ci->getCalledFunction()) {
        llvm::Function *callee = ci->getCalledFunction();
        llvm::StringRef cn = callee->getName();
        const unsigned argIdx = u.getOperandNo();
        if (argIdx >= ci->arg_size()) return false;
        if (isBenignShadowOrLifetime(cn)) continue;
        if (isReadOnlyObjAccessor(cn) && argIdx == 0) {
          if (traceInternalRefs && isGetRefAccessor(cn) && seen.insert(ci).second) {
            wl.push_back(ci);
          }
          continue;
        }
        if (isObjScalarSetter(cn) && argIdx == 0) continue;
        bool isArrElemRead = false;
        if (isArrayReceiverCall(cn, argIdx, ci->arg_size(), isArrElemRead)) {
          if (traceInternalRefs && isArrElemRead) return false;
          continue;
        }
        unsigned pIdx = 0, cIdx = 0;
        if (isObjRefSetter(cn, pIdx, cIdx)) {
          if (argIdx == pIdx) continue;
          return false;
        }
        if (callee->isDeclaration()) return false;
        bool mayReturnArg = false;
        if (!calleeSafe(callee, argIdx, mayReturnArg)) return false;
        if (mayReturnArg && seen.insert(ci).second) wl.push_back(ci);
        continue;
      }
      return false;
    }
  }
  return !lastUseOut->isTerminator();
}

// Perceus immediate dead-slot reuse for same-size `CompactObj8` allocations in the same BasicBlock.
// Reuses `deadSpec.ci` in place for `newSpec.ci` when `deadSpec.ci` never escapes, has `id29 == 0`,
// has the exact same `totalBytes`, its last transitive use strictly precedes `newSpec.ci`, and NO
// GC-triggering / unknown call executes anywhere in `(deadSpec.ci .. newSpec.ci)`. Preserves GC
// header bits (`gen/color/in_rem/mode/age`) and falls back to `tsfg_rt_reuse_compact8` on null
// (TRAP_OOM=12), trap_code != 0, gc_stress_mode != 0, or active major marking (when ec > 0).
bool tryPerceusCompact8ReuseInFn(llvm::Function &F,
                                 const llvm::DataLayout &DL,
                                 const std::function<bool(llvm::Function *, unsigned, bool &)> &calleeSafe,
                                 llvm::FunctionCallee reuseSlowFn) {
  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
  auto *vec2Zero = llvm::Constant::getNullValue(llvm::FixedVectorType::get(i64Ty, 2));

  for (auto &BB : F) {
    llvm::SmallVector<RegionAllocSpec, 8> c8Allocs;
    for (auto &I : BB) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I)) {
        RegionAllocSpec sp;
        if (parseConstCompactAlloc(ci, sp) && sp.isC8) {
          c8Allocs.push_back(sp);
        }
      }
    }
    if (c8Allocs.size() < 2) continue;

    llvm::SmallPtrSet<llvm::Instruction *, 8> consumedDead;
    for (size_t ni = 1; ni < c8Allocs.size(); ++ni) {
      RegionAllocSpec &newSp = c8Allocs[ni];
      if (!newSp.ci) continue;
      for (size_t di = ni; di > 0; --di) {
        RegionAllocSpec &deadSp = c8Allocs[di - 1];
        if (!deadSp.ci || consumedDead.count(deadSp.ci)) continue;
        if (deadSp.totalBytes != newSp.totalBytes) continue;
        if (deadSp.ci->getArgOperand(0) != newSp.ci->getArgOperand(0)) continue;
        if (valueEscapesFn(deadSp.ci, F, /*allowReturn=*/false, nullptr, calleeSafe)) continue;
        llvm::Instruction *lastU = nullptr;
        llvm::SmallVector<std::pair<llvm::Value *, llvm::Type *>, 4> shStores;
        if (!canScopeInSameBasicBlock(deadSp.ci, &BB, DL, calleeSafe, lastU, shStores)) continue;
        if (!lastU || !lastU->comesBefore(newSp.ci)) continue;
        // Require zero GC-capable or unknown calls across the ENTIRE [deadSp.ci+1 .. newSp.ci)
        // range so Moving-GC can never relocate `deadSp.ci` before reuse!
        bool safeGap = true;
        for (llvm::Instruction *cur = deadSp.ci->getNextNode(); cur && cur != newSp.ci; cur = cur->getNextNode()) {
          if (auto *midCi = llvm::dyn_cast<llvm::CallBase>(cur)) {
            auto *cf = midCi->getCalledFunction();
            llvm::StringRef cn = cf ? cf->getName() : llvm::StringRef("");
            if (!isReadOnlyObjAccessor(cn) && !isObjScalarSetter(cn) && !isBenignShadowOrLifetime(cn)) {
              safeGap = false;
              break;
            }
          }
        }
        if (!safeGap) continue;

        llvm::Value *eng = newSp.ci->getArgOperand(0);
        llvm::BasicBlock *curBB = newSp.ci->getParent();
        llvm::BasicBlock *contBB = curBB->splitBasicBlock(newSp.ci, "perc.cont");
        llvm::BasicBlock *fastBB = llvm::BasicBlock::Create(ctx, "perc.fast", &F, contBB);
        llvm::BasicBlock *slowBB = llvm::BasicBlock::Create(ctx, "perc.slow", &F, contBB);
        curBB->getTerminator()->eraseFromParent();

        llvm::IRBuilder<> cb(curBB);
        auto *tc = cb.CreateLoad(i32Ty, loadRegHdrPtr(cb, ptrTy, i8Ty, eng, 16));
        auto *stress = cb.CreateLoad(i8Ty, loadRegHdrPtr(cb, ptrTy, i8Ty, eng, 80));
        llvm::Value *ok = cb.CreateAnd(
            cb.CreateICmpNE(deadSp.ci, nullPtr),
            cb.CreateAnd(cb.CreateICmpEQ(tc, cb.getInt32(0)), cb.CreateICmpEQ(stress, cb.getInt8(0))));
        if (deadSp.ec > 0 || newSp.ec > 0) {
          auto *marking = cb.CreateLoad(i8Ty, loadRegHdrPtr(cb, ptrTy, i8Ty, eng, 72));
          ok = cb.CreateAnd(ok, cb.CreateICmpEQ(marking, cb.getInt8(0)));
        }
        cb.CreateCondBr(ok, fastBB, slowBB);

        llvm::IRBuilder<> fb(fastBB);
        const uint64_t payWords = (newSp.totalBytes - 8ULL) >> 3;
        auto *pay = fb.CreateInBoundsGEP(i8Ty, deadSp.ci, fb.getInt64(8));
        for (uint64_t p = 0; p < payWords / 2ULL; ++p) {
          fb.CreateAlignedStore(vec2Zero, fb.CreateInBoundsGEP(i8Ty, pay, fb.getInt64(p * 16ULL)),
                                llvm::Align(8));
        }
        if ((payWords & 1ULL) != 0ULL) {
          fb.CreateAlignedStore(fb.getInt64(0),
                                fb.CreateInBoundsGEP(i8Ty, pay, fb.getInt64((payWords / 2ULL) * 16ULL)),
                                llvm::Align(8));
        }
        constexpr uint64_t kPreserveGcBitsMask = (0xDFULL << 16);
        auto *oldW0 = fb.CreateAlignedLoad(i64Ty, deadSp.ci, llvm::Align(8));
        auto *gcBits = fb.CreateAnd(oldW0, fb.getInt64(kPreserveGcBitsMask));
        const uint64_t newStaticW0 = newSp.c8RegWord0 & ~(0xDFULL << 16);
        fb.CreateAlignedStore(fb.CreateOr(gcBits, fb.getInt64(newStaticW0)), deadSp.ci, llvm::Align(8));
        fb.CreateBr(contBB);

        llvm::IRBuilder<> sb(slowBB);
        auto *sc = sb.CreateCall(reuseSlowFn, {eng, deadSp.ci, sb.getInt64(newSp.rawTid),
                                               sb.getInt32(static_cast<uint32_t>(newSp.sc)),
                                               sb.getInt32(static_cast<uint32_t>(newSp.ec))});
        sc->addFnAttr(llvm::Attribute::NoInline);
        sc->addFnAttr(llvm::Attribute::Cold);
        sb.CreateBr(contBB);

        llvm::IRBuilder<> pb(newSp.ci);
        auto *phi = pb.CreatePHI(ptrTy, 2, "perc.obj");
        phi->addIncoming(deadSp.ci, fastBB);
        phi->addIncoming(sc, slowBB);
        newSp.ci->replaceAllUsesWith(phi);
        newSp.ci->eraseFromParent();
        newSp.ci = nullptr;
        consumedDead.insert(deadSp.ci);
        // BB was split; return true so caller retries remaining allocs cleanly.
        return true;
      }
    }
  }
  return false;
}

// Wave 2 (R17+): Fold monomorphic `@value` defensive-clone `allocTid` back to a constant when
// `tsfg_rt_obj_type_id(src)` reads strictly from constant-tid CompactObj8/16 allocations.
bool resolveConstCleanTid(llvm::Value *v, const llvm::DataLayout &DL,
                          llvm::SmallPtrSetImpl<const llvm::Value *> &seen,
                          uint64_t &outTid, bool &hasTid) {
  if (!v || !seen.insert(v).second) return true;
  v = v->stripPointerCasts();
  if (llvm::isa<llvm::ConstantPointerNull>(v)) return false;
  if (auto *ci0 = llvm::dyn_cast<llvm::ConstantInt>(v); ci0 && ci0->isZero()) return false;
  if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(v)) {
    return resolveConstCleanTid(itp->getOperand(0), DL, seen, outTid, hasTid);
  }
  if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(v)) {
    return resolveConstCleanTid(pti->getOperand(0), DL, seen, outTid, hasTid);
  }
  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v)) {
    for (unsigned i = 0; i < pn->getNumIncomingValues(); ++i) {
      if (!resolveConstCleanTid(pn->getIncomingValue(i), DL, seen, outTid, hasTid)) return false;
    }
    return true;
  }
  if (auto *si = llvm::dyn_cast<llvm::SelectInst>(v)) {
    return resolveConstCleanTid(si->getTrueValue(), DL, seen, outTid, hasTid) &&
           resolveConstCleanTid(si->getFalseValue(), DL, seen, outTid, hasTid);
  }
  if (auto *ci = llvm::dyn_cast<llvm::CallInst>(v); ci && ci->getCalledFunction()) {
    RegionAllocSpec sp;
    if (parseConstCompactAlloc(ci, sp)) {
      const uint64_t clean = sp.rawTid & ~(0xE000000000000000ULL);
      if (clean == 0) return false;
      if (!hasTid) { outTid = clean; hasTid = true; return true; }
      return outTid == clean;
    }
  }
  return false;
}

void foldConstValueBoxAllocTidsInModule(llvm::Module &M) {
  auto *tidFn = M.getFunction("tsfg_rt_obj_type_id");
  if (!tidFn || tidFn->use_empty()) return;
  const llvm::DataLayout &DL = M.getDataLayout();
  llvm::SmallVector<llvm::CallInst *, 16> toFold;
  llvm::SmallVector<uint64_t, 16> foldedTids;
  for (llvm::User *u : tidFn->users()) {
    auto *ci = llvm::dyn_cast<llvm::CallInst>(u);
    if (!ci || ci->getCalledFunction() != tidFn || ci->arg_size() != 1) continue;
    llvm::SmallPtrSet<const llvm::Value *, 16> seen;
    uint64_t outTid = 0;
    bool hasTid = false;
    if (resolveConstCleanTid(ci->getArgOperand(0), DL, seen, outTid, hasTid) && hasTid) {
      toFold.push_back(ci);
      foldedTids.push_back(outTid);
    }
  }
  auto *i64Ty = llvm::Type::getInt64Ty(M.getContext());
  for (size_t i = 0; i < toFold.size(); ++i) {
    toFold[i]->replaceAllUsesWith(llvm::ConstantInt::get(i64Ty, foldedTids[i]));
    toFold[i]->eraseFromParent();
  }
  // Fold resulting `or` trees on `__tsfg_rt_alloc_compact_obj` arg 1.
  if (auto *allocFn = M.getFunction("__tsfg_rt_alloc_compact_obj")) {
    for (llvm::User *u : allocFn->users()) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(u);
      if (!ci || ci->getCalledFunction() != allocFn || ci->arg_size() != 4) continue;
      llvm::Value *tidArg = ci->getArgOperand(1);
      if (llvm::isa<llvm::ConstantInt>(tidArg)) continue;
      std::function<bool(llvm::Value *, uint64_t &)> evalOr = [&](llvm::Value *val, uint64_t &res) -> bool {
        if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(val)) { res = c->getZExtValue(); return true; }
        if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(val); bo && bo->getOpcode() == llvm::Instruction::Or) {
          uint64_t a = 0, b = 0;
          if (evalOr(bo->getOperand(0), a) && evalOr(bo->getOperand(1), b)) { res = a | b; return true; }
        }
        return false;
      };
      uint64_t folded = 0;
      if (evalOr(tidArg, folded)) {
        ci->setArgOperand(1, llvm::ConstantInt::get(i64Ty, folded));
      }
    }
  }
}

// Wave 2 (R17+): Closed-World Pure-Scalar Value-Box Child Inlining.
// Flattens non-escaping, uniquely-allocated pure-scalar `CompactObj8` children (e.g., `Vector3D`,
// `CallSign`, `Vector2D`) directly into trailing scalar slots of a monomorphic `CompactObj8` host
// (`ecH -> 0` when ALL edge slots of the host are flattened), eliminating child heap allocations,
// GC write barriers, and secondary pointer dereferences.
void tryInlinePureScalarChildValueBoxesInModule(llvm::Module &M) {
  auto *allocFn = M.getFunction("__tsfg_rt_alloc_compact_obj");
  auto *setRefFn = M.getFunction("__tsfg_rt_obj_set_ref_compact8");
  auto *getRefFn = M.getFunction("__tsfg_rt_obj_get_ref_compact8");
  auto *getScFn = M.getFunction("__tsfg_rt_obj_get_scalar_compact8");
  auto *setScFn = M.getFunction("__tsfg_rt_obj_set_scalar_compact8");
  if (!allocFn || !setRefFn || !getRefFn || !getScFn || !setScFn) return;

  auto &ctx = M.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);

  // Collect all constant CompactObj8 allocations grouped by clean `type_id`.
  llvm::DenseMap<uint64_t, llvm::SmallVector<RegionAllocSpec, 4>> allocsByTid;
  llvm::DenseMap<const llvm::Value *, RegionAllocSpec> specByVal;
  for (llvm::User *u : allocFn->users()) {
    auto *ci = llvm::dyn_cast<llvm::CallInst>(u);
    if (!ci) continue;
    RegionAllocSpec sp;
    if (!parseConstCompactAlloc(ci, sp) || !sp.isC8) continue;
    const uint64_t cleanTid = sp.rawTid & ~(0xE000000000000000ULL);
    allocsByTid[cleanTid].push_back(sp);
    specByVal[ci] = sp;
  }

  for (auto &kv : allocsByTid) {
    const uint64_t tidH = kv.first;
    auto &hosts = kv.second;
    if (hosts.empty()) continue;
    const uint64_t scH = hosts[0].sc;
    const uint64_t ecH = hosts[0].ec;
    if (ecH == 0 || ecH > 4) continue;
    bool uniformHost = true;
    for (const auto &h : hosts) {
      if (h.sc != scH || h.ec != ecH) { uniformHost = false; break; }
    }
    if (!uniformHost) continue;

    // Require every host alloc to stay strictly local to its defining function with ALL edge writes
    // and reads directly visible (no escaping host ptr into globals/returns/unknown calls/arrays).
    struct EdgeWrite { llvm::CallInst *ci; llvm::CallInst *childAlloc; uint64_t childSc; };
    struct EdgeRead { llvm::CallInst *getRefCI; llvm::SmallVector<llvm::CallInst *, 4> getScUses; };
    llvm::SmallVector<EdgeWrite, 8> allWrites;
    llvm::SmallVector<EdgeRead, 8> allReads;
    llvm::SmallVector<uint64_t, 4> edgeChildSc(ecH, 0);
    llvm::SmallVector<uint64_t, 4> edgeChildTid(ecH, 0);
    llvm::SmallVector<bool, 4> edgeSeen(ecH, false);
    bool hostEligible = true;

    for (const auto &h : hosts) {
      llvm::SmallVector<llvm::Value *, 16> wl{h.ci};
      llvm::SmallPtrSet<const llvm::Value *, 32> seen{h.ci};
      while (!wl.empty() && hostEligible) {
        llvm::Value *v = wl.pop_back_val();
        for (llvm::Use &u : v->uses()) {
          auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
          if (!ui) { hostEligible = false; break; }
          if (llvm::isa<llvm::BitCastInst>(ui) || llvm::isa<llvm::PtrToIntInst>(ui) ||
              llvm::isa<llvm::IntToPtrInst>(ui)) {
            if (seen.insert(ui).second) wl.push_back(ui);
            continue;
          }
          if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(ui)) {
            llvm::Value *other = ic->getOperand(1u - u.getOperandNo());
            if (ic->isEquality() && llvm::isa<llvm::ConstantPointerNull>(other)) continue;
            hostEligible = false;
            break;
          }
          auto *ci = llvm::dyn_cast<llvm::CallInst>(ui);
          if (!ci || !ci->getCalledFunction()) { hostEligible = false; break; }
          llvm::StringRef cn = ci->getCalledFunction()->getName();
          if (cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_set_scalar_compact8") {
            if (u.getOperandNo() != 0) { hostEligible = false; break; }
            continue;
          }
          if (cn == "__tsfg_rt_obj_set_ref_compact8" && u.getOperandNo() == 1 && ci->arg_size() == 5) {
            auto *idxC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
            if (!idxC || idxC->getZExtValue() >= ecH) { hostEligible = false; break; }
            const uint64_t eIdx = idxC->getZExtValue();
            auto *childCI = llvm::dyn_cast<llvm::CallInst>(ci->getArgOperand(4)->stripPointerCasts());
            auto cit = childCI ? specByVal.find(childCI) : specByVal.end();
            if (cit == specByVal.end() || (cit->second.rawTid & (1ULL << 63)) == 0ULL ||
                cit->second.ec != 0 || cit->second.sc == 0 || cit->second.sc > 7) {
              hostEligible = false;
              break;
            }
            const uint64_t cTid = cit->second.rawTid & ~(0xE000000000000000ULL);
            if (cTid == tidH) { hostEligible = false; break; }
            if (!edgeSeen[eIdx]) {
              edgeSeen[eIdx] = true;
              edgeChildSc[eIdx] = cit->second.sc;
              edgeChildTid[eIdx] = cTid;
            } else if (edgeChildSc[eIdx] != cit->second.sc || edgeChildTid[eIdx] != cTid) {
              hostEligible = false;
              break;
            }
            allWrites.push_back({ci, childCI, cit->second.sc});
            continue;
          }
          if (cn == "__tsfg_rt_obj_get_ref_compact8" && u.getOperandNo() == 0 && ci->arg_size() == 2) {
            auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
            const uint64_t baseEdgeOff = 8ULL + (scH << 3);
            if (!offC || offC->getZExtValue() < baseEdgeOff ||
                ((offC->getZExtValue() - baseEdgeOff) & 7ULL) != 0) {
              hostEligible = false;
              break;
            }
            const uint64_t eIdx = (offC->getZExtValue() - baseEdgeOff) >> 3;
            if (eIdx >= ecH) { hostEligible = false; break; }
            EdgeRead er{ci, {}};
            for (llvm::User *ru : ci->users()) {
              auto *rci = llvm::dyn_cast<llvm::CallInst>(ru);
              if (!rci || !rci->getCalledFunction() ||
                  rci->getCalledFunction()->getName() != "__tsfg_rt_obj_get_scalar_compact8" ||
                  rci->getArgOperand(0) != ci || rci->arg_size() != 2 ||
                  !llvm::isa<llvm::ConstantInt>(rci->getArgOperand(1))) {
                hostEligible = false;
                break;
              }
              er.getScUses.push_back(rci);
            }
            if (!hostEligible) break;
            allReads.push_back(std::move(er));
            continue;
          }
          hostEligible = false;
          break;
        }
      }
    }
    if (!hostEligible) continue;
    uint64_t extraSc = 0;
    llvm::SmallVector<uint64_t, 4> flatBase(ecH, 0);
    bool allEdgesMatched = true;
    for (uint64_t e = 0; e < ecH; ++e) {
      if (!edgeSeen[e]) { allEdgesMatched = false; break; }
      flatBase[e] = scH + extraSc;
      extraSc += edgeChildSc[e];
    }
    if (!allEdgesMatched || scH + extraSc > 15ULL) continue;
    // Also ensure no edge read exceeds its child's scalar slot count.
    bool readsInBounds = true;
    const uint64_t baseEdgeOff = 8ULL + (scH << 3);
    for (const auto &er : allReads) {
      const uint64_t eIdx = (llvm::cast<llvm::ConstantInt>(er.getRefCI->getArgOperand(1))->getZExtValue() - baseEdgeOff) >> 3;
      for (llvm::CallInst *gsc : er.getScUses) {
        const uint64_t k = llvm::cast<llvm::ConstantInt>(gsc->getArgOperand(1))->getZExtValue();
        if (k >= edgeChildSc[eIdx]) { readsInBounds = false; break; }
      }
      if (!readsInBounds) break;
    }
    if (!readsInBounds) continue;

    // Verify no child allocation is mutated after `ew.ci` (or escapes to any unknown write).
    for (const auto &ew : allWrites) {
      llvm::SmallVector<llvm::Value *, 8> cwl{ew.childAlloc};
      llvm::SmallPtrSet<const llvm::Value *, 16> cseen{ew.childAlloc};
      while (!cwl.empty() && hostEligible) {
        llvm::Value *cv = cwl.pop_back_val();
        for (llvm::Use &cu : cv->uses()) {
          auto *cui = llvm::dyn_cast<llvm::Instruction>(cu.getUser());
          if (!cui) { hostEligible = false; break; }
          if (cui == ew.ci) continue;
          if (llvm::isa<llvm::BitCastInst>(cui) || llvm::isa<llvm::PtrToIntInst>(cui) ||
              llvm::isa<llvm::IntToPtrInst>(cui)) {
            if (cseen.insert(cui).second) cwl.push_back(cui);
            continue;
          }
          if (auto *cci = llvm::dyn_cast<llvm::CallInst>(cui); cci && cci->getCalledFunction()) {
            llvm::StringRef ccn = cci->getCalledFunction()->getName();
            if (ccn == "__tsfg_rt_obj_get_scalar_compact8" && cu.getOperandNo() == 0) continue;
            if (ccn == "__tsfg_rt_obj_set_scalar_compact8" && cu.getOperandNo() == 0 &&
                cci->getParent() == ew.ci->getParent() && cci->comesBefore(ew.ci)) {
              continue;
            }
          }
          hostEligible = false;
          break;
        }
      }
      if (!hostEligible) break;
    }
    if (!hostEligible) continue;

    // Rewrite host allocations to `(scH + extraSc, 0)` (zero GC edges, zero write barriers!).
    const uint64_t newSc = scH + extraSc;
    for (auto &h : hosts) {
      h.ci->setArgOperand(2, llvm::ConstantInt::get(i32Ty, static_cast<uint32_t>(newSc)));
      h.ci->setArgOperand(3, llvm::ConstantInt::get(i32Ty, 0));
      h.sc = newSc;
      h.ec = 0;
      specByVal[h.ci] = h;
    }
    // Replace each `set_ref_compact8(eng, host, eIdx, off, child)` with scalar copies.
    for (const auto &ew : allWrites) {
      const uint64_t eIdx = llvm::cast<llvm::ConstantInt>(ew.ci->getArgOperand(2))->getZExtValue();
      llvm::IRBuilder<> irb(ew.ci);
      for (uint64_t k = 0; k < ew.childSc; ++k) {
        auto *val = irb.CreateCall(getScFn, {ew.childAlloc, llvm::ConstantInt::get(i32Ty, static_cast<uint32_t>(k))});
        irb.CreateCall(setScFn, {ew.ci->getArgOperand(1),
                                 llvm::ConstantInt::get(i32Ty, static_cast<uint32_t>(flatBase[eIdx] + k)),
                                 val});
      }
      ew.ci->eraseFromParent();
    }
    // Replace each `get_scalar_compact8(get_ref_compact8(host, off), k)` with direct host load.
    for (const auto &er : allReads) {
      const uint64_t eIdx = (llvm::cast<llvm::ConstantInt>(er.getRefCI->getArgOperand(1))->getZExtValue() - baseEdgeOff) >> 3;
      llvm::Value *hostPtr = er.getRefCI->getArgOperand(0);
      for (llvm::CallInst *gsc : er.getScUses) {
        const uint64_t k = llvm::cast<llvm::ConstantInt>(gsc->getArgOperand(1))->getZExtValue();
        llvm::IRBuilder<> irb(gsc);
        auto *direct = irb.CreateCall(getScFn, {hostPtr,
                                                llvm::ConstantInt::get(i32Ty, static_cast<uint32_t>(flatBase[eIdx] + k))});
        gsc->replaceAllUsesWith(direct);
        gsc->eraseFromParent();
      }
      if (er.getRefCI->use_empty()) er.getRefCI->eraseFromParent();
    }
    (void)i64Ty;
  }
}

// Wave 2 (R17+): Receiver-Owned Region Mutator Discovery (e.g., `RedBlackTree.treeInsert`,
// `RedBlackTree.putBool/putVec/putMotions`, `recurseVoxel` storing `new RBNode` into owned `seen`
// / `voxelMap` arguments). Returns true iff every constant-size compact allocation in `F` stays
// strictly inside `ownedGraph = {F.arg(ownedArgIdx), allocs, nodes loaded from ownedGraph}` and
// never escapes to globals, non-owned parameters, or unknown calls.
struct MutatorInfo {
  uint32_t ownedArgMask = 0;
  llvm::SmallDenseSet<uint64_t, 8> internalOffs;
  llvm::SmallDenseSet<uint64_t, 8> externalWrittenOffs;
  bool hasDynamicExternalWrite = false;
};

// Verifies that within `F`, no direct write or `knownMutators` call on any object in `ownedSet`
// (or its transitive `get_ref` loads) stores a value outside `ownedSet` / `null` to any edge offset
// in `internalOffs`.
bool verifyOwnedInternalOffsetsPure(
    llvm::Function &F,
    const llvm::SmallPtrSetImpl<const llvm::Value *> &ownedSet,
    const llvm::SmallDenseSet<uint64_t, 8> &internalOffs,
    const llvm::DenseMap<llvm::Function *, MutatorInfo> &knownMutators) {
  if (internalOffs.empty()) return true;
  auto isNullOrInOwned = [&](llvm::Value *v) -> bool {
    return llvm::isa<llvm::ConstantPointerNull>(v) ||
           (llvm::isa<llvm::Constant>(v) && llvm::cast<llvm::Constant>(v)->isNullValue()) ||
           ownedSet.count(v) != 0;
  };
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  for (auto &BB : F) {
    for (auto &I : BB) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction()) {
        llvm::Function *callee = ci->getCalledFunction();
        llvm::StringRef cn = callee->getName();
        unsigned pIdx = 0, cIdx = 0;
        if (isObjRefSetter(cn, pIdx, cIdx) && ci->arg_size() == 5) {
          llvm::Value *parentV = stripPtrAndIntCasts(ci->getArgOperand(pIdx));
          if (!ownedSet.count(parentV)) continue;
          auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
          if (!offC) return false;
          if (!internalOffs.count(offC->getZExtValue())) continue;
          llvm::Value *childV = stripPtrAndIntCasts(ci->getArgOperand(cIdx));
          if (isNullOrInOwned(childV)) continue;
          if (auto *si = llvm::dyn_cast<llvm::SelectInst>(childV)) {
            llvm::Value *tv = stripPtrAndIntCasts(si->getTrueValue());
            llvm::Value *fv = stripPtrAndIntCasts(si->getFalseValue());
            if (isNullOrInOwned(tv) && isNullOrInOwned(fv)) {
              continue;
            }
          }
          return false;
        }
        if (cn == "tsfg_rt_obj_set_ref" && ci->arg_size() == 4) {
          llvm::Value *parentV = stripPtrAndIntCasts(ci->getArgOperand(1));
          if (!ownedSet.count(parentV)) continue;
          llvm::Value *childV = stripPtrAndIntCasts(ci->getArgOperand(3));
          if (isNullOrInOwned(childV)) continue;
          return false;
        }
        if (auto mit = knownMutators.find(callee); mit != knownMutators.end()) {
          bool touchesOwned = false;
          for (unsigned k = 1; k < ci->arg_size(); ++k) {
            if (ownedSet.count(stripPtrAndIntCasts(ci->getArgOperand(k)))) {
              touchesOwned = true;
              break;
            }
          }
          if (touchesOwned) {
            if (mit->second.hasDynamicExternalWrite) return false;
            for (uint64_t eOff : mit->second.externalWrittenOffs) {
              if (internalOffs.count(eOff)) return false;
            }
          }
        }
      } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
        if (!st->getValueOperand()->getType()->isPointerTy()) continue;
        llvm::APInt off(64, 0);
        llvm::Value *base = stripPtrAndIntCasts(
            st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true));
        if (!ownedSet.count(base)) continue;
        const int64_t offV = off.getSExtValue();
        if (offV < 8 || !internalOffs.count(static_cast<uint64_t>(offV))) continue;
        llvm::Value *valV = stripPtrAndIntCasts(st->getValueOperand());
        if (isNullOrInOwned(valV)) continue;
        if (auto *si = llvm::dyn_cast<llvm::SelectInst>(valV)) {
          llvm::Value *tv = stripPtrAndIntCasts(si->getTrueValue());
          llvm::Value *fv = stripPtrAndIntCasts(si->getFalseValue());
          if (isNullOrInOwned(tv) && isNullOrInOwned(fv)) {
            continue;
          }
        }
        return false;
      }
    }
  }
  return true;
}

bool isReceiverOwnedRegionMutator(llvm::Function &F,
                                  uint32_t ownedArgMask,
                                  const llvm::DenseMap<llvm::Function *, MutatorInfo> &knownMutators,
                                  llvm::SmallVectorImpl<RegionAllocSpec> &allocsOut,
                                  llvm::SmallVectorImpl<std::pair<llvm::CallInst *, uint32_t>> &packedAllocsOut,
                                  llvm::SmallVectorImpl<std::pair<llvm::CallInst *, uint32_t>> &subMutCallsOut,
                                  llvm::SmallDenseSet<uint64_t, 8> &internalOffsOut,
                                  llvm::SmallDenseSet<uint64_t, 8> &externalWrittenOffsOut,
                                  bool &hasDynamicExternalWriteOut,
                                  llvm::SmallVectorImpl<llvm::Value *> *escapeOut = nullptr) {
  if (F.isDeclaration() || F.empty() || !F.hasLocalLinkage() || F.isVarArg() ||
      ownedArgMask == 0 || (ownedArgMask & 1u) != 0 ||
      F.arg_size() == 0 || !F.getArg(0)->getType()->isPointerTy()) {
    return false;
  }
  llvm::SmallPtrSet<const llvm::Value *, 32> ownedGraph;
  llvm::DenseMap<unsigned, llvm::SmallPtrSet<const llvm::Value *, 16>> ownedArgSets;
  for (unsigned k = 1; k < 32; ++k) {
    if ((ownedArgMask & (1u << k)) == 0) continue;
    if (k >= F.arg_size()) return false;
    llvm::Type *aTy = F.getArg(k)->getType();
    if (!aTy->isPointerTy() && !aTy->isIntegerTy(64)) return false;
    ownedGraph.insert(F.getArg(k));
    ownedArgSets[k].insert(F.getArg(k));
    expandSafeParentsThroughLocalAllocas(F, ownedArgSets[k]);
  }
  allocsOut.clear();
  packedAllocsOut.clear();
  subMutCallsOut.clear();

  // Collect allocations, self-calls, and calls to known mutators on `ownedArgMask`.
  bool hasAllocatingSubMut = false;
  llvm::SmallDenseSet<uint64_t, 8> allocTids;
  llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> pendingSubMutCalls;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      llvm::Function *callee = ci->getCalledFunction();
      if (callee->getName() == "__tsfg_rt_alloc_compact_obj") {
        RegionAllocSpec sp;
        if (!parseConstCompactAlloc(ci, sp)) return false;
        if (ci->getArgOperand(0) != F.getArg(0)) return false;
        allocsOut.push_back(sp);
        allocTids.insert(sp.rawTid & ~(0xE000000000000000ULL));
        ownedGraph.insert(ci);
      } else if (callee->getName() == "tsfg_rt_alloc_packed_array" ||
                 callee->getName() == "tsfg_rt_alloc_array") {
        uint32_t paKind = 0;
        if (!parseConstPackedArrayAlloc(ci, paKind)) return false;
        if (ci->getArgOperand(0) != F.getArg(0)) return false;
        packedAllocsOut.push_back({ci, paKind});
        ownedGraph.insert(ci);
      } else if (callee == &F) {
        if (ci->getArgOperand(0) != F.getArg(0)) return false;
        for (unsigned k = 1; k < 32; ++k) {
          if ((ownedArgMask & (1u << k)) == 0) continue;
          if (ci->arg_size() <= k ||
              !ownedArgSets[k].count(stripPtrAndIntCasts(ci->getArgOperand(k)))) {
            return false;
          }
        }
        subMutCallsOut.push_back({ci, ownedArgMask});
        ownedGraph.insert(ci);
      } else if (auto mit = knownMutators.find(callee); mit != knownMutators.end()) {
        if (ci->getArgOperand(0) != F.getArg(0)) continue;
        pendingSubMutCalls.push_back({ci, mit->second.ownedArgMask});
      }
    }
  }
  if (!pendingSubMutCalls.empty()) {
    expandSafeParentsThroughLocalAllocas(F, ownedGraph);
    for (auto &[ci, smask] : pendingSubMutCalls) {
      bool allMatch = true;
      for (unsigned k = 1; k < 32; ++k) {
        if ((smask & (1u << k)) == 0) continue;
        if (ci->arg_size() <= k || !ownedGraph.count(stripPtrAndIntCasts(ci->getArgOperand(k)))) {
          allMatch = false;
          break;
        }
      }
      if (allMatch) {
        hasAllocatingSubMut = true;
        subMutCallsOut.push_back({ci, smask});
        ownedGraph.insert(ci);
      }
    }
  }
  if (allocsOut.empty() && packedAllocsOut.empty() && !hasAllocatingSubMut) {
    return false;
  }

  // Mutator-local greatest fixed-point for internal edge offsets: start optimistically with all
  // constant offsets written on `ownedGraph` (plus sub-mutator `internalOffs`), grow `ownedGraph`
  // through those offsets + local allocas, then taint & drop any offset receiving a non-null value
  // outside `ownedGraph` and restart from scratch until stable. (Handles `this.root = y` /
  // `y.parent = x.parent` cycles without module-wide false taints.)
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::SmallPtrSet<const llvm::Value *, 32> baseOwned = ownedGraph;
  llvm::SmallDenseSet<uint64_t, 8> taintedLocalOffs;
  auto isChildInSet = [&](llvm::Value *childV,
                          const llvm::SmallPtrSetImpl<const llvm::Value *> &set) -> bool {
    llvm::Value *cv = stripPtrAndIntCasts(childV);
    if (llvm::isa<llvm::ConstantPointerNull>(cv) ||
        (llvm::isa<llvm::Constant>(cv) && llvm::cast<llvm::Constant>(cv)->isNullValue()) ||
        set.count(cv) != 0) {
      return true;
    }
    if (auto *si = llvm::dyn_cast<llvm::SelectInst>(cv)) {
      llvm::Value *tv = stripPtrAndIntCasts(si->getTrueValue());
      llvm::Value *fv = stripPtrAndIntCasts(si->getFalseValue());
      return (llvm::isa<llvm::ConstantPointerNull>(tv) || set.count(tv)) &&
             (llvm::isa<llvm::ConstantPointerNull>(fv) || set.count(fv));
    }
    return false;
  };
  // Coinductive greatest fixed-point closure over `baseOwned` + `internalOffsOut`, handling
  // cyclic loop cursors in `treeInsert` (`x = x.left/right; y = x`) and `fixInsert`
  // (`x = x.parent.parent`) across PHIs, selects, casts, and static entry-block alloca slots.
  auto expandOwnedCoinductive = [&](llvm::SmallPtrSetImpl<const llvm::Value *> &outSet) {
    llvm::SmallPtrSet<const llvm::Value *, 32> cand = baseOwned;
    llvm::DenseSet<std::pair<const llvm::AllocaInst *, uint64_t>> touchedSlots;
    auto slotKey = [](int64_t offV, int64_t szV) -> uint64_t {
      return (static_cast<uint64_t>(offV) << 16) | (static_cast<uint64_t>(szV) & 0xFFFFu);
    };
    auto getStaticAllocaSlot = [&](llvm::Value *ptrV, const llvm::AllocaInst *&aiOut,
                                   int64_t &offOut) -> bool {
      llvm::APInt off(64, 0);
      auto *ai = llvm::dyn_cast<llvm::AllocaInst>(
          ptrV->stripAndAccumulateConstantOffsets(DL, off, true));
      if (!ai || ai->getParent() != &F.getEntryBlock() || !ai->isStaticAlloca()) return false;
      aiOut = ai;
      offOut = off.getSExtValue();
      return offOut >= 0;
    };
    // Phase A: optimistic forward reachability from `baseOwned`.
    bool aGrew = true;
    for (unsigned iter = 0; iter < 16 && aGrew; ++iter) {
      aGrew = false;
      for (auto &BB : F) {
        for (auto &I : BB) {
          if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
            if (st->isVolatile() || st->isAtomic()) continue;
            if (!cand.count(st->getValueOperand()->stripPointerCasts())) continue;
            const llvm::AllocaInst *ai = nullptr;
            int64_t offV = 0;
            if (getStaticAllocaSlot(st->getPointerOperand(), ai, offV)) {
              const int64_t szV =
                  static_cast<int64_t>(DL.getTypeStoreSize(st->getValueOperand()->getType()));
              if (touchedSlots.insert({ai, slotKey(offV, szV)}).second) aGrew = true;
            }
            continue;
          }
          if (cand.count(&I)) continue;
          if (llvm::isa<llvm::BitCastInst>(&I) || llvm::isa<llvm::PtrToIntInst>(&I) ||
              llvm::isa<llvm::IntToPtrInst>(&I)) {
            if (cand.count(I.getOperand(0)->stripPointerCasts())) {
              cand.insert(&I);
              aGrew = true;
            }
          } else if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(&I)) {
            const unsigned ptrIdx = isRfFuelReturnPair(ev->getAggregateOperand()) ? 0u : 1u;
            if (ev->getIndices().size() == 1 && ev->getIndices()[0] == ptrIdx &&
                cand.count(ev->getAggregateOperand()->stripPointerCasts())) {
              cand.insert(ev);
              aGrew = true;
            }
          } else if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
                     ci && ci->getCalledFunction() && ci->arg_size() == 2) {
            llvm::StringRef cn = ci->getCalledFunction()->getName();
            if (isGetRefAccessor(cn)) {
              auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
              if (offC && internalOffsOut.count(offC->getZExtValue()) &&
                  cand.count(stripPtrAndIntCasts(ci->getArgOperand(0)))) {
                cand.insert(ci);
                aGrew = true;
              }
            }
          } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(&I)) {
            if (cand.count(si->getTrueValue()->stripPointerCasts()) ||
                cand.count(si->getFalseValue()->stripPointerCasts())) {
              cand.insert(si);
              aGrew = true;
            }
          } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(&I)) {
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              if (cand.count(pn->getIncomingValue(k)->stripPointerCasts())) {
                cand.insert(pn);
                aGrew = true;
                break;
              }
            }
          } else if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
            if (ld->isVolatile() || ld->isAtomic()) continue;
            const llvm::AllocaInst *ai = nullptr;
            int64_t offV = 0;
            if (getStaticAllocaSlot(ld->getPointerOperand(), ai, offV)) {
              const int64_t szV = static_cast<int64_t>(DL.getTypeStoreSize(ld->getType()));
              if (touchedSlots.count({ai, slotKey(offV, szV)})) {
                cand.insert(ld);
                aGrew = true;
              }
            }
          }
        }
      }
    }
    // Phase B: strictly prune any non-base value failing closure.
    auto stillValid = [&](const llvm::Value *v) -> bool {
      if (baseOwned.count(v)) return true;
      const auto *I = llvm::dyn_cast<llvm::Instruction>(v);
      if (!I) return false;
      if (llvm::isa<llvm::BitCastInst>(I) || llvm::isa<llvm::PtrToIntInst>(I) ||
          llvm::isa<llvm::IntToPtrInst>(I)) {
        return isValueNullOrInSet(I->getOperand(0), cand);
      }
      if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(I)) {
        const unsigned ptrIdx = isRfFuelReturnPair(ev->getAggregateOperand()) ? 0u : 1u;
        return ev->getIndices().size() == 1 && ev->getIndices()[0] == ptrIdx &&
               cand.count(ev->getAggregateOperand()->stripPointerCasts()) != 0;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(I);
          ci && ci->getCalledFunction() && ci->arg_size() == 2) {
        llvm::StringRef cn = ci->getCalledFunction()->getName();
        if (isGetRefAccessor(cn)) {
          auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
          return offC && internalOffsOut.count(offC->getZExtValue()) &&
                 cand.count(stripPtrAndIntCasts(ci->getArgOperand(0))) != 0;
        }
      }
      if (auto *si = llvm::dyn_cast<llvm::SelectInst>(I)) {
        return isValueNullOrInSet(si->getTrueValue(), cand) &&
               isValueNullOrInSet(si->getFalseValue(), cand);
      }
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(I)) {
        if (pn->getNumIncomingValues() == 0) return false;
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          if (!isValueNullOrInSet(pn->getIncomingValue(k), cand)) return false;
        }
        return true;
      }
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(I)) {
        return isLoadFromAllocaSlotStrictlyInSet(const_cast<llvm::LoadInst *>(ld), F, DL, cand);
      }
      return false;
    };
    bool pruned = true;
    while (pruned) {
      pruned = false;
      llvm::SmallVector<const llvm::Value *, 16> toDrop;
      for (const llvm::Value *v : cand) {
        if (!stillValid(v)) toDrop.push_back(v);
      }
      for (const llvm::Value *v : toDrop) {
        cand.erase(v);
        pruned = true;
      }
    }
    outSet.clear();
    for (const llvm::Value *v : cand) outSet.insert(v);
  };
  externalWrittenOffsOut.clear();
  hasDynamicExternalWriteOut = false;
  for (const auto &[sc, _] : subMutCallsOut) {
    if (auto mit = knownMutators.find(sc->getCalledFunction()); mit != knownMutators.end()) {
      for (uint64_t eOff : mit->second.externalWrittenOffs) {
        taintedLocalOffs.insert(eOff);
        externalWrittenOffsOut.insert(eOff);
      }
      if (mit->second.hasDynamicExternalWrite) hasDynamicExternalWriteOut = true;
    }
  }
  bool gfpChanged = true;
  for (unsigned gfpIter = 0; gfpIter < 8 && gfpChanged; ++gfpIter) {
    gfpChanged = false;
    ownedGraph = baseOwned;
    internalOffsOut.clear();
    for (const auto &[sc, _] : subMutCallsOut) {
      if (auto mit = knownMutators.find(sc->getCalledFunction()); mit != knownMutators.end()) {
        for (uint64_t offV : mit->second.internalOffs) {
          if (taintedLocalOffs.count(offV) || hasDynamicExternalWriteOut) return false;
          internalOffsOut.insert(offV);
        }
      }
    }
    if (hasDynamicExternalWriteOut) {
      internalOffsOut.clear();
      expandOwnedCoinductive(ownedGraph);
      break;
    }
    expandOwnedCoinductive(ownedGraph);
    // Collect candidate offsets optimistically across reachable ownedGraph nodes.
    bool offGrew = true;
    for (unsigned iter = 0; iter < 8 && offGrew; ++iter) {
      offGrew = false;
      const size_t prevOffs = internalOffsOut.size();
      for (auto &BB : F) {
        for (auto &I : BB) {
          if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction()) {
            llvm::StringRef cn = ci->getCalledFunction()->getName();
            unsigned pIdx = 0, cIdx = 0;
            if (isObjRefSetter(cn, pIdx, cIdx) && ci->arg_size() == 5) {
              if (!ownedGraph.count(stripPtrAndIntCasts(ci->getArgOperand(pIdx)))) continue;
              if (auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3))) {
                const uint64_t offV = offC->getZExtValue();
                if (!taintedLocalOffs.count(offV)) internalOffsOut.insert(offV);
              }
            }
          } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
            if (!st->getValueOperand()->getType()->isPointerTy()) continue;
            llvm::APInt off(64, 0);
            llvm::Value *base = stripPtrAndIntCasts(
                st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true));
            if (!ownedGraph.count(base)) continue;
            const int64_t offV = off.getSExtValue();
            if (offV >= 8 && offV < 256 && !taintedLocalOffs.count(static_cast<uint64_t>(offV))) {
              internalOffsOut.insert(static_cast<uint64_t>(offV));
            }
          }
        }
      }
      if (internalOffsOut.size() != prevOffs) {
        offGrew = true;
        expandOwnedCoinductive(ownedGraph);
      }
    }
    // Check every write to an assumed-internal offset; taint any offset receiving an external val.
    for (auto &BB : F) {
      for (auto &I : BB) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction()) {
          llvm::StringRef cn = ci->getCalledFunction()->getName();
          unsigned pIdx = 0, cIdx = 0;
          if (isObjRefSetter(cn, pIdx, cIdx) && ci->arg_size() == 5) {
            if (!ownedGraph.count(stripPtrAndIntCasts(ci->getArgOperand(pIdx)))) continue;
            auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
            if (!offC) continue;
            const uint64_t offV = offC->getZExtValue();
            if (internalOffsOut.count(offV) && !isChildInSet(ci->getArgOperand(cIdx), ownedGraph)) {
              taintedLocalOffs.insert(offV);
              gfpChanged = true;
            }
          }
        } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
          if (!st->getValueOperand()->getType()->isPointerTy()) continue;
          llvm::APInt off(64, 0);
          llvm::Value *base = stripPtrAndIntCasts(
              st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true));
          if (!ownedGraph.count(base)) continue;
          const int64_t offV = off.getSExtValue();
          if (offV >= 8 && offV < 256 && internalOffsOut.count(static_cast<uint64_t>(offV)) &&
              !isChildInSet(st->getValueOperand(), ownedGraph)) {
            taintedLocalOffs.insert(static_cast<uint64_t>(offV));
            gfpChanged = true;
          }
        }
      }
    }
  }
  for (uint64_t tOff : taintedLocalOffs) externalWrittenOffsOut.insert(tOff);
  for (auto &BB : F) {
    for (auto &I : BB) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction()) {
        llvm::StringRef cn = ci->getCalledFunction()->getName();
        unsigned pIdx = 0, cIdx = 0;
        if (isObjRefSetter(cn, pIdx, cIdx) && ci->arg_size() == 5) {
          if (!ownedGraph.count(stripPtrAndIntCasts(ci->getArgOperand(pIdx)))) continue;
          if (!isChildInSet(ci->getArgOperand(cIdx), ownedGraph)) {
            if (auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3))) {
              externalWrittenOffsOut.insert(offC->getZExtValue());
            } else {
              hasDynamicExternalWriteOut = true;
            }
          }
        } else if (cn == "tsfg_rt_obj_set_ref" && ci->arg_size() == 4) {
          if (ownedGraph.count(stripPtrAndIntCasts(ci->getArgOperand(1))) &&
              !isChildInSet(ci->getArgOperand(3), ownedGraph)) {
            hasDynamicExternalWriteOut = true;
          }
        }
      } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
        if (!st->getValueOperand()->getType()->isPointerTy()) continue;
        llvm::APInt off(64, 0);
        llvm::Value *base = stripPtrAndIntCasts(
            st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true));
        if (!ownedGraph.count(base)) continue;
        const int64_t offV = off.getSExtValue();
        if (offV >= 8 && !isChildInSet(st->getValueOperand(), ownedGraph)) {
          externalWrittenOffsOut.insert(static_cast<uint64_t>(offV));
        }
      }
    }
  }
  if (hasDynamicExternalWriteOut && !internalOffsOut.empty()) return false;
  if (!verifyOwnedInternalOffsetsPure(F, ownedGraph, internalOffsOut, knownMutators)) return false;

  llvm::SmallPtrSet<llvm::Function *, 8> visiting;
  auto calleeSafe = [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
    if (c == &F && k < 32 && (ownedArgMask & (1u << k)) != 0) {
      retArg = !c->getReturnType()->isVoidTy();
      return true;
    }
    if (auto mit = knownMutators.find(c); mit != knownMutators.end() && k < 32 &&
        (mit->second.ownedArgMask & (1u << k)) != 0) {
      retArg = !c->getReturnType()->isVoidTy();
      return true;
    }
    return isReadOnlyNonEscapingParam(c, k, retArg, visiting, /*traceGetRefLoads=*/true);
  };
  for (const auto &sp : allocsOut) {
    if (valueEscapesFn(sp.ci, F, /*allowReturn=*/true, &ownedGraph, calleeSafe, escapeOut, /*traceGetRefLoads=*/true)) {
      return false;
    }
  }
  for (const auto &[pac, _] : packedAllocsOut) {
    if (valueEscapesFn(pac, F, /*allowReturn=*/true, &ownedGraph, calleeSafe, escapeOut, /*traceGetRefLoads=*/true)) {
      return false;
    }
  }
  for (const auto &[sc, _] : subMutCallsOut) {
    if (valueEscapesFn(sc, F, /*allowReturn=*/true, &ownedGraph, calleeSafe, escapeOut, /*traceGetRefLoads=*/true)) {
      return false;
    }
  }
  auto traceCalleeSafe = [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
    if (c == &F && k < 32 && (ownedArgMask & (1u << k)) != 0) {
      retArg = !c->getReturnType()->isVoidTy();
      return true;
    }
    if (auto mit = knownMutators.find(c); mit != knownMutators.end() && k < 32 &&
        (mit->second.ownedArgMask & (1u << k)) != 0) {
      retArg = !c->getReturnType()->isVoidTy();
      return true;
    }
    return isReadOnlyNonEscapingParam(c, k, retArg, visiting, /*traceGetRefLoads=*/true);
  };
  for (unsigned k = 1; k < 32; ++k) {
    if ((ownedArgMask & (1u << k)) == 0) continue;
    if (valueEscapesFn(F.getArg(k), F, /*allowReturn=*/true, &ownedGraph,
                       traceCalleeSafe, escapeOut, /*traceGetRefLoads=*/true)) {
      return false;
    }
  }
  return true;
}

// Rewrites calls to local non-recursive `ptr`-returning functions whose return value is used
// exclusively by `tsfg_rt_array_len` (optionally through casts and flow-sensitive shadow slots)
// to call a `.len` clone returning `i32` directly — letting returned arrays (`awfy-cd` `fn_45`
// `collisions` + `Collision`s) stay strictly inside the callee's per-frame `RegionArena`.
void rewriteLengthOnlyArrayCallsInModule(llvm::Module &llvmMod) {
  auto *arrLenFn = llvmMod.getFunction("tsfg_rt_array_len");
  if (!arrLenFn || arrLenFn->use_empty()) return;
  llvm::LLVMContext &ctx = llvmMod.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  const llvm::DataLayout &DL = llvmMod.getDataLayout();
  llvm::DenseMap<llvm::Function *, llvm::Function *> lenClones;

  struct LenOnlySite {
    llvm::CallInst *call = nullptr;
    llvm::SmallVector<llvm::CallInst *, 4> lenCalls;
    llvm::SmallVector<llvm::StoreInst *, 4> deadStores;
    llvm::SmallVector<llvm::Instruction *, 8> deadCopyInsts;
  };
  llvm::SmallVector<LenOnlySite, 4> sites;

  auto isBenignSlotHolder = [&](const llvm::AllocaInst *ai) -> bool {
    llvm::SmallVector<const llvm::Value *, 16> pwl{ai};
    llvm::SmallPtrSet<const llvm::Value *, 32> pseen{ai};
    while (!pwl.empty()) {
      const llvm::Value *pv = pwl.pop_back_val();
      for (const llvm::Use &pu : pv->uses()) {
        auto *pui = llvm::dyn_cast<llvm::Instruction>(pu.getUser());
        if (!pui) return false;
        if (llvm::isa<llvm::GetElementPtrInst>(pui) || llvm::isa<llvm::BitCastInst>(pui)) {
          if (pseen.insert(pui).second) pwl.push_back(pui);
          continue;
        }
        if (llvm::isa<llvm::LoadInst>(pui)) continue;
        if (auto *pst = llvm::dyn_cast<llvm::StoreInst>(pui)) {
          if (pst->isVolatile() || pst->isAtomic()) return false;
          if (pu.getOperandNo() == 0) {
            if (isShadowFrameMemStore(pst, DL)) continue;
            return false;
          }
          continue;
        }
        if (auto *pcb = llvm::dyn_cast<llvm::CallBase>(pui); pcb && pcb->getCalledFunction()) {
          llvm::StringRef pcn = pcb->getCalledFunction()->getName();
          if (isBenignShadowOrLifetime(pcn) || pcn.starts_with("llvm.memset.")) continue;
        }
        return false;
      }
    }
    return true;
  };

  auto isBoxedPairTy = [](llvm::Type *t) -> bool {
    auto *st = llvm::dyn_cast<llvm::StructType>(t);
    return st && st->getNumElements() == 2 &&
           st->getElementType(0)->isIntegerTy(64) &&
           st->getElementType(1)->isIntegerTy(64);
  };
  for (llvm::Function &F : llvmMod) {
    if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
    std::unique_ptr<llvm::DominatorTree> fDT;
    auto getDT = [&]() -> llvm::DominatorTree & {
      if (!fDT) fDT = std::make_unique<llvm::DominatorTree>(F);
      return *fDT;
    };
    for (auto &BB : F) {
      for (auto &I : BB) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        if (!ci || !ci->getCalledFunction() || ci->use_empty()) continue;
        llvm::Function *callee = ci->getCalledFunction();
        const bool isPtrRet = callee->getReturnType()->isPointerTy();
        const bool isPairRet = !isPtrRet && isBoxedPairTy(callee->getReturnType());
        if (callee == &F || callee->isDeclaration() || callee->empty() ||
            !callee->hasLocalLinkage() || callee->isVarArg() ||
            (!isPtrRet && !isPairRet) ||
            callee->arg_size() == 0 || !callee->getArg(0)->getType()->isPointerTy() ||
            callee->getName().ends_with(".len")) {
          continue;
        }
        // Only consider callees that contain at least one array allocation.
        bool hasArrAlloc = false;
        bool isSelfRec = false;
        for (auto &CBB : *callee) {
          for (auto &CI : CBB) {
            if (auto *cc = llvm::dyn_cast<llvm::CallInst>(&CI); cc && cc->getCalledFunction()) {
              if (cc->getCalledFunction() == callee) { isSelfRec = true; break; }
              llvm::StringRef cn = cc->getCalledFunction()->getName();
              if (cn == "tsfg_rt_alloc_packed_array" || cn == "tsfg_rt_alloc_array") {
                hasArrAlloc = true;
              }
            }
          }
          if (isSelfRec) break;
        }
        if (isSelfRec || !hasArrAlloc) continue;
        // Verify every non-null return value of `callee` traces exclusively to unaliased fresh
        // local array allocations inside `callee` so hoisting `array_len` cannot cross mutations.
        {
          llvm::SmallPtrSet<llvm::Function *, 8> cvis;
          auto cSafe = [&](llvm::Function *cf, unsigned k, bool &retArg) -> bool {
            return isReadOnlyNonEscapingParam(cf, k, retArg, cvis, /*traceGetRefLoads=*/true);
          };
          std::function<bool(llvm::Value *, llvm::SmallPtrSetImpl<const llvm::Value *> &)> isFreshArrRet =
              [&](llvm::Value *rv, llvm::SmallPtrSetImpl<const llvm::Value *> &vset) -> bool {
            if (!rv || !vset.insert(rv).second) return true;
            if (llvm::isa<llvm::ConstantPointerNull>(rv) || llvm::isa<llvm::UndefValue>(rv) ||
                llvm::isa<llvm::ConstantAggregateZero>(rv)) {
              return true;
            }
            if (auto *ci0 = llvm::dyn_cast<llvm::ConstantInt>(rv)) return ci0->isZero();
            if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(rv)) return isFreshArrRet(bc->getOperand(0), vset);
            if (auto *p2i = llvm::dyn_cast<llvm::PtrToIntInst>(rv)) return isFreshArrRet(p2i->getOperand(0), vset);
            if (auto *i2p = llvm::dyn_cast<llvm::IntToPtrInst>(rv)) return isFreshArrRet(i2p->getOperand(0), vset);
            if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(rv)) {
              if (cs->getType()->getNumElements() == 2) {
                return isFreshArrRet(cs->getAggregateElement(1u), vset);
              }
              return false;
            }
            if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(rv)) {
              if (iv->getIndices().size() == 1 && iv->getIndices()[0] == 1u) {
                return isFreshArrRet(iv->getInsertedValueOperand(), vset);
              }
              if (iv->getIndices().size() == 1 && iv->getIndices()[0] == 0u) {
                return isFreshArrRet(iv->getAggregateOperand(), vset);
              }
              return isFreshArrRet(iv->getAggregateOperand(), vset);
            }
            if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(rv)) {
              if (ev->getIndices().size() == 1 && ev->getIndices()[0] == 1u) {
                return isFreshArrRet(ev->getAggregateOperand(), vset);
              }
              return false;
            }
            if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(rv)) {
              if (ld->isVolatile() || ld->isAtomic()) return false;
              int64_t ldOff = 0;
              auto *ai = llvm::dyn_cast<llvm::AllocaInst>(
                  resolveConstOffsetBase(ld->getPointerOperand(), DL, ldOff));
              if (!ai || ai->getFunction() != callee || !isBenignSlotHolder(ai)) return false;
              const int64_t ldSz = static_cast<int64_t>(DL.getTypeStoreSize(ld->getType()));
              llvm::SmallVector<const llvm::Value *, 16> pwl{ai};
              llvm::SmallPtrSet<const llvm::Value *, 32> pseen{ai};
              while (!pwl.empty()) {
                const llvm::Value *pv = pwl.pop_back_val();
                for (const llvm::Use &pu : pv->uses()) {
                  auto *pui = llvm::dyn_cast<llvm::Instruction>(pu.getUser());
                  if (!pui) return false;
                  if (llvm::isa<llvm::GetElementPtrInst>(pui) || llvm::isa<llvm::BitCastInst>(pui)) {
                    if (pseen.insert(pui).second) pwl.push_back(pui);
                    continue;
                  }
                  if (llvm::isa<llvm::PHINode>(pui) || llvm::isa<llvm::SelectInst>(pui)) {
                    int64_t tmpOff = 0;
                    if (resolveConstOffsetBase(pui, DL, tmpOff) == ai) {
                      if (pseen.insert(pui).second) pwl.push_back(pui);
                      continue;
                    }
                  }
                  if (auto *pst = llvm::dyn_cast<llvm::StoreInst>(pui)) {
                    if (pu.getOperandNo() != 1) continue;
                    int64_t stOff = 0;
                    if (resolveConstOffsetBase(pst->getPointerOperand(), DL, stOff) != ai) {
                      return false;
                    }
                    const int64_t stSz = static_cast<int64_t>(DL.getTypeStoreSize(pst->getValueOperand()->getType()));
                    if (stOff + stSz <= ldOff || ldOff + ldSz <= stOff) continue;
                    if (!canStoreReachLoad(pst, ld, ai, ldOff, ldSz, DL)) continue;
                    if (stOff != ldOff || stSz != ldSz) return false;
                    if (!isFreshArrRet(pst->getValueOperand(), vset)) return false;
                    continue;
                  }
                  if (auto *pcb = llvm::dyn_cast<llvm::CallBase>(pui)) {
                    if (isDisjointCallUseOfAllocaSlot(pcb, pu.getOperandNo(), ai, ldOff, ldSz,
                                                      DL)) {
                      continue;
                    }
                    return false;
                  }
                }
              }
              return true;
            }
            if (auto *si = llvm::dyn_cast<llvm::SelectInst>(rv)) {
              return isFreshArrRet(si->getTrueValue(), vset) && isFreshArrRet(si->getFalseValue(), vset);
            }
            if (auto *pn = llvm::dyn_cast<llvm::PHINode>(rv)) {
              for (unsigned pi = 0; pi < pn->getNumIncomingValues(); ++pi) {
                if (!isFreshArrRet(pn->getIncomingValue(pi), vset)) return false;
              }
              return true;
            }
            if (auto *ac = llvm::dyn_cast<llvm::CallInst>(rv); ac && ac->getCalledFunction()) {
              llvm::StringRef acn = ac->getCalledFunction()->getName();
              if (acn == "tsfg_rt_alloc_packed_array" || acn == "tsfg_rt_alloc_array") {
                return !valueEscapesFn(ac, *callee, /*allowReturn=*/true, nullptr, cSafe, nullptr,
                                       /*traceGetRefLoads=*/true);
              }
            }
            return false;
          };
          bool allFreshRet = true;
          for (auto &CBB : *callee) {
            if (auto *cri = llvm::dyn_cast<llvm::ReturnInst>(CBB.getTerminator())) {
              llvm::Value *rv = cri->getReturnValue();
              if (!rv) { allFreshRet = false; break; }
              llvm::SmallPtrSet<const llvm::Value *, 16> vset;
              if (!isFreshArrRet(rv, vset)) { allFreshRet = false; break; }
            }
          }
          if (!allFreshRet) continue;
        }

        LenOnlySite site;
        site.call = ci;
        llvm::SmallVector<llvm::Value *, 16> wl;
        llvm::SmallPtrSet<const llvm::Value *, 32> seen;
        bool ok = true;
        if (isPtrRet) {
          wl.push_back(ci);
          seen.insert(ci);
        } else {
          // For `{i64 tag_and_status, i64 payload}`, ignore idx 0 (tag/status) and trace only idx 1.
          for (llvm::Use &u : ci->uses()) {
            auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(u.getUser());
            if (!ev || ev->getIndices().size() != 1) { ok = false; break; }
            if (ev->getIndices()[0] == 0u) continue;
            if (ev->getIndices()[0] == 1u) {
              if (seen.insert(ev).second) wl.push_back(ev);
              continue;
            }
            ok = false;
            break;
          }
        }
        while (!wl.empty() && ok) {
          llvm::Value *v = wl.pop_back_val();
          for (llvm::Use &u : v->uses()) {
            auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
            if (!ui) { ok = false; break; }
            if (llvm::isa<llvm::BitCastInst>(ui) || llvm::isa<llvm::PtrToIntInst>(ui) ||
                llvm::isa<llvm::IntToPtrInst>(ui)) {
              site.deadCopyInsts.push_back(ui);
              if (seen.insert(ui).second) wl.push_back(ui);
              continue;
            }
            if (auto *lc = llvm::dyn_cast<llvm::CallInst>(ui);
                lc && lc->getCalledFunction() == arrLenFn && lc->arg_size() == 1 &&
                u.getOperandNo() == 0) {
              if (seen.insert(lc).second) site.lenCalls.push_back(lc);
              continue;
            }
            if (auto *st = llvm::dyn_cast<llvm::StoreInst>(ui);
                st && !st->isVolatile() && !st->isAtomic() && u.getOperandNo() == 0) {
              int64_t sOff = 0;
              auto *ai = llvm::dyn_cast<llvm::AllocaInst>(
                  resolveConstOffsetBase(st->getPointerOperand(), DL, sOff));
              if (!ai || ai->getParent() != &F.getEntryBlock() || !ai->isStaticAlloca() ||
                  !isBenignSlotHolder(ai)) {
                ok = false;
                break;
              }
              const int64_t sSz = static_cast<int64_t>(DL.getTypeStoreSize(st->getValueOperand()->getType()));
              site.deadStores.push_back(st);
              // Collect reaching loads of this exact slot and verify single-def dominance.
              llvm::SmallVector<llvm::LoadInst *, 8> slotLoads;
              llvm::SmallVector<llvm::StoreInst *, 8> slotStores;
              llvm::SmallVector<llvm::Value *, 16> pwl{ai};
              llvm::SmallPtrSet<const llvm::Value *, 32> pseen{ai};
              while (!pwl.empty() && ok) {
                llvm::Value *pv = pwl.pop_back_val();
                for (llvm::Use &pu : pv->uses()) {
                  auto *pui = llvm::dyn_cast<llvm::Instruction>(pu.getUser());
                  if (llvm::isa<llvm::GetElementPtrInst>(pui) || llvm::isa<llvm::BitCastInst>(pui)) {
                    if (pseen.insert(pui).second) pwl.push_back(pui);
                    continue;
                  }
                  if (llvm::isa<llvm::PHINode>(pui) || llvm::isa<llvm::SelectInst>(pui)) {
                    int64_t tmpOff = 0;
                    if (resolveConstOffsetBase(pui, DL, tmpOff) == ai) {
                      if (pseen.insert(pui).second) pwl.push_back(pui);
                      continue;
                    }
                  }
                  if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(pui)) {
                    slotLoads.push_back(ld);
                  } else if (auto *ost = llvm::dyn_cast<llvm::StoreInst>(pui);
                             ost && pu.getOperandNo() == 1) {
                    slotStores.push_back(ost);
                  }
                }
              }
              llvm::DominatorTree &DT = getDT();
              for (llvm::LoadInst *ld : slotLoads) {
                int64_t lOff = 0;
                resolveConstOffsetBase(ld->getPointerOperand(), DL, lOff);
                const int64_t lSz = static_cast<int64_t>(DL.getTypeStoreSize(ld->getType()));
                if (lOff + lSz <= sOff || sOff + sSz <= lOff) continue;
                if (!canStoreReachLoad(st, ld, ai, sOff, sSz, DL)) continue;
                if (lOff != sOff || lSz != sSz || !DT.dominates(st, ld)) { ok = false; break; }
                for (llvm::StoreInst *ost : slotStores) {
                  if (ost == st) continue;
                  int64_t oOff = 0;
                  resolveConstOffsetBase(ost->getPointerOperand(), DL, oOff);
                  const int64_t oSz = static_cast<int64_t>(DL.getTypeStoreSize(ost->getValueOperand()->getType()));
                  if (oOff + oSz <= lOff || lOff + lSz <= oOff) continue;
                  if (canStoreReachLoad(ost, ld, ai, lOff, lSz, DL)) { ok = false; break; }
                }
                if (!ok) break;
                site.deadCopyInsts.push_back(ld);
                if (seen.insert(ld).second) wl.push_back(ld);
              }
              continue;
            }
            ok = false;
            break;
          }
        }
        if (ok && !site.lenCalls.empty()) {
          llvm::DominatorTree &DT = getDT();
          for (llvm::CallInst *lc : site.lenCalls) {
            if (!DT.dominates(site.call, lc)) { ok = false; break; }
          }
        }
        if (ok && !site.lenCalls.empty()) sites.push_back(std::move(site));
      }
    }
  }

  for (auto &site : sites) {
    llvm::Function *origCallee = site.call->getCalledFunction();
    const bool isPairRet = isBoxedPairTy(origCallee->getReturnType());
    llvm::Function *lenF = nullptr;
    if (auto it = lenClones.find(origCallee); it != lenClones.end()) {
      lenF = it->second;
    } else {
      llvm::SmallVector<llvm::Type *, 8> pTys;
      for (auto &a : origCallee->args()) pTys.push_back(a.getType());
      llvm::Type *retTy = isPairRet ? origCallee->getReturnType() : static_cast<llvm::Type *>(i32Ty);
      auto *fTy = llvm::FunctionType::get(retTy, pTys, false);
      lenF = llvm::Function::Create(fTy, llvm::GlobalValue::InternalLinkage,
                                    origCallee->getName() + ".len", &llvmMod);
      lenF->copyAttributesFrom(origCallee);
      lenF->setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
      lenF->removeRetAttr(llvm::Attribute::NonNull);
      llvm::ValueToValueMapTy vmap;
      auto ai = lenF->arg_begin();
      for (auto &origA : origCallee->args()) {
        ai->setName(origA.getName());
        vmap[&origA] = &*ai;
        ++ai;
      }
      llvm::SmallVector<llvm::ReturnInst *, 4> rets;
      llvm::CloneFunctionInto(lenF, origCallee, vmap,
                              llvm::CloneFunctionChangeType::LocalChangesOnly, rets);
      auto *i64Ty = llvm::Type::getInt64Ty(ctx);
      for (llvm::ReturnInst *ri : rets) {
        llvm::Value *rv = ri->getReturnValue();
        llvm::IRBuilder<> rb(ri);
        if (isPairRet) {
          llvm::Value *rv0 = rb.CreateExtractValue(rv, 0);
          llvm::Value *rv1 = rb.CreateExtractValue(rv, 1);
          // Preserve rv0 verbatim; only dereference rv1 on normal returns (`rv0 >> 32 == 0`) with
          // TAG_ARRAY (7), TAG_REF (5), or dead-tag-cleared 0 and non-null rv1.
          llvm::Value *statusHi = rb.CreateLShr(rv0, rb.getInt64(32));
          llvm::Value *tag16 = rb.CreateAnd(rv0, rb.getInt64(0xFFFFULL));
          llvm::Value *isArrTag = rb.CreateOr(
              rb.CreateOr(rb.CreateICmpEQ(tag16, rb.getInt64(7ULL)),
                          rb.CreateICmpEQ(tag16, rb.getInt64(5ULL))),
              rb.CreateICmpEQ(tag16, rb.getInt64(0ULL)));
          llvm::Value *canRead = rb.CreateAnd(
              rb.CreateAnd(rb.CreateICmpEQ(statusHi, rb.getInt64(0ULL)), isArrTag),
              rb.CreateICmpNE(rv1, rb.getInt64(0ULL)));
          llvm::BasicBlock *curBB = ri->getParent();
          llvm::BasicBlock *readBB = llvm::BasicBlock::Create(ctx, "len.read", lenF);
          llvm::BasicBlock *retBB = llvm::BasicBlock::Create(ctx, "len.ret", lenF);
          rb.CreateCondBr(canRead, readBB, retBB);
          llvm::IRBuilder<> rdb(readBB);
          llvm::Value *lenV = rdb.CreateCall(arrLenFn, {rdb.CreateIntToPtr(rv1, ptrTy)});
          rdb.CreateBr(retBB);
          llvm::IRBuilder<> rtb(retBB);
          llvm::PHINode *lenPhi = rtb.CreatePHI(i32Ty, 2, "len.phi");
          lenPhi->addIncoming(rtb.getInt32(0), curBB);
          lenPhi->addIncoming(lenV, readBB);
          llvm::Value *agg = llvm::UndefValue::get(retTy);
          agg = rtb.CreateInsertValue(agg, rv0, 0);
          agg = rtb.CreateInsertValue(agg, rtb.CreateZExt(lenPhi, i64Ty), 1);
          rtb.CreateRet(agg);
        } else {
          llvm::Value *ptrV = rv->getType()->isPointerTy() ? rv : rb.CreateIntToPtr(rv, ptrTy);
          llvm::Value *lenV = rb.CreateCall(arrLenFn, {ptrV});
          rb.CreateRet(lenV);
        }
        ri->eraseFromParent();
      }
      if (llvm::verifyFunction(*lenF, &llvm::errs())) {
        lenF->eraseFromParent();
        continue;
      }
      lenClones[origCallee] = lenF;
    }

    llvm::SmallVector<llvm::Value *, 8> args;
    for (llvm::Value *a : site.call->args()) args.push_back(a);
    llvm::IRBuilder<> cb(site.call);
    auto *lenCall = cb.CreateCall(lenF, args);
    lenCall->setCallingConv(site.call->getCallingConv());
    if (isPairRet) {
      llvm::Value *lenI32 = nullptr;
      llvm::SmallVector<llvm::ExtractValueInst *, 4> ev0s;
      for (llvm::Use &u : site.call->uses()) {
        auto *ev = llvm::cast<llvm::ExtractValueInst>(u.getUser());
        if (ev->getIndices()[0] == 0u) ev0s.push_back(ev);
      }
      for (llvm::ExtractValueInst *ev0 : ev0s) {
        llvm::IRBuilder<> eb(ev0);
        llvm::Value *newEv0 = eb.CreateExtractValue(lenCall, 0);
        ev0->replaceAllUsesWith(newEv0);
        ev0->eraseFromParent();
      }
      for (llvm::CallInst *lc : site.lenCalls) {
        if (!lenI32) {
          llvm::IRBuilder<> lb(lenCall->getNextNode());
          lenI32 = lb.CreateTrunc(lb.CreateExtractValue(lenCall, 1), i32Ty);
        }
        lc->replaceAllUsesWith(lenI32);
        lc->eraseFromParent();
      }
      for (llvm::StoreInst *ds : site.deadStores) {
        llvm::IRBuilder<> sb(ds);
        sb.CreateStore(llvm::Constant::getNullValue(ds->getValueOperand()->getType()),
                       ds->getPointerOperand());
        ds->eraseFromParent();
      }
      for (int i = static_cast<int>(site.deadCopyInsts.size()) - 1; i >= 0; --i) {
        llvm::Instruction *di = site.deadCopyInsts[i];
        if (di->use_empty()) di->eraseFromParent();
      }
      // Remove now-dead `extractvalue(site.call, 1)` instructions.
      llvm::SmallVector<llvm::Instruction *, 4> ev1s;
      for (llvm::Use &u : site.call->uses()) ev1s.push_back(llvm::cast<llvm::Instruction>(u.getUser()));
      for (llvm::Instruction *ev1 : ev1s) {
        if (ev1->use_empty()) ev1->eraseFromParent();
      }
      if (site.call->use_empty()) site.call->eraseFromParent();
    } else {
      for (llvm::CallInst *lc : site.lenCalls) {
        lc->replaceAllUsesWith(lenCall);
        lc->eraseFromParent();
      }
      for (llvm::StoreInst *ds : site.deadStores) {
        llvm::IRBuilder<> sb(ds);
        sb.CreateStore(llvm::Constant::getNullValue(ds->getValueOperand()->getType()),
                       ds->getPointerOperand());
        ds->eraseFromParent();
      }
      for (int i = static_cast<int>(site.deadCopyInsts.size()) - 1; i >= 0; --i) {
        llvm::Instruction *di = site.deadCopyInsts[i];
        if (di->use_empty()) di->eraseFromParent();
      }
      if (site.call->use_empty()) site.call->eraseFromParent();
    }
  }
}

void runRegionArenaAndPerceusPass(llvm::Module &llvmMod, const char *targetCpu,
                                  const char *defaultFeatures) {
  auto *origAlloc = llvmMod.getFunction("__tsfg_rt_alloc_compact_obj");
  auto *origPackedArr = llvmMod.getFunction("tsfg_rt_alloc_packed_array");
  auto *origArr = llvmMod.getFunction("tsfg_rt_alloc_array");
  const bool hasCompact = (origAlloc && !origAlloc->use_empty());
  const bool hasPackedArr = (origPackedArr && !origPackedArr->use_empty()) ||
                            (origArr && !origArr->use_empty());
  if (!hasCompact && !hasPackedArr) return;

  // Wave 2A: Fold monomorphic `@value` defensive-clone type_ids, then inline pure-scalar children.
  if (hasCompact) {
    foldConstValueBoxAllocTidsInModule(llvmMod);
    tryInlinePureScalarChildValueBoxesInModule(llvmMod);
  }
  rewriteLengthOnlyArrayCallsInModule(llvmMod);

  origAlloc = llvmMod.getFunction("__tsfg_rt_alloc_compact_obj");
  origPackedArr = llvmMod.getFunction("tsfg_rt_alloc_packed_array");
  origArr = llvmMod.getFunction("tsfg_rt_alloc_array");
  if ((!origAlloc || origAlloc->use_empty()) &&
      (!origPackedArr || origPackedArr->use_empty()) &&
      (!origArr || origArr->use_empty())) {
    return;
  }

  llvm::LLVMContext &ctx = llvmMod.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto regionAllocSlowFn = llvmMod.getOrInsertFunction(
      "tsfg_rt_region_alloc_obj", llvm::FunctionType::get(ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty}, false));
  auto regionPackedArrSlowFn = llvmMod.getOrInsertFunction(
      "tsfg_rt_region_alloc_packed_array", llvm::FunctionType::get(ptrTy, {ptrTy, i32Ty}, false));
  auto regionArrSlowFn = llvmMod.getOrInsertFunction(
      "tsfg_rt_region_alloc_array", llvm::FunctionType::get(ptrTy, {ptrTy, i32Ty}, false));
  auto regionRewindSlowFn = llvmMod.getOrInsertFunction(
      "tsfg_rt_region_rewind", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, ptrTy}, false));
  auto reuseSlowFn = llvmMod.getOrInsertFunction(
      "tsfg_rt_reuse_compact8",
      llvm::FunctionType::get(ptrTy, {ptrTy, ptrTy, i64Ty, i32Ty, i32Ty}, false));

  // 0. Perceus immediate dead-slot reuse for same-BB CompactObj8 pairs before Region rewriting.
  const llvm::DataLayout &DL = llvmMod.getDataLayout();
  for (llvm::Function &F : llvmMod) {
    if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
    llvm::SmallPtrSet<llvm::Function *, 8> visiting;
    auto calleeSafe = [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
      return isReadOnlyNonEscapingParam(c, k, retArg, visiting);
    };
    for (unsigned pRound = 0; pRound < 16 && tryPerceusCompact8ReuseInFn(F, DL, calleeSafe, reuseSlowFn); ++pRound) {}
  }

  // 1a. Discover Receiver-Owned Region Mutators BEFORE factories so factories like
  //     `reduceCollisionSet` (`fn_7`) can clone `recurseVoxel` (`fn_4.reg_m24`) cleanly.
  llvm::DenseMap<llvm::Function *, MutatorInfo> mutatorOwnedArg;
  llvm::DenseMap<llvm::Function *, llvm::Function *> mutatorClones;
  llvm::DenseMap<llvm::Function *, llvm::Function *> factoryClones;
  llvm::SmallPtrSet<llvm::Function *, 16> factorySet;
  bool mutGrew = true;
  for (unsigned round = 0; round < 6 && mutGrew; ++round) {
    mutGrew = false;
    for (llvm::Function &F : llvmMod) {
      if (mutatorOwnedArg.count(&F) || F.getName().ends_with(".reg") ||
          F.getName().contains(".reg_m")) {
        continue;
      }
      const unsigned maxArg = std::min<unsigned>(F.arg_size(), 8u);
      bool matched = false;
      llvm::SmallVector<uint32_t, 16> candMasks;
      for (unsigned ai = 1; ai < maxArg; ++ai) {
        llvm::Type *aTy = F.getArg(ai)->getType();
        if (!aTy->isPointerTy() && !aTy->isIntegerTy(64)) continue;
        candMasks.push_back(1u << ai);
      }
      for (unsigned ai = 1; ai < maxArg; ++ai) {
        llvm::Type *aTy = F.getArg(ai)->getType();
        if (!aTy->isPointerTy() && !aTy->isIntegerTy(64)) continue;
        for (unsigned aj = ai + 1; aj < maxArg; ++aj) {
          llvm::Type *bTy = F.getArg(aj)->getType();
          if (!bTy->isPointerTy() && !bTy->isIntegerTy(64)) continue;
          candMasks.push_back((1u << ai) | (1u << aj));
        }
      }
      for (uint32_t initMask : candMasks) {
        if (matched) break;
        uint32_t mask = initMask;
        for (unsigned expand = 0; expand < 2; ++expand) {
          llvm::SmallVector<RegionAllocSpec, 8> mAllocs;
          llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> mPackedAllocs;
          llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> mSubCalls;
          llvm::SmallDenseSet<uint64_t, 8> mInternalOffs;
          llvm::SmallDenseSet<uint64_t, 8> mExternalOffs;
          bool mHasDynExt = false;
          llvm::SmallVector<llvm::Value *, 4> escVals;
          if (isReceiverOwnedRegionMutator(F, mask, mutatorOwnedArg, mAllocs, mPackedAllocs,
                                           mSubCalls, mInternalOffs, mExternalOffs, mHasDynExt,
                                           &escVals)) {
            mutatorOwnedArg[&F] = MutatorInfo{mask, std::move(mInternalOffs),
                                              std::move(mExternalOffs), mHasDynExt};
            mutGrew = true;
            matched = true;
            break;
          }
          uint32_t addBits = 0;
          if (!escVals.empty()) {
            for (unsigned b = 1; b < maxArg; ++b) {
              if ((mask & (1u << b)) != 0) continue;
              llvm::Type *bTy = F.getArg(b)->getType();
              if (!bTy->isPointerTy() && !bTy->isIntegerTy(64)) continue;
              llvm::SmallPtrSet<const llvm::Value *, 16> bSet;
              bSet.insert(F.getArg(b));
              expandSafeParentsThroughLocalAllocas(F, bSet);
              for (llvm::Value *ev : escVals) {
                if (bSet.count(stripPtrAndIntCasts(ev))) {
                  addBits |= (1u << b);
                  break;
                }
              }
            }
          }
          if ((addBits & ~mask) == 0) break;
          mask |= addBits;
        }
      }
    }
  }

  // 1b. Discover Region-Safe Recursive/Leaf Factories via fixed-point (handles `.rf` / `.nofuel` /
  //     `.orig_u64max` clones calling each other and known mutators on fresh local objects).
  auto getMutatorMask = [&](llvm::Function *c) -> uint32_t {
    auto it = mutatorOwnedArg.find(c);
    return it != mutatorOwnedArg.end() ? it->second.ownedArgMask : 0u;
  };
  bool facGrew = true;
  for (unsigned round = 0; round < 6 && facGrew; ++round) {
    facGrew = false;
    for (llvm::Function &F : llvmMod) {
      if (factorySet.count(&F) || mutatorOwnedArg.count(&F) ||
          F.getName().ends_with(".reg") || F.getName().contains(".reg_m")) {
        continue;
      }
      auto verifyMutOffs = [&](llvm::Function *mc,
                               const llvm::SmallPtrSetImpl<const llvm::Value *> &fvals) -> bool {
        auto it = mutatorOwnedArg.find(mc);
        return it != mutatorOwnedArg.end() &&
               verifyOwnedInternalOffsetsPure(F, fvals, it->second.internalOffs, mutatorOwnedArg);
      };
      auto collectMutExtOffs = [&](llvm::Function *cal, llvm::SmallDenseSet<uint64_t, 8> &tainted,
                                   bool &taintAll) {
        auto it = mutatorOwnedArg.find(cal);
        if (it == mutatorOwnedArg.end()) return;
        for (uint64_t eo : it->second.externalWrittenOffs) tainted.insert(eo);
        if (it->second.hasDynamicExternalWrite) taintAll = true;
      };
      llvm::SmallVector<RegionAllocSpec, 8> allocs;
      llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> packedAllocs;
      llvm::SmallVector<llvm::CallInst *, 4> subCalls;
      if (isRegionSafeFactory(F, factorySet, getMutatorMask, verifyMutOffs, collectMutExtOffs,
                              allocs, packedAllocs, subCalls)) {
        factorySet.insert(&F);
        facGrew = true;
      }
    }
  }

  std::function<llvm::Function *(llvm::Function *)> getOrCloneMutator;
  std::function<llvm::Function *(llvm::Function *)> getOrCloneFactory =
      [&](llvm::Function *origF) -> llvm::Function * {
    auto it = factoryClones.find(origF);
    if (it != factoryClones.end()) return it->second;
    llvm::ValueToValueMapTy vmap;
    llvm::Function *cloneF = llvm::CloneFunction(origF, vmap);
    cloneF->setName(origF->getName() + ".reg");
    cloneF->setLinkage(llvm::GlobalValue::InternalLinkage);
    cloneF->setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
    factoryClones[origF] = cloneF; // register early for mutual/self recursion
    llvm::SmallVector<RegionAllocSpec, 8> cAllocs;
    llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> cPackedAllocs;
    llvm::SmallVector<llvm::CallInst *, 4> cSubCalls;
    llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> cPendingMuts;
    llvm::SmallPtrSet<const llvm::Value *, 32> cFactoryVals;
    for (auto &BB : *cloneF) {
      for (auto &I : BB) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction()) {
          llvm::Function *cal = ci->getCalledFunction();
          if (cal->getName() == "__tsfg_rt_alloc_compact_obj") {
            RegionAllocSpec sp;
            if (parseConstCompactAlloc(ci, sp)) { cAllocs.push_back(sp); cFactoryVals.insert(ci); }
          } else if (cal->getName() == "tsfg_rt_alloc_packed_array" ||
                     cal->getName() == "tsfg_rt_alloc_array") {
            uint32_t paKind = 0;
            if (parseConstPackedArrayAlloc(ci, paKind)) {
              cPackedAllocs.push_back({ci, paKind});
              cFactoryVals.insert(ci);
            }
          } else if (cal == origF || factorySet.count(cal)) {
            cSubCalls.push_back(ci);
            cFactoryVals.insert(ci);
          } else if (uint32_t mm = getMutatorMask(cal); mm != 0) {
            if (ci->arg_size() > 0 && ci->getArgOperand(0) == cloneF->getArg(0)) {
              cPendingMuts.push_back({ci, mm});
            }
          }
        }
      }
    }
    if (!cPendingMuts.empty()) {
      expandSafeParentsThroughLocalAllocas(*cloneF, cFactoryVals);
      for (auto &[mci, mm] : cPendingMuts) {
        bool allIn = true;
        for (unsigned k = 1; k < 32; ++k) {
          if ((mm & (1u << k)) == 0) continue;
          if (mci->arg_size() <= k ||
              !cFactoryVals.count(stripPtrAndIntCasts(mci->getArgOperand(k)))) {
            allIn = false;
            break;
          }
        }
        if (allIn) {
          if (llvm::Function *regM = getOrCloneMutator(mci->getCalledFunction())) {
            mci->setCalledFunction(regM);
          }
        }
      }
    }
    for (llvm::CallInst *sc : cSubCalls) {
      llvm::Function *cal = sc->getCalledFunction();
      if (cal == origF) {
        sc->setCalledFunction(cloneF);
      } else if (llvm::Function *subReg = getOrCloneFactory(cal)) {
        sc->setCalledFunction(subReg);
      }
    }
    for (const auto &[pac, paKind] : cPackedAllocs) {
      llvm::IRBuilder<> irb(pac);
      llvm::Value *regPtr = emitInlineRegionPackedArrayCall(
          llvmMod, irb, paKind, cloneF->getArg(0), targetCpu, defaultFeatures,
          regionPackedArrSlowFn, regionArrSlowFn);
      pac->replaceAllUsesWith(regPtr);
      pac->eraseFromParent();
    }
    for (const auto &sp : cAllocs) {
      llvm::IRBuilder<> irb(sp.ci);
      llvm::Value *regPtr = emitInlineRegionAllocCall(llvmMod, irb, sp, cloneF->getArg(0),
                                                      targetCpu, defaultFeatures,
                                                      regionAllocSlowFn);
      sp.ci->replaceAllUsesWith(regPtr);
      sp.ci->eraseFromParent();
    }
    if (llvm::verifyFunction(*cloneF, &llvm::errs())) {
      factoryClones.erase(origF);
      cloneF->eraseFromParent();
      return nullptr;
    }
    return cloneF;
  };

  getOrCloneMutator =
      [&](llvm::Function *origF) -> llvm::Function * {
    auto it = mutatorClones.find(origF);
    if (it != mutatorClones.end()) return it->second;
    auto mit = mutatorOwnedArg.find(origF);
    if (mit == mutatorOwnedArg.end()) return nullptr;
    const uint32_t ownedMask = mit->second.ownedArgMask;
    llvm::ValueToValueMapTy vmap;
    llvm::Function *cloneF = llvm::CloneFunction(origF, vmap);
    cloneF->setName(origF->getName() + ".reg_m" + std::to_string(ownedMask));
    cloneF->setLinkage(llvm::GlobalValue::InternalLinkage);
    cloneF->setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
    mutatorClones[origF] = cloneF; // register early for self-recursion

    llvm::SmallPtrSet<const llvm::Value *, 32> cOwnedGraph;
    llvm::DenseMap<unsigned, llvm::SmallPtrSet<const llvm::Value *, 16>> cOwnedArgSets;
    for (unsigned k = 1; k < 32; ++k) {
      if ((ownedMask & (1u << k)) == 0) continue;
      cOwnedGraph.insert(cloneF->getArg(k));
      cOwnedArgSets[k].insert(cloneF->getArg(k));
      expandSafeParentsThroughLocalAllocas(*cloneF, cOwnedArgSets[k]);
    }
    llvm::SmallVector<RegionAllocSpec, 8> cAllocs;
    llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> cPackedAllocs;
    llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> cSubCalls;
    llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 4> cPendingSubs;
    for (auto &BB : *cloneF) {
      for (auto &I : BB) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        if (!ci || !ci->getCalledFunction()) continue;
        llvm::Function *cal = ci->getCalledFunction();
        if (cal->getName() == "__tsfg_rt_alloc_compact_obj") {
          RegionAllocSpec sp;
          if (parseConstCompactAlloc(ci, sp)) { cAllocs.push_back(sp); cOwnedGraph.insert(ci); }
        } else if (cal->getName() == "tsfg_rt_alloc_packed_array" ||
                   cal->getName() == "tsfg_rt_alloc_array") {
          uint32_t paKind = 0;
          if (parseConstPackedArrayAlloc(ci, paKind)) { cPackedAllocs.push_back({ci, paKind}); cOwnedGraph.insert(ci); }
        } else if (cal == origF) {
          bool allMatch = true;
          for (unsigned k = 1; k < 32; ++k) {
            if ((ownedMask & (1u << k)) == 0) continue;
            if (ci->arg_size() <= k ||
                !cOwnedArgSets[k].count(stripPtrAndIntCasts(ci->getArgOperand(k)))) {
              allMatch = false;
              break;
            }
          }
          if (allMatch) cSubCalls.push_back({ci, ownedMask});
        } else if (auto smit = mutatorOwnedArg.find(cal); smit != mutatorOwnedArg.end()) {
          if (ci->getArgOperand(0) == cloneF->getArg(0)) {
            cPendingSubs.push_back({ci, smit->second.ownedArgMask});
          }
        }
      }
    }
    if (!cPendingSubs.empty()) {
      expandSafeParentsThroughLocalAllocas(*cloneF, cOwnedGraph);
      for (auto &[ci, smask] : cPendingSubs) {
        bool allMatch = true;
        for (unsigned k = 1; k < 32; ++k) {
          if ((smask & (1u << k)) == 0) continue;
          if (ci->arg_size() <= k || !cOwnedGraph.count(stripPtrAndIntCasts(ci->getArgOperand(k)))) {
            allMatch = false;
            break;
          }
        }
        if (allMatch) cSubCalls.push_back({ci, smask});
      }
    }
    for (auto &[sc, _] : cSubCalls) {
      llvm::Function *subCal = sc->getCalledFunction();
      if (subCal == origF) {
        sc->setCalledFunction(cloneF);
      } else if (llvm::Function *subReg = getOrCloneMutator(subCal)) {
        sc->setCalledFunction(subReg);
      }
    }
    for (const auto &[pac, paKind] : cPackedAllocs) {
      llvm::IRBuilder<> irb(pac);
      llvm::Value *regPtr = emitInlineRegionPackedArrayCall(
          llvmMod, irb, paKind, cloneF->getArg(0), targetCpu, defaultFeatures,
          regionPackedArrSlowFn, regionArrSlowFn);
      pac->replaceAllUsesWith(regPtr);
      pac->eraseFromParent();
    }
    for (const auto &sp : cAllocs) {
      llvm::IRBuilder<> irb(sp.ci);
      llvm::Value *regPtr = emitInlineRegionAllocCall(llvmMod, irb, sp, cloneF->getArg(0),
                                                      targetCpu, defaultFeatures,
                                                      regionAllocSlowFn);
      sp.ci->replaceAllUsesWith(regPtr);
      sp.ci->eraseFromParent();
    }
    if (llvm::verifyFunction(*cloneF, &llvm::errs())) {
      mutatorClones.erase(origF);
      cloneF->eraseFromParent();
      return nullptr;
    }
    return cloneF;
  };

  // 2. Rewrite non-escaping factory calls and frame-local allocations in caller functions.
  //    Prefer tight same-BB enter/rewind (reclaims per loop iteration in e.g. clbg-binary-trees!),
  //    otherwise wrap the function frame (after entry allocas, at every ret after pop_shadow_frame).
  llvm::SmallVector<llvm::Function *, 32> callerWorklist;
  for (llvm::Function &F : llvmMod) {
    if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
    if (F.arg_size() == 0 || !F.getArg(0)->getType()->isPointerTy()) continue;
    if (F.getName().ends_with(".reg")) continue;
    callerWorklist.push_back(&F);
  }

  for (llvm::Function *FP : callerWorklist) {
    llvm::Function &F = *FP;
    llvm::SmallPtrSet<const llvm::Value *, 16> nonEscapingLocal;
    llvm::SmallVector<llvm::CallInst *, 8> fnScopeFactoryCalls;
    llvm::SmallVector<RegionAllocSpec, 8> fnScopeLocalAllocs;
    llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 8> fnScopePackedArrays;
    struct SameBBItem {
      llvm::Instruction *allocOrCall = nullptr;
      uint8_t kind = 0; // 0 = compact alloc, 1 = factory call, 2 = packed array
      RegionAllocSpec spec{};
      uint32_t elemKind = 0;
    };
    struct SameBBScope {
      llvm::BasicBlock *bb = nullptr;
      llvm::Instruction *firstEnter = nullptr;
      llvm::Instruction *lastUse = nullptr;
      llvm::SmallVector<std::pair<llvm::Value *, llvm::Type *>, 4> shadowStores;
      llvm::SmallVector<SameBBItem, 4> items;
    };
    llvm::SmallVector<SameBBScope, 8> sameBBScopes;

    llvm::SmallPtrSet<llvm::Function *, 8> visiting;
    std::function<bool(llvm::Function *, unsigned, bool &)> readOnlyTraceCalleeSafe =
        [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
          return isReadOnlyNonEscapingParam(c, k, retArg, visiting, /*traceGetRefLoads=*/true);
        };
    std::function<bool(llvm::Function *, unsigned, bool &)> readOnlyLeafCalleeSafe =
        [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
          return isReadOnlyNonEscapingParam(c, k, retArg, visiting, /*traceGetRefLoads=*/false);
        };
    auto calleeSafe = [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
      if (auto mit = mutatorOwnedArg.find(c); mit != mutatorOwnedArg.end() && k < 32 &&
          (mit->second.ownedArgMask & (1u << k)) != 0) {
        retArg = !c->getReturnType()->isVoidTy();
        return true;
      }
      return isReadOnlyNonEscapingParam(c, k, retArg, visiting, /*traceGetRefLoads=*/true);
    };

    // Tier 1: Greatest fixed-point local non-escaping graph discovery so earlier allocations
    // (`motions`, `allReduced` in `handleNewFrame.len`) see refs stored into later local allocations.
    llvm::SmallVector<llvm::CallInst *, 8> directLocalCandidates;
    for (auto &BB : F) {
      for (auto &I : BB) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        if (!ci || !ci->getCalledFunction() || ci->arg_size() == 0 ||
            ci->getArgOperand(0) != F.getArg(0)) {
          continue;
        }
        llvm::Function *callee = ci->getCalledFunction();
        uint32_t tmpKind = 0;
        RegionAllocSpec tmpSpec;
        if (factorySet.count(callee) && callee != &F) {
          nonEscapingLocal.insert(ci);
        } else if (parseConstPackedArrayAlloc(ci, tmpKind) ||
                   (callee->getName() == "__tsfg_rt_alloc_compact_obj" &&
                    parseConstCompactAlloc(ci, tmpSpec))) {
          nonEscapingLocal.insert(ci);
          directLocalCandidates.push_back(ci);
        }
      }
    }
    auto collectLocalMutExtOffs = [&](llvm::Function *cal, llvm::SmallDenseSet<uint64_t, 8> &tainted,
                                      bool &taintAll) {
      auto it = mutatorOwnedArg.find(cal);
      if (it == mutatorOwnedArg.end()) return;
      for (uint64_t eo : it->second.externalWrittenOffs) tainted.insert(eo);
      if (it->second.hasDynamicExternalWrite) taintAll = true;
    };
    bool localPruned = true;
    while (localPruned && !nonEscapingLocal.empty()) {
      localPruned = false;
      llvm::SmallPtrSet<const llvm::Value *, 32> expandedLocal;
      for (const llvm::Value *lv : nonEscapingLocal) expandedLocal.insert(lv);
      expandSafeParentsWithPureInternalRefs(F, expandedLocal, collectLocalMutExtOffs);
      llvm::SmallVector<const llvm::Value *, 16> toDrop;
      for (const llvm::Value *cv : nonEscapingLocal) {
        auto *candCi = llvm::cast<llvm::CallInst>(const_cast<llvm::Value *>(cv));
        if (valueEscapesFn(candCi, F, /*allowReturn=*/false, &expandedLocal, calleeSafe,
                           nullptr, /*traceGetRefLoads=*/true)) {
          toDrop.push_back(cv);
        }
      }
      for (const llvm::Value *dv : toDrop) {
        nonEscapingLocal.erase(dv);
        localPruned = true;
      }
    }

    // Tier 2: Non-factory leaf scratch containers (e.g., `todo: Constraint[]` in `makePlan` /
    // `addPropagate`) that never receive any region-allocated pointers (`safeParents = nullptr`,
    // excluded from `nonEscapingLocal` / `ownedLocal` for `.reg_m*` mutators).
    llvm::SmallPtrSet<const llvm::Value *, 16> leafScratchLocal;
    for (llvm::CallInst *candCi : directLocalCandidates) {
      if (nonEscapingLocal.count(candCi)) continue;
      if (!valueEscapesFn(candCi, F, /*allowReturn=*/false, /*safeParents=*/nullptr,
                          readOnlyLeafCalleeSafe, nullptr, /*traceGetRefLoads=*/false)) {
        leafScratchLocal.insert(candCi);
      }
    }

    for (auto &BB : F) {
      llvm::SmallVector<SameBBScope, 4> bbRaw;
      for (auto &I : BB) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        if (!ci || !ci->getCalledFunction()) continue;
        llvm::Function *callee = ci->getCalledFunction();
        if (factorySet.count(callee) && callee != &F) {
          if (nonEscapingLocal.count(ci)) {
            llvm::Instruction *lastU = nullptr;
            llvm::SmallVector<std::pair<llvm::Value *, llvm::Type *>, 4> shStores;
            if (canScopeInSameBasicBlock(ci, &BB, DL, readOnlyTraceCalleeSafe, lastU, shStores,
                                         /*traceInternalRefs=*/true)) {
              SameBBScope sc;
              sc.bb = &BB;
              sc.firstEnter = ci;
              sc.lastUse = lastU;
              sc.shadowStores = std::move(shStores);
              sc.items.push_back({ci, 1, {}, 0});
              bbRaw.push_back(std::move(sc));
            } else {
              fnScopeFactoryCalls.push_back(ci);
            }
          }
          continue;
        }
        uint32_t paKind = 0;
        if (parseConstPackedArrayAlloc(ci, paKind)) {
          const bool inGraph = nonEscapingLocal.count(ci) != 0;
          const bool inLeaf = !inGraph && leafScratchLocal.count(ci) != 0;
          if (inGraph || inLeaf) {
            llvm::Instruction *lastU = nullptr;
            llvm::SmallVector<std::pair<llvm::Value *, llvm::Type *>, 4> shStores;
            if (canScopeInSameBasicBlock(
                    ci, &BB, DL, inGraph ? readOnlyTraceCalleeSafe : readOnlyLeafCalleeSafe,
                    lastU, shStores, /*traceInternalRefs=*/inGraph)) {
              SameBBScope sc;
              sc.bb = &BB;
              sc.firstEnter = ci;
              sc.lastUse = lastU;
              sc.shadowStores = std::move(shStores);
              sc.items.push_back({ci, 2, {}, paKind});
              bbRaw.push_back(std::move(sc));
            } else {
              fnScopePackedArrays.push_back({ci, paKind});
            }
          }
          continue;
        }
        if (callee->getName() == "__tsfg_rt_alloc_compact_obj") {
          RegionAllocSpec sp;
          if (parseConstCompactAlloc(ci, sp)) {
            const bool inGraph = nonEscapingLocal.count(ci) != 0;
            const bool inLeaf = !inGraph && leafScratchLocal.count(ci) != 0;
            if (inGraph || inLeaf) {
              llvm::Instruction *lastU = nullptr;
              llvm::SmallVector<std::pair<llvm::Value *, llvm::Type *>, 4> shStores;
              if (canScopeInSameBasicBlock(
                      ci, &BB, DL, inGraph ? readOnlyTraceCalleeSafe : readOnlyLeafCalleeSafe,
                      lastU, shStores, /*traceInternalRefs=*/inGraph)) {
                SameBBScope sc;
                sc.bb = &BB;
                sc.firstEnter = ci;
                sc.lastUse = lastU;
                sc.shadowStores = std::move(shStores);
                sc.items.push_back({ci, 0, sp, 0});
                bbRaw.push_back(std::move(sc));
              } else {
                fnScopeLocalAllocs.push_back(sp);
              }
            }
          }
        }
      }
      // Merge overlapping intervals within the same BB into strictly disjoint LIFO scopes.
      for (auto &sc : bbRaw) {
        if (!sameBBScopes.empty() && sameBBScopes.back().bb == &BB &&
            !sameBBScopes.back().lastUse->comesBefore(sc.firstEnter)) {
          auto &prev = sameBBScopes.back();
          if (prev.lastUse->comesBefore(sc.lastUse)) prev.lastUse = sc.lastUse;
          for (auto &ss : sc.shadowStores) {
            if (llvm::find_if(prev.shadowStores, [&](const auto &p) { return p.first == ss.first; }) ==
                prev.shadowStores.end()) {
              prev.shadowStores.push_back(ss);
            }
          }
          for (auto &it : sc.items) prev.items.push_back(it);
        } else {
          sameBBScopes.push_back(std::move(sc));
        }
      }
    }

    // Apply disjoint same-BB scopes in reverse order so BB splits never invalidate earlier pointers.
    for (auto it = sameBBScopes.rbegin(); it != sameBBScopes.rend(); ++it) {
      llvm::Instruction *enterBefore = it->firstEnter;
      llvm::Instruction *rwBefore = it->lastUse->getNextNode();
      if (!rwBefore) continue;
      bool anyItemRewritten = false;
      for (auto &item : it->items) {
        if (item.kind == 1) {
          auto *fc = llvm::cast<llvm::CallInst>(item.allocOrCall);
          llvm::Function *regF = getOrCloneFactory(fc->getCalledFunction());
          if (!regF) continue;
          fc->setCalledFunction(regF);
          anyItemRewritten = true;
        } else if (item.kind == 2) {
          auto *pac = llvm::cast<llvm::CallInst>(item.allocOrCall);
          llvm::IRBuilder<> irb(pac);
          llvm::Value *regPtr = emitInlineRegionPackedArrayCall(
              llvmMod, irb, item.elemKind, F.getArg(0), targetCpu, defaultFeatures,
              regionPackedArrSlowFn, regionArrSlowFn);
          if (enterBefore == pac) {
            enterBefore = llvm::cast<llvm::Instruction>(regPtr);
          }
          pac->replaceAllUsesWith(regPtr);
          pac->eraseFromParent();
          anyItemRewritten = true;
        } else {
          llvm::IRBuilder<> irb(item.spec.ci);
          llvm::Value *regPtr = emitInlineRegionAllocCall(llvmMod, irb, item.spec, F.getArg(0),
                                                          targetCpu, defaultFeatures,
                                                          regionAllocSlowFn);
          if (enterBefore == item.spec.ci) {
            enterBefore = llvm::cast<llvm::Instruction>(regPtr);
          }
          item.spec.ci->replaceAllUsesWith(regPtr);
          item.spec.ci->eraseFromParent();
          anyItemRewritten = true;
        }
      }
      if (!anyItemRewritten) continue;
      // Zero any stack/shadow-frame slots written inside this scope before rewinding the region.
      if (!it->shadowStores.empty()) {
        llvm::IRBuilder<> zb(rwBefore);
        for (const auto &[sp, vTy] : it->shadowStores) {
          zb.CreateStore(llvm::Constant::getNullValue(vTy), sp);
        }
      }
      llvm::Instruction *rwArr[1] = {rwBefore};
      emitRegionEnterAndRewinds(llvmMod, F, F.getArg(0), enterBefore, rwArr, regionRewindSlowFn);
    }

    if (fnScopeFactoryCalls.empty() && fnScopeLocalAllocs.empty() && fnScopePackedArrays.empty()) {
      continue;
    }

    // Collect every return instruction in F (after tsfg_rt_pop_shadow_frame so GC never sees dead region refs).
    // Also redirect any receiver-owned mutator calls whose `ownedArg` is a proven non-escaping
    // local region object in `F` AND none of its transitive `get_ref` payload loads escape `F`
    // (prevents dangling pointers to region-allocated children pushed into returned arrays).
    auto traceCalleeSafe = [&](llvm::Function *c, unsigned k, bool &retArg) -> bool {
      if (auto mit = mutatorOwnedArg.find(c); mit != mutatorOwnedArg.end() && k < 32 &&
          (mit->second.ownedArgMask & (1u << k)) != 0) {
        retArg = !c->getReturnType()->isVoidTy();
        return true;
      }
      return isReadOnlyNonEscapingParam(c, k, retArg, visiting, /*traceGetRefLoads=*/true);
    };
    llvm::SmallVector<std::pair<llvm::CallInst *, llvm::Function *>, 8> fnMutatorCalls;
    if (!mutatorOwnedArg.empty() && !nonEscapingLocal.empty()) {
      llvm::SmallPtrSet<const llvm::Value *, 32> ownedLocal;
      for (const llvm::Value *lv : nonEscapingLocal) ownedLocal.insert(lv);
      expandSafeParentsThroughLocalAllocas(F, ownedLocal);
      for (auto &BB : F) {
        for (auto &I : BB) {
          auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
          if (!ci || !ci->getCalledFunction()) continue;
          auto mit = mutatorOwnedArg.find(ci->getCalledFunction());
          if (mit == mutatorOwnedArg.end()) continue;
          if (ci->getArgOperand(0) != F.getArg(0)) continue;
          bool allSafe = true;
          for (unsigned k = 1; k < 32; ++k) {
            if ((mit->second.ownedArgMask & (1u << k)) == 0) continue;
            if (ci->arg_size() <= k) { allSafe = false; break; }
            llvm::Value *ownedArgV = stripPtrAndIntCasts(ci->getArgOperand(k));
            if (!ownedLocal.count(ownedArgV) ||
                valueEscapesFn(ownedArgV, F, /*allowReturn=*/false, &ownedLocal,
                               traceCalleeSafe, nullptr, /*traceGetRefLoads=*/true)) {
              allSafe = false;
              break;
            }
          }
          if (allSafe &&
              verifyOwnedInternalOffsetsPure(F, ownedLocal, mit->second.internalOffs,
                                             mutatorOwnedArg) &&
              (ci->getType()->isVoidTy() ||
               !valueEscapesFn(ci, F, /*allowReturn=*/false, &ownedLocal,
                               traceCalleeSafe, nullptr, /*traceGetRefLoads=*/true))) {
            fnMutatorCalls.push_back({ci, ci->getCalledFunction()});
          }
        }
      }
    }

    llvm::SmallVector<llvm::Instruction *, 4> retInsts;
    for (auto &BB : F) {
      if (auto *ret = llvm::dyn_cast<llvm::ReturnInst>(BB.getTerminator())) {
        retInsts.push_back(ret);
      }
    }
    if (retInsts.empty()) continue;

    // Profitability gate for whole-function RegionArena frames: pinning `savedCur/End/Mrk`
    // across an entire function costs 3 callee-saved regs + enter/rewind overhead, so only
    // wrap whole frames when they invoke a recursive/multi-node factory, a receiver-owned
    // region mutator, or >= 4 local allocations. (Tight same-BB scopes remain unrestricted.)
    bool hasRecursiveFactory = false;
    for (llvm::CallInst *fc : fnScopeFactoryCalls) {
      llvm::Function *cal = fc->getCalledFunction();
      for (auto &CBB : *cal) {
        for (auto &CI : CBB) {
          if (auto *sc = llvm::dyn_cast<llvm::CallInst>(&CI); sc && sc->getCalledFunction()) {
            llvm::Function *scCal = sc->getCalledFunction();
            if (scCal == cal || factorySet.count(scCal)) {
              hasRecursiveFactory = true;
              break;
            }
          }
        }
        if (hasRecursiveFactory) break;
      }
      if (hasRecursiveFactory) break;
    }
    if (fnMutatorCalls.empty() && !hasRecursiveFactory &&
        fnScopePackedArrays.empty() && fnScopeLocalAllocs.size() < 4) {
      continue;
    }

    bool anyRewritten = false;
    for (auto &[mc, origMut] : fnMutatorCalls) {
      if (llvm::Function *regM = getOrCloneMutator(origMut)) {
        mc->setCalledFunction(regM);
        anyRewritten = true;
      }
    }
    for (llvm::CallInst *fc : fnScopeFactoryCalls) {
      if (llvm::Function *regF = getOrCloneFactory(fc->getCalledFunction())) {
        fc->setCalledFunction(regF);
        anyRewritten = true;
      }
    }
    for (const auto &[pac, paKind] : fnScopePackedArrays) {
      llvm::IRBuilder<> irb(pac);
      llvm::Value *regPtr = emitInlineRegionPackedArrayCall(
          llvmMod, irb, paKind, F.getArg(0), targetCpu, defaultFeatures,
          regionPackedArrSlowFn, regionArrSlowFn);
      pac->replaceAllUsesWith(regPtr);
      pac->eraseFromParent();
      anyRewritten = true;
    }
    for (const auto &sp : fnScopeLocalAllocs) {
      llvm::IRBuilder<> irb(sp.ci);
      llvm::Value *regPtr = emitInlineRegionAllocCall(llvmMod, irb, sp, F.getArg(0),
                                                      targetCpu, defaultFeatures,
                                                      regionAllocSlowFn);
      sp.ci->replaceAllUsesWith(regPtr);
      sp.ci->eraseFromParent();
      anyRewritten = true;
    }
    if (anyRewritten) {
      emitRegionEnterAndRewinds(llvmMod, F, F.getArg(0),
                                &*F.getEntryBlock().getFirstNonPHIOrDbgOrAlloca(),
                                retInsts, regionRewindSlowFn);
    }
  }
}

} // namespace aot
} // namespace tsfg::unified
