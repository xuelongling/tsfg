#include "llvm/IR/InlineAsm.h"
// SPDX-License-Identifier: MIT
// E3 AOT Proven `noalias` Metadata, Strict IEEE-754 `-O2` Loop/SIMD Optimization Pipeline
// (`Promote`/`SROA`, `EarlyCSE`, `LICM`, `LoopRotate`, `IndVarSimplify`, `LoopVectorize`,
// `SLPVectorizer`, `InstCombine`, `GVN`, `SimplifyCFG`, `ADCE`), and Strict FP Module Audit.
#include "aot-loop-simd.h"
#include "llvm/Transforms/IPO/AlwaysInliner.h"
#include "aot-module-ctx.h"
#include "aot-patch-redirect.h"

#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/AssumptionCache.h"
#include "llvm/Analysis/BasicAliasAnalysis.h"
#include "llvm/Analysis/BlockFrequencyInfo.h"
#include "llvm/Analysis/BranchProbabilityInfo.h"
#include "llvm/Analysis/CycleAnalysis.h"
#include "llvm/Analysis/DDG.h"
#include "llvm/Analysis/DemandedBits.h"
#include "llvm/Analysis/DependenceAnalysis.h"
#include "llvm/Analysis/DominanceFrontier.h"
#include "llvm/Analysis/GlobalsModRef.h"
#include "llvm/Analysis/IVUsers.h"
#include "llvm/Analysis/LastRunTrackingAnalysis.h"
#include "llvm/Analysis/LazyValueInfo.h"
#include "llvm/Analysis/LoopAccessAnalysis.h"
#include "llvm/Analysis/LoopAnalysisManager.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/MemoryDependenceAnalysis.h"
#include "llvm/Analysis/MemorySSA.h"
#include "llvm/Analysis/OptimizationRemarkEmitter.h"
#include "llvm/Analysis/PhiValues.h"
#include "llvm/Analysis/PostDominators.h"
#include "llvm/Analysis/ProfileSummaryInfo.h"
#include "llvm/Analysis/RegionInfo.h"
#include "llvm/Analysis/ScalarEvolution.h"
#include "llvm/Analysis/ScalarEvolutionAliasAnalysis.h"
#include "llvm/Analysis/ScopedNoAliasAA.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/TargetTransformInfo.h"
#include "llvm/Analysis/TypeBasedAliasAnalysis.h"
#include "llvm/Analysis/UniformityAnalysis.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/PassInstrumentation.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Transforms/InstCombine/InstCombine.h"
#include "llvm/Transforms/Scalar/ADCE.h"
#include "llvm/Transforms/Scalar/EarlyCSE.h"
#include "llvm/Transforms/Scalar/GVN.h"
#include "llvm/Transforms/Scalar/IndVarSimplify.h"
#include "llvm/Transforms/Scalar/JumpThreading.h"
#include "llvm/Transforms/Scalar/LICM.h"
#include "llvm/Transforms/Scalar/LoopPassManager.h"
#include "llvm/Transforms/Scalar/LoopRotation.h"
#include "llvm/Transforms/Scalar/SROA.h"
#include "llvm/Transforms/Scalar/SimpleLoopUnswitch.h"
#include "llvm/Transforms/Scalar/SimplifyCFG.h"
#include "llvm/Transforms/Scalar/TailRecursionElimination.h"
#include "llvm/IR/CFG.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Mem2Reg.h"
#include "llvm/Transforms/Utils/ValueMapper.h" 

#include <algorithm>

namespace tsfg::unified::aot {

namespace {

llvm::FastMathFlags makeOptInFastMathFlags() {
  llvm::FastMathFlags fmf;
  fmf.setAllowContract(true);
  fmf.setAllowReassoc(true);
  fmf.setNoNaNs(true);
  fmf.setNoSignedZeros(true);
  return fmf;
}

void clearAllFastMathFlags(llvm::Function &f) {
  const bool isFast = f.hasFnAttribute("tsfg-fast-math");
  llvm::FastMathFlags fmf = isFast ? makeOptInFastMathFlags() : llvm::FastMathFlags{};
  for (auto &bb : f) {
    for (auto &inst : bb) {
      if (llvm::isa<llvm::FPMathOperator>(&inst)) {
        inst.setFastMathFlags(fmf);
      }
    }
  }
}

bool functionHasAvx2Feature(const llvm::Function &f) {
  if (!f.hasFnAttribute("target-features")) return false;
  return f.getFnAttribute("target-features").getValueAsString().contains("+avx2");
}

bool functionHasVectorInstructions(const llvm::Function &f) {
  for (const auto &bb : f) {
    for (const auto &inst : bb) {
      if (inst.getType()->isVectorTy()) return true;
      for (const auto &op : inst.operands()) {
        if (op->getType()->isVectorTy()) return true;
      }
    }
  }
  return false;
}

// ============================================================================
// Strict IEEE-754 LLVM IR Loop Vectorizer (`TsfgStrictLoopVectorizePass`)
// ============================================================================
struct TsfgStrictLoopVectorizePass : public llvm::PassInfoMixin<TsfgStrictLoopVectorizePass> {
  uint32_t *vectorizedCount = nullptr;

  explicit TsfgStrictLoopVectorizePass(uint32_t *counter) : vectorizedCount(counter) {}

  static bool arePointersProvenDisjoint(llvm::Value *pA, llvm::Value *pB,
                                        llvm::Instruction *instA, llvm::Instruction *instB,
                                        llvm::AAResults &aa) {
    if (pA == pB) return false;
    if (auto *argA = llvm::dyn_cast<llvm::Argument>(pA)) {
      if (auto *argB = llvm::dyn_cast<llvm::Argument>(pB)) {
        if (argA != argB && (argA->hasNoAliasAttr() || argB->hasNoAliasAttr())) return true;
      }
    }
    if (auto *aA = llvm::dyn_cast<llvm::AllocaInst>(pA)) {
      if (auto *aB = llvm::dyn_cast<llvm::AllocaInst>(pB); aB && aA != aB) return true;
      if (llvm::isa<llvm::Argument>(pB)) return true;
    }
    if (auto *aB = llvm::dyn_cast<llvm::AllocaInst>(pB)) {
      if (llvm::isa<llvm::Argument>(pA)) return true;
    }
    return aa.isNoAlias(llvm::MemoryLocation::get(instA), llvm::MemoryLocation::get(instB));
  }

  static bool isVectorizableScalarTy(llvm::Type *ty) {
    if (!ty || ty->isVectorTy() || ty->isPointerTy()) return false;
    return ty->isFloatTy() || ty->isDoubleTy() || ty->isIntegerTy(1) ||
           ty->isIntegerTy(8) || ty->isIntegerTy(16) || ty->isIntegerTy(32) ||
           ty->isIntegerTy(64);
  }

  static bool extractUnitStrideGep(llvm::Value *ptr, llvm::PHINode *iv, llvm::Loop *L,
                                   llvm::Type *expectedElemTy, llvm::Value *&baseOut,
                                   llvm::Type *&elemTyOut, bool &isZExtOut) {
    auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(ptr);
    if (!gep || gep->getNumIndices() != 1) return false;
    llvm::Value *base = gep->getPointerOperand();
    if (!L->isLoopInvariant(base)) return false;
    llvm::Value *idx = gep->getOperand(1);
    bool isZExt = false;
    if (auto *sext = llvm::dyn_cast<llvm::SExtInst>(idx)) {
      idx = sext->getOperand(0);
    } else if (auto *zext = llvm::dyn_cast<llvm::ZExtInst>(idx)) {
      idx = zext->getOperand(0);
      isZExt = true;
    }
    if (idx == iv && gep->getSourceElementType() == expectedElemTy) {
      baseOut = base;
      elemTyOut = expectedElemTy;
      isZExtOut = isZExt;
      return true;
    }
    if (gep->getSourceElementType()->isIntegerTy(8) && expectedElemTy) {
      unsigned elemBytes = expectedElemTy->getPrimitiveSizeInBits() / 8;
      if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(idx)) {
        llvm::Value *op0 = bo->getOperand(0);
        bool innerZExt = false;
        if (auto *se = llvm::dyn_cast<llvm::SExtInst>(op0)) {
          op0 = se->getOperand(0);
        } else if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(op0)) {
          op0 = ze->getOperand(0);
          innerZExt = true;
        }
        if (op0 == iv) {
          if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1))) {
            uint64_t c = ci->getZExtValue();
            if ((bo->getOpcode() == llvm::Instruction::Shl && (1ULL << c) == elemBytes) ||
                (bo->getOpcode() == llvm::Instruction::Mul && c == elemBytes)) {
              baseOut = base;
              elemTyOut = expectedElemTy;
              isZExtOut = isZExt || innerZExt;
              return true;
            }
          }
        }
      }
    }
    return false;
  }

  llvm::PreservedAnalyses run(llvm::Function &F, llvm::FunctionAnalysisManager &AM) {
    if (F.isDeclaration() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
      return llvm::PreservedAnalyses::all();
    }
    auto &LI = AM.getResult<llvm::LoopAnalysis>(F);
    auto &AA = AM.getResult<llvm::AAManager>(F);
    if (LI.empty()) return llvm::PreservedAnalyses::all();

    const unsigned targetVecBits = functionHasAvx2Feature(F) ? 256u : 128u;
    bool changed = false;

    llvm::SmallVector<llvm::Loop *, 8> worklist;
    for (llvm::Loop *topL : LI) {
      for (llvm::Loop *L : llvm::depth_first(topL)) {
        if (L->isInnermost()) worklist.push_back(L);
      }
    }
    for (llvm::Loop *L : worklist) {
      if (tryVectorizeLoop(F, L, AA, targetVecBits)) {
        changed = true;
        if (vectorizedCount) (*vectorizedCount)++;
      }
    }
    return changed ? llvm::PreservedAnalyses::none() : llvm::PreservedAnalyses::all();
  }

  static bool tryVectorizeLoop(llvm::Function &F, llvm::Loop *L, llvm::AAResults &AA,
                               unsigned targetVecBits) {
    if (L->getNumBlocks() != 1) return false;
    llvm::BasicBlock *bodyBB = L->getHeader();
    llvm::BasicBlock *preheader = L->getLoopPreheader();
    llvm::BasicBlock *exitBB = L->getUniqueExitBlock();
    if (!bodyBB || !preheader || !exitBB) return false;

    auto *br = llvm::dyn_cast<llvm::BranchInst>(bodyBB->getTerminator());
    if (!br || !br->isConditional()) return false;
    bool bodyIsTrue = (br->getSuccessor(0) == bodyBB && br->getSuccessor(1) == exitBB);
    bool bodyIsFalse = (br->getSuccessor(1) == bodyBB && br->getSuccessor(0) == exitBB);
    if (!bodyIsTrue && !bodyIsFalse) return false;

    llvm::PHINode *iv = nullptr;
    for (auto &phi : bodyBB->phis()) {
      if (iv) return false;
      iv = &phi;
    }
    if (!iv || !iv->getType()->isIntegerTy() || iv->getNumIncomingValues() != 2) return false;
    llvm::Value *initVal = iv->getIncomingValueForBlock(preheader);
    llvm::Value *stepVal = iv->getIncomingValueForBlock(bodyBB);
    auto *stepAdd = llvm::dyn_cast<llvm::BinaryOperator>(stepVal);
    if (!stepAdd || stepAdd->getOpcode() != llvm::Instruction::Add) return false;
    llvm::ConstantInt *stepConst = nullptr;
    if (stepAdd->getOperand(0) == iv) stepConst = llvm::dyn_cast<llvm::ConstantInt>(stepAdd->getOperand(1));
    else if (stepAdd->getOperand(1) == iv) stepConst = llvm::dyn_cast<llvm::ConstantInt>(stepAdd->getOperand(0));
    if (!stepConst || !stepConst->isOne()) return false;

    auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
    if (!cmp) return false;
    llvm::ICmpInst::Predicate pred = bodyIsTrue ? cmp->getPredicate() : cmp->getInversePredicate();
    llvm::Value *boundVal = nullptr;
    if (cmp->getOperand(0) == stepAdd && L->isLoopInvariant(cmp->getOperand(1))) {
      boundVal = cmp->getOperand(1);
    } else if (cmp->getOperand(1) == stepAdd && L->isLoopInvariant(cmp->getOperand(0))) {
      boundVal = cmp->getOperand(0);
      pred = llvm::ICmpInst::getSwappedPredicate(pred);
    } else {
      return false;
    }
    bool isSignedCmp = false;
    bool isNeCmp = false;
    if (pred == llvm::ICmpInst::ICMP_SLT) {
      isSignedCmp = true;
    } else if (pred == llvm::ICmpInst::ICMP_NE) {
      isNeCmp = true;
    } else if (pred != llvm::ICmpInst::ICMP_ULT) {
      return false;
    }

    struct MemAccess {
      llvm::Instruction *inst;
      llvm::Value *base;
      llvm::Type *elemTy;
      bool isStore;
      bool isZExt;
    };
    llvm::SmallVector<MemAccess, 16> memAccesses;
    llvm::SmallVector<llvm::LoadInst *, 8> invLoads;
    llvm::DenseMap<llvm::Instruction *, bool> memIsZExt;
    llvm::SmallVector<llvm::Instruction *, 32> bodyInsts;
    llvm::SmallPtrSet<llvm::Value *, 32> bodyInstSet;
    unsigned maxElemBits = 0;
    bool hasMemOp = false;

    auto isIndexingScaleOp = [&](llvm::Value *v) -> bool {
      auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
      if (!bo) return false;
      if (bo->getOpcode() != llvm::Instruction::Shl && bo->getOpcode() != llvm::Instruction::Mul) {
        return false;
      }
      llvm::Value *op0 = bo->getOperand(0);
      if (auto *se = llvm::dyn_cast<llvm::SExtInst>(op0)) op0 = se->getOperand(0);
      else if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(op0)) op0 = ze->getOperand(0);
      if (op0 != iv || !llvm::isa<llvm::ConstantInt>(bo->getOperand(1))) return false;
      if (bo->use_empty()) return false;
      for (llvm::User *bu : bo->users()) {
        if (!llvm::isa<llvm::GetElementPtrInst>(bu)) return false;
      }
      return true;
    };

    for (auto &inst : *bodyBB) {
      if (llvm::isa<llvm::PHINode>(&inst) || &inst == br || &inst == cmp || &inst == stepAdd) continue;
      if (llvm::isa<llvm::CallBase>(&inst) || inst.isVolatile() || inst.isAtomic()) return false;
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&inst)) {
        llvm::Type *ty = ld->getType();
        if (!ty->isFloatTy() && !ty->isDoubleTy() && !ty->isIntegerTy(32) &&
            !ty->isIntegerTy(64) && !ty->isIntegerTy(16) && !ty->isIntegerTy(8)) {
          return false;
        }
        if (L->isLoopInvariant(ld->getPointerOperand())) {
          invLoads.push_back(ld);
          bodyInsts.push_back(&inst);
          bodyInstSet.insert(&inst);
          continue;
        }
        llvm::Value *base = nullptr;
        llvm::Type *elemTy = nullptr;
        bool isZExt = false;
        if (!extractUnitStrideGep(ld->getPointerOperand(), iv, L, ty, base, elemTy, isZExt)) return false;
        maxElemBits = std::max<unsigned>(maxElemBits, ty->getPrimitiveSizeInBits());
        memAccesses.push_back({ld, base, elemTy, false, isZExt});
        memIsZExt[ld] = isZExt;
        bodyInsts.push_back(&inst);
        bodyInstSet.insert(&inst);
        hasMemOp = true;
        continue;
      }
      if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&inst)) {
        llvm::Type *ty = st->getValueOperand()->getType();
        if (!ty->isFloatTy() && !ty->isDoubleTy() && !ty->isIntegerTy(32) &&
            !ty->isIntegerTy(64) && !ty->isIntegerTy(16) && !ty->isIntegerTy(8)) {
          return false;
        }
        llvm::Value *base = nullptr;
        llvm::Type *elemTy = nullptr;
        bool isZExt = false;
        if (!extractUnitStrideGep(st->getPointerOperand(), iv, L, ty, base, elemTy, isZExt)) return false;
        maxElemBits = std::max<unsigned>(maxElemBits, ty->getPrimitiveSizeInBits());
        memAccesses.push_back({st, base, elemTy, true, isZExt});
        memIsZExt[st] = isZExt;
        bodyInsts.push_back(&inst);
        bodyInstSet.insert(&inst);
        hasMemOp = true;
        continue;
      }
      if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(&inst)) {
        bool onlyMem = !gep->use_empty();
        for (llvm::User *u : gep->users()) {
          if (!llvm::isa<llvm::LoadInst>(u) && !llvm::isa<llvm::StoreInst>(u)) {
            onlyMem = false;
            break;
          }
        }
        if (!onlyMem) return false;
        continue;
      }
      if (auto *sext = llvm::dyn_cast<llvm::SExtInst>(&inst)) {
        if (sext->getOperand(0) == iv) continue;
      }
      if (auto *zext = llvm::dyn_cast<llvm::ZExtInst>(&inst)) {
        if (zext->getOperand(0) == iv) continue;
      }
      if (isIndexingScaleOp(&inst)) continue;
      if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(&inst)) {
        if (!isVectorizableScalarTy(bo->getType())) return false;
        switch (bo->getOpcode()) {
        case llvm::Instruction::FAdd:
        case llvm::Instruction::FSub:
        case llvm::Instruction::FMul:
        case llvm::Instruction::FDiv:
        case llvm::Instruction::Add:
        case llvm::Instruction::Sub:
        case llvm::Instruction::Mul:
        case llvm::Instruction::And:
        case llvm::Instruction::Or:
        case llvm::Instruction::Xor:
        case llvm::Instruction::Shl:
        case llvm::Instruction::LShr:
        case llvm::Instruction::AShr:
          bodyInsts.push_back(&inst);
          bodyInstSet.insert(&inst);
          continue;
        default:
          return false;
        }
      }
      if (auto *uo = llvm::dyn_cast<llvm::UnaryOperator>(&inst)) {
        if (uo->getOpcode() == llvm::Instruction::FNeg && isVectorizableScalarTy(uo->getType())) {
          bodyInsts.push_back(&inst);
          bodyInstSet.insert(&inst);
          continue;
        }
        return false;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CastInst>(&inst)) {
        if (!isVectorizableScalarTy(ci->getSrcTy()) || !isVectorizableScalarTy(ci->getDestTy())) {
          return false;
        }
        switch (ci->getOpcode()) {
        case llvm::Instruction::Trunc:
        case llvm::Instruction::ZExt:
        case llvm::Instruction::SExt:
        case llvm::Instruction::FPTrunc:
        case llvm::Instruction::FPExt:
        case llvm::Instruction::SIToFP:
        case llvm::Instruction::UIToFP:
        case llvm::Instruction::FPToSI:
        case llvm::Instruction::FPToUI:
          break;
        case llvm::Instruction::BitCast:
          if (ci->getSrcTy()->getPrimitiveSizeInBits() != ci->getDestTy()->getPrimitiveSizeInBits()) {
            return false;
          }
          break;
        default:
          return false;
        }
        bodyInsts.push_back(&inst);
        bodyInstSet.insert(&inst);
        continue;
      }
      if (auto *si = llvm::dyn_cast<llvm::SelectInst>(&inst)) {
        if (!si->getCondition()->getType()->isIntegerTy(1) || !isVectorizableScalarTy(si->getType())) {
          return false;
        }
        bodyInsts.push_back(&inst);
        bodyInstSet.insert(&inst);
        continue;
      }
      if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(&inst)) {
        if (!isVectorizableScalarTy(ic->getOperand(0)->getType()) ||
            !isVectorizableScalarTy(ic->getOperand(1)->getType())) {
          return false;
        }
        bodyInsts.push_back(&inst);
        bodyInstSet.insert(&inst);
        continue;
      }
      if (auto *fc = llvm::dyn_cast<llvm::FCmpInst>(&inst)) {
        if (!isVectorizableScalarTy(fc->getOperand(0)->getType()) ||
            !isVectorizableScalarTy(fc->getOperand(1)->getType())) {
          return false;
        }
        bodyInsts.push_back(&inst);
        bodyInstSet.insert(&inst);
        continue;
      }
      return false;
    }

    if (!hasMemOp || maxElemBits == 0) return false;

    auto isOnlyIndexingUser = [&](llvm::User *u) -> bool {
      if (u == stepAdd || llvm::isa<llvm::GetElementPtrInst>(u)) return true;
      if (auto *ext = llvm::dyn_cast<llvm::CastInst>(u)) {
        if (llvm::isa<llvm::SExtInst>(ext) || llvm::isa<llvm::ZExtInst>(ext)) {
          if (ext->use_empty()) return false;
          for (llvm::User *eu : ext->users()) {
            if (!llvm::isa<llvm::GetElementPtrInst>(eu) && !isIndexingScaleOp(eu)) {
              return false;
            }
          }
          return true;
        }
      }
      if (isIndexingScaleOp(u)) return true;
      return false;
    };
    for (llvm::User *u : iv->users()) {
      if (!isOnlyIndexingUser(u)) return false;
    }

    llvm::SmallPtrSet<llvm::Value *, 32> definedBefore;
    for (llvm::Instruction *inst : bodyInsts) {
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
        (void)ld;
      } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
        llvm::Value *valOp = st->getValueOperand();
        if (!definedBefore.count(valOp) && !L->isLoopInvariant(valOp)) return false;
      } else {
        for (llvm::Value *op : inst->operands()) {
          if (!definedBefore.count(op) && !L->isLoopInvariant(op)) return false;
        }
      }
      definedBefore.insert(inst);
    }

    for (auto &inst : *bodyBB) {
      for (llvm::User *u : inst.users()) {
        if (auto *ui = llvm::dyn_cast<llvm::Instruction>(u)) {
          if (ui->getParent() != bodyBB) return false;
        }
      }
    }

    for (size_t i = 0; i < memAccesses.size(); ++i) {
      if (!memAccesses[i].isStore) continue;
      for (size_t j = 0; j < memAccesses.size(); ++j) {
        if (i == j) continue;
        if (memAccesses[i].base == memAccesses[j].base) {
          if (memAccesses[i].elemTy != memAccesses[j].elemTy) return false;
          continue;
        }
        if (!arePointersProvenDisjoint(memAccesses[i].base, memAccesses[j].base,
                                       memAccesses[i].inst, memAccesses[j].inst, AA)) {
          return false;
        }
      }
      auto stripBasePtr = [](llvm::Value *p) -> llvm::Value * {
        p = p->stripPointerCasts();
        while (auto *gep = llvm::dyn_cast<llvm::GEPOperator>(p)) {
          p = gep->getPointerOperand()->stripPointerCasts();
        }
        return p;
      };
      llvm::Value *storeBase = stripBasePtr(memAccesses[i].base);
      for (llvm::LoadInst *invLd : invLoads) {
        llvm::Value *invBase = stripBasePtr(invLd->getPointerOperand());
        if (invBase == storeBase ||
            !arePointersProvenDisjoint(invBase, storeBase, invLd, memAccesses[i].inst, AA)) {
          return false;
        }
      }
    }

    unsigned vf = targetVecBits / maxElemBits;
    if (vf < 2) return false;
    llvm::Type *ivTy = iv->getType();

    llvm::LLVMContext &ctx = F.getContext();
    llvm::MDBuilder mdb(ctx);
    llvm::MDNode *hotNanWeights = mdb.createBranchWeights(2000, 1);

    auto isCanonNanFpConst = [](const llvm::Value *V) -> bool {
      if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(V)) {
        llvm::APInt bits = CFP->getValueAPF().bitcastToAPInt();
        return (bits.getBitWidth() == 32 && bits.getZExtValue() == 0x7fc00000ULL) ||
               (bits.getBitWidth() == 64 && bits.getZExtValue() == 0x7ff8000000000000ULL);
      }
      return false;
    };
    auto isCanonNanIntConst = [](const llvm::Value *V) -> bool {
      if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(V)) {
        return (CI->getBitWidth() == 32 && CI->getZExtValue() == 0x7fc00000ULL) ||
               (CI->getBitWidth() == 64 && CI->getZExtValue() == 0x7ff8000000000000ULL);
      }
      return false;
    };
    auto makeCanonNanFpScalar = [&](llvm::Type *fpTy) -> llvm::Constant * {
      if (fpTy->isFloatTy()) {
        return llvm::ConstantFP::get(fpTy, llvm::APFloat(llvm::APFloat::IEEEsingle(), llvm::APInt(32, 0x7fc00000ULL)));
      }
      return llvm::ConstantFP::get(fpTy, llvm::APFloat(llvm::APFloat::IEEEdouble(), llvm::APInt(64, 0x7ff8000000000000ULL)));
    };

    // Detect canonical `+qNaN` selects in `bodyInsts` that only feed IEEE-754 NaN-propagating FP ops
    // (`fadd`/`fsub`/`fmul`/`fdiv`/`fneg`) and disjoint float/double stores, allowing vector & scalar
    // hot paths to check `fcmp ord` once before storing and sink `+qNaN` canonicalization to a cold block!
    llvm::DenseMap<llvm::Instruction *, llvm::Value *> nanBypassToRaw;
    if (!F.hasFnAttribute("tsfg-fast-math")) {
      for (llvm::Instruction *inst : bodyInsts) {
        auto *SI = llvm::dyn_cast<llvm::SelectInst>(inst);
        if (!SI) continue;
        auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
        if (!FC) continue;
        if (SI->getType()->isFloatTy() || SI->getType()->isDoubleTy()) {
          llvm::Value *X = nullptr;
          if (FC->getPredicate() == llvm::CmpInst::FCMP_UNO && isCanonNanFpConst(SI->getTrueValue())) {
            X = SI->getFalseValue();
          } else if (FC->getPredicate() == llvm::CmpInst::FCMP_ORD && isCanonNanFpConst(SI->getFalseValue())) {
            X = SI->getTrueValue();
          }
          if (X && (FC->getOperand(0) == X || FC->getOperand(1) == X)) {
            nanBypassToRaw[SI] = X;
          }
        } else if (SI->getType()->isIntegerTy(32) || SI->getType()->isIntegerTy(64)) {
          llvm::Value *bitsVal = nullptr;
          if (FC->getPredicate() == llvm::CmpInst::FCMP_UNO && isCanonNanIntConst(SI->getTrueValue())) {
            bitsVal = SI->getFalseValue();
          } else if (FC->getPredicate() == llvm::CmpInst::FCMP_ORD && isCanonNanIntConst(SI->getFalseValue())) {
            bitsVal = SI->getTrueValue();
          }
          if (auto *bcIn = llvm::dyn_cast_or_null<llvm::BitCastInst>(bitsVal)) {
            llvm::Value *X = bcIn->getOperand(0);
            if ((X->getType()->isFloatTy() || X->getType()->isDoubleTy()) &&
                (FC->getOperand(0) == X || FC->getOperand(1) == X)) {
              bool allOutBc = !SI->use_empty();
              for (llvm::User *u : SI->users()) {
                auto *bcOut = llvm::dyn_cast<llvm::BitCastInst>(u);
                if (!bcOut || bcOut->getType() != X->getType()) { allOutBc = false; break; }
              }
              if (allOutBc) {
                for (llvm::User *u : SI->users()) {
                  nanBypassToRaw[llvm::cast<llvm::Instruction>(u)] = X;
                }
              }
            }
          }
        }
      }
    }

    bool canDeferNanToColdStore = !nanBypassToRaw.empty();
    if (canDeferNanToColdStore) {
      llvm::SmallPtrSet<llvm::Instruction *, 16> tainted;
      for (auto &kv : nanBypassToRaw) tainted.insert(kv.first);
      for (llvm::Instruction *inst : bodyInsts) {
        if (tainted.count(inst)) continue;
        bool usesTainted = false;
        for (llvm::Value *op : inst->operands()) {
          if (auto *oi = llvm::dyn_cast<llvm::Instruction>(op); oi && tainted.count(oi)) {
            usesTainted = true;
            break;
          }
        }
        if (!usesTainted) continue;
        if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(inst)) {
          auto opc = bo->getOpcode();
          if (opc == llvm::Instruction::FAdd || opc == llvm::Instruction::FSub ||
              opc == llvm::Instruction::FMul || opc == llvm::Instruction::FDiv) {
            tainted.insert(inst);
            continue;
          }
        } else if (auto *uo = llvm::dyn_cast<llvm::UnaryOperator>(inst)) {
          if (uo->getOpcode() == llvm::Instruction::FNeg) {
            tainted.insert(inst);
            continue;
          }
        } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
          llvm::Type *vty = st->getValueOperand()->getType();
          if (st->getValueOperand() != st->getPointerOperand() && (vty->isFloatTy() || vty->isDoubleTy())) {
            continue;
          }
        } else if (auto *fc = llvm::dyn_cast<llvm::FCmpInst>(inst)) {
          // Allow only if `fc` solely feeds another `nanBypassToRaw` select
          bool onlyNanBypass = !fc->use_empty();
          for (llvm::User *u : fc->users()) {
            auto *si = llvm::dyn_cast<llvm::SelectInst>(u);
            if (!si) { onlyNanBypass = false; break; }
            if (nanBypassToRaw.count(si)) continue;
            bool allBcBypass = !si->use_empty();
            for (llvm::User *su : si->users()) {
              auto *sui = llvm::dyn_cast<llvm::Instruction>(su);
              if (!sui || !nanBypassToRaw.count(sui)) { allBcBypass = false; break; }
            }
            if (!allBcBypass) { onlyNanBypass = false; break; }
          }
          if (onlyNanBypass) continue;
        } else if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(inst)) {
          bool onlyNanBypass = !bc->use_empty();
          for (llvm::User *u : bc->users()) {
            auto *si = llvm::dyn_cast<llvm::SelectInst>(u);
            if (!si) { onlyNanBypass = false; break; }
            bool allBcBypass = !si->use_empty();
            for (llvm::User *su : si->users()) {
              auto *sui = llvm::dyn_cast<llvm::Instruction>(su);
              if (!sui || !nanBypassToRaw.count(sui)) { allBcBypass = false; break; }
            }
            if (!allBcBypass) { onlyNanBypass = false; break; }
          }
          if (onlyNanBypass) continue;
        }
        canDeferNanToColdStore = false;
        break;
      }
    }

    const bool useUnroll2 = (vf >= 4 && bodyInsts.size() <= 24);
    const unsigned vf2 = vf * 2;
    const bool isPtr32 = F.getParent()->getDataLayout().getPointerSizeInBits(0) == 32;

    auto *vecPre = llvm::BasicBlock::Create(ctx, "tsfg.vec.ph", &F, bodyBB);
    auto *vec1Ph = useUnroll2 ? llvm::BasicBlock::Create(ctx, "tsfg.vec1.ph", &F, bodyBB) : nullptr;
    auto *vec2Body = useUnroll2 ? llvm::BasicBlock::Create(ctx, "tsfg.vec2.body", &F, bodyBB) : nullptr;
    auto *vec2Exit = useUnroll2 ? llvm::BasicBlock::Create(ctx, "tsfg.vec2.exit", &F, bodyBB) : nullptr;
    auto *vecBody = llvm::BasicBlock::Create(ctx, "tsfg.vec.body", &F, bodyBB);
    auto *vecExit = llvm::BasicBlock::Create(ctx, "tsfg.vec.exit", &F, bodyBB);
    auto *scalarPh = llvm::BasicBlock::Create(ctx, "tsfg.scalar.ph", &F, bodyBB);

    preheader->getTerminator()->replaceSuccessorWith(bodyBB, vecPre);

    llvm::IRBuilder<> phB(vecPre);
    llvm::Value *tripCount = phB.CreateSub(boundVal, initVal, "trip.cnt");
    llvm::Value *vecTrips = phB.CreateAnd(tripCount, llvm::ConstantInt::get(ivTy, ~static_cast<uint64_t>(vf - 1)), "vec.trips");
    llvm::Value *vecEnd = phB.CreateAdd(initVal, vecTrips, "vec.end");

    // Pre-hoist loop-invariant loads & splats in `vecPre` once so both `vec2Body` and `vecBody` share them!
    llvm::DenseMap<llvm::Value *, llvm::Value *> sharedSplats;
    for (llvm::Instruction *inst : bodyInsts) {
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
        if (L->isLoopInvariant(ld->getPointerOperand())) {
          auto *hld = phB.CreateAlignedLoad(ld->getType(), ld->getPointerOperand(), ld->getAlign());
          sharedSplats[ld] = phB.CreateVectorSplat(vf, hld);
        }
      }
    }
    auto getSplatInPh = [&](llvm::Value *v) -> llvm::Value * {
      auto it = sharedSplats.find(v);
      if (it != sharedSplats.end()) return it->second;
      llvm::Instruction *term = vecPre->getTerminator();
      llvm::IRBuilder<> sb = term ? llvm::IRBuilder<>(term) : llvm::IRBuilder<>(vecPre);
      llvm::Value *sp = sb.CreateVectorSplat(vf, v);
      sharedSplats[v] = sp;
      return sp;
    };

    llvm::Value *vec2End = nullptr;
    if (useUnroll2) {
      llvm::Value *vec2Trips = phB.CreateAnd(tripCount, llvm::ConstantInt::get(ivTy, ~static_cast<uint64_t>(vf2 - 1)), "vec2.trips");
      vec2End = phB.CreateAdd(initVal, vec2Trips, "vec2.end");
      llvm::Value *hasVec2 =
          isNeCmp ? phB.CreateICmpNE(vec2Trips, llvm::ConstantInt::get(ivTy, 0), "has.vec2")
                  : (isSignedCmp ? phB.CreateICmpSLT(initVal, vec2End, "has.vec2")
                                 : phB.CreateICmpULT(initVal, vec2End, "has.vec2"));
      phB.CreateCondBr(hasVec2, vec2Body, vec1Ph);
    } else {
      llvm::Value *hasVec =
          isNeCmp ? phB.CreateICmpNE(vecTrips, llvm::ConstantInt::get(ivTy, 0), "has.vec")
                  : (isSignedCmp ? phB.CreateICmpSLT(initVal, vecEnd, "has.vec")
                                 : phB.CreateICmpULT(initVal, vecEnd, "has.vec"));
      phB.CreateCondBr(hasVec, vecBody, scalarPh);
    }

    auto emitVecLoopStage = [&](llvm::BasicBlock *stageBody,
                                llvm::BasicBlock *stagePre,
                                llvm::Value *stageStartVal,
                                llvm::Value *stageEndVal,
                                llvm::BasicBlock *stageExit,
                                unsigned unrollFactor) {
      llvm::IRBuilder<> vb(stageBody);
      auto *stageIv = vb.CreatePHI(ivTy, 2, "vec.iv");
      stageIv->addIncoming(stageStartVal, stagePre);

      auto makeVecGepIdx = [&](llvm::Value *v, bool isZExt) -> llvm::Value * {
        if (isPtr32) {
          if (v->getType()->isIntegerTy(32)) return v;
          if (v->getType()->getIntegerBitWidth() > 32) return vb.CreateTrunc(v, vb.getInt32Ty());
          return isZExt ? vb.CreateZExt(v, vb.getInt32Ty()) : vb.CreateSExt(v, vb.getInt32Ty());
        }
        if (v->getType()->isIntegerTy(64)) return v;
        return isZExt ? vb.CreateZExt(v, vb.getInt64Ty()) : vb.CreateSExt(v, vb.getInt64Ty());
      };

      struct PendingVecStore {
        llvm::StoreInst *origSt;
        llvm::Value *valVec;
        llvm::Value *ptrGep;
        bool isFp;
      };
      llvm::SmallVector<PendingVecStore, 8> pendingStores;

      for (unsigned u = 0; u < unrollFactor; ++u) {
        llvm::Value *laneIv = (u == 0)
            ? static_cast<llvm::Value *>(stageIv)
            : vb.CreateAdd(stageIv, llvm::ConstantInt::get(ivTy, static_cast<uint64_t>(u) * vf),
                           "vec.iv.u", !isSignedCmp && !isNeCmp, isSignedCmp);
        llvm::DenseMap<llvm::Value *, llvm::Value *> vmap;
        auto getVecOp = [&](llvm::Value *v) -> llvm::Value * {
          auto it = vmap.find(v);
          if (it != vmap.end()) return it->second;
          llvm::Value *sp = getSplatInPh(v);
          vmap[v] = sp;
          return sp;
        };

        for (llvm::Instruction *inst : bodyInsts) {
          if (canDeferNanToColdStore) {
            auto bit = nanBypassToRaw.find(inst);
            if (bit != nanBypassToRaw.end()) {
              vmap[inst] = getVecOp(bit->second);
              continue;
            }
          }
          if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
            if (L->isLoopInvariant(ld->getPointerOperand())) {
              vmap[ld] = getSplatInPh(ld);
              continue;
            }
            auto *origGep = llvm::cast<llvm::GetElementPtrInst>(ld->getPointerOperand());
            llvm::Value *gepIdx = makeVecGepIdx(laneIv, memIsZExt[ld]);
            llvm::Value *vgep = vb.CreateInBoundsGEP(ld->getType(), origGep->getPointerOperand(), gepIdx);
            auto *vld = vb.CreateAlignedLoad(llvm::FixedVectorType::get(ld->getType(), vf), vgep, ld->getAlign());
            vld->copyMetadata(*ld);
            vmap[ld] = vld;
          } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
            auto *origGep = llvm::cast<llvm::GetElementPtrInst>(st->getPointerOperand());
            llvm::Value *gepIdx = makeVecGepIdx(laneIv, memIsZExt[st]);
            llvm::Type *scTy = st->getValueOperand()->getType();
            llvm::Value *vgep = vb.CreateInBoundsGEP(scTy, origGep->getPointerOperand(), gepIdx);
            llvm::Value *vval = getVecOp(st->getValueOperand());
            if (canDeferNanToColdStore) {
              pendingStores.push_back({st, vval, vgep, scTy->isFloatTy() || scTy->isDoubleTy()});
            } else {
              auto *vst = vb.CreateAlignedStore(vval, vgep, st->getAlign());
              vst->copyMetadata(*st);
            }
          } else if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(inst)) {
            llvm::Value *vres = vb.CreateBinOp(bo->getOpcode(), getVecOp(bo->getOperand(0)),
                                               getVecOp(bo->getOperand(1)));
            if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vres); vi && llvm::isa<llvm::FPMathOperator>(vi)) {
              vi->setFastMathFlags(F.hasFnAttribute("tsfg-fast-math") ? makeOptInFastMathFlags() : llvm::FastMathFlags{});
            }
            vmap[bo] = vres;
          } else if (auto *uo = llvm::dyn_cast<llvm::UnaryOperator>(inst)) {
            llvm::Value *vres = vb.CreateUnOp(uo->getOpcode(), getVecOp(uo->getOperand(0)));
            if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vres); vi && llvm::isa<llvm::FPMathOperator>(vi)) {
              vi->setFastMathFlags(F.hasFnAttribute("tsfg-fast-math") ? makeOptInFastMathFlags() : llvm::FastMathFlags{});
            }
            vmap[uo] = vres;
          } else if (auto *ci = llvm::dyn_cast<llvm::CastInst>(inst)) {
            vmap[ci] = vb.CreateCast(ci->getOpcode(), getVecOp(ci->getOperand(0)),
                                     llvm::FixedVectorType::get(ci->getDestTy(), vf));
          } else if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(inst)) {
            vmap[ic] = vb.CreateICmp(ic->getPredicate(), getVecOp(ic->getOperand(0)),
                                     getVecOp(ic->getOperand(1)));
          } else if (auto *fc = llvm::dyn_cast<llvm::FCmpInst>(inst)) {
            llvm::Value *vres = vb.CreateFCmp(fc->getPredicate(), getVecOp(fc->getOperand(0)),
                                              getVecOp(fc->getOperand(1)));
            if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vres); vi && llvm::isa<llvm::FPMathOperator>(vi)) {
              vi->setFastMathFlags(F.hasFnAttribute("tsfg-fast-math") ? makeOptInFastMathFlags() : llvm::FastMathFlags{});
            }
            vmap[fc] = vres;
          } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(inst)) {
            vmap[si] = vb.CreateSelect(getVecOp(si->getCondition()),
                                       getVecOp(si->getTrueValue()),
                                       getVecOp(si->getFalseValue()));
          }
        }
      }

      llvm::BasicBlock *latchBB = stageBody;
      if (canDeferNanToColdStore && !pendingStores.empty()) {
        llvm::Value *combinedOrd = nullptr;
        for (const auto &ps : pendingStores) {
          if (!ps.isFp) continue;
          llvm::Value *ord = vb.CreateFCmpORD(ps.valVec, ps.valVec);
          combinedOrd = combinedOrd ? vb.CreateAnd(combinedOrd, ord) : ord;
        }
        if (combinedOrd) {
          auto *storeFastBB = llvm::BasicBlock::Create(ctx, "tsfg.vec.store.fast", &F, stageExit);
          auto *nanColdBB = llvm::BasicBlock::Create(ctx, "tsfg.vec.nan.cold", &F, stageExit);
          latchBB = llvm::BasicBlock::Create(ctx, "tsfg.vec.latch", &F, stageExit);
          llvm::Value *ordBits = vb.CreateBitCast(combinedOrd, vb.getIntNTy(vf));
          llvm::Value *allOrd = vb.CreateICmpEQ(ordBits, llvm::ConstantInt::getAllOnesValue(vb.getIntNTy(vf)));
          vb.CreateCondBr(allOrd, storeFastBB, nanColdBB, hotNanWeights);

          llvm::IRBuilder<> fb(storeFastBB);
          for (const auto &ps : pendingStores) {
            auto *vst = fb.CreateAlignedStore(ps.valVec, ps.ptrGep, ps.origSt->getAlign());
            vst->copyMetadata(*ps.origSt);
          }
          fb.CreateBr(latchBB);

          llvm::IRBuilder<> cb(nanColdBB);
          cb.CreateCall(llvm::InlineAsm::get(llvm::FunctionType::get(cb.getVoidTy(), false), "", "", true));
          for (const auto &ps : pendingStores) {
            llvm::Value *toStore = ps.valVec;
            if (ps.isFp) {
              llvm::Type *scTy = ps.origSt->getValueOperand()->getType();
              llvm::Constant *qnanVec = llvm::ConstantVector::getSplat(
                  llvm::ElementCount::getFixed(vf), makeCanonNanFpScalar(scTy));
              llvm::Value *isNan = cb.CreateFCmpUNO(ps.valVec, ps.valVec);
              toStore = cb.CreateSelect(isNan, qnanVec, ps.valVec);
            }
            auto *vst = cb.CreateAlignedStore(toStore, ps.ptrGep, ps.origSt->getAlign());
            vst->copyMetadata(*ps.origSt);
          }
          cb.CreateBr(latchBB);
        } else {
          for (const auto &ps : pendingStores) {
            auto *vst = vb.CreateAlignedStore(ps.valVec, ps.ptrGep, ps.origSt->getAlign());
            vst->copyMetadata(*ps.origSt);
          }
        }
      }

      llvm::IRBuilder<> lb(latchBB);
      llvm::Value *stageIvNext = lb.CreateAdd(stageIv, llvm::ConstantInt::get(ivTy, static_cast<uint64_t>(unrollFactor) * vf),
                                              "vec.iv.next", !isSignedCmp && !isNeCmp, isSignedCmp);
      stageIv->addIncoming(stageIvNext, latchBB);
      llvm::Value *stageCont =
          isNeCmp ? lb.CreateICmpNE(stageIvNext, stageEndVal, "vec.cont")
                  : (isSignedCmp ? lb.CreateICmpSLT(stageIvNext, stageEndVal, "vec.cont")
                                 : lb.CreateICmpULT(stageIvNext, stageEndVal, "vec.cont"));
      lb.CreateCondBr(stageCont, stageBody, stageExit);
    };

    if (useUnroll2) {
      emitVecLoopStage(vec2Body, vecPre, initVal, vec2End, vec2Exit, 2u);
      llvm::IRBuilder<> v2e(vec2Exit);
      v2e.CreateBr(vec1Ph);

      llvm::IRBuilder<> v1p(vec1Ph);
      auto *vec1Start = v1p.CreatePHI(ivTy, 2, "vec1.start");
      vec1Start->addIncoming(initVal, vecPre);
      vec1Start->addIncoming(vec2End, vec2Exit);
      llvm::Value *hasVec1 =
          isNeCmp ? v1p.CreateICmpNE(vec1Start, vecEnd, "has.vec1")
                  : (isSignedCmp ? v1p.CreateICmpSLT(vec1Start, vecEnd, "has.vec1")
                                 : v1p.CreateICmpULT(vec1Start, vecEnd, "has.vec1"));
      v1p.CreateCondBr(hasVec1, vecBody, vecExit);
      emitVecLoopStage(vecBody, vec1Ph, vec1Start, vecEnd, vecExit, 1u);
    } else {
      emitVecLoopStage(vecBody, vecPre, initVal, vecEnd, vecExit, 1u);
    }

    llvm::IRBuilder<> veB(vecExit);
    llvm::Value *hasTail =
        isNeCmp ? veB.CreateICmpNE(vecEnd, boundVal, "has.tail")
                : (isSignedCmp ? veB.CreateICmpSLT(vecEnd, boundVal, "has.tail")
                               : veB.CreateICmpULT(vecEnd, boundVal, "has.tail"));
    veB.CreateCondBr(hasTail, scalarPh, exitBB);

    llvm::IRBuilder<> spB(scalarPh);
    auto *scalarStart = spB.CreatePHI(ivTy, 2, "scalar.start");
    if (!useUnroll2) {
      scalarStart->addIncoming(initVal, vecPre);
    }
    scalarStart->addIncoming(vecEnd, vecExit);
    spB.CreateBr(bodyBB);

    for (unsigned k = 0; k < iv->getNumIncomingValues(); ++k) {
      if (iv->getIncomingBlock(k) == preheader) {
        iv->setIncomingBlock(k, scalarPh);
        iv->setIncomingValue(k, scalarStart);
      }
    }
    for (auto &exitPhi : exitBB->phis()) {
      int idx = exitPhi.getBasicBlockIndex(bodyBB);
      if (idx >= 0) {
        exitPhi.addIncoming(exitPhi.getIncomingValue(static_cast<unsigned>(idx)), vecExit);
      }
    }

    // Also sink canonical `+qNaN` selects out of the scalar remainder loop latch path so the scalar
    // remainder loop never executes unconditional `+qNaN` selects on non-NaN tails either!
    if (canDeferNanToColdStore) {
      for (auto &kv : nanBypassToRaw) {
        kv.first->replaceAllUsesWith(kv.second);
      }
      llvm::SmallVector<llvm::StoreInst *, 4> scStores;
      for (llvm::Instruction *inst : bodyInsts) {
        if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) scStores.push_back(st);
      }
      bool anyFpScStore = false;
      for (auto *st : scStores) {
        if (st->getValueOperand()->getType()->isFloatTy() || st->getValueOperand()->getType()->isDoubleTy()) {
          anyFpScStore = true;
          break;
        }
      }
      if (anyFpScStore) {
        auto *scFastBB = llvm::BasicBlock::Create(ctx, "tsfg.sc.store.fast", &F, exitBB);
        auto *scColdBB = llvm::BasicBlock::Create(ctx, "tsfg.sc.nan.cold", &F, exitBB);
        auto *scLatchBB = llvm::BasicBlock::Create(ctx, "tsfg.sc.latch", &F, exitBB);

        auto *origBr = llvm::cast<llvm::BranchInst>(bodyBB->getTerminator());
        llvm::IRBuilder<> sb(origBr);
        llvm::Value *scOrd = nullptr;
        for (auto *st : scStores) {
          llvm::Value *sv = st->getValueOperand();
          if (sv->getType()->isFloatTy() || sv->getType()->isDoubleTy()) {
            llvm::Value *o = sb.CreateFCmpORD(sv, sv);
            scOrd = scOrd ? sb.CreateAnd(scOrd, o) : o;
          }
        }

        llvm::IRBuilder<> sfb(scFastBB);
        for (auto *st : scStores) {
          auto *nst = sfb.CreateAlignedStore(st->getValueOperand(), st->getPointerOperand(), st->getAlign());
          nst->copyMetadata(*st);
        }
        sfb.CreateBr(scLatchBB);

        llvm::IRBuilder<> scb(scColdBB);
        scb.CreateCall(llvm::InlineAsm::get(llvm::FunctionType::get(scb.getVoidTy(), false), "", "", true));
        for (auto *st : scStores) {
          llvm::Value *sv = st->getValueOperand();
          if (sv->getType()->isFloatTy() || sv->getType()->isDoubleTy()) {
            llvm::Value *isNan = scb.CreateFCmpUNO(sv, sv);
            sv = scb.CreateSelect(isNan, makeCanonNanFpScalar(sv->getType()), sv);
          }
          auto *nst = scb.CreateAlignedStore(sv, st->getPointerOperand(), st->getAlign());
          nst->copyMetadata(*st);
        }
        scb.CreateBr(scLatchBB);

        for (auto *st : scStores) st->eraseFromParent();

        // Move `origBr` (and `exitCmp` / `stepAdd` if placed at tail) or simply clone/move `origBr` to `scLatchBB`
        llvm::IRBuilder<> slb(scLatchBB);
        slb.CreateCondBr(origBr->getCondition(), origBr->getSuccessor(0), origBr->getSuccessor(1));
        sb.SetInsertPoint(origBr);
        sb.CreateCondBr(scOrd, scFastBB, scColdBB, hotNanWeights);
        origBr->eraseFromParent();

        for (unsigned k = 0; k < iv->getNumIncomingValues(); ++k) {
          if (iv->getIncomingBlock(k) == bodyBB) iv->setIncomingBlock(k, scLatchBB);
        }
        for (auto &exitPhi : exitBB->phis()) {
          for (unsigned k = 0; k < exitPhi.getNumIncomingValues(); ++k) {
            if (exitPhi.getIncomingBlock(k) == bodyBB) exitPhi.setIncomingBlock(k, scLatchBB);
          }
        }
      }
    }
    return true;
  }
};

