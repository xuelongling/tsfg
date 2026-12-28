// SPDX-License-Identifier: MIT
#include "hir-opt-sroa.h"
#include "llvm/ADT/APFloat.h"
#include "llvm/ADT/SmallString.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace tsfg::unified {

namespace {

std::unique_ptr<HirExpr> cloneExpr(const HirExpr *e) {
  if (!e) return nullptr;
  auto out = std::make_unique<HirExpr>();
  out->kind = e->kind;
  out->type = e->type;
  out->op = e->op;
  out->name = e->name;
  out->target = e->target;
  out->intVal = e->intVal;
  out->floatVal = e->floatVal;
  out->floatBits = e->floatBits;
  out->boolVal = e->boolVal;
  out->strVal = e->strVal;
  out->codeUnits = e->codeUnits;
  out->envDepth = e->envDepth;
  out->envSlot = e->envSlot;
  out->fieldIndex = e->fieldIndex;
  out->vtableSlot = e->vtableSlot;
  out->ownerType = e->ownerType;
  out->left = cloneExpr(e->left.get());
  out->right = cloneExpr(e->right.get());
  out->cond = cloneExpr(e->cond.get());
  out->thenExpr = cloneExpr(e->thenExpr.get());
  out->elseExpr = cloneExpr(e->elseExpr.get());
  out->receiver = cloneExpr(e->receiver.get());
  out->args.reserve(e->args.size());
  for (const auto &a : e->args) out->args.push_back(cloneExpr(a.get()));
  out->props.reserve(e->props.size());
  for (const auto &p : e->props) {
    HirObjProp np;
    np.key = p.key;
    np.value = cloneExpr(p.value.get());
    np.spread = p.spread;
    out->props.push_back(std::move(np));
  }
  out->prefix = e->prefix;
  out->optional = e->optional;
  out->delegate = e->delegate;
  out->typeArgs = e->typeArgs;
  out->convKind = e->convKind;
  out->span = e->span;
  return out;
}

HirStmt cloneStmt(const HirStmt &s);

std::vector<HirStmt> cloneStmts(llvm::ArrayRef<HirStmt> stmts) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size());
  for (const auto &s : stmts) out.push_back(cloneStmt(s));
  return out;
}

HirStmt cloneStmt(const HirStmt &s) {
  HirStmt out;
  out.kind = s.kind;
  out.name = s.name;
  out.type = s.type;
  out.mutableVar = s.mutableVar;
  out.captured = s.captured;
  out.envSlot = s.envSlot;
  out.label = s.label;
  out.expr = cloneExpr(s.expr.get());
  if (s.init) out.init = std::make_unique<HirStmt>(cloneStmt(*s.init));
  out.cond = cloneExpr(s.cond.get());
  out.update = cloneExpr(s.update.get());
  out.thenStmts = cloneStmts(s.thenStmts);
  out.elseStmts = cloneStmts(s.elseStmts);
  out.body = cloneStmts(s.body);
  out.cases.reserve(s.cases.size());
  for (const auto &c : s.cases) {
    HirSwitchCase nc;
    nc.test = cloneExpr(c.test.get());
    nc.body = cloneStmts(c.body);
    nc.span = c.span;
    out.cases.push_back(std::move(nc));
  }
  out.catchVar = s.catchVar;
  out.catchType = s.catchType;
  out.hasCatch = s.hasCatch;
  out.catchBody = cloneStmts(s.catchBody);
  out.finallyBody = cloneStmts(s.finallyBody);
  out.iterVars = s.iterVars;
  out.iterTypes = s.iterTypes;
  out.freshEnv = s.freshEnv;
  out.span = s.span;
  return out;
}

HirField cloneField(const HirField &f) {
  HirField out;
  out.name = f.name;
  out.type = f.type;
  out.index = f.index;
  out.readonly = f.readonly;
  out.optional = f.optional;
  out.isStatic = f.isStatic;
  out.defaultVal = cloneExpr(f.defaultVal.get());
  out.netSync = f.netSync;
  out.hasNetBits = f.hasNetBits;
  out.netBits = f.netBits;
  out.hasNetQuantize = f.hasNetQuantize;
  out.quantMin = f.quantMin;
  out.quantMax = f.quantMax;
  out.quantStep = f.quantStep;
  out.span = f.span;
  return out;
}

HirParam cloneParam(const HirParam &p) {
  HirParam out;
  out.name = p.name;
  out.type = p.type;
  out.optional = p.optional;
  out.captured = p.captured;
  out.envSlot = p.envSlot;
  out.defaultVal = cloneExpr(p.defaultVal.get());
  out.netSync = p.netSync;
  out.hasNetBits = p.hasNetBits;
  out.netBits = p.netBits;
  out.hasNetQuantize = p.hasNetQuantize;
  out.quantMin = p.quantMin;
  out.quantMax = p.quantMax;
  out.quantStep = p.quantStep;
  out.span = p.span;
  return out;
}

bool isPureScalarLiteral(const HirExpr *e) {
  return e && (e->kind == "int_lit" || e->kind == "float_lit" || e->kind == "bool_lit");
}

int64_t parseLitI64(const std::string &s) {
  return std::strtoll(s.c_str(), nullptr, 10);
}

uint64_t parseLitU64(const std::string &s) {
  return std::strtoull(s.c_str(), nullptr, 10);
}

std::string formatHex64(uint64_t v) {
  char buf[17];
  std::snprintf(buf, sizeof(buf), "%016llx", static_cast<unsigned long long>(v));
  return std::string(buf, 16);
}

std::string formatHex32(uint32_t v) {
  char buf[9];
  std::snprintf(buf, sizeof(buf), "%08x", v);
  return std::string(buf, 8);
}

std::unique_ptr<HirExpr> makeDefaultLiteralForType(llvm::StringRef ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->type = ty.str();
  e->span = sp;
  if (ty == "bool" || ty == "boolean") {
    e->kind = "bool_lit";
    e->boolVal = false;
  } else if (ty == "f64" || ty == "number" || ty == "f32" || ty == "f16") {
    e->kind = "float_lit";
    e->floatVal = "0.0";
  } else if (isIntScalarType(ty)) {
    e->kind = "int_lit";
    e->intVal = "0";
  } else if (ty.find("null") != llvm::StringRef::npos) {
    e->kind = "null";
  } else {
    e->kind = "undef";
  }
  return e;
}

std::unique_ptr<HirExpr> makeLocalExpr(const std::string &name, const std::string &type, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "local";
  e->name = name;
  e->type = type;
  e->span = sp;
  return e;
}

// ============================================================================
// Phase 1: Proven TDZ-Free Immutable Module-Constant Literal Folding
//          + Post-Init Proven TDZ-Free Immutable Global Loop-Invariant Caching
// ============================================================================

std::unique_ptr<HirExpr> tryEvalPureConstExpr(
    const HirExpr *e,
    const std::map<std::string, std::unique_ptr<HirExpr>> &knownGlobals) {
  if (!e) return nullptr;
  if (isPureScalarLiteral(e)) return cloneExpr(e);
  if (e->kind == "global") {
    auto it = knownGlobals.find(e->target);
    if (it != knownGlobals.end() && it->second && it->second->type == e->type) {
      auto c = cloneExpr(it->second.get());
      c->span = e->span;
      return c;
    }
    return nullptr;
  }
  if (e->kind == "unary" && e->op == "-" && e->left) {
    auto inner = tryEvalPureConstExpr(e->left.get(), knownGlobals);
    if (!inner) return nullptr;
    if ((inner->kind == "float_lit" || inner->kind == "int_lit") &&
        (e->type == "f64" || e->type == "number")) {
      uint64_t bits = parseFloat64Bits(*inner) ^ (1ULL << 63);
      double dv = 0.0;
      std::memcpy(&dv, &bits, sizeof(dv));
      if (std::isnan(dv)) bits = 0x7ff8000000000000ULL;
      auto out = std::make_unique<HirExpr>();
      out->kind = "float_lit";
      out->type = e->type;
      out->floatBits = formatHex64(bits);
      out->span = e->span;
      return out;
    }
    if ((inner->kind == "float_lit" || inner->kind == "int_lit") && e->type == "f32") {
      uint32_t bits = parseFloat32Bits(*inner) ^ (1U << 31);
      float fv = 0.0f;
      std::memcpy(&fv, &bits, sizeof(fv));
      if (std::isnan(fv)) bits = 0x7fc00000U;
      auto out = std::make_unique<HirExpr>();
      out->kind = "float_lit";
      out->type = e->type;
      out->floatBits = formatHex32(bits);
      out->span = e->span;
      return out;
    }
    if (inner->kind == "int_lit" && e->type == "i32") {
      int64_t v = parseLitI64(inner->intVal);
      if (v > -2147483648LL && v <= 2147483647LL) {
        auto out = std::make_unique<HirExpr>();
        out->kind = "int_lit";
        out->type = "i32";
        out->intVal = std::to_string(-static_cast<int32_t>(v));
        out->span = e->span;
        return out;
      }
    }
    return nullptr;
  }
  if (e->kind == "binary" && e->left && e->right) {
    if ((e->type == "f64" || e->type == "number") &&
        (e->left->type == "f64" || e->left->type == "number") &&
        (e->right->type == "f64" || e->right->type == "number") &&
        (e->op == "+" || e->op == "-" || e->op == "*" || e->op == "/")) {
      auto l = tryEvalPureConstExpr(e->left.get(), knownGlobals);
      auto r = tryEvalPureConstExpr(e->right.get(), knownGlobals);
      if (!l || !r || (l->kind != "float_lit" && l->kind != "int_lit") ||
          (r->kind != "float_lit" && r->kind != "int_lit")) {
        return nullptr;
      }
      llvm::APFloat la(llvm::APFloat::IEEEdouble(), llvm::APInt(64, parseFloat64Bits(*l)));
      llvm::APFloat ra(llvm::APFloat::IEEEdouble(), llvm::APInt(64, parseFloat64Bits(*r)));
      if (e->op == "+") la.add(ra, llvm::APFloat::rmNearestTiesToEven);
      else if (e->op == "-") la.subtract(ra, llvm::APFloat::rmNearestTiesToEven);
      else if (e->op == "*") la.multiply(ra, llvm::APFloat::rmNearestTiesToEven);
      else la.divide(ra, llvm::APFloat::rmNearestTiesToEven);
      uint64_t bits = la.isNaN() ? 0x7ff8000000000000ULL : la.bitcastToAPInt().getZExtValue();
      auto out = std::make_unique<HirExpr>();
      out->kind = "float_lit";
      out->type = e->type;
      out->floatBits = formatHex64(bits);
      out->span = e->span;
      return out;
    }
    if (e->type == "f32" && e->left->type == "f32" && e->right->type == "f32" &&
        (e->op == "+" || e->op == "-" || e->op == "*" || e->op == "/")) {
      auto l = tryEvalPureConstExpr(e->left.get(), knownGlobals);
      auto r = tryEvalPureConstExpr(e->right.get(), knownGlobals);
      if (!l || !r || (l->kind != "float_lit" && l->kind != "int_lit") ||
          (r->kind != "float_lit" && r->kind != "int_lit")) {
        return nullptr;
      }
      llvm::APFloat la(llvm::APFloat::IEEEsingle(), llvm::APInt(32, parseFloat32Bits(*l)));
      llvm::APFloat ra(llvm::APFloat::IEEEsingle(), llvm::APInt(32, parseFloat32Bits(*r)));
      if (e->op == "+") la.add(ra, llvm::APFloat::rmNearestTiesToEven);
      else if (e->op == "-") la.subtract(ra, llvm::APFloat::rmNearestTiesToEven);
      else if (e->op == "*") la.multiply(ra, llvm::APFloat::rmNearestTiesToEven);
      else la.divide(ra, llvm::APFloat::rmNearestTiesToEven);
      uint32_t bits = la.isNaN() ? 0x7fc00000U : static_cast<uint32_t>(la.bitcastToAPInt().getZExtValue());
      auto out = std::make_unique<HirExpr>();
      out->kind = "float_lit";
      out->type = "f32";
      out->floatBits = formatHex32(bits);
      out->span = e->span;
      return out;
    }
    if (e->type == "i32" || e->type == "u32") {
      auto l = tryEvalPureConstExpr(e->left.get(), knownGlobals);
      auto r = tryEvalPureConstExpr(e->right.get(), knownGlobals);
      if (!l || !r || l->kind != "int_lit" || r->kind != "int_lit") return nullptr;
      if (e->type == "u32") {
        uint64_t a = parseLitU64(l->intVal);
        uint64_t b = parseLitU64(r->intVal);
        uint64_t res = 0;
        if (e->op == "+") res = a + b;
        else if (e->op == "-" && a >= b) res = a - b;
        else if (e->op == "*") res = a * b;
        else return nullptr;
        if (res <= 0xFFFFFFFFULL) {
          auto out = std::make_unique<HirExpr>();
          out->kind = "int_lit";
          out->type = "u32";
          out->intVal = std::to_string(static_cast<uint32_t>(res));
          out->span = e->span;
          return out;
        }
      } else if (e->type == "i32") {
        int64_t a = parseLitI64(l->intVal);
        int64_t b = parseLitI64(r->intVal);
        int64_t res = 0;
        if (e->op == "+") res = a + b;
        else if (e->op == "-") res = a - b;
        else if (e->op == "*") res = a * b;
        else return nullptr;
        if (res >= -2147483648LL && res <= 2147483647LL) {
          auto out = std::make_unique<HirExpr>();
          out->kind = "int_lit";
          out->type = "i32";
          out->intVal = std::to_string(static_cast<int32_t>(res));
          out->span = e->span;
          return out;
        }
      }
    }
  }
  return nullptr;
}

void collectWrittenGlobalsExpr(const HirExpr *e, std::set<std::string> &written) {
  if (!e) return;
  if (e->kind == "assign" && e->left && e->left->kind == "global") {
    written.insert(e->left->target);
  }
  if ((e->kind == "unary" || e->kind == "update") && (e->op == "++" || e->op == "--") &&
      e->left && e->left->kind == "global") {
    written.insert(e->left->target);
  }
  collectWrittenGlobalsExpr(e->left.get(), written);
  collectWrittenGlobalsExpr(e->right.get(), written);
  collectWrittenGlobalsExpr(e->cond.get(), written);
  collectWrittenGlobalsExpr(e->thenExpr.get(), written);
  collectWrittenGlobalsExpr(e->elseExpr.get(), written);
  collectWrittenGlobalsExpr(e->receiver.get(), written);
  for (const auto &a : e->args) collectWrittenGlobalsExpr(a.get(), written);
  for (const auto &p : e->props) collectWrittenGlobalsExpr(p.value.get(), written);
}

void collectWrittenGlobalsStmts(llvm::ArrayRef<HirStmt> stmts, std::set<std::string> &written) {
  for (const auto &s : stmts) {
    collectWrittenGlobalsExpr(s.expr.get(), written);
    collectWrittenGlobalsExpr(s.cond.get(), written);
    collectWrittenGlobalsExpr(s.update.get(), written);
    if (s.init) collectWrittenGlobalsStmts(llvm::ArrayRef<HirStmt>(*s.init), written);
    collectWrittenGlobalsStmts(s.thenStmts, written);
    collectWrittenGlobalsStmts(s.elseStmts, written);
    collectWrittenGlobalsStmts(s.body, written);
    collectWrittenGlobalsStmts(s.catchBody, written);
    collectWrittenGlobalsStmts(s.finallyBody, written);
    for (const auto &c : s.cases) {
      collectWrittenGlobalsExpr(c.test.get(), written);
      collectWrittenGlobalsStmts(c.body, written);
    }
  }
}

void rewriteConstGlobalsInExpr(
    std::unique_ptr<HirExpr> &e,
    const std::map<std::string, std::unique_ptr<HirExpr>> &constGlobals,
    uint32_t &foldedCount,
    bool isLValueTarget = false) {
  if (!e) return;
  if (!isLValueTarget && e->kind == "global") {
    auto it = constGlobals.find(e->target);
    if (it != constGlobals.end() && it->second && it->second->type == e->type) {
      HirSpan sp = e->span;
      e = cloneExpr(it->second.get());
      e->span = sp;
      foldedCount++;
      return;
    }
  }
  if (e->kind == "assign") {
    rewriteConstGlobalsInExpr(e->left, constGlobals, foldedCount, true);
    rewriteConstGlobalsInExpr(e->right, constGlobals, foldedCount, false);
    return;
  }
  if ((e->kind == "unary" || e->kind == "update") && (e->op == "++" || e->op == "--")) {
    rewriteConstGlobalsInExpr(e->left, constGlobals, foldedCount, true);
    return;
  }
  rewriteConstGlobalsInExpr(e->left, constGlobals, foldedCount, false);
  rewriteConstGlobalsInExpr(e->right, constGlobals, foldedCount, false);
  rewriteConstGlobalsInExpr(e->cond, constGlobals, foldedCount, false);
  rewriteConstGlobalsInExpr(e->thenExpr, constGlobals, foldedCount, false);
  rewriteConstGlobalsInExpr(e->elseExpr, constGlobals, foldedCount, false);
  rewriteConstGlobalsInExpr(e->receiver, constGlobals, foldedCount, false);
  for (auto &a : e->args) rewriteConstGlobalsInExpr(a, constGlobals, foldedCount, false);
  for (auto &p : e->props) rewriteConstGlobalsInExpr(p.value, constGlobals, foldedCount, false);

  if (e->kind == "binary" && e->left && e->right &&
      isPureScalarLiteral(e->left.get()) && isPureScalarLiteral(e->right.get())) {
    std::map<std::string, std::unique_ptr<HirExpr>> empty;
    if (auto folded = tryEvalPureConstExpr(e.get(), empty)) {
      e = std::move(folded);
    }
  }
}

void rewriteConstGlobalsInStmts(
    std::vector<HirStmt> &stmts,
    const std::map<std::string, std::unique_ptr<HirExpr>> &constGlobals,
    uint32_t &foldedCount) {
  for (auto &s : stmts) {
    rewriteConstGlobalsInExpr(s.expr, constGlobals, foldedCount);
    rewriteConstGlobalsInExpr(s.cond, constGlobals, foldedCount);
    rewriteConstGlobalsInExpr(s.update, constGlobals, foldedCount);
    if (s.init) {
      std::vector<HirStmt> tmp;
      tmp.push_back(std::move(*s.init));
      rewriteConstGlobalsInStmts(tmp, constGlobals, foldedCount);
      *s.init = std::move(tmp[0]);
    }
    rewriteConstGlobalsInStmts(s.thenStmts, constGlobals, foldedCount);
    rewriteConstGlobalsInStmts(s.elseStmts, constGlobals, foldedCount);
    rewriteConstGlobalsInStmts(s.body, constGlobals, foldedCount);
    rewriteConstGlobalsInStmts(s.catchBody, constGlobals, foldedCount);
    rewriteConstGlobalsInStmts(s.finallyBody, constGlobals, foldedCount);
    for (auto &c : s.cases) {
      rewriteConstGlobalsInExpr(c.test, constGlobals, foldedCount);
      rewriteConstGlobalsInStmts(c.body, constGlobals, foldedCount);
    }
  }
}

void runConstGlobalFolding(HirProgram &prog, HirSroaOptStats &stats) {
  if (prog.initOrder.empty() || prog.globals.empty()) return;

  std::set<std::string> writtenOutsideInit;
  const std::string &firstInitId = prog.initOrder[0];
  for (const auto &fn : prog.functions) {
    if (fn.id == firstInitId) continue;
    collectWrittenGlobalsStmts(fn.body, writtenOutsideInit);
  }

  auto fit = prog.fnIndexById.find(firstInitId);
  if (fit == prog.fnIndexById.end()) return;
  HirFunction &initFn = prog.functions[fit->second];

  std::map<std::string, std::unique_ptr<HirExpr>> provenTdzFree;
  size_t prefixEndIdx = 0;
  for (size_t i = 0; i < initFn.body.size(); ++i) {
    const HirStmt &s = initFn.body[i];
    if (s.kind == "empty") {
      prefixEndIdx = i + 1;
      continue;
    }
    if (s.kind == "expr" && s.expr && s.expr->kind == "assign" &&
        (s.expr->op.empty() || s.expr->op == "=") &&
        s.expr->left && s.expr->left->kind == "global") {
      const std::string &gid = s.expr->left->target;
      const HirGlobal *g = prog.findGlobal(gid);
      auto val = tryEvalPureConstExpr(s.expr->right.get(), provenTdzFree);
      if (val) {
        if (g && !g->mutableVar && !writtenOutsideInit.count(gid) && g->type == val->type) {
          bool writtenAgain = false;
          for (size_t j = i + 1; j < initFn.body.size(); ++j) {
            std::set<std::string> laterW;
            collectWrittenGlobalsStmts(llvm::ArrayRef<HirStmt>(initFn.body[j]), laterW);
            if (laterW.count(gid)) { writtenAgain = true; break; }
          }
          if (!writtenAgain) {
            provenTdzFree[gid] = std::move(val);
          }
        }
        prefixEndIdx = i + 1;
        continue;
      }
    }
    break;
  }

  if (provenTdzFree.empty()) return;

  for (auto &fn : prog.functions) {
    if (fn.kind == "gpu_kernel") continue;
    if (fn.id == firstInitId) {
      std::map<std::string, std::unique_ptr<HirExpr>> activeInInit;
      for (size_t i = 0; i < fn.body.size(); ++i) {
        HirStmt &s = fn.body[i];
        if (i < prefixEndIdx && s.kind == "expr" && s.expr && s.expr->kind == "assign" &&
            s.expr->left && s.expr->left->kind == "global") {
          rewriteConstGlobalsInExpr(s.expr->right, activeInInit, stats.foldedGlobals);
          const std::string &gid = s.expr->left->target;
          auto pit = provenTdzFree.find(gid);
          if (pit != provenTdzFree.end()) {
            activeInInit[gid] = cloneExpr(pit->second.get());
          }
        } else {
          std::vector<HirStmt> one;
          one.push_back(std::move(s));
          rewriteConstGlobalsInStmts(one, activeInInit, stats.foldedGlobals);
          s = std::move(one[0]);
        }
      }
    } else {
      rewriteConstGlobalsInStmts(fn.body, provenTdzFree, stats.foldedGlobals);
    }
  }
}

void collectCallGraphTargetsExpr(const HirProgram &prog, const HirExpr *e,
                                 std::set<std::string> &outTargets, bool &hasIndirectCall) {
  if (!e) return;
  if (e->kind == "call_indirect" || e->kind == "opt_call") {
    hasIndirectCall = true;
  }
  if (!e->target.empty() && prog.fnIndexById.count(e->target)) {
    outTargets.insert(e->target);
  }
  if (e->kind == "new" && e->target.empty()) {
    const auto *td = prog.findType(e->ownerType.empty() ? e->type : e->ownerType);
    if (td && !td->constructorId.empty() && prog.fnIndexById.count(td->constructorId)) {
      outTargets.insert(td->constructorId);
    }
  }
  if (e->kind == "method_call" && !e->ownerType.empty() && e->vtableSlot >= 0) {
    for (const auto &td : prog.types) {
      for (const auto &m : td.methods) {
        if (m.vtableSlot == e->vtableSlot && !m.functionId.empty() && prog.fnIndexById.count(m.functionId)) {
          outTargets.insert(m.functionId);
        }
      }
    }
  }
  collectCallGraphTargetsExpr(prog, e->left.get(), outTargets, hasIndirectCall);
  collectCallGraphTargetsExpr(prog, e->right.get(), outTargets, hasIndirectCall);
  collectCallGraphTargetsExpr(prog, e->cond.get(), outTargets, hasIndirectCall);
  collectCallGraphTargetsExpr(prog, e->thenExpr.get(), outTargets, hasIndirectCall);
  collectCallGraphTargetsExpr(prog, e->elseExpr.get(), outTargets, hasIndirectCall);
  collectCallGraphTargetsExpr(prog, e->receiver.get(), outTargets, hasIndirectCall);
  for (const auto &a : e->args) collectCallGraphTargetsExpr(prog, a.get(), outTargets, hasIndirectCall);
  for (const auto &p : e->props) collectCallGraphTargetsExpr(prog, p.value.get(), outTargets, hasIndirectCall);
}

void collectCallGraphTargetsStmts(const HirProgram &prog, llvm::ArrayRef<HirStmt> stmts,
                                  std::set<std::string> &outTargets, bool &hasIndirectCall) {
  for (const auto &s : stmts) {
    collectCallGraphTargetsExpr(prog, s.expr.get(), outTargets, hasIndirectCall);
    collectCallGraphTargetsExpr(prog, s.cond.get(), outTargets, hasIndirectCall);
    collectCallGraphTargetsExpr(prog, s.update.get(), outTargets, hasIndirectCall);
    if (s.init) collectCallGraphTargetsStmts(prog, llvm::ArrayRef<HirStmt>(*s.init), outTargets, hasIndirectCall);
    collectCallGraphTargetsStmts(prog, s.thenStmts, outTargets, hasIndirectCall);
    collectCallGraphTargetsStmts(prog, s.elseStmts, outTargets, hasIndirectCall);
    collectCallGraphTargetsStmts(prog, s.body, outTargets, hasIndirectCall);
    collectCallGraphTargetsStmts(prog, s.catchBody, outTargets, hasIndirectCall);
    collectCallGraphTargetsStmts(prog, s.finallyBody, outTargets, hasIndirectCall);
    for (const auto &c : s.cases) {
      collectCallGraphTargetsExpr(prog, c.test.get(), outTargets, hasIndirectCall);
      collectCallGraphTargetsStmts(prog, c.body, outTargets, hasIndirectCall);
    }
  }
}

bool stmtContainsTryOrReturnOrThrow(const HirStmt &s) {
  if (s.kind == "try" || s.kind == "return" || s.kind == "throw") return true;
  if (s.init && stmtContainsTryOrReturnOrThrow(*s.init)) return true;
  for (const auto &st : s.thenStmts) if (stmtContainsTryOrReturnOrThrow(st)) return true;
  for (const auto &st : s.elseStmts) if (stmtContainsTryOrReturnOrThrow(st)) return true;
  for (const auto &st : s.body) if (stmtContainsTryOrReturnOrThrow(st)) return true;
  for (const auto &st : s.catchBody) if (stmtContainsTryOrReturnOrThrow(st)) return true;
  for (const auto &st : s.finallyBody) if (stmtContainsTryOrReturnOrThrow(st)) return true;
  for (const auto &cs : s.cases) {
    for (const auto &st : cs.body) if (stmtContainsTryOrReturnOrThrow(st)) return true;
  }
  return false;
}

void countGlobalReadsExpr(const HirExpr *e, bool inLoop,
                          std::map<std::string, std::pair<uint32_t, bool>> &counts,
                          bool isLVal = false) {
  if (!e) return;
  if (!isLVal && e->kind == "global") {
    auto &entry = counts[e->target];
    entry.first++;
    if (inLoop) entry.second = true;
    return;
  }
  if (e->kind == "assign") {
    countGlobalReadsExpr(e->left.get(), inLoop, counts, true);
    countGlobalReadsExpr(e->right.get(), inLoop, counts, false);
    return;
  }
  if ((e->kind == "unary" || e->kind == "update") && (e->op == "++" || e->op == "--")) {
    countGlobalReadsExpr(e->left.get(), inLoop, counts, true);
    return;
  }
  countGlobalReadsExpr(e->left.get(), inLoop, counts);
  countGlobalReadsExpr(e->right.get(), inLoop, counts);
  countGlobalReadsExpr(e->cond.get(), inLoop, counts);
  countGlobalReadsExpr(e->thenExpr.get(), inLoop, counts);
  countGlobalReadsExpr(e->elseExpr.get(), inLoop, counts);
  countGlobalReadsExpr(e->receiver.get(), inLoop, counts);
  for (const auto &a : e->args) countGlobalReadsExpr(a.get(), inLoop, counts);
  for (const auto &p : e->props) countGlobalReadsExpr(p.value.get(), inLoop, counts);
}

void countGlobalReadsStmts(llvm::ArrayRef<HirStmt> stmts, bool inLoop,
                           std::map<std::string, std::pair<uint32_t, bool>> &counts) {
  for (const auto &s : stmts) {
    const bool isLoop = inLoop || s.kind == "for" || s.kind == "while" ||
                        s.kind == "do_while" || s.kind == "for_of" || s.kind == "ecs_for_query";
    countGlobalReadsExpr(s.expr.get(), isLoop, counts);
    countGlobalReadsExpr(s.cond.get(), isLoop, counts);
    countGlobalReadsExpr(s.update.get(), isLoop, counts);
    if (s.init) countGlobalReadsStmts(llvm::ArrayRef<HirStmt>(*s.init), inLoop, counts);
    countGlobalReadsStmts(s.thenStmts, isLoop, counts);
    countGlobalReadsStmts(s.elseStmts, isLoop, counts);
    countGlobalReadsStmts(s.body, isLoop, counts);
    countGlobalReadsStmts(s.catchBody, isLoop, counts);
    countGlobalReadsStmts(s.finallyBody, isLoop, counts);
    for (const auto &c : s.cases) {
      countGlobalReadsExpr(c.test.get(), isLoop, counts);
      countGlobalReadsStmts(c.body, isLoop, counts);
    }
  }
}

void runPostInitImmutableGlobalHoisting(HirProgram &prog, HirSroaOptStats &stats) {
  if (prog.initOrder.empty() || prog.globals.empty()) return;

  std::set<std::string> initFnSet(prog.initOrder.begin(), prog.initOrder.end());
  std::set<std::string> writtenOutsideInit;
  for (const auto &fn : prog.functions) {
    if (initFnSet.count(fn.id)) continue;
    collectWrittenGlobalsStmts(fn.body, writtenOutsideInit);
  }

  // Identify immutable non-value globals guaranteed initialized at top-level of an initOrder fn
  // with no preceding try/return/throw.
  std::map<std::string, const HirGlobal *> postInitSafeGlobals;
  for (const auto &initId : prog.initOrder) {
    auto fit = prog.fnIndexById.find(initId);
    if (fit == prog.fnIndexById.end()) continue;
    const HirFunction &initFn = prog.functions[fit->second];
    for (size_t i = 0; i < initFn.body.size(); ++i) {
      const HirStmt &s = initFn.body[i];
      if (stmtContainsTryOrReturnOrThrow(s)) break;
      if (s.kind == "expr" && s.expr && s.expr->kind == "assign" &&
          (s.expr->op.empty() || s.expr->op == "=") &&
          s.expr->left && s.expr->left->kind == "global") {
        const std::string &gid = s.expr->left->target;
        const HirGlobal *g = prog.findGlobal(gid);
        bool mutableValueGlobal = false;
        if (isValueType(g->type, prog)) {
          const HirTypeDecl *gvtd = prog.findType(g->type);
          mutableValueGlobal = !gvtd || !prog.hasFrozenValueImmutability ||
                               !prog.immutableValueTypeIds.count(gvtd->id);
        }
        if (!g || g->mutableVar || writtenOutsideInit.count(gid) || g->type.empty() ||
            mutableValueGlobal || isSpanType(g->type) || isScratchSpanType(g->type)) {
          continue;
        }
        bool writtenAgain = false;
        for (const auto &otherInitId : prog.initOrder) {
          auto ofit = prog.fnIndexById.find(otherInitId);
          if (ofit == prog.fnIndexById.end()) continue;
          const HirFunction &ofn = prog.functions[ofit->second];
          size_t startJ = (otherInitId == initId) ? (i + 1) : 0;
          for (size_t j = startJ; j < ofn.body.size(); ++j) {
            if (otherInitId != initId) {
              std::set<std::string> w;
              collectWrittenGlobalsStmts(llvm::ArrayRef<HirStmt>(ofn.body[j]), w);
              if (w.count(gid)) { writtenAgain = true; break; }
            } else {
              std::set<std::string> w;
              collectWrittenGlobalsStmts(llvm::ArrayRef<HirStmt>(ofn.body[j]), w);
              if (w.count(gid)) { writtenAgain = true; break; }
            }
          }
          if (writtenAgain) break;
        }
        if (!writtenAgain) {
          postInitSafeGlobals[gid] = g;
        }
      }
    }
  }
  if (postInitSafeGlobals.empty()) return;

  // Compute transitive functions reachable from any `initOrder` function.
  std::set<std::string> reachableFromInit = initFnSet;
  std::vector<std::string> worklist(prog.initOrder.begin(), prog.initOrder.end());
  bool sawIndirect = false;
  while (!worklist.empty()) {
    std::string curId = std::move(worklist.back());
    worklist.pop_back();
    auto fit = prog.fnIndexById.find(curId);
    if (fit == prog.fnIndexById.end()) continue;
    std::set<std::string> nexts;
    collectCallGraphTargetsStmts(prog, prog.functions[fit->second].body, nexts, sawIndirect);
    for (const auto &nid : nexts) {
      if (reachableFromInit.insert(nid).second) worklist.push_back(nid);
    }
  }
  if (sawIndirect) return;

  uint32_t hoistSeq = 0;
  for (auto &fn : prog.functions) {
    if (reachableFromInit.count(fn.id)) continue;
    if (fn.kind == "gpu_kernel" || fn.kind == "ecs_system" || fn.kind == "module_init" ||
        fn.ecsSystem.has_value() || fn.gpuKernel.has_value()) {
      continue;
    }
    std::map<std::string, std::pair<uint32_t, bool>> readCounts;
    countGlobalReadsStmts(fn.body, /*inLoop=*/false, readCounts);
    std::map<std::string, std::unique_ptr<HirExpr>> replacements;
    std::vector<HirStmt> preamble;
    for (const auto &[gid, info] : readCounts) {
      const bool inLoop = info.second;
      const uint32_t count = info.first;
      if (!inLoop && count < 3) continue;
      auto pit = postInitSafeGlobals.find(gid);
      if (pit == postInitSafeGlobals.end()) continue;
      const HirGlobal *g = pit->second;
      std::string locName = "__hir_gcache_" + std::to_string(hoistSeq++);
      HirStmt vs;
      vs.kind = "var";
      vs.name = locName;
      vs.type = g->type;
      vs.mutableVar = false;
      vs.captured = false;
      vs.envSlot = -1;
      auto ge = std::make_unique<HirExpr>();
      ge->kind = "global";
      ge->target = gid;
      ge->type = g->type;
      ge->span = fn.span;
      vs.expr = std::move(ge);
      vs.span = fn.span;
      preamble.push_back(std::move(vs));
      replacements[gid] = makeLocalExpr(locName, g->type, fn.span);
      stats.hoistedGlobals++;
    }
    if (!preamble.empty()) {
      uint32_t dummy = 0;
      rewriteConstGlobalsInStmts(fn.body, replacements, dummy);
      preamble.reserve(preamble.size() + fn.body.size());
      for (auto &st : fn.body) preamble.push_back(std::move(st));
      fn.body = std::move(preamble);
    }
  }
}

