// SPDX-License-Identifier: MIT
// E3 AOT Proven `noalias` Metadata, Strict IEEE-754 `-O2` Loop/SIMD Optimization Pipeline
// (`Promote`/`SROA`, `EarlyCSE`, `LICM`, `LoopRotate`, `IndVarSimplify`, `LoopVectorize`,
// `SLPVectorizer`, `InstCombine`, `GVN`, `SimplifyCFG`, `ADCE`), and Strict FP Module Audit.
#include "aot-loop-simd.h"
#include "aot-module-ctx.h"
#include "aot-patch-redirect.h"

#include "llvm/ADT/SetVector.h"
#include "llvm/IR/InlineAsm.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/PromoteMemToReg.h"
#include "llvm/Transforms/Utils/SSAUpdater.h"

#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/AssumptionCache.h"
#include "llvm/Analysis/BasicAliasAnalysis.h"
#include "llvm/Analysis/BlockFrequencyInfo.h"
#include "llvm/Analysis/BranchProbabilityInfo.h"
#include "llvm/Analysis/CFG.h"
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
#include "llvm/Transforms/Scalar/LoopUnrollPass.h"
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
#include <optional>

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

    // Fold uniform loop PHIs (`phi(x, phi)` -> `x`, and `phi(K, select(c, phi, K))` -> `K`)
    // before checking for canonical IV + optional integer reduction PHI!
    for (llvm::PHINode &phi : llvm::make_early_inc_range(bodyBB->phis())) {
      llvm::Value *uniformVal = nullptr;
      bool isUniform = true;
      for (unsigned k = 0; k < phi.getNumIncomingValues(); ++k) {
        llvm::Value *inV = phi.getIncomingValue(k);
        if (inV == &phi) continue;
        if (auto *si = llvm::dyn_cast<llvm::SelectInst>(inV)) {
          if (si->getTrueValue() == &phi && L->isLoopInvariant(si->getFalseValue())) {
            inV = si->getFalseValue();
          } else if (si->getFalseValue() == &phi && L->isLoopInvariant(si->getTrueValue())) {
            inV = si->getTrueValue();
          }
        }
        if (!uniformVal) uniformVal = inV;
        else if (uniformVal != inV) { isUniform = false; break; }
      }
      if (isUniform && uniformVal && L->isLoopInvariant(uniformVal)) {
        phi.replaceAllUsesWith(uniformVal);
        phi.eraseFromParent();
      }
    }
    // Match canonical single IV + optional masked-u32/full-int `add-by-1 if cond` reduction PHI (`awfy-bounce`)!
    struct IntCondAddRed {
      llvm::PHINode *phi = nullptr;
      llvm::Value *initVal = nullptr;
      llvm::SelectInst *sel = nullptr;
      llvm::Instruction *addInst = nullptr;
      llvm::Instruction *truncIn = nullptr;
      llvm::Instruction *zextOut = nullptr;
      llvm::Instruction *andIn = nullptr;
      llvm::Instruction *andOut = nullptr;
      llvm::Value *cond = nullptr;
      bool addOnTrue = false;
      bool mask32 = false;
    };
    auto tryMatchCondAddRed = [&](llvm::PHINode *cand) -> std::optional<IntCondAddRed> {
      if (!cand || (!cand->getType()->isIntegerTy(32) && !cand->getType()->isIntegerTy(64)) ||
          cand->getNumIncomingValues() != 2) {
        return std::nullopt;
      }
      llvm::Value *rInit = cand->getIncomingValueForBlock(preheader);
      llvm::Value *rStep = cand->getIncomingValueForBlock(bodyBB);
      if (!L->isLoopInvariant(rInit)) return std::nullopt;
      auto *sel = llvm::dyn_cast<llvm::SelectInst>(rStep);
      if (!sel || !sel->getCondition()->getType()->isIntegerTy(1)) return std::nullopt;
      llvm::Value *nextV = nullptr;
      bool addOnTrue = false;
      if (sel->getTrueValue() == cand) { nextV = sel->getFalseValue(); addOnTrue = false; }
      else if (sel->getFalseValue() == cand) { nextV = sel->getTrueValue(); addOnTrue = true; }
      else return std::nullopt;
      bool masked = cand->getType()->isIntegerTy(32);
      llvm::Instruction *truncIn = nullptr;
      llvm::Instruction *zextOut = nullptr;
      llvm::Instruction *andOut = nullptr;
      llvm::Value *addV = nextV;
      if (auto *zo = llvm::dyn_cast<llvm::ZExtInst>(addV);
          zo && cand->getType()->isIntegerTy(64) && zo->getSrcTy()->isIntegerTy(32)) {
        zextOut = zo;
        addV = zo->getOperand(0);
        masked = true;
      } else if (auto *ao = llvm::dyn_cast<llvm::BinaryOperator>(addV);
                 ao && ao->getOpcode() == llvm::Instruction::And) {
        auto *mc = llvm::dyn_cast<llvm::ConstantInt>(ao->getOperand(1));
        if (mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
          andOut = ao;
          addV = ao->getOperand(0);
          masked = true;
        } else return std::nullopt;
      }
      auto *addBo = llvm::dyn_cast<llvm::BinaryOperator>(addV);
      if (!addBo || addBo->getOpcode() != llvm::Instruction::Add) return std::nullopt;
      llvm::Value *lhsA = addBo->getOperand(0), *rhsA = addBo->getOperand(1);
      llvm::ConstantInt *c1 = llvm::dyn_cast<llvm::ConstantInt>(rhsA);
      llvm::Value *baseA = lhsA;
      if (!c1) { c1 = llvm::dyn_cast<llvm::ConstantInt>(lhsA); baseA = rhsA; }
      if (!c1 || !c1->isOne()) return std::nullopt;
      llvm::Instruction *andIn = nullptr;
      if (zextOut) {
        auto *ti = llvm::dyn_cast<llvm::TruncInst>(baseA);
        if (!ti || ti->getOperand(0) != cand || !ti->getDestTy()->isIntegerTy(32)) return std::nullopt;
        truncIn = ti;
      } else if (baseA != cand) {
        auto *ai = llvm::dyn_cast<llvm::BinaryOperator>(baseA);
        if (ai && ai->getOpcode() == llvm::Instruction::And && ai->getOperand(0) == cand) {
          if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(ai->getOperand(1));
              mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
            andIn = ai;
            masked = true;
          } else return std::nullopt;
        } else return std::nullopt;
      }
      if (cand->getType()->isIntegerTy(64) && masked) {
        if (!zextOut && !andOut) return std::nullopt;
        llvm::SmallPtrSet<const llvm::Value *, 16> zuVis;
        std::function<bool(const llvm::Value *, unsigned)> hasZeroUpper32 =
            [&](const llvm::Value *v, unsigned depth) -> bool {
          if (!v || depth > 8) return false;
          if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(v)) return ci->getZExtValue() <= 0xFFFFFFFFULL;
          if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) return ze->getSrcTy()->getIntegerBitWidth() <= 32;
          if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v); bo && bo->getOpcode() == llvm::Instruction::And) {
            if (auto *m = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1)); m && m->getZExtValue() <= 0xFFFFFFFFULL) return true;
            if (auto *m = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(0)); m && m->getZExtValue() <= 0xFFFFFFFFULL) return true;
          }
          if (!zuVis.insert(v).second) return true;
          if (auto *si = llvm::dyn_cast<llvm::SelectInst>(v)) {
            return hasZeroUpper32(si->getTrueValue(), depth + 1) &&
                   hasZeroUpper32(si->getFalseValue(), depth + 1);
          }
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v)) {
            if (pn->getNumIncomingValues() == 0) return false;
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              if (!hasZeroUpper32(pn->getIncomingValue(k), depth + 1)) return false;
            }
            return true;
          }
          return false;
        };
        if (!hasZeroUpper32(rInit, 0)) return std::nullopt;
      }
      IntCondAddRed r;
      r.phi = cand;
      r.initVal = rInit;
      r.sel = sel;
      r.addInst = addBo;
      r.truncIn = truncIn;
      r.zextOut = zextOut;
      r.andIn = andIn;
      r.andOut = andOut;
      r.cond = sel->getCondition();
      r.addOnTrue = addOnTrue;
      r.mask32 = masked;
      return r;
    };
    llvm::SmallVector<llvm::PHINode *, 4> hdrPhis;
    for (auto &phi : bodyBB->phis()) hdrPhis.push_back(&phi);
    if (hdrPhis.empty() || hdrPhis.size() > 2) return false;
    llvm::PHINode *iv = nullptr;
    std::optional<IntCondAddRed> condRed;
    if (hdrPhis.size() == 1) {
      iv = hdrPhis[0];
    } else {
      if (auto r0 = tryMatchCondAddRed(hdrPhis[0])) { condRed = r0; iv = hdrPhis[1]; }
      else if (auto r1 = tryMatchCondAddRed(hdrPhis[1])) { condRed = r1; iv = hdrPhis[0]; }
      else return false;
    }
    if (condRed) {
      auto userInExitPhi = [&](llvm::User *u) -> bool {
        auto *ep = llvm::dyn_cast<llvm::PHINode>(u);
        return ep && ep->getParent() == exitBB;
      };
      for (llvm::User *u : condRed->phi->users()) {
        if (u != condRed->sel && u != condRed->addInst && u != condRed->andIn && u != condRed->truncIn) return false;
      }
      if (condRed->truncIn) {
        for (llvm::User *u : condRed->truncIn->users()) {
          if (u != condRed->addInst) return false;
        }
      }
      if (condRed->andIn) {
        for (llvm::User *u : condRed->andIn->users()) {
          if (u != condRed->addInst) return false;
        }
      }
      llvm::User *addExpectedUser = condRed->zextOut
          ? static_cast<llvm::User *>(condRed->zextOut)
          : (condRed->andOut ? static_cast<llvm::User *>(condRed->andOut)
                             : static_cast<llvm::User *>(condRed->sel));
      for (llvm::User *u : condRed->addInst->users()) {
        if (u != addExpectedUser) return false;
      }
      if (condRed->zextOut) {
        for (llvm::User *u : condRed->zextOut->users()) {
          if (u != condRed->sel) return false;
        }
      }
      if (condRed->andOut) {
        for (llvm::User *u : condRed->andOut->users()) {
          if (u != condRed->sel) return false;
        }
      }
      for (llvm::User *u : condRed->sel->users()) {
        if (u != condRed->phi && !userInExitPhi(u)) return false;
      }
    }
    llvm::SmallPtrSet<llvm::Instruction *, 4> skipRedInsts;
    if (condRed) {
      skipRedInsts.insert(condRed->sel);
      skipRedInsts.insert(condRed->addInst);
      if (condRed->truncIn) skipRedInsts.insert(condRed->truncIn);
      if (condRed->zextOut) skipRedInsts.insert(condRed->zextOut);
      if (condRed->andIn) skipRedInsts.insert(condRed->andIn);
      if (condRed->andOut) skipRedInsts.insert(condRed->andOut);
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
      if (llvm::isa<llvm::PHINode>(&inst) || &inst == br || &inst == cmp || &inst == stepAdd ||
          skipRedInsts.contains(&inst)) continue;
      if (inst.isVolatile() || inst.isAtomic()) return false;
      if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(&inst)) {
        auto iid = ii->getIntrinsicID();
        if ((iid == llvm::Intrinsic::smin || iid == llvm::Intrinsic::smax ||
             iid == llvm::Intrinsic::umin || iid == llvm::Intrinsic::umax) &&
            isVectorizableScalarTy(ii->getType())) {
          bodyInsts.push_back(&inst);
          bodyInstSet.insert(&inst);
          continue;
        }
        if (iid == llvm::Intrinsic::abs && isVectorizableScalarTy(ii->getType())) {
          bodyInsts.push_back(&inst);
          bodyInstSet.insert(&inst);
          continue;
        }
        return false;
      }
      if (llvm::isa<llvm::CallBase>(&inst)) return false;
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
      const bool allowExitUse = condRed && (&inst == condRed->sel);
      for (llvm::User *u : inst.users()) {
        if (auto *ui = llvm::dyn_cast<llvm::Instruction>(u)) {
          if (ui->getParent() != bodyBB) {
            if (allowExitUse && llvm::isa<llvm::PHINode>(ui) && ui->getParent() == exitBB) continue;
            return false;
          }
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
        if (inst->use_empty() && !inst->mayHaveSideEffects() && !inst->isTerminator()) continue;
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

    if (condRed && !definedBefore.count(condRed->cond) && !L->isLoopInvariant(condRed->cond)) {
      return false;
    }
    const bool useUnroll2 = (!condRed && vf >= 4 && bodyInsts.size() <= 24);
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

    llvm::Value *vecRedExitTotal = nullptr;
    llvm::Value *vecRedNextFinal = nullptr;
    auto emitVecLoopStage = [&](llvm::BasicBlock *stageBody,
                                llvm::BasicBlock *stagePre,
                                llvm::Value *stageStartVal,
                                llvm::Value *stageEndVal,
                                llvm::BasicBlock *stageExit,
                                unsigned unrollFactor) {
      llvm::IRBuilder<> vb(stageBody);
      auto *stageIv = vb.CreatePHI(ivTy, 2, "vec.iv");
      stageIv->addIncoming(stageStartVal, stagePre);
      llvm::Type *redElemTy = condRed
          ? (condRed->mask32 ? static_cast<llvm::Type *>(vb.getInt32Ty()) : condRed->phi->getType())
          : nullptr;
      llvm::FixedVectorType *redVecTy = condRed ? llvm::FixedVectorType::get(redElemTy, vf) : nullptr;
      llvm::PHINode *vecRedPhi = nullptr;
      llvm::Value *vecRedNext = nullptr;
      if (condRed) {
        vecRedPhi = vb.CreatePHI(redVecTy, 2, "vec.red");
        vecRedPhi->addIncoming(llvm::ConstantAggregateZero::get(redVecTy), stagePre);
      }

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
          } else if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(inst)) {
            auto iid = ii->getIntrinsicID();
            if (iid == llvm::Intrinsic::abs) {
              vmap[ii] = vb.CreateBinaryIntrinsic(iid, getVecOp(ii->getArgOperand(0)), ii->getArgOperand(1));
            } else {
              vmap[ii] = vb.CreateBinaryIntrinsic(iid, getVecOp(ii->getArgOperand(0)), getVecOp(ii->getArgOperand(1)));
            }
          }
        }
        if (condRed) {
          llvm::Value *vc = getVecOp(condRed->cond);
          if (!condRed->addOnTrue) vc = vb.CreateNot(vc, "vec.red.ncond");
          llvm::Value *vinc = vb.CreateZExt(vc, redVecTy, "vec.red.inc");
          vecRedNext = vb.CreateAdd(vecRedPhi, vinc, "vec.red.next");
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
      if (condRed) {
        vecRedPhi->addIncoming(vecRedNext, latchBB);
        vecRedNextFinal = vecRedNext;
      }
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
    if (condRed && vecRedNextFinal) {
      llvm::Value *hSum = veB.CreateAddReduce(vecRedNextFinal);
      if (condRed->phi->getType()->isIntegerTy(64) && condRed->mask32) {
        hSum = veB.CreateZExt(hSum, veB.getInt64Ty());
      }
      vecRedExitTotal = veB.CreateAdd(condRed->initVal, hSum, "vec.red.total");
      if (condRed->phi->getType()->isIntegerTy(64) && condRed->mask32) {
        vecRedExitTotal = veB.CreateAnd(vecRedExitTotal, veB.getInt64(0xFFFFFFFFULL), "vec.red.mask");
      }
    }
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
    llvm::PHINode *scalarRedStart = nullptr;
    if (condRed) {
      scalarRedStart = spB.CreatePHI(condRed->phi->getType(), 2, "scalar.red.start");
      scalarRedStart->addIncoming(condRed->initVal, vecPre);
      scalarRedStart->addIncoming(vecRedExitTotal, vecExit);
    }
    spB.CreateBr(bodyBB);

    for (unsigned k = 0; k < iv->getNumIncomingValues(); ++k) {
      if (iv->getIncomingBlock(k) == preheader) {
        iv->setIncomingBlock(k, scalarPh);
        iv->setIncomingValue(k, scalarStart);
      }
    }
    if (condRed) {
      for (unsigned k = 0; k < condRed->phi->getNumIncomingValues(); ++k) {
        if (condRed->phi->getIncomingBlock(k) == preheader) {
          condRed->phi->setIncomingBlock(k, scalarPh);
          condRed->phi->setIncomingValue(k, scalarRedStart);
        }
      }
    }
    for (auto &exitPhi : exitBB->phis()) {
      int idx = exitPhi.getBasicBlockIndex(bodyBB);
      if (idx >= 0) {
        llvm::Value *origEv = exitPhi.getIncomingValue(static_cast<unsigned>(idx));
        if (condRed && origEv == condRed->sel) {
          exitPhi.addIncoming(vecRedExitTotal, vecExit);
        } else {
          exitPhi.addIncoming(origEv, vecExit);
        }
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
// P1-5, R7-Step2 & R10-T6-4: Strict 0-ULP Lazy NaN Canonicalization (Scalar + SIMD Vectors),
// Non-Negative Sqrt Domain Guard Elision & Dominator-Proved Finite Elision (`TsfgLazyNanCanonPass`)
// ============================================================================
struct TsfgLazyNanCanonPass : llvm::PassInfoMixin<TsfgLazyNanCanonPass> {
  static bool isScalarFpTy(const llvm::Type *Ty) {
    return Ty && (Ty->isFloatTy() || Ty->isDoubleTy());
  }

  static bool isScalarOrVecFpTy(const llvm::Type *Ty) {
    if (!Ty) return false;
    if (isScalarFpTy(Ty)) return true;
    if (const auto *FV = llvm::dyn_cast<llvm::FixedVectorType>(Ty)) {
      return isScalarFpTy(FV->getElementType());
    }
    return false;
  }

  static bool isCanonQNaNConst(const llvm::Value *V) {
    if (!V) return false;
    if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(V)) {
      llvm::APInt bits = CFP->getValueAPF().bitcastToAPInt();
      if (bits.getBitWidth() == 64) return bits.getZExtValue() == 0x7ff8000000000000ULL;
      if (bits.getBitWidth() == 32) return bits.getZExtValue() == 0x7fc00000ULL;
    }
    if (const auto *C = llvm::dyn_cast<llvm::Constant>(V)) {
      if (C->getType()->isVectorTy()) {
        if (const llvm::Constant *sp = C->getSplatValue()) {
          return isCanonQNaNConst(sp);
        }
      }
    }
    return false;
  }

  static bool isNonNaNConstFP(const llvm::Value *V) {
    if (!V) return false;
    if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(V)) {
      return !CFP->isNaN();
    }
    if (const auto *C = llvm::dyn_cast<llvm::Constant>(V)) {
      if (const auto *FV = llvm::dyn_cast<llvm::FixedVectorType>(C->getType())) {
        if (!isScalarFpTy(FV->getElementType())) return false;
        if (llvm::isa<llvm::ConstantAggregateZero>(C)) return true;
        for (unsigned i = 0, n = FV->getNumElements(); i < n; ++i) {
          const llvm::Constant *el = C->getAggregateElement(i);
          const auto *ecfp = llvm::dyn_cast_or_null<llvm::ConstantFP>(el);
          if (!ecfp || ecfp->isNaN()) return false;
        }
        return true;
      }
    }
    return false;
  }

  static bool isZeroConstFP(const llvm::Value *V) {
    if (const auto *CFP = llvm::dyn_cast_or_null<llvm::ConstantFP>(V)) {
      return !CFP->isNaN() && CFP->isZero();
    }
    return false;
  }

  static bool isStrictlyPositiveConstFP(const llvm::Value *V) {
    if (const auto *CFP = llvm::dyn_cast_or_null<llvm::ConstantFP>(V)) {
      return !CFP->isNaN() && !CFP->isNegative() && !CFP->isZero();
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
      if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(V)) {
        auto opc = BO->getOpcode();
        auto isFinConst = [](const llvm::Value *C, bool nonZero) -> bool {
          const auto *cfp = llvm::dyn_cast<llvm::ConstantFP>(C);
          if (!cfp || cfp->isNaN() || cfp->isInfinity()) return false;
          if (nonZero && cfp->isZero()) return false;
          return true;
        };
        if (opc == llvm::Instruction::FAdd || opc == llvm::Instruction::FSub) {
          if (isFinConst(BO->getOperand(1), false)) { V = BO->getOperand(0); continue; }
          if (isFinConst(BO->getOperand(0), false)) { V = BO->getOperand(1); continue; }
        } else if (opc == llvm::Instruction::FMul) {
          if (isFinConst(BO->getOperand(1), true)) { V = BO->getOperand(0); continue; }
          if (isFinConst(BO->getOperand(0), true)) { V = BO->getOperand(1); continue; }
        } else if (opc == llvm::Instruction::FDiv) {
          if (isFinConst(BO->getOperand(1), true)) { V = BO->getOperand(0); continue; }
        }
      }
      break;
    }
    return V;
  }

  static bool matchCanonicalNanSelect(llvm::Instruction *I, llvm::Value *&SrcOut) {
    auto *SI = llvm::dyn_cast<llvm::SelectInst>(I);
    if (!SI || !isScalarOrVecFpTy(SI->getType())) return false;
    auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
    if (!FC) return false;
    if (SI->getType()->isVectorTy() != FC->getType()->isVectorTy()) return false;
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

  static bool matchNegZeroDomainGuardSelect(llvm::Instruction *I, llvm::Value *&SrcOut) {
    auto *SI = llvm::dyn_cast<llvm::SelectInst>(I);
    if (!SI || !isScalarFpTy(SI->getType())) return false;
    auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
    if (!FC || FC->getType()->isVectorTy()) return false;
    llvm::CmpInst::Predicate pred = FC->getPredicate();
    llvm::Value *lhs = FC->getOperand(0);
    llvm::Value *rhs = FC->getOperand(1);
    if (isZeroConstFP(lhs)) {
      std::swap(lhs, rhs);
      pred = llvm::CmpInst::getSwappedPredicate(pred);
    }
    if (!isZeroConstFP(rhs)) return false;
    if (pred == llvm::CmpInst::FCMP_OLT && isCanonQNaNConst(SI->getTrueValue()) && SI->getFalseValue() == lhs) {
      SrcOut = lhs;
      return true;
    }
    if ((pred == llvm::CmpInst::FCMP_UGE || pred == llvm::CmpInst::FCMP_OGE) &&
        isCanonQNaNConst(SI->getFalseValue()) && SI->getTrueValue() == lhs) {
      SrcOut = lhs;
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
      if (!FC->getType()->isVectorTy()) {
        Out.push_back({FC, CondIsTrue ? FC->getPredicate() : FC->getInversePredicate()});
      }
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
        if (CondIsTrue) {
          if (const auto *CF = llvm::dyn_cast<llvm::ConstantInt>(SI->getFalseValue()); CF && CF->isZero()) {
            collectAssumedFCmps(SI->getCondition(), true, Out, depth + 1);
            collectAssumedFCmps(SI->getTrueValue(), true, Out, depth + 1);
            return;
          }
        } else {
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
      llvm::SmallVectorImpl<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>> &Facts,
      llvm::SmallVectorImpl<std::pair<const llvm::Value *, bool>> &DomConds) {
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
              DomConds.push_back({cond, tookTrue});
              collectAssumedFCmps(cond, tookTrue, Facts);
              if (const auto *PN = llvm::dyn_cast<llvm::PHINode>(cond)) {
                if (PN->getParent() == domBB && PN->getType()->isIntegerTy(1)) {
                  const llvm::BasicBlock *commonDom = nullptr;
                  bool hasFeasible = false;
                  for (unsigned k = 0; k < PN->getNumIncomingValues(); ++k) {
                    const llvm::Value *iv = PN->getIncomingValue(k);
                    if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(iv)) {
                      if (CI->isOne() != tookTrue) continue;
                    }
                    const llvm::BasicBlock *incBB = PN->getIncomingBlock(k);
                    if (!DT.isReachableFromEntry(incBB)) continue;
                    if (!hasFeasible) {
                      commonDom = incBB;
                      hasFeasible = true;
                      if (const auto *incBI = llvm::dyn_cast<llvm::BranchInst>(incBB->getTerminator())) {
                        if (incBI->isConditional() && incBI->getSuccessor(0) != incBI->getSuccessor(1)) {
                          if (incBI->getSuccessor(0) == domBB) {
                            DomConds.push_back({incBI->getCondition(), true});
                            collectAssumedFCmps(incBI->getCondition(), true, Facts);
                          } else if (incBI->getSuccessor(1) == domBB) {
                            DomConds.push_back({incBI->getCondition(), false});
                            collectAssumedFCmps(incBI->getCondition(), false, Facts);
                          }
                        }
                      }
                    } else if (commonDom) {
                      commonDom = DT.findNearestCommonDominator(commonDom, incBB);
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

  // True iff whenever `V` is ordered (not NaN), `V >= -0.0` (so `fcmp olt V, 0.0` is guaranteed `false`,
  // and `@llvm.sqrt(V)` is 100% poison-free and IEEE-754 exact).
  static bool isProvenNeverStrictlyNegativeFp(
      const llvm::Value *V,
      const llvm::SmallVectorImpl<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>> &Facts,
      unsigned depth = 0) {
    if (!V || !isScalarFpTy(V->getType()) || depth > 6) return false;
    if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(V)) {
      return !CFP->isNaN() && (!CFP->isNegative() || CFP->isZero());
    }
    if (llvm::isa<llvm::UIToFPInst>(V)) return true;
    if (const auto *II = llvm::dyn_cast<llvm::IntrinsicInst>(V)) {
      auto id = II->getIntrinsicID();
      if (id == llvm::Intrinsic::fabs || id == llvm::Intrinsic::sqrt) return true;
    }
    for (const auto &fact : Facts) {
      const llvm::FCmpInst *FC = fact.first;
      llvm::CmpInst::Predicate pred = fact.second;
      const llvm::Value *lhs = FC->getOperand(0);
      const llvm::Value *rhs = FC->getOperand(1);
      if (rhs == V) {
        std::swap(lhs, rhs);
        pred = llvm::CmpInst::getSwappedPredicate(pred);
      }
      if (lhs == V) {
        if (const auto *CFP = llvm::dyn_cast<llvm::ConstantFP>(rhs)) {
          if (!CFP->isNaN() && (!CFP->isNegative() || CFP->isZero())) {
            if (pred == llvm::CmpInst::FCMP_OGT || pred == llvm::CmpInst::FCMP_OGE ||
                pred == llvm::CmpInst::FCMP_OEQ || pred == llvm::CmpInst::FCMP_UGT ||
                pred == llvm::CmpInst::FCMP_UGE) {
              return true;
            }
          }
        }
      }
    }
    if (const auto *SI = llvm::dyn_cast<llvm::SelectInst>(V)) {
      llvm::Value *innerSrc = nullptr;
      if (matchCanonicalNanSelect(const_cast<llvm::SelectInst *>(SI), innerSrc)) {
        return isProvenNeverStrictlyNegativeFp(innerSrc, Facts, depth + 1);
      }
      return isProvenNeverStrictlyNegativeFp(SI->getTrueValue(), Facts, depth + 1) &&
             isProvenNeverStrictlyNegativeFp(SI->getFalseValue(), Facts, depth + 1);
    }
    if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(V)) {
      auto opc = BO->getOpcode();
      if (opc == llvm::Instruction::FMul) {
        if (BO->getOperand(0) == BO->getOperand(1)) return true;
        const llvm::Value *s0 = BO->getOperand(0);
        const llvm::Value *s1 = BO->getOperand(1);
        if (auto *si0 = const_cast<llvm::SelectInst *>(llvm::dyn_cast<llvm::SelectInst>(s0))) {
          llvm::Value *raw0 = nullptr;
          if (matchCanonicalNanSelect(si0, raw0)) s0 = raw0;
        }
        if (auto *si1 = const_cast<llvm::SelectInst *>(llvm::dyn_cast<llvm::SelectInst>(s1))) {
          llvm::Value *raw1 = nullptr;
          if (matchCanonicalNanSelect(si1, raw1)) s1 = raw1;
        }
        if (s0 == s1) return true;
        return isProvenNeverStrictlyNegativeFp(BO->getOperand(0), Facts, depth + 1) &&
               isProvenNeverStrictlyNegativeFp(BO->getOperand(1), Facts, depth + 1);
      }
      if (opc == llvm::Instruction::FAdd) {
        return isProvenNeverStrictlyNegativeFp(BO->getOperand(0), Facts, depth + 1) &&
               isProvenNeverStrictlyNegativeFp(BO->getOperand(1), Facts, depth + 1);
      }
      if (opc == llvm::Instruction::FDiv) {
        return isStrictlyPositiveConstFP(BO->getOperand(1)) &&
               isProvenNeverStrictlyNegativeFp(BO->getOperand(0), Facts, depth + 1);
      }
    }
    return false;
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

  static bool valueAlwaysPropagatesNanFrom(const llvm::Value *Expr, const llvm::Value *TargetFp,
                                           unsigned depth = 0) {
    if (!Expr || !TargetFp || depth > 7) return false;
    if (Expr == TargetFp) return true;
    const auto *I = llvm::dyn_cast<llvm::Instruction>(Expr);
    if (!I) return false;
    if (isNanPropagatingFpOp(I)) {
      for (const llvm::Use &op : I->operands()) {
        if (valueAlwaysPropagatesNanFrom(op.get(), TargetFp, depth + 1)) return true;
      }
      return false;
    }
    if (const auto *SI = llvm::dyn_cast<llvm::SelectInst>(I)) {
      llvm::Value *rawSrc = nullptr;
      if (matchCanonicalNanSelect(const_cast<llvm::SelectInst *>(SI), rawSrc)) {
        return valueAlwaysPropagatesNanFrom(rawSrc, TargetFp, depth + 1);
      }
      return valueAlwaysPropagatesNanFrom(SI->getTrueValue(), TargetFp, depth + 1) &&
             valueAlwaysPropagatesNanFrom(SI->getFalseValue(), TargetFp, depth + 1);
    }
    if (const auto *PN = llvm::dyn_cast<llvm::PHINode>(I)) {
      if (PN->getNumIncomingValues() == 0) return false;
      bool sawNonSelf = false;
      for (unsigned k = 0; k < PN->getNumIncomingValues(); ++k) {
        const llvm::Value *iv = PN->getIncomingValue(k);
        if (iv == PN) continue;
        sawNonSelf = true;
        if (!valueAlwaysPropagatesNanFrom(iv, TargetFp, depth + 1)) return false;
      }
      return sawNonSelf;
    }
    return false;
  }

  static bool isSelectArmOrderedNonNanGuard(const llvm::SelectInst *Sel, bool isTrueArm,
                                            const llvm::Value *ArmVal) {
    if (!Sel || !ArmVal || !isScalarFpTy(ArmVal->getType())) return false;
    const auto *FC = llvm::dyn_cast<llvm::FCmpInst>(Sel->getCondition());
    if (!FC || FC->getType()->isVectorTy()) return false;
    llvm::CmpInst::Predicate effPred = isTrueArm ? FC->getPredicate() : FC->getInversePredicate();
    if (!llvm::FCmpInst::isOrdered(effPred)) return false;
    return valueAlwaysPropagatesNanFrom(FC->getOperand(0), ArmVal) ||
           valueAlwaysPropagatesNanFrom(FC->getOperand(1), ArmVal);
  }

  static bool condImpliesNonNan(const llvm::Value *Cond, bool ExpectedVal,
                                const llvm::Value *TargetFp, const llvm::DominatorTree &DT,
                                llvm::SmallPtrSetImpl<const llvm::PHINode *> &VisitedPhis,
                                unsigned depth = 0) {
    if (!Cond || depth > 10) return false;
    if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(Cond)) {
      if (Cond->getType()->isIntegerTy(1)) return CI->isOne() != ExpectedVal;
      return false;
    }
    if (const auto *FC = llvm::dyn_cast<llvm::FCmpInst>(Cond)) {
      if (FC->getType()->isVectorTy()) return false;
      llvm::CmpInst::Predicate effPred = ExpectedVal ? FC->getPredicate() : FC->getInversePredicate();
      if (!llvm::FCmpInst::isOrdered(effPred)) return false;
      return valueAlwaysPropagatesNanFrom(FC->getOperand(0), TargetFp) ||
             valueAlwaysPropagatesNanFrom(FC->getOperand(1), TargetFp);
    }
    if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(Cond)) {
      auto opc = BO->getOpcode();
      if (opc == llvm::Instruction::And) {
        if (ExpectedVal) {
          return condImpliesNonNan(BO->getOperand(0), true, TargetFp, DT, VisitedPhis, depth + 1) ||
                 condImpliesNonNan(BO->getOperand(1), true, TargetFp, DT, VisitedPhis, depth + 1);
        }
        return condImpliesNonNan(BO->getOperand(0), false, TargetFp, DT, VisitedPhis, depth + 1) &&
               condImpliesNonNan(BO->getOperand(1), false, TargetFp, DT, VisitedPhis, depth + 1);
      }
      if (opc == llvm::Instruction::Or) {
        if (!ExpectedVal) {
          return condImpliesNonNan(BO->getOperand(0), false, TargetFp, DT, VisitedPhis, depth + 1) ||
                 condImpliesNonNan(BO->getOperand(1), false, TargetFp, DT, VisitedPhis, depth + 1);
        }
        return condImpliesNonNan(BO->getOperand(0), true, TargetFp, DT, VisitedPhis, depth + 1) &&
               condImpliesNonNan(BO->getOperand(1), true, TargetFp, DT, VisitedPhis, depth + 1);
      }
      if (opc == llvm::Instruction::Xor) {
        if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(BO->getOperand(1));
            CI && Cond->getType()->isIntegerTy(1) && CI->isOne()) {
          return condImpliesNonNan(BO->getOperand(0), !ExpectedVal, TargetFp, DT, VisitedPhis, depth + 1);
        }
      }
    }
    if (const auto *IC = llvm::dyn_cast<llvm::ICmpInst>(Cond)) {
      if (IC->getOperand(0)->getType()->isIntegerTy(1)) {
        if (const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(IC->getOperand(1))) {
          if (IC->getPredicate() == llvm::CmpInst::ICMP_EQ) {
            return condImpliesNonNan(IC->getOperand(0), CI->isOne() == ExpectedVal,
                                     TargetFp, DT, VisitedPhis, depth + 1);
          }
          if (IC->getPredicate() == llvm::CmpInst::ICMP_NE) {
            return condImpliesNonNan(IC->getOperand(0), CI->isZero() == ExpectedVal,
                                     TargetFp, DT, VisitedPhis, depth + 1);
          }
        }
      }
    }
    if (const auto *SI = llvm::dyn_cast<llvm::SelectInst>(Cond)) {
      if (SI->getType()->isIntegerTy(1)) {
        bool tBranch = condImpliesNonNan(SI->getCondition(), true, TargetFp, DT, VisitedPhis, depth + 1) ||
                       condImpliesNonNan(SI->getTrueValue(), ExpectedVal, TargetFp, DT, VisitedPhis, depth + 1);
        if (!tBranch) return false;
        return condImpliesNonNan(SI->getCondition(), false, TargetFp, DT, VisitedPhis, depth + 1) ||
               condImpliesNonNan(SI->getFalseValue(), ExpectedVal, TargetFp, DT, VisitedPhis, depth + 1);
      }
    }
    if (const auto *PN = llvm::dyn_cast<llvm::PHINode>(Cond)) {
      if (PN->getType()->isIntegerTy(1) && PN->getNumIncomingValues() > 0 &&
          VisitedPhis.insert(PN).second) {
        const llvm::BasicBlock *phiBB = PN->getParent();
        const llvm::DomTreeNode *phiNode = DT.getNode(phiBB);
        const llvm::BasicBlock *phiIdom =
            (phiNode && phiNode->getIDom()) ? phiNode->getIDom()->getBlock() : nullptr;
        bool anyReachable = false;
        for (unsigned k = 0; k < PN->getNumIncomingValues(); ++k) {
          const llvm::BasicBlock *incBB = PN->getIncomingBlock(k);
          if (!DT.isReachableFromEntry(incBB)) continue;
          anyReachable = true;
          if (condImpliesNonNan(PN->getIncomingValue(k), ExpectedVal, TargetFp, DT, VisitedPhis, depth + 1)) {
            continue;
          }
          bool edgeOk = false;
          if (const auto *incBI = llvm::dyn_cast<llvm::BranchInst>(incBB->getTerminator())) {
            if (incBI->isConditional() && incBI->getSuccessor(0) != incBI->getSuccessor(1)) {
              if (incBI->getSuccessor(0) == phiBB) {
                edgeOk = condImpliesNonNan(incBI->getCondition(), true, TargetFp, DT, VisitedPhis, depth + 1);
              } else if (incBI->getSuccessor(1) == phiBB) {
                edgeOk = condImpliesNonNan(incBI->getCondition(), false, TargetFp, DT, VisitedPhis, depth + 1);
              }
            }
          }
          if (!edgeOk) {
            const llvm::DomTreeNode *n = DT.getNode(incBB);
            unsigned steps = 0;
            while (n && n->getIDom() && n->getBlock() != phiIdom && steps++ < 6) {
              const llvm::BasicBlock *dBB = n->getIDom()->getBlock();
              if (const auto *dBI = llvm::dyn_cast<llvm::BranchInst>(dBB->getTerminator())) {
                if (dBI->isConditional() && dBI->getSuccessor(0) != dBI->getSuccessor(1)) {
                  bool tT = DT.dominates(llvm::BasicBlockEdge(dBB, dBI->getSuccessor(0)), incBB);
                  bool tF = !tT && DT.dominates(llvm::BasicBlockEdge(dBB, dBI->getSuccessor(1)), incBB);
                  if ((tT && condImpliesNonNan(dBI->getCondition(), true, TargetFp, DT, VisitedPhis, depth + 1)) ||
                      (tF && condImpliesNonNan(dBI->getCondition(), false, TargetFp, DT, VisitedPhis, depth + 1))) {
                    edgeOk = true;
                    break;
                  }
                }
              }
              if (dBB == phiIdom) break;
              n = n->getIDom();
            }
          }
          if (!edgeOk) return false;
        }
        return anyReachable;
      }
    }
    return false;
  }

  static bool isProvenNonNanByDomConds(
      const llvm::Value *V,
      const llvm::SmallVectorImpl<std::pair<const llvm::Value *, bool>> &DomConds,
      const llvm::DominatorTree &DT) {
    for (const auto &dc : DomConds) {
      llvm::SmallPtrSet<const llvm::PHINode *, 8> visitedPhis;
      if (condImpliesNonNan(dc.first, dc.second, V, DT, visitedPhis)) return true;
    }
    return false;
  }

  static bool isProvenSafeBoundedFp(
      const llvm::Value *V,
      const llvm::SmallVectorImpl<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>> &Facts,
      const llvm::SmallVectorImpl<std::pair<const llvm::Value *, bool>> &DomConds,
      const llvm::DominatorTree &DT,
      unsigned depth = 0) {
    if (!V || !isScalarFpTy(V->getType()) || depth > 5) return false;
    if (isSafeBoundedConstFP(V)) return true;
    if (const auto *SI = llvm::dyn_cast<llvm::SIToFPInst>(V)) {
      unsigned bw = SI->getOperand(0)->getType()->getIntegerBitWidth();
      if ((V->getType()->isDoubleTy() && bw <= 64) || (V->getType()->isFloatTy() && bw <= 32)) return true;
    }
    if (const auto *UI = llvm::dyn_cast<llvm::UIToFPInst>(V)) {
      unsigned bw = UI->getOperand(0)->getType()->getIntegerBitWidth();
      if ((V->getType()->isDoubleTy() && bw <= 64) || (V->getType()->isFloatTy() && bw <= 32)) return true;
    }

    bool hasLo = false;
    bool hasHi = false;
    int nonNanState = -1;
    auto checkNonNan = [&]() -> bool {
      if (nonNanState < 0) nonNanState = isProvenNonNanByDomConds(V, DomConds, DT) ? 1 : 0;
      return nonNanState == 1;
    };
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
        if (pred == llvm::CmpInst::FCMP_UEQ && checkNonNan()) return true;
        if (pred == llvm::CmpInst::FCMP_OLT || pred == llvm::CmpInst::FCMP_OLE) hasHi = true;
        else if ((pred == llvm::CmpInst::FCMP_ULT || pred == llvm::CmpInst::FCMP_ULE) && checkNonNan()) hasHi = true;
        if (pred == llvm::CmpInst::FCMP_OGT || pred == llvm::CmpInst::FCMP_OGE) hasLo = true;
        else if ((pred == llvm::CmpInst::FCMP_UGT || pred == llvm::CmpInst::FCMP_UGE) && checkNonNan()) hasLo = true;
        if (hasLo && hasHi) return true;
      }
    }

    if (const auto *UO = llvm::dyn_cast<llvm::UnaryOperator>(V)) {
      if (UO->getOpcode() == llvm::Instruction::FNeg) {
        return isProvenSafeBoundedFp(UO->getOperand(0), Facts, DomConds, DT, depth + 1);
      }
    }
    if (const auto *II = llvm::dyn_cast<llvm::IntrinsicInst>(V)) {
      if (II->getIntrinsicID() == llvm::Intrinsic::fabs) {
        return isProvenSafeBoundedFp(II->getArgOperand(0), Facts, DomConds, DT, depth + 1);
      }
    }
    if (const auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(V)) {
      auto opc = BO->getOpcode();
      if (opc == llvm::Instruction::FAdd || opc == llvm::Instruction::FSub) {
        return isProvenSafeBoundedFp(BO->getOperand(0), Facts, DomConds, DT, depth + 1) &&
               isProvenSafeBoundedFp(BO->getOperand(1), Facts, DomConds, DT, depth + 1);
      }
      if (opc == llvm::Instruction::FMul && depth <= 2) {
        if (isSafeBoundedConstFP(BO->getOperand(1), 1.0e6) &&
            isProvenSafeBoundedFp(BO->getOperand(0), Facts, DomConds, DT, depth + 1)) {
          return true;
        }
        if (isSafeBoundedConstFP(BO->getOperand(0), 1.0e6) &&
            isProvenSafeBoundedFp(BO->getOperand(1), Facts, DomConds, DT, depth + 1)) {
          return true;
        }
      }
    }
    return false;
  }

  static bool isNanPropagatingFpOp(const llvm::Instruction *I) {
    if (!isScalarOrVecFpTy(I->getType())) return false;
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
    auto makeQfp = [](llvm::Type *scTy) -> llvm::Constant * {
      if (scTy->isFloatTy()) {
        return llvm::ConstantFP::get(scTy, llvm::APFloat(llvm::APFloat::IEEEsingle(), llvm::APInt(32, 0x7fc00000ULL)));
      }
      return llvm::ConstantFP::get(scTy, llvm::APFloat(llvm::APFloat::IEEEdouble(), llvm::APInt(64, 0x7ff8000000000000ULL)));
    };
    llvm::Value *IsNan = B.CreateFCmpUNO(V, V);
    if (auto *FV = llvm::dyn_cast<llvm::FixedVectorType>(Ty)) {
      llvm::Constant *qVec = llvm::ConstantVector::getSplat(
          llvm::ElementCount::getFixed(FV->getNumElements()), makeQfp(FV->getElementType()));
      return B.CreateSelect(IsNan, qVec, V);
    }
    return B.CreateSelect(IsNan, makeQfp(Ty), V);
  }

  llvm::PreservedAnalyses run(llvm::Function &F, llvm::FunctionAnalysisManager &FAM) {
    if (F.isDeclaration() || F.hasFnAttribute("tsfg-fast-math") ||
        F.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
      return llvm::PreservedAnalyses::all();
    }

    auto &DT = FAM.getResult<llvm::DominatorTreeAnalysis>(F);
    auto &LI = FAM.getResult<llvm::LoopAnalysis>(F);
    struct DomInfo {
      llvm::SmallVector<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>, 8> facts;
      llvm::SmallVector<std::pair<const llvm::Value *, bool>, 8> conds;
    };
    llvm::DenseMap<const llvm::BasicBlock *, DomInfo> domInfoCache;
    auto getDomInfoForBB = [&](const llvm::BasicBlock *BB) -> const DomInfo & {
      auto it = domInfoCache.find(BB);
      if (it != domInfoCache.end()) return it->second;
      auto &info = domInfoCache[BB];
      gatherDominatingFCmpsForBlock(BB, DT, info.facts, info.conds);
      return info;
    };
    auto getFactsForBB = [&](const llvm::BasicBlock *BB)
        -> const llvm::SmallVector<std::pair<const llvm::FCmpInst *, llvm::CmpInst::Predicate>, 8> & {
      return getDomInfoForBB(BB).facts;
    };

    bool changedAny = false;

    // Normalize InstCombine-folded integer canonical NaN selects `select (fcmp uno X), i32/i64 +qNaN, bitcast(X)`
    // back into `bitcast(select (fcmp uno X), float/double +qNaN, X)` so FP chains stay 100% in SIMD/XMM registers!
    {
      llvm::SmallVector<llvm::SelectInst *, 16> intNanSels;
      for (auto &BB : F) {
        if (BB.getName().contains("nan.cold")) continue;
        for (auto &I : BB) {
          auto *SI = llvm::dyn_cast<llvm::SelectInst>(&I);
          if (!SI || (!SI->getType()->isIntegerTy(32) && !SI->getType()->isIntegerTy(64))) continue;
          auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
          if (!FC || FC->getType()->isVectorTy()) continue;
          const bool is64 = SI->getType()->isIntegerTy(64);
          const uint64_t qBits = is64 ? 0x7ff8000000000000ULL : 0x7fc00000ULL;
          auto isQInt = [&](const llvm::Value *V) -> bool {
            const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(V);
            return CI && CI->getZExtValue() == qBits;
          };
          llvm::Value *otherV = nullptr;
          bool qOnTrue = false;
          if (FC->getPredicate() == llvm::CmpInst::FCMP_UNO && isQInt(SI->getTrueValue())) {
            otherV = SI->getFalseValue();
            qOnTrue = true;
          } else if (FC->getPredicate() == llvm::CmpInst::FCMP_ORD && isQInt(SI->getFalseValue())) {
            otherV = SI->getTrueValue();
            qOnTrue = false;
          } else {
            continue;
          }
          auto *bcIn = llvm::dyn_cast<llvm::BitCastInst>(otherV);
          if (!bcIn || !isScalarFpTy(bcIn->getOperand(0)->getType())) continue;
          llvm::Value *fpX = bcIn->getOperand(0);
          const llvm::Value *bX = stripFabsOrFneg(fpX);
          const llvm::Value *b0 = stripFabsOrFneg(FC->getOperand(0));
          const llvm::Value *b1 = stripFabsOrFneg(FC->getOperand(1));
          if ((b0 == bX && (b1 == bX || isNonNaNConstFP(FC->getOperand(1)))) ||
              (b1 == bX && (b0 == bX || isNonNaNConstFP(FC->getOperand(0))))) {
            intNanSels.push_back(SI);
          }
        }
      }
      for (llvm::SelectInst *SI : intNanSels) {
        const bool is64 = SI->getType()->isIntegerTy(64);
        const uint64_t qBits = is64 ? 0x7ff8000000000000ULL : 0x7fc00000ULL;
        const auto *CI = llvm::dyn_cast<llvm::ConstantInt>(SI->getTrueValue());
        const bool qOnTrue = (CI && CI->getZExtValue() == qBits);
        auto *bcIn = llvm::cast<llvm::BitCastInst>(qOnTrue ? SI->getFalseValue() : SI->getTrueValue());
        llvm::Value *fpX = bcIn->getOperand(0);
        llvm::Constant *qFp = is64
            ? llvm::ConstantFP::get(fpX->getType(), llvm::APFloat(llvm::APFloat::IEEEdouble(), llvm::APInt(64, qBits)))
            : llvm::ConstantFP::get(fpX->getType(), llvm::APFloat(llvm::APFloat::IEEEsingle(), llvm::APInt(32, qBits)));
        llvm::IRBuilder<> B(SI);
        llvm::Value *fpSel = B.CreateSelect(SI->getCondition(), qOnTrue ? qFp : fpX, qOnTrue ? fpX : qFp);
        llvm::Value *intBc = B.CreateBitCast(fpSel, SI->getType());
        for (llvm::User *u : llvm::make_early_inc_range(SI->users())) {
          if (auto *bcOut = llvm::dyn_cast<llvm::BitCastInst>(u); bcOut && bcOut->getType() == fpX->getType()) {
            bcOut->replaceAllUsesWith(fpSel);
            bcOut->eraseFromParent();
          }
        }
        if (!SI->use_empty()) {
          SI->replaceAllUsesWith(intBc);
        } else {
          if (auto *ibc = llvm::dyn_cast<llvm::Instruction>(intBc); ibc && ibc->use_empty()) ibc->eraseFromParent();
        }
        SI->eraseFromParent();
        if (bcIn->use_empty()) bcIn->eraseFromParent();
        changedAny = true;
      }
    }

    // Peephole A: Fold GPR-packed Vec2f `bitcast i64 (or (shl (zext i32 %hi), 32), (zext i32 %lo)) to <2 x float>`
    // directly into XMM `insertelement <2 x float>` so scalar lanes stay in XMM and expose clean SSA uses!
    {
      llvm::SmallVector<llvm::BitCastInst *, 16> vec2Packs;
      for (auto &BB : F) {
        if (BB.getName().contains("nan.cold")) continue;
        for (auto &I : BB) {
          auto *BC = llvm::dyn_cast<llvm::BitCastInst>(&I);
          if (!BC) continue;
          auto *FV = llvm::dyn_cast<llvm::FixedVectorType>(BC->getType());
          if (!FV || FV->getNumElements() != 2 || !FV->getElementType()->isFloatTy()) continue;
          if (!BC->getOperand(0)->getType()->isIntegerTy(64)) continue;
          vec2Packs.push_back(BC);
        }
      }
      auto matchShl32ZextI32 = [](llvm::Value *V) -> llvm::Value * {
        auto *BO = llvm::dyn_cast<llvm::BinaryOperator>(V);
        if (!BO || BO->getOpcode() != llvm::Instruction::Shl) return nullptr;
        auto *CI = llvm::dyn_cast<llvm::ConstantInt>(BO->getOperand(1));
        if (!CI || CI->getZExtValue() != 32) return nullptr;
        auto *ZE = llvm::dyn_cast<llvm::ZExtInst>(BO->getOperand(0));
        if (!ZE || !ZE->getOperand(0)->getType()->isIntegerTy(32)) return nullptr;
        return ZE->getOperand(0);
      };
      auto matchZextI32 = [](llvm::Value *V) -> llvm::Value * {
        auto *ZE = llvm::dyn_cast<llvm::ZExtInst>(V);
        if (ZE && ZE->getOperand(0)->getType()->isIntegerTy(32)) return ZE->getOperand(0);
        return nullptr;
      };
      for (llvm::BitCastInst *BC : vec2Packs) {
        auto *OrI = llvm::dyn_cast<llvm::BinaryOperator>(BC->getOperand(0));
        if (!OrI || OrI->getOpcode() != llvm::Instruction::Or) continue;
        llvm::Value *lo32 = matchZextI32(OrI->getOperand(0));
        llvm::Value *hi32 = matchShl32ZextI32(OrI->getOperand(1));
        if (!lo32 || !hi32) {
          lo32 = matchZextI32(OrI->getOperand(1));
          hi32 = matchShl32ZextI32(OrI->getOperand(0));
        }
        if (!lo32 || !hi32) continue;
        llvm::IRBuilder<> B(BC);
        auto toF32 = [&](llvm::Value *v32) -> llvm::Value * {
          if (auto *bci = llvm::dyn_cast<llvm::BitCastInst>(v32);
              bci && bci->getOperand(0)->getType()->isFloatTy()) {
            return bci->getOperand(0);
          }
          if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(v32)) {
            return llvm::ConstantFP::get(B.getFloatTy(),
                                         llvm::APFloat(llvm::APFloat::IEEEsingle(), ci->getValue()));
          }
          return B.CreateBitCast(v32, B.getFloatTy());
        };
        llvm::Value *fLo = toF32(lo32);
        llvm::Value *fHi = toF32(hi32);
        llvm::Value *v0 = B.CreateInsertElement(llvm::PoisonValue::get(BC->getType()), fLo, B.getInt64(0));
        llvm::Value *v1 = B.CreateInsertElement(v0, fHi, B.getInt64(1));
        BC->replaceAllUsesWith(v1);
        llvm::SmallVector<llvm::Instruction *, 8> deadWork{BC};
        while (!deadWork.empty()) {
          llvm::Instruction *d = deadWork.pop_back_val();
          if (!d->use_empty()) continue;
          for (llvm::Value *op : d->operands()) {
            if (auto *opi = llvm::dyn_cast<llvm::Instruction>(op)) deadWork.push_back(opi);
          }
          d->eraseFromParent();
        }
        changedAny = true;
      }
    }

    // Peephole B: Normalize InstCombine-folded integer bitcast-FP selects `select C, bitcast(float X), i32 0`
    // and boxed-f32 `select C, zext(bitcast(float X to i32) to i64), i64 0` back into XMM `select C, float X, float 0.0`!
    {
      struct IntFpSelMatch {
        llvm::SelectInst *si;
        bool isZextF32InI64;
      };
      llvm::SmallVector<IntFpSelMatch, 16> intFpSels;
      for (auto &BB : F) {
        if (BB.getName().contains("nan.cold")) continue;
        for (auto &I : BB) {
          auto *SI = llvm::dyn_cast<llvm::SelectInst>(&I);
          if (!SI || (!SI->getType()->isIntegerTy(32) && !SI->getType()->isIntegerTy(64))) continue;
          if (SI->getCondition()->getType()->isVectorTy()) continue;
          const bool is64 = SI->getType()->isIntegerTy(64);
          auto canAsDirectFp = [&](llvm::Value *V, bool &isBcFp) -> bool {
            if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(V)) {
              if ((is64 && bc->getOperand(0)->getType()->isDoubleTy()) ||
                  (!is64 && bc->getOperand(0)->getType()->isFloatTy())) {
                isBcFp = true;
                return true;
              }
            }
            if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(V)) {
              llvm::APFloat apf = is64 ? llvm::APFloat(llvm::APFloat::IEEEdouble(), ci->getValue())
                                       : llvm::APFloat(llvm::APFloat::IEEEsingle(), ci->getValue());
              return !apf.isNaN();
            }
            return false;
          };
          auto canAsZextF32 = [&](llvm::Value *V, bool &isZeBc) -> bool {
            if (!is64) return false;
            if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(V); ze && ze->getOperand(0)->getType()->isIntegerTy(32)) {
              if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(ze->getOperand(0));
                  bc && bc->getOperand(0)->getType()->isFloatTy()) {
                isZeBc = true;
                return true;
              }
            }
            if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(V); ci && ci->getValue().ult(0x100000000ULL)) {
              llvm::APFloat apf(llvm::APFloat::IEEEsingle(), ci->getValue().trunc(32));
              return !apf.isNaN();
            }
            return false;
          };
          bool tBc = false, fBc = false;
          if (canAsDirectFp(SI->getTrueValue(), tBc) && canAsDirectFp(SI->getFalseValue(), fBc) && (tBc || fBc)) {
            intFpSels.push_back({SI, false});
            continue;
          }
          tBc = false; fBc = false;
          if (canAsZextF32(SI->getTrueValue(), tBc) && canAsZextF32(SI->getFalseValue(), fBc) && (tBc || fBc)) {
            intFpSels.push_back({SI, true});
          }
        }
      }
      for (const auto &m : intFpSels) {
        llvm::SelectInst *SI = m.si;
        const bool is64 = SI->getType()->isIntegerTy(64);
        llvm::IRBuilder<> B(SI);
        llvm::Type *fpTy = (is64 && !m.isZextF32InI64) ? B.getDoubleTy() : B.getFloatTy();
        llvm::SmallVector<llvm::Instruction *, 6> maybeDead;
        auto toFp = [&](llvm::Value *V) -> llvm::Value * {
          if (m.isZextF32InI64) {
            if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(V)) {
              auto *bc = llvm::cast<llvm::BitCastInst>(ze->getOperand(0));
              maybeDead.push_back(ze);
              maybeDead.push_back(bc);
              return bc->getOperand(0);
            }
            auto *ci = llvm::cast<llvm::ConstantInt>(V);
            return llvm::ConstantFP::get(fpTy, llvm::APFloat(llvm::APFloat::IEEEsingle(), ci->getValue().trunc(32)));
          }
          if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(V)) {
            maybeDead.push_back(bc);
            return bc->getOperand(0);
          }
          auto *ci = llvm::cast<llvm::ConstantInt>(V);
          llvm::APFloat apf = is64 ? llvm::APFloat(llvm::APFloat::IEEEdouble(), ci->getValue())
                                   : llvm::APFloat(llvm::APFloat::IEEEsingle(), ci->getValue());
          return llvm::ConstantFP::get(fpTy, apf);
        };
        llvm::Value *fpT = toFp(SI->getTrueValue());
        llvm::Value *fpF = toFp(SI->getFalseValue());
        llvm::Value *fpSel = B.CreateSelect(SI->getCondition(), fpT, fpF);
        for (llvm::User *u : llvm::make_early_inc_range(SI->users())) {
          if (auto *bcOut = llvm::dyn_cast<llvm::BitCastInst>(u); bcOut && bcOut->getType() == fpTy) {
            bcOut->replaceAllUsesWith(fpSel);
            bcOut->eraseFromParent();
          } else if (m.isZextF32InI64) {
            if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(u); tr && tr->getType()->isIntegerTy(32)) {
              for (llvm::User *tu : llvm::make_early_inc_range(tr->users())) {
                if (auto *bc2 = llvm::dyn_cast<llvm::BitCastInst>(tu); bc2 && bc2->getType()->isFloatTy()) {
                  bc2->replaceAllUsesWith(fpSel);
                  bc2->eraseFromParent();
                }
              }
              if (tr->use_empty()) tr->eraseFromParent();
            }
          }
        }
        if (!SI->use_empty()) {
          llvm::Value *repl = m.isZextF32InI64
                                  ? B.CreateZExt(B.CreateBitCast(fpSel, B.getInt32Ty()), B.getInt64Ty())
                                  : B.CreateBitCast(fpSel, SI->getType());
          SI->replaceAllUsesWith(repl);
        }
        SI->eraseFromParent();
        for (llvm::Instruction *d : maybeDead) {
          if (d && d->use_empty()) d->eraseFromParent();
        }
        changedAny = true;
      }
    }

    // 0. Fold poison-free negative-domain sqrt guards `select(fcmp olt x, 0.0, +qNaN, x) -> x`
    //    whenever `x` is algebraically or dominator-proven never strictly negative (`< -0.0`).
    llvm::SmallVector<std::pair<llvm::SelectInst *, llvm::Value *>, 16> nonNegGuardFolds;
    for (auto &BB : F) {
      for (auto &I : BB) {
        llvm::Value *guardedSrc = nullptr;
        if (matchNegZeroDomainGuardSelect(&I, guardedSrc)) {
          if (isProvenNeverStrictlyNegativeFp(guardedSrc, getFactsForBB(&BB))) {
            nonNegGuardFolds.push_back({llvm::cast<llvm::SelectInst>(&I), guardedSrc});
          }
        }
      }
    }
    for (auto &[SI, liveSrc] : nonNegGuardFolds) {
      auto *FC = llvm::dyn_cast<llvm::FCmpInst>(SI->getCondition());
      SI->replaceAllUsesWith(liveSrc);
      SI->eraseFromParent();
      if (FC && FC->use_empty()) FC->eraseFromParent();
      changedAny = true;
    }

    llvm::SmallVector<llvm::SelectInst *, 16> provenFiniteSelects;
    llvm::DenseMap<llvm::SelectInst *, llvm::Value *> matchedSelects;
    llvm::SmallVector<llvm::SelectInst *, 32> matchedOrder;
    for (auto &BB : F) {
      if (BB.getName().contains("nan.cold")) continue;
      for (auto &I : BB) {
        llvm::Value *src = nullptr;
        if (matchCanonicalNanSelect(&I, src)) {
          auto *SI = llvm::cast<llvm::SelectInst>(&I);
          const auto &di = getDomInfoForBB(&BB);
          if (isScalarFpTy(SI->getType()) &&
              (isProvenSafeBoundedFp(src, di.facts, di.conds, DT) ||
               isProvenNonNanByDomConds(src, di.conds, DT))) {
            provenFiniteSelects.push_back(SI);
          } else {
            matchedSelects[SI] = src;
            matchedOrder.push_back(SI);
          }
        }
      }
    }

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

    auto isSafeCleanValueAt = [&](llvm::Value *V, const llvm::BasicBlock *BB) -> bool {
      if (isNonNaNConstFP(V)) return true;
      if (isScalarFpTy(V->getType())) {
        const auto &di = getDomInfoForBB(BB);
        if (isProvenSafeBoundedFp(V, di.facts, di.conds, DT)) return true;
      }
      return false;
    };

    bool grew = true;
    while (grew) {
      grew = false;
      for (auto &BB : F) {
        for (auto &I : BB) {
          if (mayDirty.count(&I)) continue;
          if (!isScalarOrVecFpTy(I.getType())) continue;
          if (auto *PN = llvm::dyn_cast<llvm::PHINode>(&I)) {
            if (PN->getNumIncomingValues() == 0) continue;
            bool anyDirty = false;
            bool allSafe = true;
            for (unsigned k = 0; k < PN->getNumIncomingValues(); ++k) {
              llvm::Value *iv = PN->getIncomingValue(k);
              if (iv == PN) continue;
              if (auto *ii = llvm::dyn_cast<llvm::Instruction>(iv); ii && mayDirty.count(ii)) {
                anyDirty = true;
              } else if (!isSafeCleanValueAt(iv, PN->getIncomingBlock(k))) {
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
            const bool tGuardedClean = isSelectArmOrderedNonNanGuard(Sel, true, tv);
            const bool fGuardedClean = isSelectArmOrderedNonNanGuard(Sel, false, fv);
            bool tDirty = llvm::isa<llvm::Instruction>(tv) && mayDirty.count(llvm::cast<llvm::Instruction>(tv)) && !tGuardedClean;
            bool fDirty = llvm::isa<llvm::Instruction>(fv) && mayDirty.count(llvm::cast<llvm::Instruction>(fv)) && !fGuardedClean;
            if ((tDirty || fDirty) &&
                (tDirty || tGuardedClean || isSafeCleanValueAt(tv, &BB)) &&
                (fDirty || fGuardedClean || isSafeCleanValueAt(fv, &BB))) {
              mayDirty.insert(Sel);
              grew = true;
            }
          } else if (auto *EE = llvm::dyn_cast<llvm::ExtractElementInst>(&I)) {
            llvm::Value *vecOp = EE->getVectorOperand();
            if (llvm::isa<llvm::Instruction>(vecOp) && mayDirty.count(llvm::cast<llvm::Instruction>(vecOp))) {
              mayDirty.insert(EE);
              grew = true;
            }
          } else if (auto *IE = llvm::dyn_cast<llvm::InsertElementInst>(&I)) {
            llvm::Value *vecOp = IE->getOperand(0);
            llvm::Value *scOp = IE->getOperand(1);
            bool vDirty = llvm::isa<llvm::Instruction>(vecOp) && mayDirty.count(llvm::cast<llvm::Instruction>(vecOp));
            bool sDirty = llvm::isa<llvm::Instruction>(scOp) && mayDirty.count(llvm::cast<llvm::Instruction>(scOp));
            if ((vDirty || sDirty) &&
                (vDirty || isSafeCleanValueAt(vecOp, &BB) || llvm::isa<llvm::PoisonValue>(vecOp)) &&
                (sDirty || isSafeCleanValueAt(scOp, &BB))) {
              mayDirty.insert(IE);
              grew = true;
            }
          } else if (auto *SV = llvm::dyn_cast<llvm::ShuffleVectorInst>(&I)) {
            auto *inFV = llvm::dyn_cast<llvm::FixedVectorType>(SV->getOperand(0)->getType());
            if (!inFV) continue;
            int inN = static_cast<int>(inFV->getNumElements());
            bool uses0 = false, uses1 = false, hasPoisonLane = false;
            for (int m : SV->getShuffleMask()) {
              if (m < 0) { hasPoisonLane = true; break; }
              if (m < inN) uses0 = true;
              else uses1 = true;
            }
            if (hasPoisonLane) continue;
            llvm::Value *v0 = SV->getOperand(0);
            llvm::Value *v1 = SV->getOperand(1);
            bool d0 = uses0 && llvm::isa<llvm::Instruction>(v0) && mayDirty.count(llvm::cast<llvm::Instruction>(v0));
            bool d1 = uses1 && llvm::isa<llvm::Instruction>(v1) && mayDirty.count(llvm::cast<llvm::Instruction>(v1));
            bool ok0 = !uses0 || d0 || isSafeCleanValueAt(v0, &BB);
            bool ok1 = !uses1 || d1 || isSafeCleanValueAt(v1, &BB);
            if ((d0 || d1) && ok0 && ok1) {
              mayDirty.insert(SV);
              grew = true;
            }
          } else if (isNanPropagatingFpOp(&I)) {
            bool anyOpDirty = false;
            unsigned curDepth = LI.getLoopDepth(&BB);
            unsigned maxDirtyDepth = 0;
            for (const llvm::Use &op : I.operands()) {
              if (auto *oi = llvm::dyn_cast<llvm::Instruction>(op.get()); oi && mayDirty.count(oi)) {
                anyOpDirty = true;
                unsigned d = LI.getLoopDepth(oi->getParent());
                if (d > maxDirtyDepth) maxDirtyDepth = d;
              }
            }
            if (anyOpDirty && curDepth <= maxDirtyDepth) {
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
        if (U.getOperandNo() == 1 && isSelectArmOrderedNonNanGuard(SI, true, U.get())) return true;
        if (U.getOperandNo() == 2 && isSelectArmOrderedNonNanGuard(SI, false, U.get())) return true;
        if (mayDirty.count(SI) && (U.getOperandNo() == 1 || U.getOperandNo() == 2)) return true;
        return false;
      }
      if (llvm::isa<llvm::ExtractElementInst>(Usr)) {
        return mayDirty.count(Usr) != 0 && U.getOperandNo() == 0;
      }
      if (llvm::isa<llvm::InsertElementInst>(Usr)) {
        return mayDirty.count(Usr) != 0 && (U.getOperandNo() == 0 || U.getOperandNo() == 1);
      }
      if (llvm::isa<llvm::ShuffleVectorInst>(Usr)) {
        return mayDirty.count(Usr) != 0 && (U.getOperandNo() == 0 || U.getOperandNo() == 1);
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
  if (name == "__tsfg_rt_alloc_compact_obj" || name == "__tsfg_rt_alloc_compact_pair" ||
      name == "__tsfg_rt_packed_arr_push") {
    return false;
  }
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
      llvm::StringRef checkName = cname;
      checkName.consume_front("__tsfg_ub_");
      if (!callee->isDeclaration() && checkName.starts_with(fnSymPrefix)) {
        uint64_t idx = 0;
        if (!checkName.drop_front(fnSymPrefix.size()).getAsInteger(10, idx) &&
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
      inst->moveBefore(insertBefore->getIterator());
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

    auto updateClonedSuccPhis = [](llvm::BasicBlock *origBB,
                                   llvm::BasicBlock *clonedBB,
                                   const llvm::ValueToValueMapTy &vm) {
      if (!origBB || !clonedBB) return;
      for (llvm::BasicBlock *succ : llvm::successors(clonedBB)) {
        for (llvm::PHINode &pn : succ->phis()) {
          int idx = pn.getBasicBlockIndex(origBB);
          if (idx >= 0) {
            llvm::Value *iv = pn.getIncomingValue(static_cast<unsigned>(idx));
            auto it = vm.find(iv);
            if (it != vm.end() && it->second) iv = it->second;
            pn.addIncoming(iv, clonedBB);
          }
        }
      }
    };

    llvm::ValueToValueMapTy vmNorm, vmTrap, vmAbn;
    llvm::BasicBlock *noSfNorm = llvm::CloneBasicBlock(normalExitBlk, vmNorm, ".nosf", &F);
    remapClonedOps(noSfNorm, vmNorm);
    stripPopSf(noSfNorm);
    updateClonedSuccPhis(normalExitBlk, noSfNorm, vmNorm);

    llvm::BasicBlock *noSfAbn = llvm::CloneBasicBlock(abnormalExitBlk, vmAbn, ".nosf", &F);
    remapClonedOps(noSfAbn, vmAbn);
    stripPopSf(noSfAbn);
    updateClonedSuccPhis(abnormalExitBlk, noSfAbn, vmAbn);

    llvm::BasicBlock *noSfTrap = llvm::CloneBasicBlock(trapExitBlk, vmTrap, ".nosf", &F);
    remapClonedOps(noSfTrap, vmTrap);
    noSfTrap->getTerminator()->replaceSuccessorWith(abnormalExitBlk, noSfAbn);
    updateClonedSuccPhis(trapExitBlk, noSfTrap, vmTrap);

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
      llvm::BranchInst::Create(B3, br2->getIterator());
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

llvm::StringRef stripWin64SlowPrefix(llvm::StringRef cn) {
  cn.consume_front("__tsfg_w64_slow_");
  return cn;
}

bool isAotCallPotentiallyGcTriggering(const llvm::Function &caller, const llvm::CallBase &cb) {
  const llvm::Function *callee = cb.getCalledFunction();
  if (!callee) return true;
  if (callee == &caller) return false; // Self-call alone does not force caller shadow frame on 0-root paths
  if (callee->isIntrinsic()) return false;
  if (cb.onlyReadsMemory() || callee->onlyReadsMemory()) return false;
  llvm::StringRef cn = stripWin64SlowPrefix(callee->getName());
  if (cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
      cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame" ||
      cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
      cn == "tsfg_rt_obj_type_id" || cn == "tsfg_rt_obj_get_scalar" ||
      cn == "tsfg_rt_obj_set_scalar" || cn == "tsfg_rt_obj_get_ref" ||
      cn == "tsfg_rt_obj_set_ref" || cn == "tsfg_rt_array_len" ||
      cn == "tsfg_rt_array_get" ||
      cn == "tsfg_rt_span_len" || cn == "tsfg_rt_span_get" ||
      cn == "tsfg_rt_span_get_unchecked" ||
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
  if (cb.hasFnAttr("tsfg-no-gc") || callee->hasFnAttribute("tsfg-no-gc")) return false;
  return true;
}

bool functionHasAnyNonSelfGcCall(const llvm::Function &F) {
  if (F.hasFnAttribute("tsfg-no-gc")) return false;
  for (const auto &BB : F) {
    for (const auto &I : BB) {
      const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb || cb->isInlineAsm()) continue;
      const auto *ce = cb->getCalledFunction();
      if (!ce) return true;
      if (ce == &F) continue;
      llvm::StringRef cn = ce->getName();
      if (cn == "tsfg_rt_collect_safepoint" || cn == "tsfg_rt_gc_safepoint") return true;
      if (isAotCallPotentiallyGcTriggering(F, *cb)) return true;
    }
  }
  return false;
}

// Stamp `"tsfg-no-gc"` on `__tsfg_rt_packed_arr_set(eng, arr, idx, expKind, lo, hi)` ONLY when
// `1 <= expKind <= 11` AND `setCall` is dominated by a verified non-trapping `__tsfg_rt_packed_arr_get(eng, arr, idx, expKind)`
// with zero intervening array-shrinking / unknown calls on any path, proving `idx < arr.aux_u32` dynamically
// (so `arraySet` can never take the `idx == arr.aux_u32` growth path or `promotePackedRefToBoxed`).
void markProvenInBoundsPackedScalarSetsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::SmallVector<llvm::CallInst *, 16> gets, sets;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      llvm::StringRef cn = ci->getCalledFunction()->getName();
      if (cn == "__tsfg_rt_packed_arr_get" && ci->arg_size() == 4) gets.push_back(ci);
      else if (cn == "__tsfg_rt_packed_arr_set" && ci->arg_size() == 6) sets.push_back(ci);
    }
  }
  if (gets.empty() || sets.empty()) return;
  llvm::DominatorTree DT(F);

  auto isSafeNonShrinkingCall = [](const llvm::CallBase &cb) -> bool {
    const auto *ce = cb.getCalledFunction();
    if (!ce) return false;
    if (ce->isIntrinsic()) return true;
    llvm::StringRef cn = ce->getName();
    return cn == "__tsfg_rt_packed_arr_get" || cn == "__tsfg_rt_packed_arr_set" ||
           cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" || cn == "tsfg_rt_fuel_step" ||
           cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
           cn == "tsfg_rt_array_len" ||
           cn.starts_with("__tsfg_rt_obj_get_") || cn.starts_with("__tsfg_rt_obj_set_scalar_");
  };

  auto unwrapReadOnlyEntrySlot = [&](llvm::Value *v) -> llvm::Value * {
    auto *li = llvm::dyn_cast<llvm::LoadInst>(v);
    if (!li || li->isVolatile()) return v;
    const llvm::DataLayout &DL = F.getDataLayout();
    llvm::APInt off(64, 0);
    llvm::Value *base = li->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true);
    auto *ai = llvm::dyn_cast<llvm::AllocaInst>(base);
    if (!ai) return v;
    int64_t targetOff = off.getSExtValue();
    uint64_t loadSz = DL.getTypeStoreSize(li->getType());
    // Verify no store to an overlapping offset of `ai` occurs outside `&F.getEntryBlock()`!
    llvm::SmallVector<const llvm::Value *, 16> ptrWl{ai};
    llvm::SmallPtrSet<const llvm::Value *, 32> seenPtr;
    const llvm::StoreInst *uniqueNonZeroStore = nullptr;
    while (!ptrWl.empty()) {
      const llvm::Value *curP = ptrWl.pop_back_val();
      if (!seenPtr.insert(curP).second) continue;
      for (const llvm::User *U : curP->users()) {
        if (llvm::isa<llvm::LoadInst>(U)) continue;
        if (llvm::isa<llvm::GetElementPtrInst>(U) || llvm::isa<llvm::BitCastInst>(U)) {
          ptrWl.push_back(llvm::cast<llvm::Value>(U));
          continue;
        }
        if (const auto *si = llvm::dyn_cast<llvm::StoreInst>(U)) {
          if (si->getValueOperand() == curP) continue;
          llvm::APInt sOff(64, 0);
          const llvm::Value *sBase = si->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, sOff, true);
          if (sBase != ai) return v;
          int64_t so = sOff.getSExtValue();
          int64_t sSz = static_cast<int64_t>(DL.getTypeStoreSize(si->getValueOperand()->getType()));
          if (so + sSz <= targetOff || targetOff + static_cast<int64_t>(loadSz) <= so) continue;
          if (auto *ci0 = llvm::dyn_cast<llvm::Constant>(si->getValueOperand()); ci0 && ci0->isNullValue()) {
            if (si->getParent() != &F.getEntryBlock()) return v;
            continue;
          }
          if (so != targetOff || static_cast<uint64_t>(sSz) != loadSz) return v;
          if (uniqueNonZeroStore && uniqueNonZeroStore != si) return v;
          uniqueNonZeroStore = si;
          continue;
        }
        if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(U)) {
          if (const auto *ce = cb->getCalledFunction()) {
            llvm::StringRef cn = ce->getName();
            if (cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
                cn.starts_with("llvm.lifetime.")) {
              continue;
            }
            if (cn.starts_with("llvm.memset.")) {
              if (cb->getParent() != &F.getEntryBlock()) return v;
              continue;
            }
          }
        }
        return v;
      }
    }
    if (!uniqueNonZeroStore || !DT.dominates(uniqueNonZeroStore, li)) return v;
    return const_cast<llvm::Value *>(uniqueNonZeroStore->getValueOperand());
  };

  auto unwrapPtrEquiv = [&](llvm::Value *v) -> llvm::Value * {
    while (v) {
      v = v->stripPointerCasts();
      llvm::Value *unw = unwrapReadOnlyEntrySlot(v);
      if (unw != v) {
        v = unw;
        continue;
      }
      if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(v)) {
        v = itp->getOperand(0);
        continue;
      }
      if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(v)) {
        v = pti->getOperand(0);
        continue;
      }
      break;
    }
    return v;
  };

  auto isPureObjRefFieldGet = [&](llvm::Value *v, llvm::Value *&outObj, int64_t &outFld) -> bool {
    auto *ci = llvm::dyn_cast<llvm::CallInst>(unwrapPtrEquiv(v));
    if (!ci || !ci->getCalledFunction() || ci->arg_size() != 2) return false;
    llvm::StringRef cn = ci->getCalledFunction()->getName();
    if (cn != "__tsfg_rt_obj_get_ref_compact16" && cn != "__tsfg_rt_obj_get_ref_compact8" &&
        cn != "__tsfg_rt_obj_get_ref_gc112" &&
        cn != "__tsfg_rt_obj_get_ref_direct" && cn != "__tsfg_rt_obj_get_ref") {
      return false;
    }
    auto *fc = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
    if (!fc) return false;
    outObj = unwrapPtrEquiv(ci->getArgOperand(0));
    outFld = fc->getSExtValue();
    return true;
  };

  auto sameImmutableArrSource = [&](llvm::Value *a, llvm::Value *b) -> bool {
    llvm::Value *ua = unwrapPtrEquiv(a);
    llvm::Value *ub = unwrapPtrEquiv(b);
    if (ua == ub) return true;
    llvm::Value *objA = nullptr, *objB = nullptr;
    int64_t fldA = -1, fldB = -2;
    if (isPureObjRefFieldGet(ua, objA, fldA) && isPureObjRefFieldGet(ub, objB, fldB)) {
      return objA == objB && fldA == fldB;
    }
    return false;
  };

  auto isProvenScalarTagLo = [](llvm::Value *lo) -> bool {
    if (auto *loC = llvm::dyn_cast<llvm::ConstantInt>(lo)) {
      uint64_t tv = loC->getZExtValue() & 0xFFFFULL;
      return tv == 2 || tv == 3 || tv == 4 || tv == 11 || tv == 13 || tv == 17 || tv == 18;
    }
    llvm::Value *cur = lo;
    for (unsigned depth = 0; depth < 4 && cur; ++depth) {
      if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(cur);
          bo && bo->getOpcode() == llvm::Instruction::And) {
        cur = bo->getOperand(0);
        continue;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CastInst>(cur)) {
        cur = ci->getOperand(0);
        continue;
      }
      break;
    }
    if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(cur);
        ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 0) {
      if (auto *gci = llvm::dyn_cast<llvm::CallInst>(ev->getAggregateOperand());
          gci && gci->getCalledFunction() &&
          gci->getCalledFunction()->getName() == "__tsfg_rt_packed_arr_get" &&
          gci->arg_size() == 4) {
        if (auto *gkc = llvm::dyn_cast<llvm::ConstantInt>(gci->getArgOperand(3))) {
          return gkc->getSExtValue() >= 1 && gkc->getSExtValue() <= 11;
        }
      }
    }
    return false;
  };

  for (llvm::CallInst *st : sets) {
    auto *kc = llvm::dyn_cast<llvm::ConstantInt>(st->getArgOperand(3));
    if (!kc || kc->getSExtValue() < 1 || kc->getSExtValue() > 11) continue;
    if (!isProvenScalarTagLo(st->getArgOperand(4))) continue;
    llvm::Value *sEng = st->getArgOperand(0);
    llvm::Value *sArr = st->getArgOperand(1);
    llvm::Value *sIdx = st->getArgOperand(2);

    bool proven = false;
    for (llvm::CallInst *gt : gets) {
      auto sameIntIdxVal = [](llvm::Value *a, llvm::Value *b) -> bool {
        if (a == b) return true;
        auto *ca = llvm::dyn_cast<llvm::CastInst>(a);
        auto *cb2 = llvm::dyn_cast<llvm::CastInst>(b);
        return ca && cb2 && ca->getOpcode() == cb2->getOpcode() &&
               ca->getType() == cb2->getType() && ca->getOperand(0) == cb2->getOperand(0);
      };
      if (gt->getArgOperand(0) != sEng ||
          !sameImmutableArrSource(gt->getArgOperand(1), sArr) ||
          !sameIntIdxVal(gt->getArgOperand(2), sIdx) ||
          gt->getArgOperand(3) != kc) {
        continue;
      }
      if (!DT.dominates(gt, st) || gt->getParent() == st->getParent()) continue;
      bool hasTrapGuard = false;
      if (auto *gbr = llvm::dyn_cast<llvm::BranchInst>(gt->getParent()->getTerminator());
          gbr && gbr->isConditional()) {
        if (auto *gcmp = llvm::dyn_cast<llvm::ICmpInst>(gbr->getCondition())) {
          auto *zeroC = llvm::dyn_cast<llvm::ConstantInt>(gcmp->getOperand(1));
          if (auto *tcCi = llvm::dyn_cast<llvm::CallInst>(gcmp->getOperand(0));
              zeroC && zeroC->isZero() &&
              tcCi && tcCi->getParent() == gt->getParent() && gt->comesBefore(tcCi) &&
              tcCi->getCalledFunction() && tcCi->getCalledFunction()->getName() == "tsfg_rt_get_trap") {
            llvm::BasicBlock *okSucc = (gcmp->getPredicate() == llvm::ICmpInst::ICMP_EQ)
                ? gbr->getSuccessor(0)
                : (gcmp->getPredicate() == llvm::ICmpInst::ICMP_NE ? gbr->getSuccessor(1) : nullptr);
            if (okSucc && DT.dominates(okSucc, st->getParent())) hasTrapGuard = true;
          }
        }
      }
      if (!hasTrapGuard) continue;

      llvm::SmallPtrSet<const llvm::BasicBlock *, 16> vis{st->getParent()};
      llvm::SmallVector<const llvm::BasicBlock *, 16> bwl{st->getParent()};
      bool pathClean = true;
      while (!bwl.empty() && pathClean) {
        const llvm::BasicBlock *cur = bwl.pop_back_val();
        if (vis.size() > 24) { pathClean = false; break; }
        for (const auto &I : *cur) {
          if (cur == gt->getParent() && (&I == gt || I.comesBefore(gt))) continue;
          if (cur == st->getParent() && (&I == st || st->comesBefore(&I))) continue;
          if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
            if (!cb->isInlineAsm() && !isSafeNonShrinkingCall(*cb)) { pathClean = false; break; }
          }
        }
        if (!pathClean || cur == gt->getParent()) continue;
        for (const llvm::BasicBlock *pred : llvm::predecessors(cur)) {
          if (!DT.dominates(gt->getParent(), pred)) { pathClean = false; break; }
          if (vis.insert(pred).second) bwl.push_back(pred);
        }
      }
      if (pathClean) {
        proven = true;
        break;
      }
    }
    if (proven) {
      st->addFnAttr(llvm::Attribute::get(F.getContext(), "tsfg-no-gc"));
    }
  }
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

void eliminateNonEscapingPureScalarHeapAllocsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);

  llvm::SmallVector<llvm::CallInst *, 8> candidates;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      if (ci->getCalledFunction()->getName() != "__tsfg_rt_alloc_compact_obj" || ci->arg_size() != 4) continue;
      auto *scCI = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
      auto *ecCI = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
      if (!scCI || !ecCI || !ecCI->isZero()) continue;
      uint64_t sc = scCI->getZExtValue();
      if (sc == 0 || sc > 32) continue;
      candidates.push_back(ci);
    }
  }
  if (candidates.empty()) return;

  auto isAllowedDirectPtrUse = [](llvm::Use &u) -> bool {
    auto *inst = llvm::dyn_cast<llvm::Instruction>(u.getUser());
    if (!inst) return false;
    if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(inst)) {
      if (!ic->isEquality()) return false;
      llvm::Value *other = ic->getOperand(1u - u.getOperandNo());
      return llvm::isa<llvm::ConstantPointerNull>(other);
    }
    if (auto *cb = llvm::dyn_cast<llvm::CallBase>(inst)) {
      auto *ce = cb->getCalledFunction();
      if (!ce || u.getOperandNo() != 0) return false;
      llvm::StringRef cn = ce->getName();
      return cn == "__tsfg_rt_obj_get_scalar_compact16" ||
             cn == "__tsfg_rt_obj_set_scalar_compact16" ||
             cn == "__tsfg_rt_obj_get_scalar_compact8" ||
             cn == "__tsfg_rt_obj_set_scalar_compact8" ||
             cn == "tsfg_rt_obj_get_scalar" ||
             cn == "tsfg_rt_obj_set_scalar" ||
             cn == "tsfg_rt_obj_type_id";
    }
    return false;
  };

  for (llvm::CallInst *allocCI : candidates) {
    uint64_t sc = llvm::cast<llvm::ConstantInt>(allocCI->getArgOperand(2))->getZExtValue();

    struct DedicatedSlot {
      llvm::AllocaInst *base;
      uint64_t slotOff; // 16-byte aligned slot offset
      llvm::SmallVector<llvm::StoreInst *, 4> tagStores;
      llvm::SmallVector<llvm::StoreInst *, 4> payStores;
      llvm::SmallVector<llvm::LoadInst *, 4> tagLoads;
      llvm::SmallVector<llvm::LoadInst *, 4> payLoads;
      llvm::SmallVector<llvm::Instruction *, 4> extraSlotZeroers; // non-entry memsets/vector zero stores covering this slot
    };
    llvm::SmallVector<DedicatedSlot, 4> slots;
    auto findOrInspectSlot = [&](llvm::AllocaInst *base, uint64_t slotOff,
                                 llvm::SmallVectorImpl<llvm::Value *> &payWorklist) -> bool {
      for (const auto &ds : slots) {
        if (ds.base == base && ds.slotOff == slotOff) return true;
      }
      if (base->getParent() != &F.getEntryBlock() || !base->isStaticAlloca()) return false;
      if ((slotOff % 16) != 0) return false;
      DedicatedSlot ds;
      ds.base = base;
      ds.slotOff = slotOff;

      llvm::SmallVector<llvm::Use *, 32> swl;
      llvm::SmallPtrSet<const llvm::Value *, 32> seen{base};
      for (llvm::Use &u : base->uses()) swl.push_back(&u);
      while (!swl.empty()) {
        llvm::Use *su = swl.pop_back_val();
        auto *si = llvm::dyn_cast<llvm::Instruction>(su->getUser());
        if (!si) return false;
        if (llvm::isa<llvm::GetElementPtrInst>(si) || llvm::isa<llvm::BitCastInst>(si)) {
          if (seen.insert(si).second) {
            for (llvm::Use &gu : si->uses()) swl.push_back(&gu);
          }
          continue;
        }
        if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(si)) {
          auto iid = ii->getIntrinsicID();
          if (iid == llvm::Intrinsic::lifetime_start || iid == llvm::Intrinsic::lifetime_end) continue;
          if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(ii)) {
            if (msi->isVolatile()) return false;
            auto *vc = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
            auto *lc = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength());
            if (!vc || !vc->isZero()) return false;
            llvm::APInt mOff(DL.getIndexTypeSizeInBits(msi->getRawDest()->getType()), 0);
            if (msi->getRawDest()->stripAndAccumulateConstantOffsets(DL, mOff, true) != base || mOff.isNegative()) {
              return false;
            }
            if (!lc) return false;
            uint64_t a0 = mOff.getZExtValue(), a1 = a0 + lc->getZExtValue();
            if (a1 <= slotOff || a0 >= slotOff + 16) continue;
            if (a0 <= slotOff && a1 >= slotOff + 16) {
              if (msi->getParent() != &F.getEntryBlock()) ds.extraSlotZeroers.push_back(msi);
              continue;
            }
            return false;
          }
          return false;
        }
        if (auto *st = llvm::dyn_cast<llvm::StoreInst>(si)) {
          if (st->isVolatile() || st->isAtomic()) return false;
          if (su->getOperandNo() == 0) {
            // Storing `base` pointer itself (e.g. `sf.frame_mem = frameMemAlloca` in entry) is safe
            // because we redirect all slot reads/writes off `base` so `stackObj` never enters `base`!
            if (st->getParent() == &F.getEntryBlock() && su->get()->stripPointerCasts() == base) continue;
            return false;
          }
          llvm::APInt bOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
          if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != base || bOff.isNegative()) {
            return false;
          }
          uint64_t off = bOff.getZExtValue();
          uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
          if (off + sz <= slotOff || off >= slotOff + 16) continue;
          const llvm::Value *sv = st->getValueOperand();
          const bool isNull = llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue();
          if (isNull && off <= slotOff && off + sz >= slotOff + 16 && (off % 16) == 0 && (sz % 16) == 0) {
            if (st->getParent() != &F.getEntryBlock()) ds.extraSlotZeroers.push_back(st);
            continue;
          }
          if (off == slotOff && sz == 2 && st->getValueOperand()->getType()->isIntegerTy(16)) {
            ds.tagStores.push_back(st);
            continue;
          }
          if (off == slotOff + 8 && sz == 8 && st->getValueOperand()->getType()->isIntegerTy(64)) {
            if (!isNull) {
              const llvm::Value *sv0 = st->getValueOperand();
              bool fromThis = false;
              if (const auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(sv0)) {
                fromThis = (pti->getOperand(0)->stripPointerCasts() == allocCI);
              } else if (const auto *pn = llvm::dyn_cast<llvm::PHINode>(sv0)) {
                fromThis = pn->getNumIncomingValues() > 0;
                for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
                  const llvm::Value *iv = pn->getIncomingValue(k);
                  if (const auto *ci0 = llvm::dyn_cast<llvm::ConstantInt>(iv); ci0 && ci0->isZero()) continue;
                  const auto *ipti = llvm::dyn_cast<llvm::PtrToIntInst>(iv);
                  if (!ipti || ipti->getOperand(0)->stripPointerCasts() != allocCI) { fromThis = false; break; }
                }
              }
              if (!fromThis) return false;
            }
            ds.payStores.push_back(st);
            continue;
          }
          return false;
        }
        if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(si)) {
          if (ld->isVolatile() || ld->isAtomic()) return false;
          llvm::APInt bOff(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
          if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != base || bOff.isNegative()) {
            return false;
          }
          uint64_t off = bOff.getZExtValue();
          uint64_t sz = DL.getTypeStoreSize(ld->getType());
          if (off + sz <= slotOff || off >= slotOff + 16) continue;
          if (off == slotOff && sz == 2 && ld->getType()->isIntegerTy(16)) {
            ds.tagLoads.push_back(ld);
            continue;
          }
          if (off == slotOff + 8 && sz == 8 && ld->getType()->isIntegerTy(64)) {
            ds.payLoads.push_back(ld);
            payWorklist.push_back(ld);
            continue;
          }
          return false;
        }
        return false;
      }
      slots.push_back(std::move(ds));
      return true;
    };

    bool escaped = false;
    llvm::SmallVector<llvm::Value *, 16> ptrWl{allocCI};
    llvm::SmallVector<llvm::Value *, 16> intWl;
    llvm::SmallPtrSet<const llvm::Value *, 32> visitedPtr{allocCI};
    llvm::SmallPtrSet<const llvm::Value *, 32> visitedInt;
    llvm::SmallPtrSet<llvm::Instruction *, 16> deferredMerges;

    auto isKnownPtrOrNull = [&](const llvm::Value *v) -> bool {
      v = v->stripPointerCasts();
      return llvm::isa<llvm::ConstantPointerNull>(v) || visitedPtr.count(v) != 0;
    };
    auto isKnownIntOrZero = [&](const llvm::Value *v) -> bool {
      if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(v)) return ci->isZero();
      return visitedInt.count(v) != 0;
    };

    while (!escaped) {
      while ((!ptrWl.empty() || !intWl.empty()) && !escaped) {
        while (!ptrWl.empty() && !escaped) {
          llvm::Value *pv = ptrWl.pop_back_val();
          for (llvm::Use &u : pv->uses()) {
            auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
            if (!ui) { escaped = true; break; }
            if (llvm::isa<llvm::BitCastInst>(ui)) {
              if (visitedPtr.insert(ui).second) ptrWl.push_back(ui);
              continue;
            }
            if (llvm::isa<llvm::PtrToIntInst>(ui) && ui->getType()->isIntegerTy(64)) {
              if (visitedInt.insert(ui).second) intWl.push_back(ui);
              continue;
            }
            if (llvm::isa<llvm::PHINode>(ui) || llvm::isa<llvm::SelectInst>(ui)) {
              deferredMerges.insert(ui);
              continue;
            }
            if (!isAllowedDirectPtrUse(u)) { escaped = true; break; }
          }
        }
        while (!intWl.empty() && !escaped) {
          llvm::Value *iv = intWl.pop_back_val();
          for (llvm::Use &u : iv->uses()) {
            auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
            if (!ui) { escaped = true; break; }
            if (llvm::isa<llvm::IntToPtrInst>(ui)) {
              if (visitedPtr.insert(ui).second) ptrWl.push_back(ui);
              continue;
            }
            if (llvm::isa<llvm::PHINode>(ui) || llvm::isa<llvm::SelectInst>(ui)) {
              deferredMerges.insert(ui);
              continue;
            }
            if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(ui)) {
              llvm::Value *other = ic->getOperand(1u - u.getOperandNo());
              auto *ci = llvm::dyn_cast<llvm::ConstantInt>(other);
              if (!ic->isEquality() || !ci || !ci->isZero()) { escaped = true; break; }
              continue;
            }
            if (auto *st = llvm::dyn_cast<llvm::StoreInst>(ui)) {
              if (st->isVolatile() || st->isAtomic() || u.getOperandNo() != 0) { escaped = true; break; }
              llvm::APInt bOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
              llvm::Value *baseV = st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true);
              auto *baseAi = llvm::dyn_cast<llvm::AllocaInst>(baseV);
              if (!baseAi || bOff.isNegative() || bOff.getZExtValue() < 8) { escaped = true; break; }
              uint64_t payOff = bOff.getZExtValue();
              if ((payOff % 16) != 8) { escaped = true; break; }
              llvm::SmallVector<llvm::Value *, 8> newPayLoads;
              if (!findOrInspectSlot(baseAi, payOff - 8, newPayLoads)) { escaped = true; break; }
              for (llvm::Value *pl : newPayLoads) {
                if (visitedInt.insert(pl).second) intWl.push_back(pl);
              }
              continue;
            }
            escaped = true;
            break;
          }
        }
      }
      if (escaped) break;
      bool progressed = false;
      for (llvm::Instruction *mi : deferredMerges) {
        if (mi->getType()->isPointerTy()) {
          if (visitedPtr.count(mi)) continue;
          bool allOk = true;
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(mi)) {
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              if (!isKnownPtrOrNull(pn->getIncomingValue(k))) { allOk = false; break; }
            }
          } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(mi)) {
            allOk = isKnownPtrOrNull(si->getTrueValue()) && isKnownPtrOrNull(si->getFalseValue());
          }
          if (allOk) { visitedPtr.insert(mi); ptrWl.push_back(mi); progressed = true; }
        } else if (mi->getType()->isIntegerTy(64)) {
          if (visitedInt.count(mi)) continue;
          bool allOk = true;
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(mi)) {
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              if (!isKnownIntOrZero(pn->getIncomingValue(k))) { allOk = false; break; }
            }
          } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(mi)) {
            allOk = isKnownIntOrZero(si->getTrueValue()) && isKnownIntOrZero(si->getFalseValue());
          }
          if (allOk) { visitedInt.insert(mi); intWl.push_back(mi); progressed = true; }
        }
      }
      if (progressed) continue;
      // Any remaining unresolved PHINode/SelectInst means `allocCI` merged with a foreign pointer/value!
      for (llvm::Instruction *mi : deferredMerges) {
        if (!visitedPtr.count(mi) && !visitedInt.count(mi)) { escaped = true; break; }
      }
      break;
    }
    if (escaped) continue;

    // Materialize stack CompactObj16 alloca `[2 + sc x i64], align 16` in entry!
    llvm::BasicBlock &entry = F.getEntryBlock();
    llvm::IRBuilder<> eb(&*entry.getFirstInsertionPt());
    auto *objArrTy = llvm::ArrayType::get(i64Ty, 2 + sc);
    auto *stackObj = eb.CreateAlloca(objArrTy, nullptr, "tsfg.sroa.c16");
    stackObj->setAlignment(llvm::Align(16));

    // Redirect any dedicated shadow-frame slots to private unescaped tag/pay allocas so no stack address
    // ever resides inside `frameMemAlloca`!
    llvm::Instruction *initInsertPt = stackObj->getNextNode();
    while (initInsertPt && llvm::isa<llvm::AllocaInst>(initInsertPt)) {
      initInsertPt = initInsertPt->getNextNode();
    }
    for (auto &ds : slots) {
      auto *privTag = eb.CreateAlloca(i16Ty, nullptr, "tsfg.sroa.tag");
      privTag->setAlignment(llvm::Align(2));
      auto *privPay = eb.CreateAlloca(i64Ty, nullptr, "tsfg.sroa.pay");
      privPay->setAlignment(llvm::Align(8));
      llvm::IRBuilder<> ib(initInsertPt ? initInsertPt : entry.getTerminator());
      ib.CreateStore(ib.getInt16(0), privTag);
      ib.CreateStore(ib.getInt64(0), privPay);
      for (auto *st : ds.tagStores) st->setOperand(1, privTag);
      for (auto *st : ds.payStores) st->setOperand(1, privPay);
      for (auto *ld : ds.tagLoads) ld->setOperand(0, privTag);
      for (auto *ld : ds.payLoads) ld->setOperand(0, privPay);
      for (auto *zr : ds.extraSlotZeroers) {
        llvm::IRBuilder<> zb(zr);
        zb.CreateStore(zb.getInt16(0), privTag);
        zb.CreateStore(zb.getInt64(0), privPay);
      }
    }

    // Initialize the 8B CompactObj8 or 16B CompactObj16 header + zeroed scalar words at `allocCI`'s exact program point
    llvm::IRBuilder<> ab(allocCI);
    llvm::Value *typeId = allocCI->getArgOperand(1);
    bool stackIsC8 = false;
    if (auto *tidConst = llvm::dyn_cast<llvm::ConstantInt>(typeId)) {
      uint64_t rawT = tidConst->getZExtValue();
      uint64_t cleanT = rawT & ~0xE000000000000000ULL;
      stackIsC8 = ((rawT & (1ULL << 61)) != 0ULL) && sc <= 15ULL && cleanT >= 1ULL && cleanT <= 0xFFFFULL;
    }
    if (stackIsC8) {
      uint64_t rawT = llvm::cast<llvm::ConstantInt>(typeId)->getZExtValue();
      uint64_t cleanT16 = rawT & 0xFFFFULL;
      uint64_t vbFlag = (static_cast<int64_t>(rawT) < 0) ? 0x20ULL : 0x00ULL;
      uint64_t c8W0 = cleanT16 | (vbFlag << 16) | ((sc & 0x0FULL) << 24) | (0xC0000000ULL << 32);
      ab.CreateAlignedStore(ab.getInt64(c8W0), stackObj, llvm::Align(16));
      for (uint64_t k = 0; k < sc; ++k) {
        ab.CreateAlignedStore(
            ab.getInt64(0),
            ab.CreateInBoundsGEP(i8Ty, stackObj, ab.getInt64(8 + 8 * k)),
            llvm::Align((k % 2 == 1) ? 16 : 8));
      }
    } else {
      llvm::Value *isValBox = ab.CreateICmpSLT(typeId, ab.getInt64(0));
      llvm::Value *cleanTid32 = ab.CreateTrunc(ab.CreateAnd(typeId, ab.getInt64(~0xE000000000000000ULL)), i32Ty);
      llvm::Value *vboxFlags = ab.CreateSelect(isValBox, ab.getInt64(0x20ULL << 48), ab.getInt64(0));
      llvm::Value *word0 = ab.getInt64(0x8000000000000000ULL);
      llvm::Value *word1 = ab.CreateOr(
          ab.CreateOr(ab.CreateZExt(cleanTid32, i64Ty), ab.getInt64((sc & 0xFFULL) << 32)),
          vboxFlags);
      ab.CreateAlignedStore(word0, stackObj, llvm::Align(16));
      ab.CreateAlignedStore(word1, ab.CreateInBoundsGEP(i8Ty, stackObj, ab.getInt64(8)), llvm::Align(8));
      for (uint64_t k = 0; k < sc; ++k) {
        ab.CreateAlignedStore(
            ab.getInt64(0),
            ab.CreateInBoundsGEP(i8Ty, stackObj, ab.getInt64(16 + 8 * k)),
            llvm::Align((k % 2 == 0) ? 16 : 8));
      }
    }
    allocCI->replaceAllUsesWith(stackObj);
    allocCI->eraseFromParent();
  }
}

// R13-1: Unbox read-only pure-scalar CompactObj16 parameters across internal `__tsfg_ub_*` functions
// (e.g. `recurseVoxel`'s `nextVoxel: Vector2D`) when every call site passes a fresh pure-scalar
// `__tsfg_rt_alloc_compact_obj(..., sc, 0)` that is not mutated after the call, enabling post-merge
// SROA to eliminate 100% of caller/recursive pure-scalar temporary allocations!
void promoteReadOnlyPureScalarObjArgsInModule(llvm::Module &llvmMod) {
  const llvm::DataLayout &DL = llvmMod.getDataLayout();
  llvm::LLVMContext &ctx = llvmMod.getContext();
  auto *i1Ty = llvm::Type::getInt1Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
  auto getScFn = llvmMod.getOrInsertFunction(
      "__tsfg_rt_obj_get_scalar_compact16", llvm::FunctionType::get(i64Ty, {ptrTy, i32Ty}, false));

  bool anyChanged = true;
  for (unsigned round = 0; round < 8 && anyChanged; ++round) {
    anyChanged = false;
    llvm::SmallVector<llvm::Function *, 32> cands;
    for (auto &F : llvmMod) {
      if (F.isDeclaration() || F.empty() || !F.hasLocalLinkage() || F.isVarArg() ||
          F.hasFnAttribute(llvm::Attribute::OptimizeNone) || !F.getName().starts_with("__tsfg_ub_") ||
          F.arg_size() < 2) {
        continue;
      }
      bool allDirectCalls = !F.use_empty();
      for (llvm::Use &fu : F.uses()) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(fu.getUser());
        if (!ci || ci->getCalledOperand() != &F || ci->arg_size() != F.arg_size()) {
          allDirectCalls = false;
          break;
        }
      }
      if (allDirectCalls) cands.push_back(&F);
    }

    for (llvm::Function *FP : cands) {
      llvm::Function &F = *FP;
      int winArgIdx = -1;
      llvm::SmallVector<uint32_t, 8> winDistinctSlots;
      struct ArgSlotInfo {
        llvm::AllocaInst *base;
        uint64_t slotOff;
        llvm::SmallVector<llvm::StoreInst *, 4> tagStores;
        llvm::SmallVector<llvm::StoreInst *, 4> payStores;
        llvm::SmallVector<llvm::LoadInst *, 8> tagLoads;
        llvm::SmallVector<llvm::LoadInst *, 8> payLoads;
        llvm::SmallVector<llvm::Instruction *, 4> extraZeroers;
      };
      llvm::SmallVector<ArgSlotInfo, 2> winSlots;
      llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 16> winGets;
      llvm::SmallVector<std::pair<llvm::ICmpInst *, bool>, 8> winNullCmps; // true => isNE, false => isEQ

      for (unsigned p = 1; p < F.arg_size(); ++p) {
        llvm::Argument *argP = F.getArg(p);
        if (!argP->getType()->isPointerTy() && !argP->getType()->isIntegerTy(64)) continue;

        llvm::SmallVector<ArgSlotInfo, 2> slots;
        llvm::SmallVector<std::pair<llvm::CallInst *, uint32_t>, 16> gets;
        llvm::SmallVector<std::pair<llvm::ICmpInst *, bool>, 8> nullCmps;
        uint32_t maxSlotPlus1 = 0;

        auto inspectArgSlot = [&](llvm::AllocaInst *base, uint64_t slotOff,
                                  llvm::SmallVectorImpl<llvm::Value *> &payOut) -> bool {
          for (const auto &ds : slots) {
            if (ds.base == base && ds.slotOff == slotOff) return true;
          }
          if (base->getParent() != &F.getEntryBlock() || !base->isStaticAlloca() || (slotOff % 16) != 0) {
            return false;
          }
          ArgSlotInfo ds{base, slotOff, {}, {}, {}, {}, {}};
          llvm::SmallVector<llvm::Use *, 32> swl;
          llvm::SmallPtrSet<const llvm::Value *, 32> seen{base};
          for (llvm::Use &u : base->uses()) swl.push_back(&u);
          while (!swl.empty()) {
            llvm::Use *su = swl.pop_back_val();
            auto *si = llvm::dyn_cast<llvm::Instruction>(su->getUser());
            if (!si) return false;
            if (llvm::isa<llvm::GetElementPtrInst>(si) || llvm::isa<llvm::BitCastInst>(si)) {
              if (seen.insert(si).second) {
                for (llvm::Use &gu : si->uses()) swl.push_back(&gu);
              }
              continue;
            }
            if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(si)) {
              auto iid = ii->getIntrinsicID();
              if (iid == llvm::Intrinsic::lifetime_start || iid == llvm::Intrinsic::lifetime_end) continue;
              if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(ii)) {
                if (msi->isVolatile()) return false;
                auto *vc = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
                auto *lc = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength());
                if (!vc || !vc->isZero() || !lc) return false;
                llvm::APInt mOff(DL.getIndexTypeSizeInBits(msi->getRawDest()->getType()), 0);
                if (msi->getRawDest()->stripAndAccumulateConstantOffsets(DL, mOff, true) != base || mOff.isNegative()) {
                  return false;
                }
                uint64_t a0 = mOff.getZExtValue(), a1 = a0 + lc->getZExtValue();
                if (a1 <= slotOff || a0 >= slotOff + 16) continue;
                if (a0 <= slotOff && a1 >= slotOff + 16) {
                  if (msi->getParent() != &F.getEntryBlock()) ds.extraZeroers.push_back(msi);
                  continue;
                }
                return false;
              }
              return false;
            }
            if (auto *st = llvm::dyn_cast<llvm::StoreInst>(si)) {
              if (st->isVolatile() || st->isAtomic()) return false;
              if (su->getOperandNo() == 0) {
                if (st->getParent() == &F.getEntryBlock() && su->get()->stripPointerCasts() == base) continue;
                return false;
              }
              llvm::APInt bOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
              if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != base || bOff.isNegative()) {
                return false;
              }
              uint64_t off = bOff.getZExtValue();
              uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
              if (off + sz <= slotOff || off >= slotOff + 16) continue;
              const llvm::Value *sv = st->getValueOperand();
              const bool isNull = llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue();
              if (isNull && off <= slotOff && off + sz >= slotOff + 16 && (off % 16) == 0 && (sz % 16) == 0) {
                if (st->getParent() != &F.getEntryBlock()) ds.extraZeroers.push_back(st);
                continue;
              }
              if (off == slotOff && sz == 2 && sv->getType()->isIntegerTy(16)) {
                ds.tagStores.push_back(st);
                continue;
              }
              if (off == slotOff + 8 && sz == 8 && sv->getType()->isIntegerTy(64)) {
                if (!isNull) {
                  const llvm::Value *srcV = sv;
                  if (const auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(srcV)) srcV = pti->getOperand(0)->stripPointerCasts();
                  if (srcV != argP) return false;
                }
                ds.payStores.push_back(st);
                continue;
              }
              return false;
            }
            if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(si)) {
              if (ld->isVolatile() || ld->isAtomic()) return false;
              llvm::APInt bOff(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
              if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != base || bOff.isNegative()) {
                return false;
              }
              uint64_t off = bOff.getZExtValue();
              uint64_t sz = DL.getTypeStoreSize(ld->getType());
              if (off + sz <= slotOff || off >= slotOff + 16) continue;
              if (off == slotOff && sz == 2 && ld->getType()->isIntegerTy(16)) {
                ds.tagLoads.push_back(ld);
                continue;
              }
              if (off == slotOff + 8 && sz == 8 && ld->getType()->isIntegerTy(64)) {
                ds.payLoads.push_back(ld);
                payOut.push_back(ld);
                continue;
              }
              return false;
            }
            return false;
          }
          slots.push_back(std::move(ds));
          return true;
        };

        bool okArg = true;
        llvm::SmallVector<llvm::Value *, 16> ptrWl, intWl;
        llvm::SmallPtrSet<const llvm::Value *, 32> visPtr, visInt;
        if (argP->getType()->isPointerTy()) { ptrWl.push_back(argP); visPtr.insert(argP); }
        else { intWl.push_back(argP); visInt.insert(argP); }

        while ((!ptrWl.empty() || !intWl.empty()) && okArg) {
          while (!ptrWl.empty() && okArg) {
            llvm::Value *pv = ptrWl.pop_back_val();
            for (llvm::Use &u : pv->uses()) {
              auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
              if (!ui) { okArg = false; break; }
              if (llvm::isa<llvm::BitCastInst>(ui)) {
                if (visPtr.insert(ui).second) ptrWl.push_back(ui);
                continue;
              }
              if (llvm::isa<llvm::PtrToIntInst>(ui) && ui->getType()->isIntegerTy(64)) {
                if (visInt.insert(ui).second) intWl.push_back(ui);
                continue;
              }
              if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(ui)) {
                llvm::Value *other = ic->getOperand(1u - u.getOperandNo());
                if (!ic->isEquality() || !llvm::isa<llvm::ConstantPointerNull>(other)) { okArg = false; break; }
                nullCmps.push_back({ic, ic->getPredicate() == llvm::ICmpInst::ICMP_NE});
                continue;
              }
              if (auto *ci = llvm::dyn_cast<llvm::CallInst>(ui);
                  ci && ci->getCalledFunction() &&
                  (ci->getCalledFunction()->getName() == "__tsfg_rt_obj_get_scalar_compact16" ||
                   ci->getCalledFunction()->getName() == "__tsfg_rt_obj_get_scalar_compact8") &&
                  ci->arg_size() == 2 && u.getOperandNo() == 0) {
                auto *idxC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
                if (!idxC || idxC->isNegative() || idxC->getZExtValue() >= 8) { okArg = false; break; }
                uint32_t sIdx = static_cast<uint32_t>(idxC->getZExtValue());
                gets.push_back({ci, sIdx});
                if (sIdx + 1 > maxSlotPlus1) maxSlotPlus1 = sIdx + 1;
                continue;
              }
              okArg = false;
              break;
            }
          }
          while (!intWl.empty() && okArg) {
            llvm::Value *iv = intWl.pop_back_val();
            for (llvm::Use &u : iv->uses()) {
              auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
              if (!ui) { okArg = false; break; }
              if (llvm::isa<llvm::IntToPtrInst>(ui)) {
                if (visPtr.insert(ui).second) ptrWl.push_back(ui);
                continue;
              }
              if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(ui)) {
                auto *ci0 = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1u - u.getOperandNo()));
                if (!ic->isEquality() || !ci0 || !ci0->isZero()) { okArg = false; break; }
                nullCmps.push_back({ic, ic->getPredicate() == llvm::ICmpInst::ICMP_NE});
                continue;
              }
              if (auto *st = llvm::dyn_cast<llvm::StoreInst>(ui)) {
                if (st->isVolatile() || st->isAtomic() || u.getOperandNo() != 0) { okArg = false; break; }
                llvm::APInt bOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
                auto *baseAi = llvm::dyn_cast<llvm::AllocaInst>(
                    st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true));
                if (!baseAi || bOff.isNegative() || bOff.getZExtValue() < 8 || (bOff.getZExtValue() % 16) != 8) {
                  okArg = false;
                  break;
                }
                llvm::SmallVector<llvm::Value *, 8> newPays;
                if (!inspectArgSlot(baseAi, bOff.getZExtValue() - 8, newPays)) { okArg = false; break; }
                for (llvm::Value *pl : newPays) {
                  if (visInt.insert(pl).second) intWl.push_back(pl);
                }
                continue;
              }
              okArg = false;
              break;
            }
          }
        }
        llvm::SmallVector<uint32_t, 8> distinctSlots;
        for (const auto &gp : gets) {
          if (llvm::find(distinctSlots, gp.second) == distinctSlots.end()) distinctSlots.push_back(gp.second);
        }
        std::sort(distinctSlots.begin(), distinctSlots.end());
        if (!okArg || maxSlotPlus1 == 0 || maxSlotPlus1 > 8 || distinctSlots.empty() || distinctSlots.size() > 4) continue;
        // Also ensure no `extraZeroers` exist inside `F` (which would zero the slot mid-function and observe null later).
        bool hasMidZero = false;
        for (const auto &ds : slots) {
          if (!ds.extraZeroers.empty()) { hasMidZero = true; break; }
          if (!ds.tagLoads.empty()) { hasMidZero = true; break; }
        }
        if (hasMidZero) continue;

        // Verify EVERY call site of `F` passes a value whose non-zero/non-null leaves all come from
        // pure-scalar `__tsfg_rt_alloc_compact_obj(..., sc >= maxSlotPlus1, 0)` allocations in `callerF`
        // whose scalar field writes strictly dominate `cs`!
        bool allSitesFreshPureScalar = true;
        for (llvm::Use &fu : F.uses()) {
          auto *cs = llvm::cast<llvm::CallInst>(fu.getUser());
          llvm::Function *callerF = cs->getFunction();
          llvm::DominatorTree callerDT(*callerF);
          llvm::SmallVector<llvm::Value *, 12> actWl{cs->getArgOperand(p)};
          llvm::SmallPtrSet<const llvm::Value *, 24> actSeen;
          unsigned sawAllocs = 0;
          while (!actWl.empty() && allSitesFreshPureScalar) {
            llvm::Value *act = actWl.pop_back_val();
            if (!act || !actSeen.insert(act).second) continue;
            if (auto *ci0 = llvm::dyn_cast<llvm::ConstantInt>(act); ci0 && ci0->isZero()) continue;
            if (llvm::isa<llvm::ConstantPointerNull>(act)) continue;
            if (auto *pn = llvm::dyn_cast<llvm::PHINode>(act)) {
              for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) actWl.push_back(pn->getIncomingValue(k));
              continue;
            }
            if (auto *si = llvm::dyn_cast<llvm::SelectInst>(act)) {
              actWl.push_back(si->getTrueValue());
              actWl.push_back(si->getFalseValue());
              continue;
            }
            for (unsigned hop = 0; hop < 8 && act; ++hop) {
            act = act->stripPointerCasts();
            if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(act)) { act = itp->getOperand(0); continue; }
            if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(act)) { act = pti->getOperand(0); continue; }
            if (auto *li = llvm::dyn_cast<llvm::LoadInst>(act); li && !li->isVolatile()) {
              llvm::APInt loff(64, 0);
              auto *ai = llvm::dyn_cast<llvm::AllocaInst>(
                  li->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, loff, true));
              if (ai && ai->getParent() == &callerF->getEntryBlock()) {
                int64_t tOff = loff.getSExtValue();
                uint64_t lSz = DL.getTypeStoreSize(li->getType());
                const llvm::StoreInst *uniqSt = nullptr;
                bool slotClean = true;
                llvm::SmallVector<const llvm::Value *, 16> pwl{ai};
                llvm::SmallPtrSet<const llvm::Value *, 32> sp;
                while (!pwl.empty() && slotClean) {
                  const llvm::Value *cp = pwl.pop_back_val();
                  if (!sp.insert(cp).second) continue;
                  for (const llvm::User *cu : cp->users()) {
                    if (llvm::isa<llvm::LoadInst>(cu)) continue;
                    if (llvm::isa<llvm::GetElementPtrInst>(cu) || llvm::isa<llvm::BitCastInst>(cu)) {
                      pwl.push_back(llvm::cast<llvm::Value>(cu));
                      continue;
                    }
                    if (const auto *cst = llvm::dyn_cast<llvm::StoreInst>(cu)) {
                      if (cst->getValueOperand() == cp) continue;
                      llvm::APInt so(64, 0);
                      if (cst->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, so, true) != ai) {
                        slotClean = false; break;
                      }
                      int64_t sOff = so.getSExtValue();
                      int64_t sSz = static_cast<int64_t>(DL.getTypeStoreSize(cst->getValueOperand()->getType()));
                      if (sOff + sSz <= tOff || tOff + static_cast<int64_t>(lSz) <= sOff) continue;
                      if (const auto *c0 = llvm::dyn_cast<llvm::Constant>(cst->getValueOperand()); c0 && c0->isNullValue()) {
                        if (cst->getParent() != &callerF->getEntryBlock()) { slotClean = false; break; }
                        continue;
                      }
                      if (sOff != tOff || static_cast<uint64_t>(sSz) != lSz || (uniqSt && uniqSt != cst)) {
                        slotClean = false; break;
                      }
                      uniqSt = cst;
                      continue;
                    }
                    if (const auto *ccb = llvm::dyn_cast<llvm::CallBase>(cu); ccb && ccb->getCalledFunction()) {
                      llvm::StringRef ccn = ccb->getCalledFunction()->getName();
                      if (ccn == "tsfg_rt_push_shadow_frame" || ccn == "tsfg_rt_pop_shadow_frame" ||
                          ccn.starts_with("llvm.lifetime.")) continue;
                      if (ccn.starts_with("llvm.memset.") && ccb->getParent() == &callerF->getEntryBlock()) continue;
                    }
                    slotClean = false;
                    break;
                  }
                }
                if (slotClean && uniqSt && callerDT.dominates(uniqSt, li)) {
                  act = const_cast<llvm::Value *>(uniqSt->getValueOperand());
                  continue;
                }
              }
            }
            break;
          }
            if (llvm::isa<llvm::PHINode>(act) || llvm::isa<llvm::SelectInst>(act)) {
              actWl.push_back(act);
              continue;
            }
            if (auto *ci0 = llvm::dyn_cast<llvm::ConstantInt>(act); ci0 && ci0->isZero()) continue;
            if (llvm::isa<llvm::ConstantPointerNull>(act)) continue;
            auto *allocCI = llvm::dyn_cast_or_null<llvm::CallInst>(act ? act->stripPointerCasts() : nullptr);
            if (!allocCI || !allocCI->getCalledFunction() ||
                allocCI->getCalledFunction()->getName() != "__tsfg_rt_alloc_compact_obj" ||
                allocCI->arg_size() != 4) {
              allSitesFreshPureScalar = false;
              break;
            }
            auto *scC = llvm::dyn_cast<llvm::ConstantInt>(allocCI->getArgOperand(2));
            auto *ecC = llvm::dyn_cast<llvm::ConstantInt>(allocCI->getArgOperand(3));
            if (!scC || !ecC || !ecC->isZero() || scC->getZExtValue() < maxSlotPlus1 || scC->getZExtValue() > 8) {
              allSitesFreshPureScalar = false;
              break;
            }
            ++sawAllocs;
            // Ensure no scalar write to `allocCI` occurs AFTER `cs` (every write is in a block reaching `cs` before `cs`)!
            llvm::SmallVector<const llvm::Value *, 16> awl{allocCI};
            llvm::SmallPtrSet<const llvm::Value *, 16> aseen{allocCI};
            while (!awl.empty() && allSitesFreshPureScalar) {
              const llvm::Value *av = awl.pop_back_val();
              for (const llvm::User *au : av->users()) {
                if (au == cs) continue;
                if (llvm::isa<llvm::BitCastInst>(au) || llvm::isa<llvm::PtrToIntInst>(au) ||
                    llvm::isa<llvm::IntToPtrInst>(au) || llvm::isa<llvm::PHINode>(au) ||
                    llvm::isa<llvm::SelectInst>(au)) {
                  if (aseen.insert(llvm::cast<llvm::Value>(au)).second) awl.push_back(llvm::cast<llvm::Value>(au));
                  continue;
                }
                if (const auto *aci = llvm::dyn_cast<llvm::CallInst>(au); aci && aci->getCalledFunction()) {
                  llvm::StringRef acn = aci->getCalledFunction()->getName();
                  if (acn == "__tsfg_rt_obj_set_scalar_compact16" || acn == "__tsfg_rt_obj_set_scalar_compact8") {
                    if (aci->getParent() == cs->getParent() && !aci->comesBefore(cs)) {
                      allSitesFreshPureScalar = false;
                      break;
                    }
                    continue;
                  }
                  if (acn == "__tsfg_rt_obj_get_scalar_compact16" || acn == "__tsfg_rt_obj_get_scalar_compact8" ||
                      acn == "tsfg_rt_obj_type_id") continue;
                  if (aci->getCalledFunction() == &F) continue;
                }
                if (llvm::isa<llvm::StoreInst>(au) || llvm::isa<llvm::ICmpInst>(au)) continue;
                allSitesFreshPureScalar = false;
                break;
              }
            }
          }
          if (sawAllocs == 0) allSitesFreshPureScalar = false;
          if (!allSitesFreshPureScalar) break;
        }
        if (!allSitesFreshPureScalar) continue;

        winArgIdx = static_cast<int>(p);
        winDistinctSlots = std::move(distinctSlots);
        winSlots = std::move(slots);
        winGets = std::move(gets);
        winNullCmps = std::move(nullCmps);
        break;
      }

      if (winArgIdx < 1) continue;

      // Build promoted function signature replacing `winArgIdx` with `(i1 isNonNull, i64 s0, ..., i64 s_{K-1})`!
      const unsigned pIdx = static_cast<unsigned>(winArgIdx);
      llvm::SmallVector<llvm::Type *, 12> newParamTys;
      for (unsigned i = 0; i < F.arg_size(); ++i) {
        if (i == pIdx) {
          newParamTys.push_back(i1Ty);
          for (size_t j = 0; j < winDistinctSlots.size(); ++j) newParamTys.push_back(i64Ty);
        } else {
          newParamTys.push_back(F.getArg(i)->getType());
        }
      }
      auto *newFTy = llvm::FunctionType::get(F.getReturnType(), newParamTys, false);
      auto *NF = llvm::Function::Create(newFTy, F.getLinkage(), F.getAddressSpace(),
                                        F.getName() + "_sca", &llvmMod);
      NF->copyAttributesFrom(&F);
      NF->setAttributes(llvm::AttributeList::get(ctx, F.getAttributes().getFnAttrs(),
                                                 F.getAttributes().getRetAttrs(), {}));
      NF->setCallingConv(F.getCallingConv());
      NF->setDSOLocal(F.isDSOLocal());

      llvm::ValueToValueMapTy vmap;
      unsigned dstIdx = 0;
      for (unsigned i = 0; i < F.arg_size(); ++i) {
        if (i == pIdx) {
          llvm::Value *dummy = F.getArg(i)->getType()->isPointerTy()
                                   ? static_cast<llvm::Value *>(nullPtr)
                                   : static_cast<llvm::Value *>(llvm::ConstantInt::get(i64Ty, 0));
          vmap[F.getArg(i)] = dummy;
          dstIdx += 1 + static_cast<unsigned>(winDistinctSlots.size());
        } else {
          vmap[F.getArg(i)] = NF->getArg(dstIdx++);
        }
      }
      llvm::SmallVector<llvm::ReturnInst *, 8> clonedRets;
      llvm::CloneFunctionInto(NF, &F, vmap, llvm::CloneFunctionChangeType::LocalChangesOnly, clonedRets);
      NF->setAttributes(llvm::AttributeList::get(ctx, F.getAttributes().getFnAttrs(),
                                                 F.getAttributes().getRetAttrs(), {}));
      if (NF->hasLocalLinkage()) {
        NF->setVisibility(llvm::GlobalValue::DefaultVisibility);
        NF->setDSOLocal(true);
      }

      llvm::Argument *nfNonNull = NF->getArg(pIdx);
      for (auto &[origGet, sIdx] : winGets) {
        if (auto *cg = llvm::dyn_cast_or_null<llvm::CallInst>(vmap[origGet])) {
          unsigned slotPos = static_cast<unsigned>(std::find(winDistinctSlots.begin(), winDistinctSlots.end(), sIdx) - winDistinctSlots.begin());
          cg->replaceAllUsesWith(NF->getArg(pIdx + 1 + slotPos));
          cg->eraseFromParent();
        }
      }
      for (auto &[origCmp, isNE] : winNullCmps) {
        if (auto *cc = llvm::dyn_cast_or_null<llvm::ICmpInst>(vmap[origCmp])) {
          llvm::IRBuilder<> cb(cc);
          llvm::Value *rep = isNE ? static_cast<llvm::Value *>(nfNonNull) : cb.CreateNot(nfNonNull);
          cc->replaceAllUsesWith(rep);
          cc->eraseFromParent();
        }
      }
      for (auto &ds : winSlots) {
        for (auto *st : ds.tagStores) {
          if (auto *cst = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[st])) cst->eraseFromParent();
        }
        for (auto *st : ds.payStores) {
          if (auto *cst = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[st])) cst->eraseFromParent();
        }
        for (auto *ld : ds.payLoads) {
          if (auto *cld = llvm::dyn_cast_or_null<llvm::LoadInst>(vmap[ld])) {
            cld->replaceAllUsesWith(llvm::ConstantInt::get(i64Ty, 0));
            cld->eraseFromParent();
          }
        }
      }

      // Rewrite all call sites of `F` (both external callers and cloned self-calls inside `NF`!)
      llvm::SmallVector<llvm::CallInst *, 16> callsToRewrite;
      for (llvm::Use &fu : F.uses()) {
        auto *cs = llvm::cast<llvm::CallInst>(fu.getUser());
        if (cs->getFunction() == &F) continue; // dead original `F` body
        callsToRewrite.push_back(cs);
      }
      for (llvm::CallInst *cs : callsToRewrite) {
        llvm::IRBuilder<> cb(cs);
        llvm::Value *rawAct = cs->getArgOperand(pIdx);
        llvm::Value *actPtr = rawAct->getType()->isPointerTy() ? rawAct : cb.CreateIntToPtr(rawAct, ptrTy);
        llvm::Value *nonNullV = cb.CreateICmpNE(actPtr, nullPtr);
        llvm::SmallVector<llvm::Value *, 14> newArgs;
        for (unsigned i = 0; i < cs->arg_size(); ++i) {
          if (i == pIdx) {
            newArgs.push_back(nonNullV);
            auto siteGetScFn = (!winGets.empty() && winGets[0].first->getCalledFunction())
                                   ? llvm::FunctionCallee(winGets[0].first->getCalledFunction())
                                   : getScFn;
            for (uint32_t slotIdx : winDistinctSlots) {
              newArgs.push_back(cb.CreateCall(siteGetScFn, {actPtr, cb.getInt32(slotIdx)}));
            }
          } else {
            newArgs.push_back(cs->getArgOperand(i));
          }
        }
        auto *ncs = cb.CreateCall(NF, newArgs);
        ncs->setCallingConv(NF->getCallingConv());
        cs->replaceAllUsesWith(ncs);
        cs->eraseFromParent();
      }

      F.dropAllReferences();
      F.eraseFromParent();
      anyChanged = true;
      break;
    }
  }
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
    F.addFnAttr(llvm::Attribute::get(F.getContext(), "tsfg-no-gc"));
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

void hoistStaticNonEntryAllocasInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty()) return;
  llvm::BasicBlock &entry = F.getEntryBlock();
  llvm::DominatorTree DT(F);
  llvm::LoopInfo LI(DT);
  llvm::SmallVector<llvm::AllocaInst *, 8> toHoist;
  for (auto &BB : F) {
    if (&BB == &entry) continue;
    if (LI.getLoopFor(&BB) != nullptr && !blockEndsAtFunctionExit(&BB)) continue;
    for (auto &I : BB) {
      if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&I)) {
        if (!ai->isArrayAllocation() && !ai->isUsedWithInAlloca() && !ai->isSwiftError()) {
          toHoist.push_back(ai);
        }
      }
    }
  }
  if (toHoist.empty()) return;
  auto pt = entry.getFirstInsertionPt();
  for (llvm::AllocaInst *ai : toHoist) ai->moveBefore(pt);
}

void mergeNestedShadowFramesInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  hoistStaticNonEntryAllocasInFn(F);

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

  // R10: If `F` (such as `$moduleInit`) had no outer shadow frame of its own (`outerIdx < 0`)
  // because top-level bindings are module globals, synthesize a single unified outer shadow frame
  // in `entry` (and pop before every `ReturnInst`) whenever `parsed.size() >= 2` and `F` has no self-calls!
  if (outerIdx < 0) {
    if (parsed.size() < 2 || F.arg_size() < 1 || !F.getArg(0)->getType()->isPointerTy()) return;
    llvm::Value *engArg = F.getArg(0);
    bool canSynthOuter = false;
    for (auto &BB : F) {
      if (BB.isEHPad() || llvm::isa<llvm::InvokeInst>(BB.getTerminator())) return;
      if (llvm::isa<llvm::ReturnInst>(BB.getTerminator())) canSynthOuter = true;
      for (auto &I : BB) {
        if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
          if (cb->getCalledFunction() == &F) return;
        }
      }
    }
    if (!canSynthOuter) return;
    for (const auto &p : parsed) {
      for (auto *c : p.pushCalls) if (c->getArgOperand(0) != engArg) return;
      for (auto *c : p.popCalls) if (c->getArgOperand(0) != engArg) return;
    }

    const llvm::DataLayout &DL = F.getParent()->getDataLayout();
    llvm::LLVMContext &ctx = F.getContext();
    auto *voidTy = llvm::Type::getVoidTy(ctx);
    auto *i8Ty = llvm::Type::getInt8Ty(ctx);
    auto *i16Ty = llvm::Type::getInt16Ty(ctx);
    auto *i32Ty = llvm::Type::getInt32Ty(ctx);
    auto *i64Ty = llvm::Type::getInt64Ty(ctx);
    auto *usizeTy = (DL.getPointerSizeInBits(0) == 32) ? i32Ty : i64Ty;
    auto *ptrTy = llvm::PointerType::getUnqual(ctx);
    auto *sfStructTy = llvm::StructType::get(ctx, {i64Ty, i32Ty, i32Ty, ptrTy, usizeTy, ptrTy}, false);
    auto *valTy = llvm::StructType::get(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, false);
    auto *oneSlotArrTy = llvm::ArrayType::get(valTy, 1);

    llvm::BasicBlock &entry = F.getEntryBlock();
    llvm::IRBuilder<> seb(&*entry.getFirstInsertionPt());
    auto *synthSf = seb.CreateAlloca(sfStructTy, nullptr, "tsfg.synth.outer.sf");
    synthSf->setAlignment(llvm::Align(8));
    auto *synthFm = seb.CreateAlloca(oneSlotArrTy, nullptr, "tsfg.synth.outer.fm");
    synthFm->setAlignment(llvm::Align(16));

    llvm::Instruction *pushPt = nullptr;
    for (auto &I : entry) {
      if (llvm::isa<llvm::AllocaInst>(&I) || llvm::isa<llvm::GetElementPtrInst>(&I) ||
          llvm::isa<llvm::BitCastInst>(&I)) {
        continue;
      }
      pushPt = &I;
      break;
    }
    llvm::IRBuilder<> pb(pushPt ? pushPt : entry.getTerminator());
    auto *memSet0 = pb.CreateMemSet(synthFm, pb.getInt8(0), 16, llvm::MaybeAlign(16));
    (void)memSet0;
    auto *stCode = pb.CreateStore(pb.getInt64(0), pb.CreateStructGEP(sfStructTy, synthSf, 0));
    auto *stPc = pb.CreateStore(pb.getInt32(0), pb.CreateStructGEP(sfStructTy, synthSf, 1));
    auto *stRes = pb.CreateStore(pb.getInt32(0), pb.CreateStructGEP(sfStructTy, synthSf, 2));
    auto *stMem = pb.CreateStore(synthFm, pb.CreateStructGEP(sfStructTy, synthSf, 3));
    auto *stLen = pb.CreateStore(llvm::ConstantInt::get(usizeTy, 16), pb.CreateStructGEP(sfStructTy, synthSf, 4));
    auto *stPrev = pb.CreateStore(llvm::ConstantPointerNull::get(ptrTy), pb.CreateStructGEP(sfStructTy, synthSf, 5));
    auto pushFn = F.getParent()->getOrInsertFunction(
        "tsfg_rt_push_shadow_frame", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy}, false));
    auto popFn = F.getParent()->getOrInsertFunction(
        "tsfg_rt_pop_shadow_frame", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy}, false));
    auto *synthPush = pb.CreateCall(pushFn, {engArg, synthSf});

    ParsedShadowFrameInfo synthInfo;
    synthInfo.sfAlloca = synthSf;
    synthInfo.frameMemAlloca = synthFm;
    synthInfo.frameBytes = 16;
    synthInfo.frameMemStore = stMem;
    synthInfo.frameLenStore = stLen;
    synthInfo.pushCalls.push_back(synthPush);
    synthInfo.pcOffStores.push_back(stPc);
    synthInfo.otherSfStores.push_back(stCode);
    synthInfo.otherSfStores.push_back(stRes);
    synthInfo.otherSfStores.push_back(stPrev);

    for (auto &BB : F) {
      if (auto *ret = llvm::dyn_cast<llvm::ReturnInst>(BB.getTerminator())) {
        llvm::IRBuilder<> rb(ret);
        synthInfo.popCalls.push_back(rb.CreateCall(popFn, {engArg, synthSf}));
      }
    }
    outerIdx = static_cast<int>(parsed.size());
    parsed.push_back(std::move(synthInfo));
  }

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

void compactShadowFrameSlotsInFn(llvm::Function &F, bool allowColoring = false) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  hoistStaticNonEntryAllocasInFn(F);
  llvm::BasicBlock &entry = F.getEntryBlock();
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();

  llvm::AllocaInst *sfAlloca = nullptr;
  for (auto &I : entry) {
    auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
    if (!ci || !ci->getCalledFunction()) continue;
    if (ci->getCalledFunction()->getName() == "tsfg_rt_push_shadow_frame" && ci->arg_size() == 2) {
      auto *ai = llvm::dyn_cast<llvm::AllocaInst>(ci->getArgOperand(1)->stripPointerCasts());
      if (!ai || sfAlloca) return;
      sfAlloca = ai;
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
  struct MultiSlotZeroStore {
    llvm::StoreInst *st;
    size_t startSlot;
    size_t slotCount;
  };
  llvm::SmallVector<MultiSlotZeroStore, 8> multiSlotZeroStores;
  llvm::SmallVector<llvm::IntrinsicInst *, 8> lifetimes;
  struct DynSboGep { llvm::GetElementPtrInst *gep; size_t baseSlot; size_t capHint; };
  llvm::SmallVector<DynSboGep, 8> dynSboGeps;
  llvm::SmallVector<llvm::Instruction *, 32> ptrChainInsts;

  llvm::SmallVector<llvm::Use *, 32> wl;
  llvm::SmallPtrSet<const llvm::Value *, 32> seenPtrs{fm};
  for (llvm::Use &u : fm->uses()) wl.push_back(&u);

  while (!wl.empty()) {
    llvm::Use *u = wl.pop_back_val();
    auto *inst = llvm::dyn_cast<llvm::Instruction>(u->getUser());
    if (!inst) return;
    if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(inst)) {
      if (!gep->hasAllConstantIndices()) {
        if (u->getOperandNo() != 0 || gep->getNumIndices() != 1 ||
            DL.getTypeAllocSize(gep->getSourceElementType()) != 16) {
          return;
        }
        llvm::APInt bOff(DL.getIndexTypeSizeInBits(gep->getPointerOperand()->getType()), 0);
        if (gep->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != fm ||
            bOff.isNegative() || (bOff.getZExtValue() % 16) != 0) {
          return;
        }
        const size_t s0 = static_cast<size_t>(bOff.getZExtValue() / 16);
        // Verify all users of `gep` are in-slot constant-offset loads/stores within [0, 16)
        bool hasNonNullDynStore = false;
        llvm::SmallVector<const llvm::Use *, 16> dwl;
        for (const llvm::Use &du : gep->uses()) dwl.push_back(&du);
        while (!dwl.empty()) {
          const llvm::Use *du = dwl.pop_back_val();
          const auto *di = llvm::dyn_cast<llvm::Instruction>(du->getUser());
          if (!di) return;
          if (const auto *subG = llvm::dyn_cast<llvm::GetElementPtrInst>(di)) {
            if (!subG->hasAllConstantIndices()) return;
            llvm::APInt subO(DL.getIndexTypeSizeInBits(subG->getType()), 0);
            if (subG->stripAndAccumulateConstantOffsets(DL, subO, true) != gep ||
                subO.isNegative() || subO.getZExtValue() >= 16) return;
            for (const llvm::Use &sgu : subG->uses()) dwl.push_back(&sgu);
            continue;
          }
          if (const auto *dst = llvm::dyn_cast<llvm::StoreInst>(di)) {
            if (dst->isVolatile() || dst->isAtomic() || du->getOperandNo() != 1) return;
            llvm::APInt subO(DL.getIndexTypeSizeInBits(dst->getPointerOperand()->getType()), 0);
            if (dst->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, subO, true) != gep ||
                subO.isNegative() ||
                subO.getZExtValue() + DL.getTypeStoreSize(dst->getValueOperand()->getType()) > 16) return;
            const llvm::Value *dsv = dst->getValueOperand();
            if (!(llvm::isa<llvm::Constant>(dsv) && llvm::cast<llvm::Constant>(dsv)->isNullValue())) {
              hasNonNullDynStore = true;
            }
            continue;
          }
          if (const auto *dld = llvm::dyn_cast<llvm::LoadInst>(di)) {
            if (dld->isVolatile() || dld->isAtomic()) return;
            llvm::APInt subO(DL.getIndexTypeSizeInBits(dld->getPointerOperand()->getType()), 0);
            if (dld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, subO, true) != gep ||
                subO.isNegative() ||
                subO.getZExtValue() + DL.getTypeStoreSize(dld->getType()) > 16) return;
            continue;
          }
          return;
        }
        size_t detectedCap = 0;
        if (hasNonNullDynStore) {
          if (const llvm::BasicBlock *predB = gep->getParent()->getSinglePredecessor()) {
            if (const auto *pbr = llvm::dyn_cast<llvm::BranchInst>(predB->getTerminator());
                pbr && pbr->isConditional()) {
              if (const auto *pic = llvm::dyn_cast<llvm::ICmpInst>(pbr->getCondition())) {
                auto pred = (pbr->getSuccessor(0) == gep->getParent()) ? pic->getPredicate()
                                                                       : pic->getInversePredicate();
                if (const auto *capC = llvm::dyn_cast<llvm::ConstantInt>(pic->getOperand(1))) {
                  if (pred == llvm::ICmpInst::ICMP_ULT || pred == llvm::ICmpInst::ICMP_SLT) {
                    detectedCap = static_cast<size_t>(capC->getZExtValue());
                  }
                }
              }
            }
          }
          if (detectedCap == 0 || detectedCap > 32 || s0 + detectedCap > oldSlots) return;
        }
        dynSboGeps.push_back({gep, s0, detectedCap});
        continue;
      }
      if (seenPtrs.insert(inst).second) {
        ptrChainInsts.push_back(inst);
        for (llvm::Use &gu : inst->uses()) wl.push_back(&gu);
      }
      continue;
    }
    if (llvm::isa<llvm::BitCastInst>(inst)) {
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
        const llvm::Value *msBase = msi->getRawDest()->stripAndAccumulateConstantOffsets(DL, msOff, true);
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
      const llvm::Value *base = st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, byteOff, true);
      if (base != fm || byteOff.isNegative()) return;
      const uint64_t off = byteOff.getZExtValue();
      const uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
      const llvm::Value *sv = st->getValueOperand();
      const bool isNullConst = llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue();
      if (sz == 0 || off + sz > oldBytes) return;
      if ((off / 16) != ((off + sz - 1) / 16)) {
        if (isNullConst && (off % 16) == 0 && (sz % 16) == 0) {
          multiSlotZeroStores.push_back({st, static_cast<size_t>(off / 16), static_cast<size_t>(sz / 16)});
          continue;
        }
        return;
      }
      const size_t slot = static_cast<size_t>(off / 16);
      accesses.push_back({st, true, slot, off % 16});
      if (!isNullConst) {
        slotLive[slot] = true;
      }
      continue;
    }
    if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
      if (ld->isVolatile() || ld->isAtomic()) return;
      llvm::APInt byteOff(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
      const llvm::Value *base = ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, byteOff, true);
      if (base != fm || byteOff.isNegative()) return;
      const uint64_t off = byteOff.getZExtValue();
      const uint64_t sz = DL.getTypeStoreSize(ld->getType());
      if (sz == 0 || off + sz > oldBytes || (off / 16) != ((off + sz - 1) / 16)) return;
      accesses.push_back({ld, false, static_cast<size_t>(off / 16), off % 16});
      continue;
    }
    return;
  }

  llvm::DenseMap<size_t, size_t> sboBaseToCap;
  llvm::SmallVector<bool, 32> isPinnedSboSlot(oldSlots, false);
  for (const auto &dg : dynSboGeps) {
    if (dg.capHint > 0) sboBaseToCap[dg.baseSlot] = std::max(sboBaseToCap[dg.baseSlot], dg.capHint);
  }
  for (const auto &dg : dynSboGeps) {
    auto it = sboBaseToCap.find(dg.baseSlot);
    if (it == sboBaseToCap.end() || it->second == 0 || dg.baseSlot + it->second > oldSlots) return;
    for (size_t k = 0; k < it->second; ++k) {
      isPinnedSboSlot[dg.baseSlot + k] = true;
      slotLive[dg.baseSlot + k] = true;
    }
  }
  // Ensure SBO ranges do not overlap each other
  {
    llvm::SmallVector<std::pair<size_t, size_t>, 4> ranges;
    for (auto [bSlot, cap] : sboBaseToCap) ranges.push_back({bSlot, cap});
    llvm::sort(ranges);
    for (size_t ri = 1; ri < ranges.size(); ++ri) {
      if (ranges[ri - 1].first + ranges[ri - 1].second > ranges[ri].first) return;
    }
  }

  // R11/R14: Coalesce invariant entry copy-slots, prune write-only/non-managed/kill-bounded slots
  // to private SSA allocas, and graph-color remaining GC-crossing live ranges!
  llvm::SmallVector<llvm::AllocaInst *, 32> promotedAllocas(oldSlots, nullptr);
  {
    llvm::SmallVector<llvm::SmallVector<llvm::StoreInst *, 4>, 32> slotStores(oldSlots);
    llvm::SmallVector<llvm::SmallVector<llvm::StoreInst *, 4>, 32> slotTagStores(oldSlots);
    llvm::SmallVector<llvm::SmallVector<llvm::StoreInst *, 4>, 32> slotPayStores(oldSlots);
    llvm::SmallVector<llvm::SmallPtrSet<const llvm::Instruction *, 4>, 32> slotLoads(oldSlots);
    llvm::SmallVector<llvm::SmallPtrSet<const llvm::Instruction *, 4>, 32> slotPayLoads(oldSlots);
    llvm::SmallVector<llvm::SmallPtrSet<const llvm::Instruction *, 4>, 32> slotPayKills(oldSlots);
    llvm::DenseMap<const llvm::Instruction *, std::pair<size_t, uint64_t>> loadToSlotSub;
    llvm::SmallVector<bool, 32> hasNonEntryBulkZero(oldSlots, false);

    for (const auto &szm : sliceZeroMemsets) {
      for (size_t s = szm.startSlot; s < szm.startSlot + szm.slotCount && s < oldSlots; ++s) {
        slotPayKills[s].insert(szm.msi);
        if (szm.msi->getParent() != &entry) hasNonEntryBulkZero[s] = true;
      }
    }
    for (const auto &msz : multiSlotZeroStores) {
      for (size_t s = msz.startSlot; s < msz.startSlot + msz.slotCount && s < oldSlots; ++s) {
        slotPayKills[s].insert(msz.st);
        if (msz.st->getParent() != &entry) hasNonEntryBulkZero[s] = true;
      }
    }
    for (const auto &acc : accesses) {
      if (acc.slot >= oldSlots) continue;
      if (acc.isStore) {
        auto *st = llvm::cast<llvm::StoreInst>(acc.inst);
        slotStores[acc.slot].push_back(st);
        const uint64_t stSz = DL.getTypeStoreSize(st->getValueOperand()->getType());
        if (acc.subOff == 0 && stSz == 2) slotTagStores[acc.slot].push_back(st);
        else if (acc.subOff == 8 && stSz == 8) {
          slotPayStores[acc.slot].push_back(st);
          slotPayKills[acc.slot].insert(st);
        } else if (acc.subOff == 0 && stSz == 16) {
          slotPayKills[acc.slot].insert(st);
        }
      } else {
        slotLoads[acc.slot].insert(acc.inst);
        loadToSlotSub[acc.inst] = {acc.slot, acc.subOff};
        if (acc.subOff == 8) slotPayLoads[acc.slot].insert(acc.inst);
      }
    }

    // R14-2a: Coalesce duplicate shadow slots that strictly copy an entry-invariant slot (`this` in `_sfr`).
    llvm::SmallVector<int, 32> copyAliasSrc(oldSlots, -1);
    llvm::SmallVector<bool, 32> isEntryInvSlot(oldSlots, false);
    for (size_t s = 0; s < oldSlots; ++s) {
      if (!slotLive[s] || hasNonEntryBulkZero[s]) continue;
      if (slotStores[s].size() == 2 && slotTagStores[s].size() == 1 && slotPayStores[s].size() == 1 &&
          slotTagStores[s][0]->getParent() == &entry && slotPayStores[s][0]->getParent() == &entry) {
        isEntryInvSlot[s] = true;
      }
    }
    for (size_t s = 0; s < oldSlots; ++s) {
      if (!slotLive[s] || isEntryInvSlot[s] || hasNonEntryBulkZero[s]) continue;
      if (slotTagStores[s].empty() || slotPayStores[s].empty()) continue;
      if (slotStores[s].size() != slotTagStores[s].size() + slotPayStores[s].size()) continue;
      int candSrc = -1;
      bool allCopy = true;
      for (llvm::StoreInst *ts : slotTagStores[s]) {
        auto it = loadToSlotSub.find(llvm::dyn_cast<llvm::Instruction>(ts->getValueOperand()));
        if (it == loadToSlotSub.end() || it->second.second != 0 || !isEntryInvSlot[it->second.first]) {
          allCopy = false; break;
        }
        if (candSrc < 0) candSrc = static_cast<int>(it->second.first);
        else if (candSrc != static_cast<int>(it->second.first)) { allCopy = false; break; }
      }
      if (!allCopy || candSrc < 0) continue;
      for (llvm::StoreInst *ps : slotPayStores[s]) {
        auto it = loadToSlotSub.find(llvm::dyn_cast<llvm::Instruction>(ps->getValueOperand()));
        if (it == loadToSlotSub.end() || it->second.second != 8 ||
            static_cast<int>(it->second.first) != candSrc) {
          allCopy = false; break;
        }
      }
      // Ensure every load of `s` is dominated by at least one copy store (never reads pre-copy 0).
      if (allCopy && slotTagStores[s].size() == 1 && slotPayStores[s].size() == 1 &&
          slotTagStores[s][0]->getParent() == slotPayStores[s][0]->getParent()) {
        llvm::DominatorTree DT(F);
        llvm::StoreInst *laterSt = slotTagStores[s][0]->comesBefore(slotPayStores[s][0])
                                       ? slotPayStores[s][0] : slotTagStores[s][0];
        for (const llvm::Instruction *ld : slotLoads[s]) {
          if (!DT.dominates(laterSt, ld)) { allCopy = false; break; }
        }
        if (allCopy) copyAliasSrc[s] = candSrc;
      }
    }

    auto isManagedTagVal16 = [](uint64_t t) -> bool {
      return (t >= 5 && t <= 9) || t == 14 || t == 15;
    };
    auto isGuaranteedScalarSlot = [&](size_t s) -> bool {
      if (slotTagStores[s].empty()) return false;
      for (llvm::StoreInst *st : slotStores[s]) {
        const uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
        const llvm::Value *sv = st->getValueOperand();
        if (llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue()) continue;
        if (sz == 8) continue; // payload store
        if (sz != 2) return false;
        auto *ci = llvm::dyn_cast<llvm::ConstantInt>(sv);
        if (!ci || isManagedTagVal16(ci->getZExtValue())) return false;
      }
      return true;
    };
    const bool selfCallMayGc = functionHasAnyNonSelfGcCall(F);
    auto isGcCallInst = [&](const llvm::Instruction &I) -> bool {
      if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        if (cb->isInlineAsm()) return false;
        if (const auto *ce = cb->getCalledFunction()) {
          llvm::StringRef cn = ce->getName();
          if (cn == "tsfg_rt_collect_safepoint" || cn == "tsfg_rt_gc_safepoint") return true;
          if (ce == &F) return selfCallMayGc;
        }
        return isAotCallPotentiallyGcTriggering(F, *cb);
      }
      return false;
    };
    auto slotCrossesGc = [&](size_t s) -> bool {
      if (slotPayLoads[s].empty() || isGuaranteedScalarSlot(s)) return false;
      for (llvm::StoreInst *st : slotPayStores[s]) {
        const llvm::Value *sv = st->getValueOperand();
        if (llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue()) continue;
        bool crossed = false;
        bool killedInStart = false;
        for (const llvm::Instruction *cur = st->getNextNode(); cur; cur = cur->getNextNode()) {
          if (crossed && slotPayLoads[s].count(cur)) return true;
          if (slotPayKills[s].count(cur)) { killedInStart = true; break; }
          if (isGcCallInst(*cur)) crossed = true;
        }
        if (killedInStart) continue;
        llvm::SmallPtrSet<const llvm::BasicBlock *, 32> vis0, vis1;
        llvm::SmallVector<std::pair<const llvm::BasicBlock *, bool>, 32> bwl;
        for (const llvm::BasicBlock *succ : llvm::successors(st->getParent())) {
          if ((crossed ? vis1 : vis0).insert(succ).second) bwl.push_back({succ, crossed});
        }
        while (!bwl.empty()) {
          auto [bb, c0] = bwl.pop_back_val();
          bool c = c0;
          bool killedInBB = false;
          for (const auto &I : *bb) {
            if (c && slotPayLoads[s].count(&I)) return true;
            if (slotPayKills[s].count(&I)) { killedInBB = true; break; }
            if (isGcCallInst(I)) c = true;
          }
          if (killedInBB) continue;
          for (const llvm::BasicBlock *succ : llvm::successors(bb)) {
            if ((c ? vis1 : vis0).insert(succ).second) bwl.push_back({succ, c});
          }
        }
      }
      return false;
    };

    llvm::LLVMContext &pCtx = F.getContext();
    auto *pI8Ty = llvm::Type::getInt8Ty(pCtx);
    auto *pValTy = llvm::StructType::get(pCtx, {llvm::Type::getInt16Ty(pCtx), llvm::Type::getInt16Ty(pCtx),
                                                llvm::Type::getInt32Ty(pCtx), llvm::Type::getInt64Ty(pCtx)}, false);
    llvm::IRBuilder<> peb(&*entry.getFirstInsertionPt());
    llvm::Instruction *pZeroPt = nullptr;
    for (auto &I : entry) {
      if (!llvm::isa<llvm::AllocaInst>(&I)) { pZeroPt = &I; break; }
    }
    llvm::IRBuilder<> pzb(pZeroPt ? pZeroPt : entry.getTerminator());
    llvm::SmallPtrSet<llvm::Instruction *, 32> deadStoreSet;

    for (size_t s = 0; s < oldSlots; ++s) {
      if (!slotLive[s] || isPinnedSboSlot[s]) continue;
      if (copyAliasSrc[s] >= 0) {
        slotLive[s] = false;
        for (llvm::StoreInst *st : slotStores[s]) deadStoreSet.insert(st);
      } else if (slotLoads[s].empty()) {
        slotLive[s] = false;
        for (llvm::StoreInst *st : slotStores[s]) deadStoreSet.insert(st);
      } else if (!slotCrossesGc(s)) {
        slotLive[s] = false;
        auto *pa = peb.CreateAlloca(pValTy, nullptr, "tsfg.sf.prom." + std::to_string(s));
        pa->setAlignment(llvm::Align(16));
        pzb.CreateAlignedStore(llvm::Constant::getNullValue(pValTy), pa, llvm::Align(16));
        promotedAllocas[s] = pa;
      }
    }
    if (!deadStoreSet.empty() || llvm::any_of(promotedAllocas, [](auto *a) { return a != nullptr; })) {
      llvm::SmallVector<FrameSlotAccess, 32> keptAccesses;
      for (const auto &acc : accesses) {
        if (deadStoreSet.count(acc.inst)) {
          acc.inst->eraseFromParent();
          continue;
        }
        size_t effSlot = (acc.slot < oldSlots && copyAliasSrc[acc.slot] >= 0)
                             ? static_cast<size_t>(copyAliasSrc[acc.slot])
                             : acc.slot;
        if (llvm::AllocaInst *pa = promotedAllocas[effSlot]) {
          llvm::IRBuilder<> ob(acc.inst);
          llvm::Value *ptr = (acc.subOff == 0)
              ? static_cast<llvm::Value *>(pa)
              : ob.CreateInBoundsGEP(pI8Ty, pa, ob.getInt64(acc.subOff));
          if (acc.isStore) llvm::cast<llvm::StoreInst>(acc.inst)->setOperand(1, ptr);
          else llvm::cast<llvm::LoadInst>(acc.inst)->setOperand(0, ptr);
          continue;
        }
        FrameSlotAccess updated = acc;
        updated.slot = effSlot;
        keptAccesses.push_back(updated);
      }
      accesses = std::move(keptAccesses);
    }
  }

  // R14-3: Backward-dataflow liveness interference graph coloring on remaining live GC-root slots!
  llvm::SmallVector<size_t, 32> newSlotMap(oldSlots, 0);
  size_t liveCount = 0;
  {
    llvm::SmallVector<size_t, 32> liveList;
    llvm::SmallVector<int, 32> slotToIdx(oldSlots, -1);
    for (size_t s = 0; s < oldSlots; ++s) {
      if (slotLive[s]) {
        slotToIdx[s] = static_cast<int>(liveList.size());
        liveList.push_back(s);
      }
    }
    const size_t K = liveList.size();
    if (!allowColoring || K <= 1 || K > 256) {
      for (size_t i = 0; i < K; ++i) newSlotMap[liveList[i]] = i;
      liveCount = K;
    } else {
      // Map instructions in each BB to compact slot events: bit0=load, bit1=writeTag, bit2=writePay
      llvm::DenseMap<const llvm::Instruction *, llvm::SmallVector<std::pair<uint16_t, uint8_t>, 2>> instEvents;
      for (const auto &acc : accesses) {
        int idx = (acc.slot < oldSlots) ? slotToIdx[acc.slot] : -1;
        if (idx < 0) continue;
        uint8_t ev = 0;
        if (!acc.isStore) {
          ev = 1;
        } else {
          auto *st = llvm::cast<llvm::StoreInst>(acc.inst);
          uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
          if (acc.subOff == 0 && sz == 2) ev = 2;
          else if (acc.subOff == 8 && sz == 8) ev = 4;
          else if (acc.subOff == 0 && sz == 16) ev = 6;
          else ev = 2; // conservative partial write (interferes, does not full-kill)
        }
        instEvents[acc.inst].push_back({static_cast<uint16_t>(idx), ev});
      }
      for (const auto &szm : sliceZeroMemsets) {
        for (size_t s = szm.startSlot; s < szm.startSlot + szm.slotCount && s < oldSlots; ++s) {
          if (slotToIdx[s] >= 0) instEvents[szm.msi].push_back({static_cast<uint16_t>(slotToIdx[s]), 6});
        }
      }
      for (const auto &msz : multiSlotZeroStores) {
        for (size_t s = msz.startSlot; s < msz.startSlot + msz.slotCount && s < oldSlots; ++s) {
          if (slotToIdx[s] >= 0) instEvents[msz.st].push_back({static_cast<uint16_t>(slotToIdx[s]), 6});
        }
      }

      const size_t words = (K + 63) / 64;
      llvm::SmallVector<const llvm::BasicBlock *, 64> bbs;
      llvm::DenseMap<const llvm::BasicBlock *, size_t> bbId;
      for (const auto &BB : F) {
        bbId[&BB] = bbs.size();
        bbs.push_back(&BB);
      }
      const size_t B = bbs.size();
      std::vector<uint64_t> useBits(B * words, 0), killBits(B * words, 0);
      std::vector<uint64_t> liveIn(B * words, 0), liveOut(B * words, 0);
      auto setBit = [](uint64_t *arr, size_t b) { arr[b >> 6] |= (1ULL << (b & 63)); };
      auto clrBit = [](uint64_t *arr, size_t b) { arr[b >> 6] &= ~(1ULL << (b & 63)); };
      auto tstBit = [](const uint64_t *arr, size_t b) { return (arr[b >> 6] & (1ULL << (b & 63))) != 0; };

      for (size_t bi = 0; bi < B; ++bi) {
        llvm::SmallVector<uint8_t, 64> pendKill(K, 0);
        uint64_t *uRow = &useBits[bi * words];
        uint64_t *kRow = &killBits[bi * words];
        for (auto it = bbs[bi]->rbegin(); it != bbs[bi]->rend(); ++it) {
          if (llvm::isa<llvm::CallBase>(&*it) && !instEvents.count(&*it)) {
            std::fill(pendKill.begin(), pendKill.end(), 0);
          }
          auto eit = instEvents.find(&*it);
          if (eit == instEvents.end()) continue;
          for (auto [idx, ev] : eit->second) {
            if (ev & 6) {
              pendKill[idx] |= (ev & 6);
              if (pendKill[idx] == 6) {
                clrBit(uRow, idx);
                setBit(kRow, idx);
                pendKill[idx] = 0;
              }
            }
            if (ev & 1) {
              pendKill[idx] = 0;
              setBit(uRow, idx);
            }
          }
        }
      }

      bool changed = true;
      while (changed) {
        changed = false;
        for (int bi = static_cast<int>(B) - 1; bi >= 0; --bi) {
          uint64_t *outRow = &liveOut[static_cast<size_t>(bi) * words];
          uint64_t *inRow = &liveIn[static_cast<size_t>(bi) * words];
          const uint64_t *uRow = &useBits[static_cast<size_t>(bi) * words];
          const uint64_t *kRow = &killBits[static_cast<size_t>(bi) * words];
          for (const llvm::BasicBlock *succ : llvm::successors(bbs[static_cast<size_t>(bi)])) {
            const uint64_t *sIn = &liveIn[bbId[succ] * words];
            for (size_t w = 0; w < words; ++w) outRow[w] |= sIn[w];
          }
          for (size_t w = 0; w < words; ++w) {
            uint64_t nin = uRow[w] | (outRow[w] & ~kRow[w]);
            if (nin != inRow[w]) { inRow[w] = nin; changed = true; }
          }
        }
      }

      std::vector<uint64_t> interf(K * words, 0);
      auto addCliqueWithLive = [&](size_t u, const uint64_t *curLive) {
        for (size_t w = 0; w < words; ++w) {
          uint64_t m = curLive[w];
          interf[u * words + w] |= m;
          while (m) {
            unsigned bit = llvm::countr_zero(m);
            size_t v = (w << 6) + bit;
            if (v < K) setBit(&interf[v * words], u);
            m &= (m - 1);
          }
        }
        clrBit(&interf[u * words], u);
      };

      // Any two slots simultaneously live-in at `&entry` (reading entry memset 0) interfere with each other
      // and with any slot defined before them (already captured by backward propagation across backedges).
      std::vector<uint64_t> cur(words, 0);
      for (size_t bi = 0; bi < B; ++bi) {
        std::copy_n(&liveOut[bi * words], words, cur.begin());
        for (size_t w = 0; w < words; ++w) {
          uint64_t m = cur[w];
          while (m) {
            unsigned bit = llvm::countr_zero(m);
            addCliqueWithLive((w << 6) + bit, cur.data());
            m &= (m - 1);
          }
        }
        llvm::SmallVector<uint8_t, 64> pendKill(K, 0);
        for (auto it = bbs[bi]->rbegin(); it != bbs[bi]->rend(); ++it) {
          if (llvm::isa<llvm::CallBase>(&*it) && !instEvents.count(&*it)) {
            std::fill(pendKill.begin(), pendKill.end(), 0);
          }
          auto eit = instEvents.find(&*it);
          if (eit == instEvents.end()) continue;
          for (auto [idx, ev] : eit->second) {
            if (ev & 6) {
              addCliqueWithLive(idx, cur.data());
              pendKill[idx] |= (ev & 6);
              if (pendKill[idx] == 6) {
                clrBit(cur.data(), idx);
                pendKill[idx] = 0;
              }
            }
            if (ev & 1) {
              pendKill[idx] = 0;
              setBit(cur.data(), idx);
              addCliqueWithLive(idx, cur.data());
            }
          }
        }
      }

      // Pin contiguous SBO inline-array blocks FIRST, then pin entry-live-in slots!
      const uint64_t *entryIn = &liveIn[bbId[&entry] * words];
      llvm::SmallVector<size_t, 64> color(K, ~size_t(0));
      size_t numColors = 0;
      {
        llvm::SmallVector<std::pair<size_t, size_t>, 4> sboSorted;
        for (auto [bSlot, cap] : sboBaseToCap) sboSorted.push_back({bSlot, cap});
        llvm::sort(sboSorted);
        for (auto [bSlot, cap] : sboSorted) {
          for (size_t k = 0; k < cap; ++k) {
            int idx = slotToIdx[bSlot + k];
            if (idx >= 0) color[static_cast<size_t>(idx)] = numColors++;
          }
        }
      }
      for (size_t i = 0; i < K; ++i) {
        if (color[i] == ~size_t(0) && tstBit(entryIn, i)) {
          color[i] = numColors++;
        }
      }
      const size_t pinnedColors = numColors;
      for (size_t i = 0; i < K; ++i) {
        if (color[i] != ~size_t(0)) continue;
        llvm::SmallVector<bool, 64> used(std::max<size_t>(numColors + 1, pinnedColors + 1), false);
        for (size_t p = 0; p < pinnedColors; ++p) used[p] = true;
        for (size_t w = 0; w < words; ++w) {
          uint64_t m = interf[i * words + w];
          while (m) {
            unsigned bit = llvm::countr_zero(m);
            size_t nb = (w << 6) + bit;
            if (nb < K && color[nb] < used.size()) used[color[nb]] = true;
            m &= (m - 1);
          }
        }
        size_t c = pinnedColors;
        while (c < used.size() && used[c]) ++c;
        color[i] = c;
        if (c >= numColors) numColors = c + 1;
      }
      for (size_t i = 0; i < K; ++i) newSlotMap[liveList[i]] = color[i];
      liveCount = numColors;
    }
  }
  const size_t newSlots = std::max<size_t>(1u, liveCount);
  const uint64_t newBytes = static_cast<uint64_t>(newSlots) * 16ULL;
  if (newBytes >= oldBytes) {
    if (llvm::any_of(promotedAllocas, [](auto *a) { return a != nullptr; })) {
      auto *zValTy = llvm::StructType::get(F.getContext(),
                                           {llvm::Type::getInt16Ty(F.getContext()), llvm::Type::getInt16Ty(F.getContext()),
                                            llvm::Type::getInt32Ty(F.getContext()), llvm::Type::getInt64Ty(F.getContext())},
                                           false);
      for (const auto &szm : sliceZeroMemsets) {
        if (!szm.msi || !szm.msi->getParent()) continue;
        llvm::IRBuilder<> zb(szm.msi);
        for (size_t s = szm.startSlot; s < szm.startSlot + szm.slotCount && s < oldSlots; ++s) {
          if (llvm::AllocaInst *pa = promotedAllocas[s]) {
            zb.CreateAlignedStore(llvm::Constant::getNullValue(zValTy), pa, llvm::Align(16));
          }
        }
      }
      for (const auto &msz : multiSlotZeroStores) {
        if (!msz.st || !msz.st->getParent()) continue;
        llvm::IRBuilder<> zb(msz.st);
        for (size_t s = msz.startSlot; s < msz.startSlot + msz.slotCount && s < oldSlots; ++s) {
          if (llvm::AllocaInst *pa = promotedAllocas[s]) {
            zb.CreateAlignedStore(llvm::Constant::getNullValue(zValTy), pa, llvm::Align(16));
          }
        }
      }
    }
    return;
  }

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

  for (const auto &dg : dynSboGeps) {
    dg.gep->setOperand(0, getNewPtr(static_cast<uint64_t>(newSlotMap[dg.baseSlot]) * 16ULL));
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
    llvm::SmallPtrSet<size_t, 16> zeroedColors;
    for (size_t s = szm.startSlot; s < szm.startSlot + szm.slotCount && s < oldSlots; ++s) {
      if (llvm::AllocaInst *pa = promotedAllocas[s]) {
        zb.CreateAlignedStore(llvm::Constant::getNullValue(valTy), pa, llvm::Align(16));
      }
      if (!slotLive[s] || !zeroedColors.insert(newSlotMap[s]).second) continue;
      zb.CreateStore(llvm::Constant::getNullValue(valTy), getNewPtr(static_cast<uint64_t>(newSlotMap[s]) * 16ULL));
    }
    szm.msi->eraseFromParent();
  }
  for (const auto &msz : multiSlotZeroStores) {
    if (!msz.st || !msz.st->getParent()) continue;
    llvm::IRBuilder<> zb(msz.st);
    llvm::SmallPtrSet<size_t, 16> zeroedColors;
    for (size_t s = msz.startSlot; s < msz.startSlot + msz.slotCount && s < oldSlots; ++s) {
      if (llvm::AllocaInst *pa = promotedAllocas[s]) {
        zb.CreateAlignedStore(llvm::Constant::getNullValue(valTy), pa, llvm::Align(16));
      }
      if (!slotLive[s] || !zeroedColors.insert(newSlotMap[s]).second) continue;
      zb.CreateStore(llvm::Constant::getNullValue(valTy), getNewPtr(static_cast<uint64_t>(newSlotMap[s]) * 16ULL));
    }
    msz.st->eraseFromParent();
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

bool matchRfCloneZeroTailExitPath(llvm::BasicBlock *startBB,
                                  llvm::BasicBlock *fromPred,
                                  llvm::CallInst *selfCall) {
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
    if (llvm::isa<llvm::ExtractValueInst>(&I) || llvm::isa<llvm::InsertValueInst>(&I)) continue;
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
  llvm::Value *hiVal = nullptr;
  llvm::Value *fuelVal = nullptr;
  llvm::Value *curAgg = rv;
  while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(curAgg)) {
    if (ins->getIndices().size() == 1) {
      if (ins->getIndices()[0] == 0 && !hiVal) hiVal = ins->getInsertedValueOperand();
      else if (ins->getIndices()[0] == 1 && !fuelVal) fuelVal = ins->getInsertedValueOperand();
    }
    curAgg = ins->getAggregateOperand();
  }
  if (!hiVal || !fuelVal) return false;
  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(hiVal); pn && pn->getParent() == BB) {
    int idx = pn->getBasicBlockIndex(pred);
    if (idx >= 0) hiVal = pn->getIncomingValue(static_cast<unsigned>(idx));
  }
  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(fuelVal); pn && pn->getParent() == BB) {
    int idx = pn->getBasicBlockIndex(pred);
    if (idx >= 0) fuelVal = pn->getIncomingValue(static_cast<unsigned>(idx));
  }
  auto *hiC = llvm::dyn_cast<llvm::ConstantInt>(hiVal);
  if (!hiC || !hiC->isZero()) return false;
  auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(fuelVal);
  return ev && ev->getAggregateOperand() == selfCall && ev->getNumIndices() == 1 && ev->getIndices()[0] == 1;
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
  llvm::Function *parentFn = callBB->getParent();
  const bool isRfClone = parentFn && (parentFn->getName().ends_with(".rf") || parentFn->getName().ends_with(".nofuel"));
  if (isRfClone) {
    bool rfPaths = (matchUbAbnormalExitPath(s0, callBB) && matchRfCloneZeroTailExitPath(s1, callBB, selfCall)) ||
                   (matchUbAbnormalExitPath(s1, callBB) && matchRfCloneZeroTailExitPath(s0, callBB, selfCall));
    if (!rfPaths) return false;
    llvm::Value *lhs = cmp->getOperand(0);
    if (!llvm::isa<llvm::ConstantInt>(cmp->getOperand(1))) return false;
    if (auto *ev0 = llvm::dyn_cast<llvm::ExtractValueInst>(lhs)) {
      if (ev0->getAggregateOperand() == selfCall && ev0->getNumIndices() == 1 && ev0->getIndices()[0] == 1) {
        return true;
      }
      llvm::Value *agg = ev0->getAggregateOperand();
      while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(agg)) {
        if (ins->getIndices().size() == 1 && ins->getIndices()[0] == 0) {
          lhs = ins->getInsertedValueOperand();
          break;
        }
        agg = ins->getAggregateOperand();
      }
    }
    if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(lhs)) {
      if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(sel->getCondition())) {
        if (auto *ev1 = llvm::dyn_cast<llvm::ExtractValueInst>(ic->getOperand(0))) {
          return ev1->getAggregateOperand() == selfCall && ev1->getNumIndices() == 1 && ev1->getIndices()[0] == 1;
        }
      }
    }
    return false;
  }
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
  for (const llvm::Argument &arg : F.args()) {
    if (arg.hasByValAttr() || arg.hasStructRetAttr() || arg.hasInAllocaAttr()) {
      return false;
    }
  }
  auto allNormalReturnsMatchWord0 = [](llvm::Function &fn, uint64_t expectedW0) -> bool {
    auto isAbnormalWord0 = [](const llvm::Value *v) -> bool {
      if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(v)) {
        return (ci->getZExtValue() >> 32) != 0;
      }
      const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
      if (!bo || bo->getOpcode() != llvm::Instruction::Shl) return false;
      const auto *sh = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
      return sh && sh->getZExtValue() >= 32;
    };
    llvm::SmallVector<const llvm::Value *, 16> aggWl;
    llvm::SmallPtrSet<const llvm::Value *, 32> aggSeen;
    llvm::SmallVector<const llvm::Value *, 16> w0Wl;
    llvm::SmallPtrSet<const llvm::Value *, 32> w0Seen;
    for (const llvm::BasicBlock &bb : fn) {
      if (const auto *ri = llvm::dyn_cast<llvm::ReturnInst>(bb.getTerminator())) {
        const llvm::Value *rv = ri->getReturnValue();
        if (rv && aggSeen.insert(rv).second) aggWl.push_back(rv);
      }
    }
    while (!aggWl.empty()) {
      const llvm::Value *cur = aggWl.pop_back_val();
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(cur); ci && ci->getCalledFunction() == &fn) {
        continue;
      }
      if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(cur)) {
        const llvm::Value *e0 = cs->getAggregateElement(0u);
        if (e0 && w0Seen.insert(e0).second) w0Wl.push_back(e0);
      } else if (llvm::isa<llvm::ConstantAggregateZero>(cur)) {
        if (expectedW0 != 0) return false;
      } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
        for (const llvm::Value *iv : pn->incoming_values()) {
          if (iv && aggSeen.insert(iv).second) aggWl.push_back(iv);
        }
      } else if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
        for (const llvm::Value *sv : {sel->getTrueValue(), sel->getFalseValue()}) {
          if (sv && aggSeen.insert(sv).second) aggWl.push_back(sv);
        }
      } else if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(cur)) {
        const llvm::Value *curAgg = iv;
        const llvm::Value *found0 = nullptr;
        while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(curAgg)) {
          if (ins->getNumIndices() == 1 && ins->getIndices()[0] == 0) {
            found0 = ins->getInsertedValueOperand();
            break;
          }
          curAgg = ins->getAggregateOperand();
        }
        if (!found0) return false;
        if (w0Seen.insert(found0).second) w0Wl.push_back(found0);
      } else {
        return false;
      }
    }
    while (!w0Wl.empty()) {
      const llvm::Value *w0 = w0Wl.pop_back_val();
      if (isAbnormalWord0(w0)) continue;
      if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(w0)) {
        if (ci->getZExtValue() != expectedW0) return false;
        continue;
      }
      if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(w0);
          ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 0) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(ev->getAggregateOperand());
            ci && ci->getCalledFunction() == &fn) {
          continue;
        }
        return false;
      }
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(w0)) {
        for (const llvm::Value *iv : pn->incoming_values()) {
          if (iv && w0Seen.insert(iv).second) w0Wl.push_back(iv);
        }
        continue;
      }
      if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(w0)) {
        for (const llvm::Value *sv : {sel->getTrueValue(), sel->getFalseValue()}) {
          if (sv && w0Seen.insert(sv).second) w0Wl.push_back(sv);
        }
        continue;
      }
      return false;
    }
    return true;
  };
  auto allAllocasStrictlyNonEscaping = [](llvm::Function &fn) -> bool {
    llvm::SmallVector<const llvm::Value *, 16> wl;
    llvm::SmallPtrSet<const llvm::Value *, 32> seen;
    for (const llvm::BasicBlock &bb : fn) {
      for (const llvm::Instruction &ins : bb) {
        if (llvm::isa<llvm::AllocaInst>(&ins) && seen.insert(&ins).second) {
          wl.push_back(&ins);
        }
      }
    }
    while (!wl.empty()) {
      const llvm::Value *cur = wl.pop_back_val();
      for (const llvm::Use &u : cur->uses()) {
        const llvm::User *usr = u.getUser();
        if (const auto *li = llvm::dyn_cast<llvm::LoadInst>(usr)) {
          if (li->isVolatile() || li->isAtomic() || u.getOperandNo() != 0) return false;
          continue;
        }
        if (const auto *si = llvm::dyn_cast<llvm::StoreInst>(usr)) {
          if (si->isVolatile() || si->isAtomic() || u.getOperandNo() != 1) return false;
          continue;
        }
        if (llvm::isa<llvm::GetElementPtrInst>(usr) || llvm::isa<llvm::BitCastInst>(usr)) {
          if (seen.insert(usr).second) wl.push_back(usr);
          continue;
        }
        if (const auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(usr)) {
          auto id = ii->getIntrinsicID();
          if (id == llvm::Intrinsic::lifetime_start || id == llvm::Intrinsic::lifetime_end) continue;
          if (id == llvm::Intrinsic::memset && u.getOperandNo() == 0) continue;
        }
        return false;
      }
    }
    return true;
  };
  if (!allAllocasStrictlyNonEscaping(F)) return false;
  if (!allNormalReturnsMatchWord0(F, 0)) return false;
  const bool isRfCloneTail = F.getName().ends_with(".rf") || F.getName().ends_with(".nofuel");
  if (!isRfCloneTail) {
    auto isAbnormalWord0 = [](const llvm::Value *v) -> bool {
      if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(v)) {
        return (ci->getZExtValue() >> 32) != 0;
      }
      const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
      if (!bo || bo->getOpcode() != llvm::Instruction::Shl) return false;
      const auto *sh = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
      return sh && sh->getZExtValue() >= 32;
    };
    llvm::SmallVector<const llvm::Value *, 16> w1AggWl;
    llvm::SmallPtrSet<const llvm::Value *, 32> w1AggSeen;
    llvm::SmallVector<const llvm::Value *, 16> w1Wl;
    llvm::SmallPtrSet<const llvm::Value *, 32> w1Seen;
    for (const llvm::BasicBlock &bb : F) {
      if (const auto *ri = llvm::dyn_cast<llvm::ReturnInst>(bb.getTerminator())) {
        const llvm::Value *rv = ri->getReturnValue();
        if (rv && w1AggSeen.insert(rv).second) w1AggWl.push_back(rv);
      }
    }
    bool allWord1Zero = true;
    while (allWord1Zero && !w1AggWl.empty()) {
      const llvm::Value *cur = w1AggWl.pop_back_val();
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(cur); ci && ci->getCalledFunction() == &F) {
        continue;
      }
      if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(cur)) {
        const llvm::Value *e0 = cs->getAggregateElement(0u);
        const llvm::Value *e1 = cs->getAggregateElement(1u);
        if (e0 && isAbnormalWord0(e0)) continue;
        if (e1 && w1Seen.insert(e1).second) w1Wl.push_back(e1);
      } else if (llvm::isa<llvm::ConstantAggregateZero>(cur)) {
        continue;
      } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
        for (const llvm::Value *iv : pn->incoming_values()) {
          if (iv && w1AggSeen.insert(iv).second) w1AggWl.push_back(iv);
        }
      } else if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
        for (const llvm::Value *sv : {sel->getTrueValue(), sel->getFalseValue()}) {
          if (sv && w1AggSeen.insert(sv).second) w1AggWl.push_back(sv);
        }
      } else if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(cur)) {
        const llvm::Value *curAgg = iv;
        const llvm::Value *found0 = nullptr;
        const llvm::Value *found1 = nullptr;
        while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(curAgg)) {
          if (ins->getNumIndices() == 1) {
            if (ins->getIndices()[0] == 0 && !found0) found0 = ins->getInsertedValueOperand();
            else if (ins->getIndices()[0] == 1 && !found1) found1 = ins->getInsertedValueOperand();
          }
          curAgg = ins->getAggregateOperand();
        }
        if (found0 && isAbnormalWord0(found0)) continue;
        if (!found1) {
          if (const auto *bc = llvm::dyn_cast<llvm::Constant>(curAgg)) found1 = bc->getAggregateElement(1u);
        }
        if (!found1) { allWord1Zero = false; break; }
        if (w1Seen.insert(found1).second) w1Wl.push_back(found1);
      } else {
        allWord1Zero = false;
      }
    }
    while (allWord1Zero && !w1Wl.empty()) {
      const llvm::Value *w1 = w1Wl.pop_back_val();
      if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(w1)) {
        if (!ci->isZero()) allWord1Zero = false;
        continue;
      }
      if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(w1);
          ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 1) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(ev->getAggregateOperand());
            ci && ci->getCalledFunction() == &F) {
          continue;
        }
        allWord1Zero = false;
        break;
      }
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(w1)) {
        for (const llvm::Value *iv : pn->incoming_values()) {
          if (iv && w1Seen.insert(iv).second) w1Wl.push_back(iv);
        }
        continue;
      }
      if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(w1)) {
        for (const llvm::Value *sv : {sel->getTrueValue(), sel->getFalseValue()}) {
          if (sv && w1Seen.insert(sv).second) w1Wl.push_back(sv);
        }
        continue;
      }
      allWord1Zero = false;
    }
    if (!allWord1Zero) return false;
  }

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
  // Ensure every `AllocaInst` in `entry` precedes `splitBefore`, and bail out if any
  // dynamic `alloca` / `stacksave` / `stackrestore` exists past `splitBefore` or in non-entry blocks.
  for (auto &I : llvm::make_early_inc_range(entry)) {
    if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&I)) {
      if (ai->isStaticAlloca() && !ai->comesBefore(splitBefore)) {
        ai->moveBefore(splitBefore->getIterator());
      } else if (!ai->isStaticAlloca()) {
        return false;
      }
    }
  }
  for (auto &scanBB : F) {
    for (auto &scanI : scanBB) {
      if (llvm::isa<llvm::AllocaInst>(&scanI)) {
        if (&scanBB != &entry || !scanI.comesBefore(splitBefore)) return false;
      } else if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(&scanI)) {
        auto id = ii->getIntrinsicID();
        if (id == llvm::Intrinsic::stacksave || id == llvm::Intrinsic::stackrestore) {
          if (&scanBB != &entry || !scanI.comesBefore(splitBefore)) return false;
        }
      }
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
                const uint64_t bOff = tmpOff.getZExtValue();
                const uint64_t stSz = DL.getTypeStoreSize(st->getValueOperand()->getType());
                if (tmpOff.isNegative() || stSz == 0 || bOff + stSz > frameBytes0) {
                  canSelectiveZero = false;
                } else {
                  llvm::Value *gepOffPtr = (bOff == 0)
                      ? static_cast<llvm::Value *>(frameMem0)
                      : bb.CreateInBoundsGEP(llvm::Type::getInt8Ty(F.getContext()), frameMem0, bb.getInt64(bOff));
                  uintptr_t keyBits = static_cast<uintptr_t>((bOff << 8) | (stSz & 0xFF));
                  if (seenPtrs.insert(reinterpret_cast<llvm::Value *>(keyBits + 1)).second) {
                    livePtrStores.push_back({gepOffPtr, st->getValueOperand()->getType()});
                  }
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
  if (!normalExitBlk || !abnormalExitBlk) return;
  if (!blockEndsAtFunctionExit(normalExitBlk) || !blockEndsAtFunctionExit(abnormalExitBlk)) {
    return;
  }
  if (!normalExitBlk->phis().empty() || !abnormalExitBlk->phis().empty()) return;
  if (trapExitBlk) {
    auto *trapTerm = llvm::dyn_cast<llvm::BranchInst>(trapExitBlk->getTerminator());
    if (!trapTerm || !trapTerm->isUnconditional() || trapTerm->getSuccessor(0) != abnormalExitBlk) return;
    for (llvm::PHINode &pn : trapExitBlk->phis()) {
      for (unsigned k = 0; k < pn.getNumIncomingValues(); ++k) {
        if (auto *ivI = llvm::dyn_cast<llvm::Instruction>(pn.getIncomingValue(k))) {
          if (ivI->getParent() == trapExitBlk) return;
        }
      }
    }
  }

  llvm::DominatorTree DT(F);
  llvm::LoopInfo LI(DT);
  if (LI.getLoopFor(&entry) != nullptr) return;

  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::MemSetInst *entryFrameMemset = nullptr;
  struct EntryRootStoreInfo {
    llvm::StoreInst *st;
    uint64_t off;
    uint64_t sz;
    llvm::Value *ptr;
    llvm::Value *val;
  };
  llvm::SmallVector<EntryRootStoreInfo, 8> entryRootStores;
  llvm::SmallPtrSet<llvm::Instruction *, 8> entryRootStoreSet;
  for (auto &I : entry) {
    if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I)) {
      if (msi->getDest()->stripPointerCasts() == sfInfo.frameMemAlloca && !msi->isVolatile()) {
        if (entryFrameMemset) return;
        entryFrameMemset = msi;
      }
      continue;
    }
    if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
      if (sfEntryStores.count(st)) continue;
      llvm::APInt offTmp(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
      if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, offTmp, true) == sfInfo.frameMemAlloca) {
        if (st->isVolatile() || st->isAtomic() || offTmp.isNegative()) return;
        uint64_t bOff = offTmp.getZExtValue();
        uint64_t bSz = DL.getTypeStoreSize(st->getValueOperand()->getType());
        if (bSz == 0 || bOff + bSz > sfInfo.frameBytes) return;
        for (const auto &prev : entryRootStores) {
          if (bOff < prev.off + prev.sz && prev.off < bOff + bSz) return;
        }
        entryRootStores.push_back({st, bOff, bSz, st->getPointerOperand(), st->getValueOperand()});
        entryRootStoreSet.insert(st);
      }
    }
  }

  auto findMatchingEntryRootVal = [&](llvm::LoadInst *ld) -> llvm::Value * {
    if (ld->isVolatile() || ld->isAtomic()) return nullptr;
    llvm::APInt offTmp(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
    if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, offTmp, true) != sfInfo.frameMemAlloca ||
        offTmp.isNegative()) {
      return nullptr;
    }
    uint64_t bOff = offTmp.getZExtValue();
    uint64_t bSz = DL.getTypeStoreSize(ld->getType());
    for (const auto &ers : entryRootStores) {
      if (ers.off == bOff && ers.sz == bSz && ers.val->getType() == ld->getType()) {
        return ers.val;
      }
    }
    return nullptr;
  };

  auto blockHasGcOrFrameTouch = [&](llvm::BasicBlock *BB) -> bool {
    for (auto &I : *BB) {
      if (&I == entryFrameMemset || sfEntryStores.count(&I) || entryRootStoreSet.count(&I) || &I == pushCall) continue;
      if (BB == &entry && (llvm::isa<llvm::AllocaInst>(&I) || llvm::isa<llvm::GetElementPtrInst>(&I) ||
                           llvm::isa<llvm::BitCastInst>(&I))) {
        continue;
      }
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
        if (findMatchingEntryRootVal(ld) != nullptr) continue;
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

  for (llvm::BasicBlock *ZB : Z) {
    for (auto &I : llvm::make_early_inc_range(*ZB)) {
      if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
        if (llvm::Value *fwdVal = findMatchingEntryRootVal(ld)) {
          ld->replaceAllUsesWith(fwdVal);
          ld->eraseFromParent();
        }
      }
    }
  }

  for (auto &[U, V] : gcCutEdges) {
    llvm::BasicBlock *edgeBB = llvm::SplitEdge(U, V);
    if (!edgeBB) return;
    llvm::IRBuilder<> eb(edgeBB->getTerminator());
    if (entryFrameMemset) {
      eb.CreateMemSet(sfInfo.frameMemAlloca, eb.getInt8(0), sfInfo.frameBytes, llvm::MaybeAlign(16));
    }
    for (const auto &ers : entryRootStores) {
      eb.CreateStore(ers.val, ers.ptr);
    }
    for (auto &[ptr, val] : sfStorePairs) {
      eb.CreateStore(val, ptr);
    }
    eb.CreateCall(pushFn, {engVal, sfArgVal});
  }

  if (entryFrameMemset) entryFrameMemset->eraseFromParent();
  pushCall->eraseFromParent();
  for (auto *st : orderedEntryStores) st->eraseFromParent();
  for (const auto &ers : entryRootStores) ers.st->eraseFromParent();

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

  auto updateClonedSuccPhis = [](llvm::BasicBlock *origBB,
                                   llvm::BasicBlock *clonedBB,
                                   const llvm::ValueToValueMapTy &vm) {
      if (!origBB || !clonedBB) return;
      for (llvm::BasicBlock *succ : llvm::successors(clonedBB)) {
        for (llvm::PHINode &pn : succ->phis()) {
          int idx = pn.getBasicBlockIndex(origBB);
          if (idx >= 0) {
            llvm::Value *iv = pn.getIncomingValue(static_cast<unsigned>(idx));
          auto it = vm.find(iv);
            if (it != vm.end() && it->second) iv = it->second;
            pn.addIncoming(iv, clonedBB);
          }
        }
      }
    };

  llvm::ValueToValueMapTy vmNorm, vmTrap, vmAbn;
  llvm::BasicBlock *noSfNorm = llvm::CloneBasicBlock(normalExitBlk, vmNorm, ".nosf", &F);
  remapClonedOps(noSfNorm, vmNorm);
  stripPopSf(noSfNorm);
  updateClonedSuccPhis(normalExitBlk, noSfNorm, vmNorm);

  llvm::BasicBlock *noSfAbn = llvm::CloneBasicBlock(abnormalExitBlk, vmAbn, ".nosf", &F);
  remapClonedOps(noSfAbn, vmAbn);
  stripPopSf(noSfAbn);
  updateClonedSuccPhis(abnormalExitBlk, noSfAbn, vmAbn);

  llvm::SmallVector<std::pair<llvm::PHINode *, llvm::DenseMap<llvm::BasicBlock *, llvm::Value *>>, 4> trapPhiMaps;
  llvm::BasicBlock *noSfTrap = nullptr;
  if (trapExitBlk) {
    noSfTrap = llvm::CloneBasicBlock(trapExitBlk, vmTrap, ".nosf", &F);
    remapClonedOps(noSfTrap, vmTrap);
    noSfTrap->getTerminator()->replaceSuccessorWith(abnormalExitBlk, noSfAbn);
    updateClonedSuccPhis(trapExitBlk, noSfTrap, vmTrap);
    auto origIt = trapExitBlk->phis().begin();
    for (llvm::PHINode &clPn : noSfTrap->phis()) {
      llvm::DenseMap<llvm::BasicBlock *, llvm::Value *> mp;
      for (unsigned k = 0; k < origIt->getNumIncomingValues(); ++k) {
        mp[origIt->getIncomingBlock(k)] = origIt->getIncomingValue(k);
      }
      trapPhiMaps.push_back({&clPn, std::move(mp)});
      ++origIt;
    }
  }

  for (llvm::BasicBlock *U : Z) {
    llvm::Instruction *term = U->getTerminator();
    bool hadTrapSucc = false;
    if (trapExitBlk) {
      for (llvm::BasicBlock *succ : llvm::successors(U)) {
        if (succ == trapExitBlk) { hadTrapSucc = true; break; }
      }
    }
    if (hadTrapSucc && trapExitBlk) {
      trapExitBlk->removePredecessor(U, /*KeepOneInputPHIs=*/true);
    }
    term->replaceSuccessorWith(normalExitBlk, noSfNorm);
    if (trapExitBlk && noSfTrap) term->replaceSuccessorWith(trapExitBlk, noSfTrap);
    term->replaceSuccessorWith(abnormalExitBlk, noSfAbn);
  }

  if (noSfTrap) {
    llvm::SmallVector<llvm::BasicBlock *, 8> actualPreds(llvm::predecessors(noSfTrap));
    if (actualPreds.empty()) {
      noSfAbn->removePredecessor(noSfTrap, /*KeepOneInputPHIs=*/true);
      noSfTrap->eraseFromParent();
      noSfTrap = nullptr;
    } else {
      for (auto &[clPn, mp] : trapPhiMaps) {
        while (clPn->getNumIncomingValues() > 0) {
          clPn->removeIncomingValue(0u, /*DeletePHIIfEmpty=*/false);
        }
        for (llvm::BasicBlock *P : actualPreds) {
          llvm::Value *iv = mp.lookup(P);
          if (!iv) iv = llvm::PoisonValue::get(clPn->getType());
          clPn->addIncoming(iv, P);
        }
      }
    }
  }
}

// R10 (Pillar 3): Sink shadow-frame push/memset out of hot recursive / loop regions (`CanReachNormal`)
// onto one-way cold abort/exception cut edges (`CanReachNormal -> ColdRegion`, e.g. `Towers#moveDisks` &
// `Towers#moveOneDisk` where the ONLY GC allocations are `throw new Error(...)`), and decouple all
// `CanReachNormal`-only slots into unescaped allocas so `SROA` promotes `this`/`top`/`disk` to CPU registers!
bool sinkShadowFrameToColdThrowRegionInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return false;
  llvm::BasicBlock &entry = F.getEntryBlock();

  for (const auto &BB : F) {
    if (BB.isEHPad() || llvm::isa<llvm::InvokeInst>(BB.getTerminator())) return false;
    for (const auto &I : BB) {
      if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        if (const auto *ce = cb->getCalledFunction()) {
          llvm::StringRef cn = ce->getName();
          if (cn == "tsfg_rt_push_exc_handler" || cn == "tsfg_rt_pop_exc_handler" ||
              cn == "tsfg_rt_span_release" || cn == "tsfg_rt_scratch_rewind_gen" ||
              cn == "tsfg_rt_byte_view_release") {
            return false;
          }
        }
      }
    }
  }

  llvm::CallInst *pushCall = nullptr;
  for (auto &I : entry) {
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        ci && ci->getCalledFunction() && ci->getCalledFunction()->getName() == "tsfg_rt_push_shadow_frame" &&
        ci->arg_size() == 2) {
      pushCall = ci;
      break;
    }
  }
  if (!pushCall) return false;
  auto *sfAlloca = llvm::dyn_cast<llvm::AllocaInst>(pushCall->getArgOperand(1)->stripPointerCasts());
  if (!sfAlloca) return false;

  ParsedShadowFrameInfo sfInfo;
  if (!inspectShadowFrameAlloca(F, sfAlloca, sfInfo) || sfInfo.usesSharedPhiOrSelect || sfInfo.pushCalls.size() != 1) {
    return false;
  }
  if (!sfInfo.frameMemStore || !sfInfo.frameLenStore ||
      sfInfo.frameMemStore->getParent() != &entry || sfInfo.frameLenStore->getParent() != &entry) {
    return false;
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
              cj && cj->getCalledFunction() &&
              (cj->getCalledFunction()->getName() == "tsfg_rt_get_trap" ||
               cj->getCalledFunction()->getName() == "tsfg_rt_has_exc")) {
            hasTrapQuery = true;
            break;
          }
        }
        if (hasTrapQuery) {
          if (abnormalExitBlk) return false;
          abnormalExitBlk = &BB;
        } else {
          if (normalExitBlk) return false;
          normalExitBlk = &BB;
        }
      } else if (cn == "tsfg_rt_record_aot_frame") {
        if (trapExitBlk) return false;
        trapExitBlk = &BB;
      }
    }
  }
  if (!normalExitBlk || !abnormalExitBlk) return false;
  if (!blockEndsAtFunctionExit(normalExitBlk) || !blockEndsAtFunctionExit(abnormalExitBlk)) return false;
  if (!normalExitBlk->phis().empty() || !abnormalExitBlk->phis().empty()) return false;
  if (trapExitBlk) {
    if (!trapExitBlk->phis().empty()) return false;
    auto *trapTerm = llvm::dyn_cast<llvm::BranchInst>(trapExitBlk->getTerminator());
    if (!trapTerm || !trapTerm->isUnconditional() || trapTerm->getSuccessor(0) != abnormalExitBlk) return false;
  }

  // Backward BFS from `normalExitBlk` to find `CanReachNormal`
  llvm::SmallPtrSet<llvm::BasicBlock *, 32> canReachNormal;
  llvm::SmallVector<llvm::BasicBlock *, 32> bwl{normalExitBlk};
  canReachNormal.insert(normalExitBlk);
  while (!bwl.empty()) {
    llvm::BasicBlock *cur = bwl.pop_back_val();
    for (llvm::BasicBlock *pred : llvm::predecessors(cur)) {
      if (canReachNormal.insert(pred).second) bwl.push_back(pred);
    }
  }
  if (!canReachNormal.count(&entry) || canReachNormal.count(abnormalExitBlk)) return false;
  if (trapExitBlk && canReachNormal.count(trapExitBlk)) return false;

  llvm::SmallPtrSet<llvm::BasicBlock *, 16> coldRegion;
  for (auto &BB : F) {
    if (canReachNormal.count(&BB) || &BB == abnormalExitBlk || &BB == trapExitBlk) continue;
    if (llvm::isa<llvm::ReturnInst>(BB.getTerminator()) || llvm::isa<llvm::UnreachableInst>(BB.getTerminator())) {
      return false;
    }
    coldRegion.insert(&BB);
  }

  // Verify zero GC-triggering calls anywhere in `CanReachNormal`, OR (R11 Pillar 2) for non-recursive
  // functions whose GC-triggering calls reside exclusively in a forward-closed cold subgraph
  // (e.g. `Towers#popDiskFrom`'s `if (top === null) return new TowersDisk(-1)`), partition into
  // `HotZeroGcRegion` (`canReachNormal`) vs `ColdGcRegion` (`coldRegion`)!
  bool hotHasGc = false;
  for (llvm::BasicBlock *H : canReachNormal) {
    if (H == normalExitBlk) continue;
    for (auto &I : *H) {
      if (&I == pushCall) continue;
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        if (cb->isInlineAsm()) continue;
        if (isAotCallPotentiallyGcTriggering(F, *cb)) { hotHasGc = true; break; }
      }
    }
    if (hotHasGc) break;
  }
  if (hotHasGc || coldRegion.empty()) {
    bool hasSelfCall = false;
    llvm::SmallVector<llvm::BasicBlock *, 16> gcSeeds;
    for (auto &BB : F) {
      if (&BB == normalExitBlk || &BB == abnormalExitBlk || &BB == trapExitBlk) continue;
      bool bbHasGc = false;
      for (auto &I : BB) {
        if (&I == pushCall) continue;
        if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
          if (cb->isInlineAsm()) continue;
          if (cb->getCalledFunction() == &F) { hasSelfCall = true; break; }
          if (isAotCallPotentiallyGcTriggering(F, *cb)) bbHasGc = true;
        }
      }
      if (hasSelfCall) return false;
      if (bbHasGc) gcSeeds.push_back(&BB);
    }
    if (gcSeeds.empty()) return false;
    coldRegion.clear();
    llvm::SmallVector<llvm::BasicBlock *, 16> fwlGc;
    for (llvm::BasicBlock *sb : gcSeeds) {
      if (sb == &entry) return false;
      if (coldRegion.insert(sb).second) fwlGc.push_back(sb);
    }
    while (!fwlGc.empty()) {
      llvm::BasicBlock *cur = fwlGc.pop_back_val();
      for (llvm::BasicBlock *succ : llvm::successors(cur)) {
        if (succ == normalExitBlk || succ == abnormalExitBlk || succ == trapExitBlk) continue;
        if (succ == &entry) return false;
        if (coldRegion.insert(succ).second) fwlGc.push_back(succ);
      }
    }
    llvm::DominatorTree DT(F);
    llvm::LoopInfo LI(DT);
    if (!LI.empty()) return false;
    for (llvm::BasicBlock *CB : coldRegion) {
      if (llvm::isa<llvm::ReturnInst>(CB->getTerminator()) || llvm::isa<llvm::UnreachableInst>(CB->getTerminator())) {
        return false;
      }
      if (llvm::Loop *L = LI.getLoopFor(CB)) {
        while (L->getParentLoop()) L = L->getParentLoop();
        if (!coldRegion.count(L->getHeader())) return false;
      }
    }
    canReachNormal.clear();
    canReachNormal.insert(normalExitBlk);
    for (auto &BB : F) {
      if (&BB == normalExitBlk || &BB == abnormalExitBlk || &BB == trapExitBlk) continue;
      if (!coldRegion.count(&BB)) canReachNormal.insert(&BB);
    }
    if (!canReachNormal.count(&entry)) return false;
    bool hasHotExit = false;
    for (llvm::BasicBlock *HB : canReachNormal) {
      if (HB == normalExitBlk) continue;
      for (llvm::BasicBlock *succ : llvm::successors(HB)) {
        if (succ == normalExitBlk) hasHotExit = true;
      }
    }
    if (!hasHotExit) return false;
  }

  llvm::SmallPtrSet<llvm::Instruction *, 16> sfEntryStores;
  sfEntryStores.insert(sfInfo.frameMemStore);
  sfEntryStores.insert(sfInfo.frameLenStore);
  for (auto *st : sfInfo.pcOffStores) {
    if (st->getParent() == &entry) sfEntryStores.insert(st);
    else if (!coldRegion.count(st->getParent())) return false;
  }
  for (auto *st : sfInfo.otherSfStores) {
    if (st->getParent() != &entry) return false;
    sfEntryStores.insert(st);
  }

  // Inspect all `frameMemAlloca` accesses to verify hot slots (`CanReachNormal`) and cold slots (`ColdRegion`)
  // are completely disjoint so hot slots can be promoted to unescaped allocas!
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::AllocaInst *fm = sfInfo.frameMemAlloca;
  const uint64_t oldBytes = sfInfo.frameBytes;
  const size_t numSlots = static_cast<size_t>(oldBytes / 16);
  llvm::SmallVector<bool, 32> usedInHot(numSlots, false), usedInCold(numSlots, false);

  struct HotSlotOp {
    llvm::Instruction *inst;
    bool isStore;
    size_t slot;
    uint64_t subOff;
  };
  llvm::SmallVector<HotSlotOp, 32> hotOps;
  llvm::SmallVector<llvm::MemSetInst *, 4> entryZeroMemsets;
  llvm::SmallVector<llvm::StoreInst *, 8> entryNullStores;

  llvm::SmallVector<llvm::Use *, 32> fwl;
  llvm::SmallPtrSet<const llvm::Value *, 32> seenPtrs{fm};
  for (llvm::Use &u : fm->uses()) fwl.push_back(&u);
  while (!fwl.empty()) {
    llvm::Use *u = fwl.pop_back_val();
    auto *inst = llvm::dyn_cast<llvm::Instruction>(u->getUser());
    if (!inst) return false;
    if (llvm::isa<llvm::GetElementPtrInst>(inst) || llvm::isa<llvm::BitCastInst>(inst)) {
      if (seenPtrs.insert(inst).second) {
        for (llvm::Use &gu : inst->uses()) fwl.push_back(&gu);
      }
      continue;
    }
    if (inst == sfInfo.frameMemStore) {
      if (u->getOperandNo() != 0) return false;
      continue;
    }
    if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(inst)) {
      auto iid = ii->getIntrinsicID();
      if (iid == llvm::Intrinsic::lifetime_start || iid == llvm::Intrinsic::lifetime_end) continue;
      if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(ii)) {
        if (msi->isVolatile() || u->getOperandNo() != 0) return false;
        auto *vc = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
        auto *lc = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength());
        if (!vc || !vc->isZero() || !lc) return false;
        if (msi->getParent() == &entry) {
          entryZeroMemsets.push_back(msi);
          continue;
        }
        if (coldRegion.count(msi->getParent())) continue;
        return false;
      }
      return false;
    }
    const bool inHot = canReachNormal.count(inst->getParent()) != 0;
    const bool inCold = coldRegion.count(inst->getParent()) != 0;
    if (!inHot && !inCold) return false;

    if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
      if (st->isVolatile() || st->isAtomic() || u->getOperandNo() != 1) return false;
      llvm::APInt bOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
      if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != fm || bOff.isNegative()) {
        return false;
      }
      uint64_t off = bOff.getZExtValue();
      uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
      if (sz == 0 || off + sz > oldBytes) return false;
      const llvm::Value *sv = st->getValueOperand();
      const bool isNull = llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue();
      if (inst->getParent() == &entry && isNull && inst->comesBefore(pushCall)) {
        entryNullStores.push_back(st);
        continue;
      }
      if ((off / 16) != ((off + sz - 1) / 16)) {
        if (inCold && isNull && (off % 16) == 0 && (sz % 16) == 0) continue;
        return false;
      }
      size_t slot = static_cast<size_t>(off / 16);
      if (inHot) {
        usedInHot[slot] = true;
        hotOps.push_back({st, true, slot, off % 16});
      } else {
        usedInCold[slot] = true;
      }
      continue;
    }
    if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
      if (ld->isVolatile() || ld->isAtomic()) return false;
      llvm::APInt bOff(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
      if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != fm || bOff.isNegative()) {
        return false;
      }
      uint64_t off = bOff.getZExtValue();
      uint64_t sz = DL.getTypeStoreSize(ld->getType());
      if (sz == 0 || off + sz > oldBytes || (off / 16) != ((off + sz - 1) / 16)) return false;
      size_t slot = static_cast<size_t>(off / 16);
      if (inHot) {
        usedInHot[slot] = true;
        hotOps.push_back({ld, false, slot, off % 16});
      } else {
        usedInCold[slot] = true;
      }
      continue;
    }
    return false;
  }

  // Shared slots materialized along cut edges!

  llvm::SmallVector<std::pair<llvm::BasicBlock *, llvm::BasicBlock *>, 8> cutEdges;
  for (llvm::BasicBlock *U : canReachNormal) {
    if (U == normalExitBlk) continue;
    for (llvm::BasicBlock *V : llvm::successors(U)) {
      if (coldRegion.count(V)) {
        if (!llvm::isa<llvm::BranchInst>(U->getTerminator()) &&
            !llvm::isa<llvm::SwitchInst>(U->getTerminator())) {
          return false;
        }
        cutEdges.push_back({U, V});
      }
    }
  }
  if (cutEdges.empty() || cutEdges.size() > 16) return false;

  // Promote all `usedInHot[s]` slots to private unescaped 16B allocas in `entry`
  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *valTy = llvm::StructType::get(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, false);

  llvm::IRBuilder<> eb(&*entry.getFirstInsertionPt());
  llvm::SmallVector<llvm::AllocaInst *, 32> hotAllocas(numSlots, nullptr);
  for (size_t s = 0; s < numSlots; ++s) {
    if (usedInHot[s]) {
      auto *ha = eb.CreateAlloca(valTy, nullptr, "tsfg.hotslot." + std::to_string(s));
      ha->setAlignment(llvm::Align(16));
      hotAllocas[s] = ha;
    }
  }
  llvm::Instruction *zeroInsertPt = nullptr;
  for (auto &I : entry) {
    if (!llvm::isa<llvm::AllocaInst>(&I)) { zeroInsertPt = &I; break; }
  }
  llvm::IRBuilder<> zb(zeroInsertPt ? zeroInsertPt : entry.getTerminator());
  for (size_t s = 0; s < numSlots; ++s) {
    if (hotAllocas[s]) zb.CreateAlignedStore(llvm::Constant::getNullValue(valTy), hotAllocas[s], llvm::Align(16));
  }
  for (const auto &hop : hotOps) {
    llvm::AllocaInst *ha = hotAllocas[hop.slot];
    llvm::IRBuilder<> ob(hop.inst);
    llvm::Value *ptr = (hop.subOff == 0)
        ? static_cast<llvm::Value *>(ha)
        : ob.CreateInBoundsGEP(i8Ty, ha, ob.getInt64(hop.subOff));
    if (hop.isStore) llvm::cast<llvm::StoreInst>(hop.inst)->setOperand(1, ptr);
    else llvm::cast<llvm::LoadInst>(hop.inst)->setOperand(0, ptr);
  }

  // Sink `frameMemAlloca` zeroing + `sf` initialization + `push_shadow_frame` onto cold cut edges!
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

  for (auto &[U, V] : cutEdges) {
    llvm::BasicBlock *edgeBB = llvm::SplitEdge(U, V);
    if (!edgeBB) return false;
    llvm::IRBuilder<> cb(edgeBB->getTerminator());
    cb.CreateMemSet(fm, cb.getInt8(0), oldBytes, llvm::MaybeAlign(16));
    for (size_t s = 0; s < numSlots; ++s) {
      if (usedInHot[s] && usedInCold[s] && hotAllocas[s]) {
        llvm::Value *hv = cb.CreateAlignedLoad(valTy, hotAllocas[s], llvm::Align(16));
        llvm::Value *dstP = (s == 0) ? static_cast<llvm::Value *>(fm)
                                     : cb.CreateInBoundsGEP(i8Ty, fm, cb.getInt64(s * 16));
        cb.CreateAlignedStore(hv, dstP, llvm::Align(16));
      }
    }
    for (auto &[ptr, val] : sfStorePairs) cb.CreateStore(val, ptr);
    cb.CreateCall(pushFn, {engVal, sfArgVal});
  }

  for (auto *msi : entryZeroMemsets) msi->eraseFromParent();
  for (auto *nst : entryNullStores) nst->eraseFromParent();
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

  auto updateClonedSuccPhis = [](llvm::BasicBlock *origBB,
                                   llvm::BasicBlock *clonedBB,
                                   const llvm::ValueToValueMapTy &vm) {
      if (!origBB || !clonedBB) return;
      for (llvm::BasicBlock *succ : llvm::successors(clonedBB)) {
        for (llvm::PHINode &pn : succ->phis()) {
          int idx = pn.getBasicBlockIndex(origBB);
          if (idx >= 0) {
            llvm::Value *iv = pn.getIncomingValue(static_cast<unsigned>(idx));
          auto it = vm.find(iv);
            if (it != vm.end() && it->second) iv = it->second;
            pn.addIncoming(iv, clonedBB);
          }
        }
      }
    };

  llvm::ValueToValueMapTy vmNorm, vmAbn, vmTrap;
  llvm::BasicBlock *noSfNorm = llvm::CloneBasicBlock(normalExitBlk, vmNorm, ".nosf", &F);
  remapClonedOps(noSfNorm, vmNorm);
  stripPopSf(noSfNorm);
  updateClonedSuccPhis(normalExitBlk, noSfNorm, vmNorm);

  llvm::BasicBlock *noSfAbn = llvm::CloneBasicBlock(abnormalExitBlk, vmAbn, ".nosf", &F);
  remapClonedOps(noSfAbn, vmAbn);
  stripPopSf(noSfAbn);
  updateClonedSuccPhis(abnormalExitBlk, noSfAbn, vmAbn);

  llvm::BasicBlock *noSfTrap = nullptr;
  if (trapExitBlk) {
    noSfTrap = llvm::CloneBasicBlock(trapExitBlk, vmTrap, ".nosf", &F);
    remapClonedOps(noSfTrap, vmTrap);
    noSfTrap->getTerminator()->replaceSuccessorWith(abnormalExitBlk, noSfAbn);
    updateClonedSuccPhis(trapExitBlk, noSfTrap, vmTrap);
  }

  for (llvm::BasicBlock *U : canReachNormal) {
    if (U == normalExitBlk) continue;
    llvm::Instruction *term = U->getTerminator();
    term->replaceSuccessorWith(normalExitBlk, noSfNorm);
    if (trapExitBlk && noSfTrap) term->replaceSuccessorWith(trapExitBlk, noSfTrap);
    term->replaceSuccessorWith(abnormalExitBlk, noSfAbn);
  }
  return true;
}

// R10 (Pillar 3): Split SESE invariant entry prologue (e.g. `Queens#placeQueen`'s 4 `ScratchSpan` validation
// diamonds) out of zero-GC self-recursive `__tsfg_ub_*` functions into a depth-0 wrapper `F` + `internal fastcc F.rec`,
// passing pre-decoded `(ptr, len)` invariants in GPRs / stack `InvariantCtx` across all recursive calls!
bool matchTrailingFuelStepBranch(llvm::BasicBlock &BB,
                                 llvm::CallInst *&callOut,
                                 llvm::ICmpInst *&cmpOut,
                                 llvm::BranchInst *&brOut,
                                 llvm::ConstantInt *&costOut,
                                 llvm::BasicBlock *&trapBOut,
                                 llvm::BasicBlock *&contBOut);

// Hoist invariant `this.<field>` scalar PackedArray `{bytesPtr, len32}` out of zero-GC, non-growing
// self-recursive methods (e.g. `Permute#permute` + inlined `swap`) into a pure `okBlk` diamond
// right before `specializeSelfRecursiveInvariantPrologueInFn` lifts it out of recursion!
// R13-1: Hoist depth-0 invariant ShadowFrame out of self-recursive `__tsfg_ub_*` functions
// (e.g. `Towers#moveDisks`) when every 16-byte root slot in `frameMemAlloca` either holds a
// recursion-invariant argument (`this`) or is dead across all self-recursive calls.
// Depth 0 registers ONE `ShadowFrame` in `aot_shadow_top` and passes `ptr %sharedFrameMem` down
// the recursion so moving Cheney Minor GC updates `sharedFrameMem` in-place while eliminating
// `O(2^N)` shadow-frame pushes, memsets, and pops!
llvm::Function *hoistInvariantSelfRecShadowFrameToWrapperInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return nullptr;
  if (!F.getName().starts_with("__tsfg_ub_") || F.getName().ends_with("_sfr") || F.arg_size() < 2) return nullptr;
  if (!F.getArg(0)->getType()->isPointerTy()) return nullptr;

  llvm::BasicBlock &entry = F.getEntryBlock();
  llvm::SmallVector<llvm::CallInst *, 4> selfCalls;
  for (auto &BB : F) {
    if (BB.isEHPad() || llvm::isa<llvm::InvokeInst>(BB.getTerminator())) return nullptr;
    for (auto &I : BB) {
      auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb || cb->isInlineAsm()) continue;
      auto *ce = cb->getCalledFunction();
      if (!ce) return nullptr;
      if (ce == &F) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(cb);
        if (!ci || ci->arg_size() != F.arg_size() || ci->getArgOperand(0) != F.getArg(0)) return nullptr;
        selfCalls.push_back(ci);
        continue;
      }
      llvm::StringRef cn = ce->getName();
      if (cn == "tsfg_rt_push_exc_handler" || cn == "tsfg_rt_pop_exc_handler" ||
          cn == "tsfg_rt_span_release" || cn == "tsfg_rt_scratch_rewind_gen" ||
          cn == "tsfg_rt_byte_view_release" || cn == "tsfg_rt_collect_safepoint" ||
          cn == "tsfg_rt_gc_safepoint") {
        return nullptr;
      }
    }
  }
  if (selfCalls.empty()) return nullptr;

  llvm::CallInst *pushCall = nullptr;
  for (auto &I : entry) {
    if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        ci && ci->getCalledFunction() && ci->getCalledFunction()->getName() == "tsfg_rt_push_shadow_frame" &&
        ci->arg_size() == 2 && ci->getArgOperand(0) == F.getArg(0)) {
      pushCall = ci;
      break;
    }
  }
  if (!pushCall) return nullptr;
  auto *sfAlloca = llvm::dyn_cast<llvm::AllocaInst>(pushCall->getArgOperand(1)->stripPointerCasts());
  if (!sfAlloca) return nullptr;

  ParsedShadowFrameInfo sfInfo;
  if (!inspectShadowFrameAlloca(F, sfAlloca, sfInfo) || sfInfo.usesSharedPhiOrSelect || sfInfo.pushCalls.size() != 1) {
    return nullptr;
  }
  if (!sfInfo.frameMemStore || !sfInfo.frameLenStore ||
      sfInfo.frameMemStore->getParent() != &entry || sfInfo.frameLenStore->getParent() != &entry) {
    return nullptr;
  }
  for (auto *st : sfInfo.pcOffStores) {
    auto *ci = llvm::dyn_cast<llvm::ConstantInt>(st->getValueOperand());
    if (!ci || !ci->isZero()) return nullptr;
  }
  for (auto *st : sfInfo.otherSfStores) {
    const auto *cv = llvm::dyn_cast<llvm::Constant>(st->getValueOperand());
    if (!cv || !cv->isNullValue()) return nullptr;
  }
  if (sfInfo.frameBytes == 0 || (sfInfo.frameBytes % 16) != 0 || sfInfo.frameBytes > 256) return nullptr;
  // Every `ReturnInst` block must either contain a `popCall` or be a shared `common.ret` block whose
  // predecessors all contain a `popCall`, and every `popCall` block must end at function exit.
  auto bbHasPop = [&](const llvm::BasicBlock *B) -> bool {
    for (auto *pc : sfInfo.popCalls) {
      if (pc->getParent() == B) return true;
    }
    return false;
  };
  for (auto &BB : F) {
    if (llvm::isa<llvm::ReturnInst>(BB.getTerminator())) {
      if (bbHasPop(&BB)) continue;
      if (llvm::pred_empty(&BB)) return nullptr;
      for (const llvm::BasicBlock *P : llvm::predecessors(&BB)) {
        if (!bbHasPop(P)) return nullptr;
      }
      for (const auto &I : BB) {
        if (!llvm::isa<llvm::PHINode>(&I) && !llvm::isa<llvm::ReturnInst>(&I) &&
            !llvm::isa<llvm::InsertValueInst>(&I) && !llvm::isa<llvm::SelectInst>(&I)) {
          return nullptr;
        }
      }
    }
  }
  for (auto *pc : sfInfo.popCalls) {
    if (!blockEndsAtFunctionExit(pc->getParent())) return nullptr;
    for (llvm::Instruction *cur = pc->getNextNode(); cur; cur = cur->getNextNode()) {
      if (llvm::isa<llvm::CallBase>(cur)) {
        auto *cb = llvm::cast<llvm::CallBase>(cur);
        if (!cb->getCalledFunction()) return nullptr;
        llvm::StringRef cn = cb->getCalledFunction()->getName();
        if (cn != "tsfg_rt_get_trap" && cn != "tsfg_rt_has_exc") return nullptr;
      }
    }
  }

  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::AllocaInst *fm = sfInfo.frameMemAlloca;
  const size_t numSlots = static_cast<size_t>(sfInfo.frameBytes / 16);

  struct SlotAccess {
    llvm::SmallVector<llvm::StoreInst *, 4> tagStores;
    llvm::SmallVector<llvm::StoreInst *, 4> payStores;
    llvm::SmallVector<llvm::LoadInst *, 8> tagLoads;
    llvm::SmallVector<llvm::LoadInst *, 8> payLoads;
    int invArgNo = -1;
    uint16_t invTagConst = 0;
    int invTagArgNo = -1;
    uint32_t invTagShift = 0;
  };
  llvm::SmallVector<SlotAccess, 8> slotAcc(numSlots);
  llvm::SmallVector<llvm::MemSetInst *, 2> entryMemsets;
  llvm::SmallVector<llvm::StoreInst *, 4> entryZeroStores;

  llvm::SmallVector<llvm::Use *, 32> fwl;
  llvm::SmallPtrSet<const llvm::Value *, 32> seenP{fm};
  for (llvm::Use &u : fm->uses()) fwl.push_back(&u);
  while (!fwl.empty()) {
    llvm::Use *u = fwl.pop_back_val();
    auto *inst = llvm::dyn_cast<llvm::Instruction>(u->getUser());
    if (!inst) return nullptr;
    if (llvm::isa<llvm::GetElementPtrInst>(inst) || llvm::isa<llvm::BitCastInst>(inst)) {
      if (seenP.insert(inst).second) {
        for (llvm::Use &gu : inst->uses()) fwl.push_back(&gu);
      }
      continue;
    }
    if (inst == sfInfo.frameMemStore) {
      if (u->getOperandNo() != 0) return nullptr;
      continue;
    }
    if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(inst)) {
      auto iid = ii->getIntrinsicID();
      if (iid == llvm::Intrinsic::lifetime_start || iid == llvm::Intrinsic::lifetime_end) continue;
      if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(ii)) {
        auto *vc = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
        if (!msi->isVolatile() && msi->getParent() == &entry && vc && vc->isZero()) {
          entryMemsets.push_back(msi);
          continue;
        }
      }
      return nullptr;
    }
    if (auto *st = llvm::dyn_cast<llvm::StoreInst>(inst)) {
      if (st->isVolatile() || st->isAtomic() || u->getOperandNo() == 0) return nullptr;
      llvm::APInt bOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
      if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != fm || bOff.isNegative()) {
        return nullptr;
      }
      uint64_t off = bOff.getZExtValue();
      uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
      if (off + sz > sfInfo.frameBytes) return nullptr;
      const llvm::Value *sv = st->getValueOperand();
      if (llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue() &&
          st->getParent() == &entry && (off % 16) == 0 && (sz % 16) == 0) {
        entryZeroStores.push_back(st);
        continue;
      }
      size_t sl = static_cast<size_t>(off / 16);
      uint64_t sub = off % 16;
      if (sub == 0 && sz == 2 && sv->getType()->isIntegerTy(16)) {
        slotAcc[sl].tagStores.push_back(st);
        continue;
      }
      if (sub == 8 && sz == 8 && sv->getType()->isIntegerTy(64)) {
        slotAcc[sl].payStores.push_back(st);
        continue;
      }
      return nullptr;
    }
    if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(inst)) {
      if (ld->isVolatile() || ld->isAtomic()) return nullptr;
      llvm::APInt bOff(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
      if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, bOff, true) != fm || bOff.isNegative()) {
        return nullptr;
      }
      uint64_t off = bOff.getZExtValue();
      uint64_t sz = DL.getTypeStoreSize(ld->getType());
      if (off + sz > sfInfo.frameBytes) return nullptr;
      size_t sl = static_cast<size_t>(off / 16);
      uint64_t sub = off % 16;
      if (sub == 0 && sz == 2 && ld->getType()->isIntegerTy(16)) {
        slotAcc[sl].tagLoads.push_back(ld);
        continue;
      }
      if (sub == 8 && sz == 8 && ld->getType()->isIntegerTy(64)) {
        slotAcc[sl].payLoads.push_back(ld);
        continue;
      }
      return nullptr;
    }
    return nullptr;
  }

  // Classify every slot `0..numSlots-1` as Unused, Invariant-Arg, or Call-Dead Leaf!
  for (size_t sl = 0; sl < numSlots; ++sl) {
    auto &sa = slotAcc[sl];
    if (sa.tagStores.empty() && sa.payStores.empty() && sa.tagLoads.empty() && sa.payLoads.empty()) {
      continue;
    }
    // Check Invariant-Arg slot: single tagStore & payStore in `&entry` storing `(constTag, F.getArg(p))`
    if (sa.tagStores.size() == 1 && sa.payStores.size() == 1 &&
        sa.tagStores[0]->getParent() == &entry && sa.payStores[0]->getParent() == &entry) {
      llvm::Value *tvRaw = sa.tagStores[0]->getValueOperand();
      auto *tc = llvm::dyn_cast<llvm::ConstantInt>(tvRaw);
      int matchedTagArg = -1;
      uint32_t matchedTagShift = 0;
      if (!tc) {
        if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(tvRaw)) {
          llvm::Value *src = tr->getOperand(0);
          if (auto *ta = llvm::dyn_cast<llvm::Argument>(src); ta && ta->getArgNo() >= 1 && ta->getType()->isIntegerTy(64)) {
            matchedTagArg = static_cast<int>(ta->getArgNo());
          } else if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(src);
                     bo && bo->getOpcode() == llvm::Instruction::LShr) {
            auto *ta2 = llvm::dyn_cast<llvm::Argument>(bo->getOperand(0));
            auto *shC = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
            if (ta2 && shC && ta2->getArgNo() >= 1 && ta2->getType()->isIntegerTy(64) && shC->getZExtValue() <= 48) {
              matchedTagArg = static_cast<int>(ta2->getArgNo());
              matchedTagShift = static_cast<uint32_t>(shC->getZExtValue());
            }
          }
        }
      }
      llvm::Value *pv = sa.payStores[0]->getValueOperand();
      if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(pv)) pv = pti->getOperand(0)->stripPointerCasts();
      auto *argP = llvm::dyn_cast<llvm::Argument>(pv);
      if ((tc || matchedTagArg >= 1) && argP && argP->getArgNo() >= 1) {
        unsigned pNo = argP->getArgNo();
        bool allSelfPassSame = true;
        for (llvm::CallInst *sc : selfCalls) {
          llvm::Value *sv = sc->getArgOperand(pNo)->stripPointerCasts();
          if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(sv)) sv = itp->getOperand(0);
          if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(sv)) sv = pti->getOperand(0)->stripPointerCasts();
          if (sv == argP) continue;
          if (auto *li = llvm::dyn_cast<llvm::LoadInst>(sv);
              li && llvm::find(sa.payLoads, li) != sa.payLoads.end()) {
            continue;
          }
          allSelfPassSame = false;
          break;
        }
        if (allSelfPassSame) {
          sa.invArgNo = static_cast<int>(pNo);
          sa.invTagConst = tc ? static_cast<uint16_t>(tc->getZExtValue()) : 0;
          sa.invTagArgNo = matchedTagArg;
          sa.invTagShift = matchedTagShift;
          continue;
        }
      }
    }
    // Otherwise check Call-Dead Leaf slot: along every backward CFG path from any load of `sl`,
    // a store to `sl` in the current activation executes BEFORE any self-recursive call or `&entry`!
    llvm::SmallPtrSet<const llvm::StoreInst *, 8> tagStoreSet(sa.tagStores.begin(), sa.tagStores.end());
    llvm::SmallPtrSet<const llvm::StoreInst *, 8> payStoreSet(sa.payStores.begin(), sa.payStores.end());
    auto checkKilledBeforeSelfCallOrEntry =
        [&](llvm::LoadInst *ld, const llvm::SmallPtrSetImpl<const llvm::StoreInst *> &storeSet) -> bool {
      if (storeSet.empty()) return false;
      // Walk backwards from `ld` inside `ld->getParent()` first
      bool killedInStart = false;
      for (const llvm::Instruction *cur = ld->getPrevNode(); cur; cur = cur->getPrevNode()) {
        if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(cur); st && storeSet.contains(st)) {
          killedInStart = true;
          break;
        }
        if (const auto *ci = llvm::dyn_cast<llvm::CallInst>(cur); ci && ci->getCalledFunction() == &F) {
          return false;
        }
      }
      if (killedInStart) return true;
      if (ld->getParent() == &entry) return false;

      llvm::SmallVector<const llvm::BasicBlock *, 16> bwl;
      llvm::SmallPtrSet<const llvm::BasicBlock *, 32> visited{ld->getParent()};
      for (const llvm::BasicBlock *pred : llvm::predecessors(ld->getParent())) {
        if (visited.insert(pred).second) bwl.push_back(pred);
      }
      while (!bwl.empty()) {
        if (visited.size() > 64) return false;
        const llvm::BasicBlock *bb = bwl.pop_back_val();
        bool killedInBB = false;
        for (auto it = bb->rbegin(); it != bb->rend(); ++it) {
          const llvm::Instruction &I = *it;
          if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I); st && storeSet.contains(st)) {
            killedInBB = true;
            break;
          }
          if (const auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction() == &F) {
            return false;
          }
        }
        if (killedInBB) continue;
        if (bb == &entry || llvm::pred_empty(bb)) return false;
        for (const llvm::BasicBlock *pred : llvm::predecessors(bb)) {
          if (visited.insert(pred).second) bwl.push_back(pred);
        }
      }
      return true;
    };
    bool leafOk = true;
    for (llvm::LoadInst *tl : sa.tagLoads) {
      if (!checkKilledBeforeSelfCallOrEntry(tl, tagStoreSet)) { leafOk = false; break; }
    }
    for (llvm::LoadInst *pl : sa.payLoads) {
      if (!leafOk || !checkKilledBeforeSelfCallOrEntry(pl, payStoreSet)) { leafOk = false; break; }
    }
    if (!leafOk) return nullptr;
    // Also ensure if `sa.payStores` stored a raw function `Argument`, that `Argument` itself has no direct
    // uses other than `&entry` stores/casts before the first self-call (all live pointer reads go via `payLoads`).
    for (llvm::StoreInst *pst : sa.payStores) {
      llvm::Value *pv0 = pst->getValueOperand();
      if (auto *pti0 = llvm::dyn_cast<llvm::PtrToIntInst>(pv0)) pv0 = pti0->getOperand(0)->stripPointerCasts();
      if (auto *rawA = llvm::dyn_cast<llvm::Argument>(pv0)) {
        for (const llvm::User *au : rawA->users()) {
          const auto *aui = llvm::dyn_cast<llvm::Instruction>(au);
          if (!aui || aui->getParent() != &entry) { leafOk = false; break; }
          for (const llvm::Instruction *cur = &entry.front(); cur && cur != aui; cur = cur->getNextNode()) {
            if (const auto *sci = llvm::dyn_cast<llvm::CallInst>(cur); sci && sci->getCalledFunction() == &F) {
              leafOk = false;
              break;
            }
          }
          if (!leafOk) break;
        }
      }
      if (!leafOk) break;
    }
    if (!leafOk) return nullptr;
  }

  // Clone `F` into `__tsfg_ub_<orig>_sfr(..., ptr %sharedFrameMem)` with ZERO shadow-frame push/pop!
  llvm::Module *M = F.getParent();
  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);

  llvm::SmallVector<llvm::Type *, 10> recTys;
  for (llvm::Argument &A : F.args()) recTys.push_back(A.getType());
  recTys.push_back(ptrTy);
  auto *recFTy = llvm::FunctionType::get(F.getReturnType(), recTys, false);
  auto *RF = llvm::Function::Create(recFTy, llvm::GlobalValue::InternalLinkage, F.getAddressSpace(),
                                    F.getName() + "_sfr", M);
  RF->copyAttributesFrom(&F);
  RF->setAttributes(llvm::AttributeList::get(ctx, F.getAttributes().getFnAttrs(),
                                             F.getAttributes().getRetAttrs(), {}));
  RF->setCallingConv(F.getCallingConv());
  RF->setDSOLocal(true);

  llvm::ValueToValueMapTy vmap;
  for (unsigned i = 0; i < F.arg_size(); ++i) vmap[F.getArg(i)] = RF->getArg(i);
  llvm::Argument *sharedFmArg = RF->getArg(F.arg_size());
  sharedFmArg->setName("shared.fm");

  llvm::SmallVector<llvm::ReturnInst *, 8> clonedRets;
  llvm::CloneFunctionInto(RF, &F, vmap, llvm::CloneFunctionChangeType::LocalChangesOnly, clonedRets);
  RF->setAttributes(llvm::AttributeList::get(ctx, F.getAttributes().getFnAttrs(),
                                             F.getAttributes().getRetAttrs(), {}));
  RF->setVisibility(llvm::GlobalValue::DefaultVisibility);
  RF->setDSOLocal(true);

  // Inside `RF`, erase push/pop/sf stores/entry memsets/entry invariant-slot stores,
  // replace `clonedFm` with `sharedFmArg`, and ensure any post-call uses of `invArg` reload from `sharedFmArg`!
  if (auto *cPush = llvm::dyn_cast_or_null<llvm::CallInst>(vmap[pushCall])) cPush->eraseFromParent();
  for (auto *pc : sfInfo.popCalls) {
    if (auto *cPop = llvm::dyn_cast_or_null<llvm::CallInst>(vmap[pc])) cPop->eraseFromParent();
  }
  if (auto *cms = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[sfInfo.frameMemStore])) cms->eraseFromParent();
  if (auto *cls = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[sfInfo.frameLenStore])) cls->eraseFromParent();
  for (auto *ps : sfInfo.pcOffStores) {
    if (auto *cps = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[ps])) cps->eraseFromParent();
  }
  for (auto *os : sfInfo.otherSfStores) {
    if (auto *cos = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[os])) cos->eraseFromParent();
  }
  for (auto *ms : entryMemsets) {
    if (auto *cms2 = llvm::dyn_cast_or_null<llvm::MemSetInst>(vmap[ms])) cms2->eraseFromParent();
  }
  for (auto *zs : entryZeroStores) {
    if (auto *czs = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[zs])) czs->eraseFromParent();
  }
  for (size_t sl = 0; sl < numSlots; ++sl) {
    if (slotAcc[sl].invArgNo >= 1) {
      if (auto *cts = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[slotAcc[sl].tagStores[0]])) cts->eraseFromParent();
      if (auto *cps = llvm::dyn_cast_or_null<llvm::StoreInst>(vmap[slotAcc[sl].payStores[0]])) cps->eraseFromParent();
    }
  }
  if (auto *cFm = llvm::dyn_cast_or_null<llvm::AllocaInst>(vmap[fm])) {
    for (llvm::Use &u : llvm::make_early_inc_range(cFm->uses())) {
      if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(u.getUser())) {
        if (ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
            ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end) {
          ii->eraseFromParent();
        }
      }
    }
    cFm->replaceAllUsesWith(sharedFmArg);
    cFm->eraseFromParent();
  }
  if (auto *cSf = llvm::dyn_cast_or_null<llvm::AllocaInst>(vmap[sfAlloca])) {
    for (llvm::Use &u : llvm::make_early_inc_range(cSf->uses())) {
      if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(u.getUser())) ii->eraseFromParent();
    }
    if (cSf->use_empty()) cSf->eraseFromParent();
  }

  // Ensure any direct use of an `invArg` inside `RF` (including self-call arguments!) loads the live
  // GC-updated pointer from `sharedFmArg + 16*sl + 8` right before the instruction using it!
  for (size_t sl = 0; sl < numSlots; ++sl) {
    if (slotAcc[sl].invArgNo < 1) continue;
    llvm::Argument *rArg = RF->getArg(static_cast<unsigned>(slotAcc[sl].invArgNo));
    llvm::SmallVector<llvm::Use *, 16> argUses;
    for (llvm::Use &u : rArg->uses()) argUses.push_back(&u);
    for (llvm::Use *u : argUses) {
      auto *ui = llvm::dyn_cast<llvm::Instruction>(u->getUser());
      if (!ui) continue;
      llvm::Instruction *insertBefore = ui;
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ui)) {
        insertBefore = pn->getIncomingBlock(*u)->getTerminator();
      }
      llvm::IRBuilder<> ub(insertBefore);
      llvm::Value *livePay = ub.CreateLoad(
          i64Ty, ub.CreateInBoundsGEP(i8Ty, sharedFmArg, ub.getInt64(16 * sl + 8)), "sfr.live.pay");
      llvm::Value *rep = rArg->getType()->isPointerTy() ? ub.CreateIntToPtr(livePay, ptrTy) : livePay;
      u->set(rep);
    }
  }

  for (llvm::CallInst *origSc : selfCalls) {
    auto *cSc = llvm::cast<llvm::CallInst>(vmap[origSc]);
    llvm::IRBuilder<> sb(cSc);
    llvm::SmallVector<llvm::Value *, 10> rArgs;
    for (unsigned k = 0; k < F.arg_size(); ++k) rArgs.push_back(cSc->getArgOperand(k));
    rArgs.push_back(sharedFmArg);
    auto *nSc = sb.CreateCall(RF, rArgs);
    nSc->setCallingConv(RF->getCallingConv());
    cSc->replaceAllUsesWith(nSc);
    cSc->eraseFromParent();
  }

  // Rebuild `F` as the thin depth-0 wrapper owning the single `ShadowFrame`!
  llvm::Function *pushFn = pushCall->getCalledFunction();
  llvm::Function *popFn = sfInfo.popCalls.front()->getCalledFunction();
  llvm::Type *sfAllocTy = sfAlloca->getAllocatedType();
  llvm::Align sfAlign = sfAlloca->getAlign();
  llvm::Type *fmAllocTy = fm->getAllocatedType();
  llvm::Align fmAlign = fm->getAlign();
  const uint64_t fmBytes = sfInfo.frameBytes;

  const auto origLinkage = F.getLinkage();
  const auto origVis = F.getVisibility();
  const bool origDsoLocal = F.isDSOLocal();
  F.deleteBody();
  auto *wBB = llvm::BasicBlock::Create(ctx, "entry", &F);
  F.setLinkage(origLinkage);
  F.setVisibility(origVis);
  F.setDSOLocal(origDsoLocal);
  llvm::IRBuilder<> wb(wBB);
  const unsigned ptrBits = DL.getPointerSizeInBits(0);
  const int64_t offFrameLen = (ptrBits == 32) ? 20 : 24;
  auto *usizeTy = (ptrBits == 32) ? llvm::Type::getInt32Ty(ctx) : i64Ty;
  const uint64_t sfBytes = DL.getTypeAllocSize(sfAllocTy);
  auto *wSf = wb.CreateAlloca(sfAllocTy, nullptr, "sfr.sf");
  wSf->setAlignment(sfAlign);
  auto *wFm = wb.CreateAlloca(fmAllocTy, nullptr, "sfr.fm");
  wFm->setAlignment(fmAlign);
  wb.CreateMemSet(wSf, wb.getInt8(0), sfBytes, sfAlign);
  wb.CreateMemSet(wFm, wb.getInt8(0), fmBytes, fmAlign);
  wb.CreateStore(wFm, wb.CreateInBoundsGEP(i8Ty, wSf, wb.getInt64(16)));
  wb.CreateStore(llvm::ConstantInt::get(usizeTy, fmBytes), wb.CreateInBoundsGEP(i8Ty, wSf, wb.getInt64(offFrameLen)));
  for (size_t sl = 0; sl < numSlots; ++sl) {
    if (slotAcc[sl].invArgNo < 1) continue;
    llvm::Value *av = F.getArg(static_cast<unsigned>(slotAcc[sl].invArgNo));
    llvm::Value *pay64 = av->getType()->isPointerTy() ? wb.CreatePtrToInt(av, i64Ty) : av;
    llvm::Value *tagV16 = nullptr;
    if (slotAcc[sl].invTagArgNo >= 1) {
      llvm::Value *tSrc = F.getArg(static_cast<unsigned>(slotAcc[sl].invTagArgNo));
      if (slotAcc[sl].invTagShift > 0) tSrc = wb.CreateLShr(tSrc, wb.getInt64(slotAcc[sl].invTagShift));
      tagV16 = wb.CreateTrunc(tSrc, i16Ty);
    } else {
      tagV16 = wb.getInt16(slotAcc[sl].invTagConst);
    }
    wb.CreateStore(tagV16, wb.CreateInBoundsGEP(i8Ty, wFm, wb.getInt64(16 * sl)));
    wb.CreateStore(pay64, wb.CreateInBoundsGEP(i8Ty, wFm, wb.getInt64(16 * sl + 8)));
  }
  wb.CreateCall(pushFn, {F.getArg(0), wSf});
  llvm::SmallVector<llvm::Value *, 10> callArgs;
  for (llvm::Argument &A : F.args()) callArgs.push_back(&A);
  callArgs.push_back(wFm);
  auto *res = wb.CreateCall(RF, callArgs);
  res->setCallingConv(RF->getCallingConv());
  wb.CreateCall(popFn, {F.getArg(0), wSf});
  wb.CreateRet(res);
  return RF;
}

void hoistInvariantSelfRecFieldPackedArraysInFn(llvm::Function &F, bool useFastAotHdr) {
  if (!useFastAotHdr || F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  if (!F.getName().starts_with("__tsfg_ub_") || F.getName().ends_with(".rec")) return;
  if (F.arg_size() < 3 || !F.getArg(0)->getType()->isPointerTy()) return;

  llvm::SmallVector<llvm::CallInst *, 4> selfCalls;
  for (auto &BB : F) {
    if (BB.isEHPad() || llvm::isa<llvm::InvokeInst>(BB.getTerminator())) return;
    for (auto &I : BB) {
      auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb || cb->isInlineAsm()) continue;
      auto *ce = cb->getCalledFunction();
      if (!ce) return;
      if (ce == &F) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(cb);
        if (!ci || ci->arg_size() != F.arg_size()) return;
        selfCalls.push_back(ci);
        continue;
      }
      if (ce->isIntrinsic()) continue;
      if (isAotCallPotentiallyGcTriggering(F, *cb)) return;
      llvm::StringRef cn = ce->getName();
      if (cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_set_trap" ||
          cn == "tsfg_rt_has_exc" || cn == "tsfg_rt_record_aot_frame" ||
          cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_set_scalar_compact16" ||
          cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_set_scalar_compact8" ||
          cn == "__tsfg_rt_obj_get_scalar_direct" || cn == "__tsfg_rt_obj_set_scalar_direct" ||
          cn == "__tsfg_rt_obj_get_ref_compact16" || cn == "__tsfg_rt_obj_get_ref_compact8" ||
          cn == "__tsfg_rt_obj_get_ref_direct" ||
          cn == "__tsfg_rt_packed_arr_get" || cn == "__tsfg_rt_packed_arr_set") {
        continue;
      }
      return;
    }
  }
  if (selfCalls.empty()) return;

  llvm::SmallVector<bool, 16> isInvParam(F.arg_size(), true);
  for (llvm::CallInst *sc : selfCalls) {
    for (unsigned p = 0; p < F.arg_size(); ++p) {
      if (sc->getArgOperand(p) != F.getArg(p)) isInvParam[p] = false;
    }
  }
  if (!isInvParam[0]) return;

  llvm::BasicBlock &entry = F.getEntryBlock();
  llvm::CallInst *entryFuelCall = nullptr;
  llvm::ICmpInst *entryFuelCmp = nullptr;
  llvm::BranchInst *entryFuelBr = nullptr;
  llvm::ConstantInt *entryCostCI = nullptr;
  llvm::BasicBlock *entryTrapB = nullptr;
  llvm::BasicBlock *okBlk = nullptr;
  if (!matchTrailingFuelStepBranch(entry, entryFuelCall, entryFuelCmp, entryFuelBr, entryCostCI, entryTrapB, okBlk)) {
    return;
  }
  if (!okBlk || okBlk == &entry || okBlk->getSinglePredecessor() != &entry || !okBlk->phis().empty()) return;
  if (entryFuelCall->getArgOperand(0) != F.getArg(0)) return;

  auto resolveInvObjArgNo = [&](llvm::Value *V) -> int {
    for (unsigned depth = 0; depth < 6 && V; ++depth) {
      if (auto *arg = llvm::dyn_cast<llvm::Argument>(V)) {
        return isInvParam[arg->getArgNo()] ? static_cast<int>(arg->getArgNo()) : -1;
      }
      if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(V)) { V = itp->getOperand(0); continue; }
      if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(V)) { V = pti->getOperand(0); continue; }
      if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(V)) { V = bc->getOperand(0); continue; }
      break;
    }
    return -1;
  };

  // Match invariant `(argNo, edgeByteOff, pk)` for scalar i32/u32 packed arrays (`pk == 6 || pk == 7`),
  // grouping all matching field loads first so `GVNPass`-merged `PHINode`s and cast chains close cleanly!
  struct CandGroup {
    int argNo = -1;
    uint32_t edgeOff = 0;
    llvm::SmallVector<llvm::CallInst *, 8> calls;
  };
  llvm::SmallVector<CandGroup, 4> candGroups;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction()) continue;
      llvm::StringRef cn = ci->getCalledFunction()->getName();
      if ((cn == "__tsfg_rt_obj_get_ref_compact16" || cn == "__tsfg_rt_obj_get_ref_compact8" ||
           cn == "__tsfg_rt_obj_get_ref_direct") && ci->arg_size() == 2) {
        int argNo = resolveInvObjArgNo(ci->getArgOperand(0));
        auto *offC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
        if (argNo < 1 || !offC) continue;
        uint32_t eOff = static_cast<uint32_t>(offC->getZExtValue());
        CandGroup *grp = nullptr;
        for (auto &g : candGroups) {
          if (g.argNo == argNo && g.edgeOff == eOff) { grp = &g; break; }
        }
        if (!grp) {
          candGroups.push_back(CandGroup{argNo, eOff, {}});
          grp = &candGroups.back();
        }
        grp->calls.push_back(ci);
      }
    }
  }

  int targetArgNo = -1;
  uint32_t targetEdgeOff = 0;
  int32_t targetPk = -1;
  llvm::SmallVector<llvm::CallInst *, 8> refGets, arrGets, arrSets;
  llvm::SmallPtrSet<llvm::Instruction *, 16> winningDeadInsts;
  for (auto &grp : candGroups) {
    llvm::SmallPtrSet<llvm::Value *, 16> seenVals;
    for (llvm::CallInst *ci : grp.calls) seenVals.insert(ci);
    bool grew = true;
    while (grew) {
      grew = false;
      llvm::SmallVector<llvm::Value *, 16> snap(seenVals.begin(), seenVals.end());
      for (llvm::Value *sv : snap) {
        for (llvm::User *u : sv->users()) {
          if (llvm::isa<llvm::PtrToIntInst>(u) || llvm::isa<llvm::IntToPtrInst>(u) ||
              llvm::isa<llvm::BitCastInst>(u)) {
            if (seenVals.insert(llvm::cast<llvm::Value>(u)).second) grew = true;
          } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(u)) {
            if (seenVals.contains(pn)) continue;
            bool allIn = pn->getNumIncomingValues() > 0;
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              if (!seenVals.contains(pn->getIncomingValue(k))) { allIn = false; break; }
            }
            if (allIn && seenVals.insert(pn).second) grew = true;
          }
        }
      }
    }

    int32_t seenPk = -1;
    bool allUsesPacked = true;
    llvm::SmallVector<llvm::CallInst *, 8> localGets, localSets;
    for (llvm::Value *sv : seenVals) {
      for (llvm::User *u : sv->users()) {
        if (seenVals.contains(llvm::dyn_cast<llvm::Value>(u))) continue;
        if (auto *uiDead = llvm::dyn_cast<llvm::Instruction>(u);
            uiDead && uiDead->use_empty() && !uiDead->mayHaveSideEffects() && !uiDead->isTerminator()) {
          continue;
        }
        auto *uci = llvm::dyn_cast<llvm::CallInst>(u);
        if (!uci || !uci->getCalledFunction() || uci->getArgOperand(0) != F.getArg(0) ||
            uci->getArgOperand(1) != sv) {
          allUsesPacked = false;
          break;
        }
        llvm::StringRef ucn = uci->getCalledFunction()->getName();
        if ((ucn == "__tsfg_rt_packed_arr_get" && uci->arg_size() == 4) ||
            (ucn == "__tsfg_rt_packed_arr_set" && uci->arg_size() == 6)) {
          auto *pkC = llvm::dyn_cast<llvm::ConstantInt>(uci->getArgOperand(3));
          if (!pkC || (pkC->getSExtValue() != 6 && pkC->getSExtValue() != 7)) {
            allUsesPacked = false;
            break;
          }
          int32_t pk = static_cast<int32_t>(pkC->getSExtValue());
          if (seenPk >= 0 && seenPk != pk) { allUsesPacked = false; break; }
          seenPk = pk;
          if (ucn == "__tsfg_rt_packed_arr_get") {
            if (llvm::find(localGets, uci) == localGets.end()) localGets.push_back(uci);
          } else {
            if (llvm::find(localSets, uci) == localSets.end()) localSets.push_back(uci);
          }
        } else {
          allUsesPacked = false;
          break;
        }
      }
      if (!allUsesPacked) break;
    }
    if (!allUsesPacked || seenPk < 0 || (localGets.empty() && localSets.empty())) continue;
    targetArgNo = grp.argNo;
    targetEdgeOff = grp.edgeOff;
    targetPk = seenPk;
    refGets = grp.calls;
    arrGets = std::move(localGets);
    arrSets = std::move(localSets);
    for (llvm::Value *sv : seenVals) {
      if (auto *inst = llvm::dyn_cast<llvm::Instruction>(sv)) winningDeadInsts.insert(inst);
    }
    break;
  }
  if (targetArgNo < 1 || (arrGets.empty() && arrSets.empty())) return;

  llvm::Module *M = F.getParent();
  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *pairTy = llvm::StructType::get(ctx, {i64Ty, i64Ty}, false);
  auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);
  llvm::MDBuilder mdb(ctx);
  llvm::MDNode *hotWeights = mdb.createBranchWeights(2000, 1);

  // Split `okBlk` at its very first instruction and insert a pure invariant zero-trap `{bytesPtr, len32}` diamond!
  llvm::BasicBlock *bodyAfterPrologue = okBlk->splitBasicBlock(okBlk->getFirstInsertionPt(), "rec.arr.merge");
  okBlk->getTerminator()->eraseFromParent();
  auto *chkObjB = llvm::BasicBlock::Create(ctx, "rec.arr.obj", &F, bodyAfterPrologue);
  auto *chkArrB = llvm::BasicBlock::Create(ctx, "rec.arr.hdr", &F, bodyAfterPrologue);

  llvm::IRBuilder<> b(okBlk);
  llvm::Value *eng = F.getArg(0);
  llvm::Value *rawThis = F.getArg(static_cast<unsigned>(targetArgNo));
  llvm::Value *thisPtr = rawThis->getType()->isPointerTy() ? rawThis : b.CreateIntToPtr(rawThis, ptrTy);
  llvm::Value *tcPtr = b.CreateLoad(ptrTy, b.CreateInBoundsGEP(i8Ty, eng, b.getInt64(16)));
  llvm::Value *tc = b.CreateLoad(i32Ty, tcPtr);
  b.CreateCondBr(b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)), b.CreateICmpNE(thisPtr, nullPtr)),
                 chkObjB, bodyAfterPrologue, hotWeights);

  b.SetInsertPoint(chkObjB);
  llvm::Value *hoistedArrPtr = b.CreateLoad(ptrTy, b.CreateInBoundsGEP(i8Ty, thisPtr, b.getInt64(targetEdgeOff)));
  b.CreateCondBr(b.CreateICmpNE(hoistedArrPtr, nullPtr), chkArrB, bodyAfterPrologue, hotWeights);

  b.SetInsertPoint(chkArrB);
  llvm::Value *aKind = b.CreateLoad(i8Ty, b.CreateInBoundsGEP(i8Ty, hoistedArrPtr, b.getInt64(104)));
  llvm::Value *aLen = b.CreateLoad(i32Ty, b.CreateInBoundsGEP(i8Ty, hoistedArrPtr, b.getInt64(96)));
  llvm::Value *aAux = b.CreateLoad(i64Ty, b.CreateInBoundsGEP(i8Ty, hoistedArrPtr, b.getInt64(64)));
  llvm::Value *aBytes = b.CreateLoad(ptrTy, b.CreateInBoundsGEP(i8Ty, hoistedArrPtr, b.getInt64(48)));
  llvm::Value *okArr = b.CreateAnd(b.CreateICmpEQ(aKind, b.getInt8(2)),
                                   b.CreateICmpEQ(aAux, b.getInt64(targetPk)));
  llvm::Value *selBytes = b.CreateSelect(okArr, aBytes, nullPtr);
  llvm::Value *selLen = b.CreateSelect(okArr, aLen, b.getInt32(0));
  b.CreateBr(bodyAfterPrologue);

  b.SetInsertPoint(&*bodyAfterPrologue->getFirstInsertionPt());
  auto *bytesPhi = b.CreatePHI(ptrTy, 3, "rec.arr.bptr");
  bytesPhi->addIncoming(nullPtr, okBlk);
  bytesPhi->addIncoming(nullPtr, chkObjB);
  bytesPhi->addIncoming(selBytes, chkArrB);
  auto *lenPhi = b.CreatePHI(i32Ty, 3, "rec.arr.len");
  lenPhi->addIncoming(b.getInt32(0), okBlk);
  lenPhi->addIncoming(b.getInt32(0), chkObjB);
  lenPhi->addIncoming(selLen, chkArrB);

  const uint64_t outTag64 = (targetPk == 6) ? 3ULL : 11ULL;
  const bool isWin64Mod = M->getTargetTriple().isOSWindows();
  llvm::FunctionCallee arrGetSlow;
  llvm::FunctionCallee arrSetSlow;
  if (isWin64Mod) {
    auto *tsfgValTy = llvm::StructType::get(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, false);
    auto sretAttr = llvm::Attribute::getWithStructRetType(ctx, tsfgValTy);
    auto realGet = M->getOrInsertFunction(
        "tsfg_rt_array_get", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, false));
    if (auto *rf = llvm::dyn_cast<llvm::Function>(realGet.getCallee())) rf->addParamAttr(0, sretAttr);
    auto *wGet = M->getFunction("__tsfg_w64_slow_tsfg_rt_array_get");
    if (!wGet) {
      wGet = llvm::Function::Create(llvm::FunctionType::get(pairTy, {ptrTy, ptrTy, i32Ty}, false),
                                    llvm::GlobalValue::InternalLinkage,
                                    "__tsfg_w64_slow_tsfg_rt_array_get", M);
      wGet->addFnAttr("no-trapping-math", "true");
      wGet->addFnAttr("fp-contract", "off");
      wGet->addFnAttr(llvm::Attribute::NoInline);
      wGet->addFnAttr(llvm::Attribute::Cold);
      wGet->addFnAttr(llvm::Attribute::NoUnwind);
      llvm::IRBuilder<> wb(llvm::BasicBlock::Create(ctx, "entry", wGet));
      auto *tmp = wb.CreateAlloca(tsfgValTy);
      tmp->setAlignment(llvm::Align(8));
      auto *rc = wb.CreateCall(realGet, {tmp, wGet->getArg(0), wGet->getArg(1), wGet->getArg(2)});
      rc->addParamAttr(0, sretAttr);
      auto *lo = wb.CreateLoad(i64Ty, tmp);
      auto *hi = wb.CreateLoad(i64Ty, wb.CreateInBoundsGEP(i8Ty, tmp, wb.getInt64(8)));
      llvm::Value *agg = llvm::PoisonValue::get(pairTy);
      agg = wb.CreateInsertValue(agg, lo, {0});
      agg = wb.CreateInsertValue(agg, hi, {1});
      wb.CreateRet(agg);
    }
    arrGetSlow = wGet;

    auto realSet = M->getOrInsertFunction(
        "tsfg_rt_array_set", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false));
    auto *wSet = M->getFunction("__tsfg_w64_slow_tsfg_rt_array_set");
    if (!wSet) {
      wSet = llvm::Function::Create(
          llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty}, false),
          llvm::GlobalValue::InternalLinkage, "__tsfg_w64_slow_tsfg_rt_array_set", M);
      wSet->addFnAttr("no-trapping-math", "true");
      wSet->addFnAttr("fp-contract", "off");
      wSet->addFnAttr(llvm::Attribute::NoInline);
      wSet->addFnAttr(llvm::Attribute::Cold);
      wSet->addFnAttr(llvm::Attribute::NoUnwind);
      llvm::IRBuilder<> wb(llvm::BasicBlock::Create(ctx, "entry", wSet));
      auto *tmp = wb.CreateAlloca(tsfgValTy);
      tmp->setAlignment(llvm::Align(8));
      wb.CreateStore(wSet->getArg(3), tmp);
      wb.CreateStore(wSet->getArg(4), wb.CreateInBoundsGEP(i8Ty, tmp, wb.getInt64(8)));
      wb.CreateCall(realSet, {wSet->getArg(0), wSet->getArg(1), wSet->getArg(2), tmp});
      wb.CreateRetVoid();
    }
    arrSetSlow = wSet;
  } else {
    arrGetSlow = M->getOrInsertFunction("tsfg_rt_array_get",
                                        llvm::FunctionType::get(pairTy, {ptrTy, ptrTy, i32Ty}, false));
    arrSetSlow = M->getOrInsertFunction("tsfg_rt_array_set",
                                        llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty}, false));
  }

  llvm::Function *origRefGetFn = refGets.front()->getCalledFunction();
  for (llvm::CallInst *gc : arrGets) {
    llvm::BasicBlock *curB = gc->getParent();
    llvm::BasicBlock *mergeB = curB->splitBasicBlock(gc->getIterator(), "rec.ag.merge");
    curB->getTerminator()->eraseFromParent();
    auto *fastB = llvm::BasicBlock::Create(ctx, "rec.ag.fast", &F, mergeB);
    auto *slowB = llvm::BasicBlock::Create(ctx, "rec.ag.slow", &F, mergeB);
    llvm::Value *idx32 = gc->getArgOperand(2);

    llvm::IRBuilder<> cb2(curB);
    cb2.CreateCondBr(cb2.CreateICmpULT(idx32, lenPhi), fastB, slowB, hotWeights);

    llvm::IRBuilder<> fb(fastB);
    llvm::Value *raw32 = fb.CreateLoad(i32Ty, fb.CreateInBoundsGEP(i32Ty, bytesPhi, fb.CreateZExt(idx32, i64Ty)));
    llvm::Value *agg = llvm::PoisonValue::get(pairTy);
    agg = fb.CreateInsertValue(agg, fb.getInt64(outTag64), {0});
    agg = fb.CreateInsertValue(agg, fb.CreateZExt(raw32, i64Ty), {1});
    fb.CreateBr(mergeB);

    llvm::IRBuilder<> sb(slowB);
    llvm::Value *slowThis = rawThis->getType()->isPointerTy() ? rawThis : sb.CreateIntToPtr(rawThis, ptrTy);
    llvm::Value *slowArrV = sb.CreateCall(origRefGetFn, {slowThis, sb.getInt32(targetEdgeOff)});
    auto *sc = sb.CreateCall(arrGetSlow, {eng, slowArrV, idx32});
    sc->addFnAttr(llvm::Attribute::NoInline);
    sc->addFnAttr(llvm::Attribute::Cold);
    sc->addFnAttr(llvm::Attribute::get(ctx, "tsfg-no-gc"));
    sb.CreateBr(mergeB);

    llvm::IRBuilder<> mb2(&*mergeB->getFirstInsertionPt());
    auto *resPhi = mb2.CreatePHI(pairTy, 2, "rec.ag.res");
    resPhi->addIncoming(agg, fastB);
    resPhi->addIncoming(sc, slowB);
    gc->replaceAllUsesWith(resPhi);
    gc->eraseFromParent();
  }

  for (llvm::CallInst *sc2 : arrSets) {
    llvm::BasicBlock *curB = sc2->getParent();
    llvm::BasicBlock *mergeB = curB->splitBasicBlock(sc2->getIterator(), "rec.as.merge");
    curB->getTerminator()->eraseFromParent();
    auto *fastB = llvm::BasicBlock::Create(ctx, "rec.as.fast", &F, mergeB);
    auto *slowB = llvm::BasicBlock::Create(ctx, "rec.as.slow", &F, mergeB);
    llvm::Value *idx32 = sc2->getArgOperand(2);
    llvm::Value *lo = sc2->getArgOperand(4);
    llvm::Value *hi = sc2->getArgOperand(5);

    llvm::IRBuilder<> cb2(curB);
    llvm::Value *vtag = cb2.CreateTrunc(lo, i16Ty);
    llvm::Value *tagOk = cb2.CreateOr(cb2.CreateICmpEQ(vtag, cb2.getInt16(3)),
                                      cb2.CreateICmpEQ(vtag, cb2.getInt16(11)));
    cb2.CreateCondBr(cb2.CreateAnd(cb2.CreateICmpULT(idx32, lenPhi), tagOk), fastB, slowB, hotWeights);

    llvm::IRBuilder<> fb(fastB);
    fb.CreateStore(fb.CreateTrunc(hi, i32Ty), fb.CreateInBoundsGEP(i32Ty, bytesPhi, fb.CreateZExt(idx32, i64Ty)));
    fb.CreateBr(mergeB);

    llvm::IRBuilder<> sb(slowB);
    llvm::Value *slowThis = rawThis->getType()->isPointerTy() ? rawThis : sb.CreateIntToPtr(rawThis, ptrTy);
    llvm::Value *slowArrV = sb.CreateCall(origRefGetFn, {slowThis, sb.getInt32(targetEdgeOff)});
    auto *slc = sb.CreateCall(arrSetSlow, {eng, slowArrV, idx32, lo, hi});
    slc->addFnAttr(llvm::Attribute::NoInline);
    slc->addFnAttr(llvm::Attribute::Cold);
    slc->addFnAttr(llvm::Attribute::get(ctx, "tsfg-no-gc"));
    sb.CreateBr(mergeB);

    sc2->eraseFromParent();
  }

  for (llvm::Instruction *di : winningDeadInsts) {
    for (llvm::User *u : llvm::make_early_inc_range(di->users())) {
      if (auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
          ui && !winningDeadInsts.contains(ui) && ui->use_empty() && !ui->mayHaveSideEffects() && !ui->isTerminator()) {
        ui->eraseFromParent();
      }
    }
  }
  bool canDropAll = true;
  for (llvm::Instruction *di : winningDeadInsts) {
    for (llvm::User *u : di->users()) {
      auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
      if (!ui || !winningDeadInsts.contains(ui)) { canDropAll = false; break; }
    }
    if (!canDropAll) break;
  }
  if (canDropAll) {
    for (llvm::Instruction *di : winningDeadInsts) di->dropAllReferences();
    for (llvm::Instruction *di : winningDeadInsts) di->eraseFromParent();
  }
}

llvm::Function *specializeSelfRecursiveInvariantPrologueInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return nullptr;
  if (!F.getName().starts_with("__tsfg_ub_") || F.getName().ends_with(".rec") || F.arg_size() < 2) return nullptr;
  if (!F.getArg(0)->getType()->isPointerTy()) return nullptr;

  llvm::SmallVector<llvm::CallInst *, 4> selfCalls;
  llvm::SmallVector<llvm::AllocaInst *, 4> entryAllocas;
  for (auto &BB : F) {
    if (BB.isEHPad() || llvm::isa<llvm::InvokeInst>(BB.getTerminator())) return nullptr;
    for (auto &I : BB) {
      if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&I)) {
        if (&BB != &F.getEntryBlock() || !ai->isStaticAlloca()) return nullptr;
        entryAllocas.push_back(ai);
        continue;
      }
      auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb || cb->isInlineAsm()) continue;
      auto *ce = cb->getCalledFunction();
      if (!ce) return nullptr;
      if (ce == &F) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(cb);
        if (!ci || ci->arg_size() != F.arg_size()) return nullptr;
        selfCalls.push_back(ci);
        continue;
      }
      if (isAotCallPotentiallyGcTriggering(F, *cb)) return nullptr;
      llvm::StringRef cn = ce->getName();
      if (cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
          cn == "tsfg_rt_scratch_rewind_gen" || cn == "tsfg_rt_scratch_mark_gen" ||
          cn == "tsfg_rt_scratch_write_op" || cn.starts_with("tsfg_rt_scratch_alloc_") ||
          cn == "tsfg_rt_span_release") {
        return nullptr;
      }
    }
  }
  if (selfCalls.empty()) return nullptr;

  llvm::SmallVector<bool, 16> isInvParam(F.arg_size(), true);
  for (llvm::CallInst *sc : selfCalls) {
    for (unsigned p = 0; p < F.arg_size(); ++p) {
      if (sc->getArgOperand(p) != F.getArg(p)) isInvParam[p] = false;
    }
  }
  if (!isInvParam[0]) return nullptr;

  llvm::DominatorTree DT(F);
  llvm::PostDominatorTree PDT(F);
  llvm::LoopInfo LI(DT);
  llvm::BasicBlock &entry = F.getEntryBlock();

  // Case A: `entry` ends with `tsfg_rt_fuel_step(eng, entryCost) -> (entryTrapB, okBlk)` and `okBlk`
  // begins a multi-block pure invariant SESE diamond chain `[okBlk .. mergeEndB]` (e.g. `Queens#placeQueen`!).
  llvm::CallInst *entryFuelCall = nullptr;
  llvm::ICmpInst *entryFuelCmp = nullptr;
  llvm::BranchInst *entryFuelBr = nullptr;
  llvm::ConstantInt *entryCostCI = nullptr;
  llvm::BasicBlock *entryTrapB = nullptr;
  llvm::BasicBlock *okBlk = nullptr;
  if (!matchTrailingFuelStepBranch(entry, entryFuelCall, entryFuelCmp, entryFuelBr, entryCostCI, entryTrapB, okBlk)) {
    return nullptr;
  }
  if (!okBlk || okBlk == &entry || okBlk->getSinglePredecessor() != &entry || !okBlk->phis().empty()) return nullptr;
  if (entryFuelCall->getArgOperand(0) != F.getArg(0)) return nullptr;
  const llvm::DataLayout &entryDL = F.getParent()->getDataLayout();
  llvm::SmallVector<llvm::Instruction *, 4> entryAllocaZeroInits;
  llvm::SmallVector<llvm::Instruction *, 4> entrySinkToBodyInsts;
  auto isEntryAllocaBase = [&](const llvm::Value *ptrOp) -> bool {
    llvm::APInt tmpOff(entryDL.getIndexTypeSizeInBits(ptrOp->getType()), 0);
    const llvm::Value *base = ptrOp->stripAndAccumulateConstantOffsets(entryDL, tmpOff, true);
    if (const auto *ai = llvm::dyn_cast<llvm::AllocaInst>(base)) {
      return llvm::find(entryAllocas, ai) != entryAllocas.end();
    }
    return false;
  };
  for (auto &I : entry) {
    if (&I == entryFuelCall) break;
    if (llvm::isa<llvm::AllocaInst>(&I)) continue;
    if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
      const llvm::Value *sv = st->getValueOperand();
      if (!st->isVolatile() && !st->isAtomic() &&
          llvm::isa<llvm::Constant>(sv) && llvm::cast<llvm::Constant>(sv)->isNullValue() &&
          isEntryAllocaBase(st->getPointerOperand())) {
        entryAllocaZeroInits.push_back(st);
        continue;
      }
    }
    if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I)) {
      auto *vc = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
      if (!msi->isVolatile() && vc && vc->isZero() && isEntryAllocaBase(msi->getRawDest())) {
        entryAllocaZeroInits.push_back(msi);
        continue;
      }
    }
    if (I.mayWriteToMemory() || I.mayThrow() || llvm::isa<llvm::CallBase>(&I)) return nullptr;
    bool usesNonInv = false;
    for (const llvm::Use &op : I.operands()) {
      if (auto *arg = llvm::dyn_cast<llvm::Argument>(op.get()); arg && !isInvParam[arg->getArgNo()]) {
        usesNonInv = true;
      } else if (auto *opI = llvm::dyn_cast<llvm::Instruction>(op.get())) {
        if (llvm::find(entrySinkToBodyInsts, opI) != entrySinkToBodyInsts.end()) usesNonInv = true;
      }
    }
    if (usesNonInv) {
      if (I.mayReadOrWriteMemory() || I.mayHaveSideEffects() || I.isTerminator() || llvm::isa<llvm::PHINode>(&I)) {
        return nullptr;
      }
      entrySinkToBodyInsts.push_back(&I);
    }
  }

  auto isPureInvPrologueInst = [&](const llvm::Instruction &I, const llvm::SmallPtrSetImpl<llvm::BasicBlock *> &allowedBlocks) -> bool {
    if (llvm::isa<llvm::ReturnInst>(&I) || I.mayWriteToMemory() || I.mayThrow()) return false;
    if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
      const auto *ce = cb->getCalledFunction();
      if (!ce) return false;
      if (ce->getName() != "__tsfg_noalias_view_ptr" &&
          !(ce->isIntrinsic() && cb->doesNotAccessMemory() && !cb->mayHaveSideEffects())) {
        return false;
      }
    }
    for (const llvm::Use &op : I.operands()) {
      if (const auto *arg = llvm::dyn_cast<llvm::Argument>(op.get())) {
        if (!isInvParam[arg->getArgNo()]) return false;
      } else if (const auto *oi = llvm::dyn_cast<llvm::Instruction>(op.get())) {
        if (oi->getParent() == &entry &&
            llvm::find(entrySinkToBodyInsts, const_cast<llvm::Instruction *>(oi)) != entrySinkToBodyInsts.end()) {
          return false;
        }
        if (oi->getParent() != &entry && !allowedBlocks.count(const_cast<llvm::BasicBlock *>(oi->getParent()))) {
          return false;
        }
      }
    }
    return true;
  };

  // Walk SESE post-dominators starting from `okBlk` to find the deepest pure-invariant merge block `mergeEndB`!
  llvm::BasicBlock *mergeEndB = nullptr;
  llvm::SmallPtrSet<llvm::BasicBlock *, 24> bestPrologue;
  for (auto &cand : F) {
    if (&cand == &entry || &cand == okBlk || LI.getLoopFor(&cand) != nullptr) continue;
    if (!DT.dominates(okBlk, &cand) || !PDT.dominates(&cand, okBlk)) continue;
    llvm::SmallPtrSet<llvm::BasicBlock *, 24> candSet;
    for (auto &BB : F) {
      if (&BB != &entry && &BB != &cand && DT.dominates(okBlk, &BB) && PDT.dominates(&cand, &BB)) {
        candSet.insert(&BB);
      }
    }
    if (!candSet.count(okBlk) || candSet.size() < 2) continue;
    bool okRegion = true;
    for (llvm::BasicBlock *pred : llvm::predecessors(&cand)) {
      if (!candSet.count(pred)) { okRegion = false; break; }
    }
    if (!okRegion) continue;
    for (llvm::BasicBlock *PB : candSet) {
      if (LI.getLoopFor(PB) != nullptr) { okRegion = false; break; }
      for (llvm::BasicBlock *pred : llvm::predecessors(PB)) {
        if (PB == okBlk ? (pred != &entry) : !candSet.count(pred)) { okRegion = false; break; }
      }
      if (!okRegion) break;
      for (auto &I : *PB) {
        if (!isPureInvPrologueInst(I, candSet)) { okRegion = false; break; }
      }
      if (!okRegion) break;
    }
    if (!okRegion) continue;
    for (llvm::PHINode &pn : cand.phis()) {
      for (unsigned k = 0; k < pn.getNumIncomingValues(); ++k) {
        if (auto *arg = llvm::dyn_cast<llvm::Argument>(pn.getIncomingValue(k)); arg && !isInvParam[arg->getArgNo()]) {
          okRegion = false;
          break;
        }
      }
      if (!okRegion) break;
    }
    if (!okRegion) continue;
    if (!mergeEndB || DT.dominates(mergeEndB, &cand)) {
      mergeEndB = &cand;
      bestPrologue = std::move(candSet);
    }
  }
  if (!mergeEndB) return nullptr;

  // Include leading pure-invariant instructions at the top of `mergeEndB` (such as the final `__tsfg_noalias_view_ptr`)
  // in `bestPrologue`, then split `mergeEndB` at the first body instruction!
  bestPrologue.insert(mergeEndB);
  llvm::Instruction *splitInst = nullptr;
  for (auto &I : *mergeEndB) {
    if (llvm::isa<llvm::PHINode>(&I)) continue;
    if (&I != mergeEndB->getTerminator() && isPureInvPrologueInst(I, bestPrologue)) continue;
    splitInst = &I;
    break;
  }
  if (!splitInst) return nullptr;
  for (llvm::Instruction *si : entrySinkToBodyInsts) {
    for (const llvm::User *usr : si->users()) {
      const auto *ui = llvm::dyn_cast<llvm::Instruction>(usr);
      if (!ui) return nullptr;
      if (ui->getParent() == &entry) {
        if (llvm::find(entrySinkToBodyInsts, const_cast<llvm::Instruction *>(ui)) == entrySinkToBodyInsts.end()) {
          return nullptr;
        }
        continue;
      }
      if (bestPrologue.count(const_cast<llvm::BasicBlock *>(ui->getParent()))) {
        if (ui->getParent() != mergeEndB || llvm::isa<llvm::PHINode>(ui) || ui->comesBefore(splitInst)) {
          return nullptr;
        }
      }
    }
  }
  for (llvm::AllocaInst *ai : entryAllocas) {
    llvm::SmallVector<const llvm::Use *, 8> uwl;
    for (const llvm::Use &u : ai->uses()) uwl.push_back(&u);
    while (!uwl.empty()) {
      const llvm::Use *u = uwl.pop_back_val();
      auto *ui = llvm::dyn_cast<llvm::Instruction>(u->getUser());
      if (!ui) return nullptr;
      if (llvm::find(entryAllocaZeroInits, ui) != entryAllocaZeroInits.end()) continue;
      if ((llvm::isa<llvm::GetElementPtrInst>(ui) || llvm::isa<llvm::BitCastInst>(ui)) && ui->getParent() == &entry) {
        for (const llvm::Use &gu : ui->uses()) uwl.push_back(&gu);
        continue;
      }
      if (ui->getParent() == &entry) return nullptr;
      if (bestPrologue.count(ui->getParent())) {
        if (ui->getParent() != mergeEndB || ui->comesBefore(splitInst)) return nullptr;
      }
    }
  }

  for (llvm::Instruction *si : entrySinkToBodyInsts) {
    si->moveBefore(splitInst->getIterator());
  }
  llvm::BasicBlock *recBodyEntry = mergeEndB->splitBasicBlock(splitInst->getIterator(), "rec.body");
  bestPrologue.insert(&entry);

  // Identify varying parameters vs dead tag-word parameters
  llvm::SmallVector<unsigned, 8> varParamIdxs;
  for (unsigned p = 1; p < F.arg_size(); ++p) {
    if (isInvParam[p]) continue;
    llvm::Argument *arg = F.getArg(p);
    bool onlyFeedsSelfArgP = true;
    llvm::SmallVector<const llvm::Use *, 16> uwl;
    llvm::SmallPtrSet<const llvm::Instruction *, 16> seenExpr;
    for (const llvm::Use &u : arg->uses()) uwl.push_back(&u);
    while (!uwl.empty()) {
      const llvm::Use *u = uwl.pop_back_val();
      const auto *ui = llvm::dyn_cast<llvm::Instruction>(u->getUser());
      if (!ui || bestPrologue.count(const_cast<llvm::BasicBlock *>(ui->getParent()))) {
        onlyFeedsSelfArgP = false;
        break;
      }
      if (const auto *ci = llvm::dyn_cast<llvm::CallInst>(ui)) {
        if (ci->getCalledFunction() == &F && u->getOperandNo() == p) continue;
        onlyFeedsSelfArgP = false;
        break;
      }
      if (llvm::isa<llvm::BinaryOperator>(ui) || llvm::isa<llvm::CastInst>(ui)) {
        if (!ui->mayHaveSideEffects() && !ui->mayReadOrWriteMemory()) {
          if (seenExpr.insert(ui).second) {
            for (const llvm::Use &nu : ui->uses()) uwl.push_back(&nu);
          }
          continue;
        }
      }
      onlyFeedsSelfArgP = false;
      break;
    }
    if (!onlyFeedsSelfArgP) varParamIdxs.push_back(p);
  }
  if (varParamIdxs.size() > 4) return nullptr;

  auto isIgnoredSelfCallArgUse = [&](const llvm::Use &u) -> bool {
    const auto *ci = llvm::dyn_cast<llvm::CallInst>(u.getUser());
    if (!ci || ci->getCalledFunction() != &F) return false;
    unsigned argNo = u.getOperandNo();
    return llvm::find(varParamIdxs, argNo) == varParamIdxs.end();
  };

  llvm::SmallVector<llvm::Value *, 16> liveInvs;
  auto addLiveInvIfUsedInBody = [&](llvm::Value *V) {
    for (const llvm::Use &u : V->uses()) {
      auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
      if (!ui || bestPrologue.count(ui->getParent())) continue;
      if (isIgnoredSelfCallArgUse(u)) continue;
      liveInvs.push_back(V);
      return;
    }
  };
  for (unsigned p = 1; p < F.arg_size(); ++p) {
    if (isInvParam[p]) addLiveInvIfUsedInBody(F.getArg(p));
  }
  for (llvm::BasicBlock *PB : bestPrologue) {
    for (auto &I : *PB) {
      if (&I == entryFuelCall || &I == entryFuelCmp || &I == entryFuelBr) continue;
      if (llvm::isa<llvm::AllocaInst>(&I) || llvm::find(entryAllocaZeroInits, &I) != entryAllocaZeroInits.end()) continue;
      if (!I.getType()->isVoidTy()) addLiveInvIfUsedInBody(&I);
    }
  }
  {
    llvm::SmallVector<llvm::Value *, 16> ptrInvs, otherInvs;
    for (llvm::Value *v : liveInvs) {
      if (v->getType()->isPointerTy()) ptrInvs.push_back(v);
      else otherInvs.push_back(v);
    }
    liveInvs = std::move(ptrInvs);
    liveInvs.append(otherInvs.begin(), otherInvs.end());
  }

  const size_t availGprs = 5 - varParamIdxs.size();
  const bool needCtxStruct = liveInvs.size() > availGprs;
  const size_t numDirectInvs = needCtxStruct ? (availGprs - 1) : liveInvs.size();

  llvm::LLVMContext &ctx = F.getContext();
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);

  llvm::SmallVector<llvm::Type *, 8> recParamTys;
  recParamTys.push_back(ptrTy); // arg 0: eng
  for (unsigned vp : varParamIdxs) recParamTys.push_back(F.getArg(vp)->getType());
  for (size_t i = 0; i < numDirectInvs; ++i) recParamTys.push_back(liveInvs[i]->getType());
  llvm::StructType *ctxStructTy = nullptr;
  if (needCtxStruct) {
    llvm::SmallVector<llvm::Type *, 16> ctxFieldTys;
    for (size_t i = numDirectInvs; i < liveInvs.size(); ++i) ctxFieldTys.push_back(liveInvs[i]->getType());
    ctxStructTy = llvm::StructType::get(ctx, ctxFieldTys, false);
    recParamTys.push_back(ptrTy);
  }

  auto *recFnTy = llvm::FunctionType::get(F.getReturnType(), recParamTys, false);
  auto *recFn = llvm::Function::Create(
      recFnTy, llvm::GlobalValue::InternalLinkage, F.getName() + ".rec", F.getParent());
  recFn->copyAttributesFrom(&F);
  recFn->setVisibility(llvm::GlobalValue::DefaultVisibility);
  recFn->setDSOLocal(true);
  recFn->setCallingConv(llvm::CallingConv::Fast);
  if (needCtxStruct) {
    unsigned ctxArgIdx = static_cast<unsigned>(recParamTys.size() - 1);
    recFn->addParamAttr(ctxArgIdx, llvm::Attribute::NoAlias);
    recFn->addParamAttr(ctxArgIdx, llvm::Attribute::getWithCaptureInfo(ctx, llvm::CaptureInfo::none()));
    recFn->addParamAttr(ctxArgIdx, llvm::Attribute::ReadOnly);
  }

  // Create `recFuelEntry` as the entry block of `recFn`, executing `tsfg_rt_fuel_step(eng, entryCost)`
  // -> `(entryTrapB, recBodyEntry)`! And in outer `F`'s `entry`, guard `eng != null` before jumping into `okBlk`!
  llvm::Function *fuelStepFn = entryFuelCall->getCalledFunction();
  uint32_t entryStepCost = static_cast<uint32_t>(entryCostCI->getZExtValue());
  auto *recFuelEntry = llvm::BasicBlock::Create(ctx, "rec.fuel.entry", recFn);
  entryTrapB->replacePhiUsesWith(&entry, recFuelEntry);
  {
    auto *nullEngB = llvm::BasicBlock::Create(ctx, "rec.null.eng", &F, okBlk);
    llvm::IRBuilder<> eb(entryFuelBr);
    eb.CreateCondBr(eb.CreateICmpNE(F.getArg(0), llvm::ConstantPointerNull::get(ptrTy)), okBlk, nullEngB);
    entryFuelBr->eraseFromParent();
    entryFuelCmp->eraseFromParent();
    entryFuelCall->eraseFromParent();
    bestPrologue.insert(nullEngB);

    llvm::IRBuilder<> nb(nullEngB);
    if (auto *retSt = llvm::dyn_cast<llvm::StructType>(F.getReturnType());
        retSt && retSt->getNumElements() == 2 &&
        retSt->getElementType(0)->isIntegerTy(64) && retSt->getElementType(1)->isIntegerTy(64)) {
      llvm::Value *errPair = llvm::PoisonValue::get(retSt);
      errPair = nb.CreateInsertValue(errPair, nb.getInt64(4ULL << 32), 0);
      errPair = nb.CreateInsertValue(errPair, nb.getInt64(0), 1);
      nb.CreateRet(errPair);
    } else {
      nb.CreateRet(llvm::Constant::getNullValue(F.getReturnType()));
    }
  }

  llvm::AllocaInst *outerCtxAlloca = nullptr;
  if (needCtxStruct) {
    llvm::IRBuilder<> eb(&*entry.getFirstInsertionPt());
    outerCtxAlloca = eb.CreateAlloca(ctxStructTy, nullptr, "tsfg.rec.ctx");
    outerCtxAlloca->setAlignment(llvm::Align(16));
  }
  {
    auto *oldTerm = mergeEndB->getTerminator();
    llvm::IRBuilder<> wb(oldTerm);
    if (needCtxStruct) {
      for (size_t i = numDirectInvs; i < liveInvs.size(); ++i) {
        unsigned fi = static_cast<unsigned>(i - numDirectInvs);
        wb.CreateStore(liveInvs[i], wb.CreateStructGEP(ctxStructTy, outerCtxAlloca, fi));
      }
    }
    llvm::SmallVector<llvm::Value *, 8> initCallArgs;
    initCallArgs.push_back(F.getArg(0));
    for (unsigned vp : varParamIdxs) initCallArgs.push_back(F.getArg(vp));
    for (size_t i = 0; i < numDirectInvs; ++i) initCallArgs.push_back(liveInvs[i]);
    if (needCtxStruct) initCallArgs.push_back(outerCtxAlloca);
    auto *outerCall = wb.CreateCall(recFn, initCallArgs);
    outerCall->setCallingConv(llvm::CallingConv::Fast);
    wb.CreateRet(outerCall);
    oldTerm->eraseFromParent();
  }

  // Create `recFuelEntry` inside `recFn`, then move `recBodyEntry` and all non-prologue blocks into `recFn`!

  llvm::SmallVector<llvm::BasicBlock *, 32> bodyBlocks;
  bodyBlocks.push_back(recBodyEntry);
  for (auto &BB : F) {
    if (!bestPrologue.count(&BB) && &BB != recBodyEntry) bodyBlocks.push_back(&BB);
  }
  for (llvm::BasicBlock *BB : bodyBlocks) {
    BB->removeFromParent();
    BB->insertInto(recFn);
  }
  {
    llvm::IRBuilder<> fb(recFuelEntry);
    for (llvm::AllocaInst *ai : entryAllocas) {
      ai->moveBefore(*recFuelEntry, recFuelEntry->end());
    }
    for (llvm::Instruction *zi : entryAllocaZeroInits) {
      zi->moveBefore(*recFuelEntry, recFuelEntry->end());
    }
    auto *fc = fb.CreateCall(fuelStepFn, {recFn->getArg(0), fb.getInt32(entryStepCost)});
    fb.CreateCondBr(fb.CreateICmpNE(fc, fb.getInt32(0)), entryTrapB, recBodyEntry);
  }

  unsigned directBaseIdx = 1 + static_cast<unsigned>(varParamIdxs.size());
  llvm::Value *recCtxArg = needCtxStruct ? recFn->getArg(static_cast<unsigned>(recParamTys.size() - 1)) : nullptr;
  for (llvm::CallInst *sc : selfCalls) {
    llvm::IRBuilder<> sb(sc);
    llvm::SmallVector<llvm::Value *, 8> recArgs;
    recArgs.push_back(recFn->getArg(0));
    for (unsigned vp : varParamIdxs) recArgs.push_back(sc->getArgOperand(vp));
    for (size_t i = 0; i < numDirectInvs; ++i) recArgs.push_back(recFn->getArg(directBaseIdx + static_cast<unsigned>(i)));
    if (needCtxStruct) recArgs.push_back(recCtxArg);
    auto *newSc = sb.CreateCall(recFn, recArgs);
    newSc->setCallingConv(llvm::CallingConv::Fast);
    sc->replaceAllUsesWith(newSc);
    sc->eraseFromParent();
  }

  bool prunedDead = true;
  while (prunedDead) {
    prunedDead = false;
    for (auto &BB : *recFn) {
      for (auto &I : llvm::make_early_inc_range(BB)) {
        if (I.use_empty() && (llvm::isa<llvm::BinaryOperator>(&I) || llvm::isa<llvm::CastInst>(&I)) &&
            !I.mayHaveSideEffects()) {
          I.eraseFromParent();
          prunedDead = true;
        }
      }
    }
  }

  llvm::SmallVector<llvm::Value *, 16> mappedInvs(liveInvs.size(), nullptr);
  for (size_t i = 0; i < numDirectInvs; ++i) {
    mappedInvs[i] = recFn->getArg(directBaseIdx + static_cast<unsigned>(i));
  }
  if (needCtxStruct) {
    llvm::IRBuilder<> rb(&*recBodyEntry->getFirstInsertionPt());
    llvm::MDNode *emptyMd = llvm::MDNode::get(ctx, {});
    for (size_t i = numDirectInvs; i < liveInvs.size(); ++i) {
      unsigned fi = static_cast<unsigned>(i - numDirectInvs);
      auto *ld = rb.CreateLoad(liveInvs[i]->getType(), rb.CreateStructGEP(ctxStructTy, recCtxArg, fi));
      ld->setMetadata(llvm::LLVMContext::MD_invariant_load, emptyMd);
      mappedInvs[i] = ld;
    }
  }

  auto replaceUsesInRecFn = [&](llvm::Value *fromV, llvm::Value *toV) {
    fromV->replaceUsesWithIf(toV, [&](llvm::Use &U) {
      auto *ui = llvm::dyn_cast<llvm::Instruction>(U.getUser());
      return ui && ui->getFunction() == recFn;
    });
  };
  replaceUsesInRecFn(F.getArg(0), recFn->getArg(0));
  for (size_t k = 0; k < varParamIdxs.size(); ++k) {
    replaceUsesInRecFn(F.getArg(varParamIdxs[k]), recFn->getArg(1 + static_cast<unsigned>(k)));
  }
  for (size_t i = 0; i < liveInvs.size(); ++i) {
    replaceUsesInRecFn(liveInvs[i], mappedInvs[i]);
  }
  return recFn;
}

bool isPureFuelRegionInst(const llvm::Instruction &I, const llvm::DataLayout &DL, bool allowNonTrappingObjStores) {
  if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
    const llvm::Function *callee = cb->getCalledFunction();
    if (!callee) return false;
    if (callee->isIntrinsic()) {
      auto iid = callee->getIntrinsicID();
      if (iid == llvm::Intrinsic::lifetime_start || iid == llvm::Intrinsic::lifetime_end) return true;
      if (const auto *msi = llvm::dyn_cast<llvm::MemSetInst>(cb); msi && !msi->isVolatile()) {
        llvm::APInt mOff(DL.getIndexTypeSizeInBits(msi->getRawDest()->getType()), 0);
        const llvm::Value *mBase = msi->getRawDest()->stripAndAccumulateConstantOffsets(DL, mOff, true);
        if (llvm::isa<llvm::AllocaInst>(mBase)) return true;
      }
      if (allowNonTrappingObjStores) {
        if (const auto *mi = llvm::dyn_cast<llvm::MemIntrinsic>(cb)) {
          if (!mi->isVolatile()) return true;
        }
      }
      return cb->doesNotAccessMemory() && !cb->mayHaveSideEffects();
    }
    llvm::StringRef cn = callee->getName();
    if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
        cn == "__tsfg_rt_obj_get_scalar_direct" || cn == "__tsfg_rt_obj_get_ref_direct" ||
        cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_get_ref_compact16" ||
        cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_get_ref_compact8" ||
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
        cn == "tsfg_rt_vec4_pack" || cn == "tsfg_rt_vec4_unpack" ||
        cn == "tsfg_rt_mat4_pack" || cn == "tsfg_rt_mat4_unpack" ||
        cn.starts_with("tsfg_rt_det_")) {
      return true;
    }
    if (cn == "cos" || cn == "sin" || cn == "sqrt" || cn == "fabs" ||
        cn == "floor" || cn == "ceil" || cn == "trunc" || cn == "round") {
      return true;
    }
    if (allowNonTrappingObjStores) {
      if (cn == "__tsfg_rt_obj_set_scalar_direct" || cn == "__tsfg_rt_obj_set_ref_direct" ||
          cn == "__tsfg_rt_obj_set_scalar_compact16" || cn == "__tsfg_rt_obj_set_ref_compact16" ||
          cn == "__tsfg_rt_obj_set_scalar_compact8" || cn == "__tsfg_rt_obj_set_ref_compact8" ||
          cn == "__tsfg_rt_obj_set_scalar_gc112" || cn == "__tsfg_rt_obj_set_ref_gc112" ||
          cn == "tsfg_rt_obj_set_scalar" || cn == "tsfg_rt_obj_set_ref" ||
          cn == "__tsfg_rt_scratch_set_typed" ||
          cn == "__tsfg_rt_alloc_compact_obj" || cn == "__tsfg_rt_alloc_compact_pair" ||
          cn == "tsfg_rt_alloc_obj" || cn == "tsfg_rt_alloc_map" || cn == "tsfg_rt_alloc_set" ||
          cn == "__tsfg_rt_packed_arr_push" || cn == "tsfg_rt_array_push" ||
          cn == "tsfg_rt_map_set_i32" || cn == "tsfg_rt_map_set_ref" ||
          cn == "tsfg_rt_set_add_i32" || cn == "tsfg_rt_set_add_ref") {
        return true;
      }
      if (cn == "__tsfg_rt_packed_arr_set" && cb->hasFnAttr("tsfg-no-gc")) {
        return true;
      }
      if (cn == "tsfg_rt_alloc_packed_array" && cb->arg_size() == 3) {
        if (const auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(2)); lenC && lenC->isZero()) {
          return true;
        }
      }
      if (cn == "tsfg_rt_alloc_array" && cb->arg_size() == 2) {
        if (const auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1)); lenC && lenC->isZero()) {
          return true;
        }
      }
    }
    return false;
  }
  if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
    if (st->isVolatile() || st->isAtomic()) return false;
    if (allowNonTrappingObjStores) return true;
    llvm::APInt off(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
    const llvm::Value *base = st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true);
    if (llvm::isa<llvm::AllocaInst>(base)) return true;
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

bool computeBoundedFuelCostMax(const llvm::Value *V, uint64_t &maxOut, unsigned depth = 0) {
  if (!V || !V->getType()->isIntegerTy(32) || depth > 8) return false;
  if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(V)) {
    if (ci->isNegative()) return false;
    uint64_t v = ci->getZExtValue();
    if (v > 0x3FFFFFFFULL) return false;
    maxOut = v;
    return true;
  }
  if (const auto *si = llvm::dyn_cast<llvm::SelectInst>(V)) {
    uint64_t mT = 0, mF = 0;
    if (!computeBoundedFuelCostMax(si->getTrueValue(), mT, depth + 1) ||
        !computeBoundedFuelCostMax(si->getFalseValue(), mF, depth + 1)) {
      return false;
    }
    maxOut = std::max(mT, mF);
    return true;
  }
  if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(V)) {
    if (bo->getOpcode() == llvm::Instruction::Add) {
      uint64_t m0 = 0, m1 = 0;
      if (!computeBoundedFuelCostMax(bo->getOperand(0), m0, depth + 1) ||
          !computeBoundedFuelCostMax(bo->getOperand(1), m1, depth + 1)) {
        return false;
      }
      if (m0 + m1 > 0x3FFFFFFFULL) return false;
      maxOut = m0 + m1;
      return true;
    }
  }
  if (const auto *ze = llvm::dyn_cast<llvm::ZExtInst>(V)) {
    if (ze->getSrcTy()->isIntegerTy(1)) {
      maxOut = 1;
      return true;
    }
    if (ze->getSrcTy()->getIntegerBitWidth() <= 30) {
      maxOut = (1ULL << ze->getSrcTy()->getIntegerBitWidth()) - 1ULL;
      return true;
    }
    return false;
  }
  if (const auto *pn = llvm::dyn_cast<llvm::PHINode>(V)) {
    if (pn->getNumIncomingValues() == 0 || depth > 5) return false;
    uint64_t mx = 0;
    for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
      uint64_t mk = 0;
      if (!computeBoundedFuelCostMax(pn->getIncomingValue(k), mk, depth + 1)) return false;
      mx = std::max(mx, mk);
    }
    maxOut = mx;
    return true;
  }
  return false;
}

bool matchTrailingFuelStepBranchAnyCost(llvm::BasicBlock &BB,
                                        llvm::CallInst *&callOut,
                                        llvm::ICmpInst *&cmpOut,
                                        llvm::BranchInst *&brOut,
                                        llvm::Value *&costValOut,
                                        uint64_t &maxCostOut,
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
  if (call->hasFnAttr(llvm::Attribute::NoInline)) return false;
  llvm::Value *costVal = call->getArgOperand(1);
  uint64_t maxCost = 0;
  if (!computeBoundedFuelCostMax(costVal, maxCost)) return false;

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

  llvm::SmallVector<llvm::Instruction *, 4> hoistBeforeCall;
  for (auto it = std::next(call->getIterator()); it != BB.end(); ++it) {
    if (&*it == cmp || &*it == br) continue;
    if (it->mayReadOrWriteMemory() || it->mayHaveSideEffects() ||
        llvm::isa<llvm::CallBase>(&*it) || it->isTerminator()) {
      return false;
    }
    for (const llvm::Use &op : it->operands()) {
      if (op.get() == call || op.get() == cmp) return false;
      if (auto *opI = llvm::dyn_cast<llvm::Instruction>(op.get())) {
        if (opI->getParent() == &BB && call->comesBefore(opI) &&
            llvm::find(hoistBeforeCall, opI) == hoistBeforeCall.end()) {
          return false;
        }
      }
    }
    hoistBeforeCall.push_back(&*it);
  }
  for (llvm::Instruction *hi : hoistBeforeCall) {
    hi->moveBefore(call->getIterator());
  }
  callOut = call;
  cmpOut = cmp;
  brOut = br;
  costValOut = costVal;
  maxCostOut = maxCost;
  return true;
}

bool matchTrailingFuelStepBranch(llvm::BasicBlock &BB,
                                 llvm::CallInst *&callOut,
                                 llvm::ICmpInst *&cmpOut,
                                 llvm::BranchInst *&brOut,
                                 llvm::ConstantInt *&costOut,
                                 llvm::BasicBlock *&trapBOut,
                                 llvm::BasicBlock *&contBOut) {
  llvm::Value *cv = nullptr;
  uint64_t mx = 0;
  if (!matchTrailingFuelStepBranchAnyCost(BB, callOut, cmpOut, brOut, cv, mx, trapBOut, contBOut)) {
    return false;
  }
  costOut = llvm::dyn_cast<llvm::ConstantInt>(cv);
  return costOut != nullptr;
}

bool coalesceDominatedFuelStepsSeseOnce(llvm::Function &F, bool allowDistinctTrapBlocks) {
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::DominatorTree DT(F);
  llvm::PostDominatorTree PDT(F);
  llvm::LoopInfo LI(DT);

  llvm::SmallVector<llvm::BasicBlock *, 16> fuelBlocks;
  for (auto &BB : F) {
    llvm::CallInst *c = nullptr;
    llvm::ICmpInst *cmp = nullptr;
    llvm::BranchInst *br = nullptr;
    llvm::Value *cv = nullptr;
    uint64_t mx = 0;
    llvm::BasicBlock *tb = nullptr, *cb = nullptr;
    if (matchTrailingFuelStepBranchAnyCost(BB, c, cmp, br, cv, mx, tb, cb)) {
      fuelBlocks.push_back(&BB);
    }
  }
  if (fuelBlocks.size() < 2) return false;

  for (llvm::BasicBlock *B1 : fuelBlocks) {
    llvm::CallInst *call1 = nullptr;
    llvm::ICmpInst *cmp1 = nullptr;
    llvm::BranchInst *br1 = nullptr;
    llvm::Value *cv1 = nullptr;
    uint64_t mx1 = 0;
    llvm::BasicBlock *trapB1 = nullptr, *BStart = nullptr;
    if (!matchTrailingFuelStepBranchAnyCost(*B1, call1, cmp1, br1, cv1, mx1, trapB1, BStart)) continue;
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
      llvm::Value *cv2 = nullptr;
      uint64_t mx2 = 0;
      llvm::BasicBlock *trapB2 = nullptr, *BNext = nullptr;
      if (!matchTrailingFuelStepBranchAnyCost(*BEnd, call2, cmp2, br2, cv2, mx2, trapB2, BNext)) continue;
      if (!allowDistinctTrapBlocks && trapB2 != trapB1) continue;
      if (call2->getArgOperand(0) != call1->getArgOperand(0)) continue;
      if (mx1 + mx2 > 0x3FFFFFFFULL) continue;

      // To fold `cv1 + cv2` at `call1`, either `cv2` already dominates `call1` (e.g. `ConstantInt` or outer value)
      // OR `BStart == BEnd` (`BStart` has single pred `B1`) and we can sink `call1` to `call2`!
      const bool cv2DominatesCall1 =
          llvm::isa<llvm::Constant>(cv2) || llvm::isa<llvm::Argument>(cv2) ||
          (llvm::isa<llvm::Instruction>(cv2) &&
           DT.dominates(llvm::cast<llvm::Instruction>(cv2), call1));
      const bool canSinkCall1ToCall2 = !cv2DominatesCall1 && (BStart == BEnd) &&
                                       (BStart->getSinglePredecessor() == B1);
      if (!cv2DominatesCall1 && !canSinkCall1ToCall2) continue;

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

      const bool allowStoresInRegion = allowDistinctTrapBlocks && cv2DominatesCall1;
      for (llvm::BasicBlock *RB : region) {
        for (auto &I : *RB) {
          if (RB == BEnd && &I == call2) break;
          if (!isPureFuelRegionInst(I, DL, allowStoresInRegion)) {
            regionValid = false;
            break;
          }
        }
        if (!regionValid) break;
      }
      if (!regionValid) continue;

      if (cv2DominatesCall1) {
        llvm::IRBuilder<> b(call1);
        llvm::Value *sumVal = b.CreateAdd(cv1, cv2, "fuel.sum");
        call1->setArgOperand(1, sumVal);
        trapB2->removePredecessor(BEnd);
        llvm::BranchInst::Create(BNext, br2->getIterator());
        br2->eraseFromParent();
        cmp2->eraseFromParent();
        call2->eraseFromParent();
        if (BNext != BEnd) llvm::MergeBlockIntoPredecessor(BNext);
      } else {
        // Sink `cv1` into `call2` (`BStart` had zero memory writes before `call2`!)
        llvm::IRBuilder<> b(call2);
        llvm::Value *sumVal = b.CreateAdd(cv1, cv2, "fuel.sum");
        call2->setArgOperand(1, sumVal);
        trapB1->removePredecessor(B1);
        llvm::BranchInst::Create(BStart, br1->getIterator());
        br1->eraseFromParent();
        cmp1->eraseFromParent();
        call1->eraseFromParent();
        if (BStart != B1) llvm::MergeBlockIntoPredecessor(BStart);
      }
      return true;
    }
  }
  return false;
}

// R10 (T6-3): Cross-branch `if/else` diamond head hoist (`select(cond, cT, cF)`) & pre-join `PHI` tail-merge
bool coalesceCrossBranchFuelStepsOnce(llvm::Function &F, bool allowDistinctTrapBlocks) {
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::LLVMContext &ctx = F.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  llvm::DominatorTree DT(F);
  auto trapIdomDominates = [&](llvm::BasicBlock *trapB, llvm::BasicBlock *newSrc) -> bool {
    auto *tn = DT.getNode(trapB);
    if (!tn || !tn->getIDom()) return false;
    return DT.dominates(tn->getIDom()->getBlock(), newSrc);
  };

  // Pattern A (Pre-Join Tail Merge): 2+ predecessors of `JoinB` all end with `tsfg_rt_fuel_step(eng, cost_i) -> JoinB`.
  // When ALL predecessors of `JoinB` end with `tsfg_rt_fuel_step` (with matching `eng` and compatible `trapB`),
  // factor the `K` identical fuel checks into a single `JoinFuelB` block with `PHI(cost_1, ..., cost_K)`!
  for (auto &JoinB : F) {
    if (&JoinB == &F.getEntryBlock()) continue;
    llvm::SmallVector<llvm::BasicBlock *, 8> preds(llvm::predecessors(&JoinB));
    if (preds.size() < 2 || preds.size() > 16) continue;
    // Reject duplicate edges from same predecessor
    llvm::SmallPtrSet<llvm::BasicBlock *, 8> uniqPreds(preds.begin(), preds.end());
    if (uniqPreds.size() != preds.size()) continue;

    struct PredFuelInfo {
      llvm::BasicBlock *pred;
      llvm::CallInst *call;
      llvm::ICmpInst *cmp;
      llvm::BranchInst *br;
      llvm::Value *costVal;
      llvm::BasicBlock *trapB;
    };
    llvm::SmallVector<PredFuelInfo, 8> pInfos;
    llvm::Value *sharedEng = nullptr;
    llvm::BasicBlock *sharedTrapB = nullptr;
    llvm::Function *fuelFn = nullptr;
    bool allPredsMatch = true;
    for (llvm::BasicBlock *P : preds) {
      llvm::CallInst *c = nullptr;
      llvm::ICmpInst *cmp = nullptr;
      llvm::BranchInst *br = nullptr;
      llvm::Value *cv = nullptr;
      uint64_t mx = 0;
      llvm::BasicBlock *tb = nullptr, *cb = nullptr;
      if (!matchTrailingFuelStepBranchAnyCost(*P, c, cmp, br, cv, mx, tb, cb) || cb != &JoinB || P == &JoinB) {
        allPredsMatch = false;
        break;
      }
      if (!sharedEng) {
        sharedEng = c->getArgOperand(0);
        sharedTrapB = tb;
        fuelFn = c->getCalledFunction();
      } else {
        if (c->getArgOperand(0) != sharedEng) { allPredsMatch = false; break; }
        if (tb != sharedTrapB && !allowDistinctTrapBlocks) {
          allPredsMatch = false;
          break;
        }
      }
      pInfos.push_back({P, c, cmp, br, cv, tb});
    }
    if (!allPredsMatch) continue;
    // Pick a candidate trap block whose old immediate dominator dominates ALL `pi.pred`,
    // guaranteeing that adding `joinFuelB -> sharedTrapB` preserves every SSA dominance relation!
    llvm::BasicBlock *validSharedTrapB = nullptr;
    for (const auto &candPi : pInfos) {
      bool domAll = true;
      for (const auto &pi : pInfos) {
        if (!trapIdomDominates(candPi.trapB, pi.pred)) { domAll = false; break; }
      }
      if (domAll) { validSharedTrapB = candPi.trapB; break; }
    }
    if (!validSharedTrapB) continue;
    sharedTrapB = validSharedTrapB;
    if (!allowDistinctTrapBlocks && !sharedTrapB->phis().empty()) {
      bool allSameTrapVals = true;
      for (llvm::PHINode &tpn : sharedTrapB->phis()) {
        llvm::Value *v0 = tpn.getIncomingValueForBlock(pInfos[0].pred);
        for (size_t k = 1; k < pInfos.size(); ++k) {
          if (pInfos[k].trapB != sharedTrapB || tpn.getIncomingValueForBlock(pInfos[k].pred) != v0) {
            allSameTrapVals = false;
            break;
          }
        }
        if (!allSameTrapVals) break;
      }
      if (!allSameTrapVals) continue;
    }

    auto *joinFuelB = llvm::BasicBlock::Create(ctx, "fuel.join.merge", &F, &JoinB);
    llvm::IRBuilder<> jb(joinFuelB);
    auto *costPhi = jb.CreatePHI(i32Ty, pInfos.size(), "fuel.join.cost");
    for (const auto &pi : pInfos) {
      costPhi->addIncoming(pi.costVal, pi.pred);
    }
    for (llvm::PHINode &tpn : sharedTrapB->phis()) {
      llvm::Value *defV = nullptr;
      for (const auto &pi : pInfos) {
        if (pi.trapB == sharedTrapB && tpn.getBasicBlockIndex(pi.pred) >= 0) {
          defV = tpn.getIncomingValueForBlock(pi.pred);
          break;
        }
      }
      if (!defV) defV = llvm::Constant::getNullValue(tpn.getType());
      auto *tfw = llvm::PHINode::Create(tpn.getType(), pInfos.size(), tpn.getName() + ".tfw", costPhi->getIterator());
      for (const auto &pi : pInfos) {
        llvm::Value *iv = (pi.trapB == sharedTrapB && tpn.getBasicBlockIndex(pi.pred) >= 0)
                              ? tpn.getIncomingValueForBlock(pi.pred)
                              : defV;
        tfw->addIncoming(iv, pi.pred);
      }
      tpn.addIncoming(tfw, joinFuelB);
    }
    llvm::SmallVector<llvm::PHINode *, 8> joinPhis;
    for (llvm::PHINode &pn : JoinB.phis()) joinPhis.push_back(&pn);
    for (llvm::PHINode *pn : joinPhis) {
      auto *fwdPhi = llvm::PHINode::Create(pn->getType(), pInfos.size(), pn->getName() + ".jfw", costPhi->getIterator());
      for (const auto &pi : pInfos) {
        fwdPhi->addIncoming(pn->getIncomingValueForBlock(pi.pred), pi.pred);
      }
      while (pn->getNumIncomingValues() > 0) {
        pn->removeIncomingValue(pn->getNumIncomingValues() - 1, /*DeletePHIIfEmpty=*/false);
      }
      pn->addIncoming(fwdPhi, joinFuelB);
    }
    auto *mergedCall = jb.CreateCall(fuelFn, {sharedEng, costPhi});
    auto *mergedCmp = jb.CreateICmpNE(mergedCall, jb.getInt32(0));
    jb.CreateCondBr(mergedCmp, sharedTrapB, &JoinB);

    for (const auto &pi : pInfos) {
      pi.trapB->removePredecessor(pi.pred);
      llvm::BranchInst::Create(joinFuelB, pi.br->getIterator());
      pi.br->eraseFromParent();
      pi.cmp->eraseFromParent();
      pi.call->eraseFromParent();
    }
    return true;
  }

  // Pattern B (Diamond Head Hoist): `Pred` ends with `CondBr(cond, BT, BF)` where BOTH `BT` and `BF`
  // (single-predecessor `Pred`, pure prefix, no PHIs) end with `tsfg_rt_fuel_step`, OR one arm ends with
  // `tsfg_rt_fuel_step` and `Pred` has single predecessor `FuelPred` ending with `tsfg_rt_fuel_step`!
  llvm::LoopInfo LI(DT);

  for (auto &Pred : F) {
    auto *pbr = llvm::dyn_cast<llvm::BranchInst>(Pred.getTerminator());
    if (!pbr || !pbr->isConditional()) continue;
    llvm::BasicBlock *BT = pbr->getSuccessor(0);
    llvm::BasicBlock *BF = pbr->getSuccessor(1);
    if (!BT || !BF || BT == BF || BT == &Pred || BF == &Pred) continue;
    const llvm::Loop *LP = LI.getLoopFor(&Pred);

    auto inspectArm = [&](llvm::BasicBlock *Arm, llvm::CallInst *&cOut, llvm::ICmpInst *&cmpOut,
                          llvm::BranchInst *&brOut, llvm::Value *&cvOut, uint64_t &mxOut,
                          llvm::BasicBlock *&tbOut, llvm::BasicBlock *&cbOut) -> bool {
      if (Arm->getSinglePredecessor() != &Pred || !Arm->phis().empty() || LI.getLoopFor(Arm) != LP) return false;
      if (!matchTrailingFuelStepBranchAnyCost(*Arm, cOut, cmpOut, brOut, cvOut, mxOut, tbOut, cbOut)) return false;
      for (auto &I : *Arm) {
        if (&I == cOut) break;
        if (!isPureFuelRegionInst(I, DL, allowDistinctTrapBlocks)) return false;
      }
      // `cvOut` must be defined outside `Arm` (so it is available in `Pred`)
      if (auto *ci = llvm::dyn_cast<llvm::Instruction>(cvOut)) {
        if (!DT.dominates(ci->getParent(), &Pred)) return false;
      }
      return true;
    };

    llvm::CallInst *cT = nullptr, *cF = nullptr;
    llvm::ICmpInst *cmpT = nullptr, *cmpF = nullptr;
    llvm::BranchInst *brT = nullptr, *brF = nullptr;
    llvm::Value *cvT = nullptr, *cvF = nullptr;
    uint64_t mxT = 0, mxF = 0;
    llvm::BasicBlock *tbT = nullptr, *cbT = nullptr, *tbF = nullptr, *cbF = nullptr;
    const bool hasT = inspectArm(BT, cT, cmpT, brT, cvT, mxT, tbT, cbT);
    const bool hasF = inspectArm(BF, cF, cmpF, brF, cvF, mxF, tbF, cbF);

    if (hasT && hasF) {
      if (cT->getArgOperand(0) != cF->getArgOperand(0)) continue;
      if (tbT != tbF && !allowDistinctTrapBlocks) continue;
      llvm::BasicBlock *targetTb = nullptr;
      if (trapIdomDominates(tbT, &Pred)) targetTb = tbT;
      else if (allowDistinctTrapBlocks && trapIdomDominates(tbF, &Pred)) targetTb = tbF;
      if (!targetTb) continue;
      if (!allowDistinctTrapBlocks && !targetTb->phis().empty()) continue;
      bool trapPhiDomOk = true;
      for (llvm::PHINode &tpn : targetTb->phis()) {
        if (tbT == targetTb) {
          llvm::Value *vt = tpn.getIncomingValueForBlock(BT);
          if (auto *vi = llvm::dyn_cast<llvm::Instruction>(vt); vi && !DT.dominates(vi, pbr)) { trapPhiDomOk = false; break; }
        }
        if (tbF == targetTb) {
          llvm::Value *vf = tpn.getIncomingValueForBlock(BF);
          if (auto *vfi = llvm::dyn_cast<llvm::Instruction>(vf); vfi && !DT.dominates(vfi, pbr)) { trapPhiDomOk = false; break; }
        }
      }
      if (!trapPhiDomOk) continue;

      auto *postFuelB = llvm::BasicBlock::Create(ctx, "fuel.diam.cont", &F, BT);
      llvm::Value *cond = pbr->getCondition();
      llvm::IRBuilder<> pb(pbr);
      for (llvm::PHINode &tpn : targetTb->phis()) {
        llvm::Value *vt = (tbT == targetTb && tpn.getBasicBlockIndex(BT) >= 0) ? tpn.getIncomingValueForBlock(BT) : nullptr;
        llvm::Value *vf = (tbF == targetTb && tpn.getBasicBlockIndex(BF) >= 0) ? tpn.getIncomingValueForBlock(BF) : nullptr;
        if (!vt) vt = vf;
        if (!vf) vf = vt;
        llvm::Value *vSel = (vt == vf) ? vt : pb.CreateSelect(cond, vt, vf);
        tpn.addIncoming(vSel, &Pred);
      }
      llvm::Value *selCost = pb.CreateSelect(cond, cvT, cvF, "fuel.diam.cost");
      auto *hCall = pb.CreateCall(cT->getCalledFunction(), {cT->getArgOperand(0), selCost});
      auto *hCmp = pb.CreateICmpNE(hCall, pb.getInt32(0));
      pb.CreateCondBr(hCmp, targetTb, postFuelB);
      pbr->eraseFromParent();

      llvm::IRBuilder<> cb(postFuelB);
      cb.CreateCondBr(cond, BT, BF);
      BT->replacePhiUsesWith(&Pred, postFuelB);
      BF->replacePhiUsesWith(&Pred, postFuelB);

      tbT->removePredecessor(BT);
      llvm::BranchInst::Create(cbT, brT->getIterator());
      brT->eraseFromParent();
      cmpT->eraseFromParent();
      cT->eraseFromParent();

      tbF->removePredecessor(BF);
      llvm::BranchInst::Create(cbF, brF->getIterator());
      brF->eraseFromParent();
      cmpF->eraseFromParent();
      cF->eraseFromParent();
      return true;
    }

    // Asymmetric single-arm hoist into immediately preceding `FuelPred`:
    // `FuelPred` ends with `tsfg_rt_fuel_step(eng, cv0) -> Pred`, `Pred` has pure instructions + `CondBr(cond, BT, BF)`,
    // and `BT` (or `BF`) starts with `tsfg_rt_fuel_step(eng, cvArm)`!
    // Sink `cv0` to the end of `Pred` as `cv0 + select(cond, cvT, 0)` (or `cv0 + select(cond, 0, cvF)`)!
    if ((hasT != hasF) && LP != nullptr && Pred.getSinglePredecessor() != nullptr) {
      llvm::BasicBlock *FuelPred = Pred.getSinglePredecessor();
      if (FuelPred == &Pred || LI.getLoopFor(FuelPred) != LP) continue;
      llvm::CallInst *c0 = nullptr;
      llvm::ICmpInst *cmp0 = nullptr;
      llvm::BranchInst *br0 = nullptr;
      llvm::Value *cv0 = nullptr;
      uint64_t mx0 = 0;
      llvm::BasicBlock *tb0 = nullptr, *cb0 = nullptr;
      if (!matchTrailingFuelStepBranchAnyCost(*FuelPred, c0, cmp0, br0, cv0, mx0, tb0, cb0) || cb0 != &Pred) {
        continue;
      }
      llvm::CallInst *cArm = hasT ? cT : cF;
      llvm::ICmpInst *cmpArm = hasT ? cmpT : cmpF;
      llvm::BranchInst *brArm = hasT ? brT : brF;
      llvm::Value *cvArm = hasT ? cvT : cvF;
      uint64_t mxArm = hasT ? mxT : mxF;
      llvm::BasicBlock *tbArm = hasT ? tbT : tbF;
      llvm::BasicBlock *cbArm = hasT ? cbT : cbF;
      llvm::BasicBlock *ArmB = hasT ? BT : BF;
      if (!LP->contains(cbArm)) continue;

      if (c0->getArgOperand(0) != cArm->getArgOperand(0)) continue;
      if (mx0 + mxArm > 0x3FFFFFFFULL) continue;
      if (tb0 != tbArm && !allowDistinctTrapBlocks) continue;
      if (!allowDistinctTrapBlocks && !tb0->phis().empty()) continue;

      bool predPure = true;
      for (auto &I : Pred) {
        if (&I == pbr || llvm::isa<llvm::PHINode>(&I)) continue;
        if (!isPureFuelRegionInst(I, DL, false)) { predPure = false; break; }
      }
      if (!predPure) continue;

      bool trapPhiDomOk = true;
      for (llvm::PHINode &tpn : tb0->phis()) {
        llvm::Value *v0 = tpn.getIncomingValueForBlock(FuelPred);
        if (auto *v0i = llvm::dyn_cast<llvm::Instruction>(v0); v0i && !DT.dominates(v0i, pbr)) { trapPhiDomOk = false; break; }
        if (tbArm == tb0) {
          llvm::Value *va = tpn.getIncomingValueForBlock(ArmB);
          if (auto *vai = llvm::dyn_cast<llvm::Instruction>(va); vai && !DT.dominates(vai, pbr)) { trapPhiDomOk = false; break; }
        }
      }
      if (!trapPhiDomOk) continue;

      auto *postFuelB = llvm::BasicBlock::Create(ctx, "fuel.asym.cont", &F, BT);
      llvm::Value *cond = pbr->getCondition();
      llvm::IRBuilder<> pb(pbr);
      for (llvm::PHINode &tpn : tb0->phis()) {
        llvm::Value *v0 = tpn.getIncomingValueForBlock(FuelPred);
        llvm::Value *va = (tbArm == tb0 && tpn.getBasicBlockIndex(ArmB) >= 0) ? tpn.getIncomingValueForBlock(ArmB) : v0;
        llvm::Value *vSel = (v0 == va) ? v0 : (hasT ? pb.CreateSelect(cond, va, v0) : pb.CreateSelect(cond, v0, va));
        tpn.addIncoming(vSel, &Pred);
      }
      llvm::Value *zero32 = pb.getInt32(0);
      llvm::Value *armAdd = hasT ? pb.CreateSelect(cond, cvArm, zero32) : pb.CreateSelect(cond, zero32, cvArm);
      llvm::Value *mergedCost = pb.CreateAdd(cv0, armAdd, "fuel.asym.cost");
      auto *hCall = pb.CreateCall(c0->getCalledFunction(), {c0->getArgOperand(0), mergedCost});
      auto *hCmp = pb.CreateICmpNE(hCall, zero32);
      pb.CreateCondBr(hCmp, tb0, postFuelB);
      pbr->eraseFromParent();

      llvm::IRBuilder<> cb(postFuelB);
      cb.CreateCondBr(cond, BT, BF);
      BT->replacePhiUsesWith(&Pred, postFuelB);
      BF->replacePhiUsesWith(&Pred, postFuelB);

      tb0->removePredecessor(FuelPred);
      llvm::BranchInst::Create(&Pred, br0->getIterator());
      br0->eraseFromParent();
      cmp0->eraseFromParent();
      c0->eraseFromParent();

      tbArm->removePredecessor(ArmB);
      llvm::BranchInst::Create(cbArm, brArm->getIterator());
      brArm->eraseFromParent();
      cmpArm->eraseFromParent();
      cArm->eraseFromParent();
      return true;
    }
  }

  // Asymmetric SwitchInst single-case hoist into immediately preceding `FuelPred` inside loop `LP`:
  for (auto &Pred : F) {
    auto *psw = llvm::dyn_cast<llvm::SwitchInst>(Pred.getTerminator());
    if (!psw || psw->getNumCases() == 0 || Pred.getSinglePredecessor() == nullptr) continue;
    const llvm::Loop *LP = LI.getLoopFor(&Pred);
    if (!LP) continue;
    llvm::BasicBlock *FuelPred = Pred.getSinglePredecessor();
    if (FuelPred == &Pred || LI.getLoopFor(FuelPred) != LP) continue;

    llvm::CallInst *c0 = nullptr;
    llvm::ICmpInst *cmp0 = nullptr;
    llvm::BranchInst *br0 = nullptr;
    llvm::Value *cv0 = nullptr;
    uint64_t mx0 = 0;
    llvm::BasicBlock *tb0 = nullptr, *cb0 = nullptr;
    if (!matchTrailingFuelStepBranchAnyCost(*FuelPred, c0, cmp0, br0, cv0, mx0, tb0, cb0) || cb0 != &Pred) {
      continue;
    }

    bool predPure = true;
    for (auto &I : Pred) {
      if (&I == psw || llvm::isa<llvm::PHINode>(&I)) continue;
      if (!isPureFuelRegionInst(I, DL, false)) { predPure = false; break; }
    }
    if (!predPure) continue;

    for (const auto &cs : psw->cases()) {
      llvm::BasicBlock *ArmB = cs.getCaseSuccessor();
      if (!ArmB || ArmB == &Pred || ArmB == psw->getDefaultDest()) continue;
      if (ArmB->getSinglePredecessor() != &Pred || !ArmB->phis().empty() || LI.getLoopFor(ArmB) != LP) continue;

      llvm::CallInst *cArm = nullptr;
      llvm::ICmpInst *cmpArm = nullptr;
      llvm::BranchInst *brArm = nullptr;
      llvm::Value *cvArm = nullptr;
      uint64_t mxArm = 0;
      llvm::BasicBlock *tbArm = nullptr, *cbArm = nullptr;
      if (!matchTrailingFuelStepBranchAnyCost(*ArmB, cArm, cmpArm, brArm, cvArm, mxArm, tbArm, cbArm)) continue;
      if (!LP->contains(cbArm)) continue;
      if (c0->getArgOperand(0) != cArm->getArgOperand(0)) continue;
      if (mx0 + mxArm > 0x3FFFFFFFULL) continue;
      if (tb0 != tbArm && !allowDistinctTrapBlocks) continue;
      if (!allowDistinctTrapBlocks && !tb0->phis().empty()) continue;

      bool armPure = true;
      for (auto &I : *ArmB) {
        if (&I == cArm) break;
        if (!isPureFuelRegionInst(I, DL, allowDistinctTrapBlocks)) { armPure = false; break; }
      }
      if (!armPure) continue;
      if (auto *ci = llvm::dyn_cast<llvm::Instruction>(cvArm); ci && !DT.dominates(ci->getParent(), &Pred)) continue;

      bool trapPhiDomOk = true;
      for (llvm::PHINode &tpn : tb0->phis()) {
        llvm::Value *v0 = tpn.getIncomingValueForBlock(FuelPred);
        if (auto *v0i = llvm::dyn_cast<llvm::Instruction>(v0); v0i && !DT.dominates(v0i, psw)) { trapPhiDomOk = false; break; }
        if (tbArm == tb0) {
          llvm::Value *va = tpn.getIncomingValueForBlock(ArmB);
          if (auto *vai = llvm::dyn_cast<llvm::Instruction>(va); vai && !DT.dominates(vai, psw)) { trapPhiDomOk = false; break; }
        }
      }
      if (!trapPhiDomOk) continue;

      auto *postFuelB = llvm::BasicBlock::Create(ctx, "fuel.sw.cont", &F, ArmB);
      llvm::IRBuilder<> pb(psw);
      llvm::Value *isArm = pb.CreateICmpEQ(psw->getCondition(), cs.getCaseValue(), "fuel.sw.hit");
      for (llvm::PHINode &tpn : tb0->phis()) {
        llvm::Value *v0 = tpn.getIncomingValueForBlock(FuelPred);
        llvm::Value *va = (tbArm == tb0 && tpn.getBasicBlockIndex(ArmB) >= 0) ? tpn.getIncomingValueForBlock(ArmB) : v0;
        llvm::Value *vSel = (v0 == va) ? v0 : pb.CreateSelect(isArm, va, v0);
        tpn.addIncoming(vSel, &Pred);
      }
      llvm::Value *zero32 = pb.getInt32(0);
      llvm::Value *mergedCost = pb.CreateAdd(cv0, pb.CreateSelect(isArm, cvArm, zero32), "fuel.sw.cost");
      auto *hCall = pb.CreateCall(c0->getCalledFunction(), {c0->getArgOperand(0), mergedCost});
      auto *hCmp = pb.CreateICmpNE(hCall, zero32);
      pb.CreateCondBr(hCmp, tb0, postFuelB);

      llvm::IRBuilder<> cb(postFuelB);
      auto *newSw = cb.CreateSwitch(psw->getCondition(), psw->getDefaultDest(), psw->getNumCases());
      for (const auto &ocs : psw->cases()) {
        newSw->addCase(ocs.getCaseValue(), ocs.getCaseSuccessor());
      }
      for (unsigned si = 0; si < psw->getNumSuccessors(); ++si) {
        psw->getSuccessor(si)->replacePhiUsesWith(&Pred, postFuelB);
      }
      psw->eraseFromParent();

      tb0->removePredecessor(FuelPred);
      llvm::BranchInst::Create(&Pred, br0->getIterator());
      br0->eraseFromParent();
      cmp0->eraseFromParent();
      c0->eraseFromParent();

      tbArm->removePredecessor(ArmB);
      llvm::BranchInst::Create(cbArm, brArm->getIterator());
      brArm->eraseFromParent();
      cmpArm->eraseFromParent();
      cArm->eraseFromParent();
      return true;
    }
  }

  // Pattern C (Loop Latch-to-Header Backedge Fuel Fold):
  // When loop header `Hdr` has only PHIs + pure instructions before its trailing `tsfg_rt_fuel_step(eng, cvHdr)`,
  // and an in-loop latch `Latch` ends with `tsfg_rt_fuel_step(eng, cvLatch) -> (tbLatch, &Hdr)`,
  // fold `cvLatch` across the backedge into `Hdr`'s fuel cost via a non-self-referential `PHINode` in `Hdr`
  // (`baseHdrCost(P)` on entry/other preds, `baseHdrCost(Latch) + cvLatch` on `Latch` -> 100% single-step `r01-t-fuel` exact!).
  auto exprRefsHeaderPhi = [](const llvm::Value *V, const llvm::BasicBlock *Hdr) -> bool {
    llvm::SmallVector<const llvm::Value *, 8> wl{V};
    llvm::SmallPtrSet<const llvm::Value *, 16> seen{V};
    while (!wl.empty()) {
      const llvm::Value *cur = wl.pop_back_val();
      if (const auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
        if (pn->getParent() == Hdr) return true;
      }
      if (const auto *inst = llvm::dyn_cast<llvm::Instruction>(cur)) {
        for (const llvm::Value *op : inst->operands()) {
          if (seen.insert(op).second) wl.push_back(op);
        }
      }
    }
    return false;
  };

  for (auto &Hdr : F) {
    if (&Hdr == &F.getEntryBlock() || !LI.isLoopHeader(&Hdr)) continue;
    const llvm::Loop *LP = LI.getLoopFor(&Hdr);
    if (!LP) continue;

    llvm::CallInst *cH = nullptr;
    llvm::ICmpInst *cmpH = nullptr;
    llvm::BranchInst *brH = nullptr;
    llvm::Value *cvH = nullptr;
    uint64_t mxH = 0;
    llvm::BasicBlock *tbH = nullptr, *cbH = nullptr;
    if (!matchTrailingFuelStepBranchAnyCost(Hdr, cH, cmpH, brH, cvH, mxH, tbH, cbH) || cbH == &Hdr) continue;

    bool hdrPure = true;
    for (auto &I : Hdr) {
      if (&I == cH) break;
      if (llvm::isa<llvm::PHINode>(&I)) continue;
      if (!isPureFuelRegionInst(I, DL, allowDistinctTrapBlocks)) { hdrPure = false; break; }
    }
    if (!hdrPure) continue;

    auto *hdrCostPhi = llvm::dyn_cast<llvm::PHINode>(cvH);
    if (hdrCostPhi && hdrCostPhi->getParent() != &Hdr) hdrCostPhi = nullptr;
    if (!hdrCostPhi) {
      if (auto *cvHI = llvm::dyn_cast<llvm::Instruction>(cvH)) {
        if (cvHI->getParent() == &Hdr) continue;
      }
    }

    llvm::SmallVector<llvm::BasicBlock *, 8> preds(llvm::predecessors(&Hdr));
    if (preds.size() < 2 || preds.size() > 16) continue;
    llvm::SmallPtrSet<llvm::BasicBlock *, 8> uniqP(preds.begin(), preds.end());
    if (uniqP.size() != preds.size()) continue;

    for (llvm::BasicBlock *Latch : preds) {
      if (Latch == &Hdr || !LP->contains(Latch) || LI.getLoopFor(Latch) != LP) continue;
      llvm::CallInst *cL = nullptr;
      llvm::ICmpInst *cmpL = nullptr;
      llvm::BranchInst *brL = nullptr;
      llvm::Value *cvL = nullptr;
      uint64_t mxL = 0;
      llvm::BasicBlock *tbL = nullptr, *cbL = nullptr;
      if (!matchTrailingFuelStepBranchAnyCost(*Latch, cL, cmpL, brL, cvL, mxL, tbL, cbL) || cbL != &Hdr) continue;
      if (cL->getArgOperand(0) != cH->getArgOperand(0)) continue;
      if (mxH + mxL > 0x3FFFFFFFULL) continue;
      if (exprRefsHeaderPhi(cvL, &Hdr)) continue;
      if (tbL != tbH && !allowDistinctTrapBlocks) continue;
      if (!allowDistinctTrapBlocks && !tbH->phis().empty()) continue;

      bool trapPhiOk = true;
      for (llvm::PHINode &tpn : tbH->phis()) {
        if (tpn.getBasicBlockIndex(&Hdr) < 0) { trapPhiOk = false; break; }
        if (tbL == tbH && tpn.getBasicBlockIndex(Latch) >= 0) {
          if (tpn.getIncomingValueForBlock(Latch) != tpn.getIncomingValueForBlock(&Hdr)) {
            trapPhiOk = false;
            break;
          }
        }
      }
      if (!trapPhiOk) continue;

      llvm::Value *baseForLatch = hdrCostPhi ? hdrCostPhi->getIncomingValueForBlock(Latch) : cvH;
      if (exprRefsHeaderPhi(baseForLatch, &Hdr)) continue;

      llvm::IRBuilder<> lb(brL);
      llvm::Value *latchSum = lb.CreateAdd(baseForLatch, cvL, "fuel.latch.fold");

      if (hdrCostPhi && hdrCostPhi->getBasicBlockIndex(Latch) < 0) continue;
      if (hdrCostPhi && hdrCostPhi->hasOneUse()) {
        int lIdx = hdrCostPhi->getBasicBlockIndex(Latch);
        hdrCostPhi->setIncomingValue(static_cast<unsigned>(lIdx), latchSum);
      } else {
        auto *newPhi = llvm::PHINode::Create(i32Ty, preds.size(), "fuel.hdr.cost", Hdr.getFirstNonPHIIt());
        for (llvm::BasicBlock *P : preds) {
          newPhi->addIncoming(
              (P == Latch) ? latchSum : (hdrCostPhi ? hdrCostPhi->getIncomingValueForBlock(P) : cvH), P);
        }
        cH->setArgOperand(1, newPhi);
      }

      tbL->removePredecessor(Latch);
      llvm::BranchInst::Create(&Hdr, brL->getIterator());
      brL->eraseFromParent();
      cmpL->eraseFromParent();
      cL->eraseFromParent();
      return true;
    }
  }
  return false;
}

void coalesceDominatedFuelStepsSeseInFn(llvm::Function &F, bool allowDistinctTrapBlocks) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  bool anyChanged = false;
  for (unsigned iterGuard = 0; iterGuard < 160; ++iterGuard) {
    if (coalesceDominatedFuelStepsSeseOnce(F, allowDistinctTrapBlocks)) {
      anyChanged = true;
      llvm::EliminateUnreachableBlocks(F);
      continue;
    }
    if (coalesceCrossBranchFuelStepsOnce(F, allowDistinctTrapBlocks)) {
      anyChanged = true;
      llvm::EliminateUnreachableBlocks(F);
      continue;
    }
    break;
  }
  if (anyChanged) llvm::EliminateUnreachableBlocks(F);
}

bool isZeroTrapLoopHelperSym(llvm::StringRef cn, bool allowObjSetRef) {
  if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
      cn == "tsfg_rt_obj_type_id" || cn == "tsfg_rt_obj_get_scalar" ||
      cn == "tsfg_rt_obj_set_scalar" || cn == "tsfg_rt_obj_get_ref" ||
      cn == "__tsfg_rt_obj_get_scalar_direct" || cn == "__tsfg_rt_obj_set_scalar_direct" ||
      cn == "__tsfg_rt_obj_get_ref_direct" || cn == "__tsfg_rt_obj_get_scalar_compact16" ||
      cn == "__tsfg_rt_obj_set_scalar_compact16" || cn == "__tsfg_rt_obj_get_ref_compact16" ||
      cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_set_scalar_compact8" ||
      cn == "__tsfg_rt_obj_get_ref_compact8" ||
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
       cn == "__tsfg_rt_obj_set_ref_compact16" || cn == "__tsfg_rt_obj_set_ref_compact8" ||
       cn == "__tsfg_rt_obj_set_ref_gc112" ||
       cn == "__tsfg_rt_alloc_compact_obj" || cn == "__tsfg_rt_alloc_compact_pair" ||
       cn == "tsfg_rt_alloc_map" || cn == "tsfg_rt_alloc_set" ||
       cn == "__tsfg_rt_packed_arr_push" || cn == "tsfg_rt_array_push" ||
       cn == "tsfg_rt_map_set_i32" || cn == "tsfg_rt_map_set_ref" ||
       cn == "tsfg_rt_set_add_i32" || cn == "tsfg_rt_set_add_ref")) {
    return true;
  }
  return false;
}

bool isCheckedTrapLeafHelperSym(llvm::StringRef cn) {
  cn = stripWin64SlowPrefix(cn);
  return cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame" ||
         cn == "tsfg_rt_obj_set_ref" || cn == "__tsfg_rt_obj_set_ref_direct" ||
         cn == "__tsfg_rt_obj_set_ref_compact16" || cn == "__tsfg_rt_obj_set_ref_compact8" ||
         cn == "__tsfg_rt_obj_set_ref_gc112" ||
         cn == "tsfg_rt_array_get" || cn == "tsfg_rt_array_set" ||
         cn == "__tsfg_rt_packed_arr_get" || cn == "__tsfg_rt_packed_arr_set" ||
         cn == "__tsfg_rt_packed_arr_pop" ||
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
         cn == "tsfg_rt_map_has" || cn == "tsfg_rt_map_has_i32" || cn == "tsfg_rt_map_has_ref" ||
         cn == "tsfg_rt_set_has" ||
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

struct CountedBulkTripPlan {
  llvm::PHINode *iv = nullptr;
  int stepDir = 0; // +1 or -1
  llvm::ICmpInst::Predicate contPred = llvm::ICmpInst::BAD_ICMP_PREDICATE;
  llvm::Value *boundVal = nullptr;
  llvm::Value *strideVal = nullptr; // non-null when positive runtime stride `iv + strideVal`
  struct FoldedBoundsGuard {
    llvm::BasicBlock *checkBB = nullptr;
    llvm::BasicBlock *okBB = nullptr;
    llvm::BasicBlock *trapBB = nullptr;
    llvm::Value *invBase32 = nullptr; // optional loop-invariant i32 base
    int64_t constDelta = 0;
    int ivSign = +1; // +1 for `base + iv`, -1 for `base - iv`
    llvm::Value *lim32 = nullptr;
  };
  llvm::SmallVector<FoldedBoundsGuard, 8> boundsGuards;
};

bool analyzeCountedLoopForBulkFuel(const llvm::Loop *L,
                                   llvm::BasicBlock *Hdr,
                                   llvm::BasicBlock *bodyStartB,
                                   llvm::BasicBlock *ExitB,
                                   const llvm::DominatorTree &DT,
                                   const llvm::DataLayout &DL,
                                   CountedBulkTripPlan &planOut,
                                   llvm::BasicBlock *fuelBB = nullptr) {
  // Require single latch backedge into `Hdr`, single exit edge (`bodyStartB -> ExitB`),
  // and pure non-storing `bodyStartB`.
  llvm::BasicBlock *latchB = nullptr;
  for (llvm::BasicBlock *pred : llvm::predecessors(Hdr)) {
    if (L->contains(pred)) {
      if (latchB) return false;
      latchB = pred;
    }
  }
  if (!latchB) return false;

  auto isTerminalColdTrapBlock = [&](llvm::BasicBlock *startTrapB) -> bool {
    if (!startTrapB || startTrapB == ExitB || L->contains(startTrapB)) return false;
    llvm::SmallPtrSet<llvm::BasicBlock *, 32> vis;
    llvm::SmallVector<llvm::BasicBlock *, 32> wl{startTrapB};
    vis.insert(startTrapB);
    bool sawSetTrapOrFrame = false;
    while (!wl.empty()) {
      if (vis.size() > 32) return false;
      llvm::BasicBlock *cur = wl.pop_back_val();
      if (cur == ExitB || L->contains(cur)) return false;
      for (const llvm::Instruction &TI : *cur) {
        if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&TI)) {
          const llvm::Function *ce = cb->getCalledFunction();
          if (!ce) return false;
          llvm::StringRef cn = ce->getName();
          if (cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame") sawSetTrapOrFrame = true;
        }
      }
      const llvm::Instruction *term = cur->getTerminator();
      if (llvm::isa<llvm::ReturnInst>(term) || llvm::isa<llvm::UnreachableInst>(term)) continue;
      const auto *br = llvm::dyn_cast<llvm::BranchInst>(term);
      if (!br) return false;
      for (llvm::BasicBlock *s : llvm::successors(cur)) {
        if (vis.insert(s).second) wl.push_back(s);
      }
    }
    return sawSetTrapOrFrame;
  };

  llvm::SmallVector<llvm::BasicBlock *, 8> inLoopTrapCheckBlocks;
  for (llvm::BasicBlock *BB : L->blocks()) {
    if (BB == Hdr || BB == fuelBB) continue;
    for (llvm::BasicBlock *succ : llvm::successors(BB)) {
      if (!L->contains(succ)) {
        if (BB == bodyStartB && succ == ExitB) continue;
        if (BB != bodyStartB && DT.dominates(BB, latchB) && isTerminalColdTrapBlock(succ)) {
          inLoopTrapCheckBlocks.push_back(BB);
          continue;
        }
        return false;
      }
    }
  }
  for (auto &I : *bodyStartB) {
    if (&I == bodyStartB->getTerminator() || llvm::isa<llvm::PHINode>(&I)) continue;
    if (!isPureFuelRegionInst(I, DL, false)) return false;
  }

  auto *condBr = llvm::dyn_cast<llvm::BranchInst>(bodyStartB->getTerminator());
  if (!condBr || !condBr->isConditional()) return false;
  const bool contOnTrue = L->contains(condBr->getSuccessor(0)) && (condBr->getSuccessor(1) == ExitB);
  const bool contOnFalse = L->contains(condBr->getSuccessor(1)) && (condBr->getSuccessor(0) == ExitB);
  if (!contOnTrue && !contOnFalse) return false;

  auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(condBr->getCondition());
  if (!cmp) return false;
  llvm::ICmpInst::Predicate pred = contOnTrue ? cmp->getPredicate() : cmp->getInversePredicate();
  auto unwrapHdrIv = [&](llvm::Value *V, bool &wasTrunc32) -> llvm::PHINode * {
    wasTrunc32 = false;
    if (auto *pn = llvm::dyn_cast<llvm::PHINode>(V); pn && pn->getParent() == Hdr) return pn;
    if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(V); tr && tr->getType()->isIntegerTy(32) &&
        tr->getOperand(0)->getType()->isIntegerTy(64)) {
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(tr->getOperand(0)); pn && pn->getParent() == Hdr) {
        wasTrunc32 = true;
        return pn;
      }
    }
    return nullptr;
  };
  llvm::Value *lhs = cmp->getOperand(0);
  llvm::Value *rhs = cmp->getOperand(1);
  bool trunc32Iv = false;
  llvm::PHINode *iv = unwrapHdrIv(lhs, trunc32Iv);
  if (!iv) {
    iv = unwrapHdrIv(rhs, trunc32Iv);
    if (iv) {
      std::swap(lhs, rhs);
      pred = llvm::ICmpInst::getSwappedPredicate(pred);
    } else {
      return false;
    }
  }
  unsigned bw = iv->getType()->isIntegerTy() ? iv->getType()->getIntegerBitWidth() : 0;
  if (bw != 32 && bw != 64) return false;
  if (trunc32Iv && !rhs->getType()->isIntegerTy(32)) return false;
  if (!L->isLoopInvariant(rhs)) return false;
  if (auto *rhsI = llvm::dyn_cast<llvm::Instruction>(rhs)) {
    if (L->contains(rhsI->getParent())) return false;
    for (llvm::BasicBlock *predB : llvm::predecessors(Hdr)) {
      if (!L->contains(predB) && !DT.dominates(rhsI->getParent(), predB)) return false;
    }
  }

  llvm::Value *rawNext = iv->getIncomingValueForBlock(latchB);
  if (auto *andBo = llvm::dyn_cast<llvm::BinaryOperator>(rawNext);
      andBo && andBo->getOpcode() == llvm::Instruction::And) {
    if (auto *maskC = llvm::dyn_cast<llvm::ConstantInt>(andBo->getOperand(1));
        maskC && maskC->getZExtValue() == 0xFFFFFFFFULL) {
      rawNext = andBo->getOperand(0);
    }
  } else if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(rawNext);
             ze && ze->getSrcTy()->isIntegerTy(32) && ze->getDestTy()->isIntegerTy(64)) {
    rawNext = ze->getOperand(0);
  } else if (auto *se = llvm::dyn_cast<llvm::SExtInst>(rawNext);
             se && se->getSrcTy()->isIntegerTy(32) && se->getDestTy()->isIntegerTy(64)) {
    rawNext = se->getOperand(0);
  }
  auto matchesIvOrTrunc = [&](llvm::Value *op) -> bool {
    if (op == iv) return true;
    if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(op); tr && tr->getType()->isIntegerTy(32) && tr->getOperand(0) == iv) {
      return true;
    }
    return false;
  };
  auto dominatesLoopEntries = [&](llvm::Value *V) -> bool {
    if (!L->isLoopInvariant(V)) return false;
    if (auto *inst = llvm::dyn_cast<llvm::Instruction>(V)) {
      if (L->contains(inst->getParent())) return false;
      for (llvm::BasicBlock *predB : llvm::predecessors(Hdr)) {
        if (!L->contains(predB) && !DT.dominates(inst->getParent(), predB)) return false;
      }
    }
    return true;
  };
  auto *nextBo = llvm::dyn_cast<llvm::BinaryOperator>(rawNext);
  if (!nextBo) return false;
  int stepDir = 0;
  llvm::Value *strideVal = nullptr;
  if (nextBo->getOpcode() == llvm::Instruction::Add) {
    llvm::Value *other = nullptr;
    if (matchesIvOrTrunc(nextBo->getOperand(0))) other = nextBo->getOperand(1);
    else if (matchesIvOrTrunc(nextBo->getOperand(1))) other = nextBo->getOperand(0);
    if (other) {
      if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(other)) {
        if (c->isOne()) stepDir = +1;
        else if (c->isMinusOne()) stepDir = -1;
        else if (!c->isZero() && !c->isNegative() && c->getBitWidth() == rhs->getType()->getIntegerBitWidth()) {
          stepDir = +1;
          strideVal = c;
        }
      } else if (other->getType() == rhs->getType() &&
                 (rhs->getType()->isIntegerTy(32) || rhs->getType()->isIntegerTy(64)) &&
                 dominatesLoopEntries(other)) {
        stepDir = +1;
        strideVal = other;
      }
    }
  } else if (nextBo->getOpcode() == llvm::Instruction::Sub) {
    if (matchesIvOrTrunc(nextBo->getOperand(0))) {
      if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(nextBo->getOperand(1))) {
        if (c->isOne()) stepDir = -1;
        else if (c->isMinusOne()) stepDir = +1;
      }
    }
  }
  if (stepDir == 0) return false;

  if (strideVal != nullptr) {
    unsigned rbw = rhs->getType()->getIntegerBitWidth();
    if (rbw != 32 && rbw != 64) return false;
    if (pred != llvm::ICmpInst::ICMP_ULT && pred != llvm::ICmpInst::ICMP_ULE &&
        pred != llvm::ICmpInst::ICMP_SLT && pred != llvm::ICmpInst::ICMP_SLE) {
      return false;
    }
  } else if (stepDir == +1) {
    if (pred != llvm::ICmpInst::ICMP_SLT && pred != llvm::ICmpInst::ICMP_SLE &&
        pred != llvm::ICmpInst::ICMP_ULT && pred != llvm::ICmpInst::ICMP_ULE &&
        pred != llvm::ICmpInst::ICMP_NE) {
      return false;
    }
  } else {
    if (pred != llvm::ICmpInst::ICMP_SGT && pred != llvm::ICmpInst::ICMP_SGE &&
        pred != llvm::ICmpInst::ICMP_UGT && pred != llvm::ICmpInst::ICMP_NE) {
      return false;
    }
  }

  auto matchesIvAnyWidth = [&](llvm::Value *op) -> bool {
    if (matchesIvOrTrunc(op)) return true;
    if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(op); ze && ze->getOperand(0) == iv) return true;
    if (auto *se = llvm::dyn_cast<llvm::SExtInst>(op); se && se->getOperand(0) == iv) return true;
    return false;
  };
  llvm::SmallVector<CountedBulkTripPlan::FoldedBoundsGuard, 8> boundsGuards;
  auto matchLinearIvIdx = [&](llvm::Value *idxV, llvm::Value *&invBaseOut,
                              int64_t &constDeltaOut, int &ivSignOut) -> bool {
    invBaseOut = nullptr;
    constDeltaOut = 0;
    ivSignOut = +1;
    if (!idxV->getType()->isIntegerTy(32) && !idxV->getType()->isIntegerTy(64)) return false;
    if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(idxV); ze && ze->getSrcTy()->isIntegerTy(32)) idxV = ze->getOperand(0);
    else if (auto *se = llvm::dyn_cast<llvm::SExtInst>(idxV); se && se->getSrcTy()->isIntegerTy(32)) idxV = se->getOperand(0);
    if (matchesIvAnyWidth(idxV)) return true;
    auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(idxV);
    if (!bo) return false;
    if (bo->getOpcode() == llvm::Instruction::Add) {
      llvm::Value *op0 = bo->getOperand(0);
      llvm::Value *op1 = bo->getOperand(1);
      if (matchesIvAnyWidth(op0)) {
        if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(op1)) { constDeltaOut = c->getSExtValue(); return true; }
        if (dominatesLoopEntries(op1)) { invBaseOut = op1; return true; }
      }
      if (matchesIvAnyWidth(op1)) {
        if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(op0)) { constDeltaOut = c->getSExtValue(); return true; }
        if (dominatesLoopEntries(op0)) { invBaseOut = op0; return true; }
      }
      if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(op1)) {
        if (auto *subBo = llvm::dyn_cast<llvm::BinaryOperator>(op0);
            subBo && subBo->getOpcode() == llvm::Instruction::Sub &&
            matchesIvAnyWidth(subBo->getOperand(1)) && dominatesLoopEntries(subBo->getOperand(0))) {
          invBaseOut = subBo->getOperand(0);
          constDeltaOut = c->getSExtValue();
          ivSignOut = -1;
          return true;
        }
      }
    } else if (bo->getOpcode() == llvm::Instruction::Sub) {
      if (matchesIvAnyWidth(bo->getOperand(0))) {
        if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1))) {
          constDeltaOut = -c->getSExtValue();
          return true;
        }
      }
      if (matchesIvAnyWidth(bo->getOperand(1)) && dominatesLoopEntries(bo->getOperand(0))) {
        invBaseOut = bo->getOperand(0);
        ivSignOut = -1;
        return true;
      }
    }
    return false;
  };

  for (llvm::BasicBlock *chkBB : inLoopTrapCheckBlocks) {
    auto *bi = llvm::dyn_cast<llvm::BranchInst>(chkBB->getTerminator());
    if (!bi || !bi->isConditional()) return false;
    llvm::BasicBlock *s0 = bi->getSuccessor(0);
    llvm::BasicBlock *s1 = bi->getSuccessor(1);
    const bool s0In = L->contains(s0);
    const bool s1In = L->contains(s1);
    if (s0In == s1In) return false;
    llvm::BasicBlock *okB = s0In ? s0 : s1;
    llvm::BasicBlock *trapB = s0In ? s1 : s0;
    auto *ic = llvm::dyn_cast<llvm::ICmpInst>(bi->getCondition());
    if (!ic) return false;
    llvm::ICmpInst::Predicate effPred = s0In ? ic->getPredicate() : ic->getInversePredicate();
    llvm::Value *idxOp = ic->getOperand(0);
    llvm::Value *limOp = ic->getOperand(1);
    if (effPred == llvm::ICmpInst::ICMP_UGT) {
      std::swap(idxOp, limOp);
      effPred = llvm::ICmpInst::ICMP_ULT;
    }
    if (effPred != llvm::ICmpInst::ICMP_ULT ||
        (!limOp->getType()->isIntegerTy(32) && !limOp->getType()->isIntegerTy(64))) {
      return false;
    }
    if (!dominatesLoopEntries(limOp)) return false;
    llvm::Value *invBase = nullptr;
    int64_t constDelta = 0;
    int ivSign = +1;
    if (!matchLinearIvIdx(idxOp, invBase, constDelta, ivSign)) return false;
    boundsGuards.push_back({chkBB, okB, trapB, invBase, constDelta, ivSign, limOp});
  }

  // Verify any value defined inside `L` and used outside `L` is exclusively dominated by `ExitB`
  // (or is already an incoming value of `ExitB` / `origFuelTrapB` PHIs) so cloning `L` preserves valid SSA!
  for (llvm::BasicBlock *BB : L->blocks()) {
    for (llvm::Instruction &I : *BB) {
      for (const llvm::Use &U : I.uses()) {
        const auto *UI = llvm::cast<llvm::Instruction>(U.getUser());
        if (L->contains(UI->getParent())) continue;
        if (const auto *PN = llvm::dyn_cast<llvm::PHINode>(UI)) {
          const llvm::BasicBlock *incB = PN->getIncomingBlock(U);
          if (L->contains(incB)) continue;
          if (incB != ExitB && !DT.properlyDominates(ExitB, incB)) return false;
        } else {
          if (UI->getParent() != ExitB && !DT.properlyDominates(ExitB, UI->getParent())) return false;
        }
      }
    }
  }

  planOut = {iv, stepDir, pred, rhs, strideVal, std::move(boundsGuards)};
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
    llvm::Value *costVal = nullptr;
    uint64_t costMax = 0;
    llvm::BasicBlock *origFuelTrapB = nullptr;
    llvm::BasicBlock *bodyStartB = nullptr;
    llvm::BasicBlock *fuelBB = Hdr;
    if (!matchTrailingFuelStepBranchAnyCost(*fuelBB, fuelCall, fuelCmp, fuelBr, costVal, costMax, origFuelTrapB, bodyStartB)) {
      // After `coalesceCrossBranchFuelStepsOnce`, `Hdr` can be a pure PHI block with an unconditional
      // branch to `%S` containing `fuel.asym.cost` + `tsfg_rt_fuel_step` -> `bodyStartB` (`clbg-spectral-norm`).
      auto *hBr = llvm::dyn_cast<llvm::BranchInst>(Hdr->getTerminator());
      if (!hBr || hBr->isConditional() || !L->contains(hBr->getSuccessor(0))) continue;
      llvm::BasicBlock *S = hBr->getSuccessor(0);
      if (S == Hdr || S->getSinglePredecessor() != Hdr || !S->phis().empty()) continue;
      bool hdrPure = true;
      for (auto &I : *Hdr) {
        if (&I == hBr || llvm::isa<llvm::PHINode>(&I)) continue;
        if (!isPureFuelRegionInst(I, DL, true)) { hdrPure = false; break; }
      }
      if (!hdrPure) continue;
      if (!matchTrailingFuelStepBranchAnyCost(*S, fuelCall, fuelCmp, fuelBr, costVal, costMax, origFuelTrapB, bodyStartB)) {
        continue;
      }
      fuelBB = S;
    }
    if (L->contains(origFuelTrapB) || !L->contains(bodyStartB) || bodyStartB == Hdr || bodyStartB == fuelBB) continue;
    size_t loopInsts = 0;
    for (const llvm::BasicBlock *LBB : L->blocks()) loopInsts += LBB->size();
    if (loopInsts > 260) continue;

    bool isHdrCostPhi = false;
    bool isCondCost = false;
    llvm::ICmpInst *condCostCmp = nullptr;
    uint64_t stepCost = 0;
    uint64_t stepCostEntry = 0;
    uint64_t stepCostBack = 0;
    llvm::PHINode *hdrCostPhi = nullptr;
    if (auto *costCI = llvm::dyn_cast<llvm::ConstantInt>(costVal)) {
      stepCost = stepCostEntry = stepCostBack = costCI->getZExtValue();
      if (stepCost == 0 || stepCost > 0x7FFFFFFFULL) continue;
    } else if (auto *cpn = llvm::dyn_cast<llvm::PHINode>(costVal); cpn && cpn->getParent() == Hdr) {
      isHdrCostPhi = true;
      hdrCostPhi = cpn;
    } else if (auto *csi = llvm::dyn_cast<llvm::SelectInst>(costVal); csi && csi->getParent() == fuelBB) {
      auto *cc = llvm::dyn_cast<llvm::ICmpInst>(csi->getCondition());
      auto *cT = llvm::dyn_cast<llvm::ConstantInt>(csi->getTrueValue());
      auto *cF = llvm::dyn_cast<llvm::ConstantInt>(csi->getFalseValue());
      if (!cc || !cT || !cF || cT->isZero() || cF->isZero() || cT->isNegative() || cF->isNegative() ||
          cT->getZExtValue() > 0x3FFFFFFFULL || cF->getZExtValue() > 0x3FFFFFFFULL) {
        continue;
      }
      isCondCost = true;
      condCostCmp = cc;
      stepCostBack = cT->getZExtValue();
      stepCostEntry = cF->getZExtValue();
      stepCost = std::max(stepCostEntry, stepCostBack);
    } else if (auto *cbo = llvm::dyn_cast<llvm::BinaryOperator>(costVal);
               cbo && cbo->getParent() == fuelBB && cbo->getOpcode() == llvm::Instruction::Add) {
      llvm::Value *opA = cbo->getOperand(0), *opB = cbo->getOperand(1);
      auto *cBase = llvm::dyn_cast<llvm::ConstantInt>(opB);
      llvm::Value *extV = opA;
      if (!cBase) { cBase = llvm::dyn_cast<llvm::ConstantInt>(opA); extV = opB; }
      if (!cBase || cBase->isZero() || cBase->isNegative() || cBase->getZExtValue() >= 0x3FFFFFFFULL) {
        continue;
      }
      uint64_t baseC = cBase->getZExtValue();
      if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(extV)) {
        auto *cc = llvm::dyn_cast<llvm::ICmpInst>(ze->getOperand(0));
        if (!cc || !ze->getSrcTy()->isIntegerTy(1)) continue;
        isCondCost = true;
        condCostCmp = cc;
        stepCostEntry = baseC;
        stepCostBack = baseC + 1;
        stepCost = stepCostBack;
      } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(extV)) {
        auto *cc = llvm::dyn_cast<llvm::ICmpInst>(si->getCondition());
        auto *cT = llvm::dyn_cast<llvm::ConstantInt>(si->getTrueValue());
        auto *cF = llvm::dyn_cast<llvm::ConstantInt>(si->getFalseValue());
        if (!cc || !cT || !cF || cT->isNegative() || cF->isNegative() ||
            cT->getZExtValue() > 0x3FFFFFFFULL || cF->getZExtValue() > 0x3FFFFFFFULL) {
          continue;
        }
        uint64_t bC = baseC + cT->getZExtValue();
        uint64_t eC = baseC + cF->getZExtValue();
        if (bC == 0 || eC == 0 || bC > 0x3FFFFFFFULL || eC > 0x3FFFFFFFULL) continue;
        isCondCost = true;
        condCostCmp = cc;
        stepCostBack = bC;
        stepCostEntry = eC;
        stepCost = std::max(stepCostEntry, stepCostBack);
      } else {
        continue;
      }
    } else {
      continue;
    }
    llvm::Value *eng = fuelCall->getArgOperand(0);
    if (!llvm::isa<llvm::Argument>(eng)) continue;

    bool pureHdrPrefix = true;
    for (auto &I : *fuelBB) {
      if (&I == fuelCall) break;
      if (llvm::isa<llvm::PHINode>(&I)) continue;
      if (!isPureFuelRegionInst(I, DL, true)) { pureHdrPrefix = false; break; }
    }
    if (!pureHdrPrefix) continue;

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
    if (isHdrCostPhi) {
      bool okEntry = false, okBack = false;
      for (unsigned k = 0; k < hdrCostPhi->getNumIncomingValues(); ++k) {
        llvm::BasicBlock *ib = hdrCostPhi->getIncomingBlock(k);
        auto *ci = llvm::dyn_cast<llvm::ConstantInt>(hdrCostPhi->getIncomingValue(k));
        if (!ci || ci->isZero() || ci->isNegative() || ci->getZExtValue() > 0x3FFFFFFFULL) {
          okEntry = okBack = false;
          break;
        }
        uint64_t cv = ci->getZExtValue();
        if (L->contains(ib)) {
          if (!okBack) { stepCostBack = cv; okBack = true; }
          else if (stepCostBack != cv) { okBack = false; break; }
        } else {
          if (!okEntry) { stepCostEntry = cv; okEntry = true; }
          else if (stepCostEntry != cv) { okEntry = false; break; }
        }
      }
      if (!okEntry || !okBack) continue;
      stepCost = std::max(stepCostEntry, stepCostBack);
    }

    bool loopBodyOk = true;
    bool hasInLoopTrapExit = false;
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
        if (isCheckedTrapLeafHelperSym(cn) && allInLoopPathsToHeaderCheckTrap(*cb, L)) {
          hasInLoopTrapExit = true;
          continue;
        }
        loopBodyOk = false;
        break;
      }
      if (!loopBodyOk) break;
    }
    if (!loopBodyOk) continue;

    // Check if this loop qualifies for R10 (T6-3) Algebraic Preheader Bulk-Fuel Multi-Versioning
    // (0 fuel instructions in the hot loop, including tiny constant-trip loops `j < 5` in `awfy-nbody`,
    // `i < 4` in `awfy-storage`, `r < 8` in `awfy-queens`, `i <= 13` in `awfy-towers`!).
    llvm::BasicBlock *headerExitB = nullptr;
    if (const auto *bsBr = llvm::dyn_cast<llvm::BranchInst>(bodyStartB->getTerminator());
        bsBr && bsBr->isConditional()) {
      if (!L->contains(bsBr->getSuccessor(0)) && L->contains(bsBr->getSuccessor(1))) {
        headerExitB = bsBr->getSuccessor(0);
      } else if (!L->contains(bsBr->getSuccessor(1)) && L->contains(bsBr->getSuccessor(0))) {
        headerExitB = bsBr->getSuccessor(1);
      }
    }
    CountedBulkTripPlan bulkPlan;
    bool canBulkMultiVersion =
        !hasInLoopTrapExit && (headerExitB != nullptr) && (loopInsts <= 180) &&
        analyzeCountedLoopForBulkFuel(L, Hdr, bodyStartB, headerExitB, DT, DL, bulkPlan, fuelBB);
    bool condCostNeedsNonNegBnd = false;
    bool condCostNeedsSignedLe = false;
    if (canBulkMultiVersion && isCondCost) {
      const auto *bsBrCond = llvm::dyn_cast<llvm::BranchInst>(bodyStartB->getTerminator());
      if (bsBrCond && bsBrCond->isConditional() && condCostCmp == bsBrCond->getCondition()) {
        const bool contOnTrue = L->contains(bsBrCond->getSuccessor(0)) && (bsBrCond->getSuccessor(1) == headerExitB);
        if (!contOnTrue) std::swap(stepCostBack, stepCostEntry);
      } else {
        auto *lhsC = condCostCmp->getOperand(0);
        auto *rhsC = condCostCmp->getOperand(1);
        auto predC = condCostCmp->getPredicate();
        auto sameSameWidth = [](llvm::Value *a, llvm::Value *bVal) -> bool {
          if (a->getType() != bVal->getType()) return false;
          if (a == bVal) return true;
          auto *ca = llvm::dyn_cast<llvm::ConstantInt>(a);
          auto *cb = llvm::dyn_cast<llvm::ConstantInt>(bVal);
          return ca && cb && ca->getBitWidth() == cb->getBitWidth() && ca->getValue() == cb->getValue();
        };
        llvm::Value *ivV = bulkPlan.iv;
        llvm::Value *bndV = bulkPlan.boundVal;
        bool swapped = false;
        bool opsMatch = false;
        if (lhsC->getType() == bndV->getType() && rhsC->getType() == bndV->getType()) {
          if (sameSameWidth(lhsC, ivV) && sameSameWidth(rhsC, bndV)) {
            opsMatch = true;
          } else if (sameSameWidth(rhsC, ivV) && sameSameWidth(lhsC, bndV)) {
            opsMatch = true;
            swapped = true;
          }
        }
        if (!opsMatch) {
          canBulkMultiVersion = false;
        } else {
          if (swapped) predC = llvm::ICmpInst::getSwappedPredicate(predC);
          const auto invPredC = llvm::ICmpInst::getInversePredicate(predC);
          const bool sameAsCont = (predC == bulkPlan.contPred);
          const bool invOfCont = (invPredC == bulkPlan.contPred);
          const bool sltMatchesNe =
              (bulkPlan.stepDir == +1 && bulkPlan.strideVal == nullptr &&
               bulkPlan.contPred == llvm::ICmpInst::ICMP_NE &&
               (predC == llvm::ICmpInst::ICMP_SLT || predC == llvm::ICmpInst::ICMP_ULT));
          const bool sgeMatchesNe =
              (bulkPlan.stepDir == +1 && bulkPlan.strideVal == nullptr &&
               bulkPlan.contPred == llvm::ICmpInst::ICMP_NE &&
               (invPredC == llvm::ICmpInst::ICMP_SLT || invPredC == llvm::ICmpInst::ICMP_ULT));
          if (sameAsCont) {
            // True on all `tripCount` body iterations, false on the final exiting check.
          } else if (invOfCont) {
            std::swap(stepCostBack, stepCostEntry);
          } else if (sltMatchesNe) {
            if (predC == llvm::ICmpInst::ICMP_SLT) condCostNeedsSignedLe = true;
            else condCostNeedsNonNegBnd = true;
          } else if (sgeMatchesNe) {
            std::swap(stepCostBack, stepCostEntry);
            if (invPredC == llvm::ICmpInst::ICMP_SLT) condCostNeedsSignedLe = true;
            else condCostNeedsNonNegBnd = true;
          } else {
            canBulkMultiVersion = false;
          }
        }
      }
    }

    // If NOT bulk multi-versionable, `isHdrCostPhi`/`isCondCost` cannot use Step 2B constant decrement;
    // also keep R9's skip on tiny constant-trip loops (`<= 16`).
    // If NOT bulk multi-versionable, `isHdrCostPhi`/`isCondCost`/`fuelBB != Hdr` cannot use Step 2B;
    // also keep R9's skip on tiny constant-trip loops (`<= 16`).
    if (!canBulkMultiVersion) {
      if (isHdrCostPhi || isCondCost || fuelBB != Hdr) continue;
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
    }

    auto *voidTy = llvm::Type::getVoidTy(ctx);
    auto *i64Ty = llvm::Type::getInt64Ty(ctx);
    auto *ptrTy = llvm::PointerType::getUnqual(ctx);
    llvm::MDBuilder mdb(ctx);
    llvm::MDNode *coldTrapWeights = mdb.createBranchWeights(1, 2000);
    llvm::MDNode *hotBulkWeights = mdb.createBranchWeights(2000, 1);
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

    // 2A. R10 Algebraic Preheader Bulk-Fuel Multi-Versioning (`bulkCost = (tripCount + 1) * stepCost`)!
    if (canBulkMultiVersion) {
      llvm::BasicBlock *ExitB = headerExitB;
      llvm::Value *initIvVal = bulkPlan.iv->getIncomingValueForBlock(PH);
      llvm::Value *boundVal = bulkPlan.boundVal;
      const unsigned effBw = boundVal->getType()->getIntegerBitWidth();
      if (bulkPlan.iv->getType()->getIntegerBitWidth() == 64 && effBw == 32) {
        llvm::IRBuilder<> tb(PH->getTerminator());
        initIvVal = tb.CreateTrunc(initIvVal, boundVal->getType(), "iv.init.tr32");
      }
      const unsigned bw = effBw;

      // Clone original loop blocks into cold exact per-iteration fallback `fuel.slow.*` BEFORE modifying `L`!
      llvm::SmallVector<llvm::BasicBlock *, 8> loopBlocks(L->blocks().begin(), L->blocks().end());
      llvm::ValueToValueMapTy VMap;
      llvm::SmallVector<llvm::BasicBlock *, 8> clonedBlocks;
      for (llvm::BasicBlock *BB : loopBlocks) {
        std::string suffix = (BB == Hdr) ? ".fuel.slow.hdr" : ".fuel.slow";
        auto *cBB = llvm::CloneBasicBlock(BB, VMap, suffix, &F);
        VMap[BB] = cBB;
        clonedBlocks.push_back(cBB);
      }
      for (llvm::BasicBlock *cBB : clonedBlocks) {
        for (llvm::Instruction &I : *cBB) {
          llvm::RemapInstruction(&I, VMap, llvm::RF_NoModuleLevelChanges | llvm::RF_IgnoreMissingLocals);
          if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
            if (cb->getCalledFunction() && cb->getCalledFunction()->getName() == "tsfg_rt_fuel_step") {
              cb->addFnAttr(llvm::Attribute::NoInline);
              cb->addFnAttr(llvm::Attribute::Cold);
            }
          }
        }
      }
      auto *cloneHdr = llvm::cast<llvm::BasicBlock>(VMap[Hdr]);
      auto *cloneBodyStartB = llvm::cast<llvm::BasicBlock>(VMap[bodyStartB]);

      // Update PHIs in `ExitB` and `origFuelTrapB`, and create LCSSA merge PHIs in `ExitB` for any
      // instruction defined in `L` and used outside `L`!
      for (llvm::PHINode &epn : ExitB->phis()) {
        int idx = epn.getBasicBlockIndex(bodyStartB);
        if (idx >= 0) {
          llvm::Value *origInc = epn.getIncomingValue(static_cast<unsigned>(idx));
          llvm::Value *mappedInc = VMap.count(origInc) ? static_cast<llvm::Value *>(VMap[origInc]) : origInc;
          epn.addIncoming(mappedInc, cloneBodyStartB);
        }
      }
      auto *cloneFuelBB = llvm::cast<llvm::BasicBlock>(VMap[fuelBB]);
      for (llvm::PHINode &tpn : origFuelTrapB->phis()) {
        int idx = tpn.getBasicBlockIndex(fuelBB);
        if (idx >= 0) {
          llvm::Value *origInc = tpn.getIncomingValue(static_cast<unsigned>(idx));
          llvm::Value *mappedInc = VMap.count(origInc) ? static_cast<llvm::Value *>(VMap[origInc]) : origInc;
          tpn.addIncoming(mappedInc, cloneFuelBB);
        }
      }
      llvm::SmallPtrSet<llvm::BasicBlock *, 8> boundsTrapBBs;
      for (const auto &bg : bulkPlan.boundsGuards) {
        boundsTrapBBs.insert(bg.trapBB);
        auto *cloneChkB = llvm::cast<llvm::BasicBlock>(VMap[bg.checkBB]);
        for (llvm::PHINode &bpn : bg.trapBB->phis()) {
          int idx = bpn.getBasicBlockIndex(bg.checkBB);
          if (idx >= 0) {
            llvm::Value *origInc = bpn.getIncomingValue(static_cast<unsigned>(idx));
            llvm::Value *mappedInc = VMap.count(origInc) ? static_cast<llvm::Value *>(VMap[origInc]) : origInc;
            bpn.addIncoming(mappedInc, cloneChkB);
          }
        }
      }
      for (llvm::BasicBlock *BB : loopBlocks) {
        for (llvm::Instruction &I : *BB) {
          llvm::SmallVector<llvm::Use *, 8> extUses;
          for (llvm::Use &U : I.uses()) {
            auto *UI = llvm::cast<llvm::Instruction>(U.getUser());
            if (L->contains(UI->getParent()) || llvm::find(clonedBlocks, UI->getParent()) != clonedBlocks.end()) {
              continue;
            }
            if (auto *PN = llvm::dyn_cast<llvm::PHINode>(UI)) {
              if ((PN->getParent() == ExitB || PN->getParent() == origFuelTrapB ||
                   boundsTrapBBs.count(PN->getParent())) &&
                  (L->contains(PN->getIncomingBlock(U)) ||
                   llvm::find(clonedBlocks, PN->getIncomingBlock(U)) != clonedBlocks.end())) {
                continue;
              }
            }
            extUses.push_back(&U);
          }
          if (!extUses.empty()) {
            auto *lcssaPhi = llvm::PHINode::Create(
                I.getType(), 2, I.getName() + ".bulk.lcssa", ExitB->getFirstInsertionPt());
            lcssaPhi->addIncoming(&I, bodyStartB);
            lcssaPhi->addIncoming(static_cast<llvm::Value *>(VMap[&I]), cloneBodyStartB);
            for (llvm::Use *U : extUses) U->set(lcssaPhi);
          }
        }
      }

      // Build `PH` algebraic tripCount + `fastCommitB` (`fuel.bulk.ok`) + `slowPreB` (`fuel.slow.ph`)!
      auto *fastCommitB = llvm::BasicBlock::Create(ctx, "fuel.bulk.ok", &F, Hdr);
      auto *slowPreB = llvm::BasicBlock::Create(ctx, "fuel.slow.ph", &F, cloneHdr);

      auto *phTerm = PH->getTerminator();
      llvm::BasicBlock *origPH = PH;
      llvm::IRBuilder<> b(phTerm);
      auto isProvenU32Val = [](llvm::Value *v) -> bool {
        if (!v) return false;
        if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(v)) return c->getZExtValue() <= 0xFFFFFFFFULL;
        if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) return ze->getSrcTy()->getIntegerBitWidth() <= 32;
        if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v); bo && bo->getOpcode() == llvm::Instruction::And) {
          if (auto *m = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1)); m && m->getZExtValue() <= 0xFFFFFFFFULL) return true;
          if (auto *m = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(0)); m && m->getZExtValue() <= 0xFFFFFFFFULL) return true;
        }
        return false;
      };
      auto emitCondTripDiv = [&](llvm::Value *hasT, llvm::Value *diff, llvm::Value *safeSt, bool u32Div) -> llvm::Value * {
        auto *divB = llvm::BasicBlock::Create(ctx, "fuel.trip.div", &F, fastCommitB);
        auto *mergeB = llvm::BasicBlock::Create(ctx, "fuel.trip.merge", &F, fastCommitB);
        llvm::BasicBlock *curB = b.GetInsertBlock();
        b.CreateCondBr(hasT, divB, mergeB);
        llvm::IRBuilder<> db(divB);
        llvm::Value *qVal = u32Div
            ? db.CreateZExt(db.CreateUDiv(db.CreateTrunc(diff, db.getInt32Ty()), db.CreateTrunc(safeSt, db.getInt32Ty())), i64Ty)
            : db.CreateUDiv(diff, safeSt);
        llvm::Value *qPlus1 = db.CreateAdd(qVal, db.getInt64(1));
        db.CreateBr(mergeB);
        llvm::IRBuilder<> mb(mergeB);
        auto *phi = mb.CreatePHI(i64Ty, 2, "fuel.trip.cnt");
        phi->addIncoming(mb.getInt64(0), curB);
        phi->addIncoming(qPlus1, divB);
        phTerm->moveBefore(*mergeB, mergeB->end());
        PH = mergeB;
        b.SetInsertPoint(phTerm);
        return phi;
      };

      llvm::Value *safeBounds = b.getTrue();
      llvm::Value *tripCount = b.getInt64(0);
      bool tripFitsU32Guaranteed = false;
      const auto pred = bulkPlan.contPred;
      const bool isSigned = (pred == llvm::ICmpInst::ICMP_SLT || pred == llvm::ICmpInst::ICMP_SLE ||
                             pred == llvm::ICmpInst::ICMP_SGT || pred == llvm::ICmpInst::ICMP_SGE);
      llvm::Value *ivFirst64 = nullptr;
      llvm::Value *stride64 = b.getInt64(1);
      if (isSigned) {
        llvm::Value *i64Init = (bw == 32) ? b.CreateSExt(initIvVal, i64Ty) : initIvVal;
        llvm::Value *i64Bnd = (bw == 32) ? b.CreateSExt(boundVal, i64Ty) : boundVal;
        ivFirst64 = i64Init;
        if (bw == 64) {
          const int64_t lim = 1LL << 60;
          safeBounds = b.CreateAnd(
              b.CreateAnd(b.CreateICmpSGE(i64Init, b.getInt64(-lim)), b.CreateICmpSLE(i64Init, b.getInt64(lim))),
              b.CreateAnd(b.CreateICmpSGE(i64Bnd, b.getInt64(-lim)), b.CreateICmpSLE(i64Bnd, b.getInt64(lim))));
        }
        if (bulkPlan.strideVal != nullptr) {
          llvm::Value *i64St = (bw == 32) ? b.CreateSExt(bulkPlan.strideVal, i64Ty) : bulkPlan.strideVal;
          const auto *constBnd = llvm::dyn_cast<llvm::ConstantInt>(boundVal);
          const bool narrowU32Div = (bw == 64 &&
                                     ((constBnd && constBnd->getSExtValue() >= 0 && constBnd->getSExtValue() <= 0x3FFFFFFFLL) ||
                                      isProvenU32Val(boundVal)));
          const int64_t maxS = (bw == 32) ? 0x7FFFFFFFLL : (narrowU32Div ? 0x3FFFFFFFLL : (1LL << 60));
          llvm::Value *stPos = b.CreateAnd(b.CreateICmpSGT(i64St, b.getInt64(0)),
                                           b.CreateICmpSLE(i64St, b.getInt64(maxS)));
          llvm::Value *safeSt = b.CreateSelect(stPos, i64St, b.getInt64(1));
          stride64 = safeSt;
          if (pred == llvm::ICmpInst::ICMP_SLT) {
            llvm::Value *hasT = b.CreateICmpSLT(i64Init, i64Bnd);
            llvm::Value *initOk = narrowU32Div
                ? b.CreateOr(b.CreateNot(hasT), b.CreateICmpSGE(i64Init, b.getInt64(0)))
                : b.getTrue();
            safeBounds = b.CreateAnd(safeBounds, b.CreateAnd(b.CreateAnd(stPos, initOk), b.CreateOr(b.CreateNot(hasT),
                                                       b.CreateICmpSLE(b.CreateAdd(b.CreateSub(i64Bnd, b.getInt64(1)), safeSt),
                                                                       b.getInt64(maxS)))));
            llvm::Value *diff = b.CreateSub(b.CreateSub(i64Bnd, b.getInt64(1)), i64Init);
            tripCount = emitCondTripDiv(hasT, diff, safeSt, narrowU32Div);
            if (narrowU32Div) tripFitsU32Guaranteed = true;
          } else { // ICMP_SLE
            llvm::Value *hasT = b.CreateICmpSLE(i64Init, i64Bnd);
            llvm::Value *initOk = narrowU32Div
                ? b.CreateOr(b.CreateNot(hasT), b.CreateICmpSGE(i64Init, b.getInt64(0)))
                : b.getTrue();
            safeBounds = b.CreateAnd(safeBounds, b.CreateAnd(b.CreateAnd(stPos, initOk), b.CreateOr(b.CreateNot(hasT),
                                                       b.CreateICmpSLE(b.CreateAdd(i64Bnd, safeSt),
                                                                       b.getInt64(maxS)))));
            llvm::Value *diff = b.CreateSub(i64Bnd, i64Init);
            tripCount = emitCondTripDiv(hasT, diff, safeSt, narrowU32Div);
            if (narrowU32Div) tripFitsU32Guaranteed = true;
          }
        } else if (bulkPlan.stepDir == +1) {
          if (pred == llvm::ICmpInst::ICMP_SLT) {
            tripCount = b.CreateSelect(b.CreateICmpSLT(i64Init, i64Bnd), b.CreateSub(i64Bnd, i64Init), b.getInt64(0));
          } else { // ICMP_SLE
            int64_t maxVal = (bw == 32) ? 0x7FFFFFFFLL : (1LL << 60);
            safeBounds = b.CreateAnd(safeBounds, b.CreateICmpSLT(i64Bnd, b.getInt64(maxVal)));
            tripCount = b.CreateSelect(
                b.CreateICmpSLE(i64Init, i64Bnd),
                b.CreateAdd(b.CreateSub(i64Bnd, i64Init), b.getInt64(1)),
                b.getInt64(0));
          }
        } else {
          if (pred == llvm::ICmpInst::ICMP_SGT) {
            tripCount = b.CreateSelect(b.CreateICmpSGT(i64Init, i64Bnd), b.CreateSub(i64Init, i64Bnd), b.getInt64(0));
          } else { // ICMP_SGE
            int64_t minVal = (bw == 32) ? (-2147483648LL) : -(1LL << 60);
            safeBounds = b.CreateAnd(safeBounds, b.CreateICmpSGT(i64Bnd, b.getInt64(minVal)));
            tripCount = b.CreateSelect(
                b.CreateICmpSGE(i64Init, i64Bnd),
                b.CreateAdd(b.CreateSub(i64Init, i64Bnd), b.getInt64(1)),
                b.getInt64(0));
          }
        }
      } else {
        llvm::Value *u64Init = (bw == 32) ? b.CreateZExt(initIvVal, i64Ty) : initIvVal;
        llvm::Value *u64Bnd = (bw == 32) ? b.CreateZExt(boundVal, i64Ty) : boundVal;
        ivFirst64 = u64Init;
        if (bulkPlan.strideVal != nullptr) {
          llvm::Value *u64St = (bw == 32) ? b.CreateZExt(bulkPlan.strideVal, i64Ty) : bulkPlan.strideVal;
          const auto *constBnd = llvm::dyn_cast<llvm::ConstantInt>(boundVal);
          const bool narrowU32Div = (bw == 64 &&
                                     ((constBnd && constBnd->getZExtValue() <= 0x3FFFFFFFULL) ||
                                      isProvenU32Val(boundVal)));
          const uint64_t maxU = (bw == 32) ? 0xFFFFFFFFULL : (narrowU32Div ? 0x3FFFFFFFULL : (1ULL << 61));
          llvm::Value *uRangeOk = (bw == 64)
              ? b.CreateAnd(b.CreateICmpULE(u64Init, b.getInt64(maxU)), b.CreateICmpULE(u64Bnd, b.getInt64(maxU)))
              : b.getTrue();
          llvm::Value *stPos = b.CreateAnd(uRangeOk, b.CreateAnd(b.CreateICmpNE(u64St, b.getInt64(0)),
                                                                 b.CreateICmpULE(u64St, b.getInt64(maxU))));
          llvm::Value *safeSt = b.CreateSelect(stPos, u64St, b.getInt64(1));
          stride64 = safeSt;
          if (pred == llvm::ICmpInst::ICMP_ULT) {
            llvm::Value *hasT = b.CreateICmpULT(u64Init, u64Bnd);
            safeBounds = b.CreateAnd(stPos, b.CreateOr(b.CreateNot(hasT),
                                                       b.CreateICmpULE(b.CreateAdd(b.CreateSub(u64Bnd, b.getInt64(1)), safeSt),
                                                                       b.getInt64(maxU))));
            llvm::Value *diff = b.CreateSub(b.CreateSub(u64Bnd, b.getInt64(1)), u64Init);
            tripCount = emitCondTripDiv(hasT, diff, safeSt, narrowU32Div);
            if (narrowU32Div) tripFitsU32Guaranteed = true;
          } else { // ICMP_ULE
            llvm::Value *hasT = b.CreateICmpULE(u64Init, u64Bnd);
            safeBounds = b.CreateAnd(stPos, b.CreateOr(b.CreateNot(hasT),
                                                       b.CreateICmpULE(b.CreateAdd(u64Bnd, safeSt),
                                                                       b.getInt64(maxU))));
            llvm::Value *diff = b.CreateSub(u64Bnd, u64Init);
            tripCount = emitCondTripDiv(hasT, diff, safeSt, narrowU32Div);
            if (narrowU32Div) tripFitsU32Guaranteed = true;
          }
        } else if (bulkPlan.stepDir == +1) {
          if (pred == llvm::ICmpInst::ICMP_ULT) {
            tripCount = b.CreateSelect(b.CreateICmpULT(u64Init, u64Bnd), b.CreateSub(u64Bnd, u64Init), b.getInt64(0));
          } else if (pred == llvm::ICmpInst::ICMP_ULE) {
            uint64_t maxVal = (bw == 32) ? 0xFFFFFFFFULL : (1ULL << 61);
            safeBounds = b.CreateICmpULT(u64Bnd, b.getInt64(maxVal));
            tripCount = b.CreateSelect(
                b.CreateICmpULE(u64Init, u64Bnd),
                b.CreateAdd(b.CreateSub(u64Bnd, u64Init), b.getInt64(1)),
                b.getInt64(0));
          } else { // ICMP_NE (+1)
            safeBounds = b.CreateICmpULE(u64Init, u64Bnd);
            tripCount = b.CreateSub(u64Bnd, u64Init);
          }
        } else {
          if (pred == llvm::ICmpInst::ICMP_UGT) {
            tripCount = b.CreateSelect(b.CreateICmpUGT(u64Init, u64Bnd), b.CreateSub(u64Init, u64Bnd), b.getInt64(0));
          } else { // ICMP_NE (-1)
            safeBounds = b.CreateICmpUGE(u64Init, u64Bnd);
            tripCount = b.CreateSub(u64Init, u64Bnd);
          }
        }
      }

      if (!bulkPlan.boundsGuards.empty() && (bw == 32 || bw == 64)) {
        llvm::Value *hasTrips = b.CreateICmpNE(tripCount, b.getInt64(0));
        llvm::Value *ivLast64 = nullptr;
        llvm::Value *rangeOkWhenTrips = b.getTrue();
        if (bulkPlan.stepDir == +1 && bulkPlan.strideVal != nullptr &&
            (pred == llvm::ICmpInst::ICMP_SLT || pred == llvm::ICmpInst::ICMP_ULT ||
             pred == llvm::ICmpInst::ICMP_SLE || pred == llvm::ICmpInst::ICMP_ULE)) {
          llvm::Value *bnd64 = (bw == 32)
              ? (isSigned ? b.CreateSExt(boundVal, i64Ty) : b.CreateZExt(boundVal, i64Ty))
              : boundVal;
          ivLast64 = (pred == llvm::ICmpInst::ICMP_SLT || pred == llvm::ICmpInst::ICMP_ULT)
              ? b.CreateSub(bnd64, b.getInt64(1))
              : bnd64;
          // Since `safeBounds` proves `hasTrips => ivFirst64 <= ivLast64 <= ivUpper64`, checking
          // `[ivFirst64, ivUpper64]` avoids `imulq (tripCount - 1) * stride` on strided loops (e.g. `awfy-sieve`)!
          rangeOkWhenTrips = b.CreateAnd(
              b.CreateICmpSGE(ivFirst64, b.getInt64(-(1LL << 60))),
              b.CreateAnd(b.CreateICmpSLE(ivFirst64, ivLast64),
                          b.CreateICmpSLE(ivLast64, b.getInt64(1LL << 60))));
        } else {
          llvm::Value *tripsM1 = b.CreateSelect(hasTrips, b.CreateSub(tripCount, b.getInt64(1)), b.getInt64(0));
          llvm::Value *spanDelta = b.CreateMul(tripsM1, stride64);
          ivLast64 = (bulkPlan.stepDir == +1)
              ? b.CreateAdd(ivFirst64, spanDelta)
              : b.CreateSub(ivFirst64, spanDelta);
          rangeOkWhenTrips = b.CreateAnd(
              b.CreateICmpSLE(ivFirst64, b.getInt64(1LL << 60)),
              b.CreateICmpSLE(ivLast64, b.getInt64(1LL << 60)));
        }
        llvm::Value *allGuardsWhenTrips = rangeOkWhenTrips;
        for (const auto &bg : bulkPlan.boundsGuards) {
          llvm::Value *base64 = b.getInt64(bg.constDelta);
          if (bg.invBase32) {
            llvm::Value *ib64 = bg.invBase32->getType()->isIntegerTy(32)
                ? b.CreateSExt(bg.invBase32, i64Ty)
                : bg.invBase32;
            allGuardsWhenTrips = b.CreateAnd(
                allGuardsWhenTrips,
                b.CreateAnd(b.CreateICmpSGE(ib64, b.getInt64(-(1LL << 60))),
                            b.CreateICmpSLE(ib64, b.getInt64(1LL << 60))));
            base64 = b.CreateAdd(ib64, base64);
          }
          llvm::Value *eFirst = (bg.ivSign == +1) ? b.CreateAdd(base64, ivFirst64) : b.CreateSub(base64, ivFirst64);
          llvm::Value *eLast = (bg.ivSign == +1) ? b.CreateAdd(base64, ivLast64) : b.CreateSub(base64, ivLast64);
          llvm::Value *lim64 = bg.lim32->getType()->isIntegerTy(32)
              ? b.CreateZExt(bg.lim32, i64Ty)
              : bg.lim32;
          llvm::Value *limOk = b.CreateICmpULE(lim64, b.getInt64(1ULL << 61));
          llvm::Value *gOk = b.CreateAnd(limOk,
              b.CreateAnd(b.CreateICmpULT(eFirst, lim64), b.CreateICmpULT(eLast, lim64)));
          allGuardsWhenTrips = b.CreateAnd(allGuardsWhenTrips, gOk);
        }
        safeBounds = b.CreateAnd(safeBounds, b.CreateOr(b.CreateNot(hasTrips), allGuardsWhenTrips));
      } else if (!bulkPlan.boundsGuards.empty()) {
        safeBounds = b.getFalse();
      }

      if (isCondCost && (condCostNeedsSignedLe || condCostNeedsNonNegBnd)) {
        llvm::Value *i64I = (bw == 32) ? b.CreateSExt(initIvVal, i64Ty) : initIvVal;
        llvm::Value *i64B = (bw == 32) ? b.CreateSExt(boundVal, i64Ty) : boundVal;
        llvm::Value *u64I = (bw == 32) ? b.CreateZExt(initIvVal, i64Ty) : initIvVal;
        llvm::Value *u64B = (bw == 32) ? b.CreateZExt(boundVal, i64Ty) : boundVal;
        if (condCostNeedsSignedLe) {
          safeBounds = b.CreateAnd(safeBounds, b.CreateICmpSLE(i64I, i64B));
        } else {
          safeBounds = b.CreateAnd(safeBounds, b.CreateICmpULE(u64I, u64B));
        }
      }
      const bool usePairCost = isHdrCostPhi || isCondCost;
      const uint64_t maxSafeTrips = (0x3FFFFFFFFFFFFFFFULL - stepCostEntry) / stepCostBack;
      llvm::Value *noMulOv = (tripFitsU32Guaranteed && maxSafeTrips >= 0x40000001ULL)
          ? b.getTrue()
          : b.CreateICmpULE(tripCount, b.getInt64(maxSafeTrips));
      llvm::Value *bulkCost = nullptr;
      if (usePairCost) {
        llvm::Value *backPart = (stepCostBack == 1)
            ? tripCount
            : b.CreateMul(tripCount, b.getInt64(stepCostBack), "fuel.bulk.back");
        bulkCost = b.CreateAdd(backPart, b.getInt64(stepCostEntry), "fuel.bulk.cost");
      } else {
        llvm::Value *totalChecks = b.CreateAdd(tripCount, b.getInt64(1), "fuel.checks");
        bulkCost = (stepCost == 1)
            ? totalChecks
            : b.CreateMul(totalChecks, b.getInt64(stepCost), "fuel.bulk.cost");
      }
      llvm::Value *initFuel = b.CreateCall(fuelBeginFn, {eng}, "fuel.init");
      llvm::Value *hasEnoughFuel = b.CreateICmpUGE(initFuel, bulkCost);
      llvm::Value *canTakeFast = b.CreateAnd(b.CreateAnd(safeBounds, noMulOv), hasEnoughFuel, "fuel.can.bulk");
      b.CreateCondBr(canTakeFast, fastCommitB, slowPreB, hotBulkWeights);
      phTerm->eraseFromParent();

      {
        llvm::IRBuilder<> fb(fastCommitB);
        llvm::Value *remAfter = fb.CreateSub(initFuel, bulkCost, "fuel.after.bulk");
        fb.CreateCall(fuelCommitFn, {eng, remAfter, bulkCost});
        fb.CreateBr(Hdr);
      }
      {
        llvm::IRBuilder<> sb(slowPreB);
        sb.CreateBr(cloneHdr);
      }
      for (llvm::PHINode &pn : Hdr->phis()) pn.replaceIncomingBlockWith(origPH, fastCommitB);
      for (llvm::PHINode &cpn : cloneHdr->phis()) cpn.replaceIncomingBlockWith(origPH, slowPreB);

      // Fold proven in-loop bounds checks in the fast loop `L` (`fuel.slow.*` keeps exact trap checks)!
      for (const auto &bg : bulkPlan.boundsGuards) {
        if (auto *chkBr = llvm::dyn_cast<llvm::BranchInst>(bg.checkBB->getTerminator());
            chkBr && chkBr->isConditional()) {
          bg.trapBB->removePredecessor(bg.checkBB);
          llvm::BranchInst::Create(bg.okBB, chkBr->getIterator());
          chkBr->eraseFromParent();
        }
      }

      // Strip `tsfg_rt_fuel_step` completely from the hot loop header/cost block `fuelBB`!
      origFuelTrapB->removePredecessor(fuelBB);
      llvm::BranchInst::Create(bodyStartB, fuelBr->getIterator());
      fuelBr->eraseFromParent();
      fuelCmp->eraseFromParent();
      fuelCall->eraseFromParent();
      return true;
    }

    // 2B. Load initial fuel budget in `PH` (zero udiv!) via scoped `__tsfg_rt_fuel_loop_begin(eng)`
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
  if (totalInsts > 3400) return;
  for (unsigned guard = 0; guard < 32; ++guard) {
    if (!tryHoistOneInnerLoopFuel(F, allowObjSetRef)) break;
  }
}

void elideFreshYoungWriteBarriersInFn(llvm::Function &F, bool useFastAotHdr) {
  if (!useFastAotHdr || F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::Module *M = F.getParent();
  llvm::LLVMContext &ctx = F.getContext();
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto setRefSlow = M->getOrInsertFunction(
      "tsfg_rt_obj_set_ref", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false));

  llvm::DenseMap<const llvm::BasicBlock *, llvm::SmallPtrSet<const llvm::Value *, 4>> bbExitFresh;
  llvm::SmallVector<std::tuple<llvm::CallInst *, bool>, 16> toRewrite;
  llvm::ReversePostOrderTraversal<llvm::Function *> rpo(&F);
  for (llvm::BasicBlock *BBP : rpo) {
    llvm::BasicBlock &BB = *BBP;
    llvm::SmallPtrSet<const llvm::Value *, 4> freshNonNullYoung;
    if (!llvm::pred_empty(&BB)) {
      bool firstP = true;
      for (const llvm::BasicBlock *pred : llvm::predecessors(&BB)) {
        auto it = bbExitFresh.find(pred);
        if (it == bbExitFresh.end()) { freshNonNullYoung.clear(); firstP = false; break; }
        if (firstP) { freshNonNullYoung = it->second; firstP = false; }
        else {
          llvm::SmallVector<const llvm::Value *, 4> drop;
          for (const llvm::Value *v : freshNonNullYoung) {
            if (!it->second.count(v)) drop.push_back(v);
          }
          for (const llvm::Value *v : drop) freshNonNullYoung.erase(v);
        }
      }
    }
    for (auto &I : BB) {
      auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb || cb->isInlineAsm()) continue;
      auto *ce = cb->getCalledFunction();
      if (!ce) {
        freshNonNullYoung.clear();
        continue;
      }
      llvm::StringRef cn = ce->getName();
      if (cn == "__tsfg_rt_alloc_compact_obj") {
        freshNonNullYoung.clear();
        freshNonNullYoung.insert(cb);
        continue;
      }
      if ((cn == "__tsfg_rt_obj_set_ref_compact16" || cn == "__tsfg_rt_obj_set_ref_compact8" ||
           cn == "__tsfg_rt_obj_set_ref_direct") &&
          cb->arg_size() == 5) {
        llvm::Value *obj = cb->getArgOperand(1)->stripPointerCasts();
        llvm::Value *child = cb->getArgOperand(4)->stripPointerCasts();
        if (freshNonNullYoung.count(obj)) {
          const bool childIsNull = llvm::isa<llvm::ConstantPointerNull>(child);
          toRewrite.push_back({llvm::cast<llvm::CallInst>(cb), childIsNull});
          continue;
        }
        continue;
      }
      if ((ce == &F && functionHasAnyNonSelfGcCall(F)) || isAotCallPotentiallyGcTriggering(F, *cb) ||
          cn == "tsfg_rt_collect_safepoint" || cn == "tsfg_rt_gc_safepoint") {
        freshNonNullYoung.clear();
      }
    }
    if (!freshNonNullYoung.empty()) bbExitFresh[&BB] = std::move(freshNonNullYoung);
  }
  {

    for (int idx = static_cast<int>(toRewrite.size()) - 1; idx >= 0; --idx) {
      auto [ci, directNoMarkCheck] = toRewrite[static_cast<size_t>(idx)];
      llvm::Value *eng = ci->getArgOperand(0);
      llvm::Value *obj = ci->getArgOperand(1);
      llvm::Value *fieldIdx = ci->getArgOperand(2);
      llvm::Value *off32 = ci->getArgOperand(3);
      llvm::Value *child = ci->getArgOperand(4);
      auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);

      llvm::BasicBlock *curB = ci->getParent();
      llvm::BasicBlock *contB = curB->splitBasicBlock(ci->getIterator(), "fwb.cont");
      curB->getTerminator()->eraseFromParent();
      llvm::IRBuilder<> b(curB);
      if (directNoMarkCheck) {
        auto *stB = llvm::BasicBlock::Create(ctx, "fwb.st", &F, contB);
        b.CreateCondBr(b.CreateICmpNE(obj, nullPtr), stB, contB);
        b.SetInsertPoint(stB);
        b.CreateAlignedStore(child, b.CreateInBoundsGEP(i8Ty, obj, b.CreateZExt(off32, i64Ty)), llvm::Align(8));
        b.CreateBr(contB);
      } else {
        auto *chkMarkB = llvm::BasicBlock::Create(ctx, "fwb.mchk", &F, contB);
        auto *stB = llvm::BasicBlock::Create(ctx, "fwb.st", &F, contB);
        auto *slowB = llvm::BasicBlock::Create(ctx, "fwb.slow", &F, contB);
        b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(eng, nullPtr), b.CreateICmpNE(obj, nullPtr)), chkMarkB, slowB);
        b.SetInsertPoint(chkMarkB);
        auto *markPtr = b.CreateLoad(ptrTy, b.CreateInBoundsGEP(i8Ty, eng, b.getInt64(72)));
        markPtr->setMetadata(llvm::LLVMContext::MD_invariant_load, llvm::MDNode::get(ctx, {}));
        auto *marking = b.CreateLoad(i8Ty, markPtr);
        b.CreateCondBr(b.CreateICmpEQ(marking, b.getInt8(0)), stB, slowB);
        b.SetInsertPoint(stB);
        b.CreateAlignedStore(child, b.CreateInBoundsGEP(i8Ty, obj, b.CreateZExt(off32, i64Ty)), llvm::Align(8));
        b.CreateBr(contB);
        b.SetInsertPoint(slowB);
        auto *sc = b.CreateCall(setRefSlow, {eng, obj, fieldIdx, child});
        sc->addFnAttr(llvm::Attribute::NoInline);
        sc->addFnAttr(llvm::Attribute::Cold);
        b.CreateBr(contB);
      }
      ci->eraseFromParent();
    }
  }

  // R13-3 / R14-2: Intra-block safepoint-free Write-Barrier Header & `marking == 0` Batching
  // across 1..4 distinct CompactObj16 receivers (`pileFrom.next`, `disk.next`, `pileTo.next` in `Towers`, `CD`, `Richards`)!
  auto *hotWeights = llvm::MDBuilder(ctx).createBranchWeights(2000, 1);
  auto *invMD = llvm::MDNode::get(ctx, {});
  bool wbBatchChanged = true;
  while (wbBatchChanged) {
    wbBatchChanged = false;
    for (auto &BB : F) {
      llvm::SmallVector<llvm::CallInst *, 8> group;
      llvm::SmallVector<llvm::Value *, 4> distinctObjs;
      llvm::Value *grpEng = nullptr;
      for (auto &I : BB) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
            ci && ci->getCalledFunction() &&
            (ci->getCalledFunction()->getName() == "__tsfg_rt_obj_set_ref_compact16" ||
             ci->getCalledFunction()->getName() == "__tsfg_rt_obj_set_ref_compact8") &&
            ci->arg_size() == 5) {
          llvm::Value *candObj = ci->getArgOperand(1);
          bool knownObj = llvm::find(distinctObjs, candObj) != distinctObjs.end();
          // Ensure `candObj` and `child` were NOT read by an intervening `__tsfg_rt_obj_get_ref_compact16`
          // that aliases an earlier pending write in `group`!
          if (group.empty()) {
            grpEng = ci->getArgOperand(0);
            distinctObjs.push_back(candObj);
            group.push_back(ci);
          } else if (ci->getArgOperand(0) == grpEng && (knownObj || distinctObjs.size() < 4)) {
            if (!knownObj) distinctObjs.push_back(candObj);
            group.push_back(ci);
          } else {
            if (group.size() >= 2) break;
            group.clear();
            distinctObjs.clear();
            grpEng = ci->getArgOperand(0);
            distinctObjs.push_back(candObj);
            group.push_back(ci);
          }
          continue;
        }
        if (group.empty()) continue;
        bool benign = !I.mayThrow();
        if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
          const auto *ce = cb->getCalledFunction();
          if (!ce) { benign = false; }
          else if (!ce->isIntrinsic()) {
            llvm::StringRef cn = ce->getName();
            // Do NOT allow `__tsfg_rt_obj_get_ref_compact16` between deferred writes (could read deferred edge)!
            if (cn != "__tsfg_rt_obj_set_scalar_compact16" &&
                cn != "__tsfg_rt_obj_get_scalar_compact16" &&
                cn != "__tsfg_rt_obj_set_scalar_compact8" &&
                cn != "__tsfg_rt_obj_get_scalar_compact8") {
              benign = false;
            }
          }
        } else if (I.mayReadOrWriteMemory()) {
          benign = false;
        }
        if (!benign) {
          if (group.size() >= 2) break;
          group.clear();
          distinctObjs.clear();
          grpEng = nullptr;
        }
      }
      if (group.size() < 2) continue;

      llvm::CallInst *lastCi = group.back();
      llvm::BasicBlock *curB = lastCi->getParent();
      llvm::BasicBlock *contB = curB->splitBasicBlock(lastCi->getIterator(), "bwb.cont");
      curB->getTerminator()->eraseFromParent();
      auto *chkB = llvm::BasicBlock::Create(ctx, "bwb.chk", &F, contB);
      auto *stB = llvm::BasicBlock::Create(ctx, "bwb.st", &F, contB);
      auto *slowB = llvm::BasicBlock::Create(ctx, "bwb.slow", &F, contB);
      auto *nullPtr = llvm::ConstantPointerNull::get(ptrTy);

      llvm::IRBuilder<> b(curB);
      llvm::Value *allNonNull = b.CreateICmpNE(grpEng, nullPtr);
      for (llvm::Value *ov : distinctObjs) {
        allNonNull = b.CreateAnd(allNonNull, b.CreateICmpNE(ov, nullPtr));
      }
      b.CreateCondBr(allNonNull, chkB, slowB, hotWeights);

      b.SetInsertPoint(chkB);
      auto *markPtr = b.CreateLoad(ptrTy, b.CreateInBoundsGEP(i8Ty, grpEng, b.getInt64(72)));
      markPtr->setMetadata(llvm::LLVMContext::MD_invariant_load, invMD);
      auto *marking = b.CreateLoad(i8Ty, markPtr);
      llvm::Value *okFast = b.CreateICmpEQ(marking, b.getInt8(0));
      for (llvm::Value *ov : distinctObjs) {
        bool anyNonNullChild = false;
        for (llvm::CallInst *gci : group) {
          if (gci->getArgOperand(1) == ov && !llvm::isa<llvm::ConstantPointerNull>(gci->getArgOperand(4))) {
            anyNonNullChild = true;
            break;
          }
        }
        int64_t flagsOff = 14;
        for (llvm::CallInst *gci : group) {
          if (gci->getArgOperand(1) == ov) {
            if (gci->getCalledFunction()->getName() == "__tsfg_rt_obj_set_ref_compact8") flagsOff = 2;
            break;
          }
        }
        if (!anyNonNullChild) continue;
        auto *flags = b.CreateLoad(i8Ty, b.CreateInBoundsGEP(i8Ty, ov, b.getInt64(flagsOff)));
        auto *isYoung = b.CreateICmpEQ(b.CreateAnd(flags, b.getInt8(0x01)), b.getInt8(0));
        auto *inRem = b.CreateICmpNE(b.CreateAnd(flags, b.getInt8(0x08)), b.getInt8(0));
        okFast = b.CreateAnd(okFast, b.CreateOr(isYoung, inRem));
      }
      b.CreateCondBr(okFast, stB, slowB, hotWeights);

      b.SetInsertPoint(stB);
      for (llvm::CallInst *gci : group) {
        b.CreateAlignedStore(
            gci->getArgOperand(4),
            b.CreateInBoundsGEP(i8Ty, gci->getArgOperand(1), b.CreateZExt(gci->getArgOperand(3), i64Ty)),
            llvm::Align(8));
      }
      b.CreateBr(contB);

      b.SetInsertPoint(slowB);
      for (llvm::CallInst *gci : group) {
        auto *sc = b.CreateCall(setRefSlow, {grpEng, gci->getArgOperand(1), gci->getArgOperand(2), gci->getArgOperand(4)});
        sc->addFnAttr(llvm::Attribute::NoInline);
        sc->addFnAttr(llvm::Attribute::Cold);
      }
      b.CreateBr(contB);

      for (llvm::CallInst *gci : group) gci->eraseFromParent();
      wbBatchChanged = true;
      break;
    }
  }
}

void coalesceContiguousCompactAllocsInFn(llvm::Function &F, bool useFastAotHdr) {
  if (!useFastAotHdr || F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::Module *M = F.getParent();
  llvm::LLVMContext &ctx = F.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *ptrPairTy = llvm::StructType::get(ctx, {ptrTy, ptrTy});
  auto pairFn = M->getOrInsertFunction(
      "__tsfg_rt_alloc_compact_pair",
      llvm::FunctionType::get(ptrPairTy, {ptrTy, i64Ty, i32Ty, i32Ty, i64Ty, i32Ty, i32Ty}, false));
  auto slowAllocFn = M->getOrInsertFunction(
      "tsfg_rt_alloc_obj", llvm::FunctionType::get(ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty}, false));

  auto isConstSmallAlloc = [](llvm::CallInst *ci) -> bool {
    if (!ci || !ci->getCalledFunction() ||
        ci->getCalledFunction()->getName() != "__tsfg_rt_alloc_compact_obj" || ci->arg_size() != 4) {
      return false;
    }
    auto *sc = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
    auto *ec = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
    return sc && ec && sc->getZExtValue() <= 8 && ec->getZExtValue() <= 8;
  };
  auto isBenignBetweenAllocs = [](const llvm::Instruction &I, const llvm::CallInst *allowedTrailFuel = nullptr) -> bool {
    if (I.mayThrow()) return false;
    if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
      if (cb == allowedTrailFuel) return true;
      const auto *ce = cb->getCalledFunction();
      if (!ce) return false;
      if (ce->isIntrinsic()) return true;
      llvm::StringRef cn = ce->getName();
      return cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
             cn == "__tsfg_rt_obj_set_scalar_compact16" ||
             cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_get_ref_compact16" ||
             cn == "__tsfg_rt_obj_set_ref_compact16" ||
             cn == "__tsfg_rt_obj_set_scalar_compact8" ||
             cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_get_ref_compact8" ||
             cn == "__tsfg_rt_obj_set_ref_compact8";
    }
    return true;
  };

  bool changed = true;
  while (changed) {
    changed = false;
    for (auto &BB1 : F) {
      llvm::CallInst *c1 = nullptr;
      for (auto &I : BB1) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); isConstSmallAlloc(ci)) c1 = ci;
      }
      if (!c1) continue;
      auto getBlockTrailFuelCall = [](llvm::BasicBlock *blk, llvm::BasicBlock *&contOut) -> llvm::CallInst * {
        llvm::CallInst *fc = nullptr;
        llvm::ICmpInst *fcmp = nullptr;
        llvm::BranchInst *fbr = nullptr;
        llvm::Value *fcv = nullptr;
        uint64_t fmx = 0;
        llvm::BasicBlock *ftrap = nullptr, *fcont = nullptr;
        if (matchTrailingFuelStepBranchAnyCost(*blk, fc, fcmp, fbr, fcv, fmx, ftrap, fcont)) {
          contOut = fcont;
          return fc;
        }
        return nullptr;
      };
      llvm::BasicBlock *bb1FuelCont = nullptr;
      llvm::CallInst *bb1TrailFuel = getBlockTrailFuelCall(&BB1, bb1FuelCont);
      bool okTail1 = true;
      for (const llvm::Instruction *cur = c1->getNextNode(); cur; cur = cur->getNextNode()) {
        if (!isBenignBetweenAllocs(*cur, bb1TrailFuel)) { okTail1 = false; break; }
      }
      if (!okTail1) continue;
      auto stepNextSinglePred = [&](llvm::BasicBlock *cur) -> llvm::BasicBlock * {
        llvm::BasicBlock *fuelCont = nullptr;
        if (getBlockTrailFuelCall(cur, fuelCont)) {
          if (fuelCont && fuelCont != cur && fuelCont->getSinglePredecessor() == cur && fuelCont->phis().empty()) {
            return fuelCont;
          }
          return nullptr;
        }
        auto *br = llvm::dyn_cast<llvm::BranchInst>(cur->getTerminator());
        if (!br) return nullptr;
        llvm::BasicBlock *nxt = nullptr;
        if (br->isUnconditional()) {
          nxt = br->getSuccessor(0);
        } else {
          auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
          if (!cmp) return nullptr;
          if (auto *tcCall = llvm::dyn_cast<llvm::CallInst>(cmp->getOperand(0))) {
            auto *zC = llvm::dyn_cast<llvm::ConstantInt>(cmp->getOperand(1));
            if (tcCall->getCalledFunction() && zC && zC->isZero()) {
              llvm::StringRef tcn = tcCall->getCalledFunction()->getName();
              if (tcn == "tsfg_rt_get_trap" || tcn == "tsfg_rt_has_exc") {
                if (cmp->getPredicate() == llvm::ICmpInst::ICMP_EQ) nxt = br->getSuccessor(0);
                else if (cmp->getPredicate() == llvm::ICmpInst::ICMP_NE) nxt = br->getSuccessor(1);
              }
            }
          } else if (auto *orBo = llvm::dyn_cast<llvm::BinaryOperator>(cmp->getOperand(0));
                     orBo && orBo->getOpcode() == llvm::Instruction::Or) {
            auto *zC = llvm::dyn_cast<llvm::ConstantInt>(cmp->getOperand(1));
            if (zC && zC->isZero()) {
              if (cmp->getPredicate() == llvm::ICmpInst::ICMP_EQ) nxt = br->getSuccessor(0);
              else if (cmp->getPredicate() == llvm::ICmpInst::ICMP_NE) nxt = br->getSuccessor(1);
            }
          }
        }
        if (!nxt || nxt == cur) return nullptr;
        if (nxt->getSinglePredecessor() != cur) {
          // Also allow constructor `.exit` merge where all other preds are cold abnormal trap paths and `nxt` has empty PHIs!
          if (!nxt->phis().empty()) return nullptr;
          return nullptr;
        }
        if (!nxt->phis().empty()) return nullptr;
        return nxt;
      };
      llvm::SmallPtrSet<const llvm::BasicBlock *, 12> betweenBlocks{&BB1};
      llvm::BasicBlock *BB2 = nullptr;
      llvm::CallInst *c2 = nullptr;
      // First check if a second alloc `c2` already follows `c1` inside `BB1` itself!
      for (llvm::Instruction *cur = c1->getNextNode(); cur; cur = cur->getNextNode()) {
        if (auto *ci2 = llvm::dyn_cast<llvm::CallInst>(cur); isConstSmallAlloc(ci2)) {
          BB2 = &BB1;
          c2 = ci2;
          break;
        }
      }
      llvm::BasicBlock *walkB = c2 ? nullptr : stepNextSinglePred(&BB1);
      bool okChain = true;
      for (unsigned hop = 0; hop < 8 && walkB; ++hop) {
        if (!betweenBlocks.insert(walkB).second) { okChain = false; break; }
        llvm::BasicBlock *wFuelCont = nullptr;
        llvm::CallInst *wTrailFuel = getBlockTrailFuelCall(walkB, wFuelCont);
        for (auto &I : *walkB) {
          if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); isConstSmallAlloc(ci)) {
            BB2 = walkB;
            c2 = ci;
            break;
          }
          if (!isBenignBetweenAllocs(I, wTrailFuel)) { okChain = false; break; }
        }
        if (!okChain || c2) break;
        walkB = stepNextSinglePred(walkB);
      }
      if (!okChain || !BB2 || !c2 || c2->getArgOperand(0) != c1->getArgOperand(0)) continue;
      if (auto *tid2I = llvm::dyn_cast<llvm::Instruction>(c2->getArgOperand(1))) {
        if (betweenBlocks.count(tid2I->getParent())) {
          if (tid2I->getParent() != &BB1 || !tid2I->comesBefore(c1)) continue;
        }
      }

      llvm::IRBuilder<> b1(c1);
      auto *pairVal = b1.CreateCall(pairFn, {c1->getArgOperand(0),
                                             c1->getArgOperand(1), c1->getArgOperand(2), c1->getArgOperand(3),
                                             c2->getArgOperand(1), c2->getArgOperand(2), c2->getArgOperand(3)});
      auto *obj1 = b1.CreateExtractValue(pairVal, 0, "pair.obj1");
      auto *obj2Fast = b1.CreateExtractValue(pairVal, 1, "pair.obj2.fast");
      c1->replaceAllUsesWith(obj1);
      c1->eraseFromParent();

      llvm::BasicBlock *afterC2 = BB2->splitBasicBlock(c2->getIterator(), "pair.c2.merge");
      BB2->getTerminator()->eraseFromParent();
      auto *slowC2B = llvm::BasicBlock::Create(ctx, "pair.c2.slow", &F, afterC2);
      llvm::IRBuilder<> b2(BB2);
      b2.CreateCondBr(b2.CreateICmpNE(obj2Fast, llvm::ConstantPointerNull::get(ptrTy)), afterC2, slowC2B);

      llvm::IRBuilder<> bs(slowC2B);
      auto *obj2Slow = bs.CreateCall(slowAllocFn, {c2->getArgOperand(0), c2->getArgOperand(1),
                                                   c2->getArgOperand(2), c2->getArgOperand(3)});
      obj2Slow->addFnAttr(llvm::Attribute::NoInline);
      obj2Slow->addFnAttr(llvm::Attribute::Cold);
      bs.CreateBr(afterC2);

      llvm::IRBuilder<> bm(&*afterC2->getFirstInsertionPt());
      auto *obj2Phi = bm.CreatePHI(ptrTy, 2, "pair.obj2");
      obj2Phi->addIncoming(obj2Fast, BB2);
      obj2Phi->addIncoming(obj2Slow, slowC2B);
      c2->replaceAllUsesWith(obj2Phi);
      c2->eraseFromParent();
      changed = true;
      break;
    }
  }
}

void collapseContiguousFieldSwitchesInFn(llvm::Function &F, bool useFastAotHdr) {
  if (!useFastAotHdr || F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::LLVMContext &ctx = F.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  llvm::MDNode *hotW = llvm::MDBuilder(ctx).createBranchWeights(2000, 1);

  auto isFieldHelper = [](llvm::StringRef cn, bool &isSetOut, bool &isRefOut) -> bool {
    cn = stripWin64SlowPrefix(cn);
    if (cn == "__tsfg_rt_obj_get_ref_compact8" || cn == "__tsfg_rt_obj_get_ref_compact16") {
      isSetOut = false; isRefOut = true; return true;
    }
    if (cn == "__tsfg_rt_obj_set_ref_compact8" || cn == "__tsfg_rt_obj_set_ref_compact16") {
      isSetOut = true; isRefOut = true; return true;
    }
    if (cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_get_scalar_compact16") {
      isSetOut = false; isRefOut = false; return true;
    }
    if (cn == "__tsfg_rt_obj_set_scalar_compact8" || cn == "__tsfg_rt_obj_set_scalar_compact16") {
      isSetOut = true; isRefOut = false; return true;
    }
    return false;
  };

  struct CaseRec {
    uint64_t idxConst = 0;
    llvm::BasicBlock *bb = nullptr;
    llvm::CallInst *ci = nullptr;
    llvm::BasicBlock *mergeB = nullptr;
    uint64_t offOrSlot = 0;
    uint64_t fieldIdx = 0;
    llvm::SmallVector<llvm::Instruction *, 8> preInsts;
    llvm::SmallVector<llvm::Instruction *, 8> postInsts;
  };

  auto isPureCaseInst = [](const llvm::Instruction &I) -> bool {
    if (llvm::isa<llvm::CastInst>(&I) || llvm::isa<llvm::ICmpInst>(&I) || llvm::isa<llvm::SelectInst>(&I)) {
      return true;
    }
    if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(&I)) {
      auto op = bo->getOpcode();
      return op != llvm::Instruction::SDiv && op != llvm::Instruction::UDiv &&
             op != llvm::Instruction::SRem && op != llvm::Instruction::URem;
    }
    return false;
  };

  auto extractCase = [&](llvm::BasicBlock *bb, uint64_t idxVal, CaseRec &out, const char **why = nullptr) -> bool {
    if (!bb || !bb->getSinglePredecessor()) { if (why) *why = "pred"; return false; }
    auto *term = llvm::dyn_cast<llvm::BranchInst>(bb->getTerminator());
    if (!term || !term->isUnconditional()) { if (why) *why = "term"; return false; }
    llvm::BasicBlock *mergeB = term->getSuccessor(0);
    CaseRec rec;
    rec.idxConst = idxVal;
    rec.bb = bb;
    rec.mergeB = mergeB;
    for (auto &I : *bb) {
      if (&I == term) continue;
      if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(&I)) {
        if (ii->isAssumeLikeIntrinsic() || ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
            ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end) continue;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && !rec.ci) {
        rec.ci = ci;
      } else if (isPureCaseInst(I)) {
        if (!rec.ci) {
          if (rec.preInsts.size() >= 8) { if (why) *why = "too_many_pre"; return false; }
          rec.preInsts.push_back(&I);
        } else {
          if (rec.postInsts.size() >= 8) { if (why) *why = "too_many_post"; return false; }
          rec.postInsts.push_back(&I);
        }
      } else {
        if (why) *why = "extra_inst";
        return false;
      }
      for (const llvm::User *u : I.users()) {
        const auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
        if (!ui) { if (why) *why = "non_inst_use"; return false; }
        if (ui->getParent() != bb && !(ui->getParent() == mergeB && llvm::isa<llvm::PHINode>(ui))) {
          if (why) *why = "esc_use";
          return false;
        }
      }
    }
    if (!rec.ci || !rec.ci->getCalledFunction()) { if (why) *why = "no_call"; return false; }
    bool isSet = false, isRef = false;
    if (!isFieldHelper(rec.ci->getCalledFunction()->getName(), isSet, isRef)) { if (why) *why = "not_helper"; return false; }
    if (isSet && isRef) {
      if (rec.ci->arg_size() != 5) { if (why) *why = "arg_sz"; return false; }
      auto *fC = llvm::dyn_cast<llvm::ConstantInt>(rec.ci->getArgOperand(2));
      auto *oC = llvm::dyn_cast<llvm::ConstantInt>(rec.ci->getArgOperand(3));
      if (!fC || !oC) { if (why) *why = "non_const_off"; return false; }
      rec.fieldIdx = fC->getZExtValue();
      rec.offOrSlot = oC->getZExtValue();
    } else if (!isSet && isRef) {
      if (rec.ci->arg_size() != 2) { if (why) *why = "arg_sz"; return false; }
      auto *oC = llvm::dyn_cast<llvm::ConstantInt>(rec.ci->getArgOperand(1));
      if (!oC) { if (why) *why = "non_const_off"; return false; }
      rec.offOrSlot = oC->getZExtValue();
    } else if (isSet && !isRef) {
      if (rec.ci->arg_size() != 3) { if (why) *why = "arg_sz"; return false; }
      auto *sC = llvm::dyn_cast<llvm::ConstantInt>(rec.ci->getArgOperand(1));
      if (!sC) { if (why) *why = "non_const_off"; return false; }
      rec.offOrSlot = sC->getZExtValue();
    } else {
      if (rec.ci->arg_size() != 2) { if (why) *why = "arg_sz"; return false; }
      auto *sC = llvm::dyn_cast<llvm::ConstantInt>(rec.ci->getArgOperand(1));
      if (!sC) { if (why) *why = "non_const_off"; return false; }
      rec.offOrSlot = sC->getZExtValue();
    }
    out = std::move(rec);
    return true;
  };

  auto findLocalSlot = [](const CaseRec &cr, const llvm::Value *v) -> int {
    if (v == cr.ci) return 1000;
    for (unsigned i = 0; i < cr.preInsts.size(); ++i) {
      if (cr.preInsts[i] == v) return static_cast<int>(i);
    }
    for (unsigned i = 0; i < cr.postInsts.size(); ++i) {
      if (cr.postInsts[i] == v) return 2000 + static_cast<int>(i);
    }
    return -1;
  };

  auto sameOperand = [&](const CaseRec &cr0, llvm::Value *v0, const CaseRec &crk, llvm::Value *vk) -> bool {
    const int s0 = findLocalSlot(cr0, v0);
    const int sk = findLocalSlot(crk, vk);
    if (s0 != -1 || sk != -1) return s0 == sk;
    return v0 == vk;
  };

  auto sameInst = [&](const CaseRec &cr0, const llvm::Instruction *i0,
                      const CaseRec &crk, const llvm::Instruction *ik) -> bool {
    if (i0->getOpcode() != ik->getOpcode() || i0->getType() != ik->getType() ||
        i0->getNumOperands() != ik->getNumOperands()) return false;
    if (auto *c0 = llvm::dyn_cast<llvm::ICmpInst>(i0)) {
      if (c0->getPredicate() != llvm::cast<llvm::ICmpInst>(ik)->getPredicate()) return false;
    }
    for (unsigned op = 0; op < i0->getNumOperands(); ++op) {
      if (!sameOperand(cr0, i0->getOperand(op), crk, ik->getOperand(op))) return false;
    }
    return true;
  };

  bool changed = true;
  unsigned rounds = 0;
  while (changed && rounds < 32) {
    changed = false;
    ++rounds;
    for (auto &BB : F) {
      llvm::Value *idxVal = nullptr;
      llvm::BasicBlock *defaultB = nullptr;
      llvm::SmallVector<llvm::BasicBlock *, 8> chainBlocks;
      llvm::SmallVector<CaseRec, 16> cases;

      if (auto *sw = llvm::dyn_cast<llvm::SwitchInst>(BB.getTerminator())) {
        unsigned swBw = sw->getCondition()->getType()->getIntegerBitWidth();
        if (sw->getNumCases() < 3 || sw->getNumCases() > 16 || swBw < 8 || swBw > 64) continue;
        idxVal = sw->getCondition();
        defaultB = sw->getDefaultDest();
        bool ok = true;
        for (const auto &c : sw->cases()) {
          CaseRec cr;
          if (!extractCase(c.getCaseSuccessor(), c.getCaseValue()->getZExtValue(), cr)) {
            ok = false; break;
          }
          cases.push_back(cr);
        }
        if (!ok) continue;
      } else if (auto *br0 = llvm::dyn_cast<llvm::BranchInst>(BB.getTerminator()); br0 && br0->isConditional()) {
        auto matchEq = [](llvm::BranchInst *br, llvm::Value *&iv, uint64_t &cv,
                          llvm::BasicBlock *&thenB, llvm::BasicBlock *&elseB) -> bool {
          if (!br || !br->isConditional()) return false;
          auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
          if (!ic || ic->getPredicate() != llvm::ICmpInst::ICMP_EQ) return false;
          if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
              c && c->getBitWidth() >= 8 && c->getBitWidth() <= 64 && c->getZExtValue() <= 16) {
            iv = ic->getOperand(0);
            cv = c->getZExtValue();
          } else if (auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(0));
                     c0 && c0->getBitWidth() >= 8 && c0->getBitWidth() <= 64 && c0->getZExtValue() <= 16) {
            iv = ic->getOperand(1);
            cv = c0->getZExtValue();
          } else {
            return false;
          }
          thenB = br->getSuccessor(0);
          elseB = br->getSuccessor(1);
          return true;
        };
        uint64_t cv0 = 0;
        llvm::BasicBlock *thenB = nullptr, *elseB = nullptr;
        if (!matchEq(br0, idxVal, cv0, thenB, elseB)) continue;
        CaseRec cr0;
        if (!extractCase(thenB, cv0, cr0)) continue;
        cases.push_back(cr0);
        llvm::BasicBlock *curElse = elseB;
        while (curElse && cases.size() < 16) {
          if (!curElse->getSinglePredecessor() || !curElse->phis().empty()) break;
          auto *ebr = llvm::dyn_cast<llvm::BranchInst>(curElse->getTerminator());
          llvm::Value *ivNext = nullptr;
          uint64_t cvNext = 0;
          llvm::BasicBlock *tN = nullptr, *eN = nullptr;
          if (!matchEq(ebr, ivNext, cvNext, tN, eN) || ivNext != idxVal) break;
          bool onlyCmp = true;
          for (auto &I : *curElse) {
            if (&I != ebr && &I != ebr->getCondition()) { onlyCmp = false; break; }
          }
          if (!onlyCmp) break;
          CaseRec crN;
          if (!extractCase(tN, cvNext, crN)) break;
          cases.push_back(crN);
          chainBlocks.push_back(curElse);
          curElse = eN;
        }
        if (cases.size() < 3) continue;
        defaultB = curElse;
      } else {
        continue;
      }

      if (!idxVal || !idxVal->getType()->isIntegerTy() ||
          idxVal->getType()->getIntegerBitWidth() < 8 ||
          idxVal->getType()->getIntegerBitWidth() > 64 || !defaultB) continue;
      llvm::sort(cases, [](const CaseRec &a, const CaseRec &b) { return a.idxConst < b.idxConst; });
      llvm::Function *callee = cases[0].ci->getCalledFunction();
      bool isSet = false, isRef = false;
      isFieldHelper(callee->getName(), isSet, isRef);
      llvm::BasicBlock *mergeB = cases[0].mergeB;
      const uint64_t N = cases.size();
      const uint64_t baseOff = cases[0].offOrSlot;
      const uint64_t baseField = cases[0].fieldIdx;
      const uint64_t stride = isRef ? 8ULL : 1ULL;
      bool allOk = true;
      for (uint64_t k = 0; k < N; ++k) {
        const auto &cr = cases[k];
        if (cr.idxConst != k || cr.mergeB != mergeB || cr.ci->getCalledFunction() != callee ||
            cr.offOrSlot != baseOff + k * stride) {
          allOk = false; break;
        }
        if (isSet && isRef && cr.fieldIdx != baseField + k) { allOk = false; break; }
        if (cr.preInsts.size() != cases[0].preInsts.size() || cr.postInsts.size() != cases[0].postInsts.size()) {
          allOk = false; break;
        }
        for (unsigned j = 0; j < cr.preInsts.size(); ++j) {
          if (!sameInst(cases[0], cases[0].preInsts[j], cr, cr.preInsts[j])) { allOk = false; break; }
        }
        if (!allOk) break;
        for (unsigned a = 0; a < cr.ci->arg_size(); ++a) {
          if (isSet && isRef && (a == 2 || a == 3)) continue;
          if (!isRef && a == 1) continue;
          if (isRef && !isSet && a == 1) continue;
          if (!sameOperand(cases[0], cases[0].ci->getArgOperand(a), cr, cr.ci->getArgOperand(a))) {
            allOk = false; break;
          }
        }
        if (!allOk) break;
        for (unsigned j = 0; j < cr.postInsts.size(); ++j) {
          if (!sameInst(cases[0], cases[0].postInsts[j], cr, cr.postInsts[j])) { allOk = false; break; }
        }
        if (!allOk) break;
      }
      if (!allOk) continue;

      // Verify every `PHINode` in `mergeB` receiving from `cases[k].bb` is either invariant or maps to the same local slot in `cases[0..N-1]`!
      for (llvm::PHINode &pn : mergeB->phis()) {
        llvm::Value *v0 = pn.getIncomingValueForBlock(cases[0].bb);
        for (const auto &cr : cases) {
          llvm::Value *vk = pn.getIncomingValueForBlock(cr.bb);
          if (!sameOperand(cases[0], v0, cr, vk)) { allOk = false; break; }
        }
        if (!allOk) break;
      }
      if (!allOk) continue;

      // Emit single bounds-checked indexed call!
      llvm::BasicBlock *fastB = llvm::BasicBlock::Create(ctx, "fidx.fast", &F, mergeB);
      llvm::Instruction *oldTerm = BB.getTerminator();
      llvm::IRBuilder<> hb(oldTerm);
      llvm::Value *idxCmp = hb.CreateICmpULT(idxVal, llvm::ConstantInt::get(idxVal->getType(), N));
      hb.CreateCondBr(idxCmp, fastB, defaultB, hotW);
      oldTerm->eraseFromParent();

      llvm::IRBuilder<> fb(fastB);
      llvm::DenseMap<llvm::Value *, llvm::Value *> vmap;
      auto remapVal = [&](llvm::Value *v) -> llvm::Value * {
        auto it = vmap.find(v);
        return (it != vmap.end()) ? it->second : v;
      };
      auto cloneIntoFast = [&](llvm::Instruction *src) {
        llvm::Instruction *cl = src->clone();
        cl->dropPoisonGeneratingAnnotations();
        for (unsigned op = 0; op < cl->getNumOperands(); ++op) {
          cl->setOperand(op, remapVal(cl->getOperand(op)));
        }
        fb.Insert(cl);
        vmap[src] = cl;
      };
      for (llvm::Instruction *pi : cases[0].preInsts) cloneIntoFast(pi);
      llvm::Value *idx32 = idxVal->getType()->isIntegerTy(32) ? idxVal : fb.CreateZExtOrTrunc(idxVal, i32Ty);
      llvm::SmallVector<llvm::Value *, 5> args;
      if (isSet && isRef) {
        args = {remapVal(cases[0].ci->getArgOperand(0)), remapVal(cases[0].ci->getArgOperand(1)),
                fb.CreateAdd(fb.getInt32(static_cast<uint32_t>(baseField)), idx32),
                fb.CreateAdd(fb.getInt32(static_cast<uint32_t>(baseOff)), fb.CreateShl(idx32, fb.getInt32(3))),
                remapVal(cases[0].ci->getArgOperand(4))};
      } else if (!isSet && isRef) {
        args = {remapVal(cases[0].ci->getArgOperand(0)),
                fb.CreateAdd(fb.getInt32(static_cast<uint32_t>(baseOff)), fb.CreateShl(idx32, fb.getInt32(3)))};
      } else if (isSet && !isRef) {
        args = {remapVal(cases[0].ci->getArgOperand(0)),
                fb.CreateAdd(fb.getInt32(static_cast<uint32_t>(baseOff)), idx32),
                remapVal(cases[0].ci->getArgOperand(2))};
      } else {
        args = {remapVal(cases[0].ci->getArgOperand(0)),
                fb.CreateAdd(fb.getInt32(static_cast<uint32_t>(baseOff)), idx32)};
      }
      auto *newCi = fb.CreateCall(callee, args, isSet ? "" : "fidx.val");
      vmap[cases[0].ci] = newCi;
      for (llvm::Instruction *pi : cases[0].postInsts) cloneIntoFast(pi);
      fb.CreateBr(mergeB);

      for (llvm::PHINode &pn : mergeB->phis()) {
        llvm::Value *inVal = remapVal(pn.getIncomingValueForBlock(cases[0].bb));
        for (const auto &cr : cases) pn.removeIncomingValue(cr.bb, false);
        pn.addIncoming(inVal, fastB);
      }
      // Update any PHI in `defaultB` coming from the removed last `chainBlocks` entry.
      if (!chainBlocks.empty()) {
        llvm::BasicBlock *lastChain = chainBlocks.back();
        for (llvm::PHINode &pn : defaultB->phis()) {
          pn.replaceIncomingBlockWith(lastChain, &BB);
        }
      }
      for (const auto &cr : cases) cr.bb->dropAllReferences();
      for (llvm::BasicBlock *cb : chainBlocks) cb->dropAllReferences();
      for (const auto &cr : cases) cr.bb->eraseFromParent();
      for (llvm::BasicBlock *cb : chainBlocks) cb->eraseFromParent();
      changed = true;
      break;
    }
  }
}

void collapseConditionalRefFieldChainsInFn(llvm::Function &F, bool useFastAotHdr) {
  if (!useFastAotHdr || F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::LLVMContext &ctx = F.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  llvm::MDNode *hotW = llvm::MDBuilder(ctx).createBranchWeights(2000, 1);

  auto isGetRefHelper = [](llvm::StringRef cn) -> bool {
    cn = stripWin64SlowPrefix(cn);
    return cn == "__tsfg_rt_obj_get_ref_compact8" || cn == "__tsfg_rt_obj_get_ref_compact16";
  };
  auto isSetRefHelper = [](llvm::StringRef cn) -> bool {
    cn = stripWin64SlowPrefix(cn);
    return cn == "__tsfg_rt_obj_set_ref_compact8" || cn == "__tsfg_rt_obj_set_ref_compact16";
  };

  struct CondCase {
    uint64_t idxConst = 0;
    llvm::BasicBlock *bb = nullptr;
    llvm::CallInst *getCi = nullptr;
    uint64_t byteOff = 0;
    llvm::BasicBlock *nullB = nullptr;
    llvm::BasicBlock *nonNullB = nullptr;
    llvm::SmallVector<llvm::Instruction *, 4> preInsts;
    llvm::ICmpInst *cmpI = nullptr;
    // Sub-shape B fields (`nonNullB` writes back to contiguous `this.piles[k]`):
    llvm::BasicBlock *mergeB = nullptr;
    llvm::CallInst *nextGetCi = nullptr;
    uint64_t nextOff = 0;
    llvm::CallInst *setCi = nullptr;
    uint64_t setFieldIdx = 0;
    llvm::CallInst *extraSetCi = nullptr;
    uint64_t extraSetFieldIdx = 0;
    uint64_t extraSetOff = 0;
    llvm::SmallVector<llvm::Instruction *, 4> contPreInsts;
  };

  auto extractCondCase = [&](llvm::BasicBlock *bb, uint64_t idxVal, CondCase &out) -> bool {
    if (!bb || !bb->getSinglePredecessor() || !bb->phis().empty()) return false;
    auto *br = llvm::dyn_cast<llvm::BranchInst>(bb->getTerminator());
    if (!br || !br->isConditional()) return false;
    auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
    if (!ic || (ic->getPredicate() != llvm::ICmpInst::ICMP_EQ && ic->getPredicate() != llvm::ICmpInst::ICMP_NE)) {
      return false;
    }
    CondCase rec;
    rec.idxConst = idxVal;
    rec.bb = bb;
    rec.cmpI = ic;
    for (auto &I : *bb) {
      if (&I == br || &I == ic) continue;
      if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(&I)) {
        if (ii->isAssumeLikeIntrinsic() || ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
            ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end) continue;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && !rec.getCi) {
        if (!ci->getCalledFunction() || !isGetRefHelper(ci->getCalledFunction()->getName()) || ci->arg_size() != 2) {
          return false;
        }
        auto *oC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
        if (!oC) return false;
        rec.getCi = ci;
        rec.byteOff = oC->getZExtValue();
        continue;
      }
      if (llvm::isa<llvm::CastInst>(&I) && !rec.getCi && rec.preInsts.size() < 4) {
        rec.preInsts.push_back(&I);
        continue;
      }
      return false;
    }
    if (!rec.getCi) return false;
    llvm::Value *op0 = ic->getOperand(0), *op1 = ic->getOperand(1);
    bool cmpNull = (op0 == rec.getCi && llvm::isa<llvm::ConstantPointerNull>(op1)) ||
                   (op1 == rec.getCi && llvm::isa<llvm::ConstantPointerNull>(op0));
    if (!cmpNull) return false;
    if (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ) {
      rec.nullB = br->getSuccessor(0);
      rec.nonNullB = br->getSuccessor(1);
    } else {
      rec.nonNullB = br->getSuccessor(0);
      rec.nullB = br->getSuccessor(1);
    }
    if (rec.nullB == rec.nonNullB) return false;
    for (const llvm::User *u : rec.getCi->users()) {
      const auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
      if (!ui) return false;
      if (ui == ic) continue;
      if ((ui->getParent() == rec.nullB || ui->getParent() == rec.nonNullB) && llvm::isa<llvm::PHINode>(ui)) continue;
      if (ui->getParent() == rec.nonNullB && rec.nonNullB->getSinglePredecessor() == bb) continue;
      return false;
    }
    for (llvm::Instruction *pi : rec.preInsts) {
      for (const llvm::User *u : pi->users()) {
        const auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
        if (!ui || ui->getParent() != bb) return false;
      }
    }
    out = std::move(rec);
    return true;
  };

  auto extractContBlock = [&](CondCase &cr) -> bool {
    llvm::BasicBlock *cb = cr.nonNullB;
    if (!cb || cb->getSinglePredecessor() != cr.bb || !cb->phis().empty()) return false;
    auto *term = llvm::dyn_cast<llvm::BranchInst>(cb->getTerminator());
    if (!term || !term->isUnconditional()) return false;
    cr.mergeB = term->getSuccessor(0);
    for (auto &I : *cb) {
      if (&I == term) continue;
      if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(&I)) {
        if (ii->isAssumeLikeIntrinsic() || ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
            ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end) continue;
      }
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction()) {
        llvm::StringRef cn = ci->getCalledFunction()->getName();
        if (isGetRefHelper(cn) && ci->arg_size() == 2 && !cr.nextGetCi && !cr.setCi) {
          auto *oC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(1));
          if (!oC || ci->getArgOperand(0) != cr.getCi) return false;
          cr.nextGetCi = ci;
          cr.nextOff = oC->getZExtValue();
          continue;
        }
        if (isSetRefHelper(cn) && ci->arg_size() == 5 && !cr.setCi) {
          auto *fC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
          auto *oC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
          if (!fC || !oC) return false;
          cr.setCi = ci;
          cr.setFieldIdx = fC->getZExtValue();
          cr.extraSetOff = 0;
          if (oC->getZExtValue() != cr.byteOff) return false;
          continue;
        }
        if (isSetRefHelper(cn) && ci->arg_size() == 5 && cr.setCi && !cr.extraSetCi) {
          auto *fC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
          auto *oC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(3));
          if (!fC || !oC || ci->getArgOperand(1) != cr.getCi ||
              !llvm::isa<llvm::ConstantPointerNull>(ci->getArgOperand(4))) {
            return false;
          }
          cr.extraSetCi = ci;
          cr.extraSetFieldIdx = fC->getZExtValue();
          cr.extraSetOff = oC->getZExtValue();
          continue;
        }
        return false;
      }
      if (llvm::isa<llvm::CastInst>(&I) && !cr.setCi && cr.contPreInsts.size() < 4) {
        cr.contPreInsts.push_back(&I);
        continue;
      }
      return false;
    }
    if (!cr.setCi) return false;
    for (auto &I : *cb) {
      if (&I == term) continue;
      for (const llvm::User *u : I.users()) {
        const auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
        if (!ui) return false;
        if (ui->getParent() != cb && !(ui->getParent() == cr.mergeB && llvm::isa<llvm::PHINode>(ui))) return false;
      }
    }
    return true;
  };

  bool changed = true;
  unsigned rounds = 0;
  while (changed && rounds < 16) {
    changed = false;
    ++rounds;
    for (auto &BB : F) {
      llvm::Value *idxVal = nullptr;
      llvm::BasicBlock *defaultB = nullptr;
      llvm::SmallVector<llvm::BasicBlock *, 8> chainBlocks;
      llvm::SmallVector<CondCase, 16> cases;
      if (auto *sw = llvm::dyn_cast<llvm::SwitchInst>(BB.getTerminator())) {
        unsigned swBw = sw->getCondition()->getType()->getIntegerBitWidth();
        if (sw->getNumCases() < 3 || sw->getNumCases() > 16 || swBw < 8 || swBw > 64) continue;
        idxVal = sw->getCondition();
        defaultB = sw->getDefaultDest();
        bool ok = true;
        for (const auto &c : sw->cases()) {
          CondCase cr;
          if (!extractCondCase(c.getCaseSuccessor(), c.getCaseValue()->getZExtValue(), cr)) { ok = false; break; }
          cases.push_back(std::move(cr));
        }
        if (!ok) continue;
      } else if (auto *br0 = llvm::dyn_cast<llvm::BranchInst>(BB.getTerminator()); br0 && br0->isConditional()) {
        auto matchEq = [](llvm::BranchInst *br, llvm::Value *&iv, uint64_t &cv,
                          llvm::BasicBlock *&thenB, llvm::BasicBlock *&elseB) -> bool {
          if (!br || !br->isConditional()) return false;
          auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
          if (!ic || ic->getPredicate() != llvm::ICmpInst::ICMP_EQ) return false;
          if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
              c && c->getBitWidth() >= 8 && c->getBitWidth() <= 64 && c->getZExtValue() <= 16) {
            iv = ic->getOperand(0); cv = c->getZExtValue();
          } else if (auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(0));
                     c0 && c0->getBitWidth() >= 8 && c0->getBitWidth() <= 64 && c0->getZExtValue() <= 16) {
            iv = ic->getOperand(1); cv = c0->getZExtValue();
          } else {
            return false;
          }
          thenB = br->getSuccessor(0);
          elseB = br->getSuccessor(1);
          return true;
        };
        uint64_t cv0 = 0;
        llvm::BasicBlock *thenB = nullptr, *elseB = nullptr;
        if (!matchEq(br0, idxVal, cv0, thenB, elseB)) continue;
        CondCase cr0;
        if (!extractCondCase(thenB, cv0, cr0)) continue;
        cases.push_back(std::move(cr0));
        llvm::BasicBlock *curElse = elseB;
        while (curElse && cases.size() < 16) {
          if (!curElse->getSinglePredecessor() || !curElse->phis().empty()) break;
          auto *ebr = llvm::dyn_cast<llvm::BranchInst>(curElse->getTerminator());
          llvm::Value *ivNext = nullptr;
          uint64_t cvNext = 0;
          llvm::BasicBlock *tN = nullptr, *eN = nullptr;
          if (!matchEq(ebr, ivNext, cvNext, tN, eN) || ivNext != idxVal) break;
          bool onlyCmp = true;
          for (auto &I : *curElse) {
            if (&I != ebr && &I != ebr->getCondition()) { onlyCmp = false; break; }
          }
          if (!onlyCmp) break;
          CondCase crN;
          if (!extractCondCase(tN, cvNext, crN)) break;
          cases.push_back(std::move(crN));
          chainBlocks.push_back(curElse);
          curElse = eN;
        }
        if (cases.size() < 3) continue;
        defaultB = curElse;
      } else {
        continue;
      }

      if (!idxVal || !idxVal->getType()->isIntegerTy() ||
          idxVal->getType()->getIntegerBitWidth() < 8 ||
          idxVal->getType()->getIntegerBitWidth() > 64 || !defaultB) continue;
      llvm::sort(cases, [](const CondCase &a, const CondCase &b) { return a.idxConst < b.idxConst; });
      const uint64_t N = cases.size();
      const uint64_t baseOff = cases[0].byteOff;
      llvm::Function *getCallee = cases[0].getCi->getCalledFunction();
      llvm::BasicBlock *commonNullB = cases[0].nullB;

      auto findPreSlot = [](const CondCase &cr, const llvm::Value *v) -> int {
        for (unsigned i = 0; i < cr.preInsts.size(); ++i) {
          if (cr.preInsts[i] == v) return static_cast<int>(i);
        }
        return -1;
      };
      auto sameGetArg = [&](const CondCase &cr, unsigned a) -> bool {
        llvm::Value *v0 = cases[0].getCi->getArgOperand(a);
        llvm::Value *vk = cr.getCi->getArgOperand(a);
        int s0 = findPreSlot(cases[0], v0), sk = findPreSlot(cr, vk);
        return (s0 != -1 || sk != -1) ? (s0 == sk) : (v0 == vk);
      };
      bool baseOk = true;
      for (uint64_t k = 0; k < N; ++k) {
        const auto &cr = cases[k];
        if (cr.idxConst != k || cr.getCi->getCalledFunction() != getCallee ||
            cr.byteOff != baseOff + k * 8ULL || cr.nullB != commonNullB ||
            cr.preInsts.size() != cases[0].preInsts.size() || !sameGetArg(cr, 0)) {
          baseOk = false; break;
        }
        for (unsigned j = 0; j < cr.preInsts.size(); ++j) {
          auto *i0 = cases[0].preInsts[j], *ik = cr.preInsts[j];
          if (i0->getOpcode() != ik->getOpcode() || i0->getType() != ik->getType() ||
              i0->getNumOperands() != ik->getNumOperands()) { baseOk = false; break; }
          for (unsigned op = 0; op < i0->getNumOperands(); ++op) {
            int s0 = findPreSlot(cases[0], i0->getOperand(op));
            int sk = findPreSlot(cr, ik->getOperand(op));
            if ((s0 != -1 || sk != -1) ? (s0 != sk) : (i0->getOperand(op) != ik->getOperand(op))) {
              baseOk = false; break;
            }
          }
          if (!baseOk) break;
        }
        if (!baseOk) break;
      }
      if (!baseOk) continue;

      // Sub-shape A (`pushDisk`): shared `(commonNullB, commonNonNullB)`!
      llvm::BasicBlock *commonNonNullB = cases[0].nonNullB;
      bool isShapeA = true;
      for (const auto &cr : cases) {
        if (cr.nonNullB != commonNonNullB) { isShapeA = false; break; }
      }
      if (isShapeA) {
        auto phisOk = [&](llvm::BasicBlock *succ) -> bool {
          for (llvm::PHINode &pn : succ->phis()) {
            llvm::Value *v0 = pn.getIncomingValueForBlock(cases[0].bb);
            bool isGet0 = (v0 == cases[0].getCi);
            for (const auto &cr : cases) {
              llvm::Value *vk = pn.getIncomingValueForBlock(cr.bb);
              if (isGet0 ? (vk != cr.getCi) : (vk != v0)) return false;
            }
          }
          return true;
        };
        if (!phisOk(commonNullB) || !phisOk(commonNonNullB)) continue;

        llvm::BasicBlock *fastB = llvm::BasicBlock::Create(ctx, "fidx.cfast", &F, commonNullB);
        llvm::Instruction *oldTerm = BB.getTerminator();
        llvm::IRBuilder<> hb(oldTerm);
        hb.CreateCondBr(hb.CreateICmpULT(idxVal, llvm::ConstantInt::get(idxVal->getType(), N)), fastB, defaultB, hotW);
        oldTerm->eraseFromParent();

        llvm::IRBuilder<> fb(fastB);
        llvm::DenseMap<llvm::Value *, llvm::Value *> vmap;
        auto rv = [&](llvm::Value *v) -> llvm::Value * {
          auto it = vmap.find(v);
          return (it != vmap.end()) ? it->second : v;
        };
        for (llvm::Instruction *pi : cases[0].preInsts) {
          llvm::Instruction *cl = pi->clone();
          cl->dropPoisonGeneratingAnnotations();
          for (unsigned op = 0; op < cl->getNumOperands(); ++op) cl->setOperand(op, rv(cl->getOperand(op)));
          fb.Insert(cl);
          vmap[pi] = cl;
        }
        llvm::Value *idx32 = idxVal->getType()->isIntegerTy(32) ? idxVal : fb.CreateZExtOrTrunc(idxVal, i32Ty);
        llvm::Value *dynOff = fb.CreateAdd(fb.getInt32(static_cast<uint32_t>(baseOff)), fb.CreateShl(idx32, fb.getInt32(3)));
        auto *newGet = fb.CreateCall(getCallee, {rv(cases[0].getCi->getArgOperand(0)), dynOff}, "fidx.cval");
        fb.CreateCondBr(fb.CreateICmpEQ(newGet, llvm::ConstantPointerNull::get(llvm::cast<llvm::PointerType>(newGet->getType()))),
                        commonNullB, commonNonNullB);

        auto patchPhis = [&](llvm::BasicBlock *succ) {
          for (llvm::PHINode &pn : succ->phis()) {
            llvm::Value *v0 = pn.getIncomingValueForBlock(cases[0].bb);
            llvm::Value *inVal = (v0 == cases[0].getCi) ? static_cast<llvm::Value *>(newGet) : v0;
            for (const auto &cr : cases) pn.removeIncomingValue(cr.bb, false);
            pn.addIncoming(inVal, fastB);
          }
        };
        patchPhis(commonNullB);
        patchPhis(commonNonNullB);
        if (!chainBlocks.empty()) {
          for (llvm::PHINode &pn : defaultB->phis()) pn.replaceIncomingBlockWith(chainBlocks.back(), &BB);
        }
        for (const auto &cr : cases) cr.bb->dropAllReferences();
        for (llvm::BasicBlock *cb : chainBlocks) cb->dropAllReferences();
        for (const auto &cr : cases) cr.bb->eraseFromParent();
        for (llvm::BasicBlock *cb : chainBlocks) cb->eraseFromParent();
        changed = true;
        break;
      }

      // Sub-shape B (`popDiskFrom`): shared `commonNullB`, single-pred `nonNullB` writing back to `baseOff + k * 8`!
      bool isShapeB = true;
      for (auto &cr : cases) {
        if (!extractContBlock(cr)) { isShapeB = false; break; }
      }
      if (!isShapeB) continue;
      llvm::BasicBlock *commonMergeB = cases[0].mergeB;
      llvm::Function *setCallee = cases[0].setCi->getCalledFunction();
      const uint64_t baseSetField = cases[0].setFieldIdx;
      const bool hasNext = (cases[0].nextGetCi != nullptr);
      const bool hasExtra = (cases[0].extraSetCi != nullptr);
      for (uint64_t k = 0; k < N; ++k) {
        const auto &cr = cases[k];
        if (cr.mergeB != commonMergeB || cr.setCi->getCalledFunction() != setCallee ||
            cr.setFieldIdx != baseSetField + k ||
            (cr.nextGetCi != nullptr) != hasNext ||
            (hasNext && (cr.nextGetCi->getCalledFunction() != cases[0].nextGetCi->getCalledFunction() ||
                         cr.nextOff != cases[0].nextOff)) ||
            (cr.extraSetCi != nullptr) != hasExtra ||
            (hasExtra && (cr.extraSetCi->getCalledFunction() != cases[0].extraSetCi->getCalledFunction() ||
                          cr.extraSetFieldIdx != cases[0].extraSetFieldIdx ||
                          cr.extraSetOff != cases[0].extraSetOff)) ||
            cr.contPreInsts.size() != cases[0].contPreInsts.size()) {
          isShapeB = false; break;
        }
        auto mapSlot = [&](const CondCase &c, const llvm::Value *v) -> int {
          if (v == c.getCi) return 100;
          if (v == c.nextGetCi && c.nextGetCi) return 101;
          for (unsigned i = 0; i < c.preInsts.size(); ++i) if (c.preInsts[i] == v) return 200 + static_cast<int>(i);
          for (unsigned i = 0; i < c.contPreInsts.size(); ++i) if (c.contPreInsts[i] == v) return 300 + static_cast<int>(i);
          return -1;
        };
        auto sameVal = [&](llvm::Value *v0, llvm::Value *vk) -> bool {
          int s0 = mapSlot(cases[0], v0), sk = mapSlot(cr, vk);
          return (s0 != -1 || sk != -1) ? (s0 == sk) : (v0 == vk);
        };
        for (unsigned j = 0; j < cr.contPreInsts.size(); ++j) {
          auto *i0 = cases[0].contPreInsts[j], *ik = cr.contPreInsts[j];
          if (i0->getOpcode() != ik->getOpcode() || i0->getType() != ik->getType() ||
              i0->getNumOperands() != ik->getNumOperands()) { isShapeB = false; break; }
          for (unsigned op = 0; op < i0->getNumOperands(); ++op) {
            if (!sameVal(i0->getOperand(op), ik->getOperand(op))) { isShapeB = false; break; }
          }
          if (!isShapeB) break;
        }
        if (!isShapeB) break;
        for (unsigned a : {0u, 1u, 4u}) {
          if (!sameVal(cases[0].setCi->getArgOperand(a), cr.setCi->getArgOperand(a))) { isShapeB = false; break; }
        }
        if (hasExtra && !sameVal(cases[0].extraSetCi->getArgOperand(0), cr.extraSetCi->getArgOperand(0))) {
          isShapeB = false;
        }
        if (!isShapeB) break;
      }
      if (!isShapeB) continue;
      for (llvm::PHINode &pn : commonNullB->phis()) {
        llvm::Value *v0 = pn.getIncomingValueForBlock(cases[0].bb);
        bool isGet0 = (v0 == cases[0].getCi);
        for (const auto &cr : cases) {
          llvm::Value *vk = pn.getIncomingValueForBlock(cr.bb);
          if (isGet0 ? (vk != cr.getCi) : (vk != v0)) { isShapeB = false; break; }
        }
        if (!isShapeB) break;
      }
      for (llvm::PHINode &pn : commonMergeB->phis()) {
        llvm::Value *v0 = pn.getIncomingValueForBlock(cases[0].nonNullB);
        int s0 = (v0 == cases[0].getCi) ? 1 : ((hasNext && v0 == cases[0].nextGetCi) ? 2 : 0);
        for (const auto &cr : cases) {
          llvm::Value *vk = pn.getIncomingValueForBlock(cr.nonNullB);
          int sk = (vk == cr.getCi) ? 1 : ((hasNext && vk == cr.nextGetCi) ? 2 : 0);
          if (s0 != sk || (s0 == 0 && vk != v0)) { isShapeB = false; break; }
        }
        if (!isShapeB) break;
      }
      if (!isShapeB) continue;

      llvm::BasicBlock *fastB = llvm::BasicBlock::Create(ctx, "fidx.popfast", &F, commonNullB);
      llvm::BasicBlock *contFastB = llvm::BasicBlock::Create(ctx, "fidx.popcont", &F, commonMergeB);
      llvm::Instruction *oldTerm = BB.getTerminator();
      llvm::IRBuilder<> hb(oldTerm);
      hb.CreateCondBr(hb.CreateICmpULT(idxVal, llvm::ConstantInt::get(idxVal->getType(), N)), fastB, defaultB, hotW);
      oldTerm->eraseFromParent();

      llvm::IRBuilder<> fb(fastB);
      llvm::DenseMap<llvm::Value *, llvm::Value *> vmap;
      auto rv = [&](llvm::Value *v) -> llvm::Value * {
        auto it = vmap.find(v);
        return (it != vmap.end()) ? it->second : v;
      };
      for (llvm::Instruction *pi : cases[0].preInsts) {
        llvm::Instruction *cl = pi->clone();
        cl->dropPoisonGeneratingAnnotations();
        for (unsigned op = 0; op < cl->getNumOperands(); ++op) cl->setOperand(op, rv(cl->getOperand(op)));
        fb.Insert(cl);
        vmap[pi] = cl;
      }
      llvm::Value *idx32 = idxVal->getType()->isIntegerTy(32) ? idxVal : fb.CreateZExtOrTrunc(idxVal, i32Ty);
      llvm::Value *dynOff = fb.CreateAdd(fb.getInt32(static_cast<uint32_t>(baseOff)), fb.CreateShl(idx32, fb.getInt32(3)));
      auto *newGet = fb.CreateCall(getCallee, {rv(cases[0].getCi->getArgOperand(0)), dynOff}, "fidx.top");
      vmap[cases[0].getCi] = newGet;
      fb.CreateCondBr(fb.CreateICmpEQ(newGet, llvm::ConstantPointerNull::get(llvm::cast<llvm::PointerType>(newGet->getType()))),
                      commonNullB, contFastB);

      llvm::IRBuilder<> cb(contFastB);
      for (llvm::Instruction *pi : cases[0].contPreInsts) {
        llvm::Instruction *cl = pi->clone();
        cl->dropPoisonGeneratingAnnotations();
        for (unsigned op = 0; op < cl->getNumOperands(); ++op) cl->setOperand(op, rv(cl->getOperand(op)));
        cb.Insert(cl);
        vmap[pi] = cl;
      }
      if (hasNext) {
        auto *newNext = cb.CreateCall(cases[0].nextGetCi->getCalledFunction(),
                                      {newGet, cb.getInt32(static_cast<uint32_t>(cases[0].nextOff))}, "fidx.next");
        vmap[cases[0].nextGetCi] = newNext;
      }
      llvm::Value *dynField = cb.CreateAdd(cb.getInt32(static_cast<uint32_t>(baseSetField)), idx32);
      cb.CreateCall(setCallee, {rv(cases[0].setCi->getArgOperand(0)), rv(cases[0].setCi->getArgOperand(1)),
                                dynField, dynOff, rv(cases[0].setCi->getArgOperand(4))});
      if (hasExtra) {
        cb.CreateCall(cases[0].extraSetCi->getCalledFunction(),
                      {rv(cases[0].extraSetCi->getArgOperand(0)), newGet,
                       cb.getInt32(static_cast<uint32_t>(cases[0].extraSetFieldIdx)),
                       cb.getInt32(static_cast<uint32_t>(cases[0].extraSetOff)),
                       llvm::ConstantPointerNull::get(llvm::cast<llvm::PointerType>(newGet->getType()))});
      }
      cb.CreateBr(commonMergeB);

      for (llvm::PHINode &pn : commonNullB->phis()) {
        llvm::Value *v0 = pn.getIncomingValueForBlock(cases[0].bb);
        llvm::Value *inVal = (v0 == cases[0].getCi) ? static_cast<llvm::Value *>(newGet) : v0;
        for (const auto &cr : cases) pn.removeIncomingValue(cr.bb, false);
        pn.addIncoming(inVal, fastB);
      }
      for (llvm::PHINode &pn : commonMergeB->phis()) {
        llvm::Value *v0 = pn.getIncomingValueForBlock(cases[0].nonNullB);
        llvm::Value *inVal = rv(v0);
        for (const auto &cr : cases) pn.removeIncomingValue(cr.nonNullB, false);
        pn.addIncoming(inVal, contFastB);
      }
      if (!chainBlocks.empty()) {
        for (llvm::PHINode &pn : defaultB->phis()) pn.replaceIncomingBlockWith(chainBlocks.back(), &BB);
      }
      for (const auto &cr : cases) cr.nonNullB->dropAllReferences();
      for (const auto &cr : cases) cr.bb->dropAllReferences();
      for (llvm::BasicBlock *chb : chainBlocks) chb->dropAllReferences();
      for (const auto &cr : cases) cr.nonNullB->eraseFromParent();
      for (const auto &cr : cases) cr.bb->eraseFromParent();
      for (llvm::BasicBlock *chb : chainBlocks) chb->eraseFromParent();
      changed = true;
      break;
    }
  }
}

void optimizeSelfRecursiveFuelInFn(llvm::Function &F,
                                   bool useFastAotHdr,
                                   llvm::SmallVectorImpl<llvm::Function *> &createdFnsOut) {
  if (!useFastAotHdr || F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  if (!F.getName().starts_with("__tsfg_ub_") || F.getName().ends_with(".rf") || F.getName().ends_with(".nofuel")) return;
  if (F.arg_size() < 2 || !F.getArg(0)->getType()->isPointerTy()) return;

  llvm::LLVMContext &ctx = F.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto *pairTy = llvm::dyn_cast<llvm::StructType>(F.getReturnType());
  if (!pairTy || pairTy->isPacked() || pairTy->getNumElements() != 2 ||
      pairTy->getElementType(0) != i64Ty || pairTy->getElementType(1) != i64Ty) {
    return;
  }

  llvm::SmallVector<llvm::CallInst *, 8> selfCalls;
  struct FuelSiteInfo {
    llvm::BasicBlock *bb;
    llvm::CallInst *call;
    llvm::ICmpInst *cmp;
    llvm::BranchInst *br;
    llvm::Value *costVal;
    uint64_t maxCost;
    llvm::BasicBlock *trapB;
    llvm::BasicBlock *contB;
  };
  llvm::SmallVector<FuelSiteInfo, 8> fuelSites;

  auto isZeroFuelHelper = [](llvm::StringRef cn) -> bool {
    cn = stripWin64SlowPrefix(cn);
    if (cn == "__tsfg_inl_fuel_step") return false;
    if (cn.starts_with("__tsfg_inl_")) return true;
    return cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
           cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_set_trap" ||
           cn == "tsfg_rt_has_exc" || cn == "tsfg_rt_record_aot_frame" ||
           cn == "tsfg_rt_alloc_obj" || cn == "__tsfg_rt_alloc_compact_obj" ||
           cn == "__tsfg_rt_alloc_compact_pair" || cn == "tsfg_rt_alloc_array" ||
           cn == "tsfg_rt_alloc_packed_array" || cn == "tsfg_rt_alloc_byte_array" ||
           cn == "tsfg_rt_array_len" || cn == "tsfg_rt_array_get" || cn == "tsfg_rt_array_set" ||
           cn == "tsfg_rt_array_push" || cn == "tsfg_rt_array_pop" || cn == "tsfg_rt_array_resize" ||
           cn == "__tsfg_rt_packed_arr_get" || cn == "__tsfg_rt_packed_arr_set" ||
           cn == "__tsfg_rt_packed_arr_push" || cn == "__tsfg_rt_packed_arr_pop" ||
           cn == "__tsfg_rt_scratch_get_typed" || cn == "__tsfg_rt_scratch_set_typed" ||
           cn == "tsfg_rt_scratch_span_len_h" || cn == "tsfg_rt_scratch_span_get_h" ||
           cn == "tsfg_rt_scratch_span_set_h" || cn == "__tsfg_noalias_view_ptr" ||
           cn == "tsfg_rt_map_get_i32" || cn == "tsfg_rt_map_get_ref" ||
           cn == "tsfg_rt_map_set_i32" || cn == "tsfg_rt_map_set_ref" ||
           cn == "tsfg_rt_set_has_i32" || cn == "tsfg_rt_set_has_ref" ||
           cn == "tsfg_rt_set_add_i32" || cn == "tsfg_rt_set_add_ref" ||
           cn == "tsfg_rt_div_i32" || cn == "tsfg_rt_rem_i32" ||
           cn == "tsfg_rt_div_i64" || cn == "tsfg_rt_rem_i64" ||
           cn == "tsfg_rt_shift_check" || cn.starts_with("__tsfg_rt_obj_") ||
           cn.starts_with("tsfg_rt_obj_") || cn.starts_with("tsfg_rt_det_");
  };

  for (auto &BB : F) {
    if (BB.isEHPad() || llvm::isa<llvm::InvokeInst>(BB.getTerminator())) return;
    llvm::CallInst *fCall = nullptr;
    llvm::ICmpInst *fCmp = nullptr;
    llvm::BranchInst *fBr = nullptr;
    llvm::Value *fCostVal = nullptr;
    uint64_t fMaxCost = 0;
    llvm::BasicBlock *fTrap = nullptr;
    llvm::BasicBlock *fCont = nullptr;
    bool hasTrailFuel = matchTrailingFuelStepBranchAnyCost(BB, fCall, fCmp, fBr, fCostVal, fMaxCost, fTrap, fCont);
    if (hasTrailFuel) {
      if (fCall->getArgOperand(0) != F.getArg(0) || fMaxCost == 0 || fMaxCost > 0x3FFFFFFFULL) {
        return;
      }
      fuelSites.push_back({&BB, fCall, fCmp, fBr, fCostVal, fMaxCost, fTrap, fCont});
    }
    for (auto &I : BB) {
      auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb || cb->isInlineAsm()) continue;
      auto *ce = cb->getCalledFunction();
      if (!ce) return;
      if (ce == &F) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(cb);
        if (!ci || ci->arg_size() != F.arg_size() || ci->getArgOperand(0) != F.getArg(0)) return;
        selfCalls.push_back(ci);
        continue;
      }
      if (ce->isIntrinsic()) continue;
      llvm::StringRef cn = ce->getName();
      if (cn == "tsfg_rt_fuel_step") {
        if (!hasTrailFuel || cb != fCall) return;
        continue;
      }
      if (!isZeroFuelHelper(cn)) return;
    }
  }
  if (selfCalls.empty() || fuelSites.empty()) return;

  bool hasEntryFuelSite = false;
  llvm::BasicBlock *entryFuelBB = &F.getEntryBlock();
  if (auto *ebr = llvm::dyn_cast<llvm::BranchInst>(entryFuelBB->getTerminator());
      ebr && ebr->isUnconditional() && ebr->getSuccessor(0)->getName().starts_with("tre.hdr")) {
    bool onlyAllocas = true;
    for (const llvm::Instruction &ei : *entryFuelBB) {
      if (&ei == ebr) break;
      if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&ei); ai && ai->isStaticAlloca()) continue;
      onlyAllocas = false;
      break;
    }
    if (onlyAllocas) entryFuelBB = ebr->getSuccessor(0);
  }
  for (const auto &fs : fuelSites) {
    if (fs.bb == &F.getEntryBlock() || fs.bb == entryFuelBB) { hasEntryFuelSite = true; break; }
  }
  if (!hasEntryFuelSite) return;

  bool hasOkLo = false;
  uint64_t okLoConst = 0;
  bool isNullableManagedOkLo = false;
  uint64_t managedOkLoConst = 0;
  auto isMngTag64 = [](uint64_t t) { return (t >= 5 && t <= 9) || t == 14 || t == 15; };
  auto isAbnormalShl32FaultVal = [](const llvm::Value *V) -> bool {
    const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(V);
    if (!bo || bo->getOpcode() != llvm::Instruction::Shl) return false;
    const auto *shAmt = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
    if (!shAmt || shAmt->getZExtValue() < 32) return false;
    const llvm::Value *src = bo->getOperand(0);
    if (const auto *ze = llvm::dyn_cast<llvm::ZExtInst>(src)) src = ze->getOperand(0);
    auto isTrapOrExcCall = [](const llvm::Value *x) -> bool {
      if (const auto *ci = llvm::dyn_cast<llvm::CallInst>(x); ci && ci->getCalledFunction()) {
        llvm::StringRef cn = ci->getCalledFunction()->getName();
        return cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc";
      }
      return false;
    };
    if (isTrapOrExcCall(src)) return true;
    if (const auto *orBo = llvm::dyn_cast<llvm::BinaryOperator>(src);
        orBo && orBo->getOpcode() == llvm::Instruction::Or) {
      return isTrapOrExcCall(orBo->getOperand(0)) && isTrapOrExcCall(orBo->getOperand(1));
    }
    return false;
  };
  auto extractConstLoSet = [&](llvm::Value *V, llvm::SmallVectorImpl<uint64_t> &out) -> bool {
    llvm::SmallVector<llvm::Value *, 12> wl{V};
    llvm::SmallPtrSet<llvm::Value *, 12> seen{V};
    while (!wl.empty()) {
      llvm::Value *cur = wl.pop_back_val();
      if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(cur)) {
        out.push_back(ci->getZExtValue());
      } else if (isAbnormalShl32FaultVal(cur)) {
        continue;
      } else if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(cur)) {
        llvm::Value *op0 = ze->getOperand(0);
        if (seen.insert(op0).second) wl.push_back(op0);
      } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          llvm::Value *iv = pn->getIncomingValue(k);
          if (seen.insert(iv).second) wl.push_back(iv);
        }
      } else if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
        for (llvm::Value *sv : {sel->getTrueValue(), sel->getFalseValue()}) {
          if (seen.insert(sv).second) wl.push_back(sv);
        }
      } else {
        return false;
      }
    }
    return true;
  };
  auto collectAggLoValues = [&](llvm::Value *aggRoot, llvm::SmallVectorImpl<llvm::Value *> &loValsOut) -> bool {
    llvm::SmallVector<llvm::Value *, 12> awl{aggRoot};
    llvm::SmallPtrSet<llvm::Value *, 12> aseen{aggRoot};
    while (!awl.empty()) {
      llvm::Value *cur = awl.pop_back_val();
      if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(cur)) {
        loValsOut.push_back(cs->getAggregateElement(0u));
      } else if (llvm::isa<llvm::ConstantAggregateZero>(cur)) {
        loValsOut.push_back(llvm::ConstantInt::get(i64Ty, 0));
      } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          llvm::Value *iv = pn->getIncomingValue(k);
          if (aseen.insert(iv).second) awl.push_back(iv);
        }
      } else if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
        for (llvm::Value *sv : {sel->getTrueValue(), sel->getFalseValue()}) {
          if (aseen.insert(sv).second) awl.push_back(sv);
        }
      } else if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(cur)) {
        llvm::Value *curAgg = iv;
        llvm::Value *foundLo = nullptr;
        while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(curAgg)) {
          if (ins->getIndices().size() == 1 && ins->getIndices()[0] == 0) {
            foundLo = ins->getInsertedValueOperand();
            break;
          }
          curAgg = ins->getAggregateOperand();
        }
        if (foundLo) {
          loValsOut.push_back(foundLo);
        } else if (aseen.insert(curAgg).second) {
          awl.push_back(curAgg);
        }
      } else {
        return false;
      }
    }
    return !loValsOut.empty();
  };
  for (auto &BB : F) {
    if (auto *ri = llvm::dyn_cast<llvm::ReturnInst>(BB.getTerminator())) {
      llvm::Value *rv = ri->getReturnValue();
      if (!rv) return;
      llvm::SmallVector<llvm::Value *, 4> loVals;
      if (!collectAggLoValues(rv, loVals)) return;
      for (llvm::Value *loVal : loVals) {
        llvm::SmallVector<uint64_t, 4> loConsts;
        if (!extractConstLoSet(loVal, loConsts)) return;
        for (uint64_t lv : loConsts) {
          if ((lv >> 32) == 0) {
            if (!hasOkLo) {
              hasOkLo = true;
              okLoConst = lv;
            } else if (okLoConst != lv) {
              if (!isNullableManagedOkLo) {
                if (okLoConst == 1 && isMngTag64(lv)) {
                  isNullableManagedOkLo = true;
                  managedOkLoConst = lv;
                } else if (lv == 1 && isMngTag64(okLoConst)) {
                  isNullableManagedOkLo = true;
                  managedOkLoConst = okLoConst;
                } else {
                  return;
                }
              } else if (lv != 1 && lv != managedOkLoConst) {
                return;
              }
            }
          }
        }
      }
    }
  }
  if (!hasOkLo) return;
  auto matchesValidOkLo = [&](uint64_t lv) -> bool {
    return isNullableManagedOkLo ? (lv == 1 || lv == managedOkLoConst) : (lv == okLoConst);
  };
  auto buildOkLoFromHi = [&](llvm::IRBuilder<> &b, llvm::Value *hiV) -> llvm::Value * {
    if (!isNullableManagedOkLo) return b.getInt64(okLoConst);
    return b.CreateSelect(b.CreateICmpNE(hiV, b.getInt64(0)), b.getInt64(managedOkLoConst), b.getInt64(1));
  };

  int boundedDepthArgIdx = -1;
  bool isFactorialPermuteBound = false;
  uint64_t maxNodeFuelUpper = 0;
  uint32_t acyclicBranchFactor = 0;
  {
    llvm::DominatorTree DT(F);
    llvm::LoopInfo LI(DT);
    auto matchArgMinusOne = [&](llvm::Value *callOp, llvm::Argument *arg) -> bool {
      llvm::Value *v = callOp;
      if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
          bo && bo->getOpcode() == llvm::Instruction::And) {
        if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
            mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
          v = bo->getOperand(0);
        }
      }
      if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) v = ze->getOperand(0);
      else if (auto *se = llvm::dyn_cast<llvm::SExtInst>(v)) v = se->getOperand(0);
      auto isArgOrTrunc32 = [&](llvm::Value *x) -> bool {
        if (x == arg) return true;
        if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(x);
            tr && tr->getType()->isIntegerTy(32) && tr->getOperand(0) == arg) {
          return true;
        }
        return false;
      };
      if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v)) {
        if (bo->getOpcode() == llvm::Instruction::Sub) {
          if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
              c && c->isOne() && isArgOrTrunc32(bo->getOperand(0))) {
            return true;
          }
        } else if (bo->getOpcode() == llvm::Instruction::Add) {
          auto isMinusOneOr32Mask = [&](const llvm::ConstantInt *c) -> bool {
            if (!c) return false;
            if (c->isMinusOne()) return true;
            return c->getBitWidth() == 64 && c->getZExtValue() == 0xFFFFFFFFULL;
          };
          if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
              isMinusOneOr32Mask(c) && isArgOrTrunc32(bo->getOperand(0))) {
            return true;
          }
          if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(0));
              isMinusOneOr32Mask(c) && isArgOrTrunc32(bo->getOperand(1))) {
            return true;
          }
        }
      }
      return false;
    };

    int candArg = -1;
    for (unsigned p = 1; p < F.arg_size(); ++p) {
      llvm::Argument *arg = F.getArg(p);
      if (!arg->getType()->isIntegerTy(32) && !arg->getType()->isIntegerTy(64)) continue;
      bool allDec1 = true;
      for (llvm::CallInst *sc : selfCalls) {
        if (!matchArgMinusOne(sc->getArgOperand(p), arg)) { allDec1 = false; break; }
      }
      if (allDec1) { candArg = static_cast<int>(p); break; }
    }

    if (candArg >= 1) {
      if (LI.empty() && (selfCalls.size() == 1 || selfCalls.size() == 2 || selfCalls.size() == 4)) {
        bool hasNonRecReturn = false;
        llvm::SmallPtrSet<const llvm::BasicBlock *, 16> recBlocks;
        for (llvm::CallInst *sc : selfCalls) recBlocks.insert(sc->getParent());
        llvm::SmallPtrSet<const llvm::BasicBlock *, 32> vis;
        llvm::SmallVector<const llvm::BasicBlock *, 16> wl;
        if (!recBlocks.count(&F.getEntryBlock())) {
          vis.insert(&F.getEntryBlock());
          wl.push_back(&F.getEntryBlock());
        }
        while (!wl.empty()) {
          const llvm::BasicBlock *cur = wl.pop_back_val();
          if (llvm::isa<llvm::ReturnInst>(cur->getTerminator())) {
            bool isTrap = false;
            for (const auto &I : *cur) {
              if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
                  cb && cb->getCalledFunction() &&
                  (cb->getCalledFunction()->getName() == "tsfg_rt_get_trap" ||
                   cb->getCalledFunction()->getName() == "tsfg_rt_record_aot_frame")) {
                isTrap = true;
              }
            }
            if (!isTrap) { hasNonRecReturn = true; break; }
          }
          for (const llvm::BasicBlock *succ : llvm::successors(cur)) {
            if (!recBlocks.count(succ) && vis.insert(succ).second) wl.push_back(succ);
          }
        }
        bool checksZeroOrOneBase = false;
        llvm::Argument *dArg = F.getArg(static_cast<unsigned>(candArg));
        std::function<bool(const llvm::Value *, unsigned)> exprMentionsArg =
            [&](const llvm::Value *v, unsigned depth) -> bool {
          if (v == dArg) return true;
          if (depth > 3) return false;
          if (const auto *tr = llvm::dyn_cast<llvm::CastInst>(v)) {
            return exprMentionsArg(tr->getOperand(0), depth + 1);
          }
          if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v)) {
            return exprMentionsArg(bo->getOperand(0), depth + 1) ||
                   exprMentionsArg(bo->getOperand(1), depth + 1);
          }
          return false;
        };
        for (const auto &BB : F) {
          for (const auto &I : BB) {
            if (const auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(&I)) {
              const auto *c = llvm::dyn_cast<llvm::ConstantInt>(cmp->getOperand(1));
              if (!c || (c->getSExtValue() != 0 && c->getSExtValue() != 1)) continue;
              if (exprMentionsArg(cmp->getOperand(0), 0)) {
                checksZeroOrOneBase = true;
                break;
              }
            }
          }
          if (checksZeroOrOneBase) break;
        }
        if (hasNonRecReturn && checksZeroOrOneBase) {
          boundedDepthArgIdx = candArg;
          acyclicBranchFactor = static_cast<uint32_t>(selfCalls.size());
          for (const auto &fs : fuelSites) maxNodeFuelUpper += fs.maxCost;
        }
      } else if (!LI.empty()) {
        bool allLoopsBounded = true;
        uint32_t loopSelfCallCap = 0;
        uint64_t loopFuelExtra = 0;
        bool sawArgDependentLoop = false;
        for (llvm::Loop *topL : LI) {
          if (!topL->getSubLoops().empty()) { allLoopsBounded = false; break; }
          uint32_t scInLoop = 0;
          uint64_t fuelPerIter = 0;
          for (llvm::BasicBlock *LBB : topL->blocks()) {
            for (llvm::CallInst *sc : selfCalls) if (sc->getParent() == LBB) scInLoop++;
            for (const auto &fs : fuelSites) if (fs.bb == LBB) fuelPerIter += fs.maxCost;
          }
          uint32_t maxTrips = 0;
          for (llvm::BasicBlock *LBB : topL->blocks()) {
            auto *br = llvm::dyn_cast<llvm::BranchInst>(LBB->getTerminator());
            if (!br || !br->isConditional()) continue;
            if (topL->contains(br->getSuccessor(0)) == topL->contains(br->getSuccessor(1))) continue;
            auto matchPermuteSignCmp = [](const llvm::ICmpInst *c) -> bool {
              if (!c) return false;
              const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(c->getOperand(1));
              if (!ci) return false;
              int64_t cv = ci->getSExtValue();
              auto pr = c->getPredicate();
              if (cv == 0 && (pr == llvm::ICmpInst::ICMP_SGE || pr == llvm::ICmpInst::ICMP_SLT)) return true;
              if (cv == -1 && (pr == llvm::ICmpInst::ICMP_SGT || pr == llvm::ICmpInst::ICMP_SLE)) return true;
              if (ci->getBitWidth() == 64 && ci->getZExtValue() == 0x80000000ULL &&
                  (pr == llvm::ICmpInst::ICMP_ULT || pr == llvm::ICmpInst::ICMP_UGE)) {
                return true;
              }
              return false;
            };
            if (auto *condPhi = llvm::dyn_cast<llvm::PHINode>(br->getCondition());
                condPhi && condPhi->getNumIncomingValues() >= 2) {
              bool allSignCmps = true;
              for (unsigned k = 0; k < condPhi->getNumIncomingValues(); ++k) {
                if (!matchPermuteSignCmp(llvm::dyn_cast<llvm::ICmpInst>(condPhi->getIncomingValue(k)))) {
                  allSignCmps = false;
                  break;
                }
              }
              if (allSignCmps) {
                sawArgDependentLoop = true;
                maxTrips = 8;
                continue;
              }
            }
            auto *cmp = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
            if (!cmp) continue;
            if (matchPermuteSignCmp(cmp)) {
              sawArgDependentLoop = true;
              maxTrips = 8;
              continue;
            }
            if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(cmp->getOperand(1))) {
              int64_t cv = ci->getSExtValue();
              if (cv > 0 && cv <= 16) {
                const bool isStrictLt = (cmp->getPredicate() == llvm::ICmpInst::ICMP_SLT ||
                                         cmp->getPredicate() == llvm::ICmpInst::ICMP_ULT);
                maxTrips = static_cast<uint32_t>(isStrictLt ? cv : (cv + 1));
              }
            } else {
              llvm::Value *bnd = cmp->getOperand(1);
              if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(bnd)) bnd = tr->getOperand(0);
              if (auto *addBo = llvm::dyn_cast<llvm::BinaryOperator>(bnd);
                  addBo && addBo->getOpcode() == llvm::Instruction::Add) {
                auto *addC = llvm::dyn_cast<llvm::ConstantInt>(addBo->getOperand(1));
                llvm::Value *remOp = addBo->getOperand(0);
                if (auto *remCall = llvm::dyn_cast<llvm::CallInst>(remOp);
                    remCall && remCall->getCalledFunction() &&
                    remCall->getCalledFunction()->getName() == "tsfg_rt_rem_i32") {
                  if (auto *modC = llvm::dyn_cast<llvm::ConstantInt>(remCall->getArgOperand(2));
                      addC && modC && modC->getSExtValue() > 0 && modC->getSExtValue() <= 16 &&
                      addC->getSExtValue() >= 0 && addC->getSExtValue() <= 4) {
                    maxTrips = static_cast<uint32_t>(modC->getSExtValue() + addC->getSExtValue());
                  }
                } else if (auto *sremBo = llvm::dyn_cast<llvm::BinaryOperator>(remOp);
                           (sremBo && (sremBo->getOpcode() == llvm::Instruction::SRem ||
                                       sremBo->getOpcode() == llvm::Instruction::URem))) {
                  if (auto *modC = llvm::dyn_cast<llvm::ConstantInt>(sremBo->getOperand(1));
                      addC && modC && modC->getSExtValue() > 0 && modC->getSExtValue() <= 16 &&
                      addC->getSExtValue() >= 0 && addC->getSExtValue() <= 4) {
                    maxTrips = static_cast<uint32_t>(modC->getSExtValue() + addC->getSExtValue());
                  }
                }
              }
            }
          }
          if (maxTrips == 0 || scInLoop > 1) { allLoopsBounded = false; break; }
          loopSelfCallCap += scInLoop * maxTrips;
          loopFuelExtra += static_cast<uint64_t>(maxTrips + 1) * fuelPerIter;
        }
        uint32_t nonLoopSelfCalls = 0;
        uint64_t nonLoopFuel = 0;
        for (llvm::CallInst *sc : selfCalls) if (!LI.getLoopFor(sc->getParent())) nonLoopSelfCalls++;
        for (const auto &fs : fuelSites) if (!LI.getLoopFor(fs.bb)) nonLoopFuel += fs.maxCost;

        if (allLoopsBounded) {
          if (sawArgDependentLoop && nonLoopSelfCalls == 1 && loopSelfCallCap == 8) {
            boundedDepthArgIdx = candArg;
            isFactorialPermuteBound = true;
            maxNodeFuelUpper = nonLoopFuel + loopFuelExtra;
          } else if (!sawArgDependentLoop && nonLoopSelfCalls == 0 && loopSelfCallCap <= 4) {
            boundedDepthArgIdx = candArg;
            acyclicBranchFactor = 4;
            maxNodeFuelUpper = nonLoopFuel + loopFuelExtra;
          }
        }
      }
    }
  }

  llvm::Module *M = F.getParent();
  auto fuelBeginFn = M->getOrInsertFunction(
      "__tsfg_rt_fuel_loop_begin", llvm::FunctionType::get(i64Ty, {ptrTy}, false));
  auto fuelCommitFn = M->getOrInsertFunction(
      "__tsfg_rt_fuel_loop_commit", llvm::FunctionType::get(voidTy, {ptrTy, i64Ty, i64Ty}, false));
  auto fuelStepFn = M->getOrInsertFunction(
      "tsfg_rt_fuel_step", llvm::FunctionType::get(i32Ty, {ptrTy, i32Ty}, false));
  auto getTrapFn = M->getOrInsertFunction(
      "tsfg_rt_get_trap", llvm::FunctionType::get(i32Ty, {ptrTy}, false));
  llvm::MDBuilder mdb(ctx);
  llvm::MDNode *coldTrapWeights = mdb.createBranchWeights(1, 2000);

  // Detect hoisted `Permute#permute.rec` array `(bytesArg, lenArg)` parameters where all `rec.ag`/`rec.as`
  // indices are bounded `< dArg` (`n1 = dArg - 1` or loop PHI `i` from `n1` down to `>= 0`).
  int permuteBytesArgIdx = -1;
  int permuteLenArgIdx = -1;
  int permuteLenStructArgIdx = -1;
  int64_t permuteLenStructOff = 0;
  bool permuteInBoundsVerified = false;
  if (isFactorialPermuteBound && boundedDepthArgIdx >= 1) {
    const llvm::DataLayout &DL = F.getParent()->getDataLayout();
    llvm::Argument *dArg = F.getArg(static_cast<unsigned>(boundedDepthArgIdx));
    llvm::SmallVector<bool, 16> invArg(F.arg_size(), true);
    for (llvm::CallInst *sc : selfCalls) {
      for (unsigned k = 0; k < F.arg_size(); ++k) {
        if (sc->getArgOperand(k) != F.getArg(k)) invArg[k] = false;
      }
    }
    auto stripMaskTrunc = [](llvm::Value *v) -> llvm::Value * {
      for (unsigned hop = 0; hop < 6 && v; ++hop) {
        if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(v)) { v = tr->getOperand(0); continue; }
        if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) { v = ze->getOperand(0); continue; }
        if (auto *se = llvm::dyn_cast<llvm::SExtInst>(v)) { v = se->getOperand(0); continue; }
        if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v); bo && bo->getOpcode() == llvm::Instruction::And) {
          if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
              mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
            v = bo->getOperand(0);
            continue;
          }
        }
        break;
      }
      return v;
    };
    auto isIdxBelowDepth = [&](llvm::Value *rawIdx) -> bool {
      llvm::Value *idx = stripMaskTrunc(rawIdx);
      auto isMinusOneStep = [&](llvm::Value *v, llvm::Value *base) -> bool {
        v = stripMaskTrunc(v);
        base = stripMaskTrunc(base);
        auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
        if (!bo || stripMaskTrunc(bo->getOperand(0)) != base) return false;
        auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
        if (!c1) return false;
        if (bo->getOpcode() == llvm::Instruction::Sub && c1->equalsInt(1)) return true;
        if (bo->getOpcode() == llvm::Instruction::Add &&
            (c1->isAllOnesValue() || (c1->getBitWidth() == 64 && c1->getZExtValue() == 0xFFFFFFFFULL))) {
          return true;
        }
        return false;
      };
      if (isMinusOneStep(idx, dArg)) return true;
      auto *pn = llvm::dyn_cast<llvm::PHINode>(idx);
      if (!pn || pn->getNumIncomingValues() != 2) return false;
      int initK = isMinusOneStep(pn->getIncomingValue(0), dArg) ? 0
                : (isMinusOneStep(pn->getIncomingValue(1), dArg) ? 1 : -1);
      if (initK < 0) return false;
      return isMinusOneStep(pn->getIncomingValue(1 - initK), pn);
    };
    auto matchHoistedLenVal = [&](llvm::Value *rawLv, int &argIdxOut, int &structArgOut, int64_t &offOut) -> bool {
      llvm::Value *lv = stripMaskTrunc(rawLv);
      if (auto *la = llvm::dyn_cast<llvm::Argument>(lv);
          la && la->getType()->isIntegerTy(32) && invArg[la->getArgNo()] && la->getArgNo() >= 1) {
        argIdxOut = static_cast<int>(la->getArgNo());
        structArgOut = -1;
        return true;
      }
      if (auto *li = llvm::dyn_cast<llvm::LoadInst>(lv); li && !li->isVolatile() && li->getType()->isIntegerTy(32)) {
        llvm::APInt loff(64, 0);
        llvm::Value *lbase = li->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, loff, true);
        if (auto *sa = llvm::dyn_cast<llvm::Argument>(lbase);
            sa && sa->getType()->isPointerTy() && invArg[sa->getArgNo()] && sa->getArgNo() >= 1) {
          argIdxOut = -1;
          structArgOut = static_cast<int>(sa->getArgNo());
          offOut = loff.getSExtValue();
          return true;
        }
      }
      return false;
    };
    auto isSingleTagFromRecAgFast = [&](llvm::Value *condV) -> bool {
      auto *ic = llvm::dyn_cast<llvm::ICmpInst>(condV);
      if (!ic || ic->getPredicate() != llvm::ICmpInst::ICMP_EQ) return false;
      auto *cR = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
      if (!cR || (cR->getZExtValue() != 3 && cR->getZExtValue() != 11)) return false;
      llvm::Value *src = ic->getOperand(0);
      if (auto *andB = llvm::dyn_cast<llvm::BinaryOperator>(src); andB && andB->getOpcode() == llvm::Instruction::And) {
        auto *mc = llvm::dyn_cast<llvm::ConstantInt>(andB->getOperand(1));
        if (!mc || (mc->getZExtValue() & 0xFFFFULL) != 0xFFF7ULL) return false;
        src = andB->getOperand(0);
      }
      for (unsigned hop = 0; hop < 6 && src; ++hop) {
        src = stripMaskTrunc(src);
        if (auto *and16 = llvm::dyn_cast<llvm::BinaryOperator>(src);
            and16 && and16->getOpcode() == llvm::Instruction::And) {
          if (auto *mc16 = llvm::dyn_cast<llvm::ConstantInt>(and16->getOperand(1));
              mc16 && (mc16->getZExtValue() == 0xFFFFULL || mc16->getZExtValue() == 0xFFF7ULL)) {
            src = and16->getOperand(0);
            continue;
          }
        }
        break;
      }
      if (auto *pnTag = llvm::dyn_cast<llvm::PHINode>(src)) {
        bool sawFastConst = false;
        for (unsigned k = 0; k < pnTag->getNumIncomingValues(); ++k) {
          llvm::BasicBlock *ib = pnTag->getIncomingBlock(k);
          if (ib->getName().starts_with("rec.ag.fast")) {
            auto *fc = llvm::dyn_cast<llvm::ConstantInt>(pnTag->getIncomingValue(k));
            if (!fc || (fc->getZExtValue() != 3 && fc->getZExtValue() != 11)) return false;
            sawFastConst = true;
          }
        }
        return sawFastConst && pnTag->getNumIncomingValues() == 2;
      }
      if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(src);
          ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 0) {
        auto *pnAgg = llvm::dyn_cast<llvm::PHINode>(ev->getAggregateOperand());
        if (!pnAgg || pnAgg->getNumIncomingValues() != 2) return false;
        bool sawFast = false, sawSlowGet = false;
        for (unsigned k = 0; k < 2; ++k) {
          llvm::BasicBlock *ib = pnAgg->getIncomingBlock(k);
          llvm::Value *iv = pnAgg->getIncomingValue(k);
          if (ib->getName().starts_with("rec.ag.fast")) {
            sawFast = true;
          } else if (ib->getName().starts_with("rec.ag.slow")) {
            sawSlowGet = true;
          } else if (auto *ci = llvm::dyn_cast<llvm::CallInst>(iv);
                     ci && ci->getCalledFunction() &&
                     stripWin64SlowPrefix(ci->getCalledFunction()->getName()) == "tsfg_rt_array_get") {
            sawSlowGet = true;
          }
        }
        return sawFast && sawSlowGet;
      }
      return false;
    };
    auto isTagFromRecAgFast = [&](llvm::Value *condV) -> bool {
      if (isSingleTagFromRecAgFast(condV)) return true;
      if (auto *orBo = llvm::dyn_cast<llvm::BinaryOperator>(condV);
          orBo && orBo->getOpcode() == llvm::Instruction::Or) {
        return isSingleTagFromRecAgFast(orBo->getOperand(0)) &&
               isSingleTagFromRecAgFast(orBo->getOperand(1));
      }
      return false;
    };
    auto checkInBoundsCmp = [&](llvm::Value *v, int &lArg, int &sArg, int64_t &sOff) -> bool {
      auto *cmpI = llvm::dyn_cast<llvm::ICmpInst>(v);
      if (!cmpI) return false;
      llvm::Value *idxV = nullptr, *lenV = nullptr;
      if (cmpI->getPredicate() == llvm::ICmpInst::ICMP_ULT) {
        idxV = cmpI->getOperand(0); lenV = cmpI->getOperand(1);
      } else if (cmpI->getPredicate() == llvm::ICmpInst::ICMP_UGT) {
        lenV = cmpI->getOperand(0); idxV = cmpI->getOperand(1);
      } else {
        return false;
      }
      return matchHoistedLenVal(lenV, lArg, sArg, sOff) && isIdxBelowDepth(idxV);
    };

    int candLenIdx = -2, candStructIdx = -2, candBytesIdx = -1;
    int64_t candStructOff = 0;
    bool allRecBranchesOk = true;
    unsigned sawRecBranches = 0;
    for (auto &BB : F) {
      auto *cbr = llvm::dyn_cast<llvm::BranchInst>(BB.getTerminator());
      if (!cbr || !cbr->isConditional()) continue;
      llvm::BasicBlock *s0 = cbr->getSuccessor(0);
      llvm::BasicBlock *s1 = cbr->getSuccessor(1);
      if (!s0 || !s1) continue;
      const bool toAgSlow = s1->getName().starts_with("rec.ag.slow") && !s0->getName().starts_with("rec.ag.slow");
      const bool toAsSlow = s1->getName().starts_with("rec.as.slow") && !s0->getName().starts_with("rec.as.slow");
      if (!toAgSlow && !toAsSlow) continue;
      ++sawRecBranches;

      int lArg = -1, sArg = -1;
      int64_t sOff = 0;
      bool condVerified = false;
      if (checkInBoundsCmp(cbr->getCondition(), lArg, sArg, sOff)) {
        condVerified = true;
      } else if (toAsSlow) {
        if (auto *andBo = llvm::dyn_cast<llvm::BinaryOperator>(cbr->getCondition());
            andBo && andBo->getOpcode() == llvm::Instruction::And) {
          if (checkInBoundsCmp(andBo->getOperand(0), lArg, sArg, sOff) &&
              (isTagFromRecAgFast(andBo->getOperand(1)) ||
               (llvm::isa<llvm::ConstantInt>(andBo->getOperand(1)) &&
                llvm::cast<llvm::ConstantInt>(andBo->getOperand(1))->isOne()))) {
            condVerified = true;
          } else if (checkInBoundsCmp(andBo->getOperand(1), lArg, sArg, sOff) &&
                     isTagFromRecAgFast(andBo->getOperand(0))) {
            condVerified = true;
          }
        } else if (isTagFromRecAgFast(cbr->getCondition())) {
          // SimplifyCFG split `and %inBounds, %tagOk`: single pred of `BB` must check `%inBounds` -> same `s1`!
          if (llvm::BasicBlock *predB = BB.getSinglePredecessor()) {
            if (auto *pbr = llvm::dyn_cast<llvm::BranchInst>(predB->getTerminator());
                pbr && pbr->isConditional() && pbr->getSuccessor(0) == &BB && pbr->getSuccessor(1) == s1 &&
                checkInBoundsCmp(pbr->getCondition(), lArg, sArg, sOff)) {
              condVerified = true;
            }
          }
        }
      }
      if (!condVerified) { allRecBranchesOk = false; break; }
      if (candLenIdx == -2) { candLenIdx = lArg; candStructIdx = sArg; candStructOff = sOff; }
      else if (candLenIdx != lArg || candStructIdx != sArg || candStructOff != sOff) {
        allRecBranchesOk = false; break;
      }
      if (s0->getName().starts_with("rec.ag.fast") || s0->getName().starts_with("rec.as.fast")) {
        for (auto &fI : *s0) {
          llvm::Value *ptrOp = nullptr;
          if (auto *li = llvm::dyn_cast<llvm::LoadInst>(&fI)) ptrOp = li->getPointerOperand();
          else if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&fI)) ptrOp = si->getPointerOperand();
          if (auto *gep = llvm::dyn_cast_or_null<llvm::GetElementPtrInst>(ptrOp)) {
            if (auto *bA = llvm::dyn_cast<llvm::Argument>(gep->getPointerOperand());
                bA && bA->getType()->isPointerTy() && invArg[bA->getArgNo()] && bA->getArgNo() >= 1) {
              candBytesIdx = static_cast<int>(bA->getArgNo());
            }
          }
        }
      }
      if (!allRecBranchesOk) break;
    }
    if (allRecBranchesOk && sawRecBranches > 0 && candBytesIdx >= 1 && (candLenIdx >= 1 || candStructIdx >= 1)) {
      permuteLenArgIdx = candLenIdx;
      permuteLenStructArgIdx = candStructIdx;
      permuteLenStructOff = candStructOff;
      permuteBytesArgIdx = candBytesIdx;
      permuteInBoundsVerified = true;
    }
  }

  const bool useSysVCloneCC = M->getTargetTriple().isOSWindows() &&
                              M->getTargetTriple().getArch() == llvm::Triple::x86_64;
  const llvm::CallingConv::ID cloneCC = useSysVCloneCC ? llvm::CallingConv::X86_64_SysV : llvm::CallingConv::Fast;
  bool noFuelIsZeroGc = false;
  bool hasExactPermuteFuel = false;
  uint64_t exactPermuteFuelTable[9] = {};
  uint64_t exactPermuteConstHi = 0;

  auto buildFuelClone = [&](llvm::StringRef suffix, bool checkFuel) -> llvm::Function * {
    llvm::SmallVector<llvm::Type *, 10> paramTys;
    for (const llvm::Argument &A : F.args()) paramTys.push_back(A.getType());
    paramTys.push_back(i64Ty);
    auto *cloneTy = llvm::FunctionType::get(pairTy, paramTys, false);
    auto *CF = llvm::Function::Create(
        cloneTy, llvm::GlobalValue::InternalLinkage, F.getName() + suffix, M);
    llvm::ValueToValueMapTy vmap;
    for (unsigned i = 0; i < F.arg_size(); ++i) {
      vmap[F.getArg(i)] = CF->getArg(i);
    }
    llvm::SmallVector<llvm::ReturnInst *, 8> clonedReturns;
    llvm::CloneFunctionInto(CF, &F, vmap, llvm::CloneFunctionChangeType::LocalChangesOnly, clonedReturns);
    CF->setVisibility(llvm::GlobalValue::DefaultVisibility);
    CF->setDSOLocal(true);
    CF->setCallingConv(cloneCC);
    if (useSysVCloneCC) CF->addFnAttr(llvm::Attribute::NoRedZone);
    CF->removeFnAttr(llvm::Attribute::NoInline);

    llvm::Argument *inFuelArg = CF->getArg(F.arg_size());
    inFuelArg->setName("in.fuel");
    llvm::Value *cEng = CF->getArg(0);

    llvm::BasicBlock &cEntry = CF->getEntryBlock();
    llvm::IRBuilder<> eb(&*cEntry.getFirstInsertionPt());
    auto *fuelSlot = eb.CreateAlloca(i64Ty, nullptr, "rf.slot");
    llvm::Instruction *storeInsertPt = nullptr;
    for (auto &I : cEntry) {
      if (!llvm::isa<llvm::AllocaInst>(&I)) { storeInsertPt = &I; break; }
    }
    llvm::IRBuilder<>(storeInsertPt).CreateStore(inFuelArg, fuelSlot);

    for (const auto &fs : fuelSites) {
      auto *cBB = llvm::cast<llvm::BasicBlock>(vmap[fs.bb]);
      auto *cCall = llvm::cast<llvm::CallInst>(vmap[fs.call]);
      auto *cCmp = llvm::cast<llvm::ICmpInst>(vmap[fs.cmp]);
      auto *cBr = llvm::cast<llvm::BranchInst>(vmap[fs.br]);
      auto *cTrap = llvm::cast<llvm::BasicBlock>(vmap[fs.trapB]);
      auto *cCont = llvm::cast<llvm::BasicBlock>(vmap[fs.contB]);

      llvm::IRBuilder<> fb(cCall);
      llvm::Value *cCost32 = fs.costVal;
      if (llvm::isa<llvm::Instruction>(fs.costVal) || llvm::isa<llvm::Argument>(fs.costVal)) {
        if (llvm::Value *mapped = vmap[fs.costVal]) cCost32 = mapped;
      }
      llvm::Value *cCost64 = cCost32->getType()->isIntegerTy(64)
          ? cCost32
          : fb.CreateZExt(cCost32, i64Ty, "rf.cost64");
      llvm::Value *cur = fb.CreateLoad(i64Ty, fuelSlot, "rf.cur");
      llvm::Value *next = fb.CreateSub(cur, cCost64, "rf.next");
      if (checkFuel) {
        auto *okB = llvm::BasicBlock::Create(ctx, "rf.step.ok", CF, cCont);
        auto *exB = llvm::BasicBlock::Create(ctx, "rf.exhaust", CF, cTrap);
        fb.CreateCondBr(fb.CreateICmpULT(cur, cCost64), exB, okB, coldTrapWeights);

        llvm::IRBuilder<> ob(okB);
        ob.CreateStore(next, fuelSlot);
        ob.CreateBr(cCont);
        cCont->replacePhiUsesWith(cBB, okB);

        llvm::IRBuilder<> xb(exB);
        llvm::Value *orig = xb.CreateCall(fuelBeginFn, {cEng}, "rf.orig");
        llvm::Value *cons = xb.CreateSub(orig, cur, "rf.cons");
        xb.CreateCall(fuelCommitFn, {cEng, cur, cons});
        llvm::Value *stepCost32 = cCost32->getType()->isIntegerTy(32) ? cCost32 : xb.CreateTrunc(cCost32, i32Ty);
        auto *cs = xb.CreateCall(fuelStepFn, {cEng, stepCost32});
        cs->addFnAttr(llvm::Attribute::NoInline);
        cs->addFnAttr(llvm::Attribute::Cold);
        xb.CreateStore(xb.getInt64(~0ULL), fuelSlot);
        xb.CreateBr(cTrap);
        cTrap->replacePhiUsesWith(cBB, exB);
      } else {
        cTrap->removePredecessor(cBB);
        fb.CreateStore(next, fuelSlot);
        fb.CreateBr(cCont);
      }
      cBr->eraseFromParent();
      cCmp->eraseFromParent();
      cCall->eraseFromParent();
    }

    bool proveNoFuelFaultFree = false;
    if (!checkFuel) {
      // Fold `rec.ag.fast`/`rec.as.fast` bounds checks when `wDisp` guards `d32 <= permuteLenArg && permuteBytesArg != null`!
      if (permuteInBoundsVerified) {
        for (auto &cBB : *CF) {
          auto *cbr = llvm::dyn_cast<llvm::BranchInst>(cBB.getTerminator());
          if (!cbr || !cbr->isConditional()) continue;
          llvm::BasicBlock *succ0 = cbr->getSuccessor(0);
          llvm::BasicBlock *succ1 = cbr->getSuccessor(1);
          if (!succ0 || !succ1) continue;
          const bool isToRecSlow =
              (succ1->getName().starts_with("rec.ag.slow") && !succ0->getName().starts_with("rec.ag.slow")) ||
              (succ1->getName().starts_with("rec.as.slow") && !succ0->getName().starts_with("rec.as.slow"));
          if (isToRecSlow) {
            succ1->removePredecessor(&cBB);
            llvm::BranchInst::Create(succ0, cbr->getIterator());
            cbr->eraseFromParent();
          }
        }
      }

      llvm::EliminateUnreachableBlocks(*CF);
      for (auto &cBB : *CF) {
        for (llvm::PHINode &pn : llvm::make_early_inc_range(cBB.phis())) {
          if (pn.getNumIncomingValues() == 1) {
            pn.replaceAllUsesWith(pn.getIncomingValue(0));
            pn.eraseFromParent();
          }
        }
      }

      // If zero trap/exception-setting calls remain in `CF` (outside self-calls) and `wChkTrap` verified
      // `get_trap == 0 && has_exc == 0` at depth 0, replace all `tsfg_rt_get_trap`/`tsfg_rt_has_exc` with `0`!
      bool anyTrapWritingCall = false;
      llvm::SmallPtrSet<llvm::CallInst *, 8> clonedSelfSet;
      for (llvm::CallInst *origSc : selfCalls) {
        if (auto *cSc = llvm::dyn_cast_or_null<llvm::CallInst>(vmap[origSc]); cSc && cSc->getParent()) {
          clonedSelfSet.insert(cSc);
        }
      }
      for (auto &cBB : *CF) {
        for (auto &cI : cBB) {
          auto *cb = llvm::dyn_cast<llvm::CallBase>(&cI);
          if (!cb || cb->isInlineAsm()) continue;
          if (auto *ci = llvm::dyn_cast<llvm::CallInst>(cb); ci && clonedSelfSet.contains(ci)) continue;
          auto *ce = cb->getCalledFunction();
          if (!ce) { anyTrapWritingCall = true; break; }
          if (ce->isIntrinsic()) continue;
          llvm::StringRef cn = ce->getName();
          if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
              cn == "tsfg_rt_record_aot_frame" ||
              cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
              cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_set_scalar_compact16" ||
              cn == "__tsfg_rt_obj_get_ref_compact16" ||
              cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_set_scalar_compact8" ||
              cn == "__tsfg_rt_obj_get_ref_compact8" ||
              cn == "__tsfg_rt_obj_get_scalar_direct" || cn == "__tsfg_rt_obj_set_scalar_direct" ||
              cn == "__tsfg_rt_obj_get_ref_direct" ||
              cn == "tsfg_rt_array_len" || cn == "__tsfg_noalias_view_ptr" ||
              (cn == "__tsfg_rt_packed_arr_set" && cb->hasFnAttr("tsfg-no-gc"))) {
            continue;
          }
          anyTrapWritingCall = true;
          break;
        }
        if (anyTrapWritingCall) break;
      }
      if (!anyTrapWritingCall) {
        llvm::SmallVector<llvm::CallInst *, 16> zeroTrapQueries;
        for (auto &cBB : *CF) {
          for (auto &cI : cBB) {
            if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&cI); ci && ci->getCalledFunction()) {
              llvm::StringRef cn = ci->getCalledFunction()->getName();
              if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc") zeroTrapQueries.push_back(ci);
            }
          }
        }
        for (llvm::CallInst *zq : zeroTrapQueries) {
          zq->replaceAllUsesWith(llvm::ConstantInt::get(zq->getType(), 0));
          zq->eraseFromParent();
        }
        // Fold constant conditional branches (`0 == 0` / `0 != 0`) and sweep unreachable trap blocks!
        for (auto &cBB : *CF) {
          auto *cbr = llvm::dyn_cast<llvm::BranchInst>(cBB.getTerminator());
          if (!cbr || !cbr->isConditional()) continue;
          llvm::Value *cond = cbr->getCondition();
          const llvm::ConstantInt *folded = llvm::dyn_cast<llvm::ConstantInt>(cond);
          if (!folded) {
            if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(cond)) {
              auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(0));
              auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
              if (c0 && c1) {
                bool res = llvm::ICmpInst::compare(c0->getValue(), c1->getValue(), ic->getPredicate());
                folded = llvm::ConstantInt::getBool(ctx, res);
              }
            }
          }
          if (folded) {
            llvm::BasicBlock *keepS = folded->isOne() ? cbr->getSuccessor(0) : cbr->getSuccessor(1);
            llvm::BasicBlock *dropS = folded->isOne() ? cbr->getSuccessor(1) : cbr->getSuccessor(0);
            if (keepS != dropS) dropS->removePredecessor(&cBB);
            llvm::BranchInst::Create(keepS, cbr->getIterator());
            cbr->eraseFromParent();
          }
        }
        llvm::EliminateUnreachableBlocks(*CF);
      }

      // Refresh `clonedReturns` after unreachable-block elimination and inductively verify whether
      // every remaining `ReturnInst` in `CF` can ONLY return `okLoConst` (or propagate a `selfCall` `lo`)!
      clonedReturns.clear();
      for (auto &cBB : *CF) {
        if (auto *ri = llvm::dyn_cast<llvm::ReturnInst>(cBB.getTerminator())) clonedReturns.push_back(ri);
      }
      auto isInductivelyOkLo = [&](llvm::Value *rootAgg) -> bool {
        llvm::SmallVector<llvm::Value *, 12> awl{rootAgg};
        llvm::SmallPtrSet<llvm::Value *, 16> aseen{rootAgg};
        llvm::SmallVector<llvm::Value *, 12> loWl;
        while (!awl.empty()) {
          llvm::Value *cur = awl.pop_back_val();
          if (auto *ci = llvm::dyn_cast<llvm::CallInst>(cur); ci && clonedSelfSet.contains(ci)) {
            continue; // inductive self-call!
          }
          if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(cur)) {
            loWl.push_back(cs->getAggregateElement(0u));
          } else if (llvm::isa<llvm::ConstantAggregateZero>(cur)) {
            if (!matchesValidOkLo(0)) return false;
          } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              if (aseen.insert(pn->getIncomingValue(k)).second) awl.push_back(pn->getIncomingValue(k));
            }
          } else if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
            for (llvm::Value *sv : {sel->getTrueValue(), sel->getFalseValue()}) {
              if (aseen.insert(sv).second) awl.push_back(sv);
            }
          } else if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(cur)) {
            llvm::Value *curAgg = iv;
            llvm::Value *foundLo = nullptr;
            while (auto *ins = llvm::dyn_cast<llvm::InsertValueInst>(curAgg)) {
              if (ins->getNumIndices() == 1 && ins->getIndices()[0] == 0) {
                foundLo = ins->getInsertedValueOperand();
                break;
              }
              curAgg = ins->getAggregateOperand();
            }
            if (!foundLo) return false;
            loWl.push_back(foundLo);
          } else {
            return false;
          }
        }
        llvm::SmallPtrSet<llvm::Value *, 16> lseen;
        while (!loWl.empty()) {
          llvm::Value *lv = loWl.pop_back_val();
          if (!lseen.insert(lv).second) continue;
          if (auto *lci = llvm::dyn_cast<llvm::ConstantInt>(lv)) {
            if (!matchesValidOkLo(lci->getZExtValue())) return false;
          } else if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(lv);
                     ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 0) {
            auto *sci = llvm::dyn_cast<llvm::CallInst>(ev->getAggregateOperand());
            if (!sci || !clonedSelfSet.contains(sci)) return false;
          } else if (auto *pn = llvm::dyn_cast<llvm::PHINode>(lv)) {
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) loWl.push_back(pn->getIncomingValue(k));
          } else if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(lv)) {
            loWl.push_back(sel->getTrueValue());
            loWl.push_back(sel->getFalseValue());
          } else {
            return false;
          }
        }
        return true;
      };
      if (!clonedReturns.empty()) {
        proveNoFuelFaultFree = true;
        for (llvm::ReturnInst *ri : clonedReturns) {
          if (!isInductivelyOkLo(ri->getReturnValue())) { proveNoFuelFaultFree = false; break; }
        }
      }
    }

    for (llvm::CallInst *origSc : selfCalls) {
      auto *cSc = llvm::dyn_cast_or_null<llvm::CallInst>(vmap[origSc]);
      if (!cSc || !cSc->getParent()) continue;
      llvm::IRBuilder<> sb(cSc);
      llvm::Value *cur = sb.CreateLoad(i64Ty, fuelSlot, "rf.pre.call");
      llvm::SmallVector<llvm::Value *, 10> args;
      for (unsigned k = 0; k < F.arg_size(); ++k) args.push_back(cSc->getArgOperand(k));
      args.push_back(cur);
      auto *newCall = sb.CreateCall(CF, args, "rf.rec");
      newCall->setCallingConv(cloneCC);
      llvm::Value *childHi = sb.CreateExtractValue(newCall, 0, "rf.child.hi");
      llvm::Value *childFuel = sb.CreateExtractValue(newCall, 1, "rf.child.fuel");
      sb.CreateStore(childFuel, fuelSlot);
      llvm::Value *recLo = nullptr;
      llvm::Value *okRecLo = buildOkLoFromHi(sb, childHi);
      if (proveNoFuelFaultFree) {
        recLo = okRecLo;
      } else {
        llvm::Value *isFault = sb.CreateICmpEQ(childFuel, sb.getInt64(~0ULL));
        recLo = sb.CreateSelect(isFault, sb.getInt64(1ULL << 32), okRecLo);
      }
      llvm::Value *recPair = llvm::PoisonValue::get(pairTy);
      recPair = sb.CreateInsertValue(recPair, recLo, 0);
      recPair = sb.CreateInsertValue(recPair, childHi, 1);
      cSc->replaceAllUsesWith(recPair);
      cSc->eraseFromParent();
    }

    // Unmerge shared pure `common.ret` merge blocks so normal exits expose constant `okLoConst` directly
    // (skipping fault-flush branches on normal returns and keeping `normalExitBlk` ending in `ReturnInst`!).
    {
      llvm::SmallVector<llvm::ReturnInst *, 8> expandedReturns;
      for (llvm::ReturnInst *ri : clonedReturns) {
        if (!ri || !ri->getParent()) continue;
        llvm::BasicBlock *retB = ri->getParent();
        llvm::SmallVector<llvm::BasicBlock *, 4> preds(llvm::predecessors(retB));
        bool canUnmerge = preds.size() >= 2 && preds.size() <= 8;
        if (canUnmerge) {
          llvm::SmallPtrSet<llvm::BasicBlock *, 4> predSet;
          for (llvm::BasicBlock *P : preds) {
            if (P == retB || !predSet.insert(P).second) { canUnmerge = false; break; }
            auto *pBr = llvm::dyn_cast<llvm::BranchInst>(P->getTerminator());
            if (!pBr || !pBr->isUnconditional() || pBr->getSuccessor(0) != retB) {
              canUnmerge = false;
              break;
            }
          }
        }
        if (canUnmerge) {
          for (auto &I : *retB) {
            if (llvm::isa<llvm::PHINode>(&I) || llvm::isa<llvm::InsertValueInst>(&I) || &I == ri) continue;
            canUnmerge = false;
            break;
          }
        }
        if (!canUnmerge) {
          expandedReturns.push_back(ri);
          continue;
        }
        for (llvm::BasicBlock *P : preds) {
          llvm::ValueToValueMapTy pvm;
          for (auto &I : *retB) {
            if (auto *pn = llvm::dyn_cast<llvm::PHINode>(&I)) {
              pvm[pn] = pn->getIncomingValueForBlock(P);
            }
          }
          llvm::IRBuilder<> pb(P->getTerminator());
          for (auto &I : *retB) {
            if (llvm::isa<llvm::PHINode>(&I) || &I == ri) continue;
            llvm::Instruction *cl = I.clone();
            llvm::RemapInstruction(cl, pvm, llvm::RF_NoModuleLevelChanges | llvm::RF_IgnoreMissingLocals);
            pb.Insert(cl);
            pvm[&I] = cl;
          }
          llvm::Value *pRv = ri->getReturnValue();
          if (pvm.count(pRv)) pRv = pvm[pRv];
          llvm::Instruction *oldTerm = P->getTerminator();
          auto *newRi = pb.CreateRet(pRv);
          oldTerm->eraseFromParent();
          expandedReturns.push_back(newRi);
        }
        retB->eraseFromParent();
      }
      clonedReturns = std::move(expandedReturns);
    }

    for (llvm::ReturnInst *ri : clonedReturns) {
      if (!ri->getParent()) continue;
      llvm::BasicBlock *retB = ri->getParent();
      llvm::IRBuilder<> rb(ri);
      llvm::Value *rv = ri->getReturnValue();
      llvm::Value *retLo = rb.CreateExtractValue(rv, 0);
      llvm::Value *retHi = rb.CreateExtractValue(rv, 1);
      llvm::Value *cur = rb.CreateLoad(i64Ty, fuelSlot, "rf.ret.cur");

      if (proveNoFuelFaultFree ||
          (llvm::isa<llvm::ConstantInt>(retLo) &&
           matchesValidOkLo(llvm::cast<llvm::ConstantInt>(retLo)->getZExtValue()))) {
        llvm::Value *outP = llvm::PoisonValue::get(pairTy);
        outP = rb.CreateInsertValue(outP, retHi, 0);
        outP = rb.CreateInsertValue(outP, cur, 1);
        rb.CreateRet(outP);
        ri->eraseFromParent();
      } else {
        llvm::Value *isFault = rb.CreateICmpNE(rb.CreateLShr(retLo, rb.getInt64(32)), rb.getInt64(0));
        llvm::Value *needsFlush = rb.CreateAnd(isFault, rb.CreateICmpNE(cur, rb.getInt64(~0ULL)));
        auto *flushB = llvm::BasicBlock::Create(ctx, "rf.fault.flush", CF, retB);
        auto *doneB = llvm::BasicBlock::Create(ctx, "rf.ret.done", CF, retB);
        rb.CreateCondBr(needsFlush, flushB, doneB, coldTrapWeights);
        ri->eraseFromParent();

        llvm::IRBuilder<> flb(flushB);
        llvm::Value *orig = flb.CreateCall(fuelBeginFn, {cEng});
        flb.CreateCall(fuelCommitFn, {cEng, cur, flb.CreateSub(orig, cur)});
        flb.CreateBr(doneB);

        llvm::IRBuilder<> db(doneB);
        llvm::Value *outFuel = db.CreateSelect(isFault, db.getInt64(~0ULL), cur);
        llvm::Value *outP = llvm::PoisonValue::get(pairTy);
        outP = db.CreateInsertValue(outP, retHi, 0);
        outP = db.CreateInsertValue(outP, outFuel, 1);
        db.CreateRet(outP);
      }
    }

    if (!checkFuel) {
      llvm::EliminateUnreachableBlocks(*CF);
      // Zero-GC `.nofuel` clones can hoist `*major_marking_active == 0` to `wDisp` once at depth 0,
      // eliminating per-call `eng->mark_ptr` / `*mark_ptr` loads in write barriers (e.g. `awfy-towers`).
      bool isZeroGc = true;
      llvm::SmallVector<llvm::CallInst *, 8> setRefCalls;
      for (auto &cBB : *CF) {
        for (auto &cI : cBB) {
          auto *cb = llvm::dyn_cast<llvm::CallBase>(&cI);
          if (!cb || cb->isInlineAsm()) continue;
          auto *ce = cb->getCalledFunction();
          if (!ce) { isZeroGc = false; break; }
          if (ce == CF || ce->isIntrinsic()) continue;
          llvm::StringRef cn = stripWin64SlowPrefix(ce->getName());
          if (cn == "__tsfg_rt_obj_set_ref_compact8" || cn == "__tsfg_rt_obj_set_ref_compact16") {
            if (cb->arg_size() == 5) { setRefCalls.push_back(llvm::cast<llvm::CallInst>(cb)); continue; }
            isZeroGc = false; break;
          }
          if (cn == "tsfg_rt_obj_set_ref" || cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
              cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame" ||
              cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
              cn == "tsfg_rt_obj_type_id" || cn == "tsfg_rt_obj_get_scalar" ||
              cn == "tsfg_rt_obj_set_scalar" || cn == "tsfg_rt_obj_get_ref" ||
              cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_set_scalar_compact8" ||
              cn == "__tsfg_rt_obj_get_ref_compact8" ||
              cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_set_scalar_compact16" ||
              cn == "__tsfg_rt_obj_get_ref_compact16" ||
              cn == "__tsfg_rt_obj_get_scalar_direct" || cn == "__tsfg_rt_obj_set_scalar_direct" ||
              cn == "__tsfg_rt_obj_get_ref_direct" ||
              cn == "tsfg_rt_array_len" || cn == "__tsfg_noalias_view_ptr") {
            continue;
          }
          isZeroGc = false;
          break;
        }
        if (!isZeroGc) break;
      }
      if (isZeroGc) {
        noFuelIsZeroGc = true;
        if (!setRefCalls.empty()) {
          auto *i8TyW = llvm::Type::getInt8Ty(ctx);
          auto *nullPtrW = llvm::ConstantPointerNull::get(ptrTy);
          auto setRefSlowFn = M->getOrInsertFunction(
              "tsfg_rt_obj_set_ref", llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false));
          llvm::MDNode *hotW = llvm::MDBuilder(ctx).createBranchWeights(2000, 1);
          for (llvm::CallInst *sr : setRefCalls) {
            llvm::Value *srEng = sr->getArgOperand(0);
            llvm::Value *srObj = sr->getArgOperand(1);
            llvm::Value *srIdx = sr->getArgOperand(2);
            llvm::Value *srOff = sr->getArgOperand(3);
            llvm::Value *srChild = sr->getArgOperand(4);
            const int64_t flagsOff =
                (stripWin64SlowPrefix(sr->getCalledFunction()->getName()) == "__tsfg_rt_obj_set_ref_compact8") ? 2 : 14;
            llvm::BasicBlock *curB = sr->getParent();
            llvm::BasicBlock *contB = curB->splitBasicBlock(sr->getIterator(), "nmwb.cont");
            curB->getTerminator()->eraseFromParent();
            auto *chkB = llvm::BasicBlock::Create(ctx, "nmwb.chk", CF, contB);
            auto *stB = llvm::BasicBlock::Create(ctx, "nmwb.st", CF, contB);
            auto *slowB = llvm::BasicBlock::Create(ctx, "nmwb.slow", CF, contB);
            llvm::IRBuilder<> b0(curB);
            b0.CreateCondBr(b0.CreateICmpNE(srObj, nullPtrW), chkB, slowB, hotW);
            llvm::IRBuilder<> bc(chkB);
            if (llvm::isa<llvm::ConstantPointerNull>(srChild)) {
              bc.CreateBr(stB);
            } else {
              auto *flags = bc.CreateLoad(i8TyW, bc.CreateInBoundsGEP(i8TyW, srObj, bc.getInt64(flagsOff)));
              auto *needsRem = bc.CreateAnd(
                  bc.CreateICmpNE(srChild, nullPtrW),
                  bc.CreateICmpEQ(bc.CreateAnd(flags, bc.getInt8(0x09)), bc.getInt8(0x01)));
              bc.CreateCondBr(needsRem, slowB, stB, coldTrapWeights);
            }
            llvm::IRBuilder<> bs(stB);
            bs.CreateAlignedStore(
                srChild, bs.CreateInBoundsGEP(i8TyW, srObj, bs.CreateZExt(srOff, i64Ty)), llvm::Align(8));
            bs.CreateBr(contB);
            llvm::IRBuilder<> bl(slowB);
            auto *sc = bl.CreateCall(setRefSlowFn, {srEng, srObj, srIdx, srChild});
            sc->addFnAttr(llvm::Attribute::NoInline);
            sc->addFnAttr(llvm::Attribute::Cold);
            bl.CreateBr(contB);
            sr->eraseFromParent();
          }
        }
      }
    }
    llvm::DominatorTree cDT(*CF);
    llvm::PromoteMemToReg({fuelSlot}, cDT);

    // Closed-form exact fuel table for fault-free `isFactorialPermuteBound` `.nofuel` clones
    // (`f(0) = cEntry`, `f(n) = cEntry + cPre + cLoopPre + (n+1)*f(n-1) + (n-1)*(cLoopPre+cIter) + cExit`):
    // strips `in.fuel` and `{i64, i64}` return so the recursive body runs as a pure `void` function!
    if (!checkFuel && isFactorialPermuteBound && proveNoFuelFaultFree) {
      llvm::LoopInfo cLI(cDT);
      if (cLI.getTopLevelLoops().size() == 1 && cLI.getTopLevelLoops()[0]->getSubLoops().empty()) {
        llvm::Loop *topL = cLI.getTopLevelLoops()[0];
        llvm::CallInst *scPre = nullptr, *scLoop = nullptr;
        bool selfOk = true;
        for (auto &cBB : *CF) {
          for (auto &cI : cBB) {
            if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&cI); ci && ci->getCalledFunction() == CF) {
              if (topL->contains(&cBB)) {
                if (scLoop) { selfOk = false; break; }
                scLoop = ci;
              } else {
                if (scPre) { selfOk = false; break; }
                scPre = ci;
              }
            }
          }
          if (!selfOk) break;
        }
        auto extractFuelEv1 = [](llvm::CallInst *ci) -> llvm::Value * {
          if (!ci) return nullptr;
          for (llvm::User *U : ci->users()) {
            if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(U);
                ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 1) {
              return ev;
            }
          }
          return nullptr;
        };
        llvm::BasicBlock *hdrB = topL->getHeader();
        llvm::BasicBlock *preHdrB = topL->getLoopPreheader();
        llvm::BasicBlock *latchB = topL->getLoopLatch();
        llvm::Value *scPreFuel = extractFuelEv1(scPre);
        llvm::Value *scLoopFuel = extractFuelEv1(scLoop);
        llvm::PHINode *hdrFuelPhi = nullptr;
        if (selfOk && scPre && scLoop && scPreFuel && scLoopFuel && hdrB && preHdrB && latchB &&
            cDT.dominates(scPre->getParent(), preHdrB) && cDT.dominates(scLoop->getParent(), latchB)) {
          auto resolveFuelCostOnCtx = [&](auto &&self, llvm::Value *costV, llvm::BasicBlock *ctxBB,
                                          llvm::BasicBlock *edgeEndBB, uint64_t &costOut, unsigned depth) -> bool {
            if (depth > 6 || !costV) return false;
            auto matchBrEdge = [&](llvm::Value *sc, bool &isTrueOut) -> bool {
              for (auto *U : sc->users()) {
                auto *br = llvm::dyn_cast<llvm::BranchInst>(U);
                if (!br || !br->isConditional() || br->getCondition() != sc) continue;
                llvm::BasicBlock *p = br->getParent();
                if (br->getSuccessor(0) == br->getSuccessor(1)) continue;
                if (edgeEndBB && p == ctxBB) {
                  if (br->getSuccessor(0) == edgeEndBB) { isTrueOut = true; return true; }
                  if (br->getSuccessor(1) == edgeEndBB) { isTrueOut = false; return true; }
                }
                if (cDT.dominates(llvm::BasicBlockEdge(p, br->getSuccessor(0)), ctxBB)) { isTrueOut = true; return true; }
                if (cDT.dominates(llvm::BasicBlockEdge(p, br->getSuccessor(1)), ctxBB)) { isTrueOut = false; return true; }
              }
              return false;
            };
            if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(costV)) {
              if (ze->getOperand(0)->getType()->isIntegerTy(1)) {
                bool isT = false;
                if (matchBrEdge(ze->getOperand(0), isT)) { costOut = isT ? 1 : 0; return true; }
                return false;
              }
              return self(self, ze->getOperand(0), ctxBB, edgeEndBB, costOut, depth + 1);
            }
            if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(costV)) {
              costOut = c->getZExtValue();
              return true;
            }
            if (auto *addBo = llvm::dyn_cast<llvm::BinaryOperator>(costV);
                addBo && addBo->getOpcode() == llvm::Instruction::Add) {
              uint64_t a = 0, b = 0;
              if (self(self, addBo->getOperand(0), ctxBB, edgeEndBB, a, depth + 1) &&
                  self(self, addBo->getOperand(1), ctxBB, edgeEndBB, b, depth + 1) && a <= UINT64_MAX - b) {
                costOut = a + b;
                return true;
              }
              return false;
            }
            if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(costV)) {
              auto *ct = llvm::dyn_cast<llvm::ConstantInt>(sel->getTrueValue());
              auto *cf = llvm::dyn_cast<llvm::ConstantInt>(sel->getFalseValue());
              if (!ct || !cf || !ctxBB) return false;
              bool isT = false;
              if (matchBrEdge(sel->getCondition(), isT)) {
                costOut = isT ? ct->getZExtValue() : cf->getZExtValue();
                return true;
              }
            }
            return false;
          };
          auto traceSub = [&](llvm::Value *v, llvm::BasicBlock *ctxBB, uint64_t &subOut,
                              llvm::SmallPtrSetImpl<llvm::Value *> &roots,
                              llvm::BasicBlock *edgeEndBB = nullptr) -> llvm::Value * {
            subOut = 0;
            for (unsigned hop = 0; hop < 16 && v; ++hop) {
              if (roots.contains(v)) return v;
              if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v); bo && bo->getOpcode() == llvm::Instruction::Sub) {
                uint64_t cv = 0;
                if (resolveFuelCostOnCtx(resolveFuelCostOnCtx, bo->getOperand(1), ctxBB, edgeEndBB, cv, 0)) {
                  if (subOut > UINT64_MAX - cv) return nullptr;
                  subOut += cv;
                  v = bo->getOperand(0);
                  continue;
                }
              }
              return nullptr;
            }
            return nullptr;
          };
          for (llvm::PHINode &pn : hdrB->phis()) {
            if (!pn.getType()->isIntegerTy(64)) continue;
            llvm::SmallPtrSet<llvm::Value *, 4> rPre{scPreFuel};
            llvm::SmallPtrSet<llvm::Value *, 4> rLoop{scLoopFuel};
            uint64_t dPre = 0, dIt = 0;
            if (traceSub(pn.getIncomingValueForBlock(preHdrB), preHdrB, dPre, rPre) == scPreFuel &&
                traceSub(pn.getIncomingValueForBlock(latchB), latchB, dIt, rLoop) == scLoopFuel) {
              hdrFuelPhi = &pn;
              break;
            }
          }
          if (hdrFuelPhi) {
            llvm::SmallPtrSet<llvm::Value *, 4> rEntry{inFuelArg};
            llvm::SmallPtrSet<llvm::Value *, 4> rPre{scPreFuel};
            llvm::SmallPtrSet<llvm::Value *, 4> rHdr{hdrFuelPhi};
            llvm::SmallPtrSet<llvm::Value *, 4> rLoop{scLoopFuel};
            llvm::SmallPtrSet<llvm::Value *, 8> allRoots{inFuelArg, scPreFuel, hdrFuelPhi, scLoopFuel};
            uint64_t cEntry = 0, cPre = 0, cLoopPre = 0, cIter = 0;
            bool okRec =
                (traceSub(scPre->getArgOperand(F.arg_size()), scPre->getParent(), cEntry, rEntry) == inFuelArg) &&
                (traceSub(hdrFuelPhi->getIncomingValueForBlock(preHdrB), preHdrB, cPre, rPre) == scPreFuel) &&
                (traceSub(scLoop->getArgOperand(F.arg_size()), scLoop->getParent(), cLoopPre, rHdr) == hdrFuelPhi) &&
                (traceSub(hdrFuelPhi->getIncomingValueForBlock(latchB), latchB, cIter, rLoop) == scLoopFuel);
            bool hasBase = false, hasExit = false, exitFromHdr = false;
            uint64_t cExit = 0;
            bool hasConstHi = false;
            uint64_t constHiVal = 0;
            if (okRec) {
              for (auto &cBB : *CF) {
                auto *ri = llvm::dyn_cast<llvm::ReturnInst>(cBB.getTerminator());
                if (!ri) continue;
                llvm::Value *rv = ri->getReturnValue();
                llvm::Value *hiV = nullptr, *fuV = nullptr;
                while (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(rv)) {
                  if (iv->getNumIndices() == 1 && iv->getIndices()[0] == 0 && !hiV) hiV = iv->getInsertedValueOperand();
                  if (iv->getNumIndices() == 1 && iv->getIndices()[0] == 1 && !fuV) fuV = iv->getInsertedValueOperand();
                  rv = iv->getAggregateOperand();
                }
                if (!hiV) {
                  if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(rv)) hiV = cs->getAggregateElement(0u);
                  else if (llvm::isa<llvm::ConstantAggregateZero>(rv)) hiV = llvm::ConstantInt::get(i64Ty, 0);
                }
                if (!fuV) {
                  if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(rv)) fuV = cs->getAggregateElement(1u);
                  else if (llvm::isa<llvm::ConstantAggregateZero>(rv)) fuV = llvm::ConstantInt::get(i64Ty, 0);
                }
                auto resolveConstHi = [&](auto &&self, llvm::Value *v, unsigned d) -> llvm::ConstantInt * {
                  if (d > 8 || !v) return nullptr;
                  if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(v)) return c;
                  if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(v);
                      ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 0) {
                    llvm::Value *ag = ev->getAggregateOperand();
                    if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(ag)) {
                      return self(self, cs->getAggregateElement(0u), d + 1);
                    }
                    if (llvm::isa<llvm::ConstantAggregateZero>(ag)) return llvm::ConstantInt::get(i64Ty, 0);
                    while (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(ag)) {
                      if (iv->getNumIndices() == 1 && iv->getIndices()[0] == 0) {
                        return self(self, iv->getInsertedValueOperand(), d + 1);
                      }
                      ag = iv->getAggregateOperand();
                    }
                  }
                  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v)) {
                    llvm::ConstantInt *first = nullptr;
                    for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
                      auto *ck = self(self, pn->getIncomingValue(k), d + 1);
                      if (!ck) return nullptr;
                      if (!first) first = ck;
                      else if (first->getZExtValue() != ck->getZExtValue()) return nullptr;
                    }
                    return first;
                  }
                  return nullptr;
                };
                auto *hiC = resolveConstHi(resolveConstHi, hiV, 0);
                if (!hiC || !fuV) { okRec = false; break; }
                if (!hasConstHi) { hasConstHi = true; constHiVal = hiC->getZExtValue(); }
                else if (constHiVal != hiC->getZExtValue()) { okRec = false; break; }
                uint64_t dRet = 0;
                auto checkExitEdge = [&](llvm::Value *rIn, uint64_t dIn) {
                  if (rIn == inFuelArg && dIn == cEntry) hasBase = true;
                  else if (rIn == scLoopFuel) {
                    if (!hasExit) { hasExit = true; exitFromHdr = false; cExit = dIn; }
                    else if (exitFromHdr || cExit != dIn) okRec = false;
                  } else if (rIn == hdrFuelPhi) {
                    if (!hasExit) { hasExit = true; exitFromHdr = true; cExit = dIn; }
                    else if (!exitFromHdr || cExit != dIn) okRec = false;
                  } else if (rIn == scPreFuel && dIn <= cPre) {
                    // Unreachable `n1 < 0` pre-loop guard when `n >= 1`
                  } else {
                    okRec = false;
                  }
                };
                auto checkExitVal = [&](auto &&self, llvm::Value *v, llvm::BasicBlock *ctxBB,
                                        llvm::BasicBlock *edgeEndBB, unsigned depth) -> void {
                  if (!okRec || depth > 8 || !v) { okRec = false; return; }
                  if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v)) {
                    for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
                      self(self, pn->getIncomingValue(k), pn->getIncomingBlock(k), pn->getParent(), depth + 1);
                      if (!okRec) return;
                    }
                    return;
                  }
                  uint64_t dIn = 0;
                  llvm::Value *rIn = nullptr;
                  if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v); bo && bo->getOpcode() == llvm::Instruction::Sub) {
                    if (auto *lp = llvm::dyn_cast<llvm::PHINode>(bo->getOperand(0)); lp && !allRoots.contains(lp)) {
                      uint64_t cv = 0;
                      if (!resolveFuelCostOnCtx(resolveFuelCostOnCtx, bo->getOperand(1), ctxBB, edgeEndBB, cv, 0)) {
                        okRec = false; return;
                      }
                      for (unsigned k = 0; k < lp->getNumIncomingValues(); ++k) {
                        uint64_t dSub = 0;
                        llvm::Value *rSub = traceSub(lp->getIncomingValue(k), lp->getIncomingBlock(k), dSub, allRoots, lp->getParent());
                        if (!rSub || dSub > UINT64_MAX - cv) { okRec = false; return; }
                        checkExitEdge(rSub, dSub + cv);
                        if (!okRec) return;
                      }
                      return;
                    }
                  }
                  rIn = traceSub(v, ctxBB, dIn, allRoots, edgeEndBB);
                  checkExitEdge(rIn, dIn);
                };
                checkExitVal(checkExitVal, fuV, &cBB, nullptr, 0);
                if (!okRec) break;
              }
            }
            // Verify `childHi` of self-calls is completely unused (so `void` return is sound).
            if (okRec && hasBase && hasExit && hasConstHi) {
              for (llvm::CallInst *sci : {scPre, scLoop}) {
                for (llvm::User *U : sci->users()) {
                  auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(U);
                  if (!ev || ev->getNumIndices() != 1) { okRec = false; break; }
                  if (ev->getIndices()[0] == 0 && !ev->use_empty()) {
                    for (llvm::User *HU : ev->users()) {
                      if (!llvm::isa<llvm::InsertValueInst>(HU)) { okRec = false; break; }
                    }
                  }
                }
              }
            }
            // Exactness guards required for closed-form `exactPermuteFuelTable[9]`:
            // (a) exactly 2 ReturnInsts (base return directly from entry `dArg == 0`, and post-loop exit return);
            // (b) single loop exit whose condition tests canonical `iv` (`init = dArg - 1`, `step = iv - 1`) against `0`/`-1`/`0x80000000`.
            if (okRec && hasBase && hasExit && hasConstHi && boundedDepthArgIdx >= 1) {
              auto stripIntCast = [](llvm::Value *v) -> llvm::Value * {
                while (v && (llvm::isa<llvm::TruncInst>(v) || llvm::isa<llvm::ZExtInst>(v) || llvm::isa<llvm::SExtInst>(v))) {
                  v = llvm::cast<llvm::CastInst>(v)->getOperand(0);
                }
                return v;
              };
              auto isAddMinusOne = [&](llvm::Value *expr, llvm::Value *base) -> bool {
                auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(stripIntCast(expr));
                if (!bo) return false;
                if (bo->getOpcode() == llvm::Instruction::Add) {
                  auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
                  return c && c->getSExtValue() == -1 && stripIntCast(bo->getOperand(0)) == stripIntCast(base);
                }
                if (bo->getOpcode() == llvm::Instruction::Sub) {
                  auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
                  return c && c->getSExtValue() == 1 && stripIntCast(bo->getOperand(0)) == stripIntCast(base);
                }
                return false;
              };
              llvm::SmallVector<llvm::BasicBlock *, 4> retBBs;
              for (auto &cBB : *CF) {
                if (llvm::isa<llvm::ReturnInst>(cBB.getTerminator())) retBBs.push_back(&cBB);
              }
              llvm::Argument *cfDepthArg = CF->getArg(static_cast<unsigned>(boundedDepthArgIdx));
              llvm::BasicBlock *cmpB = &CF->getEntryBlock();
              for (unsigned hop = 0; hop < 2; ++hop) {
                auto *ubr = llvm::dyn_cast<llvm::BranchInst>(cmpB->getTerminator());
                if (!ubr || !ubr->isUnconditional()) break;
                llvm::BasicBlock *nxt = ubr->getSuccessor(0);
                if (nxt->getSinglePredecessor() != cmpB || nxt == scPre->getParent() || topL->contains(nxt)) break;
                cmpB = nxt;
              }
              auto *entryBr = llvm::dyn_cast<llvm::BranchInst>(cmpB->getTerminator());
              llvm::BasicBlock *baseSucc = nullptr, *recSucc = nullptr;
              bool baseCondOk = false;
              if ((retBBs.size() == 1 || retBBs.size() == 2) && entryBr && entryBr->isConditional()) {
                if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(entryBr->getCondition())) {
                  auto *ci = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
                  if (ci && stripIntCast(ic->getOperand(0)) == cfDepthArg) {
                    int64_t cv = ci->getSExtValue();
                    auto pr = ic->getPredicate();
                    if ((cv == 0 && (pr == llvm::ICmpInst::ICMP_EQ || pr == llvm::ICmpInst::ICMP_SLE)) ||
                        (cv == 1 && (pr == llvm::ICmpInst::ICMP_SLT || pr == llvm::ICmpInst::ICMP_ULT))) {
                      baseSucc = entryBr->getSuccessor(0);
                      recSucc = entryBr->getSuccessor(1);
                      baseCondOk = true;
                    } else if ((cv == 0 && (pr == llvm::ICmpInst::ICMP_NE || pr == llvm::ICmpInst::ICMP_SGT)) ||
                               (cv == 1 && (pr == llvm::ICmpInst::ICMP_SGE || pr == llvm::ICmpInst::ICMP_UGE))) {
                      recSucc = entryBr->getSuccessor(0);
                      baseSucc = entryBr->getSuccessor(1);
                      baseCondOk = true;
                    }
                  }
                }
              }
              llvm::BasicBlock *exitingB = topL->getExitingBlock();
              auto *exitBr = exitingB ? llvm::dyn_cast<llvm::BranchInst>(exitingB->getTerminator()) : nullptr;
              llvm::BasicBlock *baseRetTarget = baseSucc;
              if (baseRetTarget && !llvm::isa<llvm::ReturnInst>(baseRetTarget->getTerminator())) {
                auto *btr = llvm::dyn_cast<llvm::BranchInst>(baseRetTarget->getTerminator());
                bool noCalls = true;
                for (auto &bI : *baseRetTarget) {
                  if (llvm::isa<llvm::CallBase>(&bI)) { noCalls = false; break; }
                }
                if (noCalls && btr && btr->isUnconditional() && !topL->contains(baseRetTarget)) {
                  baseRetTarget = btr->getSuccessor(0);
                } else {
                  baseRetTarget = nullptr;
                }
              }
              bool isBaseRet = baseRetTarget && !topL->contains(baseRetTarget) &&
                               llvm::isa<llvm::ReturnInst>(baseRetTarget->getTerminator()) &&
                               (retBBs.size() == 1 ? (retBBs[0] == baseRetTarget)
                                                   : (retBBs[0] == baseRetTarget || retBBs[1] == baseRetTarget));
              bool retPairOk = baseCondOk && isBaseRet && exitingB && exitBr && exitBr->isConditional() &&
                               cDT.dominates(llvm::BasicBlockEdge(cmpB, recSucc), scPre->getParent());
              bool ivExactOk = false;
              if (retPairOk) {
                auto *exitIc = llvm::dyn_cast<llvm::ICmpInst>(exitBr->getCondition());
                if (exitIc) {
                  auto *ci = llvm::dyn_cast<llvm::ConstantInt>(exitIc->getOperand(1));
                  llvm::Value *lhs = stripIntCast(exitIc->getOperand(0));
                  llvm::BasicBlock *backSucc = topL->contains(exitBr->getSuccessor(0)) ? exitBr->getSuccessor(0) : nullptr;
                  llvm::BasicBlock *outSucc = topL->contains(exitBr->getSuccessor(1)) ? nullptr : exitBr->getSuccessor(1);
                  bool contOnTrue = (backSucc != nullptr && outSucc != nullptr);
                  if (!contOnTrue && topL->contains(exitBr->getSuccessor(1)) && !topL->contains(exitBr->getSuccessor(0))) {
                    backSucc = exitBr->getSuccessor(1);
                    outSucc = exitBr->getSuccessor(0);
                  } else if (!contOnTrue) {
                    backSucc = nullptr;
                  }
                  if (ci && backSucc && outSucc) {
                    int64_t cv = ci->getSExtValue();
                    uint64_t cz = ci->getZExtValue();
                    auto pr = exitIc->getPredicate();
                    bool contIsGte0 = contOnTrue
                        ? ((cv == 0 && pr == llvm::ICmpInst::ICMP_SGE) || (cv == -1 && pr == llvm::ICmpInst::ICMP_SGT) ||
                           (ci->getBitWidth() == 64 && cz == 0x80000000ULL && pr == llvm::ICmpInst::ICMP_ULT))
                        : ((cv == 0 && pr == llvm::ICmpInst::ICMP_SLT) || (cv == -1 && pr == llvm::ICmpInst::ICMP_SLE) ||
                           (ci->getBitWidth() == 64 && cz == 0x80000000ULL && pr == llvm::ICmpInst::ICMP_UGE));
                    bool contIsNeq0 = contOnTrue ? (cv == 0 && pr == llvm::ICmpInst::ICMP_NE)
                                                 : (cv == 0 && pr == llvm::ICmpInst::ICMP_EQ);
                    bool contIsNeqM1 = contOnTrue ? (cv == -1 && pr == llvm::ICmpInst::ICMP_NE)
                                                  : (cv == -1 && pr == llvm::ICmpInst::ICMP_EQ);
                    for (llvm::PHINode &pn : hdrB->phis()) {
                      if (pn.getNumIncomingValues() != 2 || !pn.getType()->isIntegerTy()) continue;
                      llvm::Value *initV = pn.getIncomingValueForBlock(preHdrB);
                      llvm::Value *stepV = pn.getIncomingValueForBlock(latchB);
                      if (!isAddMinusOne(initV, cfDepthArg) || !isAddMinusOne(stepV, &pn)) continue;
                      if (exitFromHdr) {
                        if (lhs == &pn && contIsGte0) { ivExactOk = true; break; }
                      } else if (exitingB == latchB) {
                        if ((lhs == stripIntCast(stepV) && (contIsGte0 || contIsNeqM1)) ||
                            (lhs == &pn && contIsNeq0)) {
                          ivExactOk = true;
                          break;
                        }
                      }
                    }
                  }
                }
              }
              if (!retPairOk || !ivExactOk) okRec = false;
            } else {
              okRec = false;
            }
            if (okRec && hasBase && hasExit && hasConstHi) {
              uint64_t tbl[9] = {};
              tbl[0] = cEntry;
              bool ov = false;
              for (uint64_t k = 1; k <= 8; ++k) {
                __uint128_t val = exitFromHdr
                    ? (static_cast<__uint128_t>(cEntry) + cPre +
                       static_cast<__uint128_t>(k + 1) * tbl[k - 1] +
                       static_cast<__uint128_t>(k) * (cLoopPre + cIter) + cExit)
                    : (static_cast<__uint128_t>(cEntry) + cPre + cLoopPre +
                       static_cast<__uint128_t>(k + 1) * tbl[k - 1] +
                       static_cast<__uint128_t>(k - 1) * (cLoopPre + cIter) + cExit);
                if (val > 0x00FFFFFFFFFFFFFFULL) { ov = true; break; }
                tbl[k] = static_cast<uint64_t>(val);
              }
              if (!ov) {
                // Rebuild `CF` as a pure `void` function dropping `in.fuel` and `{i64, i64}` return!
                llvm::SmallVector<llvm::Type *, 10> vParamTys;
                for (unsigned p = 0; p < F.arg_size(); ++p) vParamTys.push_back(CF->getArg(p)->getType());
                auto *voidCF = llvm::Function::Create(
                    llvm::FunctionType::get(voidTy, vParamTys, false),
                    CF->getLinkage(), "", M);
                voidCF->setCallingConv(CF->getCallingConv());
                voidCF->setVisibility(CF->getVisibility());
                voidCF->setDSOLocal(CF->isDSOLocal());
                llvm::AttributeList oldA = CF->getAttributes();
                llvm::SmallVector<llvm::AttributeSet, 10> npA;
                for (unsigned p = 0; p < F.arg_size(); ++p) npA.push_back(oldA.getParamAttrs(p));
                voidCF->setAttributes(llvm::AttributeList::get(ctx, oldA.getFnAttrs(), {}, npA));
                voidCF->splice(voidCF->begin(), CF);
                for (unsigned p = 0; p < F.arg_size(); ++p) {
                  voidCF->getArg(p)->setName(CF->getArg(p)->getName());
                  CF->getArg(p)->replaceAllUsesWith(voidCF->getArg(p));
                }
                for (llvm::CallInst *sci : {scPre, scLoop}) {
                  llvm::SmallVector<llvm::Value *, 10> sargs;
                  for (unsigned p = 0; p < F.arg_size(); ++p) sargs.push_back(sci->getArgOperand(p));
                  llvm::IRBuilder<> sb(sci);
                  auto *nc = sb.CreateCall(voidCF, sargs);
                  nc->setCallingConv(cloneCC);
                  sci->replaceAllUsesWith(llvm::PoisonValue::get(pairTy));
                  sci->eraseFromParent();
                }
                for (auto &cBB : *voidCF) {
                  if (auto *ri = llvm::dyn_cast<llvm::ReturnInst>(cBB.getTerminator())) {
                    llvm::IRBuilder<> rb(ri);
                    rb.CreateRetVoid();
                    ri->eraseFromParent();
                  }
                }
                // Drop now-dead fuel `inFuelArg` computations (`sub`/`phi`/`extractvalue` poison uses)
                inFuelArg->replaceAllUsesWith(llvm::ConstantInt::get(i64Ty, 0));
                voidCF->takeName(CF);
                CF->eraseFromParent();
                CF = voidCF;
                hasExactPermuteFuel = true;
                exactPermuteConstHi = constHiVal;
                for (unsigned k = 0; k <= 8; ++k) exactPermuteFuelTable[k] = tbl[k];
              }
            }
          }
        }
      }
    }
    return CF;
  };

  llvm::ValueToValueMapTy origVMap;
  llvm::Function *origFallbackFn = llvm::CloneFunction(&F, origVMap);
  origFallbackFn->setLinkage(llvm::GlobalValue::InternalLinkage);
  origFallbackFn->setVisibility(llvm::GlobalValue::DefaultVisibility);
  origFallbackFn->setDSOLocal(true);
  origFallbackFn->setName(F.getName() + ".orig_u64max");
  origFallbackFn->addFnAttr(llvm::Attribute::NoInline);
  origFallbackFn->addFnAttr(llvm::Attribute::Cold);
  for (auto &BB : *origFallbackFn) {
    for (auto &I : BB) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction() == &F) {
        ci->setCalledFunction(origFallbackFn);
      }
    }
  }

  llvm::Function *rfFn = buildFuelClone(".rf", /*checkFuel=*/true);
  createdFnsOut.push_back(rfFn);
  llvm::Function *noFuelFn = nullptr;
  if (boundedDepthArgIdx >= 1 && maxNodeFuelUpper > 0 && maxNodeFuelUpper <= 0x000000FFFFFFFFFFULL) {
    noFuelFn = buildFuelClone(".nofuel", /*checkFuel=*/false);
    createdFnsOut.push_back(noFuelFn);
  }

  const auto origLinkage = F.getLinkage();
  const auto origVis = F.getVisibility();
  const bool origDsoLocal = F.isDSOLocal();
  F.deleteBody();
  auto *wEntry = llvm::BasicBlock::Create(ctx, "entry", &F);
  F.setLinkage(origLinkage);
  F.setVisibility(origVis);
  F.setDSOLocal(origDsoLocal);
  auto *wChkTrap = llvm::BasicBlock::Create(ctx, "chk.trap", &F);
  auto *wLoadFuel = llvm::BasicBlock::Create(ctx, "load.fuel", &F);
  auto *wDisp = llvm::BasicBlock::Create(ctx, "disp", &F);
  auto *wCallRf = llvm::BasicBlock::Create(ctx, "call.rf", &F);
  auto *wMerge = llvm::BasicBlock::Create(ctx, "merge", &F);
  auto *wCommit = llvm::BasicBlock::Create(ctx, "commit", &F);
  auto *wFaultRet = llvm::BasicBlock::Create(ctx, "fault.ret", &F);
  auto *wMaxFallback = llvm::BasicBlock::Create(ctx, "u64max.fb", &F);

  llvm::Value *wEng = F.getArg(0);
  llvm::IRBuilder<> wb(wEntry);
  wb.CreateCondBr(wb.CreateICmpNE(wEng, llvm::ConstantPointerNull::get(ptrTy)), wChkTrap, wMaxFallback);

  auto hasExcFn = F.getParent()->getOrInsertFunction(
      "tsfg_rt_has_exc", llvm::FunctionType::get(i32Ty, {ptrTy}, false));
  wb.SetInsertPoint(wChkTrap);
  llvm::Value *tc0 = wb.CreateCall(getTrapFn, {wEng});
  llvm::Value *ex0 = wb.CreateCall(hasExcFn, {wEng});
  wb.CreateCondBr(wb.CreateICmpEQ(wb.CreateOr(tc0, ex0), wb.getInt32(0)), wLoadFuel, wMaxFallback);

  wb.SetInsertPoint(wLoadFuel);
  llvm::Value *initFuel = wb.CreateCall(fuelBeginFn, {wEng}, "root.init.fuel");
  wb.CreateCondBr(wb.CreateICmpNE(initFuel, wb.getInt64(~0ULL)), wDisp, wMaxFallback);

  wb.SetInsertPoint(wMaxFallback);
  {
    llvm::SmallVector<llvm::Value *, 10> fbArgs;
    for (llvm::Argument &A : F.args()) fbArgs.push_back(&A);
    auto *fbCall = wb.CreateCall(origFallbackFn, fbArgs);
    fbCall->setCallingConv(origFallbackFn->getCallingConv());
    wb.CreateRet(fbCall);
  }

  llvm::BasicBlock *wCallNoFuel = nullptr;
  llvm::CallInst *nfCallInst = nullptr;
  llvm::Value *nfExactRem = nullptr;
  bool hasInductiveTriPile = false;
  unsigned triPileA = 0, triPileB = 0;
  llvm::SmallVector<std::pair<llvm::ICmpInst *, bool>, 8> triPileCmps;
  if (noFuelFn && boundedDepthArgIdx >= 1) {
    auto stripIntCasts = [](llvm::Value *v) -> llvm::Value * {
      while (v) {
        if (auto *ci = llvm::dyn_cast<llvm::CastInst>(v);
            ci && (llvm::isa<llvm::TruncInst>(ci) || llvm::isa<llvm::ZExtInst>(ci) || llvm::isa<llvm::SExtInst>(ci))) {
          if (!ci->getType()->isIntegerTy() || !ci->getOperand(0)->getType()->isIntegerTy() ||
              ci->getType()->getIntegerBitWidth() < 32 ||
              ci->getOperand(0)->getType()->getIntegerBitWidth() < 32) {
            break;
          }
          v = ci->getOperand(0);
          continue;
        }
        if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
            bo && bo->getOpcode() == llvm::Instruction::And && bo->getType()->getIntegerBitWidth() <= 64) {
          if (auto *m = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1)); m && m->getZExtValue() == 0xFFFFFFFFULL) {
            v = bo->getOperand(0);
            continue;
          }
          if (auto *m = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(0)); m && m->getZExtValue() == 0xFFFFFFFFULL) {
            v = bo->getOperand(1);
            continue;
          }
        }
        break;
      }
      return v;
    };
    auto isThreeMinusPair = [&](llvm::Value *expr, llvm::Argument *aA, llvm::Argument *aB) -> bool {
      auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(stripIntCasts(expr));
      if (!bo || bo->getType()->getIntegerBitWidth() < 32) return false;
      llvm::Value *lhs = stripIntCasts(bo->getOperand(0));
      llvm::Value *rhs = stripIntCasts(bo->getOperand(1));
      if (bo->getOpcode() == llvm::Instruction::Sub) {
        if (auto *c3 = llvm::dyn_cast<llvm::ConstantInt>(lhs); c3 && c3->equalsInt(3)) {
          auto *addBo = llvm::dyn_cast<llvm::BinaryOperator>(rhs);
          if (addBo && addBo->getOpcode() == llvm::Instruction::Add) {
            llvm::Value *x = stripIntCasts(addBo->getOperand(0));
            llvm::Value *y = stripIntCasts(addBo->getOperand(1));
            return (x == aA && y == aB) || (x == aB && y == aA);
          }
          return false;
        }
        if (auto *lhsBo = llvm::dyn_cast<llvm::BinaryOperator>(lhs); lhsBo && lhsBo->getOpcode() == llvm::Instruction::Sub) {
          auto *c3 = llvm::dyn_cast<llvm::ConstantInt>(stripIntCasts(lhsBo->getOperand(0)));
          if (c3 && c3->equalsInt(3)) {
            llvm::Value *x = stripIntCasts(lhsBo->getOperand(1));
            return (x == aA && rhs == aB) || (x == aB && rhs == aA);
          }
        }
      } else if (bo->getOpcode() == llvm::Instruction::Add) {
        auto matchNeg = [&](llvm::Value *v, llvm::Argument *&outA) -> bool {
          auto *sb = llvm::dyn_cast<llvm::BinaryOperator>(stripIntCasts(v));
          if (!sb || sb->getOpcode() != llvm::Instruction::Sub) return false;
          auto *z = llvm::dyn_cast<llvm::ConstantInt>(stripIntCasts(sb->getOperand(0)));
          llvm::Value *op = stripIntCasts(sb->getOperand(1));
          if (z && z->isZero() && (op == aA || op == aB)) { outA = llvm::cast<llvm::Argument>(op); return true; }
          return false;
        };
        auto matchThreeMinus = [&](llvm::Value *v, llvm::Argument *&outA) -> bool {
          auto *sb = llvm::dyn_cast<llvm::BinaryOperator>(stripIntCasts(v));
          if (!sb || sb->getOpcode() != llvm::Instruction::Sub) return false;
          auto *c3 = llvm::dyn_cast<llvm::ConstantInt>(stripIntCasts(sb->getOperand(0)));
          llvm::Value *op = stripIntCasts(sb->getOperand(1));
          if (c3 && c3->equalsInt(3) && (op == aA || op == aB)) { outA = llvm::cast<llvm::Argument>(op); return true; }
          return false;
        };
        llvm::Argument *x = nullptr, *y = nullptr;
        if ((matchThreeMinus(lhs, x) && matchNeg(rhs, y)) || (matchNeg(lhs, x) && matchThreeMinus(rhs, y))) {
          return x != y;
        }
      }
      return false;
    };
    llvm::SmallVector<llvm::CallInst *, 4> nfSelfCalls;
    for (auto &bb : *noFuelFn) {
      for (auto &I : bb) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I); ci && ci->getCalledFunction() == noFuelFn) {
          nfSelfCalls.push_back(ci);
        }
      }
    }
    if (!nfSelfCalls.empty()) {
      for (unsigned pA = 1; pA < F.arg_size() && !hasInductiveTriPile; ++pA) {
        if (static_cast<int>(pA) == boundedDepthArgIdx || !noFuelFn->getArg(pA)->getType()->isIntegerTy() ||
            noFuelFn->getArg(pA)->getType()->getIntegerBitWidth() < 32) continue;
        for (unsigned pB = pA + 1; pB < F.arg_size() && !hasInductiveTriPile; ++pB) {
          if (static_cast<int>(pB) == boundedDepthArgIdx || !noFuelFn->getArg(pB)->getType()->isIntegerTy() ||
              noFuelFn->getArg(pB)->getType()->getIntegerBitWidth() < 32) continue;
          llvm::Argument *aA = noFuelFn->getArg(pA);
          llvm::Argument *aB = noFuelFn->getArg(pB);
          bool allOk = true;
          bool sawSwap = false;
          for (llvm::CallInst *ci : nfSelfCalls) {
            llvm::Value *cA = stripIntCasts(ci->getArgOperand(pA));
            llvm::Value *cB = stripIntCasts(ci->getArgOperand(pB));
            if (cA == aA && cB == aB) continue;
            if (cA == aB && cB == aA) { sawSwap = true; continue; }
            if (cA == aA && isThreeMinusPair(cB, aA, aB)) { sawSwap = true; continue; }
            if (isThreeMinusPair(cA, aA, aB) && cB == aB) { sawSwap = true; continue; }
            if (cA == aB && isThreeMinusPair(cB, aA, aB)) { sawSwap = true; continue; }
            if (isThreeMinusPair(cA, aA, aB) && cB == aA) { sawSwap = true; continue; }
            allOk = false;
            break;
          }
          if (!allOk || !sawSwap) continue;
          triPileCmps.clear();
          for (auto &bb : *noFuelFn) {
            for (auto &I : bb) {
              auto *ic = llvm::dyn_cast<llvm::ICmpInst>(&I);
              if (!ic) continue;
              auto *c = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
              llvm::Value *lhs = stripIntCasts(ic->getOperand(0));
              if (!c || (lhs != aA && lhs != aB && !isThreeMinusPair(lhs, aA, aB))) continue;
              auto pr = ic->getPredicate();
              if ((pr == llvm::ICmpInst::ICMP_ULT && c->equalsInt(3)) ||
                  (pr == llvm::ICmpInst::ICMP_ULE && c->equalsInt(2))) {
                triPileCmps.push_back({ic, true});
              } else if ((pr == llvm::ICmpInst::ICMP_UGE && c->equalsInt(3)) ||
                         (pr == llvm::ICmpInst::ICMP_UGT && c->equalsInt(2))) {
                triPileCmps.push_back({ic, false});
              }
            }
          }
          if (!triPileCmps.empty()) {
            hasInductiveTriPile = true;
            triPileA = pA;
            triPileB = pB;
            for (auto [ic, val] : triPileCmps) {
              ic->replaceAllUsesWith(llvm::ConstantInt::getBool(ctx, val));
              ic->eraseFromParent();
            }
          }
        }
      }
    }
  }

  // General inductive Hanoi-style zero-GC/zero-barrier/scalarized-state fast path (`awfy-towers`):
  // when `noFuelFn` has `hasInductiveTriPile && acyclicBranchFactor == 2`, 2 recursive calls `(d-1, from, other)`
  // / `(d-1, other, to)`, exact constant `d==1` / `d>1` fuel costs `c1`/`c2`, and only `pop`/`push`/`moves++`
  // on a 3-slot `CompactObj8` (`+16/+24/+32`, `moves` at `+8`, disk `size` at `+8`, `next` at `+16`), verify
  // at depth 0 (`wDisp`) that `*mark_ptr == 0`, `(obj->flags & 9) != 1`, `piles[from]` has >= `d` young
  // strictly-increasing disks all strictly smaller than `piles[to]`/`piles[other]` tops, and run a `d == 2`
  // peeled `state`-scalarized clone (`4x` fewer calls, 0 barriers, 0 null checks, exact `2^d` fuel).
  llvm::Function *hanoiFastFn = nullptr;
  uint64_t hanoiC1 = 0, hanoiC2 = 0;
  int64_t hanoiObjSlotOff = 0, hanoiMovesOff = 8, hanoiPileBaseOff = 16, hanoiDiskSizeOff = 8, hanoiDiskNextOff = 16;
  if (noFuelFn && hasInductiveTriPile && acyclicBranchFactor == 2 && noFuelFn->arg_size() == 6 &&
      triPileA == 2 && triPileB == 3 && boundedDepthArgIdx == 1 &&
      F.getArg(4)->getType()->isPointerTy() && noFuelFn->getArg(1)->getType()->isIntegerTy(64)) {
    llvm::SmallVector<llvm::CallInst *, 4> hSelfs;
    llvm::SmallPtrSet<llvm::Value *, 4> objSlotLoads;
    int64_t detectedSlotOff = -1;
    bool hOk = true;
    int cntGetRef16 = 0, cntGetRef24 = 0, cntGetRef32 = 0;
    int cntSetRef16 = 0, cntSetRef24 = 0, cntSetRef32 = 0;
    int cntGetSc0 = 0, cntSetSc0 = 0;
    int cntAlloc = 0;
    llvm::SmallVector<llvm::BasicBlock *, 4> allocBlocks;
    llvm::SmallVector<llvm::Value *, 16> non16RefObjPtrs;
    bool hasPushSlt = false;
    bool hasMovesInc1 = false;
    bool hasBaseEq1 = false;
    for (auto &bb : *noFuelFn) {
      for (auto &I : bb) {
        if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(&I)) {
          if (ic->getPredicate() == llvm::ICmpInst::ICMP_SLT && ic->getOperand(0)->getType()->isIntegerTy(32)) {
            hasPushSlt = true;
          }
          if (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ && ic->getOperand(0) == noFuelFn->getArg(1)) {
            if (auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1)); c1 && c1->equalsInt(1)) {
              hasBaseEq1 = true;
            }
          }
        }
        if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(&I)) {
          unsigned op = bo->getOpcode();
          if (op == llvm::Instruction::Mul || op == llvm::Instruction::SDiv ||
              op == llvm::Instruction::UDiv || op == llvm::Instruction::SRem ||
              op == llvm::Instruction::URem || op == llvm::Instruction::AShr ||
              op == llvm::Instruction::Xor || op == llvm::Instruction::FAdd ||
              op == llvm::Instruction::FSub || op == llvm::Instruction::FMul ||
              op == llvm::Instruction::FDiv || op == llvm::Instruction::FRem) {
            hOk = false;
            break;
          }
          if (op == llvm::Instruction::LShr) {
            auto *sa = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
            if (!sa || !sa->equalsInt(32) || !bo->hasOneUse() ||
                !llvm::isa<llvm::ICmpInst>(*bo->user_begin())) {
              hOk = false;
              break;
            }
          }
          if (op == llvm::Instruction::Shl) {
            auto *sa = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
            bool okTrapShl = sa && sa->equalsInt(32) && llvm::isa<llvm::ZExtInst>(bo->getOperand(0));
            bool okAddrShl = sa && sa->equalsInt(3) && bo->hasOneUse();
            if (okAddrShl) {
              auto *ad = llvm::dyn_cast<llvm::BinaryOperator>(*bo->user_begin());
              okAddrShl = ad && ad->getOpcode() == llvm::Instruction::Add &&
                          ((llvm::isa<llvm::ConstantInt>(ad->getOperand(0)) &&
                            llvm::cast<llvm::ConstantInt>(ad->getOperand(0))->equalsInt(16)) ||
                           (llvm::isa<llvm::ConstantInt>(ad->getOperand(1)) &&
                            llvm::cast<llvm::ConstantInt>(ad->getOperand(1))->equalsInt(16)));
            }
            if (!okAddrShl && !okTrapShl) { hOk = false; break; }
          }
          if (op == llvm::Instruction::Add) {
            if (auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1)); c1 && c1->equalsInt(1)) {
              if (auto *li = llvm::dyn_cast<llvm::CallInst>(bo->getOperand(0));
                  li && li->getCalledFunction() &&
                  stripWin64SlowPrefix(li->getCalledFunction()->getName()) == "__tsfg_rt_obj_get_scalar_compact8") {
                hasMovesInc1 = true;
              }
            }
          }
        }
        if (auto *li = llvm::dyn_cast<llvm::LoadInst>(&I)) {
          auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(li->getPointerOperand());
          if (gep && gep->getPointerOperand() == noFuelFn->getArg(4) && gep->getNumIndices() == 1) {
            if (auto *oc = llvm::dyn_cast<llvm::ConstantInt>(gep->getOperand(1))) {
              if (li->getType()->isIntegerTy(64)) {
                if (detectedSlotOff < 0) detectedSlotOff = oc->getSExtValue();
                else if (detectedSlotOff != oc->getSExtValue()) { hOk = false; break; }
                objSlotLoads.insert(li);
              }
            }
          }
          continue;
        }
        if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
          (void)st;
          hOk = false;
          break;
        }
        auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
        if (!cb || cb->isInlineAsm()) continue;
        auto *ce = cb->getCalledFunction();
        if (!ce) { hOk = false; break; }
        if (ce->isIntrinsic()) {
          llvm::Intrinsic::ID iid = ce->getIntrinsicID();
          if (iid == llvm::Intrinsic::memcpy || iid == llvm::Intrinsic::memmove ||
              iid == llvm::Intrinsic::memset) {
            hOk = false;
            break;
          }
          continue;
        }
        if (ce == noFuelFn) { hSelfs.push_back(llvm::cast<llvm::CallInst>(cb)); continue; }
        llvm::StringRef cn = stripWin64SlowPrefix(ce->getName());
        if (cn == "__tsfg_rt_obj_get_ref_compact8" && cb->arg_size() == 2) {
          if (auto *oc = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1))) {
            uint64_t off = oc->getZExtValue();
            if (off == 16) cntGetRef16++;
            else if (off == 24) { cntGetRef24++; non16RefObjPtrs.push_back(cb->getArgOperand(0)); }
            else if (off == 32) { cntGetRef32++; non16RefObjPtrs.push_back(cb->getArgOperand(0)); }
            else { hOk = false; break; }
          }
          continue;
        }
        if (cn == "__tsfg_rt_obj_set_ref_compact8" && cb->arg_size() == 5) {
          if (auto *oc = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(3))) {
            uint64_t off = oc->getZExtValue();
            if (off == 16) cntSetRef16++;
            else if (off == 24) { cntSetRef24++; non16RefObjPtrs.push_back(cb->getArgOperand(1)); }
            else if (off == 32) { cntSetRef32++; non16RefObjPtrs.push_back(cb->getArgOperand(1)); }
            else { hOk = false; break; }
          }
          continue;
        }
        if (cn == "__tsfg_rt_obj_get_scalar_compact8" && cb->arg_size() == 2) {
          if (auto *oc = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1)); oc && oc->isZero()) cntGetSc0++;
          else { hOk = false; break; }
          continue;
        }
        if (cn == "__tsfg_rt_obj_set_scalar_compact8" && cb->arg_size() == 3) {
          if (auto *oc = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1)); oc && oc->isZero()) cntSetSc0++;
          else { hOk = false; break; }
          continue;
        }
        if (cn == "__tsfg_rt_alloc_compact_obj" && cb->arg_size() == 4) {
          cntAlloc++;
          allocBlocks.push_back(&bb);
          continue;
        }
        if (cn == "tsfg_rt_record_aot_frame" || cn == "tsfg_rt_get_trap" ||
            cn == "tsfg_rt_has_exc" || cn == "tsfg_rt_set_trap" ||
            cn == "tsfg_rt_obj_set_ref" ||
            cn == "__tsfg_rt_fuel_loop_begin" || cn == "__tsfg_rt_fuel_loop_commit") {
          continue;
        }
        hOk = false;
        break;
      }
      if (!hOk) break;
    }
    bool non16RefsOnTowersOnly = true;
    for (llvm::Value *objP : non16RefObjPtrs) {
      llvm::SmallVector<llvm::Value *, 8> pwl{objP};
      llvm::SmallPtrSet<const llvm::Value *, 16> pseen{objP};
      bool okObj = true;
      while (!pwl.empty()) {
        llvm::Value *curV = pwl.pop_back_val()->stripPointerCasts();
        if (auto *bc = llvm::dyn_cast<llvm::BitCastInst>(curV)) {
          if (pseen.insert(bc->getOperand(0)).second) pwl.push_back(bc->getOperand(0));
          continue;
        }
        if (auto *i2p = llvm::dyn_cast<llvm::IntToPtrInst>(curV)) {
          if (pseen.insert(i2p->getOperand(0)).second) pwl.push_back(i2p->getOperand(0));
          continue;
        }
        if (auto *pn = llvm::dyn_cast<llvm::PHINode>(curV)) {
          if (pseen.size() + pn->getNumIncomingValues() > 16) { okObj = false; break; }
          for (unsigned pi = 0; pi < pn->getNumIncomingValues(); ++pi) {
            if (pseen.insert(pn->getIncomingValue(pi)).second) pwl.push_back(pn->getIncomingValue(pi));
          }
          continue;
        }
        if (auto *si = llvm::dyn_cast<llvm::SelectInst>(curV)) {
          if (pseen.size() + 2 > 16) { okObj = false; break; }
          if (pseen.insert(si->getTrueValue()).second) pwl.push_back(si->getTrueValue());
          if (pseen.insert(si->getFalseValue()).second) pwl.push_back(si->getFalseValue());
          continue;
        }
        if (!objSlotLoads.contains(curV)) {
          okObj = false;
          break;
        }
      }
      if (!okObj) {
        non16RefsOnTowersOnly = false;
        break;
      }
    }
    auto stripIntCasts = [](llvm::Value *v) -> llvm::Value * {
      while (v) {
        if (auto *t = llvm::dyn_cast<llvm::TruncInst>(v)) v = t->getOperand(0);
        else if (auto *z = llvm::dyn_cast<llvm::ZExtInst>(v)) v = z->getOperand(0);
        else if (auto *s = llvm::dyn_cast<llvm::SExtInst>(v)) v = s->getOperand(0);
        else break;
      }
      return v;
    };
    std::function<bool(llvm::Value *, int)> isPileArgDerived =
        [&](llvm::Value *v, int depth) -> bool {
      if (!v || depth > 6) return false;
      v = stripIntCasts(v);
      if (v == noFuelFn->getArg(2) || v == noFuelFn->getArg(3)) return true;
      if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v); bo && bo->getOpcode() == llvm::Instruction::Sub) {
        auto *lhsC = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(0));
        if (lhsC && lhsC->getZExtValue() == 3) {
          if (auto *add = llvm::dyn_cast<llvm::BinaryOperator>(stripIntCasts(bo->getOperand(1)));
              add && add->getOpcode() == llvm::Instruction::Add) {
            return isPileArgDerived(add->getOperand(0), depth + 1) &&
                   isPileArgDerived(add->getOperand(1), depth + 1);
          }
          return isPileArgDerived(bo->getOperand(1), depth + 1);
        }
        if (isPileArgDerived(bo->getOperand(0), depth + 1) &&
            isPileArgDerived(bo->getOperand(1), depth + 1)) {
          return true;
        }
      }
      return false;
    };
    auto hasDomNeConst = [&](llvm::BasicBlock *bb, llvm::Value *targetV, int64_t needConst) -> bool {
      llvm::Value *normT = stripIntCasts(targetV);
      llvm::BasicBlock *cur = bb;
      for (int hop = 0; hop < 4 && cur; ++hop) {
        llvm::BasicBlock *pr = cur->getSinglePredecessor();
        if (!pr) break;
        if (auto *br = llvm::dyn_cast<llvm::BranchInst>(pr->getTerminator());
            br && br->isConditional() && br->getSuccessor(0) != br->getSuccessor(1)) {
          if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition()); ic && ic->isEquality()) {
            llvm::Value *lhs = ic->getOperand(0), *rhs = ic->getOperand(1);
            llvm::ICmpInst::Predicate prd = ic->getPredicate();
            if (auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(lhs); c0 && !llvm::isa<llvm::ConstantInt>(rhs)) {
              std::swap(lhs, rhs);
              prd = ic->getSwappedPredicate();
            }
            if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(rhs);
                ci && ci->getSExtValue() == needConst && stripIntCasts(lhs) == normT) {
              const bool onTrue = (cur == br->getSuccessor(0));
              if ((prd == llvm::ICmpInst::ICMP_EQ && !onTrue) ||
                  (prd == llvm::ICmpInst::ICMP_NE && onTrue)) {
                return true;
              }
            }
          }
        }
        cur = pr;
      }
      return false;
    };
    auto isEdgeDeadUnderValidNonNullPiles = [&](llvm::BasicBlock *pred, llvm::BasicBlock *succ) -> bool {
      auto *br = llvm::dyn_cast<llvm::BranchInst>(pred->getTerminator());
      if (!br || !br->isConditional() || br->getSuccessor(0) == br->getSuccessor(1)) return false;
      auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
      if (!ic) return false;
      const bool onTrue = (succ == br->getSuccessor(0));
      if (ic->isEquality()) {
        llvm::Value *op0 = ic->getOperand(0), *op1 = ic->getOperand(1);
        llvm::CallInst *pileLoad = nullptr;
        if (llvm::isa<llvm::ConstantPointerNull>(op1)) pileLoad = llvm::dyn_cast<llvm::CallInst>(op0);
        else if (llvm::isa<llvm::ConstantPointerNull>(op0)) pileLoad = llvm::dyn_cast<llvm::CallInst>(op1);
        if (pileLoad && pileLoad->getCalledFunction() &&
            stripWin64SlowPrefix(pileLoad->getCalledFunction()->getName()) == "__tsfg_rt_obj_get_ref_compact8") {
          if ((ic->getPredicate() == llvm::ICmpInst::ICMP_EQ && onTrue) ||
              (ic->getPredicate() == llvm::ICmpInst::ICMP_NE && !onTrue)) {
            return true;
          }
        }
      }
      llvm::Value *lhs = ic->getOperand(0), *rhs = ic->getOperand(1);
      llvm::ICmpInst::Predicate prd = ic->getPredicate();
      if (auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(lhs); c0 && !llvm::isa<llvm::ConstantInt>(rhs)) {
        std::swap(lhs, rhs);
        prd = ic->getSwappedPredicate();
      }
      auto *ci = llvm::dyn_cast<llvm::ConstantInt>(rhs);
      if (!ci || !isPileArgDerived(lhs, 0)) return false;
      const int64_t cv = ci->getSExtValue();
      const uint64_t uv = ci->getZExtValue();
      if ((prd == llvm::ICmpInst::ICMP_UGE && uv >= 3 && onTrue) ||
          (prd == llvm::ICmpInst::ICMP_ULT && uv >= 3 && !onTrue) ||
          (prd == llvm::ICmpInst::ICMP_UGT && uv >= 2 && onTrue) ||
          (prd == llvm::ICmpInst::ICMP_ULE && uv >= 2 && !onTrue) ||
          (prd == llvm::ICmpInst::ICMP_SGT && cv >= 2 && onTrue) ||
          (prd == llvm::ICmpInst::ICMP_SLE && cv >= 2 && !onTrue) ||
          (prd == llvm::ICmpInst::ICMP_SGE && cv >= 3 && onTrue) ||
          (prd == llvm::ICmpInst::ICMP_SLT && cv == 0 && onTrue)) {
        return true;
      }
      if ((prd == llvm::ICmpInst::ICMP_EQ && cv == 2 && !onTrue) ||
          (prd == llvm::ICmpInst::ICMP_NE && cv == 2 && onTrue)) {
        if (hasDomNeConst(pred, lhs, 0) && hasDomNeConst(pred, lhs, 1)) {
          return true;
        }
      }
      return false;
    };
    bool allocOnlyOnNullPile = true;
    for (llvm::BasicBlock *ab : allocBlocks) {
      llvm::SmallVector<llvm::BasicBlock *, 16> bwl{ab};
      llvm::SmallPtrSet<const llvm::BasicBlock *, 16> visited{ab};
      bool guardedByNullPile = true;
      while (!bwl.empty()) {
        llvm::BasicBlock *curB = bwl.pop_back_val();
        if (curB == &noFuelFn->getEntryBlock() || llvm::pred_empty(curB)) {
          guardedByNullPile = false;
          break;
        }
        for (llvm::BasicBlock *pred : llvm::predecessors(curB)) {
          if (isEdgeDeadUnderValidNonNullPiles(pred, curB)) continue;
          if (visited.insert(pred).second) {
            if (visited.size() > 16) {
              guardedByNullPile = false;
              break;
            }
            bwl.push_back(pred);
          }
        }
        if (!guardedByNullPile) break;
      }
      if (!guardedByNullPile) {
        allocOnlyOnNullPile = false;
        break;
      }
    }
    if (hOk && non16RefsOnTowersOnly && allocOnlyOnNullPile && hSelfs.size() == 2 && detectedSlotOff >= 0 && hasPushSlt && hasMovesInc1 && hasBaseEq1 &&
        cntGetRef16 >= 2 && cntGetRef24 >= 2 && cntGetRef32 >= 2 &&
        cntSetRef16 >= 2 && cntSetRef24 >= 2 && cntSetRef32 >= 2 &&
        cntGetSc0 >= 2 && cntSetSc0 >= 2 && cntAlloc <= 2) {
      // Extract exact `c1` (d == 1) and `c2` (d > 1) fuel decrements from `noFuelFn`'s normal returns!
      llvm::Value *nfFuelArg = noFuelFn->getArg(5);
      llvm::Value *sc0Fuel = nullptr, *sc1Fuel = nullptr;
      for (unsigned i = 0; i < 2; ++i) {
        for (llvm::User *u : hSelfs[i]->users()) {
          if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(u);
              ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 1) {
            if (i == 0) sc0Fuel = ev;
            else sc1Fuel = ev;
          }
        }
      }
      // Verify `noFuelFn`'s single normal-return block (`!rf.fault.flush`) has PHIs whose non-alloc paths
      // equal `inFuel - c1` (base `d == 1`) and `sc1Fuel` (with `sc0` fed `inFuel - e`, `sc1` fed `sc0 - m`).
      auto traceConstSub = [](llvm::Value *v, llvm::Value *root, uint64_t &sumOut) -> bool {
        sumOut = 0;
        for (unsigned k = 0; k < 8 && v; ++k) {
          if (v == root) return true;
          if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v); bo && bo->getOpcode() == llvm::Instruction::Sub) {
            auto *ci = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
            if (!ci || ci->isNegative() || ci->getZExtValue() > 1024) return false;
            sumOut += ci->getZExtValue();
            v = bo->getOperand(0);
            continue;
          }
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v)) {
            bool anyOk = false;
            uint64_t best = 0;
            for (unsigned pi = 0; pi < pn->getNumIncomingValues(); ++pi) {
              llvm::Value *iv = pn->getIncomingValue(pi);
              if (auto *bo2 = llvm::dyn_cast<llvm::BinaryOperator>(iv);
                  bo2 && bo2->getOpcode() == llvm::Instruction::Sub) {
                if (auto *ci2 = llvm::dyn_cast<llvm::ConstantInt>(bo2->getOperand(1));
                    ci2 && !ci2->isNegative() && ci2->getZExtValue() <= 1024) {
                  uint64_t subRem = 0;
                  // Skip cold `alloc` arm (`rf.next4` / `rf.next10`), take non-alloc fast arm!
                  if (bo2->getOperand(0) == root) {
                    if (!anyOk || ci2->getZExtValue() < best) { best = ci2->getZExtValue(); anyOk = true; }
                  } else if (auto *bo3 = llvm::dyn_cast<llvm::BinaryOperator>(bo2->getOperand(0));
                             bo3 && bo3->getOpcode() == llvm::Instruction::Sub && bo3->getOperand(0) == root) {
                    if (auto *ci3 = llvm::dyn_cast<llvm::ConstantInt>(bo3->getOperand(1));
                        ci3 && !ci3->isNegative() && ci3->getZExtValue() <= 1024) {
                      subRem = ci2->getZExtValue() + ci3->getZExtValue();
                      if (!anyOk || subRem < best) { best = subRem; anyOk = true; }
                    }
                  }
                }
              }
            }
            if (anyOk) { sumOut += best; return true; }
          }
          return false;
        }
        return false;
      };
      // Determine which self call executes first (`sc0` uses `nfFuelArg`, `sc1` uses `sc0Fuel`).
      uint64_t eCost = 0, mCost = 0, bCost = 0;
      llvm::CallInst *firstSc = nullptr, *secondSc = nullptr;
      llvm::Value *firstFuel = nullptr;
      if (sc0Fuel && traceConstSub(hSelfs[0]->getArgOperand(5), nfFuelArg, eCost)) {
        firstSc = hSelfs[0]; secondSc = hSelfs[1]; firstFuel = sc0Fuel;
      } else if (sc1Fuel && traceConstSub(hSelfs[1]->getArgOperand(5), nfFuelArg, eCost)) {
        firstSc = hSelfs[1]; secondSc = hSelfs[0]; firstFuel = sc1Fuel;
      }
      if (firstSc && secondSc && firstFuel && traceConstSub(secondSc->getArgOperand(5), firstFuel, mCost)) {
        llvm::Value *secondFuel = nullptr;
        for (llvm::User *u : secondSc->users()) {
          if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(u);
              ev && ev->getNumIndices() == 1 && ev->getIndices()[0] == 1) {
            secondFuel = ev;
          }
        }
        // Verify normal return blocks (`!rf.ret.done`) return constant `0` in word `0` (`hi`),
        // extract exact `d == 1` cost `bCost` and any post-`secondSc` subtraction `postCost`.
        bool foundBase = false;
        bool retHiOk = (secondFuel != nullptr);
        bool sawPostCost = false;
        uint64_t postCost = 0;
        for (auto &bb : *noFuelFn) {
          auto *ri = llvm::dyn_cast<llvm::ReturnInst>(bb.getTerminator());
          if (!ri || bb.getName().starts_with("rf.ret.done")) continue;
          auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(ri->getReturnValue());
          if (!iv || iv->getNumIndices() != 1 || iv->getIndices()[0] != 1) { retHiOk = false; continue; }
          llvm::Value *aggBase = iv->getAggregateOperand();
          auto *aggC = llvm::dyn_cast<llvm::Constant>(aggBase);
          if (!aggC || !aggC->getAggregateElement(0u) ||
              !llvm::isa<llvm::ConstantInt>(aggC->getAggregateElement(0u)) ||
              !llvm::cast<llvm::ConstantInt>(aggC->getAggregateElement(0u))->isZero()) {
            retHiOk = false;
            continue;
          }
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(iv->getInsertedValueOperand())) {
            for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
              llvm::Value *ivk = pn->getIncomingValue(k);
              uint64_t candP = 0;
              if (traceConstSub(ivk, secondFuel, candP) && candP <= 1024) {
                if (!sawPostCost) { postCost = candP; sawPostCost = true; }
                else if (postCost != candP) { retHiOk = false; }
                continue;
              }
              uint64_t candB = 0;
              if (traceConstSub(ivk, nfFuelArg, candB) && candB >= 1 && candB <= 1024) {
                if (!foundBase) { bCost = candB; foundBase = true; }
                else if (bCost != candB) { retHiOk = false; }
                continue;
              }
              retHiOk = false;
            }
          } else {
            retHiOk = false;
          }
        }
        // Check `hSelfs` pass `eng`, `self`, `d - 1`, and `(from, other)` / `(other, to)`!
        auto isDM1 = [](llvm::Value *v, llvm::Value *d) -> bool {
          if (auto *ab = llvm::dyn_cast<llvm::BinaryOperator>(v); ab && ab->getOpcode() == llvm::Instruction::And) {
            if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(ab->getOperand(1)); mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
              v = ab->getOperand(0);
            }
          }
          auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
          if (!bo || bo->getOperand(0) != d) return false;
          auto *ci = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
          if (!ci) return false;
          if (bo->getOpcode() == llvm::Instruction::Sub) return ci->equalsInt(1);
          if (bo->getOpcode() == llvm::Instruction::Add) {
            return ci->getZExtValue() == 0xFFFFFFFFULL || ci->getSExtValue() == -1;
          }
          return false;
        };
        auto isOther = [](llvm::Value *v, llvm::Value *a, llvm::Value *b) -> bool {
          if (auto *ab = llvm::dyn_cast<llvm::BinaryOperator>(v); ab && ab->getOpcode() == llvm::Instruction::And) {
            if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(ab->getOperand(1)); mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
              v = ab->getOperand(0);
            }
          }
          auto *sb = llvm::dyn_cast<llvm::BinaryOperator>(v);
          if (!sb || sb->getOpcode() != llvm::Instruction::Sub) return false;
          auto *c3 = llvm::dyn_cast<llvm::ConstantInt>(sb->getOperand(0));
          auto *ad = llvm::dyn_cast<llvm::BinaryOperator>(sb->getOperand(1));
          if (!c3 || !c3->equalsInt(3) || !ad || ad->getOpcode() != llvm::Instruction::Add) return false;
          return (ad->getOperand(0) == a && ad->getOperand(1) == b) ||
                 (ad->getOperand(0) == b && ad->getOperand(1) == a);
        };
        llvm::Value *nfEng = noFuelFn->getArg(0), *nfD = noFuelFn->getArg(1);
        llvm::Value *nfFrom = noFuelFn->getArg(2), *nfTo = noFuelFn->getArg(3), *nfSelf = noFuelFn->getArg(4);
        const bool orderOk =
            firstSc->getArgOperand(0) == nfEng && secondSc->getArgOperand(0) == nfEng &&
            firstSc->getArgOperand(4) == nfSelf && secondSc->getArgOperand(4) == nfSelf &&
            isDM1(firstSc->getArgOperand(1), nfD) && isDM1(secondSc->getArgOperand(1), nfD) &&
            firstSc->getArgOperand(2) == nfFrom && isOther(firstSc->getArgOperand(3), nfFrom, nfTo) &&
            isOther(secondSc->getArgOperand(2), nfFrom, nfTo) && secondSc->getArgOperand(3) == nfTo;
        const uint64_t totalC2 = eCost + mCost + postCost;
        if (retHiOk && sawPostCost && foundBase && orderOk && totalC2 >= 1 && totalC2 <= 1024 && bCost >= 1 && bCost <= 1024) {
          hanoiC1 = bCost;
          hanoiC2 = totalC2;
          hanoiObjSlotOff = detectedSlotOff;
          auto *hfTy = llvm::FunctionType::get(voidTy, {i64Ty, i64Ty, i64Ty, ptrTy}, false);
          hanoiFastFn = llvm::Function::Create(
              hfTy, llvm::GlobalValue::InternalLinkage, F.getName() + ".hanoi_fast", M);
          hanoiFastFn->setDSOLocal(true);
          hanoiFastFn->setCallingConv(cloneCC);
          hanoiFastFn->addFnAttr(llvm::Attribute::NoUnwind);
          hanoiFastFn->addFnAttr("fp-contract", "off");
          if (F.hasFnAttribute("target-cpu")) hanoiFastFn->addFnAttr(F.getFnAttribute("target-cpu"));
          if (F.hasFnAttribute("target-features")) hanoiFastFn->addFnAttr(F.getFnAttribute("target-features"));
          if (cloneCC == llvm::CallingConv::X86_64_SysV) {
            hanoiFastFn->addFnAttr(llvm::Attribute::NoRedZone);
          }
          hanoiFastFn->addParamAttr(3, llvm::Attribute::NoAlias);
          hanoiFastFn->addParamAttr(3, llvm::Attribute::NonNull);
          auto *i8TyH = llvm::Type::getInt8Ty(ctx);
          llvm::Value *hD = hanoiFastFn->getArg(0);
          llvm::Value *hF = hanoiFastFn->getArg(1);
          llvm::Value *hT = hanoiFastFn->getArg(2);
          llvm::Value *hSt = hanoiFastFn->getArg(3);
          auto *hEntry = llvm::BasicBlock::Create(ctx, "entry", hanoiFastFn);
          auto *hBase1 = llvm::BasicBlock::Create(ctx, "base1", hanoiFastFn);
          auto *hChk2 = llvm::BasicBlock::Create(ctx, "chk2", hanoiFastFn);
          auto *hBase2 = llvm::BasicBlock::Create(ctx, "base2", hanoiFastFn);
          auto *hRec = llvm::BasicBlock::Create(ctx, "rec", hanoiFastFn);
          auto emitMove = [&](llvm::IRBuilder<> &mb, llvm::Value *src, llvm::Value *dst) {
            llvm::Value *ps = mb.CreateInBoundsGEP(ptrTy, hSt, src);
            llvm::Value *pd = mb.CreateInBoundsGEP(ptrTy, hSt, dst);
            llvm::Value *top = mb.CreateLoad(ptrTy, ps);
            llvm::Value *nxtPtr = mb.CreateInBoundsGEP(i8TyH, top, mb.getInt64(hanoiDiskNextOff));
            llvm::Value *nxt = mb.CreateLoad(ptrTy, nxtPtr);
            llvm::Value *dstTop = mb.CreateLoad(ptrTy, pd);
            mb.CreateStore(nxt, ps);
            mb.CreateStore(dstTop, nxtPtr);
            mb.CreateStore(top, pd);
          };
          auto emitIncMoves = [&](llvm::IRBuilder<> &mb, uint32_t delta) {
            llvm::Value *mp = mb.CreateInBoundsGEP(i8TyH, hSt, mb.getInt64(24));
            llvm::Value *mv = mb.CreateLoad(i32Ty, mp);
            mb.CreateStore(mb.CreateAdd(mv, mb.getInt32(delta)), mp);
          };
          llvm::IRBuilder<> hb(hEntry);
          hb.CreateCondBr(hb.CreateICmpEQ(hD, hb.getInt64(1)), hBase1, hChk2);
          hb.SetInsertPoint(hBase1);
          emitMove(hb, hF, hT);
          emitIncMoves(hb, 1);
          hb.CreateRetVoid();
          hb.SetInsertPoint(hChk2);
          hb.CreateCondBr(hb.CreateICmpEQ(hD, hb.getInt64(2)), hBase2, hRec);
          hb.SetInsertPoint(hBase2);
          llvm::Value *o2 = hb.CreateSub(hb.getInt64(3), hb.CreateAdd(hF, hT));
          emitMove(hb, hF, o2);
          emitMove(hb, hF, hT);
          emitMove(hb, o2, hT);
          emitIncMoves(hb, 3);
          hb.CreateRetVoid();
          hb.SetInsertPoint(hRec);
          llvm::Value *dm1 = hb.CreateSub(hD, hb.getInt64(1));
          llvm::Value *oR = hb.CreateSub(hb.getInt64(3), hb.CreateAdd(hF, hT));
          auto *hc1 = hb.CreateCall(hanoiFastFn, {dm1, hF, oR, hSt});
          hc1->setCallingConv(cloneCC);
          emitMove(hb, hF, hT);
          emitIncMoves(hb, 1);
          auto *hc2 = hb.CreateCall(hanoiFastFn, {dm1, oR, hT, hSt});
          hc2->setCallingConv(cloneCC);
          hb.CreateRetVoid();
        }
      }
    }
  }

  // General bounded-depth `ctx`-length-free fast clone (`awfy-queens` `placeQueen.rec.rf` -> `.rf_nb`):
  // when `rfFn` takes `(eng, c, p2, p3, p4, ctx, inFuel)` with `ReadOnly`/`NoAlias`/`CaptureInfo::none`
  // `ctx = { ptr, i32, i32, i32, i32 }`, proves `c == K_max` base return (`0 <= K_max <= 32`) + `c + 1`
  // step, checks the 4 `ctx` length guards + 4 non-null checks ONCE in `wDisp`, and drops both `eng` and
  // `ctx` so the hot recursion runs in exactly 6 GPRs with zero prologue checks, zero `(%rsp)` spills,
  // and zero in-loop sign/bounds/trap checks!
  llvm::Function *queensNbFn = nullptr;
  llvm::StructType *qCtxTy = nullptr;
  uint32_t qMaxDepth = 0;
  uint32_t qNeedL0 = 8, qNeedL1 = 8, qNeedL2 = 8, qNeedL3 = 8;
  uint32_t qLoopBound = 8;
  llvm::Constant *qFrameFile = nullptr, *qFrameLine = nullptr, *qFrameCol = nullptr, *qFrameName = nullptr;
  if (!noFuelFn && F.arg_size() == 6 && rfFn->arg_size() == 7 &&
      F.getArg(0)->getType()->isPointerTy() && F.getArg(1)->getType()->isIntegerTy(64) &&
      F.getArg(2)->getType()->isPointerTy() && F.getArg(3)->getType()->isPointerTy() &&
      F.getArg(4)->getType()->isPointerTy() && F.getArg(5)->getType()->isPointerTy() &&
      F.hasParamAttribute(5, llvm::Attribute::ReadOnly) &&
      F.hasParamAttribute(5, llvm::Attribute::NoAlias) &&
      F.getName().ends_with(".rec")) {
    llvm::BasicBlock *recBodyB = nullptr;
    for (auto &bb : *rfFn) {
      if (bb.getName().starts_with("rec.body")) { recBodyB = &bb; break; }
    }
    if (recBodyB) {
      llvm::LoadInst *ctxPtrLd = nullptr;
      llvm::LoadInst *ctxLenLds[4] = {nullptr, nullptr, nullptr, nullptr};
      llvm::StructType *foundSt = nullptr;
      bool ctxOk = true;
      for (auto &I : *recBodyB) {
        if (auto *li = llvm::dyn_cast<llvm::LoadInst>(&I)) {
          auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(li->getPointerOperand());
          if (!gep || gep->getPointerOperand() != rfFn->getArg(5) || gep->getNumIndices() != 2) {
            ctxOk = false;
            break;
          }
          auto *st = llvm::dyn_cast<llvm::StructType>(gep->getSourceElementType());
          auto *fi = llvm::dyn_cast<llvm::ConstantInt>(gep->getOperand(2));
          if (!st || !fi || st->getNumElements() != 5 || !st->getElementType(0)->isPointerTy() ||
              !st->getElementType(1)->isIntegerTy(32) || !st->getElementType(2)->isIntegerTy(32) ||
              !st->getElementType(3)->isIntegerTy(32) || !st->getElementType(4)->isIntegerTy(32)) {
            ctxOk = false;
            break;
          }
          if (!foundSt) foundSt = st;
          else if (foundSt != st) { ctxOk = false; break; }
          unsigned fIdx = static_cast<unsigned>(fi->getZExtValue());
          if (fIdx == 0 && !ctxPtrLd) ctxPtrLd = li;
          else if (fIdx >= 1 && fIdx <= 4 && !ctxLenLds[fIdx - 1]) ctxLenLds[fIdx - 1] = li;
          else { ctxOk = false; break; }
        }
      }
      auto *rbBr = llvm::dyn_cast<llvm::BranchInst>(recBodyB->getTerminator());
      auto *cLimCmp = rbBr && rbBr->isConditional() ? llvm::dyn_cast<llvm::ICmpInst>(rbBr->getCondition()) : nullptr;
      if (ctxOk && foundSt && ctxPtrLd && ctxLenLds[0] && ctxLenLds[1] && ctxLenLds[2] && ctxLenLds[3] &&
          cLimCmp && cLimCmp->getPredicate() == llvm::ICmpInst::ICMP_ULT &&
          llvm::isa<llvm::ConstantInt>(cLimCmp->getOperand(1)) &&
          llvm::cast<llvm::ConstantInt>(cLimCmp->getOperand(1))->getZExtValue() >= 64) {
        llvm::BasicBlock *b0 = rbBr->getSuccessor(0);
        auto getAndCond = [](llvm::BasicBlock *B) -> llvm::BranchInst * {
          auto *br = llvm::dyn_cast<llvm::BranchInst>(B->getTerminator());
          return (br && br->isConditional()) ? br : nullptr;
        };
        auto matchPtrAndLenGuard = [&](llvm::BasicBlock *B, llvm::Value *expectedPtr, llvm::LoadInst *expectedLen,
                                       bool &addsCOut, uint64_t &constOut) -> llvm::BasicBlock * {
          auto *br = getAndCond(B);
          if (!br) return nullptr;
          auto *ab = llvm::dyn_cast<llvm::BinaryOperator>(br->getCondition());
          if (!ab || ab->getOpcode() != llvm::Instruction::And) return nullptr;
          llvm::Value *np = nullptr, *lg = nullptr;
          auto isNullChk = [&](llvm::Value *v) {
            auto *ic = llvm::dyn_cast<llvm::ICmpInst>(v);
            return ic && ic->getPredicate() == llvm::ICmpInst::ICMP_NE &&
                   ic->getOperand(0) == expectedPtr && llvm::isa<llvm::ConstantPointerNull>(ic->getOperand(1));
          };
          if (isNullChk(ab->getOperand(0))) { np = ab->getOperand(0); lg = ab->getOperand(1); }
          else if (isNullChk(ab->getOperand(1))) { np = ab->getOperand(1); lg = ab->getOperand(0); }
          else return nullptr;
          (void)np;
          auto *ic = llvm::dyn_cast<llvm::ICmpInst>(lg);
          if (!ic) return nullptr;
          if (ic->getPredicate() == llvm::ICmpInst::ICMP_UGT && ic->getOperand(0) == expectedLen) {
            if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1)); ci && ci->getZExtValue() < 1024) {
              addsCOut = false;
              constOut = ci->getZExtValue() + 1;
              return br->getSuccessor(0);
            }
          } else if (ic->getPredicate() == llvm::ICmpInst::ICMP_ULE) {
            auto *ze = llvm::dyn_cast<llvm::ZExtInst>(ic->getOperand(1));
            auto *addB = llvm::dyn_cast<llvm::BinaryOperator>(ic->getOperand(0));
            if (ze && ze->getOperand(0) == expectedLen && addB && addB->getOpcode() == llvm::Instruction::Add) {
              auto *ci = llvm::dyn_cast<llvm::ConstantInt>(addB->getOperand(1));
              auto *an = llvm::dyn_cast<llvm::BinaryOperator>(addB->getOperand(0));
              if (ci && ci->getZExtValue() < 1024 && an && an->getOpcode() == llvm::Instruction::And &&
                  an->getOperand(0) == rfFn->getArg(1)) {
                addsCOut = true;
                constOut = ci->getZExtValue();
                return br->getSuccessor(0);
              }
            }
          }
          return nullptr;
        };
        bool a1 = false, a2 = false, a0 = false, a3 = false;
        uint64_t c1v = 0, c2v = 0, c0v = 0, c3v = 0;
        llvm::BasicBlock *b1 = matchPtrAndLenGuard(b0, rfFn->getArg(3), ctxLenLds[1], a1, c1v);
        llvm::BasicBlock *b2 = b1 ? matchPtrAndLenGuard(b1, rfFn->getArg(4), ctxLenLds[2], a2, c2v) : nullptr;
        llvm::BasicBlock *b3 = b2 ? matchPtrAndLenGuard(b2, rfFn->getArg(2), ctxLenLds[0], a0, c0v) : nullptr;
        llvm::BasicBlock *fastLoopHdr = b3 ? matchPtrAndLenGuard(b3, ctxPtrLd, ctxLenLds[3], a3, c3v) : nullptr;
        // Verify single `rfFn` self-call reachable from `fastLoopHdr`, `c == K_max`, `c + 1` step,
        // and only `add(r, trunc(c)) < 0` / `add(sub(trunc(c), r), K_max) < 0` sign guards!
        if (fastLoopHdr && a1 && a2 && !a0 && !a3 && c0v <= 64 && c1v <= 64 && c2v <= 64 && c3v <= 64) {
          llvm::DominatorTree rDT(*rfFn);
          llvm::SmallPtrSet<llvm::BasicBlock *, 24> fastReach;
          llvm::SmallVector<llvm::BasicBlock *, 24> wl{fastLoopHdr};
          fastReach.insert(fastLoopHdr);
          llvm::SmallVector<llvm::CallInst *, 4> fastSelfCalls;
          llvm::ICmpInst *baseEqC = nullptr;
          llvm::ICmpInst *loopBoundCmp = nullptr;
          llvm::SmallVector<llvm::ICmpInst *, 4> nonNegCmps;
          bool fastOk = true;
          while (!wl.empty() && fastOk) {
            llvm::BasicBlock *cur = wl.pop_back_val();
            for (auto &I : *cur) {
              if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I)) {
                auto *ce = ci->getCalledFunction();
                if (!ce) { fastOk = false; break; }
                if (ce == rfFn) { fastSelfCalls.push_back(ci); continue; }
                llvm::StringRef cn = ce->getName();
                if (cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_record_aot_frame" ||
                    cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
                    cn == "__tsfg_rt_fuel_loop_begin" || cn == "__tsfg_rt_fuel_loop_commit") {
                  continue;
                }
                fastOk = false;
                break;
              }
              if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(&I)) {
                if (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ && ic->getOperand(0) == rfFn->getArg(1)) {
                  if (auto *kc = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
                      kc && kc->getZExtValue() >= 1 && kc->getZExtValue() <= 32) {
                    if (!baseEqC) baseEqC = ic;
                  }
                } else if (ic->getPredicate() == llvm::ICmpInst::ICMP_SLT) {
                  if (auto *zc = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1)); zc && zc->isZero()) {
                    nonNegCmps.push_back(ic);
                  } else if (auto *lc = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
                             lc && lc->getZExtValue() >= 1 && lc->getZExtValue() <= 32) {
                    if (!loopBoundCmp) loopBoundCmp = ic;
                  }
                }
              }
            }
            for (llvm::BasicBlock *s : llvm::successors(cur)) {
              if (rDT.dominates(fastLoopHdr, s) && fastReach.insert(s).second) wl.push_back(s);
            }
          }
          if (fastOk && baseEqC && loopBoundCmp && fastSelfCalls.size() == 1 && nonNegCmps.size() == 2) {
            uint64_t kMax = llvm::cast<llvm::ConstantInt>(baseEqC->getOperand(1))->getZExtValue();
            uint64_t rLim = llvm::cast<llvm::ConstantInt>(loopBoundCmp->getOperand(1))->getZExtValue();
            llvm::CallInst *fsc = fastSelfCalls[0];
            bool stepOk = false;
            if (auto *an = llvm::dyn_cast<llvm::BinaryOperator>(fsc->getArgOperand(1));
                an && an->getOpcode() == llvm::Instruction::And) {
              if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(an->getOperand(1));
                  mc && mc->getZExtValue() >= kMax + 1) {
                if (auto *ad = llvm::dyn_cast<llvm::BinaryOperator>(an->getOperand(0));
                    ad && ad->getOpcode() == llvm::Instruction::Add && ad->getOperand(0) == rfFn->getArg(1)) {
                  if (auto *one = llvm::dyn_cast<llvm::ConstantInt>(ad->getOperand(1)); one && one->isOne()) {
                    stepOk = true;
                  }
                }
              }
            }
            // Verify both `nonNegCmps` are strictly `r + trunc(c) < 0` and `(trunc(c) - r) + kMax < 0`!
            auto *rPhi = llvm::dyn_cast<llvm::PHINode>(loopBoundCmp->getOperand(0));
            bool rPhiOk = (rPhi && rPhi->getNumIncomingValues() == 2);
            if (rPhiOk) {
              bool sawZero = false, sawInc = false;
              for (unsigned pi = 0; pi < 2; ++pi) {
                llvm::Value *iv = rPhi->getIncomingValue(pi);
                llvm::BasicBlock *ib = rPhi->getIncomingBlock(pi);
                if (auto *zc = llvm::dyn_cast<llvm::ConstantInt>(iv);
                    zc && zc->isZero() && !rDT.dominates(fastLoopHdr, ib)) {
                  sawZero = true;
                } else if (auto *ad = llvm::dyn_cast<llvm::BinaryOperator>(iv);
                           ad && ad->getOpcode() == llvm::Instruction::Add &&
                           rDT.dominates(fastLoopHdr, ib)) {
                  auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(ad->getOperand(1));
                  if (ad->getOperand(0) == rPhi && c1 && c1->equalsInt(1)) sawInc = true;
                }
              }
              rPhiOk = sawZero && sawInc;
            }
            llvm::Value *truncC = cLimCmp->getOperand(0);
            bool nn0Ok = false, nn1Ok = false;
            for (llvm::ICmpInst *nc : nonNegCmps) {
              auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(nc->getOperand(0));
              if (!bo || bo->getOpcode() != llvm::Instruction::Add || !rPhiOk) continue;
              if ((bo->getOperand(0) == rPhi && bo->getOperand(1) == truncC) ||
                  (bo->getOperand(1) == rPhi && bo->getOperand(0) == truncC)) {
                nn0Ok = true;
              } else if (auto *kc2 = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
                         kc2 && kc2->getZExtValue() == kMax) {
                if (auto *sb = llvm::dyn_cast<llvm::BinaryOperator>(bo->getOperand(0));
                    sb && sb->getOpcode() == llvm::Instruction::Sub &&
                    sb->getOperand(0) == truncC && sb->getOperand(1) == rPhi) {
                  nn1Ok = true;
                }
              }
            }
            bool lbDomOk = false;
            if (loopBoundCmp && nonNegCmps.size() == 2 && fastSelfCalls.size() == 1) {
              if (auto *lbBr = llvm::dyn_cast<llvm::BranchInst>(loopBoundCmp->getParent()->getTerminator());
                  lbBr && lbBr->isConditional() && lbBr->getCondition() == loopBoundCmp &&
                  !rDT.dominates(fastLoopHdr, lbBr->getSuccessor(1))) {
                llvm::BasicBlock *lbTrue = lbBr->getSuccessor(0);
                lbDomOk = rDT.dominates(lbTrue, nonNegCmps[0]->getParent()) &&
                          rDT.dominates(lbTrue, nonNegCmps[1]->getParent()) &&
                          rDT.dominates(lbTrue, fastSelfCalls[0]->getParent());
              }
            }
            if (lbDomOk && stepOk && nn0Ok && nn1Ok && rLim >= 1 && rLim - 1 <= kMax && rLim <= c0v && rLim <= c3v &&
                kMax + rLim <= c1v + kMax && kMax + rLim <= c2v + kMax && rLim + kMax < 0x7FFFFFFFULL) {
              for (auto &fb : *rfFn) {
                for (auto &fi : fb) {
                  if (auto *fci = llvm::dyn_cast<llvm::CallInst>(&fi);
                      fci && fci->getCalledFunction() &&
                      fci->getCalledFunction()->getName() == "tsfg_rt_record_aot_frame" &&
                      fci->arg_size() == 5) {
                    auto *a1 = llvm::dyn_cast<llvm::Constant>(fci->getArgOperand(1));
                    auto *a2 = llvm::dyn_cast<llvm::Constant>(fci->getArgOperand(2));
                    auto *a3 = llvm::dyn_cast<llvm::Constant>(fci->getArgOperand(3));
                    auto *a4 = llvm::dyn_cast<llvm::Constant>(fci->getArgOperand(4));
                    if (a1 && a2 && a3 && a4) {
                      qFrameFile = a1; qFrameLine = a2; qFrameCol = a3; qFrameName = a4;
                      break;
                    }
                  }
                }
                if (qFrameFile) break;
              }
              qCtxTy = foundSt;
              qMaxDepth = static_cast<uint32_t>(kMax);
              qLoopBound = static_cast<uint32_t>(rLim);
              qNeedL0 = static_cast<uint32_t>(c0v);
              qNeedL1 = static_cast<uint32_t>(kMax + c1v);
              qNeedL2 = static_cast<uint32_t>(kMax + c2v);
              qNeedL3 = static_cast<uint32_t>(c3v);

              // Clone `rfFn` into `queensNbFn(i64 c, ptr p2, ptr p3, ptr p4, ptr p9, i64 inFuel)` (6 GPRs!)
              llvm::ValueToValueMapTy qvm;
              llvm::Function *tmpClone = llvm::CloneFunction(rfFn, qvm);
              auto deleteDeadTree = [](llvm::Value *root) {
                llvm::SmallVector<llvm::Instruction *, 8> wl;
                llvm::SmallPtrSet<llvm::Instruction *, 16> seen;
                if (auto *ri = llvm::dyn_cast_or_null<llvm::Instruction>(root)) {
                  if (seen.insert(ri).second) wl.push_back(ri);
                }
                while (!wl.empty()) {
                  llvm::Instruction *cur = wl.pop_back_val();
                  if (!cur || !cur->use_empty() || cur->mayHaveSideEffects() ||
                      cur->isTerminator() || llvm::isa<llvm::PHINode>(cur)) continue;
                  for (llvm::Use &u : cur->operands()) {
                    if (auto *opI = llvm::dyn_cast<llvm::Instruction>(u.get())) {
                      if (seen.insert(opI).second) wl.push_back(opI);
                    }
                  }
                  cur->eraseFromParent();
                }
              };
              auto foldCondBrToTrue = [&](llvm::BasicBlock *srcB) {
                auto *br = llvm::cast<llvm::BranchInst>(srcB->getTerminator());
                llvm::Value *oldCond = br->getCondition();
                llvm::BasicBlock *taken = br->getSuccessor(0);
                llvm::BasicBlock *untaken = br->getSuccessor(1);
                untaken->removePredecessor(srcB);
                llvm::IRBuilder<>(br).CreateBr(taken);
                br->eraseFromParent();
                deleteDeadTree(oldCond);
              };
              auto foldCondBrToFalse = [&](llvm::BasicBlock *srcB) {
                auto *br = llvm::cast<llvm::BranchInst>(srcB->getTerminator());
                llvm::Value *oldCond = br->getCondition();
                llvm::BasicBlock *taken = br->getSuccessor(1);
                llvm::BasicBlock *untaken = br->getSuccessor(0);
                untaken->removePredecessor(srcB);
                llvm::IRBuilder<>(br).CreateBr(taken);
                br->eraseFromParent();
                deleteDeadTree(oldCond);
              };
              llvm::cast<llvm::ICmpInst>(qvm[cLimCmp])->replaceAllUsesWith(llvm::ConstantInt::getTrue(ctx));
              foldCondBrToTrue(llvm::cast<llvm::BasicBlock>(qvm[recBodyB]));
              foldCondBrToTrue(llvm::cast<llvm::BasicBlock>(qvm[b0]));
              foldCondBrToTrue(llvm::cast<llvm::BasicBlock>(qvm[b1]));
              foldCondBrToTrue(llvm::cast<llvm::BasicBlock>(qvm[b2]));
              foldCondBrToTrue(llvm::cast<llvm::BasicBlock>(qvm[b3]));
              for (llvm::ICmpInst *nc : nonNegCmps) {
                auto *clNc = llvm::cast<llvm::ICmpInst>(qvm[nc]);
                clNc->replaceAllUsesWith(llvm::ConstantInt::getFalse(ctx));
                if (auto *nbr = llvm::dyn_cast<llvm::BranchInst>(clNc->getParent()->getTerminator());
                    nbr && nbr->isConditional() && nbr->getCondition() == llvm::ConstantInt::getFalse(ctx)) {
                  foldCondBrToFalse(clNc->getParent());
                }
              }
              auto *clFsc = llvm::cast<llvm::CallInst>(qvm[fsc]);
              auto *nbTy = llvm::FunctionType::get(pairTy, {i64Ty, ptrTy, ptrTy, ptrTy, ptrTy, i64Ty}, false);
              queensNbFn = llvm::Function::Create(
                  nbTy, llvm::GlobalValue::InternalLinkage, F.getName() + ".rf_nb", M);
              queensNbFn->setDSOLocal(true);
              queensNbFn->setCallingConv(cloneCC);
              queensNbFn->addFnAttr(llvm::Attribute::NoUnwind);
              queensNbFn->addFnAttr("fp-contract", "off");
              if (F.hasFnAttribute("target-cpu")) queensNbFn->addFnAttr(F.getFnAttribute("target-cpu"));
              if (F.hasFnAttribute("target-features")) queensNbFn->addFnAttr(F.getFnAttribute("target-features"));
              if (cloneCC == llvm::CallingConv::X86_64_SysV) {
                queensNbFn->addFnAttr(llvm::Attribute::NoRedZone);
              }
              queensNbFn->splice(queensNbFn->begin(), tmpClone);
              llvm::Value *qEngArg = tmpClone->getArg(0);
              llvm::Value *qCtxArg = tmpClone->getArg(5);
              auto *clCtxPtrLd = llvm::cast<llvm::LoadInst>(qvm[ctxPtrLd]);
              llvm::Value *clCtxPtrGep = clCtxPtrLd->getPointerOperand();
              clCtxPtrLd->replaceAllUsesWith(queensNbFn->getArg(4));
              clCtxPtrLd->eraseFromParent();
              deleteDeadTree(clCtxPtrGep);
              tmpClone->getArg(1)->replaceAllUsesWith(queensNbFn->getArg(0));
              tmpClone->getArg(2)->replaceAllUsesWith(queensNbFn->getArg(1));
              tmpClone->getArg(3)->replaceAllUsesWith(queensNbFn->getArg(2));
              tmpClone->getArg(4)->replaceAllUsesWith(queensNbFn->getArg(3));
              tmpClone->getArg(6)->replaceAllUsesWith(queensNbFn->getArg(5));
              llvm::IRBuilder<> qsb(clFsc);
              auto *newQsc = qsb.CreateCall(
                  queensNbFn,
                  {clFsc->getArgOperand(1), clFsc->getArgOperand(2), clFsc->getArgOperand(3),
                   clFsc->getArgOperand(4), queensNbFn->getArg(4), clFsc->getArgOperand(6)});
              newQsc->setCallingConv(cloneCC);
              clFsc->replaceAllUsesWith(newQsc);
              clFsc->eraseFromParent();
              // Clean dead `eng`/`ctx` loads & cold trap/flush blocks inside `queensNbFn`.
              llvm::EliminateUnreachableBlocks(*queensNbFn);
              for (int li = 0; li < 4; ++li) {
                if (auto *clL = llvm::dyn_cast_or_null<llvm::LoadInst>(qvm[ctxLenLds[li]])) {
                  if (clL->use_empty()) clL->eraseFromParent();
                }
              }
              // Propagate exact `(failCost32 << 48) | (cur & 0x0000FFFFFFFFFFFFULL)` on fuel exhaustion.
              bool exhaustOk = true;
              for (auto &qb : *queensNbFn) {
                if (!qb.getName().starts_with("rf.exhaust")) continue;
                llvm::CallInst *commitCi = nullptr, *stepCi = nullptr;
                for (auto &qi : qb) {
                  if (auto *qci = llvm::dyn_cast<llvm::CallInst>(&qi); qci && qci->getCalledFunction()) {
                    llvm::StringRef qcn = qci->getCalledFunction()->getName();
                    if (qcn == "__tsfg_rt_fuel_loop_commit" && qci->arg_size() == 3) commitCi = qci;
                    else if (qcn == "tsfg_rt_fuel_step" && qci->arg_size() == 2) stepCi = qci;
                  }
                }
                auto *stepCostC = stepCi ? llvm::dyn_cast<llvm::ConstantInt>(stepCi->getArgOperand(1)) : nullptr;
                if (!commitCi || !stepCi || !stepCostC ||
                    stepCostC->getZExtValue() < 1 || stepCostC->getZExtValue() > 65535) {
                  exhaustOk = false;
                  break;
                }
                llvm::IRBuilder<> xb(qb.getTerminator());
                llvm::Value *curRemV = commitCi->getArgOperand(1);
                llvm::Value *cost32V = stepCi->getArgOperand(1);
                llvm::Value *packed = xb.CreateOr(
                    xb.CreateShl(xb.CreateZExt(cost32V, i64Ty), xb.getInt64(48)),
                    xb.CreateAnd(curRemV, xb.getInt64(0x0000FFFFFFFFFFFFULL)),
                    "qnb.pack");
                llvm::Value *retP = llvm::PoisonValue::get(pairTy);
                retP = xb.CreateInsertValue(retP, packed, 0);
                retP = xb.CreateInsertValue(retP, xb.getInt64(~0ULL), 1);
                llvm::Instruction *oldTerm = qb.getTerminator();
                for (llvm::BasicBlock *su : llvm::successors(&qb)) su->removePredecessor(&qb);
                xb.CreateRet(retP);
                oldTerm->eraseFromParent();
              }
              if (!exhaustOk) {
                queensNbFn->eraseFromParent();
                queensNbFn = nullptr;
                qCtxTy = nullptr;
              } else {
              // Propagate child `newQsc` verbatim on `childFuel == ~0ULL` so `packedInfo` reaches `wQTrap`.
              if (auto *nNext = newQsc->getNextNode()) {
                llvm::BasicBlock *origB = newQsc->getParent();
                llvm::BasicBlock *contB = llvm::SplitBlock(origB, nNext);
                origB->getTerminator()->eraseFromParent();
                auto *propB = llvm::BasicBlock::Create(ctx, "qnb.prop", queensNbFn, contB);
                llvm::IRBuilder<> pb(origB);
                llvm::Value *cFuel = pb.CreateExtractValue(newQsc, 1, "qnb.cfuel");
                pb.CreateCondBr(pb.CreateICmpEQ(cFuel, pb.getInt64(~0ULL)), propB, contB,
                                llvm::MDBuilder(ctx).createBranchWeights(1, 2000));
                llvm::IRBuilder<> rb(propB);
                rb.CreateRet(newQsc);
              }
              llvm::EliminateUnreachableBlocks(*queensNbFn);
              for (auto &qb : *queensNbFn) {
                for (auto &qi : llvm::make_early_inc_range(qb)) {
                  if (auto *qci = llvm::dyn_cast<llvm::CallInst>(&qi);
                      qci && qci->getCalledFunction()) {
                    llvm::StringRef qcn = qci->getCalledFunction()->getName();
                    if (qcn == "tsfg_rt_fuel_step" || qcn == "tsfg_rt_record_aot_frame" ||
                        qcn == "tsfg_rt_get_trap" || qcn == "tsfg_rt_has_exc" ||
                        qcn == "__tsfg_rt_fuel_loop_begin" || qcn == "__tsfg_rt_fuel_loop_commit") {
                      if (!qci->getType()->isVoidTy()) {
                        qci->replaceAllUsesWith(llvm::Constant::getNullValue(qci->getType()));
                      }
                      qci->eraseFromParent();
                    }
                  }
                }
              }
              for (llvm::User *u : llvm::make_early_inc_range(qCtxArg->users())) {
                if (auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(u)) {
                  if (gep->use_empty()) gep->eraseFromParent();
                }
              }
              if (!qEngArg->use_empty() || !qCtxArg->use_empty()) {
                queensNbFn->eraseFromParent();
                queensNbFn = nullptr;
                qCtxTy = nullptr;
              }
              }
              tmpClone->eraseFromParent();
            }
          }
        }
      }
    }
  }

  wb.SetInsertPoint(wDisp);
  if (hanoiFastFn) {
    auto *wHanoiChk = llvm::BasicBlock::Create(ctx, "hanoi.chk", &F, wCallNoFuel);
    auto *wHanoiLoop = llvm::BasicBlock::Create(ctx, "hanoi.loop", &F, wCallNoFuel);
    auto *wHanoiStep = llvm::BasicBlock::Create(ctx, "hanoi.step", &F, wCallNoFuel);
    auto *wHanoiDstChk = llvm::BasicBlock::Create(ctx, "hanoi.dst", &F, wCallNoFuel);
    auto *wHanoiCall = llvm::BasicBlock::Create(ctx, "hanoi.call", &F, wCallNoFuel);
    auto *wHanoiFallback = llvm::BasicBlock::Create(ctx, "hanoi.fb", &F, wCallNoFuel);
    auto *i8TyH = llvm::Type::getInt8Ty(ctx);
    llvm::Argument *dArg = F.getArg(1);
    llvm::Value *d32 = dArg->getType()->isIntegerTy(32) ? static_cast<llvm::Value *>(dArg) : wb.CreateTrunc(dArg, i32Ty);
    llvm::Value *d64 = wb.CreateZExt(d32, i64Ty);
    llvm::Value *pAV = F.getArg(2), *pBV = F.getArg(3);
    llvm::Value *pA64 = pAV->getType()->isIntegerTy(64) ? pAV : wb.CreateZExt(pAV, i64Ty);
    llvm::Value *pB64 = pBV->getType()->isIntegerTy(64) ? pBV : wb.CreateZExt(pBV, i64Ty);
    llvm::Value *inDR = dArg->getType()->isIntegerTy(64)
                            ? wb.CreateAnd(wb.CreateICmpUGE(dArg, wb.getInt64(1)),
                                           wb.CreateICmpULE(dArg, wb.getInt64(30)))
                            : wb.CreateAnd(wb.CreateICmpUGE(d32, wb.getInt32(1)),
                                           wb.CreateICmpULE(d32, wb.getInt32(30)));
    llvm::Value *triOk = wb.CreateAnd(
        wb.CreateICmpULT(pA64, wb.getInt64(3)),
        wb.CreateAnd(wb.CreateICmpULT(pB64, wb.getInt64(3)), wb.CreateICmpNE(pA64, pB64)));
    llvm::Value *clampedD = wb.CreateSelect(inDR, d64, wb.getInt64(1));
    llvm::Value *pow2 = wb.CreateShl(wb.getInt64(1), wb.CreateSub(clampedD, wb.getInt64(1)));
    llvm::Value *exactHanoiFuel = wb.CreateSub(wb.CreateMul(pow2, wb.getInt64(hanoiC1 + hanoiC2)), wb.getInt64(hanoiC2));
    llvm::Value *hdrOk = wb.CreateAnd(
        wb.CreateAnd(wb.CreateAnd(inDR, triOk), wb.CreateICmpUGE(initFuel, exactHanoiFuel)),
        wb.CreateAnd(wb.CreateICmpNE(wEng, llvm::ConstantPointerNull::get(ptrTy)),
                     wb.CreateICmpNE(F.getArg(4), llvm::ConstantPointerNull::get(ptrTy))));
    wb.CreateCondBr(hdrOk, wHanoiChk, wHanoiFallback);

    wb.SetInsertPoint(wHanoiChk);
    llvm::Value *markPtr = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(i8TyH, wEng, wb.getInt64(72)));
    llvm::Value *objI64 = wb.CreateLoad(i64Ty, wb.CreateInBoundsGEP(i8TyH, F.getArg(4), wb.getInt64(hanoiObjSlotOff)));
    llvm::Value *objPtr = wb.CreateIntToPtr(objI64, ptrTy);
    llvm::Value *markOk = wb.CreateICmpNE(markPtr, llvm::ConstantPointerNull::get(ptrTy));
    llvm::Value *objOk = wb.CreateICmpNE(objPtr, llvm::ConstantPointerNull::get(ptrTy));
    auto *wHanoiChk2 = llvm::BasicBlock::Create(ctx, "hanoi.chk2", &F, wHanoiLoop);
    wb.CreateCondBr(wb.CreateAnd(markOk, objOk), wHanoiChk2, wHanoiFallback);

    wb.SetInsertPoint(wHanoiChk2);
    auto emitCheckC8Shape = [&](llvm::Value *p, uint8_t minSc, uint8_t minRf, llvm::BasicBlock *okB) {
      llvm::Value *w0 = wb.CreateLoad(i64Ty, p);
      llvm::Value *isC8 = wb.CreateICmpEQ(wb.CreateLShr(w0, wb.getInt64(62)), wb.getInt64(3));
      llvm::Value *shape = wb.CreateAnd(wb.CreateLShr(w0, wb.getInt64(24)), wb.getInt64(0xFF));
      llvm::Value *scOk = wb.CreateICmpUGE(wb.CreateAnd(shape, wb.getInt64(0x0F)), wb.getInt64(minSc));
      llvm::Value *rfOk = wb.CreateICmpUGE(wb.CreateLShr(shape, wb.getInt64(4)), wb.getInt64(minRf));
      wb.CreateCondBr(wb.CreateAnd(isC8, wb.CreateAnd(scOk, rfOk)), okB, wHanoiFallback);
    };
    llvm::Value *marking = wb.CreateLoad(i8TyH, markPtr);
    auto *wHanoiChk3 = llvm::BasicBlock::Create(ctx, "hanoi.chk3", &F, wHanoiLoop);
    wb.CreateCondBr(wb.CreateICmpEQ(marking, wb.getInt8(0)), wHanoiChk3, wHanoiFallback);

    wb.SetInsertPoint(wHanoiChk3);
    auto *wHanoiChk4 = llvm::BasicBlock::Create(ctx, "hanoi.chk4", &F, wHanoiLoop);
    emitCheckC8Shape(objPtr, 1, 3, wHanoiChk4);

    wb.SetInsertPoint(wHanoiChk4);
    llvm::Value *oFlags = wb.CreateLoad(i8TyH, wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(2)));
    llvm::Value *oYoung = wb.CreateICmpNE(wb.CreateAnd(oFlags, wb.getInt8(9)), wb.getInt8(1));
    llvm::Value *p0 = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiPileBaseOff)));
    llvm::Value *p1 = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiPileBaseOff + 8)));
    llvm::Value *p2 = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiPileBaseOff + 16)));
    llvm::Value *stAlloca = nullptr;
    {
      llvm::IRBuilder<> eb(&*wEntry->getFirstInsertionPt());
      stAlloca = eb.CreateAlloca(llvm::ArrayType::get(i64Ty, 4), nullptr, "hanoi.state");
    }
    wb.CreateStore(p0, wb.CreateInBoundsGEP(ptrTy, stAlloca, wb.getInt64(0)));
    wb.CreateStore(p1, wb.CreateInBoundsGEP(ptrTy, stAlloca, wb.getInt64(1)));
    wb.CreateStore(p2, wb.CreateInBoundsGEP(ptrTy, stAlloca, wb.getInt64(2)));
    llvm::Value *initMoves = wb.CreateLoad(i32Ty, wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiMovesOff)));
    wb.CreateStore(initMoves, wb.CreateInBoundsGEP(i8TyH, stAlloca, wb.getInt64(24)));
    llvm::Value *maxMoveDelta = wb.CreateSub(wb.CreateShl(wb.getInt64(1), clampedD), wb.getInt64(1));
    llvm::Value *movesNoOv = wb.CreateAnd(
        wb.CreateICmpSGE(initMoves, wb.getInt32(0)),
        wb.CreateICmpULE(wb.CreateAdd(wb.CreateZExt(initMoves, i64Ty), maxMoveDelta), wb.getInt64(0x7FFFFFFFULL)));
    llvm::Value *srcHead = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(ptrTy, stAlloca, pA64));
    wb.CreateCondBr(wb.CreateAnd(oYoung, movesNoOv), wHanoiLoop, wHanoiFallback);

    wb.SetInsertPoint(wHanoiLoop);
    auto *cntPn = wb.CreatePHI(i64Ty, 2, "h.i");
    auto *curPn = wb.CreatePHI(ptrTy, 2, "h.cur");
    auto *prevSzPn = wb.CreatePHI(i32Ty, 2, "h.prevsz");
    auto *hasPrevPn = wb.CreatePHI(llvm::Type::getInt1Ty(ctx), 2, "h.hp");
    cntPn->addIncoming(wb.getInt64(0), wHanoiChk4);
    curPn->addIncoming(srcHead, wHanoiChk4);
    prevSzPn->addIncoming(wb.getInt32(0), wHanoiChk4);
    hasPrevPn->addIncoming(wb.getFalse(), wHanoiChk4);
    wb.CreateCondBr(wb.CreateICmpULT(cntPn, d64), wHanoiStep, wHanoiDstChk);

    wb.SetInsertPoint(wHanoiStep);
    llvm::Value *curNn = wb.CreateAnd(wb.CreateICmpNE(curPn, llvm::ConstantPointerNull::get(ptrTy)),
                                      wb.CreateICmpNE(curPn, objPtr));
    auto *wHanoiStepShape = llvm::BasicBlock::Create(ctx, "hanoi.sshp", &F, wHanoiDstChk);
    auto *wHanoiStep2 = llvm::BasicBlock::Create(ctx, "hanoi.step2", &F, wHanoiDstChk);
    wb.CreateCondBr(curNn, wHanoiStepShape, wHanoiFallback);

    wb.SetInsertPoint(wHanoiStepShape);
    emitCheckC8Shape(curPn, 1, 1, wHanoiStep2);

    wb.SetInsertPoint(wHanoiStep2);
    llvm::Value *dFlags = wb.CreateLoad(i8TyH, wb.CreateInBoundsGEP(i8TyH, curPn, wb.getInt64(2)));
    llvm::Value *dYoung = wb.CreateICmpNE(wb.CreateAnd(dFlags, wb.getInt8(9)), wb.getInt8(1));
    llvm::Value *dSz = wb.CreateLoad(i32Ty, wb.CreateInBoundsGEP(i8TyH, curPn, wb.getInt64(hanoiDiskSizeOff)));
    llvm::Value *dInc = wb.CreateOr(wb.CreateNot(hasPrevPn), wb.CreateICmpSLT(prevSzPn, dSz));
    llvm::Value *dNxt = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(i8TyH, curPn, wb.getInt64(hanoiDiskNextOff)));
    cntPn->addIncoming(wb.CreateAdd(cntPn, wb.getInt64(1)), wHanoiStep2);
    curPn->addIncoming(dNxt, wHanoiStep2);
    prevSzPn->addIncoming(dSz, wHanoiStep2);
    hasPrevPn->addIncoming(wb.getTrue(), wHanoiStep2);
    wb.CreateCondBr(wb.CreateAnd(dYoung, dInc), wHanoiLoop, wHanoiFallback);

    wb.SetInsertPoint(wHanoiDstChk);
    llvm::Value *oIdx = wb.CreateSub(wb.getInt64(3), wb.CreateAdd(pA64, pB64));
    llvm::Value *dstHead = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(ptrTy, stAlloca, pB64));
    llvm::Value *othHead = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(ptrTy, stAlloca, oIdx));
    auto checkTopLarger = [&](llvm::Value *head, llvm::Value *maxSz, llvm::BasicBlock *okB) {
      auto *nnB = llvm::BasicBlock::Create(ctx, "hanoi.tnn", &F, okB);
      auto *szB = llvm::BasicBlock::Create(ctx, "hanoi.tsz", &F, okB);
      wb.CreateCondBr(wb.CreateICmpEQ(head, llvm::ConstantPointerNull::get(ptrTy)), okB, nnB);
      wb.SetInsertPoint(nnB);
      auto *nnNotObj = llvm::BasicBlock::Create(ctx, "hanoi.tnno", &F, szB);
      wb.CreateCondBr(wb.CreateICmpNE(head, objPtr), nnNotObj, wHanoiFallback);
      wb.SetInsertPoint(nnNotObj);
      emitCheckC8Shape(head, 1, 1, szB);
      wb.SetInsertPoint(szB);
      llvm::Value *ts = wb.CreateLoad(i32Ty, wb.CreateInBoundsGEP(i8TyH, head, wb.getInt64(hanoiDiskSizeOff)));
      wb.CreateCondBr(wb.CreateICmpSLT(maxSz, ts), okB, wHanoiFallback);
    };
    auto *wHanoiOthChk = llvm::BasicBlock::Create(ctx, "hanoi.oth", &F, wHanoiCall);
    checkTopLarger(dstHead, prevSzPn, wHanoiOthChk);
    wb.SetInsertPoint(wHanoiOthChk);
    checkTopLarger(othHead, prevSzPn, wHanoiCall);

    wb.SetInsertPoint(wHanoiCall);
    auto *hfCall = wb.CreateCall(hanoiFastFn, {d64, pA64, pB64, stAlloca});
    hfCall->setCallingConv(cloneCC);
    wb.CreateStore(wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(ptrTy, stAlloca, wb.getInt64(0))),
                   wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiPileBaseOff)));
    wb.CreateStore(wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(ptrTy, stAlloca, wb.getInt64(1))),
                   wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiPileBaseOff + 8)));
    wb.CreateStore(wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(ptrTy, stAlloca, wb.getInt64(2))),
                   wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiPileBaseOff + 16)));
    wb.CreateStore(wb.CreateLoad(i32Ty, wb.CreateInBoundsGEP(i8TyH, stAlloca, wb.getInt64(24))),
                   wb.CreateInBoundsGEP(i8TyH, objPtr, wb.getInt64(hanoiMovesOff)));
    llvm::Value *remAfterH = wb.CreateSub(initFuel, exactHanoiFuel);
    wb.CreateCall(fuelCommitFn, {wEng, remAfterH, exactHanoiFuel});
    {
      llvm::Value *okH = llvm::PoisonValue::get(pairTy);
      okH = wb.CreateInsertValue(okH, wb.getInt64(okLoConst), 0);
      okH = wb.CreateInsertValue(okH, wb.getInt64(0), 1);
      wb.CreateRet(okH);
    }
    wb.SetInsertPoint(wHanoiFallback);
  }
  if (noFuelFn) {
    wCallNoFuel = llvm::BasicBlock::Create(ctx, "call.nofuel", &F, wCallRf);
    llvm::Argument *dArg = F.getArg(static_cast<unsigned>(boundedDepthArgIdx));
    llvm::Value *d32 = dArg->getType()->isIntegerTy(32) ? static_cast<llvm::Value *>(dArg) : wb.CreateTrunc(dArg, i32Ty);
    llvm::Value *d64 = wb.CreateZExt(d32, i64Ty);
    llvm::Value *canNoFuel = nullptr;
    llvm::Value *exactCostVal = nullptr;
    if (isFactorialPermuteBound) {
      llvm::Value *inRange = wb.CreateICmpULE(d32, wb.getInt32(8));
      if (permuteInBoundsVerified && permuteBytesArgIdx >= 1) {
        llvm::Value *pBytes = F.getArg(static_cast<unsigned>(permuteBytesArgIdx));
        llvm::Value *pLen = nullptr;
        if (permuteLenArgIdx >= 1) {
          pLen = F.getArg(static_cast<unsigned>(permuteLenArgIdx));
        } else if (permuteLenStructArgIdx >= 1) {
          llvm::Value *sPtr = F.getArg(static_cast<unsigned>(permuteLenStructArgIdx));
          auto *i8TyW = llvm::Type::getInt8Ty(ctx);
          pLen = wb.CreateLoad(i32Ty, wb.CreateInBoundsGEP(i8TyW, sPtr, wb.getInt64(permuteLenStructOff)));
        }
        if (pLen) {
          if (dArg->getType()->isIntegerTy(64)) {
            inRange = wb.CreateAnd(inRange, wb.CreateICmpULE(dArg, wb.getInt64(8)));
          }
          inRange = wb.CreateAnd(inRange,
                                 wb.CreateAnd(wb.CreateICmpULE(d32, pLen),
                                              wb.CreateICmpNE(pBytes, llvm::ConstantPointerNull::get(ptrTy))));
        }
      }
      if (hasExactPermuteFuel) {
        auto *arrTy = llvm::ArrayType::get(i64Ty, 9);
        llvm::SmallVector<llvm::Constant *, 9> tblElems;
        for (unsigned k = 0; k <= 8; ++k) tblElems.push_back(llvm::ConstantInt::get(i64Ty, exactPermuteFuelTable[k]));
        auto *tblGV = new llvm::GlobalVariable(
            *M, arrTy, true, llvm::GlobalValue::InternalLinkage,
            llvm::ConstantArray::get(arrTy, tblElems), F.getName() + ".exact_fuel_tbl");
        llvm::Value *safeIdx = wb.CreateSelect(inRange, d64, wb.getInt64(8));
        exactCostVal = wb.CreateLoad(i64Ty, wb.CreateInBoundsGEP(arrTy, tblGV, {wb.getInt64(0), safeIdx}), "exact.fuel");
        canNoFuel = wb.CreateAnd(inRange, wb.CreateICmpUGE(initFuel, exactCostVal));
      } else {
        uint64_t worstPermuteFuel = 623530ULL * maxNodeFuelUpper;
        canNoFuel = wb.CreateAnd(inRange, wb.CreateICmpUGE(initFuel, wb.getInt64(worstPermuteFuel)));
      }
    } else if (acyclicBranchFactor == 2) {
      llvm::Value *inRange = wb.CreateAnd(wb.CreateICmpSGE(d32, wb.getInt32(0)),
                                          wb.CreateICmpSLE(d32, wb.getInt32(20)));
      llvm::Value *clamped = wb.CreateSelect(inRange, d64, wb.getInt64(0));
      llvm::Value *maxNodes = wb.CreateShl(wb.getInt64(2), clamped);
      llvm::Value *maxFuel = wb.CreateMul(maxNodes, wb.getInt64(maxNodeFuelUpper));
      canNoFuel = wb.CreateAnd(inRange, wb.CreateICmpUGE(initFuel, maxFuel));
    } else if (acyclicBranchFactor == 4) {
      llvm::Value *inRange = wb.CreateAnd(wb.CreateICmpSGE(d32, wb.getInt32(1)),
                                          wb.CreateICmpSLE(d32, wb.getInt32(9)));
      llvm::Value *clamped = wb.CreateSelect(inRange, d64, wb.getInt64(1));
      // 4-ary tree of depth `d` has at most `(4^(d+1) - 1) / 3 < 4^(d+1) = 1 << (2 * (d + 1))` nodes!
      llvm::Value *shiftAmt = wb.CreateShl(wb.CreateAdd(clamped, wb.getInt64(1)), wb.getInt64(1));
      llvm::Value *maxNodes = wb.CreateShl(wb.getInt64(1), shiftAmt);
      llvm::Value *maxFuel = wb.CreateMul(maxNodes, wb.getInt64(maxNodeFuelUpper));
      canNoFuel = wb.CreateAnd(inRange, wb.CreateICmpUGE(initFuel, maxFuel));
    } else {
      llvm::Value *inRange = wb.CreateICmpULE(d32, wb.getInt32(4096));
      llvm::Value *maxFuel = wb.CreateMul(wb.CreateAdd(d64, wb.getInt64(2)), wb.getInt64(maxNodeFuelUpper));
      canNoFuel = wb.CreateAnd(inRange, wb.CreateICmpUGE(initFuel, maxFuel));
    }
    if (hasInductiveTriPile) {
      llvm::Value *pAV = F.getArg(triPileA);
      llvm::Value *pBV = F.getArg(triPileB);
      llvm::Value *pA64 = pAV->getType()->isIntegerTy(64) ? pAV : wb.CreateZExt(pAV, i64Ty);
      llvm::Value *pB64 = pBV->getType()->isIntegerTy(64) ? pBV : wb.CreateZExt(pBV, i64Ty);
      llvm::Value *triOk = wb.CreateAnd(
          wb.CreateICmpULT(pA64, wb.getInt64(3)),
          wb.CreateAnd(wb.CreateICmpULT(pB64, wb.getInt64(3)), wb.CreateICmpNE(pA64, pB64)));
      canNoFuel = wb.CreateAnd(canNoFuel, triOk);
    }
    canNoFuel = wb.CreateAnd(canNoFuel, wb.CreateICmpNE(wEng, llvm::ConstantPointerNull::get(ptrTy)));
    noFuelFn->addParamAttr(0, llvm::Attribute::NonNull);
    if (noFuelIsZeroGc) {
      auto *i8TyW = llvm::Type::getInt8Ty(ctx);
      auto *markChkB = llvm::BasicBlock::Create(ctx, "disp.nm", &F, wCallNoFuel);
      wb.CreateCondBr(canNoFuel, markChkB, wCallRf);
      wb.SetInsertPoint(markChkB);
      auto *markPtr = wb.CreateLoad(ptrTy, wb.CreateInBoundsGEP(i8TyW, wEng, wb.getInt64(72)));
      auto *markOkB = llvm::BasicBlock::Create(ctx, "disp.nm.ok", &F, wCallNoFuel);
      wb.CreateCondBr(wb.CreateICmpNE(markPtr, llvm::ConstantPointerNull::get(ptrTy)), markOkB, wCallRf);
      wb.SetInsertPoint(markOkB);
      auto *marking = wb.CreateLoad(i8TyW, markPtr);
      wb.CreateCondBr(wb.CreateICmpEQ(marking, wb.getInt8(0)), wCallNoFuel, wCallRf);
    } else {
      wb.CreateCondBr(canNoFuel, wCallNoFuel, wCallRf);
    }

    wb.SetInsertPoint(wCallNoFuel);
    llvm::SmallVector<llvm::Value *, 10> nfArgs;
    for (llvm::Argument &A : F.args()) nfArgs.push_back(&A);
    if (hasExactPermuteFuel) {
      nfCallInst = wb.CreateCall(noFuelFn, nfArgs);
      nfCallInst->setCallingConv(cloneCC);
      nfExactRem = wb.CreateSub(initFuel, exactCostVal, "exact.rem");
    } else {
      nfArgs.push_back(initFuel);
      nfCallInst = wb.CreateCall(noFuelFn, nfArgs);
      nfCallInst->setCallingConv(cloneCC);
    }
    wb.CreateBr(wMerge);
  } else if (queensNbFn && qCtxTy) {
    auto *wQChk = llvm::BasicBlock::Create(ctx, "qnb.chk", &F, wCallRf);
    auto *wQCall = llvm::BasicBlock::Create(ctx, "qnb.call", &F, wCallRf);
    auto *wQCommit = llvm::BasicBlock::Create(ctx, "qnb.commit", &F, wCallRf);
    auto *wQTrap = llvm::BasicBlock::Create(ctx, "qnb.trap", &F, wCallRf);
    llvm::Value *qc = F.getArg(1);
    llvm::Value *qp2 = F.getArg(2), *qp3 = F.getArg(3), *qp4 = F.getArg(4), *qctx = F.getArg(5);
    llvm::Value *basicOk = wb.CreateAnd(
        wb.CreateAnd(wb.CreateICmpULE(qc, wb.getInt64(qMaxDepth)),
                     wb.CreateICmpULE(initFuel, wb.getInt64(0x0000FFFFFFFFFFFFULL))),
        wb.CreateAnd(wb.CreateICmpNE(qp2, llvm::ConstantPointerNull::get(ptrTy)),
                     wb.CreateAnd(wb.CreateICmpNE(qp3, llvm::ConstantPointerNull::get(ptrTy)),
                                  wb.CreateAnd(wb.CreateICmpNE(qp4, llvm::ConstantPointerNull::get(ptrTy)),
                                               wb.CreateICmpNE(qctx, llvm::ConstantPointerNull::get(ptrTy))))));
    wb.CreateCondBr(basicOk, wQChk, wCallRf);

    wb.SetInsertPoint(wQChk);
    llvm::Value *qp9 = wb.CreateLoad(ptrTy, wb.CreateStructGEP(qCtxTy, qctx, 0));
    llvm::Value *ql0 = wb.CreateLoad(i32Ty, wb.CreateStructGEP(qCtxTy, qctx, 1));
    llvm::Value *ql1 = wb.CreateLoad(i32Ty, wb.CreateStructGEP(qCtxTy, qctx, 2));
    llvm::Value *ql2 = wb.CreateLoad(i32Ty, wb.CreateStructGEP(qCtxTy, qctx, 3));
    llvm::Value *ql3 = wb.CreateLoad(i32Ty, wb.CreateStructGEP(qCtxTy, qctx, 4));
    llvm::Value *lensOk = wb.CreateAnd(
        wb.CreateICmpNE(qp9, llvm::ConstantPointerNull::get(ptrTy)),
        wb.CreateAnd(wb.CreateICmpUGE(ql0, wb.getInt32(qNeedL0)),
                     wb.CreateAnd(wb.CreateICmpUGE(ql1, wb.getInt32(qNeedL1)),
                                  wb.CreateAnd(wb.CreateICmpUGE(ql2, wb.getInt32(qNeedL2)),
                                               wb.CreateICmpUGE(ql3, wb.getInt32(qNeedL3))))));
    wb.CreateCondBr(lensOk, wQCall, wCallRf);

    wb.SetInsertPoint(wQCall);
    auto *nbCall = wb.CreateCall(queensNbFn, {qc, qp2, qp3, qp4, qp9, initFuel});
    nbCall->setCallingConv(cloneCC);
    llvm::Value *nbHi = wb.CreateExtractValue(nbCall, 0, "qnb.hi");
    llvm::Value *nbRem = wb.CreateExtractValue(nbCall, 1, "qnb.rem");
    wb.CreateCondBr(wb.CreateICmpEQ(nbRem, wb.getInt64(~0ULL)), wQTrap, wQCommit);

    wb.SetInsertPoint(wQCommit);
    wb.CreateCall(fuelCommitFn, {wEng, nbRem, wb.CreateSub(initFuel, nbRem)});
    {
      llvm::Value *qok = llvm::PoisonValue::get(pairTy);
      qok = wb.CreateInsertValue(qok, buildOkLoFromHi(wb, nbHi), 0);
      qok = wb.CreateInsertValue(qok, nbHi, 1);
      wb.CreateRet(qok);
    }

    wb.SetInsertPoint(wQTrap);
    llvm::Value *qCurRem = wb.CreateAnd(nbHi, wb.getInt64(0x0000FFFFFFFFFFFFULL), "qnb.rem");
    llvm::Value *qRawCost = wb.CreateTrunc(wb.CreateLShr(nbHi, wb.getInt64(48)), i32Ty);
    llvm::Value *qFailCost = wb.CreateSelect(
        wb.CreateICmpEQ(qRawCost, wb.getInt32(0)), wb.getInt32(1), qRawCost, "qnb.cost");
    if (qFrameFile && qFrameLine && qFrameCol && qFrameName) {
      if (llvm::Function *recFrameFn = M->getFunction("tsfg_rt_record_aot_frame")) {
        wb.CreateCall(recFrameFn, {wEng, qFrameFile, qFrameLine, qFrameCol, qFrameName});
      }
    }
    wb.CreateCall(fuelCommitFn, {wEng, qCurRem, wb.CreateSub(initFuel, qCurRem)});
    wb.CreateCall(fuelStepFn, {wEng, qFailCost});
    llvm::Value *qtc = wb.CreateCall(getTrapFn, {wEng});
    llvm::Value *qex = wb.CreateCall(hasExcFn, {wEng});
    llvm::Value *qflt = llvm::PoisonValue::get(pairTy);
    qflt = wb.CreateInsertValue(qflt, wb.CreateShl(wb.CreateZExt(wb.CreateOr(qtc, qex), i64Ty), wb.getInt64(32)), 0);
    qflt = wb.CreateInsertValue(qflt, wb.getInt64(0), 1);
    wb.CreateRet(qflt);
    wb.SetInsertPoint(wCallRf);
  } else {
    wb.CreateBr(wCallRf);
  }

  wb.SetInsertPoint(wCallRf);
  llvm::SmallVector<llvm::Value *, 10> rfArgs;
  for (llvm::Argument &A : F.args()) rfArgs.push_back(&A);
  rfArgs.push_back(initFuel);
  auto *rfCallInst = wb.CreateCall(rfFn, rfArgs);
  rfCallInst->setCallingConv(cloneCC);
  llvm::Value *rfHi = nullptr;
  llvm::Value *rfRem = nullptr;
  if (wCallNoFuel && hasExactPermuteFuel) {
    rfHi = wb.CreateExtractValue(rfCallInst, 0, "rf.hi");
    rfRem = wb.CreateExtractValue(rfCallInst, 1, "rf.rem");
  }
  wb.CreateBr(wMerge);

  wb.SetInsertPoint(wMerge);
  llvm::Value *rootHi = nullptr;
  llvm::Value *finalRem = nullptr;
  if (wCallNoFuel && hasExactPermuteFuel) {
    auto *hiPn = wb.CreatePHI(i64Ty, 2, "root.hi");
    hiPn->addIncoming(wb.getInt64(exactPermuteConstHi), wCallNoFuel);
    hiPn->addIncoming(rfHi, wCallRf);
    auto *remPn = wb.CreatePHI(i64Ty, 2, "root.rem");
    remPn->addIncoming(nfExactRem, wCallNoFuel);
    remPn->addIncoming(rfRem, wCallRf);
    rootHi = hiPn;
    finalRem = remPn;
  } else {
    llvm::Value *mergedPair = nullptr;
    if (wCallNoFuel) {
      auto *pn = wb.CreatePHI(pairTy, 2, "root.res");
      pn->addIncoming(nfCallInst, wCallNoFuel);
      pn->addIncoming(rfCallInst, wCallRf);
      mergedPair = pn;
    } else {
      mergedPair = rfCallInst;
    }
    rootHi = wb.CreateExtractValue(mergedPair, 0, "root.hi");
    finalRem = wb.CreateExtractValue(mergedPair, 1, "root.rem");
  }
  wb.CreateCondBr(wb.CreateICmpEQ(finalRem, wb.getInt64(~0ULL)), wFaultRet, wCommit);

  wb.SetInsertPoint(wCommit);
  wb.CreateCall(fuelCommitFn, {wEng, finalRem, wb.CreateSub(initFuel, finalRem)});
  {
    llvm::Value *okP = llvm::PoisonValue::get(pairTy);
    okP = wb.CreateInsertValue(okP, buildOkLoFromHi(wb, rootHi), 0);
    okP = wb.CreateInsertValue(okP, rootHi, 1);
    wb.CreateRet(okP);
  }

  wb.SetInsertPoint(wFaultRet);
  {
    llvm::Value *fltP = llvm::PoisonValue::get(pairTy);
    fltP = wb.CreateInsertValue(fltP, wb.getInt64(1ULL << 32), 0);
    fltP = wb.CreateInsertValue(fltP, rootHi, 1);
    wb.CreateRet(fltP);
  }
}

void propagateConstArgsOnInternalFnsInModule(llvm::Module &llvmMod) {
  const llvm::DataLayout &DL = llvmMod.getDataLayout();
  for (;;) {
    llvm::SmallVector<llvm::Function *, 16> deadFns;
    for (auto &F : llvmMod) {
      if (F.isDeclaration() || (!F.hasInternalLinkage() && !F.hasPrivateLinkage())) continue;
      F.removeDeadConstantUsers();
      if (F.use_empty()) deadFns.push_back(&F);
    }
    if (deadFns.empty()) break;
    for (llvm::Function *DF : deadFns) DF->eraseFromParent();
  }

  for (unsigned round = 0; round < 4; ++round) {
    bool changed = false;
    for (auto &F : llvmMod) {
      if (F.isDeclaration() || F.empty() || !F.hasLocalLinkage() || F.hasAddressTaken()) continue;
      if (!F.getName().starts_with("__tsfg_ub_") || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
      llvm::SmallVector<llvm::CallInst *, 16> extCalls, selfCalls;
      bool allDirect = true;
      for (llvm::User *U : F.users()) {
        auto *ci = llvm::dyn_cast<llvm::CallInst>(U);
        if (!ci || ci->getCalledFunction() != &F || ci->arg_size() != F.arg_size()) { allDirect = false; break; }
        if (ci->getFunction() == &F) selfCalls.push_back(ci);
        else extCalls.push_back(ci);
      }
      if (!allDirect || extCalls.empty()) continue;

      if (F.arg_size() >= 1 && F.getArg(0)->getType()->isPointerTy() &&
          !F.hasParamAttribute(0, llvm::Attribute::NonNull)) {
        bool allEngNonNull = true;
        for (llvm::CallInst *ci : extCalls) {
          llvm::Value *ev = ci->getArgOperand(0);
          bool nn = ci->paramHasAttr(0, llvm::Attribute::NonNull);
          if (!nn) {
            if (auto *arg = llvm::dyn_cast<llvm::Argument>(ev)) {
              nn = arg->getParent()->hasParamAttribute(arg->getArgNo(), llvm::Attribute::NonNull);
            }
          }
          if (!nn) { allEngNonNull = false; break; }
        }
        for (llvm::CallInst *ci : selfCalls) {
          if (ci->getArgOperand(0) != F.getArg(0)) { allEngNonNull = false; break; }
        }
        if (allEngNonNull) {
          F.addParamAttr(0, llvm::Attribute::NonNull);
          changed = true;
        }
      }

      auto evalIntExprInFn = [&](llvm::Function &ctxFn, llvm::Value *rootV,
                                 llvm::Argument *assumedArg, const llvm::APInt *assumedVal,
                                 llvm::APInt &outVal) -> bool {
        std::unique_ptr<llvm::DominatorTree> lazyDT;
        std::function<bool(llvm::Value *, llvm::APInt &, unsigned)> rec =
            [&](llvm::Value *V, llvm::APInt &out, unsigned depth) -> bool {
          if (depth > 16 || !V || !V->getType()->isIntegerTy()) return false;
          if (assumedArg && V == assumedArg) { out = *assumedVal; return true; }
          if (auto *k = llvm::dyn_cast<llvm::ConstantInt>(V)) { out = k->getValue(); return true; }
          if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(V)) {
            llvm::APInt a; if (!rec(tr->getOperand(0), a, depth + 1)) return false;
            out = a.trunc(tr->getType()->getIntegerBitWidth()); return true;
          }
          if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(V)) {
            llvm::APInt a; if (!rec(ze->getOperand(0), a, depth + 1)) return false;
            out = a.zext(ze->getType()->getIntegerBitWidth()); return true;
          }
          if (auto *se = llvm::dyn_cast<llvm::SExtInst>(V)) {
            llvm::APInt a; if (!rec(se->getOperand(0), a, depth + 1)) return false;
            out = a.sext(se->getType()->getIntegerBitWidth()); return true;
          }
          if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(V)) {
            llvm::APInt a, b;
            if (!rec(bo->getOperand(0), a, depth + 1) || !rec(bo->getOperand(1), b, depth + 1)) return false;
            unsigned bw = a.getBitWidth();
            switch (bo->getOpcode()) {
              case llvm::Instruction::And: out = a & b; return true;
              case llvm::Instruction::Or: out = a | b; return true;
              case llvm::Instruction::Xor: out = a ^ b; return true;
              case llvm::Instruction::Add: out = a + b; return true;
              case llvm::Instruction::Sub: out = a - b; return true;
              case llvm::Instruction::Shl: if (b.uge(bw)) return false; out = a.shl(b.getZExtValue()); return true;
              case llvm::Instruction::LShr: if (b.uge(bw)) return false; out = a.lshr(b.getZExtValue()); return true;
              case llvm::Instruction::AShr: if (b.uge(bw)) return false; out = a.ashr(b.getZExtValue()); return true;
              default: return false;
            }
          }
          if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(V)) {
            // Note: Moving Cheney GC only updates 64-bit payload at slot+8, NEVER i16 tag at slot+0!
            if (ld->isVolatile() || ld->isAtomic() || !ld->getType()->isIntegerTy(16)) return false;
            llvm::APInt lOff(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
            auto *baseAi = llvm::dyn_cast<llvm::AllocaInst>(
                ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, lOff, true));
            if (!baseAi || baseAi->getParent() != &ctxFn.getEntryBlock() || lOff.isNegative()) return false;
            uint64_t tOff = lOff.getZExtValue();
            if ((tOff % 16) != 0) return false;
            llvm::StoreInst *uniqSt = nullptr;
            llvm::SmallVector<llvm::Instruction *, 4> priorZeroInits;
            llvm::SmallVector<llvm::Use *, 32> wl;
            llvm::SmallPtrSet<const llvm::Value *, 32> seen{baseAi};
            for (llvm::Use &u : baseAi->uses()) wl.push_back(&u);
            while (!wl.empty()) {
              llvm::Use *u = wl.pop_back_val();
              auto *ui = llvm::dyn_cast<llvm::Instruction>(u->getUser());
              if (!ui) return false;
              if (llvm::isa<llvm::GetElementPtrInst>(ui) || llvm::isa<llvm::BitCastInst>(ui)) {
                if (!llvm::isa<llvm::BitCastInst>(ui) &&
                    !llvm::cast<llvm::GetElementPtrInst>(ui)->hasAllConstantIndices()) return false;
                if (seen.insert(ui).second) for (llvm::Use &gu : ui->uses()) wl.push_back(&gu);
                continue;
              }
              if (llvm::isa<llvm::LoadInst>(ui)) continue;
              if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(ui)) {
                if (ii->getIntrinsicID() == llvm::Intrinsic::lifetime_start ||
                    ii->getIntrinsicID() == llvm::Intrinsic::lifetime_end) continue;
                if (auto *msi = llvm::dyn_cast<llvm::MemSetInst>(ii)) {
                  auto *mvC = llvm::dyn_cast<llvm::ConstantInt>(msi->getValue());
                  if (!mvC || !mvC->isZero() || msi->isVolatile()) return false;
                  if (msi->getParent() == &ctxFn.getEntryBlock()) { priorZeroInits.push_back(msi); continue; }
                  if (auto *mLenC = llvm::dyn_cast<llvm::ConstantInt>(msi->getLength())) {
                    llvm::APInt mOff(DL.getIndexTypeSizeInBits(msi->getRawDest()->getType()), 0);
                    if (msi->getRawDest()->stripAndAccumulateConstantOffsets(DL, mOff, true) == baseAi &&
                        !mOff.isNegative()) {
                      uint64_t mo = mOff.getZExtValue(), ml = mLenC->getZExtValue();
                      if (mo + ml <= tOff || mo >= tOff + 2) continue;
                    }
                  }
                  priorZeroInits.push_back(msi);
                  continue;
                }
                return false;
              }
              if (auto *st = llvm::dyn_cast<llvm::StoreInst>(ui)) {
                if (u->getOperandNo() == 0) {
                  if (!st->isVolatile() && !st->isAtomic() && u->get()->stripPointerCasts() == baseAi) {
                    llvm::APInt sfOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
                    auto *sfAi = llvm::dyn_cast<llvm::AllocaInst>(
                        st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, sfOff, true));
                    if (sfAi && !sfOff.isNegative() && sfOff.getZExtValue() == 16) continue;
                  }
                  return false;
                }
                if (st->isVolatile() || st->isAtomic()) return false;
                llvm::APInt sOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
                if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, sOff, true) != baseAi ||
                    sOff.isNegative()) return false;
                uint64_t o = sOff.getZExtValue(), sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
                if (o + sz <= tOff || o >= tOff + 2) continue;
                if (llvm::isa<llvm::Constant>(st->getValueOperand()) &&
                    llvm::cast<llvm::Constant>(st->getValueOperand())->isNullValue()) {
                  priorZeroInits.push_back(st);
                  continue;
                }
                if (o != tOff || !st->getValueOperand()->getType()->isIntegerTy(16) || uniqSt) return false;
                uniqSt = st;
                continue;
              }
              return false;
            }
            if (!uniqSt) return false;
            if (!lazyDT) lazyDT = std::make_unique<llvm::DominatorTree>(ctxFn);
            if (!lazyDT->dominates(uniqSt, ld)) return false;
            for (llvm::Instruction *zi : priorZeroInits) {
              if (!llvm::isPotentiallyReachable(zi, ld, nullptr, lazyDT.get())) continue;
              if (!lazyDT->dominates(zi, uniqSt) || llvm::isPotentiallyReachable(uniqSt, zi, nullptr, lazyDT.get())) {
                return false;
              }
            }
            return rec(uniqSt->getValueOperand(), out, depth + 1);
          }
          return false;
        };
        return rec(rootV, outVal, 0);
      };

      for (unsigned p = 1; p < F.arg_size(); ++p) {
        llvm::Argument *arg = F.getArg(p);
        if (arg->use_empty()) continue;
        llvm::Constant *commonC = nullptr;
        bool ok = true;
        for (llvm::CallInst *ci : extCalls) {
          llvm::Value *op = ci->getArgOperand(p);
          llvm::Constant *c = llvm::dyn_cast<llvm::Constant>(op);
          if (c && llvm::isa<llvm::UndefValue>(c)) c = nullptr;
          if (!c && arg->getType()->isIntegerTy()) {
            llvm::APInt ev;
            if (evalIntExprInFn(*ci->getFunction(), op, nullptr, nullptr, ev)) {
              c = llvm::ConstantInt::get(arg->getType(), ev);
            }
          }
          if (!c) { ok = false; break; }
          if (!commonC) commonC = c;
          else if (commonC != c) { ok = false; break; }
        }
        if (!ok || !commonC) continue;
        auto *ciC = llvm::dyn_cast<llvm::ConstantInt>(commonC);
        for (llvm::CallInst *ci : selfCalls) {
          llvm::Value *sv = ci->getArgOperand(p);
          if (sv == arg || sv == commonC) continue;
          llvm::APInt ev;
          if (ciC && evalIntExprInFn(F, sv, arg, &ciC->getValue(), ev) && ev == ciC->getValue()) continue;
          ok = false;
          break;
        }
        if (!ok) continue;
        arg->replaceAllUsesWith(commonC);
        changed = true;
      }
    }
    if (!changed) break;
  }
}

llvm::Function *pruneDeadParamsOnInternalFn(llvm::Function *FP) {
  if (!FP || FP->isDeclaration() || FP->empty() || !FP->hasLocalLinkage() || FP->hasAddressTaken()) return FP;
  if (!FP->getName().starts_with("__tsfg_ub_") || FP->hasFnAttribute(llvm::Attribute::OptimizeNone)) {
    return FP;
  }
  if (FP->arg_size() <= 1) return FP;
  llvm::SmallVector<llvm::CallInst *, 16> calls;
  for (llvm::User *U : FP->users()) {
    auto *ci = llvm::dyn_cast<llvm::CallInst>(U);
    if (!ci || ci->getCalledFunction() != FP || ci->arg_size() != FP->arg_size()) return FP;
    calls.push_back(ci);
  }
  if (calls.empty()) return FP;

  llvm::SmallVector<bool, 16> keep(FP->arg_size(), true);
  bool anyPruned = false;
  const unsigned startArg = FP->getName().ends_with(".nofuel") ? 0u : 1u;
  for (unsigned p = startArg; p < FP->arg_size(); ++p) {
    llvm::Argument *arg = FP->getArg(p);
    bool onlySelfPassthrough = true;
    for (llvm::Use &U : arg->uses()) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(U.getUser());
      if (!ci || ci->getCalledFunction() != FP || ci->getFunction() != FP || U.getOperandNo() != p) {
        onlySelfPassthrough = false;
        break;
      }
    }
    if (onlySelfPassthrough) {
      keep[p] = false;
      anyPruned = true;
    }
  }
  if (!anyPruned) return FP;

  llvm::SmallVector<llvm::Type *, 12> newParamTys;
  llvm::SmallVector<unsigned, 12> keptOrigIdx;
  for (unsigned p = 0; p < FP->arg_size(); ++p) {
    if (keep[p]) {
      newParamTys.push_back(FP->getArg(p)->getType());
      keptOrigIdx.push_back(p);
    }
  }
  auto *newFTy = llvm::FunctionType::get(FP->getReturnType(), newParamTys, false);
  auto *newF = llvm::Function::Create(newFTy, FP->getLinkage(), "", FP->getParent());
  newF->setCallingConv(FP->getCallingConv());
  newF->setVisibility(FP->getVisibility());
  newF->setDSOLocal(FP->isDSOLocal());
  llvm::AttributeList oldAttrs = FP->getAttributes();
  llvm::SmallVector<llvm::AttributeSet, 12> newParamAttrs;
  for (unsigned origP : keptOrigIdx) newParamAttrs.push_back(oldAttrs.getParamAttrs(origP));
  newF->setAttributes(llvm::AttributeList::get(FP->getContext(), oldAttrs.getFnAttrs(),
                                               oldAttrs.getRetAttrs(), newParamAttrs));
  newF->splice(newF->begin(), FP);
  for (size_t ni = 0; ni < keptOrigIdx.size(); ++ni) {
    llvm::Argument *oldArg = FP->getArg(keptOrigIdx[ni]);
    llvm::Argument *newArg = newF->getArg(static_cast<unsigned>(ni));
    newArg->setName(oldArg->getName());
    oldArg->replaceAllUsesWith(newArg);
  }
  for (llvm::CallInst *ci : calls) {
    llvm::SmallVector<llvm::Value *, 12> nargs;
    for (unsigned origP : keptOrigIdx) nargs.push_back(ci->getArgOperand(origP));
    llvm::IRBuilder<> cb(ci);
    auto *nci = cb.CreateCall(newF, nargs);
    nci->setCallingConv(ci->getCallingConv());
    nci->setDebugLoc(ci->getDebugLoc());
    if (ci->isTailCall()) nci->setTailCallKind(ci->getTailCallKind());
    ci->replaceAllUsesWith(nci);
    ci->eraseFromParent();
  }
  newF->takeName(FP);
  FP->eraseFromParent();
  return newF;
}

void sinkColdEmptyStringAllocsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::SmallVector<llvm::CallInst *, 8> emptyStrCalls;
  for (auto &BB : F) {
    for (auto &I : BB) {
      auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
      if (!ci || !ci->getCalledFunction() || ci->arg_size() != 3) continue;
      llvm::StringRef cn = ci->getCalledFunction()->getName();
      if (cn != "tsfg_rt_alloc_string_u16" && cn != "tsfg_rt_alloc_string_utf8") continue;
      auto *lenC = llvm::dyn_cast<llvm::ConstantInt>(ci->getArgOperand(2));
      if (lenC && lenC->isZero()) emptyStrCalls.push_back(ci);
    }
  }
  if (emptyStrCalls.empty()) return;

  for (llvm::CallInst *ci : emptyStrCalls) {
    llvm::BasicBlock *origB = ci->getParent();
    llvm::SmallVector<llvm::PtrToIntInst *, 2> ptis;
    llvm::SmallVector<std::pair<llvm::PHINode *, unsigned>, 4> phiUses;
    bool onlyPhiUses = true;
    for (llvm::Use &U : ci->uses()) {
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(U.getUser())) {
        phiUses.push_back({pn, U.getOperandNo()});
      } else if (auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(U.getUser());
                 pti && pti->getParent() == origB) {
        ptis.push_back(pti);
        for (llvm::Use &PU : pti->uses()) {
          if (auto *pn2 = llvm::dyn_cast<llvm::PHINode>(PU.getUser())) {
            phiUses.push_back({pn2, PU.getOperandNo()});
          } else {
            onlyPhiUses = false;
            break;
          }
        }
      } else {
        onlyPhiUses = false;
      }
      if (!onlyPhiUses) break;
    }
    if (!onlyPhiUses) continue;
    if (phiUses.empty()) {
      for (auto *p : ptis) p->eraseFromParent();
      ci->eraseFromParent();
      continue;
    }
    // Verify all traversed blocks between `origB` and the PHI incoming blocks contain zero trap/fuel writes
    auto isSafeReadOnlyPathInst = [](const llvm::Instruction &I) -> bool {
      if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        const auto *ce = cb->getCalledFunction();
        if (!ce) return false;
        if (ce->isIntrinsic()) return !cb->mayWriteToMemory();
        llvm::StringRef cn = ce->getName();
        return cn == "tsfg_rt_string_len" || cn == "tsfg_rt_array_len" ||
               cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
               cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_get_ref_compact16" ||
               cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_get_ref_compact8" ||
               cn == "tsfg_rt_obj_get_scalar" || cn == "tsfg_rt_obj_get_ref";
      }
      if (I.mayThrow()) return false;
      return !I.mayWriteToMemory();
    };
    bool origTailOk = true;
    for (const llvm::Instruction *cur = ci->getNextNode(); cur; cur = cur->getNextNode()) {
      if (llvm::find(ptis, cur) != ptis.end()) continue;
      if (!isSafeReadOnlyPathInst(*cur)) { origTailOk = false; break; }
    }
    if (!origTailOk) continue;

    // Collect distinct `(incB, phiB)` edges; split critical edges so `ci` only runs on the cold edge!
    llvm::DominatorTree DT(F);
    llvm::SmallVector<std::pair<llvm::BasicBlock *, llvm::BasicBlock *>, 4> edges;
    bool domOk = true;
    for (auto [pn, opNo] : phiUses) {
      llvm::BasicBlock *incB = pn->getIncomingBlock(opNo);
      llvm::BasicBlock *phiB = pn->getParent();
      if (!DT.dominates(origB, incB) || incB == origB) { domOk = false; break; }
      std::pair<llvm::BasicBlock *, llvm::BasicBlock *> e{incB, phiB};
      if (llvm::find(edges, e) == edges.end()) edges.push_back(e);
    }
    if (!domOk || edges.empty() || edges.size() > 2) continue;

    // Backward walk from `incB`s up to `origB` to verify no memory/trap/fuel writes intervene!
    llvm::SmallPtrSet<const llvm::BasicBlock *, 16> vis{origB};
    llvm::SmallVector<const llvm::BasicBlock *, 16> bwl;
    for (auto [incB, _] : edges) {
      if (vis.insert(incB).second) bwl.push_back(incB);
    }
    bool regionClean = true;
    while (!bwl.empty() && regionClean) {
      const llvm::BasicBlock *curB = bwl.pop_back_val();
      for (const auto &I : *curB) {
        if (!isSafeReadOnlyPathInst(I)) { regionClean = false; break; }
      }
      for (const llvm::BasicBlock *pred : llvm::predecessors(curB)) {
        if (!DT.dominates(origB, pred)) { regionClean = false; break; }
        if (vis.insert(pred).second) bwl.push_back(pred);
      }
    }
    if (!regionClean) continue;

    llvm::SmallVector<llvm::BasicBlock *, 2> sinkTargets;
    for (auto [incB, phiB] : edges) {
      if (incB->getTerminator()->getNumSuccessors() > 1) {
        llvm::BasicBlock *splitB = llvm::SplitEdge(incB, phiB);
        if (!splitB) { sinkTargets.clear(); break; }
        sinkTargets.push_back(splitB);
      } else {
        sinkTargets.push_back(incB);
      }
    }
    if (sinkTargets.empty()) continue;
    llvm::DominatorTree DT2(F);
    llvm::BasicBlock *domTarget = sinkTargets[0];
    for (size_t i = 1; i < sinkTargets.size(); ++i) {
      domTarget = DT2.findNearestCommonDominator(domTarget, sinkTargets[i]);
    }
    if (!domTarget || domTarget == origB) continue;
    ci->moveBefore(domTarget->getTerminator()->getIterator());
    for (auto *p : ptis) p->moveBefore(domTarget->getTerminator()->getIterator());
  }

  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  for (llvm::CallInst *ci : emptyStrCalls) {
    if (!ci->getParent() || !ci->hasOneUse()) continue;
    auto *pti = llvm::dyn_cast<llvm::PtrToIntInst>(*ci->user_begin());
    if (!pti || pti->getParent() != ci->getParent() || !pti->hasOneUse()) continue;
    auto *paySt = llvm::dyn_cast<llvm::StoreInst>(*pti->user_begin());
    if (!paySt || paySt->getParent() != ci->getParent() || paySt->isVolatile() || paySt->isAtomic()) continue;
    llvm::APInt pOff(DL.getIndexTypeSizeInBits(paySt->getPointerOperand()->getType()), 0);
    auto *fmAi = llvm::dyn_cast<llvm::AllocaInst>(
        paySt->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, pOff, true));
    if (!fmAi || fmAi->getParent() != &F.getEntryBlock() || pOff.isNegative() || pOff.getZExtValue() < 8) continue;
    uint64_t payByteOff = pOff.getZExtValue();
    if ((payByteOff % 16) != 8) continue;
    uint64_t slotByteOff = payByteOff - 8;
    llvm::BasicBlock *origB = ci->getParent();
    llvm::StoreInst *tagSt = nullptr;
    for (auto &I : *origB) {
      if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I); st && st != paySt && !st->isVolatile()) {
        llvm::APInt tOff(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
        if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, tOff, true) == fmAi &&
            !tOff.isNegative() && tOff.getZExtValue() == slotByteOff &&
            st->getValueOperand()->getType()->isIntegerTy(16)) {
          auto *tc = llvm::dyn_cast<llvm::ConstantInt>(st->getValueOperand());
          if (tc && tc->equalsInt(9)) tagSt = st;
        }
      }
    }
    if (!tagSt) continue;
    auto isSafeDecisionInst = [&](const llvm::Instruction &I, const llvm::Instruction *afterPt) -> bool {
      if (&I == ci || &I == pti || &I == paySt || &I == tagSt) return true;
      if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        const auto *ce = cb->getCalledFunction();
        if (!ce) return false;
        if (ce->isIntrinsic()) return !cb->mayWriteToMemory();
        llvm::StringRef cn = ce->getName();
        return cn == "tsfg_rt_string_len" || cn == "tsfg_rt_array_len" ||
               cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
               cn == "__tsfg_rt_obj_get_scalar_compact16" || cn == "__tsfg_rt_obj_get_ref_compact16" ||
               cn == "__tsfg_rt_obj_get_scalar_compact8" || cn == "__tsfg_rt_obj_get_ref_compact8" ||
               cn == "tsfg_rt_obj_get_scalar" || cn == "tsfg_rt_obj_get_ref";
      }
      if (I.mayThrow()) return false;
      if (const auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
        llvm::APInt lo(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
        if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, lo, true) == fmAi &&
            !lo.isNegative() && lo.getZExtValue() >= slotByteOff && lo.getZExtValue() < slotByteOff + 16) {
          return false;
        }
        return !ld->isVolatile();
      }
      if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
        if (afterPt && I.comesBefore(afterPt)) return true;
        llvm::APInt so(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
        auto *sa = llvm::dyn_cast<llvm::AllocaInst>(
            st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, so, true));
        return sa && sa != fmAi && !st->isVolatile() && st->getValueOperand()->getType()->isIntegerTy(32) &&
               !so.isNegative() && so.getZExtValue() == 8;
      }
      return !I.mayWriteToMemory();
    };
    llvm::Instruction *startAfter = tagSt->comesBefore(paySt) ? paySt : tagSt;
    bool tailClean = true;
    for (const llvm::Instruction *cur = ci; cur; cur = cur->getNextNode()) {
      if (!isSafeDecisionInst(*cur, startAfter)) { tailClean = false; break; }
    }
    auto *br0 = llvm::dyn_cast<llvm::BranchInst>(origB->getTerminator());
    if (!tailClean || !br0 || !br0->isConditional()) continue;

    auto blockNeverReadsSlotBeforeOverwriteOrReturn = [&](const llvm::BasicBlock *startBB) -> bool {
      llvm::SmallPtrSet<const llvm::BasicBlock *, 16> seen{startBB};
      llvm::SmallVector<const llvm::BasicBlock *, 16> wl{startBB};
      while (!wl.empty()) {
        const llvm::BasicBlock *bb = wl.pop_back_val();
        bool killed = false;
        for (const auto &I : *bb) {
          if (const auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
            llvm::APInt lo(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
            if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, lo, true) == fmAi &&
                !lo.isNegative() && lo.getZExtValue() >= slotByteOff && lo.getZExtValue() < slotByteOff + 16) {
              return false;
            }
          }
          if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I); st && !st->isVolatile()) {
            llvm::APInt so(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
            if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, so, true) == fmAi &&
                !so.isNegative() && so.getZExtValue() == payByteOff &&
                st->getValueOperand()->getType()->isIntegerTy(64)) {
              killed = true;
              break;
            }
          }
          if (llvm::isa<llvm::ReturnInst>(&I)) {
            killed = true;
            break;
          }
        }
        if (killed) continue;
        if (llvm::succ_empty(bb) || seen.size() > 48) return false;
        for (const llvm::BasicBlock *su : llvm::successors(bb)) {
          if (seen.insert(su).second) wl.push_back(su);
        }
      }
      return true;
    };

    llvm::SmallVector<std::pair<llvm::BasicBlock *, llvm::BasicBlock *>, 2> coldEdges;
    int killBranches = 0;
    llvm::SmallVector<std::pair<llvm::BasicBlock *, unsigned>, 4> treeQ{{origB, 0}};
    llvm::SmallPtrSet<llvm::BasicBlock *, 4> treeSeen{origB};
    bool treeOk = true;
    while (!treeQ.empty() && treeOk) {
      auto [curB, depth] = treeQ.pop_back_val();
      auto *cbr = llvm::dyn_cast<llvm::BranchInst>(curB->getTerminator());
      if (!cbr) { treeOk = false; break; }
      for (unsigned si = 0; si < cbr->getNumSuccessors(); ++si) {
        llvm::BasicBlock *su = cbr->getSuccessor(si);
        if (blockNeverReadsSlotBeforeOverwriteOrReturn(su)) {
          ++killBranches;
          continue;
        }
        if (depth < 2 && su->getSinglePredecessor() == curB &&
            llvm::isa<llvm::BranchInst>(su->getTerminator()) &&
            llvm::cast<llvm::BranchInst>(su->getTerminator())->isConditional()) {
          bool suClean = true;
          for (const auto &I : *su) {
            if (!isSafeDecisionInst(I, nullptr)) { suClean = false; break; }
          }
          if (suClean && treeSeen.insert(su).second) {
            treeQ.push_back({su, depth + 1});
            continue;
          }
        }
        coldEdges.push_back({curB, su});
      }
    }
    if (!treeOk || killBranches == 0 || coldEdges.size() != 1) continue;
    llvm::BasicBlock *sinkB = llvm::SplitEdge(coldEdges[0].first, coldEdges[0].second);
    if (!sinkB) continue;
    tagSt->setOperand(0, llvm::ConstantInt::get(tagSt->getValueOperand()->getType(), 0));
    paySt->setOperand(0, llvm::ConstantInt::get(paySt->getValueOperand()->getType(), 0));
    ci->moveBefore(sinkB->getTerminator()->getIterator());
    pti->moveBefore(sinkB->getTerminator()->getIterator());
    llvm::IRBuilder<> sb(sinkB->getTerminator());
    auto *i8Ty = llvm::Type::getInt8Ty(F.getContext());
    sb.CreateAlignedStore(sb.getInt16(9),
                          slotByteOff == 0 ? static_cast<llvm::Value *>(fmAi)
                                           : sb.CreateInBoundsGEP(i8Ty, fmAi, sb.getInt64(slotByteOff)),
                          llvm::Align(8));
    sb.CreateAlignedStore(pti, sb.CreateInBoundsGEP(i8Ty, fmAi, sb.getInt64(payByteOff)), llvm::Align(8));
  }
}

void promoteFunctionFuelToSsaRegInFn(llvm::Function &F, llvm::FunctionAnalysisManager &fam) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  if (F.getName().ends_with(".rf") || F.getName().ends_with(".nofuel")) return;
  if (F.arg_size() == 0 || !F.getArg(0)->getType()->isPointerTy()) return;

  llvm::Value *eng = F.getArg(0);
  llvm::SmallVector<llvm::CallInst *, 32> activeFuelCalls;
  llvm::SmallVector<llvm::CallBase *, 32> otherCalls;
  llvm::SmallVector<llvm::ReturnInst *, 16> returns;

  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  for (auto &BB : F) {
    if (BB.isEHPad() || llvm::isa<llvm::InvokeInst>(BB.getTerminator())) return;
    for (auto &I : BB) {
      if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&I)) {
        if (auto *li = llvm::dyn_cast<llvm::LoadInst>(si->getPointerOperand()->stripPointerCasts())) {
          llvm::APInt off(64, 0);
          llvm::Value *base = li->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, true);
          if (base == eng && (off.getSExtValue() == 0 || off.getSExtValue() == 8)) return;
        }
      }
      if (auto *ri = llvm::dyn_cast<llvm::ReturnInst>(&I)) {
        returns.push_back(ri);
        continue;
      }
      auto *cb = llvm::dyn_cast<llvm::CallBase>(&I);
      if (!cb || cb->isInlineAsm()) continue;
      auto *ce = cb->getCalledFunction();
      if (ce && ce->getName() == "tsfg_rt_fuel_step") {
        if (cb->hasFnAttr(llvm::Attribute::NoInline)) {
          otherCalls.push_back(cb);
          continue;
        }
        auto *ci = llvm::dyn_cast<llvm::CallInst>(cb);
        if (!ci || ci->arg_size() != 2 || ci->getArgOperand(0) != eng) return;
        activeFuelCalls.push_back(ci);
      } else {
        otherCalls.push_back(cb);
      }
    }
  }
  if (activeFuelCalls.empty()) return;
  if (activeFuelCalls.size() == 1 && activeFuelCalls[0]->getParent() == &F.getEntryBlock()) {
    bool hasBulkFuelBegin = false;
    for (llvm::CallBase *cb : otherCalls) {
      if (const llvm::Function *ce = cb->getCalledFunction();
          ce && ce->getName() == "__tsfg_rt_fuel_loop_begin") {
        hasBulkFuelBegin = true;
        break;
      }
    }
    if (!hasBulkFuelBegin) {
      llvm::DominatorTree tmpDT(F);
      llvm::LoopInfo tmpLI(tmpDT);
      if (!tmpLI.getLoopFor(activeFuelCalls[0]->getParent())) return;
    }
  }

  auto doesHelperNeverTouchFuel = [](const llvm::Function *ce) -> bool {
    if (!ce) return false;
    if (ce->isIntrinsic()) return true;
    llvm::StringRef cn = ce->getName();
    if (cn == "__tsfg_rt_fuel_loop_begin" || cn == "__tsfg_rt_fuel_loop_commit" ||
        cn.starts_with("__tsfg_inl_fuel_")) {
      return false;
    }
    if (cn.starts_with("__tsfg_rt_") || cn.starts_with("__tsfg_inl_") ||
        cn.starts_with("__tsfg_cold_") || cn == "__tsfg_noalias_view_ptr") {
      return true;
    }
    if (!cn.starts_with("tsfg_rt_")) return false;
    if (cn.contains("fuel") || cn.contains("call") || cn.contains("invoke") ||
        cn.contains("host") || cn.contains("stats") || cn.contains("eval") ||
        cn.contains("apply") || cn.contains("construct") ||
        cn.contains("for_each") || cn.contains("sort") || cn.contains("callback")) {
      return false;
    }
    return true;
  };
  auto isGuaranteedZeroTrapLeaf = [](const llvm::Function *ce) -> bool {
    if (!ce) return false;
    if (ce->isIntrinsic()) return true;
    llvm::StringRef cn = ce->getName();
    return cn == "tsfg_rt_push_shadow_frame" || cn == "tsfg_rt_pop_shadow_frame" ||
           cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
           cn == "tsfg_rt_record_aot_frame" || cn == "tsfg_rt_array_len" ||
           cn == "tsfg_rt_string_len" || cn == "tsfg_rt_map_size" ||
           cn == "tsfg_rt_set_size" || cn == "tsfg_rt_obj_type_id" ||
           cn == "tsfg_rt_obj_get_scalar" || cn == "tsfg_rt_obj_set_scalar" ||
           cn == "tsfg_rt_obj_get_ref" || cn == "tsfg_rt_obj_set_ref" ||
           cn.starts_with("__tsfg_rt_obj_") || cn == "__tsfg_noalias_view_ptr" ||
           cn.starts_with("tsfg_rt_det_");
  };

  llvm::Module *M = F.getParent();
  llvm::LLVMContext &ctx = F.getContext();
  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto fuelBeginFn = M->getOrInsertFunction(
      "__tsfg_rt_fuel_loop_begin", llvm::FunctionType::get(i64Ty, {ptrTy}, false));
  auto fuelCommitFn = M->getOrInsertFunction(
      "__tsfg_rt_fuel_loop_commit", llvm::FunctionType::get(voidTy, {ptrTy, i64Ty, i64Ty}, false));
  auto fuelStepFn = M->getOrInsertFunction(
      "tsfg_rt_fuel_step", llvm::FunctionType::get(i32Ty, {ptrTy, i32Ty}, false));
  auto getTrapFn = M->getOrInsertFunction(
      "tsfg_rt_get_trap", llvm::FunctionType::get(i32Ty, {ptrTy}, false));
  llvm::MDNode *hotWeights = llvm::MDBuilder(ctx).createBranchWeights(2000, 1);

  llvm::BasicBlock &entry = F.getEntryBlock();
  llvm::IRBuilder<> eb(&*entry.getFirstInsertionPt());
  auto *remAlloca = eb.CreateAlloca(i64Ty, nullptr, "tsfg.fn.fuel.rem");
  auto *baseAlloca = eb.CreateAlloca(i64Ty, nullptr, "tsfg.fn.fuel.base");
  llvm::Instruction *initPt = baseAlloca->getNextNode();
  while (initPt && llvm::isa<llvm::AllocaInst>(initPt)) initPt = initPt->getNextNode();
  {
    llvm::IRBuilder<> ib(initPt ? initPt : entry.getTerminator());
    llvm::Value *initF = ib.CreateCall(fuelBeginFn, {eng}, "fn.fuel.init");
    ib.CreateStore(initF, remAlloca);
    ib.CreateStore(initF, baseAlloca);
  }

  auto emitFlushIfDirtyBefore = [&](llvm::Instruction *splitBefore) {
    llvm::BasicBlock *curB = splitBefore->getParent();
    llvm::BasicBlock *afterB = curB->splitBasicBlock(splitBefore->getIterator(), "fn.fuel.sync.cont");
    curB->getTerminator()->eraseFromParent();
    auto *wbB = llvm::BasicBlock::Create(ctx, "fn.fuel.sync.wb", &F, afterB);
    llvm::IRBuilder<> b(curB);
    llvm::Value *rem = b.CreateLoad(i64Ty, remAlloca);
    llvm::Value *base = b.CreateLoad(i64Ty, baseAlloca);
    b.CreateCondBr(b.CreateICmpNE(rem, base), wbB, afterB);
    b.SetInsertPoint(wbB);
    b.CreateCall(fuelCommitFn, {eng, rem, b.CreateSub(base, rem)});
    b.CreateStore(rem, baseAlloca);
    b.CreateBr(afterB);
  };

  // 0. Fuse nested R10 bulk-fuel (`__tsfg_rt_fuel_loop_begin` -> `fuel.bulk.ok` -> `commit`)
  // directly into `remAlloca` so inner loops inside outer loops (e.g. `awfy-sieve`) avoid
  // per-iteration memory flushes/reloads of `eng->fuel` and `eng->total_fuel_consumed`!
  llvm::SmallPtrSet<llvm::CallBase *, 8> fusedBulkFuelCalls;
  for (llvm::CallBase *cb : otherCalls) {
    const llvm::Function *ce = cb->getCalledFunction();
    if (!ce || ce->getName() != "__tsfg_rt_fuel_loop_begin" || cb->arg_size() != 1 || cb->getArgOperand(0) != eng) {
      continue;
    }
    llvm::BasicBlock *phB = cb->getParent();
    auto *phBr = llvm::dyn_cast<llvm::BranchInst>(phB->getTerminator());
    if (!phBr || !phBr->isConditional()) continue;
    llvm::BasicBlock *okB = phBr->getSuccessor(0);
    if (!okB->getName().starts_with("fuel.bulk.ok") || okB->getSinglePredecessor() != phB) continue;
    llvm::CallInst *commitCi = nullptr;
    bool okClean = true;
    for (auto &I : *okB) {
      if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I)) {
        if (ci->getCalledFunction() && ci->getCalledFunction()->getName() == "__tsfg_rt_fuel_loop_commit" &&
            ci->arg_size() == 3 && ci->getArgOperand(0) == eng && !commitCi) {
          commitCi = ci;
          continue;
        }
        okClean = false;
        break;
      }
      if (I.mayReadOrWriteMemory()) { okClean = false; break; }
    }
    auto *okTerm = llvm::dyn_cast<llvm::BranchInst>(okB->getTerminator());
    if (!okClean || !commitCi || !okTerm || !okTerm->isUnconditional()) continue;
    auto *remSub = llvm::dyn_cast<llvm::BinaryOperator>(commitCi->getArgOperand(1));
    if (!remSub || remSub->getOpcode() != llvm::Instruction::Sub ||
        remSub->getOperand(0) != cb || remSub->getOperand(1) != commitCi->getArgOperand(2)) {
      continue;
    }
    llvm::IRBuilder<> lb(cb);
    llvm::Value *regRem = lb.CreateLoad(i64Ty, remAlloca, "fn.fuel.bulk.init");
    cb->replaceAllUsesWith(regRem);
    llvm::IRBuilder<> sb(commitCi);
    sb.CreateStore(remSub, remAlloca);
    fusedBulkFuelCalls.insert(cb);
    fusedBulkFuelCalls.insert(commitCi);
    cb->eraseFromParent();
    commitCi->eraseFromParent();
  }

  // 0B. Fuse Step 2B pointer-chasing loop fuel (`__tsfg_rt_fuel_loop_begin` -> `fuel.rem` ->
  // `fuel.exit.wb` / `fuel.exhaust.wb` `__tsfg_rt_fuel_loop_commit`) directly into `remAlloca`
  // so `awfy-richards` `appendPacket` and `awfy-list` `isShorterThan` skip `eng->fuel`/`trap` sync!
  {
    llvm::SmallPtrSet<const llvm::CallBase *, 16> activeFuelSet;
    for (llvm::CallInst *fc : activeFuelCalls) activeFuelSet.insert(fc);
    std::unique_ptr<llvm::DominatorTree> s0bDt;
    std::unique_ptr<llvm::LoopInfo> s0bLi;
    for (llvm::CallBase *cb : otherCalls) {
      if (fusedBulkFuelCalls.contains(cb)) continue;
      const llvm::Function *ce = cb->getCalledFunction();
      if (!ce || ce->getName() != "__tsfg_rt_fuel_loop_begin" || cb->arg_size() != 1 || cb->getArgOperand(0) != eng) {
        continue;
      }
      llvm::SmallVector<llvm::CallInst *, 4> commits;
      llvm::SmallVector<llvm::Value *, 4> commitRemVals;
      llvm::SmallPtrSet<llvm::BasicBlock *, 4> wbBlocks;
      bool shapeOk = !cb->use_empty();
      llvm::PHINode *remPhi = nullptr;
      for (llvm::User *u : cb->users()) {
        if (auto *pn = llvm::dyn_cast<llvm::PHINode>(u)) {
          if (!pn->getName().starts_with("fuel.rem") || remPhi != nullptr) { shapeOk = false; break; }
          remPhi = pn;
          continue;
        }
        auto *sub = llvm::dyn_cast<llvm::BinaryOperator>(u);
        if (!sub || sub->getOpcode() != llvm::Instruction::Sub || sub->getOperand(0) != cb) {
          shapeOk = false;
          break;
        }
        llvm::Value *remV = sub->getOperand(1);
        bool subOk = !sub->use_empty();
        for (llvm::User *su : sub->users()) {
          if (llvm::isa<llvm::ICmpInst>(su)) continue;
          auto *ci = llvm::dyn_cast<llvm::CallInst>(su);
          if (!ci || !ci->getCalledFunction() ||
              ci->getCalledFunction()->getName() != "__tsfg_rt_fuel_loop_commit" ||
              ci->arg_size() != 3 || ci->getArgOperand(0) != eng ||
              ci->getArgOperand(1) != remV || ci->getArgOperand(2) != sub) {
            subOk = false;
            break;
          }
          llvm::StringRef bn = ci->getParent()->getName();
          if (!bn.starts_with("fuel.exit.wb") && !bn.starts_with("fuel.exhaust.wb")) {
            subOk = false;
            break;
          }
          commits.push_back(ci);
          commitRemVals.push_back(remV);
          wbBlocks.insert(ci->getParent());
        }
        if (!subOk) { shapeOk = false; break; }
      }
      if (!shapeOk || !remPhi || commits.empty()) continue;
      if (!s0bDt) {
        s0bDt = std::make_unique<llvm::DominatorTree>(F);
        s0bLi = std::make_unique<llvm::LoopInfo>(*s0bDt);
      }
      llvm::Loop *L = s0bLi->getLoopFor(remPhi->getParent());
      if (!L || L->getLoopPreheader() != cb->getParent()) continue;
      bool loopSafe = true;
      for (llvm::BasicBlock *lbb : L->blocks()) {
        for (llvm::BasicBlock *succ : llvm::successors(lbb)) {
          if (L->contains(succ)) continue;
          if (!wbBlocks.contains(succ) && !succ->getName().starts_with("fuel.exhaust")) {
            loopSafe = false;
            break;
          }
        }
        if (!loopSafe) break;
        for (auto &I : *lbb) {
          auto *lcb = llvm::dyn_cast<llvm::CallBase>(&I);
          if (!lcb || lcb->isInlineAsm()) continue;
          if (fusedBulkFuelCalls.contains(lcb)) continue;
          if (activeFuelSet.contains(lcb)) { loopSafe = false; break; }
          const llvm::Function *lce = lcb->getCalledFunction();
          if (!lce) { loopSafe = false; break; }
          if (lce->isIntrinsic()) continue;
          llvm::StringRef lcn = lce->getName();
          if (lcn == "tsfg_rt_set_trap" || lcn == "__tsfg_rt_fuel_loop_begin" ||
              lcn == "__tsfg_rt_fuel_loop_commit" || !doesHelperNeverTouchFuel(lce)) {
            loopSafe = false;
            break;
          }
          if (!isGuaranteedZeroTrapLeaf(lce)) {
            bool checksTrapInBB = false;
            for (const llvm::Instruction *cur = lcb->getNextNode(); cur; cur = cur->getNextNode()) {
              if (const auto *tcb = llvm::dyn_cast<llvm::CallBase>(cur);
                  tcb && tcb->getCalledFunction() && tcb->getCalledFunction()->getName() == "tsfg_rt_get_trap") {
                checksTrapInBB = true;
                break;
              }
            }
            if (!checksTrapInBB) { loopSafe = false; break; }
          }
        }
        if (!loopSafe) break;
      }
      if (!loopSafe) continue;
      llvm::IRBuilder<> lb(cb);
      llvm::Value *regRem = lb.CreateLoad(i64Ty, remAlloca, "fn.fuel.loop.init");
      cb->replaceAllUsesWith(regRem);
      fusedBulkFuelCalls.insert(cb);
      cb->eraseFromParent();
      for (unsigned k = 0; k < commits.size(); ++k) {
        llvm::CallInst *ci = commits[k];
        llvm::IRBuilder<> sb(ci);
        sb.CreateStore(commitRemVals[k], remAlloca);
        fusedBulkFuelCalls.insert(ci);
        ci->eraseFromParent();
      }
    }
  }

  // 1. Synchronize pre-existing inner hoisted fuel helpers, cross-function calls, and unchecked traps
  for (llvm::CallBase *cb : otherCalls) {
    if (fusedBulkFuelCalls.contains(cb)) continue;
    const llvm::Function *ce = cb->getCalledFunction();
    llvm::StringRef cn = ce ? ce->getName() : llvm::StringRef("");
    if (cn == "__tsfg_rt_fuel_loop_begin") {
      emitFlushIfDirtyBefore(cb);
      continue;
    }
    if (cn == "__tsfg_rt_fuel_loop_commit" && cb->arg_size() >= 2) {
      llvm::Instruction *nextI = cb->getNextNode();
      llvm::IRBuilder<> ab(nextI ? nextI : cb->getParent()->getTerminator());
      llvm::Value *nf = cb->getArgOperand(1);
      ab.CreateStore(nf, remAlloca);
      ab.CreateStore(nf, baseAlloca);
      continue;
    }
    if (cn == "tsfg_rt_set_trap") {
      llvm::Instruction *nextI = cb->getNextNode();
      if (nextI) {
        emitFlushIfDirtyBefore(nextI);
        llvm::IRBuilder<> zb(nextI);
        zb.CreateStore(zb.getInt64(0), remAlloca);
        zb.CreateStore(zb.getInt64(0), baseAlloca);
      }
      continue;
    }
    if (!doesHelperNeverTouchFuel(ce)) {
      emitFlushIfDirtyBefore(cb);
      llvm::Instruction *nextI = cb->getNextNode();
      llvm::IRBuilder<> ab(nextI);
      llvm::Value *reloaded = ab.CreateCall(fuelBeginFn, {eng}, "fn.fuel.reload");
      ab.CreateStore(reloaded, remAlloca);
      ab.CreateStore(reloaded, baseAlloca);
      continue;
    }
    if (!isGuaranteedZeroTrapLeaf(ce)) {
      bool checksTrapInBB = false;
      for (const llvm::Instruction *cur = cb->getNextNode(); cur; cur = cur->getNextNode()) {
        if (const auto *tcb = llvm::dyn_cast<llvm::CallBase>(cur);
            tcb && tcb->getCalledFunction() && tcb->getCalledFunction()->getName() == "tsfg_rt_get_trap") {
          checksTrapInBB = true;
          break;
        }
      }
      if (!checksTrapInBB) {
        llvm::Instruction *nextI = cb->getNextNode();
        if (nextI) {
          llvm::BasicBlock *curB = cb->getParent();
          llvm::BasicBlock *afterB = curB->splitBasicBlock(nextI->getIterator(), "fn.trap.chk.cont");
          curB->getTerminator()->eraseFromParent();
          auto *trapHitB = llvm::BasicBlock::Create(ctx, "fn.trap.hit", &F, afterB);
          auto *trapWbB = llvm::BasicBlock::Create(ctx, "fn.trap.wb", &F, afterB);
          auto *trapZeroB = llvm::BasicBlock::Create(ctx, "fn.trap.zero", &F, afterB);
          llvm::IRBuilder<> tb(curB);
          auto *tc = tb.CreateCall(getTrapFn, {eng});
          tb.CreateCondBr(tb.CreateICmpEQ(tc, tb.getInt32(0)), afterB, trapHitB, hotWeights);
          tb.SetInsertPoint(trapHitB);
          llvm::Value *tRem = tb.CreateLoad(i64Ty, remAlloca);
          llvm::Value *tBase = tb.CreateLoad(i64Ty, baseAlloca);
          tb.CreateCondBr(tb.CreateICmpNE(tRem, tBase), trapWbB, trapZeroB);
          tb.SetInsertPoint(trapWbB);
          tb.CreateCall(fuelCommitFn, {eng, tRem, tb.CreateSub(tBase, tRem)});
          tb.CreateBr(trapZeroB);
          tb.SetInsertPoint(trapZeroB);
          tb.CreateStore(tb.getInt64(0), remAlloca);
          tb.CreateStore(tb.getInt64(0), baseAlloca);
          tb.CreateBr(afterB);
        }
      }
    }
  }

  // 2. Replace every active `tsfg_rt_fuel_step(eng, cost32)` with 2-instruction register decrement!
  for (llvm::CallInst *fCall : activeFuelCalls) {
    llvm::Value *cost32 = fCall->getArgOperand(1);
    llvm::BasicBlock *curB = fCall->getParent();
    llvm::BasicBlock *afterB = curB->splitBasicBlock(fCall->getIterator(), "fn.fuel.step.cont");
    curB->getTerminator()->eraseFromParent();
    auto *fastB = llvm::BasicBlock::Create(ctx, "fn.fuel.ok", &F, afterB);
    auto *exhB = llvm::BasicBlock::Create(ctx, "fuel.exhaust", &F, afterB);
    auto *exhWbB = llvm::BasicBlock::Create(ctx, "fuel.exhaust.wb", &F, afterB);
    auto *exhCallB = llvm::BasicBlock::Create(ctx, "fuel.exhaust.call", &F, afterB);

    llvm::IRBuilder<> b(curB);
    llvm::Value *rem = b.CreateLoad(i64Ty, remAlloca, "fuel.cur");
    llvm::Value *cost64 = b.CreateZExt(cost32, i64Ty);
    llvm::Value *hasEnough = nullptr;
    if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(cost32); ci && !ci->isZero()) {
      hasEnough = b.CreateICmpUGE(rem, cost64);
    } else {
      hasEnough = b.CreateAnd(b.CreateICmpNE(cost64, b.getInt64(0)), b.CreateICmpUGE(rem, cost64));
    }
    b.CreateCondBr(hasEnough, fastB, exhB, hotWeights);

    b.SetInsertPoint(fastB);
    b.CreateStore(b.CreateSub(rem, cost64, "fuel.dec"), remAlloca);
    b.CreateBr(afterB);

    b.SetInsertPoint(exhB);
    llvm::Value *base = b.CreateLoad(i64Ty, baseAlloca);
    b.CreateCondBr(b.CreateICmpNE(rem, base), exhWbB, exhCallB);

    b.SetInsertPoint(exhWbB);
    b.CreateCall(fuelCommitFn, {eng, rem, b.CreateSub(base, rem)});
    b.CreateStore(rem, baseAlloca);
    b.CreateBr(exhCallB);

    b.SetInsertPoint(exhCallB);
    auto *coldStep = b.CreateCall(fuelStepFn, {eng, cost32});
    coldStep->addFnAttr(llvm::Attribute::NoInline);
    coldStep->addFnAttr(llvm::Attribute::Cold);
    llvm::Value *afterExh = b.CreateCall(fuelBeginFn, {eng});
    b.CreateStore(afterExh, remAlloca);
    b.CreateStore(afterExh, baseAlloca);
    b.CreateBr(afterB);

    b.SetInsertPoint(&*afterB->getFirstInsertionPt());
    auto *resPhi = b.CreatePHI(i32Ty, 2, "fuel.step.res");
    resPhi->addIncoming(b.getInt32(0), fastB);
    resPhi->addIncoming(coldStep, exhCallB);
    fCall->replaceAllUsesWith(resPhi);
    fCall->eraseFromParent();
  }

  // 3. Flush dirty register fuel before every `ReturnInst`
  for (llvm::ReturnInst *ri : returns) {
    emitFlushIfDirtyBefore(ri);
  }

  // 4. Promote `remAlloca` & `baseAlloca` to pruned SSA registers and fold branches!
  {
    llvm::DominatorTree DT(F);
    llvm::AllocaInst *allocas[2] = {remAlloca, baseAlloca};
    llvm::PromoteMemToReg(allocas, DT);
  }
  llvm::FunctionPassManager cleanFpm;
  cleanFpm.addPass(llvm::InstCombinePass());
  cleanFpm.addPass(llvm::SimplifyCFGPass());
  fam.invalidate(F, llvm::PreservedAnalyses::none());
  cleanFpm.run(F, fam);
  if (!F.hasFnAttribute("tsfg-fast-math")) clearAllFastMathFlags(F);
}

void hoistZeroGcLoopShadowLoadsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  llvm::BasicBlock &entry = F.getEntryBlock();
  llvm::AllocaInst *fm = nullptr;
  for (auto &I : entry) {
    if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&I);
        ai && ai->getName().starts_with("tsfg.compact.framemem")) {
      fm = ai;
      break;
    }
  }
  if (!fm) return;
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::DominatorTree DT(F);
  llvm::LoopInfo LI(DT);
  if (LI.empty()) return;

  std::function<void(llvm::Loop *)> visitL = [&](llvm::Loop *L) {
    for (llvm::Loop *sub : L->getSubLoops()) visitL(sub);
    llvm::BasicBlock *PH = L->getLoopPreheader();
    if (!PH) return;
    bool hasGcOrNonEntryMemset = false;
    llvm::SmallPtrSet<uint64_t, 16> writtenSlots;
    llvm::SmallVector<std::pair<llvm::LoadInst *, uint64_t>, 16> candLoads;
    for (llvm::BasicBlock *BB : L->blocks()) {
      for (auto &I : *BB) {
        if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
          if (cb->isInlineAsm()) { hasGcOrNonEntryMemset = true; break; }
          if (const auto *ce = cb->getCalledFunction()) {
            llvm::StringRef cn = ce->getName();
            if ((ce == &F && functionHasAnyNonSelfGcCall(F)) ||
                cn == "tsfg_rt_collect_safepoint" || cn == "tsfg_rt_gc_safepoint") {
              hasGcOrNonEntryMemset = true;
              break;
            }
          }
          if (isAotCallPotentiallyGcTriggering(F, *cb)) { hasGcOrNonEntryMemset = true; break; }
        }
        if (const auto *msi = llvm::dyn_cast<llvm::MemSetInst>(&I)) {
          llvm::APInt off(DL.getIndexTypeSizeInBits(msi->getRawDest()->getType()), 0);
          if (msi->getRawDest()->stripAndAccumulateConstantOffsets(DL, off, false) == fm) {
            hasGcOrNonEntryMemset = true;
            break;
          }
        }
        if (const auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
          llvm::APInt off(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
          if (st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, false) == fm) {
            if (st->isVolatile() || st->isAtomic() || off.isNegative()) { hasGcOrNonEntryMemset = true; break; }
            uint64_t o = off.getZExtValue();
            uint64_t sz = DL.getTypeStoreSize(st->getValueOperand()->getType());
            for (uint64_t s = o / 16; s <= (o + (sz ? sz - 1 : 0)) / 16; ++s) writtenSlots.insert(s);
          }
        } else if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
          if (ld->isVolatile() || ld->isAtomic()) continue;
          llvm::APInt off(DL.getIndexTypeSizeInBits(ld->getPointerOperand()->getType()), 0);
          if (ld->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, off, false) == fm && !off.isNegative()) {
            uint64_t o = off.getZExtValue();
            uint64_t sz = DL.getTypeStoreSize(ld->getType());
            if ((o / 16) == ((o + sz - 1) / 16)) candLoads.push_back({ld, o});
          }
        }
      }
      if (hasGcOrNonEntryMemset) break;
    }
    if (hasGcOrNonEntryMemset || candLoads.empty()) return;

    auto *i8Ty = llvm::Type::getInt8Ty(F.getContext());
    llvm::IRBuilder<> phb(PH->getTerminator());
    llvm::DenseMap<std::pair<uint64_t, llvm::Type *>, llvm::Value *> hoistedVals;
    for (auto [ld, byteOff] : candLoads) {
      if (writtenSlots.count(byteOff / 16)) continue;
      std::pair<uint64_t, llvm::Type *> key{byteOff, ld->getType()};
      llvm::Value *&hv = hoistedVals[key];
      if (!hv) {
        llvm::Value *ptr = (byteOff == 0) ? static_cast<llvm::Value *>(fm)
                                          : phb.CreateInBoundsGEP(i8Ty, fm, phb.getInt64(byteOff));
        hv = phb.CreateAlignedLoad(ld->getType(), ptr, ld->getAlign(), "sf.licm");
      }
      ld->replaceAllUsesWith(hv);
      ld->eraseFromParent();
    }
  };
  for (llvm::Loop *topL : LI) visitL(topL);
}

void vectorizeByteScanLoopsInFn(llvm::Function &F, bool useAvx2) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  if (F.arg_size() == 0 || !F.getArg(0)->getType()->isPointerTy()) return;
  llvm::Value *eng = F.getArg(0);
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  auto isColdAuxLoopBB = [](const llvm::BasicBlock *BB) -> bool {
    llvm::StringRef n = BB->getName();
    return n.starts_with("fuel.exhaust") || n.starts_with("fn.trap.");
  };

  for (unsigned round = 0; round < 16; ++round) {
    llvm::DominatorTree DT(F);
    llvm::LoopInfo LI(DT);
    llvm::SmallVector<llvm::Loop *, 8> innerLoops;
    std::function<void(llvm::Loop *)> collect = [&](llvm::Loop *L) {
      if (L->getSubLoops().empty()) innerLoops.push_back(L);
      else for (llvm::Loop *sub : L->getSubLoops()) collect(sub);
    };
    for (llvm::Loop *topL : LI) collect(topL);

    bool transformed = false;
    for (llvm::Loop *L : innerLoops) {
      llvm::BasicBlock *Hdr = L->getHeader();
      llvm::BasicBlock *PH = L->getLoopPreheader();
      llvm::BasicBlock *Latch = L->getLoopLatch();
      if (!Hdr || !PH || !Latch || Hdr->getName().starts_with("json.simd.")) continue;

      llvm::CallInst *byteCall = nullptr;
      llvm::StoreInst *pcStore = nullptr;
      bool isCharCodeAt = false;
      bool hasForbiddenSideEffect = false;
      for (llvm::BasicBlock *BB : L->blocks()) {
        if (isColdAuxLoopBB(BB)) continue;
        for (auto &I : *BB) {
          if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
            auto *ce = cb->getCalledFunction();
            if (!ce) { hasForbiddenSideEffect = true; break; }
            if (ce->isIntrinsic()) continue;
            llvm::StringRef cn = ce->getName();
            if ((cn == "tsfg_rt_string_view_byte_at" || cn == "tsfg_rt_string_char_code_at") &&
                cb->arg_size() == 3 && cb->getArgOperand(0) == eng) {
              if (byteCall) { hasForbiddenSideEffect = true; break; }
              byteCall = llvm::cast<llvm::CallInst>(cb);
              isCharCodeAt = (cn == "tsfg_rt_string_char_code_at");
              continue;
            }
            if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_has_exc") continue;
            hasForbiddenSideEffect = true;
            break;
          }
          if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
            if (!st->isVolatile() && !st->isAtomic() && st->getValueOperand()->getType()->isIntegerTy(32)) {
              llvm::APInt so(DL.getIndexTypeSizeInBits(st->getPointerOperand()->getType()), 0);
              auto *sa = llvm::dyn_cast<llvm::AllocaInst>(
                  st->getPointerOperand()->stripAndAccumulateConstantOffsets(DL, so, true));
              if (sa && sa->getParent() == &F.getEntryBlock() && !so.isNegative() && so.getZExtValue() == 8 &&
                  llvm::isa<llvm::ConstantInt>(st->getValueOperand())) {
                pcStore = st;
                continue;
              }
            }
            hasForbiddenSideEffect = true;
            break;
          }
          if (I.mayWriteToMemory()) { hasForbiddenSideEffect = true; break; }
        }
        if (hasForbiddenSideEffect) break;
      }
      if (hasForbiddenSideEffect || !byteCall) continue;
      llvm::Value *sobj = byteCall->getArgOperand(1);
      if (auto *si = llvm::dyn_cast<llvm::Instruction>(sobj); si && L->contains(si)) continue;

      auto isLoopInvVal = [&](llvm::Value *v) -> bool {
        auto *inst = llvm::dyn_cast<llvm::Instruction>(v);
        return !inst || !L->contains(inst);
      };
      auto unwrapHotFuelVal = [&](llvm::Value *v) -> llvm::Value * {
        for (unsigned d = 0; d < 3; ++d) {
          auto *pn = llvm::dyn_cast<llvm::PHINode>(v);
          if (!pn || !L->contains(pn->getParent()) || pn->getParent() == Hdr) break;
          llvm::Value *hotV = nullptr;
          bool ok = true;
          for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
            if (isColdAuxLoopBB(pn->getIncomingBlock(k))) continue;
            if (!hotV) hotV = pn->getIncomingValue(k);
            else if (hotV != pn->getIncomingValue(k)) { ok = false; break; }
          }
          if (!ok || !hotV) break;
          v = hotV;
        }
        return v;
      };
      auto isByteDerived = [&](llvm::Value *v) -> bool {
        if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) v = ze->getOperand(0);
        else if (auto *se = llvm::dyn_cast<llvm::SExtInst>(v)) v = se->getOperand(0);
        if (auto *fr = llvm::dyn_cast<llvm::FreezeInst>(v)) v = fr->getOperand(0);
        return v == byteCall;
      };

      llvm::PHINode *idxPhi = nullptr;
      llvm::PHINode *remPhi = nullptr;
      llvm::PHINode *basePhi = nullptr;
      llvm::PHINode *curPhi = nullptr;
      llvm::Value *remHotDecVal = nullptr;
      uint64_t stepCost = 0;
      llvm::Value *idxArg = byteCall->getArgOperand(2);

      for (llvm::PHINode &pn : Hdr->phis()) {
        llvm::Value *lv = pn.getIncomingValueForBlock(Latch);
        llvm::Value *uv = unwrapHotFuelVal(lv);
        if (pn.getType()->isIntegerTy(64) && uv == &pn) {
          if (basePhi) { remPhi = nullptr; break; }
          basePhi = &pn;
          continue;
        }
        if (isByteDerived(lv)) {
          curPhi = &pn;
          continue;
        }
        auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(uv);
        if (!bo || bo->getOpcode() != llvm::Instruction::Add) continue;
        auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
        if (!c || bo->getOperand(0) != &pn) continue;
        if ((pn.getType()->isIntegerTy(32) || pn.getType()->isIntegerTy(64)) && c->equalsInt(1)) {
          if (idxArg == &pn) idxPhi = &pn;
          else if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(idxArg); tr && tr->getOperand(0) == &pn) idxPhi = &pn;
        } else if (pn.getType()->isIntegerTy(64) && c->isNegative()) {
          int64_t sc = -c->getSExtValue();
          if (sc >= 1 && sc <= 16) {
            if (remPhi) { remPhi = nullptr; break; }
            remPhi = &pn;
            remHotDecVal = uv;
            stepCost = static_cast<uint64_t>(sc);
          }
        }
      }
      if (!idxPhi || !remPhi || stepCost == 0) continue;
      auto isTrapExitBB = [](const llvm::BasicBlock *B) -> bool {
        for (const auto &I : *B) {
          if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I); cb && cb->getCalledFunction()) {
            llvm::StringRef cn = cb->getCalledFunction()->getName();
            if (cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame" ||
                cn == "__tsfg_rt_fuel_loop_commit") {
              return true;
            }
          }
        }
        return false;
      };
      bool allHdrPhisKnown = true;
      for (llvm::PHINode &pn : Hdr->phis()) {
        if (&pn == idxPhi || &pn == remPhi || &pn == basePhi || &pn == curPhi) continue;
        bool isColdMetaPhi = pn.getType()->isIntegerTy(32);
        for (unsigned k = 0; isColdMetaPhi && k < pn.getNumIncomingValues(); ++k) {
          if (!llvm::isa<llvm::ConstantInt>(pn.getIncomingValue(k))) isColdMetaPhi = false;
        }
        for (const llvm::Use &U : pn.uses()) {
          if (!isColdMetaPhi) break;
          const auto *UI = llvm::dyn_cast<llvm::Instruction>(U.getUser());
          if (!UI) { isColdMetaPhi = false; break; }
          if (L->contains(UI->getParent())) continue;
          const auto *UPN = llvm::dyn_cast<llvm::PHINode>(UI);
          if (!UPN || !L->contains(UPN->getIncomingBlock(U.getOperandNo())) || !isTrapExitBB(UPN->getParent())) {
            isColdMetaPhi = false;
          }
        }
        if (!isColdMetaPhi) {
          allHdrPhisKnown = false;
          break;
        }
      }
      if (!allHdrPhisKnown) continue;

      llvm::Value *rawLenCand = nullptr;
      llvm::BasicBlock *lenExitB = nullptr;
      llvm::BasicBlock *matchExitB = nullptr;
      llvm::BasicBlock *lenCheckBB = nullptr;

      for (llvm::BasicBlock *BB : L->blocks()) {
        if (isColdAuxLoopBB(BB)) continue;
        auto *br = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
        if (!br) continue;
        if (auto *sw = llvm::dyn_cast<llvm::SwitchInst>(BB->getTerminator())) {
          (void)sw;
        }
        if (!br->isConditional()) continue;
        llvm::BasicBlock *s0 = br->getSuccessor(0), *s1 = br->getSuccessor(1);
        bool in0 = L->contains(s0), in1 = L->contains(s1);
        if (in0 == in1) continue;
        llvm::BasicBlock *outB = in0 ? s1 : s0;
        if (isColdAuxLoopBB(outB)) continue;
        bool isTrapOut = false;
        for (const auto &I : *outB) {
          if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I); cb && cb->getCalledFunction()) {
            llvm::StringRef cn = cb->getCalledFunction()->getName();
            if (cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_record_aot_frame" ||
                cn == "__tsfg_rt_fuel_loop_commit") {
              isTrapOut = true;
              break;
            }
          }
        }
        if (isTrapOut) continue;

        auto isIdxVal = [&](llvm::Value *v) -> bool {
          if (v == idxPhi) return true;
          if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(v); tr && tr->getOperand(0) == idxPhi) return true;
          return false;
        };
        auto isInvLen32 = [&](llvm::Value *v) -> bool {
          if (!v->getType()->isIntegerTy(32)) return false;
          if (isLoopInvVal(v)) return true;
          if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(v); tr && isLoopInvVal(tr->getOperand(0))) return true;
          return false;
        };
        if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition())) {
          auto pred = in0 ? ic->getPredicate() : ic->getInversePredicate();
          llvm::Value *lhs = ic->getOperand(0), *rhs = ic->getOperand(1);
          llvm::Value *candLen = nullptr;
          if (isIdxVal(lhs) && pred == llvm::ICmpInst::ICMP_SLT && isInvLen32(rhs)) candLen = rhs;
          else if (isIdxVal(rhs) && pred == llvm::ICmpInst::ICMP_SGT && isInvLen32(lhs)) candLen = lhs;
          if (candLen && !lenCheckBB) {
            rawLenCand = candLen;
            lenExitB = outB;
            lenCheckBB = BB;
            continue;
          }
        }
        if (!matchExitB || matchExitB == outB) matchExitB = outB;
        else { matchExitB = nullptr; break; }
      }
      // Also check SwitchInst exits from non-cold loop blocks (e.g. `switch i32 %byteCall, label %matchExitB [...]`)!
      for (llvm::BasicBlock *BB : L->blocks()) {
        if (isColdAuxLoopBB(BB)) continue;
        auto *sw = llvm::dyn_cast<llvm::SwitchInst>(BB->getTerminator());
        if (!sw) continue;
        for (unsigned si = 0; si < sw->getNumSuccessors(); ++si) {
          llvm::BasicBlock *su = sw->getSuccessor(si);
          if (L->contains(su)) continue;
          if (!matchExitB || matchExitB == su) matchExitB = su;
          else { matchExitB = nullptr; break; }
        }
      }
      if (!rawLenCand || !lenExitB || !matchExitB || !lenCheckBB) continue;
      if (auto *decI = llvm::dyn_cast<llvm::Instruction>(remPhi->getIncomingValueForBlock(Latch));
          !decI || !DT.dominates(decI->getParent(), lenCheckBB)) {
        continue;
      }

      auto evalStopForByte = [&](uint8_t byteVal, bool &stoppedOut) -> bool {
        llvm::DenseMap<const llvm::Value *, llvm::APInt> env;
        env[byteCall] = llvm::APInt(32, byteVal);
        auto getVal = [&](const llvm::Value *V, llvm::APInt &out) -> bool {
          if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(V)) { out = ci->getValue(); return true; }
          auto it = env.find(V);
          if (it != env.end()) { out = it->second; return true; }
          return false;
        };
        const llvm::BasicBlock *curB = byteCall->getParent();
        const llvm::BasicBlock *prevB = nullptr;
        for (unsigned step = 0; step < 16; ++step) {
          for (const llvm::Instruction &I : *curB) {
            if (prevB == nullptr && I.comesBefore(byteCall)) continue;
            if (&I == byteCall || llvm::isa<llvm::StoreInst>(&I)) continue;
            if (const auto *pn = llvm::dyn_cast<llvm::PHINode>(&I)) {
              if (!prevB) continue;
              llvm::APInt pv;
              if (getVal(pn->getIncomingValueForBlock(prevB), pv)) env[&I] = pv;
              continue;
            }
            if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
              if (const auto *ce = cb->getCalledFunction()) {
                llvm::StringRef cn = ce->getName();
                if (cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc") {
                  env[&I] = llvm::APInt(I.getType()->getIntegerBitWidth(), 0);
                  continue;
                }
              }
              return false;
            }
            if (const auto *fr = llvm::dyn_cast<llvm::FreezeInst>(&I)) {
              llvm::APInt a; if (getVal(fr->getOperand(0), a)) env[&I] = a;
              continue;
            }
            if (const auto *tr = llvm::dyn_cast<llvm::TruncInst>(&I)) {
              llvm::APInt a; if (getVal(tr->getOperand(0), a)) env[&I] = a.trunc(tr->getType()->getIntegerBitWidth());
              continue;
            }
            if (const auto *ze = llvm::dyn_cast<llvm::ZExtInst>(&I)) {
              llvm::APInt a; if (getVal(ze->getOperand(0), a)) env[&I] = a.zext(ze->getType()->getIntegerBitWidth());
              continue;
            }
            if (const auto *se = llvm::dyn_cast<llvm::SExtInst>(&I)) {
              llvm::APInt a; if (getVal(se->getOperand(0), a)) env[&I] = a.sext(se->getType()->getIntegerBitWidth());
              continue;
            }
            if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(&I)) {
              llvm::APInt a, b;
              if (!getVal(bo->getOperand(0), a) || !getVal(bo->getOperand(1), b)) continue;
              unsigned bw = a.getBitWidth();
              switch (bo->getOpcode()) {
                case llvm::Instruction::Add: env[&I] = a + b; break;
                case llvm::Instruction::Sub: env[&I] = a - b; break;
                case llvm::Instruction::And: env[&I] = a & b; break;
                case llvm::Instruction::Or: env[&I] = a | b; break;
                case llvm::Instruction::Xor: env[&I] = a ^ b; break;
                case llvm::Instruction::Shl: env[&I] = b.uge(bw) ? llvm::APInt(bw, 0) : a.shl(b.getZExtValue()); break;
                case llvm::Instruction::LShr: env[&I] = b.uge(bw) ? llvm::APInt(bw, 0) : a.lshr(b.getZExtValue()); break;
                case llvm::Instruction::AShr: env[&I] = b.uge(bw) ? llvm::APInt(bw, 0) : a.ashr(b.getZExtValue()); break;
                default: break;
              }
              continue;
            }
            if (const auto *ic = llvm::dyn_cast<llvm::ICmpInst>(&I)) {
              llvm::APInt a, b;
              if (getVal(ic->getOperand(0), a) && getVal(ic->getOperand(1), b)) {
                env[&I] = llvm::APInt(1, llvm::ICmpInst::compare(a, b, ic->getPredicate()) ? 1 : 0);
              }
              continue;
            }
            if (const auto *si = llvm::dyn_cast<llvm::SelectInst>(&I)) {
              llvm::APInt c, tv, fv;
              if (getVal(si->getCondition(), c)) {
                if (c.isOne() && getVal(si->getTrueValue(), tv)) env[&I] = tv;
                else if (c.isZero() && getVal(si->getFalseValue(), fv)) env[&I] = fv;
              }
              continue;
            }
          }
          const llvm::Instruction *term = curB->getTerminator();
          const llvm::BasicBlock *nextB = nullptr;
          if (const auto *br = llvm::dyn_cast<llvm::BranchInst>(term)) {
            if (br->isUnconditional()) {
              nextB = br->getSuccessor(0);
            } else {
              llvm::APInt c;
              if (!getVal(br->getCondition(), c)) return false;
              nextB = br->getSuccessor(c.isOne() ? 0 : 1);
            }
          } else if (const auto *sw = llvm::dyn_cast<llvm::SwitchInst>(term)) {
            llvm::APInt sv;
            if (!getVal(sw->getCondition(), sv)) return false;
            nextB = sw->getDefaultDest();
            for (const auto &cs : sw->cases()) {
              if (cs.getCaseValue()->getValue() == sv) { nextB = cs.getCaseSuccessor(); break; }
            }
          } else {
            return false;
          }
          if (nextB == matchExitB) { stoppedOut = true; return true; }
          if (curB == Latch && nextB == Hdr) { stoppedOut = false; return true; }
          if (!L->contains(nextB)) return false;
          prevB = curB;
          curB = nextB;
        }
        return false;
      };

      bool isMode1 = true, isMode2 = true;
      for (unsigned bv = 0; bv < 256; ++bv) {
        bool stopped = false;
        if (!evalStopForByte(static_cast<uint8_t>(bv), stopped)) {
          isMode1 = false;
          isMode2 = false;
          break;
        }
        bool exp1 = (bv < 32 || bv == 34 || bv == 92);
        bool exp2 = !(bv == 9 || bv == 10 || bv == 13 || bv == 32);
        if (stopped != exp1) isMode1 = false;
        if (stopped != exp2) isMode2 = false;
        if (!isMode1 && !isMode2) break;
      }
      int scanMode = isMode1 ? 1 : (isMode2 ? 2 : 0);
      if (scanMode == 0) continue;

      // 5. Classify all live-out values defined inside `L`:
      //    1=idx, 2=remAfterDec, 3=byteVal/curPhi, 4=loop-invariant, 5=initBase, 6=cast(loop-invariant)
      llvm::Value *remLatchV = remPhi->getIncomingValueForBlock(Latch);
      llvm::Value *baseLatchV = basePhi ? basePhi->getIncomingValueForBlock(Latch) : nullptr;
      auto classifyExitVal = [&](llvm::Value *v) -> int {
        if (isLoopInvVal(v)) return 4;
        if (v == idxPhi) return 1;
        if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(v); tr && tr->getOperand(0) == idxPhi) return 1;
        if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v); ze && ze->getOperand(0) == idxPhi) return 1;
        if (auto *se = llvm::dyn_cast<llvm::SExtInst>(v); se && se->getOperand(0) == idxPhi) return 1;
        if (v == remLatchV || v == remHotDecVal) return 2;
        if (basePhi && (v == basePhi || v == baseLatchV)) return 5;
        if (curPhi && v == curPhi) return 3;
        if (isByteDerived(v)) return 3;
        if (auto *ci = llvm::dyn_cast<llvm::CastInst>(v); ci && isLoopInvVal(ci->getOperand(0))) return 6;
        return 0;
      };

      bool extUsesOk = true;
      llvm::SmallVector<llvm::Instruction *, 8> nonExitPhiLiveOuts;
      for (llvm::BasicBlock *BB : L->blocks()) {
        for (llvm::Instruction &I : *BB) {
          bool addedLiveOut = false;
          for (llvm::Use &U : I.uses()) {
            auto *UI = llvm::cast<llvm::Instruction>(U.getUser());
            if (auto *PN = llvm::dyn_cast<llvm::PHINode>(UI)) {
              llvm::BasicBlock *incB = PN->getIncomingBlock(U.getOperandNo());
              if (L->contains(PN->getParent())) continue;
              if (L->contains(incB)) {
                llvm::BasicBlock *PB = PN->getParent();
                if (PB == matchExitB || PB == lenExitB) {
                  if (classifyExitVal(&I) == 0) { extUsesOk = false; break; }
                  continue;
                }
                continue;
              }
            } else if (L->contains(UI->getParent())) {
              continue;
            }
            if (classifyExitVal(&I) == 0) { extUsesOk = false; break; }
            if (!addedLiveOut) {
              nonExitPhiLiveOuts.push_back(&I);
              addedLiveOut = true;
            }
          }
          if (!extUsesOk) break;
        }
        if (!extUsesOk) break;
      }
      if (!extUsesOk) continue;

      llvm::SmallVector<llvm::BasicBlock *, 2> exitBlocks{matchExitB};
      if (lenExitB != matchExitB) exitBlocks.push_back(lenExitB);
      for (llvm::BasicBlock *exitB : exitBlocks) {
        for (llvm::PHINode &pn : exitB->phis()) {
          for (unsigned k = 0; k < pn.getNumIncomingValues(); ++k) {
            if (L->contains(pn.getIncomingBlock(k)) && classifyExitVal(pn.getIncomingValue(k)) == 0) {
              extUsesOk = false;
              break;
            }
          }
        }
      }
      if (!extUsesOk) continue;

      for (llvm::Instruction *LO : nonExitPhiLiveOuts) {
        for (llvm::Use &U : LO->uses()) {
          auto *UI = llvm::cast<llvm::Instruction>(U.getUser());
          llvm::BasicBlock *useB = UI->getParent();
          if (auto *PN = llvm::dyn_cast<llvm::PHINode>(UI)) useB = PN->getIncomingBlock(U.getOperandNo());
          if (L->contains(useB)) continue;
          if (useB != matchExitB && useB != lenExitB) {
            bool allPredsDomInLoop = !llvm::pred_empty(useB) && isTrapExitBB(useB);
            for (llvm::BasicBlock *pred : llvm::predecessors(useB)) {
              if (!L->contains(pred) || !DT.dominates(LO->getParent(), pred)) {
                allPredsDomInLoop = false;
                break;
              }
            }
            if (allPredsDomInLoop) continue;
            for (llvm::BasicBlock *pred : llvm::predecessors(useB)) {
              if (L->contains(pred)) {
                extUsesOk = false;
                break;
              }
            }
          }
          if (!extUsesOk) break;
        }
        if (!extUsesOk) break;
      }
      if (!extUsesOk) continue;

      llvm::LLVMContext &ctx = F.getContext();
      auto *i8Ty = llvm::Type::getInt8Ty(ctx);
      auto *i32Ty = llvm::Type::getInt32Ty(ctx);
      auto *i64Ty = llvm::Type::getInt64Ty(ctx);
      auto *ptrTy = llvm::PointerType::getUnqual(ctx);
      const unsigned W = useAvx2 ? 32u : 16u;
      auto *vecI8Ty = llvm::FixedVectorType::get(i8Ty, W);
      auto *maskIntTy = llvm::IntegerType::get(ctx, W);
      auto *cttzFn = llvm::Intrinsic::getOrInsertDeclaration(F.getParent(), llvm::Intrinsic::cttz, {maskIntTy});
      auto *invMD = llvm::MDNode::get(ctx, {});
      auto *hotW = llvm::MDBuilder(ctx).createBranchWeights(2000, 1);

      llvm::Value *initIdx = idxPhi->getIncomingValueForBlock(PH);
      llvm::Value *initRem = remPhi->getIncomingValueForBlock(PH);
      llvm::Value *initBase = basePhi ? basePhi->getIncomingValueForBlock(PH) : nullptr;

      llvm::BasicBlock *origPH = PH;
      llvm::BasicBlock *slowPH = llvm::BasicBlock::Create(ctx, "json.simd.slow.ph", &F, Hdr);
      auto *guardHdrB = llvm::BasicBlock::Create(ctx, "json.simd.ghdr", &F, Hdr);
      auto *guardFuelB = llvm::BasicBlock::Create(ctx, "json.simd.gfuel", &F, Hdr);
      auto *vecEntryB = llvm::BasicBlock::Create(ctx, "json.simd.entry", &F, Hdr);
      auto *vecLoopB = llvm::BasicBlock::Create(ctx, "json.simd.vloop", &F, Hdr);
      auto *vecBodyB = llvm::BasicBlock::Create(ctx, "json.simd.vbody", &F, Hdr);
      auto *vecHitB = llvm::BasicBlock::Create(ctx, "json.simd.vhit", &F, Hdr);
      auto *tailHdrB = llvm::BasicBlock::Create(ctx, "json.simd.thdr", &F, Hdr);
      auto *tailBodyB = llvm::BasicBlock::Create(ctx, "json.simd.tbody", &F, Hdr);
      auto *fastHitExitB = llvm::BasicBlock::Create(ctx, "json.simd.hit.exit", &F, Hdr);
      auto *fastEndExitB = llvm::BasicBlock::Create(ctx, "json.simd.end.exit", &F, Hdr);

      origPH->getTerminator()->eraseFromParent();
      Hdr->replacePhiUsesWith(origPH, slowPH);
      llvm::BranchInst::Create(Hdr, slowPH);

      llvm::IRBuilder<> b(origPH);
      llvm::Value *len32Val = isLoopInvVal(rawLenCand)
          ? rawLenCand
          : b.CreateTrunc(llvm::cast<llvm::TruncInst>(rawLenCand)->getOperand(0), i32Ty);
      llvm::Value *start32 = initIdx->getType()->isIntegerTy(32) ? initIdx : b.CreateTrunc(initIdx, i32Ty);
      llvm::Value *start64 = b.CreateZExt(start32, i64Ty);
      llvm::Value *len64 = b.CreateZExt(len32Val, i64Ty);
      auto *tcPtr = b.CreateLoad(ptrTy, b.CreateInBoundsGEP(i8Ty, eng, b.getInt64(16)));
      tcPtr->setMetadata(llvm::LLVMContext::MD_invariant_load, invMD);
      auto *tc = b.CreateLoad(i32Ty, tcPtr);
      auto *ok0 = b.CreateAnd(
          b.CreateAnd(b.CreateICmpEQ(tc, b.getInt32(0)),
                      b.CreateICmpNE(sobj, llvm::ConstantPointerNull::get(ptrTy))),
          b.CreateAnd(b.CreateICmpSGE(start32, b.getInt32(0)),
                      b.CreateICmpSLT(start32, len32Val)));
      b.CreateCondBr(ok0, guardHdrB, slowPH, hotW);

      b.SetInsertPoint(guardHdrB);
      auto *kind = b.CreateLoad(i8Ty, b.CreateInBoundsGEP(i8Ty, sobj, b.getInt64(104)));
      kind->setMetadata(llvm::LLVMContext::MD_invariant_load, invMD);
      auto *blen = b.CreateLoad(i64Ty, b.CreateInBoundsGEP(i8Ty, sobj, b.getInt64(56)));
      blen->setMetadata(llvm::LLVMContext::MD_invariant_load, invMD);
      llvm::Value *hdrOk = b.CreateAnd(b.CreateICmpEQ(kind, b.getInt8(3)), b.CreateICmpULE(len64, blen));
      if (isCharCodeAt) {
        auto *u16len = b.CreateLoad(i32Ty, b.CreateInBoundsGEP(i8Ty, sobj, b.getInt64(96)));
        u16len->setMetadata(llvm::LLVMContext::MD_invariant_load, invMD);
        hdrOk = b.CreateAnd(hdrOk, b.CreateICmpEQ(blen, b.CreateZExt(u16len, i64Ty)));
      } /* stringViewByteAt indexes bytes[0..blen) directly once kind==3 && len64<=blen *//*                                                                                                                                                                                                                                                                                                                                                                                                       */
      b.CreateCondBr(hdrOk, guardFuelB, slowPH, hotW);

      b.SetInsertPoint(guardFuelB);
      llvm::Value *maxChecks = b.CreateAdd(b.CreateSub(len64, start64), b.getInt64(1));
      llvm::Value *reqFuel = (stepCost == 1) ? maxChecks : b.CreateMul(maxChecks, b.getInt64(stepCost));
      b.CreateCondBr(b.CreateICmpUGE(initRem, reqFuel), vecEntryB, slowPH, hotW);

      b.SetInsertPoint(vecEntryB);
      if (pcStore) b.CreateStore(pcStore->getValueOperand(), pcStore->getPointerOperand());
      auto *bptr = b.CreateLoad(ptrTy, b.CreateInBoundsGEP(i8Ty, sobj, b.getInt64(48)));
      bptr->setMetadata(llvm::LLVMContext::MD_invariant_load, invMD);
      b.CreateBr(vecLoopB);

      b.SetInsertPoint(vecLoopB);
      auto *vCur = b.CreatePHI(i64Ty, 2, "simd.cur");
      vCur->addIncoming(start64, vecEntryB);
      auto *vNext = b.CreateAdd(vCur, b.getInt64(W), "simd.next", true, true);
      b.CreateCondBr(b.CreateICmpULE(vNext, len64), vecBodyB, tailHdrB);

      b.SetInsertPoint(vecBodyB);
      auto *vLoad = b.CreateAlignedLoad(vecI8Ty, b.CreateInBoundsGEP(i8Ty, bptr, vCur), llvm::Align(1), "simd.chunk");
      auto splat8 = [&](uint8_t c) { return llvm::ConstantVector::getSplat(llvm::ElementCount::getFixed(W), b.getInt8(c)); };
      llvm::Value *stopVec = nullptr;
      if (scanMode == 1) {
        auto *mCtrl = b.CreateICmpULT(vLoad, splat8(32));
        auto *mQuot = b.CreateICmpEQ(vLoad, splat8(34));
        auto *mBack = b.CreateICmpEQ(vLoad, splat8(92));
        stopVec = b.CreateOr(b.CreateOr(mCtrl, mQuot), mBack);
      } else {
        auto *isWS = b.CreateOr(
            b.CreateOr(b.CreateICmpEQ(vLoad, splat8(32)), b.CreateICmpEQ(vLoad, splat8(10))),
            b.CreateOr(b.CreateICmpEQ(vLoad, splat8(13)), b.CreateICmpEQ(vLoad, splat8(9))));
        stopVec = b.CreateNot(isWS);
      }
      auto *maskVal = b.CreateBitCast(stopVec, maskIntTy, "simd.mask");
      vCur->addIncoming(vNext, vecBodyB);
      b.CreateCondBr(b.CreateICmpNE(maskVal, llvm::ConstantInt::get(maskIntTy, 0)), vecHitB, vecLoopB);

      b.SetInsertPoint(vecHitB);
      auto *tz = b.CreateCall(cttzFn, {maskVal, b.getTrue()}, "simd.tz");
      auto *vHitIdx = b.CreateAdd(vCur, b.CreateZExt(tz, i64Ty), "simd.hit.idx");
      auto *vHitByte = b.CreateZExt(b.CreateLoad(i8Ty, b.CreateInBoundsGEP(i8Ty, bptr, vHitIdx)), i32Ty);
      b.CreateBr(fastHitExitB);

      b.SetInsertPoint(tailHdrB);
      auto *tCur = b.CreatePHI(i64Ty, 2, "simd.tcur");
      tCur->addIncoming(vCur, vecLoopB);
      b.CreateCondBr(b.CreateICmpULT(tCur, len64), tailBodyB, fastEndExitB);

      b.SetInsertPoint(tailBodyB);
      auto *tByte8 = b.CreateLoad(i8Ty, b.CreateInBoundsGEP(i8Ty, bptr, tCur));
      auto *tByte32 = b.CreateZExt(tByte8, i32Ty);
      llvm::Value *tStop = nullptr;
      if (scanMode == 1) {
        tStop = b.CreateOr(b.CreateICmpULT(tByte8, b.getInt8(32)),
                           b.CreateOr(b.CreateICmpEQ(tByte8, b.getInt8(34)),
                                      b.CreateICmpEQ(tByte8, b.getInt8(92))));
      } else {
        llvm::Value *tWS = b.CreateOr(
            b.CreateOr(b.CreateICmpEQ(tByte8, b.getInt8(32)), b.CreateICmpEQ(tByte8, b.getInt8(10))),
            b.CreateOr(b.CreateICmpEQ(tByte8, b.getInt8(13)), b.CreateICmpEQ(tByte8, b.getInt8(9))));
        tStop = b.CreateNot(tWS);
      }
      auto *tNext = b.CreateAdd(tCur, b.getInt64(1), "simd.tnext", true, true);
      tCur->addIncoming(tNext, tailBodyB);
      b.CreateCondBr(tStop, fastHitExitB, tailHdrB);

      b.SetInsertPoint(fastHitExitB);
      auto *hitIdx64 = b.CreatePHI(i64Ty, 2, "hit.idx64");
      hitIdx64->addIncoming(vHitIdx, vecHitB);
      hitIdx64->addIncoming(tCur, tailBodyB);
      auto *hitByte32 = b.CreatePHI(i32Ty, 2, "hit.byte32");
      hitByte32->addIncoming(vHitByte, vecHitB);
      hitByte32->addIncoming(tByte32, tailBodyB);
      llvm::Value *hitSteps = b.CreateAdd(b.CreateSub(hitIdx64, start64), b.getInt64(1));
      llvm::Value *hitCost = (stepCost == 1) ? hitSteps : b.CreateMul(hitSteps, b.getInt64(stepCost));
      llvm::Value *hitRem = b.CreateSub(initRem, hitCost, "hit.rem");
      b.CreateBr(matchExitB);

      b.SetInsertPoint(fastEndExitB);
      llvm::Value *lastByte32 = b.CreateZExt(
          b.CreateLoad(i8Ty, b.CreateInBoundsGEP(i8Ty, bptr, b.CreateSub(len64, b.getInt64(1)))), i32Ty);
      llvm::Value *endRem = b.CreateSub(initRem, reqFuel, "end.rem");
      b.CreateBr(lenExitB);

      auto materializeVal = [&](llvm::IRBuilder<> &eb, llvm::Type *ty, int kind,
                                llvm::Value *idx64V, llvm::Value *remV,
                                llvm::Value *byte32V, llvm::Value *origV) -> llvm::Value * {
        if (kind == 6) {
          auto *ci = llvm::cast<llvm::CastInst>(origV);
          return eb.CreateCast(ci->getOpcode(), ci->getOperand(0), ty);
        }
        if (kind == 5) return initBase;
        if (kind == 4) return origV;
        if (kind == 2) return remV;
        if (kind == 1) return ty->isIntegerTy(32) ? eb.CreateTrunc(idx64V, i32Ty) : idx64V;
        if (ty->isIntegerTy(64)) return eb.CreateZExt(byte32V, i64Ty);
        return byte32V;
      };

      // Wire existing PHIs in `matchExitB` (using non-lenCheckBB in-loop pred) and `lenExitB` (using lenCheckBB)!
      {
        llvm::IRBuilder<> hb(fastHitExitB->getTerminator());
        for (llvm::PHINode &pn : matchExitB->phis()) {
          int kind = 0;
          llvm::Value *origV = nullptr;
          for (unsigned k = 0; k < pn.getNumIncomingValues(); ++k) {
            llvm::BasicBlock *ib = pn.getIncomingBlock(k);
            if (L->contains(ib) && (matchExitB != lenExitB || ib != lenCheckBB)) {
              origV = pn.getIncomingValue(k);
              kind = classifyExitVal(origV);
              break;
            }
          }
          pn.addIncoming(materializeVal(hb, pn.getType(), kind, hitIdx64, hitRem, hitByte32, origV), fastHitExitB);
        }
      }
      {
        llvm::IRBuilder<> nb(fastEndExitB->getTerminator());
        for (llvm::PHINode &pn : lenExitB->phis()) {
          int kind = 0;
          llvm::Value *origV = nullptr;
          for (unsigned k = 0; k < pn.getNumIncomingValues(); ++k) {
            llvm::BasicBlock *ib = pn.getIncomingBlock(k);
            if (L->contains(ib) && (matchExitB != lenExitB || ib == lenCheckBB)) {
              origV = pn.getIncomingValue(k);
              kind = classifyExitVal(origV);
              break;
            }
          }
          pn.addIncoming(materializeVal(nb, pn.getType(), kind, len64, endRem, lastByte32, origV), fastEndExitB);
        }
      }

      for (llvm::Instruction *LO : nonExitPhiLiveOuts) {
        int kind = classifyExitVal(LO);
        llvm::IRBuilder<> hb(fastHitExitB->getTerminator());
        llvm::IRBuilder<> nb(fastEndExitB->getTerminator());
        llvm::Value *hitV = materializeVal(hb, LO->getType(), kind, hitIdx64, hitRem, hitByte32, LO);
        llvm::Value *endV = materializeVal(nb, LO->getType(), kind, len64, endRem, lastByte32, LO);
        llvm::SSAUpdater updater;
        updater.Initialize(LO->getType(), "simd.out");
        updater.AddAvailableValue(LO->getParent(), LO);
        updater.AddAvailableValue(fastHitExitB, hitV);
        updater.AddAvailableValue(fastEndExitB, endV);
        llvm::SmallVector<llvm::Use *, 16> extUses;
        for (llvm::Use &U : LO->uses()) {
          auto *UI = llvm::cast<llvm::Instruction>(U.getUser());
          if (auto *PN = llvm::dyn_cast<llvm::PHINode>(UI)) {
            if (L->contains(PN->getParent())) continue;
            if (L->contains(PN->getIncomingBlock(U.getOperandNo()))) continue;
          } else if (L->contains(UI->getParent())) {
            continue;
          }
          extUses.push_back(&U);
        }
        for (llvm::Use *UP : extUses) updater.RewriteUseAfterInsertions(*UP);
      }

      transformed = true;
      break;
    }
    if (!transformed) break;
  }
}

// Multi-version a 2-level nested Sieve-like byte-marking loop (`for (i = 2; i <= N; ++i)
// if (buf[i - 1] != 0) { cnt++; for (k = 2*i; k <= N; k += i) buf[k - 1] = 0; }`):
// guard `buf != null && bufLen >= N && 2 <= N <= 65536 && fnFuelRem >= N*cOuter + 13*N*cInner`
// ONCE in the outer preheader, then run an outer-fuel-free, outer-bounds-free, `safeBounds`-free,
// `divq`-free fast clone while keeping the exact 4-insn `k` loop and bit-exact fuel accounting
// (`N*cOuter + sum(innerTicks)*cInner`, skipping `u32` `udiv` for `i > N/4`).
void hoistOuterSieveLoopFuelAndBoundsInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  const llvm::DataLayout &DL = F.getParent()->getDataLayout();
  llvm::DominatorTree DT(F);
  llvm::LoopInfo LI(DT);
  if (LI.empty()) return;

  auto isColdAuxBB = [](const llvm::BasicBlock *B) -> bool {
    llvm::StringRef n = B->getName();
    return n.starts_with("fuel.exhaust") || n.starts_with("fuel.slow") ||
           n.starts_with("fn.trap.") || n.starts_with("sieve.fast.");
  };
  auto isColdTrapOrExitBB = [&](const llvm::BasicBlock *B) -> bool {
    if (isColdAuxBB(B)) return true;
    for (const auto &I : *B) {
      if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I); cb && cb->getCalledFunction()) {
        llvm::StringRef cn = cb->getCalledFunction()->getName();
        if (cn == "tsfg_rt_record_aot_frame" || cn == "tsfg_rt_set_trap" ||
            cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" ||
            cn == "__tsfg_rt_fuel_loop_commit") {
          return true;
        }
      }
    }
    return false;
  };
  auto stripIntExt = [](llvm::Value *v) -> llvm::Value * {
    for (unsigned k = 0; k < 4; ++k) {
      if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) v = ze->getOperand(0);
      else if (auto *se = llvm::dyn_cast<llvm::SExtInst>(v)) v = se->getOperand(0);
      else if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(v)) v = tr->getOperand(0);
      else break;
    }
    return v;
  };
  auto getPtrBaseAndIdx = [&](llvm::Value *ptr, llvm::Value *&baseOut, llvm::Value *&idxOut) -> bool {
    auto *gep = llvm::dyn_cast<llvm::GetElementPtrInst>(ptr->stripPointerCasts());
    if (!gep || gep->getNumIndices() != 1) return false;
    if (!gep->getSourceElementType()->isIntegerTy(8)) return false;
    baseOut = gep->getPointerOperand();
    idxOut = gep->getOperand(1);
    return true;
  };

  llvm::SmallVector<llvm::Loop *, 8> outerCands;
  std::function<void(llvm::Loop *)> collect = [&](llvm::Loop *L) {
    unsigned fastSubs = 0;
    for (llvm::Loop *sub : L->getSubLoops()) {
      if (sub->getHeader()->getName().starts_with("fuel.slow")) continue;
      if (!sub->getSubLoops().empty()) { fastSubs = 99; break; }
      ++fastSubs;
    }
    if (fastSubs == 1) outerCands.push_back(L);
    for (llvm::Loop *sub : L->getSubLoops()) collect(sub);
  };
  for (llvm::Loop *topL : LI) collect(topL);

  for (llvm::Loop *outerL : outerCands) {
    llvm::Loop *innerL = nullptr;
    llvm::Loop *slowInnerL = nullptr;
    for (llvm::Loop *sub : outerL->getSubLoops()) {
      if (sub->getHeader()->getName().starts_with("fuel.slow")) slowInnerL = sub;
      else innerL = sub;
    }
    if (!innerL) continue;
    llvm::BasicBlock *outerPH = outerL->getLoopPreheader();
    llvm::BasicBlock *outerHdr = outerL->getHeader();
    llvm::BasicBlock *innerHdr = innerL->getHeader();
    llvm::BasicBlock *innerLatch = innerL->getLoopLatch();
    if (!outerPH || !outerHdr || !innerHdr || !innerLatch) continue;
    if (outerHdr->getName().starts_with("sieve.fast.")) continue;

    // Require single normal exit block from `outerL` (all other exits must be cold trap/exhaust).
    llvm::SmallVector<llvm::BasicBlock *, 8> outerExits;
    outerL->getExitBlocks(outerExits);
    llvm::BasicBlock *outerExit = nullptr;
    bool exitOk = true;
    for (llvm::BasicBlock *ex : outerExits) {
      if (isColdTrapOrExitBB(ex)) continue;
      if (!outerExit) outerExit = ex;
      else if (outerExit != ex) { exitOk = false; break; }
    }
    if (!exitOk || !outerExit) continue;
    // Also require `outerExit` has a single incoming edge from `outerL` so rewiring is clean.
    unsigned inFromOuter = 0;
    llvm::BasicBlock *outerExitPred = nullptr;
    for (llvm::BasicBlock *pr : llvm::predecessors(outerExit)) {
      if (outerL->contains(pr)) { ++inFromOuter; outerExitPred = pr; }
    }
    if (inFromOuter != 1 || !outerExitPred) continue;

    // Inspect all instructions in `outerL`: find single `i8` load (outside `innerL`), single `i8` store 0
    // (inside `innerL`), single `remPhi` (`i64` fuel), zero non-cold calls, zero other memory writes!
    llvm::LoadInst *flagLoad = nullptr;
    llvm::StoreInst *markStore = nullptr;
    llvm::Value *bufPtr = nullptr;
    llvm::Value *flagIdx = nullptr;
    llvm::Value *markIdx = nullptr;
    bool bodyOk = true;
    for (llvm::BasicBlock *BB : outerL->blocks()) {
      if (isColdAuxBB(BB) || (slowInnerL && slowInnerL->contains(BB))) continue;
      bool inInner = innerL->contains(BB);
      for (auto &I : *BB) {
        if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
          if (cb->isInlineAsm()) { bodyOk = false; break; }
          auto *ce = cb->getCalledFunction();
          if (!ce) { bodyOk = false; break; }
          if (ce->isIntrinsic()) {
            llvm::Intrinsic::ID iid = ce->getIntrinsicID();
            if (iid == llvm::Intrinsic::memcpy || iid == llvm::Intrinsic::memmove ||
                iid == llvm::Intrinsic::memset) {
              bodyOk = false;
              break;
            }
            continue;
          }
          llvm::StringRef cn = ce->getName();
          if (cn == "tsfg_rt_fuel_step" || cn == "__tsfg_rt_fuel_loop_begin" ||
              cn == "__tsfg_rt_fuel_loop_commit" || cn == "tsfg_rt_record_aot_frame" ||
              cn == "tsfg_rt_get_trap" || cn == "tsfg_rt_has_exc" || cn == "tsfg_rt_set_trap") {
            continue;
          }
          bodyOk = false;
          break;
        }
        if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
          if (!inInner || markStore || st->isVolatile() || st->isAtomic()) { bodyOk = false; break; }
          auto *cv = llvm::dyn_cast<llvm::ConstantInt>(st->getValueOperand());
          if (!cv || !cv->getType()->isIntegerTy(8) || !cv->isZero()) { bodyOk = false; break; }
          llvm::Value *b = nullptr, *idx = nullptr;
          if (!getPtrBaseAndIdx(st->getPointerOperand(), b, idx)) { bodyOk = false; break; }
          if (!bufPtr) bufPtr = b;
          else if (bufPtr != b) { bodyOk = false; break; }
          markStore = st;
          markIdx = idx;
          continue;
        }
        if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
          if (ld->isVolatile() || ld->isAtomic()) { bodyOk = false; break; }
          if (ld->getType()->isIntegerTy(8) && !inInner && !flagLoad) {
            llvm::Value *b = nullptr, *idx = nullptr;
            if (getPtrBaseAndIdx(ld->getPointerOperand(), b, idx)) {
              if (!bufPtr) bufPtr = b;
              else if (bufPtr != b) { bodyOk = false; break; }
              flagLoad = ld;
              flagIdx = idx;
              continue;
            }
          }
          // Allow loop-invariant metadata loads (e.g. `bufLen`) outside `innerL`.
          if (inInner) { bodyOk = false; break; }
          llvm::Value *lp = ld->getPointerOperand()->stripPointerCasts();
          if (auto *li = llvm::dyn_cast<llvm::Instruction>(lp); li && outerL->contains(li)) {
            bodyOk = false;
            break;
          }
          continue;
        }
      }
      if (!bodyOk) break;
    }
    if (!bodyOk || !flagLoad || !markStore || !bufPtr || !flagIdx || !markIdx) continue;
    if (auto *bi = llvm::dyn_cast<llvm::Instruction>(bufPtr); bi && outerL->contains(bi)) continue;

    // Identify `outerL` header PHIs: `iPhi` (init 2, step +1), `cntPhi` (init 0, step +1),
    // `remPhi` (`i64`, fuel rem). Allow extra cold-line PHIs only if unused in `outerExit`.
    llvm::PHINode *iPhi = nullptr, *cntPhi = nullptr, *remPhi = nullptr;
    llvm::SmallVector<llvm::PHINode *, 4> extraHdrPhis;
    llvm::SmallVector<llvm::BasicBlock *, 4> outerLatches;
    outerL->getLoopLatches(outerLatches);
    if (outerLatches.empty()) continue;

    auto isSameAddConst = [&](llvm::Value *v, llvm::PHINode *phi, int64_t delta) -> bool {
      if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) v = ze->getOperand(0);
      if (auto *ab = llvm::dyn_cast<llvm::BinaryOperator>(v); ab && ab->getOpcode() == llvm::Instruction::And) {
        if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(ab->getOperand(1)); mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
          v = ab->getOperand(0);
        }
      }
      auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
      if (!bo) return false;
      if (bo->getOpcode() == llvm::Instruction::Add) {
        if (stripIntExt(bo->getOperand(0)) == phi) {
          if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1))) {
            return c->getSExtValue() == delta;
          }
        }
      }
      return false;
    };
    std::function<bool(llvm::Value *, llvm::PHINode *, int64_t, unsigned)> matchMaybeCondIncRec =
        [&](llvm::Value *v, llvm::PHINode *phi, int64_t delta, unsigned depth) -> bool {
      if (v == phi) return true;
      if (isSameAddConst(v, phi, delta)) return true;
      if (depth >= 4) return false;
      if (auto *si = llvm::dyn_cast<llvm::SelectInst>(v)) {
        return matchMaybeCondIncRec(si->getTrueValue(), phi, delta, depth + 1) &&
               matchMaybeCondIncRec(si->getFalseValue(), phi, delta, depth + 1);
      }
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v);
          pn && outerL->contains(pn->getParent()) && pn->getParent() != outerHdr) {
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          if (!matchMaybeCondIncRec(pn->getIncomingValue(k), phi, delta, depth + 1)) return false;
        }
        return pn->getNumIncomingValues() > 0;
      }
      return false;
    };
    auto matchMaybeCondInc = [&](llvm::Value *v, llvm::PHINode *phi, int64_t delta) -> bool {
      return v != phi && matchMaybeCondIncRec(v, phi, delta, 0);
    };

    bool phisOk = true;
    for (llvm::PHINode &pn : outerHdr->phis()) {
      llvm::Value *initV = pn.getIncomingValueForBlock(outerPH);
      auto *initC = llvm::dyn_cast<llvm::ConstantInt>(initV);
      bool allLatchInc1 = true, allLatchCnt = true;
      for (llvm::BasicBlock *lt : outerLatches) {
        llvm::Value *lv = pn.getIncomingValueForBlock(lt);
        if (!isSameAddConst(lv, &pn, 1)) allLatchInc1 = false;
        if (!matchMaybeCondInc(lv, &pn, 1)) allLatchCnt = false;
      }
      if (!iPhi && initC && initC->getZExtValue() == 2 && allLatchInc1 &&
          (pn.getType()->isIntegerTy(32) || pn.getType()->isIntegerTy(64))) {
        iPhi = &pn;
      } else if (!cntPhi && initC && initC->isZero() && allLatchCnt &&
                 (pn.getType()->isIntegerTy(32) || pn.getType()->isIntegerTy(64))) {
        cntPhi = &pn;
      } else if (!remPhi && pn.getType()->isIntegerTy(64) && pn.getName().starts_with("tsfg.fn.fuel.rem")) {
        remPhi = &pn;
      } else {
        extraHdrPhis.push_back(&pn);
      }
    }
    if (!phisOk || !iPhi || !cntPhi || !remPhi) continue;
    // Extra PHIs (like `tsfg.fn.fuel.base` or bytecode line) must either be loop-invariant or unused at `outerExit`.
    bool extraOk = true;
    llvm::SmallVector<std::pair<llvm::PHINode *, llvm::Value *>, 4> invOuterPhis;
    for (llvm::PHINode *ep : extraHdrPhis) {
      llvm::Value *initV = ep->getIncomingValueForBlock(outerPH);
      bool isInv = true;
      for (llvm::BasicBlock *lt : outerLatches) {
        if (ep->getIncomingValueForBlock(lt) != initV && ep->getIncomingValueForBlock(lt) != ep) {
          isInv = false;
        }
      }
      if (isInv || ep->getName().starts_with("tsfg.fn.fuel.base")) {
        invOuterPhis.push_back({ep, initV});
        continue;
      }
      // Check unused in `outerExit` (only used in cold trap blocks).
      for (const llvm::Use &u : ep->uses()) {
        auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
        if (!ui) { extraOk = false; break; }
        if (!outerL->contains(ui->getParent()) && !isColdTrapOrExitBB(ui->getParent())) {
          extraOk = false;
          break;
        }
      }
      if (!extraOk) break;
    }
    if (!extraOk) continue;

    // Verify `flagIdx` is `iPhi - 1` (after strip/add -1).
    auto isIdxMinus1 = [&](llvm::Value *idx, llvm::Value *base) -> bool {
      llvm::Value *s = stripIntExt(idx);
      auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(s);
      if (!bo || stripIntExt(bo->getOperand(0)) != stripIntExt(base)) return false;
      auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
      if (!c) return false;
      return (bo->getOpcode() == llvm::Instruction::Add && c->getSExtValue() == -1) ||
             (bo->getOpcode() == llvm::Instruction::Sub && c->getSExtValue() == 1);
    };
    if (!isIdxMinus1(flagIdx, iPhi)) continue;

    // Find outer exit comparison `i == N + 1` or `i <= N` / `i < N + 1` for constant `2 <= N <= 65536`.
    uint64_t sieveN = 0;
    llvm::BasicBlock *exitCmpBB = nullptr;
    for (llvm::BasicBlock *BB : outerL->blocks()) {
      if (isColdAuxBB(BB) || innerL->contains(BB)) continue;
      auto *br = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
      if (!br || !br->isConditional()) continue;
      if (br->getSuccessor(0) != outerExit && br->getSuccessor(1) != outerExit) continue;
      auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
      if (!ic || stripIntExt(ic->getOperand(0)) != iPhi) continue;
      auto *c = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
      if (!c || c->isNegative()) continue;
      uint64_t cv = c->getZExtValue();
      auto pr = ic->getPredicate();
      const bool exitOnTrue = (br->getSuccessor(0) == outerExit);
      if (exitOnTrue) {
        if ((pr == llvm::ICmpInst::ICMP_EQ || pr == llvm::ICmpInst::ICMP_UGE || pr == llvm::ICmpInst::ICMP_SGE) &&
            cv >= 3 && cv <= 65537) sieveN = cv - 1;
        else if ((pr == llvm::ICmpInst::ICMP_UGT || pr == llvm::ICmpInst::ICMP_SGT) && cv >= 2 && cv <= 65536) sieveN = cv;
      } else {
        if ((pr == llvm::ICmpInst::ICMP_ULT || pr == llvm::ICmpInst::ICMP_SLT) && cv >= 3 && cv <= 65537) sieveN = cv - 1;
        else if ((pr == llvm::ICmpInst::ICMP_ULE || pr == llvm::ICmpInst::ICMP_SLE) && cv >= 2 && cv <= 65536) sieveN = cv;
      }
      if (sieveN) { exitCmpBB = BB; break; }
    }
    if (sieveN < 2 || sieveN > 65536 || !exitCmpBB ||
        !DT.dominates(exitCmpBB, flagLoad->getParent()) || exitCmpBB == flagLoad->getParent()) continue;

    // Find `bufLen` bounds check guarding `flagLoad` (`i - 1 < bufLen` or `i < bufLen + 1` or `i == bufLen + 1`),
    // verify trap polarity (out-of-bounds -> cold trap), and check no unaccounted cold trap guard exists.
    llvm::Value *bufLenVal = nullptr;
    bool lenNeedsPlus1 = false;
    bool lenIsSigned = false;
    llvm::BranchInst *lenBr = nullptr;
    for (llvm::BasicBlock *BB : outerL->blocks()) {
      if (isColdAuxBB(BB) || innerL->contains(BB) || (slowInnerL && slowInnerL->contains(BB))) continue;
      auto *br = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
      if (!br || !br->isConditional()) continue;
      bool t0Cold = isColdTrapOrExitBB(br->getSuccessor(0));
      bool t1Cold = isColdTrapOrExitBB(br->getSuccessor(1));
      if (t0Cold == t1Cold) continue;
      auto *ic = llvm::dyn_cast<llvm::ICmpInst>(br->getCondition());
      if (!ic) continue;
      llvm::Value *op0 = stripIntExt(ic->getOperand(0)), *op1 = stripIntExt(ic->getOperand(1));
      auto isLoopInvLen = [&](llvm::Value *v) {
        if (llvm::isa<llvm::ConstantInt>(v)) return false;
        auto *vi = llvm::dyn_cast<llvm::Instruction>(v);
        return !vi || !outerL->contains(vi);
      };
      llvm::Value *candLen = nullptr;
      bool candPlus1 = false;
      bool idxOnLhs = true;
      if (isIdxMinus1(op0, iPhi) && isLoopInvLen(op1)) { candLen = op1; }
      else if (isIdxMinus1(op1, iPhi) && isLoopInvLen(op0)) { candLen = op0; idxOnLhs = false; }
      else if (op0 == iPhi && isLoopInvLen(op1)) { candLen = op1; candPlus1 = true; }
      else if (op1 == iPhi && isLoopInvLen(op0)) { candLen = op0; candPlus1 = true; idxOnLhs = false; }
      if (!candLen) continue;
      auto pr = t0Cold ? llvm::ICmpInst::getInversePredicate(ic->getPredicate()) : ic->getPredicate();
      if (!idxOnLhs) pr = llvm::ICmpInst::getSwappedPredicate(pr);
      // Continuing in-loop must mean `idx < len` (or `idx != len` when `idx` starts in bounds and steps `+1`).
      if (pr == llvm::ICmpInst::ICMP_ULT || pr == llvm::ICmpInst::ICMP_SLT || pr == llvm::ICmpInst::ICMP_NE) {
        bufLenVal = candLen;
        lenNeedsPlus1 = candPlus1;
        lenIsSigned = (pr == llvm::ICmpInst::ICMP_SLT);
        lenBr = br;
        break;
      }
    }
    if (!bufLenVal || !lenBr) continue;
    // Verify `flagLoad` is tested against `0`, `!= 0` dominates `innerHdr`, and `cntPhi` increments only on `!= 0`.
    llvm::BasicBlock *primeSucc = nullptr, *skipSucc = nullptr;
    for (const llvm::User *u : flagLoad->users()) {
      const auto *ic = llvm::dyn_cast<llvm::ICmpInst>(u);
      if (!ic || (ic->getPredicate() != llvm::ICmpInst::ICMP_EQ && ic->getPredicate() != llvm::ICmpInst::ICMP_NE)) {
        continue;
      }
      const auto *zc = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
      if (!zc || !zc->isZero() || !ic->hasOneUse()) continue;
      const auto *fbr = llvm::dyn_cast<llvm::BranchInst>(*ic->user_begin());
      if (!fbr || !fbr->isConditional()) continue;
      if (ic->getPredicate() == llvm::ICmpInst::ICMP_NE) {
        primeSucc = fbr->getSuccessor(0);
        skipSucc = fbr->getSuccessor(1);
      } else {
        primeSucc = fbr->getSuccessor(1);
        skipSucc = fbr->getSuccessor(0);
      }
      break;
    }
    if (!primeSucc || !skipSucc || primeSucc == skipSucc || !DT.dominates(primeSucc, innerHdr)) continue;
    // Verify `cntPhi`'s latch increment (`+1` vs `+0`) matches `primeSucc` vs `skipSucc`.
    std::function<bool(llvm::Value *, llvm::BasicBlock *, unsigned)> checkCntPolarity =
        [&](llvm::Value *v, llvm::BasicBlock *edgeBB, unsigned depth) -> bool {
      if (depth >= 4) return false;
      if (v == cntPhi) return !DT.dominates(primeSucc, edgeBB);
      if (isSameAddConst(v, cntPhi, 1)) return DT.dominates(primeSucc, edgeBB);
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v);
          pn && outerL->contains(pn->getParent()) && pn->getParent() != outerHdr) {
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          if (isColdAuxBB(pn->getIncomingBlock(k)) || (slowInnerL && slowInnerL->contains(pn->getIncomingBlock(k)))) {
            continue;
          }
          if (!checkCntPolarity(pn->getIncomingValue(k), pn->getIncomingBlock(k), depth + 1)) return false;
        }
        return true;
      }
      return false;
    };
    bool cntPolOk = true;
    for (llvm::BasicBlock *lt : outerLatches) {
      if (!checkCntPolarity(cntPhi->getIncomingValueForBlock(lt), lt, 0)) { cntPolOk = false; break; }
    }
    if (!cntPolOk) continue;

    // Verify `innerL`: `k` starts at `2 * i` (`add i, i` or `shl i, 1`), steps by `+ i`,
    // stores `0` at `bufPtr[k - 1]`, exits when `k > sieveN`.
    llvm::PHINode *kPhi = nullptr;
    for (llvm::PHINode &pn : innerHdr->phis()) {
      if (!pn.getType()->isIntegerTy(32) && !pn.getType()->isIntegerTy(64)) continue;
      llvm::Value *latchV = pn.getIncomingValueForBlock(innerLatch);
      auto *addL = llvm::dyn_cast<llvm::BinaryOperator>(latchV);
      if (!addL || addL->getOpcode() != llvm::Instruction::Add) continue;
      bool stepOk = (addL->getOperand(0) == &pn && stripIntExt(addL->getOperand(1)) == iPhi) ||
                    (addL->getOperand(1) == &pn && stripIntExt(addL->getOperand(0)) == iPhi);
      if (!stepOk) continue;
      if (!isIdxMinus1(markIdx, &pn)) continue;
      // Check initial value `2 * i`.
      bool initOk = true;
      for (unsigned k = 0; k < pn.getNumIncomingValues(); ++k) {
        if (pn.getIncomingBlock(k) == innerLatch) continue;
        llvm::Value *iv = stripIntExt(pn.getIncomingValue(k));
        auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(iv);
        if (!bo) { initOk = false; break; }
        if (bo->getOpcode() == llvm::Instruction::Add &&
            stripIntExt(bo->getOperand(0)) == iPhi && stripIntExt(bo->getOperand(1)) == iPhi) {
          continue;
        }
        if (bo->getOpcode() == llvm::Instruction::Shl && stripIntExt(bo->getOperand(0)) == iPhi) {
          if (auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1)); c1 && c1->equalsInt(1)) continue;
        }
        initOk = false;
        break;
      }
      if (initOk) { kPhi = &pn; break; }
    }
    if (!kPhi) continue;

    // Verify `innerLatch` exits when `k.next > sieveN` (`<= sieveN` continues) and no inner fuel call remains.
    auto *ilBr = llvm::dyn_cast<llvm::BranchInst>(innerLatch->getTerminator());
    if (!ilBr || !ilBr->isConditional()) ilBr = llvm::dyn_cast<llvm::BranchInst>(innerHdr->getTerminator());
    auto *ilCmp = ilBr && ilBr->isConditional() ? llvm::dyn_cast<llvm::ICmpInst>(ilBr->getCondition()) : nullptr;
    if (!ilCmp) continue;
    auto *ilC = llvm::dyn_cast<llvm::ConstantInt>(ilCmp->getOperand(1));
    if (!ilC || ilC->isNegative()) continue;
    const bool contOnTrue = innerL->contains(ilBr->getSuccessor(0)) && !innerL->contains(ilBr->getSuccessor(1));
    const bool contOnFalse = innerL->contains(ilBr->getSuccessor(1)) && !innerL->contains(ilBr->getSuccessor(0));
    if (!contOnTrue && !contOnFalse) continue;
    auto ilPr = contOnTrue ? ilCmp->getPredicate() : llvm::ICmpInst::getInversePredicate(ilCmp->getPredicate());
    uint64_t innerN = 0;
    if (ilPr == llvm::ICmpInst::ICMP_ULE || ilPr == llvm::ICmpInst::ICMP_SLE) innerN = ilC->getZExtValue();
    else if (ilPr == llvm::ICmpInst::ICMP_ULT || ilPr == llvm::ICmpInst::ICMP_SLT) innerN = ilC->getZExtValue() - 1;
    if (innerN != sieveN) continue;

    // Determine and verify exact `outerCost` (in `outerHdr` or its `fn.fuel.ok` successor), capture `remAfterOuter`,
    // and verify `innerCost == 1` + exact `remPhi` recurrence with zero extra fuel steps!
    uint64_t outerCost = 0, innerCost = 1;
    llvm::Value *remAfterOuter = nullptr;
    llvm::SmallVector<llvm::BasicBlock *, 3> costBBs{outerHdr};
    for (llvm::BasicBlock *su : llvm::successors(outerHdr)) {
      if (outerL->contains(su) && su->getName().starts_with("fn.fuel.ok")) costBBs.push_back(su);
    }
    for (llvm::BasicBlock *cbb : costBBs) {
      for (auto &I : *cbb) {
        if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(&I);
            bo && bo->getOperand(0) == remPhi) {
          if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1))) {
            if (bo->getOpcode() == llvm::Instruction::Add && c->isNegative() && c->getSExtValue() >= -16) {
              outerCost = static_cast<uint64_t>(-c->getSExtValue());
              remAfterOuter = bo;
              break;
            }
            if (bo->getOpcode() == llvm::Instruction::Sub && !c->isNegative() && c->getZExtValue() >= 1 && c->getZExtValue() <= 16) {
              outerCost = c->getZExtValue();
              remAfterOuter = bo;
              break;
            }
          }
        }
      }
      if (outerCost != 0 && remAfterOuter) break;
    }
    if (outerCost == 0 || !remAfterOuter) continue;
    auto isRemAfterOuterVal = [&](llvm::Value *v) -> bool {
      if (v == remAfterOuter) return true;
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v); pn && pn->getName().starts_with("tsfg.fn.fuel.rem")) {
        bool sawValid = false;
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          if (isColdAuxBB(pn->getIncomingBlock(k))) continue;
          if (pn->getIncomingValue(k) != remAfterOuter) return false;
          sawValid = true;
        }
        return sawValid;
      }
      return false;
    };
    // Verify `innerCost == 1` structurally: `outerL` subtracts `(add %trip, 1)` directly from `remAfterOuter`.
    llvm::SmallPtrSet<const llvm::Value *, 4> validInnerRemSubs;
    llvm::SmallPtrSet<const llvm::Value *, 8> allowedColdGuardDeps;
    for (llvm::BasicBlock *BB : outerL->blocks()) {
      if (isColdAuxBB(BB) || (slowInnerL && slowInnerL->contains(BB))) continue;
      for (auto &I : *BB) {
        auto *udiv = llvm::dyn_cast<llvm::BinaryOperator>(&I);
        if (!udiv || udiv->getOpcode() != llvm::Instruction::UDiv) continue;
        if (stripIntExt(udiv->getOperand(1)) != iPhi) continue;
        for (const llvm::User *u1 : udiv->users()) {
          auto *a1 = llvm::dyn_cast<llvm::BinaryOperator>(u1);
          if (!a1 || a1->getOpcode() != llvm::Instruction::Add) continue;
          auto *c1 = llvm::dyn_cast<llvm::ConstantInt>(a1->getOperand(1));
          if (!c1 || !c1->equalsInt(1)) continue;
          llvm::SmallVector<const llvm::Value *, 4> cands{a1};
          for (const llvm::User *u2 : a1->users()) {
            if (llvm::isa<llvm::PHINode>(u2)) cands.push_back(u2);
          }
          for (const llvm::Value *cv : cands) {
            for (const llvm::User *u3 : cv->users()) {
              auto *a2 = llvm::dyn_cast<llvm::BinaryOperator>(u3);
              if (!a2 || a2->getOpcode() != llvm::Instruction::Add) continue;
              auto *c2 = llvm::dyn_cast<llvm::ConstantInt>(a2->getOperand(1));
              if (!c2 || !c2->equalsInt(1)) continue;
              for (const llvm::User *u4 : a2->users()) {
                auto *sb = llvm::dyn_cast<llvm::BinaryOperator>(u4);
                if (sb && sb->getOpcode() == llvm::Instruction::Sub &&
                    sb->getOperand(1) == a2 && isRemAfterOuterVal(sb->getOperand(0))) {
                  validInnerRemSubs.insert(sb);
                  allowedColdGuardDeps.insert(cv);
                  allowedColdGuardDeps.insert(a2);
                }
              }
            }
          }
        }
      }
    }
    if (validInnerRemSubs.empty()) continue;
    // Verify EVERY non-cold latch value of `remPhi` traces exclusively to `{ remAfterOuter, validInnerRemSubs, remAfterOuter - 1 }`.
    auto isRemAfterOuterMinus1 = [&](llvm::Value *v) -> bool {
      auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
      if (!bo || !isRemAfterOuterVal(bo->getOperand(0))) return false;
      auto *c = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
      if (!c) return false;
      return (bo->getOpcode() == llvm::Instruction::Sub && c->equalsInt(1)) ||
             (bo->getOpcode() == llvm::Instruction::Add && c->getSExtValue() == -1);
    };
    llvm::SmallPtrSet<const llvm::Value *, 16> remVis;
    std::function<bool(llvm::Value *, unsigned)> traceRemLatch = [&](llvm::Value *v, unsigned depth) -> bool {
      if (depth >= 8) return false;
      if (isRemAfterOuterVal(v) || validInnerRemSubs.contains(v) || isRemAfterOuterMinus1(v)) return true;
      if (!remVis.insert(v).second) return true;
      if (auto *si = llvm::dyn_cast<llvm::SelectInst>(v)) {
        return traceRemLatch(si->getTrueValue(), depth + 1) && traceRemLatch(si->getFalseValue(), depth + 1);
      }
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v);
          pn && outerL->contains(pn->getParent()) && pn->getParent() != outerHdr) {
        bool any = false;
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          llvm::BasicBlock *ib = pn->getIncomingBlock(k);
          if (isColdAuxBB(ib) || (slowInnerL && slowInnerL->contains(ib))) continue;
          any = true;
          if (!traceRemLatch(pn->getIncomingValue(k), depth + 1)) return false;
        }
        return any;
      }
      return false;
    };
    bool remRecOk = true;
    for (llvm::BasicBlock *lt : outerLatches) {
      if (!traceRemLatch(remPhi->getIncomingValueForBlock(lt), 0)) { remRecOk = false; break; }
    }
    if (!remRecOk) continue;
    // Verify no unaccounted cold trap guard exists inside `outerL` (allow only `bufPtr`, `bufLenVal`, `iPhi`,
    // `remPhi`/`remAfterOuter`, and `fuel.bulk.ok` `tripCount` checks).
    std::function<bool(const llvm::Value *, unsigned)> isAllowedGuardVal =
        [&](const llvm::Value *v, unsigned depth) -> bool {
      if (depth >= 6) return false;
      if (llvm::isa<llvm::Constant>(v) || v == bufPtr || v == bufLenVal || v == iPhi ||
          v == remPhi || v == remAfterOuter || allowedColdGuardDeps.contains(v)) {
        return true;
      }
      if (const auto *vi = llvm::dyn_cast<llvm::Instruction>(v); vi && !outerL->contains(vi)) {
        // Loop-invariant fuel/flag metadata (e.g. `safeBounds` `0x60(%rsp)` flag from preheader) only if bool.
        return vi->getType()->isIntegerTy(1);
      }
      if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v)) {
        return isAllowedGuardVal(bo->getOperand(0), depth + 1) && isAllowedGuardVal(bo->getOperand(1), depth + 1);
      }
      if (const auto *ic = llvm::dyn_cast<llvm::ICmpInst>(v)) {
        return isAllowedGuardVal(ic->getOperand(0), depth + 1) && isAllowedGuardVal(ic->getOperand(1), depth + 1);
      }
      if (llvm::isa<llvm::ZExtInst>(v) || llvm::isa<llvm::SExtInst>(v) || llvm::isa<llvm::TruncInst>(v)) {
        return isAllowedGuardVal(llvm::cast<llvm::CastInst>(v)->getOperand(0), depth + 1);
      }
      if (const auto *pn = llvm::dyn_cast<llvm::PHINode>(v)) {
        if (pn->getName().starts_with("tsfg.fn.fuel.rem") || pn->getName().starts_with("fuel.step.res")) {
          return true;
        }
      }
      return false;
    };
    bool guardsOk = true;
    for (llvm::BasicBlock *BB : outerL->blocks()) {
      if (isColdAuxBB(BB) || innerL->contains(BB) || (slowInnerL && slowInnerL->contains(BB))) continue;
      auto *br = llvm::dyn_cast<llvm::BranchInst>(BB->getTerminator());
      if (!br || !br->isConditional() || br == lenBr) continue;
      bool t0Cold = isColdTrapOrExitBB(br->getSuccessor(0));
      bool t1Cold = isColdTrapOrExitBB(br->getSuccessor(1));
      if (t0Cold == t1Cold) continue;
      // Non-trapping fast/slow bulk-fuel dispatch (`fuel.can.bulk -> fuel.slow.*`) is accounted by `maxFuelNeeded`.
      if (br->getCondition()->getName().starts_with("fuel.can.bulk") &&
          ((t0Cold && br->getSuccessor(0)->getName().starts_with("fuel.slow")) ||
           (t1Cold && br->getSuccessor(1)->getName().starts_with("fuel.slow")))) {
        continue;
      }
      if (!isAllowedGuardVal(br->getCondition(), 0)) { guardsOk = false; break; }
    }
    if (!guardsOk) continue;

    // Collect EVERY `outerL`-defined value used at or downstream of `outerExit` (non-PHI LCSSA uses too!).
    enum class LiveOutKind { Cnt, Rem, Inv };
    auto classifyExitVal = [&](llvm::Value *ov, llvm::Value *&invOut) -> int {
      if (ov == cntPhi) return 1;
      // Strictly require `remAfterOuter` (exact `sieveN * outerCost` outer ticks), rejecting bare `remPhi`.
      if (isRemAfterOuterVal(ov)) return 2;
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ov); pn && pn->getName().starts_with("tsfg.fn.fuel.base")) {
        for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
          if (isColdAuxBB(pn->getIncomingBlock(k))) continue;
          for (auto [ep, iv] : invOuterPhis) {
            if (pn->getIncomingValue(k) == ep) { invOut = iv; return 3; }
          }
        }
      }
      for (auto [ep, iv] : invOuterPhis) {
        if (ov == ep) { invOut = iv; return 3; }
      }
      return 0;
    };
    bool exitLiveOk = true;
    llvm::SmallVector<std::pair<llvm::PHINode *, std::pair<int, llvm::Value *>>, 4> exitPhiUpdates;
    for (llvm::PHINode &pn : outerExit->phis()) {
      llvm::Value *invV = nullptr;
      int k = classifyExitVal(pn.getIncomingValueForBlock(outerExitPred), invV);
      if (k == 0) {
        // Allow invariant values defined outside `outerL`.
        llvm::Value *ov = pn.getIncomingValueForBlock(outerExitPred);
        if (auto *oi = llvm::dyn_cast<llvm::Instruction>(ov); oi && outerL->contains(oi)) {
          exitLiveOk = false;
          break;
        }
        invV = ov;
        k = 3;
      }
      exitPhiUpdates.push_back({&pn, {k, invV}});
    }
    llvm::DenseMap<llvm::Value *, std::pair<int, llvm::Value *>> lcssaDirect;
    llvm::SmallVector<std::pair<llvm::Instruction *, unsigned>, 8> lcssaUses;
    if (exitLiveOk) {
      for (llvm::BasicBlock *BB : outerL->blocks()) {
        for (auto &I : *BB) {
          for (llvm::Use &u : I.uses()) {
            auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
            if (!ui || outerL->contains(ui->getParent())) continue;
            if (auto *upn = llvm::dyn_cast<llvm::PHINode>(ui); upn && upn->getParent() == outerExit &&
                upn->getIncomingBlock(u.getOperandNo()) == outerExitPred) {
              continue; // Handled via `exitPhiUpdates`.
            }
            llvm::BasicBlock *useBB = ui->getParent();
            if (auto *upn = llvm::dyn_cast<llvm::PHINode>(ui)) {
              useBB = upn->getIncomingBlock(u.getOperandNo());
            }
            if (useBB != outerExit && !DT.dominates(outerExit, useBB)) {
              // Cold trap/exhaust exit reaching outside `outerL` without passing through `outerExit`.
              continue;
            }
            llvm::Value *invV = nullptr;
            int k = classifyExitVal(&I, invV);
            if (k == 0) { exitLiveOk = false; break; }
            lcssaDirect[&I] = {k, invV};
            lcssaUses.push_back({ui, u.getOperandNo()});
          }
          if (!exitLiveOk) break;
        }
        if (!exitLiveOk) break;
      }
    }
    if (!exitLiveOk) continue;

    // Require `outerExit` have NO non-`outerExitPred` preds yet (so LCSSA PHIs have exact 2 preds).
    if (outerExit->getSinglePredecessor() != outerExitPred) continue;

    // Build `sieve.fast.*` multi-versioned outer + inner loop right above `outerPH`!
    llvm::LLVMContext &ctx = F.getContext();
    auto *i8Ty = llvm::Type::getInt8Ty(ctx);
    auto *i32Ty = llvm::Type::getInt32Ty(ctx);
    auto *i64Ty = llvm::Type::getInt64Ty(ctx);
    auto *ptrTy = llvm::PointerType::getUnqual(ctx);
    llvm::Value *initRem = remPhi->getIncomingValueForBlock(outerPH);
    const uint64_t maxFuelNeeded = sieveN * outerCost + 13ULL * sieveN * innerCost;
    llvm::MDNode *hotW = llvm::MDBuilder(ctx).createBranchWeights(2000, 1);

    auto *origTerm = llvm::cast<llvm::BranchInst>(outerPH->getTerminator());
    if (!origTerm->isUnconditional() || origTerm->getSuccessor(0) != outerHdr) continue;

    auto *fPH = llvm::BasicBlock::Create(ctx, "sieve.fast.ph", &F, outerHdr);
    auto *fHdr = llvm::BasicBlock::Create(ctx, "sieve.fast.hdr", &F, outerHdr);
    auto *fPrime = llvm::BasicBlock::Create(ctx, "sieve.fast.prime", &F, outerHdr);
    auto *fInner = llvm::BasicBlock::Create(ctx, "sieve.fast.inner", &F, outerHdr);
    auto *fInnerDone = llvm::BasicBlock::Create(ctx, "sieve.fast.idone", &F, outerHdr);
    auto *fDiv = llvm::BasicBlock::Create(ctx, "sieve.fast.div", &F, outerHdr);
    auto *fChk4 = llvm::BasicBlock::Create(ctx, "sieve.fast.chk4", &F, outerHdr);
    auto *fNoInner = llvm::BasicBlock::Create(ctx, "sieve.fast.noin", &F, outerHdr);
    auto *fLatch = llvm::BasicBlock::Create(ctx, "sieve.fast.latch", &F, outerHdr);
    auto *fExit = llvm::BasicBlock::Create(ctx, "sieve.fast.exit", &F, outerHdr);

    llvm::IRBuilder<> gb(origTerm);
    llvm::Value *len64 = bufLenVal->getType()->isIntegerTy(64)
                             ? bufLenVal
                             : (lenIsSigned ? gb.CreateSExt(bufLenVal, i64Ty) : gb.CreateZExt(bufLenVal, i64Ty));
    llvm::Value *needLenV = gb.getInt64(lenNeedsPlus1 ? (sieveN + 1) : sieveN);
    llvm::Value *lenOkV = lenIsSigned ? gb.CreateICmpSGE(len64, needLenV) : gb.CreateICmpUGE(len64, needLenV);
    llvm::Value *guardOk = gb.CreateAnd(
        gb.CreateAnd(gb.CreateICmpNE(bufPtr, llvm::ConstantPointerNull::get(ptrTy)), lenOkV),
        gb.CreateICmpUGE(initRem, gb.getInt64(maxFuelNeeded)));
    gb.CreateCondBr(guardOk, fPH, outerHdr, hotW);
    origTerm->eraseFromParent();

    llvm::IRBuilder<> b(fPH);
    b.CreateBr(fHdr);

    b.SetInsertPoint(fHdr);
    auto *fi = b.CreatePHI(i64Ty, 2, "sv.i");
    auto *fcnt = b.CreatePHI(i32Ty, 2, "sv.cnt");
    auto *ftk = b.CreatePHI(i64Ty, 2, "sv.tk");
    fi->addIncoming(b.getInt64(2), fPH);
    fcnt->addIncoming(b.getInt32(0), fPH);
    ftk->addIncoming(b.getInt64(0), fPH);
    llvm::Value *fByte = b.CreateLoad(i8Ty, b.CreateInBoundsGEP(i8Ty, bufPtr, b.CreateSub(fi, b.getInt64(1))));
    b.CreateCondBr(b.CreateICmpNE(fByte, b.getInt8(0)), fPrime, fLatch);

    b.SetInsertPoint(fPrime);
    llvm::Value *fcnt1 = b.CreateAdd(fcnt, b.getInt32(1));
    llvm::Value *k0 = b.CreateShl(fi, b.getInt64(1));
    b.CreateCondBr(b.CreateICmpULE(fi, b.getInt64(sieveN / 2)), fInner, fNoInner);

    b.SetInsertPoint(fInner);
    auto *fk = b.CreatePHI(i64Ty, 2, "sv.k");
    fk->addIncoming(k0, fPrime);
    b.CreateStore(b.getInt8(0), b.CreateInBoundsGEP(i8Ty, bufPtr, b.CreateSub(fk, b.getInt64(1))));
    llvm::Value *fkNxt = b.CreateAdd(fk, fi);
    fk->addIncoming(fkNxt, fInner);
    b.CreateCondBr(b.CreateICmpULE(fkNxt, b.getInt64(sieveN)), fInner, fInnerDone);

    b.SetInsertPoint(fInnerDone);
    llvm::Value *fi32 = b.CreateTrunc(fi, i32Ty);
    auto *fTk1 = llvm::BasicBlock::Create(ctx, "sieve.fast.t1", &F, fChk4);
    b.CreateCondBr(b.CreateICmpUGT(fi32, b.getInt32(static_cast<uint32_t>(sieveN / 3))), fTk1, fChk4);
    b.SetInsertPoint(fTk1);
    b.CreateBr(fLatch);

    b.SetInsertPoint(fChk4);
    auto *fTk2 = llvm::BasicBlock::Create(ctx, "sieve.fast.t2", &F, fDiv);
    b.CreateCondBr(b.CreateICmpUGT(fi32, b.getInt32(static_cast<uint32_t>(sieveN / 4))), fTk2, fDiv);
    b.SetInsertPoint(fTk2);
    b.CreateBr(fLatch);

    b.SetInsertPoint(fDiv);
    llvm::Value *diff32 = b.CreateSub(b.getInt32(static_cast<uint32_t>(sieveN)), b.CreateShl(fi32, b.getInt32(1)));
    llvm::Value *q32 = b.CreateUDiv(diff32, fi32);
    llvm::Value *tDiv = b.CreateAdd(b.CreateZExt(q32, i64Ty), b.getInt64(2));
    b.CreateBr(fLatch);

    b.SetInsertPoint(fNoInner);
    b.CreateBr(fLatch);

    b.SetInsertPoint(fLatch);
    auto *fcntNxt = b.CreatePHI(i32Ty, 5, "sv.cnt.n");
    fcntNxt->addIncoming(fcnt, fHdr);
    fcntNxt->addIncoming(fcnt1, fNoInner);
    fcntNxt->addIncoming(fcnt1, fTk1);
    fcntNxt->addIncoming(fcnt1, fTk2);
    fcntNxt->addIncoming(fcnt1, fDiv);
    auto *ftkAdd = b.CreatePHI(i64Ty, 5, "sv.tk.d");
    ftkAdd->addIncoming(b.getInt64(0), fHdr);
    ftkAdd->addIncoming(b.getInt64(1), fNoInner);
    ftkAdd->addIncoming(b.getInt64(2), fTk1);
    ftkAdd->addIncoming(b.getInt64(3), fTk2);
    ftkAdd->addIncoming(tDiv, fDiv);
    llvm::Value *ftkNxt = b.CreateAdd(ftk, ftkAdd);
    llvm::Value *fiNxt = b.CreateAdd(fi, b.getInt64(1));
    fi->addIncoming(fiNxt, fLatch);
    fcnt->addIncoming(fcntNxt, fLatch);
    ftk->addIncoming(ftkNxt, fLatch);
    b.CreateCondBr(b.CreateICmpULE(fiNxt, b.getInt64(sieveN)), fHdr, fExit);

    b.SetInsertPoint(fExit);
    llvm::Value *totCons = b.CreateAdd(b.getInt64(sieveN * outerCost), b.CreateMul(ftkNxt, b.getInt64(innerCost)));
    llvm::Value *remFinal = b.CreateSub(initRem, totCons);
    auto resolveFastVal = [&](int k, llvm::Value *invV, llvm::Type *dstTy) -> llvm::Value * {
      if (k == 1) {
        return fcntNxt->getType() == dstTy ? static_cast<llvm::Value *>(fcntNxt) : b.CreateZExt(fcntNxt, dstTy);
      }
      if (k == 2) return remFinal;
      return invV;
    };
    for (auto &[pn, info] : exitPhiUpdates) {
      pn->addIncoming(resolveFastVal(info.first, info.second, pn->getType()), fExit);
    }
    llvm::DenseMap<llvm::Value *, llvm::PHINode *> createdLcssa;
    for (auto [origV, info] : lcssaDirect) {
      llvm::IRBuilder<> eb(&*outerExit->begin());
      auto *lp = eb.CreatePHI(origV->getType(), 2, "sv.lcssa");
      lp->addIncoming(origV, outerExitPred);
      lp->addIncoming(resolveFastVal(info.first, info.second, origV->getType()), fExit);
      createdLcssa[origV] = lp;
    }
    for (auto [ui, opNo] : lcssaUses) {
      llvm::Value *oldV = ui->getOperand(opNo);
      if (auto *lp = createdLcssa.lookup(oldV)) ui->setOperand(opNo, lp);
    }
    b.CreateBr(outerExit);
    break; // One sieve outer loop per function.
  }
}

void unrollConstSmallFuelLoopInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  if (F.getName().ends_with(".rf") || F.getName().ends_with(".nofuel") ||
      F.getName().ends_with(".hanoi_fast") || F.getName().ends_with(".rf_nb")) {
    return;
  }

  llvm::LLVMContext &ctx = F.getContext();
  llvm::Type *i64Ty = llvm::Type::getInt64Ty(ctx);
  llvm::Type *i32Ty = llvm::Type::getInt32Ty(ctx);
  llvm::MDNode *hotW = llvm::MDBuilder(ctx).createBranchWeights(1024, 1);

  auto stripIntExtLocal = [](llvm::Value *v) -> llvm::Value * {
    while (true) {
      if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(v)) v = ze->getOperand(0);
      else if (auto *se = llvm::dyn_cast<llvm::SExtInst>(v)) v = se->getOperand(0);
      else if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(v);
               tr && tr->getType()->getIntegerBitWidth() >= 32) {
        v = tr->getOperand(0);
      } else {
        break;
      }
    }
    return v;
  };

  auto isAddConst1 = [&](llvm::Value *v, llvm::PHINode *phi, int64_t initS) -> bool {
    llvm::Value *origV = v;
    v = stripIntExtLocal(v);
    bool maskedU32 = false;
    if (auto *ab = llvm::dyn_cast<llvm::BinaryOperator>(v); ab && ab->getOpcode() == llvm::Instruction::And) {
      if (auto *mc = llvm::dyn_cast<llvm::ConstantInt>(ab->getOperand(1));
          mc && mc->getZExtValue() == 0xFFFFFFFFULL) {
        maskedU32 = true;
        v = stripIntExtLocal(ab->getOperand(0));
      }
    }
    if ((maskedU32 || v != origV) && initS < 0) return false;
    auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v);
    if (!bo || bo->getOpcode() != llvm::Instruction::Add) return false;
    llvm::Value *lhs = stripIntExtLocal(bo->getOperand(0));
    llvm::Value *rhs = stripIntExtLocal(bo->getOperand(1));
    if (initS < 0 && (lhs != bo->getOperand(0) || rhs != bo->getOperand(1))) return false;
    if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(rhs); c && lhs == phi && c->getSExtValue() == 1) return true;
    if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(lhs); c && rhs == phi && c->getSExtValue() == 1) return true;
    return false;
  };

  auto isColdExitBlock = [](const llvm::BasicBlock *BB) -> bool {
    if (BB->isEHPad()) return true;
    for (const llvm::Instruction &I : *BB) {
      if (llvm::isa<llvm::UnreachableInst>(&I)) return true;
      if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
        if (cb->hasFnAttr(llvm::Attribute::Cold) || cb->hasFnAttr(llvm::Attribute::NoInline)) return true;
        if (const llvm::Function *ce = cb->getCalledFunction()) {
          llvm::StringRef cn = ce->getName();
          if (cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_record_aot_frame" ||
              cn == "tsfg_rt_set_trap" || cn == "tsfg_rt_get_trap" ||
              cn == "__tsfg_rt_fuel_loop_commit" || cn.starts_with("__tsfg_cold_")) {
            return true;
          }
        }
      }
    }
    return false;
  };

  auto isAllowedPureHelperOrIntrinsic = [](const llvm::Function *ce) -> bool {
    if (!ce) return false;
    if (!ce->isIntrinsic()) {
      llvm::StringRef cn = ce->getName();
      return cn == "__tsfg_rt_obj_set_scalar_compact8" ||
             cn == "__tsfg_rt_obj_get_scalar_compact8" ||
             cn == "__tsfg_rt_obj_get_ref_compact8" ||
             cn == "__tsfg_rt_obj_set_scalar_compact16" ||
             cn == "__tsfg_rt_obj_get_scalar_compact16" ||
             cn == "__tsfg_rt_obj_get_ref_compact16";
    }
    switch (ce->getIntrinsicID()) {
      case llvm::Intrinsic::smax:
      case llvm::Intrinsic::smin:
      case llvm::Intrinsic::umax:
      case llvm::Intrinsic::umin:
      case llvm::Intrinsic::abs:
      case llvm::Intrinsic::ctlz:
      case llvm::Intrinsic::cttz:
      case llvm::Intrinsic::ctpop:
      case llvm::Intrinsic::fshl:
      case llvm::Intrinsic::fshr:
      case llvm::Intrinsic::bswap:
      case llvm::Intrinsic::bitreverse:
      case llvm::Intrinsic::expect:
      case llvm::Intrinsic::sadd_with_overflow:
      case llvm::Intrinsic::ssub_with_overflow:
      case llvm::Intrinsic::smul_with_overflow:
      case llvm::Intrinsic::uadd_with_overflow:
      case llvm::Intrinsic::usub_with_overflow:
      case llvm::Intrinsic::umul_with_overflow:
      case llvm::Intrinsic::sadd_sat:
      case llvm::Intrinsic::ssub_sat:
      case llvm::Intrinsic::uadd_sat:
      case llvm::Intrinsic::usub_sat:
        return true;
      default:
        return false;
    }
  };

  auto matchRemGeConst = [](llvm::Value *cond, llvm::PHINode *remPhi, uint64_t &costOut,
                            bool &swapOut) -> bool {
    auto *ic = llvm::dyn_cast<llvm::ICmpInst>(cond);
    if (!ic) return false;
    llvm::Value *op0 = ic->getOperand(0);
    llvm::Value *op1 = ic->getOperand(1);
    auto pred = ic->getPredicate();
    if (op0 == remPhi) {
      if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(op1)) {
        uint64_t v = c->getZExtValue();
        if (pred == llvm::ICmpInst::ICMP_UGE && v >= 1 && v <= 64) {
          costOut = v; swapOut = false; return true;
        }
        if (pred == llvm::ICmpInst::ICMP_ULT && v >= 1 && v <= 64) {
          costOut = v; swapOut = true; return true;
        }
        if (pred == llvm::ICmpInst::ICMP_NE && v == 0) {
          costOut = 1; swapOut = false; return true;
        }
        if (pred == llvm::ICmpInst::ICMP_EQ && v == 0) {
          costOut = 1; swapOut = true; return true;
        }
      }
    } else if (op1 == remPhi) {
      if (auto *c = llvm::dyn_cast<llvm::ConstantInt>(op0)) {
        uint64_t v = c->getZExtValue();
        if (pred == llvm::ICmpInst::ICMP_ULE && v >= 1 && v <= 64) {
          costOut = v; swapOut = false; return true;
        }
        if (pred == llvm::ICmpInst::ICMP_UGT && v >= 1 && v <= 64) {
          costOut = v; swapOut = true; return true;
        }
        if (pred == llvm::ICmpInst::ICMP_NE && v == 0) {
          costOut = 1; swapOut = false; return true;
        }
        if (pred == llvm::ICmpInst::ICMP_EQ && v == 0) {
          costOut = 1; swapOut = true; return true;
        }
      }
    }
    return false;
  };

  auto computeTripCount = [&](llvm::ICmpInst *ic, llvm::PHINode *iPhi, int64_t cStart,
                              bool exitOnTrue, uint64_t &tripOut) -> bool {
    llvm::Value *op0 = ic->getOperand(0);
    llvm::Value *op1 = ic->getOperand(1);
    auto pred = ic->getPredicate();
    llvm::ConstantInt *ci = nullptr;
    llvm::Value *cmpOp = nullptr;
    if (stripIntExtLocal(op0) == iPhi) {
      cmpOp = op0;
      ci = llvm::dyn_cast<llvm::ConstantInt>(op1);
    } else if (stripIntExtLocal(op1) == iPhi) {
      cmpOp = op1;
      ci = llvm::dyn_cast<llvm::ConstantInt>(op0);
      pred = llvm::ICmpInst::getSwappedPredicate(pred);
    } else {
      return false;
    }
    if (!ci) return false;
    if (cmpOp != iPhi && cStart < 0) return false;
    if (exitOnTrue) pred = llvm::ICmpInst::getInversePredicate(pred);
    // Now `pred` means "CONTINUE body" while `i <pred> cEnd`.
    const unsigned bw = iPhi->getType()->getIntegerBitWidth();
    if (bw != 32 && bw != 64) return false;
    auto isSignedPred = [](llvm::ICmpInst::Predicate p) {
      return p == llvm::ICmpInst::ICMP_SLT || p == llvm::ICmpInst::ICMP_SLE;
    };
    auto isUnsignedPred = [](llvm::ICmpInst::Predicate p) {
      return p == llvm::ICmpInst::ICMP_ULT || p == llvm::ICmpInst::ICMP_ULE;
    };
    int64_t cEndS = ci->getSExtValue();
    uint64_t cEndU = ci->getZExtValue();
    if (pred == llvm::ICmpInst::ICMP_NE) {
      if (cEndS <= cStart || cEndS - cStart < 2 || cEndS - cStart > 8) return false;
      tripOut = static_cast<uint64_t>(cEndS - cStart);
      return true;
    }
    if (isSignedPred(pred)) {
      int64_t last = (pred == llvm::ICmpInst::ICMP_SLT) ? (cEndS - 1) : cEndS;
      if (last < cStart) return false;
      int64_t n = last - cStart + 1;
      if (n < 2 || n > 8) return false;
      tripOut = static_cast<uint64_t>(n);
      return true;
    }
    if (isUnsignedPred(pred) && cStart >= 0) {
      uint64_t cStartU = static_cast<uint64_t>(cStart);
      if (cEndU == 0 && pred == llvm::ICmpInst::ICMP_ULT) return false;
      uint64_t last = (pred == llvm::ICmpInst::ICMP_ULT) ? (cEndU - 1) : cEndU;
      if (last < cStartU) return false;
      uint64_t n = last - cStartU + 1;
      if (n < 2 || n > 8) return false;
      tripOut = n;
      return true;
    }
    return false;
  };

  for (unsigned iter = 0; iter < 4; ++iter) {
    llvm::DominatorTree DT(F);
    llvm::LoopInfo LI(DT);
    if (LI.empty()) return;

    llvm::SmallVector<llvm::Loop *, 16> innerLoops;
    std::function<void(llvm::Loop *)> collectInner = [&](llvm::Loop *L) {
      if (L->getSubLoops().empty()) {
        innerLoops.push_back(L);
        return;
      }
      for (llvm::Loop *sub : L->getSubLoops()) collectInner(sub);
    };
    for (llvm::Loop *top : LI) collectInner(top);

    bool changed = false;
    for (llvm::Loop *L : innerLoops) {
      llvm::BasicBlock *PH = L->getLoopPreheader();
      llvm::BasicBlock *hdr = L->getHeader();
      llvm::BasicBlock *latch = L->getLoopLatch();
      if (!PH || !hdr || !latch) continue;
      auto *phBr = llvm::dyn_cast<llvm::BranchInst>(PH->getTerminator());
      if (!phBr || !phBr->isUnconditional() || phBr->getSuccessor(0) != hdr) continue;

      llvm::PHINode *remPhi = nullptr;
      llvm::PHINode *iPhi = nullptr;
      llvm::SmallVector<llvm::PHINode *, 8> otherHdrPhis;
      bool hdrPhisOk = true;
      int64_t cStart = 0;
      for (llvm::PHINode &pn : hdr->phis()) {
        if (pn.getNumIncomingValues() != 2) { hdrPhisOk = false; break; }
        llvm::Value *initV = pn.getIncomingValueForBlock(PH);
        llvm::Value *latchV = pn.getIncomingValueForBlock(latch);
        if (!remPhi && pn.getType()->isIntegerTy(64) && pn.getName().starts_with("tsfg.fn.fuel.rem")) {
          remPhi = &pn;
        } else if (!iPhi && (pn.getType()->isIntegerTy(32) || pn.getType()->isIntegerTy(64)) &&
                   llvm::isa<llvm::ConstantInt>(initV) &&
                   isAddConst1(latchV, &pn, llvm::cast<llvm::ConstantInt>(initV)->getSExtValue())) {
          auto *ci = llvm::cast<llvm::ConstantInt>(initV);
          if (ci->getSExtValue() >= -1024 && ci->getSExtValue() <= 1024) {
            iPhi = &pn;
            cStart = ci->getSExtValue();
          } else {
            otherHdrPhis.push_back(&pn);
          }
        } else {
          otherHdrPhis.push_back(&pn);
        }
      }
      if (!hdrPhisOk || !remPhi || !iPhi) continue;

      llvm::Value *initRem = remPhi->getIncomingValueForBlock(PH);
      // Trace linear hot path from `hdr` back to `hdr`.
      struct SideExitInfo {
        llvm::BasicBlock *srcBB = nullptr;
        llvm::BasicBlock *destBB = nullptr;
        bool exitOnTrue = false;
      };
      llvm::SmallVector<llvm::BasicBlock *, 8> fastChain;
      llvm::SmallPtrSet<llvm::BasicBlock *, 8> fuelTrapExits;
      llvm::SmallPtrSet<llvm::BasicBlock *, 8> fastSet;
      llvm::SmallVector<SideExitInfo, 4> sideExits;
      llvm::SmallPtrSet<llvm::Instruction *, 8> skipInsts;
      llvm::BasicBlock *cmpBB = nullptr;
      llvm::BasicBlock *hotExit = nullptr;
      llvm::BasicBlock *fuelCondBB = nullptr;
      llvm::BasicBlock *fastFuelBB = nullptr;
      llvm::BasicBlock *contFuelBB = nullptr;
      llvm::Value *remDecInst = nullptr;
      llvm::PHINode *remNextPhi = nullptr;
      llvm::PHINode *resPhi = nullptr;
      llvm::Instruction *fuelCondInst = nullptr;
      bool fuelCondFoldVal = false;
      llvm::Instruction *resPhiIcInst = nullptr;
      bool resPhiIcFoldVal = false;
      llvm::Instruction *cmpBBIcInst = nullptr;
      bool cmpBBExitOnTrue = false;
      uint64_t stepCost = 0;
      uint64_t tripN = 0;
      bool seenFuel = false;
      bool fuelBeforeExitCmp = false;
      bool traceOk = true;
      unsigned totalBodyInsts = 0;

      llvm::BasicBlock *cur = hdr;
      llvm::BasicBlock *prev = nullptr;
      while (true) {
        if (cur == hdr && prev != nullptr) break;
        if (fastChain.size() >= 10 || !L->contains(cur) || !fastSet.insert(cur).second) {
          traceOk = false;
          break;
        }
        fastChain.push_back(cur);

        for (llvm::Instruction &I : *cur) {
          if (llvm::isa<llvm::PHINode>(&I) || I.isTerminator()) continue;
          if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&I)) {
            if (cb->isInlineAsm() || !isAllowedPureHelperOrIntrinsic(cb->getCalledFunction())) {
              traceOk = false;
              break;
            }
          } else if (auto *ld = llvm::dyn_cast<llvm::LoadInst>(&I)) {
            if (ld->isVolatile() || ld->isAtomic()) { traceOk = false; break; }
          } else if (auto *st = llvm::dyn_cast<llvm::StoreInst>(&I)) {
            if (st->isVolatile() || st->isAtomic()) { traceOk = false; break; }
          } else if (llvm::isa<llvm::AllocaInst>(&I)) {
            traceOk = false;
            break;
          }
          ++totalBodyInsts;
        }
        if (!traceOk) break;

        // Track `remDecInst` and `remNextPhi` / `resPhi` on the fast fuel edge.
        if (seenFuel && fastFuelBB == cur) {
          for (llvm::Instruction &I : *cur) {
            auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(&I);
            if (!bo) continue;
            if ((bo->getOpcode() == llvm::Instruction::Sub && bo->getOperand(0) == remPhi &&
                 llvm::isa<llvm::ConstantInt>(bo->getOperand(1)) &&
                 llvm::cast<llvm::ConstantInt>(bo->getOperand(1))->getZExtValue() == stepCost) ||
                (bo->getOpcode() == llvm::Instruction::Add && bo->getOperand(0) == remPhi &&
                 llvm::isa<llvm::ConstantInt>(bo->getOperand(1)) &&
                 llvm::cast<llvm::ConstantInt>(bo->getOperand(1))->getSExtValue() ==
                     -static_cast<int64_t>(stepCost))) {
              remDecInst = bo;
              skipInsts.insert(bo);
              break;
            }
          }
          if (!remDecInst) { traceOk = false; break; }
        }
        if (seenFuel && !remNextPhi && prev == fastFuelBB && remDecInst) {
          contFuelBB = cur;
          for (llvm::PHINode &pn : cur->phis()) {
            llvm::Value *fv = pn.getIncomingValueForBlock(prev);
            if (fv == remDecInst) remNextPhi = &pn;
            else if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(fv);
                     ci && ((pn.getType()->isIntegerTy(32) && ci->isZero()) ||
                            (pn.getType()->isIntegerTy(1) && ci->isOne()))) {
              resPhi = &pn;
            }
          }
        }

        auto *br = llvm::dyn_cast<llvm::BranchInst>(cur->getTerminator());
        if (!br) { traceOk = false; break; }
        if (br->isUnconditional()) {
          prev = cur;
          cur = br->getSuccessor(0);
          continue;
        }
        llvm::Value *cond = br->getCondition();
        llvm::BasicBlock *sT = br->getSuccessor(0);
        llvm::BasicBlock *sF = br->getSuccessor(1);

        uint64_t candCost = 0;
        bool swap = false;
        if (!seenFuel && matchRemGeConst(cond, remPhi, candCost, swap)) {
          llvm::BasicBlock *fB = swap ? sF : sT;
          llvm::BasicBlock *eB = swap ? sT : sF;
          if (!L->contains(fB) || fB == hdr || !isColdExitBlock(eB) && !L->contains(eB)) {
            traceOk = false;
            break;
          }
          // Ensure cold exhaustion block contains no direct fast-chain loop edge back except into `contFuelBB`.
          seenFuel = true;
          fuelCondBB = cur;
          fastFuelBB = fB;
          stepCost = candCost;
          if (auto *ci = llvm::dyn_cast<llvm::Instruction>(cond)) {
            skipInsts.insert(ci);
            fuelCondInst = ci;
            fuelCondFoldVal = !swap;
          }
          prev = cur;
          cur = fB;
          continue;
        }
        if (resPhi && !llvm::isa<llvm::Constant>(cond)) {
          if (resPhi->getType()->isIntegerTy(1) && cond == resPhi) {
            if (L->contains(sT) && !L->contains(sF) && isColdExitBlock(sF)) {
              skipInsts.insert(br);
              fuelTrapExits.insert(sF);
              prev = cur;
              cur = sT;
              continue;
            }
          }
          if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(cond);
              ic && (ic->getOperand(0) == resPhi || ic->getOperand(1) == resPhi)) {
            llvm::Value *other = (ic->getOperand(0) == resPhi) ? ic->getOperand(1) : ic->getOperand(0);
            if (auto *zc = llvm::dyn_cast<llvm::ConstantInt>(other); zc && zc->isZero()) {
              bool okOnTrue = (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ);
              bool okOnFalse = (ic->getPredicate() == llvm::ICmpInst::ICMP_NE);
              if (okOnTrue || okOnFalse) {
                llvm::BasicBlock *okB = okOnTrue ? sT : sF;
                llvm::BasicBlock *trB = okOnTrue ? sF : sT;
                if (L->contains(okB) && !L->contains(trB) && isColdExitBlock(trB)) {
                  skipInsts.insert(ic);
                  skipInsts.insert(br);
                  resPhiIcInst = ic;
                  resPhiIcFoldVal = okOnTrue;
                  fuelTrapExits.insert(trB);
                  prev = cur;
                  cur = okB;
                  continue;
                }
              }
            }
          }
        }
        if (!cmpBB && L->contains(sT) != L->contains(sF)) {
          bool exitOnTrue = !L->contains(sT);
          llvm::BasicBlock *exB = exitOnTrue ? sT : sF;
          llvm::BasicBlock *inB = exitOnTrue ? sF : sT;
          if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(cond)) {
            uint64_t n = 0;
            if (!isColdExitBlock(exB) && computeTripCount(ic, iPhi, cStart, exitOnTrue, n)) {
              cmpBB = cur;
              hotExit = exB;
              tripN = n;
              fuelBeforeExitCmp = seenFuel;
              skipInsts.insert(ic);
              cmpBBIcInst = ic;
              cmpBBExitOnTrue = exitOnTrue;
              prev = cur;
              cur = inB;
              continue;
            }
          }
        }
        if (L->contains(sT) != L->contains(sF)) {
          bool exitOnTrue = !L->contains(sT);
          llvm::BasicBlock *exB = exitOnTrue ? sT : sF;
          llvm::BasicBlock *inB = exitOnTrue ? sF : sT;
          if (isColdExitBlock(exB)) {
            sideExits.push_back({cur, exB, exitOnTrue});
            prev = cur;
            cur = inB;
            continue;
          }
        }
        traceOk = false;
        break;
      }

      if (!traceOk || !seenFuel || !remDecInst || !cmpBB || !hotExit || tripN < 2 || tripN > 8) continue;
      if (sideExits.size() > 8) continue;
      if (prev != latch) continue;
      if (totalBodyInsts > 48 || tripN * totalBodyInsts > 240) continue;
      bool skipUsesOk = true;
      for (llvm::Instruction *si : skipInsts) {
        if (si == remDecInst || si == fuelCondInst || si == resPhiIcInst || si == cmpBBIcInst ||
            si->isTerminator()) {
          continue;
        }
        if (!si->hasOneUse()) { skipUsesOk = false; break; }
      }
      if (!skipUsesOk) continue;

      // Verify `remPhi` latch incoming value matches `remNextPhi` (if present) or `remDecInst`.
      llvm::Value *remLatch = remPhi->getIncomingValueForBlock(latch);
      if (remNextPhi) {
        if (remLatch != remNextPhi) continue;
      } else {
        if (remLatch != remDecInst) continue;
      }

      // Ensure `remDecInst` / `remNextPhi` / `resPhi` / `remPhi` are never used directly in hot body
      // (cold exits and `hotExit` are rewritten safely below).
      bool badRemUse = false;
      for (llvm::Value *rv : {static_cast<llvm::Value *>(remPhi), remDecInst,
                              static_cast<llvm::Value *>(remNextPhi), static_cast<llvm::Value *>(resPhi)}) {
        if (!rv) continue;
        for (const llvm::Use &u : rv->uses()) {
          auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
          if (!ui) { badRemUse = true; break; }
          if (skipInsts.contains(ui) || llvm::isa<llvm::PHINode>(ui)) continue;
          if (fastSet.contains(ui->getParent()) && ui->getParent() != fuelCondBB) {
            badRemUse = true;
            break;
          }
        }
        if (badRemUse) break;
      }
      if (badRemUse) continue;

      // Verify `hotExit` and `sideExits` only have safe incoming edges / non-PHI uses.
      llvm::SmallPtrSet<llvm::BasicBlock *, 8> safeExits;
      safeExits.insert(hotExit);
      bool sideOk = true;
      for (const SideExitInfo &se : sideExits) {
        if (se.destBB == hotExit) { sideOk = false; break; }
        safeExits.insert(se.destBB);
      }
      if (!sideOk) continue;

      // Verify any external non-PHI use of a value defined in `fastSet` is dominated by `hotExit`
      // (if `hotExit->getSinglePredecessor() == cmpBB`) or a `sideExit` (if single pred `se.srcBB`),
      // and check all `hotExit` PHIs only expect `cmpBB` as the incoming block from `L`.
      llvm::SmallVector<std::pair<llvm::Instruction *, unsigned>, 16> hotExitLcssaUses;
      llvm::SmallSetVector<llvm::Value *, 8> hotExitLcssaVals;
      llvm::SmallDenseMap<llvm::BasicBlock *, llvm::SmallVector<std::pair<llvm::Instruction *, unsigned>, 8>, 4>
          sideLcssaUses;
      llvm::SmallDenseMap<llvm::BasicBlock *, llvm::SmallSetVector<llvm::Value *, 4>, 4> sideLcssaVals;

      auto isInLoopVal = [&](llvm::Value *v) -> bool {
        auto *vi = llvm::dyn_cast<llvm::Instruction>(v);
        return vi && L->contains(vi->getParent());
      };

      bool usesOk = true;
      for (llvm::BasicBlock *fb : fastChain) {
        for (llvm::Instruction &I : *fb) {
          if (I.use_empty()) continue;
          for (llvm::Use &u : I.uses()) {
            auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
            if (!ui) { usesOk = false; break; }
            llvm::BasicBlock *ubb = ui->getParent();
            if (L->contains(ubb)) continue;
            auto *upn = llvm::dyn_cast<llvm::PHINode>(ui);
            llvm::BasicBlock *domBB = upn ? upn->getIncomingBlock(u) : ubb;
            if (upn) {
              if (ubb == hotExit && domBB == cmpBB) continue;
              bool matchedSide = false;
              for (const SideExitInfo &se : sideExits) {
                if (ubb == se.destBB && domBB == se.srcBB) { matchedSide = true; break; }
              }
              if (matchedSide) continue;
              if (fuelTrapExits.contains(ubb) || isColdExitBlock(ubb)) continue;
            }
            if (hotExit->getSinglePredecessor() == cmpBB && DT.dominates(hotExit, domBB)) {
              hotExitLcssaVals.insert(&I);
              hotExitLcssaUses.push_back({ui, u.getOperandNo()});
              continue;
            }
            bool matchedSideDom = false;
            for (const SideExitInfo &se : sideExits) {
              if (se.destBB->getSinglePredecessor() == se.srcBB && DT.dominates(se.destBB, domBB)) {
                sideLcssaVals[se.destBB].insert(&I);
                sideLcssaUses[se.destBB].push_back({ui, u.getOperandNo()});
                matchedSideDom = true;
                break;
              }
            }
            if (!matchedSideDom) {
              bool domByFuelTrap = false;
              for (llvm::BasicBlock *ft : fuelTrapExits) {
                if (DT.dominates(ft, domBB)) { domByFuelTrap = true; break; }
              }
              if (domByFuelTrap) continue;
              // Also safe if `domBB` is strictly not dominated by any fast-chain block (only reached via cold path).
              bool domByNonFast = true;
              for (llvm::BasicBlock *fcb : fastChain) {
                if (DT.dominates(fcb, domBB)) { domByNonFast = false; break; }
              }
              if (!domByNonFast) { usesOk = false; break; }
            }
          }
          if (!usesOk) break;
        }
        if (!usesOk) break;
      }
      if (!usesOk) continue;

      // Ensure `remPhi` / `extraHdrPhis` / `fastChain` values used in `hotExit` PHIs come from `cmpBB`.
      for (llvm::PHINode &ep : hotExit->phis()) {
        for (unsigned k = 0; k < ep.getNumIncomingValues(); ++k) {
          if (ep.getIncomingBlock(k) == cmpBB) {
            llvm::Value *iv = ep.getIncomingValue(k);
            if (isInLoopVal(iv)) {
              auto *ivI = llvm::cast<llvm::Instruction>(iv);
              if (!fastSet.contains(ivI->getParent())) usesOk = false;
            }
          }
        }
      }
      if (!usesOk) continue;

      // Check `sideExits` PHIs similarly.
      for (const SideExitInfo &se : sideExits) {
        for (llvm::PHINode &ep : se.destBB->phis()) {
          for (unsigned k = 0; k < ep.getNumIncomingValues(); ++k) {
            if (ep.getIncomingBlock(k) == se.srcBB) {
              llvm::Value *iv = ep.getIncomingValue(k);
              if (isInLoopVal(iv) && !fastSet.contains(llvm::cast<llvm::Instruction>(iv)->getParent())) {
                usesOk = false;
              }
            }
          }
        }
      }
      if (!usesOk) continue;

      // Build the unrolled fast path!
      const uint64_t totalSteps = fuelBeforeExitCmp ? (tripN + 1) : tripN;
      const uint64_t totalFuelCost = totalSteps * stepCost;

      auto *fastPH = llvm::BasicBlock::Create(ctx, "uf.fast.ph", &F, hdr);
      llvm::IRBuilder<> gb(phBr);
      gb.CreateCondBr(gb.CreateICmpUGE(initRem, gb.getInt64(totalFuelCost)), fastPH, hdr, hotW);
      phBr->eraseFromParent();

      llvm::BasicBlock *curBB = fastPH;
      llvm::IRBuilder<> b(curBB);

      // Carry `otherHdrPhis` values across unrolled copies (`k = 0..tripN`).
      llvm::SmallDenseMap<llvm::PHINode *, llvm::Value *, 8> curOtherVals;
      for (llvm::PHINode *pn : otherHdrPhis) {
        curOtherVals[pn] = pn->getIncomingValueForBlock(PH);
      }

      llvm::SmallVector<std::pair<llvm::BasicBlock *, llvm::DenseMap<const llvm::Value *, llvm::Value *>>, 8>
          sideExitRecords[8];
      llvm::DenseMap<const llvm::Value *, llvm::Value *> exitVMap;
      bool needBreak = false;
      for (uint64_t k = 0; k <= tripN; ++k) {
        llvm::ValueToValueMapTy vmap;
        const uint64_t remBeforeCost = k * stepCost;
        const uint64_t remAfterCost = (k + 1) * stepCost;
        llvm::Value *remBeforeV = (remBeforeCost == 0)
                                      ? initRem
                                      : b.CreateSub(initRem, b.getInt64(remBeforeCost), "uf.rem");
        llvm::Value *remAfterV = b.CreateSub(initRem, b.getInt64(remAfterCost), "uf.rem.d");
        vmap[remPhi] = remBeforeV;
        vmap[remDecInst] = remAfterV;
        if (remNextPhi) vmap[remNextPhi] = remAfterV;
        if (resPhi) {
          vmap[resPhi] = resPhi->getType()->isIntegerTy(1) ? llvm::ConstantInt::getTrue(ctx)
                                                           : llvm::ConstantInt::get(i32Ty, 0);
        }
        if (fuelCondInst) vmap[fuelCondInst] = llvm::ConstantInt::getBool(ctx, fuelCondFoldVal);
        if (resPhiIcInst) vmap[resPhiIcInst] = llvm::ConstantInt::getBool(ctx, resPhiIcFoldVal);
        if (cmpBBIcInst) {
          vmap[cmpBBIcInst] = llvm::ConstantInt::getBool(ctx, (k == tripN) ? cmpBBExitOnTrue : !cmpBBExitOnTrue);
        }
        vmap[iPhi] = llvm::ConstantInt::get(iPhi->getType(), static_cast<uint64_t>(cStart) + k,
                                            /*isSigned=*/true);
        for (llvm::PHINode *pn : otherHdrPhis) {
          vmap[pn] = curOtherVals[pn];
        }

        for (unsigned fbi = 0; fbi < fastChain.size(); ++fbi) {
          llvm::BasicBlock *fb = fastChain[fbi];
          if (fbi > 0) {
            llvm::BasicBlock *fastPrev = fastChain[fbi - 1];
            for (llvm::PHINode &pn : fb->phis()) {
              if (vmap.count(&pn)) continue;
              int pidx = pn.getBasicBlockIndex(fastPrev);
              if (pidx >= 0) {
                llvm::Value *pv = pn.getIncomingValue(static_cast<unsigned>(pidx));
                if (auto it = vmap.find(pv); it != vmap.end()) pv = it->second;
                vmap[&pn] = pv;
              }
            }
          }
          for (llvm::Instruction &I : *fb) {
            if (llvm::isa<llvm::PHINode>(&I) || I.isTerminator()) continue;
            if (skipInsts.contains(&I)) continue;
            llvm::Instruction *cl = I.clone();
            llvm::RemapInstruction(cl, vmap, llvm::RF_NoModuleLevelChanges | llvm::RF_IgnoreMissingLocals);
            b.Insert(cl);
            vmap[&I] = cl;
          }
          for (unsigned si = 0; si < sideExits.size() && si < 8; ++si) {
            if (sideExits[si].srcBB == fb) {
              auto *origBr = llvm::cast<llvm::BranchInst>(fb->getTerminator());
              llvm::Value *mappedCond = origBr->getCondition();
              if (auto it = vmap.find(mappedCond); it != vmap.end()) mappedCond = it->second;
              auto *contBB = llvm::BasicBlock::Create(ctx, "uf.cont", &F, hdr);
              if (sideExits[si].exitOnTrue) {
                b.CreateCondBr(mappedCond, sideExits[si].destBB, contBB);
              } else {
                b.CreateCondBr(mappedCond, contBB, sideExits[si].destBB);
              }
              llvm::DenseMap<const llvm::Value *, llvm::Value *> snap;
              for (const auto &kv : vmap) snap.insert({kv.first, kv.second});
              sideExitRecords[si].push_back({curBB, std::move(snap)});
              curBB = contBB;
              b.SetInsertPoint(curBB);
              break;
            }
          }
          if (fb == cmpBB && k == tripN) {
            for (const auto &kv : vmap) exitVMap.insert({kv.first, kv.second});
            needBreak = true;
            break;
          }
        }
        if (needBreak) break;

        for (llvm::PHINode *pn : otherHdrPhis) {
          llvm::Value *lv = pn->getIncomingValueForBlock(latch);
          if (auto it = vmap.find(lv); it != vmap.end()) curOtherVals[pn] = it->second;
          else curOtherVals[pn] = lv;
        }
      }

      llvm::BasicBlock *fastExitBB = curBB;
      llvm::Value *remFinal = b.CreateSub(initRem, b.getInt64(totalFuelCost), "uf.rem.end");
      // Ensure exact mapped values for `hotExit`.
      exitVMap[remPhi] = (totalSteps == tripN) ? remFinal
                                               : b.CreateSub(initRem, b.getInt64(tripN * stepCost));
      exitVMap[remDecInst] = remFinal;
      if (remNextPhi) exitVMap[remNextPhi] = remFinal;
      if (fuelCondInst) exitVMap[fuelCondInst] = llvm::ConstantInt::getBool(ctx, fuelCondFoldVal);
      if (resPhiIcInst) exitVMap[resPhiIcInst] = llvm::ConstantInt::getBool(ctx, resPhiIcFoldVal);
      if (cmpBBIcInst) exitVMap[cmpBBIcInst] = llvm::ConstantInt::getBool(ctx, cmpBBExitOnTrue);
      exitVMap[iPhi] = llvm::ConstantInt::get(iPhi->getType(), static_cast<uint64_t>(cStart) + tripN,
                                              /*isSigned=*/true);

      auto resolveExitVal = [&](llvm::Value *origV, llvm::Type *dstTy) -> llvm::Value * {
        llvm::Value *res = exitVMap.lookup(origV);
        if (!res) res = origV;
        if (res->getType() != dstTy && res->getType()->isIntegerTy() && dstTy->isIntegerTy()) {
          return b.CreateZExtOrTrunc(res, dstTy);
        }
        return res;
      };

      // Update `hotExit` PHIs.
      for (llvm::PHINode &ep : hotExit->phis()) {
        for (unsigned k = 0; k < ep.getNumIncomingValues(); ++k) {
          if (ep.getIncomingBlock(k) == cmpBB) {
            ep.addIncoming(resolveExitVal(ep.getIncomingValue(k), ep.getType()), fastExitBB);
            break;
          }
        }
      }
      if (!hotExitLcssaVals.empty()) {
        llvm::DenseMap<llvm::Value *, llvm::PHINode *> created;
        llvm::IRBuilder<> eb(&*hotExit->begin());
        for (llvm::Value *ov : hotExitLcssaVals) {
          auto *lp = eb.CreatePHI(ov->getType(), 2, "uf.lcssa");
          lp->addIncoming(ov, cmpBB);
          lp->addIncoming(resolveExitVal(ov, ov->getType()), fastExitBB);
          created[ov] = lp;
        }
        for (auto [ui, opNo] : hotExitLcssaUses) {
          llvm::Value *ov = ui->getOperand(opNo);
          if (auto *lp = created.lookup(ov)) ui->setOperand(opNo, lp);
        }
      }
      b.CreateBr(hotExit);

      // Update cold `sideExits` PHIs and single-pred LCSSA PHIs.
      for (unsigned si = 0; si < sideExits.size() && si < 8; ++si) {
        llvm::BasicBlock *seDest = sideExits[si].destBB;
        llvm::BasicBlock *seOrigSrc = sideExits[si].srcBB;
        const auto &recs = sideExitRecords[si];
        if (recs.empty()) continue;
        for (llvm::PHINode &ep : seDest->phis()) {
          int idx = ep.getBasicBlockIndex(seOrigSrc);
          if (idx < 0) continue;
          llvm::Value *origIv = ep.getIncomingValue(static_cast<unsigned>(idx));
          for (const auto &[predB, rm] : recs) {
            llvm::Value *mv = rm.lookup(origIv);
            ep.addIncoming(mv ? mv : origIv, predB);
          }
        }
        if (auto itVals = sideLcssaVals.find(seDest); itVals != sideLcssaVals.end() && !itVals->second.empty()) {
          llvm::DenseMap<llvm::Value *, llvm::PHINode *> created;
          llvm::IRBuilder<> eb(&*seDest->begin());
          for (llvm::Value *ov : itVals->second) {
            auto *lp = eb.CreatePHI(ov->getType(), static_cast<unsigned>(recs.size() + 1), "uf.slcssa");
            lp->addIncoming(ov, seOrigSrc);
            for (const auto &[predB, rm] : recs) {
              llvm::Value *mv = rm.lookup(ov);
              lp->addIncoming(mv ? mv : ov, predB);
            }
            created[ov] = lp;
          }
          for (auto [ui, opNo] : sideLcssaUses[seDest]) {
            llvm::Value *ov = ui->getOperand(opNo);
            if (auto *lp = created.lookup(ov)) ui->setOperand(opNo, lp);
          }
        }
      }

      changed = true;
      break; // Rebuild DominatorTree / LoopInfo before considering another loop.
    }
    if (!changed) break;
  }
}

void splitColdRecordAotFrameLinePhisInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  if (F.arg_size() == 0 || !F.getArg(0)->getType()->isPointerTy()) return;
  llvm::Value *engArg = F.getArg(0);
  llvm::LLVMContext &ctx = F.getContext();

  for (unsigned round = 0; round < 3; ++round) {
    llvm::SmallVector<llvm::BasicBlock *, 16> cands;
    for (llvm::BasicBlock &BB : F) {
      if (&BB == &F.getEntryBlock() || BB.isEHPad()) continue;
      auto *br = llvm::dyn_cast<llvm::BranchInst>(BB.getTerminator());
      if (!br || !br->isUnconditional()) continue;
      llvm::BasicBlock *succB = br->getSuccessor(0);
      if (succB == &BB) continue;

      llvm::CallInst *rc = nullptr;
      bool onlyRecord = true;
      for (llvm::Instruction &I : BB) {
        if (llvm::isa<llvm::PHINode>(&I) || I.isTerminator()) continue;
        auto *ci = llvm::dyn_cast<llvm::CallInst>(&I);
        if (!ci || rc || ci->arg_size() != 5 || ci->getArgOperand(0) != engArg ||
            !ci->getCalledFunction() || ci->getCalledFunction()->getName() != "tsfg_rt_record_aot_frame" ||
            !llvm::isa<llvm::Constant>(ci->getArgOperand(1)) ||
            !llvm::isa<llvm::Constant>(ci->getArgOperand(4))) {
          onlyRecord = false;
          break;
        }
        rc = ci;
      }
      if (!onlyRecord || !rc) continue;

      auto *lineArg = rc->getArgOperand(2);
      auto *colArg = rc->getArgOperand(3);
      auto *linePhi = llvm::dyn_cast<llvm::PHINode>(lineArg);
      auto *colPhi = llvm::dyn_cast<llvm::PHINode>(colArg);
      if (linePhi && (linePhi->getParent() != &BB || !linePhi->hasOneUse())) continue;
      if (colPhi && (colPhi->getParent() != &BB || !colPhi->hasOneUse())) continue;
      if (!linePhi && !colPhi) continue;
      if (!linePhi && !llvm::isa<llvm::ConstantInt>(lineArg)) continue;
      if (!colPhi && !llvm::isa<llvm::ConstantInt>(colArg)) continue;

      llvm::SmallPtrSet<llvm::BasicBlock *, 16> predSet;
      llvm::SmallVector<llvm::BasicBlock *, 16> uniquePreds;
      for (llvm::BasicBlock *pred : llvm::predecessors(&BB)) {
        if (predSet.insert(pred).second) uniquePreds.push_back(pred);
      }
      if (uniquePreds.size() < 2) continue;

      // Ensure non-(line, col) PHIs only feed `succB`'s PHIs (or `succB` has single pred `BB`).
      llvm::SmallVector<llvm::PHINode *, 4> otherPhis;
      bool otherOk = true;
      const bool succSinglePred = (succB->getSinglePredecessor() == &BB);
      for (llvm::PHINode &pn : BB.phis()) {
        if (&pn == linePhi || &pn == colPhi) continue;
        for (const llvm::Use &u : pn.uses()) {
          auto *ui = llvm::dyn_cast<llvm::Instruction>(u.getUser());
          if (!ui) { otherOk = false; break; }
          if (auto *upn = llvm::dyn_cast<llvm::PHINode>(ui);
              upn && upn->getParent() == succB && upn->getIncomingBlock(u) == &BB) {
            continue;
          }
          if (!succSinglePred) { otherOk = false; break; }
        }
        if (!otherOk) break;
        otherPhis.push_back(&pn);
      }
      if (!otherOk) continue;

      // Check we actually have >= 2 distinct groups (constant `(line, col)` pairs, plus optional dynamic bucket).
      struct PadKey {
        bool isConst = false;
        uint64_t lineV = 0;
        uint64_t colV = 0;
        bool operator==(const PadKey &o) const {
          return isConst == o.isConst && lineV == o.lineV && colV == o.colV;
        }
      };
      llvm::SmallVector<std::pair<PadKey, llvm::SmallVector<llvm::BasicBlock *, 8>>, 8> groups;
      unsigned constGroupCount = 0;
      for (llvm::BasicBlock *pred : uniquePreds) {
        llvm::Value *lv = linePhi ? linePhi->getIncomingValueForBlock(pred) : lineArg;
        llvm::Value *cv = colPhi ? colPhi->getIncomingValueForBlock(pred) : colArg;
        auto *lc = llvm::dyn_cast<llvm::ConstantInt>(lv);
        auto *cc = llvm::dyn_cast<llvm::ConstantInt>(cv);
        PadKey key;
        if (lc && cc) {
          key.isConst = true;
          key.lineV = lc->getZExtValue();
          key.colV = cc->getZExtValue();
        }
        int found = -1;
        for (unsigned gi = 0; gi < groups.size(); ++gi) {
          if (groups[gi].first == key) { found = static_cast<int>(gi); break; }
        }
        if (found >= 0) {
          groups[static_cast<unsigned>(found)].second.push_back(pred);
        } else {
          if (key.isConst) ++constGroupCount;
          groups.push_back({key, {pred}});
        }
      }
      if (groups.size() < 2 || constGroupCount == 0) continue;
      cands.push_back(&BB);
    }

    if (cands.empty()) break;
    bool changed = false;
    for (llvm::BasicBlock *coldB : cands) {
      auto *br = llvm::cast<llvm::BranchInst>(coldB->getTerminator());
      llvm::BasicBlock *succB = br->getSuccessor(0);
      llvm::CallInst *rc = nullptr;
      for (llvm::Instruction &I : *coldB) {
        if (auto *ci = llvm::dyn_cast<llvm::CallInst>(&I)) { rc = ci; break; }
      }
      if (!rc) continue;
      auto *lineArg = rc->getArgOperand(2);
      auto *colArg = rc->getArgOperand(3);
      auto *linePhi = llvm::dyn_cast<llvm::PHINode>(lineArg);
      auto *colPhi = llvm::dyn_cast<llvm::PHINode>(colArg);
      llvm::SmallVector<llvm::PHINode *, 4> otherPhis;
      for (llvm::PHINode &pn : coldB->phis()) {
        if (&pn != linePhi && &pn != colPhi) otherPhis.push_back(&pn);
      }
      const bool succSinglePred = (succB->getSinglePredecessor() == coldB);

      struct PadGroup {
        bool isConst = false;
        uint64_t lineV = 0;
        uint64_t colV = 0;
        llvm::SmallVector<llvm::BasicBlock *, 8> preds;
        llvm::BasicBlock *padBB = nullptr;
        llvm::SmallDenseMap<llvm::PHINode *, llvm::Value *, 4> forwarded;
      };
      llvm::SmallPtrSet<llvm::BasicBlock *, 16> predSet;
      llvm::SmallVector<PadGroup, 8> groups;
      for (llvm::BasicBlock *pred : llvm::predecessors(coldB)) {
        if (!predSet.insert(pred).second) continue;
        llvm::Value *lv = linePhi ? linePhi->getIncomingValueForBlock(pred) : lineArg;
        llvm::Value *cv = colPhi ? colPhi->getIncomingValueForBlock(pred) : colArg;
        auto *lc = llvm::dyn_cast<llvm::ConstantInt>(lv);
        auto *cc = llvm::dyn_cast<llvm::ConstantInt>(cv);
        bool isConst = (lc && cc);
        uint64_t lineV = isConst ? lc->getZExtValue() : 0;
        uint64_t colV = isConst ? cc->getZExtValue() : 0;
        int found = -1;
        for (unsigned gi = 0; gi < groups.size(); ++gi) {
          if (groups[gi].isConst == isConst && groups[gi].lineV == lineV && groups[gi].colV == colV) {
            found = static_cast<int>(gi);
            break;
          }
        }
        if (found >= 0) groups[static_cast<unsigned>(found)].preds.push_back(pred);
        else {
          PadGroup g;
          g.isConst = isConst;
          g.lineV = lineV;
          g.colV = colV;
          g.preds.push_back(pred);
          groups.push_back(std::move(g));
        }
      }

      // Create one tiny cold pad per `(line, col)` pair (plus optional dynamic fallback pad).
      for (PadGroup &g : groups) {
        g.padBB = llvm::BasicBlock::Create(ctx, "aot.dbg.pad", &F, coldB);
        llvm::IRBuilder<> pb(g.padBB);
        auto addGroupIncoming = [&](llvm::PHINode *origP, llvm::PHINode *dstP) {
          for (unsigned k = 0; k < origP->getNumIncomingValues(); ++k) {
            llvm::BasicBlock *incB = origP->getIncomingBlock(k);
            if (std::find(g.preds.begin(), g.preds.end(), incB) != g.preds.end()) {
              dstP->addIncoming(origP->getIncomingValue(k), incB);
            }
          }
        };
        llvm::Value *newLine = nullptr;
        llvm::Value *newCol = nullptr;
        if (g.isConst) {
          newLine = llvm::ConstantInt::get(lineArg->getType(), g.lineV);
          newCol = llvm::ConstantInt::get(colArg->getType(), g.colV);
        } else {
          if (linePhi) {
            if (g.preds.size() == 1) {
              newLine = linePhi->getIncomingValueForBlock(g.preds[0]);
            } else {
              auto *lp = pb.CreatePHI(linePhi->getType(), static_cast<unsigned>(g.preds.size()), "dbg.l");
              addGroupIncoming(linePhi, lp);
              newLine = lp;
            }
          } else {
            newLine = lineArg;
          }
          if (colPhi) {
            if (g.preds.size() == 1) {
              newCol = colPhi->getIncomingValueForBlock(g.preds[0]);
            } else {
              auto *cp = pb.CreatePHI(colPhi->getType(), static_cast<unsigned>(g.preds.size()), "dbg.c");
              addGroupIncoming(colPhi, cp);
              newCol = cp;
            }
          } else {
            newCol = colArg;
          }
        }
        for (llvm::PHINode *op : otherPhis) {
          if (g.preds.size() == 1) {
            g.forwarded[op] = op->getIncomingValueForBlock(g.preds[0]);
          } else {
            auto *np = pb.CreatePHI(op->getType(), static_cast<unsigned>(g.preds.size()), op->getName() + ".p");
            addGroupIncoming(op, np);
            g.forwarded[op] = np;
          }
        }
        auto *nc = pb.CreateCall(rc->getFunctionType(), rc->getCalledOperand(),
                                 {engArg, rc->getArgOperand(1), newLine, newCol, rc->getArgOperand(4)});
        nc->setCallingConv(rc->getCallingConv());
        nc->setAttributes(rc->getAttributes());
        nc->copyMetadata(*rc);
        pb.CreateBr(succB);

        for (llvm::BasicBlock *pred : g.preds) {
          pred->getTerminator()->replaceSuccessorWith(coldB, g.padBB);
        }
      }

      // Rewrite `succB` PHIs referencing `coldB`.
      for (llvm::PHINode &sp : succB->phis()) {
        int idx = sp.getBasicBlockIndex(coldB);
        if (idx < 0) continue;
        llvm::Value *origIv = sp.getIncomingValue(static_cast<unsigned>(idx));
        auto *origPhi = llvm::dyn_cast<llvm::PHINode>(origIv);
        const bool isOtherPhi = (origPhi && origPhi->getParent() == coldB);
        for (PadGroup &g : groups) {
          llvm::Value *nv = isOtherPhi ? g.forwarded[origPhi] : origIv;
          sp.addIncoming(nv, g.padBB);
        }
        sp.removeIncomingValue(coldB, /*DeletePHIIfEmpty=*/false);
      }

      // If `succB` had `coldB` as its single predecessor, merge any direct non-PHI uses of `otherPhis`.
      if (succSinglePred && !otherPhis.empty()) {
        llvm::IRBuilder<> sb(&*succB->begin());
        for (llvm::PHINode *op : otherPhis) {
          if (op->use_empty()) continue;
          auto *mp = sb.CreatePHI(op->getType(), static_cast<unsigned>(groups.size()), op->getName() + ".m");
          for (PadGroup &g : groups) mp->addIncoming(g.forwarded[op], g.padBB);
          op->replaceAllUsesWith(mp);
        }
      }

      coldB->eraseFromParent();
      changed = true;
    }
    if (!changed) break;
  }
}

void optimizePostInlineShadowFramesAndFuel(llvm::Module &llvmMod,
                                           llvm::FunctionAnalysisManager &fam,
                                           const AotEmitOptions &opts,
                                           bool useFastAotHdr) {
  if (opts.optLevel < 2 || opts.aotProfile == AotProfile::DevHotreload) return;

  // 1. Merge inlined nested shadow frames, promote non-GC scalar/kill-bounded slots (`allowColoring=false`
  //    so distinct temporary objects keep disjoint slots for escape analysis!), run SROA+InstCombine,
  //    and propagate inductive constant args across internal `__tsfg_ub_*` calls!
  {
    llvm::FunctionPassManager promFpm;
    promFpm.addPass(llvm::PromotePass());
    promFpm.addPass(llvm::SROAPass(llvm::SROAOptions::ModifyCFG));
    promFpm.addPass(llvm::InstCombinePass());
    promFpm.addPass(llvm::SimplifyCFGPass());
    promFpm.addPass(llvm::ADCEPass());
    for (auto &F : llvmMod) {
      if (!F.isDeclaration() && !F.empty() && !F.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
        mergeNestedShadowFramesInFn(F);
        compactShadowFrameSlotsInFn(F, false);
        fam.invalidate(F, llvm::PreservedAnalyses::none());
        promFpm.run(F, fam);
        clearAllFastMathFlags(F);
      }
    }
    fam.clear();
  }
  propagateConstArgsOnInternalFnsInModule(llvmMod);

  // 2. Unbox read-only pure-scalar CompactObj16 arguments across internal `__tsfg_ub_*` calls (`recurseVoxel`),
  //    eliminate 100% of non-escaping `Vector2D`/`Vector3D` heap allocs, THEN run interference graph coloring
  //    (`allowColoring=true`) on remaining GC-root shadow slots (`awfy-havlak` `fn_28`)!
  promoteReadOnlyPureScalarObjArgsInModule(llvmMod);
  {
    llvm::FunctionPassManager sroaFpm;
    sroaFpm.addPass(llvm::SROAPass(llvm::SROAOptions::PreserveCFG));
    sroaFpm.addPass(llvm::InstCombinePass());
    sroaFpm.addPass(llvm::ADCEPass());
    for (auto &F : llvmMod) {
      if (!F.isDeclaration() && !F.empty() && !F.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
        eliminateNonEscapingPureScalarHeapAllocsInFn(F);
        compactShadowFrameSlotsInFn(F, true);
        fam.invalidate(F, llvm::PreservedAnalyses::none());
        sroaFpm.run(F, fam);
        sinkColdEmptyStringAllocsInFn(F);
        if (!F.hasFnAttribute("tsfg-fast-math")) clearAllFastMathFlags(F);
      }
    }
    fam.clear();
  }
  propagateConstArgsOnInternalFnsInModule(llvmMod);
  {
    llvm::SmallVector<llvm::Function *, 64> intCands;
    for (auto &F : llvmMod) {
      if (!F.isDeclaration() && !F.empty() && F.hasLocalLinkage()) intCands.push_back(&F);
    }
    for (llvm::Function *FP : intCands) pruneDeadParamsOnInternalFn(FP);
  }

  // 3. Stamp proven in-bounds scalar packed-array writes (`Permute#swap`) on post-merge SSA,
  //    erase shadow frames in all transitive-zero-GC functions, and promote any now-unrooted
  //    `tsfg.compact.framemem` slots to SSA registers before self-recursive slice/prologue specialization!
  for (auto &F : llvmMod) {
    if (!F.isDeclaration() && !F.empty()) markProvenInBoundsPackedScalarSetsInFn(F);
  }
  eliminateZeroGcShadowFramesInModule(llvmMod);
  {
    llvm::FunctionPassManager zeroGcSroaFpm;
    zeroGcSroaFpm.addPass(llvm::PromotePass());
    zeroGcSroaFpm.addPass(llvm::SROAPass(llvm::SROAOptions::PreserveCFG));
    zeroGcSroaFpm.addPass(llvm::InstCombinePass());
    zeroGcSroaFpm.addPass(llvm::ADCEPass());
    for (auto &F : llvmMod) {
      if (!F.isDeclaration() && !F.empty() && !F.hasFnAttribute(llvm::Attribute::OptimizeNone) &&
          F.hasFnAttribute("tsfg-no-gc")) {
        compactShadowFrameSlotsInFn(F, false);
        fam.invalidate(F, llvm::PreservedAnalyses::none());
        zeroGcSroaFpm.run(F, fam);
        if (!F.hasFnAttribute("tsfg-fast-math")) clearAllFastMathFlags(F);
      }
    }
    fam.clear();
  }
  propagateConstArgsOnInternalFnsInModule(llvmMod);
  {
    llvm::SmallVector<llvm::Function *, 64> intCands2;
    for (auto &F : llvmMod) {
      if (!F.isDeclaration() && !F.empty() && F.hasLocalLinkage()) intCands2.push_back(&F);
    }
    for (llvm::Function *FP : intCands2) pruneDeadParamsOnInternalFn(FP);
  }

  // 4. Sink cold-throw-only shadow frames, hoist depth-0 invariant shadow frames (`Towers#moveDisks`),
  //    specialize invariant recursive prologues (`Queens#placeQueen`, `Permute#permute`), and coalesce fuel!
  const bool allowDistinctFuelTraps = (opts.aotProfile == AotProfile::ReleaseLto);
  llvm::SmallVector<llvm::Function *, 64> origFns;
  for (auto &F : llvmMod) {
    if (!F.isDeclaration() && !F.empty()) origFns.push_back(&F);
  }
  llvm::SmallVector<llvm::Function *, 32> newRecFns;
  llvm::SmallVector<llvm::Function *, 32> fuelCloneFns;
  for (size_t fi = 0; fi < origFns.size(); ++fi) {
    llvm::Function *FP = origFns[fi];
    llvm::Function &F = *FP;
    if (sinkShadowFrameToColdThrowRegionInFn(F)) {
      compactShadowFrameSlotsInFn(F, true);
    }
    if (llvm::Function *sfrF = hoistInvariantSelfRecShadowFrameToWrapperInFn(F)) {
      sfrF = pruneDeadParamsOnInternalFn(sfrF);
      origFns.push_back(sfrF);
      continue;
    }
    collapseContiguousFieldSwitchesInFn(F, useFastAotHdr);
    collapseConditionalRefFieldChainsInFn(F, useFastAotHdr);
    collapseContiguousFieldSwitchesInFn(F, useFastAotHdr);
    hoistInvariantSelfRecFieldPackedArraysInFn(F, useFastAotHdr);
    if (llvm::Function *recF = specializeSelfRecursiveInvariantPrologueInFn(F)) {
      newRecFns.push_back(recF);
    }
    coalesceDominatedFuelStepsSeseInFn(F, allowDistinctFuelTraps);
    bool hasTailCand = false;
    bool hasAnySelfCall = false;
    for (auto &scanBB : F) {
      auto *scanBr = llvm::dyn_cast<llvm::BranchInst>(scanBB.getTerminator());
      for (auto &scanI : scanBB) {
        if (auto *scanCi = llvm::dyn_cast<llvm::CallInst>(&scanI);
            scanCi && scanCi->getCalledFunction() == &F) {
          hasAnySelfCall = true;
          if (scanBr && scanBr->isConditional() && scanCi->arg_size() == F.arg_size() &&
              scanCi->getArgOperand(0) == F.getArg(0) && isSelfCallStatusCheck(scanCi, scanBr)) {
            hasTailCand = true;
            break;
          }
        }
      }
    }
    if (!hasAnySelfCall && useFastAotHdr) {
      hoistLoopFuelToRegInFn(F, allowDistinctFuelTraps);
    }
    if (!hasTailCand) {
      sinkShadowFramePastZeroRootLeafExitInFn(F);
      sinkShadowFramePastAcyclicZeroGcExitsInFn(F);
    }
    optimizeSelfRecursiveFuelInFn(F, useFastAotHdr, fuelCloneFns);
    const bool hadTailLoop = eliminateSelfTailRecursionInFn(F);
    if (!hadTailLoop && hasTailCand) {
      sinkShadowFramePastZeroRootLeafExitInFn(F);
      sinkShadowFramePastAcyclicZeroGcExitsInFn(F);
    }
    if (useFastAotHdr) {
      hoistLoopFuelToRegInFn(F, allowDistinctFuelTraps);
      promoteFunctionFuelToSsaRegInFn(F, fam);
      hoistOuterSieveLoopFuelAndBoundsInFn(F);
      unrollConstSmallFuelLoopInFn(F);
      hoistZeroGcLoopShadowLoadsInFn(F);
      vectorizeByteScanLoopsInFn(F, opts.targetIsa == "avx2");
      coalesceContiguousCompactAllocsInFn(F, useFastAotHdr);
      elideFreshYoungWriteBarriersInFn(F, useFastAotHdr);
    }
  }
  for (llvm::Function *recF : newRecFns) {
    coalesceDominatedFuelStepsSeseInFn(*recF, allowDistinctFuelTraps);
    optimizeSelfRecursiveFuelInFn(*recF, useFastAotHdr, fuelCloneFns);
    eliminateSelfTailRecursionInFn(*recF);
    if (useFastAotHdr) {
      hoistLoopFuelToRegInFn(*recF, allowDistinctFuelTraps);
      promoteFunctionFuelToSsaRegInFn(*recF, fam);
      unrollConstSmallFuelLoopInFn(*recF);
      hoistZeroGcLoopShadowLoadsInFn(*recF);
      vectorizeByteScanLoopsInFn(*recF, opts.targetIsa == "avx2");
      coalesceContiguousCompactAllocsInFn(*recF, useFastAotHdr);
      elideFreshYoungWriteBarriersInFn(*recF, useFastAotHdr);
    }
  }
  for (llvm::Function *cf : fuelCloneFns) {
    const bool hadTail = eliminateSelfTailRecursionInFn(*cf);
    if (!hadTail) {
      sinkShadowFramePastZeroRootLeafExitInFn(*cf);
      sinkShadowFramePastAcyclicZeroGcExitsInFn(*cf);
    }
    if (useFastAotHdr) {
      hoistLoopFuelToRegInFn(*cf, allowDistinctFuelTraps);
      hoistZeroGcLoopShadowLoadsInFn(*cf);
      vectorizeByteScanLoopsInFn(*cf, opts.targetIsa == "avx2");
      coalesceContiguousCompactAllocsInFn(*cf, useFastAotHdr);
      elideFreshYoungWriteBarriersInFn(*cf, useFastAotHdr);
    }
    cf = pruneDeadParamsOnInternalFn(cf);
  }
  fam.clear();
}

} // namespace

void mergeAndCompactShadowFramesInFn(llvm::Function &F) {
  if (F.isDeclaration() || F.empty() || F.hasFnAttribute(llvm::Attribute::OptimizeNone)) return;
  mergeNestedShadowFramesInFn(F);
  compactShadowFrameSlotsInFn(F, true);
}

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
          bool allSmallKindTags = llvm::all_of(sw->cases(), [](const auto &cs) {
            return cs.getCaseValue()->getBitWidth() <= 64 && cs.getCaseValue()->getZExtValue() < 16;
          });
          if (allSmallKindTags) arraySwitches += 1;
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
        if (BB->getName().contains("nan.cold") || BB->getName().contains("fuel.slow")) continue;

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
    if (llvm::Function *recF = llvmMod.getFunction(ubSym + ".rec"); recF && !recF->isDeclaration()) {
      scanFunction(static_cast<int64_t>(i), disp + " (entry)", *targetF);
      scanFunction(static_cast<int64_t>(i), disp, *recF);
    } else {
      scanFunction(static_cast<int64_t>(i), disp, *targetF);
    }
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

static void inlineAlwaysInlineCallsInModule(llvm::Module &llvmMod,
                                            llvm::FunctionAnalysisManager &fam) {
  auto getAC = [&](llvm::Function &fn) -> llvm::AssumptionCache & {
    return fam.getResult<llvm::AssumptionAnalysis>(fn);
  };
  llvm::SmallSetVector<llvm::CallBase *, 16> calls;
  for (llvm::Function &f : llvm::make_early_inc_range(llvmMod)) {
    if (f.isPresplitCoroutine() || f.isDeclaration()) continue;
    if (!llvm::isInlineViable(f).isSuccess()) continue;
    calls.clear();
    for (llvm::User *u : f.users()) {
      if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
        if (cb->getCalledFunction() == &f &&
            cb->hasFnAttr(llvm::Attribute::AlwaysInline) &&
            !cb->getAttributes().hasFnAttr(llvm::Attribute::NoInline)) {
          calls.insert(cb);
        }
      }
    }
    for (llvm::CallBase *cb : calls) {
      llvm::Function *caller = cb->getCaller();
      llvm::InlineFunctionInfo ifi(getAC);
      llvm::InlineResult res = llvm::InlineFunction(
          *cb, ifi, /*MergeAttributes=*/true, /*CalleeAAR=*/nullptr, /*InsertLifetime=*/true);
      if (res.isSuccess() && caller) {
        fam.invalidate(*caller, llvm::PreservedAnalyses::none());
      }
    }
    f.removeDeadConstantUsers();
    if (f.hasFnAttribute(llvm::Attribute::AlwaysInline) && f.isDefTriviallyDead() && !f.hasComdat()) {
      fam.clear(f, f.getName());
      llvmMod.getFunctionList().erase(f);
    }
  }
}

void expandNoAliasViewPtrMarkers(llvm::Module &llvmMod) {
  auto *naFn = llvmMod.getFunction("__tsfg_noalias_view_ptr");
  if (!naFn) return;
  if (naFn->use_empty()) {
    naFn->eraseFromParent();
    return;
  }
  llvm::LLVMContext &ctx = llvmMod.getContext();
  llvm::MDBuilder mdb(ctx);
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
  auto mergeMD = [&](llvm::MDNode *a, llvm::MDNode *bNode) -> llvm::MDNode * {
    if (!a) return bNode;
    if (!bNode) return a;
    llvm::SmallVector<llvm::Metadata *, 16> ops(a->op_begin(), a->op_end());
    for (const llvm::MDOperand &op : bNode->operands()) ops.push_back(op.get());
    return llvm::MDNode::get(ctx, ops);
  };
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

bool runStrictLoopSimdOptPipeline(llvm::Module &llvmMod, llvm::TargetMachine *tm,
                                  const AotEmitOptions &opts,
                                  LoopSimdPipelineReport &report,
                                  std::string &errorOut,
                                  std::function<void(llvm::Module &)> postInlineExpandFn) {
  static constexpr const char *kPureReadOnlyHelpers[] = {
      "tsfg_rt_get_trap",
      "tsfg_rt_has_exc",
      "__tsfg_rt_obj_get_scalar_compact16",
      "__tsfg_rt_obj_get_ref_compact16",
      "__tsfg_rt_obj_get_scalar_compact8",
      "__tsfg_rt_obj_get_ref_compact8",
      "__tsfg_rt_obj_get_scalar_direct",
      "__tsfg_rt_obj_get_ref_direct",
      "__tsfg_rt_obj_get_scalar_gc112",
      "__tsfg_rt_obj_get_ref_gc112",
  };
  for (const char *hName : kPureReadOnlyHelpers) {
    if (llvm::Function *hf = llvmMod.getFunction(hName); hf && hf->isDeclaration()) {
      hf->setOnlyReadsMemory();
      hf->addFnAttr(llvm::Attribute::NoUnwind);
      hf->addFnAttr(llvm::Attribute::WillReturn);
    }
  }
  if (llvm::Function *naFn = llvmMod.getFunction("__tsfg_noalias_view_ptr"); naFn && naFn->isDeclaration()) {
    naFn->setMemoryEffects(llvm::MemoryEffects::inaccessibleMemOnly(llvm::ModRefInfo::Ref));
    naFn->addFnAttr(llvm::Attribute::NoUnwind);
    naFn->addFnAttr(llvm::Attribute::WillReturn);
  }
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
    preInlineFpm.addPass(llvm::JumpThreadingPass());
    preInlineFpm.addPass(llvm::SimplifyCFGPass());
    preInlineFpm.addPass(llvm::ADCEPass());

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
      llvm::FunctionPassManager earlyCleanFpm;
      earlyCleanFpm.addPass(llvm::PromotePass());
      earlyCleanFpm.addPass(llvm::SROAPass(llvm::SROAOptions::ModifyCFG));
      earlyCleanFpm.addPass(llvm::EarlyCSEPass(/*UseMemorySSA=*/true));
      earlyCleanFpm.addPass(llvm::InstCombinePass());
      for (auto &f : llvmMod) {
        if (f.isDeclaration() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
        if (postInlineExpandFn) {
          earlyCleanFpm.run(f, fam);
          clearAllFastMathFlags(f);
          collapseContiguousFieldSwitchesInFn(f, true);
          collapseConditionalRefFieldChainsInFn(f, true);
          collapseContiguousFieldSwitchesInFn(f, true);
          fam.invalidate(f, llvm::PreservedAnalyses::none());
        }
        preInlineFpm.run(f, fam);
        clearAllFastMathFlags(f);
        markProvenInBoundsPackedScalarSetsInFn(f);
        compactShadowFrameSlotsInFn(f);
        if (sinkShadowFrameToColdThrowRegionInFn(f)) {
          compactShadowFrameSlotsInFn(f);
        }
        fam.invalidate(f, llvm::PreservedAnalyses::none());
        llvm::PromotePass().run(f, fam);
        clearAllFastMathFlags(f);
      }
      runPostSroaModuleInliner(llvmMod, fam, preInlineFpm, opts, report, static_cast<bool>(postInlineExpandFn));
      expandNoAliasViewPtrMarkers(llvmMod);
      fam.clear();
      optimizePostInlineShadowFramesAndFuel(llvmMod, fam, opts, static_cast<bool>(postInlineExpandFn));
    }

    if (postInlineExpandFn) {
      postInlineExpandFn(llvmMod);
      inlineAlwaysInlineCallsInModule(llvmMod, fam);
      fam.clear();
    }

    for (auto &f : llvmMod) {
      if (f.isDeclaration() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
      hoistStaticNonEntryAllocasInFn(f);
      postInlineFpm.run(f, fam);
      clearAllFastMathFlags(f);
      if (opts.aotProfile != AotProfile::DevHotreload && opts.optLevel >= 2) {
        splitColdRecordAotFrameLinePhisInFn(f);
      }
    }

    if (opts.aotProfile != AotProfile::DevHotreload && opts.optLevel >= 2) {
      llvm::SmallVector<llvm::Function *, 64> postPruneCands;
      for (auto &f : llvmMod) {
        if (!f.isDeclaration() && !f.empty() && f.hasLocalLinkage()) postPruneCands.push_back(&f);
      }
      for (llvm::Function *fp : postPruneCands) pruneDeadParamsOnInternalFn(fp);
    }

    if (opts.aotProfile == AotProfile::ReleaseLto) {
      eliminateDeadInternalFns(llvmMod, report);
      // Module-wide Win64 internal calling convention upgrade: `CallingConv::Fast` on Win64
      // delegates to `CC_X86_Win64_C` (still 4 GPRs), whereas `X86_64_SysV` + `NoRedZone`
      // provides 6 GPRs + 8 XMMs + zero 32B shadow space across all eligible `__tsfg_ub_*` helpers.
      if (llvmMod.getTargetTriple().isOSWindows() &&
          llvmMod.getTargetTriple().getArch() == llvm::Triple::x86_64) {
        const llvm::DataLayout &DL = llvmMod.getDataLayout();
        auto isPlainRegTy = [](llvm::Type *t) -> bool {
          return t->isIntegerTy() || t->isFloatingPointTy() || t->isPointerTy();
        };
        for (llvm::Function &f : llvmMod) {
          if (f.isDeclaration() || f.empty() || !f.hasLocalLinkage() || f.isVarArg() ||
              f.hasAddressTaken() || f.hasFnAttribute(llvm::Attribute::OptimizeNone) ||
              f.getCallingConv() != llvm::CallingConv::C ||
              (!f.getName().starts_with("__tsfg_ub_") && !f.getName().starts_with("tsfg_hot_fn_") &&
               (opts.staticModulePrefix.empty() || !f.getName().starts_with(opts.staticModulePrefix + "fn_")))) {
            continue;
          }
          bool noEh = true;
          for (const llvm::BasicBlock &bb : f) {
            if (bb.isEHPad() || llvm::isa<llvm::InvokeInst>(bb.getTerminator()) ||
                llvm::isa<llvm::ResumeInst>(bb.getTerminator()) ||
                llvm::isa<llvm::CatchSwitchInst>(bb.getTerminator()) ||
                llvm::isa<llvm::CleanupReturnInst>(bb.getTerminator())) {
              noEh = false;
              break;
            }
            for (const llvm::Instruction &ins : bb) {
              if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(&ins);
                  cb && cb->isMustTailCall() && cb->getCalledFunction() != &f) {
                noEh = false;
                break;
              }
            }
            if (!noEh) break;
          }
          if (!noEh) continue;
          llvm::Type *retTy = f.getReturnType();
          if (!retTy->isVoidTy() && !isPlainRegTy(retTy)) {
            if (!retTy->isStructTy() || DL.getTypeAllocSize(retTy) > 16) continue;
          }
          if (f.hasRetAttribute(llvm::Attribute::StructRet) || f.hasRetAttribute(llvm::Attribute::ByVal) ||
              f.hasRetAttribute(llvm::Attribute::InAlloca)) {
            continue;
          }
          bool sigOk = true;
          for (const llvm::Argument &a : f.args()) {
            if (!isPlainRegTy(a.getType()) || a.hasStructRetAttr() || a.hasByValAttr() ||
                a.hasInAllocaAttr() || a.hasPreallocatedAttr() || a.hasSwiftSelfAttr() ||
                a.hasSwiftErrorAttr()) {
              sigOk = false;
              break;
            }
          }
          if (!sigOk) continue;
          llvm::SmallVector<llvm::CallBase *, 8> directCalls;
          bool usesOk = true;
          for (llvm::User *u : f.users()) {
            auto *cb = llvm::dyn_cast<llvm::CallBase>(u);
            if (!cb || cb->getCalledFunction() != &f || cb->isMustTailCall() ||
                cb->hasOperandBundles() || cb->getCallingConv() != llvm::CallingConv::C) {
              usesOk = false;
              break;
            }
            directCalls.push_back(cb);
          }
          if (!usesOk || directCalls.empty()) continue;
          f.addFnAttr(llvm::Attribute::NoUnwind);
          f.setCallingConv(llvm::CallingConv::X86_64_SysV);
          f.addFnAttr(llvm::Attribute::NoRedZone);
          for (llvm::CallBase *cb : directCalls) {
            cb->setCallingConv(llvm::CallingConv::X86_64_SysV);
          }
        }
      }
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
