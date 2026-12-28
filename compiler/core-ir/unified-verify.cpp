// SPDX-License-Identifier: MIT
#include "unified-verify.h"
#include "c-abi/aot-entry-emit.h"
#include "unified/aot/aot-loop-simd.h"
#include "unified/ecs-v2-verify.h"
#include "unified/spirv/spirv-bindless-v3.h"
#include "unified/spirv/spirv-shared-atomics.h"
#include "unified/verify-scratch-vec.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Type.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Target/TargetOptions.h"
#include "llvm/TargetParser/Triple.h"
#include <algorithm>
#include <functional>
#include <memory>

namespace tsfg::unified {

namespace {

void addDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code, llvm::StringRef ruleId,
             llvm::StringRef phase, std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = ruleId.str();
  d.phase = phase.str();
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

bool isStructurallyMutatingArrOp(llvm::StringRef op) {
  return op == "push" || op == "pop" || op == "shift" || op == "unshift" ||
         op == "splice" || op == "resize" || op == "clear" || op == "reverse" ||
         op == "sort" || op == "fill";
}

bool isNonEscapingViewType(llvm::StringRef t) {
  auto check = [](llvm::StringRef s) {
    return isSpanType(s) || isStringViewType(s) || isScratchSpanType(s) || isScratchArenaType(s) || isByteViewType(s);
  };
  return check(t) || (isUnionType(t) && check(stripNullish(t)));
}

bool isAbiSafeType(llvm::StringRef rawType, const HirProgram &prog, std::set<std::string> &visiting,
                   std::string &reasonOut) {
  llvm::StringRef t = rawType.trim();
  if (t.empty() || t == "void") return true;
  if (isScalarType(t) && t != "undefined" && t != "null") return true;
  if (isHandleType(t) || isStringViewType(t) || isVecMathType(t)) return true;
  if (isReadSpanType(t)) {
    std::string elem = unwrapGenericArg(t, "ReadSpan<");
    return isAbiSafeType(elem, prog, visiting, reasonOut);
  }
  if (isMutSpanType(t)) {
    std::string elem = unwrapGenericArg(t, "Span<");
    return isAbiSafeType(elem, prog, visiting, reasonOut);
  }
  if (isStorageReadBufferType(t)) {
    std::string elem = unwrapGenericArg(t, "StorageReadBuffer<");
    return isAbiSafeType(elem, prog, visiting, reasonOut);
  }
  if (isStorageBufferType(t)) {
    std::string elem = unwrapGenericArg(t, "StorageBuffer<");
    return isAbiSafeType(elem, prog, visiting, reasonOut);
  }
  if (isUniformBufferType(t)) {
    std::string elem = unwrapGenericArg(t, "UniformBuffer<");
    return isAbiSafeType(elem, prog, visiting, reasonOut);
  }
  if (t == "string" || t == "any" || t == "unknown" || isArrayType(t) ||
      isMapType(t) || isSetType(t) || isFunctionType(t)) {
    reasonOut = "managed or dynamic type '" + t.str() + "' cannot cross @abi boundary";
    return false;
  }
  const auto *td = prog.findType(t);
  if (!td) {
    reasonOut = "unknown or non-ABI type '" + t.str() + "'";
    return false;
  }
  if (td->kind == "class" || td->kind == "interface") {
    reasonOut = "managed class/interface '" + td->name + "' cannot cross @abi boundary directly (use Handle<T>)";
    return false;
  }
  if (visiting.count(td->id)) {
    reasonOut = "recursive ABI type cycle through '" + td->name + "'";
    return false;
  }
  visiting.insert(td->id);
  for (const auto &f : td->fields) {
    if (!isAbiSafeType(f.type, prog, visiting, reasonOut)) {
      visiting.erase(td->id);
      return false;
    }
  }
  visiting.erase(td->id);
  return true;
}

// Collect expression-level effects and array mutations.
void scanExprEffects(const HirExpr *e, const HirProgram &prog, std::set<std::string> &effs, bool &mutArr) {
  if (!e) return;
  if ((e->kind == "new" && !isValueType(e->type, prog) && !isZeroAllocEcsV2Expr(*e, prog)) ||
      e->kind == "array_lit" || e->kind == "object_lit" || e->kind == "obj_lit" ||
      e->kind == "tuple_lit" || e->kind == "closure") {
    effs.insert("alloc");
    effs.insert("managed_ref");
    if (e->kind == "closure") effs.insert("closure");
  } else if (e->kind == "call_indirect" || e->kind == "opt_call") {
    effs.insert("indirect_call");
  } else if (e->kind == "await") {
    effs.insert("async");
  } else if (e->kind == "map_op" || e->kind == "set_op") {
    effs.insert("managed_ref");
    if (e->op == "new") effs.insert("alloc");
  } else if (e->kind == "str_op") {
    effs.insert("managed_ref");
    if (e->op == "concat" || e->op == "slice" || e->op == "to_string" ||
        e->op == "toUpperCase" || e->op == "toLowerCase" || e->op == "trim" ||
        e->op == "repeat" || e->op == "split") {
      effs.insert("alloc");
    }
  } else if (e->kind == "seq" && e->op.rfind("console.", 0) == 0) {
    effs.insert("host_call");
    effs.insert("host_io");
  } else if (e->kind == "call" && e->target.rfind("extern:", 0) == 0 &&
             e->target.rfind("extern:__tsfg_p4_", 0) != 0) {
    effs.insert("host_call");
    effs.insert("host_io");
  } else if (e->kind == "arr_op" && isStructurallyMutatingArrOp(e->op)) {
    mutArr = true;
    effs.insert("alloc");
  } else if (e->kind == "prop_set" && e->name == "length" && e->receiver && isArrayType(e->receiver->type)) {
    mutArr = true;
  }
  scanExprEffects(e->left.get(), prog, effs, mutArr);
  scanExprEffects(e->right.get(), prog, effs, mutArr);
  scanExprEffects(e->cond.get(), prog, effs, mutArr);
  scanExprEffects(e->thenExpr.get(), prog, effs, mutArr);
  scanExprEffects(e->elseExpr.get(), prog, effs, mutArr);
  scanExprEffects(e->receiver.get(), prog, effs, mutArr);
  for (const auto &a : e->args) scanExprEffects(a.get(), prog, effs, mutArr);
  for (const auto &p : e->props) scanExprEffects(p.value.get(), prog, effs, mutArr);
}

void scanStmtEffects(const HirStmt &s, const HirProgram &prog, std::set<std::string> &effs, bool &mutArr) {
  if (s.kind == "throw") effs.insert("throw");
  scanExprEffects(s.expr.get(), prog, effs, mutArr);
  if (s.init) scanStmtEffects(*s.init, prog, effs, mutArr);
  scanExprEffects(s.cond.get(), prog, effs, mutArr);
  scanExprEffects(s.update.get(), prog, effs, mutArr);
  for (const auto &st : s.thenStmts) scanStmtEffects(st, prog, effs, mutArr);
  for (const auto &st : s.elseStmts) scanStmtEffects(st, prog, effs, mutArr);
  for (const auto &st : s.body) scanStmtEffects(st, prog, effs, mutArr);
  for (const auto &c : s.cases) {
    scanExprEffects(c.test.get(), prog, effs, mutArr);
    for (const auto &st : c.body) scanStmtEffects(st, prog, effs, mutArr);
  }
  for (const auto &st : s.catchBody) scanStmtEffects(st, prog, effs, mutArr);
  for (const auto &st : s.finallyBody) scanStmtEffects(st, prog, effs, mutArr);
}

// Collect all local names referenced inside an expression/statement subtree (for last-use liveness).
void collectExprUses(const HirExpr *e, std::set<std::string> &uses) {
  if (!e) return;
  if (e->kind == "local" || e->kind == "env_var") {
    if (!e->name.empty()) uses.insert(e->name);
  }
  collectExprUses(e->left.get(), uses);
  collectExprUses(e->right.get(), uses);
  collectExprUses(e->cond.get(), uses);
  collectExprUses(e->thenExpr.get(), uses);
  collectExprUses(e->elseExpr.get(), uses);
  collectExprUses(e->receiver.get(), uses);
  for (const auto &a : e->args) collectExprUses(a.get(), uses);
  for (const auto &p : e->props) collectExprUses(p.value.get(), uses);
}

void collectStmtUses(const HirStmt &s, std::set<std::string> &uses) {
  collectExprUses(s.expr.get(), uses);
  if (s.init) collectStmtUses(*s.init, uses);
  collectExprUses(s.cond.get(), uses);
  collectExprUses(s.update.get(), uses);
  for (const auto &st : s.thenStmts) collectStmtUses(st, uses);
  for (const auto &st : s.elseStmts) collectStmtUses(st, uses);
  for (const auto &st : s.body) collectStmtUses(st, uses);
  for (const auto &c : s.cases) {
    collectExprUses(c.test.get(), uses);
    for (const auto &st : c.body) collectStmtUses(st, uses);
  }
  for (const auto &st : s.catchBody) collectStmtUses(st, uses);
  for (const auto &st : s.finallyBody) collectStmtUses(st, uses);
}

struct BorrowVerifier {
  const HirProgram &prog;
  const VerifiedEffects &effs;
  std::vector<HirDiagnostic> &diags;

