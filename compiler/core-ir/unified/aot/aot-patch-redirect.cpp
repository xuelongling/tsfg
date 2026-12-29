// SPDX-License-Identifier: MIT
// Phase 6 S11: Three-Tier AOT Compilation Profiles (`dev-hotreload`, `release-patchable`,
// `release-lto`), 64-Byte Cache-Aligned Flat `PatchRedirectTable`, Pure-Scalar No-GC Frame
// Analysis, and Post-`SROA`/`Mem2Reg` LLVM Module Inliner + `release-lto` Internalization/DCE.
#include "aot-patch-redirect.h"
#include "aot-module-ctx.h"

#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/Analysis/AssumptionCache.h"
#include "llvm/Analysis/InlineCost.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/TargetTransformInfo.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/GlobalVariable.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/LoopUtils.h"

#include <algorithm>
#include <cstdio>

namespace tsfg::unified::aot {

namespace {

void markExportedGv(llvm::GlobalValue *gv, bool isWin64) {
  if (isWin64) {
    gv->setDLLStorageClass(llvm::GlobalValue::DLLExportStorageClass);
  } else {
    gv->setVisibility(llvm::GlobalValue::DefaultVisibility);
  }
}

void stampStrictFnAttrs(llvm::Function &f, const char *cpu, const char *features) {
  f.addFnAttr("target-cpu", cpu);
  f.addFnAttr("target-features", features);
  f.addFnAttr("no-trapping-math", "true");
  f.addFnAttr("fp-contract", "off");
}

void markColdAdminSection(llvm::Function *fn, bool isWin64, bool isWasm32, bool isMachO) {
  fn->addFnAttr(llvm::Attribute::Cold);
  if (!isWasm32 && !isMachO) {
    fn->setSection(isWin64 ? ".text$cold" : ".text.unlikely");
  }
}

void clearFastMathFlagsInFn(llvm::Function &f) {
  if (f.hasFnAttribute("tsfg-fast-math")) return;
  for (auto &bb : f) {
    for (auto &inst : bb) {
      if (llvm::isa<llvm::FPMathOperator>(&inst)) {
        inst.setFastMathFlags(llvm::FastMathFlags{});
      }
    }
  }
}

bool isPureScalarNoGcType(llvm::StringRef t) {
  t = t.trim();
  if (t.empty()) return false;
  if (t == "void" || t == "undefined" || t == "Vec2f" || t == "ScratchArena" || isScratchSpanType(t)) return true;
  return t == "i8" || t == "i16" || t == "i32" || t == "i64" || t == "isize" ||
         t == "u8" || t == "u16" || t == "u32" || t == "u64" || t == "usize" ||
         t == "f16" || t == "f32" || t == "f64" || t == "number" ||
         t == "bool" || t == "boolean";
}

void scanEscapedExpr(const HirExpr *e, const HirProgram &prog, std::set<uint32_t> &out) {
  if (!e) return;
  if ((e->kind == "closure" || e->kind == "fn_ref") && !e->target.empty()) {
    auto it = prog.fnIndexById.find(e->target);
    if (it != prog.fnIndexById.end()) out.insert(static_cast<uint32_t>(it->second));
  }
  scanEscapedExpr(e->left.get(), prog, out);
  scanEscapedExpr(e->right.get(), prog, out);
  scanEscapedExpr(e->cond.get(), prog, out);
  scanEscapedExpr(e->thenExpr.get(), prog, out);
  scanEscapedExpr(e->elseExpr.get(), prog, out);
  scanEscapedExpr(e->receiver.get(), prog, out);
  for (const auto &a : e->args) scanEscapedExpr(a.get(), prog, out);
  for (const auto &p : e->props) scanEscapedExpr(p.value.get(), prog, out);
}

void scanEscapedStmt(const HirStmt &s, const HirProgram &prog, std::set<uint32_t> &out) {
  scanEscapedExpr(s.expr.get(), prog, out);
  if (s.init) scanEscapedStmt(*s.init, prog, out);
  scanEscapedExpr(s.cond.get(), prog, out);
  scanEscapedExpr(s.update.get(), prog, out);
  for (const auto &st : s.thenStmts) scanEscapedStmt(st, prog, out);
  for (const auto &st : s.elseStmts) scanEscapedStmt(st, prog, out);
  for (const auto &st : s.body) scanEscapedStmt(st, prog, out);
  for (const auto &cs : s.cases) {
    scanEscapedExpr(cs.test.get(), prog, out);
    for (const auto &st : cs.body) scanEscapedStmt(st, prog, out);
  }
  for (const auto &st : s.catchBody) scanEscapedStmt(st, prog, out);
  for (const auto &st : s.finallyBody) scanEscapedStmt(st, prog, out);
}

bool checkPureScalarExpr(const HirExpr *e, const HirProgram &prog, uint32_t selfIdx,
                         const std::vector<bool> &emitFnMask,
                         const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                         const std::vector<bool> &pureMask,
                         bool allowDirectCalls) {
  if (!e) return true;
  if (!isPureScalarNoGcType(e->type)) return false;
  const llvm::StringRef k = e->kind;
  if (k == "int_lit" || k == "float_lit" || k == "bool_lit" || k == "undef" || k == "undef_lit" || k == "local") {
    return true;
  }
  if (k == "unary") {
    if (e->op == "typeof") return false;
    return checkPureScalarExpr(e->left.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "binary") {
    if (!e->left || !e->right) return false;
    if (!isPureScalarNoGcType(e->left->type) || !isPureScalarNoGcType(e->right->type)) return false;
    return checkPureScalarExpr(e->left.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarExpr(e->right.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "ternary") {
    return checkPureScalarExpr(e->cond.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarExpr(e->thenExpr.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarExpr(e->elseExpr.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "assign") {
    if (!e->left || e->left->kind != "local" || !isPureScalarNoGcType(e->left->type)) return false;
    return checkPureScalarExpr(e->right.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "update") {
    return e->left && e->left->kind == "local" && isPureScalarNoGcType(e->left->type);
  }
  if (k == "cast" || k == "convert") {
    return checkPureScalarExpr(e->left.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "math_op") {
    for (const auto &a : e->args) {
      if (!checkPureScalarExpr(a.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    }
    return true;
  }
  if (k == "call" && !e->target.empty()) {
    if (!allowDirectCalls) return false;
    auto it = prog.fnIndexById.find(e->target);
    if (it == prog.fnIndexById.end()) return false;
    uint32_t calleeIdx = static_cast<uint32_t>(it->second);
    (void)selfIdx;
    if (calleeIdx >= emitFnMask.size() || !emitFnMask[calleeIdx]) return false;
    if (patchSlotByFnIdx.count(calleeIdx)) return false;
    if (!pureMask[calleeIdx]) return false;
    for (const auto &a : e->args) {
      if (!checkPureScalarExpr(a.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    }
    return true;
  }
  if (k == "vec_op" && e->ownerType == "Vec2f") {
    for (const auto &a : e->args) {
      if (!checkPureScalarExpr(a.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    }
    return true;
  }
  if (k == "prop_get" && e->receiver && (e->receiver->type == "Vec2f" || isScratchSpanType(e->receiver->type))) {
    return checkPureScalarExpr(e->receiver.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if ((k == "elem_get" || k == "elem_set") && e->receiver && isScratchSpanType(e->receiver->type)) {
    if (!checkPureScalarExpr(e->receiver.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    if (e->left && !checkPureScalarExpr(e->left.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    if (e->right && !checkPureScalarExpr(e->right.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    for (const auto &a : e->args) {
      if (!checkPureScalarExpr(a.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    }
    return true;
  }
  if (k == "scratch_op" && (e->op == "alloc_span" || e->op == "with_scratch_expr")) {
    if (e->left && !checkPureScalarExpr(e->left.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    for (const auto &a : e->args) {
      if (!checkPureScalarExpr(a.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    }
    return true;
  }
  return false;
}

bool checkPureScalarStmts(const std::vector<HirStmt> &stmts, const HirProgram &prog, uint32_t selfIdx,
                          const std::vector<bool> &emitFnMask,
                          const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                          const std::vector<bool> &pureMask,
                          bool allowDirectCalls);

bool checkPureScalarStmt(const HirStmt &s, const HirProgram &prog, uint32_t selfIdx,
                         const std::vector<bool> &emitFnMask,
                         const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                         const std::vector<bool> &pureMask,
                         bool allowDirectCalls) {
  if (s.freshEnv) return false;
  const llvm::StringRef k = s.kind;
  if (k == "empty" || k == "break" || k == "continue") return true;
  if (k == "var") {
    if (s.captured || s.envSlot >= 0 || !isPureScalarNoGcType(s.type)) return false;
    return checkPureScalarExpr(s.expr.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "expr" || k == "return") {
    return checkPureScalarExpr(s.expr.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "scratch_scope" || k == "labeled") {
    return checkPureScalarStmts(s.body, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "block") {
    return checkPureScalarStmts(s.body, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "if") {
    return checkPureScalarExpr(s.cond.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarStmts(s.thenStmts, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarStmts(s.elseStmts, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "while" || k == "do_while") {
    return checkPureScalarExpr(s.cond.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarStmts(s.body, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "for") {
    if (s.init && !checkPureScalarStmt(*s.init, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) {
      return false;
    }
    return checkPureScalarExpr(s.cond.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarExpr(s.update.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls) &&
           checkPureScalarStmts(s.body, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls);
  }
  if (k == "switch") {
    if (!checkPureScalarExpr(s.expr.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    for (const auto &cs : s.cases) {
      if (!checkPureScalarExpr(cs.test.get(), prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
      if (!checkPureScalarStmts(cs.body, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
    }
    return true;
  }
  return false;
}

bool checkPureScalarStmts(const std::vector<HirStmt> &stmts, const HirProgram &prog, uint32_t selfIdx,
                          const std::vector<bool> &emitFnMask,
                          const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                          const std::vector<bool> &pureMask,
                          bool allowDirectCalls) {
  for (const auto &s : stmts) {
    if (!checkPureScalarStmt(s, prog, selfIdx, emitFnMask, patchSlotByFnIdx, pureMask, allowDirectCalls)) return false;
  }
  return true;
}

bool targetFeaturesCompatible(const llvm::Function &caller, const llvm::Function &callee) {
  auto getAttr = [](const llvm::Function &f, llvm::StringRef k) -> llvm::StringRef {
    return f.hasFnAttribute(k) ? f.getFnAttribute(k).getValueAsString() : llvm::StringRef();
  };
  if (callee.hasFnAttribute("tsfg-fast-math") && !caller.hasFnAttribute("tsfg-fast-math")) {
    return false;
  }
  return getAttr(caller, "target-features") == getAttr(callee, "target-features") &&
         getAttr(caller, "target-cpu") == getAttr(callee, "target-cpu") &&
         getAttr(caller, "fp-contract") == getAttr(callee, "fp-contract");
}

size_t estimateFullExpandExtraInsts(const llvm::Function &f) {
  size_t extra = 0;
  for (const auto &bb : f) {
    for (const auto &inst : bb) {
      const auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst);
      if (!cb) continue;
      const llvm::Function *ce = cb->getCalledFunction();
      if (!ce) continue;
      llvm::StringRef cn = ce->getName();
      if (cn == "tsfg_rt_alloc_obj" || cn == "tsfg_rt_alloc_array" ||
          cn == "tsfg_rt_alloc_packed_array" || cn == "tsfg_rt_array_push") {
        extra += 45;
      } else if (cn == "__tsfg_rt_alloc_compact_obj" || cn == "__tsfg_rt_packed_arr_push") {
        extra += 16;
      } else if (cn == "__tsfg_rt_packed_arr_pop") {
        extra += 14;
      } else if (cn == "tsfg_rt_array_get" || cn == "tsfg_rt_array_set") {
        extra += 38;
      } else if (cn.starts_with("tsfg_rt_map_") || cn.starts_with("tsfg_rt_set_")) {
        extra += 28;
      } else if (cn == "tsfg_rt_obj_set_ref" || cn == "__tsfg_rt_obj_set_ref_gc112" ||
                 cn == "__tsfg_rt_obj_set_ref_compact16" || cn == "__tsfg_rt_obj_set_ref_compact8" ||
                 cn == "__tsfg_rt_obj_set_ref_direct") {
        extra += 12;
      } else if (cn == "tsfg_rt_fuel_step" || cn == "tsfg_rt_push_shadow_frame" ||
                 cn == "tsfg_rt_pop_shadow_frame" || cn == "tsfg_rt_obj_get_scalar" ||
                 cn == "tsfg_rt_obj_get_ref" || cn == "tsfg_rt_obj_set_scalar" ||
                 cn == "tsfg_rt_obj_type_id" || cn == "tsfg_rt_array_len" ||
                 cn.starts_with("__tsfg_rt_obj_") || cn.starts_with("tsfg_rt_string_view_")) {
        extra += 6;
      }
    }
  }
  return extra;
}

size_t estimateNetInlineExtraInsts(const llvm::Function &f) {
  size_t extra = 0;
  for (const auto &bb : f) {
    for (const auto &inst : bb) {
      const auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst);
      if (!cb) continue;
      const llvm::Function *ce = cb->getCalledFunction();
      if (!ce) continue;
      llvm::StringRef cn = ce->getName();
      if (cn == "tsfg_rt_alloc_obj" || cn == "tsfg_rt_alloc_array" ||
          cn == "tsfg_rt_alloc_packed_array" || cn == "tsfg_rt_array_push") {
        extra += 32;
      } else if (cn == "__tsfg_rt_alloc_compact_obj" || cn == "__tsfg_rt_packed_arr_push") {
        extra += 12;
      } else if (cn == "__tsfg_rt_packed_arr_pop") {
        extra += 10;
      } else if (cn == "tsfg_rt_array_get" || cn == "tsfg_rt_array_set") {
        extra += 28;
      } else if (cn.starts_with("tsfg_rt_map_") || cn.starts_with("tsfg_rt_set_")) {
        extra += 20;
      } else if (cn == "tsfg_rt_obj_set_ref" || cn == "__tsfg_rt_obj_set_ref_gc112") {
        extra += 8;
      }
    }
  }
  return extra;
}

size_t countFnInstructions(const llvm::Function &f) {
  size_t n = 0;
  for (const auto &bb : f) n += bb.size();
  return n + estimateFullExpandExtraInsts(f);
}

uint64_t sumEntryStaticAllocaBytes(const llvm::Function &f) {
  if (f.isDeclaration() || f.empty()) return 0;
  const llvm::DataLayout &dl = f.getDataLayout();
  uint64_t total = 0;
  for (const auto &inst : f.getEntryBlock()) {
    if (const auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&inst)) {
      if (auto sz = ai->getAllocationSize(dl)) {
        total += sz->getFixedValue();
      }
    }
  }
  return total;
}

} // namespace

uint64_t computeSignatureHashU64(const HirFunction &hf, std::string &hexOut) {
  llvm::StringRef raw = !hf.signatureHash.empty()
                            ? llvm::StringRef(hf.signatureHash)
                            : (!hf.signatureKey.empty() ? llvm::StringRef(hf.signatureKey)
                                                        : llvm::StringRef(hf.id));
  std::array<uint8_t, 32> digest = digestOrHash32(raw);
  uint64_t val = 0;
  for (int i = 0; i < 8; ++i) {
    val |= (static_cast<uint64_t>(digest[static_cast<size_t>(i)]) << (8 * i));
  }
  char buf[17];
  std::snprintf(buf, sizeof(buf), "%016llx", static_cast<unsigned long long>(val));
  hexOut.assign(buf, 16);
  return val;
}

PatchRedirectPlan buildPatchRedirectPlan(const HirProgram &prog,
                                         const AotEmitOptions &opts,
                                         const std::vector<bool> &emitFnMask,
                                         const std::vector<bool> &vmTierFnMask,
                                         bool isPartialEmit,
                                         const std::map<std::string, std::string> &fnSymById) {
  PatchRedirectPlan plan;
  if (opts.aotProfile != AotProfile::ReleasePatchable || isPartialEmit) {
    return plan;
  }
  plan.enabled = true;

  const bool isStaticMod = !opts.staticModulePrefix.empty();
  const std::string &P = opts.staticModulePrefix;

  std::set<std::string> allOrigFnSyms;
  for (const auto &kv : fnSymById) {
    allOrigFnSyms.insert(kv.second);
  }

  auto isSymTaken = [&](const std::string &sym) -> bool {
    return sym.empty() || allOrigFnSyms.count(sym) != 0 || plan.exportSymToSlot.count(sym) != 0;
  };

  auto allocUniqueStubSym = [&](uint32_t slot) -> std::string {
    std::string base = isStaticMod ? (P + "patch_stub_" + std::to_string(slot))
                                   : ("tsfg_patch_stub_" + std::to_string(slot));
    if (!isSymTaken(base)) return base;
    for (uint32_t k = 1;; ++k) {
      std::string cand = base + "_" + std::to_string(k);
      if (!isSymTaken(cand)) return cand;
    }
  };

  auto addBoundary = [&](uint32_t fidx, const std::string &boundaryName, const std::string &exportSym,
                         bool isSys) {
    if (fidx >= prog.functions.size()) return;
    if (!emitFnMask[fidx] && !vmTierFnMask[fidx]) return;
    const auto &hf = prog.functions[fidx];
    if (hf.kind == "gpu_kernel") return;
    auto sit = fnSymById.find(hf.id);
    if (sit == fnSymById.end()) return;

    auto existing = plan.slotByFnIdx.find(fidx);
    if (existing != plan.slotByFnIdx.end()) {
      if (!exportSym.empty() && exportSym != sit->second && !isSymTaken(exportSym)) {
        plan.exportSymToSlot[exportSym] = existing->second;
      }
      if (isSys) plan.slots[existing->second].isSystem = true;
      return;
    }

    uint32_t slot = static_cast<uint32_t>(plan.slots.size());
    const bool exportSymUsable =
        !exportSym.empty() && exportSym != sit->second && !isSymTaken(exportSym);
    std::string stubSym = exportSymUsable ? exportSym : allocUniqueStubSym(slot);
    PatchRedirectSlotInfo info;
    info.slot = slot;
    info.fnIdx = fidx;
    info.paramCount = static_cast<uint32_t>(hf.params.size());
    info.sigHash = computeSignatureHashU64(hf, info.sigHashHex);
    info.fnName = boundaryName;
    info.origFnSym = sit->second;
    info.stubSym = stubSym;
    info.isSystem = isSys || hf.kind == "ecs_system" || hf.ecsSystem.has_value();

    plan.slotByFnIdx[fidx] = slot;
    plan.stubSymByFnIdx[fidx] = stubSym;
    plan.exportSymToSlot[stubSym] = slot;
    if (exportSymUsable && exportSym != stubSym) plan.exportSymToSlot[exportSym] = slot;
    plan.slots.push_back(std::move(info));
  };

  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit == prog.fnIndexById.end()) continue;
    uint32_t fidx = static_cast<uint32_t>(fit->second);
    const auto &hf = prog.functions[fidx];
    if (hf.kind == "gpu_kernel") continue;
    std::string aliasSym = isStaticMod ? (P + "export_" + sanitizeSym(expName))
                                       : ("tsfg_hot_" + sanitizeSym(expName));
    addBoundary(fidx, expName, aliasSym, hf.kind == "ecs_system" || hf.ecsSystem.has_value());
  }

  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    if (hf.kind == "ecs_system" || hf.ecsSystem.has_value()) {
      uint32_t fidx = static_cast<uint32_t>(i);
      std::string sysStub = isStaticMod ? (P + "export_" + sanitizeSym(hf.name))
                                        : ("tsfg_hot_" + sanitizeSym(hf.name));
      addBoundary(fidx, hf.name, sysStub, true);
    }
  }

  return plan;
}

std::set<uint32_t> computeEscapedFnIndices(const HirProgram &prog) {
  std::set<uint32_t> out;
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    if (hf.kind == "closure") out.insert(static_cast<uint32_t>(i));
    for (const auto &st : hf.body) scanEscapedStmt(st, prog, out);
  }
  return out;
}

std::vector<bool> computePureScalarNoGcMask(const HirProgram &prog,
                                            const AotEmitOptions &opts,
                                            const std::vector<bool> &emitFnMask,
                                            const std::map<uint32_t, uint32_t> &patchSlotByFnIdx) {
  const size_t n = prog.functions.size();
  std::vector<bool> mask(n, false);
  const bool isWasm32 = isWasm32Triple(opts.targetTriple);
  if (!isWasm32 && (opts.aotProfile == AotProfile::DevHotreload || opts.optLevel < 2 || opts.useHotCalls)) {
    return mask;
  }
  const bool allowDirectCalls = !opts.useHotCalls;

  std::vector<bool> candidate(n, false);
  for (size_t i = 0; i < n; ++i) {
    if (!emitFnMask[i]) continue;
    const auto &hf = prog.functions[i];
    if (hf.kind != "function") continue;
    if (hf.needsEnv || !hf.captures.empty() || !hf.ownEnvSlots.empty()) continue;
    if (hf.ecsSystem.has_value() || hf.gpuKernel.has_value()) continue;
    if (!isPureScalarNoGcType(hf.returnType)) continue;
    bool paramsOk = true;
    for (const auto &p : hf.params) {
      if (p.captured || p.envSlot >= 0 || !isPureScalarNoGcType(p.type)) {
        paramsOk = false;
        break;
      }
    }
    if (paramsOk) candidate[i] = true;
  }

  mask = candidate;
  bool changed = true;
  while (changed) {
    changed = false;
    for (size_t i = 0; i < n; ++i) {
      if (!mask[i]) continue;
      const auto &hf = prog.functions[i];
      if (!checkPureScalarStmts(hf.body, prog, static_cast<uint32_t>(i),
                                emitFnMask, patchSlotByFnIdx, mask, allowDirectCalls)) {
        mask[i] = false;
        changed = true;
      }
    }
  }
  return mask;
}

namespace {

using ProvenInBoundsSet = std::set<std::pair<std::string, std::string>>;

bool isStaticPackedScalarArrayType(llvm::StringRef rawTy) {
  llvm::StringRef t = rawTy.trim();
  if (t.empty() || isUnionType(t) || !isArrayType(t)) return false;
  return packedArrayKindForElemTypeAot(unwrapArrayElemTypeAot(t)) >= 1u;
}

std::string extractProvenArrKey(const HirExpr *e) {
  if (!e) return "";
  if (e->kind == "local" && !e->name.empty()) return "L:" + e->name;
  if (e->kind == "prop_get" && !e->optional && e->target.empty() && !e->name.empty() &&
      e->receiver && e->receiver->kind == "this") {
    return "TF:" + e->name;
  }
  return "";
}

std::string extractProvenIdxKey(const HirExpr *e) {
  if (!e) return "";
  if (e->kind == "local" && !e->name.empty()) return "L:" + e->name;
  if (e->kind == "int_lit" && !e->intVal.empty()) return "C:" + e->intVal;
  if ((e->kind == "convert" || e->kind == "cast") && e->left &&
      (e->type == "u32" || e->type == "i32" || e->type == "usize")) {
    return extractProvenIdxKey(e->left.get());
  }
  return "";
}

void invalidateProvenForVar(ProvenInBoundsSet &proven, llvm::StringRef varName) {
  if (varName.empty()) return;
  std::string key = "L:" + varName.str();
  for (auto it = proven.begin(); it != proven.end();) {
    if (it->first == key || it->second == key) {
      it = proven.erase(it);
    } else {
      ++it;
    }
  }
}

void invalidateProvenThisFields(ProvenInBoundsSet &proven) {
  for (auto it = proven.begin(); it != proven.end();) {
    if (llvm::StringRef(it->first).starts_with("TF:")) {
      it = proven.erase(it);
    } else {
      ++it;
    }
  }
}

void collectAllDescendantsLocal(const HirProgram &prog, const std::string &typeId,
                                std::vector<const HirTypeDecl *> &out) {
  if (const auto *td = prog.findType(typeId)) out.push_back(td);
  for (const auto &cand : prog.types) {
    if (cand.baseClass == typeId) {
      collectAllDescendantsLocal(prog, cand.id, out);
    }
  }
}

bool mayNeedValueCloneLocal(llvm::StringRef rawTy, const HirProgram &prog) {
  llvm::StringRef t = rawTy.trim();
  if (t.empty()) return false;
  for (auto arm : splitUnionArmsAot(t)) {
    arm = arm.trim();
    if (arm.empty() || arm == "null" || arm == "undefined") continue;
    if (isTupleTypeAot(arm)) return true;
    if (const auto *td = prog.findType(arm)) {
      if (td->kind == "struct_lit" || td->kind == "tuple") return true;
      if (td->kind == "value" && valueTypeNeedsDefensiveClone(arm, nullptr, prog)) return true;
    }
  }
  return false;
}

bool isDefinitelyNonStringAdd(llvm::StringRef resTy, llvm::StringRef lhsTy, llvm::StringRef rhsTy) {
  auto isNum = [](llvm::StringRef t) {
    t = t.trim();
    return t == "i8" || t == "i16" || t == "i32" || t == "i64" || t == "isize" ||
           t == "u8" || t == "u16" || t == "u32" || t == "u64" || t == "usize" ||
           t == "f16" || t == "f32" || t == "f64" || t == "number";
  };
  return isNum(resTy) && isNum(lhsTy) && isNum(rhsTy);
}

bool checkNoGcExpr(const HirExpr *e, const HirProgram &prog,
                   const std::vector<bool> &emitFnMask,
                   const std::vector<bool> &fnNeedsEnvParam,
                   const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                   const std::vector<bool> &noGcMask,
                   ProvenInBoundsSet &proven) {
  if (!e) return true;
  if (mayNeedValueCloneLocal(e->type, prog)) return false;
  const llvm::StringRef k = e->kind;
  if (k == "int_lit" || k == "float_lit" || k == "bool_lit" ||
      k == "undef" || k == "undef_lit" || k == "null" || k == "null_lit" ||
      k == "local" || k == "this" || k == "global" || k == "trap_bounds") {
    return true;
  }
  if (k == "unary") {
    if (e->op == "typeof") return false;
    if ((e->op == "++" || e->op == "--") && e->left) {
      if (e->left->kind == "elem_get") {
        std::string rb = e->left->receiver ? e->left->receiver->type : "";
        // `++`/`--` on `elem_get` evaluates `array_get` BEFORE `array_set`, so if `idx >= len`
        // `array_get` already traps with `TRAP_BOUNDS` before `array_set` can ever grow!
        if (!isScratchSpanType(rb) && !(rb.rfind("Span<", 0) == 0) &&
            !isStaticPackedScalarArrayType(rb)) {
          return false;
        }
      }
      if (e->left->kind == "env_var") return false;
      if (e->left->kind == "local") {
        bool ok = checkNoGcExpr(e->left.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
        invalidateProvenForVar(proven, e->left->name);
        return ok;
      }
    }
    return checkNoGcExpr(e->left.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
  }
  if (k == "binary") {
    if (!e->left || !e->right) return false;
    if (e->op == "+" && !isDefinitelyNonStringAdd(e->type, e->left->type, e->right->type)) {
      return false;
    }
    if (e->op == "&&" || e->op == "||") {
      if (!checkNoGcExpr(e->left.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
      ProvenInBoundsSet rhsProven = proven;
      return checkNoGcExpr(e->right.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, rhsProven);
    }
    return checkNoGcExpr(e->left.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) &&
           checkNoGcExpr(e->right.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
  }
  if (k == "nullish") {
    if (!checkNoGcExpr(e->left.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    ProvenInBoundsSet rhsProven = proven;
    return checkNoGcExpr(e->right.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, rhsProven);
  }
  if (k == "ternary") {
    if (!checkNoGcExpr(e->cond.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    ProvenInBoundsSet pThen = proven;
    ProvenInBoundsSet pElse = proven;
    return checkNoGcExpr(e->thenExpr.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, pThen) &&
           checkNoGcExpr(e->elseExpr.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, pElse);
  }
  if (k == "cast" || k == "convert" || k == "non_null" || k == "instanceof") {
    return checkNoGcExpr(e->left.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) &&
           checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
  }
  if (k == "math_op" || (k == "vec_op" && e->ownerType == "Vec2f")) {
    for (const auto &a : e->args) {
      if (!checkNoGcExpr(a.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    }
    return true;
  }
  if (k == "arr_op" && e->op == "length") {
    return checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
  }
  if (k == "byte_op") {
    if (!checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    for (const auto &a : e->args) {
      if (!checkNoGcExpr(a.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    }
    return true;
  }
  if (k == "prop_get" || k == "opt_prop") {
    if (!checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    if (!e->target.empty()) {
      auto it = prog.fnIndexById.find(e->target);
      if (it == prog.fnIndexById.end()) return false;
      uint32_t cidx = static_cast<uint32_t>(it->second);
      if (cidx >= emitFnMask.size() || !emitFnMask[cidx] || patchSlotByFnIdx.count(cidx) || !noGcMask[cidx]) return false;
      invalidateProvenThisFields(proven);
    }
    return true;
  }
  if (k == "prop_set") {
    if (!e->receiver || !e->right) return false;
    if (mayNeedValueCloneLocal(e->type, prog) || mayNeedValueCloneLocal(e->right->type, prog)) return false;
    if (e->name == "length") return false;
    if (!e->op.empty() && e->op != "=" && e->op != "||=" && e->op != "&&=" && e->op != ("??" "=")) {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      if (binOp == "+" && !isDefinitelyNonStringAdd(e->type, e->type, e->right->type)) return false;
    }
    if (!e->target.empty()) {
      auto it = prog.fnIndexById.find(e->target);
      if (it == prog.fnIndexById.end()) return false;
      uint32_t cidx = static_cast<uint32_t>(it->second);
      if (cidx >= emitFnMask.size() || !emitFnMask[cidx] || patchSlotByFnIdx.count(cidx) || !noGcMask[cidx]) return false;
      if (!e->op.empty() && e->op != "=") return false;
    }
    bool ok = checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) &&
              checkNoGcExpr(e->right.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
    invalidateProvenThisFields(proven);
    return ok;
  }
  if (k == "assign") {
    if (!e->left || !e->right) return false;
    if (mayNeedValueCloneLocal(e->type, prog) || mayNeedValueCloneLocal(e->left->type, prog) ||
        mayNeedValueCloneLocal(e->right->type, prog)) return false;
    if (!e->op.empty() && e->op != "=" && e->op != "||=" && e->op != "&&=" && e->op != ("??" "=")) {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      if (binOp == "+" && !isDefinitelyNonStringAdd(e->type, e->left->type, e->right->type)) return false;
    }
    if (e->left->kind == "local" || e->left->kind == "global") {
      bool ok = checkNoGcExpr(e->right.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
      if (e->left->kind == "local") invalidateProvenForVar(proven, e->left->name);
      return ok;
    }
    if (e->left->kind == "prop_get") {
      if (!e->left->target.empty() || e->left->name == "length") return false;
      bool ok = checkNoGcExpr(e->left->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) &&
                checkNoGcExpr(e->right.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
      invalidateProvenThisFields(proven);
      return ok;
    }
    if (e->left->kind == "elem_get") {
      llvm::StringRef rt = e->left->receiver ? llvm::StringRef(e->left->receiver->type).trim() : llvm::StringRef();
      const HirExpr *idxExpr = !e->left->args.empty() ? e->left->args[0].get() : e->left->right.get();
      if (!checkNoGcExpr(e->left->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) ||
          !checkNoGcExpr(idxExpr, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) ||
          !checkNoGcExpr(e->right.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) {
        return false;
      }
      if (isScratchSpanType(rt) || rt.starts_with("Span<")) return true;
      if (isStaticPackedScalarArrayType(rt)) {
        if (!e->op.empty() && e->op != "=") return true; // compound assign reads first -> traps on >= len
        std::string ak = extractProvenArrKey(e->left->receiver.get());
        std::string ik = extractProvenIdxKey(idxExpr);
        return !ak.empty() && !ik.empty() && proven.count({ak, ik}) != 0;
      }
      return false;
    }
    return false;
  }
  if (k == "update") {
    if (!e->left) return false;
    if (e->left->kind == "local") {
      invalidateProvenForVar(proven, e->left->name);
      return true;
    }
    if (e->left->kind == "global") return true;
    if (e->left->kind == "prop_get" && e->left->target.empty() && e->left->name != "length") {
      bool ok = checkNoGcExpr(e->left->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
      invalidateProvenThisFields(proven);
      return ok;
    }
    return false;
  }
  if (k == "elem_get" || k == "opt_elem") {
    if (!e->receiver) return false;
    llvm::StringRef rt = llvm::StringRef(e->receiver->type).trim();
    for (auto arm : splitUnionArmsAot(rt)) {
      arm = arm.trim();
      if (arm == "string") return false; // 1-char string slice allocates!
    }
    const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->right.get();
    if (!checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) ||
        !checkNoGcExpr(idxExpr, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) {
      return false;
    }
    if (k == "elem_get" && !e->optional && isStaticPackedScalarArrayType(rt)) {
      std::string ak = extractProvenArrKey(e->receiver.get());
      std::string ik = extractProvenIdxKey(idxExpr);
      if (!ak.empty() && !ik.empty()) proven.insert({ak, ik});
    }
    return true;
  }
  if (k == "elem_set") {
    if (!e->receiver) return false;
    llvm::StringRef rt = llvm::StringRef(e->receiver->type).trim();
    const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->left.get();
    const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
    if (!checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) ||
        !checkNoGcExpr(idxExpr, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven) ||
        !checkNoGcExpr(rhsNode, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) {
      return false;
    }
    if (isScratchSpanType(rt) || rt.starts_with("Span<")) return true;
    if (isStaticPackedScalarArrayType(rt)) {
      if (!e->op.empty() && e->op != "=") return true;
      std::string ak = extractProvenArrKey(e->receiver.get());
      std::string ik = extractProvenIdxKey(idxExpr);
      return !ak.empty() && !ik.empty() && proven.count({ak, ik}) != 0;
    }
    return false;
  }
  if (k == "scratch_op" &&
      (e->op == "alloc_span" || e->op == "alloc_read_span" || e->op == "with_scratch_expr")) {
    if (e->left && !checkNoGcExpr(e->left.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    for (const auto &a : e->args) {
      if (!checkNoGcExpr(a.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    }
    return true;
  }
  if ((k == "call" || k == "super_ctor" || k == "super_method") && !e->target.empty()) {
    if (e->target == "builtin:assertNever") return true;
    auto it = prog.fnIndexById.find(e->target);
    if (it == prog.fnIndexById.end()) return false;
    uint32_t cidx = static_cast<uint32_t>(it->second);
    if (cidx >= emitFnMask.size() || !emitFnMask[cidx] || patchSlotByFnIdx.count(cidx) || !noGcMask[cidx]) return false;
    if (cidx < fnNeedsEnvParam.size() && fnNeedsEnvParam[cidx]) return false;
    if (e->receiver && !checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    for (const auto &a : e->args) {
      if (!a || mayNeedValueCloneLocal(a->type, prog)) return false;
      if (!checkNoGcExpr(a.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    }
    invalidateProvenThisFields(proven);
    return true;
  }
  if (k == "method_call") {
    if (!checkNoGcExpr(e->receiver.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    for (const auto &a : e->args) {
      if (!a || mayNeedValueCloneLocal(a->type, prog)) return false;
      if (!checkNoGcExpr(a.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    }
    bool checkedAny = false;
    if (!e->ownerType.empty() && e->vtableSlot >= 0) {
      std::vector<const HirTypeDecl *> desc;
      collectAllDescendantsLocal(prog, e->ownerType, desc);
      for (const auto *d : desc) {
        for (const auto &m : d->methods) {
          if (m.vtableSlot == e->vtableSlot && m.kind == "method") {
            auto fit = prog.fnIndexById.find(m.functionId);
            if (fit == prog.fnIndexById.end()) return false;
            uint32_t cidx = static_cast<uint32_t>(fit->second);
            if (cidx >= emitFnMask.size() || !emitFnMask[cidx] || patchSlotByFnIdx.count(cidx) || !noGcMask[cidx]) return false;
            checkedAny = true;
            break;
          }
        }
      }
    }
    if (!e->target.empty()) {
      auto fit = prog.fnIndexById.find(e->target);
      if (fit == prog.fnIndexById.end()) return false;
      uint32_t cidx = static_cast<uint32_t>(fit->second);
      if (cidx >= emitFnMask.size() || !emitFnMask[cidx] || patchSlotByFnIdx.count(cidx) || !noGcMask[cidx]) return false;
      checkedAny = true;
    }
    invalidateProvenThisFields(proven);
    return checkedAny;
  }
  return false;
}

bool checkNoGcStmts(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                    const std::vector<bool> &emitFnMask,
                    const std::vector<bool> &fnNeedsEnvParam,
                    const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                    const std::vector<bool> &noGcMask,
                    ProvenInBoundsSet &proven);

bool checkNoGcStmt(const HirStmt &s, const HirProgram &prog,
                   const std::vector<bool> &emitFnMask,
                   const std::vector<bool> &fnNeedsEnvParam,
                   const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                   const std::vector<bool> &noGcMask,
                   ProvenInBoundsSet &proven) {
  if (s.freshEnv) return false;
  const llvm::StringRef k = s.kind;
  if (k == "empty" || k == "break" || k == "continue") return true;
  if (k == "var") {
    if (s.captured || s.envSlot >= 0 || mayNeedValueCloneLocal(s.type, prog)) return false;
    bool ok = checkNoGcExpr(s.expr.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
    invalidateProvenForVar(proven, s.name);
    return ok;
  }
  if (k == "expr" || k == "return") {
    return checkNoGcExpr(s.expr.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven);
  }
  if (k == "scratch_scope" || k == "labeled" || k == "block") {
    ProvenInBoundsSet inner = proven;
    bool ok = checkNoGcStmts(s.body, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, inner);
    proven.clear();
    return ok;
  }
  if (k == "if") {
    if (!checkNoGcExpr(s.cond.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    ProvenInBoundsSet pThen = proven;
    ProvenInBoundsSet pElse = proven;
    bool ok = checkNoGcStmts(s.thenStmts, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, pThen) &&
              checkNoGcStmts(s.elseStmts, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, pElse);
    proven.clear();
    return ok;
  }
  if (k == "while" || k == "do_while") {
    ProvenInBoundsSet loopProven;
    bool ok = checkNoGcExpr(s.cond.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, loopProven) &&
              checkNoGcStmts(s.body, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, loopProven);
    proven.clear();
    return ok;
  }
  if (k == "for") {
    ProvenInBoundsSet initProven = proven;
    if (s.init && !checkNoGcStmt(*s.init, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, initProven)) return false;
    ProvenInBoundsSet condProven;
    if (!checkNoGcExpr(s.cond.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, condProven)) return false;

    // Recognize `for (let i: u32|usize|i32 = 0..; i < arr.length; i++)` so `arr[i] = ...` is proven `< arr.length`!
    ProvenInBoundsSet bodyProven;
    if (s.init && s.init->kind == "var" && !s.init->captured && s.init->envSlot < 0 &&
        !isVarAssignedOrCapturedInStmts(s.init->name, s.body) &&
        !isVarShadowedInStmts(s.init->name, s.body) &&
        s.cond && s.cond->kind == "binary" && s.cond->op == "<" &&
        s.cond->left && s.cond->left->kind == "local" && s.cond->left->name == s.init->name &&
        s.cond->right) {
      bool nonNegInit = (s.init->type == "u32" || s.init->type == "usize");
      if (!nonNegInit && s.init->expr && s.init->expr->kind == "int_lit" &&
          parseInt64Val(s.init->expr->intVal) >= 0) {
        nonNegInit = true;
      }
      if (nonNegInit) {
        const HirExpr *r = s.cond->right.get();
        if (r->kind == "convert" && r->left && (r->type == "u32" || r->type == "i32" || r->type == "usize")) {
          r = r->left.get();
        }
        const HirExpr *arrRecv = nullptr;
        if (r && r->kind == "arr_op" && r->op == "length") arrRecv = r->receiver.get();
        else if (r && r->kind == "prop_get" && r->name == "length" && !r->optional) arrRecv = r->receiver.get();
        if (arrRecv && arrRecv->kind == "local" && isStaticPackedScalarArrayType(arrRecv->type) &&
            !isVarAssignedOrCapturedInStmts(arrRecv->name, s.body) &&
            !isVarShadowedInStmts(arrRecv->name, s.body)) {
          bodyProven.insert({"L:" + arrRecv->name, "L:" + s.init->name});
        }
      }
    }

    ProvenInBoundsSet updProven;
    bool ok = checkNoGcStmts(s.body, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, bodyProven) &&
              checkNoGcExpr(s.update.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, updProven);
    proven.clear();
    return ok;
  }
  if (k == "switch") {
    if (!checkNoGcExpr(s.expr.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
    for (const auto &cs : s.cases) {
      ProvenInBoundsSet csProven;
      if (!checkNoGcExpr(cs.test.get(), prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, csProven)) return false;
      if (!checkNoGcStmts(cs.body, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, csProven)) return false;
    }
    proven.clear();
    return true;
  }
  return false;
}

bool checkNoGcStmts(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                    const std::vector<bool> &emitFnMask,
                    const std::vector<bool> &fnNeedsEnvParam,
                    const std::map<uint32_t, uint32_t> &patchSlotByFnIdx,
                    const std::vector<bool> &noGcMask,
                    ProvenInBoundsSet &proven) {
  for (const auto &s : stmts) {
    if (!checkNoGcStmt(s, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, noGcMask, proven)) return false;
  }
  return true;
}

} // namespace

std::vector<bool> computeNoGcTriggerMask(const HirProgram &prog,
                                         const AotEmitOptions &opts,
                                         const std::vector<bool> &emitFnMask,
                                         const std::vector<bool> &fnNeedsEnvParam,
                                         const std::map<uint32_t, uint32_t> &patchSlotByFnIdx) {
  const size_t n = prog.functions.size();
  std::vector<bool> mask(n, false);
  const bool isWasm32 = isWasm32Triple(opts.targetTriple);
  if (!isWasm32 && (opts.aotProfile == AotProfile::DevHotreload || opts.optLevel < 2 || opts.useHotCalls)) {
    return mask;
  }
  for (size_t i = 0; i < n; ++i) {
    if (!emitFnMask[i]) continue;
    const auto &hf = prog.functions[i];
    if (hf.kind != "function" && hf.kind != "method" && hf.kind != "getter" && hf.kind != "setter") continue;
    if (hf.needsEnv || !hf.captures.empty() || !hf.ownEnvSlots.empty()) continue;
    if (i < fnNeedsEnvParam.size() && fnNeedsEnvParam[i]) continue;
    if (hf.ecsSystem.has_value() || hf.gpuKernel.has_value()) continue;
    if (mayNeedValueCloneLocal(hf.returnType, prog)) continue;
    bool paramsOk = true;
    for (const auto &p : hf.params) {
      if (p.captured || p.envSlot >= 0) {
        paramsOk = false;
        break;
      }
    }
    if (paramsOk) mask[i] = true;
  }
  bool changed = true;
  while (changed) {
    changed = false;
    for (size_t i = 0; i < n; ++i) {
      if (!mask[i]) continue;
      const auto &hf = prog.functions[i];
      ProvenInBoundsSet proven;
      if (!checkNoGcStmts(hf.body, prog, emitFnMask, fnNeedsEnvParam, patchSlotByFnIdx, mask, proven)) {
        mask[i] = false;
        changed = true;
      }
    }
  }
  return mask;
}

void emitAotProfileIdFn(llvm::Module &llvmMod, AotProfile profile, bool isWin64,
                        const char *targetCpu, const char *targetFeatures,
                        bool isWasm32, bool isMachO,
                        const std::string &staticPrefix) {
  const bool isStaticMod = !staticPrefix.empty();
  const bool dllExportWin = isWin64 && !isStaticMod;
  if (profile != AotProfile::DevHotreload) {
    for (const char *readOnlyRt : {"tsfg_rt_get_trap", "tsfg_rt_has_exc"}) {
      if (auto *decl = llvmMod.getFunction(readOnlyRt)) {
        decl->setOnlyReadsMemory();
        decl->addFnAttr(llvm::Attribute::NoUnwind);
        decl->addFnAttr(llvm::Attribute::WillReturn);
      }
    }
    if (!isWasm32) {
      for (auto &f : llvmMod) {
        if (f.isDeclaration()) continue;
        if (f.getName().starts_with("tsfg_hot_") ||
            (isStaticMod && f.getName().starts_with(staticPrefix))) {
          f.setAlignment(llvm::Align(32));
        }
      }
    }
  }
  const std::string profSym = isStaticMod ? (staticPrefix + "profile_id") : std::string("tsfg_aot_profile_id");
  if (llvmMod.getFunction(profSym)) return;
  llvm::LLVMContext &ctx = llvmMod.getContext();
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *fnTy = llvm::FunctionType::get(i32Ty, {}, false);
  auto *fn = llvm::Function::Create(fnTy, llvm::GlobalValue::ExternalLinkage,
                                    profSym, &llvmMod);
  markExportedGv(fn, dllExportWin);
  stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
  markColdAdminSection(fn, isWin64, isWasm32, isMachO);
  llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
  b.CreateRet(llvm::ConstantInt::get(i32Ty, static_cast<uint32_t>(profile)));
}

bool emitPatchRedirectTableAndStubs(llvm::Module &llvmMod, const PatchRedirectPlan &plan,
                                    bool isWin64, const char *targetCpu,
                                    const char *targetFeatures,
                                    std::string &errorOut, bool isWasm32,
                                    bool wasmAtomics, bool isMachO,
                                    const std::string &staticPrefix) {
  const bool isStaticMod = !staticPrefix.empty();
  const bool dllExportWin = isWin64 && !isStaticMod;
  const std::string tableSym = isStaticMod ? (staticPrefix + "patch_table") : std::string("tsfg_patch_redirect_table");
  const std::string descSym = isStaticMod ? (staticPrefix + "redirect_descriptors") : std::string("tsfg_patch_redirect_descriptors");
  const std::string tablePtrSym = isStaticMod ? (staticPrefix + "redirect_table_ptr") : std::string("tsfg_patch_redirect_table_ptr");
  const std::string tableLenSym = isStaticMod ? (staticPrefix + "redirect_table_len") : std::string("tsfg_patch_redirect_table_len");
  const std::string descPtrSym = isStaticMod ? (staticPrefix + "redirect_descriptors_ptr") : std::string("tsfg_patch_redirect_descriptors_ptr");
  const std::string setSym = isStaticMod ? (staticPrefix + "redirect_set") : std::string("tsfg_patch_redirect_set");
  const std::string resetSym = isStaticMod ? (staticPrefix + "redirect_reset_all") : std::string("tsfg_patch_redirect_reset_all");

  if (!plan.enabled) {
    if (isStaticMod) {
      llvm::LLVMContext &ctx = llvmMod.getContext();
      auto *i32Ty = llvm::Type::getInt32Ty(ctx);
      auto *ptrTy = llvm::PointerType::getUnqual(ctx);
      {
        auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {}, false),
                                          llvm::GlobalValue::ExternalLinkage, tablePtrSym, &llvmMod);
        markExportedGv(fn, dllExportWin);
        stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
        markColdAdminSection(fn, isWin64, isWasm32, isMachO);
        llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
        b.CreateRet(llvm::ConstantPointerNull::get(ptrTy));
      }
      {
        auto *fn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {}, false),
                                          llvm::GlobalValue::ExternalLinkage, tableLenSym, &llvmMod);
        markExportedGv(fn, dllExportWin);
        stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
        markColdAdminSection(fn, isWin64, isWasm32, isMachO);
        llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
        b.CreateRet(llvm::ConstantInt::get(i32Ty, 0));
      }
      {
        auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {}, false),
                                          llvm::GlobalValue::ExternalLinkage, descPtrSym, &llvmMod);
        markExportedGv(fn, dllExportWin);
        stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
        markColdAdminSection(fn, isWin64, isWasm32, isMachO);
        llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
        b.CreateRet(llvm::ConstantPointerNull::get(ptrTy));
      }
    }
    return true;
  }
  const bool useAtomicOrdering = !isWasm32 || wasmAtomics;

  llvm::LLVMContext &ctx = llvmMod.getContext();
  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *idxTy = isWasm32 ? i32Ty : i64Ty;
  const llvm::Align ptrAlign(isWasm32 ? 4u : 8u);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *hotFnTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, false);
  auto *entryTy = llvm::StructType::create(ctx, {i32Ty, i32Ty, i64Ty, ptrTy, ptrTy},
                                           "TsfgPatchRedirectEntry");

  const uint32_t count = static_cast<uint32_t>(plan.slots.size());
  llvm::GlobalVariable *tableGv = nullptr;
  llvm::GlobalVariable *descGv = nullptr;
  llvm::ArrayType *tableArrTy = nullptr;
  llvm::ArrayType *descArrTy = nullptr;

  if (count > 0) {
    std::vector<llvm::Constant *> tableInits;
    std::vector<llvm::Constant *> descInits;
    tableInits.reserve(count);
    descInits.reserve(count);

    for (const auto &slot : plan.slots) {
      llvm::Function *origFn = llvmMod.getFunction(slot.origFnSym);
      if (!origFn) {
        errorOut = "[s11-patch-redirect] missing original function symbol '" + slot.origFnSym + "'";
        return false;
      }
      tableInits.push_back(origFn);

      auto *nameArr = llvm::ConstantDataArray::getString(ctx, slot.fnName, /*AddNull=*/true);
      auto *nameGv = new llvm::GlobalVariable(
          llvmMod, nameArr->getType(), /*isConstant=*/true, llvm::GlobalValue::PrivateLinkage,
          nameArr, ".tsfg_patch_name_" + std::to_string(slot.slot));
      nameGv->setUnnamedAddr(llvm::GlobalValue::UnnamedAddr::Global);

      descInits.push_back(llvm::ConstantStruct::get(
          entryTy,
          {llvm::ConstantInt::get(i32Ty, slot.fnIdx),
           llvm::ConstantInt::get(i32Ty, slot.paramCount),
           llvm::ConstantInt::get(i64Ty, slot.sigHash),
           nameGv,
           origFn}));
    }

    tableArrTy = llvm::ArrayType::get(ptrTy, count);
    tableGv = new llvm::GlobalVariable(
        llvmMod, tableArrTy, /*isConstant=*/false, llvm::GlobalValue::ExternalLinkage,
        llvm::ConstantArray::get(tableArrTy, tableInits), tableSym);
    tableGv->setAlignment(llvm::Align(64));
    markExportedGv(tableGv, dllExportWin);

    descArrTy = llvm::ArrayType::get(entryTy, count);
    descGv = new llvm::GlobalVariable(
        llvmMod, descArrTy, /*isConstant=*/true, llvm::GlobalValue::ExternalLinkage,
        llvm::ConstantArray::get(descArrTy, descInits), descSym);
    descGv->setAlignment(llvm::Align(64));
    markExportedGv(descGv, dllExportWin);
  }

  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {}, false),
                                      llvm::GlobalValue::ExternalLinkage,
                                      tablePtrSym, &llvmMod);
    markExportedGv(fn, dllExportWin);
    stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
    markColdAdminSection(fn, isWin64, isWasm32, isMachO);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateRet(tableGv ? static_cast<llvm::Value *>(tableGv)
                        : static_cast<llvm::Value *>(llvm::ConstantPointerNull::get(ptrTy)));
  }

  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {}, false),
                                      llvm::GlobalValue::ExternalLinkage,
                                      tableLenSym, &llvmMod);
    markExportedGv(fn, dllExportWin);
    stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
    markColdAdminSection(fn, isWin64, isWasm32, isMachO);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateRet(llvm::ConstantInt::get(i32Ty, count));
  }

  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {}, false),
                                      llvm::GlobalValue::ExternalLinkage,
                                      descPtrSym, &llvmMod);
    markExportedGv(fn, dllExportWin);
    stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
    markColdAdminSection(fn, isWin64, isWasm32, isMachO);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateRet(descGv ? static_cast<llvm::Value *>(descGv)
                       : static_cast<llvm::Value *>(llvm::ConstantPointerNull::get(ptrTy)));
  }

  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {i32Ty, ptrTy}, false),
                                      llvm::GlobalValue::ExternalLinkage,
                                      setSym, &llvmMod);
    markExportedGv(fn, dllExportWin);
    stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
    markColdAdminSection(fn, isWin64, isWasm32, isMachO);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    llvm::IRBuilder<> b(entry);
    if (count == 0 || !tableGv || !descGv) {
      b.CreateRet(llvm::ConstantInt::get(i32Ty, static_cast<uint64_t>(-1)));
    } else {
      auto *okB = llvm::BasicBlock::Create(ctx, "ok", fn);
      auto *oobB = llvm::BasicBlock::Create(ctx, "oob", fn);
      auto *useOrigB = llvm::BasicBlock::Create(ctx, "use_orig", fn);
      auto *storeB = llvm::BasicBlock::Create(ctx, "store", fn);
      llvm::Value *slotArg = fn->getArg(0);
      llvm::Value *targetArg = fn->getArg(1);
      b.CreateCondBr(b.CreateICmpULT(slotArg, llvm::ConstantInt::get(i32Ty, count)), okB, oobB);

      b.SetInsertPoint(oobB);
      b.CreateRet(llvm::ConstantInt::get(i32Ty, static_cast<uint64_t>(-1)));

      b.SetInsertPoint(okB);
      llvm::Value *idxVal = isWasm32 ? static_cast<llvm::Value *>(slotArg) : b.CreateZExt(slotArg, i64Ty);
      llvm::Value *isNull = b.CreateICmpEQ(targetArg, llvm::ConstantPointerNull::get(ptrTy));
      b.CreateCondBr(isNull, useOrigB, storeB);

      b.SetInsertPoint(useOrigB);
      llvm::Value *origPtrAddr = b.CreateInBoundsGEP(
          descArrTy, descGv,
          {llvm::ConstantInt::get(idxTy, 0), idxVal, llvm::ConstantInt::get(i32Ty, 4)});
      llvm::Value *origFnPtr = b.CreateAlignedLoad(ptrTy, origPtrAddr, ptrAlign);
      b.CreateBr(storeB);

      b.SetInsertPoint(storeB);
      auto *finalPtr = b.CreatePHI(ptrTy, 2, "final_ptr");
      finalPtr->addIncoming(targetArg, okB);
      finalPtr->addIncoming(origFnPtr, useOrigB);
      llvm::Value *slotPtr = b.CreateInBoundsGEP(tableArrTy, tableGv, {llvm::ConstantInt::get(idxTy, 0), idxVal});
      auto *st = b.CreateStore(finalPtr, slotPtr);
      st->setAlignment(ptrAlign);
      if (useAtomicOrdering) st->setAtomic(llvm::AtomicOrdering::Release);
      b.CreateRet(llvm::ConstantInt::get(i32Ty, 0));
    }
  }

  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(voidTy, {}, false),
                                      llvm::GlobalValue::ExternalLinkage,
                                      resetSym, &llvmMod);
    markExportedGv(fn, dllExportWin);
    stampStrictFnAttrs(*fn, targetCpu, targetFeatures);
    markColdAdminSection(fn, isWin64, isWasm32, isMachO);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    llvm::IRBuilder<> b(entry);
    if (count == 0 || !tableGv || !descGv) {
      b.CreateRetVoid();
    } else {
      auto *loopB = llvm::BasicBlock::Create(ctx, "loop", fn);
      auto *doneB = llvm::BasicBlock::Create(ctx, "done", fn);
      b.CreateBr(loopB);

      b.SetInsertPoint(loopB);
      auto *iv = b.CreatePHI(idxTy, 2, "i");
      iv->addIncoming(llvm::ConstantInt::get(idxTy, 0), entry);
      llvm::Value *origPtrAddr = b.CreateInBoundsGEP(
          descArrTy, descGv,
          {llvm::ConstantInt::get(idxTy, 0), iv, llvm::ConstantInt::get(i32Ty, 4)});
      llvm::Value *origFnPtr = b.CreateAlignedLoad(ptrTy, origPtrAddr, ptrAlign);
      llvm::Value *slotPtr = b.CreateInBoundsGEP(tableArrTy, tableGv, {llvm::ConstantInt::get(idxTy, 0), iv});
      auto *st = b.CreateStore(origFnPtr, slotPtr);
      st->setAlignment(ptrAlign);
      if (useAtomicOrdering) st->setAtomic(llvm::AtomicOrdering::Release);
      llvm::Value *nextI = b.CreateAdd(iv, llvm::ConstantInt::get(idxTy, 1));
      iv->addIncoming(nextI, loopB);
      b.CreateCondBr(b.CreateICmpULT(nextI, llvm::ConstantInt::get(idxTy, count)), loopB, doneB);

      b.SetInsertPoint(doneB);
      b.CreateRetVoid();
    }
  }

  for (const auto &[stubSym, slotIdx] : plan.exportSymToSlot) {
    if (!tableGv || !tableArrTy || slotIdx >= count) continue;
    llvm::Function *stubFn = llvmMod.getFunction(stubSym);
    if (!stubFn) {
      stubFn = llvm::Function::Create(hotFnTy, llvm::GlobalValue::ExternalLinkage, stubSym, &llvmMod);
    } else {
      stubFn->deleteBody();
    }
    stubFn->setLinkage(llvm::GlobalValue::ExternalLinkage);
    markExportedGv(stubFn, dllExportWin);
    stampStrictFnAttrs(*stubFn, targetCpu, targetFeatures);
    stubFn->addFnAttr(llvm::Attribute::NoInline);
    if (!isWasm32) stubFn->setAlignment(llvm::Align(32));

    auto *entry = llvm::BasicBlock::Create(ctx, "entry", stubFn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *slotPtr = b.CreateInBoundsGEP(
        tableArrTy, tableGv,
        {llvm::ConstantInt::get(idxTy, 0), llvm::ConstantInt::get(idxTy, slotIdx)});
    llvm::LoadInst *fnPtr = b.CreateAlignedLoad(ptrTy, slotPtr, ptrAlign);
    if (useAtomicOrdering) fnPtr->setAtomic(llvm::AtomicOrdering::Acquire);
    auto *call = b.CreateCall(hotFnTy, fnPtr,
                              {stubFn->getArg(0), stubFn->getArg(1), stubFn->getArg(2),
                               stubFn->getArg(3), stubFn->getArg(4)});
    call->setTailCall(true);
    b.CreateRet(call);
  }

  return true;
}

void internalizeForReleaseLto(const HirProgram &prog, const AotEmitOptions &opts,
                              bool hasMixedTier, bool isPartialEmit,
                              const std::set<uint32_t> &escapedFnIndices,
                              llvm::Module &llvmMod, LoopSimdPipelineReport &report) {
  if (opts.aotProfile != AotProfile::ReleaseLto || isPartialEmit) return;

  std::set<uint32_t> keepExternalIdx;
  for (const auto &[expName, targetId] : prog.exports) {
    (void)expName;
    auto fit = prog.fnIndexById.find(targetId);
    if (fit != prog.fnIndexById.end()) keepExternalIdx.insert(static_cast<uint32_t>(fit->second));
  }
  for (const auto &initId : prog.initOrder) {
    auto fit = prog.fnIndexById.find(initId);
    if (fit != prog.fnIndexById.end() && !prog.functions[fit->second].body.empty()) {
      keepExternalIdx.insert(static_cast<uint32_t>(fit->second));
    }
  }
  for (uint32_t esc : escapedFnIndices) keepExternalIdx.insert(esc);
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    if (hf.kind == "ecs_system" || hf.ecsSystem.has_value() || hasMixedTier) {
      keepExternalIdx.insert(static_cast<uint32_t>(i));
    }
  }

  const std::string fnSymPrefix =
      opts.staticModulePrefix.empty() ? std::string("tsfg_hot_fn_") : (opts.staticModulePrefix + "fn_");
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    uint32_t fidx = static_cast<uint32_t>(i);
    if (keepExternalIdx.count(fidx)) continue;
    std::string sym = fnSymPrefix + std::to_string(i);
    if (auto *f = llvmMod.getFunction(sym); f && !f->isDeclaration()) {
      f->setLinkage(llvm::GlobalValue::InternalLinkage);
      f->setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
      report.internalizedFns++;
    }
    std::string ubSym = "__tsfg_ub_" + sym;
    if (auto *uf = llvmMod.getFunction(ubSym); uf && !uf->isDeclaration() && !uf->hasLocalLinkage()) {
      uf->setLinkage(llvm::GlobalValue::InternalLinkage);
      uf->setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
      report.internalizedFns++;
    }
  }
}

void runPostSroaModuleInliner(llvm::Module &llvmMod,
                              llvm::FunctionAnalysisManager &fam,
                              llvm::FunctionPassManager &preInlineFpm,
                              const AotEmitOptions &opts,
                              LoopSimdPipelineReport &report,
                              bool allowFastFuelIntrinsics) {
  if (opts.aotProfile == AotProfile::DevHotreload || opts.optLevel < 2) return;

  llvm::InlineParams params = llvm::getInlineParams(/*OptLevel=*/3, /*SizeOptLevel=*/0);
  const bool isLtoProfile = (opts.aotProfile == AotProfile::ReleaseLto);
  params.DefaultThreshold = isLtoProfile ? 9500 : 3500;
  params.HintThreshold = isLtoProfile ? 11000 : 4500;
  constexpr unsigned maxRounds = 6u;
  const size_t kMaxCallerInsts = (opts.aotProfile == AotProfile::ReleaseLto) ? 8192u : 4096u;
  const unsigned kMaxInlinesPerCallerRound = (opts.aotProfile == AotProfile::ReleaseLto) ? 64u : 32u;

  auto getAC = [&](llvm::Function &f) -> llvm::AssumptionCache & {
    return fam.getResult<llvm::AssumptionAnalysis>(f);
  };
  auto getTLI = [&](llvm::Function &f) -> const llvm::TargetLibraryInfo & {
    return fam.getResult<llvm::TargetLibraryAnalysis>(f);
  };

  const std::string staticBootSym = opts.staticModulePrefix.empty() ? "" : (opts.staticModulePrefix + "bootstrap");
  const std::string staticGetFnSym = opts.staticModulePrefix.empty() ? "" : (opts.staticModulePrefix + "get_fn");

  for (unsigned round = 0; round < maxRounds; ++round) {
    bool roundChanged = false;

    llvm::DenseMap<const llvm::Function *, unsigned> nonSelfCallSites;
    llvm::DenseMap<const llvm::Function *, bool> fnHasSelfCall;
    for (auto &f : llvmMod) {
      if (f.isDeclaration()) continue;
      for (auto &bb : f) {
        for (auto &inst : bb) {
          if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
            if (auto *ce = cb->getCalledFunction(); ce && !ce->isDeclaration()) {
              if (ce == &f) fnHasSelfCall[&f] = true;
              else nonSelfCallSites[ce]++;
            }
          }
        }
      }
    }

    llvm::SmallVector<std::pair<unsigned, llvm::Function *>, 32> order;
    for (auto &f : llvmMod) {
      if (f.isDeclaration() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
      if (f.getName() == "tsfg_aot_bootstrap" || f.getName() == "tsfg_hot_module_get_fn" ||
          (!staticBootSym.empty() && (f.getName() == staticBootSym || f.getName() == staticGetFnSym))) {
        continue;
      }
      unsigned outDirectCalls = 0;
      for (auto &bb : f) {
        for (auto &inst : bb) {
          if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
            if (auto *callee = cb->getCalledFunction(); callee && !callee->isDeclaration()) {
              outDirectCalls++;
            }
          }
        }
      }
      order.push_back({outDirectCalls, &f});
    }
    std::stable_sort(order.begin(), order.end(),
                     [](const auto &a, const auto &b) { return a.first < b.first; });

    for (auto &[_, callerPtr] : order) {
      llvm::Function &caller = *callerPtr;
      if (countFnInstructions(caller) > kMaxCallerInsts) continue;

      struct CandidateSite {
        llvm::WeakTrackingVH vh;
        bool inCallerLoop = false;
      };
      llvm::SmallVector<CandidateSite, 16> candidateSites;
      const llvm::LoopInfo *preCallerLI =
          isLtoProfile ? &fam.getResult<llvm::LoopAnalysis>(caller) : nullptr;
      for (auto &bb : caller) {
        const bool bbInLoop = preCallerLI && preCallerLI->getLoopFor(&bb) != nullptr;
        for (auto &inst : bb) {
          auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst);
          if (!cb || cb->isNoInline()) continue;
          llvm::Function *callee = cb->getCalledFunction();
          if (!callee || callee->isDeclaration() || callee == &caller) continue;
          if (callee->hasFnAttribute(llvm::Attribute::NoInline) ||
              callee->hasFnAttribute(llvm::Attribute::OptimizeNone)) {
            continue;
          }
          if (!targetFeaturesCompatible(caller, *callee)) continue;
          candidateSites.push_back({llvm::WeakTrackingVH(cb), bbInLoop});
        }
      }

      bool callerChanged = false;
      unsigned inlinedInCaller = 0;
      for (auto &site : candidateSites) {
        if (inlinedInCaller >= kMaxInlinesPerCallerRound) break;
        if (countFnInstructions(caller) > kMaxCallerInsts) break;
        auto *cb = llvm::dyn_cast_or_null<llvm::CallBase>(static_cast<llvm::Value *>(site.vh));
        if (!cb || cb->getFunction() != &caller) continue;
        llvm::Function *callee = cb->getCalledFunction();
        if (!callee || callee->isDeclaration() || callee == &caller) continue;
        if (callee->hasFnAttribute(llvm::Attribute::NoInline) ||
            callee->hasFnAttribute(llvm::Attribute::OptimizeNone)) {
          continue;
        }
        if (!llvm::isInlineViable(*callee).isSuccess()) continue;

        const uint64_t calleeAllocaBytes = sumEntryStaticAllocaBytes(*callee);
        const uint64_t callerAllocaBytes = sumEntryStaticAllocaBytes(caller);
        const size_t calleeInsts = countFnInstructions(*callee);
        const size_t callerInsts = countFnInstructions(caller);
        const bool isLto = (opts.aotProfile == AotProfile::ReleaseLto);
        // Keep hot loop-bearing callees out of large non-loop setup callers under release-lto
        // so cold setup frames (e.g. createTask/alloc setup) don't swallow the hot loop before
        // its inner callees inline and blow L1i / caller frame budgets.
        if (isLto && calleeInsts > 250) {
          auto &calleeLI = fam.getResult<llvm::LoopAnalysis>(*callee);
          if (!calleeLI.empty()) {
            bool calleeHasInternalCall = false;
            bool calleeHasArrayAlloc = false;
            for (auto &cbb : *callee) {
              for (auto &ci : cbb) {
                if (auto *ccb = llvm::dyn_cast<llvm::CallBase>(&ci)) {
                  if (auto *cce = ccb->getCalledFunction()) {
                    if (!cce->isDeclaration()) {
                      calleeHasInternalCall = true;
                    } else if (cce->getName() == "tsfg_rt_alloc_packed_array" ||
                               cce->getName() == "tsfg_rt_alloc_array") {
                      calleeHasArrayAlloc = true;
                    }
                  }
                }
              }
              if (calleeHasInternalCall && calleeHasArrayAlloc) break;
            }
            if (calleeHasInternalCall && callerAllocaBytes >= 1024u && !site.inCallerLoop) continue;
            // Avoid cloning large array-allocating loop helpers (e.g. removeConstraint,
            // incrementalRemove) into non-trivial callers, which bloats L1i and spills hot loops.
            if (calleeHasArrayAlloc && callerInsts > 250) continue;
          }
        }
        const uint64_t allocaCalleeCap = isLto ? 768u : 128u;
        const uint64_t allocaCallerCap = isLto ? 4096u : 1024u;
        if ((calleeAllocaBytes >= allocaCalleeCap && calleeInsts > 160 &&
             (callerInsts > 500 || callerAllocaBytes >= allocaCallerCap)) ||
            (isLto && callerAllocaBytes + calleeAllocaBytes >= 4096u && calleeInsts > 160)) {
          continue;
        }

        llvm::InlineParams localParams = params;
        const int extraExpandCost =
            static_cast<int>(std::min<size_t>(estimateNetInlineExtraInsts(*callee), 2000u)) * 5;
        localParams.DefaultThreshold = std::max(50, params.DefaultThreshold - extraExpandCost);
        localParams.HintThreshold = std::max(75, params.HintThreshold.value_or(4500) - extraExpandCost);
        auto &calleeTTI = fam.getResult<llvm::TargetIRAnalysis>(*callee);
        llvm::InlineCost ic = llvm::getInlineCost(*cb, callee, localParams, calleeTTI, getAC, getTLI);
        if (ic.isNever() || (!ic.isAlways() && !static_cast<bool>(ic))) continue;

        llvm::InlineFunctionInfo ifi(getAC);
        llvm::InlineResult ir = llvm::InlineFunction(
            *cb, ifi, /*MergeAttributes=*/false, /*CalleeAAR=*/nullptr, /*InsertLifetime=*/true);
        if (ir.isSuccess()) {
          report.postSroaInlinedCalls++;
          inlinedInCaller++;
          callerChanged = true;
          roundChanged = true;
        }
      }

      if (callerChanged) {
        clearFastMathFlagsInFn(caller);
        fam.invalidate(caller, llvm::PreservedAnalyses::none());
        preInlineFpm.run(caller, fam);
        clearFastMathFlagsInFn(caller);
      }
    }

    if (!roundChanged) break;
  }

  // Eliminate dead low-32-bit value tags (`ret.0` bits 0..31 and `arg 1` packed tags) across
  // closed-world internal `__tsfg_ub_*` functions under `release-lto`. Preserves `ret.0` bits
  // 32..63 (`status` trap/exception code) verbatim.
  if (isLtoProfile) {
    // Drop dead internal boxed wrappers (e.g. `tsfg_hot_fn_N`) before checking callers so dead
    // wrapper stores of `ret.0` don't keep `__tsfg_ub_*` value tags artificially live.
    eliminateDeadInternalFns(llvmMod, report);
    auto isUbStructRet = [](const llvm::Function &f) -> bool {
      auto *st = llvm::dyn_cast<llvm::StructType>(f.getReturnType());
      return st && st->getNumElements() == 2 &&
             st->getElementType(0)->isIntegerTy(64) &&
             st->getElementType(1)->isIntegerTy(64);
    };
    llvm::SmallVector<llvm::Function *, 32> eligible;
    llvm::SmallPtrSet<const llvm::Function *, 32> eligibleSet;
    for (auto &f : llvmMod) {
      if (f.isDeclaration() || !f.hasLocalLinkage()) continue;
      if (!f.getName().starts_with("__tsfg_ub_")) continue;
      if (f.arg_size() < 2 || !f.getArg(1)->getType()->isIntegerTy(64)) continue;
      if (!isUbStructRet(f) || f.hasAddressTaken()) continue;
      bool usersOk = true;
      for (const llvm::User *u : f.users()) {
        const auto *cb = llvm::dyn_cast<llvm::CallBase>(u);
        if (!cb || cb->getCalledFunction() != &f || cb->isMustTailCall() || cb->hasOperandBundles()) {
          usersOk = false;
          break;
        }
      }
      if (!usersOk) continue;
      eligible.push_back(&f);
      eligibleSet.insert(&f);
    }
    if (!eligible.empty()) {
      llvm::DenseMap<const llvm::Function *, bool> retTagLive;
      llvm::DenseMap<const llvm::Function *, bool> paramTagLive;
      for (const llvm::Function *f : eligible) {
        retTagLive[f] = false;
        paramTagLive[f] = false;
      }

      auto isStatusExtract = [](const llvm::Value *usr, const llvm::Value *cur) -> bool {
        if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(usr)) {
          if (bo->getOpcode() != llvm::Instruction::LShr || bo->getOperand(0) != cur) return false;
          const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
          return ci && ci->getZExtValue() >= 32u;
        }
        if (const auto *ic = llvm::dyn_cast<llvm::ICmpInst>(usr)) {
          if (ic->getOperand(0) != cur) return false;
          const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
          if (!ci) return false;
          const auto pred = ic->getPredicate();
          const uint64_t rhs = ci->getZExtValue();
          return ((pred == llvm::ICmpInst::ICMP_ULT || pred == llvm::ICmpInst::ICMP_UGE) &&
                  rhs == 0x100000000ULL) ||
                 ((pred == llvm::ICmpInst::ICMP_ULE || pred == llvm::ICmpInst::ICMP_UGT) &&
                  rhs == 0xFFFFFFFFULL);
        }
        return false;
      };
      auto isOnlyDeadTagFlow = [&](const llvm::Value *root, const llvm::Function *ownerF,
                                   bool rootIsRetWord0) -> bool {
        llvm::SmallPtrSet<const llvm::Value *, 32> visited[2];
        llvm::SmallVector<std::pair<const llvm::Value *, bool>, 32> wl; // (val, mayTaintHi32)
        const bool initHi = !rootIsRetWord0;
        wl.push_back({root, initHi});
        visited[initHi ? 1 : 0].insert(root);
        while (!wl.empty()) {
          auto [cur, mayTaintHi] = wl.pop_back_val();
          for (const llvm::Use &use : cur->uses()) {
            const llvm::User *usr = use.getUser();
            if (cur == root && rootIsRetWord0 && isStatusExtract(usr, cur)) {
              continue;
            }
            if (const auto *ti = llvm::dyn_cast<llvm::TruncInst>(usr)) {
              const bool nextHi = (ti->getType()->getIntegerBitWidth() <= 32u) ? false : mayTaintHi;
              if (visited[nextHi ? 1 : 0].insert(ti).second) wl.push_back({ti, nextHi});
              continue;
            }
            if (const auto *zi = llvm::dyn_cast<llvm::ZExtInst>(usr)) {
              if (zi->getType()->getIntegerBitWidth() > 64u) return false;
              const bool nextHi = (cur->getType()->getIntegerBitWidth() <= 32u) ? false : mayTaintHi;
              if (visited[nextHi ? 1 : 0].insert(zi).second) wl.push_back({zi, nextHi});
              continue;
            }
            if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(usr)) {
              auto opc = bo->getOpcode();
              if (opc == llvm::Instruction::And) {
                bool nextHi = mayTaintHi;
                const llvm::Value *other = bo->getOperand(use.getOperandNo() == 0 ? 1 : 0);
                if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(other)) {
                  if ((ci->getZExtValue() & 0xFFFFFFFF00000000ULL) == 0ULL) nextHi = false;
                }
                if (visited[nextHi ? 1 : 0].insert(bo).second) wl.push_back({bo, nextHi});
                continue;
              }
              if (opc == llvm::Instruction::Or || opc == llvm::Instruction::Xor) {
                if (visited[mayTaintHi ? 1 : 0].insert(bo).second) wl.push_back({bo, mayTaintHi});
                continue;
              }
              if (opc == llvm::Instruction::Shl || opc == llvm::Instruction::LShr) {
                if (use.getOperandNo() != 0) return false;
                const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
                if (!ci) return false;
                bool nextHi = mayTaintHi;
                if (opc == llvm::Instruction::Shl && ci->getZExtValue() > 0u) nextHi = true;
                if (opc == llvm::Instruction::LShr && ci->getZExtValue() >= 32u) nextHi = false;
                if (visited[nextHi ? 1 : 0].insert(bo).second) wl.push_back({bo, nextHi});
                continue;
              }
              return false;
            }
            if (llvm::isa<llvm::PHINode>(usr)) {
              if (visited[mayTaintHi ? 1 : 0].insert(usr).second) wl.push_back({usr, mayTaintHi});
              continue;
            }
            if (const auto *si = llvm::dyn_cast<llvm::SelectInst>(usr)) {
              if (use.getOperandNo() == 0) return false;
              if (visited[mayTaintHi ? 1 : 0].insert(si).second) wl.push_back({si, mayTaintHi});
              continue;
            }
            if (const auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(usr)) {
              if (iv->getIndices().size() != 1 || iv->getIndices()[0] != 0) return false;
              if (use.getOperandNo() != 1) return false;
              if (mayTaintHi || !eligibleSet.count(ownerF) || retTagLive[ownerF]) return false;
              auto allReachRet = [](const llvm::Value *agg) -> bool {
                llvm::SmallPtrSet<const llvm::Value *, 16> seen;
                llvm::SmallVector<const llvm::Value *, 16> stack;
                stack.push_back(agg);
                seen.insert(agg);
                while (!stack.empty()) {
                  const llvm::Value *curAgg = stack.pop_back_val();
                  for (const llvm::Use &au : curAgg->uses()) {
                    const llvm::User *auUser = au.getUser();
                    if (llvm::isa<llvm::ReturnInst>(auUser)) continue;
                    if (const auto *iv2 = llvm::dyn_cast<llvm::InsertValueInst>(auUser)) {
                      if (au.getOperandNo() == 0 && iv2->getIndices().size() == 1 &&
                          iv2->getIndices()[0] == 1) {
                        if (seen.insert(iv2).second) stack.push_back(iv2);
                        continue;
                      }
                      return false;
                    }
                    if (llvm::isa<llvm::PHINode>(auUser)) {
                      if (seen.insert(auUser).second) stack.push_back(auUser);
                      continue;
                    }
                    return false;
                  }
                }
                return true;
              };
              if (!allReachRet(iv)) return false;
              continue;
            }
            if (const auto *cb = llvm::dyn_cast<llvm::CallBase>(usr)) {
              const llvm::Function *callee = cb->getCalledFunction();
              if (!callee || !eligibleSet.count(callee)) return false;
              if (use.getOperandNo() != 1 || paramTagLive[callee]) return false;
              continue;
            }
            return false;
          }
        }
        return true;
      };

      bool fpChanged = true;
      while (fpChanged) {
        fpChanged = false;
        for (const llvm::Function *f : eligible) {
          if (!retTagLive[f]) {
            for (const llvm::User *u : f->users()) {
              const auto *cb = llvm::cast<llvm::CallBase>(u);
              const llvm::Function *caller = cb->getFunction();
              for (const llvm::User *cu : cb->users()) {
                const auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(cu);
                if (!ev || ev->getIndices().size() != 1) {
                  retTagLive[f] = true;
                  fpChanged = true;
                  break;
                }
                if (ev->getIndices()[0] == 0 && !isOnlyDeadTagFlow(ev, caller, /*rootIsRetWord0=*/true)) {
                  retTagLive[f] = true;
                  fpChanged = true;
                  break;
                }
              }
              if (retTagLive[f]) break;
            }
          }
          if (!paramTagLive[f]) {
            if (!isOnlyDeadTagFlow(f->getArg(1), f, /*rootIsRetWord0=*/false)) {
              paramTagLive[f] = true;
              fpChanged = true;
            }
          }
        }
      }

      llvm::SmallPtrSet<llvm::Function *, 32> dirtyFns;
      llvm::IntegerType *i64Ty = llvm::Type::getInt64Ty(llvmMod.getContext());
      llvm::ConstantInt *zero64 = llvm::ConstantInt::get(i64Ty, 0);
      llvm::ConstantInt *statusMask = llvm::ConstantInt::get(i64Ty, 0xFFFFFFFF00000000ULL);
      for (llvm::Function *f : eligible) {
        if (!retTagLive[f]) {
          // Push `statusMask` onto producing `ConstantStruct` / `InsertValue(0)` leaves of
          // `ret`-only `{i64, i64}` aggregates so LLVM doesn't leave a merged `and %ev0, -4294967296`
          // right before `ret` (which hides constant ok-tags like `0` from `optimizeSelfRecursiveFuelInFn`
          // and prevents `.rec.rf` emission on `awfy-queens`).
          auto isLow32Zero = [](const llvm::Value *v) -> bool {
            if (const auto *ci = llvm::dyn_cast<llvm::ConstantInt>(v)) {
              return (ci->getZExtValue() & 0xFFFFFFFFULL) == 0ULL;
            }
            if (const auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(v)) {
              if (bo->getOpcode() == llvm::Instruction::Shl) {
                if (const auto *sh = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1))) {
                  return sh->getZExtValue() >= 32u;
                }
              }
              if (bo->getOpcode() == llvm::Instruction::And) {
                for (unsigned k = 0; k < 2; ++k) {
                  if (const auto *m = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(k))) {
                    if ((m->getZExtValue() & 0xFFFFFFFFULL) == 0ULL) return true;
                  }
                }
              }
            }
            return false;
          };
          auto maskScalar0 = [&](llvm::Value *v, llvm::Instruction *insertPt) -> llvm::Value * {
            if (isLow32Zero(v)) return v;
            if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(v)) {
              return llvm::ConstantInt::get(i64Ty, ci->getZExtValue() & 0xFFFFFFFF00000000ULL);
            }
            llvm::IRBuilder<> b(insertPt);
            return b.CreateAnd(v, statusMask);
          };
          auto maskAggLeaf = [&](llvm::Value *v, llvm::Instruction *insertPt) -> llvm::Value * {
            if (llvm::isa<llvm::ConstantAggregateZero>(v) || llvm::isa<llvm::UndefValue>(v)) return v;
            if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(v)) {
              llvm::Constant *e0 = cs->getAggregateElement(0u);
              llvm::Constant *e1 = cs->getAggregateElement(1u);
              if (auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(e0)) {
                uint64_t masked = c0->getZExtValue() & 0xFFFFFFFF00000000ULL;
                if (masked == c0->getZExtValue()) return v;
                return llvm::ConstantStruct::get(
                    cs->getType(), {llvm::ConstantInt::get(i64Ty, masked), e1});
              }
              if (llvm::isa<llvm::UndefValue>(e0)) {
                return llvm::ConstantStruct::get(cs->getType(), {zero64, e1});
              }
            }
            llvm::IRBuilder<> b(insertPt);
            llvm::Value *ev0 = b.CreateExtractValue(v, {0});
            if (isLow32Zero(ev0)) return v;
            return b.CreateInsertValue(v, b.CreateAnd(ev0, statusMask), {0});
          };

          llvm::SmallPtrSet<llvm::Instruction *, 32> retOnlyAggs;
          llvm::SmallVector<llvm::Instruction *, 32> aggStack;
          bool canPushAll = true;
          for (auto &bb : *f) {
            auto *ri = llvm::dyn_cast<llvm::ReturnInst>(bb.getTerminator());
            if (!ri || !ri->getReturnValue()) continue;
            if (auto *ai = llvm::dyn_cast<llvm::Instruction>(ri->getReturnValue())) {
              if ((llvm::isa<llvm::PHINode>(ai) || llvm::isa<llvm::SelectInst>(ai) ||
                   llvm::isa<llvm::InsertValueInst>(ai)) &&
                  retOnlyAggs.insert(ai).second) {
                aggStack.push_back(ai);
              }
            }
          }
          while (!aggStack.empty() && canPushAll) {
            llvm::Instruction *cur = aggStack.pop_back_val();
            for (const llvm::User *u : cur->users()) {
              if (llvm::isa<llvm::ReturnInst>(u)) continue;
              auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
              if (!ui || !retOnlyAggs.count(ui)) {
                canPushAll = false;
                break;
              }
            }
            if (!canPushAll) break;
            auto enqueuePred = [&](llvm::Value *pv) {
              auto *pi = llvm::dyn_cast<llvm::Instruction>(pv);
              if (!pi) return;
              if (llvm::isa<llvm::PHINode>(pi) || llvm::isa<llvm::SelectInst>(pi) ||
                  llvm::isa<llvm::InsertValueInst>(pi)) {
                if (retOnlyAggs.insert(pi).second) aggStack.push_back(pi);
              }
            };
            if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
              for (llvm::Value *iv : pn->incoming_values()) enqueuePred(iv);
            } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(cur)) {
              enqueuePred(si->getTrueValue());
              enqueuePred(si->getFalseValue());
            } else if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(cur)) {
              if (iv->getIndices().size() == 1 && iv->getIndices()[0] == 1) {
                enqueuePred(iv->getAggregateOperand());
              } else if (iv->getIndices().size() != 1 || iv->getIndices()[0] != 0) {
                canPushAll = false;
              }
            }
          }
          // Re-verify all members only feed ret or other members (in case of late discovery)
          // and that PHI fallback insertions never land before an InvokeInst / terminator def.
          if (canPushAll) {
            for (llvm::Instruction *ai : retOnlyAggs) {
              for (const llvm::User *u : ai->users()) {
                if (llvm::isa<llvm::ReturnInst>(u)) continue;
                auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
                if (!ui || !retOnlyAggs.count(ui)) {
                  canPushAll = false;
                  break;
                }
              }
              if (canPushAll) {
                if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ai)) {
                  for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
                    llvm::Value *inV = pn->getIncomingValue(k);
                    auto *inI = llvm::dyn_cast<llvm::Instruction>(inV);
                    if (inI && retOnlyAggs.count(inI)) continue;
                    llvm::Instruction *term = pn->getIncomingBlock(k)->getTerminator();
                    if (inV == term || llvm::isa<llvm::InvokeInst>(term)) {
                      canPushAll = false;
                      break;
                    }
                  }
                }
              }
              if (!canPushAll) break;
            }
          }

          if (canPushAll && !retOnlyAggs.empty()) {
            for (llvm::Instruction *ai : retOnlyAggs) {
              if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ai)) {
                llvm::DenseMap<std::pair<llvm::BasicBlock *, llvm::Value *>, llvm::Value *>
                    phiMaskedCache;
                for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
                  llvm::Value *inV = pn->getIncomingValue(k);
                  auto *inI = llvm::dyn_cast<llvm::Instruction>(inV);
                  if (inI && retOnlyAggs.count(inI)) continue;
                  llvm::BasicBlock *predBB = pn->getIncomingBlock(k);
                  auto key = std::make_pair(predBB, inV);
                  auto cit = phiMaskedCache.find(key);
                  if (cit != phiMaskedCache.end()) {
                    pn->setIncomingValue(k, cit->second);
                    continue;
                  }
                  llvm::Instruction *term = predBB->getTerminator();
                  llvm::Value *masked = inV;
                  if (auto *cs = llvm::dyn_cast<llvm::ConstantStruct>(inV)) {
                    masked = maskAggLeaf(cs, term);
                  } else if (!llvm::isa<llvm::ConstantAggregateZero>(inV) &&
                             !llvm::isa<llvm::UndefValue>(inV)) {
                    masked = maskAggLeaf(inV, term);
                  }
                  phiMaskedCache[key] = masked;
                  pn->setIncomingValue(k, masked);
                }
              } else if (auto *si = llvm::dyn_cast<llvm::SelectInst>(ai)) {
                for (unsigned opIdx : {1u, 2u}) {
                  llvm::Value *sv = si->getOperand(opIdx);
                  auto *sI = llvm::dyn_cast<llvm::Instruction>(sv);
                  if (sI && retOnlyAggs.count(sI)) continue;
                  si->setOperand(opIdx, maskAggLeaf(sv, si));
                }
              } else if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(ai)) {
                if (iv->getIndices().size() == 1 && iv->getIndices()[0] == 0) {
                  iv->setOperand(1, maskScalar0(iv->getInsertedValueOperand(), iv));
                } else if (iv->getIndices().size() == 1 && iv->getIndices()[0] == 1) {
                  llvm::Value *agg = iv->getAggregateOperand();
                  auto *aggI = llvm::dyn_cast<llvm::Instruction>(agg);
                  if (!aggI || !retOnlyAggs.count(aggI)) {
                    iv->setOperand(0, maskAggLeaf(agg, iv));
                  }
                }
              }
            }
            for (auto &bb : *f) {
              auto *ri = llvm::dyn_cast<llvm::ReturnInst>(bb.getTerminator());
              if (!ri || !ri->getReturnValue()) continue;
              auto *rI = llvm::dyn_cast<llvm::Instruction>(ri->getReturnValue());
              if (rI && retOnlyAggs.count(rI)) continue;
              ri->setOperand(0, maskAggLeaf(ri->getReturnValue(), ri));
            }
          } else {
            for (auto &bb : *f) {
              auto *ri = llvm::dyn_cast<llvm::ReturnInst>(bb.getTerminator());
              if (!ri || !ri->getReturnValue()) continue;
              ri->setOperand(0, maskAggLeaf(ri->getReturnValue(), ri));
            }
          }
          dirtyFns.insert(f);
        }
        if (!paramTagLive[f]) {
          f->getArg(1)->replaceAllUsesWith(zero64);
          for (llvm::User *u : f->users()) {
            auto *cb = llvm::cast<llvm::CallBase>(u);
            if (cb->getArgOperand(1) != zero64) {
              cb->setArgOperand(1, zero64);
              dirtyFns.insert(cb->getFunction());
            }
          }
          dirtyFns.insert(f);
        }
      }
      for (llvm::Function *df : dirtyFns) {
        if (!df || df->isDeclaration()) continue;
        clearFastMathFlagsInFn(*df);
        fam.invalidate(*df, llvm::PreservedAnalyses::none());
        preInlineFpm.run(*df, fam);
        clearFastMathFlagsInFn(*df);
      }
    }
  }

  // Collapse PHI/Select SCCs whose external data inputs are all the same exact integer or null
  // constant (e.g. loop-carried value-tag PHIs like `select %c, %phi, i16 3` after inlining).
  // Eliminating these before loop fuel cloning / `TsfgStrictLoopVectorizePass` drops dead tag
  // registers and unblocks vectorization on clean scalar loops (`awfy-bounce`).
  auto foldConstPhiSelectSccsInFn = [](llvm::Function &f) -> bool {
    struct LatticeVal {
      uint8_t kind = 0; // 0 = Top, 1 = Const, 2 = Bottom
      llvm::Constant *val = nullptr;
    };
    llvm::DenseMap<const llvm::Instruction *, LatticeVal> state;
    llvm::SmallVector<llvm::Instruction *, 64> worklist;
    llvm::SmallPtrSet<const llvm::Instruction *, 32> inQueue;
    for (llvm::BasicBlock &bb : f) {
      for (llvm::Instruction &inst : bb) {
        if (!llvm::isa<llvm::PHINode>(&inst) && !llvm::isa<llvm::SelectInst>(&inst)) continue;
        llvm::Type *ty = inst.getType();
        if (!ty->isIntegerTy() && !ty->isPointerTy()) continue;
        state[&inst] = {};
        worklist.push_back(&inst);
        inQueue.insert(&inst);
      }
    }
    if (worklist.empty()) return false;

    auto meetOperand = [&](LatticeVal &acc, llvm::Value *op, const llvm::Instruction *self) {
      if (acc.kind == 2 || op == self) return;
      llvm::Constant *c = nullptr;
      if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(op)) {
        c = ci;
      } else if (auto *cpn = llvm::dyn_cast<llvm::ConstantPointerNull>(op)) {
        c = cpn;
      } else if (auto *oi = llvm::dyn_cast<llvm::Instruction>(op)) {
        auto it = state.find(oi);
        if (it == state.end() || it->second.kind == 2) {
          acc.kind = 2;
          acc.val = nullptr;
          return;
        }
        if (it->second.kind == 0) return;
        c = it->second.val;
      } else {
        acc.kind = 2;
        acc.val = nullptr;
        return;
      }
      if (acc.kind == 0) {
        acc.kind = 1;
        acc.val = c;
      } else if (acc.val != c) {
        acc.kind = 2;
        acc.val = nullptr;
      }
    };

    while (!worklist.empty()) {
      llvm::Instruction *cur = worklist.pop_back_val();
      inQueue.erase(cur);
      LatticeVal oldVal = state[cur];
      if (oldVal.kind == 2) continue;
      LatticeVal next{};
      if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
        for (llvm::Value *inV : pn->incoming_values()) {
          meetOperand(next, inV, cur);
          if (next.kind == 2) break;
        }
      } else {
        auto *si = llvm::cast<llvm::SelectInst>(cur);
        meetOperand(next, si->getTrueValue(), cur);
        if (next.kind != 2) meetOperand(next, si->getFalseValue(), cur);
      }
      if (next.kind == oldVal.kind && next.val == oldVal.val) continue;
      state[cur] = next;
      for (llvm::User *u : cur->users()) {
        auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
        if (ui && state.count(ui) && inQueue.insert(ui).second) {
          worklist.push_back(ui);
        }
      }
    }

    llvm::SmallVector<std::pair<llvm::Instruction *, llvm::Constant *>, 32> toReplace;
    for (auto &kv : state) {
      if (kv.second.kind == 1 && kv.second.val) {
        toReplace.push_back({const_cast<llvm::Instruction *>(kv.first), kv.second.val});
      }
    }
    if (toReplace.empty()) return false;
    for (auto &[inst, c] : toReplace) {
      inst->replaceAllUsesWith(c);
    }
    for (auto &[inst, c] : toReplace) {
      inst->eraseFromParent();
    }
    return true;
  };
  for (auto &f : llvmMod) {
    if (f.isDeclaration() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
    if (foldConstPhiSelectSccsInFn(f)) {
      fam.invalidate(f, llvm::PreservedAnalyses::none());
    }
  }

  // Promote read+written monomorphic CompactObj8/CompactObj16 fields of a loop-invariant
  // receiver (e.g. `Scheduler.{currentTask,holdCount,queuePacketCount,currentTaskIdentity}` in
  // `awfy-richards` `fn_27`) into entry `alloca` slots across allocation-free loops.
  // Eliminates in-loop write barriers and heap reloads on `this.currentTask = cur`, flushing
  // back through the original helper on every loop exit edge.
  if (isLtoProfile) {
    // Extract the root-class scope tagged under non-aliasing domain "tsfg_cls_dom".
    // Never carries !noalias, so LLVM AliasAnalysis ignores it; sound here strictly
    // because `loopOk` proves the loop has zero allocations, frees, or unknown calls.
    auto getTsfgRootCls = [](const llvm::Instruction *inst) -> llvm::StringRef {
      const llvm::MDNode *scopes = inst->getMetadata(llvm::LLVMContext::MD_alias_scope);
      if (!scopes) return {};
      for (const llvm::MDOperand &op : scopes->operands()) {
        const auto *sc = llvm::dyn_cast_or_null<llvm::MDNode>(op.get());
        if (!sc || sc->getNumOperands() < 2) continue;
        const auto *dom = llvm::dyn_cast_or_null<llvm::MDNode>(sc->getOperand(1).get());
        if (!dom || dom->getNumOperands() < 1) continue;
        const auto *domStr = dom->getNumOperands() >= 2
                                 ? llvm::dyn_cast_or_null<llvm::MDString>(dom->getOperand(1).get())
                                 : nullptr;
        if (!domStr) domStr = llvm::dyn_cast_or_null<llvm::MDString>(dom->getOperand(0).get());
        if (!domStr || domStr->getString() != "tsfg_cls_dom") continue;
        const auto *scStr = sc->getNumOperands() >= 3
                                ? llvm::dyn_cast_or_null<llvm::MDString>(sc->getOperand(2).get())
                                : llvm::dyn_cast_or_null<llvm::MDString>(sc->getOperand(0).get());
        if (scStr && scStr->getString().starts_with("cls_")) return scStr->getString();
      }
      return {};
    };

    auto parseCompactObjCall = [](llvm::CallBase *cb, bool &isSetOut, bool &isRefOut,
                                  bool &isC8Out, llvm::Value *&engOut, llvm::Value *&objOut,
                                  llvm::Value *&slotOrOffOut, llvm::Value *&valOut,
                                  int64_t &byteOffOut) -> bool {
      llvm::Function *cf = cb->getCalledFunction();
      if (!cf) return false;
      llvm::StringRef nm = cf->getName();
      if (nm == "__tsfg_rt_obj_get_scalar_compact8" ||
          nm == "__tsfg_rt_obj_get_scalar_compact16") {
        if (cb->arg_size() != 2) return false;
        isSetOut = false;
        isRefOut = false;
        isC8Out = nm.ends_with("8");
        engOut = nullptr;
        objOut = cb->getArgOperand(0);
        slotOrOffOut = cb->getArgOperand(1);
        valOut = nullptr;
      } else if (nm == "__tsfg_rt_obj_set_scalar_compact8" ||
                 nm == "__tsfg_rt_obj_set_scalar_compact16") {
        if (cb->arg_size() != 3) return false;
        isSetOut = true;
        isRefOut = false;
        isC8Out = nm.ends_with("8");
        engOut = nullptr;
        objOut = cb->getArgOperand(0);
        slotOrOffOut = cb->getArgOperand(1);
        valOut = cb->getArgOperand(2);
      } else if (nm == "__tsfg_rt_obj_get_ref_compact8" ||
                 nm == "__tsfg_rt_obj_get_ref_compact16") {
        if (cb->arg_size() != 2) return false;
        isSetOut = false;
        isRefOut = true;
        isC8Out = nm.ends_with("8");
        engOut = nullptr;
        objOut = cb->getArgOperand(0);
        slotOrOffOut = cb->getArgOperand(1);
        valOut = nullptr;
      } else if (nm == "__tsfg_rt_obj_set_ref_compact8" ||
                 nm == "__tsfg_rt_obj_set_ref_compact16") {
        if (cb->arg_size() != 5) return false;
        isSetOut = true;
        isRefOut = true;
        isC8Out = nm.ends_with("8");
        engOut = cb->getArgOperand(0);
        objOut = cb->getArgOperand(1);
        slotOrOffOut = cb->getArgOperand(3);
        valOut = cb->getArgOperand(4);
      } else {
        return false;
      }
      auto *ci = llvm::dyn_cast<llvm::ConstantInt>(slotOrOffOut);
      if (!ci) return false;
      int64_t hdr = isC8Out ? 8 : 16;
      byteOffOut = isRefOut ? ci->getSExtValue() : (hdr + 8 * ci->getSExtValue());
      return byteOffOut >= hdr && byteOffOut < 256;
    };

    auto isLocalAllocaPtr = [](const llvm::Value *p) -> bool {
      llvm::SmallVector<const llvm::Value *, 16> wl{p};
      llvm::SmallPtrSet<const llvm::Value *, 32> seen{p};
      while (!wl.empty()) {
        const llvm::Value *cur = wl.pop_back_val();
        if (wl.size() > 24 || seen.size() > 32) return false;
        if (llvm::isa<llvm::AllocaInst>(cur)) continue;
        if (auto *gep = llvm::dyn_cast<llvm::GEPOperator>(cur)) {
          const llvm::Value *bp = gep->getPointerOperand();
          if (seen.insert(bp).second) wl.push_back(bp);
          continue;
        }
        if (auto *bc = llvm::dyn_cast<llvm::BitCastOperator>(cur)) {
          const llvm::Value *bp = bc->getOperand(0);
          if (seen.insert(bp).second) wl.push_back(bp);
          continue;
        }
        if (auto *asc = llvm::dyn_cast<llvm::AddrSpaceCastOperator>(cur)) {
          const llvm::Value *bp = asc->getOperand(0);
          if (seen.insert(bp).second) wl.push_back(bp);
          continue;
        }
        if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur)) {
          for (const llvm::Value *iv : pn->incoming_values()) {
            if (seen.insert(iv).second) wl.push_back(iv);
          }
          continue;
        }
        if (auto *si = llvm::dyn_cast<llvm::SelectInst>(cur)) {
          for (const llvm::Value *sv : {si->getTrueValue(), si->getFalseValue()}) {
            if (seen.insert(sv).second) wl.push_back(sv);
          }
          continue;
        }
        return false;
      }
      return true;
    };

    auto getConstByteOff = [](const llvm::Value *p, const llvm::DataLayout &DL,
                              const llvm::Value *&baseOut, int64_t &offOut) -> bool {
      llvm::APInt off(DL.getIndexSizeInBits(p->getType()->getPointerAddressSpace()), 0);
      const llvm::Value *cur = p->stripAndAccumulateConstantOffsets(DL, off, /*AllowNonInbounds=*/true);
      if (cur == p && llvm::isa<llvm::GEPOperator>(p)) return false;
      baseOut = cur;
      offOut = off.getSExtValue();
      return true;
    };

    auto isSafeLoopHelper = [&isLocalAllocaPtr](llvm::CallBase *cb) -> bool {
      llvm::Function *cf = cb->getCalledFunction();
      if (!cf) return false;
      llvm::StringRef nm = cf->getName();
      if (cf->isIntrinsic()) {
        switch (cf->getIntrinsicID()) {
        case llvm::Intrinsic::memset:
          return cb->arg_size() >= 1 && isLocalAllocaPtr(cb->getArgOperand(0));
        case llvm::Intrinsic::sadd_sat:
        case llvm::Intrinsic::uadd_sat:
        case llvm::Intrinsic::ssub_sat:
        case llvm::Intrinsic::usub_sat:
        case llvm::Intrinsic::sadd_with_overflow:
        case llvm::Intrinsic::uadd_with_overflow:
        case llvm::Intrinsic::ssub_with_overflow:
        case llvm::Intrinsic::usub_with_overflow:
        case llvm::Intrinsic::smul_with_overflow:
        case llvm::Intrinsic::umul_with_overflow:
        case llvm::Intrinsic::expect:
        case llvm::Intrinsic::assume:
        case llvm::Intrinsic::lifetime_start:
        case llvm::Intrinsic::lifetime_end:
        case llvm::Intrinsic::cttz:
        case llvm::Intrinsic::ctlz:
        case llvm::Intrinsic::ctpop:
        case llvm::Intrinsic::abs:
        case llvm::Intrinsic::smin:
        case llvm::Intrinsic::smax:
        case llvm::Intrinsic::umin:
        case llvm::Intrinsic::umax:
        case llvm::Intrinsic::bswap:
        case llvm::Intrinsic::fshl:
        case llvm::Intrinsic::fshr:
          return true;
        default:
          return cf->getName().starts_with("llvm.dbg.");
        }
      }
      if (nm == "tsfg_rt_fuel_step" || nm == "tsfg_rt_record_aot_frame" ||
          nm == "tsfg_rt_set_trap" || nm == "tsfg_rt_get_trap" ||
          nm == "tsfg_rt_has_exc" || nm == "tsfg_rt_clear_trap" ||
          nm == "tsfg_rt_push_shadow_frame" || nm == "tsfg_rt_pop_shadow_frame") {
        return true;
      }
      return nm == "__tsfg_rt_obj_get_scalar_compact8" ||
             nm == "__tsfg_rt_obj_get_scalar_compact16" ||
             nm == "__tsfg_rt_obj_set_scalar_compact8" ||
             nm == "__tsfg_rt_obj_set_scalar_compact16" ||
             nm == "__tsfg_rt_obj_get_ref_compact8" ||
             nm == "__tsfg_rt_obj_get_ref_compact16" ||
             nm == "__tsfg_rt_obj_set_ref_compact8" ||
             nm == "__tsfg_rt_obj_set_ref_compact16";
    };

    auto canonicalObjKey = [](llvm::Value *p, llvm::Value *&keyOut) -> bool {
      llvm::Value *cur = p->stripPointerCasts();
      if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(cur)) {
        keyOut = itp->getOperand(0);
        return true;
      }
      keyOut = cur;
      return false;
    };

    const llvm::DataLayout &DL = llvmMod.getDataLayout();
    auto resolveInvSlotKey = [&](llvm::Value *rawObj, llvm::Loop *L,
                                 const llvm::SmallPtrSetImpl<const llvm::BasicBlock *> &loopBBs,
                                 llvm::Value *&loadPtrOut, llvm::Value *&keyOut,
                                 bool &isIntOut, llvm::Type *&loadTyOut,
                                 const llvm::Value *&slotBaseOut, int64_t &slotOffOut) -> bool {
      slotBaseOut = nullptr;
      slotOffOut = -1;
      llvm::Value *curVal = rawObj;
      bool sawIntToPtr = false;
      for (int depth = 0; depth < 6; ++depth) {
        llvm::Value *k = nullptr;
        if (canonicalObjKey(curVal, k)) sawIntToPtr = true;
        if (L->isLoopInvariant(k) && !llvm::isa<llvm::ConstantPointerNull>(k) &&
            !(sawIntToPtr && llvm::isa<llvm::ConstantInt>(k) &&
              llvm::cast<llvm::ConstantInt>(k)->isZero())) {
          loadPtrOut = nullptr;
          keyOut = k;
          isIntOut = sawIntToPtr;
          loadTyOut = nullptr;
          return true;
        }
        auto *li = llvm::dyn_cast<llvm::LoadInst>(k);
        if (!li || !isLocalAllocaPtr(li->getPointerOperand())) return false;
        const llvm::Value *slotBase = nullptr;
        int64_t slotOff = 0;
        if (!getConstByteOff(li->getPointerOperand(), DL, slotBase, slotOff)) return false;
        auto *ai = llvm::dyn_cast<llvm::AllocaInst>(slotBase);
        if (!ai || !ai->isStaticAlloca()) return false;
        int64_t loadBytes = DL.getTypeStoreSize(li->getType()).getFixedValue();
        // Backward CFG walk from `li` (up to 64 blocks inside `L`) across diamonds (e.g.
        // `fuel.step` checks and CHA arms) to forward a unique dominating store to `(ai, slotOff)`.
        llvm::Value *fwdVal = nullptr;
        bool aborted = false;
        llvm::SmallVector<std::pair<llvm::BasicBlock *, llvm::Instruction *>, 16> bw;
        llvm::SmallPtrSet<llvm::BasicBlock *, 32> seenBW;
        bw.push_back({li->getParent(), li});
        while (!bw.empty() && !aborted) {
          auto [curBB, startBefore] = bw.pop_back_val();
          bool hitStore = false;
          llvm::BasicBlock::iterator it = startBefore ? startBefore->getIterator() : curBB->end();
          while (it != curBB->begin()) {
            --it;
            llvm::Instruction &ins = *it;
            if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&ins)) {
              const llvm::Value *sb = nullptr;
              int64_t so = 0;
              if (!getConstByteOff(si->getPointerOperand(), DL, sb, so)) {
                if (isLocalAllocaPtr(si->getPointerOperand())) { aborted = true; break; }
                continue;
              }
              if (sb == ai) {
                int64_t sBytes = DL.getTypeStoreSize(si->getValueOperand()->getType()).getFixedValue();
                if (so == slotOff && sBytes == loadBytes &&
                    si->getValueOperand()->getType() == li->getType()) {
                  if (!fwdVal) fwdVal = si->getValueOperand();
                  else if (fwdVal != si->getValueOperand()) { aborted = true; break; }
                  hitStore = true;
                  break;
                }
                if (so < slotOff + loadBytes && slotOff < so + sBytes) {
                  aborted = true;
                  break;
                }
              }
            } else if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&ins)) {
              if (auto *cf = cb->getCalledFunction();
                  cf && cf->isIntrinsic() && cf->getIntrinsicID() == llvm::Intrinsic::memset) {
                const llvm::Value *mb = nullptr;
                int64_t mo = 0;
                if (!getConstByteOff(cb->getArgOperand(0), DL, mb, mo) || mb == ai) {
                  aborted = true;
                  break;
                }
              }
            }
          }
          if (hitStore || aborted) continue;
          if (!loopBBs.count(curBB) || seenBW.size() >= 64) { aborted = true; break; }
          if (llvm::pred_empty(curBB)) { aborted = true; break; }
          for (llvm::BasicBlock *pBB : llvm::predecessors(curBB)) {
            if (seenBW.insert(pBB).second) bw.push_back({pBB, nullptr});
          }
        }
        if (fwdVal && !aborted) {
          curVal = fwdVal;
          continue;
        }
        // Otherwise accept `(ai, slotOff)` only if no store/memset inside `L` overwrites it.
        for (const llvm::BasicBlock *bb : loopBBs) {
          for (const llvm::Instruction &ins : *bb) {
            if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&ins)) {
              const llvm::Value *sb = nullptr;
              int64_t so = 0;
              if (!getConstByteOff(si->getPointerOperand(), DL, sb, so)) {
                if (isLocalAllocaPtr(si->getPointerOperand())) return false;
                continue;
              }
              if (sb == ai) {
                int64_t sBytes = DL.getTypeStoreSize(si->getValueOperand()->getType()).getFixedValue();
                if (so < slotOff + loadBytes && slotOff < so + sBytes) return false;
              }
            } else if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&ins)) {
              if (auto *cf = cb->getCalledFunction();
                  cf && cf->isIntrinsic() && cf->getIntrinsicID() == llvm::Intrinsic::memset) {
                const llvm::Value *mb = nullptr;
                int64_t mo = 0;
                if (!getConstByteOff(cb->getArgOperand(0), DL, mb, mo) || mb == ai) {
                  return false;
                }
              }
            }
          }
        }
        loadPtrOut = li->getPointerOperand();
        keyOut = li->getPointerOperand();
        slotBaseOut = ai;
        slotOffOut = slotOff;
        isIntOut = sawIntToPtr;
        loadTyOut = li->getType();
        return true;
      }
      return false;
    };
    llvm::IntegerType *i64Ty = llvm::Type::getInt64Ty(llvmMod.getContext());
    llvm::PointerType *ptrTy = llvm::PointerType::getUnqual(llvmMod.getContext());
    llvm::ConstantPointerNull *nullPtr = llvm::ConstantPointerNull::get(ptrTy);

    for (auto &f : llvmMod) {
      if (f.isDeclaration() || f.empty() || f.hasFnAttribute(llvm::Attribute::OptimizeNone)) continue;
      auto &LI = fam.getResult<llvm::LoopAnalysis>(f);
      if (LI.empty()) continue;

      bool fnChanged = false;
      {
        llvm::SmallVector<llvm::Loop *, 8> outerLoops(LI.begin(), LI.end());
        for (llvm::Loop *L : outerLoops) {
        llvm::BasicBlock *PH = L->getLoopPreheader();
        if (!PH) continue;
        llvm::SmallVector<llvm::BasicBlock *, 16> exitBBs;
        L->getExitBlocks(exitBBs);
        if (exitBBs.empty()) continue;
        bool hasEhExit = false;
        for (llvm::BasicBlock *exBB : exitBBs) {
          if (exBB->isEHPad()) { hasEhExit = true; break; }
        }
        if (hasEhExit) continue;

        llvm::SmallPtrSet<const llvm::BasicBlock *, 32> loopBBs;
        for (llvm::BasicBlock *bb : L->blocks()) loopBBs.insert(bb);

        bool loopOk = true;
        struct CandField {
          llvm::Value *base = nullptr;
          llvm::Value *baseKey = nullptr;
          llvm::Value *loadPtr = nullptr;
          llvm::Type *loadTy = nullptr;
          const llvm::Value *slotBase = nullptr;
          int64_t slotOff = -1;
          bool keyIsInt = false;
          int64_t byteOff = -1;
          bool isRef = false;
          bool isC8 = false;
          llvm::Value *eng = nullptr;
          llvm::Value *slotArg = nullptr;
          llvm::Value *eSlotArg = nullptr;
          llvm::Function *getFn = nullptr;
          llvm::Function *setFn = nullptr;
          llvm::StringRef rootCls;
          unsigned sets = 0;
          unsigned gets = 0;
          bool conflict = false;
          llvm::SmallVector<llvm::CallBase *, 8> directGets;
          llvm::SmallVector<llvm::CallBase *, 8> directSets;
        };
        llvm::SmallVector<CandField, 8> cands;
        llvm::SmallVector<llvm::CallBase *, 32> helperCalls;
        llvm::SmallVector<llvm::Instruction *, 32> rawNonLocalMem;

        for (llvm::BasicBlock *bb : L->blocks()) {
          llvm::Instruction *term = bb->getTerminator();
          if (llvm::isa<llvm::ReturnInst>(term) || llvm::isa<llvm::ResumeInst>(term) ||
              llvm::isa<llvm::UnreachableInst>(term) || llvm::isa<llvm::InvokeInst>(term) ||
              llvm::isa<llvm::IndirectBrInst>(term)) {
            loopOk = false;
            break;
          }
          for (llvm::Instruction &inst : *bb) {
            if (inst.isAtomic() || inst.isVolatile()) {
              loopOk = false;
              break;
            }
            if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
              if (cb->isInlineAsm() || !isSafeLoopHelper(cb)) {
                loopOk = false;
                break;
              }
              bool isSet = false, isRef = false, isC8 = false;
              llvm::Value *eng = nullptr, *obj = nullptr, *slotOrOff = nullptr, *val = nullptr;
              int64_t byteOff = -1;
              if (parseCompactObjCall(cb, isSet, isRef, isC8, eng, obj, slotOrOff, val, byteOff)) {
                helperCalls.push_back(cb);
                llvm::Value *loadPtr = nullptr, *objKey = nullptr;
                llvm::Type *loadTy = nullptr;
                const llvm::Value *sb = nullptr;
                int64_t so = -1;
                bool keyIsInt = false;
                if (resolveInvSlotKey(obj, L, loopBBs, loadPtr, objKey, keyIsInt, loadTy, sb, so)) {
                  // Encode `(base, byteOff)` using `(slotBase, slotOff)` match on existing cands.
                  size_t foundIdx = cands.size();
                  for (size_t ci = 0; ci < cands.size(); ++ci) {
                    if (cands[ci].byteOff != byteOff) continue;
                    if (loadPtr && cands[ci].loadPtr) {
                      if (cands[ci].slotBase == sb && cands[ci].slotOff == so) { foundIdx = ci; break; }
                    } else if (!loadPtr && !cands[ci].loadPtr && cands[ci].baseKey == objKey) {
                      foundIdx = ci;
                      break;
                    }
                  }
                  if (foundIdx == cands.size()) {
                    CandField cf;
                    cf.base = obj;
                    cf.baseKey = objKey;
                    cf.loadPtr = loadPtr;
                    cf.loadTy = loadTy;
                    cf.slotBase = sb;
                    cf.slotOff = so;
                    cf.keyIsInt = keyIsInt;
                    cf.byteOff = byteOff;
                    cf.isRef = isRef;
                    cf.isC8 = isC8;
                    cf.eng = eng;
                    cf.slotArg = slotOrOff;
                    cf.eSlotArg = (isSet && isRef) ? cb->getArgOperand(2) : nullptr;
                    cf.getFn = isSet ? nullptr : cb->getCalledFunction();
                    cf.setFn = isSet ? cb->getCalledFunction() : nullptr;
                    cf.rootCls = getTsfgRootCls(cb);
                    cands.push_back(std::move(cf));
                  }
                  CandField &cf = cands[foundIdx];
                  if (getTsfgRootCls(cb) != cf.rootCls) cf.rootCls = {};
                  if (cf.isRef != isRef || cf.isC8 != isC8) {
                    cf.conflict = true;
                  } else if (isSet) {
                    if (!cf.setFn) {
                      cf.setFn = cb->getCalledFunction();
                      cf.eng = eng;
                      cf.eSlotArg = isRef ? cb->getArgOperand(2) : nullptr;
                      cf.slotArg = slotOrOff;
                    } else if (cf.setFn != cb->getCalledFunction() || cf.eng != eng ||
                               cf.slotArg != slotOrOff ||
                               (isRef && cf.eSlotArg != cb->getArgOperand(2))) {
                      cf.conflict = true;
                    }
                    if (isRef && (!eng || !L->isLoopInvariant(eng))) cf.conflict = true;
                    cf.sets++;
                    cf.directSets.push_back(cb);
                  } else {
                    if (!cf.getFn) cf.getFn = cb->getCalledFunction();
                    else if (cf.getFn != cb->getCalledFunction() || cf.slotArg != slotOrOff) {
                      cf.conflict = true;
                    }
                    cf.gets++;
                    cf.directGets.push_back(cb);
                  }
                }
              }
              continue;
            }
            if (auto *li = llvm::dyn_cast<llvm::LoadInst>(&inst)) {
              if (!isLocalAllocaPtr(li->getPointerOperand())) rawNonLocalMem.push_back(li);
            } else if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&inst)) {
              if (!isLocalAllocaPtr(si->getPointerOperand())) rawNonLocalMem.push_back(si);
            }
          }
          if (!loopOk) break;
        }
        if (!loopOk || cands.empty()) continue;

        // Reject candidates that may alias other same-offset helper calls or raw non-local memory.
        for (llvm::CallBase *cb : helperCalls) {
          bool isSet = false, isRef = false, isC8 = false;
          llvm::Value *eng = nullptr, *obj = nullptr, *slotOrOff = nullptr, *val = nullptr;
          int64_t byteOff = -1;
          if (!parseCompactObjCall(cb, isSet, isRef, isC8, eng, obj, slotOrOff, val, byteOff)) {
            continue;
          }
          llvm::StringRef otherCls = getTsfgRootCls(cb);
          for (CandField &cf : cands) {
            if (cf.conflict || cf.sets == 0 || cf.gets == 0) continue;
            llvm::Value *lp = nullptr, *objKey = nullptr;
            llvm::Type *lt = nullptr;
            const llvm::Value *sb = nullptr;
            int64_t so = -1;
            bool ki = false;
            bool sameBase = false;
            if (resolveInvSlotKey(obj, L, loopBBs, lp, objKey, ki, lt, sb, so)) {
              if (cf.loadPtr && lp) {
                if (sb == cf.slotBase && so == cf.slotOff) {
                  sameBase = true;
                }
              } else if (!cf.loadPtr && !lp && objKey == cf.baseKey) {
                sameBase = true;
              }
            }
            if (sameBase && byteOff == cf.byteOff) continue;
            if (byteOff == cf.byteOff) {
              if (!cf.rootCls.empty() && !otherCls.empty() && otherCls != cf.rootCls) continue;
              cf.conflict = true;
            }
          }
        }
        auto isOffsetZeroBase = [&](const llvm::Value *p) -> bool {
          const llvm::Value *cur = p->stripPointerCasts();
          if (auto *itp = llvm::dyn_cast<llvm::IntToPtrInst>(cur)) {
            cur = itp->getOperand(0);
          }
          if (llvm::isa<llvm::Argument>(cur)) return true;
          if (auto *cb = llvm::dyn_cast<llvm::CallBase>(cur)) {
            llvm::Function *cf = cb->getCalledFunction();
            if (!cf) return false;
            llvm::StringRef nm = cf->getName();
            return nm.starts_with("__tsfg_rt_obj_get_ref_") ||
                   nm == "tsfg_rt_obj_get_ref" ||
                   nm.starts_with("__tsfg_rt_alloc_");
          }
          if (auto *li = llvm::dyn_cast<llvm::LoadInst>(cur)) {
            if (isLocalAllocaPtr(li->getPointerOperand())) return true;
            const llvm::Value *lb = nullptr;
            int64_t lo = 0;
            if (!f.arg_empty() && getConstByteOff(li->getPointerOperand(), DL, lb, lo) &&
                lb->stripPointerCasts() == f.getArg(0)) {
              return true;
            }
          }
          return false;
        };
        for (llvm::Instruction *mi : rawNonLocalMem) {
          llvm::Value *ptr = llvm::isa<llvm::LoadInst>(mi)
                                 ? llvm::cast<llvm::LoadInst>(mi)->getPointerOperand()
                                 : llvm::cast<llvm::StoreInst>(mi)->getPointerOperand();
          llvm::StringRef rawCls = getTsfgRootCls(mi);
          const llvm::Value *rawBase = nullptr;
          int64_t rawOff = 0;
          const bool hasConstOff = getConstByteOff(ptr, DL, rawBase, rawOff);
          llvm::Type *memTy = llvm::isa<llvm::LoadInst>(mi)
                                  ? mi->getType()
                                  : llvm::cast<llvm::StoreInst>(mi)->getValueOperand()->getType();
          int64_t memBytes = DL.getTypeStoreSize(memTy).getFixedValue();
          for (CandField &cf : cands) {
            if (cf.conflict) continue;
            if (!cf.rootCls.empty() && !rawCls.empty() && rawCls != cf.rootCls) continue;
            if (hasConstOff) {
              // Constant-offset accesses on the same or untagged objects are safe
              // only if based on a genuine offset-0 pointer and byte ranges do not overlap.
              if (!isOffsetZeroBase(rawBase) ||
                  (rawOff < cf.byteOff + 8 && cf.byteOff < rawOff + memBytes)) {
                cf.conflict = true;
              }
            } else {
              // Allow non-negative indexed accesses whose base offset is strictly past
              // `cf.byteOff` (e.g. `taskTable[i]` at `+48 + 8*i` or `Packet.data[i]` at `+32 + 8*i`).
              bool provenPast = false;
              const llvm::Value *curPtr = ptr;
              int64_t accumConst = 0;
              bool allNonNeg = true;
              for (int step = 0; step < 4; ++step) {
                auto *gep = llvm::dyn_cast<llvm::GEPOperator>(curPtr);
                if (!gep || gep->getNumIndices() != 1) break;
                llvm::Value *idx = gep->getOperand(1);
                if (auto *ci = llvm::dyn_cast<llvm::ConstantInt>(idx)) {
                  int64_t scale = DL.getTypeAllocSize(gep->getSourceElementType()).getFixedValue();
                  accumConst += ci->getSExtValue() * scale;
                  curPtr = gep->getPointerOperand();
                  continue;
                }
                if (gep->getSourceElementType()->isIntegerTy(8) && gep->isInBounds()) {
                  if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(idx);
                      bo && bo->getOpcode() == llvm::Instruction::Shl &&
                      bo->hasNoUnsignedWrap() && bo->hasNoSignedWrap()) {
                    if (auto *kci = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
                        kci && !kci->isZero()) {
                      curPtr = gep->getPointerOperand();
                      continue;
                    }
                  }
                  if (auto *ze = llvm::dyn_cast<llvm::ZExtInst>(idx);
                      ze && ze->getSrcTy()->getIntegerBitWidth() <= 32u) {
                    curPtr = gep->getPointerOperand();
                    continue;
                  }
                }
                allNonNeg = false;
                break;
              }
              if (allNonNeg && accumConst >= cf.byteOff + 8 && isOffsetZeroBase(curPtr)) {
                provenPast = true;
              }
              if (!provenPast) cf.conflict = true;
            }
          }
        }

        llvm::SmallVector<CandField *, 4> active;
        for (CandField &cf : cands) {
          if (cf.conflict || cf.sets == 0 || cf.gets == 0) continue;
          if (!cf.setFn || !cf.getFn) continue;
          active.push_back(&cf);
        }
        if (active.empty()) continue;

        // Collect unique (insidePred -> exitBB) edges before mutating blocks inside `L`.
        llvm::SmallVector<std::pair<llvm::BasicBlock *, llvm::BasicBlock *>, 16> exitEdges;
        llvm::SmallPtrSet<llvm::BasicBlock *, 16> seenExits;
        for (llvm::BasicBlock *exBB : exitBBs) {
          if (!seenExits.insert(exBB).second) continue;
          llvm::SmallPtrSet<llvm::BasicBlock *, 8> seenPreds;
          for (llvm::BasicBlock *pred : llvm::predecessors(exBB)) {
            if (loopBBs.count(pred) && seenPreds.insert(pred).second) {
              exitEdges.push_back({pred, exBB});
            }
          }
        }
        if (exitEdges.empty()) continue;

        // Split exit edges before mutating `L` so every exit edge gets a flush block.
        llvm::SmallVector<llvm::BasicBlock *, 16> edgeBBs;
        bool allEdgesSplit = true;
        for (auto [pred, exBB] : exitEdges) {
          llvm::BasicBlock *edgeBB = llvm::SplitEdge(pred, exBB);
          if (!edgeBB) {
            allEdgesSplit = false;
            break;
          }
          edgeBBs.push_back(edgeBB);
        }
        if (!allEdgesSplit) continue;

        llvm::IRBuilder<> entryB(&*f.getEntryBlock().getFirstInsertionPt());
        llvm::IRBuilder<> phB(PH->getTerminator());
        llvm::SmallVector<llvm::AllocaInst *, 4> slots;
        for (CandField *cf : active) {
          if (cf->loadPtr && cf->slotBase) {
            llvm::Value *gepPtr = phB.CreateConstGEP1_64(
                llvm::Type::getInt8Ty(llvmMod.getContext()),
                const_cast<llvm::Value *>(cf->slotBase), cf->slotOff, "tsfg.lf.slot");
            llvm::Value *lv = phB.CreateLoad(cf->loadTy, gepPtr, "tsfg.lf.ld");
            cf->base = cf->keyIsInt ? phB.CreateIntToPtr(lv, ptrTy, "tsfg.lf.base") : lv;
          } else if (cf->keyIsInt) {
            cf->base = phB.CreateIntToPtr(cf->baseKey, ptrTy, "tsfg.lf.base");
          } else {
            cf->base = cf->baseKey;
          }
          llvm::Type *valTy = cf->isRef ? static_cast<llvm::Type *>(ptrTy) : static_cast<llvm::Type *>(i64Ty);
          auto *slot = entryB.CreateAlloca(valTy, nullptr, "tsfg.lfield");
          slots.push_back(slot);
          llvm::Value *initVal = phB.CreateCall(cf->getFn, {cf->base, cf->slotArg});
          phB.CreateStore(initVal, slot);
        }

        for (llvm::BasicBlock *edgeBB : edgeBBs) {
          llvm::Instruction *insertPt = edgeBB->getTerminator();
          for (size_t ci = 0; ci < active.size(); ++ci) {
            CandField *cf = active[ci];
            llvm::Type *valTy = cf->isRef ? static_cast<llvm::Type *>(ptrTy) : static_cast<llvm::Type *>(i64Ty);
            // Skip exit flush when `cf->base == null` so 0-write null-receiver exits
            // never invoke `__tsfg_rt_obj_set_*` and trigger `TRAP_INVALID_HANDLE`.
            llvm::IRBuilder<> db(insertPt);
            llvm::Value *isNonNull = db.CreateICmpNE(cf->base, nullPtr, "tsfg.lf.nonnull");
            llvm::Instruction *thenTerm = llvm::SplitBlockAndInsertIfThen(
                isNonNull, insertPt, /*Unreachable=*/false);
            llvm::IRBuilder<> fb(thenTerm);
            llvm::Value *curVal = fb.CreateLoad(valTy, slots[ci]);
            if (cf->isRef) {
              fb.CreateCall(cf->setFn, {cf->eng, cf->base, cf->eSlotArg, cf->slotArg, curVal});
            } else {
              fb.CreateCall(cf->setFn, {cf->base, cf->slotArg, curVal});
            }
          }
        }

        for (size_t ci = 0; ci < active.size(); ++ci) {
          CandField *cf = active[ci];
          llvm::AllocaInst *slot = slots[ci];
          llvm::Type *valTy = cf->isRef ? static_cast<llvm::Type *>(ptrTy) : static_cast<llvm::Type *>(i64Ty);
          for (llvm::CallBase *cb : cf->directGets) {
            llvm::IRBuilder<> b(cb);
            cb->replaceAllUsesWith(b.CreateLoad(valTy, slot));
            cb->eraseFromParent();
          }
          for (llvm::CallBase *cb : cf->directSets) {
            llvm::Value *newVal = cf->isRef ? cb->getArgOperand(4) : cb->getArgOperand(2);
            llvm::IRBuilder<> b(cb);
            llvm::Value *isNonNull = b.CreateICmpNE(cf->base, nullPtr);
            llvm::Value *curVal = b.CreateLoad(valTy, slot);
            llvm::Value *nextVal = b.CreateSelect(isNonNull, newVal, curVal);
            b.CreateStore(nextVal, slot);
            cb->eraseFromParent();
          }
          // If the loop header exits immediately whenever a `PHINode` initialized from
          // `get_ref(cf->base, ...)` is null (e.g. `while (cur !== null)` after
          // `cur = this.taskList`), then `cf->base != null` holds across the loop body.
          // Emit `llvm.assume(cf->base != null)` so `directSets` and post-inline `get_ref`
          // checks drop redundant `testq %base, %base` guards.
          auto matchesCfBase = [&](llvm::Value *o) -> bool {
            llvm::Value *cur = o;
            for (int depth = 0; depth < 4 && cur; ++depth) {
              cur = cur->stripPointerCasts();
              while (llvm::isa<llvm::IntToPtrInst>(cur) || llvm::isa<llvm::PtrToIntInst>(cur)) {
                cur = llvm::cast<llvm::CastInst>(cur)->getOperand(0)->stripPointerCasts();
              }
              if (cur == cf->base || cur == cf->baseKey) return true;
              auto *li = llvm::dyn_cast<llvm::LoadInst>(cur);
              if (!li || !isLocalAllocaPtr(li->getPointerOperand())) return false;
              const llvm::Value *sb = nullptr;
              int64_t so = 0;
              if (!getConstByteOff(li->getPointerOperand(), DL, sb, so)) return false;
              if (cf->loadPtr && sb == cf->slotBase && so == cf->slotOff) {
                // Verify zero intervening memory-writing calls or overlapping stores between
                // `li` and `PH->getTerminator()` (where `cf->base` is loaded).
                int64_t ldSz = static_cast<int64_t>(DL.getTypeStoreSize(li->getType()));
                llvm::BasicBlock *fwdBB = li->getParent();
                llvm::Instruction *fwdStart = li->getNextNode();
                bool reachedPH = false;
                for (int fwdHop = 0; fwdHop < 4 && fwdBB; ++fwdHop) {
                  for (auto fit = fwdStart ? fwdStart->getIterator() : fwdBB->begin();
                       fit != fwdBB->end(); ++fit) {
                    if (auto *ci = llvm::dyn_cast<llvm::CallBase>(&*fit);
                        ci && !ci->doesNotAccessMemory() && !ci->onlyReadsMemory()) {
                      return false;
                    }
                    if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&*fit)) {
                      const llvm::Value *ssb = nullptr;
                      int64_t sso = 0;
                      if (!getConstByteOff(si->getPointerOperand(), DL, ssb, sso)) {
                        if (isLocalAllocaPtr(si->getPointerOperand())) return false;
                        continue;
                      }
                      int64_t stSz = static_cast<int64_t>(DL.getTypeStoreSize(si->getValueOperand()->getType()));
                      if (ssb == cf->slotBase && sso < cf->slotOff + ldSz && cf->slotOff < sso + stSz) {
                        return false;
                      }
                    }
                  }
                  if (fwdBB == PH) {
                    reachedPH = true;
                    break;
                  }
                  llvm::BasicBlock *nextBB = fwdBB->getSingleSuccessor();
                  if (!nextBB || nextBB->getSinglePredecessor() != fwdBB) return false;
                  fwdBB = nextBB;
                  fwdStart = nullptr;
                }
                return reachedPH;
              }
              auto *ai = llvm::dyn_cast<llvm::AllocaInst>(sb);
              if (!ai) return false;
              // Look backward in `li`'s block (then single predecessors up to 3 hops) for a store.
              llvm::Value *found = nullptr;
              llvm::BasicBlock *curBB = li->getParent();
              llvm::Instruction *startBefore = li;
              for (int hop = 0; hop < 4 && curBB && !found; ++hop) {
                auto it = startBefore ? startBefore->getIterator() : curBB->end();
                while (it != curBB->begin()) {
                  --it;
                  if (auto *ci = llvm::dyn_cast<llvm::CallBase>(&*it);
                      ci && !ci->doesNotAccessMemory() && !ci->onlyReadsMemory()) {
                    return false;
                  }
                  if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&*it)) {
                    const llvm::Value *ssb = nullptr;
                    int64_t sso = 0;
                    if (!getConstByteOff(si->getPointerOperand(), DL, ssb, sso)) {
                      if (isLocalAllocaPtr(si->getPointerOperand())) return false;
                      continue;
                    }
                    if (ssb == ai && sso == so) {
                      found = si->getValueOperand();
                      break;
                    }
                  }
                }
                if (!found) {
                  curBB = curBB->getSinglePredecessor();
                  startBefore = nullptr;
                }
              }
              cur = found;
            }
            return false;
          };
          auto isNullWhenBaseNull = [&](llvm::Value *v) -> bool {
            llvm::Value *cur = v->stripPointerCasts();
            while (llvm::isa<llvm::IntToPtrInst>(cur) || llvm::isa<llvm::PtrToIntInst>(cur)) {
              cur = llvm::cast<llvm::CastInst>(cur)->getOperand(0)->stripPointerCasts();
            }
            if (auto *cb = llvm::dyn_cast<llvm::CallBase>(cur)) {
              bool isSet = false, isRef = false, isC8 = false;
              llvm::Value *e = nullptr, *o = nullptr, *s = nullptr, *val = nullptr;
              int64_t bo = -1;
              if (parseCompactObjCall(cb, isSet, isRef, isC8, e, o, s, val, bo) && !isSet && isRef) {
                return matchesCfBase(o);
              }
            }
            if (auto *sel = llvm::dyn_cast<llvm::SelectInst>(cur)) {
              if (auto *ic = llvm::dyn_cast<llvm::ICmpInst>(sel->getCondition())) {
                if (matchesCfBase(ic->getOperand(0))) {
                  if (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ &&
                      llvm::isa<llvm::ConstantPointerNull>(ic->getOperand(1)) &&
                      llvm::isa<llvm::ConstantPointerNull>(sel->getTrueValue())) {
                    return true;
                  }
                  if (ic->getPredicate() == llvm::ICmpInst::ICMP_NE &&
                      llvm::isa<llvm::ConstantPointerNull>(ic->getOperand(1)) &&
                      llvm::isa<llvm::ConstantPointerNull>(sel->getFalseValue())) {
                    return true;
                  }
                }
              }
            }
            return false;
          };
          if (ci == 0) {
            llvm::DominatorTree nnDT(f);
            llvm::SmallVector<llvm::BasicBlock *, 8> latches;
            L->getLoopLatches(latches);
            llvm::BasicBlock *hdr = L->getHeader();
            llvm::BasicBlock *nonNullBody = nullptr;
            for (llvm::PHINode &pn : hdr->phis()) {
              if (!pn.getType()->isPointerTy() && !pn.getType()->isIntegerTy(64)) continue;
              if (!isNullWhenBaseNull(pn.getIncomingValueForBlock(PH))) continue;
              for (llvm::BasicBlock *chkBB : L->blocks()) {
                if (latches.empty()) break;
                bool domAllLatches = true;
                for (llvm::BasicBlock *lat : latches) {
                  if (!nnDT.dominates(chkBB, lat)) { domAllLatches = false; break; }
                }
                if (!domAllLatches) continue;
                auto *cbr = llvm::dyn_cast<llvm::BranchInst>(chkBB->getTerminator());
                if (!cbr || !cbr->isConditional()) continue;
                auto *ic = llvm::dyn_cast<llvm::ICmpInst>(cbr->getCondition());
                if (!ic) continue;
                llvm::Value *lhs = ic->getOperand(0)->stripPointerCasts();
                while (llvm::isa<llvm::IntToPtrInst>(lhs) || llvm::isa<llvm::PtrToIntInst>(lhs)) {
                  lhs = llvm::cast<llvm::CastInst>(lhs)->getOperand(0)->stripPointerCasts();
                }
                if (lhs != &pn) continue;
                bool rhsZero = llvm::isa<llvm::ConstantPointerNull>(ic->getOperand(1)) ||
                               (llvm::isa<llvm::ConstantInt>(ic->getOperand(1)) &&
                                llvm::cast<llvm::ConstantInt>(ic->getOperand(1))->isZero());
                if (!rhsZero) continue;
                llvm::BasicBlock *nullSucc = nullptr, *nnSucc = nullptr;
                if (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ) {
                  nullSucc = cbr->getSuccessor(0);
                  nnSucc = cbr->getSuccessor(1);
                } else if (ic->getPredicate() == llvm::ICmpInst::ICMP_NE) {
                  nnSucc = cbr->getSuccessor(0);
                  nullSucc = cbr->getSuccessor(1);
                } else {
                  continue;
                }
                if (!loopBBs.count(nullSucc) && loopBBs.count(nnSucc) &&
                    nnSucc->getSinglePredecessor() == chkBB) {
                  nonNullBody = nnSucc;
                  break;
                }
              }
              if (nonNullBody) break;
            }
            if (nonNullBody) {
              llvm::IRBuilder<> ab(&*nonNullBody->getFirstInsertionPt());
              ab.CreateAssumption(ab.CreateICmpNE(cf->base, nullPtr));
            }
          }
        }

        fnChanged = true;
        break; // Re-run cleanly per function if another outer loop exists.
      }
      }
      if (fnChanged) {
        clearFastMathFlagsInFn(f);
        fam.invalidate(f, llvm::PreservedAnalyses::none());
        preInlineFpm.run(f, fam);
        clearFastMathFlagsInFn(f);
      }
    }

    // Clone allocation-free outer loops containing multiple constant-cost `tsfg_rt_fuel_step`
    // calls (e.g. `awfy-richards` `fn_27`: 44 `cost=1` sites across 7 tiny subloops) into a
    // `rem`-budgeted fast loop with zero `tsfg_rt_fuel_step` calls anywhere inside the loop.
    // Unlocks automatic LLVM hoisting of `eng->major_marking_active` (`0x48(%rdi)`), CSE of
    // state-bit loads across fuel sites, and removal of all acyclic fuel branches while keeping
    // exact `fuel_consumed`, `TRAP_FUEL`, and `record_aot_frame` via `bailBB` -> `L_slow` and
    // `trapExit` blocks.
    if (allowFastFuelIntrinsics) {
      llvm::PointerType *pTy = llvm::PointerType::getUnqual(llvmMod.getContext());
      llvm::IntegerType *i32Ty = llvm::Type::getInt32Ty(llvmMod.getContext());
      llvm::IntegerType *i64TyF = llvm::Type::getInt64Ty(llvmMod.getContext());
      llvm::Type *voidTy = llvm::Type::getVoidTy(llvmMod.getContext());
      auto fuelBeginFn = llvmMod.getOrInsertFunction(
          "__tsfg_rt_fuel_loop_begin", llvm::FunctionType::get(i64TyF, {pTy}, false));
      auto fuelCommitFn = llvmMod.getOrInsertFunction(
          "__tsfg_rt_fuel_loop_commit", llvm::FunctionType::get(voidTy, {pTy, i64TyF, i64TyF}, false));
      if (auto *fDecl = llvm::dyn_cast<llvm::Function>(fuelBeginFn.getCallee())) {
        fDecl->addFnAttr("tsfg-no-gc");
      }
      if (auto *fDecl = llvm::dyn_cast<llvm::Function>(fuelCommitFn.getCallee())) {
        fDecl->addFnAttr("tsfg-no-gc");
      }
      auto fuelStepFn = llvmMod.getOrInsertFunction(
          "tsfg_rt_fuel_step", llvm::FunctionType::get(i32Ty, {pTy, i32Ty}, false));
      auto getTrapFn = llvmMod.getOrInsertFunction(
          "tsfg_rt_get_trap", llvm::FunctionType::get(i32Ty, {pTy}, false));

      for (auto &f : llvmMod) {
        if (f.isDeclaration() || f.empty() || f.arg_size() < 1 ||
            !f.getArg(0)->getType()->isPointerTy() ||
            f.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
          continue;
        }
        auto &LI = fam.getResult<llvm::LoopAnalysis>(f);
        if (LI.empty()) continue;
        auto &DT = fam.getResult<llvm::DominatorTreeAnalysis>(f);
        llvm::Loop *targetL = nullptr;
        llvm::SmallVector<llvm::CallBase *, 48> fuelCalls;
        uint64_t totalCost = 0;
        for (llvm::Loop *L : LI) {
          if (L->getNumBlocks() > 350 || !L->getLoopPreheader()) continue;
          llvm::SmallVector<llvm::BasicBlock *, 16> exBBs;
          L->getExitBlocks(exBBs);
          if (exBBs.empty() || exBBs.size() > 16) continue;
          bool ok = true;
          for (llvm::BasicBlock *ex : exBBs) {
            if (ex->isEHPad()) { ok = false; break; }
          }
          if (!ok) continue;
          // Require all nested loops to be simple inner loops (depth 2).
          for (llvm::Loop *sl : L->getSubLoops()) {
            if (!sl->getSubLoops().empty()) { ok = false; break; }
          }
          if (!ok) continue;
          llvm::SmallVector<llvm::CallBase *, 48> fc;
          llvm::SmallVector<llvm::CallBase *, 8> setTrapCalls;
          uint64_t sumC = 0;
          for (llvm::BasicBlock *bb : L->blocks()) {
            llvm::Instruction *term = bb->getTerminator();
            if (llvm::isa<llvm::ReturnInst>(term) || llvm::isa<llvm::ResumeInst>(term) ||
                llvm::isa<llvm::UnreachableInst>(term) || llvm::isa<llvm::InvokeInst>(term) ||
                llvm::isa<llvm::IndirectBrInst>(term)) {
              ok = false;
              break;
            }
            for (llvm::Instruction &ins : *bb) {
              if (ins.isAtomic() || ins.isVolatile()) { ok = false; break; }
              if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&ins)) {
                if (cb->isInlineAsm() || !isSafeLoopHelper(cb)) { ok = false; break; }
                if (cb->getCalledFunction() &&
                    cb->getCalledFunction()->getName() == "tsfg_rt_clear_trap") {
                  ok = false;
                  break;
                }
                if (cb->getCalledFunction() &&
                    cb->getCalledFunction()->getName() == "tsfg_rt_set_trap") {
                  setTrapCalls.push_back(cb);
                  continue;
                }
                if (cb->getCalledFunction() &&
                    cb->getCalledFunction()->getName() == "tsfg_rt_fuel_step") {
                  if (cb->arg_size() != 2 || cb->getArgOperand(0) != f.getArg(0)) {
                    ok = false;
                    break;
                  }
                  auto *ci = llvm::dyn_cast<llvm::ConstantInt>(cb->getArgOperand(1));
                  if (!ci || ci->getZExtValue() == 0 || ci->getZExtValue() > 16) {
                    ok = false;
                    break;
                  }
                  // Require fuel result to feed a single `icmp eq/ne 0` + `CondBr`.
                  if (!cb->hasOneUse()) { ok = false; break; }
                  auto *ic = llvm::dyn_cast<llvm::ICmpInst>(*cb->user_begin());
                  if (!ic || !ic->hasOneUse() ||
                      (ic->getPredicate() != llvm::ICmpInst::ICMP_EQ &&
                       ic->getPredicate() != llvm::ICmpInst::ICMP_NE)) {
                    ok = false;
                    break;
                  }
                  auto *rhs = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
                  if (!rhs || !rhs->isZero()) { ok = false; break; }
                  auto *cbr = llvm::dyn_cast<llvm::BranchInst>(*ic->user_begin());
                  if (!cbr || !cbr->isConditional() || cbr->getCondition() != ic) {
                    ok = false;
                    break;
                  }
                  if (cb->getNextNode() != ic || ic->getNextNode() != cbr ||
                      cbr->getSuccessor(0) == cbr->getSuccessor(1)) {
                    ok = false;
                    break;
                  }
                  sumC += ci->getZExtValue();
                  fc.push_back(cb);
                }
              }
            }
            if (!ok) break;
          }
          if (!ok || fc.size() < 4 || sumC > 64) continue;
          llvm::formLCSSARecursively(*L, DT, &LI, nullptr);
          exBBs.clear();
          L->getExitBlocks(exBBs);
          // Reject if any value defined in `L` is used outside `L` (other than LCSSA PHIs in exitBBs).
          llvm::SmallPtrSet<const llvm::BasicBlock *, 32> lSet;
          for (llvm::BasicBlock *bb : L->blocks()) lSet.insert(bb);
          // Verify no `tsfg_rt_set_trap` in `L` can reach `hdrSlow` or any `tsfg_rt_fuel_step` in `L`.
          // Since `L` has no `tsfg_rt_clear_trap`, after `tsfg_rt_set_trap(eng, nonZero)` runs,
          // `tsfg_rt_get_trap(eng) != 0` holds along the entire trap path, so any `get_trap` /
          // `or(get_trap, ...)` == 0 guard takes only its non-zero (trap) successor.
          if (!setTrapCalls.empty()) {
            llvm::SmallPtrSet<const llvm::BasicBlock *, 32> fuelBBs;
            for (llvm::CallBase *fcb : fc) fuelBBs.insert(fcb->getParent());
            auto isAlwaysNonZeroTrap = [&](llvm::Value *v, llvm::Value *engVal) -> bool {
              llvm::SmallVector<llvm::Value *, 8> stack{v};
              llvm::SmallPtrSet<llvm::Value *, 8> seen;
              while (!stack.empty()) {
                llvm::Value *cur = stack.pop_back_val();
                if (!seen.insert(cur).second) continue;
                if (auto *cb = llvm::dyn_cast<llvm::CallBase>(cur);
                    cb && cb->getCalledFunction() &&
                    cb->getCalledFunction()->getName() == "tsfg_rt_get_trap" &&
                    cb->arg_size() == 1 && cb->getArgOperand(0) == engVal) {
                  return true;
                }
                if (auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(cur);
                    bo && bo->getOpcode() == llvm::Instruction::Or) {
                  stack.push_back(bo->getOperand(0));
                  stack.push_back(bo->getOperand(1));
                }
              }
              return false;
            };
            auto trapOnlySucc = [&](llvm::BasicBlock *bb, llvm::Value *engVal) -> llvm::BasicBlock * {
              auto *cbr = llvm::dyn_cast<llvm::BranchInst>(bb->getTerminator());
              if (!cbr || !cbr->isConditional()) return nullptr;
              auto *ic = llvm::dyn_cast<llvm::ICmpInst>(cbr->getCondition());
              if (!ic || (ic->getPredicate() != llvm::ICmpInst::ICMP_EQ &&
                          ic->getPredicate() != llvm::ICmpInst::ICMP_NE)) {
                return nullptr;
              }
              auto *lhsC = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(0));
              auto *rhsC = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
              llvm::Value *v = nullptr;
              if (rhsC && rhsC->isZero()) v = ic->getOperand(0);
              else if (lhsC && lhsC->isZero()) v = ic->getOperand(1);
              else return nullptr;
              if (!isAlwaysNonZeroTrap(v, engVal)) return nullptr;
              return (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ)
                  ? cbr->getSuccessor(1)
                  : cbr->getSuccessor(0);
            };
            llvm::BasicBlock *hdr = L->getHeader();
            for (llvm::CallBase *stCb : setTrapCalls) {
              for (llvm::Instruction *ni = stCb->getNextNode(); ni; ni = ni->getNextNode()) {
                if (auto *ncb = llvm::dyn_cast<llvm::CallBase>(ni);
                    ncb && ncb->getCalledFunction() &&
                    ncb->getCalledFunction()->getName() == "tsfg_rt_fuel_step") {
                  ok = false;
                  break;
                }
              }
              if (!ok) break;
              llvm::Value *stEng = nullptr;
              if (stCb->arg_size() == 2 && stCb->getArgOperand(0) == f.getArg(0)) {
                if (auto *codeC = llvm::dyn_cast<llvm::ConstantInt>(stCb->getArgOperand(1));
                    codeC && !codeC->isZero()) {
                  stEng = f.getArg(0);
                }
              }
              llvm::SmallPtrSet<const llvm::BasicBlock *, 32> visited;
              llvm::SmallVector<llvm::BasicBlock *, 16> wl;
              auto pushSuccs = [&](llvm::BasicBlock *bb, bool afterSetTrap) {
                if (afterSetTrap && stEng) {
                  if (llvm::BasicBlock *only = trapOnlySucc(bb, stEng)) {
                    if (lSet.count(only) && visited.insert(only).second) wl.push_back(only);
                    return;
                  }
                }
                for (llvm::BasicBlock *succ : llvm::successors(bb)) {
                  if (lSet.count(succ) && visited.insert(succ).second) wl.push_back(succ);
                }
              };
              pushSuccs(stCb->getParent(), false);
              while (!wl.empty() && ok) {
                llvm::BasicBlock *cur = wl.pop_back_val();
                if (cur == hdr || fuelBBs.count(cur)) {
                  ok = false;
                  break;
                }
                pushSuccs(cur, true);
              }
              if (!ok) break;
            }
            if (!ok) continue;
          }
          llvm::SmallPtrSet<const llvm::BasicBlock *, 16> exSet;
          for (llvm::BasicBlock *ex : exBBs) exSet.insert(ex);
          for (llvm::BasicBlock *bb : L->blocks()) {
            for (llvm::Instruction &ins : *bb) {
              for (llvm::User *u : ins.users()) {
                auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
                if (!ui || lSet.count(ui->getParent())) continue;
                if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ui);
                    pn && exSet.count(pn->getParent())) {
                  continue;
                }
                ok = false;
                break;
              }
              if (!ok) break;
            }
            if (!ok) break;
          }
          if (!ok) continue;
          targetL = L;
          fuelCalls = std::move(fc);
          totalCost = sumC;
          break;
        }
        if (!targetL) continue;

        llvm::BasicBlock *PH = targetL->getLoopPreheader();
        llvm::BasicBlock *hdrSlow = targetL->getHeader();
        llvm::SmallPtrSet<const llvm::BasicBlock *, 32> lSet;
        for (llvm::BasicBlock *bb : targetL->blocks()) lSet.insert(bb);
        llvm::SmallVector<llvm::BasicBlock *, 16> exBBs;
        targetL->getExitBlocks(exBBs);
        llvm::SmallPtrSet<const llvm::BasicBlock *, 16> exSet;
        for (llvm::BasicBlock *ex : exBBs) exSet.insert(ex);

        // Compute `afterSub` blocks: inside any subloop or reachable from a subloop within `targetL`
        // without passing back through `hdrSlow`.
        llvm::SmallPtrSet<const llvm::BasicBlock *, 32> afterSub;
        llvm::SmallVector<llvm::BasicBlock *, 16> swl;
        for (llvm::Loop *sl : targetL->getSubLoops()) {
          for (llvm::BasicBlock *sbb : sl->blocks()) {
            if (afterSub.insert(sbb).second) swl.push_back(sbb);
          }
        }
        while (!swl.empty()) {
          llvm::BasicBlock *cur = swl.pop_back_val();
          for (llvm::BasicBlock *succ : llvm::successors(cur)) {
            if (succ != hdrSlow && lSet.count(succ) && afterSub.insert(succ).second) {
              swl.push_back(succ);
            }
          }
        }
        // Prove `L \ (afterSub U {hdrSlow})` is acyclic so every `!afterSub` `tsfg_rt_fuel_step`
        // executes at most once per outer iteration (`rem >= totalCost >= sum(!afterSub costs)`).
        {
          llvm::DenseMap<llvm::BasicBlock *, uint8_t> color;
          llvm::SmallVector<std::pair<llvm::BasicBlock *, unsigned>, 32> dfs;
          bool hasCycle = false;
          color[hdrSlow] = 1;
          dfs.push_back({hdrSlow, 0});
          while (!dfs.empty() && !hasCycle) {
            auto &[u, idx] = dfs.back();
            llvm::Instruction *ut = u->getTerminator();
            if (idx >= ut->getNumSuccessors()) {
              color[u] = 2;
              dfs.pop_back();
              continue;
            }
            llvm::BasicBlock *v = ut->getSuccessor(idx++);
            if (v == hdrSlow || !lSet.count(v) || afterSub.count(v)) continue;
            uint8_t c = color.lookup(v);
            if (c == 1) {
              hasCycle = true;
              break;
            }
            if (c == 0) {
              color[v] = 1;
              dfs.push_back({v, 0});
            }
          }
          if (hasCycle) continue;
        }
        // Reject exit edges where `origBB` has conflicting PHI values for the same exit block.
        {
          bool phiBad = false;
          for (llvm::BasicBlock *ob : targetL->blocks()) {
            llvm::Instruction *term = ob->getTerminator();
            llvm::SmallPtrSet<llvm::BasicBlock *, 8> seenEx;
            for (unsigned si = 0; si < term->getNumSuccessors(); ++si) {
              llvm::BasicBlock *succ = term->getSuccessor(si);
              if (!exSet.count(succ) || !seenEx.insert(succ).second) continue;
              for (llvm::PHINode &epn : succ->phis()) {
                llvm::Value *firstV = nullptr;
                for (unsigned k = 0; k < epn.getNumIncomingValues(); ++k) {
                  if (epn.getIncomingBlock(k) != ob) continue;
                  if (!firstV) firstV = epn.getIncomingValue(k);
                  else if (epn.getIncomingValue(k) != firstV) { phiBad = true; break; }
                }
                if (phiBad) break;
              }
              if (phiBad) break;
            }
            if (phiBad) break;
          }
          if (phiBad) continue;
        }
        // Split `PH` so `phChk` checks `eng != null && get_trap(eng) == 0 && rem >= totalCost`.
        llvm::BasicBlock *phFast = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.ph.fast", &f, hdrSlow);
        llvm::BasicBlock *phSlow = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.ph.slow", &f, hdrSlow);
        llvm::BasicBlock *bailBB = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.bail", &f, hdrSlow);
        llvm::BasicBlock *hdrFastChk = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.hdr.chk", &f, phFast);

        // Update `hdrSlow` PHI incoming block `PH -> phSlow` before cloning.
        for (llvm::PHINode &pn : hdrSlow->phis()) {
          for (unsigned k = 0; k < pn.getNumIncomingValues(); ++k) {
            if (pn.getIncomingBlock(k) == PH) pn.setIncomingBlock(k, phSlow);
          }
        }

        // Clone all blocks of `targetL` into `f`.
        llvm::ValueToValueMapTy VMap;
        llvm::SmallVector<llvm::BasicBlock *, 64> clonedBBs;
        llvm::DenseMap<llvm::BasicBlock *, llvm::BasicBlock *> cloneToOrig;
        clonedBBs.reserve(targetL->getNumBlocks());
        for (llvm::BasicBlock *bb : targetL->blocks()) {
          llvm::BasicBlock *cb = llvm::CloneBasicBlock(bb, VMap, ".fl", &f);
          VMap[bb] = cb;
          cloneToOrig[cb] = bb;
          clonedBBs.push_back(cb);
        }
        // Remap instructions inside cloned blocks.
        for (llvm::BasicBlock *cb : clonedBBs) {
          for (llvm::Instruction &ins : *cb) {
            llvm::RemapInstruction(&ins, VMap, llvm::RF_NoModuleLevelChanges | llvm::RF_IgnoreMissingLocals);
          }
        }
        llvm::BasicBlock *hdrFast = llvm::cast<llvm::BasicBlock>(VMap[hdrSlow]);

        llvm::IRBuilder<> entryB(&*f.getEntryBlock().getFirstInsertionPt());
        llvm::AllocaInst *remSlot = entryB.CreateAlloca(i64TyF, nullptr, "fl.rem");
        llvm::AllocaInst *initSlot = entryB.CreateAlloca(i64TyF, nullptr, "fl.init");
        llvm::Value *engArg = f.getArg(0);

        // Rewire `PH` terminator -> `phBegin` / `phSlow`.
        llvm::BasicBlock *phBegin = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.ph.beg", &f, phFast);
        PH->getTerminator()->eraseFromParent();
        {
          llvm::IRBuilder<> pb(PH);
          llvm::Value *engNN = pb.CreateICmpNE(engArg, llvm::ConstantPointerNull::get(pTy));
          pb.CreateCondBr(engNN, phBegin, phSlow);
        }
        {
          llvm::IRBuilder<> bb(phBegin);
          llvm::Value *noTrap = bb.CreateICmpEQ(bb.CreateCall(getTrapFn, {engArg}), bb.getInt32(0));
          llvm::BasicBlock *phLoad = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.ph.ld", &f, phFast);
          bb.CreateCondBr(noTrap, phLoad, phSlow);
          llvm::IRBuilder<> lb(phLoad);
          llvm::Value *initRem = lb.CreateCall(fuelBeginFn, {engArg});
          lb.CreateStore(initRem, initSlot);
          lb.CreateStore(initRem, remSlot);
          lb.CreateCondBr(lb.CreateICmpUGE(initRem, lb.getInt64(totalCost)), phFast, phSlow);
        }
        llvm::IRBuilder<>(phSlow).CreateBr(hdrSlow);
        llvm::IRBuilder<>(phFast).CreateBr(hdrFast);

        // For every `hdrFast` PHI, switch its `phSlow` incoming block to `phFast` and
        // redirect its backedge incoming blocks (cloned latches) through `hdrFastChk`.
        llvm::SmallVector<llvm::BasicBlock *, 8> slowLatches;
        targetL->getLoopLatches(slowLatches);
        llvm::SmallVector<llvm::BasicBlock *, 8> fastLatches;
        for (llvm::BasicBlock *sl : slowLatches) {
          fastLatches.push_back(llvm::cast<llvm::BasicBlock>(VMap[sl]));
        }
        llvm::SmallPtrSet<llvm::BasicBlock *, 8> fastLatchSet(fastLatches.begin(), fastLatches.end());
        for (llvm::PHINode &fpn : hdrFast->phis()) {
          for (unsigned k = 0; k < fpn.getNumIncomingValues(); ++k) {
            if (fpn.getIncomingBlock(k) == phSlow) fpn.setIncomingBlock(k, phFast);
          }
        }
        // Redirect fast latch branches targeting `hdrFast` to `hdrFastChk` -> (hdrFast, bailBB).
        for (llvm::BasicBlock *fl : fastLatches) {
          llvm::Instruction *lt = fl->getTerminator();
          for (unsigned si = 0; si < lt->getNumSuccessors(); ++si) {
            if (lt->getSuccessor(si) == hdrFast) lt->setSuccessor(si, hdrFastChk);
          }
        }
        // Build `hdrFastChk` PHIs matching `hdrFast` latch inputs, then branch to `hdrFast` or `bailBB`.
        llvm::IRBuilder<> hcb(hdrFastChk);
        llvm::SmallVector<llvm::PHINode *, 8> chkPhis;
        for (llvm::PHINode &fpn : hdrFast->phis()) {
          llvm::PHINode *cpn = hcb.CreatePHI(fpn.getType(), fastLatches.size(), "fl.chk");
          for (llvm::BasicBlock *fl : fastLatches) {
            int idx = fpn.getBasicBlockIndex(fl);
            if (idx >= 0) cpn->addIncoming(fpn.getIncomingValue(idx), fl);
          }
          for (llvm::BasicBlock *fl : fastLatches) {
            int idx = fpn.getBasicBlockIndex(fl);
            if (idx >= 0) fpn.removeIncomingValue(idx, /*DeletePHIIfEmpty=*/false);
          }
          fpn.addIncoming(cpn, hdrFastChk);
          chkPhis.push_back(cpn);
        }
        llvm::Value *chkRem = hcb.CreateLoad(i64TyF, remSlot);
        hcb.CreateCondBr(hcb.CreateICmpUGE(chkRem, hcb.getInt64(totalCost)), hdrFast, bailBB);
        {
          llvm::IRBuilder<> blb(bailBB);
          llvm::Value *brVal = blb.CreateLoad(i64TyF, remSlot);
          llvm::Value *biVal = blb.CreateLoad(i64TyF, initSlot);
          blb.CreateCall(fuelCommitFn, {engArg, brVal, blb.CreateSub(biVal, brVal)});
          blb.CreateBr(hdrSlow);
          unsigned pi = 0;
          for (llvm::PHINode &spn : hdrSlow->phis()) {
            spn.addIncoming(chkPhis[pi++], bailBB);
          }
        }

        // Update exit-block LCSSA PHIs and insert `fuelCommitFn` on every `L_fast -> exBB` edge.
        llvm::SmallPtrSet<llvm::BasicBlock *, 32> clonedSet(clonedBBs.begin(), clonedBBs.end());
        for (llvm::BasicBlock *cb : clonedBBs) {
          llvm::Instruction *term = cb->getTerminator();
          llvm::SmallPtrSet<llvm::BasicBlock *, 8> handledEx;
          for (unsigned si = 0; si < term->getNumSuccessors(); ++si) {
            llvm::BasicBlock *succ = term->getSuccessor(si);
            if (!exSet.count(succ) || !handledEx.insert(succ).second) continue;
            llvm::BasicBlock *origBB = cloneToOrig.lookup(cb);
            llvm::BasicBlock *fex = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.exit", &f, succ);
            llvm::IRBuilder<> feb(fex);
            llvm::Value *er = feb.CreateLoad(i64TyF, remSlot);
            llvm::Value *ei = feb.CreateLoad(i64TyF, initSlot);
            feb.CreateCall(fuelCommitFn, {engArg, er, feb.CreateSub(ei, er)});
            feb.CreateBr(succ);
            for (unsigned sj = 0; sj < term->getNumSuccessors(); ++sj) {
              if (term->getSuccessor(sj) == succ) term->setSuccessor(sj, fex);
            }
            for (llvm::PHINode &epn : succ->phis()) {
              int oi = origBB ? epn.getBasicBlockIndex(origBB) : -1;
              if (oi < 0) continue;
              llvm::Value *ov = epn.getIncomingValue(oi);
              llvm::Value *mv = VMap.count(ov) ? llvm::cast<llvm::Value>(VMap[ov]) : ov;
              epn.addIncoming(mv, fex);
            }
          }
        }

        // Replace every `tsfg_rt_fuel_step` inside `L_fast`:
        //  - outside `afterSub`: exact `rem -= c`, fold trap branch away (zero calls, zero branches!).
        //  - inside/after `afterSub`: `if (rem < c) br fl.trap; rem -= c; br okBB;` (zero calls inside `L_fast`!).
        for (llvm::CallBase *origFC : fuelCalls) {
          llvm::BasicBlock *origBB = origFC->getParent();
          llvm::CallBase *cloneFC = llvm::cast<llvm::CallBase>(VMap[origFC]);
          llvm::BasicBlock *cloneBB = cloneFC->getParent();
          auto *ic = llvm::cast<llvm::ICmpInst>(*cloneFC->user_begin());
          auto *cbr = llvm::cast<llvm::BranchInst>(*ic->user_begin());
          uint64_t cost = llvm::cast<llvm::ConstantInt>(cloneFC->getArgOperand(1))->getZExtValue();
          bool okOnTrue = (ic->getPredicate() == llvm::ICmpInst::ICMP_EQ);
          llvm::BasicBlock *okBB = okOnTrue ? cbr->getSuccessor(0) : cbr->getSuccessor(1);
          llvm::BasicBlock *trapBB = okOnTrue ? cbr->getSuccessor(1) : cbr->getSuccessor(0);
          llvm::IRBuilder<> rb(cloneFC);
          llvm::Value *curR = rb.CreateLoad(i64TyF, remSlot);
          if (!afterSub.count(origBB)) {
            rb.CreateStore(rb.CreateSub(curR, rb.getInt64(cost)), remSlot);
            rb.CreateBr(okBB);
            trapBB->removePredecessor(cloneBB);
          } else {
            // Trap path stays inside `L_fast`'s cloned `trapBB` (preserves `L_slow` dominance),
            // commits `rem` once, calls `tsfg_rt_fuel_step(eng, cost)` to set `TRAP_FUEL` and zero
            // `eng.aot.fuel`, then zeroes both `remSlot` and `initSlot` so any subsequent `fl.exit`
            // commit writes `(0, 0)` and preserves `eng.aot.fuel == 0`.
            llvm::BasicBlock *flTrap = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.trap", &f, trapBB);
            llvm::IRBuilder<> tb(flTrap);
            llvm::Value *ti = tb.CreateLoad(i64TyF, initSlot);
            tb.CreateCall(fuelCommitFn, {engArg, curR, tb.CreateSub(ti, curR)});
            tb.CreateCall(fuelStepFn, {engArg, tb.getInt32(static_cast<uint32_t>(cost))});
            tb.CreateStore(tb.getInt64(0), remSlot);
            tb.CreateStore(tb.getInt64(0), initSlot);
            tb.CreateBr(trapBB);
            for (llvm::PHINode &tpn : trapBB->phis()) {
              tpn.replaceIncomingBlockWith(cloneBB, flTrap);
            }
            llvm::BasicBlock *subOk = llvm::BasicBlock::Create(llvmMod.getContext(), "fl.sub.ok", &f, trapBB);
            rb.CreateCondBr(rb.CreateICmpUGE(curR, rb.getInt64(cost)), subOk, flTrap);
            llvm::IRBuilder<> sb(subOk);
            sb.CreateStore(sb.CreateSub(curR, sb.getInt64(cost)), remSlot);
            sb.CreateBr(okBB);
            for (llvm::PHINode &opn : okBB->phis()) {
              opn.replaceIncomingBlockWith(cloneBB, subOk);
            }
          }
          cbr->eraseFromParent();
          ic->eraseFromParent();
          cloneFC->eraseFromParent();
        }
        llvm::EliminateUnreachableBlocks(f);
        clearFastMathFlagsInFn(f);
        fam.invalidate(f, llvm::PreservedAnalyses::none());
        preInlineFpm.run(f, fam);
        clearFastMathFlagsInFn(f);
      }
    }

    // Pure self-tail-recursion elimination (`TRE`) for internal `{i64 status, i64 val}` functions
    // (e.g. `awfy-list` `tail(x, y, z)`). Matches a tail self-call followed only by the boilerplate
    // `(status >> 32) != 0` trap/exc check and direct return of `{status/const, val}`, converting
    // it into a loop backedge while preserving exact fuel accounting and `TRAP_FUEL` status.
    auto isZeroSideEffectReadCall = [&](llvm::CallBase *cb, llvm::Function &selfFn) -> bool {
      if (llvm::isa<llvm::InvokeInst>(cb) || cb->isInlineAsm()) return false;
      llvm::Function *cf = cb->getCalledFunction();
      if (!cf) return false;
      if (cf == &selfFn) {
        return cb->arg_size() == selfFn.arg_size() &&
               cb->getArgOperand(0) == selfFn.getArg(0) &&
               cb->getCallingConv() == selfFn.getCallingConv();
      }
      if (cf->isIntrinsic()) return isSafeLoopHelper(cb);
      llvm::StringRef nm = cf->getName();
      if (nm == "tsfg_rt_fuel_step" || nm == "tsfg_rt_record_aot_frame" ||
          nm == "tsfg_rt_get_trap" || nm == "tsfg_rt_has_exc" ||
          nm == "__tsfg_rt_obj_get_scalar_compact8" ||
          nm == "__tsfg_rt_obj_get_scalar_compact16" ||
          nm == "__tsfg_rt_obj_get_ref_compact8" ||
          nm == "__tsfg_rt_obj_get_ref_compact16" ||
          nm == "__tsfg_rt_obj_get_scalar_direct" ||
          nm == "__tsfg_rt_obj_get_ref_direct" ||
          nm == "tsfg_rt_obj_get_scalar" ||
          nm == "tsfg_rt_obj_get_ref") {
        for (llvm::Value *arg : cb->args()) {
          if (arg->getType()->isPointerTy() && isLocalAllocaPtr(arg)) return false;
        }
        return true;
      }
      return false;
    };

    auto isStatusNonZeroCheck = [](llvm::Value *cond, llvm::Value *ev0, bool &flippedOut) -> bool {
      flippedOut = false;
      auto *ic = llvm::dyn_cast<llvm::ICmpInst>(cond);
      if (!ic) return false;
      auto *rhs = llvm::dyn_cast<llvm::ConstantInt>(ic->getOperand(1));
      if (!rhs) return false;
      auto pr = ic->getPredicate();
      if (ic->getOperand(0) == ev0) {
        if (pr == llvm::ICmpInst::ICMP_UGT && rhs->getZExtValue() == 0xFFFFFFFFULL) return true;
        if (pr == llvm::ICmpInst::ICMP_UGE && rhs->getZExtValue() == 0x100000000ULL) return true;
        if (pr == llvm::ICmpInst::ICMP_ULT && rhs->getZExtValue() == 0x100000000ULL) {
          flippedOut = true;
          return true;
        }
        if (pr == llvm::ICmpInst::ICMP_ULE && rhs->getZExtValue() == 0xFFFFFFFFULL) {
          flippedOut = true;
          return true;
        }
      }
      if ((pr != llvm::ICmpInst::ICMP_NE && pr != llvm::ICmpInst::ICMP_EQ) || !rhs->isZero()) {
        return false;
      }
      flippedOut = (pr == llvm::ICmpInst::ICMP_EQ);
      llvm::Value *lhs = ic->getOperand(0);
      if (auto *tr = llvm::dyn_cast<llvm::TruncInst>(lhs)) lhs = tr->getOperand(0);
      auto *bo = llvm::dyn_cast<llvm::BinaryOperator>(lhs);
      if (!bo) return false;
      if (bo->getOpcode() == llvm::Instruction::LShr && bo->getOperand(0) == ev0) {
        auto *sh = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
        return sh && sh->getZExtValue() == 32;
      }
      if (bo->getOpcode() == llvm::Instruction::And && bo->getOperand(0) == ev0) {
        auto *mk = llvm::dyn_cast<llvm::ConstantInt>(bo->getOperand(1));
        return mk && mk->getZExtValue() == 0xFFFFFFFF00000000ULL;
      }
      return false;
    };

    auto traceReturnsVal = [](llvm::BasicBlock *startBB, llvm::BasicBlock *fromPred,
                              llvm::CallInst *tc, llvm::Value *ev0, llvm::Value *ev1,
                              bool &hasConstV0Out, uint64_t &constV0Out) -> bool {
      hasConstV0Out = false;
      constV0Out = 0;
      auto matchesRetVal = [&](llvm::Value *rv, llvm::BasicBlock *curBB,
                               llvm::BasicBlock *prevBB) -> bool {
        if (rv == tc) return true;
        if (auto *pn = llvm::dyn_cast<llvm::PHINode>(rv); pn && pn->getParent() == curBB) {
          rv = pn->getIncomingValueForBlock(prevBB);
          if (rv == tc) return true;
        }
        llvm::Value *v0 = nullptr, *v1 = nullptr;
        llvm::Value *cur = rv;
        for (int step = 0; step < 3; ++step) {
          if (auto *iv = llvm::dyn_cast<llvm::InsertValueInst>(cur);
              iv && iv->getNumIndices() == 1) {
            if (iv->getIndices()[0] == 0 && !v0) v0 = iv->getInsertedValueOperand();
            else if (iv->getIndices()[0] == 1 && !v1) v1 = iv->getInsertedValueOperand();
            else return false;
            cur = iv->getAggregateOperand();
            continue;
          }
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(cur); pn && pn->getParent() == curBB) {
            cur = pn->getIncomingValueForBlock(prevBB);
            continue;
          }
          break;
        }
        if (v0) {
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v0); pn && pn->getParent() == curBB) {
            v0 = pn->getIncomingValueForBlock(prevBB);
          }
        }
        if (v1) {
          if (auto *pn = llvm::dyn_cast<llvm::PHINode>(v1); pn && pn->getParent() == curBB) {
            v1 = pn->getIncomingValueForBlock(prevBB);
          }
        }
        if (v1 != ev1 || !v0) return false;
        if (!(llvm::isa<llvm::UndefValue>(cur) || llvm::isa<llvm::PoisonValue>(cur) ||
              llvm::isa<llvm::ConstantAggregateZero>(cur))) {
          return false;
        }
        if (v0 == ev0) return true;
        auto *c0 = llvm::dyn_cast<llvm::ConstantInt>(v0);
        if (!c0 || (c0->getZExtValue() >> 32) != 0) return false;
        hasConstV0Out = true;
        constV0Out = c0->getZExtValue();
        return true;
      };
      llvm::BasicBlock *curBB = startBB;
      llvm::BasicBlock *prevBB = fromPred;
      for (int hop = 0; hop < 3; ++hop) {
        for (llvm::Instruction &ins : *curBB) {
          if (ins.isTerminator() || llvm::isa<llvm::PHINode>(&ins) ||
              llvm::isa<llvm::InsertValueInst>(&ins) ||
              llvm::isa<llvm::ExtractValueInst>(&ins)) {
            continue;
          }
          return false;
        }
        if (auto *ri = llvm::dyn_cast<llvm::ReturnInst>(curBB->getTerminator())) {
          return matchesRetVal(ri->getReturnValue(), curBB, prevBB);
        }
        if (auto *ub = llvm::dyn_cast<llvm::BranchInst>(curBB->getTerminator());
            ub && ub->isUnconditional()) {
          prevBB = curBB;
          curBB = ub->getSuccessor(0);
          continue;
        }
        return false;
      }
      return false;
    };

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
            if (id == llvm::Intrinsic::lifetime_start || id == llvm::Intrinsic::lifetime_end) {
              continue;
            }
            if (id == llvm::Intrinsic::memset && u.getOperandNo() == 0) {
              continue;
            }
          }
          return false;
        }
      }
      return true;
    };