// ============================================================================
// Strict IEEE-754 LLVM IR SLP Vectorizer (`TsfgStrictSlpVectorizePass`)
// ============================================================================
struct TsfgStrictSlpVectorizePass : public llvm::PassInfoMixin<TsfgStrictSlpVectorizePass> {
  uint32_t *slpCount = nullptr;

  explicit TsfgStrictSlpVectorizePass(uint32_t *counter) : slpCount(counter) {}

  static bool isSafeSlpBinOp(unsigned opcode) {
    switch (opcode) {
    case llvm::Instruction::FAdd:
    case llvm::Instruction::FSub:
    case llvm::Instruction::FMul:
    case llvm::Instruction::FDiv:
    case llvm::Instruction::Add:
    case llvm::Instruction::Sub:
    case llvm::Instruction::Mul:
    case llvm::Instruction::And:
    case llvm::Instruction::Or:
    case llvm::Instruction::Xor:
    case llvm::Instruction::Shl:
    case llvm::Instruction::LShr:
    case llvm::Instruction::AShr:
      return true;
    default:
      return false;
    }
  }

  static bool extractConstOffsetGep(llvm::Value *ptr, llvm::Value *&baseOut,
                                    llvm::Type *&elemTyOut, int64_t &idxOut) {
    if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(ptr)) {
      if (gep->getNumIndices() != 1) return false;
      auto *ci = llvm::dyn_cast<llvm::ConstantInt>(gep->getOperand(1));
      if (!ci) return false;
      baseOut = gep->getPointerOperand();
      elemTyOut = gep->getSourceElementType();
      idxOut = ci->getSExtValue();
      return true;
    }
    return false;
  }

  llvm::PreservedAnalyses run(llvm::Function &F, llvm::FunctionAnalysisManager &AM) {
    if (F.isDeclaration() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
      return llvm::PreservedAnalyses::all();
    }
    auto &AA = AM.getResult<llvm::AAManager>(F);
    bool changed = false;

    for (auto &BB : F) {
      llvm::SmallVector<llvm::StoreInst *, 16> stores;
      llvm::DenseMap<llvm::Instruction *, size_t> instPos;
      size_t posIdx = 0;
      for (auto &I : BB) {
        instPos[&I] = posIdx++;
        if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
          if (!st->isVolatile() && !st->isAtomic()) stores.push_back(st);
        }
      }
      if (stores.size() < 2) continue;

      llvm::SmallPtrSet<llvm::StoreInst *, 16> consumed;
      for (size_t i = 0; i < stores.size(); ++i) {
        llvm::StoreInst *s0 = stores[i];
        if (consumed.count(s0)) continue;
        llvm::Value *dstBase = nullptr;
        llvm::Type *elemTy = nullptr;
        int64_t idx0 = 0;
        if (!extractConstOffsetGep(s0->getPointerOperand(), dstBase, elemTy, idx0)) continue;
        if (elemTy != s0->getValueOperand()->getType()) continue;
        if (!elemTy->isFloatTy() && !elemTy->isDoubleTy() && !elemTy->isIntegerTy(32)) continue;
        auto *bo0 = llvm::dyn_cast<llvm::BinaryOperator>(s0->getValueOperand());
        if (!bo0 || !isSafeSlpBinOp(bo0->getOpcode())) continue;

        llvm::SmallVector<llvm::StoreInst *, 4> group;
        group.push_back(s0);
        for (size_t j = i + 1; j < stores.size() && group.size() < 4; ++j) {
          llvm::StoreInst *sj = stores[j];
          if (consumed.count(sj)) continue;
          llvm::Value *bJ = nullptr;
          llvm::Type *tJ = nullptr;
          int64_t idxJ = 0;
          if (!extractConstOffsetGep(sj->getPointerOperand(), bJ, tJ, idxJ)) continue;
          if (bJ != dstBase || tJ != elemTy || idxJ != idx0 + static_cast<int64_t>(group.size())) continue;
          auto *boJ = llvm::dyn_cast<llvm::BinaryOperator>(sj->getValueOperand());
          if (!boJ || boJ->getOpcode() != bo0->getOpcode() || boJ->getType() != elemTy) continue;
          group.push_back(sj);
        }
        unsigned width = (group.size() >= 4) ? 4u : (group.size() >= 2 ? 2u : 0u);
        if (width < 2) continue;
        group.resize(width);

        llvm::SmallVector<llvm::LoadInst *, 8> srcLoads;
        auto checkOperandContiguous = [&](unsigned opIdx, llvm::Value *&srcBaseOut,
                                          int64_t &srcIdx0Out, llvm::Value *&splatValOut,
                                          llvm::LoadInst *&ld0Out) -> bool {
          llvm::Value *v0 = llvm::cast<llvm::BinaryOperator>(group[0]->getValueOperand())->getOperand(opIdx);
          if (auto *ld0 = llvm::dyn_cast<llvm::LoadInst>(v0)) {
            if (ld0->getParent() != &BB || ld0->isVolatile() || ld0->isAtomic()) return false;
            llvm::Value *sb0 = nullptr;
            llvm::Type *st0 = nullptr;
            int64_t si0 = 0;
            if (!extractConstOffsetGep(ld0->getPointerOperand(), sb0, st0, si0) || st0 != elemTy) return false;
            llvm::SmallVector<llvm::LoadInst *, 4> opLoads;
            opLoads.push_back(ld0);
            for (unsigned k = 1; k < width; ++k) {
              auto *ldk = llvm::dyn_cast<llvm::LoadInst>(
                  llvm::cast<llvm::BinaryOperator>(group[k]->getValueOperand())->getOperand(opIdx));
              if (!ldk || ldk->getParent() != &BB || ldk->isVolatile() || ldk->isAtomic()) return false;
              llvm::Value *sbk = nullptr;
              llvm::Type *stk = nullptr;
              int64_t sik = 0;
              if (!extractConstOffsetGep(ldk->getPointerOperand(), sbk, stk, sik)) return false;
              if (sbk != sb0 || stk != elemTy || sik != si0 + static_cast<int64_t>(k)) return false;
              opLoads.push_back(ldk);
            }
            for (llvm::StoreInst *gst : group) {
              for (llvm::LoadInst *old : opLoads) {
                if (sb0 == dstBase || !AA.isNoAlias(llvm::MemoryLocation::get(gst), llvm::MemoryLocation::get(old))) {
                  if (!(llvm::isa<llvm::Argument>(sb0) && llvm::isa<llvm::Argument>(dstBase) &&
                        sb0 != dstBase &&
                        (llvm::cast<llvm::Argument>(sb0)->hasNoAliasAttr() ||
                         llvm::cast<llvm::Argument>(dstBase)->hasNoAliasAttr()))) {
                    return false;
                  }
                }
              }
            }
            for (llvm::LoadInst *old : opLoads) srcLoads.push_back(old);
            srcBaseOut = sb0;
            srcIdx0Out = si0;
            splatValOut = nullptr;
            ld0Out = ld0;
            return true;
          }
          for (unsigned k = 1; k < width; ++k) {
            if (llvm::cast<llvm::BinaryOperator>(group[k]->getValueOperand())->getOperand(opIdx) != v0) {
              return false;
            }
          }
          srcBaseOut = nullptr;
          srcIdx0Out = 0;
          splatValOut = v0;
          ld0Out = nullptr;
          return true;
        };

        llvm::Value *lhsBase = nullptr;
        llvm::Value *rhsBase = nullptr;
        llvm::Value *lhsSplat = nullptr;
        llvm::Value *rhsSplat = nullptr;
        llvm::LoadInst *lhsLd0 = nullptr;
        llvm::LoadInst *rhsLd0 = nullptr;
        int64_t lhsIdx0 = 0;
        int64_t rhsIdx0 = 0;
        if (!checkOperandContiguous(0, lhsBase, lhsIdx0, lhsSplat, lhsLd0) ||
            !checkOperandContiguous(1, rhsBase, rhsIdx0, rhsSplat, rhsLd0)) {
          continue;
        }

        llvm::Instruction *earliest = group.front();
        size_t earliestPos = instPos[earliest];
        const size_t firstStorePos = instPos[group.front()];
        for (llvm::LoadInst *ld : srcLoads) {
          size_t lp = instPos[ld];
          if (lp < earliestPos) {
            earliest = ld;
            earliestPos = lp;
          }
        }
        bool hasHazard = false;
        for (auto it = earliest->getIterator(); it != group.back()->getIterator(); ++it) {
          llvm::Instruction *cur = &*it;
          const size_t curPos = instPos[cur];
          if (llvm::isa<llvm::CallBase>(cur)) { hasHazard = true; break; }
          if (auto *midSt = llvm::dyn_cast<llvm::StoreInst>(cur)) {
            if (std::find(group.begin(), group.end(), midSt) == group.end()) {
              if (curPos >= firstStorePos) {
                hasHazard = true;
                break;
              }
              for (llvm::LoadInst *ld : srcLoads) {
                if (curPos > instPos[ld] &&
                    !AA.isNoAlias(llvm::MemoryLocation::get(midSt), llvm::MemoryLocation::get(ld))) {
                  hasHazard = true;
                  break;
                }
              }
              if (hasHazard) break;
            }
          } else if (auto *midLd = llvm::dyn_cast<llvm::LoadInst>(cur)) {
            if (curPos > firstStorePos &&
                std::find(srcLoads.begin(), srcLoads.end(), midLd) == srcLoads.end()) {
              for (llvm::StoreInst *gst : group) {
                if (!AA.isNoAlias(llvm::MemoryLocation::get(gst), llvm::MemoryLocation::get(midLd))) {
                  hasHazard = true;
                  break;
                }
              }
              if (hasHazard) break;
            }
          }
        }
        if (hasHazard) continue;

        llvm::IRBuilder<> b(group.back());
        const bool isPtr32 = F.getParent()->getDataLayout().getPointerSizeInBits(0) == 32;
        auto makeConstIdx = [&](int64_t off) -> llvm::Value * {
          return isPtr32 ? b.getInt32(static_cast<int32_t>(off)) : b.getInt64(off);
        };
        auto *vecTy = llvm::FixedVectorType::get(elemTy, width);
        auto makeOpVec = [&](llvm::Value *base, int64_t off, llvm::Value *splat,
                             llvm::LoadInst *srcLd0) -> llvm::Value * {
          if (splat) return b.CreateVectorSplat(width, splat);
          llvm::Value *gep = b.CreateInBoundsGEP(elemTy, base, makeConstIdx(off));
          auto *vld = b.CreateAlignedLoad(vecTy, gep, srcLd0->getAlign());
          vld->copyMetadata(*srcLd0);
          return vld;
        };
        llvm::Value *vres = b.CreateBinOp(bo0->getOpcode(),
                                          makeOpVec(lhsBase, lhsIdx0, lhsSplat, lhsLd0),
                                          makeOpVec(rhsBase, rhsIdx0, rhsSplat, rhsLd0));
        if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vres); vi && llvm::isa<llvm::FPMathOperator>(vi)) {
          vi->setFastMathFlags(F.hasFnAttribute("tsfg-fast-math") ? makeOptInFastMathFlags() : llvm::FastMathFlags{});
        }
        llvm::Value *dstGep = b.CreateInBoundsGEP(elemTy, dstBase, makeConstIdx(idx0));
        auto *vst = b.CreateAlignedStore(vres, dstGep, group.front()->getAlign());
        vst->copyMetadata(*group.front());

        for (llvm::StoreInst *st : group) {
          consumed.insert(st);
          st->eraseFromParent();
        }
        changed = true;
        if (slpCount) (*slpCount)++;
      }
    }
    return changed ? llvm::PreservedAnalyses::none() : llvm::PreservedAnalyses::all();
  }
};