  // spanVarName -> canonical root ownerVarName ("" means anonymous/parameter owner)
  std::map<std::string, std::string> spanOwners;
  // localVarName -> aliased localVarName (tracks `let alias = arr;` and reassignments!)
  std::map<std::string, std::string> varAliases;

  std::string rootOwner(llvm::StringRef name) const {
    if (name.empty()) return "";
    std::string cur = name.str();
    for (int hop = 0; hop < 32; ++hop) {
      auto it = varAliases.find(cur);
      if (it == varAliases.end() || it->second.empty() || it->second == cur) break;
      cur = it->second;
    }
    return cur;
  }

  static std::string unwrapLocalName(const HirExpr *e) {
    while (e) {
      if (e->kind == "local") return e->name;
      if ((e->kind == "cast" || e->kind == "non_null") && e->left) {
        e = e->left.get();
        continue;
      }
      break;
    }
    return "";
  }

  void checkExpr(const HirExpr *e, const std::set<std::string> &liveAfter) {
    if (!e) return;
    // 1. Disallow writing into a ReadSpan element.
    if (e->kind == "elem_set" && e->receiver && isReadSpanType(e->receiver->type)) {
      addDiag(diags, "r03-readspan-write", "r01-spans", "borrow",
              "cannot write through immutable ReadSpan", e->span);
    }
    // 2. Disallow escaping a span/view into a global, field, or array element.
    if (e->kind == "assign" && e->left && e->right && isNonEscapingViewType(e->right->type)) {
      if (e->left->kind == "global" || e->left->kind == "env_var") {
        addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                "non-escaping view cannot be assigned to global or captured closure variable", e->span);
      }
    }
    if ((e->kind == "prop_set" || e->kind == "elem_set") && e->right && isNonEscapingViewType(e->right->type)) {
      addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
              "non-escaping view cannot escape into object field or array element", e->span);
    }
    if (e->kind == "elem_set" && e->args.size() >= 2 && e->args[1] && isNonEscapingViewType(e->args[1]->type)) {
      addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
              "non-escaping view cannot escape into array element", e->span);
    }
    if (e->kind == "array_lit" || e->kind == "tuple_lit") {
      for (const auto &el : e->args) {
        if (el && isNonEscapingViewType(el->type)) {
          addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                  "non-escaping view cannot be stored in array or tuple literal", el->span);
        }
      }
    }
    if (e->kind == "object_lit" || e->kind == "obj_lit") {
      for (const auto &p : e->props) {
        if (p.value && isNonEscapingViewType(p.value->type)) {
          addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                  "non-escaping view cannot be stored in object literal", p.value->span);
        }
      }
      for (const auto &el : e->args) {
        if (el && isNonEscapingViewType(el->type)) {
          addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                  "non-escaping view cannot be stored in object literal", el->span);
        }
      }
    }
    if ((e->kind == "arr_op" && e->op == "push") ||
        (e->kind == "map_op" && e->op == "set") ||
        (e->kind == "set_op" && e->op == "add")) {
      for (const auto &a : e->args) {
        if (a && isNonEscapingViewType(a->type)) {
          addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                  "non-escaping view cannot escape into container via '" + e->op + "'", a->span);
        }
      }
    }
    // 3. Structural mutation of an array (or any local alias of it) while a span borrowing it is live!
    auto checkMutationOfOwner = [&](llvm::StringRef ownerName, const HirSpan &sp) {
      std::string mutRoot = rootOwner(ownerName);
      for (const auto &[spanVar, borrowedOwner] : spanOwners) {
        if (!liveAfter.count(spanVar)) continue;
        std::string borrowedRoot = rootOwner(borrowedOwner);
        if (borrowedRoot.empty() || mutRoot.empty() || borrowedRoot == mutRoot) {
          addDiag(diags, "r03-span-mut-conflict", "r01-spans", "borrow",
                  "cannot structurally mutate borrowed container '" + ownerName.str() +
                      "' while span '" + spanVar + "' is still live",
                  sp);
        }
      }
    };
    if (e->kind == "arr_op" && isStructurallyMutatingArrOp(e->op)) {
      std::string owner = unwrapLocalName(e->receiver.get());
      checkMutationOfOwner(owner, e->span);
    }
    if (e->kind == "prop_set" && e->name == "length" && e->receiver && isArrayType(e->receiver->type)) {
      std::string owner = unwrapLocalName(e->receiver.get());
      checkMutationOfOwner(owner, e->span);
    }
    // 4. Interprocedural mutation conflict on direct call: if callee structurally mutates arrays
    //    and receives a borrowed owner (or any alias of it).
    if (e->kind == "call" || e->kind == "method_call") {
      bool calleeMutates = false;
      auto it = effs.mutatesArrayStructByFn.find(e->target);
      if (it != effs.mutatesArrayStructByFn.end()) calleeMutates = it->second;
      if (calleeMutates) {
        for (const auto &a : e->args) {
          std::string argLocal = unwrapLocalName(a.get());
          if (!argLocal.empty() && a && isArrayType(a->type)) {
            checkMutationOfOwner(argLocal, e->span);
          }
        }
        std::string recvLocal = unwrapLocalName(e->receiver.get());
        if (!recvLocal.empty() && e->receiver && isArrayType(e->receiver->type)) {
          checkMutationOfOwner(recvLocal, e->span);
        }
      }
    }

    checkExpr(e->left.get(), liveAfter);
    checkExpr(e->right.get(), liveAfter);
    checkExpr(e->cond.get(), liveAfter);
    checkExpr(e->thenExpr.get(), liveAfter);
    checkExpr(e->elseExpr.get(), liveAfter);
    checkExpr(e->receiver.get(), liveAfter);
    for (const auto &a : e->args) checkExpr(a.get(), liveAfter);
    for (const auto &p : e->props) checkExpr(p.value.get(), liveAfter);

    // Track local alias & span reassignments (`alias = arr;`) after checking RHS.
    if (e->kind == "assign" && (e->op.empty() || e->op == "=") && e->left && e->left->kind == "local") {
      const std::string &lhsName = e->left->name;
      std::string rhsLocal = unwrapLocalName(e->right.get());
      if (e->right && (e->right->kind == "read_span" || e->right->kind == "mut_span")) {
        std::string rec = unwrapLocalName(e->right->receiver.get());
        spanOwners[lhsName] = rootOwner(rec);
        varAliases.erase(lhsName);
      } else if (e->right && (isSpanType(stripNullish(e->right->type)) || isByteViewType(stripNullish(e->right->type)))) {
        auto it = spanOwners.find(rhsLocal);
        spanOwners[lhsName] = (it != spanOwners.end()) ? it->second : "";
        varAliases.erase(lhsName);
      } else if (!rhsLocal.empty()) {
        std::string r = rootOwner(rhsLocal);
        if (r != lhsName) varAliases[lhsName] = r;
        else varAliases.erase(lhsName);
      } else {
        varAliases.erase(lhsName);
      }
    }
  }

  void checkStmtList(const std::vector<HirStmt> &stmts, const std::set<std::string> &liveAfterBlock) {
    // Compute backward liveness across statements in this block.
    std::vector<std::set<std::string>> liveAfter(stmts.size());
    std::set<std::string> cur = liveAfterBlock;
    for (size_t i = stmts.size(); i-- > 0;) {
      liveAfter[i] = cur;
      collectStmtUses(stmts[i], cur);
    }

    auto savedOwners = spanOwners;
    auto savedAliases = varAliases;
    for (size_t i = 0; i < stmts.size(); ++i) {
      const auto &s = stmts[i];
      const auto &after = liveAfter[i];
      if (s.kind == "var") {
        checkExpr(s.expr.get(), after);
        if (s.captured && (isNonEscapingViewType(s.type) ||
                           (s.expr && isNonEscapingViewType(s.expr->type)))) {
          addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                  "non-escaping view '" + s.name + "' cannot be captured by a closure", s.span);
        }
        if (s.expr && (s.expr->kind == "read_span" || s.expr->kind == "mut_span")) {
          std::string rec = unwrapLocalName(s.expr->receiver.get());
          spanOwners[s.name] = rootOwner(rec);
          varAliases.erase(s.name);
        } else if (isSpanType(stripNullish(s.type)) || isByteViewType(stripNullish(s.type))) {
          std::string owner;
          std::string rhsLocal = unwrapLocalName(s.expr.get());
          if (!rhsLocal.empty()) {
            auto it = spanOwners.find(rhsLocal);
            if (it != spanOwners.end()) owner = it->second;
          }
          spanOwners[s.name] = owner;
          varAliases.erase(s.name);
        } else {
          std::string rhsLocal = unwrapLocalName(s.expr.get());
          if (!s.name.empty() && !rhsLocal.empty()) {
            std::string r = rootOwner(rhsLocal);
            if (r != s.name) varAliases[s.name] = r;
            else varAliases.erase(s.name);
          } else if (!s.name.empty()) {
            varAliases.erase(s.name);
          }
        }
      } else if (s.kind == "return") {
        checkExpr(s.expr.get(), after);
        if (s.expr && isNonEscapingViewType(s.expr->type)) {
          addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                  "non-escaping view cannot be returned from function", s.span);
        }
      } else if (s.kind == "expr" || s.kind == "throw") {
        checkExpr(s.expr.get(), after);
        if (s.kind == "throw" && s.expr && isNonEscapingViewType(s.expr->type)) {
          addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                  "non-escaping view cannot be thrown", s.span);
        }
      } else if (s.kind == "if") {
        std::set<std::string> condLive = after;
        for (const auto &ts : s.thenStmts) collectStmtUses(ts, condLive);
        for (const auto &es : s.elseStmts) collectStmtUses(es, condLive);
        checkExpr(s.cond.get(), condLive);
        checkStmtList(s.thenStmts, after);
        checkStmtList(s.elseStmts, after);
      } else if (s.kind == "while" || s.kind == "do_while" || s.kind == "for" || s.kind == "for_of" ||
                 s.kind == "ecs_for_query") {
        std::set<std::string> loopLive = after;
        collectExprUses(s.cond.get(), loopLive);
        collectExprUses(s.update.get(), loopLive);
        for (const auto &bs : s.body) collectStmtUses(bs, loopLive);
        if (s.init) {
          std::vector<HirStmt> initWrap;
          // Evaluate init expression in outer live set.
          checkExpr(s.init->expr.get(), loopLive);
        }
        checkExpr(s.cond.get(), loopLive);
        checkStmtList(s.body, loopLive);
        checkExpr(s.update.get(), loopLive);
      } else if (s.kind == "switch") {
        checkExpr(s.expr.get(), after);
        for (const auto &c : s.cases) {
          checkExpr(c.test.get(), after);
          checkStmtList(c.body, after);
        }
      } else if (s.kind == "try") {
        std::set<std::string> tryLive = after;
        for (const auto &cs : s.catchBody) collectStmtUses(cs, tryLive);
        for (const auto &fs : s.finallyBody) collectStmtUses(fs, tryLive);
        checkStmtList(s.body, tryLive);
        std::set<std::string> catchLive = after;
        for (const auto &fs : s.finallyBody) collectStmtUses(fs, catchLive);
        checkStmtList(s.catchBody, catchLive);
        checkStmtList(s.finallyBody, after);
      } else if (s.kind == "block" || s.kind == "labeled" || s.kind == "scratch_scope") {
        checkStmtList(s.body, after);
      }
    }
    spanOwners = std::move(savedOwners);
    varAliases = std::move(savedAliases);
  }
};