// ============================================================================
// Phase 2: `@value` & Monomorphic Leaf Method Inlining
// ============================================================================

bool hasBlockedInlineMarker(const HirFunction &fn) {
  for (const auto &m : fn.markers) {
    if (m == "hot" || m == "interpreted" || m == "interpreted:allow_hot_loop" ||
        m == "gpu_kernel" || m == "ecs_system" || m == "no_inline" || m == "system") {
      return true;
    }
  }
  return false;
}

void collectAllDescendantsHir(const HirProgram &prog, const std::string &typeId,
                              std::vector<const HirTypeDecl *> &out) {
  const auto *td = prog.findType(typeId);
  if (!td) return;
  out.push_back(td);
  for (const auto &cand : prog.types) {
    if (cand.baseClass == td->id || (!td->name.empty() && cand.baseClass == td->name)) {
      collectAllDescendantsHir(prog, cand.id, out);
    }
  }
}

bool resolveUniqueMethodTarget(const HirProgram &prog, const HirExpr *callE,
                               bool allowClassMethodInlining,
                               const HirFunction *&calleeOut,
                               bool &isValueOwnerOut) {
  calleeOut = nullptr;
  isValueOwnerOut = false;
  if (!callE || callE->kind != "method_call" || callE->optional || !callE->receiver) return false;
  std::string recvTy = callE->receiver->type;
  if (recvTy.empty() || recvTy.find('|') != std::string::npos) return false;
  const HirTypeDecl *ownerTd = prog.findType(!callE->ownerType.empty() ? callE->ownerType : recvTy);
  if (!ownerTd) ownerTd = prog.findType(recvTy);
  if (!ownerTd) return false;

  const bool isVal = (ownerTd->kind == "value" || ownerTd->kind == "struct_lit");
  if (!isVal && !allowClassMethodInlining) return false;
  if (!isVal && ownerTd->kind != "class") return false;

  std::string uniqueFnId = callE->target;
  if (callE->vtableSlot >= 0) {
    std::vector<const HirTypeDecl *> desc;
    collectAllDescendantsHir(prog, ownerTd->id, desc);
    std::set<std::string> fnIds;
    for (const auto *d : desc) {
      for (const auto &m : d->methods) {
        if (m.kind == "method" && m.vtableSlot == callE->vtableSlot && !m.functionId.empty()) {
          fnIds.insert(m.functionId);
        }
      }
    }
    if (fnIds.size() > 1) return false;
    if (fnIds.size() == 1) uniqueFnId = *fnIds.begin();
  }
  if (uniqueFnId.empty()) return false;
  const HirFunction *callee = prog.findFunction(uniqueFnId);
  if (!callee || callee->kind != "method" || callee->exported || callee->isAbi ||
      callee->needsEnv || !callee->captures.empty() || !callee->ownEnvSlots.empty() ||
      hasBlockedInlineMarker(*callee)) {
    return false;
  }
  const size_t mOff = (!callee->params.empty() && callee->params[0].name == "this") ? 1u : 0u;
  if ((callee->params.size() - mOff) != callE->args.size()) return false;
  for (const auto &p : callee->params) {
    if (p.captured || p.envSlot >= 0 || p.defaultVal != nullptr || p.optional) return false;
  }
  calleeOut = callee;
  isValueOwnerOut = isVal;
  return true;
}

bool resolveDirectLeafFunctionTarget(const HirProgram &prog, const HirExpr *callE,
                                     bool allowFreeFnInlining,
                                     const HirFunction *&calleeOut) {
  calleeOut = nullptr;
  if (!allowFreeFnInlining || !callE || callE->kind != "call" || callE->optional ||
      callE->target.empty()) {
    return false;
  }
  const HirFunction *callee = prog.findFunction(callE->target);
  if (!callee || callee->kind != "function" || callee->exported || callee->isAbi ||
      callee->needsEnv || !callee->captures.empty() || !callee->ownEnvSlots.empty() ||
      callee->ecsSystem.has_value() || callee->gpuKernel.has_value() ||
      llvm::StringRef(callee->id).starts_with("p4:m_") ||
      hasBlockedInlineMarker(*callee)) {
    return false;
  }
  if (callee->params.size() != callE->args.size()) return false;
  for (const auto &pm : callee->params) {
    if (pm.captured || pm.envSlot >= 0 || pm.defaultVal != nullptr) return false;
  }
  calleeOut = callee;
  return true;
}

bool isSideEffectFreeScalarExpr(const HirExpr *e, uint32_t &nodes) {
  if (!e) return false;
  if (++nodes > 48) return false;
  llvm::StringRef k = e->kind;
  if (k == "int_lit" || k == "float_lit" || k == "bool_lit" || k == "local" || k == "this") {
    return true;
  }
  if (k == "prop_get" && !e->optional && e->target.empty() && e->receiver) {
    return isSideEffectFreeScalarExpr(e->receiver.get(), nodes);
  }
  if (k == "unary" && (e->op == "!" || e->op == "-" || e->op == "+" || e->op == "~")) {
    return isSideEffectFreeScalarExpr(e->left.get(), nodes);
  }
  if (k == "cast" && e->left) {
    return isSideEffectFreeScalarExpr(e->left.get(), nodes);
  }
  if (k == "convert" && e->left &&
      (e->convKind == "wrap" || e->convKind == "widen" || e->convKind == "reinterpret" ||
       e->type == "f32" || e->type == "f64" || e->type == "number")) {
    return isSideEffectFreeScalarExpr(e->left.get(), nodes);
  }
  if (k == "binary" && e->left && e->right) {
    bool isFloat = (e->type == "f32" || e->type == "f64" || e->type == "number");
    if (!isFloat && (e->op == "/" || e->op == "%" || e->op == "**" ||
                     e->op == "<<" || e->op == ">>" || e->op == ">>>")) {
      return false;
    }
    return isSideEffectFreeScalarExpr(e->left.get(), nodes) &&
           isSideEffectFreeScalarExpr(e->right.get(), nodes);
  }
  if (k == "ternary" && e->cond && e->thenExpr && e->elseExpr) {
    return isSideEffectFreeScalarExpr(e->cond.get(), nodes) &&
           isSideEffectFreeScalarExpr(e->thenExpr.get(), nodes) &&
           isSideEffectFreeScalarExpr(e->elseExpr.get(), nodes);
  }
  return false;
}

const HirExpr *extractSingleReturnExpr(const std::vector<HirStmt> &stmts) {
  const std::vector<HirStmt> *cur = &stmts;
  while (cur->size() == 1 && (*cur)[0].kind == "block") {
    cur = &(*cur)[0].body;
  }
  if (cur->size() == 1 && (*cur)[0].kind == "return" && (*cur)[0].expr) {
    return (*cur)[0].expr.get();
  }
  return nullptr;
}

void runNormalizeBranchReturnFunctions(HirProgram &prog) {
  for (auto &fn : prog.functions) {
    if ((fn.kind != "function" && fn.kind != "method") || fn.needsEnv ||
        !fn.captures.empty() || !fn.ownEnvSlots.empty() || hasBlockedInlineMarker(fn)) {
      continue;
    }
    if (fn.body.size() < 2 || fn.body.size() > 6) continue;
    llvm::StringRef rt = llvm::StringRef(fn.returnType).trim();
    if (!(rt == "i8" || rt == "u8" || rt == "i16" || rt == "u16" || rt == "i32" || rt == "u32" ||
          rt == "i64" || rt == "u64" || rt == "f32" || rt == "f64" || rt == "number" ||
          rt == "bool" || rt == "boolean")) {
      continue;
    }
    if (fn.body.back().kind != "return" || !fn.body.back().expr) continue;
    uint32_t totalNodes = 0;
    if (!isSideEffectFreeScalarExpr(fn.body.back().expr.get(), totalNodes)) continue;
    bool allIfReturn = true;
    for (size_t i = 0; i + 1 < fn.body.size(); ++i) {
      const HirStmt &st = fn.body[i];
      if (st.kind != "if" || !st.elseStmts.empty() || !st.cond) {
        allIfReturn = false;
        break;
      }
      const HirExpr *retE = extractSingleReturnExpr(st.thenStmts);
      if (!retE || !isSideEffectFreeScalarExpr(st.cond.get(), totalNodes) ||
          !isSideEffectFreeScalarExpr(retE, totalNodes)) {
        allIfReturn = false;
        break;
      }
    }
    if (!allIfReturn || totalNodes > 48) continue;

    std::unique_ptr<HirExpr> acc = cloneExpr(fn.body.back().expr.get());
    for (size_t idx = fn.body.size() - 1; idx-- > 0;) {
      const HirStmt &st = fn.body[idx];
      const HirExpr *thenE = extractSingleReturnExpr(st.thenStmts);
      auto te = std::make_unique<HirExpr>();
      te->kind = "ternary";
      te->type = fn.returnType;
      te->cond = cloneExpr(st.cond.get());
      te->thenExpr = cloneExpr(thenE);
      te->elseExpr = std::move(acc);
      te->span = st.span;
      acc = std::move(te);
    }
    HirStmt retSt;
    retSt.kind = "return";
    retSt.expr = std::move(acc);
    retSt.span = fn.body.front().span;
    fn.body.clear();
    fn.body.push_back(std::move(retSt));
  }
}

bool exprIsInlineSafeNoLoopsOrEnv(const HirExpr *e, const std::string &selfFnId, uint32_t &nodes) {
  if (!e) return true;
  if (++nodes > 64) return false;
  const llvm::StringRef k = e->kind;
  if (k == "env_var" || k == "closure" || k == "fn_ref" || k == "call_indirect" ||
      k == "opt_call" || k == "super_ctor" || k == "super_method" ||
      k == "scratch_op" || k == "byte_op" || k == "ecs_cmd" ||
      (k == "seq" && llvm::StringRef(e->op).starts_with("console.")) ||
      (((k == "binary" && (e->op == "/" || e->op == "%")) ||
        (k == "assign" && (e->op == "/=" || e->op == "%="))) &&
       e->type != "f64" && e->type != "number" && e->type != "f32" && e->type != "f16")) {
    return false;
  }
  if ((k == "call" || k == "method_call" || k == "new") && e->target == selfFnId) return false;
  if (k == "assign" && e->left && e->left->kind == "this") return false;
  if (!exprIsInlineSafeNoLoopsOrEnv(e->left.get(), selfFnId, nodes)) return false;
  if (!exprIsInlineSafeNoLoopsOrEnv(e->right.get(), selfFnId, nodes)) return false;
  if (!exprIsInlineSafeNoLoopsOrEnv(e->cond.get(), selfFnId, nodes)) return false;
  if (!exprIsInlineSafeNoLoopsOrEnv(e->thenExpr.get(), selfFnId, nodes)) return false;
  if (!exprIsInlineSafeNoLoopsOrEnv(e->elseExpr.get(), selfFnId, nodes)) return false;
  if (!exprIsInlineSafeNoLoopsOrEnv(e->receiver.get(), selfFnId, nodes)) return false;
  for (const auto &a : e->args) if (!exprIsInlineSafeNoLoopsOrEnv(a.get(), selfFnId, nodes)) return false;
  for (const auto &p : e->props) if (!exprIsInlineSafeNoLoopsOrEnv(p.value.get(), selfFnId, nodes)) return false;
  return true;
}

bool exprModifiesParam(const HirExpr *e, const std::set<std::string> &paramNames) {
  if (!e) return false;
  if (e->kind == "assign" && e->left && e->left->kind == "local" && paramNames.count(e->left->name)) return true;
  if (e->kind == "prop_set" && e->receiver && e->receiver->kind == "local" && paramNames.count(e->receiver->name)) return true;
  if (e->kind == "assign" && e->left && e->left->kind == "prop_get" &&
      e->left->receiver && e->left->receiver->kind == "local" && paramNames.count(e->left->receiver->name)) return true;
  if ((e->kind == "unary" || e->kind == "update") && (e->op == "++" || e->op == "--") &&
      e->left && e->left->kind == "local" && paramNames.count(e->left->name)) return true;
  if (exprModifiesParam(e->left.get(), paramNames)) return true;
  if (exprModifiesParam(e->right.get(), paramNames)) return true;
  if (exprModifiesParam(e->cond.get(), paramNames)) return true;
  if (exprModifiesParam(e->thenExpr.get(), paramNames)) return true;
  if (exprModifiesParam(e->elseExpr.get(), paramNames)) return true;
  if (exprModifiesParam(e->receiver.get(), paramNames)) return true;
  for (const auto &a : e->args) if (exprModifiesParam(a.get(), paramNames)) return true;
  for (const auto &p : e->props) if (exprModifiesParam(p.value.get(), paramNames)) return true;
  return false;
}

bool isSingleExprMethodBody(const HirProgram &prog, const HirFunction &fn) {
  if (fn.body.size() != 1 || fn.body[0].kind != "return" || !fn.body[0].expr) return false;
  const HirExpr *retE = fn.body[0].expr.get();
  if (retE->kind == "local" && isValueType(retE->type, prog)) return false;
  uint32_t nodes = 0;
  if (!exprIsInlineSafeNoLoopsOrEnv(retE, fn.id, nodes) || nodes > 36) return false;
  std::set<std::string> pnames;
  for (const auto &p : fn.params) pnames.insert(p.name);
  return !exprModifiesParam(retE, pnames);
}

bool stmtHasReturnOrUnsupported(const HirStmt &s, const std::string &selfFnId, uint32_t &stmtCnt, uint32_t &nodeCnt) {
  if (++stmtCnt > 14) return true;
  if (s.captured || (s.kind == "var" && s.envSlot >= 0) || s.freshEnv) return true;
  if (s.kind == "return" || s.kind == "try" || s.kind == "throw" ||
      s.kind == "for" || s.kind == "while" || s.kind == "do_while" ||
      s.kind == "for_of" || s.kind == "ecs_for_query" || s.kind == "switch" ||
      s.kind == "break" || s.kind == "continue" || s.kind == "labeled" || s.kind == "scratch_scope") {
    return true;
  }
  if (!exprIsInlineSafeNoLoopsOrEnv(s.expr.get(), selfFnId, nodeCnt)) return true;
  if (!exprIsInlineSafeNoLoopsOrEnv(s.cond.get(), selfFnId, nodeCnt)) return true;
  if (!exprIsInlineSafeNoLoopsOrEnv(s.update.get(), selfFnId, nodeCnt)) return true;
  for (const auto &ts : s.thenStmts) if (stmtHasReturnOrUnsupported(ts, selfFnId, stmtCnt, nodeCnt)) return true;
  for (const auto &es : s.elseStmts) if (stmtHasReturnOrUnsupported(es, selfFnId, stmtCnt, nodeCnt)) return true;
  for (const auto &bs : s.body) if (stmtHasReturnOrUnsupported(bs, selfFnId, stmtCnt, nodeCnt)) return true;
  return false;
}

bool isStraightLineMultiStmtLeafMethod(const HirFunction &fn, bool &hasTailReturnExprOut) {
  hasTailReturnExprOut = false;
  if (fn.body.empty() || fn.body.size() > 14) return false;
  uint32_t stmtCnt = 0, nodeCnt = 0;
  size_t checkEnd = fn.body.size();
  if (fn.body.back().kind == "return") {
    checkEnd = fn.body.size() - 1;
    hasTailReturnExprOut = (fn.body.back().expr != nullptr);
    if (hasTailReturnExprOut && !exprIsInlineSafeNoLoopsOrEnv(fn.body.back().expr.get(), fn.id, nodeCnt)) {
      return false;
    }
  }
  for (size_t i = 0; i < checkEnd; ++i) {
    if (stmtHasReturnOrUnsupported(fn.body[i], fn.id, stmtCnt, nodeCnt)) return false;
  }
  return nodeCnt <= 64;
}

void substituteExprBindings(
    std::unique_ptr<HirExpr> &e,
    const HirExpr *thisReplacement,
    const std::map<std::string, const HirExpr *> &localReplacements) {
  if (!e) return;
  if (e->kind == "this" && thisReplacement) {
    HirSpan sp = e->span;
    e = cloneExpr(thisReplacement);
    e->span = sp;
    return;
  }
  if (e->kind == "local") {
    auto it = localReplacements.find(e->name);
    if (it != localReplacements.end() && it->second) {
      HirSpan sp = e->span;
      e = cloneExpr(it->second);
      e->span = sp;
      return;
    }
  }
  substituteExprBindings(e->left, thisReplacement, localReplacements);
  substituteExprBindings(e->right, thisReplacement, localReplacements);
  substituteExprBindings(e->cond, thisReplacement, localReplacements);
  substituteExprBindings(e->thenExpr, thisReplacement, localReplacements);
  substituteExprBindings(e->elseExpr, thisReplacement, localReplacements);
  substituteExprBindings(e->receiver, thisReplacement, localReplacements);
  for (auto &a : e->args) substituteExprBindings(a, thisReplacement, localReplacements);
  for (auto &p : e->props) substituteExprBindings(p.value, thisReplacement, localReplacements);
}

void renameAndSubstStmts(
    std::vector<HirStmt> &stmts,
    const HirExpr *thisReplacement,
    std::map<std::string, std::unique_ptr<HirExpr>> &ownedSubs,
    std::map<std::string, const HirExpr *> &activeSubs,
    const std::string &prefix) {
  for (auto &s : stmts) {
    if (s.kind == "var" && !s.name.empty()) {
      substituteExprBindings(s.expr, thisReplacement, activeSubs);
      std::string newName = prefix + s.name;
      auto loc = makeLocalExpr(newName, s.type, s.span);
      activeSubs[s.name] = loc.get();
      ownedSubs[newName] = std::move(loc);
      s.name = newName;
      continue;
    }
    substituteExprBindings(s.expr, thisReplacement, activeSubs);
    substituteExprBindings(s.cond, thisReplacement, activeSubs);
    substituteExprBindings(s.update, thisReplacement, activeSubs);
    if (!s.thenStmts.empty()) {
      auto subCopy = activeSubs;
      renameAndSubstStmts(s.thenStmts, thisReplacement, ownedSubs, subCopy, prefix);
    }
    if (!s.elseStmts.empty()) {
      auto subCopy = activeSubs;
      renameAndSubstStmts(s.elseStmts, thisReplacement, ownedSubs, subCopy, prefix);
    }
    if (!s.body.empty()) {
      auto subCopy = activeSubs;
      renameAndSubstStmts(s.body, thisReplacement, ownedSubs, subCopy, prefix);
    }
  }
}

bool isTrivialPureDupSafe(const HirExpr *e) {
  return e && (e->kind == "local" || e->kind == "this" || isPureScalarLiteral(e));
}

bool isSimpleLocalElemGet(const HirExpr *e, const HirFunction &callee) {
  if (!e || e->kind != "elem_get" || e->optional || !e->receiver) return false;
  bool recvOk = (e->receiver->kind == "local") ||
                (e->receiver->kind == "prop_get" && !e->receiver->optional &&
                 e->receiver->target.empty() && e->receiver->receiver &&
                 e->receiver->receiver->kind == "this");
  if (!recvOk) return false;
  const HirExpr *idx = !e->args.empty() ? e->args[0].get() : e->right.get();
  if (!idx || (idx->kind != "local" && idx->kind != "int_lit")) return false;
  for (const auto &st : callee.body) {
    auto hasCallOrElem = [](const auto &self, const HirExpr *ex) -> bool {
      if (!ex) return false;
      if (ex->kind == "call" || ex->kind == "method_call" || ex->kind == "new" ||
          ex->kind == "arr_op" || ex->kind == "elem_set") return true;
      if (self(self, ex->left.get()) || self(self, ex->right.get()) ||
          self(self, ex->cond.get()) || self(self, ex->thenExpr.get()) ||
          self(self, ex->elseExpr.get()) || self(self, ex->receiver.get())) return true;
      for (const auto &a : ex->args) if (self(self, a.get())) return true;
      return false;
    };
    if (hasCallOrElem(hasCallOrElem, st.expr.get()) || hasCallOrElem(hasCallOrElem, st.cond.get())) {
      return false;
    }
    for (const auto &ts : st.thenStmts) {
      if (hasCallOrElem(hasCallOrElem, ts.expr.get()) || hasCallOrElem(hasCallOrElem, ts.cond.get())) return false;
    }
    for (const auto &es : st.elseStmts) {
      if (hasCallOrElem(hasCallOrElem, es.expr.get()) || hasCallOrElem(hasCallOrElem, es.cond.get())) return false;
    }
  }
  return true;
}

