// SPDX-License-Identifier: MIT
#include <set>
#include "unified-hir.h"
#include "llvm/ADT/APFloat.h"
#include "llvm/ADT/SmallString.h"
#include "llvm/Support/SHA256.h"
#include "llvm/Support/raw_ostream.h"
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <functional>

namespace tsfg::unified {

namespace {

std::string getStr(const llvm::json::Object *obj, llvm::StringRef key, llvm::StringRef def = "") {
  if (!obj) return def.str();
  if (auto s = obj->getString(key)) return s->str();
  return def.str();
}

bool getBool(const llvm::json::Object *obj, llvm::StringRef key, bool def = false) {
  if (!obj) return def;
  if (auto b = obj->getBoolean(key)) return *b;
  return def;
}

int32_t getI32(const llvm::json::Object *obj, llvm::StringRef key, int32_t def = 0) {
  if (!obj) return def;
  if (auto n = obj->getInteger(key)) return static_cast<int32_t>(*n);
  return def;
}

uint64_t getU64(const llvm::json::Object *obj, llvm::StringRef key, uint64_t def = 0) {
  if (!obj) return def;
  if (auto n = obj->getInteger(key)) {
    return *n >= 0 ? static_cast<uint64_t>(*n) : def;
  }
  if (auto s = obj->getString(key)) {
    uint64_t v = 0;
    if (!s->getAsInteger(10, v)) return v;
  }
  return def;
}

double getF64(const llvm::json::Object *obj, llvm::StringRef key, double def = 0.0) {
  if (!obj) return def;
  if (auto n = obj->getNumber(key)) return *n;
  return def;
}

std::vector<std::string> getStrVec(const llvm::json::Object *obj, llvm::StringRef key) {
  std::vector<std::string> out;
  if (!obj) return out;
  if (const auto *arr = obj->getArray(key)) {
    out.reserve(arr->size());
    for (const auto &el : *arr) {
      if (auto s = el.getAsString()) out.push_back(s->str());
    }
  }
  return out;
}

HirSpan parseSpan(const llvm::json::Object *obj) {
  HirSpan sp;
  if (!obj) return sp;
  sp.file = getStr(obj, "file");
  sp.start = getI32(obj, "start");
  sp.end = getI32(obj, "end");
  sp.startLine = getI32(obj, "startLine");
  sp.startCol = getI32(obj, "startCol");
  sp.endLine = getI32(obj, "endLine");
  sp.endCol = getI32(obj, "endCol");
  return sp;
}

HirDiagnostic parseDiag(const llvm::json::Object *obj) {
  HirDiagnostic d;
  if (!obj) return d;
  d.code = getStr(obj, "code");
  d.ruleId = getStr(obj, "ruleId");
  d.phase = getStr(obj, "phase");
  d.severity = getStr(obj, "severity", "error");
  d.message = getStr(obj, "message");
  d.span = parseSpan(obj->getObject("span"));
  return d;
}

std::unique_ptr<HirExpr> parseExpr(const llvm::json::Object *obj);
HirStmt parseStmt(const llvm::json::Object *obj);

std::vector<HirStmt> parseStmtList(const llvm::json::Array *arr) {
  std::vector<HirStmt> out;
  if (!arr) return out;
  out.reserve(arr->size());
  for (const auto &v : *arr) {
    if (const auto *o = v.getAsObject()) out.push_back(parseStmt(o));
  }
  return out;
}

std::unique_ptr<HirExpr> parseExpr(const llvm::json::Object *obj) {
  if (!obj) return nullptr;
  auto e = std::make_unique<HirExpr>();
  e->kind = getStr(obj, "kind");
  e->type = getStr(obj, "type");
  e->op = getStr(obj, "op");
  e->name = getStr(obj, "name");
  e->target = getStr(obj, "target");
  e->intVal = getStr(obj, "intVal");
  e->floatVal = getStr(obj, "floatVal");
  e->floatBits = getStr(obj, "floatBits");
  e->boolVal = getBool(obj, "boolVal");
  e->strVal = getStr(obj, "strVal");
  if (const auto *cu = obj->getArray("codeUnits")) {
    e->codeUnits.reserve(cu->size());
    for (const auto &v : *cu) {
      if (auto n = v.getAsInteger()) e->codeUnits.push_back(static_cast<uint16_t>(*n & 0xFFFF));
    }
  }
  e->envDepth = getI32(obj, "envDepth");
  e->envSlot = getI32(obj, "envSlot");
  e->fieldIndex = getI32(obj, "fieldIndex");
  e->vtableSlot = getI32(obj, "vtableSlot");
  e->ownerType = getStr(obj, "ownerType");
  e->left = parseExpr(obj->getObject("left"));
  e->right = parseExpr(obj->getObject("right"));
  e->cond = parseExpr(obj->getObject("cond"));
  e->thenExpr = parseExpr(obj->getObject("then"));
  e->elseExpr = parseExpr(obj->getObject("else"));
  e->receiver = parseExpr(obj->getObject("receiver"));
  if (const auto *args = obj->getArray("args")) {
    e->args.reserve(args->size());
    for (const auto &a : *args) {
      e->args.push_back(parseExpr(a.getAsObject()));
    }
  }
  if (const auto *props = obj->getArray("props")) {
    e->props.reserve(props->size());
    for (const auto &p : *props) {
      if (const auto *po = p.getAsObject()) {
        HirObjProp op;
        op.key = getStr(po, "key");
        op.value = parseExpr(po->getObject("value"));
        op.spread = getBool(po, "spread");
        e->props.push_back(std::move(op));
      }
    }
  }
  e->prefix = getBool(obj, "prefix");
  e->optional = getBool(obj, "optional");
  e->delegate = getBool(obj, "delegate");
  e->typeArgs = getStrVec(obj, "typeArgs");
  e->convKind = getStr(obj, "convKind");
  e->span = parseSpan(obj->getObject("span"));
  return e;
}

HirStmt parseStmt(const llvm::json::Object *obj) {
  HirStmt s;
  if (!obj) return s;
  s.kind = getStr(obj, "kind");
  s.name = getStr(obj, "name");
  s.type = getStr(obj, "type");
  s.mutableVar = getBool(obj, "mutable");
  s.captured = getBool(obj, "captured");
  s.envSlot = getI32(obj, "envSlot", s.captured ? 0 : -1);
  if (!s.captured && s.envSlot == 0) s.envSlot = -1;
  s.label = getStr(obj, "label");
  s.expr = parseExpr(obj->getObject("expr"));
  if (const auto *initObj = obj->getObject("init")) {
    s.init = std::make_unique<HirStmt>(parseStmt(initObj));
  }
  s.cond = parseExpr(obj->getObject("cond"));
  s.update = parseExpr(obj->getObject("update"));
  s.thenStmts = parseStmtList(obj->getArray("then"));
  s.elseStmts = parseStmtList(obj->getArray("else"));
  s.body = parseStmtList(obj->getArray("body"));
  if (const auto *cases = obj->getArray("cases")) {
    s.cases.reserve(cases->size());
    for (const auto &c : *cases) {
      if (const auto *co = c.getAsObject()) {
        HirSwitchCase sc;
        sc.test = parseExpr(co->getObject("test"));
        sc.body = parseStmtList(co->getArray("body"));
        sc.span = parseSpan(co->getObject("span"));
        s.cases.push_back(std::move(sc));
      }
    }
  }
  s.catchVar = getStr(obj, "catchVar");
  s.catchType = getStr(obj, "catchType");
  s.hasCatch = getBool(obj, "hasCatch");
  s.catchBody = parseStmtList(obj->getArray("catchBody"));
  s.finallyBody = parseStmtList(obj->getArray("finally"));
  s.iterVars = getStrVec(obj, "iterVars");
  s.iterTypes = getStrVec(obj, "iterTypes");
  s.freshEnv = getBool(obj, "freshEnv");
  s.span = parseSpan(obj->getObject("span"));
  return s;
}

HirField parseField(const llvm::json::Object *obj) {
  HirField f;
  if (!obj) return f;
  f.name = getStr(obj, "name");
  f.type = getStr(obj, "type");
  f.index = getI32(obj, "index");
  f.readonly = getBool(obj, "readonly");
  f.optional = getBool(obj, "optional");
  f.isStatic = getBool(obj, "static");
  f.defaultVal = parseExpr(obj->getObject("defaultVal"));
  f.netSync = getBool(obj, "netSync");
  f.hasNetBits = getBool(obj, "hasNetBits");
  f.netBits = static_cast<uint32_t>(getU64(obj, "netBits"));
  f.hasNetQuantize = getBool(obj, "hasNetQuantize");
  f.quantMin = getF64(obj, "quantMin");
  f.quantMax = getF64(obj, "quantMax");
  f.quantStep = getF64(obj, "quantStep");
  f.span = parseSpan(obj->getObject("span"));
  return f;
}

HirParam parseParam(const llvm::json::Object *obj) {
  HirParam p;
  if (!obj) return p;
  p.name = getStr(obj, "name");
  p.type = getStr(obj, "type");
  p.optional = getBool(obj, "optional");
  p.captured = getBool(obj, "captured");
  p.envSlot = getI32(obj, "envSlot", p.captured ? 0 : -1);
  if (!p.captured && p.envSlot == 0) p.envSlot = -1;
  p.defaultVal = parseExpr(obj->getObject("defaultVal"));
  p.span = parseSpan(obj->getObject("span"));
  return p;
}

HirCapture parseCapture(const llvm::json::Object *obj) {
  HirCapture c;
  if (!obj) return c;
  c.name = getStr(obj, "name");
  c.type = getStr(obj, "type");
  c.slotIndex = getI32(obj, "slotIndex");
  c.mutableVar = getBool(obj, "mutable");
  c.depth = getI32(obj, "depth");
  return c;
}

void writeCanonicalJson(const llvm::json::Value &v, llvm::raw_ostream &os) {
  using Kind = llvm::json::Value::Kind;
  switch (v.kind()) {
  case Kind::Null:
    os << "null";
    return;
  case Kind::Boolean:
    os << (*v.getAsBoolean() ? "true" : "false");
    return;
  case Kind::Number:
    os << v;
    return;
  case Kind::String:
    os << v;
    return;
  case Kind::Array: {
    os << '[';
    const auto *arr = v.getAsArray();
    for (size_t i = 0; i < arr->size(); ++i) {
      if (i > 0) os << ',';
      writeCanonicalJson((*arr)[i], os);
    }
    os << ']';
    return;
  }
  case Kind::Object: {
    os << '{';
    const auto *obj = v.getAsObject();
    std::vector<llvm::StringRef> keys;
    keys.reserve(obj->size());
    for (const auto &kv : *obj) keys.push_back(kv.first);
    std::sort(keys.begin(), keys.end());
    for (size_t i = 0; i < keys.size(); ++i) {
      if (i > 0) os << ',';
      os << llvm::json::Value(keys[i]);
      os << ':';
      writeCanonicalJson(*obj->get(keys[i]), os);
    }
    os << '}';
    return;
  }
  }
}

int hexNibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
  if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
  return -1;
}

} // namespace