constexpr const char *kWasm32VerifyDataLayout =
    "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20";

void initX86TargetsOnce() {
  cabi::ensureLlvmX86TargetsInitialized();
  cabi::ensureLlvmWebAssemblyTargetsInitialized();
  cabi::ensureLlvmAArch64TargetsInitialized();
}

std::string normalizeTriple(llvm::StringRef tripleOrTarget) {
  return cabi::normalizeAotTargetTriple(tripleOrTarget);
}

std::string targetDisplayName(llvm::StringRef triple) {
  if (triple.starts_with("wasm32")) return "wasm32-web";
  if (aot::isAArch64Triple(triple)) {
    if (triple.contains("android")) return "android-arm64";
    if (triple.contains("ios") && triple.contains("simulator")) return "ios-arm64-sim";
    if (triple.contains("ios")) return "ios-arm64";
    if (triple.contains("macosx") || triple.contains("darwin")) return "macos-arm64";
    if (triple.contains("musl")) return "linux-aarch64-musl";
    return "linux-aarch64-gnu";
  }
  if (triple.contains("linux")) return "linux-x86_64-gnu";
  return "windows-x86_64-msvc";
}

llvm::json::Value abiLayoutToJson(const AbiTypeLayout &t) {
  llvm::json::Array fieldsArr;
  for (const auto &f : t.fields) {
    fieldsArr.push_back(llvm::json::Object{
        {"name", f.name},
        {"type", f.type},
        {"offset", static_cast<int64_t>(f.offset)},
        {"size", static_cast<int64_t>(f.size)},
        {"align", static_cast<int64_t>(f.align)},
        {"readonly", f.readonly},
    });
  }
  llvm::json::Array padArr;
  for (const auto &p : t.padding) {
    padArr.push_back(llvm::json::Object{
        {"start", static_cast<int64_t>(p.start)},
        {"end", static_cast<int64_t>(p.end)},
    });
  }
  llvm::json::Object obj{
      {"id", t.id},
      {"name", t.name},
      {"kind", t.kind},
      {"byteSize", static_cast<int64_t>(t.byteSize)},
      {"align", static_cast<int64_t>(t.align)},
      {"stride", static_cast<int64_t>(t.stride)},
      {"isAbi", t.isAbi},
      {"fields", std::move(fieldsArr)},
      {"padding", std::move(padArr)},
      {"layoutHash", t.layoutHash},
  };
  if (t.kind == "tagged_union") {
    obj["payloadOffset"] = static_cast<int64_t>(t.payloadOffset);
    obj["payloadSize"] = static_cast<int64_t>(t.payloadSize);
    obj["payloadAlign"] = static_cast<int64_t>(t.payloadAlign);
    obj["tagType"] = t.tagType;
  }
  if (!t.underlyingType.empty()) obj["underlyingType"] = t.underlyingType;
  if (!t.elementType.empty()) obj["elementType"] = t.elementType;
  return obj;
}