    for (auto &f : llvmMod) {
      if (f.isDeclaration() || f.empty() || f.isVarArg() ||
          f.hasFnAttribute(llvm::Attribute::OptimizeNone)) {
        continue;
      }
      if (!f.hasInternalLinkage() && !f.hasPrivateLinkage()) continue;
      if (f.arg_size() < 2 || !f.getArg(0)->getType()->isPointerTy()) continue;
      bool badParamAttr = false;
      for (const llvm::Argument &arg : f.args()) {
        if (arg.hasByValAttr() || arg.hasStructRetAttr() || arg.hasInAllocaAttr()) {
          badParamAttr = true;
          break;
        }
      }
      if (badParamAttr || !allAllocasStrictlyNonEscaping(f)) continue;
      auto *retSt = llvm::dyn_cast<llvm::StructType>(f.getReturnType());
      if (!retSt || retSt->getNumElements() != 2 ||
          !retSt->getElementType(0)->isIntegerTy(64) ||
          !retSt->getElementType(1)->isIntegerTy(64)) {
        continue;
      }

      bool fnPure = true;
      llvm::SmallVector<llvm::CallInst *, 4> selfCalls;
      for (llvm::BasicBlock &bb : f) {
        if (bb.isEHPad() || llvm::isa<llvm::InvokeInst>(bb.getTerminator()) ||
            llvm::isa<llvm::ResumeInst>(bb.getTerminator()) ||
            llvm::isa<llvm::IndirectBrInst>(bb.getTerminator())) {
          fnPure = false;
          break;
        }
        for (llvm::Instruction &ins : bb) {
          if (ins.isAtomic() || ins.isVolatile()) { fnPure = false; break; }
          if (auto *si = llvm::dyn_cast<llvm::StoreInst>(&ins)) {
            if (!isLocalAllocaPtr(si->getPointerOperand())) { fnPure = false; break; }
          } else if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&ins)) {
            if (!isZeroSideEffectReadCall(cb, f)) { fnPure = false; break; }
            if (cb->getCalledFunction() == &f) {
              if (auto *ci = llvm::dyn_cast<llvm::CallInst>(cb)) selfCalls.push_back(ci);
              else { fnPure = false; break; }
            }
          }
        }
        if (!fnPure) break;
      }
      if (!fnPure || selfCalls.empty()) continue;

