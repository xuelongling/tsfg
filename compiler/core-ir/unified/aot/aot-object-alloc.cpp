// SPDX-License-Identifier: MIT
// Unified AOT Object/Value-Box Allocation (`object_lit`, `new`) & Mixed-Tier VM/AOT Split
// (`isFunctionVmTier`, Caller-Tier Monomorphization, and thin cross-tier AOT call stubs).
#include "aot-module-ctx.h"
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

} // namespace aot
} // namespace tsfg::unified