void inlineExprCallsWithHoist(
    const HirProgram &prog,
    const HirFunction &callerFn,
    std::unique_ptr<HirExpr> &e,
    bool allowClassMethodInlining,
    bool canHoistStmts,
    std::vector<HirStmt> &hoistedOut,
    uint32_t &tmpCounter,
    uint32_t &inlinedCount) {
  if (!e) return;

  if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
    inlineExprCallsWithHoist(prog, callerFn, e->left, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
    inlineExprCallsWithHoist(prog, callerFn, e->right, allowClassMethodInlining, false, hoistedOut, tmpCounter, inlinedCount);
    return;
  }
  if (e->kind == "nullish") {
    inlineExprCallsWithHoist(prog, callerFn, e->left, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
    inlineExprCallsWithHoist(prog, callerFn, e->right, allowClassMethodInlining, false, hoistedOut, tmpCounter, inlinedCount);
    return;
  }
  if (e->kind == "ternary") {
    inlineExprCallsWithHoist(prog, callerFn, e->cond, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
    inlineExprCallsWithHoist(prog, callerFn, e->thenExpr, allowClassMethodInlining, false, hoistedOut, tmpCounter, inlinedCount);
    inlineExprCallsWithHoist(prog, callerFn, e->elseExpr, allowClassMethodInlining, false, hoistedOut, tmpCounter, inlinedCount);
    return;
  }
  if (e->kind == "assign" && (e->op == "||=" || e->op == "&&=" || e->op == ("??" "="))) {
    inlineExprCallsWithHoist(prog, callerFn, e->left, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
    inlineExprCallsWithHoist(prog, callerFn, e->right, allowClassMethodInlining, false, hoistedOut, tmpCounter, inlinedCount);
    return;
  }

  inlineExprCallsWithHoist(prog, callerFn, e->receiver, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
  inlineExprCallsWithHoist(prog, callerFn, e->left, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
  inlineExprCallsWithHoist(prog, callerFn, e->right, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
  for (auto &a : e->args) {
    inlineExprCallsWithHoist(prog, callerFn, a, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
  }
  for (auto &p : e->props) {
    inlineExprCallsWithHoist(prog, callerFn, p.value, allowClassMethodInlining, canHoistStmts, hoistedOut, tmpCounter, inlinedCount);
  }

  if (e->kind != "method_call" && e->kind != "call") return;
  const bool isMethodCall = (e->kind == "method_call");
  const HirFunction *callee = nullptr;
  bool isValOwner = false;
  if (isMethodCall) {
    if (!resolveUniqueMethodTarget(prog, e.get(), allowClassMethodInlining, callee, isValOwner)) return;
  } else {
    if (!resolveDirectLeafFunctionTarget(prog, e.get(), allowClassMethodInlining, callee)) return;
  }
  if (!callee || callee->id == callerFn.id) return;
  // Never inline a `@fast_math` callee into a strict IEEE-754 caller!
  if (callee->isFastMath() && !callerFn.isFastMath()) return;

  if (isMethodCall && !isValOwner) {
    auto exprHasNew = [](const auto &self, const HirExpr *ex) -> bool {
      if (!ex) return false;
      if (ex->kind == "new") return true;
      if (self(self, ex->left.get()) || self(self, ex->right.get()) ||
          self(self, ex->cond.get()) || self(self, ex->thenExpr.get()) ||
          self(self, ex->elseExpr.get()) || self(self, ex->receiver.get())) return true;
      for (const auto &a : ex->args) if (self(self, a.get())) return true;
      for (const auto &pr : ex->props) if (self(self, pr.value.get())) return true;
      return false;
    };
    for (const auto &bs : callee->body) {
      if (exprHasNew(exprHasNew, bs.expr.get()) || exprHasNew(exprHasNew, bs.cond.get())) return;
    }
  }
  if (isSingleExprMethodBody(prog, *callee)) {
    bool allTrivial = !isMethodCall || isTrivialPureDupSafe(e->receiver.get());
    for (const auto &a : e->args) {
      if (!isTrivialPureDupSafe(a.get())) allTrivial = false;
    }
    if (!allTrivial && !canHoistStmts) return;

    std::vector<std::unique_ptr<HirExpr>> ownedLocals;
    const HirExpr *thisSub = isMethodCall ? e->receiver.get() : nullptr;
    if (isMethodCall && !isTrivialPureDupSafe(thisSub)) {
      std::string tName = "__hir_this_" + std::to_string(tmpCounter++);
      std::string tType = e->receiver->type;
      HirStmt vs;
      vs.kind = "var";
      vs.name = tName;
      vs.type = tType;
      vs.mutableVar = false;
      vs.expr = std::move(e->receiver);
      vs.span = e->span;
      hoistedOut.push_back(std::move(vs));
      ownedLocals.push_back(makeLocalExpr(tName, tType, e->span));
      thisSub = ownedLocals.back().get();
    }

    const size_t mOff = (isMethodCall && !callee->params.empty() && callee->params[0].name == "this") ? 1u : 0u;
    std::map<std::string, const HirExpr *> paramSubs;
    if (mOff == 1u && thisSub) paramSubs["this"] = thisSub;
    for (size_t i = 0; i + mOff < callee->params.size() && i < e->args.size(); ++i) {
      const auto &cp = callee->params[mOff + i];
      const HirExpr *argSub = e->args[i].get();
      if (!isTrivialPureDupSafe(argSub)) {
        std::string aName = "__hir_arg_" + std::to_string(tmpCounter++);
        std::string aType = cp.type;
        HirStmt vs;
        vs.kind = "var";
        vs.name = aName;
        vs.type = aType;
        vs.mutableVar = false;
        vs.expr = std::move(e->args[i]);
        vs.span = e->span;
        hoistedOut.push_back(std::move(vs));
        ownedLocals.push_back(makeLocalExpr(aName, aType, e->span));
        argSub = ownedLocals.back().get();
      }
      paramSubs[cp.name] = argSub;
    }

    auto bodyExpr = cloneExpr(callee->body[0].expr.get());
    substituteExprBindings(bodyExpr, thisSub, paramSubs);
    bodyExpr->span = e->span;
    if (!isMethodCall || !isValOwner) {
      if (canHoistStmts) {
        HirStmt ft;
        ft.kind = "fuel_tick";
        ft.span = callee->span;
        hoistedOut.push_back(std::move(ft));
      } else {
        auto ft = std::make_unique<HirExpr>();
        ft->kind = "fuel_tick";
        ft->type = bodyExpr->type;
        ft->left = std::move(bodyExpr);
        ft->span = callee->span;
        bodyExpr = std::move(ft);
      }
    }
    e = std::move(bodyExpr);
    inlinedCount++;
    return;
  }

  bool hasTailRet = false;
  if (canHoistStmts && isStraightLineMultiStmtLeafMethod(*callee, hasTailRet)) {
    const std::string pfx = "__hir_m" + std::to_string(tmpCounter++) + "_";
    std::unique_ptr<HirExpr> keptElemRecv;
    std::unique_ptr<HirExpr> thisLocExpr;
    const HirExpr *thisSub = nullptr;

    if (!isMethodCall) {
      thisSub = nullptr;
    } else if (isSimpleLocalElemGet(e->receiver.get(), *callee)) {
      keptElemRecv = std::move(e->receiver);
      thisSub = keptElemRecv.get();
    } else if (isTrivialPureDupSafe(e->receiver.get())) {
      keptElemRecv = std::move(e->receiver);
      thisSub = keptElemRecv.get();
    } else {
      std::string tName = pfx + "this";
      std::string tType = e->receiver->type;
      HirStmt vs;
      vs.kind = "var";
      vs.name = tName;
      vs.type = tType;
      vs.mutableVar = false;
      vs.expr = std::move(e->receiver);
      vs.span = e->span;
      hoistedOut.push_back(std::move(vs));
      thisLocExpr = makeLocalExpr(tName, tType, e->span);
      thisSub = thisLocExpr.get();
    }

    const size_t mOff = (isMethodCall && !callee->params.empty() && callee->params[0].name == "this") ? 1u : 0u;
    std::map<std::string, std::unique_ptr<HirExpr>> ownedSubs;
    std::map<std::string, const HirExpr *> activeSubs;
    if (mOff == 1u && thisSub) activeSubs["this"] = thisSub;
    for (size_t i = 0; i + mOff < callee->params.size() && i < e->args.size(); ++i) {
      const auto &cp = callee->params[mOff + i];
      std::string aName = pfx + "p_" + cp.name;
      std::string aType = cp.type;
      HirStmt vs;
      vs.kind = "var";
      vs.name = aName;
      vs.type = aType;
      vs.mutableVar = true;
      vs.expr = std::move(e->args[i]);
      vs.span = e->span;
      hoistedOut.push_back(std::move(vs));
      auto loc = makeLocalExpr(aName, aType, e->span);
      activeSubs[cp.name] = loc.get();
      ownedSubs[aName] = std::move(loc);
    }

    if (!isMethodCall || !isValOwner) {
      HirStmt ft;
      ft.kind = "fuel_tick";
      ft.span = callee->span;
      hoistedOut.push_back(std::move(ft));
    }

    size_t copyEnd = callee->body.size();
    if (callee->body.back().kind == "return") copyEnd--;
    std::vector<HirStmt> inlStmts;
    inlStmts.reserve(copyEnd);
    for (size_t i = 0; i < copyEnd; ++i) inlStmts.push_back(cloneStmt(callee->body[i]));
    renameAndSubstStmts(inlStmts, thisSub, ownedSubs, activeSubs, pfx);
    for (auto &st : inlStmts) hoistedOut.push_back(std::move(st));

    if (hasTailRet) {
      auto retClone = cloneExpr(callee->body.back().expr.get());
      substituteExprBindings(retClone, thisSub, activeSubs);
      std::string rName = pfx + "ret";
      std::string rType = e->type;
      HirStmt rs;
      rs.kind = "var";
      rs.name = rName;
      rs.type = rType;
      rs.mutableVar = false;
      rs.expr = std::move(retClone);
      rs.span = e->span;
      hoistedOut.push_back(std::move(rs));
      e = makeLocalExpr(rName, rType, e->span);
    } else {
      e = makeDefaultLiteralForType("void", e->span);
      e->kind = "undef";
      e->type = "void";
    }
    inlinedCount++;
  }
}

void inlineCallsInStmtList(
    const HirProgram &prog,
    const HirFunction &callerFn,
    std::vector<HirStmt> &stmts,
    bool allowClassMethodInlining,
    uint32_t &tmpCounter,
    uint32_t &inlinedCount) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size() + 8);
  for (auto &s : stmts) {
    if (s.kind == "var" || s.kind == "expr" || s.kind == "return") {
      std::vector<HirStmt> hoisted;
      inlineExprCallsWithHoist(prog, callerFn, s.expr, allowClassMethodInlining, true, hoisted, tmpCounter, inlinedCount);
      for (auto &hs : hoisted) out.push_back(std::move(hs));
      if (s.kind == "expr" && s.expr && s.expr->kind == "undef") continue;
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "if") {
      std::vector<HirStmt> hoisted;
      inlineExprCallsWithHoist(prog, callerFn, s.cond, allowClassMethodInlining, true, hoisted, tmpCounter, inlinedCount);
      for (auto &hs : hoisted) out.push_back(std::move(hs));
      inlineCallsInStmtList(prog, callerFn, s.thenStmts, allowClassMethodInlining, tmpCounter, inlinedCount);
      inlineCallsInStmtList(prog, callerFn, s.elseStmts, allowClassMethodInlining, tmpCounter, inlinedCount);
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "for") {
      if (s.init) {
        std::vector<HirStmt> initVec;
        initVec.push_back(std::move(*s.init));
        inlineCallsInStmtList(prog, callerFn, initVec, allowClassMethodInlining, tmpCounter, inlinedCount);
        if (initVec.size() == 1) {
          *s.init = std::move(initVec[0]);
        } else {
          for (size_t k = 0; k + 1 < initVec.size(); ++k) out.push_back(std::move(initVec[k]));
          *s.init = std::move(initVec.back());
        }
      }
      std::vector<HirStmt> noHoist;
      inlineExprCallsWithHoist(prog, callerFn, s.cond, allowClassMethodInlining, false, noHoist, tmpCounter, inlinedCount);
      inlineExprCallsWithHoist(prog, callerFn, s.update, allowClassMethodInlining, false, noHoist, tmpCounter, inlinedCount);
      inlineCallsInStmtList(prog, callerFn, s.body, allowClassMethodInlining, tmpCounter, inlinedCount);
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "while" || s.kind == "do_while") {
      std::vector<HirStmt> noHoist;
      inlineExprCallsWithHoist(prog, callerFn, s.cond, allowClassMethodInlining, false, noHoist, tmpCounter, inlinedCount);
      inlineCallsInStmtList(prog, callerFn, s.body, allowClassMethodInlining, tmpCounter, inlinedCount);
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "block" || s.kind == "labeled" || s.kind == "scratch_scope" ||
        s.kind == "for_of" || s.kind == "ecs_for_query") {
      std::vector<HirStmt> noHoist;
      inlineExprCallsWithHoist(prog, callerFn, s.expr, allowClassMethodInlining, false, noHoist, tmpCounter, inlinedCount);
      inlineCallsInStmtList(prog, callerFn, s.body, allowClassMethodInlining, tmpCounter, inlinedCount);
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "try") {
      inlineCallsInStmtList(prog, callerFn, s.body, allowClassMethodInlining, tmpCounter, inlinedCount);
      inlineCallsInStmtList(prog, callerFn, s.catchBody, allowClassMethodInlining, tmpCounter, inlinedCount);
      inlineCallsInStmtList(prog, callerFn, s.finallyBody, allowClassMethodInlining, tmpCounter, inlinedCount);
      out.push_back(std::move(s));
      continue;
    }
    if (s.kind == "switch") {
      std::vector<HirStmt> hoisted;
      inlineExprCallsWithHoist(prog, callerFn, s.expr, allowClassMethodInlining, true, hoisted, tmpCounter, inlinedCount);
      for (auto &hs : hoisted) out.push_back(std::move(hs));
      for (auto &cs : s.cases) {
        inlineCallsInStmtList(prog, callerFn, cs.body, allowClassMethodInlining, tmpCounter, inlinedCount);
      }
      out.push_back(std::move(s));
      continue;
    }
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

// ============================================================================
// Simple Constructor Analyzer (Shared by Aggregate SROA & Struct Array SoA)
// ============================================================================

struct CtorExpansionPlan {
  const HirTypeDecl *td = nullptr;
  std::vector<const HirField *> orderedFields;
  const HirFunction *ctorFn = nullptr;
  bool isDirectIdentityCtor = false;
};

bool analyzeSimpleSroaType(const HirProgram &prog, llvm::StringRef typeName,
                           bool allowClassTypes, CtorExpansionPlan &planOut) {
  planOut = {};
  if (typeName.empty() || typeName.find('|') != llvm::StringRef::npos) return false;
  const HirTypeDecl *td = prog.findType(typeName);
  if (!td) return false;
  const bool isVal = (td->kind == "value" || td->kind == "struct_lit");
  if (!isVal && (!allowClassTypes || td->kind != "class")) return false;
  if (!td->baseClass.empty() || td->isAbi || td->fields.empty() || td->fields.size() > 8) return false;

  for (const auto &cand : prog.types) {
    if (&cand != td && (cand.baseClass == td->id || (!td->name.empty() && cand.baseClass == td->name))) {
      return false;
    }
  }

  const size_t K = td->fields.size();
  std::vector<const HirField *> fieldsByIdx(K, nullptr);
  for (const auto &f : td->fields) {
    if (f.isStatic || f.index < 0 || static_cast<size_t>(f.index) >= K || fieldsByIdx[f.index] != nullptr) {
      return false;
    }
    fieldsByIdx[f.index] = &f;
  }

  planOut.td = td;
  planOut.orderedFields = std::move(fieldsByIdx);

  if (td->constructorId.empty()) {
    planOut.isDirectIdentityCtor = false;
    return true;
  }
  const HirFunction *ctor = prog.findFunction(td->constructorId);
  if (!ctor || ctor->needsEnv || !ctor->captures.empty() || !ctor->ownEnvSlots.empty() ||
      hasBlockedInlineMarker(*ctor) || ctor->body.size() > 16) {
    return false;
  }
  for (const auto &p : ctor->params) {
    if (p.captured || p.envSlot >= 0 || p.defaultVal != nullptr) return false;
  }

  auto exprUsesRawThis = [&](const auto &self, const HirExpr *ex) -> bool {
    if (!ex) return false;
    if (ex->kind == "this") return true;
    if ((ex->kind == "prop_get" || ex->kind == "prop_set") && !ex->optional && ex->target.empty() &&
        ex->receiver && ex->receiver->kind == "this") {
      return self(self, ex->right.get()) || self(self, ex->left.get());
    }
    if (self(self, ex->left.get()) || self(self, ex->right.get()) ||
        self(self, ex->cond.get()) || self(self, ex->thenExpr.get()) ||
        self(self, ex->elseExpr.get()) || self(self, ex->receiver.get())) return true;
    for (const auto &a : ex->args) if (self(self, a.get())) return true;
    for (const auto &pr : ex->props) if (self(self, pr.value.get())) return true;
    return false;
  };

  uint32_t nodes = 0;
  bool seenTrailingReturn = false;
  std::vector<const HirStmt *> effBody;
  effBody.reserve(ctor->body.size());
  for (const auto &st : ctor->body) {
    if (st.kind == "empty") continue;
    if (seenTrailingReturn) return false;
    if (st.kind == "return" && (!st.expr || st.expr->kind == "this")) {
      seenTrailingReturn = true;
      continue;
    }
    if (st.kind == "var" && !st.captured && st.envSlot < 0) {
      if (!exprIsInlineSafeNoLoopsOrEnv(st.expr.get(), ctor->id, nodes)) return false;
      if (exprUsesRawThis(exprUsesRawThis, st.expr.get())) return false;
      effBody.push_back(&st);
      continue;
    }
    if (st.kind == "expr" && st.expr) {
      const HirExpr *ex = st.expr.get();
      bool isFieldAssign = false;
      if (ex->kind == "prop_set" && (ex->op.empty() || ex->op == "=") && ex->target.empty() &&
          ex->receiver && ex->receiver->kind == "this") {
        isFieldAssign = !exprUsesRawThis(exprUsesRawThis, ex->right.get());
      } else if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") &&
                 ex->left && ex->left->kind == "prop_get" && ex->left->target.empty() &&
                 ex->left->receiver && ex->left->receiver->kind == "this") {
        isFieldAssign = !exprUsesRawThis(exprUsesRawThis, ex->right.get());
      }
      if (!isFieldAssign) return false;
      if (!exprIsInlineSafeNoLoopsOrEnv(ex, ctor->id, nodes)) return false;
      effBody.push_back(&st);
      continue;
    }
    return false;
  }

  planOut.ctorFn = ctor;
  const size_t ctorParamOff = (!ctor->params.empty() && ctor->params[0].name == "this") ? 1u : 0u;
  if ((isVal || allowClassTypes) && (ctor->params.size() - ctorParamOff) == K && effBody.size() == K) {
    bool direct = true;
    for (size_t i = 0; i < K; ++i) {
      const HirStmt &st = *effBody[i];
      if (st.kind != "expr" || !st.expr) { direct = false; break; }
      const HirExpr *ex = st.expr.get();
      std::string fname;
      const HirExpr *rhs = nullptr;
      if (ex->kind == "prop_set") { fname = ex->name; rhs = ex->right.get(); }
      else if (ex->kind == "assign" && ex->left) { fname = ex->left->name; rhs = ex->right.get(); }
      if (fname != planOut.orderedFields[i]->name || !rhs || rhs->kind != "local" ||
          rhs->name != ctor->params[ctorParamOff + i].name) {
        direct = false;
        break;
      }
    }
    planOut.isDirectIdentityCtor = direct;
  }
  return true;
}

int32_t findFieldIdxByName(const CtorExpansionPlan &plan, llvm::StringRef name) {
  for (const auto *f : plan.orderedFields) {
    if (f->name == name) return f->index;
  }
  return -1;
}

bool canExpandInitExpr(const HirExpr *initE, const CtorExpansionPlan &plan) {
  if (!initE) return false;
  if (initE->kind == "new") {
    if (initE->type != plan.td->id && initE->type != plan.td->name &&
        initE->ownerType != plan.td->id && initE->ownerType != plan.td->name) {
      return false;
    }
    if (plan.ctorFn) {
      if (!initE->target.empty() && initE->target != plan.ctorFn->id) return false;
      const size_t pOff = (!plan.ctorFn->params.empty() && plan.ctorFn->params[0].name == "this") ? 1u : 0u;
      return initE->args.size() == (plan.ctorFn->params.size() - pOff);
    }
    return initE->args.empty();
  }
  if (initE->kind == "object_lit") {
    for (const auto &p : initE->props) {
      if (p.spread || findFieldIdxByName(plan, p.key) < 0) return false;
    }
    return true;
  }
  if ((plan.td->kind == "value" || plan.td->kind == "struct_lit") &&
      (initE->type == plan.td->id || initE->type == plan.td->name)) {
    if (initE->kind == "local") return true;
    if (initE->kind == "prop_get" && !initE->optional && initE->target.empty() &&
        initE->receiver &&
        (initE->receiver->kind == "this" || initE->receiver->kind == "local")) {
      return true;
    }
  }
  return false;
}

using ConstValueGlobalFieldMap = std::map<std::string, std::map<std::string, std::unique_ptr<HirExpr>>>;

void collectImmutableValueGlobalFields(const HirProgram &prog, ConstValueGlobalFieldMap &outMap) {
  outMap.clear();
  if (prog.initOrder.empty() || prog.globals.empty()) return;

  std::set<std::string> initFnSet(prog.initOrder.begin(), prog.initOrder.end());
  std::set<std::string> writtenOutsideInit;
  for (const auto &fn : prog.functions) {
    if (initFnSet.count(fn.id)) continue;
    collectWrittenGlobalsStmts(fn.body, writtenOutsideInit);
  }

  const std::string &firstInitId = prog.initOrder[0];
  auto fit = prog.fnIndexById.find(firstInitId);
  if (fit == prog.fnIndexById.end()) return;
  const HirFunction &initFn = prog.functions[fit->second];

  std::map<std::string, std::unique_ptr<HirExpr>> knownScalarGlobals;
  for (size_t i = 0; i < initFn.body.size(); ++i) {
    const HirStmt &s = initFn.body[i];
    if (s.kind == "empty") continue;
    if (s.kind == "expr" && s.expr && s.expr->kind == "assign" &&
        (s.expr->op.empty() || s.expr->op == "=") &&
        s.expr->left && s.expr->left->kind == "global") {
      const std::string &gid = s.expr->left->target;
      const HirGlobal *g = prog.findGlobal(gid);
      if (auto sval = tryEvalPureConstExpr(s.expr->right.get(), knownScalarGlobals)) {
        if (g && !g->mutableVar && !writtenOutsideInit.count(gid) && g->type == sval->type) {
          knownScalarGlobals[gid] = std::move(sval);
        }
        continue;
      }
      const HirExpr *rhs = s.expr->right.get();
      CtorExpansionPlan plan;
      if (g && !g->mutableVar && !writtenOutsideInit.count(gid) && rhs && rhs->kind == "new" &&
          analyzeSimpleSroaType(prog, g->type, /*allowClassTypes=*/false, plan) &&
          plan.td && prog.hasFrozenValueImmutability && prog.immutableValueTypeIds.count(plan.td->id) &&
          plan.isDirectIdentityCtor && canExpandInitExpr(rhs, plan) &&
          rhs->args.size() == plan.orderedFields.size()) {
        std::map<std::string, std::unique_ptr<HirExpr>> fieldLits;
        bool allPureConst = true;
        for (size_t k = 0; k < rhs->args.size(); ++k) {
          auto flit = tryEvalPureConstExpr(rhs->args[k].get(), knownScalarGlobals);
          if (!flit || !isPureScalarLiteral(flit.get()) ||
              flit->type != plan.orderedFields[k]->type) {
            allPureConst = false;
            break;
          }
          fieldLits[plan.orderedFields[k]->name] = std::move(flit);
        }
        if (allPureConst) {
          bool writtenAgain = false;
          for (const auto &otherInitId : prog.initOrder) {
            auto ofit = prog.fnIndexById.find(otherInitId);
            if (ofit == prog.fnIndexById.end()) continue;
            const HirFunction &ofn = prog.functions[ofit->second];
            size_t startJ = (otherInitId == firstInitId) ? (i + 1) : 0;
            for (size_t j = startJ; j < ofn.body.size(); ++j) {
              std::set<std::string> laterW;
              collectWrittenGlobalsStmts(llvm::ArrayRef<HirStmt>(ofn.body[j]), laterW);
              if (laterW.count(gid)) { writtenAgain = true; break; }
            }
            if (writtenAgain) break;
          }
          if (!writtenAgain) {
            outMap[gid] = std::move(fieldLits);
          }
          continue;
        }
      }
    }
    break;
  }
}

void foldImmutableValueGlobalFieldsInExpr(
    std::unique_ptr<HirExpr> &e,
    const ConstValueGlobalFieldMap &valGlobalFields,
    const std::map<std::string, std::string> &localAliasToGid,
    uint32_t &foldedCount,
    bool isLVal = false) {
  if (!e) return;
  if (e->kind == "assign") {
    foldImmutableValueGlobalFieldsInExpr(e->left, valGlobalFields, localAliasToGid, foldedCount, true);
    foldImmutableValueGlobalFieldsInExpr(e->right, valGlobalFields, localAliasToGid, foldedCount, false);
    return;
  }
  if ((e->kind == "unary" || e->kind == "update") && (e->op == "++" || e->op == "--")) {
    foldImmutableValueGlobalFieldsInExpr(e->left, valGlobalFields, localAliasToGid, foldedCount, true);
    return;
  }
  foldImmutableValueGlobalFieldsInExpr(e->left, valGlobalFields, localAliasToGid, foldedCount, false);
  foldImmutableValueGlobalFieldsInExpr(e->right, valGlobalFields, localAliasToGid, foldedCount, false);
  foldImmutableValueGlobalFieldsInExpr(e->cond, valGlobalFields, localAliasToGid, foldedCount, false);
  foldImmutableValueGlobalFieldsInExpr(e->thenExpr, valGlobalFields, localAliasToGid, foldedCount, false);
  foldImmutableValueGlobalFieldsInExpr(e->elseExpr, valGlobalFields, localAliasToGid, foldedCount, false);
  foldImmutableValueGlobalFieldsInExpr(e->receiver, valGlobalFields, localAliasToGid, foldedCount, false);
  for (auto &a : e->args) foldImmutableValueGlobalFieldsInExpr(a, valGlobalFields, localAliasToGid, foldedCount, false);
  for (auto &p : e->props) foldImmutableValueGlobalFieldsInExpr(p.value, valGlobalFields, localAliasToGid, foldedCount, false);

  if (!isLVal && e->kind == "prop_get" && !e->optional && e->target.empty() && e->receiver && !e->name.empty()) {
    std::string gid;
    if (e->receiver->kind == "global") {
      gid = e->receiver->target;
    } else if (e->receiver->kind == "local") {
      auto ait = localAliasToGid.find(e->receiver->name);
      if (ait != localAliasToGid.end()) gid = ait->second;
    }
    if (!gid.empty()) {
      auto git = valGlobalFields.find(gid);
      if (git != valGlobalFields.end()) {
        auto fit = git->second.find(e->name);
        if (fit != git->second.end() && fit->second && fit->second->type == e->type) {
          HirSpan sp = e->span;
          e = cloneExpr(fit->second.get());
          e->span = sp;
          foldedCount++;
        }
      }
    }
  }
}

void foldImmutableValueGlobalFieldsInStmts(
    std::vector<HirStmt> &stmts,
    const ConstValueGlobalFieldMap &valGlobalFields,
    const std::map<std::string, std::string> &localAliasToGid,
    uint32_t &foldedCount) {
  for (auto &s : stmts) {
    foldImmutableValueGlobalFieldsInExpr(s.expr, valGlobalFields, localAliasToGid, foldedCount);
    foldImmutableValueGlobalFieldsInExpr(s.cond, valGlobalFields, localAliasToGid, foldedCount);
    foldImmutableValueGlobalFieldsInExpr(s.update, valGlobalFields, localAliasToGid, foldedCount);
    if (s.init) {
      std::vector<HirStmt> tmp;
      tmp.push_back(std::move(*s.init));
      foldImmutableValueGlobalFieldsInStmts(tmp, valGlobalFields, localAliasToGid, foldedCount);
      *s.init = std::move(tmp[0]);
    }
    foldImmutableValueGlobalFieldsInStmts(s.thenStmts, valGlobalFields, localAliasToGid, foldedCount);
    foldImmutableValueGlobalFieldsInStmts(s.elseStmts, valGlobalFields, localAliasToGid, foldedCount);
    foldImmutableValueGlobalFieldsInStmts(s.body, valGlobalFields, localAliasToGid, foldedCount);
    foldImmutableValueGlobalFieldsInStmts(s.catchBody, valGlobalFields, localAliasToGid, foldedCount);
    foldImmutableValueGlobalFieldsInStmts(s.finallyBody, valGlobalFields, localAliasToGid, foldedCount);
    for (auto &c : s.cases) {
      foldImmutableValueGlobalFieldsInExpr(c.test, valGlobalFields, localAliasToGid, foldedCount);
      foldImmutableValueGlobalFieldsInStmts(c.body, valGlobalFields, localAliasToGid, foldedCount);
    }
  }
}

void runImmutableValueGlobalFieldFolding(HirProgram &prog,
                                         const ConstValueGlobalFieldMap &valGlobalFields,
                                         uint32_t &foldedCount) {
  if (valGlobalFields.empty() || prog.initOrder.empty()) return;
  std::set<std::string> reachableFromInit(prog.initOrder.begin(), prog.initOrder.end());
  std::vector<std::string> worklist(prog.initOrder.begin(), prog.initOrder.end());
  bool sawIndirect = false;
  while (!worklist.empty()) {
    std::string curId = std::move(worklist.back());
    worklist.pop_back();
    auto fit = prog.fnIndexById.find(curId);
    if (fit == prog.fnIndexById.end()) continue;
    std::set<std::string> nexts;
    collectCallGraphTargetsStmts(prog, prog.functions[fit->second].body, nexts, sawIndirect);
    for (const auto &nid : nexts) {
      if (reachableFromInit.insert(nid).second) worklist.push_back(nid);
    }
  }
  if (sawIndirect) return;

  for (auto &fn : prog.functions) {
    if (reachableFromInit.count(fn.id)) continue;
    if (fn.kind == "gpu_kernel" || fn.kind == "ecs_system" || fn.kind == "module_init" ||
        fn.ecsSystem.has_value() || fn.gpuKernel.has_value()) {
      continue;
    }
    std::map<std::string, std::string> localAliasToGid;
    for (const auto &st : fn.body) {
      if (st.kind == "var" && !st.mutableVar && !st.captured && st.envSlot < 0 &&
          st.expr && st.expr->kind == "global" && valGlobalFields.count(st.expr->target)) {
        localAliasToGid[st.name] = st.expr->target;
      }
    }
    foldImmutableValueGlobalFieldsInStmts(fn.body, valGlobalFields, localAliasToGid, foldedCount);
  }
}

void emitExpandedCtorToFieldVars(
    const HirExpr *initE,
    const CtorExpansionPlan &plan,
    const std::vector<std::string> &dstFieldVars,
    std::vector<HirStmt> &outStmts,
    uint32_t &tmpCounter) {
  const size_t K = plan.orderedFields.size();
  const HirSpan sp = initE->span;

  if (initE->kind != "new" && initE->kind != "object_lit") {
    for (size_t i = 0; i < K; ++i) {
      const HirField *f = plan.orderedFields[i];
      auto pg = std::make_unique<HirExpr>();
      pg->kind = "prop_get";
      pg->type = f->type;
      pg->name = f->name;
      pg->fieldIndex = f->index;
      pg->ownerType = plan.td->id;
      pg->receiver = cloneExpr(initE);
      pg->span = sp;

      HirStmt as;
      as.kind = "expr";
      as.span = sp;
      auto ae = std::make_unique<HirExpr>();
      ae->kind = "assign";
      ae->op = "=";
      ae->type = f->type;
      ae->left = makeLocalExpr(dstFieldVars[i], f->type, sp);
      ae->right = std::move(pg);
      ae->span = sp;
      as.expr = std::move(ae);
      outStmts.push_back(std::move(as));
    }
    return;
  }

  if (initE->kind == "object_lit") {
    std::vector<std::pair<int32_t, std::string>> propTemps;
    for (const auto &p : initE->props) {
      int32_t fi = findFieldIdxByName(plan, p.key);
      if (fi < 0) continue;
      std::string tName = "__sroa_lit_" + std::to_string(tmpCounter++);
      HirStmt ts;
      ts.kind = "var";
      ts.name = tName;
      ts.type = plan.orderedFields[fi]->type;
      ts.mutableVar = false;
      ts.expr = cloneExpr(p.value.get());
      ts.span = sp;
      outStmts.push_back(std::move(ts));
      propTemps.push_back({fi, tName});
    }
    for (size_t i = 0; i < K; ++i) {
      HirStmt as;
      as.kind = "expr";
      as.span = sp;
      auto ae = std::make_unique<HirExpr>();
      ae->kind = "assign";
      ae->op = "=";
      ae->type = plan.orderedFields[i]->type;
      ae->left = makeLocalExpr(dstFieldVars[i], plan.orderedFields[i]->type, sp);
      ae->right = makeDefaultLiteralForType(plan.orderedFields[i]->type, sp);
      ae->span = sp;
      as.expr = std::move(ae);
      outStmts.push_back(std::move(as));
    }
    for (const auto &[fi, tName] : propTemps) {
      HirStmt as;
      as.kind = "expr";
      as.span = sp;
      auto ae = std::make_unique<HirExpr>();
      ae->kind = "assign";
      ae->op = "=";
      ae->type = plan.orderedFields[fi]->type;
      ae->left = makeLocalExpr(dstFieldVars[fi], plan.orderedFields[fi]->type, sp);
      ae->right = makeLocalExpr(tName, plan.orderedFields[fi]->type, sp);
      ae->span = sp;
      as.expr = std::move(ae);
      outStmts.push_back(std::move(as));
    }
    return;
  }

  const std::string pfx = "__sroa_ctor_" + std::to_string(tmpCounter++) + "_";
  std::map<std::string, std::unique_ptr<HirExpr>> ownedSubs;
  std::map<std::string, const HirExpr *> activeSubs;

  if (plan.ctorFn) {
    const size_t pOff = (!plan.ctorFn->params.empty() && plan.ctorFn->params[0].name == "this") ? 1u : 0u;
    for (size_t i = 0; i + pOff < plan.ctorFn->params.size() && i < initE->args.size(); ++i) {
      const auto &cp = plan.ctorFn->params[pOff + i];
      std::string pName = pfx + "p_" + cp.name;
      std::string pType = cp.type;
      HirStmt vs;
      vs.kind = "var";
      vs.name = pName;
      vs.type = pType;
      vs.mutableVar = true;
      vs.expr = cloneExpr(initE->args[i].get());
      vs.span = sp;
      outStmts.push_back(std::move(vs));
      auto loc = makeLocalExpr(pName, pType, sp);
      activeSubs[cp.name] = loc.get();
      ownedSubs[pName] = std::move(loc);
    }
  }

  for (size_t i = 0; i < K; ++i) {
    if (plan.isDirectIdentityCtor) break;
    HirStmt as;
    as.kind = "expr";
    as.span = sp;
    auto ae = std::make_unique<HirExpr>();
    ae->kind = "assign";
    ae->op = "=";
    ae->type = plan.orderedFields[i]->type;
    ae->left = makeLocalExpr(dstFieldVars[i], plan.orderedFields[i]->type, sp);
    ae->right = makeDefaultLiteralForType(plan.orderedFields[i]->type, sp);
    ae->span = sp;
    as.expr = std::move(ae);
    outStmts.push_back(std::move(as));
  }

  if (!plan.ctorFn) return;
  if (plan.td && plan.td->kind == "class") {
    HirStmt ft;
    ft.kind = "fuel_tick";
    ft.span = plan.ctorFn->span;
    outStmts.push_back(std::move(ft));
  }

  auto rewriteThisFieldReads = [&](const auto &self, std::unique_ptr<HirExpr> &ex) -> void {
    if (!ex) return;
    if (ex->kind == "prop_get" && !ex->optional && ex->target.empty() &&
        ex->receiver && ex->receiver->kind == "this") {
      int32_t fi = findFieldIdxByName(plan, ex->name);
      if (fi >= 0) {
        ex = makeLocalExpr(dstFieldVars[fi], plan.orderedFields[fi]->type, ex->span);
        return;
      }
    }
    self(self, ex->left);
    self(self, ex->right);
    self(self, ex->cond);
    self(self, ex->thenExpr);
    self(self, ex->elseExpr);
    self(self, ex->receiver);
    for (auto &a : ex->args) self(self, a);
    for (auto &pr : ex->props) self(self, pr.value);
  };

  for (const auto &rawSt : plan.ctorFn->body) {
    if (rawSt.kind == "empty" ||
        (rawSt.kind == "return" && (!rawSt.expr || rawSt.expr->kind == "this"))) {
      continue;
    }
    HirStmt st = cloneStmt(rawSt);
    if (st.kind == "var") {
      substituteExprBindings(st.expr, nullptr, activeSubs);
      rewriteThisFieldReads(rewriteThisFieldReads, st.expr);
      std::string nName = pfx + "v_" + st.name;
      auto loc = makeLocalExpr(nName, st.type, st.span);
      activeSubs[st.name] = loc.get();
      ownedSubs[nName] = std::move(loc);
      st.name = nName;
      outStmts.push_back(std::move(st));
      continue;
    }
    if (st.kind == "expr" && st.expr) {
      std::string fname;
      std::unique_ptr<HirExpr> rhs;
      if (st.expr->kind == "prop_set") {
        fname = st.expr->name;
        rhs = std::move(st.expr->right);
      } else if (st.expr->kind == "assign" && st.expr->left) {
        fname = st.expr->left->name;
        rhs = std::move(st.expr->right);
      }
      int32_t fi = findFieldIdxByName(plan, fname);
      if (fi >= 0 && rhs) {
        substituteExprBindings(rhs, nullptr, activeSubs);
        rewriteThisFieldReads(rewriteThisFieldReads, rhs);
        HirStmt as;
        as.kind = "expr";
        as.span = sp;
        auto ae = std::make_unique<HirExpr>();
        ae->kind = "assign";
        ae->op = "=";
        ae->type = plan.orderedFields[fi]->type;
        ae->left = makeLocalExpr(dstFieldVars[fi], plan.orderedFields[fi]->type, sp);
        ae->right = std::move(rhs);
        ae->span = sp;
        as.expr = std::move(ae);
        outStmts.push_back(std::move(as));
      }
    }
  }
}

// ============================================================================
// Phase 3: Intra-Procedural Non-Escaping `@value` & Fixed-Class Aggregate SROA
// ============================================================================

void collectDeclCountsStmts(llvm::ArrayRef<HirStmt> stmts, std::map<std::string, uint32_t> &counts) {
  for (const auto &s : stmts) {
    if (s.kind == "var" && !s.name.empty()) counts[s.name]++;
    if (s.kind == "for_of" && !s.name.empty()) counts[s.name]++;
    for (const auto &iv : s.iterVars) counts[iv]++;
    if (s.hasCatch && !s.catchVar.empty()) counts[s.catchVar]++;
    if (s.init) collectDeclCountsStmts(llvm::ArrayRef<HirStmt>(*s.init), counts);
    collectDeclCountsStmts(s.thenStmts, counts);
    collectDeclCountsStmts(s.elseStmts, counts);
    collectDeclCountsStmts(s.body, counts);
    collectDeclCountsStmts(s.catchBody, counts);
    collectDeclCountsStmts(s.finallyBody, counts);
    for (const auto &c : s.cases) collectDeclCountsStmts(c.body, counts);
  }
}

struct SroaCandidate {
  std::string varName;
  CtorExpansionPlan plan;
  std::vector<std::string> fieldVars;
  bool escaped = false;
  uint32_t fieldAccessCount = 0;
};

void checkSroaEscapeExpr(const HirExpr *e, std::map<std::string, SroaCandidate> &cands,
                         const HirExpr *allowedLocalNode = nullptr) {
  if (!e) return;
  if (e == allowedLocalNode && e->kind == "local") return;

  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "local") {
    auto it = cands.find(e->receiver->name);
    if (it != cands.end()) {
      if (findFieldIdxByName(it->second.plan, e->name) >= 0) {
        it->second.fieldAccessCount++;
        return;
      }
      it->second.escaped = true;
    }
  }

  if (e->kind == "prop_set" && e->target.empty() &&
      e->receiver && e->receiver->kind == "local") {
    auto it = cands.find(e->receiver->name);
    if (it != cands.end()) {
      if (findFieldIdxByName(it->second.plan, e->name) >= 0) {
        it->second.fieldAccessCount++;
        checkSroaEscapeExpr(e->right.get(), cands, nullptr);
        return;
      }
      it->second.escaped = true;
    }
  }

  if (e->kind == "assign" && e->left && e->left->kind == "prop_get" &&
      !e->left->optional && e->left->target.empty() &&
      e->left->receiver && e->left->receiver->kind == "local") {
    auto it = cands.find(e->left->receiver->name);
    if (it != cands.end()) {
      if (findFieldIdxByName(it->second.plan, e->left->name) >= 0) {
        it->second.fieldAccessCount++;
        checkSroaEscapeExpr(e->right.get(), cands, nullptr);
        return;
      }
      it->second.escaped = true;
    }
  }

  if (((e->kind == "unary" || e->kind == "update") && (e->op == "++" || e->op == "--")) &&
      e->left && e->left->kind == "prop_get" && !e->left->optional && e->left->target.empty() &&
      e->left->receiver && e->left->receiver->kind == "local") {
    auto it = cands.find(e->left->receiver->name);
    if (it != cands.end() && findFieldIdxByName(it->second.plan, e->left->name) >= 0) {
      it->second.fieldAccessCount++;
      return;
    }
  }

  if (e->kind == "local" || e->kind == "env_var") {
    auto it = cands.find(e->name);
    if (it != cands.end()) it->second.escaped = true;
    return;
  }

  checkSroaEscapeExpr(e->left.get(), cands);
  checkSroaEscapeExpr(e->right.get(), cands);
  checkSroaEscapeExpr(e->cond.get(), cands);
  checkSroaEscapeExpr(e->thenExpr.get(), cands);
  checkSroaEscapeExpr(e->elseExpr.get(), cands);
  checkSroaEscapeExpr(e->receiver.get(), cands);
  for (const auto &a : e->args) checkSroaEscapeExpr(a.get(), cands);
  for (const auto &p : e->props) checkSroaEscapeExpr(p.value.get(), cands);
}

void checkSroaEscapeStmts(llvm::ArrayRef<HirStmt> stmts,
                          std::map<std::string, SroaCandidate> &cands) {
  for (const auto &s : stmts) {
    if (s.kind == "var") {
      auto it = cands.find(s.name);
      if (it != cands.end()) {
        if (s.expr) {
          if (s.expr->kind == "new" || s.expr->kind == "object_lit") {
            for (const auto &a : s.expr->args) checkSroaEscapeExpr(a.get(), cands);
            for (const auto &pr : s.expr->props) checkSroaEscapeExpr(pr.value.get(), cands);
          } else {
            checkSroaEscapeExpr(s.expr.get(), cands);
          }
        }
        continue;
      }
    }
    if (s.kind == "expr" && s.expr && s.expr->kind == "assign" &&
        (s.expr->op.empty() || s.expr->op == "=") &&
        s.expr->left && s.expr->left->kind == "local") {
      auto it = cands.find(s.expr->left->name);
      if (it != cands.end()) {
        if (canExpandInitExpr(s.expr->right.get(), it->second.plan)) {
          if (s.expr->right->kind == "new" || s.expr->right->kind == "object_lit") {
            for (const auto &a : s.expr->right->args) checkSroaEscapeExpr(a.get(), cands);
            for (const auto &pr : s.expr->right->props) checkSroaEscapeExpr(pr.value.get(), cands);
          } else {
            checkSroaEscapeExpr(s.expr->right.get(), cands);
          }
          continue;
        }
        it->second.escaped = true;
      }
    }
    if (s.kind == "return" && s.expr && s.expr->kind == "local") {
      auto it = cands.find(s.expr->name);
      if (it != cands.end() && it->second.plan.isDirectIdentityCtor) {
        continue;
      }
    }
    checkSroaEscapeExpr(s.expr.get(), cands);
    checkSroaEscapeExpr(s.cond.get(), cands);
    checkSroaEscapeExpr(s.update.get(), cands);
    if (s.init) checkSroaEscapeStmts(llvm::ArrayRef<HirStmt>(*s.init), cands);
    checkSroaEscapeStmts(s.thenStmts, cands);
    checkSroaEscapeStmts(s.elseStmts, cands);
    checkSroaEscapeStmts(s.body, cands);
    checkSroaEscapeStmts(s.catchBody, cands);
    checkSroaEscapeStmts(s.finallyBody, cands);
    for (const auto &c : s.cases) {
      checkSroaEscapeExpr(c.test.get(), cands);
      checkSroaEscapeStmts(c.body, cands);
    }
  }
}

void collectSroaDeclsStmts(const HirProgram &prog, llvm::ArrayRef<HirStmt> stmts,
                           const std::map<std::string, uint32_t> &declCounts,
                           std::map<std::string, SroaCandidate> &cands,
                           uint32_t &tmpCounter) {
  for (const auto &s : stmts) {
    if (s.kind == "var" && !s.captured && s.envSlot < 0 && !s.name.empty() && s.expr) {
      auto dit = declCounts.find(s.name);
      if (dit != declCounts.end() && dit->second == 1) {
        CtorExpansionPlan plan;
        if (analyzeSimpleSroaType(prog, s.type, /*allowClassTypes=*/true, plan) &&
            canExpandInitExpr(s.expr.get(), plan)) {
          SroaCandidate sc;
          sc.varName = s.name;
          sc.plan = std::move(plan);
          std::string base = "__sroa_" + s.name + "_" + std::to_string(tmpCounter++) + "_";
          for (size_t i = 0; i < sc.plan.orderedFields.size(); ++i) {
            sc.fieldVars.push_back(base + std::to_string(i));
          }
          cands[s.name] = std::move(sc);
        }
      }
    }
    if (s.init) collectSroaDeclsStmts(prog, llvm::ArrayRef<HirStmt>(*s.init), declCounts, cands, tmpCounter);
    collectSroaDeclsStmts(prog, s.thenStmts, declCounts, cands, tmpCounter);
    collectSroaDeclsStmts(prog, s.elseStmts, declCounts, cands, tmpCounter);
    collectSroaDeclsStmts(prog, s.body, declCounts, cands, tmpCounter);
    collectSroaDeclsStmts(prog, s.catchBody, declCounts, cands, tmpCounter);
    collectSroaDeclsStmts(prog, s.finallyBody, declCounts, cands, tmpCounter);
    for (const auto &c : s.cases) collectSroaDeclsStmts(prog, c.body, declCounts, cands, tmpCounter);
  }
}

void rewriteSroaExpr(std::unique_ptr<HirExpr> &e,
                     const std::map<std::string, SroaCandidate> &active) {
  if (!e) return;
  rewriteSroaExpr(e->left, active);
  rewriteSroaExpr(e->right, active);
  rewriteSroaExpr(e->cond, active);
  rewriteSroaExpr(e->thenExpr, active);
  rewriteSroaExpr(e->elseExpr, active);
  for (auto &a : e->args) rewriteSroaExpr(a, active);
  for (auto &p : e->props) rewriteSroaExpr(p.value, active);

  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "local") {
    auto it = active.find(e->receiver->name);
    if (it != active.end()) {
      int32_t fi = findFieldIdxByName(it->second.plan, e->name);
      if (fi >= 0) {
        e = makeLocalExpr(it->second.fieldVars[fi], it->second.plan.orderedFields[fi]->type, e->span);
        return;
      }
    }
  }

  if (e->kind == "prop_set" && e->target.empty() &&
      e->receiver && e->receiver->kind == "local") {
    auto it = active.find(e->receiver->name);
    if (it != active.end()) {
      int32_t fi = findFieldIdxByName(it->second.plan, e->name);
      if (fi >= 0) {
        auto ae = std::make_unique<HirExpr>();
        ae->kind = "assign";
        ae->op = e->op.empty() ? "=" : e->op;
        ae->type = e->type;
        ae->left = makeLocalExpr(it->second.fieldVars[fi], it->second.plan.orderedFields[fi]->type, e->span);
        ae->right = std::move(e->right);
        ae->span = e->span;
        e = std::move(ae);
        return;
      }
    }
  }

  rewriteSroaExpr(e->receiver, active);
}

void rewriteSroaStmts(std::vector<HirStmt> &stmts,
                      const std::map<std::string, SroaCandidate> &active,
                      uint32_t &tmpCounter) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size() + 8);
  for (auto &s : stmts) {
    if (s.kind == "var") {
      auto it = active.find(s.name);
      if (it != active.end()) {
        rewriteSroaExpr(s.expr, active);
        const auto &sc = it->second;
        for (size_t i = 0; i < sc.fieldVars.size(); ++i) {
          HirStmt fv;
          fv.kind = "var";
          fv.name = sc.fieldVars[i];
          fv.type = sc.plan.orderedFields[i]->type;
          fv.mutableVar = true;
          fv.expr = makeDefaultLiteralForType(fv.type, s.span);
          fv.span = s.span;
          out.push_back(std::move(fv));
        }
        emitExpandedCtorToFieldVars(s.expr.get(), sc.plan, sc.fieldVars, out, tmpCounter);
        continue;
      }
    }
    if (s.kind == "expr" && s.expr && s.expr->kind == "assign" &&
        (s.expr->op.empty() || s.expr->op == "=") &&
        s.expr->left && s.expr->left->kind == "local") {
      auto it = active.find(s.expr->left->name);
      if (it != active.end()) {
        rewriteSroaExpr(s.expr->right, active);
        emitExpandedCtorToFieldVars(s.expr->right.get(), it->second.plan, it->second.fieldVars, out, tmpCounter);
        continue;
      }
    }
    if (s.kind == "return" && s.expr && s.expr->kind == "local") {
      auto it = active.find(s.expr->name);
      if (it != active.end() && it->second.plan.isDirectIdentityCtor) {
        const auto &sc = it->second;
        auto ne = std::make_unique<HirExpr>();
        ne->kind = "new";
        ne->type = sc.plan.td->name.empty() ? sc.plan.td->id : sc.plan.td->name;
        ne->ownerType = sc.plan.td->id;
        ne->target = sc.plan.ctorFn ? sc.plan.ctorFn->id : "";
        ne->span = s.expr->span;
        for (size_t i = 0; i < sc.fieldVars.size(); ++i) {
          ne->args.push_back(makeLocalExpr(sc.fieldVars[i], sc.plan.orderedFields[i]->type, s.expr->span));
        }
        s.expr = std::move(ne);
        out.push_back(std::move(s));
        continue;
      }
    }

    rewriteSroaExpr(s.expr, active);
    rewriteSroaExpr(s.cond, active);
    rewriteSroaExpr(s.update, active);
    if (s.init) {
      std::vector<HirStmt> iv;
      iv.push_back(std::move(*s.init));
      rewriteSroaStmts(iv, active, tmpCounter);
      if (iv.size() == 1) {
        *s.init = std::move(iv[0]);
      } else {
        for (size_t k = 0; k + 1 < iv.size(); ++k) out.push_back(std::move(iv[k]));
        *s.init = std::move(iv.back());
      }
    }
    rewriteSroaStmts(s.thenStmts, active, tmpCounter);
    rewriteSroaStmts(s.elseStmts, active, tmpCounter);
    rewriteSroaStmts(s.body, active, tmpCounter);
    rewriteSroaStmts(s.catchBody, active, tmpCounter);
    rewriteSroaStmts(s.finallyBody, active, tmpCounter);
    for (auto &c : s.cases) {
      rewriteSroaExpr(c.test, active);
      rewriteSroaStmts(c.body, active, tmpCounter);
    }
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

bool runFunctionAggregateSroa(const HirProgram &prog, HirFunction &fn,
                              uint32_t &tmpCounter, HirSroaOptStats &stats) {
  std::map<std::string, uint32_t> declCounts;
  for (const auto &p : fn.params) declCounts[p.name] += 2;
  collectDeclCountsStmts(fn.body, declCounts);

  std::map<std::string, SroaCandidate> cands;
  collectSroaDeclsStmts(prog, fn.body, declCounts, cands, tmpCounter);
  if (cands.empty()) return false;

  checkSroaEscapeStmts(fn.body, cands);
  std::map<std::string, SroaCandidate> active;
  for (auto &[name, sc] : cands) {
    if (!sc.escaped) active[name] = std::move(sc);
  }
  if (active.empty()) return false;

  stats.sroaExplodedLocals += static_cast<uint32_t>(active.size());
  rewriteSroaStmts(fn.body, active, tmpCounter);
  return true;
}

// ============================================================================
// Phase 4: Local Non-Escaping Pure-Scalar Struct Array SoA Flattening
// ============================================================================

bool isPackablePureScalarFieldType(llvm::StringRef rawTy) {
  auto t = rawTy.trim();
  return t == "u8" || t == "i8" || t == "bool" || t == "boolean" ||
         t == "i16" || t == "u16" || t == "i32" || t == "u32" ||
         t == "f32" || t == "i64" || t == "u64" || t == "f64" || t == "number";
}

std::string unwrapSimpleArrayElem(llvm::StringRef ty) {
  ty = ty.trim();
  if (ty.find('|') != llvm::StringRef::npos) return "";
  if (ty.ends_with("[]")) return ty.drop_back(2).trim().str();
  if (ty.starts_with("Array<") && ty.ends_with(">")) {
    return ty.drop_front(6).drop_back(1).trim().str();
  }
  return "";
}

struct SoaArrayCandidate {
  std::string arrVar;
  CtorExpansionPlan elemPlan;
  std::vector<std::string> colVars;
  bool escaped = false;
  uint32_t elemFieldAccesses = 0;
};

void checkSoaEscapeExpr(const HirExpr *e, std::map<std::string, SoaArrayCandidate> &cands) {
  if (!e) return;

  if ((e->kind == "arr_op" && e->op == "length" && !e->optional) ||
      (e->kind == "prop_get" && e->name == "length" && !e->optional && e->target.empty())) {
    if (e->receiver && e->receiver->kind == "local" && cands.count(e->receiver->name)) {
      return;
    }
  }

  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      e->receiver->receiver && e->receiver->receiver->kind == "local") {
    auto it = cands.find(e->receiver->receiver->name);
    if (it != cands.end()) {
      if (findFieldIdxByName(it->second.elemPlan, e->name) >= 0) {
        it->second.elemFieldAccesses++;
        const HirExpr *idxE = !e->receiver->args.empty() ? e->receiver->args[0].get() : e->receiver->right.get();
        checkSoaEscapeExpr(idxE, cands);
        return;
      }
      it->second.escaped = true;
    }
  }

  if (e->kind == "prop_set" && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      e->receiver->receiver && e->receiver->receiver->kind == "local") {
    auto it = cands.find(e->receiver->receiver->name);
    if (it != cands.end()) {
      if (findFieldIdxByName(it->second.elemPlan, e->name) >= 0) {
        it->second.elemFieldAccesses++;
        const HirExpr *idxE = !e->receiver->args.empty() ? e->receiver->args[0].get() : e->receiver->right.get();
        checkSoaEscapeExpr(idxE, cands);
        checkSoaEscapeExpr(e->right.get(), cands);
        return;
      }
      it->second.escaped = true;
    }
  }

  if (e->kind == "assign" && e->left && e->left->kind == "prop_get" &&
      !e->left->optional && e->left->target.empty() &&
      e->left->receiver && e->left->receiver->kind == "elem_get" && !e->left->receiver->optional &&
      e->left->receiver->receiver && e->left->receiver->receiver->kind == "local") {
    auto it = cands.find(e->left->receiver->receiver->name);
    if (it != cands.end()) {
      if (findFieldIdxByName(it->second.elemPlan, e->left->name) >= 0) {
        it->second.elemFieldAccesses++;
        const HirExpr *idxE = !e->left->receiver->args.empty() ? e->left->receiver->args[0].get()
                                                               : e->left->receiver->right.get();
        checkSoaEscapeExpr(idxE, cands);
        checkSoaEscapeExpr(e->right.get(), cands);
        return;
      }
      it->second.escaped = true;
    }
  }

  if (e->kind == "local" || e->kind == "env_var") {
    auto it = cands.find(e->name);
    if (it != cands.end()) it->second.escaped = true;
    return;
  }

  checkSoaEscapeExpr(e->left.get(), cands);
  checkSoaEscapeExpr(e->right.get(), cands);
  checkSoaEscapeExpr(e->cond.get(), cands);
  checkSoaEscapeExpr(e->thenExpr.get(), cands);
  checkSoaEscapeExpr(e->elseExpr.get(), cands);
  checkSoaEscapeExpr(e->receiver.get(), cands);
  for (const auto &a : e->args) checkSoaEscapeExpr(a.get(), cands);
  for (const auto &p : e->props) checkSoaEscapeExpr(p.value.get(), cands);
}

bool matchLocalSoaWholeElemSetStmt(const HirStmt &s,
                                   const std::map<std::string, SoaArrayCandidate> &cands,
                                   std::string &arrNameOut,
                                   const HirExpr *&idxOut,
                                   const HirExpr *&rhsOut) {
  arrNameOut.clear();
  idxOut = nullptr;
  rhsOut = nullptr;
  if (s.kind != "expr" || !s.expr) return false;
  const HirExpr *ex = s.expr.get();
  if (ex->kind == "elem_set" && (ex->op.empty() || ex->op == "=") && !ex->optional &&
      ex->args.size() == 2 && ex->receiver && ex->receiver->kind == "local") {
    auto it = cands.find(ex->receiver->name);
    if (it != cands.end() && canExpandInitExpr(ex->args[1].get(), it->second.elemPlan)) {
      arrNameOut = ex->receiver->name;
      idxOut = ex->args[0].get();
      rhsOut = ex->args[1].get();
      return idxOut && rhsOut;
    }
  }
  if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") && ex->left &&
      ex->left->kind == "elem_get" && !ex->left->optional &&
      ex->left->receiver && ex->left->receiver->kind == "local") {
    auto it = cands.find(ex->left->receiver->name);
    if (it != cands.end() && canExpandInitExpr(ex->right.get(), it->second.elemPlan)) {
      arrNameOut = ex->left->receiver->name;
      idxOut = !ex->left->args.empty() ? ex->left->args[0].get() : ex->left->right.get();
      rhsOut = ex->right.get();
      return idxOut && rhsOut;
    }
  }
  return false;
}

void checkSoaEscapeStmts(llvm::ArrayRef<HirStmt> stmts,
                         std::map<std::string, SoaArrayCandidate> &cands) {
  for (const auto &s : stmts) {
    if (s.kind == "var") {
      auto vit = cands.find(s.name);
      if (vit != cands.end()) {
        if (s.expr && s.expr->kind == "array_lit") {
          for (const auto &el : s.expr->args) {
            if (!el) continue;
            for (const auto &a : el->args) checkSoaEscapeExpr(a.get(), cands);
            for (const auto &p : el->props) checkSoaEscapeExpr(p.value.get(), cands);
          }
        }
        continue;
      }
    }
    std::string wholeSetArr;
    const HirExpr *wholeIdx = nullptr;
    const HirExpr *wholeRhs = nullptr;
    if (matchLocalSoaWholeElemSetStmt(s, cands, wholeSetArr, wholeIdx, wholeRhs)) {
      cands[wholeSetArr].elemFieldAccesses++;
      checkSoaEscapeExpr(wholeIdx, cands);
      for (const auto &a : wholeRhs->args) checkSoaEscapeExpr(a.get(), cands);
      for (const auto &p : wholeRhs->props) checkSoaEscapeExpr(p.value.get(), cands);
      continue;
    }
    if (s.kind == "expr" && s.expr && s.expr->kind == "arr_op" && s.expr->op == "push" &&
        !s.expr->optional && s.expr->args.size() == 1 &&
        s.expr->receiver && s.expr->receiver->kind == "local") {
      auto it = cands.find(s.expr->receiver->name);
      if (it != cands.end()) {
        const HirExpr *pushed = s.expr->args[0].get();
        if (canExpandInitExpr(pushed, it->second.elemPlan)) {
          for (const auto &a : pushed->args) checkSoaEscapeExpr(a.get(), cands);
          for (const auto &p : pushed->props) checkSoaEscapeExpr(p.value.get(), cands);
          continue;
        }
        it->second.escaped = true;
      }
    }
    checkSoaEscapeExpr(s.expr.get(), cands);
    checkSoaEscapeExpr(s.cond.get(), cands);
    checkSoaEscapeExpr(s.update.get(), cands);
    if (s.init) checkSoaEscapeStmts(llvm::ArrayRef<HirStmt>(*s.init), cands);
    checkSoaEscapeStmts(s.thenStmts, cands);
    checkSoaEscapeStmts(s.elseStmts, cands);
    checkSoaEscapeStmts(s.body, cands);
    checkSoaEscapeStmts(s.catchBody, cands);
    checkSoaEscapeStmts(s.finallyBody, cands);
    for (const auto &c : s.cases) {
      checkSoaEscapeExpr(c.test.get(), cands);
      checkSoaEscapeStmts(c.body, cands);
    }
  }
}

void collectSoaDeclsStmts(const HirProgram &prog, llvm::ArrayRef<HirStmt> stmts,
                          const std::map<std::string, uint32_t> &declCounts,
                          std::map<std::string, SoaArrayCandidate> &cands,
                          uint32_t &tmpCounter) {
  for (const auto &s : stmts) {
    if (s.kind == "var" && !s.mutableVar && !s.captured && s.envSlot < 0 && !s.name.empty() &&
        s.expr && s.expr->kind == "array_lit") {
      auto dit = declCounts.find(s.name);
      std::string elemTy = unwrapSimpleArrayElem(s.type);
      if (dit != declCounts.end() && dit->second == 1 && !elemTy.empty()) {
        CtorExpansionPlan plan;
        if (analyzeSimpleSroaType(prog, elemTy, /*allowClassTypes=*/true, plan)) {
          bool allPackableScalar = true;
          for (const auto *f : plan.orderedFields) {
            if (!isPackablePureScalarFieldType(f->type)) { allPackableScalar = false; break; }
          }
          for (const auto &el : s.expr->args) {
            if (!el || el->kind == "spread" || !canExpandInitExpr(el.get(), plan)) {
              allPackableScalar = false;
              break;
            }
          }
          if (allPackableScalar) {
            SoaArrayCandidate ac;
            ac.arrVar = s.name;
            ac.elemPlan = std::move(plan);
            std::string base = "__soa_" + s.name + "_" + std::to_string(tmpCounter++) + "_";
            for (size_t i = 0; i < ac.elemPlan.orderedFields.size(); ++i) {
              ac.colVars.push_back(base + std::to_string(i));
            }
            cands[s.name] = std::move(ac);
          }
        }
      }
    }
    if (s.init) collectSoaDeclsStmts(prog, llvm::ArrayRef<HirStmt>(*s.init), declCounts, cands, tmpCounter);
    collectSoaDeclsStmts(prog, s.thenStmts, declCounts, cands, tmpCounter);
    collectSoaDeclsStmts(prog, s.elseStmts, declCounts, cands, tmpCounter);
    collectSoaDeclsStmts(prog, s.body, declCounts, cands, tmpCounter);
    collectSoaDeclsStmts(prog, s.catchBody, declCounts, cands, tmpCounter);
    collectSoaDeclsStmts(prog, s.finallyBody, declCounts, cands, tmpCounter);
    for (const auto &c : s.cases) collectSoaDeclsStmts(prog, c.body, declCounts, cands, tmpCounter);
  }
}

void rewriteSoaExpr(std::unique_ptr<HirExpr> &e,
                    const std::map<std::string, SoaArrayCandidate> &active) {
  if (!e) return;
  rewriteSoaExpr(e->left, active);
  rewriteSoaExpr(e->right, active);
  rewriteSoaExpr(e->cond, active);
  rewriteSoaExpr(e->thenExpr, active);
  rewriteSoaExpr(e->elseExpr, active);
  for (auto &a : e->args) rewriteSoaExpr(a, active);
  for (auto &p : e->props) rewriteSoaExpr(p.value, active);

  if ((e->kind == "arr_op" && e->op == "length" && !e->optional) ||
      (e->kind == "prop_get" && e->name == "length" && !e->optional && e->target.empty())) {
    if (e->receiver && e->receiver->kind == "local") {
      auto it = active.find(e->receiver->name);
      if (it != active.end()) {
        std::string col0Ty = it->second.elemPlan.orderedFields[0]->type + "[]";
        e->receiver = makeLocalExpr(it->second.colVars[0], col0Ty, e->receiver->span);
        return;
      }
    }
  }

  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      e->receiver->receiver && e->receiver->receiver->kind == "local") {
    auto it = active.find(e->receiver->receiver->name);
    if (it != active.end()) {
      int32_t fi = findFieldIdxByName(it->second.elemPlan, e->name);
      if (fi >= 0) {
        std::unique_ptr<HirExpr> idxE = !e->receiver->args.empty()
                                            ? std::move(e->receiver->args[0])
                                            : std::move(e->receiver->right);
        rewriteSoaExpr(idxE, active);
        std::string fTy = it->second.elemPlan.orderedFields[fi]->type;
        auto ge = std::make_unique<HirExpr>();
        ge->kind = "elem_get";
        ge->type = fTy;
        ge->receiver = makeLocalExpr(it->second.colVars[fi], fTy + "[]", e->span);
        ge->args.push_back(std::move(idxE));
        ge->span = e->span;
        e = std::move(ge);
        return;
      }
    }
  }

  if (e->kind == "prop_set" && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      e->receiver->receiver && e->receiver->receiver->kind == "local") {
    auto it = active.find(e->receiver->receiver->name);
    if (it != active.end()) {
      int32_t fi = findFieldIdxByName(it->second.elemPlan, e->name);
      if (fi >= 0) {
        std::unique_ptr<HirExpr> idxE = !e->receiver->args.empty()
                                            ? std::move(e->receiver->args[0])
                                            : std::move(e->receiver->right);
        rewriteSoaExpr(idxE, active);
        std::string fTy = it->second.elemPlan.orderedFields[fi]->type;
        auto se = std::make_unique<HirExpr>();
        se->kind = "elem_set";
        se->op = e->op.empty() ? "=" : e->op;
        se->type = fTy;
        se->receiver = makeLocalExpr(it->second.colVars[fi], fTy + "[]", e->span);
        se->args.push_back(std::move(idxE));
        se->args.push_back(std::move(e->right));
        se->span = e->span;
        e = std::move(se);
        return;
      }
    }
  }

  rewriteSoaExpr(e->receiver, active);
}

void rewriteSoaStmts(std::vector<HirStmt> &stmts,
                     const std::map<std::string, SoaArrayCandidate> &active,
                     uint32_t &tmpCounter) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size() + 8);
  for (auto &s : stmts) {
    if (s.kind == "var") {
      auto it = active.find(s.name);
      if (it != active.end()) {
        const auto &ac = it->second;
        const size_t K = ac.colVars.size();
        const size_t M = (s.expr && s.expr->kind == "array_lit") ? s.expr->args.size() : 0;
        std::vector<std::vector<std::string>> elemFieldVars(M);
        for (size_t m = 0; m < M; ++m) {
          rewriteSoaExpr(s.expr->args[m], active);
          std::string pfx = "__soa_init_" + std::to_string(tmpCounter++) + "_";
          for (size_t i = 0; i < K; ++i) {
            std::string tv = pfx + std::to_string(i);
            elemFieldVars[m].push_back(tv);
            HirStmt fv;
            fv.kind = "var";
            fv.name = tv;
            fv.type = ac.elemPlan.orderedFields[i]->type;
            fv.mutableVar = true;
            fv.expr = makeDefaultLiteralForType(fv.type, s.span);
            fv.span = s.span;
            out.push_back(std::move(fv));
          }
          emitExpandedCtorToFieldVars(s.expr->args[m].get(), ac.elemPlan, elemFieldVars[m], out, tmpCounter);
        }
        for (size_t i = 0; i < K; ++i) {
          std::string fTy = ac.elemPlan.orderedFields[i]->type;
          std::string arrTy = fTy + "[]";
          HirStmt cv;
          cv.kind = "var";
          cv.name = ac.colVars[i];
          cv.type = arrTy;
          cv.mutableVar = false;
          auto al = std::make_unique<HirExpr>();
          al->kind = "array_lit";
          al->type = arrTy;
          al->span = s.span;
          for (size_t m = 0; m < M; ++m) {
            al->args.push_back(makeLocalExpr(elemFieldVars[m][i], fTy, s.span));
          }
          cv.expr = std::move(al);
          cv.span = s.span;
          out.push_back(std::move(cv));
        }
        continue;
      }
    }
    {
      std::string wholeSetArr;
      const HirExpr *wholeIdx = nullptr;
      const HirExpr *wholeRhs = nullptr;
      if (matchLocalSoaWholeElemSetStmt(s, active, wholeSetArr, wholeIdx, wholeRhs)) {
        const auto &ac = active.at(wholeSetArr);
        const size_t K = ac.colVars.size();
        auto idxClone = cloneExpr(wholeIdx);
        auto rhsClone = cloneExpr(wholeRhs);
        rewriteSoaExpr(idxClone, active);
        rewriteSoaExpr(rhsClone, active);
        if (!isTrivialPureDupSafe(idxClone.get())) {
          std::string idxTy = idxClone->type.empty() ? "i32" : idxClone->type;
          std::string idxVar = "__soa_idx_" + std::to_string(tmpCounter++);
          HirStmt ivs;
          ivs.kind = "var";
          ivs.name = idxVar;
          ivs.type = idxTy;
          ivs.mutableVar = false;
          ivs.expr = std::move(idxClone);
          ivs.span = s.span;
          out.push_back(std::move(ivs));
          idxClone = makeLocalExpr(idxVar, idxTy, s.span);
        }
        std::vector<std::string> elemTmpVars;
        std::string pfx = "__soa_set_" + std::to_string(tmpCounter++) + "_";
        for (size_t i = 0; i < K; ++i) {
          std::string tv = pfx + std::to_string(i);
          elemTmpVars.push_back(tv);
          HirStmt fv;
          fv.kind = "var";
          fv.name = tv;
          fv.type = ac.elemPlan.orderedFields[i]->type;
          fv.mutableVar = true;
          fv.expr = makeDefaultLiteralForType(fv.type, s.span);
          fv.span = s.span;
          out.push_back(std::move(fv));
        }
        emitExpandedCtorToFieldVars(rhsClone.get(), ac.elemPlan, elemTmpVars, out, tmpCounter);
        for (size_t i = 0; i < K; ++i) {
          std::string fTy = ac.elemPlan.orderedFields[i]->type;
          auto se = std::make_unique<HirExpr>();
          se->kind = "elem_set";
          se->op = "=";
          se->type = fTy;
          se->receiver = makeLocalExpr(ac.colVars[i], fTy + "[]", s.span);
          se->args.push_back(cloneExpr(idxClone.get()));
          se->args.push_back(makeLocalExpr(elemTmpVars[i], fTy, s.span));
          se->span = s.span;
          HirStmt es;
          es.kind = "expr";
          es.expr = std::move(se);
          es.span = s.span;
          out.push_back(std::move(es));
        }
        continue;
      }
    }
    if (s.kind == "expr" && s.expr && s.expr->kind == "arr_op" && s.expr->op == "push" &&
        !s.expr->optional && s.expr->args.size() == 1 &&
        s.expr->receiver && s.expr->receiver->kind == "local") {
      auto it = active.find(s.expr->receiver->name);
      if (it != active.end()) {
        rewriteSoaExpr(s.expr->args[0], active);
        const auto &ac = it->second;
        const size_t K = ac.colVars.size();
        std::vector<std::string> elemTmpVars;
        std::string pfx = "__soa_el_" + std::to_string(tmpCounter++) + "_";
        for (size_t i = 0; i < K; ++i) {
          std::string tv = pfx + std::to_string(i);
          elemTmpVars.push_back(tv);
          HirStmt fv;
          fv.kind = "var";
          fv.name = tv;
          fv.type = ac.elemPlan.orderedFields[i]->type;
          fv.mutableVar = true;
          fv.expr = makeDefaultLiteralForType(fv.type, s.span);
          fv.span = s.span;
          out.push_back(std::move(fv));
        }
        emitExpandedCtorToFieldVars(s.expr->args[0].get(), ac.elemPlan, elemTmpVars, out, tmpCounter);
        for (size_t i = 0; i < K; ++i) {
          std::string fTy = ac.elemPlan.orderedFields[i]->type;
          HirStmt ps;
          ps.kind = "expr";
          ps.span = s.span;
          auto pe = std::make_unique<HirExpr>();
          pe->kind = "arr_op";
          pe->op = "push";
          pe->type = "u32";
          pe->receiver = makeLocalExpr(ac.colVars[i], fTy + "[]", s.span);
          pe->args.push_back(makeLocalExpr(elemTmpVars[i], fTy, s.span));
          pe->span = s.span;
          ps.expr = std::move(pe);
          out.push_back(std::move(ps));
        }
        continue;
      }
    }

    rewriteSoaExpr(s.expr, active);
    rewriteSoaExpr(s.cond, active);
    rewriteSoaExpr(s.update, active);
    if (s.init) {
      std::vector<HirStmt> iv;
      iv.push_back(std::move(*s.init));
      rewriteSoaStmts(iv, active, tmpCounter);
      *s.init = std::move(iv[0]);
    }
    rewriteSoaStmts(s.thenStmts, active, tmpCounter);
    rewriteSoaStmts(s.elseStmts, active, tmpCounter);
    rewriteSoaStmts(s.body, active, tmpCounter);
    rewriteSoaStmts(s.catchBody, active, tmpCounter);
    rewriteSoaStmts(s.finallyBody, active, tmpCounter);
    for (auto &c : s.cases) {
      rewriteSoaExpr(c.test, active);
      rewriteSoaStmts(c.body, active, tmpCounter);
    }
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

bool runFunctionStructArraySoa(const HirProgram &prog, HirFunction &fn,
                               uint32_t &tmpCounter, HirSroaOptStats &stats) {
  std::map<std::string, uint32_t> declCounts;
  for (const auto &p : fn.params) declCounts[p.name] += 2;
  collectDeclCountsStmts(fn.body, declCounts);

  std::map<std::string, SoaArrayCandidate> cands;
  collectSoaDeclsStmts(prog, fn.body, declCounts, cands, tmpCounter);
  if (cands.empty()) return false;

  checkSoaEscapeStmts(fn.body, cands);
  std::map<std::string, SoaArrayCandidate> active;
  for (auto &[name, ac] : cands) {
    if (!ac.escaped && ac.elemFieldAccesses > 0) active[name] = std::move(ac);
  }
  if (active.empty()) return false;

  stats.flattenedStructArrays += static_cast<uint32_t>(active.size());
  rewriteSoaStmts(fn.body, active, tmpCounter);
  return true;
}

// ============================================================================
// Phase 5: Element-Alias Propagation & Whole-Class Private-Field `Class[]` SoA
// ============================================================================

struct ElemAliasCheckState {
  std::string aliasName;
  std::string arrLocalName;
  std::string thisFieldName;
  std::string idxLocalName;
  bool invalid = false;
  uint32_t propUses = 0;
};

void scanElemAliasSafetyExpr(const HirExpr *e, ElemAliasCheckState &st) {
  if (!e || st.invalid) return;
  llvm::StringRef k = e->kind;
  // Any opaque call / allocation / array op could mutate or resize `this.field` or `arr`
  if (k == "call" || k == "method_call" || k == "call_indirect" || k == "opt_call" ||
      k == "super_ctor" || k == "super_method" || k == "new" || k == "arr_op" ||
      k == "closure" || k == "fn_ref" || k == "env_var") {
    st.invalid = true;
    return;
  }
  if (!st.idxLocalName.empty()) {
    if (k == "assign" && e->left && e->left->kind == "local" && e->left->name == st.idxLocalName) {
      st.invalid = true;
      return;
    }
    if ((k == "unary" || k == "update") && (e->op == "++" || e->op == "--") &&
        e->left && e->left->kind == "local" && e->left->name == st.idxLocalName) {
      st.invalid = true;
      return;
    }
  }
  if (!st.arrLocalName.empty()) {
    if (k == "assign" && e->left && e->left->kind == "local" && e->left->name == st.arrLocalName) {
      st.invalid = true;
      return;
    }
    if (k == "elem_set" && e->receiver && e->receiver->kind == "local" &&
        e->receiver->name == st.arrLocalName) {
      st.invalid = true;
      return;
    }
  }
  if (!st.thisFieldName.empty()) {
    if (k == "prop_set" && e->name == st.thisFieldName) {
      st.invalid = true;
      return;
    }
    if (k == "assign" && e->left && e->left->kind == "prop_get" &&
        e->left->name == st.thisFieldName) {
      st.invalid = true;
      return;
    }
    if (k == "elem_set" && e->receiver && e->receiver->kind == "prop_get" &&
        e->receiver->name == st.thisFieldName) {
      st.invalid = true;
      return;
    }
  }

  if (k == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "local" && e->receiver->name == st.aliasName) {
    st.propUses++;
    return;
  }
  if (k == "prop_set" && e->target.empty() &&
      e->receiver && e->receiver->kind == "local" && e->receiver->name == st.aliasName) {
    st.propUses++;
    scanElemAliasSafetyExpr(e->right.get(), st);
    return;
  }
  if (k == "assign" && e->left && e->left->kind == "prop_get" &&
      !e->left->optional && e->left->target.empty() &&
      e->left->receiver && e->left->receiver->kind == "local" &&
      e->left->receiver->name == st.aliasName) {
    st.propUses++;
    scanElemAliasSafetyExpr(e->right.get(), st);
    return;
  }
  if (k == "local" && e->name == st.aliasName) {
    st.invalid = true;
    return;
  }

  scanElemAliasSafetyExpr(e->left.get(), st);
  scanElemAliasSafetyExpr(e->right.get(), st);
  scanElemAliasSafetyExpr(e->cond.get(), st);
  scanElemAliasSafetyExpr(e->thenExpr.get(), st);
  scanElemAliasSafetyExpr(e->elseExpr.get(), st);
  scanElemAliasSafetyExpr(e->receiver.get(), st);
  for (const auto &a : e->args) scanElemAliasSafetyExpr(a.get(), st);
  for (const auto &pr : e->props) scanElemAliasSafetyExpr(pr.value.get(), st);
}

void scanElemAliasSafetyStmts(llvm::ArrayRef<HirStmt> stmts, ElemAliasCheckState &st) {
  for (const auto &s : stmts) {
    if (st.invalid) return;
    if (s.freshEnv || s.kind == "try" || s.kind == "throw") {
      st.invalid = true;
      return;
    }
    if ((s.kind == "var" || s.kind == "for_of") &&
        (s.name == st.aliasName || (!st.idxLocalName.empty() && s.name == st.idxLocalName) ||
         (!st.arrLocalName.empty() && s.name == st.arrLocalName))) {
      st.invalid = true;
      return;
    }
    scanElemAliasSafetyExpr(s.expr.get(), st);
    scanElemAliasSafetyExpr(s.cond.get(), st);
    scanElemAliasSafetyExpr(s.update.get(), st);
    if (s.init) scanElemAliasSafetyStmts(llvm::ArrayRef<HirStmt>(*s.init), st);
    scanElemAliasSafetyStmts(s.thenStmts, st);
    scanElemAliasSafetyStmts(s.elseStmts, st);
    scanElemAliasSafetyStmts(s.body, st);
    for (const auto &cs : s.cases) {
      scanElemAliasSafetyExpr(cs.test.get(), st);
      scanElemAliasSafetyStmts(cs.body, st);
    }
  }
}

void replaceLocalReceiverWithElemExpr(std::unique_ptr<HirExpr> &e,
                                      const std::string &aliasName,
                                      const HirExpr *elemGetProto) {
  if (!e) return;
  if ((e->kind == "prop_get" || e->kind == "prop_set") && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "local" && e->receiver->name == aliasName) {
    e->receiver = cloneExpr(elemGetProto);
  }
  replaceLocalReceiverWithElemExpr(e->left, aliasName, elemGetProto);
  replaceLocalReceiverWithElemExpr(e->right, aliasName, elemGetProto);
  replaceLocalReceiverWithElemExpr(e->cond, aliasName, elemGetProto);
  replaceLocalReceiverWithElemExpr(e->thenExpr, aliasName, elemGetProto);
  replaceLocalReceiverWithElemExpr(e->elseExpr, aliasName, elemGetProto);
  replaceLocalReceiverWithElemExpr(e->receiver, aliasName, elemGetProto);
  for (auto &a : e->args) replaceLocalReceiverWithElemExpr(a, aliasName, elemGetProto);
  for (auto &pr : e->props) replaceLocalReceiverWithElemExpr(pr.value, aliasName, elemGetProto);
}

void replaceLocalReceiverInStmts(std::vector<HirStmt> &stmts,
                                 const std::string &aliasName,
                                 const HirExpr *elemGetProto) {
  for (auto &s : stmts) {
    replaceLocalReceiverWithElemExpr(s.expr, aliasName, elemGetProto);
    replaceLocalReceiverWithElemExpr(s.cond, aliasName, elemGetProto);
    replaceLocalReceiverWithElemExpr(s.update, aliasName, elemGetProto);
    if (s.init) {
      std::vector<HirStmt> tmp;
      tmp.push_back(std::move(*s.init));
      replaceLocalReceiverInStmts(tmp, aliasName, elemGetProto);
      *s.init = std::move(tmp[0]);
    }
    replaceLocalReceiverInStmts(s.thenStmts, aliasName, elemGetProto);
    replaceLocalReceiverInStmts(s.elseStmts, aliasName, elemGetProto);
    replaceLocalReceiverInStmts(s.body, aliasName, elemGetProto);
    for (auto &cs : s.cases) {
      replaceLocalReceiverWithElemExpr(cs.test, aliasName, elemGetProto);
      replaceLocalReceiverInStmts(cs.body, aliasName, elemGetProto);
    }
  }
}

void propagateImmutableElemGetAliasesInStmts(const HirProgram &prog, std::vector<HirStmt> &stmts) {
  for (auto &s : stmts) {
    propagateImmutableElemGetAliasesInStmts(prog, s.thenStmts);
    propagateImmutableElemGetAliasesInStmts(prog, s.elseStmts);
    propagateImmutableElemGetAliasesInStmts(prog, s.body);
    propagateImmutableElemGetAliasesInStmts(prog, s.catchBody);
    propagateImmutableElemGetAliasesInStmts(prog, s.finallyBody);
    for (auto &cs : s.cases) propagateImmutableElemGetAliasesInStmts(prog, cs.body);
  }

  for (size_t i = 0; i < stmts.size();) {
    HirStmt &s = stmts[i];
    if (s.kind == "var" && !s.mutableVar && !s.captured && s.envSlot < 0 && !s.name.empty() &&
        s.expr && s.expr->kind == "elem_get" && !s.expr->optional && s.expr->receiver) {
      const HirExpr *recv = s.expr->receiver.get();
      const HirExpr *idx = !s.expr->args.empty() ? s.expr->args[0].get() : s.expr->right.get();
      std::string arrTy = recv->type;
      std::string elemTy = unwrapSimpleArrayElem(arrTy);
      CtorExpansionPlan elemPlan;
      bool elemIsPackableStruct = false;
      if (!elemTy.empty() && analyzeSimpleSroaType(prog, elemTy, /*allowClassTypes=*/true, elemPlan)) {
        elemIsPackableStruct = true;
        for (const auto *f : elemPlan.orderedFields) {
          if (!isPackablePureScalarFieldType(f->type)) { elemIsPackableStruct = false; break; }
        }
      }
      if (elemIsPackableStruct && idx && (idx->kind == "local" || idx->kind == "int_lit")) {
        ElemAliasCheckState st;
        st.aliasName = s.name;
        if (idx->kind == "local") st.idxLocalName = idx->name;
        bool recvSupported = false;
        if (recv->kind == "local") {
          st.arrLocalName = recv->name;
          recvSupported = true;
        } else if (recv->kind == "prop_get" && !recv->optional && recv->target.empty() &&
                   recv->receiver && recv->receiver->kind == "this" && !recv->name.empty()) {
          st.thisFieldName = recv->name;
          recvSupported = true;
        }
        if (recvSupported && i + 1 < stmts.size()) {
          llvm::ArrayRef<HirStmt> tail(stmts.data() + i + 1, stmts.size() - (i + 1));
          scanElemAliasSafetyStmts(tail, st);
          if (!st.invalid && st.propUses > 0) {
            std::unique_ptr<HirExpr> proto = cloneExpr(s.expr.get());
            std::vector<HirStmt> tailVec;
            tailVec.reserve(stmts.size() - (i + 1));
            for (size_t k = i + 1; k < stmts.size(); ++k) tailVec.push_back(std::move(stmts[k]));
            replaceLocalReceiverInStmts(tailVec, s.name, proto.get());
            stmts.resize(i);
            for (auto &ts : tailVec) stmts.push_back(std::move(ts));
            continue;
          }
        }
      }
    }
    ++i;
  }
}

struct ClassFieldSoaPlan {
  std::string ownerId;
  std::string ownerName;
  std::string fieldName;
  int32_t origFieldIndex = 0;
  CtorExpansionPlan elemPlan;
  std::vector<std::string> colFieldNames;
  std::vector<int32_t> colFieldIndices;
  bool escaped = false;
  uint32_t elemFieldAccesses = 0;
};

bool isMatchingOwnerRecv(const HirExpr *recv, const ClassFieldSoaPlan &cp) {
  if (!recv || (recv->kind != "this" && recv->kind != "local")) return false;
  llvm::StringRef t = llvm::StringRef(recv->type).trim();
  return (!cp.ownerId.empty() && t == cp.ownerId) || (!cp.ownerName.empty() && t == cp.ownerName);
}

bool isOwnerFieldPropGet(const HirExpr *e, const ClassFieldSoaPlan &cp) {
  return e && e->kind == "prop_get" && !e->optional && e->target.empty() &&
         e->name == cp.fieldName && isMatchingOwnerRecv(e->receiver.get(), cp);
}

void checkClassFieldSoaEscapeExpr(const HirExpr *e, ClassFieldSoaPlan &cp) {
  if (!e || cp.escaped) return;
  if (e->kind == "object_lit" && (e->type == cp.ownerId || e->type == cp.ownerName)) {
    cp.escaped = true;
    return;
  }

  // `owner.F.length`
  if (((e->kind == "arr_op" && e->op == "length" && !e->optional) ||
       (e->kind == "prop_get" && e->name == "length" && !e->optional && e->target.empty())) &&
      isOwnerFieldPropGet(e->receiver.get(), cp)) {
    return;
  }

  // `owner.F[idx].elemField` read
  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      isOwnerFieldPropGet(e->receiver->receiver.get(), cp)) {
    if (findFieldIdxByName(cp.elemPlan, e->name) >= 0) {
      cp.elemFieldAccesses++;
      const HirExpr *idxE = !e->receiver->args.empty() ? e->receiver->args[0].get()
                                                       : e->receiver->right.get();
      checkClassFieldSoaEscapeExpr(idxE, cp);
      return;
    }
    cp.escaped = true;
    return;
  }

  // `owner.F[idx].elemField = rhs` (`prop_set`)
  if (e->kind == "prop_set" && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      isOwnerFieldPropGet(e->receiver->receiver.get(), cp)) {
    if (findFieldIdxByName(cp.elemPlan, e->name) >= 0) {
      cp.elemFieldAccesses++;
      const HirExpr *idxE = !e->receiver->args.empty() ? e->receiver->args[0].get()
                                                       : e->receiver->right.get();
      checkClassFieldSoaEscapeExpr(idxE, cp);
      checkClassFieldSoaEscapeExpr(e->right.get(), cp);
      return;
    }
    cp.escaped = true;
    return;
  }

  // `owner.F[idx].elemField = rhs` (`assign` to `prop_get`)
  if (e->kind == "assign" && e->left && e->left->kind == "prop_get" &&
      !e->left->optional && e->left->target.empty() &&
      e->left->receiver && e->left->receiver->kind == "elem_get" && !e->left->receiver->optional &&
      isOwnerFieldPropGet(e->left->receiver->receiver.get(), cp)) {
    if (findFieldIdxByName(cp.elemPlan, e->left->name) >= 0) {
      cp.elemFieldAccesses++;
      const HirExpr *idxE = !e->left->receiver->args.empty() ? e->left->receiver->args[0].get()
                                                             : e->left->receiver->right.get();
      checkClassFieldSoaEscapeExpr(idxE, cp);
      checkClassFieldSoaEscapeExpr(e->right.get(), cp);
      return;
    }
    cp.escaped = true;
    return;
  }

  // Any other mention of `.fieldName` anywhere in the program escapes!
  if ((e->kind == "prop_get" || e->kind == "prop_set" || e->kind == "opt_prop") &&
      e->name == cp.fieldName) {
    cp.escaped = true;
    return;
  }

  checkClassFieldSoaEscapeExpr(e->left.get(), cp);
  checkClassFieldSoaEscapeExpr(e->right.get(), cp);
  checkClassFieldSoaEscapeExpr(e->cond.get(), cp);
  checkClassFieldSoaEscapeExpr(e->thenExpr.get(), cp);
  checkClassFieldSoaEscapeExpr(e->elseExpr.get(), cp);
  checkClassFieldSoaEscapeExpr(e->receiver.get(), cp);
  for (const auto &a : e->args) checkClassFieldSoaEscapeExpr(a.get(), cp);
  for (const auto &pr : e->props) checkClassFieldSoaEscapeExpr(pr.value.get(), cp);
}