      llvm::DominatorTree treDT(f);
      llvm::SmallVector<llvm::CallInst *, 2> tailCalls;
      for (llvm::CallInst *tc : selfCalls) {
        llvm::BasicBlock *tcBB = tc->getParent();
        auto *br = llvm::dyn_cast<llvm::BranchInst>(tcBB->getTerminator());
        if (!br || !br->isConditional()) continue;
        // Verify instructions after `tc` are strictly extracts + status-nonzero check.
        llvm::Value *ev0 = nullptr, *ev1 = nullptr;
        bool tailOk = true;
        for (auto it = std::next(tc->getIterator()), end = tcBB->getTerminator()->getIterator();
             it != end; ++it) {
          llvm::Instruction &ins = *it;
          if (auto *ev = llvm::dyn_cast<llvm::ExtractValueInst>(&ins);
              ev && ev->getAggregateOperand() == tc && ev->getNumIndices() == 1) {
            if (ev->getIndices()[0] == 0 && !ev0) ev0 = ev;
            else if (ev->getIndices()[0] == 1 && !ev1) ev1 = ev;
            else { tailOk = false; break; }
            continue;
          }
          if (&ins == br->getCondition() ||
              ((llvm::isa<llvm::BinaryOperator>(&ins) || llvm::isa<llvm::TruncInst>(&ins)) &&
               ins.hasOneUse() &&
               (*ins.user_begin() == br->getCondition() ||
                (llvm::isa<llvm::TruncInst>(*ins.user_begin()) &&
                 llvm::cast<llvm::Instruction>(*ins.user_begin())->hasOneUse() &&
                 *llvm::cast<llvm::Instruction>(*ins.user_begin())->user_begin() == br->getCondition())))) {
            continue;
          }
          tailOk = false;
          break;
        }
        bool flipped = false;
        if (!tailOk || !ev0 || !ev1 || !isStatusNonZeroCheck(br->getCondition(), ev0, flipped)) continue;
        llvm::BasicBlock *okBB = flipped ? br->getSuccessor(0) : br->getSuccessor(1);
        llvm::BasicBlock *trapBB = flipped ? br->getSuccessor(1) : br->getSuccessor(0);
        bool hasConstV0 = false;
        uint64_t constV0 = 0;
        if (okBB == trapBB || !traceReturnsVal(okBB, tcBB, tc, ev0, ev1, hasConstV0, constV0)) continue;
        if (hasConstV0 && !allNormalReturnsMatchWord0(f, constV0)) continue;
        // Require `tc`'s only users to be `ev0`/`ev1`, and `ev0`/`ev1` to be used only
        // within `tcBB`, blocks exclusively reachable via `tcBB -> trapBB` (deleted by
        // `EliminateUnreachableBlocks`), or `PHINode` edges originating from those blocks.
        for (llvm::User *u : tc->users()) {
          if (u != ev0 && u != ev1) { tailOk = false; break; }
        }
        auto isDeadAfterCut = [&](llvm::BasicBlock *bb) -> bool {
          return bb == tcBB || treDT.dominates(llvm::BasicBlockEdge(tcBB, trapBB), bb);
        };
        auto onlyLocalOrDead = [&](llvm::Value *v) -> bool {
          for (llvm::User *u : v->users()) {
            auto *ui = llvm::dyn_cast<llvm::Instruction>(u);
            if (!ui) return false;
            if (isDeadAfterCut(ui->getParent())) continue;
            if (auto *pn = llvm::dyn_cast<llvm::PHINode>(ui)) {
              bool badEdge = false;
              for (unsigned k = 0; k < pn->getNumIncomingValues(); ++k) {
                if (pn->getIncomingValue(k) == v && !isDeadAfterCut(pn->getIncomingBlock(k))) {
                  badEdge = true;
                  break;
                }
              }
              if (!badEdge) continue;
            }
            return false;
          }
          return true;
        };
        if (!tailOk || !onlyLocalOrDead(ev0) || !onlyLocalOrDead(ev1)) continue;
        tailCalls.push_back(tc);
      }
      if (tailCalls.empty()) continue;

