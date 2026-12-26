// SPDX-License-Identifier: MIT
#include "coro-lower.h"
#include "coro-lower-cfg.h"
#include "coro-verify.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <functional>
#include <map>
#include <set>
#include <sstream>

namespace tsfg::unified {

namespace {

using namespace coro_detail;

// Rewrite references to persistent coroutine variables into `frame.<slot>` accesses.
void rewritePersistentVarsInExpr(std::unique_ptr<HirExpr> &e,
                                 const std::map<std::string, int32_t> &varToFieldIdx,
                                 const std::string &frameTypeName,
                                 const std::map<std::string, std::string> &varTypes,
                                 const std::string &frameParamName) {
  if (!e) return;
  auto fieldTypeOf = [&](const std::string &v, const std::string &fallback) {
    auto it = varTypes.find(v);
    return (it != varTypes.end() && !it->second.empty()) ? it->second : fallback;
  };
  if (e->kind == "local") {
    auto it = varToFieldIdx.find(e->name);
    if (it != varToFieldIdx.end()) {
      std::string ft = fieldTypeOf(e->name, e->type);
      e = mkPropGet(mkLocal(frameParamName, frameTypeName, e->span), frameTypeName,
                    "__slot_" + std::to_string(it->second), it->second, ft, e->span);
      return;
    }
  }
  if (e->kind == "assign" && e->left && e->left->kind == "local") {
    auto it = varToFieldIdx.find(e->left->name);
    if (it != varToFieldIdx.end()) {
      rewritePersistentVarsInExpr(e->right, varToFieldIdx, frameTypeName, varTypes, frameParamName);
      std::string ft = fieldTypeOf(e->left->name, e->type);
      e->kind = "prop_set";
      e->name = "__slot_" + std::to_string(it->second);
      e->ownerType = frameTypeName;
      e->fieldIndex = it->second;
      e->receiver = mkLocal(frameParamName, frameTypeName, e->span);
      e->left.reset();
      e->type = ft;
      return;
    }
  }
  rewritePersistentVarsInExpr(e->left, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->right, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->cond, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->thenExpr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->elseExpr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->receiver, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  for (auto &a : e->args) rewritePersistentVarsInExpr(a, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  for (auto &p : e->props) rewritePersistentVarsInExpr(p.value, varToFieldIdx, frameTypeName, varTypes, frameParamName);
}

void rewritePersistentVarsInStmts(std::vector<HirStmt> &stmts,
                                  const std::map<std::string, int32_t> &varToFieldIdx,
                                  const std::string &frameTypeName,
                                  const std::map<std::string, std::string> &varTypes,
                                  const std::string &frameParamName) {
  for (size_t i = 0; i < stmts.size(); ++i) {
    auto &s = stmts[i];
    if (s.kind == "var") {
      auto it = varToFieldIdx.find(s.name);
      if (it != varToFieldIdx.end()) {
        rewritePersistentVarsInExpr(s.expr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
        if (s.expr) {
          s = mkPropSetStmt(mkLocal(frameParamName, frameTypeName, s.span), frameTypeName,
                            "__slot_" + std::to_string(it->second), it->second,
                            s.type.empty() ? "i64" : s.type, std::move(s.expr), s.span);
        } else {
          s.kind = "block";
          s.body.clear();
        }
        continue;
      }
    }
    rewritePersistentVarsInExpr(s.expr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInExpr(s.cond, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInExpr(s.update, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    if (s.init) {
      std::vector<HirStmt> tmp;
      tmp.push_back(std::move(*s.init));
      rewritePersistentVarsInStmts(tmp, varToFieldIdx, frameTypeName, varTypes, frameParamName);
      *s.init = std::move(tmp[0]);
    }
    rewritePersistentVarsInStmts(s.thenStmts, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInStmts(s.elseStmts, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInStmts(s.body, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    for (auto &c : s.cases) {
      rewritePersistentVarsInExpr(c.test, varToFieldIdx, frameTypeName, varTypes, frameParamName);
      rewritePersistentVarsInStmts(c.body, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    }
    rewritePersistentVarsInStmts(s.catchBody, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInStmts(s.finallyBody, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  }
}

void emitWaitHeaderWrites(std::vector<HirStmt> &out, const HirExpr *waitExpr,
                          const std::string &frameParam, const std::string &frameTypeName,
                          int32_t signalMaskFieldIdx, const HirSpan &sp) {
  auto frameRef = [&]() { return mkLocal(frameParam, frameTypeName, sp); };
  uint8_t kind = kCoroWaitNextTick;
  std::unique_ptr<HirExpr> argU32 = mkU32(0, sp), sigMask;
  if (waitExpr && waitExpr->kind == "call") {
    const std::string &tgt = waitExpr->target;
    if (tgt == "builtin:waitNextTick") { kind = kCoroWaitNextTick; }
    else if (tgt == "builtin:waitTicks") {
      kind = kCoroWaitTicks;
      if (!waitExpr->args.empty()) argU32 = cloneE(waitExpr->args[0].get());
    } else if (tgt == "builtin:waitFixedSeconds") {
      kind = kCoroWaitFixedSec;
      if (!waitExpr->args.empty()) {
        auto hz = std::make_unique<HirExpr>();
        hz->kind = "float_lit"; hz->type = "f32"; hz->floatVal = "60.0"; hz->span = sp;
        auto ceilCall = std::make_unique<HirExpr>();
        ceilCall->kind = "math_op"; ceilCall->op = "ceil"; ceilCall->type = "f64"; ceilCall->span = sp;
        ceilCall->args.push_back(mkBin("*", "f32", cloneE(waitExpr->args[0].get()), std::move(hz), sp));
        argU32 = mkConv("u32", "checked", std::move(ceilCall), sp);
      }
    } else if (tgt == "builtin:waitSignal") {
      kind = kCoroWaitSignal;
      if (!waitExpr->args.empty()) argU32 = cloneE(waitExpr->args[0].get());
    } else if (tgt == "builtin:waitTicksOrSignal") {
      kind = kCoroWaitTicksOrSignal;
      if (waitExpr->args.size() >= 1) argU32 = cloneE(waitExpr->args[0].get());
      if (waitExpr->args.size() >= 2) sigMask = cloneE(waitExpr->args[1].get());
    }
  }
  out.push_back(mkPropSetStmt(frameRef(), frameTypeName, "waitKind", kCoroFieldWaitKind, "u8", mkU32(kind, sp), sp));
  out.push_back(mkPropSetStmt(frameRef(), frameTypeName, "wakeParam", kCoroFieldWakeParam, "u32", std::move(argU32), sp));
  if (signalMaskFieldIdx >= 0) {
    out.push_back(mkPropSetStmt(frameRef(), frameTypeName, kCoroSignalMaskSlotName, signalMaskFieldIdx, "u32",
                                sigMask ? std::move(sigMask) : mkU32(0, sp), sp));
  }
}

void ensureHelperTypes(HirProgram &prog) {
  int32_t maxTid = 100;
  for (const auto &td : prog.types) {
    if (td.numericTypeId > maxTid) maxTid = td.numericTypeId;
  }
  if (!prog.findType("YieldWait")) {
    HirTypeDecl yw;
    yw.id = "builtin:YieldWait";
    yw.name = "YieldWait";
    yw.kind = "value";
    yw.numericTypeId = ++maxTid;
    yw.fields.push_back({"kind", "u8", 0, true, false, false, nullptr});
    yw.fields.push_back({"argU32", "u32", 1, true, false, false, nullptr});
    yw.fields.push_back({"argF32", "f32", 2, true, false, false, nullptr});
    prog.types.push_back(std::move(yw));
  }
  if (!prog.findType("CoroStep")) {
    HirTypeDecl cs;
    cs.id = "builtin:CoroStep";
    cs.name = "CoroStep";
    cs.kind = "value";
    cs.numericTypeId = ++maxTid;
    cs.fields.push_back({"done", "bool", 0, true, false, false, nullptr});
    cs.fields.push_back({"yielded", "YieldWait", 1, true, false, false, nullptr});
    cs.fields.push_back({"returned", "unknown", 2, true, false, false, nullptr});
    prog.types.push_back(std::move(cs));
  }
  prog.buildIndexes();
}

void updateClosureParentId(std::vector<HirFunction> &fns, const std::string &oldId,
                           const std::string &newId) {
  for (auto &fn : fns) {
    if (fn.parentFnId == oldId) fn.parentFnId = newId;
  }
}

std::unique_ptr<HirExpr> mkEmptyFloat32(const HirSpan &sp) {
  auto f = std::make_unique<HirExpr>();
  f->kind = "float_lit"; f->type = "f32"; f->floatVal = "0.0"; f->span = sp;
  return f;
}
struct CoroLowerState {
  HirProgram &prog;
  CoroModuleInfo &info;
  std::map<std::string, uint64_t> frameBytesByFnId;
  std::map<std::string, uint64_t> frameAlignByFnId;
  int32_t nextTypeId = 1000;
  std::vector<HirFunction> synthesizedFns;
  std::vector<HirTypeDecl> synthesizedTypes;

  std::unique_ptr<HirExpr> rewriteWaitExpr(std::unique_ptr<HirExpr> e) {
    const HirSpan sp = e->span;
    auto yw = std::make_unique<HirExpr>();
    yw->kind = "object_lit"; yw->type = "YieldWait"; yw->span = sp;
    uint8_t k = kCoroWaitNextTick;
    std::unique_ptr<HirExpr> u = mkU32(0, sp), f = mkEmptyFloat32(sp);
    if (e->target == "builtin:waitTicks" && !e->args.empty()) { k = kCoroWaitTicks; u = std::move(e->args[0]); }
    else if (e->target == "builtin:waitFixedSeconds" && !e->args.empty()) { k = kCoroWaitFixedSec; f = std::move(e->args[0]); }
    else if (e->target == "builtin:waitSignal" && !e->args.empty()) { k = kCoroWaitSignal; u = std::move(e->args[0]); }
    else if (e->target == "builtin:waitTicksOrSignal") {
      k = kCoroWaitTicksOrSignal;
      if (e->args.size() >= 1) u = std::move(e->args[0]);
      if (e->args.size() >= 2) f = mkBitcast("coro_bitcast_u32_f32", "f32", std::move(e->args[1]), sp);
    }
    yw->props.push_back({"kind", mkU32(k, sp), false});
    yw->props.push_back({"argU32", std::move(u), false});
    yw->props.push_back({"argF32", std::move(f), false});
    return yw;
  }

  struct StepVarInfo {
    std::string coroVar;
    std::string retTy;
    std::string doneVar;
  };

  void rewriteCallSitesInExpr(std::unique_ptr<HirExpr> &e,
                              const std::map<std::string, std::string> &coroVarTargets,
                              const std::map<std::string, StepVarInfo> &stepVars) {
    if (!e) return;
    const HirSpan sp = e->span;
    // Unwrap zero-alloc `CoroStep<Y, R>` property accesses (`step.done`, `step.returned`, `step.yielded.*`).
    if (e->kind == "prop_get" && e->receiver && e->receiver->kind == "local") {
      auto sit = stepVars.find(e->receiver->name);
      if (sit != stepVars.end()) {
        if (e->name == "returned") {
          e = mkLocal(e->receiver->name, sit->second.retTy, sp);
          return;
        }
        if (e->name == "done") {
          e = mkLocal(sit->second.doneVar, "bool", sp);
          return;
        }
      }
    }
    if (e->kind == "prop_get" && e->receiver && e->receiver->kind == "prop_get" &&
        e->receiver->name == "yielded" && e->receiver->receiver &&
        e->receiver->receiver->kind == "local") {
      auto sit = stepVars.find(e->receiver->receiver->name);
      if (sit != stepVars.end()) {
        if (e->name == "kind") {
          e = mkPropGet(mkLocal(sit->second.coroVar, "", sp), "", "waitKind", kCoroFieldWaitKind, "u8", sp);
          return;
        }
        if (e->name == "argU32") {
          e = mkPropGet(mkLocal(sit->second.coroVar, "", sp), "", "wakeParam", kCoroFieldWakeParam, "u32", sp);
          return;
        }
      }
    }
    if (e->receiver) rewriteCallSitesInExpr(e->receiver, coroVarTargets, stepVars);
    if (e->left) rewriteCallSitesInExpr(e->left, coroVarTargets, stepVars);
    if (e->right) rewriteCallSitesInExpr(e->right, coroVarTargets, stepVars);
    if (e->cond) rewriteCallSitesInExpr(e->cond, coroVarTargets, stepVars);
    if (e->thenExpr) rewriteCallSitesInExpr(e->thenExpr, coroVarTargets, stepVars);
    if (e->elseExpr) rewriteCallSitesInExpr(e->elseExpr, coroVarTargets, stepVars);
    for (auto &a : e->args) rewriteCallSitesInExpr(a, coroVarTargets, stepVars);
    for (auto &p : e->props) rewriteCallSitesInExpr(p.value, coroVarTargets, stepVars);

    if (e->kind == "call" && llvm::StringRef(e->target).starts_with("builtin:wait")) {
      e = rewriteWaitExpr(std::move(e));
      return;
    }
    if (e->kind == "prop_get" &&
        llvm::StringRef(stripNullish(e->ownerType)).starts_with("Coroutine<")) {
      if (e->name == "state") {
        e->fieldIndex = kCoroFieldState;
        e->ownerType = "";
        e->type = "u16";
        return;
      }
      if (e->name == "isDone") {
        auto st = mkPropGet(std::move(e->receiver), "", "state", kCoroFieldState, "u16", sp);
        e = mkBin(">=", "bool", mkConv("u32", "wrap", std::move(st), sp), mkU32(kCoroStateCancelled, sp), sp);
        return;
      }
    }
    auto resolveTargetStepFn = [&](const HirExpr *recv) -> std::string {
      if (recv && recv->kind == "local") {
        auto it = coroVarTargets.find(recv->name);
        if (it != coroVarTargets.end()) {
          auto sit = info.stepFnIdByCoroFnId.find(it->second);
          if (sit != info.stepFnIdByCoroFnId.end()) return sit->second;
        }
      }
      if (info.coroutines.size() == 1) return info.coroutines[0].stepFnId;
      return info.dynStepFnId;
    };
    if (e->kind == "method_call" &&
        llvm::StringRef(stripNullish(e->ownerType)).starts_with("Coroutine<")) {
      std::string stepId = resolveTargetStepFn(e->receiver.get());
      if (stepId.empty()) return;
      if (e->op == "cancel") {
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        args.push_back(mkUndef(sp));
        args.push_back(mkU32(kCoroActionCancel, sp));
        e = mkCall(stepId, stepId, "void", std::move(args), sp);
        return;
      }
      if (e->op == "stepRaw") {
        std::string yT, rT, nT;
        parseCoroTypeArgs(stripNullish(e->ownerType), yT, rT, nT);
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        args.push_back(!e->args.empty() ? std::move(e->args[0]) : mkUndef(sp));
        args.push_back(mkU32(kCoroActionResume, sp));
        e = mkCall(stepId, stepId, rT == "void" ? "bool" : rT, std::move(args), sp);
        return;
      }
      if (e->op == "tickIfReady") {
        std::string yT, rT, nT;
        parseCoroTypeArgs(stripNullish(e->ownerType), yT, rT, nT);
        std::string tickId = (stepId.rfind("coro_step:", 0) == 0)
                                 ? ("coro_tick:" + stepId.substr(10))
                                 : info.dynStepFnId;
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        if (tickId.rfind("coro_tick:", 0) == 0) {
          args.push_back(e->args.size() >= 1 ? std::move(e->args[0]) : mkU32(0, sp));
          args.push_back(e->args.size() >= 2 ? std::move(e->args[1]) : mkUndef(sp));
        } else {
          args.push_back(e->args.size() >= 2 ? std::move(e->args[1]) : mkUndef(sp));
          args.push_back(mkU32(kCoroActionResume, sp));
        }
        e = mkCall(tickId, tickId, rT == "void" ? "bool" : rT, std::move(args), sp);
        return;
      }
    }
    if (e->kind == "call" && e->target == "builtin:stepCoro" && !e->args.empty()) {
      std::string stepId = resolveTargetStepFn(e->args[0].get());
      if (stepId.empty()) return;
      std::string yT, rT, nT;
      parseCoroTypeArgs(stripNullish(e->args[0]->type), yT, rT, nT);
      std::string tickId = (stepId.rfind("coro_step:", 0) == 0)
                               ? ("coro_tick:" + stepId.substr(10))
                               : info.dynStepFnId;
      std::vector<std::unique_ptr<HirExpr>> args;
      args.push_back(std::move(e->args[0]));
      if (tickId.rfind("coro_tick:", 0) == 0) {
        args.push_back(e->args.size() >= 2 ? std::move(e->args[1]) : mkU32(0, sp));
        args.push_back(e->args.size() >= 3 ? std::move(e->args[2]) : mkUndef(sp));
      } else {
        args.push_back(e->args.size() >= 3 ? std::move(e->args[2]) : mkUndef(sp));
        args.push_back(mkU32(kCoroActionResume, sp));
      }
      e = mkCall(tickId, tickId, rT == "void" ? "bool" : rT, std::move(args), sp);
      return;
    }
  }

  void rewriteCallSitesInStmts(std::vector<HirStmt> &stmts,
                               std::map<std::string, std::string> &coroVarTargets,
                               std::map<std::string, StepVarInfo> &stepVars) {
    std::vector<HirStmt> out;
    out.reserve(stmts.size());
    for (auto &s : stmts) {
      if (s.kind == "var" && s.expr && s.expr->kind == "call" &&
          info.coroFnIds.count(s.expr->target)) {
        coroVarTargets[s.name] = s.expr->target;
        auto fit = info.frameTypeIdByCoroFnId.find(s.expr->target);
        if (fit != info.frameTypeIdByCoroFnId.end()) {
          for (const auto &td : prog.types) {
            if (td.id == fit->second) { s.type = td.name; break; }
          }
        }
      }
      bool isStepDecl = false;
      std::string stepCoroVar;
      std::string stepRetTy;
      if (s.kind == "var" && s.expr) {
        if (s.expr->kind == "method_call" &&
            (s.expr->op == "stepRaw" || s.expr->op == "tickIfReady") &&
            llvm::StringRef(stripNullish(s.expr->ownerType)).starts_with("Coroutine<") &&
            s.expr->receiver && s.expr->receiver->kind == "local") {
          std::string yT, rT, nT;
          parseCoroTypeArgs(stripNullish(s.expr->ownerType), yT, rT, nT);
          isStepDecl = true;
          stepCoroVar = s.expr->receiver->name;
          stepRetTy = (rT == "void") ? "bool" : rT;
        } else if (s.expr->kind == "call" && s.expr->target == "builtin:stepCoro" &&
                   !s.expr->args.empty() && s.expr->args[0] && s.expr->args[0]->kind == "local") {
          std::string yT, rT, nT;
          parseCoroTypeArgs(stripNullish(s.expr->args[0]->type), yT, rT, nT);
          isStepDecl = true;
          stepCoroVar = s.expr->args[0]->name;
          stepRetTy = (rT == "void") ? "bool" : rT;
        }
      }
      rewriteCallSitesInExpr(s.expr, coroVarTargets, stepVars);
      rewriteCallSitesInExpr(s.cond, coroVarTargets, stepVars);
      rewriteCallSitesInExpr(s.update, coroVarTargets, stepVars);
      if (s.init) {
        std::vector<HirStmt> tmp;
        tmp.push_back(std::move(*s.init));
        rewriteCallSitesInStmts(tmp, coroVarTargets, stepVars);
        *s.init = std::move(tmp[0]);
      }
      rewriteCallSitesInStmts(s.thenStmts, coroVarTargets, stepVars);
      rewriteCallSitesInStmts(s.elseStmts, coroVarTargets, stepVars);
      rewriteCallSitesInStmts(s.body, coroVarTargets, stepVars);
      for (auto &c : s.cases) {
        rewriteCallSitesInExpr(c.test, coroVarTargets, stepVars);
        rewriteCallSitesInStmts(c.body, coroVarTargets, stepVars);
      }
      rewriteCallSitesInStmts(s.catchBody, coroVarTargets, stepVars);
      rewriteCallSitesInStmts(s.finallyBody, coroVarTargets, stepVars);
      HirSpan sp = s.span;
      std::string vName = s.name;
      if (isStepDecl) s.type = stepRetTy;
      out.push_back(std::move(s));
      if (isStepDecl) {
        std::string doneName = "__coro_done_" + vName;
        auto stExpr = mkPropGet(mkLocal(stepCoroVar, "", sp), "", "state", kCoroFieldState, "u16", sp);
        out.push_back(mkVar(doneName, "bool", false,
                            mkBin(">=", "bool", mkConv("u32", "wrap", std::move(stExpr), sp),
                                  mkU32(kCoroStateCancelled, sp), sp), sp));
        stepVars[vName] = {stepCoroVar, stepRetTy, doneName};
      }
    }
    stmts = std::move(out);
  }

  void buildDynDispatcher() {
    std::vector<const CoroReflectionMeta *> managed;
    for (const auto &c : info.coroutines) {
      if (!c.isValueCoroutine) managed.push_back(&c);
    }
    if (managed.empty()) return;
    HirFunction disp;
    disp.id = "coro_dyn_step";
    disp.name = "__coro_dyn_step";
    disp.kind = "function";
    disp.returnType = "unknown";
    disp.params.push_back({"frame", "unknown", false, false, -1, nullptr});
    disp.params.push_back({"input", "unknown", false, false, -1, nullptr});
    disp.params.push_back({"action", "u32", false, false, -1, nullptr});
    HirSpan sp;
    for (const auto *cm : managed) {
      const HirTypeDecl *ftd = nullptr;
      for (const auto &td : synthesizedTypes) {
        if (td.id == cm->frameTypeId) { ftd = &td; break; }
      }
      if (!ftd) continue;
      auto tidCall = std::make_unique<HirExpr>();
      tidCall->kind = "coro_get_type_id";
      tidCall->type = "i32";
      tidCall->left = mkLocal("frame", "unknown", sp);
      tidCall->span = sp;
      HirStmt br;
      br.kind = "if";
      br.cond = mkBin("===", "bool", std::move(tidCall), mkI32(ftd->numericTypeId, sp), sp);
      std::vector<std::unique_ptr<HirExpr>> cArgs;
      cArgs.push_back(mkLocal("frame", cm->frameTypeName, sp));
      cArgs.push_back(mkLocal("input", "unknown", sp));
      cArgs.push_back(mkLocal("action", "u32", sp));
      br.thenStmts.push_back(mkReturn(mkCall(cm->stepFnId, cm->stepFnId, "unknown", std::move(cArgs), sp), sp));
      disp.body.push_back(std::move(br));
      disp.directCalls.push_back(cm->stepFnId);
    }
    disp.body.push_back(mkReturn(mkUndef(sp), sp));
    info.dynStepFnId = disp.id;
    synthesizedFns.push_back(std::move(disp));
  }

  bool lowerOneCoroutine(HirFunction &fn, std::string &errorOut) {
    const bool isVal = isValueCoroutineFn(fn);
    const std::string stepId = "coro_step:" + fn.id;
    const std::string stepName = "__coro_step_" + sanitizeId(fn.name);
    const std::string frameTypeId = "coro_frame:" + fn.id;
    const std::string frameTypeName = "__CoroFrame_" + sanitizeId(fn.name);
    const HirSpan sp = fn.span;

    std::string yT, rT, nT;
    parseCoroTypeArgs(stripNullish(fn.returnType), yT, rT, nT);

    // Step 1: ANF normalization + Map/Set snapshot hoisting.
    std::map<std::string, std::string> anfVarTypes;
    std::vector<HirStmt> normBody = std::move(fn.body);
    normalizeCoroBody(fn.params, normBody, anfVarTypes);

    // Step 2: Build flat CoroCfg with semantic anchors.
    CoroCfg cfg;
    buildCoroCfg(prog, anfVarTypes, normBody, cfg);
    if (!cfg.blocks.empty() && cfg.blocks.back().term == CoroTermKind::None) {
      cfg.blocks.back().term = CoroTermKind::Return;
      cfg.blocks.back().valueExpr = mkUndef(sp);
      cfg.blocks.back().span = sp;
    }

    // Compute max Form B inline delegate subframe size.
    uint64_t maxSubBytes = 0;
    uint64_t maxSubAlign = 8;
    if (isVal && cfg.hasDelegate) {
      for (const auto &blk : cfg.blocks) {
        if (blk.term == CoroTermKind::Suspend && blk.isDelegate && !blk.subCoroFnId.empty()) {
          auto bit = frameBytesByFnId.find(blk.subCoroFnId);
          auto ait = frameAlignByFnId.find(blk.subCoroFnId);
          if (bit != frameBytesByFnId.end()) maxSubBytes = std::max(maxSubBytes, bit->second);
          if (ait != frameAlignByFnId.end()) maxSubAlign = std::max(maxSubAlign, ait->second);
        }
      }
    }

    // Step 3: Liveness, coloring, CompactObj8 check, dead RefSlot nulling, layout hash.
    CoroLivenessResult lv;
    if (!computeCoroLivenessAndLayout(prog, fn, isVal, cfg, stepId, fn.needsEnv,
                                      maxSubBytes, maxSubAlign, lv, errorOut)) {
      return false;
    }
    frameBytesByFnId[fn.id] = lv.frameBytes;
    frameAlignByFnId[fn.id] = lv.frameAlign;

    // Step 4: Create CoroFrame HirTypeDecl (`0..3` = 8 B header, then `ref_slots`, then `val_slots`).
    HirTypeDecl ftd;
    ftd.id = frameTypeId;
    ftd.name = frameTypeName;
    ftd.kind = isVal ? "component" : "class";
    ftd.numericTypeId = ++nextTypeId;
    ftd.layoutHash = lv.coroLayoutHash;
    ftd.fields.push_back({"state", "u16", kCoroFieldState, false, false, false, nullptr});
    ftd.fields.push_back({"waitKind", "u8", kCoroFieldWaitKind, false, false, false, nullptr});
    ftd.fields.push_back({"coroFlags", "u8", kCoroFieldFlags, false, false, false, nullptr});
    ftd.fields.push_back({"wakeParam", "u32", kCoroFieldWakeParam, false, false, false, nullptr});
    for (const auto &sl : lv.slots) {
      ftd.fields.push_back({sl.fieldName, sl.type, sl.fieldIndex, false, false, false, nullptr});
    }
    synthesizedTypes.push_back(std::move(ftd));

    // Record `.tmeta 1.4.0` reflection metadata.
    CoroReflectionMeta meta;
    meta.fnId = fn.id;
    meta.fnName = fn.name;
    meta.stepFnId = stepId;
    meta.coroLayoutHash = lv.coroLayoutHash;
    meta.isValueCoroutine = isVal;
    meta.useCompactObj8 = lv.useCompactObj8;
    meta.hasSignalMask = lv.hasSignalMask;
    meta.hasOwnEnv = lv.hasOwnEnv;
    meta.hasFinally = cfg.hasFinallyAcrossYield;
    meta.stateCount = cfg.suspendCount;
    meta.refSlotCount = lv.refSlotCount;
    meta.valBytes = lv.valBytes;
    meta.valWords8b = lv.valWords8b;
    meta.frameBytes = lv.frameBytes;
    meta.frameAlign = lv.frameAlign;
    meta.signalMaskOffset = lv.signalMaskOffset;
    meta.subFrameBytes = lv.subFrameBytes;
    meta.subFrameOffset = lv.subFrameOffset;
    meta.frameTypeId = frameTypeId;
    meta.frameTypeName = frameTypeName;
    meta.suspendPoints = lv.suspendPoints;

    size_t metaIdx = info.coroutines.size();
    info.coroutines.push_back(std::move(meta));
    info.byFnId[fn.id] = metaIdx;
    info.byStepFnId[stepId] = metaIdx;
    info.stepFnIdByCoroFnId[fn.id] = stepId;
    info.frameTypeIdByCoroFnId[fn.id] = frameTypeId;
    info.coroFnIds.insert(fn.id);
    if (isVal) info.valueCoroFnIds.insert(fn.id);
    info.stepFnIds.insert(stepId);
    if (cfg.hasFinallyAcrossYield) info.hasFinallyCoroFnIds.insert(fn.id);

    // Step 5a: Synthesize `__coro_step_<name>(frame, input, action)`.
    const std::string frameParam = "__coro_frame";
    const std::string inputParam = "__coro_input";
    const std::string actionParam = "__coro_action";
    const std::string prevStateVar = "__coro_prev_state";
    const std::string stepRetTy = (rT == "void") ? "bool" : rT;

    HirFunction stepFn;
    stepFn.id = stepId;
    stepFn.name = stepName;
    stepFn.kind = "function";
    stepFn.modulePath = fn.modulePath;
    stepFn.parentFnId = fn.parentFnId;
    stepFn.returnType = stepRetTy;
    stepFn.needsEnv = lv.hasOwnEnv;
    stepFn.ownEnvSlots = fn.ownEnvSlots;
    stepFn.span = sp;
    stepFn.params.push_back({frameParam, frameTypeName, false, false, -1, nullptr});
    stepFn.params.push_back({inputParam, nT == "void" ? "u32" : nT, false, false, -1, nullptr});
    stepFn.params.push_back({actionParam, "u32", false, false, -1, nullptr});

    updateClosureParentId(prog.functions, fn.id, stepId);

    auto &sb = stepFn.body;
    // prevState = frame.state
    sb.push_back(mkVar(prevStateVar, "i32", false,
                       mkConv("i32", "wrap",
                              mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                        "state", kCoroFieldState, "u16", sp), sp), sp));
    // Re-entrancy self-lock guard: STATE_RUNNING (65532) -> TSFG_TRAP_BORROW_CONFLICT (5)
    {
      HirStmt g;
      g.kind = "if";
      g.cond = mkBin("===", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateRunning, sp), sp);
      g.thenStmts.push_back(mkCoroTrap(5, sp));
      sb.push_back(std::move(g));
    }
    // Faulted guard: STATE_FAULTED (65535) -> TSFG_TRAP_INVALID_HANDLE (13)
    {
      HirStmt g;
      g.kind = "if";
      g.cond = mkBin("===", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateFaulted, sp), sp);
      g.thenStmts.push_back(mkCoroTrap(13, sp));
      sb.push_back(std::move(g));
    }
    // Terminal guard: Cancelled / Completed -> idempotent return
    {
      HirStmt g;
      g.kind = "if";
      g.cond = mkBin(">=", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateCancelled, sp), sp);
      g.thenStmts.push_back(mkReturn(rT == "void" ? mkBool(true, sp) : mkDefaultVal(rT, sp), sp));
      sb.push_back(std::move(g));
    }
    // Acquire running lock (`frame.state = STATE_RUNNING = 65532`).
    sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                               "state", kCoroFieldState, "u16", mkU32(kCoroStateRunning, sp), sp));

    // Restore persisted ownEnvLocal before resuming (keeps `freshEnv` clones coherent across yields!).
    if (lv.hasOwnEnv && lv.ownEnvFieldIdx >= 0) {
      HirStmt loadEnv;
      loadEnv.kind = "coro_env_load";
      loadEnv.expr = mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                               kCoroOwnEnvSlotName, lv.ownEnvFieldIdx, kCoroEnvRefTypeName, sp);
      loadEnv.span = sp;
      sb.push_back(std::move(loadEnv));
    }

    // Build `coro_dispatch` switch (balanced binary jump tree in BC, LLVM SwitchInst in AOT!).
    auto blkLabel = [](uint32_t id) { return "coro_b" + std::to_string(id); };
    HirStmt disp;
    disp.kind = "coro_dispatch";
    disp.expr = mkLocal(prevStateVar, "i32", sp);
    disp.span = sp;
    {
      HirSwitchCase c0;
      c0.test = mkI32(0, sp);
      c0.span = sp;
      c0.body.push_back(mkCoroGoto(blkLabel(cfg.entryBlock), sp));
      disp.cases.push_back(std::move(c0));
    }
    for (const auto &blk : cfg.blocks) {
      if (blk.term != CoroTermKind::Suspend) continue;
      HirSwitchCase ck;
      ck.test = mkI32(blk.stateId, blk.span);
      ck.span = blk.span;

      // Cancel path: reverse-order yield* delegate cancel, then innermost->outermost finally chain.
      HirStmt cancelIf;
      cancelIf.kind = "if";
      cancelIf.cond = mkBin("===", "bool", mkLocal(actionParam, "u32", blk.span),
                            mkU32(kCoroActionCancel, blk.span), blk.span);
      cancelIf.span = blk.span;
      if (blk.isDelegate && !isVal) {
        auto dit = lv.delegateFieldByState.find(blk.stateId);
        if (dit != lv.delegateFieldByState.end()) {
          int32_t dfIdx = -1;
          for (const auto &sl : lv.slots) {
            if (sl.fieldName == dit->second) { dfIdx = sl.fieldIndex; break; }
          }
          if (dfIdx >= 0 && !blk.subCoroFnId.empty()) {
            auto sit = info.stepFnIdByCoroFnId.find(blk.subCoroFnId);
            if (sit != info.stepFnIdByCoroFnId.end()) {
              std::vector<std::unique_ptr<HirExpr>> cArgs;
              cArgs.push_back(mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                        dit->second, dfIdx, "unknown", blk.span));
              cArgs.push_back(mkUndef(blk.span));
              cArgs.push_back(mkU32(kCoroActionCancel, blk.span));
              HirStmt cs;
              cs.kind = "expr";
              cs.expr = mkCall(sit->second, sit->second, "void", std::move(cArgs), blk.span);
              cancelIf.thenStmts.push_back(std::move(cs));
              cancelIf.thenStmts.push_back(mkPropSetStmt(
                  mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                  dit->second, dfIdx, "unknown", mkNull(blk.span), blk.span));
            }
          }
        }
      }
      if (!blk.finallyChain.empty()) {
        cancelIf.thenStmts.push_back(mkPropSetStmt(
            mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
            "coroFlags", kCoroFieldFlags, "u8", mkU32(kCoroFlagInFinally, blk.span), blk.span));
        for (size_t fi = blk.finallyChain.size(); fi-- > 0;) {
          auto finStmts = cloneSL(blk.finallyChain[fi].stmts);
          rewritePersistentVarsInStmts(finStmts, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
          for (auto &fs : finStmts) cancelIf.thenStmts.push_back(std::move(fs));
        }
      }
      for (const auto &sl : lv.slots) {
        if (sl.isRef) {
          cancelIf.thenStmts.push_back(mkPropSetStmt(
              mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
              sl.fieldName, sl.fieldIndex, sl.type, mkNull(blk.span), blk.span));
        }
      }
      cancelIf.thenStmts.push_back(mkPropSetStmt(
          mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
          "state", kCoroFieldState, "u16", mkU32(kCoroStateCancelled, blk.span), blk.span));
      cancelIf.thenStmts.push_back(mkReturn(rT == "void" ? mkBool(true, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
      ck.body.push_back(std::move(cancelIf));

      // Resume path: for `yield*` delegates, forward step to sub-coroutine and only advance
      // parent when sub-coroutine reaches terminal state (`>= 65533`).
      if (blk.isDelegate && !isVal && !blk.subCoroFnId.empty()) {
        auto dit = lv.delegateFieldByState.find(blk.stateId);
        auto sit = info.stepFnIdByCoroFnId.find(blk.subCoroFnId);
        int32_t dfIdx = -1;
        if (dit != lv.delegateFieldByState.end()) {
          for (const auto &sl : lv.slots) {
            if (sl.fieldName == dit->second) { dfIdx = sl.fieldIndex; break; }
          }
        }
        if (dfIdx >= 0 && sit != info.stepFnIdByCoroFnId.end()) {
          std::vector<std::unique_ptr<HirExpr>> sArgs;
          sArgs.push_back(mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                    dit->second, dfIdx, "unknown", blk.span));
          sArgs.push_back(mkLocal(inputParam, nT == "void" ? "u32" : nT, blk.span));
          sArgs.push_back(mkU32(kCoroActionResume, blk.span));
          std::string subResTy = blk.resumeVarType.empty() ? "unknown" : blk.resumeVarType;
          ck.body.push_back(mkVar("__coro_sub_res", subResTy, false,
                                  mkCall(sit->second, sit->second, subResTy, std::move(sArgs), blk.span),
                                  blk.span));
          auto subState = mkPropGet(
              mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                        dit->second, dfIdx, "unknown", blk.span),
              "", "state", kCoroFieldState, "u16", blk.span);
          HirStmt stillPending;
          stillPending.kind = "if";
          stillPending.cond = mkBin("<", "bool", mkConv("u32", "wrap", std::move(subState), blk.span),
                                    mkU32(kCoroStateCancelled, blk.span), blk.span);
          stillPending.thenStmts.push_back(mkPropSetStmt(
              mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
              "state", kCoroFieldState, "u16", mkU32(blk.stateId, blk.span), blk.span));
          stillPending.thenStmts.push_back(mkReturn(
              rT == "void" ? mkBool(false, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
          ck.body.push_back(std::move(stillPending));
          if (!blk.resumeVar.empty()) {
            auto vit = lv.varToFieldIndex.find(blk.resumeVar);
            if (vit != lv.varToFieldIndex.end()) {
              ck.body.push_back(mkPropSetStmt(
                  mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                  "__slot_" + std::to_string(vit->second), vit->second,
                  subResTy, mkLocal("__coro_sub_res", subResTy, blk.span), blk.span));
            }
          }
          ck.body.push_back(mkPropSetStmt(
              mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
              dit->second, dfIdx, "unknown", mkNull(blk.span), blk.span));
          ck.body.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
          disp.cases.push_back(std::move(ck));
          continue;
        }
      }
      // Standard resume path: deliver `input` to `resumeVar` if live, then jump to `resumeBlock`.
      if (!blk.resumeVar.empty()) {
        auto vit = lv.varToFieldIndex.find(blk.resumeVar);
        if (vit != lv.varToFieldIndex.end()) {
          ck.body.push_back(mkPropSetStmt(
              mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
              "__slot_" + std::to_string(vit->second), vit->second,
              blk.resumeVarType.empty() ? nT : blk.resumeVarType,
              mkLocal(inputParam, nT == "void" ? "u32" : nT, blk.span), blk.span));
        }
      }
      ck.body.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
      disp.cases.push_back(std::move(ck));
    }
    sb.push_back(std::move(disp));

    // Emit flattened CFG blocks with exact loop fuel ticks, dead RefSlot nulling, and env save.
    for (auto &blk : cfg.blocks) {
      sb.push_back(mkCoroLabel(blkLabel(blk.id), blk.span));
      if (blk.isLoopHeader) {
        HirStmt ft;
        ft.kind = "fuel_tick";
        ft.span = blk.span;
        sb.push_back(std::move(ft));
      }
      rewritePersistentVarsInStmts(blk.stmts, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
      for (auto &st : blk.stmts) {
        if (st.kind == "coro_clone_env") {
          st.kind = "coro_clone_env";
          sb.push_back(std::move(st));
          continue;
        }
        sb.push_back(std::move(st));
      }
      switch (blk.term) {
      case CoroTermKind::Goto:
        sb.push_back(mkCoroGoto(blkLabel(blk.targetBlock), blk.span));
        break;
      case CoroTermKind::CondBr: {
        rewritePersistentVarsInExpr(blk.cond, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        sb.push_back(mkCoroCondBr(std::move(blk.cond), blkLabel(blk.thenBlock), blkLabel(blk.elseBlock), blk.span));
        break;
      }
      case CoroTermKind::SwitchBr: {
        rewritePersistentVarsInExpr(blk.disc, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        HirStmt sw;
        sw.kind = "switch";
        sw.expr = std::move(blk.disc);
        sw.span = blk.span;
        for (auto &sc : blk.switchCases) {
          rewritePersistentVarsInExpr(sc.test, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
          HirSwitchCase nc;
          nc.test = std::move(sc.test);
          nc.span = sc.span;
          nc.body.push_back(mkCoroGoto(blkLabel(sc.targetBlock), sc.span));
          sw.cases.push_back(std::move(nc));
        }
        HirSwitchCase dc;
        dc.test = nullptr;
        dc.span = blk.span;
        dc.body.push_back(mkCoroGoto(blkLabel(blk.defaultBlock), blk.span));
        sw.cases.push_back(std::move(dc));
        sb.push_back(std::move(sw));
        break;
      }
      case CoroTermKind::Suspend: {
        rewritePersistentVarsInExpr(blk.waitExpr, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        if (blk.isDelegate && !isVal) {
          auto dit = lv.delegateFieldByState.find(blk.stateId);
          int32_t dfIdx = -1;
          if (dit != lv.delegateFieldByState.end()) {
            for (const auto &sl : lv.slots) {
              if (sl.fieldName == dit->second) { dfIdx = sl.fieldIndex; break; }
            }
          }
          if (dfIdx >= 0 && blk.waitExpr) {
            sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                       dit->second, dfIdx, "unknown", std::move(blk.waitExpr), blk.span));
          }
          sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                     "waitKind", kCoroFieldWaitKind, "u8", mkU32(kCoroWaitSubCoroDone, blk.span), blk.span));
        } else {
          emitWaitHeaderWrites(sb, blk.waitExpr.get(), frameParam, frameTypeName, lv.signalMaskFieldIdx, blk.span);
        }
        if (lv.hasOwnEnv && lv.ownEnvFieldIdx >= 0) {
          auto saveE = std::make_unique<HirExpr>();
          saveE->kind = "coro_env_save";
          saveE->type = kCoroEnvRefTypeName;
          saveE->span = blk.span;
          sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                     kCoroOwnEnvSlotName, lv.ownEnvFieldIdx, kCoroEnvRefTypeName,
                                     std::move(saveE), blk.span));
        }
        // GC liveness hygiene: null every RefSlot not live across suspend point `k`.
        if (blk.stateId < lv.deadRefFieldIndicesAtSuspend.size()) {
          for (int32_t deadIdx : lv.deadRefFieldIndicesAtSuspend[blk.stateId]) {
            sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                       "__dead_ref_" + std::to_string(deadIdx), deadIdx,
                                       "unknown", mkNull(blk.span), blk.span));
          }
        }
        uint8_t baseFlags = static_cast<uint8_t>(
            (lv.refSlotCount > 0 ? kCoroFlagHasRefSlots : 0) |
            (lv.hasSignalMask ? kCoroFlagHasSignalMask : 0));
        sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                   "coroFlags", kCoroFieldFlags, "u8", mkU32(baseFlags, blk.span), blk.span));
        sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                   "state", kCoroFieldState, "u16", mkU32(blk.stateId, blk.span), blk.span));
        sb.push_back(mkReturn(rT == "void" ? mkBool(false, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
        break;
      }
      case CoroTermKind::Return: {
        rewritePersistentVarsInExpr(blk.valueExpr, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        for (size_t fi = blk.finallyChain.size(); fi-- > 0;) {
          auto finStmts = cloneSL(blk.finallyChain[fi].stmts);
          rewritePersistentVarsInStmts(finStmts, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
          for (auto &fs : finStmts) sb.push_back(std::move(fs));
        }
        for (const auto &sl : lv.slots) {
          if (sl.isRef) {
            sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                       sl.fieldName, sl.fieldIndex, sl.type, mkNull(blk.span), blk.span));
          }
        }
        sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                   "state", kCoroFieldState, "u16", mkU32(kCoroStateCompleted, blk.span), blk.span));
        sb.push_back(mkReturn(rT == "void" ? mkBool(true, blk.span)
                                           : (blk.valueExpr ? std::move(blk.valueExpr) : mkDefaultVal(rT, blk.span)),
                              blk.span));
        break;
      }
      case CoroTermKind::Throw: {
        rewritePersistentVarsInExpr(blk.valueExpr, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        for (const auto &sl : lv.slots) {
          if (sl.isRef) {
            sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                       sl.fieldName, sl.fieldIndex, sl.type, mkNull(blk.span), blk.span));
          }
        }
        sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                   "state", kCoroFieldState, "u16", mkU32(kCoroStateFaulted, blk.span), blk.span));
        HirStmt ts;
        ts.kind = "throw";
        ts.expr = blk.valueExpr ? std::move(blk.valueExpr) : mkUndef(blk.span);
        ts.span = blk.span;
        sb.push_back(std::move(ts));
        break;
      }
      case CoroTermKind::None:
        sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                   "state", kCoroFieldState, "u16", mkU32(kCoroStateCompleted, blk.span), blk.span));
        sb.push_back(mkReturn(rT == "void" ? mkBool(true, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
        break;
      }
    }

    // Wrap Form A step body with `try/catch` only when a managed throw could escape across `yield`.
    if (cfg.hasTryAcrossYield && !isVal) {
      stepFn.directCalls.push_back(stepId); // self metadata intact
    }

    synthesizedFns.push_back(std::move(stepFn));

    // Step 5a-bis: Synthesize wrap-safe `__coro_tick_<name>(frame, currentTick, input)`.
    {
      const std::string tickId = "coro_tick:" + fn.id;
      const std::string tickName = "__coro_tick_" + sanitizeId(fn.name);
      HirFunction tickFn;
      tickFn.id = tickId;
      tickFn.name = tickName;
      tickFn.kind = "function";
      tickFn.modulePath = fn.modulePath;
      tickFn.returnType = stepRetTy;
      tickFn.span = sp;
      tickFn.params.push_back({frameParam, frameTypeName, false, false, -1, nullptr});
      tickFn.params.push_back({"__coro_tick", "u32", false, false, -1, nullptr});
      tickFn.params.push_back({inputParam, nT == "void" ? "u32" : nT, false, false, -1, nullptr});
      tickFn.directCalls.push_back(stepId);
      auto &tb = tickFn.body;
      auto stRead = [&]() {
        return mkConv("u32", "wrap",
                      mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                "state", kCoroFieldState, "u16", sp), sp);
      };
      tb.push_back(mkVar("__coro_st", "u32", false, stRead(), sp));
      {
        HirStmt g; g.kind = "if";
        g.cond = mkBin("===", "bool", mkLocal("__coro_st", "u32", sp), mkU32(kCoroStateRunning, sp), sp);
        g.thenStmts.push_back(mkCoroTrap(5, sp));
        tb.push_back(std::move(g));
      }
      {
        HirStmt g; g.kind = "if";
        g.cond = mkBin("===", "bool", mkLocal("__coro_st", "u32", sp), mkU32(kCoroStateFaulted, sp), sp);
        g.thenStmts.push_back(mkCoroTrap(13, sp));
        tb.push_back(std::move(g));
      }
      {
        HirStmt g; g.kind = "if";
        g.cond = mkBin(">=", "bool", mkLocal("__coro_st", "u32", sp), mkU32(kCoroStateCancelled, sp), sp);
        g.thenStmts.push_back(mkReturn(rT == "void" ? mkBool(true, sp) : mkDefaultVal(rT, sp), sp));
        tb.push_back(std::move(g));
      }
      // Wrap-safe two's-complement wake check when suspended (`st > 0`).
      tb.push_back(mkVar("__coro_ready", "bool", true, mkBool(true, sp), sp));
      {
        HirStmt susp; susp.kind = "if";
        susp.cond = mkBin(">", "bool", mkLocal("__coro_st", "u32", sp), mkU32(0, sp), sp);
        susp.thenStmts.push_back(mkVar("__coro_wk", "u32", false,
            mkConv("u32", "wrap", mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                            "waitKind", kCoroFieldWaitKind, "u8", sp), sp), sp));
        susp.thenStmts.push_back(mkVar("__coro_wp", "u32", false,
            mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                      "wakeParam", kCoroFieldWakeParam, "u32", sp), sp));
        auto diffI32 = mkConv("i32", "reinterpret",
            mkBin("-", "u32", mkLocal("__coro_wp", "u32", sp), mkLocal("__coro_tick", "u32", sp), sp), sp);
        auto tickReady = mkBin("<=", "bool", std::move(diffI32), mkI32(0, sp), sp);
        HirStmt byTick; byTick.kind = "if";
        byTick.cond = mkBin("<=", "bool", mkLocal("__coro_wk", "u32", sp), mkU32(kCoroWaitFixedSec, sp), sp);
        byTick.thenStmts.push_back(mkAssign("__coro_ready", "bool", cloneE(tickReady.get()), sp));
        if (nT == "u32" || nT == "i32") {
          auto inU32 = (nT == "u32") ? mkLocal(inputParam, "u32", sp)
                                     : mkConv("u32", "reinterpret", mkLocal(inputParam, "i32", sp), sp);
          HirStmt bySig; bySig.kind = "if";
          bySig.cond = mkBin("===", "bool", mkLocal("__coro_wk", "u32", sp), mkU32(kCoroWaitSignal, sp), sp);
          bySig.thenStmts.push_back(mkAssign("__coro_ready", "bool",
              mkBin("===", "bool", cloneE(inU32.get()), mkLocal("__coro_wp", "u32", sp), sp), sp));
          if (lv.hasSignalMask && lv.signalMaskFieldIdx >= 0) {
            HirStmt byBoth; byBoth.kind = "if";
            byBoth.cond = mkBin("===", "bool", mkLocal("__coro_wk", "u32", sp), mkU32(kCoroWaitTicksOrSignal, sp), sp);
            auto maskRead = mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                      kCoroSignalMaskSlotName, lv.signalMaskFieldIdx, "u32", sp);
            auto sigHit = mkBin("!==", "bool", mkBin("&", "u32", std::move(inU32), std::move(maskRead), sp),
                                mkU32(0, sp), sp);
            byBoth.thenStmts.push_back(mkAssign("__coro_ready", "bool",
                mkBin("||", "bool", std::move(tickReady), std::move(sigHit), sp), sp));
            bySig.elseStmts.push_back(std::move(byBoth));
          }
          byTick.elseStmts.push_back(std::move(bySig));
        }
        susp.thenStmts.push_back(std::move(byTick));
        tb.push_back(std::move(susp));
      }
      {
        HirStmt notR; notR.kind = "if";
        auto neg = std::make_unique<HirExpr>();
        neg->kind = "unary"; neg->op = "!"; neg->type = "bool";
        neg->left = mkLocal("__coro_ready", "bool", sp); neg->span = sp;
        notR.cond = std::move(neg);
        notR.thenStmts.push_back(mkReturn(rT == "void" ? mkBool(false, sp) : mkDefaultVal(rT, sp), sp));
        tb.push_back(std::move(notR));
      }
      std::vector<std::unique_ptr<HirExpr>> cArgs;
      cArgs.push_back(mkLocal(frameParam, frameTypeName, sp));
      cArgs.push_back(mkLocal(inputParam, nT == "void" ? "u32" : nT, sp));
      cArgs.push_back(mkU32(kCoroActionResume, sp));
      tb.push_back(mkVar("__coro_out", stepRetTy, false,
                         mkCall(stepId, stepId, stepRetTy, std::move(cArgs), sp), sp));
      // Convert relative wait ticks into wrap-safe target `wake_tick = currentTick + max(1, ticks)`.
      {
        HirStmt upd; upd.kind = "if";
        upd.cond = mkBin("<", "bool", stRead(), mkU32(kCoroStateCancelled, sp), sp);
        upd.thenStmts.push_back(mkVar("__coro_nwk", "u32", false,
            mkConv("u32", "wrap", mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                            "waitKind", kCoroFieldWaitKind, "u8", sp), sp), sp));
        auto isTickWait = mkBin("||", "bool",
            mkBin("<=", "bool", mkLocal("__coro_nwk", "u32", sp), mkU32(kCoroWaitFixedSec, sp), sp),
            mkBin("===", "bool", mkLocal("__coro_nwk", "u32", sp), mkU32(kCoroWaitTicksOrSignal, sp), sp), sp);
        HirStmt wSet; wSet.kind = "if"; wSet.cond = std::move(isTickWait);
        wSet.thenStmts.push_back(mkVar("__coro_dur", "u32", true,
            mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                      "wakeParam", kCoroFieldWakeParam, "u32", sp), sp));
        HirStmt zFix; zFix.kind = "if";
        zFix.cond = mkBin("===", "bool", mkLocal("__coro_dur", "u32", sp), mkU32(0, sp), sp);
        zFix.thenStmts.push_back(mkAssign("__coro_dur", "u32", mkU32(1, sp), sp));
        wSet.thenStmts.push_back(std::move(zFix));
        wSet.thenStmts.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
            "wakeParam", kCoroFieldWakeParam, "u32",
            mkBin("+", "u32", mkLocal("__coro_tick", "u32", sp), mkLocal("__coro_dur", "u32", sp), sp), sp));
        upd.thenStmts.push_back(std::move(wSet));
        tb.push_back(std::move(upd));
      }
      tb.push_back(mkReturn(mkLocal("__coro_out", stepRetTy, sp), sp));
      synthesizedFns.push_back(std::move(tickFn));
    }

    // Step 5b: Rewrite original coroutine factory function `fn` into zero-body-exec frame constructor!
    fn.isGenerator = false;
    fn.returnType = frameTypeName;
    fn.body.clear();
    const std::string fVar = "__coro_new_frame";
    auto allocFrame = std::make_unique<HirExpr>();
    allocFrame->kind = "new";
    allocFrame->type = frameTypeName;
    allocFrame->ownerType = frameTypeName;
    allocFrame->span = sp;
    fn.body.push_back(mkVar(fVar, frameTypeName, false, std::move(allocFrame), sp));
    uint8_t initFlags = static_cast<uint8_t>(
        (lv.refSlotCount > 0 ? kCoroFlagHasRefSlots : 0) |
        (lv.hasSignalMask ? kCoroFlagHasSignalMask : 0));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "state", kCoroFieldState, "u16", mkU32(kCoroStateCreated, sp), sp));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "waitKind", kCoroFieldWaitKind, "u8", mkU32(kCoroWaitNextTick, sp), sp));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "coroFlags", kCoroFieldFlags, "u8", mkU32(initFlags, sp), sp));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "wakeParam", kCoroFieldWakeParam, "u32", mkU32(0, sp), sp));
    if (lv.hasOwnEnv && lv.ownEnvFieldIdx >= 0) {
      auto saveE = std::make_unique<HirExpr>();
      saveE->kind = "coro_env_save";
      saveE->type = kCoroEnvRefTypeName;
      saveE->span = sp;
      fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                      kCoroOwnEnvSlotName, lv.ownEnvFieldIdx, kCoroEnvRefTypeName,
                                      std::move(saveE), sp));
    }
    for (const auto &p : fn.params) {
      if (p.captured) continue;
      auto pit = lv.varToFieldIndex.find(p.name);
      if (pit != lv.varToFieldIndex.end()) {
        fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                        "__slot_" + std::to_string(pit->second), pit->second,
                                        p.type, mkLocal(p.name, p.type, p.span), p.span));
      }
    }
    fn.body.push_back(mkReturn(mkLocal(fVar, frameTypeName, sp), sp));
    fn.directCalls.clear();
    return true;
  }
};

} // namespace

