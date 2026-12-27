// SPDX-License-Identifier: MIT
#include "aot-loop-simd.h"
#include "aot-module-ctx.h"
#include "aot-vec-scratch.h"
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
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Analysis/ConstantFolding.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/IR/Dominators.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Local.h"
#include <map>
#include <mutex>
#include <set>

namespace tsfg::unified::aot {

void runRegionArenaAndPerceusPass(llvm::Module &llvmMod,
                                  const char *targetCpu,
                                  const char *defaultFeatures);

namespace {

void ensureAotX86TargetInitialized() {
  tsfg::unified::cabi::ensureLlvmX86TargetsInitialized();
}

void stampFastInlineHelperAttrs(llvm::Function *fn, const char *targetCpu, const char *defaultFeatures) {
  fn->addFnAttr("target-cpu", targetCpu);
  fn->addFnAttr("target-features", defaultFeatures);
  fn->addFnAttr("no-trapping-math", "true");
  fn->addFnAttr("fp-contract", "off");
  fn->addFnAttr(llvm::Attribute::NoUnwind);
  fn->addFnAttr(llvm::Attribute::AlwaysInline);
}

llvm::Value *gepByteOffset(llvm::IRBuilder<> &b, llvm::Type *i8Ty, llvm::Value *base, uint64_t off) {
  if (off == 0) return base;
  return b.CreateInBoundsGEP(i8Ty, base, b.getInt64(off));
}

llvm::Value *emitIsManagedTag16(llvm::IRBuilder<> &b, llvm::Value *tag16) {
  // Managed tags: 5..9 (REF..STRING) or 14..15 (MAP..SET)
  auto *sub5 = b.CreateSub(tag16, b.getInt16(5));
  auto *in5_9 = b.CreateICmpULT(sub5, b.getInt16(5));
  auto *sub14 = b.CreateSub(tag16, b.getInt16(14));
  auto *in14_15 = b.CreateICmpULT(sub14, b.getInt16(2));
  return b.CreateOr(in5_9, in14_15);
}

void inlineAllCallsToWrapper(llvm::Function *origDecl, llvm::Function *wrapper) {
  if (!origDecl || !wrapper) return;
  if (llvm::verifyFunction(*wrapper, &llvm::errs())) {
    llvm::report_fatal_error("Invalid inline runtime fast-path wrapper IR");
  }
  llvm::SmallVector<llvm::CallBase *, 32> sites;
  for (llvm::User *u : origDecl->users()) {
    if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
      if (cb->getCalledFunction() == origDecl && cb->getFunction() != wrapper) {
        sites.push_back(cb);
      }
    }
  }
  for (llvm::CallBase *cb : sites) {
    if (cb->hasFnAttr(llvm::Attribute::NoInline)) continue;
    cb->setCalledFunction(wrapper);
    llvm::InlineFunctionInfo ifi;
    llvm::InlineFunction(*cb, ifi);
  }
  if (wrapper->use_empty()) {
    wrapper->eraseFromParent();
  }
}

void inlineConstantArgCallsSpecialized(llvm::Function *origDecl, llvm::Function *wrapper, unsigned constArgIdx) {
  if (!origDecl || !wrapper || constArgIdx >= wrapper->arg_size()) return;
  if (llvm::verifyFunction(*wrapper, &llvm::errs())) {
    llvm::report_fatal_error("Invalid inline runtime fast-path wrapper IR");
  }
  llvm::SmallVector<llvm::CallBase *, 32> constSites, dynSites;
  for (llvm::User *u : origDecl->users()) {
    if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u);
        cb && cb->getCalledFunction() == origDecl && cb->getFunction() != wrapper) {
      if (constArgIdx < cb->arg_size() && llvm::isa<llvm::ConstantInt>(cb->getArgOperand(constArgIdx))) {
        constSites.push_back(cb);
      } else {
        dynSites.push_back(cb);
      }
    }
  }
  llvm::DenseMap<int64_t, llvm::Function *> specMap;
  for (llvm::CallBase *cb : constSites) {
    auto *ci = llvm::cast<llvm::ConstantInt>(cb->getArgOperand(constArgIdx));
    int64_t key = ci->getSExtValue();
    llvm::Function *&specFn = specMap[key];
    if (!specFn) {
      llvm::ValueToValueMapTy vmap;
      specFn = llvm::CloneFunction(wrapper, vmap);
      specFn->setName(wrapper->getName() + ".k" + std::to_string(key));
      specFn->getArg(constArgIdx)->replaceAllUsesWith(ci);
      bool folded = true;
      while (folded) {
        folded = false;
        for (auto &BB : *specFn) {
          for (auto it = BB.begin(); it != BB.end();) {
            llvm::Instruction *I = &*it++;
            if (llvm::isa<llvm::PHINode>(I) || I->isTerminator()) continue;
            if (llvm::Value *sv = llvm::ConstantFoldInstruction(I, specFn->getDataLayout())) {
              I->replaceAllUsesWith(sv);
              I->eraseFromParent();
              folded = true;
            }
          }
          if (llvm::ConstantFoldTerminator(&BB, /*DeleteDeadConditions=*/true)) folded = true;
        }
        if (llvm::removeUnreachableBlocks(*specFn)) folded = true;
      }
    }
    cb->setCalledFunction(specFn);
    llvm::InlineFunctionInfo ifi;
    llvm::InlineFunction(*cb, ifi);
  }
  for (auto &kv : specMap) {
    if (kv.second && kv.second->use_empty()) kv.second->eraseFromParent();
  }
  for (llvm::CallBase *cb : dynSites) {
    cb->setCalledFunction(wrapper);
    llvm::InlineFunctionInfo ifi;
    llvm::InlineFunction(*cb, ifi);
  }
  if (wrapper->use_empty()) wrapper->eraseFromParent();
}

void inlineCallsToWrapperBounded(llvm::Function *origDecl, llvm::Function *wrapper, size_t maxCallerInsts) {
  if (!origDecl || !wrapper) return;
  wrapper->removeFnAttr(llvm::Attribute::AlwaysInline);
  if (llvm::verifyFunction(*wrapper, &llvm::errs())) {
    llvm::report_fatal_error("Invalid bounded runtime fast-path wrapper IR");
  }
  llvm::SmallVector<llvm::CallBase *, 32> sites;
  for (llvm::User *u : origDecl->users()) {
    if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
      if (cb->getCalledFunction() == origDecl && cb->getFunction() != wrapper) {
        sites.push_back(cb);
      }
    }
  }
  for (llvm::CallBase *cb : sites) {
    size_t callerInsts = 0;
    for (const auto &bb : *cb->getFunction()) callerInsts += bb.size();
    cb->setCalledFunction(wrapper);
    if (callerInsts <= maxCallerInsts) {
      llvm::InlineFunctionInfo ifi;
      llvm::InlineFunction(*cb, ifi);
    }
  }
  if (wrapper->use_empty()) {
    wrapper->eraseFromParent();
  } else {
    wrapper->addFnAttr(llvm::Attribute::NoInline);
  }
}


void expandLinuxX64InlineRuntimeFastPaths(llvm::Module &llvmMod,
                                          const char *targetCpu,
                                          const char *defaultFeatures,
                                          bool isWin64) {
  llvm::LLVMContext &ctx = llvmMod.getContext();
  llvm::MDBuilder mdb(ctx);
  llvm::MDNode *hotWeights = mdb.createBranchWeights(2000, 1);
  llvm::MDNode *invLoadMD = llvm::MDNode::get(ctx, {});
  const bool allObjsC16 = (llvmMod.getModuleFlag("tsfg.all_objs_c16") != nullptr);
  const bool useC8 = (llvmMod.getModuleFlag("tsfg.use_c8") != nullptr);
  const bool fastBlk0Globals = (llvmMod.getModuleFlag("tsfg.fast_blk0_globals") != nullptr);

  // Pairwise-disjoint memory alias scopes shared with `expandNoAliasViewPtrMarkers`
  // via module-cached `!tsfg.rt.alias_scopes` NamedMDNode!
  llvm::MDNode *rtDom = nullptr;
  llvm::MDNode *scFuel = nullptr;
  llvm::MDNode *scTrap = nullptr;
  llvm::MDNode *scGcCtrl = nullptr;
  llvm::MDNode *scGcHdr = nullptr;
  llvm::MDNode *scPay = nullptr;
  llvm::MDNode *scCurOff = nullptr;
  llvm::MDNode *scScratchMeta = nullptr;
  if (auto *nmd = llvmMod.getNamedMetadata("tsfg.rt.alias_scopes"); nmd && nmd->getNumOperands() >= 8) {
    rtDom = nmd->getOperand(0);
    scFuel = nmd->getOperand(1);
    scTrap = nmd->getOperand(2);
    scGcCtrl = nmd->getOperand(3);
    scGcHdr = nmd->getOperand(4);
    scPay = nmd->getOperand(5);
    scCurOff = nmd->getOperand(6);
    scScratchMeta = nmd->getOperand(7);
  } else {
    auto *created = llvmMod.getOrInsertNamedMetadata("tsfg.rt.alias_scopes");
    created->clearOperands();
    rtDom = mdb.createAnonymousAliasScopeDomain("__tsfg_rt_mem_dom");
    scFuel = mdb.createAnonymousAliasScope(rtDom, "fuel");
    scTrap = mdb.createAnonymousAliasScope(rtDom, "trap_exc");
    scGcCtrl = mdb.createAnonymousAliasScope(rtDom, "gc_ctrl");
    scGcHdr = mdb.createAnonymousAliasScope(rtDom, "gc_hdr");
    scPay = mdb.createAnonymousAliasScope(rtDom, "payload");
    scCurOff = mdb.createAnonymousAliasScope(rtDom, "byte_cur_off");
    scScratchMeta = mdb.createAnonymousAliasScope(rtDom, "scratch_meta");
    for (llvm::MDNode *n : {rtDom, scFuel, scTrap, scGcCtrl, scGcHdr, scPay, scCurOff, scScratchMeta}) {
      created->addOperand(n);
    }
  }

  // Additional function-local sub-scopes under `rtDom` (keeping `tsfg.rt.alias_scopes` at 8
  // elements for compatibility with `expandNoAliasViewPtrMarkers`):
  // - `scGcMark`: read-only `eng->major_marking_active` (`eng + 72`, written only by GC cycles).
  // - `scPayScalar`: CompactObj8/CompactObj16 scalar slots (disjoint from `tsfg_rt_obj_set_ref`
  //   which only writes ref edge slots, object header flags, and GC rem/gray lists).
  llvm::MDNode *scGcMark = mdb.createAnonymousAliasScope(rtDom, "gc_mark_ro");
  llvm::MDNode *scPayScalar = mdb.createAnonymousAliasScope(rtDom, "pay_scalar");

  auto mkList = [&](std::initializer_list<llvm::Metadata *> mds) {
    return llvm::MDNode::get(ctx, llvm::SmallVector<llvm::Metadata *, 10>(mds.begin(), mds.end()));
  };
  llvm::MDNode *asFuel = mkList({scFuel});
  llvm::MDNode *naFuel = mkList({scTrap, scGcCtrl, scGcHdr, scPay, scPayScalar, scGcMark, scCurOff, scScratchMeta});
  llvm::MDNode *asTrap = mkList({scTrap});
  llvm::MDNode *naTrap = mkList({scFuel, scGcCtrl, scGcHdr, scPay, scPayScalar, scGcMark, scCurOff, scScratchMeta});
  llvm::MDNode *asGcCtrl = mkList({scGcCtrl});
  llvm::MDNode *naGcCtrl = mkList({scFuel, scTrap, scGcHdr, scPay, scPayScalar, scGcMark, scCurOff, scScratchMeta});
  llvm::MDNode *asGcHdr = mkList({scGcHdr});
  llvm::MDNode *naGcHdr = mkList({scFuel, scTrap, scGcCtrl, scPay, scPayScalar, scGcMark, scCurOff, scScratchMeta});
  llvm::MDNode *asPay = mkList({scPay});
  llvm::MDNode *naPay = mkList({scFuel, scTrap, scGcCtrl, scGcHdr, scPayScalar, scGcMark, scCurOff, scScratchMeta});
  llvm::MDNode *asPayScalar = mkList({scPayScalar});
  llvm::MDNode *naPayScalar = mkList({scFuel, scTrap, scGcCtrl, scGcHdr, scPay, scGcMark, scCurOff, scScratchMeta});
  llvm::MDNode *asGcMark = mkList({scGcMark});
  llvm::MDNode *naGcMark = mkList({scFuel, scTrap, scGcCtrl, scGcHdr, scPay, scPayScalar, scCurOff, scScratchMeta});
  llvm::MDNode *asCurOff = mkList({scCurOff});
  llvm::MDNode *naCurOff = mkList({scFuel, scTrap, scGcCtrl, scGcHdr, scPay, scPayScalar, scGcMark, scScratchMeta});
  llvm::MDNode *asScratchMeta = mkList({scScratchMeta});
  llvm::MDNode *naScratchMeta = mkList({scFuel, scTrap, scGcCtrl, scGcHdr, scPay, scPayScalar, scGcMark, scCurOff});

  auto tagScope = [](llvm::Instruction *inst, llvm::MDNode *as, llvm::MDNode *na) -> llvm::Instruction * {
    inst->setMetadata(llvm::LLVMContext::MD_alias_scope, as);
    inst->setMetadata(llvm::LLVMContext::MD_noalias, na);
    return inst;
  };
  auto ldScoped = [&](llvm::IRBuilder<> &b, llvm::Type *ty, llvm::Value *ptr, llvm::MDNode *as, llvm::MDNode *na) {
    auto *li = b.CreateLoad(ty, ptr);
    tagScope(li, as, na);
    return li;
  };
  auto stScoped = [&](llvm::IRBuilder<> &b, llvm::Value *val, llvm::Value *ptr, llvm::MDNode *as, llvm::MDNode *na) {
    auto *si = b.CreateStore(val, ptr);
    tagScope(si, as, na);
    return si;
  };

  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *f32Ty = llvm::Type::getFloatTy(ctx);
  auto *f64Ty = llvm::Type::getDoubleTy(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *pairTy = llvm::StructType::get(ctx, {i64Ty, i64Ty}, false);
  auto *tsfgValTy = llvm::StructType::get(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, false);

  auto loadFastHdrPtr = [&](llvm::IRBuilder<> &b, llvm::Value *eng, int64_t off) -> llvm::LoadInst * {
    llvm::Value *addr = (off == 0) ? eng : gepByteOffset(b, i8Ty, eng, off);
    auto *li = b.CreateLoad(ptrTy, addr);
    li->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    return li;
  };

  auto makePair = [](llvm::IRBuilder<> &b, llvm::StructType *pTy, llvm::Value *lo, llvm::Value *hi) {
    llvm::Value *agg = llvm::PoisonValue::get(pTy);
    agg = b.CreateInsertValue(agg, lo, {0});
    agg = b.CreateInsertValue(agg, hi, {1});
    return agg;
  };
  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto sretAttr = llvm::Attribute::getWithStructRetType(ctx, tsfgValTy);
  std::map<std::string, llvm::Function *> w64SlowMap;

  auto getSlowSretCallee = [&](const char *name, llvm::ArrayRef<llvm::Type *> nonSretArgs) -> llvm::Function * {
    if (!isWin64) {
      return llvm::cast<llvm::Function>(
          llvmMod.getOrInsertFunction(name, llvm::FunctionType::get(pairTy, nonSretArgs, false)).getCallee());
    }
    if (auto it = w64SlowMap.find(name); it != w64SlowMap.end()) return it->second;
    llvm::SmallVector<llvm::Type *, 8> realArgs;
    realArgs.push_back(ptrTy);
    realArgs.append(nonSretArgs.begin(), nonSretArgs.end());
    auto *realOrig = llvm::cast<llvm::Function>(
        llvmMod.getOrInsertFunction(name, llvm::FunctionType::get(voidTy, realArgs, false)).getCallee());
    realOrig->addParamAttr(0, sretAttr);
    auto *slowFn = llvm::Function::Create(
        llvm::FunctionType::get(pairTy, nonSretArgs, false),
        llvm::GlobalValue::InternalLinkage, std::string("__tsfg_w64_slow_") + name, &llvmMod);
    slowFn->addFnAttr("target-cpu", targetCpu);
    slowFn->addFnAttr("target-features", defaultFeatures);
    slowFn->addFnAttr("no-trapping-math", "true");
    slowFn->addFnAttr("fp-contract", "off");
    slowFn->addFnAttr(llvm::Attribute::NoUnwind);
    slowFn->addFnAttr(llvm::Attribute::NoInline);
    slowFn->addFnAttr(llvm::Attribute::Cold);
    llvm::IRBuilder<> sb(llvm::BasicBlock::Create(ctx, "entry", slowFn));
    auto *tmp = sb.CreateAlloca(tsfgValTy);
    tmp->setAlignment(llvm::Align(8));
    llvm::SmallVector<llvm::Value *, 8> callArgs;
    callArgs.push_back(tmp);
    for (unsigned i = 0; i < nonSretArgs.size(); ++i) callArgs.push_back(slowFn->getArg(i));
    auto *rc = sb.CreateCall(realOrig, callArgs);
    rc->addParamAttr(0, sretAttr);
    auto *lo = sb.CreateAlignedLoad(i64Ty, tmp, llvm::Align(8));
    auto *hi = sb.CreateAlignedLoad(i64Ty, gepByteOffset(sb, i8Ty, tmp, 8), llvm::Align(8));
    sb.CreateRet(makePair(sb, pairTy, lo, hi));
    w64SlowMap[name] = slowFn;
    return slowFn;
  };

  auto bridgeSretOrig = [&](const char *name, llvm::ArrayRef<llvm::Type *> nonSretArgs,
                            llvm::Function *&slowOut) -> llvm::Function * {
    slowOut = nullptr;
    auto *realOrig = llvmMod.getFunction(name);
    if (!realOrig || !realOrig->isDeclaration() || realOrig->use_empty()) return nullptr;
    if (!isWin64) {
      if (realOrig->getReturnType() != pairTy || realOrig->arg_size() != nonSretArgs.size()) return nullptr;
      slowOut = realOrig;
      return realOrig;
    }
    if (!realOrig->getReturnType()->isVoidTy() || realOrig->arg_size() != nonSretArgs.size() + 1) return nullptr;
    slowOut = getSlowSretCallee(name, nonSretArgs);
    auto *pairOrig = llvm::Function::Create(
        llvm::FunctionType::get(pairTy, nonSretArgs, false),
        llvm::GlobalValue::InternalLinkage, std::string("__tsfg_w64_pair_") + name, &llvmMod);
    llvm::SmallVector<llvm::CallBase *, 32> sites;
    for (llvm::User *u : realOrig->users()) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u);
          cb && cb->getCalledFunction() == realOrig && cb->getFunction() != slowOut) {
        sites.push_back(cb);
      }
    }
    for (llvm::CallBase *cb : sites) {
      llvm::IRBuilder<> ib(cb);
      llvm::SmallVector<llvm::Value *, 8> callArgs;
      for (unsigned i = 1; i < cb->arg_size(); ++i) callArgs.push_back(cb->getArgOperand(i));
      auto *res = ib.CreateCall(pairOrig, callArgs);
      llvm::Value *outPtr = cb->getArgOperand(0);
      ib.CreateAlignedStore(ib.CreateExtractValue(res, {0}), outPtr, llvm::Align(8));
      ib.CreateAlignedStore(ib.CreateExtractValue(res, {1}), gepByteOffset(ib, i8Ty, outPtr, 8), llvm::Align(8));
      cb->eraseFromParent();
    }
    return pairOrig;
  };

  auto getSlowValPtrCallee = [&](const char *name, llvm::Type *retTy,
                                 llvm::ArrayRef<llvm::Type *> pairArgs, unsigned valArgIdx) -> llvm::Function * {
    if (!isWin64) {
      return llvm::cast<llvm::Function>(
          llvmMod.getOrInsertFunction(name, llvm::FunctionType::get(retTy, pairArgs, false)).getCallee());
    }
    if (auto it = w64SlowMap.find(name); it != w64SlowMap.end()) return it->second;
    llvm::SmallVector<llvm::Type *, 8> realArgs;
    for (unsigned i = 0; i < valArgIdx; ++i) realArgs.push_back(pairArgs[i]);
    realArgs.push_back(ptrTy);
    auto *realOrig = llvm::cast<llvm::Function>(
        llvmMod.getOrInsertFunction(name, llvm::FunctionType::get(retTy, realArgs, false)).getCallee());
    auto *slowFn = llvm::Function::Create(
        llvm::FunctionType::get(retTy, pairArgs, false),
        llvm::GlobalValue::InternalLinkage, std::string("__tsfg_w64_slow_") + name, &llvmMod);
    slowFn->addFnAttr("target-cpu", targetCpu);
    slowFn->addFnAttr("target-features", defaultFeatures);
    slowFn->addFnAttr("no-trapping-math", "true");
    slowFn->addFnAttr("fp-contract", "off");
    slowFn->addFnAttr(llvm::Attribute::NoUnwind);
    slowFn->addFnAttr(llvm::Attribute::NoInline);
    slowFn->addFnAttr(llvm::Attribute::Cold);
    llvm::IRBuilder<> sb(llvm::BasicBlock::Create(ctx, "entry", slowFn));
    auto *tmp = sb.CreateAlloca(tsfgValTy);
    tmp->setAlignment(llvm::Align(8));
    sb.CreateAlignedStore(slowFn->getArg(valArgIdx), tmp, llvm::Align(8));
    sb.CreateAlignedStore(slowFn->getArg(valArgIdx + 1), gepByteOffset(sb, i8Ty, tmp, 8), llvm::Align(8));
    llvm::SmallVector<llvm::Value *, 8> callArgs;
    for (unsigned i = 0; i < valArgIdx; ++i) callArgs.push_back(slowFn->getArg(i));
    callArgs.push_back(tmp);
    auto *rc = sb.CreateCall(realOrig, callArgs);
    if (retTy->isVoidTy()) sb.CreateRetVoid();
    else sb.CreateRet(rc);
    w64SlowMap[name] = slowFn;
    return slowFn;
  };

  auto bridgeValPtrOrig = [&](const char *name, llvm::Type *retTy,
                              llvm::ArrayRef<llvm::Type *> pairArgs, unsigned valArgIdx,
                              llvm::Function *&slowOut) -> llvm::Function * {
    slowOut = nullptr;
    auto *realOrig = llvmMod.getFunction(name);
    if (!realOrig || !realOrig->isDeclaration() || realOrig->use_empty()) return nullptr;
    if (!isWin64) {
      if (realOrig->getReturnType() != retTy || realOrig->arg_size() != pairArgs.size()) return nullptr;
      slowOut = realOrig;
      return realOrig;
    }
    if (realOrig->getReturnType() != retTy || realOrig->arg_size() != valArgIdx + 1) return nullptr;
    slowOut = getSlowValPtrCallee(name, retTy, pairArgs, valArgIdx);
    auto *pairOrig = llvm::Function::Create(
        llvm::FunctionType::get(retTy, pairArgs, false),
        llvm::GlobalValue::InternalLinkage, std::string("__tsfg_w64_pair_") + name, &llvmMod);
    llvm::SmallVector<llvm::CallBase *, 32> sites;
    for (llvm::User *u : realOrig->users()) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u);
          cb && cb->getCalledFunction() == realOrig && cb->getFunction() != slowOut) {
        sites.push_back(cb);
      }
    }
    for (llvm::CallBase *cb : sites) {
      llvm::IRBuilder<> ib(cb);
      llvm::Value *valPtr = cb->getArgOperand(valArgIdx);
      auto *lo = ib.CreateAlignedLoad(i64Ty, valPtr, llvm::Align(8));
      auto *hi = ib.CreateAlignedLoad(i64Ty, gepByteOffset(ib, i8Ty, valPtr, 8), llvm::Align(8));
      llvm::SmallVector<llvm::Value *, 8> callArgs;
      for (unsigned i = 0; i < valArgIdx; ++i) callArgs.push_back(cb->getArgOperand(i));
      callArgs.push_back(lo);
      callArgs.push_back(hi);
      auto *newCall = ib.CreateCall(pairOrig, callArgs);
      if (!retTy->isVoidTy()) cb->replaceAllUsesWith(newCall);
      cb->eraseFromParent();
    }
    return pairOrig;
  };

  auto finalizeBridgedOrig = [&](llvm::Function *pairOrig, llvm::Function *slowOut) {
    if (!isWin64 || !pairOrig || pairOrig == slowOut) return;
    llvm::SmallVector<llvm::CallBase *, 16> rem;
    for (llvm::User *u : pairOrig->users()) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) rem.push_back(cb);
    }
    for (llvm::CallBase *cb : rem) cb->setCalledFunction(slowOut);
    if (pairOrig->use_empty()) pairOrig->eraseFromParent();
  };

  // 0a. tsfg_rt_push_shadow_frame(ptr eng, ptr sf) -> void
  if (auto *orig = llvmMod.getFunction("tsfg_rt_push_shadow_frame");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_push_sf", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sf = w->getArg(1);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *ok = b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(sf, nullPtr));
    b.CreateCondBr(ok, okB, doneB, hotWeights);
    b.SetInsertPoint(okB);
    auto *topPtr = loadFastHdrPtr(b, eng, 64);
    auto *oldTop = ldScoped(b, ptrTy, topPtr, asGcCtrl, naGcCtrl);
    stScoped(b, oldTop, gepByteOffset(b, i8Ty, sf, 32), asGcCtrl, naGcCtrl);
    stScoped(b, sf, topPtr, asGcCtrl, naGcCtrl);
    b.CreateBr(doneB);
    b.SetInsertPoint(doneB);
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
  }

  // 0b. tsfg_rt_pop_shadow_frame(ptr eng, ptr sf) -> void
  if (auto *orig = llvmMod.getFunction("tsfg_rt_pop_shadow_frame");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_pop_sf", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sf = w->getArg(1);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *ok = b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(sf, nullPtr));
    b.CreateCondBr(ok, chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *topPtr = loadFastHdrPtr(b, eng, 64);
    auto *curTop = ldScoped(b, ptrTy, topPtr, asGcCtrl, naGcCtrl);
    b.CreateCondBr(b.CreateICmpEQ(curTop, sf), fastB, slowB, hotWeights);
    b.SetInsertPoint(fastB);
    auto *prevPtr = gepByteOffset(b, i8Ty, sf, 32);
    auto *prev = ldScoped(b, ptrTy, prevPtr, asGcCtrl, naGcCtrl);
    stScoped(b, prev, topPtr, asGcCtrl, naGcCtrl);
    stScoped(b, nullPtr, prevPtr, asGcCtrl, naGcCtrl);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    b.CreateCall(orig, {eng, sf});
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
  }

  // 0c. tsfg_rt_gc_safepoint(ptr eng) -> void
  if (auto *orig = llvmMod.getFunction("tsfg_rt_gc_safepoint");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_gc_safepoint", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *sfB = llvm::BasicBlock::Create(ctx, "sf", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *skipB = llvm::BasicBlock::Create(ctx, "skip", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateICmpNE(eng, nullPtr), sfB, skipB, hotWeights);
    b.SetInsertPoint(sfB);
    auto *top = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 64), asGcCtrl, naGcCtrl);
    b.CreateCondBr(b.CreateICmpNE(top, nullPtr), chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *pcOff = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, top, 8), asGcCtrl, naGcCtrl);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yBytes = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 88), asGcCtrl, naGcCtrl);
    auto *cur = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 136), asGcCtrl, naGcCtrl);
    auto *synced = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 224), asGcCtrl, naGcCtrl);
    auto *pending = b.CreateSelect(b.CreateICmpUGT(cur, synced), b.CreateSub(cur, synced), b.getInt64(0));
    auto *effYBytes = b.CreateAdd(yBytes, pending);
    auto *yThr = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 96), asGcCtrl, naGcCtrl);
    auto *yLen = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 104), asGcCtrl, naGcCtrl);
    auto *yObjThr = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 112), asGcCtrl, naGcCtrl);
    auto *noCollect = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(pcOff, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateICmpULT(effYBytes, yThr), b.CreateICmpULT(yLen, yObjThr)));
    b.CreateCondBr(noCollect, skipB, slowB, hotWeights);
    b.SetInsertPoint(skipB);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
  }

  // 1. tsfg_rt_get_trap(ptr eng) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_get_trap"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_get_trap", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", w));
    auto *tcPtr = loadFastHdrPtr(b, w->getArg(0), 16);
    auto *tc = ldScoped(b, i32Ty, tcPtr, asTrap, naTrap);
    b.CreateRet(tc);
    inlineAllCallsToWrapper(orig, w);
  }

  // 2. tsfg_rt_has_exc(ptr eng) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_has_exc"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_has_exc", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", w));
    auto *excPtr = loadFastHdrPtr(b, w->getArg(0), 24);
    auto *exc8 = ldScoped(b, i8Ty, excPtr, asTrap, naTrap);
    auto *nz = b.CreateICmpNE(exc8, b.getInt8(0));
    b.CreateRet(b.CreateZExt(nz, i32Ty));
    inlineAllCallsToWrapper(orig, w);
  }

  // 3. tsfg_rt_fuel_step(ptr eng, i32 cost) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_fuel_step"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_fuel_step", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *cost32 = w->getArg(1);
    llvm::Value *cost64 = b.CreateZExt(cost32, i64Ty);
    auto *tcPtr = loadFastHdrPtr(b, eng, 16);
    auto *tc = ldScoped(b, i32Ty, tcPtr, asTrap, naTrap);
    auto *fuelPtr = loadFastHdrPtr(b, eng, 0);
    auto *fuel = ldScoped(b, i64Ty, fuelPtr, asFuel, naFuel);
    auto *ok = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpUGE(fuel, cost64));
    b.CreateCondBr(ok, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    stScoped(b, b.CreateSub(fuel, cost64), fuelPtr, asFuel, naFuel);
    auto *totPtr = loadFastHdrPtr(b, eng, 8);
    auto *tot = ldScoped(b, i64Ty, totPtr, asFuel, naFuel);
    auto *uaddSat = llvm::Intrinsic::getOrInsertDeclaration(&llvmMod, llvm::Intrinsic::uadd_sat, {i64Ty});
    stScoped(b, b.CreateCall(uaddSat, {tot, cost64}), totPtr, asFuel, naFuel);
    b.CreateRet(b.getInt32(0));

    b.SetInsertPoint(slowB);
    b.CreateRet(b.CreateCall(orig, {eng, cost32}));
    inlineAllCallsToWrapper(orig, w);
  }

  // 3b. __tsfg_rt_fuel_loop_begin(ptr eng) -> i64
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_fuel_loop_begin"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_fuel_loop_begin", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *ldB = llvm::BasicBlock::Create(ctx, "ld", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    b.CreateCondBr(b.CreateICmpNE(eng, llvm::ConstantPointerNull::get(ptrTy)), ldB, doneB, hotWeights);
    b.SetInsertPoint(ldB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *fuel = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 0), asFuel, naFuel);
    auto *initF = b.CreateSelect(b.CreateICmpEQ(tc, b.getInt32(0)), fuel, b.getInt64(0));
    b.CreateBr(doneB);
    b.SetInsertPoint(doneB);
    auto *phi = b.CreatePHI(i64Ty, 2);
    phi->addIncoming(b.getInt64(0), entry);
    phi->addIncoming(initF, ldB);
    b.CreateRet(phi);
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 3c. __tsfg_rt_fuel_loop_commit(ptr eng, i64 newFuel, i64 consumed) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_fuel_loop_commit"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_fuel_loop_commit", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", w));
    llvm::Value *eng = w->getArg(0);
    llvm::Value *newFuel = w->getArg(1);
    llvm::Value *consumed = w->getArg(2);
    auto *fuelPtr = loadFastHdrPtr(b, eng, 0);
    stScoped(b, newFuel, fuelPtr, asFuel, naFuel);
    auto *totPtr = loadFastHdrPtr(b, eng, 8);
    auto *tot = ldScoped(b, i64Ty, totPtr, asFuel, naFuel);
    auto *uaddSat = llvm::Intrinsic::getOrInsertDeclaration(&llvmMod, llvm::Intrinsic::uadd_sat, {i64Ty});
    auto *satVal = b.CreateCall(uaddSat, {tot, consumed});
    satVal->setMetadata("tsfg.hoisted_fuel_wb",
                        llvm::MDNode::get(ctx, {llvm::MDString::get(ctx, "tsfg.hoisted_fuel_wb")}));
    auto *totSt = stScoped(b, satVal, totPtr, asFuel, naFuel);
    totSt->setMetadata(llvm::LLVMContext::MD_annotation,
                       llvm::MDNode::get(ctx, {llvm::MDString::get(ctx, "tsfg.hoisted_fuel_wb")}));
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }


  auto isCompact8Word = [&](llvm::IRBuilder<> &b, llvm::Value *w0) -> llvm::Value * {
    if (!useC8) return b.getFalse();
    auto *m = b.getInt64(0xC000000000000000ULL);
    return b.CreateICmpEQ(b.CreateAnd(w0, m), m);
  };
  // Outlined cold old->old write-barrier skip helper: returns true when `child` is `.old`
  // across 8B CompactObj8 (+2), 16B CompactObj16 (+14), and 112B GcObject (+105).
  // Kept `noinline cold` so inline barrier sites shrink instead of duplicating 4 blocks each.
  llvm::Function *wbChildIsOldFn = nullptr;
  auto getOrCreateWbChildIsOldFn = [&]() -> llvm::Function * {
    if (wbChildIsOldFn) return wbChildIsOldFn;
    if (auto *existing = llvmMod.getFunction("__tsfg_wb_child_is_old")) {
      wbChildIsOldFn = existing;
      return existing;
    }
    auto *i1Ty = llvm::Type::getInt1Ty(ctx);
    auto *ft = llvm::FunctionType::get(i1Ty, {ptrTy}, false);
    auto *fn = llvm::Function::Create(ft, llvm::GlobalValue::InternalLinkage,
                                      "__tsfg_wb_child_is_old", &llvmMod);
    stampFastInlineHelperAttrs(fn, targetCpu, defaultFeatures);
    fn->removeFnAttr(llvm::Attribute::AlwaysInline);
    fn->addFnAttr(llvm::Attribute::NoInline);
    fn->addFnAttr(llvm::Attribute::Cold);
    fn->addFnAttr(llvm::Attribute::NoUnwind);
    fn->addFnAttr(llvm::Attribute::WillReturn);
    fn->addFnAttr(llvm::Attribute::NoFree);
    if (isWin64) fn->addFnAttr(llvm::Attribute::NoRedZone);
    fn->setMemoryEffects(llvm::MemoryEffects::argMemOnly(llvm::ModRefInfo::Ref));
    fn->setCallingConv(llvm::CallingConv::PreserveMost);
    llvm::Value *c = fn->getArg(0);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *notC8B = llvm::BasicBlock::Create(ctx, "nc8", fn);
    auto *c16B = llvm::BasicBlock::Create(ctx, "c16", fn);
    auto *gcB = llvm::BasicBlock::Create(ctx, "gc", fn);
    llvm::IRBuilder<> hb(entry);
    auto *cid = ldScoped(hb, i64Ty, c, asGcHdr, naGcHdr);
    if (useC8) {
      auto *c8B = llvm::BasicBlock::Create(ctx, "c8", fn);
      hb.CreateCondBr(isCompact8Word(hb, cid), c8B, notC8B);
      hb.SetInsertPoint(c8B);
      auto *cf8 = ldScoped(hb, i8Ty, gepByteOffset(hb, i8Ty, c, 2), asGcHdr, naGcHdr);
      hb.CreateRet(hb.CreateICmpNE(hb.CreateAnd(cf8, hb.getInt8(0x01)), hb.getInt8(0)));
    } else {
      hb.CreateBr(notC8B);
    }
    hb.SetInsertPoint(notC8B);
    hb.CreateCondBr(hb.CreateICmpSLT(cid, hb.getInt64(0)), c16B, gcB);
    hb.SetInsertPoint(c16B);
    auto *cf16 = ldScoped(hb, i8Ty, gepByteOffset(hb, i8Ty, c, 14), asGcHdr, naGcHdr);
    hb.CreateRet(hb.CreateICmpNE(hb.CreateAnd(cf16, hb.getInt8(0x01)), hb.getInt8(0)));
    hb.SetInsertPoint(gcB);
    auto *cg = ldScoped(hb, i8Ty, gepByteOffset(hb, i8Ty, c, 105), asGcHdr, naGcHdr);
    hb.CreateRet(hb.CreateICmpNE(cg, hb.getInt8(0)));
    wbChildIsOldFn = fn;
    return fn;
  };
  auto emitChildIsOldBranch = [&](llvm::IRBuilder<> &b, llvm::Function *w, llvm::Value *child,
                                  llvm::BasicBlock *oldB, llvm::BasicBlock *youngB,
                                  bool checkNull, const char *pfx) {
    llvm::BasicBlock *chkB = b.GetInsertBlock();
    if (checkNull) {
      auto *nnB = llvm::BasicBlock::Create(ctx, std::string(pfx) + ".cnn", w);
      b.CreateCondBr(b.CreateICmpEQ(child, llvm::ConstantPointerNull::get(ptrTy)), oldB, nnB, hotWeights);
      chkB = nnB;
    }
    b.SetInsertPoint(chkB);
    auto *cc = b.CreateCall(getOrCreateWbChildIsOldFn(), {child});
    cc->setCallingConv(llvm::CallingConv::PreserveMost);
    cc->addFnAttr(llvm::Attribute::NoInline);
    cc->addFnAttr(llvm::Attribute::Cold);
    tagScope(cc, asGcHdr, naGcHdr);
    b.CreateCondBr(cc, oldB, youngB, hotWeights);
  };
  // 4. tsfg_rt_obj_type_id(ptr obj) -> i64 (supports 8B CompactObj8, 16B CompactObj16, and 112B GcObject!)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_obj_type_id"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_type_id", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *c8B = llvm::BasicBlock::Create(ctx, "c8", w);
    auto *notC8B = llvm::BasicBlock::Create(ctx, "not.c8", w);
    auto *c16B = llvm::BasicBlock::Create(ctx, "c16", w);
    auto *fullB = llvm::BasicBlock::Create(ctx, "full", w);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, nullB, hotWeights);
    b.SetInsertPoint(okB);
    auto *idWord = ldScoped(b, i64Ty, obj, asGcHdr, naGcHdr);
    b.CreateCondBr(isCompact8Word(b, idWord), c8B, notC8B);
    b.SetInsertPoint(c8B);
    b.CreateRet(b.CreateAnd(idWord, b.getInt64(0xFFFFULL)));
    b.SetInsertPoint(notC8B);
    b.CreateCondBr(allObjsC16 ? b.getTrue() : b.CreateICmpSLT(idWord, b.getInt64(0)), c16B, fullB);
    b.SetInsertPoint(c16B);
    b.CreateRet(b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr), i64Ty));
    b.SetInsertPoint(fullB);
    b.CreateRet(ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr));
    b.SetInsertPoint(nullB);
    b.CreateRet(b.getInt64(0));
    inlineAllCallsToWrapper(orig, w);
  }

  // 5. tsfg_rt_obj_get_scalar(ptr obj, i32 idx) -> i64 (supports 8B CompactObj8 + 16B CompactObj16 + 112B GcObject)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_obj_get_scalar"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_scalar", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *c8B = llvm::BasicBlock::Create(ctx, "c8", w);
    auto *c8OkB = llvm::BasicBlock::Create(ctx, "c8.ok", w);
    auto *notC8B = llvm::BasicBlock::Create(ctx, "not.c8", w);
    auto *c16B = llvm::BasicBlock::Create(ctx, "c16", w);
    auto *c16OkB = llvm::BasicBlock::Create(ctx, "c16.ok", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *zeroB = llvm::BasicBlock::Create(ctx, "zero", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *idx64 = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), dispB, zeroB, hotWeights);
    b.SetInsertPoint(dispB);
    auto *idWord = ldScoped(b, i64Ty, obj, asGcHdr, naGcHdr);
    b.CreateCondBr(isCompact8Word(b, idWord), c8B, notC8B);
    b.SetInsertPoint(c8B);
    auto *c8Len = b.CreateAnd(b.CreateLShr(idWord, b.getInt64(24)), b.getInt64(0xFULL));
    b.CreateCondBr(b.CreateICmpULT(idx64, c8Len), c8OkB, zeroB, hotWeights);
    b.SetInsertPoint(c8OkB);
    auto *c8Base = gepByteOffset(b, i8Ty, obj, 8);
    b.CreateRet(ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, c8Base, idx64), asPay, naPay));
    b.SetInsertPoint(notC8B);
    b.CreateCondBr(allObjsC16 ? b.getTrue() : b.CreateICmpSLT(idWord, b.getInt64(0)), c16B, chkB);
    b.SetInsertPoint(c16B);
    auto *c16Len = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 12), asGcHdr, naGcHdr), i64Ty);
    b.CreateCondBr(b.CreateICmpULT(idx64, c16Len), c16OkB, zeroB, hotWeights);
    b.SetInsertPoint(c16OkB);
    auto *c16Base = gepByteOffset(b, i8Ty, obj, 16);
    b.CreateRet(ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, c16Base, idx64), asPay, naPay));
    b.SetInsertPoint(chkB);
    auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, slen), okB, zeroB, hotWeights);
    b.SetInsertPoint(okB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);
    b.CreateRet(ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, idx64), asPay, naPay));
    b.SetInsertPoint(zeroB);
    b.CreateRet(b.getInt64(0));
    inlineAllCallsToWrapper(orig, w);
  }

  // 6. tsfg_rt_obj_set_scalar(ptr obj, i32 idx, i64 val) -> void (supports 8B CompactObj8 + 16B CompactObj16 + 112B GcObject)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_obj_set_scalar"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_scalar", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *c8B = llvm::BasicBlock::Create(ctx, "c8", w);
    auto *c8OkB = llvm::BasicBlock::Create(ctx, "c8.ok", w);
    auto *notC8B = llvm::BasicBlock::Create(ctx, "not.c8", w);
    auto *c16B = llvm::BasicBlock::Create(ctx, "c16", w);
    auto *c16OkB = llvm::BasicBlock::Create(ctx, "c16.ok", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *idx64 = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), dispB, doneB, hotWeights);
    b.SetInsertPoint(dispB);
    auto *idWord = ldScoped(b, i64Ty, obj, asGcHdr, naGcHdr);
    b.CreateCondBr(isCompact8Word(b, idWord), c8B, notC8B);
    b.SetInsertPoint(c8B);
    auto *c8Len = b.CreateAnd(b.CreateLShr(idWord, b.getInt64(24)), b.getInt64(0xFULL));
    b.CreateCondBr(b.CreateICmpULT(idx64, c8Len), c8OkB, doneB, hotWeights);
    b.SetInsertPoint(c8OkB);
    auto *c8Base = gepByteOffset(b, i8Ty, obj, 8);
    stScoped(b, w->getArg(2), b.CreateInBoundsGEP(i64Ty, c8Base, idx64), asPay, naPay);
    b.CreateBr(doneB);
    b.SetInsertPoint(notC8B);
    b.CreateCondBr(allObjsC16 ? b.getTrue() : b.CreateICmpSLT(idWord, b.getInt64(0)), c16B, chkB);
    b.SetInsertPoint(c16B);
    auto *c16Len = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 12), asGcHdr, naGcHdr), i64Ty);
    b.CreateCondBr(b.CreateICmpULT(idx64, c16Len), c16OkB, doneB, hotWeights);
    b.SetInsertPoint(c16OkB);
    auto *c16Base = gepByteOffset(b, i8Ty, obj, 16);
    stScoped(b, w->getArg(2), b.CreateInBoundsGEP(i64Ty, c16Base, idx64), asPay, naPay);
    b.CreateBr(doneB);
    b.SetInsertPoint(chkB);
    auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, slen), okB, doneB, hotWeights);
    b.SetInsertPoint(okB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);
    stScoped(b, w->getArg(2), b.CreateInBoundsGEP(i64Ty, sptr, idx64), asPay, naPay);
    b.CreateBr(doneB);
    b.SetInsertPoint(doneB);
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
  }

  // 7. tsfg_rt_obj_get_ref(ptr obj, i32 idx) -> ptr (supports 8B CompactObj8 + 16B CompactObj16 + 112B GcObject)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_obj_get_ref"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_ref", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *c8B = llvm::BasicBlock::Create(ctx, "c8", w);
    auto *c8OkB = llvm::BasicBlock::Create(ctx, "c8.ok", w);
    auto *notC8B = llvm::BasicBlock::Create(ctx, "not.c8", w);
    auto *c16B = llvm::BasicBlock::Create(ctx, "c16", w);
    auto *c16OkB = llvm::BasicBlock::Create(ctx, "c16.ok", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *idx64 = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), dispB, nullB, hotWeights);
    b.SetInsertPoint(dispB);
    auto *idWord = ldScoped(b, i64Ty, obj, asGcHdr, naGcHdr);
    b.CreateCondBr(isCompact8Word(b, idWord), c8B, notC8B);
    b.SetInsertPoint(c8B);
    auto *c8Shape = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 3), asGcHdr, naGcHdr), i64Ty);
    auto *c8ELen = b.CreateLShr(c8Shape, b.getInt64(4));
    b.CreateCondBr(b.CreateICmpULT(idx64, c8ELen), c8OkB, nullB, hotWeights);
    b.SetInsertPoint(c8OkB);
    auto *c8SLen = b.CreateAnd(c8Shape, b.getInt64(0xFULL));
    auto *c8EOff = b.CreateAdd(b.getInt64(8), b.CreateShl(c8SLen, b.getInt64(3)));
    auto *c8EPtr = b.CreateInBoundsGEP(i8Ty, obj, c8EOff);
    b.CreateRet(ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, c8EPtr, idx64), asPay, naPay));
    b.SetInsertPoint(notC8B);
    b.CreateCondBr(allObjsC16 ? b.getTrue() : b.CreateICmpSLT(idWord, b.getInt64(0)), c16B, chkB);
    b.SetInsertPoint(c16B);
    auto *c16ELen = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 13), asGcHdr, naGcHdr), i64Ty);
    b.CreateCondBr(b.CreateICmpULT(idx64, c16ELen), c16OkB, nullB, hotWeights);
    b.SetInsertPoint(c16OkB);
    auto *c16SLen = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 12), asGcHdr, naGcHdr), i64Ty);
    auto *c16EOff = b.CreateAdd(b.getInt64(16), b.CreateShl(c16SLen, b.getInt64(3)));
    auto *c16EPtr = b.CreateInBoundsGEP(i8Ty, obj, c16EOff);
    b.CreateRet(ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, c16EPtr, idx64), asPay, naPay));
    b.SetInsertPoint(chkB);
    auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, elen), okB, nullB, hotWeights);
    b.SetInsertPoint(okB);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);
    b.CreateRet(ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay));
    b.SetInsertPoint(nullB);
    b.CreateRet(llvm::ConstantPointerNull::get(ptrTy));
    inlineAllCallsToWrapper(orig, w);
  }

  // 7b. tsfg_rt_obj_set_ref(ptr eng, ptr obj, i32 idx, ptr child) -> void
  // Inline generational write barrier matching GenGc.writeEdgeFast across 8B CompactObj8, 16B CompactObj16, and 112B GcObject!
  if (auto *orig = llvmMod.getFunction("tsfg_rt_obj_set_ref"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_ref", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *c8B = llvm::BasicBlock::Create(ctx, "c8", w);
    auto *c8WbB = llvm::BasicBlock::Create(ctx, "c8.wb", w);
    auto *c8StB = llvm::BasicBlock::Create(ctx, "c8.st", w);
    auto *notC8B = llvm::BasicBlock::Create(ctx, "not.c8", w);
    auto *c16B = llvm::BasicBlock::Create(ctx, "c16", w);
    auto *c16WbB = llvm::BasicBlock::Create(ctx, "c16.wb", w);
    auto *c16StB = llvm::BasicBlock::Create(ctx, "c16.st", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *wbB = llvm::BasicBlock::Create(ctx, "wb", w);
    auto *stB = llvm::BasicBlock::Create(ctx, "st", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    auto *noopDoneB = llvm::BasicBlock::Create(ctx, "noop.done", w);
    auto *oobChkB = llvm::BasicBlock::Create(ctx, "oob.chk", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *obj = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *child = w->getArg(3);
    llvm::Value *idx64 = b.CreateZExt(idx32, i64Ty);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *okPtrs = b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(obj, nullPtr));
    b.CreateCondBr(okPtrs, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *idWord = ldScoped(b, i64Ty, obj, asGcHdr, naGcHdr);
    b.CreateCondBr(isCompact8Word(b, idWord), c8B, notC8B);

    b.SetInsertPoint(c8B);
    auto *c8Shape = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 3), asGcHdr, naGcHdr), i64Ty);
    auto *c8ELen = b.CreateLShr(c8Shape, b.getInt64(4));
    b.CreateCondBr(b.CreateICmpULT(idx64, c8ELen), c8WbB, oobChkB, hotWeights);

    b.SetInsertPoint(c8WbB);
    auto *c8Marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *c8Flags = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 2), asGcHdr, naGcHdr);
    auto *c8NoRemChk = llvm::BasicBlock::Create(ctx, "c8.norem", w);
    auto *c8ChildChk = llvm::BasicBlock::Create(ctx, "c8.cchk", w);
    b.CreateCondBr(b.CreateICmpEQ(c8Marking, b.getInt8(0)), c8NoRemChk, slowB, hotWeights);
    b.SetInsertPoint(c8NoRemChk);
    b.CreateCondBr(b.CreateICmpNE(b.CreateAnd(c8Flags, b.getInt8(0x09)), b.getInt8(0x01)),
                   c8StB, c8ChildChk, hotWeights);
    b.SetInsertPoint(c8ChildChk);
    emitChildIsOldBranch(b, w, child, c8StB, slowB, /*checkNull=*/true, "c8");

    b.SetInsertPoint(c8StB);
    auto *c8SLen = b.CreateAnd(c8Shape, b.getInt64(0xFULL));
    auto *c8EOff = b.CreateAdd(b.getInt64(8), b.CreateShl(c8SLen, b.getInt64(3)));
    auto *c8EPtr = b.CreateInBoundsGEP(i8Ty, obj, c8EOff);
    stScoped(b, child, b.CreateInBoundsGEP(ptrTy, c8EPtr, idx64), asPay, naPay);
    b.CreateRetVoid();

    b.SetInsertPoint(notC8B);
    b.CreateCondBr(allObjsC16 ? b.getTrue() : b.CreateICmpSLT(idWord, b.getInt64(0)), c16B, chkB);

    b.SetInsertPoint(c16B);
    auto *c16ELen = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 13), asGcHdr, naGcHdr), i64Ty);
    b.CreateCondBr(b.CreateICmpULT(idx64, c16ELen), c16WbB, oobChkB, hotWeights);

    b.SetInsertPoint(c16WbB);
    auto *c16Marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *c16Flags = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 14), asGcHdr, naGcHdr);
    auto *c16NoRemChk = llvm::BasicBlock::Create(ctx, "c16.norem", w);
    auto *c16ChildChk = llvm::BasicBlock::Create(ctx, "c16.cchk", w);
    b.CreateCondBr(b.CreateICmpEQ(c16Marking, b.getInt8(0)), c16NoRemChk, slowB, hotWeights);
    b.SetInsertPoint(c16NoRemChk);
    b.CreateCondBr(b.CreateICmpNE(b.CreateAnd(c16Flags, b.getInt8(0x09)), b.getInt8(0x01)),
                   c16StB, c16ChildChk, hotWeights);
    b.SetInsertPoint(c16ChildChk);
    emitChildIsOldBranch(b, w, child, c16StB, slowB, /*checkNull=*/true, "c16");

    b.SetInsertPoint(c16StB);
    auto *c16SLen = b.CreateZExt(ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 12), asGcHdr, naGcHdr), i64Ty);
    auto *c16EOff = b.CreateAdd(b.getInt64(16), b.CreateShl(c16SLen, b.getInt64(3)));
    auto *c16EPtr = b.CreateInBoundsGEP(i8Ty, obj, c16EOff);
    stScoped(b, child, b.CreateInBoundsGEP(ptrTy, c16EPtr, idx64), asPay, naPay);
    b.CreateRetVoid();

    b.SetInsertPoint(chkB);
    auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, elen), wbB, oobChkB, hotWeights);
    b.SetInsertPoint(oobChkB);
    b.CreateCondBr(b.CreateICmpEQ(child, nullPtr), noopDoneB, slowB, hotWeights);
    b.SetInsertPoint(noopDoneB);
    b.CreateRetVoid();
    b.SetInsertPoint(wbB);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);
    auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);
    auto *wbNoMarkB = llvm::BasicBlock::Create(ctx, "wb.nomark", w);
    auto *wbChildChk = llvm::BasicBlock::Create(ctx, "wb.cchk", w);
    b.CreateCondBr(b.CreateICmpEQ(marking, b.getInt8(0)), wbNoMarkB, slowB, hotWeights);
    b.SetInsertPoint(wbNoMarkB);
    b.CreateCondBr(b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))),
                   stB, wbChildChk, hotWeights);
    b.SetInsertPoint(wbChildChk);
    emitChildIsOldBranch(b, w, child, stB, slowB, /*checkNull=*/true, "g112");
    b.SetInsertPoint(stB);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);
    stScoped(b, child, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    b.CreateCall(orig, {eng, obj, idx32, child});
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
  }

  // 7c. __tsfg_rt_obj_get_scalar_gc112(ptr obj, i32 idx) -> i64 (known 112B internal runtime container)
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_scalar_gc112"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_scalar_gc112", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *zeroB = llvm::BasicBlock::Create(ctx, "zero", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *idx64 = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), chkB, zeroB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, slen), okB, zeroB, hotWeights);
    b.SetInsertPoint(okB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);
    b.CreateRet(ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, idx64), asPay, naPay));
    b.SetInsertPoint(zeroB);
    b.CreateRet(b.getInt64(0));
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 7d. __tsfg_rt_obj_set_scalar_gc112(ptr obj, i32 idx, i64 val) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_scalar_gc112"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_scalar_gc112", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *idx64 = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), chkB, doneB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, slen), okB, doneB, hotWeights);
    b.SetInsertPoint(okB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);
    stScoped(b, w->getArg(2), b.CreateInBoundsGEP(i64Ty, sptr, idx64), asPay, naPay);
    b.CreateBr(doneB);
    b.SetInsertPoint(doneB);
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 7e. __tsfg_rt_obj_get_ref_gc112(ptr obj, i32 idx) -> ptr
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_ref_gc112"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_ref_gc112", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *idx64 = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), chkB, nullB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, elen), okB, nullB, hotWeights);
    b.SetInsertPoint(okB);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);
    b.CreateRet(ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay));
    b.SetInsertPoint(nullB);
    b.CreateRet(llvm::ConstantPointerNull::get(ptrTy));
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 7f. __tsfg_rt_obj_set_ref_gc112(ptr eng, ptr obj, i32 idx, ptr child) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_ref_gc112"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto setRefSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_obj_set_ref", llvm::FunctionType::get(llvm::Type::getVoidTy(ctx), {ptrTy, ptrTy, i32Ty, ptrTy}, false));
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_ref_gc112", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *wbB = llvm::BasicBlock::Create(ctx, "wb", w);
    auto *stB = llvm::BasicBlock::Create(ctx, "st", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *obj = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *child = w->getArg(3);
    llvm::Value *idx64 = b.CreateZExt(idx32, i64Ty);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(obj, nullPtr)), chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpULT(idx64, elen), wbB, slowB, hotWeights);
    b.SetInsertPoint(wbB);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);
    auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);
    auto *wbNoMarkB = llvm::BasicBlock::Create(ctx, "wb.nomark", w);
    auto *wbChildChk = llvm::BasicBlock::Create(ctx, "wb.cchk", w);
    b.CreateCondBr(b.CreateICmpEQ(marking, b.getInt8(0)), wbNoMarkB, slowB, hotWeights);
    b.SetInsertPoint(wbNoMarkB);
    b.CreateCondBr(b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))),
                   stB, wbChildChk, hotWeights);
    b.SetInsertPoint(wbChildChk);
    emitChildIsOldBranch(b, w, child, stB, slowB, /*checkNull=*/true, "g112f");
    b.SetInsertPoint(stB);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);
    stScoped(b, child, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    b.CreateCall(setRefSlow, {eng, obj, idx32, child});
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }


  // 8. tsfg_rt_array_len(ptr arr) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_array_len"); orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_array_len", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *arr = w->getArg(0);
    b.CreateCondBr(b.CreateICmpNE(arr, llvm::ConstantPointerNull::get(ptrTy)), chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(2)), fastB, slowB, hotWeights);
    b.SetInsertPoint(fastB);
    b.CreateRet(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr));
    b.SetInsertPoint(slowB);
    b.CreateRet(b.CreateCall(orig, {arr}));
    inlineAllCallsToWrapper(orig, w);
  }

  const auto *packedAllocFn = llvmMod.getFunction("tsfg_rt_alloc_packed_array");
  const auto *byteAllocFn = llvmMod.getFunction("tsfg_rt_alloc_byte_array");
  uint32_t modPackedKindsMask = 0;
  if (byteAllocFn && !byteAllocFn->use_empty()) {
    modPackedKindsMask |= (1u << 1);
  }
  if (packedAllocFn && !packedAllocFn->use_empty()) {
    for (const llvm::User *u : packedAllocFn->users()) {
      const auto *cb = llvm::dyn_cast<llvm::CallBase>(u);
      if (cb && cb->getCalledFunction() == packedAllocFn && cb->arg_size() >= 2) {
        if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1))) {
          uint64_t kv = ci->getZExtValue();
          if (kv > 0 && kv < 16) modPackedKindsMask |= (1u << static_cast<uint32_t>(kv));
          else modPackedKindsMask = 0xFFFFu;
        } else {
          modPackedKindsMask = 0xFFFFu;
        }
      } else {
        modPackedKindsMask = 0xFFFFu;
      }
    }
  }
  const bool modHasPackedArrayAlloc = (modPackedKindsMask != 0);

  // Helper builder to emit packed/boxed array element read from verified (arr, idx64)
  auto emitArrayReadFromVerified = [&](llvm::Function *w, llvm::BasicBlock *startB,
                                       llvm::Value *arr, llvm::Value *idx64,
                                       llvm::BasicBlock *slowB) {
    llvm::IRBuilder<> b(startB);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *boxB = llvm::BasicBlock::Create(ctx, "arr.box", w);
    if (!modHasPackedArrayAlloc) {
      b.CreateCondBr(b.CreateICmpEQ(aux64, b.getInt64(0)), boxB, slowB, hotWeights);
      b.SetInsertPoint(boxB);
      auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *i2 = b.CreateShl(idx64, b.getInt64(1));
      auto *meta = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, i2), asPay, naPay);
      auto *tag16 = b.CreateTrunc(meta, i16Ty);
      auto *isMng = emitIsManagedTag16(b, tag16);
      auto *mngB = llvm::BasicBlock::Create(ctx, "arr.box.mng", w);
      auto *sclB = llvm::BasicBlock::Create(ctx, "arr.box.scl", w);
      b.CreateCondBr(isMng, mngB, sclB);

      b.SetInsertPoint(mngB);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *ep = ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      b.CreateRet(makePair(b, pairTy, meta, b.CreatePtrToInt(ep, i64Ty)));

      b.SetInsertPoint(sclB);
      auto *pay = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(i2, b.getInt64(1))), asPay, naPay);
      b.CreateRet(makePair(b, pairTy, meta, pay));
      return;
    }
    auto hasK = [&](uint32_t k) { return (modPackedKindsMask & (1u << k)) != 0; };
    auto *u8B = hasK(1) ? llvm::BasicBlock::Create(ctx, "arr.u8", w) : nullptr;
    auto *i8B = hasK(2) ? llvm::BasicBlock::Create(ctx, "arr.i8", w) : nullptr;
    auto *boolB = hasK(3) ? llvm::BasicBlock::Create(ctx, "arr.bool", w) : nullptr;
    auto *i32B = hasK(6) ? llvm::BasicBlock::Create(ctx, "arr.i32", w) : nullptr;
    auto *u32B = hasK(7) ? llvm::BasicBlock::Create(ctx, "arr.u32", w) : nullptr;
    auto *f32B = hasK(8) ? llvm::BasicBlock::Create(ctx, "arr.f32", w) : nullptr;
    auto *i64B = hasK(9) ? llvm::BasicBlock::Create(ctx, "arr.i64", w) : nullptr;
    auto *u64B = hasK(10) ? llvm::BasicBlock::Create(ctx, "arr.u64", w) : nullptr;
    auto *f64B = hasK(11) ? llvm::BasicBlock::Create(ctx, "arr.f64", w) : nullptr;
    auto *ref12B = hasK(12) ? llvm::BasicBlock::Create(ctx, "arr.ref12", w) : nullptr;
    auto *sw = b.CreateSwitch(aux64, slowB, 11);
    sw->addCase(b.getInt64(0), boxB);
    if (u8B) sw->addCase(b.getInt64(1), u8B);
    if (i8B) sw->addCase(b.getInt64(2), i8B);
    if (boolB) sw->addCase(b.getInt64(3), boolB);
    if (i32B) sw->addCase(b.getInt64(6), i32B);
    if (u32B) sw->addCase(b.getInt64(7), u32B);
    if (f32B) sw->addCase(b.getInt64(8), f32B);
    if (i64B) sw->addCase(b.getInt64(9), i64B);
    if (u64B) sw->addCase(b.getInt64(10), u64B);
    if (f64B) sw->addCase(b.getInt64(11), f64B);
    if (ref12B) sw->addCase(b.getInt64(12), ref12B);

    {
      b.SetInsertPoint(boxB);
      auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *i2 = b.CreateShl(idx64, b.getInt64(1));
      auto *meta = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, i2), asPay, naPay);
      auto *tag16 = b.CreateTrunc(meta, i16Ty);
      auto *isMng = emitIsManagedTag16(b, tag16);
      auto *mngB = llvm::BasicBlock::Create(ctx, "arr.box.mng", w);
      auto *sclB = llvm::BasicBlock::Create(ctx, "arr.box.scl", w);
      b.CreateCondBr(isMng, mngB, sclB);

      b.SetInsertPoint(mngB);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *ep = ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      b.CreateRet(makePair(b, pairTy, meta, b.CreatePtrToInt(ep, i64Ty)));

      b.SetInsertPoint(sclB);
      auto *pay = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(i2, b.getInt64(1))), asPay, naPay);
      b.CreateRet(makePair(b, pairTy, meta, pay));
    }
    auto emitPackedRead = [&](llvm::BasicBlock *bb, llvm::Type *ldTy, uint16_t tag, bool isSigned8, bool isBool) {
      if (!bb) return;
      b.SetInsertPoint(bb);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      llvm::Value *raw = ldScoped(b, ldTy, b.CreateInBoundsGEP(ldTy, bptr, idx64), asPay, naPay);
      llvm::Value *hi = nullptr;
      if (isBool) {
        hi = b.CreateZExt(b.CreateICmpNE(raw, b.getInt8(0)), i64Ty);
      } else if (isSigned8) {
        hi = b.CreateZExt(b.CreateSExt(raw, i32Ty), i64Ty);
      } else if (ldTy == i64Ty) {
        hi = raw;
      } else {
        hi = b.CreateZExt(raw, i64Ty);
      }
      b.CreateRet(makePair(b, pairTy, b.getInt64(tag), hi));
    };
    emitPackedRead(u8B, i8Ty, 11, false, false);
    emitPackedRead(i8B, i8Ty, 3, true, false);
    emitPackedRead(boolB, i8Ty, 2, false, true);
    emitPackedRead(i32B, i32Ty, 3, false, false);
    emitPackedRead(u32B, i32Ty, 11, false, false);
    emitPackedRead(f32B, i32Ty, 13, false, false);
    emitPackedRead(i64B, i64Ty, 10, false, false);
    emitPackedRead(u64B, i64Ty, 12, false, false);
    emitPackedRead(f64B, i64Ty, 4, false, false);
    if (ref12B) {
      b.SetInsertPoint(ref12B);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *ep = ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      auto *tag64 = b.CreateSelect(b.CreateICmpNE(ep, llvm::ConstantPointerNull::get(ptrTy)),
                                   b.getInt64(5), b.getInt64(1));
      b.CreateRet(makePair(b, pairTy, tag64, b.CreatePtrToInt(ep, i64Ty)));
    }
  };

  // 9. tsfg_rt_array_get(ptr eng, ptr arr, i32 idx) -> {i64, i64}
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeSretOrig("tsfg_rt_array_get", {ptrTy, ptrTy, i32Ty}, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_array_get", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *ok0 = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                            b.CreateICmpNE(arr, llvm::ConstantPointerNull::get(ptrTy)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(2)), b.CreateICmpULT(idx32, alen));
    auto *idx64 = b.CreateZExt(idx32, i64Ty);
    b.CreateCondBr(ok1, fastB, slowB, hotWeights);

    emitArrayReadFromVerified(w, fastB, arr, idx64, slowB);

    b.SetInsertPoint(slowB);
    { auto *sc = b.CreateCall(slowOut, {eng, arr, idx32}); sc->addFnAttr(llvm::Attribute::NoInline); sc->addFnAttr(llvm::Attribute::Cold); b.CreateRet(sc); }
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 9b. tsfg_rt_span_get_unchecked(ptr eng, ptr sp, i32 idx) -> {i64, i64}
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeSretOrig("tsfg_rt_span_get_unchecked", {ptrTy, ptrTy, i32Ty}, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_span_get_unchk", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sp = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    b.CreateCondBr(b.CreateICmpNE(sp, llvm::ConstantPointerNull::get(ptrTy)), chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 16), asGcHdr, naGcHdr);
    auto *start32 = b.CreateTrunc(ldScoped(b, i64Ty, sptr, asPay, naPay), i32Ty);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 32), asGcHdr, naGcHdr);
    auto *arr = ldScoped(b, ptrTy, eptr, asPay, naPay);
    auto *effIdx64 = b.CreateAdd(b.CreateZExt(start32, i64Ty), b.CreateZExt(idx32, i64Ty));
    b.CreateCondBr(b.CreateICmpNE(arr, llvm::ConstantPointerNull::get(ptrTy)), fastB, slowB, hotWeights);
    emitArrayReadFromVerified(w, fastB, arr, effIdx64, slowB);
    b.SetInsertPoint(slowB);
    { auto *sc = b.CreateCall(slowOut, {eng, sp, idx32}); sc->addFnAttr(llvm::Attribute::NoInline); sc->addFnAttr(llvm::Attribute::Cold); b.CreateRet(sc); }
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // Helper builder to emit packed/boxed scalar AND managed-ref array element write into verified (eng, arr, idx64)
  auto emitArrayWriteFromVerified = [&](llvm::Function *w, llvm::BasicBlock *startB,
                                        llvm::Value *eng, llvm::Value *arr, llvm::Value *idx64,
                                        llvm::Value *lo, llvm::Value *hi,
                                        llvm::BasicBlock *slowB) {
    llvm::IRBuilder<> b(startB);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *vtag = b.CreateTrunc(lo, i16Ty);
    auto *isMng = emitIsManagedTag16(b, vtag);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *mngChkB = llvm::BasicBlock::Create(ctx, "aw.mng.chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "aw.disp", w);
    b.CreateCondBr(isMng, mngChkB, dispB);

    {
      b.SetInsertPoint(mngChkB);
      auto *engOk = b.CreateICmpNE(eng, nullPtr);
      auto *isBoxed = b.CreateAnd(engOk, b.CreateICmpEQ(aux64, b.getInt64(0)));
      auto *mngWbB = llvm::BasicBlock::Create(ctx, "aw.mng.wb", w);
      if ((modPackedKindsMask & (1u << 12)) != 0) {
        auto *chk12B = llvm::BasicBlock::Create(ctx, "aw.mng.c12", w);
        auto *wb12B = llvm::BasicBlock::Create(ctx, "aw.mng.wb12", w);
        auto *st12B = llvm::BasicBlock::Create(ctx, "aw.mng.st12", w);
        b.CreateCondBr(isBoxed, mngWbB, chk12B);
        b.SetInsertPoint(chk12B);
        auto *isRef12 = b.CreateAnd(
            engOk,
            b.CreateAnd(b.CreateICmpEQ(aux64, b.getInt64(12)),
                        b.CreateAnd(b.CreateICmpEQ(vtag, b.getInt16(5)), b.CreateICmpNE(hi, b.getInt64(0)))));
        b.CreateCondBr(isRef12, wb12B, slowB, hotWeights);
        b.SetInsertPoint(wb12B);
        auto *elen12 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
        auto *child12 = b.CreateIntToPtr(hi, ptrTy);
        auto *mark12 = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
        auto *gen12 = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 105), asGcHdr, naGcHdr);
        auto *rem12 = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 108), asGcHdr, naGcHdr);
        auto *ok12 = b.CreateAnd(
            b.CreateICmpULT(idx64, elen12),
            b.CreateAnd(b.CreateICmpEQ(mark12, b.getInt8(0)),
                        b.CreateOr(b.CreateICmpEQ(gen12, b.getInt8(0)), b.CreateICmpNE(rem12, b.getInt8(0)))));
        b.CreateCondBr(ok12, st12B, slowB, hotWeights);
        b.SetInsertPoint(st12B);
        auto *eptr12 = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
        stScoped(b, child12, b.CreateInBoundsGEP(ptrTy, eptr12, idx64), asPay, naPay);
        b.CreateRetVoid();
      } else {
        b.CreateCondBr(isBoxed, mngWbB, slowB, hotWeights);
      }

      b.SetInsertPoint(mngWbB);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *child = b.CreateIntToPtr(hi, ptrTy);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
      auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 105), asGcHdr, naGcHdr);
      auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 108), asGcHdr, naGcHdr);
      auto *wbOk = b.CreateAnd(
          b.CreateICmpULT(idx64, elen),
          b.CreateAnd(b.CreateICmpEQ(marking, b.getInt8(0)),
                      b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)),
                                 b.CreateOr(b.CreateICmpEQ(child, nullPtr),
                                            b.CreateICmpNE(inRem, b.getInt8(0))))));
      auto *mngIdB = llvm::BasicBlock::Create(ctx, "aw.mng.id", w);
      auto *mngStB = llvm::BasicBlock::Create(ctx, "aw.mng.st", w);
      b.CreateCondBr(wbOk, mngIdB, slowB, hotWeights);

      b.SetInsertPoint(mngIdB);
      auto *nonNullIdB = llvm::BasicBlock::Create(ctx, "aw.mng.nn", w);
      b.CreateCondBr(b.CreateICmpNE(child, nullPtr), nonNullIdB, mngStB);

      b.SetInsertPoint(nonNullIdB);
      auto *cid = ldScoped(b, i64Ty, child, asGcHdr, naGcHdr);
      b.CreateBr(mngStB);

      b.SetInsertPoint(mngStB);
      auto *cidPhi = b.CreatePHI(i64Ty, 2);
      cidPhi->addIncoming(b.getInt64(0), mngIdB);
      cidPhi->addIncoming(cid, nonNullIdB);
      auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *i2 = b.CreateShl(idx64, b.getInt64(1));
      stScoped(b, lo, b.CreateInBoundsGEP(i64Ty, sptr, i2), asPay, naPay);
      stScoped(b, cidPhi, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(i2, b.getInt64(1))), asPay, naPay);
      stScoped(b, child, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }

    b.SetInsertPoint(dispB);
    auto *boxB = llvm::BasicBlock::Create(ctx, "aw.box", w);
    if (!modHasPackedArrayAlloc) {
      b.CreateCondBr(b.CreateICmpEQ(aux64, b.getInt64(0)), boxB, slowB, hotWeights);
      b.SetInsertPoint(boxB);
      auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *curEdge = ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
      auto *okScalar = b.CreateOr(b.CreateICmpEQ(curEdge, nullPtr), b.CreateICmpEQ(marking, b.getInt8(0)));
      auto *stSclB = llvm::BasicBlock::Create(ctx, "aw.box.scl", w);
      b.CreateCondBr(okScalar, stSclB, slowB, hotWeights);
      b.SetInsertPoint(stSclB);
      auto *i2 = b.CreateShl(idx64, b.getInt64(1));
      stScoped(b, lo, b.CreateInBoundsGEP(i64Ty, sptr, i2), asPay, naPay);
      stScoped(b, hi, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(i2, b.getInt64(1))), asPay, naPay);
      stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      b.CreateRetVoid();
      return;
    }
    auto hasW = [&](uint32_t k) { return (modPackedKindsMask & (1u << k)) != 0; };
    auto *u8B = (hasW(1) || hasW(2)) ? llvm::BasicBlock::Create(ctx, "aw.u8", w) : nullptr;
    auto *boolB = hasW(3) ? llvm::BasicBlock::Create(ctx, "aw.bool", w) : nullptr;
    auto *i32B = (hasW(6) || hasW(7)) ? llvm::BasicBlock::Create(ctx, "aw.i32", w) : nullptr;
    auto *f32B = hasW(8) ? llvm::BasicBlock::Create(ctx, "aw.f32", w) : nullptr;
    auto *i64B = (hasW(9) || hasW(10)) ? llvm::BasicBlock::Create(ctx, "aw.i64", w) : nullptr;
    auto *f64B = hasW(11) ? llvm::BasicBlock::Create(ctx, "aw.f64", w) : nullptr;
    auto *ref12NullB = hasW(12) ? llvm::BasicBlock::Create(ctx, "aw.ref12.null", w) : nullptr;
    auto *sw = b.CreateSwitch(aux64, slowB, 11);
    sw->addCase(b.getInt64(0), boxB);
    if (hasW(1)) sw->addCase(b.getInt64(1), u8B);
    if (hasW(2)) sw->addCase(b.getInt64(2), u8B);
    if (boolB) sw->addCase(b.getInt64(3), boolB);
    if (hasW(6)) sw->addCase(b.getInt64(6), i32B);
    if (hasW(7)) sw->addCase(b.getInt64(7), i32B);
    if (f32B) sw->addCase(b.getInt64(8), f32B);
    if (hasW(9)) sw->addCase(b.getInt64(9), i64B);
    if (hasW(10)) sw->addCase(b.getInt64(10), i64B);
    if (f64B) sw->addCase(b.getInt64(11), f64B);
    if (ref12NullB) sw->addCase(b.getInt64(12), ref12NullB);

    {
      b.SetInsertPoint(boxB);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *edgeSlot = b.CreateInBoundsGEP(ptrTy, eptr, idx64);
      auto *oldEdge = ldScoped(b, ptrTy, edgeSlot, asPay, naPay);
      auto *noOldEdge = b.CreateICmpEQ(oldEdge, nullPtr);
      auto *clrOldB = llvm::BasicBlock::Create(ctx, "aw.box.clr", w);
      auto *boxWriteB = llvm::BasicBlock::Create(ctx, "aw.box.st", w);
      b.CreateCondBr(noOldEdge, boxWriteB, clrOldB, hotWeights);

      b.SetInsertPoint(clrOldB);
      auto *canClr = b.CreateICmpNE(eng, nullPtr);
      auto *clrChkB = llvm::BasicBlock::Create(ctx, "aw.box.clr.chk", w);
      b.CreateCondBr(canClr, clrChkB, slowB, hotWeights);
      b.SetInsertPoint(clrChkB);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
      auto *clrDoB = llvm::BasicBlock::Create(ctx, "aw.box.clr.do", w);
      b.CreateCondBr(b.CreateICmpEQ(marking, b.getInt8(0)), clrDoB, slowB, hotWeights);
      b.SetInsertPoint(clrDoB);
      stScoped(b, nullPtr, edgeSlot, asPay, naPay);
      b.CreateBr(boxWriteB);

      b.SetInsertPoint(boxWriteB);
      auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *i2 = b.CreateShl(idx64, b.getInt64(1));
      stScoped(b, lo, b.CreateInBoundsGEP(i64Ty, sptr, i2), asPay, naPay);
      stScoped(b, hi, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(i2, b.getInt64(1))), asPay, naPay);
      b.CreateRetVoid();
    }
    auto isIntTag = [&](llvm::IRBuilder<> &ib, llvm::Value *tg) {
      auto *is3 = ib.CreateICmpEQ(tg, ib.getInt16(3));
      auto *is11 = ib.CreateICmpEQ(tg, ib.getInt16(11));
      return ib.CreateOr(is3, is11);
    };
    if (u8B) {
      b.SetInsertPoint(u8B);
      auto *stB = llvm::BasicBlock::Create(ctx, "aw.u8.st", w);
      b.CreateCondBr(isIntTag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      stScoped(b, b.CreateTrunc(hi, i8Ty), b.CreateInBoundsGEP(i8Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    if (boolB) {
      b.SetInsertPoint(boolB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *bval = b.CreateZExt(b.CreateICmpNE(hi, b.getInt64(0)), i8Ty);
      stScoped(b, bval, b.CreateInBoundsGEP(i8Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    if (i32B) {
      b.SetInsertPoint(i32B);
      auto *stB = llvm::BasicBlock::Create(ctx, "aw.i32.st", w);
      b.CreateCondBr(isIntTag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      stScoped(b, b.CreateTrunc(hi, i32Ty), b.CreateInBoundsGEP(i32Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    if (f32B) {
      b.SetInsertPoint(f32B);
      auto *stB = llvm::BasicBlock::Create(ctx, "aw.f32.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(13)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *bits32 = b.CreateTrunc(hi, i32Ty);
      auto *fv = b.CreateBitCast(bits32, f32Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(fv, fv), b.getInt32(0x7fc00000u), bits32);
      stScoped(b, clean, b.CreateInBoundsGEP(i32Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    if (i64B) {
      b.SetInsertPoint(i64B);
      auto *stB = llvm::BasicBlock::Create(ctx, "aw.i64.st", w);
      auto *ok64 = b.CreateOr(b.CreateICmpEQ(vtag, b.getInt16(10)), b.CreateICmpEQ(vtag, b.getInt16(12)));
      b.CreateCondBr(ok64, stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      stScoped(b, hi, b.CreateInBoundsGEP(i64Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    if (f64B) {
      b.SetInsertPoint(f64B);
      auto *stB = llvm::BasicBlock::Create(ctx, "aw.f64.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(4)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *dv = b.CreateBitCast(hi, f64Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(dv, dv), b.getInt64(0x7ff8000000000000ULL), hi);
      stScoped(b, clean, b.CreateInBoundsGEP(i64Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    if (ref12NullB) {
      b.SetInsertPoint(ref12NullB);
      auto *chk12N = llvm::BasicBlock::Create(ctx, "aw.ref12.nchk", w);
      auto *st12N = llvm::BasicBlock::Create(ctx, "aw.ref12.nst", w);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpEQ(vtag, b.getInt16(1))),
                     chk12N, slowB, hotWeights);
      b.SetInsertPoint(chk12N);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *mark = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpULT(idx64, elen), b.CreateICmpEQ(mark, b.getInt8(0))),
                     st12N, slowB, hotWeights);
      b.SetInsertPoint(st12N);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
  };

  // 10. tsfg_rt_array_set(ptr eng, ptr arr, i32 idx, i64 lo, i64 hi) -> void
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeValPtrOrig("tsfg_rt_array_set", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty}, 3, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_array_set", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *lo = w->getArg(3);
    llvm::Value *hi = w->getArg(4);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *ok0 = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                            b.CreateICmpNE(arr, llvm::ConstantPointerNull::get(ptrTy)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(2)), b.CreateICmpULT(idx32, alen));
    auto *idx64 = b.CreateZExt(idx32, i64Ty);
    b.CreateCondBr(ok1, fastB, slowB, hotWeights);

    emitArrayWriteFromVerified(w, fastB, eng, arr, idx64, lo, hi, slowB);

    b.SetInsertPoint(slowB);
    { auto *sc = b.CreateCall(slowOut, {eng, arr, idx32, lo, hi}); sc->addFnAttr(llvm::Attribute::NoInline); sc->addFnAttr(llvm::Attribute::Cold); }
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 10a2. tsfg_rt_array_push(ptr eng, ptr arr, i64 lo, i64 hi) -> i32
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeValPtrOrig("tsfg_rt_array_push", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty}, 2, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_array_push", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    llvm::Value *lo = w->getArg(2);
    llvm::Value *hi = w->getArg(3);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *ok0 = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(arr, nullPtr));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *borrows = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 100), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(2)), b.CreateICmpEQ(borrows, b.getInt32(0))),
        b.CreateICmpULT(alen, b.getInt32(0x7FFFFFFFu)));
    auto *idx64 = b.CreateZExt(alen, i64Ty);
    auto *newLen32 = b.CreateAdd(alen, b.getInt32(1));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *vtag = b.CreateTrunc(lo, i16Ty);
    auto *boxB = llvm::BasicBlock::Create(ctx, "ap.box", w);
    auto hasP = [&](uint32_t k) { return modHasPackedArrayAlloc && (modPackedKindsMask & (1u << k)) != 0; };
    auto *i32B = (hasP(6) || hasP(7)) ? llvm::BasicBlock::Create(ctx, "ap.i32", w) : nullptr;
    auto *f32B = hasP(8) ? llvm::BasicBlock::Create(ctx, "ap.f32", w) : nullptr;
    auto *f64B = hasP(11) ? llvm::BasicBlock::Create(ctx, "ap.f64", w) : nullptr;
    auto *ref12B = hasP(12) ? llvm::BasicBlock::Create(ctx, "ap.ref12", w) : nullptr;
    if (!i32B && !f32B && !f64B && !ref12B) {
      b.CreateCondBr(b.CreateICmpEQ(aux64, b.getInt64(0)), boxB, slowB, hotWeights);
    } else {
      auto *sw = b.CreateSwitch(aux64, slowB, 6);
      sw->addCase(b.getInt64(0), boxB);
      if (hasP(6)) sw->addCase(b.getInt64(6), i32B);
      if (hasP(7)) sw->addCase(b.getInt64(7), i32B);
      if (f32B) sw->addCase(b.getInt64(8), f32B);
      if (f64B) sw->addCase(b.getInt64(11), f64B);
      if (ref12B) sw->addCase(b.getInt64(12), ref12B);
    }

    {
      b.SetInsertPoint(boxB);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 24), asGcHdr, naGcHdr);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
      auto *i2 = b.CreateShl(idx64, b.getInt64(1));
      auto *i2p1 = b.CreateOr(i2, b.getInt64(1));
      auto *capOk = b.CreateAnd(
          b.CreateICmpEQ(marking, b.getInt8(0)),
          b.CreateAnd(b.CreateICmpULT(idx64, elen), b.CreateICmpULT(i2p1, slen)));
      auto *boxTagB = llvm::BasicBlock::Create(ctx, "ap.box.tag", w);
      b.CreateCondBr(capOk, boxTagB, slowB, hotWeights);

      b.SetInsertPoint(boxTagB);
      auto *isMng = emitIsManagedTag16(b, vtag);
      auto *mngB = llvm::BasicBlock::Create(ctx, "ap.box.mng", w);
      auto *sclB = llvm::BasicBlock::Create(ctx, "ap.box.scl", w);
      b.CreateCondBr(isMng, mngB, sclB);

      b.SetInsertPoint(mngB);
      auto *child = b.CreateIntToPtr(hi, ptrTy);
      auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 105), asGcHdr, naGcHdr);
      auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 108), asGcHdr, naGcHdr);
      auto *mngIdB = llvm::BasicBlock::Create(ctx, "ap.mng.id", w);
      auto *mngChildChk = llvm::BasicBlock::Create(ctx, "ap.mng.cchk", w);
      b.CreateCondBr(b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))),
                     mngIdB, mngChildChk, hotWeights);
      b.SetInsertPoint(mngChildChk);
      emitChildIsOldBranch(b, w, child, mngIdB, slowB, /*checkNull=*/true, "apbox");

      b.SetInsertPoint(mngIdB);
      auto *nnB = llvm::BasicBlock::Create(ctx, "ap.mng.nn", w);
      auto *stMngB = llvm::BasicBlock::Create(ctx, "ap.mng.st", w);
      b.CreateCondBr(b.CreateICmpNE(child, nullPtr), nnB, stMngB);

      b.SetInsertPoint(nnB);
      auto *cid = ldScoped(b, i64Ty, child, asGcHdr, naGcHdr);
      b.CreateBr(stMngB);

      b.SetInsertPoint(stMngB);
      auto *cidPhi = b.CreatePHI(i64Ty, 2);
      cidPhi->addIncoming(b.getInt64(0), mngIdB);
      cidPhi->addIncoming(cid, nnB);
      auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, lo, b.CreateInBoundsGEP(i64Ty, sptr, i2), asPay, naPay);
      stScoped(b, cidPhi, b.CreateInBoundsGEP(i64Ty, sptr, i2p1), asPay, naPay);
      stScoped(b, child, b.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);

      b.SetInsertPoint(sclB);
      auto *sptr2 = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *eptr2 = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptr2, idx64), asPay, naPay);
      stScoped(b, lo, b.CreateInBoundsGEP(i64Ty, sptr2, i2), asPay, naPay);
      stScoped(b, hi, b.CreateInBoundsGEP(i64Ty, sptr2, i2p1), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
    }
    if (i32B) {
      b.SetInsertPoint(i32B);
      auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 56), asGcHdr, naGcHdr);
      auto *reqB = b.CreateShl(b.CreateZExt(newLen32, i64Ty), b.getInt64(2));
      auto *isInt = b.CreateOr(b.CreateICmpEQ(vtag, b.getInt16(3)), b.CreateICmpEQ(vtag, b.getInt16(11)));
      auto *stB = llvm::BasicBlock::Create(ctx, "ap.i32.st", w);
      b.CreateCondBr(b.CreateAnd(isInt, b.CreateICmpULE(reqB, blen)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      stScoped(b, b.CreateTrunc(hi, i32Ty), b.CreateInBoundsGEP(i32Ty, bptr, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
    }
    if (f32B) {
      b.SetInsertPoint(f32B);
      auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 56), asGcHdr, naGcHdr);
      auto *reqB = b.CreateShl(b.CreateZExt(newLen32, i64Ty), b.getInt64(2));
      auto *stB = llvm::BasicBlock::Create(ctx, "ap.f32.st", w);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(vtag, b.getInt16(13)), b.CreateICmpULE(reqB, blen)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *bits32 = b.CreateTrunc(hi, i32Ty);
      auto *fv = b.CreateBitCast(bits32, f32Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(fv, fv), b.getInt32(0x7fc00000u), bits32);
      stScoped(b, clean, b.CreateInBoundsGEP(i32Ty, bptr, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
    }
    if (f64B) {
      b.SetInsertPoint(f64B);
      auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 56), asGcHdr, naGcHdr);
      auto *reqB = b.CreateShl(b.CreateZExt(newLen32, i64Ty), b.getInt64(3));
      auto *stB = llvm::BasicBlock::Create(ctx, "ap.f64.st", w);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(vtag, b.getInt16(4)), b.CreateICmpULE(reqB, blen)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *dv = b.CreateBitCast(hi, f64Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(dv, dv), b.getInt64(0x7ff8000000000000ULL), hi);
      stScoped(b, clean, b.CreateInBoundsGEP(i64Ty, bptr, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
    }

    if (ref12B) {
      b.SetInsertPoint(ref12B);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
      auto *capOk = b.CreateAnd(b.CreateICmpEQ(marking, b.getInt8(0)), b.CreateICmpULT(idx64, elen));
      auto *tagB = llvm::BasicBlock::Create(ctx, "ap.ref12.tag", w);
      auto *nullB = llvm::BasicBlock::Create(ctx, "ap.ref12.null", w);
      auto *ptrChkB = llvm::BasicBlock::Create(ctx, "ap.ref12.pchk", w);
      auto *ptrWbB = llvm::BasicBlock::Create(ctx, "ap.ref12.wb", w);
      auto *ptrStB = llvm::BasicBlock::Create(ctx, "ap.ref12.st", w);
      b.CreateCondBr(capOk, tagB, slowB, hotWeights);

      b.SetInsertPoint(tagB);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(1)), nullB, ptrChkB);

      b.SetInsertPoint(nullB);
      auto *eptrN = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptrN, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);

      b.SetInsertPoint(ptrChkB);
      auto *isRef = b.CreateAnd(b.CreateICmpEQ(vtag, b.getInt16(5)), b.CreateICmpNE(hi, b.getInt64(0)));
      b.CreateCondBr(isRef, ptrWbB, slowB, hotWeights);

      b.SetInsertPoint(ptrWbB);
      auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 105), asGcHdr, naGcHdr);
      auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 108), asGcHdr, naGcHdr);
      auto *ptrChildChk = llvm::BasicBlock::Create(ctx, "ap.ref12.cchk", w);
      b.CreateCondBr(b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))),
                     ptrStB, ptrChildChk, hotWeights);
      b.SetInsertPoint(ptrChildChk);
      emitChildIsOldBranch(b, w, b.CreateIntToPtr(hi, ptrTy), ptrStB, slowB, /*checkNull=*/false, "apr12");

      b.SetInsertPoint(ptrStB);
      auto *eptrP = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, b.CreateIntToPtr(hi, ptrTy), b.CreateInBoundsGEP(ptrTy, eptrP, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
    }

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(slowOut, {eng, arr, lo, hi});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 10a3. tsfg_rt_array_pop(ptr eng, ptr arr) -> {i64, i64}
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeSretOrig("tsfg_rt_array_pop", {ptrTy, ptrTy}, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_array_pop", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
    auto *ok0 = b.CreateAnd(
        b.CreateICmpEQ(tc, b.getInt32(0)),
        b.CreateAnd(b.CreateICmpNE(arr, nullPtr), b.CreateICmpEQ(marking, b.getInt8(0))));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *borrows = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 100), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(2)), b.CreateICmpEQ(borrows, b.getInt32(0))),
        b.CreateICmpUGT(alen, b.getInt32(0)));
    auto *last32 = b.CreateSub(alen, b.getInt32(1));
    auto *last64 = b.CreateZExt(last32, i64Ty);
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *boxB = llvm::BasicBlock::Create(ctx, "pop.box", w);
    auto hasPp = [&](uint32_t k) { return modHasPackedArrayAlloc && (modPackedKindsMask & (1u << k)) != 0; };
    auto *i32B = hasPp(6) ? llvm::BasicBlock::Create(ctx, "pop.i32", w) : nullptr;
    auto *u32B = hasPp(7) ? llvm::BasicBlock::Create(ctx, "pop.u32", w) : nullptr;
    auto *f32B = hasPp(8) ? llvm::BasicBlock::Create(ctx, "pop.f32", w) : nullptr;
    auto *f64B = hasPp(11) ? llvm::BasicBlock::Create(ctx, "pop.f64", w) : nullptr;
    auto *ref12B = hasPp(12) ? llvm::BasicBlock::Create(ctx, "pop.ref12", w) : nullptr;
    if (!i32B && !u32B && !f32B && !f64B && !ref12B) {
      b.CreateCondBr(b.CreateICmpEQ(aux64, b.getInt64(0)), boxB, slowB, hotWeights);
    } else {
      auto *sw = b.CreateSwitch(aux64, slowB, 6);
      sw->addCase(b.getInt64(0), boxB);
      if (i32B) sw->addCase(b.getInt64(6), i32B);
      if (u32B) sw->addCase(b.getInt64(7), u32B);
      if (f32B) sw->addCase(b.getInt64(8), f32B);
      if (f64B) sw->addCase(b.getInt64(11), f64B);
      if (ref12B) sw->addCase(b.getInt64(12), ref12B);
    }

    {
      b.SetInsertPoint(boxB);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 24), asGcHdr, naGcHdr);
      auto *i2 = b.CreateShl(last64, b.getInt64(1));
      auto *i2p1 = b.CreateOr(i2, b.getInt64(1));
      auto *doBoxB = llvm::BasicBlock::Create(ctx, "pop.box.do", w);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpULT(last64, elen), b.CreateICmpULT(i2p1, slen)), doBoxB, slowB, hotWeights);
      b.SetInsertPoint(doBoxB);
      auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 16), asGcHdr, naGcHdr);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *p0 = b.CreateInBoundsGEP(i64Ty, sptr, i2);
      auto *p1 = b.CreateInBoundsGEP(i64Ty, sptr, i2p1);
      auto *pe = b.CreateInBoundsGEP(ptrTy, eptr, last64);
      auto *meta = ldScoped(b, i64Ty, p0, asPay, naPay);
      auto *pay = ldScoped(b, i64Ty, p1, asPay, naPay);
      auto *ep = ldScoped(b, ptrTy, pe, asPay, naPay);
      stScoped(b, b.getInt64(0), p0, asPay, naPay);
      stScoped(b, b.getInt64(0), p1, asPay, naPay);
      stScoped(b, nullPtr, pe, asPay, naPay);
      stScoped(b, last32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      auto *isMng = emitIsManagedTag16(b, b.CreateTrunc(meta, i16Ty));
      auto *outHi = b.CreateSelect(isMng, b.CreatePtrToInt(ep, i64Ty), pay);
      b.CreateRet(makePair(b, pairTy, meta, outHi));
    }
    auto emitPop32 = [&](llvm::BasicBlock *bb, uint16_t tagVal) {
      if (!bb) return;
      b.SetInsertPoint(bb);
      auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 56), asGcHdr, naGcHdr);
      auto *reqB = b.CreateShl(b.CreateZExt(alen, i64Ty), b.getInt64(2));
      auto *doB = llvm::BasicBlock::Create(ctx, "pop.p32.do", w);
      b.CreateCondBr(b.CreateICmpULE(reqB, blen), doB, slowB, hotWeights);
      b.SetInsertPoint(doB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *ep = b.CreateInBoundsGEP(i32Ty, bptr, last64);
      auto *v32 = ldScoped(b, i32Ty, ep, asPay, naPay);
      stScoped(b, b.getInt32(0), ep, asPay, naPay);
      stScoped(b, last32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(makePair(b, pairTy, b.getInt64(tagVal), b.CreateZExt(v32, i64Ty)));
    };
    emitPop32(i32B, 3);
    emitPop32(u32B, 11);
    emitPop32(f32B, 13);
    if (f64B) {
      b.SetInsertPoint(f64B);
      auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 56), asGcHdr, naGcHdr);
      auto *reqB = b.CreateShl(b.CreateZExt(alen, i64Ty), b.getInt64(3));
      auto *doB = llvm::BasicBlock::Create(ctx, "pop.p64.do", w);
      b.CreateCondBr(b.CreateICmpULE(reqB, blen), doB, slowB, hotWeights);
      b.SetInsertPoint(doB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *ep = b.CreateInBoundsGEP(i64Ty, bptr, last64);
      auto *v64 = ldScoped(b, i64Ty, ep, asPay, naPay);
      stScoped(b, b.getInt64(0), ep, asPay, naPay);
      stScoped(b, last32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(makePair(b, pairTy, b.getInt64(4), v64));
    }

    if (ref12B) {
      b.SetInsertPoint(ref12B);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *doB = llvm::BasicBlock::Create(ctx, "pop.ref12.do", w);
      b.CreateCondBr(b.CreateICmpULT(last64, elen), doB, slowB, hotWeights);
      b.SetInsertPoint(doB);
      auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *pe = b.CreateInBoundsGEP(ptrTy, eptr, last64);
      auto *ep = ldScoped(b, ptrTy, pe, asPay, naPay);
      stScoped(b, nullPtr, pe, asPay, naPay);
      stScoped(b, last32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      auto *tag64 = b.CreateSelect(b.CreateICmpNE(ep, nullPtr), b.getInt64(5), b.getInt64(1));
      b.CreateRet(makePair(b, pairTy, tag64, b.CreatePtrToInt(ep, i64Ty)));
    }

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(slowOut, {eng, arr});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 10b. tsfg_rt_span_set_unchecked(ptr eng, ptr sp, i32 idx, i64 lo, i64 hi) -> void
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeValPtrOrig("tsfg_rt_span_set_unchecked", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty}, 3, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_span_set_unchk", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sp = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *lo = w->getArg(3);
    llvm::Value *hi = w->getArg(4);
    b.CreateCondBr(b.CreateICmpNE(sp, llvm::ConstantPointerNull::get(ptrTy)), chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 16), asGcHdr, naGcHdr);
    auto *start32 = b.CreateTrunc(ldScoped(b, i64Ty, sptr, asPay, naPay), i32Ty);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 32), asGcHdr, naGcHdr);
    auto *arr = ldScoped(b, ptrTy, eptr, asPay, naPay);
    auto *effIdx64 = b.CreateAdd(b.CreateZExt(start32, i64Ty), b.CreateZExt(idx32, i64Ty));
    b.CreateCondBr(b.CreateICmpNE(arr, llvm::ConstantPointerNull::get(ptrTy)), fastB, slowB, hotWeights);
    emitArrayWriteFromVerified(w, fastB, eng, arr, effIdx64, lo, hi, slowB);
    b.SetInsertPoint(slowB);
    { auto *sc = b.CreateCall(slowOut, {eng, sp, idx32, lo, hi}); sc->addFnAttr(llvm::Attribute::NoInline); sc->addFnAttr(llvm::Attribute::Cold); }
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 11. tsfg_rt_scratch_span_len_h(ptr eng, i64 span_h) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_scratch_span_len_h");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_scratch_len", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *spanH = w->getArg(1);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *slotIdx = b.CreateTrunc(spanH, i32Ty);
    auto *gen32 = b.CreateTrunc(b.CreateLShr(spanH, b.getInt64(32)), i32Ty);
    auto *slotCnt = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 56), asGcHdr, naGcHdr);
    auto *ok0 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpSGT(gen32, b.getInt32(0))),
        b.CreateICmpULT(slotIdx, slotCnt));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *slotsBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 48), asGcHdr, naGcHdr);
    auto *metaPtr = b.CreateInBoundsGEP(i8Ty, slotsBase, b.CreateMul(b.CreateZExt(slotIdx, i64Ty), b.getInt64(24)));
    auto *mGen = ldScoped(b, i64Ty, metaPtr, asGcHdr, naGcHdr);
    auto *mOff = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 8), asGcHdr, naGcHdr), i64Ty);
    auto *mBlen = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 12), asGcHdr, naGcHdr), i64Ty);
    auto *bufLen = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 40), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(mGen, b.getInt64(0)), b.CreateICmpEQ(b.CreateTrunc(mGen, i32Ty), gen32)),
        b.CreateICmpULE(b.CreateAdd(mOff, mBlen), bufLen));
    b.CreateCondBr(ok1, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    b.CreateRet(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 16), asGcHdr, naGcHdr));

    b.SetInsertPoint(slowB);
    b.CreateRet(b.CreateCall(orig, {eng, spanH}));
    inlineAllCallsToWrapper(orig, w);
  }

  // 12. tsfg_rt_scratch_span_get_h(ptr eng, i64 span_h, i32 idx, ptr out_val) -> void
  if (auto *orig = llvmMod.getFunction("tsfg_rt_scratch_span_get_h");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_scratch_get", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    auto *coldTmp = b.CreateAlloca(tsfgValTy);
    coldTmp->setAlignment(llvm::Align(8));
    llvm::Value *eng = w->getArg(0);
    llvm::Value *spanH = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *outPtr = w->getArg(3);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *slotIdx = b.CreateTrunc(spanH, i32Ty);
    auto *gen32 = b.CreateTrunc(b.CreateLShr(spanH, b.getInt64(32)), i32Ty);
    auto *slotCnt = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 56), asGcHdr, naGcHdr);
    auto *ok0 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(outPtr, llvm::ConstantPointerNull::get(ptrTy))),
        b.CreateAnd(b.CreateICmpSGT(gen32, b.getInt32(0)), b.CreateICmpULT(slotIdx, slotCnt)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *slotsBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 48), asGcHdr, naGcHdr);
    auto *metaPtr = b.CreateInBoundsGEP(i8Ty, slotsBase, b.CreateMul(b.CreateZExt(slotIdx, i64Ty), b.getInt64(24)));
    auto *mGen = ldScoped(b, i64Ty, metaPtr, asGcHdr, naGcHdr);
    auto *mOff = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 8), asGcHdr, naGcHdr), i64Ty);
    auto *mBlen = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 12), asGcHdr, naGcHdr), i64Ty);
    auto *mLen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 16), asGcHdr, naGcHdr);
    auto *mKind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 20), asGcHdr, naGcHdr);
    auto *bufLen = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 40), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(mGen, b.getInt64(0)), b.CreateICmpEQ(b.CreateTrunc(mGen, i32Ty), gen32)),
        b.CreateAnd(b.CreateICmpULT(idx32, mLen), b.CreateICmpULE(b.CreateAdd(mOff, mBlen), bufLen)));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *bufBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 32), asGcHdr, naGcHdr);
    auto *dataPtr = b.CreateInBoundsGEP(i8Ty, bufBase, mOff);
    auto *idx64 = b.CreateZExt(idx32, i64Ty);

    auto storeOutVal = [&](llvm::IRBuilder<> &ib, uint16_t tag, llvm::Value *pay64) {
      ib.CreateStore(ib.getInt16(tag), ib.CreateStructGEP(tsfgValTy, outPtr, 0));
      ib.CreateStore(ib.getInt16(0), ib.CreateStructGEP(tsfgValTy, outPtr, 1));
      ib.CreateStore(ib.getInt32(0), ib.CreateStructGEP(tsfgValTy, outPtr, 2));
      ib.CreateStore(pay64, ib.CreateStructGEP(tsfgValTy, outPtr, 3));
      ib.CreateRetVoid();
    };

    auto *kBool = llvm::BasicBlock::Create(ctx, "sc.bool", w);
    auto *kI8 = llvm::BasicBlock::Create(ctx, "sc.i8", w);
    auto *kU8 = llvm::BasicBlock::Create(ctx, "sc.u8", w);
    auto *kI32 = llvm::BasicBlock::Create(ctx, "sc.i32", w);
    auto *kU32 = llvm::BasicBlock::Create(ctx, "sc.u32", w);
    auto *kF32 = llvm::BasicBlock::Create(ctx, "sc.f32", w);
    auto *kI64 = llvm::BasicBlock::Create(ctx, "sc.i64", w);
    auto *kU64 = llvm::BasicBlock::Create(ctx, "sc.u64", w);
    auto *kF64 = llvm::BasicBlock::Create(ctx, "sc.f64", w);
    auto *sw = b.CreateSwitch(mKind, slowB, 11);
    sw->addCase(b.getInt8(0), kBool);
    sw->addCase(b.getInt8(1), kI8);
    sw->addCase(b.getInt8(2), kU8);
    sw->addCase(b.getInt8(6), kI32);
    sw->addCase(b.getInt8(7), kU32);
    sw->addCase(b.getInt8(8), kF32);
    sw->addCase(b.getInt8(9), kI64);
    sw->addCase(b.getInt8(11), kI64);
    sw->addCase(b.getInt8(10), kU64);
    sw->addCase(b.getInt8(12), kU64);
    sw->addCase(b.getInt8(13), kF64);

    b.SetInsertPoint(kBool);
    storeOutVal(b, 2, b.CreateZExt(b.CreateICmpNE(ldScoped(b, i8Ty, b.CreateInBoundsGEP(i8Ty, dataPtr, idx64), asPay, naPay), b.getInt8(0)), i64Ty));
    b.SetInsertPoint(kI8);
    storeOutVal(b, 3, b.CreateZExt(b.CreateSExt(ldScoped(b, i8Ty, b.CreateInBoundsGEP(i8Ty, dataPtr, idx64), asPay, naPay), i32Ty), i64Ty));
    b.SetInsertPoint(kU8);
    storeOutVal(b, 11, b.CreateZExt(ldScoped(b, i8Ty, b.CreateInBoundsGEP(i8Ty, dataPtr, idx64), asPay, naPay), i64Ty));
    b.SetInsertPoint(kI32);
    storeOutVal(b, 3, b.CreateZExt(ldScoped(b, i32Ty, b.CreateInBoundsGEP(i32Ty, dataPtr, idx64), asPay, naPay), i64Ty));
    b.SetInsertPoint(kU32);
    storeOutVal(b, 11, b.CreateZExt(ldScoped(b, i32Ty, b.CreateInBoundsGEP(i32Ty, dataPtr, idx64), asPay, naPay), i64Ty));
    b.SetInsertPoint(kF32);
    storeOutVal(b, 13, b.CreateZExt(ldScoped(b, i32Ty, b.CreateInBoundsGEP(i32Ty, dataPtr, idx64), asPay, naPay), i64Ty));
    b.SetInsertPoint(kI64);
    storeOutVal(b, 10, ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, dataPtr, idx64), asPay, naPay));
    b.SetInsertPoint(kU64);
    storeOutVal(b, 12, ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, dataPtr, idx64), asPay, naPay));
    b.SetInsertPoint(kF64);
    storeOutVal(b, 4, ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, dataPtr, idx64), asPay, naPay));

    b.SetInsertPoint(slowB);
    b.CreateCall(orig, {eng, spanH, idx32, coldTmp});
    auto *slowCopyB = llvm::BasicBlock::Create(ctx, "slow.copy", w);
    auto *slowDoneB = llvm::BasicBlock::Create(ctx, "slow.done", w);
    b.CreateCondBr(b.CreateICmpNE(outPtr, llvm::ConstantPointerNull::get(ptrTy)), slowCopyB, slowDoneB);
    b.SetInsertPoint(slowCopyB);
    b.CreateStore(b.CreateLoad(tsfgValTy, coldTmp), outPtr);
    b.CreateBr(slowDoneB);
    b.SetInsertPoint(slowDoneB);
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
  }

  // 13. tsfg_rt_scratch_span_set_h(ptr eng, i64 span_h, i32 idx, ptr val_ptr) -> void
  if (auto *orig = llvmMod.getFunction("tsfg_rt_scratch_span_set_h");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_scratch_set", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    auto *coldTmp = b.CreateAlloca(tsfgValTy);
    coldTmp->setAlignment(llvm::Align(8));
    llvm::Value *eng = w->getArg(0);
    llvm::Value *spanH = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *valPtr = w->getArg(3);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *slotIdx = b.CreateTrunc(spanH, i32Ty);
    auto *gen32 = b.CreateTrunc(b.CreateLShr(spanH, b.getInt64(32)), i32Ty);
    auto *slotCnt = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 56), asGcHdr, naGcHdr);
    auto *ok0 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(valPtr, llvm::ConstantPointerNull::get(ptrTy))),
        b.CreateAnd(b.CreateICmpSGT(gen32, b.getInt32(0)), b.CreateICmpULT(slotIdx, slotCnt)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *slotsBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 48), asGcHdr, naGcHdr);
    auto *metaPtr = b.CreateInBoundsGEP(i8Ty, slotsBase, b.CreateMul(b.CreateZExt(slotIdx, i64Ty), b.getInt64(24)));
    auto *mGen = ldScoped(b, i64Ty, metaPtr, asGcHdr, naGcHdr);
    auto *mOff = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 8), asGcHdr, naGcHdr), i64Ty);
    auto *mBlen = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 12), asGcHdr, naGcHdr), i64Ty);
    auto *mLen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 16), asGcHdr, naGcHdr);
    auto *mKind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 20), asGcHdr, naGcHdr);
    auto *mMut = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 21), asGcHdr, naGcHdr);
    auto *bufLen = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 40), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(mGen, b.getInt64(0)), b.CreateICmpEQ(b.CreateTrunc(mGen, i32Ty), gen32)),
        b.CreateAnd(b.CreateICmpNE(mMut, b.getInt8(0)),
                    b.CreateAnd(b.CreateICmpULT(idx32, mLen), b.CreateICmpULE(b.CreateAdd(mOff, mBlen), bufLen))));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *vtag = b.CreateLoad(i16Ty, b.CreateStructGEP(tsfgValTy, valPtr, 0));
    auto *vpay = b.CreateLoad(i64Ty, b.CreateStructGEP(tsfgValTy, valPtr, 3));
    auto *bufBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 32), asGcHdr, naGcHdr);
    auto *dataPtr = b.CreateInBoundsGEP(i8Ty, bufBase, mOff);
    auto *idx64 = b.CreateZExt(idx32, i64Ty);

    auto isAnyIntTag = [&](llvm::IRBuilder<> &ib, llvm::Value *tg) {
      auto *i32u32 = ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(3)), ib.CreateICmpEQ(tg, ib.getInt16(11)));
      auto *i64u64 = ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(10)), ib.CreateICmpEQ(tg, ib.getInt16(12)));
      return ib.CreateOr(i32u32, i64u64);
    };

    auto *kBool = llvm::BasicBlock::Create(ctx, "sw.bool", w);
    auto *kU8 = llvm::BasicBlock::Create(ctx, "sw.u8", w);
    auto *kI32 = llvm::BasicBlock::Create(ctx, "sw.i32", w);
    auto *kF32 = llvm::BasicBlock::Create(ctx, "sw.f32", w);
    auto *kI64 = llvm::BasicBlock::Create(ctx, "sw.i64", w);
    auto *kF64 = llvm::BasicBlock::Create(ctx, "sw.f64", w);
    auto *sw = b.CreateSwitch(mKind, slowB, 11);
    sw->addCase(b.getInt8(0), kBool);
    sw->addCase(b.getInt8(1), kU8);
    sw->addCase(b.getInt8(2), kU8);
    sw->addCase(b.getInt8(6), kI32);
    sw->addCase(b.getInt8(7), kI32);
    sw->addCase(b.getInt8(8), kF32);
    sw->addCase(b.getInt8(9), kI64);
    sw->addCase(b.getInt8(10), kI64);
    sw->addCase(b.getInt8(11), kI64);
    sw->addCase(b.getInt8(12), kI64);
    sw->addCase(b.getInt8(13), kF64);

    {
      b.SetInsertPoint(kBool);
      auto *stB = llvm::BasicBlock::Create(ctx, "sw.bool.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(2)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateZExt(b.CreateICmpNE(vpay, b.getInt64(0)), i8Ty), b.CreateInBoundsGEP(i8Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kU8);
      auto *stB = llvm::BasicBlock::Create(ctx, "sw.u8.st", w);
      b.CreateCondBr(isAnyIntTag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(vpay, i8Ty), b.CreateInBoundsGEP(i8Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI32);
      auto *stB = llvm::BasicBlock::Create(ctx, "sw.i32.st", w);
      b.CreateCondBr(isAnyIntTag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(vpay, i32Ty), b.CreateInBoundsGEP(i32Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kF32);
      auto *stB = llvm::BasicBlock::Create(ctx, "sw.f32.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(13)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(vpay, i32Ty), b.CreateInBoundsGEP(i32Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI64);
      auto *stB = llvm::BasicBlock::Create(ctx, "sw.i64.st", w);
      auto *ok64 = b.CreateOr(b.CreateICmpEQ(vtag, b.getInt16(10)), b.CreateICmpEQ(vtag, b.getInt16(12)));
      b.CreateCondBr(ok64, stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, vpay, b.CreateInBoundsGEP(i64Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kF64);
      auto *stB = llvm::BasicBlock::Create(ctx, "sw.f64.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(4)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, vpay, b.CreateInBoundsGEP(i64Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }

    b.SetInsertPoint(slowB);
    auto *slowCopyB = llvm::BasicBlock::Create(ctx, "slow.copy", w);
    auto *slowNullB = llvm::BasicBlock::Create(ctx, "slow.null", w);
    b.CreateCondBr(b.CreateICmpNE(valPtr, llvm::ConstantPointerNull::get(ptrTy)), slowCopyB, slowNullB);
    b.SetInsertPoint(slowCopyB);
    b.CreateStore(b.CreateLoad(tsfgValTy, valPtr), coldTmp);
    b.CreateCall(orig, {eng, spanH, idx32, coldTmp});
    b.CreateRetVoid();
    b.SetInsertPoint(slowNullB);
    b.CreateCall(orig, {eng, spanH, idx32, llvm::ConstantPointerNull::get(ptrTy)});
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
  }

  // 14. tsfg_rt_span_len(ptr eng, ptr sp) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_span_len");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 2) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_span_len", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *liveB = llvm::BasicBlock::Create(ctx, "live", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sp = w->getArg(1);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *okPtrs = b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(sp, nullPtr));
    b.CreateCondBr(okPtrs, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, sp, 104), asGcHdr, naGcHdr);
    auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sp, 24), asGcHdr, naGcHdr);
    auto *okHdr = b.CreateAnd(
        b.CreateICmpEQ(tc, b.getInt32(0)),
        b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(8)), b.CreateICmpUGE(slen, b.getInt64(2))));
    b.CreateCondBr(okHdr, liveB, slowB, hotWeights);

    b.SetInsertPoint(liveB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 16), asGcHdr, naGcHdr);
    auto *sp0 = ldScoped(b, i64Ty, sptr, asPay, naPay);
    auto *sp1 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sptr, 8), asPay, naPay);
    auto *isLive = b.CreateICmpNE(b.CreateAnd(sp1, b.getInt64(1)), b.getInt64(0));
    b.CreateCondBr(isLive, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    b.CreateRet(b.CreateTrunc(b.CreateLShr(sp0, b.getInt64(32)), i32Ty));

    b.SetInsertPoint(slowB);
    b.CreateRet(b.CreateCall(orig, {eng, sp}));
    inlineAllCallsToWrapper(orig, w);
  }

  // 15. tsfg_rt_span_is_mutable(ptr eng, ptr sp) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_span_is_mutable");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 2) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_span_is_mut", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *liveB = llvm::BasicBlock::Create(ctx, "live", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sp = w->getArg(1);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *okPtrs = b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(sp, nullPtr));
    b.CreateCondBr(okPtrs, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, sp, 104), asGcHdr, naGcHdr);
    auto *slen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sp, 24), asGcHdr, naGcHdr);
    auto *okHdr = b.CreateAnd(
        b.CreateICmpEQ(tc, b.getInt32(0)),
        b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(8)), b.CreateICmpUGE(slen, b.getInt64(2))));
    b.CreateCondBr(okHdr, liveB, slowB, hotWeights);

    b.SetInsertPoint(liveB);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 16), asGcHdr, naGcHdr);
    auto *sp1 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sptr, 8), asPay, naPay);
    auto *isLive = b.CreateICmpNE(b.CreateAnd(sp1, b.getInt64(1)), b.getInt64(0));
    b.CreateCondBr(isLive, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    auto *isMut = b.CreateICmpNE(b.CreateAnd(sp1, b.getInt64(2)), b.getInt64(0));
    b.CreateRet(b.CreateZExt(isMut, i32Ty));

    b.SetInsertPoint(slowB);
    b.CreateRet(b.CreateCall(orig, {eng, sp}));
    inlineAllCallsToWrapper(orig, w);
  }

  // 16. tsfg_rt_alloc_obj(ptr eng, i64 type_id, i32 scalar_fields, i32 ref_fields) -> ptr
  // Inline bump-pointer Nursery allocation matching `GenGc.allocNurseryFullFast` bit-for-bit!
  if (auto *orig = llvmMod.getFunction("tsfg_rt_alloc_obj");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 4) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_alloc_obj", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *nursB = llvm::BasicBlock::Create(ctx, "nurs", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *typeId = w->getArg(1);
    llvm::Value *sc32 = w->getArg(2);
    llvm::Value *ec32 = w->getArg(3);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *okInputs = b.CreateAnd(
        b.CreateICmpNE(eng, nullPtr),
        b.CreateAnd(b.CreateICmpULE(sc32, b.getInt32(128)), b.CreateICmpULE(ec32, b.getInt32(128))));
    b.CreateCondBr(okInputs, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
    auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
    auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
    auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
    auto *okState = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateICmpULT(yLen, yCap), b.CreateICmpNE(curBase, nullPtr)));
    b.CreateCondBr(okState, nursB, slowB, hotWeights);

    b.SetInsertPoint(nursB);
    auto *sc64 = b.CreateZExt(sc32, i64Ty);
    auto *ec64 = b.CreateZExt(ec32, i64Ty);
    auto *scalarsBytes = b.CreateShl(sc64, b.getInt64(3));
    auto *edgesOff = b.CreateAdd(b.getInt64(112), scalarsBytes);
    auto *edgesBytes = b.CreateShl(ec64, b.getInt64(3));
    auto *layoutTotal = b.CreateAdd(edgesOff, edgesBytes);
    auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
    auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
    auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
    auto *newCursor = b.CreateAdd(cursor, layoutTotal);
    auto *fits = b.CreateAnd(b.CreateICmpULE(layoutTotal, b.getInt64(2048)),
                             b.CreateICmpULE(newCursor, effLim));
    b.CreateCondBr(fits, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    auto *obj = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
    stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);
    auto *payBytes = b.CreateSub(layoutTotal, b.getInt64(112));
    auto *scalarsPtr = gepByteOffset(b, i8Ty, obj, 112);
    b.CreateMemSet(scalarsPtr, b.getInt8(0), payBytes, llvm::Align(8));

    auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
    auto *nextId = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);

    auto *isValBox = b.CreateICmpSLT(typeId, b.getInt64(0));
    auto *cleanTid = b.CreateAnd(typeId, b.getInt64(0x7FFFFFFFFFFFFFFFULL));
    auto *objKind = b.CreateSelect(isValBox, b.getInt8(7), b.getInt8(0));
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
    auto *color = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(2), b.getInt8(0));
    auto *edgesPtr = b.CreateInBoundsGEP(i8Ty, obj, edgesOff);
    auto *bytesPtr = b.CreateInBoundsGEP(i8Ty, obj, layoutTotal);

    stScoped(b, nextId, obj, asGcHdr, naGcHdr);                                      // 0: id
    stScoped(b, cleanTid, gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr);         // 8: type_id
    stScoped(b, scalarsPtr, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);      // 16: scalars.ptr
    stScoped(b, sc64, gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);            // 24: scalars.len
    stScoped(b, edgesPtr, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);        // 32: edges.ptr
    stScoped(b, ec64, gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);            // 40: edges.len
    stScoped(b, bytesPtr, gepByteOffset(b, i8Ty, obj, 48), asGcHdr, naGcHdr);        // 48: bytes.ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 56), asGcHdr, naGcHdr);   // 56: bytes.len
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 64), asGcHdr, naGcHdr);   // 64: aux_u64
    stScoped(b, layoutTotal, gepByteOffset(b, i8Ty, obj, 72), asGcHdr, naGcHdr);     // 72: approx_bytes
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 80), asGcHdr, naGcHdr);   // 80: block_bytes
    stScoped(b, nullPtr, gepByteOffset(b, i8Ty, obj, 88), asGcHdr, naGcHdr);         // 88: forward_ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 96), asGcHdr, naGcHdr);   // 96..103: aux_u32 + aux_u32_2
    stScoped(b, objKind, gepByteOffset(b, i8Ty, obj, 104), asGcHdr, naGcHdr);        // 104: kind
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);   // 105: generation (.young)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 106), asGcHdr, naGcHdr);   // 106: age
    stScoped(b, color, gepByteOffset(b, i8Ty, obj, 107), asGcHdr, naGcHdr);          // 107: color
    stScoped(b, b.getInt32(0), gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);  // 108..111: rem=0, mode=.nursery(0), det=0, hb=0

    auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
    stScoped(b, obj, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(yLen, b.getInt64(1)), yLenPtr, asGcCtrl, naGcCtrl);
    b.CreateRet(obj);

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, typeId, sc32, ec32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
  }

  // 17a. __tsfg_rt_obj_get_scalar_direct(ptr obj, i32 slotIdx) -> i64
  // Single-block contiguous GcObject: `scalars[slotIdx]` resides directly at `obj + 112 + 8*slotIdx`!
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_scalar_direct");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_scalar_dir", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *zeroB = llvm::BasicBlock::Create(ctx, "zero", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateAdd(b.getInt64(112), b.CreateShl(b.CreateZExt(w->getArg(1), i64Ty), b.getInt64(3)));
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, zeroB, hotWeights);
    b.SetInsertPoint(okB);
    b.CreateRet(ldScoped(b, i64Ty, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay));
    b.SetInsertPoint(zeroB);
    b.CreateRet(b.getInt64(0));
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 17b. __tsfg_rt_obj_set_scalar_direct(ptr obj, i32 slotIdx, i64 val) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_scalar_direct");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_scalar_dir", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateAdd(b.getInt64(112), b.CreateShl(b.CreateZExt(w->getArg(1), i64Ty), b.getInt64(3)));
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, doneB, hotWeights);
    b.SetInsertPoint(okB);
    stScoped(b, w->getArg(2), b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay);
    b.CreateBr(doneB);
    b.SetInsertPoint(doneB);
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 17c. __tsfg_rt_obj_get_ref_direct(ptr obj, i32 edgeByteOff) -> ptr
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_ref_direct");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_ref_dir", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, nullB, hotWeights);
    b.SetInsertPoint(okB);
    b.CreateRet(ldScoped(b, ptrTy, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay));
    b.SetInsertPoint(nullB);
    b.CreateRet(llvm::ConstantPointerNull::get(ptrTy));
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 17d. __tsfg_rt_obj_set_ref_direct(ptr eng, ptr obj, i32 fieldIdx, i32 edgeByteOff, ptr child) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_ref_direct");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto setRefSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_obj_set_ref", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false));
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_ref_dir", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *wbB = llvm::BasicBlock::Create(ctx, "wb", w);
    auto *stB = llvm::BasicBlock::Create(ctx, "st", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *obj = w->getArg(1);
    llvm::Value *fieldIdx = w->getArg(2);
    llvm::Value *byteOff = b.CreateZExt(w->getArg(3), i64Ty);
    llvm::Value *child = w->getArg(4);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(obj, nullPtr)),
                   wbB, slowB, hotWeights);
    b.SetInsertPoint(wbB);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *noMarkB = llvm::BasicBlock::Create(ctx, "wb.nomark", w);
    auto *hdrChkB = llvm::BasicBlock::Create(ctx, "wb.hdr", w);
    auto *childChkB = llvm::BasicBlock::Create(ctx, "wb.cchk", w);
    b.CreateCondBr(b.CreateICmpEQ(marking, b.getInt8(0)), noMarkB, slowB, hotWeights);
    b.SetInsertPoint(noMarkB);
    b.CreateCondBr(b.CreateICmpEQ(child, nullPtr), stB, hdrChkB);
    b.SetInsertPoint(hdrChkB);
    auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);
    auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))),
                   stB, childChkB, hotWeights);
    b.SetInsertPoint(childChkB);
    emitChildIsOldBranch(b, w, child, stB, slowB, /*checkNull=*/false, "dir");
    b.SetInsertPoint(stB);
    stScoped(b, child, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(setRefSlow, {eng, obj, fieldIdx, child});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 16b. __tsfg_rt_alloc_compact_obj(ptr eng, i64 type_id, i32 scalar_fields, i32 ref_fields) -> ptr
  // R12-3: Constant-word linear 3-block Unified-Limit Nursery specialization + generic fallback!
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_alloc_compact_obj");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 4) {
    auto allocObjSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_alloc_obj", llvm::FunctionType::get(ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty}, false));
    llvm::SmallVector<llvm::CallInst *, 32> constC16Calls;
    for (llvm::User *U : orig->users()) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(U); ci && ci->getCalledFunction() == orig) {
        auto *tidC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
        auto *scC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
        auto *ecC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
        if (tidC && scC && ecC && scC->getZExtValue() <= 250 && ecC->getZExtValue() <= 250) {
          uint64_t kw = std::max<uint64_t>(1ULL, scC->getZExtValue() + ecC->getZExtValue());
          if (kw <= 8ULL) constC16Calls.push_back(ci);
        }
      }
    }
    if (!constC16Calls.empty()) {
      auto *vec2i64TyK = llvm::FixedVectorType::get(i64Ty, 2);
      auto *vec2ZeroK = llvm::Constant::getNullValue(vec2i64TyK);
      auto *nullPtrK = llvm::ConstantPointerNull::get(ptrTy);
      unsigned specIdx = 0;
      for (llvm::CallInst *ci : constC16Calls) {
        uint64_t rawTid = llvm::cast<llvm::ConstantInt>(ci->getArgOperand(1))->getZExtValue();
        uint64_t scV = llvm::cast<llvm::ConstantInt>(ci->getArgOperand(2))->getZExtValue();
        uint64_t ecV = llvm::cast<llvm::ConstantInt>(ci->getArgOperand(3))->getZExtValue();
        uint64_t cleanTidFull = rawTid & ~(0xE000000000000000ULL);
        const bool isSpecC8 = ((rawTid & (1ULL << 61)) != 0ULL) && scV <= 15ULL && ecV <= 15ULL &&
                              cleanTidFull >= 1ULL && cleanTidFull <= 0xFFFFULL;
        uint64_t kw = std::max<uint64_t>(1ULL, scV + ecV);
        uint64_t hdrBytes = isSpecC8 ? 8ULL : 16ULL;
        uint64_t totalBytes = hdrBytes + (kw << 3);
        uint64_t cleanTid32 = rawTid & 0xFFFFFFFFULL;
        uint64_t vboxFlag = ((static_cast<int64_t>(rawTid) < 0) ? 0x20ULL : 0x00ULL);
        uint64_t baseWord1 = cleanTid32 | ((scV & 0xFFULL) << 32) | ((ecV & 0xFFULL) << 40) | (vboxFlag << 48);
        uint64_t c8Shape = ((ecV & 0x0FULL) << 4) | (scV & 0x0FULL);
        uint64_t c8BaseWord0 = (cleanTidFull & 0xFFFFULL) | (vboxFlag << 16) | (c8Shape << 24) | (0xC0000000ULL << 32);
        auto *swFn = llvm::Function::Create(
            llvm::FunctionType::get(ptrTy, {ptrTy}, false),
            llvm::GlobalValue::InternalLinkage,
            "__tsfg_inl_c16_k_" + std::to_string(specIdx++), &llvmMod);
        stampFastInlineHelperAttrs(swFn, targetCpu, defaultFeatures);
        auto *sEntry = llvm::BasicBlock::Create(ctx, "entry", swFn);
        auto *sChk = llvm::BasicBlock::Create(ctx, "chk", swFn);
        auto *sFast = llvm::BasicBlock::Create(ctx, "fast", swFn);
        auto *sSlow = llvm::BasicBlock::Create(ctx, "slow", swFn);
        llvm::IRBuilder<> sb(sEntry);
        llvm::Value *sEng = swFn->getArg(0);
        sb.CreateCondBr(sb.CreateICmpNE(sEng, nullPtrK), sChk, sSlow, hotWeights);
        sb.SetInsertPoint(sChk);
        auto *sTc = ldScoped(sb, i32Ty, loadFastHdrPtr(sb, sEng, 16), asTrap, naTrap);
        auto *sStress = ldScoped(sb, i8Ty, loadFastHdrPtr(sb, sEng, 80), asGcCtrl, naGcCtrl);
        auto *sYLenPtr = loadFastHdrPtr(sb, sEng, 104);
        auto *sYLen = ldScoped(sb, i64Ty, sYLenPtr, asGcCtrl, naGcCtrl);
        auto *sYCap = ldScoped(sb, i64Ty, loadFastHdrPtr(sb, sEng, 168), asGcCtrl, naGcCtrl);
        auto *sCurPtr = loadFastHdrPtr(sb, sEng, 136);
        auto *sCur = ldScoped(sb, i64Ty, sCurPtr, asGcCtrl, naGcCtrl);
        auto *sLim = ldScoped(sb, i64Ty, loadFastHdrPtr(sb, sEng, 216), asGcCtrl, naGcCtrl);
        auto *sNewCur = sb.CreateAdd(sCur, sb.getInt64(totalBytes));
        auto *sOk = sb.CreateAnd(
            sb.CreateAnd(sb.CreateICmpEQ(sTc, sb.getInt32(0)), sb.CreateICmpEQ(sStress, sb.getInt8(0))),
            sb.CreateAnd(sb.CreateICmpULT(sYLen, sYCap), sb.CreateICmpULE(sNewCur, sLim)));
        sb.CreateCondBr(sOk, sFast, sSlow, hotWeights);
        sb.SetInsertPoint(sFast);
        auto *sBase = ldScoped(sb, ptrTy, loadFastHdrPtr(sb, sEng, 128), asGcCtrl, naGcCtrl);
        auto *sObj = sb.CreateInBoundsGEP(i8Ty, sBase, sCur);
        stScoped(sb, sNewCur, sCurPtr, asGcCtrl, naGcCtrl);
        auto *sPay = gepByteOffset(sb, i8Ty, sObj, hdrBytes);
        uint64_t pairs = kw / 2ULL;
        for (uint64_t p = 0; p < pairs; ++p) {
          auto *vs = sb.CreateAlignedStore(vec2ZeroK, gepByteOffset(sb, i8Ty, sPay, p * 16ULL), llvm::Align(8));
          tagScope(vs, asPay, naPay);
        }
        if ((kw & 1ULL) != 0ULL) {
          auto *ss = sb.CreateAlignedStore(sb.getInt64(0), gepByteOffset(sb, i8Ty, sPay, pairs * 16ULL), llvm::Align(8));
          tagScope(ss, asPay, naPay);
        }
        auto *sMarking = ldScoped(sb, i8Ty, loadFastHdrPtr(sb, sEng, 72), asGcCtrl, naGcCtrl);
        if (isSpecC8) {
          auto *sC8W0 = sb.CreateSelect(
              sb.CreateICmpNE(sMarking, sb.getInt8(0)),
              sb.getInt64(c8BaseWord0 | (0x04ULL << 16)),
              sb.getInt64(c8BaseWord0));
          stScoped(sb, sC8W0, sObj, asGcHdr, naGcHdr);
        } else {
          auto *sNextIdPtr = loadFastHdrPtr(sb, sEng, 152);
          auto *sNextId = ldScoped(sb, i64Ty, sNextIdPtr, asGcCtrl, naGcCtrl);
          stScoped(sb, sb.CreateAdd(sNextId, sb.getInt64(1)), sNextIdPtr, asGcCtrl, naGcCtrl);
          auto *sWord0 = sb.CreateOr(sNextId, sb.getInt64(0x8000000000000000ULL));
          auto *sWord1 = sb.CreateSelect(
              sb.CreateICmpNE(sMarking, sb.getInt8(0)),
              sb.getInt64(baseWord1 | (0x04ULL << 48)),
              sb.getInt64(baseWord1));
          stScoped(sb, sWord0, sObj, asGcHdr, naGcHdr);
          stScoped(sb, sWord1, gepByteOffset(sb, i8Ty, sObj, 8), asGcHdr, naGcHdr);
        }
        auto *sYArr = ldScoped(sb, ptrTy, loadFastHdrPtr(sb, sEng, 160), asGcCtrl, naGcCtrl);
        stScoped(sb, sObj, sb.CreateInBoundsGEP(ptrTy, sYArr, sYLen), asGcCtrl, naGcCtrl);
        stScoped(sb, sb.CreateAdd(sYLen, sb.getInt64(1)), sYLenPtr, asGcCtrl, naGcCtrl);
        sb.CreateRet(sObj);
        sb.SetInsertPoint(sSlow);
        auto *slowCi = sb.CreateCall(allocObjSlow, {sEng, sb.getInt64(rawTid),
                                                    sb.getInt32(static_cast<uint32_t>(scV)),
                                                    sb.getInt32(static_cast<uint32_t>(ecV))});
        slowCi->addFnAttr(llvm::Attribute::NoInline);
        slowCi->addFnAttr(llvm::Attribute::Cold);
        sb.CreateRet(slowCi);
        llvm::IRBuilder<> replB(ci);
        auto *newCi = replB.CreateCall(swFn, {ci->getArgOperand(0)});
        newCi->setDebugLoc(ci->getDebugLoc());
        ci->replaceAllUsesWith(newCi);
        ci->eraseFromParent();
        llvm::InlineFunctionInfo ifi;
        llvm::InlineFunction(*newCi, ifi);
        if (swFn->use_empty()) swFn->eraseFromParent();
      }
    }
    if (orig->use_empty()) {
      orig->eraseFromParent();
    } else {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_alloc_compact_obj", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *nursB = llvm::BasicBlock::Create(ctx, "nurs", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *typeId = w->getArg(1);
    llvm::Value *sc32 = w->getArg(2);
    llvm::Value *ec32 = w->getArg(3);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *okInputs = b.CreateAnd(
        b.CreateICmpNE(eng, nullPtr),
        b.CreateAnd(b.CreateICmpULE(sc32, b.getInt32(250)), b.CreateICmpULE(ec32, b.getInt32(250))));
    b.CreateCondBr(okInputs, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
    auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
    auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
    auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
    auto *okState = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateICmpULT(yLen, yCap), b.CreateICmpNE(curBase, nullPtr)));
    b.CreateCondBr(okState, nursB, slowB, hotWeights);

    b.SetInsertPoint(nursB);
    auto *sc64 = b.CreateZExt(sc32, i64Ty);
    auto *ec64 = b.CreateZExt(ec32, i64Ty);
    auto *cleanTid64 = b.CreateAnd(typeId, b.getInt64(~0xE000000000000000ULL));
    auto *isDynC8 = b.CreateAnd(
        b.CreateICmpNE(b.CreateAnd(typeId, b.getInt64(1ULL << 61)), b.getInt64(0)),
        b.CreateAnd(b.CreateAnd(b.CreateICmpULE(sc64, b.getInt64(15)), b.CreateICmpULE(ec64, b.getInt64(15))),
                    b.CreateAnd(b.CreateICmpUGE(cleanTid64, b.getInt64(1)),
                                b.CreateICmpULE(cleanTid64, b.getInt64(0xFFFFULL)))));
    auto *hdrSz64 = b.CreateSelect(isDynC8, b.getInt64(8), b.getInt64(16));
    auto *rawWords = b.CreateAdd(sc64, ec64);
    auto *words = b.CreateSelect(b.CreateICmpEQ(rawWords, b.getInt64(0)), b.getInt64(1), rawWords);
    auto *payBytes = b.CreateShl(words, b.getInt64(3));
    auto *layoutTotal = b.CreateAdd(hdrSz64, payBytes);
    auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
    auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
    auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
    auto *newCursor = b.CreateAdd(cursor, layoutTotal);
    auto *fits = b.CreateAnd(b.CreateICmpULE(layoutTotal, b.getInt64(2048)),
                             b.CreateICmpULE(newCursor, effLim));
    b.CreateCondBr(fits, fastB, slowB, hotWeights);

    auto *zLPB = llvm::BasicBlock::Create(ctx, "z.lp", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    b.SetInsertPoint(fastB);
    auto *obj = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
    stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);
    auto *scalarsPtr = b.CreateInBoundsGEP(i8Ty, obj, hdrSz64);
    auto *vec2i64TyC = llvm::FixedVectorType::get(i64Ty, 2);
    auto *vec2ZeroC = llvm::Constant::getNullValue(vec2i64TyC);
    auto *zSw = b.CreateSwitch(words, zLPB, 8);
    for (uint64_t kw = 1; kw <= 8; ++kw) {
      auto *zb = llvm::BasicBlock::Create(ctx, "z.u." + std::to_string(kw), w);
      zSw->addCase(b.getInt64(kw), zb);
      llvm::IRBuilder<> zbld(zb);
      uint64_t pairs = kw / 2;
      for (uint64_t p = 0; p < pairs; ++p) {
        auto *vs = zbld.CreateAlignedStore(vec2ZeroC, gepByteOffset(zbld, i8Ty, scalarsPtr, p * 16), llvm::Align(8));
        tagScope(vs, asPay, naPay);
      }
      if ((kw & 1) != 0) {
        auto *ss = zbld.CreateAlignedStore(zbld.getInt64(0), gepByteOffset(zbld, i8Ty, scalarsPtr, pairs * 16), llvm::Align(8));
        tagScope(ss, asPay, naPay);
      }
      zbld.CreateBr(hdrB);
    }

    b.SetInsertPoint(zLPB);
    auto *zIdx = b.CreatePHI(i64Ty, 2, "z.i");
    zIdx->addIncoming(b.getInt64(0), fastB);
    auto *zSlot = b.CreateInBoundsGEP(i64Ty, scalarsPtr, zIdx);
    auto *zSt = b.CreateAlignedStore(b.getInt64(0), zSlot, llvm::Align(8));
    tagScope(zSt, asPay, naPay);
    auto *zNext = b.CreateAdd(zIdx, b.getInt64(1), "z.next", true, true);
    zIdx->addIncoming(zNext, zLPB);
    b.CreateCondBr(b.CreateICmpULT(zNext, words), zLPB, hdrB);

    auto *hdrC8B = llvm::BasicBlock::Create(ctx, "hdr.c8", w);
    auto *hdrC16B = llvm::BasicBlock::Create(ctx, "hdr.c16", w);
    auto *hdrYoungB = llvm::BasicBlock::Create(ctx, "hdr.yng", w);
    b.SetInsertPoint(hdrB);
    auto *isValBox = b.CreateICmpSLT(typeId, b.getInt64(0));
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
    auto *colorBits = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(0x04), b.getInt8(0x00));
    auto *vboxBit = b.CreateSelect(isValBox, b.getInt8(0x20), b.getInt8(0x00));
    auto *flags8 = b.CreateOr(colorBits, vboxBit);
    b.CreateCondBr(isDynC8, hdrC8B, hdrC16B);

    b.SetInsertPoint(hdrC8B);
    auto *c8Shape64 = b.CreateOr(b.CreateShl(b.CreateAnd(ec64, b.getInt64(0xF)), b.getInt64(4)),
                                 b.CreateAnd(sc64, b.getInt64(0xF)));
    auto *c8W0 = b.CreateOr(
        b.CreateOr(b.CreateAnd(cleanTid64, b.getInt64(0xFFFFULL)),
                   b.CreateShl(b.CreateZExt(flags8, i64Ty), b.getInt64(16))),
        b.CreateOr(b.CreateShl(c8Shape64, b.getInt64(24)),
                   b.getInt64(0xC000000000000000ULL)));
    stScoped(b, c8W0, obj, asGcHdr, naGcHdr);
    b.CreateBr(hdrYoungB);

    b.SetInsertPoint(hdrC16B);
    auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
    auto *nextId = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);
    auto *word0 = b.CreateOr(nextId, b.getInt64(0x8000000000000000ULL));
    auto *cleanTid32 = b.CreateTrunc(cleanTid64, i32Ty);
    auto *w1Tid = b.CreateZExt(cleanTid32, i64Ty);
    auto *w1Sc = b.CreateShl(b.CreateAnd(sc64, b.getInt64(0xFF)), b.getInt64(32));
    auto *w1Ec = b.CreateShl(b.CreateAnd(ec64, b.getInt64(0xFF)), b.getInt64(40));
    auto *w1Fl = b.CreateShl(b.CreateZExt(flags8, i64Ty), b.getInt64(48));
    auto *word1 = b.CreateOr(b.CreateOr(w1Tid, w1Sc), b.CreateOr(w1Ec, w1Fl));
    stScoped(b, word0, obj, asGcHdr, naGcHdr);
    stScoped(b, word1, gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr);
    b.CreateBr(hdrYoungB);

    b.SetInsertPoint(hdrYoungB);

    auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
    stScoped(b, obj, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(yLen, b.getInt64(1)), yLenPtr, asGcCtrl, naGcCtrl);
    b.CreateRet(obj);

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(allocObjSlow, {eng, typeId, sc32, ec32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
    }
  }

  // 16b2. __tsfg_rt_alloc_compact_pair(ptr eng, i64 tid1, i32 sc1, i32 ec1, i64 tid2, i32 sc2, i32 ec2) -> {ptr, ptr}
  // R11 Pillar 2: Single-check Contiguous Nursery Pair Bump Allocation!
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_alloc_compact_pair");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 7) {
    auto *ptrPairTy = llvm::StructType::get(ctx, {ptrTy, ptrTy});
    if (orig->getReturnType() == ptrPairTy) {
      auto allocObjSlow = llvmMod.getOrInsertFunction(
          "tsfg_rt_alloc_obj", llvm::FunctionType::get(ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty}, false));
      auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                       "__tsfg_inl_alloc_compact_pair", &llvmMod);
      stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
      auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
      auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
      auto *nursB = llvm::BasicBlock::Create(ctx, "nurs", w);
      auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
      auto *z2B = llvm::BasicBlock::Create(ctx, "z2", w);
      auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
      auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
      llvm::IRBuilder<> b(entry);
      llvm::Value *eng = w->getArg(0);
      llvm::Value *tid1 = w->getArg(1);
      llvm::Value *sc1 = w->getArg(2);
      llvm::Value *ec1 = w->getArg(3);
      llvm::Value *tid2 = w->getArg(4);
      llvm::Value *sc2 = w->getArg(5);
      llvm::Value *ec2 = w->getArg(6);
      auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
      auto *okIn1 = b.CreateAnd(b.CreateICmpULE(sc1, b.getInt32(8)), b.CreateICmpULE(ec1, b.getInt32(8)));
      auto *okIn2 = b.CreateAnd(b.CreateICmpULE(sc2, b.getInt32(8)), b.CreateICmpULE(ec2, b.getInt32(8)));
      b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateAnd(okIn1, okIn2)),
                     chkB, slowB, hotWeights);

      b.SetInsertPoint(chkB);
      auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
      auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
      auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
      auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
      auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
      auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
      auto *newYLen = b.CreateAdd(yLen, b.getInt64(2));
      auto *okState = b.CreateAnd(
          b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
          b.CreateAnd(b.CreateICmpULE(newYLen, yCap), b.CreateICmpNE(curBase, nullPtr)));
      b.CreateCondBr(okState, nursB, slowB, hotWeights);

      b.SetInsertPoint(nursB);
      auto *sc1_64 = b.CreateZExt(sc1, i64Ty);
      auto *ec1_64 = b.CreateZExt(ec1, i64Ty);
      auto *ctid1 = b.CreateAnd(tid1, b.getInt64(~0xE000000000000000ULL));
      auto *isC8_1 = b.CreateAnd(
          b.CreateICmpNE(b.CreateAnd(tid1, b.getInt64(1ULL << 61)), b.getInt64(0)),
          b.CreateAnd(b.CreateICmpUGE(ctid1, b.getInt64(1)), b.CreateICmpULE(ctid1, b.getInt64(0xFFFFULL))));
      auto *hsz1 = b.CreateSelect(isC8_1, b.getInt64(8), b.getInt64(16));
      auto *rw1 = b.CreateAdd(sc1_64, ec1_64);
      auto *w1 = b.CreateSelect(b.CreateICmpEQ(rw1, b.getInt64(0)), b.getInt64(1), rw1);
      auto *sz1 = b.CreateAdd(hsz1, b.CreateShl(w1, b.getInt64(3)));

      auto *sc2_64 = b.CreateZExt(sc2, i64Ty);
      auto *ec2_64 = b.CreateZExt(ec2, i64Ty);
      auto *ctid2 = b.CreateAnd(tid2, b.getInt64(~0xE000000000000000ULL));
      auto *isC8_2 = b.CreateAnd(
          b.CreateICmpNE(b.CreateAnd(tid2, b.getInt64(1ULL << 61)), b.getInt64(0)),
          b.CreateAnd(b.CreateICmpUGE(ctid2, b.getInt64(1)), b.CreateICmpULE(ctid2, b.getInt64(0xFFFFULL))));
      auto *hsz2 = b.CreateSelect(isC8_2, b.getInt64(8), b.getInt64(16));
      auto *rw2 = b.CreateAdd(sc2_64, ec2_64);
      auto *w2 = b.CreateSelect(b.CreateICmpEQ(rw2, b.getInt64(0)), b.getInt64(1), rw2);
      auto *sz2 = b.CreateAdd(hsz2, b.CreateShl(w2, b.getInt64(3)));

      auto *totalBytes = b.CreateAdd(sz1, sz2);
      auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
      auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
      auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
      auto *newCursor = b.CreateAdd(cursor, totalBytes);
      auto *fits = b.CreateAnd(b.CreateICmpULE(totalBytes, b.getInt64(2048)),
                               b.CreateICmpULE(newCursor, effLim));
      b.CreateCondBr(fits, fastB, slowB, hotWeights);

      b.SetInsertPoint(fastB);
      auto *obj1 = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
      auto *obj2 = b.CreateInBoundsGEP(i8Ty, curBase, b.CreateAdd(cursor, sz1));
      stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);

      auto *vec2i64TyP = llvm::FixedVectorType::get(i64Ty, 2);
      auto *vec2ZeroP = llvm::Constant::getNullValue(vec2i64TyP);
      auto emitUnrolledZero16 = [&](llvm::Value *payBase, llvm::Value *wordsVal,
                                    llvm::BasicBlock *doneZeroB, const char *pfx) {
        auto *defB = llvm::BasicBlock::Create(ctx, std::string(pfx) + ".def", w);
        auto *sw = b.CreateSwitch(wordsVal, defB, 16);
        for (uint64_t kw = 1; kw <= 16; ++kw) {
          auto *zb = llvm::BasicBlock::Create(ctx, std::string(pfx) + "." + std::to_string(kw), w);
          sw->addCase(b.getInt64(kw), zb);
          llvm::IRBuilder<> zbld(zb);
          uint64_t pairs = kw / 2;
          for (uint64_t p = 0; p < pairs; ++p) {
            auto *vs = zbld.CreateAlignedStore(vec2ZeroP, gepByteOffset(zbld, i8Ty, payBase, p * 16), llvm::Align(8));
            tagScope(vs, asPay, naPay);
          }
          if ((kw & 1) != 0) {
            auto *ss = zbld.CreateAlignedStore(zbld.getInt64(0), gepByteOffset(zbld, i8Ty, payBase, pairs * 16), llvm::Align(8));
            tagScope(ss, asPay, naPay);
          }
          zbld.CreateBr(doneZeroB);
        }
        llvm::IRBuilder<> db(defB);
        db.CreateBr(doneZeroB);
      };
      emitUnrolledZero16(b.CreateInBoundsGEP(i8Ty, obj1, hsz1), w1, z2B, "pz1");
      b.SetInsertPoint(z2B);
      emitUnrolledZero16(b.CreateInBoundsGEP(i8Ty, obj2, hsz2), w2, hdrB, "pz2");

      b.SetInsertPoint(hdrB);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
      auto *colorBits = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(0x04), b.getInt8(0x00));

      auto emitWriteCompactHdr = [&](llvm::Value *o, llvm::Value *isC8V, llvm::Value *ctid,
                                     llvm::Value *tid, llvm::Value *sc64, llvm::Value *ec64,
                                     const char *tagPfx) {
        auto *c8HB = llvm::BasicBlock::Create(ctx, std::string(tagPfx) + ".c8", w);
        auto *c16HB = llvm::BasicBlock::Create(ctx, std::string(tagPfx) + ".c16", w);
        auto *contHB = llvm::BasicBlock::Create(ctx, std::string(tagPfx) + ".ok", w);
        auto *isValBox = b.CreateICmpSLT(tid, b.getInt64(0));
        auto *vboxBit = b.CreateSelect(isValBox, b.getInt8(0x20), b.getInt8(0x00));
        auto *flags8 = b.CreateOr(colorBits, vboxBit);
        b.CreateCondBr(isC8V, c8HB, c16HB);
        b.SetInsertPoint(c8HB);
        auto *sh64 = b.CreateOr(b.CreateShl(b.CreateAnd(ec64, b.getInt64(0xF)), b.getInt64(4)),
                                b.CreateAnd(sc64, b.getInt64(0xF)));
        auto *cw0 = b.CreateOr(
            b.CreateOr(b.CreateAnd(ctid, b.getInt64(0xFFFFULL)),
                       b.CreateShl(b.CreateZExt(flags8, i64Ty), b.getInt64(16))),
            b.CreateOr(b.CreateShl(sh64, b.getInt64(24)), b.getInt64(0xC000000000000000ULL)));
        stScoped(b, cw0, o, asGcHdr, naGcHdr);
        b.CreateBr(contHB);
        b.SetInsertPoint(c16HB);
        auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
        auto *oid = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
        stScoped(b, b.CreateAdd(oid, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);
        auto *word0 = b.CreateOr(oid, b.getInt64(0x8000000000000000ULL));
        auto *cleanTid32 = b.CreateTrunc(ctid, i32Ty);
        auto *w1Tid = b.CreateZExt(cleanTid32, i64Ty);
        auto *w1Sc = b.CreateShl(b.CreateAnd(sc64, b.getInt64(0xFF)), b.getInt64(32));
        auto *w1Ec = b.CreateShl(b.CreateAnd(ec64, b.getInt64(0xFF)), b.getInt64(40));
        auto *w1Fl = b.CreateShl(b.CreateZExt(flags8, i64Ty), b.getInt64(48));
        auto *word1 = b.CreateOr(b.CreateOr(w1Tid, w1Sc), b.CreateOr(w1Ec, w1Fl));
        stScoped(b, word0, o, asGcHdr, naGcHdr);
        stScoped(b, word1, gepByteOffset(b, i8Ty, o, 8), asGcHdr, naGcHdr);
        b.CreateBr(contHB);
        b.SetInsertPoint(contHB);
      };
      emitWriteCompactHdr(obj1, isC8_1, ctid1, tid1, sc1_64, ec1_64, "ph1");
      emitWriteCompactHdr(obj2, isC8_2, ctid2, tid2, sc2_64, ec2_64, "ph2");

      auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
      stScoped(b, obj1, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
      stScoped(b, obj2, b.CreateInBoundsGEP(ptrTy, youngArr, b.CreateAdd(yLen, b.getInt64(1))), asGcCtrl, naGcCtrl);
      stScoped(b, newYLen, yLenPtr, asGcCtrl, naGcCtrl);

      llvm::Value *fastPair = llvm::PoisonValue::get(ptrPairTy);
      fastPair = b.CreateInsertValue(fastPair, obj1, 0);
      fastPair = b.CreateInsertValue(fastPair, obj2, 1);
      b.CreateRet(fastPair);

      // Slow fallback: allocate ONLY obj1 and return {obj1, null} so caller roots obj1 in its
      // shadow slot BEFORE running obj2's slow-path tsfg_rt_alloc_obj (100% moving-GC safe!).
      b.SetInsertPoint(slowB);
      auto *slowObj1 = b.CreateCall(allocObjSlow, {eng, tid1, sc1, ec1});
      slowObj1->addFnAttr(llvm::Attribute::NoInline);
      slowObj1->addFnAttr(llvm::Attribute::Cold);
      llvm::Value *slowPair = llvm::PoisonValue::get(ptrPairTy);
      slowPair = b.CreateInsertValue(slowPair, slowObj1, 0);
      slowPair = b.CreateInsertValue(slowPair, nullPtr, 1);
      b.CreateRet(slowPair);

      inlineAllCallsToWrapper(orig, w);
      if (orig->use_empty()) orig->eraseFromParent();
    }
  }

  // 16c. tsfg_rt_alloc_array(ptr eng, i32 initial_len) -> ptr
  // Inline bump-pointer Nursery allocation for `[]` (`initial_len == 0`, `cap = 10` = 352B) eliminating C-ABI & early resizePayload!
  if (auto *orig = llvmMod.getFunction("tsfg_rt_alloc_array");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 2) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_alloc_array", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *nursB = llvm::BasicBlock::Create(ctx, "nurs", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *initLen32 = w->getArg(1);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpULE(initLen32, b.getInt32(4))),
                   chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
    auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
    auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
    auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
    auto *okState = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateICmpULT(yLen, yCap), b.CreateICmpNE(curBase, nullPtr)));
    b.CreateCondBr(okState, nursB, slowB, hotWeights);

    b.SetInsertPoint(nursB);
    auto *isZeroLen = b.CreateICmpEQ(initLen32, b.getInt32(0));
    auto *cap64 = b.CreateSelect(isZeroLen, b.getInt64(10), b.getInt64(4));
    auto *sc64 = b.CreateSelect(isZeroLen, b.getInt64(20), b.getInt64(8));
    auto *edgesOff64 = b.CreateSelect(isZeroLen, b.getInt64(272), b.getInt64(176));
    auto *total64 = b.CreateSelect(isZeroLen, b.getInt64(352), b.getInt64(208));
    auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
    auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
    auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
    auto *newCursor = b.CreateAdd(cursor, total64);
    auto *fits = b.CreateICmpULE(newCursor, effLim);
    b.CreateCondBr(fits, fastB, slowB, hotWeights);

    auto *zExtraB = llvm::BasicBlock::Create(ctx, "z.cap10", w);
    auto *hdrArrB = llvm::BasicBlock::Create(ctx, "arr.hdr", w);
    b.SetInsertPoint(fastB);
    auto *obj = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
    stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);
    auto *scalarsPtr = gepByteOffset(b, i8Ty, obj, 112);
    auto *vec2i64Ty = llvm::FixedVectorType::get(i64Ty, 2);
    auto *vec2Zero = llvm::Constant::getNullValue(vec2i64Ty);
    for (uint64_t zOff = 0; zOff < (208 - 112); zOff += 16) {
      auto *zs = b.CreateAlignedStore(vec2Zero, gepByteOffset(b, i8Ty, scalarsPtr, zOff), llvm::Align(8));
      tagScope(zs, asPay, naPay);
    }
    b.CreateCondBr(isZeroLen, zExtraB, hdrArrB);

    b.SetInsertPoint(zExtraB);
    for (uint64_t zOff = (208 - 112); zOff < (352 - 112); zOff += 16) {
      auto *zs = b.CreateAlignedStore(vec2Zero, gepByteOffset(b, i8Ty, scalarsPtr, zOff), llvm::Align(8));
      tagScope(zs, asPay, naPay);
    }
    b.CreateBr(hdrArrB);

    b.SetInsertPoint(hdrArrB);
    auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
    auto *nextId = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);

    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
    auto *color = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(2), b.getInt8(0));
    auto *edgesPtr = b.CreateInBoundsGEP(i8Ty, obj, edgesOff64);
    auto *bytesPtr = b.CreateInBoundsGEP(i8Ty, obj, total64);

    stScoped(b, nextId, obj, asGcHdr, naGcHdr);                                      // 0: id
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr);    // 8: type_id
    stScoped(b, scalarsPtr, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);      // 16: scalars.ptr
    stScoped(b, sc64, gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);            // 24: scalars.len
    stScoped(b, edgesPtr, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);        // 32: edges.ptr
    stScoped(b, cap64, gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);           // 40: edges.len
    stScoped(b, bytesPtr, gepByteOffset(b, i8Ty, obj, 48), asGcHdr, naGcHdr);        // 48: bytes.ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 56), asGcHdr, naGcHdr);   // 56: bytes.len
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 64), asGcHdr, naGcHdr);   // 64: aux_u64 (boxed=0)
    stScoped(b, total64, gepByteOffset(b, i8Ty, obj, 72), asGcHdr, naGcHdr);         // 72: approx_bytes
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 80), asGcHdr, naGcHdr);   // 80: block_bytes
    stScoped(b, nullPtr, gepByteOffset(b, i8Ty, obj, 88), asGcHdr, naGcHdr);         // 88: forward_ptr
    stScoped(b, b.CreateZExt(initLen32, i64Ty), gepByteOffset(b, i8Ty, obj, 96), asGcHdr, naGcHdr); // 96..103: len=initLen32, borrows=0
    stScoped(b, b.getInt8(2), gepByteOffset(b, i8Ty, obj, 104), asGcHdr, naGcHdr);   // 104: kind (.array_backing=2)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);   // 105: generation (.young)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 106), asGcHdr, naGcHdr);   // 106: age
    stScoped(b, color, gepByteOffset(b, i8Ty, obj, 107), asGcHdr, naGcHdr);          // 107: color
    stScoped(b, b.getInt32(0), gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);  // 108..111: rem=0, mode=.nursery

    auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
    stScoped(b, obj, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(yLen, b.getInt64(1)), yLenPtr, asGcCtrl, naGcCtrl);
    b.CreateRet(obj);

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, initLen32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineCallsToWrapperBounded(orig, w, 1600);
  }

  // 16d. tsfg_rt_alloc_packed_array(ptr eng, i32 elem_kind, i32 initial_len) -> ptr
  // Inline bump-pointer Nursery allocation for packed scalar arrays (`initial_len == 0`, 64B buffer = 176B total)!
  if (auto *orig = llvmMod.getFunction("tsfg_rt_alloc_packed_array");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 3) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_alloc_packed_array", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *nursB = llvm::BasicBlock::Create(ctx, "nurs", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *kind32 = w->getArg(1);
    llvm::Value *initLen32 = w->getArg(2);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *kindOk = b.CreateAnd(b.CreateICmpUGE(kind32, b.getInt32(1)), b.CreateICmpULE(kind32, b.getInt32(12)));
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr),
                               b.CreateAnd(kindOk, b.CreateICmpEQ(initLen32, b.getInt32(0)))),
                   chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
    auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
    auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
    auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
    auto *okState = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateICmpULT(yLen, yCap), b.CreateICmpNE(curBase, nullPtr)));
    b.CreateCondBr(okState, nursB, slowB, hotWeights);

    b.SetInsertPoint(nursB);
    auto *isRef12 = b.CreateICmpEQ(kind32, b.getInt32(12));
    auto *isWide64 = b.CreateAnd(b.CreateICmpUGE(kind32, b.getInt32(9)), b.CreateICmpULE(kind32, b.getInt32(11)));
    auto *total64 = b.CreateSelect(isRef12, b.getInt64(192),
                                   b.CreateSelect(isWide64, b.getInt64(144), b.getInt64(128)));
    auto *edgesLen64 = b.CreateSelect(isRef12, b.getInt64(10), b.getInt64(0));
    auto *bytesLen64 = b.CreateSelect(isRef12, b.getInt64(0),
                                      b.CreateSelect(isWide64, b.getInt64(32), b.getInt64(16)));
    auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
    auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
    auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
    auto *newCursor = b.CreateAdd(cursor, total64);
    auto *fits = b.CreateICmpULE(newCursor, effLim);
    b.CreateCondBr(fits, fastB, slowB, hotWeights);

    auto *zWideB = llvm::BasicBlock::Create(ctx, "z.wide", w);
    auto *zRefTailB = llvm::BasicBlock::Create(ctx, "z.ref12", w);
    auto *hdrPkaB = llvm::BasicBlock::Create(ctx, "pka.hdr", w);
    b.SetInsertPoint(fastB);
    auto *obj = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
    stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);
    auto *payPtr = gepByteOffset(b, i8Ty, obj, 112);
    auto *vec2i64TyP = llvm::FixedVectorType::get(i64Ty, 2);
    auto *vec2ZeroP = llvm::Constant::getNullValue(vec2i64TyP);
    {
      auto *zs = b.CreateAlignedStore(vec2ZeroP, payPtr, llvm::Align(8));
      tagScope(zs, asPay, naPay);
    }
    b.CreateCondBr(b.CreateOr(isWide64, isRef12), zWideB, hdrPkaB);

    b.SetInsertPoint(zWideB);
    {
      auto *zs = b.CreateAlignedStore(vec2ZeroP, gepByteOffset(b, i8Ty, payPtr, 16), llvm::Align(8));
      tagScope(zs, asPay, naPay);
    }
    b.CreateCondBr(isRef12, zRefTailB, hdrPkaB);

    b.SetInsertPoint(zRefTailB);
    for (uint64_t zOff = 32; zOff < 80; zOff += 16) {
      auto *zs = b.CreateAlignedStore(vec2ZeroP, gepByteOffset(b, i8Ty, payPtr, zOff), llvm::Align(8));
      tagScope(zs, asPay, naPay);
    }
    b.CreateBr(hdrPkaB);

    b.SetInsertPoint(hdrPkaB);
    auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
    auto *nextId = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);

    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
    auto *color = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(2), b.getInt8(0));
    auto *kind64 = b.CreateZExt(kind32, i64Ty);
    auto *bytesPtr = b.CreateSelect(isRef12, gepByteOffset(b, i8Ty, obj, 192), payPtr);

    stScoped(b, nextId, obj, asGcHdr, naGcHdr);                                       // 0: id
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr);     // 8: type_id
    stScoped(b, payPtr, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);           // 16: scalars.ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);    // 24: scalars.len
    stScoped(b, payPtr, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);           // 32: edges.ptr
    stScoped(b, edgesLen64, gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);       // 40: edges.len
    stScoped(b, bytesPtr, gepByteOffset(b, i8Ty, obj, 48), asGcHdr, naGcHdr);         // 48: bytes.ptr
    stScoped(b, bytesLen64, gepByteOffset(b, i8Ty, obj, 56), asGcHdr, naGcHdr);       // 56: bytes.len
    stScoped(b, kind64, gepByteOffset(b, i8Ty, obj, 64), asGcHdr, naGcHdr);           // 64: aux_u64 (PackedArrayKind / Ref12)
    stScoped(b, total64, gepByteOffset(b, i8Ty, obj, 72), asGcHdr, naGcHdr);          // 72: approx_bytes
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 80), asGcHdr, naGcHdr);    // 80: block_bytes
    stScoped(b, nullPtr, gepByteOffset(b, i8Ty, obj, 88), asGcHdr, naGcHdr);          // 88: forward_ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 96), asGcHdr, naGcHdr);    // 96..103: len=0, borrows=0
    stScoped(b, b.getInt8(2), gepByteOffset(b, i8Ty, obj, 104), asGcHdr, naGcHdr);    // 104: kind (.array_backing=2)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);    // 105: generation (.young)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 106), asGcHdr, naGcHdr);    // 106: age
    stScoped(b, color, gepByteOffset(b, i8Ty, obj, 107), asGcHdr, naGcHdr);           // 107: color
    stScoped(b, b.getInt32(0), gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);   // 108..111: rem=0, mode=.nursery

    auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
    stScoped(b, obj, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(yLen, b.getInt64(1)), yLenPtr, asGcCtrl, naGcCtrl);
    b.CreateRet(obj);

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, kind32, initLen32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineCallsToWrapperBounded(orig, w, 1600);
  }

  // 16e/16f. tsfg_rt_alloc_map(ptr eng) -> ptr (kind=5) & tsfg_rt_alloc_set(ptr eng) -> ptr (kind=6)
  // Lazy empty 112B Nursery header bump fast-path (0 payload bytes zeroed; grows on first insert!).
  auto emitInlineEmptyCollectionAlloc = [&](const char *extSym, const char *inlSym, uint8_t objKind) {
    auto *orig = llvmMod.getFunction(extSym);
    if (!orig || !orig->isDeclaration() || orig->use_empty() || orig->arg_size() != 1) return;
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     inlSym, &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateICmpNE(eng, nullPtr), chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
    auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
    auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
    auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
    auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
    auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
    auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
    auto *newCursor = b.CreateAdd(cursor, b.getInt64(112));
    auto *okState = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateAnd(b.CreateICmpULT(yLen, yCap), b.CreateICmpNE(curBase, nullPtr)),
                    b.CreateICmpULE(newCursor, effLim)));
    b.CreateCondBr(okState, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    auto *obj = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
    stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);
    auto *payPtr = gepByteOffset(b, i8Ty, obj, 112);
    auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
    auto *nextId = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
    auto *color = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(2), b.getInt8(0));

    stScoped(b, nextId, obj, asGcHdr, naGcHdr);                                       // 0: id
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr);     // 8: type_id
    stScoped(b, payPtr, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);           // 16: scalars.ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);    // 24: scalars.len
    stScoped(b, payPtr, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);           // 32: edges.ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);    // 40: edges.len
    stScoped(b, payPtr, gepByteOffset(b, i8Ty, obj, 48), asGcHdr, naGcHdr);           // 48: bytes.ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 56), asGcHdr, naGcHdr);    // 56: bytes.len
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 64), asGcHdr, naGcHdr);    // 64: aux_u64 (tombstones=0)
    stScoped(b, b.getInt64(112), gepByteOffset(b, i8Ty, obj, 72), asGcHdr, naGcHdr);  // 72: approx_bytes
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 80), asGcHdr, naGcHdr);    // 80: block_bytes
    stScoped(b, nullPtr, gepByteOffset(b, i8Ty, obj, 88), asGcHdr, naGcHdr);          // 88: forward_ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 96), asGcHdr, naGcHdr);    // 96..103: aux_u32=0, aux_u32_2=0
    stScoped(b, b.getInt8(objKind), gepByteOffset(b, i8Ty, obj, 104), asGcHdr, naGcHdr); // 104: kind (.map_obj=5 / .set_obj=6)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);    // 105: generation (.young)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 106), asGcHdr, naGcHdr);    // 106: age
    stScoped(b, color, gepByteOffset(b, i8Ty, obj, 107), asGcHdr, naGcHdr);           // 107: color
    stScoped(b, b.getInt32(0), gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);   // 108..111: rem=0, mode=.nursery

    auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
    stScoped(b, obj, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(yLen, b.getInt64(1)), yLenPtr, asGcCtrl, naGcCtrl);
    b.CreateRet(obj);

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineCallsToWrapperBounded(orig, w, 1600);
  };
  // 16e. tsfg_rt_alloc_map(ptr eng) -> ptr: pre-sized cap=4, buckets=8 (336B = 112B hdr + 128B sc + 64B ed + 32B buckets)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_alloc_map");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 1) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_alloc_map", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateICmpNE(eng, nullPtr), chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
    auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
    auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
    auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
    auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
    auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
    auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
    auto *newCursor = b.CreateAdd(cursor, b.getInt64(336));
    auto *okState = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateAnd(b.CreateICmpULT(yLen, yCap), b.CreateICmpNE(curBase, nullPtr)),
                    b.CreateICmpULE(newCursor, effLim)));
    b.CreateCondBr(okState, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    auto *obj = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
    stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);
    auto *scPtr = gepByteOffset(b, i8Ty, obj, 112);
    auto *edPtr = gepByteOffset(b, i8Ty, obj, 240);
    auto *byPtr = gepByteOffset(b, i8Ty, obj, 304);
    auto *vec2i64TyM = llvm::FixedVectorType::get(i64Ty, 2);
    auto *vec2ZeroM = llvm::Constant::getNullValue(vec2i64TyM);
    for (uint64_t zOff = 0; zOff < 224; zOff += 16) {
      auto *zs = b.CreateAlignedStore(vec2ZeroM, gepByteOffset(b, i8Ty, scPtr, zOff), llvm::Align(8));
      tagScope(zs, asPay, naPay);
    }
    auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
    auto *nextId = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcCtrl, naGcCtrl);
    auto *color = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(2), b.getInt8(0));

    stScoped(b, nextId, obj, asGcHdr, naGcHdr);                                       // 0: id
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr);     // 8: type_id
    stScoped(b, scPtr, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);            // 16: scalars.ptr
    stScoped(b, b.getInt64(16), gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);   // 24: scalars.len (4*4)
    stScoped(b, edPtr, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);            // 32: edges.ptr
    stScoped(b, b.getInt64(8), gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);    // 40: edges.len (4*2)
    stScoped(b, byPtr, gepByteOffset(b, i8Ty, obj, 48), asGcHdr, naGcHdr);            // 48: bytes.ptr
    stScoped(b, b.getInt64(32), gepByteOffset(b, i8Ty, obj, 56), asGcHdr, naGcHdr);   // 56: bytes.len (8*4)
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 64), asGcHdr, naGcHdr);    // 64: aux_u64 (tombstones=0)
    stScoped(b, b.getInt64(336), gepByteOffset(b, i8Ty, obj, 72), asGcHdr, naGcHdr);  // 72: approx_bytes
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 80), asGcHdr, naGcHdr);    // 80: block_bytes
    stScoped(b, nullPtr, gepByteOffset(b, i8Ty, obj, 88), asGcHdr, naGcHdr);          // 88: forward_ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 96), asGcHdr, naGcHdr);    // 96..103: aux_u32=0, aux_u32_2=0
    stScoped(b, b.getInt8(5), gepByteOffset(b, i8Ty, obj, 104), asGcHdr, naGcHdr);    // 104: kind (.map_obj=5)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);    // 105: generation (.young)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 106), asGcHdr, naGcHdr);    // 106: age
    stScoped(b, color, gepByteOffset(b, i8Ty, obj, 107), asGcHdr, naGcHdr);           // 107: color
    stScoped(b, b.getInt32(0), gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);   // 108..111: rem=0, mode=.nursery

    auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
    stScoped(b, obj, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(yLen, b.getInt64(1)), yLenPtr, asGcCtrl, naGcCtrl);
    b.CreateRet(obj);

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineCallsToWrapperBounded(orig, w, 1600);
  }
  // 16f. tsfg_rt_alloc_set(ptr eng) -> ptr: matches collection-ops.zig allocSet cap=2, buckets=4 (176B = 112B hdr + 32B sc + 16B ed + 16B buckets)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_alloc_set");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 1) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_alloc_set", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateICmpNE(eng, nullPtr), chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *stress = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 80), asGcCtrl, naGcCtrl);
    auto *yLenPtr = loadFastHdrPtr(b, eng, 104);
    auto *yLen = ldScoped(b, i64Ty, yLenPtr, asGcCtrl, naGcCtrl);
    auto *yCap = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 168), asGcCtrl, naGcCtrl);
    auto *curBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 128), asGcCtrl, naGcCtrl);
    auto *cursorPtr = loadFastHdrPtr(b, eng, 136);
    auto *cursor = ldScoped(b, i64Ty, cursorPtr, asGcCtrl, naGcCtrl);
    auto *effLim = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 216), asGcCtrl, naGcCtrl);
    auto *newCursor = b.CreateAdd(cursor, b.getInt64(176));
    auto *okState = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpEQ(stress, b.getInt8(0))),
        b.CreateAnd(b.CreateAnd(b.CreateICmpULT(yLen, yCap), b.CreateICmpNE(curBase, nullPtr)),
                    b.CreateICmpULE(newCursor, effLim)));
    b.CreateCondBr(okState, fastB, slowB, hotWeights);

    b.SetInsertPoint(fastB);
    auto *obj = b.CreateInBoundsGEP(i8Ty, curBase, cursor);
    stScoped(b, newCursor, cursorPtr, asGcCtrl, naGcCtrl);
    auto *scPtr = gepByteOffset(b, i8Ty, obj, 112);
    auto *edPtr = gepByteOffset(b, i8Ty, obj, 144);
    auto *byPtr = gepByteOffset(b, i8Ty, obj, 160);
    auto *vec2i64TyS = llvm::FixedVectorType::get(i64Ty, 2);
    auto *vec2ZeroS = llvm::Constant::getNullValue(vec2i64TyS);
    for (uint64_t zOff = 0; zOff < 64; zOff += 16) {
      auto *zs = b.CreateAlignedStore(vec2ZeroS, gepByteOffset(b, i8Ty, scPtr, zOff), llvm::Align(8));
      tagScope(zs, asPay, naPay);
    }
    auto *nextIdPtr = loadFastHdrPtr(b, eng, 152);
    auto *nextId = ldScoped(b, i64Ty, nextIdPtr, asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(nextId, b.getInt64(1)), nextIdPtr, asGcCtrl, naGcCtrl);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *color = b.CreateSelect(b.CreateICmpNE(marking, b.getInt8(0)), b.getInt8(2), b.getInt8(0));

    stScoped(b, nextId, obj, asGcHdr, naGcHdr);                                       // 0: id
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 8), asGcHdr, naGcHdr);     // 8: type_id
    stScoped(b, scPtr, gepByteOffset(b, i8Ty, obj, 16), asGcHdr, naGcHdr);            // 16: scalars.ptr
    stScoped(b, b.getInt64(4), gepByteOffset(b, i8Ty, obj, 24), asGcHdr, naGcHdr);    // 24: scalars.len (2*2)
    stScoped(b, edPtr, gepByteOffset(b, i8Ty, obj, 32), asGcHdr, naGcHdr);            // 32: edges.ptr
    stScoped(b, b.getInt64(2), gepByteOffset(b, i8Ty, obj, 40), asGcHdr, naGcHdr);    // 40: edges.len (2)
    stScoped(b, byPtr, gepByteOffset(b, i8Ty, obj, 48), asGcHdr, naGcHdr);            // 48: bytes.ptr
    stScoped(b, b.getInt64(16), gepByteOffset(b, i8Ty, obj, 56), asGcHdr, naGcHdr);   // 56: bytes.len (4*4)
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 64), asGcHdr, naGcHdr);    // 64: aux_u64 (tombstones=0)
    stScoped(b, b.getInt64(176), gepByteOffset(b, i8Ty, obj, 72), asGcHdr, naGcHdr);  // 72: approx_bytes
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 80), asGcHdr, naGcHdr);    // 80: block_bytes
    stScoped(b, nullPtr, gepByteOffset(b, i8Ty, obj, 88), asGcHdr, naGcHdr);          // 88: forward_ptr
    stScoped(b, b.getInt64(0), gepByteOffset(b, i8Ty, obj, 96), asGcHdr, naGcHdr);    // 96..103: aux_u32=0, aux_u32_2=0
    stScoped(b, b.getInt8(6), gepByteOffset(b, i8Ty, obj, 104), asGcHdr, naGcHdr);    // 104: kind (.set_obj=6)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 105), asGcHdr, naGcHdr);    // 105: generation (.young)
    stScoped(b, b.getInt8(0), gepByteOffset(b, i8Ty, obj, 106), asGcHdr, naGcHdr);    // 106: age
    stScoped(b, color, gepByteOffset(b, i8Ty, obj, 107), asGcHdr, naGcHdr);           // 107: color
    stScoped(b, b.getInt32(0), gepByteOffset(b, i8Ty, obj, 108), asGcHdr, naGcHdr);   // 108..111: rem=0, mode=.nursery

    auto *youngArr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 160), asGcCtrl, naGcCtrl);
    stScoped(b, obj, b.CreateInBoundsGEP(ptrTy, youngArr, yLen), asGcCtrl, naGcCtrl);
    stScoped(b, b.CreateAdd(yLen, b.getInt64(1)), yLenPtr, asGcCtrl, naGcCtrl);
    b.CreateRet(obj);

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineCallsToWrapperBounded(orig, w, 1600);
  }
  (void)emitInlineEmptyCollectionAlloc;

  // 17e0. __tsfg_rt_obj_{get,set}_{scalar,ref}_compact8 (R15 8B CompactObj8 fast intrinsics!)
  // Attach byte-offset TBAA (`tsfg_c8_mem:c8_off_<byteOff>` / `tsfg_c16_mem:c16_off_<byteOff>`,
  // constant=false, matching `aot-module-ctx.cpp` and `aot-expr-ops.cpp`) to constant-offset
  // payload accesses after RegionArena/Perceus so monomorphic classes gain disjoint-field TBAA
  // while Perceus reuse header/zeroing stores stay untagged (may alias all `tsfg_c{8,16}_mem`).
  llvm::MDNode *tbaaRootC8 = mdb.createTBAARoot("tsfg_c8_mem");
  llvm::MDNode *tbaaRootC16 = mdb.createTBAARoot("tsfg_c16_mem");
  llvm::DenseMap<uint64_t, llvm::MDNode *> tbaaOffTagCache;
  auto getCompactOffTbaaTag = [&](bool isC8, uint64_t byteOff) -> llvm::MDNode * {
    const uint64_t key = (byteOff << 1) | (isC8 ? 1ULL : 0ULL);
    auto it = tbaaOffTagCache.find(key);
    if (it != tbaaOffTagCache.end()) return it->second;
    std::string descId = (isC8 ? "c8_off_" : "c16_off_") + std::to_string(byteOff);
    llvm::MDNode *root = isC8 ? tbaaRootC8 : tbaaRootC16;
    llvm::MDNode *desc = mdb.createTBAAStructTypeNode(descId, {{root, 0}});
    llvm::MDNode *tag = mdb.createTBAAStructTagNode(desc, desc, 0, /*IsConstant=*/false);
    tbaaOffTagCache[key] = tag;
    return tag;
  };
  auto inlineCompactCallsWithOffsetTbaa = [&](llvm::Function *origDecl, llvm::Function *wrapper,
                                              bool isC8, unsigned argIdx, bool isSlotIdx,
                                              llvm::Instruction *payInst) {
    if (!origDecl || !wrapper || !payInst) return;
    if (llvm::verifyFunction(*wrapper, &llvm::errs())) {
      llvm::report_fatal_error("Invalid inline runtime fast-path wrapper IR");
    }
    const uint64_t hdrBytes = isC8 ? 8ULL : 16ULL;
    llvm::SmallVector<llvm::CallBase *, 32> sites;
    for (llvm::User *u : origDecl->users()) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
        if (cb->getCalledFunction() == origDecl && cb->getFunction() != wrapper) {
          sites.push_back(cb);
        }
      }
    }
    for (llvm::CallBase *cb : sites) {
      if (cb->hasFnAttr(llvm::Attribute::NoInline)) continue;
      llvm::MDNode *tag = nullptr;
      if (argIdx < cb->arg_size()) {
        if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(argIdx))) {
          const int64_t raw = ci->getSExtValue();
          if (raw >= 0) {
            const uint64_t byteOff = isSlotIdx ? (hdrBytes + 8ULL * static_cast<uint64_t>(raw))
                                               : static_cast<uint64_t>(raw);
            if (byteOff >= hdrBytes && (byteOff & 7ULL) == 0ULL) {
              tag = getCompactOffTbaaTag(isC8, byteOff);
            }
          }
        }
      }
      if (tag) payInst->setMetadata(llvm::LLVMContext::MD_tbaa, tag);
      else payInst->setMetadata(llvm::LLVMContext::MD_tbaa, nullptr);
      cb->setCalledFunction(wrapper);
      llvm::InlineFunctionInfo ifi;
      llvm::InlineFunction(*cb, ifi);
    }
    payInst->setMetadata(llvm::LLVMContext::MD_tbaa, nullptr);
    if (wrapper->use_empty()) wrapper->eraseFromParent();
  };
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_scalar_compact8");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_scalar_c8", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *zeroB = llvm::BasicBlock::Create(ctx, "zero", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateAdd(b.getInt64(8), b.CreateShl(b.CreateZExt(w->getArg(1), i64Ty), b.getInt64(3)));
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, zeroB, hotWeights);
    b.SetInsertPoint(okB);
    auto *payLd = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPayScalar, naPayScalar);
    b.CreateRet(payLd);
    b.SetInsertPoint(zeroB);
    b.CreateRet(b.getInt64(0));
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/true, /*argIdx=*/1, /*isSlotIdx=*/true, payLd);
    if (orig->use_empty()) orig->eraseFromParent();
  }
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_scalar_compact8");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_scalar_c8", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateAdd(b.getInt64(8), b.CreateShl(b.CreateZExt(w->getArg(1), i64Ty), b.getInt64(3)));
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, doneB, hotWeights);
    b.SetInsertPoint(okB);
    auto *paySt = stScoped(b, w->getArg(2), b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPayScalar, naPayScalar);
    b.CreateBr(doneB);
    b.SetInsertPoint(doneB);
    b.CreateRetVoid();
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/true, /*argIdx=*/1, /*isSlotIdx=*/true, paySt);
    if (orig->use_empty()) orig->eraseFromParent();
  }
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_ref_compact8");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_ref_c8", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, nullB, hotWeights);
    b.SetInsertPoint(okB);
    auto *payLd = ldScoped(b, ptrTy, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay);
    b.CreateRet(payLd);
    b.SetInsertPoint(nullB);
    b.CreateRet(llvm::ConstantPointerNull::get(ptrTy));
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/true, /*argIdx=*/1, /*isSlotIdx=*/false, payLd);
    if (orig->use_empty()) orig->eraseFromParent();
  }
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_ref_compact8");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto setRefSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_obj_set_ref", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false));
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_ref_c8", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *wbB = llvm::BasicBlock::Create(ctx, "wb", w);
    auto *noMarkB = llvm::BasicBlock::Create(ctx, "wb.nomark", w);
    auto *hdrChkB = llvm::BasicBlock::Create(ctx, "wb.hdr", w);
    auto *stB = llvm::BasicBlock::Create(ctx, "st", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *obj = w->getArg(1);
    llvm::Value *fieldIdx = w->getArg(2);
    llvm::Value *byteOff = b.CreateZExt(w->getArg(3), i64Ty);
    llvm::Value *child = w->getArg(4);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(obj, nullPtr)),
                   wbB, slowB, hotWeights);
    b.SetInsertPoint(wbB);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    b.CreateCondBr(b.CreateICmpEQ(marking, b.getInt8(0)), noMarkB, slowB, hotWeights);
    b.SetInsertPoint(noMarkB);
    b.CreateCondBr(b.CreateICmpEQ(child, nullPtr), stB, hdrChkB);
    b.SetInsertPoint(hdrChkB);
    auto *flags = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 2), asGcHdr, naGcHdr);
    auto *childChkB = llvm::BasicBlock::Create(ctx, "wb.cchk", w);
    b.CreateCondBr(b.CreateICmpNE(b.CreateAnd(flags, b.getInt8(0x09)), b.getInt8(0x01)),
                   stB, childChkB, hotWeights);
    b.SetInsertPoint(childChkB);
    emitChildIsOldBranch(b, w, child, stB, slowB, /*checkNull=*/false, "c8");
    b.SetInsertPoint(stB);
    auto *paySt = stScoped(b, child, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(setRefSlow, {eng, obj, fieldIdx, child});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/true, /*argIdx=*/3, /*isSlotIdx=*/false, paySt);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 17e. __tsfg_rt_obj_get_scalar_compact16(ptr obj, i32 slotIdx) -> i64
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_scalar_compact16");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_scalar_c16", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *zeroB = llvm::BasicBlock::Create(ctx, "zero", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateAdd(b.getInt64(16), b.CreateShl(b.CreateZExt(w->getArg(1), i64Ty), b.getInt64(3)));
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, zeroB, hotWeights);
    b.SetInsertPoint(okB);
    auto *payLd = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPayScalar, naPayScalar);
    b.CreateRet(payLd);
    b.SetInsertPoint(zeroB);
    b.CreateRet(b.getInt64(0));
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/false, /*argIdx=*/1, /*isSlotIdx=*/true, payLd);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 17f. __tsfg_rt_obj_set_scalar_compact16(ptr obj, i32 slotIdx, i64 val) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_scalar_compact16");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_scalar_c16", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateAdd(b.getInt64(16), b.CreateShl(b.CreateZExt(w->getArg(1), i64Ty), b.getInt64(3)));
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, doneB, hotWeights);
    b.SetInsertPoint(okB);
    auto *paySt = stScoped(b, w->getArg(2), b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPayScalar, naPayScalar);
    b.CreateBr(doneB);
    b.SetInsertPoint(doneB);
    b.CreateRetVoid();
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/false, /*argIdx=*/1, /*isSlotIdx=*/true, paySt);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 17g. __tsfg_rt_obj_get_ref_compact16(ptr obj, i32 edgeByteOff) -> ptr
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_get_ref_compact16");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_get_ref_c16", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *obj = w->getArg(0);
    llvm::Value *byteOff = b.CreateZExt(w->getArg(1), i64Ty);
    b.CreateCondBr(b.CreateICmpNE(obj, llvm::ConstantPointerNull::get(ptrTy)), okB, nullB, hotWeights);
    b.SetInsertPoint(okB);
    auto *payLd = ldScoped(b, ptrTy, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay);
    b.CreateRet(payLd);
    b.SetInsertPoint(nullB);
    b.CreateRet(llvm::ConstantPointerNull::get(ptrTy));
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/false, /*argIdx=*/1, /*isSlotIdx=*/false, payLd);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 17h. __tsfg_rt_obj_set_ref_compact16(ptr eng, ptr obj, i32 fieldIdx, i32 edgeByteOff, ptr child) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_obj_set_ref_compact16");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    auto setRefSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_obj_set_ref", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false));
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_obj_set_ref_c16", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *wbB = llvm::BasicBlock::Create(ctx, "wb", w);
    auto *stB = llvm::BasicBlock::Create(ctx, "st", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *obj = w->getArg(1);
    llvm::Value *fieldIdx = w->getArg(2);
    llvm::Value *byteOff = b.CreateZExt(w->getArg(3), i64Ty);
    llvm::Value *child = w->getArg(4);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(obj, nullPtr)),
                   wbB, slowB, hotWeights);
    b.SetInsertPoint(wbB);
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *noMarkB = llvm::BasicBlock::Create(ctx, "wb.nomark", w);
    auto *hdrChkB = llvm::BasicBlock::Create(ctx, "wb.hdr", w);
    b.CreateCondBr(b.CreateICmpEQ(marking, b.getInt8(0)), noMarkB, slowB, hotWeights);
    b.SetInsertPoint(noMarkB);
    b.CreateCondBr(b.CreateICmpEQ(child, nullPtr), stB, hdrChkB);
    b.SetInsertPoint(hdrChkB);
    auto *flags = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, obj, 14), asGcHdr, naGcHdr);
    auto *childChkB = llvm::BasicBlock::Create(ctx, "wb.cchk", w);
    b.CreateCondBr(b.CreateICmpNE(b.CreateAnd(flags, b.getInt8(0x09)), b.getInt8(0x01)),
                   stB, childChkB, hotWeights);
    b.SetInsertPoint(childChkB);
    emitChildIsOldBranch(b, w, child, stB, slowB, /*checkNull=*/false, "c16");
    b.SetInsertPoint(stB);
    auto *paySt = stScoped(b, child, b.CreateInBoundsGEP(i8Ty, obj, byteOff), asPay, naPay);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(setRefSlow, {eng, obj, fieldIdx, child});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineCompactCallsWithOffsetTbaa(orig, w, /*isC8=*/false, /*argIdx=*/3, /*isSlotIdx=*/false, paySt);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 18a0. Hoist invariant `__tsfg_rt_packed_arr_{get,set}` `(bytes.ptr, aux_u32)` headers out of
  // no-alloc/no-resize loops (e.g. `game-grid-astar` grid/heap, `game-ecs-boids` SoA).
  // Preserves exact OOB/append/resize semantics via cold `tsfg_rt_array_{get,set}` slow paths.
  {
    llvm::Function *pkGet = llvmMod.getFunction("__tsfg_rt_packed_arr_get");
    llvm::Function *pkSet = llvmMod.getFunction("__tsfg_rt_packed_arr_set");
    if ((pkGet && pkGet->isDeclaration() && !pkGet->use_empty() && pkGet->getReturnType() == pairTy) ||
        (pkSet && pkSet->isDeclaration() && !pkSet->use_empty() && pkSet->arg_size() == 6)) {
      if (!(pkGet && pkGet->isDeclaration() && pkGet->getReturnType() == pairTy)) pkGet = nullptr;
      if (!(pkSet && pkSet->isDeclaration() && pkSet->arg_size() == 6)) pkSet = nullptr;

      auto isSafeHoistLoopCall = [&](const llvm::CallBase *cb) -> bool {
        if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(cb)) {
          return !ii->mayWriteToMemory() || ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
                 ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end;
        }
        const llvm::Function *callee = cb->getCalledFunction();
        if (!callee) return false;
        if (callee == pkGet || callee == pkSet) return true;
        llvm::StringRef cn = callee->getName();
        return cn == "tsfg_rt_fuel_step" || cn == "__tsfg_rt_fuel_loop_begin" ||
               cn == "__tsfg_rt_fuel_loop_commit" || cn == "tsfg_rt_set_trap" ||
               cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_record_aot_frame" ||
               cn == "tsfg_rt_pop_shadow_frame" || cn == "__tsfg_noalias_view_ptr" ||
               cn == "tsfg_rt_global_get";
      };
      auto isSafeHoistPtrBase = [&](const llvm::Value *ptr, auto &self, unsigned depth) -> bool {
        if (!ptr || depth > 6) return false;
        const llvm::Value *b = ptr->stripInBoundsOffsets();
        if (llvm::isa<llvm::AllocaInst>(b)) return true;
        if (auto *cb = llvm::dyn_cast<llvm::CallBase>(b)) {
          if (auto *cal = cb->getCalledFunction(); cal && cal->getName() == "__tsfg_noalias_view_ptr") {
            return self(cb->getArgOperand(0), self, depth + 1);
          }
          return false;
        }
        if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(b)) {
          return self(sel->getTrueValue(), self, depth + 1) &&
                 self(sel->getFalseValue(), self, depth + 1);
        }
        if (auto *li = llvm::dyn_cast<llvm::LoadInst>(b)) {
          const llvm::Value *lp = li->getPointerOperand()->stripPointerCasts();
          if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(lp)) {
            llvm::APInt off(64, 0);
            if (gep->accumulateConstantOffset(llvmMod.getDataLayout(), off) && off.getSExtValue() == 48) {
              return true;
            }
          }
          if (auto *l2 = llvm::dyn_cast<llvm::LoadInst>(lp)) {
            if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(l2->getPointerOperand()->stripPointerCasts())) {
              llvm::APInt off(64, 0);
              if (gep->accumulateConstantOffset(llvmMod.getDataLayout(), off)) {
                int64_t o = off.getSExtValue();
                if (o == 0 || o == 8 || o == 16 || o == 32) {
                  const llvm::Value *engCand = gep->getPointerOperand()->stripPointerCasts();
                  if (auto *arg = llvm::dyn_cast<llvm::Argument>(engCand); arg && arg->getArgNo() == 0) {
                    return true;
                  }
                }
              }
            }
          }
          if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(lp)) {
            bool anyStore = false;
            for (const llvm::User *u : ai->users()) {
              if (auto *si = llvm::dyn_cast<llvm::StoreInst>(u)) {
                if (si->getPointerOperand()->stripPointerCasts() != ai) return false;
                anyStore = true;
                if (!self(si->getValueOperand(), self, depth + 1)) return false;
              } else if (!llvm::isa<llvm::LoadInst>(u) && !llvm::isa<llvm::BitCastInst>(u)) {
                return false;
              }
            }
            return anyStore;
          }
        }
        return false;
      };
      auto isSafeHoistLoopStore = [&](const llvm::StoreInst *si) -> bool {
        if (auto *as = si->getMetadata(llvm::LLVMContext::MD_alias_scope); as && as->getNumOperands() >= 1) {
          bool allSafe = true;
          for (const llvm::MDOperand &op : as->operands()) {
            auto *sc = llvm::dyn_cast<llvm::MDNode>(op.get());
            if (!sc || sc->getNumOperands() < 3) { allSafe = false; break; }
            auto *ns = llvm::dyn_cast<llvm::MDString>(sc->getOperand(2));
            if (!ns) { allSafe = false; break; }
            llvm::StringRef sn = ns->getString();
            if (sn == "gc_hdr" || sn == "gc_ctrl" || sn == "gc_mark_ro") return false;
            if (!(sn == "payload" || sn == "pay_scalar" || sn == "fuel" ||
                  sn == "trap_exc" || sn == "byte_cur_off" || sn == "scratch_meta" ||
                  sn.starts_with("view_slot_"))) {
              allSafe = false;
              break;
            }
          }
          if (allSafe) return true;
        }
        return isSafeHoistPtrBase(si->getPointerOperand(), isSafeHoistPtrBase, 0);
      };
      const llvm::DataLayout &dl = llvmMod.getDataLayout();
      auto resolveAllocaOffset = [&](const llvm::Value *p) -> std::pair<const llvm::AllocaInst *, int64_t> {
        const llvm::Value *cur = p->stripPointerCasts();
        int64_t totalOff = 0;
        for (unsigned d = 0; d < 8; ++d) {
          if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(cur)) {
            return {ai, totalOff};
          }
          if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(cur)) {
            llvm::APInt off(64, 0);
            if (!gep->accumulateConstantOffset(dl, off)) return {nullptr, 0};
            totalOff += off.getSExtValue();
            cur = gep->getPointerOperand()->stripPointerCasts();
            continue;
          }
          return {nullptr, 0};
        }
        return {nullptr, 0};
      };
      auto isSameBase = [&](const llvm::Value *p, const llvm::AllocaInst *target) -> bool {
        llvm::SmallDenseSet<const llvm::Value *, 16> vis;
        llvm::SmallVector<const llvm::Value *, 16> wl = {p};
        vis.insert(p);
        while (!wl.empty()) {
          if (vis.size() > 64) return true;
          const llvm::Value *cur = wl.pop_back_val();
          if (cur == target) return true;
          if (auto *gep = llvm::dyn_cast<llvm::GEPOperator>(cur)) {
            const llvm::Value *base = gep->getPointerOperand();
            if (vis.insert(base).second) wl.push_back(base);
          } else if (auto *bc = llvm::dyn_cast<llvm::BitCastOperator>(cur)) {
            const llvm::Value *src = bc->getOperand(0);
            if (vis.insert(src).second) wl.push_back(src);
          } else if (auto *asc = llvm::dyn_cast<llvm::AddrSpaceCastOperator>(cur)) {
            const llvm::Value *src = asc->getOperand(0);
            if (vis.insert(src).second) wl.push_back(src);
          } else if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
            if (vis.insert(sel->getTrueValue()).second) wl.push_back(sel->getTrueValue());
            if (vis.insert(sel->getFalseValue()).second) wl.push_back(sel->getFalseValue());
          } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
            for (const llvm::Value *inc : pn->incoming_values()) {
              if (vis.insert(inc).second) wl.push_back(inc);
            }
          }
        }
        return false;
      };
      struct UnwrappedArr {
        llvm::Value *key = nullptr;
        const llvm::AllocaInst *baseAlloca = nullptr;
        int64_t byteOff = 0;
        llvm::Align loadAlign{4};
        bool isAlloca = false;
        bool isIntToPtr = false;
      };
      auto unwrapLoopInvariantArr = [&](llvm::Value *v, llvm::Loop *L) -> UnwrappedArr {
        bool sawInt = false;
        llvm::Value *cur = v;
        while (true) {
          if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(cur)) {
            sawInt = true;
            cur = itp->getOperand(0);
          } else if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(cur)) {
            cur = bc->getOperand(0);
          } else if (auto *asc = llvm::dyn_cast<llvm::AddrSpaceCastInst>(cur)) {
            cur = asc->getOperand(0);
          } else {
            break;
          }
        }
        if (L->isLoopInvariant(cur)) {
          return {cur, nullptr, 0, llvm::Align(1), false, cur->getType()->isIntegerTy(64) || (sawInt && cur->getType()->isIntegerTy())};
        }
        if (auto *li = llvm::dyn_cast<llvm::LoadInst>(cur)) {
          auto [ai, off] = resolveAllocaOffset(li->getPointerOperand());
          if (ai) {
            const int64_t lBytes = static_cast<int64_t>(dl.getTypeStoreSize(li->getType()));
            for (llvm::BasicBlock *bb : L->blocks()) {
              for (llvm::Instruction &inst : *bb) {
                if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&inst)) {
                  const llvm::Value *sp = si->getPointerOperand();
                  auto [sai, soff] = resolveAllocaOffset(sp);
                  if (sai == ai) {
                    const int64_t sBytes = static_cast<int64_t>(dl.getTypeStoreSize(si->getValueOperand()->getType()));
                    if (soff < off + lBytes && off < soff + sBytes) return {};
                  } else if (isSameBase(sp, ai)) {
                    return {};
                  }
                }
              }
            }
            return {const_cast<llvm::AllocaInst *>(ai), ai, off, li->getAlign(), true, li->getType()->isIntegerTy(64)};
          }
        }
        return {};
      };

      struct HoistPkGroup {
        llvm::Value *key = nullptr;
        const llvm::AllocaInst *baseAlloca = nullptr;
        int64_t byteOff = 0;
        llvm::Align loadAlign{4};
        bool isAlloca = false;
        bool isIntToPtr = false;
        llvm::Value *eng = nullptr;
        uint32_t expectedKind = 0; // 6=i32, 7=u32, 8=f32, 11=f64
        bool conflict = false;
        bool hasWrites = false;
        llvm::SmallVector<llvm::CallBase *, 16> gets;
        llvm::SmallVector<llvm::CallBase *, 16> sets;
        llvm::Value *preArr = nullptr;
        llvm::Value *initPtr = nullptr;
        llvm::Value *initLen = nullptr;
        llvm::AllocaInst *ptrSlot = nullptr;
        llvm::AllocaInst *lenSlot = nullptr;
      };

      llvm::Function *arrGetSlow = nullptr;
      llvm::Function *arrSetSlow = nullptr;

      for (llvm::Function &f : llvmMod) {
        if (f.isDeclaration() || f.empty() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
        bool touchesPk = false;
        for (llvm::BasicBlock &bb : f) {
          for (llvm::Instruction &inst : bb) {
            if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
              const llvm::Function *cal = cb->getCalledFunction();
              if (cal && (cal == pkGet || cal == pkSet)) { touchesPk = true; break; }
            }
          }
          if (touchesPk) break;
        }
        if (!touchesPk) continue;

        llvm::DominatorTree DT(f);
        llvm::LoopInfo LI(DT);
        llvm::SmallVector<llvm::Loop *, 8> work(LI.begin(), LI.end());
        while (!work.empty()) {
          llvm::Loop *L = work.pop_back_val();
          bool loopSafe = true;
          llvm::SmallVector<llvm::CallBase *, 32> arrGets;
          llvm::SmallVector<llvm::CallBase *, 32> arrSets;
          for (llvm::BasicBlock *bb : L->blocks()) {
            for (llvm::Instruction &inst : *bb) {
              if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
                if (!isSafeHoistLoopCall(cb)) { loopSafe = false; break; }
                if (cb->getCalledFunction() == pkGet) arrGets.push_back(cb);
                else if (cb->getCalledFunction() == pkSet) arrSets.push_back(cb);
              } else if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&inst)) {
                if (!isSafeHoistLoopStore(si)) { loopSafe = false; break; }
              }
            }
            if (!loopSafe) break;
          }
          if (!loopSafe) {
            for (llvm::Loop *sub : *L) work.push_back(sub);
            continue;
          }
          if (arrGets.empty() && arrSets.empty()) continue;

          llvm::DenseMap<std::tuple<llvm::Value *, int64_t, uint8_t>, size_t> groupIdx;
          llvm::SmallVector<HoistPkGroup, 8> groups;
          auto addToGroup = [&](llvm::CallBase *cb, bool isSet) {
            llvm::Value *eng = cb->getArgOperand(0);
            if (!L->isLoopInvariant(eng)) return;
            auto *kci = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(3));
            if (!kci) return;
            uint32_t ck = static_cast<uint32_t>(kci->getZExtValue());
            if (ck != 6u && ck != 7u && ck != 8u && ck != 11u) return;
            llvm::Value *arrV = cb->getArgOperand(1);
            UnwrappedArr ua = unwrapLoopInvariantArr(arrV, L);
            if (!ua.key) return;
            auto gKey = std::make_tuple(ua.key, ua.byteOff, static_cast<uint8_t>(ua.isAlloca ? 1 : 0));
            auto [it, inserted] = groupIdx.try_emplace(gKey, groups.size());
            if (inserted) {
              HoistPkGroup g;
              g.key = ua.key;
              g.baseAlloca = ua.baseAlloca;
              g.byteOff = ua.byteOff;
              g.loadAlign = ua.loadAlign;
              g.isAlloca = ua.isAlloca;
              g.isIntToPtr = ua.isIntToPtr;
              g.eng = eng;
              g.expectedKind = ck;
              groups.push_back(std::move(g));
            }
            auto &g = groups[it->second];
            if (g.eng != eng || g.expectedKind != ck || g.isAlloca != ua.isAlloca || g.isIntToPtr != ua.isIntToPtr) {
              g.conflict = true;
              return;
            }
            if (isSet) { g.hasWrites = true; g.sets.push_back(cb); }
            else { g.gets.push_back(cb); }
          };
          for (auto *cb : arrGets) addToGroup(cb, false);
          for (auto *cb : arrSets) addToGroup(cb, true);

          llvm::SmallVector<HoistPkGroup *, 8> active;
          for (auto &g : groups) {
            if (!g.conflict && (!g.gets.empty() || !g.sets.empty())) active.push_back(&g);
          }
          if (active.empty()) continue;

          size_t totalGrowableSets = 0;
          for (llvm::CallBase *cb : arrSets) {
            if (!cb->hasFnAttr("tsfg-no-gc")) ++totalGrowableSets;
          }
          if (totalGrowableSets > 0) {
            // Unrooted SSA array pointers are not updated by Moving GC during append-by-1 resize;
            // only hoist framemem-backed (ShadowFrame-rooted) arrays when a growable write is present.
            llvm::SmallVector<HoistPkGroup *, 8> rooted;
            for (HoistPkGroup *gp : active) {
              if (gp->isAlloca) rooted.push_back(gp);
            }
            active.swap(rooted);
          }
          size_t activeGrowableSets = 0;
          bool anyWrite = false;
          size_t totalSets = 0;
          for (HoistPkGroup *gp : active) {
            if (gp->hasWrites) anyWrite = true;
            totalSets += gp->sets.size();
            for (llvm::CallBase *cb : gp->sets) {
              if (!cb->hasFnAttr("tsfg-no-gc")) ++activeGrowableSets;
            }
          }
          if (activeGrowableSets != totalGrowableSets || active.empty()) {
            for (llvm::Loop *sub : *L) work.push_back(sub);
            continue;
          }

          llvm::BasicBlock *pre = L->getLoopPreheader();
          if (!pre) {
            llvm::BasicBlock *hdr = L->getHeader();
            bool canSplit = !hdr->isEHPad();
            llvm::SmallVector<llvm::BasicBlock *, 4> outsidePreds;
            for (llvm::BasicBlock *pred : llvm::predecessors(hdr)) {
              if (!L->contains(pred)) {
                if (llvm::isa<llvm::IndirectBrInst>(pred->getTerminator())) canSplit = false;
                outsidePreds.push_back(pred);
              }
            }
            if (canSplit && !outsidePreds.empty()) {
              pre = llvm::SplitBlockPredecessors(hdr, outsidePreds, ".pk.ph", &DT, &LI);
            }
            if (!pre) {
              for (llvm::Loop *sub : *L) work.push_back(sub);
              continue;
            }
          }

          auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
          llvm::IRBuilder<> eb(&f.getEntryBlock(), f.getEntryBlock().getFirstInsertionPt());
          auto *preTerm = pre->getTerminator();

          auto loadGroupArr = [&](llvm::IRBuilder<> &b, HoistPkGroup *gp) -> llvm::Value * {
            if (gp->isAlloca) {
              llvm::Value *slotPtr = gp->byteOff == 0
                                         ? static_cast<llvm::Value *>(const_cast<llvm::AllocaInst *>(gp->baseAlloca))
                                         : gepByteOffset(b, i8Ty, const_cast<llvm::AllocaInst *>(gp->baseAlloca), gp->byteOff);
              llvm::Type *ldTy = gp->isIntToPtr ? static_cast<llvm::Type *>(i64Ty) : static_cast<llvm::Type *>(ptrTy);
              auto *ld = b.CreateAlignedLoad(ldTy, slotPtr, gp->loadAlign);
              return gp->isIntToPtr ? b.CreateIntToPtr(ld, ptrTy) : static_cast<llvm::Value *>(ld);
            }
            return gp->isIntToPtr ? b.CreateIntToPtr(gp->key, ptrTy) : gp->key;
          };

          // Pass 1: hoist preheader header checks & allocate slots (all active groups use slots
          // whenever anyWrite is true so post-GC/post-resize refresh handles Moving GC evacuation
          // and aliasing without dangling pointers).
          for (HoistPkGroup *gp : active) {
            llvm::IRBuilder<> pb(preTerm);
            gp->preArr = loadGroupArr(pb, gp);
          }

          for (HoistPkGroup *gp : active) {
            const uint32_t ek = gp->expectedKind;
            const uint64_t elemBytes = (ek == 11u) ? 8ULL : 4ULL;

            llvm::IRBuilder<> pb(preTerm);
            llvm::Value *preArr = gp->preArr;
            llvm::Value *ok0 = pb.CreateAnd(
                pb.CreateICmpEQ(ldScoped(pb, i32Ty, loadFastHdrPtr(pb, gp->eng, 16), asTrap, naTrap), pb.getInt32(0)),
                pb.CreateICmpNE(preArr, nullPtr));
            llvm::BasicBlock *curBB = pb.GetInsertBlock();
            llvm::BasicBlock *contBB = curBB->splitBasicBlock(pb.GetInsertPoint(), "ph.pk.cont");
            curBB->getTerminator()->eraseFromParent();
            auto *chkBB = llvm::BasicBlock::Create(ctx, "ph.pk.chk", &f, contBB);
            auto *okBB = llvm::BasicBlock::Create(ctx, "ph.pk.ok", &f, contBB);
            pb.SetInsertPoint(curBB);
            pb.CreateCondBr(ok0, chkBB, contBB, hotWeights);
            pb.SetInsertPoint(chkBB);
            auto *k = ldScoped(pb, i8Ty, gepByteOffset(pb, i8Ty, preArr, 104), asGcHdr, naGcHdr);
            auto *ax = ldScoped(pb, i64Ty, gepByteOffset(pb, i8Ty, preArr, 64), asGcHdr, naGcHdr);
            auto *al = ldScoped(pb, i32Ty, gepByteOffset(pb, i8Ty, preArr, 96), asGcHdr, naGcHdr);
            auto *bl = ldScoped(pb, i64Ty, gepByteOffset(pb, i8Ty, preArr, 56), asGcHdr, naGcHdr);
            auto *reqB = pb.CreateMul(pb.CreateZExt(al, i64Ty), pb.getInt64(elemBytes));
            auto *ok = pb.CreateAnd(
                pb.CreateAnd(pb.CreateICmpEQ(k, pb.getInt8(2)), pb.CreateICmpEQ(ax, pb.getInt64(ek))),
                pb.CreateICmpULE(reqB, bl));
            pb.CreateCondBr(ok, okBB, contBB, hotWeights);
            pb.SetInsertPoint(okBB);
            auto *bp = ldScoped(pb, ptrTy, gepByteOffset(pb, i8Ty, preArr, 48), asGcHdr, naGcHdr);
            pb.CreateBr(contBB);
            pb.SetInsertPoint(contBB, contBB->getFirstInsertionPt());
            auto *initPtr = pb.CreatePHI(ptrTy, 3, "ph.pk.ptr");
            initPtr->addIncoming(nullPtr, curBB);
            initPtr->addIncoming(nullPtr, chkBB);
            initPtr->addIncoming(bp, okBB);
            auto *initLen = pb.CreatePHI(i32Ty, 3, "ph.pk.len");
            initLen->addIncoming(pb.getInt32(0), curBB);
            initLen->addIncoming(pb.getInt32(0), chkBB);
            initLen->addIncoming(al, okBB);
            gp->initPtr = initPtr;
            gp->initLen = initLen;
            preTerm = contBB->getTerminator();
            pre = contBB;

            if (anyWrite) {
              gp->ptrSlot = eb.CreateAlloca(ptrTy, nullptr, "ph.ptr.slot");
              gp->lenSlot = eb.CreateAlloca(i32Ty, nullptr, "ph.len.slot");
              llvm::IRBuilder<> sb(preTerm);
              sb.CreateStore(initPtr, gp->ptrSlot);
              sb.CreateStore(initLen, gp->lenSlot);
            }
          }

          // Shared cold helper returning {bytes.ptr, aux_u32} (0 len on invalid) so ptrSlot/lenSlot never escape.
          llvm::Function *refreshHelperFn = nullptr;
          llvm::StructType *ptrLenTy = llvm::StructType::get(ctx, {ptrTy, i32Ty});
          if (totalSets >= 1) {
            llvm::StringRef refName = "__tsfg_pk_refresh_val";
            if (auto *existing = llvmMod.getFunction(refName)) {
              refreshHelperFn = existing;
            } else {
              auto *ft = llvm::FunctionType::get(ptrLenTy, {ptrTy, i64Ty, i64Ty}, false);
              refreshHelperFn = llvm::Function::Create(ft, llvm::GlobalValue::InternalLinkage, refName, &llvmMod);
              stampFastInlineHelperAttrs(refreshHelperFn, targetCpu, defaultFeatures);
              refreshHelperFn->removeFnAttr(llvm::Attribute::AlwaysInline);
              refreshHelperFn->addFnAttr(llvm::Attribute::NoInline);
              refreshHelperFn->addFnAttr(llvm::Attribute::Cold);
              refreshHelperFn->addFnAttr(llvm::Attribute::NoUnwind);
              auto *re = llvm::BasicBlock::Create(ctx, "entry", refreshHelperFn);
              auto *rchk = llvm::BasicBlock::Create(ctx, "rchk", refreshHelperFn);
              auto *rok = llvm::BasicBlock::Create(ctx, "rok", refreshHelperFn);
              auto *rbad = llvm::BasicBlock::Create(ctx, "rbad", refreshHelperFn);
              llvm::Value *rArr = refreshHelperFn->getArg(0);
              llvm::Value *rEk = refreshHelperFn->getArg(1);
              llvm::Value *rElemB = refreshHelperFn->getArg(2);
              llvm::IRBuilder<> rb(re);
              rb.CreateCondBr(rb.CreateICmpNE(rArr, nullPtr), rchk, rbad);
              rb.SetInsertPoint(rchk);
              auto *rk = ldScoped(rb, i8Ty, gepByteOffset(rb, i8Ty, rArr, 104), asGcHdr, naGcHdr);
              auto *rax = ldScoped(rb, i64Ty, gepByteOffset(rb, i8Ty, rArr, 64), asGcHdr, naGcHdr);
              auto *ral = ldScoped(rb, i32Ty, gepByteOffset(rb, i8Ty, rArr, 96), asGcHdr, naGcHdr);
              auto *rbl = ldScoped(rb, i64Ty, gepByteOffset(rb, i8Ty, rArr, 56), asGcHdr, naGcHdr);
              auto *rreqB = rb.CreateMul(rb.CreateZExt(ral, i64Ty), rElemB);
              auto *ok = rb.CreateAnd(
                  rb.CreateAnd(rb.CreateICmpEQ(rk, rb.getInt8(2)), rb.CreateICmpEQ(rax, rEk)),
                  rb.CreateICmpULE(rreqB, rbl));
              rb.CreateCondBr(ok, rok, rbad);
              rb.SetInsertPoint(rok);
              llvm::Value *bp = ldScoped(rb, ptrTy, gepByteOffset(rb, i8Ty, rArr, 48), asGcHdr, naGcHdr);
              llvm::Value *res = llvm::UndefValue::get(ptrLenTy);
              res = rb.CreateInsertValue(res, bp, 0);
              res = rb.CreateInsertValue(res, ral, 1);
              rb.CreateRet(res);
              rb.SetInsertPoint(rbad);
              llvm::Value *zres = llvm::UndefValue::get(ptrLenTy);
              zres = rb.CreateInsertValue(zres, nullPtr, 0);
              zres = rb.CreateInsertValue(zres, rb.getInt32(0), 1);
              rb.CreateRet(zres);
            }
          }

          // Match an immediate trap check at the top of contBB so fastBB jumps straight to noTrapBB.
          auto matchLeadingTrapCheck = [&](llvm::BasicBlock *contBB, llvm::CallBase *cb,
                                           llvm::BasicBlock *&noTrapBB, llvm::BasicBlock *&trapBB,
                                           llvm::GetElementPtrInst *&gep16Out,
                                           llvm::LoadInst *&ptrLdOut) -> bool {
            gep16Out = nullptr;
            ptrLdOut = nullptr;
            auto it = contBB->begin();
            while (it != contBB->end() && llvm::isa<llvm::PHINode>(&*it)) ++it;
            if (it != contBB->end() && &*it == cb) ++it;
            llvm::GetElementPtrInst *gep16 = nullptr;
            llvm::LoadInst *ptrLd = nullptr;
            if (it != contBB->end()) {
              if (auto *g = llvm::dyn_cast<llvm::GetElementPtrInst>(&*it)) {
                llvm::APInt off(64, 0);
                if (g->accumulateConstantOffset(dl, off) && off.getSExtValue() == 16 &&
                    g->getPointerOperand() == cb->getArgOperand(0)) {
                  gep16 = g;
                  ++it;
                }
              }
            }
            if (gep16 && it != contBB->end()) {
              if (auto *pl = llvm::dyn_cast<llvm::LoadInst>(&*it);
                  pl && pl->getType()->isPointerTy() && pl->getPointerOperand() == gep16) {
                ptrLd = pl;
                ++it;
              }
            }
            if (it == contBB->end()) return false;
            auto *li = llvm::dyn_cast<llvm::LoadInst>(&*it);
            if (!li || !li->getType()->isIntegerTy(32)) return false;
            if (gep16 && ptrLd && li->getPointerOperand() != ptrLd) return false;
            bool isTrapLoad = false;
            if (auto *as = li->getMetadata(llvm::LLVMContext::MD_alias_scope)) {
              for (const llvm::MDOperand &op : as->operands()) {
                if (auto *sc = llvm::dyn_cast<llvm::MDNode>(op.get()); sc && sc->getNumOperands() >= 3) {
                  if (auto *ns = llvm::dyn_cast<llvm::MDString>(sc->getOperand(2)); ns && ns->getString() == "trap_exc") {
                    isTrapLoad = true;
                  }
                }
              }
            }
            if (!isTrapLoad) return false;
            if (!li->hasOneUse()) return false;
            gep16Out = gep16;
            ptrLdOut = ptrLd;
            ++it;
            if (it == contBB->end()) return false;
            auto *ic = llvm::dyn_cast<llvm::ICmpInst>(&*it);
            if (!ic || !ic->isEquality() || !ic->hasOneUse()) return false;
            llvm::Value *op0 = ic->getOperand(0), *op1 = ic->getOperand(1);
            auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(op1);
            if (op0 != li || !c0 || !c0->isZero()) return false;
            ++it;
            if (it == contBB->end()) return false;
            auto *br = llvm::dyn_cast<llvm::BranchInst>(&*it);
            if (!br || !br->isConditional() || br->getCondition() != ic) return false;
            if (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ) {
              noTrapBB = br->getSuccessor(0);
              trapBB = br->getSuccessor(1);
            } else {
              noTrapBB = br->getSuccessor(1);
              trapBB = br->getSuccessor(0);
            }
            if (!noTrapBB || !trapBB || noTrapBB == contBB || trapBB == contBB || noTrapBB == trapBB) return false;
            return noTrapBB->getUniquePredecessor() == contBB &&
                   (noTrapBB->empty() || !llvm::isa<llvm::PHINode>(&noTrapBB->front()));
          };
          auto trapPathCannotReachUsers = [&](llvm::BasicBlock *trapBB, llvm::BasicBlock *contBB,
                                              llvm::CallBase *cb) -> bool {
            if (cb->use_empty()) return true;
            llvm::SmallDenseSet<llvm::BasicBlock *, 16> trapReach;
            llvm::SmallVector<llvm::BasicBlock *, 16> wl = {trapBB};
            trapReach.insert(trapBB);
            while (!wl.empty()) {
              llvm::BasicBlock *cur = wl.pop_back_val();
              if (trapReach.size() > 16) return false;
              for (llvm::BasicBlock *succ : llvm::successors(cur)) {
                if (succ == contBB) return false;
                if (trapReach.insert(succ).second) wl.push_back(succ);
              }
            }
            for (const llvm::User *u : cb->users()) {
              auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
              if (!ui || ui->getParent() == contBB || trapReach.contains(ui->getParent())) return false;
              if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ui)) {
                for (unsigned i = 0; i < pn->getNumIncomingValues(); ++i) {
                  if (pn->getIncomingValue(i) == cb) {
                    llvm::BasicBlock *ib = pn->getIncomingBlock(i);
                    if (ib == contBB || trapReach.contains(ib)) return false;
                  }
                }
              }
            }
            return true;
          };

          // Pass 2: rewrite gets & sets.
          for (HoistPkGroup *gp : active) {
            const uint32_t ek = gp->expectedKind;
            llvm::Type *elemTy = (ek == 11u) ? i64Ty : i32Ty;
            const uint16_t retTag = (ek == 6u) ? 3u : (ek == 7u) ? 11u : (ek == 8u) ? 13u : 4u;

            if (!gp->gets.empty() && !arrGetSlow) {
              arrGetSlow = getSlowSretCallee("tsfg_rt_array_get", {ptrTy, ptrTy, i32Ty});
            }
            if (!gp->sets.empty() && !arrSetSlow) {
              arrSetSlow = getSlowValPtrCallee("tsfg_rt_array_set", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty}, 3);
            }

            for (llvm::CallBase *cb : gp->gets) {
              llvm::BasicBlock *bb = cb->getParent();
              llvm::BasicBlock *gContBB = bb->splitBasicBlock(cb->getIterator(), "ha.g.cont");
              bb->getTerminator()->eraseFromParent();
              auto *fastBB = llvm::BasicBlock::Create(ctx, "ha.g.fast", &f, gContBB);
              auto *slowBB = llvm::BasicBlock::Create(ctx, "ha.g.slow", &f, gContBB);
              llvm::Value *engV = cb->getArgOperand(0);
              llvm::Value *arrV = cb->getArgOperand(1);
              llvm::Value *idx32 = cb->getArgOperand(2);

              llvm::IRBuilder<> gb(bb);
              llvm::Value *curLen = anyWrite ? static_cast<llvm::Value *>(gb.CreateLoad(i32Ty, gp->lenSlot)) : gp->initLen;
              gb.CreateCondBr(gb.CreateICmpULT(idx32, curLen), fastBB, slowBB, hotWeights);

              gb.SetInsertPoint(fastBB);
              llvm::Value *curPtr = anyWrite ? static_cast<llvm::Value *>(gb.CreateLoad(ptrTy, gp->ptrSlot)) : gp->initPtr;
              auto *raw = ldScoped(gb, elemTy, gb.CreateInBoundsGEP(elemTy, curPtr, gb.CreateZExt(idx32, i64Ty)), asPay, naPay);
              auto *fastHi = (elemTy == i64Ty) ? raw : gb.CreateZExt(raw, i64Ty);
              auto *fastPair = makePair(gb, pairTy, gb.getInt64(retTag), fastHi);

              gb.SetInsertPoint(slowBB);
              llvm::Value *slowArr = (anyWrite && gp->isAlloca) ? loadGroupArr(gb, gp) : arrV;
              auto *sc = gb.CreateCall(arrGetSlow, {engV, slowArr, idx32});
              sc->addFnAttr(llvm::Attribute::NoInline);
              sc->addFnAttr(llvm::Attribute::Cold);
              gb.CreateBr(gContBB);

              llvm::BasicBlock *noTrapBB = nullptr;
              llvm::BasicBlock *trapBB = nullptr;
              llvm::GetElementPtrInst *gep16 = nullptr;
              llvm::LoadInst *ptrLd = nullptr;
              bool canBypass = matchLeadingTrapCheck(gContBB, cb, noTrapBB, trapBB, gep16, ptrLd) &&
                               trapPathCannotReachUsers(trapBB, gContBB, cb);
              if (canBypass) {
                for (const llvm::User *u : cb->users()) {
                  auto *ui = llvm::cast<llvm::Instruction>(u);
                  if (llvm::isa<llvm::PHINode>(ui) && ui->getParent() == noTrapBB) {
                    canBypass = false;
                    break;
                  }
                }
              }

              if (canBypass) {
                if (gep16 && gep16->getParent() == gContBB) {
                  gep16->moveBefore(bb->getTerminator()->getIterator());
                }
                if (ptrLd && ptrLd->getParent() == gContBB) {
                  ptrLd->moveBefore(bb->getTerminator()->getIterator());
                }
                gb.SetInsertPoint(fastBB);
                gb.CreateBr(noTrapBB);
                llvm::IRBuilder<> npb(noTrapBB, noTrapBB->begin());
                auto *okPhi = npb.CreatePHI(pairTy, 2, "ha.g.okres");
                okPhi->addIncoming(fastPair, fastBB);
                okPhi->addIncoming(sc, gContBB);
                cb->replaceAllUsesWith(okPhi);
                cb->eraseFromParent();
              } else {
                gb.SetInsertPoint(fastBB);
                gb.CreateBr(gContBB);
                gb.SetInsertPoint(gContBB, gContBB->getFirstInsertionPt());
                auto *resPhi = gb.CreatePHI(pairTy, 2, "ha.g.res");
                resPhi->addIncoming(fastPair, fastBB);
                resPhi->addIncoming(sc, slowBB);
                cb->replaceAllUsesWith(resPhi);
                cb->eraseFromParent();
              }
            }

            for (llvm::CallBase *cb : gp->sets) {
              llvm::BasicBlock *bb = cb->getParent();
              llvm::BasicBlock *sContBB = bb->splitBasicBlock(cb->getIterator(), "ha.s.cont");
              bb->getTerminator()->eraseFromParent();
              auto *fastBB = llvm::BasicBlock::Create(ctx, "ha.s.fast", &f, sContBB);
              auto *slowBB = llvm::BasicBlock::Create(ctx, "ha.s.slow", &f, sContBB);
              llvm::Value *engV = cb->getArgOperand(0);
              llvm::Value *arrV = cb->getArgOperand(1);
              llvm::Value *idx32 = cb->getArgOperand(2);
              llvm::Value *lo = cb->getArgOperand(4);
              llvm::Value *hi = cb->getArgOperand(5);

              llvm::IRBuilder<> sb(bb);
              llvm::Value *curLen = sb.CreateLoad(i32Ty, gp->lenSlot);
              llvm::Value *vtag = sb.CreateTrunc(lo, i16Ty);
              llvm::Value *tagOk = (ek == 6u || ek == 7u)
                                       ? sb.CreateOr(sb.CreateICmpEQ(vtag, sb.getInt16(3)),
                                                     sb.CreateICmpEQ(vtag, sb.getInt16(11)))
                                       : sb.CreateICmpEQ(vtag, sb.getInt16(retTag));
              sb.CreateCondBr(sb.CreateAnd(tagOk, sb.CreateICmpULT(idx32, curLen)), fastBB, slowBB, hotWeights);

              llvm::BasicBlock *noTrapBB = nullptr;
              llvm::BasicBlock *trapBB = nullptr;
              llvm::GetElementPtrInst *gep16 = nullptr;
              llvm::LoadInst *ptrLd = nullptr;
              bool canBypass = matchLeadingTrapCheck(sContBB, cb, noTrapBB, trapBB, gep16, ptrLd);
              if (canBypass) {
                if (gep16 && gep16->getParent() == sContBB) {
                  gep16->moveBefore(bb->getTerminator()->getIterator());
                }
                if (ptrLd && ptrLd->getParent() == sContBB) {
                  ptrLd->moveBefore(bb->getTerminator()->getIterator());
                }
              }

              sb.SetInsertPoint(fastBB);
              llvm::Value *curPtr = sb.CreateLoad(ptrTy, gp->ptrSlot);
              llvm::Value *storeVal = nullptr;
              if (ek == 8u) {
                auto *bits32 = sb.CreateTrunc(hi, i32Ty);
                auto *fv = sb.CreateBitCast(bits32, f32Ty);
                storeVal = sb.CreateSelect(sb.CreateFCmpUNO(fv, fv), sb.getInt32(0x7fc00000u), bits32);
              } else if (ek == 11u) {
                auto *dv = sb.CreateBitCast(hi, f64Ty);
                storeVal = sb.CreateSelect(sb.CreateFCmpUNO(dv, dv), sb.getInt64(0x7ff8000000000000ULL), hi);
              } else {
                storeVal = sb.CreateTrunc(hi, i32Ty);
              }
              stScoped(sb, storeVal, sb.CreateInBoundsGEP(elemTy, curPtr, sb.CreateZExt(idx32, i64Ty)), asPay, naPay);
              sb.CreateBr(canBypass ? noTrapBB : sContBB);

              sb.SetInsertPoint(slowBB);
              llvm::Value *slowArr = gp->isAlloca ? loadGroupArr(sb, gp) : arrV;
              auto *sc = sb.CreateCall(arrSetSlow, {engV, slowArr, idx32, lo, hi});
              sc->addFnAttr(llvm::Attribute::NoInline);
              sc->addFnAttr(llvm::Attribute::Cold);
              // Invalidate all active slots first, then reload post-GC array roots from framemem
              // and refresh every active group on no-trap (handles Moving GC evacuation + aliasing).
              for (HoistPkGroup *ag : active) {
                sb.CreateStore(sb.getInt32(0), ag->lenSlot);
              }
              auto *stc = ldScoped(sb, i32Ty, loadFastHdrPtr(sb, engV, 16), asTrap, naTrap);
              llvm::BasicBlock *goRefBB = llvm::BasicBlock::Create(ctx, "ha.s.goref", &f, sContBB);
              sb.CreateCondBr(sb.CreateICmpEQ(stc, sb.getInt32(0)), goRefBB, sContBB, hotWeights);
              sb.SetInsertPoint(goRefBB);
              for (HoistPkGroup *ag : active) {
                const uint64_t aElemB = (ag->expectedKind == 11u) ? 8ULL : 4ULL;
                llvm::Value *curArr = loadGroupArr(sb, ag);
                auto *rc = sb.CreateCall(refreshHelperFn,
                                         {curArr, sb.getInt64(ag->expectedKind), sb.getInt64(aElemB)});
                rc->addFnAttr(llvm::Attribute::NoInline);
                rc->addFnAttr(llvm::Attribute::Cold);
                sb.CreateStore(sb.CreateExtractValue(rc, 0), ag->ptrSlot);
                sb.CreateStore(sb.CreateExtractValue(rc, 1), ag->lenSlot);
              }
              sb.CreateBr(sContBB);

              cb->eraseFromParent();
            }
          }
        }
      }
    }
  }

  // 18a. __tsfg_rt_packed_arr_get(ptr eng, ptr arr, i32 idx32, i32 expectedKind) -> {i64, i64}
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_packed_arr_get");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->getReturnType() == pairTy) {
    auto *arrGetSlow = getSlowSretCallee("tsfg_rt_array_get", {ptrTy, ptrTy, i32Ty});
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_packed_arr_get", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *expKind = w->getArg(3);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *ok0 = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                            b.CreateICmpNE(arr, llvm::ConstantPointerNull::get(ptrTy)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateICmpEQ(kind, b.getInt8(2)),
        b.CreateAnd(b.CreateICmpULT(idx32, alen), b.CreateICmpEQ(aux64, b.CreateZExt(expKind, i64Ty))));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
    auto *idx64 = b.CreateZExt(idx32, i64Ty);
    auto *sw = b.CreateSwitch(expKind, slowB, 12);
    auto addCaseRead = [&](int32_t k, llvm::Type *ldTy, uint16_t tag, bool isSigned, bool isBool) {
      auto *bb = llvm::BasicBlock::Create(ctx, "pk.r." + std::to_string(k), w);
      sw->addCase(b.getInt32(k), bb);
      llvm::IRBuilder<> ib(bb);
      llvm::Value *raw = ldScoped(ib, ldTy, ib.CreateInBoundsGEP(ldTy, bptr, idx64), asPay, naPay);
      llvm::Value *hi = nullptr;
      if (isBool) {
        hi = ib.CreateZExt(ib.CreateICmpNE(raw, ib.getInt8(0)), i64Ty);
      } else if (isSigned) {
        hi = ib.CreateZExt(ib.CreateSExt(raw, i32Ty), i64Ty);
      } else if (ldTy == i64Ty) {
        hi = raw;
      } else {
        hi = ib.CreateZExt(raw, i64Ty);
      }
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(tag), hi));
    };
    addCaseRead(1, i8Ty, 11, false, false);
    addCaseRead(2, i8Ty, 3, true, false);
    addCaseRead(3, i8Ty, 2, false, true);
    addCaseRead(4, i16Ty, 3, true, false);
    addCaseRead(5, i16Ty, 11, false, false);
    addCaseRead(6, i32Ty, 3, false, false);
    addCaseRead(7, i32Ty, 11, false, false);
    addCaseRead(8, i32Ty, 13, false, false);
    addCaseRead(9, i64Ty, 10, false, false);
    addCaseRead(10, i64Ty, 12, false, false);
    addCaseRead(11, i64Ty, 4, false, false);
    {
      auto *bb12 = llvm::BasicBlock::Create(ctx, "pk.r.12", w);
      sw->addCase(b.getInt32(12), bb12);
      llvm::IRBuilder<> ib(bb12);
      auto *eptr = ldScoped(ib, ptrTy, gepByteOffset(ib, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *ep = ldScoped(ib, ptrTy, ib.CreateInBoundsGEP(ptrTy, eptr, idx64), asPay, naPay);
      auto *tag64 = ib.CreateSelect(ib.CreateICmpNE(ep, llvm::ConstantPointerNull::get(ptrTy)),
                                    ib.getInt64(5), ib.getInt64(1));
      ib.CreateRet(makePair(ib, pairTy, tag64, ib.CreatePtrToInt(ep, i64Ty)));
    }

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(arrGetSlow, {eng, arr, idx32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineConstantArgCallsSpecialized(orig, w, 3);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 18b. __tsfg_rt_packed_arr_set(ptr eng, ptr arr, i32 idx32, i32 expectedKind, i64 lo, i64 hi) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_packed_arr_set");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 6) {
    auto *arrSetSlow = getSlowValPtrCallee("tsfg_rt_array_set", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty}, 3);
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_packed_arr_set", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *expKind = w->getArg(3);
    llvm::Value *lo = w->getArg(4);
    llvm::Value *hi = w->getArg(5);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *ok0 = b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                            b.CreateICmpNE(arr, llvm::ConstantPointerNull::get(ptrTy)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateICmpEQ(kind, b.getInt8(2)),
        b.CreateAnd(b.CreateICmpULT(idx32, alen), b.CreateICmpEQ(aux64, b.CreateZExt(expKind, i64Ty))));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *vtag = b.CreateTrunc(lo, i16Ty);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
    auto *idx64 = b.CreateZExt(idx32, i64Ty);
    auto *kU8 = llvm::BasicBlock::Create(ctx, "pk.w.u8", w);
    auto *kBool = llvm::BasicBlock::Create(ctx, "pk.w.bool", w);
    auto *kI16 = llvm::BasicBlock::Create(ctx, "pk.w.i16", w);
    auto *kI32 = llvm::BasicBlock::Create(ctx, "pk.w.i32", w);
    auto *kF32 = llvm::BasicBlock::Create(ctx, "pk.w.f32", w);
    auto *kI64 = llvm::BasicBlock::Create(ctx, "pk.w.i64", w);
    auto *kF64 = llvm::BasicBlock::Create(ctx, "pk.w.f64", w);
    auto *kRef12 = llvm::BasicBlock::Create(ctx, "pk.w.ref12", w);
    auto *sw = b.CreateSwitch(expKind, slowB, 12);
    sw->addCase(b.getInt32(1), kU8);
    sw->addCase(b.getInt32(2), kU8);
    sw->addCase(b.getInt32(3), kBool);
    sw->addCase(b.getInt32(4), kI16);
    sw->addCase(b.getInt32(5), kI16);
    sw->addCase(b.getInt32(6), kI32);
    sw->addCase(b.getInt32(7), kI32);
    sw->addCase(b.getInt32(8), kF32);
    sw->addCase(b.getInt32(9), kI64);
    sw->addCase(b.getInt32(10), kI64);
    sw->addCase(b.getInt32(11), kF64);
    sw->addCase(b.getInt32(12), kRef12);

    auto isInt32Tag = [&](llvm::IRBuilder<> &ib, llvm::Value *tg) {
      return ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(3)), ib.CreateICmpEQ(tg, ib.getInt16(11)));
    };
    {
      b.SetInsertPoint(kU8);
      auto *stB = llvm::BasicBlock::Create(ctx, "pk.w.u8.st", w);
      b.CreateCondBr(isInt32Tag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(hi, i8Ty), b.CreateInBoundsGEP(i8Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kBool);
      auto *stB = llvm::BasicBlock::Create(ctx, "pk.w.bool.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(2)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateZExt(b.CreateICmpNE(hi, b.getInt64(0)), i8Ty),
               b.CreateInBoundsGEP(i8Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI16);
      auto *stB = llvm::BasicBlock::Create(ctx, "pk.w.i16.st", w);
      b.CreateCondBr(isInt32Tag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(hi, i16Ty), b.CreateInBoundsGEP(i16Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI32);
      auto *stB = llvm::BasicBlock::Create(ctx, "pk.w.i32.st", w);
      b.CreateCondBr(isInt32Tag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(hi, i32Ty), b.CreateInBoundsGEP(i32Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kF32);
      auto *stB = llvm::BasicBlock::Create(ctx, "pk.w.f32.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(13)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bits32 = b.CreateTrunc(hi, i32Ty);
      auto *fv = b.CreateBitCast(bits32, f32Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(fv, fv), b.getInt32(0x7fc00000u), bits32);
      stScoped(b, clean, b.CreateInBoundsGEP(i32Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI64);
      auto *stB = llvm::BasicBlock::Create(ctx, "pk.w.i64.st", w);
      auto *ok64 = b.CreateOr(b.CreateICmpEQ(vtag, b.getInt16(10)), b.CreateICmpEQ(vtag, b.getInt16(12)));
      b.CreateCondBr(ok64, stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, hi, b.CreateInBoundsGEP(i64Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kF64);
      auto *stB = llvm::BasicBlock::Create(ctx, "pk.w.f64.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(4)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *dv = b.CreateBitCast(hi, f64Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(dv, dv), b.getInt64(0x7ff8000000000000ULL), hi);
      stScoped(b, clean, b.CreateInBoundsGEP(i64Ty, bptr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kRef12);
      auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
      auto *tagB = llvm::BasicBlock::Create(ctx, "pk.w.ref12.tag", w);
      auto *nullStB = llvm::BasicBlock::Create(ctx, "pk.w.ref12.null", w);
      auto *ptrChkB = llvm::BasicBlock::Create(ctx, "pk.w.ref12.pchk", w);
      auto *ptrWbB = llvm::BasicBlock::Create(ctx, "pk.w.ref12.wb", w);
      auto *ptrChildChk = llvm::BasicBlock::Create(ctx, "pk.w.ref12.cchk", w);
      auto *ptrStB = llvm::BasicBlock::Create(ctx, "pk.w.ref12.st", w);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpULT(idx64, elen), b.CreateICmpEQ(marking, b.getInt8(0))),
                     tagB, slowB, hotWeights);
      b.SetInsertPoint(tagB);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(1)), nullStB, ptrChkB);
      b.SetInsertPoint(nullStB);
      auto *eptrN = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptrN, idx64), asPay, naPay);
      b.CreateRetVoid();
      b.SetInsertPoint(ptrChkB);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(vtag, b.getInt16(5)), b.CreateICmpNE(hi, b.getInt64(0))),
                     ptrWbB, slowB, hotWeights);
      b.SetInsertPoint(ptrWbB);
      auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 105), asGcHdr, naGcHdr);
      auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 108), asGcHdr, naGcHdr);
      b.CreateCondBr(b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))),
                     ptrStB, ptrChildChk, hotWeights);
      b.SetInsertPoint(ptrChildChk);
      emitChildIsOldBranch(b, w, b.CreateIntToPtr(hi, ptrTy), ptrStB, slowB, /*checkNull=*/false, "pkwr12");
      b.SetInsertPoint(ptrStB);
      auto *eptrP = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, b.CreateIntToPtr(hi, ptrTy), b.CreateInBoundsGEP(ptrTy, eptrP, idx64), asPay, naPay);
      b.CreateRetVoid();
    }

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(arrSetSlow, {eng, arr, idx32, lo, hi});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineConstantArgCallsSpecialized(orig, w, 3);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 18c. __tsfg_rt_packed_arr_push(ptr eng, ptr arr, i32 expectedKind, i64 lo, i64 hi) -> i32
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_packed_arr_push");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 5) {
    auto *arrPushSlow = getSlowValPtrCallee("tsfg_rt_array_push", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty}, 2);
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_packed_arr_push", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    llvm::Value *expKind = w->getArg(2);
    llvm::Value *lo = w->getArg(3);
    llvm::Value *hi = w->getArg(4);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(arr, nullPtr)),
                   chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *borrows = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 100), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(2)), b.CreateICmpEQ(borrows, b.getInt32(0))),
        b.CreateAnd(b.CreateICmpULT(alen, b.getInt32(0x7FFFFFFFu)),
                    b.CreateICmpEQ(aux64, b.CreateZExt(expKind, i64Ty))));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);
    b.SetInsertPoint(dispB);
    auto *vtag = b.CreateTrunc(lo, i16Ty);
    auto *idx64 = b.CreateZExt(alen, i64Ty);
    auto *newLen32 = b.CreateAdd(alen, b.getInt32(1));
    auto *newLen64 = b.CreateZExt(newLen32, i64Ty);
    auto *kU8 = llvm::BasicBlock::Create(ctx, "pk.ps.u8", w);
    auto *kBool = llvm::BasicBlock::Create(ctx, "pk.ps.bool", w);
    auto *kI16 = llvm::BasicBlock::Create(ctx, "pk.ps.i16", w);
    auto *kI32 = llvm::BasicBlock::Create(ctx, "pk.ps.i32", w);
    auto *kF32 = llvm::BasicBlock::Create(ctx, "pk.ps.f32", w);
    auto *kI64 = llvm::BasicBlock::Create(ctx, "pk.ps.i64", w);
    auto *kF64 = llvm::BasicBlock::Create(ctx, "pk.ps.f64", w);
    auto *kRef12 = llvm::BasicBlock::Create(ctx, "pk.ps.ref12", w);
    auto *sw = b.CreateSwitch(expKind, slowB, 12);
    sw->addCase(b.getInt32(1), kU8);
    sw->addCase(b.getInt32(2), kU8);
    sw->addCase(b.getInt32(3), kBool);
    sw->addCase(b.getInt32(4), kI16);
    sw->addCase(b.getInt32(5), kI16);
    sw->addCase(b.getInt32(6), kI32);
    sw->addCase(b.getInt32(7), kI32);
    sw->addCase(b.getInt32(8), kF32);
    sw->addCase(b.getInt32(9), kI64);
    sw->addCase(b.getInt32(10), kI64);
    sw->addCase(b.getInt32(11), kF64);
    sw->addCase(b.getInt32(12), kRef12);
    auto isInt32TagP = [&](llvm::IRBuilder<> &ib, llvm::Value *tg) {
      return ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(3)), ib.CreateICmpEQ(tg, ib.getInt16(11)));
    };
    auto emitScalarPush = [&](llvm::BasicBlock *bb, unsigned shiftBits, llvm::Type *stTy,
                              auto &&tagCheckFn, auto &&valBuildFn, const char *nm) {
      b.SetInsertPoint(bb);
      auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 56), asGcHdr, naGcHdr);
      auto *reqB = (shiftBits == 0) ? newLen64 : b.CreateShl(newLen64, b.getInt64(shiftBits));
      auto *stB = llvm::BasicBlock::Create(ctx, std::string(nm) + ".st", w);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpULE(reqB, blen), tagCheckFn(b)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 48), asGcHdr, naGcHdr);
      stScoped(b, valBuildFn(b), b.CreateInBoundsGEP(stTy, bptr, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
    };
    emitScalarPush(kU8, 0, i8Ty, [&](llvm::IRBuilder<> &ib) { return isInt32TagP(ib, vtag); },
                   [&](llvm::IRBuilder<> &ib) { return ib.CreateTrunc(hi, i8Ty); }, "pk.ps.u8");
    emitScalarPush(kBool, 0, i8Ty, [&](llvm::IRBuilder<> &ib) { return ib.CreateICmpEQ(vtag, ib.getInt16(2)); },
                   [&](llvm::IRBuilder<> &ib) { return ib.CreateZExt(ib.CreateICmpNE(hi, ib.getInt64(0)), i8Ty); }, "pk.ps.bool");
    emitScalarPush(kI16, 1, i16Ty, [&](llvm::IRBuilder<> &ib) { return isInt32TagP(ib, vtag); },
                   [&](llvm::IRBuilder<> &ib) { return ib.CreateTrunc(hi, i16Ty); }, "pk.ps.i16");
    emitScalarPush(kI32, 2, i32Ty, [&](llvm::IRBuilder<> &ib) { return isInt32TagP(ib, vtag); },
                   [&](llvm::IRBuilder<> &ib) { return ib.CreateTrunc(hi, i32Ty); }, "pk.ps.i32");
    emitScalarPush(kF32, 2, i32Ty, [&](llvm::IRBuilder<> &ib) { return ib.CreateICmpEQ(vtag, ib.getInt16(13)); },
                   [&](llvm::IRBuilder<> &ib) {
                     auto *b32 = ib.CreateTrunc(hi, i32Ty);
                     auto *fv = ib.CreateBitCast(b32, f32Ty);
                     return ib.CreateSelect(ib.CreateFCmpUNO(fv, fv), ib.getInt32(0x7fc00000u), b32);
                   }, "pk.ps.f32");
    emitScalarPush(kI64, 3, i64Ty,
                   [&](llvm::IRBuilder<> &ib) {
                     return ib.CreateOr(ib.CreateICmpEQ(vtag, ib.getInt16(10)), ib.CreateICmpEQ(vtag, ib.getInt16(12)));
                   },
                   [&](llvm::IRBuilder<> &) { return hi; }, "pk.ps.i64");
    emitScalarPush(kF64, 3, i64Ty, [&](llvm::IRBuilder<> &ib) { return ib.CreateICmpEQ(vtag, ib.getInt16(4)); },
                   [&](llvm::IRBuilder<> &ib) {
                     auto *dv = ib.CreateBitCast(hi, f64Ty);
                     return ib.CreateSelect(ib.CreateFCmpUNO(dv, dv), ib.getInt64(0x7ff8000000000000ULL), hi);
                   }, "pk.ps.f64");
    {
      b.SetInsertPoint(kRef12);
      auto *elen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
      auto *tagB = llvm::BasicBlock::Create(ctx, "pk.ps.ref12.tag", w);
      auto *nullStB = llvm::BasicBlock::Create(ctx, "pk.ps.ref12.null", w);
      auto *ptrChkB = llvm::BasicBlock::Create(ctx, "pk.ps.ref12.pchk", w);
      auto *ptrWbB = llvm::BasicBlock::Create(ctx, "pk.ps.ref12.wb", w);
      auto *ptrChildChk = llvm::BasicBlock::Create(ctx, "pk.ps.ref12.cchk", w);
      auto *ptrStB = llvm::BasicBlock::Create(ctx, "pk.ps.ref12.st", w);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpULT(idx64, elen), b.CreateICmpEQ(marking, b.getInt8(0))),
                     tagB, slowB, hotWeights);
      b.SetInsertPoint(tagB);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(1)), nullStB, ptrChkB);
      b.SetInsertPoint(nullStB);
      auto *eptrN = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptrN, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
      b.SetInsertPoint(ptrChkB);
      b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(vtag, b.getInt16(5)), b.CreateICmpNE(hi, b.getInt64(0))),
                     ptrWbB, slowB, hotWeights);
      b.SetInsertPoint(ptrWbB);
      auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 105), asGcHdr, naGcHdr);
      auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 108), asGcHdr, naGcHdr);
      b.CreateCondBr(b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))),
                     ptrStB, ptrChildChk, hotWeights);
      b.SetInsertPoint(ptrChildChk);
      emitChildIsOldBranch(b, w, b.CreateIntToPtr(hi, ptrTy), ptrStB, slowB, /*checkNull=*/false, "pkpsr12");
      b.SetInsertPoint(ptrStB);
      auto *eptrP = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, arr, 32), asGcHdr, naGcHdr);
      stScoped(b, b.CreateIntToPtr(hi, ptrTy), b.CreateInBoundsGEP(ptrTy, eptrP, idx64), asPay, naPay);
      stScoped(b, newLen32, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
      b.CreateRet(newLen32);
    }
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(arrPushSlow, {eng, arr, lo, hi});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineConstantArgCallsSpecialized(orig, w, 2);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 18d. __tsfg_rt_packed_arr_pop(ptr eng, ptr arr, i32 expectedKind) -> {i64, i64}
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_packed_arr_pop");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 3 && orig->getReturnType() == pairTy) {
    auto *arrPopSlow = getSlowSretCallee("tsfg_rt_array_pop", {ptrTy, ptrTy});
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_packed_arr_pop", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *arr = w->getArg(1);
    llvm::Value *expKind = w->getArg(2);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(arr, nullPtr)),
                   chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, arr, 104), asGcHdr, naGcHdr);
    auto *borrows = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 100), asGcHdr, naGcHdr);
    auto *alen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, arr, 96), asGcHdr, naGcHdr);
    auto *aux64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, arr, 64), asGcHdr, naGcHdr);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(2)), b.CreateICmpEQ(borrows, b.getInt32(0))),
        b.CreateAnd(b.CreateICmpUGT(alen, b.getInt32(0)),
                    b.CreateICmpEQ(aux64, b.CreateZExt(expKind, i64Ty))));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);
    b.SetInsertPoint(dispB);
    auto *last32 = b.CreateSub(alen, b.getInt32(1));
    auto *last64 = b.CreateZExt(last32, i64Ty);
    auto *alen64 = b.CreateZExt(alen, i64Ty);
    auto *sw = b.CreateSwitch(expKind, slowB, 12);
    auto addCasePop = [&](int32_t k, unsigned shiftBits, llvm::Type *ldTy, uint16_t tag, bool isSigned, bool isBool) {
      auto *bb = llvm::BasicBlock::Create(ctx, "pk.pp." + std::to_string(k), w);
      auto *doB = llvm::BasicBlock::Create(ctx, "pk.pp.do." + std::to_string(k), w);
      sw->addCase(b.getInt32(k), bb);
      llvm::IRBuilder<> ib(bb);
      auto *blen = ldScoped(ib, i64Ty, gepByteOffset(ib, i8Ty, arr, 56), asGcHdr, naGcHdr);
      auto *reqB = (shiftBits == 0) ? alen64 : ib.CreateShl(alen64, ib.getInt64(shiftBits));
      ib.CreateCondBr(ib.CreateICmpULE(reqB, blen), doB, slowB, hotWeights);
      ib.SetInsertPoint(doB);
      auto *bptr = ldScoped(ib, ptrTy, gepByteOffset(ib, i8Ty, arr, 48), asGcHdr, naGcHdr);
      auto *ep = ib.CreateInBoundsGEP(ldTy, bptr, last64);
      llvm::Value *raw = ldScoped(ib, ldTy, ep, asPay, naPay);
      stScoped(ib, llvm::Constant::getNullValue(ldTy), ep, asPay, naPay);
      stScoped(ib, last32, gepByteOffset(ib, i8Ty, arr, 96), asGcHdr, naGcHdr);
      llvm::Value *hi = nullptr;
      if (isBool) hi = ib.CreateZExt(ib.CreateICmpNE(raw, ib.getInt8(0)), i64Ty);
      else if (isSigned) hi = ib.CreateZExt(ib.CreateSExt(raw, i32Ty), i64Ty);
      else if (ldTy == i64Ty) hi = raw;
      else hi = ib.CreateZExt(raw, i64Ty);
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(tag), hi));
    };
    addCasePop(1, 0, i8Ty, 11, false, false);
    addCasePop(2, 0, i8Ty, 3, true, false);
    addCasePop(3, 0, i8Ty, 2, false, true);
    addCasePop(4, 1, i16Ty, 3, true, false);
    addCasePop(5, 1, i16Ty, 11, false, false);
    addCasePop(6, 2, i32Ty, 3, false, false);
    addCasePop(7, 2, i32Ty, 11, false, false);
    addCasePop(8, 2, i32Ty, 13, false, false);
    addCasePop(9, 3, i64Ty, 10, false, false);
    addCasePop(10, 3, i64Ty, 12, false, false);
    addCasePop(11, 3, i64Ty, 4, false, false);
    {
      auto *bb12 = llvm::BasicBlock::Create(ctx, "pk.pp.12", w);
      auto *do12 = llvm::BasicBlock::Create(ctx, "pk.pp.do.12", w);
      sw->addCase(b.getInt32(12), bb12);
      llvm::IRBuilder<> ib(bb12);
      auto *elen = ldScoped(ib, i64Ty, gepByteOffset(ib, i8Ty, arr, 40), asGcHdr, naGcHdr);
      auto *marking = ldScoped(ib, i8Ty, loadFastHdrPtr(ib, eng, 72), asGcCtrl, naGcCtrl);
      ib.CreateCondBr(ib.CreateAnd(ib.CreateICmpEQ(marking, ib.getInt8(0)), ib.CreateICmpULT(last64, elen)),
                      do12, slowB, hotWeights);
      ib.SetInsertPoint(do12);
      auto *eptr = ldScoped(ib, ptrTy, gepByteOffset(ib, i8Ty, arr, 32), asGcHdr, naGcHdr);
      auto *pe = ib.CreateInBoundsGEP(ptrTy, eptr, last64);
      auto *ep = ldScoped(ib, ptrTy, pe, asPay, naPay);
      stScoped(ib, nullPtr, pe, asPay, naPay);
      stScoped(ib, last32, gepByteOffset(ib, i8Ty, arr, 96), asGcHdr, naGcHdr);
      auto *tag64 = ib.CreateSelect(ib.CreateICmpNE(ep, nullPtr), ib.getInt64(5), ib.getInt64(1));
      ib.CreateRet(makePair(ib, pairTy, tag64, ib.CreatePtrToInt(ep, i64Ty)));
    }
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(arrPopSlow, {eng, arr});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineConstantArgCallsSpecialized(orig, w, 2);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 19a. __tsfg_rt_scratch_get_typed(ptr eng, i64 spanH, i32 idx32, i32 expectedKind) -> i64
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_scratch_get_typed");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 4) {
    auto scGetSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_scratch_span_get_h", llvm::FunctionType::get(voidTy, {ptrTy, i64Ty, i32Ty, ptrTy}, false));
    auto *coldGetW = llvm::Function::Create(
        llvm::FunctionType::get(i64Ty, {ptrTy, i64Ty, i32Ty}, false),
        llvm::GlobalValue::InternalLinkage, "__tsfg_cold_scratch_get_pay", &llvmMod);
    stampFastInlineHelperAttrs(coldGetW, targetCpu, defaultFeatures);
    coldGetW->removeFnAttr(llvm::Attribute::AlwaysInline);
    coldGetW->addFnAttr(llvm::Attribute::NoInline);
    coldGetW->addFnAttr(llvm::Attribute::Cold);
    {
      auto *cb = llvm::BasicBlock::Create(ctx, "entry", coldGetW);
      llvm::IRBuilder<> cbld(cb);
      auto *coldTmp = cbld.CreateAlloca(tsfgValTy);
      coldTmp->setAlignment(llvm::Align(8));
      cbld.CreateCall(scGetSlow, {coldGetW->getArg(0), coldGetW->getArg(1), coldGetW->getArg(2), coldTmp});
      cbld.CreateRet(cbld.CreateLoad(i64Ty, cbld.CreateStructGEP(tsfgValTy, coldTmp, 3)));
    }
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_scratch_get_typed", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *spanH = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *expKind = w->getArg(3);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *slotIdx = b.CreateTrunc(spanH, i32Ty);
    auto *gen32 = b.CreateTrunc(b.CreateLShr(spanH, b.getInt64(32)), i32Ty);
    auto *slotCnt = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 56), asGcHdr, naGcHdr);
    auto *ok0 = b.CreateAnd(
        b.CreateICmpEQ(tc, b.getInt32(0)),
        b.CreateAnd(b.CreateICmpSGT(gen32, b.getInt32(0)), b.CreateICmpULT(slotIdx, slotCnt)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *slotsBase = b.CreateLoad(ptrTy, loadFastHdrPtr(b, eng, 48));
    slotsBase->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *metaPtr = b.CreateInBoundsGEP(i8Ty, slotsBase, b.CreateMul(b.CreateZExt(slotIdx, i64Ty), b.getInt64(24)));
    auto *mGen = ldScoped(b, i64Ty, metaPtr, asGcHdr, naGcHdr);
    auto *mOff = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 8), asGcHdr, naGcHdr), i64Ty);
    auto *mBlen = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 12), asGcHdr, naGcHdr), i64Ty);
    auto *mLen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 16), asGcHdr, naGcHdr);
    auto *mKind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 20), asGcHdr, naGcHdr);
    auto *bufLen = b.CreateLoad(i64Ty, loadFastHdrPtr(b, eng, 40));
    bufLen->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(mGen, b.getInt64(0)), b.CreateICmpEQ(b.CreateTrunc(mGen, i32Ty), gen32)),
        b.CreateAnd(b.CreateICmpEQ(mKind, b.CreateTrunc(expKind, i8Ty)),
                    b.CreateAnd(b.CreateICmpULT(idx32, mLen), b.CreateICmpULE(b.CreateAdd(mOff, mBlen), bufLen))));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *bufBase = b.CreateLoad(ptrTy, loadFastHdrPtr(b, eng, 32));
    bufBase->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *dataPtr = b.CreateInBoundsGEP(i8Ty, bufBase, mOff);
    auto *idx64 = b.CreateZExt(idx32, i64Ty);
    auto *sw = b.CreateSwitch(expKind, slowB, 13);
    auto addScRead = [&](std::initializer_list<int32_t> ks, llvm::Type *ldTy, bool isSigned, bool isBool) {
      auto *bb = llvm::BasicBlock::Create(ctx, "sct.r." + std::to_string(*ks.begin()), w);
      for (int32_t k : ks) sw->addCase(b.getInt32(k), bb);
      llvm::IRBuilder<> ib(bb);
      llvm::Value *raw = ldScoped(ib, ldTy, ib.CreateInBoundsGEP(ldTy, dataPtr, idx64), asPay, naPay);
      llvm::Value *pay = nullptr;
      if (isBool) {
        pay = ib.CreateZExt(ib.CreateICmpNE(raw, ib.getInt8(0)), i64Ty);
      } else if (isSigned) {
        pay = ib.CreateZExt(ib.CreateSExt(raw, i32Ty), i64Ty);
      } else if (ldTy == i64Ty) {
        pay = raw;
      } else {
        pay = ib.CreateZExt(raw, i64Ty);
      }
      ib.CreateRet(pay);
    };
    addScRead({0}, i8Ty, false, true);
    addScRead({1}, i8Ty, true, false);
    addScRead({2}, i8Ty, false, false);
    addScRead({3}, i16Ty, true, false);
    addScRead({4}, i16Ty, false, false);
    addScRead({6, 7, 8}, i32Ty, false, false);
    addScRead({9, 10, 11, 12, 13}, i64Ty, false, false);

    b.SetInsertPoint(slowB);
    b.CreateRet(b.CreateCall(coldGetW, {eng, spanH, idx32}));
    inlineConstantArgCallsSpecialized(orig, w, 3);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 19b. __tsfg_rt_scratch_set_typed(ptr eng, i64 spanH, i32 idx32, i32 expectedKind, i16 vtag, i64 vpay) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_scratch_set_typed");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 6) {
    auto scSetSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_scratch_span_set_h", llvm::FunctionType::get(voidTy, {ptrTy, i64Ty, i32Ty, ptrTy}, false));
    auto *coldSetW = llvm::Function::Create(
        llvm::FunctionType::get(voidTy, {ptrTy, i64Ty, i32Ty, i16Ty, i64Ty}, false),
        llvm::GlobalValue::InternalLinkage, "__tsfg_cold_scratch_set_pay", &llvmMod);
    stampFastInlineHelperAttrs(coldSetW, targetCpu, defaultFeatures);
    coldSetW->removeFnAttr(llvm::Attribute::AlwaysInline);
    coldSetW->addFnAttr(llvm::Attribute::NoInline);
    coldSetW->addFnAttr(llvm::Attribute::Cold);
    {
      auto *cb = llvm::BasicBlock::Create(ctx, "entry", coldSetW);
      llvm::IRBuilder<> cbld(cb);
      auto *coldTmp = cbld.CreateAlloca(tsfgValTy);
      coldTmp->setAlignment(llvm::Align(8));
      cbld.CreateStore(coldSetW->getArg(3), cbld.CreateStructGEP(tsfgValTy, coldTmp, 0));
      cbld.CreateStore(cbld.getInt16(0), cbld.CreateStructGEP(tsfgValTy, coldTmp, 1));
      cbld.CreateStore(cbld.getInt32(0), cbld.CreateStructGEP(tsfgValTy, coldTmp, 2));
      cbld.CreateStore(coldSetW->getArg(4), cbld.CreateStructGEP(tsfgValTy, coldTmp, 3));
      cbld.CreateCall(scSetSlow, {coldSetW->getArg(0), coldSetW->getArg(1), coldSetW->getArg(2), coldTmp});
      cbld.CreateRetVoid();
    }
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_scratch_set_typed", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *spanH = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    llvm::Value *expKind = w->getArg(3);
    llvm::Value *vtag = w->getArg(4);
    llvm::Value *vpay = w->getArg(5);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *slotIdx = b.CreateTrunc(spanH, i32Ty);
    auto *gen32 = b.CreateTrunc(b.CreateLShr(spanH, b.getInt64(32)), i32Ty);
    auto *slotCnt = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 56), asGcHdr, naGcHdr);
    auto *ok0 = b.CreateAnd(
        b.CreateICmpEQ(tc, b.getInt32(0)),
        b.CreateAnd(b.CreateICmpSGT(gen32, b.getInt32(0)), b.CreateICmpULT(slotIdx, slotCnt)));
    b.CreateCondBr(ok0, chkB, slowB, hotWeights);

    b.SetInsertPoint(chkB);
    auto *slotsBase = b.CreateLoad(ptrTy, loadFastHdrPtr(b, eng, 48));
    slotsBase->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *metaPtr = b.CreateInBoundsGEP(i8Ty, slotsBase, b.CreateMul(b.CreateZExt(slotIdx, i64Ty), b.getInt64(24)));
    auto *mGen = ldScoped(b, i64Ty, metaPtr, asGcHdr, naGcHdr);
    auto *mOff = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 8), asGcHdr, naGcHdr), i64Ty);
    auto *mBlen = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 12), asGcHdr, naGcHdr), i64Ty);
    auto *mLen = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 16), asGcHdr, naGcHdr);
    auto *mKind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 20), asGcHdr, naGcHdr);
    auto *mMut = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 21), asGcHdr, naGcHdr);
    auto *bufLen = b.CreateLoad(i64Ty, loadFastHdrPtr(b, eng, 40));
    bufLen->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *ok1 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(mGen, b.getInt64(0)), b.CreateICmpEQ(b.CreateTrunc(mGen, i32Ty), gen32)),
        b.CreateAnd(b.CreateAnd(b.CreateICmpNE(mMut, b.getInt8(0)), b.CreateICmpEQ(mKind, b.CreateTrunc(expKind, i8Ty))),
                    b.CreateAnd(b.CreateICmpULT(idx32, mLen), b.CreateICmpULE(b.CreateAdd(mOff, mBlen), bufLen))));
    b.CreateCondBr(ok1, dispB, slowB, hotWeights);

    b.SetInsertPoint(dispB);
    auto *bufBase = b.CreateLoad(ptrTy, loadFastHdrPtr(b, eng, 32));
    bufBase->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *dataPtr = b.CreateInBoundsGEP(i8Ty, bufBase, mOff);
    auto *idx64 = b.CreateZExt(idx32, i64Ty);
    auto isAnyIntTag = [&](llvm::IRBuilder<> &ib, llvm::Value *tg) {
      auto *i32u32 = ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(3)), ib.CreateICmpEQ(tg, ib.getInt16(11)));
      auto *i64u64 = ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(10)), ib.CreateICmpEQ(tg, ib.getInt16(12)));
      return ib.CreateOr(i32u32, i64u64);
    };
    auto *kBool = llvm::BasicBlock::Create(ctx, "sct.w.bool", w);
    auto *kU8 = llvm::BasicBlock::Create(ctx, "sct.w.u8", w);
    auto *kI16 = llvm::BasicBlock::Create(ctx, "sct.w.i16", w);
    auto *kI32 = llvm::BasicBlock::Create(ctx, "sct.w.i32", w);
    auto *kF32 = llvm::BasicBlock::Create(ctx, "sct.w.f32", w);
    auto *kI64 = llvm::BasicBlock::Create(ctx, "sct.w.i64", w);
    auto *kF64 = llvm::BasicBlock::Create(ctx, "sct.w.f64", w);
    auto *sw = b.CreateSwitch(expKind, slowB, 13);
    sw->addCase(b.getInt32(0), kBool);
    sw->addCase(b.getInt32(1), kU8);
    sw->addCase(b.getInt32(2), kU8);
    sw->addCase(b.getInt32(3), kI16);
    sw->addCase(b.getInt32(4), kI16);
    sw->addCase(b.getInt32(6), kI32);
    sw->addCase(b.getInt32(7), kI32);
    sw->addCase(b.getInt32(8), kF32);
    sw->addCase(b.getInt32(9), kI64);
    sw->addCase(b.getInt32(10), kI64);
    sw->addCase(b.getInt32(11), kI64);
    sw->addCase(b.getInt32(12), kI64);
    sw->addCase(b.getInt32(13), kF64);

    {
      b.SetInsertPoint(kBool);
      auto *stB = llvm::BasicBlock::Create(ctx, "sct.w.bool.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(2)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateZExt(b.CreateICmpNE(vpay, b.getInt64(0)), i8Ty),
               b.CreateInBoundsGEP(i8Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kU8);
      auto *stB = llvm::BasicBlock::Create(ctx, "sct.w.u8.st", w);
      b.CreateCondBr(isAnyIntTag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(vpay, i8Ty), b.CreateInBoundsGEP(i8Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI16);
      auto *stB = llvm::BasicBlock::Create(ctx, "sct.w.i16.st", w);
      b.CreateCondBr(isAnyIntTag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(vpay, i16Ty), b.CreateInBoundsGEP(i16Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI32);
      auto *stB = llvm::BasicBlock::Create(ctx, "sct.w.i32.st", w);
      b.CreateCondBr(isAnyIntTag(b, vtag), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, b.CreateTrunc(vpay, i32Ty), b.CreateInBoundsGEP(i32Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kF32);
      auto *stB = llvm::BasicBlock::Create(ctx, "sct.w.f32.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(13)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *bits32 = b.CreateTrunc(vpay, i32Ty);
      auto *fv = b.CreateBitCast(bits32, f32Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(fv, fv), b.getInt32(0x7fc00000u), bits32);
      stScoped(b, clean, b.CreateInBoundsGEP(i32Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kI64);
      auto *stB = llvm::BasicBlock::Create(ctx, "sct.w.i64.st", w);
      auto *ok64 = b.CreateOr(b.CreateICmpEQ(vtag, b.getInt16(10)), b.CreateICmpEQ(vtag, b.getInt16(12)));
      b.CreateCondBr(ok64, stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      stScoped(b, vpay, b.CreateInBoundsGEP(i64Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }
    {
      b.SetInsertPoint(kF64);
      auto *stB = llvm::BasicBlock::Create(ctx, "sct.w.f64.st", w);
      b.CreateCondBr(b.CreateICmpEQ(vtag, b.getInt16(4)), stB, slowB, hotWeights);
      b.SetInsertPoint(stB);
      auto *dv = b.CreateBitCast(vpay, f64Ty);
      auto *clean = b.CreateSelect(b.CreateFCmpUNO(dv, dv), b.getInt64(0x7ff8000000000000ULL), vpay);
      stScoped(b, clean, b.CreateInBoundsGEP(i64Ty, dataPtr, idx64), asPay, naPay);
      b.CreateRetVoid();
    }

    b.SetInsertPoint(slowB);
    b.CreateCall(coldSetW, {eng, spanH, idx32, vtag, vpay});
    b.CreateRetVoid();
    inlineConstantArgCallsSpecialized(orig, w, 3);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 20. __tsfg_rt_byte_op_fast(ptr eng, i32 code, i16 cTag, i64 cPay, i16 aTag, i64 aPay) -> {i64, i64}
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_byte_op_fast");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->getReturnType() == pairTy) {
    auto byteOpSlow = llvmMod.getOrInsertFunction(
        "tsfg_rt_byte_op", llvm::FunctionType::get(voidTy, {ptrTy, i32Ty, ptrTy, ptrTy, ptrTy}, false));
    auto *bswap16 = llvm::Intrinsic::getOrInsertDeclaration(&llvmMod, llvm::Intrinsic::bswap, {i16Ty});
    auto *bswap32 = llvm::Intrinsic::getOrInsertDeclaration(&llvmMod, llvm::Intrinsic::bswap, {i32Ty});
    auto *bswap64 = llvm::Intrinsic::getOrInsertDeclaration(&llvmMod, llvm::Intrinsic::bswap, {i64Ty});

    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_byte_op_fast", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *slotB = llvm::BasicBlock::Create(ctx, "slot", w);
    auto *backScratchB = llvm::BasicBlock::Create(ctx, "back.sc", w);
    auto *backScMetaB = llvm::BasicBlock::Create(ctx, "back.sc.meta", w);
    auto *backScOkB = llvm::BasicBlock::Create(ctx, "back.sc.ok", w);
    auto *backSpanB = llvm::BasicBlock::Create(ctx, "back.sp", w);
    auto *backSpHdrB = llvm::BasicBlock::Create(ctx, "back.sp.hdr", w);
    auto *backSpArrB = llvm::BasicBlock::Create(ctx, "back.sp.arr", w);
    auto *backSpOkB = llvm::BasicBlock::Create(ctx, "back.sp.ok", w);
    auto *dispB = llvm::BasicBlock::Create(ctx, "disp", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);

    llvm::IRBuilder<> b(entry);
    auto *cTmp = b.CreateAlloca(tsfgValTy);
    auto *aTmp = b.CreateAlloca(tsfgValTy);
    auto *oTmp = b.CreateAlloca(tsfgValTy);
    cTmp->setAlignment(llvm::Align(8));
    aTmp->setAlignment(llvm::Align(8));
    oTmp->setAlignment(llvm::Align(8));

    llvm::Value *eng = w->getArg(0);
    llvm::Value *code32 = w->getArg(1);
    llvm::Value *cTag = w->getArg(2);
    llvm::Value *cPay = w->getArg(3);
    llvm::Value *aTag = w->getArg(4);
    llvm::Value *aPay = w->getArg(5);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *isWriteOp = b.CreateAnd(b.CreateICmpUGE(code32, b.getInt32(21)),
                                  b.CreateICmpULE(code32, b.getInt32(38)));
    auto *isCursorTag = b.CreateOr(b.CreateICmpEQ(cTag, b.getInt16(22)),
                                   b.CreateICmpEQ(cTag, b.getInt16(23)));
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), isCursorTag), slotB, slowB, hotWeights);

    b.SetInsertPoint(slotB);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *cIdx64 = b.CreateZExt(b.CreateTrunc(cPay, i32Ty), i64Ty);
    auto *cGen32 = b.CreateTrunc(b.CreateLShr(cPay, b.getInt64(32)), i32Ty);
    auto *cLen64 = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 208), asGcHdr, naGcHdr);
    auto *okSlotIdx = b.CreateAnd(
        b.CreateICmpEQ(tc, b.getInt32(0)),
        b.CreateAnd(b.CreateICmpNE(cGen32, b.getInt32(0)), b.CreateICmpULT(cIdx64, cLen64)));
    auto *slotChkB = llvm::BasicBlock::Create(ctx, "slot.chk", w);
    b.CreateCondBr(okSlotIdx, slotChkB, slowB, hotWeights);

    b.SetInsertPoint(slotChkB);
    auto *cBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 200), asGcHdr, naGcHdr);
    auto *slotPtr = b.CreateInBoundsGEP(i8Ty, cBase, b.CreateShl(cIdx64, b.getInt64(5)));
    auto *sGen = ldScoped(b, i32Ty, slotPtr, asGcHdr, naGcHdr);
    auto *sBack = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, slotPtr, 4), asGcHdr, naGcHdr);
    auto *sIsWr = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, slotPtr, 5), asGcHdr, naGcHdr);
    auto *wrAllowed = b.CreateOr(b.CreateNot(isWriteOp), b.CreateICmpNE(sIsWr, b.getInt8(0)));
    auto *okSlot = b.CreateAnd(b.CreateICmpEQ(sGen, cGen32), wrAllowed);
    auto *backSwB = llvm::BasicBlock::Create(ctx, "back.sw", w);
    b.CreateCondBr(okSlot, backSwB, slowB, hotWeights);

    b.SetInsertPoint(backSwB);
    auto *backSw = b.CreateSwitch(sBack, slowB, 2);
    backSw->addCase(b.getInt8(1), backScratchB);
    backSw->addCase(b.getInt8(2), backSpanB);

    // Backing 1: ScratchSpan<u8>
    b.SetInsertPoint(backScratchB);
    auto *sh = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, slotPtr, 16), asGcHdr, naGcHdr);
    auto *shIdx32 = b.CreateTrunc(sh, i32Ty);
    auto *shGen32 = b.CreateTrunc(b.CreateLShr(sh, b.getInt64(32)), i32Ty);
    auto *aSlotCnt = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 56), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpSGT(shGen32, b.getInt32(0)), b.CreateICmpULT(shIdx32, aSlotCnt)),
                   backScMetaB, slowB, hotWeights);

    b.SetInsertPoint(backScMetaB);
    auto *aSlotsBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 48), asGcHdr, naGcHdr);
    auto *metaPtr = b.CreateInBoundsGEP(i8Ty, aSlotsBase, b.CreateMul(b.CreateZExt(shIdx32, i64Ty), b.getInt64(24)));
    auto *mGen = ldScoped(b, i64Ty, metaPtr, asGcHdr, naGcHdr);
    auto *mOff = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 8), asGcHdr, naGcHdr), i64Ty);
    auto *mBlen = b.CreateZExt(ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 12), asGcHdr, naGcHdr), i64Ty);
    auto *mLen32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, metaPtr, 16), asGcHdr, naGcHdr);
    auto *mKind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 20), asGcHdr, naGcHdr);
    auto *mMut = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, metaPtr, 21), asGcHdr, naGcHdr);
    auto *aBufLen = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 40), asGcHdr, naGcHdr);
    auto *scMutOk = b.CreateOr(b.CreateNot(isWriteOp), b.CreateICmpNE(mMut, b.getInt8(0)));
    auto *scOk = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(mGen, b.getInt64(0)), b.CreateICmpEQ(b.CreateTrunc(mGen, i32Ty), shGen32)),
        b.CreateAnd(b.CreateAnd(b.CreateICmpEQ(mKind, b.getInt8(2)), scMutOk),
                    b.CreateICmpULE(b.CreateAdd(mOff, mBlen), aBufLen)));
    b.CreateCondBr(scOk, backScOkB, slowB, hotWeights);

    b.SetInsertPoint(backScOkB);
    auto *aBufBase = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 32), asGcHdr, naGcHdr);
    auto *scDataPtr = b.CreateInBoundsGEP(i8Ty, aBufBase, mOff);
    b.CreateBr(dispB);

    // Backing 2: GC Span<u8> / ReadSpan<u8> backed by packed Array<u8>
    b.SetInsertPoint(backSpanB);
    auto *sp = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, slotPtr, 24), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateICmpNE(sp, nullPtr), backSpHdrB, slowB, hotWeights);

    b.SetInsertPoint(backSpHdrB);
    auto *spKind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, sp, 104), asGcHdr, naGcHdr);
    auto *spSlen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sp, 24), asGcHdr, naGcHdr);
    auto *spElen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sp, 40), asGcHdr, naGcHdr);
    auto *spHdrOk = b.CreateAnd(
        b.CreateICmpEQ(spKind, b.getInt8(8)),
        b.CreateAnd(b.CreateICmpUGE(spSlen, b.getInt64(2)), b.CreateICmpUGE(spElen, b.getInt64(1))));
    auto *backSpLoadB = llvm::BasicBlock::Create(ctx, "back.sp.ld", w);
    b.CreateCondBr(spHdrOk, backSpLoadB, slowB, hotWeights);

    b.SetInsertPoint(backSpLoadB);
    auto *spSptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 16), asGcHdr, naGcHdr);
    auto *spEptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sp, 32), asGcHdr, naGcHdr);
    auto *sp0 = ldScoped(b, i64Ty, spSptr, asPay, naPay);
    auto *spFlags = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, spSptr, 8), asPay, naPay);
    auto *spArr = ldScoped(b, ptrTy, spEptr, asPay, naPay);
    auto *reqMask = b.CreateSelect(isWriteOp, b.getInt64(3), b.getInt64(1));
    auto *spLiveOk = b.CreateAnd(b.CreateICmpEQ(b.CreateAnd(spFlags, reqMask), reqMask),
                                 b.CreateICmpNE(spArr, nullPtr));
    b.CreateCondBr(spLiveOk, backSpArrB, slowB, hotWeights);

    b.SetInsertPoint(backSpArrB);
    auto *arrKind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, spArr, 104), asGcHdr, naGcHdr);
    auto *arrAux = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, spArr, 64), asGcHdr, naGcHdr);
    auto *arrBlen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, spArr, 56), asGcHdr, naGcHdr);
    auto *spStart64 = b.CreateZExt(b.CreateTrunc(sp0, i32Ty), i64Ty);
    auto *spLen32 = b.CreateTrunc(b.CreateLShr(sp0, b.getInt64(32)), i32Ty);
    auto *spEnd64 = b.CreateAdd(spStart64, b.CreateZExt(spLen32, i64Ty));
    auto *spArrOk = b.CreateAnd(
        b.CreateAnd(b.CreateICmpEQ(arrKind, b.getInt8(2)), b.CreateICmpEQ(arrAux, b.getInt64(1))),
        b.CreateICmpULE(spEnd64, arrBlen));
    b.CreateCondBr(spArrOk, backSpOkB, slowB, hotWeights);

    b.SetInsertPoint(backSpOkB);
    auto *arrBytesPtr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, spArr, 48), asGcHdr, naGcHdr);
    auto *spDataPtr = b.CreateInBoundsGEP(i8Ty, arrBytesPtr, spStart64);
    b.CreateBr(dispB);

    // Dispatch on `code32` (constant at every call site -> folds entirely!)
    b.SetInsertPoint(dispB);
    auto *dataPtr = b.CreatePHI(ptrTy, 2);
    dataPtr->addIncoming(scDataPtr, backScOkB);
    dataPtr->addIncoming(spDataPtr, backSpOkB);
    auto *totalLen32 = b.CreatePHI(i32Ty, 2);
    totalLen32->addIncoming(mLen32, backScOkB);
    totalLen32->addIncoming(spLen32, backSpOkB);

    auto *offFieldPtr = gepByteOffset(b, i8Ty, slotPtr, 8);
    auto *curOff32 = ldScoped(b, i32Ty, offFieldPtr, asCurOff, naCurOff);
    auto *curOff64 = b.CreateZExt(curOff32, i64Ty);
    auto *totalLen64 = b.CreateZExt(totalLen32, i64Ty);

    auto isAnyIntTag = [&](llvm::IRBuilder<> &ib, llvm::Value *tg) {
      auto *i32u32 = ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(3)), ib.CreateICmpEQ(tg, ib.getInt16(11)));
      auto *i64u64 = ib.CreateOr(ib.CreateICmpEQ(tg, ib.getInt16(10)), ib.CreateICmpEQ(tg, ib.getInt16(12)));
      return ib.CreateOr(i32u32, i64u64);
    };

    auto *opSw = b.CreateSwitch(code32, slowB, 40);

    // 0: OFFSET
    {
      auto *bb = llvm::BasicBlock::Create(ctx, "bo.offset", w);
      opSw->addCase(b.getInt32(0), bb);
      llvm::IRBuilder<> ib(bb);
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(11), curOff64));
    }
    // 1: REMAINING
    {
      auto *bb = llvm::BasicBlock::Create(ctx, "bo.rem", w);
      opSw->addCase(b.getInt32(1), bb);
      llvm::IRBuilder<> ib(bb);
      auto *rem32 = ib.CreateSelect(ib.CreateICmpULE(curOff32, totalLen32),
                                    ib.CreateSub(totalLen32, curOff32), ib.getInt32(0));
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(11), ib.CreateZExt(rem32, i64Ty)));
    }
    // 2: SEEK
    {
      auto *bb = llvm::BasicBlock::Create(ctx, "bo.seek", w);
      auto *okB = llvm::BasicBlock::Create(ctx, "bo.seek.ok", w);
      opSw->addCase(b.getInt32(2), bb);
      llvm::IRBuilder<> ib(bb);
      auto *tgt32 = ib.CreateTrunc(aPay, i32Ty);
      ib.CreateCondBr(ib.CreateAnd(isAnyIntTag(ib, aTag), ib.CreateICmpULE(tgt32, totalLen32)),
                      okB, slowB, hotWeights);
      ib.SetInsertPoint(okB);
      stScoped(ib, tgt32, offFieldPtr, asCurOff, naCurOff);
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(0), ib.getInt64(0)));
    }
    // 40: RESET
    {
      auto *bb = llvm::BasicBlock::Create(ctx, "bo.reset", w);
      opSw->addCase(b.getInt32(40), bb);
      llvm::IRBuilder<> ib(bb);
      stScoped(ib, ib.getInt32(0), offFieldPtr, asCurOff, naCurOff);
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(0), ib.getInt64(0)));
    }

    // 3..20: Fixed-width READ ops
    auto addReadCase = [&](int32_t opCode, uint32_t width, llvm::Type *memTy, uint16_t retTag,
                           bool isBigEnd, bool isSignedSub32, bool isFloat32, bool isFloat64) {
      auto *bb = llvm::BasicBlock::Create(ctx, "bo.r." + std::to_string(opCode), w);
      auto *okB = llvm::BasicBlock::Create(ctx, "bo.r.ok." + std::to_string(opCode), w);
      opSw->addCase(b.getInt32(opCode), bb);
      llvm::IRBuilder<> ib(bb);
      auto *end64 = ib.CreateAdd(curOff64, ib.getInt64(width));
      ib.CreateCondBr(ib.CreateICmpULE(end64, totalLen64), okB, slowB, hotWeights);

      ib.SetInsertPoint(okB);
      auto *li = ib.CreateLoad(memTy, ib.CreateInBoundsGEP(i8Ty, dataPtr, curOff64));
      li->setAlignment(llvm::Align(1));
      tagScope(li, asPay, naPay);
      stScoped(ib, ib.CreateTrunc(end64, i32Ty), offFieldPtr, asCurOff, naCurOff);
      llvm::Value *val = li;
      if (isBigEnd) {
        if (width == 2) val = ib.CreateCall(bswap16, {val});
        else if (width == 4) val = ib.CreateCall(bswap32, {val});
        else if (width == 8) val = ib.CreateCall(bswap64, {val});
      }
      llvm::Value *hi = nullptr;
      if (isFloat32) {
        auto *fv = ib.CreateBitCast(val, f32Ty);
        auto *clean32 = ib.CreateSelect(ib.CreateFCmpUNO(fv, fv), ib.getInt32(0x7fc00000u), val);
        hi = ib.CreateZExt(clean32, i64Ty);
      } else if (isFloat64) {
        auto *dv = ib.CreateBitCast(val, f64Ty);
        hi = ib.CreateSelect(ib.CreateFCmpUNO(dv, dv), ib.getInt64(0x7ff8000000000000ULL), val);
      } else if (isSignedSub32) {
        hi = ib.CreateZExt(ib.CreateSExt(val, i32Ty), i64Ty);
      } else if (width == 8) {
        hi = val;
      } else {
        hi = ib.CreateZExt(val, i64Ty);
      }
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(retTag), hi));
    };
    addReadCase(3, 1, i8Ty, 11, false, false, false, false);   // READ_U8
    addReadCase(4, 1, i8Ty, 3, false, true, false, false);     // READ_I8
    addReadCase(5, 2, i16Ty, 11, false, false, false, false);  // READ_U16_LE
    addReadCase(6, 2, i16Ty, 11, true, false, false, false);   // READ_U16_BE
    addReadCase(7, 2, i16Ty, 3, false, true, false, false);    // READ_I16_LE
    addReadCase(8, 2, i16Ty, 3, true, true, false, false);     // READ_I16_BE
    addReadCase(9, 4, i32Ty, 3, false, false, false, false);   // READ_I32_LE
    addReadCase(10, 4, i32Ty, 3, true, false, false, false);   // READ_I32_BE
    addReadCase(11, 4, i32Ty, 11, false, false, false, false); // READ_U32_LE
    addReadCase(12, 4, i32Ty, 11, true, false, false, false);  // READ_U32_BE
    addReadCase(13, 8, i64Ty, 10, false, false, false, false); // READ_I64_LE
    addReadCase(14, 8, i64Ty, 10, true, false, false, false);  // READ_I64_BE
    addReadCase(15, 8, i64Ty, 12, false, false, false, false); // READ_U64_LE
    addReadCase(16, 8, i64Ty, 12, true, false, false, false);  // READ_U64_BE
    addReadCase(17, 4, i32Ty, 13, false, false, true, false);  // READ_F32_LE
    addReadCase(18, 4, i32Ty, 13, true, false, true, false);   // READ_F32_BE
    addReadCase(19, 8, i64Ty, 4, false, false, false, true);   // READ_F64_LE
    addReadCase(20, 8, i64Ty, 4, true, false, false, true);    // READ_F64_BE

    // 21..38: Fixed-width WRITE ops
    auto addWriteCase = [&](int32_t opCode, uint32_t width, llvm::Type *memTy,
                            bool isBigEnd, int mode /*0=int32, 1=int64, 2=f32, 3=f64*/) {
      auto *bb = llvm::BasicBlock::Create(ctx, "bo.w." + std::to_string(opCode), w);
      auto *okB = llvm::BasicBlock::Create(ctx, "bo.w.ok." + std::to_string(opCode), w);
      opSw->addCase(b.getInt32(opCode), bb);
      llvm::IRBuilder<> ib(bb);
      auto *end64 = ib.CreateAdd(curOff64, ib.getInt64(width));
      llvm::Value *tagOk = nullptr;
      if (mode == 0 || mode == 1) tagOk = isAnyIntTag(ib, aTag);
      else if (mode == 2) tagOk = ib.CreateICmpEQ(aTag, ib.getInt16(13));
      else tagOk = ib.CreateICmpEQ(aTag, ib.getInt16(4));
      ib.CreateCondBr(ib.CreateAnd(tagOk, ib.CreateICmpULE(end64, totalLen64)), okB, slowB, hotWeights);

      ib.SetInsertPoint(okB);
      llvm::Value *val = nullptr;
      if (mode == 0) {
        val = ib.CreateTrunc(aPay, memTy);
      } else if (mode == 1) {
        auto *lo32 = ib.CreateTrunc(aPay, i32Ty);
        auto *sext64 = ib.CreateSExt(lo32, i64Ty);
        auto *zext64 = ib.CreateZExt(lo32, i64Ty);
        auto *from32 = ib.CreateSelect(ib.CreateICmpEQ(aTag, ib.getInt16(3)), sext64, zext64);
        auto *is64 = ib.CreateOr(ib.CreateICmpEQ(aTag, ib.getInt16(10)), ib.CreateICmpEQ(aTag, ib.getInt16(12)));
        val = ib.CreateSelect(is64, aPay, from32);
      } else if (mode == 2) {
        auto *bits32 = ib.CreateTrunc(aPay, i32Ty);
        auto *fv = ib.CreateBitCast(bits32, f32Ty);
        val = ib.CreateSelect(ib.CreateFCmpUNO(fv, fv), ib.getInt32(0x7fc00000u), bits32);
      } else {
        auto *dv = ib.CreateBitCast(aPay, f64Ty);
        val = ib.CreateSelect(ib.CreateFCmpUNO(dv, dv), ib.getInt64(0x7ff8000000000000ULL), aPay);
      }
      if (isBigEnd) {
        if (width == 2) val = ib.CreateCall(bswap16, {val});
        else if (width == 4) val = ib.CreateCall(bswap32, {val});
        else if (width == 8) val = ib.CreateCall(bswap64, {val});
      }
      auto *si = ib.CreateStore(val, ib.CreateInBoundsGEP(i8Ty, dataPtr, curOff64));
      si->setAlignment(llvm::Align(1));
      tagScope(si, asPay, naPay);
      stScoped(ib, ib.CreateTrunc(end64, i32Ty), offFieldPtr, asCurOff, naCurOff);
      ib.CreateRet(makePair(ib, pairTy, ib.getInt64(0), ib.getInt64(0)));
    };
    addWriteCase(21, 1, i8Ty, false, 0);  // WRITE_U8
    addWriteCase(22, 1, i8Ty, false, 0);  // WRITE_I8
    addWriteCase(23, 2, i16Ty, false, 0); // WRITE_U16_LE
    addWriteCase(24, 2, i16Ty, true, 0);  // WRITE_U16_BE
    addWriteCase(25, 2, i16Ty, false, 0); // WRITE_I16_LE
    addWriteCase(26, 2, i16Ty, true, 0);  // WRITE_I16_BE
    addWriteCase(27, 4, i32Ty, false, 0); // WRITE_I32_LE
    addWriteCase(28, 4, i32Ty, true, 0);  // WRITE_I32_BE
    addWriteCase(29, 4, i32Ty, false, 0); // WRITE_U32_LE
    addWriteCase(30, 4, i32Ty, true, 0);  // WRITE_U32_BE
    addWriteCase(31, 8, i64Ty, false, 1); // WRITE_I64_LE
    addWriteCase(32, 8, i64Ty, true, 1);  // WRITE_I64_BE
    addWriteCase(33, 8, i64Ty, false, 1); // WRITE_U64_LE
    addWriteCase(34, 8, i64Ty, true, 1);  // WRITE_U64_BE
    addWriteCase(35, 4, i32Ty, false, 2); // WRITE_F32_LE
    addWriteCase(36, 4, i32Ty, true, 2);  // WRITE_F32_BE
    addWriteCase(37, 8, i64Ty, false, 3); // WRITE_F64_LE
    addWriteCase(38, 8, i64Ty, true, 3);  // WRITE_F64_BE

    b.SetInsertPoint(slowB);
    b.CreateStore(cTag, b.CreateStructGEP(tsfgValTy, cTmp, 0));
    b.CreateStore(b.getInt16(0), b.CreateStructGEP(tsfgValTy, cTmp, 1));
    b.CreateStore(b.getInt32(0), b.CreateStructGEP(tsfgValTy, cTmp, 2));
    b.CreateStore(cPay, b.CreateStructGEP(tsfgValTy, cTmp, 3));
    b.CreateStore(aTag, b.CreateStructGEP(tsfgValTy, aTmp, 0));
    b.CreateStore(b.getInt16(0), b.CreateStructGEP(tsfgValTy, aTmp, 1));
    b.CreateStore(b.getInt32(0), b.CreateStructGEP(tsfgValTy, aTmp, 2));
    b.CreateStore(aPay, b.CreateStructGEP(tsfgValTy, aTmp, 3));
    b.CreateCall(byteOpSlow, {eng, code32, cTmp, aTmp, oTmp});
    auto *sLo = b.CreateLoad(i64Ty, oTmp);
    auto *sHi = b.CreateLoad(i64Ty, gepByteOffset(b, i8Ty, oTmp, 8));
    b.CreateRet(makePair(b, pairTy, sLo, sHi));
    inlineAllCallsToWrapper(orig, w);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 21. __tsfg_noalias_view_ptr(ptr rawPtr, i32 domId, i32 slotSeq) -> ptr
  expandNoAliasViewPtrMarkers(llvmMod);
  if (false) {
    llvm::Function *naFn = nullptr;
    struct MarkerInfo {
      llvm::CallBase *cb;
      int32_t slotSeq;
    };
    std::map<std::pair<llvm::Function *, int32_t>, llvm::SmallVector<MarkerInfo, 8>> groups;
    llvm::SmallVector<llvm::CallBase *, 32> allCalls;
    for (llvm::User *u : naFn->users()) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
        if (cb->getCalledFunction() == naFn && cb->arg_size() == 3) {
          allCalls.push_back(cb);
          auto *domC = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1));
          auto *seqC = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(2));
          if (domC && seqC && cb->getFunction()) {
            groups[{cb->getFunction(), static_cast<int32_t>(domC->getSExtValue())}].push_back(
                {cb, static_cast<int32_t>(seqC->getSExtValue())});
          }
        }
      }
    }
    for (auto &[key, infos] : groups) {
      llvm::MDNode *loopDom = mdb.createAnonymousAliasScopeDomain("__tsfg_bce_view_dom");
      std::map<int32_t, llvm::MDNode *> slotScopes;
      for (const auto &mi : infos) {
        if (!slotScopes.count(mi.slotSeq)) {
          slotScopes[mi.slotSeq] =
              mdb.createAnonymousAliasScope(loopDom, "view_slot_" + std::to_string(mi.slotSeq));
        }
      }
      for (const auto &mi : infos) {
        llvm::MDNode *myScope = slotScopes[mi.slotSeq];
        llvm::MDNode *myAs = llvm::MDNode::get(ctx, {myScope});
        llvm::SmallVector<llvm::Metadata *, 12> naVec = {scFuel, scTrap, scGcCtrl, scGcHdr, scCurOff, scScratchMeta};
        for (const auto &[otherSeq, otherScope] : slotScopes) {
          if (otherSeq != mi.slotSeq) naVec.push_back(otherScope);
        }
        llvm::MDNode *myNa = llvm::MDNode::get(ctx, naVec);

        llvm::SmallVector<llvm::Value *, 16> worklist = {mi.cb};
        std::set<llvm::Value *> visited = {mi.cb};
        auto mergeMD = [&](llvm::MDNode *a, llvm::MDNode *bNode) -> llvm::MDNode * {
          if (!a) return bNode;
          if (!bNode) return a;
          llvm::SmallVector<llvm::Metadata *, 16> ops(a->op_begin(), a->op_end());
          for (const llvm::MDOperand &op : bNode->operands()) ops.push_back(op.get());
          return llvm::MDNode::get(ctx, ops);
        };
        while (!worklist.empty()) {
          llvm::Value *cur = worklist.pop_back_val();
          for (llvm::User *usr : cur->users()) {
            if (auto *li = llvm::dyn_cast<llvm::LoadInst>(usr)) {
              if (li->getPointerOperand() == cur) {
                li->setMetadata(llvm::LLVMContext::MD_alias_scope,
                                mergeMD(li->getMetadata(llvm::LLVMContext::MD_alias_scope), myAs));
                li->setMetadata(llvm::LLVMContext::MD_noalias,
                                mergeMD(li->getMetadata(llvm::LLVMContext::MD_noalias), myNa));
              }
            } else if (auto *si = llvm::dyn_cast<llvm::StoreInst>(usr)) {
              if (si->getPointerOperand() == cur) {
                si->setMetadata(llvm::LLVMContext::MD_alias_scope,
                                mergeMD(si->getMetadata(llvm::LLVMContext::MD_alias_scope), myAs));
                si->setMetadata(llvm::LLVMContext::MD_noalias,
                                mergeMD(si->getMetadata(llvm::LLVMContext::MD_noalias), myNa));
              }
            } else if (llvm::isa<llvm::GetElementPtrInst>(usr) ||
                       llvm::isa<llvm::BitCastInst>(usr) ||
                       llvm::isa<llvm::AddrSpaceCastInst>(usr) ||
                       llvm::isa<llvm::PHINode>(usr) ||
                       llvm::isa<llvm::SelectInst>(usr)) {
              if (visited.insert(usr).second) worklist.push_back(usr);
            }
          }
        }
      }
    }
    for (llvm::CallBase *cb : allCalls) {
      cb->replaceAllUsesWith(cb->getArgOperand(0));
      cb->eraseFromParent();
    }
    if (naFn->use_empty()) naFn->eraseFromParent();
  }


  // Helper: SplitMix64 `values.hashU64(v)` matching `runtime/core/values.zig:203` bit-for-bit!
  auto emitHashU64 = [&](llvm::IRBuilder<> &b, llvm::Value *v64) -> llvm::Value * {
    llvm::Value *x = b.CreateXor(v64, b.getInt64(0x9e3779b97f4a7c15ULL));
    x = b.CreateMul(b.CreateXor(x, b.CreateLShr(x, b.getInt64(30))), b.getInt64(0xbf58476d1ce4e5b9ULL));
    x = b.CreateMul(b.CreateXor(x, b.CreateLShr(x, b.getInt64(27))), b.getInt64(0x94d049bb133111ebULL));
    return b.CreateXor(x, b.CreateLShr(x, b.getInt64(31)));
  };

  auto emitHashI32Key = [&](llvm::IRBuilder<> &b, llvm::Value *k32) -> llvm::Value * {
    llvm::Value *f = b.CreateSIToFP(k32, f64Ty);
    llvm::Value *fb = b.CreateBitCast(f, i64Ty);
    llvm::Value *norm = b.CreateSelect(b.CreateICmpEQ(k32, b.getInt32(0)), b.getInt64(0), fb);
    return emitHashU64(b, b.CreateXor(norm, b.getInt64(0x1111222233334444ULL)));
  };

  // 20a. __tsfg_rt_str_strict_check(ptr eng, ptr sobj) -> void
  if (auto *orig = llvmMod.getFunction("__tsfg_rt_str_strict_check");
      orig && orig->isDeclaration() && !orig->use_empty()) {
    llvm::Function *slowFn = llvmMod.getFunction("tsfg_rt_string_to_strict_view");
    if (!slowFn) {
      auto *slowTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy, ptrTy}, false);
      slowFn = llvm::Function::Create(slowTy, llvm::GlobalValue::ExternalLinkage,
                                      "tsfg_rt_string_to_strict_view", &llvmMod);
    }
    auto *coldStrChk = llvm::Function::Create(
        llvm::FunctionType::get(voidTy, {ptrTy, ptrTy}, false),
        llvm::GlobalValue::InternalLinkage, "__tsfg_cold_str_strict_check", &llvmMod);
    stampFastInlineHelperAttrs(coldStrChk, targetCpu, defaultFeatures);
    coldStrChk->removeFnAttr(llvm::Attribute::AlwaysInline);
    coldStrChk->addFnAttr(llvm::Attribute::NoInline);
    coldStrChk->addFnAttr(llvm::Attribute::Cold);
    {
      auto *cb = llvm::BasicBlock::Create(ctx, "entry", coldStrChk);
      llvm::IRBuilder<> cbld(cb);
      auto *svTmp = cbld.CreateAlloca(tsfgValTy);
      svTmp->setAlignment(llvm::Align(8));
      cbld.CreateCall(slowFn, {coldStrChk->getArg(0), coldStrChk->getArg(1), svTmp});
      cbld.CreateRetVoid();
    }
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_str_strict_check", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sobj = w->getArg(1);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(sobj, nullPtr), b.CreateICmpEQ(tc, b.getInt32(0))),
                   chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, sobj, 104), asGcHdr, naGcHdr);
    kind->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sobj, 56), asGcHdr, naGcHdr);
    blen->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *u16raw = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, sobj, 96), asGcHdr, naGcHdr);
    u16raw->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *u16len = b.CreateZExt(u16raw, i64Ty);
    auto *utf8Flag = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, sobj, 100), asGcHdr, naGcHdr);
    auto *isValid = b.CreateAnd(
        b.CreateICmpEQ(kind, b.getInt8(3)),
        b.CreateOr(b.CreateICmpEQ(blen, u16len), b.CreateICmpEQ(utf8Flag, b.getInt32(1))));
    b.CreateCondBr(isValid, okB, slowB, hotWeights);
    b.SetInsertPoint(okB);
    b.CreateRetVoid();
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(coldStrChk, {eng, sobj});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineConstantArgCallsSpecialized(orig, w, 1);
    if (orig->use_empty()) orig->eraseFromParent();
  }

  // 20b. tsfg_rt_string_view_byte_len(ptr eng, ptr sobj) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_string_view_byte_len");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 2) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_sv_byte_len", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sobj = w->getArg(1);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(sobj, llvm::ConstantPointerNull::get(ptrTy)),
                               b.CreateICmpEQ(tc, b.getInt32(0))),
                   chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, sobj, 104), asGcHdr, naGcHdr);
    kind->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(3)), fastB, slowB, hotWeights);
    b.SetInsertPoint(fastB);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sobj, 56), asGcHdr, naGcHdr);
    blen->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    b.CreateRet(b.CreateTrunc(blen, i32Ty));
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, sobj});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
  }

  // 20c. tsfg_rt_string_view_byte_at(ptr eng, ptr sobj, i32 idx) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_string_view_byte_at");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 3) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_sv_byte_at", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sobj = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(sobj, llvm::ConstantPointerNull::get(ptrTy)),
                               b.CreateICmpEQ(tc, b.getInt32(0))),
                   chkB, slowB, hotWeights);
    auto *lenB = llvm::BasicBlock::Create(ctx, "len", w);
    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, sobj, 104), asGcHdr, naGcHdr);
    kind->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(3)), lenB, slowB, hotWeights);
    b.SetInsertPoint(lenB);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sobj, 56), asGcHdr, naGcHdr);
    blen->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *idx64 = b.CreateSExt(idx32, i64Ty);
    b.CreateCondBr(b.CreateICmpULT(idx64, blen), fastB, slowB, hotWeights);
    b.SetInsertPoint(fastB);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sobj, 48), asGcHdr, naGcHdr);
    bptr->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *byteVal = ldScoped(b, i8Ty, b.CreateInBoundsGEP(i8Ty, bptr, idx64), asPay, naPay);
    byteVal->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    b.CreateRet(b.CreateZExt(byteVal, i32Ty));
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, sobj, idx32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
  }

  // 20d. tsfg_rt_string_char_code_at(ptr eng, ptr sobj, i32 idx) -> i32 (O(1) ASCII fast-path)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_string_char_code_at");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 3) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_str_char_code_at", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
    auto *lenB = llvm::BasicBlock::Create(ctx, "len", w);
    auto *fastB = llvm::BasicBlock::Create(ctx, "fast", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *sobj = w->getArg(1);
    llvm::Value *idx32 = w->getArg(2);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(sobj, llvm::ConstantPointerNull::get(ptrTy)),
                               b.CreateICmpEQ(tc, b.getInt32(0))),
                   chkB, slowB, hotWeights);
    b.SetInsertPoint(chkB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, sobj, 104), asGcHdr, naGcHdr);
    kind->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(3)), lenB, slowB, hotWeights);
    b.SetInsertPoint(lenB);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, sobj, 56), asGcHdr, naGcHdr);
    blen->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *u16len = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, sobj, 96), asGcHdr, naGcHdr);
    u16len->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *idx64 = b.CreateZExt(idx32, i64Ty);
    auto *asciiAndInBounds = b.CreateAnd(
        b.CreateICmpEQ(blen, b.CreateZExt(u16len, i64Ty)),
        b.CreateICmpULT(idx64, blen));
    b.CreateCondBr(asciiAndInBounds, fastB, slowB, hotWeights);
    b.SetInsertPoint(fastB);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, sobj, 48), asGcHdr, naGcHdr);
    bptr->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    auto *byteVal = ldScoped(b, i8Ty, b.CreateInBoundsGEP(i8Ty, bptr, idx64), asPay, naPay);
    byteVal->setMetadata(llvm::LLVMContext::MD_invariant_load, invLoadMD);
    b.CreateRet(b.CreateZExt(byteVal, i32Ty));
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, sobj, idx32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
  }

  // SwissTable 8-bit h2 fingerprint helper matching `collection-ops.zig:h2FromHash` (`1..254`, never 0 or 0xFF)
  auto emitSwissH2U32 = [&](llvm::IRBuilder<> &b, llvm::Value *fullHash64) -> llvm::Value * {
    auto *raw8 = b.CreateTrunc(b.CreateLShr(fullHash64, b.getInt64(56)), i8Ty);
    auto *nz8 = b.CreateSelect(b.CreateICmpEQ(raw8, b.getInt8(0)), b.getInt8(1), raw8);
    auto *h2_8 = b.CreateSelect(b.CreateICmpEQ(nz8, b.getInt8(-1)), b.getInt8(static_cast<int8_t>(0xFE)), nz8);
    return b.CreateZExt(h2_8, i32Ty);
  };

  // Multi-probe linear SwissTable lookup matching `collection-ops.zig` (`h2` pre-filter skips EMPTY/TOMB/mismatches).
  // Branches to `foundB` (returning `slot64`), `missB`, or `slowB` (only on `isI32` non-i32 slot collision).
  auto emitSwissLookupLoop = [&](llvm::Function *w, llvm::IRBuilder<> &b,
                                 llvm::BasicBlock *predB, llvm::Value *bptr, llvm::Value *sptr,
                                 llvm::Value *bcount, llvm::Value *fullHash,
                                 bool isI32, llvm::Value *expectedTag16, llvm::Value *expectedKey,
                                 unsigned strideShift,
                                 llvm::BasicBlock *missB, llvm::BasicBlock *slowB,
                                 llvm::BasicBlock *&outFoundB) -> llvm::Value * {
    auto *mask = b.CreateSub(bcount, b.getInt64(1));
    auto *h0 = b.CreateAnd(fullHash, mask);
    auto *targetH2 = emitSwissH2U32(b, fullHash);
    auto *loopHdr = llvm::BasicBlock::Create(ctx, "sw.hdr", w);
    auto *loopOcc = llvm::BasicBlock::Create(ctx, "sw.occ", w);
    auto *loopChk = llvm::BasicBlock::Create(ctx, "sw.chk", w);
    auto *loopCont = llvm::BasicBlock::Create(ctx, "sw.cont", w);
    outFoundB = llvm::BasicBlock::Create(ctx, "found", w);

    b.CreateBr(loopHdr);
    b.SetInsertPoint(loopHdr);
    auto *idxPhi = b.CreatePHI(i64Ty, 2, "sw.idx");
    auto *probesPhi = b.CreatePHI(i64Ty, 2, "sw.probes");
    idxPhi->addIncoming(h0, predB);
    probesPhi->addIncoming(b.getInt64(0), predB);
    auto *bval = ldScoped(b, i32Ty, b.CreateInBoundsGEP(i32Ty, bptr, idxPhi), asPay, naPay);
    b.CreateCondBr(b.CreateICmpEQ(bval, b.getInt32(0)), missB, loopOcc);

    b.SetInsertPoint(loopOcc);
    // `BUCKET_TOMB` has top byte `0xFF`, which never equals `targetH2` (`1..254`).
    auto *h2Match = b.CreateICmpEQ(b.CreateLShr(bval, b.getInt32(24)), targetH2);
    b.CreateCondBr(h2Match, loopChk, loopCont);

    b.SetInsertPoint(loopChk);
    auto *slot64 = b.CreateZExt(b.CreateSub(b.CreateAnd(bval, b.getInt32(0x00FFFFFF)), b.getInt32(1)), i64Ty);
    auto *sOff = b.CreateShl(slot64, b.getInt64(strideShift));
    auto *kMeta = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, sOff), asPay, naPay);
    auto *kPay = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(sOff, b.getInt64(1))), asPay, naPay);
    auto *kTag16 = b.CreateTrunc(kMeta, i16Ty);
    if (isI32) {
      auto *chkValB = llvm::BasicBlock::Create(ctx, "sw.i32", w);
      b.CreateCondBr(b.CreateICmpEQ(kTag16, b.getInt16(3)), chkValB, slowB, hotWeights);
      b.SetInsertPoint(chkValB);
      b.CreateCondBr(b.CreateICmpEQ(b.CreateTrunc(kPay, i32Ty), expectedKey), outFoundB, loopCont, hotWeights);
    } else {
      auto *match = b.CreateAnd(b.CreateICmpEQ(kTag16, expectedTag16), b.CreateICmpEQ(kPay, expectedKey));
      b.CreateCondBr(match, outFoundB, loopCont, hotWeights);
    }

    b.SetInsertPoint(loopCont);
    auto *nextProbes = b.CreateAdd(probesPhi, b.getInt64(1));
    auto *nextIdx = b.CreateAnd(b.CreateAdd(idxPhi, b.getInt64(1)), mask);
    idxPhi->addIncoming(nextIdx, loopCont);
    probesPhi->addIncoming(nextProbes, loopCont);
    b.CreateCondBr(b.CreateICmpULT(nextProbes, bcount), loopHdr, missB);
    return slot64;
  };

  struct SwissProbeInsertRes {
    llvm::Value *hitSlot64 = nullptr;
    llvm::Value *insIdx = nullptr;
    llvm::Value *hasTomb = nullptr;
    llvm::Value *h2Shift = nullptr;
  };

  // Multi-probe linear SwissTable probe for insert/update matching `collection-ops.zig` (`firstTomb` reuse).
  // Leaves builder positioned nowhere; wires `outHitB` and `outInsChkB` (plus `slowB` on non-i32 key or full w/o tomb).
  auto emitSwissProbeInsertLoop = [&](llvm::Function *w, llvm::IRBuilder<> &b,
                                      llvm::BasicBlock *predB, llvm::Value *bptr, llvm::Value *sptr,
                                      llvm::Value *bcount, llvm::Value *fullHash,
                                      bool isI32, llvm::Value *expectedTag16, llvm::Value *expectedKey,
                                      unsigned strideShift,
                                      llvm::BasicBlock *outHitB, llvm::BasicBlock *outInsChkB,
                                      llvm::BasicBlock *slowB) -> SwissProbeInsertRes {
    SwissProbeInsertRes res;
    auto *mask = b.CreateSub(bcount, b.getInt64(1));
    auto *h0 = b.CreateAnd(fullHash, mask);
    auto *targetH2 = emitSwissH2U32(b, fullHash);
    res.h2Shift = b.CreateShl(targetH2, b.getInt32(24));
    auto *noTomb = b.getInt64(UINT64_MAX);

    auto *loopHdr = llvm::BasicBlock::Create(ctx, "swi.hdr", w);
    auto *loopNonEmpty = llvm::BasicBlock::Create(ctx, "swi.ne", w);
    auto *loopChk = llvm::BasicBlock::Create(ctx, "swi.chk", w);
    auto *loopCont = llvm::BasicBlock::Create(ctx, "swi.cont", w);
    auto *doneEmpty = llvm::BasicBlock::Create(ctx, "swi.empty", w);
    auto *doneFull = llvm::BasicBlock::Create(ctx, "swi.full", w);

    b.CreateBr(loopHdr);
    b.SetInsertPoint(loopHdr);
    auto *idxPhi = b.CreatePHI(i64Ty, 2, "swi.idx");
    auto *probesPhi = b.CreatePHI(i64Ty, 2, "swi.probes");
    auto *tombPhi = b.CreatePHI(i64Ty, 2, "swi.tomb");
    idxPhi->addIncoming(h0, predB);
    probesPhi->addIncoming(b.getInt64(0), predB);
    tombPhi->addIncoming(noTomb, predB);
    auto *bval = ldScoped(b, i32Ty, b.CreateInBoundsGEP(i32Ty, bptr, idxPhi), asPay, naPay);
    b.CreateCondBr(b.CreateICmpEQ(bval, b.getInt32(0)), doneEmpty, loopNonEmpty);

    b.SetInsertPoint(loopNonEmpty);
    auto *isTomb = b.CreateICmpEQ(bval, b.getInt32(-1));
    auto *recordTomb = b.CreateAnd(isTomb, b.CreateICmpEQ(tombPhi, noTomb));
    auto *nextTomb = b.CreateSelect(recordTomb, idxPhi, tombPhi);
    auto *h2Match = b.CreateICmpEQ(b.CreateLShr(bval, b.getInt32(24)), targetH2);
    b.CreateCondBr(h2Match, loopChk, loopCont);

    b.SetInsertPoint(loopChk);
    res.hitSlot64 = b.CreateZExt(b.CreateSub(b.CreateAnd(bval, b.getInt32(0x00FFFFFF)), b.getInt32(1)), i64Ty);
    auto *sOff = b.CreateShl(res.hitSlot64, b.getInt64(strideShift));
    auto *kMeta = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, sOff), asPay, naPay);
    auto *kPay = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(sOff, b.getInt64(1))), asPay, naPay);
    auto *kTag16 = b.CreateTrunc(kMeta, i16Ty);
    if (isI32) {
      auto *chkValB = llvm::BasicBlock::Create(ctx, "swi.i32", w);
      b.CreateCondBr(b.CreateICmpEQ(kTag16, b.getInt16(3)), chkValB, slowB, hotWeights);
      b.SetInsertPoint(chkValB);
      b.CreateCondBr(b.CreateICmpEQ(b.CreateTrunc(kPay, i32Ty), expectedKey), outHitB, loopCont, hotWeights);
    } else {
      auto *match = b.CreateAnd(b.CreateICmpEQ(kTag16, expectedTag16), b.CreateICmpEQ(kPay, expectedKey));
      b.CreateCondBr(match, outHitB, loopCont, hotWeights);
    }

    b.SetInsertPoint(loopCont);
    auto *nextProbes = b.CreateAdd(probesPhi, b.getInt64(1));
    auto *nextIdx = b.CreateAnd(b.CreateAdd(idxPhi, b.getInt64(1)), mask);
    idxPhi->addIncoming(nextIdx, loopCont);
    probesPhi->addIncoming(nextProbes, loopCont);
    tombPhi->addIncoming(nextTomb, loopCont);
    b.CreateCondBr(b.CreateICmpULT(nextProbes, bcount), loopHdr, doneFull);

    b.SetInsertPoint(doneEmpty);
    auto *hasTombE = b.CreateICmpNE(tombPhi, noTomb);
    auto *insIdxE = b.CreateSelect(hasTombE, tombPhi, idxPhi);
    b.CreateBr(outInsChkB);

    b.SetInsertPoint(doneFull);
    b.CreateCondBr(b.CreateICmpNE(nextTomb, noTomb), outInsChkB, slowB, hotWeights);

    b.SetInsertPoint(outInsChkB);
    auto *insIdxPhi = b.CreatePHI(i64Ty, 2, "swi.ins_idx");
    insIdxPhi->addIncoming(insIdxE, doneEmpty);
    insIdxPhi->addIncoming(nextTomb, doneFull);
    auto *hasTombPhi = b.CreatePHI(b.getInt1Ty(), 2, "swi.has_tomb");
    hasTombPhi->addIncoming(hasTombE, doneEmpty);
    hasTombPhi->addIncoming(b.getTrue(), doneFull);
    res.insIdx = insIdxPhi;
    res.hasTomb = hasTombPhi;
    return res;
  };

  // 21a. tsfg_rt_map_get_i32(ptr eng, ptr map, i32 key) -> {i64, i64}
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeSretOrig("tsfg_rt_map_get_i32", {ptrTy, ptrTy, i32Ty}, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_map_get_i32", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *emptyB = llvm::BasicBlock::Create(ctx, "empty", w);
    auto *hitB = llvm::BasicBlock::Create(ctx, "hit", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *m = w->getArg(1);
    llvm::Value *k32 = w->getArg(2);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(m, llvm::ConstantPointerNull::get(ptrTy)),
                               b.CreateICmpEQ(tc, b.getInt32(0))),
                   hdrB, slowB, hotWeights);
    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    auto *liveSz = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, m, 96), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(5)),
                               b.CreateAnd(b.CreateICmpUGT(bcount, b.getInt64(0)),
                                           b.CreateICmpNE(liveSz, b.getInt32(0)))),
                   probeB, emptyB, hotWeights);
    b.SetInsertPoint(emptyB);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(5)), hitB, slowB, hotWeights);

    b.SetInsertPoint(probeB);
    auto *fullHash = emitHashI32Key(b, k32);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 16), asGcHdr, naGcHdr);
    llvm::BasicBlock *foundB = nullptr;
    auto *slot64 = emitSwissLookupLoop(w, b, probeB, bptr, sptr, bcount, fullHash,
                                       true, b.getInt16(3), k32, 2, hitB, slowB, foundB);

    b.SetInsertPoint(foundB);
    auto *s4 = b.CreateShl(slot64, b.getInt64(2));
    auto *vMeta = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(2))), asPay, naPay);
    auto *vPay = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(3))), asPay, naPay);
    auto *vTag16 = b.CreateTrunc(vMeta, i16Ty);
    auto *isRef = emitIsManagedTag16(b, vTag16);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 32), asGcHdr, naGcHdr);
    auto *refObj = ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, b.CreateOr(b.CreateShl(slot64, b.getInt64(1)), b.getInt64(1))), asPay, naPay);
    auto *finalPay = b.CreateSelect(isRef, b.CreatePtrToInt(refObj, i64Ty), vPay);
    b.CreateRet(makePair(b, pairTy, b.CreateZExt(vTag16, i64Ty), finalPay));

    b.SetInsertPoint(hitB);
    b.CreateRet(makePair(b, pairTy, b.getInt64(0), b.getInt64(0)));

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(slowOut, {eng, m, k32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 21b. tsfg_rt_set_has_i32(ptr eng, ptr set, i32 val) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_set_has_i32");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 3) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_set_has_i32", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *emptyB = llvm::BasicBlock::Create(ctx, "empty", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *ret0B = llvm::BasicBlock::Create(ctx, "ret0", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *s = w->getArg(1);
    llvm::Value *v32 = w->getArg(2);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(s, llvm::ConstantPointerNull::get(ptrTy)),
                               b.CreateICmpEQ(tc, b.getInt32(0))),
                   hdrB, slowB, hotWeights);
    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, s, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    auto *liveSz = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, s, 96), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(6)),
                               b.CreateAnd(b.CreateICmpUGT(bcount, b.getInt64(0)),
                                           b.CreateICmpNE(liveSz, b.getInt32(0)))),
                   probeB, emptyB, hotWeights);
    b.SetInsertPoint(emptyB);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(6)), ret0B, slowB, hotWeights);

    b.SetInsertPoint(probeB);
    auto *fullHash = emitHashI32Key(b, v32);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 16), asGcHdr, naGcHdr);
    llvm::BasicBlock *ret1B = nullptr;
    (void)emitSwissLookupLoop(w, b, probeB, bptr, sptr, bcount, fullHash,
                              true, b.getInt16(3), v32, 1, ret0B, slowB, ret1B);

    b.SetInsertPoint(ret0B);
    b.CreateRet(b.getInt32(0));
    b.SetInsertPoint(ret1B);
    b.CreateRet(b.getInt32(1));
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, s, v32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
  }

  auto emitReadExistingStableId = [&](llvm::IRBuilder<> &b, llvm::Value *obj) -> llvm::Value * {
    auto *w0 = ldScoped(b, i64Ty, obj, asGcHdr, naGcHdr);
    if (!useC8) return w0;
    auto *tagMask = b.getInt64(0xC000000000000000ULL);
    auto *isC8Obj = b.CreateICmpEQ(b.CreateAnd(w0, tagMask), tagMask);
    auto *idBits = b.CreateAnd(w0, b.getInt64(0x3FFFFFFE00000000ULL));
    auto *unassignedOrExt = b.CreateOr(
        b.CreateICmpEQ(idBits, b.getInt64(0)),
        b.CreateICmpEQ(idBits, b.getInt64(0x3FFFFFFE00000000ULL)));
    auto *c8Id = b.CreateSelect(unassignedOrExt, b.getInt64(0), b.CreateOr(tagMask, idBits));
    return b.CreateSelect(isC8Obj, c8Id, w0);
  };

  // 21c. tsfg_rt_map_get_ref(ptr eng, ptr map, i32 ktag, ptr kobj) -> {i64, i64}
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeSretOrig("tsfg_rt_map_get_ref", {ptrTy, ptrTy, i32Ty, ptrTy}, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_map_get_ref", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *emptyB = llvm::BasicBlock::Create(ctx, "empty", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *retUndefB = llvm::BasicBlock::Create(ctx, "ret.undef", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *m = w->getArg(1);
    llvm::Value *kTag32 = w->getArg(2);
    llvm::Value *kObj = w->getArg(3);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *ok0 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(m, nullPtr), b.CreateICmpNE(kObj, nullPtr)),
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(kTag32, b.getInt32(9))));
    b.CreateCondBr(ok0, hdrB, slowB, hotWeights);

    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    auto *liveSz = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, m, 96), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(5)),
                               b.CreateAnd(b.CreateICmpUGT(bcount, b.getInt64(0)),
                                           b.CreateICmpNE(liveSz, b.getInt32(0)))),
                   probeB, emptyB, hotWeights);
    b.SetInsertPoint(emptyB);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(5)), retUndefB, slowB, hotWeights);

    auto *probeHashB = llvm::BasicBlock::Create(ctx, "probe.h", w);
    b.SetInsertPoint(probeB);
    auto *targetId = emitReadExistingStableId(b, kObj);
    if (useC8) {
      auto *isSentinel = b.CreateICmpEQ(
          b.CreateAnd(ldScoped(b, i64Ty, kObj, asGcHdr, naGcHdr), b.getInt64(0xFFFFFFFF00000000ULL)),
          b.getInt64(0xFFFFFFFE00000000ULL));
      auto *unassignedB = llvm::BasicBlock::Create(ctx, "probe.unass", w);
      b.CreateCondBr(b.CreateICmpEQ(targetId, b.getInt64(0)), unassignedB, probeHashB, hotWeights);
      b.SetInsertPoint(unassignedB);
      b.CreateCondBr(isSentinel, slowB, retUndefB);
    } else {
      b.CreateBr(probeHashB);
    }
    b.SetInsertPoint(probeHashB);
    auto *kTag16 = b.CreateTrunc(kTag32, i16Ty);
    auto *rawKey = b.CreateXor(targetId, b.CreateShl(b.CreateZExt(kTag16, i64Ty), b.getInt64(56)));
    auto *fullHash = emitHashU64(b, rawKey);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 16), asGcHdr, naGcHdr);
    llvm::BasicBlock *foundB = nullptr;
    auto *slot64 = emitSwissLookupLoop(w, b, probeHashB, bptr, sptr, bcount, fullHash,
                                       false, kTag16, targetId, 2, retUndefB, slowB, foundB);

    b.SetInsertPoint(foundB);
    auto *s4 = b.CreateShl(slot64, b.getInt64(2));
    auto *vMeta = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(2))), asPay, naPay);
    auto *vPay = ldScoped(b, i64Ty, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(3))), asPay, naPay);
    auto *vTag16 = b.CreateTrunc(vMeta, i16Ty);
    auto *isRef = emitIsManagedTag16(b, vTag16);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 32), asGcHdr, naGcHdr);
    auto *refObj = ldScoped(b, ptrTy, b.CreateInBoundsGEP(ptrTy, eptr, b.CreateOr(b.CreateShl(slot64, b.getInt64(1)), b.getInt64(1))), asPay, naPay);
    auto *finalPay = b.CreateSelect(isRef, b.CreatePtrToInt(refObj, i64Ty), vPay);
    b.CreateRet(makePair(b, pairTy, b.CreateZExt(vTag16, i64Ty), finalPay));

    b.SetInsertPoint(retUndefB);
    b.CreateRet(makePair(b, pairTy, b.getInt64(0), b.getInt64(0)));

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(slowOut, {eng, m, kTag32, kObj});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 21d. tsfg_rt_set_has_ref(ptr eng, ptr set, i32 vtag, ptr vobj) -> i32
  if (auto *orig = llvmMod.getFunction("tsfg_rt_set_has_ref");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 4) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_set_has_ref", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *emptyB = llvm::BasicBlock::Create(ctx, "empty", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *ret0B = llvm::BasicBlock::Create(ctx, "ret0", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *s = w->getArg(1);
    llvm::Value *vTag32 = w->getArg(2);
    llvm::Value *vObj = w->getArg(3);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *ok0 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(s, nullPtr), b.CreateICmpNE(vObj, nullPtr)),
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(vTag32, b.getInt32(9))));
    b.CreateCondBr(ok0, hdrB, slowB, hotWeights);

    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, s, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    auto *liveSz = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, s, 96), asGcHdr, naGcHdr);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(6)),
                               b.CreateAnd(b.CreateICmpUGT(bcount, b.getInt64(0)),
                                           b.CreateICmpNE(liveSz, b.getInt32(0)))),
                   probeB, emptyB, hotWeights);
    b.SetInsertPoint(emptyB);
    b.CreateCondBr(b.CreateICmpEQ(kind, b.getInt8(6)), ret0B, slowB, hotWeights);

    auto *probeHashB = llvm::BasicBlock::Create(ctx, "probe.h", w);
    b.SetInsertPoint(probeB);
    auto *targetId = emitReadExistingStableId(b, vObj);
    if (useC8) {
      auto *isSentinel = b.CreateICmpEQ(
          b.CreateAnd(ldScoped(b, i64Ty, vObj, asGcHdr, naGcHdr), b.getInt64(0xFFFFFFFF00000000ULL)),
          b.getInt64(0xFFFFFFFE00000000ULL));
      auto *unassignedB = llvm::BasicBlock::Create(ctx, "probe.unass", w);
      b.CreateCondBr(b.CreateICmpEQ(targetId, b.getInt64(0)), unassignedB, probeHashB, hotWeights);
      b.SetInsertPoint(unassignedB);
      b.CreateCondBr(isSentinel, slowB, ret0B);
    } else {
      b.CreateBr(probeHashB);
    }
    b.SetInsertPoint(probeHashB);
    auto *vTag16 = b.CreateTrunc(vTag32, i16Ty);
    auto *rawKey = b.CreateXor(targetId, b.CreateShl(b.CreateZExt(vTag16, i64Ty), b.getInt64(56)));
    auto *fullHash = emitHashU64(b, rawKey);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 16), asGcHdr, naGcHdr);
    llvm::BasicBlock *ret1B = nullptr;
    (void)emitSwissLookupLoop(w, b, probeHashB, bptr, sptr, bcount, fullHash,
                              false, vTag16, targetId, 1, ret0B, slowB, ret1B);

    b.SetInsertPoint(ret0B);
    b.CreateRet(b.getInt32(0));
    b.SetInsertPoint(ret1B);
    b.CreateRet(b.getInt32(1));
    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, s, vTag32, vObj});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
    }
    inlineAllCallsToWrapper(orig, w);
  }

  // 21e. tsfg_rt_set_add_ref(ptr eng, ptr set, i32 vtag, ptr vobj) -> void (T6-5 Inline SwissTable Ref Set Add!)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_set_add_ref");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 4) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_set_add_ref", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *insChkB = llvm::BasicBlock::Create(ctx, "ins.chk", w);
    auto *insDoB = llvm::BasicBlock::Create(ctx, "ins.do", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *s = w->getArg(1);
    llvm::Value *vTag32 = w->getArg(2);
    llvm::Value *vObj = w->getArg(3);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *vTag16 = b.CreateTrunc(vTag32, i16Ty);
    auto *ok0 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(s, nullPtr), b.CreateICmpNE(vObj, nullPtr)),
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                    b.CreateAnd(b.CreateICmpNE(vTag32, b.getInt32(9)), emitIsManagedTag16(b, vTag16))));
    b.CreateCondBr(ok0, hdrB, slowB, hotWeights);

    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, s, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(6)), b.CreateICmpUGT(bcount, b.getInt64(0))),
                   probeB, slowB, hotWeights);

    auto *probeHashB = llvm::BasicBlock::Create(ctx, "probe.h", w);
    b.SetInsertPoint(probeB);
    auto *targetId = emitReadExistingStableId(b, vObj);
    b.CreateCondBr(b.CreateICmpNE(targetId, b.getInt64(0)), probeHashB, slowB, hotWeights);
    b.SetInsertPoint(probeHashB);
    auto *rawKey = b.CreateXor(targetId, b.CreateShl(b.CreateZExt(vTag16, i64Ty), b.getInt64(56)));
    auto *fullHash = emitHashU64(b, rawKey);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 16), asGcHdr, naGcHdr);
    auto probe = emitSwissProbeInsertLoop(w, b, probeHashB, bptr, sptr, bcount, fullHash,
                                          false, vTag16, targetId, 1, doneB, insChkB, slowB);

    auto *live32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, s, 96), asGcHdr, naGcHdr);
    auto *used32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, s, 100), asGcHdr, naGcHdr);
    auto *tombs64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 64), asGcHdr, naGcHdr);
    auto *cap64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 40), asGcHdr, naGcHdr);
    auto *used64 = b.CreateZExt(used32, i64Ty);
    auto *loadLhs = b.CreateMul(b.CreateAdd(b.CreateAdd(b.CreateZExt(live32, i64Ty), tombs64), b.getInt64(1)),
                                b.getInt64(10));
    auto *loadRhs = b.CreateMul(bcount, b.getInt64(7));
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, s, 105), asGcHdr, naGcHdr);
    auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, s, 108), asGcHdr, naGcHdr);
    auto *wbOk = b.CreateAnd(b.CreateICmpEQ(marking, b.getInt8(0)),
                             b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))));
    auto *canIns = b.CreateAnd(wbOk, b.CreateAnd(b.CreateICmpULT(used64, cap64),
                                                 b.CreateICmpULT(loadLhs, loadRhs)));
    b.CreateCondBr(canIns, insDoB, slowB, hotWeights);

    b.SetInsertPoint(insDoB);
    auto *eptrIns = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 32), asGcHdr, naGcHdr);
    auto *u2 = b.CreateShl(used64, b.getInt64(1));
    stScoped(b, b.CreateZExt(vTag16, i64Ty), b.CreateInBoundsGEP(i64Ty, sptr, u2), asPay, naPay);
    stScoped(b, targetId, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(u2, b.getInt64(1))), asPay, naPay);
    stScoped(b, vObj, b.CreateInBoundsGEP(ptrTy, eptrIns, used64), asPay, naPay);
    auto *newUsed32 = b.CreateAdd(used32, b.getInt32(1));
    auto *decTomb = b.CreateAnd(probe.hasTomb, b.CreateICmpUGT(tombs64, b.getInt64(0)));
    stScoped(b, b.CreateSelect(decTomb, b.CreateSub(tombs64, b.getInt64(1)), tombs64),
             gepByteOffset(b, i8Ty, s, 64), asGcHdr, naGcHdr);
    stScoped(b, b.CreateOr(probe.h2Shift, newUsed32), b.CreateInBoundsGEP(i32Ty, bptr, probe.insIdx), asPay, naPay);
    stScoped(b, b.CreateAdd(live32, b.getInt32(1)), gepByteOffset(b, i8Ty, s, 96), asGcHdr, naGcHdr);
    stScoped(b, newUsed32, gepByteOffset(b, i8Ty, s, 100), asGcHdr, naGcHdr);
    b.CreateBr(doneB);

    b.SetInsertPoint(doneB);
    b.CreateRetVoid();

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, s, vTag32, vObj});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineCallsToWrapperBounded(orig, w, 350);
  }

  // 21f. tsfg_rt_set_add_i32(ptr eng, ptr set, i32 val) -> void (T6-5 Inline SwissTable i32 Set Add!)
  if (auto *orig = llvmMod.getFunction("tsfg_rt_set_add_i32");
      orig && orig->isDeclaration() && !orig->use_empty() && orig->arg_size() == 3) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_set_add_i32", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *insChkB = llvm::BasicBlock::Create(ctx, "ins.chk", w);
    auto *insDoB = llvm::BasicBlock::Create(ctx, "ins.do", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *s = w->getArg(1);
    llvm::Value *v32 = w->getArg(2);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(s, nullPtr), b.CreateICmpEQ(tc, b.getInt32(0))),
                   hdrB, slowB, hotWeights);

    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, s, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(6)), b.CreateICmpUGT(bcount, b.getInt64(0))),
                   probeB, slowB, hotWeights);

    b.SetInsertPoint(probeB);
    auto *fullHash = emitHashI32Key(b, v32);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 16), asGcHdr, naGcHdr);
    auto probe = emitSwissProbeInsertLoop(w, b, probeB, bptr, sptr, bcount, fullHash,
                                          true, b.getInt16(3), v32, 1, doneB, insChkB, slowB);

    auto *live32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, s, 96), asGcHdr, naGcHdr);
    auto *used32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, s, 100), asGcHdr, naGcHdr);
    auto *tombs64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 64), asGcHdr, naGcHdr);
    auto *cap64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, s, 40), asGcHdr, naGcHdr);
    auto *used64 = b.CreateZExt(used32, i64Ty);
    auto *loadLhs = b.CreateMul(b.CreateAdd(b.CreateAdd(b.CreateZExt(live32, i64Ty), tombs64), b.getInt64(1)),
                                b.getInt64(10));
    auto *loadRhs = b.CreateMul(bcount, b.getInt64(7));
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *canIns = b.CreateAnd(b.CreateICmpEQ(marking, b.getInt8(0)),
                               b.CreateAnd(b.CreateICmpULT(used64, cap64), b.CreateICmpULT(loadLhs, loadRhs)));
    b.CreateCondBr(canIns, insDoB, slowB, hotWeights);

    b.SetInsertPoint(insDoB);
    auto *eptrIns = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, s, 32), asGcHdr, naGcHdr);
    auto *u2 = b.CreateShl(used64, b.getInt64(1));
    stScoped(b, b.getInt64(3), b.CreateInBoundsGEP(i64Ty, sptr, u2), asPay, naPay);
    stScoped(b, b.CreateZExt(v32, i64Ty), b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(u2, b.getInt64(1))), asPay, naPay);
    stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptrIns, used64), asPay, naPay);
    auto *newUsed32 = b.CreateAdd(used32, b.getInt32(1));
    auto *decTomb = b.CreateAnd(probe.hasTomb, b.CreateICmpUGT(tombs64, b.getInt64(0)));
    stScoped(b, b.CreateSelect(decTomb, b.CreateSub(tombs64, b.getInt64(1)), tombs64),
             gepByteOffset(b, i8Ty, s, 64), asGcHdr, naGcHdr);
    stScoped(b, b.CreateOr(probe.h2Shift, newUsed32), b.CreateInBoundsGEP(i32Ty, bptr, probe.insIdx), asPay, naPay);
    stScoped(b, b.CreateAdd(live32, b.getInt32(1)), gepByteOffset(b, i8Ty, s, 96), asGcHdr, naGcHdr);
    stScoped(b, newUsed32, gepByteOffset(b, i8Ty, s, 100), asGcHdr, naGcHdr);
    b.CreateBr(doneB);

    b.SetInsertPoint(doneB);
    b.CreateRetVoid();

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(orig, {eng, s, v32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineCallsToWrapperBounded(orig, w, 1200);
  }

  // Helper to write Map value `(vlo, vhi)` into verified `slot64` (`sptr[4*slot+2..3]`, `eptr[2*slot+1]`)
  // assuming `marking == 0` and `(m.gen == 0 || m.in_rem != 0 || !valIsManaged || vChild == null)`!
  auto emitMapWriteValAtSlot = [&](llvm::Function *w, llvm::IRBuilder<> &b,
                                   llvm::Value *sptr, llvm::Value *eptr, llvm::Value *slot64,
                                   llvm::Value *vlo, llvm::Value *vhi, llvm::BasicBlock *doneB) {
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *s4 = b.CreateShl(slot64, b.getInt64(2));
    auto *valEdgeSlot = b.CreateInBoundsGEP(ptrTy, eptr, b.CreateOr(b.CreateShl(slot64, b.getInt64(1)), b.getInt64(1)));
    auto *vTag16 = b.CreateTrunc(vlo, i16Ty);
    auto *isMng = emitIsManagedTag16(b, vTag16);
    auto *mngB = llvm::BasicBlock::Create(ctx, "mv.mng", w);
    auto *mngNnB = llvm::BasicBlock::Create(ctx, "mv.mng.nn", w);
    auto *mngStB = llvm::BasicBlock::Create(ctx, "mv.mng.st", w);
    auto *sclB = llvm::BasicBlock::Create(ctx, "mv.scl", w);
    b.CreateCondBr(isMng, mngB, sclB);

    b.SetInsertPoint(mngB);
    auto *vChild = b.CreateIntToPtr(vhi, ptrTy);
    b.CreateCondBr(b.CreateICmpNE(vChild, nullPtr), mngNnB, mngStB);

    b.SetInsertPoint(mngNnB);
    auto *vCid = emitReadExistingStableId(b, vChild);
    b.CreateBr(mngStB);

    b.SetInsertPoint(mngStB);
    auto *vCidPhi = b.CreatePHI(i64Ty, 2);
    vCidPhi->addIncoming(b.getInt64(0), mngB);
    vCidPhi->addIncoming(vCid, mngNnB);
    stScoped(b, vlo, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(2))), asPay, naPay);
    stScoped(b, vCidPhi, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(3))), asPay, naPay);
    stScoped(b, vChild, valEdgeSlot, asPay, naPay);
    b.CreateBr(doneB);

    b.SetInsertPoint(sclB);
    stScoped(b, vlo, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(2))), asPay, naPay);
    stScoped(b, vhi, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(s4, b.getInt64(3))), asPay, naPay);
    stScoped(b, nullPtr, valEdgeSlot, asPay, naPay);
    b.CreateBr(doneB);
  };

  // 21g. tsfg_rt_map_set_ref(ptr eng, ptr map, i32 ktag, ptr kobj, i64 vlo, i64 vhi) -> void (T6-5!)
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeValPtrOrig("tsfg_rt_map_set_ref", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy, i64Ty, i64Ty}, 4, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_map_set_ref", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *updB = llvm::BasicBlock::Create(ctx, "upd", w);
    auto *insChkB = llvm::BasicBlock::Create(ctx, "ins.chk", w);
    auto *insDoB = llvm::BasicBlock::Create(ctx, "ins.do", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *m = w->getArg(1);
    llvm::Value *kTag32 = w->getArg(2);
    llvm::Value *kObj = w->getArg(3);
    llvm::Value *vlo = w->getArg(4);
    llvm::Value *vhi = w->getArg(5);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    auto *kTag16 = b.CreateTrunc(kTag32, i16Ty);
    auto *ok0 = b.CreateAnd(
        b.CreateAnd(b.CreateICmpNE(m, nullPtr), b.CreateICmpNE(kObj, nullPtr)),
        b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                    b.CreateAnd(b.CreateICmpNE(kTag32, b.getInt32(9)), emitIsManagedTag16(b, kTag16))));
    b.CreateCondBr(ok0, hdrB, slowB, hotWeights);

    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 105), asGcHdr, naGcHdr);
    auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 108), asGcHdr, naGcHdr);
    auto *wbAllOk = b.CreateAnd(b.CreateICmpEQ(marking, b.getInt8(0)),
                                b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)), b.CreateICmpNE(inRem, b.getInt8(0))));
    b.CreateCondBr(b.CreateAnd(wbAllOk, b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(5)),
                                                    b.CreateICmpUGT(bcount, b.getInt64(0)))),
                   probeB, slowB, hotWeights);

    auto *probeHashB = llvm::BasicBlock::Create(ctx, "probe.h", w);
    b.SetInsertPoint(probeB);
    auto *targetId = emitReadExistingStableId(b, kObj);
    auto *probeValChkB = llvm::BasicBlock::Create(ctx, "probe.vchk", w);
    b.CreateCondBr(b.CreateICmpNE(targetId, b.getInt64(0)), probeValChkB, slowB, hotWeights);
    b.SetInsertPoint(probeValChkB);
    auto *vIsMng = emitIsManagedTag16(b, b.CreateTrunc(vlo, i16Ty));
    auto *vNonNullMng = b.CreateAnd(vIsMng, b.CreateICmpNE(vhi, b.getInt64(0)));
    auto *vLoadIdB = llvm::BasicBlock::Create(ctx, "probe.vid", w);
    b.CreateCondBr(vNonNullMng, vLoadIdB, probeHashB);
    b.SetInsertPoint(vLoadIdB);
    auto *vChildId = emitReadExistingStableId(b, b.CreateIntToPtr(vhi, ptrTy));
    b.CreateCondBr(b.CreateICmpNE(vChildId, b.getInt64(0)), probeHashB, slowB, hotWeights);
    b.SetInsertPoint(probeHashB);
    auto *rawKey = b.CreateXor(targetId, b.CreateShl(b.CreateZExt(kTag16, i64Ty), b.getInt64(56)));
    auto *fullHash = emitHashU64(b, rawKey);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 16), asGcHdr, naGcHdr);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 32), asGcHdr, naGcHdr);
    auto probe = emitSwissProbeInsertLoop(w, b, probeHashB, bptr, sptr, bcount, fullHash,
                                          false, kTag16, targetId, 2, updB, insChkB, slowB);

    auto *live32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, m, 96), asGcHdr, naGcHdr);
    auto *used32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, m, 100), asGcHdr, naGcHdr);
    auto *tombs64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 64), asGcHdr, naGcHdr);
    auto *cap64 = b.CreateLShr(ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 40), asGcHdr, naGcHdr), b.getInt64(1));
    auto *used64 = b.CreateZExt(used32, i64Ty);
    auto *loadLhs = b.CreateMul(b.CreateAdd(b.CreateAdd(b.CreateZExt(live32, i64Ty), tombs64), b.getInt64(1)),
                                b.getInt64(10));
    auto *loadRhs = b.CreateMul(bcount, b.getInt64(7));
    b.CreateCondBr(b.CreateAnd(b.CreateICmpULT(used64, cap64), b.CreateICmpULT(loadLhs, loadRhs)),
                   insDoB, slowB, hotWeights);

    b.SetInsertPoint(updB);
    emitMapWriteValAtSlot(w, b, sptr, eptr, probe.hitSlot64, vlo, vhi, doneB);

    b.SetInsertPoint(insDoB);
    auto *u4 = b.CreateShl(used64, b.getInt64(2));
    stScoped(b, b.CreateZExt(kTag16, i64Ty), b.CreateInBoundsGEP(i64Ty, sptr, u4), asPay, naPay);
    stScoped(b, targetId, b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(u4, b.getInt64(1))), asPay, naPay);
    stScoped(b, kObj, b.CreateInBoundsGEP(ptrTy, eptr, b.CreateShl(used64, b.getInt64(1))), asPay, naPay);
    auto *newUsed32 = b.CreateAdd(used32, b.getInt32(1));
    auto *decTomb = b.CreateAnd(probe.hasTomb, b.CreateICmpUGT(tombs64, b.getInt64(0)));
    stScoped(b, b.CreateSelect(decTomb, b.CreateSub(tombs64, b.getInt64(1)), tombs64),
             gepByteOffset(b, i8Ty, m, 64), asGcHdr, naGcHdr);
    stScoped(b, b.CreateOr(probe.h2Shift, newUsed32), b.CreateInBoundsGEP(i32Ty, bptr, probe.insIdx), asPay, naPay);
    stScoped(b, b.CreateAdd(live32, b.getInt32(1)), gepByteOffset(b, i8Ty, m, 96), asGcHdr, naGcHdr);
    stScoped(b, newUsed32, gepByteOffset(b, i8Ty, m, 100), asGcHdr, naGcHdr);
    emitMapWriteValAtSlot(w, b, sptr, eptr, used64, vlo, vhi, doneB);

    b.SetInsertPoint(doneB);
    b.CreateRetVoid();

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(slowOut, {eng, m, kTag32, kObj, vlo, vhi});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineCallsToWrapperBounded(orig, w, 1200);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 21h. tsfg_rt_map_set_i32(ptr eng, ptr map, i32 key, i64 vlo, i64 vhi) -> void (T6-5!)
  if (llvm::Function *slowOut = nullptr;
      llvm::Function *orig = bridgeValPtrOrig("tsfg_rt_map_set_i32", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty}, 3, slowOut)) {
    auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                     "__tsfg_inl_map_set_i32", &llvmMod);
    stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
    auto *hdrB = llvm::BasicBlock::Create(ctx, "hdr", w);
    auto *probeB = llvm::BasicBlock::Create(ctx, "probe", w);
    auto *updB = llvm::BasicBlock::Create(ctx, "upd", w);
    auto *insChkB = llvm::BasicBlock::Create(ctx, "ins.chk", w);
    auto *insDoB = llvm::BasicBlock::Create(ctx, "ins.do", w);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", w);
    auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = w->getArg(0);
    llvm::Value *m = w->getArg(1);
    llvm::Value *k32 = w->getArg(2);
    llvm::Value *vlo = w->getArg(3);
    llvm::Value *vhi = w->getArg(4);
    auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    auto *tc = ldScoped(b, i32Ty, loadFastHdrPtr(b, eng, 16), asTrap, naTrap);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(m, nullPtr), b.CreateICmpEQ(tc, b.getInt32(0))),
                   hdrB, slowB, hotWeights);

    b.SetInsertPoint(hdrB);
    auto *kind = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 104), asGcHdr, naGcHdr);
    auto *blen = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 56), asGcHdr, naGcHdr);
    auto *bcount = b.CreateLShr(blen, b.getInt64(2));
    auto *marking = ldScoped(b, i8Ty, loadFastHdrPtr(b, eng, 72), asGcMark, naGcMark);
    auto *gen = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 105), asGcHdr, naGcHdr);
    auto *inRem = ldScoped(b, i8Ty, gepByteOffset(b, i8Ty, m, 108), asGcHdr, naGcHdr);
    auto *vIsMng = emitIsManagedTag16(b, b.CreateTrunc(vlo, i16Ty));
    auto *wbAllOk = b.CreateAnd(
        b.CreateICmpEQ(marking, b.getInt8(0)),
        b.CreateOr(b.CreateNot(vIsMng),
                   b.CreateOr(b.CreateICmpEQ(gen, b.getInt8(0)),
                              b.CreateOr(b.CreateICmpEQ(vhi, b.getInt64(0)), b.CreateICmpNE(inRem, b.getInt8(0))))));
    b.CreateCondBr(b.CreateAnd(wbAllOk, b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(5)),
                                                    b.CreateICmpUGT(bcount, b.getInt64(0)))),
                   probeB, slowB, hotWeights);

    auto *probeHashB = llvm::BasicBlock::Create(ctx, "probe.h", w);
    b.SetInsertPoint(probeB);
    if (useC8) {
      auto *vNonNullMng = b.CreateAnd(vIsMng, b.CreateICmpNE(vhi, b.getInt64(0)));
      auto *vLoadIdB = llvm::BasicBlock::Create(ctx, "probe.vid", w);
      b.CreateCondBr(vNonNullMng, vLoadIdB, probeHashB);
      b.SetInsertPoint(vLoadIdB);
      auto *vChildId = emitReadExistingStableId(b, b.CreateIntToPtr(vhi, ptrTy));
      b.CreateCondBr(b.CreateICmpNE(vChildId, b.getInt64(0)), probeHashB, slowB, hotWeights);
    } else {
      b.CreateBr(probeHashB);
    }
    b.SetInsertPoint(probeHashB);
    auto *fullHash = emitHashI32Key(b, k32);
    auto *bptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 48), asGcHdr, naGcHdr);
    auto *sptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 16), asGcHdr, naGcHdr);
    auto *eptr = ldScoped(b, ptrTy, gepByteOffset(b, i8Ty, m, 32), asGcHdr, naGcHdr);
    auto probe = emitSwissProbeInsertLoop(w, b, probeHashB, bptr, sptr, bcount, fullHash,
                                          true, b.getInt16(3), k32, 2, updB, insChkB, slowB);

    auto *live32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, m, 96), asGcHdr, naGcHdr);
    auto *used32 = ldScoped(b, i32Ty, gepByteOffset(b, i8Ty, m, 100), asGcHdr, naGcHdr);
    auto *tombs64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 64), asGcHdr, naGcHdr);
    auto *cap64 = b.CreateLShr(ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, m, 40), asGcHdr, naGcHdr), b.getInt64(1));
    auto *used64 = b.CreateZExt(used32, i64Ty);
    auto *loadLhs = b.CreateMul(b.CreateAdd(b.CreateAdd(b.CreateZExt(live32, i64Ty), tombs64), b.getInt64(1)),
                                b.getInt64(10));
    auto *loadRhs = b.CreateMul(bcount, b.getInt64(7));
    b.CreateCondBr(b.CreateAnd(b.CreateICmpULT(used64, cap64), b.CreateICmpULT(loadLhs, loadRhs)),
                   insDoB, slowB, hotWeights);

    b.SetInsertPoint(updB);
    emitMapWriteValAtSlot(w, b, sptr, eptr, probe.hitSlot64, vlo, vhi, doneB);

    b.SetInsertPoint(insDoB);
    auto *u4 = b.CreateShl(used64, b.getInt64(2));
    stScoped(b, b.getInt64(3), b.CreateInBoundsGEP(i64Ty, sptr, u4), asPay, naPay);
    stScoped(b, b.CreateZExt(k32, i64Ty), b.CreateInBoundsGEP(i64Ty, sptr, b.CreateOr(u4, b.getInt64(1))), asPay, naPay);
    stScoped(b, nullPtr, b.CreateInBoundsGEP(ptrTy, eptr, b.CreateShl(used64, b.getInt64(1))), asPay, naPay);
    auto *newUsed32 = b.CreateAdd(used32, b.getInt32(1));
    auto *decTomb = b.CreateAnd(probe.hasTomb, b.CreateICmpUGT(tombs64, b.getInt64(0)));
    stScoped(b, b.CreateSelect(decTomb, b.CreateSub(tombs64, b.getInt64(1)), tombs64),
             gepByteOffset(b, i8Ty, m, 64), asGcHdr, naGcHdr);
    stScoped(b, b.CreateOr(probe.h2Shift, newUsed32), b.CreateInBoundsGEP(i32Ty, bptr, probe.insIdx), asPay, naPay);
    stScoped(b, b.CreateAdd(live32, b.getInt32(1)), gepByteOffset(b, i8Ty, m, 96), asGcHdr, naGcHdr);
    stScoped(b, newUsed32, gepByteOffset(b, i8Ty, m, 100), asGcHdr, naGcHdr);
    emitMapWriteValAtSlot(w, b, sptr, eptr, used64, vlo, vhi, doneB);

    b.SetInsertPoint(doneB);
    b.CreateRetVoid();

    b.SetInsertPoint(slowB);
    {
      auto *sc = b.CreateCall(slowOut, {eng, m, k32, vlo, vhi});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
    }
    b.CreateRetVoid();
    inlineCallsToWrapperBounded(orig, w, 1200);
    finalizeBridgedOrig(orig, slowOut);
  }

  // 21i. tsfg_rt_global_get(ptr eng, i32 slot) -> {i64, i64} (R15 Block-0 ReleaseLto inline fast path!)
  if (fastBlk0Globals) {
    if (llvm::Function *slowOut = nullptr;
        llvm::Function *orig = bridgeSretOrig("tsfg_rt_global_get", {ptrTy, i32Ty}, slowOut)) {
      auto *w = llvm::Function::Create(orig->getFunctionType(), llvm::GlobalValue::InternalLinkage,
                                       "__tsfg_inl_global_get", &llvmMod);
      stampFastInlineHelperAttrs(w, targetCpu, defaultFeatures);
      auto *entry = llvm::BasicBlock::Create(ctx, "entry", w);
      auto *chkB = llvm::BasicBlock::Create(ctx, "chk", w);
      auto *initChkB = llvm::BasicBlock::Create(ctx, "init.chk", w);
      auto *hitB = llvm::BasicBlock::Create(ctx, "hit", w);
      auto *slowB = llvm::BasicBlock::Create(ctx, "slow", w);
      llvm::IRBuilder<> b(entry);
      llvm::Value *eng = w->getArg(0);
      llvm::Value *slot32 = w->getArg(1);
      auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
      auto *isBlk0 = b.CreateICmpEQ(b.CreateLShr(slot32, b.getInt32(20)), b.getInt32(0));
      b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), isBlk0), chkB, slowB, hotWeights);

      b.SetInsertPoint(chkB);
      auto *slot64 = b.CreateZExt(b.CreateAnd(slot32, b.getInt32(0x000FFFFFu)), i64Ty);
      auto *slotsLen = ldScoped(b, i64Ty, loadFastHdrPtr(b, eng, 248), asGcCtrl, naGcCtrl);
      auto *flagsPtr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 240), asGcCtrl, naGcCtrl);
      auto *slotsPtr = ldScoped(b, ptrTy, loadFastHdrPtr(b, eng, 232), asGcCtrl, naGcCtrl);
      auto *inRange = b.CreateAnd(
          b.CreateICmpULT(slot64, slotsLen),
          b.CreateAnd(b.CreateICmpNE(flagsPtr, nullPtr), b.CreateICmpNE(slotsPtr, nullPtr)));
      b.CreateCondBr(inRange, initChkB, slowB, hotWeights);

      b.SetInsertPoint(initChkB);
      auto *flag8 = ldScoped(b, i8Ty, b.CreateInBoundsGEP(i8Ty, flagsPtr, slot64), asPay, naPay);
      b.CreateCondBr(b.CreateICmpNE(flag8, b.getInt8(0)), hitB, slowB, hotWeights);

      b.SetInsertPoint(hitB);
      auto *valBase = b.CreateInBoundsGEP(tsfgValTy, slotsPtr, slot64);
      auto *tag16 = ldScoped(b, i16Ty, valBase, asPay, naPay);
      auto *pay64 = ldScoped(b, i64Ty, gepByteOffset(b, i8Ty, valBase, 8), asPay, naPay);
      b.CreateRet(makePair(b, pairTy, b.CreateZExt(tag16, i64Ty), pay64));

      b.SetInsertPoint(slowB);
      auto *sc = b.CreateCall(slowOut, {eng, slot32});
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      b.CreateRet(sc);
      inlineAllCallsToWrapper(orig, w);
      finalizeBridgedOrig(orig, slowOut);
    }
  }

  // `InlineFunction` clones `!alias.scope` domains per call site, which would prevent
  // cross-site and cold-call `ScopedNoAliasAA` queries from proving disjointness.
  // Re-canonicalize all global runtime memory-class scopes back onto the single module `rtDom`.
  auto getSingleScopeName = [](const llvm::Instruction &inst) -> llvm::StringRef {
    if (auto *as = inst.getMetadata(llvm::LLVMContext::MD_alias_scope); as && as->getNumOperands() == 1) {
      if (auto *sc = llvm::dyn_cast<llvm::MDNode>(as->getOperand(0)); sc && sc->getNumOperands() >= 3) {
        if (auto *ns = llvm::dyn_cast<llvm::MDString>(sc->getOperand(2))) return ns->getString();
      }
    }
    return {};
  };
  for (llvm::Function &f : llvmMod) {
    if (f.isDeclaration()) continue;
    for (llvm::BasicBlock &bb : f) {
      for (llvm::Instruction &inst : bb) {
        llvm::StringRef sn = getSingleScopeName(inst);
        if (sn.empty()) continue;
        if (sn == "gc_mark_ro") tagScope(&inst, asGcMark, naGcMark);
        else if (sn == "pay_scalar") tagScope(&inst, asPayScalar, naPayScalar);
        else if (sn == "payload") tagScope(&inst, asPay, naPay);
        else if (sn == "gc_hdr") tagScope(&inst, asGcHdr, naGcHdr);
        else if (sn == "gc_ctrl") tagScope(&inst, asGcCtrl, naGcCtrl);
        else if (sn == "fuel") tagScope(&inst, asFuel, naFuel);
        else if (sn == "trap_exc") tagScope(&inst, asTrap, naTrap);
        else if (sn == "byte_cur_off") tagScope(&inst, asCurOff, naCurOff);
        else if (sn == "scratch_meta") tagScope(&inst, asScratchMeta, naScratchMeta);
      }
    }
  }

  // Annotate remaining cold runtime slow-path calls with exact `!alias.scope` / `!noalias`
  // sets under `__tsfg_rt_mem_dom` (verified against `runtime/tsfg-runtime.zig`,
  // `runtime/c-abi/engine.zig`, and `runtime/gc/major-mark.zig`) so LLVM GVN/JumpThreading
  // can forward payload fields (e.g. `TaskControlBlock` state bits, `Scheduler.currentTask`),
  // `gc_marking_active`, and fuel across cold trap/fuel/trace edges.
  llvm::MDNode *asFuelTrap = mkList({scFuel, scTrap});
  llvm::MDNode *naFuelTrap = mkList({scGcCtrl, scGcHdr, scPay, scPayScalar, scGcMark, scCurOff, scScratchMeta});
  llvm::MDNode *asSetRef = mkList({scPay, scGcHdr, scGcCtrl, scTrap});
  llvm::MDNode *naSetRef = mkList({scFuel, scPayScalar, scGcMark, scCurOff, scScratchMeta});
  auto tagColdCalls = [&](llvm::StringRef sym, llvm::MDNode *as, llvm::MDNode *na) {
    llvm::Function *fn = llvmMod.getFunction(sym);
    if (!fn || !fn->isDeclaration()) return;
    for (llvm::User *u : fn->users()) {
      auto *cb = llvm::dyn_cast<llvm::CallBase>(u);
      if (!cb || cb->getCalledFunction() != fn) continue;
      tagScope(cb, as, na);
    }
  };
  tagColdCalls("tsfg_rt_fuel_step", asFuelTrap, naFuelTrap);
  tagColdCalls("tsfg_rt_set_trap", asTrap, naTrap);
  tagColdCalls("tsfg_rt_record_aot_frame", asTrap, naTrap);
  tagColdCalls("tsfg_rt_obj_set_ref", asSetRef, naSetRef);

  // Hoist `eng->major_marking_active` (`gc_mark_ro`, `eng + 72`) once after the entry `eng != null`
  // guard in functions proven free of GC-cycle-triggering calls so every write barrier reduces
  // to a single register test instead of reloading `*(eng + 72)` across sibling branches.
  auto isZeroGcCycleCall = [](llvm::StringRef cn) -> bool {
    return cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_set_trap" ||
           cn == "tsfg_rt_record_aot_frame" || cn == "tsfg_rt_obj_set_ref" ||
           cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
           cn == "tsfg_rt_string_eq" || cn == "tsfg_rt_array_len" ||
           cn == "__tsfg_rt_fuel_loop_begin" || cn == "__tsfg_rt_fuel_loop_commit" ||
           cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
           cn == "__tsfg_wb_child_is_old";
  };
  struct MarkHoistCand {
    llvm::Function *f = nullptr;
    llvm::SmallVector<llvm::LoadInst *, 32> markLoads;
  };
  llvm::SmallVector<MarkHoistCand, 16> markCands;
  for (llvm::Function &f : llvmMod) {
    if (f.isDeclaration() || f.empty() || f.arg_size() < 1) continue;
    llvm::Value *engArg = f.getArg(0);
    if (!engArg->getType()->isPointerTy()) continue;
    auto *entryBr = llvm::dyn_cast<llvm::BranchInst>(f.getEntryBlock().getTerminator());
    if (!entryBr || !entryBr->isConditional()) continue;
    auto *entryCmp = llvm::dyn_cast<llvm::ICmpInst>(entryBr->getCondition());
    if (!entryCmp) continue;
    llvm::BasicBlock *nonNullBB = nullptr;
    const llvm::Value *op0 = entryCmp->getOperand(0);
    const llvm::Value *op1 = entryCmp->getOperand(1);
    const bool cmpEngNull =
        (op0 == engArg && llvm::isa<llvm::ConstantPointerNull>(op1)) ||
        (op1 == engArg && llvm::isa<llvm::ConstantPointerNull>(op0));
    if (!cmpEngNull) continue;
    if (entryCmp->getPredicate() == llvm::ICmpInst::ICMP_NE) nonNullBB = entryBr->getSuccessor(0);
    else if (entryCmp->getPredicate() == llvm::ICmpInst::ICMP_EQ) nonNullBB = entryBr->getSuccessor(1);
    if (!nonNullBB || nonNullBB == &f.getEntryBlock()) continue;

    llvm::SmallPtrSet<llvm::LoadInst *, 32> markLoadSet;
    llvm::SmallVector<llvm::LoadInst *, 32> markLoads;
    bool safeFn = true;
    auto addMarkLoad = [&](llvm::LoadInst *li) {
      if (li && li->getType()->isIntegerTy(8) && !li->isAtomic() && !li->isVolatile() &&
          markLoadSet.insert(li).second) {
        markLoads.push_back(li);
      }
    };
    // Prove `engArg` never escapes and `*(engArg + 72)` (`major_marking_active`) is never written:
    // every user of `engArg` is a `isZeroGcCycleCall` or constant-offset `load ptr`, and every
    // `markPtr` loaded from `engArg + 72` is only read by `LoadInst`s.
    for (llvm::User *eu : engArg->users()) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(eu)) {
        if (cb->isInlineAsm()) { safeFn = false; break; }
        llvm::Function *ce = cb->getCalledFunction();
        if (!ce || (!ce->isIntrinsic() && !isZeroGcCycleCall(ce->getName()))) { safeFn = false; break; }
        continue;
      }
      if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(eu)) {
        (void)ic;
        continue;
      }
      if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(eu)) {
        llvm::APInt off(64, 0);
        if (!gep->accumulateConstantOffset(llvmMod.getDataLayout(), off)) { safeFn = false; break; }
        const int64_t bo = off.getSExtValue();
        for (llvm::User *gu : gep->users()) {
          if (auto *li = llvm::dyn_cast<llvm::LoadInst>(gu)) {
            if (bo == 72) {
              for (llvm::User *mu : li->users()) {
                auto *mli = llvm::dyn_cast<llvm::LoadInst>(mu);
                if (!mli || !mli->getType()->isIntegerTy(8) || mli->isAtomic() || mli->isVolatile()) {
                  safeFn = false;
                  break;
                }
                addMarkLoad(mli);
              }
            }
          } else {
            safeFn = false;
            break;
          }
          if (!safeFn) break;
        }
        if (!safeFn) break;
        continue;
      }
      if (auto *li = llvm::dyn_cast<llvm::LoadInst>(eu)) {
        (void)li;
        continue;
      }
      safeFn = false;
      break;
    }
    if (!safeFn) continue;
    for (llvm::BasicBlock &bb : f) {
      for (llvm::Instruction &inst : bb) {
        if (auto *li = llvm::dyn_cast<llvm::LoadInst>(&inst)) {
          if (getSingleScopeName(*li) == "gc_mark_ro") addMarkLoad(li);
          continue;
        }
        if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&inst)) {
          if (si->isAtomic() || si->isVolatile()) { safeFn = false; break; }
          continue;
        }
        if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
          if (cb->isInlineAsm()) { safeFn = false; break; }
          llvm::Function *ce = cb->getCalledFunction();
          if (!ce) { safeFn = false; break; }
          if (ce->isIntrinsic()) continue;
          if (!isZeroGcCycleCall(ce->getName())) { safeFn = false; break; }
        }
      }
      if (!safeFn) break;
    }
    if (!safeFn || markLoads.size() < 2) continue;
    markCands.push_back({&f, std::move(markLoads)});
  }

  for (MarkHoistCand &cand : markCands) {
    llvm::Function *fp = cand.f;
    llvm::Value *engArg = fp->getArg(0);
    // Specialize GC-cycle-free barrier-heavy functions (`markLoads.size() >= 4`) on
    // `eng != null && **(eng + 72) == 0` at entry so the hot path constant-folds every
    // `major_marking_active` check and drops null-store slow calls, delegating `eng == null`
    // or active marking verbatim to an internal cold clone.
    bool canSpecZero = cand.markLoads.size() >= 4 && !fp->isVarArg() &&
                       !fp->hasFnAttribute(llvm::Attribute::Naked) &&
                       !fp->hasGC() && !fp->hasPersonalityFn() &&
                       !fp->hasRetAttribute(llvm::Attribute::StructRet) &&
                       !fp->hasRetAttribute(llvm::Attribute::ByVal) &&
                       !fp->hasRetAttribute(llvm::Attribute::InAlloca) &&
                       fp->getInstructionCount() <= 32000;
    if (canSpecZero) {
      for (const llvm::Argument &a : fp->args()) {
        if (a.hasStructRetAttr() || a.hasByValAttr() || a.hasInAllocaAttr() ||
            a.hasPreallocatedAttr() || a.hasSwiftSelfAttr() || a.hasSwiftErrorAttr()) {
          canSpecZero = false;
          break;
        }
      }
    }
    if (canSpecZero) {
      for (const llvm::BasicBlock &bb : *fp) {
        if (bb.isEHPad() || llvm::isa<llvm::InvokeInst>(bb.getTerminator()) ||
            llvm::isa<llvm::ResumeInst>(bb.getTerminator()) ||
            llvm::isa<llvm::CatchSwitchInst>(bb.getTerminator()) ||
            llvm::isa<llvm::CleanupReturnInst>(bb.getTerminator())) {
          canSpecZero = false;
          break;
        }
      }
    }
    if (canSpecZero) {
      llvm::ValueToValueMapTy vmap;
      llvm::Function *slowFn = llvm::CloneFunction(fp, vmap);
      slowFn->setLinkage(llvm::GlobalValue::InternalLinkage);
      slowFn->setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
      slowFn->setName(fp->getName() + ".mark_slow");
      slowFn->removeFnAttr(llvm::Attribute::AlwaysInline);
      slowFn->removeFnAttr(llvm::Attribute::InlineHint);
      slowFn->addFnAttr(llvm::Attribute::NoInline);
      slowFn->addFnAttr(llvm::Attribute::Cold);

      llvm::BasicBlock *origEntry = &fp->getEntryBlock();
      auto splitIt = origEntry->getFirstInsertionPt();
      while (splitIt != origEntry->end() && llvm::isa<llvm::AllocaInst>(&*splitIt)) ++splitIt;
      auto *contBB = origEntry->splitBasicBlock(splitIt, "mark.zero");
      origEntry->getTerminator()->eraseFromParent();
      auto *ldMarkBB = llvm::BasicBlock::Create(ctx, "mark.ld", fp, contBB);
      auto *slowBB = llvm::BasicBlock::Create(ctx, "mark.slow", fp, contBB);
      llvm::IRBuilder<> eb(origEntry);
      eb.CreateCondBr(eb.CreateICmpNE(engArg, llvm::ConstantPointerNull::get(ptrTy)),
                      ldMarkBB, slowBB, hotWeights);
      llvm::IRBuilder<> lb(ldMarkBB);
      auto *markPtr = loadFastHdrPtr(lb, engArg, 72);
      auto *markVal = ldScoped(lb, i8Ty, markPtr, asGcMark, naGcMark);
      lb.CreateCondBr(lb.CreateICmpEQ(markVal, lb.getInt8(0)), contBB, slowBB, hotWeights);
      llvm::IRBuilder<> sb(slowBB);
      llvm::SmallVector<llvm::Value *, 8> fwdArgs;
      fwdArgs.reserve(fp->arg_size());
      for (llvm::Argument &a : fp->args()) fwdArgs.push_back(&a);
      auto *sc = sb.CreateCall(slowFn, fwdArgs);
      sc->setCallingConv(fp->getCallingConv());
      sc->addFnAttr(llvm::Attribute::NoInline);
      sc->addFnAttr(llvm::Attribute::Cold);
      if (fp->getReturnType()->isVoidTy()) sb.CreateRetVoid();
      else sb.CreateRet(sc);

      llvm::Value *zeroByte = llvm::ConstantInt::get(i8Ty, 0);
      for (llvm::LoadInst *ml : cand.markLoads) {
        llvm::Value *oldPtr = ml->getPointerOperand();
        ml->replaceAllUsesWith(zeroByte);
        ml->eraseFromParent();
        if (auto *oldPtrLd = llvm::dyn_cast<llvm::LoadInst>(oldPtr); oldPtrLd && oldPtrLd->use_empty()) {
          oldPtrLd->eraseFromParent();
        }
      }
      continue;
    }

    // Emit a single entry `eng != null ? **(eng + 72) : 1` diamond (defaulting to `1` on null
    // so null-`eng` paths still fall through to `slowB`) dominating all `markLoads` in `fp`.
    llvm::BasicBlock *origEntry = &fp->getEntryBlock();
    auto splitIt = origEntry->getFirstInsertionPt();
    while (splitIt != origEntry->end() && llvm::isa<llvm::AllocaInst>(&*splitIt)) ++splitIt;
    auto *contBB = origEntry->splitBasicBlock(splitIt, "mark.cont");
    origEntry->getTerminator()->eraseFromParent();
    auto *ldMarkBB = llvm::BasicBlock::Create(ctx, "mark.ld", fp, contBB);
    llvm::IRBuilder<> eb(origEntry);
    eb.CreateCondBr(eb.CreateICmpNE(engArg, llvm::ConstantPointerNull::get(ptrTy)),
                    ldMarkBB, contBB, hotWeights);
    llvm::IRBuilder<> lb(ldMarkBB);
    auto *markPtr = loadFastHdrPtr(lb, engArg, 72);
    auto *markVal = ldScoped(lb, i8Ty, markPtr, asGcMark, naGcMark);
    lb.CreateBr(contBB);
    llvm::IRBuilder<> cb(contBB, contBB->getFirstInsertionPt());
    auto *hoistedMark = cb.CreatePHI(i8Ty, 2, "gc.mark.hoisted");
    hoistedMark->addIncoming(markVal, ldMarkBB);
    hoistedMark->addIncoming(cb.getInt8(1), origEntry);
    for (llvm::LoadInst *ml : cand.markLoads) {
      llvm::Value *oldPtr = ml->getPointerOperand();
      ml->replaceAllUsesWith(hoistedMark);
      ml->eraseFromParent();
      if (auto *oldPtrLd = llvm::dyn_cast<llvm::LoadInst>(oldPtr); oldPtrLd && oldPtrLd->use_empty()) {
        oldPtrLd->eraseFromParent();
      }
    }
  }

  // Sweep any remaining unused internal `__tsfg_*` pseudo-intrinsic declarations
  llvm::SmallVector<llvm::Function *, 16> deadDecls;
  for (llvm::Function &fn : llvmMod) {
    if (fn.isDeclaration() && fn.use_empty() && fn.getName().starts_with("__tsfg_")) {
      deadDecls.push_back(&fn);
    }
  }
  for (llvm::Function *fn : deadDecls) {
    fn->eraseFromParent();
  }
}

void emitFastI32ExportTrampolines(const HirProgram &prog,
                                  const std::map<std::string, std::string> &fnSymById,
                                  const PatchRedirectPlan &patchRedirectPlan,
                                  const std::function<bool(uint32_t)> &shouldEmitFn,
                                  const std::function<bool(uint32_t)> &isVmTierFn,
                                  llvm::Module &llvmMod,
                                  bool isWin64,
                                  const char *targetCpu,
                                  const char *defaultFeatures) {
  llvm::LLVMContext &ctx = llvmMod.getContext();
  llvm::MDBuilder mdb(ctx);
  llvm::MDNode *hotWeights = mdb.createBranchWeights(2000, 1);

  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *tsfgValTy = llvm::StructType::get(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, false);
  auto *hotFnTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, false);
  auto *fastI32FnTy = llvm::FunctionType::get(i32Ty, {ptrTy, i32Ty, i32Ty, ptrTy}, false);

  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit == prog.fnIndexById.end()) continue;
    const uint32_t fidx = static_cast<uint32_t>(fit->second);
    if (!shouldEmitFn(fidx) || isVmTierFn(fidx)) continue;
    const auto &hf = prog.functions[fidx];
    if (hf.kind == "gpu_kernel" || hf.params.size() > 2) continue;

    auto sit = fnSymById.find(targetId);
    if (sit == fnSymById.end()) continue;
    llvm::Function *origFn = llvmMod.getFunction(sit->second);
    if (!origFn || origFn->isDeclaration()) continue;

    const std::string sanitized = sanitizeSym(expName);
    const std::string fastSym = "tsfg_hot_fast_i32_" + sanitized;
    if (llvmMod.getFunction(fastSym)) continue;

    auto *fastFn = llvm::Function::Create(fastI32FnTy, llvm::GlobalValue::ExternalLinkage, fastSym, &llvmMod);
    if (isWin64) {
      fastFn->setDLLStorageClass(llvm::GlobalValue::DLLExportStorageClass);
    } else {
      fastFn->setVisibility(llvm::GlobalValue::DefaultVisibility);
    }
    fastFn->setAlignment(llvm::Align(32));
    fastFn->addFnAttr("target-cpu", targetCpu);
    fastFn->addFnAttr("target-features", defaultFeatures);
    fastFn->addFnAttr("no-trapping-math", "true");
    fastFn->addFnAttr("fp-contract", "off");
    fastFn->addFnAttr(llvm::Attribute::NoUnwind);

    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fastFn);
    llvm::IRBuilder<> b(entry);
    auto *argsArr = b.CreateAlloca(tsfgValTy, b.getInt32(2));
    argsArr->setAlignment(llvm::Align(16));
    auto *outVal = b.CreateAlloca(tsfgValTy);
    outVal->setAlignment(llvm::Align(16));

    auto storeArgI32 = [&](unsigned idx, llvm::Value *v32) {
      llvm::Value *slot = b.CreateInBoundsGEP(tsfgValTy, argsArr, b.getInt32(idx));
      b.CreateStore(b.getInt16(TAG_I32), b.CreateStructGEP(tsfgValTy, slot, 0));
      b.CreateStore(b.getInt16(0), b.CreateStructGEP(tsfgValTy, slot, 1));
      b.CreateStore(b.getInt32(0), b.CreateStructGEP(tsfgValTy, slot, 2));
      b.CreateStore(b.CreateZExt(v32, i64Ty), b.CreateStructGEP(tsfgValTy, slot, 3));
    };
    storeArgI32(0, fastFn->getArg(1));
    storeArgI32(1, fastFn->getArg(2));

    llvm::Value *eng = fastFn->getArg(0);
    llvm::Value *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
    llvm::Value *argc = b.getInt32(2);
    llvm::Value *rc = nullptr;

    const std::string hotAlias = "tsfg_hot_" + sanitized;
    auto slotIt = patchRedirectPlan.exportSymToSlot.find(hotAlias);
    llvm::GlobalVariable *tableGv = llvmMod.getNamedGlobal("tsfg_patch_redirect_table");
    if (patchRedirectPlan.enabled && tableGv && slotIt != patchRedirectPlan.exportSymToSlot.end()) {
      auto *slotPtr = b.CreateInBoundsGEP(tableGv->getValueType(), tableGv,
                                          {b.getInt64(0), b.getInt64(slotIt->second)});
      auto *curFp = b.CreateLoad(ptrTy, slotPtr);
      curFp->setAtomic(llvm::AtomicOrdering::Monotonic);
      curFp->setAlignment(llvm::Align(8));
      auto *directB = llvm::BasicBlock::Create(ctx, "direct", fastFn);
      auto *patchedB = llvm::BasicBlock::Create(ctx, "patched", fastFn);
      auto *mergeB = llvm::BasicBlock::Create(ctx, "merge", fastFn);
      b.CreateCondBr(b.CreateICmpEQ(curFp, origFn), directB, patchedB, hotWeights);

      b.SetInsertPoint(directB);
      auto *rcDirect = b.CreateCall(origFn, {eng, nullPtr, argsArr, argc, outVal});
      b.CreateBr(mergeB);

      b.SetInsertPoint(patchedB);
      auto *rcPatched = b.CreateCall(hotFnTy, curFp, {eng, nullPtr, argsArr, argc, outVal});
      b.CreateBr(mergeB);

      b.SetInsertPoint(mergeB);
      auto *phi = b.CreatePHI(i32Ty, 2);
      phi->addIncoming(rcDirect, directB);
      phi->addIncoming(rcPatched, patchedB);
      rc = phi;
    } else {
      rc = b.CreateCall(origFn, {eng, nullPtr, argsArr, argc, outVal});
    }

    auto *pay64 = b.CreateLoad(i64Ty, b.CreateStructGEP(tsfgValTy, outVal, 3));
    b.CreateStore(b.CreateTrunc(pay64, i32Ty), fastFn->getArg(3));
    b.CreateRet(rc);
  }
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
  noGcTriggerMask = computeNoGcTriggerMask(prog, opts, emitFnMask, fnNeedsEnvParam, patchRedirectPlan.slotByFnIdx);
  {
    bool earlyMixedTier = false;
    for (size_t i = 0; i < prog.functions.size(); ++i) {
      if (isVmTierFn(static_cast<uint32_t>(i))) { earlyMixedTier = true; break; }
    }
    computeWholeProgramTier5Facts(earlyMixedTier);
  }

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
    const auto ubMeta = classifyFnUnboxedBridge(prog, fidx, fnExpectsEnvParam(fidx), opts.staticModulePrefix);
    if (ubMeta.eligible && (!opts.isHotHostModule || !fnNeedsMat4BoxInHotHost(hf))) {
      FnLowerer ubFl(*this, hf, fidx);
      if (!ubFl.build(/*asDirectUnboxedVmBridge=*/true, ubMeta.unboxedSymbol) || !error.empty()) {
        if (error.empty()) {
          error = "[unified-mlir-build] failed lowering unboxed VM bridge for '" + hf.name + "'";
        }
        return false;
      }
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
  llvm::json::Array functionHashesArr =
      buildFunctionHashesJson(prog, fnNeedsEnvParam, P);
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
      {"functionHashes", std::move(functionHashesArr)},
      {"fnMetaTableSym", isStaticMod ? (P + "fn_meta_table") : std::string("tsfg_aot_fn_meta_table")},
      {"fnMetaCountSym", isStaticMod ? (P + "fn_meta_count") : std::string("tsfg_aot_fn_meta_count")},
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

  std::set<std::string> fastMathFnSyms;
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    if (!hf.isFastMath()) continue;
    if (auto it = fnSymById.find(hf.id); it != fnSymById.end()) fastMathFnSyms.insert(it->second);
    std::string ubs = getUnboxedSym(static_cast<uint32_t>(i));
    if (!ubs.empty()) fastMathFnSyms.insert(ubs);
    auto bridgeMeta = classifyFnUnboxedBridge(prog, static_cast<uint32_t>(i),
                                              fnExpectsEnvParam(static_cast<uint32_t>(i)), P);
    if (bridgeMeta.eligible) fastMathFnSyms.insert(bridgeMeta.unboxedSymbol);
  }
  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit != prog.fnIndexById.end() && prog.functions[fit->second].isFastMath()) {
      fastMathFnSyms.insert(isStaticMod ? (P + "export_" + sanitizeSym(expName))
                                        : ("tsfg_hot_" + sanitizeSym(expName)));
    }
  }
  std::string fastMathFeaturesStr = defaultFeaturesStr;
  if (useAvx2Default) {
    std::string cleaned;
    llvm::SmallVector<llvm::StringRef, 16> parts;
    llvm::StringRef(fastMathFeaturesStr).split(parts, ',', -1, false);
    for (auto p : parts) {
      if (p == "-fma") continue;
      if (!cleaned.empty()) cleaned += ",";
      cleaned += p.str();
    }
    if (!cleaned.empty()) cleaned += ",";
    cleaned += "+fma";
    fastMathFeaturesStr = std::move(cleaned);
  }

  // Stamp strict FP on default functions, and opt-in FMA/fast-math ONLY on `@fast_math` functions!
  for (auto &f : *llvmMod) {
    if (f.isDeclaration()) continue;
    const bool isFm = fastMathFnSyms.count(f.getName().str()) != 0;
    f.addFnAttr("target-cpu", targetCpu);
    f.addFnAttr("target-features", isFm ? fastMathFeaturesStr : defaultFeaturesStr);
    f.addFnAttr("no-trapping-math", "true");
    if (isFm) {
      f.addFnAttr("fp-contract", "fast");
      f.addFnAttr("tsfg-fast-math", "true");
    } else {
      f.addFnAttr("fp-contract", "off");
    }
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

  if (!isStaticMod && !isWasm32 && opts.optLevel >= 2 &&
      opts.aotProfile != AotProfile::DevHotreload) {
    emitFastI32ExportTrampolines(
        prog, fnSymById, patchRedirectPlan,
        [this](uint32_t idx) { return shouldEmitFn(idx); },
        [this](uint32_t idx) { return isVmTierFn(idx); },
        *llvmMod, isWin64, targetCpu, defaultFeatures);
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
  if (allObjectsCompact16) {
    llvmMod->addModuleFlag(llvm::Module::Warning, "tsfg.all_objs_c16", 1);
  }
  if (moduleUsesCompact8) {
    llvmMod->addModuleFlag(llvm::Module::Warning, "tsfg.use_c8", 1);
  }
  if (opts.aotProfile == AotProfile::ReleaseLto && !isPartialEmit && !hasMixedTier &&
      opts.staticModulePrefix.empty()) {
    llvmMod->addModuleFlag(llvm::Module::Warning, "tsfg.fast_blk0_globals", 1);
  }
  const bool allowFastFuelIntrinsics =
      !isWin64 || (!isPartialEmit && !opts.isHotHostModule);
  if (allowFastFuelIntrinsics && opts.optLevel >= 2 && opts.aotProfile != AotProfile::DevHotreload) {
    optimizePreInlineRuntimeCalls(*llvmMod, opts.aotProfile == AotProfile::ReleaseLto);
  }
  std::function<void(llvm::Module &)> postInlineExpandFn;
  if (!isWasm32 && !isAArch64 && !isMachO && allowFastFuelIntrinsics &&
      opts.optLevel >= 2 && opts.aotProfile != AotProfile::DevHotreload) {
    bool win64Flag = isWin64;
    bool enableRegionPass = (opts.aotProfile == AotProfile::ReleaseLto) &&
                            !isPartialEmit && !hasMixedTier && !patchRedirectPlan.enabled;
    postInlineExpandFn = [targetCpu, defaultFeatures, win64Flag, enableRegionPass](llvm::Module &m) {
      if (enableRegionPass) {
        runRegionArenaAndPerceusPass(m, targetCpu, defaultFeatures);
      }
      expandLinuxX64InlineRuntimeFastPaths(m, targetCpu, defaultFeatures, win64Flag);
    };
  }
  if (!runStrictLoopSimdOptPipeline(*llvmMod, tm.get(), opts, loopReport, error, std::move(postInlineExpandFn))) {
    return false;
  }

  // Emit exported `__tsfg_ub_<exportName>` tail-call aliases (non-static-module mode) and
  // the static `tsfg_aot_fn_meta_table` + `tsfg_aot_fn_meta_count` lookup descriptors for `--hybrid-aot`.
  {
    auto *i8TyL = llvm::Type::getInt8Ty(llvmCtx);
    auto *i16TyL = llvm::Type::getInt16Ty(llvmCtx);
    auto *i32TyL = llvm::Type::getInt32Ty(llvmCtx);
    auto *i64TyL = llvm::Type::getInt64Ty(llvmCtx);
    auto *ptrTyL = llvm::PointerType::getUnqual(llvmCtx);
    auto *ubBridgeFnTy = llvm::FunctionType::get(i32TyL, {ptrTyL, ptrTyL, ptrTyL, ptrTyL, ptrTyL}, false);
    const llvm::Align ptrAlign(isWasm32 ? 4u : 8u);

    auto markMetaExport = [&](llvm::GlobalValue *gv) {
      if (isWin64 && !isStaticMod) {
        gv->setDLLStorageClass(llvm::GlobalValue::DLLExportStorageClass);
      } else {
        gv->setVisibility(llvm::GlobalValue::DefaultVisibility);
      }
    };

    // Export every emitted `__tsfg_ub_fn_<i>` bridge entrypoint + optional `__tsfg_ub_<safeExportName>` aliases.
    std::set<uint32_t> exportedFnIndices;
    for (const auto &[expName, targetId] : prog.exports) {
      auto fit = prog.fnIndexById.find(targetId);
      if (fit == prog.fnIndexById.end()) continue;
      const uint32_t fidx = static_cast<uint32_t>(fit->second);
      exportedFnIndices.insert(fidx);
      if (isStaticMod) continue;
      const auto ubMeta = classifyFnUnboxedBridge(prog, fidx, fnExpectsEnvParam(fidx), P);
      if (!ubMeta.eligible) continue;
      llvm::Function *primaryFn = llvmMod->getFunction(ubMeta.unboxedSymbol);
      if (!primaryFn || primaryFn->isDeclaration()) continue;
      std::string aliasSym = "__tsfg_ub_" + sanitizeSym(expName);
      if (aliasSym != ubMeta.unboxedSymbol && !llvmMod->getFunction(aliasSym) &&
          aliasSym.rfind("__tsfg_ub_tsfg_hot_fn_", 0) != 0) {
        auto *aliasFn = llvm::Function::Create(ubBridgeFnTy, llvm::GlobalValue::ExternalLinkage,
                                               aliasSym, llvmMod.get());
        aliasFn->addFnAttr("target-cpu", targetCpu);
        aliasFn->addFnAttr("target-features", defaultFeatures);
        aliasFn->addFnAttr("no-trapping-math", "true");
        aliasFn->addFnAttr("fp-contract", "off");
        aliasFn->addFnAttr(llvm::Attribute::NoUnwind);
        markMetaExport(aliasFn);
        llvm::IRBuilder<> irb(llvm::BasicBlock::Create(llvmCtx, "entry", aliasFn));
        auto *call = irb.CreateCall(primaryFn, {aliasFn->getArg(0), aliasFn->getArg(1),
                                                aliasFn->getArg(2), aliasFn->getArg(3),
                                                aliasFn->getArg(4)});
        call->setTailCall(true);
        irb.CreateRet(call);
      }
    }

    // Build `TsfgAotFnMetaEntry` (48 B on 64-bit, 40 B on wasm32; explicit reserved2 keeps ptr offset = 24):
    //   { i64 semantic_hash, i32 fn_index, i16 scalar_arg_count, i16 vreg_arg_count,
    //     i8 vreg_ret_slots, i8 flags, i16 reserved, i32 reserved2,
    //     ptr name, ptr boxed_fn, ptr unboxed_fn }
    auto *metaEntryTy = llvm::StructType::create(
        llvmCtx,
        {i64TyL, i32TyL, i16TyL, i16TyL, i8TyL, i8TyL, i16TyL, i32TyL, ptrTyL, ptrTyL, ptrTyL},
        "TsfgAotFnMetaEntry");
    std::vector<llvm::Constant *> metaRows;
    metaRows.reserve(prog.functions.size());
    for (size_t i = 0; i < prog.functions.size(); ++i) {
      const uint32_t fidx = static_cast<uint32_t>(i);
      const auto &hf = prog.functions[i];
      const std::string semHex =
          (hf.semanticHash.size() == 16) ? hf.semanticHash : computeFnSemanticHash(prog, hf);
      const uint64_t semU64 = fnSemanticHashHexToU64(semHex);
      const bool expectsEnv = fnExpectsEnvParam(fidx);
      const auto ubMeta = classifyFnUnboxedBridge(prog, fidx, expectsEnv, P);
      const std::string boxedSym = fnSymPrefix + std::to_string(i);
      llvm::Function *boxedFn = llvmMod->getFunction(boxedSym);
      if (boxedFn && boxedFn->isDeclaration()) boxedFn = nullptr;
      llvm::Function *unboxedFn = ubMeta.eligible ? llvmMod->getFunction(ubMeta.unboxedSymbol) : nullptr;
      if (unboxedFn && unboxedFn->isDeclaration()) unboxedFn = nullptr;
      if (unboxedFn) markMetaExport(unboxedFn);
      // flags: bit0 = has_unboxed, bit1 = is_exported, bit2 = expects_env
      const uint8_t flags = (unboxedFn ? 1u : 0u) | (exportedFnIndices.count(fidx) ? 2u : 0u) |
                            (expectsEnv ? 4u : 0u);
      const std::string entryName = !hf.name.empty() ? hf.name : ("fn_" + std::to_string(i));
      auto *nameArr = llvm::ConstantDataArray::getString(llvmCtx, entryName, /*AddNull=*/true);
      auto *nameGv = new llvm::GlobalVariable(
          *llvmMod, nameArr->getType(), /*isConstant=*/true, llvm::GlobalValue::PrivateLinkage,
          nameArr, ".tsfg_fn_meta_name_" + std::to_string(i));
      nameGv->setUnnamedAddr(llvm::GlobalValue::UnnamedAddr::Global);
      metaRows.push_back(llvm::ConstantStruct::get(
          metaEntryTy,
          {llvm::ConstantInt::get(i64TyL, semU64),
           llvm::ConstantInt::get(i32TyL, fidx),
           llvm::ConstantInt::get(i16TyL, static_cast<uint16_t>(ubMeta.scalarArgCount)),
           llvm::ConstantInt::get(i16TyL, static_cast<uint16_t>(ubMeta.vregArgCount)),
           llvm::ConstantInt::get(i8TyL, static_cast<uint8_t>(ubMeta.vregRetSlots)),
           llvm::ConstantInt::get(i8TyL, flags),
           llvm::ConstantInt::get(i16TyL, 0),
           llvm::ConstantInt::get(i32TyL, 0),
           nameGv,
           boxedFn ? static_cast<llvm::Constant *>(boxedFn)
                   : static_cast<llvm::Constant *>(llvm::ConstantPointerNull::get(ptrTyL)),
           unboxedFn ? static_cast<llvm::Constant *>(unboxedFn)
                     : static_cast<llvm::Constant *>(llvm::ConstantPointerNull::get(ptrTyL))}));
    }

    auto *tableArrTy = llvm::ArrayType::get(metaEntryTy, metaRows.size());
    llvm::Constant *tableInit = metaRows.empty()
                                    ? llvm::ConstantAggregateZero::get(tableArrTy)
                                    : static_cast<llvm::Constant *>(llvm::ConstantArray::get(tableArrTy, metaRows));
    const std::string tableSym = isStaticMod ? (P + "fn_meta_table") : std::string("tsfg_aot_fn_meta_table");
    const std::string countSym = isStaticMod ? (P + "fn_meta_count") : std::string("tsfg_aot_fn_meta_count");
    auto *tableGv = new llvm::GlobalVariable(
        *llvmMod, tableArrTy, /*isConstant=*/true, llvm::GlobalValue::ExternalLinkage,
        tableInit, tableSym);
    tableGv->setAlignment(llvm::Align(8));
    markMetaExport(tableGv);
    auto *countGv = new llvm::GlobalVariable(
        *llvmMod, i32TyL, /*isConstant=*/true, llvm::GlobalValue::ExternalLinkage,
        llvm::ConstantInt::get(i32TyL, static_cast<uint32_t>(metaRows.size())), countSym);
    countGv->setAlignment(llvm::Align(4));
    markMetaExport(countGv);
    (void)ptrAlign;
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
      if (f.getName().starts_with("__tsfg_ub_")) {
        f.setLinkage(llvm::GlobalValue::InternalLinkage);
        f.setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
        continue;
      }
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
    (*metaObj)["optGoals"] = buildAotOptGoalsJson(prog, opts, *llvmMod, loopReport, fnSymPrefix, P);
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
