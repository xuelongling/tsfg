// SPDX-License-Identifier: MIT
#include "coro-verify.h"
#include "coro-liveness.h"
#include <functional>
#include <map>
#include <set>
#include <string>

namespace tsfg::unified {

namespace {

void addCoroDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
                 llvm::StringRef ruleId, llvm::StringRef phase,
                 std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = ruleId.str();
  d.phase = phase.str();
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

bool hasMarker(const HirFunction &fn, llvm::StringRef m) {
  for (const auto &mk : fn.markers) {
    if (mk == m || (mk.size() == m.size() + 1 && mk[0] == '@' && llvm::StringRef(mk).drop_front(1) == m)) {
      return true;
    }
  }
  return false;
}

bool isBorrowViewType(llvm::StringRef rawType) {
  std::string t = stripNullish(rawType);
  llvm::StringRef s(t);
  s.consume_front("ro:deep:");
  s.consume_front("ro:");
  return isReadSpanType(s) || isMutSpanType(s) || isStringViewType(s) ||
         isByteReaderType(s) || isByteWriterType(s);
}

bool isScratchLocalType(llvm::StringRef rawType) {
  std::string t = stripNullish(rawType);
  llvm::StringRef s(t);
  s.consume_front("ro:deep:");
  s.consume_front("ro:");
  return isScratchArenaType(s) || isScratchSpanType(s);
}

bool isEcsBorrowType(llvm::StringRef rawType) {
  std::string t = stripNullish(rawType);
  llvm::StringRef s(t);
  s.consume_front("ro:deep:");
  s.consume_front("ro:");
  return s.starts_with("Query<") || s.starts_with("EcsQuery<") ||
         s.starts_with("Lookup<") || s == "CommandBuffer" ||
         s.starts_with("EventReader<") || s.starts_with("EventWriter<") ||
         s.starts_with("Res<") || s.starts_with("ResMut<");
}

bool exprContainsYield(const HirExpr *e) {
  if (!e) return false;
  if (e->kind == "yield") return true;
  if (exprContainsYield(e->left.get()) || exprContainsYield(e->right.get()) ||
      exprContainsYield(e->cond.get()) || exprContainsYield(e->thenExpr.get()) ||
      exprContainsYield(e->elseExpr.get()) || exprContainsYield(e->receiver.get())) {
    return true;
  }
  for (const auto &a : e->args) {
    if (exprContainsYield(a.get())) return true;
  }
  for (const auto &p : e->props) {
    if (exprContainsYield(p.value.get())) return true;
  }
  return false;
}

bool stmtContainsYield(const HirStmt &s) {
  if (exprContainsYield(s.expr.get()) || exprContainsYield(s.cond.get()) ||
      exprContainsYield(s.update.get())) {
    return true;
  }
  if (s.init && stmtContainsYield(*s.init)) return true;
  for (const auto &st : s.thenStmts) if (stmtContainsYield(st)) return true;
  for (const auto &st : s.elseStmts) if (stmtContainsYield(st)) return true;
  for (const auto &st : s.body) if (stmtContainsYield(st)) return true;
  for (const auto &c : s.cases) {
    if (exprContainsYield(c.test.get())) return true;
    for (const auto &st : c.body) if (stmtContainsYield(st)) return true;
  }
  for (const auto &st : s.catchBody) if (stmtContainsYield(st)) return true;
  for (const auto &st : s.finallyBody) if (stmtContainsYield(st)) return true;
  return false;
}

bool exprUsesCoroApi(const HirExpr *e, const HirProgram &prog) {
  if (!e) return false;
  if (e->kind == "yield") return true;
  if (e->kind == "call") {
    if (e->target == "builtin:stepCoro" || e->target == "builtin:waitNextTick" ||
        e->target == "builtin:waitTicks" || e->target == "builtin:waitFixedSeconds" ||
        e->target == "builtin:waitSignal" || e->target == "builtin:waitTicksOrSignal") {
      return true;
    }
    if (const auto *callee = prog.findFunction(e->target)) {
      if (isCoroutineFn(*callee)) return true;
    }
  }
  if (e->kind == "method_call" &&
      (e->op == "stepRaw" || e->op == "tickIfReady" || e->op == "cancel") &&
      llvm::StringRef(stripNullish(e->ownerType)).starts_with("Coroutine<")) {
    return true;
  }
  if (exprUsesCoroApi(e->left.get(), prog) || exprUsesCoroApi(e->right.get(), prog) ||
      exprUsesCoroApi(e->cond.get(), prog) || exprUsesCoroApi(e->thenExpr.get(), prog) ||
      exprUsesCoroApi(e->elseExpr.get(), prog) || exprUsesCoroApi(e->receiver.get(), prog)) {
    return true;
  }
  for (const auto &a : e->args) if (exprUsesCoroApi(a.get(), prog)) return true;
  for (const auto &p : e->props) if (exprUsesCoroApi(p.value.get(), prog)) return true;
  return false;
}

bool stmtUsesCoroApi(const HirStmt &s, const HirProgram &prog) {
  if (exprUsesCoroApi(s.expr.get(), prog) || exprUsesCoroApi(s.cond.get(), prog) ||
      exprUsesCoroApi(s.update.get(), prog)) {
    return true;
  }
  if (s.init && stmtUsesCoroApi(*s.init, prog)) return true;
  for (const auto &st : s.thenStmts) if (stmtUsesCoroApi(st, prog)) return true;
  for (const auto &st : s.elseStmts) if (stmtUsesCoroApi(st, prog)) return true;
  for (const auto &st : s.body) if (stmtUsesCoroApi(st, prog)) return true;
  for (const auto &c : s.cases) {
    if (exprUsesCoroApi(c.test.get(), prog)) return true;
    for (const auto &st : c.body) if (stmtUsesCoroApi(st, prog)) return true;
  }
  for (const auto &st : s.catchBody) if (stmtUsesCoroApi(st, prog)) return true;
  for (const auto &st : s.finallyBody) if (stmtUsesCoroApi(st, prog)) return true;
  return false;
}

void collectDelegateTargets(const HirExpr *e, std::vector<std::pair<std::string, HirSpan>> &out) {
  if (!e) return;
  if (e->kind == "yield" && e->delegate && e->left) {
    if (e->left->kind == "call" &&
        (e->left->target == "builtin:coro_all" || e->left->target == "builtin:coro_race")) {
      for (const auto &a : e->left->args) {
        if (a && a->kind == "call" && !a->target.empty()) {
          out.push_back({a->target, e->span});
        }
      }
    } else if (e->left->kind == "call" && !e->left->target.empty()) {
      out.push_back({e->left->target, e->span});
    } else if (e->left->kind == "method_call" && !e->left->target.empty()) {
      out.push_back({e->left->target, e->span});
    }
  }
  collectDelegateTargets(e->left.get(), out);
  collectDelegateTargets(e->right.get(), out);
  collectDelegateTargets(e->cond.get(), out);
  collectDelegateTargets(e->thenExpr.get(), out);
  collectDelegateTargets(e->elseExpr.get(), out);
  collectDelegateTargets(e->receiver.get(), out);
  for (const auto &a : e->args) collectDelegateTargets(a.get(), out);
  for (const auto &p : e->props) collectDelegateTargets(p.value.get(), out);
}

void collectDelegateTargetsStmt(const HirStmt &s, std::vector<std::pair<std::string, HirSpan>> &out) {
  collectDelegateTargets(s.expr.get(), out);
  if (s.init) collectDelegateTargetsStmt(*s.init, out);
  collectDelegateTargets(s.cond.get(), out);
  collectDelegateTargets(s.update.get(), out);
  for (const auto &st : s.thenStmts) collectDelegateTargetsStmt(st, out);
  for (const auto &st : s.elseStmts) collectDelegateTargetsStmt(st, out);
  for (const auto &st : s.body) collectDelegateTargetsStmt(st, out);
  for (const auto &c : s.cases) {
    collectDelegateTargets(c.test.get(), out);
    for (const auto &st : c.body) collectDelegateTargetsStmt(st, out);
  }
  for (const auto &st : s.catchBody) collectDelegateTargetsStmt(st, out);
  for (const auto &st : s.finallyBody) collectDelegateTargetsStmt(st, out);
}

enum class GuardKind : uint8_t { Borrow, Scratch, Ecs };

struct GuardedVarInfo {
  GuardKind kind;
  HirSpan declSpan;
  std::string type;
};

struct CoroBodyChecker {
  const HirProgram &prog;
  const HirFunction &fn;
  bool isValCoro = false;
  bool noAllocOrNoGc = false;
  bool hasMapSetYieldIter = false;
  uint32_t inFinallyDepth = 0;
  std::vector<HirDiagnostic> &diags;
  std::map<std::string, GuardedVarInfo> guarded;
  std::set<std::string> reportedVars;