void HirProgram::buildIndexes() {
  fnIndexById.clear();
  for (size_t i = 0; i < functions.size(); ++i) fnIndexById[functions[i].id] = i;
  typeIndexById.clear();
  typeIndexByName.clear();
  for (size_t i = 0; i < types.size(); ++i) {
    if (!types[i].id.empty()) typeIndexById[types[i].id] = i;
    if (!types[i].name.empty()) typeIndexByName[types[i].name] = i;
  }
  globalIndexById.clear();
  for (size_t i = 0; i < globals.size(); ++i) globalIndexById[globals[i].id] = i;
}

const HirFunction *HirProgram::findFunction(llvm::StringRef id) const {
  auto it = fnIndexById.find(id.str());
  return it == fnIndexById.end() ? nullptr : &functions[it->second];
}

const HirTypeDecl *HirProgram::findType(llvm::StringRef idOrName) const {
  auto it = typeIndexById.find(idOrName.str());
  if (it != typeIndexById.end()) return &types[it->second];
  auto it2 = typeIndexByName.find(idOrName.str());
  return it2 == typeIndexByName.end() ? nullptr : &types[it2->second];
}

const HirGlobal *HirProgram::findGlobal(llvm::StringRef id) const {
  auto it = globalIndexById.find(id.str());
  return it == globalIndexById.end() ? nullptr : &globals[it->second];
}

bool parseHirProgramJson(llvm::StringRef jsonText, HirProgram &out, std::string &errorOut) {
  // Strip optional UTF-8 BOM.
  if (jsonText.size() >= 3 && static_cast<uint8_t>(jsonText[0]) == 0xEF &&
      static_cast<uint8_t>(jsonText[1]) == 0xBB && static_cast<uint8_t>(jsonText[2]) == 0xBF) {
    jsonText = jsonText.drop_front(3);
  }
  auto parsed = llvm::json::parse(jsonText);
  if (!parsed) {
    errorOut = "[tsfg-unified-parse] invalid HIR JSON: " + llvm::toString(parsed.takeError());
    return false;
  }
  const auto *root = parsed->getAsObject();
  if (!root) {
    errorOut = "[tsfg-unified-parse] expected top-level JSON object";
    return false;
  }
  const llvm::json::Object *progObj = root;
  if (auto status = root->getString("status")) {
    if (*status != "ok") {
      std::string msg = "[tsfg-unified-frontend-error] frontend status='" + status->str() + "'";
      if (const auto *diags = root->getArray("diagnostics"); diags && !diags->empty()) {
        if (const auto *d0 = (*diags)[0].getAsObject()) {
          msg += ": [" + getStr(d0, "code") + "] " + getStr(d0, "message");
        }
      }
      errorOut = std::move(msg);
      return false;
    }
    progObj = root->getObject("program");
    if (!progObj) {
      errorOut = "[tsfg-unified-parse] envelope status=ok missing 'program' field";
      return false;
    }
  }

  out = HirProgram{};
  out.schemaVersion = getStr(progObj, "schemaVersion");
  if (!out.schemaVersion.empty() && out.schemaVersion != "tsfg.hir.v1" &&
      out.schemaVersion != "tsfg.hir.v2") {
    errorOut = "[tsfg-unified-schema] unsupported HIR schemaVersion: " + out.schemaVersion;
    return false;
  }
  out.target = getStr(progObj, "target", "windows-x86_64-msvc");
  out.rootFile = getStr(progObj, "rootFile", "/src/main.ts");
  out.initOrder = getStrVec(progObj, "initOrder");
  out.staticSchemaKey = getStr(progObj, "staticSchemaKey");
  out.staticSchemaHash = getStr(progObj, "staticSchemaHash");
  out.abiHash = getStr(progObj, "abiHash");

  if (const auto *exp = progObj->getObject("exports")) {
    for (const auto &kv : *exp) {
      if (auto s = kv.second.getAsString()) out.exports[kv.first.str()] = s->str();
    }
  }

  if (const auto *mods = progObj->getArray("modules")) {
    for (const auto &m : *mods) {
      if (const auto *mo = m.getAsObject()) {
        HirModule hm;
        hm.path = getStr(mo, "path");
        hm.imports = getStrVec(mo, "imports");
        if (const auto *me = mo->getObject("exports")) {
          for (const auto &kv : *me) {
            if (auto s = kv.second.getAsString()) hm.exports[kv.first.str()] = s->str();
          }
        }
        hm.initFnId = getStr(mo, "initFnId");
        hm.globalIds = getStrVec(mo, "globalIds");
        out.modules.push_back(std::move(hm));
      }
    }
  }

  if (const auto *types = progObj->getArray("types")) {
    for (const auto &t : *types) {
      if (const auto *to = t.getAsObject()) {
        HirTypeDecl td;
        td.id = getStr(to, "id");
        td.name = getStr(to, "name");
        if (td.id.empty() && !td.name.empty()) td.id = td.name;
        td.kind = getStr(to, "kind");
        td.modulePath = getStr(to, "modulePath");
        td.numericTypeId = getI32(to, "numericTypeId");
        td.baseClass = getStr(to, "baseClass");
        td.implements = getStrVec(to, "implements");
        td.isAbi = getBool(to, "isAbi");
        if (const auto *fl = to->getArray("fields")) {
          for (const auto &fv : *fl) td.fields.push_back(parseField(fv.getAsObject()));
        }
        if (const auto *sfl = to->getArray("staticFields")) {
          for (const auto &fv : *sfl) td.staticFields.push_back(parseField(fv.getAsObject()));
        }
        if (const auto *ml = to->getArray("methods")) {
          for (const auto &mv : *ml) {
            if (const auto *mo = mv.getAsObject()) {
              HirMethodSlot ms;
              ms.name = getStr(mo, "name");
              ms.functionId = getStr(mo, "functionId");
              ms.kind = getStr(mo, "kind");
              ms.vtableSlot = getI32(mo, "vtableSlot");
              ms.isOverride = getBool(mo, "override");
              ms.optional = getBool(mo, "optional");
              ms.paramTypes = getStrVec(mo, "paramTypes");
              ms.returnType = getStr(mo, "returnType");
              td.methods.push_back(std::move(ms));
            }
          }
        }
        td.constructorId = getStr(to, "constructorId");
        td.implementingClasses = getStrVec(to, "implementingClasses");
        td.discriminantField = getStr(to, "discriminantField");
        td.discriminantBits = static_cast<uint16_t>(getI32(to, "discriminantBits"));
        if (const auto *vl = to->getArray("variants")) {
          for (const auto &vv : *vl) {
            if (const auto *vo = vv.getAsObject()) {
              HirUnionVariant uv;
              uv.name = getStr(vo, "name");
              uv.tagValue = getI32(vo, "tagValue");
              uv.type = getStr(vo, "type");
              td.variants.push_back(std::move(uv));
            }
          }
        }
        td.layoutHash = getStr(to, "layoutHash");
        td.span = parseSpan(to->getObject("span"));
        out.types.push_back(std::move(td));
      }
    }
  }

  if (const auto *globs = progObj->getArray("globals")) {
    for (const auto &g : *globs) {
      if (const auto *go = g.getAsObject()) {
        HirGlobal hg;
        hg.id = getStr(go, "id");
        hg.name = getStr(go, "name");
        hg.modulePath = getStr(go, "modulePath");
        hg.slotIndex = getI32(go, "slotIndex");
        hg.type = getStr(go, "type");
        hg.mutableVar = getBool(go, "mutable");
        hg.exported = getBool(go, "exported");
        hg.initExpr = parseExpr(go->getObject("initExpr"));
        hg.span = parseSpan(go->getObject("span"));
        out.globals.push_back(std::move(hg));
      }
    }
  }

  if (const auto *fns = progObj->getArray("functions")) {
    for (const auto &f : *fns) {
      if (const auto *fo = f.getAsObject()) {
        HirFunction hf;
        hf.id = getStr(fo, "id");
        hf.name = getStr(fo, "name");
        hf.kind = getStr(fo, "kind");
        hf.modulePath = getStr(fo, "modulePath");
        hf.ownerClass = getStr(fo, "ownerClass");
        hf.parentFnId = getStr(fo, "parentFnId");
        hf.exported = getBool(fo, "exported");
        hf.isAbi = getBool(fo, "isAbi");
        hf.isGenerator = getBool(fo, "isGenerator");
        if (const auto *pl = fo->getArray("params")) {
          for (const auto &pv : *pl) hf.params.push_back(parseParam(pv.getAsObject()));
        }
        hf.returnType = getStr(fo, "returnType", "void");
        if (const auto *cl = fo->getArray("captures")) {
          for (const auto &cv : *cl) hf.captures.push_back(parseCapture(cv.getAsObject()));
        }
        hf.needsEnv = getBool(fo, "needsEnv");
        if (const auto *ol = fo->getArray("ownEnvSlots")) {
          for (const auto &cv : *ol) hf.ownEnvSlots.push_back(parseCapture(cv.getAsObject()));
        }
        hf.markers = getStrVec(fo, "markers");
        hf.effects = getStrVec(fo, "effects");
        hf.directCalls = getStrVec(fo, "directCalls");
        hf.signatureKey = getStr(fo, "signatureKey");
        hf.signatureHash = getStr(fo, "signatureHash");
        hf.effectHash = getStr(fo, "effectHash");
        hf.captureLayoutHash = getStr(fo, "captureLayoutHash");
        if (const auto *ecs = fo->getObject("ecsSystem")) {
          HirEcsSystem es;
          es.name = getStr(ecs, "name");
          es.queryParam = getStr(ecs, "queryParam");
          es.commandParam = getStr(ecs, "commandParam");
          if (const auto *acc = ecs->getArray("accesses")) {
            for (const auto &av : *acc) {
              if (const auto *ao = av.getAsObject()) {
                HirEcsQueryParam qp;
                qp.paramIndex = getI32(ao, "paramIndex");
                qp.component = getStr(ao, "component");
                qp.componentId = getStr(ao, "componentId");
                qp.access = getStr(ao, "access");
                es.accesses.push_back(std::move(qp));
              }
            }
          }
          auto parseFilterVec = [&](llvm::StringRef key, std::vector<HirEcsFilterComponent> &dst) {
            if (const auto *arr = ecs->getArray(key)) {
              for (const auto &fv : *arr) {
                if (const auto *fo2 = fv.getAsObject()) {
                  HirEcsFilterComponent fc;
                  fc.component = getStr(fo2, "component");
                  fc.componentId = getStr(fo2, "componentId");
                  dst.push_back(std::move(fc));
                } else if (auto s = fv.getAsString()) {
                  dst.push_back({s->str(), ""});
                }
              }
            }
          };
          parseFilterVec("withComponents", es.withComponents);
          parseFilterVec("withoutComponents", es.withoutComponents);
          parseFilterVec("changedComponents", es.changedComponents);
          if (const auto *sp = ecs->getArray("scalarParams")) {
            for (const auto &pv : *sp) es.scalarParams.push_back(parseParam(pv.getAsObject()));
          }
          es.stage = getStr(ecs, "stage");
          es.before = getStrVec(ecs, "before");
          es.after = getStrVec(ecs, "after");
          es.onAdd = getStr(ecs, "onAdd");
          es.onRemove = getStr(ecs, "onRemove");
          es.hierarchyRelation = getStr(ecs, "hierarchyRelation");
          parseFilterVec("pairs", es.pairs);
          es.rollbackSafe = getBool(ecs, "rollbackSafe");
          hf.ecsSystem = std::move(es);
        }
        if (const auto *fm = fo->getObject("fnMeta")) {
          HirFnMeta meta;
          meta.isTest = getBool(fm, "isTest");
          meta.testDualTier = getBool(fm, "testDualTier");
          meta.hasMaxFuel = getBool(fm, "hasMaxFuel");
          meta.hasMaxAllocBytes = getBool(fm, "hasMaxAllocBytes");
          meta.isPropertyTest = getBool(fm, "isPropertyTest");
          meta.rollbackSafe = getBool(fm, "rollbackSafe");
          meta.isCoroutine = getBool(fm, "isCoroutine");
          meta.isValueCoroutine = getBool(fm, "isValueCoroutine");
          meta.maxFuel = getU64(fm, "maxFuel");
          meta.maxAllocBytes = getU64(fm, "maxAllocBytes");
          meta.propertyRuns = static_cast<uint32_t>(getU64(fm, "propertyRuns"));
          hf.fnMeta = meta;
        }
        if (const auto *gpu = fo->getObject("gpuKernel")) {
          HirGpuKernel gk;
          gk.name = getStr(gpu, "name");
          gk.workgroupSize = getI32(gpu, "workgroupSize", 1);
          gk.workgroupDims = {gk.workgroupSize, 1, 1};
          if (const auto *dims = gpu->getArray("workgroupDims"); dims && dims->size() == 3) {
            for (size_t di = 0; di < 3; ++di) {
              if (auto v = (*dims)[di].getAsInteger()) {
                gk.workgroupDims[di] = static_cast<int32_t>(*v);
              }
            }
          }
          if (const auto *bl = gpu->getArray("bindings")) {
            for (const auto &bv : *bl) {
              if (const auto *bo = bv.getAsObject()) {
                HirGpuBinding gb;
                gb.paramIndex = getI32(bo, "paramIndex");
                gb.name = getStr(bo, "name");
                gb.binding = getI32(bo, "binding");
                gb.addressSpace = getStr(bo, "addressSpace");
                gb.elementType = getStr(bo, "elementType");
                gk.bindings.push_back(std::move(gb));
              }
            }
          }
          if (const auto *sl = gpu->getArray("sharedBuffers")) {
            for (const auto &sv : *sl) {
              if (const auto *so = sv.getAsObject()) {
                HirGpuWorkgroupShared gs;
                gs.name = getStr(so, "name");
                gs.elementType = getStr(so, "elementType");
                gs.count = getI32(so, "count");
                gs.byteSize = getI32(so, "byteSize");
                gs.span = parseSpan(so->getObject("span"));
                gk.sharedBuffers.push_back(std::move(gs));
              }
            }
          }
          gk.totalSharedBytes = getI32(gpu, "totalSharedBytes", 0);
          hf.gpuKernel = std::move(gk);
        }
        hf.body = parseStmtList(fo->getArray("body"));
        promoteLeadingFastMathSentinel(hf);
        hf.span = parseSpan(fo->getObject("span"));
        out.functions.push_back(std::move(hf));
      }
    }
  }

  if (const auto *diags = progObj->getArray("diagnostics")) {
    for (const auto &d : *diags) out.diagnostics.push_back(parseDiag(d.getAsObject()));
  }

  out.buildIndexes();
  return true;
}