bool matchOwnerFieldArrayLitInitStmt(const HirStmt &s, const ClassFieldSoaPlan &cp,
                                     const HirExpr *&ownerRecvOut,
                                     const HirExpr *&arrLitOut) {
  ownerRecvOut = nullptr;
  arrLitOut = nullptr;
  if (s.kind != "expr" || !s.expr) return false;
  const HirExpr *ex = s.expr.get();
  const HirExpr *rhs = nullptr;
  const HirExpr *recv = nullptr;
  if (ex->kind == "prop_set" && (ex->op.empty() || ex->op == "=") && ex->target.empty() &&
      ex->name == cp.fieldName && isMatchingOwnerRecv(ex->receiver.get(), cp)) {
    recv = ex->receiver.get();
    rhs = ex->right.get();
  } else if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") &&
             isOwnerFieldPropGet(ex->left.get(), cp)) {
    recv = ex->left->receiver.get();
    rhs = ex->right.get();
  }
  if (!recv || !rhs || rhs->kind != "array_lit") return false;
  for (const auto &el : rhs->args) {
    if (!el || el->kind == "spread" || !canExpandInitExpr(el.get(), cp.elemPlan)) return false;
  }
  ownerRecvOut = recv;
  arrLitOut = rhs;
  return true;
}

bool matchOwnerFieldPushStmt(const HirStmt &s, const ClassFieldSoaPlan &cp,
                             const HirExpr *&ownerRecvOut,
                             const HirExpr *&pushedOut) {
  ownerRecvOut = nullptr;
  pushedOut = nullptr;
  if (s.kind != "expr" || !s.expr) return false;
  const HirExpr *ex = s.expr.get();
  if (ex->kind == "arr_op" && ex->op == "push" && !ex->optional && ex->args.size() == 1 &&
      isOwnerFieldPropGet(ex->receiver.get(), cp) &&
      canExpandInitExpr(ex->args[0].get(), cp.elemPlan)) {
    ownerRecvOut = ex->receiver->receiver.get();
    pushedOut = ex->args[0].get();
    return true;
  }
  return false;
}