llvm::json::Value targetReportToJson(const AbiTargetReport &r) {
  llvm::json::Array typesArr;
  for (const auto &t : r.types) typesArr.push_back(abiLayoutToJson(t));
  return llvm::json::Object{
      {"target", r.target},
      {"triple", r.triple},
      {"llvmDataLayout", r.llvmDataLayout},
      {"pointerBits", static_cast<int64_t>(r.pointerBits)},
      {"types", std::move(typesArr)},
      {"abiHash", r.abiHash},
  };
}

llvm::Type *mapScalarToLlvmType(llvm::StringRef name, llvm::LLVMContext &ctx, const llvm::DataLayout &dl) {
  if (name == "bool" || name == "boolean" || name == "i8" || name == "u8") return llvm::Type::getInt8Ty(ctx);
  if (name == "i16" || name == "u16") return llvm::Type::getInt16Ty(ctx);
  if (name == "i32" || name == "u32") return llvm::Type::getInt32Ty(ctx);
  if (name == "i64" || name == "u64") return llvm::Type::getInt64Ty(ctx);
  if (name == "isize" || name == "usize") return dl.getIntPtrType(ctx, 0);
  if (name == "f16") return llvm::Type::getHalfTy(ctx);
  if (name == "f32") return llvm::Type::getFloatTy(ctx);
  if (name == "f64" || name == "number") return llvm::Type::getDoubleTy(ctx);
  if (name == "v128") return llvm::FixedVectorType::get(llvm::Type::getInt32Ty(ctx), 4);
  if (name == "void") return llvm::Type::getVoidTy(ctx);
  return nullptr;
}

} // namespace

bool verifyUnifiedHir(const HirProgram &prog, VerifiedEffects &outEffects,
                      std::vector<HirDiagnostic> &diags) {
  outEffects = VerifiedEffects{};

  // 1. Seed direct effects and structural array mutations per function.
  for (const auto &fn : prog.functions) {
    auto &eff = outEffects.transitiveEffectsByFn[fn.id];
    for (const auto &e : fn.effects) eff.insert(e);
    // Form A managed coroutine factories allocate a GC-managed frame carrying managed refs.
    if (fn.isCoroutine() && !(fn.fnMeta && fn.fnMeta->isValueCoroutine)) {
      eff.insert("alloc");
      eff.insert("managed_ref");
    }
    bool mutArr = false;
    for (const auto &st : fn.body) scanStmtEffects(st, prog, eff, mutArr);
    outEffects.mutatesArrayStructByFn[fn.id] = mutArr;
  }

  // 2. Fixed-point interprocedural effect propagation along `directCalls`.
  bool changed = true;
  while (changed) {
    changed = false;
    for (const auto &fn : prog.functions) {
      auto &callerEff = outEffects.transitiveEffectsByFn[fn.id];
      bool &callerMut = outEffects.mutatesArrayStructByFn[fn.id];
      for (const auto &calleeId : fn.directCalls) {
        if (calleeId.rfind("extern:", 0) == 0 &&
            calleeId.rfind("extern:__tsfg_p4_", 0) != 0) {
          if (callerEff.insert("host_call").second) changed = true;
          if (callerEff.insert("host_io").second) changed = true;
        }
        auto it = outEffects.transitiveEffectsByFn.find(calleeId);
        if (it != outEffects.transitiveEffectsByFn.end()) {
          for (const auto &e : it->second) {
            if (callerEff.insert(e).second) changed = true;
          }
        }
        auto mit = outEffects.mutatesArrayStructByFn.find(calleeId);
        if (mit != outEffects.mutatesArrayStructByFn.end() && mit->second && !callerMut) {
          callerMut = true;
          changed = true;
        }
      }
    }
  }

  // 3. Per-function borrow/escape/stability verification & kernel/ECS/ABI verification.
  for (const auto &fn : prog.functions) {
    // Reject captured spans in params or closure captures.
    for (const auto &p : fn.params) {
      if (p.captured && isNonEscapingViewType(p.type)) {
        addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                "non-escaping view parameter '" + p.name + "' cannot be captured", p.span);
      }
    }
    for (const auto &c : fn.captures) {
      if (isNonEscapingViewType(c.type)) {
        addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
                "closure cannot capture non-escaping view '" + c.name + "'", fn.span);
      }
    }
    if (isNonEscapingViewType(fn.returnType)) {
      addDiag(diags, "r03-span-escape", "r01-spans", "borrow",
              "function '" + fn.name + "' cannot return non-escaping view type '" + fn.returnType + "'",
              fn.span);
    }

    BorrowVerifier bv{prog, outEffects, diags};
    for (const auto &p : fn.params) {
      if (isSpanType(p.type) || isStringViewType(p.type)) {
        bv.spanOwners[p.name] = "";
      }
    }
    bv.checkStmtList(fn.body, {});

    // @gpu_kernel verification (E6 v2 + P4-4A v3 Bindless/BDA/PushConstants/WebGPU)
    if (fn.kind == "gpu_kernel" || fn.gpuKernel.has_value()) {
      verifyGpuKernelV2(prog, fn, outEffects.transitiveEffectsByFn[fn.id], diags);
      verifyGpuKernelV3(prog, fn, /*wantWgslTarget=*/false, diags);
    } else {
      verifyNonGpuFunctionForGpuIntrinsics(fn, diags);
    }

    // @no_host_io marker enforcement
    for (const auto &marker : fn.markers) {
      if (marker == "no_host_io") {
        const auto &eff = outEffects.transitiveEffectsByFn[fn.id];
        if (eff.count("host_call") || eff.count("host_io")) {
          addDiag(diags, "r03-effect-no-host-io", "r03-effects", "semantic",
                  "@no_host_io function '" + fn.name + "' forbids host call / host I/O", fn.span);
        }
        break;
      }
    }

    // @system ECS verification
    if (fn.kind == "ecs_system" || fn.ecsSystem.has_value()) {
      const auto &eff = outEffects.transitiveEffectsByFn[fn.id];
      for (llvm::StringRef forbidden : {"alloc", "throw", "async", "host_call"}) {
        if (eff.count(forbidden.str())) {
          addDiag(diags, "r10-ecs-illegal-effect", "r10-ecs", "semantic",
                  "@system '" + fn.name + "' forbids kernel effect '" + forbidden.str() + "'", fn.span);
        }
      }
      if (fn.ecsSystem.has_value()) {
        std::map<std::string, std::string> seenAccess;
        for (const auto &acc : fn.ecsSystem->accesses) {
          std::string key = acc.componentId.empty() ? acc.component : acc.componentId;
          auto it = seenAccess.find(key);
          if (it != seenAccess.end() && (it->second == "write" || acc.access == "write")) {
            addDiag(diags, "r10-ecs-access-conflict", "r10-ecs", "semantic",
                    "@system '" + fn.name + "' has conflicting Read/Write access on component '" + acc.component + "'",
                    fn.span);
          }
          seenAccess[key] = acc.access;
        }
      }
    }
    verifyEcsV2Function(fn, prog, diags);

    // @abi function boundary safety
    if (fn.isAbi) {
      std::set<std::string> visiting;
      std::string reason;
      if (!isAbiSafeType(fn.returnType, prog, visiting, reason)) {
        addDiag(diags, "r04-abi-forbidden-type", "r04-abi", "abi",
                "@abi function '" + fn.name + "' return type invalid: " + reason, fn.span);
      }
      for (const auto &p : fn.params) {
        visiting.clear();
        if (!isAbiSafeType(p.type, prog, visiting, reason)) {
          addDiag(diags, "r04-abi-forbidden-type", "r04-abi", "abi",
                  "@abi function '" + fn.name + "' parameter '" + p.name + "' invalid: " + reason, p.span);
        }
      }
    }
  }

  // 4. @abi type safety verification
  for (const auto &td : prog.types) {
    if (!td.isAbi) continue;
    std::string typeKey = !td.id.empty() ? td.id : td.name;
    if (typeKey.empty()) {
      addDiag(diags, "r04-abi-invalid-type", "r04-abi", "abi",
              "@abi type declaration is missing both id and name", td.span);
      continue;
    }
    std::set<std::string> visiting;
    std::string reason;
    if (!isAbiSafeType(typeKey, prog, visiting, reason)) {
      addDiag(diags, "r04-abi-forbidden-type", "r04-abi", "abi",
              "@abi type '" + td.name + "' is not ABI-safe: " + reason, td.span);
    }
  }

  verifyScratchVecProgram(prog, diags);
  return diags.empty();
}