std::array<uint8_t, 32> sha256RawBytes(const uint8_t *data, size_t len) {
  llvm::SHA256 hasher;
  hasher.update(llvm::ArrayRef<uint8_t>(data, len));
  return hasher.final();
}

std::array<uint8_t, 32> sha256Raw(llvm::StringRef data) {
  return sha256RawBytes(reinterpret_cast<const uint8_t *>(data.data()), data.size());
}

std::string sha256Hex(llvm::StringRef data) {
  static constexpr char kHex[] = "0123456789abcdef";
  auto raw = sha256Raw(data);
  std::string out;
  out.reserve(64);
  for (uint8_t b : raw) {
    out.push_back(kHex[(b >> 4) & 0xF]);
    out.push_back(kHex[b & 0xF]);
  }
  return out;
}

std::string sha256Prefixed(llvm::StringRef data) {
  return "sha256:" + sha256Hex(data);
}

std::array<uint8_t, 32> digestOrHash32(llvm::StringRef s) {
  llvm::StringRef hex = s;
  hex.consume_front("sha256:");
  if (hex.size() == 64) {
    std::array<uint8_t, 32> out{};
    bool ok = true;
    for (size_t i = 0; i < 32; ++i) {
      int hi = hexNibble(hex[2 * i]);
      int lo = hexNibble(hex[2 * i + 1]);
      if (hi < 0 || lo < 0) { ok = false; break; }
      out[i] = static_cast<uint8_t>((hi << 4) | lo);
    }
    if (ok) return out;
  }
  return sha256Raw(s);
}

std::string canonicalJson(const llvm::json::Value &val) {
  std::string out;
  llvm::raw_string_ostream os(out);
  writeCanonicalJson(val, os);
  os.flush();
  return out;
}

bool isIntScalarType(llvm::StringRef t) {
  return t == "i8" || t == "u8" || t == "i16" || t == "u16" ||
         t == "i32" || t == "u32" || t == "i64" || t == "u64" ||
         t == "isize" || t == "usize";
}

bool isSignedIntType(llvm::StringRef t) {
  return t == "i8" || t == "i16" || t == "i32" || t == "i64" || t == "isize";
}

int intScalarBits(llvm::StringRef t) {
  if (t == "i8" || t == "u8") return 8;
  if (t == "i16" || t == "u16") return 16;
  if (t == "i32" || t == "u32") return 32;
  if (t == "i64" || t == "u64" || t == "isize" || t == "usize") return 64;
  return 0;
}

bool isFloatScalarType(llvm::StringRef t) {
  return t == "f16" || t == "f32" || t == "f64" || t == "number";
}

bool isNumericType(llvm::StringRef t) {
  return isIntScalarType(t) || isFloatScalarType(t);
}

bool isScalarType(llvm::StringRef t) {
  return isNumericType(t) || t == "bool" || t == "boolean" || t == "void" || t == "undefined" || t == "null";
}

std::string unwrapGenericArg(llvm::StringRef t, llvm::StringRef prefix) {
  if (t.starts_with(prefix) && t.ends_with(">")) {
    return t.slice(prefix.size(), t.size() - 1).str();
  }
  return "";
}

bool isArrayType(llvm::StringRef t) {
  return (t.starts_with("Array<") && t.ends_with(">")) ||
         (t.starts_with("ReadonlyArray<") && t.ends_with(">")) ||
         t.ends_with("[]");
}

bool isFixedArrayType(llvm::StringRef t) {
  std::string elem;
  uint32_t len = 0;
  return parseFixedArrayType(t, elem, len);
}

bool parseFixedArrayType(llvm::StringRef t, std::string &elemOut, uint32_t &lenOut) {
  if (!t.starts_with("FixedArray<") || !t.ends_with(">")) return false;
  llvm::StringRef inner = t.slice(11, t.size() - 1);
  int depth = 0;
  size_t comma = llvm::StringRef::npos;
  for (size_t i = 0; i < inner.size(); ++i) {
    char c = inner[i];
    if (c == '<' || c == '(' || c == '[') depth++;
    else if (c == '>' || c == ')' || c == ']') depth--;
    else if (c == ',' && depth == 0) {
      comma = i;
      break;
    }
  }
  if (comma == llvm::StringRef::npos) return false;
  llvm::StringRef elem = inner.slice(0, comma).trim();
  llvm::StringRef lenStr = inner.slice(comma + 1, inner.size()).trim();
  uint32_t n = 0;
  if (elem.empty() || lenStr.empty() || lenStr.getAsInteger(10, n)) return false;
  if (n < 1u || n > 65536u) return false;
  elemOut = elem.str();
  lenOut = n;
  return true;
}