  bool classifyBorrowExpr(const HirExpr *ex, GuardKind &kindOut, std::string &typeOut) const {
    if (!ex) return false;
    const std::string &effTy = ex->type;
    if (isBorrowViewType(effTy) || ex->kind == "read_span" || ex->kind == "mut_span" ||
        ex->kind == "string_view" ||
        (ex->kind == "byte_op" && (ex->op == "reader" || ex->op == "writer"))) {
      kindOut = GuardKind::Borrow;
      typeOut = effTy.empty() ? ex->kind : effTy;
      return true;
    }
    if (isScratchLocalType(effTy) ||
        (ex->kind == "scratch_op" && (ex->op == "alloc_span" || ex->op == "alloc_read_span"))) {
      kindOut = GuardKind::Scratch;
      typeOut = effTy.empty() ? ex->kind : effTy;
      return true;
    }
    if (isEcsBorrowType(effTy) ||
        (ex->kind == "method_call" && (ex->op == "lookup_get" || ex->op == "lookup_get_or_trap"))) {
      kindOut = GuardKind::Ecs;
      typeOut = effTy.empty() ? ex->op : effTy;
      return true;
    }
    if (ex->kind == "ternary") {
      return classifyBorrowExpr(ex->thenExpr.get(), kindOut, typeOut) ||
             classifyBorrowExpr(ex->elseExpr.get(), kindOut, typeOut);
    }
    return false;
  }