std::string getTargetDataLayoutString(llvm::StringRef tripleStr) {
  initX86TargetsOnce();
  std::string norm = normalizeTriple(tripleStr);
  llvm::Triple triple(norm);
  std::string err;
  const auto *target = llvm::TargetRegistry::lookupTarget(triple, err);
  if (aot::isWasm32Triple(norm)) {
    if (target) {
      llvm::TargetOptions opts;
      std::unique_ptr<llvm::TargetMachine> tm(target->createTargetMachine(
          triple, "mvp",
          "+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,-relaxed-simd,-reference-types",
          opts, llvm::Reloc::Static, std::nullopt, llvm::CodeGenOptLevel::None));
      if (tm) return tm->createDataLayout().getStringRepresentation();
    }
    return kWasm32VerifyDataLayout;
  }
  if (aot::isAArch64Triple(norm)) {
    if (target) {
      llvm::TargetOptions opts;
      opts.AllowFPOpFusion = llvm::FPOpFusion::Strict;
      std::unique_ptr<llvm::TargetMachine> tm(target->createTargetMachine(
          triple, aot::kIsaCpuAArch64, aot::kIsaFeaturesAArch64, opts,
          llvm::Reloc::PIC_, llvm::CodeModel::Small, llvm::CodeGenOptLevel::None));
      if (tm) return tm->createDataLayout().getStringRepresentation();
    }
    return aot::isMachOTriple(norm) ? aot::kAArch64MachODataLayout : aot::kAArch64ElfDataLayout;
  }
  if (target) {
    llvm::TargetOptions opts;
    std::unique_ptr<llvm::TargetMachine> tm(target->createTargetMachine(
        triple, "x86-64-v2", "-avx,-avx2,-avx512f,-fma", opts,
        llvm::Reloc::PIC_, llvm::CodeModel::Small, llvm::CodeGenOptLevel::None));
    if (tm) return tm->createDataLayout().getStringRepresentation();
  }
  if (norm.find("linux") != std::string::npos) {
    return "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128";
  }
  return "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128";
}