// ============================================================================
// P1-5 & R7-Step2: Strict 0-ULP Lazy NaN Canonicalization + Dominator-Proved Finite Elision (`TsfgLazyNanCanonPass`)
// ============================================================================
struct TsfgLazyNanCanonPass : llvm::PassInfoMixin<TsfgLazyNanCanonPass> {
  static bool isCanonQNaNConst(const llvm::Value *V) {
    if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(V)) {
      llvm::APInt bits = CFP->getValueAPF().bitcastToAPInt();
      if (bits.getBitWidth() == 64) return bits.getZExtValue() == 0x7ff8000000000000ULL;
      if (bits.getBitWidth() == 32) return bits.getZExtValue() == 0x7fc00000ULL;
    }
    return false;
  }

  static bool isNonNaNConstFP(const llvm::Value *V) {
    if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(V)) {
      return !CFP->isNaN();
    }
    return false;
  }

  static bool isSafeBoundedConstFP(const llvm::Value *V, double maxAbs = 1.0e18) {
    if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(V)) {
      if (CFP->isNaN() || CFP->isInfinity()) return false;
      double dv = CFP->getValueAPF().convertToDouble();
      return std::abs(dv) <= maxAbs;
    }
    return false;
  }

  static const llvm::Value *stripFabsOrFneg(const llvm::Value *V) {
    while (true) {
      if (const auto *II = llvm::dyn_cast<llvm::IntrinsicInst>(V)) {
        if (II->getIntrinsicID() == llvm::Intrinsic::fabs) {
          V = II->getArgOperand(0);
          continue;
        }
      }
      if (const auto *UO = llvm::dyn_cast<llvm::UnaryOperator>(V)) {
        if (UO->getOpcode() == llvm::Instruction::FNeg) {
          V = UO->getOperand(0);
          continue;
        }
      }
      break;
    }
    return V;
  }

  static bool matchCanonicalNanSelect(llvm::Instruction *I, llvm::Value *&SrcOut) {
    auto *SI = llvm::dyn_cast<llvm::SelectInst>(I);
    if (!SI || (!SI->getType()->isFloatTy() && !SI->getType()->isDoubleTy())) return false;
    auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
    if (!FC) return false;
    llvm::Value *X = nullptr;
    if (FC->getPredicate() == llvm::CmpInst::FCMP_UNO && isCanonQNaNConst(SI->getTrueValue())) {
      X = SI->getFalseValue();
    } else if (FC->getPredicate() == llvm::CmpInst::FCMP_ORD && isCanonQNaNConst(SI->getFalseValue())) {
      X = SI->getTrueValue();
    } else {
      return false;
    }
    llvm::Value *op0 = FC->getOperand(0);
    llvm::Value *op1 = FC->getOperand(1);
    const llvm::Value *baseX = stripFabsOrFneg(X);
    const llvm::Value *base0 = stripFabsOrFneg(op0);
    const llvm::Value *base1 = stripFabsOrFneg(op1);
    if ((base0 == baseX && (base1 == baseX || isNonNaNConstFP(op1))) ||
        (base1 == baseX && (base0 == baseX || isNonNaNConstFP(op0)))) {
      SrcOut = X;
      return true;
    }
    return false;
  }

  static void collectAssumedFCmps(
      const llvm::Value *Cond, bool CondIsTrue,
      llvm::SmallVectorImpl<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>> &Out,
      unsigned depth = 0) {
    if (!Cond || depth > 6) return;
    if (const auto *FC = llvm::dyn_cast<llvm::FCmpInst>(Cond)) {
      Out.push_back({FC, CondIsTrue ? FC->getPredicate() : FC->getInversePredicate()});
      return;
    }
    if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(Cond)) {
      auto opc = BO->getOpcode();
      if (opc == llvm::Instruction::And && CondIsTrue) {
        collectAssumedFCmps(BO->getOperand(0), true, Out, depth + 1);
        collectAssumedFCmps(BO->getOperand(1), true, Out, depth + 1);
        return;
      }
      if (opc == llvm::Instruction::Or && !CondIsTrue) {
        collectAssumedFCmps(BO->getOperand(0), false, Out, depth + 1);
        collectAssumedFCmps(BO->getOperand(1), false, Out, depth + 1);
        return;
      }
      if (opc == llvm::Instruction::Xor) {
        if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(BO->getOperand(1))) {
          if (CI->isOne()) {
            collectAssumedFCmps(BO->getOperand(0), !CondIsTrue, Out, depth + 1);
            return;
          }
        }
      }
    }
    if (const auto *SI = llvm::dyn_cast<llvm::SelectInst>(Cond)) {
      if (SI->getType()->isIntegerTy(1)) {
        // Logical AND: `select A, B, false` assumed true => A && B
        if (CondIsTrue) {
          if (const auto *CF = llvm::dyn_cast<llvm::ConstantInt>(SI->getFalseValue()); CF && CF->isZero()) {
            collectAssumedFCmps(SI->getCondition(), true, Out, depth + 1);
            collectAssumedFCmps(SI->getTrueValue(), true, Out, depth + 1);
            return;
          }
        } else {
          // Logical OR: `select A, true, B` assumed false => !A && !B
          if (const auto *CT = llvm::dyn_cast<llvm::ConstantInt>(SI->getTrueValue()); CT && CT->isOne()) {
            collectAssumedFCmps(SI->getCondition(), false, Out, depth + 1);
            collectAssumedFCmps(SI->getFalseValue(), false, Out, depth + 1);
            return;
          }
        }
      }
    }
    if (const auto *IC = llvm::dyn_cast<llvm::ICmpInst>(Cond)) {
      if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(IC->getOperand(1))) {
        if (IC->getOperand(0)->getType()->isIntegerTy(1)) {
          if (IC->getPredicate() == llvm::CmpInst::ICMP_EQ) {
            bool subTrue = (CI->isOne() == CondIsTrue);
            collectAssumedFCmps(IC->getOperand(0), subTrue, Out, depth + 1);
          } else if (IC->getPredicate() == llvm::CmpInst::ICMP_NE) {
            bool subTrue = (CI->isZero() == CondIsTrue);
            collectAssumedFCmps(IC->getOperand(0), subTrue, Out, depth + 1);
          }
        }
      }
    }
  }

  static void gatherDominatingFCmpsForBlock(
      const llvm::BasicBlock *CtxBB, const llvm::DominatorTree &DT,
      llvm::SmallVectorImpl<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>> &Facts) {
    llvm::SmallPtrSet<const llvm::BasicBlock *, 16> visitedAnchors;
    llvm::SmallVector<const llvm::BasicBlock *, 4> anchors;
    anchors.push_back(CtxBB);
    visitedAnchors.insert(CtxBB);

    while (!anchors.empty()) {
      const llvm::BasicBlock *anchor = anchors.pop_back_val();
      const llvm::DomTreeNode *node = DT.getNode(anchor);
      while (node && node->getIDom()) {
        const llvm::BasicBlock *domBB = node->getIDom()->getBlock();
        if (const auto *BI = llvm::dyn_cast<llvm::BranchInst>(domBB->getTerminator())) {
          if (BI->isConditional() && BI->getSuccessor(0) != BI->getSuccessor(1)) {
            bool tookTrue = DT.dominates(llvm::BasicBlockEdge(domBB, BI->getSuccessor(0)), anchor);
            bool tookFalse = !tookTrue && DT.dominates(llvm::BasicBlockEdge(domBB, BI->getSuccessor(1)), anchor);
            if (tookTrue || tookFalse) {
              llvm::Value *cond = BI->getCondition();
              collectAssumedFCmps(cond, tookTrue, Facts);
              // Prune impossible constant-boolean PHI incoming edges (e.g. merged early-out guard flags)
              if (const auto *PN = llvm::dyn_cast<llvm::PHINode>(cond)) {
                if (PN->getParent() == domBB && PN->getType()->isIntegerTy(1)) {
                  const llvm::BasicBlock *commonDom = nullptr;
                  bool hasFeasible = false;
                  for (unsigned k = 0; k < PN->getNumIncomingValues(); ++k) {
                    const llvm::Value *iv = PN->getIncomingValue(k);
                    if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(iv)) {
                      if (CI->isOne() != tookTrue) continue; // impossible edge!
                    }
                    const llvm::BasicBlock *incBB = PN->getIncomingBlock(k);
                    if (!DT.isReachableFromEntry(incBB)) continue;
                    if (!hasFeasible) {
                      commonDom = incBB;
                      hasFeasible = true;
                      // Also capture edge fact if `incBB -> domBB` is a single-edge conditional branch!
                      if (const auto *incBI = llvm::dyn_cast<llvm::BranchInst>(incBB->getTerminator())) {
                        if (incBI->isConditional() && incBI->getSuccessor(0) != incBI->getSuccessor(1)) {
                          if (incBI->getSuccessor(0) == domBB) collectAssumedFCmps(incBI->getCondition(), true, Facts);
                          else if (incBI->getSuccessor(1) == domBB) collectAssumedFCmps(incBI->getCondition(), false, Facts);
                        }
                      }
                    } else if (commonDom) {
                      commonDom = DT.findNearestCommonDominator(commonDom, incBB);
                    }
                    if (const auto *ivFC = llvm::dyn_cast<llvm::FCmpInst>(iv)) {
                      if (PN->getNumIncomingValues() == 2) {
                        // Do not assume `ivFC` unless `incBB` is the sole feasible incoming edge
                      }
                      (void)ivFC;
                    }
                  }
                  if (hasFeasible && commonDom && visitedAnchors.insert(commonDom).second) {
                    anchors.push_back(commonDom);
                  }
                }
              }
            }
          }
        }
        node = node->getIDom();
      }
    }
  }

  static bool matchValuePlusConst(const llvm::Value *Expr, const llvm::Value *Target) {
    if (Expr == Target) return true;
    if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(Expr)) {
      if (BO->getOpcode() == llvm::Instruction::FAdd || BO->getOpcode() == llvm::Instruction::FSub) {
        if (BO->getOperand(0) == Target && isSafeBoundedConstFP(BO->getOperand(1))) return true;
        if (BO->getOpcode() == llvm::Instruction::FAdd &&
            BO->getOperand(1) == Target && isSafeBoundedConstFP(BO->getOperand(0))) {
          return true;
        }
      }
    }
    return false;
  }

  static bool isProvenSafeBoundedFp(
      const llvm::Value *V,
      const llvm::SmallVectorImpl<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>> &Facts,
      unsigned depth = 0) {
    if (!V || depth > 5) return false;
    if (isSafeBoundedConstFP(V)) return true;
    if (const auto *SI = llvm::dyn_cast<llvm::SIToFPInst>(V)) {
      unsigned bw = SI->getOperand(0)->getType()->getIntegerBitWidth();
      if ((V->getType()->isDoubleTy() && bw <= 64) || (V->getType()->isFloatTy() && bw <= 32)) return true;
    }
    if (const auto *UI = llvm::dyn_cast<llvm::UIToFPInst>(V)) {
      unsigned bw = UI->getOperand(0)->getType()->getIntegerBitWidth();
      if ((V->getType()->isDoubleTy() && bw <= 64) || (V->getType()->isFloatTy() && bw <= 32)) return true;
    }

    // Check dominating ordered lower & upper bounds on `V` (or `V +/- finite_const`)
    bool hasLo = false;
    bool hasHi = false;
    for (const auto &fact : Facts) {
      const llvm::FCmpInst *FC = fact.first;
      llvm::CmpInst::Predicate pred = fact.second;
      const llvm::Value *lhs = FC->getOperand(0);
      const llvm::Value *rhs = FC->getOperand(1);
      if (matchValuePlusConst(rhs, V) && isSafeBoundedConstFP(lhs)) {
        std::swap(lhs, rhs);
        pred = llvm::CmpInst::getSwappedPredicate(pred);
      }
      if (matchValuePlusConst(lhs, V) && isSafeBoundedConstFP(rhs)) {
        if (pred == llvm::CmpInst::FCMP_OEQ) return true;
        if (pred == llvm::CmpInst::FCMP_OLT || pred == llvm::CmpInst::FCMP_OLE) hasHi = true;
        if (pred == llvm::CmpInst::FCMP_OGT || pred == llvm::CmpInst::FCMP_OGE) hasLo = true;
        if (hasLo && hasHi) return true;
      }
    }

    if (const auto *UO = llvm::dyn_cast<llvm::UnaryOperator>(V)) {
      if (UO->getOpcode() == llvm::Instruction::FNeg) {
        return isProvenSafeBoundedFp(UO->getOperand(0), Facts, depth + 1);
      }
    }
    if (const auto *II = llvm::dyn_cast<llvm::IntrinsicInst>(V)) {
      if (II->getIntrinsicID() == llvm::Intrinsic::fabs) {
        return isProvenSafeBoundedFp(II->getArgOperand(0), Facts, depth + 1);
      }
    }
    if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(V)) {
      auto opc = BO->getOpcode();
      if (opc == llvm::Instruction::FAdd || opc == llvm::Instruction::FSub) {
        return isProvenSafeBoundedFp(BO->getOperand(0), Facts, depth + 1) &&
               isProvenSafeBoundedFp(BO->getOperand(1), Facts, depth + 1);
      }
      if (opc == llvm::Instruction::FMul && depth <= 2) {
        if (isSafeBoundedConstFP(BO->getOperand(1), 1.0e6) &&
            isProvenSafeBoundedFp(BO->getOperand(0), Facts, depth + 1)) {
          return true;
        }
        if (isSafeBoundedConstFP(BO->getOperand(0), 1.0e6) &&
            isProvenSafeBoundedFp(BO->getOperand(1), Facts, depth + 1)) {
          return true;
        }
      }
    }
    return false;
  }

  static bool isNanPropagatingFpOp(const llvm::Instruction *I) {
    if (!I->getType()->isFloatTy() && !I->getType()->isDoubleTy()) return false;
    if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(I)) {
      auto opc = BO->getOpcode();
      return opc == llvm::Instruction::FAdd || opc == llvm::Instruction::FSub ||
             opc == llvm::Instruction::FMul || opc == llvm::Instruction::FDiv ||
             opc == llvm::Instruction::FRem;
    }
    if (const auto *UO = llvm::dyn_cast<llvm::UnaryOperator>(I)) {
      return UO->getOpcode() == llvm::Instruction::FNeg;
    }
    if (llvm::isa<llvm::FPExtInst>(I) || llvm::isa<llvm::FPTruncInst>(I)) {
      return true;
    }
    if (const auto *II = llvm::dyn_cast<llvm::IntrinsicInst>(I)) {
      auto id = II->getIntrinsicID();
      return id == llvm::Intrinsic::sqrt || id == llvm::Intrinsic::fabs;
    }
    return false;
  }

  static bool isUnsignedExponentBoundCheckOnly(const llvm::Value *IntVal, uint64_t maxInfBits) {
    if (IntVal->use_empty()) return false;
    for (const llvm::User *U : IntVal->users()) {
      const auto *IC = llvm::dyn_cast<llvm::ICmpInst>(U);
      if (!IC) return false;
      const llvm::Value *other = (IC->getOperand(0) == IntVal) ? IC->getOperand(1) : IC->getOperand(0);
      const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(other);
      if (!CI || CI->getValue().isNegative() || CI->getValue().ugt(maxInfBits)) return false;
    }
    return true;
  }

  static bool isNanInvariantBitcastUse(const llvm::BitCastInst *BC) {
    llvm::Type *dstTy = BC->getType();
    if (!dstTy->isIntegerTy(32) && !dstTy->isIntegerTy(64)) return false;
    const uint64_t signMask = dstTy->isIntegerTy(64) ? 0x7fffffffffffffffULL : 0x7fffffffULL;
    const uint64_t infBits = dstTy->isIntegerTy(64) ? 0x7ff0000000000000ULL : 0x7f800000ULL;

    bool srcIsFabs = false;
    if (const auto *II = llvm::dyn_cast<llvm::IntrinsicInst>(BC->getOperand(0))) {
      if (II->getIntrinsicID() == llvm::Intrinsic::fabs) srcIsFabs = true;
    }
    if (srcIsFabs && isUnsignedExponentBoundCheckOnly(BC, infBits)) return true;

    if (BC->use_empty()) return false;
    for (const llvm::User *U : BC->users()) {
      const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(U);
      if (!BO || BO->getOpcode() != llvm::Instruction::And) return false;
      const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(BO->getOperand(1));
      if (!CI || CI->getZExtValue() != signMask) return false;
      if (!isUnsignedExponentBoundCheckOnly(BO, infBits)) return false;
    }
    return true;
  }

  static llvm::Value *emitCanonicalNanAt(llvm::IRBuilder<> &B, llvm::Value *V) {
    llvm::Type *Ty = V->getType();
    llvm::Value *IsNan = B.CreateFCmpUNO(V, V);
    if (Ty->isFloatTy()) {
      llvm::Value *Bits = B.CreateBitCast(V, B.getInt32Ty());
      llvm::Value *Clean = B.CreateSelect(IsNan, B.getInt32(0x7fc00000U), Bits);
      return B.CreateBitCast(Clean, Ty);
    }
    llvm::Value *Bits = B.CreateBitCast(V, B.getInt64Ty());
    llvm::Value *Clean = B.CreateSelect(IsNan, B.getInt64(0x7ff8000000000000ULL), Bits);
    return B.CreateBitCast(Clean, Ty);
  }

  llvm::PreservedAnalyses run(llvm::Function &F, llvm::FunctionAnalysisManager &FAM) {
    if (F.isDeclaration() || F.hasFnAttribute("tsfg-fast-math") ||
        F.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
      return llvm::PreservedAnalyses::all();
    }

    auto &DT = FAM.getResult<llvm::DominatorTreeAnalysis>(F);
    llvm::DenseMap<const llvm::BasicBlock *,
                   llvm::SmallVector<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>, 8>>
        domFactsCache;
    auto getFactsForBB = [&](const llvm::BasicBlock *BB)
        -> const llvm::SmallVector<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>, 8> & {
      auto it = domFactsCache.find(BB);
      if (it != domFactsCache.end()) return it->second;
      auto &vec = domFactsCache[BB];
      gatherDominatingFCmpsForBlock(BB, DT, vec);
      return vec;
    };

    llvm::SmallVector<llvm::SelectInst *, 16> provenFiniteSelects;
    llvm::DenseMap<llvm::SelectInst *, llvm::Value *> matchedSelects;
    llvm::SmallVector<llvm::SelectInst *, 32> matchedOrder;
    for (auto &BB : F) {
      for (auto &I : BB) {
        llvm::Value *src = nullptr;
        if (matchCanonicalNanSelect(&I, src)) {
          auto *SI = llvm::cast<llvm::SelectInst>(&I);
          if (isProvenSafeBoundedFp(src, getFactsForBB(&BB))) {
            provenFiniteSelects.push_back(SI);
          } else {
            matchedSelects[SI] = src;
            matchedOrder.push_back(SI);
          }
        }
      }
    }

    bool changedAny = false;
    for (llvm::SelectInst *SI : provenFiniteSelects) {
      llvm::Value *liveSrc = isCanonQNaNConst(SI->getTrueValue()) ? SI->getFalseValue() : SI->getTrueValue();
      auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
      SI->replaceAllUsesWith(liveSrc);
      SI->eraseFromParent();
      if (FC && FC->use_empty()) FC->eraseFromParent();
      changedAny = true;
    }

    if (matchedOrder.empty()) {
      return changedAny ? llvm::PreservedAnalyses::none() : llvm::PreservedAnalyses::all();
    }

    llvm::SmallPtrSet<llvm::Instruction *, 32> mayDirty;
    for (llvm::SelectInst *SI : matchedOrder) {
      mayDirty.insert(SI);
      llvm::Value *src = matchedSelects[SI];
      if (auto *srcInst = llvm::dyn_cast<llvm::Instruction>(src)) {
        if (isNanPropagatingFpOp(srcInst)) mayDirty.insert(srcInst);
        if (const auto *baseV = stripFabsOrFneg(srcInst); baseV != srcInst) {
          if (auto *baseInst = const_cast<llvm::Instruction *>(llvm::dyn_cast<llvm::Instruction>(baseV))) {
            if (isNanPropagatingFpOp(baseInst)) mayDirty.insert(baseInst);
          }
        }
      }
    }

    bool grew = true;
    while (grew) {
      grew = false;
      for (auto &BB : F) {
        for (auto &I : BB) {
          if (mayDirty.count(&I)) continue;
          if (!I.getType()->isFloatTy() && !I.getType()->isDoubleTy()) continue;
          if (auto *PN = llvm::dyn_cast<llvm::PHINode>(&I)) {
            if (PN->getNumIncomingValues() == 0) continue;
            bool anyDirty = false;
            bool allSafe = true;
            for (unsigned k = 0; k < PN->getNumIncomingValues(); ++k) {
              llvm::Value *iv = PN->getIncomingValue(k);
              if (iv == PN) continue;
              if (auto *ii = llvm::dyn_cast<llvm::Instruction>(iv); ii && mayDirty.count(ii)) {
                anyDirty = true;
              } else if (!isNonNaNConstFP(iv) &&
                         !isProvenSafeBoundedFp(iv, getFactsForBB(PN->getIncomingBlock(k)))) {
                allSafe = false;
                break;
              }
            }
            bool onlyPayloadInsensitiveUses = !allSafe && anyDirty && !PN->use_empty();
            if (onlyPayloadInsensitiveUses) {
              for (const llvm::User *U : PN->users()) {
                if (U == PN) continue;
                const auto *UI = llvm::dyn_cast<llvm::Instruction>(U);
                if (!UI) { onlyPayloadInsensitiveUses = false; break; }
                if (llvm::isa<llvm::FCmpInst>(UI) || llvm::isa<llvm::FPToSIInst>(UI) ||
                    llvm::isa<llvm::FPToUIInst>(UI) || isNanPropagatingFpOp(UI)) {
                  continue;
                }
                if (const auto *BC = llvm::dyn_cast<llvm::BitCastInst>(UI);
                    BC && isNanInvariantBitcastUse(BC)) {
                  continue;
                }
                onlyPayloadInsensitiveUses = false;
                break;
              }
            }
            if (anyDirty && (allSafe || onlyPayloadInsensitiveUses)) {
              mayDirty.insert(PN);
              grew = true;
            }
          } else if (auto *Sel = llvm::dyn_cast<llvm::SelectInst>(&I)) {
            if (matchedSelects.count(Sel)) continue;
            llvm::Value *tv = Sel->getTrueValue();
            llvm::Value *fv = Sel->getFalseValue();
            bool tDirty = llvm::isa<llvm::Instruction>(tv) && mayDirty.count(llvm::cast<llvm::Instruction>(tv));
            bool fDirty = llvm::isa<llvm::Instruction>(fv) && mayDirty.count(llvm::cast<llvm::Instruction>(fv));
            const auto &facts = getFactsForBB(&BB);
            if ((tDirty || fDirty) &&
                (tDirty || isNonNaNConstFP(tv) || isProvenSafeBoundedFp(tv, facts)) &&
                (fDirty || isNonNaNConstFP(fv) || isProvenSafeBoundedFp(fv, facts))) {
              mayDirty.insert(Sel);
              grew = true;
            }
          } else if (isNanPropagatingFpOp(&I)) {
            bool anyOpDirty = false;
            for (const llvm::Use &op : I.operands()) {
              if (auto *oi = llvm::dyn_cast<llvm::Instruction>(op.get()); oi && mayDirty.count(oi)) {
                anyOpDirty = true;
                break;
              }
            }
            if (anyOpDirty) {
              mayDirty.insert(&I);
              grew = true;
            }
          }
        }
      }
    }

    auto isInternalSafeUse = [&](llvm::Use &U) -> bool {
      auto *Usr = llvm::dyn_cast<llvm::Instruction>(U.getUser());
      if (!Usr) return false;
      if (llvm::isa<llvm::FCmpInst>(Usr)) return true;
      if (llvm::isa<llvm::FPToSIInst>(Usr) || llvm::isa<llvm::FPToUIInst>(Usr)) return true;
      if (const auto *BC = llvm::dyn_cast<llvm::BitCastInst>(Usr)) {
        if (isNanInvariantBitcastUse(BC)) return true;
      }
      if (auto *SI = llvm::dyn_cast<llvm::SelectInst>(Usr)) {
        auto mit = matchedSelects.find(SI);
        if (mit != matchedSelects.end() && mit->second == U.get()) return true;
        if (mayDirty.count(SI) && (U.getOperandNo() == 1 || U.getOperandNo() == 2)) return true;
        return false;
      }
      if (llvm::isa<llvm::PHINode>(Usr)) return mayDirty.count(Usr) != 0;
      if (isNanPropagatingFpOp(Usr)) return mayDirty.count(Usr) != 0;
      return false;
    };

    struct BoundaryEdge {
      llvm::Use *use;
      llvm::Instruction *val;
    };
    llvm::SmallVector<BoundaryEdge, 32> boundaryEdges;
    for (llvm::Instruction *V : mayDirty) {
      for (llvm::Use &U : V->uses()) {
        if (!isInternalSafeUse(U)) {
          boundaryEdges.push_back({&U, V});
        }
      }
    }

    std::map<std::pair<llvm::Value *, llvm::Instruction *>, llvm::Value *> insertedAtInst;
    for (const auto &edge : boundaryEdges) {
      auto *Usr = llvm::cast<llvm::Instruction>(edge.use->getUser());
      llvm::Instruction *insertBefore = Usr;
      if (auto *PN = llvm::dyn_cast<llvm::PHINode>(Usr)) {
        llvm::BasicBlock *predBB = PN->getIncomingBlock(*edge.use);
        insertBefore = predBB->getTerminator();
      }
      auto key = std::make_pair(static_cast<llvm::Value *>(edge.val), insertBefore);
      auto it = insertedAtInst.find(key);
      llvm::Value *cleanV = nullptr;
      if (it != insertedAtInst.end()) {
        cleanV = it->second;
      } else {
        llvm::IRBuilder<> B(insertBefore);
        cleanV = emitCanonicalNanAt(B, edge.val);
        insertedAtInst[key] = cleanV;
      }
      edge.use->set(cleanV);
    }

    for (llvm::SelectInst *SI : matchedOrder) {
      llvm::Value *liveSrc = isCanonQNaNConst(SI->getTrueValue()) ? SI->getFalseValue() : SI->getTrueValue();
      auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
      SI->replaceAllUsesWith(liveSrc);
      SI->eraseFromParent();
      if (FC && FC->use_empty()) FC->eraseFromParent();
    }

    return llvm::PreservedAnalyses::none();
  }
};