void checkClassFieldSoaEscapeStmts(llvm::ArrayRef<HirStmt> stmts, ClassFieldSoaPlan &cp) {
  for (const auto &s : stmts) {
    if (cp.escaped) return;
    const HirExpr *ownerRecv = nullptr;
    const HirExpr *arrLit = nullptr;
    if (matchOwnerFieldArrayLitInitStmt(s, cp, ownerRecv, arrLit)) {
      for (const auto &el : arrLit->args) {
        for (const auto &a : el->args) checkClassFieldSoaEscapeExpr(a.get(), cp);
        for (const auto &pr : el->props) checkClassFieldSoaEscapeExpr(pr.value.get(), cp);
      }
      continue;
    }
    const HirExpr *pushed = nullptr;
    if (matchOwnerFieldPushStmt(s, cp, ownerRecv, pushed)) {
      for (const auto &a : pushed->args) checkClassFieldSoaEscapeExpr(a.get(), cp);
      for (const auto &pr : pushed->props) checkClassFieldSoaEscapeExpr(pr.value.get(), cp);
      continue;
    }
    checkClassFieldSoaEscapeExpr(s.expr.get(), cp);
    checkClassFieldSoaEscapeExpr(s.cond.get(), cp);
    checkClassFieldSoaEscapeExpr(s.update.get(), cp);
    if (s.init) checkClassFieldSoaEscapeStmts(llvm::ArrayRef<HirStmt>(*s.init), cp);
    checkClassFieldSoaEscapeStmts(s.thenStmts, cp);
    checkClassFieldSoaEscapeStmts(s.elseStmts, cp);
    checkClassFieldSoaEscapeStmts(s.body, cp);
    checkClassFieldSoaEscapeStmts(s.catchBody, cp);
    checkClassFieldSoaEscapeStmts(s.finallyBody, cp);
    for (const auto &cs : s.cases) {
      checkClassFieldSoaEscapeExpr(cs.test.get(), cp);
      checkClassFieldSoaEscapeStmts(cs.body, cp);
    }
  }
}

std::unique_ptr<HirExpr> makeColFieldPropGet(const HirExpr *ownerRecv,
                                             const ClassFieldSoaPlan &cp,
                                             size_t colIdx,
                                             const HirSpan &sp) {
  std::string colArrTy = cp.elemPlan.orderedFields[colIdx]->type + "[]";
  auto pg = std::make_unique<HirExpr>();
  pg->kind = "prop_get";
  pg->type = colArrTy;
  pg->name = cp.colFieldNames[colIdx];
  pg->fieldIndex = cp.colFieldIndices[colIdx];
  pg->ownerType = cp.ownerId;
  pg->receiver = cloneExpr(ownerRecv);
  pg->span = sp;
  return pg;
}

void rewriteClassFieldSoaExpr(std::unique_ptr<HirExpr> &e, const ClassFieldSoaPlan &cp) {
  if (!e) return;
  rewriteClassFieldSoaExpr(e->left, cp);
  rewriteClassFieldSoaExpr(e->right, cp);
  rewriteClassFieldSoaExpr(e->cond, cp);
  rewriteClassFieldSoaExpr(e->thenExpr, cp);
  rewriteClassFieldSoaExpr(e->elseExpr, cp);
  for (auto &a : e->args) rewriteClassFieldSoaExpr(a, cp);
  for (auto &pr : e->props) rewriteClassFieldSoaExpr(pr.value, cp);

  if (((e->kind == "arr_op" && e->op == "length" && !e->optional) ||
       (e->kind == "prop_get" && e->name == "length" && !e->optional && e->target.empty())) &&
      isOwnerFieldPropGet(e->receiver.get(), cp)) {
    e->receiver = makeColFieldPropGet(e->receiver->receiver.get(), cp, 0, e->receiver->span);
    return;
  }

  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      isOwnerFieldPropGet(e->receiver->receiver.get(), cp)) {
    int32_t fi = findFieldIdxByName(cp.elemPlan, e->name);
    if (fi >= 0) {
      std::unique_ptr<HirExpr> ownerRecv = std::move(e->receiver->receiver->receiver);
      std::unique_ptr<HirExpr> idxE = !e->receiver->args.empty()
                                          ? std::move(e->receiver->args[0])
                                          : std::move(e->receiver->right);
      rewriteClassFieldSoaExpr(idxE, cp);
      std::string fTy = cp.elemPlan.orderedFields[fi]->type;
      auto ge = std::make_unique<HirExpr>();
      ge->kind = "elem_get";
      ge->type = fTy;
      ge->receiver = makeColFieldPropGet(ownerRecv.get(), cp, static_cast<size_t>(fi), e->span);
      ge->args.push_back(std::move(idxE));
      ge->span = e->span;
      e = std::move(ge);
      return;
    }
  }

  if (e->kind == "prop_set" && e->target.empty() &&
      e->receiver && e->receiver->kind == "elem_get" && !e->receiver->optional &&
      isOwnerFieldPropGet(e->receiver->receiver.get(), cp)) {
    int32_t fi = findFieldIdxByName(cp.elemPlan, e->name);
    if (fi >= 0) {
      std::unique_ptr<HirExpr> ownerRecv = std::move(e->receiver->receiver->receiver);
      std::unique_ptr<HirExpr> idxE = !e->receiver->args.empty()
                                          ? std::move(e->receiver->args[0])
                                          : std::move(e->receiver->right);
      rewriteClassFieldSoaExpr(idxE, cp);
      std::string fTy = cp.elemPlan.orderedFields[fi]->type;
      auto se = std::make_unique<HirExpr>();
      se->kind = "elem_set";
      se->op = e->op.empty() ? "=" : e->op;
      se->type = fTy;
      se->receiver = makeColFieldPropGet(ownerRecv.get(), cp, static_cast<size_t>(fi), e->span);
      se->args.push_back(std::move(idxE));
      se->args.push_back(std::move(e->right));
      se->span = e->span;
      e = std::move(se);
      return;
    }
  }

  rewriteClassFieldSoaExpr(e->receiver, cp);
}

void rewriteClassFieldSoaStmts(std::vector<HirStmt> &stmts, const ClassFieldSoaPlan &cp,
                               uint32_t &tmpCounter) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size() + 8);
  for (auto &s : stmts) {
    const HirExpr *ownerRecv = nullptr;
    const HirExpr *arrLit = nullptr;
    if (matchOwnerFieldArrayLitInitStmt(s, cp, ownerRecv, arrLit)) {
      std::unique_ptr<HirExpr> savedOwner = cloneExpr(ownerRecv);
      const size_t M = arrLit->args.size();
      const size_t K = cp.colFieldNames.size();
      std::vector<std::unique_ptr<HirExpr>> clonedElems;
      clonedElems.reserve(M);
      for (const auto &el : arrLit->args) {
        auto ce = cloneExpr(el.get());
        rewriteClassFieldSoaExpr(ce, cp);
        clonedElems.push_back(std::move(ce));
      }
      std::vector<std::vector<std::string>> elemFieldVars(M);
      for (size_t m = 0; m < M; ++m) {
        std::string pfx = "__csoa_init_" + std::to_string(tmpCounter++) + "_";
        for (size_t k = 0; k < K; ++k) {
          std::string tv = pfx + std::to_string(k);
          elemFieldVars[m].push_back(tv);
          HirStmt fv;
          fv.kind = "var";
          fv.name = tv;
          fv.type = cp.elemPlan.orderedFields[k]->type;
          fv.mutableVar = true;
          fv.expr = makeDefaultLiteralForType(fv.type, s.span);
          fv.span = s.span;
          out.push_back(std::move(fv));
        }
        emitExpandedCtorToFieldVars(clonedElems[m].get(), cp.elemPlan, elemFieldVars[m], out, tmpCounter);
      }
      for (size_t k = 0; k < K; ++k) {
        std::string fTy = cp.elemPlan.orderedFields[k]->type;
        std::string arrTy = fTy + "[]";
        auto al = std::make_unique<HirExpr>();
        al->kind = "array_lit";
        al->type = arrTy;
        al->span = s.span;
        for (size_t m = 0; m < M; ++m) {
          al->args.push_back(makeLocalExpr(elemFieldVars[m][k], fTy, s.span));
        }
        auto ps = std::make_unique<HirExpr>();
        ps->kind = "prop_set";
        ps->op = "=";
        ps->type = arrTy;
        ps->name = cp.colFieldNames[k];
        ps->fieldIndex = cp.colFieldIndices[k];
        ps->ownerType = cp.ownerId;
        ps->receiver = cloneExpr(savedOwner.get());
        ps->right = std::move(al);
        ps->span = s.span;
        HirStmt st;
        st.kind = "expr";
        st.expr = std::move(ps);
        st.span = s.span;
        out.push_back(std::move(st));
      }
      continue;
    }

    const HirExpr *pushed = nullptr;
    if (matchOwnerFieldPushStmt(s, cp, ownerRecv, pushed)) {
      std::unique_ptr<HirExpr> savedOwner = cloneExpr(ownerRecv);
      std::unique_ptr<HirExpr> clonedPushed = cloneExpr(pushed);
      rewriteClassFieldSoaExpr(clonedPushed, cp);
      const size_t K = cp.colFieldNames.size();
      std::vector<std::string> elemTmpVars;
      std::string pfx = "__csoa_push_" + std::to_string(tmpCounter++) + "_";
      for (size_t k = 0; k < K; ++k) {
        std::string tv = pfx + std::to_string(k);
        elemTmpVars.push_back(tv);
        HirStmt fv;
        fv.kind = "var";
        fv.name = tv;
        fv.type = cp.elemPlan.orderedFields[k]->type;
        fv.mutableVar = true;
        fv.expr = makeDefaultLiteralForType(fv.type, s.span);
        fv.span = s.span;
        out.push_back(std::move(fv));
      }
      emitExpandedCtorToFieldVars(clonedPushed.get(), cp.elemPlan, elemTmpVars, out, tmpCounter);
      for (size_t k = 0; k < K; ++k) {
        std::string fTy = cp.elemPlan.orderedFields[k]->type;
        auto pe = std::make_unique<HirExpr>();
        pe->kind = "arr_op";
        pe->op = "push";
        pe->type = "u32";
        pe->receiver = makeColFieldPropGet(savedOwner.get(), cp, k, s.span);
        pe->args.push_back(makeLocalExpr(elemTmpVars[k], fTy, s.span));
        pe->span = s.span;
        HirStmt st;
        st.kind = "expr";
        st.expr = std::move(pe);
        st.span = s.span;
        out.push_back(std::move(st));
      }
      continue;
    }

    rewriteClassFieldSoaExpr(s.expr, cp);
    rewriteClassFieldSoaExpr(s.cond, cp);
    rewriteClassFieldSoaExpr(s.update, cp);
    if (s.init) {
      std::vector<HirStmt> iv;
      iv.push_back(std::move(*s.init));
      rewriteClassFieldSoaStmts(iv, cp, tmpCounter);
      *s.init = std::move(iv[0]);
    }
    rewriteClassFieldSoaStmts(s.thenStmts, cp, tmpCounter);
    rewriteClassFieldSoaStmts(s.elseStmts, cp, tmpCounter);
    rewriteClassFieldSoaStmts(s.body, cp, tmpCounter);
    rewriteClassFieldSoaStmts(s.catchBody, cp, tmpCounter);
    rewriteClassFieldSoaStmts(s.finallyBody, cp, tmpCounter);
    for (auto &cs : s.cases) {
      rewriteClassFieldSoaExpr(cs.test, cp);
      rewriteClassFieldSoaStmts(cs.body, cp, tmpCounter);
    }
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

void runWholeClassFieldStructArraySoa(HirProgram &prog, uint32_t &tmpCounter,
                                      HirSroaOptStats &stats) {
  for (const auto &fn : prog.functions) {
    if (fn.isInterpreted()) return;
  }
  std::set<std::string> exportedTargets;
  for (const auto &[_, tid] : prog.exports) exportedTargets.insert(tid);
  for (const auto &mod : prog.modules) {
    for (const auto &[_, tid] : mod.exports) exportedTargets.insert(tid);
  }

  std::map<std::string, uint32_t> fieldOrMethodNameCounts;
  for (const auto &td : prog.types) {
    for (const auto &f : td.fields) fieldOrMethodNameCounts[f.name]++;
    for (const auto &sf : td.staticFields) fieldOrMethodNameCounts[sf.name]++;
    for (const auto &m : td.methods) fieldOrMethodNameCounts[m.name]++;
  }

  std::vector<ClassFieldSoaPlan> accepted;
  for (const auto &td : prog.types) {
    if (td.kind != "class" || td.isAbi || !td.baseClass.empty() || !td.implements.empty()) continue;
    if (exportedTargets.count(td.id) || (!td.name.empty() && exportedTargets.count(td.name))) continue;
    bool hasSub = false;
    for (const auto &other : prog.types) {
      if (&other != &td && (other.baseClass == td.id || (!td.name.empty() && other.baseClass == td.name))) {
        hasSub = true;
        break;
      }
    }
    if (hasSub) continue;

    int32_t maxIdx = -1;
    for (const auto &f : td.fields) {
      if (f.index > maxIdx) maxIdx = f.index;
    }

    for (const auto &f : td.fields) {
      if (f.isStatic || f.optional || f.defaultVal != nullptr || f.name.empty()) continue;
      if (fieldOrMethodNameCounts[f.name] != 1) continue;
      std::string elemTy = unwrapSimpleArrayElem(f.type);
      if (elemTy.empty()) continue;
      CtorExpansionPlan elemPlan;
      if (!analyzeSimpleSroaType(prog, elemTy, /*allowClassTypes=*/true, elemPlan)) continue;
      bool allScalar = true;
      for (const auto *ef : elemPlan.orderedFields) {
        if (!isPackablePureScalarFieldType(ef->type)) { allScalar = false; break; }
      }
      if (!allScalar) continue;

      ClassFieldSoaPlan cp;
      cp.ownerId = td.id;
      cp.ownerName = td.name;
      cp.fieldName = f.name;
      cp.origFieldIndex = f.index;
      cp.elemPlan = std::move(elemPlan);
      for (size_t k = 0; k < cp.elemPlan.orderedFields.size(); ++k) {
        cp.colFieldNames.push_back(f.name + "__soa_" + std::to_string(k));
        cp.colFieldIndices.push_back(k == 0 ? f.index : (++maxIdx));
      }

      for (const auto &g : prog.globals) {
        checkClassFieldSoaEscapeExpr(g.initExpr.get(), cp);
      }
      for (const auto &fn : prog.functions) {
        checkClassFieldSoaEscapeStmts(fn.body, cp);
        if (cp.escaped) break;
      }
      if (!cp.escaped && cp.elemFieldAccesses > 0) {
        accepted.push_back(std::move(cp));
      }
    }
  }

  for (const auto &cp : accepted) {
    auto tit = prog.typeIndexById.find(cp.ownerId);
    if (tit == prog.typeIndexById.end()) continue;
    HirTypeDecl &ownerTd = prog.types[tit->second];
    std::vector<HirField> newFields;
    for (auto &f : ownerTd.fields) {
      if (f.name == cp.fieldName) {
        HirField f0;
        f0.name = cp.colFieldNames[0];
        f0.type = cp.elemPlan.orderedFields[0]->type + "[]";
        f0.index = cp.colFieldIndices[0];
        f0.span = f.span;
        newFields.push_back(std::move(f0));
      } else {
        newFields.push_back(std::move(f));
      }
    }
    for (size_t k = 1; k < cp.colFieldNames.size(); ++k) {
      HirField fk;
      fk.name = cp.colFieldNames[k];
      fk.type = cp.elemPlan.orderedFields[k]->type + "[]";
      fk.index = cp.colFieldIndices[k];
      fk.span = ownerTd.span;
      newFields.push_back(std::move(fk));
    }
    ownerTd.fields = std::move(newFields);

    for (auto &fn : prog.functions) {
      rewriteClassFieldSoaStmts(fn.body, cp, tmpCounter);
    }
    stats.flattenedStructArrays++;
  }
  if (!accepted.empty()) {
    prog.buildIndexes();
  }
}

// ============================================================================
// Whole-Class Immutable Pure-Scalar `@value` Field Flattening (`Aircraft`, `Collision`, `Motion`)
// ============================================================================

struct FlattenedHostFieldInfo {
  std::string fieldName;
  int32_t origFieldIndex = 0;
  CtorExpansionPlan valPlan;
  std::vector<std::string> subFieldNames;
  std::vector<int32_t> subFieldIndices;
};

struct HostClassValueFlattenPlan {
  std::string ownerId;
  std::string ownerName;
  std::vector<FlattenedHostFieldInfo> flatFields;
  bool expandDirectCtor = false;
  std::string ctorFnId;
  std::vector<int32_t> paramToFlatIdx; // -1 if param is kept as-is, >=0 index into flatFields
  bool invalid = false;
};

const FlattenedHostFieldInfo *findFlattenedHostField(const HostClassValueFlattenPlan &hp,
                                                     llvm::StringRef fname) {
  for (const auto &ff : hp.flatFields) {
    if (ff.fieldName == fname) return &ff;
  }
  return nullptr;
}

bool isStaticOwnerReceiverExpr(const HirProgram &prog, const HirExpr *recv,
                               const HostClassValueFlattenPlan &hp) {
  if (!recv) return false;
  std::string baseTy = stripNullish(recv->type);
  if (baseTy.empty() || isUnionType(baseTy)) return false;
  const auto *rtd = prog.findType(baseTy);
  if (!rtd) return false;
  return rtd->id == hp.ownerId;
}

bool isAmbiguousReceiverForFieldName(const HirProgram &prog, const HirExpr *recv) {
  if (!recv) return true;
  std::string baseTy = stripNullish(recv->type);
  if (baseTy.empty() || isUnionType(baseTy)) return true;
  const auto *rtd = prog.findType(baseTy);
  if (!rtd) return true;
  return rtd->kind == "interface";
}

bool matchDirectTopLevelOwnerFieldSetStmt(const HirProgram &prog, const HirStmt &s,
                                          const HostClassValueFlattenPlan &hp,
                                          const FlattenedHostFieldInfo *&ffOut,
                                          const HirExpr *&ownerRecvOut,
                                          const HirExpr *&rhsOut) {
  ffOut = nullptr;
  ownerRecvOut = nullptr;
  rhsOut = nullptr;
  if (s.kind != "expr" || !s.expr) return false;
  const HirExpr *ex = s.expr.get();
  if (ex->kind == "prop_set" && (ex->op.empty() || ex->op == "=") && ex->target.empty() &&
      !ex->optional && isStaticOwnerReceiverExpr(prog, ex->receiver.get(), hp)) {
    if (const auto *ff = findFlattenedHostField(hp, ex->name)) {
      ffOut = ff;
      ownerRecvOut = ex->receiver.get();
      rhsOut = ex->right.get();
      return rhsOut != nullptr;
    }
  }
  if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") && ex->left &&
      ex->left->kind == "prop_get" && !ex->left->optional && ex->left->target.empty() &&
      isStaticOwnerReceiverExpr(prog, ex->left->receiver.get(), hp)) {
    if (const auto *ff = findFlattenedHostField(hp, ex->left->name)) {
      ffOut = ff;
      ownerRecvOut = ex->left->receiver.get();
      rhsOut = ex->right.get();
      return rhsOut != nullptr;
    }
  }
  return false;
}

