// SPDX-License-Identifier: MIT
#include "aot-loop-simd.h"
#include "aot-module-ctx.h"
#include "mlir/Conversion/ArithToLLVM/ArithToLLVM.h"
#include "mlir/Conversion/ControlFlowToLLVM/ControlFlowToLLVM.h"
#include "mlir/Conversion/FuncToLLVM/ConvertFuncToLLVM.h"
#include "mlir/Conversion/LLVMCommon/ConversionTarget.h"
#include "mlir/Conversion/LLVMCommon/TypeConverter.h"
#include "mlir/Conversion/ReconcileUnrealizedCasts/ReconcileUnrealizedCasts.h"
#include "mlir/Conversion/SCFToControlFlow/SCFToControlFlow.h"
#include "mlir/Dialect/LLVMIR/Transforms/InlinerInterfaceImpl.h"
#include "mlir/IR/DialectRegistry.h"
#include "mlir/IR/Verifier.h"
#include "mlir/Pass/PassManager.h"
#include "mlir/Target/LLVMIR/Dialect/Builtin/BuiltinToLLVMIRTranslation.h"
#include "mlir/Target/LLVMIR/Dialect/LLVMIR/LLVMToLLVMIRTranslation.h"
#include "mlir/Target/LLVMIR/Export.h"
#include "mlir/Transforms/DialectConversion.h"
#include "mlir/Transforms/Passes.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "c-abi/aot-entry-emit.h"
#include "llvm/IR/Verifier.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Target/TargetOptions.h"
#include "llvm/TargetParser/Triple.h"
#include <mutex>