bool isPureNoGcExternSym(llvm::StringRef name) {
  if (name == "__tsfg_rt_alloc_compact_obj") return false;
  if (name.starts_with("tsfg_rt_det_")) return true;
  if (name.starts_with("__tsfg_rt_")) return true;
  if (name == "__tsfg_noalias_view_ptr") return true;
  if (name == "tsfg_rt_string_view_byte_len" || name == "tsfg_rt_string_view_byte_at" ||
      name == "tsfg_rt_map_has_i32" || name == "tsfg_rt_set_has_i32" ||
      name == "tsfg_rt_map_has_ref" || name == "tsfg_rt_set_has_ref" ||
      name == "tsfg_rt_vec4_pack" || name == "tsfg_rt_vec4_unpack" ||
      name == "tsfg_rt_mat4_pack" || name == "tsfg_rt_mat4_unpack") {
    return true;
  }
  return name == "tsfg_rt_fuel_step" || name == "tsfg_rt_get_trap" ||
         name == "tsfg_rt_has_exc" || name == "tsfg_rt_set_trap" ||
         name == "tsfg_rt_record_aot_frame" || name == "tsfg_rt_div_i32" ||
         name == "tsfg_rt_rem_i32" || name == "tsfg_rt_div_i64" ||
         name == "tsfg_rt_rem_i64" || name == "tsfg_rt_shift_check" ||
         name == "tsfg_rt_scratch_span_len_h" || name == "tsfg_rt_scratch_span_get_h" ||
         name == "tsfg_rt_scratch_span_set_h" || name == "tsfg_rt_byte_op" ||
         name == "tsfg_rt_span_len" || name == "tsfg_rt_span_is_mutable" ||
         name == "tsfg_rt_array_len" ||
         name == "tsfg_rt_round_f16" || name == "tsfg_rt_f16_to_u16_bits" ||
         name == "tsfg_rt_u16_bits_to_f16" || name == "floor" ||
         name == "ceil" || name == "trunc";
}

bool llvmFnNeverTouchesGcOrShadowFrame(const llvm::Function &f,
                                       const std::vector<bool> &pureScalarNoGcMask,
                                       llvm::StringRef fnSymPrefix) {
  for (const auto &bb : f) {
    for (const auto &inst : bb) {
      const auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst);
      if (!cb) continue;
      const llvm::Function *callee = cb->getCalledFunction();
      if (!callee) return false;
      if (callee->isIntrinsic()) continue;
      llvm::StringRef cname = callee->getName();
      if (isPureNoGcExternSym(cname)) continue;
      if (!callee->isDeclaration() && cname.starts_with(fnSymPrefix)) {
        uint64_t idx = 0;
        if (!cname.drop_front(fnSymPrefix.size()).getAsInteger(10, idx) &&
            idx < pureScalarNoGcMask.size() && pureScalarNoGcMask[static_cast<size_t>(idx)]) {
          continue;
        }
      }
      return false;
    }
  }
  return true;
}

} // namespace

void annotateProvenNoAliasMetadata(const HirProgram &prog, llvm::Module &llvmMod,
                                   const std::vector<bool> &pureScalarNoGcMask,
                                   LoopSimdPipelineReport &report,
                                   const std::string &staticPrefix) {
  llvm::LLVMContext &ctx = llvmMod.getContext();
  llvm::MDBuilder mdb(ctx);

  for (const auto &k : report.ecsKernels) {
    if (!k.symV2.empty()) {
      if (auto *f = llvmMod.getFunction(k.symV2); f && !f->isDeclaration()) report.noaliasAnnotatedFns++;
    }
    if (!k.symAvx2.empty()) {
      if (auto *f = llvmMod.getFunction(k.symAvx2); f && !f->isDeclaration()) report.noaliasAnnotatedFns++;
    }
    if (!k.symWasmSimd128.empty()) {
      if (auto *f = llvmMod.getFunction(k.symWasmSimd128); f && !f->isDeclaration()) report.noaliasAnnotatedFns++;
    }
    if (!k.symNeon.empty()) {
      if (auto *f = llvmMod.getFunction(k.symNeon); f && !f->isDeclaration()) report.noaliasAnnotatedFns++;
    }
  }

  const std::string fnSymPrefix =
      staticPrefix.empty() ? std::string("tsfg_hot_fn_") : (staticPrefix + "fn_");

  for (size_t i = 0; i < prog.functions.size(); ++i) {
    if (i >= pureScalarNoGcMask.size() || !pureScalarNoGcMask[i]) continue;
    std::string sym = fnSymPrefix + std::to_string(i);
    llvm::Function *f = llvmMod.getFunction(sym);
    if (!f || f->isDeclaration() || f->arg_size() != 5) continue;
    if (!llvmFnNeverTouchesGcOrShadowFrame(*f, pureScalarNoGcMask, fnSymPrefix)) continue;

    f->addParamAttr(0, llvm::Attribute::NoAlias);
    f->addParamAttr(4, llvm::Attribute::NoAlias);

    llvm::MDNode *dom = mdb.createAnonymousAliasScopeDomain(sym + ".pure");
    llvm::MDNode *outScope = mdb.createAnonymousAliasScope(dom, "out_val");
    llvm::MDNode *engScope = mdb.createAnonymousAliasScope(dom, "eng");
    llvm::MDNode *outScopeList = llvm::MDNode::get(ctx, {outScope});
    llvm::MDNode *engScopeList = llvm::MDNode::get(ctx, {engScope});
    llvm::Value *outArg = f->getArg(4);
    for (auto &bb : *f) {
      for (auto &inst : bb) {
        if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&inst)) {
          llvm::Value *ptr = st->getPointerOperand()->stripPointerCasts();
          if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(ptr)) {
            ptr = gep->getPointerOperand()->stripPointerCasts();
          }
          if (ptr == outArg) {
            st->setMetadata(llvm::LLVMContext::MD_alias_scope, outScopeList);
            st->setMetadata(llvm::LLVMContext::MD_noalias, engScopeList);
          }
        }
      }
    }
    report.noaliasAnnotatedFns++;
  }
}

namespace {

void sinkShadowFramePastZeroRootLeafExitInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::BasicBlock &entry = F.getEntryBlock();

  llvm::CallInst *pushCall = nullptr;
  for (auto &I : entry) {
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I)) {
      if (auto *callee = ci->getCalledFunction();
          callee && callee->getName() == "tsfg_rt_push_shadow_frame" && ci->arg_size() == 2) {
        pushCall = ci;
        break;
      }
    }
  }
  if (!pushCall) return;

  auto *sfAlloca = llvm::dyn_cast<llvm::AllocaInst>(pushCall->getArgOperand(1)->stripPointerCasts());
  if (!sfAlloca) return;

  llvm::AllocaInst *frameMemAlloca = nullptr;
  llvm::MemSetInst *frameMemset = nullptr;
  llvm::SmallPtrSet<llvm::Instruction *, 16> sfSetupSet;

  for (auto &I : entry) {
    if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(&I)) {
      if (gep->getPointerOperand()->stripPointerCasts() == sfAlloca) {
        bool onlyEntryStores = !gep->use_empty();
        for (llvm::User *u : gep->users()) {
          auto *st = llvm::dyn_cast<llvm::StoreInst>(u);
          if (!st || st->getParent() != &entry || st->getPointerOperand() != gep) {
            onlyEntryStores = false;
            break;
          }
          if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(st->getValueOperand()->stripPointerCasts())) {
            frameMemAlloca = ai;
          }
        }
        if (!onlyEntryStores) return;
        sfSetupSet.insert(gep);
        for (llvm::User *u : gep->users()) sfSetupSet.insert(llvm::cast<llvm::Instruction>(u));
      }
    }
  }
  if (!frameMemAlloca) return;

  for (auto &I : entry) {
    if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I)) {
      if (msi->getDest()->stripPointerCasts() == frameMemAlloca) {
        frameMemset = msi;
        break;
      }
    }
  }
  if (!frameMemset) return;

  sfSetupSet.insert(frameMemset);
  sfSetupSet.insert(pushCall);
  llvm::SmallVector<llvm::Instruction *, 16> sfSetupInsts;
  for (auto &I : entry) {
    if (sfSetupSet.count(&I)) sfSetupInsts.push_back(&I);
  }

  llvm::SmallPtrSet<llvm::Instruction *, 32> frameAddrGeps;
  bool addedGep = true;
  while (addedGep) {
    addedGep = false;
    for (auto &I : entry) {
      auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(&I);
      if (!gep || frameAddrGeps.count(gep)) continue;
      llvm::Value *base = gep->getPointerOperand()->stripPointerCasts();
      if (base == frameMemAlloca ||
          (llvm::isa<llvm::Instruction>(base) && frameAddrGeps.count(llvm::cast<llvm::Instruction>(base)))) {
        frameAddrGeps.insert(gep);
        addedGep = true;
      }
    }
  }

  llvm::BasicBlock *normalExitBlk = nullptr;
  llvm::BasicBlock *abnormalExitBlk = nullptr;
  llvm::BasicBlock *trapExitBlk = nullptr;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      llvm::StringRef cn = ci->getCalledFunction()->getName();
      if (cn == "tsfg_rt_pop_shadow_frame") {
        bool hasTrapQuery = false;
        for (auto &J : BB) {
          if (auto *cj = llvm::dyn_cast<llvm::CallInst>(&J);
              cj && cj->getCalledFunction() && cj->getCalledFunction()->getName() == "tsfg_rt_get_trap") {
            hasTrapQuery = true;
            break;
          }
        }
        if (hasTrapQuery) {
          if (abnormalExitBlk) return;
          abnormalExitBlk = &BB;
        } else {
          if (normalExitBlk) return;
          normalExitBlk = &BB;
        }
      } else if (cn == "tsfg_rt_record_aot_frame") {
        if (trapExitBlk) return;
        trapExitBlk = &BB;
      }
    }
  }
  if (!normalExitBlk || !abnormalExitBlk || !trapExitBlk) return;
  if (!normalExitBlk->phis().empty() || !abnormalExitBlk->phis().empty() || !trapExitBlk->phis().empty()) {
    return;
  }
  auto *trapTerm = llvm::dyn_cast<llvm::BranchInst>(trapExitBlk->getTerminator());
  if (!trapTerm || !trapTerm->isUnconditional() || trapTerm->getSuccessor(0) != abnormalExitBlk) {
    return;
  }

  llvm::BasicBlock *splitBlk = nullptr;
  auto *entryBr = llvm::dyn_cast<llvm::BranchInst>(entry.getTerminator());
  if (!entryBr || !entryBr->isConditional()) return;
  if (entryBr->getSuccessor(0) == trapExitBlk) {
    splitBlk = entryBr->getSuccessor(1);
  } else if (entryBr->getSuccessor(1) == trapExitBlk) {
    splitBlk = entryBr->getSuccessor(0);
  } else {
    splitBlk = &entry;
  }
  if (splitBlk != &entry && splitBlk->getSinglePredecessor() != &entry) return;

  auto *splitBr = llvm::dyn_cast<llvm::BranchInst>(splitBlk->getTerminator());
  if (!splitBr || !splitBr->isConditional()) return;

  auto isFrameOrSfValue = [&](const llvm::Value *v) -> bool {
    if (!v) return false;
    const llvm::Value *s = v->stripPointerCasts();
    if (s == sfAlloca || s == frameMemAlloca) return true;
    if (const auto *inst = llvm::dyn_cast<llvm::Instruction>(s)) {
      if (frameAddrGeps.count(inst)) return true;
    }
    return false;
  };

  auto blockIsZeroRootSafe = [&](llvm::BasicBlock *BB, bool isEntryBlk) -> bool {
    for (auto &I : *BB) {
      if (isEntryBlk && (sfSetupSet.count(&I) || frameAddrGeps.count(&I) || &I == sfAlloca || &I == frameMemAlloca)) {
        continue;
      }
      for (const auto &op : I.operands()) {
        if (isFrameOrSfValue(op.get())) return false;
      }
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        auto *callee = cb->getCalledFunction();
        if (!callee) return false;
        if (callee->isIntrinsic()) continue;
        llvm::StringRef cn = callee->getName();
        if (cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
            cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_alloc_obj" || cn == "__tsfg_rt_alloc_compact_obj" ||
            cn.starts_with("__tsfg_rt_obj_") || cn.starts_with("tsfg_rt_obj_") ||
            cn.starts_with("__tsfg_ub_")) {
          continue;
        }
        return false;
      }
    }
    return true;
  };

  if (!blockIsZeroRootSafe(&entry, true)) return;
  if (splitBlk != &entry && !blockIsZeroRootSafe(splitBlk, false)) return;

  auto collectReachableNonExit = [&](llvm::BasicBlock *start,
                                     llvm::SmallPtrSetImpl<llvm::BasicBlock *> &visited) {
    llvm::SmallVector<llvm::BasicBlock *, 16> wl;
    if (start != normalExitBlk && start != trapExitBlk && start != abnormalExitBlk) {
      visited.insert(start);
      wl.push_back(start);
    }
    while (!wl.empty()) {
      llvm::BasicBlock *cur = wl.pop_back_val();
      for (llvm::BasicBlock *succ : llvm::successors(cur)) {
        if (succ == normalExitBlk || succ == trapExitBlk || succ == abnormalExitBlk) continue;
        if (visited.insert(succ).second) wl.push_back(succ);
      }
    }
  };

  auto tryArm = [&](unsigned leafIdx) -> bool {
    llvm::BasicBlock *leafEntry = splitBr->getSuccessor(leafIdx);
    llvm::BasicBlock *hotEntry = splitBr->getSuccessor(1u - leafIdx);
    if (leafEntry == hotEntry) return false;
    if (hotEntry == normalExitBlk || hotEntry == trapExitBlk || hotEntry == abnormalExitBlk) return false;
    if (hotEntry->getSinglePredecessor() != splitBlk) return false;

    llvm::SmallPtrSet<llvm::BasicBlock *, 16> leafBlocks;
    llvm::SmallPtrSet<llvm::BasicBlock *, 32> hotBlocks;
    collectReachableNonExit(leafEntry, leafBlocks);
    collectReachableNonExit(hotEntry, hotBlocks);
    if (leafBlocks.count(&entry) || leafBlocks.count(splitBlk)) return false;
    if (hotBlocks.count(&entry) || hotBlocks.count(splitBlk)) return false;
    for (llvm::BasicBlock *lb : leafBlocks) {
      if (hotBlocks.count(lb)) return false;
      if (!blockIsZeroRootSafe(lb, false)) return false;
    }

    llvm::Instruction *insertBefore = &*hotEntry->getFirstInsertionPt();
    for (llvm::Instruction *inst : sfSetupInsts) {
      inst->moveBefore(insertBefore);
    }

    auto stripPopSf = [](llvm::BasicBlock *BB) {
      llvm::SmallVector<llvm::CallInst *, 2> pops;
      for (auto &I : *BB) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
            ci && ci->getCalledFunction() && ci->getCalledFunction()->getName() == "tsfg_rt_pop_shadow_frame") {
          pops.push_back(ci);
        }
      }
      for (auto *ci : pops) ci->eraseFromParent();
    };
    auto remapClonedOps = [](llvm::BasicBlock *BB, llvm::ValueToValueMapTy &vm) {
      for (auto &I : *BB) {
        llvm::RemapInstruction(&I, vm, llvm::RF_NoModuleLevelChanges | llvm::RF_IgnoreMissingLocals);
      }
    };

    llvm::ValueToValueMapTy vmNorm, vmTrap, vmAbn;
    llvm::BasicBlock *noSfNorm = llvm::CloneBasicBlock(normalExitBlk, vmNorm, ".nosf", &F);
    remapClonedOps(noSfNorm, vmNorm);
    stripPopSf(noSfNorm);

    llvm::BasicBlock *noSfAbn = llvm::CloneBasicBlock(abnormalExitBlk, vmAbn, ".nosf", &F);
    remapClonedOps(noSfAbn, vmAbn);
    stripPopSf(noSfAbn);

    llvm::BasicBlock *noSfTrap = llvm::CloneBasicBlock(trapExitBlk, vmTrap, ".nosf", &F);
    remapClonedOps(noSfTrap, vmTrap);
    noSfTrap->getTerminator()->replaceSuccessorWith(abnormalExitBlk, noSfAbn);

    auto redirectExits = [&](llvm::BasicBlock *BB) {
      llvm::Instruction *term = BB->getTerminator();
      term->replaceSuccessorWith(normalExitBlk, noSfNorm);
      term->replaceSuccessorWith(trapExitBlk, noSfTrap);
      term->replaceSuccessorWith(abnormalExitBlk, noSfAbn);
    };
    redirectExits(&entry);
    if (splitBlk != &entry) redirectExits(splitBlk);
    for (llvm::BasicBlock *lb : leafBlocks) redirectExits(lb);
    return true;
  };

  if (!tryArm(0)) {
    (void)tryArm(1);
  }
}

void coalesceDominatedFuelStepsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  bool changed = true;
  while (changed) {
    changed = false;
    for (auto &B1 : F) {
      auto *br1 = llvm::dyn_cast<llvm::BranchInst>(B1.getTerminator());
      if (!br1 || !br1->isConditional()) continue;
      auto *cmp1 = llvm::dyn_cast<llvm::ICmpInst>(br1->getCondition());
      if (!cmp1) continue;
      auto *call1 = llvm::dyn_cast<llvm::CallInst>(cmp1->getOperand(0));
      auto *zero1 = llvm::dyn_cast<llvm::ConstantInt>(cmp1->getOperand(1));
      if (!call1 || !zero1 || !zero1->isZero() || !call1->hasOneUse()) continue;
      if (!call1->getCalledFunction() || call1->getCalledFunction()->getName() != "tsfg_rt_fuel_step") continue;
      auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(call1->getArgOperand(1));
      if (!c1) continue;

      llvm::BasicBlock *trapB = nullptr;
      llvm::BasicBlock *B2 = nullptr;
      if (cmp1->getPredicate() == llvm::ICmpInst::ICMP_NE) {
        trapB = br1->getSuccessor(0);
        B2 = br1->getSuccessor(1);
      } else if (cmp1->getPredicate() == llvm::ICmpInst::ICMP_EQ) {
        B2 = br1->getSuccessor(0);
        trapB = br1->getSuccessor(1);
      } else {
        continue;
      }
      if (!B2 || B2 == &B1 || B2->getSinglePredecessor() != &B1) continue;

      bool cleanTail1 = true;
      for (auto it = std::next(call1->getIterator()); it != B1.end(); ++it) {
        if (&*it != cmp1 && &*it != br1) { cleanTail1 = false; break; }
      }
      if (!cleanTail1) continue;

      llvm::CallInst *call2 = nullptr;
      bool safePrefix = true;
      for (auto &I : *B2) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I)) {
          if (ci->getCalledFunction() && ci->getCalledFunction()->getName() == "tsfg_rt_fuel_step") {
            call2 = ci;
            break;
          }
          safePrefix = false;
          break;
        }
        if (I.mayWriteToMemory() || I.mayThrow()) {
          safePrefix = false;
          break;
        }
      }
      if (!safePrefix || !call2 || !call2->hasOneUse()) continue;
      if (call2->getArgOperand(0) != call1->getArgOperand(0)) continue;
      auto *c2 = llvm::dyn_cast<llvm::ConstantInt>(call2->getArgOperand(1));
      if (!c2) continue;
      uint64_t sum = c1->getZExtValue() + c2->getZExtValue();
      if (sum > 0x7FFFFFFFULL) continue;

      auto *br2 = llvm::dyn_cast<llvm::BranchInst>(B2->getTerminator());
      if (!br2 || !br2->isConditional()) continue;
      auto *cmp2 = llvm::dyn_cast<llvm::ICmpInst>(br2->getCondition());
      if (!cmp2 || cmp2->getOperand(0) != call2 || !cmp2->hasOneUse()) continue;
      auto *zero2 = llvm::dyn_cast<llvm::ConstantInt>(cmp2->getOperand(1));
      if (!zero2 || !zero2->isZero()) continue;

      llvm::BasicBlock *trapB2 = nullptr;
      llvm::BasicBlock *B3 = nullptr;
      if (cmp2->getPredicate() == llvm::ICmpInst::ICMP_NE) {
        trapB2 = br2->getSuccessor(0);
        B3 = br2->getSuccessor(1);
      } else if (cmp2->getPredicate() == llvm::ICmpInst::ICMP_EQ) {
        B3 = br2->getSuccessor(0);
        trapB2 = br2->getSuccessor(1);
      } else {
        continue;
      }
      if (trapB2 != trapB || !B3) continue;

      bool cleanTail2 = true;
      for (auto it = std::next(call2->getIterator()); it != B2->end(); ++it) {
        if (&*it != cmp2 && &*it != br2) { cleanTail2 = false; break; }
      }
      if (!cleanTail2) continue;

      call1->setArgOperand(1, llvm::ConstantInt::get(c1->getType(), sum));
      llvm::BranchInst::Create(B3, br2);
      br2->eraseFromParent();
      cmp2->eraseFromParent();
      call2->eraseFromParent();
      changed = true;
      break;
    }
  }
}

} // namespace

void optimizePreInlineRuntimeCalls(llvm::Module &llvmMod, bool coalesceFuel) {
  for (auto &f : llvmMod) {
    if (f.isDeclaration()) continue;
    if (coalesceFuel) coalesceDominatedFuelStepsInFn(f);
    sinkShadowFramePastZeroRootLeafExitInFn(f);
  }
}


namespace {

bool isCanonNanScalarOrVecConst(const llvm::Value *v) {
  if (!v) return false;
  if (const auto *cfp = llvm::dyn_cast<llvm::ConstantFP>(v)) {
    llvm::APInt bits = cfp->getValueAPF().bitcastToAPInt();
    return (bits.getBitWidth() == 32 && bits.getZExtValue() == 0x7fc00000ULL) ||
           (bits.getBitWidth() == 64 && bits.getZExtValue() == 0x7ff8000000000000ULL);
  }
  if (const auto *c = llvm::dyn_cast<llvm::Constant>(v)) {
    if (c->getType()->isVectorTy()) {
      if (const llvm::Constant *splat = c->getSplatValue()) {
        return isCanonNanScalarOrVecConst(splat);
      }
    }
  }
  return false;
}

bool isAotCallPotentiallyGcTriggering(const llvm::Function &caller, const llvm::CallBase &cb) {
  const llvm::Function *callee = cb.getCalledFunction();
  if (!callee) return true;
  if (callee == &caller) return false; // Self-call alone does not force caller shadow frame on 0-root paths
  if (callee->isIntrinsic()) return false;
  if (cb.onlyReadsMemory() || callee->onlyReadsMemory()) return false;
  llvm::StringRef cn = callee->getName();
  if (cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
      cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame" ||
      cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
      cn == "tsfg_rt_obj_type_id" || cn == "tsfg_rt_obj_get_scalar" ||
      cn == "tsfg_rt_obj_set_scalar" || cn == "tsfg_rt_obj_get_ref" ||
      cn == "tsfg_rt_obj_set_ref" || cn == "tsfg_rt_array_len" ||
      cn == "tsfg_rt_array_get" || cn == "tsfg_rt_array_set" ||
      cn == "tsfg_rt_span_len" || cn == "tsfg_rt_span_get" || cn == "tsfg_rt_span_set" ||
      cn == "tsfg_rt_span_get_unchecked" || cn == "tsfg_rt_span_set_unchecked" ||
      cn == "tsfg_rt_span_release" || cn == "tsfg_rt_div_i32" || cn == "tsfg_rt_rem_i32" ||
      cn == "tsfg_rt_div_i64" || cn == "tsfg_rt_rem_i64" || cn == "tsfg_rt_shift_check" ||
      cn == "tsfg_rt_string_len" || cn == "tsfg_rt_string_view_byte_len" ||
      cn == "tsfg_rt_string_view_byte_at" || cn == "tsfg_rt_map_size" ||
      cn == "tsfg_rt_map_get" || cn == "tsfg_rt_map_get_i32" || cn == "tsfg_rt_map_get_ref" ||
      cn == "tsfg_rt_map_has" || cn == "tsfg_rt_map_has_i32" || cn == "tsfg_rt_map_has_ref" ||
      cn == "tsfg_rt_set_size" || cn == "tsfg_rt_set_has" || cn == "tsfg_rt_set_has_i32" ||
      cn == "tsfg_rt_set_has_ref" || cn == "tsfg_rt_scratch_mark_gen" ||
      cn == "tsfg_rt_scratch_rewind_gen" || cn == "tsfg_rt_scratch_span_len_h" ||
      cn == "tsfg_rt_scratch_span_get_h" || cn == "tsfg_rt_scratch_span_set_h" ||
      cn == "tsfg_rt_scratch_span_bytes" || cn == "tsfg_rt_scratch_write_op" ||
      cn.starts_with("__tsfg_rt_obj_") || cn == "__tsfg_rt_packed_arr_get" ||
      cn.starts_with("__tsfg_rt_scratch_") || cn == "__tsfg_rt_byte_op_fast" ||
      cn == "__tsfg_rt_str_strict_check" || cn == "__tsfg_noalias_view_ptr" ||
      cn.starts_with("tsfg_rt_det_")) {
    return false;
  }
  if (callee->hasFnAttribute("tsfg-no-gc")) return false;
  return true;
}


// ============================================================================
// R7 Tier-6 Post-Inline ShadowFrame Elimination/Merging/Tail-Loop/Sinking
// & Cross-Block SESE Dominated Fuel Coalescing
// ============================================================================

bool collectUnderlyingSfAllocas(llvm::Value *v, llvm::SmallVectorImpl<llvm::AllocaInst *> &out) {
  llvm::SmallVector<llvm::Value *, 8> wl{v};
  llvm::SmallPtrSet<llvm::Value *, 16> seen;
  while (!wl.empty()) {
    llvm::Value *cur = wl.pop_back_val()->stripPointerCasts();
    if (!seen.insert(cur).second) continue;
    if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(cur)) {
      if (llvm::find(out, ai) == out.end()) out.push_back(ai);
      continue;
    }
    if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
      if (pn->getNumIncomingValues() == 0) return false;
      for (unsigned i = 0; i < pn->getNumIncomingValues(); ++i) wl.push_back(pn->getIncomingValue(i));
      continue;
    }
    if (auto *si = llvm::dyn_cast<llvm::SelectInst>(cur)) {
      wl.push_back(si->getTrueValue());
      wl.push_back(si->getFalseValue());
      continue;
    }
    return false;
  }
  return !out.empty();
}