      // Hoist static constant-size `alloca`s from anywhere in `f` to entry top before picking `splitPt`.
      llvm::BasicBlock &entry = f.getEntryBlock();
      llvm::SmallVector<llvm::AllocaInst *, 8> hoistedAllocas;
      for (llvm::BasicBlock &bb : f) {
        for (llvm::Instruction &ins : bb) {
          if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&ins); ai && ai->isStaticAlloca()) {
            if (&bb != &entry || ins.getParent() == &entry) hoistedAllocas.push_back(ai);
          }
        }
      }
      llvm::Instruction *moveBefore = &*entry.begin();
      for (llvm::AllocaInst *ai : hoistedAllocas) {
        if (ai != moveBefore) ai->moveBefore(moveBefore->getIterator());
      }
      // Split entry block right after leading static `alloca`s, verifying none use args `1..N-1`
      // and zero `alloca` / `stacksave` instructions remain past `splitPt`.
      llvm::Instruction *splitPt = &*entry.begin();
      bool entryOk = true;
      for (llvm::Instruction &ins : entry) {
        if (auto *ai = llvm::dyn_cast<llvm::AllocaInst>(&ins); ai && ai->isStaticAlloca()) {
          splitPt = ins.getNextNode();
          continue;
        }
        if (ins.getName().starts_with("llvm.dbg.") || llvm::isa<llvm::DbgInfoIntrinsic>(&ins)) {
          splitPt = ins.getNextNode();
          continue;
        }
        break;
      }
      for (auto it = entry.begin(); &*it != splitPt; ++it) {
        for (llvm::Value *op : it->operands()) {
          if (auto *arg = llvm::dyn_cast<llvm::Argument>(op); arg && arg->getArgNo() >= 1) {
            entryOk = false;
            break;
          }
        }
        if (!entryOk) break;
      }
      for (llvm::BasicBlock &bb : f) {
        auto startIt = (&bb == &entry) ? splitPt->getIterator() : bb.begin();
        for (auto it = startIt; it != bb.end(); ++it) {
          if (llvm::isa<llvm::AllocaInst>(&*it)) { entryOk = false; break; }
          if (auto *ii = llvm::dyn_cast<llvm::IntrinsicInst>(&*it);
              ii && (ii->getIntrinsicID() == llvm::Intrinsic::stacksave ||
                     ii->getIntrinsicID() == llvm::Intrinsic::stackrestore)) {
            entryOk = false;
            break;
          }
        }
        if (!entryOk) break;
      }
      if (!entryOk) continue;

      llvm::BasicBlock *hdr = entry.splitBasicBlock(splitPt, "tre.hdr");
      llvm::IRBuilder<> hb(&*hdr->begin());
      llvm::SmallVector<llvm::PHINode *, 6> argPhis;
      for (unsigned ai = 1; ai < f.arg_size(); ++ai) {
        llvm::Argument *arg = f.getArg(ai);
        llvm::PHINode *pn = hb.CreatePHI(arg->getType(), 1 + tailCalls.size(), "tre.arg");
        pn->addIncoming(arg, &entry);
        arg->replaceUsesWithIf(pn, [&](llvm::Use &u) { return u.getUser() != pn; });
        argPhis.push_back(pn);
      }

      for (llvm::CallInst *tc : tailCalls) {
        llvm::BasicBlock *tcBB = tc->getParent();
        auto *br = llvm::cast<llvm::BranchInst>(tcBB->getTerminator());
        llvm::SmallVector<llvm::Value *, 6> nextArgs;
        for (unsigned ai = 1; ai < f.arg_size(); ++ai) {
          nextArgs.push_back(tc->getArgOperand(ai));
        }
        for (unsigned si = 0; si < br->getNumSuccessors(); ++si) {
          br->getSuccessor(si)->removePredecessor(tcBB);
        }
        llvm::SmallVector<llvm::Instruction *, 8> toErase;
        for (auto it = tc->getIterator(), end = tcBB->end(); it != end; ++it) {
          toErase.push_back(&*it);
        }
        for (auto it = toErase.rbegin(); it != toErase.rend(); ++it) {
          if (!(*it)->use_empty()) (*it)->replaceAllUsesWith(llvm::PoisonValue::get((*it)->getType()));
          (*it)->eraseFromParent();
        }
        llvm::IRBuilder<> lb(tcBB);
        lb.CreateBr(hdr);
        for (unsigned ai = 0; ai < argPhis.size(); ++ai) {
          argPhis[ai]->addIncoming(nextArgs[ai], tcBB);
        }
      }

      llvm::EliminateUnreachableBlocks(f);
      clearFastMathFlagsInFn(f);
      fam.invalidate(f, llvm::PreservedAnalyses::none());
      preInlineFpm.run(f, fam);
      clearFastMathFlagsInFn(f);
    }
  }
}