bool isReadSpanType(llvm::StringRef t) {
  return t.starts_with("ReadSpan<") && t.ends_with(">");
}

bool isMutSpanType(llvm::StringRef t) {
  return t.starts_with("Span<") && t.ends_with(">");
}

bool isSpanType(llvm::StringRef t) {
  return isReadSpanType(t) || isMutSpanType(t);
}

bool isReadScratchSpanType(llvm::StringRef t) {
  return t.starts_with("ReadScratchSpan<") && t.ends_with(">");
}

bool isMutScratchSpanType(llvm::StringRef t) {
  return t.starts_with("ScratchSpan<") && t.ends_with(">");
}

bool isScratchSpanType(llvm::StringRef t) {
  return isReadScratchSpanType(t) || isMutScratchSpanType(t);
}

bool isScratchArenaType(llvm::StringRef t) {
  return t == "ScratchArena";
}

bool isVecMathType(llvm::StringRef t) {
  return t == "Vec2f" || t == "Vec3f" || t == "Vec4f" || t == "Quatf" || t == "Mat4f";
}

bool isByteReaderType(llvm::StringRef t) {
  return t == "ByteReader";
}

bool isByteWriterType(llvm::StringRef t) {
  return t == "ByteWriter";
}

bool isByteViewType(llvm::StringRef t) {
  return isByteReaderType(t) || isByteWriterType(t);
}

bool isStringViewType(llvm::StringRef t) {
  return t == "StringView";
}

bool isStorageReadBufferType(llvm::StringRef t) {
  return t.starts_with("StorageReadBuffer<") && t.ends_with(">");
}

bool isStorageBufferType(llvm::StringRef t) {
  return t.starts_with("StorageBuffer<") && t.ends_with(">");
}

bool isUniformBufferType(llvm::StringRef t) {
  return t.starts_with("UniformBuffer<") && t.ends_with(">");
}

bool isWorkgroupSharedType(llvm::StringRef t) {
  return t.starts_with("WorkgroupShared<") && t.ends_with(">");
}

bool isSimdMathValueType(llvm::StringRef t) {
  return t == "Vec2f" || t == "Vec3f" || t == "Vec4f" || t == "Quatf" || t == "Mat4f";
}

bool isMapType(llvm::StringRef t) {
  return (t.starts_with("Map<") || t.starts_with("ReadonlyMap<")) && t.ends_with(">");
}

bool isSetType(llvm::StringRef t) {
  return (t.starts_with("Set<") || t.starts_with("ReadonlySet<")) && t.ends_with(">");
}

bool isHandleType(llvm::StringRef t) {
  return t.starts_with("Handle<") && t.ends_with(">");
}

bool isFunctionType(llvm::StringRef t) {
  return t.starts_with("fn(") || t.contains("=>");
}

bool isUnionType(llvm::StringRef t) {
  int depth = 0;
  for (char c : t) {
    if (c == '<' || c == '(' || c == '[') depth++;
    else if (c == '>' || c == ')' || c == ']') depth--;
    else if (c == '|' && depth == 0) return true;
  }
  return false;
}

std::string stripNullish(llvm::StringRef t) {
  std::vector<std::string> parts;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= t.size(); ++i) {
    if (i < t.size()) {
      char c = t[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>' || c == ')' || c == ']') depth--;
      else if (c == '|' && depth == 0) {
        auto part = t.slice(start, i).trim();
        if (part != "undefined" && part != "null" && !part.empty()) parts.push_back(part.str());
        start = i + 1;
      }
    } else {
      auto part = t.slice(start, i).trim();
      if (part != "undefined" && part != "null" && !part.empty()) parts.push_back(part.str());
    }
  }
  if (parts.empty()) return t.str();
  std::string out = parts[0];
  for (size_t i = 1; i < parts.size(); ++i) {
    out += "|";
    out += parts[i];
  }
  return out;
}

bool isValueType(llvm::StringRef t, const HirProgram &prog) {
  if (const auto *td = prog.findType(t)) {
    return td->kind == "value" || td->kind == "component";
  }
  return false;
}

namespace {
bool constructorAliasesThisExpr(const HirExpr *e, bool allowDirectPropRecv) {
  if (!e) return false;
  if (e->kind == "this") return !allowDirectPropRecv;
  if (e->kind == "prop_get") return constructorAliasesThisExpr(e->receiver.get(), true);
  if (e->kind == "prop_set") {
    if (constructorAliasesThisExpr(e->receiver.get(), true)) return true;
    return constructorAliasesThisExpr(e->right.get(), false);
  }
  if (e->kind == "assign" && e->left && e->left->kind == "prop_get") {
    if (constructorAliasesThisExpr(e->left->receiver.get(), true)) return true;
    return constructorAliasesThisExpr(e->right.get(), false);
  }
  if (constructorAliasesThisExpr(e->left.get(), false)) return true;
  if (constructorAliasesThisExpr(e->right.get(), false)) return true;
  if (constructorAliasesThisExpr(e->cond.get(), false)) return true;
  if (constructorAliasesThisExpr(e->thenExpr.get(), false)) return true;
  if (constructorAliasesThisExpr(e->elseExpr.get(), false)) return true;
  if (constructorAliasesThisExpr(e->receiver.get(), false)) return true;
  for (const auto &a : e->args) if (constructorAliasesThisExpr(a.get(), false)) return true;
  for (const auto &p : e->props) if (constructorAliasesThisExpr(p.value.get(), false)) return true;
  return false;
}

bool constructorAliasesThisStmts(const std::vector<HirStmt> &stmts);
bool constructorAliasesThisStmt(const HirStmt &s) {
  if (s.kind == "return" && (!s.expr || s.expr->kind == "this")) return false;
  if (constructorAliasesThisExpr(s.expr.get(), false)) return true;
  if (constructorAliasesThisExpr(s.cond.get(), false)) return true;
  if (constructorAliasesThisExpr(s.update.get(), false)) return true;
  if (s.init && constructorAliasesThisStmt(*s.init)) return true;
  if (constructorAliasesThisStmts(s.thenStmts)) return true;
  if (constructorAliasesThisStmts(s.elseStmts)) return true;
  if (constructorAliasesThisStmts(s.body)) return true;
  for (const auto &c : s.cases) {
    if (constructorAliasesThisExpr(c.test.get(), false)) return true;
    if (constructorAliasesThisStmts(c.body)) return true;
  }
  if (constructorAliasesThisStmts(s.catchBody)) return true;
  if (constructorAliasesThisStmts(s.finallyBody)) return true;
  return false;
}
bool constructorAliasesThisStmts(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) if (constructorAliasesThisStmt(s)) return true;
  return false;
}

bool typeMatchesWatchedValueSet(llvm::StringRef rawTy, const std::set<std::string> &watched, const HirProgram &prog) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (t.empty() || t == "any" || t == "unknown") return true;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= t.size(); ++i) {
    if (i < t.size()) {
      char c = t[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>' || c == ')' || c == ']') depth--;
      else if (c == '|' && depth == 0) {
        auto arm = t.slice(start, i).trim();
        if (arm == "any" || arm == "unknown") return true;
        if (const auto *td = prog.findType(arm)) {
          if (watched.count(td->id)) return true;
        }
        start = i + 1;
      }
    } else {
      auto arm = t.slice(start, i).trim();
      if (arm == "any" || arm == "unknown") return true;
      if (const auto *td = prog.findType(arm)) {
        if (watched.count(td->id)) return true;
      }
    }
  }
  return false;
}

