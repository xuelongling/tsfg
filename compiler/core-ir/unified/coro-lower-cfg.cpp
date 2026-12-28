// SPDX-License-Identifier: MIT
#include "coro-lower-cfg.h"
#include <algorithm>
#include <map>
#include <set>

namespace tsfg::unified::coro_detail {

// --- Minimal lossless HIR builders & cloners ---

std::unique_ptr<HirExpr> cloneE(const HirExpr *e) {
  if (!e) return nullptr;
  auto o = std::make_unique<HirExpr>();
  o->kind = e->kind;
  o->type = e->type;
  o->op = e->op;
  o->name = e->name;
  o->target = e->target;
  o->intVal = e->intVal;
  o->floatVal = e->floatVal;
  o->floatBits = e->floatBits;
  o->boolVal = e->boolVal;
  o->strVal = e->strVal;
  o->codeUnits = e->codeUnits;
  o->envDepth = e->envDepth;
  o->envSlot = e->envSlot;
  o->fieldIndex = e->fieldIndex;
  o->vtableSlot = e->vtableSlot;
  o->ownerType = e->ownerType;
  o->left = cloneE(e->left.get());
  o->right = cloneE(e->right.get());
  o->cond = cloneE(e->cond.get());
  o->thenExpr = cloneE(e->thenExpr.get());
  o->elseExpr = cloneE(e->elseExpr.get());
  o->receiver = cloneE(e->receiver.get());
  o->args.reserve(e->args.size());
  for (const auto &a : e->args) o->args.push_back(cloneE(a.get()));
  o->props.reserve(e->props.size());
  for (const auto &p : e->props) {
    HirObjProp np;
    np.key = p.key;
    np.value = cloneE(p.value.get());
    np.spread = p.spread;
    o->props.push_back(std::move(np));
  }
  o->prefix = e->prefix;
  o->optional = e->optional;
  o->delegate = e->delegate;
  o->typeArgs = e->typeArgs;
  o->convKind = e->convKind;
  o->span = e->span;
  return o;
}

HirStmt cloneS(const HirStmt &s);
std::vector<HirStmt> cloneSL(const std::vector<HirStmt> &v) {
  std::vector<HirStmt> out;
  out.reserve(v.size());
  for (const auto &s : v) out.push_back(cloneS(s));
  return out;
}

HirStmt cloneS(const HirStmt &s) {
  HirStmt o;
  o.kind = s.kind;
  o.name = s.name;
  o.type = s.type;
  o.mutableVar = s.mutableVar;
  o.captured = s.captured;
  o.envSlot = s.envSlot;
  o.label = s.label;
  o.expr = cloneE(s.expr.get());
  if (s.init) o.init = std::make_unique<HirStmt>(cloneS(*s.init));
  o.cond = cloneE(s.cond.get());
  o.update = cloneE(s.update.get());
  o.thenStmts = cloneSL(s.thenStmts);
  o.elseStmts = cloneSL(s.elseStmts);
  o.body = cloneSL(s.body);
  o.cases.reserve(s.cases.size());
  for (const auto &c : s.cases) {
    HirSwitchCase nc;
    nc.test = cloneE(c.test.get());
    nc.body = cloneSL(c.body);
    nc.span = c.span;
    o.cases.push_back(std::move(nc));
  }
  o.catchVar = s.catchVar;
  o.catchType = s.catchType;
  o.hasCatch = s.hasCatch;
  o.catchBody = cloneSL(s.catchBody);
  o.finallyBody = cloneSL(s.finallyBody);
  o.iterVars = s.iterVars;
  o.iterTypes = s.iterTypes;
  o.freshEnv = s.freshEnv;
  o.span = s.span;
  return o;
}

std::unique_ptr<HirExpr> mkLocal(const std::string &name, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "local";
  e->name = name;
  e->type = ty;
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit";
  e->type = "u32";
  e->intVal = std::to_string(v);
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit";
  e->type = "i32";
  e->intVal = std::to_string(v);
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkBool(bool v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "bool_lit";
  e->type = "bool";
  e->boolVal = v;
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkNull(const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "null";
  e->type = "null";
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkUndef(const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "undef";
  e->type = "undefined";
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkDefaultVal(llvm::StringRef ty, const HirSpan &sp) {
  std::string t = stripNullish(ty);
  if (t == "bool" || t == "boolean") return mkBool(false, sp);
  if (t == "i8" || t == "i16" || t == "i32" || t == "i64" || t == "isize" || t == "fx32" || t == "fx64") {
    auto e = mkI32(0, sp);
    e->type = t;
    return e;
  }
  if (t == "u8" || t == "u16" || t == "u32" || t == "u64" || t == "usize") {
    auto e = mkU32(0, sp);
    e->type = t;
    return e;
  }
  if (t == "f16" || t == "f32" || t == "f64" || t == "number") {
    auto e = std::make_unique<HirExpr>();
    e->kind = "float_lit";
    e->type = t == "number" ? "f64" : t;
    e->floatVal = "0.0";
    e->span = sp;
    return e;
  }
  return mkUndef(sp);
}

std::unique_ptr<HirExpr> mkBin(const std::string &op, const std::string &ty,
                               std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r,
                               const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "binary";
  e->op = op;
  e->type = ty;
  e->left = std::move(l);
  e->right = std::move(r);
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkConv(const std::string &dstTy, const std::string &convKind,
                                std::unique_ptr<HirExpr> src, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "convert";
  e->type = dstTy;
  e->convKind = convKind;
  e->left = std::move(src);
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkPropGet(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                                   const std::string &fieldName, int32_t fieldIdx,
                                   const std::string &fieldTy, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_get";
  e->name = fieldName;
  e->ownerType = ownerTy;
  e->fieldIndex = fieldIdx;
  e->type = fieldTy;
  e->receiver = std::move(recv);
  e->span = sp;
  return e;
}

HirStmt mkPropSetStmt(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                      const std::string &fieldName, int32_t fieldIdx,
                      const std::string &fieldTy, std::unique_ptr<HirExpr> val,
                      const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_set";
  e->op = "=";
  e->name = fieldName;
  e->ownerType = ownerTy;
  e->fieldIndex = fieldIdx;
  e->type = fieldTy;
  e->receiver = std::move(recv);
  e->right = std::move(val);
  e->span = sp;
  HirStmt s;
  s.kind = "expr";
  s.expr = std::move(e);
  s.span = sp;
  return s;
}

HirStmt mkVar(const std::string &name, const std::string &ty, bool mut,
              std::unique_ptr<HirExpr> init, const HirSpan &sp) {
  HirStmt s;
  s.kind = "var";
  s.name = name;
  s.type = ty;
  s.mutableVar = mut;
  s.expr = std::move(init);
  s.span = sp;
  return s;
}

HirStmt mkAssign(const std::string &name, const std::string &ty,
                 std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto a = std::make_unique<HirExpr>();
  a->kind = "assign";
  a->op = "=";
  a->type = ty;
  a->left = mkLocal(name, ty, sp);
  a->right = std::move(val);
  a->span = sp;
  HirStmt s;
  s.kind = "expr";
  s.expr = std::move(a);
  s.span = sp;
  return s;
}

HirStmt mkCoroLabel(const std::string &label, const HirSpan &sp) {
  HirStmt s;
  s.kind = "coro_label";
  s.label = label;
  s.span = sp;
  return s;
}

HirStmt mkCoroGoto(const std::string &label, const HirSpan &sp) {
  HirStmt s;
  s.kind = "coro_goto";
  s.label = label;
  s.span = sp;
  return s;
}

HirStmt mkCoroCondBr(std::unique_ptr<HirExpr> cond, const std::string &thenLbl,
                     const std::string &elseLbl, const HirSpan &sp) {
  HirStmt s;
  s.kind = "coro_cond_br";
  s.cond = std::move(cond);
  s.label = thenLbl;
  s.name = elseLbl;
  s.span = sp;
  return s;
}

HirStmt mkCoroTrap(int32_t trapCode, const HirSpan &sp) {
  HirStmt s;
  s.kind = "coro_trap";
  s.envSlot = trapCode;
  s.span = sp;
  return s;
}

HirStmt mkReturn(std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  HirStmt s;
  s.kind = "return";
  s.expr = std::move(val);
  s.span = sp;
  return s;
}

std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name,
                                const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args,
                                const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "call";
  e->target = target;
  e->name = name;
  e->type = retTy;
  e->args = std::move(args);
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkBitcast(const std::string &kind, const std::string &dstTy,
                                   std::unique_ptr<HirExpr> src, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = kind;
  e->type = dstTy;
  e->left = std::move(src);
  e->span = sp;
  return e;
}

std::string sanitizeId(llvm::StringRef s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
      out.push_back(c);
    } else {
      out.push_back('_');
    }
  }
  return out;
}

void parseCoroTypeArgs(llvm::StringRef ty, std::string &yOut, std::string &rOut, std::string &nOut) {
  yOut = "YieldWait";
  rOut = "void";
  nOut = "void";
  llvm::StringRef t = ty.trim();
  if (!t.starts_with("Coroutine<") || !t.ends_with(">")) return;
  llvm::StringRef inner = t.slice(10, t.size() - 1);
  std::vector<llvm::StringRef> parts;
  int d = 0;
  size_t st = 0;
  for (size_t i = 0; i <= inner.size(); ++i) {
    if (i < inner.size()) {
      char c = inner[i];
      if (c == '<' || c == '(' || c == '[') ++d;
      else if (c == '>' || c == ')' || c == ']') --d;
      else if (c == ',' && d == 0) { parts.push_back(inner.slice(st, i).trim()); st = i + 1; }
    } else {
      parts.push_back(inner.slice(st, i).trim());
    }
  }
  if (parts.size() >= 1 && !parts[0].empty()) yOut = parts[0].str();
  if (parts.size() >= 2 && !parts[1].empty()) rOut = parts[1].str();
  if (parts.size() >= 3 && !parts[2].empty()) nOut = parts[2].str();
}

bool hasYieldInExpr(const HirExpr *e) {
  if (!e) return false;
  if (e->kind == "yield") return true;
  if (hasYieldInExpr(e->left.get()) || hasYieldInExpr(e->right.get()) ||
      hasYieldInExpr(e->cond.get()) || hasYieldInExpr(e->thenExpr.get()) ||
      hasYieldInExpr(e->elseExpr.get()) || hasYieldInExpr(e->receiver.get())) {
    return true;
  }
  for (const auto &a : e->args) if (hasYieldInExpr(a.get())) return true;
  for (const auto &p : e->props) if (hasYieldInExpr(p.value.get())) return true;
  return false;
}

bool hasYieldInStmt(const HirStmt &s) {
  if (s.kind == "coro_yield") return true;
  if (hasYieldInExpr(s.expr.get()) || hasYieldInExpr(s.cond.get()) || hasYieldInExpr(s.update.get())) {
    return true;
  }
  if (s.init && hasYieldInStmt(*s.init)) return true;
  for (const auto &st : s.thenStmts) if (hasYieldInStmt(st)) return true;
  for (const auto &st : s.elseStmts) if (hasYieldInStmt(st)) return true;
  for (const auto &st : s.body) if (hasYieldInStmt(st)) return true;
  for (const auto &c : s.cases) {
    if (hasYieldInExpr(c.test.get())) return true;
    for (const auto &st : c.body) if (hasYieldInStmt(st)) return true;
  }
  for (const auto &st : s.catchBody) if (hasYieldInStmt(st)) return true;
  for (const auto &st : s.finallyBody) if (hasYieldInStmt(st)) return true;
  return false;
}

bool hasYieldInStmts(const std::vector<HirStmt> &v) {
  for (const auto &s : v) if (hasYieldInStmt(s)) return true;
  return false;
}

bool stmtNeedsCoroCfgInner(const HirStmt &s,
                           uint32_t innerLoopDepth,
                           uint32_t innerBreakDepth,
                           std::set<std::string> &innerLabels) {
  if (s.kind == "coro_yield" || s.kind == "return" || s.kind == "throw") return true;
  if (hasYieldInExpr(s.expr.get()) || hasYieldInExpr(s.cond.get()) || hasYieldInExpr(s.update.get())) {
    return true;
  }
  if (s.kind == "break") {
    if (s.label.empty()) return innerBreakDepth == 0;
    return innerLabels.count(s.label) == 0;
  }
  if (s.kind == "continue") {
    if (s.label.empty()) return innerLoopDepth == 0;
    return innerLabels.count(s.label) == 0;
  }
  auto addLabel = [&](const std::string &lbl) -> bool {
    if (!lbl.empty() && !innerLabels.count(lbl)) {
      innerLabels.insert(lbl);
      return true;
    }
    return false;
  };
  auto checkList = [&](const std::vector<HirStmt> &list, uint32_t ld, uint32_t bd) {
    for (const auto &st : list) {
      if (stmtNeedsCoroCfgInner(st, ld, bd, innerLabels)) return true;
    }
    return false;
  };
  if (s.kind == "while" || s.kind == "do_while" || s.kind == "for" || s.kind == "for_of") {
    if (s.init && stmtNeedsCoroCfgInner(*s.init, innerLoopDepth, innerBreakDepth, innerLabels)) return true;
    bool added = addLabel(s.label);
    bool hit = checkList(s.body, innerLoopDepth + 1, innerBreakDepth + 1);
    if (added) innerLabels.erase(s.label);
    return hit;
  }
  if (s.kind == "switch") {
    bool added = addLabel(s.label);
    bool hit = false;
    for (const auto &c : s.cases) {
      if (hasYieldInExpr(c.test.get()) || checkList(c.body, innerLoopDepth, innerBreakDepth + 1)) {
        hit = true;
        break;
      }
    }
    if (added) innerLabels.erase(s.label);
    return hit;
  }
  if (s.kind == "labeled") {
    bool added = addLabel(s.label);
    bool hit = checkList(s.body, innerLoopDepth, innerBreakDepth);
    if (added) innerLabels.erase(s.label);
    return hit;
  }
  if (checkList(s.thenStmts, innerLoopDepth, innerBreakDepth)) return true;
  if (checkList(s.elseStmts, innerLoopDepth, innerBreakDepth)) return true;
  if (checkList(s.body, innerLoopDepth, innerBreakDepth)) return true;
  if (checkList(s.catchBody, innerLoopDepth, innerBreakDepth)) return true;
  if (checkList(s.finallyBody, innerLoopDepth, innerBreakDepth)) return true;
  return false;
}

bool stmtNeedsCoroCfg(const HirStmt &s) {
  std::set<std::string> innerLabels;
  return stmtNeedsCoroCfgInner(s, 0, 0, innerLabels);
}

bool exprUsesWaitTicksOrSignal(const HirExpr *e) {
  if (!e) return false;
  if (e->kind == "call" && e->target == "builtin:waitTicksOrSignal") return true;
  if (exprUsesWaitTicksOrSignal(e->left.get()) || exprUsesWaitTicksOrSignal(e->right.get()) ||
      exprUsesWaitTicksOrSignal(e->cond.get()) || exprUsesWaitTicksOrSignal(e->thenExpr.get()) ||
      exprUsesWaitTicksOrSignal(e->elseExpr.get()) || exprUsesWaitTicksOrSignal(e->receiver.get())) {
    return true;
  }
  for (const auto &a : e->args) if (exprUsesWaitTicksOrSignal(a.get())) return true;
  for (const auto &p : e->props) if (exprUsesWaitTicksOrSignal(p.value.get())) return true;
  return false;
}

bool stmtUsesWaitTicksOrSignal(const HirStmt &s) {
  if (exprUsesWaitTicksOrSignal(s.expr.get()) || exprUsesWaitTicksOrSignal(s.cond.get()) ||
      exprUsesWaitTicksOrSignal(s.update.get())) {
    return true;
  }
  if (s.init && stmtUsesWaitTicksOrSignal(*s.init)) return true;
  for (const auto &x : s.thenStmts) if (stmtUsesWaitTicksOrSignal(x)) return true;
  for (const auto &x : s.elseStmts) if (stmtUsesWaitTicksOrSignal(x)) return true;
  for (const auto &x : s.body) if (stmtUsesWaitTicksOrSignal(x)) return true;
  for (const auto &c : s.cases) {
    if (exprUsesWaitTicksOrSignal(c.test.get())) return true;
    for (const auto &x : c.body) if (stmtUsesWaitTicksOrSignal(x)) return true;
  }
  for (const auto &x : s.catchBody) if (stmtUsesWaitTicksOrSignal(x)) return true;
  for (const auto &x : s.finallyBody) if (stmtUsesWaitTicksOrSignal(x)) return true;
  return false;
}

std::string waitTokenKindName(const HirExpr *e) {
  if (!e) return "yield";
  if (e->kind == "call" && llvm::StringRef(e->target).starts_with("builtin:wait")) {
    return llvm::StringRef(e->target).drop_front(8).str();
  }
  return "yield";
}

// --- Step 1: ANF Normalization around `yield` / `yield*` & Map/Set snapshot hoisting ---

struct CoroAnfNormalizer {
  uint32_t tmpSeq = 0;
  std::map<std::string, std::string> varTypes;

  std::string freshTemp(const std::string &prefix, const std::string &ty) {
    std::string name = prefix + std::to_string(tmpSeq++);
    varTypes[name] = ty.empty() ? "i64" : ty;
    return name;
  }

  std::unique_ptr<HirExpr> normExpr(std::unique_ptr<HirExpr> e, std::vector<HirStmt> &out) {
    if (!e || !hasYieldInExpr(e.get())) return e;
    const HirSpan sp = e->span;

    if (e->kind == "yield") {
      auto opnd = normExpr(std::move(e->left), out);
      std::string rTy = e->type.empty() ? "void" : e->type;
      std::string tmp = freshTemp("__coro_y_", rTy);
      HirStmt ys;
      ys.kind = "coro_yield";
      ys.name = tmp;
      ys.type = rTy;
      ys.captured = e->delegate; // reuse bool flag internally for `delegate`
      ys.expr = std::move(opnd);
      ys.span = sp;
      out.push_back(std::move(ys));
      return mkLocal(tmp, rTy, sp);
    }

    // Short-circuit logical ops & ternary preserve exact lazy evaluation order via if/else.
    if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
      std::string ty = e->type.empty() ? "bool" : e->type;
      std::string tmp = freshTemp("__coro_anf_", ty);
      auto lv = normExpr(std::move(e->left), out);
      out.push_back(mkVar(tmp, ty, true, std::move(lv), sp));
      HirStmt br;
      br.kind = "if";
      br.span = sp;
      if (e->op == "&&") {
        br.cond = mkLocal(tmp, ty, sp);
      } else {
        auto notL = std::make_unique<HirExpr>();
        notL->kind = "unary";
        notL->op = "!";
        notL->type = "bool";
        notL->left = mkLocal(tmp, ty, sp);
        notL->span = sp;
        br.cond = std::move(notL);
      }
      std::vector<HirStmt> rhsStmts;
      auto rv = normExpr(std::move(e->right), rhsStmts);
      rhsStmts.push_back(mkAssign(tmp, ty, std::move(rv), sp));
      br.thenStmts = normStmts(rhsStmts);
      out.push_back(std::move(br));
      return mkLocal(tmp, ty, sp);
    }

    if (e->kind == "ternary") {
      std::string ty = e->type.empty() ? "i64" : e->type;
      std::string tmp = freshTemp("__coro_anf_", ty);
      auto cv = normExpr(std::move(e->cond), out);
      out.push_back(mkVar(tmp, ty, true, mkDefaultVal(ty, sp), sp));
      HirStmt br;
      br.kind = "if";
      br.cond = std::move(cv);
      br.span = sp;
      std::vector<HirStmt> tS, eS;
      auto tv = normExpr(std::move(e->thenExpr), tS);
      tS.push_back(mkAssign(tmp, ty, std::move(tv), sp));
      auto ev = normExpr(std::move(e->elseExpr), eS);
      eS.push_back(mkAssign(tmp, ty, std::move(ev), sp));
      br.thenStmts = normStmts(tS);
      br.elseStmts = normStmts(eS);
      out.push_back(std::move(br));
      return mkLocal(tmp, ty, sp);
    }

    // Left-to-right ANF pinning: materialize subexpressions before any subsequent yield.
    auto pinIfNeeded = [&](std::unique_ptr<HirExpr> sub) -> std::unique_ptr<HirExpr> {
      if (!sub || sub->kind == "local" || sub->kind == "int_lit" || sub->kind == "float_lit" ||
          sub->kind == "bool_lit" || sub->kind == "undef" || sub->kind == "null") {
        return sub;
      }
      std::string sty = sub->type.empty() ? "i64" : sub->type;
      std::string t = freshTemp("__coro_anf_", sty);
      out.push_back(mkVar(t, sty, false, std::move(sub), sp));
      return mkLocal(t, sty, sp);
    };

    if (e->receiver) {
      bool afterHasYield = hasYieldInExpr(e->left.get()) || hasYieldInExpr(e->right.get());
      for (const auto &a : e->args) if (hasYieldInExpr(a.get())) afterHasYield = true;
      e->receiver = normExpr(std::move(e->receiver), out);
      if (afterHasYield) e->receiver = pinIfNeeded(std::move(e->receiver));
    }
    if (e->left) {
      bool afterHasYield = hasYieldInExpr(e->right.get());
      for (const auto &a : e->args) if (hasYieldInExpr(a.get())) afterHasYield = true;
      e->left = normExpr(std::move(e->left), out);
      if (afterHasYield) e->left = pinIfNeeded(std::move(e->left));
    }
    if (e->right) {
      e->right = normExpr(std::move(e->right), out);
    }
    for (size_t i = 0; i < e->args.size(); ++i) {
      bool laterHasYield = false;
      for (size_t j = i + 1; j < e->args.size(); ++j) {
        if (hasYieldInExpr(e->args[j].get())) { laterHasYield = true; break; }
      }
      e->args[i] = normExpr(std::move(e->args[i]), out);
      if (laterHasYield) e->args[i] = pinIfNeeded(std::move(e->args[i]));
    }
    for (size_t i = 0; i < e->props.size(); ++i) {
      bool laterHasYield = false;
      for (size_t j = i + 1; j < e->props.size(); ++j) {
        if (hasYieldInExpr(e->props[j].value.get())) { laterHasYield = true; break; }
      }
      e->props[i].value = normExpr(std::move(e->props[i].value), out);
      if (laterHasYield) e->props[i].value = pinIfNeeded(std::move(e->props[i].value));
    }
    return e;
  }

  std::vector<HirStmt> normStmts(std::vector<HirStmt> &in) {
    std::vector<HirStmt> out;
    for (auto &s : in) normStmt(s, out);
    return out;
  }

  void normStmt(HirStmt &s, std::vector<HirStmt> &out) {
    if (s.kind == "var") {
      if (!s.name.empty()) varTypes[s.name] = s.type;
      s.expr = normExpr(std::move(s.expr), out);
      out.push_back(std::move(s));
      return;
    }
    if (s.kind == "expr" || s.kind == "return" || s.kind == "throw") {
      if (s.expr && s.expr->kind == "yield") {
        auto opnd = normExpr(std::move(s.expr->left), out);
        std::string rTy = s.expr->type.empty() ? "void" : s.expr->type;
        std::string resVar;
        if ((s.kind == "return" && rTy != "void") || s.kind == "throw") {
          resVar = freshTemp("__coro_anf_", rTy);
        }
        HirStmt ys;
        ys.kind = "coro_yield";
        ys.name = resVar;
        ys.type = rTy;
        ys.captured = s.expr->delegate;
        ys.expr = std::move(opnd);
        ys.span = s.expr->span;
        out.push_back(std::move(ys));
        if (s.kind == "return") {
          out.push_back(mkReturn(resVar.empty() ? mkUndef(s.span) : mkLocal(resVar, rTy, s.span), s.span));
        } else if (s.kind == "throw") {
          HirStmt ts;
          ts.kind = "throw";
          ts.expr = mkLocal(resVar, rTy, s.span);
          ts.span = s.span;
          out.push_back(std::move(ts));
        }
        return;
      }
      s.expr = normExpr(std::move(s.expr), out);
      out.push_back(std::move(s));
      return;
    }
    if (s.kind == "if") {
      s.cond = normExpr(std::move(s.cond), out);
      s.thenStmts = normStmts(s.thenStmts);
      s.elseStmts = normStmts(s.elseStmts);
      out.push_back(std::move(s));
      return;
    }
    if (s.kind == "while" || s.kind == "do_while") {
      std::vector<HirStmt> condPre;
      if (hasYieldInExpr(s.cond.get())) {
        // Rewrite `while (condWithYield) { body }` -> `while (true) { <condPre>; if (!cond) break; body }`
        s.cond = normExpr(std::move(s.cond), condPre);
        HirStmt guard;
        guard.kind = "if";
        auto notC = std::make_unique<HirExpr>();
        notC->kind = "unary";
        notC->op = "!";
        notC->type = "bool";
        notC->left = std::move(s.cond);
        notC->span = s.span;
        guard.cond = std::move(notC);
        HirStmt brk;
        brk.kind = "break";
        brk.span = s.span;
        guard.thenStmts.push_back(std::move(brk));
        std::vector<HirStmt> newBody = std::move(condPre);
        newBody.push_back(std::move(guard));
        auto oldBody = normStmts(s.body);
        for (auto &bs : oldBody) newBody.push_back(std::move(bs));
        s.cond = mkBool(true, s.span);
        s.body = std::move(newBody);
        out.push_back(std::move(s));
        return;
      }
      s.body = normStmts(s.body);
      out.push_back(std::move(s));
      return;
    }
    if (s.kind == "for") {
      if (s.init) {
        std::vector<HirStmt> initOut;
        normStmt(*s.init, initOut);
        if (!initOut.empty() && initOut.size() > 1) {
          for (size_t i = 0; i + 1 < initOut.size(); ++i) out.push_back(std::move(initOut[i]));
          *s.init = std::move(initOut.back());
        } else if (initOut.size() == 1) {
          *s.init = std::move(initOut[0]);
        }
      }
      std::vector<HirStmt> condPre, updPre;
      if (hasYieldInExpr(s.cond.get())) s.cond = normExpr(std::move(s.cond), condPre);
      if (hasYieldInExpr(s.update.get())) s.update = normExpr(std::move(s.update), updPre);
      s.body = normStmts(s.body);
      if (!condPre.empty()) {
        std::vector<HirStmt> wrapped = std::move(condPre);
        HirStmt guard;
        guard.kind = "if";
        auto notC = std::make_unique<HirExpr>();
        notC->kind = "unary";
        notC->op = "!";
        notC->type = "bool";
        notC->left = std::move(s.cond);
        notC->span = s.span;
        guard.cond = std::move(notC);
        HirStmt brk;
        brk.kind = "break";
        brk.span = s.span;
        guard.thenStmts.push_back(std::move(brk));
        wrapped.push_back(std::move(guard));
        for (auto &bs : s.body) wrapped.push_back(std::move(bs));
        s.cond = mkBool(true, s.span);
        s.body = std::move(wrapped);
      }
      if (!updPre.empty()) {
        for (auto &us : updPre) s.body.push_back(std::move(us));
      }
      out.push_back(std::move(s));
      return;
    }
    if (s.kind == "for_of" && stmtNeedsCoroCfg(s)) {
      // Lower `for (const x of iter)` containing `yield`/`return`/`throw`/outer `break`/`continue`
      // into explicit snapshot + index `while` loop so Form A persists both snapshot array and index.
      s.expr = normExpr(std::move(s.expr), out);
      std::string iterTy = s.expr ? stripNullish(s.expr->type) : "";
      bool isColl = isMapType(iterTy) || isSetType(iterTy);
      std::string snapTy = isColl ? "Array<unknown>" : (iterTy.empty() ? "Array<unknown>" : iterTy);
      std::string snapName = freshTemp("__coro_snap_", snapTy);
      std::string idxName = freshTemp("__coro_idx_", "i32");
      if (isColl) {
        auto snapCall = std::make_unique<HirExpr>();
        snapCall->kind = "coro_collection_entries";
        snapCall->type = snapTy;
        snapCall->boolVal = isSetType(iterTy);
        snapCall->left = std::move(s.expr);
        snapCall->span = s.span;
        out.push_back(mkVar(snapName, snapTy, false, std::move(snapCall), s.span));
      } else {
        out.push_back(mkVar(snapName, snapTy, false, std::move(s.expr), s.span));
      }
      out.push_back(mkVar(idxName, "i32", true, mkI32(0, s.span), s.span));

      HirStmt wl;
      wl.kind = "while";
      wl.label = s.label;
      wl.freshEnv = s.freshEnv;
      wl.span = s.span;
      auto lenExpr = mkPropGet(mkLocal(snapName, snapTy, s.span), snapTy, "length", -1, "u32", s.span);
      wl.cond = mkBin("<", "bool", mkLocal(idxName, "i32", s.span),
                      mkConv("i32", "wrap", std::move(lenExpr), s.span), s.span);

      auto elemGet = std::make_unique<HirExpr>();
      elemGet->kind = "elem_get";
      elemGet->receiver = mkLocal(snapName, snapTy, s.span);
      elemGet->args.push_back(mkLocal(idxName, "i32", s.span));
      std::string elemTy = !s.type.empty() ? s.type : (s.iterTypes.empty() ? "unknown" : s.iterTypes[0]);
      elemGet->type = elemTy;
      elemGet->span = s.span;

      std::string varName = !s.name.empty() ? s.name : (s.iterVars.empty() ? "" : s.iterVars[0]);
      if (!varName.empty()) {
        varTypes[varName] = elemTy;
        HirStmt elemVar = mkVar(varName, elemTy, false, std::move(elemGet), s.span);
        elemVar.captured = s.captured;
        elemVar.envSlot = s.envSlot;
        wl.body.push_back(std::move(elemVar));
      }
      wl.body.push_back(mkAssign(idxName, "i32",
                                 mkBin("+", "i32", mkLocal(idxName, "i32", s.span), mkI32(1, s.span), s.span),
                                 s.span));
      auto inner = normStmts(s.body);
      for (auto &bs : inner) wl.body.push_back(std::move(bs));
      out.push_back(std::move(wl));
      return;
    }
    if (s.kind == "switch") {
      s.expr = normExpr(std::move(s.expr), out);
      for (auto &c : s.cases) {
        c.body = normStmts(c.body);
      }
      out.push_back(std::move(s));
      return;
    }
    if (s.kind == "try") {
      s.body = normStmts(s.body);
      s.catchBody = normStmts(s.catchBody);
      s.finallyBody = normStmts(s.finallyBody);
      out.push_back(std::move(s));
      return;
    }
    if (s.kind == "block" || s.kind == "labeled" || s.kind == "scratch_scope") {
      s.body = normStmts(s.body);
      out.push_back(std::move(s));
      return;
    }
    out.push_back(std::move(s));
  }
};

// --- Step 2: Flat CFG Builder with semantic anchorKeys & try/catch/finally chains ---

struct CoroCfgBuilder {
  const HirProgram &prog;
  CoroCfg cfg;
  uint32_t curBlk = 0;
  std::string blockPath = "block0";
  uint32_t pathSeq = 0;
  std::map<std::string, uint32_t> anchorCounters;
  struct LoopTargets {
    std::string label;
    uint32_t contBlk = 0;
    uint32_t brkBlk = 0;
    size_t finallyDepth = 0;
    uint32_t outerTryId = 0;
  };
  std::vector<LoopTargets> loopStack;
  std::vector<CoroExcEntry> excStack;
  std::vector<CoroFinallyEntry> finallyStack;
  std::vector<uint32_t> tryIdStack;

  uint32_t currentTryId() const { return tryIdStack.empty() ? 0u : tryIdStack.back(); }

  void emitSetExcState(uint32_t id, const HirSpan &sp) {
    HirStmt s;
    s.kind = "coro_set_exc_state";
    s.envSlot = static_cast<int32_t>(id);
    s.span = sp;
    cfg.blocks[curBlk].stmts.push_back(std::move(s));
  }

  CoroCfgBuilder(const HirProgram &p) : prog(p) {
    curBlk = newBlock(false);
    cfg.entryBlock = curBlk;
  }

  uint32_t newBlock(bool isLoopHdr) {
    CoroCfgBlock b;
    b.id = static_cast<uint32_t>(cfg.blocks.size());
    b.isLoopHeader = isLoopHdr;
    b.excChain = excStack;
    cfg.blocks.push_back(std::move(b));
    return static_cast<uint32_t>(cfg.blocks.size() - 1);
  }

  bool terminated() const { return cfg.blocks[curBlk].term != CoroTermKind::None; }

  void gotoBlock(uint32_t target, const HirSpan &sp) {
    if (terminated()) return;
    cfg.blocks[curBlk].term = CoroTermKind::Goto;
    cfg.blocks[curBlk].targetBlock = target;
    cfg.blocks[curBlk].span = sp;
  }

  std::string nextAnchorKey(const std::string &tokKind) {
    std::string pfx = blockPath + ":" + tokKind;
    uint32_t ord = ++anchorCounters[pfx];
    return pfx + ":" + std::to_string(ord);
  }

  std::vector<CoroFinallyEntry> cloneFinallyStack() const {
    std::vector<CoroFinallyEntry> out;
    out.reserve(finallyStack.size());
    for (const auto &fe : finallyStack) {
      out.push_back({cloneSL(fe.stmts), fe.depth, fe.outerTryId});
    }
    return out;
  }

  void lowerStmts(std::vector<HirStmt> &stmts) {
    for (auto &s : stmts) {
      if (terminated()) break;
      lowerStmt(s);
    }
  }

  void lowerStmt(HirStmt &s) {
    const HirSpan sp = s.span;
    if (s.kind == "coro_yield") {
      if (cfg.suspendCount >= kCoroMaxSuspendState) return;
      uint16_t stateId = static_cast<uint16_t>(++cfg.suspendCount);
      uint32_t resumeBlk = newBlock(false);
      bool isDel = s.captured;
      if (isDel) cfg.hasDelegate = true;
      if (exprUsesWaitTicksOrSignal(s.expr.get())) cfg.hasSignalMask = true;

      std::string tok = isDel ? "yieldStar" : waitTokenKindName(s.expr.get());
      std::string anchor = nextAnchorKey(tok);

      auto &b = cfg.blocks[curBlk];
      b.term = CoroTermKind::Suspend;
      b.stateId = stateId;
      b.isDelegate = isDel;
      if (isDel && s.expr && s.expr->kind == "call" && !s.expr->target.empty()) {
        if (s.expr->target == "builtin:coro_all" || s.expr->target == "builtin:coro_race") {
          b.combinatorKind = (s.expr->target == "builtin:coro_all") ? "all" : "race";
          for (auto &arg : s.expr->args) {
            if (arg && arg->kind == "call" && !arg->target.empty()) {
              b.combinatorSubFnIds.push_back(arg->target);
            }
            b.combinatorCallExprs.push_back(std::move(arg));
          }
          tok = (b.combinatorKind == "all") ? "yieldStarAll" : "yieldStarRace";
          anchor = blockPath + ":" + tok + ":" + std::to_string(++anchorCounters[blockPath + ":" + tok]);
        } else {
          b.subCoroFnId = s.expr->target;
        }
      }
      b.waitExpr = std::move(s.expr);
      b.resumeVar = s.name;
      b.resumeVarType = s.type;
      b.resumeBlock = resumeBlk;
      b.anchorKey = std::move(anchor);
      b.excChain = excStack;
      b.finallyChain = cloneFinallyStack();
      b.span = sp;

      curBlk = resumeBlk;
      return;
    }
    if (s.kind == "return") {
      auto &b = cfg.blocks[curBlk];
      b.term = CoroTermKind::Return;
      b.valueExpr = std::move(s.expr);
      b.finallyChain = cloneFinallyStack();
      b.excChain = excStack;
      b.span = sp;
      return;
    }
    if (s.kind == "throw") {
      auto &b = cfg.blocks[curBlk];
      b.term = CoroTermKind::Throw;
      b.valueExpr = std::move(s.expr);
      b.excChain = excStack;
      b.finallyChain = cloneFinallyStack();
      b.span = sp;
      return;
    }
    if (s.kind == "if") {
      std::string savedPath = blockPath;
      uint32_t tag = pathSeq++;
      uint32_t thenB = newBlock(false);
      uint32_t elseB = s.elseStmts.empty() ? 0 : newBlock(false);
      uint32_t mergeB = newBlock(false);
      auto &cb = cfg.blocks[curBlk];
      cb.term = CoroTermKind::CondBr;
      cb.cond = std::move(s.cond);
      cb.thenBlock = thenB;
      cb.elseBlock = s.elseStmts.empty() ? mergeB : elseB;
      cb.span = sp;

      curBlk = thenB;
      blockPath = savedPath + "/if" + std::to_string(tag);
      lowerStmts(s.thenStmts);
      gotoBlock(mergeB, sp);

      if (!s.elseStmts.empty()) {
        curBlk = elseB;
        blockPath = savedPath + "/else" + std::to_string(tag);
        lowerStmts(s.elseStmts);
        gotoBlock(mergeB, sp);
      }
      blockPath = savedPath;
      curBlk = mergeB;
      return;
    }
    if (s.kind == "while" || s.kind == "do_while" || s.kind == "for") {
      if (!stmtNeedsCoroCfg(s)) {
        cfg.blocks[curBlk].stmts.push_back(std::move(s));
        return;
      }
      std::string savedPath = blockPath;
      uint32_t tag = pathSeq++;
      blockPath = savedPath + "/" + s.kind + std::to_string(tag);
      if (s.kind == "for" && s.freshEnv) {
        HirStmt fe;
        fe.kind = "coro_clone_env";
        fe.span = sp;
        cfg.blocks[curBlk].stmts.push_back(std::move(fe));
      }
      if (s.kind == "for" && s.init) lowerStmt(*s.init);

      uint32_t hdrB = newBlock(true);
      uint32_t bodyB = newBlock(false);
      uint32_t stepB = newBlock(false);
      uint32_t exitB = newBlock(false);
      gotoBlock(s.kind == "do_while" ? bodyB : hdrB, sp);

      curBlk = hdrB;
      if (s.cond) {
        auto &hb = cfg.blocks[hdrB];
        hb.term = CoroTermKind::CondBr;
        hb.cond = std::move(s.cond);
        hb.thenBlock = bodyB;
        hb.elseBlock = exitB;
        hb.span = sp;
      } else {
        gotoBlock(bodyB, sp);
      }

      loopStack.push_back({s.label, stepB, exitB, finallyStack.size(), currentTryId()});
      curBlk = bodyB;
      if ((s.kind == "while" || s.kind == "do_while") && s.freshEnv) {
        HirStmt fe;
        fe.kind = "coro_clone_env";
        fe.span = sp;
        cfg.blocks[curBlk].stmts.push_back(std::move(fe));
      }
      lowerStmts(s.body);
      gotoBlock(stepB, sp);
      loopStack.pop_back();

      curBlk = stepB;
      if (s.kind == "for" && s.freshEnv) {
        HirStmt fe;
        fe.kind = "coro_clone_env";
        fe.span = sp;
        cfg.blocks[curBlk].stmts.push_back(std::move(fe));
      }
      if (s.update) {
        HirStmt us;
        us.kind = "expr";
        us.expr = std::move(s.update);
        us.span = sp;
        cfg.blocks[curBlk].stmts.push_back(std::move(us));
      }
      gotoBlock(hdrB, sp);

      blockPath = savedPath;
      curBlk = exitB;
      return;
    }
    if (s.kind == "switch" && stmtNeedsCoroCfg(s)) {
      std::string savedPath = blockPath;
      uint32_t tag = pathSeq++;
      uint32_t endB = newBlock(false);
      uint32_t defB = endB;
      std::vector<uint32_t> caseBlocks(s.cases.size());
      for (size_t i = 0; i < s.cases.size(); ++i) {
        caseBlocks[i] = newBlock(false);
        if (!s.cases[i].test) defB = caseBlocks[i];
      }
      auto &sb = cfg.blocks[curBlk];
      sb.term = CoroTermKind::SwitchBr;
      sb.disc = std::move(s.expr);
      sb.defaultBlock = defB;
      sb.span = sp;
      for (size_t i = 0; i < s.cases.size(); ++i) {
        if (s.cases[i].test) {
          sb.switchCases.push_back({std::move(s.cases[i].test), caseBlocks[i], s.cases[i].span});
        }
      }
      loopStack.push_back({s.label, UINT32_MAX, endB, finallyStack.size(), currentTryId()});
      for (size_t i = 0; i < s.cases.size(); ++i) {
        curBlk = caseBlocks[i];
        blockPath = savedPath + "/case" + std::to_string(tag) + "_" + std::to_string(i);
        lowerStmts(s.cases[i].body);
        gotoBlock(i + 1 < s.cases.size() ? caseBlocks[i + 1] : endB, s.cases[i].span);
      }
      loopStack.pop_back();
      blockPath = savedPath;
      curBlk = endB;
      return;
    }
    if (s.kind == "break" || s.kind == "continue") {
      bool isCont = (s.kind == "continue");
      for (size_t i = loopStack.size(); i-- > 0;) {
        if (isCont && loopStack[i].contBlk == UINT32_MAX) continue;
        if (!s.label.empty() && loopStack[i].label != s.label) continue;
        const size_t targetFinDepth = loopStack[i].finallyDepth;
        const uint32_t targetTryId = loopStack[i].outerTryId;
        const uint32_t destBlk = isCont ? loopStack[i].contBlk : loopStack[i].brkBlk;
        if (finallyStack.size() > targetFinDepth) {
          auto savedFin = cloneFinallyStack();
          auto savedTryIds = tryIdStack;
          for (size_t fi = savedFin.size(); fi-- > targetFinDepth;) {
            if (terminated()) break;
            finallyStack.resize(fi);
            emitSetExcState(savedFin[fi].outerTryId, sp);
            auto finCopy = cloneSL(savedFin[fi].stmts);
            lowerStmts(finCopy);
          }
          finallyStack = std::move(savedFin);
          tryIdStack = std::move(savedTryIds);
        }
        if (!terminated() && currentTryId() != targetTryId) {
          emitSetExcState(targetTryId, sp);
        }
        gotoBlock(destBlk, sp);
        return;
      }
      return;
    }
    if (s.kind == "try" && stmtNeedsCoroCfg(s)) {
      cfg.hasTryAcrossYield = true;
      bool hasFin = !s.finallyBody.empty();
      if (hasFin) cfg.hasFinallyAcrossYield = true;

      uint32_t outerId = currentTryId();
      uint32_t finTryId = hasFin ? ++cfg.tryCount : outerId;
      if (hasFin) {
        CoroTryHandler fh;
        fh.tryId = finTryId;
        fh.outerTryId = outerId;
        fh.hasCatch = false;
        fh.finallyStmts = cloneSL(s.finallyBody);
        cfg.tryHandlers.push_back(std::move(fh));
      }
      uint32_t catchB = s.hasCatch ? newBlock(false) : 0;
      uint32_t mergeB = newBlock(false);
      uint32_t tryBodyId = s.hasCatch ? ++cfg.tryCount : finTryId;
      if (s.hasCatch) {
        std::string cTy = s.catchType.empty() ? "unknown" : s.catchType;
        if (!s.catchVar.empty()) cfg.varTypes[s.catchVar] = cTy;
        CoroTryHandler ch;
        ch.tryId = tryBodyId;
        ch.outerTryId = finTryId;
        ch.hasCatch = true;
        ch.catchBlock = catchB;
        ch.catchVar = s.catchVar;
        ch.catchType = cTy;
        cfg.tryHandlers.push_back(std::move(ch));
      }

      if (hasFin) {
        finallyStack.push_back({cloneSL(s.finallyBody), static_cast<uint32_t>(finallyStack.size()), outerId});
      }
      if (s.hasCatch) excStack.push_back({catchB, s.catchVar, s.catchType});
      tryIdStack.push_back(tryBodyId);
      uint32_t tryStartB = newBlock(false);
      gotoBlock(tryStartB, sp);
      curBlk = tryStartB;
      emitSetExcState(tryBodyId, sp);

      std::string savedPath = blockPath;
      uint32_t tag = pathSeq++;
      blockPath = savedPath + "/try" + std::to_string(tag);
      lowerStmts(s.body);
      tryIdStack.pop_back();
      if (s.hasCatch) excStack.pop_back();
      if (hasFin) {
        auto finCopy = cloneSL(s.finallyBody);
        finallyStack.pop_back();
        if (!terminated()) {
          emitSetExcState(outerId, sp);
          lowerStmts(finCopy);
        }
      } else if (!terminated()) {
        emitSetExcState(outerId, sp);
      }
      gotoBlock(mergeB, sp);

      if (s.hasCatch) {
        curBlk = catchB;
        blockPath = savedPath + "/catch" + std::to_string(tag);
        if (hasFin) {
          tryIdStack.push_back(finTryId);
          finallyStack.push_back({cloneSL(s.finallyBody), static_cast<uint32_t>(finallyStack.size()), outerId});
        }
        lowerStmts(s.catchBody);
        if (hasFin) {
          tryIdStack.pop_back();
          auto finCopy = cloneSL(s.finallyBody);
          finallyStack.pop_back();
          if (!terminated()) {
            emitSetExcState(outerId, sp);
            lowerStmts(finCopy);
          }
        }
        gotoBlock(mergeB, sp);
      }
      blockPath = savedPath;
      curBlk = mergeB;
      return;
    }
    if (s.kind == "block") {
      if (stmtNeedsCoroCfg(s)) {
        lowerStmts(s.body);
      } else {
        cfg.blocks[curBlk].stmts.push_back(std::move(s));
      }
      return;
    }
    if (s.kind == "labeled") {
      if (stmtNeedsCoroCfg(s)) {
        if (s.body.size() == 1 && s.body[0].label.empty() &&
            (s.body[0].kind == "while" || s.body[0].kind == "do_while" ||
             s.body[0].kind == "for" || s.body[0].kind == "switch")) {
          s.body[0].label = s.label;
          lowerStmt(s.body[0]);
        } else {
          uint32_t exitB = newBlock(false);
          loopStack.push_back({s.label, UINT32_MAX, exitB, finallyStack.size(), currentTryId()});
          lowerStmts(s.body);
          loopStack.pop_back();
          gotoBlock(exitB, sp);
          curBlk = exitB;
        }
      } else {
        cfg.blocks[curBlk].stmts.push_back(std::move(s));
      }
      return;
    }
    cfg.blocks[curBlk].stmts.push_back(std::move(s));
  }
};


void normalizeCoroBody(const std::vector<HirParam> &params,
                       std::vector<HirStmt> &bodyInOut,
                       std::map<std::string, std::string> &varTypesOut) {
  CoroAnfNormalizer anf;
  for (const auto &p : params) anf.varTypes[p.name] = p.type;
  bodyInOut = anf.normStmts(bodyInOut);
  varTypesOut = std::move(anf.varTypes);
}

void buildCoroCfg(const HirProgram &prog,
                  const std::map<std::string, std::string> &varTypes,
                  std::vector<HirStmt> &normBody,
                  CoroCfg &outCfg) {
  CoroCfgBuilder cb(prog);
  cb.cfg.varTypes = varTypes;
  for (const auto &s : normBody) {
    if (stmtUsesWaitTicksOrSignal(s)) {
      cb.cfg.hasSignalMask = true;
      break;
    }
  }
  cb.lowerStmts(normBody);
  outCfg = std::move(cb.cfg);
}

} // namespace tsfg::unified::coro_detail