namespace tsfg::unified::aot {

namespace {

void ensureAotX86TargetInitialized() {
  tsfg::unified::cabi::ensureLlvmX86TargetsInitialized();
}

} // namespace

void MlirModuleBuilder::emitBootstrapAndExportWrappers() {
  mlir::OpBuilder::InsertionGuard g(b);
  b.setInsertionPointToEnd(module->getBody());

  const bool hasMixedTier = std::any_of(vmTierFnMask.begin(), vmTierFnMask.end(), [](bool v) { return v; });
  std::set<uint32_t> ltoExposedSet;
  if (opts.aotProfile == AotProfile::ReleaseLto && !isPartialEmit && !hasMixedTier) {
    for (const auto &[expName, targetId] : prog.exports) {
      (void)expName;
      auto fit = prog.fnIndexById.find(targetId);
      if (fit != prog.fnIndexById.end()) ltoExposedSet.insert(static_cast<uint32_t>(fit->second));
    }
    for (const auto &initId : prog.initOrder) {
      auto fit = prog.fnIndexById.find(initId);
      if (fit != prog.fnIndexById.end() && !prog.functions[fit->second].body.empty()) {
        ltoExposedSet.insert(static_cast<uint32_t>(fit->second));
      }
    }
    for (uint32_t esc : escapedFnIndices) ltoExposedSet.insert(esc);
    for (size_t i = 0; i < prog.functions.size(); ++i) {
      if (prog.functions[i].kind == "ecs_system" || prog.functions[i].ecsSystem.has_value()) {
        ltoExposedSet.insert(static_cast<uint32_t>(i));
      }
    }
  }
  auto shouldExposeInDispatchTables = [&](uint32_t fidx) -> bool {
    if (opts.aotProfile == AotProfile::ReleaseLto && !isPartialEmit && !hasMixedTier) {
      return ltoExposedSet.count(fidx) != 0;
    }
    return true;
  };

  const bool isStaticMod = !opts.staticModulePrefix.empty();
  const std::string &P = opts.staticModulePrefix;
  const std::string bootSym = isStaticMod ? (P + "bootstrap") : std::string("tsfg_aot_bootstrap");
  const std::string cntSym = isStaticMod ? (P + "fn_count") : std::string("tsfg_hot_module_fn_count");
  const std::string getSym = isStaticMod ? (P + "get_fn") : std::string("tsfg_hot_module_get_fn");

  {
    // 1. Emit `tsfg_aot_bootstrap(ptr eng)` (or `<P>bootstrap`): register compiled functions in the
    //    engine's FunctionCell hot-dispatch table (`tsfg_rt_register_hot_native`), THEN run `prog.initOrder`!
    auto bootTy = b.getFunctionType({ptrTy}, {i32Ty});
    auto bootFn = mlir::func::FuncOp::create(b, loc, bootSym, bootTy);
    auto *blk = bootFn.addEntryBlock();
    b.setInsertionPointToStart(blk);
    mlir::Value eng = blk->getArgument(0);
    for (size_t i = 0; i < prog.functions.size(); ++i) {
      const uint32_t fidx = static_cast<uint32_t>(i);
      if (!shouldEmitFn(fidx) || !shouldExposeInDispatchTables(fidx)) continue;
      const auto &hf = prog.functions[i];
      auto it = fnSymById.find(hf.id);
      if (it == fnSymById.end()) continue;
      const std::string &regSym =
          (patchRedirectPlan.enabled && patchRedirectPlan.stubSymByFnIdx.count(fidx))
              ? patchRedirectPlan.stubSymByFnIdx.at(fidx)
              : it->second;
      auto fnAddrOp = TsfgFnAddrOp::create(b, loc, mlir::TypeRange{ptrTy}, mlir::ValueRange{});
      fnAddrOp->setAttr("target_sym", b.getStringAttr(regSym));
      callRet("tsfg_rt_register_hot_native", i32Ty,
              {eng, cI32(static_cast<int32_t>(i)), fnAddrOp->getResult(0)});
    }
    auto tmpOut = mlir::LLVM::AllocaOp::create(b, loc, ptrTy, tsfgValTy, cI32(1), 16);
    for (const auto &initId : prog.initOrder) {
      auto fit = prog.fnIndexById.find(initId);
      if (fit != prog.fnIndexById.end() && prog.functions[fit->second].body.empty()) continue;
      auto it = fnSymById.find(initId);
      if (it == fnSymById.end()) continue;
      mlir::Value st;
      if (fit != prog.fnIndexById.end() && !shouldEmitFn(static_cast<uint32_t>(fit->second))) {
        auto callOp = TsfgCallHotOp::create(
            b, loc, mlir::TypeRange{i32Ty},
            mlir::ValueRange{eng, cNullPtr(), cNullPtr(), cI32(0), tmpOut});
        callOp->setAttr("fn_id", b.getI32IntegerAttr(static_cast<int32_t>(fit->second)));
        callOp->setAttr("target_sym", b.getStringAttr(it->second));
        st = callOp->getResult(0);
      } else {
        st = callFuncRet(it->second, i32Ty, {eng, cNullPtr(), cNullPtr(), cI32(0), tmpOut});
      }
      auto bad = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ne, st, cI32(0));
      auto *abortB = new mlir::Block();
      auto *nextB = new mlir::Block();
      bootFn.getBody().push_back(abortB);
      bootFn.getBody().push_back(nextB);
      mlir::cf::CondBranchOp::create(b, loc, bad, abortB, nextB);
      b.setInsertionPointToStart(abortB);
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{st});
      b.setInsertionPointToStart(nextB);
    }
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI32(0)});

    // 2. Emit stable `TsfgHotNativeFn` aliases (`tsfg_hot_<exportName>` or `<P>export_<exportName>`)
    //    for emitted & VM-stub exported CPU functions!
    for (const auto &[expName, targetId] : prog.exports) {
      auto fit = prog.fnIndexById.find(targetId);
      if (fit == prog.fnIndexById.end()) continue;
      const uint32_t fidx = static_cast<uint32_t>(fit->second);
      if (!shouldEmitFn(fidx) && !(isVmTierFn(fidx) && !isPartialEmit)) continue;
      auto it = fnSymById.find(targetId);
      if (it == fnSymById.end()) continue;
      std::string aliasSym = isStaticMod ? (P + "export_" + sanitizeSym(expName))
                                         : ("tsfg_hot_" + sanitizeSym(expName));
      if (aliasSym == it->second || module->lookupSymbol(aliasSym)) continue;
      b.setInsertionPointToEnd(module->getBody());
      auto hotTy = b.getFunctionType({ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, {i32Ty});
      auto hotFn = mlir::func::FuncOp::create(b, loc, aliasSym, hotTy);
      if (patchRedirectPlan.enabled && patchRedirectPlan.exportSymToSlot.count(aliasSym)) {
        hotFn.setNoInline(true);
        hotFn->setAttr("tsfg.no_inline_boundary", b.getUnitAttr());
      }
      auto *hb = hotFn.addEntryBlock();
      b.setInsertionPointToStart(hb);
      auto rv = callFuncRet(it->second, i32Ty,
                            {hb->getArgument(0), hb->getArgument(1), hb->getArgument(2),
                             hb->getArgument(3), hb->getArgument(4)});
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{rv});
    }

    // Ensure every PatchRedirectTable boundary stub (including non-exported `@system` fns) exists in MLIR.
    if (patchRedirectPlan.enabled) {
      for (const auto &slot : patchRedirectPlan.slots) {
        if (module->lookupSymbol(slot.stubSym)) continue;
        b.setInsertionPointToEnd(module->getBody());
        auto hotTy = b.getFunctionType({ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, {i32Ty});
        auto stubFn = mlir::func::FuncOp::create(b, loc, slot.stubSym, hotTy);
        stubFn.setNoInline(true);
        stubFn->setAttr("tsfg.no_inline_boundary", b.getUnitAttr());
        auto *sb = stubFn.addEntryBlock();
        b.setInsertionPointToStart(sb);
        auto rv = callFuncRet(slot.origFnSym, i32Ty,
                              {sb->getArgument(0), sb->getArgument(1), sb->getArgument(2),
                               sb->getArgument(3), sb->getArgument(4)});
        mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{rv});
      }
    }

    // 3. Emit `tsfg_hot_module_fn_count() -> i32` and `tsfg_hot_module_get_fn(i32 idx) -> ptr`
    //    (or `<P>fn_count` / `<P>get_fn` in static-module mode).
    {
      b.setInsertionPointToEnd(module->getBody());
      auto cntTy = b.getFunctionType({}, {i32Ty});
      auto cntFn = mlir::func::FuncOp::create(b, loc, cntSym, cntTy);
      auto *cb = cntFn.addEntryBlock();
      b.setInsertionPointToStart(cb);
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI32(static_cast<int32_t>(prog.functions.size()))});
    }
    {
      b.setInsertionPointToEnd(module->getBody());
      auto getTy = b.getFunctionType({i32Ty}, {ptrTy});
      auto getFn = mlir::func::FuncOp::create(b, loc, getSym, getTy);
      auto *entry = getFn.addEntryBlock();
      auto *defBlk = new mlir::Block();
      getFn.getBody().push_back(defBlk);
      llvm::SmallVector<int32_t, 64> caseVals;
      llvm::SmallVector<mlir::Block *, 64> caseBlks;
      llvm::SmallVector<mlir::ValueRange, 64> caseOperands;
      for (size_t i = 0; i < prog.functions.size(); ++i) {
        const uint32_t fidx = static_cast<uint32_t>(i);
        if (!shouldEmitFn(fidx) || !shouldExposeInDispatchTables(fidx)) continue;
        const auto &hf = prog.functions[i];
        auto it = fnSymById.find(hf.id);
        if (it == fnSymById.end()) continue;
        const std::string &regSym =
            (patchRedirectPlan.enabled && patchRedirectPlan.stubSymByFnIdx.count(fidx))
                ? patchRedirectPlan.stubSymByFnIdx.at(fidx)
                : it->second;
        auto *caseBlk = new mlir::Block();
        getFn.getBody().push_back(caseBlk);
        b.setInsertionPointToStart(caseBlk);
        auto fnAddrOp = TsfgFnAddrOp::create(b, loc, mlir::TypeRange{ptrTy}, mlir::ValueRange{});
        fnAddrOp->setAttr("target_sym", b.getStringAttr(regSym));
        mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{fnAddrOp->getResult(0)});
        caseVals.push_back(static_cast<int32_t>(i));
        caseBlks.push_back(caseBlk);
        caseOperands.push_back(mlir::ValueRange{});
      }
      b.setInsertionPointToStart(defBlk);
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cNullPtr()});
      b.setInsertionPointToStart(entry);
      mlir::cf::SwitchOp::create(b, loc, entry->getArgument(0), defBlk, mlir::ValueRange{},
                                 caseVals, caseBlks, caseOperands);
    }
  }
}