  void reportCrossing(const std::string &var, const GuardedVarInfo &info, const HirSpan &yieldSpan) {
    std::string key = var + ":" + std::to_string(static_cast<int>(info.kind));
    if (!reportedVars.insert(key).second) return;
    switch (info.kind) {
    case GuardKind::Borrow:
      addCoroDiag(diags, "r03-coro-borrow-across-yield", "r03-coro-borrow", "borrow",
                  "borrow/view '" + var + "' of type '" + info.type + "' cannot live across yield in '" +
                      fn.name + "'",
                  yieldSpan);
      break;
    case GuardKind::Scratch:
      addCoroDiag(diags, "r03-coro-scratch-across-yield", "r03-coro-scratch", "borrow",
                  "scratch handle '" + var + "' of type '" + info.type + "' cannot live across yield in '" +
                      fn.name + "'",
                  yieldSpan);
      break;
    case GuardKind::Ecs:
      addCoroDiag(diags, "r10-coro-ecs-escape", "r10-coro-ecs", "borrow",
                  "ECS borrow/row '" + var + "' of type '" + info.type + "' cannot live across yield in '" +
                      fn.name + "'",
                  yieldSpan);
      break;
    }
  }

  void trackDecl(const std::string &name, llvm::StringRef ty, const HirExpr *init, const HirSpan &sp) {
    if (name.empty()) return;
    std::string effTy = ty.str();
    if (effTy.empty() && init) effTy = init->type;
    if (isBorrowViewType(effTy) ||
        (init && (init->kind == "read_span" || init->kind == "mut_span" ||
                  init->kind == "string_view" || init->kind == "byte_op"))) {
      if (init && init->kind == "byte_op" && init->op != "reader" && init->op != "writer" &&
          !isBorrowViewType(effTy)) {
        // Non-view byte_op result (e.g. readU32).
      } else {
        guarded[name] = {GuardKind::Borrow, sp, effTy};
        return;
      }
    }
    if (isScratchLocalType(effTy) ||
        (init && init->kind == "scratch_op" &&
         (init->op == "alloc_span" || init->op == "alloc_read_span"))) {
      guarded[name] = {GuardKind::Scratch, sp, effTy};
      return;
    }
    if (isEcsBorrowType(effTy) ||
        (init && init->kind == "method_call" &&
         (init->op == "lookup_get" || init->op == "lookup_get_or_trap"))) {
      guarded[name] = {GuardKind::Ecs, sp, effTy};
      return;
    }
    if (init && init->kind == "local") {
      auto it = guarded.find(init->name);
      if (it != guarded.end()) {
        guarded[name] = {it->second.kind, sp, effTy.empty() ? it->second.type : effTy};
        return;
      }
    }
  }