void tryCleanupUnusedShadowFrameAlloca(llvm::AllocaInst *sfAlloca) {
  if (!sfAlloca) return;
  llvm::SmallVector<llvm::Instruction *, 24> deadUsers;
  llvm::SmallVector<llvm::Value *, 12> worklist{sfAlloca};
  llvm::SmallPtrSet<llvm::Value *, 24> seen{sfAlloca};
  while (!worklist.empty()) {
    llvm::Value *cur = worklist.pop_back_val();
    for (llvm::User *u : cur->users()) {
      auto *inst = llvm::dyn_cast<llvm::Instruction>(u);
      if (!inst) return;
      if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
        if (st->getPointerOperand() != cur) return;
        deadUsers.push_back(st);
      } else if (llvm::isa<llvm::GetElementPtrInst>(inst) || llvm::isa<llvm::BitCastInst>(inst) ||
                 llvm::isa<llvm::PHINode>(inst) || llvm::isa<llvm::SelectInst>(inst)) {
        deadUsers.push_back(inst);
        if (seen.insert(inst).second) worklist.push_back(inst);
      } else if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(inst)) {
        if (ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
            ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end) {
          deadUsers.push_back(ii);
        } else {
          return;
        }
      } else {
        return;
      }
    }
  }
  // Break potential PHI cycles before erasing
  for (auto *inst : deadUsers) {
    if (llvm::isa<llvm::PHINode>(inst) || llvm::isa<llvm::SelectInst>(inst)) {
      inst->replaceAllUsesWith(llvm::PoisonValue::get(inst->getType()));
    }
  }
  bool progress = true;
  while (progress) {
    progress = false;
    for (auto *&inst : deadUsers) {
      if (inst && inst->getParent() && inst->use_empty()) {
        inst->eraseFromParent();
        inst = nullptr;
        progress = true;
      }
    }
  }
  if (sfAlloca->use_empty()) sfAlloca->eraseFromParent();
}

void eliminateZeroGcShadowFramesInModule(llvm::Module &llvmMod) {
  llvm::DenseMap<const llvm::Function *, bool> mayTriggerGc;
  for (const auto &F : llvmMod) {
    if (F.isDeclaration() || F.empty()) continue;
    bool directGc = false;
    for (const auto &BB : F) {
      for (const auto &I : BB) {
        const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
        if (!cb || cb->isInlineAsm()) continue;
        const llvm::Function *callee = cb->getCalledFunction();
        if (!callee) { directGc = true; break; }
        if (callee == &F || !callee->isDeclaration()) continue;
        if (isAotCallPotentiallyGcTriggering(F, *cb)) { directGc = true; break; }
      }
      if (directGc) break;
    }
    mayTriggerGc[&F] = directGc;
  }

  bool changed = true;
  while (changed) {
    changed = false;
    for (const auto &F : llvmMod) {
      if (F.isDeclaration() || F.empty() || mayTriggerGc[&F]) continue;
      for (const auto &BB : F) {
        for (const auto &I : BB) {
          const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
          if (!cb) continue;
          const llvm::Function *callee = cb->getCalledFunction();
          if (callee && callee != &F && !callee->isDeclaration() && mayTriggerGc.lookup(callee)) {
            mayTriggerGc[&F] = true;
            changed = true;
            break;
          }
        }
        if (mayTriggerGc[&F]) break;
      }
    }
  }

  for (auto &F : llvmMod) {
    if (F.isDeclaration() || F.empty() || mayTriggerGc[&F]) continue;
    if (F.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
    llvm::SmallVector<llvm::CallBase *, 8> sfCalls;
    llvm::SmallVector<llvm::AllocaInst *, 8> sfAllocas;
    for (auto &BB : F) {
      for (auto &I : BB) {
        auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
        if (!cb || !cb->getCalledFunction()) continue;
        llvm::StringRef cn = cb->getCalledFunction()->getName();
        if ((cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame") && cb->arg_size() >= 2) {
          collectUnderlyingSfAllocas(cb->getArgOperand(1), sfAllocas);
          sfCalls.push_back(cb);
        }
      }
    }
    for (auto *cb : sfCalls) cb->eraseFromParent();
    for (auto *ai : sfAllocas) tryCleanupUnusedShadowFrameAlloca(ai);
  }
}

bool isPureReturnMergeBlock(const llvm::BasicBlock *BB) {
  if (!BB || !llvm::isa<llvm::ReturnInst>(BB->getTerminator())) return false;
  for (const auto &I : *BB) {
    if (llvm::isa<llvm::PHINode>(&I) || llvm::isa<llvm::ReturnInst>(&I)) continue;
    if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
      if (!st->isVolatile() && !st->isAtomic()) {
        const llvm::Value *base = st->getPointerOperand()->stripInBoundsOffsets();
        if (llvm::isa<llvm::Argument>(base) || llvm::isa<llvm::AllocaInst>(base)) continue;
      }
    }
    if (I.mayHaveSideEffects() || I.mayReadFromMemory()) return false;
  }
  return true;
}

bool blockEndsAtFunctionExit(const llvm::BasicBlock *BB) {
  if (!BB) return false;
  const llvm::Instruction *term = BB->getTerminator();
  if (llvm::isa<llvm::ReturnInst>(term)) return true;
  if (const auto *br = llvm::dyn_cast<llvm::BranchInst>(term); br && br->isUnconditional()) {
    const llvm::BasicBlock *succ = br->getSuccessor(0);
    if (isPureReturnMergeBlock(succ)) return true;
  }
  return false;
}

struct ParsedShadowFrameInfo {
  llvm::AllocaInst *sfAlloca = nullptr;
  llvm::AllocaInst *frameMemAlloca = nullptr;
  uint64_t frameBytes = 0;
  llvm::StoreInst *frameLenStore = nullptr;
  llvm::StoreInst *frameMemStore = nullptr;
  llvm::SmallVector<llvm::CallInst *, 2> pushCalls;
  llvm::SmallVector<llvm::CallInst *, 4> popCalls;
  llvm::SmallVector<llvm::StoreInst *, 4> pcOffStores;
  llvm::SmallVector<llvm::StoreInst *, 8> otherSfStores;
  bool usesSharedPhiOrSelect = false;
};

bool inspectShadowFrameAlloca(llvm::Function &F, llvm::AllocaInst *sfAlloca, ParsedShadowFrameInfo &out) {
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  const unsigned ptrBits = DL.getPointerSizeInBits(0);
  const int64_t offPc = 8;
  const int64_t offFrameMem = 16;
  const int64_t offFrameLen = (ptrBits == 32) ? 20 : 24;
  const int64_t maxSfBytes = (ptrBits == 32) ? 28 : 40;

  out = ParsedShadowFrameInfo{};
  out.sfAlloca = sfAlloca;

  llvm::SmallVector<llvm::Use *, 24> worklist;
  llvm::SmallPtrSet<const llvm::Value *, 24> seenNodes{sfAlloca};
  for (llvm::Use &u : sfAlloca->uses()) worklist.push_back(&u);
  while (!worklist.empty()) {
    llvm::Use *u = worklist.pop_back_val();
    auto *inst = llvm::dyn_cast<llvm::Instruction>(u->getUser());
    if (!inst) return false;
    if (llvm::isa<llvm::GetElementPtrInst>(inst) || llvm::isa<llvm::BitCastInst>(inst)) {
      if (seenNodes.insert(inst).second) {
        for (llvm::Use &gu : inst->uses()) worklist.push_back(&gu);
      }
      continue;
    }
    if (llvm::isa<llvm::PHINode>(inst) || llvm::isa<llvm::SelectInst>(inst)) {
      out.usesSharedPhiOrSelect = true;
      if (seenNodes.insert(inst).second) {
        for (llvm::Use &gu : inst->uses()) worklist.push_back(&gu);
      }
      continue;
    }
    if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(inst)) {
      if (ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
          ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end ||
          ii->getIntrinsicID() == llvm::Intrinsic::memset) {
        continue;
      }
      return false;
    }
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(inst)) {
      auto *callee = ci->getCalledFunction();
      if (!callee || ci->arg_size() != 2 || u->getOperandNo() != 1) return false;
      if (callee->getName() == "tsfg_rt_push_shadow_frame") {
        if (llvm::find(out.pushCalls, ci) == out.pushCalls.end()) out.pushCalls.push_back(ci);
        continue;
      }
      if (callee->getName() == "tsfg_rt_pop_shadow_frame") {
        if (llvm::find(out.popCalls, ci) == out.popCalls.end()) out.popCalls.push_back(ci);
        continue;
      }
      return false;
    }
    if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
      if (u->getOperandNo() != 1) return false;
      llvm::APInt off(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
      const llvm::Value *base = st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true);
      if (base != sfAlloca) return false;
      int64_t byteOff = off.getSExtValue();
      if (byteOff < 0 || byteOff >= maxSfBytes) return false;
      if (byteOff == offFrameMem) {
        llvm::APInt fmOff(DL.getIndexTypeSizeInBits(st->getValueOperand()->getType()), 0);
        llvm::Value *fmBase = st->getValueOperand()->stripAndAccumulateConstantOffsets(DL, fmOff, true);
        auto *fm = llvm::dyn_cast<llvm::AllocaInst>(fmBase);
        if (!fm || !fmOff.isZero()) return false;
        if (out.frameMemAlloca && out.frameMemAlloca != fm) return false;
        out.frameMemAlloca = fm;
        out.frameMemStore = st;
      } else if (byteOff == offFrameLen) {
        auto *ci = llvm::dyn_cast<llvm::ConstantInt>(st->getValueOperand());
        if (!ci) return false;
        out.frameLenStore = st;
      } else if (byteOff == offPc) {
        out.pcOffStores.push_back(st);
      } else {
        out.otherSfStores.push_back(st);
      }
      continue;
    }
    return false;
  }

  if (!out.frameMemAlloca || out.pushCalls.empty()) return false;
  if (out.frameMemAlloca->getParent() != &F.getEntryBlock() || !out.frameMemAlloca->isStaticAlloca()) return false;
  auto allocSz = out.frameMemAlloca->getAllocationSize(DL);
  if (!allocSz || !allocSz->isFixed()) return false;
  out.frameBytes = allocSz->getFixedValue();
  if (out.frameBytes == 0 || (out.frameBytes % 16) != 0) return false;
  return true;
}

void stripLifetimesOnValueTree(llvm::Value *root) {
  llvm::SmallVector<llvm::IntrinsicInst *, 8> deadLife;
  llvm::SmallVector<llvm::Value *, 16> wl{root};
  llvm::SmallPtrSet<llvm::Value *, 16> seen{root};
  while (!wl.empty()) {
    llvm::Value *cur = wl.pop_back_val();
    for (llvm::User *u : cur->users()) {
      if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(u)) {
        if (ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
            ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end) {
          deadLife.push_back(ii);
        }
      } else if (llvm::isa<llvm::GetElementPtrInst>(u) || llvm::isa<llvm::BitCastInst>(u)) {
        if (seen.insert(u).second) wl.push_back(u);
      }
    }
  }
  for (auto *ii : deadLife) ii->eraseFromParent();
}

void mergeNestedShadowFramesInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;

  llvm::SmallVector<llvm::AllocaInst *, 8> sfOrder;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      llvm::StringRef cn = ci->getCalledFunction()->getName();
      if ((cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame") && ci->arg_size() == 2) {
        llvm::SmallVector<llvm::AllocaInst *, 4> leaves;
        if (!collectUnderlyingSfAllocas(ci->getArgOperand(1), leaves)) return;
        for (auto *ai : leaves) {
          if (llvm::find(sfOrder, ai) == sfOrder.end()) sfOrder.push_back(ai);
        }
      }
    }
  }
  if (sfOrder.size() <= 1) return;

  llvm::SmallVector<ParsedShadowFrameInfo, 8> parsed;
  llvm::SmallPtrSet<llvm::AllocaInst *, 8> seenFrameMems;
  int outerIdx = -1;
  for (size_t i = 0; i < sfOrder.size(); ++i) {
    ParsedShadowFrameInfo info;
    if (!inspectShadowFrameAlloca(F, sfOrder[i], info)) return;
    if (!seenFrameMems.insert(info.frameMemAlloca).second) return;
    if (!info.usesSharedPhiOrSelect && info.pushCalls.size() == 1 &&
        info.pushCalls[0]->getParent() == &F.getEntryBlock() &&
        info.frameLenStore && info.frameMemStore) {
      bool validOuter = true;
      for (llvm::CallInst *popC : info.popCalls) {
        if (!blockEndsAtFunctionExit(popC->getParent())) {
          validOuter = false;
          break;
        }
        bool seenPop = false;
        for (auto &J : *popC->getParent()) {
          if (&J == popC) { seenPop = true; continue; }
          if (!seenPop) continue;
          if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&J)) {
            if (!cb->getCalledFunction()) { validOuter = false; break; }
            llvm::StringRef cn = cb->getCalledFunction()->getName();
            if (cn != "tsfg_rt_get_trap" && cn != "tsfg_rt_has_exc" && !cb->getCalledFunction()->isIntrinsic()) {
              validOuter = false;
              break;
            }
          }
        }
        if (!validOuter) break;
      }
      if (validOuter && outerIdx < 0) {
        bool precedesAllInEntry = true;
        bool afterOuterPush = false;
        for (auto &J : F.getEntryBlock()) {
          if (&J == info.pushCalls[0]) { afterOuterPush = true; continue; }
          if (!afterOuterPush) {
            if (auto *cj = llvm::dyn_cast<llvm::CallInst>(&J);
                cj && cj->getCalledFunction() &&
                (cj->getCalledFunction()->getName() == "tsfg_rt_push_shadow_frame" ||
                 cj->getCalledFunction()->getName() == "tsfg_rt_pop_shadow_frame")) {
              precedesAllInEntry = false;
              break;
            }
          }
        }
        if (precedesAllInEntry) outerIdx = static_cast<int>(i);
      }
    }
    parsed.push_back(std::move(info));
  }
  if (outerIdx < 0) return;

  llvm::DominatorTree DT(F);
  llvm::LoopInfo LI(DT);

  ParsedShadowFrameInfo &outer = parsed[static_cast<size_t>(outerIdx)];
  llvm::MemSetInst *outerEntryMemset = nullptr;
  for (auto &I : F.getEntryBlock()) {
    if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I)) {
      if (msi->getDest()->stripPointerCasts() == outer.frameMemAlloca) {
        outerEntryMemset = msi;
        break;
      }
    }
  }

  uint64_t totalBytes = outer.frameBytes;
  llvm::SmallVector<uint64_t, 8> offsets(parsed.size(), 0);
  for (size_t i = 0; i < parsed.size(); ++i) {
    if (static_cast<int>(i) == outerIdx) continue;
    offsets[i] = totalBytes;
    totalBytes += parsed[i].frameBytes;
  }

  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *valTy = llvm::StructType::get(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, false);
  auto *arrTy = llvm::ArrayType::get(valTy, totalBytes / 16);

  for (size_t i = 0; i < parsed.size(); ++i) {
    stripLifetimesOnValueTree(parsed[i].frameMemAlloca);
    if (static_cast<int>(i) != outerIdx) stripLifetimesOnValueTree(parsed[i].sfAlloca);
  }

  for (size_t i = 0; i < parsed.size(); ++i) {
    if (static_cast<int>(i) == outerIdx) continue;
    llvm::SmallVector<llvm::MemSetInst *, 4> redundantMemsets;
    for (llvm::User *u : parsed[i].frameMemAlloca->users()) {
      if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(u)) {
        if (LI.getLoopFor(msi->getParent()) == nullptr) {
          redundantMemsets.push_back(msi);
        }
      }
    }
    for (auto *msi : redundantMemsets) msi->eraseFromParent();
  }

  // Insert unified frameMem alloca at very start of entry, and zero-initialize `totalBytes` right before
  // the first non-alloca/non-GEP instruction in `entry` so it precedes all slot stores even if InstCombine
  // previously expanded outer's small memset into inline zero stores!
  llvm::BasicBlock &entry = F.getEntryBlock();
  llvm::IRBuilder<> eb(&*entry.getFirstInsertionPt());
  auto *unifiedMem = eb.CreateAlloca(arrTy, nullptr, "tsfg.unified.framemem");
  unifiedMem->setAlignment(llvm::Align(16));
  llvm::IRBuilder<> pcB(outer.sfAlloca->getNextNode());
  llvm::Value *outerPcPtr = pcB.CreateInBoundsGEP(i8Ty, outer.sfAlloca, pcB.getInt64(8), "sf0.pc.ptr");

  outer.frameMemAlloca->replaceAllUsesWith(unifiedMem);
  outer.frameMemAlloca->eraseFromParent();
  outer.frameLenStore->setOperand(0, llvm::ConstantInt::get(outer.frameLenStore->getValueOperand()->getType(), totalBytes));

  llvm::SmallVector<llvm::Value *, 8> slicePtrs(parsed.size(), nullptr);
  for (size_t i = 0; i < parsed.size(); ++i) {
    if (static_cast<int>(i) == outerIdx) continue;
    slicePtrs[i] = eb.CreateInBoundsGEP(i8Ty, unifiedMem, eb.getInt64(offsets[i]), "tsfg.subframe");
  }

  if (outerEntryMemset) {
    outerEntryMemset->setLength(llvm::ConstantInt::get(outerEntryMemset->getLength()->getType(), totalBytes));
  } else {
    llvm::Instruction *memsetPt = nullptr;
    for (auto &I : entry) {
      if (llvm::isa<llvm::AllocaInst>(&I) || llvm::isa<llvm::GetElementPtrInst>(&I)) continue;
      memsetPt = &I;
      break;
    }
    llvm::IRBuilder<> mb(memsetPt ? memsetPt : entry.getTerminator());
    mb.CreateMemSet(unifiedMem, mb.getInt8(0), totalBytes, llvm::MaybeAlign(16));
  }

  llvm::SmallPtrSet<llvm::CallInst *, 16> erasedCalls;
  for (size_t i = 0; i < parsed.size(); ++i) {
    if (static_cast<int>(i) == outerIdx) continue;
    auto &inner = parsed[i];
    inner.frameMemAlloca->replaceAllUsesWith(slicePtrs[i]);
    inner.frameMemAlloca->eraseFromParent();

    for (llvm::StoreInst *pcSt : inner.pcOffStores) {
      if (pcSt && pcSt->getParent()) {
        llvm::IRBuilder<> sb(pcSt);
        sb.CreateStore(pcSt->getValueOperand(), outerPcPtr);
        pcSt->eraseFromParent();
      }
    }
    for (llvm::CallInst *c : inner.pushCalls) {
      if (erasedCalls.insert(c).second && c->getParent()) c->eraseFromParent();
    }
    for (llvm::CallInst *c : inner.popCalls) {
      if (erasedCalls.insert(c).second && c->getParent()) {
        if (!blockEndsAtFunctionExit(c->getParent())) {
          llvm::IRBuilder<> pb(c);
          pb.CreateMemSet(slicePtrs[i], pb.getInt8(0), inner.frameBytes, llvm::MaybeAlign(16));
        }
        c->eraseFromParent();
      }
    }
    if (inner.frameMemStore && inner.frameMemStore->getParent()) inner.frameMemStore->eraseFromParent();
    if (inner.frameLenStore && inner.frameLenStore->getParent()) inner.frameLenStore->eraseFromParent();
    for (llvm::StoreInst *st : inner.otherSfStores) {
      if (st && st->getParent()) st->eraseFromParent();
    }
  }
  for (size_t i = 0; i < parsed.size(); ++i) {
    if (static_cast<int>(i) == outerIdx) continue;
    tryCleanupUnusedShadowFrameAlloca(parsed[i].sfAlloca);
  }
}

void compactShadowFrameSlotsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::BasicBlock &entry = F.getEntryBlock();
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();

  llvm::AllocaInst *sfAlloca = nullptr;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      llvm::StringRef cn = ci->getCalledFunction()->getName();
      if ((cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame") && ci->arg_size() == 2) {
        auto *ai = llvm::dyn_cast<llvm::AllocaInst>(ci->getArgOperand(1)->stripPointerCasts());
        if (!ai) return;
        if (sfAlloca && sfAlloca != ai) return;
        sfAlloca = ai;
      }
    }
  }
  if (!sfAlloca) return;

  ParsedShadowFrameInfo info;
  if (!inspectShadowFrameAlloca(F, sfAlloca, info)) return;
  if (info.usesSharedPhiOrSelect || !info.frameMemStore || !info.frameLenStore) return;
  if (info.pushCalls.size() != 1 || info.pushCalls[0]->getParent() != &entry) return;

  llvm::AllocaInst *fm = info.frameMemAlloca;
  const uint64_t oldBytes = info.frameBytes;
  const size_t oldSlots = static_cast<size_t>(oldBytes / 16);
  if (oldSlots <= 1) return;

  struct FrameSlotAccess {
    llvm::Instruction *inst;
    bool isStore;
    size_t slot;
    uint64_t subOff;
  };

  llvm::SmallVector<FrameSlotAccess, 32> accesses;
  llvm::SmallVector<bool, 32> slotLive(oldSlots, false);
  struct SliceZeroMemset {
    llvm::MemSetInst *msi;
    size_t startSlot;
    size_t slotCount;
  };
  llvm::SmallVector<llvm::MemSetInst *, 2> entryMemsets;
  llvm::SmallVector<SliceZeroMemset, 8> sliceZeroMemsets;
  llvm::SmallVector<llvm::IntrinsicInst *, 8> lifetimes;
  llvm::SmallVector<llvm::Instruction *, 32> ptrChainInsts;

  llvm::SmallVector<llvm::Use *, 32> wl;
  llvm::SmallPtrSet<const llvm::Value *, 32> seenPtrs{fm};
  for (llvm::Use &u : fm->uses()) wl.push_back(&u);

  while (!wl.empty()) {
    llvm::Use *u = wl.pop_back_val();
    auto *inst = llvm::dyn_cast<llvm::Instruction>(u->getUser());
    if (!inst) return;
    if (llvm::isa<llvm::GetElementPtrInst>(inst) || llvm::isa<llvm::BitCastInst>(inst)) {
      if (seenPtrs.insert(inst).second) {
        ptrChainInsts.push_back(inst);
        for (llvm::Use &gu : inst->uses()) wl.push_back(&gu);
      }
      continue;
    }
    if (inst == info.frameMemStore) {
      if (u->getOperandNo() != 0 || u->get()->stripPointerCasts() != fm) return;
      continue;
    }
    if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(inst)) {
      auto iid = ii->getIntrinsicID();
      if (iid == llvm::Intrinsic::lifetime_start || iid == llvm::Intrinsic::lifetime_end) {
        lifetimes.push_back(ii);
        continue;
      }
      if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(ii)) {
        if (u->getOperandNo() != 0 || msi->isVolatile()) return;
        auto *valC = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
        auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength());
        if (!valC || !valC->isZero() || !lenC) return;
        llvm::APInt msOff(DL.getIndexTypeSizeInBits(msi->getRawDest()->getType()), 0);
        const llvm::Value *msBase = msi->getRawDest()->stripAndAccumulateConstantOffsets(DL, msOff, false);
        if (msBase != fm || msOff.isNegative()) return;
        const uint64_t mOff = msOff.getZExtValue();
        const uint64_t mLen = lenC->getZExtValue();
        if (msi->getParent() == &entry && mOff == 0 && mLen == oldBytes) {
          if (llvm::find(entryMemsets, msi) == entryMemsets.end()) entryMemsets.push_back(msi);
          continue;
        }
        if ((mOff % 16) != 0 || (mLen % 16) != 0 || mOff + mLen > oldBytes) return;
        sliceZeroMemsets.push_back({msi, static_cast<size_t>(mOff / 16), static_cast<size_t>(mLen / 16)});
        continue;
      }
      return;
    }
    if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
      if (st->isVolatile() || st->isAtomic() || u->getOperandNo() != 1) return;
      llvm::APInt byteOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
      const llvm::Value *base = st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, byteOff, false);
      if (base != fm || byteOff.isNegative()) return;
      const uint64_t off = byteOff.getZExtValue();
      const uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
      if (sz == 0 || off + sz > oldBytes || (off / 16) != ((off + sz - 1) / 16)) return;
      const size_t slot = static_cast<size_t>(off / 16);
      accesses.push_back({st, true, slot, off % 16});
      const llvm::Value *sv = st->getValueOperand();
      if (!(llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue())) {
        slotLive[slot] = true;
      }
      continue;
    }
    if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
      if (ld->isVolatile() || ld->isAtomic()) return;
      llvm::APInt byteOff(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
      const llvm::Value *base = ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, byteOff, false);
      if (base != fm || byteOff.isNegative()) return;
      const uint64_t off = byteOff.getZExtValue();
      const uint64_t sz = DL.getTypeStoreSize(ld->getType());
      if (sz == 0 || off + sz > oldBytes || (off / 16) != ((off + sz - 1) / 16)) return;
      accesses.push_back({ld, false, static_cast<size_t>(off / 16), off % 16});
      continue;
    }
    return;
  }

  llvm::SmallVector<size_t, 32> newSlotMap(oldSlots, 0);
  size_t liveCount = 0;
  for (size_t s = 0; s < oldSlots; ++s) {
    if (slotLive[s]) newSlotMap[s] = liveCount++;
  }
  const size_t newSlots = std::max<size_t>(1u, liveCount);
  const uint64_t newBytes = static_cast<uint64_t>(newSlots) * 16ULL;
  if (newBytes >= oldBytes) return;

  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *valTy = llvm::StructType::get(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, false);
  auto *arrTy = llvm::ArrayType::get(valTy, newSlots);

  llvm::IRBuilder<> eb(&*entry.getFirstInsertionPt());
  auto *newFm = eb.CreateAlloca(arrTy, nullptr, "tsfg.compact.framemem");
  newFm->setAlignment(llvm::Align(16));

  info.frameMemStore->setOperand(0, newFm);
  info.frameLenStore->setOperand(
      0, llvm::ConstantInt::get(info.frameLenStore->getValueOperand()->getType(), newBytes));

  llvm::Instruction *gepInsertBefore = newFm->getNextNode();
  while (gepInsertBefore && llvm::isa<llvm::AllocaInst>(gepInsertBefore)) {
    gepInsertBefore = gepInsertBefore->getNextNode();
  }
  llvm::IRBuilder<> gb(gepInsertBefore ? gepInsertBefore : entry.getTerminator());
  llvm::DenseMap<uint64_t, llvm::Value *> byteOffGepCache;
  auto getNewPtr = [&](uint64_t byteOff) -> llvm::Value * {
    if (byteOff == 0) return newFm;
    auto it = byteOffGepCache.find(byteOff);
    if (it != byteOffGepCache.end()) return it->second;
    llvm::Value *g = gb.CreateInBoundsGEP(i8Ty, newFm, gb.getInt64(byteOff), "tsfg.cslot");
    byteOffGepCache[byteOff] = g;
    return g;
  };

  if (!entryMemsets.empty()) {
    llvm::IRBuilder<> mb(entryMemsets[0]);
    mb.CreateMemSet(newFm, mb.getInt8(0), newBytes, llvm::MaybeAlign(16));
    for (auto *msi : entryMemsets) msi->eraseFromParent();
  } else {
    llvm::Instruction *memsetPt = nullptr;
    for (auto &I : entry) {
      if (llvm::isa<llvm::AllocaInst>(&I) || llvm::isa<llvm::GetElementPtrInst>(&I)) continue;
      memsetPt = &I;
      break;
    }
    llvm::IRBuilder<> mb(memsetPt ? memsetPt : entry.getTerminator());
    mb.CreateMemSet(newFm, mb.getInt8(0), newBytes, llvm::MaybeAlign(16));
  }

  for (const auto &acc : accesses) {
    if (!slotLive[acc.slot]) {
      if (!acc.isStore) {
        acc.inst->replaceAllUsesWith(llvm::Constant::getNullValue(acc.inst->getType()));
      }
      acc.inst->eraseFromParent();
    } else {
      const uint64_t newByteOff = static_cast<uint64_t>(newSlotMap[acc.slot]) * 16ULL + acc.subOff;
      llvm::Value *np = getNewPtr(newByteOff);
      if (acc.isStore) {
        llvm::cast<llvm::StoreInst>(acc.inst)->setOperand(1, np);
      } else {
        llvm::cast<llvm::LoadInst>(acc.inst)->setOperand(0, np);
      }
    }
  }

  for (const auto &szm : sliceZeroMemsets) {
    if (!szm.msi || !szm.msi->getParent()) continue;
    llvm::IRBuilder<> zb(szm.msi);
    for (size_t s = szm.startSlot; s < szm.startSlot + szm.slotCount; ++s) {
      if (!slotLive[s]) continue;
      const uint64_t newByteOff = static_cast<uint64_t>(newSlotMap[s]) * 16ULL;
      zb.CreateStore(llvm::Constant::getNullValue(valTy), getNewPtr(newByteOff));
    }
    szm.msi->eraseFromParent();
  }
  for (auto *ii : lifetimes) {
    if (ii->getParent()) ii->eraseFromParent();
  }
  bool erasedChain = true;
  while (erasedChain) {
    erasedChain = false;
    for (auto *pi : ptrChainInsts) {
      if (pi && pi->getParent() && pi->use_empty()) {
        pi->eraseFromParent();
        erasedChain = true;
      }
    }
  }
  if (fm->use_empty()) fm->eraseFromParent();
}