bool lowerCoroutinesInProgram(HirProgram &prog, VerifiedEffects &effects,
                              CoroModuleInfo &outInfo, std::string &errorOut) {
  outInfo = CoroModuleInfo{};
  if (!programHasCoroutines(prog)) return true;

  ensureHelperTypes(prog);
  CoroLowerState st{prog, outInfo};
  for (const auto &td : prog.types) {
    if (td.numericTypeId >= st.nextTypeId) st.nextTypeId = td.numericTypeId + 1;
  }

  // Topologically order Form B coroutines (callee before caller) so inline delegate subframes know child size.
  std::vector<size_t> formB, formA;
  std::set<std::string> formBSet;
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    if (!isCoroutineFn(prog.functions[i])) continue;
    if (isValueCoroutineFn(prog.functions[i])) formBSet.insert(prog.functions[i].id);
    else formA.push_back(i);
  }
  std::set<std::string> visitedB;
  std::function<void(size_t)> topoB = [&](size_t idx) {
    const auto &fn = prog.functions[idx];
    if (!visitedB.insert(fn.id).second) return;
    std::function<void(const HirExpr *)> scanE = [&](const HirExpr *e) {
      if (!e) return;
      if (e->kind == "yield" && e->delegate && e->left && e->left->kind == "call" &&
          formBSet.count(e->left->target)) {
        auto it = prog.fnIndexById.find(e->left->target);
        if (it != prog.fnIndexById.end()) topoB(it->second);
      }
      scanE(e->left.get()); scanE(e->right.get()); scanE(e->cond.get());
      scanE(e->thenExpr.get()); scanE(e->elseExpr.get()); scanE(e->receiver.get());
      for (const auto &a : e->args) scanE(a.get());
      for (const auto &p : e->props) scanE(p.value.get());
    };
    std::function<void(const HirStmt &)> scanS = [&](const HirStmt &s) {
      scanE(s.expr.get()); scanE(s.cond.get()); scanE(s.update.get());
      if (s.init) scanS(*s.init);
      for (const auto &x : s.thenStmts) scanS(x);
      for (const auto &x : s.elseStmts) scanS(x);
      for (const auto &x : s.body) scanS(x);
      for (const auto &c : s.cases) { scanE(c.test.get()); for (const auto &x : c.body) scanS(x); }
      for (const auto &x : s.catchBody) scanS(x);
      for (const auto &x : s.finallyBody) scanS(x);
    };
    for (const auto &s : fn.body) scanS(s);
    formB.push_back(idx);
  };
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    if (isCoroutineFn(prog.functions[i]) && isValueCoroutineFn(prog.functions[i])) topoB(i);
  }
  for (size_t idx : formB) {
    if (!st.lowerOneCoroutine(prog.functions[idx], errorOut)) return false;
  }
  for (size_t idx : formA) {
    if (!st.lowerOneCoroutine(prog.functions[idx], errorOut)) return false;
  }

  st.buildDynDispatcher();

  for (auto &td : st.synthesizedTypes) prog.types.push_back(std::move(td));
  for (auto &fn : st.synthesizedFns) {
    effects.transitiveEffectsByFn[fn.id] = {};
    prog.functions.push_back(std::move(fn));
  }
  prog.buildIndexes();

  // Rewrite call sites across all non-step functions.
  for (auto &fn : prog.functions) {
    if (outInfo.stepFnIds.count(fn.id) || fn.id == outInfo.dynStepFnId ||
        fn.id.rfind("coro_tick:", 0) == 0) continue;
    std::map<std::string, std::string> coroVarTargets;
    std::map<std::string, CoroLowerState::StepVarInfo> stepVars;
    st.rewriteCallSitesInStmts(fn.body, coroVarTargets, stepVars);
  }

  // Sort reflection table canonically by `stepFnId` (matching `pkg-tmeta-coroutines.zig`).
  std::sort(outInfo.coroutines.begin(), outInfo.coroutines.end(),
            [](const CoroReflectionMeta &a, const CoroReflectionMeta &b) {
              return a.stepFnId < b.stepFnId;
            });
  outInfo.byFnId.clear();
  outInfo.byStepFnId.clear();
  for (size_t i = 0; i < outInfo.coroutines.size(); ++i) {
    outInfo.byFnId[outInfo.coroutines[i].fnId] = i;
    outInfo.byStepFnId[outInfo.coroutines[i].stepFnId] = i;
  }
  return true;
}

} // namespace tsfg::unified