  void reportAnonCrossing(GuardKind kind, const std::string &ty, const HirSpan &yieldSpan) {
    std::string key = "<anon>:" + std::to_string(static_cast<int>(kind)) + ":" +
                      std::to_string(yieldSpan.startLine) + ":" + std::to_string(yieldSpan.startCol);
    if (!reportedVars.insert(key).second) return;
    reportCrossing("<temporary>", {kind, yieldSpan, ty}, yieldSpan);
  }

  void checkYieldInExpr(const HirExpr *e, const std::set<std::string> &liveAfterYield) {
    if (!e) return;
    if (e->kind == "yield") {
      if (inFinallyDepth > 0) {
        addCoroDiag(diags, "r03-coro-yield-in-finally", "r03-coro-finally", "semantic",
                    "cannot yield inside finally block in '" + fn.name + "'", e->span);
      }
      for (const auto &v : liveAfterYield) {
        auto it = guarded.find(v);
        if (it != guarded.end()) reportCrossing(v, it->second, e->span);
      }
    }
    auto checkLeftAnon = [&](const HirExpr *sub, const HirSpan &sp) {
      GuardKind gk;
      std::string gt;
      if (classifyBorrowExpr(sub, gk, gt)) reportAnonCrossing(gk, gt, sp);
    };
    bool rightHasYield = exprContainsYield(e->right.get());
    bool argsHaveYield = false;
    for (const auto &a : e->args) if (exprContainsYield(a.get())) { argsHaveYield = true; break; }
    if (e->receiver && (exprContainsYield(e->left.get()) || rightHasYield || argsHaveYield)) {
      checkLeftAnon(e->receiver.get(), e->span);
    }
    if (e->left && (rightHasYield || argsHaveYield)) {
      checkLeftAnon(e->left.get(), e->span);
    }
    for (size_t i = 0; i < e->args.size(); ++i) {
      bool laterYield = false;
      for (size_t j = i + 1; j < e->args.size(); ++j) {
        if (exprContainsYield(e->args[j].get())) { laterYield = true; break; }
      }
      if (laterYield) checkLeftAnon(e->args[i].get(), e->span);
    }
    for (size_t i = 0; i < e->props.size(); ++i) {
      bool laterYield = false;
      for (size_t j = i + 1; j < e->props.size(); ++j) {
        if (exprContainsYield(e->props[j].value.get())) { laterYield = true; break; }
      }
      if (laterYield) checkLeftAnon(e->props[i].value.get(), e->span);
    }
    checkYieldInExpr(e->left.get(), liveAfterYield);
    checkYieldInExpr(e->right.get(), liveAfterYield);
    checkYieldInExpr(e->cond.get(), liveAfterYield);
    checkYieldInExpr(e->thenExpr.get(), liveAfterYield);
    checkYieldInExpr(e->elseExpr.get(), liveAfterYield);
    checkYieldInExpr(e->receiver.get(), liveAfterYield);
    for (const auto &a : e->args) checkYieldInExpr(a.get(), liveAfterYield);
    for (const auto &p : e->props) checkYieldInExpr(p.value.get(), liveAfterYield);
  }

