// SPDX-License-Identifier: MIT
// E3 AOT Proven `noalias` Metadata, Strict IEEE-754 `-O2` Loop/SIMD Optimization Pipeline
// (`Promote`/`SROA`, `EarlyCSE`, `LICM`, `LoopRotate`, `IndVarSimplify`, `LoopVectorize`,
// `SLPVectorizer`, `InstCombine`, `GVN`, `SimplifyCFG`, `ADCE`), and Strict FP Module Audit.
#include "aot-loop-simd.h"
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
#include "llvm/Transforms/Scalar/LICM.h"
#include "llvm/Transforms/Scalar/LoopPassManager.h"
#include "llvm/Transforms/Scalar/LoopRotation.h"
#include "llvm/Transforms/Scalar/SROA.h"
#include "llvm/Transforms/Scalar/SimpleLoopUnswitch.h"
#include "llvm/Transforms/Scalar/SimplifyCFG.h"
#include "llvm/IR/CFG.h"
#include "llvm/IR/IntrinsicInst.h"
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
    auto *vecPre = llvm::BasicBlock::Create(ctx, "tsfg.vec.ph", &F, bodyBB);
    auto *vecBody = llvm::BasicBlock::Create(ctx, "tsfg.vec.body", &F, bodyBB);
    auto *vecExit = llvm::BasicBlock::Create(ctx, "tsfg.vec.exit", &F, bodyBB);
    auto *scalarPh = llvm::BasicBlock::Create(ctx, "tsfg.scalar.ph", &F, bodyBB);

    preheader->getTerminator()->replaceSuccessorWith(bodyBB, vecPre);

    llvm::IRBuilder<> phB(vecPre);
    llvm::Value *tripCount = phB.CreateSub(boundVal, initVal, "trip.cnt");
    llvm::Value *vecTrips = phB.CreateAnd(tripCount, llvm::ConstantInt::get(ivTy, ~static_cast<uint64_t>(vf - 1)), "vec.trips");
    llvm::Value *vecEnd = phB.CreateAdd(initVal, vecTrips, "vec.end");
    llvm::Value *hasVec =
        isNeCmp ? phB.CreateICmpNE(vecTrips, llvm::ConstantInt::get(ivTy, 0), "has.vec")
                : (isSignedCmp ? phB.CreateICmpSLT(initVal, vecEnd, "has.vec")
                               : phB.CreateICmpULT(initVal, vecEnd, "has.vec"));
    phB.CreateCondBr(hasVec, vecBody, scalarPh);

    llvm::IRBuilder<> vb(vecBody);
    auto *vecIv = vb.CreatePHI(ivTy, 2, "vec.iv");
    vecIv->addIncoming(initVal, vecPre);

    llvm::DenseMap<llvm::Value *, llvm::Value *> vmap;
    auto getVecOperand = [&](llvm::Value *v) -> llvm::Value * {
      auto it = vmap.find(v);
      if (it != vmap.end()) return it->second;
      llvm::IRBuilder<> splatB(vecPre->getTerminator());
      llvm::Value *splat = splatB.CreateVectorSplat(vf, v);
      vmap[v] = splat;
      return splat;
    };

    const bool isPtr32 = F.getParent()->getDataLayout().getPointerSizeInBits(0) == 32;
    auto makeVecGepIdx = [&](llvm::Value *v, bool isZExt) -> llvm::Value * {
      if (isPtr32) {
        if (v->getType()->isIntegerTy(32)) return v;
        if (v->getType()->getIntegerBitWidth() > 32) return vb.CreateTrunc(v, vb.getInt32Ty());
        return isZExt ? vb.CreateZExt(v, vb.getInt32Ty()) : vb.CreateSExt(v, vb.getInt32Ty());
      }
      if (v->getType()->isIntegerTy(64)) return v;
      return isZExt ? vb.CreateZExt(v, vb.getInt64Ty()) : vb.CreateSExt(v, vb.getInt64Ty());
    };

    for (llvm::Instruction *inst : bodyInsts) {
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
        if (L->isLoopInvariant(ld->getPointerOperand())) {
          llvm::IRBuilder<> hoistB(vecPre->getTerminator());
          auto *hld = hoistB.CreateAlignedLoad(ld->getType(), ld->getPointerOperand(), ld->getAlign());
          vmap[ld] = hoistB.CreateVectorSplat(vf, hld);
          continue;
        }
        auto *origGep = llvm::cast<llvm::GetElementPtrInst>(ld->getPointerOperand());
        llvm::Value *gepIdx = makeVecGepIdx(vecIv, memIsZExt[ld]);
        llvm::Value *vgep = vb.CreateInBoundsGEP(ld->getType(), origGep->getPointerOperand(), gepIdx);
        auto *vld = vb.CreateAlignedLoad(llvm::FixedVectorType::get(ld->getType(), vf), vgep, ld->getAlign());
        vld->copyMetadata(*ld);
        vmap[ld] = vld;
      } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
        auto *origGep = llvm::cast<llvm::GetElementPtrInst>(st->getPointerOperand());
        llvm::Value *gepIdx = makeVecGepIdx(vecIv, memIsZExt[st]);
        llvm::Value *vgep = vb.CreateInBoundsGEP(st->getValueOperand()->getType(), origGep->getPointerOperand(), gepIdx);
        auto *vst = vb.CreateAlignedStore(getVecOperand(st->getValueOperand()), vgep, st->getAlign());
        vst->copyMetadata(*st);
      } else if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(inst)) {
        llvm::Value *vres = vb.CreateBinOp(bo->getOpcode(), getVecOperand(bo->getOperand(0)),
                                           getVecOperand(bo->getOperand(1)));
        if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vres); vi && llvm::isa<llvm::FPMathOperator>(vi)) {
          vi->setFastMathFlags(F.hasFnAttribute("tsfg-fast-math") ? makeOptInFastMathFlags() : llvm::FastMathFlags{});
        }
        vmap[bo] = vres;
      } else if (auto *uo = llvm::dyn_cast<llvm::UnaryOperator>(inst)) {
        llvm::Value *vres = vb.CreateUnOp(uo->getOpcode(), getVecOperand(uo->getOperand(0)));
        if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vres); vi && llvm::isa<llvm::FPMathOperator>(vi)) {
          vi->setFastMathFlags(F.hasFnAttribute("tsfg-fast-math") ? makeOptInFastMathFlags() : llvm::FastMathFlags{});
        }
        vmap[uo] = vres;
      } else if (auto *ci = llvm::dyn_cast<llvm::CastInst>(inst)) {
        vmap[ci] = vb.CreateCast(ci->getOpcode(), getVecOperand(ci->getOperand(0)),
                                 llvm::FixedVectorType::get(ci->getDestTy(), vf));
      } else if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(inst)) {
        vmap[ic] = vb.CreateICmp(ic->getPredicate(), getVecOperand(ic->getOperand(0)),
                                 getVecOperand(ic->getOperand(1)));
      } else if (auto *fc = llvm::dyn_cast<llvm::FCmpInst>(inst)) {
        llvm::Value *vres = vb.CreateFCmp(fc->getPredicate(), getVecOperand(fc->getOperand(0)),
                                          getVecOperand(fc->getOperand(1)));
        if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vres); vi && llvm::isa<llvm::FPMathOperator>(vi)) {
          vi->setFastMathFlags(F.hasFnAttribute("tsfg-fast-math") ? makeOptInFastMathFlags() : llvm::FastMathFlags{});
        }
        vmap[fc] = vres;
      } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(inst)) {
        vmap[si] = vb.CreateSelect(getVecOperand(si->getCondition()),
                                   getVecOperand(si->getTrueValue()),
                                   getVecOperand(si->getFalseValue()));
      }
    }

    llvm::Value *vecIvNext = vb.CreateAdd(vecIv, llvm::ConstantInt::get(ivTy, vf), "vec.iv.next",
                                          !isSignedCmp && !isNeCmp, isSignedCmp);
    vecIv->addIncoming(vecIvNext, vecBody);
    llvm::Value *vecCont =
        isNeCmp ? vb.CreateICmpNE(vecIvNext, vecEnd, "vec.cont")
                : (isSignedCmp ? vb.CreateICmpSLT(vecIvNext, vecEnd, "vec.cont")
                               : vb.CreateICmpULT(vecIvNext, vecEnd, "vec.cont"));
    vb.CreateCondBr(vecCont, vecBody, vecExit);

    llvm::IRBuilder<> veB(vecExit);
    llvm::Value *hasTail =
        isNeCmp ? veB.CreateICmpNE(vecEnd, boundVal, "has.tail")
                : (isSignedCmp ? veB.CreateICmpSLT(vecEnd, boundVal, "has.tail")
                               : veB.CreateICmpULT(vecEnd, boundVal, "has.tail"));
    veB.CreateCondBr(hasTail, scalarPh, exitBB);

    llvm::IRBuilder<> spB(scalarPh);
    auto *scalarStart = spB.CreatePHI(ivTy, 2, "scalar.start");
    scalarStart->addIncoming(initVal, vecPre);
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
// P1-5: Strict 0-ULP Lazy NaN Canonicalization Pass (`TsfgLazyNanCanonPass`)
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
    if ((op0 == X && (op1 == X || isNonNaNConstFP(op1))) ||
        (op1 == X && (op0 == X || isNonNaNConstFP(op0)))) {
      SrcOut = X;
      return true;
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

  llvm::PreservedAnalyses run(llvm::Function &F, llvm::FunctionAnalysisManager &) {
    if (F.isDeclaration() || F.hasFnAttribute("tsfg-fast-math") ||
        F.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
      return llvm::PreservedAnalyses::all();
    }

    llvm::DenseMap<llvm::SelectInst *, llvm::Value *> matchedSelects;
    llvm::SmallVector<llvm::SelectInst *, 32> matchedOrder;
    for (auto &BB : F) {
      for (auto &I : BB) {
        llvm::Value *src = nullptr;
        if (matchCanonicalNanSelect(&I, src)) {
          auto *SI = llvm::cast<llvm::SelectInst>(&I);
          matchedSelects[SI] = src;
          matchedOrder.push_back(SI);
        }
      }
    }
    if (matchedOrder.empty()) return llvm::PreservedAnalyses::all();

    llvm::SmallPtrSet<llvm::Instruction *, 32> mayDirty;
    for (llvm::SelectInst *SI : matchedOrder) {
      mayDirty.insert(SI);
      if (auto *srcInst = llvm::dyn_cast<llvm::Instruction>(matchedSelects[SI])) {
        if (isNanPropagatingFpOp(srcInst)) mayDirty.insert(srcInst);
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
              } else if (!isNonNaNConstFP(iv)) {
                allSafe = false;
                break;
              }
            }
            if (anyDirty && allSafe) {
              mayDirty.insert(PN);
              grew = true;
            }
          } else if (auto *Sel = llvm::dyn_cast<llvm::SelectInst>(&I)) {
            if (matchedSelects.count(Sel)) continue;
            llvm::Value *tv = Sel->getTrueValue();
            llvm::Value *fv = Sel->getFalseValue();
            bool tDirty = llvm::isa<llvm::Instruction>(tv) && mayDirty.count(llvm::cast<llvm::Instruction>(tv));
            bool fDirty = llvm::isa<llvm::Instruction>(fv) && mayDirty.count(llvm::cast<llvm::Instruction>(fv));
            if ((tDirty || fDirty) && (tDirty || isNonNaNConstFP(tv)) && (fDirty || isNonNaNConstFP(fv))) {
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
            cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_alloc_obj" ||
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
                                  std::string &errorOut) {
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
      aa.registerFunctionAnalysis<llvm::SCEVAA>();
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
    postInlineFpm.addPass(llvm::SimplifyCFGPass());
    postInlineFpm.addPass(llvm::ADCEPass());

    if (opts.aotProfile != AotProfile::DevHotreload) {
      for (auto &f : llvmMod) {
        if (f.isDeclaration() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
        preInlineFpm.run(f, fam);
        clearAllFastMathFlags(f);
      }
      runPostSroaModuleInliner(llvmMod, fam, preInlineFpm, opts, report);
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