void checkHostValueFlattenSafetyExpr(const HirProgram &prog, const HirExpr *e,
                                     HostClassValueFlattenPlan &hp,
                                     const std::set<std::string> &watchedFieldNames) {
  if (!e || hp.invalid) return;
  if ((e->kind == "object_lit" || e->kind == "obj_lit") &&
      (e->type == hp.ownerId || (!hp.ownerName.empty() && e->type == hp.ownerName))) {
    hp.invalid = true;
    return;
  }
  if (e->kind == "new" &&
      (e->type == hp.ownerId || e->ownerType == hp.ownerId ||
       (!hp.ownerName.empty() && (e->type == hp.ownerName || e->ownerType == hp.ownerName)) ||
       (!hp.ctorFnId.empty() && e->target == hp.ctorFnId))) {
    if (hp.expandDirectCtor && e->args.size() != hp.paramToFlatIdx.size()) {
      hp.expandDirectCtor = false;
    }
    for (const auto &a : e->args) {
      if (a && a->kind == "spread") hp.expandDirectCtor = false;
    }
  }
  if (watchedFieldNames.count(e->name)) {
    if (e->kind == "opt_prop") {
      hp.invalid = true;
      return;
    }
    if (e->kind == "prop_set") {
      // Nested prop_set on owner's flattened field is disallowed (top-level statements skip here).
      if (isAmbiguousReceiverForFieldName(prog, e->receiver.get()) ||
          isStaticOwnerReceiverExpr(prog, e->receiver.get(), hp)) {
        hp.invalid = true;
        return;
      }
    }
    if (e->kind == "prop_get") {
      if (isAmbiguousReceiverForFieldName(prog, e->receiver.get())) {
        hp.invalid = true;
        return;
      }
      if (isStaticOwnerReceiverExpr(prog, e->receiver.get(), hp)) {
        if (e->optional || !e->target.empty()) {
          hp.invalid = true;
          return;
        }
        // Require pure duplicable receiver (`this` or `local`) for multi-slot reconstruction!
        if (e->receiver->kind != "this" && e->receiver->kind != "local") {
          hp.invalid = true;
          return;
        }
      }
    }
  }
  if (e->kind == "assign" && e->left && e->left->kind == "prop_get" &&
      watchedFieldNames.count(e->left->name)) {
    if (isAmbiguousReceiverForFieldName(prog, e->left->receiver.get()) ||
        isStaticOwnerReceiverExpr(prog, e->left->receiver.get(), hp)) {
      hp.invalid = true;
      return;
    }
  }

  checkHostValueFlattenSafetyExpr(prog, e->left.get(), hp, watchedFieldNames);
  checkHostValueFlattenSafetyExpr(prog, e->right.get(), hp, watchedFieldNames);
  checkHostValueFlattenSafetyExpr(prog, e->cond.get(), hp, watchedFieldNames);
  checkHostValueFlattenSafetyExpr(prog, e->thenExpr.get(), hp, watchedFieldNames);
  checkHostValueFlattenSafetyExpr(prog, e->elseExpr.get(), hp, watchedFieldNames);
  checkHostValueFlattenSafetyExpr(prog, e->receiver.get(), hp, watchedFieldNames);
  for (const auto &a : e->args) checkHostValueFlattenSafetyExpr(prog, a.get(), hp, watchedFieldNames);
  for (const auto &pr : e->props) checkHostValueFlattenSafetyExpr(prog, pr.value.get(), hp, watchedFieldNames);
}

void checkHostValueFlattenSafetyStmts(const HirProgram &prog, llvm::ArrayRef<HirStmt> stmts,
                                      HostClassValueFlattenPlan &hp,
                                      const std::set<std::string> &watchedFieldNames) {
  for (const auto &s : stmts) {
    if (hp.invalid) return;
    const FlattenedHostFieldInfo *ff = nullptr;
    const HirExpr *ownerRecv = nullptr;
    const HirExpr *rhs = nullptr;
    if (matchDirectTopLevelOwnerFieldSetStmt(prog, s, hp, ff, ownerRecv, rhs)) {
      checkHostValueFlattenSafetyExpr(prog, ownerRecv, hp, watchedFieldNames);
      checkHostValueFlattenSafetyExpr(prog, rhs, hp, watchedFieldNames);
      continue;
    }
    checkHostValueFlattenSafetyExpr(prog, s.expr.get(), hp, watchedFieldNames);
    checkHostValueFlattenSafetyExpr(prog, s.cond.get(), hp, watchedFieldNames);
    checkHostValueFlattenSafetyExpr(prog, s.update.get(), hp, watchedFieldNames);
    if (s.init) checkHostValueFlattenSafetyStmts(prog, llvm::ArrayRef<HirStmt>(*s.init), hp, watchedFieldNames);
    checkHostValueFlattenSafetyStmts(prog, s.thenStmts, hp, watchedFieldNames);
    checkHostValueFlattenSafetyStmts(prog, s.elseStmts, hp, watchedFieldNames);
    checkHostValueFlattenSafetyStmts(prog, s.body, hp, watchedFieldNames);
    checkHostValueFlattenSafetyStmts(prog, s.catchBody, hp, watchedFieldNames);
    checkHostValueFlattenSafetyStmts(prog, s.finallyBody, hp, watchedFieldNames);
    for (const auto &cs : s.cases) {
      checkHostValueFlattenSafetyExpr(prog, cs.test.get(), hp, watchedFieldNames);
      checkHostValueFlattenSafetyStmts(prog, cs.body, hp, watchedFieldNames);
    }
  }
}

std::unique_ptr<HirExpr> makeHostFlatSubPropGet(const HirExpr *ownerRecv,
                                                const HostClassValueFlattenPlan &hp,
                                                const FlattenedHostFieldInfo &ff,
                                                size_t subIdx,
                                                const HirSpan &sp) {
  auto pg = std::make_unique<HirExpr>();
  pg->kind = "prop_get";
  pg->type = ff.valPlan.orderedFields[subIdx]->type;
  pg->name = ff.subFieldNames[subIdx];
  pg->fieldIndex = ff.subFieldIndices[subIdx];
  pg->ownerType = hp.ownerId;
  pg->receiver = cloneExpr(ownerRecv);
  pg->span = sp;
  return pg;
}