  void checkValueCoroForbidden(const HirStmt &s) {
    if (!isValCoro) return;
    if (s.kind == "throw" || (s.kind == "try" && (s.hasCatch || s.finallyBody.empty()))) {
      addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                  "@coroutine @component '" + fn.name + "' forbids try/catch/throw (only pure-scalar try/finally cleanup is permitted)", s.span);
    }
    if (s.freshEnv || s.captured || s.envSlot >= 0) {
      addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                  "@coroutine @component '" + fn.name + "' forbids captured/freshEnv closure environment",
                  s.span);
    }
    if (s.kind == "var" && !s.type.empty() && coroIsManagedRefType(s.type, prog)) {
      addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                  "@coroutine @component '" + fn.name + "' forbids managed reference local '" + s.name +
                      "' of type '" + s.type + "'",
                  s.span);
    }
    auto checkExpr = [&](const HirExpr *ex, auto &&self) -> void {
      if (!ex) return;
      if (ex->kind == "closure" || ex->kind == "env_var") {
        addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                    "@coroutine @component '" + fn.name + "' forbids escaping closures or captured env",
                    ex->span);
      }
      if (ex->kind == "yield" && ex->delegate && ex->left && ex->left->kind == "call") {
        if (ex->left->target == "builtin:coro_all" || ex->left->target == "builtin:coro_race") {
          auto checkComb = [&](const HirExpr *callExpr, auto &&selfComb) -> void {
            if (callExpr->args.empty()) {
              addCoroDiag(diags, "r03-coro-combinator-empty", "r03-coro-value", "semantic",
                          callExpr->target + " requires at least one @coroutine @component branch", callExpr->span);
              return;
            }
            for (const auto &br : callExpr->args) {
              if (!br || br->kind != "call") {
                addCoroDiag(diags, "r03-coro-combinator-branch", "r03-coro-value", "semantic",
                            "all/race branches inside @coroutine @component must be direct Form B coroutine calls", ex->span);
                continue;
              }
              if (br->target == "builtin:coro_all" || br->target == "builtin:coro_race") {
                selfComb(br.get(), selfComb);
                continue;
              }
              const auto *callee = prog.findFunction(br->target);
              if (!callee || !isCoroutineFn(*callee) || !isValueCoroutineFn(*callee)) {
                addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                            "@coroutine @component '" + fn.name + "' all/race branch must target a @coroutine @component function",
                            ex->span);
              }
            }
          };
          checkComb(ex->left.get(), checkComb);
        } else if (const auto *callee = prog.findFunction(ex->left->target)) {
          if (isCoroutineFn(*callee) && !isValueCoroutineFn(*callee)) {
            addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                        "@coroutine @component '" + fn.name + "' cannot yield* delegate to managed coroutine '" +
                            callee->name + "'",
                        ex->span);
          }
        }
      }
      self(ex->left.get(), self);
      self(ex->right.get(), self);
      self(ex->cond.get(), self);
      self(ex->thenExpr.get(), self);
      self(ex->elseExpr.get(), self);
      self(ex->receiver.get(), self);
      for (const auto &a : ex->args) self(a.get(), self);
      for (const auto &p : ex->props) self(p.value.get(), self);
    };
    checkExpr(s.expr.get(), checkExpr);
    checkExpr(s.cond.get(), checkExpr);
    checkExpr(s.update.get(), checkExpr);
    if (s.init) checkValueCoroForbidden(*s.init);
    for (const auto &st : s.thenStmts) checkValueCoroForbidden(st);
    for (const auto &st : s.elseStmts) checkValueCoroForbidden(st);
    for (const auto &st : s.body) checkValueCoroForbidden(st);
    for (const auto &c : s.cases) {
      checkExpr(c.test.get(), checkExpr);
      for (const auto &st : c.body) checkValueCoroForbidden(st);
    }
    for (const auto &st : s.catchBody) checkValueCoroForbidden(st);
    for (const auto &st : s.finallyBody) checkValueCoroForbidden(st);
  }

  static std::set<std::string> computeStmtsLiveIn(const std::vector<HirStmt> &stmts,
                                                  std::set<std::string> cur) {
    for (size_t i = stmts.size(); i-- > 0;) {
      cur = computeStmtLiveIn(stmts[i], std::move(cur));
    }
    return cur;
  }

  static std::set<std::string> computeStmtLiveIn(const HirStmt &s,
                                                 std::set<std::string> liveAfter) {
    if (s.kind == "block" || s.kind == "labeled" || s.kind == "scratch_scope") {
      return computeStmtsLiveIn(s.body, std::move(liveAfter));
    }
    if (s.kind == "if") {
      std::set<std::string> tIn = computeStmtsLiveIn(s.thenStmts, liveAfter);
      std::set<std::string> eIn = computeStmtsLiveIn(s.elseStmts, std::move(liveAfter));
      tIn.insert(eIn.begin(), eIn.end());
      coroCollectExprReads(s.cond.get(), tIn);
      return tIn;
    }
    if (s.kind == "while" || s.kind == "do_while" || s.kind == "for" ||
        s.kind == "for_of" || s.kind == "ecs_for_query") {
      std::set<std::string> loopLive = liveAfter;
      coroCollectExprReads(s.cond.get(), loopLive);
      coroCollectExprReads(s.update.get(), loopLive);
      bool changed = true;
      while (changed) {
        changed = false;
        std::set<std::string> bodyIn = computeStmtsLiveIn(s.body, loopLive);
        for (const auto &v : bodyIn) {
          if (loopLive.insert(v).second) changed = true;
        }
      }
      if (s.init) loopLive = computeStmtLiveIn(*s.init, std::move(loopLive));
      coroCollectExprReads(s.expr.get(), loopLive);
      return loopLive;
    }
    if (s.kind == "try") {
      std::set<std::string> finIn = computeStmtsLiveIn(s.finallyBody, liveAfter);
      std::set<std::string> catchIn = computeStmtsLiveIn(s.catchBody, finIn);
      std::set<std::string> tryAfter = finIn;
      tryAfter.insert(catchIn.begin(), catchIn.end());
      std::set<std::string> tryIn = computeStmtsLiveIn(s.body, std::move(tryAfter));
      tryIn.insert(catchIn.begin(), catchIn.end());
      return tryIn;
    }
    std::set<std::string> r, w;
    coroCollectStmtReadsWrites(s, r, w);
    for (const auto &v : w) liveAfter.erase(v);
    liveAfter.insert(r.begin(), r.end());
    return liveAfter;
  }

  void checkStmtList(const std::vector<HirStmt> &stmts, const std::set<std::string> &liveAfterBlock) {
    std::vector<std::set<std::string>> liveAfter(stmts.size());
    std::set<std::string> cur = liveAfterBlock;
    for (size_t i = stmts.size(); i-- > 0;) {
      liveAfter[i] = cur;
      cur = computeStmtLiveIn(stmts[i], std::move(cur));
    }

    auto savedGuarded = guarded;
    for (size_t i = 0; i < stmts.size(); ++i) {
      const auto &s = stmts[i];
      const auto &after = liveAfter[i];
      // Include reads within the SAME statement when a yield sits inside a sub-expression
      // (e.g., `const x = (yield waitTicks(1)) + span[0];`).
      std::set<std::string> liveAtStmtYield = after;
      std::set<std::string> stmtReads, stmtWrites;
      coroCollectStmtReadsWrites(s, stmtReads, stmtWrites);
      if (stmtContainsYield(s)) {
        liveAtStmtYield.insert(stmtReads.begin(), stmtReads.end());
      }

      if (s.kind == "scratch_scope" && stmtContainsYield(s)) {
        addCoroDiag(diags, "r03-coro-scratch-across-yield", "r03-coro-scratch", "borrow",
                    "cannot yield inside withScratch / scratch_scope in '" + fn.name + "'", s.span);
      }
      if (s.kind == "ecs_for_query" && stmtContainsYield(s)) {
        addCoroDiag(diags, "r10-coro-ecs-escape", "r10-coro-ecs", "borrow",
                    "cannot yield inside ECS Query iteration in '" + fn.name + "'", s.span);
      }
      if (s.kind == "for_of" && s.expr && stmtContainsYield(s)) {
        std::string iterTy = stripNullish(s.expr->type);
        if (isMapType(iterTy) || isSetType(iterTy)) {
          hasMapSetYieldIter = true;
          if (isValCoro || noAllocOrNoGc) {
            addCoroDiag(diags, "r03-coro-map-iter-alloc", "r03-coro-effect", "effect",
                        "Map/Set for-of loop containing yield allocates a snapshot array in '" + fn.name + "'",
                        s.span);
          }
        }
      }

      if (s.kind == "var") {
        checkYieldInExpr(s.expr.get(), liveAtStmtYield);
        trackDecl(s.name, s.type, s.expr.get(), s.span);
      } else if (s.kind == "expr" || s.kind == "return" || s.kind == "throw") {
        checkYieldInExpr(s.expr.get(), liveAtStmtYield);
        if (s.expr && s.expr->kind == "assign" && s.expr->left && s.expr->left->kind == "local") {
          trackDecl(s.expr->left->name, s.expr->left->type, s.expr->right.get(), s.span);
        }
      } else if (s.kind == "if") {
        std::set<std::string> condLive = after;
        for (const auto &ts : s.thenStmts) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(ts, r, w);
          condLive.insert(r.begin(), r.end());
        }
        for (const auto &es : s.elseStmts) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(es, r, w);
          condLive.insert(r.begin(), r.end());
        }
        checkYieldInExpr(s.cond.get(), condLive);
        checkStmtList(s.thenStmts, after);
        checkStmtList(s.elseStmts, after);
      } else if (s.kind == "while" || s.kind == "do_while" || s.kind == "for" ||
                 s.kind == "for_of" || s.kind == "ecs_for_query") {
        std::set<std::string> loopLive = after;
        coroCollectExprReads(s.cond.get(), loopLive);
        coroCollectExprReads(s.update.get(), loopLive);
        bool changed = true;
        while (changed) {
          changed = false;
          std::set<std::string> bodyIn = computeStmtsLiveIn(s.body, loopLive);
          for (const auto &v : bodyIn) {
            if (loopLive.insert(v).second) changed = true;
          }
        }
        if (s.kind == "ecs_for_query") {
          for (size_t vi = 0; vi < s.iterVars.size(); ++vi) {
            guarded[s.iterVars[vi]] = {GuardKind::Ecs, s.span,
                                       vi < s.iterTypes.size() ? s.iterTypes[vi] : "component"};
          }
        }
        if (s.init) {
          checkYieldInExpr(s.init->expr.get(), loopLive);
          trackDecl(s.init->name, s.init->type, s.init->expr.get(), s.init->span);
        }
        checkYieldInExpr(s.cond.get(), loopLive);
        checkStmtList(s.body, loopLive);
        checkYieldInExpr(s.update.get(), loopLive);
      } else if (s.kind == "switch") {
        checkYieldInExpr(s.expr.get(), liveAtStmtYield);
        for (const auto &c : s.cases) {
          checkYieldInExpr(c.test.get(), liveAtStmtYield);
          checkStmtList(c.body, after);
        }
      } else if (s.kind == "try") {
        std::set<std::string> tryLive = after;
        for (const auto &cs : s.catchBody) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(cs, r, w);
          tryLive.insert(r.begin(), r.end());
        }
        for (const auto &fs : s.finallyBody) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(fs, r, w);
          tryLive.insert(r.begin(), r.end());
        }
        checkStmtList(s.body, tryLive);
        std::set<std::string> catchLive = after;
        for (const auto &fs : s.finallyBody) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(fs, r, w);
          catchLive.insert(r.begin(), r.end());
        }
        checkStmtList(s.catchBody, catchLive);
        ++inFinallyDepth;
        checkStmtList(s.finallyBody, after);
        --inFinallyDepth;
      } else if (s.kind == "block" || s.kind == "labeled" || s.kind == "scratch_scope") {
        checkStmtList(s.body, after);
      }
    }
    guarded = std::move(savedGuarded);
  }
};

} // namespace