llvm::BasicBlock *skipPureForwardBlocks(llvm::BasicBlock *BB, llvm::BasicBlock *&lastPredInOut) {
  unsigned hops = 0;
  while (BB && hops++ < 8) {
    auto *br = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
    if (!br || !br->isUnconditional()) break;
    llvm::BasicBlock *next = br->getSuccessor(0);
    // Stop before a pure ReturnInst merge block if BB itself contains pop_shadow_frame or trap queries!
    bool hasCalls = false;
    bool hasOtherSideEffects = false;
    for (auto &I : *BB) {
      if (&I == br || llvm::isa<llvm::PHINode>(&I)) continue;
      if (llvm::isa<llvm::CallBase>(&I)) { hasCalls = true; break; }
      if (I.mayHaveSideEffects() || I.mayReadFromMemory()) { hasOtherSideEffects = true; break; }
    }
    if (hasCalls || hasOtherSideEffects || !BB->phis().empty()) break;
    lastPredInOut = BB;
    BB = next;
  }
  return BB;
}

bool matchUbZeroPairExitPath(llvm::BasicBlock *startBB, llvm::BasicBlock *fromPred) {
  llvm::BasicBlock *pred = fromPred;
  llvm::BasicBlock *BB = skipPureForwardBlocks(startBB, pred);
  if (!BB) return false;

  for (auto &I : *BB) {
    if (llvm::isa<llvm::PHINode>(&I) || &I == BB->getTerminator()) continue;
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I)) {
      if (!ci->getCalledFunction() || ci->getCalledFunction()->getName() != "tsfg_rt_pop_shadow_frame") {
        return false;
      }
      continue;
    }
    if (I.mayHaveSideEffects() || I.mayReadFromMemory()) return false;
  }

  llvm::Value *rv = nullptr;
  llvm::BasicBlock *retIncomingBlk = pred;
  if (auto *ret = llvm::dyn_cast<llvm::ReturnInst>(BB->getTerminator())) {
    rv = ret->getReturnValue();
    retIncomingBlk = pred;
  } else if (auto *br = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
             br && br->isUnconditional() && isPureReturnMergeBlock(br->getSuccessor(0))) {
    llvm::BasicBlock *retBB = br->getSuccessor(0);
    rv = llvm::cast<llvm::ReturnInst>(retBB->getTerminator())->getReturnValue();
    retIncomingBlk = BB;
  } else {
    return false;
  }
  if (!rv) return false;
  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(rv)) {
    int idx = pn->getBasicBlockIndex(retIncomingBlk);
    if (idx < 0) return false;
    rv = pn->getIncomingValue(static_cast<unsigned>(idx));
  }
  if (const auto *c = llvm::dyn_cast<llvm::Constant>(rv)) {
    return c->isNullValue();
  }
  return false;
}

bool matchUbAbnormalExitPath(llvm::BasicBlock *startBB, llvm::BasicBlock * /*fromPred*/) {
  if (!startBB) return false;
  llvm::DenseMap<const llvm::BasicBlock *, uint8_t> color; // 1 = gray, 2 = black
  unsigned visitedCount = 0;
  bool hasTrapRead = false;

  std::function<bool(const llvm::BasicBlock *)> dfs = [&](const llvm::BasicBlock *cur) -> bool {
    if (!cur) return false;
    auto it = color.find(cur);
    if (it != color.end()) {
      return it->second == 2; // reject backedges/cycles
    }
    if (++visitedCount > 10) return false;
    color[cur] = 1;

    for (const auto &I : *cur) {
      if (llvm::isa<llvm::PHINode>(&I) || &I == cur->getTerminator()) continue;
      if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        const llvm::Function *ce = cb->getCalledFunction();
        if (!ce) return false;
        if (ce->isIntrinsic()) continue;
        llvm::StringRef cn = ce->getName();
        if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" || cn == "tsfg_rt_record_aot_frame") {
          hasTrapRead = true;
          continue;
        }
        if (cn == "tsfg_rt_pop_shadow_frame") continue;
        return false;
      }
      if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
        if (!st->isVolatile() && !st->isAtomic() &&
            llvm::isa<llvm::AllocaInst>(st->getPointerOperand()->stripInBoundsOffsets())) {
          continue;
        }
        return false;
      }
      if (I.mayWriteToMemory() || I.mayThrow()) return false;
    }

    if (blockEndsAtFunctionExit(cur)) {
      color[cur] = 2;
      return true;
    }
    const auto *bi = llvm::dyn_cast<llvm::BranchInst>(cur->getTerminator());
    if (!bi) return false;
    for (const llvm::BasicBlock *succ : llvm::successors(cur)) {
      if (!dfs(succ)) return false;
    }
    color[cur] = 2;
    return true;
  };

  return dfs(startBB) && hasTrapRead;
}

bool isSelfCallStatusCheck(llvm::CallInst *selfCall, llvm::BranchInst *br) {
  if (!br || !br->isConditional()) return false;
  auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
  if (!cmp) return false;

  bool afterCall = false;
  for (auto &I : *selfCall->getParent()) {
    if (&I == selfCall) { afterCall = true; continue; }
    if (!afterCall || &I == br) continue;
    if (I.mayHaveSideEffects() || I.mayReadFromMemory()) return false;
  }

  llvm::BasicBlock *callBB = selfCall->getParent();
  llvm::BasicBlock *s0 = br->getSuccessor(0);
  llvm::BasicBlock *s1 = br->getSuccessor(1);
  bool pathsMatch = (matchUbAbnormalExitPath(s0, callBB) && matchUbZeroPairExitPath(s1, callBB)) ||
                    (matchUbAbnormalExitPath(s1, callBB) && matchUbZeroPairExitPath(s0, callBB));
  if (!pathsMatch) return false;

  llvm::Value *lhs = cmp->getOperand(0);
  if (!llvm::isa<llvm::ConstantInt>(cmp->getOperand(1))) return false;
  llvm::ExtractValueInst *ev = nullptr;
  if (auto *sh = llvm::dyn_cast<llvm::BinaryOperator>(lhs)) {
    if (sh->getOpcode() == llvm::Instruction::LShr) {
      ev = llvm::dyn_cast<llvm::ExtractValueInst>(sh->getOperand(0));
    }
  } else if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(lhs)) {
    if (auto *sh = llvm::dyn_cast<llvm::BinaryOperator>(tr->getOperand(0));
        sh && sh->getOpcode() == llvm::Instruction::LShr) {
      ev = llvm::dyn_cast<llvm::ExtractValueInst>(sh->getOperand(0));
    }
  } else {
    ev = llvm::dyn_cast<llvm::ExtractValueInst>(lhs);
  }
  return ev && ev->getAggregateOperand() == selfCall && ev->getNumIndices() == 1 && ev->getIndices()[0] == 0;
}

bool eliminateSelfTailRecursionInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return false;
  if (!F.getName().starts_with("__tsfg_ub_") || F.arg_size() < 2) return false;

  for (auto &BB : F) {
    for (auto &I : BB) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        if (auto *callee = cb->getCalledFunction()) {
          llvm::StringRef cn = callee->getName();
          if (cn == "tsfg_rt_span_release" || cn == "tsfg_rt_scratch_rewind_gen" ||
              cn == "tsfg_rt_pop_exc_handler" || cn == "tsfg_rt_push_exc_handler") {
            return false;
          }
        }
      }
    }
  }

  llvm::SmallVector<llvm::CallInst *, 4> tailCalls;
  for (auto &BB : F) {
    auto *br = llvm::dyn_cast<llvm::BranchInst>(BB.getTerminator());
    if (!br || !br->isConditional()) continue;
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || ci->getCalledFunction() != &F || ci->arg_size() != F.arg_size()) continue;
      if (ci->getArgOperand(0) != F.getArg(0)) continue;
      if (isSelfCallStatusCheck(ci, br)) {
        tailCalls.push_back(ci);
        break;
      }
    }
  }
  if (tailCalls.empty()) return false;

  llvm::BasicBlock &entry = F.getEntryBlock();
  llvm::CallInst *entryPushSf = nullptr;
  llvm::AllocaInst *frameMem0 = nullptr;
  uint64_t frameBytes0 = 0;
  ParsedShadowFrameInfo sf0Info;

  for (auto &I : entry) {
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        ci && ci->getCalledFunction() && ci->getCalledFunction()->getName() == "tsfg_rt_push_shadow_frame") {
      entryPushSf = ci;
      if (auto *sfAi = llvm::dyn_cast<llvm::AllocaInst>(ci->getArgOperand(1)->stripPointerCasts())) {
        if (!inspectShadowFrameAlloca(F, sfAi, sf0Info)) return false;
        frameMem0 = sf0Info.frameMemAlloca;
        frameBytes0 = sf0Info.frameBytes;
      } else {
        return false;
      }
      break;
    }
  }

  llvm::Instruction *firstParamUser = nullptr;
  for (auto &I : entry) {
    for (const llvm::Use &op : I.operands()) {
      if (auto *arg = llvm::dyn_cast<llvm::Argument>(op.get()); arg && arg->getArgNo() >= 1) {
        firstParamUser = &I;
        break;
      }
    }
    if (firstParamUser) break;
  }

  if (entryPushSf && firstParamUser && firstParamUser->comesBefore(entryPushSf)) {
    // Verify no GC-triggering or unknown call precedes `entryPushSf` in `entry`.
    for (auto &I : entry) {
      if (&I == entryPushSf) break;
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        const llvm::Function *ce = cb->getCalledFunction();
        if (!ce || !ce->isIntrinsic()) return false;
      }
    }
    // Collect all `entry` instructions required to zero `frameMem0`, initialize `sf0`, and call `entryPushSf`.
    llvm::SmallVector<llvm::Instruction *, 16> hoistRoots;
    for (auto &I : entry) {
      if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I)) {
        if (msi->getDest()->stripInBoundsOffsets() == frameMem0) hoistRoots.push_back(msi);
      }
    }
    if (sf0Info.frameMemStore && sf0Info.frameMemStore->getParent() == &entry) hoistRoots.push_back(sf0Info.frameMemStore);
    if (sf0Info.frameLenStore && sf0Info.frameLenStore->getParent() == &entry) hoistRoots.push_back(sf0Info.frameLenStore);
    for (auto *st : sf0Info.pcOffStores) {
      if (st->getParent() == &entry) hoistRoots.push_back(st);
    }
    for (auto *st : sf0Info.otherSfStores) {
      if (st->getParent() == &entry) hoistRoots.push_back(st);
    }
    hoistRoots.push_back(entryPushSf);

    llvm::SmallPtrSet<llvm::Instruction *, 24> hoistedSet;
    llvm::SmallVector<llvm::Instruction *, 24> topoHoist;
    std::function<bool(llvm::Instruction *)> collectDeps = [&](llvm::Instruction *inst) -> bool {
      if (inst->getParent() != &entry) return false;
      if (inst->comesBefore(firstParamUser) || hoistedSet.count(inst)) return true;
      for (const llvm::Use &op : inst->operands()) {
        if (auto *arg = llvm::dyn_cast<llvm::Argument>(op.get()); arg && arg->getArgNo() >= 1) {
          return false;
        }
        if (auto *depI = llvm::dyn_cast<llvm::Instruction>(op.get())) {
          if (!collectDeps(depI)) return false;
        }
      }
      hoistedSet.insert(inst);
      topoHoist.push_back(inst);
      return true;
    };
    for (llvm::Instruction *r : hoistRoots) {
      if (!collectDeps(r)) return false;
    }
    for (llvm::Instruction *inst : topoHoist) {
      inst->moveBefore(firstParamUser->getIterator());
    }
  }

  // Also keep all static `AllocaInst`s (and pure GEPs/BitCasts on them that don't use `arg(1..N-1)`) in `entry`!
  llvm::Instruction *splitBefore = nullptr;
  bool passedPush = (entryPushSf == nullptr);
  for (auto &I : entry) {
    if (&I == entryPushSf) {
      passedPush = true;
      continue;
    }
    if (!passedPush) continue;
    if (llvm::isa<llvm::AllocaInst>(&I)) {
      continue;
    }
    if ((llvm::isa<llvm::GetElementPtrInst>(&I) || llvm::isa<llvm::BitCastInst>(&I)) && &I != firstParamUser) {
      bool usesMoved = false;
      for (const llvm::Use &op : I.operands()) {
        if (auto *arg = llvm::dyn_cast<llvm::Argument>(op.get()); arg && arg->getArgNo() >= 1) { usesMoved = true; break; }
        if (auto *opI = llvm::dyn_cast<llvm::Instruction>(op.get()); opI && splitBefore && !opI->comesBefore(splitBefore)) { usesMoved = true; break; }
      }
      if (!usesMoved && !splitBefore) continue;
    }
    if (!splitBefore) splitBefore = &I;
  }
  if (!splitBefore) return false;
  // Ensure every `AllocaInst` in `entry` precedes `splitBefore`.
  for (auto &I : llvm::make_early_inc_range(entry)) {
    if (llvm::isa<llvm::AllocaInst>(&I) && !I.comesBefore(splitBefore)) {
      I.moveBefore(splitBefore->getIterator());
    }
  }

  llvm::BasicBlock *tailHdr = entry.splitBasicBlock(splitBefore, "tsfg.tail.hdr");
  llvm::IRBuilder<> hb(&*tailHdr->getFirstInsertionPt());
  llvm::SmallVector<llvm::PHINode *, 8> paramPhis;
  paramPhis.push_back(nullptr);
  for (unsigned k = 1; k < F.arg_size(); ++k) {
    llvm::Argument *arg = F.getArg(k);
    auto *pn = hb.CreatePHI(arg->getType(), 1 + tailCalls.size(), "tail.arg." + std::to_string(k));
    arg->replaceUsesWithIf(pn, [&](llvm::Use &U) {
      auto *ui = llvm::dyn_cast<llvm::Instruction>(U.getUser());
      return ui && ui->getParent() != &entry && ui != pn;
    });
    pn->addIncoming(arg, &entry);
    paramPhis.push_back(pn);
  }

  for (llvm::CallInst *tc : tailCalls) {
    llvm::BasicBlock *callBB = tc->getParent();
    auto *oldBr = llvm::cast<llvm::BranchInst>(callBB->getTerminator());
    llvm::BasicBlock *succ0 = oldBr->getSuccessor(0);
    llvm::BasicBlock *succ1 = oldBr->getSuccessor(1);
    succ0->removePredecessor(callBB);
    if (succ1 != succ0) succ1->removePredecessor(callBB);

    auto *backedgeBB = llvm::BasicBlock::Create(F.getContext(), "tsfg.tail.backedge", &F, tailHdr);
    llvm::IRBuilder<> bb(backedgeBB);
    if (frameMem0 && frameBytes0 > 0) {
      const llvm::DataLayout &DL = F.getParent()->getDataLayout();
      llvm::SmallVector<std::pair<llvm::Value *, llvm::Type *>, 16> livePtrStores;
      llvm::SmallPtrSet<llvm::Value *, 16> seenPtrs;
      bool canSelectiveZero = true;
      for (auto &scanBB : F) {
        for (auto &scanI : scanBB) {
          for (const llvm::Use &u : scanI.operands()) {
            llvm::APInt tmpOff(DL.getIndexTypeSizeInBits(frameMem0->getType()), 0);
            if (!u.get()->getType()->isPointerTy()) continue;
            if (u.get()->stripAndAccumulateConstantOffsets(DL, tmpOff, true) != frameMem0) continue;
            if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&scanI)) {
              if (st->getPointerOperand() == u.get() && !st->isVolatile() && !st->isAtomic()) {
                const llvm::Value *sv = st->getValueOperand();
                if (llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue()) {
                  continue;
                }
                llvm::Value *ptr = st->getPointerOperand();
                auto *ptrI = llvm::dyn_cast<llvm::Instruction>(ptr);
                if (ptr != frameMem0 && (!ptrI || ptrI->getParent() != &entry)) {
                  canSelectiveZero = false;
                } else if (seenPtrs.insert(ptr).second) {
                  livePtrStores.push_back({ptr, st->getValueOperand()->getType()});
                }
                continue;
              }
              if (&scanBB == &entry && st->getValueOperand()->stripPointerCasts() == frameMem0) {
                continue;
              }
            }
            if (llvm::isa<llvm::GetElementPtrInst>(&scanI) || llvm::isa<llvm::BitCastInst>(&scanI) ||
                llvm::isa<llvm::LoadInst>(&scanI)) {
              continue;
            }
            if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&scanI)) {
              if (&scanBB == &entry && msi->getDest()->stripPointerCasts() == frameMem0) continue;
            }
            canSelectiveZero = false;
          }
        }
      }
      if (canSelectiveZero && livePtrStores.size() <= 16) {
        for (auto &pr : livePtrStores) {
          bb.CreateStore(llvm::Constant::getNullValue(pr.second), pr.first);
        }
      } else {
        bb.CreateMemSet(frameMem0, bb.getInt8(0), frameBytes0, llvm::MaybeAlign(16));
      }
    }
    bb.CreateBr(tailHdr);

    for (unsigned k = 1; k < F.arg_size(); ++k) {
      paramPhis[k]->addIncoming(tc->getArgOperand(k), backedgeBB);
    }

    llvm::SmallVector<llvm::Instruction *, 8> toErase;
    bool fromCall = false;
    for (auto &I : *callBB) {
      if (&I == tc) fromCall = true;
      if (fromCall) toErase.push_back(&I);
    }
    llvm::BranchInst::Create(backedgeBB, callBB);
    for (auto it = toErase.rbegin(); it != toErase.rend(); ++it) {
      if (!(*it)->use_empty()) {
        (*it)->replaceAllUsesWith(llvm::PoisonValue::get((*it)->getType()));
      }
      (*it)->eraseFromParent();
    }
  }
  return true;
}

void sinkShadowFramePastAcyclicZeroGcExitsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::BasicBlock &entry = F.getEntryBlock();

  llvm::CallInst *pushCall = nullptr;
  for (auto &I : entry) {
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        ci && ci->getCalledFunction() && ci->getCalledFunction()->getName() == "tsfg_rt_push_shadow_frame" &&
        ci->arg_size() == 2) {
      pushCall = ci;
      break;
    }
  }
  if (!pushCall) return;
  auto *sfAlloca = llvm::dyn_cast<llvm::AllocaInst>(pushCall->getArgOperand(1)->stripPointerCasts());
  if (!sfAlloca) return;

  ParsedShadowFrameInfo sfInfo;
  if (!inspectShadowFrameAlloca(F, sfAlloca, sfInfo) || sfInfo.usesSharedPhiOrSelect || sfInfo.pushCalls.size() != 1) return;
  for (auto *st : sfInfo.pcOffStores) {
    if (st->getParent() != &entry) return;
  }

  llvm::SmallPtrSet<llvm::Instruction *, 16> sfEntryStores;
  if (sfInfo.frameMemStore) sfEntryStores.insert(sfInfo.frameMemStore);
  if (sfInfo.frameLenStore) sfEntryStores.insert(sfInfo.frameLenStore);
  for (auto *st : sfInfo.pcOffStores) sfEntryStores.insert(st);
  for (auto *st : sfInfo.otherSfStores) {
    if (st->getParent() != &entry) return;
    sfEntryStores.insert(st);
  }

  llvm::BasicBlock *normalExitBlk = nullptr;
  llvm::BasicBlock *abnormalExitBlk = nullptr;
  llvm::BasicBlock *trapExitBlk = nullptr;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      llvm::StringRef cn = ci->getCalledFunction()->getName();
      if (cn == "tsfg_rt_pop_shadow_frame") {
        bool hasTrapQuery = false;
        for (auto &J : BB) {
          if (auto *cj = llvm::dyn_cast<llvm::CallInst>(&J);
              cj && cj->getCalledFunction() && cj->getCalledFunction()->getName() == "tsfg_rt_get_trap") {
            hasTrapQuery = true;
            break;
          }
        }
        if (hasTrapQuery) {
          if (abnormalExitBlk) return;
          abnormalExitBlk = &BB;
        } else {
          if (normalExitBlk) return;
          normalExitBlk = &BB;
        }
      } else if (cn == "tsfg_rt_record_aot_frame") {
        if (trapExitBlk) return;
        trapExitBlk = &BB;
      }
    }
  }
  if (!normalExitBlk || !abnormalExitBlk || !trapExitBlk) return;
  if (!blockEndsAtFunctionExit(normalExitBlk) || !blockEndsAtFunctionExit(abnormalExitBlk)) {
    return;
  }
  if (!normalExitBlk->phis().empty() || !abnormalExitBlk->phis().empty() || !trapExitBlk->phis().empty()) return;
  auto *trapTerm = llvm::dyn_cast<llvm::BranchInst>(trapExitBlk->getTerminator());
  if (!trapTerm || !trapTerm->isUnconditional() || trapTerm->getSuccessor(0) != abnormalExitBlk) return;

  llvm::DominatorTree DT(F);
  llvm::LoopInfo LI(DT);
  if (LI.getLoopFor(&entry) != nullptr) return;

  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::MemSetInst *entryFrameMemset = nullptr;
  for (auto &I : entry) {
    if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I)) {
      if (msi->getDest()->stripPointerCasts() == sfInfo.frameMemAlloca && !msi->isVolatile()) {
        if (entryFrameMemset) return;
        entryFrameMemset = msi;
      }
    }
  }

  auto blockHasGcOrFrameTouch = [&](llvm::BasicBlock *BB) -> bool {
    for (auto &I : *BB) {
      if (&I == entryFrameMemset || sfEntryStores.count(&I) || &I == pushCall) continue;
      if (BB == &entry && (llvm::isa<llvm::AllocaInst>(&I) || llvm::isa<llvm::GetElementPtrInst>(&I) ||
                           llvm::isa<llvm::BitCastInst>(&I))) {
        continue;
      }
      for (const llvm::Use &op : I.operands()) {
        if (!op.get()->getType()->isPointerTy()) continue;
        llvm::APInt offTmp(DL.getIndexTypeSizeInBits(op.get()->getType()), 0);
        if (op.get()->stripAndAccumulateConstantOffsets(DL, offTmp, true) == sfInfo.frameMemAlloca) {
          return true;
        }
      }
      auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb) continue;
      const llvm::Function *callee = cb->getCalledFunction();
      if (!callee || callee == &F) return true;
      if (isAotCallPotentiallyGcTriggering(F, *cb)) return true;
    }
    return false;
  };
  if (blockHasGcOrFrameTouch(&entry)) return;

  llvm::SmallPtrSet<llvm::BasicBlock *, 16> Z;
  for (auto &BB : F) {
    if (&BB == normalExitBlk || &BB == trapExitBlk || &BB == abnormalExitBlk) continue;
    if (LI.getLoopFor(&BB) != nullptr) continue;
    if (blockHasGcOrFrameTouch(&BB)) continue;
    if (!DT.dominates(&entry, &BB)) continue;
    Z.insert(&BB);
  }
  bool shrunk = true;
  while (shrunk) {
    shrunk = false;
    llvm::SmallVector<llvm::BasicBlock *, 8> drop;
    for (llvm::BasicBlock *B : Z) {
      if (B == &entry) continue;
      for (llvm::BasicBlock *pred : llvm::predecessors(B)) {
        if (!Z.count(pred)) {
          drop.push_back(B);
          break;
        }
      }
    }
    for (llvm::BasicBlock *B : drop) {
      Z.erase(B);
      shrunk = true;
    }
  }
  if (!Z.count(&entry)) return;

  bool hasFastNormalExit = false;
  llvm::SmallVector<std::pair<llvm::BasicBlock *, llvm::BasicBlock *>, 4> gcCutEdges;
  for (llvm::BasicBlock *U : Z) {
    for (llvm::BasicBlock *V : llvm::successors(U)) {
      if (Z.count(V)) continue;
      if (V == normalExitBlk) {
        hasFastNormalExit = true;
      } else if (V == trapExitBlk || V == abnormalExitBlk) {
        continue;
      } else {
        gcCutEdges.push_back({U, V});
      }
    }
  }
  if (!hasFastNormalExit || gcCutEdges.empty() || gcCutEdges.size() > 8) return;

  llvm::SmallVector<std::pair<llvm::Value *, llvm::Value *>, 8> sfStorePairs;
  llvm::SmallVector<llvm::StoreInst *, 8> orderedEntryStores;
  for (auto &I : entry) {
    if (sfEntryStores.count(&I)) {
      auto *st = llvm::cast<llvm::StoreInst>(&I);
      sfStorePairs.push_back({st->getPointerOperand(), st->getValueOperand()});
      orderedEntryStores.push_back(st);
    }
  }
  llvm::Value *engVal = pushCall->getArgOperand(0);
  llvm::Value *sfArgVal = pushCall->getArgOperand(1);
  llvm::Function *pushFn = pushCall->getCalledFunction();

  for (auto &[U, V] : gcCutEdges) {
    llvm::BasicBlock *edgeBB = llvm::SplitEdge(U, V);
    if (!edgeBB) return;
    llvm::IRBuilder<> eb(edgeBB->getTerminator());
    if (entryFrameMemset) {
      eb.CreateMemSet(sfInfo.frameMemAlloca, eb.getInt8(0), sfInfo.frameBytes, llvm::MaybeAlign(16));
    }
    for (auto &[ptr, val] : sfStorePairs) {
      eb.CreateStore(val, ptr);
    }
    eb.CreateCall(pushFn, {engVal, sfArgVal});
  }

  if (entryFrameMemset) entryFrameMemset->eraseFromParent();
  pushCall->eraseFromParent();
  for (auto *st : orderedEntryStores) st->eraseFromParent();

  auto stripPopSf = [](llvm::BasicBlock *BB) {
    llvm::SmallVector<llvm::CallInst *, 2> pops;
    for (auto &I : *BB) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
          ci && ci->getCalledFunction() && ci->getCalledFunction()->getName() == "tsfg_rt_pop_shadow_frame") {
        pops.push_back(ci);
      }
    }
    for (auto *ci : pops) ci->eraseFromParent();
  };
  auto remapClonedOps = [](llvm::BasicBlock *BB, llvm::ValueToValueMapTy &vm) {
    for (auto &I : *BB) {
      llvm::RemapInstruction(&I, vm, llvm::RF_NoModuleLevelChanges | llvm::RF_IgnoreMissingLocals);
    }
  };

  llvm::ValueToValueMapTy vmNorm, vmTrap, vmAbn;
  llvm::BasicBlock *noSfNorm = llvm::CloneBasicBlock(normalExitBlk, vmNorm, ".nosf", &F);
  remapClonedOps(noSfNorm, vmNorm);
  stripPopSf(noSfNorm);

  llvm::BasicBlock *noSfAbn = llvm::CloneBasicBlock(abnormalExitBlk, vmAbn, ".nosf", &F);
  remapClonedOps(noSfAbn, vmAbn);
  stripPopSf(noSfAbn);

  llvm::BasicBlock *noSfTrap = llvm::CloneBasicBlock(trapExitBlk, vmTrap, ".nosf", &F);
  remapClonedOps(noSfTrap, vmTrap);
  noSfTrap->getTerminator()->replaceSuccessorWith(abnormalExitBlk, noSfAbn);

  for (llvm::BasicBlock *U : Z) {
    llvm::Instruction *term = U->getTerminator();
    term->replaceSuccessorWith(normalExitBlk, noSfNorm);
    term->replaceSuccessorWith(trapExitBlk, noSfTrap);
    term->replaceSuccessorWith(abnormalExitBlk, noSfAbn);
  }
}

