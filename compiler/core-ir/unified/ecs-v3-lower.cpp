// SPDX-License-Identifier: MIT
#include "ecs-v3-lower.h"
#include <algorithm>
#include <set>

namespace tsfg::unified {

namespace {

void addEcsV3Diag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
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

bool isEcsV3AccessKind(llvm::StringRef acc) {
  return acc == "lookup_read" || acc == "lookup_write" ||
         acc == "event_reader" || acc == "event_writer" ||
         acc == "res" || acc == "res_mut" || acc == "accumulate";
}

bool parseStageName(llvm::StringRef raw, uint32_t &indexOut, std::string &canonOut) {
  llvm::StringRef s = raw.trim();
  if (s.starts_with("Stage.")) s = s.drop_front(6);
  if (s.empty()) {
    indexOut = kEcsV3StageUpdate;
    canonOut = "Update";
    return true;
  }
  if (s == "PreUpdate" || s == "0") { indexOut = kEcsV3StagePreUpdate; canonOut = "PreUpdate"; return true; }
  if (s == "FixedUpdate" || s == "1") { indexOut = kEcsV3StageFixedUpdate; canonOut = "FixedUpdate"; return true; }
  if (s == "Update" || s == "2") { indexOut = kEcsV3StageUpdate; canonOut = "Update"; return true; }
  if (s == "PostUpdate" || s == "3") { indexOut = kEcsV3StagePostUpdate; canonOut = "PostUpdate"; return true; }
  if (s == "ExportRender" || s == "4") { indexOut = kEcsV3StageExportRender; canonOut = "ExportRender"; return true; }
  return false;
}

uint32_t internRelationId(llvm::StringRef rel, EcsV3ModuleInfo &info, uint32_t &nextCustom) {
  llvm::StringRef r = rel.trim();
  if (r == "ChildOf") {
    info.relationIds["ChildOf"] = kEcsV3RelChildOf;
    return kEcsV3RelChildOf;
  }
  if (r == "PrefabOf") {
    info.relationIds["PrefabOf"] = kEcsV3RelPrefabOf;
    return kEcsV3RelPrefabOf;
  }
  auto it = info.relationIds.find(r.str());
  if (it != info.relationIds.end()) return it->second;
  uint32_t id = nextCustom++;
  info.relationIds[r.str()] = id;
  return id;
}

bool isPureValueEventType(llvm::StringRef rawType, const HirProgram &prog,
                          std::set<std::string> &visiting) {
  std::string stripped = stripNullish(rawType);
  llvm::StringRef t = llvm::StringRef(stripped).trim();
  if (t.empty()) return false;
  if (isScalarType(t) && t != "void" && t != "undefined" && t != "null") return true;
  if (isVecMathType(t) || isHandleType(t)) return true;
  std::string elem;
  uint32_t n = 0;
  if (parseFixedArrayType(t, elem, n)) {
    return isPureValueEventType(elem, prog, visiting);
  }
  const HirTypeDecl *td = prog.findType(t);
  if (!td) return false;
  if (td->kind != "value" && td->kind != "component") return false;
  if (!visiting.insert(td->id).second) return false;
  bool ok = true;
  for (const auto &f : td->fields) {
    if (f.isStatic) continue;
    if (!isPureValueEventType(f.type, prog, visiting)) {
      ok = false;
      break;
    }
  }
  visiting.erase(td->id);
  return ok;
}

bool exprMutatesGlobal(const HirExpr *e, const HirProgram &prog) {
  if (!e) return false;
  if (e->kind == "assign" && e->left && e->left->kind == "global") {
    if (const auto *g = prog.findGlobal(e->left->target)) {
      if (g->mutableVar) return true;
    } else {
      return true;
    }
  }
  if (exprMutatesGlobal(e->left.get(), prog)) return true;
  if (exprMutatesGlobal(e->right.get(), prog)) return true;
  if (exprMutatesGlobal(e->cond.get(), prog)) return true;
  if (exprMutatesGlobal(e->thenExpr.get(), prog)) return true;
  if (exprMutatesGlobal(e->elseExpr.get(), prog)) return true;
  if (exprMutatesGlobal(e->receiver.get(), prog)) return true;
  for (const auto &a : e->args) if (exprMutatesGlobal(a.get(), prog)) return true;
  for (const auto &p : e->props) if (exprMutatesGlobal(p.value.get(), prog)) return true;
  return false;
}

bool stmtsMutateGlobal(const std::vector<HirStmt> &stmts, const HirProgram &prog);

bool stmtMutatesGlobal(const HirStmt &s, const HirProgram &prog) {
  if (exprMutatesGlobal(s.expr.get(), prog)) return true;
  if (exprMutatesGlobal(s.cond.get(), prog)) return true;
  if (exprMutatesGlobal(s.update.get(), prog)) return true;
  if (s.init && stmtMutatesGlobal(*s.init, prog)) return true;
  if (stmtsMutateGlobal(s.thenStmts, prog)) return true;
  if (stmtsMutateGlobal(s.elseStmts, prog)) return true;
  if (stmtsMutateGlobal(s.body, prog)) return true;
  if (stmtsMutateGlobal(s.catchBody, prog)) return true;
  if (stmtsMutateGlobal(s.finallyBody, prog)) return true;
  for (const auto &c : s.cases) {
    if (exprMutatesGlobal(c.test.get(), prog)) return true;
    if (stmtsMutateGlobal(c.body, prog)) return true;
  }
  return false;
}

bool stmtsMutateGlobal(const std::vector<HirStmt> &stmts, const HirProgram &prog) {
  for (const auto &s : stmts) {
    if (stmtMutatesGlobal(s, prog)) return true;
  }
  return false;
}

bool hasDiagCode(const std::vector<HirDiagnostic> &diags, llvm::StringRef code,
                 llvm::StringRef needle) {
  for (const auto &d : diags) {
    if (d.code == code && d.message.find(needle.str()) != std::string::npos) return true;
  }
  return false;
}

bool isEcsV3MethodOp(const HirExpr *e) {
  if (!e || e->kind != "method_call") return false;
  return e->op == "lookup_get" || e->op == "lookup_get_or_trap" || e->op == "event_send";
}

bool exprHasEcsV3Op(const HirExpr *e) {
  if (!e) return false;
  if (isEcsV3MethodOp(e)) return true;
  if (exprHasEcsV3Op(e->left.get()) || exprHasEcsV3Op(e->right.get()) ||
      exprHasEcsV3Op(e->cond.get()) || exprHasEcsV3Op(e->thenExpr.get()) ||
      exprHasEcsV3Op(e->elseExpr.get()) || exprHasEcsV3Op(e->receiver.get())) {
    return true;
  }
  for (const auto &a : e->args) if (exprHasEcsV3Op(a.get())) return true;
  for (const auto &p : e->props) if (exprHasEcsV3Op(p.value.get())) return true;
  return false;
}

bool stmtsHaveEcsV3Op(const std::vector<HirStmt> &stmts);

bool stmtHasEcsV3Op(const HirStmt &s) {
  if (exprHasEcsV3Op(s.expr.get()) || exprHasEcsV3Op(s.cond.get()) ||
      exprHasEcsV3Op(s.update.get())) {
    return true;
  }
  if (s.init && stmtHasEcsV3Op(*s.init)) return true;
  if (stmtsHaveEcsV3Op(s.thenStmts) || stmtsHaveEcsV3Op(s.elseStmts) ||
      stmtsHaveEcsV3Op(s.body) || stmtsHaveEcsV3Op(s.catchBody) ||
      stmtsHaveEcsV3Op(s.finallyBody)) {
    return true;
  }
  for (const auto &c : s.cases) {
    if (exprHasEcsV3Op(c.test.get()) || stmtsHaveEcsV3Op(c.body)) return true;
  }
  return false;
}

bool stmtsHaveEcsV3Op(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) if (stmtHasEcsV3Op(s)) return true;
  return false;
}

std::string sanitizeEcsV3Id(llvm::StringRef s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c == '_') {
      out.push_back(c);
    } else {
      out.push_back('_');
    }
  }
  return out.empty() ? "t" : out;
}