bool isCoroutineFn(const HirFunction &fn) {
  return fn.isCoroutine();
}

bool isValueCoroutineFn(const HirFunction &fn) {
  if (fn.fnMeta && fn.fnMeta->isValueCoroutine) return true;
  return hasMarker(fn, "coroutine") && hasMarker(fn, "component");
}

bool programHasCoroutines(const HirProgram &prog) {
  for (const auto &fn : prog.functions) {
    if (isCoroutineFn(fn)) return true;
    for (const auto &st : fn.body) {
      if (stmtUsesCoroApi(st, prog)) return true;
    }
  }
  return false;
}

bool verifyCoroutines(const HirProgram &prog, VerifiedEffects &effects,
                      std::vector<HirDiagnostic> &diags) {
  const size_t initialDiags = diags.size();

  // Build yield* delegation adjacency graph for Form B DAG check.
  std::map<std::string, std::vector<std::pair<std::string, HirSpan>>> delegateEdges;

  for (const auto &fn : prog.functions) {
    // 1. `@gpu_kernel` cannot be a coroutine or invoke coroutine APIs (`r03-coro-gpu-forbidden`).
    if (fn.kind == "gpu_kernel" || fn.gpuKernel.has_value()) {
      bool bad = isCoroutineFn(fn);
      if (!bad) {
        for (const auto &st : fn.body) {
          if (stmtUsesCoroApi(st, prog)) { bad = true; break; }
        }
      }
      if (bad) {
        addCoroDiag(diags, "r03-coro-gpu-forbidden", "r03-coro-gpu", "gpu",
                    "@gpu_kernel '" + fn.name + "' cannot declare or invoke coroutines/yield", fn.span);
      }
      continue;
    }

    // 2. `@component` on a function requires `@coroutine`.
    if (hasMarker(fn, "component") && !isCoroutineFn(fn)) {
      addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                  "@component on function '" + fn.name + "' requires @coroutine", fn.span);
    }

    const bool isCoro = isCoroutineFn(fn);
    const bool isValCoro = isValueCoroutineFn(fn);
    const bool noAllocOrNoGc = hasMarker(fn, "no_alloc") || hasMarker(fn, "no_gc");

    if (!isCoro) {
      // Non-generator functions still must not contain stray `yield` expressions.
      for (const auto &st : fn.body) {
        if (stmtContainsYield(st)) {
          addCoroDiag(diags, "r03-coro-invalid-yield", "r03-coro-syntax", "semantic",
                      "yield expression is only legal inside a generator/coroutine function", st.span);
          break;
        }
      }
      continue;
    }

    // 3. Check Form B (`@coroutine @component`) parameter, env, and body restrictions.
    if (isValCoro) {
      if (fn.needsEnv || !fn.ownEnvSlots.empty() || !fn.captures.empty()) {
        addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                    "@coroutine @component '" + fn.name + "' cannot capture closures or require an env",
                    fn.span);
      }
      for (const auto &p : fn.params) {
        if (p.captured || p.envSlot >= 0) {
          addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                      "@coroutine @component '" + fn.name + "' parameter '" + p.name + "' cannot be captured",
                      p.span);
        } else if (coroIsManagedRefType(p.type, prog)) {
          addCoroDiag(diags, "r03-coro-value-ref-slot", "r03-coro-value", "semantic",
                      "@coroutine @component '" + fn.name + "' parameter '" + p.name +
                          "' has managed reference type '" + p.type + "'",
                      p.span);
        }
      }
      for (const auto &st : fn.body) {
        // Also run statement-level Form B checks (try/throw/freshEnv/closures/ref locals/managed delegate).
        CoroBodyChecker vb{prog, fn, true, true, false, 0, diags};
        vb.checkValueCoroForbidden(st);
      }
    }

    // 4. Cross-yield borrow/scratch/ECS escape and Map/Set snapshot allocation checks.
    CoroBodyChecker checker{prog, fn, isValCoro, noAllocOrNoGc, false, 0, diags};
    for (const auto &p : fn.params) {
      if (isBorrowViewType(p.type)) checker.guarded[p.name] = {GuardKind::Borrow, p.span, p.type};
      else if (isScratchLocalType(p.type)) checker.guarded[p.name] = {GuardKind::Scratch, p.span, p.type};
      else if (isEcsBorrowType(p.type)) checker.guarded[p.name] = {GuardKind::Ecs, p.span, p.type};
    }
    checker.checkStmtList(fn.body, {});

    // 5. Collect `yield*` delegation edges.
    auto &edges = delegateEdges[fn.id];
    for (const auto &st : fn.body) collectDelegateTargetsStmt(st, edges);

    // 6. Exact effect propagation (spec Ch.8 rule 4).
    auto &eff = effects.transitiveEffectsByFn[fn.id];
    if (!isValCoro) {
      // Form A factory allocates CoroFrameObj on the managed heap.
      eff.insert("alloc");
      eff.insert("managed_ref");
      if (checker.hasMapSetYieldIter) {
        eff.insert("alloc");
        eff.insert("managed_ref");
      }
    } else if (!checker.hasMapSetYieldIter) {
      // Form B pure value coroutine keeps minimal/empty effects unless body itself allocates/throws/calls host.
      eff.erase("async");
    }
  }

  // 7. 3-color DFS cycle detection for Form B `yield*` recursion (`r03-coro-recursive-delegate`).
  std::map<std::string, uint8_t> color; // 0=white, 1=gray, 2=black
  std::function<void(const std::string &)> dfs = [&](const std::string &id) {
    color[id] = 1;
    auto it = delegateEdges.find(id);
    if (it != delegateEdges.end()) {
      for (const auto &[targetId, sp] : it->second) {
        const auto *tfn = prog.findFunction(targetId);
        if (!tfn || !isValueCoroutineFn(*tfn)) continue;
        uint8_t c = color[targetId];
        if (c == 1) {
          addCoroDiag(diags, "r03-coro-recursive-delegate", "r03-coro-delegate", "semantic",
                      "recursive yield* delegation cycle involving @coroutine @component '" + tfn->name + "'",
                      sp);
        } else if (c == 0) {
          dfs(targetId);
        }
      }
    }
    color[id] = 2;
  };
  for (const auto &fn : prog.functions) {
    if (isValueCoroutineFn(fn) && color[fn.id] == 0) {
      dfs(fn.id);
    }
  }

  return diags.size() == initialDiags;
}

} // namespace tsfg::unified