bool isPureFuelRegionInst(const llvm::Instruction &I, const llvm::DataLayout &DL, bool allowNonTrappingObjStores) {
  if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
    const llvm::Function *callee = cb->getCalledFunction();
    if (!callee) return false;
    if (callee->isIntrinsic()) {
      auto iid = callee->getIntrinsicID();
      if (iid == llvm::Intrinsic::lifetime_start || iid == llvm::Intrinsic::lifetime_end) return true;
      return cb->doesNotAccessMemory() && !cb->mayHaveSideEffects();
    }
    llvm::StringRef cn = callee->getName();
    if (cn == "__tsfg_rt_obj_get_scalar_direct" || cn == "__tsfg_rt_obj_get_ref_direct" ||
        cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_get_ref_compact16" ||
        cn == "__tsfg_rt_obj_get_scalar_gc112" || cn == "__tsfg_rt_obj_get_ref_gc112" ||
        cn == "tsfg_rt_obj_get_scalar" || cn == "tsfg_rt_obj_get_ref" ||
        cn == "tsfg_rt_obj_type_id" || cn == "tsfg_rt_array_len" ||
        cn == "tsfg_rt_span_len" || cn == "tsfg_rt_string_len" ||
        cn == "tsfg_rt_string_view_byte_len" || cn == "tsfg_rt_map_size" ||
        cn == "tsfg_rt_set_size" || cn == "tsfg_rt_map_has_i32" ||
        cn == "tsfg_rt_map_has_ref" || cn == "tsfg_rt_set_has_i32" ||
        cn == "tsfg_rt_set_has_ref" || cn == "tsfg_rt_map_get_i32" ||
        cn == "tsfg_rt_map_get_ref" || cn == "__tsfg_noalias_view_ptr" ||
        cn == "__tsfg_rt_scratch_get_typed" || cn == "tsfg_rt_span_is_mutable" ||
        cn.starts_with("tsfg_rt_det_")) {
      return true;
    }
    if (allowNonTrappingObjStores &&
        (cn == "__tsfg_rt_obj_set_scalar_direct" || cn == "__tsfg_rt_obj_set_ref_direct" ||
         cn == "__tsfg_rt_obj_set_scalar_compact16" || cn == "__tsfg_rt_obj_set_ref_compact16" ||
         cn == "__tsfg_rt_obj_set_scalar_gc112" || cn == "__tsfg_rt_obj_set_ref_gc112" ||
         cn == "tsfg_rt_obj_set_scalar" || cn == "tsfg_rt_obj_set_ref" ||
         cn == "__tsfg_rt_scratch_set_typed")) {
      return true;
    }
    return false;
  }
  if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
    if (st->isVolatile() || st->isAtomic()) return false;
    if (allowNonTrappingObjStores) return true;
    llvm::APInt off(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
    const llvm::Value *base = st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true);
    if (llvm::isa<llvm::AllocaInst>(base)) return allowNonTrappingObjStores;
    return false;
  }
  if (I.mayWriteToMemory() || I.mayThrow()) return false;
  if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(&I)) {
    auto opc = bo->getOpcode();
    if (opc == llvm::Instruction::SDiv || opc == llvm::Instruction::UDiv ||
        opc == llvm::Instruction::SRem || opc == llvm::Instruction::URem) {
      return false;
    }
  }
  return true;
}

bool matchTrailingFuelStepBranch(llvm::BasicBlock &BB,
                                 llvm::CallInst *&callOut,
                                 llvm::ICmpInst *&cmpOut,
                                 llvm::BranchInst *&brOut,
                                 llvm::ConstantInt *&costOut,
                                 llvm::BasicBlock *&trapBOut,
                                 llvm::BasicBlock *&contBOut) {
  auto *br = llvm::dyn_cast<llvm::BranchInst>(BB.getTerminator());
  if (!br || !br->isConditional()) return false;
  auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
  if (!cmp || !cmp->hasOneUse()) return false;
  auto *call = llvm::dyn_cast<llvm::CallInst>(cmp->getOperand(0));
  auto *zero = llvm::dyn_cast<llvm::ConstantInt>(cmp->getOperand(1));
  if (!call || !zero || !zero->isZero() || !call->hasOneUse() || call->getParent() != &BB) return false;
  if (!call->getCalledFunction() || call->getCalledFunction()->getName() != "tsfg_rt_fuel_step") return false;
  auto *cost = llvm::dyn_cast<llvm::ConstantInt>(call->getArgOperand(1));
  if (!cost) return false;

  if (cmp->getPredicate() == llvm::ICmpInst::ICMP_NE) {
    trapBOut = br->getSuccessor(0);
    contBOut = br->getSuccessor(1);
  } else if (cmp->getPredicate() == llvm::ICmpInst::ICMP_EQ) {
    contBOut = br->getSuccessor(0);
    trapBOut = br->getSuccessor(1);
  } else {
    return false;
  }
  if (!trapBOut || !contBOut || trapBOut == contBOut) return false;

  for (auto it = std::next(call->getIterator()); it != BB.end(); ++it) {
    if (&*it != cmp && &*it != br) return false;
  }
  callOut = call;
  cmpOut = cmp;
  brOut = br;
  costOut = cost;
  return true;
}

void coalesceDominatedFuelStepsSeseInFn(llvm::Function &F, bool allowDistinctTrapBlocks) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();

  bool changed = true;
  unsigned iterGuard = 0;
  while (changed && iterGuard++ < 128) {
    changed = false;
    llvm::DominatorTree DT(F);
    llvm::PostDominatorTree PDT(F);
    llvm::LoopInfo LI(DT);

    llvm::SmallVector<llvm::BasicBlock *, 16> fuelBlocks;
    for (auto &BB : F) {
      llvm::CallInst *c = nullptr;
      llvm::ICmpInst *cmp = nullptr;
      llvm::BranchInst *br = nullptr;
      llvm::ConstantInt *cost = nullptr;
      llvm::BasicBlock *tb = nullptr, *cb = nullptr;
      if (matchTrailingFuelStepBranch(BB, c, cmp, br, cost, tb, cb)) {
        fuelBlocks.push_back(&BB);
      }
    }
    if (fuelBlocks.size() < 2) break;

    for (llvm::BasicBlock *B1 : fuelBlocks) {
      llvm::CallInst *call1 = nullptr;
      llvm::ICmpInst *cmp1 = nullptr;
      llvm::BranchInst *br1 = nullptr;
      llvm::ConstantInt *c1 = nullptr;
      llvm::BasicBlock *trapB1 = nullptr, *BStart = nullptr;
      if (!matchTrailingFuelStepBranch(*B1, call1, cmp1, br1, c1, trapB1, BStart)) continue;
      if (BStart == B1 || !DT.properlyDominates(B1, BStart)) continue;
      const llvm::Loop *L1 = LI.getLoopFor(B1);
      if (LI.getLoopFor(BStart) != L1) continue;

      for (llvm::BasicBlock *BEnd : fuelBlocks) {
        if (BEnd == B1) continue;
        if (!DT.dominates(BStart, BEnd) || !PDT.dominates(BEnd, BStart)) continue;
        if (LI.getLoopFor(BEnd) != L1) continue;

        llvm::CallInst *call2 = nullptr;
        llvm::ICmpInst *cmp2 = nullptr;
        llvm::BranchInst *br2 = nullptr;
        llvm::ConstantInt *c2 = nullptr;
        llvm::BasicBlock *trapB2 = nullptr, *BNext = nullptr;
        if (!matchTrailingFuelStepBranch(*BEnd, call2, cmp2, br2, c2, trapB2, BNext)) continue;
        if (!allowDistinctTrapBlocks && trapB2 != trapB1) continue;
        if (call2->getArgOperand(0) != call1->getArgOperand(0)) continue;

        uint64_t sum = c1->getZExtValue() + c2->getZExtValue();
        if (sum > 0x7FFFFFFFULL) continue;

        llvm::SmallPtrSet<llvm::BasicBlock *, 32> region;
        llvm::SmallVector<llvm::BasicBlock *, 32> wl{BStart};
        region.insert(BStart);
        bool regionValid = true;
        while (!wl.empty()) {
          llvm::BasicBlock *cur = wl.pop_back_val();
          if (region.size() > 64 || !DT.dominates(BStart, cur) || LI.getLoopFor(cur) != L1) {
            regionValid = false;
            break;
          }
          if (cur == BEnd) continue;
          for (llvm::BasicBlock *succ : llvm::successors(cur)) {
            if (region.insert(succ).second) wl.push_back(succ);
          }
        }
        if (!regionValid || !region.count(BEnd)) continue;

        for (llvm::BasicBlock *RB : region) {
          for (auto &I : *RB) {
            if (RB == BEnd && &I == call2) break;
            if (!isPureFuelRegionInst(I, DL, allowDistinctTrapBlocks)) {
              regionValid = false;
              break;
            }
          }
          if (!regionValid) break;
        }
        if (!regionValid) continue;

        call1->setArgOperand(1, llvm::ConstantInt::get(c1->getType(), sum));
        trapB2->removePredecessor(BEnd);
        llvm::BranchInst::Create(BNext, br2->getIterator());
        br2->eraseFromParent();
        cmp2->eraseFromParent();
        call2->eraseFromParent();
        changed = true;
        break;
      }
      if (changed) break;
    }
  }
}


bool isZeroTrapLoopHelperSym(llvm::StringRef cn, bool allowObjSetRef) {
  if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
      cn == "tsfg_rt_obj_type_id" || cn == "tsfg_rt_obj_get_scalar" ||
      cn == "tsfg_rt_obj_set_scalar" || cn == "tsfg_rt_obj_get_ref" ||
      cn == "__tsfg_rt_obj_get_scalar_direct" || cn == "__tsfg_rt_obj_set_scalar_direct" ||
      cn == "__tsfg_rt_obj_get_ref_direct" || cn == "__tsfg_rt_obj_get_scalar_compact16" ||
      cn == "__tsfg_rt_obj_set_scalar_compact16" || cn == "__tsfg_rt_obj_get_ref_compact16" ||
      cn == "__tsfg_rt_obj_get_scalar_gc112" || cn == "__tsfg_rt_obj_set_scalar_gc112" ||
      cn == "__tsfg_rt_obj_get_ref_gc112" || cn == "tsfg_rt_array_len" ||
      cn == "tsfg_rt_string_len" || cn == "tsfg_rt_map_size" ||
      cn == "tsfg_rt_set_size" || cn == "__tsfg_noalias_view_ptr" ||
      cn == "__tsfg_rt_scratch_get_typed" || cn == "__tsfg_rt_scratch_set_typed" ||
      cn.starts_with("tsfg_rt_det_")) {
    return true;
  }
  if (allowObjSetRef &&
      (cn == "tsfg_rt_obj_set_ref" || cn == "__tsfg_rt_obj_set_ref_direct" ||
       cn == "__tsfg_rt_obj_set_ref_compact16" || cn == "__tsfg_rt_obj_set_ref_gc112")) {
    return true;
  }
  return false;
}

bool isCheckedTrapLeafHelperSym(llvm::StringRef cn) {
  return cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame" ||
         cn == "tsfg_rt_obj_set_ref" || cn == "__tsfg_rt_obj_set_ref_direct" ||
         cn == "__tsfg_rt_obj_set_ref_compact16" || cn == "__tsfg_rt_obj_set_ref_gc112" ||
         cn == "tsfg_rt_array_get" || cn == "tsfg_rt_array_set" ||
         cn == "__tsfg_rt_packed_arr_get" || cn == "__tsfg_rt_packed_arr_set" ||
         cn == "tsfg_rt_span_len" || cn == "tsfg_rt_span_is_mutable" ||
         cn == "tsfg_rt_span_get" || cn == "tsfg_rt_span_set" ||
         cn == "tsfg_rt_span_get_unchecked" || cn == "tsfg_rt_span_set_unchecked" ||
         cn == "tsfg_rt_scratch_span_len_h" || cn == "tsfg_rt_scratch_span_get_h" ||
         cn == "tsfg_rt_scratch_span_set_h" || cn == "tsfg_rt_string_char_code_at" ||
         cn == "tsfg_rt_string_view_byte_len" || cn == "tsfg_rt_string_view_byte_at" ||
         cn == "__tsfg_rt_str_strict_check" || cn == "__tsfg_rt_byte_op_fast" ||
         cn == "tsfg_rt_div_i32" || cn == "tsfg_rt_rem_i32" ||
         cn == "tsfg_rt_div_i64" || cn == "tsfg_rt_rem_i64" ||
         cn == "tsfg_rt_shift_check" || cn == "tsfg_rt_map_get" ||
         cn == "tsfg_rt_map_get_i32" || cn == "tsfg_rt_map_get_ref" ||
         cn == "tsfg_rt_map_has" || cn == "tsfg_rt_map_has_i32" ||
         cn == "tsfg_rt_map_has_ref" || cn == "tsfg_rt_set_has" ||
         cn == "tsfg_rt_set_has_i32" || cn == "tsfg_rt_set_has_ref";
}

bool blockChecksTrapExitFromLoop(const llvm::BasicBlock *BB,
                                 const llvm::Instruction *afterInst,
                                 const llvm::Loop *L) {
  bool active = (afterInst == nullptr);
  for (const auto &I : *BB) {
    if (!active) {
      if (&I == afterInst) active = true;
      continue;
    }
    const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
    if (!cb || !cb->getCalledFunction() || cb->getCalledFunction()->getName() != "tsfg_rt_get_trap") {
      continue;
    }
    const auto *br = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
    if (!br || !br->isConditional()) continue;
    const auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
    if (!cmp || cmp->getOperand(0) != cb) continue;
    const auto *zero = llvm::dyn_cast<llvm::ConstantInt>(cmp->getOperand(1));
    if (!zero || !zero->isZero()) continue;
    if (cmp->getPredicate() == llvm::ICmpInst::ICMP_NE && !L->contains(br->getSuccessor(0))) return true;
    if (cmp->getPredicate() == llvm::ICmpInst::ICMP_EQ && !L->contains(br->getSuccessor(1))) return true;
  }
  return false;
}

bool allInLoopPathsToHeaderCheckTrap(const llvm::CallBase &cb, const llvm::Loop *L) {
  const llvm::BasicBlock *startB = cb.getParent();
  if (blockChecksTrapExitFromLoop(startB, &cb, L)) return true;
  const llvm::BasicBlock *hdr = L->getHeader();
  llvm::SmallPtrSet<const llvm::BasicBlock *, 16> visited;
  llvm::SmallVector<const llvm::BasicBlock *, 16> wl;
  for (const llvm::BasicBlock *succ : llvm::successors(startB)) {
    if (!L->contains(succ)) continue;
    if (succ == hdr) return false;
    if (visited.insert(succ).second) wl.push_back(succ);
  }
  while (!wl.empty()) {
    const llvm::BasicBlock *cur = wl.pop_back_val();
    if (blockChecksTrapExitFromLoop(cur, nullptr, L)) continue;
    for (const llvm::BasicBlock *succ : llvm::successors(cur)) {
      if (!L->contains(succ)) continue;
      if (succ == hdr) return false;
      if (visited.insert(succ).second) wl.push_back(succ);
    }
  }
  return true;
}

bool tryHoistOneInnerLoopFuel(llvm::Function &F, bool allowObjSetRef) {
  llvm::Module *M = F.getParent();
  const llvm::DataLayout &DL = M->getDataLayout();
  llvm::LLVMContext &ctx = F.getContext();
  llvm::DominatorTree DT(F);
  llvm::LoopInfo LI(DT);

  llvm::SmallVector<llvm::Loop *, 8> innerLoops;
  std::function<void(llvm::Loop *)> collectInner = [&](llvm::Loop *L) {
    if (L->getSubLoops().empty()) {
      innerLoops.push_back(L);
    } else {
      for (llvm::Loop *sub : L->getSubLoops()) collectInner(sub);
    }
  };
  for (llvm::Loop *topL : LI) collectInner(topL);

  for (llvm::Loop *L : innerLoops) {
    llvm::BasicBlock *Hdr = L->getHeader();
    if (!Hdr) continue;
    if (Hdr->getName().contains("slow")) continue;
    bool alreadyHoisted = false;
    for (const llvm::PHINode &pn : Hdr->phis()) {
      if (pn.getName().starts_with("fuel.rem")) { alreadyHoisted = true; break; }
    }
    if (alreadyHoisted) continue;

    llvm::CallInst *fuelCall = nullptr;
    llvm::ICmpInst *fuelCmp = nullptr;
    llvm::BranchInst *fuelBr = nullptr;
    llvm::ConstantInt *costCI = nullptr;
    llvm::BasicBlock *origFuelTrapB = nullptr;
    llvm::BasicBlock *bodyStartB = nullptr;
    if (!matchTrailingFuelStepBranch(*Hdr, fuelCall, fuelCmp, fuelBr, costCI, origFuelTrapB, bodyStartB)) {
      continue;
    }
    if (L->contains(origFuelTrapB) || !L->contains(bodyStartB) || bodyStartB == Hdr) continue;
    size_t loopInsts = 0;
    for (const llvm::BasicBlock *LBB : L->blocks()) loopInsts += LBB->size();
    if (loopInsts > 260) continue;
    // Skip tiny constant-trip counted loops (e.g. `j < 5` in `awfy-nbody`, `i < 4` in `awfy-storage`, `i <= 13` in `awfy-towers`)
    // where preheader + exitPad fuel writeback & 2 extra live GPRs outweigh inline fuel checks.
    if (const auto *bsBr = llvm::dyn_cast<llvm::BranchInst>(bodyStartB->getTerminator());
        bsBr && bsBr->isConditional() && (!L->contains(bsBr->getSuccessor(0)) || !L->contains(bsBr->getSuccessor(1)))) {
      if (const auto *bsCmp = llvm::dyn_cast<llvm::ICmpInst>(bsBr->getCondition())) {
        const auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(bsCmp->getOperand(0));
        const auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(bsCmp->getOperand(1));
        const llvm::ConstantInt *ci = c1 ? c1 : c0;
        if (ci && ci->getBitWidth() <= 64 && !ci->isZero() && !ci->isNegative() && ci->getZExtValue() <= 16) {
          continue;
        }
      }
    }
    uint64_t stepCost = costCI->getZExtValue();
    if (stepCost == 0 || stepCost > 0x7FFFFFFFULL) continue;
    llvm::Value *eng = fuelCall->getArgOperand(0);
    if (!llvm::isa<llvm::Argument>(eng)) continue;

    bool pureHdrPrefix = true;
    for (auto &I : *Hdr) {
      if (&I == fuelCall) break;
      if (llvm::isa<llvm::PHINode>(&I)) continue;
      if (!isPureFuelRegionInst(I, DL, true)) { pureHdrPrefix = false; break; }
    }
    if (!pureHdrPrefix) continue;

    // Validate outside predecessors of Hdr & all in-loop blocks/calls/exits
    llvm::SmallVector<llvm::BasicBlock *, 4> outPreds;
    bool predsOk = true;
    bool hasLatch = false;
    for (llvm::BasicBlock *pred : llvm::predecessors(Hdr)) {
      if (L->contains(pred)) {
        hasLatch = true;
        if (pred == Hdr) { predsOk = false; break; }
      } else {
        if (!llvm::isa<llvm::BranchInst>(pred->getTerminator())) { predsOk = false; break; }
        outPreds.push_back(pred);
      }
    }
    if (!predsOk || outPreds.empty() || !hasLatch) continue;

    bool loopBodyOk = true;
    llvm::SmallVector<llvm::BasicBlock *, 8> uniqueOutSuccs;
    for (llvm::BasicBlock *BB : L->blocks()) {
      if (BB != Hdr) {
        bool hasOutEdge = false;
        for (llvm::BasicBlock *succ : llvm::successors(BB)) {
          if (!L->contains(succ)) {
            hasOutEdge = true;
            if (llvm::find(uniqueOutSuccs, succ) == uniqueOutSuccs.end()) {
              uniqueOutSuccs.push_back(succ);
            }
          }
        }
        if (hasOutEdge && !llvm::isa<llvm::BranchInst>(BB->getTerminator())) {
          loopBodyOk = false;
          break;
        }
      }
      for (auto &I : *BB) {
        if (&I == fuelCall) continue;
        if (I.mayThrow()) { loopBodyOk = false; break; }
        const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
        if (!cb) continue;
        const llvm::Function *ce = cb->getCalledFunction();
        if (!ce) { loopBodyOk = false; break; }
        if (ce->isIntrinsic()) {
          if (ce->getIntrinsicID() == llvm::Intrinsic::uadd_sat) { loopBodyOk = false; break; }
          continue;
        }
        llvm::StringRef cn = ce->getName();
        if (cn.ends_with("_gc112")) { loopBodyOk = false; break; }
        if (isZeroTrapLoopHelperSym(cn, allowObjSetRef)) continue;
        if (isCheckedTrapLeafHelperSym(cn) && allInLoopPathsToHeaderCheckTrap(*cb, L)) continue;
        loopBodyOk = false;
        break;
      }
      if (!loopBodyOk) break;
    }
    if (!loopBodyOk) continue;

    auto *voidTy = llvm::Type::getVoidTy(ctx);
    auto *i64Ty = llvm::Type::getInt64Ty(ctx);
    auto *ptrTy = llvm::PointerType::getUnqual(ctx);
    llvm::MDBuilder mdb(ctx);
    llvm::MDNode *coldTrapWeights = mdb.createBranchWeights(1, 2000);
    llvm::Function *fuelStepFn = fuelCall->getCalledFunction();
    auto fuelBeginFn = M->getOrInsertFunction(
        "__tsfg_rt_fuel_loop_begin", llvm::FunctionType::get(i64Ty, {ptrTy}, false));
    auto fuelCommitFn = M->getOrInsertFunction(
        "__tsfg_rt_fuel_loop_commit", llvm::FunctionType::get(voidTy, {ptrTy, i64Ty, i64Ty}, false));

    // 1. Ensure a dedicated single-entry preheader block `PH`
    llvm::BasicBlock *PH = L->getLoopPreheader();
    if (!PH || !llvm::isa<llvm::BranchInst>(PH->getTerminator()) ||
        llvm::cast<llvm::BranchInst>(PH->getTerminator())->isConditional()) {
      PH = llvm::BasicBlock::Create(ctx, "fuel.ph.entry", &F, Hdr);
      llvm::SmallVector<llvm::PHINode *, 8> hdrPhis;
      for (llvm::PHINode &pn : Hdr->phis()) hdrPhis.push_back(&pn);
      for (llvm::PHINode *pn : hdrPhis) {
        auto *phPhi = llvm::PHINode::Create(pn->getType(), outPreds.size(), pn->getName() + ".ph", PH);
        for (int k = static_cast<int>(pn->getNumIncomingValues()) - 1; k >= 0; --k) {
          llvm::BasicBlock *incB = pn->getIncomingBlock(static_cast<unsigned>(k));
          if (!L->contains(incB)) {
            phPhi->addIncoming(pn->getIncomingValue(static_cast<unsigned>(k)), incB);
            pn->removeIncomingValue(static_cast<unsigned>(k), /*DeletePHIIfEmpty=*/false);
          }
        }
        pn->addIncoming(phPhi, PH);
      }
      llvm::BranchInst::Create(Hdr, PH);
      llvm::SmallPtrSet<llvm::BasicBlock *, 4> patchedPreds;
      for (llvm::BasicBlock *pred : outPreds) {
        if (!patchedPreds.insert(pred).second) continue;
        auto *pbr = llvm::cast<llvm::BranchInst>(pred->getTerminator());
        for (unsigned s = 0; s < pbr->getNumSuccessors(); ++s) {
          if (pbr->getSuccessor(s) == Hdr) pbr->setSuccessor(s, PH);
        }
      }
    }

    // 2. Load initial fuel budget in `PH` (zero udiv!) via scoped `__tsfg_rt_fuel_loop_begin(eng)`
    llvm::Value *initFuel = nullptr;
    {
      llvm::IRBuilder<> b(PH->getTerminator());
      initFuel = b.CreateCall(fuelBeginFn, {eng}, "fuel.init");
    }

    // 3. Replace `Hdr` trailing fuel call with direct `remFuel` subtraction (`remFuel < stepCost`)
    llvm::SmallVector<llvm::BasicBlock *, 4> hdrInLoopPreds;
    for (llvm::BasicBlock *pred : llvm::predecessors(Hdr)) {
      if (pred != PH) hdrInLoopPreds.push_back(pred);
    }
    auto *remPhi = llvm::PHINode::Create(i64Ty, 1 + hdrInLoopPreds.size(), "fuel.rem", Hdr->begin());
    remPhi->addIncoming(initFuel, PH);

    auto *coldExhaustB = llvm::BasicBlock::Create(ctx, "fuel.exhaust", &F, origFuelTrapB);
    auto *coldWbB = llvm::BasicBlock::Create(ctx, "fuel.exhaust.wb", &F, origFuelTrapB);
    auto *coldCallB = llvm::BasicBlock::Create(ctx, "fuel.exhaust.call", &F, origFuelTrapB);

    llvm::Value *nextFuel = nullptr;
    {
      llvm::IRBuilder<> b(fuelCall);
      auto *isExhausted = b.CreateICmpULT(remPhi, b.getInt64(stepCost));
      nextFuel = b.CreateSub(remPhi, b.getInt64(stepCost), "fuel.rem.next");
      b.CreateCondBr(isExhausted, coldExhaustB, bodyStartB, coldTrapWeights);
    }
    for (llvm::BasicBlock *latchPred : hdrInLoopPreds) {
      remPhi->addIncoming(nextFuel, latchPred);
    }
    fuelBr->eraseFromParent();
    fuelCmp->eraseFromParent();
    fuelCall->eraseFromParent();

    // 4. Cold fuel-exhausted path (`consumed = initFuel - remPhi`, zero imul!)
    llvm::Value *coldConsumed = nullptr;
    {
      llvm::IRBuilder<> b(coldExhaustB);
      coldConsumed = b.CreateSub(initFuel, remPhi);
      b.CreateCondBr(b.CreateICmpNE(coldConsumed, b.getInt64(0)), coldWbB, coldCallB);
    }
    {
      llvm::IRBuilder<> b(coldWbB);
      b.CreateCall(fuelCommitFn, {eng, remPhi, coldConsumed});
      b.CreateBr(coldCallB);
    }
    {
      llvm::IRBuilder<> b(coldCallB);
      auto *coldStep = b.CreateCall(fuelStepFn, {eng, b.getInt32(static_cast<uint32_t>(stepCost))});
      coldStep->addFnAttr(llvm::Attribute::NoInline);
      b.CreateBr(origFuelTrapB);
    }
    origFuelTrapB->replacePhiUsesWith(Hdr, coldCallB);

    // 5. Insert deferred exact writeback `exitPad` on every non-header exit target `OutSucc`
    for (llvm::BasicBlock *OutSucc : uniqueOutSuccs) {
      auto *exitPad = llvm::BasicBlock::Create(ctx, "fuel.exit.wb", &F, OutSucc);
      llvm::SmallVector<llvm::PHINode *, 8> outPhis;
      for (llvm::PHINode &pn : OutSucc->phis()) outPhis.push_back(&pn);
      for (llvm::PHINode *pn : outPhis) {
        auto *padPhi = llvm::PHINode::Create(pn->getType(), 2, pn->getName() + ".fwb", exitPad);
        for (int k = static_cast<int>(pn->getNumIncomingValues()) - 1; k >= 0; --k) {
          llvm::BasicBlock *incB = pn->getIncomingBlock(static_cast<unsigned>(k));
          if (L->contains(incB)) {
            padPhi->addIncoming(pn->getIncomingValue(static_cast<unsigned>(k)), incB);
            pn->removeIncomingValue(static_cast<unsigned>(k), /*DeletePHIIfEmpty=*/false);
          }
        }
        pn->addIncoming(padPhi, exitPad);
      }
      for (llvm::BasicBlock *BB : L->blocks()) {
        if (BB == Hdr) continue;
        auto *tbr = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
        if (!tbr) continue;
        for (unsigned s = 0; s < tbr->getNumSuccessors(); ++s) {
          if (tbr->getSuccessor(s) == OutSucc) tbr->setSuccessor(s, exitPad);
        }
      }
      llvm::IRBuilder<> b(exitPad);
      auto *consumed = b.CreateSub(initFuel, nextFuel);
      b.CreateCall(fuelCommitFn, {eng, nextFuel, consumed});
      b.CreateBr(OutSucc);
    }
    return true;
  }
  return false;
}