// Lower all `tsfg.*` domain dialect ops into LLVM runtime calls right before LLVM conversion!
void MlirModuleBuilder::lowerTsfgDomainOps() {
  const bool isStaticMod = !opts.staticModulePrefix.empty();
  llvm::SmallVector<mlir::Operation *, 64> toErase;
  module->walk([&](mlir::Operation *op) {
    if (auto fuel = llvm::dyn_cast<TsfgFuelOp>(op)) {
      b.setInsertionPoint(fuel);
      int32_t cost = 1;
      if (auto ca = fuel->getAttrOfType<mlir::IntegerAttr>("cost")) cost = static_cast<int32_t>(ca.getInt());
      mlir::Value res;
      {
        res = callRet("tsfg_rt_fuel_step", i32Ty, {fuel->getOperand(0), cI32(cost)});
      }
      fuel->getResult(0).replaceAllUsesWith(res);
      toErase.push_back(op);
    } else if (auto sp = llvm::dyn_cast<TsfgSafepointOp>(op)) {
      b.setInsertionPoint(sp);
      callVoid("tsfg_rt_gc_safepoint", {sp->getOperand(0)});
      toErase.push_back(op);
    } else if (auto hot = llvm::dyn_cast<TsfgCallHotOp>(op)) {
      b.setInsertionPoint(hot);
      int32_t fnId = 0;
      if (auto fa = hot->getAttrOfType<mlir::IntegerAttr>("fn_id")) fnId = static_cast<int32_t>(fa.getInt());
      mlir::Value res;
      if (isStaticMod && fnId >= 0 && static_cast<size_t>(fnId) < prog.functions.size() &&
          shouldEmitFn(static_cast<uint32_t>(fnId)) && !isVmTierFn(static_cast<uint32_t>(fnId))) {
        const uint32_t ufn = static_cast<uint32_t>(fnId);
        const std::string &targetSym =
            (patchRedirectPlan.enabled && patchRedirectPlan.stubSymByFnIdx.count(ufn))
                ? patchRedirectPlan.stubSymByFnIdx.at(ufn)
                : fnSymById[prog.functions[ufn].id];
        auto fnAddrOp = TsfgFnAddrOp::create(b, loc, mlir::TypeRange{ptrTy}, mlir::ValueRange{});
        fnAddrOp->setAttr("target_sym", b.getStringAttr(targetSym));
        res = callRet("tsfg_rt_call_hot_local", i32Ty,
                      {hot->getOperand(0), fnAddrOp->getResult(0), hot->getOperand(1),
                       hot->getOperand(2), hot->getOperand(3), hot->getOperand(4)});
      } else {
        res = callRet("tsfg_rt_call_hot", i32Ty,
                      {hot->getOperand(0), cI32(fnId), hot->getOperand(1),
                       hot->getOperand(2), hot->getOperand(3), hot->getOperand(4)});
      }
      hot->getResult(0).replaceAllUsesWith(res);
      toErase.push_back(op);
    } else if (llvm::isa<TsfgBorrowBeginOp>(op) || llvm::isa<TsfgBorrowEndOp>(op) ||
               llvm::isa<TsfgParallelForOp>(op)) {
      toErase.push_back(op);
    }
  });
  for (auto *op : toErase) op->erase();
}

