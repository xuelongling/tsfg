// SPDX-License-Identifier: MIT
#include "coro-lower-calls.h"
#include "coro-lower-cfg.h"
#include <functional>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified::coro_detail {

namespace {

std::unique_ptr<HirExpr> mkEmptyFloat32(const HirSpan &sp) {
  auto f = std::make_unique<HirExpr>();
  f->kind = "float_lit";
  f->type = "f32";
  f->floatVal = "0.0";
  f->span = sp;
  return f;
}

std::unique_ptr<HirExpr> rewriteWaitExpr(std::unique_ptr<HirExpr> e) {
  const HirSpan sp = e->span;
  auto yw = std::make_unique<HirExpr>();
  yw->kind = "object_lit";
  yw->type = "YieldWait";
  yw->span = sp;
  uint8_t k = kCoroWaitNextTick;
  std::unique_ptr<HirExpr> u = mkU32(0, sp), f = mkEmptyFloat32(sp);
  if (e->target == "builtin:waitTicks" && !e->args.empty()) {
    k = kCoroWaitTicks;
    u = std::move(e->args[0]);
  } else if (e->target == "builtin:waitFixedSeconds" && !e->args.empty()) {
    k = kCoroWaitFixedSec;
    f = std::move(e->args[0]);
  } else if (e->target == "builtin:waitSignal" && !e->args.empty()) {
    k = kCoroWaitSignal;
    u = std::move(e->args[0]);
  } else if (e->target == "builtin:waitTicksOrSignal") {
    k = kCoroWaitTicksOrSignal;
    if (e->args.size() >= 1) u = std::move(e->args[0]);
    if (e->args.size() >= 2) f = mkBitcast("coro_bitcast_u32_f32", "f32", std::move(e->args[1]), sp);
  }
  yw->props.push_back({"kind", mkU32(k, sp), false});
  yw->props.push_back({"argU32", std::move(u), false});
  yw->props.push_back({"argF32", std::move(f), false});
  return yw;
}

void collectTplLocalNamesStmt(const HirStmt &s, std::set<std::string> &names);

void collectTplLocalNames(const std::vector<HirStmt> &stmts, std::set<std::string> &names) {
  for (const auto &s : stmts) collectTplLocalNamesStmt(s, names);
}

void collectTplLocalNamesStmt(const HirStmt &s, std::set<std::string> &names) {
  if (s.kind == "var" && !s.name.empty()) names.insert(s.name);
  if (s.init) collectTplLocalNamesStmt(*s.init, names);
  collectTplLocalNames(s.thenStmts, names);
  collectTplLocalNames(s.elseStmts, names);
  collectTplLocalNames(s.body, names);
  for (const auto &c : s.cases) collectTplLocalNames(c.body, names);
  collectTplLocalNames(s.catchBody, names);
  collectTplLocalNames(s.finallyBody, names);
}

void rewriteTplExpr(std::unique_ptr<HirExpr> &e,
                    const FormBInlineTemplate &tpl,
                    const std::string &prefix,
                    const std::set<std::string> &localNames,
                    const CoroFieldGetFn &mkFieldGet,
                    const CoroFieldSetFn &mkFieldSet) {
  if (!e) return;
  const HirSpan sp = e->span;
  if (e->kind == "prop_get" && e->receiver && e->receiver->kind == "local" &&
      e->receiver->name == tpl.frameParam) {
    e = mkFieldGet(e->fieldIndex, e->type, sp);
    return;
  }
  if (e->kind == "prop_set" && e->receiver && e->receiver->kind == "local" &&
      e->receiver->name == tpl.frameParam) {
    rewriteTplExpr(e->right, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
    HirStmt st = mkFieldSet(e->fieldIndex, e->type, std::move(e->right), sp);
    if (st.expr) e = std::move(st.expr);
    return;
  }
  if (e->kind == "local" && localNames.count(e->name)) {
    e->name = prefix + e->name;
    return;
  }
  if (e->kind == "assign" && e->left && e->left->kind == "local" &&
      localNames.count(e->left->name)) {
    e->left->name = prefix + e->left->name;
    rewriteTplExpr(e->right, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
    return;
  }
  rewriteTplExpr(e->left, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
  rewriteTplExpr(e->right, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
  rewriteTplExpr(e->cond, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
  rewriteTplExpr(e->thenExpr, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
  rewriteTplExpr(e->elseExpr, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
  rewriteTplExpr(e->receiver, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
  for (auto &a : e->args) rewriteTplExpr(a, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
  for (auto &p : e->props) rewriteTplExpr(p.value, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
}

void rewriteTplStmts(std::vector<HirStmt> &stmts,
                     const FormBInlineTemplate &tpl,
                     const std::string &prefix,
                     const std::string &retVar,
                     const std::set<std::string> &localNames,
                     const CoroFieldGetFn &mkFieldGet,
                     const CoroFieldSetFn &mkFieldSet) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size());
  for (auto &s : stmts) {
    const HirSpan sp = s.span;
    if (s.kind == "coro_label") {
      s.label = prefix + s.label;
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "coro_goto") {
      s.label = prefix + s.label;
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "coro_cond_br") {
      rewriteTplExpr(s.cond, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
      s.label = prefix + s.label;
      s.name = prefix + s.name;
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "return") {
      if (s.expr) {
        rewriteTplExpr(s.expr, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
        out.push_back(mkAssign(retVar, tpl.retType, std::move(s.expr), sp));
      } else {
        out.push_back(mkAssign(retVar, tpl.retType,
                               tpl.isVoidRet ? mkBool(true, sp) : mkDefaultVal(tpl.retType, sp), sp));
      }
      out.push_back(mkCoroGoto(prefix + "exit", sp));
      continue;
    }
    if (s.kind == "expr" && s.expr && s.expr->kind == "prop_set" &&
        s.expr->receiver && s.expr->receiver->kind == "local" &&
        s.expr->receiver->name == tpl.frameParam) {
      rewriteTplExpr(s.expr->right, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
      out.push_back(mkFieldSet(s.expr->fieldIndex, s.expr->type, std::move(s.expr->right), sp));
      continue;
    }
    if (s.kind == "var" && localNames.count(s.name)) {
      s.name = prefix + s.name;
    }
    rewriteTplExpr(s.expr, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
    rewriteTplExpr(s.cond, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
    rewriteTplExpr(s.update, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
    if (s.init) {
      std::vector<HirStmt> tmp;
      tmp.push_back(std::move(*s.init));
      rewriteTplStmts(tmp, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);
      if (!tmp.empty()) *s.init = std::move(tmp[0]);
    }
    rewriteTplStmts(s.thenStmts, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);
    rewriteTplStmts(s.elseStmts, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);
    rewriteTplStmts(s.body, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);
    for (auto &c : s.cases) {
      rewriteTplExpr(c.test, tpl, prefix, localNames, mkFieldGet, mkFieldSet);
      rewriteTplStmts(c.body, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);
    }
    rewriteTplStmts(s.catchBody, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);
    rewriteTplStmts(s.finallyBody, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

bool isStepMethodExpr(const HirExpr *e, std::string &outOp, std::string &outOwnerCoroTy) {
  if (!e) return false;
  if (e->kind == "method_call" && (e->op == "stepRaw" || e->op == "tickIfReady")) {
    std::string ot = stripNullish(e->ownerType);
    if (llvm::StringRef(ot).starts_with("Coroutine<")) {
      outOp = e->op;
      outOwnerCoroTy = std::move(ot);
      return true;
    }
  }
  if (e->kind == "call" && e->target == "builtin:stepCoro" && !e->args.empty() && e->args[0]) {
    outOp = "stepCoro";
    outOwnerCoroTy = stripNullish(e->args[0]->type);
    return true;
  }
  return false;
}

bool isCoroutinePropAccess(const HirExpr *e) {
  return e && e->kind == "prop_get" &&
         llvm::StringRef(stripNullish(e->ownerType)).starts_with("Coroutine<") &&
         (e->name == "state" || e->name == "isDone");
}

bool isAllowedFormBUse(const HirExpr *parent, const HirExpr *child, const std::string &varName) {
  if (!child || child->kind != "local" || child->name != varName) return true;
  if (!parent) return false;
  if (parent->kind == "prop_get" && parent->receiver.get() == child &&
      llvm::StringRef(stripNullish(parent->ownerType)).starts_with("Coroutine<") &&
      (parent->name == "state" || parent->name == "isDone")) {
    return true;
  }
  if (parent->kind == "method_call" && parent->receiver.get() == child &&
      llvm::StringRef(stripNullish(parent->ownerType)).starts_with("Coroutine<") &&
      (parent->op == "stepRaw" || parent->op == "tickIfReady" || parent->op == "cancel")) {
    return true;
  }
  if (parent->kind == "call" && parent->target == "builtin:stepCoro" &&
      !parent->args.empty() && parent->args[0].get() == child) {
    return true;
  }
  return false;
}

bool checkFormBEscapesExpr(const HirExpr *e, const HirExpr *parent, const std::string &varName) {
  if (!e) return false;
  if (e->kind == "local" && e->name == varName) {
    return !isAllowedFormBUse(parent, e, varName);
  }
  if (e->kind == "env_var" && e->name == varName) return true;
  if (checkFormBEscapesExpr(e->left.get(), e, varName)) return true;
  if (checkFormBEscapesExpr(e->right.get(), e, varName)) return true;
  if (checkFormBEscapesExpr(e->cond.get(), e, varName)) return true;
  if (checkFormBEscapesExpr(e->thenExpr.get(), e, varName)) return true;
  if (checkFormBEscapesExpr(e->elseExpr.get(), e, varName)) return true;
  if (checkFormBEscapesExpr(e->receiver.get(), e, varName)) return true;
  for (const auto &a : e->args) if (checkFormBEscapesExpr(a.get(), e, varName)) return true;
  for (const auto &p : e->props) if (checkFormBEscapesExpr(p.value.get(), e, varName)) return true;
  return false;
}

bool checkFormBEscapesStmt(const HirStmt &s, const std::string &varName, uint32_t &declCount) {
  if (s.kind == "var" && s.name == varName) ++declCount;
  if (s.kind == "try" && s.hasCatch && s.catchVar == varName) return true;
  if (checkFormBEscapesExpr(s.expr.get(), nullptr, varName)) return true;
  if (checkFormBEscapesExpr(s.cond.get(), nullptr, varName)) return true;
  if (checkFormBEscapesExpr(s.update.get(), nullptr, varName)) return true;
  if (s.init && checkFormBEscapesStmt(*s.init, varName, declCount)) return true;
  for (const auto &x : s.thenStmts) if (checkFormBEscapesStmt(x, varName, declCount)) return true;
  for (const auto &x : s.elseStmts) if (checkFormBEscapesStmt(x, varName, declCount)) return true;
  for (const auto &x : s.body) if (checkFormBEscapesStmt(x, varName, declCount)) return true;
  for (const auto &c : s.cases) {
    if (checkFormBEscapesExpr(c.test.get(), nullptr, varName)) return true;
    for (const auto &x : c.body) if (checkFormBEscapesStmt(x, varName, declCount)) return true;
  }
  for (const auto &x : s.catchBody) if (checkFormBEscapesStmt(x, varName, declCount)) return true;
  for (const auto &x : s.finallyBody) if (checkFormBEscapesStmt(x, varName, declCount)) return true;
  return false;
}

void findScalarFormBCandidatesStmt(const HirStmt &s,
                                   const std::map<std::string, FormBInlineTemplate> &templates,
                                   std::map<std::string, std::string> &candidates);

void findScalarFormBCandidates(const std::vector<HirStmt> &stmts,
                               const std::map<std::string, FormBInlineTemplate> &templates,
                               std::map<std::string, std::string> &candidates) {
  for (const auto &s : stmts) findScalarFormBCandidatesStmt(s, templates, candidates);
}

void findScalarFormBCandidatesStmt(const HirStmt &s,
                                   const std::map<std::string, FormBInlineTemplate> &templates,
                                   std::map<std::string, std::string> &candidates) {
  if (s.kind == "var" && !s.mutableVar && !s.captured && s.envSlot < 0 && !s.name.empty() &&
      s.expr && s.expr->kind == "call" && templates.count(s.expr->target)) {
    candidates[s.name] = s.expr->target;
  }
  if (s.init) findScalarFormBCandidatesStmt(*s.init, templates, candidates);
  findScalarFormBCandidates(s.thenStmts, templates, candidates);
  findScalarFormBCandidates(s.elseStmts, templates, candidates);
  findScalarFormBCandidates(s.body, templates, candidates);
  for (const auto &c : s.cases) findScalarFormBCandidates(c.body, templates, candidates);
  findScalarFormBCandidates(s.catchBody, templates, candidates);
  findScalarFormBCandidates(s.finallyBody, templates, candidates);
}

struct ScalarFormBVar {
  const FormBInlineTemplate *tpl = nullptr;
  std::string varPrefix;

  std::string fieldLocal(int32_t fieldIdx) const {
    return varPrefix + std::to_string(fieldIdx);
  }
  std::string fieldType(int32_t fieldIdx) const {
    for (const auto &f : tpl->fields) {
      if (f.index == fieldIdx) return f.type;
    }
    return "u32";
  }
  CoroFieldGetFn getter() const {
    return [this](int32_t fIdx, const std::string &fTy, const HirSpan &sp) {
      return mkLocal(fieldLocal(fIdx), fTy.empty() ? fieldType(fIdx) : fTy, sp);
    };
  }
  CoroFieldSetFn setter() const {
    return [this](int32_t fIdx, const std::string &fTy, std::unique_ptr<HirExpr> val, const HirSpan &sp) {
      return mkAssign(fieldLocal(fIdx), fTy.empty() ? fieldType(fIdx) : fTy, std::move(val), sp);
    };
  }
};

struct StepVarInfo {
  bool isScalarFormB = false;
  std::string coroVar;
  std::string frameTypeName;
  ScalarFormBVar scalarB;
  std::string retTy;
  std::string doneVar;
};

struct CallSiteRewriter {
  HirProgram &prog;
  CoroModuleInfo &info;
  const std::map<std::string, FormBInlineTemplate> &formBTemplates;
  std::map<std::string, std::string> nonEscapingFormBTargets;
  std::map<std::string, ScalarFormBVar> scalarFormBVars;
  std::map<std::string, std::string> coroVarTargets;
  uint32_t tmpSeq = 0;

  std::string resolveTargetStepFn(const HirExpr *recv) const {
    if (recv && recv->kind == "local") {
      auto it = coroVarTargets.find(recv->name);
      if (it != coroVarTargets.end()) {
        auto sit = info.stepFnIdByCoroFnId.find(it->second);
        if (sit != info.stepFnIdByCoroFnId.end()) return sit->second;
      }
    }
    if (info.coroutines.size() == 1) return info.coroutines[0].stepFnId;
    return info.dynStepFnId;
  }

  std::string resolveRecvFrameType(const HirExpr *recv, const std::string &stepId) const {
    if (stepId.rfind("coro_step:", 0) == 0) {
      auto sit = info.byStepFnId.find(stepId);
      if (sit != info.byStepFnId.end()) return info.coroutines[sit->second].frameTypeName;
    }
    if (recv && recv->kind == "local") {
      auto it = coroVarTargets.find(recv->name);
      if (it != coroVarTargets.end()) {
        auto fit = info.byFnId.find(it->second);
        if (fit != info.byFnId.end()) return info.coroutines[fit->second].frameTypeName;
      }
    }
    if (info.coroutines.size() == 1) return info.coroutines[0].frameTypeName;
    return "unknown";
  }

  std::unique_ptr<HirExpr> mkStateRead(const StepVarInfo &si, const HirSpan &sp) const {
    if (si.isScalarFormB) {
      return si.scalarB.getter()(kCoroFieldState, "u16", sp);
    }
    return mkPropGet(mkLocal(si.coroVar, si.frameTypeName, sp), si.frameTypeName,
                     "state", kCoroFieldState, "u16", sp);
  }

  std::unique_ptr<HirExpr> mkWaitKindRead(const StepVarInfo &si, const HirSpan &sp) const {
    if (si.isScalarFormB) {
      return si.scalarB.getter()(kCoroFieldWaitKind, "u8", sp);
    }
    return mkPropGet(mkLocal(si.coroVar, si.frameTypeName, sp), si.frameTypeName,
                     "waitKind", kCoroFieldWaitKind, "u8", sp);
  }

  std::unique_ptr<HirExpr> mkWakeParamRead(const StepVarInfo &si, const HirSpan &sp) const {
    if (si.isScalarFormB) {
      return si.scalarB.getter()(kCoroFieldWakeParam, "u32", sp);
    }
    return mkPropGet(mkLocal(si.coroVar, si.frameTypeName, sp), si.frameTypeName,
                     "wakeParam", kCoroFieldWakeParam, "u32", sp);
  }

  std::unique_ptr<HirExpr> mkDoneExpr(const StepVarInfo &si, const HirSpan &sp) const {
    return mkBin(">=", "bool", mkConv("u32", "wrap", mkStateRead(si, sp), sp),
                 mkU32(kCoroStateCancelled, sp), sp);
  }

  // Lower a step expression (`stepRaw`, `tickIfReady`, `stepCoro`) into `preStmts`,
  // returning metadata describing the receiver and result temp variable.
  StepVarInfo lowerStepCallToPreStmts(std::unique_ptr<HirExpr> stepE,
                                      const std::string &stepOp,
                                      const std::string &ownerCoroTy,
                                      const std::string &explicitRetVar,
                                      bool declareRetVar,
                                      const std::map<std::string, StepVarInfo> &stepVars,
                                      std::vector<HirStmt> &preStmts) {
    const HirSpan sp = stepE->span;
    std::string yT, rT, nT;
    parseCoroTypeArgs(ownerCoroTy, yT, rT, nT);
    const std::string stepRetTy = (rT == "void") ? "bool" : (rT.empty() ? "unknown" : rT);
    const std::string inTy = (nT == "void" || nT.empty()) ? "u32" : nT;

    std::unique_ptr<HirExpr> recvE;
    std::unique_ptr<HirExpr> tickE;
    std::unique_ptr<HirExpr> inputE;
    if (stepOp == "stepRaw") {
      recvE = std::move(stepE->receiver);
      inputE = !stepE->args.empty() ? std::move(stepE->args[0]) : mkDefaultVal(inTy, sp);
    } else if (stepOp == "tickIfReady") {
      recvE = std::move(stepE->receiver);
      tickE = !stepE->args.empty() ? std::move(stepE->args[0]) : mkU32(0, sp);
      inputE = stepE->args.size() >= 2 ? std::move(stepE->args[1]) : mkDefaultVal(inTy, sp);
    } else {
      recvE = std::move(stepE->args[0]);
      tickE = stepE->args.size() >= 2 ? std::move(stepE->args[1]) : mkU32(0, sp);
      inputE = stepE->args.size() >= 3 ? std::move(stepE->args[2]) : mkDefaultVal(inTy, sp);
    }
    rewriteExpr(tickE, stepVars, preStmts);
    rewriteExpr(inputE, stepVars, preStmts);

    const std::string retName = explicitRetVar.empty()
                                    ? ("__coro_sret_" + std::to_string(tmpSeq++))
                                    : explicitRetVar;
    StepVarInfo outInfo;
    outInfo.retTy = stepRetTy;

    // Scalarized zero-GC Form B path!
    if (recvE && recvE->kind == "local") {
      auto sit = scalarFormBVars.find(recvE->name);
      if (sit != scalarFormBVars.end()) {
        std::string pfx = "__cb" + std::to_string(tmpSeq++) + "_";
        if (declareRetVar) {
          preStmts.push_back(mkVar(retName, stepRetTy, true, mkDefaultVal(stepRetTy, sp), sp));
        }
        if (stepOp == "stepRaw") {
          emitInlineFormBStep(*sit->second.tpl, pfx, retName, /*declareRetVar=*/false,
                              sit->second.getter(), sit->second.setter(),
                              std::move(inputE), kCoroActionResume, sp, preStmts);
        } else {
          emitInlineFormBTick(*sit->second.tpl, pfx, retName,
                              sit->second.getter(), sit->second.setter(),
                              std::move(tickE), std::move(inputE), sp, preStmts);
        }
        outInfo.isScalarFormB = true;
        outInfo.scalarB = sit->second;
        outInfo.doneVar = "__coro_done_" + std::to_string(tmpSeq++);
        return outInfo;
      }
    }

    // Managed Form A / escaping Form B path: pin non-local receivers once (left-to-right semantics).
    rewriteExpr(recvE, stepVars, preStmts);
    std::string stepId = resolveTargetStepFn(recvE.get());
    std::string frameTy = resolveRecvFrameType(recvE.get(), stepId);
    std::string recvVarName;
    if (recvE && recvE->kind == "local") {
      recvVarName = recvE->name;
    } else {
      recvVarName = "__coro_recv_" + std::to_string(tmpSeq++);
      preStmts.push_back(mkVar(recvVarName, frameTy, false, std::move(recvE), sp));
    }
    std::unique_ptr<HirExpr> callE;
    if (stepOp == "stepRaw") {
      std::vector<std::unique_ptr<HirExpr>> cArgs;
      cArgs.push_back(mkLocal(recvVarName, frameTy, sp));
      cArgs.push_back(std::move(inputE));
      cArgs.push_back(mkU32(kCoroActionResume, sp));
      callE = mkCall(stepId, stepId, stepRetTy, std::move(cArgs), sp);
    } else {
      std::string tickId = (stepId.rfind("coro_step:", 0) == 0)
                               ? ("coro_tick:" + stepId.substr(10))
                               : info.dynStepFnId;
      std::vector<std::unique_ptr<HirExpr>> cArgs;
      cArgs.push_back(mkLocal(recvVarName, frameTy, sp));
      if (tickId.rfind("coro_tick:", 0) == 0) {
        cArgs.push_back(std::move(tickE));
        cArgs.push_back(std::move(inputE));
      } else {
        cArgs.push_back(std::move(inputE));
        cArgs.push_back(mkU32(kCoroActionResume, sp));
      }
      callE = mkCall(tickId, tickId, stepRetTy, std::move(cArgs), sp);
    }
    if (declareRetVar) {
      preStmts.push_back(mkVar(retName, stepRetTy, true, std::move(callE), sp));
    } else {
      preStmts.push_back(mkAssign(retName, stepRetTy, std::move(callE), sp));
    }
    outInfo.coroVar = recvVarName;
    outInfo.frameTypeName = frameTy;
    outInfo.doneVar = "__coro_done_" + std::to_string(tmpSeq++);
    return outInfo;
  }

  void rewriteExpr(std::unique_ptr<HirExpr> &e,
                   const std::map<std::string, StepVarInfo> &stepVars,
                   std::vector<HirStmt> &preStmts) {
    if (!e) return;
    const HirSpan sp = e->span;

    // 1. Unwrap `CoroStep<Y, R>` property accesses on a bound `stepVar` (`s.done`, `s.returned`, `s.yielded.*`).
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
        if (e->name == "kind") { e = mkWaitKindRead(sit->second, sp); return; }
        if (e->name == "argU32") { e = mkWakeParamRead(sit->second, sp); return; }
        if (e->name == "argF32") { e = mkEmptyFloat32(sp); return; }
      }
    }

    // 2. Unwrap chained `CoroStep<Y, R>` accesses directly on a step call (`c.stepRaw().returned`, etc.)!
    if (e->kind == "prop_get" && e->receiver) {
      std::string sOp, sOwner;
      if ((e->name == "returned" || e->name == "done") &&
          isStepMethodExpr(e->receiver.get(), sOp, sOwner)) {
        std::string retTmp = "__coro_sret_" + std::to_string(tmpSeq++);
        StepVarInfo si = lowerStepCallToPreStmts(std::move(e->receiver), sOp, sOwner,
                                                 retTmp, true, stepVars, preStmts);
        e = (e->name == "returned") ? mkLocal(retTmp, si.retTy, sp) : mkDoneExpr(si, sp);
        return;
      }
      if (e->receiver->kind == "prop_get" && e->receiver->name == "yielded" &&
          e->receiver->receiver && isStepMethodExpr(e->receiver->receiver.get(), sOp, sOwner)) {
        std::string retTmp = "__coro_sret_" + std::to_string(tmpSeq++);
        StepVarInfo si = lowerStepCallToPreStmts(std::move(e->receiver->receiver), sOp, sOwner,
                                                 retTmp, true, stepVars, preStmts);
        if (e->name == "kind") { e = mkWaitKindRead(si, sp); return; }
        if (e->name == "argU32") { e = mkWakeParamRead(si, sp); return; }
        e = mkEmptyFloat32(sp);
        return;
      }
    }

    // 3. Preserve lazy short-circuit evaluation for `&&`, `||`, and `?:` when RHS/branch emits `preStmts`.
    if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
      rewriteExpr(e->left, stepVars, preStmts);
      std::vector<HirStmt> rhsPre;
      rewriteExpr(e->right, stepVars, rhsPre);
      if (!rhsPre.empty()) {
        std::string ty = e->type.empty() ? "bool" : e->type;
        std::string tmp = "__coro_sc_" + std::to_string(tmpSeq++);
        preStmts.push_back(mkVar(tmp, ty, true, std::move(e->left), sp));
        HirStmt br;
        br.kind = "if";
        br.span = sp;
        if (e->op == "&&") {
          br.cond = mkLocal(tmp, ty, sp);
        } else {
          auto neg = std::make_unique<HirExpr>();
          neg->kind = "unary"; neg->op = "!"; neg->type = "bool";
          neg->left = mkLocal(tmp, ty, sp); neg->span = sp;
          br.cond = std::move(neg);
        }
        for (auto &rs : rhsPre) br.thenStmts.push_back(std::move(rs));
        br.thenStmts.push_back(mkAssign(tmp, ty, std::move(e->right), sp));
        preStmts.push_back(std::move(br));
        e = mkLocal(tmp, ty, sp);
      }
      return;
    }
    if (e->kind == "ternary") {
      rewriteExpr(e->cond, stepVars, preStmts);
      std::vector<HirStmt> tPre, ePre;
      rewriteExpr(e->thenExpr, stepVars, tPre);
      rewriteExpr(e->elseExpr, stepVars, ePre);
      if (!tPre.empty() || !ePre.empty()) {
        std::string ty = e->type.empty() ? "unknown" : e->type;
        std::string tmp = "__coro_tern_" + std::to_string(tmpSeq++);
        preStmts.push_back(mkVar(tmp, ty, true, mkDefaultVal(ty, sp), sp));
        HirStmt br;
        br.kind = "if"; br.cond = std::move(e->cond); br.span = sp;
        for (auto &ts : tPre) br.thenStmts.push_back(std::move(ts));
        br.thenStmts.push_back(mkAssign(tmp, ty, std::move(e->thenExpr), sp));
        for (auto &es : ePre) br.elseStmts.push_back(std::move(es));
        br.elseStmts.push_back(mkAssign(tmp, ty, std::move(e->elseExpr), sp));
        preStmts.push_back(std::move(br));
        e = mkLocal(tmp, ty, sp);
      }
      return;
    }

    // 4. Handle direct coroutine calls & property reads BEFORE recursing on receiver.
    if (e->kind == "prop_get" && isCoroutinePropAccess(e.get())) {
      if (e->receiver && e->receiver->kind == "local") {
        auto sit = scalarFormBVars.find(e->receiver->name);
        if (sit != scalarFormBVars.end()) {
          auto st = sit->second.getter()(kCoroFieldState, "u16", sp);
          if (e->name == "state") { e = std::move(st); return; }
          e = mkBin(">=", "bool", mkConv("u32", "wrap", std::move(st), sp),
                    mkU32(kCoroStateCancelled, sp), sp);
          return;
        }
      }
      rewriteExpr(e->receiver, stepVars, preStmts);
      if (e->name == "state") {
        e->fieldIndex = kCoroFieldState;
        e->ownerType = "";
        e->type = "u16";
        return;
      }
      auto st = mkPropGet(std::move(e->receiver), "", "state", kCoroFieldState, "u16", sp);
      e = mkBin(">=", "bool", mkConv("u32", "wrap", std::move(st), sp),
                mkU32(kCoroStateCancelled, sp), sp);
      return;
    }

    if (e->kind == "method_call" && e->op == "cancel" &&
        llvm::StringRef(stripNullish(e->ownerType)).starts_with("Coroutine<")) {
      if (e->receiver && e->receiver->kind == "local") {
        auto sit = scalarFormBVars.find(e->receiver->name);
        if (sit != scalarFormBVars.end()) {
          std::string pfx = "__cb" + std::to_string(tmpSeq++) + "_";
          std::string retTmp = "__coro_cret_" + std::to_string(tmpSeq++);
          emitInlineFormBStep(*sit->second.tpl, pfx, retTmp, true,
                              sit->second.getter(), sit->second.setter(),
                              mkDefaultVal(sit->second.tpl->inputType, sp),
                              kCoroActionCancel, sp, preStmts);
          e = mkUndef(sp);
          return;
        }
      }
      rewriteExpr(e->receiver, stepVars, preStmts);
      std::string stepId = resolveTargetStepFn(e->receiver.get());
      if (!stepId.empty()) {
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        args.push_back(mkUndef(sp));
        args.push_back(mkU32(kCoroActionCancel, sp));
        e = mkCall(stepId, stepId, "void", std::move(args), sp);
      }
      return;
    }

    std::string sOp, sOwner;
    if (isStepMethodExpr(e.get(), sOp, sOwner)) {
      std::string retTmp = "__coro_sret_" + std::to_string(tmpSeq++);
      StepVarInfo si = lowerStepCallToPreStmts(std::move(e), sOp, sOwner,
                                               retTmp, true, stepVars, preStmts);
      e = mkLocal(retTmp, si.retTy, sp);
      return;
    }

    // 5. Generic recursive descent.
    if (e->receiver) rewriteExpr(e->receiver, stepVars, preStmts);
    if (e->left) rewriteExpr(e->left, stepVars, preStmts);
    if (e->right) rewriteExpr(e->right, stepVars, preStmts);
    if (e->cond) rewriteExpr(e->cond, stepVars, preStmts);
    if (e->thenExpr) rewriteExpr(e->thenExpr, stepVars, preStmts);
    if (e->elseExpr) rewriteExpr(e->elseExpr, stepVars, preStmts);
    for (auto &a : e->args) rewriteExpr(a, stepVars, preStmts);
    for (auto &p : e->props) rewriteExpr(p.value, stepVars, preStmts);

    if (e->kind == "call" && llvm::StringRef(e->target).starts_with("builtin:wait")) {
      e = rewriteWaitExpr(std::move(e));
    }
  }

  void rewriteStmts(std::vector<HirStmt> &stmts, std::map<std::string, StepVarInfo> &stepVars) {
    std::vector<HirStmt> out;
    out.reserve(stmts.size());
    for (auto &s : stmts) {
      const HirSpan sp = s.span;

      // Zero-GC Form B local scalarization: replace `const p = formBFactory(args...)` with scalar locals!
      if (s.kind == "var" && s.expr && s.expr->kind == "call") {
        auto cit = nonEscapingFormBTargets.find(s.name);
        if (cit != nonEscapingFormBTargets.end() && cit->second == s.expr->target) {
          auto tit = formBTemplates.find(s.expr->target);
          if (tit != formBTemplates.end()) {
            const FormBInlineTemplate &tpl = tit->second;
            std::string pfx = "__coro_b_" + std::to_string(tmpSeq++) + "_f";
            ScalarFormBVar sb{&tpl, pfx};
            for (const auto &f : tpl.fields) {
              out.push_back(mkVar(sb.fieldLocal(f.index), f.type, true, mkDefaultVal(f.type, sp), sp));
            }
            std::vector<std::unique_ptr<HirExpr>> callArgs = std::move(s.expr->args);
            const HirFunction *origFn = prog.findFunction(tpl.fnId);
            if (origFn) {
              size_t argPos = 0;
              for (const auto &p : origFn->params) {
                if (p.captured) continue;
                std::unique_ptr<HirExpr> argE =
                    argPos < callArgs.size() ? std::move(callArgs[argPos]) : mkDefaultVal(p.type, sp);
                ++argPos;
                std::vector<HirStmt> argPre;
                rewriteExpr(argE, stepVars, argPre);
                for (auto &ps : argPre) out.push_back(std::move(ps));
                auto pit = tpl.paramFieldIdx.find(p.name);
                if (pit != tpl.paramFieldIdx.end()) {
                  out.push_back(sb.setter()(pit->second, p.type, std::move(argE), sp));
                }
              }
            }
            scalarFormBVars[s.name] = std::move(sb);
            continue;
          }
        }
        if (info.coroFnIds.count(s.expr->target)) {
          coroVarTargets[s.name] = s.expr->target;
          auto fit = info.frameTypeIdByCoroFnId.find(s.expr->target);
          if (fit != info.frameTypeIdByCoroFnId.end()) {
            for (const auto &td : prog.types) {
              if (td.id == fit->second) { s.type = td.name; break; }
            }
          }
        }
      }

      // Statement-level `const s = <stepExpr>;` binding.
      std::string sOp, sOwner;
      if (s.kind == "var" && s.expr && isStepMethodExpr(s.expr.get(), sOp, sOwner)) {
        std::vector<HirStmt> pre;
        StepVarInfo si = lowerStepCallToPreStmts(std::move(s.expr), sOp, sOwner,
                                                 s.name, /*declareRetVar=*/true, stepVars, pre);
        for (auto &ps : pre) out.push_back(std::move(ps));
        out.push_back(mkVar(si.doneVar, "bool", false, mkDoneExpr(si, sp), sp));
        stepVars[s.name] = std::move(si);
        continue;
      }

      // Statement-level `s = <stepExpr>;` reassignment.
      if (s.kind == "expr" && s.expr && s.expr->kind == "assign" &&
          s.expr->left && s.expr->left->kind == "local" &&
          s.expr->right && isStepMethodExpr(s.expr->right.get(), sOp, sOwner)) {
        std::string vName = s.expr->left->name;
        std::vector<HirStmt> pre;
        StepVarInfo si = lowerStepCallToPreStmts(std::move(s.expr->right), sOp, sOwner,
                                                 vName, /*declareRetVar=*/false, stepVars, pre);
        for (auto &ps : pre) out.push_back(std::move(ps));
        out.push_back(mkVar(si.doneVar, "bool", false, mkDoneExpr(si, sp), sp));
        stepVars[vName] = std::move(si);
        continue;
      }

      // Bare `cancel()` or `<stepExpr>` statement avoids leaving dummy `undef` expressions behind.
      if (s.kind == "expr" && s.expr) {
        if (s.expr->kind == "method_call" && s.expr->op == "cancel" &&
            llvm::StringRef(stripNullish(s.expr->ownerType)).starts_with("Coroutine<") &&
            s.expr->receiver && s.expr->receiver->kind == "local" &&
            scalarFormBVars.count(s.expr->receiver->name)) {
          std::vector<HirStmt> pre;
          rewriteExpr(s.expr, stepVars, pre);
          for (auto &ps : pre) out.push_back(std::move(ps));
          continue;
        }
        if (isStepMethodExpr(s.expr.get(), sOp, sOwner)) {
          std::vector<HirStmt> pre;
          std::string tmpRet = "__coro_sret_" + std::to_string(tmpSeq++);
          (void)lowerStepCallToPreStmts(std::move(s.expr), sOp, sOwner,
                                        tmpRet, /*declareRetVar=*/true, stepVars, pre);
          for (auto &ps : pre) out.push_back(std::move(ps));
          continue;
        }
      }

      std::vector<HirStmt> pre;
      rewriteExpr(s.expr, stepVars, pre);
      rewriteExpr(s.cond, stepVars, pre);
      if (s.init) {
        std::vector<HirStmt> initTmp;
        initTmp.push_back(std::move(*s.init));
        rewriteStmts(initTmp, stepVars);
        if (initTmp.size() == 1) {
          *s.init = std::move(initTmp[0]);
        } else if (!initTmp.empty()) {
          for (size_t i = 0; i + 1 < initTmp.size(); ++i) pre.push_back(std::move(initTmp[i]));
          *s.init = std::move(initTmp.back());
        }
      }
      if (s.update) {
        std::vector<HirStmt> updPre;
        rewriteExpr(s.update, stepVars, updPre);
        if (!updPre.empty()) {
          for (auto &us : updPre) s.body.push_back(std::move(us));
        }
      }
      for (auto &ps : pre) out.push_back(std::move(ps));

      auto rewriteScoped = [&](std::vector<HirStmt> &sub) {
        auto saved = stepVars;
        rewriteStmts(sub, saved);
      };
      rewriteScoped(s.thenStmts);
      rewriteScoped(s.elseStmts);
      rewriteScoped(s.body);
      for (auto &c : s.cases) {
        std::vector<HirStmt> casePre;
        rewriteExpr(c.test, stepVars, casePre);
        rewriteScoped(c.body);
      }
      rewriteScoped(s.catchBody);
      rewriteScoped(s.finallyBody);
      out.push_back(std::move(s));
    }
    stmts = std::move(out);
  }
};

} // namespace

void emitInlineFormBStep(const FormBInlineTemplate &tpl,
                         const std::string &prefix,
                         const std::string &retVar,
                         bool declareRetVar,
                         const CoroFieldGetFn &mkFieldGet,
                         const CoroFieldSetFn &mkFieldSet,
                         std::unique_ptr<HirExpr> inputExpr,
                         uint32_t actionVal,
                         const HirSpan &sp,
                         std::vector<HirStmt> &out) {
  if (declareRetVar) {
    out.push_back(mkVar(retVar, tpl.retType, true, mkDefaultVal(tpl.retType, sp), sp));
  }
  std::vector<HirStmt> body = cloneSL(tpl.stepBody);
  std::set<std::string> localNames;
  collectTplLocalNames(body, localNames);
  localNames.insert(tpl.inputParam);
  localNames.insert(tpl.actionParam);

  rewriteTplStmts(body, tpl, prefix, retVar, localNames, mkFieldGet, mkFieldSet);

  HirStmt blk;
  blk.kind = "block";
  blk.span = sp;
  blk.body.push_back(mkVar(prefix + tpl.inputParam, tpl.inputType, false,
                           inputExpr ? std::move(inputExpr) : mkDefaultVal(tpl.inputType, sp), sp));
  blk.body.push_back(mkVar(prefix + tpl.actionParam, "u32", false, mkU32(actionVal, sp), sp));
  for (auto &bs : body) blk.body.push_back(std::move(bs));
  blk.body.push_back(mkCoroLabel(prefix + "exit", sp));
  out.push_back(std::move(blk));
}

void emitInlineFormBTick(const FormBInlineTemplate &tpl,
                         const std::string &prefix,
                         const std::string &retVar,
                         const CoroFieldGetFn &mkFieldGet,
                         const CoroFieldSetFn &mkFieldSet,
                         std::unique_ptr<HirExpr> tickExpr,
                         std::unique_ptr<HirExpr> inputExpr,
                         const HirSpan &sp,
                         std::vector<HirStmt> &out) {
  out.push_back(mkVar(retVar, tpl.retType, true,
                      tpl.isVoidRet ? mkBool(false, sp) : mkDefaultVal(tpl.retType, sp), sp));
  const std::string tickVar = prefix + "tick";
  const std::string inVar = prefix + "in";
  const std::string stVar = prefix + "st";
  const std::string readyVar = prefix + "ready";
  out.push_back(mkVar(tickVar, "u32", false, tickExpr ? std::move(tickExpr) : mkU32(0, sp), sp));
  out.push_back(mkVar(inVar, tpl.inputType, false,
                      inputExpr ? std::move(inputExpr) : mkDefaultVal(tpl.inputType, sp), sp));
  auto stRead = [&]() { return mkConv("u32", "wrap", mkFieldGet(kCoroFieldState, "u16", sp), sp); };
  out.push_back(mkVar(stVar, "u32", false, stRead(), sp));
  {
    HirStmt g; g.kind = "if";
    g.cond = mkBin("===", "bool", mkLocal(stVar, "u32", sp), mkU32(kCoroStateRunning, sp), sp);
    g.thenStmts.push_back(mkCoroTrap(5, sp));
    out.push_back(std::move(g));
  }
  {
    HirStmt g; g.kind = "if";
    g.cond = mkBin("===", "bool", mkLocal(stVar, "u32", sp), mkU32(kCoroStateFaulted, sp), sp);
    g.thenStmts.push_back(mkCoroTrap(13, sp));
    out.push_back(std::move(g));
  }
  out.push_back(mkVar(readyVar, "bool", true,
                      mkBin("<", "bool", mkLocal(stVar, "u32", sp), mkU32(kCoroStateCancelled, sp), sp), sp));
  {
    HirStmt susp; susp.kind = "if";
    susp.cond = mkBin("&&", "bool", mkLocal(readyVar, "bool", sp),
                      mkBin(">", "bool", mkLocal(stVar, "u32", sp), mkU32(0, sp), sp), sp);
    susp.thenStmts.push_back(mkVar(prefix + "wk", "u32", false,
        mkConv("u32", "wrap", mkFieldGet(kCoroFieldWaitKind, "u8", sp), sp), sp));
    susp.thenStmts.push_back(mkVar(prefix + "wp", "u32", false,
        mkFieldGet(kCoroFieldWakeParam, "u32", sp), sp));
    auto diffI32 = mkConv("i32", "reinterpret",
        mkBin("-", "u32", mkLocal(prefix + "wp", "u32", sp), mkLocal(tickVar, "u32", sp), sp), sp);
    auto tickReady = mkBin("<=", "bool", std::move(diffI32), mkI32(0, sp), sp);
    HirStmt byTick; byTick.kind = "if";
    byTick.cond = mkBin("<=", "bool", mkLocal(prefix + "wk", "u32", sp), mkU32(kCoroWaitFixedSec, sp), sp);
    byTick.thenStmts.push_back(mkAssign(readyVar, "bool", cloneE(tickReady.get()), sp));
    if (tpl.inputType == "u32" || tpl.inputType == "i32") {
      auto inU32 = (tpl.inputType == "u32")
                       ? mkLocal(inVar, "u32", sp)
                       : mkConv("u32", "reinterpret", mkLocal(inVar, "i32", sp), sp);
      HirStmt bySig; bySig.kind = "if";
      bySig.cond = mkBin("===", "bool", mkLocal(prefix + "wk", "u32", sp), mkU32(kCoroWaitSignal, sp), sp);
      bySig.thenStmts.push_back(mkAssign(readyVar, "bool",
          mkBin("===", "bool", cloneE(inU32.get()), mkLocal(prefix + "wp", "u32", sp), sp), sp));
      if (tpl.hasSignalMask && tpl.signalMaskFieldIdx >= 0) {
        HirStmt byBoth; byBoth.kind = "if";
        byBoth.cond = mkBin("===", "bool", mkLocal(prefix + "wk", "u32", sp), mkU32(kCoroWaitTicksOrSignal, sp), sp);
        auto maskRead = mkFieldGet(tpl.signalMaskFieldIdx, "u32", sp);
        auto sigHit = mkBin("!==", "bool", mkBin("&", "u32", std::move(inU32), std::move(maskRead), sp),
                            mkU32(0, sp), sp);
        byBoth.thenStmts.push_back(mkAssign(readyVar, "bool",
            mkBin("||", "bool", std::move(tickReady), std::move(sigHit), sp), sp));
        bySig.elseStmts.push_back(std::move(byBoth));
      }
      byTick.elseStmts.push_back(std::move(bySig));
    }
    susp.thenStmts.push_back(std::move(byTick));
    out.push_back(std::move(susp));
  }
  {
    HirStmt doneSet; doneSet.kind = "if";
    doneSet.cond = mkBin(">=", "bool", mkLocal(stVar, "u32", sp), mkU32(kCoroStateCancelled, sp), sp);
    doneSet.thenStmts.push_back(mkAssign(retVar, tpl.retType,
        tpl.isVoidRet ? mkBool(true, sp) : mkDefaultVal(tpl.retType, sp), sp));
    out.push_back(std::move(doneSet));
  }
  {
    HirStmt runIf; runIf.kind = "if";
    runIf.cond = mkLocal(readyVar, "bool", sp);
    emitInlineFormBStep(tpl, prefix + "s_", retVar, /*declareRetVar=*/false,
                        mkFieldGet, mkFieldSet, mkLocal(inVar, tpl.inputType, sp),
                        kCoroActionResume, sp, runIf.thenStmts);
    HirStmt upd; upd.kind = "if";
    upd.cond = mkBin("<", "bool", stRead(), mkU32(kCoroStateCancelled, sp), sp);
    upd.thenStmts.push_back(mkVar(prefix + "nwk", "u32", false,
        mkConv("u32", "wrap", mkFieldGet(kCoroFieldWaitKind, "u8", sp), sp), sp));
    auto isTickWait = mkBin("||", "bool",
        mkBin("<=", "bool", mkLocal(prefix + "nwk", "u32", sp), mkU32(kCoroWaitFixedSec, sp), sp),
        mkBin("===", "bool", mkLocal(prefix + "nwk", "u32", sp), mkU32(kCoroWaitTicksOrSignal, sp), sp), sp);
    HirStmt wSet; wSet.kind = "if"; wSet.cond = std::move(isTickWait);
    wSet.thenStmts.push_back(mkVar(prefix + "dur", "u32", true,
        mkFieldGet(kCoroFieldWakeParam, "u32", sp), sp));
    HirStmt zFix; zFix.kind = "if";
    zFix.cond = mkBin("===", "bool", mkLocal(prefix + "dur", "u32", sp), mkU32(0, sp), sp);
    zFix.thenStmts.push_back(mkAssign(prefix + "dur", "u32", mkU32(1, sp), sp));
    wSet.thenStmts.push_back(std::move(zFix));
    wSet.thenStmts.push_back(mkFieldSet(kCoroFieldWakeParam, "u32",
        mkBin("+", "u32", mkLocal(tickVar, "u32", sp), mkLocal(prefix + "dur", "u32", sp), sp), sp));
    upd.thenStmts.push_back(std::move(wSet));
    runIf.thenStmts.push_back(std::move(upd));
    out.push_back(std::move(runIf));
  }
}

HirFunction buildCoroTickWrapper(const HirFunction &fn,
                                 const std::string &stepId,
                                 const std::string &frameParam,
                                 const std::string &frameTypeName,
                                 const std::string &inputParam,
                                 const std::string &inputTy,
                                 const std::string &rT,
                                 const std::string &stepRetTy,
                                 bool hasSignalMask,
                                 int32_t signalMaskFieldIdx) {
  const HirSpan sp = fn.span;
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
  tickFn.params.push_back({inputParam, inputTy, false, false, -1, nullptr});
  tickFn.directCalls.push_back(stepId);
  auto &tb = tickFn.body;
  auto stRead = [&]() {
    return mkConv("u32", "wrap",
                  mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                            "state", kCoroFieldState, "u16", sp), sp);
  };
  tb.push_back(mkVar("__coro_st", "u32", false, stRead(), sp));
  { HirStmt g; g.kind = "if"; g.cond = mkBin("===", "bool", mkLocal("__coro_st", "u32", sp), mkU32(kCoroStateRunning, sp), sp); g.thenStmts.push_back(mkCoroTrap(5, sp)); tb.push_back(std::move(g)); }
  { HirStmt g; g.kind = "if"; g.cond = mkBin("===", "bool", mkLocal("__coro_st", "u32", sp), mkU32(kCoroStateFaulted, sp), sp); g.thenStmts.push_back(mkCoroTrap(13, sp)); tb.push_back(std::move(g)); }
  { HirStmt g; g.kind = "if"; g.cond = mkBin(">=", "bool", mkLocal("__coro_st", "u32", sp), mkU32(kCoroStateCancelled, sp), sp); g.thenStmts.push_back(mkReturn(rT == "void" ? mkBool(true, sp) : mkDefaultVal(rT, sp), sp)); tb.push_back(std::move(g)); }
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
    if (inputTy == "u32" || inputTy == "i32") {
      auto inU32 = (inputTy == "u32") ? mkLocal(inputParam, "u32", sp)
                                      : mkConv("u32", "reinterpret", mkLocal(inputParam, "i32", sp), sp);
      HirStmt bySig; bySig.kind = "if";
      bySig.cond = mkBin("===", "bool", mkLocal("__coro_wk", "u32", sp), mkU32(kCoroWaitSignal, sp), sp);
      bySig.thenStmts.push_back(mkAssign("__coro_ready", "bool",
          mkBin("===", "bool", cloneE(inU32.get()), mkLocal("__coro_wp", "u32", sp), sp), sp));
      if (hasSignalMask && signalMaskFieldIdx >= 0) {
        HirStmt byBoth; byBoth.kind = "if";
        byBoth.cond = mkBin("===", "bool", mkLocal("__coro_wk", "u32", sp), mkU32(kCoroWaitTicksOrSignal, sp), sp);
        auto maskRead = mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                  kCoroSignalMaskSlotName, signalMaskFieldIdx, "u32", sp);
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
  cArgs.push_back(mkLocal(inputParam, inputTy, sp));
  cArgs.push_back(mkU32(kCoroActionResume, sp));
  tb.push_back(mkVar("__coro_out", stepRetTy, false,
                     mkCall(stepId, stepId, stepRetTy, std::move(cArgs), sp), sp));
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
  return tickFn;
}

void buildCoroDynDispatcher(CoroModuleInfo &info,
                            const std::vector<HirTypeDecl> &synthesizedTypes,
                            std::vector<HirFunction> &synthesizedFns) {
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

void rewriteCoroCallSitesInProgram(
    HirProgram &prog,
    CoroModuleInfo &info,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates) {
  for (auto &fn : prog.functions) {
    // Only skip our own synthetic dispatcher & tick wrappers; DO rewrite lowered coroutine bodies
    // (`coro_step:*`) so self-reentrant `h.co.stepRaw()` hits `TSFG_TRAP_BORROW_CONFLICT (5)`!
    if (fn.id == info.dynStepFnId || fn.id.rfind("coro_tick:", 0) == 0) continue;

    CallSiteRewriter rw{prog, info, formBTemplates};
    if (!formBTemplates.empty() && fn.id.rfind("coro_step:", 0) != 0 &&
        !info.valueCoroFnIds.count(fn.id)) {
      std::map<std::string, std::string> cands;
      findScalarFormBCandidates(fn.body, formBTemplates, cands);
      for (const auto &[varName, targetFnId] : cands) {
        uint32_t declCount = 0;
        bool esc = false;
        for (const auto &s : fn.body) {
          if (checkFormBEscapesStmt(s, varName, declCount)) { esc = true; break; }
        }
        if (!esc && declCount == 1) {
          rw.nonEscapingFormBTargets[varName] = targetFnId;
        }
      }
    }
    std::map<std::string, StepVarInfo> stepVars;
    rw.rewriteStmts(fn.body, stepVars);
  }
}

} // namespace tsfg::unified::coro_detail