void eliminateDeadInternalFns(llvm::Module &llvmMod, LoopSimdPipelineReport &report) {
  bool changed = true;
  while (changed) {
    changed = false;
    llvm::SmallVector<llvm::Function *, 16> deadFns;
    for (auto &f : llvmMod) {
      if (f.isDeclaration()) continue;
      if (!f.hasInternalLinkage() && !f.hasPrivateLinkage()) continue;
      f.removeDeadConstantUsers();
      if (f.use_empty()) deadFns.push_back(&f);
    }
    for (llvm::Function *f : deadFns) {
      f->eraseFromParent();
      report.eliminatedDeadFns++;
      changed = true;
    }
  }
}

llvm::json::Object buildPatchRedirectMetaJson(const PatchRedirectPlan &plan,
                                              const std::string &staticPrefix) {
  const bool isStaticMod = !staticPrefix.empty();
  llvm::json::Array entries;
  entries.reserve(plan.slots.size());
  for (const auto &s : plan.slots) {
    entries.push_back(llvm::json::Object{
        {"slot", static_cast<int64_t>(s.slot)},
        {"fnId", static_cast<int64_t>(s.fnIdx)},
        {"paramCount", static_cast<int64_t>(s.paramCount)},
        {"sigHashHex", s.sigHashHex},
        {"fnName", s.fnName},
        {"origSym", s.origFnSym},
        {"stubSym", s.stubSym},
        {"isSystem", s.isSystem},
    });
  }
  const std::string tableSym =
      plan.enabled ? (isStaticMod ? (staticPrefix + "patch_table") : std::string("tsfg_patch_redirect_table")) : std::string("");
  const std::string descriptorsSym =
      plan.enabled ? (isStaticMod ? (staticPrefix + "redirect_descriptors") : std::string("tsfg_patch_redirect_descriptors")) : std::string("");
  llvm::json::Object obj{
      {"enabled", plan.enabled},
      {"alignment", 64},
      {"tableSym", tableSym},
      {"descriptorsSym", descriptorsSym},
      {"len", static_cast<int64_t>(plan.slots.size())},
      {"entries", std::move(entries)},
  };
  if (isStaticMod) {
    obj["tablePtrSym"] = staticPrefix + "redirect_table_ptr";
    obj["tableLenSym"] = staticPrefix + "redirect_table_len";
    obj["descriptorsPtrSym"] = staticPrefix + "redirect_descriptors_ptr";
  }
  return obj;
}

} // namespace tsfg::unified::aot