bool computeHirAbiReport(const HirProgram &prog, llvm::StringRef tripleIn,
                         AbiTargetReport &outReport, std::string &errorOut) {
  std::string triple = normalizeTriple(tripleIn);
  std::string dlStr = getTargetDataLayoutString(triple);
  llvm::LLVMContext ctx;
  llvm::DataLayout dl(dlStr);

  outReport = AbiTargetReport{};
  outReport.target = targetDisplayName(triple);
  outReport.triple = triple;
  outReport.llvmDataLayout = dlStr;
  outReport.pointerBits = dl.getPointerSizeInBits(0);

  std::map<std::string, llvm::Type *> llvmTypeCache;
  std::set<std::string> visiting;

  std::function<llvm::Type *(llvm::StringRef)> resolveLlvmType =
      [&](llvm::StringRef typeName) -> llvm::Type * {
    llvm::StringRef t = typeName.trim();
    if (t.empty()) return nullptr;
    if (auto *s = mapScalarToLlvmType(t, ctx, dl)) return s;
    if (auto *vt = mapVecMathToLlvmType(t, ctx)) return vt;
    if (isHandleType(t)) {
      auto *i32 = llvm::Type::getInt32Ty(ctx);
      return llvm::StructType::get(ctx, {i32, i32}, false);
    }
    if (isReadSpanType(t) || isMutSpanType(t) || isStringViewType(t)) {
      auto *ptrTy = llvm::PointerType::get(ctx, 0);
      auto *usizeTy = dl.getIntPtrType(ctx, 0);
      return llvm::StructType::get(ctx, {ptrTy, usizeTy}, false);
    }
    if (isFunctionType(t)) return llvm::PointerType::get(ctx, 0);

    const auto *td = prog.findType(t);
    if (!td) return nullptr;
    std::string cacheKey = !td->id.empty() ? td->id : td->name;
    if (cacheKey.empty()) {
      errorOut = "[r04-abi-invalid-type] ABI type missing both id and name";
      return nullptr;
    }
    auto it = llvmTypeCache.find(cacheKey);
    if (it != llvmTypeCache.end()) return it->second;
    if (visiting.count(cacheKey)) {
      errorOut = "[r04-abi-recursive-type] recursive layout cycle through " + td->name;
      return nullptr;
    }
    visiting.insert(cacheKey);
    std::vector<llvm::Type *> fieldTys;
    fieldTys.reserve(td->fields.size());
    for (const auto &f : td->fields) {
      llvm::Type *ft = resolveLlvmType(f.type);
      if (!ft || ft->isVoidTy()) {
        visiting.erase(cacheKey);
        errorOut = "[r04-abi-forbidden-field] " + td->name + "." + f.name + " has non-ABI type '" + f.type + "'";
        return nullptr;
      }
      fieldTys.push_back(ft);
    }
    visiting.erase(cacheKey);
    // C/Zig/LLVM ABI layout: empty struct occupies 0 bytes in LLVM, ensure canonical layout.
    llvm::StructType *st = llvm::StructType::get(ctx, fieldTys, /*isPacked=*/false);
    llvmTypeCache[cacheKey] = st;
    return st;
  };

  for (const auto &td : prog.types) {
    if (!td.isAbi && td.kind != "value" && td.kind != "component") continue;
    std::string typeKey = !td.id.empty() ? td.id : td.name;
    if (typeKey.empty()) {
      if (td.isAbi) {
        errorOut = "[r04-abi-invalid-type] @abi type declaration is missing both id and name";
        return false;
      }
      continue;
    }
    // Skip non-ABI @value/@component if any field is non-ABI (only enforce strict failure on @abi).
    std::set<std::string> checkVis;
    std::string reason;
    if (!isAbiSafeType(typeKey, prog, checkVis, reason)) {
      if (td.isAbi) {
        errorOut = "[r04-abi-forbidden-type] " + td.name + ": " + reason;
        return false;
      }
      continue;
    }

    llvm::Type *ty = resolveLlvmType(typeKey);
    if (!ty) {
      if (errorOut.empty()) errorOut = "[r04-abi-invalid-type] failed to resolve LLVM layout for '" + typeKey + "'";
      return false;
    }
    auto *st = llvm::dyn_cast<llvm::StructType>(ty);
    if (!st) {
      errorOut = "[r04-abi-invalid-type] expected aggregate struct layout for '" + typeKey + "'";
      return false;
    }
    const llvm::StructLayout *sl = dl.getStructLayout(st);

    AbiTypeLayout layout;
    layout.id = td.id;
    layout.name = td.name;
    layout.kind = td.kind;
    layout.isAbi = td.isAbi;
    layout.byteSize = sl->getSizeInBytes();
    layout.align = sl->getAlignment().value();
    layout.stride = layout.byteSize;

    uint64_t prevEnd = 0;
    for (unsigned i = 0; i < td.fields.size(); ++i) {
      const auto &hf = td.fields[i];
      llvm::Type *ft = st->getElementType(i);
      uint64_t off = sl->getElementOffset(i);
      uint64_t sz = dl.getTypeAllocSize(ft).getFixedValue();
      uint64_t al = dl.getABITypeAlign(ft).value();
      if (off > prevEnd) layout.padding.push_back({prevEnd, off});
      layout.fields.push_back({hf.name, hf.type, off, sz, al, hf.readonly});
      prevEnd = off + sz;
    }
    if (layout.byteSize > prevEnd) layout.padding.push_back({prevEnd, layout.byteSize});

    llvm::json::Value hashBasis = llvm::json::Object{
        {"name", layout.name},
        {"kind", layout.kind},
        {"triple", triple},
        {"byteSize", static_cast<int64_t>(layout.byteSize)},
        {"align", static_cast<int64_t>(layout.align)},
        {"fields", [&]() {
           llvm::json::Array fa;
           for (const auto &f : layout.fields) {
             fa.push_back(llvm::json::Object{{"name", f.name}, {"type", f.type}, {"offset", static_cast<int64_t>(f.offset)}});
           }
           return fa;
         }()},
    };
    layout.layoutHash = sha256Prefixed(canonicalJson(hashBasis));
    outReport.types.push_back(std::move(layout));
  }

  std::sort(outReport.types.begin(), outReport.types.end(),
            [](const AbiTypeLayout &a, const AbiTypeLayout &b) { return a.name < b.name; });

  llvm::json::Array typeHashes;
  for (const auto &t : outReport.types) typeHashes.push_back(t.layoutHash);
  outReport.abiHash = sha256Prefixed(canonicalJson(llvm::json::Object{
      {"triple", outReport.triple},
      {"llvmDataLayout", outReport.llvmDataLayout},
      {"types", std::move(typeHashes)},
  }));
  return true;
}

bool emitHirAbiJson(const HirProgram &prog, llvm::StringRef primaryTriple,
                    llvm::json::Value &outJson, std::string &errorOut) {
  AbiTargetReport winReport, linuxReport, wasmReport;
  AbiTargetReport linuxArm64Report, macosArm64Report, androidArm64Report;
  AbiTargetReport iosArm64Report, iosArm64SimReport;
  if (!computeHirAbiReport(prog, "x86_64-pc-windows-msvc", winReport, errorOut)) return false;
  if (!computeHirAbiReport(prog, "x86_64-unknown-linux-gnu", linuxReport, errorOut)) return false;
  if (!computeHirAbiReport(prog, "wasm32-unknown-unknown", wasmReport, errorOut)) return false;
  if (!computeHirAbiReport(prog, "aarch64-unknown-linux-gnu", linuxArm64Report, errorOut)) return false;
  if (!computeHirAbiReport(prog, "aarch64-apple-macosx13.0.0", macosArm64Report, errorOut)) return false;
  if (!computeHirAbiReport(prog, "aarch64-linux-android24", androidArm64Report, errorOut)) return false;
  if (!computeHirAbiReport(prog, "aarch64-apple-ios16.0", iosArm64Report, errorOut)) return false;
  if (!computeHirAbiReport(prog, "aarch64-apple-ios16.0-simulator", iosArm64SimReport, errorOut)) return false;

  std::string normPrimary = normalizeTriple(primaryTriple);
  AbiTargetReport customPrimary;
  const AbiTargetReport *primaryPtr = nullptr;
  if (normPrimary == "x86_64-pc-windows-msvc") primaryPtr = &winReport;
  else if (normPrimary == "x86_64-unknown-linux-gnu") primaryPtr = &linuxReport;
  else if (normPrimary == "wasm32-unknown-unknown") primaryPtr = &wasmReport;
  else if (normPrimary == "aarch64-unknown-linux-gnu") primaryPtr = &linuxArm64Report;
  else if (normPrimary == "aarch64-apple-macosx13.0.0") primaryPtr = &macosArm64Report;
  else if (normPrimary == "aarch64-linux-android24") primaryPtr = &androidArm64Report;
  else if (normPrimary == "aarch64-apple-ios16.0") primaryPtr = &iosArm64Report;
  else if (normPrimary == "aarch64-apple-ios16.0-simulator") primaryPtr = &iosArm64SimReport;
  else {
    if (!computeHirAbiReport(prog, normPrimary, customPrimary, errorOut)) return false;
    primaryPtr = &customPrimary;
  }
  const AbiTargetReport &primary = *primaryPtr;

  llvm::json::Array primaryTypes;
  for (const auto &t : primary.types) primaryTypes.push_back(abiLayoutToJson(t));

  llvm::json::Object targetsObj{
      {"x86_64-pc-windows-msvc", targetReportToJson(winReport)},
      {"x86_64-unknown-linux-gnu", targetReportToJson(linuxReport)},
      {"wasm32-unknown-unknown", targetReportToJson(wasmReport)},
      {"aarch64-unknown-linux-gnu", targetReportToJson(linuxArm64Report)},
      {"aarch64-apple-macosx13.0.0", targetReportToJson(macosArm64Report)},
      {"aarch64-linux-android24", targetReportToJson(androidArm64Report)},
      {"aarch64-apple-ios16.0", targetReportToJson(iosArm64Report)},
      {"aarch64-apple-ios16.0-simulator", targetReportToJson(iosArm64SimReport)},
  };
  if (primaryPtr == &customPrimary) {
    targetsObj[normPrimary] = targetReportToJson(customPrimary);
  }

  outJson = llvm::json::Object{
      {"family", "tsfg.unified-abi-layout"},
      {"version", 1},
      {"source", "llvm-datalayout"},
      {"target", primary.target},
      {"triple", primary.triple},
      {"llvmDataLayout", primary.llvmDataLayout},
      {"pointerBits", static_cast<int64_t>(primary.pointerBits)},
      {"abiHash", primary.abiHash},
      {"types", std::move(primaryTypes)},
      {"targets", std::move(targetsObj)},
  };
  return true;
}

