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

} // namespace tsfg::unified