std::string extractEcsV3InnerComp(llvm::StringRef ownerType, const HirProgram &prog,
                                  std::string &mangledOut) {
  std::string t = stripNullish(ownerType);
  if (llvm::StringRef(t).starts_with("Lookup<")) {
    t = unwrapGenericArg(t, "Lookup<");
    if (llvm::StringRef(t).starts_with("Read<")) t = unwrapGenericArg(t, "Read<");
    else if (llvm::StringRef(t).starts_with("Write<")) t = unwrapGenericArg(t, "Write<");
  } else if (llvm::StringRef(t).starts_with("EventWriter<")) {
    t = unwrapGenericArg(t, "EventWriter<");
  }
  if (const HirTypeDecl *td = prog.findType(t)) {
    mangledOut = sanitizeEcsV3Id(td->name);
    return td->id;
  }
  mangledOut = sanitizeEcsV3Id(t);
  return t;
}

std::unique_ptr<HirExpr> mkEcsLocal(const std::string &name, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "local"; e->name = name; e->type = ty; e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkEcsMapOp(const std::string &op, const std::string &retTy,
                                    std::unique_ptr<HirExpr> recv, std::unique_ptr<HirExpr> key,
                                    const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "map_op"; e->op = op; e->type = retTy;
  e->receiver = std::move(recv); e->args.push_back(std::move(key)); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkEcsPropGet(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                                      const std::string &name, int32_t idx, const std::string &ty,
                                      const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_get"; e->ownerType = ownerTy; e->name = name; e->fieldIndex = idx;
  e->type = ty; e->receiver = std::move(recv); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkEcsCall(const std::string &target, const std::string &name,
                                   const std::string &retTy,
                                   std::vector<std::unique_ptr<HirExpr>> args,
                                   const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "call"; e->target = target; e->name = name; e->op = name;
  e->type = retTy; e->args = std::move(args); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> cloneEcsValueExpr(const HirExpr *src, llvm::StringRef ty,
                                           const HirProgram &prog, const HirSpan &sp,
                                           std::set<std::string> &visiting) {
  auto cloneLocalOrExpr = [&](const HirExpr *e) -> std::unique_ptr<HirExpr> {
    auto out = std::make_unique<HirExpr>();
    out->kind = e->kind; out->name = e->name; out->type = e->type;
    out->ownerType = e->ownerType; out->fieldIndex = e->fieldIndex;
    out->span = sp;
    if (e->receiver) {
      out->receiver = std::make_unique<HirExpr>();
      out->receiver->kind = e->receiver->kind;
      out->receiver->name = e->receiver->name;
      out->receiver->type = e->receiver->type;
      out->receiver->span = sp;
    }
    return out;
  };
  const HirTypeDecl *td = prog.findType(stripNullish(ty));
  if (!td || (td->kind != "value" && td->kind != "component") || !visiting.insert(td->id).second) {
    return cloneLocalOrExpr(src);
  }
  auto obj = std::make_unique<HirExpr>();
  obj->kind = "object_lit"; obj->type = td->id; obj->span = sp;
  for (const auto &f : td->fields) {
    if (f.isStatic) continue;
    auto rd = mkEcsPropGet(cloneLocalOrExpr(src), td->id, f.name, f.index, f.type, sp);
    obj->props.push_back({f.name, cloneEcsValueExpr(rd.get(), f.type, prog, sp, visiting), false});
  }
  visiting.erase(td->id);
  return obj;
}

struct EcsV3OpLowerer {
  const HirProgram &prog;
  std::vector<HirFunction> helpers;
  std::set<std::string> createdHelpers;

  std::string ensureEventSendHelper(const std::string &evTy, const std::string &mangled,
                                    const HirSpan &sp) {
    std::string fnId = "ecs_v3:event_send:" + mangled;
    if (!createdHelpers.insert(fnId).second) return fnId;
    std::string arrTy = "Array<" + evTy + ">";
    HirFunction hf;
    hf.id = fnId; hf.name = "__ecs_event_send_" + mangled;
    hf.kind = "function"; hf.returnType = "void"; hf.span = sp;
    hf.params.push_back({"writer", arrTy, false, false, -1, nullptr});
    hf.params.push_back({"ev", evTy, false, false, -1, nullptr});
    auto evRef = mkEcsLocal("ev", evTy, sp);
    std::set<std::string> visiting;
    auto cloned = cloneEcsValueExpr(evRef.get(), evTy, prog, sp, visiting);
    auto push = std::make_unique<HirExpr>();
    push->kind = "arr_op"; push->op = "push"; push->type = "u32"; push->span = sp;
    push->receiver = mkEcsLocal("writer", arrTy, sp);
    push->args.push_back(std::move(cloned));
    HirStmt ps; ps.kind = "expr"; ps.expr = std::move(push); ps.span = sp;
    hf.body.push_back(std::move(ps));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureLookupGetHelper(const std::string &compTy, const std::string &hTy,
                                    const std::string &mangled, const HirSpan &sp) {
    std::string fnId = "ecs_v3:lookup_get:" + mangled + ":" + sanitizeEcsV3Id(hTy);
    if (!createdHelpers.insert(fnId).second) return fnId;
    std::string mapTy = "Map<u64," + compTy + ">";
    HirFunction hf;
    hf.id = fnId; hf.name = "__ecs_lookup_get_" + mangled;
    hf.kind = "function"; hf.returnType = compTy + "|undefined"; hf.span = sp;
    hf.params.push_back({"lookup", mapTy, false, false, -1, nullptr});
    hf.params.push_back({"h", hTy, false, false, -1, nullptr});
    HirStmt chk; chk.kind = "if"; chk.span = sp;
    chk.cond = mkEcsMapOp("has", "bool", mkEcsLocal("lookup", mapTy, sp), mkEcsLocal("h", hTy, sp), sp);
    HirStmt retVal; retVal.kind = "return"; retVal.span = sp;
    retVal.expr = mkEcsMapOp("get", compTy, mkEcsLocal("lookup", mapTy, sp), mkEcsLocal("h", hTy, sp), sp);
    chk.thenStmts.push_back(std::move(retVal));
    hf.body.push_back(std::move(chk));
    auto undef = std::make_unique<HirExpr>();
    undef->kind = "undef"; undef->type = "undefined"; undef->span = sp;
    HirStmt retU; retU.kind = "return"; retU.expr = std::move(undef); retU.span = sp;
    hf.body.push_back(std::move(retU));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureLookupGetOrTrapHelper(const std::string &compTy, const std::string &hTy,
                                          const std::string &mangled, const HirSpan &sp) {
    std::string fnId = "ecs_v3:lookup_get_or_trap:" + mangled + ":" + sanitizeEcsV3Id(hTy);
    if (!createdHelpers.insert(fnId).second) return fnId;
    std::string mapTy = "Map<u64," + compTy + ">";
    HirFunction hf;
    hf.id = fnId; hf.name = "__ecs_lookup_get_or_trap_" + mangled;
    hf.kind = "function"; hf.returnType = compTy; hf.span = sp;
    hf.params.push_back({"lookup", mapTy, false, false, -1, nullptr});
    hf.params.push_back({"h", hTy, false, false, -1, nullptr});
    HirStmt chk; chk.kind = "if"; chk.span = sp;
    chk.cond = mkEcsMapOp("has", "bool", mkEcsLocal("lookup", mapTy, sp), mkEcsLocal("h", hTy, sp), sp);
    HirStmt retVal; retVal.kind = "return"; retVal.span = sp;
    retVal.expr = mkEcsMapOp("get", compTy, mkEcsLocal("lookup", mapTy, sp), mkEcsLocal("h", hTy, sp), sp);
    chk.thenStmts.push_back(std::move(retVal));
    hf.body.push_back(std::move(chk));
    auto trap = std::make_unique<HirExpr>();
    trap->kind = "trap_invalid_handle"; trap->type = "void"; trap->span = sp;
    HirStmt ts; ts.kind = "expr"; ts.expr = std::move(trap); ts.span = sp;
    hf.body.push_back(std::move(ts));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  void rewriteExpr(std::unique_ptr<HirExpr> &e) {
    if (!e) return;
    rewriteExpr(e->left);
    rewriteExpr(e->right);
    rewriteExpr(e->cond);
    rewriteExpr(e->thenExpr);
    rewriteExpr(e->elseExpr);
    rewriteExpr(e->receiver);
    for (auto &a : e->args) rewriteExpr(a);
    for (auto &p : e->props) rewriteExpr(p.value);

    if (!isEcsV3MethodOp(e.get()) || !e->receiver || e->args.empty() || !e->args[0]) return;
    const HirSpan sp = e->span;
    std::string ownerTy = !e->ownerType.empty() ? e->ownerType : e->receiver->type;
    std::string mangled;
    std::string compTy = extractEcsV3InnerComp(ownerTy, prog, mangled);
    std::string argTy = !e->args[0]->type.empty() ? e->args[0]->type : "u64";
    std::vector<std::unique_ptr<HirExpr>> args;
    args.push_back(std::move(e->receiver));
    args.push_back(std::move(e->args[0]));
    if (e->op == "event_send") {
      std::string fnId = ensureEventSendHelper(compTy, mangled, sp);
      e = mkEcsCall(fnId, "__ecs_event_send_" + mangled, "void", std::move(args), sp);
    } else if (e->op == "lookup_get") {
      std::string fnId = ensureLookupGetHelper(compTy, argTy, mangled, sp);
      e = mkEcsCall(fnId, "__ecs_lookup_get_" + mangled, compTy + "|undefined", std::move(args), sp);
    } else if (e->op == "lookup_get_or_trap") {
      std::string fnId = ensureLookupGetOrTrapHelper(compTy, argTy, mangled, sp);
      e = mkEcsCall(fnId, "__ecs_lookup_get_or_trap_" + mangled, compTy, std::move(args), sp);
    }
  }

  void rewriteStmts(std::vector<HirStmt> &stmts) {
    for (auto &s : stmts) {
      rewriteExpr(s.expr);
      rewriteExpr(s.cond);
      rewriteExpr(s.update);
      if (s.init) {
        std::vector<HirStmt> one;
        one.push_back(std::move(*s.init));
        rewriteStmts(one);
        *s.init = std::move(one[0]);
      }
      rewriteStmts(s.thenStmts);
      rewriteStmts(s.elseStmts);
      rewriteStmts(s.body);
      rewriteStmts(s.catchBody);
      rewriteStmts(s.finallyBody);
      for (auto &c : s.cases) {
        rewriteExpr(c.test);
        rewriteStmts(c.body);
      }
    }
  }
};

} // namespace

bool programHasEcsV3(const HirProgram &prog) {
  for (const auto &g : prog.globals) {
    if (exprHasEcsV3Op(g.initExpr.get())) return true;
  }
  for (const auto &fn : prog.functions) {
    if (fn.ecsSystem.has_value()) {
      const auto &es = *fn.ecsSystem;
      if (!es.stage.empty() || !es.before.empty() || !es.after.empty() ||
          !es.onAdd.empty() || !es.onRemove.empty() ||
          !es.hierarchyRelation.empty() || !es.pairs.empty() || es.rollbackSafe) {
        return true;
      }
      for (const auto &acc : es.accesses) {
        if (isEcsV3AccessKind(acc.access)) return true;
      }
    }
    for (const auto &m : fn.markers) {
      if (m == "on_add" || m == "on_remove" || m == "hierarchy_propagate" ||
          m == "stage" || m == "rollback_safe") {
        return true;
      }
    }
    if (stmtsHaveEcsV3Op(fn.body)) return true;
  }
  return false;
}

bool verifyAndLowerEcsV3(HirProgram &prog, VerifiedEffects &effects,
                         EcsV3ModuleInfo &outInfo,
                         std::vector<HirDiagnostic> &diags) {
  (void)effects;
  outInfo = EcsV3ModuleInfo{};
  const size_t initialDiags = diags.size();
  uint32_t nextCustomRelId = kEcsV3FirstCustomRelId;

  std::map<std::string, size_t> sysByName;
  std::map<std::string, size_t> sysById;

  for (const auto &fn : prog.functions) {
    if (!fn.ecsSystem.has_value()) continue;
    const auto &es = *fn.ecsSystem;

    EcsV3SystemMeta sm;
    sm.fnId = fn.id;
    sm.name = !es.name.empty() ? es.name : fn.name;
    sm.before = es.before;
    sm.after = es.after;
    sm.onAdd = es.onAdd;
    sm.onRemove = es.onRemove;
    sm.hierarchyRelation = es.hierarchyRelation;
    sm.rollbackSafe = es.rollbackSafe || (fn.fnMeta && fn.fnMeta->rollbackSafe);
    sm.isObserver = !es.onAdd.empty() || !es.onRemove.empty();
    sm.isHierarchyPropagate = !es.hierarchyRelation.empty();

    if (!parseStageName(es.stage, sm.stageIndex, sm.stage)) {
      addEcsV3Diag(diags, "r10-ecs-invalid-stage", "r10-ecs", "semantic",
                   "@system '" + sm.name + "' has invalid @stage '" + es.stage +
                       "' (expected PreUpdate|FixedUpdate|Update|PostUpdate|ExportRender)",
                   fn.span);
      continue;
    }

    if (!es.hierarchyRelation.empty()) {
      sm.hierarchyRelationId = internRelationId(es.hierarchyRelation, outInfo, nextCustomRelId);
    }

    // Validate observers (@on_add / @on_remove).
    auto checkObserver = [&](llvm::StringRef kind, llvm::StringRef compName) {
      if (compName.empty()) return;
      const HirTypeDecl *td = prog.findType(compName);
      if (!td || td->kind != "component") {
        addEcsV3Diag(diags, "r10-component-nonvalue", "r10-ecs", "semantic",
                     "@" + kind.str() + "(" + compName.str() + ") on '" + sm.name +
                         "' requires a @component type",
                     fn.span);
        return;
      }
      outInfo.observers.push_back({kind.str(), td->name, td->id, fn.id, sm.name});
    };
    checkObserver("on_add", es.onAdd);
    checkObserver("on_remove", es.onRemove);

    // Validate Pair<Rel, Target>.
    for (const auto &p : es.pairs) {
      EcsV3PairMeta pm;
      pm.relation = p.component;
      pm.relationId = internRelationId(p.component, outInfo, nextCustomRelId);
      if (!p.componentId.empty()) {
        const HirTypeDecl *td = prog.findType(p.componentId);
        if (!td || (td->kind != "component" && td->kind != "value")) {
          addEcsV3Diag(diags, "r10-component-nonvalue", "r10-ecs", "semantic",
                       "@system '" + sm.name + "' Pair<" + p.component + ", " + p.componentId +
                           "> target must be a @component or @value type",
                       fn.span);
        } else {
          pm.target = td->name;
          pm.targetId = td->id;
        }
      }
      sm.pairs.push_back(std::move(pm));
    }

    // Validate intra-system Lookup / Res / Event accesses.
    std::map<std::string, std::vector<std::string>> compAccesses;
    std::map<std::string, std::vector<std::string>> resAccesses;
    for (const auto &acc : es.accesses) {
      std::string key = !acc.componentId.empty() ? acc.componentId : acc.component;
      if (acc.access == "read" || acc.access == "write" ||
          acc.access == "lookup_read" || acc.access == "lookup_write") {
        if (acc.access == "lookup_read") sm.lookupReads.push_back(key);
        if (acc.access == "lookup_write") sm.lookupWrites.push_back(key);
        compAccesses[key].push_back(acc.access);
      } else if (acc.access == "event_reader" || acc.access == "event_writer") {
        std::set<std::string> visiting;
        if (!isPureValueEventType(key, prog, visiting)) {
          addEcsV3Diag(diags, "r10-ecs-event-nonvalue", "r10-ecs", "semantic",
                       "@system '" + sm.name + "' event payload '" + acc.component +
                           "' must be a pure @value/@component type with zero managed refs",
                       fn.span);
        }
        if (acc.access == "event_reader") sm.eventReaders.push_back(key);
        else sm.eventWriters.push_back(key);
      } else if (acc.access == "res" || acc.access == "res_mut") {
        if (acc.access == "res") sm.resReads.push_back(key);
        else sm.resWrites.push_back(key);
        resAccesses[key].push_back(acc.access);
      }
    }

    for (const auto &[compKey, list] : compAccesses) {
      bool hasWrite = false, hasLookupWrite = false, hasLookupRead = false;
      for (const auto &a : list) {
        if (a == "write") hasWrite = true;
        else if (a == "lookup_write") hasLookupWrite = true;
        else if (a == "lookup_read") hasLookupRead = true;
      }
      const HirTypeDecl *td = prog.findType(compKey);
      std::string disp = td ? td->name : compKey;
      if (list.size() > 1 && (hasLookupWrite || (hasWrite && hasLookupRead))) {
        if (!hasDiagCode(diags, "r10-ecs-access-conflict", "on component '" + disp + "'")) {
          addEcsV3Diag(diags, "r10-ecs-access-conflict", "r10-ecs", "semantic",
                       "@system '" + sm.name + "' has conflicting Lookup/Query access on component '" +
                           disp + "'",
                       fn.span);
        }
      }
    }
    for (const auto &[resKey, list] : resAccesses) {
      bool hasMut = false;
      for (const auto &a : list) {
        if (a == "res_mut") hasMut = true;
      }
      if (list.size() > 1 && hasMut) {
        const HirTypeDecl *td = prog.findType(resKey);
        std::string disp = td ? td->name : resKey;
        addEcsV3Diag(diags, "r10-ecs-access-conflict", "r10-ecs", "semantic",
                     "@system '" + sm.name + "' has conflicting Res/ResMut borrow on resource '" +
                         disp + "'",
                     fn.span);
      }
    }

    if (sm.rollbackSafe && stmtsMutateGlobal(fn.body, prog)) {
      addEcsV3Diag(diags, "r10-rollback-global-mutation", "r10-ecs", "semantic",
                   "@rollback_safe @system '" + sm.name + "' cannot mutate module globals",
                   fn.span);
    }

    size_t idx = outInfo.systems.size();
    sysByName[sm.name] = idx;
    sysById[sm.fnId] = idx;
    outInfo.systemIndexByFnId[sm.fnId] = idx;
    outInfo.systems.push_back(std::move(sm));
  }

  // Build @stage dependency graph and topologically sort each stage (deterministic min-lex).
  auto resolveSysIdx = [&](const std::string &ref) -> int64_t {
    auto it = sysById.find(ref);
    if (it != sysById.end()) return static_cast<int64_t>(it->second);
    it = sysByName.find(ref);
    if (it != sysByName.end()) return static_cast<int64_t>(it->second);
    return -1;
  };

  const size_t sysCount = outInfo.systems.size();
  std::vector<std::set<size_t>> adj(sysCount);
  std::vector<size_t> indeg(sysCount, 0);
  auto addEdge = [&](size_t u, size_t v) {
    if (u == v) {
      const auto &su = outInfo.systems[u];
      const HirFunction *fu = prog.findFunction(su.fnId);
      addEcsV3Diag(diags, "r10-system-cycle", "r10-ecs", "semantic",
                   "@system '" + su.name + "' has self-referential before/after ordering cycle",
                   fu ? fu->span : HirSpan{});
      return;
    }
    const auto &su = outInfo.systems[u];
    const auto &sv = outInfo.systems[v];
    if (su.stageIndex > sv.stageIndex) {
      const HirFunction *fu = prog.findFunction(su.fnId);
      addEcsV3Diag(diags, "r10-system-cycle", "r10-ecs", "semantic",
                   "cross-stage ordering cycle: @system '" + su.name + "' (" + su.stage +
                       ") cannot run before '" + sv.name + "' (" + sv.stage + ")",
                   fu ? fu->span : HirSpan{});
      return;
    }
    if (su.stageIndex == sv.stageIndex) {
      if (adj[u].insert(v).second) {
        indeg[v]++;
      }
    }
  };

  for (size_t i = 0; i < sysCount; ++i) {
    const auto &sm = outInfo.systems[i];
    if (sm.isObserver) continue;
    for (const auto &b : sm.before) {
      int64_t t = resolveSysIdx(b);
      if (t >= 0) addEdge(i, static_cast<size_t>(t));
    }
    for (const auto &a : sm.after) {
      int64_t t = resolveSysIdx(a);
      if (t >= 0) addEdge(static_cast<size_t>(t), i);
    }
  }

  // Deterministic Kahn's sort per stage.
  for (uint32_t stg = 0; stg < 5; ++stg) {
    std::vector<size_t> members;
    for (size_t i = 0; i < sysCount; ++i) {
      if (!outInfo.systems[i].isObserver && outInfo.systems[i].stageIndex == stg) {
        members.push_back(i);
      }
    }
    auto cmpKey = [&](size_t a, size_t b) {
      if (outInfo.systems[a].name != outInfo.systems[b].name) {
        return outInfo.systems[a].name < outInfo.systems[b].name;
      }
      return outInfo.systems[a].fnId < outInfo.systems[b].fnId;
    };
    struct ByName {
      const std::vector<EcsV3SystemMeta> *sys;
      bool operator()(size_t a, size_t b) const {
        if ((*sys)[a].name != (*sys)[b].name) return (*sys)[a].name < (*sys)[b].name;
        return (*sys)[a].fnId < (*sys)[b].fnId;
      }
    };
    std::set<size_t, ByName> ready(ByName{&outInfo.systems});
    for (size_t m : members) {
      if (indeg[m] == 0) ready.insert(m);
    }
    std::vector<size_t> sorted;
    sorted.reserve(members.size());
    while (!ready.empty()) {
      size_t u = *ready.begin();
      ready.erase(ready.begin());
      sorted.push_back(u);
      for (size_t v : adj[u]) {
        if (indeg[v] > 0 && --indeg[v] == 0) {
          ready.insert(v);
        }
      }
    }
    if (sorted.size() < members.size()) {
      std::vector<std::string> cycNames;
      HirSpan firstSpan;
      for (size_t m : members) {
        if (indeg[m] > 0) {
          cycNames.push_back(outInfo.systems[m].name);
          if (firstSpan.file.empty()) {
            if (const HirFunction *fm = prog.findFunction(outInfo.systems[m].fnId)) {
              firstSpan = fm->span;
            }
          }
        }
      }
      std::sort(cycNames.begin(), cycNames.end());
      std::string joined;
      for (size_t k = 0; k < cycNames.size(); ++k) {
        if (k > 0) joined += ", ";
        joined += cycNames[k];
      }
      addEcsV3Diag(diags, "r10-system-cycle", "r10-ecs", "semantic",
                   "dependency cycle in @stage '" +
                       (members.empty() ? std::string("Update") : outInfo.systems[members[0]].stage) +
                       "' among systems: [" + joined + "]",
                   firstSpan);
    } else {
      std::sort(members.begin(), members.end(), cmpKey);
      for (uint32_t ord = 0; ord < static_cast<uint32_t>(sorted.size()); ++ord) {
        outInfo.systems[sorted[ord]].orderIndex = ord;
        outInfo.stageOrder[stg].push_back(outInfo.systems[sorted[ord]].fnId);
      }
    }
  }

  if (diags.size() == initialDiags) {
    EcsV3OpLowerer lr{prog, {}, {}};
    for (auto &fn : prog.functions) lr.rewriteStmts(fn.body);
    for (auto &g : prog.globals) lr.rewriteExpr(g.initExpr);
    if (!lr.helpers.empty()) {
      for (auto &hf : lr.helpers) prog.functions.push_back(std::move(hf));
      prog.buildIndexes();
    }
  }
  return diags.size() == initialDiags;
}

llvm::json::Object buildEcsV3ScheduleJson(const EcsV3ModuleInfo &info) {
  static const char *kStageNames[5] = {
      "PreUpdate", "FixedUpdate", "Update", "PostUpdate", "ExportRender",
  };
  llvm::json::Array stagesArr;
  for (uint32_t s = 0; s < 5; ++s) {
    llvm::json::Array sysIds;
    for (const auto &fid : info.stageOrder[s]) {
      auto it = info.systemIndexByFnId.find(fid);
      if (it != info.systemIndexByFnId.end()) {
        sysIds.push_back(info.systems[it->second].name);
      }
    }
    stagesArr.push_back(llvm::json::Object{
        {"index", static_cast<int64_t>(s)},
        {"name", kStageNames[s]},
        {"systems", std::move(sysIds)},
    });
  }
  llvm::json::Array obsArr;
  for (const auto &o : info.observers) {
    obsArr.push_back(llvm::json::Object{
        {"component", o.component},
        {"componentId", o.componentId},
        {"fnName", o.fnName},
        {"functionId", o.fnId},
        {"kind", o.kind},
    });
  }
  llvm::json::Array relArr;
  for (const auto &[rname, rid] : info.relationIds) {
    relArr.push_back(llvm::json::Object{
        {"id", static_cast<int64_t>(rid)},
        {"name", rname},
    });
  }
  return llvm::json::Object{
      {"observers", std::move(obsArr)},
      {"relations", std::move(relArr)},
      {"stages", std::move(stagesArr)},
  };
}

void enrichEcsSystemJson(llvm::json::Object &sysObj, llvm::StringRef fnId,
                         const EcsV3ModuleInfo &info) {
  auto it = info.systemIndexByFnId.find(fnId.str());
  if (it == info.systemIndexByFnId.end()) return;
  const auto &sm = info.systems[it->second];
  sysObj["stage"] = sm.stage;
  sysObj["stageIndex"] = static_cast<int64_t>(sm.stageIndex);
  sysObj["orderIndex"] = static_cast<int64_t>(sm.orderIndex);
  if (!sm.before.empty()) {
    llvm::json::Array arr;
    for (const auto &b : sm.before) arr.push_back(b);
    sysObj["before"] = std::move(arr);
  }
  if (!sm.after.empty()) {
    llvm::json::Array arr;
    for (const auto &a : sm.after) arr.push_back(a);
    sysObj["after"] = std::move(arr);
  }
  if (!sm.onAdd.empty()) sysObj["onAdd"] = sm.onAdd;
  if (!sm.onRemove.empty()) sysObj["onRemove"] = sm.onRemove;
  if (!sm.hierarchyRelation.empty()) {
    sysObj["hierarchyRelation"] = sm.hierarchyRelation;
    sysObj["hierarchyRelationId"] = static_cast<int64_t>(sm.hierarchyRelationId);
  }
  if (!sm.pairs.empty()) {
    llvm::json::Array arr;
    for (const auto &p : sm.pairs) {
      arr.push_back(llvm::json::Object{
          {"relation", p.relation},
          {"relationId", static_cast<int64_t>(p.relationId)},
          {"target", p.target},
          {"targetId", p.targetId},
      });
    }
    sysObj["pairs"] = std::move(arr);
  }
  if (sm.rollbackSafe) sysObj["rollbackSafe"] = true;
}

} // namespace tsfg::unified