bool computeAbiSpecJson(const llvm::json::Object &req, llvm::json::Value &outJson,
                        std::string &errorOut) {
  std::string triple = "x86_64-pc-windows-msvc";
  if (auto t = req.getString("triple")) triple = normalizeTriple(*t);
  std::string dlStr = getTargetDataLayoutString(triple);
  if (auto customDl = req.getString("llvmDataLayout"); customDl && !customDl->empty()) {
    dlStr = customDl->str();
  }

  llvm::LLVMContext ctx;
  llvm::DataLayout dl(dlStr);

  const auto *typesArr = req.getArray("types");
  if (!typesArr) {
    errorOut = "[r04-abi-spec] missing 'types' array";
    return false;
  }

  static const std::set<std::string> forbiddenKinds = {
      "any", "bare_gc_ref", "closure_env", "js_object", "managed_string", "unspecialized_generic"};
  static const std::set<std::string> enumBackings = {
      "i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64"};

  std::map<std::string, const llvm::json::Object *> specByName;
  for (const auto &v : *typesArr) {
    const auto *obj = v.getAsObject();
    if (!obj) continue;
    std::string name = obj->getString("name").value_or("").str();
    std::string kind = obj->getString("kind").value_or("").str();
    if (name.empty()) {
      errorOut = "r04-abi-invalid-type: ABI type specification missing non-empty name";
      return false;
    }
    if (forbiddenKinds.count(kind)) {
      errorOut = "r04-abi-forbidden-type: " + name + " (" + kind + ") is not ABI-safe";
      return false;
    }
    if (specByName.count(name)) {
      errorOut = "r04-abi-duplicate-type: " + name;
      return false;
    }
    specByName[name] = obj;
  }

  std::map<std::string, AbiTypeLayout> resolved;
  std::map<std::string, llvm::Type *> llvmTypes;
  std::set<std::string> visiting;

  // Seed canonical scalars directly from real LLVM DataLayout!
  for (llvm::StringRef sc : {"void", "bool", "i8", "u8", "i16", "u16", "i32", "u32",
                             "i64", "u64", "isize", "usize", "f16", "f32", "f64", "v128"}) {
    AbiTypeLayout l;
    l.name = sc.str();
    l.kind = "scalar";
    l.isAbi = true;
    llvm::Type *lt = mapScalarToLlvmType(sc, ctx, dl);
    llvmTypes[l.name] = lt;
    if (sc == "void") {
      l.byteSize = 0;
      l.align = 1;
      l.stride = 0;
    } else {
      l.byteSize = dl.getTypeAllocSize(lt).getFixedValue();
      l.align = dl.getABITypeAlign(lt).value();
      l.stride = l.byteSize;
    }
    resolved[l.name] = std::move(l);
  }

  std::function<bool(const std::string &)> resolveOne = [&](const std::string &name) -> bool {
    if (resolved.count(name)) return true;
    auto sit = specByName.find(name);
    if (sit == specByName.end()) {
      errorOut = "r04-abi-unknown-type: " + name;
      return false;
    }
    if (visiting.count(name)) {
      errorOut = "r04-abi-recursive-type: cycle through " + name;
      return false;
    }
    visiting.insert(name);
    const auto *spec = sit->second;
    std::string kind = spec->getString("kind").value_or("").str();

    AbiTypeLayout rec;
    rec.name = name;
    rec.kind = kind;
    rec.isAbi = true;

    if (kind == "enum") {
      std::string backing = spec->getString("underlyingType").value_or("").str();
      if (!enumBackings.count(backing)) {
        errorOut = "r04-abi-enum-backing: invalid underlying type " + backing + " for " + name;
        return false;
      }
      const auto *vars = spec->getArray("variants");
      if (!vars || vars->empty()) {
        errorOut = "r04-abi-enum-empty: " + name + " requires at least one variant";
        return false;
      }
      if (!resolveOne(backing)) return false;
      const auto &b = resolved[backing];
      rec.byteSize = b.byteSize;
      rec.align = b.align;
      rec.stride = b.stride;
      rec.underlyingType = backing;
      llvmTypes[name] = llvmTypes[backing];
    } else if (kind == "handle") {
      auto *i32 = llvm::Type::getInt32Ty(ctx);
      auto *st = llvm::StructType::get(ctx, {i32, i32}, false);
      const auto *sl = dl.getStructLayout(st);
      rec.byteSize = sl->getSizeInBytes();
      rec.align = sl->getAlignment().value();
      rec.stride = rec.byteSize;
      rec.fields.push_back({"index", "u32", sl->getElementOffset(0), 4, 4, false});
      rec.fields.push_back({"generation", "u32", sl->getElementOffset(1), 4, 4, false});
      llvmTypes[name] = st;
    } else if (kind == "span" || kind == "read_span" || kind == "string_view") {
      if (kind != "string_view") {
        std::string elem = spec->getString("elementType").value_or("").str();
        if (!resolveOne(elem)) return false;
        rec.elementType = elem;
      }
      auto *ptrTy = llvm::PointerType::get(ctx, 0);
      auto *usizeTy = dl.getIntPtrType(ctx, 0);
      auto *st = llvm::StructType::get(ctx, {ptrTy, usizeTy}, false);
      const auto *sl = dl.getStructLayout(st);
      uint64_t ptrSz = dl.getTypeAllocSize(ptrTy).getFixedValue();
      uint64_t ptrAl = dl.getABITypeAlign(ptrTy).value();
      rec.byteSize = sl->getSizeInBytes();
      rec.align = sl->getAlignment().value();
      rec.stride = rec.byteSize;
      rec.fields.push_back({"ptr", "usize", sl->getElementOffset(0), ptrSz, ptrAl, kind != "span"});
      rec.fields.push_back({"len", "usize", sl->getElementOffset(1), ptrSz, ptrAl, true});
      llvmTypes[name] = st;
    } else if (kind == "fn_ptr") {
      std::string retT = spec->getString("returnType").value_or("void").str();
      if (!resolveOne(retT)) return false;
      if (const auto *ps = spec->getArray("paramTypes")) {
        for (const auto &pv : *ps) {
          if (auto s = pv.getAsString(); s && !resolveOne(s->str())) return false;
        }
      }
      auto *ptrTy = llvm::PointerType::get(ctx, 0);
      rec.byteSize = dl.getTypeAllocSize(ptrTy).getFixedValue();
      rec.align = dl.getABITypeAlign(ptrTy).value();
      rec.stride = rec.byteSize;
      llvmTypes[name] = ptrTy;
    } else if (kind == "function_entry") {
      auto *intPtrTy = dl.getIntPtrType(ctx, 0);
      rec.byteSize = dl.getTypeAllocSize(intPtrTy).getFixedValue();
      rec.align = dl.getABITypeAlign(intPtrTy).value();
      rec.stride = rec.byteSize;
      llvmTypes[name] = intPtrTy;
    } else if (kind == "struct") {
      const auto *fieldsArr = spec->getArray("fields");
      std::vector<llvm::Type *> fieldLlvmTypes;
      std::vector<std::tuple<std::string, std::string, bool>> fieldMeta;
      std::set<std::string> seen;
      if (fieldsArr) {
        for (const auto &fv : *fieldsArr) {
          const auto *fo = fv.getAsObject();
          if (!fo) continue;
          std::string fn = fo->getString("name").value_or("").str();
          std::string ft = fo->getString("type").value_or("").str();
          bool ro = fo->getBoolean("readonly").value_or(false);
          if (!seen.insert(fn).second) {
            errorOut = "r04-abi-duplicate-field: " + name + "." + fn;
            return false;
          }
          if (forbiddenKinds.count(ft)) {
            errorOut = "r04-abi-forbidden-field: " + name + "." + fn + " has forbidden type " + ft;
            return false;
          }
          if (!resolveOne(ft)) return false;
          if (resolved[ft].byteSize == 0) {
            errorOut = "r04-abi-zero-sized-field: " + name + "." + fn;
            return false;
          }
          fieldLlvmTypes.push_back(llvmTypes[ft]);
          fieldMeta.emplace_back(fn, ft, ro);
        }
      }
      auto *st = llvm::StructType::get(ctx, fieldLlvmTypes, /*isPacked=*/false);
      const auto *sl = dl.getStructLayout(st);
      rec.byteSize = sl->getSizeInBytes();
      rec.align = sl->getAlignment().value();
      rec.stride = rec.byteSize;
      if (rec.byteSize > 65536) {
        errorOut = "r04-abi-type-limit: " + name + " exceeds 65536 bytes";
        return false;
      }
      uint64_t prevEnd = 0;
      for (unsigned i = 0; i < fieldMeta.size(); ++i) {
        const auto &[fn, ft, ro] = fieldMeta[i];
        uint64_t off = sl->getElementOffset(i);
        uint64_t sz = resolved[ft].byteSize;
        uint64_t al = resolved[ft].align;
        if (off > prevEnd) rec.padding.push_back({prevEnd, off});
        rec.fields.push_back({fn, ft, off, sz, al, ro});
        prevEnd = off + sz;
      }
      if (rec.byteSize > prevEnd) rec.padding.push_back({prevEnd, rec.byteSize});
      llvmTypes[name] = st;
    } else if (kind == "tagged_union") {
      std::string tagT = spec->getString("tagType").value_or("u8").str();
      if (!enumBackings.count(tagT)) {
        errorOut = "r04-abi-union-tag: invalid tagType " + tagT + " for " + name;
        return false;
      }
      if (!resolveOne(tagT)) return false;
      const auto *vars = spec->getArray("variants");
      if (!vars || vars->empty()) {
        errorOut = "r04-abi-union-empty: " + name + " requires variants";
        return false;
      }
      uint64_t maxPayloadSize = 0;
      uint64_t maxPayloadAlign = 1;
      llvm::Type *alignCarrier = llvm::Type::getInt8Ty(ctx);
      for (const auto &vv : *vars) {
        const auto *vo = vv.getAsObject();
        if (!vo) continue;
        std::string vt = vo->getString("type").value_or("").str();
        if (!resolveOne(vt)) return false;
        if (resolved[vt].byteSize > maxPayloadSize) maxPayloadSize = resolved[vt].byteSize;
        if (resolved[vt].align > maxPayloadAlign) {
          maxPayloadAlign = resolved[vt].align;
          alignCarrier = llvmTypes[vt];
        }
      }
      // Build LLVM StructType { tagTy, payloadUnion } with exact DataLayout alignment!
      uint64_t carrierSize = dl.getTypeAllocSize(alignCarrier).getFixedValue();
      llvm::Type *payloadTy = alignCarrier;
      if (maxPayloadSize > carrierSize) {
        uint64_t extra = maxPayloadSize - carrierSize;
        payloadTy = llvm::StructType::get(
            ctx, {alignCarrier, llvm::ArrayType::get(llvm::Type::getInt8Ty(ctx), extra)}, false);
      }
      auto *unionStruct = llvm::StructType::get(ctx, {llvmTypes[tagT], payloadTy}, false);
      const auto *sl = dl.getStructLayout(unionStruct);
      rec.byteSize = sl->getSizeInBytes();
      rec.align = sl->getAlignment().value();
      rec.stride = rec.byteSize;
      rec.tagType = tagT;
      rec.payloadOffset = sl->getElementOffset(1);
      rec.payloadSize = maxPayloadSize;
      rec.payloadAlign = maxPayloadAlign;
      uint64_t tagSz = resolved[tagT].byteSize;
      if (rec.payloadOffset > tagSz) rec.padding.push_back({tagSz, rec.payloadOffset});
      if (rec.byteSize > rec.payloadOffset + maxPayloadSize) {
        rec.padding.push_back({rec.payloadOffset + maxPayloadSize, rec.byteSize});
      }
      rec.fields.push_back({"tag", tagT, 0, tagSz, resolved[tagT].align, false});
      rec.fields.push_back({"payload", "opaque_" + std::to_string(maxPayloadSize) + "B_a" +
                                           std::to_string(maxPayloadAlign),
                            rec.payloadOffset, maxPayloadSize, maxPayloadAlign, false});
      llvmTypes[name] = unionStruct;
    } else {
      errorOut = "r04-abi-unknown-kind: " + kind;
      return false;
    }

    visiting.erase(name);
    resolved[name] = std::move(rec);
    return true;
  };

  for (const auto &kv : specByName) {
    if (!resolveOne(kv.first)) return false;
  }

  llvm::json::Array outTypes;
  for (const auto &kv : resolved) outTypes.push_back(abiLayoutToJson(kv.second));

  outJson = llvm::json::Object{
      {"family", "tsfg.abi-layout-response"},
      {"version", 1},
      {"source", "llvm-datalayout"},
      {"triple", triple},
      {"llvmDataLayout", dlStr},
      {"pointerBits", static_cast<int64_t>(dl.getPointerSizeInBits(0))},
      {"types", std::move(outTypes)},
  };
  return true;
}

} // namespace tsfg::unified