bool exprMutatesWatchedValue(const HirExpr *e, const std::set<std::string> &watched,
                             const HirProgram &prog, bool allowCtorThisInit,
                             llvm::StringRef fnOwnerClass) {
  if (!e) return false;
  const HirExpr *mutProp = nullptr;
  if (e->kind == "prop_set") {
    mutProp = e;
  } else if ((e->kind == "assign" || e->kind == "update" ||
              (e->kind == "unary" && (e->op == "++" || e->op == "--"))) &&
             e->left && (e->left->kind == "prop_get" || e->left->kind == "opt_prop")) {
    mutProp = e->left.get();
  }
  if (mutProp) {
    bool isThisRecv = mutProp->receiver && mutProp->receiver->kind == "this";
    bool isSafeCtorInit = allowCtorThisInit && isThisRecv;
    if (!isSafeCtorInit) {
      llvm::StringRef recvTy = mutProp->receiver ? llvm::StringRef(mutProp->receiver->type) : llvm::StringRef();
      if (recvTy.empty() && isThisRecv) recvTy = fnOwnerClass;
      if (!mutProp->ownerType.empty() && typeMatchesWatchedValueSet(mutProp->ownerType, watched, prog)) return true;
      if (!recvTy.empty() && typeMatchesWatchedValueSet(recvTy, watched, prog)) return true;
      if (mutProp->ownerType.empty() && recvTy.empty()) return true;
    }
  }
  if (exprMutatesWatchedValue(e->left.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (exprMutatesWatchedValue(e->right.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (exprMutatesWatchedValue(e->cond.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (exprMutatesWatchedValue(e->thenExpr.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (exprMutatesWatchedValue(e->elseExpr.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (exprMutatesWatchedValue(e->receiver.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  for (const auto &a : e->args) if (exprMutatesWatchedValue(a.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  for (const auto &p : e->props) if (exprMutatesWatchedValue(p.value.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  return false;
}

bool stmtsMutateWatchedValue(const std::vector<HirStmt> &stmts, const std::set<std::string> &watched,
                             const HirProgram &prog, bool allowCtorThisInit,
                             llvm::StringRef fnOwnerClass);
bool stmtMutatesWatchedValue(const HirStmt &s, const std::set<std::string> &watched,
                             const HirProgram &prog, bool allowCtorThisInit,
                             llvm::StringRef fnOwnerClass) {
  if (exprMutatesWatchedValue(s.expr.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (exprMutatesWatchedValue(s.cond.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (exprMutatesWatchedValue(s.update.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (s.init && stmtMutatesWatchedValue(*s.init, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (stmtsMutateWatchedValue(s.thenStmts, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (stmtsMutateWatchedValue(s.elseStmts, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (stmtsMutateWatchedValue(s.body, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  for (const auto &c : s.cases) {
    if (exprMutatesWatchedValue(c.test.get(), watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
    if (stmtsMutateWatchedValue(c.body, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  }
  if (stmtsMutateWatchedValue(s.catchBody, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  if (stmtsMutateWatchedValue(s.finallyBody, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  return false;
}
bool stmtsMutateWatchedValue(const std::vector<HirStmt> &stmts, const std::set<std::string> &watched,
                             const HirProgram &prog, bool allowCtorThisInit,
                             llvm::StringRef fnOwnerClass) {
  for (const auto &s : stmts) if (stmtMutatesWatchedValue(s, watched, prog, allowCtorThisInit, fnOwnerClass)) return true;
  return false;
}

void collectNestedValueTypes(const HirTypeDecl *td, const HirProgram &prog, std::set<std::string> &out) {
  if (!td || !out.insert(td->id).second) return;
  for (const auto &f : td->fields) {
    std::string ft = stripNullish(f.type);
    if (const auto *ftd = prog.findType(ft)) {
      if (ftd->kind == "value" || ftd->kind == "component") {
        collectNestedValueTypes(ftd, prog, out);
      }
    }
  }
}
} // namespace

void HirProgram::freezeImmutableValueTypes() {
  if (hasFrozenValueImmutability) return;
  immutableValueTypeIds.clear();
  std::set<std::string> allCtorIds;
  for (const auto &t : types) {
    if (!t.constructorId.empty()) allCtorIds.insert(t.constructorId);
  }
  for (const auto &td : types) {
    if (td.kind != "value" && td.kind != "component") continue;
    std::set<std::string> watched;
    collectNestedValueTypes(&td, *this, watched);
    bool mutated = false;
    for (const auto &fn : functions) {
      bool allowCtorThis = (fn.kind == "constructor" || allCtorIds.count(fn.id) != 0) &&
                           !constructorAliasesThisStmts(fn.body);
      if (stmtsMutateWatchedValue(fn.body, watched, *this, allowCtorThis, fn.ownerClass)) {
        mutated = true;
        break;
      }
    }
    if (!mutated) {
      immutableValueTypeIds.insert(td.id);
    }
  }
  hasFrozenValueImmutability = true;
}

bool valueTypeNeedsDefensiveClone(llvm::StringRef t, const HirExpr *srcExpr, const HirProgram &prog) {
  if (!isValueType(t, prog)) return false;
  if (srcExpr) {
    if (srcExpr->kind == "new" || srcExpr->kind == "object_lit" || srcExpr->kind == "obj_lit") return false;
    if ((srcExpr->kind == "call" || srcExpr->kind == "method_call" || srcExpr->kind == "super_method") &&
        !llvm::StringRef(srcExpr->target).starts_with("extern:")) {
      return false;
    }
  }
  const auto *td = prog.findType(t);
  if (!td) return false;
  if (prog.hasFrozenValueImmutability) {
    return prog.immutableValueTypeIds.count(td->id) == 0;
  }
  std::set<std::string> watched;
  collectNestedValueTypes(td, prog, watched);
  for (const auto &fn : prog.functions) {
    bool allowCtorThis = (fn.kind == "constructor") && !constructorAliasesThisStmts(fn.body);
    if (stmtsMutateWatchedValue(fn.body, watched, prog, allowCtorThis, fn.ownerClass)) return true;
  }
  return false;
}

bool isManagedRefType(llvm::StringRef t, const HirProgram &prog) {
  if (t == "string" || isArrayType(t) || isMapType(t) || isSetType(t) || isFunctionType(t)) return true;
  if (const auto *td = prog.findType(t)) {
    return td->kind == "class" || td->kind == "interface" || td->kind == "struct_lit" || td->kind == "tuple";
  }
  return t.starts_with("type:");
}

uint64_t parseFloat64Bits(const HirExpr &expr) {
  if (expr.floatBits.size() == 16) {
    uint64_t bits = 0;
    if (!llvm::StringRef(expr.floatBits).getAsInteger(16, bits)) return bits;
  }
  if (expr.floatBits.size() == 8) {
    uint32_t bits32 = 0;
    if (!llvm::StringRef(expr.floatBits).getAsInteger(16, bits32)) {
      float f = 0.0f;
      std::memcpy(&f, &bits32, sizeof(f));
      double d = static_cast<double>(f);
      uint64_t bits64 = 0;
      std::memcpy(&bits64, &d, sizeof(bits64));
      return bits64;
    }
  }
  double d = 0.0;
  if (!expr.floatVal.empty()) {
    if (expr.floatVal == "NaN") return 0x7ff8000000000000ULL;
    if (expr.floatVal == "Infinity" || expr.floatVal == "+Infinity") return 0x7ff0000000000000ULL;
    if (expr.floatVal == "-Infinity") return 0xfff0000000000000ULL;
    d = std::strtod(expr.floatVal.c_str(), nullptr);
  } else if (!expr.intVal.empty()) {
    d = std::strtod(expr.intVal.c_str(), nullptr);
  }
  if (std::isnan(d)) return 0x7ff8000000000000ULL;
  uint64_t bits = 0;
  std::memcpy(&bits, &d, sizeof(bits));
  return bits;
}

uint32_t parseFloat32Bits(const HirExpr &expr) {
  if (expr.floatBits.size() == 8) {
    uint32_t bits = 0;
    if (!llvm::StringRef(expr.floatBits).getAsInteger(16, bits)) return bits;
  }
  if (expr.floatBits.size() == 16) {
    uint64_t bits64 = parseFloat64Bits(expr);
    double d = 0.0;
    std::memcpy(&d, &bits64, sizeof(d));
    float f = static_cast<float>(d);
    if (std::isnan(f)) return 0x7fc00000U;
    uint32_t bits32 = 0;
    std::memcpy(&bits32, &f, sizeof(bits32));
    return bits32;
  }
  float f = 0.0f;
  if (!expr.floatVal.empty()) {
    if (expr.floatVal == "NaN") return 0x7fc00000U;
    if (expr.floatVal == "Infinity" || expr.floatVal == "+Infinity") return 0x7f800000U;
    if (expr.floatVal == "-Infinity") return 0xff800000U;
    f = static_cast<float>(std::strtod(expr.floatVal.c_str(), nullptr));
  } else if (!expr.intVal.empty()) {
    f = static_cast<float>(std::strtod(expr.intVal.c_str(), nullptr));
  }
  if (std::isnan(f)) return 0x7fc00000U;
  uint32_t bits = 0;
  std::memcpy(&bits, &f, sizeof(bits));
  return bits;
}

uint32_t parseFloat16AsF32Bits(const HirExpr &expr) {
  auto halfToCanonF32Bits = [](llvm::APFloat hf) -> uint32_t {
    if (hf.isNaN()) return 0x7fc00000U;
    bool loses = false;
    hf.convert(llvm::APFloat::IEEEsingle(), llvm::APFloat::rmNearestTiesToEven, &loses);
    return static_cast<uint32_t>(hf.bitcastToAPInt().getZExtValue());
  };
  if (expr.floatBits.size() == 4) {
    uint32_t bits16 = 0;
    if (!llvm::StringRef(expr.floatBits).getAsInteger(16, bits16)) {
      return halfToCanonF32Bits(llvm::APFloat(llvm::APFloat::IEEEhalf(), llvm::APInt(16, bits16)));
    }
  }
  uint64_t bits64 = parseFloat64Bits(expr);
  llvm::APFloat df(llvm::APFloat::IEEEdouble(), llvm::APInt(64, bits64));
  if (df.isNaN()) return 0x7fc00000U;
  bool loses = false;
  df.convert(llvm::APFloat::IEEEhalf(), llvm::APFloat::rmNearestTiesToEven, &loses);
  return halfToCanonF32Bits(df);
}

static uint64_t parseIntegerPrefix(llvm::StringRef s, bool *outNeg) {
  s = s.trim();
  bool neg = false;
  if (s.consume_front("-")) neg = true;
  else s.consume_front("+");
  if (outNeg) *outNeg = neg;
  unsigned radix = 10;
  if (s.consume_front_insensitive("0x")) radix = 16;
  else if (s.consume_front_insensitive("0b")) radix = 2;
  else if (s.consume_front_insensitive("0o")) radix = 8;
  uint64_t acc = 0;
  for (char c : s) {
    unsigned d = 255;
    if (c >= '0' && c <= '9') d = static_cast<unsigned>(c - '0');
    else if (c >= 'a' && c <= 'f') d = 10u + static_cast<unsigned>(c - 'a');
    else if (c >= 'A' && c <= 'F') d = 10u + static_cast<unsigned>(c - 'A');
    if (d >= radix) break;
    acc = acc * radix + d;
  }
  return acc;
}

int64_t parseInt64Val(llvm::StringRef s) {
  if (s.empty()) return 0;
  int64_t v = 0;
  if (!s.getAsInteger(0, v)) return v;
  uint64_t u = 0;
  if (!s.getAsInteger(0, u)) return static_cast<int64_t>(u);
  bool neg = false;
  uint64_t mag = parseIntegerPrefix(s, &neg);
  return neg ? static_cast<int64_t>(0ULL - mag) : static_cast<int64_t>(mag);
}

uint64_t parseUint64Val(llvm::StringRef s) {
  if (s.empty()) return 0;
  uint64_t u = 0;
  if (!s.getAsInteger(0, u)) return u;
  int64_t v = 0;
  if (!s.getAsInteger(0, v)) return static_cast<uint64_t>(v);
  bool neg = false;
  uint64_t mag = parseIntegerPrefix(s, &neg);
  return neg ? (0ULL - mag) : mag;
}

std::vector<uint16_t> utf8ToUtf16(llvm::StringRef s) {
  std::vector<uint16_t> out;
  size_t i = 0;
  const auto *p = reinterpret_cast<const uint8_t *>(s.data());
  while (i < s.size()) {
    uint32_t cp = 0;
    uint8_t b0 = p[i];
    if (b0 < 0x80) {
      cp = b0;
      i += 1;
    } else if ((b0 & 0xE0) == 0xC0 && i + 1 < s.size()) {
      cp = ((b0 & 0x1F) << 6) | (p[i + 1] & 0x3F);
      i += 2;
    } else if ((b0 & 0xF0) == 0xE0 && i + 2 < s.size()) {
      cp = ((b0 & 0x0F) << 12) | ((p[i + 1] & 0x3F) << 6) | (p[i + 2] & 0x3F);
      i += 3;
    } else if ((b0 & 0xF8) == 0xF0 && i + 3 < s.size()) {
      cp = ((b0 & 0x07) << 18) | ((p[i + 1] & 0x3F) << 12) | ((p[i + 2] & 0x3F) << 6) | (p[i + 3] & 0x3F);
      i += 4;
    } else {
      cp = 0xFFFD;
      i += 1;
    }
    if (cp <= 0xFFFF) {
      out.push_back(static_cast<uint16_t>(cp));
    } else {
      cp -= 0x10000;
      out.push_back(static_cast<uint16_t>(0xD800 + (cp >> 10)));
      out.push_back(static_cast<uint16_t>(0xDC00 + (cp & 0x3FF)));
    }
  }
  return out;
}

uint32_t wideVecVregSlotsForType(llvm::StringRef rawType) {
  llvm::StringRef t = rawType.trim();
  t.consume_front("ro:");
  if (t == "Vec3f" || t == "Vec4f" || t == "Quatf") return 1u;
  if (t == "Mat4f") return 4u;
  return 0u;
}

static bool isSingleNullOrRefUnion(llvm::StringRef rawType, bool &outNullable) {
  outNullable = false;
  llvm::StringRef t = rawType.trim();
  if (t.empty() || t == "any" || t == "unknown") return false;
  if (!isUnionType(t)) return true;
  bool sawNull = false;
  llvm::StringRef nonNullArm;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= t.size(); ++i) {
    if (i < t.size()) {
      char c = t[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && t[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') depth--;
      else if (c != '|' || depth != 0) continue;
    }
    llvm::StringRef arm = t.slice(start, i).trim();
    start = i + 1;
    if (arm.empty()) continue;
    if (arm == "null") {
      sawNull = true;
    } else if (arm == "undefined" || arm == "void" || arm == "any" || arm == "unknown") {
      return false;
    } else if (nonNullArm.empty()) {
      nonNullArm = arm;
    } else {
      return false;
    }
  }
  if (!sawNull || nonNullArm.empty()) return false;
  llvm::StringRef clean = nonNullArm;
  clean.consume_front("ro:");
  if (isScalarType(clean) || isVecMathType(clean) || isScratchSpanType(clean) ||
      isByteReaderType(clean) || isByteWriterType(clean) || isHandleType(clean) ||
      clean == "Entity" || clean == "fx32" || clean == "fx64" ||
      clean == "Vec2fx" || clean == "Vec3fx") {
    return false;
  }
  outNullable = true;
  return true;
}

static bool isUnsupportedUnboxedBridgeType(llvm::StringRef rawType) {
  llvm::StringRef t = rawType.trim();
  t.consume_front("ro:");
  t = t.trim();
  return t == "Vec2fx" || t == "Vec3fx";
}

FnUnboxedBridgeMeta classifyFnUnboxedBridge(const HirProgram &prog, uint32_t fnIdx,
                                            bool expectsEnv, llvm::StringRef staticPrefix) {
  FnUnboxedBridgeMeta meta;
  if (fnIdx >= prog.functions.size()) return meta;
  const HirFunction &fn = prog.functions[fnIdx];
  if (fn.kind != "function" && fn.kind != "static_method") return meta;
  if (fn.ecsSystem.has_value() || fn.gpuKernel.has_value()) return meta;
  if (fn.isInterpreted() || fn.isCoroutine()) return meta;
  if (expectsEnv || fn.needsEnv || !fn.captures.empty()) return meta;
  if (fn.params.size() > 16) return meta;

  uint32_t scalarCount = 0;
  uint32_t vregCount = 0;
  for (const auto &p : fn.params) {
    if (p.optional || p.defaultVal != nullptr) return meta;
    if (isUnsupportedUnboxedBridgeType(p.type)) return meta;
    bool nullable = false;
    if (!isSingleNullOrRefUnion(p.type, nullable)) return meta;
    uint32_t vs = wideVecVregSlotsForType(p.type);
    if (vs > 0u) {
      vregCount += vs;
    } else {
      scalarCount += 1u;
    }
  }

  uint32_t retVregSlots = 0;
  llvm::StringRef retTy = llvm::StringRef(fn.returnType).trim();
  if (retTy != "void" && retTy != "undefined") {
    if (isUnsupportedUnboxedBridgeType(retTy)) return meta;
    bool retNullable = false;
    if (!isSingleNullOrRefUnion(retTy, retNullable)) return meta;
    retVregSlots = wideVecVregSlotsForType(retTy);
  }

  meta.eligible = true;
  meta.scalarArgCount = scalarCount;
  meta.vregArgCount = vregCount;
  meta.vregRetSlots = retVregSlots;
  meta.unboxedSymbol = staticPrefix.empty()
                           ? ("__tsfg_ub_fn_" + std::to_string(fnIdx))
                           : (staticPrefix.str() + "ub_fn_" + std::to_string(fnIdx));
  return meta;
}

namespace {

struct FnSemIndex {
  std::map<std::string, uint32_t> staticFieldSlots;
  std::map<std::string, std::vector<std::string>> subclassesByBase;
  std::map<std::string, uint32_t> fnIdxById;

  explicit FnSemIndex(const HirProgram &prog) {
    uint32_t totalGlobals = static_cast<uint32_t>(prog.globals.size());
    for (const auto &g : prog.globals) {
      if (g.slotIndex >= 0 && static_cast<uint32_t>(g.slotIndex) + 1u > totalGlobals) {
        totalGlobals = static_cast<uint32_t>(g.slotIndex) + 1u;
      }
    }
    for (const auto &td : prog.types) {
      if (!td.baseClass.empty()) subclassesByBase[td.baseClass].push_back(td.id);
      for (const auto &sf : td.staticFields) {
        staticFieldSlots[td.id + "#" + sf.name] = totalGlobals++;
      }
    }
    for (size_t i = 0; i < prog.functions.size(); ++i) {
      fnIdxById[prog.functions[i].id] = static_cast<uint32_t>(i);
    }
  }

  void collectDescendants(const HirProgram &prog, const std::string &rootId,
                          std::set<std::string> &visited,
                          std::vector<const HirTypeDecl *> &out) const {
    if (rootId.empty() || !visited.insert(rootId).second) return;
    if (const HirTypeDecl *td = prog.findType(rootId)) {
      out.push_back(td);
      if (td->kind == "interface") {
        for (const auto &implId : td->implementingClasses) {
          collectDescendants(prog, implId, visited, out);
        }
      }
    }
    auto it = subclassesByBase.find(rootId);
    if (it != subclassesByBase.end()) {
      for (const auto &subId : it->second) {
        collectDescendants(prog, subId, visited, out);
      }
    }
  }
};

struct FnSemHasher {
  const HirProgram &prog;
  const FnSemIndex &idx;
  std::string buf;
  std::vector<std::map<std::string, uint32_t>> varScopes;
  std::vector<std::map<std::string, uint32_t>> labelScopes;
  uint32_t nextVarId = 0;
  uint32_t nextLabelId = 0;
  std::set<std::string> refTypeLayouts;
  std::set<uint32_t> calleeIndices;

  FnSemHasher(const HirProgram &p, const FnSemIndex &ix) : prog(p), idx(ix) {
    buf.reserve(2048);
    static constexpr const char kDomain[] = "tsfg.fn-sem.v1";
    buf.append(kDomain, sizeof(kDomain)); // includes trailing NUL
    varScopes.emplace_back();
    labelScopes.emplace_back();
  }

  void putByte(uint8_t b) { buf.push_back(static_cast<char>(b)); }
  void putBool(bool v) { putByte(v ? 1u : 0u); }
  void putU32(uint32_t v) {
    for (int i = 0; i < 4; ++i) putByte(static_cast<uint8_t>((v >> (i * 8)) & 0xFFu));
  }
  void putI32(int32_t v) { putU32(static_cast<uint32_t>(v)); }
  void putU64(uint64_t v) {
    for (int i = 0; i < 8; ++i) putByte(static_cast<uint8_t>((v >> (i * 8)) & 0xFFu));
  }
  void putStr(llvm::StringRef s) {
    putU32(static_cast<uint32_t>(s.size()));
    buf.append(s.data(), s.size());
  }

  void recordTypeRef(llvm::StringRef raw) {
    llvm::StringRef t = raw.trim();
    if (t.empty()) return;
    t.consume_front("ro:");
    if (const HirTypeDecl *td = prog.findType(t)) {
      if (!td->layoutHash.empty()) {
        refTypeLayouts.insert(td->id + "=" + td->layoutHash);
      } else {
        refTypeLayouts.insert(td->id + ":fields=" + std::to_string(td->fields.size()));
      }
      return;
    }
    size_t lt = t.find('<');
    if (lt != llvm::StringRef::npos && t.ends_with(">")) {
      recordTypeRef(t.slice(0, lt));
      recordTypeRef(t.slice(lt + 1, t.size() - 1));
      return;
    }
    if (t.ends_with("[]")) {
      recordTypeRef(t.drop_back(2));
      return;
    }
    if (t.find('|') != llvm::StringRef::npos) {
      int depth = 0;
      size_t start = 0;
      for (size_t i = 0; i <= t.size(); ++i) {
        if (i < t.size()) {
          char c = t[i];
          if (c == '<' || c == '(' || c == '[') depth++;
          else if (c == '>') {
            if (!(i > 0 && t[i - 1] == '-')) depth--;
          } else if (c == ')' || c == ']') depth--;
          else if (c != '|' || depth != 0) continue;
        }
        recordTypeRef(t.slice(start, i));
        start = i + 1;
      }
    }
  }

  void putType(llvm::StringRef t) {
    llvm::StringRef trimmed = t.trim();
    putStr(trimmed);
    recordTypeRef(trimmed);
  }

  uint32_t bindVar(const std::string &name) {
    if (name.empty()) return 0xFFFFFFFFu;
    uint32_t id = nextVarId++;
    varScopes.back()[name] = id;
    return id;
  }

  void putVarRef(const std::string &name) {
    for (auto it = varScopes.rbegin(); it != varScopes.rend(); ++it) {
      auto fit = it->find(name);
      if (fit != it->end()) {
        putByte('V');
        putU32(fit->second);
        return;
      }
    }
    putByte('U');
    putStr(name);
  }

  uint32_t bindLabel(const std::string &label) {
    if (label.empty()) return 0xFFFFFFFFu;
    uint32_t id = nextLabelId++;
    labelScopes.back()[label] = id;
    return id;
  }

  void putLabelRef(const std::string &label) {
    if (label.empty()) {
      putByte(0);
      return;
    }
    for (auto it = labelScopes.rbegin(); it != labelScopes.rend(); ++it) {
      auto fit = it->find(label);
      if (fit != it->end()) {
        putByte('L');
        putU32(fit->second);
        return;
      }
    }
    putByte('N');
    putStr(label);
  }

  void recordCalleeId(llvm::StringRef fnId) {
    if (fnId.empty()) return;
    auto it = idx.fnIdxById.find(fnId.str());
    if (it != idx.fnIdxById.end()) calleeIndices.insert(it->second);
  }

  void hashTypeAndCha(llvm::StringRef rawType, llvm::StringRef methodName,
                      int32_t vtableSlot, bool includeCha, bool includeCtor) {
    llvm::StringRef t = rawType.trim();
    t.consume_front("ro:");
    t = t.trim();
    if (t.empty()) return;
    const HirTypeDecl *td = prog.findType(t);
    if (!td && isUnionType(t)) {
      std::string stripped = stripNullish(t);
      td = prog.findType(llvm::StringRef(stripped).trim());
    }
    if (!td) return;
    putByte('T');
    putI32(td->numericTypeId);
    putStr(td->id);
    putStr(td->layoutHash);
    putU32(static_cast<uint32_t>(td->fields.size()));
    for (const auto &f : td->fields) {
      putI32(f.index);
      putStr(f.name);
      putType(f.type);
      putBool(f.readonly);
    }
    if (includeCtor && !td->constructorId.empty()) {
      putByte('K');
      putStr(td->constructorId);
      recordCalleeId(td->constructorId);
    }
    if (!includeCha) return;
    std::set<std::string> visited;
    std::vector<const HirTypeDecl *> desc;
    idx.collectDescendants(prog, td->id, visited, desc);
    std::sort(desc.begin(), desc.end(), [](const HirTypeDecl *a, const HirTypeDecl *b) {
      if (a->numericTypeId != b->numericTypeId) return a->numericTypeId < b->numericTypeId;
      return a->id < b->id;
    });
    putByte('C');
    putU32(static_cast<uint32_t>(desc.size()));
    for (const HirTypeDecl *d : desc) {
      putI32(d->numericTypeId);
      putStr(d->id);
      if (d->kind == "interface") continue;
      for (const auto &m : d->methods) {
        const bool matchName = !methodName.empty() && m.name == methodName;
        const bool matchSlot = vtableSlot >= 0 && m.vtableSlot == vtableSlot;
        if (matchName || matchSlot) {
          putByte('M');
          putI32(m.vtableSlot);
          putStr(m.name);
          putStr(m.functionId);
          recordCalleeId(m.functionId);
        }
      }
    }
  }

  void hashExpr(const HirExpr *e) {
    if (!e) {
      putByte(0);
      return;
    }
    putByte(1);
    putStr(e->kind);
    putType(e->type);
    putStr(e->op);
    // Alpha-normalize local variable references & loop label targets; keep member/property names.
    if (e->kind == "local" || e->kind == "var_ref") {
      putVarRef(e->name);
    } else if (e->kind == "scratch_scope") {
      putU32(0);
    } else {
      putStr(e->name);
    }
    putStr(e->target);
    if (e->kind == "global") {
      if (const auto *g = prog.findGlobal(e->target)) {
        putByte('G');
        putI32(g->slotIndex);
        putType(g->type);
        putBool(g->mutableVar);
      } else if (auto sit = idx.staticFieldSlots.find(e->target); sit != idx.staticFieldSlots.end()) {
        putByte('S');
        putU32(sit->second);
      } else {
        putByte('?');
      }
    } else if (e->kind == "call" || e->kind == "fn_ref" || e->kind == "closure") {
      recordCalleeId(e->target);
    } else if (e->kind == "new_obj") {
      llvm::StringRef tyKey = !e->target.empty() ? llvm::StringRef(e->target) : llvm::StringRef(e->type);
      hashTypeAndCha(tyKey, "", -1, true, true);
    } else if (e->kind == "instanceof") {
      llvm::StringRef tyKey = !e->target.empty() ? llvm::StringRef(e->target) : llvm::StringRef(e->ownerType);
      hashTypeAndCha(tyKey, "", -1, true, false);
    } else if (e->kind == "field_get" || e->kind == "field_set") {
      llvm::StringRef tyKey = !e->ownerType.empty()
                                  ? llvm::StringRef(e->ownerType)
                                  : (e->receiver ? llvm::StringRef(e->receiver->type) : llvm::StringRef(""));
      hashTypeAndCha(tyKey, "", -1, false, false);
    } else if (e->kind == "method_call") {
      recordCalleeId(e->target);
      llvm::StringRef tyKey = !e->ownerType.empty()
                                  ? llvm::StringRef(e->ownerType)
                                  : (e->receiver ? llvm::StringRef(e->receiver->type) : llvm::StringRef(""));
      hashTypeAndCha(tyKey, e->name, e->vtableSlot, true, false);
      if (e->receiver && !e->receiver->type.empty() && e->receiver->type != e->ownerType) {
        hashTypeAndCha(e->receiver->type, e->name, e->vtableSlot, true, false);
      }
    }
    putStr(e->intVal);
    if (!e->floatBits.empty()) {
      putByte('B');
      std::string lowerBits = llvm::StringRef(e->floatBits).lower();
      putStr(lowerBits);
    } else if (!e->floatVal.empty()) {
      putByte('F');
      putStr(e->floatVal);
    } else {
      putByte('0');
    }
    putBool(e->boolVal);
    if (!e->codeUnits.empty()) {
      putByte('U');
      putU32(static_cast<uint32_t>(e->codeUnits.size()));
      for (uint16_t cu : e->codeUnits) {
        putByte(static_cast<uint8_t>(cu & 0xFFu));
        putByte(static_cast<uint8_t>((cu >> 8) & 0xFFu));
      }
    } else {
      putByte('S');
      putStr(e->strVal);
    }
    putI32(e->envDepth);
    putI32(e->envSlot);
    putI32(e->fieldIndex);
    putI32(e->vtableSlot);
    putType(e->ownerType);
    putBool(e->prefix);
    putBool(e->optional);
    putBool(e->delegate);
    putStr(e->convKind);
    putU32(static_cast<uint32_t>(e->typeArgs.size()));
    for (const auto &ta : e->typeArgs) putType(ta);
    hashExpr(e->left.get());
    hashExpr(e->right.get());
    hashExpr(e->cond.get());
    hashExpr(e->thenExpr.get());
    hashExpr(e->elseExpr.get());
    hashExpr(e->receiver.get());
    putU32(static_cast<uint32_t>(e->args.size()));
    for (const auto &a : e->args) hashExpr(a.get());
    putU32(static_cast<uint32_t>(e->props.size()));
    for (const auto &p : e->props) {
      putStr(p.key);
      putBool(p.spread);
      hashExpr(p.value.get());
    }
  }

  void hashStmts(const std::vector<HirStmt> &stmts) {
    putU32(static_cast<uint32_t>(stmts.size()));
    for (const auto &s : stmts) hashStmt(s);
  }

  void hashStmt(const HirStmt &s) {
    putStr(s.kind);
    putType(s.type);
    putBool(s.mutableVar);
    putBool(s.captured);
    putI32(s.envSlot);
    putBool(s.freshEnv);
    putBool(s.hasCatch);

    if (s.kind == "break" || s.kind == "continue") {
      putLabelRef(s.label);
    } else if (!s.label.empty()) {
      labelScopes.emplace_back();
      putU32(bindLabel(s.label));
    } else {
      putByte(0);
    }

    const bool pushBlockScope = (s.kind == "block" || s.kind == "for" || s.kind == "for_of" ||
                                 s.kind == "while" || s.kind == "do_while" || s.kind == "if" ||
                                 s.kind == "switch" || s.kind == "try" || s.kind == "scratch_scope" ||
                                 s.kind == "ecs_for_query");
    if (pushBlockScope) varScopes.emplace_back();

    // Evaluate initializer expression before binding new var name (JS/TS TDZ ordering).
    hashExpr(s.expr.get());
    if (s.init) {
      putByte(1);
      hashStmt(*s.init);
    } else {
      putByte(0);
    }

    if (s.kind == "var" || s.kind == "scratch_scope") {
      putU32(bindVar(s.name));
    } else if (s.kind == "coro_label") {
      putStr(s.name);
    } else {
      putByte(0);
    }

    hashExpr(s.cond.get());
    hashExpr(s.update.get());
    hashStmts(s.thenStmts);
    hashStmts(s.elseStmts);
    putU32(static_cast<uint32_t>(s.iterVars.size()));
    for (size_t i = 0; i < s.iterVars.size(); ++i) {
      putU32(bindVar(s.iterVars[i]));
      if (i < s.iterTypes.size()) putType(s.iterTypes[i]);
      else putStr("");
    }
    hashStmts(s.body);
    putU32(static_cast<uint32_t>(s.cases.size()));
    for (const auto &c : s.cases) {
      hashExpr(c.test.get());
      hashStmts(c.body);
    }
    if (s.hasCatch) {
      varScopes.emplace_back();
      putU32(bindVar(s.catchVar));
      putType(s.catchType);
      hashStmts(s.catchBody);
      varScopes.pop_back();
    }
    hashStmts(s.finallyBody);

    if (pushBlockScope) varScopes.pop_back();
    if (s.kind != "break" && s.kind != "continue" && !s.label.empty()) labelScopes.pop_back();
  }

  std::string finalize(const HirFunction &fn) {
    putStr(fn.kind);
    putBool(fn.isAbi);
    putBool(fn.isGenerator);
    putBool(fn.needsEnv);
    putType(fn.returnType);

    std::vector<std::string> sortedMarkers = fn.markers;
    std::sort(sortedMarkers.begin(), sortedMarkers.end());
    putU32(static_cast<uint32_t>(sortedMarkers.size()));
    for (const auto &m : sortedMarkers) putStr(m);

    std::vector<std::string> sortedEffects = fn.effects;
    std::sort(sortedEffects.begin(), sortedEffects.end());
    putU32(static_cast<uint32_t>(sortedEffects.size()));
    for (const auto &ef : sortedEffects) putStr(ef);

    putU32(static_cast<uint32_t>(fn.params.size()));
    for (const auto &p : fn.params) {
      putU32(bindVar(p.name));
      putType(p.type);
      putBool(p.optional);
      putBool(p.captured);
      putI32(p.envSlot);
      putBool(p.netSync);
      putBool(p.hasNetBits);
      putU32(p.netBits);
      putBool(p.hasNetQuantize);
      hashExpr(p.defaultVal.get());
    }

    putU32(static_cast<uint32_t>(fn.captures.size()));
    for (const auto &c : fn.captures) {
      putType(c.type);
      putI32(c.slotIndex);
      putBool(c.mutableVar);
      putI32(c.depth);
    }

    putU32(static_cast<uint32_t>(fn.ownEnvSlots.size()));
    for (const auto &c : fn.ownEnvSlots) {
      putType(c.type);
      putI32(c.slotIndex);
      putBool(c.mutableVar);
      putI32(c.depth);
    }

    if (fn.ecsSystem) {
      putByte(1);
      const auto &es = *fn.ecsSystem;
      putU32(static_cast<uint32_t>(es.accesses.size()));
      for (const auto &a : es.accesses) {
        putI32(a.paramIndex);
        putStr(a.component);
        putStr(a.componentId);
        putStr(a.access);
        recordTypeRef(a.componentId.empty() ? a.component : a.componentId);
      }
      putU32(static_cast<uint32_t>(es.withComponents.size()));
      for (const auto &f : es.withComponents) { putStr(f.component); putStr(f.componentId); }
      putU32(static_cast<uint32_t>(es.withoutComponents.size()));
      for (const auto &f : es.withoutComponents) { putStr(f.component); putStr(f.componentId); }
      putU32(static_cast<uint32_t>(es.changedComponents.size()));
      for (const auto &f : es.changedComponents) { putStr(f.component); putStr(f.componentId); }
      putBool(es.rollbackSafe);
    } else {
      putByte(0);
    }

    if (fn.gpuKernel) {
      putByte(1);
      const auto &gk = *fn.gpuKernel;
      putI32(gk.workgroupSize);
      putI32(gk.workgroupDims[0]);
      putI32(gk.workgroupDims[1]);
      putI32(gk.workgroupDims[2]);
      putU32(static_cast<uint32_t>(gk.bindings.size()));
      for (const auto &b : gk.bindings) {
        putI32(b.paramIndex);
        putI32(b.binding);
        putStr(b.addressSpace);
        putType(b.elementType);
      }
      putI32(gk.totalSharedBytes);
    } else {
      putByte(0);
    }

    if (fn.fnMeta) {
      putByte(1);
      const auto &fm = *fn.fnMeta;
      putBool(fm.isCoroutine);
      putBool(fm.isValueCoroutine);
      putBool(fm.rollbackSafe);
    } else {
      putByte(0);
    }

    for (const auto &dc : fn.directCalls) {
      recordCalleeId(dc);
    }

    hashStmts(fn.body);

    putU32(static_cast<uint32_t>(refTypeLayouts.size()));
    for (const auto &lt : refTypeLayouts) putStr(lt);

    return sha256Hex(buf).substr(0, 16);
  }
};

std::vector<std::string> computeAllFnSemanticHashesVec(const HirProgram &prog) {
  const size_t n = prog.functions.size();
  std::vector<std::string> finalHashes(n);
  if (n == 0) return finalHashes;

  FnSemIndex ix(prog);
  std::vector<std::string> localHashes(n);
  std::vector<std::vector<uint32_t>> adj(n);
  for (size_t i = 0; i < n; ++i) {
    FnSemHasher hasher(prog, ix);
    localHashes[i] = hasher.finalize(prog.functions[i]);
    adj[i].assign(hasher.calleeIndices.begin(), hasher.calleeIndices.end());
  }

  // Deterministic Tarjan SCC in reverse topological order (callees finalized before callers).
  std::vector<int32_t> index(n, -1);
  std::vector<int32_t> low(n, 0);
  std::vector<bool> onStack(n, false);
  std::vector<uint32_t> tarjanStack;
  std::vector<std::vector<uint32_t>> sccs;
  std::vector<uint32_t> sccIdOf(n, 0);
  int32_t nextIdx = 0;

  std::function<void(uint32_t)> strongConnect = [&](uint32_t v) {
    index[v] = nextIdx;
    low[v] = nextIdx;
    nextIdx++;
    tarjanStack.push_back(v);
    onStack[v] = true;
    for (uint32_t w : adj[v]) {
      if (w >= n) continue;
      if (index[w] == -1) {
        strongConnect(w);
        low[v] = std::min(low[v], low[w]);
      } else if (onStack[w]) {
        low[v] = std::min(low[v], index[w]);
      }
    }
    if (low[v] == index[v]) {
      std::vector<uint32_t> comp;
      while (true) {
        uint32_t w = tarjanStack.back();
        tarjanStack.pop_back();
        onStack[w] = false;
        sccIdOf[w] = static_cast<uint32_t>(sccs.size());
        comp.push_back(w);
        if (w == v) break;
      }
      std::sort(comp.begin(), comp.end());
      sccs.push_back(std::move(comp));
    }
  };
  for (uint32_t i = 0; i < static_cast<uint32_t>(n); ++i) {
    if (index[i] == -1) strongConnect(i);
  }

  for (size_t ci = 0; ci < sccs.size(); ++ci) {
    const auto &comp = sccs[ci];
    std::set<std::string> extDepHashes;
    for (uint32_t u : comp) {
      for (uint32_t w : adj[u]) {
        if (w < n && sccIdOf[w] != ci) {
          extDepHashes.insert(finalHashes[w]);
        }
      }
    }
    if (comp.size() == 1) {
      uint32_t u = comp[0];
      if (extDepHashes.empty()) {
        finalHashes[u] = localHashes[u];
      } else {
        std::string depBuf = "tsfg.fn-dep.v1";
        depBuf.push_back('\0');
        depBuf += localHashes[u];
        for (const auto &dh : extDepHashes) {
          depBuf.push_back('|');
          depBuf += dh;
        }
        finalHashes[u] = sha256Hex(depBuf).substr(0, 16);
      }
    } else {
      std::vector<std::string> compLocals;
      compLocals.reserve(comp.size());
      for (uint32_t u : comp) compLocals.push_back(localHashes[u]);
      std::sort(compLocals.begin(), compLocals.end());
      std::string sccBuf = "tsfg.fn-scc.v1";
      sccBuf.push_back('\0');
      for (const auto &lh : compLocals) {
        sccBuf.push_back('|');
        sccBuf += lh;
      }
      for (const auto &dh : extDepHashes) {
        sccBuf.push_back('#');
        sccBuf += dh;
      }
      const std::string sccBase = sha256Hex(sccBuf);
      for (uint32_t u : comp) {
        std::string depBuf = "tsfg.fn-dep.v1";
        depBuf.push_back('\0');
        depBuf += localHashes[u];
        depBuf.push_back('|');
        depBuf += sccBase;
        finalHashes[u] = sha256Hex(depBuf).substr(0, 16);
      }
    }
  }
  return finalHashes;
}

} // namespace

void computeAllFnSemanticHashes(HirProgram &prog) {
  auto hashes = computeAllFnSemanticHashesVec(prog);
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    prog.functions[i].semanticHash = std::move(hashes[i]);
  }
}

std::string computeFnSemanticHash(const HirProgram &prog, const HirFunction &fn) {
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    if (&prog.functions[i] == &fn || (!fn.id.empty() && prog.functions[i].id == fn.id)) {
      auto all = computeAllFnSemanticHashesVec(prog);
      return all[i];
    }
  }
  FnSemIndex ix(prog);
  FnSemHasher hasher(prog, ix);
  return hasher.finalize(fn);
}

uint64_t fnSemanticHashHexToU64(llvm::StringRef hex16) {
  uint64_t out = 0;
  for (size_t i = 0; i < hex16.size() && i < 16; ++i) {
    int nib = hexNibble(hex16[i]);
    if (nib < 0) return 0;
    out = (out << 4) | static_cast<uint64_t>(nib);
  }
  return out;
}

llvm::json::Array buildFunctionHashesJson(const HirProgram &prog,
                                          const std::vector<bool> &expectsEnvMask,
                                          llvm::StringRef staticPrefix) {
  llvm::json::Array arr;
  arr.reserve(prog.functions.size());
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    const bool expectsEnv = (i < expectsEnvMask.size()) ? expectsEnvMask[i] : false;
    const std::string semHash =
        (hf.semanticHash.size() == 16) ? hf.semanticHash : computeFnSemanticHash(prog, hf);
    const std::string entryName = !hf.name.empty() ? hf.name : ("fn_" + std::to_string(i));
    const auto ub = classifyFnUnboxedBridge(prog, static_cast<uint32_t>(i), expectsEnv, staticPrefix);
    llvm::json::Object obj;
    obj["fnIndex"] = static_cast<int64_t>(i);
    obj["name"] = entryName;
    if (ub.eligible) {
      obj["scalarArgCount"] = static_cast<int64_t>(ub.scalarArgCount);
    }
    obj["semanticHash"] = semHash;
    if (ub.eligible) {
      obj["unboxedSymbol"] = ub.unboxedSymbol;
      obj["vregArgCount"] = static_cast<int64_t>(ub.vregArgCount);
      obj["vregRetSlots"] = static_cast<int64_t>(ub.vregRetSlots);
    }
    arr.push_back(std::move(obj));
  }
  return arr;
}

} // namespace tsfg::unified
