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
         acc == "res" || acc == "res_mut";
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

} // namespace

bool programHasEcsV3(const HirProgram &prog) {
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