void hoistLoopFuelToRegInFn(llvm::Function &F, bool allowObjSetRef) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  size_t totalInsts = 0;
  for (const auto &BB : F) totalInsts += BB.size();
  // Avoid adding live-across-loop GPR register pressure inside massive graph functions (`HavlakLoopFinder#findLoops` > 3800 insts),
  // while hoisting compact inner loops (`loopInsts <= 260`) inside medium/large methods (`awfy-cd`, `awfy-json`).
  if (totalInsts > 3400) return;
  for (unsigned guard = 0; guard < 32; ++guard) {
    if (!tryHoistOneInnerLoopFuel(F, allowObjSetRef)) break;
  }
}

void optimizePostInlineShadowFramesAndFuel(llvm::Module &llvmMod, const AotEmitOptions &opts, bool useFastAotHdr) {
  if (opts.optLevel < 2 || opts.aotProfile == AotProfile::DevHotreload) return;

  // 1. Erase shadow frames in all functions proven transitive-zero-GC after inlining.
  eliminateZeroGcShadowFramesInModule(llvmMod);

  // 2. Merge all remaining inlined nested shadow frames into the single outer shadow frame,
  //    then compact dead/zero-only 16-byte root slots across every function's shadow frame.
  for (auto &F : llvmMod) {
    if (!F.isDeclaration() && !F.empty()) {
      mergeNestedShadowFramesInFn(F);
      compactShadowFrameSlotsInFn(F);
    }
  }

  // 3. Convert self-tail-recursion into an in-frame loop (`Towers#moveDisks`, `recurseVoxel`),
  //    then sink shadow frames past zero-GC acyclic entry fast exits (`popDiskFrom`, etc.)
  //    and coalesce dominated fuel steps across SESE regions!
  const bool allowDistinctFuelTraps = (opts.aotProfile == AotProfile::ReleaseLto);
  for (auto &F : llvmMod) {
    if (F.isDeclaration() || F.empty()) continue;
    const bool hadTailLoop = eliminateSelfTailRecursionInFn(F);
    if (!hadTailLoop) {
      sinkShadowFramePastZeroRootLeafExitInFn(F);
      sinkShadowFramePastAcyclicZeroGcExitsInFn(F);
    }
    coalesceDominatedFuelStepsSeseInFn(F, allowDistinctFuelTraps);
    if (useFastAotHdr) {
      hoistLoopFuelToRegInFn(F, allowDistinctFuelTraps);
    }
  }
}

} // namespace

llvm::json::Value buildAotOptGoalsJson(const HirProgram &prog,
                                       const AotEmitOptions &opts,
                                       llvm::Module &llvmMod,
                                       const LoopSimdPipelineReport &report,
                                       llvm::StringRef fnSymPrefix,
                                       llvm::StringRef staticPrefix) {
  int64_t totalNestedSf = 0;
  int64_t totalUncoalescedFuel = 0;
  int64_t totalDynArraySwitch = 0;
  int64_t totalBoxedCall = 0;
  int64_t totalStrictNanInLoop = 0;

  llvm::json::Array fnArr;

  auto scanFunction = [&](int64_t fnIdx, llvm::StringRef displayName, llvm::Function &F) {
    if (F.isDeclaration() || F.empty()) return;

    llvm::DominatorTree DT(F);
    llvm::LoopInfo LI(DT);

    // 1. NESTED_SHADOW_FRAME
    llvm::SmallPtrSet<const llvm::Value *, 8> distinctSfPtrs;
    bool hasGcCall = false;
    llvm::SmallVector<const llvm::BasicBlock *, 4> selfCallBlocks;
    llvm::SmallPtrSet<const llvm::BasicBlock *, 8> popSfBlocks;

    // 3. DYNAMIC_ARRAY_KIND_SWITCH & 4. BOXED_CALL_FALLBACK
    int64_t arraySwitches = 0;
    int64_t directArrayRuntimeCalls = 0;
    int64_t boxedCalls = 0;

    for (const auto &BB : F) {
      if (const auto *sw = llvm::dyn_cast<llvm::SwitchInst>(BB.getTerminator())) {
        if (sw->getNumCases() >= 8 && sw->getCondition()->getType()->isIntegerTy(64)) {
          arraySwitches += 1;
        }
      }
      for (const auto &I : BB) {
        const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
        if (!cb || cb->isInlineAsm()) continue;
        const llvm::Function *callee = cb->getCalledFunction();
        if (!callee) {
          hasGcCall = true;
          boxedCalls += 1;
          continue;
        }
        if (callee == &F) {
          selfCallBlocks.push_back(&BB);
        }
        if (isAotCallPotentiallyGcTriggering(F, *cb)) {
          hasGcCall = true;
        }
        llvm::StringRef cn = callee->getName();
        if ((cn == "tsfg_rt_pop_shadow_frame" || cn == "tsfg_rt_push_shadow_frame") && cb->arg_size() >= 2) {
          distinctSfPtrs.insert(cb->getArgOperand(1)->stripPointerCasts());
          if (cn == "tsfg_rt_pop_shadow_frame") popSfBlocks.insert(&BB);
        } else if (!cb->hasFnAttr(llvm::Attribute::NoInline) &&
                   (cn == "tsfg_rt_array_get" || cn == "tsfg_rt_array_set" ||
                    cn == "tsfg_rt_span_get" || cn == "tsfg_rt_span_set" ||
                    cn == "tsfg_rt_span_get_unchecked" || cn == "tsfg_rt_span_set_unchecked")) {
          directArrayRuntimeCalls += 1;
        } else if (cn == "tsfg_rt_call_hot" || cn == "tsfg_rt_call_hot_local" ||
                   cn == "tsfg_rt_call_host_fn") {
          boxedCalls += 1;
        } else if (!fnSymPrefix.empty() && cn.starts_with(fnSymPrefix) && !cn.starts_with("__tsfg_ub_")) {
          boxedCalls += 1;
        } else if (!staticPrefix.empty() && cn.starts_with(staticPrefix) &&
                   cn.contains("hot_fn_") && !cn.starts_with("__tsfg_ub_")) {
          boxedCalls += 1;
        }
      }
    }

    bool blocksSelfTailCall = false;
    if (!selfCallBlocks.empty() && !popSfBlocks.empty()) {
      auto blockHasPostCallWork = [&](const llvm::BasicBlock *BB, bool isStartBlk) -> bool {
        bool seenSelf = !isStartBlk;
        for (const auto &I : *BB) {
          if (!seenSelf) {
            if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I); cb && cb->getCalledFunction() == &F) {
              seenSelf = true;
            }
            continue;
          }
          if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
            const llvm::Function *ce = cb->getCalledFunction();
            if (!ce) return true;
            llvm::StringRef cn = ce->getName();
            if (cn == "tsfg_rt_pop_shadow_frame" || cn == "tsfg_rt_get_trap" ||
                cn == "tsfg_rt_has_exc" || ce->isIntrinsic()) {
              continue;
            }
            return true;
          }
          if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
            if (!llvm::isa<llvm::AllocaInst>(st->getPointerOperand()->stripPointerCasts())) {
              // Ignore `sf.prev = null` / `*topPtr = prev` from expanded inline pop_shadow_frame
              if (!popSfBlocks.count(BB) && !BB->getName().contains("fast")) return true;
            }
          }
        }
        return false;
      };
      for (const llvm::BasicBlock *sb : selfCallBlocks) {
        if (blockHasPostCallWork(sb, true)) continue;
        // Follow only normal-status continuation (exclude trap/abnormal exit block which always pops on error!)
        for (const llvm::BasicBlock *succ : llvm::successors(sb)) {
          bool isAbn = false;
          for (const auto &J : *succ) {
            if (const auto *cj = llvm::dyn_cast<llvm::CallBase>(&J);
                cj && cj->getCalledFunction() &&
                (cj->getCalledFunction()->getName() == "tsfg_rt_record_aot_frame" ||
                 cj->getCalledFunction()->getName() == "tsfg_rt_get_trap")) {
              isAbn = true;
              break;
            }
          }
          if (isAbn) continue;
          if (popSfBlocks.count(succ) || (!blockHasPostCallWork(succ, false) &&
              llvm::any_of(llvm::successors(succ), [&](const llvm::BasicBlock *s2) { return popSfBlocks.count(s2) != 0; }))) {
            blocksSelfTailCall = true;
            break;
          }
        }
        if (blocksSelfTailCall) break;
      }
    }

    int64_t nestedSfCnt = 0;
    std::string nestedSfDetail;
    const size_t numSfs = distinctSfPtrs.size();
    if (numSfs > 1) {
      nestedSfCnt += static_cast<int64_t>(numSfs - 1);
      nestedSfDetail = std::to_string(numSfs) + " active shadow frames in one function";
    }
    if (numSfs >= 1 && !hasGcCall) {
      nestedSfCnt += 1;
      if (!nestedSfDetail.empty()) nestedSfDetail += "; ";
      nestedSfDetail += "shadow frame present in zero-GC-trigger function";
    }
    if (numSfs >= 1 && blocksSelfTailCall) {
      nestedSfCnt += 1;
      if (!nestedSfDetail.empty()) nestedSfDetail += "; ";
      nestedSfDetail += "post-call pop_shadow_frame blocks self tail-call elimination";
    }

    // 2. UNCOALESCED_LOOP_FUEL & 5. STRICT_NAN_SANITIZE_IN_LOOP
    int64_t uncoalescedFuelCnt = 0;
    int64_t strictNanLoopCnt = 0;

    std::function<void(const llvm::Loop *)> visitLoop = [&](const llvm::Loop *L) {
      for (const llvm::Loop *sub : L->getSubLoops()) visitLoop(sub);

      llvm::SmallVector<llvm::BasicBlock *, 4> latches;
      L->getLoopLatches(latches);

      int64_t fuelUaddInL = 0;
      int64_t fuelCallsInL = 0;

      for (llvm::BasicBlock *BB : L->blocks()) {
        if (LI.getLoopFor(BB) != L) continue;
        if (BB->getName().starts_with("nan.cold")) continue;

        bool dominatesAllLatches = !latches.empty();
        for (llvm::BasicBlock *latch : latches) {
          if (!DT.dominates(BB, latch)) {
            dominatesAllLatches = false;
            break;
          }
        }

        for (const auto &I : *BB) {
          if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
            if (const llvm::Function *callee = cb->getCalledFunction()) {
              const bool isSubLoopExitBlk = llvm::any_of(llvm::predecessors(BB), [&](const llvm::BasicBlock *P) {
                return L->contains(P) && LI.getLoopFor(P) != L;
              });
              const bool isHoistedInnerWb =
                  isSubLoopExitBlk || BB->getName().contains("fuel.exit.wb") || BB->getName().contains("fuel.exhaust");
              const bool feedsHoistedWbStore = llvm::any_of(cb->users(), [](const llvm::User *U) {
                const auto *SI = llvm::dyn_cast<llvm::StoreInst>(U);
                return SI && SI->getMetadata(llvm::LLVMContext::MD_annotation) != nullptr;
              });
              if (!isHoistedInnerWb && !feedsHoistedWbStore &&
                  callee->getIntrinsicID() == llvm::Intrinsic::uadd_sat &&
                  callee->getReturnType()->isIntegerTy(64) &&
                  cb->arg_size() >= 2 && llvm::isa<llvm::ConstantInt>(cb->getArgOperand(1)) &&
                  llvm::cast<llvm::ConstantInt>(cb->getArgOperand(1))->getZExtValue() < 32 &&
                  cb->getMetadata(llvm::LLVMContext::MD_annotation) == nullptr &&
                  cb->getMetadata("tsfg.hoisted_fuel_wb") == nullptr) {
                fuelUaddInL += 1;
              } else if (!isHoistedInnerWb && !cb->hasFnAttr(llvm::Attribute::NoInline) &&
                         callee->getName() == "tsfg_rt_fuel_step") {
                fuelCallsInL += 1;
              }
            }
          }
          if (dominatesAllLatches) {
            if (const auto *sel = llvm::dyn_cast<llvm::SelectInst>(&I)) {
              if (llvm::isa<llvm::FCmpInst>(sel->getCondition()) &&
                  (isCanonNanScalarOrVecConst(sel->getTrueValue()) ||
                   isCanonNanScalarOrVecConst(sel->getFalseValue()))) {
                strictNanLoopCnt += 1;
              }
            }
          }
        }
      }

      const int64_t effFuelSites = (fuelUaddInL > 0) ? fuelUaddInL : fuelCallsInL;
      if (effFuelSites > 1) {
        uncoalescedFuelCnt += (effFuelSites - 1);
      }
    };
    for (const llvm::Loop *topL : LI) visitLoop(topL);

    const int64_t dynArrCnt = (arraySwitches > 0) ? arraySwitches : directArrayRuntimeCalls;

    if (nestedSfCnt == 0 && uncoalescedFuelCnt == 0 && dynArrCnt == 0 &&
        boxedCalls == 0 && strictNanLoopCnt == 0) {
      return;
    }

    totalNestedSf += nestedSfCnt;
    totalUncoalescedFuel += uncoalescedFuelCnt;
    totalDynArraySwitch += dynArrCnt;
    totalBoxedCall += boxedCalls;
    totalStrictNanInLoop += strictNanLoopCnt;

    llvm::json::Array obArr;
    if (nestedSfCnt > 0) {
      obArr.push_back(llvm::json::Object{
          {"kind", "NESTED_SHADOW_FRAME"},
          {"count", nestedSfCnt},
          {"detail", nestedSfDetail},
      });
    }
    if (uncoalescedFuelCnt > 0) {
      obArr.push_back(llvm::json::Object{
          {"kind", "UNCOALESCED_LOOP_FUEL"},
          {"count", uncoalescedFuelCnt},
          {"detail", std::to_string(uncoalescedFuelCnt) + " extra uncoalesced fuel check(s) inside natural loop(s)"},
      });
    }
    if (dynArrCnt > 0) {
      obArr.push_back(llvm::json::Object{
          {"kind", "DYNAMIC_ARRAY_KIND_SWITCH"},
          {"count", dynArrCnt},
          {"detail", std::to_string(dynArrCnt) + " runtime ArrayKind switch / GcArray element dispatch site(s)"},
      });
    }
    if (boxedCalls > 0) {
      obArr.push_back(llvm::json::Object{
          {"kind", "BOXED_CALL_FALLBACK"},
          {"count", boxedCalls},
          {"detail", std::to_string(boxedCalls) + " TsfgVal-boxed call fallback site(s)"},
      });
    }
    if (strictNanLoopCnt > 0) {
      obArr.push_back(llvm::json::Object{
          {"kind", "STRICT_NAN_SANITIZE_IN_LOOP"},
          {"count", strictNanLoopCnt},
          {"detail", std::to_string(strictNanLoopCnt) + " unconditional per-iteration +qNaN select(s) on hot loop latch path"},
      });
    }

    fnArr.push_back(llvm::json::Object{
        {"fnIdx", fnIdx},
        {"name", displayName.str()},
        {"tier", "aot"},
        {"obligations", std::move(obArr)},
    });
  };

  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    if (hf.kind == "ecs_system" || hf.ecsSystem.has_value()) continue;
    std::string baseSym = fnSymPrefix.str() + std::to_string(i);
    std::string ubSym = "__tsfg_ub_" + baseSym;
    llvm::Function *targetF = llvmMod.getFunction(ubSym);
    if (!targetF || targetF->isDeclaration()) {
      targetF = llvmMod.getFunction(baseSym);
    }
    if (!targetF || targetF->isDeclaration()) continue;
    std::string disp = !hf.name.empty() ? hf.name : baseSym;
    scanFunction(static_cast<int64_t>(i), disp, *targetF);
  }

  for (const auto &k : report.ecsKernels) {
    std::string kSym = k.baseSym;
    if (!k.symWasmSimd128.empty()) {
      kSym = k.symWasmSimd128;
    } else if (!k.symNeon.empty()) {
      kSym = k.symNeon;
    } else if (opts.targetIsa == "avx2" && !k.symAvx2.empty()) {
      kSym = k.symAvx2;
    } else if (!k.symV2.empty()) {
      kSym = k.symV2;
    }
    if (llvm::Function *kf = llvmMod.getFunction(kSym); kf && !kf->isDeclaration()) {
      int64_t kIdx = -1;
      for (size_t i = 0; i < prog.functions.size(); ++i) {
        if (prog.functions[i].id == k.functionId) {
          kIdx = static_cast<int64_t>(i);
          break;
        }
      }
      std::string disp = !k.systemName.empty() ? (k.systemName + " (" + kSym + ")") : kSym;
      scanFunction(kIdx, disp, *kf);
    }
  }

  const int64_t totalUnmet = totalNestedSf + totalUncoalescedFuel + totalDynArraySwitch +
                             totalBoxedCall + totalStrictNanInLoop;
  return llvm::json::Object{
      {"schemaVersion", "tsfg.opt-goals.v1"},
      {"tier", "aot"},
      {"summary", llvm::json::Object{
          {"totalUnmetObligations", totalUnmet},
          {"byKind", llvm::json::Object{
              {"VM_COLD_DISPATCH_FALLBACK", 0},
              {"VM_POLYMORPHIC_REG_WEB", 0},
              {"NESTED_SHADOW_FRAME", totalNestedSf},
              {"UNCOALESCED_LOOP_FUEL", totalUncoalescedFuel},
              {"DYNAMIC_ARRAY_KIND_SWITCH", totalDynArraySwitch},
              {"BOXED_CALL_FALLBACK", totalBoxedCall},
              {"STRICT_NAN_SANITIZE_IN_LOOP", totalStrictNanInLoop},
          }},
      }},
      {"functions", std::move(fnArr)},
  };
}

bool auditStrictIeee754Module(const llvm::Module &llvmMod, std::string &errorOut) {
  for (const auto &f : llvmMod) {
    if (f.isDeclaration()) continue;
    if (f.hasFnAttribute("target-features") &&
        f.getFnAttribute("target-features").getValueAsString().contains("+relaxed-simd")) {
      errorOut = "[e3-strict-fp-violation] forbidden +relaxed-simd feature emitted in function '" +
                 f.getName().str() + "'";
      return false;
    }
    if (f.hasFnAttribute("tsfg-fast-math")) {
      continue;
    }
    if (!f.hasFnAttribute("fp-contract") ||
        f.getFnAttribute("fp-contract").getValueAsString() != "off") {
      errorOut = "[e3-strict-fp-violation] missing or forbidden fp-contract mode emitted in function '" +
                 f.getName().str() + "'";
      return false;
    }
    for (const auto &bb : f) {
      for (const auto &inst : bb) {
        if (const auto *ci = llvm::dyn_cast<llvm::CallBase>(&inst)) {
          if (const auto *callee = ci->getCalledFunction()) {
            llvm::Intrinsic::ID iid = callee->getIntrinsicID();
            if (iid == llvm::Intrinsic::fma || iid == llvm::Intrinsic::fmuladd) {
              errorOut = "[e3-strict-fp-violation] forbidden FMA intrinsic emitted in function '" +
                         f.getName().str() + "'";
              return false;
            }
            llvm::StringRef cname = callee->getName();
            if (cname.starts_with("llvm.aarch64.") &&
                (cname.contains("fma") || cname.contains("fms") ||
                 cname.contains("fmla") || cname.contains("fmls"))) {
              errorOut = "[e3-strict-fp-violation] forbidden AArch64 FMA/FMS intrinsic '" +
                         cname.str() + "' emitted in function '" + f.getName().str() + "'";
              return false;
            }
            if (cname.starts_with("llvm.wasm.") && cname.contains("relaxed")) {
              errorOut = "[e3-strict-fp-violation] forbidden wasm relaxed-simd intrinsic emitted in function '" +
                         f.getName().str() + "'";
              return false;
            }
          }
        }
        if (const auto *fpmo = llvm::dyn_cast<llvm::FPMathOperator>(&inst)) {
          if (fpmo->getFastMathFlags().any()) {
            errorOut = "[e3-strict-fp-violation] forbidden fast-math flag emitted in function '" +
                       f.getName().str() + "'";
            return false;
          }
        }
      }
    }
  }
  return true;
}

bool runStrictLoopSimdOptPipeline(llvm::Module &llvmMod, llvm::TargetMachine *tm,
                                  const AotEmitOptions &opts,
                                  LoopSimdPipelineReport &report,
                                  std::string &errorOut,
                                  std::function<void(llvm::Module &)> postInlineExpandFn) {
  for (auto &f : llvmMod) {
    if (!f.isDeclaration()) clearAllFastMathFlags(f);
  }

  if (opts.optLevel >= 2) {
    llvm::LoopAnalysisManager lam;
    llvm::FunctionAnalysisManager fam;
    llvm::ModuleAnalysisManager mam;

    mam.registerPass([&] { return llvm::PassInstrumentationAnalysis(); });
    mam.registerPass([&] { return llvm::LastRunTrackingAnalysis(); });
    mam.registerPass([&] { return llvm::ProfileSummaryAnalysis(); });
    mam.registerPass([&] { return llvm::GlobalsAA(); });
    mam.registerPass([&] { return llvm::FunctionAnalysisManagerModuleProxy(fam); });

    fam.registerPass([&] { return llvm::PassInstrumentationAnalysis(); });
    fam.registerPass([&] { return llvm::LastRunTrackingAnalysis(); });
    if (tm) {
      fam.registerPass([&] { return llvm::TargetIRAnalysis(tm->getTargetIRAnalysis()); });
    } else {
      fam.registerPass([&] { return llvm::TargetIRAnalysis(); });
    }
    fam.registerPass([&] {
      llvm::AAManager aa;
      aa.registerFunctionAnalysis<llvm::BasicAA>();
      aa.registerFunctionAnalysis<llvm::ScopedNoAliasAA>();
      aa.registerFunctionAnalysis<llvm::TypeBasedAA>();
      return aa;
    });
    fam.registerPass([&] { return llvm::BasicAA(); });
    fam.registerPass([&] { return llvm::ScopedNoAliasAA(); });
    fam.registerPass([&] { return llvm::TypeBasedAA(); });
    fam.registerPass([&] { return llvm::SCEVAA(); });
    fam.registerPass([&] { return llvm::DominatorTreeAnalysis(); });
    fam.registerPass([&] { return llvm::PostDominatorTreeAnalysis(); });
    fam.registerPass([&] { return llvm::DominanceFrontierAnalysis(); });
    fam.registerPass([&] { return llvm::RegionInfoAnalysis(); });
    fam.registerPass([&] { return llvm::CycleAnalysis(); });
    fam.registerPass([&] { return llvm::UniformityInfoAnalysis(); });
    fam.registerPass([&] { return llvm::AssumptionAnalysis(); });
    fam.registerPass([&] { return llvm::LoopAnalysis(); });
    fam.registerPass([&] { return llvm::LoopAccessAnalysis(); });
    fam.registerPass([&] { return llvm::DependenceAnalysis(); });
    fam.registerPass([&] { return llvm::ScalarEvolutionAnalysis(); });
    fam.registerPass([&] { return llvm::MemorySSAAnalysis(); });
    fam.registerPass([&] { return llvm::OptimizationRemarkEmitterAnalysis(); });
    fam.registerPass([&] { return llvm::BranchProbabilityAnalysis(); });
    fam.registerPass([&] { return llvm::BlockFrequencyAnalysis(); });
    fam.registerPass([&] { return llvm::DemandedBitsAnalysis(); });
    fam.registerPass([&] { return llvm::LazyValueAnalysis(); });
    fam.registerPass([&] { return llvm::PhiValuesAnalysis(); });
    fam.registerPass([&] { return llvm::MemoryDependenceAnalysis(); });
    fam.registerPass([&] { return llvm::TargetLibraryAnalysis(); });
    fam.registerPass([&] { return llvm::LoopAnalysisManagerFunctionProxy(lam); });
    fam.registerPass([&] { return llvm::ModuleAnalysisManagerFunctionProxy(mam); });

    lam.registerPass([&] { return llvm::PassInstrumentationAnalysis(); });
    lam.registerPass([&] { return llvm::ShouldRunExtraSimpleLoopUnswitch(); });
    lam.registerPass([&] { return llvm::IVUsersAnalysis(); });
    lam.registerPass([&] { return llvm::DDGAnalysis(); });
    lam.registerPass([&] { return llvm::FunctionAnalysisManagerLoopProxy(fam); });

    llvm::FunctionPassManager preInlineFpm;
    preInlineFpm.addPass(llvm::PromotePass());
    preInlineFpm.addPass(llvm::SROAPass(llvm::SROAOptions::ModifyCFG));
    preInlineFpm.addPass(llvm::EarlyCSEPass(/*UseMemorySSA=*/true));
    preInlineFpm.addPass(llvm::InstCombinePass());
    preInlineFpm.addPass(llvm::SimplifyCFGPass());

    llvm::FunctionPassManager postInlineFpm;
    postInlineFpm.addPass(llvm::PromotePass());
    postInlineFpm.addPass(llvm::SROAPass(llvm::SROAOptions::ModifyCFG));
    postInlineFpm.addPass(llvm::EarlyCSEPass(/*UseMemorySSA=*/true));
    postInlineFpm.addPass(llvm::InstCombinePass());
    postInlineFpm.addPass(llvm::SimplifyCFGPass());
    postInlineFpm.addPass(llvm::JumpThreadingPass());
    postInlineFpm.addPass(llvm::SimplifyCFGPass());
    postInlineFpm.addPass(TsfgLazyNanCanonPass());

    llvm::LoopPassManager lpm;
    lpm.addPass(llvm::LoopRotatePass());
    lpm.addPass(llvm::LICMPass(llvm::LICMOptions()));
    lpm.addPass(llvm::IndVarSimplifyPass());
    postInlineFpm.addPass(llvm::createFunctionToLoopPassAdaptor(std::move(lpm), /*UseMemorySSA=*/true));

    postInlineFpm.addPass(TsfgStrictLoopVectorizePass(&report.vectorizedLoops));
    postInlineFpm.addPass(TsfgStrictSlpVectorizePass(&report.slpVectorizedGroups));

    postInlineFpm.addPass(llvm::InstCombinePass());
    postInlineFpm.addPass(llvm::GVNPass());
    postInlineFpm.addPass(llvm::TailCallElimPass());
    postInlineFpm.addPass(TsfgLazyNanCanonPass());
    postInlineFpm.addPass(llvm::SimplifyCFGPass(
        llvm::SimplifyCFGOptions().bonusInstThreshold(0).hoistCommonInsts(false).sinkCommonInsts(false)));
    postInlineFpm.addPass(llvm::ADCEPass());

    if (opts.aotProfile != AotProfile::DevHotreload) {
      for (auto &f : llvmMod) {
        if (f.isDeclaration() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
        preInlineFpm.run(f, fam);
        clearAllFastMathFlags(f);
      }
      runPostSroaModuleInliner(llvmMod, fam, preInlineFpm, opts, report);
      fam.clear();
      optimizePostInlineShadowFramesAndFuel(llvmMod, opts, static_cast<bool>(postInlineExpandFn));
    }

    if (postInlineExpandFn) {
      postInlineExpandFn(llvmMod);
      llvm::AlwaysInlinerPass().run(llvmMod, mam);
      fam.clear();
    }

    for (auto &f : llvmMod) {
      if (f.isDeclaration() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
      postInlineFpm.run(f, fam);
      clearAllFastMathFlags(f);
    }

    if (opts.aotProfile == AotProfile::ReleaseLto) {
      eliminateDeadInternalFns(llvmMod, report);
    }
  }

  for (auto &k : report.ecsKernels) {
    if (!k.symV2.empty()) {
      if (auto *f2 = llvmMod.getFunction(k.symV2)) k.vectorizedV2 = functionHasVectorInstructions(*f2);
    }
    if (!k.symAvx2.empty()) {
      if (auto *fa = llvmMod.getFunction(k.symAvx2)) k.vectorizedAvx2 = functionHasVectorInstructions(*fa);
    }
    if (!k.symWasmSimd128.empty()) {
      if (auto *fw = llvmMod.getFunction(k.symWasmSimd128)) {
        k.vectorizedWasmSimd128 = functionHasVectorInstructions(*fw);
      }
    }
    if (!k.symNeon.empty()) {
      if (auto *fn = llvmMod.getFunction(k.symNeon)) {
        k.vectorizedNeon = functionHasVectorInstructions(*fn);
      }
    }
  }

  report.strictFpClean = auditStrictIeee754Module(llvmMod, errorOut);
  return report.strictFpClean;
}

} // namespace tsfg::unified::aot