void rewriteHostValueFlattenExpr(const HirProgram &prog, std::unique_ptr<HirExpr> &e,
                                 const HostClassValueFlattenPlan &hp,
                                 bool canHoistStmts,
                                 std::vector<HirStmt> &hoistedOut,
                                 uint32_t &tmpCounter) {
  if (!e) return;

  if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
    rewriteHostValueFlattenExpr(prog, e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
    rewriteHostValueFlattenExpr(prog, e->right, hp, false, hoistedOut, tmpCounter);
    return;
  }
  if (e->kind == "nullish") {
    rewriteHostValueFlattenExpr(prog, e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
    rewriteHostValueFlattenExpr(prog, e->right, hp, false, hoistedOut, tmpCounter);
    return;
  }
  if (e->kind == "ternary") {
    rewriteHostValueFlattenExpr(prog, e->cond, hp, canHoistStmts, hoistedOut, tmpCounter);
    rewriteHostValueFlattenExpr(prog, e->thenExpr, hp, false, hoistedOut, tmpCounter);
    rewriteHostValueFlattenExpr(prog, e->elseExpr, hp, false, hoistedOut, tmpCounter);
    return;
  }
  if (e->kind == "assign" && (e->op == "||=" || e->op == "&&=" || e->op == ("??" "="))) {
    rewriteHostValueFlattenExpr(prog, e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
    rewriteHostValueFlattenExpr(prog, e->right, hp, false, hoistedOut, tmpCounter);
    return;
  }

  // Direct chained read: `owner.flatField.valSubField` -> `owner.flatField__vf_k`!
  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "prop_get" && !e->receiver->optional &&
      e->receiver->target.empty() &&
      isStaticOwnerReceiverExpr(prog, e->receiver->receiver.get(), hp)) {
    if (const auto *ff = findFlattenedHostField(hp, e->receiver->name)) {
      int32_t subIdx = findFieldIdxByName(ff->valPlan, e->name);
      if (subIdx >= 0) {
        std::unique_ptr<HirExpr> ownerRecv = std::move(e->receiver->receiver);
        rewriteHostValueFlattenExpr(prog, ownerRecv, hp, canHoistStmts, hoistedOut, tmpCounter);
        e = makeHostFlatSubPropGet(ownerRecv.get(), hp, *ff, static_cast<size_t>(subIdx), e->span);
        return;
      }
    }
  }

  rewriteHostValueFlattenExpr(prog, e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteHostValueFlattenExpr(prog, e->right, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteHostValueFlattenExpr(prog, e->cond, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteHostValueFlattenExpr(prog, e->thenExpr, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteHostValueFlattenExpr(prog, e->elseExpr, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteHostValueFlattenExpr(prog, e->receiver, hp, canHoistStmts, hoistedOut, tmpCounter);
  for (auto &a : e->args) rewriteHostValueFlattenExpr(prog, a, hp, canHoistStmts, hoistedOut, tmpCounter);
  for (auto &pr : e->props) rewriteHostValueFlattenExpr(prog, pr.value, hp, canHoistStmts, hoistedOut, tmpCounter);

  // Reconstruct `new ValueType(owner.f__vf_0, ..., owner.f__vf_{K-1})` on `owner.f` read
  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      isStaticOwnerReceiverExpr(prog, e->receiver.get(), hp)) {
    if (const auto *ff = findFlattenedHostField(hp, e->name)) {
      auto ne = std::make_unique<HirExpr>();
      ne->kind = "new";
      ne->type = ff->valPlan.td->id;
      ne->ownerType = ff->valPlan.td->id;
      ne->target = ff->valPlan.ctorFn ? ff->valPlan.ctorFn->id : ff->valPlan.td->constructorId;
      ne->span = e->span;
      for (size_t k = 0; k < ff->subFieldNames.size(); ++k) {
        ne->args.push_back(makeHostFlatSubPropGet(e->receiver.get(), hp, *ff, k, e->span));
      }
      e = std::move(ne);
      return;
    }
  }

  // Expand `new Owner(arg0, ...)` arguments when `hp.expandDirectCtor` is active!
  if (hp.expandDirectCtor && e->kind == "new" &&
      (e->type == hp.ownerId || e->ownerType == hp.ownerId ||
       (!hp.ownerName.empty() && (e->type == hp.ownerName || e->ownerType == hp.ownerName)) ||
       (!hp.ctorFnId.empty() && e->target == hp.ctorFnId)) &&
      e->args.size() == hp.paramToFlatIdx.size()) {
    std::vector<std::unique_ptr<HirExpr>> newArgs;
    for (size_t pi = 0; pi < e->args.size(); ++pi) {
      int32_t fi = hp.paramToFlatIdx[pi];
      if (fi < 0) {
        newArgs.push_back(std::move(e->args[pi]));
        continue;
      }
      const auto &ff = hp.flatFields[static_cast<size_t>(fi)];
      const size_t K = ff.subFieldNames.size();
      std::unique_ptr<HirExpr> argE = std::move(e->args[pi]);
      // Fast inline unpack when `argE` is `new ValueType(x, y, z)` (direct identity ctor!) or `local`!
      if (argE->kind == "new" && ff.valPlan.isDirectIdentityCtor &&
          argE->args.size() == K &&
          (argE->type == ff.valPlan.td->id || argE->type == ff.valPlan.td->name ||
           argE->ownerType == ff.valPlan.td->id || argE->ownerType == ff.valPlan.td->name)) {
        for (size_t k = 0; k < K; ++k) newArgs.push_back(std::move(argE->args[k]));
        continue;
      }
      if (argE->kind != "local" && canHoistStmts) {
        std::string tmpName = "__vf_arg_" + std::to_string(tmpCounter++);
        HirStmt vs;
        vs.kind = "var";
        vs.name = tmpName;
        vs.type = ff.valPlan.td->id;
        vs.mutableVar = false;
        vs.expr = std::move(argE);
        vs.span = e->span;
        hoistedOut.push_back(std::move(vs));
        argE = makeLocalExpr(tmpName, ff.valPlan.td->id, e->span);
      }
      for (size_t k = 0; k < K; ++k) {
        const HirField *vf = ff.valPlan.orderedFields[k];
        auto pg = std::make_unique<HirExpr>();
        pg->kind = "prop_get";
        pg->type = vf->type;
        pg->name = vf->name;
        pg->fieldIndex = vf->index;
        pg->ownerType = ff.valPlan.td->id;
        pg->receiver = cloneExpr(argE.get());
        pg->span = e->span;
        newArgs.push_back(std::move(pg));
      }
    }
    e->args = std::move(newArgs);
  }
}

void rewriteHostValueFlattenStmts(const HirProgram &prog, std::vector<HirStmt> &stmts,
                                  const HostClassValueFlattenPlan &hp,
                                  uint32_t &tmpCounter) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size() + 8);
  for (auto &s : stmts) {
    const FlattenedHostFieldInfo *ff = nullptr;
    const HirExpr *ownerRecv = nullptr;
    const HirExpr *rhs = nullptr;
    if (matchDirectTopLevelOwnerFieldSetStmt(prog, s, hp, ff, ownerRecv, rhs)) {
      std::unique_ptr<HirExpr> recvClone = cloneExpr(ownerRecv);
      std::unique_ptr<HirExpr> rhsClone = cloneExpr(rhs);
      std::vector<HirStmt> hoisted;
      rewriteHostValueFlattenExpr(prog, recvClone, hp, true, hoisted, tmpCounter);
      rewriteHostValueFlattenExpr(prog, rhsClone, hp, true, hoisted, tmpCounter);
      for (auto &hs : hoisted) out.push_back(std::move(hs));

      if (recvClone->kind != "this" && recvClone->kind != "local") {
        std::string rTmp = "__vf_recv_" + std::to_string(tmpCounter++);
        HirStmt rvs;
        rvs.kind = "var";
        rvs.name = rTmp;
        rvs.type = hp.ownerId;
        rvs.mutableVar = false;
        rvs.expr = std::move(recvClone);
        rvs.span = s.span;
        out.push_back(std::move(rvs));
        recvClone = makeLocalExpr(rTmp, hp.ownerId, s.span);
      }

      const size_t K = ff->subFieldNames.size();
      if (canExpandInitExpr(rhsClone.get(), ff->valPlan)) {
        std::vector<std::string> tmpVars;
        std::string pfx = "__vf_set_" + std::to_string(tmpCounter++) + "_";
        for (size_t k = 0; k < K; ++k) {
          std::string tv = pfx + std::to_string(k);
          tmpVars.push_back(tv);
          HirStmt fv;
          fv.kind = "var";
          fv.name = tv;
          fv.type = ff->valPlan.orderedFields[k]->type;
          fv.mutableVar = true;
          fv.expr = makeDefaultLiteralForType(fv.type, s.span);
          fv.span = s.span;
          out.push_back(std::move(fv));
        }
        emitExpandedCtorToFieldVars(rhsClone.get(), ff->valPlan, tmpVars, out, tmpCounter);
        for (size_t k = 0; k < K; ++k) {
          std::string fTy = ff->valPlan.orderedFields[k]->type;
          auto ps = std::make_unique<HirExpr>();
          ps->kind = "prop_set";
          ps->op = "=";
          ps->type = fTy;
          ps->name = ff->subFieldNames[k];
          ps->fieldIndex = ff->subFieldIndices[k];
          ps->ownerType = hp.ownerId;
          ps->receiver = cloneExpr(recvClone.get());
          ps->right = makeLocalExpr(tmpVars[k], fTy, s.span);
          ps->span = s.span;
          HirStmt pst;
          pst.kind = "expr";
          pst.expr = std::move(ps);
          pst.span = s.span;
          out.push_back(std::move(pst));
        }
      } else {
        if (rhsClone->kind != "local") {
          std::string vTmp = "__vf_rhs_" + std::to_string(tmpCounter++);
          HirStmt vvs;
          vvs.kind = "var";
          vvs.name = vTmp;
          vvs.type = ff->valPlan.td->id;
          vvs.mutableVar = false;
          vvs.expr = std::move(rhsClone);
          vvs.span = s.span;
          out.push_back(std::move(vvs));
          rhsClone = makeLocalExpr(vTmp, ff->valPlan.td->id, s.span);
        }
        for (size_t k = 0; k < K; ++k) {
          const HirField *vf = ff->valPlan.orderedFields[k];
          auto pg = std::make_unique<HirExpr>();
          pg->kind = "prop_get";
          pg->type = vf->type;
          pg->name = vf->name;
          pg->fieldIndex = vf->index;
          pg->ownerType = ff->valPlan.td->id;
          pg->receiver = cloneExpr(rhsClone.get());
          pg->span = s.span;

          auto ps = std::make_unique<HirExpr>();
          ps->kind = "prop_set";
          ps->op = "=";
          ps->type = vf->type;
          ps->name = ff->subFieldNames[k];
          ps->fieldIndex = ff->subFieldIndices[k];
          ps->ownerType = hp.ownerId;
          ps->receiver = cloneExpr(recvClone.get());
          ps->right = std::move(pg);
          ps->span = s.span;

          HirStmt pst;
          pst.kind = "expr";
          pst.expr = std::move(ps);
          pst.span = s.span;
          out.push_back(std::move(pst));
        }
      }
      continue;
    }

    if (s.kind == "var" || s.kind == "expr" || s.kind == "return" || s.kind == "if" || s.kind == "switch") {
      std::vector<HirStmt> hoisted;
      if (s.kind == "if") {
        rewriteHostValueFlattenExpr(prog, s.cond, hp, true, hoisted, tmpCounter);
      } else {
        rewriteHostValueFlattenExpr(prog, s.expr, hp, true, hoisted, tmpCounter);
      }
      for (auto &hs : hoisted) out.push_back(std::move(hs));
    } else {
      std::vector<HirStmt> noHoist;
      rewriteHostValueFlattenExpr(prog, s.expr, hp, false, noHoist, tmpCounter);
      rewriteHostValueFlattenExpr(prog, s.cond, hp, false, noHoist, tmpCounter);
      rewriteHostValueFlattenExpr(prog, s.update, hp, false, noHoist, tmpCounter);
    }
    if (s.init) {
      std::vector<HirStmt> iv;
      iv.push_back(std::move(*s.init));
      rewriteHostValueFlattenStmts(prog, iv, hp, tmpCounter);
      if (iv.size() == 1) {
        *s.init = std::move(iv[0]);
      } else if (!iv.empty()) {
        for (size_t k = 0; k + 1 < iv.size(); ++k) out.push_back(std::move(iv[k]));
        *s.init = std::move(iv.back());
      }
    }
    rewriteHostValueFlattenStmts(prog, s.thenStmts, hp, tmpCounter);
    rewriteHostValueFlattenStmts(prog, s.elseStmts, hp, tmpCounter);
    rewriteHostValueFlattenStmts(prog, s.body, hp, tmpCounter);
    rewriteHostValueFlattenStmts(prog, s.catchBody, hp, tmpCounter);
    rewriteHostValueFlattenStmts(prog, s.finallyBody, hp, tmpCounter);
    for (auto &cs : s.cases) {
      std::vector<HirStmt> noHoist;
      rewriteHostValueFlattenExpr(prog, cs.test, hp, false, noHoist, tmpCounter);
      rewriteHostValueFlattenStmts(prog, cs.body, hp, tmpCounter);
    }
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

void runWholeClassImmutableValueFieldFlattening(HirProgram &prog, uint32_t &tmpCounter,
                                                HirSroaOptStats &stats) {
  if (!prog.hasFrozenValueImmutability) return;
  for (const auto &fn : prog.functions) {
    if (fn.isInterpreted()) return;
  }

  std::set<std::string> exportedTargets;
  for (const auto &[_, tid] : prog.exports) exportedTargets.insert(tid);
  for (const auto &mod : prog.modules) {
    for (const auto &[_, tid] : mod.exports) exportedTargets.insert(tid);
  }

  std::vector<HostClassValueFlattenPlan> accepted;
  for (const auto &td : prog.types) {
    if (td.kind != "class" || td.isAbi || !td.baseClass.empty() || !td.implements.empty()) continue;
    if (exportedTargets.count(td.id) || (!td.name.empty() && exportedTargets.count(td.name))) continue;
    bool hasSub = false;
    for (const auto &other : prog.types) {
      if (&other != &td && (other.baseClass == td.id || (!td.name.empty() && other.baseClass == td.name))) {
        hasSub = true;
        break;
      }
    }
    if (hasSub) continue;

    int32_t maxIdx = -1;
    for (const auto &f : td.fields) {
      if (f.index > maxIdx) maxIdx = f.index;
    }

    HostClassValueFlattenPlan hp;
    hp.ownerId = td.id;
    hp.ownerName = td.name;
    hp.ctorFnId = td.constructorId;
    std::set<std::string> watchedNames;

    for (const auto &f : td.fields) {
      if (f.isStatic || f.optional || f.defaultVal != nullptr || f.name.empty()) continue;
      if (f.type.find('|') != std::string::npos) continue;
      const HirTypeDecl *vtd = prog.findType(f.type);
      if (!vtd || vtd->kind != "value" || !prog.immutableValueTypeIds.count(vtd->id)) continue;
      CtorExpansionPlan valPlan;
      if (!analyzeSimpleSroaType(prog, f.type, /*allowClassTypes=*/false, valPlan)) continue;
      if (!valPlan.isDirectIdentityCtor || valPlan.orderedFields.empty()) continue;
      bool allScalar = true;
      for (const auto *vf : valPlan.orderedFields) {
        if (!isPackablePureScalarFieldType(vf->type)) { allScalar = false; break; }
      }
      if (!allScalar) continue;

      FlattenedHostFieldInfo ff;
      ff.fieldName = f.name;
      ff.origFieldIndex = f.index;
      ff.valPlan = std::move(valPlan);
      for (size_t k = 0; k < ff.valPlan.orderedFields.size(); ++k) {
        ff.subFieldNames.push_back(f.name + "__vf_" + std::to_string(k));
        ff.subFieldIndices.push_back(k == 0 ? f.index : (++maxIdx));
      }
      watchedNames.insert(f.name);
      hp.flatFields.push_back(std::move(ff));
    }
    if (hp.flatFields.empty()) continue;

    CtorExpansionPlan hostCtorPlan;
    if (analyzeSimpleSroaType(prog, td.id, /*allowClassTypes=*/true, hostCtorPlan) &&
        hostCtorPlan.isDirectIdentityCtor && hostCtorPlan.ctorFn &&
        !exportedTargets.count(hostCtorPlan.ctorFn->id)) {
      const size_t hOff = (!hostCtorPlan.ctorFn->params.empty() &&
                           hostCtorPlan.ctorFn->params[0].name == "this") ? 1u : 0u;
      hp.expandDirectCtor = true;
      hp.ctorFnId = hostCtorPlan.ctorFn->id;
      hp.paramToFlatIdx.resize(hostCtorPlan.ctorFn->params.size() - hOff, -1);
      for (size_t pi = 0; pi < hostCtorPlan.orderedFields.size() && pi < hp.paramToFlatIdx.size(); ++pi) {
        for (size_t fi = 0; fi < hp.flatFields.size(); ++fi) {
          if (hp.flatFields[fi].fieldName == hostCtorPlan.orderedFields[pi]->name) {
            hp.paramToFlatIdx[pi] = static_cast<int32_t>(fi);
            break;
          }
        }
      }
    }

    for (const auto &g : prog.globals) {
      checkHostValueFlattenSafetyExpr(prog, g.initExpr.get(), hp, watchedNames);
    }
    for (const auto &fn : prog.functions) {
      checkHostValueFlattenSafetyStmts(prog, fn.body, hp, watchedNames);
      if (hp.invalid) break;
    }
    if (!hp.invalid) {
      accepted.push_back(std::move(hp));
    }
  }

  for (const auto &hp : accepted) {
    auto tit = prog.typeIndexById.find(hp.ownerId);
    if (tit == prog.typeIndexById.end()) continue;
    HirTypeDecl &ownerTd = prog.types[tit->second];
    std::vector<HirField> newFields;
    for (auto &f : ownerTd.fields) {
      const auto *ff = findFlattenedHostField(hp, f.name);
      if (ff) {
        HirField f0;
        f0.name = ff->subFieldNames[0];
        f0.type = ff->valPlan.orderedFields[0]->type;
        f0.index = ff->subFieldIndices[0];
        f0.span = f.span;
        newFields.push_back(std::move(f0));
      } else {
        newFields.push_back(std::move(f));
      }
    }
    for (const auto &ff : hp.flatFields) {
      for (size_t k = 1; k < ff.subFieldNames.size(); ++k) {
        HirField fk;
        fk.name = ff.subFieldNames[k];
        fk.type = ff.valPlan.orderedFields[k]->type;
        fk.index = ff.subFieldIndices[k];
        fk.span = ownerTd.span;
        newFields.push_back(std::move(fk));
      }
    }
    ownerTd.fields = std::move(newFields);

    // If `expandDirectCtor` holds, rewrite `ownerTd`'s constructor signature & body directly!
    if (hp.expandDirectCtor && !hp.ctorFnId.empty()) {
      auto cfit = prog.fnIndexById.find(hp.ctorFnId);
      if (cfit != prog.fnIndexById.end()) {
        HirFunction &ctorFn = prog.functions[cfit->second];
        const size_t hOff = (!ctorFn.params.empty() && ctorFn.params[0].name == "this") ? 1u : 0u;
        std::vector<HirParam> newParams;
        std::vector<HirStmt> newBody;
        if (hOff == 1u) {
          newParams.push_back(cloneParam(ctorFn.params[0]));
        }
        std::vector<const HirStmt *> assignStmts;
        const HirStmt *trailingRet = nullptr;
        for (const auto &bs : ctorFn.body) {
          if (bs.kind == "empty") continue;
          if (bs.kind == "return") { trailingRet = &bs; break; }
          assignStmts.push_back(&bs);
        }
        for (size_t pi = 0; pi < hp.paramToFlatIdx.size() && (hOff + pi) < ctorFn.params.size(); ++pi) {
          const auto &origPrm = ctorFn.params[hOff + pi];
          int32_t fi = hp.paramToFlatIdx[pi];
          if (fi < 0) {
            newParams.push_back(cloneParam(origPrm));
            if (pi < assignStmts.size()) newBody.push_back(cloneStmt(*assignStmts[pi]));
            continue;
          }
          const auto &ff = hp.flatFields[static_cast<size_t>(fi)];
          for (size_t k = 0; k < ff.subFieldNames.size(); ++k) {
            HirParam np;
            np.name = origPrm.name + "__vf_p_" + std::to_string(k);
            np.type = ff.valPlan.orderedFields[k]->type;
            np.span = origPrm.span;
            auto thisExpr = std::make_unique<HirExpr>();
            thisExpr->kind = "this";
            thisExpr->type = hp.ownerId;
            thisExpr->span = ctorFn.span;
            auto ps = std::make_unique<HirExpr>();
            ps->kind = "prop_set";
            ps->op = "=";
            ps->type = np.type;
            ps->name = ff.subFieldNames[k];
            ps->fieldIndex = ff.subFieldIndices[k];
            ps->ownerType = hp.ownerId;
            ps->receiver = std::move(thisExpr);
            ps->right = makeLocalExpr(np.name, np.type, ctorFn.span);
            ps->span = ctorFn.span;
            HirStmt pst;
            pst.kind = "expr";
            pst.expr = std::move(ps);
            pst.span = ctorFn.span;
            newParams.push_back(std::move(np));
            newBody.push_back(std::move(pst));
          }
        }
        if (trailingRet) {
          newBody.push_back(cloneStmt(*trailingRet));
        }
        ctorFn.params = std::move(newParams);
        ctorFn.body = std::move(newBody);
      }
    }

    for (auto &g : prog.globals) {
      std::vector<HirStmt> noHoist;
      rewriteHostValueFlattenExpr(prog, g.initExpr, hp, false, noHoist, tmpCounter);
    }
    for (auto &fn : prog.functions) {
      if (hp.expandDirectCtor && fn.id == hp.ctorFnId) continue;
      rewriteHostValueFlattenStmts(prog, fn.body, hp, tmpCounter);
    }
    stats.flattenedValueFields += static_cast<uint32_t>(hp.flatFields.size());
  }
  if (!accepted.empty()) {
    prog.buildIndexes();
  }
}

// ============================================================================
// ============================================================================
// Phase 6a2: Internal Free-Function Immutable Pure-Scalar `@value` Parameter Scalarization
// (`recurseVoxel(map, seen, nextVoxel: Vector2D, motion)` -> `(map, seen, vx: f64, vy: f64, motion)`)
// ============================================================================

struct ExpandedValueParamSlot {
  size_t paramIdx = 0;
  std::string origName;
  std::string valTypeId;
  std::string valTypeName;
  CtorExpansionPlan valPlan;
  std::vector<std::string> subParamNames;
};

struct InternalFnValueParamPlan {
  std::string fnId;
  size_t origParamCount = 0;
  std::vector<int32_t> paramToExpIdx; // -1 if unchanged, >=0 index into expParams
  std::vector<std::string> origParamTypes;
  std::vector<ExpandedValueParamSlot> expParams;
  bool invalid = false;
};

bool paramNameMutatedOrShadowedExpr(const HirExpr *e, llvm::StringRef pname, bool isLVal = false) {
  if (!e) return false;
  if (isLVal && e->kind == "local" && e->name == pname) return true;
  if (e->kind == "assign") {
    if (paramNameMutatedOrShadowedExpr(e->left.get(), pname, true)) return true;
    return paramNameMutatedOrShadowedExpr(e->right.get(), pname, false);
  }
  if ((e->kind == "unary" || e->kind == "update") && (e->op == "++" || e->op == "--")) {
    return paramNameMutatedOrShadowedExpr(e->left.get(), pname, true);
  }
  if (paramNameMutatedOrShadowedExpr(e->left.get(), pname, false)) return true;
  if (paramNameMutatedOrShadowedExpr(e->right.get(), pname, false)) return true;
  if (paramNameMutatedOrShadowedExpr(e->cond.get(), pname, false)) return true;
  if (paramNameMutatedOrShadowedExpr(e->thenExpr.get(), pname, false)) return true;
  if (paramNameMutatedOrShadowedExpr(e->elseExpr.get(), pname, false)) return true;
  if (paramNameMutatedOrShadowedExpr(e->receiver.get(), pname, false)) return true;
  for (const auto &a : e->args) if (paramNameMutatedOrShadowedExpr(a.get(), pname, false)) return true;
  for (const auto &pr : e->props) if (paramNameMutatedOrShadowedExpr(pr.value.get(), pname, false)) return true;
  return false;
}

bool paramNameMutatedOrShadowedStmts(const std::vector<HirStmt> &stmts, llvm::StringRef pname) {
  for (const auto &s : stmts) {
    if (s.kind == "var" && s.name == pname) return true;
    if (!s.catchVar.empty() && s.catchVar == pname) return true;
    for (const auto &iv : s.iterVars) if (iv == pname) return true;
    if (paramNameMutatedOrShadowedExpr(s.expr.get(), pname)) return true;
    if (paramNameMutatedOrShadowedExpr(s.cond.get(), pname)) return true;
    if (paramNameMutatedOrShadowedExpr(s.update.get(), pname)) return true;
    if (s.init) { std::vector<HirStmt> iv; iv.push_back(cloneStmt(*s.init)); if (paramNameMutatedOrShadowedStmts(iv, pname)) return true; }
    if (paramNameMutatedOrShadowedStmts(s.thenStmts, pname)) return true;
    if (paramNameMutatedOrShadowedStmts(s.elseStmts, pname)) return true;
    if (paramNameMutatedOrShadowedStmts(s.body, pname)) return true;
    if (paramNameMutatedOrShadowedStmts(s.catchBody, pname)) return true;
    if (paramNameMutatedOrShadowedStmts(s.finallyBody, pname)) return true;
    for (const auto &cs : s.cases) {
      if (paramNameMutatedOrShadowedExpr(cs.test.get(), pname)) return true;
      if (paramNameMutatedOrShadowedStmts(cs.body, pname)) return true;
    }
  }
  return false;
}

bool isDirectIdentityValueNewForSlot(const HirExpr *argE, const ExpandedValueParamSlot &ep) {
  if (!argE || argE->kind != "new" || !ep.valPlan.isDirectIdentityCtor) return false;
  if (argE->args.size() != ep.subParamNames.size()) return false;
  for (const auto &sub : argE->args) {
    if (!sub || sub->kind == "spread") return false;
  }
  return argE->type == ep.valTypeId || argE->ownerType == ep.valTypeId ||
         (!ep.valTypeName.empty() && (argE->type == ep.valTypeName || argE->ownerType == ep.valTypeName));
}

void validateInternalFnValueParamExpr(const HirExpr *e,
                                      std::map<std::string, InternalFnValueParamPlan> &plans,
                                      bool canHoistStmts) {
  if (!e) return;
  if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
    validateInternalFnValueParamExpr(e->left.get(), plans, canHoistStmts);
    validateInternalFnValueParamExpr(e->right.get(), plans, false);
    return;
  }
  if (e->kind == "nullish") {
    validateInternalFnValueParamExpr(e->left.get(), plans, canHoistStmts);
    validateInternalFnValueParamExpr(e->right.get(), plans, false);
    return;
  }
  if (e->kind == "ternary") {
    validateInternalFnValueParamExpr(e->cond.get(), plans, canHoistStmts);
    validateInternalFnValueParamExpr(e->thenExpr.get(), plans, false);
    validateInternalFnValueParamExpr(e->elseExpr.get(), plans, false);
    return;
  }
  if (e->kind == "assign" && (e->op == "||=" || e->op == "&&=" || e->op == ("??" "="))) {
    validateInternalFnValueParamExpr(e->left.get(), plans, canHoistStmts);
    validateInternalFnValueParamExpr(e->right.get(), plans, false);
    return;
  }

  if (!(e->kind == "call" && !e->target.empty())) {
    validateInternalFnValueParamExpr(e->receiver.get(), plans, canHoistStmts);
  }
  validateInternalFnValueParamExpr(e->left.get(), plans, canHoistStmts);
  validateInternalFnValueParamExpr(e->right.get(), plans, canHoistStmts);
  for (const auto &a : e->args) validateInternalFnValueParamExpr(a.get(), plans, canHoistStmts);
  for (const auto &pr : e->props) validateInternalFnValueParamExpr(pr.value.get(), plans, canHoistStmts);

  if (!e->target.empty()) {
    auto it = plans.find(e->target);
    if (it != plans.end()) {
      auto &pl = it->second;
      if (e->kind != "call" || e->optional ||
          e->args.size() != pl.origParamCount) {
        pl.invalid = true;
        return;
      }
      for (size_t ai = 0; ai < e->args.size(); ++ai) {
        if (!e->args[ai] || e->args[ai]->kind == "spread") {
          pl.invalid = true;
          return;
        }
        int32_t ei = pl.paramToExpIdx[ai];
        if (ei >= 0 && !canHoistStmts) {
          const auto &ep = pl.expParams[static_cast<size_t>(ei)];
          if (e->args[ai]->kind != "local" && !isDirectIdentityValueNewForSlot(e->args[ai].get(), ep)) {
            pl.invalid = true;
            return;
          }
        }
      }
    }
  }
}

void validateInternalFnValueParamStmts(const std::vector<HirStmt> &stmts,
                                       std::map<std::string, InternalFnValueParamPlan> &plans) {
  for (const auto &s : stmts) {
    if (s.kind == "var" || s.kind == "expr" || s.kind == "return" || s.kind == "switch") {
      validateInternalFnValueParamExpr(s.expr.get(), plans, true);
    } else if (s.kind == "if") {
      validateInternalFnValueParamExpr(s.cond.get(), plans, true);
    } else {
      validateInternalFnValueParamExpr(s.expr.get(), plans, false);
      validateInternalFnValueParamExpr(s.cond.get(), plans, false);
      validateInternalFnValueParamExpr(s.update.get(), plans, false);
    }
    if (s.init) {
      std::vector<HirStmt> one;
      one.push_back(cloneStmt(*s.init));
      validateInternalFnValueParamStmts(one, plans);
    }
    validateInternalFnValueParamStmts(s.thenStmts, plans);
    validateInternalFnValueParamStmts(s.elseStmts, plans);
    validateInternalFnValueParamStmts(s.body, plans);
    validateInternalFnValueParamStmts(s.catchBody, plans);
    validateInternalFnValueParamStmts(s.finallyBody, plans);
    for (const auto &cs : s.cases) {
      validateInternalFnValueParamExpr(cs.test.get(), plans, false);
      validateInternalFnValueParamStmts(cs.body, plans);
    }
  }
}

void rewriteInternalFnValueParamExpr(std::unique_ptr<HirExpr> &e,
                                     const std::map<std::string, InternalFnValueParamPlan> &plans,
                                     bool canHoistStmts,
                                     std::vector<HirStmt> &hoistedOut,
                                     uint32_t &tmpCounter) {
  if (!e) return;
  if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
    rewriteInternalFnValueParamExpr(e->left, plans, canHoistStmts, hoistedOut, tmpCounter);
    rewriteInternalFnValueParamExpr(e->right, plans, false, hoistedOut, tmpCounter);
    return;
  }
  if (e->kind == "nullish") {
    rewriteInternalFnValueParamExpr(e->left, plans, canHoistStmts, hoistedOut, tmpCounter);
    rewriteInternalFnValueParamExpr(e->right, plans, false, hoistedOut, tmpCounter);
    return;
  }
  if (e->kind == "ternary") {
    rewriteInternalFnValueParamExpr(e->cond, plans, canHoistStmts, hoistedOut, tmpCounter);
    rewriteInternalFnValueParamExpr(e->thenExpr, plans, false, hoistedOut, tmpCounter);
    rewriteInternalFnValueParamExpr(e->elseExpr, plans, false, hoistedOut, tmpCounter);
    return;
  }
  if (e->kind == "assign" && (e->op == "||=" || e->op == "&&=" || e->op == ("??" "="))) {
    rewriteInternalFnValueParamExpr(e->left, plans, canHoistStmts, hoistedOut, tmpCounter);
    rewriteInternalFnValueParamExpr(e->right, plans, false, hoistedOut, tmpCounter);
    return;
  }

  if (!(e->kind == "call" && !e->target.empty())) {
    rewriteInternalFnValueParamExpr(e->receiver, plans, canHoistStmts, hoistedOut, tmpCounter);
  }
  rewriteInternalFnValueParamExpr(e->left, plans, canHoistStmts, hoistedOut, tmpCounter);
  rewriteInternalFnValueParamExpr(e->right, plans, canHoistStmts, hoistedOut, tmpCounter);
  for (auto &a : e->args) rewriteInternalFnValueParamExpr(a, plans, canHoistStmts, hoistedOut, tmpCounter);
  for (auto &pr : e->props) rewriteInternalFnValueParamExpr(pr.value, plans, canHoistStmts, hoistedOut, tmpCounter);

  if (e->kind != "call" || e->optional || e->target.empty()) return;
  auto it = plans.find(e->target);
  if (it == plans.end() || it->second.invalid || e->args.size() != it->second.origParamCount) return;
  const auto &pl = it->second;

  int lastNeedHoist = -1;
  for (size_t ai = 0; ai < e->args.size(); ++ai) {
    int32_t ei = pl.paramToExpIdx[ai];
    if (ei < 0) continue;
    const auto &ep = pl.expParams[static_cast<size_t>(ei)];
    if (e->args[ai]->kind != "local" && !isDirectIdentityValueNewForSlot(e->args[ai].get(), ep)) {
      lastNeedHoist = static_cast<int>(ai);
    }
  }

  if (lastNeedHoist >= 0 && canHoistStmts) {
    for (int j = 0; j <= lastNeedHoist; ++j) {
      auto &aj = e->args[static_cast<size_t>(j)];
      int32_t ej = pl.paramToExpIdx[static_cast<size_t>(j)];
      if (ej >= 0) {
        const auto &ep = pl.expParams[static_cast<size_t>(ej)];
        if (aj->kind == "local" || isDirectIdentityValueNewForSlot(aj.get(), ep)) continue;
        std::string tn = "__vp_arg_" + std::to_string(tmpCounter++);
        HirStmt vs;
        vs.kind = "var";
        vs.name = tn;
        vs.type = ep.valTypeId;
        vs.mutableVar = false;
        vs.expr = std::move(aj);
        vs.span = e->span;
        hoistedOut.push_back(std::move(vs));
        aj = makeLocalExpr(tn, ep.valTypeId, e->span);
      } else if (aj->kind != "local" && !isPureScalarLiteral(aj.get())) {
        std::string pTy = pl.origParamTypes[static_cast<size_t>(j)];
        std::string tn = "__vp_ord_" + std::to_string(tmpCounter++);
        HirStmt vs;
        vs.kind = "var";
        vs.name = tn;
        vs.type = pTy;
        vs.mutableVar = false;
        vs.expr = std::move(aj);
        vs.span = e->span;
        hoistedOut.push_back(std::move(vs));
        aj = makeLocalExpr(tn, pTy, e->span);
      }
    }
  }

  std::vector<std::unique_ptr<HirExpr>> newArgs;
  for (size_t ai = 0; ai < e->args.size(); ++ai) {
    int32_t ei = pl.paramToExpIdx[ai];
    if (ei < 0) {
      newArgs.push_back(std::move(e->args[ai]));
      continue;
    }
    const auto &ep = pl.expParams[static_cast<size_t>(ei)];
    std::unique_ptr<HirExpr> argE = std::move(e->args[ai]);
    if (isDirectIdentityValueNewForSlot(argE.get(), ep)) {
      for (size_t k = 0; k < ep.subParamNames.size(); ++k) {
        newArgs.push_back(std::move(argE->args[k]));
      }
      continue;
    }
    for (size_t k = 0; k < ep.subParamNames.size(); ++k) {
      const HirField *vf = ep.valPlan.orderedFields[k];
      auto pg = std::make_unique<HirExpr>();
      pg->kind = "prop_get";
      pg->type = vf->type;
      pg->name = vf->name;
      pg->fieldIndex = vf->index;
      pg->ownerType = ep.valTypeId;
      pg->receiver = cloneExpr(argE.get());
      pg->span = e->span;
      newArgs.push_back(std::move(pg));
    }
  }
  e->args = std::move(newArgs);
}

void rewriteInternalFnValueParamStmts(std::vector<HirStmt> &stmts,
                                      const std::map<std::string, InternalFnValueParamPlan> &plans,
                                      uint32_t &tmpCounter) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size() + 4);
  for (auto &s : stmts) {
    if (s.kind == "var" || s.kind == "expr" || s.kind == "return" || s.kind == "switch") {
      std::vector<HirStmt> hoisted;
      rewriteInternalFnValueParamExpr(s.expr, plans, true, hoisted, tmpCounter);
      for (auto &hs : hoisted) out.push_back(std::move(hs));
    } else if (s.kind == "if") {
      std::vector<HirStmt> hoisted;
      rewriteInternalFnValueParamExpr(s.cond, plans, true, hoisted, tmpCounter);
      for (auto &hs : hoisted) out.push_back(std::move(hs));
    } else {
      std::vector<HirStmt> noHoist;
      rewriteInternalFnValueParamExpr(s.expr, plans, false, noHoist, tmpCounter);
      rewriteInternalFnValueParamExpr(s.cond, plans, false, noHoist, tmpCounter);
      rewriteInternalFnValueParamExpr(s.update, plans, false, noHoist, tmpCounter);
    }
    if (s.init) {
      std::vector<HirStmt> iv;
      iv.push_back(std::move(*s.init));
      rewriteInternalFnValueParamStmts(iv, plans, tmpCounter);
      if (iv.size() == 1) {
        *s.init = std::move(iv[0]);
      } else if (!iv.empty()) {
        for (size_t k = 0; k + 1 < iv.size(); ++k) out.push_back(std::move(iv[k]));
        *s.init = std::move(iv.back());
      }
    }
    rewriteInternalFnValueParamStmts(s.thenStmts, plans, tmpCounter);
    rewriteInternalFnValueParamStmts(s.elseStmts, plans, tmpCounter);
    rewriteInternalFnValueParamStmts(s.body, plans, tmpCounter);
    rewriteInternalFnValueParamStmts(s.catchBody, plans, tmpCounter);
    rewriteInternalFnValueParamStmts(s.finallyBody, plans, tmpCounter);
    for (auto &cs : s.cases) {
      std::vector<HirStmt> noHoist;
      rewriteInternalFnValueParamExpr(cs.test, plans, false, noHoist, tmpCounter);
      rewriteInternalFnValueParamStmts(cs.body, plans, tmpCounter);
    }
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

void runInternalFnImmutableValueParamScalarization(HirProgram &prog, uint32_t &tmpCounter) {
  if (!prog.hasFrozenValueImmutability) return;
  for (const auto &fn : prog.functions) {
    if (fn.isInterpreted()) return;
  }

  std::set<std::string> exportedOrInitTargets(prog.initOrder.begin(), prog.initOrder.end());
  for (const auto &[_, tid] : prog.exports) exportedOrInitTargets.insert(tid);
  for (const auto &mod : prog.modules) {
    for (const auto &[_, tid] : mod.exports) exportedOrInitTargets.insert(tid);
  }

  std::map<std::string, InternalFnValueParamPlan> plans;
  for (const auto &fn : prog.functions) {
    if (fn.kind != "function" || fn.exported || fn.isAbi || fn.ecsSystem.has_value() || fn.gpuKernel.has_value()) continue;
    if (fn.needsEnv || !fn.ownEnvSlots.empty() || fn.body.empty() || fn.params.empty()) continue;
    if (exportedOrInitTargets.count(fn.id) || (!fn.name.empty() && exportedOrInitTargets.count(fn.name))) continue;

    InternalFnValueParamPlan pl;
    pl.fnId = fn.id;
    pl.origParamCount = fn.params.size();
    pl.paramToExpIdx.assign(fn.params.size(), -1);
    size_t expandedTotalParams = 0;
    bool okParams = true;

    for (size_t pi = 0; pi < fn.params.size(); ++pi) {
      const auto &prm = fn.params[pi];
      pl.origParamTypes.push_back(prm.type);
      if (prm.optional || prm.defaultVal != nullptr || prm.captured || prm.envSlot >= 0 || prm.type.empty()) {
        okParams = false;
        break;
      }
      if (prm.type.find('|') == std::string::npos) {
        const HirTypeDecl *vtd = prog.findType(prm.type);
        CtorExpansionPlan vp;
        if (vtd && vtd->kind == "value" && prog.immutableValueTypeIds.count(vtd->id) &&
            analyzeSimpleSroaType(prog, prm.type, /*allowClassTypes=*/false, vp) &&
            vp.isDirectIdentityCtor && !vp.orderedFields.empty() && vp.orderedFields.size() <= 4 &&
            !paramNameMutatedOrShadowedStmts(fn.body, prm.name)) {
          bool allScalar = true;
          for (const auto *vf : vp.orderedFields) {
            if (!isPackablePureScalarFieldType(vf->type)) { allScalar = false; break; }
          }
          if (allScalar) {
            ExpandedValueParamSlot slot;
            slot.paramIdx = pi;
            slot.origName = prm.name;
            slot.valTypeId = vtd->id;
            slot.valTypeName = vtd->name;
            for (size_t k = 0; k < vp.orderedFields.size(); ++k) {
              slot.subParamNames.push_back(prm.name + "__vp_" + std::to_string(k));
            }
            expandedTotalParams += vp.orderedFields.size();
            slot.valPlan = std::move(vp);
            pl.paramToExpIdx[pi] = static_cast<int32_t>(pl.expParams.size());
            pl.expParams.push_back(std::move(slot));
            continue;
          }
        }
      }
      expandedTotalParams += 1;
    }

    if (!okParams || pl.expParams.empty() || expandedTotalParams > 12) continue;
    plans[fn.id] = std::move(pl);
  }
  if (plans.empty()) return;

  for (const auto &g : prog.globals) {
    validateInternalFnValueParamExpr(g.initExpr.get(), plans, false);
  }
  for (const auto &fn : prog.functions) {
    validateInternalFnValueParamStmts(fn.body, plans);
  }

  std::map<std::string, InternalFnValueParamPlan> active;
  for (auto &[fid, pl] : plans) {
    if (!pl.invalid) active[fid] = std::move(pl);
  }
  if (active.empty()) return;

  for (auto &g : prog.globals) {
    std::vector<HirStmt> noHoist;
    rewriteInternalFnValueParamExpr(g.initExpr, active, false, noHoist, tmpCounter);
  }
  for (auto &fn : prog.functions) {
    rewriteInternalFnValueParamStmts(fn.body, active, tmpCounter);
  }

  for (auto &[fid, pl] : active) {
    auto fit = prog.fnIndexById.find(fid);
    if (fit == prog.fnIndexById.end()) continue;
    HirFunction &fn = prog.functions[fit->second];

    std::vector<HirParam> newParams;
    std::vector<HirStmt> preamble;
    for (size_t pi = 0; pi < fn.params.size(); ++pi) {
      int32_t ei = pl.paramToExpIdx[pi];
      if (ei < 0) {
        newParams.push_back(cloneParam(fn.params[pi]));
        continue;
      }
      const auto &ep = pl.expParams[static_cast<size_t>(ei)];
      auto ne = std::make_unique<HirExpr>();
      ne->kind = "new";
      ne->type = ep.valTypeId;
      ne->ownerType = ep.valTypeId;
      ne->target = ep.valPlan.ctorFn ? ep.valPlan.ctorFn->id : ep.valPlan.td->constructorId;
      ne->span = fn.params[pi].span;
      for (size_t k = 0; k < ep.subParamNames.size(); ++k) {
        HirParam np;
        np.name = ep.subParamNames[k];
        np.type = ep.valPlan.orderedFields[k]->type;
        np.span = fn.params[pi].span;
        ne->args.push_back(makeLocalExpr(np.name, np.type, fn.params[pi].span));
        newParams.push_back(std::move(np));
      }
      HirStmt vs;
      vs.kind = "var";
      vs.name = ep.origName;
      vs.type = ep.valTypeId;
      vs.mutableVar = false;
      vs.expr = std::move(ne);
      vs.span = fn.params[pi].span;
      preamble.push_back(std::move(vs));
    }
    fn.params = std::move(newParams);
    preamble.insert(preamble.end(),
                    std::make_move_iterator(fn.body.begin()),
                    std::make_move_iterator(fn.body.end()));
    fn.body = std::move(preamble);
  }
}

// Phase 6b: Whole-Class Sealed Fixed-Length Non-Escaping Small Array Flattening
// (`Towers.piles: (TowersDisk | null)[] = [null, null, null]` -> direct slots)
// ============================================================================

std::string unwrapFixedArrayElemType(llvm::StringRef rawTy) {
  llvm::StringRef ty = rawTy.trim();
  while (ty.size() >= 2 && ty.front() == '(' && ty.back() == ')') {
    int depth = 0;
    bool wrapsAll = true;
    for (size_t i = 0; i < ty.size(); ++i) {
      if (ty[i] == '(') depth++;
      else if (ty[i] == ')') {
        depth--;
        if (depth == 0 && i + 1 < ty.size()) { wrapsAll = false; break; }
      }
    }
    if (!wrapsAll || depth != 0) break;
    ty = ty.drop_front(1).drop_back(1).trim();
  }
  llvm::StringRef elem;
  if (ty.ends_with("[]")) {
    // Reject top-level union with array arm like `Foo[] | null` (must have outer array `(...)[]`).
    int pDepth = 0, aDepth = 0;
    for (size_t i = 0; i + 2 < ty.size(); ++i) {
      char c = ty[i];
      if (c == '(') pDepth++;
      else if (c == ')') pDepth--;
      else if (c == '<') aDepth++;
      else if (c == '>') aDepth--;
      else if (c == '|' && pDepth == 0 && aDepth == 0) return "";
    }
    elem = ty.drop_back(2).trim();
  } else if (ty.starts_with("Array<") && ty.ends_with(">")) {
    int aDepth = 0;
    for (size_t i = 5; i < ty.size(); ++i) {
      if (ty[i] == '<') aDepth++;
      else if (ty[i] == '>') {
        aDepth--;
        if (aDepth == 0 && i + 1 < ty.size()) return "";
      }
    }
    if (aDepth != 0) return "";
    elem = ty.drop_front(6).drop_back(1).trim();
  } else {
    return "";
  }
  while (elem.size() >= 2 && elem.front() == '(' && elem.back() == ')') {
    int depth = 0;
    bool wrapsAll = true;
    for (size_t i = 0; i < elem.size(); ++i) {
      if (elem[i] == '(') depth++;
      else if (elem[i] == ')') {
        depth--;
        if (depth == 0 && i + 1 < elem.size()) { wrapsAll = false; break; }
      }
    }
    if (!wrapsAll || depth != 0) break;
    elem = elem.drop_front(1).drop_back(1).trim();
  }
  if (elem.empty() || elem == "any" || elem == "unknown") return "";
  return elem.str();
}

bool isFixedArrayIntIndexExpr(const HirExpr *idx) {
  if (!idx) return false;
  if (idx->kind == "int_lit") return true;
  llvm::StringRef t = llvm::StringRef(idx->type).trim();
  return t == "i32" || t == "u32" || t == "i16" || t == "u16" ||
         t == "i8" || t == "u8" || t == "isize" || t == "usize";
}

bool isPureNoThisFixedArrInitExpr(const HirExpr *e) {
  if (!e) return false;
  llvm::StringRef k = e->kind;
  if (k == "int_lit" || k == "float_lit" || k == "bool_lit" || k == "str_lit" ||
      k == "null" || k == "null_lit" || k == "undef" || k == "undef_lit" || k == "local") {
    return true;
  }
  if ((k == "unary" && e->op != "++" && e->op != "--" && e->op != "typeof") ||
      k == "cast" || k == "convert") {
    return isPureNoThisFixedArrInitExpr(e->left.get());
  }
  if (k == "binary" && e->op != "/" && e->op != "%") {
    return isPureNoThisFixedArrInitExpr(e->left.get()) &&
           isPureNoThisFixedArrInitExpr(e->right.get());
  }
  return false;
}

struct FlattenedFixedArrayFieldInfo {
  std::string fieldName;
  int32_t origFieldIndex = 0;
  std::string elemType;
  size_t fixedLen = 0;
  std::vector<std::string> subFieldNames;
  std::vector<int32_t> subFieldIndices;
  bool escaped = false;
  uint32_t accessCount = 0;
};

struct HostFixedArrayFlattenPlan {
  std::string ownerId;
  std::string ownerName;
  std::vector<FlattenedFixedArrayFieldInfo> fields;
};

FlattenedFixedArrayFieldInfo *findFixedArrFieldMut(HostFixedArrayFlattenPlan &hp, llvm::StringRef name) {
  for (auto &ff : hp.fields) {
    if (ff.fieldName == name) return &ff;
  }
  return nullptr;
}

const FlattenedFixedArrayFieldInfo *findFixedArrField(const HostFixedArrayFlattenPlan &hp, llvm::StringRef name) {
  for (const auto &ff : hp.fields) {
    if (!ff.escaped && ff.accessCount > 0 && ff.fieldName == name) return &ff;
  }
  return nullptr;
}

bool isMatchingFixedArrOwnerExpr(const HirExpr *recv, const HostFixedArrayFlattenPlan &hp) {
  if (!recv) return false;
  llvm::StringRef t = llvm::StringRef(recv->type).trim();
  return (!hp.ownerId.empty() && t == hp.ownerId) ||
         (!hp.ownerName.empty() && t == hp.ownerName);
}

bool isFixedArrOwnerFieldGet(const HirExpr *e, const HostFixedArrayFlattenPlan &hp,
                             llvm::StringRef &fieldNameOut) {
  if (!e || e->kind != "prop_get" || e->optional || !e->target.empty()) return false;
  if (!isMatchingFixedArrOwnerExpr(e->receiver.get(), hp)) return false;
  fieldNameOut = e->name;
  return true;
}

bool matchTopLevelFixedArrLitAssign(const HirStmt &s, const HostFixedArrayFlattenPlan &hp,
                                    llvm::StringRef &fieldNameOut,
                                    const HirExpr *&ownerRecvOut,
                                    const HirExpr *&arrLitOut) {
  ownerRecvOut = nullptr;
  arrLitOut = nullptr;
  if (s.kind != "expr" || !s.expr) return false;
  const HirExpr *ex = s.expr.get();
  const HirExpr *recv = nullptr;
  const HirExpr *rhs = nullptr;
  if (ex->kind == "prop_set" && (ex->op.empty() || ex->op == "=") && ex->target.empty() &&
      isMatchingFixedArrOwnerExpr(ex->receiver.get(), hp)) {
    fieldNameOut = ex->name;
    recv = ex->receiver.get();
    rhs = ex->right.get();
  } else if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") &&
             isFixedArrOwnerFieldGet(ex->left.get(), hp, fieldNameOut)) {
    recv = ex->left->receiver.get();
    rhs = ex->right.get();
  } else {
    return false;
  }
  if (!recv || !rhs || rhs->kind != "array_lit") return false;
  for (const auto &el : rhs->args) {
    if (!el || el->kind == "spread") return false;
  }
  ownerRecvOut = recv;
  arrLitOut = rhs;
  return true;
}

bool matchTopLevelFixedArrElemSet(const HirStmt &s, const HostFixedArrayFlattenPlan &hp,
                                  llvm::StringRef &fieldNameOut,
                                  const HirExpr *&ownerRecvOut,
                                  const HirExpr *&idxOut,
                                  const HirExpr *&rhsOut) {
  ownerRecvOut = nullptr;
  idxOut = nullptr;
  rhsOut = nullptr;
  if (s.kind != "expr" || !s.expr) return false;
  const HirExpr *ex = s.expr.get();
  if (ex->kind == "elem_set" && (ex->op.empty() || ex->op == "=") && !ex->optional &&
      ex->args.size() == 2 && isFixedArrOwnerFieldGet(ex->receiver.get(), hp, fieldNameOut)) {
    ownerRecvOut = ex->receiver->receiver.get();
    idxOut = ex->args[0].get();
    rhsOut = ex->args[1].get();
    return ownerRecvOut && idxOut && rhsOut;
  }
  if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") && ex->left &&
      ex->left->kind == "elem_get" && !ex->left->optional &&
      isFixedArrOwnerFieldGet(ex->left->receiver.get(), hp, fieldNameOut)) {
    ownerRecvOut = ex->left->receiver->receiver.get();
    idxOut = !ex->left->args.empty() ? ex->left->args[0].get() : ex->left->right.get();
    rhsOut = ex->right.get();
    return ownerRecvOut && idxOut && rhsOut;
  }
  return false;
}

void checkFixedArrFlattenSafetyExpr(const HirExpr *e, HostFixedArrayFlattenPlan &hp, bool canHoistHere) {
  if (!e) return;
  if (e->kind == "object_lit" && (e->type == hp.ownerId || (!hp.ownerName.empty() && e->type == hp.ownerName))) {
    for (auto &ff : hp.fields) ff.escaped = true;
    return;
  }

  // Short-circuit / conditional subexpressions cannot hoist statements past the condition.
  if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
    checkFixedArrFlattenSafetyExpr(e->left.get(), hp, canHoistHere);
    checkFixedArrFlattenSafetyExpr(e->right.get(), hp, false);
    return;
  }
  if (e->kind == "nullish") {
    checkFixedArrFlattenSafetyExpr(e->left.get(), hp, canHoistHere);
    checkFixedArrFlattenSafetyExpr(e->right.get(), hp, false);
    return;
  }
  if (e->kind == "ternary") {
    checkFixedArrFlattenSafetyExpr(e->cond.get(), hp, canHoistHere);
    checkFixedArrFlattenSafetyExpr(e->thenExpr.get(), hp, false);
    checkFixedArrFlattenSafetyExpr(e->elseExpr.get(), hp, false);
    return;
  }
  if (e->kind == "assign" && (e->op == "||=" || e->op == "&&=" || e->op == ("??" "="))) {
    checkFixedArrFlattenSafetyExpr(e->left.get(), hp, canHoistHere);
    checkFixedArrFlattenSafetyExpr(e->right.get(), hp, false);
    return;
  }

  // `(owner.F).length`
  llvm::StringRef fname;
  if (((e->kind == "arr_op" && e->op == "length" && !e->optional) ||
       (e->kind == "prop_get" && e->name == "length" && !e->optional && e->target.empty())) &&
      isFixedArrOwnerFieldGet(e->receiver.get(), hp, fname)) {
    if (auto *ff = findFixedArrFieldMut(hp, fname)) {
      const HirExpr *ownerRecv = e->receiver->receiver.get();
      if (!canHoistHere && !isTrivialPureDupSafe(ownerRecv)) {
        ff->escaped = true;
      } else {
        ff->accessCount++;
      }
      checkFixedArrFlattenSafetyExpr(ownerRecv, hp, canHoistHere);
      return;
    }
  }

  // `owner.F[idx]` read
  if (e->kind == "elem_get" && !e->optional && isFixedArrOwnerFieldGet(e->receiver.get(), hp, fname)) {
    if (auto *ff = findFixedArrFieldMut(hp, fname)) {
      const HirExpr *ownerRecv = e->receiver->receiver.get();
      const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->right.get();
      if (!isFixedArrayIntIndexExpr(idxE) ||
          (!canHoistHere && (!isTrivialPureDupSafe(ownerRecv) || !isTrivialPureDupSafe(idxE)))) {
        ff->escaped = true;
      } else {
        ff->accessCount++;
      }
      checkFixedArrFlattenSafetyExpr(ownerRecv, hp, canHoistHere);
      checkFixedArrFlattenSafetyExpr(idxE, hp, canHoistHere);
      return;
    }
  }

  // Any other `.fieldName` mention anywhere in the program marks that field escaped!
  if (e->kind == "prop_get" || e->kind == "prop_set" || e->kind == "opt_prop") {
    if (auto *ff = findFixedArrFieldMut(hp, e->name)) {
      ff->escaped = true;
    }
  }

  checkFixedArrFlattenSafetyExpr(e->left.get(), hp, canHoistHere);
  checkFixedArrFlattenSafetyExpr(e->right.get(), hp, canHoistHere);
  checkFixedArrFlattenSafetyExpr(e->cond.get(), hp, canHoistHere);
  checkFixedArrFlattenSafetyExpr(e->thenExpr.get(), hp, canHoistHere);
  checkFixedArrFlattenSafetyExpr(e->elseExpr.get(), hp, canHoistHere);
  checkFixedArrFlattenSafetyExpr(e->receiver.get(), hp, canHoistHere);
  for (const auto &a : e->args) checkFixedArrFlattenSafetyExpr(a.get(), hp, canHoistHere);
  for (const auto &pr : e->props) checkFixedArrFlattenSafetyExpr(pr.value.get(), hp, canHoistHere);
}

void checkFixedArrFlattenSafetyStmts(llvm::ArrayRef<HirStmt> stmts, HostFixedArrayFlattenPlan &hp) {
  for (const auto &s : stmts) {
    llvm::StringRef fname;
    const HirExpr *ownerRecv = nullptr;
    const HirExpr *arrLit = nullptr;
    if (matchTopLevelFixedArrLitAssign(s, hp, fname, ownerRecv, arrLit)) {
      if (auto *ff = findFixedArrFieldMut(hp, fname)) {
        if (arrLit->args.size() != ff->fixedLen) {
          ff->escaped = true;
        }
        checkFixedArrFlattenSafetyExpr(ownerRecv, hp, true);
        for (const auto &el : arrLit->args) checkFixedArrFlattenSafetyExpr(el.get(), hp, true);
        continue;
      }
    }
    const HirExpr *idxE = nullptr;
    const HirExpr *rhsE = nullptr;
    if (matchTopLevelFixedArrElemSet(s, hp, fname, ownerRecv, idxE, rhsE)) {
      if (auto *ff = findFixedArrFieldMut(hp, fname)) {
        if (!isFixedArrayIntIndexExpr(idxE)) {
          ff->escaped = true;
        } else {
          ff->accessCount++;
        }
        checkFixedArrFlattenSafetyExpr(ownerRecv, hp, true);
        checkFixedArrFlattenSafetyExpr(idxE, hp, true);
        checkFixedArrFlattenSafetyExpr(rhsE, hp, true);
        continue;
      }
    }

    if (s.kind == "var" || s.kind == "expr" || s.kind == "return" || s.kind == "switch") {
      checkFixedArrFlattenSafetyExpr(s.expr.get(), hp, true);
    } else if (s.kind == "if") {
      checkFixedArrFlattenSafetyExpr(s.cond.get(), hp, true);
    } else {
      checkFixedArrFlattenSafetyExpr(s.expr.get(), hp, false);
      checkFixedArrFlattenSafetyExpr(s.cond.get(), hp, false);
      checkFixedArrFlattenSafetyExpr(s.update.get(), hp, false);
    }
    if (s.init) checkFixedArrFlattenSafetyStmts(llvm::ArrayRef<HirStmt>(*s.init), hp);
    checkFixedArrFlattenSafetyStmts(s.thenStmts, hp);
    checkFixedArrFlattenSafetyStmts(s.elseStmts, hp);
    checkFixedArrFlattenSafetyStmts(s.body, hp);
    checkFixedArrFlattenSafetyStmts(s.catchBody, hp);
    checkFixedArrFlattenSafetyStmts(s.finallyBody, hp);
    for (const auto &cs : s.cases) {
      checkFixedArrFlattenSafetyExpr(cs.test.get(), hp, false);
      checkFixedArrFlattenSafetyStmts(cs.body, hp);
    }
  }
}

bool tryParseConstFixedArrIndex(const HirExpr *idxE, int64_t &valOut) {
  if (!idxE || idxE->kind != "int_lit" || idxE->intVal.empty()) return false;
  int64_t v = 0;
  if (llvm::StringRef(idxE->intVal).getAsInteger(10, v)) return false;
  valOut = v;
  return true;
}

std::unique_ptr<HirExpr> makeTrapBoundsExpr(const std::string &resTy, const HirSpan &sp) {
  auto te = std::make_unique<HirExpr>();
  te->kind = "trap_bounds";
  te->type = resTy;
  te->span = sp;
  return te;
}

std::unique_ptr<HirExpr> makeFixedArrSubPropGet(const HirExpr *ownerRecv,
                                                const HostFixedArrayFlattenPlan &hp,
                                                const FlattenedFixedArrayFieldInfo &ff,
                                                size_t slotIdx,
                                                const HirSpan &sp) {
  auto pg = std::make_unique<HirExpr>();
  pg->kind = "prop_get";
  pg->type = ff.elemType;
  pg->name = ff.subFieldNames[slotIdx];
  pg->fieldIndex = ff.subFieldIndices[slotIdx];
  pg->ownerType = hp.ownerId;
  pg->receiver = cloneExpr(ownerRecv);
  pg->span = sp;
  return pg;
}

HirStmt makeFixedArrSubPropSetStmt(const HirExpr *ownerRecv,
                                   const HostFixedArrayFlattenPlan &hp,
                                   const FlattenedFixedArrayFieldInfo &ff,
                                   size_t slotIdx,
                                   std::unique_ptr<HirExpr> rhs,
                                   const HirSpan &sp) {
  auto ps = std::make_unique<HirExpr>();
  ps->kind = "prop_set";
  ps->op = "=";
  ps->type = ff.elemType;
  ps->name = ff.subFieldNames[slotIdx];
  ps->fieldIndex = ff.subFieldIndices[slotIdx];
  ps->ownerType = hp.ownerId;
  ps->receiver = cloneExpr(ownerRecv);
  ps->right = std::move(rhs);
  ps->span = sp;

  HirStmt st;
  st.kind = "expr";
  st.expr = std::move(ps);
  st.span = sp;
  return st;
}

