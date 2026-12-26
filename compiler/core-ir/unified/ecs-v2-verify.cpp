// SPDX-License-Identifier: MIT
#include "unified/ecs-v2-verify.h"
#include <set>

namespace tsfg::unified {

namespace {

void addEcsDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code, llvm::StringRef ruleId,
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

bool isCmdVarExpr(const HirExpr *e, const std::set<std::string> &cmdVars) {
  if (!e) return false;
  if ((e->kind == "local" || e->kind == "env_var") && cmdVars.count(e->name)) return true;
  if (e->kind == "cast" || e->kind == "convert" || e->kind == "non_null") {
    return isCmdVarExpr(e->left.get(), cmdVars);
  }
  if (e->kind == "ternary") {
    return isCmdVarExpr(e->thenExpr.get(), cmdVars) || isCmdVarExpr(e->elseExpr.get(), cmdVars);
  }
  return false;
}

std::string cmdVarExprName(const HirExpr *e, const std::set<std::string> &cmdVars) {
  if (!e) return "<cmds>";
  if ((e->kind == "local" || e->kind == "env_var") && cmdVars.count(e->name)) return e->name;
  if (e->kind == "cast" || e->kind == "convert" || e->kind == "non_null") {
    return cmdVarExprName(e->left.get(), cmdVars);
  }
  return "<cmds>";
}

void inspectCmdExpr(const HirExpr *e, const std::set<std::string> &cmdVars,
                    const HirFunction &fn, std::vector<HirDiagnostic> &diags) {
  if (!e) return;
  if (e->kind == "ecs_cmd") {
    for (const auto &a : e->args) inspectCmdExpr(a.get(), cmdVars, fn, diags);
    return;
  }
  if (isCmdVarExpr(e, cmdVars)) {
    addEcsDiag(diags, "r10-cmdbuf-escape", "r10-ecs", "borrow",
               "CommandBuffer '" + cmdVarExprName(e, cmdVars) + "' in @system '" + fn.name +
                   "' cannot escape outside CommandBuffer method calls",
               e->span.file.empty() ? fn.span : e->span);
    return;
  }
  inspectCmdExpr(e->left.get(), cmdVars, fn, diags);
  inspectCmdExpr(e->right.get(), cmdVars, fn, diags);
  inspectCmdExpr(e->cond.get(), cmdVars, fn, diags);
  inspectCmdExpr(e->thenExpr.get(), cmdVars, fn, diags);
  inspectCmdExpr(e->elseExpr.get(), cmdVars, fn, diags);
  inspectCmdExpr(e->receiver.get(), cmdVars, fn, diags);
  for (const auto &a : e->args) inspectCmdExpr(a.get(), cmdVars, fn, diags);
  for (const auto &p : e->props) inspectCmdExpr(p.value.get(), cmdVars, fn, diags);
}

void inspectCmdStmts(const std::vector<HirStmt> &stmts, const std::set<std::string> &cmdVars,
                     const HirFunction &fn, std::vector<HirDiagnostic> &diags) {
  for (const auto &s : stmts) {
    if (s.kind == "return" || s.kind == "throw" || s.kind == "var") {
      if (isCmdVarExpr(s.expr.get(), cmdVars)) {
        addEcsDiag(diags, "r10-cmdbuf-escape", "r10-ecs", "borrow",
                   "CommandBuffer '" + cmdVarExprName(s.expr.get(), cmdVars) + "' in @system '" +
                       fn.name + "' cannot escape via " + s.kind,
                   s.span.file.empty() ? fn.span : s.span);
        continue;
      }
    }
    inspectCmdExpr(s.expr.get(), cmdVars, fn, diags);
    inspectCmdExpr(s.cond.get(), cmdVars, fn, diags);
    inspectCmdExpr(s.update.get(), cmdVars, fn, diags);
    if (s.init) {
      std::vector<HirStmt> one;
      inspectCmdExpr(s.init->expr.get(), cmdVars, fn, diags);
    }
    inspectCmdStmts(s.body, cmdVars, fn, diags);
    inspectCmdStmts(s.thenStmts, cmdVars, fn, diags);
    inspectCmdStmts(s.elseStmts, cmdVars, fn, diags);
    inspectCmdStmts(s.catchBody, cmdVars, fn, diags);
    inspectCmdStmts(s.finallyBody, cmdVars, fn, diags);
    for (const auto &c : s.cases) {
      inspectCmdExpr(c.test.get(), cmdVars, fn, diags);
      inspectCmdStmts(c.body, cmdVars, fn, diags);
    }
  }
}

void verifyFilterList(const std::vector<HirEcsFilterComponent> &filters, llvm::StringRef label,
                      const HirFunction &fn, const HirProgram &prog,
                      std::vector<HirDiagnostic> &diags) {
  for (const auto &f : filters) {
    if (llvm::StringRef(f.component).starts_with("Pair<")) {
      continue;
    }
    const HirTypeDecl *td = !f.componentId.empty() ? prog.findType(f.componentId) : nullptr;
    if (!td && !f.component.empty()) td = prog.findType(f.component);
    if (!td || td->kind != "component") {
      addEcsDiag(diags, "r10-component-nonvalue", "r10-ecs", "semantic",
                 "@system '" + fn.name + "' " + label.str() + "<" + f.component +
                     "> requires a @component value type",
                 fn.span);
    }
  }
}

} // namespace

bool isZeroAllocEcsV2Expr(const HirExpr &e, const HirProgram &prog) {
  if (e.kind == "ecs_cmd") return true;
  if (e.kind != "new") return false;
  const HirTypeDecl *td = !e.ownerType.empty() ? prog.findType(e.ownerType) : nullptr;
  if (!td && !e.type.empty()) td = prog.findType(e.type);
  if (!td) return false;
  return td->kind == "component" || td->kind == "value";
}

void verifyEcsV2Function(const HirFunction &fn, const HirProgram &prog,
                         std::vector<HirDiagnostic> &diags) {
  const bool isSystem = (fn.kind == "ecs_system" || fn.ecsSystem.has_value());
  std::set<std::string> cmdVars;
  if (fn.ecsSystem.has_value()) {
    const auto &es = *fn.ecsSystem;
    verifyFilterList(es.withComponents, "With", fn, prog, diags);
    verifyFilterList(es.withoutComponents, "Without", fn, prog, diags);
    verifyFilterList(es.changedComponents, "Changed", fn, prog, diags);
    if (!es.commandParam.empty()) cmdVars.insert(es.commandParam);
  }
  for (const auto &p : fn.params) {
    if (p.type == "CommandBuffer") {
      if (!isSystem) {
        addEcsDiag(diags, "r10-cmdbuf-escape", "r10-ecs", "borrow",
                   "CommandBuffer parameter '" + p.name + "' is only permitted in @system functions",
                   p.span.file.empty() ? fn.span : p.span);
      } else {
        cmdVars.insert(p.name);
      }
    }
  }
  if (cmdVars.empty()) return;

  for (const auto &other : prog.functions) {
    if (other.parentFnId != fn.id) continue;
    for (const auto &cap : other.captures) {
      if (cmdVars.count(cap.name)) {
        addEcsDiag(diags, "r10-cmdbuf-escape", "r10-ecs", "borrow",
                   "CommandBuffer '" + cap.name + "' in @system '" + fn.name +
                       "' cannot be captured by a closure",
                   other.span.file.empty() ? fn.span : other.span);
      }
    }
  }
  inspectCmdStmts(fn.body, cmdVars, fn, diags);
}

} // namespace tsfg::unified