bool MlirModuleBuilder::run(AotEmitResult &out) {
  if (totalGlobals > 65535u) {
    error = "[unified-aot-globals] module global slot count " + std::to_string(totalGlobals) +
            " exceeds 16-bit limit (65535)";
    return false;
  }
  if (!computeEmitFnMask()) return false;
  escapedFnIndices = computeEscapedFnIndices(prog);
  patchRedirectPlan = buildPatchRedirectPlan(prog, opts, emitFnMask, vmTierFnMask, isPartialEmit, fnSymById);
  pureScalarNoGcMask = computePureScalarNoGcMask(prog, opts, emitFnMask, patchRedirectPlan.slotByFnIdx);

  declareRuntimeSymbols();
  emitTsfgRtStrEqHelper();
  emitStrictEqHelper();
  emitValToStringHelper();

  // Lower every AOT-tier non-GPU function to MLIR while emitting thin cross-tier call stubs
  // for `@interpreted` / `"vm"`-package functions (which execute in the companion VM module).
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const uint32_t fidx = static_cast<uint32_t>(i);
    if (isVmTierFn(fidx)) {
      if (!isPartialEmit) {
        emitVmTierCrossStub(fidx);
      }
      continue;
    }
    if (!shouldEmitFn(fidx)) continue;
    const auto &hf = prog.functions[i];
    FnLowerer fl(*this, hf, fidx);
    if (!fl.build() || !error.empty()) {
      if (error.empty()) error = "[unified-mlir-build] failed lowering function '" + hf.name + "'";
      return false;
    }
  }
  MlirModuleBuilder::emitBootstrapAndExportWrappers();

  // Verify high-level MLIR module (`tsfg` + `func` + `arith` + `cf` + `scf` + `llvm`).
  if (mlir::failed(mlir::verify(*module))) {
    error = "[unified-mlir-verify] MLIR verification failed before passes";
    return false;
  }

  // Run genuine MLIR canonicalization / CSE / inlining pass pipeline!
  mlir::PassManager pm(&ctx);
  pm.addPass(mlir::createCanonicalizerPass());
  pm.addPass(mlir::createCSEPass());
  if (opts.optLevel >= 2 && opts.aotProfile != AotProfile::DevHotreload) {
    pm.addPass(mlir::createInlinerPass());
    pm.addPass(mlir::createCanonicalizerPass());
    pm.addPass(mlir::createCSEPass());
  }
  if (mlir::failed(pm.run(*module))) {
    error = "[unified-mlir-passes] MLIR optimization pass pipeline failed";
    return false;
  }

  // Build metadata table for drivers/callers.
  llvm::json::Array emittedFnIndices;
  llvm::json::Array emittedFnIds;
  llvm::json::Array interpretedFnIndices;
  llvm::json::Array interpretedFnIds;
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const uint32_t fidx = static_cast<uint32_t>(i);
    if (isVmTierFn(fidx)) {
      interpretedFnIndices.push_back(static_cast<int64_t>(i));
      interpretedFnIds.push_back(prog.functions[i].id);
      continue;
    }
    if (!shouldEmitFn(fidx)) continue;
    emittedFnIndices.push_back(static_cast<int64_t>(i));
    emittedFnIds.push_back(prog.functions[i].id);
  }
  const bool hasMixedTier = !interpretedFnIndices.empty();
  const bool isStaticMod = !opts.staticModulePrefix.empty();
  const std::string &P = opts.staticModulePrefix;
  const std::string fnSymPrefix = isStaticMod ? (P + "fn_") : std::string("tsfg_hot_fn_");
  llvm::json::Object exportsObj;
  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit == prog.fnIndexById.end()) continue;
    const auto &hf = prog.functions[fit->second];
    if (hf.kind == "gpu_kernel") continue;
    const uint32_t fidx = static_cast<uint32_t>(fit->second);
    const bool vmTier = isVmTierFn(fidx);
    llvm::json::Array pTypes;
    for (const auto &p : hf.params) pTypes.push_back(p.type);
    const std::string hotAlias =
        isStaticMod ? (P + "export_" + sanitizeSym(expName)) : ("tsfg_hot_" + sanitizeSym(expName));
    exportsObj[expName] = llvm::json::Object{
        {"fnIdx", static_cast<int64_t>(fit->second)},
        {"functionId", hf.id},
        {"sym", fnSymById[hf.id]},
        {"hotSym", hotAlias},
        {"emitted", shouldEmitFn(fidx) || (vmTier && !isPartialEmit)},
        {"tier", vmTier ? "vm" : "aot"},
        {"paramCount", static_cast<int64_t>(hf.params.size())},
        {"paramTypes", std::move(pTypes)},
        {"returnType", hf.returnType},
        {"signatureHash", hf.signatureHash},
        {"effectHash", hf.effectHash},
        {"captureLayoutHash", hf.captureLayoutHash},
    };
  }
  llvm::json::Array initFnSyms;
  for (const auto &initId : prog.initOrder) {
    auto fit = prog.fnIndexById.find(initId);
    if (fit == prog.fnIndexById.end()) continue;
    if (prog.functions[fit->second].body.empty()) continue;
    const uint32_t fidx = static_cast<uint32_t>(fit->second);
    if (!shouldEmitFn(fidx) && !(isVmTierFn(fidx) && !isPartialEmit)) continue;
    auto sit = fnSymById.find(initId);
    if (sit != fnSymById.end()) initFnSyms.push_back(sit->second);
  }
  llvm::json::Object metaRoot{
      {"family", "tsfg.unified-aot-meta"},
      {"targetTriple", opts.targetTriple},
      {"runtimeAbi", "tsfg_rt"},
      {"optLevel", opts.optLevel},
      {"bootstrapSym", isStaticMod ? (P + "bootstrap") : std::string("tsfg_aot_bootstrap")},
      {"abiHash", prog.abiHash},
      {"staticSchemaHash", prog.staticSchemaHash},
      {"globalCount", static_cast<int64_t>(totalGlobals)},
      {"partialEmit", isPartialEmit},
      {"mixedTier", hasMixedTier},
      {"totalFunctionCount", static_cast<int64_t>(prog.functions.size())},
      {"emittedFnIndices", std::move(emittedFnIndices)},
      {"emittedFnIds", std::move(emittedFnIds)},
      {"interpretedFnIndices", std::move(interpretedFnIndices)},
      {"interpretedFnIds", std::move(interpretedFnIds)},
      {"initFnSyms", std::move(initFnSyms)},
      {"exports", std::move(exportsObj)},
  };
  if (isStaticMod) {
    metaRoot["staticModule"] = true;
    metaRoot["staticModuleSlug"] = opts.staticModuleSlug;
    metaRoot["staticModulePrefix"] = P;
    metaRoot["descSym"] = P + "desc";
    metaRoot["descPtrSym"] = P + "desc_ptr";
    metaRoot["companionTbcPtrSym"] = P + "companion_tbc_ptr";
    metaRoot["companionTbcLenSym"] = P + "companion_tbc_len";
  }
  out.metadata = llvm::json::Value(std::move(metaRoot));

  if (opts.emitKind == AotEmitKind::Mlir) {
    llvm::raw_string_ostream os(out.text);
    module->print(os);
    os << '\n';
    os.flush();
    return true;
  }

  // Lower `tsfg.*` domain ops -> LLVM dialect calls, then run full MLIR -> LLVM Dialect conversion!
  MlirModuleBuilder::lowerTsfgDomainOps();

  mlir::LLVMTypeConverter converter(&ctx);
  mlir::RewritePatternSet patterns(&ctx);
  mlir::populateSCFToControlFlowConversionPatterns(patterns);
  mlir::arith::populateArithToLLVMConversionPatterns(converter, patterns);
  mlir::cf::populateControlFlowToLLVMConversionPatterns(converter, patterns);
  mlir::populateFuncToLLVMConversionPatterns(converter, patterns);

  mlir::LLVMConversionTarget target(ctx);
  target.addLegalOp<mlir::ModuleOp, TsfgFnAddrOp>();
  target.addLegalDialect<mlir::LLVM::LLVMDialect>();
  if (mlir::failed(mlir::applyFullConversion(*module, target, std::move(patterns)))) {
    error = "[unified-mlir-to-llvm] MLIR to LLVM dialect conversion failed";
    return false;
  }
  // Lower `tsfg.fn_addr` -> `llvm.mlir.addressof` now that all `func.func` ops are `llvm.func`!
  {
    llvm::SmallVector<mlir::Operation *, 64> fnAddrs;
    module->walk([&](TsfgFnAddrOp op) { fnAddrs.push_back(op); });
    for (auto *op : fnAddrs) {
      b.setInsertionPoint(op);
      auto symAttr = op->getAttrOfType<mlir::StringAttr>("target_sym");
      auto addrOp = mlir::LLVM::AddressOfOp::create(b, loc, ptrTy, symAttr.getValue());
      op->getResult(0).replaceAllUsesWith(addrOp.getResult());
      op->erase();
    }
  }
  mlir::PassManager recPm(&ctx);
  recPm.addPass(mlir::createReconcileUnrealizedCastsPass());
  if (mlir::failed(recPm.run(*module)) || mlir::failed(mlir::verify(*module))) {
    error = "[unified-mlir-to-llvm] reconcile-unrealized-casts or verify failed";
    return false;
  }

  // Genuine `mlir::translateModuleToLLVMIR`!
  llvm::LLVMContext llvmCtx;
  auto llvmMod = mlir::translateModuleToLLVMIR(*module, llvmCtx, "tsfg-unified");
  if (!llvmMod) {
    error = "[unified-llvm-translate] mlir::translateModuleToLLVMIR failed";
    return false;
  }

  // Stamp exact `sret(%TsfgVal)` (Win64 & Wasm32) and `byval(%TsfgVal)` (Wasm32) attributes!
  if ((useSret && !win64SretFns.empty()) || (isWasm32 && !wasmByvalParams.empty())) {
    auto *llvmTsfgVal = llvm::StructType::get(
        llvmCtx,
        {llvm::Type::getInt16Ty(llvmCtx), llvm::Type::getInt16Ty(llvmCtx),
         llvm::Type::getInt32Ty(llvmCtx), llvm::Type::getInt64Ty(llvmCtx)},
        false);
    auto sretAttr = llvm::Attribute::getWithStructRetType(llvmCtx, llvmTsfgVal);
    auto byvalAttr = llvm::Attribute::getWithByValType(llvmCtx, llvmTsfgVal);
    auto align8Attr = llvm::Attribute::getWithAlignment(llvmCtx, llvm::Align(8));
    if (useSret) {
      for (const auto &fnName : win64SretFns) {
        if (auto *f = llvmMod->getFunction(fnName)) {
          f->addParamAttr(0, sretAttr);
          if (isWasm32) f->addParamAttr(0, align8Attr);
          for (auto *u : f->users()) {
            if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
              cb->addParamAttr(0, sretAttr);
              if (isWasm32) cb->addParamAttr(0, align8Attr);
            }
          }
        }
      }
    }
    if (isWasm32) {
      for (const auto &[fnName, argIndices] : wasmByvalParams) {
        if (auto *f = llvmMod->getFunction(fnName)) {
          for (unsigned idx : argIndices) {
            f->addParamAttr(idx, byvalAttr);
            f->addParamAttr(idx, align8Attr);
            for (auto *u : f->users()) {
              if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
                cb->addParamAttr(idx, byvalAttr);
                cb->addParamAttr(idx, align8Attr);
              }
            }
          }
        }
      }
    }
  }

  // Stamp DarwinPCS `zeroext` on narrow integer runtime externs (`u16 tag` in `tsfg_rt_val_to_string_parts`).
  if (isMachO) {
    if (auto *f = llvmMod->getFunction("tsfg_rt_val_to_string_parts"); f && f->arg_size() >= 2) {
      f->addParamAttr(1, llvm::Attribute::ZExt);
      for (auto *u : f->users()) {
        if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
          cb->addParamAttr(1, llvm::Attribute::ZExt);
        }
      }
    }
  }

  // Configure genuine `llvm::TargetMachine`:
  // - x86_64: x86-64-v2 (-mno-avx, strict IEEE float, NO FMA)
  // - aarch64: generic (+neon, strict IEEE float, NO FMA, Reloc::PIC_, CodeModel::Small)
  // - wasm32: mvp +simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,-relaxed-simd,-reference-types
  ensureAotX86TargetInitialized();
  if (isWasm32) {
    tsfg::unified::cabi::ensureLlvmWebAssemblyTargetsInitialized();
  }
  if (isAArch64) {
    tsfg::unified::cabi::ensureLlvmAArch64TargetsInitialized();
  }

  const std::string normalizedTriple = tsfg::unified::cabi::normalizeAotTargetTriple(opts.targetTriple);
  llvm::Triple triple(normalizedTriple);
  llvmMod->setTargetTriple(triple);

  llvm::TargetOptions tOpts;
  tOpts.AllowFPOpFusion = llvm::FPOpFusion::Strict;
  tOpts.NoInfsFPMath = false;
  tOpts.NoNaNsFPMath = false;
  tOpts.NoSignedZerosFPMath = false;

  const bool useAvx2Default = (!isWasm32 && !isAArch64 && opts.targetIsa == "avx2");
  const char *targetCpu =
      isWasm32 ? kIsaCpuWasm32 : (isAArch64 ? kIsaCpuAArch64 : kIsaCpuBaseline);
  std::string defaultFeaturesStr =
      isWasm32 ? std::string(kIsaFeaturesWasm32)
               : (isAArch64 ? std::string(kIsaFeaturesAArch64)
                            : std::string(useAvx2Default ? kIsaFeaturesAvx2 : kIsaFeaturesV2));
  if (isWasm32 && opts.wasmAtomics) {
    defaultFeaturesStr += ",+atomics";
  }
  const char *defaultFeatures = defaultFeaturesStr.c_str();
  auto cgOpt = (opts.optLevel >= 2) ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None;

  std::unique_ptr<llvm::TargetMachine> tm;
  std::string targetErr;
  const auto *targetInfo = llvm::TargetRegistry::lookupTarget(triple, targetErr);
  if (targetInfo) {
    if (isWasm32) {
      tm.reset(targetInfo->createTargetMachine(
          triple, targetCpu, defaultFeatures, tOpts,
          opts.wasmPic ? llvm::Reloc::PIC_ : llvm::Reloc::Static, std::nullopt, cgOpt));
    } else {
      tm.reset(targetInfo->createTargetMachine(
          triple, targetCpu, defaultFeatures, tOpts,
          llvm::Reloc::PIC_, llvm::CodeModel::Small, cgOpt));
    }
  }

  if (tm) {
    llvmMod->setDataLayout(tm->createDataLayout());
  } else if (isWasm32 && opts.emitKind == AotEmitKind::LlvmIr) {
    // Allow emitting verified, vectorized wasm32 LLVM IR even on x86-only MLIR SDK builds!
    llvmMod->setDataLayout(kWasm32DataLayout);
  } else if (isAArch64 && opts.emitKind == AotEmitKind::LlvmIr) {
    llvmMod->setDataLayout(isMachO ? kAArch64MachODataLayout : kAArch64ElfDataLayout);
  } else {
    error = targetInfo
                ? ("[unified-llvm-tm] failed to construct TargetMachine for " + normalizedTriple)
                : ("[unified-llvm-target] " + targetErr);
    return false;
  }

  // Stamp strict FP & target CPU attributes on every defined function (NO FMA / NO fast-math!).
  for (auto &f : *llvmMod) {
    if (f.isDeclaration()) continue;
    f.addFnAttr("target-cpu", targetCpu);
    f.addFnAttr("target-features", defaultFeatures);
    f.addFnAttr("no-trapping-math", "true");
    f.addFnAttr("fp-contract", "off");
    if (opts.optLevel == 0) {
      f.addFnAttr(llvm::Attribute::OptimizeNone);
      f.addFnAttr(llvm::Attribute::NoInline);
    } else if (opts.aotProfile == AotProfile::DevHotreload && f.getName().starts_with(fnSymPrefix)) {
      f.addFnAttr(llvm::Attribute::NoInline);
    }
  }

  // Emit `tsfg_aot_profile_id()` / `<P>profile_id()`, 64B-aligned `PatchRedirectTable` (`release-patchable`),
  // and `release-lto` internal linkage before running the post-SROA optimization pipeline.
  LoopSimdPipelineReport loopReport;
  emitAotProfileIdFn(*llvmMod, opts.aotProfile, isWin64, targetCpu, defaultFeatures, isWasm32, isMachO, P);
  if (patchRedirectPlan.enabled || isStaticMod) {
    if (!emitPatchRedirectTableAndStubs(*llvmMod, patchRedirectPlan, isWin64, targetCpu, defaultFeatures,
                                        error, isWasm32, opts.wasmAtomics, isMachO, P)) {
      return false;
    }
  }

  // In static-module mode, emit `TsfgHotModuleDesc` (`<P>desc` + `<P>desc_ptr`), companion `.tbc`
  // accessors (`<P>companion_tbc_ptr` / `<P>companion_tbc_len`), and inline closure cell registration
  // so arbitrary N static AOT `.o` modules link into ONE native or wasm32 binary cleanly!
  if (isStaticMod) {
    auto *i32TyL = llvm::Type::getInt32Ty(llvmCtx);
    auto *usizeTyL = isWasm32 ? llvm::Type::getInt32Ty(llvmCtx) : llvm::Type::getInt64Ty(llvmCtx);
    auto *ptrTyL = llvm::PointerType::getUnqual(llvmCtx);
    const llvm::Align ptrAlign(isWasm32 ? 4u : 8u);

    auto stampHelperAttrs = [&](llvm::Function *fn) {
      fn->setVisibility(llvm::GlobalValue::DefaultVisibility);
      fn->addFnAttr("target-cpu", targetCpu);
      fn->addFnAttr("target-features", defaultFeatures);
      fn->addFnAttr("no-trapping-math", "true");
      fn->addFnAttr("fp-contract", "off");
      fn->addFnAttr(llvm::Attribute::NoUnwind);
    };

    auto *exportEntryTy = llvm::StructType::create(llvmCtx, {ptrTyL, ptrTyL}, "TsfgHotExportEntry");
    auto *moduleDescTy = llvm::StructType::create(
        llvmCtx, {i32TyL, i32TyL, i32TyL, i32TyL, ptrTyL, ptrTyL}, "TsfgHotModuleDesc");

    std::vector<llvm::Constant *> descExportEntries;
    for (const auto &[expName, targetId] : prog.exports) {
      auto fit = prog.fnIndexById.find(targetId);
      if (fit == prog.fnIndexById.end()) continue;
      const uint32_t fidx = static_cast<uint32_t>(fit->second);
      const auto &hf = prog.functions[fidx];
      if (hf.kind == "gpu_kernel") continue;
      if (!shouldEmitFn(fidx) && !(isVmTierFn(fidx) && !isPartialEmit)) continue;
      const std::string aliasSym = P + "export_" + sanitizeSym(expName);
      llvm::Function *expFn = llvmMod->getFunction(aliasSym);
      if (!expFn) {
        auto sit = fnSymById.find(targetId);
        if (sit != fnSymById.end()) expFn = llvmMod->getFunction(sit->second);
      }
      if (!expFn) continue;
      auto *nameArr = llvm::ConstantDataArray::getString(llvmCtx, expName, /*AddNull=*/true);
      auto *nameGv = new llvm::GlobalVariable(
          *llvmMod, nameArr->getType(), /*isConstant=*/true, llvm::GlobalValue::PrivateLinkage,
          nameArr, ".tsfg_exp_name_" + sanitizeSym(expName));
      nameGv->setUnnamedAddr(llvm::GlobalValue::UnnamedAddr::Global);
      descExportEntries.push_back(llvm::ConstantStruct::get(exportEntryTy, {nameGv, expFn}));
    }

    std::vector<llvm::Constant *> descInitFns;
    for (const auto &initId : prog.initOrder) {
      auto fit = prog.fnIndexById.find(initId);
      if (fit == prog.fnIndexById.end()) continue;
      const uint32_t fidx = static_cast<uint32_t>(fit->second);
      if (prog.functions[fidx].body.empty() || prog.functions[fidx].kind == "gpu_kernel") continue;
      if (!shouldEmitFn(fidx) && !(isVmTierFn(fidx) && !isPartialEmit)) continue;
      auto sit = fnSymById.find(initId);
      if (sit == fnSymById.end()) continue;
      if (llvm::Function *initFn = llvmMod->getFunction(sit->second)) {
        descInitFns.push_back(initFn);
      }
    }

    llvm::Constant *exportsArrPtr = llvm::ConstantPointerNull::get(ptrTyL);
    if (!descExportEntries.empty()) {
      auto *expArrTy = llvm::ArrayType::get(exportEntryTy, descExportEntries.size());
      auto *expArrGv = new llvm::GlobalVariable(
          *llvmMod, expArrTy, /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
          llvm::ConstantArray::get(expArrTy, descExportEntries), "g_" + P + "exports");
      expArrGv->setAlignment(ptrAlign);
      exportsArrPtr = expArrGv;
    }

    llvm::Constant *initsArrPtr = llvm::ConstantPointerNull::get(ptrTyL);
    if (!descInitFns.empty()) {
      auto *initArrTy = llvm::ArrayType::get(ptrTyL, descInitFns.size());
      auto *initArrGv = new llvm::GlobalVariable(
          *llvmMod, initArrTy, /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
          llvm::ConstantArray::get(initArrTy, descInitFns), "g_" + P + "inits");
      initArrGv->setAlignment(ptrAlign);
      initsArrPtr = initArrGv;
    }

    auto *descInit = llvm::ConstantStruct::get(
        moduleDescTy,
        {llvm::ConstantInt::get(i32TyL, 0x54534647u), // 'TSFG'
         llvm::ConstantInt::get(i32TyL, 1u),
         llvm::ConstantInt::get(i32TyL, static_cast<uint32_t>(descExportEntries.size())),
         llvm::ConstantInt::get(i32TyL, static_cast<uint32_t>(descInitFns.size())),
         exportsArrPtr,
         initsArrPtr});
    auto *descGv = new llvm::GlobalVariable(
        *llvmMod, moduleDescTy, /*isConstant=*/true, llvm::GlobalValue::ExternalLinkage,
        descInit, P + "desc");
    descGv->setAlignment(ptrAlign);
    descGv->setVisibility(llvm::GlobalValue::DefaultVisibility);

    {
      auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTyL, {}, false),
                                        llvm::GlobalValue::ExternalLinkage, P + "desc_ptr", llvmMod.get());
      stampHelperAttrs(fn);
      llvm::IRBuilder<> irb(llvm::BasicBlock::Create(llvmCtx, "entry", fn));
      irb.CreateRet(descGv);
    }

    llvm::GlobalVariable *compTbcGv = nullptr;
    if (!opts.companionBytecode.empty()) {
      auto *arr = llvm::ConstantDataArray::get(
          llvmCtx, llvm::ArrayRef<uint8_t>(opts.companionBytecode.data(), opts.companionBytecode.size()));
      compTbcGv = new llvm::GlobalVariable(
          *llvmMod, arr->getType(), /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
          arr, "g_" + P + "companion_tbc");
      compTbcGv->setAlignment(llvm::Align(8));
    }
    {
      auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTyL, {}, false),
                                        llvm::GlobalValue::ExternalLinkage, P + "companion_tbc_ptr",
                                        llvmMod.get());
      stampHelperAttrs(fn);
      llvm::IRBuilder<> irb(llvm::BasicBlock::Create(llvmCtx, "entry", fn));
      irb.CreateRet(compTbcGv ? static_cast<llvm::Value *>(compTbcGv)
                              : static_cast<llvm::Value *>(llvm::ConstantPointerNull::get(ptrTyL)));
    }
    {
      auto *fn = llvm::Function::Create(llvm::FunctionType::get(usizeTyL, {}, false),
                                        llvm::GlobalValue::ExternalLinkage, P + "companion_tbc_len",
                                        llvmMod.get());
      stampHelperAttrs(fn);
      llvm::IRBuilder<> irb(llvm::BasicBlock::Create(llvmCtx, "entry", fn));
      irb.CreateRet(llvm::ConstantInt::get(usizeTyL, opts.companionBytecode.size()));
    }

    // Auto-register module-local AOT closure targets before every `tsfg_rt_alloc_closure(eng, tidx, env)`
    // so closures work across multiple static modules and engines without requiring bootstrap calls!
    if (llvm::Function *allocClFn = llvmMod->getFunction("tsfg_rt_alloc_closure")) {
      llvm::Function *regHotFn = llvmMod->getFunction("tsfg_rt_register_hot_native");
      if (!regHotFn) {
        auto *regTy = llvm::FunctionType::get(i32TyL, {ptrTyL, i32TyL, ptrTyL}, false);
        regHotFn = llvm::Function::Create(regTy, llvm::GlobalValue::ExternalLinkage,
                                          "tsfg_rt_register_hot_native", llvmMod.get());
      }
      llvm::SmallVector<llvm::CallBase *, 16> clCalls;
      for (llvm::User *u : allocClFn->users()) {
        if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
          if (cb->arg_size() >= 2) clCalls.push_back(cb);
        }
      }
      for (llvm::CallBase *cb : clCalls) {
        auto *ci = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1));
        if (!ci) continue;
        const uint64_t tidx64 = ci->getZExtValue();
        if (tidx64 >= prog.functions.size()) continue;
        const uint32_t tidx = static_cast<uint32_t>(tidx64);
        if (!shouldEmitFn(tidx) || isVmTierFn(tidx)) continue;
        const std::string &targetSym =
            (patchRedirectPlan.enabled && patchRedirectPlan.stubSymByFnIdx.count(tidx))
                ? patchRedirectPlan.stubSymByFnIdx.at(tidx)
                : fnSymById[prog.functions[tidx].id];
        if (llvm::Function *targetFn = llvmMod->getFunction(targetSym)) {
          llvm::IRBuilder<> irb(cb);
          irb.CreateCall(regHotFn, {cb->getArgOperand(0), cb->getArgOperand(1), targetFn});
        }
      }
    }
  }

  if (opts.aotProfile == AotProfile::ReleaseLto) {
    internalizeForReleaseLto(prog, opts, hasMixedTier, isPartialEmit, escapedFnIndices, *llvmMod, loopReport);
  }

  // Emit x86 dual-ISA (`_v2` + `_avx2`) or wasm32 single-ISA (`+simd128,-relaxed-simd`) pure-value
  // `@system` SoA kernels, inject proven `noalias` metadata, and run strict IEEE-754 `-O2` SIMD pipeline!
  if (!emitDualIsaEcsSoaKernels(prog, opts, *llvmMod, loopReport.ecsKernels, error)) {
    return false;
  }
  annotateProvenNoAliasMetadata(prog, *llvmMod, pureScalarNoGcMask, loopReport, P);
  if (!runStrictLoopSimdOptPipeline(*llvmMod, tm.get(), opts, loopReport, error)) {
    return false;
  }

  // Belt-and-suspenders symbol isolation pass for static-module objects:
  // internalize module-local helper routines and verify ZERO unprefixed external symbols leak.
  if (isStaticMod) {
    for (const char *helperSym :
         {"tsfg_rt_str_eq_helper", "tsfg_strict_eq_helper", "tsfg_val_to_string_helper"}) {
      if (llvm::Function *hf = llvmMod->getFunction(helperSym); hf && !hf->isDeclaration()) {
        hf->setLinkage(llvm::GlobalValue::InternalLinkage);
        hf->setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
      }
    }
    for (llvm::Function &f : *llvmMod) {
      if (f.isDeclaration() || f.hasLocalLinkage()) continue;
      if (!f.getName().starts_with(P)) {
        error = "[static-module-isolation] unprefixed external function symbol leaked: '" +
                f.getName().str() + "' (expected prefix '" + P + "')";
        return false;
      }
    }
    for (llvm::GlobalVariable &gv : llvmMod->globals()) {
      if (gv.isDeclaration() || gv.hasLocalLinkage()) continue;
      if (!gv.getName().starts_with(P)) {
        error = "[static-module-isolation] unprefixed external global symbol leaked: '" +
                gv.getName().str() + "' (expected prefix '" + P + "')";
        return false;
      }
    }
  }

  if (auto *metaObj = out.metadata.getAsObject()) {
    llvm::json::Array kernelArr;
    for (const auto &k : loopReport.ecsKernels) {
      llvm::json::Array colArr;
      for (const auto &c : k.columns) {
        colArr.push_back(llvm::json::Object{
            {"accessIndex", static_cast<int64_t>(c.accessIndex)},
            {"fieldIndex", static_cast<int64_t>(c.fieldIndex)},
            {"component", c.componentName},
            {"field", c.fieldName},
            {"type", c.scalarType},
            {"access", c.isWrite ? "write" : "read"},
        });
      }
      llvm::json::Array spArr;
      for (const auto &st : k.scalarParamTypes) spArr.push_back(st);
      llvm::json::Object kObj{
          {"systemName", k.systemName},
          {"functionId", k.functionId},
          {"baseSym", k.baseSym},
          {"symV2", k.symV2},
          {"symAvx2", k.symAvx2},
          {"columns", std::move(colArr)},
          {"scalarParamTypes", std::move(spArr)},
          {"canTrap", k.canTrap},
          {"vectorizedV2", k.vectorizedV2},
          {"vectorizedAvx2", k.vectorizedAvx2},
      };
      if (!k.symWasmSimd128.empty()) {
        kObj["symWasmSimd128"] = k.symWasmSimd128;
        kObj["vectorizedWasmSimd128"] = k.vectorizedWasmSimd128;
      }
      if (!k.symNeon.empty()) {
        kObj["symNeon"] = k.symNeon;
        kObj["vectorizedNeon"] = k.vectorizedNeon;
      }
      kernelArr.push_back(std::move(kObj));
    }
    if (opts.aotProfile == AotProfile::ReleaseLto) {
      llvm::json::Array liveIndices;
      llvm::json::Array liveIds;
      for (size_t i = 0; i < prog.functions.size(); ++i) {
        const uint32_t fidx = static_cast<uint32_t>(i);
        if (!shouldEmitFn(fidx)) continue;
        std::string sym = fnSymPrefix + std::to_string(i);
        if (auto *f = llvmMod->getFunction(sym); f && !f->isDeclaration() && f->hasExternalLinkage()) {
          liveIndices.push_back(static_cast<int64_t>(i));
          liveIds.push_back(prog.functions[i].id);
        }
      }
      (*metaObj)["emittedFnIndices"] = std::move(liveIndices);
      (*metaObj)["emittedFnIds"] = std::move(liveIds);
    }
    (*metaObj)["targetTriple"] = normalizedTriple;
    (*metaObj)["aotProfile"] = aotProfileName(opts.aotProfile);
    (*metaObj)["aotProfileId"] = static_cast<int64_t>(static_cast<uint32_t>(opts.aotProfile));
    (*metaObj)["targetIsa"] = isWasm32 ? "simd128" : (isAArch64 ? "arm64-neon" : opts.targetIsa);
    (*metaObj)["pointerBits"] = static_cast<int64_t>(ptrBits);
    (*metaObj)["patchRedirectTable"] = buildPatchRedirectMetaJson(patchRedirectPlan, P);
    (*metaObj)["ecsKernels"] = std::move(kernelArr);
    (*metaObj)["e3OptReport"] = llvm::json::Object{
        {"noaliasAnnotatedFns", static_cast<int64_t>(loopReport.noaliasAnnotatedFns)},
        {"vectorizedLoops", static_cast<int64_t>(loopReport.vectorizedLoops)},
        {"slpVectorizedGroups", static_cast<int64_t>(loopReport.slpVectorizedGroups)},
        {"postSroaInlinedCalls", static_cast<int64_t>(loopReport.postSroaInlinedCalls)},
        {"internalizedFns", static_cast<int64_t>(loopReport.internalizedFns)},
        {"eliminatedDeadFns", static_cast<int64_t>(loopReport.eliminatedDeadFns)},
        {"strictFpClean", loopReport.strictFpClean},
    };
  }

  if (llvm::verifyModule(*llvmMod, &llvm::errs())) {
    error = "[unified-llvm-verify] LLVM IR module verification failed";
    return false;
  }

  if (opts.emitKind == AotEmitKind::LlvmIr) {
    llvm::raw_string_ostream os(out.text);
    llvmMod->print(os, nullptr);
    os.flush();
    return true;
  }

  if (!tm) {
    error = "[unified-llvm-obj] TargetMachine unavailable for " + normalizedTriple;
    return false;
  }

  // Emit real Windows x64 COFF `.obj`, Linux ELF64 `.o`, or Wasm32 `.o` via `llvm::TargetMachine`!
  llvm::SmallVector<char, 0> objBuf;
  llvm::raw_svector_ostream objStream(objBuf);
  llvm::legacy::PassManager codegenPasses;
  if (tm->addPassesToEmitFile(codegenPasses, objStream, nullptr, llvm::CodeGenFileType::ObjectFile)) {
    error = "[unified-llvm-obj] TargetMachine cannot emit ObjectFile for " + normalizedTriple;
    return false;
  }
  codegenPasses.run(*llvmMod);
  out.objBytes.assign(reinterpret_cast<const uint8_t *>(objBuf.data()),
                      reinterpret_cast<const uint8_t *>(objBuf.data()) + objBuf.size());
  return true;
}