std::unique_ptr<HirExpr> makeFixedArrIdxEqConst(const HirExpr *idxExpr, size_t slotIdx, const HirSpan &sp) {
  std::string litTy = idxExpr->type.empty() ? "i32" : idxExpr->type;
  auto lit = std::make_unique<HirExpr>();
  lit->kind = "int_lit";
  lit->type = litTy;
  lit->intVal = std::to_string(slotIdx);
  lit->span = sp;

  auto eq = std::make_unique<HirExpr>();
  eq->kind = "binary";
  eq->op = "===";
  eq->type = "bool";
  eq->left = cloneExpr(idxExpr);
  eq->right = std::move(lit);
  eq->span = sp;
  return eq;
}

void rewriteFixedArrFlattenExpr(std::unique_ptr<HirExpr> &e,
                                const HostFixedArrayFlattenPlan &hp,
                                bool canHoistStmts,
                                std::vector<HirStmt> &hoistedOut,
                                uint32_t &tmpCounter) {
  if (!e) return;

  if (e->kind == "binary" && (e->op == "&&" || e->op == "||")) {
    rewriteFixedArrFlattenExpr(e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
    std::vector<HirStmt> noHoist;
    rewriteFixedArrFlattenExpr(e->right, hp, false, noHoist, tmpCounter);
    return;
  }
  if (e->kind == "nullish") {
    rewriteFixedArrFlattenExpr(e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
    std::vector<HirStmt> noHoist;
    rewriteFixedArrFlattenExpr(e->right, hp, false, noHoist, tmpCounter);
    return;
  }
  if (e->kind == "ternary") {
    rewriteFixedArrFlattenExpr(e->cond, hp, canHoistStmts, hoistedOut, tmpCounter);
    std::vector<HirStmt> noHoist;
    rewriteFixedArrFlattenExpr(e->thenExpr, hp, false, noHoist, tmpCounter);
    rewriteFixedArrFlattenExpr(e->elseExpr, hp, false, noHoist, tmpCounter);
    return;
  }
  if (e->kind == "assign" && (e->op == "||=" || e->op == "&&=" || e->op == ("??" "="))) {
    rewriteFixedArrFlattenExpr(e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
    std::vector<HirStmt> noHoist;
    rewriteFixedArrFlattenExpr(e->right, hp, false, noHoist, tmpCounter);
    return;
  }

  // `(owner.F).length` -> `int_lit` K
  llvm::StringRef fname;
  if (((e->kind == "arr_op" && e->op == "length" && !e->optional) ||
       (e->kind == "prop_get" && e->name == "length" && !e->optional && e->target.empty())) &&
      isFixedArrOwnerFieldGet(e->receiver.get(), hp, fname)) {
    if (const auto *ff = findFixedArrField(hp, fname)) {
      std::unique_ptr<HirExpr> ownerRecv = std::move(e->receiver->receiver);
      rewriteFixedArrFlattenExpr(ownerRecv, hp, canHoistStmts, hoistedOut, tmpCounter);
      if (!isTrivialPureDupSafe(ownerRecv.get()) && canHoistStmts) {
        std::string tmp = "__af_own_" + std::to_string(tmpCounter++);
        HirStmt vs;
        vs.kind = "var";
        vs.name = tmp;
        vs.type = hp.ownerId;
        vs.mutableVar = false;
        vs.expr = std::move(ownerRecv);
        vs.span = e->span;
        hoistedOut.push_back(std::move(vs));
      }
      auto lenLit = std::make_unique<HirExpr>();
      lenLit->kind = "int_lit";
      lenLit->type = e->type.empty() ? "i32" : e->type;
      lenLit->intVal = std::to_string(ff->fixedLen);
      lenLit->span = e->span;
      e = std::move(lenLit);
      return;
    }
  }

  // `owner.F[idx]` -> constant slot `prop_get` or bounded ternary chain ending in `trap_bounds`
  if (e->kind == "elem_get" && !e->optional && isFixedArrOwnerFieldGet(e->receiver.get(), hp, fname)) {
    if (const auto *ff = findFixedArrField(hp, fname)) {
      HirSpan sp = e->span;
      std::unique_ptr<HirExpr> ownerRecv = std::move(e->receiver->receiver);
      std::unique_ptr<HirExpr> idxE = !e->args.empty() ? std::move(e->args[0]) : std::move(e->right);
      rewriteFixedArrFlattenExpr(ownerRecv, hp, canHoistStmts, hoistedOut, tmpCounter);
      rewriteFixedArrFlattenExpr(idxE, hp, canHoistStmts, hoistedOut, tmpCounter);

      if (!isTrivialPureDupSafe(ownerRecv.get()) && canHoistStmts) {
        std::string tmp = "__af_own_" + std::to_string(tmpCounter++);
        HirStmt vs;
        vs.kind = "var";
        vs.name = tmp;
        vs.type = hp.ownerId;
        vs.mutableVar = false;
        vs.expr = std::move(ownerRecv);
        vs.span = sp;
        hoistedOut.push_back(std::move(vs));
        ownerRecv = makeLocalExpr(tmp, hp.ownerId, sp);
      }

      int64_t constIdx = -1;
      if (tryParseConstFixedArrIndex(idxE.get(), constIdx)) {
        if (constIdx >= 0 && static_cast<size_t>(constIdx) < ff->fixedLen) {
          e = makeFixedArrSubPropGet(ownerRecv.get(), hp, *ff, static_cast<size_t>(constIdx), sp);
        } else {
          e = makeTrapBoundsExpr(ff->elemType, sp);
        }
        return;
      }

      if (!isTrivialPureDupSafe(idxE.get()) && canHoistStmts) {
        std::string idxTy = idxE->type.empty() ? "i32" : idxE->type;
        std::string tmp = "__af_idx_" + std::to_string(tmpCounter++);
        HirStmt vs;
        vs.kind = "var";
        vs.name = tmp;
        vs.type = idxTy;
        vs.mutableVar = false;
        vs.expr = std::move(idxE);
        vs.span = sp;
        hoistedOut.push_back(std::move(vs));
        idxE = makeLocalExpr(tmp, idxTy, sp);
      }

      std::unique_ptr<HirExpr> cur = makeTrapBoundsExpr(ff->elemType, sp);
      for (size_t rev = ff->fixedLen; rev > 0; --rev) {
        const size_t k = rev - 1;
        auto te = std::make_unique<HirExpr>();
        te->kind = "ternary";
        te->type = ff->elemType;
        te->cond = makeFixedArrIdxEqConst(idxE.get(), k, sp);
        te->thenExpr = makeFixedArrSubPropGet(ownerRecv.get(), hp, *ff, k, sp);
        te->elseExpr = std::move(cur);
        te->span = sp;
        cur = std::move(te);
      }
      e = std::move(cur);
      return;
    }
  }

  rewriteFixedArrFlattenExpr(e->receiver, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteFixedArrFlattenExpr(e->left, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteFixedArrFlattenExpr(e->right, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteFixedArrFlattenExpr(e->cond, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteFixedArrFlattenExpr(e->thenExpr, hp, canHoistStmts, hoistedOut, tmpCounter);
  rewriteFixedArrFlattenExpr(e->elseExpr, hp, canHoistStmts, hoistedOut, tmpCounter);
  for (auto &a : e->args) rewriteFixedArrFlattenExpr(a, hp, canHoistStmts, hoistedOut, tmpCounter);
  for (auto &pr : e->props) rewriteFixedArrFlattenExpr(pr.value, hp, canHoistStmts, hoistedOut, tmpCounter);
}

void rewriteFixedArrFlattenStmts(std::vector<HirStmt> &stmts,
                                 const HostFixedArrayFlattenPlan &hp,
                                 uint32_t &tmpCounter) {
  std::vector<HirStmt> out;
  out.reserve(stmts.size() + 8);
  for (auto &s : stmts) {
    llvm::StringRef fname;
    const HirExpr *ownerRecv = nullptr;
    const HirExpr *arrLit = nullptr;
    if (matchTopLevelFixedArrLitAssign(s, hp, fname, ownerRecv, arrLit)) {
      if (const auto *ff = findFixedArrField(hp, fname)) {
        std::unique_ptr<HirExpr> recvClone = cloneExpr(ownerRecv);
        std::vector<std::unique_ptr<HirExpr>> elemClones;
        elemClones.reserve(ff->fixedLen);
        std::vector<HirStmt> hoisted;
        rewriteFixedArrFlattenExpr(recvClone, hp, true, hoisted, tmpCounter);
        bool allPureNoThis = (recvClone->kind == "this" || recvClone->kind == "local");
        for (const auto &el : arrLit->args) {
          auto ec = cloneExpr(el.get());
          rewriteFixedArrFlattenExpr(ec, hp, true, hoisted, tmpCounter);
          if (!isPureNoThisFixedArrInitExpr(ec.get())) allPureNoThis = false;
          elemClones.push_back(std::move(ec));
        }
        for (auto &hs : hoisted) out.push_back(std::move(hs));

        if (allPureNoThis && hoisted.empty()) {
          for (size_t k = 0; k < ff->fixedLen; ++k) {
            out.push_back(makeFixedArrSubPropSetStmt(recvClone.get(), hp, *ff, k, std::move(elemClones[k]), s.span));
          }
          continue;
        }

        if (!isTrivialPureDupSafe(recvClone.get())) {
          std::string rTmp = "__af_own_" + std::to_string(tmpCounter++);
          HirStmt rvs;
          rvs.kind = "var";
          rvs.name = rTmp;
          rvs.type = hp.ownerId;
          rvs.mutableVar = false;
          rvs.expr = std::move(recvClone);
          rvs.span = s.span;
          out.push_back(std::move(rvs));
          recvClone = makeLocalExpr(rTmp, hp.ownerId, s.span);
        }
        std::vector<std::unique_ptr<HirExpr>> stagedVals;
        stagedVals.reserve(ff->fixedLen);
        for (size_t k = 0; k < ff->fixedLen; ++k) {
          if (isPureScalarLiteral(elemClones[k].get()) ||
              elemClones[k]->kind == "null" || elemClones[k]->kind == "null_lit") {
            stagedVals.push_back(std::move(elemClones[k]));
          } else {
            std::string eTmp = "__af_init_" + std::to_string(tmpCounter++);
            HirStmt evs;
            evs.kind = "var";
            evs.name = eTmp;
            evs.type = ff->elemType;
            evs.mutableVar = false;
            evs.expr = std::move(elemClones[k]);
            evs.span = s.span;
            out.push_back(std::move(evs));
            stagedVals.push_back(makeLocalExpr(eTmp, ff->elemType, s.span));
          }
        }
        for (size_t k = 0; k < ff->fixedLen; ++k) {
          out.push_back(makeFixedArrSubPropSetStmt(recvClone.get(), hp, *ff, k, std::move(stagedVals[k]), s.span));
        }
        continue;
      }
    }

    const HirExpr *idxRaw = nullptr;
    const HirExpr *rhsRaw = nullptr;
    if (matchTopLevelFixedArrElemSet(s, hp, fname, ownerRecv, idxRaw, rhsRaw)) {
      if (const auto *ff = findFixedArrField(hp, fname)) {
        std::unique_ptr<HirExpr> recvClone = cloneExpr(ownerRecv);
        std::unique_ptr<HirExpr> idxClone = cloneExpr(idxRaw);
        std::unique_ptr<HirExpr> rhsClone = cloneExpr(rhsRaw);
        std::vector<HirStmt> hoisted;
        rewriteFixedArrFlattenExpr(recvClone, hp, true, hoisted, tmpCounter);
        rewriteFixedArrFlattenExpr(idxClone, hp, true, hoisted, tmpCounter);
        rewriteFixedArrFlattenExpr(rhsClone, hp, true, hoisted, tmpCounter);
        for (auto &hs : hoisted) out.push_back(std::move(hs));

        if (!isTrivialPureDupSafe(recvClone.get())) {
          std::string rTmp = "__af_own_" + std::to_string(tmpCounter++);
          HirStmt rvs;
          rvs.kind = "var";
          rvs.name = rTmp;
          rvs.type = hp.ownerId;
          rvs.mutableVar = false;
          rvs.expr = std::move(recvClone);
          rvs.span = s.span;
          out.push_back(std::move(rvs));
          recvClone = makeLocalExpr(rTmp, hp.ownerId, s.span);
        }

        int64_t constIdx = -1;
        const bool isConstIdx = tryParseConstFixedArrIndex(idxClone.get(), constIdx);
        if (!isConstIdx && !isTrivialPureDupSafe(idxClone.get())) {
          std::string idxTy = idxClone->type.empty() ? "i32" : idxClone->type;
          std::string iTmp = "__af_idx_" + std::to_string(tmpCounter++);
          HirStmt ivs;
          ivs.kind = "var";
          ivs.name = iTmp;
          ivs.type = idxTy;
          ivs.mutableVar = false;
          ivs.expr = std::move(idxClone);
          ivs.span = s.span;
          out.push_back(std::move(ivs));
          idxClone = makeLocalExpr(iTmp, idxTy, s.span);
        }

        if (!isTrivialPureDupSafe(rhsClone.get())) {
          std::string vTmp = "__af_val_" + std::to_string(tmpCounter++);
          HirStmt vvs;
          vvs.kind = "var";
          vvs.name = vTmp;
          vvs.type = ff->elemType;
          vvs.mutableVar = false;
          vvs.expr = std::move(rhsClone);
          vvs.span = s.span;
          out.push_back(std::move(vvs));
          rhsClone = makeLocalExpr(vTmp, ff->elemType, s.span);
        }

        if (isConstIdx) {
          if (constIdx >= 0 && static_cast<size_t>(constIdx) < ff->fixedLen) {
            out.push_back(makeFixedArrSubPropSetStmt(
                recvClone.get(), hp, *ff, static_cast<size_t>(constIdx), std::move(rhsClone), s.span));
          } else {
            HirStmt ts;
            ts.kind = "expr";
            ts.expr = makeTrapBoundsExpr("void", s.span);
            ts.span = s.span;
            out.push_back(std::move(ts));
          }
          continue;
        }

        HirStmt trapSt;
        trapSt.kind = "expr";
        trapSt.expr = makeTrapBoundsExpr("void", s.span);
        trapSt.span = s.span;
        std::vector<HirStmt> curElse;
        curElse.push_back(std::move(trapSt));

        for (size_t rev = ff->fixedLen; rev > 0; --rev) {
          const size_t k = rev - 1;
          HirStmt ifSt;
          ifSt.kind = "if";
          ifSt.cond = makeFixedArrIdxEqConst(idxClone.get(), k, s.span);
          ifSt.thenStmts.push_back(
              makeFixedArrSubPropSetStmt(recvClone.get(), hp, *ff, k, cloneExpr(rhsClone.get()), s.span));
          ifSt.elseStmts = std::move(curElse);
          ifSt.span = s.span;
          curElse.clear();
          curElse.push_back(std::move(ifSt));
        }
        out.push_back(std::move(curElse[0]));
        continue;
      }
    }

    if (s.kind == "var" || s.kind == "expr" || s.kind == "return" || s.kind == "if" || s.kind == "switch") {
      std::vector<HirStmt> hoisted;
      if (s.kind == "if") {
        rewriteFixedArrFlattenExpr(s.cond, hp, true, hoisted, tmpCounter);
      } else {
        rewriteFixedArrFlattenExpr(s.expr, hp, true, hoisted, tmpCounter);
      }
      for (auto &hs : hoisted) out.push_back(std::move(hs));
    } else {
      std::vector<HirStmt> noHoist;
      rewriteFixedArrFlattenExpr(s.expr, hp, false, noHoist, tmpCounter);
      rewriteFixedArrFlattenExpr(s.cond, hp, false, noHoist, tmpCounter);
      rewriteFixedArrFlattenExpr(s.update, hp, false, noHoist, tmpCounter);
    }
    if (s.init) {
      std::vector<HirStmt> iv;
      iv.push_back(std::move(*s.init));
      rewriteFixedArrFlattenStmts(iv, hp, tmpCounter);
      if (iv.size() == 1) {
        *s.init = std::move(iv[0]);
      } else if (!iv.empty()) {
        for (size_t k = 0; k + 1 < iv.size(); ++k) out.push_back(std::move(iv[k]));
        *s.init = std::move(iv.back());
      }
    }
    rewriteFixedArrFlattenStmts(s.thenStmts, hp, tmpCounter);
    rewriteFixedArrFlattenStmts(s.elseStmts, hp, tmpCounter);
    rewriteFixedArrFlattenStmts(s.body, hp, tmpCounter);
    rewriteFixedArrFlattenStmts(s.catchBody, hp, tmpCounter);
    rewriteFixedArrFlattenStmts(s.finallyBody, hp, tmpCounter);
    for (auto &cs : s.cases) {
      std::vector<HirStmt> noHoist;
      rewriteFixedArrFlattenExpr(cs.test, hp, false, noHoist, tmpCounter);
      rewriteFixedArrFlattenStmts(cs.body, hp, tmpCounter);
    }
    out.push_back(std::move(s));
  }
  stmts = std::move(out);
}

void runWholeClassFixedSmallArrayFieldFlattening(HirProgram &prog, uint32_t &tmpCounter,
                                                 HirSroaOptStats &stats) {
  for (const auto &fn : prog.functions) {
    if (fn.isInterpreted()) return;
  }

  std::set<std::string> exportedTargets;
  for (const auto &[_, tid] : prog.exports) exportedTargets.insert(tid);
  for (const auto &mod : prog.modules) {
    for (const auto &[_, tid] : mod.exports) exportedTargets.insert(tid);
  }

  std::vector<HostFixedArrayFlattenPlan> accepted;
  for (const auto &td : prog.types) {
    if (td.kind != "class" || td.isAbi || !td.baseClass.empty() || !td.implements.empty()) continue;
    if (exportedTargets.count(td.id) || (!td.name.empty() && exportedTargets.count(td.name))) continue;
    bool hasSub = false;
    for (const auto &other : prog.types) {
      if (&other != &td && (other.baseClass == td.id || (!td.name.empty() && other.baseClass == td.name))) {
        hasSub = true;
        break;
      }
    }
    if (hasSub || td.constructorId.empty()) continue;
    const HirFunction *ctorFn = prog.findFunction(td.constructorId);
    if (!ctorFn || exportedTargets.count(ctorFn->id)) continue;

    // Inspect top-level constructor array-literal field initializations: `this.field = [e0, ..., e_{K-1}]`.
    std::map<std::string, size_t> ctorFixedLenByField;
    for (const auto &st : ctorFn->body) {
      if (st.kind != "expr" || !st.expr) continue;
      const HirExpr *ex = st.expr.get();
      std::string fname;
      const HirExpr *rhs = nullptr;
      if (ex->kind == "prop_set" && (ex->op.empty() || ex->op == "=") && ex->target.empty() &&
          ex->receiver && ex->receiver->kind == "this") {
        fname = ex->name;
        rhs = ex->right.get();
      } else if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") &&
                 ex->left && ex->left->kind == "prop_get" && !ex->left->optional && ex->left->target.empty() &&
                 ex->left->receiver && ex->left->receiver->kind == "this") {
        fname = ex->left->name;
        rhs = ex->right.get();
      }
      if (fname.empty() || !rhs || rhs->kind != "array_lit") continue;
      const size_t K = rhs->args.size();
      if (K < 1 || K > 8) continue;
      bool elemsOk = true;
      for (const auto &el : rhs->args) {
        if (!el || el->kind == "spread" || !isPureNoThisFixedArrInitExpr(el.get())) {
          elemsOk = false;
          break;
        }
      }
      if (!elemsOk) continue;
      if (ctorFixedLenByField.count(fname) && ctorFixedLenByField[fname] != K) {
        ctorFixedLenByField[fname] = 0; // inconsistent in ctor
      } else {
        ctorFixedLenByField[fname] = K;
      }
    }
    if (ctorFixedLenByField.empty()) continue;

    int32_t maxIdx = -1;
    for (const auto &f : td.fields) {
      if (f.index > maxIdx) maxIdx = f.index;
    }

    HostFixedArrayFlattenPlan hp;
    hp.ownerId = td.id;
    hp.ownerName = td.name;
    for (const auto &f : td.fields) {
      if (f.isStatic || f.optional || f.defaultVal != nullptr || f.name.empty()) continue;
      auto cit = ctorFixedLenByField.find(f.name);
      if (cit == ctorFixedLenByField.end() || cit->second < 1 || cit->second > 8) continue;
      std::string elemTy = unwrapFixedArrayElemType(f.type);
      if (elemTy.empty()) continue;

      FlattenedFixedArrayFieldInfo ff;
      ff.fieldName = f.name;
      ff.origFieldIndex = f.index;
      ff.elemType = std::move(elemTy);
      ff.fixedLen = cit->second;
      hp.fields.push_back(std::move(ff));
    }
    if (hp.fields.empty()) continue;

    for (const auto &g : prog.globals) {
      checkFixedArrFlattenSafetyExpr(g.initExpr.get(), hp, false);
    }
    for (const auto &fn : prog.functions) {
      checkFixedArrFlattenSafetyStmts(fn.body, hp);
    }

    bool anyAccepted = false;
    for (auto &ff : hp.fields) {
      if (!ff.escaped && ff.accessCount > 0) {
        for (size_t k = 0; k < ff.fixedLen; ++k) {
          ff.subFieldNames.push_back(ff.fieldName + "__af_" + std::to_string(k));
          ff.subFieldIndices.push_back(k == 0 ? ff.origFieldIndex : (++maxIdx));
        }
        anyAccepted = true;
      }
    }
    if (anyAccepted) {
      accepted.push_back(std::move(hp));
    }
  }

  for (const auto &hp : accepted) {
    auto tit = prog.typeIndexById.find(hp.ownerId);
    if (tit == prog.typeIndexById.end()) continue;
    HirTypeDecl &ownerTd = prog.types[tit->second];
    std::vector<HirField> newFields;
    for (auto &f : ownerTd.fields) {
      if (const auto *ff = findFixedArrField(hp, f.name)) {
        HirField f0;
        f0.name = ff->subFieldNames[0];
        f0.type = ff->elemType;
        f0.index = ff->subFieldIndices[0];
        f0.span = f.span;
        newFields.push_back(std::move(f0));
      } else {
        newFields.push_back(std::move(f));
      }
    }
    for (const auto &ff : hp.fields) {
      if (ff.escaped || ff.accessCount == 0) continue;
      for (size_t k = 1; k < ff.subFieldNames.size(); ++k) {
        HirField fk;
        fk.name = ff.subFieldNames[k];
        fk.type = ff.elemType;
        fk.index = ff.subFieldIndices[k];
        fk.span = ownerTd.span;
        newFields.push_back(std::move(fk));
      }
      stats.flattenedFixedArrayFields++;
    }
    ownerTd.fields = std::move(newFields);

    for (auto &g : prog.globals) {
      std::vector<HirStmt> noHoist;
      rewriteFixedArrFlattenExpr(g.initExpr, hp, false, noHoist, tmpCounter);
    }
    for (auto &fn : prog.functions) {
      rewriteFixedArrFlattenStmts(fn.body, hp, tmpCounter);
    }
  }
  if (!accepted.empty()) {
    prog.buildIndexes();
  }
}

} // namespace

HirProgram cloneHirProgram(const HirProgram &src) {
  HirProgram out;
  out.schemaVersion = src.schemaVersion;
  out.target = src.target;
  out.rootFile = src.rootFile;
  out.modules = src.modules;
  out.initOrder = src.initOrder;
  out.exports = src.exports;
  out.staticSchemaKey = src.staticSchemaKey;
  out.staticSchemaHash = src.staticSchemaHash;
  out.abiHash = src.abiHash;
  out.diagnostics = src.diagnostics;
  out.immutableValueTypeIds = src.immutableValueTypeIds;
  out.hasFrozenValueImmutability = src.hasFrozenValueImmutability;

  out.types.reserve(src.types.size());
  for (const auto &td : src.types) {
    HirTypeDecl ntd;
    ntd.id = td.id;
    ntd.name = td.name;
    ntd.kind = td.kind;
    ntd.modulePath = td.modulePath;
    ntd.numericTypeId = td.numericTypeId;
    ntd.baseClass = td.baseClass;
    ntd.implements = td.implements;
    ntd.isAbi = td.isAbi;
    ntd.fields.reserve(td.fields.size());
    for (const auto &f : td.fields) ntd.fields.push_back(cloneField(f));
    ntd.staticFields.reserve(td.staticFields.size());
    for (const auto &sf : td.staticFields) ntd.staticFields.push_back(cloneField(sf));
    ntd.methods = td.methods;
    ntd.constructorId = td.constructorId;
    ntd.implementingClasses = td.implementingClasses;
    ntd.discriminantField = td.discriminantField;
    ntd.discriminantBits = td.discriminantBits;
    ntd.variants = td.variants;
    ntd.layoutHash = td.layoutHash;
    ntd.span = td.span;
    out.types.push_back(std::move(ntd));
  }

  out.globals.reserve(src.globals.size());
  for (const auto &g : src.globals) {
    HirGlobal ng;
    ng.id = g.id;
    ng.name = g.name;
    ng.modulePath = g.modulePath;
    ng.slotIndex = g.slotIndex;
    ng.type = g.type;
    ng.mutableVar = g.mutableVar;
    ng.exported = g.exported;
    ng.initExpr = cloneExpr(g.initExpr.get());
    ng.span = g.span;
    out.globals.push_back(std::move(ng));
  }

  out.functions.reserve(src.functions.size());
  for (const auto &fn : src.functions) {
    HirFunction nfn;
    nfn.id = fn.id;
    nfn.name = fn.name;
    nfn.kind = fn.kind;
    nfn.modulePath = fn.modulePath;
    nfn.ownerClass = fn.ownerClass;
    nfn.parentFnId = fn.parentFnId;
    nfn.exported = fn.exported;
    nfn.isAbi = fn.isAbi;
    nfn.isGenerator = fn.isGenerator;
    nfn.params.reserve(fn.params.size());
    for (const auto &p : fn.params) nfn.params.push_back(cloneParam(p));
    nfn.returnType = fn.returnType;
    nfn.captures = fn.captures;
    nfn.needsEnv = fn.needsEnv;
    nfn.ownEnvSlots = fn.ownEnvSlots;
    nfn.markers = fn.markers;
    nfn.effects = fn.effects;
    nfn.directCalls = fn.directCalls;
    nfn.signatureKey = fn.signatureKey;
    nfn.signatureHash = fn.signatureHash;
    nfn.effectHash = fn.effectHash;
    nfn.captureLayoutHash = fn.captureLayoutHash;
    if (fn.ecsSystem.has_value()) {
      HirEcsSystem es;
      es.name = fn.ecsSystem->name;
      es.queryParam = fn.ecsSystem->queryParam;
      es.commandParam = fn.ecsSystem->commandParam;
      es.accesses = fn.ecsSystem->accesses;
      es.withComponents = fn.ecsSystem->withComponents;
      es.withoutComponents = fn.ecsSystem->withoutComponents;
      es.changedComponents = fn.ecsSystem->changedComponents;
      for (const auto &sp : fn.ecsSystem->scalarParams) es.scalarParams.push_back(cloneParam(sp));
      es.stage = fn.ecsSystem->stage;
      es.before = fn.ecsSystem->before;
      es.after = fn.ecsSystem->after;
      es.onAdd = fn.ecsSystem->onAdd;
      es.onRemove = fn.ecsSystem->onRemove;
      es.hierarchyRelation = fn.ecsSystem->hierarchyRelation;
      es.pairs = fn.ecsSystem->pairs;
      es.rollbackSafe = fn.ecsSystem->rollbackSafe;
      nfn.ecsSystem = std::move(es);
    }
    nfn.gpuKernel = fn.gpuKernel;
    nfn.fnMeta = fn.fnMeta;
    nfn.body = cloneStmts(fn.body);
    nfn.span = fn.span;
    out.functions.push_back(std::move(nfn));
  }

  out.buildIndexes();
  return out;
}

HirSroaOptStats runHirValueSroaAndFlatArrayPass(HirProgram &prog, const HirSroaOptOptions &opts) {
  HirSroaOptStats stats;

  // 0. Freeze true source-level `@value` immutability BEFORE inlining `@value` constructors!
  prog.freezeImmutableValueTypes();

  // 1a. Fold proven TDZ-free immutable module-constant scalar literals across all functions,
  //     and record TDZ-free immutable `@value` global constant fields (`HORIZONTAL`, `VERTICAL`).
  runConstGlobalFolding(prog, stats);
  ConstValueGlobalFieldMap constValGlobalFields;
  collectImmutableValueGlobalFields(prog, constValGlobalFields);

  // 1b. Hoist remaining post-init proven TDZ-free immutable globals read inside loops into
  //     function-entry `const` local slots (`TERRAIN`, `GSCORE`, `POS_X`, etc.).
  if (opts.allowGlobalLoopHoisting) {
    runPostInitImmutableGlobalHoisting(prog, stats);
  }

  // 1c. Normalize small pure-scalar `if (c) return a; ... return b;` functions (`clampF32`, `compareF64`)
  //     into single-expression `return ternary(...)` bodies so expression-level call sites inline cleanly!
  runNormalizeBranchReturnFunctions(prog);

  uint32_t tmpCounter = 0;

  // 1d. Flatten pure-scalar immutable `@value` fields onto sealed non-exported host classes FIRST
  //     so all 4 rounds of `@value`/leaf method inlining and 3 rounds of Aggregate SROA eliminate
  //     intermediate `new Vector3D(...)` / `new CallSign(...)` reconstructions completely!
  if (opts.allowClassMethodInlining) {
    runWholeClassImmutableValueFieldFlattening(prog, tmpCounter, stats);
  }
  if (opts.allowSealedFieldFlattening) {
    runWholeClassFixedSmallArrayFieldFlattening(prog, tmpCounter, stats);
  }

  // 2. Inline `@value` methods (and monomorphic leaf `class` methods & small leaf free functions
  //    when `allowClassMethodInlining`), up to 4 rounds for 3-deep `Vector3D` chains (`awfy-cd`).
  for (unsigned round = 0; round < 4; ++round) {
    uint32_t prevInlined = stats.inlinedCalls;
    for (auto &fn : prog.functions) {
      if (fn.kind == "gpu_kernel" || fn.kind == "ecs_system" || fn.kind == "module_init" ||
          fn.ecsSystem.has_value() || fn.gpuKernel.has_value()) {
        continue;
      }
      const bool allowClsHere = opts.allowClassMethodInlining && !fn.isInterpreted();
      inlineCallsInStmtList(prog, fn, fn.body, allowClsHere, tmpCounter, stats.inlinedCalls);
    }
    if (stats.inlinedCalls == prevInlined) break;
  }
  runImmutableValueGlobalFieldFolding(prog, constValGlobalFields, stats.foldedGlobals);

  // 2a. Unbox pure-scalar immutable `@value` parameters of non-escaping internal free functions
  //     (`recurseVoxel`, `putIntoVoxelMap`, `isInVoxel`), followed by 1 inline cleanup round so
  //     Step 3 Aggregate SROA eliminates 100% of recursive/helper `@value` argument allocations!
  if (opts.allowClassMethodInlining && opts.allowSealedFieldFlattening) {
    runInternalFnImmutableValueParamScalarization(prog, tmpCounter);
    for (auto &fn : prog.functions) {
      if (fn.kind == "gpu_kernel" || fn.kind == "ecs_system" || fn.kind == "module_init" ||
          fn.ecsSystem.has_value() || fn.gpuKernel.has_value() || fn.isInterpreted()) {
        continue;
      }
      inlineCallsInStmtList(prog, fn, fn.body, true, tmpCounter, stats.inlinedCalls);
    }
    runImmutableValueGlobalFieldFolding(prog, constValGlobalFields, stats.foldedGlobals);
  }

  // 2b. Propagate immutable non-escaping `const el = arr[i]` / `const el = this.arr[i]` aliases
  //     and flatten whole-class non-escaping private pure-scalar `Class[]` fields (`NBodySystem.bodies`).
  if (opts.allowClassMethodInlining) {
    for (auto &fn : prog.functions) {
      if (fn.kind == "gpu_kernel" || fn.kind == "ecs_system" || fn.isInterpreted() ||
          fn.ecsSystem.has_value() || fn.gpuKernel.has_value() ||
          fn.needsEnv || !fn.ownEnvSlots.empty()) {
        continue;
      }
      propagateImmutableElemGetAliasesInStmts(prog, fn.body);
    }
    runWholeClassFieldStructArraySoa(prog, tmpCounter, stats);
  }

  // 3. Flatten non-escaping local pure-scalar struct arrays (`Ball[]` -> SoA packed `i32[]` columns),
  //    then run up to 3 rounds of intra-procedural non-escaping Aggregate SROA (`Vector2D/3D`, `Random`, etc.).
  for (auto &fn : prog.functions) {
    if (fn.kind == "gpu_kernel" || fn.kind == "ecs_system" || fn.kind == "module_init" ||
        fn.ecsSystem.has_value() || fn.gpuKernel.has_value() ||
        fn.needsEnv || !fn.ownEnvSlots.empty()) {
      continue;
    }
    runFunctionStructArraySoa(prog, fn, tmpCounter, stats);
    for (unsigned r = 0; r < 6; ++r) {
      if (!runFunctionAggregateSroa(prog, fn, tmpCounter, stats)) break;
    }
  }

  return stats;
}

} // namespace tsfg::unified