void registerUnifiedMlirDialectsImpl(mlir::DialectRegistry &registry) {
  registry.insert<TsfgUnifiedDialect, mlir::func::FuncDialect, mlir::arith::ArithDialect,
                  mlir::cf::ControlFlowDialect, mlir::scf::SCFDialect, mlir::LLVM::LLVMDialect>();
  mlir::LLVM::registerInlinerInterface(registry);
  registry.addExtension(+[](mlir::MLIRContext *ctx, mlir::func::FuncDialect *dialect) {
    dialect->addInterfaces<TsfgFuncInlinerInterface>();
    ctx->getOrLoadDialect<mlir::cf::ControlFlowDialect>();
  });
  mlir::registerBuiltinDialectTranslation(registry);
  mlir::registerLLVMDialectTranslation(registry);
}

void loadUnifiedMlirDialectsImpl(mlir::MLIRContext &ctx) {
  ctx.getOrLoadDialect<TsfgUnifiedDialect>();
  ctx.getOrLoadDialect<mlir::func::FuncDialect>();
  ctx.getOrLoadDialect<mlir::arith::ArithDialect>();
  ctx.getOrLoadDialect<mlir::cf::ControlFlowDialect>();
  ctx.getOrLoadDialect<mlir::scf::SCFDialect>();
  ctx.getOrLoadDialect<mlir::LLVM::LLVMDialect>();
}

bool emitUnifiedMlirOrAotWithContextImpl(const HirProgram &prog, const VerifiedEffects &effects,
                                         const AotEmitOptions &opts, mlir::MLIRContext &ctx,
                                         AotEmitResult &out, std::string &errorOut) {
  (void)effects;
  MlirModuleBuilder builder(prog, opts, ctx);
  if (!builder.run(out)) {
    errorOut = builder.error;
    return false;
  }
  return true;
}

bool emitUnifiedMlirOrAotImpl(const HirProgram &prog, const VerifiedEffects &effects,
                              const AotEmitOptions &opts, AotEmitResult &out,
                              std::string &errorOut) {
  mlir::DialectRegistry registry;
  registerUnifiedMlirDialectsImpl(registry);
  mlir::MLIRContext ctx(registry);
  ctx.disableMultithreading();
  loadUnifiedMlirDialectsImpl(ctx);
  return emitUnifiedMlirOrAotWithContextImpl(prog, effects, opts, ctx, out, errorOut);
}

} // namespace tsfg::unified::aot
